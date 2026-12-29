# Measuring Splack on macOS

These samples came from one Apple M4 Mac with 16 GB of memory running macOS 26.6.2 on 29 December 2026. Workspaces, window size, cached images and background activity all affect the numbers.

## Memory and disk

![Idle memory and disk use with a Slack workspace connected](media/macos.svg)

The memory bars show a snapshot from an earlier development build with the same Slack workspace connected in both apps. Splack used **83,903,400 bytes** and Slack for Mac used **626,173,408 bytes** across seven processes. The chart rounds to the nearest MiB (1,048,576 bytes). A separate disk check of the [80ea74c build](https://github.com/DreamyMemories/splack/commit/80ea74c393ea853f78e6072bd38241621bde5ba4) and Slack 4.53.304 gave 6,960 KiB and 279,540 KiB respectively. Disk usage includes the installed app and its helpers; it excludes caches and user data.

With **Google Chat** connected, the 80ea74c preview listed 43 conversations and opened one at 1100 × 760 points. After it settled, Splack used **89.6 MiB** (93,946,792 bytes). Over the next 60.08 seconds, the main process used 0.08 CPU seconds, or **0.13% of one core**. The CPU sample covers processes present at both ends of the interval. Short-lived API helpers can add work during refreshes. The memory numbers are snapshots between requests; peak use during launch, scrolling or downloads can be higher.

### Repeat the measurements

Open one copy of each app, connect the same workspace and let both sit idle with a conversation open. From the project root run:

```sh
python3 bench/measure.py --splack ./Splack.app --slack /Applications/Slack.app --seconds 60 --renders 10
```

[The script](../bench/measure.py) groups processes by executable path, reads the physical footprint from `footprint -f bytes --noCategories`, measures allocated disk space with `du -sk` and samples cumulative CPU time with `ps`. It prints only counts, sizes and timings. Use `--seconds 0` for just the snapshots.

## Starting the demo

The median of ten warm launches was **73.7 ms** (67.3–79.1 ms) on the 80ea74c preview. `--renders 10` runs the executable once to warm caches, then times ten separate processes. Each builds the fictional conversation, renders one frame offscreen with Metal, writes a PNG and exits. This includes PNG encoding. It excludes showing a window, restoring an account and waiting for a network response.

## Navigating 1,000 conversations

| Action | Samples | Median | 95th percentile |
| --- | ---: | ---: | ---: |
| Switch between cached conversations | 300 | 188 µs | 198 µs |
| Open ⌘K | 300 | 188 µs | 194 µs |
| Type one character in ⌘K | 2,400 | 210 µs | 216 µs |
| Open a cached thread | 300 | 330 µs | 336 µs |

These are elapsed times for handling input and building a frame in a synthetic workspace on 80ea74c. The benchmark uses 12 cached conversations with 40 messages each, six cached threads, a window of 1100 × 760 points and 40 warm-up rounds. It checks which messages and controls are visible after each action. Text uses fixed character widths. Font shaping, GPU submission, display latency, preferences and network requests are outside the measurement.

```sh
blood build splack.bench.main -o .build/splack-bench
.build/splack-bench --iters 300
```

[The benchmark](../bench/navigation.blood) also runs with 100 and 300 conversations and reports allocations per action. It requires no sign-in.
