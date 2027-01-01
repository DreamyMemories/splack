# Updates

Splack updates itself from [GitHub Releases](https://github.com/DreamyMemories/splack/releases). Each update has a small file, `splack-update.json`, signed with a key that only the maintainer has. The public half of that key is compiled into Splack.

**Coming from 0.1.0 or earlier?** Install the [latest release](https://github.com/DreamyMemories/splack/releases/latest) by hand. Splack 0.2.0 was the first version with the public key needed to verify updates. You don’t need a signing key or a GitHub account.

If the latest GitHub release has no `splack-update.json`, **Settings → Version** will say “The latest release doesn’t include a signed update.” A build without a public key skips update checks entirely.

## Using it

- **Settings → Version** shows your installed version and build on the left. Choose **Check for updates** on the right. Splack says **Up to date** after it verifies that you have the latest signed release. If a check fails, choose **Retry**.
- Since 0.2.3, **Update ready** in the sidebar is the only update indicator. In 0.2.2 and earlier, a red dot on Settings or the account menu also signals an available release.
- Under **What’s new**, click a version to expand or collapse its list of changes. The newest highlights open first. You can read a signed update’s highlights before downloading and browse earlier releases offline. If the update has no highlights, the list starts with your installed version.
- Use **↑** and **↓** to move between versions, **→** to expand and **←** to collapse. Use **Page Up** and **Page Down** to read a long list.
- Splack checks once a day and downloads updates automatically by default. If you turn this off, use **Check for updates** and then **Download**.
- Once the download is verified, **Update ready** appears under your conversations. Choose **Update now** to install and restart (**Install & Restart** in 0.2.0 and 0.2.1).
- Splack first saves your drafts and confirms that they are on disk. It waits for pending work and refuses to restart if a draft can’t be saved. Send or remove any attachments, save or [discard unsaved message edits](#unsaved-message-edits) and resolve unconfirmed notification replies before restarting.
- If Splack can’t replace itself, **Show in Finder** reveals the checked ZIP. Quit Splack, unzip the file and drag the new version to Applications.

Splack can’t replace itself when it runs from the disk image, a temporary copy made by macOS or another disk, or when your account can’t change its folder. It never asks for an administrator password. If another copy of Splack is open, quit it first.

After an update, macOS may ask about Keychain access again because the app’s ad-hoc signature changed. See [when a save fails](STORAGE.md#when-a-save-fails).

### Unsaved message edits

**Settings → Version** lists unsaved edits for each account, even if the original message was deleted or isn’t loaded. Use **↑** and **↓** to move between them.

- **Copy text** copies the full text and keeps the edit. Splack still waits for you to save or discard it before restarting.
- **Discard…**, then **Discard**, removes that edit from Splack. The message you sent doesn’t change.

If you can no longer open a conversation, its name and the edit’s text stay hidden, but **Copy text** still works. If an account’s session has expired or its Keychain access needs approval, you see only a count until you **Reconnect**.

## What is checked

The updater is a separate helper with no access to accounts, messages or the Keychain. It sends no identifier beyond an ordinary web request to GitHub. It verifies cached release details again before showing them. Those details alone can’t start an installation.

1. **Address.** HTTPS only, limited to this repository’s releases on `github.com` and GitHub’s two release file hosts. Every redirect is checked.
2. **Signature.** Ed25519, checked with Apple CryptoKit against the pinned key. This happens before anything in the file is used.
3. **Details.** The bundle identifier, Apple silicon, minimum macOS, and a version and build newer than the one installed. The download address comes from the version. The file can’t choose one.
4. **Archive.** The exact size and SHA-256 from the signed file, **before unpacking**. Then every entry has to be a plain file or folder inside `Splack.app`, with limits on number and size.
5. **App.** The property list has to match the signed file. The code signature has to be intact, with the expected identifiers and the hardened runtime.

Steps 2 to 5 run again at installation, on a fresh copy in a private folder. A check can’t replace a verified download with an older version or build. If the download changes after you choose **Update now**, Splack asks you to review it again.

After unpacking, the installer needs one final confirmation from the running app. Splack checks for unsaved work again, including any late notification replies. Only then does it write a one-time confirmation and quit. The new app replaces the old one in a single step, so there is always a complete app in place. If the new version exits before it reports that it started, the previous one is put back and opened.

Splack does not remove quarantine, change Gatekeeper settings or ask for more permissions. The updater’s downloads do not normally get a quarantine attribute, because macOS adds one only for apps that request it. If one is present, it stays.

## Set up signing once

Splack already has a public key pinned. Maintainers only need these steps for the initial setup. For a regular release, go to [Sign each release](#sign-each-release). To replace the key, see [Changing the key](#changing-the-key).

Use a Mac you trust. The private key is stored in that Mac’s login Keychain. It never goes into the repository, CI or a log.

1. Create the key:

   ```sh
   sh scripts/sign-release.sh create-key
   ```

   This prints the **public** key. It refuses to replace an existing key. macOS asks before each use of the private key. Choose **Allow**, not **Always Allow**.

2. Back up the private key. In Keychain Access, find **Splack release signing key**, show its password and keep it offline or in a password manager. **If you lose it, nobody can update automatically again.** They would have to install a build with a new key by hand.

3. Pin the public key in `src/helpers/updater/ReleaseKey.swift` and commit that change:

   ```swift
   static let pinned: [String] = ["the public key from step 1"]
   ```

4. Release a build with that key. People have to install this first one by hand, including everyone on 0.1.0. Later versions can update from it.

## Sign each release

1. Prepare the release notes and version numbers:
   - Before changing versions, copy the outgoing `resources/WhatsNew.json` entry to the front of `resources/ReleaseHistory.json` and add its numeric `build` from `CFBundleVersion`. Keep one entry per previous version, newest first (up to 64 entries and 128 KiB). For a new build of the same version, leave the history alone.
   - Raise `CFBundleShortVersionString` and `CFBundleVersion` in `resources/Info.plist`. Set `version` in `resources/WhatsNew.json` to the same three-part version, such as `0.3.0`, and replace the highlights. Use 1–12 plain-text entries, each with a title of up to 60 UTF-8 bytes and a detail of up to 240 bytes. The build adds the build number. The signer takes only the current highlights from the packaged app.
2. Merge `dev` into `main` to start the [release build](https://github.com/DreamyMemories/splack/actions/workflows/macos.yml). Check the run’s commit, then download its ZIP, disk image and checksums. Verify both archives. To build locally instead, run `sh scripts/package-macos.sh`.
3. Sign the final ZIP. Don’t rebuild or rename it afterwards:

   ```sh
   sh scripts/sign-release.sh sign dist/Splack-0.3.0-macos-arm64.zip
   ```

   This works offline. It runs the same checks as Splack, confirms that the build pins your key and writes `dist/splack-update.json`.

4. Check the pair. This needs no private key:

   ```sh
   sh scripts/sign-release.sh verify dist/splack-update.json dist/Splack-0.3.0-macos-arm64.zip
   ```

5. Create a **draft** release tagged `v0.3.0`. Put the changelog and any upgrade instructions in the release notes. Upload the ZIP, disk image, checksums and `splack-update.json`, then publish it as the latest release. A draft keeps Splack from finding the release before every file is there.
6. Update the README’s download, checksum and release notes links to point to the published tag.

Splack reads only the release GitHub marks as **latest**. If that release has no `splack-update.json`, a check says so and nothing changes. To stop offering a bad release, mark an earlier one as latest. That does not remove copies people already downloaded, so publish a fixed version with a higher number.

### Changing the key

`pinned` accepts several keys, and any of them can sign. To rotate, release a version signed with the old key that pins both keys. Once people have it, sign with the new key. A version that skipped the transition can’t verify the new key and has to be replaced by hand. If the old key was exposed, remove it from the next build at once and tell people to install that build by hand.

### Moving to Developer ID

Sign the app with `SPLACK_SIGN_IDENTITY`, then pass the team identifier: `sh scripts/sign-release.sh sign ZIP TEAMID`. Splack then requires that team’s Apple signature as well.

## Limits

- Someone who controls the GitHub account can withhold an update or keep offering an older one that is still newer than yours. They can’t make Splack accept an unsigned release or go back a version.
- Rolling back restores the app. It doesn’t undo changes that the new version made to saved data before it exited.
- macOS can refuse to let an ad-hoc signed app replace itself in Applications. Splack then opens the previous version again and offers the ZIP.
- Delta updates, release channels and staged rollouts are not supported.

## Tests

`sh scripts/test-updater.sh` runs offline with temporary keys, stubbed downloads and small stand-in apps. It covers refusals, signed release notes, installation and rollback. `blood test` covers the Version page and the rules for drafts and pending work. Neither uses the Keychain, `/Applications` or a real release.

To see the page without installing anything, run `open -n Splack.app --args --demo --updates --update-ready`.
