import AppKit
import SwiftUI
import Foundation
import Darwin
import Network

let supportURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/poteto", isDirectory: true)
let nativeHome = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
let nativeAuthURL = nativeHome.appendingPathComponent("auth.json")
let launchLabel = "io.poteto.menubar"

struct AccountView: Codable, Sendable, Equatable {
    let id: String
    let email: String
    let workspace: String
    let current: Bool
    let plan: String?
    let usage: Usage?
    let error: String?
    var activationNote: String? = nil
    var subscriptionExpiresAt: Date? = nil
    private static let planNames = ["free": "Free", "go": "Go", "plus": "Plus",
        "prolite": "Pro 100", "pro": "Pro 200", "promax": "Pro 500", "team": "Team",
        "business": "Business", "enterprise": "Enterprise", "edu": "Edu"]
    var subscriptionTitle: String {
        guard let value = safeLabel(usage?.plan ?? plan, max: 60) else { return "待确认" }
        return Self.planNames[value.lowercased()] ?? value
    }
    func isStale(at now: Date = Date()) -> Bool {
        guard let usage else { return false }
        return error != nil || now.timeIntervalSince(usage.checkedAt) >= 600
    }
}
struct Snapshot: Codable, Sendable, Equatable {
    let accounts: [AccountView]
    let refreshing: Bool
    let error: String?
    let loginRunning: Bool
}

actor Monitor {
    private struct Profile: Sendable {
        let identity: Identity
        let auth: AuthBundle
        let captured: Bool
        var id: String { identity.id }
        init?(_ saved: SavedAccount) {
            guard let identity = try? saved.auth.identity else { return nil }
            self.identity = identity
            auth = saved.auth
            captured = saved.capturedRefresh == (try? saved.auth.token("refresh_token"))
        }
    }
    typealias Progress = @Sendable (Snapshot) async -> Void
    typealias Details = (AuthBundle, Usage) async -> Usage
    enum Recovery { case transient, reconnected }
    private struct ReadFailure {
        let message: String
        let retry: Recovery?
        init(_ error: Error, allowRetry: Bool) {
            message = publicError(error)
            guard allowRetry else { retry = nil; return }
            switch error {
            case let url as URLError:
                switch url.code {
                case .timedOut, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed:
                    retry = .transient
                case .notConnectedToInternet: retry = .reconnected
                default: retry = nil
                }
            case PotetoError.network: retry = .reconnected
            default: retry = nil
            }
        }
    }
    private let authURL: URL
    private let statusURL: URL
    private let activationURL: URL
    private let runActivation: @Sendable (AuthBundle, ActivationCancellation) async -> Bool
    private var activationTask: Task<Bool, Never>?
    private var readbackTask: Task<Usage?, Never>?
    private var activationCancellation: ActivationCancellation?
    private let loadVault: () throws -> Vault
    private let saveVault: (Vault) throws -> Void
    private let readUsage: (AuthBundle) async throws -> Usage
    private let readDetails: Details?
    private let readbackUsage: (AuthBundle) async throws -> Usage
    private let renewAuth: (AuthBundle) async throws -> AuthBundle
    private let isNativeRunning: () -> Bool
    private let syncChatReferences: () -> Bool
    private var profiles: [Profile] = []
    private var vault = Vault() {
        didSet { profiles = vault.accounts.compactMap(Profile.init) }
    }
    private var loaded = false
    private var usages: [String: Usage] = [:]
    private var errors: [String: ReadFailure] = [:]
    private var activationNotes: [String: String] = [:]
    private var currentID: String?
    private var refreshing = false
    private var switching = false
    private var closing = false
    private var dirty = false
    private var loginRunning = false
    private var lastAttempt = Date.distantPast
    private var lastError: String?

    init(authURL: URL = nativeAuthURL, statusURL: URL = supportURL.appendingPathComponent("status.json"),
         load: @escaping () throws -> Vault = { try CredentialStore.load() },
         save: @escaping (Vault) throws -> Void = CredentialStore.save,
         read: ((AuthBundle) async throws -> Usage)? = nil,
         details: Details? = nil,
         readback: ((AuthBundle) async throws -> Usage)? = nil,
         renew: @escaping (AuthBundle) async throws -> AuthBundle = OfficialHTTP.refresh,
         running: @escaping () -> Bool = nativeClientIsRunning,
         syncChatReferences: @escaping () -> Bool = { false },
         activationURL: URL? = nil,
         activate: @escaping @Sendable (AuthBundle, ActivationCancellation) async -> Bool = { auth, cancellation in
             await Task.detached(priority: .utility) { (try? NativeActivation.run(auth: auth, cancellation: cancellation)) != nil }.value
         }) {
        self.authURL = authURL; self.statusURL = statusURL
        self.activationURL = activationURL ?? statusURL.deletingLastPathComponent().appendingPathComponent("activation.json")
        self.runActivation = activate; loadVault = load; saveVault = save
        readUsage = read ?? OfficialHTTP.readUsageOnly
        readDetails = details ?? (read == nil ? OfficialHTTP.readDetails : nil)
        readbackUsage = readback ?? read ?? OfficialHTTP.readUsageOnly
        renewAuth = renew; isNativeRunning = running
        self.syncChatReferences = syncChatReferences
    }
    private func flush() throws {
        if dirty { try saveVault(vault); dirty = false }
    }

    private func capture() throws {
        if !loaded { vault = try loadVault(); loaded = true }
        try flush()
        currentID = nil
        if let data = try PrivateFiles.read(authURL) {
            if let profile = profiles.first(where: { $0.captured && $0.auth.data == data }) {
                currentID = profile.id
                return
            }
            let auth = AuthBundle(data: data)
            // API-key/native logout documents are not imported as official accounts.
            if let identity = try? auth.identity {
                currentID = identity.id
                var candidate = vault
                try candidate.put(auth, fromNative: true)
                if candidate != vault { try saveVault(candidate); vault = candidate }
            }
        }
    }
    private func view() -> Snapshot {
        let accounts = profiles.map { profile -> AccountView in
            let identity = profile.identity
            return AccountView(id: identity.id, email: identity.email, workspace: identity.workspace,
                               current: identity.id == currentID, plan: identity.plan,
                               usage: usages[identity.id], error: errors[identity.id]?.message, activationNote: activationNotes[identity.id],
                               subscriptionExpiresAt: usages[identity.id]?.subscriptionExpiresAt)
        }.sorted { ($0.current ? 0 : 1, $0.email) < ($1.current ? 0 : 1, $1.email) }
        return Snapshot(accounts: accounts, refreshing: refreshing, error: lastError, loginRunning: loginRunning)
    }
    func snapshot() -> Snapshot {
        if refreshing || switching || loginRunning || closing { return view() }
        do { try capture(); lastError = nil } catch { lastError = publicError(error) }
        return view()
    }
    private func currentFileID() throws -> String? {
        guard let data = try PrivateFiles.read(authURL) else { return nil }
        return try? AuthBundle(data: data).identity.id
    }
    private func renewed(_ initial: AuthBundle, mayRefresh: Bool) async throws -> AuthBundle {
        try flush()
        let id = try initial.identity.id
        // Never compete with the native auth owner for the current refresh token.
        guard mayRefresh, try currentFileID() != id else { throw PotetoError.loginRequired }
        let renewed = try await renewAuth(initial)
        guard try renewed.identity.id == id else { throw PotetoError.wrongIdentity }
        try vault.put(renewed); dirty = true; try flush()
        guard try currentFileID() != id else { throw PotetoError.changed }
        return renewed
    }
    private func usable(_ initial: AuthBundle, mayRefresh: Bool) async throws -> (AuthBundle, Usage) {
        var auth = initial
        let quota: Usage
        do { quota = try await readUsage(auth) }
        catch PotetoError.loginRequired {
            auth = try await renewed(initial, mayRefresh: mayRefresh)
            quota = try await readUsage(auth)
        }
        return (auth, await readDetails?(auth, quota) ?? quota)
    }
    private func timerNote(_ observation: ActivationObservation, record: ActivationLedger.Record?) -> String? {
        guard observation.canActivate, let record else { return nil }
        if observation.duration != record.duration || observation.slot != record.slot { return "正在确认新的额度周期…" }
        let retried = record.retryAt != nil
        switch record.outcome {
        case .completed: return retried ? "已补发，等待重置时间" : "已发送，等待重置时间"
        case .failed: return retried ? "补发未完成，本轮已停止发送" : "激活未完成，等待下次确认"
        case .claimed: return "等待确认重置时间"
        }
    }
    // An authoritative empty billing result replaces the date. Transport failures cannot.
    private func keepingSubscription(_ quota: Usage, id: String, readback: Bool = false) -> Usage {
        guard quota.subscriptionExpiresAt == nil, let previous = usages[id],
              let plan = quota.plan, plan == previous.plan, plan.lowercased() != "free",
              let end = previous.subscriptionExpiresAt, readback || end > (quota.activation?.serverTime ?? quota.checkedAt)
        else { return quota }
        var result = quota
        result.subscriptionExpiresAt = end
        result.subscriptionLookupFailed = quota.subscriptionLookupFailed ?? previous.subscriptionLookupFailed
        return result
    }
    private func quotaPreview(_ quota: Usage, id: String, readback: Bool = false) -> Usage {
        var result = keepingSubscription(quota, id: id, readback: readback)
        guard let previous = usages[id], errors[id] == nil,
              readback || (previous.plan == quota.plan && quota.checkedAt.timeIntervalSince(previous.checkedAt) < 600)
        else { return result }
        let now = quota.activation?.serverTime ?? quota.checkedAt
        if let current = previous.resetAllowance, let fresh = result.resetAllowance,
           current.availableCount == fresh.availableCount, current.applicableCount == fresh.applicableCount,
           fresh.credits == nil, let credits = current.credits {
            let kept = credits.filter { ($0.expiresAt ?? .distantFuture) > now }
            result.resetAllowance = ResetAllowance(availableCount: fresh.availableCount,
                applicableCount: fresh.applicableCount, credits: kept)
        }
        return result
    }
    private func publish(_ value: Usage, id: String, progress: Progress?) async {
        let usage = value.subscriptionLookupFailed == true ? keepingSubscription(value, id: id) : value
        guard !closing, usages[id] != usage || errors[id] != nil else { return }
        usages[id] = usage; errors[id] = nil
        await progress?(view())
    }
    private func failure(_ error: Error, id: String, allowRetry: Bool = true) {
        let failure = ReadFailure(error, allowRetry: allowRetry)
        if failure.retry == nil || (usages[id]?.subscriptionExpiresAt ?? .distantPast) <= Date() {
            usages[id]?.subscriptionExpiresAt = nil
        }
        errors[id] = failure
    }

    private enum ReadJob: Sendable {
        case quota(Profile)
        case details(Profile, Usage)
    }
    private enum Reply: Sendable {
        case quota(Profile, Usage)
        case details(Profile, Usage)
        case failed(Profile, Error)
    }
    private func query(_ job: ReadJob) async -> Reply {
        switch job {
        case .quota(let profile):
            do { return .quota(profile, try await readUsage(profile.auth)) }
            catch { return .failed(profile, error) }
        case .details(let profile, let quota):
            return .details(profile, await readDetails?(profile.auth, quota) ?? quota)
        }
    }
    // Only independent reads run together. Queue quota before optional billing
    // details so that a slow subscription request cannot hold up every account.
    private func readAccounts(_ ordered: [Profile], allowRenewal: Bool, progress: Progress?) async -> [String: AuthBundle] {
        var fresh: [String: AuthBundle] = [:]
        var renewals: [Profile] = []
        await withTaskGroup(of: Reply.self) { group in
            var jobs = ordered.map(ReadJob.quota)
            var next = 0, outstanding = 0
            while !closing {
                while outstanding < 2 && next < jobs.count {
                    let job = jobs[next]; next += 1; outstanding += 1
                    group.addTask { await self.query(job) }
                }
                guard let reply = await group.next(), !closing else { break }
                outstanding -= 1
                switch reply {
                case .quota(let profile, let quota):
                    fresh[profile.id] = profile.auth
                    if readDetails != nil { jobs.append(.details(profile, quota)) }
                    let initial = readDetails == nil ? quota : quotaPreview(quota, id: profile.id)
                    await publish(initial, id: profile.id, progress: progress)
                case .details(let profile, let usage):
                    await publish(usage, id: profile.id, progress: progress)
                case .failed(let profile, PotetoError.loginRequired) where allowRenewal && profile.id != currentID:
                    renewals.append(profile)
                case .failed(let profile, let error):
                    failure(error, id: profile.id)
                    await progress?(view())
                }
            }
            if closing { group.cancelAll() }
        }
        // A renewed credential must be durably saved before it is used.
        for profile in renewals {
            guard !closing else { break }
            let auth: AuthBundle
            do { auth = try await renewed(profile.auth, mayRefresh: profile.id != currentID) }
            catch {
                failure(error, id: profile.id, allowRetry: false)
                continue
            }
            guard !closing else { break }
            do {
                let quota = try await readUsage(auth)
                guard !closing else { break }
                fresh[profile.id] = auth
                if let readDetails {
                    await publish(quotaPreview(quota, id: profile.id), id: profile.id, progress: progress)
                    guard !closing else { break }
                    await publish(await readDetails(auth, quota), id: profile.id, progress: progress)
                } else { await publish(quota, id: profile.id, progress: progress) }
            } catch { failure(error, id: profile.id) }
        }
        return fresh
    }

    private func activate(id: String, auth: AuthBundle, ledger: inout ActivationLedger,
                          progress: Progress?) async {
        activationNotes[id] = ledger.accounts[id]?.retryAt == nil ? "正在激活额度计时…" : "正在补发激活消息…"
        await progress?(view())
        guard !closing else { return }
        let cancellation = ActivationCancellation(); activationCancellation = cancellation
        let run = runActivation
        let task = Task { await run(auth, cancellation) }; activationTask = task
        let succeeded = await task.value
        activationTask = nil; activationCancellation = nil
        ledger.accounts[id]?.outcome = succeeded ? .completed : .failed
        if let observation = usages[id]?.activation {
            activationNotes[id] = timerNote(observation, record: ledger.accounts[id])
        }
        try? ledger.save(activationURL)
        if !closing { await progress?(view()) }
        for index in 0..<2 {
            guard !closing else { break }
            let read = readbackUsage
            let task = Task<Usage?, Never> {
                if index == 1 { try? await Task.sleep(for: .seconds(2)) }
                guard !Task.isCancelled else { return nil }
                return try? await read(auth)
            }
            readbackTask = task
            let result = await task.value; readbackTask = nil
            guard !closing, let result else { continue }
            let readback = quotaPreview(result, id: id, readback: true)
            usages[id] = readback
            if let observed = readback.activation {
                let old = ledger.accounts[id]
                _ = ledger.observe(observed, id: id, now: Date(), readback: true)
                if ledger.accounts[id] != old { try? ledger.save(activationURL) }
                activationNotes[id] = timerNote(observed, record: ledger.accounts[id])
            } else { activationNotes[id] = nil }
            await progress?(view())
        }
    }
    private func observeActivations(_ ordered: [Profile], fresh: [String: AuthBundle], progress: Progress?) async {
        guard !closing, !ordered.isEmpty else { return }
        var ledger: ActivationLedger
        do { ledger = try ActivationLedger.load(activationURL) }
        catch {
            for id in fresh.keys {
                activationNotes[id] = usages[id]?.activation?.canActivate == true ? "额度激活暂不可用" : nil
            }
            return
        }
        var changed = false
        for profile in ordered {
            guard !closing else { break }
            let id = profile.id
            guard let auth = fresh[id], let observation = usages[id]?.activation else {
                // An interrupted sequence must start over on the next successful refresh.
                if ledger.accounts[id]?.rolling != nil {
                    ledger.accounts[id]?.rolling = nil
                    changed = true
                }
                activationNotes[id] = nil
                continue
            }
            let before = ledger
            let claim = ledger.observe(observation, id: id, now: Date())
            if ledger.accounts[id] != before.accounts[id] { changed = true }
            if !claim {
                let note = timerNote(observation, record: ledger.accounts[id])
                if activationNotes[id] != note {
                    activationNotes[id] = note
                    await progress?(view())
                }
                continue
            }
            // A claim is the one checkpoint that cannot wait for the end of a refresh.
            do {
                try PrivateFiles.write(JSONEncoder().encode(view()), to: statusURL)
                try ledger.save(activationURL); changed = false
            } catch {
                ledger = before
                activationNotes[id] = "额度激活暂不可用"
                continue
            }
            await activate(id: id, auth: auth, ledger: &ledger, progress: progress)
        }
        if changed { try? ledger.save(activationURL) }
    }

    private func saveStatus() -> Snapshot {
        let result = view()
        do { try PrivateFiles.write(JSONEncoder().encode(result), to: statusURL) }
        catch { lastError = publicError(error); return view() }
        return result
    }

    func recover(_ reason: Recovery, progress: Progress? = nil) async -> Snapshot {
        let snapshot = view()
        guard !refreshing, !switching, !loginRunning, !closing, lastError == nil else { return snapshot }
        let targets = snapshot.accounts.filter { account in
            if let failure = errors[account.id] {
                return failure.retry == .transient || failure.retry == reason
            }
            return reason == .reconnected && (account.isStale() || account.usage == nil)
        }
        guard !targets.isEmpty else { return snapshot }
        let ids = Set(targets.map(\.id))
        let ordered = profiles.filter { ids.contains($0.id) }.sorted { $0.id == currentID && $1.id != currentID }
        refreshing = true
        await progress?(view())
        // Drain the original batch before retiring its shared HTTP/2 connection.
        await OfficialHTTP.session.reset()
        _ = await readAccounts(ordered, allowRenewal: false, progress: progress)
        refreshing = false
        return saveStatus()
    }

    func refresh(force: Bool = false, progress: Progress? = nil) async -> Snapshot {
        if refreshing || switching || loginRunning || closing { return view() }
        do { try capture(); lastError = nil } catch {
            lastError = publicError(error)
            return saveStatus()
        }
        if !force && Date().timeIntervalSince(lastAttempt) < 290 { return view() }
        refreshing = true; lastAttempt = Date()
        await progress?(view())
        let ordered = profiles.sorted { $0.id == currentID && $1.id != currentID }
        let fresh = await readAccounts(ordered, allowRenewal: true, progress: progress)
        await observeActivations(ordered, fresh: fresh, progress: progress)
        refreshing = false
        do { try capture() } catch { lastError = publicError(error); return view() }
        return saveStatus()
    }
    func switchAccount(_ id: String) async throws -> Snapshot {
        guard !refreshing && !switching && !loginRunning && !closing else { throw PotetoError.changed }
        switching = true; defer { switching = false }
        if isNativeRunning() { throw PotetoError.running }
        try capture()
        let before = try PrivateFiles.read(authURL)
        guard let saved = try vault.accounts.first(where: { try $0.auth.identity.id == id }) else { throw PotetoError.missingAccount }
        let (auth, usage) = try await usable(saved.auth, mayRefresh: id != currentID)
        // Recheck after network/auth preparation. There is no pending switch queue.
        if isNativeRunning() { throw PotetoError.running }
        guard try PrivateFiles.read(authURL) == before else { throw PotetoError.changed }
        try capture()
        guard try vault.accounts.first(where: { try $0.auth.identity.id == id })?.auth == auth else { throw PotetoError.changed }
        let support = statusURL.deletingLastPathComponent()
        let profile = authURL.deletingLastPathComponent()
        try withProjectStateLock(in: support) {
            let nativeRetainsProjects = try NativeChatReferences.hasSharedSQLiteState(profile: profile)
            try activateAccount(auth, authURL: authURL, isRunning: isNativeRunning, nativeRetainsProjects: nativeRetainsProjects)
            if syncChatReferences() {
                do {
                    try NativeChatReferences.apply(profile: profile, support: support, isRunning: isNativeRunning)
                } catch { NativeChatReferences.reportSkipped() }
            }
        }
        usages[id] = usage; errors[id] = nil
        try capture()
        return view()
    }
    func setLoginRunning(_ value: Bool) { loginRunning = value }
    func finishLogin(_ auth: AuthBundle) throws -> Snapshot {
        try capture(); try vault.put(auth); dirty = true; try flush()
        return view()
    }
    func forget(_ id: String) throws -> Snapshot {
        guard !refreshing && !switching && !loginRunning && !closing else { throw PotetoError.changed }
        try capture()
        if id == currentID { throw PotetoError.changed }
        var candidate = vault; candidate.accounts.removeAll { (try? $0.auth.identity.id) == id }
        try saveVault(candidate); vault = candidate; usages[id] = nil; errors[id] = nil; return view()
    }
    func prepareToQuit() async throws {
        closing = true
        activationCancellation?.cancel()
        activationTask?.cancel()
        readbackTask?.cancel()
        while refreshing || switching || loginRunning { try await Task.sleep(for: .milliseconds(100)) }
        do { try flush() } catch { closing = false; throw error }
    }
}

func publicError(_ error: Error) -> String {
    if let url = error as? URLError {
        switch url.code {
        case .timedOut: return "网络请求超时，请稍后刷新。"
        case .notConnectedToInternet: return "网络未连接，联网后自动刷新。"
        default: return "网络请求失败，请稍后重试。"
        }
    }
    return (error as? PotetoError)?.errorDescription ?? "操作未完成，请稍后重试。"
}

private func withProjectStateLock<T>(in directory: URL, _ operation: () throws -> T) throws -> T {
    let lock = try InstanceLock(directory.appendingPathComponent("project-state.lock"))
    return try withExtendedLifetime(lock, operation)
}

enum ProjectCommand {
    enum UsageError: LocalizedError {
        case invalidArguments
        var errorDescription: String? {
            "用法：--project-status [--codex-home PATH] 或 --restore-projects [--from SLOT] [--codex-home PATH]"
        }
    }

    static func run(_ arguments: [String], home: URL = nativeHome, support: URL = supportURL,
                    isRunning: () -> Bool = nativeClientIsRunning) throws -> Data? {
        guard let mode = arguments.first, ["--project-status", "--restore-projects"].contains(mode) else { return nil }
        var profile: URL?
        var source: String?
        var options = arguments.dropFirst().makeIterator()
        while let flag = options.next() {
            guard let value = options.next(), !value.hasPrefix("--") else { throw UsageError.invalidArguments }
            switch flag {
            case "--codex-home" where profile == nil && value.hasPrefix("/") && !value.contains("\0"):
                profile = URL(fileURLWithPath: value, isDirectory: true).standardizedFileURL
            case "--from" where mode == "--restore-projects" && source == nil:
                guard let slot = safeLabel(value) else { throw UsageError.invalidArguments }
                source = slot
            default:
                throw UsageError.invalidArguments
            }
        }
        let auth = (profile ?? home).appendingPathComponent("auth.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if mode == "--project-status" {
            return try encoder.encode(ProjectRecovery.status(authURL: auth, isRunning: isRunning))
        }
        if isRunning() { throw PotetoError.running }
        try PrivateFiles.directory(support)
        return try withProjectStateLock(in: support) {
            let backups = support.appendingPathComponent("Project Recovery", isDirectory: true)
            let result = try ProjectRecovery.restore(authURL: auth, backupDirectory: backups, sourceSlot: source, isRunning: isRunning)
            return try encoder.encode(result)
        }
    }
}

func runCommand(_ args: [String]) -> Int32 {
    let p = Process(); p.executableURL = URL(fileURLWithPath: args[0]); p.arguments = Array(args.dropFirst())
    p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
    do { try p.run(); p.waitUntilExit(); return p.terminationStatus } catch { return -1 }
}

enum LoginStart {
    static var plistURL: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(launchLabel).plist") }
    static var enabled: Bool { FileManager.default.fileExists(atPath: plistURL.path) }

    static func executable(bundle: URL, home: URL) throws -> URL {
        let allowed = [URL(fileURLWithPath: "/Applications/poteto.app"), home.appendingPathComponent("Applications/poteto.app")]
        guard allowed.contains(where: { $0.standardizedFileURL.path == bundle.standardizedFileURL.path }) else { throw PotetoError.privateFile }
        return bundle.appendingPathComponent("Contents/MacOS/poteto")
    }

    static func owned(_ data: Data, home: URL) throws {
        guard let value = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              value["Label"] as? String == launchLabel,
              let args = value["ProgramArguments"] as? [String], args.count == 1 else { throw PotetoError.privateFile }
        let allowed = ["/Applications/poteto.app/Contents/MacOS/poteto", home.appendingPathComponent("Applications/poteto.app/Contents/MacOS/poteto").path]
        guard allowed.contains(args[0]) else { throw PotetoError.privateFile }
    }

    static func configure(_ on: Bool) throws {
        try configure(on, bundle: Bundle.main.bundleURL, home: FileManager.default.homeDirectoryForCurrentUser,
                      plist: plistURL, command: runCommand)
    }

    static func configure(_ on: Bool, bundle: URL, home: URL, plist: URL, command: ([String]) -> Int32) throws {
        let executable = try executable(bundle: bundle, home: home)
        let domain = "gui/\(getuid())"
        if on && !FileManager.default.isExecutableFile(atPath: executable.path) { throw PotetoError.privateFile }
        let before = try PrivateFiles.snapshot(plist)
        if let data = try PrivateFiles.read(plist) {
            try owned(data, home: home)
            guard try PrivateFiles.snapshot(plist) == before else { throw PotetoError.changed }
        }
        if on {
            let payload: [String: Any] = ["Label": launchLabel, "ProgramArguments": [executable.path], "RunAtLoad": true,
                                          "KeepAlive": ["SuccessfulExit": false], "ThrottleInterval": 30, "ProcessType": "Interactive",
                                          "LimitLoadToSessionType": "Aqua", "StandardOutPath": "/dev/null", "StandardErrorPath": "/dev/null"]
            try FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
            try PrivateFiles.write(PropertyListSerialization.data(fromPropertyList: payload, format: .xml, options: 0), to: plist, expected: before, compare: true)
            guard command(["/bin/launchctl", "enable", "\(domain)/\(launchLabel)"]) == 0 else { throw PotetoError.privateFile }
            if command(["/bin/launchctl", "print", "\(domain)/\(launchLabel)"]) != 0 {
                guard command(["/bin/launchctl", "bootstrap", domain, plist.path]) == 0 else { throw PotetoError.privateFile }
            }
        } else if before != nil {
            guard try PrivateFiles.snapshot(plist) == before else { throw PotetoError.changed }
            guard command(["/bin/launchctl", "disable", "\(domain)/\(launchLabel)"]) == 0 else { throw PotetoError.privateFile }
            try FileManager.default.removeItem(at: plist)
        }
    }
}

@MainActor
func clickIsOutsidePopover(_ event: NSEvent, popoverWindow: NSWindow?, statusWindow: NSWindow?) -> Bool {
    guard let window = event.window else { return true }
    return window !== popoverWindow && window !== statusWindow
}

@MainActor
func potetoIcon() -> NSImage {
    if let url = Bundle.main.url(forResource: "poteto", withExtension: "icns"), let image = NSImage(contentsOf: url) {
        return image
    }
    // CLI/fixture launches do not have bundle resources; never fall back to the generic app icon.
    return NSImage(size: NSSize(width: 128, height: 128), flipped: false) { rect in
        let emoji = "🥔" as NSString
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont(name: "Apple Color Emoji", size: 105) ?? NSFont.systemFont(ofSize: 105)]
        let size = emoji.size(withAttributes: attributes)
        emoji.draw(at: NSPoint(x: (rect.width - size.width) / 2, y: (rect.height - size.height) / 2), withAttributes: attributes)
        return true
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let monitor: Monitor
    private let syncChatReferences: Bool
    private var item: NSStatusItem!
    private let popover = NSPopover()
    private let panel = PanelState()
    private var latest = Snapshot(accounts: [], refreshing: true, error: nil, loginRunning: false)
    private var refreshTask: Task<Void, Never>?
    private var timer: Timer?
    private var login: Process?
    private var loginHome: URL?
    private var loginTimeout: Task<Void, Never>?
    private var switching = false
    private var terminating = false
    private var signalSource: DispatchSourceSignal?
    private var localClickMonitor: Any?
    private var globalClickMonitor: Any?
    private var startupTask: Task<Void, Never>?
    private var desktopApplications: NSKeyValueObservation?
    private var referenceExitTask: Task<Void, Never>?
    private var nativeCheck: Task<Void, Never>?
    private var themeCache = DesktopTheme.Cache()
    private var memoryPressure: DispatchSourceMemoryPressure?
    private var pathMonitor: NWPathMonitor?
    private var online: Bool?
    private var reconnectPending = false

#if POTETO_TEST
    private var presentationTheme: (() -> DesktopTheme)?
    private var presentationNativeRunning: (() -> Bool)?
    private var presentationStartup: () -> Bool = { LoginStart.enabled }
    private var presentationScreen: (() -> NSSize)?
#endif

    init(monitor: Monitor = Monitor(), syncChatReferences: Bool = false) {
        self.monitor = monitor
        self.syncChatReferences = syncChatReferences
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGTERM, SIG_IGN)
        signalSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        signalSource?.setEventHandler { [weak self] in self?.requestTermination() }; signalSource?.resume()
        NSApp.setActivationPolicy(.accessory)
        NSApp.applicationIconImage = potetoIcon()
        item = NSStatusBar.system.statusItem(withLength: 58)
        item.button?.title = "🥔"; item.button?.toolTip = "poteto"
        item.button?.target = self; item.button?.action = #selector(togglePanel)
        popover.behavior = .transient
        popover.delegate = self
        if syncChatReferences {
            desktopApplications = NSWorkspace.shared.observe(\.runningApplications, options: [.old, .new]) { [weak self] _, change in
                let desktopID = NativeChatReferences.desktopBundleID
                let wasRunning = change.oldValue?.contains { $0.bundleIdentifier == desktopID } == true
                let remainsRunning = change.newValue?.contains { $0.bundleIdentifier == desktopID } == true
                guard wasRunning != remainsRunning else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if popover.isShown { updateNativeAvailability() }
                    if !remainsRunning { reconcileChatReferences(waitForChildExit: true) }
                }
            }
            NativeChatReferences.observerReady()
            reconcileChatReferences(waitForChildExit: false)
        }
        render(); refresh(force: true)
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in Task { @MainActor in self?.refresh() } }
        timer?.tolerance = 30
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(wake), name: NSWorkspace.didWakeNotification, object: nil)
#if !POTETO_TEST
        let paths = NWPathMonitor()
        paths.pathUpdateHandler = { [weak self] path in
            let connected = path.status == .satisfied
            Task { @MainActor in self?.connectionChanged(connected) }
        }
        pathMonitor = paths
        paths.start(queue: .main)
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        pressure.setEventHandler { [weak self] in self?.releaseHiddenPanel() }
        memoryPressure = pressure
        pressure.activate()
#endif
    }
    // Keep a warm host for normal reopens. Under pressure macOS can reclaim
    // the hidden view tree without evicting the monitor or any account state.
    private func releaseHiddenPanel() {
        guard !popover.isShown, let host = popover.contentViewController as? PanelHostingController,
              host.view.window?.isVisible != true else { return }
        host.stopSizeAnimation()
        popover.contentViewController = nil
        panel.resetAccountPreview()
        panel.snapshot = latest
        themeCache = DesktopTheme.Cache()
    }
    @objc private func wake() {
        if refreshTask != nil { reconnectPending = true }
        else if online != false {
            refresh(recoveryOnly: latest.accounts.contains { $0.error != nil })
        }
    }
    private func connectionChanged(_ connected: Bool) {
        let recovered = online == false && connected
        online = connected
        guard recovered, !terminating else { return }
        if refreshTask != nil { reconnectPending = true }
        else if needsRecovery { refresh(recoveryOnly: true) }
    }
    private var needsRecovery: Bool {
        latest.accounts.contains { $0.isStale() || $0.error != nil || $0.usage == nil }
    }
    private func reconcileChatReferences(waitForChildExit: Bool) {
        guard !terminating else { return }
        referenceExitTask?.cancel()
        referenceExitTask = Task.detached(priority: .utility) {
            guard NativeChatReferences.available() else { return }
            let delays = waitForChildExit ? [0, 75, 175, 350, 600] : [0]
            for delay in delays {
                do {
                    if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
                    try Task.checkCancellation()
                    if nativeClientIsRunning() { continue }
                    try withProjectStateLock(in: supportURL) { () throws -> Void in
                        try NativeChatReferences.apply(profile: nativeHome, support: supportURL) {
                            Task.isCancelled || nativeClientIsRunning()
                        }
                    }
                    return
                } catch is CancellationError { return }
                catch PotetoError.running { continue }
                catch PotetoError.changed { continue }
                catch { NativeChatReferences.reportSkipped(); return }
            }
        }
    }

    private func refresh(force: Bool = false, manual: Bool = false, recoveryOnly: Bool = false) {
        guard !terminating, refreshTask == nil, !switching, login == nil else { return }
        if manual { panel.manualRefresh = true }
        refreshTask = Task { [weak self] in
            guard let self else { return }
            let progress: Monitor.Progress = { [weak self] snapshot in
                await self?.publishProgress(snapshot)
            }
            var result: Snapshot
            if recoveryOnly {
                result = await monitor.recover(.reconnected, progress: progress)
            } else {
                result = await monitor.refresh(force: force, progress: progress)
                if !terminating, online != false, reconnectPending || result.accounts.contains(where: { $0.error != nil }) {
                    result = await monitor.recover(reconnectPending ? .reconnected : .transient, progress: progress)
                }
            }
            reconnectPending = false
            refreshTask = nil
            if panel.manualRefresh { panel.manualRefresh = false }
            guard !terminating else { return }
            publishProgress(result)
            if popover.isShown, nativeCheck == nil { updateNativeAvailability(forOpening: false) }
        }
    }
    private func publishProgress(_ snapshot: Snapshot) {
        guard !terminating else { return }
        latest = snapshot; updateTitle(); render()
    }
    private func preparePanelForShow() {
        (popover.contentViewController as? PanelHostingController)?.stopSizeAnimation()
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
#if POTETO_TEST
            let theme = presentationTheme?() ?? themeCache.load()
#else
            let theme = themeCache.load()
#endif
            if panel.theme != theme { panel.theme = theme }
            render(forOpening: true)
            if popover.contentViewController == nil {
                let hosting = PanelHostingController(rootView: PotetoPanel(state: panel,
                    refresh: { [weak self] in self?.refresh(force: true, manual: true) },
                    addAccount: { [weak self] in self?.addOrCancel() },
                    switchAccount: { [weak self] id in let row = NSMenuItem(); row.representedObject = id; self?.switchAccount(row) },
                    forget: { [weak self] id in let row = NSMenuItem(); row.representedObject = id; self?.forget(row) },
                    toggleStart: { [weak self] in self?.toggleStart() }, quit: { [weak self] in self?.quit() }))
                hosting.popover = popover
                popover.contentViewController = hosting
            }
            (popover.contentViewController as? PanelHostingController)?.prepareForShow()
        }
    }
    @objc private func togglePanel() {
        if popover.isShown { popover.performClose(nil); return }
        preparePanelForShow()
        popover.appearance = NSAppearance(named: panel.theme.dark ? .darkAqua : .aqua)
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        // Activate only on an explicit menu-bar click, not on background refresh/startup.
        // SwiftUI hover and keyboard focus need an active accessory app.
        NSApp.activate(ignoringOtherApps: true)
        if let button = item.button { popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY) }
        Task { [weak self] in
            guard let self, refreshTask == nil, !terminating else { return }
            let snapshot = await monitor.snapshot()
            guard refreshTask == nil, !terminating else { return }
            publishProgress(snapshot)
        }
    }
    func popoverDidShow(_ notification: Notification) {
        (popover.contentViewController as? PanelHostingController)?.animatesSizeChanges = true
        stopPanelClickMonitors()
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        // A status-item popover can be shown while this accessory app is inactive.
        // Transient alone then misses clicks delivered to another application.
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
            self?.popover.performClose(nil)
        }
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: clicks) { [weak self] event in
            if let self, clickIsOutsidePopover(event, popoverWindow: self.popover.contentViewController?.view.window, statusWindow: self.item.button?.window) {
                self.popover.performClose(nil)
            }
            return event
        }
    }
    func popoverWillClose(_ notification: Notification) {
        nativeCheck?.cancel(); nativeCheck = nil
        if panel.manualRefresh { panel.manualRefresh = false }
        panel.cancelAccountHover()
        (popover.contentViewController as? PanelHostingController)?.stopSizeAnimation()
        stopPanelClickMonitors()
    }
    func popoverDidClose(_ notification: Notification) { panel.resetAccountPreview() }
    private func stopPanelClickMonitors() {
        if let localClickMonitor { NSEvent.removeMonitor(localClickMonitor) }
        if let globalClickMonitor { NSEvent.removeMonitor(globalClickMonitor) }
        localClickMonitor = nil; globalClickMonitor = nil
    }
    private func updateTitle() {
        let current = latest.accounts.first(where: \.current)
        let title: String
        if let account = current, !account.isStale(), let left = account.usage?.ordinaryRemaining {
            title = "🥔 \(Int(left.rounded()))%"
        } else { title = latest.error != nil || current?.error != nil ? "🥔 !" : "🥔" }
        if item.button?.title != title { item.button?.title = title }
    }
    private func updateNativeAvailability(forOpening: Bool = true) {
#if POTETO_TEST
        if let presentationNativeRunning {
            panel.nativeRunning = presentationNativeRunning()
            return
        }
#endif
        nativeCheck?.cancel(); nativeCheck = nil
        // The desktop app is a quick positive. A missing app does not rule out a CLI process.
        let desktop = !NSRunningApplication.runningApplications(withBundleIdentifier: NativeChatReferences.desktopBundleID).isEmpty
        if (desktop || forOpening) && !panel.nativeRunning { panel.nativeRunning = true }
        guard !desktop else { return }
        nativeCheck = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let running = await Task.detached(priority: .utility) { nativeClientIsRunning() }.value
            guard let self, !Task.isCancelled else { return }
            nativeCheck = nil
            if popover.isShown, panel.nativeRunning != running { panel.nativeRunning = running }
        }
    }
    private func render(forOpening: Bool = false) {
        guard popover.isShown || forOpening else { return }
        if forOpening { updateNativeAvailability() }
        if panel.snapshot != latest { panel.snapshot = latest }
        if panel.busy != switching { panel.busy = switching }
        guard forOpening else { return }
#if POTETO_TEST
        let startup = presentationStartup()
        let size = presentationScreen?() ?? (item.button?.window?.screen ?? NSScreen.main)?.visibleFrame.size
#else
        let startup = LoginStart.enabled
        let size = (item.button?.window?.screen ?? NSScreen.main)?.visibleFrame.size
#endif
        if panel.startup != startup { panel.startup = startup }
        if let size, size != panel.availableScreenSize { panel.availableScreenSize = size }
    }
    private func alert(_ message: String, detail: String, confirm: String? = nil) -> Bool {
        popover.performClose(nil)
        NSApp.activate(ignoringOtherApps: true)
        let box = NSAlert(); box.messageText = message; box.informativeText = detail
        box.icon = potetoIcon()
        if let confirm { box.addButton(withTitle: confirm); box.addButton(withTitle: "取消"); box.buttons[1].keyEquivalent = "\r"; box.buttons[0].keyEquivalent = "" }
        else { box.addButton(withTitle: "好") }
        box.window.appearance = NSAppearance(named: panel.theme.dark ? .darkAqua : .aqua)
        for button in box.buttons { button.bezelColor = panel.theme.surface; button.contentTintColor = panel.theme.ink }
        return box.runModal() == .alertFirstButtonReturn
    }
    @objc private func switchAccount(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let account = latest.accounts.first(where: { $0.id == id }) else { return }
        guard !panel.nativeRunning, !switching, !latest.refreshing, !latest.loginRunning else { return }
        guard alert("切换到 \(account.email)？", detail: "", confirm: "确认切换") else { return }
        switching = true
        Task {
            do { latest = try await monitor.switchAccount(id) }
            catch { _ = alert("切换未完成", detail: publicError(error)) }
            switching = false; updateTitle(); render()
        }
    }
    @objc private func forget(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        guard alert("从 poteto 移除此账号？", detail: "", confirm: "移除") else { return }
        Task { do { latest = try await monitor.forget(id); render() } catch { _ = alert("未移除", detail: publicError(error)) } }
    }
    @objc private func toggleStart() {
        guard !terminating, startupTask == nil else { return }
        let enabled = !panel.startup
        panel.startupChanging = true
        startupTask = Task { [weak self] in
            guard let self else { return }
            do {
                // launchctl waits for a subprocess; keep that wait off AppKit's event/render queue.
                try await Task.detached { try LoginStart.configure(enabled) }.value
                panel.startup = LoginStart.enabled
            } catch { _ = alert("自启动设置未更改", detail: publicError(error)) }
            panel.startupChanging = false; startupTask = nil
        }
    }
    @objc private func quit() {
        guard alert("退出？", detail: "不退出 ChatGPT，不改变登录。", confirm: "退出") else { return }
        requestTermination()
    }
    private func requestTermination() {
        // AppKit's terminateLater loop must not hold the main dispatch queue needed by the drain task.
        RunLoop.main.perform { NSApp.terminate(nil) }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminating { return .terminateLater }
        terminating = true; stopLogin()
        Task {
            await startupTask?.value
            while login != nil { try? await Task.sleep(for: .milliseconds(100)) }
            do { try await monitor.prepareToQuit(); sender.reply(toApplicationShouldTerminate: true) }
            catch {
                terminating = false; _ = alert("尚未退出", detail: "账号续期尚未保存到钥匙串，请解锁后重试。退出前会保留最新凭据。")
                sender.reply(toApplicationShouldTerminate: false)
            }
        }
        return .terminateLater
    }
    func applicationWillTerminate(_ notification: Notification) {
        memoryPressure?.cancel(); memoryPressure = nil
        pathMonitor?.cancel(); pathMonitor = nil
        nativeCheck?.cancel()
        desktopApplications?.invalidate()
        referenceExitTask?.cancel()
        timer?.invalidate(); stopPanelClickMonitors()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }
    @objc private func addOrCancel() {
        guard !terminating, !(latest.loginRunning && login == nil) else { return }
        if login != nil { stopLogin(); return }
        guard alert("添加账号", detail: "", confirm: "打开登录") else { return }
        do {
            let executable = try NativeCodexCLI.locate()
            let home = supportURL.appendingPathComponent("login-\(UUID().uuidString)", isDirectory: true)
            try PrivateFiles.directory(home)
            try PrivateFiles.write(Data("cli_auth_credentials_store = \"file\"\n[analytics]\nenabled = false\n".utf8), to: home.appendingPathComponent("config.toml"))
            let process = Process(); process.executableURL = executable; process.arguments = ["login"]
            var env = ProcessInfo.processInfo.environment; env["CODEX_HOME"] = home.path
            for key in ["OPENAI_API_KEY", "CODEX_ACCESS_TOKEN", "OPENAI_BASE_URL", "CODEX_APP_SERVER_LOGIN_ISSUER", "BROWSER"] { env[key] = nil }
            process.environment = env; process.currentDirectoryURL = home
            process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice; process.standardInput = FileHandle.nullDevice
            process.terminationHandler = { [weak self] finished in Task { @MainActor in self?.finishLogin(finished) } }
            login = process; loginHome = home
            try process.run()
            Task { await monitor.setLoginRunning(true) }; render()
            loginTimeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(300))
                guard !Task.isCancelled else { return }; self?.stopLogin()
            }
        } catch { stopLogin(); _ = alert("无法开始登录", detail: publicError(error)) }
    }
    private func stopLogin() {
        loginTimeout?.cancel(); loginTimeout = nil
        if let login, login.isRunning { login.terminate(); return }
        if let home = loginHome { try? FileManager.default.removeItem(at: home) }
        login = nil; loginHome = nil; Task { await monitor.setLoginRunning(false) }; render()
    }
    private func finishLogin(_ process: Process) {
        guard login === process else { return }
        let home = loginHome; login = nil; loginHome = nil; loginTimeout?.cancel(); loginTimeout = nil
        Task {
            var saved = false
            do {
                if process.terminationStatus == 0, let home {
                    guard let data = try PrivateFiles.read(home.appendingPathComponent("auth.json")) else { throw PotetoError.invalidAuth }
                    latest = try await monitor.finishLogin(AuthBundle(data: data)); saved = true
                }
            } catch { if !terminating { _ = alert("未保存登录", detail: publicError(error)) } }
            if let home { try? FileManager.default.removeItem(at: home) }
            await monitor.setLoginRunning(false); latest = await monitor.snapshot(); render()
            if saved && !terminating { refresh(force: true); _ = alert("账号已添加", detail: "") }
        }
    }
}

#if POTETO_TEST
extension AppDelegate {
    var presentationState: PanelState { panel }
    var presentationPopover: NSPopover { popover }
    var presentationLatest: Snapshot { latest }
    var presentationTitle: String? { item.button?.title }
    var presentationRefreshTask: Task<Void, Never>? { refreshTask }
    var presentationStatusWindow: NSWindow? { item.button?.window }
    func configurePresentation(theme: @escaping () -> DesktopTheme, nativeRunning: @escaping () -> Bool,
                               startup: @escaping () -> Bool, screen: @escaping () -> NSSize) {
        presentationTheme = theme; presentationNativeRunning = nativeRunning
        presentationStartup = startup; presentationScreen = screen
    }
    func hidePresentationStatusItem() { item.isVisible = false }
    func preparePresentation() { preparePanelForShow() }
    func refreshPresentation(manual: Bool = false) { refresh(force: true, manual: manual) }
    func simulateConnection(_ connected: Bool) { connectionChanged(connected) }
    func simulateMemoryPressure() { releaseHiddenPanel() }
    func setPresentationBusy(_ value: Bool) { switching = value }
    func receivePresentation(_ value: Snapshot) { latest = value; updateTitle(); render() }
    func finishPresentationFixture() async throws {
        await refreshTask?.value
        await startupTask?.value
        try await monitor.prepareToQuit()
        applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        signalSource?.cancel(); signalSource = nil
        NSStatusBar.system.removeStatusItem(item)
    }
}
#endif

#if !POTETO_TEST
@main
struct Poteto {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments == ["--chat-reference-status"] {
            do {
                let status = try NativeChatReferences.available() ? NativeChatReferences.check(profile: nativeHome) : nil
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                FileHandle.standardOutput.write(try encoder.encode(status) + Data("\n".utf8))
                return
            } catch { fputs("\(publicError(error))\n", stderr); exit(1) }
        }
        do {
            if let result = try ProjectCommand.run(arguments) {
                FileHandle.standardOutput.write(result + Data("\n".utf8))
                return
            }
        } catch {
            let message: String
            switch error as? PotetoError {
            case .running: message = "完全退出 ChatGPT 和 Codex 后再恢复项目。"
            case .invalidAuth: message = "项目检查需要当前账号的文件模式凭据。请先确认原生登录和 Codex 目录。"
            case .projectState: message = "无法合并本地项目。请核对当前账号、原生项目状态和来源槽位。"
            case .projectPartial: message = "请运行 --project-status 核对恢复结果。"
            case .changed: message = "本机状态刚发生变化。请重新运行 --project-status。"
            default: message = (error as? ProjectCommand.UsageError)?.errorDescription ?? publicError(error)
            }
            fputs(message + "\n", stderr)
            exit(1)
        }
        do {
            try PrivateFiles.directory(supportURL)
            if CommandLine.arguments.contains("--status") {
                if let data = try PrivateFiles.read(supportURL.appendingPathComponent("status.json")) { FileHandle.standardOutput.write(data) }
                return
            }
            if CommandLine.arguments.contains("--theme-info") {
                _ = NSApplication.shared
                let theme = DesktopTheme.load()
                let rgb: (NSColor) -> [Double] = { [$0.redComponent, $0.greenComponent, $0.blueComponent] }
                let data = try JSONSerialization.data(withJSONObject: ["surface": rgb(theme.surface), "ink": rgb(theme.ink), "accent": rgb(theme.accent)])
                FileHandle.standardOutput.write(data); return
            }
            // Starting the job must not retain the single-instance lock while launchd starts it.
            if CommandLine.arguments.contains("--enable-login") { try LoginStart.configure(true); return }
            let lock = try InstanceLock(supportURL.appendingPathComponent("runtime.lock"))
            withExtendedLifetime(lock) {
                do {
                    if let index = CommandLine.arguments.firstIndex(of: "--migrate") {
                        var vault = try CredentialStore.load(allowInteraction: true)
                        for path in CommandLine.arguments.dropFirst(index + 1) {
                            guard let data = try PrivateFiles.read(URL(fileURLWithPath: path)), let legacy = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                                  legacy["version"] as? Int == 1, let accounts = legacy["accounts"] as? [[String: Any]], accounts.count <= 128 else { throw PotetoError.malformed }
                            for entry in accounts {
                                guard let doc = entry["auth"] as? [String: Any] else { throw PotetoError.malformed }
                                let auth = AuthBundle(data: try JSONSerialization.data(withJSONObject: doc, options: .sortedKeys)); try vault.put(auth)
                            }
                        }
                        if let data = try PrivateFiles.read(nativeAuthURL) { try vault.put(AuthBundle(data: data), fromNative: true) }
                        try CredentialStore.save(vault)
                        print("migrated \(vault.accounts.count) official accounts to local Keychain")
                        return
                    }
                    let app = NSApplication.shared
                    let monitor = Monitor(syncChatReferences: NativeChatReferences.available)
                    let delegate = AppDelegate(monitor: monitor, syncChatReferences: true)
                    app.delegate = delegate
                    withExtendedLifetime(delegate) { app.run() }
                } catch { fputs("\(publicError(error))\n", stderr); exit(1) }
            }
        } catch PotetoError.changed { exit(0) }
        catch { fputs("\(publicError(error))\n", stderr); exit(1) }
    }
}
#endif
