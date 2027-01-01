import Bridge
@testable import Engine
import Foundation
import Testing

private func codexRate(_ used: Any = 23, allowed: Any = true, credits: Any = NSNull()) -> Object {
    let weekly: Object = ["usedPercent": used, "windowDurationMins": 10080, "resetsAt": 2_000_000_000]
    let bucket: Object = ["planType": "pro", "limitId": "codex", "primary": weekly, "credits": credits]
    return ["accountId": "fixture", "ordinaryUsageAllowed": allowed, "rateLimitsByLimitId": ["codex": bucket]]
}

@Test func ordinaryCodexAllowanceIsNotInferredFromPercentage() throws {
    let usage = try Usage(codex: codexRate(), plan: "pro")
    #expect(usage.limits.map(\.title) == ["週"])
    #expect(usage.limits.map(\.remaining) == [77])
    #expect(usage.limits.first?.reset?.timeIntervalSince1970 == 2_000_000_000)
    try usage.requireNormal(.astra63)
    let unknown = try Usage(codex: codexRate(NSNull()), plan: "pro")
    #expect(unknown.limits.first?.remaining == nil)
    try unknown.requireNormal(.sol6)
    #expect(throws: Failure.self) { try usage.requireNormal(.haiku) }
    #expect(throws: Failure.self) { try Usage(codex: codexRate(100), plan: "pro").requireNormal(.astra63) }
    #expect(throws: Failure.self) { try Usage(codex: codexRate(0, allowed: 1), plan: "pro").requireNormal(.astra63) }
    #expect(throws: Failure.self) { try Usage(codex: codexRate(0, allowed: NSNull()), plan: "pro").requireNormal(.astra63) }
    #expect(throws: Failure.self) { try Usage(codex: codexRate(0, allowed: false), plan: "pro").requireNormal(.astra63) }
    #expect(throws: Failure.self) { try Usage(codex: codexRate(true), plan: "pro") }
    #expect(throws: Failure.self) { try Usage(codex: codexRate(101), plan: "pro") }
    #expect(throws: Failure.self) { try Usage(codex: codexRate(), plan: "plus") }
    for flags in [["hasCredits": true, "unlimited": false], ["unlimited": true], [:]] {
        let report = try Usage(codex: codexRate(credits: flags), plan: "pro")
        #expect(throws: Failure.self) { try report.requireNormal(.astra63) }
    }
    var rate = codexRate()
    rate["rateLimits"] = ["limitId": "codex", "planType": "pro", "primary": ["usedPercent": 0]]
    rate["rateLimitsByLimitId"] = ["other": ["limitId": "other"]]
    #expect(throws: Failure.self) { try Usage(codex: rate, plan: "pro") }
    rate["rateLimitsByLimitId"] = nil
    #expect(try Usage(codex: rate, plan: "pro").limits.first?.remaining == 100)
}

func codexLogin() throws -> Login {
    let account = ["type": "chatgpt", "email": "reviewer@example.invalid", "planType": "pro"]
    return try CodexServer.identity(["requiresOpenaiAuth": true, "userId": "owner", "account": account],
                                    rates: codexRate(), binary: "/test/codex")
}

@Test func onlyDedicatedChatGPTAccountCanRun() throws {
    let original = try codexLogin()
    for (type, plan) in [("apiKey", "pro"), ("chatgpt", "unknown"), ("chatgpt", "self_serve_business_usage_based")] {
        let account = ["type": type, "email": original.email, "planType": plan]
        #expect(throws: Failure.self) {
            try CodexServer.identity(["requiresOpenaiAuth": true, "account": account], rates: codexRate(), binary: original.binary)
        }
    }
    let account = ["type": "chatgpt", "email": original.email, "planType": "pro"]
    var info: Object = ["requiresOpenaiAuth": true, "account": account, "userId": "other"]
    #expect(try CodexServer.identity(info, rates: codexRate(), binary: original.binary) != original)
    info["workspaceRouting"] = ["chatgptAccountId": "other"]
    #expect(throws: Failure.self) { try CodexServer.identity(info, rates: codexRate(), binary: original.binary) }
}

@Test func separateCodexDirectoriesAndNoInheritedConfiguration() throws {
    let dir = try Paths(directory: "/private/tmp/" + UUID().uuidString)
    try dir.prepare()
    defer { try? FileManager.default.removeItem(atPath: dir.directory) }
    let paths = try CodexCLI.Paths(home: dir.directory, task: UUID().uuidString)
    #expect(paths.environment["CODEX_HOME"] == dir.directory + "/codex/profile")
    #expect(paths.environment["HOME"] == dir.directory + "/codex")
    #expect(Set(paths.environment.keys) == ["HOME", "CODEX_HOME", "TMPDIR", "PATH", "LANG"])
    #expect(CodexCLI.arguments.contains("chatgpt"))
    #expect(CodexCLI.arguments.contains("cli_auth_credentials_store=\"file\""))
    #expect(throws: Failure.self) { try CodexCLI.Paths(home: dir.directory, task: "../sibling") }
    #expect(throws: Failure.self) { try CodexCLI.Paths(home: dir.directory, task: UUID().uuidString, resume: true) }
    let file = paths.state + "/auth.json"
    try Data().write(to: URL(fileURLWithPath: file))
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file)
    #expect(throws: Failure.self) { try CodexCLI.Paths(home: dir.directory) }
    try FileManager.default.removeItem(atPath: file)
    try FileManager.default.createSymbolicLink(atPath: file, withDestinationPath: dir.database)
    #expect(throws: Failure.self) { try CodexCLI.Paths(home: dir.directory) }
}

// One local JSONL peer per process. Persist the synthetic history separately
// from the app's SQLite state, as a restarted App Server would.
struct CodexFixture: ReviewClient {
    let home: String
    func usage(_ registration: Registration) throws -> Usage {
        try Usage(codex: codexRate(FileManager.default.fileExists(atPath: home + "/empty") ? 100 : 0), plan: "pro")
    }

    func connect(_ review: Review, id: String, session: String, resume: Bool) throws -> Channel {
        let server = try open(id, resume)
        return try server.authorizedChannel(review, session: resume ? session : nil)
    }

    func open(_ id: String? = nil, _ resume: Bool = false) throws -> CodexServer {
        let paths = try CodexCLI.Paths(home: home, task: id, resume: resume)
        let script = #"""
        import sys, os, json, uuid
        from pathlib import Path
        profile = Path(os.environ["CODEX_HOME"])
        flag = lambda name: (profile.parent.parent / name).exists()
        def emit(**fields): print(json.dumps(fields),flush=True)
        def reply(**fields): emit(id=r["id"],result=fields)
        def note(method,**fields): emit(method=method,params=dict(threadId=sid,**fields))
        def item(data): note("item/completed",turnId=tid,item=data)
        def save(): Path("history").write_text(json.dumps([sid,history]))
        for line in sys.stdin:
            r=json.loads(line)
            p=r["params"]
            m=r["method"]
            if m=="initialize":
                assert p["capabilities"]["experimentalApi"]
                reply(codexHome=str(profile))
            elif m=="initialized": continue
            elif m=="account/login/start":
                assert p==dict(type="chatgpt")
                host="elsewhere.invalid" if flag("redirect") else "auth.openai.com"
                reply(type="chatgpt",loginId="fixture",authUrl="https://"+host+"/")
                if not flag("wait"):
                    emit(method="account/login/completed",params=dict(
                        loginId="different" if flag("other-login") else "fixture",success=not flag("denied")))
            elif m=="account/login/cancel":
                assert p==dict(loginId="fixture")
                break
            elif m=="account/read":
                reply(account=None if flag("expired") else dict(type="chatgpt",email="reviewer@example.invalid",planType="pro"),
                      userId="owner",requiresOpenaiAuth=True)
            elif m=="account/rateLimits/read":
                assert p["supportsLunaReserve"]==False
                reply(ordinaryUsageAllowed=not flag("revoked"),accountId="other" if flag("changed") else "fixture",
                      rateLimitsByLimitId=dict(codex=dict(limitId="codex",planType="pro",primary=dict(usedPercent=15))))
            elif m=="model/list":
                assert p["modelProvider"]=="openai" and not p["includeHidden"]
                reply(data=[dict(model="gpt-6.3-astra",hidden=flag("hidden"),supportedReasoningEfforts=[
                    dict(reasoningEffort="low" if flag("effort") else "medium")])])
            elif m in ("thread/start","thread/resume"):
                assert p["approvalPolicy"]=="never" and p["sandbox"]=="read-only" and p["cwd"]==os.getcwd()
                assert p["modelProvider"]=="openai" and p["model"]=="gpt-6.3-astra"
                assert p["config"]["model_reasoning_effort"]=="medium" and ("実装する" if flag("proposal") else "静的") in p["baseInstructions"]
                if m=="thread/start":
                    assert not p["ephemeral"] and not p["allowProviderModelFallback"] and p["environments"]==[]
                    assert not Path("history").exists()
                    sid,history=str(uuid.uuid4()),[]
                    save()
                else:
                    sid,history=json.loads(Path("history").read_text())
                    assert sid==p["threadId"] and "history" not in p and "path" not in p
                    if flag("tamper"): history[0]["items"][0]["content"][0]["text"]="different"
                    if flag("foreign"): sid=str(uuid.uuid4())
                status=dict(model=p["model"],modelProvider="openai",reasoningEffort="medium",cwd=p["cwd"])
                thread=dict(status,id=sid,sessionId=sid,environments=[],ephemeral=False,historyMode="legacy",
                            path=str(profile / "sessions" / ("rollout-"+sid+".jsonl")),turns=history)
                if flag("substitute"): status["model"]="gpt-5.5"
                reply(**status,thread=thread,approvalPolicy="never",serviceTier=None if flag("unknown-tier") else "default",
                      sandbox=dict(type="readOnly",networkAccess=False),instructionSources=[])
            elif m=="turn/interrupt":
                assert p["turnId"]==tid and p["threadId"]==sid
                history[-1]["status"]="interrupted"
                save()
                Path("paused").touch()
                reply()
            elif m in ("turn/start","turn/steer"):
                assert p["threadId"]==sid and p["clientUserMessageId"]==r["id"]
                if m=="turn/start":
                    assert p["environments"]==[] and p["model"]=="gpt-6.3-astra" and p["effort"]=="medium"
                    tid=str(uuid.uuid4())
                    history.append(dict(id=tid,items=[],status="inProgress"))
                    reply(turn=dict(id=tid,status="inProgress"))
                    note("turn/started",turn=dict(id=tid))
                else:
                    assert p["expectedTurnId"]==tid
                    if flag("late"):
                        emit(id=r["id"],error=dict(code=-32600,message="Turn ended"))
                        answer=dict(type="agentMessage",text="最初の回答 反映：#1",phase="final_answer",id="first")
                        item(answer)
                        history[-1]["items"].append(answer)
                        history[-1]["status"]="completed"
                        save()
                        note("turn/completed",turn=dict(id=tid,status="completed",items=[answer]))
                        continue
                    reply(turnId="wrong" if flag("wrong-turn") else tid)
                entry=dict(type="userMessage",clientId=r["id"],content=p["input"])
                history[-1]["items"].append(entry)
                save()
                item(entry)
                if flag("tool"):
                    emit(id=4,method="item/commandExecution/requestApproval",params=dict(threadId=sid,turnId=tid))
                    continue
                if flag("reroute"):
                    note("model/rerouted",turnId=tid)
                    continue
                if flag("lost"): sys.exit(1)
                if flag("hold") and m=="turn/start":
                    note("item/agentMessage/delta",turnId=tid,itemId="discard",delta="discard me")
                    continue
                num=p["input"][0]["text"].split("\n")[0].split("#")[-1]
                text="確認 reviewer@example.invalid 反映：#"+num
                if flag("proposal"):
                    assert p["input"][0]["text"].startswith("実装依頼")
                    text=(profile.parent.parent / "proposal").read_text()
                answer=dict(type="agentMessage",text=text,phase="final_answer",id="final")
                note("item/agentMessage/delta",turnId=tid,itemId="final",delta=text)
                item(dict(answer,id="intro",phase="commentary",text="checking"))
                item(answer)
                history[-1]["items"].append(answer)
                history[-1]["status"]="completed"
                save()
                note("turn/completed",turn=dict(id=tid,status="completed",items=[answer]))
            else: raise ValueError(m)
        """#
        let child = try Child("/usr/bin/python3", ["-I", "-B", "-u", "-c", script], at: paths.work,
                              environment: paths.environment)
        return try CodexServer(child: child, binary: "/test/codex", paths: paths)
    }
}

@Suite final class CodexTests {
    private let paths: Paths
    private let store: Store
    private let runner: Runner
    private var account: Registration

    init() throws {
        paths = try Paths(directory: "/private/tmp/" + UUID().uuidString)
        store = try Store(paths)
        runner = Runner(store: store, client: ClaudeFixture(home: paths.directory),
                        codex: CodexFixture(home: paths.directory), changed: {})
        account = Registration(login: try codexLogin(), model: .astra63, effort: "medium", root: nil)
        try store.configure(account, for: .codex)
    }

    deinit { try? FileManager.default.removeItem(atPath: paths.directory) }

    private func set(_ name: String, _ on: Bool = true) throws {
        let file = URL(fileURLWithPath: paths.directory + "/" + name)
        if on { try Data().write(to: file) } else { try FileManager.default.removeItem(at: file) }
    }

    private func job(_ key: String = "first", chat: String = "a") throws -> Job {
        let reply = store.respond(Call(thread: chat, tool: .create, arguments: ["key": key, "agent": "codex", "text": "設計案"]))
        try #require(!reply.isError)
        let id = try #require(JSONDecoder().decode([String: String].self, from: Data(reply.text.utf8))["id"])
        return try store.job(id)
    }

    private func wait(_ job: Job, in reopened: Store? = nil, _ done: (Job) -> Bool) throws -> Job {
        for _ in 0..<420 {
            let current = try (reopened ?? store).job(job.id)
            if done(current) { return current }
            usleep(15_000)
        }
        let current = try (reopened ?? store).job(job.id)
        Issue.record("Unexpected state \(current.status) \(current.review?.reason ?? "")")
        throw Failure.unknown
    }

    @Test func signInRequiresTheExpectedHostAndMatchingCompletion() throws {
        let fixture = CodexFixture(home: paths.directory)
        let valid = try CodexCLI.SignIn(fixture.open())
        #expect(valid.url.host == "auth.openai.com")
        try valid.finish()
        for flag in ["redirect", "other-login", "denied"] {
            try set(flag)
            #expect(throws: Failure.self) { try CodexCLI.SignIn(fixture.open()).finish() }
            try set(flag, false)
        }
        try set("wait")
        let flow = try CodexCLI.SignIn(fixture.open())
        flow.cancel()
        #expect(throws: Failure.self) { try flow.finish() }
        #expect(try store.entries().isEmpty)
    }

    @Test func expiredLoginKeepsThePendingReviewUntilApprovedAgain() throws {
        let first = try job()
        try runner.approve(first)
        let done = try wait(first) { $0.status == .completed }
        try set("expired")
        try runner.approve(done, message: "期限切れ後の確認")
        let held = try wait(first) { $0.status == .held }
        #expect(held.sessionID == done.sessionID && held.review?.pending?.number == 2)
        try set("expired", false)
        #expect(try store.job(held.id).status == .held)
        try runner.approve(held)
        let next = try wait(first) { $0.status == .completed }
        #expect(next.result?.hasSuffix("#2") == true && next.sessionID == done.sessionID)
    }

    @Test func steerIsCorrelatedAndOnlyOneFinalItemSurvives() throws {
        try set("hold")
        let first = try job()
        #expect(first.sessionID == nil && first.status == .approval)
        try runner.approve(first)
        let running = try wait(first) { $0.review?.turns.first?.delivery == .accepted }
        try runner.approve(running, message: "旧形式を確認")
        let done = try wait(first) { $0.status == .completed }
        #expect(done.sessionID != nil && done.sessionID == running.sessionID)
        #expect(done.review?.turns.map(\.delivery) == [.combined, .reflected])
        #expect(done.review?.turns.compactMap(\.answer) == ["確認 ［非表示］ 反映：#2"])
        let result = store.respond(Call(thread: "a", tool: .detail, arguments: ["id": first.id]))
        #expect(!result.isError && !result.text.contains("discard") && !result.text.contains("example.invalid"))
        #expect(!result.text.contains("checking") && !result.text.contains(paths.directory))
        try set("hold", false)
        let reopened = try Store(paths)
        let next = Runner(store: reopened, client: ClaudeFixture(home: paths.directory),
                          codex: CodexFixture(home: paths.directory), changed: {})
        try next.approve(reopened.job(done.id), message: "補足")
        let answer = try wait(done, in: reopened) { $0.status == .completed && $0.review?.turns.count == 3 }
        #expect(answer.sessionID == done.sessionID && answer.result?.hasSuffix("#3") == true)
        #expect(answer.review?.turns.compactMap(\.answer).count == 2)
    }

    @Test func rejectedLateSteerPreservesAnswerAndWaitsForApproval() throws {
        try set("hold")
        try set("late")
        let first = try job()
        try runner.approve(first)
        let accepted = try wait(first) { $0.review?.turns.first?.delivery == .accepted }
        try runner.approve(accepted, message: "完了直前の追記")
        let final = try wait(first) { $0.status == .completed }
        #expect(final.result == "最初の回答 反映：#1")
        #expect(final.review?.turns.map(\.delivery) == [.reflected, .pending])
        try set("hold", false)
        try set("late", false)
        try runner.approve(final)
        let next = try wait(first) { $0.status == .completed && $0.review?.pending == nil }
        #expect(next.sessionID == final.sessionID)
        #expect(next.review?.turns.map(\.delivery) == [.reflected, .reflected])
    }

    @Test func pauseInterruptsTheRightTurnAndResumesWithOriginalSettings() throws {
        try set("hold")
        let first = try job()
        try runner.approve(first)
        let running = try wait(first) { $0.review?.turns.first?.delivery == .accepted }
        try runner.stop(running, cancel: false)
        let marker = paths.directory + "/codex/work/" + running.id + "/paused"
        for _ in 0..<300 where !FileManager.default.fileExists(atPath: marker) { usleep(10_000) }
        try #require(FileManager.default.fileExists(atPath: marker))
        let paused = try store.job(running.id)
        #expect(paused.status == .paused && paused.review?.turns.first?.delivery == .unknown)
        account.model = .sol6
        try store.configure(account, for: .codex)
        try set("hold", false)
        try runner.approve(paused, message: Runner.continuation)
        let done = try wait(first) { $0.status == .completed }
        #expect(done.sessionID == running.sessionID && done.review?.registration.model == .astra63)
        #expect(try job("new").review?.registration.model == .sol6)
        try runner.stop(done, cancel: true)
        let cancelled = try store.job(first.id)
        #expect(cancelled.status == .cancelled && cancelled.result == done.result)
        #expect(throws: Failure.self) { try runner.approve(cancelled, message: "再開") }
    }

    @Test func twoChatsHaveIndependentWorkerThreads() throws {
        let a = try job(), b = try job(chat: "b")
        try runner.approve(a)
        try runner.approve(b)
        let first = try wait(a) { $0.status == .completed }
        let second = try wait(b) { $0.status == .completed }
        #expect(first.sessionID != second.sessionID)
        #expect(store.respond(Call(thread: "b", tool: .append,
                                   arguments: ["key": "append", "id": first.id, "text": "追加"])).isError)
        #expect(!store.respond(Call(thread: "a", tool: .read,
                                    arguments: ["id": first.id, "readVersion": first.currentReadVersion])).isError)
        #expect(try store.job(second.id).unread)
        try store.configure(nil, for: .codex)
        #expect(throws: Failure.self) { try runner.approve(first, message: "追加") }
    }

    @Test func failBeforeSendingOnLimitAccountOrModelMismatch() throws {
        for mode in ["empty", "revoked", "changed", "hidden", "effort", "substitute", "unknown-tier"] {
            try set(mode)
            let first = try job(mode)
            try runner.approve(first)
            let held = try wait(first) { $0.status == .held }
            #expect(held.sessionID == nil && held.review?.pending?.number == 1)
            try set(mode, false)
            #expect(try store.job(first.id).status == .held)
        }
        let original = try job("empty")
        try runner.approve(original)
        #expect(try wait(original) { $0.status == .completed }.result != nil)
    }

    @Test func noReplacementChatForMissingOrForeignHistory() throws {
        let first = try job()
        try runner.approve(first)
        let done = try wait(first) { $0.status == .completed }
        for mode in ["foreign", "tamper", "missing"] {
            if mode == "missing" {
                try FileManager.default.removeItem(atPath: paths.directory + "/codex/work/" + first.id + "/history")
            } else { try set(mode) }
            let old = try store.job(done.id)
            try runner.approve(old, message: old.review?.pending == nil ? "追加" : nil)
            let held = try wait(first) { $0.status == .held }
            #expect(held.sessionID == done.sessionID && held.review?.pending?.number == 2)
            #expect(held.result == done.result)
            if mode != "missing" { try set(mode, false) }
        }
    }

    @Test func unsafeEventsAndLostResponsesAreNotRetried() throws {
        for mode in ["tool", "reroute", "lost"] {
            try set(mode)
            let first = try job(mode)
            try runner.approve(first)
            let held = try wait(first) { $0.status == .held }
            #expect(held.review?.turns.map(\.delivery) == [.unknown] && held.result == nil)
            try set(mode, false)
            #expect(try job(mode).status == .held)
        }
        try set("hold")
        try set("wrong-turn")
        let first = try job("steer")
        try runner.approve(first)
        let running = try wait(first) { $0.review?.turns.first?.delivery == .accepted }
        try runner.approve(running, message: "別の観点")
        let held = try wait(first) { $0.status == .held }
        #expect(held.review?.turns.map(\.delivery) == [.unknown, .unknown] && held.result == nil)
    }
}
