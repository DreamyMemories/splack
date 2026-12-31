# Notifications

Notifications are off by default. Turning them on during setup or enabling **Allow notifications** in **Settings → Notifications** can make macOS ask for permission. If macOS blocks notifications, banners or sounds, Splack explains what’s off and offers **Open System Settings**. Focus and Do Not Disturb apply as they do for any other app.

Once macOS allows notifications, click **Test notification**. It uses your direct message sound. Try **Reply** on that banner to check the entire interaction locally. Splack discards the text and shows the result in Settings. No one receives a message.

- **What you hear about:** direct and group messages, mentions, and replies in threads you follow or took part in. Turn each one on or off and give it its own sound.
- **Mute:** right-click a conversation and choose **Mute notifications**. A muted conversation stays quiet even when someone mentions you.
- **Reply:** choose **Reply** on the notification, type and press **Send**. macOS asks you to unlock the Mac first. If the account or conversation is gone, Splack sends nothing and tells you.
- **Click:** opens the conversation or thread for that message. Splack takes the notification back once you can see the message in the active window or the provider can no longer show it. A failed load leaves the notification in place. If a thread fills the pane, messages in the conversation behind it keep their notifications until you show the conversation.

An inline reply leaves your composer draft alone. Replying to a thread notification keeps the reply in that thread, including in a DM. A reply to a top-level DM or group message goes to the conversation. A reply to a channel mention starts or continues the thread under that message. A name you type in a banner doesn’t select anyone to mention.

If delivery is unconfirmed, check the conversation before trying again. Splack won’t send the reply again after reporting a failure. If Google sends a reply outside its thread, Splack tells you where it went. Don’t send it again.

**Copy reply** recovers unsent or unconfirmed text in the original account. Splack keeps up to eight failed or refused replies in memory, up to 256 KiB each. Signing out or quitting clears them. An old notification from a previous run can’t be matched to its account.

## Dock badge

The Splack icon in the Dock and the Mac app switcher reflects unread Inbox items across connected accounts, including muted conversations. You can turn **Dock badge** off independently of alerts.

- **Number:** how many unread messages @mention you personally, up to `99+`. With 22 unread messages and two personal mentions, the badge shows `2`.
- **White dot:** other Inbox items are unread, with no personal mentions left. These can include DMs, thread replies and group mentions like `@here`, `@channel` or `@all`.
- **No badge:** the Inbox is clear.

Older versions saved personal and group mentions together. Those messages contribute to the dot until Slack or Google confirms who was mentioned. Google can also report older unread messages during sync without triggering a new alert.

## Sounds

Choose Blood Drop, one of the Mac’s own sounds, None or an audio file of your own. Splack plays a sound in Settings only when you press its speaker button.

A file must be mono or stereo and shorter than 30 seconds. Splack makes an uncompressed copy in `~/Library/Sounds`, where macOS looks for notification sounds, and leaves the original alone. A Mac sound is copied there the first time a notification uses it. These copies also appear in **System Settings → Sound**. Removing an imported sound in Splack deletes its copy.

## Privacy

macOS keeps the contents of a notification on disk until you clear it. **Message text** is therefore off at first. **Names** controls the sender and the conversation. Splack gives macOS no account, conversation or message IDs, and does not log what a notification says or what you reply.

The link between a notification and its conversation is held in memory. Quitting Splack takes its notifications back. After a crash, an old notification opens Splack without going to the message, and a reply to it is not sent.

## If nothing appears

Splack skips your own messages, the initial history load and messages in the conversation you’re actively reading. It has to be running: it has no background service or push connection.

If a test reaches Notification Center but you see no banner or hear no sound, check Focus and **System Settings → Notifications → Splack**. macOS can refuse permission for an ad-hoc signed build, and an update can make it ask again.
