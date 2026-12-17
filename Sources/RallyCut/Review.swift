import AVKit
import SwiftUI

/// State of the review window: its own player, the rally being checked, and an undo list.
/// Nothing here ever starts playback on its own: paused stays paused until the user plays.
@MainActor
final class ReviewModel: ObservableObject {
    static weak var current: ReviewModel?
    static let windowTitle = "Review Touches"
    static let frame = 1001.0 / 30000.0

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
    private var undoList: [(id: Rally.ID, touches: [Touch]?, edited: Bool?, checked: Bool?)] = []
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
                guard let self, e.window?.title == ReviewModel.windowTitle else { return e }
                return self.handle(e) ? nil : e
            }
        }
        if loaded != state.videoURL, let url = state.videoURL {
            loaded = url
            player.replaceCurrentItem(with: AVPlayerItem(url: url))
            undoList = []; canUndo = false; rallyID = nil
        }
        state.player.pause()
        go(to: state.reviewRequest ?? rallyID ?? state.selection ?? list.first?.id)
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
        if playing, let r = rally, t > r.end + 1.0 { player.pause(); playing = false }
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
    var position: (index: Int, of: Int, checked: Int) {
        let all = (state?.rallies ?? []).filter(\.keep).sorted { $0.start < $1.start }
        return ((all.firstIndex { $0.id == rallyID } ?? 0) + 1, all.count, all.filter { $0.touchesChecked == true }.count)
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
        let i = l.firstIndex { $0.id == rallyID } ?? 0
        go(to: l[min(max(i + d, 0), l.count - 1)].id)
    }

    // MARK: Transport

    func seek(_ t: Double) {
        let t = max(0, t)
        player.seek(to: CMTime(seconds: t, preferredTimescale: 30000), toleranceBefore: .zero, toleranceAfter: .zero)
        time = t
    }

    func togglePlay() {
        if player.rate != 0 { player.pause() } else { player.playImmediately(atRate: speed) }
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
        else { seek(time + Double(n) * ReviewModel.frame) }
    }

    func skip(_ seconds: Double) { player.pause(); playing = false; seek(time + seconds) }

    /// Plays the last moment again, at the chosen speed.
    func replay() { seek(time - 1.5); player.playImmediately(atRate: speed); playing = true }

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

    private func commit(_ new: [Touch], checked: Bool? = nil) {
        guard let r = rally, let state else { return }
        undoList.append((r.id, r.touches, r.touchesEdited, r.touchesChecked)); canUndo = true
        state.setTouches(r.id, new.sorted { $0.t < $1.t }, edited: true, checked: checked ?? r.touchesChecked)
    }

    func undo() {
        guard let u = undoList.popLast(), let state else { return }
        canUndo = !undoList.isEmpty
        state.setTouches(u.id, u.touches, edited: u.edited, checked: u.checked)
        if u.id != rallyID { go(to: u.id) }
    }

    /// Names the touch under the playhead, or adds a new touch there when there is none.
    func apply(_ action: String) {
        var t = touches
        if let i = currentIndex { t[i].action = action }
        else {
            // A serve, an attack and a free ball cross the net; anything else is usually played again by the same side.
            let before = t.last { $0.t < time }
            let near = before.flatMap { b in b.near.map { ["serve", "attack", "free"].contains(b.action) ? !$0 : $0 } } ?? true
            t.append(Touch(t: time, action: action, near: action == "block" ? before?.near.map { !$0 } ?? near : near))
            remembered = time
        }
        commit(t)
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
        var t = touches; t[i].t += Double(frames) * ReviewModel.frame
        let to = t[i].t
        commit(t); player.pause(); seek(to); remembered = to
    }

    /// Moves the touch that was last under the playhead to where the playhead is now.
    func moveRemembered() {
        var t = touches
        guard let from = remembered, let i = t.indices.min(by: { abs(t[$0].t - from) < abs(t[$1].t - from) }), abs(t[i].t - from) < 0.01 else { return }
        t[i].t = time; remembered = time; commit(t)
    }

    func moveTouch(_ i: Int, to time: Double) {
        var t = touches
        guard t.indices.contains(i) else { return }
        t[i].t = time; remembered = time; commit(t)
    }

    /// Removes every touch of this rally, to label it by hand from nothing. The app will not refill it.
    func clear() { commit([], checked: false) }

    func setChecked(_ on: Bool) { commit(touches, checked: on) }

    func checkAndNext() {
        commit(touches, checked: true)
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
            guard let k = ReviewModel.keys.first(where: { $0.key == ch }) else { return false }
            apply(k.action)
        }
        return true
    }
}

/// A dedicated window for going through rallies and fixing their touches with the keyboard.
struct ReviewView: View {
    @EnvironmentObject var state: AppState
    @StateObject private var m = ReviewModel()

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if m.rally == nil {
                Text("Open a video and find its rallies first.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        BareVideo(player: m.player).frame(minWidth: 560, minHeight: 320)
                        transport
                        ReviewTimeline(m: m).frame(height: 64).padding(.horizontal, 12).padding(.bottom, 10)
                    }
                    Divider()
                    side.frame(width: 250)
                }
            }
        }
        .onAppear { m.attach(state) }
        .onDisappear { m.detach() }
        .onChange(of: state.reviewRequest) { _, id in if let id { state.player.pause(); m.go(to: id) } }
        .onChange(of: state.videoURL) { _, _ in m.attach(state) }
    }

    private var header: some View {
        let p = m.position
        return HStack(spacing: 10) {
            Button { m.stepRally(-1) } label: { Image(systemName: "chevron.left") }.help("Previous rally  [")
            Text("Rally \(p.index) of \(p.of)").font(.headline).monospacedDigit()
            Button { m.stepRally(1) } label: { Image(systemName: "chevron.right") }.help("Next rally  ]")
            Text("\(p.checked) checked").foregroundStyle(.secondary).monospacedDigit()
            Toggle("Only unchecked", isOn: $m.onlyUnchecked).toggleStyle(.checkbox)
            Toggle("Most doubtful first", isOn: $m.doubtfulFirst).toggleStyle(.checkbox)
                .help("Go through the rallies with the most warnings first instead of in match order")
            Spacer()
            Button("Undo") { m.undo() }.disabled(!m.canUndo).help("Undo the last change  (Cmd-Z)")
            Button("Clear Touches") { m.clear() }.help("Remove every touch of this rally and label it by hand from nothing. Undo brings them back.")
            Toggle("Checked", isOn: Binding(get: { m.rally?.touchesChecked == true }, set: { m.setChecked($0) })).toggleStyle(.checkbox)
            Button("Checked, Next") { m.checkAndNext() }.keyboardShortcut(.defaultAction).help("Mark this rally as checked and go to the next one  (Return)")
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private var transport: some View {
        HStack(spacing: 8) {
            Button { m.skip(-1) } label: { Image(systemName: "gobackward") }.help("Back 1 second  (J)")
            Button { m.stepFrames(-1) } label: { Image(systemName: "backward.frame") }.help("Back one frame  (Left)")
            Button { m.togglePlay() } label: { Image(systemName: m.playing ? "pause.fill" : "play.fill").frame(width: 18) }.help("Play or pause  (Space)")
            Button { m.stepFrames(1) } label: { Image(systemName: "forward.frame") }.help("Forward one frame  (Right)")
            Button { m.skip(1) } label: { Image(systemName: "goforward") }.help("Forward 1 second  (L)")
            Button { m.replay() } label: { Image(systemName: "arrow.counterclockwise") }.help("Play the last 1.5 seconds again  (R)")
            Picker("", selection: Binding(get: { m.speed }, set: { m.setSpeed($0) })) {
                Text("1x").tag(Float(1)); Text("1/2").tag(Float(0.5)); Text("1/4").tag(Float(0.25))
            }.pickerStyle(.segmented).labelsHidden().fixedSize().help("Playback speed  (1, 2, 3)")
            Spacer()
            if let r = m.rally { Text(String(format: "%.2f s", m.time - r.start)).monospacedDigit().foregroundStyle(.secondary) }
            Toggle("Zoom", isOn: $m.zoomed).toggleStyle(.button).help("Show 6 seconds around the playhead instead of the whole rally  (Z)")
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private var side: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Touches").font(.headline)
                Spacer()
                Text("near").font(.caption).foregroundStyle(SideColor.near)
                Text("far").font(.caption).foregroundStyle(SideColor.far)
            }.padding(10)
            Divider()
            if let w = m.rally?.warnings, !w.isEmpty, m.rally?.touchesChecked != true {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Worth a look").font(.caption).foregroundStyle(.secondary)
                    ForEach(w) { warning in
                        Button { m.player.pause(); m.seek(warning.t) } label: {
                            Label(warning.text, systemImage: "exclamationmark.triangle").font(.callout)
                                .foregroundStyle(.orange).multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(.plain).help("Go to this moment")
                    }
                }.padding(10)
                Divider()
            }
            ScrollView {
                VStack(spacing: 1) {
                    if m.touches.isEmpty {
                        Text("No touches. Pause on a touch and press its key.").font(.callout).foregroundStyle(.secondary).padding(10)
                    }
                    ForEach(Array(m.touches.enumerated()), id: \.offset) { i, touch in
                        Button { m.player.pause(); m.seek(touch.t) } label: {
                            HStack {
                                Text(String(format: "%5.2f", touch.t - (m.rally?.start ?? 0))).monospacedDigit().foregroundStyle(.secondary)
                                Text(touch.action).fontWeight(i == m.currentIndex ? .bold : .regular)
                                Spacer()
                                Text(touch.near.map { $0 ? "near" : "far" } ?? "?").foregroundStyle(touch.near.map { $0 ? SideColor.near : SideColor.far } ?? Color.secondary)
                            }
                            .padding(.horizontal, 10).padding(.vertical, 4)
                            .background(i == m.currentIndex ? Color.accentColor.opacity(0.18) : .clear)
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }
            Divider()
            legend.padding(10)
        }
    }

    private var legend: some View {
        let rows: [(String, String)] = [
            ("Space", "play / pause"), ("Left Right", "one frame (Shift: ten)"), ("J  L", "one second"),
            ("Up Down", "previous / next touch"), ("1 2 3", "speed 1x, 1/2, 1/4"), ("R", "replay last moment"),
            ("S P E A", "serve, pass, set, attack"), ("B D F O", "block, dig, free, floor"),
            ("Tab", "other court"), ("Delete", "remove touch"), ("Opt-Left Right", "nudge touch a frame"),
            ("M", "move last touch here"), ("Return", "checked, next rally"), ("[  ]", "previous / next rally"), ("Cmd-Z", "undo"),
        ]
        return VStack(alignment: .leading, spacing: 3) {
            Text("A letter names the touch under the playhead, or adds one if there is none.").font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 2) {
                ForEach(rows, id: \.0) { r in
                    GridRow { Text(r.0).font(.caption.monospaced()); Text(r.1).font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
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

/// The rally as a strip: one marker per touch, colored by court. Click or drag on the strip to move
/// the playhead; drag a marker to move that touch.
struct ReviewTimeline: View {
    @ObservedObject var m: ReviewModel
    @State private var dragging: Int?        // index of the touch being dragged
    @State private var dragTime = 0.0
    @State private var active = false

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
                for (i, touch) in m.touches.enumerated() {
                    let t = dragging == i ? dragTime : touch.t
                    guard t >= span.lo, t <= span.hi else { continue }
                    let color = touch.near.map { $0 ? SideColor.near : SideColor.far } ?? Color.gray
                    let x = px(t), on = i == m.currentIndex || dragging == i
                    ctx.fill(Path(CGRect(x: x - (on ? 1.5 : 1), y: 18, width: on ? 3 : 2, height: h - 24)), with: .color(color))
                    ctx.draw(Text(touch.action.prefix(3)).font(.system(size: 11, weight: on ? .bold : .regular)).foregroundColor(color),
                             at: CGPoint(x: x, y: 9))
                }
                ctx.fill(Path(CGRect(x: px(m.time) - 0.75, y: 0, width: 1.5, height: h)), with: .color(.red))
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                if !active {
                    active = true
                    m.player.pause()
                    let near = m.touches.indices.min { abs(px(m.touches[$0].t) - g.startLocation.x) < abs(px(m.touches[$1].t) - g.startLocation.x) }
                    if let i = near, abs(px(m.touches[i].t) - g.startLocation.x) < 7 { dragging = i; dragTime = m.touches[i].t }
                }
                if dragging != nil, abs(g.translation.width) > 2 { dragTime = at(g.location.x); m.seek(dragTime) }
                else if dragging == nil { m.seek(at(g.location.x)) }
                else if let i = dragging { m.seek(m.touches[i].t) }
            }.onEnded { g in
                if let i = dragging, abs(g.translation.width) > 2 { m.moveTouch(i, to: dragTime) }
                dragging = nil; active = false
            })
        }
    }

    private var range: (lo: Double, hi: Double) {
        guard let r = m.rally else { return (0, 1) }
        if m.zoomed { return (m.time - 3, m.time + 3) }
        return (r.start - 0.5, r.end + 1.0)
    }
}

/// Menu entry and button that open the review window on the selected rally.
struct ReviewButton: View {
    @EnvironmentObject var state: AppState
    @Environment(\.openWindow) private var openWindow
    var title = "Review Touches..."
    var body: some View {
        Button(title) { state.player.pause(); state.reviewRequest = state.selection ?? state.kept.first?.id; openWindow(id: "review") }
            .disabled(state.kept.isEmpty)
    }
}
