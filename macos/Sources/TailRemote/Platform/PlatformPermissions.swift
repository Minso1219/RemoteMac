import AppKit
import ApplicationServices
import ScreenCaptureKit

enum PlatformPermissions {
    static func status() -> [String: Bool] {
        ["screen": CGPreflightScreenCaptureAccess(), "control": AXIsProcessTrusted()]
    }

    private static let screenPromptedKey = "TailRemote.screenPermissionPrompted"
    private static let controlPromptedKey = "TailRemote.controlPermissionPrompted"

    @MainActor static func request(_ name: String) -> Bool {
        switch name {
        case "screen":
            if CGPreflightScreenCaptureAccess() { return true }
            SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { _, _ in }
            if !UserDefaults.standard.bool(forKey: screenPromptedKey) {
                UserDefaults.standard.set(true, forKey: screenPromptedKey)
                return CGRequestScreenCaptureAccess()
            }
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
            return false
        case "control":
            if AXIsProcessTrusted() { return true }
            if !UserDefaults.standard.bool(forKey: controlPromptedKey) {
                UserDefaults.standard.set(true, forKey: controlPromptedKey)
                return AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
            }
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
            return false
        default:
            return false
        }
    }

    @MainActor static func resetAndRelaunch() {
        UserDefaults.standard.removeObject(forKey: screenPromptedKey)
        UserDefaults.standard.removeObject(forKey: controlPromptedKey)
        let bundleID = Bundle.main.bundleIdentifier ?? "com.minso.remotemac"
        let appPath = Bundle.main.bundleURL.path
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = [
            "-c",
            """
            sleep 0.4
            /usr/bin/tccutil reset Accessibility "$1" >/dev/null 2>&1 || true
            /usr/bin/tccutil reset ScreenCapture "$1" >/dev/null 2>&1 || true
            /usr/bin/open -n "$2" >/dev/null 2>&1 || /usr/bin/open "$2" >/dev/null 2>&1 || true
            """,
            "remotemac-tcc-reset",
            bundleID,
            appPath
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        NSApp.terminate(nil)
    }
}
