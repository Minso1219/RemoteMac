import Darwin
import Foundation
import os

enum LANDiscovery {
    static let serviceType = "_tailremote._tcp."
    static let domain = "local."

    @MainActor static let localHostID: String = {
        let key = "LANDiscoveryHostID"
        let defaults = UserDefaults.standard
        if let id = defaults.string(forKey: key), UUID(uuidString: id) != nil { return id }
        let id = UUID().uuidString
        defaults.set(id, forKey: key)
        return id
    }()

    static func txtRecord(id: String, name: String, deviceType: String) -> Data {
        NetService.data(fromTXTRecord: [
            "v": Data("1".utf8),
            "id": Data(id.utf8),
            "name": Data(name.utf8),
            "deviceType": Data(deviceType.utf8)
        ])
    }

    static func peer(
        txtRecord: Data, addresses: [Data], port: Int, localHostID: String, localIPs: Set<String>
    ) -> DesktopPeer? {
        let txt = NetService.dictionary(fromTXTRecord: txtRecord)
        func field(_ key: String) -> String? {
            txt[key].flatMap { String(data: $0, encoding: .utf8) }
        }
        guard field("v") == "1",
              let id = field("id"), !id.isEmpty, id.caseInsensitiveCompare(localHostID) != .orderedSame,
              let name = field("name"), !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let deviceType = field("deviceType"), ["desktop", "laptop"].contains(deviceType),
              (1...65535).contains(port) else { return nil }
        let ips = Set(addresses.compactMap(ipv4Address).filter { !DirectNetwork.isExcludedIPv4($0) })
        guard ips.isDisjoint(with: localIPs),
              let ip = ips.sorted().first,
              let url = URL(string: "http://\(ip):\(port)") else { return nil }
        return DesktopPeer(id: "lan:\(id)", name: name, available: true, networkPath: "lan",
                           deviceType: deviceType, url: url, discoveredLANAddresses: ips)
    }

    private static func ipv4Address(_ data: Data) -> String? {
        guard data.count >= MemoryLayout<sockaddr_in>.size else { return nil }
        var address = data.withUnsafeBytes { $0.loadUnaligned(as: sockaddr_in.self) }
        guard address.sin_family == sa_family_t(AF_INET) else { return nil }
        var output = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &address.sin_addr, &output, socklen_t(output.count)) != nil else { return nil }
        return String(decoding: output.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:)), as: UTF8.self)
    }
}

@MainActor
final class LANAdvertiser {
    private var service: NetService?
    private var terminated = false

    // Listener lifecycle changes enter the main queue in the server actor's order.
    nonisolated func update(port: UInt16?) {
        DispatchQueue.main.async { self.publish(port: port) }
    }

    func terminate() {
        publish(port: nil)
        terminated = true
    }

    private func publish(port: UInt16?) {
        guard !terminated else { return }
        service?.stop()
        service?.remove(from: .main, forMode: .common)
        service = nil
        guard let port else { return }

        let id = LANDiscovery.localHostID
        let service = NetService(domain: LANDiscovery.domain, type: LANDiscovery.serviceType,
                                 name: "\(id)-\(port)", port: Int32(port))
        service.schedule(in: .main, forMode: .common)
        service.setTXTRecord(LANDiscovery.txtRecord(id: id, name: Host.current().localizedName ?? "Mac",
                                                   deviceType: HostController.localDeviceType))
        // Publish the record for the existing HTTP listener.
        service.publish()
        self.service = service
    }
}

@MainActor
final class LANBrowser: NSObject, @preconcurrency NetServiceBrowserDelegate, @preconcurrency NetServiceDelegate {
    private let browser = NetServiceBrowser()
    private var running = false
    private var services: [String: NetService] = [:]
    private var resolved: [String: DesktopPeer] = [:]
    private let snapshot = OSAllocatedUnfairLock(initialState: [DesktopPeer]())

    nonisolated var peers: [DesktopPeer] { snapshot.withLock { $0 } }
    var onChange: (() -> Void)?

    func start() {
        guard !running else { return }
        running = true
        browser.delegate = self
        browser.schedule(in: .main, forMode: .common)
        browser.searchForServices(ofType: LANDiscovery.serviceType, inDomain: LANDiscovery.domain)
    }

    func stop() {
        running = false
        browser.stop()
        browser.delegate = nil
        browser.remove(from: .main, forMode: .common)
        for service in services.values { stopResolving(service) }
        services.removeAll()
        resolved.removeAll()
        updateSnapshot()
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard running, services[service.name] == nil else { return }
        services[service.name] = service
        service.delegate = self
        service.schedule(in: .main, forMode: .common)
        service.resolve(withTimeout: 5)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        guard let removed = services.removeValue(forKey: service.name) else { return }
        stopResolving(removed)
        resolved.removeValue(forKey: service.name)
        updateSnapshot()
    }

    func netServiceDidResolveAddress(_ service: NetService) {
        guard services[service.name] === service else { return }
        updatePeer(service, txtRecord: service.txtRecordData())
        service.startMonitoring()
    }

    func netService(_ service: NetService, didUpdateTXTRecord data: Data) {
        guard services[service.name] === service else { return }
        updatePeer(service, txtRecord: data)
    }

    func netService(_ service: NetService, didNotResolve errorDict: [String: NSNumber]) {
        let name = service.name
        guard services[name] === service else { return }
        let identity = ObjectIdentifier(service)
        // Retry transient resolution failures while the record is still being browsed.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let current = self?.services[name], ObjectIdentifier(current) == identity else { return }
            current.resolve(withTimeout: 5)
        }
    }

    private func stopResolving(_ service: NetService) {
        service.delegate = nil
        service.stopMonitoring()
        service.stop()
        service.remove(from: .main, forMode: .common)
    }

    private func updatePeer(_ service: NetService, txtRecord: Data?) {
        resolved[service.name] = txtRecord.flatMap {
            LANDiscovery.peer(txtRecord: $0, addresses: service.addresses ?? [], port: service.port,
                              localHostID: LANDiscovery.localHostID,
                              localIPs: Set(DirectNetwork.interfaces().map(\.address)))
        }
        updateSnapshot()
    }

    private func updateSnapshot() {
        var ids = Set<String>()
        let unique = resolved.keys.sorted().compactMap { resolved[$0] }.filter { ids.insert($0.id).inserted }
        let peers = PeerDiscovery.mergePeers(tailscale: [], lan: unique)
        let changed = snapshot.withLock {
            guard $0 != peers else { return false }
            $0 = peers
            return true
        }
        if changed { onChange?() }
    }
}
