import AVKit
import SwiftUI
import UniformTypeIdentifiers

struct RallyCutApp: App {
    @StateObject private var state = AppState()

    var body: some Scene {
        Window("RallyCut", id: "main") {
            ContentView()
                .environmentObject(state)
                .frame(minWidth: 980, minHeight: 620)
        }
        Window(ReviewModel.windowTitle, id: "review") {
            ReviewView()
                .environmentObject(state)
                .frame(minWidth: 1000, minHeight: 640)
        }
        Window(PlayersView.windowTitle, id: "players") {
            PlayersView()
                .environmentObject(state)
                .frame(minWidth: 900, minHeight: 560)
        }
        Window("Recording Tips", id: "tips") { RecordingTips().frame(width: 560) }.windowResizability(.contentSize)
        .commands {
            CommandGroup(replacing: .help) { TipsButton(); CameraNoticeToggle() }
            CommandGroup(after: .appInfo) { UpdateCommands() }
            CommandGroup(replacing: .newItem) {
                Button("Open Video...") { state.openPanel() }.keyboardShortcut("o")
            }
            CommandMenu("Rally") {
                Button("Play / Pause") { state.togglePlay() }.keyboardShortcut(.space, modifiers: [])
                Button("Next Rally") { state.step(1) }.keyboardShortcut(.rightArrow, modifiers: .command)
                Button("Previous Rally") { state.step(-1) }.keyboardShortcut(.leftArrow, modifiers: .command)
                Divider()
                Button("Star / Unstar") { state.toggleStar() }.keyboardShortcut("s", modifiers: [])
                Button("Keep / Discard") { state.toggleKeep() }.keyboardShortcut("x", modifiers: [])
                Divider()
                Button("Start Rally at Playhead") { state.setStartHere() }.keyboardShortcut("[", modifiers: [])
                Button("End Rally at Playhead") { state.setEndHere() }.keyboardShortcut("]", modifiers: [])
                Button("Add Rally at Playhead") { state.addRallyHere() }.keyboardShortcut("n", modifiers: [])
                Divider()
                ReviewButton().environmentObject(state).keyboardShortcut("r")
                PlayersButton().environmentObject(state).keyboardShortcut("p")
                Divider()
                Button("Find Rallies Again") { state.analyze() }.disabled(state.videoURL == nil || state.busy != nil)
                Button("Discard My Edits") { state.resetRallies() }.disabled(state.videoURL == nil || state.busy != nil)
            }
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.openWindow) private var openWindow
    @State private var dropTarget = false

    var body: some View {
        Group {
            if state.videoURL == nil { welcome } else { workspace }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTarget) { providers in
            _ = providers.first?.loadObject(ofClass: URL.self) { url, _ in
                if let url { Task { @MainActor in state.open(url) } }
            }
            return true
        }
        .onAppear { DebugHooks.run(state) { openWindow(id: "review") } }
        .alert("Something went wrong", isPresented: Binding(get: { state.errorMessage != nil }, set: { if !$0 { state.errorMessage = nil } })) {
            Button("OK") { state.errorMessage = nil }
        } message: { Text(state.errorMessage ?? "") }
    }

    private var welcome: some View {
        VStack(spacing: 14) {
            Image(systemName: "volleyball.fill").font(.system(size: 54)).foregroundStyle(.tint)
            Text("RallyCut").font(.largeTitle.bold())
            Text("Drop a match video here. RallyCut finds every rally and cuts out the dead time.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 380)
            Button("Open Video...") { state.openPanel() }.controlSize(.large).buttonStyle(.borderedProminent)
            Text("Everything runs on this Mac. Your video is never uploaded or modified.")
                .font(.footnote).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(dropTarget ? Color.accentColor.opacity(0.12) : .clear)
    }

    private var workspace: some View {
        HSplitView {
            VStack(spacing: 0) {
                CameraNotice()
                PlayerView(player: state.player).frame(minWidth: 560, minHeight: 320)
                TimelineView().frame(height: 74).padding(.horizontal, 12).padding(.vertical, 8)
                if state.busy != nil { JobBar() }
            }
            Sidebar().frame(minWidth: 300, idealWidth: 320, maxWidth: 420)
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Text(state.videoURL?.lastPathComponent ?? "").font(.headline)
            }
            ToolbarItemGroup {
                Toggle(isOn: $state.ralliesOnly) { Label("Skip dead time", systemImage: "forward.end.alt") }
                    .toggleStyle(.button).labelStyle(.titleAndIcon).help("While playing, jump straight from one rally to the next")
                Menu {
                    ForEach([1.0, 2, 3, 5, 10], id: \.self) { m in
                        Button("Pick About \(Int(m)) \(m == 1 ? "Minute" : "Minutes")") { state.pickHighlights(minutes: m) }
                    }
                    Divider()
                    PlayersButton().environmentObject(state)
                    Divider()
                    Button("Export Starred Highlights as One Video...") { state.export(.highlights) }
                    Button("Export Starred Highlights as MP4...") { state.export(.highlights, reencode: true) }
                } label: { Label("Highlights", systemImage: "sparkles").labelStyle(.titleAndIcon) }
                    .help("Star the best rallies automatically: long exchanges, digs, blocks, kills and aces. Then play them with Skip dead time or export them.")
                    .disabled(state.videoURL == nil)
                Menu {
                    Button("All Kept Rallies as One Video...") { state.export(.condensed) }
                    Button("Starred Highlights as One Video...") { state.export(.highlights) }
                    Button("Each Rally as a Separate Clip...") { state.export(.clips) }
                    if state.momentsActive {
                        Divider()
                        Button("\(state.moments.count) \(state.momentTitle) as One Video...") { state.exportMoments() }
                            .disabled(state.moments.isEmpty)
                    }
                    Divider()
                    Text("Re-encoded MP4 (slower, plays everywhere)")
                    Button("All Kept Rallies as MP4...") { state.export(.condensed, reencode: true) }
                    Button("Starred Highlights as MP4...") { state.export(.highlights, reencode: true) }
                    if state.momentsActive {
                        Button("\(state.moments.count) \(state.momentTitle) as MP4...") { state.exportMoments(reencode: true) }
                            .disabled(state.moments.isEmpty)
                    }
                } label: { Label("Export", systemImage: "square.and.arrow.up").labelStyle(.titleAndIcon) }
                    .disabled(state.rallies.isEmpty || state.busy != nil)
            }
        }
    }
}

struct JobBar: View {
    @EnvironmentObject var state: AppState
    var body: some View {
        HStack(spacing: 10) {
            Text(state.busy ?? "").font(.callout.weight(.medium))
            ProgressView(value: state.progress).frame(maxWidth: .infinity)
            Text("\(Int(state.progress * 100))%").monospacedDigit().foregroundStyle(.secondary)
            if !state.eta.isEmpty { Text(state.eta).foregroundStyle(.secondary) }
            Button("Cancel") { state.cancelJob() }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.bar)
    }
}

struct PlayerView: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.player = player
        v.controlsStyle = .inline
        v.allowsPictureInPicturePlayback = false
        return v
    }
    func updateNSView(_ v: AVPlayerView, context: Context) {}
}

/// Two strips: the whole match on top, and a two-minute close-up around the playhead below.
struct TimelineView: View {
    @EnvironmentObject var state: AppState
    private let zoomSpan = 120.0

    var body: some View {
        VStack(spacing: 6) {
            strip(from: 0, to: max(state.duration, 1), showWindow: true).frame(height: 22)
            let lo = max(0, min(state.currentTime - zoomSpan / 2, max(0, state.duration - zoomSpan)))
            strip(from: lo, to: lo + zoomSpan, showWindow: false)
        }
    }

    private func strip(from lo: Double, to hi: Double, showWindow: Bool) -> some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let px = { (t: Double) in CGFloat((t - lo) / (hi - lo)) * w }
            Canvas { ctx, _ in
                ctx.fill(Path(roundedRect: CGRect(x: 0, y: 0, width: w, height: h), cornerRadius: 4), with: .color(.primary.opacity(0.08)))
                for r in state.rallies where r.end > lo && r.start < hi {
                    let rect = CGRect(x: px(r.start), y: 0, width: max(1.5, px(r.end) - px(r.start)), height: h)
                    let color: Color = !r.keep ? .gray.opacity(0.35) : (r.starred ? .yellow : .accentColor)
                    ctx.fill(Path(roundedRect: rect, cornerRadius: showWindow ? 0 : 3), with: .color(color.opacity(r.id == state.selection ? 1 : 0.7)))
                    if r.id == state.selection && !showWindow {
                        ctx.stroke(Path(roundedRect: rect.insetBy(dx: 1, dy: 1), cornerRadius: 3), with: .color(.primary), lineWidth: 1.5)
                    }
                    if !showWindow, r.keep {
                        for touch in r.touches ?? [] where touch.action != "floor" {
                            ctx.fill(Path(CGRect(x: px(touch.t) - 0.75, y: h * 0.55, width: 1.5, height: h * 0.45)), with: .color(.white.opacity(0.9)))
                        }
                    }
                }
                if showWindow {
                    let z0 = max(0, min(state.currentTime - zoomSpan / 2, max(0, state.duration - zoomSpan)))
                    ctx.stroke(Path(CGRect(x: px(z0), y: 0.5, width: px(z0 + zoomSpan) - px(z0), height: h - 1)), with: .color(.primary.opacity(0.6)), lineWidth: 1)
                }
                let x = px(state.currentTime)
                ctx.fill(Path(CGRect(x: x - 1, y: 0, width: 2, height: h)), with: .color(.red))
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                state.seek(lo + Double(max(0, min(g.location.x, w)) / w) * (hi - lo))
            })
        }
    }
}

struct Sidebar: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                if state.rallies.isEmpty {
                    Text(state.busy == nil ? "No rallies found" : "Watching the match...").font(.headline)
                } else {
                    Text("\(state.kept.count) rallies").font(.title2.bold())
                    Text("\(clock(state.playSeconds)) of play in a \(clock(state.duration)) video")
                        .foregroundStyle(.secondary)
                }
                Picker("", selection: $state.filter) {
                    ForEach(RallyFilter.allCases, id: \.self) { Text($0.rawValue) }
                }.pickerStyle(.segmented).labelsHidden()
                Picker("", selection: $state.order) {
                    ForEach(RallyOrder.allCases, id: \.self) { Text($0.rawValue) }
                }.labelsHidden().fixedSize()
                if !state.rallies.isEmpty {
                    HStack(spacing: 6) {
                        Picker("", selection: $state.action) {
                            ForEach(ActionFilter.allCases) { Text($0.rawValue).tag($0) }
                        }.labelsHidden().fixedSize()
                        Picker("", selection: $state.court) {
                            ForEach(CourtFilter.allCases) { Text(state.courtLabel($0)).tag($0) }
                        }.labelsHidden().fixedSize()
                    }
                    .help("Pick an action, a court, or both. The list, playback and Export then follow just those moments.")
                    if state.momentsActive {
                        Text("\(state.moments.count) \(state.momentTitle) in \(state.visible.count) rallies (estimated)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            if state.sets.contains(where: { $0.points.near + $0.points.far > 0 }) {
                Divider()
                SetTable(sets: state.sets, match: $state.match)
            } else if state.needsRescanForSides && !state.rallies.isEmpty {
                Divider()
                Text("Analyze this video again to get serve sides and an estimated score.")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.vertical, 6)
            }
            Divider()
            ScrollViewReader { proxy in
                List(selection: $state.selection) {
                    ForEach(state.visible) { r in
                        RallyRow(rally: r, number: (state.rallies.firstIndex { $0.id == r.id } ?? 0) + 1).tag(r.id)
                    }
                }
                .onChange(of: state.selection) { _, new in
                    state.selectionChanged()
                    // Scroll on the next run-loop turn; scrolling inside the selection callback re-enters the table.
                    if let new { DispatchQueue.main.async { withAnimation { proxy.scrollTo(new, anchor: .center) } } }
                }
            }
            if let r = state.selected {
                if r.touches != nil {
                    Divider()
                    TouchPanel(rally: r)
                }
                Divider()
                TrimPanel(rally: r)
            }
            if let u = state.lastExport {
                Divider()
                HStack {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text("Exported").lineLimit(1)
                    Spacer()
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([u]) }
                }.padding(10)
            }
        }
    }
}

struct RallyRow: View {
    @EnvironmentObject var state: AppState
    let rally: Rally
    let number: Int

    var body: some View {
        HStack(spacing: 8) {
            Text("\(number)").monospacedDigit().foregroundStyle(.secondary).frame(width: 30, alignment: .trailing)
            Text(clock(rally.start)).monospacedDigit()
            Text(String(format: "%.0fs", rally.duration)).monospacedDigit().foregroundStyle(.secondary)
            if state.momentsActive {
                Text("\(state.momentCount(rally.id)) of \(rally.touchCount)").foregroundStyle(.secondary)
                    .help("Matching touches out of all touches in this rally")
            } else if rally.touchCount > 0 {
                Text("\(rally.touchCount) \(rally.touchCount == 1 ? "touch" : "touches")").foregroundStyle(.secondary)
            }
            if let line = state.scores[rally.id] {
                if line.startsSet {
                    Text("SET \(line.set)").font(.caption2.bold()).padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Color.secondary.opacity(0.2), in: Capsule())
                }
                if rally.serveNear != nil {
                    HStack(spacing: 1) {
                        Text("\(line.near)").fontWeight(line.wonByNear == true ? .bold : .regular).foregroundStyle(SideColor.near)
                        Text("-").foregroundStyle(.secondary)
                        Text("\(line.far)").fontWeight(line.wonByNear == false ? .bold : .regular).foregroundStyle(SideColor.far)
                    }
                    .monospacedDigit()
                    .help("Estimated score in this set after this rally: near court - far court. The side that serves next is taken to have won the point.")
                }
            }
            if !rally.whistled {
                Image(systemName: "questionmark.circle").foregroundStyle(.orange)
                    .help("No referee whistle was heard around this one. It may be warm-up or ball handling.")
            }
            Spacer()
            Button { state.toggleStar(rally.id) } label: {
                Image(systemName: rally.starred ? "star.fill" : "star").foregroundStyle(rally.starred ? .yellow : .secondary)
            }.buttonStyle(.plain).help("Star for the highlight reel (S)")
            Button { state.toggleKeep(rally.id) } label: {
                Image(systemName: rally.keep ? "checkmark.circle.fill" : "circle").foregroundStyle(rally.keep ? Color.accentColor : .secondary)
            }.buttonStyle(.plain).help("Keep or discard this rally (X)")
        }
        .opacity(rally.keep ? 1 : 0.45)
        .padding(.vertical, 2)
        .contextMenu {
            Button(state.scores[rally.id]?.startsSet == true ? "Not the Start of a Set" : "A New Set Starts Here") { state.toggleSetStart(rally.id) }
                .disabled(!rally.keep)
        }
    }
}

/// The selected rally's touches in order. Click one to jump to it; right-click to fix it.
struct TouchPanel: View {
    @EnvironmentObject var state: AppState
    let rally: Rally

    var body: some View {
        let touches = rally.touches ?? []
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Touches").font(.headline)
                Text(rally.touchesChecked == true ? "checked" : rally.touchesEdited == true ? "edited" : "estimated")
                    .font(.caption).foregroundStyle(.secondary)
                    .help("Named from the ball's path and the usual pass, set, attack order. Expect some mistakes. Right-click a touch to fix it.")
                Spacer()
                Text("near").font(.caption).foregroundStyle(SideColor.near)
                Text("far").font(.caption).foregroundStyle(SideColor.far)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(Array(touches.enumerated()), id: \.offset) { i, touch in
                        Button { state.seek(touch.t - 0.6); state.player.play() } label: {
                            Text(touch.action).foregroundStyle(touch.near.map { $0 ? SideColor.near : SideColor.far } ?? Color.primary)
                        }
                        .controlSize(.small)
                        .opacity(!state.momentsActive || (state.action.matches(touch.action) && state.court.matches(touch.near, firstNear: state.firstIsNear(rally.id))) ? 1 : 0.35)
                        .contextMenu {
                            ForEach(AppState.touchNames, id: \.self) { name in
                                Button(name == touch.action ? "\(name) (now)" : name) { state.renameTouch(i, to: name) }
                            }
                            Divider()
                            Button("Near Court") { state.setTouchCourt(i, near: true) }
                            Button("Far Court") { state.setTouchCourt(i, near: false) }
                            Divider()
                            Button("Show the Exact Moment") { state.player.pause(); state.seek(touch.t) }
                            Button("Move to Playhead") { state.moveTouchHere(i) }
                            Button("Delete") { state.deleteTouch(i) }
                        }
                    }
                }
            }
            HStack(spacing: 6) {
                Menu("Add at Playhead") {
                    ForEach(AppState.touchNames, id: \.self) { name in Button(name) { state.addTouchHere(name) } }
                }
                .fixedSize().help("Pause on the moment of a touch the app missed, then add it here.")
                Toggle("Checked", isOn: Binding(get: { rally.touchesChecked == true }, set: { state.setTouchesChecked($0) }))
                    .toggleStyle(.checkbox)
                    .help("Tick when every touch of this rally is right. Checked rallies are kept as they are and can be used to measure and improve the app.")
                ReviewButton(title: "Review...").help("Open the review window: frame stepping, slow motion and one key per touch.  (Cmd-R)")
                Spacer()
                if rally.touchesLocked {
                    Button("Reset") { state.resetTouches() }.help("Throw away your changes to these touches and go back to the automatic ones.")
                }
            }
            .controlSize(.small)
            Text(state.checkedCount > 0 ? "Right-click a touch to fix it. \(state.checkedCount) \(state.checkedCount == 1 ? "rally" : "rallies") checked." : "Right-click a touch to fix it.")
                .font(.caption).foregroundStyle(.tertiary)
        }
        .padding(12)
    }
}

/// Estimated totals per set: points, attacks and blocks for each team. A number is colored by the
/// court its team was on in that set, the same colors as the touches.
struct SetTable: View {
    let sets: [SetSummary]
    @Binding var match: MatchInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                TextField("Team on the near court in set 1", text: $match.first).frame(maxWidth: 120)
                Text("-").foregroundStyle(.secondary)
                TextField("Other team", text: $match.second).frame(maxWidth: 120)
            }
            .textFieldStyle(.roundedBorder).controlSize(.small)
            .help("Name the teams. The left one is the team on the near court (closer to the camera) in set 1.")
            Grid(alignment: .trailing, horizontalSpacing: 10, verticalSpacing: 3) {
                GridRow {
                    Text("").gridColumnAlignment(.leading)
                    Text("Points"); Text("Attacks"); Text("Blocks")
                }.font(.caption).foregroundStyle(.secondary)
                ForEach(sets) { s in
                    let n = match.firstIsNear(set: s.number)
                    GridRow {
                        Text("Set \(s.number)")
                        pair(s.points.near, s.points.far, n).fontWeight(.semibold)
                        pair(s.attacks.near, s.attacks.far, n)
                        pair(s.blocks.near, s.blocks.far, n)
                    }
                }
                if sets.count > 1 {
                    let won = sets.reduce(into: (0, 0)) { acc, s in
                        guard s.points.near != s.points.far, max(s.points.near, s.points.far) >= 15 else { return }
                        if (s.points.near > s.points.far) == match.firstIsNear(set: s.number) { acc.0 += 1 } else { acc.1 += 1 }
                    }
                    GridRow {
                        Text("Sets")
                        Text("\(won.0) - \(won.1)").fontWeight(.semibold)
                    }
                }
            }
            .monospacedDigit()
            HStack(spacing: 8) {
                Text("near court").foregroundStyle(SideColor.near)
                Text("far court").foregroundStyle(SideColor.far)
                Text("estimated").foregroundStyle(.secondary)
            }.font(.caption)
            Toggle("Teams change courts after every set", isOn: $match.switchEnds).toggleStyle(.checkbox).controlSize(.small)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .help("Left number: the first team; right number: the second team. Points follow who serves next, so a missed rally or a misread serve shifts the count. Right-click a rally to mark where a set starts.")
    }

    /// Left: the first team's number; right: the second team's. Each is colored by the court it was on.
    private func pair(_ near: Int, _ far: Int, _ firstNear: Bool) -> some View {
        HStack(spacing: 2) {
            Text("\(firstNear ? near : far)").foregroundStyle(firstNear ? SideColor.near : SideColor.far)
            Text("-").foregroundStyle(.secondary)
            Text("\(firstNear ? far : near)").foregroundStyle(firstNear ? SideColor.far : SideColor.near)
        }
    }
}

/// One color per court, used wherever a side is shown.
enum SideColor {
    static let near = Color.blue
    static let far = Color.orange
}

struct TrimPanel: View {
    @EnvironmentObject var state: AppState
    let rally: Rally

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Trim").font(.headline)
            row("Start", clock(rally.start), { state.nudge(start: -1) }, { state.nudge(start: 1) }, "Set to playhead  [") { state.setStartHere() }
            row("End", clock(rally.end), { state.nudge(end: -1) }, { state.nudge(end: 1) }, "Set to playhead  ]") { state.setEndHere() }
        }
        .padding(12)
    }

    private func row(_ label: String, _ value: String, _ minus: @escaping () -> Void, _ plus: @escaping () -> Void,
                     _ hereTitle: String, _ here: @escaping () -> Void) -> some View {
        HStack(spacing: 6) {
            Text(label).frame(width: 36, alignment: .leading)
            Text(value).monospacedDigit().frame(width: 58, alignment: .leading)
            Button("-1s", action: minus)
            Button("+1s", action: plus)
            Spacer()
            Button(hereTitle, action: here).controlSize(.small)
        }
    }
}

/// Development aids, driven by environment variables:
/// RALLYCUT_OPEN=<video> opens a file at launch; RALLYCUT_SNAPSHOT=<png> saves a picture of the window and quits.
@MainActor
enum DebugHooks {
    static var done = false
    static func run(_ state: AppState, openReview: @escaping () -> Void = {}) {
        guard !done else { return }
        done = true
        let env = ProcessInfo.processInfo.environment
        if let p = env["RALLYCUT_OPEN"] { state.open(URL(fileURLWithPath: p)) }
        if let a = env["RALLYCUT_ACTION"], let f = ActionFilter(rawValue: a) { state.action = f }
        if let c = env["RALLYCUT_COURT"], let f = CourtFilter(rawValue: c) { state.court = f }
        if env["RALLYCUT_SWITCH_TEST"] != nil { state.match = MatchInfo(first: "White", second: "Navy", switchEnds: true) }
        guard let out = env["RALLYCUT_SNAPSHOT"] else { return }
        let delay = Double(env["RALLYCUT_SNAPSHOT_DELAY"] ?? "") ?? 4
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            if let sel = env["RALLYCUT_SELECT"].flatMap(Int.init), sel < state.rallies.count { state.selection = state.rallies[sel].id }
            if env["RALLYCUT_REVIEW_TEST"] != nil { state.reviewRequest = state.selection; openReview() }
            if env["RALLYCUT_EDIT_TEST"] != nil, let before = state.selected?.touches {
                // Exercise every touch edit on the selected rally, then put it back as it was.
                state.player.pause()
                state.renameTouch(1, to: "dig"); state.setTouchCourt(1, near: !(before[1].near ?? false))
                state.seek(before[0].t + 0.5); state.addTouchHere("block"); state.setTouchesChecked(true)
                print("EDIT", state.selected?.touches?.map { "\($0.action):\($0.near.map { $0 ? "N" : "F" } ?? "?")" } ?? [], state.selected?.touchesLocked ?? false)
                if env["RALLYCUT_EDIT_TEST"] == "undo" {
                    state.deleteTouch(1); state.moveTouchHere(0); state.resetTouches()
                    print("RESET", state.selected?.touches == before, state.selected?.touchesLocked ?? true)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                if env["RALLYCUT_PLAY_TEST"] != nil, let r = state.selected {
                    print(String(format: "PLAY rally starts %.1f, playhead %.1f, status %d", r.start, state.player.currentTime().seconds, state.player.currentItem?.status.rawValue ?? -1))
                }
                state.player.pause()
                if env["RALLYCUT_REVIEW_TEST"] != nil, let m = ReviewModel.current, let r = m.rally {
                    // Drive the review window the way the keyboard would, then undo everything.
                    @MainActor func key(_ c: String, code: UInt16 = 0, mods: NSEvent.ModifierFlags = []) {
                        if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0, windowNumber: 0, context: nil,
                                                    characters: c, charactersIgnoringModifiers: c, isARepeat: false, keyCode: code) { _ = m.handle(e) }
                    }
                    let show = { m.touches.map { String(format: "%.2f%@%@", $0.t - r.start, String($0.action.prefix(2)), $0.near.map { $0 ? "N" : "F" } ?? "?") }.joined(separator: " ") }
                    print("REVIEW start", show(), "playing", m.playing)
                    key("", code: 125); key("d"); key("", code: 48); print("REVIEW next touch, d, tab:", show(), "playing", m.playing)
                    key("", code: 124, mods: .option); print("REVIEW nudge:", show())
                    key("", code: 124, mods: .shift); key("b"); print("REVIEW +10 frames, b adds:", show())
                    key("", code: 51); print("REVIEW delete:", show())
                    m.clear(); print("REVIEW clear:", show(), "locked", m.rally?.touchesLocked ?? false)
                    if env["RALLYCUT_REVIEW_TEST"] == "manual" { m.seek(r.start + 2); key("s"); m.seek(r.start + 3.5); key("p"); m.zoomed = true; print("REVIEW manual:", show()) }
                    else { while m.canUndo { m.undo() }; print("REVIEW undone:", show(), "locked", m.rally?.touchesLocked ?? true) }
                }
                let want = env["RALLYCUT_SNAPSHOT_WINDOW"]
                if let w = NSApp.windows.first(where: { $0.contentView != nil && $0.isVisible && (want == nil || $0.title == want) }), let v = w.contentView?.superview ?? w.contentView,
                   let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                    v.cacheDisplay(in: v.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
                }
                NSApp.terminate(nil)
            }
        }
    }
}

struct TipsButton: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View { Button("Recording Tips") { openWindow(id: "tips") } }
}

/// What makes a recording easy or hard for the app. Each tip comes from an error seen on real footage.
struct RecordingTips: View {
    private let tips: [(String, String)] = [
        ("Stand behind the end line", "Behind the middle of the end line of the team you care about, so the net runs across the picture. That team is then on the near court with its backs (and numbers) to the camera. Player reels only cover the near court."),
        ("Go higher", "From head height, anyone standing near the camera covers the players behind: a line judge, a coach, or a teammate in front of the one who plays the ball. That is the most common reason the wrong player is picked. A tall tripod or the top of the stands (8 to 15 ft up) looks over them."),
        ("Do not pan or zoom", "Frame the whole court once, with all four corners in view, and leave the camera alone. The app decides which court a touch is on from where the ball is in the picture, which only works while the picture stays put."),
        ("Keep the foreground clear", "If you can choose, stand where the line judge and the bench are not between the camera and the court."),
        ("Keep the sound", "The app finds rallies from the referee's whistle together with the ball. Without whistles (practice, muted video) more ball handling gets counted as rallies."),
        ("Record the whole match in one file", "Do not stop between rallies. Stopping between sets is fine."),
        ("1080p, 60 frames per second if you can", "30 works. A block follows an attack by 2 to 7 frames at 30 frames per second, which is why blocks are often missed; more frames should help, but this has not been tested here."),
        ("Jersey numbers", "The number is the only thing that tells teammates apart, and it is read when the player has her back to the camera. Long hair over the number hides it; there is not much a recording can do about that."),
    ]
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Recording tips").font(.title2.bold())
            ForEach(tips, id: \.0) { tip in
                VStack(alignment: .leading, spacing: 2) {
                    Text(tip.0).font(.headline)
                    Text(tip.1).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }.padding(20)
    }
}
