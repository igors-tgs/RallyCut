import AVFoundation
import Accelerate
import CoreML

/// Raw per-frame ball observations and whistle events for one video.
struct Signals: Codable {
    var times: [Float] = []   // presentation time of each analyzed frame (s)
    var conf: [Float] = []    // peak heat-map value 0...1
    var x: [Float] = []       // peak position, fraction of frame width
    var y: [Float] = []       // peak position, fraction of frame height
    var r: [Float] = []       // ball radius at the peak, fraction of frame width (bigger = closer to the camera)
    /// How far the background moved in the picture since the previous frame (camera pan and shake),
    /// as fractions of frame width and height. Empty in analyses saved before this was recorded.
    var cx: [Float] = []
    var cy: [Float] = []
    var whistles: [Whistle] = []
    var duration: Double = 0
    /// Height of the picture over its width, as it is shown. nil in analyses saved before this was
    /// recorded, which are taken to be 16:9.
    var shape: Float?

    init() {}
    /// Analyses saved before ball size was recorded have no `r`; they still load, without team sides.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        times = try c.decode([Float].self, forKey: .times)
        conf = try c.decode([Float].self, forKey: .conf)
        x = try c.decode([Float].self, forKey: .x)
        y = try c.decode([Float].self, forKey: .y)
        r = try c.decodeIfPresent([Float].self, forKey: .r) ?? []
        cx = try c.decodeIfPresent([Float].self, forKey: .cx) ?? []
        cy = try c.decodeIfPresent([Float].self, forKey: .cy) ?? []
        whistles = try c.decode([Whistle].self, forKey: .whistles)
        duration = try c.decode(Double.self, forKey: .duration)
        shape = try c.decodeIfPresent(Float.self, forKey: .shape)
    }
    var hasBallSize: Bool { r.count == times.count && !r.isEmpty }
    var hasCamera: Bool { cx.count == times.count && cy.count == times.count && !cx.isEmpty }
    /// Turns a distance measured in frame heights into frame widths.
    var heightOverWidth: Double { shape.map(Double.init).flatMap { $0 > 0.2 && $0 < 5 ? $0 : nil } ?? 9.0 / 16.0 }

    /// Analyzed frames per second, on average over the video.
    var frameRate: Double? {
        guard times.count > 1, let a = times.first, let b = times.last, b > a else { return nil }
        return Double(times.count - 1) / Double(b - a)
    }

    /// True when the frames come at a steady pace (not a phone's variable rate).
    private func evenlySpaced(_ fps: Double) -> Bool {
        let n = times.count, step = Swift.max(1, (n - 1) / 2000)
        var gaps = [Double]()
        for i in stride(from: 1, to: n, by: step) { gaps.append(Double(times[i] - times[i - 1])) }
        guard !gaps.isEmpty else { return false }
        gaps.sort()
        // The usual gap is the nominal one, and nearly all gaps are alike (a few dropped frames aside).
        let lo = gaps[gaps.count / 20], hi = gaps[gaps.count - 1 - gaps.count / 20]
        return abs(gaps[gaps.count / 2] * fps - 1) < 0.03 && lo > 0 && hi / lo < 1.25
    }

    /// Every k-th frame. The camera's shift between kept frames is the sum of the shifts in between.
    private func everyFrame(_ k: Int) -> Signals {
        var out = Signals()
        out.whistles = whistles; out.duration = duration; out.shape = shape
        let size = hasBallSize, camera = hasCamera
        var sx: Float = 0, sy: Float = 0
        for i in times.indices {
            if camera { sx += cx[i]; sy += cy[i] }
            guard i % k == 0 else { continue }
            out.times.append(times[i]); out.conf.append(conf[i]); out.x.append(x[i]); out.y.append(y[i])
            if size { out.r.append(r[i]) }
            if camera { out.cx.append(i == 0 ? 0 : sx); out.cy.append(i == 0 ? 0 : sy); sx = 0; sy = 0 }
        }
        return out
    }

    /// The rate touch detection is tuned for.
    static let standardRate = 30.0

    /// The same observations on an even grid of 30 frames per second. Touch detection measures
    /// speed per frame and looks so many frames around each moment, so it only means the same
    /// thing at one frame rate. Video that is already close to 30 is returned as it is.
    func atStandardRate() -> Signals {
        guard let fps = frameRate else { return self }
        // About 30 on average is only left alone when the frames really come evenly: a phone's
        // variable rate can average 30 with gaps of every size.
        if fps >= 27, fps <= 33, evenlySpaced(fps) { return self }
        let n = times.count, rate = Signals.standardRate
        guard conf.count == n, x.count == n, y.count == n else { return self }
        // A whole multiple of 30 with evenly spaced frames (60, 120): every second (or fourth) frame
        // is exactly what a 30 a second camera would have seen. Nothing is made up in between.
        let k = Int((fps / rate).rounded())
        if k >= 2, abs(fps / Double(k) - rate) < 3, evenlySpaced(fps) { return everyFrame(k) }
        let t0 = Double(times[0]), t1 = Double(times[n - 1])
        let m = Int(((t1 - t0) * rate).rounded(.down)) + 1
        let size = hasBallSize, camera = hasCamera
        var out = Signals()
        out.whistles = whistles; out.duration = duration; out.shape = shape
        out.times.reserveCapacity(m); out.conf.reserveCapacity(m); out.x.reserveCapacity(m); out.y.reserveCapacity(m)
        // The camera's shift is per frame: add it up to a position, read the position on the new
        // grid, and take the steps again.
        var panX = [Double](), panY = [Double]()
        if camera {
            panX.reserveCapacity(n); panY.reserveCapacity(n)
            var sx = 0.0, sy = 0.0
            for i in 0..<n { sx += Double(cx[i]); sy += Double(cy[i]); panX.append(sx); panY.append(sy) }
        }
        var j = 0, lastX = 0.0, lastY = 0.0
        for k in 0..<m {
            let t = t0 + Double(k) / rate
            while j + 2 < n, Double(times[j + 1]) <= t { j += 1 }
            let a = Double(times[j]), b = Double(times[j + 1])
            let f = b > a ? Swift.min(1, Swift.max(0, (t - a) / (b - a))) : 0
            let near = f < 0.5 ? j : j + 1
            out.times.append(Float(t))
            if b - a >= 0.2, Swift.min(t - a, b - t) > 0.02 {
                // A hole in the recording: nothing was seen here, whatever was seen at its edges.
                out.conf.append(0); out.x.append(x[near]); out.y.append(y[near])
                if size { out.r.append(r[near]) }
            } else if f < 0.05 || f > 0.95 {
                // On a frame, as good as: take it as it is.
                out.conf.append(conf[near]); out.x.append(x[near]); out.y.append(y[near])
                if size { out.r.append(r[near]) }
            } else if conf[j] > 0.5, conf[j + 1] > 0.5 {
                // Between two frames that both saw the ball: on the line between them.
                let g = Float(f)
                out.conf.append(Swift.min(conf[j], conf[j + 1]))
                out.x.append(x[j] + g * (x[j + 1] - x[j])); out.y.append(y[j] + g * (y[j + 1] - y[j]))
                if size { out.r.append(r[j] + g * (r[j + 1] - r[j])) }
            } else {
                // Only one of them saw it: its place stands in when it is close in time, otherwise
                // the ball counts as not seen here.
                let close = f < 0.25 || f > 0.75
                out.conf.append(close ? conf[near] : Swift.min(conf[j], conf[j + 1]))
                out.x.append(x[near]); out.y.append(y[near])
                if size { out.r.append(r[near]) }
            }
            if camera {
                let px = panX[j] + f * (panX[j + 1] - panX[j]), py = panY[j] + f * (panY[j + 1] - panY[j])
                out.cx.append(k == 0 ? 0 : Float(px - lastX)); out.cy.append(k == 0 ? 0 : Float(py - lastY))
                lastX = px; lastY = py
            }
        }
        return out
    }
}

struct Whistle: Codable {
    var t: Double
    var dur: Double
}

enum AnalyzerError: LocalizedError {
    case noVideoTrack, modelMissing, readFailed(String), modelOutput
    var errorDescription: String? {
        switch self {
        case .modelOutput: return "The ball-tracking model gave an answer the app cannot read."
        case .noVideoTrack: return "This file has no video track."
        case .modelMissing: return "The ball-tracking model is missing from the app bundle."
        case .readFailed(let m): return "Could not read the video: \(m)"
        }
    }
}

/// Runs the ball network over the video and listens for referee whistles.
final class Analyzer {
    static let W = 512, H = 288, SEQ = 9
    /// Clips overlap: the network is least steady on the first and last frame of a clip, so each clip
    /// advances by STRIDE frames and its edge frames are taken from the neighboring clip instead.
    static let STRIDE = 7, EDGE = 1

    static func modelURL() -> URL? {
        if let u = Bundle.main.url(forResource: "VballNet", withExtension: "mlmodelc") { return u }
        // Development fallback: next to the executable or given by environment.
        if let p = ProcessInfo.processInfo.environment["RALLYCUT_MODEL"] { return URL(fileURLWithPath: p) }
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        let u = exe.appendingPathComponent("VballNet.mlmodelc")
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }

    /// - Parameters:
    ///   - range: optional sub-range of the video (used for tests).
    ///   - progress: called with 0...1 from a background thread.
    ///   - isCancelled: polled between clips.
    /// The shape of the picture as it is shown (height over width), and whether an analysis made
    /// before turned, mirrored and upright pictures were handled has to be made again.
    /// A picture squarer than this (height over width; 5:4 is 0.8) is not stretched to the model's
    /// wide input but set in the middle of it. 4:3 and wider are stretched, as they always were.
    static let tallFrom: Float = 0.85

    static func picture(of url: URL) async -> (shape: Float, redo: Bool)? {
        guard let track = try? await AVURLAsset(url: url).loadTracks(withMediaType: .video).first,
              let m = try? await track.load(.preferredTransform), let size = try? await track.load(.naturalSize),
              size.width > 0, size.height > 0 else { return nil }
        let quarter = abs(m.a) < 0.5 && abs(m.d) < 0.5 && abs(m.b) > 0.5 && abs(m.c) > 0.5
        let mirrored = quarter ? m.b * m.c > 0 : m.a * m.d < 0
        let shape = Float(quarter ? size.width / size.height : size.height / size.width)
        return (shape, quarter || mirrored || shape > tallFrom)
    }

    static func analyze(url: URL, range: CMTimeRange? = nil,
                        progress: @escaping (Double) -> Void,
                        isCancelled: @escaping () -> Bool) async throws -> Signals {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        guard let vtrack = try await asset.loadTracks(withMediaType: .video).first else { throw AnalyzerError.noVideoTrack }
        let transform = try await vtrack.load(.preferredTransform)
        // Stored on its side, to be shown turned a quarter: the reader hands out frames as stored,
        // so they are turned here. 1 = clockwise, -1 = the other way.
        let quarter = abs(transform.a) < 0.5 && abs(transform.d) < 0.5 && abs(transform.b) > 0.5 && abs(transform.c) > 0.5
        let turn = quarter ? (transform.b > 0 ? 1 : -1) : 0
        let flipped = !quarter && transform.d < -0.5              // recorded upside down (180 degrees)
        // Stored as a mirror image as well (some front cameras). The ball is found in the mirrored
        // picture just as well; where it was found is mirrored back.
        let mirrored = quarter ? transform.b * transform.c > 0 : transform.a * transform.d < 0
        let stored = try await vtrack.load(.naturalSize)
        let atrack = try await asset.loadTracks(withMediaType: .audio).first

        var sig = Signals()
        sig.duration = duration
        if stored.width > 0, stored.height > 0 {
            sig.shape = Float(turn != 0 ? stored.width / stored.height : stored.height / stored.width)
        }
        // The model looks at a wide picture. A tall one (a phone held upright) is not stretched to
        // fill it, which would turn the ball into a flat oval: it goes in the middle at its true
        // shape, `wide` columns from column `left`, with black at both sides.
        let tall = (sig.shape ?? 0) > tallFrom
        let wide = tall ? max(2, min(W, Int((Float(H) / sig.shape!).rounded()) / 2 * 2)) : W
        let left = (W - wide) / 2
        let total = range?.duration.seconds ?? duration
        let startT = range?.start.seconds ?? 0

        // Audio is quick (a few percent of the total time); do it first.
        if let atrack {
            // Sound that cannot be read must not stop the search: the ball alone still finds rallies,
            // as in a video with no sound at all.
            do { sig.whistles = try whistles(asset: asset, track: atrack, range: range, isCancelled: isCancelled) }
            catch is CancellationError { throw CancellationError() }
            catch { sig.whistles = [] }
        }
        if isCancelled() { throw CancellationError() }
        progress(0.03)

        guard let murl = modelURL() else { throw AnalyzerError.modelMissing }
        let cfg = MLModelConfiguration()
        cfg.computeUnits = .all
        let model = try MLModel(contentsOf: murl, configuration: cfg)

        let reader = try AVAssetReader(asset: asset)
        if let range { reader.timeRange = range }
        let out = AVAssetReaderTrackOutput(track: vtrack, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelBufferWidthKey as String: turn != 0 ? H : wide,
            kCVPixelBufferHeightKey as String: turn != 0 ? wide : H,
        ])
        out.alwaysCopiesSampleData = false
        reader.add(out)
        guard reader.startReading() else { throw AnalyzerError.readFailed(reader.error?.localizedDescription ?? "unknown") }

        let plane = W * H
        let input = try MLMultiArray(shape: [1, NSNumber(value: SEQ), NSNumber(value: H), NSNumber(value: W)], dataType: .float32)
        let inPtr = input.dataPointer.bindMemory(to: Float.self, capacity: SEQ * plane)
        var clipTimes = [Float](); clipTimes.reserveCapacity(SEQ)
        var heat = [Float](repeating: 0, count: SEQ * plane)
        var scale: Float = 1 / 255

        var firstClip = true
        let carried = SEQ - STRIDE
        let motion = CameraMotion()
        // Several peaks per frame are collected only for the path search (RALLYCUT_VITERBI=1) or to save them
        // for research (RALLYCUT_PEAKS_OUT=<file>).
        let peaksOut = ProcessInfo.processInfo.environment["RALLYCUT_PEAKS_OUT"].map { URL(fileURLWithPath: $0) }
        let wantPeaks = BallPath.enabled || peaksOut != nil
        var peaks = BallPeaks()

        func flush(final: Bool = false) throws {
            let n = clipTimes.count
            let from = firstClip ? 0 : carried - EDGE, to = final ? n : SEQ - EDGE
            guard n > 0, from < to else { return }
            // Pad a short final clip by repeating its last frame.
            if n < SEQ { for i in n..<SEQ { (inPtr + i * plane).update(from: inPtr + (n - 1) * plane, count: plane) } }
            let res = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["clip": input]))
            guard let hm = res.featureValue(for: "heatmaps")?.multiArrayValue, hm.count >= 2 * SEQ * plane,
                  hm.dataType == .float32 || hm.dataType == .float16 else { throw AnalyzerError.modelOutput }
            let isF32 = hm.dataType == .float32
            if isF32 {
                hm.withUnsafeBufferPointer(ofType: Float.self) { src in
                    heat.withUnsafeMutableBufferPointer { $0.baseAddress!.update(from: src.baseAddress!, count: SEQ * plane) }
                }
            } else {
                // Half-precision output: widen to Float.
                var s = vImage_Buffer(data: hm.dataPointer, height: 1, width: vImagePixelCount(SEQ * plane), rowBytes: SEQ * plane * 2)
                heat.withUnsafeMutableBufferPointer { d in
                    var dst = vImage_Buffer(data: d.baseAddress!, height: 1, width: vImagePixelCount(SEQ * plane), rowBytes: SEQ * plane * 4)
                    vImageConvert_Planar16FtoPlanarF(&s, &dst, 0)
                }
            }
            /// Radius-map value (planes SEQ..<2*SEQ) at one pixel.
            func radius(_ i: Int, _ idx: Int) -> Float {
                let off = (SEQ + i) * plane + idx
                if isF32 { return hm.dataPointer.assumingMemoryBound(to: Float.self)[off] }
                return Float(Float16(bitPattern: hm.dataPointer.assumingMemoryBound(to: UInt16.self)[off]))
            }
            heat.withUnsafeBufferPointer { h in
                /// Sub-pixel place and radius of the peak `m` at pixel `idx` of frame `i`, as stored in Signals.
                func place(_ i: Int, _ idx: Int, _ m: Float) -> (x: Float, y: Float, r: Float) {
                    // The brightest pixel only places the ball to the nearest pixel. The ball shows as a blob
                    // about ten pixels wide; the weighted center of its upper half is several times finer,
                    // and steadier for the radius.
                    let px = idx % W, py = idx / W
                    var sw: Float = 0, sx: Float = 0, sy: Float = 0, sr: Float = 0
                    for yy in max(0, py - 6)...min(H - 1, py + 6) {
                        for xx in max(0, px - 6)...min(W - 1, px + 6) {
                            let w = max(0, h[i * plane + yy * W + xx] - 0.5 * m)
                            sw += w; sx += w * Float(xx); sy += w * Float(yy); sr += w * radius(i, yy * W + xx)
                        }
                    }
                    var fx = Float(px), fy = Float(py), fr = radius(i, idx)
                    if sw > 1e-6 { fx = sx / sw; fy = sy / sw; fr = sr / sw }
                    if flipped { fx = Float(W - 1) - fx; fy = Float(H - 1) - fy }
                    if mirrored { fx = Float(W - 1) - fx }
                    return (max(0, min(1, (fx - Float(left)) / Float(wide))), fy / Float(H), fr)
                }
                /// The strongest local maxima (over 13 x 13 pixels) of frame `i`, best first.
                func strongest(_ i: Int) -> [BallPeaks.Peak] {
                    let f = h.baseAddress! + i * plane
                    var found = [(m: Float, idx: Int)]()
                    for py in 0..<H {
                        let row = f + py * W
                        var rowMax: Float = 0
                        vDSP_maxv(row, 1, &rowMax, vDSP_Length(W))
                        if rowMax <= 0.15 { continue }
                        pixel: for px in 0..<W where row[px] > 0.15 {
                            let m = row[px], idx = py * W + px
                            for yy in max(0, py - 6)...min(H - 1, py + 6) {
                                for xx in max(0, px - 6)...min(W - 1, px + 6) {
                                    let v = f[yy * W + xx]
                                    if v > m || (v == m && yy * W + xx < idx) { continue pixel }
                                }
                            }
                            found.append((m, idx))
                        }
                    }
                    found.sort { $0.m != $1.m ? $0.m > $1.m : $0.idx < $1.idx }
                    return found.prefix(BallPeaks.K).map { let q = place(i, $0.idx, $0.m); return .init(conf: $0.m, x: q.x, y: q.y, r: q.r) }
                }
                for i in from..<to {
                    var m: Float = 0; var idx: vDSP_Length = 0
                    vDSP_maxvi(h.baseAddress! + i * plane, 1, &m, &idx, vDSP_Length(plane))
                    let q = place(i, Int(idx), m)
                    sig.times.append(clipTimes[i]); sig.conf.append(m); sig.r.append(q.r)
                    sig.x.append(q.x); sig.y.append(q.y)
                    if wantPeaks { peaks.append(strongest(i)) }
                }
            }
            firstClip = false
            if final { clipTimes.removeAll(keepingCapacity: true); return }
            // Keep the last frames as the start of the next clip.
            for k in 0..<carried { (inPtr + k * plane).update(from: inPtr + (STRIDE + k) * plane, count: plane) }
            clipTimes.removeFirst(STRIDE)
        }

        // Each pass sits in its own autorelease pool; without it decoded frames and model
        // outputs pile up for the whole match and the process runs out of memory.
        var more = true
        while more {
            var t = 0.0, full = false
            try autoreleasepool {
                guard let sb = out.copyNextSampleBuffer() else { more = false; return }
                guard let pb = CMSampleBufferGetImageBuffer(sb) else { return }
                t = CMSampleBufferGetPresentationTimeStamp(sb).seconds
                CVPixelBufferLockBaseAddress(pb, .readOnly)
                if let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
                    let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
                    let dst = inPtr + clipTimes.count * plane
                    let src = base.assumingMemoryBound(to: UInt8.self)
                    // Black wherever no picture is written: the bars beside a tall picture, and
                    // anything a decoder that hands out a smaller frame than asked for leaves out.
                    if wide < W || CVPixelBufferGetWidthOfPlane(pb, 0) < (turn != 0 ? H : wide) || CVPixelBufferGetHeightOfPlane(pb, 0) < (turn != 0 ? wide : H) {
                        vDSP_vclr(dst, 1, vDSP_Length(plane))
                    }
                    if turn == 0 {
                        let rows = min(H, CVPixelBufferGetHeightOfPlane(pb, 0)), cols = min(wide, CVPixelBufferGetWidthOfPlane(pb, 0))
                        for r in 0..<rows {
                            vDSP_vfltu8(src + r * bpr, 1, dst + r * W + left, 1, vDSP_Length(cols))
                        }
                    } else {
                        // The stored frame is H wide and `wide` tall. Each of its rows becomes a column of
                        // the upright picture: clockwise, row r goes to the column `wide - 1 - r` of
                        // the picture, top to bottom; the other way, to column r, bottom to top.
                        let rows = min(wide, CVPixelBufferGetHeightOfPlane(pb, 0)), cols = min(H, CVPixelBufferGetWidthOfPlane(pb, 0))
                        for r in 0..<rows {
                            let column = dst + left + (turn > 0 ? wide - 1 - r : r)
                            vDSP_vfltu8(src + r * bpr, 1, column, W, vDSP_Length(cols))
                            if turn < 0 { vDSP_vrvrs(column, W, vDSP_Length(cols)) }
                        }
                    }
                    vDSP_vsmul(dst, 1, &scale, dst, 1, vDSP_Length(plane))
                } else {
                    // A frame that cannot be read is black, not whatever was in its place before.
                    vDSP_vclr(inPtr + clipTimes.count * plane, 1, vDSP_Length(plane))
                }
                CVPixelBufferUnlockBaseAddress(pb, .readOnly)
                let shift = motion.next(inPtr + clipTimes.count * plane)
                // Measured across the whole wide input; said as a part of the picture's own width.
                let sx = shift.x * Float(W) / Float(wide) * (flipped != mirrored ? -1 : 1)
                sig.cx.append(sx); sig.cy.append(flipped ? -shift.y : shift.y)
                clipTimes.append(Float(t))
                if clipTimes.count == SEQ { try flush(); full = true }
            }
            if full {
                if isCancelled() { reader.cancelReading(); throw CancellationError() }
                progress(0.03 + 0.97 * min(1, (t - startT) / max(total, 1)))
            }
        }
        // A cancel during the last frames counts too.
        if isCancelled() { reader.cancelReading(); throw CancellationError() }
        try flush(final: true)
        if reader.status == .failed { throw AnalyzerError.readFailed(reader.error?.localizedDescription ?? "unknown") }
        if let peaksOut { try peaks.write(to: peaksOut) }
        if BallPath.enabled { BallPath.apply(peaks, to: &sig) }
        progress(1)
        return sig
    }

    // MARK: - Camera motion

    /// Measures how far the picture as a whole moved between consecutive frames by phase correlation:
    /// the background fills most of the frame, so its shift is the camera's pan and shake.
    final class CameraMotion {
        private let n = 256, log2n = vDSP_Length(8)
        private let setup: FFTSetup
        private var window: [Float]
        private var curRe: [Float], curIm: [Float], prevRe: [Float], prevIm: [Float], crossRe: [Float], crossIm: [Float], mag: [Float]
        private var havePrev = false

        init() {
            setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
            var hann = [Float](repeating: 0, count: n)
            vDSP_hann_window(&hann, vDSP_Length(n), Int32(vDSP_HANN_NORM))
            window = [Float](repeating: 0, count: n * n)
            for r in 0..<n { for c in 0..<n { window[r * n + c] = hann[r] * hann[c] } }
            let z = [Float](repeating: 0, count: n * n)
            curRe = z; curIm = z; prevRe = z; prevIm = z; crossRe = z; crossIm = z; mag = z
        }
        deinit { vDSP_destroy_fftsetup(setup) }

        /// Shift of the picture content from the previous frame to this one, as fractions of frame
        /// width and height (positive = content moved right / down). `frame` is W x H floats.
        func next(_ frame: UnsafePointer<Float>) -> (x: Float, y: Float) {
            let W = Analyzer.W, H = Analyzer.H, count = vDSP_Length(n * n)
            let top = (H - n) / 2
            // 256 x 256 working image: the middle 256 rows, columns averaged in pairs.
            curRe.withUnsafeMutableBufferPointer { d in
                for r in 0..<n {
                    let src = frame + (top + r) * W
                    vDSP_vadd(src, 2, src + 1, 2, d.baseAddress! + r * n, 1, vDSP_Length(n))
                }
                var mean: Float = 0
                vDSP_meanv(d.baseAddress!, 1, &mean, count)
                mean = -mean
                vDSP_vsadd(d.baseAddress!, 1, &mean, d.baseAddress!, 1, count)
                vDSP_vmul(d.baseAddress!, 1, window, 1, d.baseAddress!, 1, count)
            }
            vDSP_vclr(&curIm, 1, count)
            var shift: (x: Float, y: Float) = (0, 0)
            curRe.withUnsafeMutableBufferPointer { cr in curIm.withUnsafeMutableBufferPointer { ci in
            prevRe.withUnsafeMutableBufferPointer { pr in prevIm.withUnsafeMutableBufferPointer { pi in
            crossRe.withUnsafeMutableBufferPointer { xr in crossIm.withUnsafeMutableBufferPointer { xi in
                var cur = DSPSplitComplex(realp: cr.baseAddress!, imagp: ci.baseAddress!)
                var prev = DSPSplitComplex(realp: pr.baseAddress!, imagp: pi.baseAddress!)
                var cross = DSPSplitComplex(realp: xr.baseAddress!, imagp: xi.baseAddress!)
                vDSP_fft2d_zip(setup, &cur, 1, 0, log2n, log2n, FFTDirection(FFT_FORWARD))
                if havePrev {
                    vDSP_zvcmul(&prev, 1, &cur, 1, &cross, 1, count)          // conj(prev) * cur
                    vDSP_zvabs(&cross, 1, &mag, 1, count)
                    var eps: Float = 1e-9
                    vDSP_vsadd(mag, 1, &eps, &mag, 1, count)
                    vDSP_vdiv(mag, 1, xr.baseAddress!, 1, xr.baseAddress!, 1, count)
                    vDSP_vdiv(mag, 1, xi.baseAddress!, 1, xi.baseAddress!, 1, count)
                    vDSP_fft2d_zip(setup, &cross, 1, 0, log2n, log2n, FFTDirection(FFT_INVERSE))
                    var peak: Float = 0; var at: vDSP_Length = 0
                    vDSP_maxvi(xr.baseAddress!, 1, &peak, &at, count)
                    let pr_ = Int(at) / n, pc = Int(at) % n
                    func v(_ r: Int, _ c: Int) -> Float { xr[((r + n) % n) * n + (c + n) % n] }
                    /// Parabola through the peak and its two neighbors: sub-pixel offset of the true peak.
                    func refine(_ a: Float, _ b: Float, _ c: Float) -> Float {
                        let den = a - 2 * b + c
                        return abs(den) > 1e-12 ? max(-0.5, min(0.5, 0.5 * (a - c) / den)) : 0
                    }
                    var dc = Float(pc) + refine(v(pr_, pc - 1), peak, v(pr_, pc + 1))
                    var dr = Float(pr_) + refine(v(pr_ - 1, pc), peak, v(pr_ + 1, pc))
                    if dc > Float(n / 2) { dc -= Float(n) }
                    if dr > Float(n / 2) { dr -= Float(n) }
                    shift = (dc * 2 / Float(W), dr / Float(H))
                }
                _ = prev
            }}}}}}
            swap(&curRe, &prevRe); swap(&curIm, &prevIm)
            havePrev = true
            return shift
        }
    }

    // MARK: - Whistles

    /// A whistle is a loud, nearly pure tone between 1.8 and 5 kHz lasting at least ~0.12 s.
    static func whistles(asset: AVAsset, track: AVAssetTrack, range: CMTimeRange?, isCancelled: () -> Bool) throws -> [Whistle] {
        let SR = 16000.0, N = 1024, HOP = 256
        let reader = try AVAssetReader(asset: asset)
        if let range { reader.timeRange = range }
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: SR, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        reader.add(out)
        guard reader.startReading() else { throw AnalyzerError.readFailed(reader.error?.localizedDescription ?? "audio") }

        let log2n = vDSP_Length(10)
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return [] }
        defer { vDSP_destroy_fftsetup(setup) }
        var window = [Float](repeating: 0, count: N)
        vDSP_hann_window(&window, vDSP_Length(N), Int32(vDSP_HANN_DENORM))
        let binHz = SR / Double(N)
        let lo = Int(1800 / binHz), hi = Int(5000 / binHz), base = Int(300 / binHz)

        var pending = [Float]()
        var ratio = [Float](), loud = [Float]()
        // The sound does not have to start with the picture, and it can have holes. `first` is the
        // time of the first sample read; a hole is filled with silence, so every window after it
        // still stands at its true time.
        var first: Double?, read = 0
        var frame = [Float](repeating: 0, count: N)
        var re = [Float](repeating: 0, count: N / 2), im = [Float](repeating: 0, count: N / 2)
        var power = [Float](repeating: 0, count: N / 2)

        while let sb = autoreleasepool(invoking: { out.copyNextSampleBuffer() }) {
            if isCancelled() { reader.cancelReading(); throw CancellationError() }
            guard let bb = CMSampleBufferGetDataBuffer(sb) else { continue }
            let len = CMBlockBufferGetDataLength(bb)
            guard len >= 4 else { continue }
            var chunk = [Float](repeating: 0, count: len / 4)
            chunk.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: len, destination: $0.baseAddress!) }
            let pts = CMSampleBufferGetPresentationTimeStamp(sb).seconds
            if pts.isFinite {
                if let first {
                    let hole = Int(((pts - first) * SR).rounded()) - read
                    // Under a tenth of a second is rounding between buffers; over ten minutes is a broken timestamp.
                    if hole > Int(0.1 * SR), hole < Int(600 * SR) { pending.append(contentsOf: [Float](repeating: 0, count: hole)); read += hole }
                } else { first = pts - Double(read) / SR }      // sound before the first usable timestamp counts back from it
            }
            read += chunk.count
            pending.append(contentsOf: chunk)
            var pos = 0
            while pos + N <= pending.count {
                pending.withUnsafeBufferPointer { p in
                    vDSP_vmul(p.baseAddress! + pos, 1, window, 1, &frame, 1, vDSP_Length(N))
                }
                re.withUnsafeMutableBufferPointer { rp in
                    im.withUnsafeMutableBufferPointer { ip in
                        var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                        frame.withUnsafeBufferPointer { f in
                            f.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: N / 2) {
                                vDSP_ctoz($0, 2, &split, 1, vDSP_Length(N / 2))
                            }
                        }
                        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                        vDSP_zvmags(&split, 1, &power, 1, vDSP_Length(N / 2))
                    }
                }
                var peak: Float = 0
                for k in lo...hi where power[k] > peak { peak = power[k] }
                var tot: Float = 0
                vDSP_sve(Array(power[base...]), 1, &tot, vDSP_Length(N / 2 - base))
                ratio.append(peak / (tot + 1e-12))
                loud.append(10 * log10(peak + 1e-12))
                pos += HOP
            }
            pending.removeFirst(pos)
        }
        // A reader that gave up part way leaves the whistles of only part of the match, which would
        // read as "the rest has no whistles": better none at all than half.
        if reader.status == .failed { throw AnalyzerError.readFailed(reader.error?.localizedDescription ?? "audio") }

        let dt = Double(HOP) / SR
        let t0 = first ?? range?.start.seconds ?? 0
        // Noise floor: median loudness of each 30 s block.
        let blk = Int(30 / dt)
        var on = [Bool](repeating: false, count: loud.count)
        var i = 0
        while i < loud.count {
            let end = min(loud.count, i + blk)
            let floor = loud[i..<end].sorted()[(end - i) / 2]
            for j in i..<end { on[j] = ratio[j] > 0.12 && loud[j] > floor + 13 }
            i = end
        }
        var events = [Whistle]()
        i = 0
        while i < on.count {
            if on[i] {
                var j = i
                while j + 1 < on.count && (on[j + 1] || (j + 2 < on.count && on[j + 2])) { j += 1 }
                if Double(j - i) * dt >= 0.12 { events.append(Whistle(t: t0 + Double(i) * dt, dur: Double(j - i) * dt)) }
                i = j + 1
            } else { i += 1 }
        }
        return events
    }
}
