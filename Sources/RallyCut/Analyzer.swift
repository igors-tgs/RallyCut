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
    }
    var hasBallSize: Bool { r.count == times.count && !r.isEmpty }
    var hasCamera: Bool { cx.count == times.count && cy.count == times.count && !cx.isEmpty }
}

struct Whistle: Codable {
    var t: Double
    var dur: Double
}

enum AnalyzerError: LocalizedError {
    case noVideoTrack, modelMissing, readFailed(String)
    var errorDescription: String? {
        switch self {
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
    static func analyze(url: URL, range: CMTimeRange? = nil,
                        progress: @escaping (Double) -> Void,
                        isCancelled: @escaping () -> Bool) async throws -> Signals {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        guard let vtrack = try await asset.loadTracks(withMediaType: .video).first else { throw AnalyzerError.noVideoTrack }
        let transform = try await vtrack.load(.preferredTransform)
        let flipped = transform.a < -0.5 && transform.d < -0.5   // recorded upside down (180 degrees)
        let atrack = try await asset.loadTracks(withMediaType: .audio).first

        var sig = Signals()
        sig.duration = duration
        let total = range?.duration.seconds ?? duration
        let startT = range?.start.seconds ?? 0

        // Audio is quick (a few percent of the total time); do it first.
        if let atrack {
            sig.whistles = try whistles(asset: asset, track: atrack, range: range, isCancelled: isCancelled)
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
            kCVPixelBufferWidthKey as String: W,
            kCVPixelBufferHeightKey as String: H,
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
            guard let hm = res.featureValue(for: "heatmaps")?.multiArrayValue else { return }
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
                    return (fx / Float(W), fy / Float(H), fr)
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
                    let rows = min(H, CVPixelBufferGetHeightOfPlane(pb, 0)), cols = min(W, CVPixelBufferGetWidthOfPlane(pb, 0))
                    let dst = inPtr + clipTimes.count * plane
                    let src = base.assumingMemoryBound(to: UInt8.self)
                    for r in 0..<rows {
                        vDSP_vfltu8(src + r * bpr, 1, dst + r * W, 1, vDSP_Length(cols))
                    }
                    vDSP_vsmul(dst, 1, &scale, dst, 1, vDSP_Length(plane))
                }
                CVPixelBufferUnlockBaseAddress(pb, .readOnly)
                let shift = motion.next(inPtr + clipTimes.count * plane)
                sig.cx.append(flipped ? -shift.x : shift.x); sig.cy.append(flipped ? -shift.y : shift.y)
                clipTimes.append(Float(t))
                if clipTimes.count == SEQ { try flush(); full = true }
            }
            if full {
                if isCancelled() { reader.cancelReading(); throw CancellationError() }
                progress(0.03 + 0.97 * min(1, (t - startT) / max(total, 1)))
            }
        }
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
        var frame = [Float](repeating: 0, count: N)
        var re = [Float](repeating: 0, count: N / 2), im = [Float](repeating: 0, count: N / 2)
        var power = [Float](repeating: 0, count: N / 2)

        while let sb = autoreleasepool(invoking: { out.copyNextSampleBuffer() }) {
            if isCancelled() { reader.cancelReading(); throw CancellationError() }
            guard let bb = CMSampleBufferGetDataBuffer(sb) else { continue }
            let len = CMBlockBufferGetDataLength(bb)
            var chunk = [Float](repeating: 0, count: len / 4)
            chunk.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: len, destination: $0.baseAddress!) }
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

        let dt = Double(HOP) / SR
        let t0 = range?.start.seconds ?? 0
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
