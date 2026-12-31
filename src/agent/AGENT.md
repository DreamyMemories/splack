# Splack for agents

An opt-in prototype. `splack-mcp` is a local [MCP](https://modelcontextprotocol.io/) server that lets a coding agent read conversations you choose. `splack-review` is the window where you approve anything it wants to send. Neither is part of the Splack app, and nothing is registered for you.

## Build

Build the app first with `sh build.sh`, then:

```sh
sh src/agent/build-agent.sh
```

This writes both programs to `.build/agent`, beside copies of the app's `slack` and `google` helpers. It only reads `Splack.app`. Build the server and helpers from the same checkout. Run `.build/agent/splack-mcp --version` to check the server version. Read-only setup requires 0.2.2 or later. The server refuses messages from older helpers that can’t confirm the account and room. If Keychain access needs approval, reconnect in Splack’s **Settings → Accounts**.

## Set up one Slack conversation

Use this only with your workspace’s permission. The agent can read messages and replies without asking each time. The text it reads, including names and file names, can go to its model provider. Anyone in the conversation could write instructions aimed at the agent.

1. Open the Slack account and conversation you want the agent to read. Choose **Settings → Accounts → Set up an agent…**.
2. Check the workspace, conversation and ID, then choose **Use this conversation**. This includes the whole conversation and its threads, even if you were reading just one reply.
3. Paste the full path to `splack-mcp` from the build above. Splack prepares a configuration without running the program or changing any client settings.
4. **OpenCode:** choose **Copy OpenCode config** and merge the `splack-read` entry into `mcp.servers` in a private [OpenCode V2 configuration](https://opencode.ai/docs/mcp-servers). It starts disabled. Remove `disabled` when you want to connect. To disconnect, disable or remove the entry.
5. **Claude Code:** choose **Copy Claude Code command** instead. Review the command and run it from the intended project to register a [local server](https://code.claude.com/docs/en/mcp). To remove it, run `claude mcp remove --scope local splack-read` in that project.

Keep the configuration private. It includes local paths, the conversation ID and an opaque account key. It contains no token or message text. Use `diagnostics` and `list_rooms` to check what you connected. Signing out ends access to that session. Remove the configuration to keep it off if you sign back in to the same account.

This flow supports Slack only. Google requires [separate OAuth clients for human and agent access](https://support.google.com/cloud/answer/15549257#agentic-client). Don’t use a desktop Google sign-in for an agent.

## Options

| Option | Effect |
| --- | --- |
| none | Off. Only `diagnostics` exists, and no provider can be contacted. |
| `--demo` | Invented conversations. Nothing can be started or sent. |
| `--allow slack:ROOM` or `--allow google:spaces/ROOM` | Allow one conversation. Repeat for up to 20. |
| `--interval SECONDS` | How often a followed room is checked: 15 to 3600, default 30 |
| `--read-only` | One Slack conversation, one account, nothing sent. See [Read-only access](#read-only-access). |

`ROOM` is an `id` from the helper's `list` command. Access is fixed when the server starts, so no agent or message can widen it.

### Read-only access

```sh
splack-mcp --read-only --slot=slack --account=KEY --allow slack:ROOM
```

This ties the server to one signed-in account. All four options are required, once each, in any order. No others can be added.

- **`--slot`** is `slack` for the first Slack account, or `slack:2` to `slack:8` for another.
- **`--account`** is the `account` from the helper's `list` command for that slot: 32 lowercase hexadecimal characters.
- **`--allow`** takes one Slack room. Google Chat isn't available.

Only `diagnostics`, `list_rooms`, `read_history` and `read_thread` exist. There are no drafts, reviews, sends, events or background checks. The helper checks the account before every read. If it has changed or can't be confirmed, nothing is returned; set the access up again with the new values.

Tool responses omit the account key, slot and workspace name. Messages still include their authors’ names and IDs. Read-only applies to Slack operations; the helper can refresh tokens in Keychain. The server’s restrictions don’t limit a client that can run arbitrary commands on your Mac.

## Set up a client

To try the tools with fictional conversations, use `--demo` and the full path to the program. The original `--allow` mode without `--read-only` uses the first account for a provider and includes the reviewed send tools and event watches below.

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

Return does nothing by default. Escape, **Don't send** or closing the window declines. After you click **Send**, the account and room are looked up again. The provider helper also checks the account key against the session it will use. A changed or unconfirmed account stops the send.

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
