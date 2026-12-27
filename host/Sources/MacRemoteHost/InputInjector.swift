import Foundation
import CoreGraphics
import ApplicationServices

final class InputInjector {
    private let lock = NSLock()
    private var displayID: CGDirectDisplayID
    private var pressedButtons: Set<Int> = []
    private var pressedKeyCodes: Set<UInt16> = []
    private var activeFlags: CGEventFlags = []

    private var lastClickTime: TimeInterval = 0
    private var lastClickPos: CGPoint = .zero
    private var lastClickButton: Int = -1
    private var clickState: Int64 = 1
    private var lastInputNs: Int64 = 0

    private let eventSource: CGEventSource? = CGEventSource(stateID: .hidSystemState)

    init(displayID: CGDirectDisplayID = CGMainDisplayID()) {
        self.displayID = displayID
        self.lastInputNs = Int64(DispatchTime.now().uptimeNanoseconds)
    }

    func secondsSinceLastInput() -> TimeInterval {
        let now = Int64(DispatchTime.now().uptimeNanoseconds)
        let last = lock.withLock { lastInputNs }
        return max(0, Double(now &- last) / 1_000_000_000.0)
    }

    private func touchInputLocked() {
        lastInputNs = Int64(DispatchTime.now().uptimeNanoseconds)
    }

    func setDisplayID(_ id: CGDirectDisplayID) {
        lock.lock()
        self.displayID = id
        lock.unlock()
    }

    func handleBinaryPacket(_ data: Data) {
        guard !data.isEmpty else { return }
        let bytes = [UInt8](data)
        let type = bytes[0]

        switch type {
        case 0x01: // Mouse Move Absolute: [u8 type, u8 mask, f32 xNorm, f32 yNorm]
            guard bytes.count >= 10 else { return }
            let x = readFloat32LE(bytes, offset: 2)
            let y = readFloat32LE(bytes, offset: 6)
            moveMouseAbsolute(xNorm: Double(x), yNorm: Double(y))

        case 0x02: // Mouse Move Relative: [u8 type, u8 mask, f32 dx, f32 dy]
            guard bytes.count >= 10 else { return }
            let dx = readFloat32LE(bytes, offset: 2)
            let dy = readFloat32LE(bytes, offset: 6)
            moveMouseRelative(dx: Double(dx), dy: Double(dy))

        case 0x03: // Mouse Button: [u8 type, u8 btn, u8 down, f32 xNorm, f32 yNorm]
            guard bytes.count >= 11 else { return }
            let btn = Int(bytes[1])
            let isDown = bytes[2] != 0
            let x = readFloat32LE(bytes, offset: 3)
            let y = readFloat32LE(bytes, offset: 7)
            mouseButton(button: btn, down: isDown, xNorm: Double(x), yNorm: Double(y))

        case 0x04: // Scroll: [u8 type, u8 isPixel, f32 dx, f32 dy]
            guard bytes.count >= 10 else { return }
            let isPixel = bytes[1] != 0
            let dx = readFloat32LE(bytes, offset: 2)
            let dy = readFloat32LE(bytes, offset: 6)
            scroll(dx: Double(dx), dy: Double(dy), isPixel: isPixel)

        default:
            break
        }
    }

    func moveMouseAbsolute(xNorm: Double, yNorm: Double) {
        lock.withLock { touchInputLocked() }
        guard AXIsProcessTrusted() else { return }
        lock.lock()
        let pt = pointInDisplay(xNorm: xNorm, yNorm: yNorm)
        let mouseType: CGEventType
        let cgBtn: CGMouseButton
        if pressedButtons.contains(0) {
            mouseType = .leftMouseDragged
            cgBtn = .left
        } else if pressedButtons.contains(2) {
            mouseType = .rightMouseDragged
            cgBtn = .right
        } else if pressedButtons.contains(1) {
            mouseType = .otherMouseDragged
            cgBtn = .center
        } else {
            mouseType = .mouseMoved
            cgBtn = .left
        }
        let flags = activeFlags
        lock.unlock()

        if let ev = CGEvent(mouseEventSource: eventSource, mouseType: mouseType, mouseCursorPosition: pt, mouseButton: cgBtn) {
            ev.flags = flags
            ev.post(tap: .cghidEventTap)
        }
    }

    func moveMouseRelative(dx: Double, dy: Double) {
        lock.withLock { touchInputLocked() }
        guard AXIsProcessTrusted() else { return }
        lock.lock()
        let bounds = CGDisplayBounds(displayID)
        let current = CGEvent(source: nil)?.location ?? CGPoint(x: bounds.midX, y: bounds.midY)
        let nx = min(max(bounds.minX, current.x + dx), bounds.maxX - 1)
        let ny = min(max(bounds.minY, current.y + dy), bounds.maxY - 1)
        let pt = CGPoint(x: nx, y: ny)

        let mouseType: CGEventType
        let cgBtn: CGMouseButton
        if pressedButtons.contains(0) {
            mouseType = .leftMouseDragged
            cgBtn = .left
        } else if pressedButtons.contains(2) {
            mouseType = .rightMouseDragged
            cgBtn = .right
        } else if pressedButtons.contains(1) {
            mouseType = .otherMouseDragged
            cgBtn = .center
        } else {
            mouseType = .mouseMoved
            cgBtn = .left
        }
        let flags = activeFlags
        lock.unlock()

        if let ev = CGEvent(mouseEventSource: eventSource, mouseType: mouseType, mouseCursorPosition: pt, mouseButton: cgBtn) {
            ev.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx.rounded()))
            ev.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy.rounded()))
            ev.flags = flags
            ev.post(tap: .cghidEventTap)
        }
    }

    func mouseButton(button: Int, down: Bool, xNorm: Double, yNorm: Double) {
        lock.withLock { touchInputLocked() }
        guard AXIsProcessTrusted() else { return }
        lock.lock()
        let pt = pointInDisplay(xNorm: xNorm, yNorm: yNorm)
        if down {
            pressedButtons.insert(button)
            let now = ProcessInfo.processInfo.systemUptime
            let dist = hypot(pt.x - lastClickPos.x, pt.y - lastClickPos.y)
            if button == lastClickButton && (now - lastClickTime) < 0.45 && dist < 8 {
                clickState = min(3, clickState + 1)
            } else {
                clickState = 1
            }
            lastClickTime = now
            lastClickPos = pt
            lastClickButton = button
        } else {
            pressedButtons.remove(button)
        }
        let currentClickState = clickState
        let flags = activeFlags
        lock.unlock()

        let (evType, cgBtn): (CGEventType, CGMouseButton) = switch (button, down) {
        case (0, true): (.leftMouseDown, .left)
        case (0, false): (.leftMouseUp, .left)
        case (2, true): (.rightMouseDown, .right)
        case (2, false): (.rightMouseUp, .right)
        case (1, true): (.otherMouseDown, .center)
        case (1, false): (.otherMouseUp, .center)
        default: (down ? .leftMouseDown : .leftMouseUp, .left)
        }

        if let ev = CGEvent(mouseEventSource: eventSource, mouseType: evType, mouseCursorPosition: pt, mouseButton: cgBtn) {
            ev.setIntegerValueField(.mouseEventClickState, value: currentClickState)
            ev.flags = flags
            ev.post(tap: .cghidEventTap)
        }
    }

    func scroll(dx: Double, dy: Double, isPixel: Bool) {
        lock.withLock { touchInputLocked() }
        guard AXIsProcessTrusted() else { return }
        // Browser deltaY > 0 means scroll down; CGEvent wheel1 < 0 means scroll down
        let scale = isPixel ? 1.0 : 3.0
        let vY = Int32((-dy * scale).rounded())
        let vX = Int32((-dx * scale).rounded())
        if vX == 0 && vY == 0 { return }

        if let ev = CGEvent(
            scrollWheelEvent2Source: eventSource,
            units: isPixel ? .pixel : .line,
            wheelCount: 2,
            wheel1: vY,
            wheel2: vX,
            wheel3: 0
        ) {
            ev.post(tap: .cghidEventTap)
        }
    }

    func keyEvent(keyCode: UInt16, down: Bool, shift: Bool, ctrl: Bool, alt: Bool, meta: Bool) {
        lock.withLock { touchInputLocked() }
        guard AXIsProcessTrusted() else { return }
        lock.lock()
        var flags: CGEventFlags = []
        if shift { flags.insert(.maskShift) }
        if ctrl { flags.insert(.maskControl) }
        if alt { flags.insert(.maskAlternate) }
        if meta { flags.insert(.maskCommand) }
        activeFlags = flags
        if down {
            pressedKeyCodes.insert(keyCode)
        } else {
            pressedKeyCodes.remove(keyCode)
        }
        lock.unlock()

        if let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: CGKeyCode(keyCode), keyDown: down) {
            ev.flags = flags
            ev.post(tap: .cghidEventTap)
        }
    }

    func injectUnicodeText(_ text: String) {
        lock.withLock { touchInputLocked() }
        guard AXIsProcessTrusted(), !text.isEmpty else { return }
        let utf16 = Array(text.utf16)
        if let downEv = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: true) {
            downEv.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
            downEv.post(tap: .cghidEventTap)
        }
        if let upEv = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: false) {
            upEv.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
            upEv.post(tap: .cghidEventTap)
        }
    }

    func releaseAll() {
        lock.lock()
        let keys = pressedKeyCodes
        let buttons = pressedButtons
        pressedKeyCodes.removeAll()
        pressedButtons.removeAll()
        activeFlags = []
        let pt = pointInDisplay(xNorm: 0.5, yNorm: 0.5)
        lock.unlock()

        guard AXIsProcessTrusted() else { return }
        for k in keys {
            if let ev = CGEvent(keyboardEventSource: eventSource, virtualKey: CGKeyCode(k), keyDown: false) {
                ev.post(tap: .cghidEventTap)
            }
        }
        for b in buttons {
            let (evType, cgBtn): (CGEventType, CGMouseButton) = switch b {
            case 2: (.rightMouseUp, .right)
            case 1: (.otherMouseUp, .center)
            default: (.leftMouseUp, .left)
            }
            if let ev = CGEvent(mouseEventSource: eventSource, mouseType: evType, mouseCursorPosition: pt, mouseButton: cgBtn) {
                ev.post(tap: .cghidEventTap)
            }
        }
    }

    private func pointInDisplay(xNorm: Double, yNorm: Double) -> CGPoint {
        let bounds = CGDisplayBounds(displayID)
        let cx = min(max(0.0, xNorm), 1.0)
        let cy = min(max(0.0, yNorm), 1.0)
        return CGPoint(
            x: bounds.origin.x + cx * bounds.width,
            y: bounds.origin.y + cy * bounds.height
        )
    }

    private func readFloat32LE(_ bytes: [UInt8], offset: Int) -> Float {
        let raw = UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
        return Float(bitPattern: raw)
    }
}
