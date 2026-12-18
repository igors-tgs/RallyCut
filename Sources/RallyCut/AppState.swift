import AVFoundation
import AppKit
import SwiftUI
import UniformTypeIdentifiers

final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock(); private var v = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return v }
    func set() { lock.lock(); v = true; lock.unlock() }
}

/// The playhead time and the short label over the video. Kept apart from AppState so that the ten
/// time updates a second redraw only the views that show the time.
@MainActor
final class Playhead: ObservableObject {
    @Published var time: Double = 0
    @Published var playing = false
    @Published var note: String?
    private var noteID = 0
    /// Shows a label over the video; it goes away after `seconds`, or stays when that is nil.
    func show(_ text: String, for seconds: Double? = 1.4) {
        noteID += 1; let id = noteID
        note = text
        guard let seconds else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in if self?.noteID == id { self?.note = nil } }
    }
    func clearNote() { noteID += 1; if note != nil { note = nil } }
}

/// A message for the user: a real error, or plain guidance. Shown by the window it was raised in.
struct Notice: Equatable { var text: String; var isError: Bool; var window: String }

enum RallyFilter: String, CaseIterable { case all = "All", kept = "Kept", starred = "Starred" }
enum RallyOrder: String, CaseIterable { case time = "In match order", touches = "Most touches first", best = "Best rallies first" }

@MainActor
final class AppState: ObservableObject {
    @Published var videoURL: URL?
    @Published var rallies: [Rally] = [] { didSet { scores = Scoring.lines(rallies); sets = Scoring.summary(rallies, scores); playListChanged() } }
    @Published private(set) var scores: [Rally.ID: ScoreLine] = [:]
    @Published private(set) var sets: [SetSummary] = []
    /// Analyses made before ball size was recorded cannot tell the two courts apart.
    var needsRescanForSides: Bool { signals.map { !$0.hasBallSize } ?? false }
    @Published var selection: Rally.ID?
    /// The rally the review window was last asked to show.
    @Published var reviewRequest: Rally.ID?
    @Published var filter: RallyFilter = .all { didSet { playListChanged() } }
    @Published var order: RallyOrder = .time
    @Published var action: ActionFilter = .any { didSet { playListChanged() } }
    @Published var court: CourtFilter = .either { didSet { playListChanged() } }
    /// Team names and whether the teams change courts between sets.
    @Published var match = MatchInfo() { didSet { if match != oldValue, let url = videoURL { Store.save(match, for: url) }; playListChanged() } }
    /// For each rally, whether the first team is on the near court.
    var firstNear: [Rally.ID: Bool] { scores.mapValues { match.firstIsNear(set: $0.set) } }
    func firstIsNear(_ id: Rally.ID?) -> Bool { id.flatMap { scores[$0] }.map { match.firstIsNear(set: $0.set) } ?? true }
    func courtLabel(_ c: CourtFilter) -> String {
        let name = (c == .first ? match.first : c == .second ? match.second : c.rawValue).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? c.rawValue : name
    }
    /// The team entries of the court picker say the same as the court entries until the teams are
    /// named or change courts, so they are left out until then.
    var courtChoices: [CourtFilter] {
        let teams = match.switchEnds || match.first != MatchInfo().first || match.second != MatchInfo().second
        return CourtFilter.allCases.filter { teams || ![.first, .second].contains($0) || $0 == court }
    }
    /// The playhead. Views that draw the time observe this object, not AppState.
    let playhead = Playhead()
    var currentTime: Double { get { playhead.time } set { if playhead.time != newValue { playhead.time = newValue } } }
    @Published var duration: Double = 0
    @Published var ralliesOnly = true

    /// The running job, for any window: `busy` is its name ("Finding rallies", "Finding players",
    /// "Exporting") or nil, `progress` runs from 0 to 1, `eta` is "" or text such as "about 3 min left".
    /// `cancelJob()` stops it.
    @Published var busy: String?
    @Published var progress: Double = 0
    @Published var eta: String = ""
    /// True after the search for rallies was stopped before it finished.
    @Published var analysisStopped = false
    @Published var notice: Notice?
    /// A real error. Guidance goes through `hint(_:)`.
    var errorMessage: String? {
        get { notice?.isError == true ? notice?.text : nil }
        set { notice = newValue.map { Notice(text: $0, isError: true, window: Self.keyTitle()) } }
    }
    func hint(_ text: String) { notice = Notice(text: text, isError: false, window: Self.keyTitle()) }
    static let mainTitle = "RallyCut"
    private static func keyTitle() -> String { NSApp.keyWindow?.title ?? mainTitle }
    /// The single-key shortcuts (Space, S, X, N, [ and ]) only work while the main window is in
    /// front and no text is being typed.
    @Published var mainKey = true
    @Published var typing = false
    var keysOn: Bool { videoURL != nil && mainKey && !typing }
    /// The touching player at each near-court touch (found by "Find Players"), and the player being picked.
    @Published var players: [PlayerTouch] = []
    @Published var camera: CameraCheck?
    @Published var cameraNoticeClosed = false
    @Published var playerName = "" { didSet { if playerName != oldValue, let url = videoURL { Store.savePlayerName(playerName, for: url) } } }
    @Published var ignoredLooks: [[Float]] = []
    private var thumbCache = [String: NSImage]()
    @Published var lastExport: URL?

    let player = AVPlayer()
    private var signals: Signals?
    private var job: Task<Void, Never>?
    private var cancel = CancelFlag()
    private var observer: Any?
    private var rateWatch: NSKeyValueObservation?
    private var boundary: Any?
    private var boundaryEnds = [Double]()
    /// The selection that playback itself just set: the list must not seek for it.
    private var fromPlayback: Rally.ID?
    /// A rally outside the play list that the user clicked: it plays through once, even when left out.
    private var solo: Rally.ID?
    /// Set while a jump to the next rally is on its way, so the same seek is not sent twice.
    private var jumping: Int?
    private var jumpCount = 0
    private var endShown = false

    init() {
        // Both observers call back on the main queue. The 0.1 s poll is the safety net; the boundary
        // observer (see playListChanged) fires right at the end of each rally.
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] t in
            MainActor.assumeIsolated { self?.tick(t.seconds) }
        }
        rateWatch = player.observe(\.rate) { [weak self] p, _ in
            let on = p.rate != 0
            DispatchQueue.main.async { MainActor.assumeIsolated { if let h = self?.playhead, h.playing != on { h.playing = on } } }
        }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.keyWindowChanged() }
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.keyWindowChanged() } }
            }
        }
    }

    private func keyWindowChanged() {
        let on = NSApp.keyWindow.map { $0.title == Self.mainTitle } ?? mainKey
        if on != mainKey { mainKey = on }
    }

    /// True when an action or court is picked: the list, playback and export then follow the matching moments.
    var momentsActive: Bool { action != .any || court != .either }
    /// Matching touches in the kept rallies (or the starred ones, when that filter is on).
    var moments: [Moment] {
        guard momentsActive else { return [] }
        if let m = momentsCache { return m }
        let m = Moments.find(in: filter == .starred ? rallies.filter(\.starred) : kept, action: action, court: court, firstNear: firstNear)
        momentsCache = m; momentCounts = m.reduce(into: [:]) { $0[$1.rally, default: 0] += 1 }
        return m
    }
    private var momentsCache: [Moment]?
    private var momentCounts = [Rally.ID: Int]()
    func momentCount(_ id: Rally.ID) -> Int { _ = moments; return momentCounts[id] ?? 0 }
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
        // A job of the video before is stopped and forgotten: what it still reports is ignored.
        job?.cancel(); cancel.set(); jobID += 1; busy = nil; eta = ""; analysisStopped = false
        videoURL = url
        match = Store.loadMatch(url); court = .either
        players = Store.loadPlayers(url); thumbCache = [:]; ignoredLooks = Store.loadIgnored(url)
        playerName = Store.loadPlayerName(url) ?? Self.mostPicked(players) ?? ""
        solo = nil; jumping = nil; playhead.clearNote()
        player.replaceCurrentItem(with: AVPlayerItem(url: url))
        signals = Store.loadSignals(url)
        rallies = Store.loadRallies(url) ?? signals.map { Segmenter.segment($0) } ?? []
        // Rallies saved by an earlier version have no touches yet: add them without losing edits.
        if let signals, !Store.touchesAreCurrent(url) || rallies.contains(where: { $0.touches == nil }) {
            Segmenter.addTouches(to: &rallies, from: signals)
            Store.save(rallies, for: url)
        }
        selection = nil; lastExport = nil; notice = nil
        camera = Store.loadCamera(url); cameraNoticeClosed = false
        Task {
            let d = (try? await AVURLAsset(url: url).load(.duration).seconds) ?? 0
            guard videoURL == url else { return }
            duration = d
            if signals == nil { analyze() } else { checkCamera() }
        }
    }

    /// The name given to the most pictures, for videos whose picks were saved before the name was.
    private static func mostPicked(_ players: [PlayerTouch]) -> String? {
        Dictionary(grouping: players.compactMap(\.player), by: { $0 }).max { ($0.value.count, $1.key) < ($1.value.count, $0.key) }?.key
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

    // MARK: Jobs

    private var jobID = 0
    private var jobStart = Date()
    private var etaFrom = 0.0
    private var etaSamples = [(t: Double, p: Double)]()
    private var etaSeconds: Double?
    private var etaMinutes: Int?

    /// Starts a job and returns its number. Progress below `etaFrom` is not used for the time
    /// estimate (a quick first pass would make it far too short).
    private func begin(_ name: String, etaFrom: Double = 0) -> Int {
        jobID += 1
        busy = name; progress = 0; eta = ""
        jobStart = Date(); self.etaFrom = etaFrom; etaSamples = []; etaSeconds = nil; etaMinutes = nil
        return jobID
    }

    /// Progress of job `id`, with the time left worked out from how fast the last half minute went.
    /// Nothing is shown for the first seconds, until the pace is known.
    private func report(_ p: Double, _ id: Int) {
        guard id == jobID, busy != nil else { return }
        if p >= 1 || abs(p - progress) >= 0.002 { progress = p }
        let now = Date().timeIntervalSince(jobStart)
        guard p >= etaFrom, p < 1 else { return }
        if let last = etaSamples.last, now - last.t < 0.5 { return }
        etaSamples.append((now, p))
        while etaSamples.count > 2, now - etaSamples[1].t >= 30 { etaSamples.removeFirst() }
        guard let first = etaSamples.first, now - first.t >= 5, p > first.p else { return }
        let raw = (1 - p) * (now - first.t) / (p - first.p)
        let left = etaSeconds.map { 0.8 * $0 + 0.2 * raw } ?? raw
        etaSeconds = left
        // The minutes only change once the estimate has clearly moved, so the text does not flicker.
        if etaMinutes == nil || abs(left / 60 - Double(etaMinutes!)) > 0.7 { etaMinutes = max(1, Int((left / 60).rounded())) }
        let text = left < 50 ? "less than a minute left" : "about \(etaMinutes!) min left"
        if text != eta { eta = text }
    }
    private func reporter(_ id: Int) -> @Sendable (Double) -> Void { { p in Task { @MainActor in self.report(p, id) } } }

    private func end(_ id: Int) { if id == jobID { busy = nil; eta = "" } }

    func cancelJob() { cancel.set(); job?.cancel() }

    /// Asks before something is thrown away. Returns true when the user agrees.
    private func confirm(_ title: String, _ text: String, button: String) -> Bool {
        let a = NSAlert()
        a.messageText = title; a.informativeText = text; a.alertStyle = .warning
        a.addButton(withTitle: button).hasDestructiveAction = true
        a.addButton(withTitle: "Cancel")
        return a.runModal() == .alertFirstButtonReturn
    }

    // MARK: Analysis

    /// What the user has changed by hand in the rally list, in words, or nil when nothing.
    private var editSummary: String? {
        var parts = [String]()
        func add(_ n: Int, _ one: String, _ many: String) { if n > 0 { parts.append("\(n) \(n == 1 ? one : many)") } }
        add(rallies.filter(\.starred).count, "starred rally", "starred rallies")
        add(rallies.filter { $0.touchesLocked }.count, "rally with touches you fixed or checked", "rallies with touches you fixed or checked")
        add(rallies.filter { $0.setStart != nil }.count, "set mark", "set marks")
        if let signals {
            let auto = Segmenter.segment(signals)
            let same = { (a: Rally, b: Rally) in abs(a.start - b.start) < 0.01 && abs(a.end - b.end) < 0.01 }
            add(rallies.filter { r in !auto.contains { same($0, r) } }.count, "trimmed or added rally", "trimmed or added rallies")
            add(rallies.filter { r in auto.contains { same($0, r) && $0.keep != r.keep } }.count, "keep or leave-out choice", "keep or leave-out choices")
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// "Find Rallies Again" from the menu: asks first when there are edits to lose.
    func findRalliesAgain() {
        guard videoURL != nil, busy == nil else { return }
        if !rallies.isEmpty, let edits = editSummary {
            let fixed = rallies.contains { $0.touchesLocked }
            guard confirm("Find the rallies again?",
                          "This takes a few minutes and replaces the rally list for this video. You have: \(edits). Stars, trims, added rallies, keep choices and set marks will be lost."
                          + (fixed ? " Touches you fixed or checked are kept." : "") + " This cannot be undone.",
                          button: "Find Again") else { return }
        }
        analyze()
    }

    func analyze() {
        guard let url = videoURL, busy == nil else { return }
        let flag = CancelFlag(); cancel = flag
        let id = begin("Finding rallies"); analysisStopped = false
        let report = reporter(id)
        job = Task {
            do {
                let sig = try await Task.detached(priority: .userInitiated) {
                    try await Analyzer.analyze(url: url, progress: report, isCancelled: { flag.isSet })
                }.value
                Store.save(sig, for: url)
                // Another video was opened meanwhile: the analysis is saved for later, and nothing else changes.
                guard id == jobID, videoURL == url else { return }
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
                solo = nil; selection = nil
                rallies = fresh
                Store.save(rallies, for: url)
                checkCamera(again: true)
            } catch is CancellationError { if id == jobID { analysisStopped = true }
            } catch { if id == jobID { errorMessage = error.localizedDescription } }
            end(id)
        }
    }

    /// Throw away manual edits and rebuild the rally list from the stored analysis. Asks first.
    func resetRallies() {
        guard let signals, let url = videoURL, busy == nil else { return }
        if let edits = editSummary {
            guard confirm("Reset all rallies to the automatic ones?",
                          "You will lose your changes to this video: \(edits). Touches you fixed by hand are lost too. This cannot be undone.",
                          button: "Reset") else { return }
        }
        solo = nil; selection = nil
        rallies = Segmenter.segment(signals)
        Store.save(rallies, for: url)
    }

    // MARK: Playback

    /// A stretch that plays with "Skip dead time" on: a whole rally, or a matching moment.
    private struct Span { let start: Double, end: Double, rally: Rally.ID }
    private var spanCache: [Span]?
    /// The kept rallies (the starred ones when that filter is on), or the matching moments when an
    /// action or court is picked. In list order, which is match order.
    private func spans() -> [Span] {
        if let c = spanCache { return c }
        let list: [Span] = momentsActive
            ? Moments.merged(moments).map { Span(start: $0.start, end: $0.end, rally: $0.rally) }
            : (filter == .starred ? rallies.filter(\.starred) : kept).map { Span(start: $0.start, end: $0.end, rally: $0.id) }
        spanCache = list
        return list
    }

    /// Called whenever the rallies or what is picked change: forgets what was worked out from them and
    /// asks the player to call back at the end of each stretch, so the jump starts there and not up
    /// to a tenth of a second later. The periodic poll stays as the backup.
    private func playListChanged() {
        spanCache = nil; momentsCache = nil
        var ends = spans().map(\.end)
        if let solo, let r = rallies.first(where: { $0.id == solo }) { ends.append(r.end) }
        guard ends != boundaryEnds else { return }
        boundaryEnds = ends
        if let boundary { player.removeTimeObserver(boundary) }
        boundary = nil
        guard !ends.isEmpty else { return }
        // A hair after each end, never before it: the jump itself still waits for the true end.
        let times = ends.map { NSValue(time: CMTime(value: Int64(($0 * 6000).rounded(.up)) + 1, timescale: 6000)) }
        boundary = player.addBoundaryTimeObserver(forTimes: times, queue: .main) { [weak self] in
            MainActor.assumeIsolated { if let self { self.tick(self.player.currentTime().seconds) } }
        }
    }

    /// Moves the selection without making the list seek to it.
    private func select(_ id: Rally.ID) {
        if selection != id { fromPlayback = id; selection = id }
    }

    private func tick(_ t: Double) {
        guard t.isFinite else { return }
        currentTime = t
        guard player.rate != 0 else { return }
        if endShown { endShown = false; playhead.clearNote() }
        // A rally the user clicked plays to its end, even when it is not in the play list.
        if let id = solo {
            if let r = rallies.first(where: { $0.id == id }), t >= r.start - 0.05, t < r.end { return }
            solo = nil
            DispatchQueue.main.async { [weak self] in self?.playListChanged() }
        }
        let list = spans()
        if let cur = list.first(where: { t >= $0.start - 0.05 && t < $0.end }) {
            select(cur.rally)
        } else if ralliesOnly, !list.isEmpty, jumping == nil {
            if let next = list.first(where: { $0.start > t }) {
                select(next.rally)
                jump(to: next)
            } else {
                player.pause()
                endShown = true
                playhead.show(momentsActive ? "That was the last one. Press Space to watch again." : "That was the last rally. Press Space to watch again.", for: nil)
            }
        }
    }

    /// The jump to the next stretch: an exact seek to its first frame, as before. Until the seek has
    /// landed, tick() does not send it again.
    private func jump(to next: Span) {
        jumpCount += 1; let id = jumpCount
        jumping = id
        // The target is rounded up on a fine time scale (at most 11 millionths of a second late), never down:
        // rounded to the nearest 1/600 s it could fall up to 0.8 ms before the rally, on the frame before it.
        let target = CMTime(value: Int64((max(0, next.start) * 90000).rounded(.up)), timescale: 90000)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in if self?.jumping == id { self?.jumping = nil } }
        }
        // In case the player never answers.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in if self?.jumping == id { self?.jumping = nil } }
        currentTime = next.start
        if let n = rallies.firstIndex(where: { $0.id == next.rally }) { playhead.show("Rally \(n + 1)") }
    }

    func seek(_ t: Double) {
        jumping = nil
        player.seek(to: CMTime(seconds: max(0, t), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = t
    }

    /// A click or drag on the timeline. While paused, the rally under the playhead becomes the selected one,
    /// so the panels and the keys act on what the picture shows.
    func scrub(to t: Double) {
        seek(t)
        if player.rate == 0, let r = rallies.first(where: { t >= $0.start && t < $0.end }) { select(r.id) }
    }

    /// Called when the list selection changes. Jumps to the rally unless playback itself moved the selection.
    func selectionChanged() {
        defer { fromPlayback = nil }
        if let f = fromPlayback, f == selection { return }
        guard let r = selected else { return }
        let inList = spans().contains { $0.rally == r.id }
        if solo != (inList ? nil : r.id) { solo = inList ? nil : r.id; playListChanged() }
        // With an action picked, start at the first matching moment of the rally.
        seek(moments.first { $0.rally == r.id }?.start ?? r.start); player.play()
    }

    func togglePlay() {
        guard player.rate == 0 else { player.pause(); return }
        // After the last rally there is nothing left to play: start over from the first one.
        let t = player.currentTime().seconds, list = spans()
        if ralliesOnly, solo == nil, let first = list.first, !list.contains(where: { t < $0.end }) {
            select(first.rally); seek(first.start)
        }
        player.play()
    }

    func step(_ d: Int) {
        let list = visible
        guard !list.isEmpty else { return }
        let i = list.firstIndex { $0.id == selection }
        let j = i.map { min(max($0 + d, 0), list.count - 1) } ?? (d > 0 ? list.firstIndex { $0.start > currentTime } ?? 0 : list.lastIndex { $0.end < currentTime } ?? 0)
        if i == j { NSSound.beep() }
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
            a.messageText = had == 1 ? "1 rally is starred already" : "\(had) rallies are starred already"
            a.informativeText = had == 1 ? "Replace it with the automatic pick, or add the pick to it?" : "Replace them with the automatic pick, or add the pick to them?"
            a.addButton(withTitle: "Replace"); a.addButton(withTitle: "Add"); a.addButton(withTitle: "Cancel")
            switch a.runModal() {
            case .alertFirstButtonReturn: keepOld = false
            case .alertSecondButtonReturn: keepOld = true
            default: return
            }
        }
        let picked = Set(Highlights.pick(rallies, seconds: minutes * 60))
        guard !picked.isEmpty else { hint("There are no rallies with touches to pick from yet. Wait for Find Rallies to finish, or run Rally > Find Rallies Again."); return }
        for i in rallies.indices { rallies[i].starred = picked.contains(rallies[i].id) || (keepOld && rallies[i].starred) }
        if let url = videoURL { Store.save(rallies, for: url) }
        action = .any; court = .either; filter = .starred; order = .time
        selection = rallies.first(where: \.starred)?.id
    }

    /// A short message over the video, for a key that could not do its job.
    private func say(_ text: String) { playhead.show(text, for: 3) }
    private func needsSelection() -> Bool { if selected == nil { say("Select a rally first."); return true }; return false }

    func toggleStar(_ id: Rally.ID? = nil) {
        if id == nil, needsSelection() { return }
        update(id ?? selection) { $0.starred.toggle(); if $0.starred { $0.keep = true } }
    }
    func toggleKeep(_ id: Rally.ID? = nil) {
        if id == nil, needsSelection() { return }
        update(id ?? selection) { $0.keep.toggle(); if !$0.keep { $0.starred = false } }
    }
    /// Marks (or unmarks) the rally as the first of a set, overriding the automatic guess.
    func toggleSetStart(_ id: Rally.ID) {
        let now = scores[id]?.startsSet ?? false
        update(id) { $0.setStart = !now }
    }
    /// How far a rally may be stretched: from the end of the rally before it to the start of the one
    /// after it, so that one rally can never cover another. (Never tighter than the rally already is.)
    private func room(for r: Rally) -> (lo: Double, hi: Double) {
        let before = rallies.filter { $0.id != r.id && $0.start < r.start }.map(\.end).max() ?? 0
        let after = rallies.filter { $0.id != r.id && $0.start > r.start }.map(\.start).min() ?? max(duration, r.end)
        return (min(before, r.start), max(after, r.end))
    }
    func nudge(start d: Double) {
        guard let r = selected else { return }
        let lo = room(for: r).lo
        if d < 0, r.start + d < lo - 0.01 { say("The rally before this one ends here.") }
        update(selection) { $0.start = max(lo, min($0.start + d, $0.end - 0.5)) }
        if let r = selected { seek(r.start) }
    }
    func nudge(end d: Double) {
        guard let r = selected else { return }
        let hi = room(for: r).hi
        if d > 0, r.end + d > hi + 0.01 { say(hi >= duration ? "The video ends here." : "The next rally starts here.") }
        update(selection) { $0.end = max($0.start + 0.5, min($0.end + d, hi)) }
        if let r = selected { seek(max(r.start, r.end - 2)) }
    }
    func setStartHere() {
        guard let r = selected else { say("Select a rally first."); return }
        let t = currentTime, lo = room(for: r).lo
        guard t < r.end - 0.5 else { say("Rally \(number(r)) ends before this point. Move the video to where it should start."); return }
        if t < lo { say("The start was set to where the rally before ends.") }
        update(selection) { $0.start = max(t, lo) }
    }
    func setEndHere() {
        guard let r = selected else { say("Select a rally first."); return }
        let t = currentTime, hi = room(for: r).hi
        guard t > r.start + 0.5 else { say("Rally \(number(r)) starts after this point. Move the video to where it should end."); return }
        if t > hi { say("The end was set to where the next rally starts.") }
        update(selection) { $0.end = min(t, hi) }
    }
    /// The number shown in the list.
    func number(_ r: Rally) -> Int { (rallies.firstIndex { $0.id == r.id } ?? 0) + 1 }

    /// Adds a rally the detector missed, around the current playhead, in the gap between its neighbors.
    func addRallyHere() {
        guard videoURL != nil else { return }
        let t = currentTime
        if let inside = rallies.first(where: { t >= $0.start && t <= $0.end }) {
            select(inside.id); say("This moment is already in rally \(number(inside))."); return
        }
        let lo = rallies.filter { $0.end < t }.map(\.end).max() ?? 0, hi = rallies.filter { $0.start > t }.map(\.start).min() ?? duration
        let r = Rally(start: max(lo, t - 2), end: min(hi, t + 8))
        guard r.duration >= 0.5 else { say("There is no room for a rally here."); return }
        rallies.append(r); rallies.sort { $0.start < $1.start }
        if let signals { Segmenter.addTouches(to: &rallies, from: signals) }
        select(r.id)
        if let url = videoURL { Store.save(rallies, for: url) }
    }

    // MARK: Editing touches

    static let touchNames = ["serve", "pass", "set", "attack", "block", "dig", "free", "floor"]
    /// The name shown for a touch. The saved names stay as they are.
    static func touchLabel(_ action: String) -> String { action == "free" ? "free ball" : action == "floor" ? "landed" : action }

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
            hint("Pause the video on the moment of the touch, inside the selected rally, then add it.")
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
        guard confirm("Go back to the automatic touches for this rally?", "Your fixes to the touches of rally \(i + 1) will be lost.", button: "Reset") else { return }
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
        guard let url = videoURL, busy == nil else { return }
        guard let signals, !rallies.isEmpty else { hint("Find the rallies in the main window first."); return }
        let old = Dictionary(players.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        // The scan starts with a quick pass over some touches (its first tenth); the estimate waits for the main pass.
        let id = begin("Finding players", etaFrom: 0.1)
        let list = rallies, report = reporter(id)
        // The new pictures go to a folder of their own and replace the saved ones only when the scan
        // has finished, so a canceled or failed scan leaves the earlier results as they were.
        let thumbs = Store.thumbsURL(url), fresh = thumbs.appendingPathExtension("new")
        job = Task {
            do {
                var found = try await PlayerScanner.scan(video: url, rallies: list, signals: signals, thumbs: fresh, progress: report)
                // Keep what the user picked before, where the touch is still there.
                for i in found.indices { if let o = old[found[i].id], o.player != nil, o.candidates.first == found[i].candidates.first || o.chosen == 0 { found[i].player = o.player } }
                _ = PlayerScanner.apply(ignored: videoURL == url ? ignoredLooks : Store.loadIgnored(url), to: &found)
                try? FileManager.default.removeItem(at: thumbs)
                try FileManager.default.moveItem(at: fresh, to: thumbs)
                Store.save(found, for: url)
                if id == jobID, videoURL == url {
                    players = found; thumbCache = [:]
                    if found.isEmpty { hint("No touches were found on the near court in this video.") }
                }
            } catch {
                try? FileManager.default.removeItem(at: fresh)
                if id == jobID, !(error is CancellationError) { errorMessage = error.localizedDescription }
            }
            end(id)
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
        if let r = rallies.first(where: { t >= $0.start && t <= $0.end }) { select(r.id) }
        player.pause(); seek(max(0, t - 1.5))
        NSApp.windows.first { $0.title == Self.mainTitle }?.makeKeyAndOrderFront(nil)
    }

    /// A save panel that also asks how to save: a fast copy (.mov) or an MP4 that plays everywhere.
    /// The choice is remembered. `fixed` skips the question.
    static func savePanel(name: String, fixed: Bool? = nil) -> (panel: NSSavePanel, format: ExportFormat) {
        let p = NSSavePanel(), f = ExportFormat(panel: p, mp4: fixed ?? UserDefaults.standard.bool(forKey: "exportMP4"))
        p.nameFieldStringValue = name + (f.mp4 ? ".mp4" : ".mov")
        p.allowedContentTypes = [f.mp4 ? .mpeg4Movie : .quickTimeMovie]
        if fixed == nil { p.accessoryView = f.view }
        return (p, f)
    }
    private func askWhere(name: String, fixed: Bool? = nil) -> (url: URL, reencode: Bool)? {
        let (p, f) = Self.savePanel(name: name, fixed: fixed)
        guard p.runModal() == .OK, let dest = p.url else { return nil }
        if fixed == nil { UserDefaults.standard.set(f.mp4, forKey: "exportMP4") }
        return (dest, f.mp4)
    }

    /// Joins the clips into one video at a place the user picks. `reencode` nil asks in the save panel.
    private func exportJoined(_ clips: [(start: Double, end: Double)], name: String, reencode: Bool?) {
        guard let url = videoURL, busy == nil, let (dest, mp4) = askWhere(name: name, fixed: reencode) else { return }
        let ranges = clips.map { CMTimeRange(start: CMTime(seconds: $0.start, preferredTimescale: 600), end: CMTime(seconds: $0.end, preferredTimescale: 600)) }
        let id = begin("Exporting"); lastExport = nil
        let report = reporter(id)
        player.pause()
        job = Task {
            do {
                try await Exporter.joined(asset: AVURLAsset(url: url), ranges: ranges, to: dest, reencode: mp4, progress: report)
                if id == jobID { lastExport = dest }
            } catch is CancellationError {
            } catch { if id == jobID { errorMessage = error.localizedDescription } }
            end(id)
        }
    }

    func exportPlayerReel(_ touches: [PlayerTouch], action: ActionFilter, reencode: Bool? = nil) {
        guard let url = videoURL, busy == nil, !touches.isEmpty else { return }
        let bounds = Dictionary(rallies.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let moments = touches.map { t -> Moment in
            let pad = (ActionFilter.allCases.first { $0 != .any && $0.matches(t.action) } ?? action).padding
            let r = bounds[t.rally]
            return Moment(rally: t.rally, t: t.t, start: max(r?.start ?? 0, t.t - pad.before), end: min(r?.end ?? .infinity, t.t + pad.after))
        }
        let who = playerName.trimmingCharacters(in: .whitespaces)
        exportJoined(Moments.merged(moments).map { ($0.start, $0.end) }, name: url.deletingPathExtension().lastPathComponent + " " + who + " " + action.noun, reencode: reencode)
    }

    func exportMoments(reencode: Bool? = nil) {
        guard let url = videoURL, busy == nil else { return }
        let clips = Moments.merged(moments)
        guard !clips.isEmpty else { hint("No touches match. Pick an action and a court first."); return }
        exportJoined(clips.map { ($0.start, $0.end) }, name: url.deletingPathExtension().lastPathComponent + " " + momentTitle.replacingOccurrences(of: ",", with: ""), reencode: reencode)
    }

    /// The rallies "Each Rally as Its Own File" writes: the starred ones while that filter is on, otherwise the kept ones.
    var clipRallies: (list: [Rally], starred: Bool) {
        let starred = rallies.filter(\.starred)
        return filter == .starred && !starred.isEmpty ? (starred, true) : (kept, false)
    }

    func export(_ kind: ExportKind, reencode: Bool? = nil) {
        guard let url = videoURL, busy == nil else { return }
        let list = kind == .highlights ? rallies.filter(\.starred) : kind == .clips ? clipRallies.list : kept
        guard !list.isEmpty else {
            hint(kind == .highlights ? "Star some rallies first (press S), then export them." : "There are no rallies to export.")
            return
        }
        let base = url.deletingPathExtension().lastPathComponent
        guard kind == .clips else {
            exportJoined(list.map { ($0.start, $0.end) }, name: base + (kind == .highlights ? " highlights" : " rallies"), reencode: reencode)
            return
        }
        let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
        p.prompt = "Export Here"; p.message = list.count == 1 ? "Choose a folder for 1 rally clip" : "Choose a folder for \(list.count) rally clips"
        guard p.runModal() == .OK, let dest = p.url else { return }
        let named = list.map { r in (name: String(format: "%@ rally %03d", base, number(r)),
                                     range: CMTimeRange(start: CMTime(seconds: r.start, preferredTimescale: 600), end: CMTime(seconds: r.end, preferredTimescale: 600))) }
        let id = begin("Exporting"); lastExport = nil
        let report = reporter(id)
        player.pause()
        job = Task {
            do {
                try await Exporter.separate(asset: AVURLAsset(url: url), ranges: named, into: dest, progress: report)
                if id == jobID { lastExport = dest }
            } catch is CancellationError {
            } catch { if id == jobID { errorMessage = error.localizedDescription } }
            end(id)
        }
    }
}

/// The "Format" choice under the save panel. Changing it changes the file's extension.
@MainActor
final class ExportFormat: NSObject {
    private(set) var mp4: Bool
    private weak var panel: NSSavePanel?
    let view = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 44))
    private let popup = NSPopUpButton(frame: .zero, pullsDown: false)

    init(panel: NSSavePanel, mp4: Bool) {
        self.panel = panel; self.mp4 = mp4
        super.init()
        let label = NSTextField(labelWithString: "Format:")
        popup.addItems(withTitles: ["Fast (same quality as the original)", "MP4 (plays everywhere, slower)"])
        popup.selectItem(at: mp4 ? 1 : 0)
        popup.target = self; popup.action = #selector(changed)
        let row = NSStackView(views: [label, popup])
        row.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(row)
        NSLayoutConstraint.activate([row.centerXAnchor.constraint(equalTo: view.centerXAnchor), row.centerYAnchor.constraint(equalTo: view.centerYAnchor)])
    }

    /// Called by the popup (and by tests, after picking an item).
    @objc func changed() { choose(mp4: popup.indexOfSelectedItem == 1) }
    func choose(mp4 on: Bool) {
        mp4 = on; popup.selectItem(at: on ? 1 : 0)
        guard let panel else { return }
        let name = (panel.nameFieldStringValue as NSString).deletingPathExtension
        panel.allowedContentTypes = [on ? .mpeg4Movie : .quickTimeMovie]
        panel.nameFieldStringValue = name + (on ? ".mp4" : ".mov")
    }
}

extension Store {
    static func playerNameURL(_ v: URL) -> URL { dir().appendingPathComponent(key(v) + ".player-name.txt") }
    static func loadPlayerName(_ v: URL) -> String? {
        (try? String(contentsOf: playerNameURL(v), encoding: .utf8)).flatMap { $0.isEmpty ? nil : $0 }
    }
    static func savePlayerName(_ name: String, for v: URL) { try? name.write(to: playerNameURL(v), atomically: true, encoding: .utf8) }
}
