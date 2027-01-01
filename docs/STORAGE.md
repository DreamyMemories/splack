# Drafts and history on this Mac

Splack saves drafts for connected accounts on this Mac. You can quit with a half-written message or reply and come back to it. **Reopening a conversation requires a connection**: Splack asks the provider for your current conversation list before showing saved content. It then refreshes the open conversation.

## What comes back

- Unsent messages and replies, including the people you explicitly chose to mention. Two panes on the same conversation can keep separate drafts. If the layout can’t be restored and there are two drafts, open the conversation and split it to see the other draft. If a send was still in progress when Splack closed, check the conversation before trying again. Reopening never sends a draft.
- Up to 20 saved searches per account, each at most 1,024 UTF-8 bytes. Searches live in encrypted history. When the list fills up, saving another search replaces the least recently used one.
- Conversation and mention suggestions use counts from your confirmed sends and your own messages in loaded history. Splack keeps up to 200 conversations, 100 people and 24 recent visits per account. A burst of messages counts less than repeated conversations over time. A count loses half its weight every 14 days relative to the latest activity. These numbers stay in encrypted history on this Mac. Opening a picker doesn’t change your sidebar order.
- The blank command palette promotes up to five actions you use frequently. Splack remembers the last 24 palette actions per account, excluding account switches. Typing still ranks commands by how closely they match.
- Recent messages from up to 12 conversations. The open conversation can hold 200 top-level messages. Other conversations normally keep the most recent 40. Splack also remembers the latest known message time for each conversation so it can sort the sidebar after a restart.
- Up to 100 threads, the open thread or My threads view, the selected filter, followed threads, expanded messages and reading positions. While Splack runs, threads open in any pane can keep 200 replies each. On reopening, Splack restores up to 200 replies in the selected thread and 20 in each other thread.
- Inbox: up to 200 recent direct messages, mentions and thread replies per account, and what you have read or marked unread. Splack can pick up what you read elsewhere in Google Chat. A thread can stay unread after you open its conversation. Your own choices in Splack stay on this Mac and never change read state in Slack or Google Chat.

**Unfinished edits to sent messages don’t come back after you quit.** **Esc** closes the editor and keeps your changes in memory, up to 20 edits per account. They stay when you switch conversations or accounts, but quitting or signing out clears them. Save them first, or copy their text from [**Settings → Version**](UPDATES.md#unsaved-message-edits). They are separate from the encrypted drafts described below.

If a conversation is missing from the list at launch, Splack keeps its saved draft out of view. A later refresh can bring it back.

Opening a draft with `--compose` checks the account and conversation before putting the text in the composer. A saved draft takes precedence. If the list is incomplete, choose **Try again** or **Copy draft**. A retry checks the same account. Leaving setup discards the text from the command line. You can run the command again to bring it back.

With no connected account, Splack shows the welcome screen. Developer previews (`--demo` and `--headless-render`) use fictional conversations, skip saved accounts and preferences, and disable sign-in.

## What is encrypted

Splack keeps two files, `drafts` and `history`, under each account’s folder. The first Slack workspace and the first Google account use the provider’s name. Others add a number:

```text
~/Library/Application Support/Splack/slack/
~/Library/Application Support/Splack/google/
~/Library/Application Support/Splack/slack-2/
```

The helpers use Apple CryptoKit’s AES-256-GCM with a random key stored in that account’s login Keychain item (`splack.slack-cli` or `splack.google-cli`, then `splack.slack-cli-2` and so on). Every account has its own key. Decryption checks the provider, the account and its number, and the file type. The folders are private to the current macOS user and marked for exclusion from backups. Treat drafts as local, with no recovery copy on another device.

Each account has 2 MiB for drafts and 8 MiB for history, including encoded metadata. If history gets too large, Splack drops inactive replies and conversations first, then the messages listed in Inbox. Read markers stay. An oversized draft collection causes a save warning. A history eviction cannot remove a saved draft.

If Splack can’t identify a damaged sign-in, it checks that the saved session is still the one that failed before starting sign-in and again before replacing it. If another window repaired or replaced the session, reopen Splack to pick up that change. The check stays in memory.

**Signing out removes the local key and clears saved drafts and history for that account.** Other accounts keep theirs, and switching between accounts keeps them all. Use **Reconnect** or **Sign in again** to keep your drafts. When Splack knows which account you’re reconnecting, it checks the identity before saving the new sign-in. Use **Add Slack workspace** or **Add Google account** for a different account. Replacing a session from the command line can discard its key. Copy important drafts before signing out, replacing a sign-in or reverting to a build that predates encrypted storage.

If you start adding accounts in two windows at once, the first sign-in to finish keeps its place. Reopen Splack and add the other account in a separate slot.

## What is stored separately

| Location | Contents |
| --- | --- |
| `~/Library/Preferences/local.splack.theme` and companion files | Theme, message font, text cursor style, app zoom, panel widths, arrow editing, Vim navigation, changed keyboard shortcuts, last provider and conversation IDs, sidebar order and section sort choices, pins, hidden conversations, collapsed sections and the public Slack Client ID |
| `~/Library/Preferences/local.splack.theme.panes` | Tab order, split layouts, focused panes, opaque account keys, conversation and thread IDs and which pane uses each draft. Draft text stays encrypted. Splack confirms membership before showing a conversation. |
| `~/Library/Preferences/local.splack.theme.updates` | Whether to check for and download updates automatically |
| `~/Library/Application Support/Splack/updates/` | The time and signed details of the last update check, any downloaded update with its signature, and the result of the last installation. During installation it also holds the previous version. [How updates work](UPDATES.md) |
| `~/Library/Preferences/local.splack.theme.links` | Link preview mode and whether GitHub and Linear are connected. [Keys are in the Keychain and previews stay in memory](LINKS.md#privacy). |
| `~/Library/Preferences/local.splack.theme.notify` | [Notification settings](NOTIFICATIONS.md), names of imported sounds, and the account and conversation IDs you muted |
| `~/Library/Sounds/Splack-*` | Copies of the sounds you chose for notifications |
| `~/Library/Preferences/local.splack.theme.accounts` | Account order, display names, last conversation IDs, an opaque account key for each and the public Client ID of additional Slack workspaces. |
| `~/Library/Preferences/local.splack.theme.slack-quota` | Up to eight public Slack Client ID and workspace ID pairs eligible for faster checks. Each pair needs confirmation from the signed-in helper after launch. Signing out clears its entry. |
| `~/Library/Caches/splack.slack-cli/` | Slack user and workspace IDs, names, avatars, workspace emoji and when rate-limited API calls can resume. Additional workspaces use `splack.slack-cli-2/` and so on. |
| `~/Library/Caches/splack.slack-cli.quota/holds.json` | Method cooldowns shared by sign-ins to the same Slack app and workspace. The helper uses a hash of the pair. These waits survive sign-out. |
| `~/Library/Caches/Splack/google-cache.json` | Google Chat names, member lists used for mentions, read times and reaction ownership. Additional accounts use `google-cache-2.json` and so on. |

These preferences and caches are outside the encrypted message files. If you choose a Google OAuth client file, it stays where you put it. Keep it private. A [preconfigured build](GOOGLE.md#build-with-google-sign-in-configured) includes only a public Google client ID. Files you download and content you copy to the clipboard are outside Splack’s storage.

Images and files waiting in a draft are copied to a private temporary folder until you send or remove them, or quit. See [images and files](ATTACHMENTS.md#how-it-works).

Slack and Google Chat image previews stay in memory. History can contain file names, identifiers, image flags and dimensions. A page loaded ahead of time stays in memory until you open that conversation or Splack evicts the page. Google Chat reply previews stay in memory too. The full thread and Inbox excerpts can be saved in encrypted history. While Splack is open, anyone using your unlocked Mac may be able to read the chats on screen.

## When a save fails

Splack waits briefly after a change, then saves in a background process. Switching accounts and quitting request an immediate save. A forced quit or a sudden shutdown can lose the most recent edits.

- **Keychain access:** A rebuild can change the app’s signature. Background work pauses if macOS needs permission. Choose **Settings → Accounts → Reconnect → Review Keychain access** and check that you trust the build before approving it.
- **Couldn’t open drafts or saved messages:** Keep the window open, check available disk space and press **⌘R** to retry. Copy important drafts somewhere private before closing. Splack leaves unreadable or newer files alone.
- **Another window changed the same draft:** Splack merges changes to different drafts. If two windows changed the same draft, the conflicting window stops saving. Copy the version you want to keep before closing either window, then reopen one copy of Splack and reconcile the text there.

For provider-specific settings, see [Slack](SLACK.md) and [Google Chat](GOOGLE.md).
