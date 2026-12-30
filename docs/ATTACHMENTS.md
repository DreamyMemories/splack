# Images and files

Copy a screenshot or a file, then press **⌘V** in a message or thread reply. You can also drag images and files onto the window; the highlighted composer receives them. Attachments wait above the draft. **Nothing is uploaded until you send the message.**

- **Check.** Images show a thumbnail and other files show their name and size. Choose **×** to remove one.
- **Edit.** Click a PNG, JPEG or other supported still image to crop it, draw a box, an arrow or a freehand line, or cover part of it in black. **⌘Z** undoes and Escape cancels. **Apply** updates the attachment. You can open it again and change your mind until you send it.
- **Caption.** The draft is the caption. You can leave it empty.

Covering an area replaces its pixels in the copy that is sent. The original stays on your Mac.

Pasting ordinary text works as before. If the clipboard offers both text and a picture, as spreadsheets do, Splack pastes the text. The paperclip still opens a file chooser and shares the chosen file straight away.

## Limits

- 10 attachments per message, 60 across all drafts, 200 MB per file and 1 GB waiting in total. A pasted picture can be up to 64 MB.
- Attachments belong to one account, conversation and thread. They stay there while you switch, but not after you quit or sign out. Text drafts are still saved.
- Folders, apps and empty files are refused. If one file in a selection is refused, none of that selection is attached.
- macOS may ask once for access to Desktop, Documents or Downloads when you attach a file from there.

## If sending fails

The draft and its attachments stay in place. If the connection dropped at the wrong moment, the message may already be there: check the conversation, then dismiss the notice before sending again. Splack never retries by itself.

Slack shares all files in one message. Google Chat does not document how many files one message can hold. If it accepts the message but reports fewer files than were sent, Splack says so and clears the draft, because sending again would repeat the message.

## How it works

`src/chat/shots.blood` holds the attachments of each draft, `src/chat/shot_editor.blood` the editor and `src/native/drop_mac.m` the view that accepts drags. `src/helpers/Shots.swift` keeps copies in `splack.shots/` in the user's temporary folder, readable only by that user and named after the running app. They are deleted when removed, sent or on quitting; the next attachment sweeps any left by a crash. Promised files, from Photos for example, pass through `splack.drops-PID/` in the same place for two minutes.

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

Add `--thread` for the reply composer, or use `--shot-editor` for the editor. No check reads the real clipboard or contacts Slack or Google. Live sending has not been tested.
