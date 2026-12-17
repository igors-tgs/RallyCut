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
    /// Joins the given time ranges of `asset` into one movie.
    /// `reencode == false` copies the original frames (fast, no quality loss).
    static func joined(asset: AVAsset, ranges: [CMTimeRange], to url: URL, reencode: Bool,
                       progress: @escaping (Double) -> Void) async throws {
        guard !ranges.isEmpty else { throw ExportError.nothing }
        let comp = AVMutableComposition()
        guard let v = try await asset.loadTracks(withMediaType: .video).first,
              let cv = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw ExportError.failed("no video track") }
        cv.preferredTransform = try await v.load(.preferredTransform)
        let a = try await asset.loadTracks(withMediaType: .audio).first
        let ca = a == nil ? nil : comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        var at = CMTime.zero
        for r in ranges {
            try cv.insertTimeRange(r, of: v, at: at)
            if let a, let ca { try? ca.insertTimeRange(r, of: a, at: at) }
            at = at + r.duration
        }
        try await run(asset: comp, range: nil, to: url, reencode: reencode, progress: progress)
    }

    /// Writes each range as its own file: rally-001.mov, rally-002.mov ...
    static func separate(asset: AVAsset, ranges: [(name: String, range: CMTimeRange)], into folder: URL,
                         progress: @escaping (Double) -> Void) async throws {
        guard !ranges.isEmpty else { throw ExportError.nothing }
        for (i, r) in ranges.enumerated() {
            try Task.checkCancellation()
            let url = folder.appendingPathComponent(r.name + ".mov")
            try await run(asset: asset, range: r.range, to: url, reencode: false) { p in
                progress((Double(i) + p) / Double(ranges.count))
            }
        }
    }

    private static func run(asset: AVAsset, range: CMTimeRange?, to url: URL, reencode: Bool,
                            progress: @escaping (Double) -> Void) async throws {
        try? FileManager.default.removeItem(at: url)
        let preset = reencode ? AVAssetExportPresetHighestQuality : AVAssetExportPresetPassthrough
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else { throw ExportError.failed("cannot create export session") }
        session.outputURL = url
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
                session.exportAsynchronously { c.resume() }
            }
        } onCancel: { session.cancelExport() }
        if session.status == .cancelled { throw CancellationError() }
        if session.status != .completed { throw ExportError.failed(session.error?.localizedDescription ?? "unknown error") }
        progress(1)
    }
}
