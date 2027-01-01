# Google Chat

The Mac app includes a helper for the official Google Chat API. Live Google Workspace checks covered sign-in, the conversation list, DMs, groups, spaces, a two-way exchange in a DM thread, attachment and reaction metadata, a raster image preview and five pages of message history. Tests for unread search, inline thumbnails, SVG previews, uploads, saving originals and changes to messages or reactions used offline fixtures.

## Setup

Open **Settings → Accounts** and choose **Connect** next to **Google Chat**. If Splack opens your browser, choose a Google Workspace account with Chat enabled and approve access. Your administrator may need to allow Splack.

If Splack asks for a **Google Desktop client ID**, paste your team's ID and choose **Continue in browser**. If your team gave you a Google Cloud JSON file instead, select **Choose client file…**. Keep the file private. In a preconfigured build, choose **Sign-in options** to use your own client.

Allow the requested permissions on Google's consent screen. Read state is optional. Without it, Splack tracks activity locally and can’t check what Google marks unread. If you clear any other permission, sign-in fails and names it.

### Test a connection

In **Settings → Accounts**, choose **Test connection** under the Google account you want to check. You can test one account while another is open. Splack refreshes the saved sign-in with its original client, then asks Google for the type of at most one conversation. An empty list counts as success. The test never reads or sends a message.

The result appears under that account. A missing permission or expired grant can offer **Sign in again**. Check with your administrator if access is blocked. **Cancel** or leave Accounts to stop waiting. A token that Google already refreshed stays refreshed.

### Configure a client for your team

One person can set up a client for everyone in a Workspace organization. If your team already has a Desktop app client for Splack, start at step 6.

1. In [Google Cloud](https://console.cloud.google.com/projectcreate), create a project in your organization.
2. [Enable the Google Chat API](https://console.cloud.google.com/flows/enableapi?apiid=chat.googleapis.com) for it.
3. Set up the [consent screen](https://console.developers.google.com/auth/branding). For **Audience**, choose **Internal**.
4. On the [Chat API Configuration page](https://console.developers.google.com/apis/api/chat.googleapis.com/hangouts-chat), enter an app name, avatar URL and description, set **Markup syntax** to **Chat**, turn **Interactive features** off, and save. Use a dedicated project: Google may ask you to make an irreversible choice about Workspace add-ons. Check with the project owner before accepting terms or changing that setting.
5. Under [Clients](https://console.developers.google.com/auth/clients), create a **Desktop app** client. Save the downloaded JSON privately. A web application or service account won't work.
6. Give teammates the public client ID ending in `.apps.googleusercontent.com`, or supply it when building Splack. Test sign-in and refresh with your client first. If Google requires the client secret, distribute the original Desktop app JSON through your organization’s secure file or secret manager. Use **Choose client file…** on each Mac. Keep it out of chat, email and Git.

### Build with Google sign-in configured

Set `SPLACK_GOOGLE_CLIENT_ID` to the public Desktop client ID in the environment for `sh build.sh` or `sh scripts/package-macos.sh`. The macOS release workflow takes it from a GitHub Actions **repository variable** of the same name. Leaving it unset builds Splack with the manual options above. A malformed value stops the build.

The build writes only the ID to `Contents/Resources/GoogleClientID` before signing. Anyone with the app can read it. Keep real credentials out of Git. Never put a secret, token or JSON file in the variable. Use a client registered for your distribution of Splack. For a public release, follow [Google’s verification requirements](https://developers.google.com/identity/protocols/oauth2/production-readiness/restricted-scope-verification).

Splack first checks for an existing session. For new sign-ins, a local `~/Library/Application Support/Splack/google.json` takes precedence over the bundled ID. An explicit ID or file chosen in **Sign-in options** overrides either for that sign-in. Each account refreshes with the client it originally used.

### Choose an audience

- **Personal** is for the account that creates the client. If Google offers [Personal quick setup](https://support.google.com/cloud/answer/15544987#personal-mode-onboarding), it can create the project and Desktop client together. This choice is permanent. You still need to enable and configure Chat and check that your Workspace account can grant the required permissions. We haven’t verified this path with a live client.
- **Internal** is for accounts in your own Workspace organization. An administrator may still need to allow the app.
- **External, in testing** works only for the test users you add, and Google ends the sign-in after 7 days.
- **External, published** needs Google's verification. `chat.messages` is a restricted scope, which has the strictest review.

### Scopes

`login` requests exactly these:

| Scope | Google's category | Used for |
| --- | --- | --- |
| `openid` | Non-sensitive | your user ID, for `mine` and `mentioned` |
| `https://www.googleapis.com/auth/chat.spaces.readonly` | Sensitive | `list` |
| `https://www.googleapis.com/auth/chat.memberships.readonly` | Sensitive | names of direct messages and group chats, and mentions |
| `https://www.googleapis.com/auth/chat.messages` | Restricted | reading, sending, editing, deleting, reacting, `upload`, `share` and `download` |
| `https://www.googleapis.com/auth/chat.users.readstate.readonly` | Sensitive | Room read times and unread search (optional) |

Google offers no narrower scope for editing and deleting than `chat.messages`. It includes reading, sending and reactions, so it replaces `chat.messages.readonly` and `chat.messages.create`. If you signed in with an older build, run `login` again.

### How sign-in works

`login` opens your default browser and uses Google's [flow for desktop apps](https://developers.google.com/identity/protocols/oauth2/native-app) with PKCE. Google returns to `http://127.0.0.1` on a free port, where the helper listens only while you sign in, for up to five minutes. Desktop clients need no redirect URL configured.

### Signing in through another browser

Set `SPLACK_MANUAL_OAUTH=1` to open the sign-in page yourself, or have a browser tool open it. It affects only `login`.

```sh
SPLACK_MANUAL_OAUTH=1 ./google login
```

The command prints nothing and waits. Within five minutes, open <http://127.0.0.1:47825/start> in a browser on the same Mac. It redirects to Google, and approval returns to the same port. The usual state and PKCE checks apply. The link contains the state and the PKCE challenge, but never the verifier, client secret or tokens. While it waits, any program on this Mac can open that address, so use it only for the sign-in.

### Another Google account

Choose **Settings → Accounts → Add Google account**, then pick the other account in your browser. The same desktop client works for accounts that it allows. Splack names accounts after their organization, or the person if Google doesn’t say. You can rename and reorder accounts on the same page. **Reconnect** and **Sign in again** check that you chose the original account before replacing a known sign-in.

### What is stored

- **Keychain**, service `splack.google-cli`: the tokens, your user ID, and the client ID and any secret supplied by a client file. The helper refreshes the access token itself. If macOS needs permission after a rebuild, sync pauses. Choose **Settings → Accounts → Reconnect → Review Keychain access**. Only grant ongoing access if you trust the build.
- **Optional Desktop OAuth JSON**: the helper reads the file you select at sign-in. The standalone `google login` command looks for `~/Library/Application Support/Splack/google.json` by default. `google login --client-id-stdin` reads one public Desktop client ID from standard input, with no trailing newline.
- **`~/Library/Caches/Splack/google-cache.json`**: names, member lists of rooms where you used a mention, read times, which reactions are yours and when Google will allow another reaction lookup. It is readable only by you and holds no message text or tokens. You can delete it at any time.
- **[Encrypted local storage](STORAGE.md)**: drafts and recent history have a random key in your Keychain session. Reconnecting to the same account keeps the key. Signing out or replacing the account removes it. Save important drafts before doing either.

## Commands

For development, run `sh build.sh`, then `cd Splack.app/Contents/MacOS`. These examples use placeholder IDs. Write commands act on the real account immediately.

```sh
./google login
./google unlock
./google logout
./google list
./google list --resume
./google --account=KEY check
printf '{"epoch":"2026-01-02T09:00:00Z","rooms":[{"id":"spaces/AAAA","after":"2026-01-02T09:30:00Z","active":""}],"take":8}' | ./google sync
./google history spaces/AAAA
./google history spaces/AAAA --before=2026-01-02T09:30:00.123456Z,spaces/AAAA/messages/BBBB.CCCC
./google replies spaces/AAAA spaces/AAAA/threads/BBBB
printf 'Hello' | ./google send spaces/AAAA
printf 'Hello' | ./google reply spaces/AAAA spaces/AAAA/threads/BBBB
printf 'Hello <users/123>' | ./google send spaces/AAAA --mentions=users/123
printf 'Fixed' | ./google edit spaces/AAAA spaces/AAAA/messages/CCCC
./google delete spaces/AAAA spaces/AAAA/messages/CCCC
./google react spaces/AAAA spaces/AAAA/messages/CCCC 👍
./google unreact spaces/AAAA spaces/AAAA/messages/CCCC thumbsup
./google upload spaces/AAAA [spaces/AAAA/threads/BBBB]
./google download spaces/AAAA/messages/CCCC/attachments/DDDD
./google thumbnail spaces/AAAA/messages/CCCC/attachments/DDDD display
./google preview spaces/AAAA/messages/CCCC/attachments/DDDD
```

### More than one account

Every command takes a leading `--slot=google:N`, with N from 2 to 8, for a further account. It comes before `--account=KEY`. Each slot has its own Keychain item, caches and encrypted files. Without it, a command uses the first account, as always. The app picks the slot for you.

**`forget`** removes a slot’s saved session, cache and drafts from this Mac without revoking access. The app uses it when you sign in twice as the same person, because revoking the copy could end the original.

`ROOM` is an `id` from `list`. `THREAD` and `TS` are the `thread` and `ts` of a message in that room.

- **`login`** can replace the session saved when the command started. If another window changes it during sign-in, the command stops. Use **`login --new`** for an empty slot or **`--reconnect=KEY login`** to accept only the original Google account, with the `account` key from `list`.
- If the app has no saved owner and a list fails or finds no conversations, the helper can return `signInSeen`. The app passes it back as `--seen` on sign-in. This checks for a change in another window before opening the browser. If the original session still has a valid drafts key, only its owner can reconnect through this route.
- **`--account=KEY check`** refreshes one saved sign-in and calls `spaces.list` with `pageSize=1`. It requires the account key from `list`. A success returns `check: "ok"` and the account key. A failed check reports a short reason without including Google’s response body. A changed account or Keychain approval requirement is reported separately.
- **`unlock`** explicitly requests Keychain access. Background commands return `needsApproval: true` if you need to reconnect.
- **`logout`** revokes access and removes the session and cache. If Google cannot be reached, the local copy is still removed and `error` says so. `google.json` stays. Revocation can sign your Google account out of other clients in the same Cloud project. Colleagues who signed in with their own Google accounts keep their access.
- **`list`** returns named spaces first, with `dm` false, then group chats and direct messages, with `dm` true. Google leaves most direct messages unnamed, so they are named after their members.
- **`list --resume`** gets a fresh list of conversations, looking up missing names and reusing remembered unread states. Splack checks unread activity in the background after the conversation loads. **`list --refresh`** checks up to 30 rooms during routine refreshes. Subsequent commands can be bound to the original account with a leading `--account=KEY` from `list`.
- **`sync`** is the app’s background refresh. It reads a plan from stdin, lists the conversations once and returns `pages`: messages and replies after each cursor in up to `take` conversations with new activity. It reads oldest first, up to 200 messages per page, and continues unfinished rooms on later passes. With an empty `epoch` it returns a starting time as `clock` and skips history. It never asks for access.
- With **`hints`** and read state permission, even the first `sync` can check Google’s [unread messages](https://developers.google.com/workspace/chat/api/reference/rest/v1/spaces.messages/search). `googleUnread` contains `{room, post}` entries, newest first. The text is an excerpt. `googleUnreadComplete` says whether the search finished. An incomplete search can add unread items. Only a complete one can clear them. If the search fails, `hintsFailed` tells the app to wait before trying again. `hintsRetryAfter` gives the delay in seconds when Google specifies one.
- **`history`** returns up to 40 top-level messages, oldest first. Times are local and 24-hour. If `hasMore` is true, **Load earlier** uses `--before=CREATE_TIME,MESSAGE` with the exact `createTime` and `ts` of the oldest loaded post. Preserve the fractional seconds and resource name. The helper scans from newest to oldest so later replies still count toward earlier messages.
- Without `--before`, `history` can include `googleReplies`: up to four recent replies per thread, 24 in total, within 64 KiB. Splack shows these replies from memory while it loads the thread. They come from the same history request.
- **`replies`** returns the latest 200 distinct messages in a thread, oldest first. The first message can be missing if the thread is longer or Google no longer returns it.
- **`send`** posts UTF-8 text from stdin as a new top-level message, up to 32,000 bytes.
- **`reply`** does the same in a thread. It never falls back to a new thread on purpose; see [Limits](#limits).
- **`edit`** replaces the text of one of your messages with text from stdin.
- **`delete`** deletes a message without asking. Google refuses if the message has thread replies, because deleting it would delete those too.
- **`react`** and **`unreact`** accept an emoji, a shortcode Splack knows, or a custom emoji name. Adding a reaction twice, or removing one that is not there, succeeds. A custom emoji can be added only if it is already on the message.
- **`upload ROOM [THREAD]`** opens a file chooser and shares one file, in a thread if you give one. Nothing appears in Google Chat until the whole file has been sent. Folders, apps, empty files and files over 200 MB are refused.
- **`share ROOM [THREAD] --files=ID,ID`** sends up to ten prepared [attachments](ATTACHMENTS.md) in one message, with an optional caption from stdin.
- **`download FILE_ID`** opens a save dialog and downloads the file. `FILE_ID` is the `id` of a file in a message. The file is written only once complete, and marked as downloaded so that macOS checks it when opened.
- **`thumbnail FILE_ID display`** returns an inline image up to 720 × 540 pixels and 2 MiB. **`preview FILE_ID`** returns a larger still when you click. Both check the upload on its original Chat message and return a base64 PNG in `thumbnail`. Pictures stay in memory. Neither command requests Drive access.

Google shows the app's name beside messages sent this way. In Splack, use **Aa** for formatting and **⇧⌘E** to preview a draft or reply. Shortcodes such as `:tada:` become emoji outside code. Splack turns suitable pipe tables into aligned monospace text. See [writing messages](PARITY.md#writing-messages) for limits.

### Mentions

In Splack, type `@`, then pick a person from the current conversation with the pointer, Return or Tab. The app uses the explicit ID list below. Pasted names and `@all` stay plain text. You can clear the selections with the `×` beside the mention count.

#### Standalone helper without an ID list

`send`, `reply` and `edit` turn `@Full Name` into a real mention, which **notifies that person**. `@all` notifies everyone in the room.

- The name must match a member's full display name. Upper and lower case do not matter.
- A name that matches nobody, or more than one member, is sent as plain text. To choose between people with the same name, write `<users/123>`, using the `user` of one of their messages.
- Text in backquotes and email addresses are left alone.
- If the member list cannot be read, nothing is sent and `error` says so.

These rules apply only without `--mentions`. They rely on the project's markup setting: new Chat apps [default to](https://developers.google.com/workspace/chat/format-messages) **Markdown**, where `<users/123>` is not a mention and `*bold*` is italic. Set **Markup syntax** to **Chat** on the Chat API Configuration page (step 4 of [Setup](#setup)).

#### Choosing exact people

Add `--mentions=` as the final argument to mention only the people you list, by ID:

```sh
printf 'Ask <users/123> and <users/456>' | ./google send ROOM --mentions=users/123,users/456
printf 'Ask <users/123>' | ./google reply ROOM THREAD --mentions=users/123
printf 'No mentions, even of @all' | ./google send ROOM --mentions=
printf 'Fixed' | ./google edit ROOM TS --mentions=
```

- **IDs** are `users/` and a number, as in the `user` of a message or room. List up to 50 different people, separated by commas without spaces. `users/all`, email addresses and names are refused.
- **The text** must contain `<users/123>` at least once for each person listed, outside backquotes.
- **Names stay text.** `@Full Name` and `@all` are sent as typed and notify nobody.
- **Other mention markup is refused**, even in backquotes: `<users/...>` for anyone not listed, `<users/all>`, and `<chat-user ...>`. Remove it or list the person. The text is never changed to make it fit.
- **Membership** is checked with Google on every send that lists someone, not from the cache. Everyone must be in that room, or invited to it. If anyone is not found, or the list cannot be read, nothing is sent. Only the first 3,000 members can be checked.
- **An empty list** mentions nobody and looks nobody up.
- **`edit`** accepts only the empty list. A mention already in the message becomes plain text.
- **Formatting** uses `MARKUP_SYNTAX_MARKDOWN` for recognizable Markdown with an empty mention list and no potential tags. Selected mentions, potential tags and ordinary messages use `MARKUP_SYNTAX_CHAT`. The helper translates common Markdown emphasis to Chat syntax outside code when needed.

There is no `huddle` command.

## Output

Every run prints one line of JSON to stdout, always with all three top-level fields. The exit status is 0 when `error` is empty and 1 otherwise.

```json
{"error":"","messages":[{"author":"Name","created":"2026-12-29T14:02:07.100","date":"2026-12-29","files":[{"id":"spaces/AAAA/messages/BBBB.CCCC/attachments/DDDD","name":"plan.pdf","size":0}],"mentioned":false,"mine":false,"participating":true,"reactions":[{"count":2,"glyph":"👍","mine":true,"name":"thumbsup"}],"replies":3,"text":"...","thread":"spaces/AAAA/threads/BBBB","time":"14:02","ts":"spaces/AAAA/messages/BBBB.CCCC","user":"users/123"}],"rooms":[{"dm":false,"group":false,"id":"spaces/AAAA","name":"general","unread":true,"user":""}]}
```

Rooms:

- **`dm`** is true for direct messages and group chats. **`group`** is true only for group chats.
- **`user`** is the other person's user ID in a one-to-one message, for mention suggestions. It is empty for groups, spaces and Chat apps, and until the members have been looked up.
- **`unread`** in `list` covers new messages and personal mentions since the room was last read. Splack also checks for unread replies separately during `sync`. An unread reply can keep the room bold even when its read time is newer than the reply.
- A message request may arrive before Google names the other person. Splack can show the sender’s name in a one-to-one conversation until the membership details arrive. This doesn’t accept the request or add the person as a contact.

Messages:

- **`ts`** is Google's message ID. **`created`** is its UTC timestamp to the millisecond, used to sort threads and search results. **`createTime`** is the full timestamp used for pagination.
- **`formatted`** is optional display text from Google’s Markdown `formattedText`. It is omitted when it would replace a readable name with an internal tag. Google can replace code fences with indentation and drop the language. Splack compares the two fields to recognize code and aligned tables when Google added the indentation. `text` remains the source for whole-message copies, search and edits. **`edited`** indicates a user edit. Successful sends and replies can return `sent` with the confirmed message and thread IDs.
- **`thread`** is the thread name to pass to `replies` and `reply`.
- **`reply`** is present and true for a reply in a thread.
- **`user`** is the sender's ID.
- **`date`** is the local day as `yyyy-MM-dd`, for day dividers. **`time`** is the local time.
- **`files`** lists files that `download` can fetch. `size` is always 0, meaning unknown, because Google does not report it. `image: true` means Splack can try to preview the upload. The helper checks the actual file before displaying it.
- **`mine`** is true for messages you sent.
- **`mentioned`** is true when someone else mentions you or everyone in this message.
- **`personal`** is present and true when someone else explicitly mentions your user ID. An `@all` mention alone doesn't add to the number on the [Dock badge](NOTIFICATIONS.md#dock-badge).
- **`participating`** is true on a thread's first message when you wrote it, replied, or were mentioned by name anywhere in the thread. `@all` does not count. It is false on replies. For a list of your threads, take messages with `participating` true and `replies` above 0.
- **`replies`** is the number of thread replies. It is 0 on the replies themselves.
- **`reactions`** have a `name`, which is the shortcode where Splack knows one, the emoji itself otherwise, or the name of a custom emoji. `glyph` is the emoji, or empty for a custom one. `mine` is true when you added it.

`error` can come with data, for example when a later page fails. Errors never contain tokens or message text.

## Limits

- **Replies outside named spaces:** We verified a two-way thread in one direct message. Google documents threaded replies only for named spaces. If it puts a reply elsewhere, the message has been sent and `error` says so.
- **Google Drive files** cannot be downloaded here, because that needs a separate Drive permission. They appear in `text` with a link instead of in `files`.
- **Inline pictures:** Google provides no small copy Splack can use. For visible Chat uploads, Splack reads up to 6 MiB for PNG, JPEG, GIF and WebP (16 megapixels) or 256 KiB for simple static SVGs. Larger images, HEIC, TIFF and BMP wait for a click. The viewer accepts up to 16 MiB of raster data or 1 MiB of SVG. [Download](ATTACHMENTS.md#open-a-picture) always requests the original.
- **File transfers** time out after an hour and are not resumed. They need free disk space for a temporary copy of the file. Files go only to and from `chat.googleapis.com`, and redirects are refused. Google blocks some file types, and an administrator can turn off file sharing.
- **Cancelling** a file dialog reports `upload cancelled` or `download cancelled` in `error`.
- **Message size:** Google's documentation gives both 32,000 bytes and 4 KB as the limit for text. The helper allows 32,000, so Google may reject a long message.
- **Unread activity:** Google’s search skips muted spaces, blocked senders and some app and private messages. Splack checks up to 200 results at most once a minute and keeps up to 100 unread Inbox items from that search per account. If the search is incomplete, missing results can stay unread. If search is unavailable, the conversation list still checks room read times, up to 100 rooms on a full refresh. Reading or marking messages in Splack never changes read state in Google Chat.
- **Reading a conversation:** The unread dot stays while the latest messages are loading, even if you can already see an older page. If the first load fails, choose **Try again**. If Google returns only replies and Splack knows the threads, choose **Open thread** or **Browse threads**, which lists the threads of that conversation, read or not. An unread message outside those pages stays in Inbox until it loads or you mark it read.
- **Your own reactions** need one request per message, so at most 10 changed messages are checked per run, newest first. Until then `mine` is false.
- **My threads** includes unread replies Google returns, even in threads you haven’t joined. Splack marks a reply read when it loads in the visible thread. Opening the conversation, seeing a temporary preview or trying to open a thread that fails to load leaves the reply unread. If the first message was deleted or falls outside the latest 200 messages, you can still read the available replies.
- **Editing** starts from plain text, so formatting and custom link text from the original are lost. `@Full Name` becomes a mention again, unless you pass `--mentions=`.
- **History off:** Google does not return messages from rooms where history is turned off.
- **Failed sends:** after a dropped connection, Splack retries once with the same request ID. If the retry fails, or Google returns a 503 with a positive retry delay, the message may have been sent. Check the conversation before sending again.
- **Rate limits:** Splack recognizes 429 and specific quota errors on 403. Background refresh waits, then reads less for a while. A 503 with a `Retry-After` header delays automatic reads without reducing the later refresh rate. Google can specify a number of seconds or an HTTP date.
- **Expired access token:** If a Google Chat read returns 401, Splack checks that the same person is still signed in, then tries the refused GET once with a renewed token. Reads in the same command share one refresh attempt. This recovery excludes downloads, unread search and commands that change anything.
- **Background refresh** starts with the oldest new messages and continues across passes. Each page holds up to 200 messages. If an entire page shares one timestamp, Splack can read up to five pages together. Splack leaves the cursor in place when it cannot finish that timestamp. A tie larger than the five-page limit can block progress. Catch-up progress lasts until you quit or disconnect.
- **Request limits:** ordinary sync reads up to two changed spaces at a time, with a total of eight `messages.list` attempts per pass, including retries and extra pages. `sync` with `fast: true` reads a single page after a confirmed `createTime`, oldest first. A focused thread adds `AND thread.name = …` and keeps the room cursor independent. A failed fast check waits for ordinary sync. Room history can omit replies to older messages, so it cannot replace a complete incremental read.
- **Large responses:** A separate unread check can examine up to 1,000 recent messages in one space. For this check, background refresh and thread reads, a first page larger than 8 MiB gets one more attempt at 100 messages.
- **Busy threads:** each history request scans at most six pages of 100 messages, including replies, and can return fewer than 40 top-level posts. Splack keeps up to 200 top-level posts in the open conversation. A deleted cursor message or a very active room can put the requested page out of reach.
- **Names:** Google may leave out names of people who have left or whom you don't share a conversation with. Their user ID is shown instead. Direct message names refresh after a week, and at most 200 new ones are looked up per run. Member lists used for mentions refresh after a day, when a name is not found, or when `--mentions` lists someone.
- **Links:** supported Markdown links keep their targets in the display copy. Google can omit a target from the underlying plain text.
- **Memory caps:** 8 MB per response, 1,000 rooms, 8,000 characters per message and 200 per name.

## Speed

Each command makes as few requests as it can, and asks Google only for the fields it uses.

- **`list`** makes one request per 1,000 rooms. Names and unread checks run side by side, 16 at a time each. Later runs check only rooms that were unread or have new activity.
- **`history`** usually makes one request, plus one for each message whose reactions changed.
- When the window is active, Splack can load likely conversations ahead of time. This includes a highlighted Google Chat result in another account when you type in **⌘K**. Each account allows up to six such reads a minute and keeps up to six pages in memory for 15 minutes. A page older than ten seconds or carried over from an account switch refreshes in place. Loading ahead leaves your unread markers alone.
- **`send`**, **`reply`** and **`edit`** make one request, plus a member lookup when a mention is not in the cache or `--mentions` lists someone.

Every command is a new process, so each one opens a new connection to Google.

## Troubleshooting

- **`SERVICE_DISABLED`:** enable the Chat API (step 2), then wait a few minutes.
- **Reading works but sending returns `NOT_FOUND` or `PERMISSION_DENIED`:** complete step 4. The space may also allow only managers to post.
- **`ACCESS_TOKEN_SCOPE_INSUFFICIENT`:** choose **Sign in again** in Accounts and allow the missing permission.
- **`client_user_mismatch`:** the client only allows the account that created it. Ask for a Desktop client your team can use.
- **`127.0.0.1:47825 is in use`:** another manual sign-in is still waiting. Finish it, or wait five minutes.
- **HTTP 401 on a read:** when Google refuses a GET for a conversation list, history, replies, background sync or an image preview, Splack can refresh once and retry that request. It checks that the saved sign-in is still the same and that Google confirms the user and client. A second refusal stops the retry. Splack never repeats sends, edits, uploads or reactions this way.
- **`invalid_grant`:** the sign-in expired or was revoked. Use **Reconnect** or **Sign in again** with the same account.
- **Google refuses the client ID:** check that it belongs to a Desktop app and is still active. If Google needs the secret, choose **Sign-in options → Choose client file…** and select the original Desktop app JSON.
- **Google says access is blocked:** the account is outside your organization, or an administrator must allow the app.

## Tests

The tests are offline: they use stubbed responses and a loopback socket, and never touch the Keychain, a browser or an account.

```sh
sh scripts/test-helpers.sh
```
