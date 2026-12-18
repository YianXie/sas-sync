// Talks to the SAS Sync server on Ian's Mac (backend/sas_server.py).
// The pairing (server URLs + token) comes from the QR code in the Mac app: Settings → iPhone.

import Foundation
import Security

struct Pairing: Codable, Equatable {
    var urls: [String]
    var token: String

    /// Parses `sassync://pair?token=…&url=…&url=…` (what the Mac's QR code / pairing link contains).
    init?(link: String) {
        guard let c = URLComponents(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
              c.scheme == "sassync", c.host == "pair" else { return nil }
        let items = c.queryItems ?? []
        let urls = items.filter { $0.name == "url" }.compactMap { $0.value }
            .map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
        guard let token = items.first(where: { $0.name == "token" })?.value, !token.isEmpty, !urls.isEmpty else { return nil }
        self.urls = urls; self.token = token
    }

    // MARK: Keychain storage (the token is a password for the Mac's API)
    private static let account = "pairing"
    private static let service = "com.ianxie.sassync.ios"

    static func load() -> Pairing? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return try? JSONDecoder().decode(Pairing.self, from: d)
    }

    func save() {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.service,
                                   kSecAttrAccount as String: Self.account]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = try? JSONEncoder().encode(self)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    static func clear() {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                       kSecAttrAccount as String: account] as CFDictionary)
    }
}

enum APIError: LocalizedError {
    case unreachable(String)
    case unauthorized
    case server(String)

    var errorDescription: String? {
        switch self {
        case .unreachable(let m): return m
        case .unauthorized: return "This iPhone isn't paired anymore — scan the QR code in SAS Sync on your Mac (Settings → iPhone)."
        case .server(let m): return m
        }
    }
}

struct ServerError: Decodable { let error: String }

/// Stateless client; `base` is whichever of the pairing URLs answered last.
struct API {
    let pairing: Pairing
    var base: String

    static let unreachableMessage = "Can't reach your Mac. It needs to be awake with SAS Sync's iPhone access on, and your phone on the same Wi-Fi (or Tailscale on both)."

    /// Tries every URL from the pairing (in parallel) and returns the first that answers, preferring `preferred`.
    static func connect(_ p: Pairing, preferred: String?) async throws -> API {
        let order = ([preferred].compactMap { $0 }.filter { p.urls.contains($0) }) + p.urls.filter { $0 != preferred }
        let winner: String? = await withTaskGroup(of: (Int, Bool).self) { g in
            for (i, u) in order.enumerated() {
                g.addTask {
                    let api = API(pairing: p, base: u)
                    do { _ = try await api.data("GET", "api/ping", timeout: 4); return (i, true) }
                    catch APIError.unauthorized { return (i, true) }   // reachable; surface 401 on the real call
                    catch { return (i, false) }
                }
            }
            var ok: [Int] = []
            for await (i, good) in g where good {
                ok.append(i)
                if i == 0 { g.cancelAll(); break }   // the preferred URL won; don't wait for the others
            }
            return ok.min().map { order[$0] }
        }
        guard let winner else { throw APIError.unreachable(unreachableMessage) }
        return API(pairing: p, base: winner)
    }

    func url(_ path: String) -> URL? { URL(string: base + "/" + path) }

    func data(_ method: String, _ path: String, json: Any? = nil, timeout: TimeInterval = 60) async throws -> Data {
        guard let u = url(path) else { throw APIError.server("Bad URL") }
        var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue("Bearer \(pairing.token)", forHTTPHeaderField: "Authorization")
        if let json {
            req.httpBody = try JSONSerialization.data(withJSONObject: json)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (d, resp): (Data, URLResponse)
        do { (d, resp) = try await URLSession.shared.data(for: req) }
        catch { throw APIError.unreachable(Self.unreachableMessage) }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 { throw APIError.unauthorized }
        guard (200..<300).contains(code) else {
            throw APIError.server((try? JSONDecoder().decode(ServerError.self, from: d))?.error ?? "Server error \(code)")
        }
        return d
    }

    func get<T: Decodable>(_ t: T.Type, _ path: String) async throws -> T {
        try JSONDecoder().decode(T.self, from: try await data("GET", path))
    }

    func send<T: Decodable>(_ t: T.Type, _ method: String, _ path: String, json: Any? = nil,
                            timeout: TimeInterval = 60) async throws -> T {
        try JSONDecoder().decode(T.self, from: try await data(method, path, json: json, timeout: timeout))
    }
}

/// Last good copy of every response, so the app still shows assignments and summaries when the Mac is asleep.
enum OfflineCache {
    static let dir: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("api")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    static func file(_ path: String) -> URL {
        dir.appendingPathComponent(path.replacingOccurrences(of: "/", with: "_"))
    }

    static func put(_ path: String, _ d: Data) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? d.write(to: file(path), options: .atomic)
    }
    static func get(_ path: String) -> Data? { try? Data(contentsOf: file(path)) }
    static func savedAt(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: file(path).path))?[.modificationDate] as? Date
    }
    static func clear() { try? FileManager.default.removeItem(at: dir) }
}
