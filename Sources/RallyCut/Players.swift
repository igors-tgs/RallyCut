import AVFoundation
import AppKit
import CoreML
import SwiftUI
import UniformTypeIdentifiers
import Vision

// Player reels: for every touch on the near court, find the player who touched the ball, so the
// user can pick out one player's touches and export them as a reel.
//
// What was measured on the test footage (research/players_proto): the right player is picked for
// about 85% of near-court touches and about 1 in 4 far-court ones (far players are small and hidden),
// so only the near court is offered. Looks alone do not tell teammates apart, and the jersey number
// is readable for about 1 touch in 5, so the user confirms which touches belong to the player.

/// A person in one frame, as fractions of frame width and height.
struct PersonBox: Codable, Hashable {
    var x0, y0, x1, y1, score: Float
    /// Average color of the shirt and of the shorts or pants (r, g, b each, 0...1): enough to tell a
    /// referee or the other team from the players.
    var look: [Float]?
    /// How far the ball is from this person's reach, in body heights, plus a penalty for people who
    /// do not look like the near team. Lower is a better candidate.
    var reach: Float?
    var h: Float { y1 - y0 }
    var w: Float { x1 - x0 }
}

/// RF-DETR Medium (Apache 2.0), converted with research/person_det/convert_rfdetr.py.
final class PersonDetector {
    private let model: MLModel
    private let side = 576
    private let input: String, boxes: String, logits: String

    static func modelURL() -> URL? {
        if let u = Bundle.main.url(forResource: "PersonDet", withExtension: "mlmodelc") { return u }
        if let p = ProcessInfo.processInfo.environment["RALLYCUT_PERSON_MODEL"] { return URL(fileURLWithPath: p) }
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        let u = exe.appendingPathComponent("PersonDet.mlmodelc")
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }

    init(url: URL) throws {
        let cfg = MLModelConfiguration(); cfg.computeUnits = .all
        model = try MLModel(contentsOf: url, configuration: cfg)
        input = model.modelDescription.inputDescriptionsByName.keys.first!
        let outs = model.modelDescription.outputDescriptionsByName
        boxes = outs.first { $0.value.multiArrayConstraint!.shape.last == 4 }!.key     // [1, 300, 4] cx, cy, w, h
        logits = outs.first { $0.value.multiArrayConstraint!.shape.last != 4 }!.key    // [1, 300, 91] logits, person = column 1
    }

    func detect(_ image: CGImage, threshold: Float = 0.3) throws -> [PersonBox] {
        // The whole frame stretched to 576 x 576, RGB, (v / 255 - mean) / std, planar.
        var px = [UInt8](repeating: 0, count: side * side * 4)
        let ctx = CGContext(data: &px, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        let x = try MLMultiArray(shape: [1, 3, NSNumber(value: side), NSNumber(value: side)], dataType: .float32)
        let p = x.dataPointer.bindMemory(to: Float.self, capacity: 3 * side * side)
        let mean: [Float] = [0.485, 0.456, 0.406], std: [Float] = [0.229, 0.224, 0.225], n = side * side
        for i in 0..<n { for c in 0..<3 { p[c * n + i] = (Float(px[i * 4 + c]) / 255 - mean[c]) / std[c] } }
        let out = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: [input: x]))
        let b = out.featureValue(for: boxes)!.multiArrayValue!, l = out.featureValue(for: logits)!.multiArrayValue!
        var res = [PersonBox]()
        for q in 0..<300 {
            let s = 1 / (1 + exp(-l[[0, q, 1] as [NSNumber]].floatValue))
            guard s >= threshold else { continue }
            let cx = b[[0, q, 0] as [NSNumber]].floatValue, cy = b[[0, q, 1] as [NSNumber]].floatValue
            let w = b[[0, q, 2] as [NSNumber]].floatValue, h = b[[0, q, 3] as [NSNumber]].floatValue
            res.append(PersonBox(x0: cx - w / 2, y0: cy - h / 2, x1: cx + w / 2, y1: cy + h / 2, score: s))
        }
        return res
    }
}

/// One near-court touch and the players who may have made it, most likely first.
struct PlayerTouch: Codable, Identifiable, Hashable {
    var id: String { String(format: "%.2f", t) }
    var rally: UUID
    var t: Double
    var action: String
    var candidates: [PersonBox]
    var chosen = 0
    /// Jersey number read from the picture, when one was read. A hint only: hair often hides a digit.
    var number: String?
    /// How strongly each number was read while following the player for a second before and after
    /// the touch (sum of the reader's confidence; a single digit counts 0.6).
    var votes: [String: Float]?
    /// The player this touch was given to by the user (a name or a number).
    var player: String?
    /// True when everyone near the ball is a person the user said never to pick.
    var hidden: Bool?
}

enum PlayerScanner {
    enum ScanError: LocalizedError {
        case noModel
        var errorDescription: String? { "The player model is missing from the app. Build it again with ./build.sh." }
    }

    /// The ball at time t, as fractions of the frame, from the nearest frame where it was seen.
    static func ball(_ s: Signals, _ t: Double) -> (x: Float, y: Float)? {
        var lo = 0, hi = s.times.count
        while lo < hi { let m = (lo + hi) / 2; if Double(s.times[m]) < t { lo = m + 1 } else { hi = m } }
        var best: Int?
        for k in max(0, lo - 4)..<min(s.times.count, lo + 5) where s.conf[k] > 0.4 {
            if best == nil || abs(Double(s.times[k]) - t) < abs(Double(s.times[best!]) - t) { best = k }
        }
        return best.map { (s.x[$0], s.y[$0]) }
    }

    /// How far the ball is from a player's head, arms and reach, in body heights.
    static func reach(_ b: PersonBox, _ ball: (x: Float, y: Float), aspect: Float) -> Float {
        let top = b.y0 - 0.35 * b.h, bottom = b.y0 + 0.6 * b.h
        let dx = max(b.x0 - ball.x, 0, ball.x - b.x1) * aspect, dy = max(top - ball.y, 0, ball.y - bottom)
        return (dx * dx + dy * dy).squareRoot() / max(b.h, 1e-4)
    }

    static func iou(_ a: PersonBox, _ b: PersonBox) -> Float {
        let w = max(0, min(a.x1, b.x1) - max(a.x0, b.x0)), h = max(0, min(a.y1, b.y1) - max(a.y0, b.y0))
        let i = w * h
        return i / max(1e-6, a.w * a.h + b.w * b.h - i)
    }

    /// What the two teams wear, learned from the video itself.
    struct Kits {
        var main: [Float]      // the near team's usual kit, as look features
        var far: [Float]?      // the far team's kit
    }

    /// Hue counts more than brightness: a white shirt and a pink one have nearly the same average.
    static func features(_ look: [Float]) -> [Float] {
        var out = [Float]()
        for i in stride(from: 0, to: look.count, by: 3) {
            let r = look[i], g = look[i + 1], bl = look[i + 2]
            out.append(2.5 * (r - g)); out.append(2.5 * (g - bl)); out.append((r + g + bl) / 3)
        }
        return out
    }

    static func gap(_ a: [Float], _ b: [Float]) -> Float {
        var sum: Float = 0
        for k in 0..<min(a.count, b.count) { let d = a[k] - b[k]; sum += d * d }
        return sum.squareRoot()
    }

    /// The most common look in a set of people: the densest point, then the mean of what lies around it.
    static func mode(_ f: [[Float]]) -> (center: [Float], share: Float)? {
        guard f.count >= 8 else { return nil }
        var best = 0, bestN = -1
        for i in f.indices {
            var n = 0
            for j in f.indices where gap(f[i], f[j]) < 0.2 { n += 1 }
            if n > bestN { bestN = n; best = i }
        }
        var c = f[best]
        for _ in 0..<5 {
            let near = f.filter { gap($0, c) < 0.25 }
            guard !near.isEmpty else { break }
            c = (0..<c.count).map { k in near.reduce(0) { $0 + $1[k] } / Float(near.count) }
        }
        return (c, Float(bestN) / Float(f.count))
    }

    /// `frames`: the people in a sample of touch frames (with looks), and in each the one closest to the ball.
    /// The near team's kit is the most common look among those closest to the ball; the far team's is
    /// the most common look among the smaller people who do not wear the near kit.
    static func learnKits(_ frames: [(people: [PersonBox], closest: PersonBox?)]) -> Kits? {
        let picks = frames.compactMap { $0.closest?.look }.filter { $0.count == 6 }.map(features)
        guard let main = mode(picks)?.center else { return nil }
        var small = [[Float]]()
        for f in frames {
            let hs = f.people.map(\.h).sorted(by: >)
            guard hs.count > 3 else { continue }
            let ref = hs[3]
            for p in f.people where p.h >= 0.3 * ref && p.h <= 0.85 * ref {
                if let l = p.look, l.count == 6, gap(features(l), main) > 0.35 { small.append(features(l)) }
            }
        }
        if small.count > 3000 { small = stride(from: 0, to: small.count, by: small.count / 3000 + 1).map { small[$0] } }
        return Kits(main: main, far: mode(small)?.center)
    }

    /// Reach distance plus a penalty for people who are not near-team players, or nil for people who
    /// cannot be (far too small, or very big and not in the kit: someone standing in front of the camera).
    static func cost(_ p: PersonBox, reach d: Float, in people: [PersonBox], _ kits: Kits?) -> Float? {
        let hs = people.map(\.h).sorted(by: >)
        guard let ref = hs.count > 3 ? hs[3] : hs.last, p.h >= 0.45 * ref else { return nil }
        guard let kits, let look = p.look, look.count == 6 else { return p.h <= 2.2 * ref ? d : nil }
        let f = features(look), k = gap(f, kits.main)
        if k < 0.3 { return d }                              // the near kit, however big (a server close to the camera)
        guard p.h <= 2.2 * ref else { return nil }
        if let far = kits.far, gap(f, far) < 0.3 {
            // Dressed like the far team. Only a back-row player (the libero, when she wears that color)
            // may be one of ours: her feet are lower in the picture than the middle of her team's.
            let feet = people.filter { $0.look.map { $0.count == 6 && gap(features($0), kits.main) < 0.3 } ?? false }.map(\.y1).sorted()
            let back = !feet.isEmpty && p.y1 - feet[feet.count / 2] > 0.02
            return d + (back ? 0 : 0.5)
        }
        return d + max(0, (k - 0.55) * 5)                    // unlike either kit: a referee, a coach, a spectator
    }

    /// Boxes found in nearly the same place (overlap above 0.6) in at least 40% of the sampled rallies,
    /// and in at least 4 of them. On the test footage players reached at most 8 of 21 rallies this way,
    /// a line judge and a seated spectator 9 to 16.
    static func fixtures(_ frames: [(rally: Rally.ID, people: [PersonBox])]) -> [PersonBox] {
        let rallies = Set(frames.map(\.rally)).count
        let need = max(4, Int((0.4 * Double(rallies)).rounded(.up)))
        var out = [PersonBox]()
        for f in frames {
            for p in f.people where !out.contains(where: { iou($0, p) > 0.6 }) {
                let seen = Set(frames.filter { g in g.people.contains { iou($0, p) > 0.6 } }.map(\.rally))
                if seen.count >= need { out.append(p) }
            }
        }
        return out
    }

    /// Near-court players are the big boxes. Very big ones are people standing in front of the camera.
    static func nearPlayers(_ boxes: [PersonBox]) -> [PersonBox] {
        let hs = boxes.map(\.h).sorted(by: >)
        guard let ref = hs.count > 3 ? hs[3] : hs.last else { return [] }
        return boxes.filter { $0.h >= 0.45 * ref && $0.h <= 2.2 * ref }
    }

    /// A 1 or 2 digit number on the player, if the text reader finds one.
    static func number(in frame: CGImage, _ b: PersonBox) -> (String, Float)? {
        let W = CGFloat(frame.width), H = CGFloat(frame.height)
        let r = CGRect(x: CGFloat(b.x0) * W, y: CGFloat(b.y0) * H, width: CGFloat(b.w) * W, height: CGFloat(b.h) * H).intersection(CGRect(x: 0, y: 0, width: W, height: H))
        guard r.width > 8, r.height > 8, let crop = frame.cropping(to: r) else { return nil }
        let k = 3, cw = Int(r.width) * k, ch = Int(r.height) * k
        guard let ctx = CGContext(data: nil, width: cw, height: ch, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: cw, height: ch))
        guard let big = ctx.makeImage() else { return nil }
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate; req.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: big).perform([req])
        var best: (String, Float)?
        for o in req.results ?? [] {
            guard let c = o.topCandidates(1).first else { continue }
            let s = c.string.trimmingCharacters(in: .whitespaces)
            if (1...2).contains(s.count), s.allSatisfy(\.isNumber), c.confidence > (best?.1 ?? 0) { best = (s, c.confidence) }
        }
        return best
    }

    /// Average shirt and legwear color of a person.
    static func look(_ frame: CGImage, _ b: PersonBox) -> [Float]? {
        let W = CGFloat(frame.width), H = CGFloat(frame.height)
        func mean(_ y0: CGFloat, _ y1: CGFloat) -> [Float]? {
            let r = CGRect(x: (CGFloat(b.x0) + 0.3 * CGFloat(b.w)) * W, y: (CGFloat(b.y0) + y0 * CGFloat(b.h)) * H,
                           width: 0.4 * CGFloat(b.w) * W, height: (y1 - y0) * CGFloat(b.h) * H).intersection(CGRect(x: 0, y: 0, width: W, height: H))
            guard r.width >= 2, r.height >= 2, let crop = frame.cropping(to: r) else { return nil }
            var px = [UInt8](repeating: 0, count: 8 * 8 * 4)
            guard let ctx = CGContext(data: &px, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            ctx.interpolationQuality = .medium
            ctx.draw(crop, in: CGRect(x: 0, y: 0, width: 8, height: 8))
            var s = [Float](repeating: 0, count: 3)
            for i in 0..<64 { for c in 0..<3 { s[c] += Float(px[i * 4 + c]) } }
            return s.map { $0 / 64 / 255 }
        }
        guard let shirt = mean(0.15, 0.45), let legs = mean(0.5, 0.7) else { return nil }
        return shirt + legs
    }

    static func sameLook(_ a: [Float]?, _ b: [Float]) -> Bool {
        guard let a, a.count == b.count else { return false }
        // Hue counts more than brightness: a white shirt and a pink one have nearly the same average.
        func f(_ v: [Float]) -> [Float] {
            var out = [Float]()
            for i in stride(from: 0, to: v.count, by: 3) {
                let r = v[i], g = v[i + 1], bl = v[i + 2]
                out.append(2.5 * (r - g)); out.append(2.5 * (g - bl)); out.append((r + g + bl) / 3)
            }
            return out
        }
        let fa = f(a), fb = f(b)
        var sum: Float = 0
        for k in fa.indices { let d = fa[k] - fb[k]; sum += d * d }
        return sum.squareRoot() < 0.3
    }

    /// Moves each touch off people the user said never to pick (a referee, a coach, the other team).
    static func apply(ignored: [[Float]], to touches: inout [PlayerTouch]) -> Int {
        var changed = 0
        for i in touches.indices {
            let c = touches[i].candidates[touches[i].chosen]
            guard ignored.contains(where: { sameLook(c.look, $0) }) else { continue }
            if let k = touches[i].candidates.firstIndex(where: { cand in !ignored.contains { sameLook(cand.look, $0) } }) {
                touches[i].chosen = k; touches[i].number = nil
            } else { touches[i].hidden = true }
            touches[i].player = nil; changed += 1
        }
        return changed
    }

    /// A small picture of the player with some room around, for the grid.
    static func thumb(_ frame: CGImage, _ b: PersonBox) -> Data? {
        let W = CGFloat(frame.width), H = CGFloat(frame.height)
        let bw = CGFloat(b.w) * W, bh = CGFloat(b.h) * H
        let side = max(bh * 1.5, bw * 1.8)
        let cx = CGFloat(b.x0 + b.x1) / 2 * W, cy = CGFloat(b.y0) * H + bh * 0.42
        let r = CGRect(x: cx - side * 0.5, y: cy - side * 0.5, width: side, height: side).intersection(CGRect(x: 0, y: 0, width: W, height: H))
        guard r.width > 8, r.height > 8, let crop = frame.cropping(to: r) else { return nil }
        let outH = 260, outW = max(1, Int(CGFloat(outH) * r.width / r.height))
        guard let ctx = CGContext(data: nil, width: outW, height: outH, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: outW, height: outH))
        // Outline the player, so it is clear who is meant when two stand together.
        let sx = CGFloat(outW) / r.width, sy = CGFloat(outH) / r.height
        let box = CGRect(x: (CGFloat(b.x0) * W - r.minX) * sx, y: CGFloat(outH) - (CGFloat(b.y1) * H - r.minY) * sy, width: bw * sx, height: bh * sy)
        ctx.setStrokeColor(CGColor(red: 1, green: 0.85, blue: 0, alpha: 0.9)); ctx.setLineWidth(2)
        ctx.stroke(box)
        guard let img = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: img).representation(using: .jpeg, properties: [.compressionFactor: 0.7])
    }

    /// Finds the touching player for every near-court touch of the kept rallies.
    static func scan(video: URL, rallies: [Rally], signals: Signals, thumbs: URL, range: ClosedRange<Double>? = nil,
                     progress: @escaping (Double) -> Void) async throws -> [PlayerTouch] {
        guard let m = PersonDetector.modelURL() else { throw ScanError.noModel }
        let det = try PersonDetector(url: m)
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: video))
        gen.requestedTimeToleranceBefore = .zero; gen.requestedTimeToleranceAfter = .zero
        gen.appliesPreferredTrackTransform = true
        try? FileManager.default.removeItem(at: thumbs)
        try FileManager.default.createDirectory(at: thumbs, withIntermediateDirectories: true)
        var todo = [(Rally.ID, Touch)]()
        for r in rallies.filter(\.keep).sorted(by: { $0.start < $1.start }) {
            for t in r.touches ?? [] where t.near == true && t.action != "floor" && (range?.contains(t.t) ?? true) { todo.append((r.id, t)) }
        }
        // First a quick look at every third touch, to learn what the two teams wear.
        var raw = [(rally: Rally.ID, ball: (x: Float, y: Float), aspect: Float, people: [PersonBox])]()
        let sampleEvery = max(1, min(3, todo.count / 60))
        for (n, (rally, touch)) in todo.enumerated() where n % sampleEvery == 0 {
            try Task.checkCancellation()
            progress(0.1 * Double(n) / Double(max(1, todo.count)))
            guard let b0 = ball(signals, touch.t),
                  let mid = try? await gen.image(at: CMTime(seconds: touch.t, preferredTimescale: 600)).image else { continue }
            let people = try det.detect(mid).map { p -> PersonBox in var p = p; p.look = look(mid, p); return p }
            raw.append((rally, b0, Float(mid.width) / Float(mid.height), people))
        }
        // People who stand in the same spot through much of the match (line judges, seated spectators,
        // a coach on a chair) are never the toucher: players move between rallies.
        let fixtures = fixtures(raw.map { ($0.rally, $0.people) })
        let notFixed = { (p: PersonBox) in !fixtures.contains { iou($0, p) > 0.6 } }
        var samples = [(people: [PersonBox], closest: PersonBox?)]()
        for f in raw {
            let people = f.people.filter(notFixed)
            samples.append((people, nearPlayers(people).min { reach($0, f.ball, aspect: f.aspect) < reach($1, f.ball, aspect: f.aspect) }))
        }
        let kits = learnKits(samples)

        var out = [PlayerTouch]()
        for (n, (rally, touch)) in todo.enumerated() {
            try Task.checkCancellation()
            progress(0.1 + 0.9 * Double(n) / Double(max(1, todo.count)))
            guard let b0 = ball(signals, touch.t) else { continue }
            let step = 1.0 / 15
            guard let mid = try? await gen.image(at: CMTime(seconds: touch.t, preferredTimescale: 600)).image else { continue }
            let aspect = Float(mid.width) / Float(mid.height)
            let people = try det.detect(mid).filter(notFixed).map { p -> PersonBox in var p = p; p.look = look(mid, p); return p }
            var dist = people.map { reach($0, b0, aspect: aspect) }
            var frames: [(CGImage, [PersonBox?])] = [(mid, people.map { Optional($0) })]
            for dt in [-step, step] {
                guard let f = try? await gen.image(at: CMTime(seconds: max(0, touch.t + dt), preferredTimescale: 600)).image,
                      let b = ball(signals, touch.t + dt) else { continue }
                let others = try det.detect(f)
                var same = [PersonBox?]()
                for (i, p) in people.enumerated() {
                    let o = others.max { iou($0, p) < iou($1, p) }
                    if let o, iou(o, p) > 0.3 { dist[i] = min(dist[i], reach(o, b, aspect: aspect)); same.append(o) } else { same.append(nil) }
                }
                frames.append((f, same))
            }
            var costs = [Int: Float]()
            for i in people.indices { if let c = cost(people[i], reach: dist[i], in: people, kits) { costs[i] = c } }
            let order = costs.keys.sorted { (costs[$0]!, $0) < (costs[$1]!, $1) }.prefix(4)
            guard !order.isEmpty else { continue }
            var item = PlayerTouch(rally: rally, t: touch.t, action: touch.action,
                                   candidates: order.map { i in var p = people[i]; p.reach = costs[i]; return p })
            // Jersey number of the first choice: at the touch she often has her arms up or is side-on,
            // so follow her for a second each way and read the number in every frame.
            var votes = [String: Float]()
            func read(_ f: CGImage, _ b: PersonBox) {
                if let (s, c) = number(in: f, b) { votes[s, default: 0] += s.count == 2 ? c : 0.6 * c }
            }
            for (f, same) in frames { if let b = same[order.first!] { read(f, b) } }
            for dir in [-1.0, 1.0] {
                var cur = people[order.first!]
                for k in 1...8 {
                    let tt = touch.t + dir * (step + Double(k) * 0.125)
                    guard tt > 0, let f = try? await gen.image(at: CMTime(seconds: tt, preferredTimescale: 600)).image else { break }
                    let c = try det.detect(f).sorted { iou($0, cur) > iou($1, cur) }
                    // Stop when she is lost or when two people fit equally well.
                    guard let best = c.first, iou(best, cur) >= 0.35, c.count < 2 || iou(c[1], cur) <= 0.7 * iou(best, cur) else { break }
                    cur = best; read(f, best)
                }
            }
            if !votes.isEmpty { item.votes = votes }
            item.number = votes.max { $0.value < $1.value }?.key
            for (k, i) in order.enumerated() { try? thumb(mid, people[i])?.write(to: thumbs.appendingPathComponent("\(item.id)_\(k).jpg")) }
            out.append(item)
        }
        progress(1)
        return out
    }
}

extension PlayerTouch {
    /// How strongly the number `n` was read here, and the strongest other number. A single digit read
    /// is weak evidence for a two-digit number that contains it (hair often hides one digit).
    func evidence(for n: String) -> (mine: Float, other: Float) {
        guard let votes else { return (0, 0) }
        var mine = votes[n] ?? 0, other: Float = 0
        for (s, w) in votes where s != n {
            if n.count == 2, s.count == 1, n.contains(s) { mine += 0.5 * w } else { other = max(other, w) }
        }
        return (mine, other)
    }
    /// Read clearly as `n`: right about four times in five.
    func strongly(_ n: String) -> Bool { let e = evidence(for: n); return e.mine >= 3 && e.mine >= 2.5 * e.other }
    /// Read clearly as some other number.
    func clearlyNot(_ n: String) -> Bool { let e = evidence(for: n); return e.other >= 2 && e.other >= 2.5 * e.mine }
}

extension Store {
    static func playersURL(_ v: URL) -> URL { dir().appendingPathComponent(key(v) + ".players.json") }
    static func thumbsURL(_ v: URL) -> URL { dir().appendingPathComponent(key(v) + ".players", isDirectory: true) }
    static func ignoredURL(_ v: URL) -> URL { dir().appendingPathComponent(key(v) + ".ignored.json") }
    static func loadIgnored(_ v: URL) -> [[Float]] {
        (try? Data(contentsOf: ignoredURL(v))).flatMap { try? JSONDecoder().decode([[Float]].self, from: $0) } ?? []
    }
    static func saveIgnored(_ l: [[Float]], for v: URL) { try? JSONEncoder().encode(l).write(to: ignoredURL(v), options: .atomic) }
    static func loadPlayers(_ v: URL) -> [PlayerTouch] {
        (try? Data(contentsOf: playersURL(v))).flatMap { try? JSONDecoder().decode([PlayerTouch].self, from: $0) } ?? []
    }
    static func save(_ p: [PlayerTouch], for v: URL) { try? JSONEncoder().encode(p).write(to: playersURL(v), options: .atomic) }
}

// MARK: Window

struct PlayersView: View {
    @EnvironmentObject var state: AppState
    @State private var action: ActionFilter = .attack
    @State private var onlyMine = false
    @State private var hideOthers = true
    static let windowTitle = "Player Reel"

    private var name: String { state.playerName.trimmingCharacters(in: .whitespaces) }
    private var numeric: Bool { !name.isEmpty && name.allSatisfy(\.isNumber) }
    /// With a jersey number typed: touches read clearly as another number are hidden, and the rest
    /// are in order of how likely they are this player (her number read, then nothing read, then
    /// a weak read of another number).
    private var shown: [PlayerTouch] {
        var list = state.players.filter { $0.hidden != true && action.matches($0.action) && (!onlyMine || $0.player == name) }
        guard numeric else { return list }
        if hideOthers { list = list.filter { $0.player == name || !$0.clearlyNot(name) } }
        func rank(_ t: PlayerTouch) -> Float {
            let e = t.evidence(for: name)
            return e.mine > 0 || e.other > 0 ? e.mine - e.other : -0.01
        }
        return list.sorted { (rank($0), $1.t) > (rank($1), $0.t) }
    }
    private var hiddenCount: Int {
        guard numeric else { return 0 }
        return state.players.filter { $0.hidden != true && action.matches($0.action) && $0.player != name && $0.clearlyNot(name) }.count
    }
    private var mine: [PlayerTouch] { state.players.filter { !name.isEmpty && $0.player == name && action.matches($0.action) } }
    /// Touches not yet given to this player whose jersey number was read clearly as the typed number.
    private var readAsName: [PlayerTouch] {
        guard numeric else { return [] }
        return state.players.filter { $0.hidden != true && $0.player == nil && action.matches($0.action) && $0.strongly(name) }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            CameraNotice()
            if state.videoURL == nil {
                Text("Open a video in the main window first.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if state.players.isEmpty {
                VStack(spacing: 10) {
                    Text("Find the player at every touch on the near court.").font(.title3)
                    Text("This looks at a few frames around each touch and takes a few minutes per match. Only the court closer to the camera is covered: players on the far court are too small and too often hidden to pick out reliably.")
                        .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 460)
                    Button("Find Players") { state.findPlayers() }.controlSize(.large).buttonStyle(.borderedProminent).disabled(state.busy != nil)
                    if state.busy != nil { ProgressView(value: state.progress).frame(width: 260); Text(state.busy ?? "").foregroundStyle(.secondary) }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150, maximum: 200), spacing: 8)], spacing: 8) {
                        ForEach(shown) { touch in PlayerTile(touch: touch, name: name) }
                    }.padding(10)
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text("Player").font(.headline)
            TextField("name or number", text: $state.playerName).textFieldStyle(.roundedBorder).frame(width: 130)
                .help("Type the player's name or jersey number, then click every picture that shows this player")
            Picker("", selection: $action) { ForEach(ActionFilter.allCases) { Text($0.rawValue).tag($0) } }.labelsHidden().fixedSize()
            Toggle("Only this player", isOn: $onlyMine).toggleStyle(.checkbox)
            if numeric, hiddenCount > 0 || !hideOthers {
                Toggle("Hide other numbers", isOn: $hideOthers).toggleStyle(.checkbox)
                    .help("\(hiddenCount) touches where another jersey number was read clearly are left out")
            }
            if !readAsName.isEmpty {
                Button("Add \(readAsName.count) read as \(name)") { state.assign(readAsName.map(\.id), to: name) }
                    .help("Touches where the app read this jersey number. Check them afterwards: hair often hides a digit.")
            }
            Spacer()
            Text("\(mine.count) of \(shown.count) \(action.noun)").foregroundStyle(.secondary).monospacedDigit()
            Menu("Export Reel") {
                Button("As One Video...") { state.exportPlayerReel(mine, action: action) }
                Button("As MP4...") { state.exportPlayerReel(mine, action: action, reencode: true) }
            }.fixedSize().disabled(mine.isEmpty || state.busy != nil)
            if !state.ignoredLooks.isEmpty {
                Button("Forget Ignored People") { state.forgetIgnored() }.help("Bring back the people marked as never to pick. Run Find Again afterwards.")
            }
            Button("Find Again") { state.findPlayers() }.disabled(state.busy != nil || state.videoURL == nil)
                .help("Look for the players again, for example after fixing touches. Players already picked are kept where the touch is still there.")
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }
}

struct PlayerTile: View {
    @EnvironmentObject var state: AppState
    let touch: PlayerTouch
    let name: String

    var body: some View {
        let mine = !name.isEmpty && touch.player == name
        VStack(spacing: 3) {
            ZStack(alignment: .topTrailing) {
                if let img = state.playerThumb(touch) {
                    Image(nsImage: img).resizable().aspectRatio(contentMode: .fit)
                } else {
                    Rectangle().fill(.quaternary).aspectRatio(1, contentMode: .fit)
                }
                if let n = touch.number { Text(n).font(.caption.bold()).padding(.horizontal, 5).padding(.vertical, 1).background(.black.opacity(0.6)).foregroundStyle(.white).clipShape(Capsule()).padding(4) }
            }
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(mine ? Color.accentColor : .clear, lineWidth: 3))
            HStack(spacing: 4) {
                Text(touch.action).font(.caption)
                Text(clock(touch.t)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                if let p = touch.player { Text(p).font(.caption.bold()).foregroundStyle(mine ? Color.accentColor : .secondary).lineLimit(1) }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard !name.isEmpty else { state.errorMessage = "Type the player's name or number first."; return }
            state.assign([touch.id], to: mine ? nil : name)
        }
        .contextMenu {
            Button("Show in Video") { state.showMoment(touch.t) }
            if touch.candidates.count > 1 { Button("Wrong Person: Show the Next Closest") { state.nextCandidate(touch.id) } }
            if touch.player != nil { Button("Clear Player") { state.assign([touch.id], to: nil) } }
            Divider()
            Button("Never Pick This Person (Referee, Coach, Other Team)") { state.neverPick(touch.id) }
        }
        .help("Click if this is the player. Right-click for more.")
    }
}

struct PlayersButton: View {
    @EnvironmentObject var state: AppState
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Player Reel...") { openWindow(id: "players") }.disabled(state.videoURL == nil)
    }
}
