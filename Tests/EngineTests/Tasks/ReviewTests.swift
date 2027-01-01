import Bridge
@testable import Engine
import Foundation
import Testing

private let login = Login(binary: "/test/claude", email: "review@example.invalid",
                          organization: "test-org", plan: "pro")

private func quota(_ percent: Double? = 12, extra: Bool? = false) throws -> Usage {
    var row: Object = ["kind": "session", "severity": "normal"]
    row["percent"] = percent
    var rate: Object = ["limits": [row]]
    if let extra { rate["extra_usage"] = ["is_enabled": extra] }
    return try Usage(report: ["rate_limits": rate])
}

// Local stand-in for the CLI. It performs the control handshake and uses a real pipe.
struct ClaudeFixture: ReviewClient {
    let home: String

    func usage(_ registration: Registration) throws -> Usage {
        if FileManager.default.fileExists(atPath: home + "/failure") {
            throw Failure("照合失敗 " + registration.login.email + " " + home)
        }
        if FileManager.default.fileExists(atPath: home + "/limit") { throw Failure("上限") }
        return try quota()
    }

    func connect(_ review: Review, id: String, session: String, resume: Bool) throws -> Channel {
        let script = #"""
        import sys,json,time,os
        session,model,effort,mode=sys.argv[1:]
        def send(**d): print(json.dumps(d),flush=True)
        def event(kind,**d): send(type=kind,session_id=session,**d)
        if mode != "--resume": event("system",subtype="ui_invalidate")
        for line in sys.stdin:
            m=json.loads(line)
            if m["type"]=="control_request":
                if m["request"]["subtype"]=="initialize":
                    r=dict(claude_code_version="2.1.354",current_permission_mode="dontAsk",
                           stored_login_organization_uuid="test-org",
                           account=dict(apiProvider="firstParty",email="review@example.invalid"))
                else:
                    r=dict(served_settings_state="ok",effective=dict(disableAllHooks=True,autoMemoryEnabled=False,
                        permissions=dict(deny=["mcp__*"])),applied=dict(model=model,effort=effort,apiProvider="firstParty"))
                    if os.path.exists("unsafe"): r['effective']['env']={}
                    if os.path.exists("fallback"): r["effective"]["fallbackModel"]=["sonnet"]
                    if os.path.exists("alias"): r["applied"]["model"]="opus"
                    if os.path.exists("older"): r["applied"]["model"]="claude-opus-5-5"
                    if os.path.exists("capped"): r["applied"]["effort"]="low"
                send(type="control_response",response=dict(request_id=m["request_id"],subtype="success",response=r))
                continue
            with open("calls","a") as f: f.write(mode+" "+session+" "+model+" "+effort+"\n")
            text=m["message"]["content"]
            if "wrong" in text: session="wrong"
            event("system",subtype="init",tools=[],mcp_servers=[],model=model,permissionMode="dontAsk",
                  served_by_anthropic=True,apiKeySource="none")
            event("user",isReplay=True,uuid=m["uuid"])
            event("stream_event",delta="partial")
            reported="claude-opus-5-5" if "switched" in text else model
            event("assistant",message=dict(model=reported,content="not final"))
            if "disconnect" in text: break
            if "wait" in text:
                while not os.path.exists("go"): time.sleep(.01)
            event("rate_limit_event",rate_limit_info=dict(rateLimitType="five_hour",resetsAt=12345,
                  status="rejected" if "rejected" in text else "allowed",isUsingOverage="overage" in text))
            answer="質問：対象は？" if "ask" in text else "助言\n反映："+text.splitlines()[0].split()[-1]
            if "echo" in text: answer="静的確認 Review@Example.invalid "+os.getcwd()+" /test/claude test-org @MainActor"
            if "unsafe-output" in text: answer="xai-"+"0"*24
            if text.startswith("実装依頼") and os.path.exists("proposal"):
                with open("proposal",encoding="utf-8") as f: answer=f.read()
            billing="claude-sonnet-5-5" if "different usage" in text else model
            event("result",subtype="success",is_error=False,result=answer,modelUsage={billing:{}})
        """#
        let account = review.registration
        let child = try Child("/usr/bin/python3", ["-I", "-B", "-u", "-c", script, session, account.model.rawValue,
                             account.effort, resume ? "--resume" : "--session-id"], at: home,
                              environment: ["HOME": home, "PATH": "/usr/bin:/bin"])
        let connection = Channel(child: child, session: session, registration: account)
        let history: VerifiedSession?
        if resume {
            let directory = home + "/review-" + id
            let url = try writeHistory(home: home, session: session, directory: directory, review: review)
            defer { try? FileManager.default.removeItem(at: url) }
            history = try VerifiedSession(review, session: session, directory: directory, projects: home)
        } else { history = nil }
        try connection.initialize(history: history)
        return connection
    }
}

private func writeHistory(home: String, session: String, directory: String, review: Review,
                          org: String = "test-org", alter: String = "") throws -> URL {
    let slug = directory.replacingOccurrences(of: "[^A-Za-z0-9]", with: "-", options: .regularExpression)
    let folder = URL(fileURLWithPath: home + "/" + slug)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appendingPathComponent(session + ".jsonl")
    var rows: [Object] = [["type": "session-owner", "sessionId": session, "organizationUuid": org]]
    for turn in review.turns where turn.delivery != .pending {
        rows.append(["type": "user", "sessionId": session, "cwd": directory, "uuid": turn.id.uuidString,
                     "message": ["role": "user", "content": turn.prompt + alter]])
    }
    var data = Data()
    for row in rows {
        data.append(try JSONSerialization.data(withJSONObject: row))
        data.append(10)
    }
    try data.write(to: file)
    return file
}

final class ReviewTests {
    private let paths: Paths
    private let store: Store
    private let runner: Runner
    private var account = Registration(login: login, model: .haiku, effort: "low", root: nil)

    init() throws {
        paths = try Paths(directory: "/private/tmp/" + UUID().uuidString)
        store = try Store(paths)
        runner = Runner(store: store, client: ClaudeFixture(home: paths.directory), changed: {})
    }

    deinit { try? FileManager.default.removeItem(atPath: paths.directory) }

    private func touch(_ path: String) throws {
        try Data().write(to: URL(fileURLWithPath: paths.directory + "/" + path))
    }

    private var calls: [String] {
        ((try? String(contentsOfFile: paths.directory + "/calls", encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }

    private func send(_ args: [String: String], _ tool: Tool = .create, thread: String = "A") -> Reply {
        store.respond(Call(thread: thread, tool: tool, arguments: args))
    }

    private func create(_ text: String, key: String = "a") throws -> Job {
        try store.configure(account)
        let reply = send(["agent": "claude", "key": key, "text": text])
        try #require(!reply.isError)
        return try store.job(#require(store.entries().first).id)
    }

    private func wait(_ job: Job, _ condition: (Job) -> Bool) throws -> Job {
        for _ in 0..<300 {
            let latest = try store.job(job.id)
            if condition(latest) { return latest }
            usleep(15_000)
        }
        let latest = try store.job(job.id)
        throw Failure("時間切れ \(calls.count) \(latest.review?.turns.map(\.delivery) ?? []) \(latest.status.rawValue) \(latest.review?.reason ?? "")")
    }

    @Test(arguments: ["overage", "rejected", "allowed"], [true, false])
    func rateLimitDuringGeneration(_ mode: String, _ clearCache: Bool) throws {
        let job = try create("wait " + mode)
        try runner.approve(job)
        _ = try wait(job) { $0.review?.turns.first?.delivery == .accepted }
        #expect(runner.report(account.id) != nil)
        if clearCache {
            try touch("failure")
            #expect(throws: Failure.self) { _ = try runner.refresh(account) }
            #expect(runner.report(account.id) == nil)
        }
        try touch("go")
        _ = try wait(job) { $0.status == .held || $0.status == .completed }
        let saved = try Store(paths).job(job.id)
        #expect((runner.report(account.id) == nil) == clearCache)
        if mode == "allowed" {
            #expect(saved.status == .completed && saved.review?.turns.first?.answer != nil)
            if !clearCache {
                #expect(runner.report(account.id)?.limits.first?.reset == Date(timeIntervalSince1970: 12345))
            }
        } else {
            #expect(saved.status == .held && saved.result == nil)
            #expect(saved.review?.turns.first?.answer == nil && saved.review?.turns.first?.delivery == .unknown)
            #expect(saved.review?.reason?.contains("上限通知") == true)
            #expect(!send(["id": job.id], .detail).text.contains(#""answer""#))
            #expect(send([:], .agents).text.contains("利用可否を確認できません"))
        }
    }

    @Test func transcriptBindsSessionToKnownTurns() throws {
        let home = paths.directory
        let session = UUID().uuidString.lowercased()
        let directory = home + "/review-" + UUID().uuidString
        var review = Review(account)
        review.sessionConfirmed = true
        try review.add("initial", [])
        review.turns[0].delivery = .answered
        review.turns[0].answer = "done"
        func verify() throws {
            _ = try VerifiedSession(review, session: session, directory: directory, projects: home)
        }
        #expect(throws: Failure.self) { try verify() }
        let file = try writeHistory(home: home, session: session, directory: directory, review: review)
        try verify()
        _ = try writeHistory(home: home, session: session, directory: directory, review: review, org: "other")
        #expect(throws: Failure.self) { try verify() }
        _ = try writeHistory(home: home, session: session, directory: directory, review: review, alter: "changed")
        #expect(throws: Failure.self) { try verify() }
        var other = Review(account)
        try other.add("initial", [])
        other.turns[0].delivery = .answered
        _ = try writeHistory(home: home, session: session, directory: directory, review: other)
        #expect(throws: Failure.self) { try verify() }
        _ = try writeHistory(home: home, session: session, directory: directory, review: review)
        let moved = file.appendingPathExtension("backup")
        try FileManager.default.moveItem(at: file, to: moved)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: moved)
        #expect(throws: Failure.self) { try verify() }
    }

    @Test func recognizableCredentialsInRepliesAreNotStored() throws {
        let job = try create("unsafe-output")
        try runner.approve(job)
        let done = try wait(job) { $0.status == .held || $0.status == .completed }
        #expect(done.status == .held)
        let saved = try Store(paths).job(job.id)
        #expect(saved.result == nil && saved.review?.turns.first?.answer == nil)
        #expect(!send(["id": job.id], .detail).text.contains("xai-"))
    }

    @Test func preexistingUnsafeRequestIsRejectedBeforeConnecting() throws {
        let job = try create("確認")
        try store.update(job.id) { _, review, _ in
            review.turns[0].text = "ya29." + String(repeating: "0", count: 24)
        }
        let restored = try store.job(job.id)
        #expect(throws: Failure.self) { try runner.approve(restored) }
        #expect(calls.isEmpty && runner.report(account.id) == nil)
    }

    @Test func answerPrivacyBeforePersistenceAndMCP() throws {
        let job = try create("echo")
        try runner.approve(job)
        _ = try wait(job) { $0.status == .completed }
        let restored = try Store(paths).job(job.id)
        for value in [restored.result ?? "", restored.review?.turns.first?.answer ?? "",
                      send(["id": job.id], .detail).text] {
            #expect(value.contains("静的確認"))
            #expect(value.contains("@MainActor"))
            #expect(value.contains("［非表示］"))
            #expect(!value.localizedCaseInsensitiveContains(login.email))
            #expect(!value.contains(login.binary))
            #expect(!value.contains(login.organization))
            #expect(!value.contains(paths.directory))
        }
    }

    @Test func holdReasonIsRedacted() throws {
        let job = try create("保留")
        try touch("failure")
        try runner.approve(job)
        let held = try wait(job) { $0.status == .held }
        #expect(held.review?.reason?.contains("照合失敗 ［非表示］ ［非表示］") == true)
        let text = send(["id": job.id], .detail).text
        #expect(!text.contains(login.email))
        #expect(!text.contains(paths.directory))
        #expect(calls.isEmpty)
    }

    @Test func registeredAgentsArePrivateAndReadOnly() throws {
        #expect(send([:], .agents, thread: "").isError)
        #expect(send(["threadId": "A"], .agents).isError)
        #expect(send([:], .agents).text == #"{"agents":[]}"#)
        try store.configure(account)
        let reply = send([:], .agents).text
        #expect(reply.contains("claude-haiku-5-5"))
        #expect(reply.contains("low"))
        #expect(reply.contains("未確認"))
        #expect(!reply.contains(login.email))
        #expect(!reply.contains(login.binary))
        #expect(!reply.contains(login.organization))
        _ = try runner.refresh(account)
        #expect(send([:], .agents).text.contains("通常枠を確認済み"))
        #expect(!send([:], .agents).text.contains("88"))
        #expect(try store.entries().isEmpty)
        #expect(calls.isEmpty)
        try store.configure(nil)
        #expect(send([:], .agents).text == #"{"agents":[]}"#)
    }

    @Test func registrationApprovalIsolationAndReplay() throws {
        let args = ["agent": "claude", "text": "設計", "key": "a"]
        #expect(try store.account() == nil)
        #expect(send(args).isError)
        let job = try create("設計")
        #expect(job.status == .approval)
        #expect(job.sessionID == nil)
        #expect(try store.nextWake() == nil)
        #expect(send(args).text.contains(job.id))
        #expect(send(["id": job.id], .finish).isError)
        for key in ["approved", "session_id", "account", "model", "root", "seconds"] {
            var other = args
            other["key"] = "new"
            other[key] = "true"
            #expect(send(other).isError)
        }
        let note = ["id": job.id, "key": "extra", "text": "追記"]
        for thread in ["B", "fork", ""] {
            #expect(send(note, .append, thread: thread).isError)
            #expect(send(["id": job.id], .detail, thread: thread).isError)
            #expect(send(["id": job.id], .read, thread: thread).isError)
        }
        #expect(send(note, .append).text == send(note, .append).text)
        #expect(try store.job(job.id).messages.count == 2)
        #expect(calls.isEmpty)
        try runner.approve(job)
        #expect(throws: Failure.self) { try runner.approve(job) }
        let result = try wait(job) { $0.status == .completed }
        #expect(result.review?.pending?.text == "追記")
        #expect(calls.count == 1)
        let detail = send(["id": job.id], .detail).text
        #expect(detail.contains("助言"))
        #expect(!detail.contains(login.email))
        #expect(!detail.contains("partial"))
        #expect(!detail.contains("not final"))
        #expect(!send(["id": job.id, "readVersion": result.currentReadVersion], .read).isError)
        #expect(try !store.job(job.id).unread)
        try runner.stop(result, cancel: true)
        #expect(try store.job(job.id).result == result.result)
        #expect(try store.job(job.id).review?.pending == nil)
        #expect(try store.job(job.id).messages.last == "")
        #expect(throws: Failure.self) { try runner.approve(result) }
    }

    @Test func usageAndBilling() throws {
        try quota(nil).requireNormal(.haiku)
        #expect(try quota(nil).limits.first?.remaining == nil)
        #expect(try quota(100).limits.first?.remaining == 0)
        #expect(throws: Failure.self) { try quota(100).requireNormal(.haiku) }
        #expect(throws: Failure.self) { try quota(extra: true).requireNormal(.haiku) }
        #expect(throws: Failure.self) { try quota(extra: nil).requireNormal(.haiku) }
        #expect(throws: Failure.self) { try Usage(report: [:]).requireNormal(.haiku) }
        #expect(throws: Failure.self) { try quota(101).requireNormal(.haiku) }
        #expect(throws: Failure.self) { try Usage(report: ["rate_limits": ["limits": [], "extra_usage": ["is_enabled": false]]]).requireNormal(.haiku) }
        let environment = ClaudeCLI.environment
        #expect(!environment.keys.contains(where: { $0.hasPrefix("ANTHROPIC") || $0.contains("PROXY") }))
        #expect(environment["CLAUDE_CODE_DISABLE_ATTACHMENTS"] == "1")
        #expect(environment["CLAUDE_CODE_DISABLE_FILE_MENTIONS"] == "1")
        #expect(environment["CLAUDE_CODE_DISABLE_MODEL_ACCESS_FALLBACK"] == "1")
        #expect(environment["CLAUDE_CODE_DISABLE_REFUSAL_FALLBACK"] == "1")
        let args = ClaudeCLI.arguments(Review(account), session: "test", resume: true)
        #expect(args.suffix(2) == ["--resume", "test"])
        for flag in ["--safe-mode", "--restricted", "--strict-mcp-config", "--disable-slash-commands", "--effort"] {
            #expect(args.contains(flag))
        }
        #expect(args[try #require(args.firstIndex(of: "--tools")) + 1] == "")
        #expect(!args.contains("--fallback-model"))
        account.model = .legacy
        #expect(throws: Failure.self) { try store.configure(account) }
    }

    @Test func explicitModelsAndScopedLimits() throws {
        for (model, id, family) in [(Model.opus56, "claude-opus-5-6", "Opus"),
                                     (.sonnet56, "claude-sonnet-5-6", "Sonnet")] {
            #expect(model.rawValue == id)
            #expect(Model(rawValue: family.lowercased()) == nil)
            #expect(model.efforts == ["low", "medium", "high", "xhigh", "max"])
            account.model = model
            for effort in model.efforts {
                account.effort = effort
                try store.configure(account)
                #expect(try store.account() == account)
                let info = send([:], .agents).text
                #expect(info.contains(id) && info.contains(effort))
                for session in [nil, "test"] {
                    let args = ClaudeCLI.arguments(Review(account), session: session, resume: session != nil)
                    #expect(args[try #require(args.firstIndex(of: "--model")) + 1] == id)
                    #expect(args[try #require(args.firstIndex(of: "--effort")) + 1] == effort)
                    #expect(!args.contains("--fallback-model"))
                }
            }
            try quota().requireNormal(model)
            #expect(throws: Failure.self) { try quota(100).requireNormal(model) }
            #expect(throws: Failure.self) { try quota(extra: nil).requireNormal(model) }
            #expect(throws: Failure.self) { try quota(extra: true).requireNormal(model) }
            for name in [family, model.title, id] {
                let rows: [Object] = [["kind": "session", "percent": 8],
                                      ["kind": "weekly_scoped", "model": name, "percent": 100]]
                let usage = try Usage(report: ["rate_limits": ["limits": rows, "extra_usage": ["is_enabled": false]]])
                #expect(throws: Failure.self) { try usage.requireNormal(model) }
                try usage.requireNormal(model == .opus56 ? .sonnet56 : .opus56)
                store.recordAvailability(account, usage)
                #expect(send([:], .agents).text.contains("個別の週枠"))
            }
        }
    }

    @Test func refuseSubstitution() throws {
        account.model = .opus56
        account.effort = "max"
        for condition in ["fallback", "alias", "older", "capped"] {
            try touch(condition)
            let job = try create("設定確認", key: condition)
            try runner.approve(job)
            let held = try wait(job) { $0.status == .held }
            #expect(held.sessionID == nil && held.review?.pending != nil)
            try FileManager.default.removeItem(atPath: paths.directory + "/" + condition)
        }
        #expect(calls.isEmpty)
        for condition in ["switched", "different usage"] {
            let job = try create(condition, key: String(calls.count))
            try runner.approve(job)
            let held = try wait(job) { $0.status == .held }
            #expect(held.review?.turns.first?.delivery == .unknown)
            #expect(held.result == nil)
        }
        #expect(calls.count == 2)
    }

    @Test func manualRecoveryAndPinnedSettings() throws {
        account.model = .opus56
        try touch("limit")
        let job = try create("ask")
        try runner.approve(job)
        let held = try wait(job) { $0.status == .held }
        #expect(held.sessionID == nil)
        try FileManager.default.removeItem(atPath: paths.directory + "/limit")
        account.model = .sonnet56
        account.effort = "high"
        try store.configure(account)
        _ = try runner.refresh(account)
        #expect(calls.isEmpty)
        try runner.approve(held)
        let question = try wait(job) { $0.status == .question }
        try runner.approve(question, message: "旧版のみ")
        let result = try wait(job) { $0.status == .completed }
        let session = try #require(result.sessionID)
        #expect(calls == ["--session-id \(session) claude-opus-5-6 low", "--resume \(session) claude-opus-5-6 low"])
        let next = try create("次の依頼", key: "next")
        try runner.approve(next)
        _ = try wait(next) { $0.status == .completed }
        #expect(calls.last?.hasSuffix(" claude-sonnet-5-6 high") == true)
        #expect(result.review?.turns.last?.delivery == .reflected)
        #expect(runner.report(account.id)?.limits.first?.reset == Date(timeIntervalSince1970: 12345))
        try store.configure(nil)
        try store.configure(Registration(login: login, model: .haiku, effort: "low", root: nil))
        #expect(throws: Failure.self) { try runner.approve(result, message: "禁止") }
        #expect(try Store(paths).job(job.id).result == result.result)
    }

    @Test func runningAppendAndPause() throws {
        let job = try create("wait")
        try runner.approve(job)
        let running = try wait(job) { $0.review?.turns.first?.delivery == .accepted }
        let other = try create("独立", key: "second")
        try runner.approve(other)
        #expect(try wait(other) { $0.status == .completed }.result != nil)
        try runner.approve(running, message: "追加")
        _ = try wait(job) { $0.review?.turns.last?.delivery == .sent }
        try touch("go")
        let done = try wait(job) { $0.status == .completed }
        #expect(done.review?.turns.map(\.delivery) == [.reflected, .reflected])
        #expect(done.sessionID == running.sessionID)
        #expect(calls.filter { $0.contains(running.sessionID ?? "?") }.count == 2)
        try FileManager.default.removeItem(atPath: paths.directory + "/go")
        try runner.approve(done, message: "wait")
        let accepted = try wait(job) { $0.review?.turns.last?.delivery == .accepted }
        try runner.stop(accepted, cancel: false)
        let paused = try store.job(job.id)
        #expect(paused.review?.turns.last?.delivery == .unknown)
        #expect(paused.result == done.result)
        try runner.approve(paused, message: Runner.continuation)
        #expect(try wait(job) { $0.status == .completed }.sessionID == done.sessionID)
    }

    @Test func disconnectMismatchAndRestart() throws {
        for name in ["disconnect", "wrong"] {
            let job = try create(name, key: name)
            try runner.approve(job)
            let held = try wait(job) { $0.status == .held }
            #expect(held.review?.turns.first?.delivery == .unknown)
            #expect(held.result == nil)
            #expect(throws: Failure.self) { try runner.approve(held) }
        }
        let job = try create("中断", key: "third")
        try store.update(job.id) { job, review, _ in
            job.status = .running
            review.attempt = UUID()
            review.turns[0].delivery = .sent
        }
        let interrupted = try Store(paths).job(job.id)
        #expect(interrupted.status == .held)
        #expect(interrupted.review?.turns.first?.delivery == .unknown)
        #expect(calls.count == 2)
    }

    @Test func unsafeSettingsHoldBeforeSending() throws {
        let job = try create("設定")
        try touch("unsafe")
        try runner.approve(job)
        let held = try wait(job) { $0.status == .held }
        #expect(held.review?.pending != nil)
        #expect(held.sessionID == nil)
        #expect(calls.isEmpty)
    }
}
