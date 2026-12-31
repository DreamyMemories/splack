# GitHub and Linear link previews

Splack can show a small card under links to GitHub pull requests and issues, and Linear issues. Cards appear in messages and thread replies. **Nothing is looked up until you choose Load preview**, unless you turn on automatic lookups.

| Link | Card |
| --- | --- |
| GitHub pull request | Title, repository, number, author, status, branches and checks when Splack can read them |
| GitHub issue | Title, repository, number, author and status |
| Linear issue | Title, identifier, status, priority and assignee |

Cards appear in the active pane. Before loading, a card takes one line. A loaded card shows its title and one line of details. Narrow panes shorten or leave out the last details. Click a card to open the link. Hover over a loaded card or Tab to its refresh button to check it again. A failed refresh keeps the last preview and offers a retry.

## Settings

Open **Settings → Link previews**, or press **⌘K** and type `link previews`.

- **Off** leaves links as plain text links.
- **On click** is the default. Each card has a **Load preview** button.
- **Automatic** looks up links while they are on screen and Splack is in front. GitHub or Linear can then see which links you scroll past.

## Connect a key

Public GitHub links work without a key, up to GitHub’s limit of 60 requests an hour. Private repositories and Linear need your own key. Choose **Create a key** to open the right page, then **Connect** and paste the key into the window that opens.

- **GitHub:** a fine-grained token limited to the repositories you want, with read access to **Pull requests**, **Issues** and **Commit statuses**. GitHub doesn’t document fine-grained access to check runs, so checks on private repositories can be missing. A classic token with the `repo` scope can read them, but it also grants write access.
- **Linear:** a personal API key with read access. A key covers one workspace. Splack compares the workspace in the link and shows nothing from a different one.

Splack checks the key with the service before saving it. **Disconnect** removes it from this Mac; revoke it on GitHub or Linear as well if you no longer need it.

## Privacy

- Keys are stored in your login Keychain under `splack.links-cli`. Splack does not read the GitHub CLI, Git credentials, environment variables or browser sign-ins.
- Requests go only to `api.github.com` and `api.linear.app`, and redirects are refused. They contain the repository and number, or the Linear identifier. The message, the conversation and the rest of the address are not sent.
- Up to 64 cards stay in memory. They belong to one account and conversation, and are cleared when you switch accounts, turn previews off or quit. They are never added to a message, a draft, saved history or copied text.
- The preview mode and whether each service is connected are saved in `~/Library/Preferences/local.splack.theme.links`.

## Limits

- A message shows up to three cards. Links in code, other GitHub or Linear pages, GitHub Enterprise and shortened links have no card.
- A renamed or transferred repository shows that it moved. Open the link to follow it.
- Checks appear only for open pull requests. If Splack can’t read every result, it leaves out the pass mark.
- Automatic mode refreshes a card after ten minutes and waits longer after each failure. If a service reports a rate limit, Splack stops asking it until the limit ends.
- After installing a different build, macOS may ask about the saved key. Choose **Allow Keychain access** in Settings when it appears.

Live checks covered public GitHub issues and pull requests. Private GitHub and Linear previews have offline coverage only.

To see the cards with fictional data, run `open -n Splack.app --args --demo --cards`.
