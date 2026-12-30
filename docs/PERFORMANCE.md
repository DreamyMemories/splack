# Measuring Splack on macOS

These samples came from one Apple M4 Mac with 16 GB of memory running macOS 26.6.2 on 30 December 2026. They cover the [00fb30c release candidate](https://github.com/DreamyMemories/splack/commit/00fb30c00965c071ce247d439f27fe599861dd4f). Workspaces, window size, cached images and background activity all affect the numbers.

## Memory and disk

![Idle memory and disk use with a Slack workspace connected](media/macos.svg)

Splack used **78,300,024 bytes** in one process and Slack for Mac 4.53.304 used **615,081,464 bytes** across seven processes. Both were connected to the same Slack workspace. Splack had a direct message to self open at 1100 × 760 points. Google Chat was saved for later. The chart rounds to the nearest MiB (1,048,576 bytes).

The Mac was locked during the idle sample. Splack used the candidate’s native executable with isolated sign-ins and helpers restricted to reads. Its main process used **0.03 CPU seconds over 60.09 seconds**, or **0.05% of one core**. Three history refreshes ran during the interval. The CPU sample covers only processes present at both ends, so it excludes short-lived helper work. Memory is a snapshot between requests; peak use can be higher.

The disk measurements use the complete installed apps, including the shipping helpers: **7,468 KiB** for Splack extracted from its local ZIP and **279,540 KiB** for Slack. They exclude caches and user data.

In a separate, earlier development build with **both Slack and Google Chat loaded**, Splack used **96.7 MiB** (101,352,384 bytes) and **0.13% of one core** over 60.05 seconds.

### Repeat the measurements

Open one copy of each app, connect the same workspace and let both sit idle with a conversation open. From the project root run:

```sh
python3 bench/measure.py --splack ./Splack.app --slack /Applications/Slack.app --seconds 60 --renders 10
```

[The script](../bench/measure.py) groups processes by executable path, reads the physical footprint from `footprint -f bytes --noCategories`, measures allocated disk space with `du -sk` and samples cumulative CPU time with `ps`. It prints only counts, sizes and timings. Use `--seconds 0` for just the snapshots.

## Starting the demo

The median of ten warm launches from the extracted app was **75.0 ms** (72.7–77.9 ms). `--renders 10` runs the executable once to warm caches, then times ten separate processes. Each builds the fictional conversation, renders one frame offscreen with Metal, writes a PNG and exits. This includes PNG encoding. It excludes showing a window, restoring an account and waiting for a network response.

## Navigating 1,000 conversations

| Action | Samples | Median | 95th percentile | Allocated per action |
| --- | ---: | ---: | ---: | ---: |
| Switch between cached conversations | 350 | 184 µs | 202 µs | 22 KiB |
| Open ⌘K | 350 | 203 µs | 225 µs | 29 KiB |
| Type one character in ⌘K | 2,800 | 214 µs | 237 µs | 50 KiB |
| Open a cached thread | 350 | 326 µs | 354 µs | 99 KiB |
| Type or delete one character in a 200-reply thread | 350 | 303 µs | 332 µs | 47 KiB |

These are elapsed times for handling input and building a frame in a synthetic workspace. The first four tasks use 12 cached conversations with 40 messages each and six cached threads. The last task uses 100 remembered threads, with 200 replies open, and includes scrolling and editor selection after layout. Each task uses an 1100 × 760 window and 40 warm-up rounds. The benchmark checks the visible messages and controls after each action. Text uses fixed character widths. Font shaping, GPU submission, display latency, preferences and network requests are outside the measurement.

On the [earlier build](https://github.com/DreamyMemories/splack/commit/2b4e6c5a81b6c02fbfd9c924accd6717ee1afe61), running the same benchmark source, a keystroke in the long thread took **1,997 µs** at the median and allocated **1,866 KiB**. Splack now measures the whole thread once, then keeps the heights of distant replies until they come back into view. Switching rooms also reuses the sidebar order, reducing allocations from **214 KiB** to **22 KiB** per switch. These allocation counts measure temporary work, separate from the idle memory chart.

```sh
blood build splack.bench.main -o .build/splack-bench
.build/splack-bench --iters 350
```

[The benchmark](../bench/navigation.blood) also runs with 100 and 300 conversations and reports allocations per action. It requires no sign-in.
