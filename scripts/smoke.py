"""Offline integration checks for the packaged app, socket and stdio CLI."""
from concurrent.futures import ThreadPoolExecutor
import contextlib
import json
import os
from pathlib import Path
import plistlib
import shlex
import select
import socket
import sqlite3
import stat
import subprocess
import sys
import tempfile
import time
import uuid

APP = Path(sys.argv[1] if len(sys.argv) > 1 else ".build/Bacchetta.app").resolve() / "Contents"
SERVICE = [APP / "MacOS/BacchettaMenu", "--headless"]
CLI = APP / "Helpers/bacchetta"


def rpc(method, params, number=1):
    return dict(jsonrpc="2.0", id=number, method=method, params=params)


def call(env, thread, name, args, error=False):
    params = dict(name=name, arguments=args)
    if thread is not None:
        params["_meta"] = {"threadId": thread}
    inputs = [
        rpc("initialize", {"protocolVersion": "2025-06-18", "_meta": {"threadId": "ignored"}}),
        {"jsonrpc": "2.0", "method": "notifications/initialized"},
        rpc("tools/list", {}, 2),
        rpc("tools/call", params, "test"),
    ]
    result = subprocess.run([CLI], env=env, capture_output=True, text=True, check=True,
                            input="".join(json.dumps(row) + "\n" for row in inputs), timeout=8)
    assert not result.stderr
    init, tools, reply = map(json.loads, result.stdout.splitlines())
    assert init["result"]["protocolVersion"] == "2025-06-18"
    definitions = {t["name"]: t["inputSchema"] for t in tools["result"]["tools"]}
    assert name in definitions
    assert "codex" in definitions["create_task"]["properties"]["agent"]["enum"]
    assert "agy,codex" in definitions["request_reviews"]["properties"]["agents"]["enum"]
    assert set(definitions["request_implementation"]["required"]) == {"agent", "text", "key", "targets", "criteria"}
    assert set(definitions["request_apply"]["properties"]) == {"id", "key", "revision"}
    assert set(definitions["mark_read"]["required"]) == {"id", "readVersion"}
    assert "implementation" in definitions["get_context"]["properties"]["topic"]["enum"]
    assert reply["id"] == "test" and reply["result"]["isError"] == error
    text = reply["result"]["content"][0]["text"]
    return text if error else json.loads(text)


def shared_session(env, ta, tb):
    # Each call has its own identity, even within one stdio process.
    inputs = [
        rpc("initialize", {"protocolVersion": "2025-06-18", "_meta": {"threadId": "A"}}),
        {"jsonrpc": "2.0", "method": "notifications/initialized"},
    ]
    for n, meta in enumerate([{"threadId": "A"}, {"threadId": "B"}, {"sessionId": "A"}, {}], 2):
        inputs.append(rpc("tools/call", {"name": "list_tasks", "_meta": meta}, n))
    inputs.append(dict(jsonrpc="2.0", method="tools/call",
                       params=dict(name="finish_mock", arguments=ta, _meta={"threadId": "A"})))
    result = subprocess.run([CLI], env=env, capture_output=True, text=True, check=True,
                            input="".join(json.dumps(row) + "\n" for row in inputs), timeout=8)
    responses = list(map(json.loads, result.stdout.splitlines()))
    assert [r["id"] for r in responses] == [1, 2, 3, 4, 5]
    for response, expected in zip(responses[1:3], [ta, tb]):
        items = json.loads(response["result"]["content"][0]["text"])["items"]
        assert [item["id"] for item in items] == [expected["id"]]
    assert all(row["result"]["isError"] for row in responses[3:])


@contextlib.contextmanager
def running(env):
    endpoint = Path(env["BACCHETTA_HOME"]) / "app.sock"
    proc = subprocess.Popen(SERVICE, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        for _ in range(100):
            assert proc.poll() is None, proc.stderr.read().decode()
            if endpoint.is_socket():
                with socket.socket(socket.AF_UNIX) as client:
                    if client.connect_ex(str(endpoint)) == 0:
                        break
            time.sleep(.05)
        else:
            raise TimeoutError("app startup")
        yield
    finally:
        proc.terminate()
        out, err = proc.communicate(timeout=4)
        assert not out and not err


def rejected(env):
    result = subprocess.run(SERVICE, capture_output=True, env=env, timeout=4)
    assert result.returncode == 1 and result.stderr and not result.stdout


def exercise_hooks(env, database):
    def disconnected(chat):
        # Close the read end before launch: the CLI cannot deliver this delta.
        read_end, write_end = os.pipe()
        os.close(read_end)
        data = dict(hook_event_name="UserPromptSubmit", session_id=chat, prompt="X 検索")
        with os.fdopen(write_end, "wb") as sink:
            subprocess.run([CLI, "hook"], env=env, input=json.dumps(data), text=True,
                           stdout=sink, stderr=subprocess.PIPE, timeout=6)

    def hook(chat, prompt="", **params):
        data = dict(hook_event_name="UserPromptSubmit", session_id=chat, prompt=prompt)
        data.update(params)
        result = subprocess.run([CLI, "hook"], env=env, input=json.dumps(data), text=True,
                                capture_output=True, check=True, timeout=6)
        assert not result.stderr
        obj = json.loads(result.stdout)
        if not obj:
            return {}
        out = obj["hookSpecificOutput"]
        assert out["hookEventName"] == data["hook_event_name"]
        return json.loads(out["additionalContext"].splitlines()[-1])

    assert not hook("topic", "X 検索")  # App is offline.
    skill = dict(name="検証", purpose="用途", requires="必要な能力", steps="手順の本文", result="返す結果")
    entries = [dict(memory=dict(scope=scope, text=scope + "-preference"))
               for scope in ("common", "search", "review")] + [dict(skill={"_0": skill})]
    entries.append(dict(memory=dict(scope="implementation", text="implementation-preference")))
    with contextlib.closing(sqlite3.connect(database)) as db, db:
        for entry in entries:
            db.execute("INSERT INTO library(version, content) VALUES(1, ?)", (json.dumps(entry),))
    with running(env):
        assert not hook(None, "レビュー")
        assert not hook("topic", "レビュー", thread_id="other")
        assert not hook("topic", "レビュー", agent_id="child")
        assert not hook("topic", "レビュー", hook_event_name="Stop")
        assert not hook("topic", "レビュー", hook_event_name="SessionStart", source="resume")
        assert not hook("topic", "X" * 1_048_577)
        first = hook("topic", "Ｘ で検索。discard-prompt-fixture")
        assert [row["ref"] for row in first["added"]] == ["m1.1", "m2.1", "s4.1"]
        assert set(first["added"][-1]) == {"ref", "name", "purpose"}
        assert not hook("topic", "X 検索")
        disconnected("retry")
        assert hook("retry", "X 検索") == first
        assert not hook("retry", "X 検索")
        # Another chat can finish while the first client still owes a receipt.
        with socket.socket(socket.AF_UNIX) as slow:
            slow.settimeout(5)
            slow.connect(str(database.parent / "app.sock"))
            frame = json.dumps(dict(thread="slow", tool="get_context", arguments=dict(topic="search"))).encode()
            slow.sendall(len(frame).to_bytes(4, "big") + frame)
            with slow.makefile("rb") as stream:
                length = int.from_bytes(stream.read(4), "big")
                assert json.loads(json.loads(stream.read(length))["text"]) == first
                assert hook("independent", "X 検索") == first
                assert not select.select([slow], [], [], 0)[0]
        assert hook("slow", "X 検索") == first
        for chat, prompt, scopes in [
                ("combined", "実装してから別の担当にレビューしてもらって", {"common", "review", "implementation"}),
                ("with-search", "X 検索してから修正して", {"common", "search", "implementation"}),
                ("all", "X で検索して実装とレビュー", {"common", "search", "review", "implementation"})]:
            items = hook(chat, prompt)["added"]
            assert {row["scope"] for row in items if "memory" in row} == scopes
            assert len(items) == len(scopes) + 1 and not hook(chat, prompt)
        assert hook("topic", "この変更、リリースして大丈夫？") == {
            "added": [dict(memory="review-preference", scope="review", ref="m3.1")]}
        assert [i["ref"] for i in hook("other-topic", "Codex でレビュー")["added"]] == ["m1.1", "m3.1", "s4.1"]
        with ThreadPoolExecutor(max_workers=4) as pool:
            same = list(pool.map(lambda _: hook("simultaneous", "レビュー"), range(4)))
        assert sum(bool(change) for change in same) == 1
        call(env, None, "get_context", dict(topic="review"), error=True)
        call(env, "topic", "get_context", dict(topic="search", restore="reset"), error=True)
        call(env, "topic", "get_context", dict(topic="review", text="reject"), error=True)
        call(env, "topic", "read_skill", dict(ref="m1.1"), error=True)
        opened = call(env, "topic", "read_skill", dict(ref="s4.1"))
        assert opened["steps"] == skill["steps"]
        args = dict(key="using-skill", query="Swift", skill="s4.1")
        call(env, "other-topic", "search_x", args, error=True)
        task = call(env, "topic", "search_x", args)
        detail = call(env, "topic", "get_task", dict(id=task["id"]))
        assert detail["history"][0]["text"] == "Swift"
        assert detail["skills"] == [dict(name="検証", ref="s4.1", number=1)]
        assert "preference" not in str(detail) and skill["steps"] not in str(detail)
        assert call(env, "topic", "get_context", dict(topic="both")) == {}
        assert hook("topic", "この修正は実装をお願い") == {
            "added": [dict(memory="implementation-preference", scope="implementation", ref="m5.1")]}
        assert not call(env, "topic", "get_context", dict(topic="implementation"))
    with contextlib.closing(sqlite3.connect(database)) as db, db:
        assert b"discard-prompt-fixture" not in database.read_bytes()
        assert all("preference" not in s and "検証" not in s
                   for (s,) in db.execute("SELECT state FROM shared_versions"))
        db.execute("DELETE FROM library WHERE id=2")
        db.execute("UPDATE library SET version=2 WHERE id=4")
    with running(env):
        disconnected("retry")
        recovered = hook("retry", "X 検索")
        assert recovered["removed"] == ["m2.1"] and recovered["changed"][0]["replaces"] == "s4.1"
        assert not hook("retry", "X 検索")
        delta = hook("topic", "X で検索")
        assert delta["removed"] == ["m2.1"] and delta["changed"][0]["replaces"] == "s4.1"
        assert "added" not in delta
        assert call(env, "topic", "search_x", args) == task
        call(env, "topic", "search_x", dict(args, key="outdated"), error=True)
        call(env, "topic", "read_skill", dict(ref="s4.2"))
        reset = hook("topic", hook_event_name="SessionStart", source="compact")
        assert reset["reset"] and [i["ref"] for i in reset["added"]] == ["m1.1", "s4.2"]
        call(env, "topic", "search_x", dict(args, key="unopened", skill="s4.2"), error=True)
        assert call(env, "no-hook", "get_context", dict(topic="review"))["added"]
        assert call(env, "no-hook", "create_task", dict(agent="claude", key="plain", text="確認"))["id"]
        assert not call(env, "no-hook", "get_context", dict(topic="review"))


def exercise_settings(root):
    # No app or database is needed to print settings. Test quoting across TOML, JSON and the shell.
    home = root / "test ' \" $HOME \\ data"
    env = dict(HOME=str(root), BACCHETTA_HOME=str(home), PATH="/usr/bin:/bin")
    info = plistlib.loads((APP / "Info.plist").read_bytes())

    def output(*args):
        return subprocess.check_output([CLI, *args], env=env, text=True, timeout=5).strip()

    assert output("--version") == info["CFBundleShortVersionString"]
    table, command, variables = output("config", "mcp").splitlines()
    assert table == "[mcp_servers.bacchetta]"
    helper = Path(json.loads(command.removeprefix("command = ")))
    assert helper.is_absolute() and helper.samefile(CLI)
    if "BacchettaOptApp" in info:
        assert helper == Path(info["BacchettaOptApp"]) / "Contents/Helpers/bacchetta"
    assert json.loads(variables.removeprefix("env = { BACCHETTA_HOME = ").removesuffix(" }")) == str(home)
    events = json.loads(output("config", "hooks"))["hooks"]
    assert set(events) == {"UserPromptSubmit", "SessionStart"}
    for groups in events.values():
        action = groups[0]["hooks"][0]["command"]
        assert shlex.split(action) == ["/usr/bin/env", f"BACCHETTA_HOME={home}", str(helper), "hook"]
    for bad in ("relative", str(home) + "\nnext"):
        result = subprocess.run([CLI, "config", "mcp"], env=dict(env, BACCHETTA_HOME=bad),
                                capture_output=True, timeout=5)
        assert result.returncode and not result.stdout
    assert not home.exists() and not (root / ".codex").exists()


def exercise(root):
    home = root / "data"
    env = dict(HOME=str(root), BACCHETTA_HOME=str(home), PATH="/usr/bin:/bin")
    endpoint = home / "app.sock"
    database = home / "history.sqlite"
    create = dict(agent="mock", key="first", text="確認", seconds="0")

    def invoke(*args, **kwargs):
        return call(env, *args, **kwargs)

    def wait_for(thread, task, status):
        for _ in range(60):
            job = invoke(thread, "get_task", task)
            if job["status"] == status:
                return job
            time.sleep(.05)
        raise TimeoutError(status)

    invoke("A", "create_task", create, error=True)
    assert not home.exists()
    with running(env):
        rejected(env)
        assert invoke("A", "list_agents", {}) == {"agents": []}
        invoke(None, "list_agents", {}, error=True)
        invoke("A", "create_task", dict(agent="codex", key="unregistered", text="確認"), error=True)
        invoke("A", "create_task", dict(agent="claude", key="a", text="確認"), error=True)
        for path, mode in [(home, 0o700), (endpoint, 0o600), (database, 0o600), (home / "app.lock", 0o600)]:
            assert stat.S_IMODE(path.stat().st_mode) == mode and path.stat().st_uid == os.geteuid()
        for bad in [None, 0, "", " "]:
            invoke(bad, "create_task", create, error=True)
        invoke("A", "create_task", dict(create, threadId="B"), error=True)
        assert not invoke("ignored", "list_tasks", {})["items"]
        with ThreadPoolExecutor() as pool:
            first = pool.submit(invoke, "A", "create_task", create)
            second = pool.submit(invoke, "B", "create_task", create)
            replay = pool.submit(invoke, "A", "create_task", create)
            a, b = first.result(), second.result()
            assert a == replay.result()
        ta, tb = dict(id=a["id"]), dict(id=b["id"])
        assert ta != tb
        session = wait_for("A", ta, "作業中")["sessionID"]
        assert wait_for("B", tb, "作業中")["sessionID"] != session
        shared_session(env, ta, tb)
        note = dict(ta, key="extra", text="補足")
        receipt = invoke("A", "append_task", note)
        invoke("A", "append_task", dict(note, text="別内容"), error=True)
        invoke("A", "create_task", dict(create, text="別内容"), error=True)
        invoke("A", "append_task", dict(key="other", text="追加"), error=True)
        for thread in ["B", "fork"]:
            for name, args in [("get_task", ta), ("append_task", note), ("finish_mock", ta), ("mark_read", ta)]:
                invoke(thread, name, args, error=True)
        invoke("B", "finish_mock", tb)
        assert invoke("B", "get_task", tb)["messages"] == ["確認"]
        assert invoke("A", "get_task", ta)["status"] == "作業中"
        timed = invoke("A", "create_task", dict(create, key="timer", seconds="1"))
        timer = dict(id=timed["id"])
        timed_session = wait_for("A", timer, "作業中")["sessionID"]

    # With both app and MCP processes gone the timer expires. The new app recovers it.
    time.sleep(1.1)
    with running(env):
        assert wait_for("A", timer, "完了")["sessionID"] == timed_session
        assert invoke("A", "get_task", ta)["sessionID"] == session
        invoke("A", "finish_mock", ta)
        assert invoke("A", "get_task", ta)["messages"] == ["確認", "補足"]
        version = invoke("A", "get_task", ta)["readVersion"]
        invoke("A", "mark_read", ta, error=True)
        invoke("A", "mark_read", dict(ta, readVersion="old"), error=True)
        invoke("B", "mark_read", dict(ta, readVersion=version), error=True)
        assert invoke("A", "get_task", ta)["unread"]
        invoke("A", "mark_read", dict(ta, readVersion=version))
        assert not invoke("A", "get_task", ta)["unread"]
        assert invoke("B", "get_task", tb)["unread"]
        assert invoke("A", "append_task", note) == receipt
        assert invoke("A", "create_task", create) == a
        auto = invoke("B", "create_task", dict(create, key="auto", seconds="1"))
        with contextlib.closing(sqlite3.connect(f"file:{database}?mode=ro", uri=True)) as db:
            for _ in range(60):
                row = db.execute("SELECT state FROM tasks WHERE id = ?", [auto["id"]]).fetchone()
                if json.loads(row[0])["status"] == "完了":
                    break
                time.sleep(.05)
            else:
                raise TimeoutError("automatic completion")
            assert db.execute("PRAGMA integrity_check").fetchone() == ("ok",)
        assert invoke("B", "get_task", dict(id=auto["id"]))["unread"]
        endpoint.chmod(0o666)
        invoke("A", "list_tasks", {}, error=True)
        endpoint.chmod(0o600)

    # A synthetic local registration lets the packaged MCP exercise the approval boundary.
    # The headless app has no action that can grant approval, so no CLI is launched.
    project = root / "project"
    project.mkdir()
    (project / "notes.md").write_text("local-only fixture")
    account = dict(id=str(uuid.uuid4()), model="claude-haiku-5-5", effort="low", root=str(project),
                   login=dict(binary="/test/cli", email="test@example.invalid", organization="demo", plan="pro"))
    with contextlib.closing(sqlite3.connect(database)) as db, db:
        db.execute("INSERT INTO settings VALUES ('claude', ?)", (json.dumps(account),))
    with running(env):
        info = invoke("A", "list_agents", {})
        assert info["agents"][0]["agent"] == "claude"
        assert "example.invalid" not in str(info) and str(project) not in str(info)
        request = dict(agent="claude", key="review", text="設計", files="notes.md")
        review = invoke("A", "create_task", request)
        target = dict(id=review["id"])
        (project / "notes.md").write_text("replacement")
        assert invoke("A", "create_task", request) == review
        invoke("A", "append_task", dict(target, key="append", text="質問"))
        invoke("A", "append_task", dict(target, key="spoof", text="質問", approved="true"), error=True)
        invoke("A", "finish_mock", target, error=True)
        invoke("fork", "get_task", target, error=True)
    with running(env):
        detail = invoke("A", "get_task", target)
        assert len(detail["history"]) == 2 and detail["task"]["waiting"]
        assert "local-only fixture" not in str(detail) and str(project) not in str(detail)
        with contextlib.closing(sqlite3.connect(database)) as db:
            state, = db.execute("SELECT state FROM tasks WHERE id=?", (target["id"],)).fetchone()
            assert "local-only fixture" in state and "replacement" not in state
            assert "sessionID" not in json.loads(state)

    # Only the local menu can authorize an implementation, tests or original file changes.
    (project / "book.py").write_text("title = 'local'\n")
    (project / "check.py").write_text("assert True\n")
    work = dict(key="implement", text="タイトルの変更", agent="claude",
                targets="book.py\nadd.txt", files="notes.md", test="check.py", criteria="互換性")
    with running(env):
        invoke(None, "request_implementation", work, error=True)
        invoke("A", "create_task", work, error=True)
        for bad in (dict(agent="grok"), dict(targets="../book.py"), dict(approved="true"),
                    dict(criteria=""), dict(test="book.py"), dict(command="test")):
            invoke("work", "request_implementation", dict(work, **bad), error=True)
        pending = invoke("work", "request_implementation", work)
        work_id = dict(id=pending["id"])
        info = invoke("work", "get_task", work_id)
        assert info["implementation"]["additions"] == ["add.txt"]
        assert not info["implementation"]["eligible"] and "result" not in info["implementation"]
        assert "replacement" not in str(info) and "title =" not in str(info)
        invoke("fork", "get_task", work_id, error=True)
        apply = dict(work_id, key="apply", revision=str(uuid.uuid4()))
        invoke("work", "request_apply", apply, error=True)
        invoke("other", "request_apply", apply, error=True)
        invoke("work", "append_task", dict(work_id, key="expand", text="追加", files="notes.md"), error=True)
        invoke("work", "finish_mock", work_id, error=True)
        assert (project / "book.py").read_text() == "title = 'local'\n"
        assert not (project / "add.txt").exists() and not (home / "work").exists()
    (project / "book.py").write_text("after request")
    with running(env):
        assert invoke("work", "request_implementation", work) == pending
        assert len(invoke("work", "list_tasks", {})["items"]) == 1
        assert invoke("work", "get_task", work_id) == info
        assert (project / "book.py").read_text() == "after request"
        with contextlib.closing(sqlite3.connect(database)) as db:
            state, = db.execute("SELECT state FROM tasks WHERE id=?", (pending["id"],)).fetchone()
            assert "title = 'local'" in state and "after request" not in state and "sessionID" not in json.loads(state)

    pair = dict(key="same-key", text="確認範囲を分けて指摘", files="notes.md")
    with running(env):
        invoke("pair", "request_reviews", pair, error=True)
        assert not invoke("pair", "list_tasks", {})["items"]
    google = dict(account, id=str(uuid.uuid4()), model="gemini-4-neon", effort="high",
                  login=dict(binary="/test/agy", email="a@example.invalid", organization="g1-pro-tier", plan="Google AI Pro"))
    with contextlib.closing(sqlite3.connect(database)) as db, db:
        db.execute("INSERT INTO settings VALUES ('agy', ?)", (json.dumps(google),))
    with running(env):
        agents = invoke("pair", "list_agents", {})["agents"]
        assert [a["agent"] for a in agents] == ["claude", "agy"]
        assert "example.invalid" not in str(agents) and str(project) not in str(agents)
        invoke(None, "request_reviews", pair, error=True)
        invoke("pair", "request_reviews", dict(pair, approved="true"), error=True)
        with ThreadPoolExecutor() as pool:
            requests = [pool.submit(invoke, "pair", "request_reviews", pair) for _ in range(4)]
            receipt = requests[0].result()
            assert all(f.result() == receipt for f in requests)
        assert len(invoke("pair", "list_tasks", {})["items"]) == 2
        c, g = receipt["tasks"]
        assert [c["agent"], g["agent"]] == ["claude", "agy"] and c["id"] != g["id"]
        (project / "notes.md").write_text("post-request change")
        for entry in [c, g]:
            target = dict(id=entry["id"])
            invoke("other", "get_task", target, error=True)
            invoke("fork", "append_task", dict(target, text="no", key="extra"), error=True)
            invoke("pair", "finish_mock", target, error=True)
        invoke("pair", "append_task", dict(id=c["id"], key="extra", text="旧形式のみ"))
        invoke("pair", "append_task", dict(id=g["id"], key="extra", text="旧形式のみ"), error=True)
    with running(env):
        assert invoke("pair", "request_reviews", pair) == receipt
        with contextlib.closing(sqlite3.connect(database)) as db:
            for task, peer, count in [(c, g, 2), (g, c, 1)]:
                detail = invoke("pair", "get_task", dict(id=task["id"]))
                assert detail["task"]["peerID"] == peer["id"] and len(detail["history"]) == count
                assert "replacement" not in str(detail) and "example.invalid" not in str(detail)
                row, = db.execute("SELECT state FROM tasks WHERE id=?", (task["id"],)).fetchone()
                assert "sessionID" not in json.loads(row) and "post-request change" not in row
                assert json.loads(row)["review"]["turns"][0]["materials"][0]["content"] == "replacement"
            assert db.execute("PRAGMA integrity_check").fetchone() == ("ok",)

    search = dict(key="x1", query="from:sample Swift since:2026-04-05 until:2026-04-06")
    with running(env):
        invoke("X", "search_x", search, error=True)
    grok = dict(id=str(uuid.uuid4()), model="grok-4.7", effort="medium",
                login=dict(binary="/test/grok", email="x@example.invalid", organization="grok-example", plan="SuperGrok"))
    with contextlib.closing(sqlite3.connect(database)) as db, db:
        db.execute("INSERT INTO settings VALUES ('grok', ?)", (json.dumps(grok),))
    with running(env):
        agents = invoke("X", "list_agents", {})["agents"]
        assert [a["agent"] for a in agents] == ["claude", "agy", "grok"]
        assert "example.invalid" not in str(agents)
        invoke(None, "search_x", search, error=True)
        invoke("X", "create_task", dict(key="x1", text="Swift", agent="grok"), error=True)
        for name in ("files", "diff", "history", "approved"):
            invoke("X", "search_x", dict(search, **{name: "notes.md"}), error=True)
        invoke("X", "search_x", dict(search, query="Swift\nnotes"), error=True)
        assert not invoke("X", "list_tasks", {})["items"]
        with ThreadPoolExecutor() as pool:
            results = [pool.submit(invoke, "X", "search_x", search) for _ in range(3)]
            first = results[0].result()
            assert all(result.result() == first for result in results)
        assert len(invoke("X", "list_tasks", {})["items"]) == 1
        other = invoke("other", "search_x", search)
        assert first["id"] != other["id"]
        invoke("X", "search_x", dict(search, query="changed"), error=True)
        invoke("other", "get_task", dict(id=first["id"]), error=True)
        invoke("other", "mark_read", dict(id=first["id"]), error=True)
        invoke("X", "append_task", dict(id=first["id"], key="x2", text="Swift", diff="notes.md"), error=True)
        invoke("X", "finish_mock", dict(id=first["id"]), error=True)
    with running(env):
        assert invoke("X", "search_x", search) == first
        detail = invoke("X", "get_task", dict(id=first["id"]))
        assert detail["model"] == "grok-4.7" and detail["task"]["waiting"]
        assert len(detail["history"]) == 1 and detail["history"][0]["text"] == search["query"]
        assert all(value not in str(detail) for value in ["example.invalid", "/test/grok", "local-only fixture"])
        with contextlib.closing(sqlite3.connect(database)) as db:
            state, = db.execute("SELECT state FROM tasks WHERE id=?", (first["id"],)).fetchone()
            assert "sessionID" not in json.loads(state)
            assert json.loads(state)["review"]["turns"][0]["materials"] == []
            assert db.execute("PRAGMA integrity_check").fetchone() == ("ok",)

    worker = dict(account, id=str(uuid.uuid4()), model="gpt-6.3-astra", effort="high",
                  login=dict(binary="/test/codex", email="c@example.invalid", organization="codex-test", plan="pro"))
    with contextlib.closing(sqlite3.connect(database)) as db, db:
        db.execute("INSERT INTO settings VALUES ('codex', ?)", (json.dumps(worker),))
    review = dict(agent="codex", key="one", text="設計の確認", files="notes.md")
    with running(env):
        agents = invoke("parent", "list_agents", {})["agents"]
        assert [a["agent"] for a in agents] == ["claude", "agy", "grok", "codex"]
        assert "example.invalid" not in str(agents) and str(home) not in str(agents)
        assert agents[-1]["model"] == worker["model"] and agents[-1]["effort"] == "high"
        for key in ("approved", "session", "model", "seconds"):
            invoke("parent", "create_task", dict(review, **{key: "invalid"}), error=True)
        task = invoke("parent", "create_task", review)
        assert invoke("parent", "create_task", review) == task
        another = invoke("elsewhere", "create_task", review)
        assert task["id"] != another["id"]
        invoke("fork", "get_task", dict(id=task["id"]), error=True)
        invoke("elsewhere", "append_task", dict(id=task["id"], key="two", text="再確認"), error=True)
        invoke("parent", "append_task", dict(id=task["id"], key="two", text="旧版も確認"))
        for selection in ("claude,codex", "agy,codex"):
            pair_args = dict(key=selection.replace(",", "-"), agents=selection, text="設計", files="notes.md")
            receipt = invoke("parent", "request_reviews", pair_args)
            assert [row["agent"] for row in receipt["tasks"]] == selection.split(",")
            assert invoke("parent", "request_reviews", pair_args) == receipt
        for selection in ("codex", "grok,codex", "codex,codex"):
            invoke("parent", "request_reviews", dict(key="bad", agents=selection, text="確認"), error=True)
    with running(env):
        assert invoke("parent", "create_task", review) == task
        read = invoke("parent", "get_task", dict(id=task["id"]))
        assert len(read["history"]) == 2 and read["task"]["waiting"]
        assert "example.invalid" not in str(read) and str(project) not in str(read)
        assert len(invoke("elsewhere", "get_task", dict(id=another["id"]))["history"]) == 1
        assert not (home / "codex").exists()  # No CLI launch before approval.
        assert len(invoke("parent", "list_tasks", {})["items"]) == 5

    exercise_hooks(env, database)
    endpoint.unlink()
    endpoint.write_text("keep")
    rejected(env)
    assert endpoint.read_text() == "keep"
    endpoint.unlink()
    endpoint.symlink_to(database)
    rejected(env)
    assert endpoint.is_symlink()
    endpoint.unlink()
    home.chmod(0o755)
    rejected(env)
    home.chmod(0o700)
    database.chmod(0o644)
    rejected(env)
    database.chmod(0o600)

    # Interrupt the connection after accepting a mutation. Count connections, never replay.
    with socket.socket(socket.AF_UNIX) as server:
        server.bind(str(endpoint))
        endpoint.chmod(0o600)
        server.listen()
        server.settimeout(5)
        with ThreadPoolExecutor() as pool:
            for name, args in [("create_task", create), ("append_task", note), ("request_reviews", pair),
                               ("search_x", search), ("request_implementation", work), ("request_apply", apply)]:
                future = pool.submit(invoke, "A", name, args, True)
                conn, _ = server.accept()
                with conn:
                    assert conn.recv(4096)
                assert "成否不明" in future.result()
                assert not select.select([server], [], [], .1)[0]


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Assertions required")
    with tempfile.TemporaryDirectory(dir="/private/tmp") as folder:
        exercise_settings(Path(folder))
        exercise(Path(folder))
    assert not Path(folder).exists()
    print("OK: settings, stdio, socket, permissions, isolation, paired reviews, Codex isolation, X search approval, replay, restart, no automatic retries, hooks, skills, implementation approvals")
