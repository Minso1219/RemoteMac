import CoreGraphics
import Foundation

enum ViewerShortcutDecision: Equatable {
    case passThrough
    case intercept(code: String, modifiers: Int)
    case toggleCapture
}

struct ViewerCaptureState: Equatable {
    var windowedCaptureEnabled = false
    var fullscreenCaptureEnabled = true
    var isFullscreen = false

    var isCaptureDesired: Bool {
        isFullscreen ? fullscreenCaptureEnabled : windowedCaptureEnabled
    }

    mutating func setFullscreen(_ fullscreen: Bool) {
        isFullscreen = fullscreen
        if fullscreen {
            fullscreenCaptureEnabled = true
        }
    }

    mutating func toggleCapture() {
        if isFullscreen {
            fullscreenCaptureEnabled.toggle()
        } else {
            windowedCaptureEnabled.toggle()
        }
    }

    func shouldRunEventTap(viewerHasFocus: Bool, isAccessibilityTrusted: Bool) -> Bool {
        viewerHasFocus && isAccessibilityTrusted
    }

    func shouldInterceptShortcuts(viewerHasFocus: Bool, isAccessibilityTrusted: Bool) -> Bool {
        viewerHasFocus && isAccessibilityTrusted && isCaptureDesired
    }
}

enum ViewerShortcutPolicy {
    static func modifierBits(from flags: CGEventFlags) -> Int {
        (flags.contains(.maskShift) ? 1 : 0) |
        (flags.contains(.maskControl) ? 2 : 0) |
        (flags.contains(.maskAlternate) ? 4 : 0) |
        (flags.contains(.maskCommand) ? 8 : 0) |
        (flags.contains(.maskAlphaShift) ? 16 : 0)
    }

    private static let codes: [CGKeyCode: String] = [
        0x00: "KeyA", 0x01: "KeyS", 0x02: "KeyD", 0x03: "KeyF",
        0x04: "KeyH", 0x05: "KeyG", 0x06: "KeyZ", 0x07: "KeyX",
        0x08: "KeyC", 0x09: "KeyV", 0x0A: "IntlBackslash", 0x0B: "KeyB",
        0x0C: "KeyQ", 0x0D: "KeyW", 0x0E: "KeyE", 0x0F: "KeyR",
        0x10: "KeyY", 0x11: "KeyT", 0x12: "Digit1", 0x13: "Digit2",
        0x14: "Digit3", 0x15: "Digit4", 0x16: "Digit6", 0x17: "Digit5",
        0x18: "Equal", 0x19: "Digit9", 0x1A: "Digit7", 0x1B: "Minus",
        0x1C: "Digit8", 0x1D: "Digit0", 0x1E: "BracketRight", 0x1F: "KeyO",
        0x20: "KeyU", 0x21: "BracketLeft", 0x22: "KeyI", 0x23: "KeyP",
        0x24: "Enter", 0x25: "KeyL", 0x26: "KeyJ", 0x27: "Quote",
        0x28: "KeyK", 0x29: "Semicolon", 0x2A: "Backslash", 0x2B: "Comma",
        0x2C: "Slash", 0x2D: "KeyN", 0x2E: "KeyM", 0x2F: "Period",
        0x30: "Tab", 0x31: "Space", 0x32: "Backquote", 0x33: "Backspace",
        0x35: "Escape", 0x36: "MetaRight", 0x37: "MetaLeft", 0x38: "ShiftLeft",
        0x39: "CapsLock", 0x3A: "AltLeft", 0x3B: "ControlLeft", 0x3C: "ShiftRight",
        0x3D: "AltRight", 0x3E: "ControlRight", 0x3F: "Fn",
        0x40: "F17", 0x41: "NumpadDecimal", 0x43: "NumpadMultiply",
        0x45: "NumpadAdd", 0x47: "NumLock", 0x48: "AudioVolumeUp",
        0x49: "AudioVolumeDown", 0x4A: "AudioVolumeMute", 0x4B: "NumpadDivide",
        0x4C: "NumpadEnter", 0x4E: "NumpadSubtract", 0x4F: "F18", 0x50: "F19",
        0x51: "NumpadEqual", 0x52: "Numpad0", 0x53: "Numpad1", 0x54: "Numpad2",
        0x55: "Numpad3", 0x56: "Numpad4", 0x57: "Numpad5", 0x58: "Numpad6",
        0x59: "Numpad7", 0x5A: "F20", 0x5B: "Numpad8", 0x5C: "Numpad9",
        0x5D: "IntlYen", 0x5E: "IntlRo", 0x5F: "NumpadComma",
        0x60: "F5", 0x61: "F6", 0x62: "F7", 0x63: "F3",
        0x64: "F8", 0x65: "F9", 0x66: "Lang2", 0x67: "F11",
        0x68: "Lang1", 0x69: "F13", 0x6A: "F16", 0x6B: "F14",
        0x6D: "F10", 0x6F: "F12", 0x71: "F15", 0x72: "Insert",
        0x73: "Home", 0x74: "PageUp", 0x75: "Delete", 0x76: "F4",
        0x77: "End", 0x78: "F2", 0x79: "PageDown", 0x7A: "F1",
        0x7B: "ArrowLeft", 0x7C: "ArrowRight", 0x7D: "ArrowDown", 0x7E: "ArrowUp"
    ]

    static func domCode(for keyCode: CGKeyCode) -> String? {
        codes[keyCode]
    }

    static func decide(
        keyCode: CGKeyCode,
        flags: CGEventFlags,
        isKeyDown: Bool,
        activeInterceptedKeyCodes: Set<CGKeyCode>
    ) -> ViewerShortcutDecision {
        let command = flags.contains(.maskCommand)
        let control = flags.contains(.maskControl)
        let option = flags.contains(.maskAlternate)
        if keyCode == 0x35 {
            // The interceptor consumes the escape hatch's key-up without forwarding it.
            return isKeyDown && control && option && !command ? .toggleCapture : .passThrough
        }
        guard let code = domCode(for: keyCode) else { return .passThrough }

        let intercept: Bool
        if !isKeyDown {
            intercept = activeInterceptedKeyCodes.contains(keyCode)
        } else {
            switch keyCode {
            case 0x30, 0x0C, 0x0D, 0x04, 0x2E, 0x2D, 0x11, 0x2B, 0x2F, 0x32:
                intercept = command
            case 0x31:
                intercept = command || control || option
            case 0x14, 0x15, 0x17:
                intercept = command && flags.contains(.maskShift)
            case 0x7B...0x7E:
                intercept = control
            default:
                intercept = false
            }
        }
        return intercept ? .intercept(code: code, modifiers: modifierBits(from: flags)) : .passThrough
    }
}

@MainActor
final class ViewerShortcutInterceptor {
    var isCaptureActive = false
    var shouldIntercept: () -> Bool = { false }
    var onKey: ((Bool, String, Int, Bool) -> Void)?
    var onToggleCapture: (() -> Void)?
    var onTapDisabled: (() -> Void)?

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var activeInterceptedKeyCodes: Set<CGKeyCode> = []
    private var escapeKeySwallowed = false

    func start() -> Bool {
        guard tap == nil else { return true }
        let mask = [CGEventType.keyDown, .keyUp].reduce(CGEventMask(0)) {
            $0 | (1 << $1.rawValue)
        }
        guard let newTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                // The source is installed only on the main run loop.
                return MainActor.assumeIsolated {
                    Unmanaged<ViewerShortcutInterceptor>.fromOpaque(context).takeUnretainedValue()
                        .handle(type: type, event: event)
                }
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }
        guard let newSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, newTap, 0) else {
            CFMachPortInvalidate(newTap)
            return false
        }
        tap = newTap
        source = newSource
        CFRunLoopAddSource(CFRunLoopGetMain(), newSource, .commonModes)
        CGEvent.tapEnable(tap: newTap, enable: true)
        return true
    }

    func stop() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        source = nil
        tap = nil
        activeInterceptedKeyCodes.removeAll()
        escapeKeySwallowed = false
        isCaptureActive = false
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            activeInterceptedKeyCodes.removeAll()
            escapeKeySwallowed = false
            onTapDisabled?()
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard shouldIntercept() else { return Unmanaged.passUnretained(event) }

        let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
        let isKeyDown = type == .keyDown
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        if keyCode == 0x35, escapeKeySwallowed {
            if !isKeyDown { escapeKeySwallowed = false }
            return nil
        }

        let alreadyIntercepted = activeInterceptedKeyCodes.contains(keyCode)
        // Repeats belong to the intercepted press even if a modifier has since been released.
        let decision = ViewerShortcutPolicy.decide(
            keyCode: keyCode,
            flags: event.flags,
            isKeyDown: isKeyDown && !(isRepeat && alreadyIntercepted),
            activeInterceptedKeyCodes: activeInterceptedKeyCodes
        )
        switch decision {
        case .toggleCapture:
            // Keep the escape hatch available when capture is off in the focused viewer.
            escapeKeySwallowed = true
            if !isRepeat { onToggleCapture?() }
            return nil
        case .intercept(let code, let modifiers):
            if isKeyDown {
                guard isCaptureActive else {
                    return alreadyIntercepted ? nil : Unmanaged.passUnretained(event)
                }
                activeInterceptedKeyCodes.insert(keyCode)
            } else {
                activeInterceptedKeyCodes.remove(keyCode)
            }
            if isCaptureActive || (!isKeyDown && alreadyIntercepted) {
                onKey?(isKeyDown, code, modifiers, isRepeat)
            }
            return nil
        case .passThrough:
            return Unmanaged.passUnretained(event)
        }
    }
}
