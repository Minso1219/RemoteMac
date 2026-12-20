import AppKit
import Foundation
import UniformTypeIdentifiers

struct RemoteClipboardFile: Equatable, Sendable {
    let token: String
    let name: String
    let size: Int64
}

final class RemoteFilePromiseProvider: NSFilePromiseProvider {
    let remoteFile: RemoteClipboardFile

    init(remoteFile: RemoteClipboardFile, delegate: NSFilePromiseProviderDelegate) {
        self.remoteFile = remoteFile
        let ext = (remoteFile.name as NSString).pathExtension
        let utType = UTType(filenameExtension: ext) ?? .data
        super.init(fileType: utType.identifier, delegate: delegate)
    }

    static func inferredUTTypeIdentifier(for filename: String) -> String {
        let ext = (filename as NSString).pathExtension
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext) else {
            return UTType.data.identifier
        }
        return type.identifier
    }
}

@MainActor
final class NativeClipboardBridge: NSObject, NSFilePromiseProviderDelegate {
    private let api: ViewerAPIClient
    private let onToast: (String) -> Void
    private let onSendPasteKey: () -> Void
    private let downloadQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.minso.remotemac.file-promise"
        q.maxConcurrentOperationCount = 2
        return q
    }()

    private var lastSyncedChangeCount: Int = -1
    private var lastRemoteText: String?
    private var remoteOwnsClipboard = false
    private var activeUploadTask: Task<Void, Never>?

    init(
        api: ViewerAPIClient,
        onToast: @escaping (String) -> Void,
        onSendPasteKey: @escaping () -> Void
    ) {
        self.api = api
        self.onToast = onToast
        self.onSendPasteKey = onSendPasteKey
        super.init()
    }

    func cancel() {
        activeUploadTask?.cancel()
        activeUploadTask = nil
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
            let size = (dict["size"] as? NSNumber)?.int64Value ?? 0
            return RemoteClipboardFile(token: token, name: name, size: size)
        }
    }

    // MARK: - Remote -> Local (DataChannel JSON)

    func handleRemoteMessage(_ json: [String: Any]) {
        guard let type = json["type"] as? String else { return }
        switch type {
        case "clipboard-rich":
            remoteOwnsClipboard = true
            lastSyncedChangeCount = NSPasteboard.general.changeCount
        case "clipboard-text":
            if let fetch = json["fetch"] as? Bool, fetch, json["text"] == nil {
                Task { [weak self] in
                    guard let self else { return }
                    if let res = try? await self.api.fetchClipboard(), let text = res.text {
                        await MainActor.run {
                            self.writeRemoteTextToLocalPasteboard(text)
                        }
                    }
                }
                return
            }
            if let text = json["text"] as? String {
                writeRemoteTextToLocalPasteboard(text)
            }
        case "clipboard-file":
            let files = Self.parseRemoteFiles(from: json)
            guard !files.isEmpty else { return }
            let providers = files.map { RemoteFilePromiseProvider(remoteFile: $0, delegate: self) }
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.writeObjects(providers)
            remoteOwnsClipboard = true
            lastSyncedChangeCount = pb.changeCount
            lastRemoteText = nil
            if files.count == 1 {
                onToast("已同步远端文件「\(files[0].name)」，可在 Finder 中直接 ⌘+V 粘贴")
            } else {
                onToast("已同步 \(files.count) 个远端文件，可在 Finder 中直接 ⌘+V 粘贴")
            }
        default:
            break
        }
    }

    private func writeRemoteTextToLocalPasteboard(_ text: String) {
        if text == lastRemoteText && remoteOwnsClipboard {
            return
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        lastRemoteText = text
        remoteOwnsClipboard = true
        lastSyncedChangeCount = pb.changeCount
    }

    // MARK: - Local -> Remote (Cmd+V)

    func handleLocalPasteShortcut() {
        let pb = NSPasteboard.general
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
            let transferId = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
            let entries = Self.collectUploadEntries(from: urls)
            guard !entries.isEmpty else { return }

            await MainActor.run {
                self.onToast("正在上传 \(entries.count) 项到远端…")
            }

            var uploadedPaths: [String] = []
            let topLevelRoots = Set(urls.map { $0.lastPathComponent })
            do {
                for (index, entry) in entries.enumerated() {
                    if Task.isCancelled { return }
                    let res = try await api.uploadFile(
                        url: entry.url,
                        relativePath: entry.relativePath,
                        isDirectory: entry.isDirectory,
                        transferId: String(transferId),
                        destination: "clipboard"
                    )
                    let path = res.path ?? "\(transferId)/\(entry.relativePath.isEmpty ? (res.name ?? entry.url.lastPathComponent) : entry.relativePath)"
                    if entry.isRoot || entry.relativePath.isEmpty || topLevelRoots.contains(entry.relativePath) {
                        uploadedPaths.append(path)
                    }
                    if entries.count > 1 && (index + 1 == entries.count || (index + 1) % 5 == 0) {
                        await MainActor.run {
                            self.onToast("正在上传 \(index + 1)/\(entries.count)…")
                        }
                    }
                }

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
                await MainActor.run {
                    self.onToast("上传失败：\(error.localizedDescription)")
                }
            }
        }
    }

    private struct UploadEntry {
        let url: URL
        let relativePath: String
        let isDirectory: Bool
        let isRoot: Bool
    }

    private static func collectUploadEntries(from urls: [URL]) -> [UploadEntry] {
        let fm = FileManager.default
        var entries: [UploadEntry] = []
        for url in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if !isDir.boolValue {
                entries.append(UploadEntry(url: url, relativePath: "", isDirectory: false, isRoot: true))
            } else {
                let rootName = url.lastPathComponent
                entries.append(UploadEntry(url: url, relativePath: rootName, isDirectory: true, isRoot: true))
                let basePath = url.standardizedFileURL.path
                if let enumerator = fm.enumerator(
                    at: url,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                ) {
                    for case let child as URL in enumerator {
                        let childPath = child.standardizedFileURL.path
                        guard childPath.hasPrefix(basePath + "/") else { continue }
                        let suffix = String(childPath.dropFirst(basePath.count + 1))
                        let rel = "\(rootName)/\(suffix)"
                        let isChildDir = (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                        entries.append(UploadEntry(url: child, relativePath: rel, isDirectory: isChildDir, isRoot: false))
                    }
                }
            }
        }
        return entries
    }

    // MARK: - NSFilePromiseProviderDelegate

    nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        (filePromiseProvider as? RemoteFilePromiseProvider)?.remoteFile.name ?? "remote-file"
    }

    nonisolated func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        // Return a dedicated background queue for Finder lazy paste downloads.
        let q = OperationQueue()
        q.name = "com.minso.remotemac.file-promise-worker"
        q.maxConcurrentOperationCount = 1
        return q
    }

    nonisolated func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        guard let provider = filePromiseProvider as? RemoteFilePromiseProvider else {
            completionHandler(NSError(domain: "RemoteMac", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid file promise."]))
            return
        }
        let remoteFile = provider.remoteFile
        let api = self.api
        Task {
            await MainActor.run { [weak self] in
                self?.onToast("正在下载「\(remoteFile.name)」…")
            }
            do {
                try await api.downloadFile(token: remoteFile.token, to: url)
                await MainActor.run { [weak self] in
                    self?.onToast("已粘贴「\(remoteFile.name)」")
                }
                completionHandler(nil)
            } catch {
                await MainActor.run { [weak self] in
                    self?.onToast("下载失败：\(error.localizedDescription)")
                }
                completionHandler(error)
            }
        }
    }
}
