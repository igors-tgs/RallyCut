import AVKit
import SwiftUI
import UniformTypeIdentifiers

/// Asks before quitting in the middle of an export or a search, which would otherwise be lost without a word.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            // The snapshot runs used for testing quit on their own and must not wait for an answer.
            if ProcessInfo.processInfo.environment["RALLYCUT_SNAPSHOT"] != nil { return .terminateNow }
            guard AppState.current?.mayQuit() ?? true else { return .terminateCancel }
            Exporter.removeUnfinished()
            return .terminateNow
        }
    }
}

struct RallyCutApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var state = AppState()

    var body: some Scene {
        Window(AppState.mainTitle, id: "main") {
            ContentView()
                .environmentObject(state)
                .frame(minWidth: 980, minHeight: 700)
        }
        Window(ReviewModel.windowTitle, id: "review") {
            ReviewView()
                .frame(minWidth: 1000, minHeight: 640)
                .modifier(Notices(window: ReviewModel.windowTitle))
                .environmentObject(state)
        }
        Window(PlayersView.windowTitle, id: "players") {
            PlayersView()
                .frame(minWidth: 900, minHeight: 560)
                .modifier(Notices(window: PlayersView.windowTitle))
                .environmentObject(state)
        }
        Window("Recording Tips", id: "tips") { RecordingTips().frame(width: 560) }.windowResizability(.contentSize)
        .commands {
            CommandGroup(replacing: .help) { TipsButton(); CameraNoticeToggle() }
            CommandGroup(after: .appInfo) { UpdateCommands() }
            CommandGroup(replacing: .newItem) {
                OpenVideoButton(state: state)
            }
            CommandGroup(replacing: .importExport) {
                Menu("Export") { ExportItems(state: state, shortcut: true) }
            }
            // The single keys are switched off while another window is in front or a name is being
            // typed, so that they type text there and never change a rally unseen.
            CommandMenu("Playback") {
                Button("Play / Pause") { state.togglePlay() }.keyboardShortcut(.space, modifiers: []).disabled(!state.keysOn)
                Toggle("Skip Dead Time", isOn: $state.ralliesOnly).disabled(state.videoURL == nil)
                Divider()
                // Like the single keys: only for the main window, and never while text is typed, where
                // these two keys move the cursor.
                Button("Next Rally") { state.step(1) }.keyboardShortcut(.rightArrow, modifiers: .command).disabled(state.rallies.isEmpty || !state.keysOn)
                Button("Previous Rally") { state.step(-1) }.keyboardShortcut(.leftArrow, modifiers: .command).disabled(state.rallies.isEmpty || !state.keysOn)
            }
            CommandMenu("Rally") {
                Button("Star / Unstar") { state.toggleStar() }.keyboardShortcut("s", modifiers: []).disabled(!state.keysOn)
                Button("Keep / Leave Out") { state.toggleKeep() }.keyboardShortcut("x", modifiers: []).disabled(!state.keysOn)
                Divider()
                Button("Start the Rally Here") { state.setStartHere() }.keyboardShortcut("[", modifiers: []).disabled(!state.keysOn)
                Button("End the Rally Here") { state.setEndHere() }.keyboardShortcut("]", modifiers: []).disabled(!state.keysOn)
                Button("Add a Rally Here") { state.addRallyHere() }.keyboardShortcut("n", modifiers: []).disabled(!state.keysOn)
                Button(state.selection.flatMap { state.scores[$0] }?.startsSet == true ? "Not the Start of a Set" : "A New Set Starts Here") {
                    if let id = state.selection { state.toggleSetStart(id) }
                }.disabled(state.selected?.keep != true)
                Divider()
                Menu("Pick Highlights Automatically") { PickItems(state: state) }.disabled(state.rallies.isEmpty || state.busy != nil || state.opening)
                Divider()
                ReviewButton().environmentObject(state).keyboardShortcut("r")
                PlayersButton().environmentObject(state).keyboardShortcut("p", modifiers: [.command, .shift])
                Divider()
                Button("Find Rallies Again...") { state.findRalliesAgain() }.disabled(state.videoURL == nil || state.busy != nil || state.opening)
                Button("Reset All Rallies...") { state.resetRallies() }.disabled(state.rallies.isEmpty || state.busy != nil || state.opening)
            }
        }
    }
}

/// The automatic highlight picks, for the toolbar and the menu bar.
struct PickItems: View {
    @ObservedObject var state: AppState
    var body: some View {
        ForEach([1.0, 2, 3, 5, 10], id: \.self) { m in
            Button("Star About \(Int(m)) \(m == 1 ? "Minute" : "Minutes") of the Best Rallies") { state.pickHighlights(minutes: m) }
        }
    }
}

/// What can be exported, with how much each item holds. The format (fast copy or MP4) is asked in the save panel.
struct ExportItems: View {
    @ObservedObject var state: AppState
    var shortcut = false
    var body: some View {
        let kept = state.kept.count, starred = state.rallies.filter(\.starred).count, clips = state.clipRallies
        Group {
            if shortcut { all(kept).keyboardShortcut("e").disabled(kept == 0) } else { all(kept).disabled(kept == 0) }
            Button(starred == 0 ? "Starred Rallies as One Video (None Starred Yet)" : starred == 1 ? "The 1 Starred Rally as One Video..." : "The \(starred) Starred Rallies as One Video...") { state.export(.highlights) }
                .disabled(starred == 0)
            if state.momentsActive {
                Button("The \(state.moments.count) \(state.momentTitle) Shown as One Video...") { state.exportMoments() }.disabled(state.moments.isEmpty)
            }
            Divider()
            Button("Each of the \(clips.list.count) \(clips.starred ? "Starred" : "Kept") Rallies as Its Own File...") { state.export(.clips) }
                .disabled(clips.list.isEmpty)
        }
        .disabled(state.rallies.isEmpty || state.busy != nil || state.opening)
    }
    private func all(_ kept: Int) -> some View {
        Button(kept == 1 ? "The 1 Kept Rally as One Video..." : "All \(kept) Kept Rallies as One Video...") { state.export(.condensed) }
    }
}

/// Shows the app's messages in the window they came from: errors with a title, guidance as it is.
struct Notices: ViewModifier {
    @EnvironmentObject var state: AppState
    let window: String
    func body(content: Content) -> some View {
        let n = state.notice
        let mine = n.map { $0.window == window || (window == AppState.mainTitle && ![ReviewModel.windowTitle, PlayersView.windowTitle].contains($0.window)) } ?? false
        content.alert(n?.isError == true ? "Something went wrong" : n?.text ?? "", isPresented: Binding(get: { mine }, set: { if !$0 { state.notice = nil } })) {
            Button("OK") { state.notice = nil }
        } message: { Text(n?.isError == true ? n?.text ?? "" : "") }
    }
}

struct ContentView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.openWindow) private var openWindow
    @State private var dropTarget = false
    @AppStorage("sidebarWidth") private var sidebarWidth = 360.0

    var body: some View {
        Group {
            if state.videoURL == nil { welcome } else { workspace }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTarget) { providers in
            guard let first = providers.first(where: { $0.canLoadObject(ofClass: URL.self) }) else { return false }
            _ = first.loadObject(ofClass: URL.self) { url, _ in
                Task { @MainActor in
                    // A drop that cannot be opened says so, and does not just vanish.
                    guard let url, let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .movie) || type.conforms(to: .video) else {
                        state.hint("RallyCut opens video files, such as .mp4 and .mov. \(url.map { "\"\($0.lastPathComponent)\" is not one." } ?? "This could not be read.")")
                        return
                    }
                    state.open(url)
                    if providers.count > 1 { state.playhead.show("Opened the first of the \(providers.count) files", for: 3) }
                }
            }
            return true
        }
        .onAppear { DebugHooks.run(state) { openWindow(id: "review") } }
        // With the window closed there is nothing left to stop the video with.
        .onDisappear { state.player.pause() }
        .modifier(Notices(window: AppState.mainTitle))
    }

    private var welcome: some View {
        VStack(spacing: 14) {
            Image(systemName: "volleyball.fill").font(.system(size: 54)).foregroundStyle(.tint)
            Text("RallyCut").font(.largeTitle.bold())
            Text("Drop a match video here. RallyCut finds every rally and cuts out the dead time.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 380)
            Button("Open Video...") { state.openPanel() }.controlSize(.large).buttonStyle(.borderedProminent)
            Text("Everything runs on this Mac. Your video is never uploaded or modified.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(dropTarget ? Color.accentColor.opacity(0.12) : .clear)
    }

    /// The video on the left and the rally list on the right, with a divider that can be dragged.
    /// (A plain row and not HSplitView, which sized itself to the full height of the list.)
    private var workspace: some View {
        GeometryReader { geo in
            let side = min(max(sidebarWidth, SplitHandle.range.lowerBound), max(SplitHandle.range.lowerBound, min(SplitHandle.range.upperBound, geo.size.width - 600)))
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    CameraNotice()
                    PlayerView(player: state.player).frame(minWidth: 500, minHeight: 280)
                        .overlay(alignment: .top) { VideoNote(playhead: state.playhead) }
                    TransportBar(playhead: state.playhead)
                    TimelineView(playhead: state.playhead).frame(height: 88).padding(.horizontal, 12).padding(.vertical, 8)
                    if !state.rallies.isEmpty {
                        // The selected rally's touches and trim, under the video where there is room. Always
                        // there, also with nothing selected, so nothing moves when playback goes from rally to rally.
                        Divider()
                        HStack(spacing: 0) {
                            TouchPanel(rally: state.selected)
                            Divider()
                            TrimPanel(rally: state.selected).frame(width: 280)
                        }.fixedSize(horizontal: false, vertical: true)
                    }
                    if state.busy != nil { JobBar() }
                }
                SplitHandle(width: $sidebarWidth, shown: side)
                Sidebar().frame(width: side)
            }
        }
        .navigationSubtitle(state.videoURL?.lastPathComponent ?? "")
        .toolbar {
            ToolbarItemGroup {
                Menu { PickItems(state: state) } label: { Label("Auto-Pick Highlights", systemImage: "sparkles").labelStyle(.titleAndIcon) }
                    .help("Stars the best rallies for you: long exchanges, digs, blocks, kills and aces")
                    .disabled(state.rallies.isEmpty || state.busy != nil || state.opening)
                PlayersButton().help("Collect one player's touches into a video of her own")
                Menu { ExportItems(state: state) } label: { Label("Export", systemImage: "square.and.arrow.up").labelStyle(.titleAndIcon) }
                    .help("Save the kept or the starred rallies as a video")
                    .disabled(state.rallies.isEmpty || state.busy != nil || state.opening)
            }
        }
    }
}

/// The line between the video and the list. Drag it to make the list wider or narrower.
struct SplitHandle: View {
    static let range = 340.0...480.0
    @Binding var width: Double
    let shown: Double
    @State private var start: Double?

    var body: some View {
        Divider().padding(.horizontal, 3).frame(maxHeight: .infinity).contentShape(Rectangle())
            .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global).onChanged { g in
                if start == nil { start = shown }
                width = min(Self.range.upperBound, max(Self.range.lowerBound, (start ?? shown) - g.translation.width))
            }.onEnded { _ in start = nil })
            .help("Drag to make the list wider or narrower")
    }
}

/// A short label over the video: the rally a jump went to, or why a key did nothing.
struct VideoNote: View {
    @ObservedObject var playhead: Playhead
    var body: some View {
        ZStack {
            if let note = playhead.note {
                Text(note).font(.callout.weight(.semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 10).padding(.vertical, 5).background(.black.opacity(0.6), in: Capsule())
                    .transition(.opacity)
            }
        }
        .padding(.top, 10)
        .animation(.easeInOut(duration: 0.2), value: playhead.note)
        .allowsHitTesting(false)
    }
}

/// Play button, time and the "Skip dead time" switch, always in view under the video.
struct TransportBar: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var playhead: Playhead
    var body: some View {
        HStack(spacing: 10) {
            Button { state.togglePlay() } label: { Image(systemName: playhead.playing ? "pause.fill" : "play.fill").frame(width: 18) }
                .help("Play or pause (Space)").accessibilityLabel(playhead.playing ? "Pause" : "Play")
            Text("\(clock(playhead.time)) / \(clock(state.duration))").monospacedDigit().foregroundStyle(.secondary)
            Spacer()
            Toggle("Skip dead time", isOn: $state.ralliesOnly).toggleStyle(.switch).controlSize(.small)
                .help("While playing, jump straight from one rally to the next")
        }
        .padding(.horizontal, 12).padding(.top, 8)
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
    @ObservedObject var playhead: Playhead
    /// The close-up shows two minutes, or the whole video when that is shorter.
    private var zoomSpan: Double { min(120, max(state.duration, 1)) }
    /// Where the close-up starts. It follows the playhead, except during a drag on it: there it
    /// holds still (`held`), or the picture would run away from the pointer.
    private var zoomStart: Double { held ?? max(0, min(playhead.time - zoomSpan / 2, state.duration - zoomSpan)) }
    @State private var held: Double?
    /// True for as long as a drag lasts. Unlike `held` it also goes back when a drag is broken off
    /// (the app was left with the button down), and `held` is let go with it.
    @GestureState private var dragging = false

    var body: some View {
        let lo = zoomStart
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 10) {
                Text("Whole match")
                Spacer()
                key(.accentColor, "kept"); key(.yellow, "starred"); key(.gray.opacity(0.45), "left out")
                HStack(spacing: 3) { Rectangle().fill(.primary.opacity(0.7)).frame(width: 2, height: 9); Text("touch") }
            }
            strip(from: 0, to: max(state.duration, 1), showWindow: true).frame(height: 18)
                .help("The whole match. Click or drag to move through the video.")
            HStack {
                Text("Close-up: 2 minutes")
                Spacer()
                Text("\(clock(lo)) to \(clock(min(lo + zoomSpan, max(state.duration, lo))))").monospacedDigit()
            }
            strip(from: lo, to: lo + zoomSpan, showWindow: false)
                .help("The two minutes around where the video is now. The outlined rally is the selected one.")
        }
        .font(.caption).foregroundStyle(.secondary)
    }

    private func key(_ color: Color, _ name: String) -> some View {
        HStack(spacing: 3) { RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 11, height: 9); Text(name) }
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
                            ctx.fill(Path(CGRect(x: px(touch.t) - 0.75, y: h * 0.55, width: 1.5, height: h * 0.45)), with: .color(r.starred ? .black.opacity(0.65) : .white.opacity(0.9)))
                        }
                    }
                }
                if showWindow {
                    let z0 = zoomStart
                    ctx.stroke(Path(CGRect(x: px(z0), y: 0.5, width: px(z0 + zoomSpan) - px(z0), height: h - 1)), with: .color(.primary.opacity(0.85)), lineWidth: 1)
                }
                let x = px(playhead.time)
                ctx.fill(Path(CGRect(x: x - 1, y: 0, width: 2, height: h)), with: .color(.red))
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                if !showWindow, held == nil { held = lo }
                state.scrub(to: lo + Double(max(0, min(g.location.x, w)) / w) * (hi - lo))
            }.updating($dragging) { _, on, _ in on = true }.onEnded { _ in held = nil })
            .onChange(of: dragging) { _, on in if !on { held = nil } }
            .onChange(of: state.videoURL) { _, _ in held = nil }
        }
    }
}

struct Sidebar: View {
    @EnvironmentObject var state: AppState
    @Environment(\.openWindow) private var openWindow
    @AppStorage("startTipSeen") private var tipSeen = false
    @State private var lastRow: Int?

    var body: some View {
        VStack(spacing: 0) {
            header.frame(maxWidth: .infinity, alignment: .leading).padding(12)
            if !state.rallies.isEmpty, !tipSeen {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "lightbulb.fill").foregroundStyle(.yellow)
                    Text("Click a rally to watch it. Press S to star the good ones and X to leave one out. When you are done, use Export.")
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button { tipSeen = true } label: { Image(systemName: "xmark") }.buttonStyle(.plain).foregroundStyle(.secondary)
                        .help("Hide this tip").accessibilityLabel("Hide this tip")
                }
                .padding(.horizontal, 12).padding(.vertical, 8).background(Color.accentColor.opacity(0.12))
            }
            if state.sets.contains(where: { $0.points.near + $0.points.far > 0 }) {
                Divider()
                SetTable(sets: state.sets, match: $state.match)
            } else if state.needsRescanForSides && !state.rallies.isEmpty {
                Divider()
                HStack {
                    Text("Find the rallies again to get serve sides and an estimated score.").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Find Rallies Again...") { state.findRalliesAgain() }.controlSize(.small).disabled(state.busy != nil || state.opening)
                }.padding(.horizontal, 12).padding(.vertical, 6)
            }
            Divider()
            ScrollViewReader { proxy in
                List(selection: $state.selection) {
                    ForEach(state.visible) { r in
                        RallyRow(rally: r, number: state.number(r), selected: r.id == state.selection).tag(r.id)
                    }
                }
                .frame(minHeight: 120)
                .overlay { if state.visible.isEmpty, !state.rallies.isEmpty { nothingShown } }
                .onChange(of: state.selection) { _, new in
                    state.selectionChanged()
                    // Scroll on the next run-loop turn; scrolling inside the selection callback re-enters the table.
                    // A row that is in view stays where it is (a click, or playback moving to the next row). A row
                    // just outside is brought in; one farther away is centered.
                    guard let new, let i = state.visible.firstIndex(where: { $0.id == new }) else { return }
                    let near = lastRow.map { abs($0 - i) <= 2 } ?? false
                    lastRow = i
                    DispatchQueue.main.async {
                        if !RallyTable.show(row: i, center: !near) { withAnimation { proxy.scrollTo(new, anchor: .center) } }
                    }
                }
            }
            if let u = state.lastExport {
                Divider()
                HStack {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text("Exported \(u.lastPathComponent)").lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([u]) }.controlSize(.small)
                    Button { state.lastExport = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain).foregroundStyle(.secondary)
                        .help("Hide").accessibilityLabel("Hide")
                }.padding(10)
            }
        }
    }

    @ViewBuilder private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !state.rallies.isEmpty {
                let kept = state.kept.count
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(kept == 1 ? "1 rally kept" : "\(kept) rallies kept").font(.title2.bold())
                    if kept != state.rallies.count { Text("of \(state.rallies.count) found").foregroundStyle(.secondary) }
                }
                Text("\(clock(state.playSeconds)) of play in a \(clock(state.duration)) video").foregroundStyle(.secondary)
                Picker("Show", selection: $state.filter) {
                    ForEach(RallyFilter.allCases, id: \.self) { Text($0.rawValue) }
                }.pickerStyle(.segmented).labelsHidden()
                    .help("All: every rally found. Kept: the ones in your video. Starred: your highlights.")
                Picker("Sort", selection: $state.order) {
                    ForEach(RallyOrder.allCases, id: \.self) { Text($0.rawValue) }
                }.labelsHidden().fixedSize()
                HStack(spacing: 6) {
                    Text("With")
                    Picker("Touch", selection: $state.action) {
                        ForEach(ActionFilter.allCases) { Text($0 == .any ? "any touch" : $0.rawValue.lowercased()).tag($0) }
                    }.labelsHidden().fixedSize()
                    Text("on")
                    Picker("Court", selection: $state.court) {
                        ForEach(state.courtChoices) { Text(state.courtLabel($0).lowercased() == $0.rawValue.lowercased() ? $0.rawValue.lowercased() : state.courtLabel($0)).tag($0) }
                    }.labelsHidden().fixedSize()
                }
                .help("Pick a kind of touch, a court, or both. The list, playback and Export then follow just those moments.")
                if state.momentsActive {
                    HStack(spacing: 6) {
                        Text("Playing and exporting only \(state.moments.count) \(state.momentTitle) (estimated).")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Button("Clear") { state.action = .any; state.court = .either }.controlSize(.small)
                    }
                }
            } else if state.opening {
                Text("Opening the video...").font(.headline)
            } else if state.busy != nil {
                Text("Finding rallies...").font(.headline)
                Text("This can take a few minutes. You can watch the video while you wait.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if state.analysisStopped {
                Text("Stopped before finishing").font(.headline)
                Text("The rallies of this video have not been found yet.").foregroundStyle(.secondary)
                Button("Find Rallies") { state.analyze() }.buttonStyle(.borderedProminent)
            } else {
                Text("No rallies found").font(.headline)
                Text("RallyCut listens for the referee's whistle and follows the ball. Recording Tips says what helps.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Try Again") { state.analyze() }
                    Button("Recording Tips") { openWindow(id: "tips") }
                }
            }
        }
    }

    /// Shown in place of the rows when a filter leaves nothing.
    private var nothingShown: some View {
        VStack(spacing: 8) {
            Text(state.momentsActive ? "No \(state.momentTitle) found." : state.filter == .starred ? "No starred rallies yet. Click the star on a rally, or let Auto-Pick Highlights choose some." : "No rallies are kept.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("Show All Rallies") { state.action = .any; state.court = .either; state.filter = .all }
        }.padding(20)
    }
}

/// The table behind the rally list. It knows which rows are really in view; ScrollViewReader works
/// from guessed row heights and lands a row or two short in a long list.
@MainActor enum RallyTable {
    private static weak var table: NSTableView?
    private static func find() -> NSTableView? {
        if let t = table, t.window != nil { return t }
        func dig(_ v: NSView) -> NSTableView? {
            if let t = v as? NSTableView { return t }
            for s in v.subviews { if let t = dig(s) { return t } }
            return nil
        }
        table = NSApp.windows.first { $0.title == AppState.mainTitle }?.contentView.flatMap(dig)
        return table
    }

    /// Scrolls row `i` into view if it is not, centered or with one row to spare. False when the table was not found.
    static func show(row i: Int, center: Bool, again: Bool = true) -> Bool {
        guard let t = find(), i >= 0, i < t.numberOfRows else { return false }
        let row = t.rect(ofRow: i), seen = t.visibleRect
        if seen.contains(row) { return true }
        let margin = center ? max(0, (seen.height - row.height) / 2) : row.height
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2; ctx.allowsImplicitAnimation = true
            t.scrollToVisible(row.insetBy(dx: 0, dy: -margin))
        }
        // Rows far away are placed from an estimate: look once more when the scroll has settled.
        if again { DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { _ = show(row: i, center: false, again: false) } }
        return true
    }
}

struct RallyRow: View {
    @EnvironmentObject var state: AppState
    @Environment(\.openWindow) private var openWindow
    let rally: Rally
    let number: Int
    let selected: Bool

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Text("\(number)").monospacedDigit().foregroundStyle(.secondary).frame(width: 30, alignment: .trailing)
                Text(clock(rally.start)).monospacedDigit()
                Text(String(format: "%.0fs", rally.duration)).monospacedDigit().foregroundStyle(.secondary)
                if state.momentsActive {
                    Text("\(state.momentCount(rally.id)) of \(rally.touchCount)").foregroundStyle(.secondary)
                        .help("Matching touches out of all touches in this rally")
                } else if rally.touchCount > 0 {
                    Text("\(rally.touchCount) \(rally.touchCount == 1 ? "touch" : "touches")").foregroundStyle(.secondary).layoutPriority(-1)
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
                        .help("Estimated score in this set after this rally: near court - far court. Bold: the side that won the rally.")
                        .accessibilityLabel("Score \(line.near) to \(line.far), near court first")
                    }
                }
                if !rally.whistled {
                    Text("no whistle").font(.caption2).foregroundStyle(.orange).lineLimit(1).fixedSize()
                        .help("No referee whistle was heard around this one. It may be warm-up or ball handling.")
                        .accessibilityLabel("No whistle heard")
                }
            }
            .lineLimit(1)
            .opacity(rally.keep ? 1 : 0.45)
            Spacer(minLength: 0)
            if selected {
                Menu { menu } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help("More for this rally").accessibilityLabel("More for this rally")
            }
            Button { state.toggleStar(rally.id) } label: {
                Image(systemName: rally.starred ? "star.fill" : "star").foregroundStyle(rally.starred ? .yellow : .secondary)
                    .frame(width: 20, height: 20).contentShape(Rectangle())
            }.buttonStyle(.plain).help(rally.starred ? "Starred as a highlight. Click to unstar (S)" : "Star as a highlight (S)")
                .accessibilityLabel(rally.starred ? "Unstar" : "Star")
            Button { state.toggleKeep(rally.id) } label: {
                Image(systemName: rally.keep ? "minus.circle" : "plus.circle").foregroundStyle(rally.keep ? Color.secondary : Color.accentColor)
                    .frame(width: 20, height: 20).contentShape(Rectangle())
            }.buttonStyle(.plain).help(rally.keep ? "Leave this rally out of your video (X)" : "Left out. Click to put this rally back in your video (X)")
                .accessibilityLabel(rally.keep ? "Leave out" : "Put back")
        }
        .padding(.vertical, 1)
        .contextMenu { menu }
    }

    @ViewBuilder private var menu: some View {
        Button(rally.starred ? "Unstar" : "Star as a Highlight") { state.toggleStar(rally.id) }
        Button(rally.keep ? "Leave Out of the Video" : "Put Back in the Video") { state.toggleKeep(rally.id) }
        Button("Review Its Touches...") { state.player.pause(); state.reviewRequest = rally.id; openWindow(id: "review") }.disabled(!rally.keep)
        Divider()
        Button(state.scores[rally.id]?.startsSet == true ? "Not the Start of a Set" : "A New Set Starts Here") { state.toggleSetStart(rally.id) }
            .disabled(!rally.keep)
    }
}

/// The selected rally's touches in order. Click one to jump to it; fix it from "Edit Touches" or with a right-click.
struct TouchPanel: View {
    @EnvironmentObject var state: AppState
    let rally: Rally?

    var body: some View {
        let touches = rally?.touches ?? []
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(rally.map { "Touches of rally \(state.number($0))" } ?? "Touches").font(.headline)
                if let rally, rally.touches != nil {
                    Text(rally.touchesChecked == true ? "reviewed" : rally.touchesEdited == true ? "edited" : "estimated")
                        .font(.caption).foregroundStyle(.secondary)
                        .help("Named from the ball's path and the usual pass, set, attack order. Expect some mistakes.")
                }
                Spacer()
                Text("near court").font(.caption).foregroundStyle(SideColor.near).help("Blue: played on the court closer to the camera")
                Text("far court").font(.caption).foregroundStyle(SideColor.far).help("Orange: played on the court beyond the net")
            }
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    if rally == nil { Text("Select a rally to see its touches.").foregroundStyle(.secondary) }
                    else if touches.isEmpty { Text("No touches found in this rally.").foregroundStyle(.secondary) }
                    ForEach(Array(touches.enumerated()), id: \.offset) { i, touch in
                        chip(i, touch)
                    }
                }.frame(height: 24)
            }
            .scrollIndicators(.never)
            HStack(spacing: 6) {
                Menu("Edit Touches") {
                    Menu("Add Touch Here") {
                        ForEach(AppState.touchNames, id: \.self) { name in Button(AppState.touchLabel(name)) { state.addTouchHere(name) } }
                    }
                    if !touches.isEmpty { Divider() }
                    ForEach(Array(touches.enumerated()), id: \.offset) { i, touch in
                        Menu("\(i + 1). \(AppState.touchLabel(touch.action)) at \(clock(touch.t))") { edits(i, touch) }
                    }
                    Divider()
                    Button("Reset Touches...") { state.resetTouches() }.disabled(rally?.touchesLocked != true)
                }
                .fixedSize().help("Add a touch the app missed (pause on it first), fix or delete one, or go back to the automatic touches.")
                Toggle("Reviewed", isOn: Binding(get: { rally?.touchesChecked == true }, set: { state.setTouchesChecked($0) }))
                    .toggleStyle(.checkbox).fixedSize()
                    .help("Tick when every touch of this rally is right. RallyCut then never changes them. Not needed for exporting.")
                Spacer(minLength: 0)
                ReviewButton(title: "Open Review Window...").fixedSize().help("Open the review window: frame stepping, slow motion and one key per touch (Cmd-R)")
            }
            .controlSize(.small)
            .disabled(rally == nil || rally?.touches == nil)
            Text("Optional: click a touch to play it, right-click to fix it." + (state.checkedCount > 0 ? " \(state.checkedCount) \(state.checkedCount == 1 ? "rally" : "rallies") reviewed." : ""))
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    @ViewBuilder private func chip(_ i: Int, _ touch: Touch) -> some View {
        let dim = state.momentsActive && !(state.action.matches(touch.action) && state.court.matches(touch.near, firstNear: state.firstIsNear(rally?.id)))
        let color = touch.near.map { $0 ? SideColor.near : SideColor.far } ?? Color.primary
        Group {
            if touch.action == "floor" {
                // Where the ball came down: the end of the rally, not a touch (and not counted as one).
                Button { state.playTouch(touch, in: rally) } label: {
                    Label(AppState.touchLabel(touch.action), systemImage: "arrow.down.to.line").font(.callout.italic()).foregroundStyle(color)
                }.buttonStyle(.plain).padding(.leading, 4).help("The ball came down here. This ends the rally and is not counted as a touch.")
            } else {
                Button { state.playTouch(touch, in: rally) } label: { Text(AppState.touchLabel(touch.action)).foregroundStyle(color) }
                    .controlSize(.small)
            }
        }
        .opacity(dim ? 0.5 : 1)
        .contextMenu { edits(i, touch) }
    }

    /// Everything that can be done to one touch.
    @ViewBuilder private func edits(_ i: Int, _ touch: Touch) -> some View {
        ForEach(AppState.touchNames, id: \.self) { name in
            Toggle(AppState.touchLabel(name), isOn: Binding(get: { name == touch.action }, set: { if $0 { state.renameTouch(i, to: name, was: touch, in: rally?.id) } }))
        }
        Divider()
        Toggle("Near Court", isOn: Binding(get: { touch.near == true }, set: { if $0 { state.setTouchCourt(i, near: true, was: touch, in: rally?.id) } }))
        Toggle("Far Court", isOn: Binding(get: { touch.near == false }, set: { if $0 { state.setTouchCourt(i, near: false, was: touch, in: rally?.id) } }))
        Divider()
        Button("Show the Exact Moment") { state.player.pause(); state.seek(touch.t) }
        Button("Move to Where the Video Is Now") { state.moveTouchHere(i, was: touch, in: rally?.id) }
        Button("Delete") { state.deleteTouch(i, was: touch, in: rally?.id) }
    }
}

/// Estimated totals per set: points, attacks and blocks for each team. A number is colored by the
/// court its team was on in that set, the same colors as the touches.
struct SetTable: View {
    @EnvironmentObject var state: AppState
    let sets: [SetSummary]
    @Binding var match: MatchInfo
    @AppStorage("showScore") private var open = true
    @FocusState private var field: Int?

    var body: some View {
        DisclosureGroup(isExpanded: $open) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    Image(systemName: "pencil").foregroundStyle(.secondary)
                    TextField("Near team", text: $match.first).frame(maxWidth: 120).focused($field, equals: 1)
                    Text("-").foregroundStyle(.secondary)
                    TextField("Far team", text: $match.second).frame(maxWidth: 120).focused($field, equals: 2)
                }
                .textFieldStyle(.roundedBorder).controlSize(.small)
                .onSubmit { field = nil }
                .help("Type the team names. The left one is the team on the near court (closer to the camera) in set 1.")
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
                        GridRow {
                            Text("Sets won")
                            HStack(spacing: 2) { Text("\(won.0)"); Text("-").foregroundStyle(.secondary); Text("\(won.1)") }.fontWeight(.semibold)
                        }
                    }
                }
                .monospacedDigit()
                (Text("Left number: \(match.first.isEmpty ? "near team in set 1" : match.first). ").foregroundStyle(.secondary)
                    + Text("Blue").foregroundStyle(SideColor.near) + Text(" = on the near court, ").foregroundStyle(.secondary)
                    + Text("orange").foregroundStyle(SideColor.far) + Text(" = on the far court.").foregroundStyle(.secondary))
                    .font(.caption).fixedSize(horizontal: false, vertical: true)
                Toggle("Teams change courts after every set", isOn: $match.switchEnds).toggleStyle(.checkbox).controlSize(.small)
                Text("Score off? Mark where a set starts from a rally's ... menu.")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    .help("Select the first rally of a set, open its ... menu (or right-click it) and choose A New Set Starts Here.")
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
        } label: {
            HStack {
                Text("Estimated score").font(.headline)
                    .help("Worked out from who serves next, so a missed rally or a misread serve shifts the count.")
                Spacer()
                if !open { Text(sets.map { s in let n = match.firstIsNear(set: s.number); return "\(n ? s.points.near : s.points.far)-\(n ? s.points.far : s.points.near)" }.joined(separator: ", ")).foregroundStyle(.secondary).monospacedDigit().lineLimit(1) }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .onChange(of: field) { _, f in state.typing = f != nil }
        .onDisappear { state.typing = false }
    }

    /// Sets won by the first and the second team, counting only sets that look finished.
    private var won: (Int, Int) {
        sets.reduce(into: (0, 0)) { acc, s in
            guard s.points.near != s.points.far, max(s.points.near, s.points.far) >= 15 else { return }
            if (s.points.near > s.points.far) == match.firstIsNear(set: s.number) { acc.0 += 1 } else { acc.1 += 1 }
        }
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
    let rally: Rally?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(rally.map { "Trim rally \(state.number($0))" } ?? "Trim").font(.headline)
            row("Start", rally.map { clock($0.start) } ?? "-", { state.nudge(start: -1) }, { state.nudge(start: 1) }, "Start Here", "Start the rally where the video is now  ([)") { state.setStartHere() }
            row("End", rally.map { clock($0.end) } ?? "-", { state.nudge(end: -1) }, { state.nudge(end: 1) }, "End Here", "End the rally where the video is now  (])") { state.setEndHere() }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .disabled(rally == nil)
    }

    private func row(_ label: String, _ value: String, _ minus: @escaping () -> Void, _ plus: @escaping () -> Void,
                     _ hereTitle: String, _ hereHelp: String, _ here: @escaping () -> Void) -> some View {
        HStack(spacing: 6) {
            Text(label).frame(width: 36, alignment: .leading)
            Text(value).monospacedDigit().frame(width: 58, alignment: .leading)
            Button("-1s", action: minus).help("\(label) 1 second earlier")
            Button("+1s", action: plus).help("\(label) 1 second later")
            Spacer(minLength: 0)
            Button(hereTitle, action: here).fixedSize().help(hereHelp)
        }
        .controlSize(.small)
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
            if env["RALLYCUT_TRIM_TEST"] != nil { state.player.pause(); state.nudge(end: 1); state.toggleKeep(); state.toggleKeep(); print("TRIM done") }
            if env["RALLYCUT_MOVE_TEST"] != nil, let ts = state.selected?.touches, let i = ts.firstIndex(where: { $0.near == true && $0.action != "floor" }) {
                // Move a near-court touch a fifth of a second: its player picture must follow, on disk too.
                state.player.pause(); state.seek(ts[i].t + 0.2); state.moveTouchHere(i)
                print("MOVE", ts[i].t, "->", state.selected?.touches?.map(\.t).min { abs($0 - ts[i].t - 0.2) < abs($1 - ts[i].t - 0.2) } ?? -1)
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
        ("1080p, 60 frames per second if you can", "30 works. A block follows an attack by 2 to 7 frames at 30 frames per second, which is why blocks are often missed; more frames should help."),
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

/// File > Open Video. The main window is brought back first if it was closed, so the video that is
/// opened has somewhere to show.
struct OpenVideoButton: View {
    @ObservedObject var state: AppState
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Open Video...") { openWindow(id: "main"); state.openPanel() }.keyboardShortcut("o")
    }
}
