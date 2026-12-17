import Foundation

struct Rally: Codable, Identifiable, Hashable {
    var id = UUID()
    var start: Double
    var end: Double
    var keep = true
    var starred = false
    /// True when a referee whistle was matched at the start or the end.
    var whistled = false
    /// Named ball contacts (estimates). nil for rallies saved before touches existed.
    var touches: [Touch]?
    /// True once the user has changed a touch by hand. Such touches are never recomputed.
    var touchesEdited: Bool?
    /// True when the user has gone through this rally and confirmed that every touch is right.
    var touchesChecked: Bool?
    var touchesLocked: Bool { touchesEdited == true || touchesChecked == true }
    /// Manual override of where a set starts: true = a set starts with this rally, false = it does not, nil = automatic.
    var setStart: Bool?
    var duration: Double { end - start }
    var touchCount: Int { touches?.filter { $0.action != "floor" }.count ?? 0 }
    /// Court the serve came from: true = near (closer to the camera), false = far, nil = unknown.
    var serveNear: Bool? { touches?.first?.near }
}

/// Something about a rally's touches that breaks the usual run of play: worth a look by hand.
struct TouchWarning: Identifiable, Hashable {
    var id: String { "\(code)-\(t)" }
    let code: String
    let t: Double
    let text: String
}

extension Rally {
    /// Computed from the touches alone. Roughly half of the automatic rallies get one; they are a
    /// sort order for reviewing, not proof of a mistake.
    var warnings: [TouchWarning] {
        guard let T = touches else { return [] }
        guard let first = T.first else { return [TouchWarning(code: "empty", t: start, text: "No touches found")] }
        var out = [TouchWarning]()
        func add(_ code: String, _ t: Double, _ text: String) { out.append(TouchWarning(code: code, t: t, text: text)) }
        if T.count == 1 { add("serveOnly", first.t, "Only a serve was found") }
        else if T.last!.action != "floor" {
            let left = end - T.last!.t
            add("noFloor", T.last!.t, "No landing found" + (left > 2.5 ? String(format: ", and the rally goes on for %.0f s", left) : ""))
        }
        if T.count > 1 {
            if T[1].action != "floor", T[1].near == first.near { add("serveSide", T[1].t, "Serve and reception on the same court") }
            if T[1].t - first.t > 2.5 { add("serveLong", first.t, "Serve in the air for over 2.5 s") }
        }
        for k in T.indices.dropFirst() {
            let p = T[k - 1], d = T[k], dt = d.t - p.t, same = d.near == p.near
            if same, p.action == "attack" || p.action == "free", d.action != "floor" {
                add("fourth", d.t, "Same court plays again after its \(p.action) (unseen block?)")
            }
            if !same, ["pass", "dig", "set"].contains(p.action), d.action != "floor", d.action != "block" {
                add("overpass", p.t, "\(p.action.capitalized) goes over the net")
            }
            if d.action == "block", !["attack", "free", "block"].contains(p.action) { add("oddBlock", d.t, "Block after a \(p.action)") }
            if k > 1, dt > 3 { add("gap", p.t, String(format: "%.1f s without a touch", dt)) }
            if !same, dt < 0.25, d.action != "block", d.action != "floor" { add("fast", d.t, "Ball crossed the net in under 0.25 s") }
        }
        return out
    }
}

/// How much a rally is worth showing, from its touches alone: long exchanges, digs, blocks and a
/// clean finish count. Warm-up hitting (no whistle) and rallies with no play in them score zero.
enum Highlights {
    static func score(_ r: Rally) -> Double {
        guard r.whistled, let all = r.touches else { return 0 }
        let T = all.filter { $0.action != "floor" }
        guard let last = T.last, T.count > 1 else { return 0 }
        let floor = all.last?.action == "floor" ? all.last : nil
        var crossings = 0
        for k in 1..<T.count where T[k].near != T[k - 1].near && T[k].action != "block" { crossings += 1 }
        var s = Double(max(0, crossings - 1)) * 1.5          // every time the ball comes back over
        s += Double(T.count) * 0.25 + min(r.duration, 30) * 0.05
        s += Double(T.filter { $0.action == "dig" }.count) * 0.5
        s += Double(T.filter { $0.action == "block" }.count) * 0.75
        switch last.action {
        case "attack": s += (floor != nil && floor?.near != last.near) ? 2 : 1     // a kill
        case "block": s += 2.5                                                      // a stuff block
        case "serve", "pass", "dig":
            // An ace: the serve lands on the other court, or the reception goes nowhere.
            if T.count <= 2, let f = floor, f.near != T[0].near { s += 2.5 }
        default: break
        }
        return s
    }

    /// The best rallies that fit in about `seconds` of video, in match order.
    static func pick(_ rallies: [Rally], seconds: Double) -> [Rally.ID] {
        var total = 0.0, out = [Rally.ID]()
        for r in rallies.filter(\.keep).sorted(by: { (score($0), $1.start) > (score($1), $0.start) }) {
            guard score(r) > 0, total < seconds else { break }
            if total + r.duration > seconds + 10 { continue }      // too long for what is left: try a shorter one
            out.append(r.id); total += r.duration
        }
        return out
    }
}

/// Which touches to pick out as moments.
enum ActionFilter: String, CaseIterable, Identifiable {
    case any = "All actions", serve = "Serves", receive = "Passes and digs", set = "Sets", attack = "Attacks", block = "Blocks"
    var id: String { rawValue }
    func matches(_ action: String) -> Bool {
        switch self {
        case .any: return action != "floor"
        case .serve: return action == "serve"
        case .receive: return action == "pass" || action == "dig"
        case .set: return action == "set"
        case .attack: return action == "attack"
        case .block: return action == "block"
        }
    }
    /// Seconds shown before and after the touch. An attack needs its set; a serve needs its landing.
    var padding: (before: Double, after: Double) {
        switch self {
        case .attack, .block: return (3.5, 2.0)
        case .serve: return (2.0, 3.0)
        default: return (2.5, 2.5)
        }
    }
    /// Lowercase name for counts and file names.
    var noun: String { self == .any ? "touches" : rawValue.lowercased() }
}

enum CourtFilter: String, CaseIterable, Identifiable {
    case either = "Either court", near = "Near court", far = "Far court", first = "First team", second = "Second team"
    var id: String { rawValue }
    /// `firstNear` says whether the first team is on the near court in the touch's rally.
    func matches(_ near: Bool?, firstNear: Bool = true) -> Bool {
        switch self {
        case .either: return true
        case .near: return near == true
        case .far: return near == false
        case .first: return near == firstNear
        case .second: return near == !firstNear
        }
    }
}

/// The two teams of a match. Courts are what the app sees; this says which team is on which court.
struct MatchInfo: Codable, Equatable {
    var first = "Near team"      // the team on the near court in set 1
    var second = "Far team"
    var switchEnds = false       // true when the teams change courts after every set
    func firstIsNear(set: Int) -> Bool { !switchEnds || set % 2 == 1 }
}

/// One matching touch and the stretch of video that shows it.
struct Moment: Identifiable {
    var id: String { "\(rally.uuidString)-\(t)" }
    let rally: Rally.ID
    let t: Double
    let start: Double
    let end: Double
}

enum Moments {
    /// Matching touches in the given rallies, in match order. Each clip stays inside its rally.
    static func find(in rallies: [Rally], action: ActionFilter, court: CourtFilter, firstNear: [Rally.ID: Bool] = [:]) -> [Moment] {
        let pad = action.padding
        var out = [Moment]()
        for r in rallies.sorted(by: { $0.start < $1.start }) {
            for touch in r.touches ?? [] where action.matches(touch.action) && court.matches(touch.near, firstNear: firstNear[r.id] ?? true) {
                out.append(Moment(rally: r.id, t: touch.t, start: max(r.start, touch.t - pad.before), end: min(r.end, touch.t + pad.after)))
            }
        }
        return out
    }

    /// Clips that overlap or nearly touch are joined, so nothing plays twice.
    static func merged(_ moments: [Moment]) -> [(start: Double, end: Double, rally: Rally.ID)] {
        var out = [(start: Double, end: Double, rally: Rally.ID)]()
        for m in moments.sorted(by: { $0.start < $1.start }) where m.end > m.start {
            if let last = out.last, m.start <= last.end + 0.5 { out[out.count - 1].end = max(last.end, m.end) }
            else { out.append((m.start, m.end, m.rally)) }
        }
        return out
    }
}

/// Estimated state of the set after one rally.
struct ScoreLine {
    var set: Int              // 1-based set number
    var startsSet: Bool
    var near: Int             // points to the near court so far in this set
    var far: Int
    var wonByNear: Bool?      // nil when it cannot be told
}

/// Totals for one set, per court.
struct SetSummary: Identifiable {
    var id: Int { number }
    let number: Int
    var points = (near: 0, far: 0)
    var attacks = (near: 0, far: 0)
    var blocks = (near: 0, far: 0)
}

enum Scoring {
    /// Per-set totals from the score lines and the touches of the kept rallies.
    static func summary(_ rallies: [Rally], _ lines: [Rally.ID: ScoreLine]) -> [SetSummary] {
        var out = [Int: SetSummary]()
        for r in rallies where r.keep {
            guard let line = lines[r.id] else { continue }
            var sum = out[line.set] ?? SetSummary(number: line.set)
            sum.points = (max(sum.points.near, line.near), max(sum.points.far, line.far))
            for t in r.touches ?? [] {
                guard let near = t.near else { continue }
                if t.action == "attack" { if near { sum.attacks.near += 1 } else { sum.attacks.far += 1 } }
                if t.action == "block" { if near { sum.blocks.near += 1 } else { sum.blocks.far += 1 } }
            }
            out[line.set] = sum
        }
        return out.values.sorted { $0.number < $1.number }
    }

    /// A long pause once one side has about enough points is taken as a set break. Long pauses
    /// earlier in a set are time-outs or injuries.
    static let setBreak = 110.0
    static let setBreakLeader = 21

    /// Running score over the kept rallies, in match order. The side that serves the next rally won
    /// this one; the last rally of a set is decided by which court the ball landed in, when known.
    static func lines(_ rallies: [Rally]) -> [Rally.ID: ScoreLine] {
        let kept = rallies.filter(\.keep).sorted { $0.start < $1.start }
        var out = [Rally.ID: ScoreLine]()
        var set = 1, near = 0, far = 0, startsSet = true
        for (i, r) in kept.enumerated() {
            // Does the next rally open a new set? (Decided on the score before this rally's own point.)
            var nextStarts = true
            if i + 1 < kept.count {
                let next = kept[i + 1]
                nextStarts = next.setStart ?? (next.start - r.end > setBreak && max(near, far) >= setBreakLeader)
            }
            var winner: Bool?
            if !nextStarts { winner = kept[i + 1].serveNear }
            else if let last = r.touches?.last, last.action == "floor", let side = last.near { winner = !side }
            if let winner { if winner { near += 1 } else { far += 1 } }
            out[r.id] = ScoreLine(set: set, startsSet: startsSet, near: near, far: far, wonByNear: winner)
            startsSet = nextStarts
            if nextStarts { set += 1; near = 0; far = 0 }
        }
        return out
    }
}

func clock(_ t: Double) -> String {
    let s = Int(t.rounded(.down))
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
}

/// Saved next to nothing: lives in Application Support, keyed by file name and size,
/// so the original video is never touched.
enum Store {
    static func dir() -> URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("RallyCut")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    static func key(_ url: URL) -> String {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        return "\(url.deletingPathExtension().lastPathComponent)-\(size ?? 0)"
    }
    static func signalsURL(_ v: URL) -> URL { dir().appendingPathComponent(key(v) + ".signals.plist") }
    static func ralliesURL(_ v: URL) -> URL { dir().appendingPathComponent(key(v) + ".rallies.json") }
    static func matchURL(_ v: URL) -> URL { dir().appendingPathComponent(key(v) + ".match.json") }
    static func loadMatch(_ v: URL) -> MatchInfo {
        (try? Data(contentsOf: matchURL(v))).flatMap { try? JSONDecoder().decode(MatchInfo.self, from: $0) } ?? MatchInfo()
    }
    static func save(_ m: MatchInfo, for v: URL) { try? JSONEncoder().encode(m).write(to: matchURL(v), options: .atomic) }

    static func loadSignals(_ v: URL) -> Signals? {
        guard let d = try? Data(contentsOf: signalsURL(v)) else { return nil }
        return try? PropertyListDecoder().decode(Signals.self, from: d)
    }
    static func save(_ s: Signals, for v: URL) {
        let enc = PropertyListEncoder(); enc.outputFormat = .binary
        try? enc.encode(s).write(to: signalsURL(v), options: .atomic)
    }
    static func loadRallies(_ v: URL) -> [Rally]? {
        guard let d = try? Data(contentsOf: ralliesURL(v)) else { return nil }
        return try? JSONDecoder().decode([Rally].self, from: d)
    }
    static func save(_ r: [Rally], for v: URL) {
        let enc = JSONEncoder(); enc.outputFormatting = .prettyPrinted
        try? enc.encode(r).write(to: ralliesURL(v), options: .atomic)
        try? "\(touchVersion)".write(to: versionURL(v), atomically: true, encoding: .utf8)
    }

    /// Bump when touch detection or naming changes: saved rally lists then get fresh touches on
    /// open, keeping the user's trims, stars and set marks.
    static let touchVersion = 8
    static func versionURL(_ v: URL) -> URL { dir().appendingPathComponent(key(v) + ".touches-version") }
    static func touchesAreCurrent(_ v: URL) -> Bool {
        (try? String(contentsOf: versionURL(v), encoding: .utf8)).flatMap { Int($0) } == touchVersion
    }
}
