import Foundation

enum LANTokenVerifyError: Error, Sendable {
    case invalidPasscode
    case rateLimited(retryAfter: Int?)
    case network(String)
}

struct LANTokenStore: Sendable {
    static let shared = LANTokenStore()

    private static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "TailRemote/lan-tokens.json")
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }()

    private let url: URL

    init(url: URL? = nil) {
        self.url = url ?? Self.defaultURL
    }

    func token(for peerID: String) -> String? {
        SettingsStore.readDictionary(from: url)[peerID] as? String
    }

    func setToken(_ token: String, for peerID: String) {
        try? SettingsStore.update(at: url) { $0[peerID] = token }
    }

    func removeToken(for peerID: String) {
        try? SettingsStore.update(at: url) { $0.removeValue(forKey: peerID) }
    }

    static func directAuthURL(baseURL: URL, token: String) -> URL? {
        guard baseURL.scheme == "http",
              let host = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)?.percentEncodedHost,
              !host.isEmpty,
              let port = UInt16(exactly: baseURL.port ?? 80), port > 0,
              !token.isEmpty else { return nil }
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let encodedToken = token.addingPercentEncoding(withAllowedCharacters: unreserved) else { return nil }
        return URL(string: DirectNetwork.shareURL(ip: host, port: port, token: encodedToken))
    }

    static func verifyDirectToken(
        baseURL: URL, token: String,
        completion: @escaping @Sendable (Result<Void, LANTokenVerifyError>) -> Void
    ) {
        guard let scheme = baseURL.scheme,
              let host = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)?.percentEncodedHost,
              !host.isEmpty,
              let body = try? JSONEncoder().encode(["token": token]) else {
            completion(.failure(.network("Could not create the LAN authentication request.")))
            return
        }
        let authority = baseURL.port.map { "\(host):\($0)" } ?? host
        let requestURL = baseURL.appendingPathComponent("api/auth")
        var request = URLRequest(url: requestURL, timeoutInterval: 2.5)
        request.httpMethod = "POST"
        request.setValue("\(scheme)://\(authority)", forHTTPHeaderField: "Origin")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        session.dataTask(with: request) { _, response, error in
            guard error == nil, let response = response as? HTTPURLResponse else {
                completion(.failure(.network("Could not reach the LAN host.")))
                return
            }
            switch response.statusCode {
            case 200:
                if let headerFields = response.allHeaderFields as? [String: String] {
                    let cookies = HTTPCookie.cookies(withResponseHeaderFields: headerFields, for: requestURL)
                    for cookie in cookies {
                        HTTPCookieStorage.shared.setCookie(cookie)
                    }
                }
                completion(.success(()))
            case 401:
                completion(.failure(.invalidPasscode))
            case 429:
                let retryAfter = response.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init)
                completion(.failure(.rateLimited(retryAfter: retryAfter)))
            default:
                completion(.failure(.network("LAN host returned HTTP \(response.statusCode).")))
            }
        }.resume()
    }
}
