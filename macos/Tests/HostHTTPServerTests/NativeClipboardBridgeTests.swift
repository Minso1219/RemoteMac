import AppKit
import Foundation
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

    @MainActor
    func testIsLoopbackHostURL() throws {
        let localIPs: Set<String> = ["192.168.1.20", "[FE80::ABCD]"]
        for host in ["LOCALHOST", "127.0.0.1", "[::1]", "192.168.1.20", "[fe80::abcd]"] {
            let url = try XCTUnwrap(URL(string: "http://\(host):7444/"))
            XCTAssertTrue(NativeClipboardBridge.isLoopbackHostURL(url, localIPs: localIPs), host)
        }
        for host in ["localhost.example.com", "192.168.1.21", "[fe80::1234]"] {
            let url = try XCTUnwrap(URL(string: "http://\(host):7444/"))
            XCTAssertFalse(NativeClipboardBridge.isLoopbackHostURL(url, localIPs: localIPs), host)
        }
        XCTAssertFalse(NativeClipboardBridge.isLoopbackHostURL(URL(fileURLWithPath: "/tmp"), localIPs: localIPs))
    }

    @MainActor
    func testShouldAutoDownloadFiles() {
        func file(_ size: Int64) -> RemoteClipboardFile {
            RemoteClipboardFile(token: "token", name: "file.txt", size: size)
        }

        let limit = NativeClipboardBridge.maxAutoSyncTotalBytes
        XCTAssertFalse(NativeClipboardBridge.shouldAutoDownloadFiles([]))
        XCTAssertFalse(NativeClipboardBridge.shouldAutoDownloadFiles([file(0)]))
        XCTAssertFalse(NativeClipboardBridge.shouldAutoDownloadFiles([file(-1), file(10)]))
        XCTAssertFalse(NativeClipboardBridge.shouldAutoDownloadFiles([file(1)], maxTotalBytes: 0))
        XCTAssertTrue(NativeClipboardBridge.shouldAutoDownloadFiles([file(1), file(limit - 1)]))
        XCTAssertFalse(NativeClipboardBridge.shouldAutoDownloadFiles([file(limit), file(1)]))
        XCTAssertFalse(NativeClipboardBridge.shouldAutoDownloadFiles([file(Int64.max), file(1)], maxTotalBytes: Int64.max))
    }

    @MainActor
    func testInactiveViewerPreservesLocalFileURLs() throws {
        try assertPreservesLocalFileURLs(isViewerActive: false, isLoopbackHost: false)
    }

    @MainActor
    func testLoopbackViewerPreservesLocalFileURLs() throws {
        try assertPreservesLocalFileURLs(isViewerActive: true, isLoopbackHost: true)
    }

    @MainActor
    private func assertPreservesLocalFileURLs(isViewerActive: Bool, isLoopbackHost: Bool) throws {
        let pb = makePasteboard()
        defer { pb.releaseGlobally() }
        let localURL = URL(fileURLWithPath: "/tmp/local file.txt")
        XCTAssertTrue(pb.writeObjects([localURL as NSURL]))
        let initialChangeCount = pb.changeCount
        var sentPasteKey = false
        let bridge = NativeClipboardBridge(
            api: makeAPI(), pasteboard: pb,
            isViewerActive: { isViewerActive }, isLoopbackHost: isLoopbackHost,
            onToast: { XCTFail("Unexpected toast: \($0)") },
            onSendPasteKey: { sentPasteKey = true },
            downloadHandler: { _, _ in XCTFail("Unexpected download") }
        )

        if isLoopbackHost {
            bridge.handleLocalPasteShortcut()
            XCTAssertTrue(sentPasteKey)
            sentPasteKey = false
        }
        bridge.handleRemoteMessage(["type": "clipboard-text", "text": "remote text"])
        XCTAssertEqual(pb.changeCount, initialChangeCount)
        bridge.handleRemoteMessage(fileMessage())
        XCTAssertEqual(pb.changeCount, initialChangeCount)
        XCTAssertEqual(readFileURLs(pb), [localURL])
        bridge.handleLocalPasteShortcut()
        XCTAssertTrue(sentPasteKey)
    }

    @MainActor
    func testRemoteTextWritesMarker() {
        let pb = makePasteboard()
        defer { pb.releaseGlobally() }
        let bridge = NativeClipboardBridge(api: makeAPI(), pasteboard: pb, onToast: { _ in }, onSendPasteKey: {})
        bridge.handleRemoteMessage(["type": "clipboard-text", "text": "remote text"])
        XCTAssertEqual(pb.string(forType: .string), "remote text")
        XCTAssertTrue(pb.types?.contains(NativeClipboardBridge.syncedMarkerPasteboardType) == true)
    }

    @MainActor
    func testAutoDownloadWritesFinderReadableFileURLsAndMarker() async throws {
        let pb = makePasteboard()
        defer { pb.releaseGlobally() }
        let completed = expectation(description: "Files synced to pasteboard")
        let bridge = NativeClipboardBridge(
            api: makeAPI(), pasteboard: pb,
            onToast: { message in
                XCTAssertTrue(message.hasPrefix("已同步"), message)
                completed.fulfill()
            },
            onSendPasteKey: {},
            downloadHandler: { file, destination in try Data(file.token.utf8).write(to: destination) }
        )

        bridge.handleRemoteMessage([
            "type": "clipboard-file",
            "files": [
                ["token": "one", "name": "nested/a file.txt", "size": 3],
                ["token": "two", "name": "a file.txt", "size": 3]
            ]
        ])
        await fulfillment(of: [completed], timeout: 3)
        let urls = readFileURLs(pb)
        if let batch = urls.first?.deletingLastPathComponent() {
            defer { try? FileManager.default.removeItem(at: batch) }
            XCTAssertEqual(try urls.map { try Data(contentsOf: $0) }, [Data("one".utf8), Data("two".utf8)])
        }
        XCTAssertEqual(urls.map(\.lastPathComponent), ["a file.txt", "a file (1).txt"])
        XCTAssertTrue(pb.types?.contains(NativeClipboardBridge.syncedMarkerPasteboardType) == true)
    }

    @MainActor
    func testAutoDownloadAbortsWhenLocalClipboardChanges() async throws {
        let pb = makePasteboard()
        defer { pb.releaseGlobally() }
        let started = expectation(description: "Download started")
        var resumeDownload: CheckedContinuation<Void, Never>?
        var batch: URL?
        let bridge = NativeClipboardBridge(
            api: makeAPI(), pasteboard: pb,
            onToast: { XCTFail("Unexpected toast: \($0)") }, onSendPasteKey: {},
            downloadHandler: { _, destination in
                batch = destination.deletingLastPathComponent().deletingLastPathComponent()
                await withCheckedContinuation { continuation in
                    resumeDownload = continuation
                    started.fulfill()
                }
                try Data("remote".utf8).write(to: destination)
            }
        )
        bridge.handleRemoteMessage(fileMessage())
        await fulfillment(of: [started], timeout: 3)

        let localURL = URL(fileURLWithPath: "/tmp/new local file.txt")
        pb.clearContents()
        XCTAssertTrue(pb.writeObjects([localURL as NSURL]))
        let changedCount = pb.changeCount
        resumeDownload?.resume()

        let batchURL = try XCTUnwrap(batch)
        let deadline = ContinuousClock.now + .seconds(3)
        while FileManager.default.fileExists(atPath: batchURL.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: batchURL.path))
        XCTAssertEqual(pb.changeCount, changedCount)
        XCTAssertEqual(readFileURLs(pb), [localURL])
    }

    @MainActor
    func testLargeFilesOfferManualDownloadWithoutChangingPasteboard() {
        let pb = makePasteboard()
        defer { pb.releaseGlobally() }
        let localURL = URL(fileURLWithPath: "/tmp/local file.txt")
        XCTAssertTrue(pb.writeObjects([localURL as NSURL]))
        let initialChangeCount = pb.changeCount
        var actionTitle: String?
        let bridge = NativeClipboardBridge(
            api: makeAPI(), pasteboard: pb,
            onToast: { XCTFail("Unexpected plain toast: \($0)") },
            onActionToast: { message, title, _ in
                XCTAssertTrue(message.contains("远端已复制「remote.txt」"))
                actionTitle = title
            },
            onSendPasteKey: {},
            downloadHandler: { _, _ in XCTFail("Unexpected download") }
        )
        bridge.handleRemoteMessage(fileMessage(size: NativeClipboardBridge.maxAutoSyncTotalBytes + 1))

        XCTAssertEqual(actionTitle, "下载")
        XCTAssertEqual(pb.changeCount, initialChangeCount)
        XCTAssertEqual(readFileURLs(pb), [localURL])
    }

    func testHasSufficientFreeSpaceChecksThresholdAndOverflow() {
        let dir = FileManager.default.temporaryDirectory
        XCTAssertTrue(PlatformTransfer.hasSufficientFreeSpace(at: dir, additionalBytes: 1024, minFreeBytes: 1024))
        XCTAssertFalse(PlatformTransfer.hasSufficientFreeSpace(at: dir, additionalBytes: Int64.max / 2, minFreeBytes: 1024))
        XCTAssertFalse(PlatformTransfer.hasSufficientFreeSpace(at: dir, additionalBytes: Int64.max, minFreeBytes: Int64.max))
    }

    @MainActor
    private func makePasteboard() -> NSPasteboard {
        NSPasteboard(name: .init("com.minso.remotemac.clipboard-tests.\(UUID().uuidString)"))
    }

    private func makeAPI() -> ViewerAPIClient {
        ViewerAPIClient(baseURL: URL(string: "http://192.0.2.1")!)
    }

    private func fileMessage(size: Int64 = 6) -> [String: Any] {
        ["type": "clipboard-file", "token": "token", "name": "remote.txt", "size": size]
    }

    @MainActor
    private func readFileURLs(_ pasteboard: NSPasteboard) -> [URL] {
        pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }
}
