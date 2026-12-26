#!/usr/bin/env python3
"""Drive the installed program on a terminal: browse, rescan and quit.

interactive.py [walk]
    With `walk`, quit while inodes and dentries are walked, in the first scan
    and in a rescan. The walk has to be long enough to be seen.
interactive.py processes
    Stop real scans while the collector is reading a fixture process’s maps.
interactive.py says [--never PATTERN]... SENTENCE... -- COMMAND...
    Run COMMAND, which is ncmu, and require each sentence on the scan screen,
    and after the scan in the title row or the footer. No screen may match a
    PATTERN."""

import ctypes
import fcntl
import mmap
import os
from pathlib import Path
import pty
import re
import select
import signal
import subprocess
import sys
import tempfile
import termios
import time
from contextlib import contextmanager

sys.path.append(str(Path(__file__).resolve().parents[3]))

from check import judge_screens

TIMEOUT = 120
# What the title row ends with while a scan runs.
INDICATOR = re.compile(r"\d+%( [\w ]+)?$")


def launch(command=("ncmu",), width=100, *, controlling=False):
    from pty_smoke import Terminal, set_size

    master, slave = pty.openpty()
    set_size(slave, width, 30)
    attributes = termios.tcgetattr(slave)

    def claim_terminal():
        fcntl.ioctl(0, termios.TIOCSCTTY, 0)

    process = subprocess.Popen(
        list(command), stdin=slave, stdout=slave, stderr=slave,
        start_new_session=controlling, preexec_fn=claim_terminal if controlling else None,
        env={**os.environ, "TERM": "xterm-256color", "LC_ALL": "C.UTF-8", "NCMU_TEST_FRAME_MARKER": "1"})
    os.close(slave)
    terminal = Terminal(master, process)
    terminal.attributes = attributes
    terminal.screen.resize(lines=30, columns=width)
    return terminal


def until(terminal, condition):
    while not condition():
        terminal.frame(TIMEOUT)


def scanning(screen):
    return INDICATOR.search(screen.display[0].rstrip()) is not None


def snapshot(screen):
    assert not any("Rescan failed:" in line for line in screen.display), screen.display
    title = screen.display[0].rstrip()
    _, _, captured = title.partition(" · Snapshot ")
    assert captured and any("SHARE OF VIEW" in line for line in screen.display), screen.display
    return captured


def completed(terminal, previous=None):
    screen = terminal.screen
    until(terminal, lambda: not scanning(screen) and
          any("SHARE OF VIEW" in line for line in screen.display))
    current = snapshot(screen)
    assert previous is None or current != previous, ("The old scan is still displayed", current)
    return current


def hold_more():
    """Start the fixture `later`, and wait until it holds its memory."""
    facts = Path("/run/fixtures/later.json")
    subprocess.run(["systemd-run", "--unit=fix-later", "python3", "-B",
                    str(Path(__file__).with_name("fixtures.py")), "later", str(facts)], check=True)
    deadline = time.monotonic() + TIMEOUT
    while not facts.exists():
        assert time.monotonic() < deadline
        time.sleep(0.1)


def quit_walking(walk_seconds, command):
    """Work remained at the last frame, and quitting did not wait for it."""
    def count(terminal):
        match = re.fullmatch(r"([\d,]+) of ([\d,]+)", terminal.count)
        if terminal.phase == "Kernel objects" and match:
            return tuple(int(value.replace(",", "")) for value in match.groups())
        return None

    def quit(terminal, scan):
        until(terminal, lambda: count(terminal) is not None)
        process = terminal.process
        assert Path(f"/proc/{process.pid}/exe").resolve().name == "ncmu"
        process.send_signal(signal.SIGSTOP)
        try:
            # The stop is reported only when the thread group has stopped.
            _, status = os.waitpid(process.pid, os.WUNTRACED)
            assert os.WIFSTOPPED(status), status
            while select.select([terminal.master], [], [], 0)[0]:
                terminal.pending += terminal.read(time.monotonic() + TIMEOUT)
            while terminal.consume_frame():
                pass
            last = count(terminal)
            assert last is not None and last[0] < last[1], (scan, last)
            done, total = last
            remaining = total - done
            estimate = walk_seconds * remaining / total
            # The last count can be one 100 ms redraw interval old.
            assert estimate >= 1, (f"{scan}: too little work remained to estimate quit latency",
                                   estimate, remaining)
            offset = len(terminal.output)
            os.write(terminal.master, b"q")
            before = time.monotonic()
        finally:
            process.send_signal(signal.SIGCONT)

        finished(terminal)
        elapsed = time.monotonic() - before
        for frame in terminal.markers.finditer(terminal.output[offset:]):
            assert bytes.fromhex(frame[2].decode()) == b"Kernel objects", frame[0]
            match = re.fullmatch(rb"([\d,]+) of ([\d,]+)", bytes.fromhex(frame[3].decode()))
            assert match and int(match[1].replace(b",", b"")) < int(match[2].replace(b",", b"")), frame[0]
        print(f"{scan}: {remaining:,} objects remained at the last count,"
              f" estimated {estimate:.3f} s of work; quit took {elapsed:.3f} s")
        assert elapsed < min(2, estimate / 3), (scan, elapsed, estimate)

    terminal = launch(command)
    terminal.frame(TIMEOUT)
    quit(terminal, "the first scan")
    assert b"SHARE OF VIEW" not in terminal.output, terminal.output[-4096:]

    terminal = launch(command)
    screen = terminal.screen
    completed(terminal)
    terminal.key(b"r")
    quit(terminal, "a rescan")


# A quota stretches the real reads and leaves the harness and fixture unthrottled.
PROCESS_SCAN = ("systemd-run", "--scope", "-q", "-p", "CPUQuota=3%", "--", "ncmu")
STOP_TIMEOUT = 1  # Same worst-case exit bound as the scripted PTY test.


def maps_fixture():
    """32,768 file-backed VMAs, backed by an untouched 128 MiB sparse file."""
    assert os.geteuid() != 0
    count, page = 32768, os.sysconf("SC_PAGE_SIZE")
    libc = ctypes.CDLL(None, use_errno=True)
    protect = libc.mprotect
    protect.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int]
    with tempfile.TemporaryDirectory() as directory:
        # Leave room for browsing and scheduling delays before the freeze.
        path = Path(directory).joinpath(*(["m" * 200] * 8), "maps-fixture")
        path.parent.mkdir(parents=True)
        with path.open("w+b") as file:
            file.truncate(count * page)
            with mmap.mmap(file.fileno(), count * page) as area:
                address = ctypes.addressof(ctypes.c_char.from_buffer(area))
                for index in range(0, count, 2):
                    assert protect(address + index * page, page, mmap.PROT_READ) == 0, ctypes.get_errno()
                print(os.getpid(), flush=True)
                sys.stdin.read()


def maps_position(proc, fd, maps):
    try:
        if os.readlink(proc / "fd" / fd) == maps:
            return int((proc / "fdinfo" / fd).read_text().splitlines()[0].split()[1])
    except FileNotFoundError:  # The worker may close the descriptor between probes.
        return None


def reading_maps(process, maps, shown):
    """Wait for two growing positions in the same open maps descriptor."""
    proc = Path(f"/proc/{process.pid}")
    previous = {}
    observed = None
    deadline = time.monotonic() + TIMEOUT
    while time.monotonic() < deadline:
        assert process.poll() is None, process.returncode
        visible = shown()
        current = {}
        for fd in (proc / "fd").iterdir():
            position = maps_position(proc, fd.name, maps)
            if position is None:
                continue
            current[fd.name] = position
            # Only the deferred pass keeps reading beyond the ordinary limit.
            if 4 * 1024**2 < previous.get(fd.name, 0) < position:
                observed = (fd.name, previous[fd.name], position)
                if visible:
                    return observed
        previous = current
        time.sleep(0.01)
    assert observed is None, ("Processes phase was not visible during advancing maps reads", observed)
    raise AssertionError(f"Did not observe {maps} advancing")


@contextmanager
def frozen_maps(process, maps, length, observation):
    proc = Path(f"/proc/{process.pid}")
    _, _, group = (proc / "cgroup").read_text().strip().split(":", 2)
    assert group.endswith(".scope"), group
    scope = Path("/sys/fs/cgroup") / group.lstrip("/")
    freeze = scope / "cgroup.freeze"
    freeze.write_text("1")
    try:
        deadline = time.monotonic() + TIMEOUT
        while "frozen 1" not in (scope / "cgroup.events").read_text().splitlines():
            assert time.monotonic() < deadline, scope
            time.sleep(0.001)
        fd, _, last = observation
        position = maps_position(proc, fd, maps)
        assert position is not None and last <= position and 2 * position < length, (
            maps, observation, position, length)
        yield position, scope
    finally:
        freeze.write_text("0")


def drain_frames(terminal, deadline, check, *, exiting=False):
    while True:
        while terminal.consume_frame():
            check()
        if not exiting and not select.select([terminal.master], [], [], 0)[0]:
            return True
        chunk = terminal.read(deadline)
        if not chunk:
            return False
        terminal.pending += chunk


def process_rchar(process):
    with open(f"/proc/{process.pid}/io") as stream:
        key, value = stream.readline().split()
    assert key == "rchar:", key
    return int(value)


def stopped_process(process, start, before, terminal=None, check_frame=None):
    deadline = start + STOP_TIMEOUT
    pidfd = os.pidfd_open(process.pid)
    try:
        watched = [pidfd]
        if terminal is not None:
            watched.append(terminal.master)
        while True:
            ready, _, _ = select.select(watched, [], [], max(0, deadline - time.monotonic()))
            assert ready, "Scanning process did not exit"
            if pidfd in ready:
                elapsed = time.monotonic() - start
                break
            if not drain_frames(terminal, deadline, check_frame):
                watched.remove(terminal.master)
        read = process_rchar(process) - before
        # Allow reads while the foreground handles the stop. This is about
        # twice the largest healthy sample (1,957,385 bytes), while the
        # halfway check leaves at least 28 MB of maps text unread.
        limit = 4 * 1024 * 1024
        assert 0 <= read <= limit, ("bytes read while stopping", read, limit)
        assert elapsed <= STOP_TIMEOUT, ("scanning process exited late", elapsed)
        return process.wait(), elapsed, read
    finally:
        os.close(pidfd)


def stop_browser(maps, length, rescanning, key, sig):
    terminal = launch(PROCESS_SCAN, width=140, controlling=True)
    process, screen = terminal.process, terminal.screen
    from pty_smoke import name_text

    action = "q" if sig is None else "Ctrl-C" if key else sig.name
    label = f"{'rescan' if rescanning else 'first scan'} {action}"

    in_processes = False

    def check_frame():
        nonlocal in_processes
        title = screen.display[0].rstrip()
        if rescanning:
            indicator = re.search(r"\d+% Processes$", title)
        else:
            indicator = any(line.lstrip().startswith("▸ Processes ") for line in screen.display)
        if in_processes or terminal.phase == "Processes":
            assert indicator, (label, terminal.frames, screen.display)
            if rescanning:
                captured = snapshot(screen).split("  ", 1)[0]
                assert captured == previous, (label, terminal.frames, screen.display)
            else:
                assert not any("SHARE OF VIEW" in line for line in screen.display), screen.display
            in_processes = True

    def phase_visible():
        drain_frames(terminal, time.monotonic() + TIMEOUT, check_frame)
        return in_processes

    def browse(key, condition):
        os.write(terminal.master, key)
        while True:
            terminal.frame(TIMEOUT)
            check_frame()
            if condition():
                return

    try:
        if rescanning:
            previous = completed(terminal)
            os.write(terminal.master, b"r")
            # Browse as soon as the Processes phase is visible, while the
            # deferred maps read still has enough work left for the stop test.
            while not in_processes:
                terminal.frame(TIMEOUT)
                check_frame()
            before = screen.display[3]
            browse(b"j", lambda: screen.display[3] != before)
            name_column = screen.display[6].index("NAME")
            [row] = [line for line in screen.display[8:-6] if line[name_column - 13] == "▏"]
            selected = name_text(row[name_column:].lstrip(" ├─└▸▾"))
            previous_root = name_text(screen.display[8][name_column - 1:].strip(" ▸▾"))
            browse(b"\r", lambda: name_text(screen.display[8][name_column - 1:].strip(" ▸▾")) == selected)
            print(f"{label}: selected and opened {selected!r}", flush=True)
            if key == b"q":
                # In a nested view q goes back. At the top it exits.
                browse(b"\x7f", lambda: name_text(screen.display[8][name_column - 1:].strip(" ▸▾")) == previous_root)

        positions = reading_maps(process, maps, phase_visible)
        with frozen_maps(process, maps, length, positions) as (position, scope):
            phase_visible()
            assert termios.tcgetattr(terminal.master) != terminal.attributes
            before = process_rchar(process)
            if key is not None:
                os.write(terminal.master, key)
            else:
                process.send_signal(sig)
            (scope / "cpu.max").write_text("max 100000")
            start = time.monotonic()
        deadline = start + STOP_TIMEOUT
        status, elapsed, read = stopped_process(process, start, before, terminal, check_frame)
        drain_frames(terminal, deadline, check_frame, exiting=True)
        assert status == (-sig if sig else 0), (label, status)
        assert termios.tcgetattr(terminal.master) == terminal.attributes
        entered = terminal.output.rfind(b"\x1b[?1049h")
        assert entered >= 0 and terminal.output.rfind(b"\x1b[?1049l") > entered
        if rescanning:
            assert f" · Snapshot {previous}" in screen.display[0], screen.display
            assert any("SHARE OF VIEW" in line for line in screen.display), screen.display
        else:
            assert b"SHARE OF VIEW" not in terminal.output, screen.display
        print(f"{label}: maps {positions}, frozen at {position}/{length}, Processes visible, "
              f"read {read} more bytes, exited in {elapsed:.3f} s "
              f"with status {status}, PTY restored"
              + (f", last frame retains snapshot {previous}" if rescanning else ""), flush=True)
    finally:
        if process.poll() is None:
            process.kill()
            process.wait(timeout=TIMEOUT)
        terminal.close()


def stop_save(maps, length, sig):
    with tempfile.TemporaryDirectory() as directory, tempfile.TemporaryFile() as log:
        output = Path(directory) / "snapshot.json.gz"
        with subprocess.Popen([*PROCESS_SCAN, "-o", str(output)], stdout=log, stderr=log,
                              env={**os.environ, "TMPDIR": directory}) as process:
            try:
                positions = reading_maps(process, maps, lambda: True)
                with frozen_maps(process, maps, length, positions) as (position, scope):
                    assert output.is_file(), output
                    before = process_rchar(process)
                    process.send_signal(sig)
                    (scope / "cpu.max").write_text("max 100000")
                    start = time.monotonic()
                status, elapsed, read = stopped_process(process, start, before)
                assert status == -sig, (sig, status)
                assert not list(Path(directory).iterdir()), list(Path(directory).iterdir())
                print(f"-o {sig.name}: maps {positions}, frozen at {position}/{length}, "
                      f"read {read} more bytes, exited in {elapsed:.3f} s with status {status}, "
                      "output directory empty", flush=True)
            finally:
                if process.poll() is None:
                    process.kill()


def stop_process_scans():
    command = ["runuser", "-u", "scanner", "--", sys.executable, "-B", __file__, "maps-fixture"]
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as fixture:
        try:
            assert select.select([fixture.stdout], [], [], TIMEOUT)[0], "Maps fixture did not become ready"
            pid = int(fixture.stdout.readline())
            maps = f"/proc/{pid}/maps"
            length = len(Path(maps).read_bytes())
            print(f"Unprivileged maps fixture PID {pid}, maps length {length}", flush=True)
            for rescanning in (False, True):
                for key, sig in ((b"q", None), (b"\x03", signal.SIGINT), (None, signal.SIGTERM)):
                    stop_browser(maps, length, rescanning, key, sig)
            for sig in (signal.SIGINT, signal.SIGTERM):
                stop_save(maps, length, sig)
        finally:
            fixture.stdin.close()
            assert fixture.wait(timeout=TIMEOUT) == 0


def says(arguments):
    split = arguments.index("--")
    sentences, command = arguments[:split], arguments[split + 1:]
    never = []
    while sentences[:1] == ["--never"]:
        never.append(sentences[1])
        sentences = sentences[2:]
    # Wide enough for the footer, which is one line, to hold them all.
    terminal = launch(command, width=600)
    screen = terminal.screen
    scans = []
    while True:
        terminal.frame(TIMEOUT)
        if any("SHARE OF VIEW" in line for line in screen.display):
            break
        assert "Scanning this system" in screen.display[0], screen.display
        scans.append(list(screen.display))
    completed(terminal)
    title, footer = screen.display[0], screen.display[-2]
    judge_screens(scans, title, footer, sentences, never)
    for sentence in sentences:
        print(f"ok on the scan screen and in the {'title' if sentence in title else 'footer'}: {sentence}")
    os.write(terminal.master, b"q")
    finished(terminal)


def main():
    if sys.argv[1:] == ["processes"]:
        stop_process_scans()
        return
    if sys.argv[1:] == ["maps-fixture"]:
        maps_fixture()
        return
    if sys.argv[1:2] == ["says"]:
        says(sys.argv[2:])
        return
    if sys.argv[1:2] == ["walk"]:
        quit_walking(float(sys.argv[2]), sys.argv[3:])
        return
    if sys.argv[1:2] in (["trace"], ["browse"]):
        tracing = sys.argv[1] == "trace"
        command = sys.argv[3:] if tracing else sys.argv[2:]
        terminal = launch(command)
        screen = terminal.screen
        previous = completed(terminal)
        if tracing:
            print(Path(sys.argv[2]).stat().st_size)
            terminal.key(b"r")
            until(terminal, lambda: scanning(screen))
            completed(terminal, previous)
        os.write(terminal.master, b"q")
        finished(terminal)
        return
    terminal = launch()
    screen = terminal.screen
    terminal.frame(TIMEOUT)
    assert "Scanning this system" in screen.display[0], screen.display[0]
    previous = completed(terminal)
    terminal.key(b"3")
    terminal.key(b"j")

    def view():
        selected = [line[47:] for line in screen.display[8:-6] if line[47] == "▏"]
        assert "›by unit›" in screen.display[3] and len(selected) == 1, screen.display
        # The path and the name, without the figures that a new scan changes.
        return screen.display[3].rsplit(maxsplit=2)[0], selected[0][10:].strip()

    def listed(name):
        return any(name in line[57:] for line in screen.display[8:-6])

    before = view()
    assert not listed("fix-later"), screen.display
    hold_more()
    terminal.key(b"r")
    until(terminal, lambda: scanning(screen))
    completed(terminal, previous)
    after = view()
    assert before == after, (before, after)
    # A failed rescan keeps the view too; only a new result has the new service.
    assert listed("fix-later"), screen.display
    assert b"SHARE OF VIEW" in terminal.output
    print("browser reached; rescan kept the view and shows the new service", before)
    # Both keys are read before the scan that r starts can end.
    os.write(terminal.master, b"rq")
    finished(terminal)
    print("q during a rescan ended the program")

    terminal = launch()
    terminal.frame(TIMEOUT)
    assert "Scanning this system" in terminal.screen.display[0]
    os.write(terminal.master, b"q")
    finished(terminal)
    # Had q waited for the scan, its result would have been shown.
    assert b"SHARE OF VIEW" not in terminal.output, terminal.output[-4096:]
    print("q during the first scan ended the program")


def finished(terminal):
    """Read what is left of the output; the program has to succeed."""
    while terminal.read(time.monotonic() + TIMEOUT):
        pass
    status = terminal.process.wait(timeout=TIMEOUT)
    assert status == 0, (status, terminal.output[-4096:])
    terminal.close()


if __name__ == "__main__":
    main()
