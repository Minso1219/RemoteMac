import Foundation
import XCTest
@testable import TailRemote

final class NativeInputEncoderTests: XCTestCase {
    func testMouseMovePacketMatchesWireFormat() {
        let encoder = NativeInputEncoder()
        let data = encoder.encodeMouseMove(x: 0.5, y: 1.0, modifiers: 0x0A)
        XCTAssertEqual(data.count, 10)
        XCTAssertEqual(data[0], NativeInputOpcode.mouseMove)
        XCTAssertEqual(data[1], 0x0A)
        let ux = data.subdata(in: 2..<4).withUnsafeBytes { $0.loadUnaligned(as: UInt16.self).littleEndian }
        let uy = data.subdata(in: 4..<6).withUnsafeBytes { $0.loadUnaligned(as: UInt16.self).littleEndian }
        let seq = data.subdata(in: 6..<10).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
        XCTAssertEqual(ux, 32768)
        XCTAssertEqual(uy, 65535)
        XCTAssertEqual(seq, 1)
    }

    func testMouseButtonPacketClampsCoordinates() {
        let encoder = NativeInputEncoder()
        let down = encoder.encodeMouseButton(down: true, button: 2, x: -0.25, y: 1.5, modifiers: 1)
        XCTAssertEqual(down.count, 11)
        XCTAssertEqual(down[0], NativeInputOpcode.mouseDown)
        XCTAssertEqual(down[1], 1)
        XCTAssertEqual(down[2], 2)
        let ux = down.subdata(in: 3..<5).withUnsafeBytes { $0.loadUnaligned(as: UInt16.self).littleEndian }
        let uy = down.subdata(in: 5..<7).withUnsafeBytes { $0.loadUnaligned(as: UInt16.self).littleEndian }
        XCTAssertEqual(ux, 0)
        XCTAssertEqual(uy, 65535)

        let up = encoder.encodeMouseButton(down: false, button: 0, x: 0.0, y: 0.0, modifiers: 0)
        XCTAssertEqual(up[0], NativeInputOpcode.mouseUp)
    }

    func testWheelPacketEncodesFlagsAndFloats() {
        let encoder = NativeInputEncoder()
        let data = encoder.encodeWheel(dx: -3.5, dy: 12.25, isPixel: true, x: 0.25, y: 0.75, modifiers: 4)
        XCTAssertEqual(data.count, 15)
        XCTAssertEqual(data[0], NativeInputOpcode.wheel)
        XCTAssertEqual(data[1], 4)
        XCTAssertEqual(data[2], 3) // isPixel (1) | hasCoords (2)
        let dxBits = data.subdata(in: 7..<11).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
        let dyBits = data.subdata(in: 11..<15).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
        XCTAssertEqual(Float(bitPattern: dxBits), -3.5)
        XCTAssertEqual(Float(bitPattern: dyBits), 12.25)
    }

    func testMagnifyPacketMatchesWireFormat() throws {
        let encoder = NativeInputEncoder()
        let phases: [(NativeMagnifyPhase, String, Double)] = [
            (.begin, "begin", 0),
            (.change, "change", -0.125),
            (.end, "end", 0)
        ]
        for (phase, wirePhase, expectedAmount) in phases {
            let data = try XCTUnwrap(encoder.encodeMagnify(phase: phase, x: 0.25, y: 0.75, amount: -0.125))
            XCTAssertEqual(data.first, 0x7B)
            let message = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(Set(message.keys), ["type", "phase", "x", "y", "amount"])
            XCTAssertEqual(message["type"] as? String, "magnify")
            XCTAssertEqual(message["phase"] as? String, wirePhase)
            XCTAssertEqual(message["x"] as? Double, 0.25)
            XCTAssertEqual(message["y"] as? Double, 0.75)
            XCTAssertEqual(message["amount"] as? Double, expectedAmount)
        }
    }

    func testMagnifyPacketClampsCoordinates() throws {
        let encoder = NativeInputEncoder()
        let data = try XCTUnwrap(encoder.encodeMagnify(phase: .change, x: -0.25, y: 1.5, amount: 0.125))
        let message = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(message["x"] as? Double, 0)
        XCTAssertEqual(message["y"] as? Double, 1)
    }

    func testMagnifyRejectsNonFiniteInputs() {
        let encoder = NativeInputEncoder()
        for value in [Double.nan, .infinity, -.infinity] {
            XCTAssertNil(encoder.encodeMagnify(phase: .begin, x: 0.5, y: 0.5, amount: value))
            XCTAssertNil(encoder.encodeMagnify(phase: .change, x: value, y: 0.5, amount: 0.125))
            XCTAssertNil(encoder.encodeMagnify(phase: .change, x: 0.5, y: value, amount: 0.125))
        }
    }

    func testKeyPacketEncodesUTF8Code() {
        let encoder = NativeInputEncoder()
        let data = encoder.encodeKey(down: true, code: "KeyV", modifiers: 8, isRepeat: true)
        XCTAssertNotNil(data)
        XCTAssertEqual(data?.count, 8)
        XCTAssertEqual(data?[0], NativeInputOpcode.keyDown)
        XCTAssertEqual(data?[1], 8)
        XCTAssertEqual(data?[2], 1)
        XCTAssertEqual(data?[3], 4)
        XCTAssertEqual(String(data: data!.subdata(in: 4..<8), encoding: .utf8), "KeyV")
    }
}
