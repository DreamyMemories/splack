# What Splack supports

This page describes Splack 0.2.4.

Splack connects up to eight accounts: any mix of Slack workspaces and Google Chat accounts. Switch from the workspace rail or **⌘K**, or view several side by side. Manage sign-ins under **Settings → Accounts**.

| Feature | Slack | Google Chat |
| --- | --- | --- |
| Conversations | Joined public and private channels, DMs and group DMs | Spaces, DMs and group chats |
| History | 40 top-level posts per page, up to 200 in the open room | Same display limits. Each read scans up to six API pages including replies. |
| Threads | Read and reply. Optionally show a text reply in the channel or DM too. Replies with files stay in the thread. Very long threads load in stages and show the most recent replies. | Read threads in spaces, group chats and DMs, even when the first message is unavailable. Google only documents threaded posting for named spaces. |
| Search | Loaded messages and replies, plus optional workspace search with **⌘F** | Loaded messages and replies |
| Mentions | Pick a person from known workspace members | Pick a participant. Membership is checked before sending. |
| Emoji and reactions | Standard emoji, skin tones, workspace images and aliases | Standard emoji and skin tones. Custom reactions require an existing reaction on that message. |
| Edits and deletion | Your own messages. Complex blocks can prevent a safe edit. | Your own messages. Google refuses deletion when it would remove replies. |
| Files | [Paste, drop, edit and attach](ATTACHMENTS.md) in a conversation or thread. Click a picture to preview it. Use **←** and **→** to browse, **⌘C** to copy the preview, or **Download** to save the original. | Same attachment tools and viewer. Chat uploads can appear inline, including simple SVGs. Open Drive links separately. |
| People | Avatars and profiles. A profile can show **Away** when Slack confirms it. | Names where available. Click a person for their name and your existing direct message. The Chat API does not expose other people’s availability. |
| Link previews | GitHub pull requests and issues, and Linear issues, [when you ask for them](LINKS.md) | Same |
| Unread activity | Local unread markers for conversations, mentions, DMs and threads. Slack’s API can’t give Splack complete unread counts for the workspace. | Splack also checks [what Google marks unread](GOOGLE.md#limits). Unread replies appear in Inbox and My threads. They stay unread until they load in the open thread or you mark them read. |
| Notifications | Opt-in [macOS notifications](NOTIFICATIONS.md) with sound choices and inline replies | Same |
| Calls | Open a Huddle in Slack or a browser | No calling controls |

## Getting started

For [Slack](SLACK.md#setup), paste a teammate’s setup message or create one app for your workspace. Everyone signs in individually. For [Google Chat](GOOGLE.md#setup), use your team’s Google Desktop client ID or select its private client file. Workspace policies can require admin approval.

In **Settings → Accounts**, [Test connection](GOOGLE.md#test-a-connection) checks one Google sign-in and whether it can list conversations. It sends no message. Use **Reconnect** or **Sign in again** to restore access to the same account and keep its drafts.

After opening a Slack conversation, choose **Settings → Accounts → Set up an agent…** to copy a configuration for that conversation and its threads. The [optional tools](../src/agent/AGENT.md) are built separately. Splack doesn’t install them or connect an agent. This read-only setup is unavailable for Google Chat.

Choose **Customize Splack** before signing in, or pick your preferences after connecting your first account. You can go straight to your messages with **Open Splack**. The welcome screen offers Mocha, Blood Red and Latte, app zoom, notifications and two independent keyboard options. Both keyboard options and notifications start off. In a short window, **More options** takes you to the controls below the previews.

The blue preview shows how **↑** in an empty draft opens your last message for editing. Another **↑** skips other people’s messages, **↓** goes forward and **Esc** goes back to the draft. In a thread, these keys browse your replies. Once you change the text, press **Return** to save, **Esc** to close the editor and keep your changes, or **Cancel** to discard them. Edit the same message again to pick up where you left off. Splack keeps up to 20 unfinished edits per account, only [until you quit or sign out](STORAGE.md#what-comes-back).

The red preview shows how **Esc** leaves the composer, **k** and **j** select messages and **i** returns to typing. It follows your Vim bindings. In Vim navigation, **l** opens the selected message’s thread, then moves to its reply box. **h** closes the thread, then goes to the sidebar. To move between split panes, use **⌥⌘** and an arrow, **⌘[** or **⌘]**. Click either preview to play or pause, or focus it and press **←** or **→** to step through it. Both use fictional messages. With macOS Reduce Motion on, playback starts only when you ask and the keys stay in place.

Revisit the previews under **Settings → Keyboard shortcuts → Preview keys**. Choose **Version** in the sidebar for the installed build, release highlights and newer versions. [Updates](UPDATES.md) explains how newer releases are checked.

## Writing messages

Drag over text in a conversation or thread and press **⌘C** to copy just that part of a message. Double-click a word, triple-click a line or **Shift-click** to extend the selection. **Esc** clears it. A selection stays inside one message. When you copy cells from a table, tabs separate the columns. Right-click a message to copy the whole thing.

Use **Aa** to format a selection or **⇧⌘E** to preview the draft. In an empty draft or narrow pane, use **⌘K → Format message**. **Shift-Return** adds a line and continues a list. **Return** sends, except when a suggestion is active: Return or Tab accepts the selected person or emoji first. Start an emoji name with a colon and two characters, such as `:la`.

Switching conversations keeps your place and selection in a draft. When a line gets too long to fit beside the controls, they move below it. A tall window shows up to 12 lines. In **Settings → Appearance → Text cursor**, choose **Bar** (the default), **Block** or **Underline**. All three insert text at the cursor in messages and thread replies.

The reply count in the conversation lights up when you type a reply or attach a file. Clear the draft and it fades again. A bold count with a dot means the thread has unread replies. Spaces and blank lines alone don’t enable Send.

If the connection drops after you send, Splack may be unable to tell whether your message arrived. Your draft stays editable. Check the conversation or thread when you reconnect. **Dismiss** clears the warning and lets you send again. It never sends or deletes the draft. If the message is already there, clear the draft to avoid posting it twice.

Pasting plain text preserves paragraphs, indentation, blank lines and tabs. Line endings become `LF`. Splack renders common Markdown headings, lists, quotes, emphasis, links, inline code, fenced code and pipe tables. Preview shows up to 512 wrapped lines and leaves the full draft in the editor. Drafts can be up to 256 KiB; [Slack](SLACK.md#commands) and [Google Chat](GOOGLE.md#limits) have smaller sending limits. Copying a whole message uses the provider’s text, which may differ from the Markdown originally sent.

Tables use the available message width, with a limit on how far short columns spread. Wide tables tighten the spacing and wrap longer cells. In very narrow views, each value appears beside its heading. For other clients, Splack sends suitable tables as aligned, fenced text. It leaves the source alone when conversion would exceed 4,000 escaped characters, interfere with a selected mention or change an unsafe block. The parser handles up to 40 columns and 2,000 body rows. Other clients can wrap wide columns differently.

To highlight code, put a language name such as `typescript`, `python`, `json` or `sh` after the opening three backticks. The draft preview, messages and thread replies use [your theme’s colors](THEMES.md). Highlighting happens on your Mac. If a service drops the language, Splack recognizes some common first lines. Unrecognized code stays in plain monospace.

Each service has its own formatting rules. Splack uses Markdown for compatible messages and the provider’s chat syntax for explicit mentions and some other content. Pasting names or mass mentions into Splack does not select anyone. The [standalone Google helper](GOOGLE.md#mentions) has different defaults.

## Search

Open **⌘K** and start typing. Try `>` for actions, `@` for people and groups or `#` for channels and spaces. Use the arrows to select a result. **Tab** fills in the highlighted suggestion and leaves the palette open. When there’s nothing to complete, Tab changes section. **Shift-Tab** moves back. **Return** opens a result or runs a command.

Before you type, Splack suggests people and conversations you write to often. Names that match equally well are ordered by [your own activity](STORAGE.md#what-comes-back). When you use several accounts, the provider and workspace identify each result. A symbol marks conversations already open elsewhere. The Actions tab puts frequently used commands first.

Type a person’s name to find their direct messages across accounts. Strong name matches come before group chats that include that person. To find a group, type several names in any order. The same search works when opening a tab or split.

| Try | What it looks for |
| --- | --- |
| `from:mya` then **Tab**, then `has:link` | Links from a suggested sender. Small typos work for names, filters and actions. |
| `in:design in:general is:unread` | Unread items in either conversation. Repeating `from:` also widens a search. |
| `from:me has:image after:7d` | Images you sent after the date seven days ago. |
| `is:thread before:today "release notes"` | Replies or threads containing the phrase before today. |

`has:` accepts `file`, `link`, `image` or `reaction`. `is:` accepts `unread`, `mention`, `thread` or `dm`. Dates are exclusive. Use `YYYY-MM-DD`, `today`, `yesterday`, `3d` or `2w`. Message words themselves match literally.

⌘K searches loaded messages across accessible accounts, with up to 50 message results. It labels the originating account. **⌘S** saves or removes a search for the current account. Saved searches appear in the palette. **⌘F** continues a search in the active workspace, where Slack also offers a provider search.

## Navigation and updates

- **⌘Z** undoes hiding, showing, pinning or unpinning a conversation. If you type in your draft afterward, **⌘Z** undoes that typing first. You can also use the command palette or change **Undo hide or pin** in **Settings → Keyboard shortcuts**. Splack keeps up to 32 sidebar changes in memory and clears them when you switch accounts.
- At 100% zoom, messages start 10 points closer to the title than in 0.2.3, in single and split views, with or without the workspace rail.
- **⌥⌘[** switches back to the previous conversation in this pane, even across accounts. Press it again to return. Change **Back to previous conversation** in **Settings → Keyboard shortcuts**.
- **⌘+** or **⌘=** enlarges the entire interface, **⌘−** makes it smaller and **⌘0** resets it. Splack remembers your zoom from 75% to 150% across accounts. **Settings → Appearance** lets you change app zoom and message font independently. On a small window, an open thread can fill the conversation area; close it to see the conversation again.
- Drag the dividers to resize the conversation sidebar and thread panel. Double-click a divider to restore its automatic width. With a divider focused, use **←** or **→** to move it in 16-point steps. Escape cancels a drag. **⌘K → Reset panel widths** restores both defaults after a resize. Narrow windows temporarily hide the sidebar when a thread is open.
- **⌘T** opens a new tab picker. Type to find a conversation, or press **Tab** for threads. **Return** opens the selection and **Esc** cancels. **⌥⌘T** opens the current thread at full width in a new tab, or takes you straight to the thread picker. Use **⌘1–6** to jump to a tab, **⌃Tab** for the next tab and **⌃⇧Tab** for the previous one. Tabs with matching names show their accounts when they differ.
- In a full-width thread, **×** in the thread header takes you back to the conversation in that tab. **×** on the tab closes the tab. When tabs are too narrow for their own **×**, the one beside **+** closes the selected tab. Switching tabs or panes keeps your draft and clears Slack’s **Also send** checkbox. Select it again if you want to share the reply with the conversation.
- Keep up to six panes across tabs. **⌘D** splits right, **⌘\\** splits down and **⌘E** maximizes or restores the focused pane. Move between panes with **⌘[**, **⌘]** or **⌥⌘** and an arrow. **⌘W** closes the focused pane. When it's the only pane in a tab, the tab closes too. The last conversation stays open.
- The outlined pane is the active one: the sidebar, search, shortcuts and composer apply to it. The others show their messages, open thread and draft, and scroll in place. Click a message in another pane to focus it, or use the down arrow at the bottom center of that pane to jump to its newest messages without changing focus. Drag a title onto the edge of another pane to move it there, or onto its middle to swap the two. Double-click the space between panes to make both sides equal. A window too small for the layout shows the active pane until there is room again.
- Two panes on the same room or thread keep separate drafts and attachments. Closing a pane keeps a single unsent draft. If closing would combine drafts, Splack asks you to send or clear one first. Switching accounts waits for pending writes.
- When you split the window across accounts, each pane shows its account beside the conversation name. Visible panes can load pictures before you focus them. Loaded avatars and custom emoji stay visible when you switch focus.
- Hover over **Channels** or **Spaces**, **Direct messages** or **Group chats** to reveal the sort icon. When the only section has no heading, right-click a conversation and choose **Sort conversations**. Each section remembers its choice per account: **Most recent**, **Unread first**, **Name** or **Custom**. Dragging a conversation or moving it with the keyboard switches that section to Custom. Pins keep their own order.
- Direct messages start in **Most recent** order. New messages and replies count, including your own. Opening a conversation or typing a draft doesn’t move it. [Slack](SLACK.md#limits) can leave dates out, so conversations without a known date come last. Other sections start in name order. Splack keeps any order you already set by hand.
- Cached conversations open immediately on both services. Google Chat can also show the latest replies while the rest of a thread loads. Three dots move in a wave in the middle of an empty conversation or thread while it loads. They stay still with Reduce Motion on or when another window is active. If the first page fails to load, **Try again** requests it again without changing your draft.
- The bookmark in a thread adds it to **My threads → Following** on this Mac.
- From a Slack conversation, use **⌘K → Open Huddle** or **Open Huddle in browser**.
- In a thread, replies from one person within five minutes can share a name and avatar. Hover over a reply or select it with the keyboard to show its actions. You can also right-click a reply.
- While Splack runs, it also checks other conversations and followed threads of every connected account in the background: about every 20 seconds for the open account, every minute for the others, and less often when the window is in the background. It stops for an account that needs you to reconnect, and never asks by itself.
- Open **Inbox** with **⇧⌘A**. Keys **1–5** select All, Unread, Mentions, Direct messages or Thread replies. Press **j** or **k** to move, **u** to mark an item read or unread and **Return** to open it. **⌘J** jumps to the first unread message in a conversation. Your read markers stay local.
- Splack normally refreshes the active conversation every 20 seconds, the open thread about every minute and the conversation list about every five minutes. Provider limits and connection failures can extend those intervals. Splack checks periodically while running; quitting stops notifications and sync.
- Sending or receiving a message in the focused conversation or thread can start [faster checks](SYNC-0.2.4.md). The first check comes after about three seconds, then about every five seconds during an exchange. Checks slow down when the conversation goes quiet. Slack needs to have returned more than 15 messages in a single page of history or replies first.
- After wake or a network change, Splack waits for a usable connection and two seconds without another change before catching up. Provider waits still apply. Reconnecting never sends a saved draft.
- If a refresh fails while you’re offline, loaded messages stay visible. Splack retries automatically. A workspace that repeatedly fails to connect shows **Reconnecting…** in **Settings → Accounts**.
- If you start Splack offline, choose **Try again** once you’re online. Splack verifies your saved account and returns you directly to your [conversation and draft](STORAGE.md). Holding Return through the switch or using it to confirm text in an input method won’t send the draft.
- **Settings → Version** shows what changed in each release and checks GitHub for [signed updates](UPDATES.md). Splack downloads new versions automatically by default and waits for **Update now** to restart. If you’re using 0.1.0 or earlier, install the latest release by hand.
- The [Dock badge](NOTIFICATIONS.md#dock-badge) counts unread personal mentions across connected accounts. Other unread Inbox activity shows a white dot on red. A Slack thread reply shared in a channel counts once. Reading either copy clears it.

## Verification

Live checks covered browser sign-in, returning to a saved conversation, channels or spaces, DMs, groups, earlier messages and threads on both providers. Slack checks also covered self-DM delivery with Markdown, search, presence, avatars, workspace emoji and image previews. In Google Chat, we exchanged messages in a one-to-one DM and verified that replies stayed in the same thread in both clients.

Slack setup messages, Google client ID sign-in, the connection test, reconnect checks and read-only agent setup were tested with fictional accounts and local fixtures. The public build has no bundled Google OAuth client. Test ID-only sign-in and refresh with your own Desktop client; Google may require the original client file.

For 0.2.4, we [compared active conversations and recovery with 0.2.3](SYNC-0.2.4.md#offline-comparison) using fictional accounts and offline helpers. Automated tests covered Return key repeats and input-method composition. On a Mac, we checked the spacing in single and split panes and used a remapped shortcut and the command palette to undo sidebar changes.

For 0.2.3, we simulated connection failures on a Mac with fictional accounts. An offline launch kept saved messages and drafts hidden until the account check succeeded. Open conversations and threads refreshed automatically after the connection returned. A draft edited offline survived, and an unconfirmed reply stayed on hold through recovery and after quitting.

Offline paste checks used 32 generated responses with 31 tables, including multilingual text, escaped pipes, nested code fences and a 300-row example. Both composers preserved the text after line-ending normalization. The previews matched after local conversion to the outgoing format. These checks cover Splack’s rendering; the receiving app can still display the message differently.

A separate Slack self-DM check verified a parent and reply, edits, reactions, files shared together with a caption, downloads, image thumbnails and deletion of those test items. A connected Slack window also passed read-only checks for Inbox, palette sections, nested splits, maximizing a pane and restoring the original view.

On macOS we verified notification permission, audio output during a sound preview and delivery of a local test to Notification Center. We tested clicks and replies with a simulated notification center and account helpers. Banner appearance and a real inline reply still need a manual check. Google unread search and inline thumbnails, Slack reply broadcasts and authenticated private link previews have offline coverage only. Complex Slack app cards and forwarded content can differ from the official client.

We downloaded the [0.2.4 ZIP and disk image](https://github.com/DreamyMemories/splack/releases/tag/v0.2.4) from GitHub, checked both SHA-256 checksums and verified the signed update manifest against the public ZIP. Both archives contain the same app. In isolated tests, the updaters shipped in 0.2.0, 0.2.1, 0.2.2 and 0.2.3 each found, downloaded and verified 0.2.4 both automatically and on request. The 0.2.4 updater reported **Up to date**. We tested installation, restart and rollback with simulated releases.

See [local storage and recovery](STORAGE.md), [performance measurements](PERFORMANCE.md), [Slack limits](SLACK.md#limits) and [Google Chat limits](GOOGLE.md#limits).
