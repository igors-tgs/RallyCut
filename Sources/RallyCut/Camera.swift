import AVFoundation
import SwiftUI
import Vision

/// A quick look at where the camera stood, so the app can say when its results are more of a guess.
/// See "Recording tips" in the README for why these two things matter.
struct CameraCheck: Codable, Equatable {
    /// Camera height in player heights (about 1 = head height), from how the feet of near and far
    /// people line up in the picture. Nil when too few frames had enough people to tell.
    var height: Double?
    /// Share of rallies during which the picture was panned.
    var moving: Double?
    /// Height of a typical person on court, as a share of the picture height.
    var size: Double?
    var frames = 0

    static let lowBelow = 1.35      // about 7.5 ft for a 5 ft 7 player
    static let movingAbove = 0.25

    var low: Bool { height.map { $0 < Self.lowBelow } ?? false }
    var moves: Bool { moving.map { $0 > Self.movingAbove } ?? false }
    var feet: Int? { height.map { Int(($0 * 5.6).rounded()) } }

    /// What to tell the user, or nil when the camera spot looks fine (or could not be judged).
    var notice: String? {
        var parts = [String]()
        if low, let feet { parts.append("the camera looks low (about \(feet) ft up)") }
        if moves { parts.append("the camera moves during play") }
        guard !parts.isEmpty else { return nil }
        let what = parts.joined(separator: " and ")
        return "In this video \(what). Expect more mistakes than usual: missed blocks, wrong courts and wrong player picks. Check the results before you trust them."
    }
}

enum CameraChecker {
    /// Median of the slopes between every pair of points: a line fit that ignores a few odd points.
    static func slope(_ pts: [(x: Double, y: Double)]) -> Double? {
        var s = [Double]()
        for i in pts.indices { for j in pts.indices where j > i && abs(pts[i].x - pts[j].x) > 0.03 {
            s.append((pts[i].y - pts[j].y) / (pts[i].x - pts[j].x))
        } }
        guard s.count >= 6 else { return nil }
        return s.sorted()[s.count / 2]
    }

    /// For people standing on one floor, feet height in the picture = horizon + (camera height / person height) x box height.
    static func height(_ people: [PersonBox]) -> Double? {
        let p = people.filter { $0.score >= 0.5 && $0.y1 < 0.97 && $0.y0 > 0.02 && $0.y1 - $0.y0 > 0.05 && ($0.y1 - $0.y0) > 1.3 * ($0.x1 - $0.x0) }
        guard p.count >= 5, let lo = p.map({ $0.y1 - $0.y0 }).min(), let hi = p.map({ $0.y1 - $0.y0 }).max(), hi > 1.5 * lo else { return nil }
        return slope(p.map { (Double($0.y1 - $0.y0), Double($0.y1)) })
    }

    /// Share of rallies in which the background drifted more than 5% of the picture (a pan, not a shake),
    /// from the picture shift the analysis already measured for every frame.
    static func moving(_ s: Signals, _ rallies: [Rally]) -> Double? {
        guard s.cx.count == s.times.count, !s.cx.isEmpty else { return nil }
        var moved = 0, n = 0
        for r in rallies {
            var x: Float = 0, y: Float = 0, lo = SIMD2<Float>(0, 0), hi = SIMD2<Float>(0, 0), count = 0
            var i = s.times.partitioningIndex { Double($0) >= r.start }
            while i < s.times.count, Double(s.times[i]) <= r.end {
                x += s.cx[i]; y += s.cy[i]; count += 1
                lo = pointwiseMin(lo, SIMD2(x, y)); hi = pointwiseMax(hi, SIMD2(x, y)); i += 1
            }
            guard count >= 30 else { continue }
            n += 1
            if max(hi.x - lo.x, hi.y - lo.y) > 0.05 { moved += 1 }
        }
        return n >= 8 ? Double(moved) / Double(n) : nil
    }

    static func check(video: URL, rallies: [Rally], signals: Signals?, samples: Int = 30) async throws -> CameraCheck {
        guard let m = PersonDetector.modelURL() else { throw PlayerScanner.ScanError.noModel }
        let det = try PersonDetector(url: m)
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: video))
        gen.requestedTimeToleranceBefore = .zero; gen.requestedTimeToleranceAfter = .zero
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 960, height: 960)
        // One moment in the middle of evenly spread rallies.
        let kept = rallies.filter { $0.keep && $0.duration > 4 }.sorted { $0.start < $1.start }
        guard !kept.isEmpty else { return CameraCheck() }
        let stride = max(1, kept.count / samples)
        var heights = [Double](), sizes = [Double](), n = 0
        for (i, r) in kept.enumerated() where i % stride == 0 {
            try Task.checkCancellation()
            guard let a = try? await gen.image(at: CMTime(seconds: (r.start + r.end) / 2, preferredTimescale: 600)).image else { continue }
            n += 1
            let people = try det.detect(a)
            if let h = height(people) { heights.append(h) }
            // Size of the people on court: the middle one of everybody standing clear of the picture's edge.
            let tall = people.filter { $0.score >= 0.5 && $0.y1 < 0.97 && ($0.y1 - $0.y0) > 1.3 * ($0.x1 - $0.x0) }.map { Double($0.y1 - $0.y0) }.sorted()
            if tall.count >= 5 { sizes.append(tall[tall.count / 2]) }
        }
        var c = CameraCheck(frames: n)
        if heights.count >= 8 { c.height = heights.sorted()[heights.count / 2] }
        if sizes.count >= 8 { c.size = sizes.sorted()[sizes.count / 2] }
        if let signals { c.moving = moving(signals, kept) }
        return c
    }
}

extension Array {
    /// Index of the first element for which the test holds, in an array where it holds from some point on.
    func partitioningIndex(where test: (Element) -> Bool) -> Int {
        var lo = 0, hi = count
        while lo < hi { let mid = (lo + hi) / 2; if test(self[mid]) { hi = mid } else { lo = mid + 1 } }
        return lo
    }
}

extension Store {
    static func cameraURL(_ v: URL) -> URL { dir().appendingPathComponent(key(v) + ".camera.json") }
    static func loadCamera(_ v: URL) -> CameraCheck? {
        (try? Data(contentsOf: cameraURL(v))).flatMap { try? JSONDecoder().decode(CameraCheck.self, from: $0) }
    }
    static func save(_ c: CameraCheck, for v: URL) { try? JSONEncoder().encode(c).write(to: cameraURL(v), options: .atomic) }
}

/// A yellow strip shown when the camera spot makes the results less sure.
struct CameraNotice: View {
    @EnvironmentObject var state: AppState
    @Environment(\.openWindow) private var openWindow
    @AppStorage("hideCameraNotice") private var never = false

    var body: some View {
        if !never, !state.cameraNoticeClosed, let text = state.camera?.notice {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button("Why?") { openWindow(id: "tips") }.help("Open Recording Tips: where to put the camera")
                Menu("Hide") {
                    Button("For This Video") { state.cameraNoticeClosed = true }
                    Button("For Every Video") { never = true }
                }.fixedSize().help("Hide this notice. Help > Show Camera Notices brings it back.")
            }
            .controlSize(.small)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(Color.yellow.opacity(0.15))
            Divider()
        }
    }
}

/// Help menu item that brings the notice back after "Don't Show Again".
struct CameraNoticeToggle: View {
    @AppStorage("hideCameraNotice") private var never = false
    var body: some View { Toggle("Show Camera Notices", isOn: Binding(get: { !never }, set: { never = !$0 })) }
}
