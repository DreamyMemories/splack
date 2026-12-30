# Drafts and history on this Mac

Splack saves drafts for connected accounts on this Mac. You can quit with a half-written message or reply and come back to it. **Reopening a conversation requires a connection**: Splack asks the provider for your current conversation list before showing saved content. It then refreshes the open conversation.

## What comes back

- Unsent messages and replies, including the people you explicitly chose to mention. If a send was still in progress when Splack closed, check the conversation before trying again. Reopening never sends a draft.
- Recent messages from up to 12 conversations. The open conversation can hold 200 top-level messages. Other conversations normally keep the most recent 40.
- Up to 100 threads, the open thread or My threads view, the selected filter, followed threads, expanded messages and reading positions. The open thread can keep 200 replies; inactive threads keep up to 20 each.

If a conversation is missing from the list at launch, Splack keeps its draft out of view. A later refresh can bring it back. Opening a draft with `--compose` also checks access. If a saved draft already exists, that draft takes precedence.

The demo uses fictional conversations. Launching with `--demo` or `--headless-render` skips saved accounts and preferences.

## What is encrypted

Splack keeps two files, `drafts` and `history`, under each provider’s folder:

```text
~/Library/Application Support/Splack/slack/
~/Library/Application Support/Splack/google/
```

The helpers use Apple CryptoKit’s AES-256-GCM with a random key stored in the provider’s login Keychain item (`splack.slack-cli` or `splack.google-cli`). Decryption checks the provider, account and file type. The folders are private to the current macOS user and marked for exclusion from backups. Treat drafts as local, with no recovery copy on another device.

Drafts have a separate 2 MiB limit per provider. History has an 8 MiB limit. These limits include the encoded metadata. If history gets too large, Splack drops inactive replies and conversations first. An oversized draft collection causes a save warning. A history eviction cannot remove a saved draft.

**Signing out removes the local key and clears saved drafts and history for that provider.** Switching between Slack and Google Chat keeps both accounts. Reconnect to the same account to keep its drafts. Replacing it with another account discards its key. Copy important drafts before signing out, replacing a sign-in or reverting to a build that predates encrypted storage.

## What is stored separately

| Location | Contents |
| --- | --- |
| `~/Library/Preferences/local.splack.theme` and companion files | Theme, font, panel widths, Vim preference, last provider and conversation IDs, sidebar order, pins, hidden conversations, collapsed sections and the public Slack Client ID |
| `~/Library/Caches/splack.slack-cli/` | Slack user and workspace IDs, names, avatars and workspace emoji |
| `~/Library/Caches/Splack/google-cache.json` | Google Chat names, member lists used for mentions, read times and reaction ownership |

These preferences and caches are outside the encrypted message files. The original Google OAuth client JSON stays where you put it. Keep it private. Files you download and content you copy to the clipboard are outside Splack’s storage.

Private Slack attachment previews stay in memory. History can contain file names, identifiers and image dimensions. A page fetched speculatively stays in memory until you open that conversation or Splack evicts the page. While Splack is open, anyone using your unlocked Mac may be able to read the chats on screen.

## When a save fails

Splack waits briefly after a change, then saves in a background process. Switching accounts and quitting request an immediate save. A forced quit or a sudden shutdown can lose the most recent edits.

- **Keychain access:** A rebuild can change the app’s signature. Background work pauses if macOS needs permission. Choose **Settings → Accounts → Reconnect → Review Keychain access** and check that you trust the build before approving it.
- **Couldn’t open drafts or saved messages:** Keep the window open, check available disk space and press **⌘R** to retry. Copy important drafts somewhere private before closing. Splack leaves unreadable or newer files alone.
- **Another window changed the same draft:** Splack merges changes to different drafts. If two windows changed the same draft, the conflicting window stops saving. Copy the version you want to keep before closing either window, then reopen one copy of Splack and reconcile the text there.

For provider-specific settings, see [Slack](SLACK.md) and [Google Chat](GOOGLE.md).
