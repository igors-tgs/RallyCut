import AVFoundation
import AppKit
import SwiftUI
import UniformTypeIdentifiers

final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock(); private var v = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return v }
    func set() { lock.lock(); v = true; lock.unlock() }
}

enum RallyFilter: String, CaseIterable { case all = "All", kept = "Kept", starred = "Starred" }
enum RallyOrder: String, CaseIterable { case time = "In match order", touches = "Most touches first", best = "Best rallies first" }

@MainActor
final class AppState: ObservableObject {
    @Published var videoURL: URL?
    @Published var rallies: [Rally] = [] { didSet { scores = Scoring.lines(rallies); sets = Scoring.summary(rallies, scores) } }
    @Published private(set) var scores: [Rally.ID: ScoreLine] = [:]
    @Published private(set) var sets: [SetSummary] = []
    /// Analyses made before ball size was recorded cannot tell the two courts apart.
    var needsRescanForSides: Bool { signals.map { !$0.hasBallSize } ?? false }
    @Published var selection: Rally.ID?
    /// The rally the review window was last asked to show.
    @Published var reviewRequest: Rally.ID?
    @Published var filter: RallyFilter = .all
    @Published var order: RallyOrder = .time
    @Published var action: ActionFilter = .any
    @Published var court: CourtFilter = .either
    /// Team names and whether the teams change courts between sets.
    @Published var match = MatchInfo() { didSet { if match != oldValue, let url = videoURL { Store.save(match, for: url) } } }
    /// For each rally, whether the first team is on the near court.
    var firstNear: [Rally.ID: Bool] { scores.mapValues { match.firstIsNear(set: $0.set) } }
    func firstIsNear(_ id: Rally.ID?) -> Bool { id.flatMap { scores[$0] }.map { match.firstIsNear(set: $0.set) } ?? true }
    func courtLabel(_ c: CourtFilter) -> String { c == .first ? match.first : c == .second ? match.second : c.rawValue }
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var ralliesOnly = true

    @Published var busy: String?          // "Analyzing..." / "Exporting..." while a job runs
    @Published var progress: Double = 0
    @Published var eta: String = ""
    @Published var errorMessage: String?
    /// The touching player at each near-court touch (found by "Find Players"), and the player being picked.
    @Published var players: [PlayerTouch] = []
    @Published var camera: CameraCheck?
    @Published var cameraNoticeClosed = false
    @Published var playerName = ""
    @Published var ignoredLooks: [[Float]] = []
    private var thumbCache = [String: NSImage]()
    @Published var lastExport: URL?

    let player = AVPlayer()
    private var signals: Signals?
    private var job: Task<Void, Never>?
    private var cancel = CancelFlag()
    private var observer: Any?
    private var seekingFromList = true

    init() {
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] t in
            Task { @MainActor in self?.tick(t.seconds) }
        }
    }

    /// True when an action or court is picked: the list, playback and export then follow the matching moments.
    var momentsActive: Bool { action != .any || court != .either }
    /// Matching touches in the kept rallies (or the starred ones, when that filter is on).
    var moments: [Moment] {
        guard momentsActive else { return [] }
        return Moments.find(in: filter == .starred ? rallies.filter(\.starred) : kept, action: action, court: court, firstNear: firstNear)
    }
    func momentCount(_ id: Rally.ID) -> Int { moments.reduce(0) { $0 + ($1.rally == id ? 1 : 0) } }
    /// For example "attacks, far court".
    var momentTitle: String { action.noun + (court == .either ? "" : ", " + ([.first, .second].contains(court) ? courtLabel(court) : court.rawValue.lowercased())) }

    var visible: [Rally] {
        var list: [Rally]
        switch filter {
        case .all: list = rallies
        case .kept: list = rallies.filter(\.keep)
        case .starred: list = rallies.filter(\.starred)
        }
        if momentsActive {
            let with = Set(moments.map(\.rally))
            list = list.filter { with.contains($0.id) }
        }
        switch order {
        case .time: return list
        case .touches: return list.sorted { ($0.touchCount, $1.start) > ($1.touchCount, $0.start) }
        case .best: return list.sorted { (Highlights.score($0), $1.start) > (Highlights.score($1), $0.start) }
        }
    }
    var kept: [Rally] { rallies.filter(\.keep) }
    var playSeconds: Double { kept.reduce(0) { $0 + $1.duration } }
    var selected: Rally? { rallies.first { $0.id == selection } }

    // MARK: Opening

    func openPanel() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.movie, .video]
        p.message = "Choose a volleyball match video"
        if p.runModal() == .OK, let u = p.url { open(u) }
    }

    func open(_ url: URL) {
        job?.cancel(); cancel.set()
        videoURL = url
        match = Store.loadMatch(url); court = .either
        players = Store.loadPlayers(url); thumbCache = [:]; ignoredLooks = Store.loadIgnored(url)
        player.replaceCurrentItem(with: AVPlayerItem(url: url))
        signals = Store.loadSignals(url)
        rallies = Store.loadRallies(url) ?? signals.map { Segmenter.segment($0) } ?? []
        // Rallies saved by an earlier version have no touches yet: add them without losing edits.
        if let signals, !Store.touchesAreCurrent(url) || rallies.contains(where: { $0.touches == nil }) {
            Segmenter.addTouches(to: &rallies, from: signals)
            Store.save(rallies, for: url)
        }
        selection = nil; lastExport = nil; errorMessage = nil
        camera = Store.loadCamera(url); cameraNoticeClosed = false
        Task {
            duration = (try? await AVURLAsset(url: url).load(.duration).seconds) ?? 0
            if signals == nil { analyze() } else { checkCamera() }
        }
    }

    /// Looks at a few frames in the background to see whether the camera stood low or moved.
    func checkCamera(again: Bool = false) {
        guard let url = videoURL, again || camera == nil, !rallies.isEmpty else { return }
        let list = rallies, sig = signals
        Task {
            guard let c = try? await Task.detached(priority: .utility, operation: { try await CameraChecker.check(video: url, rallies: list, signals: sig) }).value,
                  c.frames > 0 else { return }
            Store.save(c, for: url)
            if videoURL == url { camera = c }
        }
    }

    // MARK: Analysis

    func analyze() {
        guard let url = videoURL, busy == nil else { return }
        let flag = CancelFlag(); cancel = flag
        busy = "Finding rallies"; progress = 0; eta = ""
        let started = Date()
        job = Task {
            do {
                let sig = try await Task.detached(priority: .userInitiated) {
                    try await Analyzer.analyze(url: url, progress: { p in
                        Task { @MainActor in
                            self.progress = p
                            let el = Date().timeIntervalSince(started)
                            if p > 0.05 { self.eta = "about \(clock(el / p * (1 - p) + 1)) left" }
                        }
                    }, isCancelled: { flag.isSet })
                }.value
                Store.save(sig, for: url)
                signals = sig
                // Touches fixed by hand survive a new analysis: they move to the new rally covering the same play.
                let fixed = rallies.filter(\.touchesLocked)
                var fresh = Segmenter.segment(sig)
                for old in fixed {
                    let overlap = { (r: Rally) in min(r.end, old.end) - max(r.start, old.start) }
                    if let i = fresh.indices.max(by: { overlap(fresh[$0]) < overlap(fresh[$1]) }), overlap(fresh[i]) > 0.5 * old.duration {
                        fresh[i].touches = old.touches; fresh[i].touchesEdited = old.touchesEdited; fresh[i].touchesChecked = old.touchesChecked
                    }
                }
                rallies = fresh
                Store.save(rallies, for: url)
                checkCamera(again: true)
            } catch is CancellationError {
            } catch { errorMessage = error.localizedDescription }
            busy = nil
        }
    }

    /// Throw away manual edits and rebuild the rally list from the stored analysis.
    func resetRallies() {
        guard let signals, let url = videoURL else { return }
        rallies = Segmenter.segment(signals); selection = nil
        Store.save(rallies, for: url)
    }

    func cancelJob() { cancel.set(); job?.cancel() }

    // MARK: Playback

    private func tick(_ t: Double) {
        guard t.isFinite else { return }
        currentTime = t
        guard player.rate != 0 else { return }
        if momentsActive {
            // Play only the matching moments, one after another.
            let clips = Moments.merged(moments)
            if let cur = clips.first(where: { t >= $0.start - 0.05 && t < $0.end }) {
                if selection != cur.rally { seekingFromList = false; selection = cur.rally }
            } else if ralliesOnly, !clips.isEmpty {
                if let next = clips.first(where: { $0.start > t }) {
                    if selection != next.rally { seekingFromList = false; selection = next.rally }
                    seek(next.start)
                } else { player.pause() }
            }
            return
        }
        let list = filter == .starred ? rallies.filter(\.starred) : kept
        if let cur = list.first(where: { t >= $0.start - 0.05 && t < $0.end }) {
            if selection != cur.id { seekingFromList = false; selection = cur.id }
        } else if ralliesOnly, !list.isEmpty {
            if let next = list.first(where: { $0.start > t }) {
                seekingFromList = false; selection = next.id
                seek(next.start)
            } else { player.pause() }
        }
    }

    func seek(_ t: Double) {
        player.seek(to: CMTime(seconds: max(0, t), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = t
    }

    /// Called when the list selection changes. Jumps to the rally unless playback itself moved the selection.
    func selectionChanged() {
        defer { seekingFromList = true }
        guard seekingFromList, let r = selected else { return }
        // With an action picked, start at the first matching moment of the rally.
        seek(moments.first { $0.rally == r.id }?.start ?? r.start); player.play()
    }

    func togglePlay() { player.rate == 0 ? player.play() : player.pause() }

    func step(_ d: Int) {
        let list = visible
        guard !list.isEmpty else { return }
        let i = list.firstIndex { $0.id == selection }
        let j = i.map { min(max($0 + d, 0), list.count - 1) } ?? (d > 0 ? list.firstIndex { $0.start > currentTime } ?? 0 : list.lastIndex { $0.end < currentTime } ?? 0)
        selection = list[j].id
    }

    // MARK: Editing

    private func update(_ id: Rally.ID?, _ f: (inout Rally) -> Void) {
        guard let i = rallies.firstIndex(where: { $0.id == id }) else { return }
        let before = (rallies[i].start, rallies[i].end)
        f(&rallies[i])
        if let signals, before != (rallies[i].start, rallies[i].end) { Segmenter.addTouches(to: &rallies, from: signals) }
        if let url = videoURL { Store.save(rallies, for: url) }
    }
    /// Stars the best rallies that fit in about `minutes` of video and shows them. Stars set before
    /// are replaced or kept, as the user chooses.
    func pickHighlights(minutes: Double) {
        guard videoURL != nil, busy == nil else { return }
        let had = rallies.filter(\.starred).count
        var keepOld = false
        if had > 0 {
            let a = NSAlert()
            a.messageText = "\(had) rallies are starred already"
            a.informativeText = "Replace them with the automatic pick, or add the pick to them?"
            a.addButton(withTitle: "Replace"); a.addButton(withTitle: "Add"); a.addButton(withTitle: "Cancel")
            switch a.runModal() {
            case .alertFirstButtonReturn: keepOld = false
            case .alertSecondButtonReturn: keepOld = true
            default: return
            }
        }
        let picked = Set(Highlights.pick(rallies, seconds: minutes * 60))
        guard !picked.isEmpty else { errorMessage = "No rallies with touches to pick from. Analyze the video first."; return }
        for i in rallies.indices { rallies[i].starred = picked.contains(rallies[i].id) || (keepOld && rallies[i].starred) }
        if let url = videoURL { Store.save(rallies, for: url) }
        action = .any; court = .either; filter = .starred; order = .time
        selection = rallies.first(where: \.starred)?.id
    }

    func toggleStar(_ id: Rally.ID? = nil) { update(id ?? selection) { $0.starred.toggle(); if $0.starred { $0.keep = true } } }
    func toggleKeep(_ id: Rally.ID? = nil) { update(id ?? selection) { $0.keep.toggle(); if !$0.keep { $0.starred = false } } }
    /// Marks (or unmarks) the rally as the first of a set, overriding the automatic guess.
    func toggleSetStart(_ id: Rally.ID) {
        let now = scores[id]?.startsSet ?? false
        update(id) { $0.setStart = !now }
    }
    func nudge(start d: Double) { update(selection) { $0.start = max(0, min($0.start + d, $0.end - 0.5)) }; if let r = selected { seek(r.start) } }
    func nudge(end d: Double) { update(selection) { $0.end = max($0.start + 0.5, min($0.end + d, duration)) }; if let r = selected { seek(max(r.start, r.end - 2)) } }
    func setStartHere() { update(selection) { if currentTime < $0.end - 0.5 { $0.start = currentTime } } }
    func setEndHere() { update(selection) { if currentTime > $0.start + 0.5 { $0.end = currentTime } } }

    /// Adds a rally the detector missed, around the current playhead.
    func addRallyHere() {
        let r = Rally(start: max(0, currentTime - 2), end: min(duration, currentTime + 8))
        rallies.append(r); rallies.sort { $0.start < $1.start }
        if let signals { Segmenter.addTouches(to: &rallies, from: signals) }
        seekingFromList = false; selection = r.id
        if let url = videoURL { Store.save(rallies, for: url) }
    }

    // MARK: Editing touches

    static let touchNames = ["serve", "pass", "set", "attack", "block", "dig", "free", "floor"]

    private func editTouches(_ f: (inout [Touch]) -> Void) {
        update(selection) { r in
            var t = r.touches ?? []
            f(&t)
            r.touches = t.sorted { $0.t < $1.t }
            r.touchesEdited = true
        }
    }
    func renameTouch(_ i: Int, to action: String) { editTouches { if $0.indices.contains(i) { $0[i].action = action } } }
    func setTouchCourt(_ i: Int, near: Bool) { editTouches { if $0.indices.contains(i) { $0[i].near = near } } }
    func moveTouchHere(_ i: Int) { let t = currentTime; editTouches { if $0.indices.contains(i) { $0[i].t = t } } }
    func deleteTouch(_ i: Int) { editTouches { if $0.indices.contains(i) { $0.remove(at: i) } } }
    /// Adds a touch at the playhead, on the court of the touch before it (flip it afterwards if needed).
    func addTouchHere(_ action: String) {
        guard let r = selected, currentTime >= r.start, currentTime <= r.end else {
            errorMessage = "Move the playhead inside the selected rally first, to the moment of the touch."
            return
        }
        let t = currentTime
        editTouches { list in list.append(Touch(t: t, action: action, near: list.last { $0.t <= t }?.near ?? list.first?.near)) }
    }
    /// Replaces a rally's touches and marks (used by the review window, which keeps its own undo list).
    func setTouches(_ id: Rally.ID, _ touches: [Touch]?, edited: Bool?, checked: Bool?) {
        guard let i = rallies.firstIndex(where: { $0.id == id }) else { return }
        rallies[i].touches = touches; rallies[i].touchesEdited = edited; rallies[i].touchesChecked = checked
        if let url = videoURL { Store.save(rallies, for: url) }
    }
    func setTouchesChecked(_ on: Bool) { update(selection) { $0.touchesChecked = on } }
    /// Throws away hand edits of the selected rally's touches and goes back to the automatic ones.
    func resetTouches() {
        guard let i = rallies.firstIndex(where: { $0.id == selection }) else { return }
        rallies[i].touchesEdited = nil; rallies[i].touchesChecked = nil
        if let signals { Segmenter.addTouches(to: &rallies, from: signals) }
        if let url = videoURL { Store.save(rallies, for: url) }
    }
    var checkedCount: Int { rallies.filter { $0.touchesChecked == true }.count }

    // MARK: Export

    enum ExportKind { case condensed, highlights, clips }

    /// Exports the matching moments as one video.
    // MARK: Player reels

    func findPlayers() {
        guard let url = videoURL, let signals, busy == nil else { return }
        let old = Dictionary(players.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        busy = "Finding players"; progress = 0; eta = ""
        let list = rallies
        job = Task {
            do {
                var found = try await PlayerScanner.scan(video: url, rallies: list, signals: signals, thumbs: Store.thumbsURL(url),
                                                         progress: { p in Task { @MainActor in self.progress = p } })
                // Keep what the user picked before, where the touch is still there.
                for i in found.indices { if let o = old[found[i].id], o.player != nil, o.candidates.first == found[i].candidates.first || o.chosen == 0 { found[i].player = o.player } }
                _ = PlayerScanner.apply(ignored: ignoredLooks, to: &found)
                players = found; thumbCache = [:]
                Store.save(found, for: url)
            } catch is CancellationError {
            } catch { errorMessage = error.localizedDescription }
            busy = nil
        }
    }

    func playerThumb(_ t: PlayerTouch) -> NSImage? {
        guard let url = videoURL else { return nil }
        let key = "\(t.id)_\(t.chosen)"
        if let img = thumbCache[key] { return img }
        guard let img = NSImage(contentsOf: Store.thumbsURL(url).appendingPathComponent(key + ".jpg")) else { return nil }
        thumbCache[key] = img
        return img
    }

    func assign(_ ids: [String], to name: String?) {
        var set = Set(ids)
        // The same player serves until her team loses a rally: a serve given to a player carries to
        // the other serves of that run (and taking it back clears them), unless they were given to someone else.
        if ids.count == 1, let t = players.first(where: { $0.id == ids[0] }), t.action == "serve" {
            let was = t.player
            for other in serveRun(of: t) where other.player == was || other.player == nil { set.insert(other.id) }
        }
        for i in players.indices where set.contains(players[i].id) { players[i].player = name }
        if let url = videoURL { Store.save(players, for: url) }
    }

    /// The near-court serves of the unbroken run of rallies around this serve in which the near team served.
    func serveRun(of serve: PlayerTouch) -> [PlayerTouch] {
        let order = kept.sorted { $0.start < $1.start }
        guard let at = order.firstIndex(where: { $0.id == serve.rally }) else { return [] }
        let line = scores
        func sameRun(_ a: Rally, _ b: Rally) -> Bool {   // b directly follows a, in the same set, both served from the near court
            a.serveNear == true && b.serveNear == true && line[a.id]?.set == line[b.id]?.set && line[b.id]?.startsSet != true
        }
        var lo = at, hi = at
        while lo > 0, sameRun(order[lo - 1], order[lo]) { lo -= 1 }
        while hi + 1 < order.count, sameRun(order[hi], order[hi + 1]) { hi += 1 }
        let run = Set(order[lo...hi].map(\.id))
        return players.filter { $0.action == "serve" && run.contains($0.rally) && $0.id != serve.id && $0.hidden != true }
    }

    /// The first choice was the wrong person: show the next closest one instead.
    func nextCandidate(_ id: String) {
        guard let i = players.firstIndex(where: { $0.id == id }), players[i].candidates.count > 1 else { return }
        players[i].chosen = (players[i].chosen + 1) % players[i].candidates.count
        players[i].number = nil
        if let url = videoURL { Store.save(players, for: url) }
    }

    /// This person is never a player (a referee, a coach, the other team): every touch that picked
    /// someone dressed the same moves to its next closest person.
    func neverPick(_ id: String) {
        guard let url = videoURL, let t = players.first(where: { $0.id == id }), let look = t.candidates[t.chosen].look else { return }
        ignoredLooks.append(look)
        _ = PlayerScanner.apply(ignored: ignoredLooks, to: &players)
        Store.saveIgnored(ignoredLooks, for: url); Store.save(players, for: url)
    }

    func forgetIgnored() {
        guard let url = videoURL else { return }
        ignoredLooks = []; Store.saveIgnored([], for: url)
        for i in players.indices { players[i].hidden = nil }
        Store.save(players, for: url)
    }

    func showMoment(_ t: Double) {
        if let r = rallies.first(where: { t >= $0.start && t <= $0.end }) { seekingFromList = false; selection = r.id }
        player.pause(); seek(max(0, t - 1.5))
        NSApp.windows.first { $0.title == "RallyCut" }?.makeKeyAndOrderFront(nil)
    }

    func exportPlayerReel(_ touches: [PlayerTouch], action: ActionFilter, reencode: Bool = false) {
        guard let url = videoURL, busy == nil, !touches.isEmpty else { return }
        let bounds = Dictionary(rallies.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let moments = touches.map { t -> Moment in
            let pad = (ActionFilter.allCases.first { $0 != .any && $0.matches(t.action) } ?? action).padding
            let r = bounds[t.rally]
            return Moment(rally: t.rally, t: t.t, start: max(r?.start ?? 0, t.t - pad.before), end: min(r?.end ?? .infinity, t.t + pad.after))
        }
        let clips = Moments.merged(moments)
        let who = playerName.trimmingCharacters(in: .whitespaces)
        let p = NSSavePanel()
        p.nameFieldStringValue = url.deletingPathExtension().lastPathComponent + " " + who + " " + action.noun + (reencode ? ".mp4" : ".mov")
        p.allowedContentTypes = [reencode ? .mpeg4Movie : .quickTimeMovie]
        guard p.runModal() == .OK, let dest = p.url else { return }
        let ranges = clips.map { CMTimeRange(start: CMTime(seconds: $0.start, preferredTimescale: 600), end: CMTime(seconds: $0.end, preferredTimescale: 600)) }
        busy = "Exporting"; progress = 0; eta = ""; lastExport = nil
        player.pause()
        job = Task {
            do {
                try await Exporter.joined(asset: AVURLAsset(url: url), ranges: ranges, to: dest, reencode: reencode,
                                          progress: { p in Task { @MainActor in self.progress = p } })
                lastExport = dest
            } catch is CancellationError {
            } catch { errorMessage = error.localizedDescription }
            busy = nil
        }
    }

    func exportMoments(reencode: Bool = false) {
        guard let url = videoURL, busy == nil else { return }
        let clips = Moments.merged(moments)
        guard !clips.isEmpty else { errorMessage = "No touches match. Pick an action and a court first."; return }
        let p = NSSavePanel()
        p.nameFieldStringValue = url.deletingPathExtension().lastPathComponent + " " + momentTitle.replacingOccurrences(of: ",", with: "") + (reencode ? ".mp4" : ".mov")
        p.allowedContentTypes = [reencode ? .mpeg4Movie : .quickTimeMovie]
        guard p.runModal() == .OK, let dest = p.url else { return }
        let ranges = clips.map { CMTimeRange(start: CMTime(seconds: $0.start, preferredTimescale: 600), end: CMTime(seconds: $0.end, preferredTimescale: 600)) }
        busy = "Exporting"; progress = 0; eta = ""; lastExport = nil
        player.pause()
        job = Task {
            do {
                try await Exporter.joined(asset: AVURLAsset(url: url), ranges: ranges, to: dest, reencode: reencode,
                                          progress: { p in Task { @MainActor in self.progress = p } })
                lastExport = dest
            } catch is CancellationError {
            } catch { errorMessage = error.localizedDescription }
            busy = nil
        }
    }

    func export(_ kind: ExportKind, reencode: Bool = false) {
        guard let url = videoURL, busy == nil else { return }
        let list = kind == .highlights ? rallies.filter(\.starred) : (kind == .clips && !rallies.filter(\.starred).isEmpty && filter == .starred ? rallies.filter(\.starred) : kept)
        guard !list.isEmpty else {
            errorMessage = kind == .highlights ? "Star some rallies first (press S), then export highlights." : "There are no rallies to export."
            return
        }
        let base = url.deletingPathExtension().lastPathComponent
        var dest: URL?
        if kind == .clips {
            let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
            p.prompt = "Export Here"; p.message = "Choose a folder for \(list.count) rally clips"
            if p.runModal() == .OK { dest = p.url }
        } else {
            let p = NSSavePanel()
            p.nameFieldStringValue = base + (kind == .highlights ? " highlights" : " rallies") + (reencode ? ".mp4" : ".mov")
            p.allowedContentTypes = [reencode ? .mpeg4Movie : .quickTimeMovie]
            if p.runModal() == .OK { dest = p.url }
        }
        guard let dest else { return }
        let ranges = list.map { CMTimeRange(start: CMTime(seconds: $0.start, preferredTimescale: 600), end: CMTime(seconds: $0.end, preferredTimescale: 600)) }
        let numbers = list.map { r in (rallies.firstIndex { $0.id == r.id } ?? 0) + 1 }
        busy = "Exporting"; progress = 0; eta = ""; lastExport = nil
        player.pause()
        job = Task {
            do {
                let asset = AVURLAsset(url: url)
                let report: (Double) -> Void = { p in Task { @MainActor in self.progress = p } }
                if kind == .clips {
                    let named = zip(numbers, ranges).map { (name: String(format: "%@ rally %03d", base, $0), range: $1) }
                    try await Exporter.separate(asset: asset, ranges: named, into: dest, progress: report)
                } else {
                    try await Exporter.joined(asset: asset, ranges: ranges, to: dest, reencode: reencode, progress: report)
                }
                lastExport = dest
            } catch is CancellationError {
            } catch { errorMessage = error.localizedDescription }
            busy = nil
        }
    }
}
