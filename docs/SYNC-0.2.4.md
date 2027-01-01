# Splack 0.2.4: faster conversations and recovery

Splack checks an active exchange more often and catches up when the Mac reconnects. Other accounts continue to receive messages. Splack uses the existing permissions and short-lived helpers. It requires no new server, sign-in step or background service.

## Offline comparison

We compared 0.2.3 and 0.2.4 on the same Mac, one run at a time, with identical fictional messages. The native app used simulated window focus and local substitutes for the Slack and Google Chat helpers. We timed each message from its scheduled arrival until the helper returned it. This excludes network delay, merging and drawing. The first message after a pause took about as long in both versions.

| During an active exchange | 0.2.3 | 0.2.4 |
| --- | ---: | ---: |
| Slack median | 9.69 s | 1.57 s |
| Slack p95 | 18.69 s | 6.56 s |
| Google Chat median | 5.68 s | 1.08 s |
| Google Chat p95 | 11.25 s | 6.08 s |

Each column covers 11 arrivals per service after the first 20 seconds. With that sample size, p95 is the slowest observation. Active checks used more CPU. Startup and offscreen rendering were slower at p95. We didn’t measure combined memory with live helpers.

Separately, we simulated the scheduler in 14 scenarios with six different starting times each. In 0.2.4, all 3,612 messages and 972 eligible alerts arrived once in the right account. In 0.2.3, 24 messages missed the test window under heavy rate limits.

| Simulated message sync requests per minute | 0.2.3 | 0.2.4 |
| --- | ---: | ---: |
| Slack, active exchange | 32.87 | 39.13 |
| Google Chat, active exchange | 9.87 | 16.83 |
| Slack, inactive window | 18.99 | 17.46 |
| Google Chat, inactive window | 5.61 | 4.04 |
| Four accounts | 63.22 | 62.05 |

Across this mix of workloads, requests fell from 63,850 to 61,532 and helper launches rose from 17,476 to 18,456. Other Slack rooms took longer in the four-account simulation: p95 rose from 83.92 to 96.11 seconds. Under heavy rate limits, background messages could still take several minutes.

## Sync behavior

If Splack starts offline, choose **Try again** when the connection returns. Splack verifies the saved account before showing saved text and returns directly to the conversation. A repeated Return key event or a key used to confirm input-method composition cannot send the restored draft.

### One fast read at a time

- Start only after a confirmed send or fresh incoming message **in the focused target**. Check in **3 seconds**, then every **5 seconds** while active. New activity extends the exchange without restarting the 3-second step or postponing a pending check. With no further activity, the intervals are **3 → 5 → 8 → 12 seconds**, then ordinary polling. Sample **±15% jitter** once per fast interval. Ignore cached messages, replays and echoes of your own sends.
- Give the entire app one fast target: the focused pane's conversation **or** its focused thread. Bind it to the account, room and thread IDs. Cancel queued fast reads on focus loss, navigation, account changes, sleep or disconnection. A late result can only update its original destination. Never accelerate every pane or run a second equivalent read while one is in flight.
- Use a separate deadline in [the window loop](../src/runtime.blood). Keep the 20-second tick for retries, thread checks and roster work. A successful fast read cannot postpone ordinary sync, change its quiet count or shorten penalty recovery. Keep unfocused and background passes at 40–60 seconds, stretching to 120 seconds when quiet. Preserve turns for DMs, mentions, followed threads, visible panes and quieter rooms across accounts.

### Slack: share the budget

[Slack limits each method per app and workspace](https://docs.slack.dev/apis/web-api/rate-limits/). `conversations.history` and `conversations.replies` have separate buckets. Teammates share each bucket. One continuous 3-second stream costs about 20 reads/minute before ordinary sync. Splack cannot see usage on other Macs.

- Give the helper a single-read mode: **one incremental request** using `oldest` from a confirmed cursor, with `ts` for a thread. Use cached identity and names. No paging, parent-room refresh, discovery, search or extra lookups. Without a safe cursor or cached identity, use ordinary sync. Preserve gaps and continuation state on partial pages; let [normal catch-up](../src/sync.blood) fill them. Keep periodic full reads for edits and deletions.
- **Any active rate-limit penalty or cooldown for that app/workspace stops the burst immediately.** Recheck before dispatch. Share each method's `Retry-After` across matching sign-ins for ordinary reads too. A limit on names still leaves ordinary message reads available. Require both an expired hold and a cleared penalty before fresh activity can start a new burst. Never replay writes.

#### Remember eligibility across launches

Enable fast reads only after a single successful ordinary [history](https://docs.slack.dev/reference/methods/conversations.history/#non-marketplace-rate-limits) or [replies](https://docs.slack.dev/reference/methods/conversations.replies/#non-marketplace-rate-limits) response contains **more than 15 messages**, above the [restricted limit](SLACK.md#limits). Check the raw page before merging. Never combine pages or send a probe.

Persist only the eligibility flag in a bounded local cache keyed by `(client_id, workspace_id)`. After restart or token refresh, reuse it once the [signed-in helper](../src/helpers/slack/main.swift) confirms the same pair. Ignore missing or invalid entries. A cached flag never overrides a provider hold.

Switching panes or accounts preserves the flag. Signing out locally, forgetting a sign-in or replacing either ID clears the old pair's entry. Reject late responses from the old session so they cannot restore it.

#### Reserve calls before dispatch

Pool local usage across sign-ins by verified app, workspace and method. Share only quota information. Reserve each method's maximum calls, then reconcile actual attempts, including failed requests, pagination, user reads and prefetch. These are the message and search reservations for an ordinary [Slack background pass](../src/helpers/slack/sync.swift) with a cursor:

| Method | Reservation |
| --- | --- |
| `conversations.history` | Reserve the positive `historyReads` cap, normally **8**, even if `take` is smaller. New DMs and room hints can take four of those eight places. `historyReads: 0` means uncapped; never use it to request zero reads. |
| `conversations.replies` | Reserve `takeThreads` plus **4** when hints are enabled, even if `takeThreads` is zero. A full pass can need **3 + 4 = 7**. `skipThreads: true` suppresses both sources. |
| `search.messages` | Reserve **2** calls on a hint pass, one for mentions and one for DMs. Only hints that add a read count toward the four shared by rooms and threads. |

Count discovery (`users.conversations`, up to five pages), identity checks and name lookups under their own methods. A skipped thread still leaves both searches available for room hints.

The [local limits](../src/quota.blood) allow **12 extra reads per rolling minute** across both conversation methods per app/workspace, with separate targets of 40 history and 40 reply reads/minute. Three full passes use at most **24 history reads**, including room hints. Three single-page room checks and 12 fast history checks bring that example to 39. Skip fast reads first when other work needs the budget. If the remaining budget cannot cover a planned pass, reduce its scope before dispatch.

### One recovery after wake or reconnect

Route `NSWorkspace.didWakeNotification`, `NWPathMonitor` transitions and existing sleep detection through one scheduler. Wait **2 seconds after the last distinct signal**. Repeated identical path reports must not reset the timer. Treat the initial path as a baseline. If offline, wait for a usable path. Merge focus return and overlapping scheduled reads into the same recovery.

Queue one catch-up per eligible account, focused destination first, using the existing worker limits. Reuse equivalent work in flight. For each read, use the later of the debounce deadline and any applicable provider deadline. Clear only local connectivity backoff. A usable path does not establish provider availability or authorize automatic sign-in. Keep the existing clock fallback and reconnect indicator until the provider responds.

### Google Chat: read changed spaces and threads

For a fast read, issue one [`messages.list`](https://developers.google.com/workspace/chat/api/reference/rest/v1/spaces.messages/list) using a confirmed `createTime` boundary. In [`conversationPage`](../src/helpers/google/main.swift), join the date and thread conditions with `AND` when both are present. Google documents this combination and ascending creation order. Example decoded query parameters:

```text
filter=createTime > "2026-01-02T09:05:00.25Z" AND thread.name = spaces/A/threads/T
orderBy=createTime ASC
```

Keep date-only reads ascending and ordinary thread-only and unfiltered history reads descending. A thread read never advances the room cursor. If Google rejects the combined filter, leave both cursors intact and return to ordinary sync without retrying a broader query in the burst. Skip space lists, reaction lookups, member requests and unread searches during fast reads. A provider hold or penalty cancels the burst.

[History](../src/helpers/google/main.swift) can omit replies to older parents. [Background sync](../src/helpers/google/sync.swift) advances the room cursor across both messages and replies. Reuse a result only when it covers the same account, room, range and required replies. Otherwise retain both reads. Merge overlapping results once, including reply counts, unread state and notifications.

Use `fanOut` for independent changed spaces. Start with two spaces at a time and at most eight `messages.list` calls per ordinary pass, including retries and extra pages. Keep each space's pages sequential. Reserve enough calls to finish a timestamp tie or defer that range without advancing its cursor. Merge completed results in plan order. Mark an unavailable space `gone` individually; on quota or network failure, stop starting new work.

## Experiments deferred

We kept `messages.list` and short-lived helpers. The offline comparison didn’t establish enough redundant Google reads or helper startup overhead to justify either experiment. These were the criteria for trying them.

| Experiment | Time limit | Keep only if |
| --- | ---: | --- |
| Google [`spaceEvents.list`](https://developers.google.com/workspace/chat/api/reference/rest/v1/spaces.spaceEvents/list) | 30 min | Only investigate if redundant requests remain after deduplication. Require at least 20% fewer Google requests during the same catch-up, with equivalent messages, edits, deletions, reactions and thread state, no slower p95 and no extra permissions. |
| Reuse a Swift helper across requests | 60 min | Only investigate if startup or connection setup contributes materially to slow delivery. Require at least 100 ms **and** 20% lower p95 end-to-end latency, no measurable idle CPU or memory increase after teardown, and safe cancellation, crash recovery, sign-out and isolation between accounts. |

## Acceptance and review

- **Google query:** use [offline HTTP fixtures](../tests/helpers/google_tests.swift) to check the decoded `filter` and `orderBy` for all four parameter combinations. Assert one request for a fast thread read, exact fractional seconds and rejection of replies from another thread. Test cursor preservation on `INVALID_ARGUMENT` in [the app](../tests/sync_tests.blood).
- **Eligibility:** reject 15 messages and two pages of eight. Accept one page of 16, restart with the same verified pair and confirm no probe. Change each ID independently, sign out and deliver a stale response. Verify no flag leaks or reappears.
- **Hint budget:** compare reservations with [recorded helper calls](../tests/helpers/slack_tests.swift) for a full pass, partially filled rooms, mixed room/thread hints, zero planned threads and `skipThreads`. Test eight history and seven reply calls together, plus two searches. With eight planned rooms and four new room hints, expect eight history calls with `historyReads: 8` and twelve in the uncapped helper fixture. Return unused reservations after completion.
- **Quota:** with a test clock, seeded jitter, six panes and two sign-ins sharing a Slack app/workspace, assert a single target, one request per fast tick, the rolling cap and no early reads. Inject a 429 between scheduling and dispatch. Verify the second sign-in honors the wait, an unrelated workspace continues and partial pages eventually converge.
- **Recovery:** simulate wake at 0 s, offline at 0.4 s, Wi-Fi at 1.3 s and a usable path at 2.6 s. Expect one recovery at 4.6 s at the earliest. With a 90-second provider hold, expect no affected read before 90 s. Repeat with focus changes, an in-flight read, offline startup and an expired account.
- **Delivery:** test older Google threads, equal timestamps, out-of-order responses, interrupted pages and a busy Slack channel alongside a quiet DM. Check both Google concurrency and total request counts. Require zero missed or duplicate fixture messages and eligible alerts after catch-up, and no cross-account delivery.

## Implementation notes

- [Focused checks](../src/fast.blood) use the regular `sync` command with one target. The worker rechecks the destination, cursor and provider limits just before launch. A recent full room read can cover the room check. For an older Google thread, only that thread’s own read or a complete room delta covers the check.
- [Slack accounting](../src/quota.blood) reserves calls as a worker starts. A helper that disappears without reporting attempts keeps its reservation charged for a minute. An unavailable fast read that never contacted Slack costs zero. Two sign-ins sharing a pair split their background allowance: the open account can plan five room calls per pass and the parked one eight. User actions can exceed the local target but still honor provider waits.
- [Recovery](../src/recovery.blood) waits for a usable network path and a quiet two seconds. It reuses queued reads, lets a previously running request finish and repeats it once if the connection failed. A sign-in that has not been verified at startup still needs **Try again**. No write is scheduled by recovery.
- [Slack room order](../src/sync.blood) changes within the existing pass budget. For the first minute after recovery, prefer rooms that have yet to get a turn over repeat checks of recently active rooms, keeping visible panes ahead. A full plan with separate open-room coverage can give a quiet room a turn after a minute. Under quota pressure, once the provider hold ends, a pass can cover the open room while its own refresh is backing off. With only two places this can delay a background DM.
- [Google refresh](../src/helpers/google/sync.swift) defers incomplete timestamp ties, including ties larger than the five-page safety limit. A malformed space can stay behind while other spaces advance. A provider or connection failure stops new reads.
- Count launches separately from provider calls: a helper can serve many calls, or none. [The memory sampler](../bench/measure.py) can miss short-lived helpers. See [performance measurements](PERFORMANCE.md) for the sampling method.
