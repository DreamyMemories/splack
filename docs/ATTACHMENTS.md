# Images and files

## Open a picture

Click a picture in a conversation or thread. Splack opens a larger preview with the file’s name in the title bar. Several pictures in one message share a grid. Documents keep their filenames and open the save dialog directly.

At **Fit**, press **←** or **→** to move through the pictures loaded in this conversation or thread. The arrow buttons also work if a preview fails. Choose **Copy image** or press **⌘C** to copy the loaded preview as a PNG. Use **Download** to save the original with its filename, even when Splack can’t display a preview. If you move to another picture while saving, a failed download still names the file you tried to save.

Click the image to zoom in, then drag, scroll or use the arrow keys to move around. Click again to fit it to the window. The zoom buttons and your zoom shortcuts (by default **⌘+**, **⌘−** and **⌘0**) affect only the picture while it’s open. Press **Esc**, click outside the picture or use **×** to return to your draft.

Previews stay in memory. They show the first frame of an image, up to 2,560 pixels on the longest side and 3.24 megapixels overall. Transparent areas appear over gray so that both black and white artwork stay visible. The downloaded original keeps its transparency. If the original exceeds 16 MiB, Splack can still show a smaller copy from Slack when available.

In Google Chat, Splack loads pictures from visible messages. Google gives no dimensions, so each picture fits inside a fixed space and the messages below it stay put. Some large images and less common formats need a click to open. Google Drive files open separately.

In a split, visible panes can load pictures from their own accounts, including after a restart. Splack gives the active account priority, limits memory across the other panes and skips hidden tabs. The first click on an inactive picture selects the pane; click again to open the viewer.

Splack can draw simple, static SVGs uploaded to Chat, including older Illustrator exports that use the standard SVG and XLink namespace aliases. It skips files that need scripts, external resources or unsupported features such as text, filters and masks. Use **Download** for the original.

## Attach a file

Click **+** on the left of the message box or press **⌘U** to choose one or more files. You can also paste a screenshot or a file with **⌘V**, or drag files onto a conversation or thread. The highlighted composer receives the drop, even if the files arrive after you switch conversations. Attachments wait above the draft. **Nothing is uploaded until you send the message.**

- **Check.** Images show a thumbnail and other files show their name and size. Choose **×** to remove one.
- **Edit.** Click a PNG, JPEG or other supported still image to crop it, draw a box, an arrow or a freehand line, or cover part of it in black. **⌘Z** undoes and Escape cancels. **Apply** updates the attachment. You can open it again and change your mind until you send it.
- **Caption.** The draft is the caption. You can leave it empty.

In a Slack thread, check **Also send as direct message** or **Also send to #channel** to share a text reply with the conversation. The box starts unchecked for every reply. Slack replies with attachments stay in the thread.

Covering an area replaces its pixels in the copy that is sent. The original stays on your Mac.

Pasting ordinary text works as before. If the clipboard offers both text and a picture, as spreadsheets do, Splack pastes the text. To change **⌘U**, find **Attach files** in **Settings → Keyboard shortcuts**.

## Limits

- 10 attachments per message, 60 across all drafts, 200 MiB per file and 1 GiB waiting in total. A pasted picture can be up to 64 MiB.
- Attachments follow their own draft, including in two panes showing the same room or thread. They stay there while you switch, but not after you quit or sign out. Text drafts are still saved.
- Folders, apps and empty files are refused. If one file in a selection is refused, none of that selection is attached.
- macOS may ask once for access to Desktop, Documents or Downloads when you attach a file from there.

## If attaching fails

If a file can’t be prepared, or an app never delivers one you dropped, Splack shows a notice above the draft and holds the caption. A late drop also fails if you’ve lost access to the conversation. The notice stays with the original draft when you switch accounts or panes.

To send without the missing file, first dismiss the notice. Click **×** beside it or focus **×** and press **Space**. **Return** leaves the notice in place. Successfully attaching a new file also clears the notice, even if it’s a different file. Check the attachments before you send. Dismissing the notice or attaching a file never sends the message.

Going over the attachment limit when you choose or paste files doesn’t hold the draft. The notice isn’t saved: after you reopen Splack, a restored caption can be sent as usual.

## If sending fails

The draft and its attachments stay in place. If the connection dropped at the wrong moment, the message may already be there: check the conversation, then dismiss the notice before sending again. Until you do, **Return** won’t send that draft, with or without attachments. You can still edit it. Dismissing the notice never sends anything.

Slack shares all files in one message. Google Chat does not document how many files one message can hold. If it accepts the message but reports fewer files than were sent, Splack says so and clears the draft, because sending again would repeat the message.

## How it works

`src/chat/previews.blood` holds inline thumbnails. Gallery thumbnails fit within 360 × 270 pixels. Four can fit in the space of one 720 × 540 preview. The active account keeps at most 24 thumbnails within the pixel budget of ten full-size thumbnails. The other accounts share one additional cache with the same limits. Up to two thumbnail requests run at a time, with at most one for other accounts.

`src/chat/viewer.blood` displays the opened image. Closing it releases its larger texture and cancels any outstanding preview request.

`src/chat/shots.blood` holds the attachments of each draft, `src/chat/shot_editor.blood` the editor and `src/native/drop_mac.m` the view that accepts drags. `src/helpers/Shots.swift` keeps outgoing copies in `splack.shots/` in the user's temporary folder, readable only by that user and named after the running app. They are deleted when removed, sent or on quitting; the next attachment sweeps any left by a crash.

Some apps, such as Photos, prepare files after you drop them. Splack gives them up to ten minutes to write to a private folder under `splack.drops/PID-START/`. After delivery it allows five minutes for the helper to copy the files, then removes the folder. Quitting clears the running app’s folder. The process start time distinguishes successive apps with the same process ID.

```sh
printf '["/path/plan.pdf"]' | ./slack shots add-files
./slack shots add-image < picture.png
printf '{"crop":[0,0,5000,5000],"marks":[]}' | ./slack shots edit ID
./slack shots view ID
./slack shots drop ID,ID
./slack shots clear
printf 'Caption' | ./slack share ROOM [THREAD] --files=ID,ID [--mentions=…]
```

`shots` never uses an account or the network. IDs are valid only for commands started by the same process. Edit points run from 0 to 10,000 across the upright original. `google` takes the same commands.

## Checks

```sh
sh scripts/test-helpers.sh    # storage, edits and both share requests, offline
sh scripts/test-drop.sh       # the drag view, with private pasteboards
blood test                    # paste order, isolation, failures and the editor
Splack.app/Contents/MacOS/Splack --demo --shots --headless-render .build/shots.png --frames 4
```

Add `--thread` for the reply composer, or use `--shot-editor` for the editor. These checks use synthetic data and don’t read the real clipboard or contact Slack or Google. A separate Slack self-DM check verified grouped uploads with a thread caption and byte-for-byte downloads. Google Chat attachment uploads and downloads were tested with offline fixtures.
