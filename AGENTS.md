# Working on Splack

Use an Apple silicon Mac with macOS 15+, Xcode Command Line Tools and [Blood](https://github.com/anomalyco/blood#get-started). `package.blood` pins the compiler. Run these from the repository root:

```sh
sh build.sh                        # check, lint, test, build and sign Splack.app
sh test-helpers.sh                 # offline Slack and Google fixtures
open -n Splack.app --args --demo   # fictional conversations, no sign-in
```

For a quick change, run `blood test`. Run Blood commands one at a time in a checkout. Add `--welcome` to the demo command to check onboarding, or capture a private preview with `Splack.app/Contents/MacOS/Splack --headless-render .build/demo.png --thread`.

- Keep UI and interaction state in Blood. Start at `main.blood`; `rooms.blood`, `timeline.blood` and `threads.blood` draw the main panes. Add regression tests beside the feature in `*_tests.blood`.
- `providers.blood` builds requests and `runtime.blood` manages background work. Keep each request tied to its original account, room and thread. Bound caches and keep network calls off the UI thread.
- The Swift helpers own OAuth, Keychain and the official APIs. Keep credentials, personal identifiers, logs and live screenshots out of Git. Use fixtures for tests. Get explicit permission before a real send, edit, reaction, upload or deletion.
- Keep optional MCP tools separate from the app build and never register them automatically.

`sh package-macos.sh` builds and checks a ZIP in `dist/`. Pushes to `main` run the same checks in [GitHub Actions](https://github.com/DreamyMemories/splack/actions/workflows/macos.yml). Publish a release separately.
