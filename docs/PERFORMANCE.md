# Measuring Splack on macOS

The 0.2.0 measurements below came from one Apple M4 Mac with 16 GB of memory running macOS 26.6.2 on 30 December 2026. Window size, cached images, workspace activity and network conditions all affect the numbers.

## Memory and disk

### Splack 0.2.0, build 4

Each run used one unfocused 1100 × 760 window with a single conversation open. Memory is the main process’s physical footprint, sampled once a second. CPU is a percentage of one core over the full interval. These measurements exclude short-lived helper processes.

| Conversation | Samples | Minimum | Median | 95th percentile | Maximum | CPU | Duration |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Local demo | 61 | 43.2 MiB | 43.2 MiB | 43.3 MiB | 43.3 MiB | 0.02% | 60.57 s |
| Slack connected | 66 | 73.3 MiB | 73.3 MiB | 78.1 MiB | 128.4 MiB | 0.09% | 65.57 s |
| Same Slack window, later | 126 | 73.4 MiB | 73.4 MiB | 77.5 MiB | 127.9 MiB | 0.08% | 125.58 s |

The connected runs used the normal Slack session with background sync enabled. The main process used 0.06 and 0.10 seconds of CPU respectively. Its median and 95th percentile stayed below 100 MiB, though brief peaks exceeded it. At the end of the second sample, `vmmap` reported a peak of 133.0 MiB since launch, including startup.

Splack can skip a redraw when a background check returns unchanged messages or presence, or an empty sync page. It still processes the provider’s timestamps and rate limits. Before this change, seven of 66 samples exceeded 100 MiB. In the later 125-second run, only one of 126 did. In both traces, each peak above 100 MiB coincided with an extra 48 MiB of unmapped graphics memory. Workspace activity and macOS graphics allocations vary between runs.

The app extracted from the local ZIP occupied **11,064 KiB (10.8 MiB)** on disk, excluding caches and user data.

### Earlier comparisons with Slack

![Idle memory and disk use with a Slack workspace connected](media/macos.svg)

The chart and [video](media/splack.mp4) use the **0.0.2 locked-screen** sample. In both comparisons below the two apps were connected to the same Slack workspace. Splack had a direct message to self open and used isolated, read-only helpers. The video’s conversations are fictional.

| Sample | Splack (one process) | Slack 4.53.304 (seven processes) | Splack main process CPU |
| --- | ---: | ---: | ---: |
| 0.0.2 development build, screen locked | 84,558,736 bytes (80.6 MiB) | 650,667,488 bytes (620.5 MiB) | 0.06 s over 60.08 s (0.10% of one core) |
| 0.1.0 development build, Splack hidden | 68,322,192 bytes (65.2 MiB) | 652,060,152 bytes (621.9 MiB) | 0.09 s over 60.09 s (0.15% of one core) |

The two runs had different window conditions. You can’t infer a memory improvement between versions from these figures. Each minute included three history refreshes and three presence batches. The CPU samples cover processes present at both ends and exclude short-lived helpers. Memory is the physical footprint between requests. Peak usage can be higher, especially when loading images.

The installed bundles occupied **8,108 KiB** (Splack 0.0.2), **8,436 KiB** (Splack 0.1.0 development build) and **279,540 KiB** (Slack). These figures exclude caches and user data. The chart rounds memory to whole MiB and disk space to one decimal place below 10 MiB. One MiB is 1,048,576 bytes.

Earlier results: [0.1.0](https://github.com/DreamyMemories/splack/blob/v0.1.0/docs/PERFORMANCE.md) · [0.0.1](https://github.com/DreamyMemories/splack/blob/v0.0.1/docs/PERFORMANCE.md).

### Repeat the measurements

Open one copy of each app, connect the same workspace and let both sit idle with a conversation open. From the project root run:

```sh
python3 bench/measure.py --splack ./Splack.app --slack /Applications/Slack.app --seconds 60 --renders 10
```

[The script](../bench/measure.py) groups processes by executable path, reads the physical footprint from `footprint -f bytes --noCategories`, measures allocated disk space with `du -sk` and samples cumulative CPU time with `ps`. It prints only counts, sizes and timings. Use `--seconds 0` for just the snapshots. Add `--sample-memory` with a positive duration to get the minimum, median, 95th percentile and maximum of one-second samples. A short peak between samples can be missed.

For the connected 0.2.0 sample, leave a single conversation open in the background. Start between requests so that a short-lived helper doesn’t exit during sampling.

```sh
python3 bench/measure.py --splack ./Splack.app --splack-only --seconds 65 --sample-memory
```

To see the memory categories in the longer trace, run `footprint -f bytes --sample 1 --sample-duration 125 PID` with the main process ID from Activity Monitor.

To measure the local demo on its own, build Splack and quit any other instance using the same bundle. Run:

```sh
open -gnj ./Splack.app --args --demo
python3 bench/measure.py --splack ./Splack.app --splack-only --seconds 60 --sample-memory --renders 10
```

## Starting the demo

Ten warm launches from the 0.2.0 ZIP took **80.6 ms** at the median (74.1–87.7 ms). `--renders 10` warms caches once, then times ten separate processes. Each builds the fictional conversation, renders one frame offscreen with Metal, writes a PNG and exits. This includes PNG encoding and excludes showing a window, restoring an account and waiting for a provider.

## Opening a conversation

When a page was prefetched, the first frame with the new conversation finished on the GPU in **1.87 ms** from a sidebar click or **1.98 ms** from Return in ⌘K, at the median.

| How the room opened | Median | 95th percentile |
| --- | ---: | ---: |
| Sidebar, prefetched | 1.872 ms | 2.059 ms |
| Sidebar, previously opened | 1.901 ms | 2.134 ms |
| ⌘K, prefetched | 1.980 ms | 2.139 ms |
| ⌘K, previously opened | 1.977 ms | 2.145 ms |

The [prefetch benchmark](../bench/prefetch.blood) runs 100 samples per case after 20 warm-ups, with 300 fictional conversations and 40 messages per page. It measures the real input handler, Core Text layout and offscreen Metal rendering through GPU completion. It checks which room and messages appeared on each frame. It excludes physical display refresh, helper startup, JSON decoding, pictures and local saves.

**Network delay is simulated separately.** Each request takes 400 ms on the benchmark clock. Opening immediately leaves all 400 ms to wait. Hovering for 290 ms starts the request after 90 ms and leaves 200 ms. At 490 ms the page is ready. When the page is 15 seconds old, Splack displays it immediately and requests an update. The benchmark verifies the call counts and prevents a late response from showing the wrong conversation.

On a real connection, the Slack helper took 0.712 s to list conversations and 0.315 s to resume with cached names. The Google Chat helper took 1.753 s for an initial list and 0.567 s to resume. These are individual observations. Both helpers still ask the provider for the current list before restoring saved chats. Google’s unread badges can change when the background checks finish.

```sh
blood build splack.bench.prefetch.main -o .build/splack-prefetch
.build/splack-prefetch --iters 100
.build/splack-prefetch --google --iters 100
```

The development branch adds `--google` to run the same checks with a fictional second Google Chat account. The 0.2.0 table above uses the Slack cases.

## Navigating large workspaces

| Action | Samples | Median | 95th percentile | Allocated per action |
| --- | ---: | ---: | ---: | ---: |
| Switch between cached conversations | 350 | 185 µs | 192 µs | 27 KiB |
| Open ⌘K | 350 | 207 µs | 214 µs | 60 KiB |
| Type one character in ⌘K | 2,800 | 264 µs | 271 µs | 95 KiB |
| Open a cached thread | 350 | 334 µs | 345 µs | 123 KiB |
| Type or delete one character in a 200-reply thread | 350 | 302 µs | 311 µs | 64 KiB |
| Type a filter across two accounts | 1,750 | 213 µs | 291 µs | 153 KiB |
| Type in a four-pane layout | 350 | 198 µs | 207 µs | 67 KiB |
| Focus another pane by clicking it | 350 | 209 µs | 216 µs | 76 KiB |

These times include handling input and building a frame in a synthetic 1100 × 760 window. The first four tasks use 1,000 conversations, 12 cached pages of 40 messages and six cached threads. The long thread test has 100 remembered threads and includes scrolling and editor selection after layout. The filter test types `from:ana in:design-7 has:reaction after:2026-01-04` across two accounts with 1,000 conversations each. The four-pane layout uses 100 conversations.

The benchmark checks the visible messages and controls after each action. It runs 40 warm-up rounds, or five complete searches for the filter test. Text uses fixed character widths. Font shaping, GPU submission, display latency, preferences and network requests are outside the measurement.

Splack measures the whole thread once, then keeps the heights of distant replies until they come back into view. Switching rooms reuses the sidebar order. Allocations measure temporary work, separate from the idle memory chart.

```sh
blood build splack.bench.main -o .build/splack-bench
.build/splack-bench --iters 350
```

[The benchmark](../bench/navigation.blood) also runs with 100 and 300 conversations and reports allocations per action. It requires no sign-in.

## Opening Inbox

The [Inbox benchmark](../bench/inbox.blood) uses 1,000 conversations and 200 Inbox items per account. It measures 350 actions per case after 40 warm-ups using the same frame timing as the navigation test.

| Action | One account, median / p95 | Two accounts, median / p95 |
| --- | ---: | ---: |
| Open Inbox | 163 / 169 µs | 164 / 170 µs |
| Switch to Unread | 162 / 168 µs | 163 / 169 µs |
| Mark the selected item | 168 / 171 µs | 172 / 179 µs |

```sh
blood build splack.bench.inbox.main -o .build/splack-inbox
.build/splack-inbox --iters 350
```

## Resizing threads and splits

The [divider benchmark](../bench/panels.blood) drags each divider back and forth in an 1100 × 760 window with 1,000 conversations. The first two cases open a 200-reply thread among 100 saved threads. The next two resize a three-pane layout. The last case keeps the long thread open in an inactive pane. The test checks that the divider follows the pointer and the latest messages stay visible. It times 300 moves per case after 40 warm-ups, using the same offscreen renderer as the prefetch test.

| Divider | Median through GPU completion | 95th percentile | Single release |
| --- | ---: | ---: | ---: |
| Conversation sidebar | 1.763 ms | 2.098 ms | 1.876 ms |
| Thread pane | 1.825 ms | 2.387 ms | 6.367 ms |
| Split columns | 1.671 ms | 4.000 ms | 2.004 ms |
| Split rows | 1.637 ms | 1.814 ms | 1.737 ms |
| Split beside 200 replies | 1.800 ms | 2.852 ms | 4.282 ms |

All 1,500 measured moves finished within the 8.33 ms frame budget for 120 Hz. Physical display timing is outside the test. Splack rewraps the nearby replies while you drag. Releasing the thread divider also measures distant rows at their final width and restores your reading position.

```sh
blood build splack.bench.panels.main -o .build/splack-panels
.build/splack-panels
```
