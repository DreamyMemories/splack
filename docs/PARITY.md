# What the 0.1.0 preview supports

Splack connects one Slack workspace and one Google Chat account at a time. Switch between them from the workspace rail or **⌘K**. Manage sign-ins under **Settings → Accounts**.

| Feature | Slack | Google Chat |
| --- | --- | --- |
| Conversations | Joined public and private channels, DMs and group DMs | Spaces, DMs and group chats |
| History | 40 top-level posts per page, up to 200 in the open room | Same display limits. Each read scans up to six API pages including replies. |
| Threads | Read and reply. Very long threads can be cut short. | Read and reply. Google documents threaded posting for named spaces. |
| Search | Loaded messages and replies, plus optional workspace search with **⌘F** | Loaded messages and replies |
| Mentions | Pick a person from known workspace members | Pick a participant. Membership is checked before sending. |
| Emoji and reactions | Standard emoji, skin tones, workspace images and aliases | Standard emoji and skin tones. Custom reactions require an existing reaction on that message. |
| Edits and deletion | Your own messages. Complex blocks can prevent a safe edit. | Your own messages. Google refuses deletion when it would remove replies. |
| Files | Attach in a conversation or thread, download and preview supported images | Attach in a conversation or thread and download Chat files. Open Drive links separately. |
| People | Avatars, profiles and active or away indicators when available | Names where available. The Chat API does not expose other people’s availability. |
| Unread activity | Local thread activity and mentions. No workspace-wide channel unread badges. | Approximate room badges from read times, with permission. Opening a room in Splack leaves Google’s read state unchanged. |
| Calls | Open a Huddle in Slack or a browser | No calling controls |

## Writing messages

Use **Aa** to format a selection or **⇧⌘E** to preview the draft. **Shift-Return** adds a line and continues a list. **Return** sends, except when a suggestion is active: Return or Tab accepts the selected person or emoji first. Start an emoji name with a colon and two characters, such as `:la`.

Pasting plain text preserves paragraphs, indentation, blank lines and tabs. Line endings become `LF`. Splack renders common Markdown headings, lists, quotes, emphasis, links, inline code, fenced code and pipe tables. Preview shows up to 512 wrapped lines and leaves the full draft in the editor. Drafts can be up to 256 KiB; [Slack](SLACK.md#commands) and [Google Chat](GOOGLE.md#limits) have smaller sending limits. Copying a received message uses the provider’s text, which may differ from the Markdown originally sent.

Splack draws tables in columns where they fit. Narrow views can show each value beside its column heading. For other clients, Splack sends suitable tables as aligned, fenced text. It leaves the source alone when conversion would exceed 4,000 escaped characters, interfere with a selected mention or change an unsafe block. The parser handles up to 40 columns and 2,000 body rows. Other clients can wrap wide columns differently.

Each service has its own formatting rules. Splack uses Markdown for compatible messages and the provider’s chat syntax for explicit mentions and some other content. Pasting names or mass mentions into Splack does not select anyone. The [standalone Google helper](GOOGLE.md#mentions) has different defaults.

## Navigation and updates

- **⌘K** searches conversations, loaded messages and actions. Use Tab or Shift-Tab to move between sections, arrows to select and Return to open. Start with `>` for actions, `@` for people and groups, or `#` for channels and spaces. Message search returns up to 50 results.
- Drag the dividers to resize the conversation sidebar and thread panel. Double-click a divider to restore its automatic width. With a divider focused, use **←** or **→** to move it in 16-point steps. Escape cancels a drag. **⌘K → Reset panel widths** restores both defaults after a resize. Narrow windows temporarily hide the sidebar when a thread is open.
- Pin, reorder, hide and restore conversations locally. The bookmark in a thread adds it to **My threads → Following** on this Mac. The inbox is built from loaded conversations and saved threads.
- Splack normally refreshes the active conversation every 20 seconds, the open thread about every minute and the conversation list about every five minutes. Provider limits and connection failures can extend those intervals. Desktop notifications and a real-time event stream are outside this preview.

## Verification

Live checks covered browser sign-in, returning to a saved conversation, channels or spaces, DMs, groups, earlier messages and threads on both providers. Slack checks also covered self-DM delivery with Markdown, search, presence, avatars, workspace emoji and image previews. Google Chat checks used reads and local drafts only.

Offline paste checks used 32 generated responses with 31 tables, including multilingual text, escaped pipes, nested code fences and a 300-row example. Both composers preserved the text after line-ending normalization. The previews matched after local conversion to the outgoing format. These checks cover Splack’s rendering; the receiving app can still display the message differently.

Automated fixtures cover Google writes, Slack thread replies, edits, deletion, reactions and file transfers. Those paths still need live verification. Complex Slack app cards, forwarded content and broadcast replies can differ from the official client.

See [local storage and recovery](STORAGE.md), [performance measurements](PERFORMANCE.md), [Slack limits](SLACK.md#limits) and [Google Chat limits](GOOGLE.md#limits).
