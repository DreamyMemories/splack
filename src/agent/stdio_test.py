#!/usr/bin/env python3
"""Runs the built server over stdio against fake helpers. Offline; no accounts.

usage: python3 stdio_test.py PATH_TO_SPLACK_MCP
"""
import json, os, queue, shutil, subprocess, sys, tempfile, threading, time
from pathlib import Path

META = {"io.modelcontextprotocol/protocolVersion": "2026-07-28",
        "io.modelcontextprotocol/clientCapabilities": {"extensions": {"io.modelcontextprotocol/events": {}}}}
SUB = "io.modelcontextprotocol/subscriptionId"
ROOM = {"provider": "slack", "room": "C123"}
ALLOW = ["--allow", "slack:C123", "--allow", "google:spaces/A", "--interval", "15"]

FAKE = r'''#!PYTHON
import json, os, sys, time
from pathlib import Path
home = Path(sys.argv[0]).resolve().parent
name = Path(sys.argv[0]).name
text = sys.stdin.read()
with open(home / "log", "a") as log:
    log.write(json.dumps({"name": name, "args": sys.argv[1:], "text": text, "env": sorted(os.environ), "pid": os.getpid()}) + "\n")
state = json.loads((home / "state.json").read_text())
if name == "splack-review":
    plan = state["review"]
    if plan == "wait": time.sleep(60)
    print(json.dumps(plan) if isinstance(plan, dict) else plan)
elif sys.argv[1] == "list":
    print(json.dumps({"error": "", "messages": [], "rooms": [{"id": "C123", "name": "support", "dm": False}, {"id": "C777", "name": "private-room", "dm": False}]}))
else:
    print(json.dumps({"error": state.get("error", ""), "rooms": [], "messages": state["messages"]}))
'''


def post(second, text="secret body", **extra):
    ts = f"{second}.000100"
    return {"author": "Maya Chen", "user": "U2", "ts": ts, "thread": ts, "time": "14:02", "text": text, "mine": False,
            "mentioned": False, "participating": False, "replies": 0, "reactions": [], "files": [], "room": "", **extra}


class Server:
    def __init__(self, binary, args, env=None):
        self.p = subprocess.Popen([str(binary), *args], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
        self.lines, self.held, self.count = queue.Queue(), [], 0
        threading.Thread(target=self.read, daemon=True).start()

    def read(self):
        for line in self.p.stdout:
            self.lines.put(json.loads(line))  # Anything but JSON on stdout fails the test.
        self.lines.put(None)

    def raw(self, data):
        self.p.stdin.write(data)
        self.p.stdin.flush()

    def send(self, method, params=None, id=None, modern=True):
        m = {"jsonrpc": "2.0", "method": method, "params": {**(params or {}), **({"_meta": META} if modern else {})}}
        if id is not None: m["id"] = id
        self.raw(json.dumps(m).encode() + b"\n")

    def wait(self, want, seconds=10):
        for i, m in enumerate(self.held):
            if want(m): return self.held.pop(i)
        end = time.time() + seconds
        while (left := end - time.time()) > 0:
            try: m = self.lines.get(timeout=left)
            except queue.Empty: break
            assert m is not None, "server stopped: " + self.p.stderr.read().decode()
            if want(m): return m
            self.held.append(m)
        raise AssertionError(f"no answer; held {self.held}")

    def ask(self, method, params=None, seconds=10, modern=True):
        self.count += 1
        id = self.count
        self.send(method, params, id, modern)
        return self.wait(lambda m: m.get("id") == id, seconds)

    def tool(self, name, seconds=10, **args):
        r = self.ask("tools/call", {"name": name, "arguments": args}, seconds)["result"]
        return r.get("structuredContent") or r["content"][0]["text"]

    def event(self, kind, stream, seconds=10):
        return self.wait(lambda m: m.get("method") == f"notifications/events/{kind}" and m["params"]["_meta"][SUB] == stream, seconds)["params"]

    def follow(self, id, name="message.received", **extra):
        self.send("events/stream", {"name": name, "arguments": ROOM, **extra}, id)

    def close(self, seconds=5):
        self.p.stdin.close()
        assert self.p.wait(seconds) == 0


def alive(pid):
    try: os.kill(pid, 0)
    except ProcessLookupError: return False
    return True


# Answers bound reads as the Slack helper does: slot first, then account, and no data for another account.
BOUND = r'''#!PYTHON
import json, os, sys, time
from pathlib import Path
home, args = Path(sys.argv[0]).resolve().parent, sys.argv[1:]
with open(home / "log", "a") as log: log.write(json.dumps({"name": Path(sys.argv[0]).name, "args": args, "env": sorted(os.environ)}) + "\n")
slot = args.pop(0) if args[0].startswith("--slot=") else "--slot=slack"
account = args.pop(0) if args[0].startswith("--account=") else ""
state = json.loads((home / "state.json").read_text())
owner = state["owners"].get(slot[7:])
reply = {"error": "", "rooms": [], "messages": []}
if account != f"--account={owner}":
    reply.update(error="Account of Maya Chen changed", accountChanged=True)
elif args == ["list"]:
    reply.update(account=owner, accountName="Hidden Workspace", people=[{"id": "U9", "name": "Hidden Person"}],
                 rooms=[{"id": "C123", "name": "support", "dm": False}, {"id": "C777", "name": "private-room", "dm": False}])
elif args[0] in ("history", "replies"):
    reply.update(account=owner, readRoom=args[1], messages=state["messages"])
else:
    sys.exit("not a read")
reply.update(state.get("odd", {}))
print(json.dumps(reply))
'''


def read_only(home, server, step):
    mine, other = "a1" * 16, "b2" * 16
    base = int(time.time()) - 600
    root = post(base, "root text")
    thread = [root, post(base + 1, "reply text", thread=root["ts"])]
    def state(**s): (home / "state.json").write_text(json.dumps({"owners": {"slack": mine, "slack:3": other}, "messages": thread, **s}))
    def log(): return [json.loads(l) for l in (home / "log").read_text().splitlines()]
    def options(slot, key): return ["--read-only", f"--slot={slot}", f"--account={key}", "--allow", "slack:C123"]
    for name in ("slack", "google", "splack-review"):
        (home / name).write_text(BOUND.replace("PYTHON", sys.executable))
        (home / name).chmod(0o755)
    (home / "log").write_text("")
    state()

    step("read-only: unsafe combinations exit with 2 and don't repeat the key")
    good = options("slack", mine)
    for bad in (good[1:], good[:1] + good[2:], good[:2] + good[3:], good[:3], good + ["--demo"], good + ["--interval", "30"],
                good + good[3:], good + ["--allow", "slack:C777"], good + ["--allow", "google:spaces/A"], good + [good[0]], good + [good[1]], good + [good[2]],
                options("slack:1", mine), options("slack:9", mine), options("google", mine), options("slack", mine.upper()), options("slack", mine[1:])):
        r = subprocess.run([server, *bad], capture_output=True, stdin=subprocess.DEVNULL, timeout=10)
        assert (r.returncode, r.stdout) == (2, b"") and b"usage" in r.stderr, bad
        assert mine.encode() not in r.stderr and mine.upper().encode() not in r.stderr
    assert not log()

    for modern in (True, False):
        for slot, key in (("slack", mine), ("slack:3", other)):
            step(f"read-only: {'current' if modern else 'older'} handshake, {slot}")
            (home / "log").write_text("")
            state()
            s = Server(server, list(reversed(options(slot, key)[:3])) + ["--allow", "slack:C123"], {**os.environ, "SLACK_TOKEN": "not-real"})
            seen = []
            def ask(method, params=None):
                seen.append(s.ask(method, params, modern=modern))
                return seen[-1]
            def tool(name, **args):
                r = ask("tools/call", {"name": name, "arguments": args})
                return r["result"].get("structuredContent") or r["result"]["content"][0]["text"] if "result" in r else r["error"]
            if modern:
                assert "extensions" not in ask("server/discover")["result"]["capabilities"]
            else:
                r = ask("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "t", "version": "1"}})
                assert r["result"]["protocolVersion"] == "2025-06-18" and "extensions" not in r["result"]["capabilities"]
                s.send("notifications/initialized", modern=False)
            assert [t["name"] for t in ask("tools/list")["result"]["tools"]] == ["diagnostics", "list_rooms", "read_history", "read_thread"]
            for method in ("events/list", "events/stream"):
                assert ask(method, {"name": "message.received", "arguments": ROOM})["error"]["code"] == -32601
            for name in ("send_message", "reply_in_thread", "draft_message", "review"):
                assert "unknown tool" in json.dumps(tool(name, **ROOM, thread=root["ts"], text="Hi"))
            assert "hasn't allowed" in tool("read_history", provider="slack", room="C777")
            assert "hasn't allowed" in tool("read_history", provider="google", room="spaces/A")
            r = tool("diagnostics")
            assert r["mode"] == "read_only" and not r["providers"][0]["checked"] and not log()

            lead = ([] if slot == "slack" else [f"--slot={slot}"]) + [f"--account={key}"]
            assert tool("diagnostics", check=True)["providers"][0]["status"] == "ok"
            assert tool("list_rooms")["rooms"] == [{"provider": "slack", "room": "C123", "name": "support", "direct_message": False, "found": True}]
            assert len(tool("read_history", **ROOM)["messages"]) == 2
            assert len(tool("read_thread", **ROOM, thread=root["ts"])["messages"]) == 2
            assert [(l["name"], l["args"]) for l in log()] == [("slack", lead + rest) for rest in (["list"], ["list"], ["history", "C123"], ["replies", "C123", root["ts"]])]
            assert all("SLACK_TOKEN" not in l["env"] for l in log())
            told = json.dumps(seen)
            for private in (mine, other, "Hidden", "C777", "private-room", "slack:3"): assert private not in told, private

            def refused(word):
                n = len(seen)
                r = tool("list_rooms")
                assert not r["rooms"][0]["found"] and r["unavailable"][0]["status"] == word, r
                assert tool("diagnostics", check=True)["providers"][0]["status"] == word
                nothing(n)
            def nothing(n):
                for private in ("Maya", "root text", "reply text", "elsewhere text", "support", "C777", "Hidden", mine, other): assert private not in json.dumps(seen[n:]), private

            state(owners={"slack": other, "slack:3": mine})
            refused("account_changed")
            for name, args in (("read_history", ROOM), ("read_thread", {**ROOM, "thread": root["ts"]})):
                n = len(seen)
                assert "couldn't confirm" in tool(name, **args)
                nothing(n)
                # A reply that reports a change isn't used, whatever else it holds.
                state(odd={"error": "", "accountChanged": True})
                assert "couldn't confirm" in tool(name, **args)
                state(odd={"messages": [{**root, "room": "C777"}]})
                assert "usable answer" in tool(name, **args)
                for wrong in ("", "C777"):
                    state(odd={"readRoom": wrong})
                    assert "usable answer" in tool(name, **args)
                for wrong in ("", "c3" * 16):
                    state(odd={"account": wrong})
                    assert "couldn't confirm" in tool(name, **args)
                nothing(n)
                state(owners={"slack": other, "slack:3": mine})
            for odd in ({"account": "c3" * 16}, {"account": ""}): state(odd=odd); refused("account_changed")
            state(odd={"account": "", "error": "offline"})
            refused("network")
            state(odd={"error": "offline"})
            refused("network")
            state(odd={"error": "Private explanation", "errorCode": "signed_out"})
            refused("signed_out")
            n = len(seen)
            assert "isn't signed in" in tool("read_history", **ROOM)
            assert "isn't signed in" in tool("read_thread", **ROOM, thread=root["ts"])
            nothing(n)
            state(odd={"roomsTruncated": True})
            refused("bad_response")
            state(odd={"rooms": [{"id": "C123", "name": "support"}, {"id": "C123", "name": "Hidden"}]})
            refused("bad_response")
            state(messages=[post(base + 5, "elsewhere text")])
            n = len(seen)
            assert "usable answer" in tool("read_thread", **ROOM, thread=root["ts"])
            nothing(n)

            n = len(log())
            time.sleep(1)
            assert len(log()) == n and not s.held, "nothing should run or arrive by itself"
            s.close()
    assert {l["name"] for l in log()} == {"slack"}



def main():
    binary = Path(sys.argv[1]).resolve()
    with tempfile.TemporaryDirectory() as d:
        home = Path(d).resolve()
        server = home / "splack-mcp"
        shutil.copy(binary, server)
        run(home, server)
    print("ok: all stdio checks passed")


def run(home, server):
    def step(name): print("-", name, flush=True)
    def log(): return [json.loads(l) for l in (home / "log").read_text().splitlines()] if (home / "log").exists() else []
    def state(**s): (home / "state.tmp").write_text(json.dumps(s)); os.replace(home / "state.tmp", home / "state.json")
    def wait_log(n):
        end = time.time() + 10
        while len(log()) < n:
            assert time.time() < end, "helper did not start"
            time.sleep(0.02)
        return log()[-1]

    step("bad options exit with 2 and say nothing on stdout")
    for bad in (["--allow", "slack:general"], ["--demo", "--allow", "slack:C123"], ["--yes"]):
        r = subprocess.run([server, *bad], capture_output=True, stdin=subprocess.DEVNULL)
        assert (r.returncode, r.stdout) == (2, b"") and b"usage" in r.stderr

    step("off by default")
    s = Server(server, [])
    assert "extensions" not in s.ask("server/discover")["result"]["capabilities"]
    assert [t["name"] for t in s.ask("tools/list")["result"]["tools"]] == ["diagnostics"]
    assert s.tool("diagnostics", check=True)["mode"] == "off"
    s.close()

    step("missing helpers are reported, not fatal")
    s = Server(server, ALLOW)
    assert "isn't installed" in s.tool("read_history", **ROOM)
    r = s.tool("send_message", **ROOM, text="Hi")
    assert r["status"] == "not_sent", r
    assert s.tool("diagnostics")["review_helper_installed"] is False
    s.close()
    assert not log()

    for name in ("slack", "google", "splack-review"):
        (home / name).write_text(FAKE.replace("PYTHON", sys.executable))
        (home / name).chmod(0o755)
    link = home / "elsewhere" / "splack-mcp"
    link.parent.mkdir()
    link.symlink_to(server)
    base = int(time.time()) - 600
    messages = [post(base + i, f"message {i}") for i in range(3)]
    state(messages=messages, review={"error": "", "sent": True, "cancelled": False})

    step("tools reach only the right helper with the right arguments")
    s = Server(link, ALLOW, {**os.environ, "SLACK_TOKEN": "not-real", "DYLD_FALLBACK_LIBRARY_PATH": "/nowhere", "CLIENT_SECRET": "x"})
    assert "io.modelcontextprotocol/events" in s.ask("server/discover")["result"]["capabilities"]["extensions"]
    r = s.tool("read_history", **ROOM, limit=2)
    assert [m["text"] for m in r["messages"]] == ["message 1", "message 2"]
    assert log()[-1]["name"] == "slack" and log()[-1]["args"] == ["history", "C123"]
    assert not {"SLACK_TOKEN", "CLIENT_SECRET", "DYLD_FALLBACK_LIBRARY_PATH"} & set(log()[-1]["env"])
    rooms = s.tool("list_rooms")
    assert "private-room" not in json.dumps(rooms) and rooms["rooms"][0]["name"] == "support"
    s.tool("read_thread", provider="google", room="spaces/A", thread="spaces/A/threads/T")
    assert log()[-1]["name"] == "google" and log()[-1]["args"] == ["replies", "spaces/A", "spaces/A/threads/T"]
    n = len(log())
    assert "hasn't allowed" in s.tool("read_history", provider="slack", room="C777")
    assert "hasn't allowed" in s.tool("send_message", provider="slack", room="C777", text="Hi")
    assert "no argument" in s.tool("send_message", **ROOM, text="Hi", confirmed=True)
    assert s.tool("draft_message", **ROOM, text="Hi")["sent"] is False
    assert len(log()) == n

    step("every write goes through review, with the exact text on stdin")
    words = "Hi $(whoami) `id` \"é\" 👩‍💻\n--flag "
    assert s.tool("send_message", **ROOM, text=words)["status"] == "sent"
    assert (log()[-1]["name"], log()[-1]["args"], log()[-1]["text"]) == ("splack-review", ["slack", "C123"], words)
    ts = messages[0]["ts"]
    state(messages=messages, review={"error": "", "sent": False, "cancelled": True})
    assert s.tool("reply_in_thread", **ROOM, thread=ts, text="Yes")["status"] == "declined"
    assert log()[-1]["args"] == ["slack", "C123", ts]
    for odd in ("", "sent!", {"error": "lost connection", "sent": False, "cancelled": False}, {"sent": True}):
        state(messages=messages, review=odd)
        assert s.tool("send_message", **ROOM, text="Hi")["status"] == "unconfirmed"
    assert not [l for l in log() if l["name"] != "splack-review" and l["args"][0] not in ("history", "replies", "list")]

    step("reads work while a review is open, and cancelling closes it")
    state(messages=messages, review="wait")
    n = len(log())
    s.send("tools/call", {"name": "send_message", "arguments": {**ROOM, "text": "Hi"}}, "open")
    pid = wait_log(n + 1)["pid"]
    assert len(s.tool("read_history", **ROOM)["messages"]) == 3
    assert "still waiting" in s.tool("send_message", **ROOM, text="Again")
    s.send("notifications/cancelled", {"requestId": "open"})
    end = time.time() + 5
    while alive(pid): assert time.time() < end, "review still open"; time.sleep(0.05)
    assert not any(m.get("id") == "open" for m in s.held)

    step("bad and oversized input doesn't stop the server")
    s.raw(b"{nope\n\n" + b"x" * 1_200_000 + b"\n")
    assert s.wait(lambda m: m.get("error", {}).get("code") == -32700)
    assert s.wait(lambda m: m.get("error", {}).get("code") == -32600)
    assert s.ask("tools/list")["result"]["tools"]

    step("closing stdin stops the server and an open review")
    n = len(log())
    s.send("tools/call", {"name": "send_message", "arguments": {**ROOM, "text": "Hi"}}, "open")
    pid = wait_log(n + 1)["pid"]
    s.close()
    assert not alive(pid)

    step("a new message is pushed once, without its text (about 30 seconds)")
    state(messages=messages, review="")
    s = Server(server, ALLOW)
    s.follow("a")
    s.follow("b", "mention.received")
    first = s.event("active", "a")
    assert first["truncated"] is False and first["heartbeatMs"] == 30000
    s.event("active", "b")
    n = len(log())
    messages.append(post(int(time.time()) + 1, "@you secret", mentioned=True))
    state(messages=messages, review="")
    e = s.event("event", "a", 20)
    assert e["eventId"] == f"message.received:slack:C123:{messages[-1]['ts']}" and e["data"]["mentions_user"] is True
    assert "secret" not in json.dumps(e) and "Maya" not in json.dumps(e)
    assert s.event("event", "b")["name"] == "mention.received"
    assert len(log()) == n + 1, "streams on one room should share a check"
    saved = e["cursor"]
    s.send("notifications/cancelled", {"requestId": "b"})
    beat = s.event("heartbeat", "a", 25)
    assert beat["cursor"]
    assert not [m for m in s.held if m.get("method") == "notifications/events/event"]
    s.send("notifications/cancelled", {"requestId": "a"})
    s.close()

    step("a restarted server resumes from the saved cursor")
    messages.append(post(int(time.time()), "while away"))
    state(messages=messages, review="")
    s = Server(server, ALLOW)
    s.follow(7, cursor=saved, maxAgeMs=3_600_000)
    assert s.event("active", 7)["truncated"] is False
    assert s.event("event", 7)["data"]["message"] == messages[-1]["ts"]
    s.follow(8)
    s.event("active", 8)
    assert not [m for m in s.held if m.get("method") == "notifications/events/event"]
    s.close()

    step("a failing provider is reported on the stream")
    state(messages=[], error="rate limited by Slack (Maya's room); retry after 60s", review="")
    s = Server(server, ALLOW)
    s.follow(1)
    e = s.event("error", 1)
    assert e["error"]["data"]["reason"] == "rate_limited" and "Maya" not in json.dumps(e)
    s.close()

    step("the demo pushes events and starts no helper")
    n = len(log())
    s = Server(server, ["--demo"])
    s.send("events/stream", {"name": "message.received", "arguments": {"provider": "slack", "room": "CDEMO1"}}, 1)
    s.event("active", 1)
    assert s.event("event", 1)["data"]["room"] == "CDEMO1"
    s.count = 10
    assert s.tool("send_message", provider="slack", room="CDEMO1", text="Hi")["status"] == "demo"
    h = s.tool("read_history", provider="google", room="spaces/DEMO")["messages"]
    assert len(s.tool("read_thread", provider="google", room="spaces/DEMO", thread=h[0]["thread"])["messages"]) == 2
    s.close()
    assert len(log()) == n

    read_only(home, server, step)

    step("the older handshake works")
    s = Server(server, ALLOW)
    r = s.ask("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "t", "version": "1"}}, modern=False)
    assert r["result"]["protocolVersion"] == "2025-11-25"
    s.send("notifications/initialized", modern=False)
    assert len(s.ask("tools/list", modern=False)["result"]["tools"]) == 7
    s.close()


if __name__ == "__main__":
    main()
