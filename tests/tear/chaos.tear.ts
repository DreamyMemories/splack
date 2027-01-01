import { assert, choice, expect, host, test, type Choice } from "@anomaly/tear/mbt";
import { spawn, type Subprocess } from "bun";
import { resolve } from "node:path";

type Act =
  | { op: "edit"; text: string }
  | { op: "edit_thread"; text: string }
  | { op: "room"; index: number }
  | { op: "provider"; slot: "slack" | "google" }
  | { op: "split_right" }
  | { op: "split_down" }
  | { op: "next_pane" }
  | { op: "close_pane" }
  | { op: "zoom_pane" }
  | { op: "new_tab" }
  | { op: "next_tab" }
  | { op: "open_thread" }
  | { op: "close_thread" }
  | { op: "send" }
  | { op: "send_thread" }
  | { op: "sync_tick" }
  | { op: "pin_room" }
  | { op: "mute_room" }
  | { op: "toggle_inbox" }
  | { op: "open_search" }
  | { op: "close_overlay" }
  | { op: "start_edit" }
  | { op: "save_edit" }
  | { op: "close_edit" }
  | { op: "refresh" }
  | { op: "deliver"; idx: number; mode: "ok" | "err" | "429" | "expired" | "wrong_account" };

interface Snap {
  host: string;
  account: string;
  live: boolean;
  expired: boolean;
  paused: boolean;
  active: number;
  room: string;
  pane: number;
  paneCount: number;
  paneIds: number[];
  tabCount: number;
  threadOpen: boolean;
  threadRoom: string;
  inboxOpen: boolean;
  searchOpen: boolean;
  keptEdits: number;
  failureCount: number;
  workCount: number;
  workSerials: number[];
  draftKey: string;
  draft: string;
  error: string;
  rooms: string[];
  drafts: Record<string, string>;
  parkedDrafts: Record<string, string>;
}

interface State {
  edits: number;
  lastSentBody: string;
  lastSentKey: string;
  lastSentHost: string;
  sentPending: boolean;
}

class BloodDriver {
  proc: Subprocess<"pipe", "pipe", "inherit">;
  reader: ReadableStreamDefaultReader<Uint8Array>;
  buf = "";
  dec = new TextDecoder();

  constructor(bin: string) {
    this.proc = spawn([bin], { stdin: "pipe", stdout: "pipe", stderr: "inherit" });
    this.reader = this.proc.stdout.getReader();
  }

  async send(line: string): Promise<Snap> {
    this.proc.stdin.write(line + "\n");
    await this.proc.stdin.flush();
    while (true) {
      const nl = this.buf.indexOf("\n");
      if (nl >= 0) {
        const out = this.buf.slice(0, nl);
        this.buf = this.buf.slice(nl + 1);
        return JSON.parse(out) as Snap;
      }
      const { value, done } = await this.reader.read();
      if (done) throw new Error("splack tear host exited unexpectedly");
      this.buf += this.dec.decode(value, { stream: true });
    }
  }

  async close(): Promise<void> {
    try {
      this.proc.stdin.end();
      await this.proc.exited;
    } catch {
      this.proc.kill();
    }
  }
}

const binPath = resolve(import.meta.dir, "../../.build/splack-tear-host");

const splack = host<BloodDriver, Act, Snap, Snap>({
  open: async () => {
    const driver = new BloodDriver(binPath);
    await driver.send("open_live");
    return driver;
  },
  act: async (driver, a) => {
    switch (a.op) {
      case "edit":
        return driver.send(`edit ${a.text}`);
      case "edit_thread":
        return driver.send(`edit_thread ${a.text}`);
      case "room":
        return driver.send(`room ${a.index}`);
      case "provider":
        return driver.send(`provider ${a.slot}`);
      case "deliver":
        return driver.send(`deliver ${a.idx} ${a.mode}`);
      default:
        return driver.send(a.op);
    }
  },
  observe: async (driver) => driver.send("observe"),
  close: async (driver) => driver.close(),
});

export default test<Act, State, { splack: typeof splack }>({
  id: "full-stateful-chaos",
  maxSteps: 40,
  hosts: { splack },
  state: () => ({ edits: 0, lastSentBody: "", lastSentKey: "", lastSentHost: "", sentPending: false }),
  choices(w): Choice<Act>[] {
    const s = w.snapshots.splack;
    const list: Choice<Act>[] = [
      choice<Act>({ op: "edit", text: `msg-${w.state.edits}` }, 3),
      choice<Act>({ op: "provider", slot: s.host === "slack" ? "google" : "slack" }, 2),
      choice<Act>({ op: "sync_tick" }, 2),
      choice<Act>({ op: "refresh" }, 1),
      choice<Act>({ op: "pin_room" }, 1),
      choice<Act>({ op: "mute_room" }, 1),
      choice<Act>({ op: "toggle_inbox" }, 1),
      choice<Act>({ op: "open_search" }, 1),
      choice<Act>({ op: "close_overlay" }, 1),
      choice<Act>({ op: "start_edit" }, 1),
      choice<Act>({ op: "save_edit" }, 1),
      choice<Act>({ op: "close_edit" }, 1),
    ];
    for (let i = 0; i < s.rooms.length; i++) {
      list.push(choice<Act>({ op: "room", index: i }, 2));
    }
    if (s.draft.length > 0) {
      list.push(choice<Act>({ op: "send" }, 3));
    }
    if (s.paneCount < 4) {
      list.push(choice<Act>({ op: "split_right" }, 2));
      list.push(choice<Act>({ op: "split_down" }, 1));
    }
    if (s.paneCount >= 2) {
      list.push(choice<Act>({ op: "next_pane" }, 2));
      list.push(choice<Act>({ op: "close_pane" }, 2));
      list.push(choice<Act>({ op: "zoom_pane" }, 1));
    }
    if (s.tabCount < 4) {
      list.push(choice<Act>({ op: "new_tab" }, 1));
    }
    if (s.tabCount >= 2) {
      list.push(choice<Act>({ op: "next_tab" }, 1));
    }
    if (!s.threadOpen) {
      list.push(choice<Act>({ op: "open_thread" }, 2));
    } else {
      list.push(choice<Act>({ op: "edit_thread", text: `rep-${w.state.edits}` }, 2));
      list.push(choice<Act>({ op: "send_thread" }, 2));
      list.push(choice<Act>({ op: "close_thread" }, 1));
    }
    if (s.workCount > 0) {
      // Deliver both first (oldest) and last (newest, out-of-order!) work items with various outcomes.
      const last = s.workCount - 1;
      list.push(choice<Act>({ op: "deliver", idx: 0, mode: "ok" }, 4));
      if (last > 0) {
        list.push(choice<Act>({ op: "deliver", idx: last, mode: "ok" }, 3));
      }
      list.push(choice<Act>({ op: "deliver", idx: 0, mode: "err" }, 2));
      list.push(choice<Act>({ op: "deliver", idx: 0, mode: "429" }, 1));
      list.push(choice<Act>({ op: "deliver", idx: last, mode: "expired" }, 1));
      list.push(choice<Act>({ op: "deliver", idx: last, mode: "wrong_account" }, 1));
    }
    return list;
  },
  act(w, a) {
    if (a.op === "edit" || a.op === "edit_thread") {
      w.state.edits += 1;
    } else if (a.op === "send") {
      const s = w.snapshots.splack;
      if (s.draft.length > 0 && !s.expired && !s.paused) {
        w.state.lastSentBody = s.draft;
        w.state.lastSentKey = s.draftKey;
        w.state.lastSentHost = s.host;
        w.state.sentPending = true;
      }
    }
    w.hosts.splack.send(a);
  },
  reply(w, sent, reply) {
    const s = reply as Snap;
    if (sent.action.op === "deliver" && sent.action.mode === "wrong_account") {
      // If the delivered work belonged to the currently active account and reported accountChanged,
      // Splack must never leave it unpaused with mixed rooms.
      if (s.host === "slack") {
        for (const r of s.rooms) {
          assert(!r.startsWith("spaces/"), "wrong-account-no-google-rooms", r);
        }
      }
    }
    if (sent.action.op === "deliver" && w.state.sentPending) {
      w.state.sentPending = false;
    }
  },
  check(w) {
    const s = w.snapshots.splack;
    // 1. Active room always in bounds when rooms exist
    if (s.rooms.length > 0) {
      assert(
        s.active >= 0 && s.active < s.rooms.length,
        "active-room-in-bounds",
        `active=${s.active} rooms=${s.rooms.length}`,
      );
      expect(s.room, "active-room-matches").toEqual(s.rooms[s.active]);
    }
    // 2. Pane structure invariants
    assert(s.paneCount === 0 || s.paneCount >= 2, "valid-pane-count", `paneCount=${s.paneCount}`);
    if (s.paneCount >= 2) {
      assert(
        s.paneIds.includes(s.pane),
        "active-pane-exists",
        `active pane ${s.pane} not in [${s.paneIds.join(",")}]`,
      );
    }
    // 3. Strict cross-account isolation: Slack rooms never appear under Google & vice versa
    if (s.host === "slack") {
      for (const r of s.rooms) {
        assert(!r.startsWith("spaces/"), "no-google-room-in-slack", `found ${r} in slack`);
      }
      if (s.threadOpen && s.threadRoom) {
        assert(!s.threadRoom.startsWith("spaces/"), "no-google-thread-in-slack", `thread ${s.threadRoom}`);
      }
    } else if (s.host === "google") {
      for (const r of s.rooms) {
        assert(!r.startsWith("C"), "no-slack-room-in-google", `found ${r} in google`);
      }
      if (s.threadOpen && s.threadRoom) {
        assert(!s.threadRoom.startsWith("C"), "no-slack-thread-in-google", `thread ${s.threadRoom}`);
      }
    }
    // 4. Work queue & kept-edit invariants: unique serials, bounded work & kept edits
    const unique = new Set(s.workSerials);
    assert(unique.size === s.workSerials.length, "unique-work-serials", `serials=${s.workSerials.join(",")}`);
    assert(s.workCount <= 20, "work-queue-bounded", `workCount=${s.workCount}`);
    assert(s.keptEdits <= 20, "kept-edits-bounded", `keptEdits=${s.keptEdits}`);
  },
});
