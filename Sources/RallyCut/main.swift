import SwiftUI
import Foundation
import AVFoundation

// Command-line mode (used for testing): RallyCut --analyze <video> --out <json> [--start s --dur s]
let args = CommandLine.arguments
func arg(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
if let path = arg("--touches"), let a = arg("--start").flatMap(Double.init), let b = arg("--end").flatMap(Double.init) {
    // Print the named touches of one rally from a saved Signals JSON (used while tuning).
    let sig = try JSONDecoder().decode(Signals.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    print(Contacts.touches(sig, start: a, end: b).map { String(format: "%.1f:%@", $0.t - a, $0.action) }.joined(separator: " "))
    exit(0)
}
if let video = arg("--players-test"), let out = arg("--out"),
   let a = arg("--from").flatMap(Double.init), let b = arg("--to").flatMap(Double.init),
   let sig = try arg("--signals").map({ try JSONDecoder().decode(Signals.self, from: Data(contentsOf: URL(fileURLWithPath: $0))) }) ?? Store.loadSignals(URL(fileURLWithPath: video)) {
    // Find the touching players for the saved rallies of a video inside a time window (used for checking).
    // Without --signals, the analysis saved by the app (or by --analyze --save) is used.
    let url = URL(fileURLWithPath: video), done = DispatchSemaphore(value: 0)
    Task {
        do {
            let t0 = Date()
            var found = try await PlayerScanner.scan(video: url, rallies: Store.loadRallies(url) ?? [], signals: sig,
                                                     thumbs: URL(fileURLWithPath: out + ".thumbs"), range: a...b, progress: { _ in })
            // --ignore <touch number>,...: mark the person picked at those touches as never to pick.
            let ignored = (arg("--ignore") ?? "").split(separator: ",").compactMap { Int($0) }.compactMap { found[$0].candidates[0].look }
            if !ignored.isEmpty { print("moved", PlayerScanner.apply(ignored: ignored, to: &found), "touches off ignored people") }
            try JSONEncoder().encode(found).write(to: URL(fileURLWithPath: out))
            print(found.count, "touches,", String(format: "%.1f s,", Date().timeIntervalSince(t0)), found.filter { $0.number != nil }.count, "with a number")
        } catch { print("failed:", error.localizedDescription) }
        done.signal()
    }
    done.wait()
    exit(0)
}
if let path = arg("--path"), let sigPath = arg("--signals"), let out = arg("--out") {
    // Rebuild the ball track from saved peaks (RALLYCUT_PEAKS_OUT): --path <peaks> --signals <json> --out <json>
    var sig = try JSONDecoder().decode(Signals.self, from: Data(contentsOf: URL(fileURLWithPath: sigPath)))
    let peaks = try BallPeaks(contentsOf: URL(fileURLWithPath: path))
    guard peaks.frames == sig.times.count else { print("the peaks and the signals have different frame counts"); exit(1) }
    let seen = sig.conf.filter { $0 > 0.5 }.count, t0 = Date()
    let before = sig
    BallPath.apply(peaks, to: &sig)
    let secs = Date().timeIntervalSince(t0)
    var moved = 0, lost = 0
    for i in sig.times.indices where before.conf[i] > 0.5 {
        if sig.conf[i] == 0 { lost += 1 } else if hypot((sig.x[i] - before.x[i]) * 1920, (sig.y[i] - before.y[i]) * 1080) > 40 { moved += 1 }
    }
    try JSONEncoder().encode(sig).write(to: URL(fileURLWithPath: out))
    print(String(format: "%d frames, %d with a ball; path moved %.2f%% and dropped %.2f%% of them in %.2f s", sig.times.count, seen,
                 100 * Double(moved) / Double(max(1, seen)), 100 * Double(lost) / Double(max(1, seen)), secs))
    exit(0)
}
if let path = arg("--rally-stats") {
    // Counts for a saved rally list, as JSON: --rally-stats <rallies json>
    let all = try JSONDecoder().decode([Rally].self, from: Data(contentsOf: URL(fileURLWithPath: path))), kept = all.filter(\.keep)
    var codes = [String: Int]()
    for w in kept.flatMap(\.warnings) { codes[w.code, default: 0] += 1 }
    let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
    struct Stats: Encodable { var rallies, kept, unwhistled, touches, keptWithWarnings, warnings: Int; var keptSeconds: Double; var warningCodes: [String: Int] }
    print(String(data: try enc.encode(Stats(rallies: all.count, kept: kept.count, unwhistled: all.filter { !$0.whistled }.count, touches: kept.reduce(0) { $0 + $1.touchCount },
        keptWithWarnings: kept.filter { !$0.warnings.isEmpty }.count, warnings: kept.reduce(0) { $0 + $1.warnings.count },
        keptSeconds: kept.reduce(0) { $0 + $1.duration }, warningCodes: codes)), encoding: .utf8)!)
    exit(0)
}
if let path = arg("--segment") {
    // Re-segment a saved Signals JSON (used while tuning).
    let sig = try JSONDecoder().decode(Signals.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    // Tuning: SEG_SERVE_LEAD, SEG_SERVE_AFTER, SEG_END_LAG override the segmenter's whistle windows.
    var sp = Segmenter.Params(); let env = ProcessInfo.processInfo.environment
    if let v = env["SEG_SERVE_LEAD"].flatMap(Double.init) { sp.serveLead = v }
    if let v = env["SEG_SERVE_AFTER"].flatMap(Double.init) { sp.serveAfter = v }
    if let v = env["SEG_END_LAG"].flatMap(Double.init) { sp.endLag = v }
    let r = Segmenter.segment(sig, sp)
    if let v = arg("--for") {   // seed the app's saved analysis for this video; never overwrite an edited rally list
        let url = URL(fileURLWithPath: v)
        Store.save(sig, for: url)
        if Store.loadRallies(url) == nil { Store.save(r, for: url) }
    }
    for (i, r) in r.enumerated() {
        let serve = r.touches?.first?.near.map { $0 ? "N" : "F" } ?? "-"
        let seq = (r.touches ?? []).map { "\($0.action.prefix(2))\($0.near.map { $0 ? "n" : "f" } ?? "")" }.joined(separator: " ")
        print(String(format: "%3d %8.1f-%8.1f %@ serve=%@ %@", i + 1, r.start, r.end, r.whistled ? "SE" : "?", serve, seq))
    }
    for sum in Scoring.summary(r, Scoring.lines(r)) {
        print("set \(sum.number): points near \(sum.points.near) far \(sum.points.far), attacks \(sum.attacks.near)/\(sum.attacks.far), blocks \(sum.blocks.near)/\(sum.blocks.far)")
    }
    if let out = arg("--rallies-json") { try JSONEncoder().encode(r).write(to: URL(fileURLWithPath: out)) }
    let kept = r.filter(\.keep)
    print("\(kept.count) kept rallies (+\(r.count - kept.count) unwhistled), \(clock(kept.reduce(0) { $0 + $1.duration })) of \(clock(sig.duration))")
    exit(0)
}
if let path = arg("--moments-test"), let out = arg("--out") {
    // Exports matching moments of the saved rallies: --moments-test <video> --action Attacks --court "Far court" --out <file> [--limit n]
    let action = ActionFilter(rawValue: arg("--action") ?? "") ?? .attack, court = CourtFilter(rawValue: arg("--court") ?? "") ?? .either
    let kept = (Store.loadRallies(URL(fileURLWithPath: path)) ?? []).filter(\.keep)
    let found = Moments.find(in: kept, action: action, court: court)
    var clips = Moments.merged(found)
    print("\(found.count) moments in \(clips.count) clips, \(clock(clips.reduce(0) { $0 + $1.end - $1.start })) in total")
    if let n = arg("--limit").flatMap(Int.init) { clips = Array(clips.prefix(n)) }
    let sem = DispatchSemaphore(value: 0)
    Task {
        do {
            let ranges = clips.map { CMTimeRange(start: CMTime(seconds: $0.start, preferredTimescale: 600), end: CMTime(seconds: $0.end, preferredTimescale: 600)) }
            try await Exporter.joined(asset: AVURLAsset(url: URL(fileURLWithPath: path)), ranges: ranges, to: URL(fileURLWithPath: out), reencode: false, progress: { _ in })
            print("exported \(clips.count) clips")
        } catch { print("error: \(error.localizedDescription)") }
        sem.signal()
    }
    sem.wait()
    exit(0)
}
if let out = arg("--notice-test") {
    // Draws the camera notice strip to a PNG: --notice-test <png>
    MainActor.assumeIsolated {
        let state = AppState()
        state.camera = CameraCheck(height: 0.9, moving: 0, frames: 30)
        let r = ImageRenderer(content: VStack(spacing: 0) { CameraNotice() }.environmentObject(state).frame(width: 900).background(Color.white))
        r.scale = 2
        if let img = r.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) {
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
            print("drawn \(Int(img.size.width)) x \(Int(img.size.height))")
        } else { print("nothing drawn") }
    }
    exit(0)
}
if let path = arg("--camera-test") {
    // Camera spot check on the saved rallies of a video: --camera-test <video>
    let sem = DispatchSemaphore(value: 0)
    Task {
        do {
            let t0 = Date()
            let c = try await CameraChecker.check(video: URL(fileURLWithPath: path), rallies: Store.loadRallies(URL(fileURLWithPath: path)) ?? [], signals: Store.loadSignals(URL(fileURLWithPath: path)))
            print("frames \(c.frames) size \(c.size.map { String(format: "%.3f", $0) } ?? "-") height \(c.height.map { String(format: "%.2f", $0) } ?? "-") moving \(c.moving.map { String(format: "%.2f", $0) } ?? "-") in \(Int(Date().timeIntervalSince(t0)))s")
            print(c.notice ?? "no notice")
        } catch { print("error: \(error.localizedDescription)") }
        sem.signal()
    }
    sem.wait()
    exit(0)
}
if let path = arg("--export-test"), let out = arg("--out") {
    // Joins a few fixed ranges, to check the exporter: --export-test <video> --out <file> [--reencode]
    let sem = DispatchSemaphore(value: 0)
    Task {
        do {
            // With --all, export every kept rally saved for this video; otherwise three fixed ranges.
            let saved = args.contains("--all") ? (Store.loadRallies(URL(fileURLWithPath: path)) ?? []).filter(\.keep).map { ($0.start, $0.end) } : []
            let ranges = (saved.isEmpty ? [(1745.2, 1756.6), (1768.3, 1778.3), (1794.8, 1805.7)] : saved).map {
                CMTimeRange(start: CMTime(seconds: $0.0, preferredTimescale: 600), end: CMTime(seconds: $0.1, preferredTimescale: 600))
            }
            let t0 = Date()
            try await Exporter.joined(asset: AVURLAsset(url: URL(fileURLWithPath: path)), ranges: ranges,
                                      to: URL(fileURLWithPath: out), reencode: args.contains("--reencode"), progress: { _ in })
            print("exported in \(String(format: "%.1f", Date().timeIntervalSince(t0)))s")
        } catch { print("error: \(error.localizedDescription)") }
        sem.signal()
    }
    sem.wait()
    exit(0)
}
if let path = arg("--analyze") {
    let sem = DispatchSemaphore(value: 0)
    Task {
        do {
            var range: CMTimeRange? = nil
            if let s = arg("--start").flatMap(Double.init), let d = arg("--dur").flatMap(Double.init) {
                range = CMTimeRange(start: CMTime(seconds: s, preferredTimescale: 600), duration: CMTime(seconds: d, preferredTimescale: 600))
            }
            let t0 = Date()
            var last = 0.0
            let sig = try await Analyzer.analyze(url: URL(fileURLWithPath: path), range: range, progress: { p in
                if p - last > 0.1 { last = p; FileHandle.standardError.write("progress \(Int(p * 100))%\n".data(using: .utf8)!) }
            }, isCancelled: { false })
            let secs = Date().timeIntervalSince(t0)
            print("frames \(sig.times.count) whistles \(sig.whistles.count) in \(String(format: "%.1f", secs))s = \(Int(Double(sig.times.count) / secs)) fps")
            if let out = arg("--out") { try JSONEncoder().encode(sig).write(to: URL(fileURLWithPath: out)) }
            // With --save, store the analysis and rallies as the app would after opening the video.
            if args.contains("--save") {
                let url = URL(fileURLWithPath: path)
                Store.save(sig, for: url)
                if Store.loadRallies(url) == nil {
                    var r = Segmenter.segment(sig); Segmenter.addTouches(to: &r, from: sig); Store.save(r, for: url)
                }
            }
            for (i, r) in Segmenter.segment(sig).enumerated() { print(String(format: "%3d %8.1f-%8.1f %@", i + 1, r.start, r.end, r.whistled ? "SE" : "?")) }
        } catch { print("error: \(error.localizedDescription)") }
        sem.signal()
    }
    sem.wait()
    exit(0)
}
RallyCutApp.main()
