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
    /// `needWhistle: false` is for a video in which no whistle was heard at all (practice, beach, no
    /// sound): there a rally without one is not warm-up, it is all there is.
    static func score(_ r: Rally, needWhistle: Bool = true) -> Double {
        guard r.whistled || !needWhistle, let all = r.touches else { return 0 }
        let T = all.filter { $0.action != "floor" }
        let floor = all.last?.action == "floor" ? all.last : nil
        // A serve that lands untouched on the other court is an ace, the one rally worth showing
        // that has a single touch.
        let ace = T.count == 1 && T[0].action == "serve" && T[0].near != nil && floor?.near != nil && floor?.near != T[0].near
        guard let last = T.last, T.count > 1 || ace else { return 0 }
        var crossings = 0
        // A court that is not known is not "the other court".
        func other(_ a: Bool?, _ b: Bool?) -> Bool { a != nil && b != nil && a != b }
        for k in 1..<T.count where other(T[k].near, T[k - 1].near) && T[k].action != "block" { crossings += 1 }
        var s = Double(max(0, crossings - 1)) * 1.5          // every time the ball comes back over
        s += Double(T.count) * 0.25 + min(r.duration, 30) * 0.05
        s += Double(T.filter { $0.action == "dig" }.count) * 0.5
        s += Double(T.filter { $0.action == "block" }.count) * 0.75
        switch last.action {
        case "attack": s += other(floor?.near, last.near) ? 2 : 1     // a kill
        case "block": s += 2.5                                                      // a stuff block
        case "serve", "pass", "dig":
            // An ace: the serve lands on the other court, or the reception goes nowhere.
            if T.count <= 2, other(floor?.near, T[0].near) { s += 2.5 }
        default: break
        }
        return s
    }

    /// The best rallies that fit in about `seconds` of video, in match order.
    static func pick(_ rallies: [Rally], seconds: Double) -> [Rally.ID] {
        var total = 0.0, out = [Rally.ID]()
        let need = needsWhistle(rallies)
        let scored = rallies.filter(\.keep).map { (rally: $0, score: score($0, needWhistle: need)) }
        for (r, s) in scored.sorted(by: { ($0.score, $1.rally.start) > ($1.score, $0.rally.start) }) {
            guard s > 0, total < seconds else { break }
            if total + r.duration > seconds + 10 { continue }      // too long for what is left: try a shorter one
            out.append(r.id); total += r.duration
        }
        return out
    }

    /// Whether a rally must have a whistle to count: yes, as soon as the video has any.
    static func needsWhistle(_ rallies: [Rally]) -> Bool { rallies.contains(where: \.whistled) }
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

extension Rally {
    /// How far before the start and after the end of a rally a touch may be placed: the serve toss
    /// and the ball coming down often lie just outside it.
    static let lead = 0.5, tail = 1.0
}

enum Moments {
    /// Matching touches in the given rallies, in match order. Each clip stays inside its rally,
    /// except to take in a touch that lies just outside it (the ball landing after the end).
    static func find(in rallies: [Rally], action: ActionFilter, court: CourtFilter, firstNear: [Rally.ID: Bool] = [:]) -> [Moment] {
        let pad = action.padding
        var out = [Moment]()
        for r in rallies.sorted(by: { $0.start < $1.start }) {
            for touch in r.touches ?? [] where action.matches(touch.action) && court.matches(touch.near, firstNear: firstNear[r.id] ?? true) {
                // Further out than a touch may be placed (left there by a trim): not part of this rally any more.
                guard touch.t >= r.start - Rally.lead, touch.t <= r.end + Rally.tail else { continue }
                let lo = touch.t < r.start ? touch.t - 0.3 : r.start, hi = touch.t > r.end ? touch.t + 0.3 : r.end
                out.append(Moment(rally: r.id, t: touch.t, start: max(0, max(lo, touch.t - pad.before)), end: min(hi, touch.t + pad.after)))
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
    /// Told when something could not be written, with the reason. Set by the app.
    static var failed: (@Sendable (String) -> Void)?

    /// Writes a saved file whole or not at all. Returns false, and says so, when it could not.
    @discardableResult static func write(_ data: Data?, to url: URL) -> Bool {
        do {
            guard let data else { throw CocoaError(.coderInvalidValue) }
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            failed?(error.localizedDescription)
            return false
        }
    }

    private static let keyLock = NSLock()
    private static var keys = [String: String]()
    /// The name each video was last given, by path: used while the file cannot be read.
    private static var known = [String: String]()
    private static var unread = Set<String>()

    /// The name a video's saved files go under: its file name and size. Two different videos can
    /// share both (cameras reuse names), so the first one to use a name also leaves a fingerprint of
    /// its contents, and a different video with the same name and size gets a name of its own.
    static func key(_ url: URL) -> String {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? Int) ?? 0
        let base = "\(url.deletingPathExtension().lastPathComponent)-\(size)"
        let stamp = "\(url.path)|\(size)|\((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
        keyLock.lock(); defer { keyLock.unlock() }
        if let k = keys[stamp] { return k }
        var key = base
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("RallyCut")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        let mark = d.appendingPathComponent(base + ".source"), marked = FileManager.default.fileExists(atPath: mark.path)
        // A video that cannot be read right now (a disk that went away, a file still downloading)
        // keeps the name it had. One that was never read gets a name of its own if another video
        // may own the plain one: guessing could land on that video's saved files.
        // Whatever name it gets then, it keeps for as long as the app runs, so that what was read
        // under one name is never saved under another.
        if let k = known[url.path], unread.contains(url.path) { return k }
        guard attrs != nil, let fp = fingerprint(url) else {
            if let k = known[url.path] { return k }
            let k = marked ? base + "-unreadable" : base
            known[url.path] = k; unread.insert(url.path)
            return k
        }
        if marked {
            // A mark that cannot be read is not this video's either.
            if (try? String(contentsOf: mark, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) != fp { key = base + "-" + fp.prefix(8) }
        } else { try? fp.write(to: mark, atomically: true, encoding: .utf8) }
        keys[stamp] = key; known[url.path] = key
        return key
    }

    /// A short mark of what is in the file: its first and last 64 KB. Enough to tell two videos apart.
    private static func fingerprint(_ url: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        var data = (try? h.read(upToCount: 65536)) ?? Data()
        if let end = try? h.seekToEnd(), end > 65536 {
            try? h.seek(toOffset: end - 65536)
            data.append((try? h.read(upToCount: 65536)) ?? Data())
        }
        guard !data.isEmpty else { return nil }
        // FNV-1a, 64 bit: no need for more than "the same or not".
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in data { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return String(hash, radix: 16)
    }
    static func signalsURL(_ v: URL) -> URL { dir().appendingPathComponent(key(v) + ".signals.plist") }
    static func ralliesURL(_ v: URL) -> URL { dir().appendingPathComponent(key(v) + ".rallies.json") }
    static func matchURL(_ v: URL) -> URL { dir().appendingPathComponent(key(v) + ".match.json") }
    static func loadMatch(_ v: URL) -> MatchInfo {
        (try? Data(contentsOf: matchURL(v))).flatMap { try? JSONDecoder().decode(MatchInfo.self, from: $0) } ?? MatchInfo()
    }
    static func save(_ m: MatchInfo, for v: URL) { write(try? JSONEncoder().encode(m), to: matchURL(v)) }

    static func loadSignals(_ v: URL) -> Signals? {
        guard let d = try? Data(contentsOf: signalsURL(v)) else { return nil }
        return try? PropertyListDecoder().decode(Signals.self, from: d)
    }
    @discardableResult static func save(_ s: Signals, for v: URL) -> Bool {
        let enc = PropertyListEncoder(); enc.outputFormat = .binary
        return write(try? enc.encode(s), to: signalsURL(v))
    }
    /// The user stopped the new analysis the app wanted to make of this video by itself.
    static func redoDeclined(_ v: URL) -> Bool { FileManager.default.fileExists(atPath: dir().appendingPathComponent(key(v) + ".keep-analysis").path) }
    static func declineRedo(_ v: URL) { write(Data(), to: dir().appendingPathComponent(key(v) + ".keep-analysis")) }
    /// The saved touches no longer go with the saved analysis: they are worked out again on the next open.
    static func touchesStale(_ v: URL) { try? FileManager.default.removeItem(at: versionURL(v)) }
    static func loadRallies(_ v: URL) -> [Rally]? {
        guard let d = try? Data(contentsOf: ralliesURL(v)) else { return nil }
        return try? JSONDecoder().decode([Rally].self, from: d)
    }
    @discardableResult static func save(_ r: [Rally], for v: URL) -> Bool {
        let enc = JSONEncoder(); enc.outputFormatting = .prettyPrinted
        // The mark that says "these touches are current" is only true once the rallies are on disk.
        guard write(try? enc.encode(r), to: ralliesURL(v)) else { return false }
        write("\(touchVersion)".data(using: .utf8), to: versionURL(v))
        return true
    }

    /// Bump when touch detection or naming changes: saved rally lists then get fresh touches on
    /// open, keeping the user's trims, stars and set marks.
    static let touchVersion = 9
    static func versionURL(_ v: URL) -> URL { dir().appendingPathComponent(key(v) + ".touches-version") }
    static func touchesAreCurrent(_ v: URL) -> Bool {
        (try? String(contentsOf: versionURL(v), encoding: .utf8)).flatMap { Int($0) } == touchVersion
    }
}
