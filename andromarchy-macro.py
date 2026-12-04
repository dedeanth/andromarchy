#!/usr/bin/env python3
"""Macro recorder for Andromarchy: record what you do in Android, play it back.

Waydroid feeds Android through named pipes (/dev/input/wl_*_events), not real
input devices, so getevent sees nothing. Android's own InputDispatcher log does
see every event, in Android coordinates with a nanosecond timestamp, and that is
what gets recorded. Playback writes the same raw events into the same pipes, so
Android cannot tell a replayed click from a real one (an app's Touch setting
still applies, because that happens later, inside the app).

Every command prints one line of JSON, like andromarchy.sh.
"""
import json
import os
import re
import signal
import struct
import subprocess
import sys
import time
from pathlib import Path

ADB_PORT = 5555
LOG_TAG = "persist.log.tag.InputDispatcherInboundEvent"
# Volatile: set along with LOG_TAG and gone after a reboot, which tells "set, but
# Android still has to restart" from "active". system_server reads the tag once.
PENDING_TAG = "log.tag.AndromarchyPending"
MACROS = Path(os.environ.get("XDG_DATA_HOME", Path.home() / ".local/share")) / "andromarchy" / "macros"
RUN = Path(os.environ.get("XDG_RUNTIME_DIR", "/tmp")) / "andromarchy"
STATE = RUN / "macro-state.json"
NAME_RE = re.compile(r"^[^\W_][\w .()-]{0,39}$")

EV_SYN, EV_KEY, EV_REL, EV_ABS = 0, 1, 2, 3
REL_X, REL_Y = 0x00, 0x01
ABS_X, ABS_Y, ABS_PRESSURE = 0x00, 0x01, 0x18
BTN_LEFT, BTN_RIGHT, BTN_MIDDLE = 0x110, 0x111, 0x112
BTN_TOOL_PEN, BTN_TOUCH = 0x140, 0x14a
# Android's MotionEvent button states, in the order of the Linux buttons above.
BUTTONS = ((1, BTN_LEFT), (2, BTN_RIGHT), (4, BTN_MIDDLE))
PIPES = {"p": "pointer", "t": "tablet", "k": "keyboard"}

MOTION_RE = re.compile(
    r"notifyMotion - .*?eventTime=(\d+), deviceId=-?\d+, source=0x([0-9a-f]+),.*?"
    r"action=0x([0-9a-f]+),.*?buttonState=0x([0-9a-f]+)")
POINTER_RE = re.compile(r"Pointer 0: id=\d+, toolType=\d+, x=(-?[\d.]+), y=(-?[\d.]+)")
KEY_RE = re.compile(
    r"notifyKey - eventTime=(\d+),.*?action=0x([0-9a-f]+),.*?scanCode=0x([0-9a-f]+)")
SOURCE_TOUCHSCREEN = 0x1000


def answer(**fields):
    print(json.dumps(fields, separators=(",", ":")))


def fail(message):
    answer(ok=False, error=message)
    sys.exit(1)


def waydroid_ip():
    out = subprocess.run(["waydroid", "status"], capture_output=True, text=True).stdout
    match = re.search(r"^IP address:\s*(\S+)", out, re.M)
    return match.group(1) if match else ""


def adb_target():
    ip = waydroid_ip()
    return f"{ip}:{ADB_PORT}" if ip else ""


def adb_state(target):
    """ok, unauthorized, offline or missing. Connects when it has to."""
    if not target:
        return "offline"
    try:
        for attempt in range(2):
            out = subprocess.run(["adb", "devices"], capture_output=True, text=True, timeout=10).stdout
            match = re.search(rf"^{re.escape(target)}\s+(\S+)", out, re.M)
            state = match.group(1) if match else ""
            if state == "device":
                return "ok"
            if state == "unauthorized":
                return "unauthorized"
            if attempt == 0:
                subprocess.run(["adb", "connect", target], capture_output=True, timeout=10)
    except FileNotFoundError:
        return "missing"
    except subprocess.TimeoutExpired:
        pass
    return "offline"


def shell(target, command):
    result = subprocess.run(["adb", "-s", target, "shell", command], capture_output=True, text=True, timeout=15)
    return result.stdout.replace("\r", "").strip()


def screen_size(target):
    match = re.search(r"(\d+)x(\d+)", shell(target, "wm size"))
    return [int(match.group(1)), int(match.group(2))] if match else [0, 0]


def alive(pid):
    try:
        os.kill(pid, 0)
    except OSError:
        return False
    try:
        return "andromarchy-macro" in Path(f"/proc/{pid}/cmdline").read_text()
    except OSError:
        return False


def read_state():
    try:
        state = json.loads(STATE.read_text())
    except (OSError, ValueError):
        return {"mode": "idle"}
    if state.get("mode") != "idle" and not alive(state.get("pid", 0)):
        return {"mode": "idle", "message": state.get("message", "")}
    return state


def write_state(**state):
    RUN.mkdir(parents=True, exist_ok=True, mode=0o700)
    temp = STATE.with_suffix(".tmp")
    temp.write_text(json.dumps(state))
    temp.replace(STATE)


def macro_path(name):
    if not NAME_RE.match(name):
        fail("Use letters, digits, spaces, dots, dashes or brackets, 40 at most")
    return MACROS / f"{name}.json"


def list_macros():
    out = []
    for path in sorted(MACROS.glob("*.json"), key=lambda p: p.stat().st_mtime, reverse=True):
        try:
            macro = json.loads(path.read_text())
            out.append({"name": path.stem, "app": macro.get("app", ""), "durationMs": macro["durationMs"],
                        "events": len(macro["events"]), "keys": any(e["k"] == "k" for e in macro["events"])})
        except (OSError, ValueError, KeyError, TypeError):
            continue
    return out


def next_name(app):
    base = (app.rsplit(".", 1)[-1] or "Macro").capitalize()
    base = re.sub(r"[^\w .()-]", "", base)[:30] or "Macro"
    number = 1
    while (MACROS / f"{base} {number}.json").exists():
        number += 1
    return f"{base} {number}"


def foreground_app(target):
    out = shell(target, "dumpsys window | grep -m1 mCurrentFocus")
    match = re.search(r"\s([\w.]+)/", out)
    return match.group(1) if match else ""


# ── Commands ──────────────────────────────────────────────────────────────────

def cmd_status(_):
    target = adb_target()
    state = read_state()
    fields = {"mode": state.get("mode", "idle"), "name": state.get("name", ""), "loop": state.get("loop", 0),
              "loops": state.get("loops", 0), "message": state.get("message", ""),
              "macros": list_macros(), "adb": "offline", "capture": "off", "pipes": False, "screen": [0, 0]}
    fields["adb"] = adb_state(target)
    if fields["adb"] == "ok":
        out = shell(target, f"echo tag=$(getprop {LOG_TAG}); echo pending=$(getprop {PENDING_TAG}); "
                            "test -w /dev/input/wl_pointer_events && echo pipes=open; wm size")
        tag = re.search(r"^tag=(\S+)", out, re.M)
        pending = re.search(r"^pending=(\S+)", out, re.M)
        fields["capture"] = "pending" if tag and pending else "on" if tag else "off"
        fields["pipes"] = "pipes=open" in out
        size = re.search(r"(\d+)x(\d+)", out)
        if size:
            fields["screen"] = [int(size.group(1)), int(size.group(2))]
    answer(**fields)


def cmd_setup(_):
    target = adb_target()
    state = adb_state(target)
    if state == "missing":
        fail("adb is missing: install android-tools")
    if state == "unauthorized":
        fail("Tick Always allow and press Allow in the Android window, then try again")
    if state != "ok":
        fail("Android is not answering on adb")
    if not shell(target, f"getprop {LOG_TAG}"):
        shell(target, f"setprop {LOG_TAG} DEBUG; setprop {PENDING_TAG} DEBUG")
    answer(ok=True)


def spawn(*args):
    subprocess.Popen([sys.executable, str(Path(__file__).resolve()), *args], start_new_session=True,
                     stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    # The worker owns the state file; wait until it has taken over or given up.
    for _ in range(50):
        state = read_state()
        if state.get("mode") != "idle" or state.get("message"):
            return state
        time.sleep(0.1)
    return read_state()


def ensure_idle():
    state = read_state()
    if state.get("mode") != "idle":
        fail(f"Already {state['mode']}: {state.get('name', '')}")
    write_state(mode="idle")


def cmd_record(args):
    ensure_idle()
    keys = "keys" if "--keys" in args else "nokeys"
    state = spawn("_record", keys)
    answer(ok=state.get("mode") == "recording", name=state.get("name", ""), error=state.get("message", ""))


def cmd_play(args):
    if len(args) < 3:
        fail("usage: play <name> <loops, 0 forever> <speed>")
    name, loops, speed = args[0], int(args[1]), float(args[2])
    if not macro_path(name).exists():
        fail(f"No macro called {name}")
    if loops < 0 or not 0.1 <= speed <= 10:
        fail("Loops start at 0 (forever), speed goes from 0.1 to 10")
    ensure_idle()
    state = spawn("_play", name, str(loops), str(speed))
    answer(ok=state.get("mode") == "playing", name=name, error=state.get("message", ""))


def cmd_stop(_):
    state = read_state()
    if state.get("mode") == "idle":
        answer(ok=True, stopped="")
        return
    os.kill(state["pid"], signal.SIGTERM)
    for _ in range(50):
        if read_state().get("mode") == "idle":
            break
        time.sleep(0.1)
    final = read_state()
    answer(ok=True, stopped=final.get("name", state.get("name", "")), message=final.get("message", ""))


def cmd_delete(args):
    path = macro_path(args[0])
    path.unlink(missing_ok=True)
    answer(ok=True)


def cmd_rename(args):
    old, new = macro_path(args[0]), macro_path(args[1])
    if new.exists():
        fail(f"{args[1]} already exists")
    old.replace(new)
    answer(ok=True)


# ── Recording ─────────────────────────────────────────────────────────────────

class Recorder:
    """Turns InputDispatcher log lines into macro events."""

    def __init__(self, since_ns, keys):
        self.since = since_ns
        self.keys = keys
        self.events = []
        self.motion = None
        self.held = {}

    def add(self, time_ns, event):
        if not self.events:
            self.start = time_ns
        event["t"] = round((time_ns - self.start) / 1e6, 1)
        self.events.append(event)

    def line(self, text):
        match = MOTION_RE.search(text)
        if match:
            self.motion = match
            return
        match = POINTER_RE.search(text)
        if match and self.motion:
            self.pointer(self.motion, float(match.group(1)), float(match.group(2)))
            self.motion = None
            return
        match = KEY_RE.search(text)
        if match and self.keys:
            when, action, scan = int(match.group(1)), int(match.group(2), 16), int(match.group(3), 16)
            if when >= self.since and scan and action in (0, 1):
                self.add(when, {"k": "k", "c": scan, "d": 1 - action})

    def pointer(self, match, x, y):
        when, source = int(match.group(1)), int(match.group(2), 16)
        action, buttons = int(match.group(3), 16) & 0xff, int(match.group(4), 16)
        # Down, up, move, button press, button release. Hovering clicks nothing.
        if when < self.since or action not in (0, 1, 2, 11, 12):
            return
        kind = "t" if source & SOURCE_TOUCHSCREEN else "p"
        state = buttons if kind == "p" else int(action != 1)
        if kind == "p" and action in (2, 11, 12) and not buttons and not self.held.get("p"):
            return
        event = {"k": kind, "x": round(x), "y": round(y), "b": state}
        last = next((e for e in reversed(self.events) if e["k"] == kind), None)
        if last and all(last[f] == event[f] for f in "xyb"):
            return
        self.held[kind] = state
        self.add(when, event)

    def finish(self):
        # Stopped with something held: let go, or playback would leave it held.
        end = (self.events[-1]["t"] if self.events else 0) + 50
        for kind, state in self.held.items():
            if state:
                last = next(e for e in reversed(self.events) if e["k"] == kind)
                self.events.append({"k": kind, "x": last["x"], "y": last["y"], "b": 0, "t": end})


def worker_record(args):
    keep_keys = args[0] == "keys"
    target = adb_target()
    if adb_state(target) != "ok":
        write_state(mode="idle", message="Android is not answering on adb")
        return
    size, app = screen_size(target), foreground_app(target)
    name = next_name(app)
    since = time.clock_gettime_ns(time.CLOCK_MONOTONIC)
    # -T 1 leaves the backlog out; the timestamp check catches what -T lets through.
    log = subprocess.Popen(["adb", "-s", target, "logcat", "-T", "1", "-v", "raw", "-s", "InputDispatcher:D"],
                           stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    stopping = [False]

    def stop(*_):
        stopping[0] = True
        log.terminate()

    signal.signal(signal.SIGTERM, stop)
    write_state(mode="recording", pid=os.getpid(), name=name)
    recorder = Recorder(since, keep_keys)
    for text in log.stdout:
        recorder.line(text)
    log.wait()
    recorder.finish()
    if not stopping[0]:
        write_state(mode="idle", name=name, message="Recording stopped: Android went away")
    if not recorder.events:
        write_state(mode="idle", name=name, message="Nothing to save: no click reached Android")
        return
    MACROS.mkdir(parents=True, exist_ok=True)
    macro = {"version": 1, "app": app, "screen": size, "durationMs": recorder.events[-1]["t"] + 500,
             "events": recorder.events}
    path = MACROS / f"{name}.json"
    temp = path.with_suffix(".tmp")
    temp.write_text(json.dumps(macro, separators=(",", ":")))
    temp.replace(path)
    write_state(mode="idle", name=name, message=f"Saved {name}")


# ── Playback ──────────────────────────────────────────────────────────────────

def packet(*events):
    now = time.clock_gettime_ns(time.CLOCK_MONOTONIC)
    seconds, micros = now // 1_000_000_000, now % 1_000_000_000 // 1000
    return b"".join(struct.pack("<qqHHi", seconds, micros, *event) for event in events)


class Player:
    def __init__(self, target, macro, size):
        self.scale = (1.0, 1.0)
        saved = macro.get("screen") or size
        if saved[0] and saved[1] and size[0] and size[1]:
            self.scale = (size[0] / saved[0], size[1] / saved[1])
        self.size = size
        self.pipes = {}
        for kind in {event["k"] for event in macro["events"]}:
            path = f"/dev/input/wl_{PIPES[kind]}_events"
            self.pipes[kind] = subprocess.Popen(["adb", "-s", target, "exec-in", f"cat > {path}"],
                                                stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
                                                stderr=subprocess.DEVNULL, bufsize=0)
        self.buttons, self.pen, self.keys, self.at = 0, False, set(), None

    def send(self, kind, data):
        self.pipes[kind].stdin.write(data)

    def scaled(self, event):
        x, y = round(event["x"] * self.scale[0]), round(event["y"] * self.scale[1])
        if self.size[0] and self.size[1]:
            x, y = min(max(x, 0), self.size[0] - 1), min(max(y, 0), self.size[1] - 1)
        return x, y

    def event(self, event):
        kind = event["k"]
        if kind == "k":
            (self.keys.add if event["d"] else self.keys.discard)(event["c"])
            self.send("k", packet((EV_KEY, event["c"], event["d"]), (EV_SYN, 0, 0)))
        elif kind == "p":
            self.pointer(*self.scaled(event), event["b"])
        else:
            self.tablet(*self.scaled(event), event["b"])

    def pointer(self, x, y, buttons):
        # Android's cursor mapper takes the position from ABS but only reports a move
        # when REL says there was one: ABS alone turns a drag into a jump on release.
        dx, dy = (x - self.at[0], y - self.at[1]) if self.at else (0, 0)
        self.send("p", packet((EV_ABS, ABS_X, x), (EV_ABS, ABS_Y, y), (EV_REL, REL_X, dx), (EV_REL, REL_Y, dy),
                              (EV_SYN, 0, 0)))
        self.at = (x, y)
        changes = [(EV_KEY, code, int(bool(buttons & bit))) for bit, code in BUTTONS
                   if (buttons ^ self.buttons) & bit]
        if changes:
            self.send("p", packet(*changes, (EV_SYN, 0, 0)))
        self.buttons = buttons

    def tablet(self, x, y, down):
        where = [(EV_ABS, ABS_X, x), (EV_ABS, ABS_Y, y)]
        if down and not self.pen:
            self.send("t", packet((EV_KEY, BTN_TOOL_PEN, 1), *where, (EV_ABS, ABS_PRESSURE, 200),
                                  (EV_KEY, BTN_TOUCH, 1), (EV_SYN, 0, 0)))
        elif down:
            self.send("t", packet(*where, (EV_SYN, 0, 0)))
        elif self.pen:
            self.send("t", packet((EV_KEY, BTN_TOUCH, 0), (EV_ABS, ABS_PRESSURE, 0), (EV_SYN, 0, 0),
                                  (EV_KEY, BTN_TOOL_PEN, 0), (EV_SYN, 0, 0)))
        self.pen = bool(down)
        self.at = (x, y)

    def release(self):
        """Let go of whatever a stop caught held, so Android is not left pressing."""
        try:
            if self.buttons and "p" in self.pipes:
                self.send("p", packet(*[(EV_KEY, code, 0) for bit, code in BUTTONS if self.buttons & bit],
                                      (EV_SYN, 0, 0)))
            if self.pen:
                self.tablet(*self.at, 0)
            for code in self.keys:
                self.send("k", packet((EV_KEY, code, 0), (EV_SYN, 0, 0)))
        except OSError:
            pass

    def close(self):
        for pipe in self.pipes.values():
            try:
                pipe.stdin.close()
            except OSError:
                pass
            try:
                pipe.wait(timeout=3)
            except subprocess.TimeoutExpired:
                pipe.kill()


def worker_play(args):
    name, loops, speed = args[0], int(args[1]), float(args[2])
    target = adb_target()
    if adb_state(target) != "ok":
        write_state(mode="idle", message="Android is not answering on adb")
        return
    macro = json.loads(macro_path(name).read_text())
    player = Player(target, macro, screen_size(target))
    stopping = [False]
    signal.signal(signal.SIGTERM, lambda *_: stopping.__setitem__(0, True))
    # Writing to a closed adb stream is an error to report, not a reason to die mid-press.
    signal.signal(signal.SIGPIPE, signal.SIG_IGN)
    message = f"Finished {name}"
    loop = 0
    try:
        while not stopping[0] and (loops == 0 or loop < loops):
            loop += 1
            write_state(mode="playing", pid=os.getpid(), name=name, loop=loop, loops=loops)
            start = time.monotonic()
            for event in [*macro["events"], {"k": "", "t": macro["durationMs"]}]:
                due = start + event["t"] / 1000 / speed
                while not stopping[0] and (left := due - time.monotonic()) > 0:
                    time.sleep(min(left, 0.05))
                if stopping[0]:
                    break
                if event["k"]:
                    player.event(event)
        if stopping[0]:
            message = f"Stopped {name}"
    except OSError:
        message = "Playback stopped: Android went away"
    player.release()
    player.close()
    write_state(mode="idle", name=name, message=message)


COMMANDS = {"status": cmd_status, "setup": cmd_setup, "record": cmd_record, "play": cmd_play, "stop": cmd_stop,
            "delete": cmd_delete, "rename": cmd_rename, "_record": worker_record, "_play": worker_play}

if __name__ == "__main__":
    command = sys.argv[1] if len(sys.argv) > 1 else ""
    if command not in COMMANDS:
        fail("usage: andromarchy-macro.py status|setup|record [--keys]|play <name> <loops> <speed>|stop|"
             "delete <name>|rename <old> <new>")
    COMMANDS[command](sys.argv[2:])
