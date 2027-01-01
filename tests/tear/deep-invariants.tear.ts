import { assert, choice, expect, host, test, type Choice } from "@anomaly/tear/mbt";
import { spawn, type Subprocess } from "bun";
import { resolve } from "node:path";

type Act =
  | { op: "edit"; text: string }
  | { op: "room"; index: number }
  | { op: "provider"; slot: "slack" | "google" }
  | { op: "split_right" }
  | { op: "next_pane" }
  | { op: "close_pane" }
  | { op: "open_thread" }
  | { op: "close_thread" }
  | { op: "send" }
  | { op: "wake" }
  | { op: "net_down" }
  | { op: "net_up"; route: number }
  | { op: "tick"; ms: number }
  | { op: "deliver"; idx: number; mode: "ok" | "err" | "429" | "expired" };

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
  threadOpen: boolean;
  threadRoom: string;
  failureCount: number;
  failKeys: string[];
  workCount: number;
  workSerials: number[];
  workVerbs: string[];
  recoveryHeld: boolean;
  recoveryReady: boolean;
  recoveryDown: boolean;
  draftKey: string;
  draft: string;
  error: string;
  rooms: string[];
  drafts: Record<string, string>;
  parkedDrafts: Record<string, string>;
}

interface State {
  edits: number;
  // Unsent drafts we expect to survive across account switches, room switches, splits, wake/offline, and errors.
  // Keyed by `${host}:${draftKey}` -> expected text.
  unsent: Record<string, string>;
  // Track in-flight sends: `${serial}` -> { host, key, text }
  sending: Record<string, { host: string; key: string; text: string }>;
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
      case "room":
        return driver.send(`room ${a.index}`);
      case "provider":
        return driver.send(`provider ${a.slot}`);
      case "net_up":
        return driver.send(`net_up ${a.route}`);
      case "tick":
        return driver.send(`tick ${a.ms}`);
      case "deliver":
        return driver.send(`deliver ${a.idx} ${a.mode}`);
      default:
        return driver.send(a.op);
    }
  },
  observe: async (driver) => driver.send("observe"),
  close: async (driver) => driver.close(),
});

function allDraftsOf(s: Snap): Record<string, string> {
  const out: Record<string, string> = {};
  for (const [k, v] of Object.entries(s.drafts)) {
    out[`${s.host}:${k}`] = v;
  }
  for (const [k, v] of Object.entries(s.parkedDrafts)) {
    out[k] = v;
  }
  return out;
}

export default test<Act, State, { splack: typeof splack }>({
  id: "deep-draft-and-recovery-invariants",
  maxSteps: 35,
  hosts: { splack },
  state: () => ({ edits: 0, unsent: {}, sending: {} }),
  choices(w): Choice<Act>[] {
    const s = w.snapshots.splack;
    const list: Choice<Act>[] = [
      choice<Act>({ op: "edit", text: `d-${w.state.edits}` }, 4),
      choice<Act>({ op: "provider", slot: s.host === "slack" ? "google" : "slack" }, 3),
      choice<Act>({ op: "wake" }, 2),
      choice<Act>({ op: "net_down" }, 1),
      choice<Act>({ op: "net_up", route: 1 }, 2),
      choice<Act>({ op: "net_up", route: 2 }, 1),
      choice<Act>({ op: "tick", ms: 500 }, 2),
      choice<Act>({ op: "tick", ms: 2500 }, 2),
    ];
    for (let i = 0; i < s.rooms.length; i++) {
      list.push(choice<Act>({ op: "room", index: i }, 2));
    }
    if (s.draft.length > 0) {
      list.push(choice<Act>({ op: "send" }, 3));
    }
    if (s.paneCount < 3) {
      list.push(choice<Act>({ op: "split_right" }, 2));
    }
    if (s.paneCount >= 2) {
      list.push(choice<Act>({ op: "next_pane" }, 2));
      list.push(choice<Act>({ op: "close_pane" }, 2));
    }
    if (!s.threadOpen) {
      list.push(choice<Act>({ op: "open_thread" }, 1));
    } else {
      list.push(choice<Act>({ op: "close_thread" }, 1));
    }
    if (s.workCount > 0) {
      const last = s.workCount - 1;
      list.push(choice<Act>({ op: "deliver", idx: 0, mode: "ok" }, 4));
      list.push(choice<Act>({ op: "deliver", idx: 0, mode: "err" }, 3));
      list.push(choice<Act>({ op: "deliver", idx: 0, mode: "429" }, 2));
      if (last > 0) {
        list.push(choice<Act>({ op: "deliver", idx: last, mode: "err" }, 2));
      }
      list.push(choice<Act>({ op: "deliver", idx: last, mode: "expired" }, 1));
    }
    return list;
  },
  act(w, a) {
    if (a.op === "edit") {
      w.state.edits += 1;
    }
    w.hosts.splack.send(a);
  },
  reply(w, sent, reply) {
    const s = reply as Snap;
    const all = allDraftsOf(s);
    if (sent.action.op === "edit") {
      const fullKey = `${s.host}:${s.draftKey}`;
      if (s.draft === sent.action.text) {
        w.state.unsent[fullKey] = sent.action.text;
      }
    } else if (sent.action.op === "send") {
      // Splack keeps the draft in s.drafts while `send` is in flight, and clears it only when `send` succeeds.
      const fullKey = `${s.host}:${s.draftKey}`;
      for (let i = 0; i < s.workVerbs.length; i++) {
        if (s.workVerbs[i] === "send") {
          const serial = String(s.workSerials[i]);
          if (!(serial in w.state.sending) && w.state.unsent[fullKey]) {
            w.state.sending[serial] = { host: s.host, key: s.draftKey, text: w.state.unsent[fullKey] };
          }
        }
      }
    } else if (sent.action.op === "close_pane") {
      // Clean pane close may promote a duplicate-lane key `host:R#2` -> `host:R`.
      if (!s.error) {
        for (const [fk, v] of Object.entries(w.state.unsent)) {
          if (!(fk in all)) {
            const promoted = fk.replace(/#\d+$/, "");
            if (all[promoted] === v) {
              delete w.state.unsent[fk];
              w.state.unsent[promoted] = v;
            }
          }
        }
      }
    } else if (sent.action.op === "deliver") {
      // Any sending serial that disappeared from s.work has completed.
      const activeSerials = new Set(s.workSerials.map(String));
      for (const [ser, info] of Object.entries(w.state.sending)) {
        if (!activeSerials.has(ser)) {
          delete w.state.sending[ser];
          if (sent.action.mode === "ok") {
            const fk = `${info.host}:${info.key}`;
            if (w.state.unsent[fk] === info.text && !(fk in all)) {
              delete w.state.unsent[fk];
            }
          } else {
            // A failed send MUST keep the draft in drafts/parkedDrafts OR record it in failKeys!
            const fk = `${info.host}:${info.key}`;
            const restored = all[fk] === info.text || s.failKeys.includes(info.key);
            assert(
              restored,
              "failed-send-restores-draft",
              `send (${sent.action.mode}) lost text "${info.text}" for ${fk}`,
            );
            if (all[fk] === info.text) {
              w.state.unsent[fk] = info.text;
            }
          }
        }
      }
    }
  },
  check(w) {
    const s = w.snapshots.splack;
    const all = allDraftsOf(s);
    // 1. Every unsent draft across BOTH active and parked accounts must still exist!
    for (const [fk, expected] of Object.entries(w.state.unsent)) {
      expect(all[fk], "multi-account-draft-preserved").toEqual(expected);
    }
    // 2. Offline path must never report recoveryReady = true!
    if (s.recoveryDown) {
      assert(!s.recoveryReady, "offline-never-recovery-ready", "recoveryReady was true while path is Down");
    }
    // 3. Structural invariants
    if (s.rooms.length > 0) {
      assert(s.active >= 0 && s.active < s.rooms.length, "active-room-in-bounds");
    }
    assert(s.paneCount === 0 || s.paneCount >= 2, "valid-pane-count");
  },
});
