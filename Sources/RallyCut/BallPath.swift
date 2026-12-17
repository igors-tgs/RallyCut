import Foundation

/// The strongest few heat-map peaks of every frame, best first. `Analyzer` fills this only when asked to.
struct BallPeaks {
    static let K = 5
    struct Peak { var conf: Float = 0, x: Float = 0, y: Float = 0, r: Float = 0 }   // same units as Signals; conf 0 = empty slot
    var slots: [Peak] = []          // K per frame
    var frames: Int { slots.count / Self.K }

    mutating func append(_ found: [Peak]) {
        for k in 0..<Self.K { slots.append(k < found.count ? found[k] : Peak()) }
    }
    /// Raw Float32 file (conf, x, y, r per slot), so path settings can be tried without decoding the video again.
    func write(to url: URL) throws { try slots.withUnsafeBytes { try Data($0).write(to: url) } }
    init() {}
    init(contentsOf url: URL) throws {
        let d = try Data(contentsOf: url)
        slots = [Peak](repeating: Peak(), count: d.count / MemoryLayout<Peak>.stride)
        _ = slots.withUnsafeMutableBytes { d.copyBytes(to: $0) }
    }
}

/// Picks one ball per frame by the cheapest path through all frames, instead of the brightest peak of each
/// frame alone. Balls on other courts and lamps are often as bright as the ball in play; what gives them away
/// is that they do not continue its flight or its size. Off unless RALLYCUT_VITERBI=1.
enum BallPath {
    static let enabled = ProcessInfo.processInfo.environment["RALLYCUT_VITERBI"] == "1"

    struct Params {
        var none = 0.6          // cost of a frame without a ball
        var minConf = 0.3       // weaker peaks are not considered
        var start = 0.8         // cost of a ball appearing from nowhere
        var move = 0.5          // weight of the distance moved, relative to the farthest plausible move
        var vel = 0.0           // weight of leaving the straight continuation of the last two positions
        var size = 0.4          // weight of a change of size (per unit of log radius)
        var carry = 15.0        // frames the last position is remembered while the ball is unseen
        var beam = 60.0         // states kept per frame
        var fill = 1.0          // 1: a frame left empty keeps its brightest peak if that has no rival; 2: always
        var lift = 0.3          // a chosen peak at least this strong counts as seen (the app needs confidence above 0.5); 1 = off

        /// Research override, for example RALLYCUT_VITERBI_SET="none=0.9,fill=1".
        static func current() -> Params {
            var p = Params()
            for part in (ProcessInfo.processInfo.environment["RALLYCUT_VITERBI_SET"] ?? "").split(separator: ",") {
                let kv = part.split(separator: "=")
                guard kv.count == 2, let v = Double(kv[1]) else { continue }
                switch kv[0] {
                case "none": p.none = v
                case "minConf": p.minConf = v
                case "start": p.start = v
                case "move": p.move = v
                case "vel": p.vel = v
                case "size": p.size = v
                case "carry": p.carry = v
                case "beam": p.beam = v
                case "fill": p.fill = v
                case "lift": p.lift = v
                default: FileHandle.standardError.write("unknown path setting \(kv[0])\n".data(using: .utf8)!)
                }
            }
            return p
        }
    }

    private struct State {
        var cost: Double
        var x = 0.0, y = 0.0, r = 0.0, vx = 0.0, vy = 0.0   // 1920 x 1080 pixels; velocity per frame
        var age: Int        // frames since the ball was seen; 0 = seen in this frame
        var known: Bool     // false: no usable last position
        var slot: Int8      // peak taken in this frame, -1 = none
        var from: Int32     // state index in the previous frame
    }

    /// Index of the chosen slot per frame, or -1 for "no ball".
    static func choose(_ peaks: BallPeaks, _ p: Params = .current()) -> [Int] {
        let n = peaks.frames, K = BallPeaks.K, beam = max(1, Int(p.beam)), carry = Int(p.carry)
        guard n > 0 else { return [] }
        var backSlot = [Int8](), backFrom = [Int32](), offset = [0]
        backSlot.reserveCapacity(n * 16); backFrom.reserveCapacity(n * 16); offset.reserveCapacity(n + 1)
        var states = [State(cost: 0, age: carry + 1, known: false, slot: -1, from: -1)], next = [State]()
        for f in 0..<n {
            next.removeAll(keepingCapacity: true)
            let best = states.indices.min { states[$0].cost < states[$1].cost }!
            for (i, s) in states.enumerated() where s.age < carry || i == best {
                var q = s
                q.cost += p.none; q.known = s.known && s.age < carry; q.age = s.age + 1; q.slot = -1; q.from = Int32(i)
                next.append(q)
            }
            var taken = [(Double, Double)]()
            for k in 0..<K {
                let c = peaks.slots[f * K + k]
                guard Double(c.conf) > p.minConf else { break }
                let x = Double(c.x) * 1920, y = Double(c.y) * 1080, r = max(2, Double(c.r) * 1920)
                // Two peaks on one blurred ball are one ball.
                if taken.contains(where: { hypot($0.0 - x, $0.1 - y) <= 40 }) { continue }
                taken.append((x, y))
                var top = Double.infinity, at = -1
                for (i, s) in states.enumerated() {
                    var t = p.start
                    if s.known {
                        let g = Double(s.age + 1), limit = (6 * max(r, s.r) + 15) * g, d = hypot(x - s.x, y - s.y)
                        if d > 1.5 * limit { continue }
                        t = p.move * (d / limit) * (d / limit) + p.size * abs(log(r / s.r))
                        if p.vel > 0 { t += p.vel * min(1, hypot(x - s.x - s.vx * g, y - s.y - s.vy * g) / limit) }
                    }
                    if s.cost + t < top { top = s.cost + t; at = i }
                }
                guard at >= 0 else { continue }
                let s = states[at], g = Double(s.age + 1)
                next.append(State(cost: top + 1 - Double(c.conf), x: x, y: y, r: r, vx: s.known ? (x - s.x) / g : 0, vy: s.known ? (y - s.y) / g : 0,
                                  age: 0, known: true, slot: Int8(k), from: Int32(at)))
            }
            next.sort { $0.cost < $1.cost }
            if next.count > beam { next.removeLast(next.count - beam) }
            // Costs only matter relative to each other; keep them small over a long match.
            let floor = next[0].cost
            for i in next.indices { next[i].cost -= floor; backSlot.append(next[i].slot); backFrom.append(next[i].from) }
            offset.append(backSlot.count)
            swap(&states, &next)
        }
        var out = [Int](repeating: -1, count: n), i = 0   // states are sorted, so 0 is the cheapest
        for f in stride(from: n - 1, through: 0, by: -1) {
            out[f] = Int(backSlot[offset[f] + i]); i = Int(backFrom[offset[f] + i])
        }
        return out
    }

    /// Replaces the ball in `sig` by the path through `peaks`. Frames without a ball get confidence 0.
    static func apply(_ peaks: BallPeaks, to sig: inout Signals, _ p: Params = .current()) {
        guard peaks.frames == sig.times.count else { return }
        let K = BallPeaks.K
        for (f, k) in choose(peaks, p).enumerated() {
            if k >= 0 {
                let c = peaks.slots[f * K + k]
                sig.conf[f] = Double(c.conf) >= p.lift ? max(c.conf, 0.51) : c.conf; sig.x[f] = c.x; sig.y[f] = c.y; sig.r[f] = c.r
                continue
            }
            let a = peaks.slots[f * K]
            let rival = (1..<K).contains { let c = peaks.slots[f * K + $0]; return c.conf > 0.5 && hypot((c.x - a.x) * 1920, (c.y - a.y) * 1080) > 40 }
            if p.fill >= 2 || (p.fill >= 1 && !rival) { continue }
            sig.conf[f] = 0
        }
    }
}
