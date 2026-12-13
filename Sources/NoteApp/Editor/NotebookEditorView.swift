#if canImport(UIKit)
import InkBridge
import NoteKit
import SwiftUI

/// Loads a notebook and shows the editor (or why it could not be opened).
struct NotebookEditorHost: View {
    let document: OpenDocument
    var role: PaneRole = .single
    @EnvironmentObject private var app: AppModel
    @State private var model: EditorModel?
    @State private var failure: String?

    var body: some View {
        Group {
            if let model {
                NotebookEditorView(model: model, role: role)
            } else if let failure {
                VStack(spacing: 16) {
                    Image(systemName: "exclamationmark.triangle").font(.system(size: 40)).foregroundStyle(NoteTheme.conflict)
                    Text(failure).font(NoteTheme.Fonts.body).multilineTextAlignment(.center)
                    Button(role.closesWorkspace ? "라이브러리로 돌아가기" : "닫기") { app.closeDocument(document.id) }
                        .buttonStyle(PrimaryButtonStyle())
                }
                .padding(40)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(NoteTheme.background)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity).background(NoteTheme.desk)
            }
        }
        .task {
            guard model == nil, failure == nil else { return }
            do {
                // The workspace keeps the editor while the notebook moves between panes and windows.
                model = try app.sessions.editor(for: document, app: app)
            } catch {
                failure = "노트를 열 수 없습니다.\n\(error.localizedDescription)"
            }
        }
    }
}

struct NotebookEditorView: View {
    @ObservedObject var model: EditorModel
    var role: PaneRole = .single
    @EnvironmentObject private var app: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.floatingWindowMover) private var floatingMover
    @State private var showPenSettings = false
    @State private var showPanel = false
    @State private var showPaper = false
    @State private var renaming = false
    @State private var newTitle = ""
    @State private var shareItem: ShareItem?
    @State private var toolRowWidth: CGFloat = 0
    /// Pages waiting for a title before they become a new notebook.
    @State private var extracting: Set<UUID>?
    @State private var extractTitle = ""
    @State private var madeNotebook: LibraryRef?
    /// Full screen: the top bar, tool row, page list and overlays are hidden; only the page remains.
    @State private var menusHidden = false
    /// Narrow (half of the split screen, a floating window): fewer buttons in the top bar.
    @State private var compact: Bool?

    private var isCompact: Bool { compact ?? false }

    var body: some View {
        VStack(spacing: 0) {
            if !menusHidden {
                Group {
                    if role == .floating {
                        FloatingHeader(documentID: model.documentID, title: model.title, symbol: "book.closed",
                                       hideMenus: { setMenusHidden(true) }) {
                            IconButton(systemName: "arrow.uturn.backward", label: "실행 취소", isEnabled: model.canUndo) {
                                model.undo()
                            }
                            IconButton(systemName: "arrow.uturn.forward", label: "다시 실행", isEnabled: model.canRedo) {
                                model.redo()
                            }
                        }
                    } else {
                        topBar
                    }
                }
                .transition(.move(edge: .top).combined(with: .opacity))
                toolRow
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            HStack(spacing: 0) {
                if model.showsSidebar && !menusHidden && role != .floating {
                    PageSidebar(model: model) { selection in
                        extractTitle = model.suggestedTitle(for: selection)
                        extracting = selection
                    }
                        .frame(width: 132)
                        .transition(.move(edge: .leading))
                }
                ZStack(alignment: .bottom) {
                    CanvasView(model: model, settings: app.settings)
                        .ignoresSafeArea(edges: hidesSystemBars ? .all : .bottom)
                    if menusHidden {
                        showMenusButton
                        if role == .floating { floatingGrabBar }
                    } else {
                        bottomOverlay
                    }
                    if model.toolWheel != nil {
                        ToolWheel(model: model) {
                            // The popover hangs from the pen button in the tool row: bring the menus back
                            // first, and let the tool row show the pen button before presenting it.
                            if menusHidden {
                                setMenusHidden(false)
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { showPenSettings = true }
                            } else {
                                DispatchQueue.main.async { showPenSettings = true }
                            }
                        }
                    }
                }
                .animation(.spring(response: 0.12, dampingFraction: 0.9), value: model.toolWheel != nil)
            }
        }
        .background(NoteTheme.desk)
        .animation(.easeInOut(duration: 0.2), value: model.showsSidebar)
        .sheet(isPresented: $showPanel) { EditorPanel(model: model) }
        .sheet(isPresented: $showPaper) { PaperSheet(model: model) }
        .sheet(item: $shareItem) { item in ShareSheet(items: [item.url]) }
        .alert("노트 이름", isPresented: $renaming) {
            TextField("제목", text: $newTitle)
            Button("취소", role: .cancel) {}
            Button("변경") { model.rename(newTitle) }
        }
        .alert("선택한 \(extracting?.count ?? 0)쪽으로 새 노트 만들기",
               isPresented: Binding(get: { extracting != nil }, set: { if !$0 { extracting = nil } })) {
            TextField("제목", text: $extractTitle)
            Button("취소", role: .cancel) {}
            Button("만들기") {
                if let selection = extracting { madeNotebook = model.makeNotebook(from: selection, title: extractTitle) }
            }
        } message: {
            Text("필기 · 이미지 · 텍스트 · PDF 배경을 그대로 옮긴 새 노트를 이 노트와 같은 폴더에 만듭니다. 이 노트는 바뀌지 않습니다.")
        }
        .alert("새 노트를 만들었습니다",
               isPresented: Binding(get: { madeNotebook != nil }, set: { if !$0 { madeNotebook = nil } })) {
            Button("계속 편집", role: .cancel) {}
            Button("새 노트 열기") {
                if let ref = madeNotebook { model.closeAndOpen(ref) }
            }
        } message: {
            Text(madeNotebook.map { FileNaming.split(RemotePath.name($0.path)).base } ?? "")
        }
        .alert("오류", isPresented: Binding(get: { model.lastError != nil }, set: { if !$0 { model.lastError = nil } })) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(model.lastError ?? "")
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { model.save() }
        }
        .onGeometryChange(for: Bool.self) { $0.size.width < 640 } action: { narrow in
            // Becoming narrow hides the page list once; the button brings it back.
            if narrow && compact != true { model.showsSidebar = false }
            compact = narrow
        }
        .statusBarHidden(hidesSystemBars)
        .persistentSystemOverlays(hidesSystemBars ? .hidden : .automatic)
    }

    // MARK: Full screen (menus hidden)

    /// Alone on the screen, hiding the menus also hides the status bar and home indicator.
    /// Half of the split screen or a floating window only hides its own menus.
    private var hidesSystemBars: Bool { menusHidden && role == .single }

    private func setMenusHidden(_ hidden: Bool) {
        if hidden { showPenSettings = false }
        withAnimation(.easeInOut(duration: 0.22)) { menusHidden = hidden }
    }

    /// The one control left in full screen: a small, faint button in the top-right corner.
    private var showMenusButton: some View {
        Button {
            setMenusHidden(false)
        } label: {
            Image(systemName: "arrow.down.right.and.arrow.up.left")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .background(Color.black.opacity(0.28), in: Circle())
                .frame(width: NoteTheme.minTouch, height: NoteTheme.minTouch)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverHighlight(scale: 1.1)
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .transition(.opacity)
        .accessibilityLabel("메뉴 보이기")
    }

    /// A floating window without its title bar: a short grey bar in the middle of the top edge
    /// (like a floating app on Android) moves the window. The touch area is a little larger than
    /// the bar but small enough to leave the page free for writing.
    private var floatingGrabBar: some View {
        Capsule()
            .fill(Color(white: 0.6))
            .frame(width: 44, height: 5)
            .frame(width: 96, height: 24)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .named(WorkspaceView.space))
                    .onChanged { floatingMover?.changed($0.translation) }
                    .onEnded { floatingMover?.ended($0.translation) }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .transition(.opacity)
            .accessibilityElement()
            .accessibilityLabel("창 옮기기")
            .accessibilityHint("끌어서 창을 옮깁니다")
    }

    // MARK: Top bar (design: 52 pt, white)

    private var syncPill: some View {
        let style = syncPillStyle()
        return StatusPill(text: style.text, foreground: style.foreground, background: style.background,
                          symbol: style.symbol)
    }

    private func syncPillStyle() -> (text: String, foreground: Color, background: Color, symbol: String) {
        guard let id = model.ref.source.accountID, let account = app.account(id) else {
            return ("이 iPad", NoteTheme.textSecondary, NoteTheme.fieldFill, "ipad")
        }
        let status = app.status(id)
        if case .error = status.phase {
            return (account.name, NoteTheme.danger, NoteTheme.dangerSoft, "exclamationmark")
        }
        if status.isSyncing {
            return (account.name, NoteTheme.accent, NoteTheme.accentSoft, "arrow.triangle.2.circlepath")
        }
        return (account.name, NoteTheme.synced, NoteTheme.syncedSoft, "checkmark")
    }

    private var topBar: some View {
        HStack(spacing: 4) {
            if role.closesWorkspace {
                Button {
                    app.closeWorkspace()
                } label: {
                    HStack(spacing: 2) {
                        Image(systemName: "chevron.left").font(.system(size: 18, weight: .semibold))
                        if !isCompact {
                            Text("라이브러리").font(.system(size: 15, weight: .medium)).fixedSize()
                        }
                    }
                    .foregroundStyle(NoteTheme.accent)
                    .frame(height: NoteTheme.minTouch)
                    .padding(.trailing, 6)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(app.openDocumentCount > 1 ? "모두 닫고 라이브러리로" : "라이브러리")
            } else {
                IconButton(systemName: "xmark", label: "이 창 닫기") { app.closeDocument(model.documentID) }
            }
            IconButton(systemName: "sidebar.left", label: "페이지 목록", isOn: model.showsSidebar) {
                model.showsSidebar.toggle()
            }
            WindowMenu(documentID: model.documentID, role: role)
            if !isCompact {
                IconButton(systemName: model.currentPage.bookmarked ? "bookmark.fill" : "bookmark", label: "책갈피",
                           isOn: model.currentPage.bookmarked) {
                    model.toggleBookmark(at: model.currentPageIndex)
                }
                IconButton(systemName: "magnifyingglass", label: "검색과 목차") { showPanel = true }
                IconButton(systemName: "arrow.up.left.and.arrow.down.right", label: "메뉴 숨기기") { setMenusHidden(true) }
            }

            Spacer(minLength: 8)
            Button {
                newTitle = model.title
                renaming = true
            } label: {
                Text(model.title).font(.system(size: 16, weight: .semibold)).lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(NoteTheme.textPrimary)
            }
            .buttonStyle(.plain)
            if !isCompact { syncPill }
            Spacer(minLength: 8)

            IconButton(systemName: "arrow.uturn.backward", label: "실행 취소", isEnabled: model.canUndo) { model.undo() }
            IconButton(systemName: "arrow.uturn.forward", label: "다시 실행", isEnabled: model.canRedo) { model.redo() }
            Menu {
                Button { model.addPage(after: model.currentPageIndex) } label: { Label("뒤에 페이지 추가", systemImage: "plus") }
                Button { model.insertPage(before: model.currentPageIndex) } label: {
                    Label("앞에 페이지 추가", systemImage: "arrow.up.doc")
                }
                Button { model.duplicatePage(at: model.currentPageIndex) } label: {
                    Label("현재 페이지 복제", systemImage: "plus.square.on.square")
                }
                Button { showPaper = true } label: { Label("종이 바꾸기", systemImage: "doc.text") }
                Divider()
                Button { model.beginPageSelection() } label: {
                    Label("페이지를 골라 새 노트로", systemImage: "doc.on.doc")
                }
            } label: {
                Image(systemName: "doc.badge.plus").font(.system(size: 20))
                    .frame(width: NoteTheme.minTouch, height: NoteTheme.minTouch)
                    .foregroundStyle(NoteTheme.iconMuted)
            }
            .accessibilityLabel("페이지 추가")
            if !isCompact {
                Menu {
                    exportItems
                } label: {
                    Image(systemName: "square.and.arrow.up").font(.system(size: 20))
                        .frame(width: NoteTheme.minTouch, height: NoteTheme.minTouch)
                        .foregroundStyle(NoteTheme.iconMuted)
                }
                .accessibilityLabel("내보내기")
            }
            Menu {
                if isCompact {
                    Button { model.toggleBookmark(at: model.currentPageIndex) } label: {
                        Label(model.currentPage.bookmarked ? "책갈피 해제" : "책갈피",
                              systemImage: model.currentPage.bookmarked ? "bookmark.slash" : "bookmark")
                    }
                    Button { showPanel = true } label: { Label("검색과 목차", systemImage: "magnifyingglass") }
                    Menu {
                        exportItems
                    } label: { Label("내보내기", systemImage: "square.and.arrow.up") }
                    Divider()
                }
                Button { newTitle = model.title; renaming = true } label: { Label("이름 변경", systemImage: "pencil") }
                Menu("표지") {
                    Button("표지 없음") { model.setCover(nil) }
                    ForEach(CoverStyle.palette, id: \.self) { hex in
                        Button(hex) { model.setCover(hex) }
                    }
                }
                if app.strokeClipboard != nil {
                    Button {
                        model.tools.select(.lasso)
                        NotificationCenter.default.post(name: .canvasPaste, object: model)
                    } label: { Label("붙여넣기", systemImage: "doc.on.clipboard") }
                }
                Button { setMenusHidden(true) } label: {
                    Label(role == .single ? "메뉴 숨기기 (전체 화면)" : "메뉴 숨기기",
                          systemImage: "arrow.up.left.and.arrow.down.right")
                }
                Toggle(isOn: Binding(get: { app.settings.pageLayout == .horizontal },
                                     set: { app.settings.pageLayout = $0 ? .horizontal : .vertical })) {
                    Label("옆으로 넘기기", systemImage: "book.pages")
                }
                Toggle(isOn: Binding(get: { !app.settings.pencilOnly }, set: { app.settings.pencilOnly = !$0 })) {
                    Label("손가락으로 그리기", systemImage: "hand.draw")
                }
                Toggle(isOn: $app.settings.tapGesturesUndo) {
                    Label("두 손가락 탭으로 실행 취소", systemImage: "hand.tap")
                }
                Toggle(isOn: $app.settings.scribbleToErase) {
                    Label("낙서로 지우기", systemImage: "scribble")
                }
            } label: {
                Image(systemName: "ellipsis.circle").font(.system(size: 20))
                    .frame(width: NoteTheme.minTouch, height: NoteTheme.minTouch)
                    .foregroundStyle(NoteTheme.iconMuted)
            }
            .accessibilityLabel("더 보기")
        }
        .padding(.horizontal, 10)
        .frame(height: 52)
        .background(NoteTheme.surface)
        .overlay(alignment: .bottom) { Rectangle().fill(NoteTheme.separator).frame(height: 1) }
    }

    @ViewBuilder
    private var exportItems: some View {
        Button {
            do { shareItem = ShareItem(url: try model.exportPDF()) } catch { model.lastError = error.localizedDescription }
        } label: { Label("PDF로 내보내기", systemImage: "doc.richtext") }
        Button {
            if let url = model.exportPageImage(model.currentPageIndex) { shareItem = ShareItem(url: url) }
        } label: { Label("현재 페이지를 이미지로", systemImage: "photo") }
        Button {
            exportPDFToLibrary()
        } label: { Label(model.ref.source.accountID != nil ? "NAS 폴더에 PDF 저장" : "노트 옆에 PDF 저장",
                         systemImage: "externaldrive") }
    }

    private func exportPDFToLibrary() {
        do {
            let url = try model.exportPDF()
            let folder = RemotePath.parent(model.ref.path)
            let lib = app.library(model.ref.source)
            let name = FileNaming.split(RemotePath.name(model.ref.path)).base + ".pdf"
            let target = lib.url(for: RemotePath.join(folder, name))
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.copyItem(at: url, to: target)
            app.refreshLibrary()
            app.localChange(in: model.ref.source)
        } catch {
            model.lastError = error.localizedDescription
        }
    }

    // MARK: Tool row (design: 56 pt)

    private var toolRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            toolRowContent
                .padding(.horizontal, 12)
                .frame(minWidth: toolRowWidth, minHeight: 56, alignment: .leading)
        }
        .frame(height: 56)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { toolRowWidth = $0 }
        .background(NoteTheme.surface)
        .overlay(alignment: .bottom) { Rectangle().fill(NoteTheme.separator).frame(height: 1) }
        .shadow(color: .black.opacity(0.04), radius: 4, y: 2)
    }

    private var toolRowContent: some View {
        HStack(spacing: 4) {
            ForEach(EditorTool.allCases) { tool in
                IconButton(systemName: tool.symbol, label: tool.label, isOn: model.tools.tool == tool, size: 21) {
                    if model.tools.tool == tool, tool.inks || tool == .eraser {
                        showPenSettings = true
                    } else {
                        model.tools.select(tool)
                    }
                }
            }
            divider
            toolOptions
            Spacer(minLength: 8)
            if model.tools.tool.inks || model.tools.tool == .eraser {
                Button {
                    showPenSettings = true
                } label: {
                    HStack(spacing: 6) {
                        Text(penSummary).font(.system(size: 13)).foregroundStyle(NoteTheme.iconMuted)
                        Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(NoteTheme.iconMuted)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 36)
                    .background(NoteTheme.surface, in: RoundedRectangle(cornerRadius: NoteTheme.Radius.control))
                    .overlay(RoundedRectangle(cornerRadius: NoteTheme.Radius.control).stroke(NoteTheme.controlBorder))
                }
                .buttonStyle(.plain)
                .hoverHighlight(RoundedRectangle(cornerRadius: NoteTheme.Radius.control), scale: 1.03)
                .popover(isPresented: $showPenSettings) {
                    PenSettingsView(model: model).frame(width: 340)
                }
            }
        }
    }

    private var divider: some View {
        Rectangle().fill(NoteTheme.separator).frame(width: 1, height: 28).padding(.horizontal, 8)
    }

    private var penSummary: String {
        switch model.tools.tool {
        case .highlighter: return "형광펜 · \(String(format: "%.0f", model.tools.highlighterWidth))pt"
        case .eraser:
            return model.tools.eraserMode == .precise ? "정밀 지우개" : "획 지우개"
        default:
            return "\(model.tools.penKind.label) · \(String(format: "%.1f", model.tools.penWidth / 72 * 25.4))mm"
        }
    }

    @ViewBuilder
    private var toolOptions: some View {
        switch model.tools.tool {
        case .pen, .highlighter, .text:
            colorSwatches
            if model.tools.tool != .text {
                divider
                widthPresets
            }
        case .eraser:
            Picker("지우개", selection: $model.tools.eraserMode) {
                Text("정밀").tag(EraserMode.precise)
                Text("획 전체").tag(EraserMode.stroke)
            }
            .pickerStyle(.segmented)
            .frame(width: 150)
            Toggle("형광펜만", isOn: $model.tools.eraseHighlighterOnly)
                .toggleStyle(.button)
                .font(.system(size: 13))
        case .lasso:
            hint("둘러서 선택 · 끌어서 이동 · 모서리로 크기 조절")
        case .image:
            hint("이미지를 넣을 곳을 탭하세요")
        case .laser:
            hint("발표할 때 가리키기 · 저장되지 않습니다")
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.system(size: 13)).foregroundStyle(NoteTheme.textSecondary).lineLimit(1)
    }

    private var colorSwatches: some View {
        let palette = model.tools.tool == .highlighter ? NoteTheme.highlighterColors : NoteTheme.penColors
        let colors = Array((palette + model.tools.customColors.prefix(2)).prefix(6))
        return HStack(spacing: 6) {
            ForEach(colors, id: \.self) { hex in
                let selected = model.tools.activeColor.uppercased() == hex.uppercased()
                Button {
                    model.tools.setColor(hex)
                } label: {
                    Circle().fill(Color(hex: hex))
                        .padding(3)
                        .frame(width: 36, height: 36)
                        .overlay(Circle().stroke(selected ? NoteTheme.accent : Color.clear, lineWidth: 2))
                        .overlay(Circle().stroke(NoteTheme.controlBorder.opacity(hex == "#FFFFFF" ? 1 : 0)))
                }
                .buttonStyle(.plain)
                .hoverHighlight(scale: 1.15)
                .accessibilityLabel("색 \(hex)")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            ColorPicker("색 더 보기", selection: Binding(get: { Color(hex: model.tools.activeColor) }, set: { color in
                let hex = UIColor(color).hexString
                model.tools.setColor(hex)
                model.tools.rememberCustomColor(hex)
            }), supportsOpacity: false)
            .labelsHidden()
            .frame(width: 36, height: 36)
            .hoverHighlight(scale: 1.15)
        }
    }

    private var widthPresets: some View {
        let widths = model.tools.tool == .highlighter ? model.tools.highlighterWidths : model.tools.currentPenWidths
        let selected = model.tools.tool == .highlighter ? model.tools.highlighterWidthIndex : model.tools.penWidthIndex
        let maxWidth = widths.max() ?? 1
        return HStack(spacing: 4) {
            ForEach(Array(widths.enumerated()), id: \.offset) { index, width in
                Button {
                    if model.tools.tool == .highlighter {
                        model.tools.highlighterWidthIndex = index
                    } else {
                        model.tools.penWidthIndex = index
                    }
                } label: {
                    Capsule()
                        .fill(Color(hex: model.tools.activeColor))
                        .frame(width: 18, height: max(2, CGFloat(width / maxWidth) * 8))
                        .frame(width: 40, height: 40)
                        .background(selected == index ? NoteTheme.fieldFill : Color.clear,
                                    in: RoundedRectangle(cornerRadius: NoteTheme.Radius.control))
                }
                .buttonStyle(.plain)
                .hoverHighlight(RoundedRectangle(cornerRadius: NoteTheme.Radius.control), scale: 1.1)
                .accessibilityLabel(["얇게", "보통", "굵게"][min(index, 2)])
                .accessibilityAddTraits(selected == index ? .isSelected : [])
            }
        }
    }

    // MARK: Overlays

    private var bottomOverlay: some View {
        HStack {
            if model.tools.tool == .pen && model.tools.snapShapes && !isCompact {
                HStack(spacing: 8) {
                    Image(systemName: "square.on.circle").foregroundStyle(NoteTheme.accent)
                    Text("그리고 멈추면 도형으로 · 다른 손가락을 대면 완벽한 도형")
                        .foregroundStyle(NoteTheme.iconMuted)
                }
                .font(.system(size: 13))
                .padding(.horizontal, 12)
                .frame(height: 36)
                .background(NoteTheme.surface, in: Capsule())
                .overlay(Capsule().stroke(NoteTheme.separator))
            }
            Spacer()
            Text("\(model.currentPageIndex + 1) / \(model.pageCount)")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .frame(height: 32)
                .background(Color.black.opacity(0.75), in: Capsule())
        }
        .padding(20)
        .allowsHitTesting(false)
    }
}

extension Notification.Name {
    static let canvasPaste = Notification.Name("NoteCanvasPaste")
}

struct ShareItem: Identifiable {
    let url: URL
    var id: String { url.path }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

// MARK: - Pen settings popover

struct PenSettingsView: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                switch model.tools.tool {
                case .eraser:
                    eraserSettings
                case .highlighter:
                    highlighterSettings
                default:
                    penSettings
                }
            }
            .padding(20)
        }
        .frame(minHeight: 320)
    }

    private var penSettings: some View {
        VStack(alignment: .leading, spacing: 18) {
            SectionLabel(text: "펜 종류")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 8)], spacing: 8) {
                ForEach(BrushKind.pens, id: \.self) { kind in
                    Button {
                        model.tools.penKind = kind
                    } label: {
                        Text(kind.label)
                            .font(.system(size: 14, weight: model.tools.penKind == kind ? .semibold : .regular))
                            .frame(maxWidth: .infinity, minHeight: 40)
                            .foregroundStyle(model.tools.penKind == kind ? NoteTheme.accent : NoteTheme.textPrimary)
                            .background(model.tools.penKind == kind ? NoteTheme.accentSoft : NoteTheme.fieldFill,
                                        in: RoundedRectangle(cornerRadius: NoteTheme.Radius.control))
                    }
                    .buttonStyle(.plain)
                    .hoverHighlight(RoundedRectangle(cornerRadius: NoteTheme.Radius.control), scale: 1.04)
                }
            }
            widthSlider(value: model.tools.penWidth, range: 0.3...10) { model.tools.setWidth($0, at: model.tools.penWidthIndex) }
            pressureSettings
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("글씨 보정").font(NoteTheme.Fonts.body)
                    Spacer()
                    Text(model.tools.correction == 0 ? "끔" : "\(Int(model.tools.correction * 100))%")
                        .font(NoteTheme.Fonts.caption).foregroundStyle(NoteTheme.textSecondary)
                }
                Slider(value: $model.tools.correction, in: 0...1)
                Text("흔들린 선을 펴고 ㄱ·ㄴ·ㅁ의 모서리를 맞춥니다. 필체는 그대로 둡니다.")
                    .font(NoteTheme.Fonts.caption).foregroundStyle(NoteTheme.textSecondary)
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("손떨림 보정").font(NoteTheme.Fonts.body)
                    Spacer()
                    Text(model.tools.stabilizer == 0 ? "끔" : "\(Int(model.tools.stabilizer))ms")
                        .font(NoteTheme.Fonts.caption).foregroundStyle(NoteTheme.textSecondary)
                }
                Slider(value: $model.tools.stabilizer, in: 0...60, step: 5)
            }
            Toggle("그리고 멈추면 도형으로", isOn: $model.tools.snapShapes).font(NoteTheme.Fonts.body)
        }
    }

    /// 필압: how much the line swells with pressure, per pen kind.
    private var pressureSettings: some View {
        let p = model.tools.pressure
        let width = model.tools.penWidth
        let isStandard = p == PenPressure.standard(for: model.tools.penKind)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                SectionLabel(text: "필압")
                Spacer()
                if !isStandard {
                    Button("기본값") { model.tools.pressure = .standard(for: model.tools.penKind) }
                        .font(NoteTheme.Fonts.caption)
                        .accessibilityLabel("필압 설정을 기본값으로")
                }
            }
            PressurePreview(pressure: p, width: width, color: Color(hex: model.tools.penColor))
                .frame(height: 44)
                .accessibilityHidden(true)
            HStack {
                Text("약하게").font(NoteTheme.Fonts.caption).foregroundStyle(NoteTheme.textSecondary)
                Spacer()
                Text("세게").font(NoteTheme.Fonts.caption).foregroundStyle(NoteTheme.textSecondary)
            }
            Toggle("필압으로 굵기 조절", isOn: Binding(get: { p.enabled }, set: { model.tools.pressure.enabled = $0 }))
                .font(NoteTheme.Fonts.body)
            if p.enabled {
                pressureSlider("최소 굵기", detail: pressureDetail(p.minScale, width: width),
                               value: Binding(get: { p.minScale }, set: { model.tools.pressure.minScale = $0 }),
                               range: PenPressure.minRange)
                pressureSlider("최대 굵기", detail: pressureDetail(p.maxScale, width: width),
                               value: Binding(get: { p.maxScale }, set: { model.tools.pressure.maxScale = $0 }),
                               range: PenPressure.maxRange)
                pressureSlider("민감도", detail: "\(Int((p.sensitivity * 100).rounded()))%",
                               value: Binding(get: { p.sensitivity }, set: { model.tools.pressure.sensitivity = $0 }),
                               range: 0...1)
                Text("최소·최대 굵기는 가장 약하게, 가장 세게 눌렀을 때의 굵기입니다. 민감도를 높이면 살짝만 눌러도 굵어지고, 낮추면 꾹 눌러야 굵어집니다.")
                    .font(NoteTheme.Fonts.caption).foregroundStyle(NoteTheme.textSecondary)
            } else {
                Text("필압과 상관없이 일정한 굵기로 씁니다.")
                    .font(NoteTheme.Fonts.caption).foregroundStyle(NoteTheme.textSecondary)
            }
        }
    }

    private func pressureDetail(_ scale: Double, width: Double) -> String {
        String(format: "%d%% · %.2fmm", Int((scale * 100).rounded()), width * scale / 72 * 25.4)
    }

    private func pressureSlider(_ title: String, detail: String, value: Binding<Double>,
                                range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(NoteTheme.Fonts.body)
                Spacer()
                Text(detail).font(NoteTheme.Fonts.caption).foregroundStyle(NoteTheme.textSecondary)
            }
            Slider(value: value, in: range).accessibilityLabel(title).accessibilityValue(detail)
        }
    }

    private var highlighterSettings: some View {
        VStack(alignment: .leading, spacing: 18) {
            widthSlider(value: model.tools.highlighterWidth, range: 4...30) {
                model.tools.setWidth($0, at: model.tools.highlighterWidthIndex)
            }
            Toggle("멈추면 직선으로", isOn: $model.tools.highlighterStraight).font(NoteTheme.Fonts.body)
            Text("형광펜은 글씨 아래에 칠해져 글자가 흐려지지 않습니다.")
                .font(NoteTheme.Fonts.caption).foregroundStyle(NoteTheme.textSecondary)
        }
    }

    private var eraserSettings: some View {
        VStack(alignment: .leading, spacing: 18) {
            Picker("방식", selection: $model.tools.eraserMode) {
                Text("정밀 지우개").tag(EraserMode.precise)
                Text("획 지우개").tag(EraserMode.stroke)
            }
            .pickerStyle(.segmented)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("크기").font(NoteTheme.Fonts.body)
                    Spacer()
                    Text("\(Int(model.tools.eraserSize))pt").font(NoteTheme.Fonts.caption)
                        .foregroundStyle(NoteTheme.textSecondary)
                }
                Slider(value: $model.tools.eraserSize, in: 4...60, step: 1)
            }
            Toggle("형광펜만 지우기", isOn: $model.tools.eraseHighlighterOnly).font(NoteTheme.Fonts.body)
        }
    }

    private func widthSlider(value: Double, range: ClosedRange<Double>, set: @escaping (Double) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("굵기").font(NoteTheme.Fonts.body)
                Spacer()
                Text(String(format: "%.1fpt · %.2fmm", value, value / 72 * 25.4))
                    .font(NoteTheme.Fonts.caption).foregroundStyle(NoteTheme.textSecondary)
            }
            Slider(value: Binding(get: { value }, set: set), in: range)
        }
    }
}

// MARK: - Page sidebar

struct PageSidebar: View {
    @ObservedObject var model: EditorModel
    /// "새 노트로" in page-selection mode.
    var makeNotebook: (Set<UUID>) -> Void = { _ in }

    var body: some View {
        VStack(spacing: 0) {
            if let selection = model.pageSelection {
                selectionHeader(selection)
            }
            pageList
            if let selection = model.pageSelection {
                selectionFooter(selection)
            }
        }
        .background(NoteTheme.background)
        .overlay(alignment: .trailing) { Rectangle().fill(NoteTheme.separator).frame(width: 1) }
    }

    private func selectionHeader(_ selection: Set<UUID>) -> some View {
        VStack(spacing: 6) {
            Text(selection.isEmpty ? "페이지 선택" : "\(selection.count)쪽 선택됨")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(NoteTheme.textPrimary)
            HStack(spacing: 4) {
                Button(selection.count == model.pageCount ? "선택 해제" : "모두") { model.selectAllPages() }
                Spacer(minLength: 0)
                Button("취소") { model.pageSelection = nil }
            }
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(NoteTheme.accent)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(NoteTheme.surface)
        .overlay(alignment: .bottom) { Rectangle().fill(NoteTheme.separator).frame(height: 1) }
    }

    private func selectionFooter(_ selection: Set<UUID>) -> some View {
        Button {
            makeNotebook(selection)
        } label: {
            Label("새 노트로", systemImage: "doc.badge.plus")
                .font(.system(size: 13, weight: .semibold))
                .frame(maxWidth: .infinity, minHeight: NoteTheme.minTouch)
                .foregroundStyle(.white)
                .background(RoundedRectangle(cornerRadius: 10)
                    .fill(selection.isEmpty ? NoteTheme.textSecondary.opacity(0.4) : NoteTheme.accent))
        }
        .buttonStyle(.plain)
        .disabled(selection.isEmpty)
        .padding(8)
        .background(NoteTheme.surface)
        .overlay(alignment: .top) { Rectangle().fill(NoteTheme.separator).frame(height: 1) }
        .accessibilityLabel("선택한 페이지로 새 노트 만들기")
    }

    private var pageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 14) {
                    ForEach(Array(model.document.pages.enumerated()), id: \.element.id) { index, page in
                        thumbnail(page, index: index)
                            .id(page.id)
                    }
                    Button {
                        model.addPage(after: model.pageCount - 1)
                    } label: {
                        Image(systemName: "plus").font(.system(size: 18, weight: .semibold))
                            .frame(width: 84, height: 44)
                            .foregroundStyle(NoteTheme.textSecondary)
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(NoteTheme.controlBorder,
                                                                             style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("페이지 추가")
                }
                .padding(.vertical, 14)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: model.currentPageIndex) { _, index in
                if let id = model.document.pages[safe: index]?.id {
                    withAnimation { proxy.scrollTo(id, anchor: .center) }
                }
            }
        }
    }

    private func thumbnail(_ page: NotebookPage, index: Int) -> some View {
        let selecting = model.pageSelection != nil
        let picked = model.pageSelection?.contains(page.id) == true
        let selected = selecting ? picked : index == model.currentPageIndex
        let aspect = CGFloat(page.size.height / max(page.size.width, 1))
        _ = model.thumbnailRevision
        return VStack(spacing: 4) {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let image = model.thumbnail(for: page) {
                        Image(uiImage: image).resizable()
                    } else {
                        Rectangle().fill(Color.white)
                    }
                }
                .frame(width: 84, height: 84 * aspect)
                .clipShape(RoundedRectangle(cornerRadius: 3))
                .overlay(RoundedRectangle(cornerRadius: selected ? 4 : 3)
                    .stroke(selected ? NoteTheme.accent : NoteTheme.separator, lineWidth: selected ? 2 : 1))
                .shadow(color: selected ? NoteTheme.accentSoft : .clear, radius: 0, x: 0, y: 0)
                if page.bookmarked {
                    Image(systemName: "bookmark.fill").font(.system(size: 12)).foregroundStyle(NoteTheme.danger)
                        .padding(4)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if selecting {
                    Image(systemName: picked ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(picked ? NoteTheme.accent : NoteTheme.textSecondary)
                        .background(Circle().fill(Color.white).padding(2))
                        .padding(4)
                }
            }
            Text("\(index + 1)").font(.system(size: 12, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? NoteTheme.accent : NoteTheme.textSecondary)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if selecting { model.togglePageSelection(page.id) } else { model.go(to: index) }
        }
        .contextMenu {
            Button { model.insertPage(before: index) } label: { Label("앞에 페이지 추가", systemImage: "arrow.up.doc") }
            Button { model.addPage(after: index) } label: { Label("뒤에 페이지 추가", systemImage: "arrow.down.doc") }
            Button { model.duplicatePage(at: index) } label: { Label("복제", systemImage: "plus.square.on.square") }
            if !selecting {
                Button { model.beginPageSelection(with: index) } label: {
                    Label("선택해서 새 노트로", systemImage: "doc.on.doc")
                }
            }
            Button { model.toggleBookmark(at: index) } label: {
                Label(page.bookmarked ? "책갈피 해제" : "책갈피", systemImage: "bookmark")
            }
            if model.pageCount > 1 {
                Button(role: .destructive) { model.deletePage(at: index) } label: { Label("페이지 삭제", systemImage: "trash") }
            }
        }
        .draggable(page.id.uuidString)
        .dropDestination(for: String.self) { items, _ in
            guard let idString = items.first, let from = model.document.pages.firstIndex(where: { $0.id.uuidString == idString }),
                  from != index else { return false }
            model.movePage(from: IndexSet(integer: from), to: from < index ? index + 1 : index)
            return true
        }
        .accessibilityLabel("\(index + 1)쪽")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(selecting ? "탭하면 새 노트에 넣을 페이지로 선택하거나 해제합니다" : "")
    }
}

// MARK: - Search, outline, bookmarks

struct EditorPanel: View {
    @ObservedObject var model: EditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var tab = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Picker("", selection: $tab) {
                    Text("목차").tag(0)
                    Text("책갈피").tag(1)
                    if model.pdfKitDocument != nil { Text("PDF 검색").tag(2) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                List {
                    switch tab {
                    case 0:
                        let outline = model.outline()
                        if outline.isEmpty {
                            Text(model.pdf == nil ? "PDF로 만든 노트에서 목차를 볼 수 있습니다." : "이 PDF에는 목차가 없습니다.")
                                .foregroundStyle(NoteTheme.textSecondary)
                        }
                        ForEach(outline) { entry in
                            Button {
                                model.go(to: entry.pageIndex)
                                dismiss()
                            } label: {
                                HStack {
                                    Text(entry.title).padding(.leading, CGFloat(entry.depth) * 16)
                                    Spacer()
                                    Text("\(entry.pageIndex + 1)").foregroundStyle(NoteTheme.textSecondary)
                                }
                            }
                        }
                    case 1:
                        if model.bookmarkedIndices.isEmpty {
                            Text("책갈피한 페이지가 없습니다.").foregroundStyle(NoteTheme.textSecondary)
                        }
                        ForEach(model.bookmarkedIndices, id: \.self) { index in
                            Button("\(index + 1)쪽") {
                                model.go(to: index)
                                dismiss()
                            }
                        }
                    default:
                        ForEach(model.searchResults) { hit in
                            Button {
                                model.show(hit)
                                dismiss()
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(hit.context).lineLimit(2)
                                    Text("\(hit.pageIndex + 1)쪽").font(NoteTheme.Fonts.caption)
                                        .foregroundStyle(NoteTheme.textSecondary)
                                }
                            }
                        }
                    }
                }
                .listStyle(.plain)
            }
            .searchable(text: $query, prompt: "PDF에서 찾기")
            .onSubmit(of: .search) {
                tab = 2
                model.search(query)
            }
            .navigationTitle("탐색")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("완료") { dismiss() } }
            }
        }
    }
}

/// Change the paper of this page or the whole notebook.
struct PaperSheet: View {
    @ObservedObject var model: EditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var template: PaperTemplate = .ruled
    @State private var color: PaperColor = .white
    @State private var allPages = false

    var body: some View {
        NavigationStack {
            Form {
                Section("종이") {
                    PaperTemplateGrid(selection: $template, color: color)
                        .listRowInsets(EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12))
                }
                Section("색") {
                    Picker("종이 색", selection: $color) {
                        ForEach(PaperColor.allCases) { Text($0.displayName).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
                Section {
                    Toggle("모든 페이지에 적용", isOn: $allPages)
                }
            }
            .navigationTitle("종이 바꾸기")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("취소") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("적용") {
                        model.setPaper(PaperStyle(template: template, color: color), forAll: allPages)
                        dismiss()
                    }
                }
            }
            .onAppear {
                template = model.currentPage.paper.template
                color = model.currentPage.paper.color
            }
        }
    }
}
/// A sample line pressed harder from left to right, drawn with the current 필압 settings.
struct PressurePreview: View {
    let pressure: PenPressure
    /// Pen width in page points.
    let width: Double
    let color: Color

    var body: some View {
        Canvas { context, size in
            // Page points are shown magnified so thin pens stay readable; very thick ones are fitted.
            let thickest = max(width * max(pressure.scale(at: 1), pressure.scale(at: 0)), 0.01)
            let zoom = min(3.0, Double(size.height) / thickest)
            let steps = 48
            let inset = min(CGFloat(thickest * zoom / 2), size.height / 2)
            let span = max(size.width - inset * 2, 1)
            var top: [CGPoint] = [], bottom: [CGPoint] = []
            for i in 0...steps {
                let t = Double(i) / Double(steps)
                let half = CGFloat(max(width * pressure.scale(at: t) * zoom / 2, 0.5))
                let x = inset + span * CGFloat(t)
                let y = size.height / 2 + CGFloat(sin(t * .pi * 2)) * min(4, size.height / 8)
                top.append(CGPoint(x: x, y: y - half))
                bottom.append(CGPoint(x: x, y: y + half))
            }
            var path = Path()
            path.addLines(top + bottom.reversed())
            path.closeSubpath()
            let r0 = (bottom[0].y - top[0].y) / 2, r1 = (bottom[steps].y - top[steps].y) / 2
            path.addEllipse(in: CGRect(x: top[0].x - r0, y: top[0].y, width: r0 * 2, height: r0 * 2))
            path.addEllipse(in: CGRect(x: top[steps].x - r1, y: top[steps].y, width: r1 * 2, height: r1 * 2))
            context.fill(path, with: .color(color))
        }
        .frame(maxWidth: .infinity)
        .background(NoteTheme.fieldFill, in: RoundedRectangle(cornerRadius: NoteTheme.Radius.control))
    }
}
#endif
