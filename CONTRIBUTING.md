# Contributing to Splack

1. Create a branch from `dev`, the default branch.
2. Make your change and run `sh build.sh`. It checks, tests and builds the app. See [Build from source](README.md#build-from-source) for setup and [AGENTS.md](AGENTS.md) for the code layout and other tests.
3. Open a pull request against `dev`.

Keep credentials, personal details and screenshots of real conversations out of commits and pull requests.

## Releases

`main` is for releases. Maintainers:

1. Merge `dev` into `main` when it is ready. Keep the shared history; don’t squash or rebase.
2. The merge starts the [macOS workflow](https://github.com/DreamyMemories/splack/actions/workflows/macos.yml). Check that the run built the merge commit and verify both checksums. To rebuild, choose **Run workflow** from `main` or run `gh workflow run macos.yml --ref main`.
3. [Sign and publish the release](docs/UPDATES.md#sign-each-release) separately.
4. Merge any release docs committed only to `main` back into `dev`.

Only pushes to `main` trigger a build. Changes confined to `README.md` and `docs/PARITY.md` are skipped so updating the download links and verification notes won’t build the same app again. The workflow never publishes a release.

### Writing release notes

Start the GitHub release with “Since **vX.Y.Z**” and a few **Highlights**. Give each highlight a short bold title and one sentence about what changed for the person using Splack. Group the remaining bullets by area, such as **Navigation & search**, **Sidebar**, **Google Chat** and **UI & quality**. Split longer sections into **Improvements** and **Bug fixes**.

Use the names people see in the app. Link the relevant pull requests and thank contributors beside their changes. Include **Upgrade notes** near the top when people need to take action. Keep the changelog on the tagged release and link to it from the README.
