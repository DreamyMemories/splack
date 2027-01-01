import { assert, choice, expect, host, test, type Choice } from "@anomaly/tear/mbt";
import { spawn, type Subprocess } from "bun";
import { resolve } from "node:path";

type Act =
  | { op: "edit"; text: string }
  | { op: "room"; index: number }
  | { op: "split" }
  | { op: "next_pane" }
  | { op: "close_pane" };

interface Snap {
  active: number;
  room: string;
  pane: number;
  paneCount: number;
  draftKey: string;
  draft: string;
  error: string;
  rooms: string[];
  drafts: Record<string, string>;
}

interface State {
  // Drafts we typed that should not silently vanish (key -> last typed text)
  expectedDrafts: Record<string, string>;
  edits: number;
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
  open: async (ctx) => {
    const driver = new BloodDriver(binPath);
    await driver.send(ctx.bug === "drop-draft-on-switch" ? "open bug" : "open");
    return driver;
  },
  act: async (driver, a) => {
    switch (a.op) {
      case "edit":
        return driver.send(`edit ${a.text}`);
      case "room":
        return driver.send(`room ${a.index}`);
      case "split":
        return driver.send("split");
      case "next_pane":
        return driver.send("next_pane");
      case "close_pane":
        return driver.send("close_pane");
    }
  },
  observe: async (driver) => driver.send("observe"),
  close: async (driver) => driver.close(),
});

export default test<Act, State, { splack: typeof splack }>({
  id: "panes-and-drafts",
  bug: "drop-draft-on-switch",
  maxSteps: 12,
  hosts: { splack },
  state: () => ({ expectedDrafts: {}, edits: 0 }),
  choices(w): Choice<Act>[] {
    const snap = w.snapshots.splack;
    const roomCount = Math.min(snap.rooms.length, 3);
    const list: Choice<Act>[] = [
      choice<Act>({ op: "edit", text: `draft-${w.state.edits}` }, 3),
    ];
    for (let i = 0; i < roomCount; i++) {
      list.push(choice<Act>({ op: "room", index: i }, 2));
    }
    if (snap.paneCount < 3) {
      list.push(choice<Act>({ op: "split" }, 2));
    }
    if (snap.paneCount > 1) {
      list.push(choice<Act>({ op: "next_pane" }, 2));
      list.push(choice<Act>({ op: "close_pane" }, 1));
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
    const snap = reply as Snap;
    if (sent.action.op === "edit") {
      // Record the exact draft key Splack used for this edit.
      w.state.expectedDrafts[snap.draftKey] = sent.action.text;
    } else if (sent.action.op === "close_pane") {
      // When a duplicate-lane pane closes cleanly without error, Splack may promote its lane key to base.
      // Sync expectedDrafts to only keys still expected or promoted.
      if (!snap.error) {
        for (const [k, v] of Object.entries(w.state.expectedDrafts)) {
          if (!(k in snap.drafts)) {
            const base = k.replace(/#\d+$/, "");
            if (snap.drafts[base] === v) {
              delete w.state.expectedDrafts[k];
              w.state.expectedDrafts[base] = v;
            }
          }
        }
      }
    }
  },
  check(w) {
    const snap = w.snapshots.splack;
    assert(
      snap.active >= 0 && snap.active < snap.rooms.length,
      "active-room-in-bounds",
      `active=${snap.active} rooms=${snap.rooms.length}`,
    );
    expect(snap.room, "active-room-matches").toEqual(snap.rooms[snap.active]);
    assert(snap.paneCount === 0 || snap.paneCount >= 2, "valid-pane-count", `paneCount=${snap.paneCount}`);

    for (const [key, expected] of Object.entries(w.state.expectedDrafts)) {
      expect(snap.drafts[key], "draft-preserved").toEqual(expected);
    }
  },
});
