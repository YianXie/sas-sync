// iPhone app state. Mirrors the macOS AppModel (Sources/main.swift), but every action goes over the network
// to sas_server.py on the Mac instead of running the Python CLIs directly.

import SwiftUI

struct SyncResult: Codable { let ok: Bool; let added: Int; let moved: Int; let message: String }
struct AuthURL: Codable { let url: String }
struct ProfileText: Codable { let text: String }

@MainActor
final class AppModel: ObservableObject {
    @Published var pairing: Pairing? = Pairing.load()
    @Published var api: API?
    @Published var connectionError: String?
    @Published var offlineSince: Date?              // set when showing cached data

    @Published var bulletins: [Bulletin] = []
    @Published var enews: [ENewsIssue] = []
    @Published var enewsError: String?
    @Published var enewsStatus = ENewsStatus()
    @Published var tasks: [SchoolTask] = []
    @Published var status = StatusInfo()
    @Published var tasksStatus = TasksStatus()
    @Published var config = Config()

    @Published var loading = false
    @Published var regenerating: String?            // bulletin id
    @Published var regeneratingENews: String?       // eNews issue id
    @Published var syncing = false
    @Published var completing: Set<String> = []
    @Published var banner: String?
    @Published var pageVersion = 0
    @Published var showSignIn = false

    private var serverConfig: Config?               // last config read from / written to the Mac
    private var saveTask: Task<Void, Never>?
    private static let preferredKey = "preferredURL"

    init() {
        loadCached()
        if pairing != nil { Task { await refresh() } }
    }

    // MARK: Pairing

    @discardableResult
    func pair(link: String) -> Bool {
        guard let p = Pairing(link: link) else {
            banner = "That isn't a SAS Sync pairing link. On your Mac: SAS Sync → Settings → iPhone."
            return false
        }
        p.save(); pairing = p; api = nil; connectionError = nil
        banner = "Paired with your Mac."
        Task { await refresh() }
        return true
    }

    func unpair() {
        Pairing.clear(); OfflineCache.clear(); pairing = nil; api = nil
        bulletins = []; enews = []; tasks = []; status = StatusInfo(); tasksStatus = TasksStatus()
    }

    /// Returns a connected client, (re)discovering which Mac address works.
    func client(forceReconnect: Bool = false) async throws -> API {
        guard let pairing else { throw APIError.unauthorized }
        if let api, !forceReconnect, api.pairing == pairing { return api }
        let a = try await API.connect(pairing, preferred: UserDefaults.standard.string(forKey: Self.preferredKey))
        UserDefaults.standard.set(a.base, forKey: Self.preferredKey)
        api = a
        return a
    }

    /// One call with a single reconnect retry (the phone may have moved between Wi-Fi and Tailscale).
    func call<T>(_ body: (API) async throws -> T) async throws -> T {
        do { return try await body(try await client()) }
        catch APIError.unreachable { return try await body(try await client(forceReconnect: true)) }
    }

    // MARK: Loading

    private func cached<T: Decodable>(_ t: T.Type, _ path: String) -> T? {
        OfflineCache.get(path).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    private func loadCached() {
        if let v = cached([Bulletin].self, "api/bulletins") { bulletins = v }
        if let v = cached(ENewsList.self, "api/enews") { enews = v.issues }
        if let v = cached([SchoolTask].self, "api/tasks") { tasks = v }
        if let v = cached(StatusInfo.self, "api/status") { status = v }
        if let v = cached(TasksStatus.self, "api/tasks/status") { tasksStatus = v }
        if let v = cached(Config.self, "api/config") { config = v; serverConfig = v }
    }

    /// GET + decode + cache. Throws on failure (callers fall back to the cached copy already on screen).
    private func fetch<T: Decodable>(_ t: T.Type, _ path: String, _ api: API) async throws -> T {
        let d = try await api.data("GET", path)
        let v = try JSONDecoder().decode(T.self, from: d)
        OfflineCache.put(path, d)
        return v
    }

    private func attempt<T: Decodable>(_ t: T.Type, _ path: String, _ api: API) async -> Result<T, Error> {
        do { return .success(try await fetch(t, path, api)) } catch { return .failure(error) }
    }

    func refresh() async {
        guard pairing != nil else { return }
        loading = true
        defer { loading = false; pageVersion += 1 }
        let api: API
        do { api = try await client(forceReconnect: true) }
        catch {
            connectionError = error.localizedDescription
            offlineSince = OfflineCache.savedAt("api/tasks") ?? OfflineCache.savedAt("api/bulletins")
            return
        }
        connectionError = nil; offlineSince = nil
        async let s = try? fetch(StatusInfo.self, "api/status", api)
        async let ts = try? fetch(TasksStatus.self, "api/tasks/status", api)
        async let es = try? fetch(ENewsStatus.self, "api/enews/status", api)
        async let cf = try? fetch(Config.self, "api/config", api)
        async let en = attempt(ENewsList.self, "api/enews", api)
        if let st = await s { status = st }
        if let t = await ts { tasksStatus = t }
        if let e = await es { enewsStatus = e }
        if let c = await cf { serverConfig = c; config = c }
        switch await en {
        case .success(let el): enews = el.issues; enewsError = el.error
        case .failure(let e): enewsError = e.localizedDescription
        }
        if status.signed_in {
            async let l = attempt([Bulletin].self, "api/bulletins", api)
            async let t = attempt([SchoolTask].self, "api/tasks", api)
            switch await l {
            case .success(let v): bulletins = v
            case .failure(let e): banner = "Couldn't load bulletins: \(e.localizedDescription)"
            }
            switch await t {
            case .success(let v): tasks = v
            case .failure(let e): banner = "Couldn't load assignments: \(e.localizedDescription)"
            }
        } else if !status.offline {
            showSignIn = true
        }
    }

    /// HTML for a summary page (`files/...` path from the server), falling back to the offline copy.
    func page(_ path: String) async -> (html: String, base: URL?)? {
        do {
            let d = try await call { try await $0.data("GET", path) }
            OfflineCache.put(path, d)
            return (String(decoding: d, as: UTF8.self), api?.url(path))
        } catch {
            guard let d = OfflineCache.get(path) else { return nil }
            return (String(decoding: d, as: UTF8.self), api?.url(path))
        }
    }

    // MARK: Config (debounced PUT, like the Mac app's debounced file write)

    func scheduleSave() {
        guard config != serverConfig else { return }
        saveTask?.cancel()
        let snapshot = config
        saveTask = Task {
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled,
                  let data = try? JSONEncoder().encode(snapshot),
                  let obj = try? JSONSerialization.jsonObject(with: data) else { return }
            do {
                let c = try await call { try await $0.send(Config.self, "PUT", "api/config", json: obj) }
                serverConfig = c
                OfflineCache.put("api/config", data)
            } catch {
                banner = "Couldn't save settings: \(error.localizedDescription)"
            }
        }
    }

    func loadProfile() async throws -> String {
        try await call { try await $0.get(ProfileText.self, "api/profile") }.text
    }

    func saveProfile(_ text: String) async throws {
        _ = try await call { try await $0.send(OKResult.self, "PUT", "api/profile", json: ["text": text]) }
    }

    // MARK: Bulletins / eNews regeneration (same polling as the Mac app)

    func regenerate(_ b: Bulletin) async {
        guard regenerating == nil else { return }
        regenerating = b.id; banner = nil
        defer { regenerating = nil }
        let started = Date().timeIntervalSince1970
        do {
            let r = try await call { try await $0.send(OKResult.self, "POST", "api/bulletins/\(b.id)/regen", timeout: 120) }
            guard r.ok else { banner = "Couldn't start regeneration: \(r.output ?? "")"; return }
        } catch { banner = "Couldn't start regeneration: \(error.localizedDescription)"; return }
        for _ in 0..<96 {   // poll up to ~8 min
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if let st = try? await call({ try await $0.get(StatusInfo.self, "api/status") }) {
                status = st
                if !st.regen_pending, let t = st.last_publish?.time, t > started {
                    await refresh(); banner = "Regenerated \(b.title)."; return
                }
            }
        }
        banner = "Regeneration is taking longer than expected — it will appear when Hermes finishes."
    }

    func regenerate(_ issue: ENewsIssue) async {
        guard regeneratingENews == nil else { return }
        regeneratingENews = issue.id; banner = nil
        defer { regeneratingENews = nil }
        let started = Date().timeIntervalSince1970
        do {
            let r = try await call { try await $0.send(OKResult.self, "POST", "api/enews/\(issue.id)/regen", timeout: 120) }
            guard r.ok else { banner = "Couldn't start eNews summary: \(r.output ?? "")"; return }
        } catch { banner = "Couldn't start eNews summary: \(error.localizedDescription)"; return }
        for _ in 0..<96 {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if let st = try? await call({ try await $0.get(ENewsStatus.self, "api/enews/status") }) {
                enewsStatus = st
                if !st.regen_pending, let t = st.last_publish?.time, t > started {
                    await refresh(); banner = "Summarized \(issue.title)."; return
                }
            }
        }
        banner = "The eNews summary is taking longer than expected — it will appear when Hermes finishes."
    }

    // MARK: Assignments

    func syncNow() async {
        guard !syncing else { return }
        syncing = true
        do {
            let r = try await call { try await $0.send(SyncResult.self, "POST", "api/tasks/sync", timeout: 320) }
            banner = r.message
        } catch { banner = "Sync failed: \(error.localizedDescription)" }
        syncing = false
        await refresh()
    }

    func complete(_ t: SchoolTask) async {
        completing.insert(t.id)
        defer { completing.remove(t.id) }
        do {
            let r = try await call { try await $0.send(OKResult.self, "POST", "api/tasks/\(t.id)/complete") }
            if r.ok {
                withAnimation { tasks.removeAll { $0.id == t.id } }
                if let d = try? JSONEncoder().encode(tasks) { OfflineCache.put("api/tasks", d) }
                banner = "Completed “\(t.title)”."
            } else { banner = "Couldn't complete task: \(r.output ?? "")" }
        } catch { banner = "Couldn't complete task: \(error.localizedDescription)" }
    }

    // MARK: Schedules

    func setSchedule(_ on: Bool, _ which: String) async {
        do {
            let r = try await call { try await $0.send(OKResult.self, "POST", "api/schedule", json: ["which": which, "on": on]) }
            if !r.ok { banner = "Couldn't change schedule: \(r.output ?? "")" }
        } catch { banner = "Couldn't change schedule: \(error.localizedDescription)" }
        if let st = try? await call({ try await $0.get(StatusInfo.self, "api/status") }) { status = st }
    }

    /// Pause (until = nil → until resumed by hand) or resume every automatic job on the Mac.
    func setPause(_ on: Bool, until: Date? = nil) async {
        do {
            let body: [String: Any] = ["on": on, "until": until.map { $0.timeIntervalSince1970 as Any } ?? NSNull()]
            let r = try await call { try await $0.send(OKResult.self, "POST", "api/pause", json: body) }
            banner = r.ok ? (on ? "Automatic checks paused." : "Automatic checks are back on.")
                : "Couldn't \(on ? "pause" : "resume"): \(r.output ?? "")"
        } catch { banner = "Couldn't \(on ? "pause" : "resume"): \(error.localizedDescription)" }
        if let st = try? await call({ try await $0.get(StatusInfo.self, "api/status") }) { status = st }
    }

    // MARK: Google sign-in (token lives on the Mac; the phone just drives the same paste-the-URL flow)

    func startSignIn() async -> URL? {
        do {
            let r = try await call { try await $0.send(AuthURL.self, "POST", "api/auth/url") }
            return URL(string: r.url)
        } catch { banner = error.localizedDescription; return nil }
    }

    func finishSignIn(_ pasted: String) async -> String? {
        do {
            let r = try await call { try await $0.send(OKResult.self, "POST", "api/auth/code",
                                                        json: ["url": pasted.trimmingCharacters(in: .whitespacesAndNewlines)]) }
            if r.ok { showSignIn = false; banner = "Signed in."; await refresh(); return nil }
            return r.output ?? "Sign-in failed"
        } catch { return error.localizedDescription }
    }
}
