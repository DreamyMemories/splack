#!/usr/bin/env python3
"""Runs the built server, the review and fake helpers together. Offline; no accounts, no visible window.

usage: python3 review_test.py SPLACK_MCP REVIEW_PROBE SPLACK_REVIEW
"""
import json, os, shutil, subprocess, sys, tempfile, time
from pathlib import Path
from stdio_test import Server

FAKE = r'''#!PYTHON
import json, sys, time
from pathlib import Path
home = Path(sys.argv[0]).resolve().parent
name, args, text = Path(sys.argv[0]).name, sys.argv[1:], sys.stdin.read()
account = args.pop(0) if args and args[0].startswith("--account=") else None
plan = json.loads((home / "plan.json").read_text())
log = home / "log"
lists = log.read_text().count('"list"') if log.exists() else 0
with open(log, "a") as f: f.write(json.dumps([name, args, text, account]) + "\n")
reply = {"error": ""}
if args[0] == "list":
    reply.update({"account": "a" * 32, "rooms": [{"id": "C123", "name": "support", "dm": False}, {"id": "spaces/A", "name": "Team", "dm": False}]})
    reply.update(plan.get("list", {}))
    if lists: time.sleep(plan.get("slow_check", 0)); reply.update(plan.get("second", {}))
elif account != "--account=" + "a" * 32 or (plan.get("switch_at_send") and args[0] in ("reply", "send")):
    reply.update({"error": "account changed", "accountChanged": True})
elif args[0] == "replies":
    reply["messages"] = plan.get("messages", [])
    reply.update(plan.get("thread_info", {}))
else:
    time.sleep(plan.get("slow", 0))
    if "raw" in plan: print(plan["raw"]); sys.exit()
    reply["error"] = plan.get("send", "")
print(json.dumps(reply))
'''
TS = "1767045000.000100"
ROOT = [{"author": "Maya Chen", "ts": TS, "thread": TS, "text": "The export button does nothing."}]


def main():
    mcp, probe, real = (Path(a).resolve() for a in sys.argv[1:4])
    with tempfile.TemporaryDirectory() as d:
        home = Path(d).resolve()
        shutil.copy(mcp, home / "splack-mcp")
        shutil.copy(probe, home / "splack-review")
        for name in ("slack", "google"):
            (home / name).write_text(FAKE.replace("PYTHON", sys.executable))
            (home / name).chmod(0o755)
        run(home, real)
    print("ok: all review checks passed")


def run(home, real):
    def log(): return [json.loads(l) for l in (home / "log").read_text().splitlines()] if (home / "log").exists() else []

    def attempt(title, want, click="send", text="Hello", provider="slack", thread="", sends=0, reason="", **plan):
        print("-", title, flush=True)
        (home / "log").unlink(missing_ok=True)
        (home / "fake-helpers").write_text(click)
        (home / "plan.json").write_text(json.dumps(plan))
        room = "C123" if provider == "slack" else "spaces/A"
        s = Server(home / "splack-mcp", ["--allow", f"{provider}:{room}"])
        args = {"provider": provider, "room": room, "text": text, **({"thread": thread} if thread else {})}
        r = s.tool("reply_in_thread" if thread else "send_message", 40, **args)
        s.close()
        calls = [c for c in log() if c[1][0] in ("send", "reply")]
        if want == "refused": assert isinstance(r, str) and reason in r, r
        else: assert r["status"] == want and r["sent"] is (want == "sent") and reason in r["message"], r
        assert len(calls) == sends, calls
        if sends:
            command = ["reply", room, thread] if thread else ["send", room]
            assert calls == [[provider, command + ["--mentions="], text, "--account=" + "a" * 32]], calls
        return log()

    calls = attempt("approved: checked, checked again, then sent exactly once", "sent", sends=1, text='Hi $(id) "é" 👩‍💻\n<@U1> --x ')
    assert [c[1][0] for c in calls] == ["list", "list", "send"]
    calls = attempt("a thread reply resolves the thread first", "sent", thread=TS, messages=ROOT, sends=1)
    assert [c[1][0] for c in calls] == ["list", "replies", "list", "reply"]
    if len(sys.argv) > 4: shutil.copy(home / "review.png", sys.argv[4])
    attempt("a long message is scrolled, then sent whole", "sent", text="\n".join(f"line {i}" for i in range(200)), sends=1)
    attempt("declined", "declined", click="cancel")
    attempt("closed during the last check", "declined", click="close", slow_check=3)
    attempt("closed after the send began: the true result is still reported", "sent", click="late", slow=5, sends=1)
    attempt("Google text without mentions", "sent", provider="google", text="Mail maya@example.com at 10:30", sends=1)

    for text in ("@all hi", "<users/123>", "ship :rocket:"):
        attempt(f"Google would rewrite {text!r}", "refused", provider="google", text=text, reason="nothing was sent")
        assert not log(), "no helper should start"
    attempt("another account at the last check", "not_sent", second={"account": "bbbb"}, reason="changed")
    attempt("account changes inside the helper after the last check", "not_sent", switch_at_send=True, sends=1, reason="changed")
    attempt("a renamed room at the last check", "not_sent", second={"rooms": [{"id": "C123", "name": "general", "dm": False}]}, reason="changed")
    attempt("signed out at the last check", "not_sent", second={"error": "not signed in", "rooms": []})
    attempt("an unknown room", "not_sent", list={"rooms": []}, reason="couldn't find")
    attempt("a cut-short room list", "not_sent", list={"error": "room list truncated at 1000"})
    attempt("a cut-short room list with only the flag", "not_sent", list={"roomsTruncated": True})
    attempt("a cut-short list at the last check", "not_sent", second={"roomsTruncated": True})
    attempt("a changed account flag at the last check", "not_sent", second={"accountChanged": True})
    attempt("no account key", "not_sent", list={"account": ""}, reason="which account")
    attempt("two rooms with one ID", "not_sent", list={"rooms": [{"id": "C123", "name": "a"}, {"id": "C123", "name": "b"}]})
    attempt("a thread from elsewhere", "not_sent", thread=TS, messages=[{**ROOT[0], "ts": "1.000001"}])
    for info in ({"accountChanged": True}, {"account": "b" * 32}, {"readRoom": "C777"}):
        attempt("a thread from a different account or room", "not_sent", thread=TS, messages=ROOT, thread_info=info, reason="changed")
    attempt("a send with an unclear error", "unconfirmed", send="offline; message may have been sent", sends=1)
    attempt("a send with a broken answer", "unconfirmed", raw="{oops", sends=1)

    print("- the shipped review refuses bad requests without a window or a helper", flush=True)
    (home / "log").unlink(missing_ok=True)
    shutil.copy(real, home / "splack-review")
    for args, text, size in ((["slack", "C123"], "Hello", None), (["slack", "C123"], "Hel", "5"), (["slack", "C123", "--headless-render"], "Hi", "2"),
                             (["slack", "C123"], "x" * 20_000, "20000"), (["slack", "C123"], "a\u202eb", "5"), (["--yes"], "Hi", "2")):
        env = {"HOME": str(home), **({"SPLACK_REVIEW_BYTES": size} if size else {})}
        out = subprocess.run([home / "splack-review", *args], input=text.encode(), capture_output=True, env=env, timeout=10)
        assert json.loads(out.stdout) == {"error": "bad_request", "sent": False, "cancelled": True}, out
    assert not log()
    print("- the test program won't run outside a marked folder", flush=True)
    (home / "fake-helpers").unlink()
    shutil.copy(Path(sys.argv[2]), home / "probe")
    assert subprocess.run([home / "probe", "slack", "C123"], input=b"Hi", capture_output=True, env={"SPLACK_REVIEW_BYTES": "2"}, timeout=10).returncode == 2


if __name__ == "__main__":
    main()
