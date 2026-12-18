import AVKit
import SwiftUI

/// State of the review window: its own player, the rally being reviewed, and an undo list.
/// Nothing here ever starts playback on its own: paused stays paused until the user plays.
@MainActor
final class ReviewModel: ObservableObject {
    static weak var current: ReviewModel?
    static let windowTitle = "Review Touches"
    /// Seconds per frame of the video in the window. Read from the video; 30 a second until it is known.
    private(set) var frame = 1001.0 / 30000.0

    let player = AVPlayer()
    @Published var rallyID: Rally.ID?
    @Published var time = 0.0
    @Published var playing = false
    @Published var speed: Float = 1
    @Published var onlyUnchecked = false
    /// Go through the rallies with the most warnings first. The order is fixed when this is switched
    /// on, so fixing a rally does not move it away under the cursor.
    @Published var doubtfulFirst = false { didSet { order = doubtfulFirst ? doubtOrder() : nil } }
    private var order: [Rally.ID]?
    @Published var zoomed = false
    @Published var canUndo = false

    private weak var state: AppState?
    private var loaded: URL?
    private var observer: Any?
    private var monitor: Any?
    /// What a rally's touches were before a change, and what the change made of them (`now`).
    private var undoList: [(id: Rally.ID, touches: [Touch]?, edited: Bool?, checked: Bool?, now: [Touch], nowEdited: Bool?, nowChecked: Bool?)] = []
    private var remembered: Double?     // time of the touch last under the playhead, for "move to playhead"

    func attach(_ state: AppState) {
        self.state = state
        ReviewModel.current = self
        if observer == nil {
            observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
                Task { @MainActor in self?.tick(t.seconds) }
            }
        }
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
                // Only in this window, and never while text is being typed.
                guard let self, let w = e.window, w.title == ReviewModel.windowTitle, !(w.firstResponder is NSText) else { return e }
                return self.handle(e) ? nil : e
            }
        }
        if loaded != state.videoURL, let url = state.videoURL {
            loaded = url
            player.pause(); playing = false
            player.replaceCurrentItem(with: AVPlayerItem(url: url))
            undoList = []; canUndo = false; rallyID = nil
            frame = 1001.0 / 30000.0
            Task { [weak self] in
                guard let track = try? await AVURLAsset(url: url).loadTracks(withMediaType: .video).first,
                      let fps = try? await track.load(.nominalFrameRate), fps > 1, fps < 1000 else { return }
                if self?.loaded == url { self?.frame = 1 / Double(fps) }
            }
        }
        state.player.pause()
        // The request is used up here, so asking for the same rally again later is a new request.
        let asked = state.reviewRequest
        if asked != nil { state.reviewRequest = nil }
        pick(asked)
    }

    /// Shows the asked-for rally if it is still in the list, otherwise the one that was showing, the
    /// one selected in the main window, or the first: never an empty window while there are rallies.
    func pick(_ asked: Rally.ID? = nil) {
        guard let state else { return }
        let known = { (id: Rally.ID?) -> Rally.ID? in id.flatMap { id in state.rallies.contains { $0.id == id } ? id : nil } }
        let kept = { (id: Rally.ID?) -> Rally.ID? in known(id).flatMap { id in state.rallies.first { $0.id == id }?.keep == true ? id : nil } }
        // Steps to undo in rallies that are gone, and an order made for another list, are dropped.
        undoList.removeAll { known($0.id) == nil }; canUndo = !undoList.isEmpty
        if doubtfulFirst { order = doubtOrder() }
        // The review goes through kept rallies only: one that was just left out is moved on from.
        var id = kept(asked) ?? kept(rallyID) ?? kept(state.selection) ?? list.first?.id
        // Every rally is reviewed and those are hidden: show them again, not an empty window.
        if id == nil, onlyUnchecked, state.rallies.contains(where: \.keep) { onlyUnchecked = false; id = list.first?.id }
        if let id {
            if id != rallyID || asked != nil { go(to: id) }
        } else { player.pause(); playing = false; remembered = nil; rallyID = nil }
    }

    func detach() {
        player.pause()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func tick(_ t: Double) {
        guard t.isFinite else { return }
        time = t
        playing = player.rate != 0
        if playing, let r = rally, t > r.end + Self.tail { player.pause(); playing = false }
        if let i = currentIndex, let touch = rally?.touches?[i] { remembered = touch.t }
    }

    // MARK: Rallies

    var rally: Rally? { state?.rallies.first { $0.id == rallyID } }
    var touches: [Touch] { rally?.touches ?? [] }
    /// Kept rallies in match order (only the unchecked ones when that is switched on, plus the current one).
    var list: [Rally] {
        var all = (state?.rallies ?? []).filter(\.keep).sorted { $0.start < $1.start }
        if let order {
            let rank = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
            all.sort { (rank[$0.id] ?? Int.max, $0.start) < (rank[$1.id] ?? Int.max, $1.start) }
        }
        return all.filter { !onlyUnchecked || $0.touchesChecked != true || $0.id == rallyID }
    }
    private func doubtOrder() -> [Rally.ID] {
        (state?.rallies ?? []).filter(\.keep).sorted { ($0.warnings.count, -$0.start) > ($1.warnings.count, -$1.start) }.map(\.id)
    }
    /// How many kept rallies there are and how many of them are reviewed.
    var progress: (of: Int, reviewed: Int) {
        let all = (state?.rallies ?? []).filter(\.keep)
        return (all.count, all.filter { $0.touchesChecked == true }.count)
    }

    func go(to id: Rally.ID?) {
        guard let id, let r = state?.rallies.first(where: { $0.id == id }) else { return }
        player.pause()
        rallyID = id; remembered = nil
        seek(r.touches?.first.map { max(r.start, $0.t - 1.0) } ?? r.start)
    }

    func stepRally(_ d: Int) {
        let l = list
        guard !l.isEmpty else { return }
        // From a rally that is not in the list (left out meanwhile), "next" is the first one and
        // "previous" the last, not one past them.
        guard let i = l.firstIndex(where: { $0.id == rallyID }) else { go(to: (d > 0 ? l.first : l.last)?.id); return }
        go(to: l[min(max(i + d, 0), l.count - 1)].id)
    }

    // MARK: Transport

    func seek(_ t: Double) {
        let t = max(0, t)
        player.seek(to: CMTime(seconds: t, preferredTimescale: 30000), toleranceBefore: .zero, toleranceAfter: .zero)
        time = t
    }

    func togglePlay() {
        // One soundtrack at a time: the main window's video stops when this one plays.
        if player.rate != 0 { player.pause() } else { state?.player.pause(); player.playImmediately(atRate: speed) }
        playing = player.rate != 0
    }

    func setSpeed(_ s: Float) { speed = s; if player.rate != 0 { player.rate = s } }

    func stepFrames(_ n: Int) {
        player.pause(); playing = false
        if abs(n) == 1, let item = player.currentItem {
            item.step(byCount: n)
            time = item.currentTime().seconds
            DispatchQueue.main.async { [weak self] in if let t = self?.player.currentTime().seconds, t.isFinite { self?.time = t } }
        }
        else { seek(time + Double(n) * frame) }
    }

    func skip(_ seconds: Double) { player.pause(); playing = false; seek(time + seconds) }

    /// Plays the last moment again, at the chosen speed.
    func replay() { state?.player.pause(); seek(time - 1.5); player.playImmediately(atRate: speed); playing = true }

    func jumpTouch(_ d: Int) {
        let t = touches
        let target = d > 0 ? t.first { $0.t > time + 0.02 } : t.last { $0.t < time - 0.02 }
        guard let target else { return }
        player.pause(); playing = false
        seek(target.t); remembered = target.t
    }

    // MARK: Editing

    /// The touch under the playhead, if any (within three frames).
    var currentIndex: Int? {
        let t = touches
        guard let i = t.indices.min(by: { abs(t[$0].t - time) < abs(t[$1].t - time) }), abs(t[i].t - time) <= 0.1 else { return nil }
        return i
    }

    /// `edited` says the touches count as fixed by hand from now on. Left out, that is so exactly
    /// when they changed: ticking or unticking "reviewed" alone does not make them hand-made.
    /// Returns false when the change was refused.
    @discardableResult private func commit(_ new: [Touch], checked: Bool? = nil, edited: Bool? = nil) -> Bool {
        guard let r = rally, let state else { return false }
        let sorted = new.sorted { $0.t < $1.t }
        // Nothing would change (Return on a rally that is reviewed already, the name a touch has
        // already): no step to undo, nothing to save.
        if sorted == (r.touches ?? []), checked ?? r.touchesChecked == r.touchesChecked, edited ?? r.touchesEdited == r.touchesEdited { return true }
        if state.opening { state.hint("The video is still being opened. Try again in a moment."); return false }
        let hand = edited ?? (sorted != (r.touches ?? []))
        let nowEdited: Bool? = hand || r.touchesEdited == true ? true : r.touchesEdited, nowChecked = checked ?? r.touchesChecked
        guard state.setTouches(r.id, sorted, edited: nowEdited, checked: nowChecked) else { return false }
        undoList.append((r.id, r.touches, r.touchesEdited, r.touchesChecked, sorted, nowEdited, nowChecked)); canUndo = true
        return true
    }


    /// A touch belongs to its rally: inside it, or in the short stretch before and after it that
    /// this window shows and plays (the ball often lands just after the rally's end). Returns the
    /// time kept inside that.
    private func inside(_ t: Double) -> Double { rally.map { min(max(t, $0.start - Self.lead), $0.end + Self.tail) } ?? t }
    static let lead = Rally.lead, tail = Rally.tail

    func undo() {
        guard let u = undoList.popLast(), let state else { return }
        // Undo puts back the whole list of touches as it was. If the rally was changed somewhere
        // else since (the main window), that would throw those changes away without a word.
        guard let r = state.rallies.first(where: { $0.id == u.id }), (r.touches ?? []) == u.now, r.touchesEdited == u.nowEdited, r.touchesChecked == u.nowChecked else {
            undoList.removeAll { $0.id == u.id }; canUndo = !undoList.isEmpty
            state.hint("The touches of that rally were changed outside this window since, so the steps before that can no longer be undone.")
            return
        }
        guard state.setTouches(u.id, u.touches, edited: u.edited, checked: u.checked) else { undoList.append(u); return }
        canUndo = !undoList.isEmpty
        // Back to the rally the step was made in, unless it was left out since.
        if u.id != rallyID, r.keep { go(to: u.id) }
    }

    /// Names the touch under the playhead, or adds a new touch there when there is none.
    func apply(_ action: String) {
        var t = touches
        if let i = currentIndex { t[i].action = action }
        else {
            if let r = rally, time < r.start - Self.lead || time > r.end + Self.tail {
                state?.hint("The video is too far outside this rally here. To add a touch at this moment, make the rally longer in the main window first (Trim).")
                return
            }
            // A serve, an attack and a free ball cross the net; anything else is usually played again by the same side.
            let before = t.last { $0.t < time }
            let near = before.flatMap { b in b.near.map { ["serve", "attack", "free"].contains(b.action) ? !$0 : $0 } } ?? true
            t.append(Touch(t: time, action: action, near: action == "block" ? before?.near.map { !$0 } ?? near : near))
            remembered = time
        }
        commit(t)
    }

    /// Pauses on touch `i`, which makes it the current touch.
    func select(_ i: Int) {
        guard touches.indices.contains(i) else { return }
        player.pause(); playing = false
        seek(touches[i].t); remembered = touches[i].t
    }

    /// Pauses on the touch a warning is about.
    func show(_ w: TouchWarning) { player.pause(); playing = false; seek(w.t); remembered = w.t }

    /// `was`: the touch the menu or row showed. The list may have changed under it since.
    private func place(_ i: Int, _ was: Touch?) -> Int? {
        let t = touches
        guard let was else { return t.indices.contains(i) ? i : nil }
        return t.indices.contains(i) && t[i] == was ? i : t.firstIndex(of: was)
    }

    func setAction(_ i: Int, _ action: String, was: Touch? = nil) {
        var t = touches
        guard let i = place(i, was), t[i].action != action else { return }
        select(i); t[i].action = action; commit(t)
    }

    func setCourt(_ i: Int, near: Bool, was: Touch? = nil) {
        var t = touches
        guard let i = place(i, was), t[i].near != near else { return }
        select(i); t[i].near = near; commit(t)
    }

    func delete(_ i: Int, was: Touch? = nil) {
        var t = touches
        guard let i = place(i, was) else { return }
        t.remove(at: i); commit(t)
    }

    func flipCourt() {
        guard let i = currentIndex else { return }
        var t = touches; t[i].near = !(t[i].near ?? false); commit(t)
    }

    func deleteCurrent() {
        guard let i = currentIndex else { return }
        var t = touches; t.remove(at: i); commit(t)
    }

    /// Moves the touch under the playhead by whole frames; the picture follows it.
    func nudge(_ frames: Int) {
        guard let i = currentIndex else { return }
        var t = touches; t[i].t = inside(t[i].t + Double(frames) * frame)
        let to = t[i].t
        guard commit(t) else { return }
        player.pause(); seek(to); remembered = to
    }

    /// Moves the touch that was last under the playhead to where the playhead is now.
    func moveRemembered() {
        var t = touches
        guard let from = remembered, let i = t.indices.min(by: { abs(t[$0].t - from) < abs(t[$1].t - from) }), abs(t[i].t - from) < 0.1 else { return }      // a touch worked out again can sit a frame or two away
        let to = inside(time)
        t[i].t = to; remembered = to; commit(t)
    }

    func moveTouch(_ i: Int, to time: Double) {
        var t = touches
        guard t.indices.contains(i) else { return }
        let to = inside(time)
        t[i].t = to; remembered = to; commit(t)
    }

    /// Removes every touch of this rally, to label it by hand from nothing. The app will not refill it.
    func clear() { commit([], checked: false, edited: true) }

    func setChecked(_ on: Bool) { commit(touches, checked: on) }

    func checkAndNext() {
        guard commit(touches, checked: true) else { return }
        let l = list
        if let i = l.firstIndex(where: { $0.id == rallyID }), let next = l[(i + 1)...].first(where: { $0.touchesChecked != true }) ?? l[(i + 1)...].first {
            go(to: next.id)
        }
    }

    // MARK: Keys

    static let keys: [(key: String, action: String)] = [("s", "serve"), ("p", "pass"), ("e", "set"), ("a", "attack"), ("b", "block"),
                                                        ("d", "dig"), ("f", "free"), ("o", "floor")]

    /// Handles a key press in the review window. Returns false for keys it does not use.
    func handle(_ e: NSEvent) -> Bool {
        let mods = e.modifierFlags.intersection([.command, .option, .shift, .control])
        let ch = e.charactersIgnoringModifiers?.lowercased() ?? ""
        if mods == .command { if ch == "z" { undo(); return true }; return false }
        if mods.contains(.command) || mods.contains(.control) { return false }
        switch e.keyCode {
        case 49: togglePlay(); return true                                   // space
        case 123: mods == .option ? nudge(-1) : stepFrames(mods == .shift ? -10 : -1); return true
        case 124: mods == .option ? nudge(1) : stepFrames(mods == .shift ? 10 : 1); return true
        case 126: jumpTouch(-1); return true                                 // up
        case 125: jumpTouch(1); return true                                  // down
        case 36, 76: checkAndNext(); return true                             // return
        case 51, 117: deleteCurrent(); return true                           // delete
        case 48: flipCourt(); return true                                    // tab
        default: break
        }
        switch ch {
        case "j": skip(-1); case "l": skip(1); case "k": player.pause(); playing = false
        case ",": stepFrames(-1); case ".": stepFrames(1)
        case "1": setSpeed(1); case "2": setSpeed(0.5); case "3": setSpeed(0.25)
        case "r": replay()
        case "m": moveRemembered()
        case "z": zoomed.toggle()
        case "[": stepRally(-1); case "]": stepRally(1)
        default:
            // Other plain letters do nothing here, and must not reach the main window's single-key commands.
            guard let k = ReviewModel.keys.first(where: { $0.key == ch }) else { return mods.isEmpty && ch.count == 1 && ch.first!.isLetter }
            apply(k.action)
        }
        return true
    }
}

/// A dedicated window for going through rallies and fixing their touches, by mouse or by keyboard.
struct ReviewView: View {
    @EnvironmentObject var state: AppState
    @StateObject private var m = ReviewModel()
    @AppStorage("reviewKeysOpen") private var keysOpen = false
    @State private var warningsHeight = 0.0

    static let sideWidth = 296.0

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if m.rally == nil {
                Text("Open a video and find its rallies first.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        BareVideo(player: m.player).frame(minWidth: 560, minHeight: 280)
                        transport
                        ReviewTimeline(m: m).frame(height: 76).padding(.horizontal, 12)
                        timelineKey.padding(.horizontal, 12).padding(.top, 4).padding(.bottom, 8)
                    }
                    Divider()
                    side.frame(width: ReviewView.sideWidth)
                }
            }
        }
        .onAppear { m.attach(state) }
        .onDisappear { m.detach() }
        .onChange(of: state.reviewRequest) { _, id in if id != nil { m.attach(state) } }
        .onChange(of: state.videoURL) { _, _ in m.attach(state) }
        // The rallies can arrive, or be found again, while this window is open.
        .onChange(of: state.rallies.map(\.id)) { _, _ in m.pick() }
        .onChange(of: state.rallies.filter(\.keep).count) { _, _ in m.pick() }
    }

    /// The number the main window's list shows for this rally, whatever order the review goes in.
    private func number(_ r: Rally) -> Int { state.number(r) }

    private var header: some View {
        let p = m.progress, reviewed = m.rally?.touchesChecked == true
        return HStack(spacing: 8) {
            Button { m.stepRally(-1) } label: { Image(systemName: "chevron.left") }.help("Previous rally  [").accessibilityLabel("Previous rally")
            Menu {
                ForEach(m.list) { r in
                    Button("Rally \(number(r))  -  \(clock(r.start))  -  " + (r.touchesChecked == true ? "reviewed" : r.warnings.isEmpty ? "not reviewed" : "\(r.warnings.count) to check")) { m.go(to: r.id) }
                }
            } label: { Text(m.rally.map { "Rally \(number($0))" } ?? "Rally").font(.headline).monospacedDigit() }
                .fixedSize().help("Jump to another rally. The number is the one in the main window's list.")
            Button { m.stepRally(1) } label: { Image(systemName: "chevron.right") }.help("Next rally  ]").accessibilityLabel("Next rally")
            Text("\(p.reviewed) of \(p.of) reviewed").foregroundStyle(.secondary).monospacedDigit().fixedSize().padding(.leading, 4)
            Toggle("Hide reviewed", isOn: $m.onlyUnchecked).toggleStyle(.checkbox).fixedSize()
                .help("Step only through the rallies that are not reviewed yet")
            Toggle("Most doubtful first", isOn: $m.doubtfulFirst).toggleStyle(.checkbox).fixedSize()
                .help("Go through the rallies with the most things to check first instead of in match order. Rally numbers stay the same.")
            Spacer(minLength: 4)
            if reviewed {
                Label("Reviewed", systemImage: "checkmark.circle.fill").foregroundStyle(.green).fixedSize()
                Button("Mark Not Reviewed") { m.setChecked(false) }.fixedSize()
            }
            Button { m.checkAndNext() } label: { HStack(spacing: 6) { Text("Reviewed, Next Rally"); KeyHint("Return") } }
                .keyboardShortcut(.defaultAction).fixedSize()
                .help("Say that every touch of this rally is right, and go to the next rally that is not reviewed  (Return)")
        }
        .disabled(m.rally == nil)
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    /// A control with its key written under it.
    private func keyed<V: View>(_ key: String, @ViewBuilder _ control: () -> V) -> some View {
        VStack(spacing: 2) { control(); Text(key).font(.system(size: 9, weight: .medium, design: .monospaced)).foregroundStyle(.secondary).fixedSize() }
    }

    private var transport: some View {
        HStack(alignment: .top, spacing: 6) {
            keyed("J") { Button("-1 s") { m.skip(-1) }.help("Back 1 second  (J)") }
            keyed("Left") { Button("-1 frame") { m.stepFrames(-1) }.help("Back one frame  (Left arrow; Shift for ten)") }
            keyed("Space") { Button { m.togglePlay() } label: { Label(m.playing ? "Pause" : "Play", systemImage: m.playing ? "pause.fill" : "play.fill").labelStyle(.titleAndIcon).frame(width: 58) }.help("Play or pause  (Space)") }
            keyed("Right") { Button("+1 frame") { m.stepFrames(1) }.help("Forward one frame  (Right arrow; Shift for ten)") }
            keyed("L") { Button("+1 s") { m.skip(1) }.help("Forward 1 second  (L)") }
            keyed("R") { Button("Replay") { m.replay() }.help("Play the last 1.5 seconds again  (R)") }
            keyed("1    2    3") {
                Picker("", selection: Binding(get: { m.speed }, set: { m.setSpeed($0) })) {
                    Text("1x").tag(Float(1)); Text("1/2x").tag(Float(0.5)); Text("1/4x").tag(Float(0.25))
                }.pickerStyle(.segmented).labelsHidden().fixedSize().help("Playback speed  (1, 2, 3)")
            }
            Spacer(minLength: 4)
            if let r = m.rally {
                let d = m.time - r.start
                Text(String(format: d < 0 ? "%.2f s before rally start" : "%.2f s into rally", abs(d))).monospacedDigit().foregroundStyle(.secondary)
                    .lineLimit(1).fixedSize().padding(.top, 3).help("Time since the start of this rally. The touch list uses the same clock.")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 6)
    }

    /// Says what the timeline's colors and marks mean. Plain text with swatches, so it does not look like buttons.
    private var timelineKey: some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 1.5).fill(SideColor.near).frame(width: 9, height: 9)
            Text("blue = near court (closer to the camera)").padding(.trailing, 8)
            RoundedRectangle(cornerRadius: 1.5).fill(SideColor.far).frame(width: 9, height: 9)
            Text("orange = far court").padding(.trailing, 8)
            Text("Drag a marker to move that touch.")
            Spacer(minLength: 8)
            Toggle(isOn: $m.zoomed) { HStack(spacing: 5) { Text("Zoom Timeline"); KeyHint("Z") } }.toggleStyle(.button).controlSize(.small).foregroundStyle(.primary)
                .help("Show 6 seconds around the playhead instead of the whole rally  (Z)")
        }
        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
    }

    // MARK: Touch list

    private var side: some View {
        let start = m.rally?.start ?? 0
        let warned = Set((m.rally?.touchesChecked == true ? [] : m.rally?.warnings ?? []).map(\.t))
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("\(m.touches.count) \(m.touches.count == 1 ? "Touch" : "Touches") in Rally \(m.rally.map { "\(number($0))" } ?? "")").font(.headline)
                Spacer()
                Text(m.rally?.touchesChecked == true ? "reviewed" : m.rally?.touchesEdited == true ? "edited" : "found by the app").font(.caption).foregroundStyle(.secondary)
            }.padding(.horizontal, 10).padding(.vertical, 8)
            Divider()
            if let r = m.rally, !r.warnings.isEmpty, r.touchesChecked != true { warnings(r); Divider() }
            HStack(spacing: 0) {
                Text("Time").frame(width: 58, alignment: .leading)
                Text("Type")
                Spacer()
                Text("Court").frame(width: 84)
                Text("Delete").frame(width: 40, alignment: .trailing)
            }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.top, 5).padding(.bottom, 2)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 1) {
                        if m.touches.isEmpty {
                            Text("No touches. Pause where the ball is touched, then use Add Touch at Playhead below.").font(.callout).foregroundStyle(.secondary).padding(10)
                        }
                        ForEach(Array(m.touches.enumerated()), id: \.offset) { i, touch in
                            TouchRow(m: m, index: i, touch: touch, start: start, on: i == m.currentIndex, warned: warned.contains(touch.t)).equatable().id(i)
                        }
                    }
                }
                .onChange(of: m.currentIndex) { _, i in if let i { proxy.scrollTo(i) } }
            }
            .frame(minHeight: 90)
            Divider()
            edits
            Divider()
            keys
        }
    }

    /// What to look at, and what to do about it. A click pauses on that touch.
    private func warnings(_ r: Rally) -> some View {
        let list = VStack(alignment: .leading, spacing: 5) {
            ForEach(r.warnings) { w in
                let i = r.touches?.firstIndex { abs($0.t - w.t) < 0.005 }
                Button { m.show(w) } label: {
                    HStack(alignment: .top, spacing: 6) {
                        WarningMark().padding(.top, 1)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(i.map { String(format: "%.2f ", r.touches![$0].t - r.start) + AppState.touchLabel(r.touches![$0].action) } ?? "This rally").fontWeight(.semibold)
                            Text(Self.advice(w)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 4)
                        Text("Go").font(.caption).foregroundStyle(Color.accentColor).padding(.top, 2)
                    }
                    .font(.callout).multilineTextAlignment(.leading).contentShape(Rectangle())
                }.buttonStyle(.plain).help("Pause on this touch and highlight it in the list and on the timeline")
            }
        }
        return VStack(alignment: .leading, spacing: 4) {
            Text("Check \(r.warnings.count == 1 ? "this" : "these \(r.warnings.count)") - click one to go to that touch" + (r.warnings.count > 2 ? " (scroll for all)" : "")).font(.caption).foregroundStyle(.secondary)
            ScrollView {
                list.background(GeometryReader { g in Color.clear.preference(key: HeightKey.self, value: g.size.height) })
            }
            .frame(height: min(max(warningsHeight, 20), 132))
            .onPreferenceChange(HeightKey.self) { warningsHeight = $0 }
        }.padding(.horizontal, 10).padding(.vertical, 7)
    }

    /// The warning in full: what looks odd and what to do about it.
    static func advice(_ w: TouchWarning) -> String {
        switch w.code {
        case "empty": return "No touches were found. Pause on each touch and add it, or leave the rally out in the main window."
        case "serveOnly": return "Only a serve was found. Add the touches after it, if there were any."
        case "noFloor": return w.text + ". Add \"landed\" where the ball hits the floor."
        case "serveSide": return "Serve and reception are on the same court. Switch the court of one of them."
        case "serveLong": return "This serve is in the air for over 2.5 s. A touch may be missing after it."
        case "fourth": return "The same court plays again after its attack. Wrong court, or add the block in between."
        case "overpass": return "The ball crosses the net right after this. Should it be an attack or a free ball?"
        case "oddBlock": return "A block that does not follow an attack. Check its type and the touch before it."
        case "gap": return w.text + " after this. A touch may be missing."
        case "fast": return "The ball crossed the net in under 0.25 s. Is this a block, or on the other court?"
        default: return w.text
        }
    }

    private var edits: some View {
        let onTouch = m.currentIndex != nil
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Menu("Add Touch at Playhead") {
                    ForEach(ReviewModel.keys, id: \.key) { k in Button("\(AppState.touchLabel(k.action))   (\(k.key.uppercased()))") { m.apply(k.action) } }
                }.fixedSize().disabled(onTouch)
                Spacer(minLength: 0)
            }
            Text(onTouch ? "The playhead is on the highlighted touch. Change it in its row, or move the playhead to add another."
                 : "Or press a key: S serve, P pass, E set, A attack, B block, D dig, F free ball, O landed.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("Highlighted touch: S, P, E, A, B, D, F or O changes its type (the letters are in its Type menu), Tab switches court, Delete removes it.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Button { m.undo() } label: { HStack(spacing: 5) { Text("Undo"); KeyHint("Cmd-Z") } }.disabled(!m.canUndo).help("Undo the last change")
                Button("Clear This Rally's Touches") { m.clear() }.disabled(m.touches.isEmpty)
                    .help("Remove every touch of this rally, to add them by hand from nothing. Undo brings them back.")
            }.controlSize(.small).fixedSize()
        }.padding(.horizontal, 10).padding(.vertical, 8)
    }

    private var keys: some View {
        let rows: [(String, String)] = [
            ("Space", "play / pause"), ("Left Right", "one frame (Shift: ten)"), ("J  L", "one second"), ("K", "pause"),
            ("Up Down", "previous / next touch"), ("1 2 3", "speed 1x, 1/2x, 1/4x"), ("R", "replay last 1.5 s"), ("Z", "zoom timeline"),
            ("S P E A", "serve, pass, set, attack"), ("B D F O", "block, dig, free ball, landed"),
            ("Tab", "other court"), ("Delete", "remove touch"), ("Opt-Left Right", "nudge touch a frame"),
            ("M", "move last touch to playhead"), ("Return", "reviewed, next rally"), ("[  ]", "previous / next rally"), ("Cmd-Z", "undo"),
        ]
        return DisclosureGroup(isExpanded: $keysOpen) {
            ScrollView {
                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 2) {
                    ForEach(rows, id: \.0) { r in
                        GridRow { Text(r.0).font(.caption.monospaced()); Text(r.1).font(.caption).foregroundStyle(.secondary) }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
            }.frame(height: 150)
        } label: { Text("All Keyboard Shortcuts").font(.callout) }
        .padding(.horizontal, 10).padding(.vertical, 7)
    }
}

/// A key name drawn as a small key cap, next to the control it belongs to.
struct KeyHint: View {
    let key: String
    init(_ key: String) { self.key = key }
    var body: some View {
        Text(key).font(.system(size: 9, weight: .medium, design: .monospaced))
            .padding(.horizontal, 4).padding(.vertical, 1)
            .overlay(RoundedRectangle(cornerRadius: 3).stroke(.secondary.opacity(0.6), lineWidth: 0.75))
            .opacity(0.8).fixedSize()
    }
}

/// The usual yellow warning sign. Not orange: orange is the far court.
struct WarningMark: View {
    var body: some View {
        Image(systemName: "exclamationmark.triangle.fill").symbolRenderingMode(.palette).foregroundStyle(.black, .yellow)
            .accessibilityLabel("Worth checking")
    }
}

private struct HeightKey: PreferenceKey {
    static let defaultValue = 0.0
    static func reduce(value: inout Double, nextValue: () -> Double) { value = max(value, nextValue()) }
}

/// One touch in the list, with its own controls: type, court, delete. Redrawn only when it changes,
/// not thirty times a second with the playhead.
struct TouchRow: View, Equatable {
    let m: ReviewModel
    let index: Int
    let touch: Touch
    let start: Double
    let on: Bool
    let warned: Bool

    nonisolated static func == (a: TouchRow, b: TouchRow) -> Bool {
        a.index == b.index && a.touch == b.touch && a.start == b.start && a.on == b.on && a.warned == b.warned
    }

    var body: some View {
        let color = touch.near.map { $0 ? SideColor.near : SideColor.far } ?? Color.gray
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 1.5).fill(color).frame(width: 4, height: 16)
            Text(String(format: "%5.2f", touch.t - start)).monospacedDigit().foregroundStyle(on ? .primary : .secondary).frame(width: 40, alignment: .trailing)
            Menu {
                ForEach(ReviewModel.keys, id: \.key) { k in
                    Button("\(AppState.touchLabel(k.action))   (\(k.key.uppercased()))" + (k.action == touch.action ? "   - now" : "")) { m.setAction(index, k.action, was: touch) }
                }
            } label: { Text(AppState.touchLabel(touch.action)).fontWeight(on ? .bold : .regular) }
                .menuStyle(.borderlessButton).fixedSize().help("Change the type of this touch")
            if warned { WarningMark().font(.caption).help("Listed under \"Check\" above") }
            Spacer(minLength: 2)
            Picker("", selection: Binding(get: { touch.near }, set: { if let n = $0 { m.setCourt(index, near: n, was: touch) } })) {
                Text("near").tag(Bool?.some(true)); Text("far").tag(Bool?.some(false))
            }.pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize().help("Which court played this touch  (Tab switches)")
            Button { m.delete(index, was: touch) } label: { Image(systemName: "trash") }.buttonStyle(.borderless)
                .help("Remove this touch  (Delete)").accessibilityLabel("Delete touch")
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(on ? Color.accentColor.opacity(0.22) : .clear)
        .overlay(alignment: .leading) { if on { Rectangle().fill(Color.accentColor).frame(width: 3) } }
        .contentShape(Rectangle())
        .onTapGesture { m.select(index) }
    }
}

/// The picture only: no built-in controls, so the keyboard belongs to the review window.
struct BareVideo: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.player = player
        v.controlsStyle = .none
        v.allowsPictureInPicturePlayback = false
        return v
    }
    func updateNSView(_ v: AVPlayerView, context: Context) {}
}

/// The rally as a strip: one marker per touch, colored by court, named above it. Names that would
/// run into each other go on a second line. Click or drag on the strip to move the playhead; drag
/// a marker to move that touch.
struct ReviewTimeline: View {
    @ObservedObject var m: ReviewModel
    @State private var dragging: Int?        // index of the touch being dragged
    @State private var dragTime = 0.0
    @State private var active = false
    @GestureState private var pressed = false
    /// The stretch of time the strip showed when a drag began. Zoomed in, the strip follows the
    /// playhead, and a drag moves the playhead: without holding the strip still, each move of the
    /// mouse would be measured against a strip that had already slid along.
    @State private var held: (lo: Double, hi: Double)?

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let span = range
            let px = { (t: Double) in CGFloat((t - span.lo) / (span.hi - span.lo)) * w }
            let at = { (x: CGFloat) in span.lo + Double(max(0, min(x, w)) / w) * (span.hi - span.lo) }
            Canvas { ctx, _ in
                ctx.fill(Path(roundedRect: CGRect(x: 0, y: 0, width: w, height: h), cornerRadius: 5), with: .color(.primary.opacity(0.07)))
                if let r = m.rally {
                    let a = max(0, px(r.start)), b = min(w, px(r.end))
                    if b > a { ctx.fill(Path(CGRect(x: a, y: h - 6, width: b - a, height: 6)), with: .color(.accentColor.opacity(0.35))) }
                }
                // A tick every second.
                var s = span.lo.rounded(.up)
                while s < span.hi { ctx.fill(Path(CGRect(x: px(s), y: h - 6, width: 1, height: 6)), with: .color(.primary.opacity(0.3))); s += 1 }
                // The playhead goes under the names, so it never cuts through the highlighted one.
                ctx.fill(Path(CGRect(x: px(m.time) - 0.75, y: 0, width: 1.5, height: h)), with: .color(.red))
                let rows: [CGFloat] = [9, 24]
                var right: [CGFloat] = [-.infinity, -.infinity]     // where the last name on each line ends
                for (i, touch) in m.touches.enumerated() {
                    let t = dragging == i ? dragTime : touch.t
                    guard t >= span.lo, t <= span.hi else { continue }
                    let color = touch.near.map { $0 ? SideColor.near : SideColor.far } ?? Color.gray
                    let x = px(t), on = i == m.currentIndex || dragging == i
                    let name = touch.action == "free" ? "free" : AppState.touchLabel(touch.action)
                    let label = ctx.resolve(Text(name).font(.system(size: 11, weight: on ? .bold : .regular)).foregroundColor(on ? .white : color))
                    let size = label.measure(in: CGSize(width: 200, height: 40))
                    let cx = min(max(x, size.width / 2 + 4), w - size.width / 2 - 4)
                    let lo = cx - size.width / 2 - 5
                    let line = lo >= right[0] ? 0 : lo >= right[1] ? 1 : right[0] <= right[1] ? 0 : 1
                    right[line] = cx + size.width / 2 + 5
                    let y = rows[line]
                    ctx.fill(Path(CGRect(x: x - (on ? 1.5 : 1), y: y + 7, width: on ? 3 : 2, height: h - 6 - y - 7)), with: .color(color.opacity(on ? 1 : 0.75)))
                    if on { ctx.fill(Path(roundedRect: CGRect(x: cx - size.width / 2 - 4, y: y - 8, width: size.width + 8, height: 16), cornerRadius: 4), with: .color(color)) }
                    ctx.draw(label, at: CGPoint(x: cx, y: y))
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                if !active {
                    active = true
                    held = span
                    m.player.pause()
                    let near = m.touches.indices.min { abs(px(m.touches[$0].t) - g.startLocation.x) < abs(px(m.touches[$1].t) - g.startLocation.x) }
                    if let i = near, abs(px(m.touches[i].t) - g.startLocation.x) < 7 { dragging = i; dragTime = m.touches[i].t }
                }
                if dragging != nil, abs(g.translation.width) > 2 { dragTime = at(g.location.x); m.seek(dragTime) }
                else if dragging == nil { m.seek(at(g.location.x)) }
                else if let i = dragging, m.touches.indices.contains(i) { m.seek(m.touches[i].t) }
            }.updating($pressed) { _, on, _ in on = true }.onEnded { g in
                if let i = dragging, abs(g.translation.width) > 2 { m.moveTouch(i, to: dragTime) }
                dragging = nil; active = false; held = nil
            })
            // A drag that was broken off (the app was left with the button down) never ends: let go here.
            .onChange(of: pressed) { _, on in if !on { dragging = nil; active = false; held = nil } }
            // The touches changed under a drag (undo, another rally): the index no longer means that touch.
            .onChange(of: m.touches) { _, _ in dragging = nil }
            .onChange(of: m.rallyID) { _, _ in dragging = nil; held = nil }
            // A drag that never got its end (the window went away under it) must not carry over.
            .onDisappear { dragging = nil; active = false; held = nil }
        }
    }

    private var range: (lo: Double, hi: Double) {
        if let held { return held }
        guard let r = m.rally else { return (0, 1) }
        if m.zoomed { return (m.time - 3, m.time + 3) }
        return (r.start - ReviewModel.lead, r.end + ReviewModel.tail)
    }
}

/// Menu entry and button that open the review window on the selected rally.
struct ReviewButton: View {
    @EnvironmentObject var state: AppState
    @Environment(\.openWindow) private var openWindow
    var title = "Review Touches..."
    var body: some View {
        // The review goes through kept rallies only: a left-out one that is selected is not offered.
        Button(title) { state.player.pause(); state.reviewRequest = (state.selected?.keep == true ? state.selection : nil) ?? state.kept.first?.id; openWindow(id: "review") }
            .disabled(state.kept.isEmpty)
    }
}
