import Bridge
@testable import Engine
import Foundation
import Testing

private func googleUsage(_ left: Any = 0.75, weekly: Any = 0.65, disabled: Bool = true) throws -> Usage {
    let gemini: [Object] = [
        ["id": "gemini-weekly", "window": "weekly", "remaining_fraction": weekly, "reset_time": "2026-04-07T00:00:00Z"],
        ["id": "gemini-5h", "window": "5h", "remaining_fraction": left, "reset_time": "2026-04-05T00:00:00.432Z"]
    ]
    let groups: [Object] = [
        ["buckets": [["id": "3p-5h", "window": "5h", "remaining_fraction": 0] as Object]],
        ["buckets": gemini]
    ]
    return try Usage(antigravity: ["status": "SUCCESS", "num_turns": 0,
                                   "command": ["name": "usage", "data": ["groups": groups]] as Object],
                     creditsDisabled: disabled)
}

@Test func googlePoolsAndBilling() throws {
    let usage = try googleUsage()
    #expect(usage.limits.map(\.remaining) == [0, 65, 75])
    #expect(usage.limits.compactMap(\.reset).count == 2)
    try usage.requireNormal(.neon)
    try googleUsage(NSNull()).requireNormal(.carbon)
    #expect(throws: Failure.self) { try googleUsage(0).requireNormal(.helium) }
    #expect(throws: Failure.self) { try googleUsage(weekly: 0).requireNormal(.neon) }
    #expect(throws: Failure.self) { try googleUsage(NSNull(), weekly: NSNull()).requireNormal(.neon) }
    #expect(throws: Failure.self) { try googleUsage(disabled: false).requireNormal(.hydrogen) }
    #expect(throws: Failure.self) { try googleUsage(true) }
    #expect(throws: Failure.self) { try googleUsage(1.01) }
    #expect(throws: Failure.self) { try usage.requireNormal(.haiku) }
    #expect(Reviewer.agy.models.count == 4)
    #expect(!Model.carbon.efforts.contains("xhigh"))
    #expect(!Reviewer.claude.models.contains(.neon))
    let env = AntigravityCLI.environment("/test")
    #expect(Set(env.keys) == ["PATH", "HOME", "USER", "LANG", "TMPDIR"])
    let address = try AntigravityCLI.email(Data("Signed in as a@example.invalid (Google OAuth).\n".utf8))
    #expect(address == "a@example.invalid")
    #expect(throws: Failure.self) { try AntigravityCLI.email(Data("Signed in as a@example.invalid (key).".utf8)) }
    let path = "/private/tmp/" + UUID().uuidString
    let url = URL(fileURLWithPath: path)
    defer { try? FileManager.default.removeItem(at: url) }
    for (body, expected) in [("{}", true), (#"{"useG1Credits":false}"#, true),
                             (#"{"useG1Credits":true}"#, false), (#"{"useG1Credits":0}"#, false)] {
        try Data(body.utf8).write(to: url)
        #expect(try AntigravityCLI.creditsDisabled(at: path) == expected)
    }
    try Data(#"{"provider":"different"}"#.utf8).write(to: url)
    #expect(throws: Failure.self) { try AntigravityCLI.creditsDisabled(at: path) }
}

// A real stdio peer with task-local state on disk. No network or provider login.
struct GoogleFixture: ReviewClient {
    let home: String
    func usage(_ registration: Registration) throws -> Usage {
        if FileManager.default.fileExists(atPath: home + "/agy-auth") { throw AntigravityCLI.changed }
        return try googleUsage(FileManager.default.fileExists(atPath: home + "/agy-limit") ? 0 : 0.9)
    }

    func connect(_ review: Review, id: String, session: String, resume: Bool) throws -> Channel {
        let directory = home + "/review-" + id
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let script = #"""
        import json, os, sys, time, uuid
        exists=lambda name: os.path.exists("../agy-"+name)
        def emit(**message): print(json.dumps(dict(jsonrpc="2.0", **message)),flush=True)
        def reply(result): emit(id=req["id"],result=result)
        def update(kind, **fields):
            emit(method="session/update",params=dict(sessionId=sid,update=dict(sessionUpdate=kind,**fields)))
        def chunk(kind,text): update(kind,content=dict(type="text",text=text))
        def options():
            return [dict(id=k,currentValue=v,options=[dict(value=x) for x in choices[k]]) for k,v in selected.items()]
        def save():
            with open("history","w") as f: json.dump([sid,selected,history],f)
        def end(): reply(dict(stopReason="end_turn"))
        choices={"model":["gemini-4-neon","gemini-4-carbon","gemini-helium","gemini-4-hydrogen"],
                 "thought_level":["low","medium","high","xhigh"],"mode":["default"]}
        for line in sys.stdin:
            req=json.loads(line)
            if "method" not in req:
                assert req.get("error") or req["result"]["outcome"]["outcome"]=="cancelled"
                break
            m=req["method"]; p=req["params"]
            if m=="initialize":
                assert not p["clientCapabilities"]
                reply(dict(protocolVersion=1,agentInfo=dict(name="Antigravity ACP Server",version="1.6.7"),
                           agentCapabilities=dict(loadSession=True)))
            elif m in ("session/new","session/load"):
                assert p["cwd"]==os.getcwd() and p["mcpServers"]==[]
                if m=="session/new":
                    sid=str(uuid.uuid4());history=[]
                    if exists("duplicate-id"):sid=str(uuid.UUID(int=456))
                    selected=dict(model="gemini-4-carbon",thought_level="low",mode="default")
                    save()
                else:
                    with open("history") as f: sid,selected,history=json.load(f)
                    assert p["sessionId"]==sid
                    for n,(user,answer) in enumerate(history):
                        chunk("user_message_chunk",user+("!" if exists("foreign") else ""))
                        if answer: chunk("agent_message_chunk",answer+("!" if exists("different") else ""))
                tier=dict(id="g1-pro-tier",name="Google AI Pro")
                if exists("tier"):tier["name"]="Different"
                reply(dict(sessionId=sid,configOptions=options(),_meta=dict(antigravity=dict(tier=tier))))
            elif m=="session/set_config_option":
                assert p["sessionId"]==sid
                selected[p["configId"]]=p["value"]
                if exists("fallback"): selected["model"]="gemini-4-carbon"
                if exists("effort"): selected["thought_level"]="low"
                if exists("auto"): selected["mode"]="auto"
                save()
                reply(dict(configOptions=options()))
            elif m=="session/close":
                assert p["sessionId"]==sid
                reply({})
            elif m=="session/prompt":
                assert p["sessionId"]==sid and len(p["prompt"])==1
                text=p["prompt"][0]["text"];number=req["id"]-100
                assert (" #"+str(number)+"\n") in text
                history.append([text,""]);save()
                with open("calls","a") as f:f.write(str(number)+"\n")
                if exists("wrong"):sid=str(uuid.uuid4())
                if exists("disconnect"):break
                if exists("permission") or exists("fs"):
                    emit(method="fs/read_text_file" if exists("fs") else "session/request_permission",id=99,
                         params=dict(sessionId=sid))
                    continue
                if exists("tool"):update("tool_call",title="not allowed")
                if exists("drift"):
                    selected["thought_level"]="low"
                    update("config_option_update",configOptions=options())
                update("agent_thought_chunk",content=dict(type="text",text="never persist this"))
                if exists("wait") and number==1:
                    while not exists("go"):time.sleep(.01)
                if (exists("overlap") or exists("combined")) and number==1:
                    continue
                if exists("overlap") or exists("combined"):
                    emit(id=101,result=dict(stopReason="end_turn"))
                    time.sleep(.04)
                    if not exists("combined"):
                        history[0][1]="先の回答\n反映：#1"
                        chunk("agent_message_chunk",history[0][1])
                answer="保存処理の確認。実行は未実施。\n反映：#"+str(number)
                if os.path.exists("../proposal"):
                    assert "実装依頼" in text and "実装する" in text
                    with open("../proposal",encoding="utf-8") as f: answer=f.read()
                if exists("question"):answer="質問：対象は？"
                if exists("echo"):answer="a@example.invalid "+os.getcwd()+" /test/agy"
                history[-1][1]=answer;save()
                if exists("early"):end();time.sleep(.03)
                chunk("agent_message_chunk",answer[:4])
                chunk("agent_message_chunk",answer[4:])
                if not exists("early"):end()
            else: raise AssertionError()
        """#
        let child = try Child("/usr/bin/python3", ["-I", "-B", "-u", "-c", script],
                              at: directory, environment: ["HOME": home, "PATH": "/usr/bin:/bin"])
        let connection = try ACP(child: child, directory: directory)
        return try connection.connect(review, resume: resume ? session : nil)
    }
}

final class ParallelTests {
    let paths: Paths
    let store: Store
    let runner: Runner
    var first = Registration(login: Login(binary: "/test/claude", email: "review@example.invalid",
                                         organization: "test-org", plan: "pro"), model: .haiku, effort: "medium", root: nil)
    var second = Registration(login: Login(binary: "/test/agy", email: "a@example.invalid",
                                          organization: "g1-pro-tier", plan: "Google AI Pro"),
                              model: .neon, effort: "high", root: nil)

    init() throws {
        paths = try Paths(directory: "/private/tmp/" + UUID().uuidString)
        store = try Store(paths)
        runner = Runner(store: store, client: ClaudeFixture(home: paths.directory),
                        agy: GoogleFixture(home: paths.directory), changed: {})
        try store.configure(first)
        try store.configure(second, for: .agy)
    }

    deinit { try? FileManager.default.removeItem(atPath: paths.directory) }

    func send(_ tool: Tool, _ arguments: [String: String], _ chat: String = "A") -> Reply {
        store.respond(Call(thread: chat, tool: tool, arguments: arguments))
    }

    func flag(_ name: String, enabled: Bool = true) throws {
        let url = URL(fileURLWithPath: paths.directory + "/" + name)
        if enabled { try Data().write(to: url) }
        else { try FileManager.default.removeItem(at: url) }
    }

    func calls(_ job: Job) -> String {
        (try? String(contentsOfFile: paths.directory + "/review-" + job.id + "/calls", encoding: .utf8)) ?? ""
    }

    func create(_ key: String = "a") throws -> Job {
        let r = send(.create, ["agent": "agy", "key": key, "text": "設計の確認"])
        try #require(!r.isError)
        let id = try #require(JSONDecoder().decode([String: String].self, from: Data(r.text.utf8))["id"])
        return try store.job(id)
    }

    func pair(_ text: String = "設計の確認") throws -> (Job, Job) {
        let args = ["text": text, "key": "pair"]
        let reply = send(.pair, args)
        try #require(!reply.isError)
        let receipt = try #require(JSONSerialization.jsonObject(with: Data(reply.text.utf8)) as? Object)
        let tasks = try #require(receipt["tasks"] as? [[String: String]])
        try #require(tasks.map { $0["agent"] } == ["claude", "agy"])
        let one = try store.job(#require(tasks[0]["id"]))
        let two = try store.job(#require(tasks[1]["id"]))
        #expect(one.review?.peerID == two.id && two.review?.peerID == one.id)
        #expect(one.review?.pending?.id != two.review?.pending?.id)
        #expect(one.status == .approval && two.status == .approval)
        #expect(one.sessionID == nil && two.sessionID == nil)
        #expect(send(.pair, args).text == reply.text)
        #expect(send(.pair, ["text": "different", "key": "pair"]).isError)
        #expect(try store.entries().count == 2)
        return (one, two)
    }

    func wait(_ job: Job, in reopened: Store? = nil, _ condition: (Job) -> Bool) throws -> Job {
        let store = reopened ?? self.store
        for _ in 0..<400 {
            let current = try store.job(job.id)
            if condition(current) { return current }
            usleep(15_000)
        }
        let current = try store.job(job.id)
        Issue.record("Unexpected state \(current.status) \(current.review?.reason ?? "")")
        throw Failure.unknown
    }

    @Test func pairIsAtomicAndChatScoped() throws {
        try store.configure(nil, for: .agy)
        let args = ["key": "pair", "text": "設計"]
        #expect(send(.pair, args).isError)
        #expect(try store.entries().isEmpty)
        #expect(throws: Failure.self) { try store.configure(second, for: .claude) }
        try store.configure(second, for: .agy)
        #expect(send(.pair, args.merging(["files": "file.md"]) { $1 }).isError)
        #expect(send(.pair, args.merging(["agent": "mock"]) { $1 }).isError)
        #expect(send(.pair, args.merging(["approved": "true"]) { $1 }).isError)
        #expect(send(.pair, args, "").isError)
        let (c, g) = try pair()
        for job in [c, g] {
            #expect(send(.detail, ["id": job.id], "B").isError)
            #expect(send(.append, ["id": job.id, "text": "no", "key": "other"], "fork").isError)
        }
        #expect(send(.append, ["key": "x", "text": "no"]).isError)
        let other = send(.pair, args, "B")
        #expect(!other.isError && !other.text.contains(c.id) && !other.text.contains(g.id))
        #expect(try store.entries().count == 4)
        #expect(!send(.agents, [:]).text.contains("example.invalid"))
        #expect(send(.agents, [:]).text.contains("Antigravity"))
        try store.configure(nil, for: .agy)
        #expect(throws: Failure.self) { try runner.approve(g) }
        #expect(try store.account(.claude) == first)
    }

    @Test func simultaneousReviewsSeparateFollowUpsAndUnread() throws {
        let (c, g) = try pair("wait")
        try flag("agy-wait")
        try runner.approve(c)
        try runner.approve(g)
        let active = try wait(c) { $0.review?.turns.first?.delivery == .accepted }
        let working = try wait(g) { $0.status == .running && calls($0) == "1\n" }
        #expect(working.sessionID != active.sessionID)
        let note = ["id": c.id, "key": "add", "text": "旧形式だけ確認"]
        let receipt = send(.append, note)
        #expect(!receipt.isError)
        #expect(send(.append, note).text == receipt.text)
        try runner.approve(store.job(c.id))
        _ = try wait(c) { $0.review?.turns.last?.delivery == .sent }
        try flag("agy-go")
        let completed = try wait(g) { $0.status == .completed }
        #expect(completed.unread && completed.messages == ["wait"])
        let answer = send(.detail, ["id": g.id])
        #expect(answer.text.contains("保存処理の確認"))
        #expect(!answer.text.contains("旧形式") && !answer.text.contains("never persist"))
        #expect(try store.job(c.id).status == .running)
        try flag("go")
        let claude = try wait(c) { $0.status == .completed }
        #expect(claude.review?.turns.last?.delivery == .reflected)
        #expect(claude.unread && claude.messages == ["wait", "旧形式だけ確認"])
        #expect(!send(.read, ["id": c.id, "readVersion": claude.currentReadVersion]).isError)
        #expect(try !store.job(c.id).unread)
        #expect(try store.job(g.id).unread)
    }

    @Test func heldPeerDoesNotBlockAndRecoveryIsExplicit() throws {
        let (c, g) = try pair()
        try flag("agy-limit")
        try runner.approve(g)
        try runner.approve(c)
        let held = try wait(g) { $0.status == .held }
        #expect(held.review?.reason?.contains("残量") == true)
        #expect(calls(g).isEmpty && held.sessionID == nil && held.review?.pending != nil)
        _ = try wait(c) { $0.status == .completed }
        #expect(send(.detail, ["id": c.id]).text.contains("助言"))
        #expect(send(.detail, ["id": g.id]).text.contains("残量"))
        #expect(send(.agents, [:]).text.contains("通常枠を確認済み"))
        #expect(send(.agents, [:]).text.contains("残量"))
        try runner.approve(held)
        let stillHeld = try wait(g) { $0.status == .held }
        #expect(stillHeld.sessionID == nil && calls(g).isEmpty)
        try flag("agy-limit", enabled: false)
        try runner.refresh(second)
        #expect(try store.job(g.id).status == .held)
        #expect(calls(g).isEmpty)
        second.model = .carbon
        second.effort = "low"
        try store.configure(second, for: .agy)
        try runner.approve(held)
        let done = try wait(g) { $0.status == .completed }
        #expect(done.review?.registration.model == .neon && done.review?.registration.effort == "high")
        #expect(calls(g) == "1\n")
        let newer = try create("after-change")
        #expect(newer.review?.registration.model == .carbon)
    }

    @Test func claudeLimitIsIndependent() throws {
        let (c, g) = try pair()
        try flag("limit")
        try runner.approve(c)
        try runner.approve(g)
        _ = try wait(c) { $0.status == .held }
        _ = try wait(g) { $0.status == .completed }
        #expect(send(.detail, ["id": g.id]).text.contains("未実施"))
        #expect(try store.job(c.id).sessionID == nil)
    }

    @Test func reopensExactConversationAfterPause() throws {
        let (c, g) = try pair()
        try flag("agy-wait")
        try runner.approve(g)
        let active = try wait(g) { $0.status == .running && calls($0) == "1\n" }
        try runner.stop(active, cancel: false)
        let paused = try store.job(g.id)
        #expect(paused.review?.turns.first?.delivery == .unknown)
        #expect(try store.job(c.id).status == .approval)
        let reopened = try Store(paths)
        let newRunner = Runner(store: reopened, client: ClaudeFixture(home: paths.directory),
                               agy: GoogleFixture(home: paths.directory), changed: {})
        try newRunner.approve(reopened.job(g.id), message: Runner.continuation)
        let done = try wait(g, in: reopened) { $0.status == .completed }
        #expect(done.sessionID == active.sessionID)
        #expect(done.review?.turns.last?.delivery == .reflected)
        #expect(calls(g) == "1\n2\n")
        try flag("agy-foreign")
        try newRunner.approve(done, message: "履歴不一致")
        let refused = try wait(g, in: reopened) { $0.status == .held }
        #expect(refused.review?.pending?.text == "履歴不一致")
        #expect(calls(g) == "1\n2\n")
    }

    @Test func sameReviewerHasIsolatedSessions() throws {
        try flag("agy-wait")
        let a = try create("first")
        let b = try create("second")
        try runner.approve(a)
        try runner.approve(b)
        let firstRun = try wait(a) { $0.status == .running && calls($0) == "1\n" }
        let other = try wait(b) { $0.status == .running && calls($0) == "1\n" }
        #expect(firstRun.sessionID != other.sessionID)
        #expect(send(.append, ["text": "不明", "key": "missing-id"]).isError)
        try runner.stop(firstRun, cancel: true)
        try flag("agy-go")
        let done = try wait(b) { $0.status == .completed }
        #expect(try store.job(a.id).status == .cancelled)
        #expect(done.review?.turns.count == 1)
        #expect(try store.entries().count == 2)
    }

    @Test func reusedSessionIdentifierHoldsBeforeSending() throws {
        try flag("agy-duplicate-id")
        let firstJob = try create("first")
        try runner.approve(firstJob)
        _ = try wait(firstJob) { $0.status == .completed }
        let otherJob = try create("second")
        try runner.approve(otherJob)
        let held = try wait(otherJob) { $0.status == .held }
        #expect(held.sessionID == nil && held.review?.pending != nil && calls(otherJob).isEmpty)
        #expect(try store.job(firstJob.id).status == .completed)
    }

    @Test func earlyEndAndOverlap() throws {
        for scenario in ["early", "overlap", "combined"] {
            try flag("agy-" + scenario)
            let job = try create(scenario)
            try runner.approve(job)
            if scenario != "early" {
                let active = try wait(job) { $0.status == .running && calls($0) == "1\n" }
                try runner.approve(active, message: "追加指示")
            }
            let done = try wait(job) { $0.status == .completed }
            #expect(done.review?.turns.last?.delivery == .reflected)
            #expect(done.review?.turns.last?.answer?.hasPrefix("保存処理") == true)
            if scenario == "overlap" { #expect(done.review?.turns.first?.answer == "先の回答\n反映：#1") }
            if scenario == "combined" {
                #expect(done.review?.turns.first?.delivery == .combined)
                #expect(done.review?.turns.first?.answer == nil)
            }
            try flag("agy-" + scenario, enabled: false)
        }
    }

    @Test func failClosedAndNeverRetry() throws {
        for scenario in ["fallback", "tier", "auto", "effort", "auth", "wrong", "disconnect",
                         "different", "tool", "permission", "fs", "drift"] {
            try flag("agy-" + scenario)
            let job = try create(scenario)
            try runner.approve(job)
            let held = try wait(job) { $0.status == .held }
            #expect(held.result == nil && held.review?.reason != nil)
            let beforeSend = ["fallback", "tier", "auto", "effort", "auth"].contains(scenario)
            #expect(calls(job) == (beforeSend ? "" : "1\n"))
            #expect(held.review?.turns.first?.delivery == (beforeSend ? .pending : .unknown))
            try flag("agy-" + scenario, enabled: false)
        }
    }

    @Test func questionsAndRedaction() throws {
        try flag("agy-question")
        let job = try create()
        try runner.approve(job)
        let ask = try wait(job) { $0.status == .question }
        try flag("agy-question", enabled: false)
        try flag("agy-echo")
        try runner.approve(ask, message: "保存範囲")
        let done = try wait(job) { $0.status == .completed }
        #expect(ask.sessionID == done.sessionID)
        let detail = send(.detail, ["id": job.id])
        #expect(detail.text.contains("質問：対象は？") && detail.text.contains("非表示"))
        for privateValue in [paths.directory, "a@example.invalid", "/test/agy", "never persist"] {
            #expect(!detail.text.contains(privateValue))
        }
    }
}
