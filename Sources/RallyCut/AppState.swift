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
    /// The app's one state object, for code outside the views (the quit question).
    static weak var current: AppState?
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
    @Published var match = MatchInfo() { didSet { if match != oldValue, !loading, let url = videoURL { Store.save(match, for: url) }; playListChanged() } }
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
    /// True while a video that was opened is still being read in: its saved analysis is loading.
    @Published var opening = false
    private var openCount = 0
    /// A new search is replacing a rally list that is on screen: changes to that list would be lost.
    private var refinding: Bool { busy == "Finding rallies" && !keepingList }
    /// The search that is running fills in a missing analysis for a rally list that stays as it is.
    private var keepingList = false
    /// True while values read from disk are being put in place: those are not saved straight back.
    private var loading = false
    /// Says why nothing can be changed yet, and returns true, while the video is still being opened
    /// (its analysis is not in memory yet, so touches could not follow the change).
    private func notReady() -> Bool {
        guard opening else { return false }
        // Over the video when the main window is in front; otherwise where the user is looking.
        let text = "The video is still being opened. Try again in a moment."
        if NSApp.keyWindow?.title == Self.mainTitle { say(text) } else { hint(text) }
        return true
    }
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
    @Published var playerName = "" { didSet { if playerName != oldValue, !loading, let url = videoURL { Store.savePlayerName(playerName, for: url) } } }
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
    private var saveFailureShown = false

    init() {
        AppState.current = self
        // A change that could not be written to disk is said once, not swallowed.
        Store.failed = { [weak self] text in
            Task { @MainActor in
                guard let self, !self.saveFailureShown else { return }
                self.saveFailureShown = true
                self.errorMessage = "Your changes could not be saved, so they will be gone when you close RallyCut. \(text)"
            }
        }
        // Both observers call back on the main queue. The 0.1 s poll is the safety net; the boundary
        // observer (see playListChanged) fires right at the end of each rally.
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] t in
            MainActor.assumeIsolated { self?.tick(t.seconds) }
        }
        rateWatch = player.observe(\.rate) { [weak self] p, _ in
            let on = p.rate != 0
            DispatchQueue.main.async { MainActor.assumeIsolated {
                if let h = self?.playhead, h.playing != on { h.playing = on }
                // One soundtrack at a time: the review window stops when this one starts.
                if on { ReviewModel.current?.player.pause() }
            } }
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
        case .best:
            let need = Highlights.needsWhistle(rallies)
            return list.sorted { (Highlights.score($0, needWhistle: need), $1.start) > (Highlights.score($1, needWhistle: need), $0.start) }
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
        openCount += 1; let opened = openCount
        player.pause()
        videoURL = url; duration = 0; autoRedo = false; touchPending = false
        saveFailureShown = false; keepingList = false; sought = nil; endShown = false; scanMoves = []
        playersMoved = false; touchGen += 1; touchTask?.cancel()
        // What was picked for the video before says nothing about this one.
        loading = true
        match = Store.loadMatch(url); court = .either; action = .any; filter = .all; order = .time
        reviewRequest = nil
        Store.tidyThumbs(url)
        players = Store.loadPlayers(url); thumbCache = [:]; ignoredLooks = Store.loadIgnored(url)
        // A name is only guessed from the tags when none was ever saved: one the user cleared stays cleared.
        let named = Store.loadPlayerName(url), guess = Store.hasPlayerName(url) ? nil : Self.mostPicked(players)
        playerName = named ?? guess ?? ""
        loading = false
        // A guessed name is kept, so it does not change from one day to the next.
        if named == nil, let guess { Store.savePlayerName(guess, for: url) }
        solo = nil; jumping = nil; playhead.clearNote()
        player.replaceCurrentItem(with: AVPlayerItem(url: url))
        // The rally list is small and shows at once. The analysis behind it is big (every frame of
        // the match), so it is read in the background and the window stays responsive.
        let saved = Store.loadRallies(url)
        signals = nil
        rallies = saved ?? []
        selection = nil; lastExport = nil; notice = nil
        camera = Store.loadCamera(url); cameraNoticeClosed = false
        opening = true
        Task {
            let d = (try? await AVURLAsset(url: url).load(.duration).seconds) ?? 0
            guard opened == openCount else { return }
            if d.isFinite, d > 0 { duration = d }
            let read = await Task.detached(priority: .userInitiated) { Store.loadSignals(url) }.value
            guard opened == openCount else { return }
            signals = read
            // A video whose length cannot be read takes the one its analysis recorded.
            if duration <= 0, let known = read?.duration, known.isFinite, known > 0 { duration = known }
            // Read here, not when the video was picked: an analysis that was still being written
            // then may have said meanwhile that the saved touches are not current.
            let current = Store.touchesAreCurrent(url)
            // The analysis is gone but the rally list is there: the analysis is made again and the
            // list, with everything the user did to it, stays.
            guard var sig = read else { opening = false; analyze(keepList: saved?.isEmpty == false); return }
            // An analysis from before the picture's shape was recorded. One of a video that is shown
            // turned, mirrored or upright was made on a sideways or stretched picture and is made
            // again; any other only gets its shape filled in.
            var reshaped = false
            if sig.shape == nil, let look = await Analyzer.picture(of: url) {
                guard opened == openCount else { return }
                if look.redo, !Store.redoDeclined(url) {
                    // The rally list stays if anything was done to it by hand: a star, a fixed touch,
                    // a set mark, a trim, an added rally or a keep choice.
                    let list = rallies, old = sig
                    let auto = await Task.detached(priority: .userInitiated) { Segmenter.segment(old, touches: false) }.value
                    guard opened == openCount else { return }
                    let same = { (a: Rally, b: Rally) in abs(a.start - b.start) < 0.01 && abs(a.end - b.end) < 0.01 }
                    let edited = list.contains { r in r.starred || r.touchesLocked || r.setStart != nil || !auto.contains { same($0, r) && $0.keep == r.keep } }
                    opening = false; autoRedo = true; analyze(keepList: edited && !list.isEmpty); return
                }
                if !look.redo {
                    sig.shape = look.shape; signals = sig
                    reshaped = abs(Double(look.shape) - 9.0 / 16.0) > 0.01
                    let fixed = sig
                    await Task.detached(priority: .utility) { Store.save(fixed, for: url) }.value
                    guard opened == openCount else { return }
                }
            }
            // No saved list, or one from before touch detection last changed: work it out again.
            // The list cannot be changed while the video is opening, so nothing is lost by this.
            let before = rallies, use = sig
            if saved == nil || !current || reshaped || before.contains(where: { $0.touches == nil }) {
                let fresh = await Task.detached(priority: .userInitiated) { () -> [Rally] in
                    guard saved != nil else { return Segmenter.segment(use) }
                    var r = before; Segmenter.addTouches(to: &r, from: use); return r
                }.value
                guard opened == openCount else { return }
                rallies = fresh
                Store.save(rallies, for: url)
                playersSnap()
            }
            opening = false
            syncPlayers()
            checkCamera()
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

    /// Asked when the app is about to quit. A running job is named so the user can let it finish.
    func mayQuit() -> Bool {
        guard let busy else { return true }
        let a = NSAlert()
        a.messageText = "\"\(busy)\" is still running"
        a.informativeText = busy == "Exporting" ? "If you quit now, the video being exported is not saved." : "If you quit now, this work is lost and has to be started again."
        a.alertStyle = .warning
        a.addButton(withTitle: "Keep Working")
        a.addButton(withTitle: "Quit Anyway").hasDestructiveAction = true
        guard a.runModal() == .alertSecondButtonReturn else { return false }
        cancelJob()
        return true
    }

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
            let auto = Segmenter.segment(signals, touches: false)
            let same = { (a: Rally, b: Rally) in abs(a.start - b.start) < 0.01 && abs(a.end - b.end) < 0.01 }
            add(rallies.filter { r in !auto.contains { same($0, r) } }.count, "trimmed or added rally", "trimmed or added rallies")
            add(rallies.filter { r in auto.contains { same($0, r) && $0.keep != r.keep } }.count, "keep or leave-out choice", "keep or leave-out choices")
        } else if !rallies.isEmpty {
            // Without the analysis there is no telling: say so, and ask.
            parts.append("this rally list, and with its analysis missing there is no telling whether you trimmed it, added rallies to it or left some out")
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// "Find Rallies Again" from the menu: asks first when there are edits to lose.
    func findRalliesAgain() {
        guard videoURL != nil, busy == nil, !notReady() else { return }
        if !rallies.isEmpty, let edits = editSummary {
            let fixed = rallies.contains { $0.touchesLocked }
            guard confirm("Find the rallies again?",
                          "This takes a few minutes and replaces the rally list for this video. You have: \(edits). Stars, trims, added rallies, keep choices and set marks will be lost."
                          + (fixed ? " Touches you fixed or checked are kept." : "") + " This cannot be undone.",
                          button: "Find Again") else { return }
        }
        analyze()
    }

    /// `keepList`: the rally list on screen stays, and only the analysis behind it is made again.
    func analyze(keepList: Bool = false) {
        guard let url = videoURL, busy == nil, !opening else { return }
        keepingList = keepList
        let flag = CancelFlag(); cancel = flag
        let id = begin("Finding rallies"); analysisStopped = false
        let report = reporter(id)
        job = Task {
            do {
                // Saving the analysis and cutting it into rallies is heavy too: both stay off the main thread.
                let (sig, found) = try await Task.detached(priority: .userInitiated) { () -> (Signals, [Rally]) in
                    let sig = try await Analyzer.analyze(url: url, progress: report, isCancelled: { flag.isSet })
                    // A cancel in the very last moments still counts.
                    if flag.isSet { throw CancellationError() }
                    return (sig, Segmenter.segment(sig))
                }.value
                // Another video was opened meanwhile: nothing changes.
                guard id == jobID, videoURL == url else { return }
                // Canceled while the result was being cut into rallies: everything stays as it was.
                // The analysis only goes to disk from here on, together with the rallies made from it.
                if flag.isSet { throw CancellationError() }
                let saved = await Task.detached(priority: .userInitiated) { Store.save(sig, for: url) }.value
                // Not written (the disk is full): nothing changes, and the reason was already shown.
                guard saved else { if id == jobID { keepingList = false; autoRedo = false }; end(id); return }
                if id == jobID, videoURL == url, flag.isSet {
                    // Canceled while the analysis was being written. It is on disk now, so it is used,
                    // but the rally list stays: only its touches are worked out again, in the background.
                    signals = sig; Store.touchesStale(url); refreshTouchesSoon()
                    throw CancellationError()
                }
                guard id == jobID, videoURL == url else {
                    // The video was closed in that moment: its saved touches are from the analysis
                    // before, and are worked out again the next time it is opened.
                    Store.touchesStale(url); return
                }
                signals = sig; touchGen += 1
                if keepingList, !rallies.isEmpty {
                    keepingList = false
                    Segmenter.addTouches(to: &rallies, from: sig)
                    if !Store.save(rallies, for: url) { Store.touchesStale(url) }
                    playersSnap(); syncPlayers()
                    checkCamera(again: true)
                    autoRedo = false
                    end(id)
                    return
                }
                // Touches fixed by hand survive a new analysis: they move to the new rally covering the same play.
                let fixed = rallies.filter(\.touchesLocked)
                var fresh = found
                for old in fixed {
                    let overlap = { (r: Rally) in min(r.end, old.end) - max(r.start, old.start) }
                    if let i = fresh.indices.max(by: { overlap(fresh[$0]) < overlap(fresh[$1]) }), overlap(fresh[i]) > 0.5 * old.duration {
                        fresh[i].touches = old.touches; fresh[i].touchesEdited = old.touchesEdited; fresh[i].touchesChecked = old.touchesChecked
                    }
                }
                solo = nil; selection = nil; reviewRequest = nil; sought = nil
                rallies = fresh
                if !Store.save(rallies, for: url) { Store.touchesStale(url) }
                playersSnap(); syncPlayers()
                checkCamera(again: true)
            } catch is CancellationError {
                if id == jobID {
                    analysisStopped = true
                    // An analysis the app started by itself and the user stopped is not started again
                    // on every open. "Find Rallies Again" still makes it.
                    if autoRedo { Store.declineRedo(url) }
                    // A change made just before the search began was waiting for it.
                    if touchPending { refreshTouchesSoon() }
                }
            } catch { if id == jobID { errorMessage = error.localizedDescription; if touchPending { refreshTouchesSoon() } } }
            if id == jobID { keepingList = false; autoRedo = false }
            end(id)
        }
    }

    /// Throw away manual edits and rebuild the rally list from the stored analysis. Asks first.
    func resetRallies() {
        guard !notReady(), let url = videoURL, busy == nil else { return }
        guard let signals else { hint("The automatic rallies for this video are not there yet. Run Rally > Find Rallies Again first."); return }
        if let edits = editSummary {
            guard confirm("Reset all rallies to the automatic ones?",
                          "You will lose your changes to this video: \(edits). Touches you fixed by hand are lost too. This cannot be undone.",
                          button: "Reset") else { return }
        }
        solo = nil; selection = nil; reviewRequest = nil; sought = nil
        rallies = Segmenter.segment(signals); touchGen += 1
        Store.save(rallies, for: url)
        playersSnap(); syncPlayers()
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
        ends.sort()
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
        // Paused: the video's own slider may have moved the picture to another rally.
        guard player.rate != 0 else {
            // The note about the end of the list goes once the picture is somewhere else.
            if endShown, let last = spans().last, t < last.end - 0.3 { endShown = false; playhead.clearNote() }
            // A jump the app made itself (to show a touch, after a trim) says nothing about which
            // rally the user is working on: the selection only follows once the picture moves on from there.
            if let s = sought { if abs(t - s) < 0.05 { return }; sought = nil }
            if jumping == nil { selectUnderPlayhead(t) }
            return
        }
        sought = nil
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
        jumping = nil; sought = max(0, t)
        player.seek(to: CMTime(seconds: max(0, t), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = t
    }

    /// A click or drag on the timeline. While paused, the rally under the playhead becomes the selected one,
    /// so the panels and the keys act on what the picture shows.
    func scrub(to t: Double) {
        seek(t)
        if player.rate == 0 { selectUnderPlayhead(t) }
    }

    /// While paused, the rally under the playhead becomes the selected one. A rally that is left out
    /// of the play list is marked to play through once, as if it had been clicked in the list.
    private func selectUnderPlayhead(_ t: Double) {
        guard let r = rallies.first(where: { t >= $0.start && t < $0.end }) else { return }
        select(r.id)
        let inList = spans().contains { $0.rally == r.id }
        // Not in the same breath: this can be called from the player's own callback at a rally's end.
        if solo != (inList ? nil : r.id) { solo = inList ? nil : r.id; DispatchQueue.main.async { [weak self] in self?.playListChanged() } }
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

    /// `touches`: the change is to the rally's touches only. Those survive a new search for rallies;
    /// stars, trims and keep choices do not, so they are not taken while one is running.
    private func update(_ id: Rally.ID?, touches: Bool = false, _ f: (inout Rally) -> Void) {
        guard let i = rallies.firstIndex(where: { $0.id == id }), !notReady() else { return }
        if refinding && !touches { say("Wait until the rallies are found: a change made now would be lost."); return }
        let before = rallies[i]
        f(&rallies[i])
        // Where a rally starts and ends decides its own touches: those are worked out at once. It
        // also feeds the ball-size reading of the rallies around it, as does whether it is kept;
        // those follow in the background (see refreshTouchesSoon).
        let moved = (before.start, before.end) != (rallies[i].start, rallies[i].end)
        if let signals, moved { Segmenter.addTouches(to: &rallies, from: signals, only: i) }
        // Touches that were worked out again take their player pictures along if they are still
        // about where they were; a touch moved by hand takes its picture wherever it goes.
        if moved { playersSnap() } else { playersFollow(from: before.touches, to: rallies[i].touches) }
        syncPlayers()
        if moved || before.keep != rallies[i].keep || touchPending { refreshTouchesSoon() }
        // With no analysis in memory the touches could not follow the trim: they are not current.
        if moved, signals == nil, let url = videoURL { Store.touchesStale(url) }
        if let url = videoURL { Store.save(rallies, for: url) }
    }
    /// Stars the best rallies that fit in about `minutes` of video and shows them. Stars set before
    /// are replaced or kept, as the user chooses.
    func pickHighlights(minutes: Double) {
        guard videoURL != nil, busy == nil, !notReady() else { return }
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
        guard videoURL != nil, !notReady() else { return }
        if refinding { say("Wait until the rallies are found: a rally added now would be lost."); return }
        let t = currentTime
        if let inside = rallies.first(where: { t >= $0.start && t <= $0.end }) {
            select(inside.id); say("This moment is already in rally \(number(inside))."); return
        }
        let lo = rallies.filter { $0.end < t }.map(\.end).max() ?? 0, hi = rallies.filter { $0.start > t }.map(\.start).min() ?? duration
        let r = Rally(start: max(lo, t - 2), end: min(hi, t + 8))
        guard r.duration >= 0.5 else { say("There is no room for a rally here."); return }
        rallies.append(r); rallies.sort { $0.start < $1.start }
        if let signals, let i = rallies.firstIndex(where: { $0.id == r.id }) { Segmenter.addTouches(to: &rallies, from: signals, only: i) }
        syncPlayers()
        refreshTouchesSoon()
        select(r.id)
        if let url = videoURL { Store.save(rallies, for: url) }
    }

    // MARK: Editing touches

    static let touchNames = ["serve", "pass", "set", "attack", "block", "dig", "free", "floor"]
    /// The name shown for a touch. The saved names stay as they are.
    static func touchLabel(_ action: String) -> String { action == "free" ? "free ball" : action == "floor" ? "landed" : action }

    private func editTouches(in rally: Rally.ID? = nil, _ f: (inout [Touch]) -> Void) {
        update(rally ?? selection, touches: true) { r in
            var t = r.touches ?? []
            f(&t)
            t.sort { $0.t < $1.t }
            // Nothing was changed (the touch that was meant is no longer there): not an edit.
            guard t != (r.touches ?? []) else { return }
            r.touches = t
            r.touchesEdited = true
        }
    }
    /// Where the touch that was meant is now. A menu remembers a touch by its place in the list,
    /// and the list can change while the menu is open (playback moved on to another rally, the
    /// touches were worked out again): `was` is the touch the menu showed, and `rally` its rally.
    private static func place(_ list: [Touch], _ i: Int, _ was: Touch?) -> Int? {
        guard let was else { return list.indices.contains(i) ? i : nil }
        if list.indices.contains(i), list[i] == was { return i }
        return list.firstIndex(of: was)
    }
    func renameTouch(_ i: Int, to action: String, was: Touch? = nil, in rally: Rally.ID? = nil) {
        editTouches(in: rally) { if let j = Self.place($0, i, was) { $0[j].action = action } }
    }
    func setTouchCourt(_ i: Int, near: Bool, was: Touch? = nil, in rally: Rally.ID? = nil) {
        editTouches(in: rally) { if let j = Self.place($0, i, was) { $0[j].near = near } }
    }
    func moveTouchHere(_ i: Int, was: Touch? = nil, in rally: Rally.ID? = nil) {
        let t = currentTime
        guard let r = rallies.first(where: { $0.id == rally ?? selection }), t >= r.start - Rally.lead, t <= r.end + Rally.tail else {
            hint("Pause the video on the moment of the touch, inside the selected rally, then move the touch there.")
            return
        }
        editTouches(in: rally) { if let j = Self.place($0, i, was) { $0[j].t = t } }
    }
    func deleteTouch(_ i: Int, was: Touch? = nil, in rally: Rally.ID? = nil) {
        editTouches(in: rally) { if let j = Self.place($0, i, was) { $0.remove(at: j) } }
    }
    /// Adds a touch at the playhead, on the court of the touch before it (flip it afterwards if needed).
    func addTouchHere(_ action: String) {
        guard let r = selected, currentTime >= r.start - Rally.lead, currentTime <= r.end + Rally.tail else {
            hint("Pause the video on the moment of the touch, inside the selected rally, then add it.")
            return
        }
        let t = currentTime
        editTouches { list in list.append(Touch(t: t, action: action, near: list.last { $0.t <= t }?.near ?? list.first?.near)) }
    }
    /// Replaces a rally's touches and marks (used by the review window, which keeps its own undo list).
    /// Returns false when nothing was changed (the rally is gone, or the video is still being opened).
    @discardableResult func setTouches(_ id: Rally.ID, _ touches: [Touch]?, edited: Bool?, checked: Bool?) -> Bool {
        guard let i = rallies.firstIndex(where: { $0.id == id }) else { return false }
        if opening { hint("The video is still being opened. Try again in a moment."); return false }
        let before = rallies[i].touches
        rallies[i].touches = touches; rallies[i].touchesEdited = edited; rallies[i].touchesChecked = checked
        playersFollow(from: before, to: touches)
        syncPlayers()
        if let url = videoURL { Store.save(rallies, for: url) }
        if touchPending { refreshTouchesSoon() }
        return true
    }
    func setTouchesChecked(_ on: Bool) { update(selection, touches: true) { $0.touchesChecked = on } }
    /// Throws away hand edits of the selected rally's touches and goes back to the automatic ones.
    func resetTouches() {
        guard let i = rallies.firstIndex(where: { $0.id == selection }), !notReady() else { return }
        guard let signals else { hint("The automatic touches for this video are not there yet. Run Rally > Find Rallies Again first."); return }
        guard confirm("Go back to the automatic touches for this rally?", "Your fixes to the touches of rally \(i + 1) will be lost.", button: "Reset") else { return }
        rallies[i].touchesEdited = nil; rallies[i].touchesChecked = nil
        Segmenter.addTouches(to: &rallies, from: signals, only: i)
        // A move made by hand during a player scan is taken back by this.
        let now = rallies[i].touches ?? []
        scanMoves.removeAll { m in !now.contains { abs($0.t - m.to) < 0.015 } }
        playersSnap(); syncPlayers()
        if touchPending { refreshTouchesSoon() }
        if let url = videoURL { Store.save(rallies, for: url) }
    }
    var checkedCount: Int { rallies.filter { $0.touchesChecked == true }.count }

    // MARK: Export

    enum ExportKind { case condensed, highlights, clips }

    /// Exports the matching moments as one video.
    // MARK: Player reels

    func findPlayers() {
        guard let url = videoURL, busy == nil, !notReady() else { return }
        guard let signals, !rallies.isEmpty else { hint(opening ? "The video is still being opened. Try again in a moment." : "Find the rallies in the main window first."); return }
        // The scan starts with a quick pass over some touches (its first tenth); the estimate waits for the main pass.
        let id = begin("Finding players", etaFrom: 0.1)
        let list = rallies, report = reporter(id)
        scanMoves = []
        Store.tidyThumbs(url)
        // The new pictures go to a folder of their own (one per scan, so two scans never share it)
        // and replace the saved ones only when the scan has finished: a canceled or failed scan
        // leaves the earlier results as they were.
        let thumbs = Store.thumbsURL(url), fresh = thumbs.appendingPathExtension("new-\(UUID().uuidString.prefix(8))")
        job = Task {
            defer { try? FileManager.default.removeItem(at: fresh); end(id) }
            do {
                var found = try await PlayerScanner.scan(video: url, rallies: list, signals: signals, thumbs: fresh, progress: report)
                // Only the scan that is still the current job may replace anything.
                try Task.checkCancellation()
                guard id == jobID, videoURL == url else { return }
                // Keep what the user picked, where the touch is still there. The tags are read now,
                // not when the scan started, so tagging while it ran is not lost.
                let old = players
                // A touch moved while the scan ran: its new picture goes to where the touch is now.
                let live = rallies.flatMap { $0.touches ?? [] }.map(\.t)
                for move in scanMoves where live.contains(where: { abs($0 - move.to) < 0.015 }) {
                    guard let i = found.indices.filter({ abs(found[$0].t - move.from) < 0.015 }).min(by: { abs(found[$0].t - move.from) < abs(found[$1].t - move.from) }) else { continue }
                    if found[i].key == nil { found[i].key = found[i].id }
                    found[i].t = move.to
                }
                scanMoves = []
                // Touches that were worked out again while the scan ran (a trim) sit a frame or two
                // from where the scan saw them: its pictures go to where the touches are now.
                _ = snap(&found)
                var used = Set<String>()
                for i in found.indices {
                    guard let o = old.filter({ !used.contains($0.id) && abs($0.t - found[i].t) < 0.015 }).min(by: { abs($0.t - found[i].t) < abs($1.t - found[i].t) }) else { continue }
                    used.insert(o.id)
                    guard o.candidates.indices.contains(o.chosen) else { continue }
                    if o.chosen == 0 { found[i].player = o.player; continue }
                    // Someone other than the first guess was boxed: box the same person again.
                    let was = o.candidates[o.chosen]
                    if let k = found[i].candidates.indices.max(by: { PlayerScanner.iou(found[i].candidates[$0], was) < PlayerScanner.iou(found[i].candidates[$1], was) }),
                       PlayerScanner.iou(found[i].candidates[k], was) > 0.5 {
                        found[i].choose(k); found[i].player = o.player
                    }
                }
                _ = PlayerScanner.apply(ignored: ignoredLooks, to: &found)
                // The scan only looks at the rallies that were kept when it started. Tags on touches
                // of the other rallies are carried over with their pictures.
                let scanned = Set(list.filter(\.keep).map(\.id))
                var taken = Set(found.map(\.id))
                for o in old where !used.contains(o.id) && o.player != nil && !taken.contains(o.id) {
                    guard rallies.contains(where: { r in !scanned.contains(r.id) && (r.touches ?? []).contains { abs($0.t - o.t) < 0.015 } }) else { continue }
                    var o = o; o.key = o.id
                    for k in o.candidates.indices {
                        let name = "\(o.id)_\(k).jpg"
                        try? FileManager.default.copyItem(at: thumbs.appendingPathComponent(name), to: fresh.appendingPathComponent(name))
                    }
                    found.append(o); taken.insert(o.id)
                }
                found.sort { $0.t < $1.t }
                // Swap the picture folders. If the new one cannot be put in place, the old one comes back.
                let fm = FileManager.default, aside = thumbs.appendingPathExtension("old-\(UUID().uuidString.prefix(8))")
                let had = fm.fileExists(atPath: thumbs.path)
                if had { try fm.moveItem(at: thumbs, to: aside) }
                do { try fm.moveItem(at: fresh, to: thumbs) } catch {
                    if had { try? fm.moveItem(at: aside, to: thumbs) }
                    throw error
                }
                try? fm.removeItem(at: aside)
                players = found; thumbCache = [:]
                syncPlayers(save: false)
                Store.save(players, for: url)
                if found.isEmpty { hint("No touches were found on the near court in this video.") }
            } catch {
                if id == jobID, !(error is CancellationError) { errorMessage = error.localizedDescription }
            }
        }
    }

    /// The touches the Player Reel window shows and exports: those still in the rally list.
    var reelPlayers: [PlayerTouch] { players.filter { $0.gone != true } }

    /// Brings the saved player pictures in line with the rally list after it changed: each one is
    /// tied to the rally its moment is in now, takes the name its touch has now, and is set aside
    /// (not deleted) when its touch is gone.
    private func syncPlayers(save: Bool = true) {
        guard !players.isEmpty else { return }
        var next = players
        for i in next.indices {
            let t = next[i].t
            let home = rallies.first { $0.id == next[i].rally && t >= $0.start - 0.015 && t <= $0.end + 0.015 }
                ?? rallies.first { r in (r.touches ?? []).contains { abs($0.t - t) < 0.015 } }
            let touch = home?.touches?.filter { abs($0.t - t) < 0.015 }.min { abs($0.t - t) < abs($1.t - t) }
            // A touch a trim left far outside its rally is no longer part of it (as for the moment clips).
            if let home, let touch, touch.near == true, touch.action != "floor", t >= home.start - Rally.lead - 0.015, t <= home.end + Rally.tail + 0.015 {
                next[i].rally = home.id; next[i].action = touch.action; next[i].gone = nil
            } else { next[i].gone = true }
        }
        // `playersMoved`: an entry was moved just before this, which has to reach the disk too.
        guard next != players || playersMoved else { return }
        playersMoved = false
        // Pictures stay in match order when one was moved past another.
        if !zip(next, next.dropFirst()).allSatisfy({ $0.t <= $1.t }) { next.sort { $0.t < $1.t } }
        if next != players { players = next }
        if save, let url = videoURL { Store.save(players, for: url) }
    }

    /// A touch that was moved in time takes its player picture along.
    private func playersFollow(from old: [Touch]?, to new: [Touch]?) {
        guard !players.isEmpty || busy == "Finding players" else { return }
        let was = (old ?? []).filter { o in !(new ?? []).contains { $0.t == o.t } }
        let now = (new ?? []).filter { n in !(old ?? []).contains { $0.t == n.t } }
        guard was.count == 1, now.count == 1, was[0].action == now[0].action else { return }
        // A scan that is running took its list of touches before this move.
        if busy == "Finding players" { scanMoves.append((was[0].t, now[0].t)) }
        guard let i = players.indices.filter({ abs(players[$0].t - was[0].t) < 0.015 }).min(by: { abs(players[$0].t - was[0].t) < abs(players[$1].t - was[0].t) }) else { return }
        if players[i].key == nil { players[i].key = players[i].id }
        players[i].t = now[0].t
        playersMoved = true
    }
    private var playersMoved = false
    private var scanMoves = [(from: Double, to: Double)]()
    /// The time the app itself last sent the picture to (see tick).
    private var sought: Double?

    /// After touches were worked out again (a new version of the app, a new analysis), the same
    /// touch can sit a frame or two from where it was. A player picture whose touch is no longer
    /// at its exact moment moves to the nearest near-court touch of its rally within a tenth of a
    /// second that no other picture has. Further away than that it is not the same touch.
    private func playersSnap() {
        var list = players
        if snap(&list) { players = list; playersMoved = true }
    }
    /// The same for any list of player pictures. Returns true when one was moved.
    private func snap(_ players: inout [PlayerTouch]) -> Bool {
        guard !players.isEmpty else { return false }
        var touches = [(t: Double, rally: Rally.ID)]()
        for r in rallies { for t in r.touches ?? [] where t.near == true && t.action != "floor" { touches.append((t.t, r.id)) } }
        guard !touches.isEmpty else { return false }
        let ids = Set(rallies.map(\.id))
        func has(_ t: Double) -> Bool { touches.contains { abs($0.t - t) < 0.015 } }
        var claimed = [Double]()
        for p in players where p.gone != true && has(p.t) { claimed.append(p.t) }
        var changed = false
        // A picture that was set aside (its touch was deleted or moved to the far court) stays aside.
        for i in players.indices where players[i].gone != true && !has(players[i].t) {
            let t: Double = players[i].t, home = players[i].rally
            var best: Double?
            for n in touches where abs(n.t - t) < 0.1 {
                // Its own rally only, as long as that rally is still in the list.
                if ids.contains(home), n.rally != home { continue }
                if claimed.contains(where: { abs($0 - n.t) < 0.015 }) { continue }
                if best == nil || abs(n.t - t) < abs(best! - t) { best = n.t }
            }
            guard let to = best else { continue }
            if players[i].key == nil { players[i].key = players[i].id }
            players[i].t = to; claimed.append(to); changed = true
        }
        return changed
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
        return players.filter { $0.action == "serve" && run.contains($0.rally) && $0.id != serve.id && $0.hidden != true && $0.gone != true }
    }

    /// The first choice was the wrong person: show the next closest one instead.
    func nextCandidate(_ id: String) {
        guard let i = players.firstIndex(where: { $0.id == id }), players[i].candidates.count > 1 else { return }
        players[i].choose((players[i].chosen + 1) % players[i].candidates.count)
        if let url = videoURL { Store.save(players, for: url) }
    }

    /// This person is never a player (a referee, a coach, the other team): every touch that picked
    /// someone dressed the same moves to its next closest person.
    func neverPick(_ id: String) {
        guard let url = videoURL, let t = players.first(where: { $0.id == id }), t.candidates.indices.contains(t.chosen) else { return }
        guard let look = t.candidates[t.chosen].look else {
            hint("This person is too close to the edge of the picture to be told apart by clothes. Use \"Wrong Person Boxed\" on this picture instead.")
            return
        }
        ignoredLooks.append(look)
        // Pictures set aside because their touch is gone keep what they had, for when it comes back.
        var live = players.filter { $0.gone != true }
        _ = PlayerScanner.apply(ignored: ignoredLooks, to: &live)
        let now = Dictionary(live.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        players = players.map { $0.gone == true ? $0 : now[$0.id] ?? $0 }
        Store.saveIgnored(ignoredLooks, for: url); Store.save(players, for: url)
    }

    func forgetIgnored() {
        guard let url = videoURL else { return }
        ignoredLooks = []; Store.saveIgnored([], for: url)
        for i in players.indices { players[i].hidden = nil }
        Store.save(players, for: url)
    }

    /// A click on a touch in the list of a rally's touches: plays from just before it. A touch that
    /// lies outside its rally (the ball landing after the end) is shown paused on its moment, since
    /// playing from there would skip on to the next rally.
    func playTouch(_ touch: Touch, in rally: Rally?) {
        if let r = rally, touch.t < r.start || touch.t >= r.end { player.pause(); seek(touch.t); return }
        let from = max(rally?.start ?? 0, touch.t - 0.6)
        // With an action picked, a touch of another kind is outside what plays: its rally plays
        // through once from here, as if it had been clicked in the list.
        if let r = rally, !spans().contains(where: { from >= $0.start - 0.05 && from < $0.end }), solo != r.id { solo = r.id; playListChanged() }
        seek(from); player.play()
    }

    /// After a trim, an added rally or a keep choice, the rallies around it read ball size from a
    /// different set of rallies, so their touches can change too. That is the whole match's worth
    /// of work: it waits a moment for the next change, then runs in the background, and its
    /// result is only used if the rally list still is what it was worked out for.
    private func refreshTouchesSoon() {
        guard let sig = signals, let url = videoURL else { return }
        touchGen += 1; let gen = touchGen
        touchTask?.cancel(); touchPending = true
        touchTask = Task {
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled, gen == touchGen, videoURL == url, busy != "Finding rallies" else { return }
            let list = rallies
            // Only rallies that are worked out here: one that was fixed by hand at this point keeps
            // its hand-made touches in the result, which must not come back if it is reset meanwhile.
            let open = Set(list.filter { !$0.touchesLocked }.map(\.id))
            let fresh = await Task.detached(priority: .utility) { () -> [Rally] in
                var r = list; Segmenter.addTouches(to: &r, from: sig); return r
            }.value
            guard !Task.isCancelled, gen == touchGen, videoURL == url, busy != "Finding rallies" else { return }
            let made = Dictionary(fresh.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            var next = rallies
            for i in next.indices where !next[i].touchesLocked && open.contains(next[i].id) {
                if let f = made[next[i].id], f.start == next[i].start, f.end == next[i].end { next[i].touches = f.touches }
            }
            touchPending = false
            guard next != rallies else { return }
            rallies = next
            playersSnap(); syncPlayers()
            Store.save(rallies, for: url)
        }
    }
    private var touchGen = 0
    /// A recompute was asked for and has not been applied yet.
    private var touchPending = false
    /// The search that is running was started by the app itself, to replace an old analysis.
    private var autoRedo = false
    private var touchTask: Task<Void, Never>?

    func showMoment(_ t: Double) {
        let r = rallies.first { t >= $0.start && t <= $0.end }
        if let r { select(r.id) }
        // A second and a half of run-up, but not from inside the rally before.
        player.pause(); seek(max(0, r.map { max($0.start, t - 1.5) } ?? t - 1.5))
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
    private static func sameFile(_ a: URL, _ b: URL) -> Bool {
        // The same file on disk, whatever the spelling of its path. A file that is not there yet is no one's.
        // Links are followed first: a link to the video is the video.
        let fm = FileManager.default, a = a.resolvingSymlinksInPath(), b = b.resolvingSymlinksInPath()
        guard fm.fileExists(atPath: a.path), fm.fileExists(atPath: b.path) else { return false }
        let ia = try? a.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        let ib = try? b.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        if let ia, let ib { return ia.isEqual(ib) }
        // No way to tell them apart on this disk: the same spelling, whatever the case, counts as the same file.
        return a.standardizedFileURL.path.lowercased() == b.standardizedFileURL.path.lowercased()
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
        guard !Self.sameFile(dest, url) else {
            errorMessage = "That is the video you are working on. Save the export under another name, so the original stays as it is."
            return
        }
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
        let touches = touches.filter { $0.gone != true }
        guard let url = videoURL, busy == nil, !touches.isEmpty, !notReady() else { return }
        let bounds = Dictionary(rallies.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let moments = touches.map { t -> Moment in
            let pad = (ActionFilter.allCases.first { $0 != .any && $0.matches(t.action) } ?? action).padding
            // The clip stays inside its rally, and in any case inside the video.
            let r = bounds[t.rally] ?? rallies.first { t.t >= $0.start && t.t <= $0.end }
            // A touch just outside its rally (the ball landing after the end) is still in its clip.
            let lo = r.map { t.t < $0.start ? t.t - 0.3 : $0.start } ?? 0, hi = r.map { t.t > $0.end ? t.t + 0.3 : $0.end } ?? max(duration, t.t + 0.3)
            return Moment(rally: r?.id ?? t.rally, t: t.t, start: max(0, max(lo, t.t - pad.before)), end: min(hi, t.t + pad.after))
        }
        let who = playerName.trimmingCharacters(in: .whitespaces)
        exportJoined(Moments.merged(moments).map { ($0.start, $0.end) }, name: url.deletingPathExtension().lastPathComponent + " " + who + " " + action.noun, reencode: reencode)
    }

    func exportMoments(reencode: Bool? = nil) {
        guard let url = videoURL, busy == nil, !notReady() else { return }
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
        guard let url = videoURL, busy == nil, !notReady() else { return }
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
        let files = named.map { dest.appendingPathComponent($0.name + ".mov") }
        guard !files.contains(where: { Self.sameFile($0, url) }) else {
            errorMessage = "One of the clips would replace the video you are working on. Choose another folder."
            return
        }
        // A folder has no "Replace?" question of its own, so ask here.
        let there = files.filter { FileManager.default.fileExists(atPath: $0.path) }.count
        if there > 0 {
            guard confirm(there == 1 ? "Replace 1 clip that is already in this folder?" : "Replace \(there) clips that are already in this folder?",
                          "The folder has files with the same names from an earlier export. They are replaced as each new clip is finished.",
                          button: "Replace") else { return }
        }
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
        // Only the ending this panel gives is taken off: "Match v1.2" keeps its ".2".
        var name = panel.nameFieldStringValue
        if name.count > 4, [".mov", ".mp4"].contains(where: { name.lowercased().hasSuffix($0) }) { name = String(name.dropLast(4)) }
        panel.allowedContentTypes = [on ? .mpeg4Movie : .quickTimeMovie]
        panel.nameFieldStringValue = name + (on ? ".mp4" : ".mov")
    }
}

extension Store {
    static func playerNameURL(_ v: URL) -> URL { dir().appendingPathComponent(key(v) + ".player-name.txt") }
    static func loadPlayerName(_ v: URL) -> String? {
        (try? String(contentsOf: playerNameURL(v), encoding: .utf8)).flatMap { $0.isEmpty ? nil : $0 }
    }
    static func hasPlayerName(_ v: URL) -> Bool { FileManager.default.fileExists(atPath: playerNameURL(v).path) }
    static func savePlayerName(_ name: String, for v: URL) { write(name.data(using: .utf8), to: playerNameURL(v)) }
}
