import AppKit
import ColorSync
import VirtualDisplay

@MainActor
final class PlatformDisplays {
    private struct VirtualSpec {
        let width: Int
        let height: Int
        let hiDPI: Bool
        let mirror: Bool

        var dictionary: [String: Any] { ["width": width, "height": height, "hiDPI": hiDPI, "mirror": mirror] }

        init(width: Int, height: Int, hiDPI: Bool, mirror: Bool = false) {
            self.width = width; self.height = height; self.hiDPI = hiDPI
            self.mirror = mirror
        }

        init?(dictionary dict: [String: Any]) {
            guard let w = JSONObject.int(dict, "width"),
                  let h = JSONObject.int(dict, "height"),
                  let d = JSONObject.bool(dict, "hiDPI") else { return nil }
            width = w; height = h; hiDPI = d
            mirror = JSONObject.bool(dict, "mirror") ?? false
        }
    }

    private struct Settings {
        var virtualDisplay: VirtualSpec?
        var originalModes: [String: PlatformDisplayMode]?
        var appliedModes: [String: PlatformDisplayMode]?

        init() {}

        init(dictionary dict: [String: Any]) {
            if let v = dict["virtualDisplay"] as? [String: Any] {
                virtualDisplay = VirtualSpec(dictionary: v)
            }
            if let orig = dict["originalModes"] as? [String: Any] {
                var map: [String: PlatformDisplayMode] = [:]
                for (k, v) in orig {
                    if let obj = v as? [String: Any], let m = PlatformDisplayMode(dictionary: obj) { map[k] = m }
                }
                originalModes = map
            }
            if let applied = dict["appliedModes"] as? [String: Any] {
                var map: [String: PlatformDisplayMode] = [:]
                for (k, v) in applied {
                    if let obj = v as? [String: Any], let m = PlatformDisplayMode(dictionary: obj) { map[k] = m }
                }
                appliedModes = map
            }
        }
    }

    private let file: URL
    private var monitor: TVVirtualMonitor?
    private var configuringVirtual = false
    private var settings = Settings()
    private var mirroredPhysicalSnapshot: (bounds: [CGDirectDisplayID: CGRect], modes: [CGDirectDisplayID: CGDisplayMode])?
    var virtualDisplayIDProvider: (() -> CGDirectDisplayID?)?
    var displayModeProvider: ((CGDirectDisplayID) -> PlatformDisplayMode?)?
    var applyVirtualHook: ((Int, Int, Bool) async throws -> Void)?
    var removeVirtualHook: (() -> Void)?

    private var activeVirtualDisplayID: CGDirectDisplayID? {
        virtualDisplayIDProvider?() ?? monitor?.displayID
    }

    var isVirtualMirrored: Bool {
        settings.virtualDisplay?.mirror == true || mirroredPhysicalSnapshot != nil
    }

    private func currentMode(for id: CGDirectDisplayID) -> PlatformDisplayMode? {
        displayModeProvider?(id) ?? CGDisplayCopyDisplayMode(id).map(PlatformDisplayMode.init)
    }

    private func applyVirtual(_ spec: VirtualSpec) async throws {
        guard !configuringVirtual else {
            throw PlatformError("A virtual display change is in progress.", status: 409)
        }
        configuringVirtual = true
        defer { configuringVirtual = false }
        if let hook = applyVirtualHook {
            try await hook(spec.width, spec.height, spec.hiDPI)
        } else {
            try await apply(spec)
        }
    }

    init(settingsURL: URL? = nil) {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        file = settingsURL ?? support.appending(path: "TailRemote/settings.json")
    }

    @inline(never)
    private func loadSavedVirtualSpec() throws -> VirtualSpec? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let dict = try JSONObject.decode(Data(contentsOf: file))
        settings = Settings(dictionary: dict)
        return settings.virtualDisplay
    }

    static func normalizedVirtualLogicalSize(width: Int, height: Int, hiDPI: Bool) -> (width: Int, height: Int)? {
        let limit = hiDPI ? 4096 : 8192
        guard (1...limit).contains(width), (1...limit).contains(height) else { return nil }
        let minWidth = 640
        let minHeight = 600
        if width >= minWidth && height >= minHeight {
            return (width, height)
        }
        let scale = max(Double(minWidth) / Double(width), Double(minHeight) / Double(height))
        let scaledW = max(minWidth, Int((Double(width) * scale / 2.0).rounded()) * 2)
        let scaledH = max(minHeight, Int((Double(height) * scale / 2.0).rounded()) * 2)
        guard scaledW <= limit, scaledH <= limit else { return nil }
        return (scaledW, scaledH)
    }

    static func validatedVirtualLogicalSize(width: Int, height: Int, hiDPI: Bool) throws -> (width: Int, height: Int) {
        let limit = hiDPI ? 4096 : 8192
        guard let normalized = normalizedVirtualLogicalSize(width: width, height: height, hiDPI: hiDPI) else {
            throw PlatformError("Display dimensions must be between 1 and \(limit) pixels per side.", status: 400)
        }
        return normalized
    }

    func restoreVirtual() async throws {
        if let saved = try loadSavedVirtualSpec() {
            if saved.mirror {
                try removeVirtual()
                return
            }
            let normalized = Self.normalizedVirtualLogicalSize(width: saved.width, height: saved.height, hiDPI: saved.hiDPI)
            let spec = normalized.map { VirtualSpec(width: $0.width, height: $0.height, hiDPI: saved.hiDPI) } ?? saved
            try await applyVirtual(spec)
        }
    }

    func setVirtual(width: Int, height: Int, hiDPI: Bool, mirror: Bool = false) async throws {
        let normalized = try Self.validatedVirtualLogicalSize(width: width, height: height, hiDPI: hiDPI)
        let spec = VirtualSpec(width: normalized.width, height: normalized.height, hiDPI: hiDPI, mirror: mirror)
        try await applyVirtual(spec)
        var next = settings
        next.virtualDisplay = spec
        next.originalModes?["virtual"] = nil
        next.appliedModes?["virtual"] = nil
        settings = next
        try save(next)
    }

    func removeVirtual() throws {
        guard !configuringVirtual else { throw PlatformError("A virtual display change is in progress.", status: 409) }
        try unmirrorPhysicalDisplays()
        removeVirtualHook?()
        monitor = nil
        var next = settings
        next.virtualDisplay = nil
        next.originalModes?["virtual"] = nil
        next.appliedModes?["virtual"] = nil
        settings = next
        try save(next)
    }

    @inline(never)
    private func prepareVirtualApply(_ spec: VirtualSpec, useRightEdge: Bool) throws -> (
        display: TVVirtualMonitor,
        bounds: [CGDirectDisplayID: CGRect],
        savedModes: [CGDirectDisplayID: CGDisplayMode],
        origin: CGPoint
    ) {
        let limit = spec.hiDPI ? 4096 : 8192
        guard (1...limit).contains(spec.width), (1...limit).contains(spec.height) else {
            throw PlatformError("Display dimensions must be between 1 and \(limit) pixels per side.")
        }
        let desktop = onlineDisplays().filter { $0 != monitor?.displayID }
        var bounds: [CGDirectDisplayID: CGRect] = [:]
        var savedModes: [CGDirectDisplayID: CGDisplayMode] = [:]
        var rightEdge: CGFloat = 0
        for pid in desktop {
            let rect = CGDisplayBounds(pid)
            bounds[pid] = rect
            if rect.maxX > rightEdge { rightEdge = rect.maxX }
            if let m = CGDisplayCopyDisplayMode(pid) { savedModes[pid] = m }
        }
        let origin = (useRightEdge ? nil : monitor.map { CGDisplayBounds($0.displayID).origin })
            ?? CGPoint(x: rightEdge, y: 0)
        guard let display = monitor ?? TVVirtualMonitor(name: "TailRemote Display"),
              display.configure(width: UInt(spec.width), height: UInt(spec.height), hiDPI: spec.hiDPI) else {
            throw PlatformError("macOS could not activate the requested virtual display mode.")
        }
        return (display, bounds, savedModes, origin)
    }

    @inline(never)
    private func extendDisplay(_ id: CGDirectDisplayID, origin: CGPoint, bounds: [CGDirectDisplayID: CGRect]) throws {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { throw PlatformError("Cannot configure displays.") }
        for other in onlineDisplays() where CGDisplayMirrorsDisplay(other) == id {
            CGConfigureDisplayMirrorOfDisplay(config, other, kCGNullDirectDisplay)
            if let position = bounds[other]?.origin {
                CGConfigureDisplayOrigin(config, other, Int32(position.x), Int32(position.y))
            }
        }
        CGConfigureDisplayMirrorOfDisplay(config, id, kCGNullDirectDisplay)
        CGConfigureDisplayOrigin(config, id, Int32(origin.x), Int32(origin.y))
        guard CGCompleteDisplayConfiguration(config, .forSession) == .success else {
            throw PlatformError("Could not extend the desktop onto the virtual display.")
        }
    }

    @inline(never)
    private func restoreSavedModes(_ savedModes: [CGDirectDisplayID: CGDisplayMode]) {
        for (pid, savedMode) in savedModes {
            if let current = CGDisplayCopyDisplayMode(pid),
               current.ioDisplayModeID != savedMode.ioDisplayModeID {
                _ = CGDisplaySetDisplayMode(pid, savedMode, nil)
            }
        }
    }

    private func configureMirroring(_ changes: (CGDisplayConfigRef) throws -> Void) throws {
        var pending: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&pending) == .success, let config = pending else {
            throw PlatformError("Cannot configure displays.")
        }
        do {
            try changes(config)
        } catch {
            CGCancelDisplayConfiguration(config)
            throw error
        }
        guard CGCompleteDisplayConfiguration(config, .forSession) == .success else {
            throw PlatformError("Could not apply the display layout.")
        }
    }

    private func promoteVirtualToMain(_ id: CGDirectDisplayID, width: Int) throws {
        try configureMirroring { config in
            guard CGConfigureDisplayMirrorOfDisplay(config, id, kCGNullDirectDisplay) == .success else {
                throw PlatformError("Could not prepare the virtual display as primary.")
            }
            guard CGConfigureDisplayOrigin(config, id, 0, 0) == .success else {
                throw PlatformError("Could not set the virtual display as primary.")
            }
            var offsetX = Int32(max(1, width))
            for pid in onlineDisplays() where pid != id {
                guard CGConfigureDisplayMirrorOfDisplay(config, pid, kCGNullDirectDisplay) == .success else {
                    throw PlatformError("Could not separate physical displays before mirroring.")
                }
                guard CGConfigureDisplayOrigin(config, pid, offsetX, 0) == .success else {
                    throw PlatformError("Could not reposition physical displays before mirroring.")
                }
                let w = Int32(max(1, Int(CGDisplayBounds(pid).width.rounded())))
                offsetX &+= w
            }
        }
    }

    private func mirrorPhysicalDisplays(onto id: CGDirectDisplayID, width: Int) async throws {
        let physicalIDs = onlineDisplays().filter { $0 != id }
        guard !physicalIDs.isEmpty else { return }
        try promoteVirtualToMain(id, width: width)
        var lastMirrored = false
        for attempt in 0..<4 {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: 120_000_000)
            }
            try configureMirroring { config in
                guard CGConfigureDisplayMirrorOfDisplay(config, id, kCGNullDirectDisplay) == .success else {
                    throw PlatformError("Could not set the virtual display as the mirror source.")
                }
                guard CGConfigureDisplayOrigin(config, id, 0, 0) == .success else {
                    throw PlatformError("Could not keep the virtual display as primary.")
                }
                for pid in physicalIDs {
                    guard CGConfigureDisplayMirrorOfDisplay(config, pid, id) == .success else {
                        throw PlatformError("Could not mirror the physical displays.")
                    }
                }
            }
            lastMirrored = physicalIDs.allSatisfy { CGDisplayMirrorsDisplay($0) == id }
            if lastMirrored { return }
        }
        if !lastMirrored {
            throw PlatformError("macOS did not mirror the physical display onto the virtual display.")
        }
    }

    private func unmirrorPhysicalDisplays() throws {
        guard let snapshot = mirroredPhysicalSnapshot else { return }
        try configureMirroring { config in
            for pid in onlineDisplays() where pid != monitor?.displayID {
                if CGDisplayMirrorsDisplay(pid) != kCGNullDirectDisplay {
                    guard CGConfigureDisplayMirrorOfDisplay(config, pid, kCGNullDirectDisplay) == .success else {
                        throw PlatformError("Could not unmirror the physical displays.")
                    }
                }
                if let origin = snapshot.bounds[pid]?.origin {
                    guard CGConfigureDisplayOrigin(config, pid, Int32(origin.x), Int32(origin.y)) == .success else {
                        throw PlatformError("Could not restore the physical display positions.")
                    }
                }
            }
        }
        restoreSavedModes(snapshot.modes)
        mirroredPhysicalSnapshot = nil
    }

    private func apply(_ spec: VirtualSpec) async throws {
        let previousSnapshot = mirroredPhysicalSnapshot
        try unmirrorPhysicalDisplays()
        let prepared = try prepareVirtualApply(spec, useRightEdge: previousSnapshot != nil)
        let display = prepared.display
        let id = display.displayID
        try extendDisplay(id, origin: prepared.origin, bounds: prepared.bounds)
        var mode = try await publishedMode(for: spec, on: id)
        if CGDisplayIsInMirrorSet(id) != 0 { try extendDisplay(id, origin: prepared.origin, bounds: prepared.bounds) }
        if CGDisplayCopyDisplayMode(id)?.ioDisplayModeID != mode.ioDisplayModeID {
            var lastResult: CGError = .success
            for attempt in 0..<5 {
                if attempt > 0 {
                    try await Task.sleep(nanoseconds: 100_000_000)
                    if CGDisplayIsInMirrorSet(id) != 0 { try extendDisplay(id, origin: prepared.origin, bounds: prepared.bounds) }
                    mode = try await publishedMode(for: spec, on: id)
                    if CGDisplayCopyDisplayMode(id)?.ioDisplayModeID == mode.ioDisplayModeID {
                        lastResult = .success
                        break
                    }
                }
                lastResult = CGDisplaySetDisplayMode(id, mode, nil)
                if lastResult == .success { break }
            }
            guard lastResult == .success else {
                throw PlatformError("macOS could not activate the requested virtual display mode.")
            }
        }
        if CGDisplayIsInMirrorSet(id) != 0 { try extendDisplay(id, origin: prepared.origin, bounds: prepared.bounds) }
        restoreSavedModes(prepared.savedModes)
        if spec.mirror {
            mirroredPhysicalSnapshot = previousSnapshot ?? (prepared.bounds, prepared.savedModes)
            do {
                try await mirrorPhysicalDisplays(onto: id, width: spec.width)
            } catch {
                try? unmirrorPhysicalDisplays()
                throw error
            }
        }
        monitor = display
    }

    private func onlineDisplays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    private func publishedMode(for spec: VirtualSpec, on id: CGDirectDisplayID) async throws -> CGDisplayMode {
        let scale = spec.hiDPI ? 2 : 1
        func lookup() -> CGDisplayMode? {
            let matches = PlatformDisplayMode.available(on: id).filter {
                $0.width == spec.width && $0.height == spec.height &&
                $0.pixelWidth == spec.width * scale && $0.pixelHeight == spec.height * scale
            }
            return matches.first(where: { $0.isUsableForDesktopGUI() }) ?? matches.first
        }
        if let mode = lookup() { return mode }

        let (changes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                               object: nil, queue: .main) { _ in continuation.yield(()) }
        let timeout = Task {
            try? await Task.sleep(for: .seconds(3))
            continuation.finish()
        }
        defer {
            NotificationCenter.default.removeObserver(observer)
            timeout.cancel()
        }
        for await _ in changes {
            if let mode = lookup() { return mode }
        }
        if let mode = lookup() { return mode }
        let available = PlatformDisplayMode.available(on: id).map { "\($0.width)×\($0.height)@\($0.pixelWidth)" }
        throw PlatformError("macOS did not publish \(spec.width) × \(spec.height) at \(scale)×. Available modes: \(available.joined(separator: ", ")).")
    }

    private func save(_ next: Settings) throws {
        var root = SettingsStore.readDictionary(from: file)
        root["virtualDisplay"] = next.virtualDisplay?.dictionary
        root["originalModes"] = next.originalModes?.mapValues(\.dictionary)
        root["appliedModes"] = next.appliedModes?.mapValues(\.dictionary)
        try SettingsStore.writeDictionary(root, to: file)
        settings = next
    }

    private func stableID(_ id: CGDirectDisplayID) -> String? {
        if id == activeVirtualDisplayID { return "virtual" }
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
        return (CFUUIDCreateString(nil, uuid) as String).lowercased()
    }

    func resolve(_ id: String) -> CGDirectDisplayID? {
        if id == "main" { return CGMainDisplayID() }
        if id == "virtual" { return activeVirtualDisplayID }
        return NSScreen.screens.compactMap(\.platformDisplayID).first { stableID($0) == id }
    }

    func match(_ id: CGDirectDisplayID, width: Int, height: Int, hiDPI: Bool, mirror: Bool? = nil) async throws {
        guard let key = stableID(id) else {
            throw PlatformError("This display is unavailable.", status: 404)
        }
        guard width > 0, height > 0 else { throw PlatformError("The display size must be positive.", status: 400) }
        if id == activeVirtualDisplayID {
            let normalized = try Self.validatedVirtualLogicalSize(width: width, height: height, hiDPI: hiDPI)
            guard let current = currentMode(for: id) else {
                throw PlatformError("This display is unavailable.", status: 404)
            }
            let scale = hiDPI ? 2 : 1
            let layout = mirror ?? settings.virtualDisplay?.mirror ?? isVirtualMirrored
            if (normalized.width, normalized.height) == (current.width, current.height),
               current.pixelWidth == current.width * scale, current.pixelHeight == current.height * scale,
               layout == isVirtualMirrored { return }
            let spec = VirtualSpec(width: normalized.width, height: normalized.height, hiDPI: hiDPI, mirror: layout)
            try await applyVirtual(spec)
            var next = recordingOriginal(current, applied: currentMode(for: id), for: key)
            let baseline = next.virtualDisplay ?? spec
            next.virtualDisplay = VirtualSpec(width: baseline.width, height: baseline.height, hiDPI: baseline.hiDPI, mirror: layout)
            settings = next
            try save(next)
            return
        }

        guard let current = CGDisplayCopyDisplayMode(id) else {
            throw PlatformError("This display is unavailable.", status: 404)
        }
        guard let target = PlatformDisplayMode.matching(on: id, current: current, width: width, height: height, hiDPI: hiDPI) else {
            throw PlatformError("Unsupported display mode", status: 422)
        }
        if target.ioDisplayModeID == current.ioDisplayModeID { return }
        // The physical change lasts for the login session, including restarts.
        try save(recordingOriginal(PlatformDisplayMode(current), applied: PlatformDisplayMode(target), for: key))
        try PlatformDisplayMode.set(target, on: id)
    }

    private func recordingOriginal(_ mode: PlatformDisplayMode, applied: PlatformDisplayMode? = nil, for key: String) -> Settings {
        var next = settings
        var originals = next.originalModes ?? [:]
        if originals[key] == nil { originals[key] = mode }
        next.originalModes = originals
        if let applied {
            var appliedMap = next.appliedModes ?? [:]
            appliedMap[key] = applied
            next.appliedModes = appliedMap
        }
        return next
    }

    func restorePhysicalModes() {
        guard let originals = settings.originalModes, !originals.isEmpty else { return }
        for key in originals.keys where key != "virtual" {
            guard let id = resolve(key), id != activeVirtualDisplayID,
                  let current = CGDisplayCopyDisplayMode(id),
                  let original = settings.originalModes?[key] else { continue }
            if let applied = settings.appliedModes?[key], !applied.matches(current) {
                var next = settings
                next.originalModes?[key] = nil
                next.appliedModes?[key] = nil
                try? save(next)
                continue
            }
            if !original.matches(current) {
                guard let target = original.restored(from: PlatformDisplayMode.available(on: id)) else { continue }
                guard (try? PlatformDisplayMode.set(target, on: id)) != nil else { continue }
            }
            var next = settings
            next.originalModes?[key] = nil
            next.appliedModes?[key] = nil
            try? save(next)
        }
    }

    func restoreForTermination() {
        if activeVirtualDisplayID != nil, isVirtualMirrored {
            try? removeVirtual()
        }
        restorePhysicalModes()
    }

    func restoreMatchedModes() async {
        while configuringVirtual {
            do { try await Task.sleep(for: .milliseconds(50)) }
            catch { return }
        }
        guard !Task.isCancelled else { return }
        if activeVirtualDisplayID != nil, isVirtualMirrored {
            try? removeVirtual()
            guard activeVirtualDisplayID == nil else { return }
        }
        restorePhysicalModes()
        guard let id = activeVirtualDisplayID, settings.originalModes?["virtual"] != nil else { return }
        try? await restoreMode(id, onlyIfUnchanged: true)
    }

    func restoreMode(_ id: CGDirectDisplayID, onlyIfUnchanged: Bool = false) async throws {
        guard let key = stableID(id), let current = currentMode(for: id) else {
            throw PlatformError("This display is unavailable.", status: 404)
        }
        guard let original = settings.originalModes?[key] else { return }
        if onlyIfUnchanged, let applied = settings.appliedModes?[key], !applied.matches(current) {
            var next = settings
            next.originalModes?[key] = nil
            next.appliedModes?[key] = nil
            try save(next)
            return
        }
        var restoredVirtual: VirtualSpec?
        if !original.matches(current) {
            if id == activeVirtualDisplayID {
                let spec = VirtualSpec(width: original.width, height: original.height,
                                       hiDPI: original.pixelWidth > original.width, mirror: isVirtualMirrored)
                try await applyVirtual(spec)
                restoredVirtual = spec
            } else {
                guard let target = original.restored(from: PlatformDisplayMode.available(on: id)) else {
                    throw PlatformError("This display no longer offers its original mode.", status: 422)
                }
                try PlatformDisplayMode.set(target, on: id)
            }
        }
        var next = settings
        if let restoredVirtual { next.virtualDisplay = restoredVirtual }
        next.originalModes?[key] = nil
        next.appliedModes?[key] = nil
        try save(next)
    }

    func row(_ id: CGDirectDisplayID, name: String? = nil) -> [String: Any]? {
        guard let key = stableID(id), let mode = currentMode(for: id) else { return nil }
        let virtual = id == activeVirtualDisplayID
        let name = name ?? NSScreen.screens.first { $0.platformDisplayID == id }?.localizedName
        let cgMode = CGDisplayCopyDisplayMode(id)
        let swap = cgMode.map { PlatformDisplayMode.swapsAxes(display: id, mode: $0) } ?? false
        var info: [String: Any] = [
            "id": key, "name": name ?? (virtual ? "TailRemote Display" : "Display"),
            "width": swap ? mode.height : mode.width, "height": swap ? mode.width : mode.height,
            "pixelWidth": swap ? mode.pixelHeight : mode.pixelWidth,
            "pixelHeight": swap ? mode.pixelWidth : mode.pixelHeight, "refreshRate": mode.refreshRate,
            "primary": id == CGMainDisplayID(), "isVirtual": virtual,
            "canRestore": settings.originalModes?[key].map { !$0.matches(mode) } ?? false,
        ]
        if virtual {
            info["mirrored"] = isVirtualMirrored
        } else if let cgMode {
            info["modes"] = PlatformDisplayMode.compatibleModes(on: id, current: cgMode)
        }
        return info
    }

    func list() -> [[String: Any]] {
        var rows = NSScreen.screens.compactMap { screen in
            screen.platformDisplayID.flatMap { row($0, name: screen.localizedName) }
        }
        if let id = activeVirtualDisplayID, !rows.contains(where: { $0["isVirtual"] as? Bool == true }), let pending = row(id) {
            rows.append(pending)
        }
        return rows
    }
}

private extension NSScreen {
    var platformDisplayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

struct PlatformError: LocalizedError {
    var errorDescription: String?
    var status: Int
    init(_ message: String, status: Int = 500) { errorDescription = message; self.status = status }
}
