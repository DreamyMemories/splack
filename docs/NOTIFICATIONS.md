# Notifications

Notifications are off until you turn them on in **Settings → Notifications**. That switch is the only thing that makes macOS ask for permission. Focus and Do Not Disturb apply as they do for any other app.

- **What you hear about:** direct and group messages, mentions, and replies in threads you follow or took part in. Turn each one on or off and give it its own sound.
- **Mute:** right-click a conversation and choose **Mute notifications**. A muted conversation stays quiet even when someone mentions you.
- **Reply:** choose **Reply** on the notification, type and press **Send**. macOS asks you to unlock the Mac first. If the account or conversation is gone, Splack sends nothing and tells you.
- **Click:** opens the message. Splack takes a notification back once you have opened its conversation or thread.

## Sounds

Choose Blood Drop, one of the Mac’s own sounds, None or an audio file of your own. Splack plays a sound in Settings only when you press its speaker button.

A file must be mono or stereo and shorter than 30 seconds. Splack makes an uncompressed copy in `~/Library/Sounds`, where macOS looks for notification sounds, and leaves the original alone. A Mac sound is copied there the first time a notification uses it. These copies also appear in **System Settings → Sound**. Removing an imported sound in Splack deletes its copy.

## Privacy

macOS keeps the contents of a notification on disk until you clear it. **Message text** is therefore off at first. **Names** controls the sender and the conversation. Splack gives macOS no account, conversation or message IDs, and does not log what a notification says or what you reply.

The link between a notification and its conversation is held in memory. Quitting Splack takes its notifications back. After a crash, an old notification opens Splack without going to the message, and a reply to it is not sent.

## If nothing appears

Open **System Settings → Notifications → Splack** from the button on the settings page. macOS can refuse permission for an ad-hoc signed build, and an update can make it ask again. Splack has to be running: it has no background service or push connection.
