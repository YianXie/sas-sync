// SAS Sync for iPhone — a remote control and reader for the SAS Sync backend running on Ian's Mac.

import SwiftUI

@main
struct SASSyncMobileApp: App {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .onOpenURL { url in model.pair(link: url.absoluteString) }   // sassync://pair?… from the Mac's QR code
                .onChange(of: phase) { _, p in
                    if p == .active, model.pairing != nil, !model.loading { Task { await model.refresh() } }
                }
        }
    }
}

struct RootView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Group {
            if model.pairing == nil {
                PairingView()
            } else {
                TabView {
                    AssignmentsView().tabItem { Label("Assignments", systemImage: "checklist") }
                        .badge(overdueCount)
                    BulletinsView().tabItem { Label("Bulletin", systemImage: "newspaper") }
                    ENewsListView().tabItem { Label("eNews", systemImage: "envelope.open") }
                    SettingsView().tabItem { Label("Settings", systemImage: "gearshape") }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if let b = model.banner {
                HStack(alignment: .top) {
                    Text(b).font(.callout)
                    Spacer()
                    Button { model.banner = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
                }
                .padding(12)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
                .padding(.horizontal, 12).padding(.bottom, 56)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .task(id: b) { try? await Task.sleep(nanoseconds: 6_000_000_000); if model.banner == b { model.banner = nil } }
            }
        }
        .animation(.default, value: model.banner)
        .sheet(isPresented: $model.showSignIn) { SignInSheet().environmentObject(model) }
    }

    var overdueCount: Int {
        let today = Fmt.ymd.string(from: Date())
        return model.tasks.filter { !$0.due.isEmpty && $0.due < today }.count
    }
}

/// Shown at the top of each tab when the Mac can't be reached.
struct ConnectionNotice: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        if let err = model.connectionError {
            VStack(alignment: .leading, spacing: 4) {
                Label("Mac not reachable", systemImage: "wifi.exclamationmark").font(.subheadline.bold())
                Text(model.offlineSince.map { "Showing what was saved \(Fmt.relative($0.timeIntervalSince1970))." }
                     ?? err).font(.caption).foregroundStyle(.secondary)
            }
            .listRowBackground(Color.orange.opacity(0.15))
        }
    }
}

// MARK: - Pairing

struct PairingView: View {
    @EnvironmentObject var model: AppModel
    @State private var link = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Image(systemName: "laptopcomputer.and.iphone").font(.system(size: 44)).foregroundStyle(.tint)
                        Text("Connect to your Mac").font(.title2.bold())
                        Text("SAS Sync's summaries, Gmail sign-in and Toddle sync run on your Mac. This app connects to it over Wi-Fi (or Tailscale when you're away).")
                            .foregroundStyle(.secondary)
                    }.padding(.vertical, 6)
                }
                Section("Pair") {
                    Text("1. On your Mac, open SAS Sync → Settings → iPhone and turn on iPhone access.")
                    Text("2. Scan the QR code with the iPhone Camera app and tap “Open in SAS Sync”.")
                }
                Section {
                    TextField("sassync://pair?token=…", text: $link, axis: .vertical)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .font(.footnote.monospaced())
                    HStack {
                        Button("Paste") { link = UIPasteboard.general.string ?? "" }
                        Spacer()
                        Button("Connect") { model.pair(link: link) }.bold().disabled(link.isEmpty)
                    }
                } header: { Text("Or paste the pairing link") } footer: {
                    Text("On the Mac, use “Copy Pairing Link” and send it to yourself (e.g. AirDrop or Notes).")
                }
            }
            .navigationTitle("SAS Sync")
        }
    }
}

// MARK: - Assignments

struct AssignmentsView: View {
    @EnvironmentObject var model: AppModel

    struct Group: Identifiable { let id: String; let title: String; let color: Color; let items: [SchoolTask] }

    var groups: [Group] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        var buckets: [String: [SchoolTask]] = [:]
        for t in model.tasks {
            let n = t.dueDate.flatMap { cal.dateComponents([.day], from: today, to: cal.startOfDay(for: $0)).day }
            let k: String
            switch n {
            case nil: k = "none"
            case let n? where n < 0: k = "overdue"
            case 0: k = "today"
            case 1: k = "tomorrow"
            case let n? where n <= 7: k = "week"
            default: k = "later"
            }
            buckets[k, default: []].append(t)
        }
        let order: [(String, String, Color)] = [("overdue", "Overdue", .red), ("today", "Today", .orange),
                                                ("tomorrow", "Tomorrow", .yellow), ("week", "Next 7 days", .blue),
                                                ("later", "Later", .secondary), ("none", "No due date", .secondary)]
        return order.compactMap { k, title, c in buckets[k].map { Group(id: k, title: title, color: c, items: $0) } }
    }

    var syncLine: String {
        guard let s = model.tasksStatus.last_sync else { return "Not synced yet" }
        if s.ok == false { return "Last sync failed \(Fmt.relative(s.time)) — \(s.error ?? "")" }
        let a = s.added?.count ?? 0, u = s.updated?.count ?? 0
        return "Synced \(Fmt.relative(s.time))" + (a + u > 0 ? " · \(a) added, \(u) updated" : "")
    }

    var body: some View {
        NavigationStack {
            List {
                ConnectionNotice()
                Section { Text(syncLine).font(.caption).foregroundStyle(.secondary) }
                if model.tasks.isEmpty && !model.loading {
                    ContentUnavailableView {
                        Label(model.status.signed_in ? "All caught up" : "Not signed in",
                              systemImage: model.status.signed_in ? "checkmark.seal" : "person.crop.circle.badge.exclamationmark")
                    } description: {
                        Text(model.status.signed_in ? "No open tasks in your Google Tasks “School” list."
                                                    : "Sign in from Settings to sync Toddle assignments.")
                    }
                }
                ForEach(groups) { g in
                    Section {
                        ForEach(g.items) { t in TaskRow(task: t) }
                    } header: {
                        HStack(spacing: 6) {
                            Circle().fill(g.color).frame(width: 7, height: 7)
                            Text(g.title)
                            Text("\(g.items.count)").foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .refreshable { await model.refresh() }
            .navigationTitle("Assignments")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if model.syncing { ProgressView() } else {
                        Button { Task { await model.syncNow() } } label: {
                            Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .disabled(!model.status.signed_in || model.connectionError != nil)
                    }
                }
                ToolbarItem(placement: .topBarLeading) {
                    Link(destination: URL(string: "https://tasks.google.com/")!) { Image(systemName: "arrow.up.forward.app") }
                }
            }
        }
    }
}

struct TaskRow: View {
    @EnvironmentObject var model: AppModel
    let task: SchoolTask

    var subtitle: String {
        var parts: [String] = []
        if !task.course.isEmpty { parts.append(task.course) }
        if !task.when.isEmpty { parts.append(task.when) }
        else if let d = task.dueDate {
            let f = DateFormatter(); f.dateFormat = "EEE MMM d"; parts.append(f.string(from: d))
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            if model.completing.contains(task.id) {
                ProgressView().frame(width: 22)
            } else {
                Button { Task { await model.complete(task) } } label: {
                    Image(systemName: "circle").font(.system(size: 20)).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Mark as done")
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(task.title).lineLimit(3)
                if !subtitle.isEmpty {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            if let url = URL(string: task.link), !task.link.isEmpty {
                Link(destination: url) { Image(systemName: "link") }.buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 2)
        .swipeActions(edge: .trailing) {
            Button { Task { await model.complete(task) } } label: { Label("Done", systemImage: "checkmark") }.tint(.green)
        }
        .contextMenu {
            Button("Mark as Done") { Task { await model.complete(task) } }
            if !task.notes.isEmpty { Button("Copy Notes") { UIPasteboard.general.string = task.notes } }
        }
    }
}

// MARK: - Bulletin

struct BulletinsView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        NavigationStack {
            List {
                ConnectionNotice()
                if model.bulletins.isEmpty && !model.loading {
                    ContentUnavailableView("No bulletins", systemImage: "newspaper",
                                           description: Text(model.status.signed_in ? "No HS Daily Bulletins in the last 60 days."
                                                             : "Sign in from Settings to read bulletins."))
                }
                ForEach(model.bulletins) { b in
                    NavigationLink(value: b) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(b.title).font(.headline)
                                Text(b.has_page ? "Summary ready" : (b.summarized ? "Summarized (no page)" : "Not summarized"))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if model.regenerating == b.id { ProgressView() }
                            else if b.has_page { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                        }
                    }
                }
            }
            .refreshable { await model.refresh() }
            .navigationTitle("HS Daily Bulletin")
            .navigationDestination(for: Bulletin.self) { BulletinDetail(bulletin: $0) }
        }
    }
}

struct BulletinDetail: View {
    @EnvironmentObject var model: AppModel
    let bulletin: Bulletin

    var body: some View {
        // Re-read from the model so a regenerated page shows up.
        let b = model.bulletins.first { $0.id == bulletin.id } ?? bulletin
        VStack(spacing: 0) {
            if model.regenerating == b.id {
                Label("Regenerating… usually 1–2 minutes", systemImage: "sparkles")
                    .font(.caption).foregroundStyle(.secondary).padding(8)
            }
            if b.has_page {
                RemotePage(path: b.page)
            } else {
                ContentUnavailableView {
                    Label("No summary yet", systemImage: "doc.text.magnifyingglass")
                } description: { Text("This bulletin hasn't been summarized.") } actions: {
                    Button("Generate Summary") { Task { await model.regenerate(b) } }
                        .disabled(model.regenerating != nil || !model.status.signed_in)
                }
            }
        }
        .navigationTitle(b.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { Task { await model.regenerate(b) } } label: {
                    Label(b.has_page ? "Regenerate" : "Generate Summary", systemImage: "sparkles")
                }
                .disabled(model.regenerating != nil || !model.status.signed_in || model.connectionError != nil)
            }
        }
    }
}

// MARK: - eNews

struct ENewsListView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        NavigationStack {
            List {
                ConnectionNotice()
                if model.enews.isEmpty && !model.loading {
                    ContentUnavailableView("No eNews yet", systemImage: "envelope.open",
                                           description: Text(model.enewsError ?? "Issues appear after the Mac first checks sas.edu.sg/enews."))
                }
                ForEach(model.enews) { e in
                    NavigationLink(value: e) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 5) {
                                    Text(e.shortTitle).font(.headline)
                                    if e.live {
                                        Text("LATEST").font(.system(size: 9, weight: .bold))
                                            .padding(.horizontal, 4).padding(.vertical, 1)
                                            .background(Capsule().fill(.blue.opacity(0.2))).foregroundStyle(.blue)
                                    }
                                }
                                Text(e.has_page ? "Summary ready" : "Not summarized").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if model.regeneratingENews == e.id { ProgressView() }
                            else if e.has_page { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                        }
                    }
                }
            }
            .refreshable { await model.refresh() }
            .navigationTitle("SAS eNews")
            .navigationDestination(for: ENewsIssue.self) { ENewsDetail(issue: $0) }
        }
    }
}

struct ENewsDetail: View {
    @EnvironmentObject var model: AppModel
    let issue: ENewsIssue
    @State private var showOriginal = false
    static let site = URL(string: "https://www.sas.edu.sg/enews")!

    var body: some View {
        let e = model.enews.first { $0.id == issue.id } ?? issue
        VStack(spacing: 0) {
            Picker("", selection: $showOriginal) {
                Text("Summary").tag(false)
                Text("Full eNews").tag(true)
            }
            .pickerStyle(.segmented).padding(.horizontal).padding(.vertical, 8)
            if model.regeneratingENews == e.id {
                Label("Summarizing… usually 1–2 minutes", systemImage: "sparkles").font(.caption).foregroundStyle(.secondary)
            }
            if showOriginal {
                RemotePage(path: e.raw, siteBase: Self.site)
            } else if e.has_page {
                RemotePage(path: e.page)
            } else {
                ContentUnavailableView {
                    Label("No summary yet", systemImage: "envelope.open")
                } description: { Text("Generate a summary, or switch to Full eNews.") } actions: {
                    Button("Generate Summary") { Task { await model.regenerate(e) } }.disabled(model.regeneratingENews != nil)
                }
            }
        }
        .navigationTitle(e.shortTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { Task { await model.regenerate(e) } } label: {
                        Label(e.has_page ? "Regenerate Summary" : "Generate Summary", systemImage: "sparkles")
                    }.disabled(model.regeneratingENews != nil || model.connectionError != nil)
                    Link(destination: Self.site) { Label("Open sas.edu.sg/enews", systemImage: "safari") }
                } label: { Image(systemName: "ellipsis.circle") }
            }
        }
    }
}

// MARK: - Settings

struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    @State private var confirmUnpair = false
    @State private var resumeDate = Calendar.current.startOfDay(for: Date().addingTimeInterval(7 * 86400))

    func scheduleBinding(_ which: String) -> Binding<Bool> {
        Binding(get: { model.status.jobOn(which) }, set: { on in Task { await model.setSchedule(on, which) } })
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Mac") {
                        HStack(spacing: 6) {
                            Circle().fill(model.connectionError == nil && model.api != nil ? .green : .orange).frame(width: 8, height: 8)
                            Text(model.connectionError == nil ? (model.api.map { URL(string: $0.base)?.host ?? $0.base } ?? "Connecting…")
                                                              : "Not reachable")
                        }
                    }
                    LabeledContent("Google account") {
                        Text(model.status.signed_in ? (model.status.email ?? "Signed in") : "Not signed in")
                    }
                    Button(model.status.signed_in ? "Sign In Again…" : "Sign In…") { model.showSignIn = true }
                        .disabled(model.connectionError != nil)
                    Button("Reconnect") { Task { await model.refresh() } }
                    Button("Unpair This iPhone", role: .destructive) { confirmUnpair = true }
                } header: { Text("Connection") } footer: {
                    Text("Your Mac does the work: it must be awake, with iPhone access on in SAS Sync → Settings → iPhone. Away from home Wi-Fi, run Tailscale on both devices.")
                }

                Section {
                    if model.status.paused {
                        Label("Paused \(model.status.pause?.untilText ?? "")", systemImage: "pause.circle.fill")
                            .foregroundStyle(.orange)
                        Button("Resume Now") { Task { await model.setPause(false) } }
                    } else {
                        Button("Pause Until I Resume") { Task { await model.setPause(true) } }
                        DatePicker("Resume on", selection: $resumeDate, in: Date()...)
                        Button("Pause Until That Date") { Task { await model.setPause(true, until: resumeDate) } }
                            .disabled(resumeDate <= Date())
                    }
                } header: { Text("Pause (holidays)") } footer: {
                    Text("Stops bulletin and eNews summaries and Toddle syncs on the Mac. With a date, they turn back on by themselves.")
                }
                .disabled(model.connectionError != nil)

                Section {
                    Toggle("⭐ “For you” section", isOn: $model.config.for_you)
                    Stepper("Up to \(model.config.for_you_max) items", value: $model.config.for_you_max, in: 1...12)
                        .disabled(!model.config.for_you)
                    Toggle("Star urgent deadlines only if they match my interests", isOn: $model.config.star_deadlines_only_if_relevant)
                        .disabled(!model.config.for_you)
                    Toggle("Star college visits only from my college list", isOn: $model.config.college_list_only)
                        .disabled(!model.config.for_you)
                    Toggle("🆕 “Also new today” section", isOn: $model.config.also_new)
                    Toggle("Folded “Everything else” section", isOn: $model.config.everything_else)
                    Stepper("Urgent deadlines: \(model.config.deadline_window_days) day\(model.config.deadline_window_days == 1 ? "" : "s")",
                            value: $model.config.deadline_window_days, in: 0...14)
                    TextField("Extra instructions", text: $model.config.extra_instructions,
                              prompt: Text("e.g. Always mention robotics and FRC items"), axis: .vertical).lineLimit(2...5)
                    NavigationLink("My Interests Profile") { ProfileEditor() }
                } header: { Text("Bulletin summary") }

                Section {
                    Toggle("Automatic summaries (weekdays 3–7 PM)", isOn: scheduleBinding("bulletin"))
                        .disabled(!model.status.job("bulletin").found || model.status.paused)
                    Toggle("Mac notification", isOn: $model.config.notifications)
                    Toggle("Also post to Hermes Bot Chat", isOn: $model.config.post_to_chat)
                    if let next = model.status.job("bulletin").next_run, model.status.job("bulletin").enabled {
                        LabeledContent("Next check", value: Fmt.iso(next))
                    }
                } header: { Text("Bulletin delivery") }

                Section {
                    Toggle("Include Elementary, Middle School and Alumni", isOn: $model.config.enews_include_other_divisions)
                    TextField("Extra instructions", text: $model.config.enews_extra_instructions,
                              prompt: Text("e.g. Always list Booster spirit days"), axis: .vertical).lineLimit(2...5)
                    Toggle("Automatic summary (Thu & Fri 3–8 PM)", isOn: scheduleBinding("enews"))
                        .disabled(!model.status.job("enews").found || model.status.paused)
                    Toggle("Mac notification", isOn: $model.config.enews_notifications)
                    Toggle("Also post to Hermes Bot Chat", isOn: $model.config.enews_post_to_chat)
                } header: { Text("eNews") }

                Section {
                    Toggle("Automatic sync every 2 hours", isOn: scheduleBinding("tasks"))
                        .disabled(!model.status.job("tasks").found || model.status.paused)
                    Toggle("Turn Toddle announcements into tasks (AI)", isOn: scheduleBinding("announcements"))
                        .disabled(!model.status.job("announcements").found || model.status.paused)
                    Toggle("Mac notification for new assignments", isOn: $model.config.tasks_notifications)
                    Stepper("Look ahead \(model.config.tasks_lookahead_days) days", value: $model.config.tasks_lookahead_days,
                            in: 7...90, step: 7)
                } header: { Text("Toddle → Google Tasks") }
            }
            .disabled(model.pairing == nil)
            .navigationTitle("Settings")
            .refreshable { await model.refresh() }
            .onChange(of: model.config) { _, _ in model.scheduleSave() }
            .confirmationDialog("Unpair this iPhone?", isPresented: $confirmUnpair, titleVisibility: .visible) {
                Button("Unpair", role: .destructive) { model.unpair() }
            } message: { Text("You'll need to scan the QR code on your Mac again.") }
        }
    }
}

struct ProfileEditor: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var loaded = false
    @State private var error: String?
    @State private var saving = false

    var body: some View {
        Group {
            if loaded {
                TextEditor(text: $text).font(.footnote.monospaced()).padding(.horizontal, 8)
            } else if let error {
                ContentUnavailableView("Couldn't load profile", systemImage: "wifi.slash", description: Text(error))
            } else { ProgressView() }
        }
        .navigationTitle("Interests Profile")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if saving { ProgressView() } else {
                    Button("Save") {
                        saving = true
                        Task {
                            do { try await model.saveProfile(text); model.banner = "Profile saved."; dismiss() }
                            catch { model.banner = "Couldn't save profile: \(error.localizedDescription)" }
                            saving = false
                        }
                    }.disabled(!loaded)
                }
            }
        }
        .task {
            do { text = try await model.loadProfile(); loaded = true } catch { self.error = error.localizedDescription }
        }
    }
}

struct SignInSheet: View {
    @EnvironmentObject var model: AppModel
    @State private var pasted = ""
    @State private var opened = false
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("SAS Sync reads Gmail and your Toddle calendar (read-only) and adds assignments to Google Tasks. The sign-in is saved on your Mac.")
                        .foregroundStyle(.secondary)
                }
                Section("1. Allow access") {
                    Button(opened ? "Open Google Sign-in Again" : "Open Google Sign-in") {
                        Task {
                            if let u = await model.startSignIn() { opened = true; await UIApplication.shared.open(u) }
                        }
                    }
                }
                Section {
                    TextField("http://localhost:1/?state=…&code=…", text: $pasted, axis: .vertical)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().font(.footnote.monospaced())
                    Button("Paste") { pasted = UIPasteboard.general.string ?? "" }
                } header: { Text("2. Paste the address") } footer: {
                    Text("After you allow access, Safari shows “can't connect to the server”. That's expected — tap the address bar, copy the whole address, come back and paste it here.")
                }
                if let error { Text(error).foregroundStyle(.red).font(.caption) }
            }
            .navigationTitle("Sign in with Google")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { model.showSignIn = false } }
                ToolbarItem(placement: .confirmationAction) {
                    if busy { ProgressView() } else {
                        Button("Finish") {
                            busy = true
                            Task { error = await model.finishSignIn(pasted); busy = false }
                        }.disabled(!pasted.contains("code=") || !opened)
                    }
                }
            }
        }
    }
}
