import Foundation

struct ViewerDisplayInfo: Decodable, Equatable, Sendable {
    let id: String
    let name: String?
    let width: Int
    let height: Int
    let pixelWidth: Int?
    let pixelHeight: Int?
    let primary: Bool?
    let isVirtual: Bool?
    let mirrored: Bool?
    let hdr: Bool?
    let canRestore: Bool?
    let modes: [[Int]]?

    var isHiDPI: Bool {
        if let pixelWidth, width > 0 {
            return pixelWidth >= width * 2
        }
        return false
    }

    var displayName: String {
        if let name, !name.isEmpty { return name }
        return isVirtual == true ? "Virtual Display" : "Display \(id)"
    }
}

struct ViewerHostStatus: Decodable, Sendable {
    let name: String?
    let platform: String?
    let codecs: [String]?
    let displays: [ViewerDisplayInfo]?
    let virtualDisplays: Bool?

    var supportsHEVC: Bool {
        (codecs ?? []).contains { $0.uppercased() == "H265" || $0.uppercased() == "HEVC" }
    }
}

struct ViewerOfferRequest: Encodable, Sendable {
    let sdp: String
    let displayID: String
    let fps: Int
    let audio: Bool
    let maxBitrateMbps: Int?
    let codec: String?
    let preferredCodec: String?
    let hevcLevel: Int?
    let clientId: String
    let showCursor: Bool?
}

struct ViewerOfferResponse: Decodable, Sendable {
    let sessionID: String
    let sdp: String
}

struct ViewerAudioResponse: Decodable, Sendable {
    let sdp: String
}

struct RemoteClipboardResponse: Decodable, Sendable {
    let text: String?
}

struct UploadedFileInfo: Decodable, Sendable {
    let name: String?
    let path: String?
}

enum ViewerAPIError: LocalizedError, Equatable {
    case invalidURL
    case unauthorized
    case rateLimited(retryAfter: Int?)
    case httpError(status: Int, message: String)
    case network(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid host URL."
        case .unauthorized:
            return "Authentication required."
        case .rateLimited(let retryAfter):
            if let retryAfter {
                return "Too many attempts. Retry in \(retryAfter)s."
            }
            return "Too many attempts. Please wait."
        case .httpError(let status, let message):
            return message.isEmpty ? "Host returned HTTP \(status)." : message
        case .network(let message):
            return message
        }
    }
}

enum ViewerPasscodeParser {
    /// Extracts a 6-character passcode from raw input or pasted share URLs (`/t/XXXXXX` or `?token=XXXXXX`).
    static func extractPasscode(from raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let components = URLComponents(string: trimmed),
           let scheme = components.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            if let token = components.queryItems?.first(where: { $0.name.lowercased() == "token" })?.value,
               !token.isEmpty {
                return token.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let parts = components.path.split(separator: "/")
            if let idx = parts.firstIndex(of: "t"), idx + 1 < parts.count {
                return String(parts[idx + 1]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return trimmed
    }

    static func originHeader(for baseURL: URL) -> String? {
        guard let scheme = baseURL.scheme?.lowercased(),
              let components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              let host = components.percentEncodedHost,
              !host.isEmpty else {
            return nil
        }
        if let port = baseURL.port {
            let isDefaultPort = (scheme == "http" && port == 80) || (scheme == "https" && port == 443)
            return isDefaultPort ? "\(scheme)://\(host)" : "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }
}

final class ViewerAPIClient: @unchecked Sendable {
    let baseURL: URL
    let origin: String
    private let session: URLSession
    private let transferSession: URLSession
    private let cookieStorage: HTTPCookieStorage

    init(baseURL: URL) {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        components?.path = ""
        components?.query = nil
        components?.fragment = nil
        let normalizedBase = components?.url ?? baseURL
        self.baseURL = normalizedBase
        self.origin = ViewerPasscodeParser.originHeader(for: normalizedBase) ?? normalizedBase.absoluteString

        let storage = HTTPCookieStorage.shared
        self.cookieStorage = storage
        let config = URLSessionConfiguration.default
        config.connectionProxyDictionary = [:]
        config.httpCookieStorage = storage
        config.httpShouldSetCookies = true
        config.httpCookieAcceptPolicy = .always
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 120
        self.session = URLSession(configuration: config)

        let transferConfig = URLSessionConfiguration.default
        transferConfig.connectionProxyDictionary = [:]
        transferConfig.httpCookieStorage = storage
        transferConfig.httpShouldSetCookies = true
        transferConfig.httpCookieAcceptPolicy = .always
        transferConfig.timeoutIntervalForRequest = 60
        transferConfig.timeoutIntervalForResource = 0
        self.transferSession = URLSession(configuration: transferConfig)
    }

    deinit {
        session.finishTasksAndInvalidate()
        transferSession.finishTasksAndInvalidate()
    }

    func fetchStatus() async throws -> ViewerHostStatus {
        let data = try await send(path: "/api/status", method: "GET", body: nil)
        return try JSONDecoder().decode(ViewerHostStatus.self, from: data)
    }

    func authenticate(rawInput: String) async throws {
        let token = ViewerPasscodeParser.extractPasscode(from: rawInput)
        guard !token.isEmpty else {
            throw ViewerAPIError.unauthorized
        }
        let body = try JSONEncoder().encode(["token": token])
        _ = try await send(path: "/api/direct-auth", method: "POST", body: body, contentType: "application/json")
    }

    func sendOffer(_ offer: ViewerOfferRequest) async throws -> ViewerOfferResponse {
        let body = try JSONEncoder().encode(offer)
        let data = try await send(path: "/api/offer", method: "POST", body: body, contentType: "application/json")
        return try JSONDecoder().decode(ViewerOfferResponse.self, from: data)
    }

    func enableAudio(sessionID: String, sdp: String) async throws -> ViewerAudioResponse {
        let encodedID = encodePathSegment(sessionID)
        let body = try JSONEncoder().encode(["sdp": sdp])
        let data = try await send(
            path: "/api/sessions/\(encodedID)/audio",
            method: "POST",
            body: body,
            contentType: "application/json"
        )
        return try JSONDecoder().decode(ViewerAudioResponse.self, from: data)
    }

    func updateStream(
        sessionID: String,
        maxBitrateMbps: Int? = nil,
        updateBitrate: Bool = false,
        fps: Int? = nil,
        showCursor: Bool? = nil
    ) async throws {
        let encodedID = encodePathSegment(sessionID)
        var payload: [String: Any] = ["updateBitrate": updateBitrate]
        if let maxBitrateMbps { payload["maxBitrateMbps"] = maxBitrateMbps }
        if let fps { payload["fps"] = fps }
        if let showCursor { payload["showCursor"] = showCursor }
        let body = try JSONSerialization.data(withJSONObject: payload)
        _ = try await send(
            path: "/api/sessions/\(encodedID)/stream",
            method: "POST",
            body: body,
            contentType: "application/json"
        )
    }

    func switchDisplay(
        sessionID: String,
        displayId: String,
        maxBitrateMbps: Int? = nil,
        fps: Int? = nil
    ) async throws {
        let encodedID = encodePathSegment(sessionID)
        var payload: [String: Any] = ["displayId": displayId]
        if let maxBitrateMbps {
            payload["maxBitrateMbps"] = maxBitrateMbps
            payload["updateBitrate"] = true
        }
        if let fps { payload["fps"] = fps }
        let body = try JSONSerialization.data(withJSONObject: payload)
        _ = try await send(
            path: "/api/sessions/\(encodedID)/display",
            method: "POST",
            body: body,
            contentType: "application/json"
        )
    }

    func setDisplayMode(
        displayId: String,
        width: Int,
        height: Int,
        hiDPI: Bool,
        mirror: Bool? = nil
    ) async throws -> ViewerDisplayInfo {
        let encodedID = encodePathSegment(displayId)
        var payload: [String: Any] = ["width": width, "height": height, "hiDPI": hiDPI]
        if let mirror { payload["mirror"] = mirror }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let data = try await send(
            path: "/api/displays/\(encodedID)/mode",
            method: "POST",
            body: body,
            contentType: "application/json"
        )
        return try JSONDecoder().decode(ViewerDisplayInfo.self, from: data)
    }

    func createVirtualDisplay(width: Int, height: Int, hiDPI: Bool, mirror: Bool) async throws -> ViewerDisplayInfo {
        let payload: [String: Any] = ["width": width, "height": height, "hiDPI": hiDPI, "mirror": mirror]
        let body = try JSONSerialization.data(withJSONObject: payload)
        let data = try await send(
            path: "/api/displays",
            method: "POST",
            body: body,
            contentType: "application/json"
        )
        return try JSONDecoder().decode(ViewerDisplayInfo.self, from: data)
    }

    func removeVirtualDisplay(displayId: String) async throws {
        _ = try await send(path: "/api/displays/\(encodePathSegment(displayId))", method: "DELETE", body: nil)
    }

    func closeSession(sessionID: String) async {
        let encodedID = encodePathSegment(sessionID)
        _ = try? await send(path: "/api/sessions/\(encodedID)", method: "DELETE", body: nil)
    }

    func restoreDisplayMode(displayId: String) async throws -> ViewerDisplayInfo {
        let encodedID = encodePathSegment(displayId)
        let body = try JSONSerialization.data(withJSONObject: ["restore": true])
        let data = try await send(
            path: "/api/displays/\(encodedID)/mode",
            method: "POST",
            body: body,
            contentType: "application/json"
        )
        return try JSONDecoder().decode(ViewerDisplayInfo.self, from: data)
    }

    func fetchClipboard() async throws -> RemoteClipboardResponse {
        let data = try await send(path: "/api/clipboard", method: "GET", body: nil)
        return try JSONDecoder().decode(RemoteClipboardResponse.self, from: data)
    }

    @discardableResult
    func postClipboard(_ payload: [String: Any]) async throws -> [String: Any] {
        let body = try JSONSerialization.data(withJSONObject: payload)
        let data = try await send(
            path: "/api/clipboard",
            method: "POST",
            body: body,
            contentType: "application/json"
        )
        guard !data.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return obj
    }

    func uploadFile(
        url: URL,
        relativePath: String,
        isDirectory: Bool,
        transferId: String,
        destination: String = "clipboard"
    ) async throws -> UploadedFileInfo {
        guard let targetURL = makeURL(path: "/api/files/upload") else {
            throw ViewerAPIError.invalidURL
        }
        var request = URLRequest(url: targetURL)
        request.httpMethod = "POST"
        request.setValue(origin, forHTTPHeaderField: "Origin")
        let leafName = url.lastPathComponent.isEmpty ? (isDirectory ? "folder" : "file") : url.lastPathComponent
        request.setValue(encodeHeaderValue(leafName), forHTTPHeaderField: "X-Filename")
        if isDirectory {
            request.setValue("directory", forHTTPHeaderField: "X-Entry-Type")
        }
        if !relativePath.isEmpty {
            request.setValue(encodeHeaderValue(relativePath), forHTTPHeaderField: "X-Relative-Path")
        }
        request.setValue(transferId, forHTTPHeaderField: "X-Transfer-Id")
        request.setValue(destination, forHTTPHeaderField: "X-Destination")

        let data: Data
        let response: URLResponse
        if isDirectory {
            (data, response) = try await transferSession.data(for: request)
        } else {
            (data, response) = try await transferSession.upload(for: request, fromFile: url)
        }
        try validate(response: response, data: data)
        if let decoded = try? JSONDecoder().decode(UploadedFileInfo.self, from: data) {
            return decoded
        }
        let fallbackPath = relativePath.isEmpty ? "\(transferId)/\(leafName)" : "\(transferId)/\(relativePath)"
        return UploadedFileInfo(name: leafName, path: fallbackPath)
    }

    func uploadData(
        _ payload: Data,
        filename: String,
        transferId: String,
        destination: String = "clipboard"
    ) async throws -> UploadedFileInfo {
        guard let targetURL = makeURL(path: "/api/files/upload") else {
            throw ViewerAPIError.invalidURL
        }
        var request = URLRequest(url: targetURL)
        request.httpMethod = "POST"
        request.setValue(origin, forHTTPHeaderField: "Origin")
        request.setValue(encodeHeaderValue(filename), forHTTPHeaderField: "X-Filename")
        request.setValue(transferId, forHTTPHeaderField: "X-Transfer-Id")
        request.setValue(destination, forHTTPHeaderField: "X-Destination")

        let (data, response) = try await transferSession.upload(for: request, from: payload)
        try validate(response: response, data: data)
        if let decoded = try? JSONDecoder().decode(UploadedFileInfo.self, from: data) {
            return decoded
        }
        return UploadedFileInfo(name: filename, path: "\(transferId)/\(filename)")
    }

    func downloadFile(token: String, to destinationURL: URL) async throws {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw ViewerAPIError.invalidURL
        }
        components.path = "/api/files/download"
        components.queryItems = [URLQueryItem(name: "token", value: token)]
        guard let targetURL = components.url else {
            throw ViewerAPIError.invalidURL
        }
        let (tempURL, response) = try await transferSession.download(from: targetURL)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: tempURL)
            throw mapHTTPError(http: http, data: Data())
        }
        let fm = FileManager.default
        let parent = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }
        try fm.moveItem(at: tempURL, to: destinationURL)
    }

    private func send(
        path: String,
        method: String,
        body: Data?,
        contentType: String? = nil
    ) async throws -> Data {
        guard let url = makeURL(path: path) else {
            throw ViewerAPIError.invalidURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if method != "GET" {
            request.setValue(origin, forHTTPHeaderField: "Origin")
        }
        if let contentType {
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        request.httpBody = body
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw ViewerAPIError.network(error.localizedDescription)
        }
        try validate(response: response, data: data)
        return data
    }

    private func validate(response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else {
            throw ViewerAPIError.network("Invalid HTTP response.")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw mapHTTPError(http: http, data: data)
        }
    }

    private func mapHTTPError(http: HTTPURLResponse, data: Data) -> ViewerAPIError {
        if http.statusCode == 401 {
            return .unauthorized
        }
        if http.statusCode == 429 {
            let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init)
            return .rateLimited(retryAfter: retryAfter)
        }
        var message = ""
        if !data.isEmpty,
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let err = json["error"] as? String {
            message = err
        }
        return .httpError(status: http.statusCode, message: message)
    }

    private func makeURL(path: String) -> URL? {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        components?.path = path
        components?.query = nil
        components?.fragment = nil
        return components?.url
    }

    private func encodePathSegment(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? value
    }

    private func encodeHeaderValue(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}
