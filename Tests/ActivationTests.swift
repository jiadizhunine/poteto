import Foundation

@main
struct ActivationTests {
    static func tryValue(_ body: () throws -> Bool) -> Bool { (try? body()) == true }
    static func checkRollingTimers() throws {
        let week = 604800.0, month = 2592000.0
        func date(_ t: Double) -> Date { Date(timeIntervalSinceReferenceDate: t) }
        func sample(_ t: Double, _ duration: Double, allowed: Bool = true, full: Bool = true,
                    slot: ActivationObservation.Slot = .primary, end: Double? = nil) -> ActivationObservation {
            ActivationObservation(slot: slot, duration: duration, usedPercent: 0,
                unstarted: end == nil, allUnused: full, sendAllowed: allowed,
                absoluteReset: date(end ?? (t + duration)), serverTime: date(t))
        }
        func restart(_ value: ActivationLedger) throws -> ActivationLedger {
            try JSONDecoder().decode(ActivationLedger.self, from: JSONEncoder().encode(value))
        }
        // v1 records from before bounded retries. A reply did not necessarily start the timer.
        let legacy = """
        {"version":1,"accounts":{
          "first":{"slot":"primary_window","duration":604800,"attemptedAt":10,"outcome":"completed",
                   "cycleReset":{"previousDeadline":300000,"observedAt":8}},
          "second":{"slot":"primary_window","duration":604800,"attemptedAt":1,"outcome":"completed",
                    "confirmed":12,"pending":{"deadline":12,"observedAt":5}}
        }}
        """
        var ledger = try JSONDecoder().decode(ActivationLedger.self, from: Data(legacy.utf8))
        precondition(!ledger.observe(sample(20, week), id: "first", now: date(20)))
        precondition(!ledger.observe(sample(20, week), id: "first", now: date(500)))
        precondition(!ledger.observe(sample(20, month), id: "second", now: date(20)))
        ledger = try restart(ledger)
        precondition(ledger.observe(sample(320, week), id: "first", now: date(320)),
                     "two independent advancing resets after a legacy success permit one retry")
        precondition(ledger.observe(sample(320, month), id: "second", now: date(320)),
                     "a new 30-day window no longer gets stuck behind a 7-day record")
        ledger.accounts["second"]?.outcome = .completed
        ledger = try restart(ledger)
        precondition(!ledger.observe(sample(620, month), id: "second", now: date(620)))
        precondition(ledger.observe(sample(920, month), id: "second", now: date(920)))
        for t in stride(from: 1220.0, through: 7220, by: 300) {
            ledger = try restart(ledger)
            precondition(!ledger.observe(sample(t, week), id: "first", now: date(t)))
            precondition(!ledger.observe(sample(t, month), id: "second", now: date(t)))
        }
        // The service can round the same deadline up or down by a second between reads.
        for drift in [-1.0, 1.0] {
            var rounded = ledger
            let deadline = 7500 + week - 3
            precondition(!rounded.observe(sample(7500, week, end: deadline), id: "first", now: date(7500)))
            rounded = try restart(rounded)
            precondition(!rounded.observe(sample(7803, week, end: deadline + drift), id: "first", now: date(7803)))
            precondition(rounded.accounts["first"]?.confirmed == date(deadline + drift),
                         "a countdown that decreased by five minutes confirms despite rounding")
            precondition(rounded.observe(sample(8200, week), id: "first", now: date(8200)))
            for t in [8300.0, 8600.0] {
                precondition(!rounded.observe(sample(t, week, end: deadline + drift + 1), id: "first", now: date(t)))
            }
            precondition(rounded.accounts["first"]?.confirmed == nil,
                         "a rounded reading from the old window cannot reopen a spent cycle")
        }
        var moving = ledger
        for t in [7500.0, 7501.0, 7502.0, 7800.0] {
            precondition(!moving.observe(sample(t, week, end: t + week - 3), id: "first", now: date(t)))
        }
        precondition(moving.accounts["first"]?.confirmed == nil,
                     "a deadline advancing with the query clock is never fixed")
        precondition(!ledger.observe(sample(7300, month), id: "first", now: date(7300)))
        precondition(ledger.observe(sample(7400, month), id: "first", now: date(7400)))
        ledger.accounts["first"]?.outcome = .completed
        precondition(!ledger.observe(sample(7500, month), id: "first", now: date(7500)))
        precondition(ledger.observe(sample(7600, month), id: "first", now: date(7600)))
        // Neither slot changes nor a flip back to another exhausted window buy more sends.
        for (index, duration) in [month, week, month, week].enumerated() {
            for step in 0..<4 {
                let t = 8000.0 + Double(index * 10 + step)
                precondition(!ledger.observe(sample(t, duration, slot: .secondary), id: "first", now: date(t)))
            }
            ledger = try restart(ledger)
        }
        for t in [9000.0, 9300.0] {
            precondition(!ledger.observe(sample(t, week, end: 610000), id: "first", now: date(t)))
        }
        precondition(ledger.observe(sample(9600, week), id: "first", now: date(9600)),
                     "a real fixed timer and a subsequent early reset open the next cycle")
        ledger.accounts["first"]?.outcome = .completed
        precondition(!ledger.observe(sample(9900, week), id: "first", now: date(9900)))
        precondition(!ledger.observe(sample(10200, week, allowed: false), id: "first", now: date(10200)))
        precondition(!ledger.observe(sample(10500, week), id: "first", now: date(10500)))
        precondition(!ledger.observe(sample(10800, week, full: false), id: "first", now: date(10800)))
        precondition(!ledger.observe(sample(11100, week), id: "first", now: date(11100)))
        precondition(ledger.observe(sample(11400, week), id: "first", now: date(11400)))
    }
    static func main() throws {
        try checkRollingTimers()
        let identity = Identity(id: "id", email: "a@example.invalid", workspace: "workspace", plan: "pro")
        let base: [String: Any] = ["account_id": "workspace", "email": identity.email,
            "rate_limit": ["allowed": true, "limit_reached": false,
                "primary_window": ["used_percent": 0, "limit_window_seconds": 300, "reset_after_seconds": 300],
                "secondary_window": ["used_percent": 0, "limit_window_seconds": 600, "reset_after_seconds": 600]]]
        func parse(_ root: [String: Any], server: Date? = nil) throws -> Usage {
            try parseUsage(JSONSerialization.data(withJSONObject: root), for: identity, serverTime: server)
        }
        let candidate = try parse(base).activation!
        precondition(candidate.slot == .secondary && candidate.allUnused && candidate.unstarted)
        var group = base["rate_limit"] as! [String: Any]
        var altered = base
        group["primary_window"] = ["used_percent": 1, "limit_window_seconds": 300]
        altered["rate_limit"] = group
        precondition(tryValue { try parse(altered).activation?.allUnused == false })
        group["primary_window"] = ["used_percent": "bad", "limit_window_seconds": 300]
        altered["rate_limit"] = group
        precondition(tryValue { try parse(altered).activation == nil })
        group = base["rate_limit"] as! [String: Any]; group["limit_reached"] = 0
        altered["rate_limit"] = group
        precondition(tryValue { try parse(altered).activation?.sendAllowed == false })
        group = base["rate_limit"] as! [String: Any]; group["third_window"] = ["used_percent": 0, "limit_window_seconds": 700]
        altered["rate_limit"] = group
        precondition(tryValue { try parse(altered).activation == nil })
        group = base["rate_limit"] as! [String: Any]
        group["secondary_window"] = ["used_percent": 0.1, "limit_window_seconds": 600, "reset_after_seconds": 600]
        altered["rate_limit"] = group
        precondition(tryValue { try parse(altered).activation?.allUnused == false })
        group = base["rate_limit"] as! [String: Any]; group["allowed"] = false; group["limit_reached"] = true
        altered["rate_limit"] = group
        precondition(tryValue { try parse(altered).activation?.sendAllowed == false })
        for alias in ["windowDurationMins", "usedPercent", "remainingPercent", "resetsAt"] {
            group = base["rate_limit"] as! [String: Any]
            var window = group["secondary_window"] as! [String: Any]
            window[alias] = 999
            group["secondary_window"] = window; altered["rate_limit"] = group
            precondition(tryValue { try parse(altered).activation == nil })
        }
        let duplicate = "{\"account_id\":\"workspace\",\"email\":\"a@example.invalid\",\"rate_limit\":{\"allowed\":true,\"limit_reached\":false,\"primary_window\":{\"used_percent\":0,\"used_percent\":0,\"limit_window_seconds\":300,\"reset_after_seconds\":300}}}"
        precondition(tryValue { try parseUsage(Data(duplicate.utf8), for: identity).activation == nil })
        let time = Date(timeIntervalSince1970: 1000), end = Date(timeIntervalSince1970: 1600)
        func fixed(_ at: Date, _ deadline: Date = end) -> ActivationObservation {
            ActivationObservation(slot: .secondary, duration: 600, usedPercent: 0, unstarted: false, allUnused: true, sendAllowed: true, absoluteReset: deadline, serverTime: at)
        }
        var ledger = ActivationLedger()
        precondition(ledger.observe(candidate, id: identity.id, now: time))
        precondition(!ledger.observe(candidate, id: identity.id, now: time))
        let floating = ActivationObservation(slot: .secondary, duration: 600, usedPercent: 0, unstarted: true, allUnused: true, sendAllowed: true, absoluteReset: end, serverTime: time)
        let floatingLater = ActivationObservation(slot: .secondary, duration: 600, usedPercent: 0, unstarted: true, allUnused: true, sendAllowed: true, absoluteReset: end, serverTime: time.addingTimeInterval(1))
        precondition(!ledger.observe(floating, id: identity.id, now: time))
        precondition(!ledger.observe(floatingLater, id: identity.id, now: time))
        precondition(ledger.accounts[identity.id]?.pending == nil && ledger.accounts[identity.id]?.confirmed == nil)
        precondition(!ledger.observe(fixed(time), id: identity.id, now: time))
        precondition(!ledger.observe(fixed(time), id: identity.id, now: time))
        precondition(ledger.accounts[identity.id]?.confirmed == nil)
        let changed = ActivationObservation(slot: .primary, duration: 300, usedPercent: 0, unstarted: true, allUnused: true, sendAllowed: true, absoluteReset: nil, serverTime: end)
        precondition(!ledger.observe(changed, id: identity.id, now: end.addingTimeInterval(100000)))
        let noServer = ActivationObservation(slot: .secondary, duration: 600, usedPercent: 0, unstarted: true, allUnused: true, sendAllowed: true, absoluteReset: nil, serverTime: nil)
        precondition(!ledger.observe(noServer, id: identity.id, now: end.addingTimeInterval(100000)))
        precondition(!ledger.observe(fixed(time.addingTimeInterval(1)), id: identity.id, now: time))
        precondition(ledger.accounts[identity.id]?.confirmed == end)
        let earlyTime = time.addingTimeInterval(120)
        func unstarted(_ at: Date) -> ActivationObservation {
            ActivationObservation(slot: .secondary, duration: 600, usedPercent: 0, unstarted: true,
                                  allUnused: true, sendAllowed: true,
                                  absoluteReset: at.addingTimeInterval(600), serverTime: at)
        }
        var earlyLedger = ledger
        precondition(!earlyLedger.observe(unstarted(time.addingTimeInterval(1)), id: identity.id, now: earlyTime),
                     "an unstarted sample no newer than the last active sample does not rearm")
        precondition(earlyLedger.observe(unstarted(earlyTime), id: identity.id, now: earlyTime),
                     "a fresh full, unstarted window rearms before the old deadline")
        let after = ActivationObservation(slot: .secondary, duration: 600, usedPercent: 0, unstarted: true, allUnused: true, sendAllowed: true, absoluteReset: nil, serverTime: end)
        precondition(ledger.observe(after, id: identity.id, now: time))
        precondition(!ledger.observe(after, id: identity.id, now: time))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("poteto-activation-test-\(UUID().uuidString)")
        try PrivateFiles.directory(dir); defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("activation.json")
        try ledger.save(file)
        precondition(tryValue { try ActivationLedger.load(file).accounts[identity.id] != nil })
        try earlyLedger.save(file)
        earlyLedger = try ActivationLedger.load(file)
        precondition(!earlyLedger.observe(unstarted(earlyTime.addingTimeInterval(1)), id: identity.id, now: earlyTime),
                     "restarting and refreshing the same unstarted window does not send again")
        for offset in [2.0, 3.0] {
            precondition(!earlyLedger.observe(fixed(earlyTime.addingTimeInterval(offset)), id: identity.id, now: earlyTime))
        }
        precondition(!earlyLedger.observe(unstarted(earlyTime.addingTimeInterval(4)), id: identity.id, now: earlyTime),
                     "two stale reads of the replaced timer cannot rearm the same window")
        let nextEnd = earlyTime.addingTimeInterval(605)
        for offset in [5.0, 6.0] {
            precondition(!earlyLedger.observe(fixed(earlyTime.addingTimeInterval(offset), nextEnd), id: identity.id, now: earlyTime))
        }
        precondition(earlyLedger.observe(unstarted(earlyTime.addingTimeInterval(60)), id: identity.id, now: earlyTime),
                     "a new fixed timer rearms for the next full reset")
        try PrivateFiles.write(Data("{\"version\":2,\"accounts\":{}}".utf8), to: file)
        do { _ = try ActivationLedger.load(file); fatalError("unknown version accepted") } catch { }
        let claims: [String: Any] = ["email": identity.email, "https://api.openai.com/auth": ["chatgpt_account_id": "workspace", "chatgpt_plan_type": "pro"]]
        let payload = try JSONSerialization.data(withJSONObject: claims).base64EncodedString().replacingOccurrences(of: "=", with: "").replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        let auth = AuthBundle(data: try JSONSerialization.data(withJSONObject: ["tokens": ["id_token": "e30.\(payload).c2ln", "access_token": "fixture-access", "refresh_token": "must-not-leak", "account_id": "workspace"]]))
        let scratchMarker = dir.appendingPathComponent("scratch-path")
        let turnMarker = dir.appendingPathComponent("turn-marker")
        let originalFake = try String(contentsOfFile: "Tests/fake-activation.py", encoding: .utf8)
        let fake = originalFake.replacingOccurrences(of: "home = os.environ['CODEX_HOME']", with: "home = os.environ['CODEX_HOME']\nopen('\(scratchMarker.path)', 'w').write(home)")
            .replacingOccurrences(of: "turns += 1", with: "open('\(turnMarker.path)', 'w').write('turn')\n        turns += 1")
        func scratchRemoved() throws -> Bool {
            let path = try String(contentsOf: scratchMarker, encoding: .utf8)
            return !FileManager.default.fileExists(atPath: path)
        }
        let successFile = dir.appendingPathComponent("success")
        try fake.write(to: successFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: successFile.path)
        try NativeActivation.run(auth: auth, cancellation: ActivationCancellation(), executable: successFile.path, timeout: 5)
        precondition((try? scratchRemoved()) == true && FileManager.default.fileExists(atPath: turnMarker.path))
        func rejects(_ name: String, _ source: String, timeout: TimeInterval = 3, verifyScratch: Bool = false) throws {
            try? FileManager.default.removeItem(at: scratchMarker)
            try? FileManager.default.removeItem(at: turnMarker)
            let path = dir.appendingPathComponent(name)
            try source.write(to: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
            do {
                try NativeActivation.run(auth: auth, cancellation: ActivationCancellation(), executable: path.path, timeout: timeout)
                fatalError("fake transport accepted \(name)")
            } catch { }
            if verifyScratch {
                precondition((try? scratchRemoved()) == true, "scratch remained after \(name)")
                precondition(!FileManager.default.fileExists(atPath: turnMarker.path), "turn sent for \(name)")
            }
        }
        try rejects("wrong-identity", fake.replacingOccurrences(of: "'a@example.invalid'", with: "'wrong@example.invalid'"))
        try rejects("no-default", fake.replacingOccurrences(of: "'isDefault': True", with: "'isDefault': False"))
        let modelLine = "elif method == 'model/list': result = {'data': [{'isDefault': True, 'model': 'fixture-default', 'inputModalities': ['text'], 'supportedReasoningEfforts': [{'reasoningEffort': 'high'}, {'reasoningEffort': 'low'}]}], 'nextCursor': None}"
        for (name, value) in [("wrong-modalities", "'text'"), ("null-modalities", "None"), ("mixed-modalities", "['text', 1]")] {
            try rejects(name, fake.replacingOccurrences(of: "'inputModalities': ['text']", with: "'inputModalities': \(value)"), verifyScratch: true)
        }
        try rejects("duplicate-default", fake.replacingOccurrences(of: modelLine, with: "elif method == 'model/list': result = {'data': [{'isDefault': True}, {'isDefault': True}], 'nextCursor': None}"), verifyScratch: true)
        try rejects("pagination-loop", fake.replacingOccurrences(of: modelLine, with: "elif method == 'model/list': result = {'data': [], 'nextCursor': 'repeat'}"), verifyScratch: true)
        try rejects("pagination-overflow", fake.replacingOccurrences(of: modelLine, with: "elif method == 'model/list': result = {'data': [{'isDefault': False}] * 129, 'nextCursor': None}"), verifyScratch: true)
        try rejects("error-response", fake.replacingOccurrences(of: "print(json.dumps({'id': request['id'], 'result': result}), flush=True)", with: "print(json.dumps({'id': request['id'], 'error': {'code': -1, 'message': 'fixture'}}) if method == 'model/list' else json.dumps({'id': request['id'], 'result': result}), flush=True)"), verifyScratch: true)
        let missingModalities = dir.appendingPathComponent("missing-modalities")
        try fake.replacingOccurrences(of: "'inputModalities': ['text'], ", with: "").write(to: missingModalities, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: missingModalities.path)
        try NativeActivation.run(auth: auth, cancellation: ActivationCancellation(), executable: missingModalities.path, timeout: 5)
        precondition((try? scratchRemoved()) == true)
        try rejects("refresh-request", fake.replacingOccurrences(of: "if method == 'initialize': result = {'codexHome': home}", with: "if method == 'initialize': print(json.dumps({'id': 999, 'method': 'account/token/refresh', 'params': {}}), flush=True); result = {'codexHome': home}"))
        try rejects("tool-request", fake.replacingOccurrences(of: "if method == 'initialize': result = {'codexHome': home}", with: "if method == 'initialize': print(json.dumps({'id': 999, 'method': 'item/commandExecution/requestApproval', 'params': {}}), flush=True); result = {'codexHome': home}"))
        try rejects("eof", "#!/usr/bin/python3\nimport sys\nsys.stdin.readline()\n")
        try rejects("timeout", "#!/usr/bin/python3\nimport time\ntime.sleep(3)\n", timeout: 0.2)
        try rejects("oversize", "#!/usr/bin/python3\nimport sys\nsys.stdin.readline()\nprint('x' * 2100000, flush=True)\n")
        try rejects("closed-stdin", "#!/usr/bin/python3\nimport json, os, sys, time\nr = json.loads(sys.stdin.readline())\nsys.stdin.close()\nprint(json.dumps({'id': r['id'], 'result': {'codexHome': os.environ['CODEX_HOME']}}), flush=True)\ntime.sleep(3)\n")
        let preflightFile = dir.appendingPathComponent("preflight")
        try fake.replacingOccurrences(of: "turns += 1", with: "raise AssertionError('unexpected turn')").write(to: preflightFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: preflightFile.path)
        try NativeActivation.run(auth: auth, cancellation: ActivationCancellation(), executable: preflightFile.path, timeout: 5, preflight: true)
        let sleeper = dir.appendingPathComponent("sleeper")
        try "#!/usr/bin/python3\nimport time\ntime.sleep(10)\n".write(to: sleeper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sleeper.path)
        let cancellation = ActivationCancellation(), finished = DispatchGroup()
        finished.enter()
        DispatchQueue.global().async {
            defer { finished.leave() }
            do { try NativeActivation.run(auth: auth, cancellation: cancellation, executable: sleeper.path, timeout: 8); fatalError("cancelled child succeeded") }
            catch { }
        }
        Thread.sleep(forTimeInterval: 0.2); cancellation.cancel()
        precondition(finished.wait(timeout: .now() + 3) == .success, "native cancellation did not drain")
        print("poteto: activation eligibility, ledger, and fake native turn passed")
    }
}
