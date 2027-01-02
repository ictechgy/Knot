// SPDX-License-Identifier: GPL-3.0-only
import AVFoundation
import KnotNativeCore
import SwiftUI
import UIKit

/// The host's screen, and every way to touch it.
struct IOSTouchCanvas: UIViewRepresentable {
    @ObservedObject var model: IOSViewerModel
    func makeUIView(context: Context) -> IOSCanvasView { IOSCanvasView(model: model) }
    func updateUIView(_ view: IOSCanvasView, context: Context) { view.refresh() }
    static func dismantleUIView(_ view: IOSCanvasView, coordinator: ()) { view.detach() }
}

final class IOSCanvasView: UIView, UIKeyInput, UIPointerInteractionDelegate, UIGestureRecognizerDelegate {
    private let model: IOSViewerModel
    private var mode: MobilePointerMode
    private var trackpad = MobileTrackpadTranslator()
    private var direct = MobileDirectTouchTranslator()
    private var keys = HIDKeyOwnership()
    private var fingers: [UITouch] = []
    /// The first touch after a pause only resumes input. The host never sees it.
    private var swallowsGesture = false
    private var mouseButton: UInt8?
    private var mousePoint = MobileHostPoint(x: 32768, y: 32768)
    private var deadline: Task<Void, Never>?, keyRepeat: Task<Void, Never>?
    private var keyboardShown = false
    private let cursor = CAShapeLayer()
    private let noKeyboard = UIView(frame: .zero)

    init(model: IOSViewerModel) {
        self.model = model; mode = model.pointerMode
        super.init(frame: .zero)
        backgroundColor = .black
        isMultipleTouchEnabled = true
        layer.addSublayer(model.renderer.layer)
        let arrow = UIBezierPath()
        for (index, point) in [(0, 0), (0, 17), (4, 13), (7, 20), (10, 19), (7, 12), (12, 12)].enumerated() {
            let point = CGPoint(x: point.0, y: point.1)
            if index == 0 { arrow.move(to: point) } else { arrow.addLine(to: point) }
        }
        arrow.close()
        cursor.path = arrow.cgPath; cursor.fillColor = UIColor.white.cgColor; cursor.strokeColor = UIColor.black.cgColor
        layer.addSublayer(cursor)
        addInteraction(UIPointerInteraction(delegate: self))
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hover)))
        let wheel = UIPanGestureRecognizer(target: self, action: #selector(scroll))
        wheel.allowedScrollTypesMask = .all
        wheel.allowedTouchTypes = [] // A wheel or an iPad trackpad only. Fingers go through the translators.
        wheel.delegate = self
        addGestureRecognizer(wheel)
        isAccessibilityElement = true
        accessibilityLabel = "호스트 화면"
        accessibilityTraits = .allowsDirectInteraction
        NotificationCenter.default.addObserver(self, selector: #selector(resignActive), name: UIApplication.willResignActiveNotification, object: nil)
        model.onInputReset = { [weak self] in self?.forgetInput() }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        UIApplication.shared.isIdleTimerDisabled = window != nil // Watching a screen is not idling.
        if window != nil { becomeFirstResponder() } else { releaseAll() }
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        model.renderer.layer.frame = bounds
        CATransaction.commit()
        placeCursor()
    }
    func refresh() {
        trackpad.hostOS = model.hostOS; direct.hostOS = model.hostOS
        if mode != model.pointerMode { releaseGestures(); mode = model.pointerMode }
        if keyboardShown != model.showsSoftKeyboard {
            keyboardShown = model.showsSoftKeyboard
            if isFirstResponder { reloadInputViews() } else { becomeFirstResponder() }
        }
        placeCursor()
    }
    func detach() {
        releaseAll()
        model.onInputReset = nil
        UIApplication.shared.isIdleTimerDisabled = false
        model.renderer.layer.removeFromSuperlayer()
    }

    private var viewport: MobileViewportRect? {
        MobileViewportRect(viewWidth: bounds.width, viewHeight: bounds.height,
                           contentWidth: model.videoSize.width, contentHeight: model.videoSize.height)
    }
    /// A Mac host draws its own cursor into the picture. A Windows host does not.
    private func placeCursor() {
        cursor.isHidden = mode != .trackpad || model.hostOS == .macos || model.phase != .streaming
        guard !cursor.isHidden, let point = viewport?.viewPoint(trackpad.cursor) else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        cursor.position = CGPoint(x: point.x, y: point.y)
        CATransaction.commit()
    }
    private func send(_ packets: [Packet]) { for packet in packets { model.send(packet) } }

    // MARK: Letting go

    @objc private func resignActive() { releaseAll(); model.releaseInput() }
    private func releaseGestures() {
        send(trackpad.releaseAll() + direct.releaseAll())
        if let mouseButton { send([try? Input.pointer(action: mouseButton + 1, x: mousePoint.x, y: mousePoint.y)].compactMap { $0 }) }
        mouseButton = nil
        deadline?.cancel(); deadline = nil
    }
    private func releaseAll() { releaseGestures(); send(keys.releaseAll()); stopRepeating() }
    /// The host already let go of everything, so only the local record is cleared.
    private func forgetInput() {
        _ = trackpad.releaseAll(); _ = direct.releaseAll(); _ = keys.releaseAll()
        mouseButton = nil; deadline?.cancel(); deadline = nil; stopRepeating()
    }

    // MARK: Fingers

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if !isFirstResponder { becomeFirstResponder() }
        if model.inputPaused { swallowsGesture = true; model.recoverInput() }
        for touch in touches where touch.type == .indirectPointer { press(touch, event) }
        let landed = touches.filter { $0.type != .indirectPointer }
        guard !landed.isEmpty else { return }
        fingers += landed
        track(event)
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches where touch.type == .indirectPointer { point(touch.location(in: self)) }
        if touches.contains(where: { $0.type != .indirectPointer }) { track(event) }
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches where touch.type == .indirectPointer { point(touch.location(in: self)); releaseMouse() }
        let lifted = touches.filter { $0.type != .indirectPointer }
        guard let last = lifted.first else { return }
        fingers.removeAll { lifted.contains($0) }
        track(event, at: last.location(in: self))
    }
    /// The system took the gesture over. What was held is released and nothing is clicked.
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        releaseGestures()
        fingers.removeAll { touches.contains($0) }
        if fingers.isEmpty { track(event, at: .zero) }
    }

    /// Feeds the number of fingers and their centre to the current mode's translator.
    private func track(_ event: UIEvent?, at lifted: CGPoint = .zero) {
        defer { if fingers.isEmpty { swallowsGesture = false } }
        guard !swallowsGesture, let viewport else { return }
        let places = fingers.map { $0.location(in: self) }, count = Double(max(1, places.count))
        let centre = places.isEmpty ? lifted
            : CGPoint(x: places.reduce(0) { $0 + $1.x } / count, y: places.reduce(0) { $0 + $1.y } / count)
        // When the touch happened, not when a busy main thread got around to it.
        let age = event.map { max(0, ProcessInfo.processInfo.systemUptime - $0.timestamp) } ?? 0
        let frame = MobileTouchFrame(fingers: fingers.count, x: centre.x, y: centre.y, at: .now - .seconds(age))
        switch mode {
        case .trackpad: send(trackpad.touch(frame, in: viewport)); placeCursor()
        case .directTouch: send(direct.touch(frame, in: viewport))
        }
        schedule()
    }
    /// Long presses and tap releases happen without any finger moving.
    private func schedule() {
        deadline?.cancel()
        guard let next = mode == .trackpad ? trackpad.nextDeadline : direct.nextDeadline else { deadline = nil; return }
        deadline = Task { [weak self] in
            try? await Task.sleep(until: next)
            guard !Task.isCancelled, let self else { return }
            send(mode == .trackpad ? trackpad.tick(now: .now) : direct.tick(now: .now))
        }
    }

    // MARK: Mouse or iPad trackpad

    private func point(_ location: CGPoint) {
        guard let point = viewport?.hostPoint(x: location.x, y: location.y), point != mousePoint,
              let packet = try? Input.pointer(action: 0, x: point.x, y: point.y) else { return }
        mousePoint = point
        model.send(packet)
    }
    private func press(_ touch: UITouch, _ event: UIEvent?) {
        guard !swallowsGesture, mouseButton == nil, viewport?.contains(x: touch.location(in: self).x, y: touch.location(in: self).y) == true else { return }
        point(touch.location(in: self))
        let action: UInt8 = event?.buttonMask.contains(.secondary) == true ? 3 : 1
        guard let packet = try? Input.pointer(action: action, x: mousePoint.x, y: mousePoint.y), model.send(packet) else { return }
        mouseButton = action
    }
    private func releaseMouse() {
        guard let mouseButton, let packet = try? Input.pointer(action: mouseButton + 1, x: mousePoint.x, y: mousePoint.y) else { return }
        self.mouseButton = nil
        model.send(packet)
    }
    @objc private func hover(_ gesture: UIHoverGestureRecognizer) {
        if gesture.state == .began || gesture.state == .changed { point(gesture.location(in: self)) }
    }
    @objc private func scroll(_ gesture: UIPanGestureRecognizer) {
        let moved = gesture.translation(in: self)
        gesture.setTranslation(.zero, in: self)
        if let packet = MobileScroll.packet(dx: moved.x, dy: moved.y, hostOS: model.hostOS) { model.send(packet) }
    }
    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        model.hostOS == .macos ? .hidden() : nil // One cursor is enough.
    }

    // MARK: Hardware keyboard

    override var canBecomeFirstResponder: Bool { true }
    override func resignFirstResponder() -> Bool {
        send(keys.releaseAll()); stopRepeating()
        let resigned = super.resignFirstResponder()
        // The keyboard's own dismiss key lands here, possibly inside a view update.
        if resigned, keyboardShown { Task { [model] in model.showsSoftKeyboard = false } }
        return resigned
    }
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        // On a Windows host Command stands in for Control, as in the Mac viewer.
        let packets = presses.compactMap { press in
            press.key.flatMap { keys.press(UInt16(truncatingIfNeeded: $0.keyCode.rawValue), commandAsControl: model.hostOS != .macos) }
        }
        guard !packets.isEmpty else { return super.pressesBegan(presses, with: event) }
        send(packets); startRepeating()
    }
    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) { releaseKeys(presses) { super.pressesEnded($0, with: event) } }
    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) { releaseKeys(presses) { super.pressesCancelled($0, with: event) } }
    private func releaseKeys(_ presses: Set<UIPress>, otherwise: (Set<UIPress>) -> Void) {
        let owned = presses.filter { $0.key.map { keys.owns(UInt16(truncatingIfNeeded: $0.keyCode.rawValue)) } ?? false }
        send(owned.compactMap { $0.key.flatMap { keys.release(UInt16(truncatingIfNeeded: $0.keyCode.rawValue)) } })
        stopRepeating()
        if owned.count < presses.count { otherwise(presses.subtracting(owned)) }
    }
    private func startRepeating() {
        stopRepeating()
        guard keys.repeatPacket() != nil else { return }
        keyRepeat = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            while !Task.isCancelled, let self, let packet = keys.repeatPacket(), model.send(packet) {
                try? await Task.sleep(for: .milliseconds(45))
            }
        }
    }
    private func stopRepeating() { keyRepeat?.cancel(); keyRepeat = nil }

    // MARK: Soft keyboard

    /// Staying first responder keeps the hardware keyboard working, so an empty view
    /// stands in for the soft keyboard until the person asks for it.
    override var inputView: UIView? { keyboardShown ? nil : noKeyboard }
    var hasText: Bool { true }
    var autocorrectionType: UITextAutocorrectionType { get { .no } set {} }
    var autocapitalizationType: UITextAutocapitalizationType { get { .none } set {} }
    var spellCheckingType: UITextSpellCheckingType { get { .no } set {} }
    var smartQuotesType: UITextSmartQuotesType { get { .no } set {} }
    var smartDashesType: UITextSmartDashesType { get { .no } set {} }

    func insertText(_ text: String) {
        switch text {
        case "\n": tapKey(0x28)
        case "\t": tapKey(0x2b)
        default: if let packet = try? Input.text(text) { model.send(packet) }
        }
    }
    func deleteBackward() { tapKey(0x2a) }
    private func tapKey(_ usage: UInt16) {
        guard !keys.owns(usage) else { return }
        send([keys.press(usage), keys.release(usage)].compactMap { $0 })
    }
}
