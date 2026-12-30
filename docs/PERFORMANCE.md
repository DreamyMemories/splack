# Measuring Splack on macOS

These samples came from one Apple M4 Mac with 16 GB of memory running macOS 26.6.2 on 30 December 2026. The navigation tests use the 0.1.0 preview. Window size, cached images, workspace activity and network conditions all affect the numbers.

## Memory and disk

![Idle memory and disk use with a Slack workspace connected](media/macos.svg)

The chart and [video](media/splack.mp4) use the **locked-screen** sample. Both apps were connected to the same Slack workspace. Splack had a direct message to self open and used isolated, read-only helpers. The video’s conversations are fictional.

| Sample | Splack (one process) | Slack 4.53.304 (seven processes) | Splack main process CPU |
| --- | ---: | ---: | ---: |
| 0.0.2 development build, screen locked | 84,558,736 bytes (80.6 MiB) | 650,667,488 bytes (620.5 MiB) | 0.06 s over 60.08 s (0.10% of one core) |
| 0.1.0 development build, Splack hidden | 68,322,192 bytes (65.2 MiB) | 652,060,152 bytes (621.9 MiB) | 0.09 s over 60.09 s (0.15% of one core) |

The two runs had different window conditions. You can’t infer a memory improvement between versions from these figures. Each minute included three history refreshes and three presence batches. The CPU samples cover processes present at both ends and exclude short-lived helpers. Memory is the physical footprint between requests. Peak usage can be higher, especially when loading images.

The installed bundles occupied **8,108 KiB** (Splack 0.0.2), **8,436 KiB** (Splack 0.1.0 development build) and **279,540 KiB** (Slack). These figures exclude caches and user data. The chart rounds memory to whole MiB and disk space to one decimal place below 10 MiB. One MiB is 1,048,576 bytes.

For the previous release, see the [0.0.1 measurements](https://github.com/DreamyMemories/splack/blob/v0.0.1/docs/PERFORMANCE.md).

### Repeat the measurements

Open one copy of each app, connect the same workspace and let both sit idle with a conversation open. From the project root run:

```sh
python3 bench/measure.py --splack ./Splack.app --slack /Applications/Slack.app --seconds 60 --renders 10
```

[The script](../bench/measure.py) groups processes by executable path, reads the physical footprint from `footprint -f bytes --noCategories`, measures allocated disk space with `du -sk` and samples cumulative CPU time with `ps`. It prints only counts, sizes and timings. Use `--seconds 0` for just the snapshots.

## Starting the demo

Ten warm launches from a locally packaged 0.1.0 ZIP took **79.5 ms** at the median (73.0–96.9 ms). `--renders 10` warms caches once, then times ten separate processes. Each builds the fictional conversation, renders one frame offscreen with Metal, writes a PNG and exits. This includes PNG encoding and excludes showing a window, restoring an account and waiting for a provider.

## Opening a conversation

When a page was ready, the first frame with the new conversation finished on the GPU in **1.86 ms** from a sidebar click or **2.02 ms** from Return in ⌘K, at the median.

| How the room opened | Median | 95th percentile |
| --- | ---: | ---: |
| Sidebar, prefetched | 1.861 ms | 1.975 ms |
| Sidebar, previously opened | 1.916 ms | 2.315 ms |
| ⌘K, prefetched | 2.020 ms | 2.273 ms |
| ⌘K, previously opened | 2.042 ms | 2.165 ms |

The [prefetch benchmark](../bench/prefetch.blood) runs 100 samples per case after 20 warm-ups, with 300 fictional conversations and 40 messages per page. It measures the real input handler, Core Text layout and offscreen Metal rendering through GPU completion. It checks which room and messages appeared on each frame. It excludes physical display refresh, helper startup, JSON decoding, pictures and local saves.

**Network delay is simulated separately.** Each request takes 400 ms on the benchmark clock. Opening immediately leaves all 400 ms to wait. Hovering for 290 ms starts the request after 90 ms and leaves 200 ms. At 490 ms the page is ready. When the page is 15 seconds old, Splack displays it immediately and requests an update. The benchmark verifies the call counts and prevents a late response from showing the wrong conversation.

On a real connection, the Slack helper took 0.712 s to list conversations and 0.315 s to resume with cached names. The Google Chat helper took 1.753 s for an initial list and 0.567 s to resume. These are individual observations. Both helpers still ask the provider for the current list before restoring saved chats. Google’s unread badges can change when the background checks finish.

```sh
blood build splack.bench.prefetch.main -o .build/splack-prefetch
.build/splack-prefetch --iters 100
```

## Navigating 1,000 conversations

| Action | Samples | Median | 95th percentile | Allocated per action |
| --- | ---: | ---: | ---: | ---: |
| Switch between cached conversations | 350 | 188 µs | 194 µs | 28 KiB |
| Open ⌘K | 350 | 210 µs | 218 µs | 43 KiB |
| Type one character in ⌘K | 2,800 | 233 µs | 240 µs | 72 KiB |
| Open a cached thread | 350 | 333 µs | 345 µs | 120 KiB |
| Type or delete one character in a 200-reply thread | 350 | 313 µs | 322 µs | 60 KiB |

These are elapsed times for handling input and building a frame in a synthetic workspace. The first four tasks use 12 cached conversations with 40 messages each and six cached threads. The last task uses 100 remembered threads, with 200 replies open, and includes scrolling and editor selection after layout. Each task uses an 1100 × 760 window and 40 warm-up rounds. The benchmark checks the visible messages and controls after each action. Text uses fixed character widths. Font shaping, GPU submission, display latency, preferences and network requests are outside the measurement.

Splack measures the whole thread once, then keeps the heights of distant replies until they come back into view. Switching rooms reuses the sidebar order. Allocations measure temporary work, separate from the idle memory chart.

```sh
blood build splack.bench.main -o .build/splack-bench
.build/splack-bench --iters 350
```

[The benchmark](../bench/navigation.blood) also runs with 100 and 300 conversations and reports allocations per action. It requires no sign-in.

## Resizing a long thread

The [divider benchmark](../bench/panels.blood) drags each divider back and forth in an 1100 × 760 window with 1,000 rooms, 100 threads and 200 replies in the open thread. It checks the divider against the pointer and confirms that the latest reply stays visible. It times 300 moves per divider after 40 warm-ups, using the same offscreen renderer as the prefetch test.

| Divider | Median through GPU completion | 95th percentile | Single release |
| --- | ---: | ---: | ---: |
| Conversation sidebar | 1.770 ms | 2.852 ms | 1.802 ms |
| Thread pane | 1.817 ms | 2.346 ms | 6.309 ms |

Splack rewraps the nearby replies while you drag. Releasing the thread divider also measures the distant rows at their final width and restores your reading position.

```sh
blood build splack.bench.panels.main -o .build/splack-panels
.build/splack-panels
```
