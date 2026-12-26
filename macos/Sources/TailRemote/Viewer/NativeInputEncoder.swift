import CoreGraphics
import Foundation

enum NativeInputOpcode {
    static let mouseMove: UInt8 = 0x01
    static let mouseDown: UInt8 = 0x02
    static let mouseUp: UInt8 = 0x03
    static let wheel: UInt8 = 0x04
    static let keyDown: UInt8 = 0x05
    static let keyUp: UInt8 = 0x06
}

enum NativeMagnifyPhase: String {
    case begin
    case change
    case end
}

/// Encodes native macOS input events in the same wire formats as the web viewer.
final class NativeInputEncoder {
    private var pointerSeq: UInt32 = 0

    func nextPointerSeq() -> UInt32 {
        pointerSeq &+= 1
        if pointerSeq == 0 { pointerSeq = 1 }
        return pointerSeq
    }

    static func clampU16(_ normalized: Double) -> UInt16 {
        let clamped = max(0.0, min(1.0, normalized.isFinite ? normalized : 0.0))
        return UInt16((clamped * 65535.0).rounded())
    }

    func encodeMouseMove(x: Double, y: Double, modifiers: Int) -> Data {
        var data = Data(count: 10)
        let ux = Self.clampU16(x).littleEndian
        let uy = Self.clampU16(y).littleEndian
        let seq = nextPointerSeq().littleEndian
        data[0] = NativeInputOpcode.mouseMove
        data[1] = UInt8(modifiers & 0xFF)
        withUnsafeBytes(of: ux) { data.replaceSubrange(2..<4, with: $0) }
        withUnsafeBytes(of: uy) { data.replaceSubrange(4..<6, with: $0) }
        withUnsafeBytes(of: seq) { data.replaceSubrange(6..<10, with: $0) }
        return data
    }

    func encodeMouseButton(down: Bool, button: Int, x: Double, y: Double, modifiers: Int) -> Data {
        var data = Data(count: 11)
        let ux = Self.clampU16(x).littleEndian
        let uy = Self.clampU16(y).littleEndian
        let seq = nextPointerSeq().littleEndian
        data[0] = down ? NativeInputOpcode.mouseDown : NativeInputOpcode.mouseUp
        data[1] = UInt8(modifiers & 0xFF)
        data[2] = UInt8(button & 0xFF)
        withUnsafeBytes(of: ux) { data.replaceSubrange(3..<5, with: $0) }
        withUnsafeBytes(of: uy) { data.replaceSubrange(5..<7, with: $0) }
        withUnsafeBytes(of: seq) { data.replaceSubrange(7..<11, with: $0) }
        return data
    }

    func encodeWheel(
        dx: Double,
        dy: Double,
        isPixel: Bool,
        x: Double?,
        y: Double?,
        modifiers: Int
    ) -> Data {
        var data = Data(count: 15)
        let hasCoords = (x?.isFinite == true) && (y?.isFinite == true)
        let flags: UInt8 = (isPixel ? 1 : 0) | (hasCoords ? 2 : 0)
        let ux = hasCoords ? Self.clampU16(x!).littleEndian : UInt16(0)
        let uy = hasCoords ? Self.clampU16(y!).littleEndian : UInt16(0)
        let fdx = Float(dx.isFinite ? dx : 0).bitPattern.littleEndian
        let fdy = Float(dy.isFinite ? dy : 0).bitPattern.littleEndian
        data[0] = NativeInputOpcode.wheel
        data[1] = UInt8(modifiers & 0xFF)
        data[2] = flags
        withUnsafeBytes(of: ux) { data.replaceSubrange(3..<5, with: $0) }
        withUnsafeBytes(of: uy) { data.replaceSubrange(5..<7, with: $0) }
        withUnsafeBytes(of: fdx) { data.replaceSubrange(7..<11, with: $0) }
        withUnsafeBytes(of: fdy) { data.replaceSubrange(11..<15, with: $0) }
        return data
    }

    func encodeMagnify(phase: NativeMagnifyPhase, x: Double, y: Double, amount: Double) -> Data? {
        guard x.isFinite, y.isFinite, amount.isFinite else { return nil }
        return try? JSONSerialization.data(withJSONObject: [
            "type": "magnify",
            "phase": phase.rawValue,
            "x": max(0.0, min(1.0, x)),
            "y": max(0.0, min(1.0, y)),
            "amount": phase == .change ? amount : 0.0
        ])
    }

    func encodeKey(down: Bool, code: String, modifiers: Int, isRepeat: Bool) -> Data? {
        let codeBytes = Array(code.utf8.prefix(255))
        guard !codeBytes.isEmpty else { return nil }
        var data = Data(capacity: 4 + codeBytes.count)
        data.append(down ? NativeInputOpcode.keyDown : NativeInputOpcode.keyUp)
        data.append(UInt8(modifiers & 0xFF))
        data.append(isRepeat ? 1 : 0)
        data.append(UInt8(codeBytes.count))
        data.append(contentsOf: codeBytes)
        return data
    }

    static func domCode(for keyCode: CGKeyCode) -> String? {
        ViewerShortcutPolicy.domCode(for: keyCode)
    }

    static func modifierBits(from flags: CGEventFlags) -> Int {
        ViewerShortcutPolicy.modifierBits(from: flags)
    }

    static func remoteButton(forAppKitButton buttonNumber: Int) -> Int {
        switch buttonNumber {
        case 0: return 0 // left
        case 1: return 2 // right
        case 2: return 1 // middle
        case 3: return 3 // back
        case 4: return 4 // forward
        default: return buttonNumber
        }
    }
}
