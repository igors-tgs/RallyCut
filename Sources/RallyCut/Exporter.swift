import AVFoundation

enum ExportError: LocalizedError {
    case nothing, failed(String)
    var errorDescription: String? {
        switch self {
        case .nothing: return "There are no rallies to export."
        case .failed(let m): return "Export failed: \(m)"
        }
    }
}

enum Exporter {
    private static let lock = NSLock()
    private static var unfinished = Set<URL>()
    private static func track(_ url: URL, _ on: Bool) { lock.lock(); if on { unfinished.insert(url) } else { unfinished.remove(url) }; lock.unlock() }
    /// Deletes the half-written files of exports still running. Called when the app quits in the middle of one.
    static func removeUnfinished() {
        lock.lock(); let list = unfinished; unfinished = []; lock.unlock()
        for url in list { try? FileManager.default.removeItem(at: url) }
    }

    /// Joins the given time ranges of `asset` into one movie.
    /// `reencode == false` copies the original frames (fast, no quality loss).
    static func joined(asset: AVAsset, ranges: [CMTimeRange], to url: URL, reencode: Bool,
                       progress: @escaping (Double) -> Void) async throws {
        guard !ranges.isEmpty else { throw ExportError.nothing }
        let comp = AVMutableComposition()
        guard let v = try await asset.loadTracks(withMediaType: .video).first,
              let cv = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw ExportError.failed("no video track") }
        cv.preferredTransform = try await v.load(.preferredTransform)
        // A range rounded to 1/600 s can end a hair after the last frame: keep every range inside the track.
        let vAll = try await v.load(.timeRange)
        let a = try await asset.loadTracks(withMediaType: .audio).first
        let aAll = try await a?.load(.timeRange)
        let ca = a == nil ? nil : comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        var at = CMTime.zero
        for full in ranges {
            let r = full.intersection(vAll)
            guard r.duration > .zero else { continue }
            try cv.insertTimeRange(r, of: v, at: at)
            // The sound may start later or end sooner than the picture: only the part that exists is
            // copied, at its own place, so what follows stays in step.
            if let a, let ca, let aAll {
                let part = r.intersection(aAll)
                if part.duration > .zero { try ca.insertTimeRange(part, of: a, at: at + (part.start - r.start)) }
            }
            at = at + r.duration
        }
        guard at > .zero else { throw ExportError.nothing }
        try await run(asset: comp, range: nil, to: url, reencode: reencode, progress: progress)
    }

    /// Writes each range as its own file: rally-001.mov, rally-002.mov ...
    static func separate(asset: AVAsset, ranges: [(name: String, range: CMTimeRange)], into folder: URL,
                         progress: @escaping (Double) -> Void) async throws {
        guard !ranges.isEmpty else { throw ExportError.nothing }
        // As in `joined`: a range may end a hair after the last frame, and is kept inside the video.
        guard let all = try await asset.loadTracks(withMediaType: .video).first?.load(.timeRange) else { throw ExportError.failed("no video track") }
        var written = 0
        for (i, r) in ranges.enumerated() {
            try Task.checkCancellation()
            let url = folder.appendingPathComponent(r.name + ".mov")
            let range = r.range.intersection(all)
            guard range.duration > .zero else { continue }
            try await run(asset: asset, range: range, to: url, reencode: false) { p in
                progress((Double(i) + p) / Double(ranges.count))
            }
            written += 1
        }
        // A rally that lies wholly outside the picture (in sound that runs on after it) has no file.
        guard written > 0 else { throw ExportError.nothing }
        progress(1)
    }

    private static func run(asset: AVAsset, range: CMTimeRange?, to url: URL, reencode: Bool,
                            progress: @escaping (Double) -> Void) async throws {
        try Task.checkCancellation()
        // The video is written under a temporary name next to its final place and moved there only
        // when it is complete. A file that was already there stays untouched until then, and a
        // canceled or failed export leaves nothing half-written behind.
        let fm = FileManager.default
        let temp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.deletingPathExtension().lastPathComponent)-\(UUID().uuidString.prefix(8)).\(url.pathExtension)")
        var done = false
        track(temp, true)
        defer { track(temp, false); if !done { try? fm.removeItem(at: temp) } }
        let preset = reencode ? AVAssetExportPresetHighestQuality : AVAssetExportPresetPassthrough
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else { throw ExportError.failed("cannot create export session") }
        session.outputURL = temp
        session.outputFileType = reencode ? .mp4 : .mov
        if let range { session.timeRange = range }
        let poll = Task {
            while !Task.isCancelled {
                progress(Double(session.progress))
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        defer { poll.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                // Canceled before it began: there is nothing to wait for.
                if Task.isCancelled { c.resume(); return }
                session.exportAsynchronously { c.resume() }
            }
        } onCancel: { session.cancelExport() }
        if session.status == .cancelled || Task.isCancelled { throw CancellationError() }
        if session.status != .completed { throw ExportError.failed(session.error?.localizedDescription ?? "unknown error") }
        if fm.fileExists(atPath: url.path) { _ = try fm.replaceItemAt(url, withItemAt: temp) }
        else { try fm.moveItem(at: temp, to: url) }
        done = true
        progress(1)
    }
}
