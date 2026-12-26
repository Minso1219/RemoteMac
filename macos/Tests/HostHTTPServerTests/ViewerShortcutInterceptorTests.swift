import CoreGraphics
import XCTest
@testable import TailRemote

final class ViewerShortcutInterceptorTests: XCTestCase {
    func testInterceptsSystemShortcuts() {
        let shortcuts: [(CGKeyCode, String, CGEventFlags, Int)] = [
            (0x30, "Tab", .maskCommand, 8),
            (0x30, "Tab", [.maskCommand, .maskShift], 9),
            (0x31, "Space", .maskCommand, 8),
            (0x31, "Space", .maskControl, 2),
            (0x31, "Space", .maskAlternate, 4),
            (0x0C, "KeyQ", .maskCommand, 8),
            (0x0D, "KeyW", .maskCommand, 8),
            (0x04, "KeyH", .maskCommand, 8),
            (0x2E, "KeyM", .maskCommand, 8),
            (0x2D, "KeyN", .maskCommand, 8),
            (0x11, "KeyT", .maskCommand, 8),
            (0x2B, "Comma", .maskCommand, 8),
            (0x2F, "Period", .maskCommand, 8),
            (0x32, "Backquote", .maskCommand, 8),
            (0x14, "Digit3", [.maskCommand, .maskShift], 9),
            (0x15, "Digit4", [.maskCommand, .maskShift], 9),
            (0x17, "Digit5", [.maskCommand, .maskShift], 9),
            (0x7B, "ArrowLeft", .maskControl, 2),
            (0x7C, "ArrowRight", .maskControl, 2),
            (0x7D, "ArrowDown", .maskControl, 2),
            (0x7E, "ArrowUp", .maskControl, 2)
        ]
        for (key, code, flags, modifiers) in shortcuts {
            XCTAssertEqual(decide(key, flags), .intercept(code: code, modifiers: modifiers))
        }
    }

    func testPassesThroughTypingEditingAndIMEKeys() {
        for key: CGKeyCode in [0x08, 0x09, 0x07, 0x00, 0x06, 0x01, 0x03] {
            XCTAssertEqual(decide(key, .maskCommand), .passThrough)
        }
        for key: CGKeyCode in [0x00, 0x30, 0x31, 0x66, 0x68, 0x7E, 0xFF] {
            XCTAssertEqual(decide(key, []), .passThrough)
        }
        XCTAssertEqual(decide(0x31, .maskShift), .passThrough)
        XCTAssertEqual(decide(0x14, .maskCommand), .passThrough)
        XCTAssertEqual(decide(0x7B, .maskAlternate), .passThrough)
    }

    func testPairedKeyUpUsesCurrentModifiers() {
        XCTAssertEqual(decide(0x30, [], down: false, active: [0x30]), .intercept(code: "Tab", modifiers: 0))
        XCTAssertEqual(decide(0x30, .maskCommand, down: false), .passThrough)
        XCTAssertEqual(decide(0xFF, [], down: false, active: [0xFF]), .passThrough)
    }

    func testEscapeHatchTogglesOnlyOnDownWithoutCommand() {
        let flags: CGEventFlags = [.maskControl, .maskAlternate]
        XCTAssertEqual(decide(0x35, flags), .toggleCapture)
        XCTAssertEqual(decide(0x35, flags.union(.maskCommand)), .passThrough)
        XCTAssertEqual(decide(0x35, .maskControl), .passThrough)
        XCTAssertEqual(decide(0x35, [], down: false, active: [0x35]), .passThrough)
    }

    func testDOMCodes() {
        XCTAssertEqual(ViewerShortcutPolicy.domCode(for: 0x00), "KeyA")
        XCTAssertEqual(ViewerShortcutPolicy.domCode(for: 0x35), "Escape")
        XCTAssertEqual(ViewerShortcutPolicy.domCode(for: 0x36), "MetaRight")
        XCTAssertEqual(ViewerShortcutPolicy.domCode(for: 0x4C), "NumpadEnter")
        XCTAssertEqual(ViewerShortcutPolicy.domCode(for: 0x5D), "IntlYen")
        XCTAssertEqual(ViewerShortcutPolicy.domCode(for: 0x7A), "F1")
        XCTAssertNil(ViewerShortcutPolicy.domCode(for: 0xFF))
    }

    func testModifierBits() {
        let modifiers: [(CGEventFlags, Int)] = [
            (.maskShift, 1), (.maskControl, 2), (.maskAlternate, 4),
            (.maskCommand, 8), (.maskAlphaShift, 16), (.maskSecondaryFn, 0)
        ]
        for (flag, bit) in modifiers {
            XCTAssertEqual(ViewerShortcutPolicy.modifierBits(from: flag), bit)
        }
        XCTAssertEqual(ViewerShortcutPolicy.modifierBits(from: []), 0)
        XCTAssertEqual(ViewerShortcutPolicy.modifierBits(from: modifiers.reduce([]) { $0.union($1.0) }), 31)
    }

    func testViewerCaptureStateDefaultsAndToggle() {
        var state = ViewerCaptureState()
        XCTAssertFalse(state.isCaptureDesired)
        XCTAssertTrue(state.shouldRunEventTap(viewerHasFocus: true, isAccessibilityTrusted: true))
        XCTAssertFalse(state.shouldInterceptShortcuts(viewerHasFocus: true, isAccessibilityTrusted: true))
        XCTAssertFalse(state.shouldRunEventTap(viewerHasFocus: false, isAccessibilityTrusted: true))
        XCTAssertFalse(state.shouldRunEventTap(viewerHasFocus: true, isAccessibilityTrusted: false))

        state.toggleCapture()
        XCTAssertTrue(state.windowedCaptureEnabled)
        XCTAssertTrue(state.shouldInterceptShortcuts(viewerHasFocus: true, isAccessibilityTrusted: true))

        state.setFullscreen(true)
        XCTAssertTrue(state.isFullscreen)
        XCTAssertTrue(state.fullscreenCaptureEnabled)
        XCTAssertTrue(state.isCaptureDesired)

        state.toggleCapture()
        XCTAssertFalse(state.fullscreenCaptureEnabled)
        XCTAssertFalse(state.isCaptureDesired)
        XCTAssertTrue(state.shouldRunEventTap(viewerHasFocus: true, isAccessibilityTrusted: true))

        state.setFullscreen(false)
        XCTAssertTrue(state.isCaptureDesired)

        state.setFullscreen(true)
        XCTAssertTrue(state.fullscreenCaptureEnabled)
        XCTAssertTrue(state.isCaptureDesired)
    }

    private func decide(
        _ key: CGKeyCode, _ flags: CGEventFlags, down: Bool = true, active: Set<CGKeyCode> = []
    ) -> ViewerShortcutDecision {
        ViewerShortcutPolicy.decide(keyCode: key, flags: flags, isKeyDown: down, activeInterceptedKeyCodes: active)
    }
}
