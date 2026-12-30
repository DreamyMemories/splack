# Working on Splack

Use an Apple silicon Mac with macOS 15+, Xcode Command Line Tools and [Blood](https://github.com/anomalyco/blood#get-started). `package.blood` pins the compiler. Run these from the repository root:

```sh
sh build.sh                        # check, lint, test, build and sign Splack.app
sh scripts/test-helpers.sh         # offline Slack and Google fixtures
open -n Splack.app --args --demo   # fictional conversations, no sign-in
```

For a quick change, run `blood test`. Run Blood commands one at a time in a checkout. Add `--welcome` to the demo command to check onboarding, or capture a private preview with `Splack.app/Contents/MacOS/Splack --headless-render .build/demo.png --thread --frames 3`.

- Start at `src/main.blood`. Keep the UI in Blood under `src/chat/`, `src/sidebar/` and `src/settings/`. Add regression tests in `tests/`. Regenerate `src/generated/` with the scripts in `scripts/`.
- To add a shortcut people can change, follow the steps at the top of `src/settings/keymap.blood`. Bind and label it from there; never write its keys as a literal.
- `src/providers.blood` builds requests and `src/runtime.blood` manages background work. Keep each request tied to its original account, room and thread. Bound caches and keep network calls off the UI thread.
- The Swift helpers in `src/helpers/` own OAuth, Keychain and the official APIs. Keep credentials, personal identifiers, logs and live screenshots out of Git. Use fixtures for tests. Get explicit permission before a real send, edit, reaction, upload or deletion.
- `src/helpers/updater/` checks, downloads and installs signed releases. Read [docs/UPDATES.md](docs/UPDATES.md) before changing it. Never add a way to override the pinned key, skip a check or remove quarantine. `scripts/sign-release.sh` uses the maintainer’s Keychain, so never run its `create-key`, `public-key` or `sign` commands yourself. Test with `sh scripts/test-updater.sh`.
- [Optional MCP tools](src/agent/AGENT.md) live in a separate package under `src/agent/`. Keep them out of the app build and never register them automatically.

## Branches and releases

`dev` is the default branch. Start everyday work from `dev` and open pull requests against it. `main` is for releases. When `dev` is ready, promote it to `main` with a merge that keeps the shared history; never squash or rebase that promotion. Merge any release docs committed only to `main` back into `dev`.

Run tests locally during development. `sh scripts/package-macos.sh` builds and verifies a ZIP, a disk image and both SHA-256 checksums in `dist/`. Only when preparing a release, run `gh workflow run macos.yml --ref main` or choose **Run workflow** in [GitHub Actions](https://github.com/DreamyMemories/splack/actions/workflows/macos.yml) and set **Use workflow from** to `main`. The workflow is manual and stops on any other ref; pushing commits or tags never triggers a build or publishes a release. Check the run’s commit and both checksums. The maintainer then [signs and publishes the release](docs/UPDATES.md#sign-each-release) separately.
