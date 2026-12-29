# Splack for agents

An opt-in prototype. `splack-mcp` is a local [MCP](https://modelcontextprotocol.io/) server that lets a coding agent read conversations you choose. `splack-review` is the window where you approve anything it wants to send. Neither is part of the Splack app, and nothing is registered for you.

## Build

Build the app first with `sh build.sh`, then:

```sh
sh src/agent/build-agent.sh
```

This writes both programs to `.build/agent`, beside copies of the app's `slack` and `google` helpers. It only reads `Splack.app`. If Keychain access needs approval, reconnect in Splack’s **Settings → Accounts**.

## Options

| Option | Effect |
| --- | --- |
| none | Off. Only `diagnostics` exists, and no provider can be contacted. |
| `--demo` | Invented conversations. Nothing can be started or sent. |
| `--allow slack:ROOM` or `--allow google:spaces/ROOM` | Allow one conversation. Repeat for up to 20. |
| `--interval SECONDS` | How often a followed room is checked: 15 to 3600, default 30 |

`ROOM` is an `id` from the helper's `list` command. Access is fixed when the server starts, so no agent or message can widen it.

## Set up a client

Start with `--demo`. Use the full path to the program.

**OpenCode**, in the project's `opencode.jsonc`:

```jsonc
{
  "mcp": {
    "servers": {
      "splack": {
        "type": "local",
        "command": ["/path/to/splack/.build/agent/splack-mcp", "--demo"],
        "protocol": "2026-07-28",
        "disabled": true
      }
    }
  }
}
```

Remove `disabled` to turn it on. With `protocol` set, OpenCode fails instead of falling back to an older protocol without events.

**Claude Code** (tools only):

```sh
claude mcp add splack -- /path/to/splack/.build/agent/splack-mcp --demo
```

Agy accepts the same form with `agy mcp add`, but hasn't been seen to connect yet.

## Tools

| Tool | Arguments |
| --- | --- |
| `diagnostics` | `check?` (`true` also contacts the providers) |
| `list_rooms` | none |
| `read_history` | `provider` `room` `limit?` (at most 40 messages) |
| `read_thread` | `provider` `room` `thread` `limit?` |
| `draft_message` | `provider` `room` `text` `thread?` (sends nothing) |
| `send_message` | `provider` `room` `text` |
| `reply_in_thread` | `provider` `room` `thread` `text` |

The last two open a review and return a `status`: `sent`, `declined`, `not_sent`, `demo` or `unconfirmed`. After `unconfirmed`, check the conversation before trying again.

## Reviewing a message

The window shows the provider, the room's current name and ID, the thread it replies to, and the whole text with line numbers. **Send** works only once:

- the signed-in account, room and thread have been found,
- you have reached the end of the text, and
- the window has been ready for a second, so a stray click can't approve.

Return does nothing by default. Escape, **Don't send** or closing the window declines. After you click **Send**, the account and room are looked up again. If either changed, nothing is sent.

These are refused rather than sent:

- **Google Chat text with `@name`, `<users/…>` or `:name:`.** The helper would turn it into a mention that notifies people, or into an emoji, so you wouldn't have reviewed what is sent. This includes `@` inside code. Email addresses are fine.
- **Text you couldn't check:** over 4,000 characters or 200 lines, or with hidden or stacked characters.
- **Incomplete answers:** any error or shortened list from a helper, or an unknown account. This includes accounts with more than 1,000 rooms and Google threads with more than 200 messages.

Slack mentions are sent as plain text and notify nobody.

## Event watches

Clients with MCP Events (protocol 2026-07-28) can follow `message.received` or `mention.received` in one room. In OpenCode, ask the agent for an automation with this trigger:

```json
{ "type": "event", "server": "splack", "event": "mention.received", "args": { "provider": "slack", "room": "C0123456789" } }
```

Events carry IDs and flags, never names or text. Older messages aren't reported when you start. A saved cursor works after a restart while its message is among the latest 40; otherwise the stream says `truncated`. Replies in older threads, or posted while the server is off, are missed.

## Limits

- **Reading isn't reviewed.** What the agent reads goes to its model provider, and a message can try to steer it. Allow only rooms you would trust it with.
- **The review protects against the agent's tools, not your whole Mac.** A program that can run commands as you, or control your screen, can use the helpers or click **Send** itself.
- **The window can't name the account.** The helpers report only an anonymous key for it. If you use several accounts, check in Splack first.
- **A small gap remains** between the last check and the send. The helpers can't yet be told which account to use, so a switch in that moment isn't caught.
- **Time:** a review closes after 7 minutes. If the client cancels or quits during a send, the message may still arrive.

## `splack-review` contract

`splack-review PROVIDER ROOM [THREAD]` reads the text from stdin. `SPLACK_REVIEW_BYTES` must hold its length in bytes, so text cut short is refused. It prints one line:

| Output | Meaning |
| --- | --- |
| `{"error":"","sent":true,"cancelled":false}` | Sent |
| `{"error":"","sent":false,"cancelled":true}` | Declined |
| `{"error":"changed","sent":false,"cancelled":true}` | Not sent; `error` is a fixed word |
| anything else | Unknown |

No argument or setting approves a message.

## Tests

Everything is offline and uses fake helpers. `review_test.py` drives the real review code in a hidden window through `probe/`, which clicks by itself, runs only in a folder marked for tests, and is never built by `build-agent.sh`.

```sh
cd src/agent
t=$(mktemp -d)
blood check && blood lint && blood test
blood build splack_mcp.main -o "$t/mcp"
blood build splack_mcp.review.main -o "$t/review"
blood build splack_mcp.probe.main -o "$t/probe"
python3 stdio_test.py "$t/mcp"
python3 review_test.py "$t/mcp" "$t/probe" "$t/review"
```
