import Foundation
import AppKit
import SQLite3

final class FakeVault {
    var value: Vault
    var failures = 0
    var writes = 0
    init(_ value: Vault) { self.value = value }
    func save(_ next: Vault) throws {
        writes += 1
        if failures > 0 { failures -= 1; throw PotetoError.keychain(-25308) }
        value = next
    }
}
actor Gate {
    var entered = false
    var waiter: CheckedContinuation<Void, Never>?
    func pause() async { entered = true; await withCheckedContinuation { waiter = $0 } }
    func release() { waiter?.resume(); waiter = nil }
    func wait() async { while !entered { await Task.yield() } }
}
actor SnapshotCollector {
    var snapshots: [Snapshot] = []
    func append(_ snapshot: Snapshot) { snapshots.append(snapshot) }
}
actor Counter {
    var count = 0
    func increment() { count += 1 }
}
actor ReadProbe {
    private(set) var order: [String] = []
    private(set) var peak = 0
    private var active = 0
    private var slowRead: CheckedContinuation<Void, Never>?
    func begin(_ id: String) async {
        order.append(id)
        active += 1
        peak = max(peak, active)
        // Hold one slot so the third callback identifies the next queued job.
        // If both slots open together, Swift can start the fourth job first.
        if order.count == 1 {
            let timeout = Task {
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                preconditionFailure("the other read slot did not make progress")
            }
            await withCheckedContinuation { slowRead = $0 }
            timeout.cancel()
        } else if order.count == 3 {
            slowRead?.resume()
            slowRead = nil
        }
    }
    func finish() { active -= 1 }
}
func bundle(_ email: String, refresh: String = "fixture-refresh", refreshed: String = "2026-10-11T00:00:00Z", subscriptionExpiry: String? = nil) throws -> AuthBundle {
    var namespace: [String: Any] = ["chatgpt_account_id": "fixture", "chatgpt_plan_type": "pro"]
    if let subscriptionExpiry { namespace["chatgpt_subscription_active_until"] = subscriptionExpiry }
    let c: [String: Any] = ["email": email, "sub": "fixture", "https://api.openai.com/auth": namespace]
    let p = try JSONSerialization.data(withJSONObject: c).base64EncodedString().replacingOccurrences(of: "=", with: "").replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
    return AuthBundle(data: try JSONSerialization.data(withJSONObject: ["auth_mode": "chatgpt", "tokens": ["id_token": "e30.\(p).c2ln", "access_token": "fixture-access", "refresh_token": refresh, "account_id": "fixture"], "last_refresh": refreshed], options: .sortedKeys))
}
@main
struct MonitorTests {
    static func checkNetworkRecovery(home: URL, authFile: URL, a: AuthBundle, b: AuthBundle) async throws {
        var vault = Vault()
        try vault.put(a, fromNative: true)
        try vault.put(b)
        let target = try b.identity.id
        let source = try a.identity.id
        let requests = Counter(), unaffected = Counter()
        let now = Date()
        let end = now.addingTimeInterval(86400)
        let quota = Usage(plan: "pro", windows: [
            UsageWindow(label: "Codex", durationMinutes: 300, remaining: 50, reset: nil, ordinary: true)
        ], checkedAt: now)
        let monitor = Monitor(authURL: authFile, statusURL: home.appendingPathComponent("network.json"),
            load: { vault }, save: { _ in preconditionFailure("recovery wrote credentials") },
            read: { auth in
                if try auth.identity.id == source { await unaffected.increment(); return quota }
                await requests.increment()
                switch await requests.count {
                case 2: throw URLError(.networkConnectionLost)
                case 3: throw PotetoError.loginRequired
                default: return quota
                }
            }, details: { auth, value in
                var details = value
                if (try? auth.identity.id) == target { details.subscriptionExpiresAt = end }
                return details
            }, renew: { _ in preconditionFailure("recovery attempted token renewal") })
        _ = await monitor.refresh(force: true)
        let failed = await monitor.refresh(force: true)
        precondition(failed.accounts.first(where: { $0.id == target })?.subscriptionExpiresAt == end)
        precondition(failed.accounts.first(where: { $0.id == source })?.subscriptionExpiresAt == nil)
        let retry = await monitor.recover(.transient)
        let denied = retry.accounts.first(where: { $0.id == target })
        precondition(denied?.error == PotetoError.loginRequired.errorDescription && denied?.subscriptionExpiresAt == nil)
        _ = await monitor.recover(.reconnected)
        let attempted = await requests.count, other = await unaffected.count
        precondition(attempted == 3 && other == 2, "recovery repeated a rejected or healthy account")

        let reads = Counter()
        let billing = Monitor(authURL: authFile, statusURL: home.appendingPathComponent("billing.json"),
            load: { vault }, save: { _ in preconditionFailure("unexpected credential change") },
            read: { auth in
                if try auth.identity.id == target { return quota }
                await reads.increment()
                let n = await reads.count
                return Usage(plan: n == 4 ? "plus" : "pro", windows: quota.windows,
                             checkedAt: n == 6 ? end : now)
            }, details: { auth, value in
                guard (try? auth.identity.id) == source else { return value }
                var details = value
                switch await reads.count {
                case 1, 3, 5, 7: details.subscriptionExpiresAt = end
                case 2, 4, 6: details.subscriptionLookupFailed = true
                default: break
                }
                return details
            })
        for i in 1...8 {
            let result = await billing.refresh(force: true)
            let account = result.accounts.first(where: { $0.id == source })
            precondition(account?.error == nil && account?.usage?.ordinaryRemaining == 50)
            precondition(account?.subscriptionExpiresAt == ([1, 2, 3, 5, 7].contains(i) ? end : nil),
                         "cache only a compatible, unexpired date on a failed billing lookup")
            precondition(result.accounts.first(where: { $0.id == target })?.subscriptionExpiresAt == nil)
        }
        print("poteto: recovery respects login errors, account isolation, plan changes and billing expiry")
    }

    static func main() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("poteto-monitor-\(UUID().uuidString)")
        try PrivateFiles.directory(folder); defer { try? FileManager.default.removeItem(at: folder) }
        let authFile = folder.appendingPathComponent("auth.json"), status = folder.appendingPathComponent("status.json")
        let a = try bundle("a@example.invalid"), b = try bundle("b@example.invalid"), c = try bundle("c@example.invalid")
        let use = Usage(plan: "fixture", windows: [UsageWindow(label: "Codex", durationMinutes: 300, remaining: 60, reset: nil, ordinary: true)], checkedAt: Date())
        var initial = Vault(); try initial.put(a, fromNative: true); try initial.put(b)
        var checks = 0
        func check(_ value: Bool, _ message: String) { precondition(value, message); checks += 1 }
        func fileIs(_ bundle: AuthBundle) throws -> Bool { try PrivateFiles.read(authFile) == bundle.data }

        try PrivateFiles.write(a.data, to: authFile)
        try await checkNetworkRecovery(home: folder, authFile: authFile, a: a, b: b)
        let store = FakeVault(initial), gate = Gate(), count = Counter()
        let monitor = Monitor(authURL: authFile, statusURL: status, load: { store.value }, save: store.save,
                              read: { _ in await count.increment(); await gate.pause(); return use }, running: { false })
        let captured = await monitor.snapshot()
        check(captured.accounts.allSatisfy { $0.plan == "pro" && $0.subscriptionTitle == "Pro 200" }, "identity plan is available before the usage request completes")
        let switching = Task { try await monitor.switchAccount(b.identity.id) }
        await gate.wait()
        _ = await monitor.refresh(force: true)
        check(await count.count == 1, "refresh cannot interleave a switching credential preparation")
        await gate.release(); let switched = try await switching.value
        check(try fileIs(b), "isolated closed-account switch")
        check(switched.accounts.first(where: { $0.current })?.subscriptionTitle == "fixture", "usage plan takes priority in the monitor snapshot")
        let decoded = try JSONDecoder().decode(Snapshot.self, from: JSONEncoder().encode(switched))
        check(decoded.accounts.map(\.plan) == switched.accounts.map(\.plan), "status serialization retains the account plans without credentials")
        let sharedStateURL = folder.appendingPathComponent(".codex-global-state.json")
        let sharedState = Data("""
        {"electron-renderer-content-owner":"fixture-content-owner","local-projects":{"local-project":{"id":"local-project","name":"Fixture","rootPaths":["/synthetic/project"],"createdAt":1,"updatedAt":2,"chatGptBacking":{"projectId":"fixture-cloud"}}},"thread-project-assignments":{"fixture-thread":{"projectKind":"local","projectId":"local-project"}},"precision":1.2345678901234567890123456789}
        """.utf8)
        try sharedState.write(to: sharedStateURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: sharedStateURL.path)
        let sharedStore = FakeVault(initial)
        let sharedMonitor = Monitor(authURL: authFile, statusURL: status, load: { sharedStore.value }, save: sharedStore.save,
                                    read: { _ in use }, running: { false })
        let sharedSwitched = try await sharedMonitor.switchAccount(a.identity.id)
        check(try sharedSwitched.accounts.first(where: { $0.current })?.id == a.identity.id, "menu switch selects the destination with the native shared layout")
        check(try Data(contentsOf: sharedStateURL) == sharedState, "menu switch keeps native shared projects and precision byte for byte")
        try FileManager.default.removeItem(at: sharedStateURL)
        checks += try await checkChatReferenceSwitches(in: folder, accounts: [a, b, c], usage: use)

        try PrivateFiles.write(a.data, to: authFile)
        let updated = try bundle("a@example.invalid", refresh: "fixture-new-native", refreshed: "2026-10-11T01:00:00Z", subscriptionExpiry: "2030-03-17T17:46:40Z")
        let saveStore = FakeVault(initial)
        let billingReads = Counter()
        let currentBillingDate = Date(timeIntervalSince1970: 1_900_086_400)
        let billedUsage = Usage(plan: use.plan, windows: use.windows, checkedAt: use.checkedAt, subscriptionExpiresAt: currentBillingDate)
        let retryMonitor = Monitor(authURL: authFile, statusURL: status, load: { saveStore.value }, save: saveStore.save,
            read: { auth in
                guard try auth.identity.id == a.identity.id else { return use }
                await billingReads.increment()
                return await billingReads.count == 1 ? billedUsage : use
            }, running: { false })
        let beforeUpdate = await retryMonitor.snapshot(); saveStore.failures = 1
        check(beforeUpdate.accounts.first(where: { $0.current })?.subscriptionExpiresAt == nil,
              "missing native subscription expiry stays absent")
        try PrivateFiles.write(updated.data, to: authFile)
        let failed = await retryMonitor.snapshot()
        check(failed.error != nil, "failed capture is reported")
        check(saveStore.value.accounts[0].auth == a, "failed capture must not commit only in memory")
        let retried = await retryMonitor.snapshot()
        check(saveStore.value.accounts[0].auth == updated, "next capture retries Keychain save")
        check(retried.accounts.first(where: \.current)?.subscriptionExpiresAt == nil,
              "a fresh login may carry the previous plan date and cannot set the displayed expiry")
        let billingRefreshed = await retryMonitor.refresh(force: true)
        let current = billingRefreshed.accounts.first(where: \.current)
        check(try current?.id == a.identity.id && current?.subscriptionExpiresAt == currentBillingDate,
              "refresh displays the verified billing date for the current account")
        check(billingRefreshed.accounts.first(where: { !$0.current })?.subscriptionExpiresAt == nil,
              "verified billing dates do not cross accounts")
        let updatedStatus = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: status))
        check(updatedStatus.accounts.first(where: \.current)?.subscriptionExpiresAt == currentBillingDate,
              "persisted status includes the verified billing date")
        let withoutBilling = await retryMonitor.refresh(force: true)
        check(withoutBilling.accounts.first(where: \.current)?.subscriptionExpiresAt == nil &&
              withoutBilling.accounts.first(where: \.current)?.usage?.ordinaryRemaining == 60,
              "unavailable billing leaves the date unknown and usage available")

        try PrivateFiles.write(a.data, to: authFile)
        let rotated = try b.replacingTokens(["refresh_token": "fixture-rotated", "access_token": "fixture-new-access"])
        let rotateStore = FakeVault(initial)
        let rotateMonitor = Monitor(authURL: authFile, statusURL: status, load: { rotateStore.value }, save: rotateStore.save,
            read: { auth in if try auth.identity.id == b.identity.id && auth.token("refresh_token") != "fixture-rotated" { throw PotetoError.loginRequired }; return use },
            renew: { _ in rotateStore.failures = 2; return rotated }, running: { false })
        _ = await rotateMonitor.refresh(force: true)
        check(rotateStore.value.accounts[1].auth == b, "failed rotated token save is not falsely reported persisted")
        check(try fileIs(a), "background rotation does not write native auth")
        rotateStore.failures = 1
        do { try await rotateMonitor.prepareToQuit(); preconditionFailure("quit lost pending token") } catch { checks += 1 }
        rotateStore.failures = 0; try await rotateMonitor.prepareToQuit()
        check(rotateStore.value.accounts[1].auth == rotated, "quit flushes pending renewed credentials")

        let quitGate = Gate(), quitStore = FakeVault(initial)
        let quitMonitor = Monitor(authURL: authFile, statusURL: status, load: { quitStore.value }, save: quitStore.save,
            read: { auth in if try auth.identity.id == b.identity.id { await quitGate.pause() }; return use }, running: { false })
        let refresh = Task { await quitMonitor.refresh(force: true) }; await quitGate.wait()
        let quit = Task { try await quitMonitor.prepareToQuit() }
        await quitGate.release(); _ = await refresh.value; try await quit.value
        check(try fileIs(a), "quit drains network without changing native login")

        let raceGate = Gate(), raceStore = FakeVault(initial)
        let raceMonitor = Monitor(authURL: authFile, statusURL: status, load: { raceStore.value }, save: raceStore.save,
            read: { _ in await raceGate.pause(); return use }, running: { false })
        let raceSwitch = Task { try await raceMonitor.switchAccount(b.identity.id) }; await raceGate.wait()
        try PrivateFiles.write(c.data, to: authFile); await raceGate.release()
        do { _ = try await raceSwitch.value; preconditionFailure("late preparation overwrote a new native login") } catch { checks += 1 }
        check(try fileIs(c), "native login change during preparation is retained")

        try PrivateFiles.write(a.data, to: authFile)
        var single = Vault(); try single.put(a, fromNative: true)
        let throttleStore = FakeVault(single), throttleCount = Counter()
        let throttleMonitor = Monitor(authURL: authFile, statusURL: status,
            load: { throttleStore.value }, save: throttleStore.save,
            read: { _ in await throttleCount.increment(); return use }, running: { false })
        let firstRefresh = await throttleMonitor.refresh()
        check(await throttleCount.count == 1 && firstRefresh.accounts.first?.usage?.ordinaryRemaining == 60,
              "initial regular refresh reads and publishes quota")
        _ = await throttleMonitor.refresh()
        check(await throttleCount.count == 1, "regular refresh within the throttle window performs no new read")
        let forcedRefresh = await throttleMonitor.refresh(force: true)
        check(await throttleCount.count == 2 && !forcedRefresh.refreshing,
              "forced refresh bypasses the throttle window and finishes")
        check(try fileIs(a), "regular and forced quota reads preserve native auth")

        let forceStore = FakeVault(single), forceGate = Gate(), forceCount = Counter()
        let forceMonitor = Monitor(authURL: authFile, statusURL: status,
            load: { forceStore.value }, save: forceStore.save,
            read: { _ in await forceCount.increment(); await forceGate.pause(); return use }, running: { true })
        let inFlight = Task { await forceMonitor.refresh(force: true) }
        await forceGate.wait()
        let joined = await forceMonitor.refresh(force: true)
        let joinedAgain = await forceMonitor.refresh(force: true)
        check(await forceCount.count == 1 && joined.refreshing && joinedAgain.refreshing,
              "repeated forced refreshes share the active read without additional concurrency")
        await forceGate.release()
        let completed = await inFlight.value
        check(!completed.refreshing && completed.accounts.first?.usage?.ordinaryRemaining == 60,
              "quota refresh completes while the native app is running")
        check(try fileIs(a), "refresh while the native app runs never writes native auth")

        let recoveryStore = FakeVault(single), recoveryCount = Counter(), renewCount = Counter()
        let recoveryMonitor = Monitor(authURL: authFile, statusURL: status,
            load: { recoveryStore.value }, save: recoveryStore.save,
            read: { _ in
                await recoveryCount.increment()
                if await recoveryCount.count == 1 { throw PotetoError.loginRequired }
                return use
            }, renew: { auth in await renewCount.increment(); return auth }, running: { true })
        let failedRefresh = await recoveryMonitor.refresh(force: true)
        check(!failedRefresh.refreshing && failedRefresh.accounts.first?.error != nil,
              "a failed quota read reports its error and clears refreshing")
        check(await renewCount.count == 0, "manual refresh does not renew the native owner's token")
        let recovered = await recoveryMonitor.refresh(force: true)
        check(await recoveryCount.count == 2 && !recovered.refreshing && recovered.accounts.first?.error == nil &&
              recovered.accounts.first?.usage?.ordinaryRemaining == 60,
              "forced refresh after an error retries immediately and publishes recovered quota")
        check(try fileIs(a), "failed and recovered quota reads retain native credentials")
        print("poteto: manual refresh throttle/force/coalescing/native-running/recovery checks passed")

        var all = Vault()
        try all.put(b); try all.put(c); try all.put(a, fromNative: true)
        let probe = ReadProbe(), staged = SnapshotCollector(), detailsGate = Gate()
        let stagedCurrent = try a.identity.id
        let stagedStatus = folder.appendingPathComponent("staged.json")
        let stagedMonitor = Monitor(authURL: authFile, statusURL: stagedStatus, load: { all },
            save: { _ in preconditionFailure("read-only refresh wrote the vault") },
            read: { auth in
                await probe.begin(try auth.identity.id)
                await probe.finish()
                return use
            }, details: { auth, quota in
                await probe.begin("details")
                if (try? auth.identity.id) == stagedCurrent { await detailsGate.pause() }
                await probe.finish()
                var enriched = quota
                enriched.subscriptionExpiresAt = currentBillingDate
                return enriched
            }, running: { true })
        let updating = Task { await stagedMonitor.refresh(force: true) { await staged.append($0) } }
        await detailsGate.wait()
        let provisional = await staged.snapshots
        check(provisional.contains { $0.refreshing && $0.accounts.first?.current == true &&
              $0.accounts.first?.usage?.ordinaryRemaining == 60 && $0.accounts.first?.subscriptionExpiresAt == nil },
              "current quota appears while optional billing is still blocked")
        check(!FileManager.default.fileExists(atPath: stagedStatus.path), "ordinary partial results stay off disk")
        await detailsGate.release()
        let complete = await updating.value
        let order = await probe.order
        check(order.prefix(2).contains(stagedCurrent) && order.count == 6 && !order.prefix(3).contains("details"),
              "current account starts in the first wave, quotas before optional details")
        check(await probe.peak == 2, "at most two independent accounts are queried together")
        check(!complete.refreshing && complete.accounts.allSatisfy { $0.subscriptionExpiresAt == currentBillingDate },
              "optional dates arrive for all three accounts")
        let savedStatus = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: stagedStatus))
        check(savedStatus == complete, "the final status is complete and durable")
        check(complete.accounts.first?.isStale(at: use.checkedAt.addingTimeInterval(599)) == false &&
              complete.accounts.first?.isStale(at: use.checkedAt.addingTimeInterval(600)) == true,
              "a ten-minute old result is no longer presented as live")

        let observation = ActivationObservation(slot: .secondary, duration: 600, usedPercent: 0, unstarted: true,
                                                allUnused: true, sendAllowed: true, absoluteReset: nil, serverTime: nil)
        let full = Usage(plan: "fixture", windows: [UsageWindow(label: "Codex", durationMinutes: 10, remaining: 100, reset: nil, ordinary: true)], checkedAt: Date(), activation: observation)
        let progressGate = Gate(), progressSnapshots = SnapshotCollector()
        let progressMonitor = Monitor(authURL: authFile, statusURL: status, load: { FakeVault(single).value }, save: { _ in },
            read: { _ in full }, running: { false }, activationURL: folder.appendingPathComponent("progress-activation.json"),
            activate: { _, _ in await progressGate.pause(); return true })
        let progressRefresh = Task { await progressMonitor.refresh(force: true) { snapshot in await progressSnapshots.append(snapshot) } }
        await progressGate.wait()
        let delivered = await progressSnapshots.snapshots
        check(delivered.contains { $0.refreshing && $0.accounts.first?.usage?.ordinaryRemaining == 100 },
              "fresh full quota reaches progress callback before activation completes")
        let claimed = try ActivationLedger.load(folder.appendingPathComponent("progress-activation.json"))
        check(claimed.accounts[stagedCurrent]?.outcome == .claimed, "the durable claim precedes the activation call")
        await progressGate.release(); _ = await progressRefresh.value

        let activationCounter = Counter(), activationStore = FakeVault(single)
        let ledgerURL = folder.appendingPathComponent("test-activation.json")
        let activationMonitor = Monitor(authURL: authFile, statusURL: status, load: { activationStore.value }, save: activationStore.save,
            read: { _ in full }, running: { false }, activationURL: ledgerURL,
            activate: { auth, _ in
                precondition((try? auth.token("access_token")) == "fixture-access")
                await activationCounter.increment(); return true
            })
        _ = await activationMonitor.refresh(force: true)
        let firstLedger = try PrivateFiles.snapshot(ledgerURL)
        _ = await activationMonitor.refresh(force: true)
        check(try firstLedger != nil && PrivateFiles.snapshot(ledgerURL) == firstLedger,
              "an unchanged observation does not rewrite the ledger")
        check(await activationCounter.count == 1, "manual refresh does not repeat a claimed activation")
        check(try fileIs(a), "activation preserves native auth")
        let restartMonitor = Monitor(authURL: authFile, statusURL: status, load: { activationStore.value }, save: activationStore.save,
            read: { _ in full }, running: { false }, activationURL: ledgerURL,
            activate: { _, _ in await activationCounter.increment(); return true })
        _ = await restartMonitor.refresh(force: true)
        check(await activationCounter.count == 1, "restart retains the activation tombstone")
        try PrivateFiles.write(Data("invalid".utf8), to: ledgerURL)
        _ = await restartMonitor.refresh(force: true)
        check(await activationCounter.count == 1, "corrupt ledger fails closed")

        let rollingLedger = folder.appendingPathComponent("rolling.json")
        let sends = Counter(), reads = Counter()
        func rollingUsage(_ t: Double) -> Usage {
            let server = Date(timeIntervalSinceReferenceDate: t)
            let observed = ActivationObservation(slot: .secondary, duration: 600, usedPercent: 0, unstarted: true,
                allUnused: true, sendAllowed: true, absoluteReset: server.addingTimeInterval(600), serverTime: server)
            return Usage(plan: "fixture", windows: full.windows, checkedAt: server, activation: observed)
        }
        func independentRefresh(_ t: Double, fail: Bool = false) async -> Snapshot {
            let restarted = Monitor(authURL: authFile, statusURL: status, load: { activationStore.value }, save: activationStore.save,
                read: { _ in
                    if fail { throw PotetoError.network }
                    return rollingUsage(t)
                }, readback: { _ in
                    await reads.increment()
                    return rollingUsage(t + Double(await reads.count))
                }, running: { false }, activationURL: rollingLedger,
                activate: { _, _ in
                    let record = try? ActivationLedger.load(rollingLedger).accounts[stagedCurrent]
                    precondition(record?.outcome == .claimed)
                    await sends.increment()
                    return true
                })
            return await restarted.refresh(force: true)
        }
        _ = await independentRefresh(10)
        _ = await independentRefresh(20)
        check(await sends.count == 1, "the two immediate readbacks never trigger or consume a retry")
        _ = await independentRefresh(30, fail: true)
        _ = await independentRefresh(40)
        check(await sends.count == 1, "a failed read interrupts the rolling evidence")
        _ = await independentRefresh(50)
        check(await sends.count == 2, "two fresh advancing windows permit the one follow-up")
        _ = await independentRefresh(60)
        let waiting = await independentRefresh(70)
        check(await sends.count == 2, "relaunch and another pair of manual refreshes cannot exceed two")
        check(waiting.accounts.first?.activationNote?.contains("已补发") == true,
              "the persisted retry explains why the timer is still pending")
        check(try fileIs(a), "rolling retries leave the native login untouched")

        let visibleReset = Date(timeIntervalSince1970: 2_000_000_000)
        let resetObservation = ActivationObservation(slot: .secondary, duration: 600, usedPercent: 0, unstarted: false,
            allUnused: true, sendAllowed: true, absoluteReset: visibleReset, serverTime: nil)
        let resetUsage = Usage(plan: "fixture", windows: [UsageWindow(label: "Codex", durationMinutes: 10, remaining: 100,
            reset: visibleReset, ordinary: true)], checkedAt: Date(), activation: resetObservation)
        let resetLedger = folder.appendingPathComponent("visible-reset.json")
        let resetMonitor = Monitor(authURL: authFile, statusURL: status, load: { activationStore.value }, save: activationStore.save,
            read: { _ in full }, readback: { _ in resetUsage }, running: { false }, activationURL: resetLedger,
            activate: { _, _ in false })
        let resetSnapshot = await resetMonitor.refresh(force: true)
        let resetRecord = try ActivationLedger.load(resetLedger).accounts[a.identity.id]
        check(resetSnapshot.accounts.first?.usage?.ordinaryRemaining == 100 && resetSnapshot.accounts.first?.activationNote == nil &&
              resetRecord?.confirmed == nil && resetRecord?.outcome == .failed,
              "displayed official reset clears failure note without confirming a rearm")

        let failedActivationCount = Counter()
        let failedActivationMonitor = Monitor(authURL: authFile, statusURL: status, load: { activationStore.value }, save: activationStore.save,
            read: { _ in full }, running: { false }, activationURL: folder.appendingPathComponent("failed-activation.json"),
            activate: { _, _ in await failedActivationCount.increment(); return false })
        _ = await failedActivationMonitor.refresh(force: true)
        _ = await failedActivationMonitor.refresh(force: true)
        check(await failedActivationCount.count == 1, "a failed activation remains spent")
        let failedReadCount = Counter()
        let failedReadMonitor = Monitor(authURL: authFile, statusURL: status, load: { activationStore.value }, save: activationStore.save,
            read: { _ in throw PotetoError.network }, running: { false }, activationURL: folder.appendingPathComponent("failed-read.json"),
            activate: { _, _ in await failedReadCount.increment(); return true })
        _ = await failedReadMonitor.refresh(force: true)
        check(await failedReadCount.count == 0, "failed reads never activate")

        let blockedCounter = Counter()
        let blockedMonitor = Monitor(authURL: authFile, statusURL: status, load: { activationStore.value }, save: activationStore.save,
            read: { _ in full }, running: { false }, activationURL: folder.appendingPathComponent("missing-parent/activation.json"),
            activate: { _, _ in await blockedCounter.increment(); return true })
        let blocked = await blockedMonitor.refresh(force: true)
        check(await blockedCounter.count == 0 && blocked.accounts.first?.usage?.ordinaryRemaining == 100,
              "ledger write failure blocks the turn and retains quota")
        let quitCounter = Counter(), quitEntered = Counter()
        let activationQuitMonitor = Monitor(authURL: authFile, statusURL: status, load: { activationStore.value }, save: activationStore.save,
            read: { _ in full }, running: { false }, activationURL: folder.appendingPathComponent("quit-activation.json"),
            activate: { _, cancel in
                await quitEntered.increment()
                while !cancel.cancelled { try? await Task.sleep(for: .milliseconds(10)) }
                await quitCounter.increment(); return false
            })
        let activationRefresh = Task { await activationQuitMonitor.refresh(force: true) }
        while await quitEntered.count == 0 { await Task.yield() }
        _ = await activationQuitMonitor.refresh(force: true)
        try await activationQuitMonitor.prepareToQuit()
        _ = await activationRefresh.value
        let drained = await quitCounter.count, entered = await quitEntered.count
        check(drained == 1 && entered == 1, "quit cancels and drains the one coalesced activation")
        let readbackEntered = Counter()
        let quitReadbackMonitor = Monitor(authURL: authFile, statusURL: status, load: { activationStore.value }, save: activationStore.save,
            read: { _ in full }, readback: { _ in
                await readbackEntered.increment()
                try await Task.sleep(for: .seconds(30))
                return full
            }, running: { false }, activationURL: folder.appendingPathComponent("quit-readback.json"), activate: { _, _ in true })
        let readbackRefresh = Task { await quitReadbackMonitor.refresh(force: true) }
        while await readbackEntered.count == 0 { await Task.yield() }
        try await quitReadbackMonitor.prepareToQuit()
        _ = await readbackRefresh.value
        check(await readbackEntered.count == 1, "quit cancels an in-flight direct readback")
        let renewedCount = Counter()
        let renewalLedger = folder.appendingPathComponent("renewed-activation.json")
        let renewalStore = FakeVault(initial)
        let renewedMonitor = Monitor(authURL: authFile, statusURL: status, load: { renewalStore.value }, save: renewalStore.save,
            read: { auth in
                if try auth.identity.id == a.identity.id { return use }
                guard try auth.token("access_token") == "fixture-new-access" else { throw PotetoError.loginRequired }
                return full
            }, renew: { _ in rotated }, running: { false }, activationURL: renewalLedger,
            activate: { auth, _ in
                if (try? auth.token("access_token")) == "fixture-new-access" { await renewedCount.increment() }
                return true
            })
        _ = await renewedMonitor.refresh(force: true)
        let renewalActivations = await renewedCount.count, nativeUnchanged = try fileIs(a)
        check(renewalActivations == 1 && nativeUnchanged, "activation uses renewed non-current auth and leaves native auth alone")

        _ = try await renewedMonitor.forget(b.identity.id)
        _ = try await renewedMonitor.finishLogin(rotated)
        _ = await renewedMonitor.refresh(force: true)
        check(await renewedCount.count == 1, "forget and readd retains the cycle tombstone")
        let readbackCount = Counter(), initialCount = Counter(), boundary = Date(timeIntervalSince1970: 2_000_000_000)
        let boundaryLedger = folder.appendingPathComponent("boundary-activation.json")
        let resetCredit = ResetCredit(id: "credit", title: nil, expiresAt: boundary.addingTimeInterval(1000))
        let detailed = ResetAllowance(availableCount: 1, applicableCount: 1, credits: [resetCredit])
        let summary = ResetAllowance(availableCount: 1, applicableCount: 1, credits: nil)
        let fullWithDetails = Usage(plan: full.plan, windows: full.windows, checkedAt: full.checkedAt,
                                    resetAllowance: detailed, activation: observation, subscriptionExpiresAt: currentBillingDate)
        let readbackMonitor = Monitor(authURL: authFile, statusURL: status, load: { activationStore.value }, save: activationStore.save,
            read: { _ in await initialCount.increment(); return fullWithDetails }, readback: { _ in
                await readbackCount.increment()
                let index = await readbackCount.count
                let observed = ActivationObservation(slot: .secondary, duration: 600, usedPercent: 0, unstarted: false,
                    allUnused: false, sendAllowed: false, absoluteReset: boundary,
                    serverTime: Date(timeIntervalSince1970: 1_999_999_990 + Double(index)))
                return Usage(plan: "fixture", windows: full.windows, checkedAt: Date(), resetAllowance: summary, activation: observed)
            }, running: { false }, activationURL: boundaryLedger, activate: { _, _ in true })
        let readbackSnapshot = await readbackMonitor.refresh(force: true)
        let confirmed = try ActivationLedger.load(boundaryLedger).accounts[a.identity.id]?.confirmed
        let initialReads = await initialCount.count, directReads = await readbackCount.count
        check(initialReads == 1 && directReads == 2 && confirmed == boundary, "two direct reads confirm a fixed boundary even when sending is blocked")
        check(readbackSnapshot.accounts.first?.usage?.resetAllowance?.credits == [resetCredit], "direct readbacks retain compatible reset expiry details")
        check(readbackSnapshot.accounts.first?.subscriptionExpiresAt == currentBillingDate, "quota-only readbacks retain the verified billing date")

        let captureFailureURL = folder.appendingPathComponent("capture-failure.json")
        let captureFailureMonitor = Monitor(authURL: authFile, statusURL: captureFailureURL,
            load: { throw PotetoError.keychain(-25293) }, save: { _ in }, read: { _ in use }, running: { false })
        let captureFailure = await captureFailureMonitor.refresh(force: true)
        let captureFailureSaved = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: captureFailureURL))
        check(captureFailure.error != nil && captureFailureSaved.error == captureFailure.error && !captureFailureSaved.refreshing,
              "capture failure is visible in the persisted status instead of leaving stale quota")

        let fixture = "[desktop]\nappearanceTheme = \"light\"\nappearanceLightChromeTheme = {surface = \"#f3eee3\", ink = \"#2b2924\", accent = \"#d97857\"}\n[unrelated]\napi_key = \"fixture\"\n"
        let theme = DesktopTheme.parse(fixture, systemDark: true)
        check(theme != nil && abs(theme!.surface.redComponent - 243.0 / 255) < 0.00001, "actual Codex surface")
        check(theme != nil && abs(theme!.accent.greenComponent - 120.0 / 255) < 0.00001, "actual Codex accent")
        let nested = "[desktop]\nappearanceTheme = \"dark\"\n[desktop.appearanceDarkChromeTheme]\nsurface = \"#202020\"\nink = \"#eeeeee\"\naccent = \"#123456\"\n"
        check(DesktopTheme.parse(nested, systemDark: false)?.dark == true, "nested theme and dark mode")
        check(DesktopTheme.parse("[desktop]\nappearanceLightChromeTheme = {surface = \"unsafe\"}", systemDark: false) == nil, "unknown color config does not guess")
        let small = PanelBounds.fitting(width: 360, height: 480, settings: true, error: true)
        check(small.width <= 336 && small.maximumHeight <= 448 && small.listHeight + 306 <= small.maximumHeight, "panel fits visible screen in points, including settings/error")
        let normal = PanelBounds.fitting(width: 1440, height: 900)
        check(normal.width == 380 && normal.maximumHeight == 600 && normal.listHeight == 360, "stable native popover bounds")
        check(deadlineText(Date(timeIntervalSince1970: 1000), now: Date(timeIntervalSince1970: 940)).contains("1分钟后"), "reset deadline includes countdown")
        check(deadlineText(Date(timeIntervalSince1970: 1000), now: Date(timeIntervalSince1970: 1001)).contains("已到时间"), "past deadline is not a negative countdown")
        for request in [URLRequest(url: URL(string: "https://example.invalid/usage")!), {
            var r = URLRequest(url: OfficialHTTP.resetCredits); r.httpMethod = "POST"; return r
        }()] {
            do { _ = try await OfficialHTTP.request(request); preconditionFailure("read-only endpoint guard did not reject") }
            catch { checks += 1 }
        }
        let panelSource = try String(contentsOfFile: "Sources/Panel.swift", encoding: .utf8)
        check(!panelSource.contains("退出 ChatGPT/Codex 后可切换") && !panelSource.contains("关于 poteto"), "unrequested explanatory text removed")
        print("poteto: \(checks) lifecycle/concurrency/theme checks passed")
    }

    private static func checkChatReferenceSwitches(in folder: URL, accounts: [AuthBundle], usage: Usage) async throws -> Int {
        let profile = folder.appendingPathComponent("reference-profile")
        let support = folder.appendingPathComponent("reference-support")
        let sessions = profile.appendingPathComponent("sessions")
        for path in [profile, support, sessions] { try PrivateFiles.directory(path) }
        let auth = profile.appendingPathComponent("auth.json")
        let globalState = profile.appendingPathComponent(".codex-global-state.json")
        let dbPath = profile.appendingPathComponent("state_5.sqlite")
        let backup = support.appendingPathComponent("chat-references-before-update.json")
        let transcript = Data("{\"text\":\"existing history\"}\n".utf8)
        let threadIDs = (0...10).map { "00000000-0000-4000-8000-" + String(format: "%012lld", Int64($0)) }
        let keys = threadIDs.map { "thread-reference-capability:" + $0 }
        let hostMap = "\"thread-project-membership-host-ids\":{\"\(threadIDs[5])\":\"remote-host\"}"
        let emptyAccount = "\"electron-owner-atoms:c\":{\"local-document-identity\":{\"accountId\":\"c\",\"userId\":\"fixture-user\"}"
        let before = """
        {
          "electron-renderer-content-owner":"a",
          "electron-owner-atoms:a":{"\(keys[0])":true,"\(keys[2])":true,"\(keys[4])":true,"\(keys[5])":true,"\(keys[6])":true,"\(keys[7])":true, "unrelated":1.2345678901234567890123456789 },
          "electron-owner-atoms:b":{"\(keys[1])":true,"\(keys[2])":false},
          \(emptyAccount)},
          "electron-owner-atoms:signed-out":{},
          \(hostMap),
          "local-projects":{"retained":{}},"thread-project-assignments":{"retained":{}}
        }
        """
        let repaired = before
            .replacingOccurrences(of: "6789 },", with: "6789 ,\"\(keys[1])\":true,\"\(keys[3])\":true,\"\(keys[8])\":true,\"\(keys[10])\":true},")
            .replacingOccurrences(of: "\"\(keys[2])\":false},", with: "\"\(keys[2])\":false,\"\(keys[0])\":true,\"\(keys[3])\":true,\"\(keys[8])\":true,\"\(keys[10])\":true},")
            .replacingOccurrences(of: "\(emptyAccount)},",
                with: "\(emptyAccount),\"\(keys[0])\":true,\"\(keys[1])\":true,\"\(keys[2])\":true,\"\(keys[3])\":true,\"\(keys[8])\":true,\"\(keys[10])\":true},")
        let original = Data(before.utf8)
        let expected = Data(repaired.utf8)
        try PrivateFiles.write(original, to: globalState)
        do {
            var db: OpaquePointer?
            guard sqlite3_open(dbPath.path, &db) == SQLITE_OK else { throw PotetoError.privateFile }
            defer { sqlite3_close(db) }
            let schema = """
            CREATE TABLE threads(id TEXT PRIMARY KEY, rollout_path TEXT, archived INTEGER, originator TEXT,
                thread_source TEXT, model_provider TEXT, attached_thread_parent_id TEXT);
            CREATE TABLE thread_dynamic_tools(thread_id TEXT, name TEXT);
            INSERT INTO thread_dynamic_tools VALUES ('\(threadIDs[3])', 'read_thread'), ('\(threadIDs[8])', 'read_thread');
            """
            guard sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK else { throw PotetoError.projectState }
            for (index, id) in threadIDs.enumerated() {
                let file = sessions.appendingPathComponent("rollout-\(id).jsonl")
                if index == 9 || index == 10 {
                    let sourceID = index == 9 ? threadIDs[8] : id
                    let header = """
                    {"type":"session_meta","payload":{"id":"\(sourceID)","dynamic_tools":[{"type":"namespace","tools":[{"name":"read_thread"}]}]}}
                    """
                    try PrivateFiles.write(Data((header + "\n").utf8) + transcript, to: file)
                } else if index != 6 {
                    try PrivateFiles.write(transcript, to: index == 3 ? file.appendingPathExtension("zst") : file)
                }
                let archived = index == 4 ? 1 : 0
                let parent = index == 7 ? "'attached-parent'" : "NULL"
                let escapedPath = file.path.replacingOccurrences(of: "'", with: "''")
                let row = "INSERT INTO threads VALUES ('\(id)', '\(escapedPath)', \(archived), 'Codex Desktop', 'user', 'openai', \(parent))"
                guard sqlite3_exec(db, row, nil, nil, nil) == SQLITE_OK else { throw PotetoError.projectState }
            }
        }
        let chatFile = sessions.appendingPathComponent("rollout-\(threadIDs[0]).jsonl")
        let dbBytes = try Data(contentsOf: dbPath)

        var count = 0
        func verify(_ condition: Bool, _ message: String) { precondition(condition, message); count += 1 }
        let preview = try NativeChatReferences.check(profile: profile)
        verify(preview == .init(accounts: 3, chats: 6, missingRecords: 14), "native evidence can repair a known account with no surviving flags")
        do {
            try NativeChatReferences.apply(profile: profile, support: support, isRunning: { true })
            preconditionFailure("active desktop must prohibit any repair")
        } catch PotetoError.running { count += 1 }
        verify(try PrivateFiles.read(backup) == nil && PrivateFiles.read(globalState) == original, "active desktop writes no backup or state")
        var processChecks = 0
        do {
            try NativeChatReferences.apply(profile: profile, support: support) {
                processChecks += 1
                return processChecks == 3
            }
            preconditionFailure("desktop relaunch during staging must prohibit commit")
        } catch PotetoError.running { count += 1 }
        verify(try PrivateFiles.read(globalState) == original, "late process check preserves native state")

        var vault = Vault()
        for account in accounts { try vault.put(account) }
        try PrivateFiles.write(accounts[0].data, to: auth)
        let store = FakeVault(vault)
        let monitor = Monitor(authURL: auth, statusURL: support.appendingPathComponent("status.json"),
                              load: { store.value }, save: store.save, read: { _ in usage },
                              running: { false }, syncChatReferences: { true })
        for account in [accounts[1], accounts[2], accounts[0]] {
            let switched = try await monitor.switchAccount(account.identity.id)
            verify(try switched.accounts.count == 3 && switched.accounts.first(where: \.current)?.id == account.identity.id,
                   "original account-switch route selects the requested account")
            verify(try PrivateFiles.read(globalState) == expected, "switch restores only missing chat flags and leaves every other byte untouched")
            verify(try PrivateFiles.read(auth) == account.data, "reference repair does not alter the chosen account credentials")
        }
        verify(try PrivateFiles.read(backup) == original, "repeat switches preserve the rollback copy")
        verify(try NativeChatReferences.check(profile: profile)?.missingRecords == 0, "verified switches have no eligible missing flags")
        verify(try Data(contentsOf: dbPath) == dbBytes && Data(contentsOf: chatFile) == transcript, "index and chat content are byte-identical after all switches")

        let sqlite = profile.appendingPathComponent(".codex-global-state.sqlite")
        let sqliteBefore = try settingsRows(from: original)
        let sqliteExpected = try settingsRows(from: expected)
        try createSettings(at: sqlite, rows: sqliteBefore)
        let unknownSchema = try Data(contentsOf: sqlite)
        verify(try NativeChatReferences.check(profile: profile) == nil,
               "an unknown settings schema does not fall back to the stale JSON store")
        verify(try NativeChatReferences.apply(profile: profile, support: support, isRunning: { false }) == nil &&
               Data(contentsOf: sqlite) == unknownSchema && PrivateFiles.read(globalState) == expected,
               "an unknown settings schema is left unchanged")
        try confirmFixtureSettingsVersion(at: sqlite)
        let sqliteBytes = try Data(contentsOf: sqlite)
        verify(try NativeChatReferences.check(profile: profile) == preview,
               "the migrated settings database takes precedence over the already repaired JSON copy")
        do {
            try NativeChatReferences.apply(profile: profile, support: support, isRunning: { true })
            preconditionFailure("active desktop must prohibit SQLite repair")
        } catch PotetoError.running { count += 1 }
        verify(try Data(contentsOf: sqlite) == sqliteBytes, "the active desktop guard writes no settings")
        var sqliteProcessChecks = 0
        do {
            try NativeChatReferences.apply(profile: profile, support: support) {
                sqliteProcessChecks += 1
                return sqliteProcessChecks == 3
            }
            preconditionFailure("desktop relaunch during the SQLite repair must leave no partial flags")
        } catch PotetoError.running { count += 1 }
        verify(try readSettings(sqlite) == sqliteBefore, "native relaunch rolls back all pending inserts")

        let oldProjectSnapshot = Data("{\"electron-account-renderer-state-v2\":{}}".utf8)
        try PrivateFiles.write(oldProjectSnapshot, to: globalState)
        let migratedSwitch = try await monitor.switchAccount(accounts[1].identity.id)
        verify(try migratedSwitch.accounts.first(where: \.current)?.id == accounts[1].identity.id,
               "native shared project state keeps a stale legacy project snapshot from blocking a switch")
        verify(try readSettings(sqlite) == sqliteExpected, "switching inserts only missing native SQLite flags")
        verify(try NativeChatReferences.check(profile: profile)?.missingRecords == 0, "all three SQLite account scopes are repaired")
        let sqliteRepaired = try Data(contentsOf: sqlite)
        _ = try await monitor.switchAccount(accounts[2].identity.id)
        verify(try Data(contentsOf: sqlite) == sqliteRepaired && PrivateFiles.read(globalState) == oldProjectSnapshot,
               "repeat switching leaves both stores byte-identical")
        verify(try Data(contentsOf: dbPath) == dbBytes && Data(contentsOf: chatFile) == transcript,
               "SQLite repair preserves the thread index and transcript")
        return count
    }

    private static func settingsRows(from data: Data) throws -> [[String]] {
        guard let state = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PotetoError.projectState
        }
        func row(_ scope: String, _ key: String, _ value: Any) throws -> [String] {
            let json = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])
            return [scope, key, String(decoding: json, as: UTF8.self)]
        }
        var rows: [[String]] = []
        for (key, value) in state {
            if key.hasPrefix("electron-owner-atoms:"), let atoms = value as? [String: Any] {
                for (name, atom) in atoms { rows.append(try row(key, name, atom)) }
            } else {
                rows.append(try row("global", key, value))
            }
        }
        return rows.sorted { $0.lexicographicallyPrecedes($1) }
    }

    private static func createSettings(at url: URL, rows: [[String]]) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw PotetoError.privateFile }
        let schema = """
        CREATE TABLE settings (scope TEXT NOT NULL, key TEXT NOT NULL, value TEXT NOT NULL, PRIMARY KEY (scope,key)) WITHOUT ROWID;
        PRAGMA user_version=2;
        """
        guard sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK else { throw PotetoError.projectState }
        for row in rows {
            let values = row.map { "'" + $0.replacingOccurrences(of: "'", with: "''") + "'" }.joined(separator: ",")
            guard sqlite3_exec(db, "INSERT INTO settings VALUES (\(values))", nil, nil, nil) == SQLITE_OK else {
                throw PotetoError.changed
            }
        }
    }

    private static func confirmFixtureSettingsVersion(at url: URL) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              sqlite3_exec(db, "PRAGMA user_version=1", nil, nil, nil) == SQLITE_OK else {
            throw PotetoError.projectState
        }
    }

    private static func readSettings(_ url: URL) throws -> [[String]] {
        var db: OpaquePointer?, query: OpaquePointer?
        defer { sqlite3_close(db) }
        defer { sqlite3_finalize(query) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, "SELECT scope,key,value FROM settings ORDER BY scope,key", -1, &query, nil) == SQLITE_OK else {
            throw PotetoError.projectState
        }
        var rows: [[String]] = []
        var result = sqlite3_step(query)
        while result == SQLITE_ROW {
            rows.append((0...2).map { String(cString: sqlite3_column_text(query, Int32($0))) })
            result = sqlite3_step(query)
        }
        guard result == SQLITE_DONE else { throw PotetoError.changed }
        return rows
    }
}
