import AppKit
import Darwin
import Foundation

struct RemoteClipboardFile: Equatable, Sendable {
    let token: String
    let name: String
    let size: Int64
    let isDirectory: Bool
    let sizeKnown: Bool

    init(token: String, name: String, size: Int64, isDirectory: Bool = false, sizeKnown: Bool = true) {
        self.token = token
        self.name = name
        self.size = size
        self.isDirectory = isDirectory
        self.sizeKnown = sizeKnown
    }
}

@MainActor
final class NativeClipboardBridge {
    static let syncedMarkerPasteboardType = NSPasteboard.PasteboardType("com.minso.remotemac.SyncedClipboard")
    nonisolated static let maxAutoSyncTotalBytes: Int64 = 50 * 1024 * 1024

    private let api: ViewerAPIClient
    private let pasteboard: NSPasteboard
    private let isViewerActive: () -> Bool
    private let isLoopbackHost: Bool
    private let onToast: (String) -> Void
    private let onActionToast: ((String, String, @escaping () -> Void) -> Void)?
    private let onSendPasteKey: () -> Void
    private let downloadHandler: (RemoteClipboardFile, URL) async throws -> Void

    private var lastSyncedChangeCount: Int = -1
    private var lastRemoteText: String?
    private var remoteOwnsClipboard = false
    private var activeUploadTask: Task<Void, Never>?
    private var activeDownloadTask: Task<Void, Never>?

    init(
        api: ViewerAPIClient,
        pasteboard: NSPasteboard = .general,
        isViewerActive: @escaping () -> Bool = { true },
        isLoopbackHost: Bool = false,
        onToast: @escaping (String) -> Void,
        onActionToast: ((String, String, @escaping () -> Void) -> Void)? = nil,
        onSendPasteKey: @escaping () -> Void,
        downloadHandler: ((RemoteClipboardFile, URL) async throws -> Void)? = nil
    ) {
        self.api = api
        self.pasteboard = pasteboard
        self.isViewerActive = isViewerActive
        self.isLoopbackHost = isLoopbackHost
        self.onToast = onToast
        self.onActionToast = onActionToast
        self.onSendPasteKey = onSendPasteKey
        self.downloadHandler = downloadHandler ?? { file, url in
            try await api.downloadFile(token: file.token, to: url)
        }
    }

    func cancel() {
        activeUploadTask?.cancel()
        activeUploadTask = nil
        activeDownloadTask?.cancel()
        activeDownloadTask = nil
    }

    static func isLoopbackHostURL(
        _ url: URL,
        localIPs: Set<String> = Set(DirectNetwork.interfaces().map(\.address))
    ) -> Bool {
        func normalize(_ host: String) -> String {
            host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        }

        guard let host = url.host else { return false }
        let normalizedHost = normalize(host)
        return ["localhost", "127.0.0.1", "::1"].contains(normalizedHost)
            || localIPs.contains { normalize($0) == normalizedHost }
    }

    static func shouldAutoDownloadFiles(
        _ files: [RemoteClipboardFile],
        maxTotalBytes: Int64 = maxAutoSyncTotalBytes
    ) -> Bool {
        guard !files.isEmpty, maxTotalBytes >= 0 else { return false }
        var remaining = maxTotalBytes
        for file in files {
            guard file.sizeKnown, file.size >= 0, file.size <= remaining else { return false }
            remaining -= file.size
        }
        return true
    }

    static func shouldSyncLocalChange(currentChangeCount: Int, lastSyncedChangeCount: Int, remoteOwnsClipboard: Bool) -> Bool {
        if currentChangeCount == lastSyncedChangeCount && remoteOwnsClipboard {
            return false
        }
        return currentChangeCount != lastSyncedChangeCount
    }

    static func parseRemoteFiles(from json: [String: Any]) -> [RemoteClipboardFile] {
        let rawList: [[String: Any]]
        if let arr = json["files"] as? [[String: Any]], !arr.isEmpty {
            rawList = arr
        } else {
            rawList = [json]
        }
        return rawList.prefix(32).compactMap { dict in
            guard let token = dict["token"] as? String, !token.isEmpty,
                  let name = dict["name"] as? String, !name.isEmpty else {
                return nil
            }
            let isDirectory = (dict["isDirectory"] as? Bool) ?? false
            let rawSize = (dict["size"] as? NSNumber)?.int64Value
            return RemoteClipboardFile(
                token: token, name: name, size: rawSize ?? -1, isDirectory: isDirectory, sizeKnown: rawSize != nil
            )
        }
    }

    // MARK: - Remote -> Local (DataChannel JSON)

    func handleRemoteMessage(_ json: [String: Any]) {
        guard let type = json["type"] as? String else { return }
        switch type {
        case "clipboard-rich":
            activeDownloadTask?.cancel()
            recordRemoteClipboard()
        case "clipboard-text":
            activeDownloadTask?.cancel()
            guard !isLoopbackHost, isViewerActive() else {
                recordRemoteClipboard()
                return
            }
            if let text = json["text"] as? String {
                writeRemoteTextToLocalPasteboard(text)
            } else if json["fetch"] as? Bool == true {
                let expectedChangeCount = pasteboard.changeCount
                activeDownloadTask = Task { [weak self] in
                    guard let self,
                          let response = try? await self.api.fetchClipboard(),
                          let text = response.text,
                          !Task.isCancelled else { return }
                    guard self.pasteboard.changeCount == expectedChangeCount else { return }
                    guard self.isViewerActive() else {
                        self.recordRemoteClipboard()
                        return
                    }
                    self.writeRemoteTextToLocalPasteboard(text)
                }
            }
        case "clipboard-file":
            activeDownloadTask?.cancel()
            let files = Self.parseRemoteFiles(from: json)
            guard !files.isEmpty else { return }
            guard !isLoopbackHost, isViewerActive() else {
                recordRemoteClipboard()
                return
            }
            if Self.shouldAutoDownloadFiles(files) {
                startAutoDownload(files, expectedChangeCount: pasteboard.changeCount)
            } else {
                recordRemoteClipboard()
                offerManualDownload(files)
            }
        default:
            break
        }
    }

    private func recordRemoteClipboard(text: String? = nil) {
        lastRemoteText = text
        remoteOwnsClipboard = true
        lastSyncedChangeCount = pasteboard.changeCount
    }

    private func writeRemoteTextToLocalPasteboard(_ text: String) {
        if text == lastRemoteText && remoteOwnsClipboard && pasteboard.changeCount == lastSyncedChangeCount {
            return
        }

        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setData(Data(), forType: Self.syncedMarkerPasteboardType)
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        if pasteboard.writeObjects([item]) {
            recordRemoteClipboard(text: text)
        }
    }

    private func startAutoDownload(_ files: [RemoteClipboardFile], expectedChangeCount: Int) {
        activeDownloadTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            let fm = FileManager.default
            let root = fm.temporaryDirectory.appendingPathComponent("RemoteMacViewerClipboard", isDirectory: true)
            await Task.detached(priority: .utility) {
                Self.pruneClipboardDownloads(in: root)
            }.value
            let batch = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            var keepBatch = false
            defer {
                if !keepBatch { try? fm.removeItem(at: batch) }
            }

            do {
                let urls = try await self.downloadFiles(files, into: batch)
                guard !Task.isCancelled, self.pasteboard.changeCount == expectedChangeCount else { return }
                guard self.isViewerActive() else {
                    self.recordRemoteClipboard()
                    return
                }
                let items = urls.map { url in
                    let item = NSPasteboardItem()
                    item.setString(url.absoluteString, forType: .fileURL)
                    item.setData(Data(), forType: Self.syncedMarkerPasteboardType)
                    return item
                }
                self.pasteboard.prepareForNewContents(with: .currentHostOnly)
                guard self.pasteboard.writeObjects(items) else { return }
                keepBatch = true
                self.recordRemoteClipboard()
                if let file = files.first, files.count == 1 {
                    let kind = file.isDirectory ? "文件夹" : "文件"
                    self.onToast("已同步远端\(kind)「\(file.name)」，可在 Finder 中直接 ⌘+V 粘贴")
                } else {
                    self.onToast("已同步 \(files.count) 个远端文件，可在 Finder 中直接 ⌘+V 粘贴")
                }
            } catch {
                if !Task.isCancelled {
                    self.onToast("下载失败：\(error.localizedDescription)")
                }
            }
        }
    }

    private nonisolated static func pruneClipboardDownloads(in root: URL) {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
        let keys: Set<URLResourceKey> = [.contentModificationDateKey]
        let entries = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys))) ?? []
        for entry in entries {
            if let modified = try? entry.resourceValues(forKeys: keys).contentModificationDate, modified < cutoff {
                try? fm.removeItem(at: entry)
            }
        }
    }

    private func offerManualDownload(_ files: [RemoteClipboardFile]) {
        var total: Int64 = 0
        var sizeKnown = true
        for file in files {
            let (sum, overflow) = total.addingReportingOverflow(file.size)
            guard file.sizeKnown, file.size >= 0, !overflow else {
                sizeKnown = false
                break
            }
            total = sum
        }
        let size: String
        if !sizeKnown {
            size = "大小未知"
        } else if total == 0 {
            let formatter = ByteCountFormatter()
            formatter.allowedUnits = .useBytes
            formatter.allowsNonnumericFormatting = false
            formatter.includesUnit = false
            size = "\(formatter.string(fromByteCount: total)) B"
        } else {
            size = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
        }

        let message = files.count == 1
            ? "远端已复制「\(files[0].name)」(\(size))"
            : "远端已复制 \(files.count) 个文件 (\(size))"
        if let onActionToast {
            onActionToast(message, "下载") { [weak self] in self?.startManualDownload(files) }
        } else {
            onToast(message)
        }
    }

    private func startManualDownload(_ files: [RemoteClipboardFile]) {
        activeDownloadTask?.cancel()
        activeDownloadTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            do {
                let downloads = try FileManager.default.url(
                    for: .downloadsDirectory, in: .userDomainMask, appropriateFor: nil, create: true
                )
                self.onToast("正在下载 \(files.count) 个文件…")
                let urls = try await self.downloadFiles(files, into: downloads)
                guard !Task.isCancelled else { return }
                self.onToast("已下载 \(urls.count) 个文件到「下载」")
            } catch {
                if !Task.isCancelled {
                    self.onToast("下载失败：\(error.localizedDescription)")
                }
            }
        }
    }

    private func downloadFiles(_ files: [RemoteClipboardFile], into directory: URL) async throws -> [URL] {
        let fm = FileManager.default
        let staging = directory.appendingPathComponent(".RemoteMac-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }

        var urls: [URL] = []
        let stagedFile = staging.appendingPathComponent("download")
        for file in files {
            try Task.checkCancellation()
            defer { try? fm.removeItem(at: stagedFile) }
            try await downloadHandler(file, stagedFile)
            try Task.checkCancellation()
            let name = PlatformTransfer.sanitizeFilename(file.name)
                .replacingOccurrences(of: "\0", with: "_")
            if file.isDirectory {
                let extractDir = staging.appendingPathComponent(UUID().uuidString, isDirectory: true)
                defer { try? fm.removeItem(at: extractDir) }
                let restoredFolder = try await Task.detached(priority: .utility) {
                    try Self.extractDownloadedFolder(stagedFile, into: extractDir)
                }.value
                try Task.checkCancellation()
                urls.append(try Self.moveDownload(restoredFolder, into: directory, named: name))
            } else {
                urls.append(try Self.moveDownload(stagedFile, into: directory, named: name))
            }
        }
        return urls
    }

    private nonisolated static func extractDownloadedFolder(_ archive: URL, into directory: URL) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", archive.path, directory.path]
        try ditto.run()
        ditto.waitUntilExit()
        guard ditto.terminationReason == .exit, ditto.terminationStatus == 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let items = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent != "__MACOSX" }
        guard items.count == 1, let item = items.first, fileMode(at: item) == S_IFDIR else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return URL(fileURLWithPath: item.path, isDirectory: true)
    }

    private static func moveDownload(_ source: URL, into directory: URL, named name: String) throws -> URL {
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        var index = 0
        while true {
            var filename = name
            if index > 0 {
                filename = ext.isEmpty ? "\(stem) (\(index))" : "\(stem) (\(index)).\(ext)"
            }
            let destination = directory.appendingPathComponent(filename, isDirectory: source.hasDirectoryPath)
            // The exclusive rename closes the race with Finder or another download creating the same name.
            if renameatx_np(AT_FDCWD, source.path, AT_FDCWD, destination.path, UInt32(RENAME_EXCL)) == 0 {
                return destination
            }
            let code = errno
            if code == ENOTSUP || code == EINVAL {
                if !FileManager.default.fileExists(atPath: destination.path) {
                    do {
                        try FileManager.default.moveItem(at: source, to: destination)
                        return destination
                    } catch let err as CocoaError where err.code == .fileWriteFileExists {
                        index += 1
                        continue
                    } catch let err as NSError where err.domain == NSPOSIXErrorDomain && err.code == Int(EEXIST) {
                        index += 1
                        continue
                    }
                }
                index += 1
                continue
            }
            guard code == EEXIST else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
            index += 1
        }
    }

    // MARK: - Local -> Remote (Cmd+V)

    func handleLocalPasteShortcut() {
        // A loopback session already shares this pasteboard with the host.
        guard !isLoopbackHost else {
            onSendPasteKey()
            return
        }

        let pb = pasteboard
        let currentCount = pb.changeCount
        if !Self.shouldSyncLocalChange(
            currentChangeCount: currentCount,
            lastSyncedChangeCount: lastSyncedChangeCount,
            remoteOwnsClipboard: remoteOwnsClipboard
        ) {
            onSendPasteKey()
            return
        }

        // 1. Finder file URLs
        if let fileURLs = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !fileURLs.isEmpty {
            lastSyncedChangeCount = currentCount
            remoteOwnsClipboard = false
            uploadAndPasteFiles(fileURLs, dropPoint: nil, displayId: nil)
            return
        }

        // 2. Plain text
        if let text = pb.string(forType: .string), !text.isEmpty {
            lastSyncedChangeCount = currentCount
            remoteOwnsClipboard = false
            Task { [weak self] in
                guard let self else { return }
                do {
                    _ = try await self.api.postClipboard(["text": text])
                    await MainActor.run {
                        self.lastRemoteText = text
                        self.onSendPasteKey()
                    }
                } catch {
                    await MainActor.run {
                        self.onToast("剪贴板同步失败：\(error.localizedDescription)")
                        self.onSendPasteKey()
                    }
                }
            }
            return
        }

        // 3. Image (PNG / TIFF)
        let rawPNG = pb.data(forType: .png)
        let rawTIFF = rawPNG == nil ? pb.data(forType: .tiff) : nil
        if rawPNG != nil || rawTIFF != nil {
            lastSyncedChangeCount = currentCount
            remoteOwnsClipboard = false
            activeUploadTask?.cancel()
            let api = self.api
            activeUploadTask = Task { [weak self] in
                guard let self else { return }
                do {
                    let pngData: Data?
                    if let rawPNG {
                        pngData = rawPNG
                    } else if let rawTIFF {
                        pngData = await Task.detached(priority: .userInitiated) {
                            guard let rep = NSBitmapImageRep(data: rawTIFF) else { return nil as Data? }
                            return rep.representation(using: .png, properties: [:])
                        }.value
                    } else {
                        pngData = nil
                    }
                    guard !Task.isCancelled else { return }
                    guard let pngData, !pngData.isEmpty else {
                        await MainActor.run { self.onSendPasteKey() }
                        return
                    }
                    let transferId = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12))
                    let filename = "clipboard-\(Int(Date().timeIntervalSince1970)).png"
                    let res = try await api.uploadData(
                        pngData,
                        filename: filename,
                        transferId: transferId,
                        destination: "clipboard"
                    )
                    guard !Task.isCancelled else { return }
                    let uploadedPath = res.path ?? "\(transferId)/\(res.name ?? filename)"
                    _ = try await api.postClipboard(["files": [uploadedPath]])
                    await MainActor.run {
                        self.onSendPasteKey()
                    }
                } catch {
                    if !Task.isCancelled {
                        await MainActor.run {
                            self.onToast("图片同步失败：\(error.localizedDescription)")
                            self.onSendPasteKey()
                        }
                    }
                }
            }
            return
        }

        // Fallback: pass Cmd+V directly
        onSendPasteKey()
    }

    // MARK: - Drag & Drop Upload

    func uploadAndDropFiles(_ urls: [URL], normX: Double, normY: Double, displayId: String?) {
        uploadAndPasteFiles(urls, dropPoint: (normX, normY), displayId: displayId)
    }

    private func uploadAndPasteFiles(
        _ urls: [URL],
        dropPoint: (Double, Double)?,
        displayId: String?
    ) {
        activeUploadTask?.cancel()
        let api = self.api
        activeUploadTask = Task { [weak self] in
            guard let self else { return }
            let transferId = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12))
            let entries = await Task.detached(priority: .utility) {
                Self.collectUploadEntries(from: urls)
            }.value
            guard !Task.isCancelled, !entries.isEmpty else { return }

            await MainActor.run {
                self.onToast("正在上传 \(entries.count) 项到远端…")
            }

            let topLevelRoots = Set(urls.map { $0.lastPathComponent })
            let dirEntries = entries.filter(\.isDirectory)
            let fileEntries = entries.filter { !$0.isDirectory }
            var completedCount = 0
            var rootPathByIndex: [Int: String] = [:]

            do {
                // Upload directories sequentially first to preserve reservation and parent creation order.
                for (index, entry) in dirEntries.enumerated() {
                    if Task.isCancelled { return }
                    let res = try await api.uploadFile(
                        url: entry.url,
                        relativePath: entry.relativePath,
                        isDirectory: true,
                        transferId: transferId,
                        destination: "clipboard"
                    )
                    let path = res.path ?? "\(transferId)/\(entry.relativePath.isEmpty ? (res.name ?? entry.url.lastPathComponent) : entry.relativePath)"
                    if entry.isRoot || entry.relativePath.isEmpty || topLevelRoots.contains(entry.relativePath) {
                        rootPathByIndex[index] = path
                    }
                    completedCount += 1
                    if entries.count > 1 && (completedCount == entries.count || completedCount % 5 == 0) {
                        let count = completedCount
                        await MainActor.run {
                            self.onToast("正在上传 \(count)/\(entries.count)…")
                        }
                    }
                }

                // Upload files with bounded concurrency so small files avoid RTT serialization without saturating bandwidth.
                let maxConcurrent = 3
                let baseOffset = dirEntries.count
                try await withThrowingTaskGroup(of: (Int, String?).self) { group in
                    var nextIdx = 0
                    let enqueue: (inout ThrowingTaskGroup<(Int, String?), Error>, Int) -> Void = { group, idx in
                        let entry = fileEntries[idx]
                        let isTopLevel = entry.isRoot || entry.relativePath.isEmpty || topLevelRoots.contains(entry.relativePath)
                        group.addTask {
                            try Task.checkCancellation()
                            let res = try await api.uploadFile(
                                url: entry.url,
                                relativePath: entry.relativePath,
                                isDirectory: false,
                                transferId: transferId,
                                destination: "clipboard"
                            )
                            let path = res.path ?? "\(transferId)/\(entry.relativePath.isEmpty ? (res.name ?? entry.url.lastPathComponent) : entry.relativePath)"
                            return (baseOffset + idx, isTopLevel ? path : nil)
                        }
                    }
                    while nextIdx < min(maxConcurrent, fileEntries.count) {
                        enqueue(&group, nextIdx)
                        nextIdx += 1
                    }
                    while let (orderIndex, rootPath) = try await group.next() {
                        if let rootPath {
                            rootPathByIndex[orderIndex] = rootPath
                        }
                        completedCount += 1
                        if entries.count > 1 && (completedCount == entries.count || completedCount % 5 == 0) {
                            let count = completedCount
                            await MainActor.run {
                                self.onToast("正在上传 \(count)/\(entries.count)…")
                            }
                        }
                        if nextIdx < fileEntries.count {
                            enqueue(&group, nextIdx)
                            nextIdx += 1
                        }
                    }
                }

                let uploadedPaths = rootPathByIndex.keys.sorted().compactMap { rootPathByIndex[$0] }
                guard !uploadedPaths.isEmpty else { return }
                var payload: [String: Any] = ["files": uploadedPaths]
                if let (x, y) = dropPoint {
                    payload["paste"] = true
                    payload["x"] = x
                    payload["y"] = y
                    if let displayId { payload["display"] = displayId }
                    _ = try await api.postClipboard(payload)
                    await MainActor.run {
                        self.onToast("已传输 \(uploadedPaths.count) 项到远端")
                    }
                } else {
                    _ = try await api.postClipboard(payload)
                    await MainActor.run {
                        self.onToast("已上传 \(uploadedPaths.count) 项，正在远端粘贴…")
                        self.onSendPasteKey()
                    }
                }
            } catch {
                if !Task.isCancelled {
                    await MainActor.run {
                        self.onToast("上传失败：\(error.localizedDescription)")
                    }
                }
            }
        }
    }

    struct UploadEntry: Sendable {
        let url: URL
        let relativePath: String
        let isDirectory: Bool
        let isRoot: Bool
    }

    private nonisolated static func fileMode(at url: URL) -> mode_t? {
        var info = stat()
        guard Darwin.lstat(url.path, &info) == 0 else { return nil }
        return info.st_mode & S_IFMT
    }

    nonisolated static func collectUploadEntries(from urls: [URL]) -> [UploadEntry] {
        let fm = FileManager.default
        var entries: [UploadEntry] = []
        for input in urls {
            let fileURL = (input as NSURL).filePathURL ?? input
            // Check the selected item before resolving symlinks in its parent path.
            guard fileURL.isFileURL, let inputMode = fileMode(at: fileURL), inputMode != S_IFLNK else { continue }
            let url = fileURL.resolvingSymlinksInPath().standardizedFileURL
            guard url.lastPathComponent != ".DS_Store", let mode = fileMode(at: url),
                  mode == S_IFREG || mode == S_IFDIR else { continue }
            if mode == S_IFREG {
                entries.append(UploadEntry(url: url, relativePath: "", isDirectory: false, isRoot: true))
            } else {
                let rootName = url.lastPathComponent
                entries.append(UploadEntry(url: url, relativePath: rootName, isDirectory: true, isRoot: true))
                let basePath = url.path + "/"
                if let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: []) {
                    for case let child as URL in enumerator {
                        guard let childMode = fileMode(at: child), childMode == S_IFREG || childMode == S_IFDIR else {
                            continue
                        }
                        if child.lastPathComponent == ".DS_Store" {
                            if childMode == S_IFDIR { enumerator.skipDescendants() }
                            continue
                        }
                        let childPath = child.standardizedFileURL.path
                        guard childPath.hasPrefix(basePath) else { continue }
                        let suffix = String(childPath.dropFirst(basePath.count))
                        let rel = "\(rootName)/\(suffix)"
                        entries.append(UploadEntry(url: child, relativePath: rel, isDirectory: childMode == S_IFDIR, isRoot: false))
                    }
                }
            }
        }
        return entries
    }
}
