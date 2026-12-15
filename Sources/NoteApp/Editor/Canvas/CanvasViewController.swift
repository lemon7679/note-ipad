#if canImport(UIKit)
import InkBridge
import NoteKit
import PhotosUI
import SwiftUI
import UIKit

/// Receives touches for the whole canvas (pages forward theirs up the responder chain).
final class CanvasContentView: UIView {
    weak var controller: CanvasViewController?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        controller?.touchesBegan(touches, event: event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        controller?.touchesMoved(touches, event: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        controller?.touchesEnded(touches, event: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        controller?.touchesCancelled(touches, event: event)
    }

    override func touchesEstimatedPropertiesUpdated(_ touches: Set<UITouch>) {
        controller?.estimatedPropertiesUpdated(touches)
    }
}

private struct Selection {
    let pageID: UUID
    var ids: [StrokeID]
    var bounds: CGRect
}

private enum Interaction {
    case idle
    /// The pencil touches the screen more lightly than the minimum input pressure: the tool
    /// starts once it presses harder. `didErase`: an erase earlier in this touch changed the page.
    case waiting(EditorTool, didErase: Bool = false)
    case drawing
    case erasing(didErase: Bool)
    case lassoing
    case movingSelection(start: CGPoint, delta: CGPoint)
    case scalingSelection(start: CGPoint, scale: CGFloat)
    case laser
    case tap(start: CGPoint)
}

/// The notebook canvas: pages stacked vertically in a zoomable scroll view.
final class CanvasViewController: UIViewController, UIScrollViewDelegate, CanvasControlling,
    UIPencilInteractionDelegate, UIEditMenuInteractionDelegate, PHPickerViewControllerDelegate {
    let model: EditorModel

    private let scrollView = UIScrollView()
    private let contentView = CanvasContentView()
    private var pageFrames: [CGRect] = []
    private var pageViews: [UUID: PageView] = [:]
    private var layoutScale: CGFloat = 1
    /// What `layoutScale` would be for an A4 page on this screen.
    private var referenceScale: CGFloat = 1
    /// Zoom limit for this notebook: 5× for A4-sized pages, more for bigger pages.
    private var maxZoom: CGFloat = CanvasViewController.baseMaxZoom
    static let baseMaxZoom: CGFloat = 5
    private var lastLayoutSize: CGSize = .zero
    /// The layout the pages were last arranged in (vertical scroll or sideways pages).
    private var layoutMode: PageLayout = .vertical
    private var horizontal: Bool { layoutMode == .horizontal }
    private var renderZoom: CGFloat = 1
    private var displayLink: CADisplayLink?
    private let builder = StrokeBuilder(kind: .ballpoint)
    private var activeTouch: UITouch?
    private var activePage: PageView?
    private var interaction: Interaction = .idle
    private var lassoPoints: [CGPoint] = []
    /// Raw samples of the stroke being drawn (page units), for 낙서로 지우기.
    private var strokePoints: [ScribbleDetector.Point] = []
    private var selection: Selection?
    private var editMenu: UIEditMenuInteraction?
    private let laserLayer = CAShapeLayer()
    private var laserPath = UIBezierPath()
    /// Where the hovering pencil will land (펜 위치 미리 보기), in `view` coordinates.
    private let cursorLayer = CAShapeLayer()
    private let haptics = UIImpactFeedbackGenerator(style: .light)
    private var pendingFocus: UUID?
    private var pendingImagePoint: (UUID, CGPoint)?
    private var twoFingerTap: UITapGestureRecognizer?
    private var threeFingerTap: UITapGestureRecognizer?

    init(model: EditorModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private var settings: AppSettings { model.app.settings }
    private var tools: ToolState { model.tools }
    private var screenScale: CGFloat { view.window?.screen.scale ?? traitCollection.displayScale }

    // MARK: View lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = NoteTheme.deskUI
        scrollView.frame = view.bounds
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrollView.delegate = self
        scrollView.minimumZoomScale = 0.5
        scrollView.maximumZoomScale = Self.baseMaxZoom
        scrollView.delaysContentTouches = false
        scrollView.canCancelContentTouches = true
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.backgroundColor = .clear
        scrollView.decelerationRate = .normal
        view.addSubview(scrollView)

        contentView.controller = self
        contentView.isMultipleTouchEnabled = true
        scrollView.addSubview(contentView)

        laserLayer.strokeColor = UIColor.systemRed.cgColor
        laserLayer.fillColor = UIColor.clear.cgColor
        laserLayer.lineWidth = 4
        laserLayer.lineCap = .round
        laserLayer.lineJoin = .round
        laserLayer.shadowColor = UIColor.systemRed.cgColor
        laserLayer.shadowOpacity = 0.9
        laserLayer.shadowRadius = 6
        laserLayer.shadowOffset = .zero
        view.layer.addSublayer(laserLayer)
        cursorLayer.lineWidth = 1
        cursorLayer.isHidden = true
        view.layer.addSublayer(cursorLayer)

        let menu = UIEditMenuInteraction(delegate: self)
        view.addInteraction(menu)
        editMenu = menu

        let pencil = UIPencilInteraction()
        pencil.delegate = self
        view.addInteraction(pencil)
        // Where the pencil hovers (iPad Pro / Air with hover): the tool wheel opens there.
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(pencilHovered(_:)))
        hover.cancelsTouchesInView = false
        view.addGestureRecognizer(hover)

        let two = UITapGestureRecognizer(target: self, action: #selector(twoFingerTapped))
        two.numberOfTouchesRequired = 2
        two.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        scrollView.addGestureRecognizer(two)
        twoFingerTap = two
        let three = UITapGestureRecognizer(target: self, action: #selector(threeFingerTapped))
        three.numberOfTouchesRequired = 3
        three.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        scrollView.addGestureRecognizer(three)
        threeFingerTap = three

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(longPressed(_:)))
        longPress.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        scrollView.addGestureRecognizer(longPress)

        model.canvas = self
        // Only this notebook's paste (another notebook may be open beside it).
        NotificationCenter.default.addObserver(self, selector: #selector(pasteRequested), name: .canvasPaste, object: model)
        applySettings()
    }

    @objc private func pasteRequested() { paste() }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        let link = CADisplayLink(target: self, selector: #selector(frameTick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        displayLink = link
        scrollToPage(model.currentPageIndex, animated: false)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        displayLink?.invalidate()
        displayLink = nil
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = scrollView.bounds.size
        // Sideways pages fit the screen height too, so a height change re-lays them out.
        if abs(size.width - lastLayoutSize.width) > 0.5
            || (horizontal && abs(size.height - lastLayoutSize.height) > 0.5) {
            let index = model.currentPageIndex
            relayout()
            scrollToPage(index, animated: false)
        }
    }

    /// Re-reads tool and settings state (called by SwiftUI on every model change).
    func applySettings() {
        let direct = NSNumber(value: UITouch.TouchType.direct.rawValue)
        let indirect = NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)
        // Pencil never scrolls. With finger drawing on, scrolling takes two fingers.
        scrollView.panGestureRecognizer.allowedTouchTypes = [direct, indirect]
        scrollView.panGestureRecognizer.minimumNumberOfTouches = settings.pencilOnly ? 1 : 2
        scrollView.pinchGestureRecognizer?.allowedTouchTypes = [direct]
        twoFingerTap?.isEnabled = settings.tapGesturesUndo
        threeFingerTap?.isEnabled = settings.tapGesturesUndo
        let tool = tools.tool
        if tool != .eraser {
            // Another tool was picked: the temporary eraser is over.
            eraserReturnTool = nil
            squeezeHolding = false
        }
        for pv in pageViews.values {
            pv.elementsInteractive = tool == .text || tool == .image || tool == .lasso
            pv.textEditingEnabled = tool == .text
        }
        if tool != .lasso { clearSelection() }
        if !settings.hoverPreview { hideCursor() }
        if settings.pageLayout != layoutMode {
            let index = model.currentPageIndex
            layoutMode = settings.pageLayout
            scrollView.alwaysBounceVertical = !horizontal
            scrollView.alwaysBounceHorizontal = horizontal
            scrollView.decelerationRate = horizontal ? .fast : .normal
            scrollView.setZoomScale(1, animated: false)
            renderZoom = 1
            for pv in pageViews.values { pv.zoomChanged(1) }
            relayout()
            scrollToPage(index, animated: false)
        }
    }

    // MARK: Layout

    private func relayout() {
        let width = scrollView.bounds.width
        guard width > 0 else { return }
        lastLayoutSize = scrollView.bounds.size
        let margin: CGFloat = width > 700 ? 40 : 12
        let maxPageWidth = CGFloat(model.document.pages.map(\.size.width).max() ?? 595)
        let contentSize: CGSize
        if horizontal {
            // One page per screen-sized slot, side by side; each page fits its slot whole.
            let height = max(scrollView.bounds.height, 1)
            let maxPageHeight = CGFloat(model.document.pages.map(\.size.height).max() ?? 842)
            layoutScale = max(min((width - margin * 2) / maxPageWidth, (height - 32) / maxPageHeight), 0.01)
            pageFrames = model.document.pages.enumerated().map { index, page in
                let w = CGFloat(page.size.width) * layoutScale, h = CGFloat(page.size.height) * layoutScale
                return CGRect(x: (CGFloat(index) * width + (width - w) / 2).rounded(), y: ((height - h) / 2).rounded(),
                              width: w.rounded(), height: h.rounded())
            }
            contentSize = CGSize(width: width * CGFloat(max(pageFrames.count, 1)), height: height)
            let a4 = PageSizePreset.a4.size
            referenceScale = min((width - margin * 2) / CGFloat(a4.width), (height - 32) / CGFloat(a4.height))
        } else {
            layoutScale = max((width - margin * 2) / maxPageWidth, 0.01)
            referenceScale = (width - margin * 2) / CGFloat(PageSizePreset.a4.size.width)
            var y: CGFloat = 24
            pageFrames = model.document.pages.map { page in
                let w = CGFloat(page.size.width) * layoutScale, h = CGFloat(page.size.height) * layoutScale
                let frame = CGRect(x: ((width - w) / 2).rounded(), y: y.rounded(), width: w.rounded(), height: h.rounded())
                y += h + 24
                return frame
            }
            contentSize = CGSize(width: width, height: y + 80)
        }
        // A big page is drawn smaller to fit the screen; let it zoom in as far (on screen) as an A4 page can.
        maxZoom = Self.baseMaxZoom * max(1, referenceScale / layoutScale)
        scrollView.maximumZoomScale = maxZoom
        let zoom = scrollView.zoomScale
        contentView.bounds = CGRect(origin: .zero, size: contentSize)
        contentView.center = CGPoint(x: contentSize.width * zoom / 2, y: contentSize.height * zoom / 2)
        scrollView.contentSize = CGSize(width: contentSize.width * zoom, height: contentSize.height * zoom)
        for (id, pv) in pageViews {
            guard let index = model.document.pageIndex(of: id) else { continue }
            pv.setPointsPerUnit(layoutScale)
            pv.frame = pageFrames[index]
        }
        centerContent()
        updateVisiblePages()
    }

    private func centerContent() {
        let size = contentView.frame.size
        let insetX = max(0, (scrollView.bounds.width - size.width) / 2)
        let insetY = horizontal ? max(0, (scrollView.bounds.height - size.height) / 2) : 0
        scrollView.contentInset = UIEdgeInsets(top: insetY, left: insetX, bottom: insetY, right: insetX)
    }

    private var currentRenderScale: CGFloat { layoutScale * renderZoom * screenScale }

    private func updateVisiblePages() {
        guard !pageFrames.isEmpty else { return }
        let visible = scrollView.convert(scrollView.bounds, to: contentView)
        let keepAlive = horizontal ? visible.insetBy(dx: -visible.width, dy: 0) : visible.insetBy(dx: 0, dy: -visible.height)
        let pages = model.document.pages
        var wanted = Set<UUID>()
        for (index, frame) in pageFrames.enumerated() where frame.intersects(keepAlive) && index < pages.count {
            let page = pages[index]
            wanted.insert(page.id)
            let pv: PageView
            if let existing = pageViews[page.id] {
                pv = existing
                if pv.frame != frame { pv.frame = frame }
            } else {
                pv = PageView(page: page, ink: model.inkPage(page.id), pdfPage: model.pdfPage(for: page),
                              package: model.package, pointsPerUnit: layoutScale)
                pv.screenScale = screenScale
                pv.frame = frame
                pv.elementsInteractive = tools.tool == .text || tools.tool == .image || tools.tool == .lasso
                pv.textEditingEnabled = tools.tool == .text
                let pageID = page.id
                pv.onElementChange = { [weak self] element in self?.model.updateElement(element, onPage: pageID) }
                pv.onElementDelete = { [weak self] id in self?.model.removeElement(id, fromPage: pageID) }
                pv.zoomChanged(renderZoom)
                contentView.addSubview(pv)
                pageViews[page.id] = pv
            }
            let part = frame.intersection(visible)
            let pageRect = part.isNull || part.isEmpty ? CGRect.null
                : CGRect(x: (part.minX - frame.minX) / layoutScale, y: (part.minY - frame.minY) / layoutScale,
                         width: part.width / layoutScale, height: part.height / layoutScale)
            pv.setVisible(pageRect, renderScale: currentRenderScale)
        }
        for (id, pv) in pageViews where !wanted.contains(id) && pv !== activePage {
            pv.removeFromSuperview()
            pageViews[id] = nil
        }
        // Current page = the one under the middle of the screen (sideways: the nearest one).
        let mid = CGPoint(x: visible.midX, y: visible.midY)
        let found = horizontal ? nearestPageIndex(toX: mid.x)
            : pageFrames.firstIndex(where: { $0.insetBy(dx: -12, dy: -12).contains(mid) })
        if let index = found, index != model.currentPageIndex {
            model.currentPageIndex = index
        }
    }

    // MARK: Frame loop

    @objc private func frameTick(_ link: CADisplayLink) {
        if case .drawing = interaction, let pv = activePage, builder.isActive {
            if builder.tick(now: CACurrentMediaTime()) { haptics.impactOccurred() }
            let dirty = builder.updateGeometry(pixelsPerUnit: Float(pv.renderScale))
            pv.updateLive(builder, dirty: dirty)
        }
        // Erased ink: redraw what changed once per frame, not once per touch event.
        if case .erasing = interaction, let pv = activePage {
            pv.invalidate(pv.ink.takeDirty())
        }
        // Tiles for scrolling and zooming render on worker threads, nearest pages first.
        let queue = TileRenderQueue.shared
        var limit = queue.width
        if case .drawing = interaction { limit = 1 }   // keep the cores for the pen while drawing
        guard queue.inFlight < limit else { return }
        let mid = scrollView.convert(CGPoint(x: scrollView.bounds.midX, y: scrollView.bounds.midY), to: contentView)
        let ordered = pageViews.values.filter(\.hasPendingWork).sorted {
            hypot($0.frame.midX - mid.x, $0.frame.midY - mid.y) < hypot($1.frame.midX - mid.x, $1.frame.midY - mid.y)
        }
        for pv in ordered {
            if queue.inFlight >= limit { break }
            pv.renderWork(limit: limit)
        }
    }

    /// Zoom levels tiles are rendered at (about 1.26× apart, ≥ the zoom): a small pinch keeps
    /// the current tiles (scaled a little) instead of re-rendering every one.
    static func renderLevel(_ zoom: CGFloat, max maxZoom: CGFloat = baseMaxZoom) -> CGFloat {
        let steps = ceil(3 * log2(max(zoom, 0.01)) - 0.05)
        return min(max(pow(2, steps / 3), 0.5), maxZoom)
    }

    // MARK: Scroll view

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { contentView }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateVisiblePages()
        if selection != nil { editMenu?.dismissMenu() }
    }

    /// The page a sideways swipe started on: a flick turns exactly one page from it.
    private var dragStartPage = 0

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        dragStartPage = model.currentPageIndex
    }

    /// Sideways pages: a swipe ends on a whole page — the next or previous one for a flick,
    /// otherwise the one that fills most of the screen. Zoomed in, the page pans freely
    /// until its edge, and a swipe past the edge turns to the neighbouring page.
    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                   targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        guard horizontal, !pageFrames.isEmpty else { return }
        let zoom = scrollView.zoomScale
        let slot = scrollView.bounds.width
        let current = min(dragStartPage, pageFrames.count - 1)
        let frame = pageFrames[current]
        let minX = frame.minX * zoom - 16, maxX = frame.maxX * zoom - slot + 16
        if zoom > 1.01, maxX > minX {
            // Zoomed in: stay inside the current page unless the swipe pushes past its edge.
            let start = scrollView.contentOffset.x
            if start <= minX - slot * 0.12 || (start <= minX + 1 && velocity.x < -0.6), current > 0 {
                turnTo(current - 1, target: targetContentOffset)
            } else if start >= maxX + slot * 0.12 || (start >= maxX - 1 && velocity.x > 0.6),
                      current < pageFrames.count - 1 {
                turnTo(current + 1, target: targetContentOffset)
            } else {
                targetContentOffset.pointee.x = min(max(targetContentOffset.pointee.x, minX), maxX)
            }
            return
        }
        let mid = (scrollView.contentOffset.x + slot / 2) / zoom
        var index = nearestPageIndex(toX: mid) ?? current
        if velocity.x > 0.3 { index = min(current + 1, pageFrames.count - 1) }
        if velocity.x < -0.3 { index = max(current - 1, 0) }
        turnTo(index, target: targetContentOffset)
    }

    private func turnTo(_ index: Int, target: UnsafeMutablePointer<CGPoint>) {
        target.pointee = pageOffset(index)
    }

    /// The content offset that shows page `index` (sideways: centred in the screen).
    private func pageOffset(_ index: Int) -> CGPoint {
        let zoom = scrollView.zoomScale
        let frame = pageFrames[index]
        let inset = scrollView.contentInset
        let maxX = max(-inset.left, scrollView.contentSize.width - scrollView.bounds.width + inset.right)
        let maxY = max(-inset.top, scrollView.contentSize.height - scrollView.bounds.height + inset.bottom)
        if horizontal {
            let x = frame.midX * zoom - scrollView.bounds.width / 2
            let y = zoom > 1.01 ? scrollView.contentOffset.y : frame.midY * zoom - scrollView.bounds.height / 2
            return CGPoint(x: min(max(x, -inset.left), maxX), y: min(max(y, -inset.top), maxY))
        }
        let y = max(0, frame.minY * zoom - 16)
        return CGPoint(x: scrollView.contentOffset.x, y: min(y, maxY))
    }

    private func nearestPageIndex(toX x: CGFloat) -> Int? {
        pageFrames.indices.min { abs(pageFrames[$0].midX - x) < abs(pageFrames[$1].midX - x) }
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerContent()
        updateVisiblePages()
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        renderZoom = Self.renderLevel(scale, max: maxZoom)
        for pv in pageViews.values { pv.zoomChanged(scale) }
        updateVisiblePages()
        if let selection, let pv = pageViews[selection.pageID] { pv.showSelection(selection.bounds, zoom: scale) }
    }

    // MARK: Page lookup

    private func pageView(at contentPoint: CGPoint) -> PageView? {
        pageViews.values.first { $0.frame.insetBy(dx: -8, dy: -8).contains(contentPoint) }
    }

    private func pagePoint(_ touch: UITouch, in pv: PageView, precise: Bool = true) -> CGPoint {
        pv.pagePoint(precise ? touch.preciseLocation(in: pv) : touch.location(in: pv))
    }

    private func isDrawingTouch(_ touch: UITouch) -> Bool {
        touch.type == .pencil || (!settings.pencilOnly && touch.type == .direct)
    }

    private func sample(_ t: UITouch, in pv: PageView) -> PenSample {
        let p = pagePoint(t, in: pv)
        var s = PenSample(x: Float(p.x), y: Float(p.y), time: t.timestamp, isPencil: t.type == .pencil)
        if t.type == .pencil {
            s.pressure = settings.inputPressure(force(t))
            s.altitude = Float(t.altitudeAngle)
            s.azimuth = Float(t.azimuthAngle(in: pv))
            s.expectsPressureUpdate = t.estimatedPropertiesExpectingUpdates.contains(.force)
            s.expectsTiltUpdate = t.estimatedPropertiesExpectingUpdates.contains(.altitude)
        }
        if let index = t.estimationUpdateIndex { s.updateID = index.uint64Value }
        return s
    }

    /// Pencil force as a fraction of its full force (0…1).
    private func force(_ t: UITouch) -> Double {
        Double(t.force / max(t.maximumPossibleForce, 0.0001))
    }

    private func feed(_ t: UITouch, _ event: UIEvent?, into pv: PageView) {
        feed(event?.coalescedTouches(for: t) ?? [t], of: t, event, into: pv)
    }

    /// Adds `coalesced` (samples of `t`) to the stroke, and the event's predicted touches.
    private func feed(_ coalesced: [UITouch], of t: UITouch, _ event: UIEvent?, into pv: PageView) {
        let samples = coalesced.map { sample($0, in: pv) }
        for s in samples { strokePoints.append(ScribbleDetector.Point(x: Double(s.x), y: Double(s.y))) }
        builder.add(samples)
        let predicted = event?.predictedTouches(for: t) ?? []
        builder.setPredicted(predicted.map { sample($0, in: pv) })
    }

    // MARK: Touches

    func touchesBegan(_ touches: Set<UITouch>, event: UIEvent?) {
        model.app.focus(model.documentID)
        if activeTouch != nil {
            // A finger resting while drawing → perfect shapes.
            if case .drawing = interaction, touches.contains(where: { $0.type == .direct }) {
                builder.setShapeConstraint(true)
            }
            return
        }
        guard let touch = touches.first(where: isDrawingTouch) else { return }
        let point = touch.location(in: contentView)
        let tool = tools.tool
        if tool == .laser {
            activeTouch = touch
            interaction = .laser
            laserLayer.removeAllAnimations()
            laserLayer.opacity = 1
            laserPath = UIBezierPath()
            laserPath.move(to: touch.location(in: view))
            laserLayer.path = laserPath.cgPath
            return
        }
        guard let pv = pageView(at: point) else {
            if tool == .lasso { clearSelection() }
            return
        }
        activeTouch = touch
        activePage = pv
        editMenu?.dismissMenu()
        let p = pagePoint(touch, in: pv)
        hideCursor()
        switch tool {
        case .pen, .highlighter, .eraser:
            if touch.type == .pencil, !settings.pressed(force(touch)) {
                // Too light a touch (최소 입력 압력): nothing is written until the pencil presses harder.
                interaction = .waiting(tool)
                showCursor(at: touch.location(in: view), tool: tool)
            } else {
                beginInk(tool, at: touch, in: pv)
                if tool != .eraser { feed(touch, event, into: pv) }
            }
        case .lasso:
            beginLasso(at: p, in: pv)
        case .text, .image:
            interaction = .tap(start: p)
        case .laser:
            break
        }
    }

    /// Starts a pen / highlighter stroke or an erase at `first` (the touch or one of its coalesced samples).
    /// The tool of the stroke being drawn (pen or highlighter).
    private var inkTool: EditorTool = .pen

    private func beginInk(_ tool: EditorTool, at first: UITouch, in pv: PageView) {
        if tool == .eraser {
            let p = pagePoint(first, in: pv)
            interaction = .erasing(didErase: false)
            let radius = CGFloat(tools.eraserSize) / 2 / (layoutScale * scrollView.zoomScale)
            pv.ink.eraseBegin(mode: tools.eraserMode, radius: Float(radius),
                              highlighterOnly: tools.eraseHighlighterOnly, at: p)
            pv.showEraser(at: p, diameter: CGFloat(tools.eraserSize) / scrollView.zoomScale)
        } else {
            interaction = .drawing
            inkTool = tool
            tools.configure(builder, viewScale: Float(layoutScale * scrollView.zoomScale))
            builder.setShapeConstraint(false)
            pv.setLiveMultiply(tool == .highlighter)
            strokePoints.removeAll(keepingCapacity: true)
            builder.begin(sample(first, in: pv))
            haptics.prepare()
        }
    }

    /// 최소 입력 압력 applies to this touch: the pencil writes only while it presses hard enough.
    private func pressureGated(_ touch: UITouch) -> Bool { touch.type == .pencil && settings.minPressure > 0 }

    /// Runs the touch's new samples through 최소 입력 압력, one after the other: a stroke (or an
    /// erase) ends at the first sample that is too light and a new one starts at the next sample
    /// that presses hard enough — so the trail of a lifting pencil is never written. While
    /// the pencil is too light (`.waiting`) the cursor follows it.
    private func track(_ touch: UITouch, _ event: UIEvent?, in pv: PageView) {
        let coalesced = event?.coalescedTouches(for: touch) ?? [touch]
        var i = 0
        while i < coalesced.count {
            switch interaction {
            case .waiting(let tool, let didErase):
                guard let start = coalesced[i...].firstIndex(where: { settings.pressed(force($0)) }) else {
                    showCursor(at: touch.location(in: view), tool: tool)
                    return
                }
                hideCursor()
                beginInk(tool, at: coalesced[start], in: pv)
                if tool == .eraser { interaction = .erasing(didErase: didErase) }
                i = start + 1
            case .drawing:
                let end = coalesced[i...].firstIndex(where: { !settings.holds(force($0)) }) ?? coalesced.count
                // Predicted touches belong to the samples at the end of the event.
                feed(Array(coalesced[i..<end]), of: touch, end == coalesced.count ? event : nil, into: pv)
                if end < coalesced.count {
                    finishStroke(in: pv)
                    interaction = .waiting(inkTool)
                }
                i = end
            case .erasing(let didErase):
                let end = coalesced[i...].firstIndex(where: { !settings.holds(force($0)) }) ?? coalesced.count
                var erased = didErase
                for t in coalesced[i..<end] where pv.ink.eraseMove(to: pagePoint(t, in: pv)) { erased = true }
                if end < coalesced.count {
                    pv.ink.eraseEnd()
                    pv.invalidate(pv.ink.takeDirty())
                    pv.showEraser(at: nil, diameter: 0)
                    interaction = .waiting(.eraser, didErase: erased)
                } else {
                    interaction = .erasing(didErase: erased)
                    pv.showEraser(at: pagePoint(touch, in: pv), diameter: CGFloat(tools.eraserSize) / scrollView.zoomScale)
                }
                i = end
            default:
                return
            }
        }
    }

    /// Ends the stroke being drawn and adds it to the page (unless it was a scribble that erased).
    private func finishStroke(in pv: PageView) {
        builder.end()
        if scratchOut(pv) { return }
        let id = pv.ink.commit(builder)
        pv.invalidate(pv.ink.takeDirty())   // new stroke into the tiles first…
        pv.clearLive()                       // …then drop the overlay: no flicker
        if id != 0 { model.noteInkEdit(pv.pageID) }
    }

    func touchesMoved(_ touches: Set<UITouch>, event: UIEvent?) {
        guard let touch = activeTouch, touches.contains(touch) else { return }
        if case .laser = interaction {
            for t in event?.coalescedTouches(for: touch) ?? [touch] { laserPath.addLine(to: t.location(in: view)) }
            laserLayer.path = laserPath.cgPath
            return
        }
        guard let pv = activePage else { return }
        if pressureGated(touch) {
            switch interaction {
            case .waiting, .drawing, .erasing:
                track(touch, event, in: pv)
                return
            default:
                break
            }
        }
        switch interaction {
        case .waiting:
            track(touch, event, in: pv)
        case .drawing:
            feed(touch, event, into: pv)
        case .erasing(let didErase):
            var erased = didErase
            for t in event?.coalescedTouches(for: touch) ?? [touch] {
                if pv.ink.eraseMove(to: pagePoint(t, in: pv)) { erased = true }
            }
            interaction = .erasing(didErase: erased)
            pv.showEraser(at: pagePoint(touch, in: pv), diameter: CGFloat(tools.eraserSize) / scrollView.zoomScale)
        case .lassoing:
            for t in event?.coalescedTouches(for: touch) ?? [touch] { lassoPoints.append(pagePoint(t, in: pv)) }
            pv.showLasso(lassoPoints)
        case .movingSelection(let start, _):
            guard let sel = selection else { return }
            let p = pagePoint(touch, in: pv)
            let delta = CGPoint(x: p.x - start.x, y: p.y - start.y)
            interaction = .movingSelection(start: start, delta: delta)
            pv.moveFloating(by: delta)
            pv.showSelection(sel.bounds.offsetBy(dx: delta.x, dy: delta.y), zoom: scrollView.zoomScale)
        case .scalingSelection(let start, _):
            guard let sel = selection else { return }
            let p = pagePoint(touch, in: pv)
            let anchor = sel.bounds.origin
            let d0 = hypot(start.x - anchor.x, start.y - anchor.y)
            let d1 = hypot(p.x - anchor.x, p.y - anchor.y)
            let scale = min(max(d1 / max(d0, 1), 0.2), 8)
            interaction = .scalingSelection(start: start, scale: scale)
            pv.moveFloating(by: .zero, scale: scale, anchor: anchor)
            let scaled = CGRect(x: anchor.x, y: anchor.y, width: sel.bounds.width * scale, height: sel.bounds.height * scale)
            pv.showSelection(scaled, zoom: scrollView.zoomScale)
        default:
            break
        }
    }

    func touchesEnded(_ touches: Set<UITouch>, event: UIEvent?) {
        if activeTouch == nil || !touches.contains(activeTouch!) {
            if touches.contains(where: { $0.type == .direct }) { builder.setShapeConstraint(false) }
            return
        }
        let touch = activeTouch!
        notePencilTouch(touch)
        defer {
            activeTouch = nil
            activePage = nil
            interaction = .idle
            hideCursor()
        }
        if case .laser = interaction {
            fadeLaser()
            return
        }
        guard let pv = activePage else { return }
        let gated = pressureGated(touch)
        if gated { track(touch, event, in: pv) }   // the last samples may end the stroke early
        switch interaction {
        case .drawing:
            if !gated { feed(touch, event, into: pv) }
            finishStroke(in: pv)
        case .waiting(.eraser, let didErase):
            if didErase { model.noteInkEdit(pv.pageID) }
            returnFromTemporaryEraser()
        case .erasing(let didErase):
            pv.ink.eraseEnd()
            pv.invalidate(pv.ink.takeDirty())
            pv.showEraser(at: nil, diameter: 0)
            if didErase { model.noteInkEdit(pv.pageID) }
            returnFromTemporaryEraser()
        case .lassoing:
            finishLasso(in: pv)
        case .movingSelection(_, let delta):
            finishMove(in: pv, transform: .translation(Float(delta.x), Float(delta.y)), moved: delta != .zero)
        case .scalingSelection(_, let scale):
            guard let sel = selection else { return }
            let t = InkAffine.scale(Float(scale), aroundX: Float(sel.bounds.minX), y: Float(sel.bounds.minY))
            finishMove(in: pv, transform: t, moved: abs(scale - 1) > 0.01)
        case .tap(let start):
            let p = pagePoint(touch, in: pv)
            guard hypot(p.x - start.x, p.y - start.y) < 12 / layoutScale else { return }
            if tools.tool == .text { addTextBox(at: p, in: pv) } else { pickImage(at: p, in: pv) }
        default:
            break
        }
    }

    func touchesCancelled(_ touches: Set<UITouch>, event: UIEvent?) {
        guard let touch = activeTouch, touches.contains(touch) else { return }
        if let pv = activePage {
            switch interaction {
            case .drawing:
                builder.cancel()
                pv.clearLive()
            case .waiting(.eraser, let didErase):
                if didErase { model.noteInkEdit(pv.pageID) }
                returnFromTemporaryEraser()
            case .erasing(let didErase):
                pv.ink.eraseEnd()
                pv.invalidate(pv.ink.takeDirty())
                pv.showEraser(at: nil, diameter: 0)
                if didErase { model.noteInkEdit(pv.pageID) }
                returnFromTemporaryEraser()
            case .lassoing:
                pv.hideLasso()
            case .movingSelection, .scalingSelection:
                finishMove(in: pv, transform: .translation(0, 0), moved: false)
            default:
                break
            }
        }
        if case .laser = interaction { fadeLaser() }
        activeTouch = nil
        activePage = nil
        interaction = .idle
        hideCursor()
    }

    func estimatedPropertiesUpdated(_ touches: Set<UITouch>) {
        guard case .drawing = interaction, let pv = activePage else { return }
        for t in touches {
            guard let index = t.estimationUpdateIndex else { continue }
            builder.updateEstimated(id: index.uint64Value, pressure: settings.inputPressure(force(t)),
                                    altitude: Float(t.altitudeAngle), azimuth: Float(t.azimuthAngle(in: pv)))
        }
    }

    // MARK: Scratch-out

    /// 낙서로 지우기: a pen stroke scribbled back and forth over ink erases the strokes it
    /// covers (one undo step) instead of being added. Returns false — keep the stroke as
    /// ink — when it isn't a scribble or nothing lies under it.
    private func scratchOut(_ pv: PageView) -> Bool {
        guard settings.scribbleToErase, tools.tool == .pen, builder.snappedShape == .none,
              let scribble = ScribbleDetector.detect(strokePoints) else { return false }
        let ids = pv.ink.selectLasso(scribble.hull.map { CGPoint(x: $0.x, y: $0.y) })
        guard !ids.isEmpty else { return false }
        let covered = pv.ink.bounds(of: ids)
        guard pv.ink.delete(ids) else { return false }
        builder.cancel()
        pv.invalidate(pv.ink.takeDirty().union(covered).insetBy(dx: -4, dy: -4))
        pv.clearLive()
        model.noteInkEdit(pv.pageID)
        haptics.impactOccurred()
        return true
    }

    // MARK: Lasso

    private func beginLasso(at p: CGPoint, in pv: PageView) {
        if let sel = selection, sel.pageID == pv.pageID {
            let handle = pv.handleCenter(for: sel.bounds)
            if hypot(p.x - handle.x, p.y - handle.y) < pv.handleRadius * 1.6 / scrollView.zoomScale + 4 {
                startFloating(sel, in: pv)
                interaction = .scalingSelection(start: p, scale: 1)
                return
            }
            if sel.bounds.insetBy(dx: -10 / layoutScale, dy: -10 / layoutScale).contains(p) {
                startFloating(sel, in: pv)
                interaction = .movingSelection(start: p, delta: .zero)
                return
            }
        }
        clearSelection()
        interaction = .lassoing
        lassoPoints = [p]
    }

    private func finishLasso(in pv: PageView) {
        pv.hideLasso()
        let ids = pv.ink.selectLasso(lassoPoints)
        lassoPoints = []
        guard !ids.isEmpty else { return }
        let bounds = pv.ink.bounds(of: ids)
        selection = Selection(pageID: pv.pageID, ids: ids, bounds: bounds)
        pv.showSelection(bounds, zoom: scrollView.zoomScale)
        presentSelectionMenu()
    }

    private func startFloating(_ sel: Selection, in pv: PageView) {
        pv.ink.setHidden(sel.ids)
        pv.invalidate(sel.bounds.insetBy(dx: -4, dy: -4))
        pv.showFloating(sel.ids, bounds: sel.bounds)
    }

    private func finishMove(in pv: PageView, transform: InkAffine, moved: Bool) {
        guard var sel = selection else { return }
        pv.ink.setHidden([])
        if moved, pv.ink.transform(sel.ids, transform) {
            model.noteInkEdit(pv.pageID)
        }
        var dirty = pv.ink.takeDirty()
        dirty = dirty.isNull ? sel.bounds : dirty.union(sel.bounds)
        pv.invalidate(dirty.insetBy(dx: -4, dy: -4))
        pv.hideFloating()
        sel.bounds = pv.ink.bounds(of: sel.ids)
        selection = sel
        pv.showSelection(sel.bounds, zoom: scrollView.zoomScale)
        presentSelectionMenu()
    }

    func clearSelection() {
        if let sel = selection, let pv = pageViews[sel.pageID] {
            pv.showSelection(nil, zoom: scrollView.zoomScale)
            pv.hideFloating()
            pv.ink.setHidden([])
        }
        selection = nil
        editMenu?.dismissMenu()
    }

    private func presentSelectionMenu() {
        guard let sel = selection, let pv = pageViews[sel.pageID] else { return }
        let rect = pv.convert(pv.viewRect(sel.bounds), to: view)
        let point = CGPoint(x: rect.midX, y: rect.maxY + 12)
        editMenu?.presentEditMenu(with: UIEditMenuConfiguration(identifier: "selection" as NSString, sourcePoint: point))
    }

    private func applyToSelection(_ operation: (InkPage, [StrokeID]) -> Bool) {
        guard let sel = selection, let pv = pageViews[sel.pageID] else { return }
        if operation(pv.ink, sel.ids) { model.noteInkEdit(pv.pageID) }
        pv.invalidate(pv.ink.takeDirty())
        let bounds = pv.ink.bounds(of: sel.ids)
        if bounds.isNull {
            clearSelection()
        } else {
            selection?.bounds = bounds
            pv.showSelection(bounds, zoom: scrollView.zoomScale)
            presentSelectionMenu()
        }
    }

    private func copySelection() {
        guard let sel = selection, let pv = pageViews[sel.pageID] else { return }
        model.app.strokeClipboard = pv.ink.copyStrokes(sel.ids)
    }

    func paste(at contentPoint: CGPoint? = nil) {
        guard let data = model.app.strokeClipboard else { return }
        let index = model.currentPageIndex
        guard let page = model.document.pages[safe: index], let pv = pageViews[page.id] else { return }
        // Measure the clipboard on a scratch page, then paste centred where the user looks.
        let scratch = InkPage(width: Float(page.size.width), height: Float(page.size.height))
        let probe = scratch.paste(data, dx: 0, dy: 0)
        let bounds = scratch.bounds(of: probe)
        guard !bounds.isNull else { return }
        let target: CGPoint
        if let contentPoint {
            target = pv.pagePoint(contentView.convert(contentPoint, to: pv))
        } else {
            let visible = scrollView.convert(scrollView.bounds, to: pv)
            target = pv.pagePoint(CGPoint(x: visible.midX, y: visible.midY))
        }
        let dx = Float(target.x - bounds.midX), dy = Float(target.y - bounds.midY)
        let ids = pv.ink.paste(data, dx: dx, dy: dy)
        guard !ids.isEmpty else { return }
        model.noteInkEdit(page.id)
        pv.invalidate(pv.ink.takeDirty())
        model.tools.select(.lasso)
        applySettings()
        let newBounds = pv.ink.bounds(of: ids)
        selection = Selection(pageID: page.id, ids: ids, bounds: newBounds)
        pv.showSelection(newBounds, zoom: scrollView.zoomScale)
        presentSelectionMenu()
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration,
                             suggestedActions: [UIMenuElement]) -> UIMenu? {
        if configuration.identifier as? String == "paste" {
            return UIMenu(children: [UIAction(title: "붙여넣기", image: UIImage(systemName: "doc.on.clipboard")) { [weak self] _ in
                self?.paste(at: self?.lastLongPressPoint)
            }])
        }
        guard selection != nil else { return nil }
        let colors = NoteTheme.penColors.map { hex in
            UIAction(title: hex, image: UIImage(systemName: "circle.fill")?.withTintColor(UIColor(hex: hex),
                                                                                            renderingMode: .alwaysOriginal)) { [weak self] _ in
                self?.applyToSelection { $0.recolor($1, InkRGBA(hex: hex)) }
            }
        }
        return UIMenu(children: [
            UIAction(title: "복사", image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in self?.copySelection() },
            UIAction(title: "잘라내기", image: UIImage(systemName: "scissors")) { [weak self] _ in
                self?.copySelection()
                self?.applyToSelection { $0.delete($1) }
            },
            UIAction(title: "복제", image: UIImage(systemName: "plus.square.on.square")) { [weak self] _ in
                guard let self, let sel = self.selection, let pv = self.pageViews[sel.pageID] else { return }
                let ids = pv.ink.duplicate(sel.ids, dx: 16, dy: 16)
                guard !ids.isEmpty else { return }
                self.model.noteInkEdit(pv.pageID)
                pv.invalidate(pv.ink.takeDirty())
                self.selection = Selection(pageID: sel.pageID, ids: ids, bounds: pv.ink.bounds(of: ids))
                pv.showSelection(self.selection?.bounds, zoom: self.scrollView.zoomScale)
                self.presentSelectionMenu()
            },
            UIMenu(title: "색 변경", image: UIImage(systemName: "paintpalette"), children: colors),
            UIAction(title: "줄 정렬", image: UIImage(systemName: "text.alignleft")) { [weak self] _ in
                self?.applyToSelection { $0.straighten($1, strength: 1) }
            },
            UIAction(title: "글씨 다듬기", image: UIImage(systemName: "wand.and.stars")) { [weak self] _ in
                self?.applyToSelection { $0.correct($1, strength: 0.6) }
            },
            UIAction(title: "삭제", image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                self?.applyToSelection { $0.delete($1) }
                self?.clearSelection()
            },
        ])
    }

    private var lastLongPressPoint: CGPoint?

    @objc private func longPressed(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began, model.app.strokeClipboard != nil else { return }
        lastLongPressPoint = g.location(in: contentView)
        editMenu?.presentEditMenu(with: UIEditMenuConfiguration(identifier: "paste" as NSString,
                                                                          sourcePoint: g.location(in: view)))
    }

    // MARK: Laser, text, images

    private func fadeLaser() {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.beginTime = CACurrentMediaTime() + 0.5
        fade.duration = 0.5
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = false
        laserLayer.add(fade, forKey: "fade")
    }

    private func addTextBox(at p: CGPoint, in pv: PageView) {
        let width = min(260.0, Double(pv.page.size.width) - Double(p.x) - 24)
        let element = PageElement(kind: .text, frame: ElementFrame(x: Double(p.x), y: Double(p.y) - 12,
                                                                     width: max(width, 80), height: 28),
                                  text: "", fontSize: 16, colorHex: tools.penColor)
        pendingFocus = element.id
        model.addElement(element, toPage: pv.pageID)
    }

    private func pickImage(at p: CGPoint, in pv: PageView) {
        pendingImagePoint = (pv.pageID, p)
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = 1
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = self
        present(picker, animated: true)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard let provider = results.first?.itemProvider, provider.canLoadObject(ofClass: UIImage.self),
              let target = pendingImagePoint else { return }
        let pageID = target.0, point = target.1
        provider.loadObject(ofClass: UIImage.self) { [weak self] object, _ in
            guard let image = object as? UIImage else { return }
            DispatchQueue.main.async {
                self?.model.addImage(image, toPage: pageID, center: point)
            }
        }
    }

    // MARK: Gestures

    @objc private func twoFingerTapped() { model.undo() }
    @objc private func threeFingerTapped() { model.redo() }

    /// Last pencil position (hover or touch) in `view` coordinates, for placing the tool wheel.
    private var lastPencilPoint: CGPoint?

    @objc private func pencilHovered(_ g: UIHoverGestureRecognizer) {
        switch g.state {
        case .began, .changed:
            let point = g.location(in: view)
            lastPencilPoint = point
            if case .idle = interaction, model.toolWheel == nil { showCursor(at: point, tool: tools.tool) }
        default:
            // A pencil resting too lightly to write keeps its cursor (see `.waiting`).
            if case .waiting = interaction { return }
            hideCursor()
        }
    }

    /// 펜 위치 미리 보기: a dot the size of the pen tip (the eraser: its circle) where the pencil will land.
    private func showCursor(at point: CGPoint, tool: EditorTool) {
        guard settings.hoverPreview else {
            hideCursor()
            return
        }
        let k = layoutScale * scrollView.zoomScale   // view points per page unit
        let diameter: CGFloat
        let fill: UIColor
        // A thin ring keeps a light color visible on white paper (and a dark one on black).
        var ring = UIColor.gray.withAlphaComponent(0.45)
        switch tool {
        case .pen:
            diameter = max(CGFloat(tools.penWidth) * k, 3)
            fill = UIColor(hex: tools.penColor).withAlphaComponent(0.7)
        case .highlighter:
            diameter = max(CGFloat(tools.highlighterWidth) * k, 3)
            fill = UIColor(hex: tools.highlighterColor).withAlphaComponent(0.45)
        case .eraser:
            diameter = CGFloat(tools.eraserSize)
            fill = UIColor.white.withAlphaComponent(0.4)
            ring = .darkGray
        case .laser:
            diameter = 5
            fill = UIColor.systemRed.withAlphaComponent(0.8)
            ring = .clear
        default:
            diameter = 5
            fill = NoteTheme.accentUI.withAlphaComponent(0.7)
            ring = .clear
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorLayer.path = UIBezierPath(ovalIn: CGRect(x: point.x - diameter / 2, y: point.y - diameter / 2,
                                                       width: diameter, height: diameter)).cgPath
        cursorLayer.fillColor = fill.cgColor
        cursorLayer.strokeColor = ring.cgColor
        cursorLayer.isHidden = false
        CATransaction.commit()
    }

    private func hideCursor() {
        guard !cursorLayer.isHidden else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorLayer.isHidden = true
        CATransaction.commit()
    }

    private func notePencilTouch(_ touch: UITouch) {
        if touch.type == .pencil { lastPencilPoint = touch.location(in: view) }
    }

    /// Pencil 2 double tap (iOS 17.0–17.4 path).
    func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
        guard UIPencilInteraction.preferredTapAction != .ignore else { return }
        dispatchPencil("tap", hover: nil) { canvas, _ in canvas.pencilButton(canvas.settings.pencilTapAction, at: nil) }
    }

    /// Pencil 2 double tap / Pencil Pro double tap with the hover position.
    @available(iOS 17.5, *)
    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
        guard UIPencilInteraction.preferredTapAction != .ignore else { return }
        dispatchPencil("tap", hover: tap.hoverPose?.location) { canvas, hover in
            canvas.pencilButton(canvas.settings.pencilTapAction, at: hover)
        }
    }

    /// Pencil Pro squeeze. "Hold eraser" follows the squeeze's phases (like the S Pen
    /// button: eraser while held); every other action fires once on release.
    @available(iOS 17.5, *)
    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        guard UIPencilInteraction.preferredSqueezeAction != .ignore else { return }
        let phase: String
        switch squeeze.phase {
        case .began: phase = "began"
        case .ended: phase = "ended"
        case .cancelled: phase = "cancelled"
        default: return
        }
        dispatchPencil("squeeze-" + phase, hover: squeeze.hoverPose?.location) { canvas, hover in
            canvas.pencilSqueezed(phase: phase, at: hover)
        }
    }

    private func pencilSqueezed(phase: String, at hover: CGPoint?) {
        let action = settings.pencilSqueezeAction
        if action == .holdEraser {
            switch phase {
            case "began": beginHeldEraser()
            case "ended", "cancelled": endHeldEraser()
            default: break
            }
            return
        }
        guard phase == "ended" else { return }
        pencilButton(action, at: hover)
    }

    /// With notebooks side by side (split screen, floating windows) every canvas hears the
    /// pencil: the workspace picks the one that acts (the focused notebook) and drops the copies.
    /// The hover point is only meaningful in the canvas that received it.
    private func dispatchPencil(_ key: String, hover: CGPoint?, _ perform: (CanvasViewController, CGPoint?) -> Void) {
        guard let target = model.app.routePencil(key, from: model) else { return }
        if target === model {
            perform(self, hover)
        } else if let other = target.canvas as? CanvasViewController {
            perform(other, nil)
        }
    }

    /// Tool to go back to when the temporary eraser (double tap "erase once" or a held
    /// squeeze) is done; nil when the eraser was picked normally.
    private var eraserReturnTool: EditorTool?
    /// A Pencil Pro squeeze is holding the eraser on.
    private var squeezeHolding = false

    private func pencilButton(_ action: PencilButtonAction, at hover: CGPoint?) {
        switch action {
        case .none:
            return
        case .eraser:
            model.toolWheel = nil
            if tools.tool == .eraser {
                model.tools.select(eraserReturnTool ?? tools.lastInkTool)
            } else {
                model.tools.select(.eraser)
            }
            eraserReturnTool = nil
            applySettings()
        case .eraserOnce, .holdEraser:
            model.toolWheel = nil
            if tools.tool == .eraser {
                // Second double tap before erasing: cancel and go back.
                let back = eraserReturnTool ?? tools.lastInkTool
                eraserReturnTool = nil
                squeezeHolding = false
                model.tools.select(back)
            } else {
                eraserReturnTool = tools.tool
                model.tools.select(.eraser)
            }
            haptics.impactOccurred()
            applySettings()
        case .wheel:
            if model.toolWheel != nil {
                model.toolWheel = nil
                return
            }
            guard case .idle = interaction else { return }
            hideCursor()
            haptics.impactOccurred()
            model.toolWheel = hover ?? lastPencilPoint ?? CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        }
    }

    private func beginHeldEraser() {
        guard tools.tool != .eraser else { return }
        model.toolWheel = nil
        eraserReturnTool = tools.tool
        model.tools.select(.eraser)
        squeezeHolding = true   // after select: applySettings would clear it otherwise
        haptics.impactOccurred()
        applySettings()
    }

    private func endHeldEraser() {
        guard squeezeHolding else { return }
        squeezeHolding = false
        // Mid-stroke: the stroke finishes as an erase, then the tool returns.
        if case .erasing = interaction { return }
        returnFromTemporaryEraser()
    }

    /// After an erase stroke (or the squeeze is released): back to the tool used before
    /// the double tap / squeeze. Stays on the eraser while the squeeze is still held.
    private func returnFromTemporaryEraser() {
        guard !squeezeHolding, let back = eraserReturnTool else { return }
        eraserReturnTool = nil
        guard tools.tool == .eraser else { return }
        model.tools.select(back)
        applySettings()
    }

    // MARK: CanvasControlling

    func pagesDidChange() {
        clearSelection()
        for pv in pageViews.values { pv.removeFromSuperview() }
        pageViews.removeAll()
        relayout()
    }

    func inkDidChange(pageID: UUID, rect: CGRect) {
        guard let pv = pageViews[pageID] else { return }
        pv.invalidate(rect.isNull ? CGRect(x: 0, y: 0, width: pv.page.size.width, height: pv.page.size.height) : rect)
    }

    func elementsDidChange(pageID: UUID) {
        guard let pv = pageViews[pageID], let page = model.document.pages.first(where: { $0.id == pageID }) else { return }
        pv.updatePage(page)
        if let focus = pendingFocus, page.elements.contains(where: { $0.id == focus }) {
            pendingFocus = nil
            pv.beginEditing(elementID: focus)
        }
    }

    func scrollToPage(_ index: Int, animated: Bool) {
        guard pageFrames.indices.contains(index) else { return }
        scrollView.setContentOffset(pageOffset(index), animated: animated)
        updateVisiblePages()
    }

    func highlight(pageIndex: Int, rect: CGRect) {
        guard let page = model.document.pages[safe: pageIndex] else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.pageViews[page.id]?.flashHighlight(rect)
        }
    }
}

/// SwiftUI host for the canvas.
struct CanvasView: UIViewControllerRepresentable {
    @ObservedObject var model: EditorModel
    var settings: AppSettings

    func makeUIViewController(context: Context) -> CanvasViewController {
        CanvasViewController(model: model)
    }

    func updateUIViewController(_ controller: CanvasViewController, context: Context) {
        controller.applySettings()
    }
}
#endif
