import AppKit
import Foundation
import XCTest
@testable import TailRemote

@MainActor
final class PlatformTransferTests: XCTestCase {
    private var savedItems: [[NSPasteboard.PasteboardType: Data]] = []

    override func setUp() async throws {
        let pb = NSPasteboard.general
        savedItems = (pb.pasteboardItems ?? []).map { item in
            var map: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    map[type] = data
                }
            }
            return map
        }
    }

    override func tearDown() async throws {
        let pb = NSPasteboard.general
        pb.clearContents()
        if !savedItems.isEmpty {
            let restored = savedItems.map { map -> NSPasteboardItem in
                let item = NSPasteboardItem()
                for (type, data) in map {
                    item.setData(data, forType: type)
                }
                return item
            }
            pb.writeObjects(restored)
        }
        savedItems = []
    }

    private func decodeEvent(_ json: String) throws -> [String: Any] {
        let data = Data(json.utf8)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testPollEmitsClipboardRichForImagePasteboard() throws {
        let transfer = PlatformTransfer()
        var events: [String] = []
        transfer.onClipboardEvent = { events.append($0) }

        let pb = NSPasteboard.general
        pb.clearContents()
        // Minimal 1x1 PNG header bytes
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        XCTAssertTrue(pb.setData(png, forType: .png))

        transfer.pollPasteboard()
        XCTAssertEqual(events.count, 1)
        let payload = try decodeEvent(events[0])
        XCTAssertEqual(payload["type"] as? String, "clipboard-rich")
    }

    func testPollEmitsClipboardRichForHtmlWithImageAndFallbackText() throws {
        let transfer = PlatformTransfer()
        var events: [String] = []
        transfer.onClipboardEvent = { events.append($0) }

        let pb = NSPasteboard.general
        pb.clearContents()
        let html = #"hello<b>rich</b><img src="data:image/png;base64,iVBORw0KGgo=">"#
        XCTAssertTrue(pb.setString(html, forType: .html))
        XCTAssertTrue(pb.setString("hellorich", forType: .string))

        transfer.pollPasteboard()
        XCTAssertEqual(events.count, 1)
        let payload = try decodeEvent(events[0])
        XCTAssertEqual(payload["type"] as? String, "clipboard-rich")
        XCTAssertNil(payload["text"])
    }

    func testPollEmitsClipboardTextForPlainHtmlWithoutMedia() throws {
        let transfer = PlatformTransfer()
        var events: [String] = []
        transfer.onClipboardEvent = { events.append($0) }

        let pb = NSPasteboard.general
        pb.clearContents()
        XCTAssertTrue(pb.setString("<b>hello</b>", forType: .html))
        XCTAssertTrue(pb.setString("hello", forType: .string))

        transfer.pollPasteboard()
        XCTAssertEqual(events.count, 1)
        let payload = try decodeEvent(events[0])
        XCTAssertEqual(payload["type"] as? String, "clipboard-text")
        XCTAssertEqual(payload["text"] as? String, "hello")
    }

    func testSetClipboardContentPreservesHtmlAndTextViaController() async throws {
        let controller = HostController()
        var events: [String] = []
        controller.transfer.onClipboardEvent = { events.append($0) }

        let html = #"hello<b>rich</b><img src="data:image/png;base64,iVBORw0KGgo=">"#
        let body = try JSONSerialization.data(withJSONObject: ["html": html, "text": "hellorich"])
        let req = HostRequest(
            method: "POST",
            path: "/api/clipboard",
            body: body,
            local: true,
            direct: false,
            directToken: nil,
            clientIP: "127.0.0.1",
            hostHeader: "127.0.0.1"
        )
        let res = await controller.handle(req)
        XCTAssertEqual(res.status, 200)

        let pb = NSPasteboard.general
        XCTAssertEqual(pb.string(forType: .html), html)
        XCTAssertEqual(pb.string(forType: .string), "hellorich")

        // Polling emits no event for the preceding API write.
        controller.transfer.pollPasteboard()
        XCTAssertTrue(events.isEmpty)
    }

    func testPollEmitsClipboardBatchWithFoldersAndEmptyFilesAndSkipsSymlinks() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("tailremote-multi-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let dirURL = tmp.appendingPathComponent("subdir", isDirectory: true)
        let nestedURL = dirURL.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedURL, withIntermediateDirectories: true)
        try Data("nested".utf8).write(to: nestedURL.appendingPathComponent("item.txt"))
        let emptyDirURL = tmp.appendingPathComponent("empty-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyDirURL, withIntermediateDirectories: false)
        let emptyURL = tmp.appendingPathComponent("empty.txt")
        try Data().write(to: emptyURL)
        let file1 = tmp.appendingPathComponent("one.txt")
        try Data("alpha".utf8).write(to: file1)
        let file2 = tmp.appendingPathComponent("two.bin")
        try Data("beta123".utf8).write(to: file2)
        try FileManager.default.createSymbolicLink(at: dirURL.appendingPathComponent("nested-link"),
                                                   withDestinationURL: nestedURL)
        try FileManager.default.createSymbolicLink(at: dirURL.appendingPathComponent("file-link"),
                                                   withDestinationURL: file2)
        let linkURL = tmp.appendingPathComponent("folder-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: dirURL)

        let transfer = PlatformTransfer()
        var events: [String] = []
        transfer.onClipboardEvent = { events.append($0) }

        let pb = NSPasteboard.general
        pb.clearContents()
        let urls = [linkURL, dirURL, emptyDirURL, emptyURL, file1, file2]
        XCTAssertTrue(pb.writeObjects(urls.map { $0 as NSURL }))

        transfer.pollPasteboard()
        XCTAssertEqual(events.count, 1)
        let payload = try decodeEvent(XCTUnwrap(events.first))
        XCTAssertEqual(payload["type"] as? String, "clipboard-file")
        XCTAssertEqual(payload["name"] as? String, "subdir")
        XCTAssertEqual(payload["size"] as? Int64, 6)
        XCTAssertEqual(payload["isDirectory"] as? Bool, true)
        let files = try XCTUnwrap(payload["files"] as? [[String: Any]])
        XCTAssertEqual(files.map { $0["name"] as? String }, ["subdir", "empty-folder", "empty.txt", "one.txt", "two.bin"])
        XCTAssertEqual(files.map { $0["size"] as? Int64 }, [6, 0, 0, 5, 7])
        XCTAssertEqual(files.map { $0["isDirectory"] as? Bool }, [true, true, nil, nil, nil])
        let first = try XCTUnwrap(files.first)
        XCTAssertEqual(payload["token"] as? String, first["token"] as? String)

        for item in files {
            let token = try XCTUnwrap(item["token"] as? String)
            let entry = try XCTUnwrap(transfer.download(for: token))
            XCTAssertEqual(entry.name, item["name"] as? String)
            XCTAssertEqual(entry.size, item["size"] as? Int64)
            XCTAssertEqual(entry.isDirectory, item["isDirectory"] as? Bool ?? false)
        }
    }

    func testPollCapsLargeFolderSize() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("tailremote-large-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("large.bin")
        try Data().write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 60 * 1024 * 1024)

        let transfer = PlatformTransfer()
        var events: [String] = []
        transfer.onClipboardEvent = { events.append($0) }

        let pb = NSPasteboard.general
        pb.clearContents()
        XCTAssertTrue(pb.writeObjects([folder as NSURL]))
        transfer.pollPasteboard()

        XCTAssertEqual(events.count, 1)
        let payload = try decodeEvent(XCTUnwrap(events.first))
        XCTAssertEqual(payload["type"] as? String, "clipboard-file")
        XCTAssertEqual(payload["name"] as? String, folder.lastPathComponent)
        XCTAssertEqual(payload["size"] as? Int64, 50 * 1024 * 1024 + 1)
        XCTAssertEqual(payload["isDirectory"] as? Bool, true)
        XCTAssertNil(payload["files"])
    }

    func testPollAndClipboardTextSkipConcealedTransientAndAutoGeneratedPasteboard() throws {
        let transfer = PlatformTransfer()
        var events: [String] = []
        transfer.onClipboardEvent = { events.append($0) }

        let pb = NSPasteboard.general
        for marker in [
            "org.nspasteboard.ConcealedType",
            "org.nspasteboard.TransientType",
            "org.nspasteboard.AutoGeneratedType",
        ] {
            pb.clearContents()
            let item = NSPasteboardItem()
            item.setString("super-secret-password", forType: .string)
            item.setData(Data(), forType: NSPasteboard.PasteboardType(marker))
            XCTAssertTrue(pb.writeObjects([item]))

            transfer.pollPasteboard()
            XCTAssertTrue(events.isEmpty, "expected \(marker) pasteboard to be skipped")
            XCTAssertEqual(transfer.clipboardText(), "")
        }

        // Normal text copied immediately afterward syncs cleanly.
        pb.clearContents()
        XCTAssertTrue(pb.setString("plain-after-secret", forType: .string))
        transfer.pollPasteboard()
        XCTAssertEqual(events.count, 1)
        let payload = try decodeEvent(events[0])
        XCTAssertEqual(payload["type"] as? String, "clipboard-text")
        XCTAssertEqual(payload["text"] as? String, "plain-after-secret")
        XCTAssertEqual(transfer.clipboardText(), "plain-after-secret")
    }

    func testPollDeduplicatesPlainTextUntilDifferentClipboardContentIsPublished() throws {
        let pb = NSPasteboard(name: .init("com.minso.remotemac.transfer-tests.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        let transfer = PlatformTransfer()
        transfer.pasteboard = pb
        var events: [String] = []
        transfer.onClipboardEvent = { events.append($0) }

        func copyText(_ text: String) {
            let previousChangeCount = pb.changeCount
            pb.clearContents()
            XCTAssertTrue(pb.setString(text, forType: .string))
            XCTAssertNotEqual(pb.changeCount, previousChangeCount)
            transfer.pollPasteboard()
        }

        try transfer.setClipboardText("Remote text")
        copyText("Remote text")
        XCTAssertTrue(events.isEmpty)

        copyText("First")
        copyText("First")
        XCTAssertEqual(events.count, 1)
        copyText("Second")
        copyText("First")

        pb.clearContents()
        XCTAssertTrue(pb.setString(#"<img src="image.png">"#, forType: .html))
        transfer.pollPasteboard()
        copyText("First")

        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("file contents".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        pb.clearContents()
        XCTAssertTrue(pb.writeObjects([file as NSURL]))
        transfer.pollPasteboard()
        copyText("First")

        let payloads = try events.map(decodeEvent)
        XCTAssertEqual(payloads.compactMap { $0["type"] as? String }, [
            "clipboard-text", "clipboard-text", "clipboard-text", "clipboard-rich",
            "clipboard-text", "clipboard-file", "clipboard-text",
        ])
        XCTAssertEqual(payloads.compactMap { $0["text"] as? String }, [
            "First", "Second", "First", "First", "First",
        ])
    }

    func testPollAndClipboardTextSkipSyncedPasteboard() throws {
        let pb = NSPasteboard(name: .init("com.minso.remotemac.transfer-tests.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        let transfer = PlatformTransfer()
        transfer.pasteboard = pb
        var events: [String] = []
        transfer.onClipboardEvent = { events.append($0) }

        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("remote file".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let item = NSPasteboardItem()
        item.setString(file.absoluteString, forType: .fileURL)
        item.setString("remote text", forType: .string)
        item.setData(Data(), forType: NativeClipboardBridge.syncedMarkerPasteboardType)
        XCTAssertTrue(pb.writeObjects([item]))

        transfer.pollPasteboard()
        XCTAssertTrue(events.isEmpty)
        XCTAssertEqual(transfer.clipboardText(), "")

        pb.clearContents()
        XCTAssertTrue(pb.writeObjects([file as NSURL]))
        transfer.pollPasteboard()
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(try decodeEvent(XCTUnwrap(events.first))["type"] as? String, "clipboard-file")
    }

    func testSanitizeFilenameStripsBidiControlsAndPreservesUnicode() throws {
        XCTAssertEqual(PlatformTransfer.sanitizeFilename("invoice_\u{202E}gpj.exe"), "invoice_gpj.exe")

        let allBidi = "\u{061C}\u{200E}\u{200F}\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}"
        XCTAssertEqual(PlatformTransfer.sanitizeFilename("a\(allBidi)b.txt"), "ab.txt")
        XCTAssertTrue(PlatformTransfer.sanitizeFilename("\u{202E}").hasPrefix("file-"))

        XCTAssertEqual(PlatformTransfer.sanitizeFilename("测试_ملف.txt"), "测试_ملف.txt")
        XCTAssertEqual(PlatformTransfer.sanitizeFilename("photo_🎉_café.png"), "photo_🎉_café.png")

        XCTAssertEqual(
            PlatformTransfer.parseSafeRelativePath("dir/invoice_\u{202E}gpj.exe", percentDecode: false),
            ["dir", "invoice_gpj.exe"]
        )
        XCTAssertEqual(
            PlatformTransfer.parseSafeRelativePath("dir/测试_ملف.txt", percentDecode: false),
            ["dir", "测试_ملف.txt"]
        )
        XCTAssertNil(PlatformTransfer.parseSafeRelativePath("dir/.\u{202E}.", percentDecode: false))
        XCTAssertNil(PlatformTransfer.parseSafeRelativePath("dir/\u{202E}", percentDecode: false))

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("tailremote-bidi-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let transfer = PlatformTransfer()
        let r1 = try transfer.createUploadFile(
            filename: "invoice_\u{202E}gpj.exe",
            destination: "downloads",
            baseDirectoryOverride: tmp
        )
        try r1.handle?.close()
        XCTAssertEqual(r1.url.lastPathComponent, "invoice_gpj.exe")

        let r2 = try transfer.createUploadFile(
            filename: "测试_ملف.txt",
            destination: "downloads",
            baseDirectoryOverride: tmp
        )
        try r2.handle?.close()
        XCTAssertEqual(r2.url.lastPathComponent, "测试_ملف.txt")
    }
}
