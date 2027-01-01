import Bridge
@testable import Engine
import Foundation
import Testing

// Synthetic ID at midnight UTC, 2026-04-05. Tests never contact X or xAI.
private let original = "https://x.com/Sample/status/2040580172805046272"
private let terms = #"from:sample "Swift UI" since:2026-04-05 until:2026-04-06"#

private func embed(_ body: String = "Swift<br>UI &amp; &#x65e5;&#26412;語",
                   author: String = "Sample", url: String = original, date: String = "April 5, 2026") -> Object {
    let html = """
    <blockquote class="twitter-tweet"><p lang="en" dir="ltr">\(body)</p>&mdash; Example (@Sample)
    <a href="\(url)?ref_src=twsrc%5Etfw">\(date)</a></blockquote>
    """
    return ["provider_name": "Twitter", "type": "rich", "url": original,
            "author_url": "https://twitter.com/" + author, "html": html]
}

@Test func exactPublicPost() throws {
    let reference = try #require(XReference.parse(original).first)
    let post = try reference.verify(embed())
    #expect(post.timestamp == "2026-04-05T00:00:00Z")
    #expect(post.excerpt == "Swift UI & 日本語")
    #expect(try XQuery(terms).includes(post))
    #expect(throws: Failure.self) { try reference.verify(embed("xai-" + String(repeating: "x", count: 24))) }
    #expect(try XQuery("swift 日本語").includes(post))
    for condition in ["Swift Kit", "from:Other", "UI until:2026-04-05", "UI since:2026-04-06"] {
        #expect(try !XQuery(condition).includes(post))
    }
    for payload in [embed(author: "other"), embed(url: original + "2"), embed(date: "April 4, 2026"),
                    embed("<script>Swift UI</script>"), embed(""), [:]] {
        #expect(throws: Failure.self) { try reference.verify(payload) }
    }
    let query = try XQuery(terms)
    let long = try reference.verify(embed(String(repeating: "あ", count: 320) + " Swift UI"))
    #expect(query.includes(long) && query.preview(long).excerpt.contains("Swift UI"))
    #expect(query.preview(long).excerpt.count <= 282)
}

@Test func onlyExactStatusLinks() throws {
    let duplicate = original.replacingOccurrences(of: "x.com", with: "twitter.com")
    #expect(XReference.parse("notes\n- \(duplicate)\n\(original)\n").map(\.url) == [original])
    for raw in ["not " + original, original + "/photo/1", original + "?redirect=x",
                original.replacingOccurrences(of: "x.com", with: "x.com.example.invalid"),
                original.replacingOccurrences(of: "x.com", with: "x.com@example.invalid"),
                original.replacingOccurrences(of: "x.com", with: "guest:@x.com"),
                "http://127.0.0.1/status/2040580172805046272", "file:///etc/example"] {
        #expect(XReference.parse(raw).isEmpty)
    }
    let request = URLRequest(url: try #require(URL(string: "https://example.invalid/oembed")))
    #expect(throws: Failure.self) { try RestrictedGET.request(request) }
    var embed = URLRequest(url: try #require(URL(string: "https://publish.x.com/oembed")))
    embed.setValue("example", forHTTPHeaderField: "Authorization")
    #expect(throws: Failure.self) { try RestrictedGET.request(embed) }
}

@Test func onlySearchConditions() throws {
    for text in ["", "  ", "Swift\nhistory", "from:a from:b", "Swift since:2026-02-30",
                 "until:2026-02-01", "X since:2026-04-06 until:2026-04-06", "Swift OR Kit",
                 "foo filter:links", "Swift /tmp/file", "query@example.invalid", "\"abc", "foo\u{202e}",
                 "xai-" + String(repeating: "a", count: 20), String(repeating: "a", count: 513)] {
        #expect(throws: Failure.self) { try XQuery(text) }
    }
    #expect(try XQuery(terms).text == terms)
    #expect(Reviewer.grok.models == [.grok47])
    #expect(Model.grok47.efforts == ["low", "medium", "high", "xhigh"])
    let env = GrokCLI.environment("/test/job")
    #expect(env["HOME"] == "/test/job" && env["GROK_DISABLE_API_KEY_AUTH"] == "1")
    #expect(env["GROK_DISABLE_AUTOUPDATER"] == "1" && env["XAI_API_KEY"] == nil)
    let args = GrokCLI.arguments("medium")
    #expect(args.contains("dontAsk") && args.contains("Bash") && args.contains("--no-memory"))
}

private var began: Object { ["toolCallId": "A", "sessionUpdate": "tool_call", "status": "in_progress",
                             "kind": "search", "rawInput": ["variant": "XSearch", "backend": true] as Object] }

private func end(_ query: String = terms, count: Any? = nil, id: String = "A") throws -> Object {
    let args = ["query": query, "mode": "Latest", "limit": "5"]
    let input = String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self)
    var raw: Object = ["name": "x_keyword_search", "id": id, "call_id": "different", "input": input]
    raw["result_count"] = count
    return ["toolCallId": id, "sessionUpdate": "tool_call_update", "status": "completed", "rawOutput": raw]
}

@Test func backendEvidenceRequired() throws {
    let query = try XQuery(terms)
    func resolve(_ updates: [Object], body: String = original) throws -> XResult.Status {
        var evidence = XSearchEvidence()
        for update in updates { try evidence.receive(update, for: query) }
        return evidence.resolve(body, query: query) { try $0.verify(embed()) }.status
    }
    let finished = try end()
    let failed: Object = ["sessionUpdate": "tool_call_update", "toolCallId": "A", "status": "failed"]
    #expect(try resolve([began, finished]) == .verified)
    #expect(try resolve([began, failed]) == .failed)
    var rejected = finished
    var output = try #require(finished["rawOutput"] as? Object)
    output["error"] = "backend error"
    rejected["rawOutput"] = output
    #expect(try resolve([began, rejected]) == .failed)
    for events in [[], [began], [finished], [began, try end(id: "B")], [began, try end("other")],
                   [began, began, finished], [began, finished, finished]] {
        #expect(try resolve(events) == .unconfirmed)
    }
    var other = began
    other["rawInput"] = ["variant": "Read"]
    #expect(throws: Failure.self) { try resolve([other]) }
    other["rawInput"] = ["variant": "XSearch", "backend": 1] as Object
    #expect(throws: Failure.self) { try resolve([other]) }
    #expect(try resolve([began, finished], body: "0 results") == .noVerifiedPosts)
    // A synthetic explicit backend count. Build 1.0.122 usually supplies no count.
    #expect(try resolve([began, end(count: 0)], body: "") == .empty)
    #expect(try resolve([began, end(count: 0)]) == .unconfirmed)
    for fake in [false, "0", -1, NSNull()] as [Any] {
        #expect(try resolve([began, end(count: fake)], body: "0") == .noVerifiedPosts)
    }
}

@Test func outOfPeriodAndInaccessibleAreNotZero() throws {
    let query = try XQuery("Swift until:2026-04-05")
    var evidence = XSearchEvidence()
    try evidence.receive(began, for: query)
    try evidence.receive(end(query.text), for: query)
    let outside = evidence.resolve(original, query: query) { try $0.verify(embed()) }
    #expect(outside.status == .noVerifiedPosts && outside.posts.isEmpty && outside.detail.contains("条件外 1"))
    let missing = evidence.resolve(original, query: query) { _ in throw Failure.offline }
    #expect(missing.status == .noVerifiedPosts && missing.detail.contains("照合不可 1"))
}

private func weekly(_ percent: Any = 12.25, replacing extra: Object = [:]) -> Object {
    let now = Date()
    let start = ISO8601DateFormatter().string(from: now.addingTimeInterval(-3600))
    let reset = ISO8601DateFormatter().string(from: now.addingTimeInterval(604_800 - 3600))
    let config: Object = [
        "currentPeriod": ["type": "USAGE_PERIOD_TYPE_WEEKLY", "start": start, "end": reset],
        "creditUsagePercent": percent, "isUnifiedBillingUser": true,
        "billingPeriodStart": start, "billingPeriodEnd": reset, "prepaidBalance": ["val": "0"],
        "additionalUsageLimit": ["state": "STATE_NONE", "spent": ["val": 0]] as Object
    ]
    return ["config": config.merging(extra) { $1 }]
}

@Test func weeklyUsageRequiresKnownBilling() throws {
    let usage = try Usage(grok: weekly())
    #expect(usage.limits.first?.remaining == 87.75 && usage.limits.first?.reset != nil)
    try usage.requireNormal(.grok47)
    #expect(throws: Failure.self) { try usage.requireNormal(.haiku) }
    for value in [true, "1", 101, -1] as [Any] {
        #expect(throws: Failure.self) { try Usage(grok: weekly(value)) }
    }
    for value in [NSNull(), 100] as [Any] {
        #expect(throws: Failure.self) { try Usage(grok: weekly(value)).requireNormal(.grok47) }
    }
    for field in [["prepaidBalance": ["val": 1]], ["additionalUsageLimit": ["state": "STATE_NONE"]],
                  ["autoTopUp": true], ["isUnifiedBillingUser": 1], ["billingPeriodEnd": "2026-01-01T00:00:00Z"]] as [Object] {
        #expect(throws: Failure.self) { try Usage(grok: weekly(replacing: field)).requireNormal(.grok47) }
    }
    let later = Date().addingTimeInterval(604_800)
    #expect(throws: Failure.self) { try Usage(grok: weekly(), now: later).requireNormal(.grok47) }
}

private func identity(_ change: Object = [:]) throws -> GrokAccount {
    let row: Object = ["auth_mode": "oidc", "user_id": "user-one", "team_id": "example-team",
                       "oidc_issuer": "https://auth.x.ai", "oidc_client_id": "test",
                       "email": "x@example.invalid", "expires_at": "2099-01-01T00:00:00Z",
                       "key": ["example", "fixture", "only"].joined(separator: ".")]
    return try GrokAccount(["https://auth.x.ai::test": row.merging(change) { $1 }])
}

@Test func strictGrokAccount() throws {
    let user = try identity()
    let meta: Object = ["auth_mode": "Oidc", "team_id": "example-team", "email": "x@example.invalid",
                        "subscription_tier": "SuperGrok", "backend_billed": false,
                        "is_team_principal": false, "is_organization_principal": false]
    let login = try user.login(meta, binary: "/test/grok")
    #expect(user.matches(login))
    #expect(try !identity(["user_id": "another"]).matches(login))
    for field in [["team_id": "another"], ["backend_billed": true], ["gate": "restricted"],
                  ["subscription_tier": "unknown"], ["auth_mode": "key"]] as [Object] {
        #expect(throws: Failure.self) { try user.login(meta.merging(field) { $1 }, binary: "/test/grok") }
    }
    for field in [["expires_at": "2020-01-01T00:00:00Z"], ["auth_mode": "key"], ["oidc_issuer": "other"]] {
        #expect(throws: Failure.self) { try identity(field) }
    }
    var settings = Registration(login: login, model: .grok47, effort: "medium", root: "/test")
    #expect(throws: Failure.self) { try settings.validate() }
    settings.root = nil
    settings.effort = "auto"
    #expect(throws: Failure.self) { try settings.validate() }
}

// A fresh process per approval, with only a temporary transcript carried over.
// Structural assertions here cover the payload that actually crosses stdio.
private struct XFixture: ReviewClient {
    let home: String

    func usage(_ registration: Registration) throws -> Usage {
        try Usage(grok: weekly(FileManager.default.fileExists(atPath: home + "/limit") ? 100 : 10))
    }

    func connect(_ review: Review, id: String, session: String, resume: Bool) throws -> Channel {
        let directory = home + "/grok-" + id
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let script = #"""
        import json, os, sys, time, uuid
        def flag(name): return os.path.exists("../"+name)
        def emit(**msg): print(json.dumps(dict(jsonrpc="2.0",**msg)),flush=True)
        def reply(**result): emit(id=req["id"],result=result)
        def event(update, **fields):
            emit(method="session/update",params=dict(sessionId=sid,update=dict(sessionUpdate=update,**fields)))
        def chunk(kind,text): event(kind,content=dict(type="text",text=text))
        for line in sys.stdin:
            req=json.loads(line)
            if "method" not in req: break
            method=req["method"]; p=req["params"]
            if method=="initialize":
                assert p["clientCapabilities"]=={}
                caps={"x.ai/capabilities":dict(toolOverrides=dict(x_keyword_search=True))}
                reply(protocolVersion=1,agentCapabilities=dict(loadSession=True,_meta=caps),
                      _meta=dict(agentVersion="1.0.122",defaultAuthMethodId="cached_token",mcpServers=[]),
                      authMethods=[dict(id="cached_token")])
            elif method=="authenticate":
                assert p=={"methodId":"cached_token"}
                reply(_meta=dict(email="x@example.invalid",team_id="example-team",auth_mode="Oidc",
                                 backend_billed=False,subscription_tier="SuperGrok",
                                 is_team_principal=False,is_organization_principal=False))
            elif method in ("session/new","session/load"):
                assert p["mcpServers"]==[] and p["cwd"]==os.getcwd()
                assert not p["_meta"]["autoMode"] and not p["_meta"]["yoloMode"]
                if method=="session/new":
                    assert p["_meta"]["systemPromptOverride"]==sys.argv[1]
                    sid=str(uuid.uuid4()); history=[]; data=dict(sessionId=sid)
                else:
                    with open("history") as f: sid,history=json.load(f)
                    assert p["sessionId"]==sid
                    if flag("drop-last"):history=history[:-1]
                    original=sid
                    if flag("wrong-replay-id"):sid=str(uuid.uuid4())
                    for query in history:
                        chunk("user_message_chunk",query+("!" if flag("foreign") else ""))
                        event("tool_call",status="completed",rawInput=dict(variant="XSearch",backend=True))
                    sid=original
                    data=dict(_meta=dict(sessionId=str(uuid.uuid4()) if flag("wrong-load-id") else sid))
                options=[dict(id="model",currentValue="other" if flag("model") else "grok-4.7"),
                         dict(id="reasoning_effort",currentValue="high" if flag("effort") else "medium")]
                reply(**data,models=dict(currentModelId="grok-4.7"),configOptions=options)
            elif method=="session/prompt":
                query=p["prompt"][0]["text"]
                assert p==dict(sessionId=sid,prompt=[dict(type="text",text=query)])
                assert query==sys.argv[2]
                with open("calls","a") as f: print(query,file=f)
                if not flag("drop-before-record"):history.append(query)
                with open("history","w") as f: json.dump([sid,history],f)
                if flag("drop-before-record"):break
                if flag("permission"):
                    emit(method="session/request_permission",id=77,params=dict(sessionId=sid));continue
                if flag("disconnect"):break
                chunk("agent_message_chunk","https://x.com/Other/status/2040580172805046272\n")
                inputs=dict(variant="Read" if flag("tool") else "XSearch",backend=True)
                event("tool_call",toolCallId="first",status="in_progress",kind="search",rawInput=inputs)
                while flag("wait"):time.sleep(.01)
                args=json.dumps(dict(query=query,mode="Latest",limit="5"))
                raw=dict(name="x_keyword_search",id="first",input=args)
                if flag("zero"):raw["result_count"]=0
                event("tool_call_update",toolCallId="other" if flag("different") else "first",
                      status="failed" if flag("fail") else "completed",rawOutput=raw)
                chunk("agent_message_chunk","private diagnostics\n")
                if not flag("zero"):chunk("agent_message_chunk",sys.argv[3])
                reply(stopReason="end_turn",_meta=dict(sessionId="other" if flag("wrong") else sid,modelId="grok-4.7"))
            else: raise AssertionError()
        """#
        let query = try #require(review.pending?.text)
        let child = try Child("/usr/bin/python3", ["-I", "-B", "-u", "-c", script, XQuery.instruction, query, original],
                              at: directory, environment: ["HOME": home, "PATH": "/usr/bin:/bin"])
        let acp = try ACP(child: child, directory: directory, peer: .grok)
        let login = try acp.xLogin(identity(), binary: "/test/grok")
        guard login == review.registration.login else { throw Failure.invalid }
        return try acp.xConnect(review, resume: resume ? session : nil)
    }
}

final class XSearchTests {
    let store: Store
    let paths: Paths
    let runner: Runner
    let account: Registration

    init() throws {
        paths = try Paths(directory: "/private/tmp/" + UUID().uuidString)
        store = try Store(paths)
        let login = Login(binary: "/test/grok", email: "x@example.invalid",
                          organization: try identity().identifier, plan: "SuperGrok")
        account = Registration(login: login, model: .grok47, effort: "medium", root: nil)
        runner = Self.makeRunner(store, paths.directory)
        try store.configure(account, for: .grok)
    }

    deinit { try? FileManager.default.removeItem(atPath: paths.directory) }

    private static func makeRunner(_ store: Store, _ home: String) -> Runner {
        Runner(store: store, client: ClaudeFixture(home: home), grok: XFixture(home: home),
               lookup: { try $0.verify(embed("Swift UI x@example.invalid")) }, changed: {})
    }

    func flag(_ name: String, enabled: Bool = true) throws {
        let url = URL(fileURLWithPath: paths.directory + "/" + name)
        if enabled { try Data().write(to: url) } else { try FileManager.default.removeItem(at: url) }
    }

    func send(_ tool: Tool, _ args: [String: String], _ chat: String = "A") -> Reply {
        store.respond(Call(thread: chat, tool: tool, arguments: args))
    }

    func create(_ key: String = "x", chat: String = "A") throws -> Job {
        let r = send(.search, ["key": key, "query": terms], chat)
        try #require(!r.isError)
        let id = try #require(JSONDecoder().decode([String: String].self, from: Data(r.text.utf8))["id"])
        return try store.job(id)
    }

    func calls(_ job: Job) -> [String] {
        let file = paths.directory + "/grok-" + job.id + "/calls"
        return (try? String(contentsOfFile: file, encoding: .utf8).split(separator: "\n").map(String.init)) ?? []
    }

    func wait(_ job: Job, in opened: Store? = nil, _ condition: (Job) -> Bool) throws -> Job {
        let db = opened ?? store
        for _ in 0..<400 {
            let current = try db.job(job.id)
            if condition(current) { return current }
            usleep(15_000)
        }
        let current = try db.job(job.id)
        Issue.record("Unexpected state \(current.status) \(current.review?.reason ?? "")")
        throw Failure.unknown
    }

    @Test func strictReceiptAndChatBinding() throws {
        let args = ["key": "x", "query": terms]
        try store.configure(nil, for: .grok)
        #expect(send(.search, args).isError)
        try store.configure(account, for: .grok)
        #expect(send(.search, args, "").isError)
        for name in ["agent", "text", "approved", "files", "diff", "history", "threadId"] {
            #expect(send(.search, args.merging([name: "forbidden"]) { $1 }).isError)
        }
        #expect(send(.create, ["agent": "grok", "text": terms, "key": "x"]).isError)
        let a = try create()
        let b = try create(chat: "B")
        #expect(a.id != b.id)
        #expect(try create().id == a.id)
        #expect(send(.search, ["key": "x", "query": "different"]).isError)
        #expect(send(.detail, ["id": a.id], "B").isError)
        #expect(send(.append, ["id": a.id, "key": "y", "text": "Swift"], "fork").isError)
        #expect(send(.append, ["id": a.id, "key": "y", "text": "two pending"]).isError)
        #expect(throws: Failure.self) { try runner.approve(a) }
        #expect(throws: Failure.self) { try runner.approve(a, message: "replacement", topUpOff: true) }
        #expect(a.status == .approval && a.sessionID == nil && calls(a).isEmpty)
        #expect(try store.job(a.id).messages == [terms])
        #expect(!send(.agents, [:]).text.contains("example.invalid"))
        try runner.stop(a, cancel: true)
        #expect(try store.job(a.id).review?.turns.first?.text == "")
        #expect(!send(.detail, ["id": a.id]).text.contains("Swift"))
    }

    @Test func approvalAndSessionContinuity() throws {
        let a = try create()
        let b = try create(chat: "B")
        try runner.approve(a, topUpOff: true)
        let done = try wait(a) { $0.status == .completed }
        #expect(done.review?.turns.first?.search?.status == .verified)
        #expect(done.unread && done.sessionID != nil && calls(a) == [terms])
        #expect(try store.job(b.id).status == .approval && calls(b).isEmpty)
        let detail = send(.detail, ["id": a.id])
        #expect(detail.text.contains("verified") && detail.text.contains("Swift UI") && detail.text.contains("2026-04-05T00:00:00Z"))
        #expect(detail.text.contains("非表示"))
        for value in [account.login.organization, "private diagnostics", "example.invalid", paths.directory, "/test/grok"] {
            #expect(!detail.text.contains(value))
        }
        let next = ["key": "again", "text": "Swift until:2026-04-05", "id": a.id]
        #expect(send(.append, next.merging(["files": "x.md"]) { $1 }).isError)
        #expect(send(.append, next.merging(["diff": "."]) { $1 }).isError)
        let receipt = send(.append, next)
        #expect(!receipt.isError && receipt.text == send(.append, next).text)
        #expect(throws: Failure.self) { try runner.approve(a, topUpOff: true) }
        let opened = try Store(paths)
        let after = Self.makeRunner(opened, paths.directory)
        let prepared = try opened.job(a.id)
        #expect(throws: Failure.self) { try after.approve(prepared) }
        try after.approve(prepared, topUpOff: true)
        let other = try wait(a, in: opened) { $0.status == .completed }
        #expect(other.sessionID == done.sessionID && calls(a) == [terms, "Swift until:2026-04-05"])
        #expect(other.review?.turns.compactMap { $0.search?.status } == [.verified, .noVerifiedPosts])
        #expect(other.review?.turns.last?.search?.posts.isEmpty == true)
        #expect(send(.read, ["id": a.id, "readVersion": done.currentReadVersion]).isError)
        #expect(try opened.job(a.id).unread)
        #expect(!send(.read, ["id": a.id, "readVersion": other.currentReadVersion]).isError)
        #expect(try !opened.job(a.id).unread)
        try flag("foreign")
        _ = try opened.local(tool: .append, id: a.id, text: "new")
        try after.approve(opened.job(a.id), topUpOff: true)
        let refused = try wait(a, in: opened) { $0.status == .held }
        #expect(refused.review?.pending?.text == "new" && calls(a).count == 2)
    }

    @Test func failureVersusEmptyAndUnconfirmed() throws {
        for (name, expected) in [("fail", XResult.Status.failed), ("zero", .empty), ("different", .unconfirmed)] {
            try flag(name)
            let job = try create(name)
            try runner.approve(job, topUpOff: true)
            let done = try wait(job) { $0.status == .completed }
            #expect(done.review?.turns.first?.search?.status == expected)
            #expect(Summary(done).searchStatus == expected && done.unread)
            #expect(done.review?.turns.first?.search?.posts.isEmpty == true)
            try flag(name, enabled: false)
        }
    }

    @Test func usageAndToolFailuresNeverResend() throws {
        for scenario in ["limit", "model", "effort", "wrong", "tool", "permission", "disconnect"] {
            try flag(scenario)
            let a = try create(scenario)
            try runner.approve(a, topUpOff: true)
            let held = try wait(a) { $0.status == .held }
            let before = ["limit", "model", "effort"].contains(scenario)
            #expect(held.review?.turns.first?.delivery == (before ? .pending : .unknown))
            #expect(held.review?.turns.first?.search == nil)
            try flag(scenario, enabled: false)
            try runner.refresh(account)
            #expect(try store.job(a.id).status == .held)
            #expect(calls(a).count == (before ? 0 : 1))
            if scenario == "limit" {
                try runner.approve(held, topUpOff: true)
                _ = try wait(a) { $0.status == .completed }
                #expect(calls(a) == [terms])
            }
        }
    }

    @Test func pauseRequiresNewConditionsAndTheSameSession() throws {
        let a = try create()
        try flag("wait")
        try runner.approve(a, topUpOff: true)
        let active = try wait(a) { $0.review?.turns.first?.delivery == .accepted }
        try runner.stop(active, cancel: false)
        try flag("wait", enabled: false)
        let stopped = try store.job(a.id)
        #expect(stopped.status == .paused && stopped.review?.turns.first?.delivery == .unknown)
        #expect(throws: Failure.self) { try runner.approve(stopped, topUpOff: true) }
        #expect(calls(a) == [terms])
        _ = try store.local(tool: .append, id: a.id, text: "Swift")
        try runner.approve(store.job(a.id), topUpOff: true)
        let end = try wait(a) { $0.status == .completed }
        #expect(end.sessionID == active.sessionID && calls(a) == [terms, "Swift"])
        #expect(end.review?.turns.first?.search == nil && end.review?.turns.last?.search?.status == .verified)
    }

    @Test func textFollowUpRequiresTheOriginalRegistrationBeforeReceipt() throws {
        let job = try create()
        try runner.approve(job, topUpOff: true)
        let done = try wait(job) { $0.status == .completed }
        let next = ["key": "follow", "id": done.id, "text": "another search"]
        try store.configure(nil, for: .grok)
        #expect(send(.append, next).isError)
        let replacement = Registration(login: account.login, model: account.model, effort: account.effort, root: nil)
        try store.configure(replacement, for: .grok)
        #expect(send(.append, next).isError)
        let saved = try Store(paths).job(done.id)
        #expect(saved.status == .completed && saved.review?.pending == nil)
        #expect(saved.messages == done.messages && calls(done) == [terms])
        try store.configure(nil, for: .grok)
        try store.configure(account, for: .grok)
        #expect(!send(.append, next).isError)
        #expect(try store.job(done.id).review?.pending?.text == "another search")
    }

    @Test func followUpWaitsForSeparateApproval() throws {
        try flag("wait")
        let a = try create()
        try runner.approve(a, topUpOff: true)
        _ = try wait(a) { $0.review?.turns.first?.delivery == .accepted }
        _ = try store.local(tool: .append, id: a.id, text: "second")
        let pending = try store.job(a.id)
        #expect(pending.review?.pending?.text == "second")
        #expect(throws: Failure.self) { try runner.approve(pending, topUpOff: true) }
        try flag("wait", enabled: false)
        let done = try wait(a) { $0.status == .completed }
        #expect(done.review?.pending?.text == "second" && calls(a) == [terms])
        try runner.stop(done, cancel: true)
        #expect(try store.job(a.id).review?.turns.first?.search?.status == .verified)
        #expect(!send(.detail, ["id": a.id]).text.contains("second"))
    }
}
