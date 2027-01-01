# Slack

Splack uses the official Slack Web API to read and send messages as you. The Mac app includes the `slack` helper.

## Setup

Each workspace needs one Slack app. Each person signs in to their own Slack account. Some teams require admin approval.

### Join a workspace that uses Splack

1. Ask a trusted teammate for a setup message or your team’s public Client ID.
2. In **Settings → Accounts**, choose **Connect** next to Slack, then **My team uses Splack**. Paste the message or ID.
3. Check the Client ID and workspace, then choose **Continue in browser**. Confirm the workspace, your own account and the permissions in Slack. If Slack asks for admin approval, request it and try again after approval.

An invitation includes the expected workspace ID. Splack checks it against Slack’s response before saving the sign-in. A Client ID alone has no workspace check. Anyone can write an invitation, so confirm the source before approving an app.

### Set up the first Mac

1. In **Settings → Accounts**, choose **Connect** next to Slack, then **Set up Splack for my team**.
2. Choose **Create Slack app**. Slack opens with the settings from [`manifest.json`](../resources/manifest.json). Pick your workspace, review the permissions and confirm.
3. In **Basic Information → App Credentials**, copy the **Client ID**. Splack never needs the Client Secret.
4. Paste the Client ID into Splack, choose **Continue in browser** and approve access. Return to Splack and choose **Open Splack**.

Use **Copy setup message** after sign-in, or the copy icon beside your workspace in **Settings → Accounts**, to share the download link, workspace ID, public Client ID and instructions. Send it to teammates yourself. Never share a sign-in URL, secret or token. Record who installed the app and who can reinstall it if the [installer leaves the workspace](https://docs.slack.dev/app-management/distribution#uninstallation).

If the link does not fill in the app, create it at <https://api.slack.com/apps> with **From a manifest** and paste in `manifest.json`.

### Mentions

In a message or thread reply, type `@` and part of a name. Pick a person with the pointer or the arrow keys and Return or Tab. When names match, check the user ID next to each name. The `×` beside the mention count clears all notifications while keeping the text. Pasted names, `@here` and `@channel` stay plain text.

### Formatting and emoji

Start a shortcode with `:` and two characters. Choose a match with the arrow keys and press Return or Tab to insert it. Standard emoji, skin tones, workspace images and aliases work in conversations and threads. Code spans and code blocks keep literal shortcodes in the preview.

Use **Aa** to format your draft and **⇧⌘E** to preview it. Splack sends suitable pipe tables as aligned code blocks so readers in Slack can see the columns. The helper uses Slack’s [`markdown_text`](https://docs.slack.dev/reference/methods/chat.postMessage/) for compatible Markdown up to 12,000 Unicode scalars. Messages containing selected mentions, potential tags, unfenced pipes or larger content use the escaped `text` field. Common bold and strikethrough markers are translated outside code on that path.

On receipt, Splack uses supported rich text blocks to recover headings, lists and code when the fallback text has lost their layout. Copy and edit use the underlying text. Splack warns before an edit that would flatten formatting and blocks edits that would discard a card or forwarded content.

### Updating an existing app

Reactions and emoji need scopes that earlier versions did not request:

1. At <https://api.slack.com/apps>, open the app, choose **App Manifest**, paste in the current `manifest.json` and save. Your workspace may need an admin to approve the change.
2. Choose **Sign in again** beside the permission error or in **Settings → Accounts** and approve access with the same account. A saved token does not gain scopes by itself. Keep your account signed in while you do this: signing out clears local drafts and history.

Until then, reading and sending still work, and commands that lack a scope say which one they need.

### How sign-in works

`login` uses Slack's [PKCE flow](https://docs.slack.dev/authentication/using-pkce) for desktop apps. Slack returns to `http://localhost:47823/slack/callback`, where the helper listens only while you sign in, for up to five minutes. Each attempt uses a fresh challenge. Splack never reads your browser cookies.

Enabling PKCE marks the Slack app as a public client. Slack does not let you turn that off without contacting support.

### Where the token is kept

The token and Client ID are saved together in your login Keychain, under the service name `splack.slack-cli`. The token can read your private messages and post as you.

After a successful sign-in, the app saves the first workspace’s public Client ID in `~/Library/Preferences/local.splack.theme.slack-client`, so you can leave the field blank next time. It stays there after you sign out. Delete the file after signing out to forget it. Additional workspaces keep their IDs in [the account list](STORAGE.md#what-is-stored-separately). To use another Client ID, choose **Change Client ID** while Splack waits for the browser.

If Slack ends the session, choose **Settings → Accounts → Reconnect**. When Splack knows which account you’re reconnecting, it checks your Slack user and workspace before saving the new sign-in. If you choose another account in the browser, you can try again with your original drafts intact. Use **Add Slack workspace** for a separate sign-in.

An ad-hoc rebuild can change the helper’s identity. If access needs approval, Splack pauses sync. Choose **Settings → Accounts → Reconnect → Review Keychain access**. Only grant ongoing access if you trust the build. Background refreshes cannot open the approval dialog.

The manifest leaves token rotation off, so you stay signed in. If you turn it on, the helper refreshes the token itself, but you must sign in again after 30 days without use.

### Another workspace

Choose **Settings → Accounts → Add Slack workspace**, then pick the other workspace in your browser. A Slack app that isn’t distributed only works in the workspace that created it, so you may need another Client ID. Splack remembers the Client ID for each workspace. You can rename and reorder accounts on the same page.

### What is cached

`~/Library/Caches/splack.slack-cli` holds people's names, your user and workspace IDs, the emoji list, small copies of workspace emoji and profile photos, and the times when rate-limited reads can resume. It holds no tokens or messages. The helper clears this cache on `login` and `logout`. It is safe to delete. Private image previews stay in memory. [Drafts and recent history](STORAGE.md) live in separate encrypted files.

Names refresh after a day in `list` and after a week elsewhere, so a renamed person may show their old name until then. Images are limited to 2,000 files and 24 MB; the least recently used go first. An image that cannot be used is not requested again for a day, or for two minutes if the server or network was at fault.

### Environment variables

Both are optional.

- **`SLACK_TOKEN`** is a user token (`xoxp-`). When set, it is used instead of the saved session. Bot and browser session tokens are rejected.
- **`SLACK_CLIENT_ID`** skips the Client ID window, for example to switch to another Slack app. `login CLIENT_ID` takes priority over it.

### Scopes

All are user scopes, and the manifest already includes them.

| Scopes | Used for |
| --- | --- |
| `channels:read` `groups:read` `im:read` `mpim:read` | `list` |
| `channels:history` `groups:history` `im:history` `mpim:history` | `history` `replies` |
| `users:read` | names in `list`, `history` and `replies`, photos in `art`, and availability in `presence` |
| `chat:write` | `send` `reply` `edit` `delete` |
| `reactions:write` | `react` `unreact` |
| `emoji:read` | `emoji`, and workspace emoji in `art` |
| `search:read` | `search` |
| `files:read` | `download`, `preview` and `thumbnail` |
| `files:write` | `upload`, `share` |
| `users.profile:read` | `profile`, together with `users:read` for presence |
| `reactions:read` | not used yet; requested now so that later features need no new sign-in |
| none | `huddle` |

## Commands

For development, run `sh build.sh`, then `cd Splack.app/Contents/MacOS`. These examples use placeholder IDs. Write commands act on the real workspace immediately.

```sh
./slack login [CLIENT_ID [--team=T0123456789 or --new]]
./slack unlock
./slack logout
./slack list
./slack list --resume
./slack emoji
printf '{"epoch":"1712345678.000000","rooms":[{"id":"C0123456789","after":"1712345678.123456","active":""}],"take":8}' | ./slack sync
./slack history C0123456789
./slack history C0123456789 --before=1712345678.123456
./slack history C0123456789 --around=1712345678.123456
./slack replies C0123456789 1712345678.123456
printf 'Hello' | ./slack send C0123456789
printf 'Hello' | ./slack reply C0123456789 1712345678.123456
printf 'Fixed' | ./slack edit C0123456789 1712345678.123456
./slack delete C0123456789 1712345678.123456
./slack react C0123456789 1712345678.123456 thumbsup
./slack unreact C0123456789 1712345678.123456 👍
printf 'invoice from:<@U0123456789>' | ./slack search
./slack upload C0123456789 [1712345678.123456]
./slack download F0123456789
./slack preview F0123456789
./slack thumbnail F0123456789 display
./slack profile U0123456789
./slack presence U0123456789,U9876543210
printf '{"emoji":["party-parrot"],"users":["U0123456789"]}' | ./slack art
./slack huddle C0123456789
```

### More than one account

Every command takes a leading `--slot=slack:N`, with N from 2 to 8, for a further workspace. It comes before `--account=KEY`. Each slot has its own Keychain item, caches and encrypted files. Without it, a command uses the first account, as always. The app picks the slot for you.

With `--account=KEY`, the helper checks the account against the session before reading a conversation. `history` and `replies` then include `account` and `readRoom` so the [optional read-only agent tools](../src/agent/AGENT.md#set-up-one-slack-conversation) can also check the result. For a sign-in to the same account, use `--reconnect=KEY login CLIENT_ID`, with the `account` key from `list`. Put `--slot=slack:N` first if needed.

**`forget`** removes a slot’s saved session, cache and drafts from this Mac without revoking access. The app uses it when you sign in twice as the same person, because revoking the copy could end the original.

`ROOM` is an ID from `list`, not a channel name. `TS` and `THREAD` are the `ts` and `thread` values of a message. Pass them back exactly as text; converting them to numbers loses digits.

- **`login`** can replace the session saved when the command started. If another window changes it during sign-in, the command stops. Both `--new` with just a Client ID and `--team` with an expected workspace require an empty slot. With `--team`, Splack asks Slack for that workspace and refuses to save a grant if Slack returns a missing, malformed or different workspace ID.
- If a list fails or finds no conversations and the app has no saved owner, it can pass the helper’s `signInSeen` value back as `--seen` on sign-in. This protects a session repaired by another window before the browser opened. When the session still holds a valid drafts key, the grant must belong to that key’s account.
- **`unlock`** explicitly asks macOS for access to your saved session. `needsApproval: true` on other commands means you need to reconnect.
- **`logout`** revokes the token and removes the session and Client ID from the Keychain. If Slack cannot be reached, the local copy is still removed and `error` says so. The Slack app itself stays in your workspace. `SLACK_TOKEN` is not affected.
- **`list`** returns the unarchived conversations you belong to: channels first, then direct messages. `dm` is true for both one-to-one and group messages. `people` contains known names and IDs for mentions. When available, `account` identifies the local sidebar preferences for this sign-in, and `accountName` is the workspace’s name. `slackTeam` is the confirmed workspace ID. `slackClient` is the public Client ID for the same saved session. It is absent with `SLACK_TOKEN`.
- **`list --resume`** fetches the current conversation list and reuses names up to seven days old. It looks up missing names. **`list --refresh`** limits individual lookups to ten for routine background refreshes. Splack binds subsequent requests to the account with a leading `--account=KEY` from `list`.
- **`sync`** is the app's background refresh. It reads a plan from stdin and returns `pages`: the messages after each cursor in the first `take` rooms and `takeThreads` threads. With an empty `epoch` it reads no messages and returns only Slack's time as `clock`. `discover` looks for new direct messages. `hints` searches for mentions and direct messages to prioritize conversations. A positive `historyReads` caps room reads across all three sources. `skipThreads: true` also skips threads found by search while replies are rate limited. For known one-to-one conversations, `dmRecent` can report the latest matching time as `{room, recent}`. It never returns search text or asks for access.
- **`history`** returns up to 40 top-level messages, oldest first, with local dates and times. `--before=TS` fetches earlier messages, `--around=TS` opens context for a top-level post, and `hasMore` reports whether earlier messages remain. Use the parent’s `thread` for a reply.
- **`replies ROOM THREAD [--from=TS]`** reads up to five pages, keeping the parent and up to 199 recent replies, oldest first. When `hasMore` is true, a later check can resume from a reply’s timestamp, inclusively. The overlap lets Splack pick up edits and continue across a rate limit. While the thread is open, Splack checks the recent replies again for changes.
- **`send`** posts UTF-8 text from stdin, up to 40,000 characters after escaping. Mentions are plain text by default. With `--mentions=U123,U456`, exact `<@U123>` and `<@U456>` tokens notify the chosen people. Both `send` and `reply` accept up to 50 IDs. Slack still applies formatting such as `*bold*`, and may split text over 4,000 characters into several messages.
- **`reply ROOM THREAD [--mentions=U123,U456] [--broadcast]`** sends one reply to a thread. Checking **Also send as direct message** or **Also send to #channel** adds `--broadcast`. Splack sets `thread_ts` and `reply_broadcast: true` in the same [chat.postMessage](https://docs.slack.dev/reference/methods/chat.postMessage/) request. In the conversation, **View thread** goes back to the reply. [files.completeUploadExternal](https://docs.slack.dev/reference/methods/files.completeUploadExternal/) has no broadcast option, so replies with files stay in the thread.
- **`edit ROOM TS`** replaces one of your messages with text from stdin, up to 4,000 characters. As with `send`, mentions become plain text, so editing a message that contains one removes it.
- **`delete ROOM TS`** deletes one of your messages, without asking for confirmation.
- **`react` and `unreact ROOM TS EMOJI`** accept an emoji, `thumbsup` or `:thumbsup:`, including skin tones and workspace emoji names. Adding a reaction twice, or removing one that is not there, succeeds.
- **`emoji`** returns standard and workspace emoji, saved for an hour. If Slack cannot be reached or `emoji:read` is missing, it returns the last saved list, or a built-in standard one, along with `error`.
- **`search`** reads a query from stdin and returns up to 50 matching messages, newest first. Slack's search syntax works, such as `in:general` or `from:<@U0123456789>`. `rooms` names the conversations found, which may include channels you have not joined. Results have no reactions or reply counts.
- **`upload ROOM [THREAD]`** opens a file chooser and shares one file, in a thread if you give one. Nothing appears in Slack until the whole file has been sent. Folders, apps and empty files are refused.
- **`share ROOM [THREAD] --files=ID,ID`** sends up to ten prepared [attachments](ATTACHMENTS.md) in one message, with an optional caption from stdin.
- **`download FILE_ID`** opens a save dialog and downloads the file. The file is written only once complete, and marked as downloaded so that macOS checks it when opened.
- **`thumbnail FILE_ID tiny|display`** fetches a bounded preview of a supported Slack-hosted image. The app reserves space for it before loading the sharp copy.
- **`preview FILE_ID`** reads the image on demand and returns a larger still in `thumbnail` as a base64 PNG. The helper checks the file ID and Slack host again, refuses redirects and keeps the bytes in memory.
- **`profile USER_ID`** returns a person's name, title, pronouns, status, presence and photo.
- **`presence USER_IDS`** requests active or away status for up to five comma-separated user IDs. The app only checks availability for the Slack profile you have open. The profile shows **Away** when confirmed. Avatars have no presence dot.
- **`art`** reads JSON from stdin and returns local images for workspace emoji and people's photos. Ask only for what is visible: up to 64 names in total. Either list may be left out.
- **`huddle ROOM`** asks Slack for Mac to open the Huddle. If Slack is missing or macOS rejects the request, Splack opens the Huddle in your default browser. **`web-huddle ROOM`** goes straight to the browser. Both destinations need their own Slack sign-in. The link formats are undocumented; macOS can confirm that it opened the link, but cannot tell whether you joined. Use **⌘K → Open Huddle in browser** if Slack opens the wrong screen.

## Output

Every run prints one line of JSON to stdout, always with these three fields. Key order is not significant.

```json
{"error":"","messages":[{"author":"Name","files":[],"mentioned":false,"mine":true,"participating":false,"reactions":[{"count":2,"glyph":"👍","mine":false,"name":"thumbsup"}],"replies":3,"room":"","text":"...","thread":"1712345678.123456","time":"14:02","ts":"1712345678.123456","user":"U0123456789"}],"rooms":[{"dm":false,"group":false,"id":"C0123456789","name":"general","user":""}]}
```

When Slack supplies `latest.ts` for a one-to-one conversation, its room can include `recent`. This and the times in `dmRecent` are whole microseconds since 1970. They only affect sorting.

In each message, `reactions` lists Slack shortcodes without colons, and may include a skin tone, as in `thumbsup::skin-tone-2`. `replies` is the number of thread replies. They are `[]` and `0` when there are none.

- **`ts`** identifies the message in its conversation.
- **`formatted`** is optional display text. Keep `text` for copies and edit offsets. **`edited`** indicates Slack reported an edit.
- **`thread`** is the `ts` of the thread's first message, or the message's own `ts` when it is not a reply.
- **`mine`** is true when you wrote the message. On a reaction, it is true when you added it; Slack may leave you out of the list on messages with very many reactions.
- **`mentioned`** is true when the text mentions you, `@here`, `@channel` or `@everyone`. User groups are not checked.
- **`personal`** is present and true when someone else explicitly mentions your user ID. A message with both `@channel` and your own mention counts once toward the [Dock badge](NOTIFICATIONS.md#dock-badge).
- **`glyph`** is the reaction as Unicode, or empty for workspace images. Workspace aliases of standard emoji resolve only after `emoji` has run.
- **`user`** is the author's user ID, for `profile`. It is empty for some apps.
- **`room`** is the conversation ID in `search` results, and empty elsewhere.
- **`files`** lists files that `download` can fetch, as `{"id":"F0123456789","name":"plan.pdf","size":5120}`. Deleted files, and files stored outside Slack, are left out, and appear in `text` as `[file: name]` instead.
- **`notice`** is present and true for lines that nobody wrote, such as someone joining.
- **`participating`** is true when you have replied in the message's thread. Slack lists only some of the people who replied, so it can be false in busy threads.

In each room, `group` is true for group messages, and `user` is the other person's user ID in a one-to-one message.

`profile` adds a `profile` field:

```json
{"id":"U0123456789","name":"Name","title":"Engineer","pronouns":"they/them","status":"On a break","emoji":"coffee","glyph":"☕","presence":"active","photo":"/Users/you/Library/Caches/splack.slack-cli/photos/0123.png"}
```

`presence` is `active`, `away`, or empty if it could not be read. `photo` is a local PNG up to 96 pixels wide, or empty when there is no photo on Slack's own servers; show initials instead. Expired statuses are left out.

`art` adds an `art` field:

```json
[{"key":"emoji:party-parrot","path":"/Users/you/Library/Caches/splack.slack-cli/art/0123.png"},{"key":"user:U0123456789","path":""}]
```

`path` is a square PNG up to 72 pixels wide, with the first frame of an animation. Small emoji are not enlarged. An empty `path` means there is no image: show the glyph, name or initials. A key that is left out could not be settled this time, because Slack was busy or too many unknown people were asked for at once, so ask for it again later. An image may be removed once it has not been used for a while; if a path stops working, run `art` again.

`emoji` adds an `emoji` field, a list of `{"glyph":"👍","name":"thumbsup","url":""}`. Standard emoji have a `glyph`, and workspace images have a `url`. Both are empty for a standard emoji newer than the built-in table.

Successful sends and replies can include `sent` with the accepted room, thread and timestamp. Splack can show the post immediately while fetching canonical history. A missing receipt alone is no reason to repeat a send. The exit status is 0 when `error` is empty and 1 otherwise. The program writes no logs, and errors never contain the token or message text.

**`error` can come with data.** If a later page or a name lookup fails, the results so far are still returned, with user IDs in place of missing names.

- `errorCode` can identify a sign-in timeout, refusal, expired session or missing permission. A refusal can also mean that workspace approval is pending.
- `limits` lists the Slack methods that were rate limited, with `retryAfter` in seconds when available. A message read can succeed with a limit on name lookups.
- `attempts` counts calls by method, including failed attempts. `slackTeam` and `slackClient` identify the verified workspace and app. `slackEligible` means a single ordinary history or replies page contained more than 15 messages. Splack never combines pages to qualify.
- `sync` with `fast: true` checks just one room or thread from its last confirmed timestamp. It uses cached names and identity, without discovery, search or pagination. `fastUnavailable` leaves the next check to ordinary sync. Sign-ins using the same Slack app and workspace share method limits on this Mac.
- `list` can return `slackTeam` and `slackClient` for the signed-in workspace. A list cut short by the room or page cap includes `roomsTruncated: true` and an `error`, and exits with status 1. An interrupted request is a separate error.
- With `--account`, `history` and `replies` include the confirmed `account` and requested `readRoom`. The [optional read-only agent](../src/agent/AGENT.md#read-only-access) checks both before returning messages.

## Troubleshooting sign-in

- **Slack shows an error page about the app or redirect URL:** check that the app was created from `manifest.json` and that the Client ID is correct. The command times out by itself.
- **Your team needs approval:** ask a workspace admin to approve the app, then sign in again. A timeout or cancellation alone doesn’t tell Splack whether approval was requested.
- **Missing permission:** ask the owner of your Slack app to check the [required scopes](#scopes) and update the app. Choose **Sign in again** beside your account and authorize the same account to keep your drafts.
- **Wrong Slack app saved:** use `./slack login CLIENT_ID` with the correct client. Signing out removes that account’s saved drafts and history.
- **`localhost:47823 is in use`:** another sign-in is still waiting. Finish it, or wait five minutes.

## Limits

- **Most recent:** Slack can omit the latest message time from its conversation list. Splack uses messages and replies it has seen, confirmed sends and the times returned by its existing background searches. Those searches require permission and can lag. A quiet DM can stay below dated conversations until Splack learns its last message time.
- **Rate limits:** Splack remembers Slack’s wait time separately for each sign-in and read method. A limit on names can leave user IDs in place while messages keep loading. A limit on thread replies leaves channel history available. A history limit pauses history across conversations for that account and delays background passes. Splack never retries a send for you.
- **Background refresh:** Slack has no single request for what changed, so conversations take turns. New DMs and conversations suggested by search share the usual eight history reads per pass. Thread reads have a separate budget. Splack reduces background history reads and speculative loading as it approaches 40 history reads per minute per account. This is an estimate: short pages can require extra requests, and other Macs and sign-ins keep their own counts.
- **Busy workspaces:** direct messages, pinned and recently active conversations come first. A quiet channel can be minutes behind. When more than one page arrives between reads, Splack checks the newest messages first, then fills older gaps in later passes. It tracks up to four gaps per conversation and fills one before opening a fifth. Thread replies load oldest first. Catch-up progress stays in memory until you quit or disconnect.
- **Uncertain changes:** if the connection fails during `send`, `reply`, `upload`, `share`, `edit`, `delete`, `react` or `unreact`, the error says the change may have happened. Check Slack before retrying.
- **Unlisted distributed apps** get at most 15 messages per `conversations.history` or `conversations.replies` request and one request per minute, so `history` and `replies` may return partial data with a rate limit error. Internal apps, created in your own workspace as above, are not affected.
- **File transfers** time out after an hour. File contents go only to and from `files.slack.com`, redirects are refused, and your token is never sent anywhere else. Files that an app keeps outside Slack must be opened in Slack.
- **Avatars and emoji** come from `emoji.slack-edge.com`, `avatars.slack-edge.com` and `a.slack-edge.com`, without your token and without following redirects. For Gravatar links with a Slack-hosted default, only that validated default is fetched. Splack never contacts Gravatar. Each image may be up to 2 MB as PNG, JPEG, GIF or WebP.
- **Cancelling** a file dialog reports `upload cancelled` or `download cancelled` in `error`.
- **Memory caps:** 8 MB per response, 1,000 rooms per list, 8,000 characters per message and 200 per name. Shortened text ends in `…`. When the list reaches its cap, Splack keeps the usual refresh schedule and retains previously loaded rooms and drafts. It stops adding rooms from partial lists at 2,000. Conversations missing from every list may be unavailable.
- **Names:** lookups are capped per run, so a very large set of direct messages may show some user IDs. Channel mentions without a label show the channel ID.

## Tests

From the repository root, run the offline suites with fake HTTP, session and cache data:

```sh
sh scripts/test-helpers.sh
```
