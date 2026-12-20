import Foundation
import UniformTypeIdentifiers
import XCTest
@testable import TailRemote

final class NativeClipboardBridgeTests: XCTestCase {
    func testPasscodeExtractionFromRawAndShareURLs() {
        XCTAssertEqual(ViewerPasscodeParser.extractPasscode(from: " 123456 "), "123456")
        XCTAssertEqual(ViewerPasscodeParser.extractPasscode(from: "http://192.168.1.10:7444/t/654321"), "654321")
        XCTAssertEqual(ViewerPasscodeParser.extractPasscode(from: "http://192.168.1.10:7444/?token=987654"), "987654")
    }

    func testOriginHeaderOmitsDefaultPort() {
        XCTAssertEqual(
            ViewerPasscodeParser.originHeader(for: URL(string: "http://192.168.1.10:7444/t/123456")!),
            "http://192.168.1.10:7444"
        )
        XCTAssertEqual(
            ViewerPasscodeParser.originHeader(for: URL(string: "http://192.168.1.10:80/")!),
            "http://192.168.1.10"
        )
    }

    @MainActor
    func testShouldSyncLocalChangePreventsEchoLoop() {
        XCTAssertFalse(
            NativeClipboardBridge.shouldSyncLocalChange(
                currentChangeCount: 10,
                lastSyncedChangeCount: 10,
                remoteOwnsClipboard: true
            )
        )
        XCTAssertTrue(
            NativeClipboardBridge.shouldSyncLocalChange(
                currentChangeCount: 11,
                lastSyncedChangeCount: 10,
                remoteOwnsClipboard: true
            )
        )
    }

    @MainActor
    func testParseRemoteFilesHandlesSingleAndMultiple() {
        let multi: [String: Any] = [
            "type": "clipboard-file",
            "files": [
                ["token": "tok1", "name": "a.png", "size": 1024],
                ["token": "tok2", "name": "b.pdf", "size": 2048],
                ["token": "", "name": "ignored.txt", "size": 10]
            ]
        ]
        let parsed = NativeClipboardBridge.parseRemoteFiles(from: multi)
        XCTAssertEqual(parsed.count, 2)
        XCTAssertEqual(parsed[0].token, "tok1")
        XCTAssertEqual(parsed[1].name, "b.pdf")
    }

    func testFilePromiseUTTypeInference() {
        XCTAssertEqual(RemoteFilePromiseProvider.inferredUTTypeIdentifier(for: "photo.png"), UTType.png.identifier)
        XCTAssertEqual(RemoteFilePromiseProvider.inferredUTTypeIdentifier(for: "archive.unknownext123"), UTType.data.identifier)
        XCTAssertEqual(RemoteFilePromiseProvider.inferredUTTypeIdentifier(for: "noext"), UTType.data.identifier)
    }
}
