"""Measure how long keys wait in the browser while ncmu-hostbench rescans.

pty_latency.py BINARY [--rescans=N] [--interval=SECONDS] [--keys=KEYS]
    [--gcopt=OPTIONS] [--timeout=SECONDS] [--setup=KEYS]

Keys arrive at a fixed rate whatever the browser does, as from a held key. The
time of each is from writing it to the terminal to the end of the drawing that
follows it. Setup keys are checked for a drawing before rescans start.
A control thread that only sleeps shows how late this host runs one.
Peak RSS is the process peak so far, sampled at each completed draw.
"""

import argparse
import errno
import collections
import fcntl
from math import isfinite
import os
import pty
import select
import struct
import subprocess
import tempfile
import termios
import threading
import time


def control(stop, late):
    """A process that does nothing but wake up shows the delays of the host."""
    while not stop.is_set():
        wanted = time.monotonic() + 0.005
        time.sleep(0.005)
        late.append(time.monotonic() - wanted)


def read_events(path):
    with open(path) as stream:
        for line in stream:
            name, *numbers = line.split()
            if name in ("wake", "key", "drawn", "stop", "resume"):
                yield name, *(int(number) / 1e6 for number in numbers)


def phase_intervals(log, scans):
    """Report boundaries through the frame which first shows each scan."""
    reports = iter(phases(log))
    for start, taken, complete, _ in scans:
        yield start, "Idle"
        for name, end in reports:
            yield end, name
            if name == "Arrange":
                break
        yield taken, "Finish scan"
        yield complete, "Switch"


def phases(path):
    """(name, end in ms) of each phase, and the title of the scan it begins."""
    with open(path) as stream:
        for line in stream:
            if "|" in line and not line.startswith("MiB"):
                yield line[:22].strip(), float(line.split()[-1])


def percentile(values, share):
    values = sorted(values)
    return values[min(len(values) - 1, int(len(values) * share))]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("binary")
    parser.add_argument("--rescans", type=int, default=6)
    parser.add_argument("--interval", type=float, default=0.03)
    parser.add_argument("--keys", default="jaj\tka c")
    parser.add_argument("--gcopt", help="options of druntime's GC, instead of ncmu's")
    parser.add_argument("--setup", default="", help="keys to set the view before the first rescan")
    parser.add_argument("--timeout", type=float, default=60, help="seconds allowed without a new phase log line")
    options = parser.parse_args()
    if not options.keys or not options.keys.isascii() or not options.setup.isascii():
        parser.error("keys and setup must be ASCII, and keys must be nonempty")
    if "r" in options.keys or "r" in options.setup:
        parser.error("r is reserved for the driver and cannot appear in --keys or --setup")
    if options.rescans <= 0:
        parser.error("rescans must be positive")
    if not all(isfinite(value) and value > 0 for value in (options.interval, options.timeout)):
        parser.error("interval and timeout must be finite and positive")

    with tempfile.TemporaryDirectory() as directory:
        events, log = directory + "/events", directory + "/phases"
        master, slave = pty.openpty()
        try:
            try:
                os.set_blocking(master, False)
                fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 50, 160, 0, 0))
                process = subprocess.Popen([options.binary, "--browse",
                    *([f"--DRT-gcopt={options.gcopt}"] if options.gcopt else [])],
                    stdin=slave, stdout=slave, stderr=slave, close_fds=True,
                    env={**os.environ, "TERM": "xterm-256color",
                         "NCMU_BENCH_LOG": log, "NCMU_BENCH_EVENTS": events})
            finally:
                os.close(slave)
            try:
                measure(options, master, process, events, log)
            finally:
                process.kill()
                process.wait(timeout=2)
        finally:
            os.close(master)


def measure(options, master, process, events, log):
    late, stop = [], threading.Event()
    thread = threading.Thread(target=control, args=(stop, late), daemon=True)
    load_start = os.getloadavg()[0]
    try:
        pressed, after, scans = drive(options, master, process, events, log, thread)
    finally:
        stop.set()
        if thread.ident is not None:
            thread.join(timeout=1)
        print(f"load {load_start:.1f} at start, {os.getloadavg()[0]:.1f} at end")
        if late:
            late = [value * 1e3 for value in late]
            print(f"control thread: woken late by {percentile(late, .5):.1f} ms, "
                  f"p99.9 {percentile(late, .999):.1f}, max {max(late):.1f}")

    intervals = list(phase_intervals(log, scans))

    def phase(moment):
        return next((name for end, name in intervals if moment <= end), "Idle")

    seen = list(read_events(events))
    stops, begun = [], None
    for name, moment, *_ in seen:
        if name == "stop":
            begun = moment
        elif name == "resume" and begun is not None:
            stops.append((begun, moment))

    def stopped(start, end):
        return sum(max(0, min(end, b) - max(start, a)) for a, b in stops)

    # Keys and drawings of the browser's thread, in order.
    waiting, waits, frames = [], [], []
    wake = None
    keys = iter(pressed)
    for name, moment, ran, delayed in (event for event in seen if event[0] in
            ("wake", "key", "drawn")):
        if name == "wake":
            # ncurses polls too, for each key after the first.
            wake = wake or (moment, ran, delayed)
        elif name == "key":
            waiting.append(next(keys))
        elif wake is not None:
            frames.append((wake[0], moment, moment - wake[0], ran - wake[1], delayed - wake[2],
                stopped(wake[0], moment)))
            for start in waiting:
                waits.append((start, moment, moment - start, stopped(start, moment)))
            waiting = []
            wake = None
    if len(waits) != len(pressed):
        raise RuntimeError(f"{len(pressed)} keys, {len(waits)} drawn")

    waits = waits[len(options.setup):]
    rescan_start = pressed[len(options.setup)]
    by_phase = collections.OrderedDict()
    for wait in waits:
        by_phase.setdefault(phase(wait[0]), []).append(wait)
    print(f"{len(waits)} keys in {options.rescans} rescans")
    print(f"{'ms per key':22} {'keys':>5} {'median':>7} {'p99':>7} {'p99.9':>7} {'max':>7}"
          f" {'stopped in max':>15}")
    for name, group in [*by_phase.items(), ("All", waits)]:
        values = [wait[2] for wait in group]
        worst = max(group, key=lambda wait: wait[2])
        print(f"{name:22} {len(values):5} {percentile(values, .5):7.1f} "
              f"{percentile(values, .99):7.1f} {percentile(values, .999):7.1f} "
              f"{worst[2]:7.1f} {worst[3]:15.1f}")
    lengths = [end - start for start, end in stops if start >= rescan_start]
    print(f"{len(lengths)} stops for collections, longest {max(lengths, default=0):.1f} ms")
    print("longest from waking to drawn: phase, wall, own CPU, waiting for a processor, stopped")
    for start, _, wall, ran, delayed, halted in sorted(
            (frame for frame in frames if frame[0] >= rescan_start),
            key=lambda frame: -frame[2])[:6]:
        print(f"  {phase(start):22} {wall:7.1f} {ran:7.1f} {delayed:7.1f} {halted:7.1f}")
    print("Process peak RSS so far at each completed draw (MiB):",
          *(f"{scan[3] / 1024:.1f}" for scan in scans))
    print("MiB held after the first scan and a second of keys after each rescan:",
        *(f"{value:.0f}" for value in after))


def new_lines(path, offset):
    """Read only complete lines appended to a regular benchmark log."""
    try:
        with open(path, "rb") as stream:
            stream.seek(offset)
            data = stream.read()
    except FileNotFoundError:
        return [], offset
    lines = data.split(b"\n")[:-1]
    return lines, offset + sum(len(line) + 1 for line in lines)


def drive(options, master, process, events, log, thread):
    scans = []
    output = b""
    event_offset = phase_offset = 0
    phase_deadline = time.monotonic() + options.timeout

    def observe():
        nonlocal event_offset, phase_offset, phase_deadline, start, taken
        reports, phase_offset = new_lines(log, phase_offset)
        if reports:
            phase_deadline = time.monotonic() + options.timeout
        records, event_offset = new_lines(events, event_offset)
        for record in records:
            name, ns, *fields = record.split()
            if name == b"scan-failed":
                reason = bytes.fromhex(b"".join(fields).decode()).decode(errors="replace")
                raise RuntimeError(f"Scan failed while waiting for {description}: {reason}")
            if name == b"scan-start":
                start = int(ns) / 1e6
                taken = None
            elif name == b"scan-taken":
                taken = int(ns) / 1e6
            elif name == b"scan-complete":
                if start is None or taken is None:
                    raise RuntimeError("Scan completion without a start and result hand-over")
                scans.append((start, taken, int(ns) / 1e6, int(fields[0])))
                start = taken = None
        if len(scans) < target and time.monotonic() >= phase_deadline:
            raise RuntimeError(f"No phase progress while waiting for {description}")

    def pump(until, key=None):
        """Drain output and optionally send one key without blocking on the PTY."""
        nonlocal output
        while True:
            observe()
            now = time.monotonic()
            if key is not None:
                try:
                    sent = os.write(master, key)
                except BlockingIOError:
                    pass
                except OSError as error:
                    if error.errno != errno.EIO:
                        raise
                    ended(until)
                else:
                    if sent != len(key):
                        raise RuntimeError("Incomplete terminal key write")
                    return now * 1e3
            if now >= until:
                if key is not None:
                    raise RuntimeError(f"Browser did not read input while waiting for {description}")
                return
            limit = min(until, now + 0.05)
            if len(scans) < target:
                limit = min(limit, phase_deadline)
            ready, _, _ = select.select([master], [master] if key is not None else [], [],
                                        max(0, limit - now))
            if ready:
                try:
                    chunk = os.read(master, 1 << 16)
                except BlockingIOError:
                    continue
                except OSError as error:
                    if error.errno != errno.EIO:
                        raise
                    chunk = b""
                if not chunk:
                    ended(until)
                output = (output + chunk)[-4096:]

    def ended(until):
        observe()
        try:
            status = process.wait(timeout=max(0, min(0.1, until - time.monotonic())))
        except subprocess.TimeoutExpired:
            raise RuntimeError("The browser closed its terminal") from None
        raise RuntimeError(f"The browser ended ({status}): {output.decode(errors='replace')}")

    def held():
        """What the browser holds now, in MiB."""
        with open(f"/proc/{process.pid}/status") as stream:
            return next(int(line.split()[1]) / 1024 for line in stream if line.startswith("VmRSS"))

    description, target = "the first scan", 1
    start = taken = None
    thread.start()
    while len(scans) < target:
        pump(time.monotonic() + 0.05)
    pump(scans[-1][2] / 1e3 + 1.5)
    after = [held()]
    pressed = []
    at = 0

    def press(key):
        pressed.append(pump(time.monotonic() + options.timeout, key.encode()))

    for key in options.setup:
        press(key)
        pump(time.monotonic() + options.interval)
    if options.setup:
        # Keep a slow setup frame or its collection out of the first rescan.
        deadline = time.monotonic() + options.timeout
        while True:
            keys = drawn = 0
            records, _ = new_lines(events, 0)
            for record in records:
                name = record.split(maxsplit=1)[0]
                if name == b"key":
                    keys += 1
                elif name == b"drawn":
                    drawn = keys
            if drawn == len(options.setup):
                break
            if time.monotonic() >= deadline:
                raise RuntimeError(f"{len(options.setup)} setup keys, {drawn} drawn")
            pump(min(deadline, time.monotonic() + 0.05))
    due = time.monotonic()
    for scan in range(options.rescans):
        description, target = f"rescan {scan + 1}", scan + 2
        phase_deadline = time.monotonic() + options.timeout
        press("r")
        while len(scans) < target or time.monotonic() < scans[-1][2] / 1e3 + 1:
            due += options.interval
            pump(due)
            press(options.keys[at % len(options.keys)])
            at += 1
        after.append(held())
    pump(time.monotonic() + 1.5)
    return pressed, after, scans


main()
