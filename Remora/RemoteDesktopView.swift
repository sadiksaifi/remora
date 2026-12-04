import AppKit
import QuartzCore
import RemoraCore

@MainActor
final class RemoteDesktopView: NSView {
    var input: (any RemoteSession)? {
        get { desktopInput.input }
        set {
            desktopInput.input = newValue
            window?.invalidateCursorRects(for: self)
        }
    }
    func setSessionConnected(_ connected: Bool) {
        sessionConnected = connected
        if !connected { stopPanning() }
        desktopInput.setConnected(connected)
    }
    /// A desktop that is not connected shows its last picture and does not pan.
    private var sessionConnected = false
    func sendCtrlAltDelete() { desktopInput.sendCtrlAltDelete() }

    var allowsHumanInput: Bool {
        get { desktopInput.allowsHumanInput }
        set { desktopInput.allowsHumanInput = newValue }
    }
    var onHumanInput: ((SessionControl.HumanInput) -> Void)? {
        get { desktopInput.onHumanInput }
        set { desktopInput.onHumanInput = newValue }
    }
    /// A click or key press that an agent's control kept from the remote computer.
    var onBlockedInput: (() -> Void)? {
        get { desktopInput.onBlockedInput }
        set { desktopInput.onBlockedInput = newValue }
    }
    var onFocus: (() -> Void)?
    /// Called when the desktop gains or loses the keyboard: it is first responder of the key window,
    /// the app is active, and the session is connected. System shortcut capture follows the same state.
    var onCaptureChange: ((Bool) -> Void)? {
        get { desktopInput.onCaptureChange }
        set { desktopInput.onCaptureChange = newValue }
    }
    private lazy var desktopInput = RemoteDesktopInput(view: self)
    private var inputTrackingArea: NSTrackingArea?
    private var remoteCursor: RemoteCursor = .systemDefault

    let renderer: FrameRenderer
    private let metalLayer = CAMetalLayer()
    private var frameObserver: UUID?
    private var frameUpdates: (any DispatchSourceUserDataAdd)?
    private var redrawRevision = 0
    private var submittedRedrawRevision = -1
    /// Windows answers a resume with a blank placeholder of the whole desktop, then the redraw 3 to 44 ms later.
    /// While the session awaits its redraw, the view keeps its last picture and presents this long after the first
    /// new frame, or after a redraw if no frame comes, so the placeholder is never shown.
    private static let redrawWait = 0.1
    /// After a retry the session holds its redraw for 300 ms after the first frame. Past `redrawWait` the view checks
    /// this often whether the session still awaits, until this long after the first frame.
    private static let redrawCheck = 0.005
    private static let redrawHold = 0.32
    private var waitingUntil: DispatchTime?
    private var waitingForFrame = false
    /// The desktop's revision when the view was last out of sight. Frames from before, such as a hidden tab's, do not
    /// start the hold, because the session's first frame after the resume can come later.
    private var hiddenRevision = 0
    private var holdEnds = DispatchTime.now()
    /// The view has presented once. Its layer then keeps the last picture, also out of the window and stretched
    /// to a new size, so every later present can wait while the session awaits its redraw.
    private var hasPresented = false
    private(set) var remoteSize = CGSize.zero

    /// Actual Size draws one remote pixel per point and pans a remote screen larger than the view.
    /// Otherwise the remote screen is scaled to fit.
    var showsActualSize = false {
        didSet {
            guard showsActualSize != oldValue else { return }
            stopPanning()
            pan = .zero
            placementChanged()
            if showsActualSize { panIndicator.flash(content: screenRect, in: bounds) } else { panIndicator.hide() }
        }
    }
    private var pan = CGPoint.zero
    private var zoom: DesktopGeometry.Zoom { showsActualSize ? .actualSize(pan: pan) : .toFit }
    /// The renderer's placement: the drawable's whole pixels in points, so input maps to the pixels drawn.
    private func geometry(zoom: DesktopGeometry.Zoom? = nil) -> DesktopGeometry {
        let scale = metalLayer.contentsScale
        let drawable = metalLayer.drawableSize
        let viewSize = drawable.width > 0 ? CGSize(width: drawable.width / scale, height: drawable.height / scale) : bounds.size
        return DesktopGeometry(remoteSize: remoteSize, viewSize: viewSize, backingScale: scale, zoom: zoom ?? self.zoom)
    }
    /// At Actual Size, a pointer this close to an edge, or dragged past it, pans that way.
    private static let panEdge: CGFloat = 4
    /// Points the desktop moves per pan step, at 60 steps a second.
    private static let panStep: CGFloat = 12
    private var panDirection = CGVector.zero
    private var panPointer = NSPoint.zero
    private var panTimer: Timer?
    private let panIndicator = PanIndicatorView()

    /// The tab this desktop belongs to, for its accessibility label and identifier.
    var accessibilityTab = (id: UUID(), title: "") {
        didSet {
            setAccessibilityLabel("Remote desktop, \(accessibilityTab.title)")
            setAccessibilityIdentifier("remoteDesktop-\(accessibilityTab.id.uuidString)")
            updateScreenElement()
        }
    }
    /// The session controller's summary of status, keyboard, and recording. A change notifies accessibility clients.
    var accessibilityState = "" {
        didSet {
            guard accessibilityState != oldValue else { return }
            setAccessibilityValue(accessibilityState)
            NSAccessibility.post(element: self, notification: .valueChanged)
        }
    }
    var isKeyboardCaptured = false
    /// Accessibility asks to capture (true) or release (false) the keyboard through the session controller.
    var onAccessibilityCapture: ((Bool) -> Void)?
    /// The drawn remote screen. Its frame is the area without letterbox bars and its value is the remote
    /// size in pixels as "WIDTHxHEIGHT", so an agent maps a point to remote pixels with standard attributes.
    private lazy var screenElement: NSAccessibilityElement = {
        let element = NSAccessibilityElement()
        element.setAccessibilityParent(self)
        element.setAccessibilityElement(true)
        element.setAccessibilityRole(.image)
        element.setAccessibilityLabel("Remote screen")
        return element
    }()

    init(renderer: FrameRenderer) {
        self.renderer = renderer
        super.init(frame: .zero)
        metalLayer.device = renderer.device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        metalLayer.isOpaque = true
        metalLayer.framebufferOnly = true
        metalLayer.maximumDrawableCount = 2
        metalLayer.presentsWithTransaction = false
        metalLayer.displaySyncEnabled = true
        metalLayer.backgroundColor = NSColor.black.cgColor
        wantsLayer = true
        // The agent cursor follows a desktop that extends past the view at Actual Size.
        clipsToBounds = true
        panIndicator.autoresizingMask = [.width, .height]
        addSubview(panIndicator)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityRoleDescription("Remote desktop")
    }

    required init?(coder: NSCoder) { fatalError("Use init(renderer:)") }

    isolated deinit {
        panTimer?.invalidate()
        frameUpdates?.cancel()
        if let frameObserver { renderer.desktop.removeFrameObserver(frameObserver) }
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func makeBackingLayer() -> CALayer { metalLayer }

    override func updateLayer() { requestRedraw() }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        stopPanning()
        desktopInput.focusOut()
        if let frameObserver { renderer.desktop.removeFrameObserver(frameObserver) }
        frameObserver = nil
        frameUpdates?.cancel()
        frameUpdates = nil
        NotificationCenter.default.removeObserver(self)
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateDrawableSize()
        desktopInput.movedToWindow()
        guard let window else { return }
        // Merge arrivals while the main run loop is busy; only the newest pixels matter.
        let updates = DispatchSource.makeUserDataAddSource(queue: .main)
        updates.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.refresh() }
        }
        updates.activate()
        frameUpdates = updates
        hiddenRevision = renderer.desktop.revision
        frameObserver = renderer.desktop.addFrameObserver { _ in updates.add(data: 1) }
        window.makeFirstResponder(self)
        for name in [
            NSWindow.didChangeOcclusionStateNotification, NSWindow.didDeminiaturizeNotification,
            NSWindow.didChangeScreenNotification,
        ] {
            NotificationCenter.default.addObserver(self, selector: #selector(windowChanged(_:)), name: name, object: window)
        }
        // A view that has presented keeps its last picture, so its redraw waits a turn: by then the session knows
        // the tab is visible and, if it was paused, awaits its redraw, which holds this present.
        if hasPresented {
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.requestRedraw() } }
        } else {
            requestRedraw()
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    override func layout() {
        super.layout()
        updateDrawableSize()
    }

    var overlayState: SessionOverlayState? {
        didSet {
            agentPointer?.removeFromSuperview()
            agentPointer = nil
            if let overlayState {
                let pointer = AgentPointerView(state: overlayState, frame: bounds)
                pointer.autoresizingMask = [.width, .height]
                addSubview(pointer, positioned: .below, relativeTo: panIndicator)
                agentPointer = pointer
            }
        }
    }
    private var agentPointer: AgentPointerView?

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { desktopInput.becameFirstResponder() }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        desktopInput.focusOut()
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) { desktopInput.key(event, down: true) }
    override func keyUp(with event: NSEvent) { desktopInput.key(event, down: false) }
    override func flagsChanged(with event: NSEvent) { desktopInput.flagsChanged(event) }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        desktopInput.performKeyEquivalent(event) || super.performKeyEquivalent(with: event)
    }
    override func mouseMoved(with event: NSEvent) { moved(event) }
    override func mouseDragged(with event: NSEvent) { moved(event) }
    override func rightMouseDragged(with event: NSEvent) { moved(event) }
    override func otherMouseDragged(with event: NSEvent) { moved(event) }
    override func mouseDown(with event: NSEvent) { desktopInput.pointer(event, down: true) }
    override func mouseUp(with event: NSEvent) { released(event) }
    override func rightMouseDown(with event: NSEvent) { desktopInput.pointer(event, down: true) }
    override func rightMouseUp(with event: NSEvent) { released(event) }
    override func otherMouseDown(with event: NSEvent) { desktopInput.pointer(event, down: true) }
    override func otherMouseUp(with event: NSEvent) { released(event) }
    override func mouseExited(with event: NSEvent) {
        if NSEvent.pressedMouseButtons == 0 { stopPanning() }
    }

    private func moved(_ event: NSEvent) {
        desktopInput.pointer(event)
        updatePanning(at: convert(event.locationInWindow, from: nil))
    }

    private func released(_ event: NSEvent) {
        desktopInput.pointer(event, down: false)
        let point = convert(event.locationInWindow, from: nil)
        if bounds.contains(point) { updatePanning(at: point) } else { stopPanning() }
    }
    override func scrollWheel(with event: NSEvent) { desktopInput.scrollWheel(event) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let inputTrackingArea { removeTrackingArea(inputTrackingArea) }
        let area = NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self, userInfo: nil)
        addTrackingArea(area)
        inputTrackingArea = area
    }

    func apply(cursor: RemoteCursor) {
        remoteCursor = cursor
        window?.invalidateCursorRects(for: self)
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
        let geometry = geometry()
        guard input != nil, geometry.contentRect.width > 0 else { return }
        let scale = geometry.contentRect.width / remoteSize.width
        addCursorRect(geometry.contentRect.intersection(bounds), cursor: remoteCursor.cursor(pointsPerPixel: scale))
    }

    /// Maps this flipped view's points to top-left remote pixel coordinates.
    /// Letterbox bars, the exclusive right/bottom edges, and points outside the view, such as a drag past an edge
    /// over remote pixels that Actual Size keeps out of sight, return nil. No input is sent.
    func remotePoint(for viewPoint: NSPoint) -> CGPoint? {
        guard bounds.contains(viewPoint) else { return nil }
        // Work in flipped view points. AppKit's backing conversion can reverse Y
        // for a layer-backed view; the desktop's scale cancels the backing scale.
        return geometry().remotePoint(
            for: CGPoint(x: viewPoint.x - bounds.minX, y: viewPoint.y - bounds.minY)
        )
    }

    private func updateDrawableSize() {
        // Whole pixels, the size of the drawable texture the renderer places the desktop in.
        let backing = convertToBacking(bounds).size
        let size = CGSize(width: backing.width.rounded(), height: backing.height.rounded())
        let scale = window?.backingScaleFactor ?? 1
        guard size != metalLayer.drawableSize || scale != metalLayer.contentsScale else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = size
        CATransaction.commit()
        requestRedraw()
        window?.invalidateCursorRects(for: self)
        updateScreenElement()
    }

    @objc private func windowChanged(_ notification: Notification) { requestRedraw() }

    /// The desktop moved in the view: redraw it and move what follows it.
    private func placementChanged() {
        requestRedraw()
        window?.invalidateCursorRects(for: self)
        updateScreenElement()
        agentPointer?.needsLayout = true
    }

    // MARK: Panning

    /// Pans while the pointer is at an edge that has more of the remote screen beyond it.
    private func updatePanning(at point: NSPoint) {
        guard showsActualSize, sessionConnected else { return }
        func direction(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
            value < low + Self.panEdge ? -1 : value > high - Self.panEdge ? 1 : 0
        }
        panPointer = point
        panDirection = CGVector(dx: direction(point.x, bounds.minX, bounds.maxX), dy: direction(point.y, bounds.minY, bounds.maxY))
        guard nextPan() != pan else { return stopPanning() }
        guard panTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.panStep() }
        }
        RunLoop.main.add(timer, forMode: .common)
        panTimer = timer
    }

    private func nextPan() -> CGPoint {
        let step = CGPoint(x: pan.x + panDirection.dx * Self.panStep, y: pan.y + panDirection.dy * Self.panStep)
        return geometry(zoom: .actualSize(pan: step)).pan
    }

    private func panStep() {
        let next = nextPan()
        // Panning moves the remote pointer, so it stops once the window no longer takes the pointer.
        guard showsActualSize, next != pan, NSApp.isActive, window?.isKeyWindow == true else { return stopPanning() }
        pan = next
        placementChanged()
        panIndicator.flash(content: screenRect, in: bounds)
        // The remote pointer follows the local one, held to the part of the desktop in view, so a drag past an edge
        // or into a letterbox bar keeps its remote end at the visible edge.
        let visible = screenRect.intersection(bounds)
        guard !visible.isNull, visible.width >= 1, visible.height >= 1 else { return }
        let inside = NSPoint(
            x: min(max(panPointer.x, visible.minX), visible.maxX - 1), y: min(max(panPointer.y, visible.minY), visible.maxY - 1))
        desktopInput.pointer(at: inside)
    }

    private func stopPanning() {
        panTimer?.invalidate()
        panTimer = nil
    }

    private func requestRedraw() {
        redrawRevision += 1
        refresh()
    }

    private func wait(until deadline: DispatchTime) {
        waitingUntil = deadline
        DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self] in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    private func refresh() {
        guard frameUpdates != nil, let window, window.occlusionState.contains(.visible),
            !window.isMiniaturized, !isHiddenOrHasHiddenAncestor
        else {
            waitingUntil = nil
            hiddenRevision = renderer.desktop.revision
            return
        }
        let revision = redrawRevision
        let redraw = revision != submittedRedrawRevision
        // Until its first present the layer is empty, so that one goes out at once.
        if hasPresented, input?.awaitsRedraw == true {
            let frame = renderer.hasNewFrame
            guard redraw || frame else {
                waitingUntil = nil
                return
            }
            let now = DispatchTime.now()
            let arrived = frame && renderer.desktop.revision != hiddenRevision
            if waitingUntil == nil || arrived && !waitingForFrame {
                waitingForFrame = arrived
                holdEnds = now + Self.redrawHold
                wait(until: now + Self.redrawWait)
            }
            if let waitingUntil, now < waitingUntil { return }
            if waitingForFrame, now < holdEnds {
                wait(until: min(now + Self.redrawCheck, holdEnds))
                return
            }
        }
        hasPresented = true
        waitingUntil = nil
        let refreshRate = window.screen?.maximumFramesPerSecond ?? 60
        let interval = 1.0 / Double(refreshRate > 0 ? refreshRate : 60)
        renderer.present(on: metalLayer, zoom: zoom, redraw: redraw, interval: interval) { [weak self] size in
            guard let self else { return }
            if let size {
                if remoteSize != size {
                    remoteSize = size
                    agentPointer?.needsLayout = true
                    self.window?.invalidateCursorRects(for: self)
                    updateScreenElement()
                    NSAccessibility.post(element: screenElement, notification: .valueChanged)
                }
                submittedRedrawRevision = revision
            }
            // A frame or redraw can arrive while acquiring a drawable or on the GPU.
            // The renderer keeps one deferred request and reads the newest pending pixels.
            refresh()
        }
    }
}

// MARK: Accessibility

/// One element for the whole desktop. The remote computer's apps are pixels here, not accessibility
/// elements. Pressing or focusing it captures the keyboard the way a click does, without sending a click.
extension RemoteDesktopView {
    override func isAccessibilityFocused() -> Bool { window?.firstResponder === self }
    override func setAccessibilityFocused(_ focused: Bool) { onAccessibilityCapture?(focused) }

    override func accessibilityPerformPress() -> Bool {
        onAccessibilityCapture?(true)
        return true
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        let captured = isKeyboardCaptured
        return [
            NSAccessibilityCustomAction(name: captured ? "Release Keyboard Capture" : "Capture Keyboard") { [weak self] in
                self?.onAccessibilityCapture?(!captured)
                return true
            }
        ]
    }

    override func accessibilityChildren() -> [Any]? { (super.accessibilityChildren() ?? []) + [screenElement] }

    override func accessibilityHelp() -> String? {
        var help =
            "The remote computer's apps are not accessibility elements. Press or focus this desktop to capture the keyboard; Control-Option-Command-Escape releases it. Command acts as the Windows or Super key, Control as Control, and Option as Alt."
        let content = screenRect
        guard content.width > 0 else { return help + " The remote screen has not drawn yet." }
        let scale = content.width / remoteSize.width
        help +=
            " The remote screen is \(Int(remoteSize.width)) by \(Int(remoteSize.height)) pixels, drawn at x \(Self.number(content.minX)), y \(Self.number(content.minY)), \(Self.number(content.width)) by \(Self.number(content.height)) points in this view, at \(Self.number(scale)) points per pixel, from the top left. Remote x = (view x - \(Self.number(content.minX))) / \(Self.number(scale)), and remote y = (view y - \(Self.number(content.minY))) / \(Self.number(scale))."
        return help
    }

    /// The drawn remote screen in this view's flipped points, without letterbox bars.
    /// At Actual Size, part of it can be outside the view.
    var screenRect: CGRect { geometry().contentRect.offsetBy(dx: bounds.minX, dy: bounds.minY) }

    private func updateScreenElement() {
        screenElement.setAccessibilityIdentifier("remoteScreen-\(accessibilityTab.id.uuidString)")
        screenElement.setAccessibilityValue("\(Int(remoteSize.width))x\(Int(remoteSize.height))")
        screenElement.setAccessibilityFrameInParentSpace(screenRect)
    }

    /// Locale-independent, so agents can parse it.
    private static func number(_ value: CGFloat) -> String { String(format: "%g", Double(value)) }
}

/// Overlay scroll indicators along the bottom and right edges. They show which part of a remote screen larger than
/// the view is in sight, appear when it pans, and fade away.
@MainActor
private final class PanIndicatorView: NSView {
    private let bars = (horizontal: CALayer(), vertical: CALayer())
    private var generation = 0
    private static let thickness: CGFloat = 7
    private static let inset: CGFloat = 3

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        for bar in [bars.horizontal, bars.vertical] {
            bar.backgroundColor = NSColor(white: 0, alpha: 0.5).cgColor
            bar.borderColor = NSColor(white: 1, alpha: 0.5).cgColor
            bar.borderWidth = 1
            bar.cornerRadius = Self.thickness / 2
            bar.opacity = 0
            layer?.addSublayer(bar)
        }
    }

    required init?(coder: NSCoder) { fatalError("Use init()") }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Shows the indicators for `content` drawn in `bounds`, then fades them after a moment.
    func flash(content: CGRect, in bounds: CGRect) {
        guard content.width > 0, content.height > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let length = (width: bounds.width - Self.thickness - Self.inset * 3, height: bounds.height - Self.thickness - Self.inset * 3)
        place(
            bars.horizontal, shown: content.width > bounds.width,
            frame: CGRect(
                x: Self.inset + (bounds.minX - content.minX) / content.width * length.width, y: bounds.maxY - Self.inset - Self.thickness,
                width: bounds.width / content.width * length.width, height: Self.thickness))
        place(
            bars.vertical, shown: content.height > bounds.height,
            frame: CGRect(
                x: bounds.maxX - Self.inset - Self.thickness, y: Self.inset + (bounds.minY - content.minY) / content.height * length.height,
                width: Self.thickness, height: bounds.height / content.height * length.height))
        CATransaction.commit()
        generation += 1
        let shown = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == shown else { return }
                CATransaction.begin()
                CATransaction.setAnimationDuration(0.3)
                for bar in [self.bars.horizontal, self.bars.vertical] { bar.opacity = 0 }
                CATransaction.commit()
            }
        }
    }

    func hide() {
        generation += 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for bar in [bars.horizontal, bars.vertical] { bar.opacity = 0 }
        CATransaction.commit()
    }

    private func place(_ bar: CALayer, shown: Bool, frame: CGRect) {
        bar.opacity = shown ? 1 : 0
        if shown { bar.frame = frame }
    }
}
