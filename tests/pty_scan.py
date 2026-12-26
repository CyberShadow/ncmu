"""Exercise the interactive scan UI with the scripted collector."""

import copy
import difflib
import fcntl
import gzip
import json
import os
import pty
import re
import resource
import select
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import termios
import time
from contextlib import contextmanager
from pathlib import Path

from pty_smoke import END, HOME, ByteStream, Screen, Terminal, name_text, set_size


# Liveness only: the host may be heavily loaded.
WAIT = 30
QUIT_BEST = 0.1
QUIT_WORST = 1
DOWN = b"\x1bOB"
HEADLINE = "Limited view: run with sudo for files and all processes"
PHASES = ("Processes", "System and services", "Memory pages", "Cached files", "Kernel objects")
TERMINATION_SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
WORKER_LOCATION = rb"@\S*scripted-collector\.d\(\d+\): "
WORKER_FAILURES = {
    "assert": rb"core\.exception\.AssertError" + WORKER_LOCATION + rb"the worker check is broken",
    "index": rb"core\.exception\.ArrayIndexError" + WORKER_LOCATION + rb"index \[5\] is out of bounds",
}


RESIZE_MARKER = re.compile(rb"\x1b]2;ncmu-size:(\d+),(\d+)\x07")


class ScanStream(ByteStream):
    def feed(self, data):
        # Apply the dimensions at the resize event, before decoding its frame.
        start = 0
        for match in RESIZE_MARKER.finditer(data):
            super().feed(data[start:match.start()])
            self.listener.resize(lines=int(match[2]), columns=int(match[1]))
            start = match.end()
        super().feed(data[start:])


class Scan(Terminal):
    """The binary on its own pty, with the pipes that script its collector."""

    def __init__(self, master, slave, attributes, process, control, report, block_write):
        super().__init__(master, process)
        self.stream = ScanStream(self.screen)
        self.slave = slave
        self.attributes = attributes
        self.control = control
        self.report = report
        self.block_write = block_write
        self.reported = bytearray()
        self.pidfd = os.pidfd_open(process.pid)
        self.percentages = []

    def frame(self, timeout=WAIT):
        super().frame(timeout)
        if "Scanning this system" in self.screen.display[0]:
            self.percentages.append(int(re.search(r"(\d+)%", self.screen.display[2])[1]))

    def resync_frame(self, timeout=WAIT):
        """Synchronize on a fresh frame after Ctrl-Z may have flushed unread output."""
        deadline = time.monotonic() + timeout
        while True:
            marker = self.markers.search(self.pending)
            if marker is not None:
                number = int(marker[1])
                assert number > self.frames, (number, self.frames, marker[0])
                self.phase, self.count = (bytes.fromhex(part.decode()).decode(errors="replace")
                                          for part in marker.groups()[1:])
                self.stream.feed(self.pending[:marker.start()])
                self.pending = self.pending[marker.end():]
                self.frames = number
                if "Scanning this system" in self.screen.display[0]:
                    self.percentages.append(int(re.search(r"(\d+)%", self.screen.display[2])[1]))
                return
            chunk = self.read(deadline)
            assert chunk, f"Terminal closed after frame {self.frames}: {self.output[-4096:]!r}"
            self.pending += chunk

    def until(self, condition, timeout=WAIT):
        deadline = time.monotonic() + timeout
        while not condition():
            self.frame(max(0, deadline - time.monotonic()))

    def shows(self, text):
        self.until(lambda: text in self.text())

    def text(self):
        return "\n".join(self.screen.display)

    def words(self):
        return " ".join(self.text().split())

    def press(self, keys):
        os.write(self.master, keys)

    def resize(self, width, height):
        self.screen.resize(lines=height, columns=width)
        set_size(self.master, width, height)
        self.process.send_signal(signal.SIGWINCH)

    def send(self, *command):
        os.write(self.control, json.dumps(command).encode() + b"\n")

    def finish_scan(self, model, headline=""):
        self.send("finish", str(model), headline)

    def block(self):
        """Leave a worker in a read that never returns."""
        blocked = self.reported.count(0)
        self.send("block")
        deadline = time.monotonic() + WAIT
        while self.reported.count(0) == blocked:
            ready = select.select(
                [self.master, self.report], [], [], max(0, deadline - time.monotonic()))[0]
            assert ready, "The worker did not block"
            if self.report in ready:
                self.reported.extend(os.read(self.report, 4096))
            if self.master in ready:
                self.pending += self.read(deadline)

    def await_report(self, marker):
        deadline = time.monotonic() + WAIT
        while marker not in self.reported:
            ready = select.select([self.report, self.pidfd], [], [],
                max(0, deadline - time.monotonic()))[0]
            assert self.report in ready, (marker, bytes(self.reported))
            chunk = os.read(self.report, 4096)
            assert chunk, (marker, bytes(self.reported))
            self.reported.extend(chunk)

    def factories(self):
        while select.select([self.report], [], [], 0)[0]:
            chunk = os.read(self.report, 4096)
            if not chunk:
                break
            self.reported.extend(chunk)
        return self.reported.count(b"factory ")

    def reap(self, timeout=WAIT):
        """Wait for the process to end, taking the rest of its output."""
        deadline = time.monotonic() + timeout
        watched = [self.pidfd] + ([self.master] if self.master >= 0 else [])
        while True:
            ready = select.select(watched, [], [], max(0, deadline - time.monotonic()))[0]
            assert ready, f"The process did not end: {self.output[-4096:]!r}"
            if self.master in ready:
                self.read(deadline)
            else:
                return self.process.wait()

    def exit(self, key=b"q"):
        self.press(key)
        status = self.reap()
        assert status == 0, (status, self.output[-4096:])

    def threads(self):
        return os.listdir(f"/proc/{self.process.pid}/task")

    def descriptors(self):
        return len(os.listdir(f"/proc/{self.process.pid}/fd"))


@contextmanager
def launch(binary, *args, size=(100, 30), controlling=True, ignored=(), stderr=None,
        file_limit=None, variables={}, paused=False, job_control=False):
    master, slave = pty.openpty()
    control_read, control = os.pipe()
    block_read, block_write = os.pipe()
    report, report_write = os.pipe()
    child_fds = (control_read, block_read, report_write)

    def prepare():
        for sig in TERMINATION_SIGNALS:
            signal.signal(sig, signal.SIG_IGN if sig in ignored else signal.SIG_DFL)
        signal.signal(signal.SIGWINCH, signal.SIG_DFL)
        signal.signal(signal.SIGTSTP, signal.SIG_IGN if signal.SIGTSTP in ignored else signal.SIG_DFL)
        signal.pthread_sigmask(signal.SIG_UNBLOCK,
            (*TERMINATION_SIGNALS, signal.SIGWINCH, signal.SIGTSTP))
        if job_control:
            os.tcsetpgrp(0, os.getpgrp())
            signal.signal(signal.SIGTTOU, signal.SIG_DFL)
        elif controlling:
            fcntl.ioctl(0, termios.TIOCSCTTY, 0)
        if file_limit is not None:
            resource.setrlimit(resource.RLIMIT_FSIZE, (file_limit, file_limit))

    scan = None
    try:
        set_size(slave, *size)
        attributes = termios.tcgetattr(slave)
        if paused:
            termios.tcflow(slave, termios.TCOOFF)
        if job_control:
            fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
            signal.signal(signal.SIGHUP, signal.SIG_IGN)
            signal.signal(signal.SIGTTOU, signal.SIG_IGN)
        process = subprocess.Popen(
            [binary, *args],
            stdin=slave,
            stdout=slave,
            stderr=slave if stderr is None else stderr,
            pass_fds=child_fds,
            start_new_session=not job_control,
            process_group=0 if job_control else None,
            preexec_fn=prepare,
            env={
                **{key: value for key, value in os.environ.items() if key != "ESCDELAY"},
                "TERM": "xterm-256color",
                "COLORTERM": "",
                "LC_ALL": "C.UTF-8",
                "NCMU_TEST_FRAME_MARKER": "1",
                "NCMU_TEST_MODE": "driven",
                "NCMU_TEST_CONTROL": str(control_read),
                "NCMU_TEST_BLOCK": str(block_read),
                "NCMU_TEST_REPORT": str(report_write),
                **variables,
            },
        )
        for fd in child_fds:
            os.close(fd)
        child_fds = ()
        try:
            scan = Scan(master, slave, attributes, process, control, report, block_write)
            scan.screen.resize(lines=size[1], columns=size[0])
            yield scan
        finally:
            if process.poll() is None:
                process.kill()
                process.wait(timeout=WAIT)
    finally:
        if scan is None:
            os.close(master)
        else:
            scan.close()
            os.close(scan.pidfd)
        for fd in (slave, control, block_write, report, *child_fds):
            os.close(fd)


class Models:
    """Copies of the fixture for the collector to finish with."""

    def __init__(self, fixture, directory):
        self.directory = Path(directory)
        self.fixture = Path(fixture)
        self.original = json.loads(self.fixture.read_text(encoding="utf-8"))

    def write(self, name, model):
        path = self.directory / name
        path.write_text(json.dumps(model), encoding="utf-8")
        return path

    def saved(self, name, model):
        path = self.directory / name
        with gzip.open(path, "wt", encoding="utf-8") as output:
            json.dump(model, output)
        return path

    def scaled(self, factor, captured):
        """The same rows, each this many times as large."""
        model = copy.deepcopy(self.original)
        model["captured_at"] = captured
        for block in model["blocks"]:
            block["totals"] = [factor * total for total in block["totals"]]
            for part in block["factors"]:
                for column in ("fair", "represented"):
                    part[column] = [factor * size for size in part[column]]
        return model

    def hierarchy(self, model, name):
        return next(h for d in model["dimensions"] for h in d["hierarchies"] if h["id"] == name)


def rescan(scan):
    """Press r on an idle browser and wait for the indicator."""
    scan.press(b"r")
    scan.until(lambda: scan.screen.display[0].rstrip().endswith("0%"))


def browse(scan, model, headline=""):
    """Finish the first scan."""
    scan.shows("Scanning this system")
    scan.finish_scan(model, headline)
    scan.shows("SHARE OF VIEW")


def first_scan(binary, models):
    limitations = [
        "Files are not listed because this scan has no permission to read the page tables",
        "Processes of other users are summed together",
    ]
    with launch(binary) as scan:
        screen = scan.screen

        def phase_rows():
            return [line.rstrip() for line in screen.display[4:9]]

        def expect(states):
            """Each phase given as (mark, count)."""
            def matches():
                return all(
                    re.fullmatch(f"   {mark}{label} *{re.escape(count)}", row)
                    for row, label, (mark, count) in zip(phase_rows(), PHASES, states))
            scan.until(matches)
            current = [(label, count) for label, (mark, count) in zip(PHASES, states)
                       if mark != "  "]
            assert (scan.phase, scan.count) == (current[-1] if current else ("", ""))

        def percent(value):
            scan.until(lambda: screen.display[2].rstrip().endswith(f" {value}%"))

        pending, done = ("  ", ""), []
        expect([pending] * 5)
        assert screen.display[0].startswith(" ncmu  Scanning this system"), screen.display[0]
        assert screen.display[0].rstrip().endswith("q Quit"), screen.display[0]
        percent(0)

        scan.send("begin")
        scan.send("work", 50, 50, "50 of 100 processes")
        expect([("▸ ", "50 of 100 processes")] + [pending] * 4)
        percent(10)
        # Far more work turns up; the bar must not go back.
        scan.send("work", 10, 2000, "60 of 2060 processes")
        expect([("▸ ", "60 of 2060 processes")] + [pending] * 4)
        percent(12)
        scan.send("work", 1000, 1000, "1060 of 2060 processes")
        expect([("▸ ", "1060 of 2060 processes")] + [pending] * 4)
        for limitation in limitations:
            scan.send("limit", limitation)
        scan.send("end", "2060 processes")
        done.append(("✓ ", "2060 processes"))

        for index in range(1, 5):
            scan.send("begin")
            scan.send("work", 40, 900, f"40 of 940 in phase {index}")
            expect(done + [("▸ ", f"40 of 940 in phase {index}")] + [pending] * (4 - index))
            if index < 4:
                scan.send("end", f"{index} hundred")
                done.append(("✓ ", f"{index} hundred"))
        expect(done + [("▸ ", "40 of 940 in phase 4")])

        for width, height in ((60, 16), (59, 16), (60, 15), (80, 24), (100, 30)):
            scan.resize(width, height)
            if width < 60 or height < 16:
                scan.until(lambda: screen.display[0].startswith("Window too small")
                    and not "".join(screen.display[1:]).strip())
                continue
            # A row of the new width proves the resized frame has arrived.
            scan.until(lambda: screen.display[0].rstrip().endswith("q Quit")
                and len(screen.display[0].rstrip()) == width - 1
                and "Kernel objects" in scan.text())
            expect(done + [("▸ ", "40 of 940 in phase 4")])
            for limitation in limitations:
                assert limitation in scan.words(), (width, height, scan.text())

        scan.send("end", "4 hundred")
        expect(done + [("✓ ", "4 hundred")])
        percent(100)
        assert scan.percentages == sorted(scan.percentages), scan.percentages
        assert len(set(scan.percentages)) >= 4, scan.percentages

        scan.finish_scan(models.fixture, HEADLINE)
        scan.shows("SHARE OF VIEW")
        assert screen.display[0].strip().startswith(f"ncmu  {HEADLINE}"), screen.display[0]
        scan.exit()

    for key in (b"q", b"\x1b"):
        with launch(binary) as scan:
            scan.shows("q Quit")
            scan.exit(key)


def failed_first_scan(binary, models):
    with launch(binary) as scan:
        scan.shows("Scanning this system")
        scan.send("begin")
        scan.send("fail", "the scripted scan gave up")
        assert scan.reap() == 1
        assert b"ncmu: the scripted scan gave up\r\n" in scan.output, scan.output[-4096:]
        assert_restored(scan)


def error_on_scan_thread(binary, models):
    """An Error is a bug, not a failed scan: it ends the program."""
    for rescanning in (False, True):
        with launch(binary) as scan:
            if rescanning:
                browse(scan, models.fixture)
                rescan(scan)
            else:
                scan.shows("Scanning this system")
            scan.send("begin")
            scan.send("error", "the scripted scan is broken")
            status = scan.reap()
            assert status == 1, (rescanning, status, scan.output[-4096:])
            assert b"ncmu: core.exception.AssertError" in scan.output, scan.output[-4096:]
            assert b"the scripted scan is broken" in scan.output, scan.output[-4096:]
            assert b"Rescan failed" not in scan.output, scan.output[-4096:]
            assert_restored(scan)


def failed_check_on_worker(binary, models):
    """As on the scan thread, although another worker may never return."""
    for check, reason in WORKER_FAILURES.items():
        for rescanning in (False, True):
            for blocked in (False, True):
                case = check, rescanning, blocked
                # Collections all the time, with the coordinator parked.
                variables = {"NCMU_TEST_PROCESSORS": "8", "NCMU_TEST_COLLECT": "1"}
                with launch(binary, variables=variables) as scan:
                    if rescanning:
                        browse(scan, models.fixture)
                        rescan(scan)
                    else:
                        scan.shows("Scanning this system")
                    scan.send("begin")
                    scan.send("check", check, blocked)
                    status = scan.reap()
                    assert status == 1, (case, status, scan.output[-4096:])
                    assert re.search(rb"ncmu: " + reason, scan.output), (case, scan.output[-4096:])
                    assert b"Rescan failed" not in scan.output, (case, scan.output[-4096:])
                    assert_restored(scan)


def exits_without_memory(binary, models, trigger, rescanning):
    variables = {"NCMU_FRAME_STATS": "1", "NCMU_TEST_PROCESSORS": "8", "NCMU_TEST_OOM": trigger,
        "NCMU_TEST_OOM_SCAN": "2" if rescanning else "1"}
    if trigger == "coordinator":
        variables["GLIBC_TUNABLES"] = "glibc.pthread.stack_cache_size=0"
    with launch(binary, variables=variables) as scan:
        if rescanning:
            browse(scan, models.fixture)
            if trigger == "eager":
                scan.press(b"r")
            else:
                rescan(scan)
        elif trigger != "eager":
            scan.shows("Scanning this system")
        if trigger != "eager":
            scan.await_report(b"Foreground waiting\n")
            scan.send("oom")
            scan.await_report(b"OOM armed\n")
        if trigger == "foreground":
            scan.press(b"\x0c")  # Ctrl-L redraws both the scan and the browser.
        oom = rb"core\.exception\.OutOfMemoryError@[^\r\n]+\(\d+\)"
        if trigger in ("foreground", "coordinator"):
            reason = oom
        elif trigger == "eager":
            reason = rb"(?:" + WORKER_FAILURES["assert"] + rb"|" + oom + rb")"
        else:
            reason = WORKER_FAILURES["assert"]
        status = scan.reap(timeout=10)
        output = scan.output[-4096:]
        assert status == 1, (trigger, rescanning, status, output)
        assert re.search(rb"ncmu: " + reason, output), (trigger, rescanning, output)
        assert b"Rescan failed" not in output, (trigger, rescanning, output)
        assert b"NCMU_FRAME_STATS max=" in output, output
        assert_restored(scan)


def limitations_that_do_not_fit(binary, models):
    # Each wraps to two lines at 60 columns, where six lines are left below the phases.
    limitations = [f"Limitation {n} says that some memory cannot be told apart "
        f"and ends at mark {n}" for n in range(1, 5)]
    notice = "More limitations: help lists them all after the scan."
    with launch(binary, size=(60, 16)) as scan:
        screen = scan.screen
        scan.shows("Scanning this system")
        for limitation in limitations[:3]:
            scan.send("limit", limitation)
        scan.until(lambda: "mark 3" in scan.words())
        assert "More limitations" not in scan.text(), scan.text()
        assert "mark 3" in screen.display[-1], scan.text()

        scan.send("limit", limitations[3])
        scan.until(lambda: screen.display[-1].strip() == notice)
        assert "mark 2" in scan.words() and "mark 4" not in scan.words(), scan.text()
        scan.resize(100, 30)
        scan.until(lambda: "mark 4" in scan.words())
        assert "More limitations" not in scan.text(), scan.text()

        # The notice is true: the help of the result lists every one.
        scan.finish_scan(models.fixture, HEADLINE)
        scan.shows("SHARE OF VIEW")
        scan.press(b"?")
        scan.until(lambda: screen.display[0].strip() == "ncmu Help")
        help_text = " ".join(" ".join(scroll_help(scan)).split())
        for limitation in limitations:
            assert limitation in help_text, (limitation, help_text)
        scan.press(b"x")
        scan.shows("SHARE OF VIEW")
        scan.exit()


def overwide_grapheme(binary, models):
    """One grapheme wider than the screen wraps in help instead of hanging it."""
    # Leading Hangul consonants join into one grapheme, two columns each.
    wide = "\u1100" * 60
    with launch(binary) as scan:
        scan.shows("Scanning this system")
        scan.send("limit", f"Before {wide} after")
        scan.finish_scan(models.fixture, HEADLINE)
        scan.shows("SHARE OF VIEW")
        scan.press(b"?")
        scan.until(lambda: scan.screen.display[0].strip() == "ncmu Help")
        help_text = "".join(scroll_help(scan))
        assert help_text.count("\u1100") == 60 and "after" in help_text, help_text
        scan.press(b"x")
        scan.shows("SHARE OF VIEW")
        scan.exit()


def unwritable_stderr(binary, models):
    """A diagnostic that cannot be written does not change how the process ends."""
    saved = models.saved("unread.json.gz", models.original)

    @contextmanager
    def without_reader(*args, **options):
        reader, writer = os.pipe()
        os.close(reader)
        try:
            with launch(binary, *args, stderr=writer, **options) as scan:
                yield scan
        finally:
            os.close(writer)

    @contextmanager
    def at_size_limit(*args, **options):
        with tempfile.TemporaryFile() as log:
            with launch(binary, *args, stderr=log, file_limit=0, **options) as scan:
                yield scan

    stats = {"NCMU_FRAME_STATS": "1"}
    # A write raises SIGPIPE on the first and SIGXFSZ on the second.
    for broken in (without_reader, at_size_limit):
        with broken() as scan:
            scan.shows("Scanning this system")
            scan.send("fail", "the scripted scan gave up")
            assert scan.reap() == 1
            assert_restored(scan)

        for args in ((), (str(saved),)):
            with broken(*args, variables=stats) as scan:
                if not args:
                    browse(scan, models.fixture)
                scan.shows("SHARE OF VIEW")
                scan.exit()
                assert_restored(scan)
        with broken(variables=stats) as scan:
            browse(scan, models.fixture)
            scan.process.send_signal(signal.SIGTERM)
            assert scan.reap() == -signal.SIGTERM
            assert_restored(scan)


def wait_for(condition):
    deadline = time.monotonic() + WAIT
    while not condition():
        assert time.monotonic() < deadline
        time.sleep(0.01)


@contextmanager
def one_wake(scan, termination=None):
    """Hold the UI in a redraw, so that what the block does reaches one wake."""
    termios.tcflow(scan.slave, termios.TCOOFF)
    try:
        scan.press(b"\x0c")
        wait_in_write(scan)
        yield
        wait_for_published_scan(scan)
        if termination is not None:
            scan.process.send_signal(termination)
    finally:
        if termination is None:
            termios.tcflow(scan.slave, termios.TCOON)


def keys_before_completion(binary, models):
    """Keys waiting when a scan ends act on what was on screen."""
    larger = models.write("larger.json", models.scaled(3, "2026-02-03T04:05:06Z"))
    with launch(binary) as scan:
        screen = scan.screen
        scan.shows("Scanning this system")
        # On the scan screen j does nothing; the browser starts at the top.
        with one_wake(scan):
            queue(scan, b"j")
            scan.finish_scan(models.fixture)
        scan.shows("SHARE OF VIEW")
        assert rows_of(scan)[2] == 0, scan.text()

        # r during a scan starts no other, even if the scan ends meanwhile.
        rescan(scan)
        with one_wake(scan):
            queue(scan, b"r")
            scan.finish_scan(larger)
        scan.until(lambda: "2026-02-03" in screen.display[0])
        assert scan.factories() == 2 and "%" not in screen.display[0], scan.text()

        # The reason of a failure is shown although a key was waiting.
        rescan(scan)
        with one_wake(scan):
            queue(scan, b"j")
            scan.send("fail", "the scripted scan gave up")
        scan.until(lambda: screen.display[-1].strip().startswith(
            "Rescan failed: the scripted scan gave up"))
        assert rows_of(scan)[2] == 1, scan.text()

        rescan(scan)
        with one_wake(scan):
            scan.screen.resize(lines=24, columns=80)
            set_size(scan.master, 80, 24)
            scan.process.send_signal(signal.SIGWINCH)
            scan.finish_scan(models.fixture)
        scan.until(lambda: "2026-01-02" in screen.display[0]
            and screen.display[-1].rstrip().endswith("q Quit")
            and len(screen.display[-1].rstrip()) == 79)
        scan.exit()

    with launch(binary) as scan:
        scan.shows("Scanning this system")
        with one_wake(scan):
            queue(scan, b"q")
            scan.finish_scan(models.fixture)
        assert scan.reap() == 0


def current_call(scan):
    """The system call that the UI is in, with its arguments."""
    fields = Path(f"/proc/{scan.process.pid}/syscall").read_text().split()
    return fields[0], [int(value, 16) for value in fields[1:4]]


def wait_in_write(scan):
    """Wait until the UI is in a write to the terminal, not to its signal pipe."""
    terminal = os.ttyname(scan.slave)

    def writing():
        number, arguments = current_call(scan)
        return number == "1" and os.readlink(
            f"/proc/{scan.process.pid}/fd/{arguments[0]}") == terminal

    wait_for(writing)


def wait_in_key_sequence(scan):
    """Wait until ncurses waits, with a time limit, for the rest of a key."""
    def waiting():
        number, arguments = current_call(scan)
        return number == "7" and 0 < arguments[2] & 0xffffffff < 0x80000000

    wait_for(waiting)


def queue(scan, keys):
    """Type keys while the UI is held, and wait until the terminal has them all."""
    scan.press(keys)
    wait_for(lambda: unread_input(scan) == len(keys))


def wait_for_scan_tick(scan):
    fd_directory = Path(f"/proc/{scan.process.pid}/fd")
    timer = next(fd for fd in fd_directory.iterdir()
        if os.readlink(fd) == "anon_inode:[timerfd]")
    timer_info = fd_directory.with_name("fdinfo") / timer.name
    wait_for(lambda: re.search(r"^ticks:\s+[1-9]", timer_info.read_text(), re.M))


def wait_for_published_scan(scan):
    # A finished coordinator has published the result. Confirm that its
    # timer can wake the UI before letting the UI run again.
    wait_for(lambda: len(scan.threads()) == 1)
    wait_for_scan_tick(scan)


BURST = b"jjkjjjkjj"
SLOW_KEYS = {"NCMU_TEST_SLOW_KEYS": "1"}
GATED_KEYS = {**SLOW_KEYS, "NCMU_TEST_FIRST_KEY_GATE": "1"}
KEY_MARKER = re.compile(rb"\x1b]2;ncmu-key:([jk])\x07")


def stopped_queue(scan, keys):
    scan.process.send_signal(signal.SIGSTOP)
    pid, status = os.waitpid(scan.process.pid, os.WUNTRACED)
    assert pid == scan.process.pid and os.WIFSTOPPED(status), status
    queue(scan, keys)
    scan.process.send_signal(signal.SIGCONT)


def wait_for_first_key(scan, keys):
    deadline = time.monotonic() + WAIT
    while not KEY_MARKER.search(scan.pending):
        chunk = scan.read(deadline)
        assert chunk, scan.output[-4096:]
        scan.pending += chunk
    assert unread_input(scan) == len(keys) - 1


def drawn_keys(scan):
    """Keys read through the last consumed frame, excluding buffered output."""
    end = len(scan.output) - len(scan.pending)
    return b"".join(KEY_MARKER.findall(scan.output, 0, end))


def sliced_input(binary, models):
    with launch(binary) as scan:
        browse(scan, models.fixture)
        for key in BURST:
            scan.press(bytes([key]))
            scan.frame()
        expected = scan.text()
        assert rows_of(scan)[2] > 0, expected
        scan.exit()

    with launch(binary, variables=SLOW_KEYS) as scan:
        browse(scan, models.fixture)
        stopped_queue(scan, BURST)
        counts = []
        seen = b""
        while len(seen) < len(BURST):
            scan.frame()
            keys = drawn_keys(scan)
            if len(keys) > len(seen):
                counts.append(len(keys) - len(seen))
            seen = keys
        assert len(counts) >= 3 and max(counts) == 1, counts
        assert seen == BURST, seen
        assert scan.text() == expected, scan.text()
        scan.exit()


INPUT_MARKER = re.compile(rb"\x1b]2;ncmu-input:([0-9a-f]{2})\x07")
INPUT_MODES = ("batch", "serial", "sliced")


def input_clock(mode, burst, *, resize=None):
    return {
        "NCMU_TEST_TRACE_INPUT": "1",
        "NCMU_TEST_QUEUED_RESIZE": "" if resize is None else f"{resize[0]},{resize[1]}",
        "NCMU_TEST_STEP_CLOCK_ON_KEYS": burst.decode() if mode == "sliced" else "",
    }


def deliver_input(scan, keys, mode):
    """Wait for the keys' frames and verify their actual grouping."""
    def terminal_keys(trace):
        return trace.replace(b"<", b"\x1b[5~").replace(b">", b"\x1b[6~")

    groups = []
    end = len(scan.output) - len(scan.pending)
    if mode != "serial":
        stopped_queue(scan, terminal_keys(keys))
    for wanted in [keys] if mode == "batch" else [bytes([key]) for key in keys]:
        if mode == "serial":
            scan.press(terminal_keys(wanted))
        while True:
            scan.frame()
            next_end = len(scan.output) - len(scan.pending)
            drawn = bytes(int(key, 16) for key in INPUT_MARKER.findall(scan.output, end, next_end))
            end = next_end
            if drawn:
                break
        groups.append(drawn)
        assert drawn == wanted, (mode, keys, groups)


def assert_same_screens(screens, context):
    expected = screens["batch"]
    differences = []
    for mode in INPUT_MODES[1:]:
        if screens[mode] != expected:
            differences.extend(difflib.unified_diff(
                expected.splitlines(), screens[mode].splitlines(), "batch", mode, lineterm=""))
    assert not differences, context + "\n" + "\n".join(differences)


def accounting_preserves_viewport(binary, models):
    """Returning to fair accounting gives the same viewport across frame boundaries."""
    screens = {}
    for mode in INPUT_MODES:
        with launch(binary, size=(100, 20), variables=input_clock(mode, b"aa")) as scan:
            browse(scan, models.fixture)
            scan.key(b"6")
            stopped_queue(scan, END + b"kkkkk\x0c")
            scan.frame()
            names, _, index = rows_of(scan)
            assert index == 0 and names[0].endswith(" /"), scan.text()

            deliver_input(scan, b"aa", mode)
            deliver_input(scan, b"\x0c", "serial")
            screens[mode] = scan.text()
            assert "a [Fair] Represented" in screens[mode], screens[mode]
            names, _, index = rows_of(scan)
            assert names[index].endswith(" /"), screens[mode]
            scan.exit()
            assert_restored(scan)
    assert_same_screens(screens, "Scrolled fair viewport after aa and redraw")


def accounting_expansion_after_resize(binary, models):
    """The first represented layout uses the viewport before the queued resize."""
    keys = b"aZaa\x0c"
    screens = {}
    for mode in INPUT_MODES:
        with launch(binary, size=(100, 20), controlling=False,
                variables=input_clock(mode, keys, resize=(124, 37))) as scan:
            browse(scan, models.fixture)
            scan.key(b"6")

            deliver_input(scan, keys, mode)
            assert (scan.screen.columns, scan.screen.lines) == (124, 37)
            screens[mode] = scan.text()
            assert "a Fair [Represented]" in screens[mode], screens[mode]
            scan.exit()
            assert_restored(scan)
    assert_same_screens(screens, "Represented viewport after a, resize to 124×37, aa and redraw")


def mixed_input_across_frames(binary, models):
    for height in (10, 20, 35):
        resize = (100, 20 if height == 35 else 35)
        for burst in (b"6ajZ\t \nhack\x0c", b"6j*><Zh?<>\x0cai"):
            screens = {}
            for mode in INPUT_MODES:
                with launch(binary, controlling=False,
                        variables=input_clock(mode, burst, resize=resize)) as scan:
                    browse(scan, models.fixture)
                    scan.resize(100, height)
                    scan.frame()
                    if height == 10:
                        assert scan.text().startswith("Window too small"), scan.text()
                    deliver_input(scan, burst, mode)
                    after_burst = scan.text()
                    assert (scan.screen.columns, scan.screen.lines) == resize
                    assert not after_burst.startswith("Window too small"), after_burst
                    deliver_input(scan, b"aj\x0c", "serial")
                    after_followup = scan.text()
                    assert after_followup != after_burst, after_followup
                    screens[mode] = after_burst, after_followup
                    while scan.screen.display[-1].rstrip().endswith("q Back"):
                        scan.key(b"q")
                    scan.exit()
                    assert_restored(scan)
            for index, stage in enumerate(("after burst", "after follow-up")):
                assert_same_screens({mode: views[index] for mode, views in screens.items()},
                    f"{burst!r}, height {height}, {stage}")


def completion_during_sliced_input(binary, models):
    with launch(binary, variables=GATED_KEYS) as scan:
        scan.shows("Scanning this system")
        # Wake the foreground with both progress and input. The first key
        # then holds the foreground until the result itself is published.
        termios.tcflow(scan.slave, termios.TCOOFF)
        try:
            scan.press(b"\x0c")
            wait_in_write(scan)
            scan.send("begin")
            wait_for_scan_tick(scan)
            stopped_queue(scan, BURST)
        finally:
            termios.tcflow(scan.slave, termios.TCOON)
        wait_for_first_key(scan, BURST)
        scan.finish_scan(models.fixture)
        wait_for_published_scan(scan)
        os.write(scan.block_write, b"c")

        scan.shows("SHARE OF VIEW")
        assert drawn_keys(scan) == BURST, drawn_keys(scan)
        assert rows_of(scan)[2] == 0, scan.text()

        scan.press(b"j")
        scan.until(lambda: drawn_keys(scan) == BURST + b"j")
        assert rows_of(scan)[2] == 1, scan.text()
        scan.exit()


def termination_during_sliced_input(binary, models):
    # Keep the slice open while the first key is held. A real deadline could
    # expire before the next read and mask a missing pre-key signal check.
    with launch(binary, variables={**GATED_KEYS, "NCMU_TEST_FREEZE_MONOTONIC": "1"}) as scan:
        browse(scan, models.fixture)
        stopped_queue(scan, BURST)
        wait_for_first_key(scan, BURST)
        # Deliver SIGTERM on the foreground thread before releasing its read.
        os.write(scan.block_write, b"t")
        status = scan.reap()
        assert status == -signal.SIGTERM, (status, scan.output[-4096:])
        assert KEY_MARKER.findall(scan.output) == [BURST[:1]], scan.output[-4096:]
        assert unread_input(scan) == len(BURST) - 1
        assert_restored(scan)


def recorded_signal_wins(binary, models):
    """A termination signal ends the process whatever else ends the session."""
    # Keep ncurses waiting for the rest of the key sequence until SIGTERM.
    # If Escape times out first it quits, so wait longer than the test deadline.
    with launch(binary, variables={"ESCDELAY": str(2 * WAIT * 1000)}) as scan:
        scan.shows("Scanning this system")
        scan.press(b"\x1bO")
        wait_in_key_sequence(scan)
        scan.process.send_signal(signal.SIGTERM)
        status = scan.reap()
        assert status == -signal.SIGTERM, (status, scan.output[-4096:])
        assert_restored(scan)

    with launch(binary, paused=True) as scan:
        wait_in_write(scan)
        queue(scan, b"q")
        scan.process.send_signal(signal.SIGTERM)
        status = scan.reap()
        assert status == -signal.SIGTERM, (status, scan.output[-4096:])
        assert_restored(scan)

    with launch(binary) as scan:
        scan.shows("Scanning this system")
        with one_wake(scan, termination=signal.SIGTERM):
            scan.send("fail", "the scripted scan gave up")
        status = scan.reap()
        assert status == -signal.SIGTERM, (status, scan.output[-4096:])
        assert_restored(scan)


def unread_input(scan):
    return struct.unpack("i", fcntl.ioctl(scan.slave, termios.FIONREAD, bytes(4)))[0]


def signal_stops_queued_keys(binary, models):
    """A termination signal does not wait for the keys that are queued."""
    with launch(binary) as scan:
        browse(scan, models.fixture)
        # The redraw after a resize is written between KEY_RESIZE and the next
        # key, inside the loop that takes the keys. Hold it, and queue a burst.
        termios.tcflow(scan.slave, termios.TCOOFF)
        set_size(scan.master, 80, 24)
        scan.process.send_signal(signal.SIGWINCH)
        wait_in_write(scan)
        queue(scan, b"j" * 4000)
        scan.process.send_signal(signal.SIGTERM)
        status = scan.reap()
        assert status == -signal.SIGTERM, (status, scan.output[-4096:])
        assert_restored(scan)
        assert unread_input(scan) > 3000, unread_input(scan)


def resize_signal_during_write(binary, models):
    """A SIGWINCH that arrives in a write to the terminal does not fail it."""
    def pending():
        status = Path(f"/proc/{scan.process.pid}/status").read_text()
        masks = re.findall(r"^(?:SigPnd|ShdPnd):\s+([0-9a-f]+)$", status, re.M)
        return any(int(mask, 16) & 1 << (signal.SIGWINCH - 1) for mask in masks)

    with launch(binary) as scan:
        browse(scan, models.fixture)
        termios.tcflow(scan.slave, termios.TCOOFF)
        # A key that means nothing: the redraw writes only the frame marker.
        scan.press(b"z")
        wait_in_write(scan)
        scan.process.send_signal(signal.SIGWINCH)
        wait_for(lambda: not pending())
        termios.tcflow(scan.slave, termios.TCOON)
        scan.exit()


def signals_during_exit_report(binary, models):
    """After the terminal is closed a termination signal has its default action."""
    for sig in TERMINATION_SIGNALS:
        for ignored in (False, True):
            reader, writer = os.pipe()
            try:
                os.set_blocking(writer, False)
                try:
                    while True:
                        os.write(writer, b"x" * 4096)
                except BlockingIOError:
                    pass
                os.set_blocking(writer, True)
                with launch(binary, stderr=writer, ignored=[sig] if ignored else [],
                        variables={"NCMU_FRAME_STATS": "1"}) as scan:
                    browse(scan, models.fixture)
                    scan.press(b"q")
                    syscall = Path(f"/proc/{scan.process.pid}/syscall")
                    wait_for(lambda: syscall.read_text().split()[:2] == ["1", "0x2"])
                    scan.process.send_signal(sig)
                    if ignored:
                        os.read(reader, 65536)
                    status = scan.reap()
                    assert status == (0 if ignored else -sig), (sig, ignored, status)
                    assert_restored(scan)
            finally:
                os.close(reader)
                os.close(writer)


def signals_during_setup(binary, models):
    """Signal handling covers setup, and cleanup restores the dispositions."""
    for sig in TERMINATION_SIGNALS:
        for variables in ({}, {"NCMU_TEST_SETUP_FAILURE": "1"}):
            variables["NCMU_TEST_SETUP_SIGNAL"] = str(int(sig))
            with launch(binary, variables=variables) as scan:
                status = scan.reap()
                assert status == -sig, (sig, variables, status, scan.output[-4096:])
                assert_restored(scan)
        with launch(binary, ignored=[sig],
                variables={"NCMU_TEST_SETUP_SIGNAL": str(int(sig))}) as scan:
            scan.shows("Scanning this system")
            scan.exit()

    reader, writer = os.pipe()
    try:
        # Keep the child alive in the diagnostic write, after terminal cleanup.
        os.set_blocking(writer, False)
        try:
            while True:
                os.write(writer, b"x" * 4096)
        except BlockingIOError:
            pass
        os.set_blocking(writer, True)
        with launch(binary, stderr=writer, variables={"NCMU_TEST_SETUP_FAILURE": "1"}) as scan:
            syscall = Path(f"/proc/{scan.process.pid}/syscall")
            wait_for(lambda: syscall.read_text().split()[:2] == ["1", "0x2"])
            status = Path(f"/proc/{scan.process.pid}/status").read_text()
            caught = int(re.search(r"SigCgt:\s+(\w+)", status)[1], 16)
            for sig in (*TERMINATION_SIGNALS, signal.SIGWINCH, signal.SIGTSTP):
                assert not caught & (1 << (sig - 1)), (sig, caught)
            os.read(reader, 65536)
            assert scan.reap() == 1
            assert b"ncmu: cbreak" in os.read(reader, 4096)
            assert_restored(scan)
    finally:
        os.close(reader)
        os.close(writer)


def thread_limit(binary, models):
    """A scan that cannot create a thread is a failed scan."""
    limit = models.directory / "thread-limit"
    variables = {"NCMU_TEST_THREAD_LIMIT": str(limit)}
    # The first creates the coordinator, the second its first worker.
    reasons = ((1, "Cannot start the scan thread"), (2, "Cannot start scan worker"))
    for threads, reason in reasons:
        limit.write_text(str(threads))
        with launch(binary, variables=variables) as scan:
            status = scan.reap()
            assert status == 1, (status, scan.output[-4096:])
            assert f"ncmu: {reason}".encode() in scan.output, scan.output[-4096:]
            assert_restored(scan)
    limit.unlink()

    with launch(binary, variables=variables) as scan:
        screen = scan.screen
        browse(scan, models.fixture)
        rows = rows_of(scan)
        descriptors = scan.descriptors()
        for threads, reason in reasons:
            limit.write_text(str(threads))
            scan.press(b"r")
            scan.until(lambda: screen.display[-1].strip().startswith(f"Rescan failed: {reason}"))
            assert rows_of(scan) == rows, scan.text()
            # The kernel can list a joined thread for a moment longer.
            wait_for(lambda: len(scan.threads()) == 1)
            assert scan.descriptors() == descriptors
        limit.unlink()
        rescan(scan)
        scan.finish_scan(models.write("larger.json", models.scaled(3, "2026-02-03T04:05:06Z")))
        scan.until(lambda: "2026-02-03" in screen.display[0])
        assert scan.descriptors() == descriptors
        scan.exit()


def scans_during_collections(binary, models):
    """Scan threads come and go while the GC collects."""
    with launch(binary, variables={"NCMU_TEST_COLLECT": "1"}) as scan:
        browse(scan, models.fixture)
        for _ in range(100):
            rescan(scan)
            scan.finish_scan(models.fixture)
            scan.until(lambda: "%" not in scan.screen.display[0])
        scan.exit()


def help_and_redraw_keys(binary, models):
    with launch(binary) as scan:
        scan.shows("Scanning this system")
        cleared = scan.output.count(b"\x1b[2J")
        scan.press(b"\x0c")
        scan.until(lambda: scan.output.count(b"\x1b[2J") > cleared)
        scan.finish_scan(models.fixture)
        scan.shows("SHARE OF VIEW")
        scan.press(b"?")
        scan.until(lambda: scan.screen.display[0].strip() == "ncmu Help")
        scan.press(b"\x0c")
        scan.shows("SHARE OF VIEW")
        cleared = scan.output.count(b"\x1b[2J")
        scan.press(b"\x0c")
        scan.until(lambda: scan.output.count(b"\x1b[2J") > cleared)
        scan.exit()


def percentage_is_rounded_down(binary, models):
    """100% means that the scan is complete."""
    with launch(binary) as scan:
        screen = scan.screen

        def percent(value):
            scan.until(lambda: screen.display[2].rstrip().endswith(f" {value}%"))

        scan.shows("Scanning this system")
        scan.send("begin")
        scan.send("work", 60, 200000, "60 of 200060")
        percent(12)
        # Four phases are still to come, less than 0.2% of the estimate.
        scan.send("end", "200060")
        percent(99)
        assert scan.percentages == sorted(scan.percentages), scan.percentages
        scan.exit()


def assert_restored(scan):
    assert termios.tcgetattr(scan.slave) == scan.attributes
    entered = scan.output.rfind(b"\x1b[?1049h")
    assert entered >= 0 and scan.output.rfind(b"\x1b[?1049l") > entered, scan.output[-4096:]


def rows_of(scan):
    """What the list shows: names, sizes and the selected row."""
    lines = scan.screen.display[8:-6]
    cursor = [i for i, line in enumerate(lines) if line[47] == "▏"]
    assert len(cursor) == 1, scan.text()
    return ([name_text(line[57:]) for line in lines], [line[48:56].strip() for line in lines],
        cursor[0])


def view_of(scan):
    """Everything a rescan must leave as it was."""
    names, _, cursor = rows_of(scan)
    display = scan.screen.display
    breadcrumb = re.sub(r"\s+\S+ \S+\s*$", "", display[3])
    return names, cursor, breadcrumb, display[1], display[2], display[-1]


def rescan_keeps_view(binary, models):
    larger = models.write("larger.json", models.scaled(3, "2026-02-03T04:05:06Z"))
    with launch(binary, size=(100, 20)) as scan:
        browse(scan, models.fixture)
        screen = scan.screen
        rescan(scan)

        # Everything below happens while the scan runs.
        scan.send("begin")
        scan.send("work", 50, 50, "halfway")
        scan.until(lambda: screen.display[0].rstrip().endswith(" 10% Processes"))
        assert re.search(r"━━?─{8,9}  10% Processes$", screen.display[0].rstrip()), screen.display[0]

        def act(key, condition):
            before = scan.text()
            scan.press(key)
            scan.until(lambda: scan.text() != before and condition())

        def selected():
            names, _, cursor = rows_of(scan)
            return names[cursor]

        def select(name):
            names, _, cursor = rows_of(scan)
            target = next(i for i, row in enumerate(names) if row.endswith(name))
            scan.press(b"j" * (target - cursor) + b"k" * (cursor - target))
            scan.until(lambda: selected().endswith(name))

        act(b"a", lambda: "a Fair [Represented]" in screen.display[2])
        select("Cached files")
        act(b"\r", lambda: screen.display[-1].rstrip().endswith("q Back"))
        act(b"j", lambda: selected().endswith("File data"))
        act(b"6", lambda: "[6 File]•" in screen.display[1])
        act(END, lambda: rows_of(scan)[2] == 5)
        for _ in range(3):
            before = selected()
            act(b"k", lambda: selected() != before)
        # Split one row another way, then fold what that opened.
        select("▸ documents")
        act(b"3", lambda: selected().endswith("▾ documents") and "[3 Unit]•" in screen.display[1])
        select("▾ user.slice")
        act(b" ", lambda: selected().endswith("▸ user.slice"))
        act(b"?", lambda: screen.display[0].strip() == "ncmu Help")
        act(b"x", lambda: "SHARE OF VIEW" in scan.text())

        for width in (60, 100):
            scan.resize(width, 20)
            scan.until(lambda: screen.display[0].rstrip().endswith(" 10% Processes")
                and len(screen.display[0].rstrip()) == width - 1)

        # A second r starts no second scan; k shows that r has been handled.
        scan.press(b"r")
        act(b"k", lambda: True)
        assert scan.factories() == 2, scan.reported

        view = view_of(scan)
        names, sizes, _ = rows_of(scan)
        # The state differs from what a fresh view of the new model would show.
        assert not names[0].endswith("Cached files"), scan.text()
        assert any(name.endswith("▸ user.slice") for name in names), scan.text()
        first_row = names[0]

        scan.finish_scan(larger)
        scan.until(lambda: "2026-02-03" in screen.display[0] and "%" not in screen.display[0])
        assert view_of(scan) == view, (view, view_of(scan), scan.text())
        _, new_sizes, _ = rows_of(scan)
        assert rows_of(scan)[0][0] == first_row
        assert all(new != old for new, old in zip(new_sizes, sizes) if old), (sizes, new_sizes)
        scan.press(b"q")
        scan.until(lambda: screen.display[-1].rstrip().endswith("q Quit"))
        scan.exit()
    scrolled_rescan(binary, models, larger)


def scrolled_rescan(binary, models, larger):
    """The scroll position is kept, not only the selected row."""
    with launch(binary, size=(100, 20)) as scan:
        browse(scan, models.fixture)
        screen = scan.screen
        scan.press(b"6")
        scan.until(lambda: "[6 File]" in screen.display[1])
        top = rows_of(scan)[0]
        scan.press(END)
        scan.until(lambda: rows_of(scan)[2] == 5 and rows_of(scan)[0] != top)
        scan.press(b"kkk")
        scan.until(lambda: rows_of(scan)[2] == 2)
        view = view_of(scan)
        rescan(scan)
        scan.finish_scan(larger)
        scan.until(lambda: "2026-02-03" in screen.display[0] and "%" not in screen.display[0])
        assert view_of(scan) == view, (view, view_of(scan))
        scan.exit()


def rescan_keeps_overlays(binary, models):
    larger = models.write("larger.json", models.scaled(3, "2026-02-03T04:05:06Z"))
    with launch(binary, size=(100, 45)) as scan:
        browse(scan, models.fixture)
        screen = scan.screen
        rescan(scan)
        scan.press(b"?")
        scan.shows("invented fixture")
        scan.finish_scan(larger, HEADLINE)
        scan.shows(HEADLINE)
        assert screen.display[0].strip() == "ncmu Help", scan.text()
        scan.press(b"x")
        scan.until(lambda: "SHARE OF VIEW" in scan.text() and HEADLINE in screen.display[0])

        # Beside a long headline only the bar and percentage have room at 60.
        rescan(scan)
        scan.send("begin")
        scan.send("work", 50, 50, "halfway")
        scan.until(lambda: screen.display[0].rstrip().endswith(" 10% Processes"))
        scan.resize(60, 45)
        scan.until(lambda: len(screen.display[0].rstrip()) == 59
            and screen.display[0].rstrip().endswith(" 10%"))
        assert screen.display[0].startswith(" ncmu  Limited view"), screen.display[0]
        assert re.search(r"━─{9}  10%$", screen.display[0].rstrip()), screen.display[0]
        scan.resize(100, 45)
        scan.until(lambda: screen.display[0].rstrip().endswith(" 10% Processes")
            and len(screen.display[0].rstrip()) == 99)
        # The longest phase name that still fits leaves the headline whole.
        scan.send("end", "")
        scan.send("begin")
        scan.until(lambda: screen.display[0].rstrip().endswith(" 20% System and services"))
        assert HEADLINE in screen.display[0], screen.display[0]
        scan.finish_scan(larger, HEADLINE)
        scan.until(lambda: "%" not in screen.display[0])

        # With the panel hidden the selection cue moves left.
        assert screen.display[8][47] == "▏", scan.text()
        scan.press(b"i")
        scan.until(lambda: screen.display[8][47] != "▏")
        cue = screen.display[8].index("▏")
        rescan(scan)
        scan.finish_scan(models.fixture)
        scan.until(lambda: "2026-01-02" in screen.display[0] and "%" not in screen.display[0])
        assert screen.display[8].index("▏") == cue, scan.text()
        scan.exit()


def failed_rescan(binary, models):
    larger = models.write("larger.json", models.scaled(3, "2026-02-03T04:05:06Z"))
    with launch(binary) as scan:
        browse(scan, models.fixture)
        screen = scan.screen
        rows = rows_of(scan)
        rescan(scan)
        scan.send("begin")
        scan.send("fail", "the scripted scan gave up")
        scan.until(lambda: screen.display[-1].strip().startswith(
            "Rescan failed: the scripted scan gave up"))
        assert "%" not in screen.display[0], screen.display[0]
        assert rows_of(scan) == rows, scan.text()

        rescan(scan)
        assert scan.factories() == 3, scan.reported
        assert "Rescan failed" not in scan.text()
        scan.finish_scan(larger)
        scan.until(lambda: "2026-02-03" in screen.display[0])
        assert rows_of(scan)[1] != rows[1], scan.text()
        scan.exit()


def failed_engine_preparation(binary, models):
    larger = models.write("larger.json", models.scaled(3, "2026-02-03T04:05:06Z"))
    with launch(binary, variables={"NCMU_TEST_FAIL_PREPARATION": "1"}) as scan:
        browse(scan, models.fixture)
        names, _, cursor = rows_of(scan)
        target = next(i for i, row in enumerate(names) if row.endswith("Cached files"))
        scan.press(b"j" * (target - cursor) + b"k" * (cursor - target))
        scan.until(lambda: rows_of(scan)[2] == target)
        scan.press(b"3")
        scan.until(lambda: "[3 Unit]•" in scan.screen.display[1])
        before = rows_of(scan)
        assert before[0][before[2]].endswith("▾ Cached files"), scan.text()

        rescan(scan)
        scan.finish_scan(larger)
        scan.until(lambda: scan.screen.display[-1].strip().startswith(
            "Rescan failed: the scripted engine could not be prepared"))
        assert "%" not in scan.screen.display[0], scan.text()
        assert rows_of(scan) == before, scan.text()

        scan.press(b"j")
        scan.until(lambda: rows_of(scan)[2] == before[2] + 1)
        assert rows_of(scan)[:2] == before[:2], scan.text()
        scan.press(b"k")
        scan.until(lambda: rows_of(scan) == before)

        rescan(scan)
        assert scan.factories() == 3, scan.reported
        scan.finish_scan(larger)
        scan.until(lambda: "2026-02-03" in scan.screen.display[0])
        names, sizes, cursor = rows_of(scan)
        assert (names, cursor) == (before[0], before[2]), scan.text()
        assert sizes != before[1], scan.text()
        scan.exit()


def saved_snapshot(binary, models):
    path = models.saved("saved.json.gz", models.original)
    with launch(binary, str(path)) as scan:
        scan.shows("SHARE OF VIEW")
        scan.press(b"r")
        scan.until(lambda: scan.screen.display[-1].strip().startswith(
            "A saved snapshot. ncmu without a file scans this system."))
        assert scan.factories() == 0, scan.reported
        scan.exit()


def scroll_help(scan):
    """All the lines of the open help overlay, from top to bottom."""
    lines = [line.rstrip() for line in scan.screen.display[1:-1]]
    while True:
        before = scan.screen.display
        scan.press(DOWN)
        scan.frame()
        if scan.screen.display == before:
            return lines
        lines.append(scan.screen.display[-2].rstrip())


def help_and_footer(binary, models):
    limitations = [
        "Files are not listed because this scan has no permission to read the page tables "
        "of the running processes, so their cached bytes stay in one row",
        "Processes of other users are summed together",
    ]
    text = ""
    for size in ((100, 30), (60, 16)):
        with launch(binary, size=size) as scan:
            scan.shows("Scanning this system")
            for limitation in limitations:
                scan.send("limit", limitation)
            scan.finish_scan(models.fixture, HEADLINE)
            scan.shows("SHARE OF VIEW")
            footer = scan.screen.display[-2]
            assert limitations[0][:30] in footer and HEADLINE[:12] not in footer, footer

            scan.press(b"?")
            scan.until(lambda: scan.screen.display[0].strip() == "ncmu Help")
            lines = scroll_help(scan)
            help_text = " ".join(" ".join(lines).split())
            assert " r Scan this system again, keeping the view " in help_text, lines
            about = help_text.split("About this snapshot:")[1]
            for line in (HEADLINE, *limitations):
                assert line in about, (line, about)
            text += help_text
            scan.press(b"x")
            scan.until(lambda: "SHARE OF VIEW" in scan.text())
            scan.exit()
    return text


def quit_time(binary, models, rescanning):
    """Print and return the times from pressing q to the reaped process."""
    times = []
    for _ in range(5):
        with launch(binary) as scan:
            if rescanning:
                browse(scan, models.fixture)
                rescan(scan)
            else:
                scan.shows("Scanning this system")
            scan.send("begin")
            scan.block()
            start = time.monotonic()
            scan.exit()
            times.append(time.monotonic() - start)
    name = "rescan" if rescanning else "first scan"
    print(f"q with a blocked worker, {name}: " +
        ", ".join(f"{1000 * t:.1f} ms" for t in times), flush=True)
    return times


@contextmanager
def situation(binary, models, name, **options):
    """A first scan or rescan with a blocked worker, or the idle browser."""
    with launch(binary, **options) as scan:
        prepare_situation(scan, models, name)
        yield scan


def prepare_situation(scan, models, name):
    if name == "first scan":
        scan.shows("Scanning this system")
    else:
        browse(scan, models.fixture)
    if name == "rescan":
        rescan(scan)
    if name != "browser":
        scan.send("begin")
        scan.block()


def termination_signals(binary, models):
    for name in ("first scan", "rescan", "browser"):
        for sig in TERMINATION_SIGNALS:
            with situation(binary, models, name) as scan:
                assert termios.tcgetattr(scan.slave) != scan.attributes
                if sig == signal.SIGINT:
                    scan.press(b"\x03")
                else:
                    scan.process.send_signal(sig)
                status = scan.reap()
                assert status == -sig, (name, sig, status, scan.output[-4096:])
                assert_restored(scan)


def termination_signals_during_stopped_output(binary, models):
    for name in ("browser", "first scan"):
        for sig in TERMINATION_SIGNALS:
            with situation(binary, models, name) as scan:
                # Ctrl-S stops terminal output. Ctrl-L forces a redraw.
                scan.press(b"\x13\x0c")
                wait_in_write(scan)
                scan.process.send_signal(sig)
                status = scan.reap()
                assert status == -sig, (name, sig, status, scan.output[-4096:])
                assert_restored(scan)


BACKGROUND_STOP_MARKER = b"\x1b]2;ncmu-job-control-stop\x07"


def supervise_background_termination(binary, snapshot, channel, signum):
    """Keep the application's process group in a session with its parent."""
    sig = signal.Signals(int(signum))
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)
    signal.signal(signal.SIGTTOU, signal.SIG_IGN)

    def foreground_child():
        os.tcsetpgrp(0, os.getpgrp())
        for job_signal in (*TERMINATION_SIGNALS, signal.SIGTTOU, signal.SIGTTIN):
            signal.signal(job_signal, signal.SIG_DFL)
        signal.pthread_sigmask(signal.SIG_UNBLOCK,
            (*TERMINATION_SIGNALS, signal.SIGTTOU, signal.SIGTTIN))

    with socket.socket(fileno=int(channel)) as peer:
        process = subprocess.Popen([binary, snapshot],
            process_group=0, preexec_fn=foreground_child)
        try:
            command = peer.recv(1)
            if not command:
                return
            assert command == b"b"
            assert os.tcgetpgrp(0) == process.pid
            os.tcsetpgrp(0, os.getpgrp())
            process.send_signal(sig)
            status = 0

            def stopped_or_exited():
                nonlocal status
                waited, status = os.waitpid(process.pid, os.WNOHANG | os.WUNTRACED)
                return waited != 0

            wait_for(stopped_or_exited)
            if not os.WIFSTOPPED(status):
                process.returncode = os.waitstatus_to_exitcode(status)
                raise AssertionError((sig.name, "exited before job-control stop", process.returncode))
            peer.sendall(bytes([os.WSTOPSIG(status)]))
            # Delimit the PTY output at the stop, even if delivery to the master lags.
            os.write(1, BACKGROUND_STOP_MARKER)
            if peer.recv(1) == b"r":
                os.tcsetpgrp(0, process.pid)
                process.send_signal(signal.SIGCONT)
                assert process.wait(timeout=WAIT) == -sig
        finally:
            if process.poll() is None:
                process.kill()
                process.wait(timeout=WAIT)


def background_termination(binary, snapshot, sig):
    master, slave = pty.openpty()
    driver, supervisor = socket.socketpair()
    with driver, supervisor:
        terminal = Terminal(master, None)
        try:
            set_size(slave, 100, 30)
            attributes = termios.tcgetattr(slave)
            assert not (attributes[3] & termios.TOSTOP)
            driver.settimeout(WAIT)
            process = subprocess.Popen(
                [sys.executable, "-B", __file__, "--supervise-background-termination",
                    binary, str(snapshot), str(supervisor.fileno()), str(int(sig))],
                stdin=slave, stdout=slave, start_new_session=True,
                pass_fds=(supervisor.fileno(),),
                env={**os.environ, "TERM": "xterm-256color", "COLORTERM": "",
                    "LC_ALL": "C.UTF-8", "NCMU_TEST_FRAME_MARKER": "1"},
            )
            terminal.process = process
            supervisor.close()
            try:
                terminal.frame(timeout=WAIT)
                assert any("SHARE OF VIEW" in row for row in terminal.screen.display)
                enter = b"\x1b[?1049h"
                leave = b"\x1b[?1049l"
                assert terminal.output.rfind(enter) > terminal.output.rfind(leave)
                assert termios.tcgetattr(slave) != attributes

                driver.sendall(b"b")
                stopped = driver.recv(1)
                assert stopped == bytes([signal.SIGTTOU]), (sig.name, stopped)
                deadline = time.monotonic() + WAIT
                while BACKGROUND_STOP_MARKER not in terminal.output:
                    terminal.read(deadline)
                output_at_stop = terminal.output.split(BACKGROUND_STOP_MARKER, 1)[0]
                left_before_stop = output_at_stop.rfind(leave) > output_at_stop.rfind(enter)

                driver.sendall(b"r")
                assert process.wait(timeout=WAIT) == 0, sig.name
                assert termios.tcgetattr(slave) == attributes, sig.name
                assert left_before_stop, f"{sig.name}: alternate screen still active at SIGTTOU stop"
            finally:
                driver.shutdown(socket.SHUT_WR)
                process.wait(timeout=WAIT)
        finally:
            terminal.close()
            os.close(slave)


def hangup(binary, models):
    for name in ("first scan", "rescan"):
        # With a controlling terminal the kernel also sends SIGHUP, but the
        # poll can see the hangup first and exit with status 1 before it.
        for controlling, expected in ((False, {1}), (True, {1, -signal.SIGHUP})):
            with situation(binary, models, name, controlling=controlling) as scan:
                scan.close()
                status = scan.reap(timeout=10)
                assert status in expected, (name, controlling, status)


def ignored_signals(binary, models):
    for sig in TERMINATION_SIGNALS:
        with situation(binary, models, "first scan", ignored=[sig]) as scan:
            scan.process.send_signal(sig)
            # A frame of the new width shows that the process still runs its loop.
            scan.resize(80, 24)
            scan.until(lambda: len(scan.screen.display[0].rstrip()) == 79)
            status = Path(f"/proc/{scan.process.pid}/status").read_text()
            assert int(re.search(r"SigIgn:\s+(\w+)", status)[1], 16) & 1 << sig - 1
            scan.exit()


def error_with_blocked_worker(binary, models):
    model = copy.deepcopy(models.original)
    # Both processes under one program group, so their RSS is added up.
    program = models.hierarchy(model, "program")
    program["parent"][program["name"].index("editor (11)")] = program["name"].index("shell ×1")
    path = models.write("overflow.json", model)
    with launch(binary, variables={"NCMU_TEST_OVERFLOW_RSS": "1"}) as scan:
        browse(scan, path)
        rescan(scan)
        scan.send("begin")
        scan.block()
        scan.press(b"5")
        scan.until(lambda: "[5 Program]" in scan.screen.display[1])
        names, _, _ = rows_of(scan)
        target = next(i for i, name in enumerate(names) if name.endswith("shell ×1"))
        scan.press(b"j" * target)
        assert scan.reap(timeout=10) == 1
        assert b"ncmu: Process RSS total overflow" in scan.output, scan.output[-4096:]
        assert_restored(scan)


# An operating system command and a parameter that ncurses never sends, then
# a newline and the C1 and bidirectional controls.
HOSTILE = "\x1b]666;Z\x07\x1b[31337mn\nl\x9bc\u202er\u2066i"
SHOWN = "?]666;Z??[31337mn?l?c?r?i"
FORBIDDEN = [text.encode() for text in
    ("\x1b]666", "\x1b[31337", "n\nl", "n\r\nl", "\x9b", "\u202e", "\u2066")]
# A file name as the model file spells it, with bytes that are no UTF-8, and the
# other bidirectional controls. Those bytes are shown as their escapes.
UNDECODABLE = "By%FF%C0%F5\u202a\u202d\u2067\u2069\u200f\u061c\u2028"
UNDECODABLE_SHOWN = "By%FF%C0%F5" + 7 * "?"
# 0xff and 0xc0 are in no UTF-8, and nothing else here has these characters.
FORBIDDEN += [b"\xff", b"\xc0"] + [character.encode() for character in
    "\u202a\u202d\u2067\u2069\u200f\u061c\u2028"]


def assert_clean(scan):
    for forbidden in FORBIDDEN:
        assert forbidden not in scan.output, (forbidden, scan.output[-4096:])


def hostile_reasons(binary, models):
    with launch(binary) as scan:
        scan.shows("Scanning this system")
        scan.send("fail", "Aa" + HOSTILE)
        assert scan.reap() == 1
        assert f"ncmu: Aa{SHOWN}\r\n".encode() in scan.output, scan.output[-4096:]
        assert_clean(scan)

    with launch(binary) as scan:
        browse(scan, models.fixture)
        rescan(scan)
        scan.send("fail", "Bb" + HOSTILE)
        scan.shows(f"Rescan failed: Bb{SHOWN}")
        assert_clean(scan)
        scan.exit()


def hostile_names(binary, models):
    model = copy.deepcopy(models.original)
    program_name = "Pr" + HOSTILE
    model["processes"]["10"]["program"] = program_name
    model["processes"]["10"]["comm"] = program_name
    for hierarchy in ("process", "program"):
        names = models.hierarchy(model, hierarchy)["name"]
        names[names.index("shell (10)")] = f"{program_name} (10)"
    groups = models.hierarchy(model, "program")["name"]
    groups[groups.index("shell ×1")] = f"{program_name} ×1"
    files = models.hierarchy(model, "file")["name"]
    files[files.index("documents")] = "Fi" + HOSTILE
    other = files.index("logs")
    files[other] = UNDECODABLE
    models.hierarchy(model, "file")["notes"] = {str(other): "No" + HOSTILE}
    path = models.write("hostile.json", model)

    with launch(binary, size=(150, 45)) as scan:
        screen = scan.screen
        scan.shows("Scanning this system")
        scan.send("limit", "Li" + HOSTILE)
        scan.send("begin")
        scan.send("work", 1, 99, "Wo" + HOSTILE)
        scan.until(lambda: "Wo" + SHOWN in scan.text() and "Li" + SHOWN in scan.text())
        scan.send("end", "En" + HOSTILE)
        scan.shows("En" + SHOWN)

        scan.finish_scan(path, "He" + HOSTILE)
        scan.shows("SHARE OF VIEW")
        assert "He" + SHOWN in screen.display[0], screen.display[0]
        assert "Li" + SHOWN in screen.display[-2], screen.display[-2]
        scan.press(b"?")
        scan.until(lambda: screen.display[0].strip() == "ncmu Help")
        assert "He" + SHOWN in scan.text() and "Li" + SHOWN in scan.text(), scan.text()
        scan.press(b"x")
        scan.shows("SHARE OF VIEW")

        def panel():
            return "\n".join(line[:43] for line in screen.display[6:-6])

        def cursor():
            """The selected row's position and text."""
            return next((y, line[82:]) for y, line in enumerate(screen.display[8:-6], start=8)
                if line[72] == "▏")

        def select_and_read_panel(text):
            """Move down until the row holding the text is selected."""
            scan.press(HOME)
            scan.until(lambda: screen.display[8][72] == "▏")
            while text not in cursor()[1]:
                before = cursor()
                scan.press(b"j")
                scan.until(lambda: cursor() != before)
            assert text in panel(), (text, scan.text())

        # The process list, then the file list.
        for split, text in ((b"4", f"Pr{SHOWN} (10)"), (b"6", "Fi" + SHOWN)):
            scan.press(HOME + split)
            scan.until(lambda: text in "\n".join(line[43:] for line in screen.display[8:-6]))
            select_and_read_panel(text)
        # Further down the same list, with a note that its panel wraps.
        select_and_read_panel(UNDECODABLE_SHOWN)
        assert "No?]666;Z" in panel(), scan.text()
        assert_clean(scan)
        scan.exit()
        assert_clean(scan)


def idle_resources(binary, models):
    def switches(scan):
        result = {}
        for thread in scan.threads():
            status = Path(f"/proc/{scan.process.pid}/task/{thread}/status").read_text()
            result[thread] = int(re.search(r"\nvoluntary_ctxt_switches:\s+(\d+)", status)[1])
        return result

    def assert_idle(scan):
        # Let the last frame's writes and any exiting thread finish.
        time.sleep(0.5)
        before = switches(scan)
        time.sleep(1.5)
        assert switches(scan) == before, (before, switches(scan))

    def settled(scan, expected):
        deadline = time.monotonic() + WAIT
        while (now := (len(scan.threads()), scan.descriptors())) != expected:
            assert time.monotonic() < deadline, (now, expected)
            time.sleep(0.01)

    with launch(binary) as scan:
        browse(scan, models.fixture)
        deadline = time.monotonic() + WAIT
        while len(scan.threads()) != 1:
            assert time.monotonic() < deadline, scan.threads()
            time.sleep(0.01)
        assert_idle(scan)
        expected = (1, scan.descriptors())

        for outcome in ("finish", "fail", "finish", "fail", "finish"):
            rescan(scan)
            scan.send("begin")
            scan.send("work", 1, 99, "counting")
            scan.until(lambda: scan.screen.display[0].rstrip().endswith(" Processes"))
            assert len(scan.threads()) > 1 and scan.descriptors() > expected[1]
            if outcome == "fail":
                scan.send("fail", "the scripted scan gave up")
                scan.shows("Rescan failed")
            else:
                scan.finish_scan(models.fixture)
                scan.until(lambda: "%" not in scan.screen.display[0])
            settled(scan, expected)
        assert_idle(scan)
        scan.exit()


def job_control_suspend(binary, fixture, stage):
    ignored = (signal.SIGTSTP,) if stage == "ignored" else ()
    with launch(binary, job_control=stage != "orphan", ignored=ignored,
                variables={"NCMU_FRAME_STATS": "1"} if stage in ("bg-term", "stop-term") else {}) as scan:
        scan.shows("Scanning this system")
        if stage != "first":
            browse(scan, fixture)
        if stage == "rescan":
            rescan(scan)
        if stage in ("ignored", "help"):
            scan.press(b"?")
            scan.shows("ncmu Help")
        if stage == "small":
            scan.resize(40, 10)
            scan.shows("Window too small")
        if stage == "redraw":
            scan.press(b"\x13\x0c")
            wait_in_write(scan)
        scan.press(b"\x1a")  # Ctrl-Z, delivered by the line discipline.
        if stage in ("ignored", "orphan"):
            if stage == "ignored":
                scan.press(b"x")
            else:
                scan.resync_frame()
            scan.shows("SHARE OF VIEW")
            scan.exit()
            return
        if stage == "redraw":
            scan.press(b"\x11")

        expect_job_stop(scan, signal.SIGTSTP, parse_frames=False)
        if stage in ("bg-term", "stop-term", "bg-fg"):
            os.tcsetpgrp(scan.slave, os.getpgrp())
            shell_output = bytes(scan.output)
            if stage != "stop-term":
                scan.process.send_signal(signal.SIGCONT)
                expect_job_stop(scan, signal.SIGTTOU, parse_frames=False)
                assert scan.output == shell_output
            if stage != "bg-fg":
                scan.process.send_signal(signal.SIGTERM)
                scan.process.send_signal(signal.SIGCONT)
                assert scan.reap() == -signal.SIGTERM
                assert scan.output == shell_output
                assert_restored(scan)
                return
            os.tcsetpgrp(scan.slave, scan.process.pid)

        scan.pending = b""
        if stage not in ("help", "small"):
            scan.resize(120, 35)
        scan.process.send_signal(signal.SIGCONT)
        scan.resync_frame()
        if stage == "help":
            assert "ncmu Help" in scan.text()
            scan.press(b"x")
        elif stage == "small":
            assert "Window too small" in scan.text()
            scan.resize(120, 35)
        else:
            quit_row = 0 if stage == "first" else 34
            assert scan.screen.display[quit_row][113:] == "q Quit ", scan.text()
        if stage in ("first", "rescan"):
            scan.finish_scan(fixture)
            scan.until(lambda: "SHARE OF VIEW" in scan.text() and "%" not in scan.screen.display[0])
        else:
            scan.shows("SHARE OF VIEW")
        scan.process.send_signal(signal.SIGTERM)
        assert scan.reap() == -signal.SIGTERM
        assert_restored(scan)


def drain_job_output(scan, *, parse_frames=True):
    while select.select([scan.master], [], [], 0)[0]:
        chunk = scan.read(time.monotonic() + WAIT)
        if not chunk:
            break
        if parse_frames:
            scan.pending += chunk
    if parse_frames:
        while scan.consume_frame():
            pass


def wait_job_status(scan, *, parse_frames=True):
    status = 0

    def reported():
        nonlocal status
        drain_job_output(scan, parse_frames=parse_frames)
        pid, status = os.waitpid(scan.process.pid, os.WNOHANG | os.WUNTRACED)
        return pid != 0

    wait_for(reported)
    if not os.WIFSTOPPED(status):
        scan.process.returncode = os.waitstatus_to_exitcode(status)
    drain_job_output(scan, parse_frames=parse_frames)
    return status


def expect_job_stop(scan, expected, *, parse_frames=True):
    status = wait_job_status(scan, parse_frames=parse_frames)
    assert os.WIFSTOPPED(status) and os.WSTOPSIG(status) == expected, (expected, status)
    assert_restored(scan)


def job_control_case(binary, models, name, case):
    if case == "orphan-background":
        orphaned_background(binary, models, name)
        return
    variables = {"NCMU_FRAME_STATS": "1"}
    if case.startswith("repeat-"):
        variables.update(NCMU_TEST_SIGNAL_AT=case.removeprefix("repeat-"),
                         NCMU_TEST_SIGNAL=str(int(signal.SIGTSTP)))
    if case in ("endwin-term", "endwin-hangup"):
        endwin_signal = signal.SIGTERM if case == "endwin-term" else signal.SIGHUP
        variables.update(NCMU_TEST_SIGNAL_AT="endwin", NCMU_TEST_SIGNAL=str(int(endwin_signal)))
        if case == "endwin-hangup":
            variables["NCMU_TEST_LOSE_WINDOW_SIZE"] = "1"

    with situation(binary, models, name, job_control=case != "orphan-foreground",
                   variables=variables) as scan:
        pid = scan.process.pid

        def foreground(group):
            os.tcsetpgrp(scan.slave, group)

        def resume():
            os.killpg(pid, signal.SIGCONT)

        if case == "masks":
            expected = sum(1 << (sig - 1) for sig in (*TERMINATION_SIGNALS,
                signal.SIGWINCH, signal.SIGTSTP, signal.SIGTTIN, signal.SIGTTOU))
            tasks = scan.threads()
            if name != "browser":
                assert len(tasks) >= 3, tasks
            for thread in tasks:
                status = Path(f"/proc/{pid}/task/{thread}/status").read_text()
                mask = int(re.search(r"SigBlk:\s+(\w+)", status)[1], 16)
                assert mask & expected == (0 if int(thread) == pid else expected), (thread, hex(mask))
                assert not mask & (1 << (signal.SIGCONT - 1)), (thread, hex(mask))
            scan.exit()
            return

        # Use the signal directly so the line discipline cannot drop a
        # progress frame which the driver has not read yet.
        scan.process.send_signal(signal.SIGTSTP)
        if case == "orphan-foreground":
            scan.until(lambda: b"\x1b[?1049l" in scan.output)
            scan.resize(110, 32)
            quit_row = 0 if name == "first scan" else 31
            scan.until(lambda: scan.screen.display[quit_row][103:] == "q Quit ")
            assert termios.tcgetattr(scan.slave) != scan.attributes
            scan.exit()
            return
        if case in ("endwin-term", "endwin-hangup"):
            status = wait_job_status(scan)
            assert os.WIFSIGNALED(status) and os.WTERMSIG(status) == endwin_signal, status
            assert_restored(scan)
            left = scan.output.rindex(b"\x1b[?1049l")
            restored = scan.output[left:]
            assert restored.count(b"\x1b[?1l\x1b>") == 1
            if case == "endwin-hangup":
                assert restored.endswith(b"\x1b[?1l\x1b>"), restored
            return

        expect_job_stop(scan, signal.SIGTSTP)
        if case == "repeat-tcflow":
            resume()
            expect_job_stop(scan, signal.SIGTSTP)
        foreground(os.getpgrp())
        shell_output = bytes(scan.output)

        if case.startswith("bg-") or case == "repeat-tcflow":
            for _ in range(3):
                resume()
                expect_job_stop(scan, signal.SIGTTOU)
                assert scan.output == shell_output

        termination = {sig.name: sig for sig in TERMINATION_SIGNALS}
        requested = termination.get(case.rsplit("-", 1)[-1])
        if case == "repeat-tcflow":
            requested = signal.SIGTERM
        if requested is not None:
            scan.process.send_signal(requested)
            resume()
            status = wait_job_status(scan)
            assert os.WIFSIGNALED(status) and os.WTERMSIG(status) == requested, status
            assert scan.output == shell_output
            assert_restored(scan)
            return

        scan.pending = b""
        scan.resize(120, 35)
        foreground(pid)
        resume()
        quit_row = 0 if name == "first scan" else 34
        scan.until(lambda: scan.screen.display[quit_row][113:] == "q Quit ")
        assert termios.tcgetattr(scan.slave) != scan.attributes
        scan.resize(110, 32)
        quit_row = 0 if name == "first scan" else 31
        scan.until(lambda: scan.screen.display[quit_row][103:] == "q Quit ")
        scan.exit()


def orphaned_background(binary, models, name):
    """Keep the session alive after the stopped job loses its parent."""
    import ctypes
    from types import SimpleNamespace

    assert ctypes.CDLL(None).prctl(36, 1, 0, 0, 0) == 0  # PR_SET_CHILD_SUBREAPER
    master, slave = pty.openpty()
    attributes = termios.tcgetattr(slave)
    set_size(slave, 100, 30)
    pid_in, pid_out = os.pipe()
    orphan_in, orphan_out = os.pipe()
    session_in, session_out = os.pipe()
    control_in, control = os.pipe()
    block_in, block = os.pipe()
    report, report_out = os.pipe()
    leader = os.fork()
    if leader == 0:
        os.setsid()
        fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
        signal.signal(signal.SIGTTOU, signal.SIG_IGN)
        os.close(session_out)
        middle = os.fork()
        if middle == 0:
            try:
                def foreground():
                    os.tcsetpgrp(0, os.getpgrp())
                    signal.signal(signal.SIGTTOU, signal.SIG_DFL)
                    signal.signal(signal.SIGHUP, signal.SIG_IGN)

                child = subprocess.Popen([binary], stdin=slave, stdout=slave, stderr=slave,
                    process_group=0, preexec_fn=foreground, pass_fds=(control_in, block_in, report_out),
                    env={**os.environ, "TERM": "xterm-256color", "NCMU_TEST_FRAME_MARKER": "1",
                         "NCMU_TEST_MODE": "driven", "NCMU_TEST_CONTROL": str(control_in),
                         "NCMU_TEST_BLOCK": str(block_in), "NCMU_TEST_REPORT": str(report_out)})
                os.write(pid_out, f"{child.pid}\n".encode())
                _, status = os.waitpid(child.pid, os.WUNTRACED)
                assert os.WIFSTOPPED(status) and os.WSTOPSIG(status) == signal.SIGTSTP, status
                assert os.read(orphan_in, 1) == b"x"
                os.tcsetpgrp(slave, os.getpgid(os.getppid()))
                os._exit(0)
            finally:
                os._exit(1)
        os.waitpid(middle, 0)
        os.read(session_in, 1)
        os._exit(0)

    pid = None
    scan = None
    try:
        for fd in (pid_out, orphan_in, session_in, control_in, block_in, report_out):
            os.close(fd)
        assert select.select([pid_in], [], [], WAIT)[0], "No job from session leader"
        pid = int(os.read(pid_in, 64))
        scan = Scan(master, slave, attributes, SimpleNamespace(pid=pid), control, report, block)
        prepare_situation(scan, models, name)
        os.kill(pid, signal.SIGTSTP)
        # The middle process owns waitpid until it exits. Observe the actual
        # group stop before telling it to reclaim the terminal and exit.
        status_path = Path(f"/proc/{pid}/status")
        wait_for(lambda: re.search(r"^State:\s+T", status_path.read_text(), re.M))
        drain_job_output(scan)
        assert_restored(scan)
        shell_output = bytes(scan.output)
        os.write(orphan_out, b"x")
        assert select.select([scan.pidfd], [], [], WAIT)[0], "Orphaned background job did not exit"
        _, status = os.waitpid(pid, 0)
        pid = None
        drain_job_output(scan)
        assert os.waitstatus_to_exitcode(status) == 1, status
        assert scan.output[len(shell_output):] == b"ncmu: Cannot return to the terminal\r\n"
        assert_restored(scan)
    finally:
        if pid is not None:
            os.kill(pid, signal.SIGKILL)
        os.close(orphan_out)
        os.close(session_out)
        os.waitpid(leader, 0)
        if pid is not None:
            os.waitpid(pid, 0)
        if scan is not None:
            os.close(scan.pidfd)
        for fd in (master, slave, pid_in, control, block, report):
            os.close(fd)


def input_flush_case(binary, models, name, kind):
    variables = {}
    gate = models.directory / "flush-after-poll"
    mid_escape = kind.startswith("escape-")
    action = kind.removeprefix("escape-")
    if action != "flood":
        variables["NCMU_TEST_FLUSH_GATE"] = str(gate)
        variables["NCMU_TEST_FLUSH_AFTER_POLL"] = str(int(
            signal.SIGTSTP if action == "suspend" else signal.SIGINT))
        if mid_escape:
            variables["NCMU_TEST_FLUSH_SKIP"] = "1"
    with situation(binary, models, name, job_control=True, variables=variables) as scan:
        def check_mode():
            attributes = termios.tcgetattr(scan.slave)
            assert not attributes[3] & termios.ICANON
            assert attributes[6][termios.VMIN] == attributes[6][termios.VTIME] == 0, attributes

        def suspend_and_resume(*, allow_output_flush=False):
            expect_job_stop(scan, signal.SIGTSTP, parse_frames=not allow_output_flush)
            scan.pending = b""
            scan.process.send_signal(signal.SIGCONT)
            if allow_output_flush:
                scan.resync_frame()
            else:
                scan.frame()
            check_mode()

        nested = None
        if name != "first scan" and action != "interrupt":
            # Open a nested view so a spurious Escape after resume visibly closes it.
            names, _, cursor = rows_of(scan)
            target = next(i for i, row in enumerate(names) if row.endswith("Cached files"))
            scan.press(b"j" * (target - cursor) + b"k" * (cursor - target))
            scan.until(lambda: rows_of(scan)[2] == target)
            scan.press(b"\r")
            scan.until(lambda: scan.screen.display[-1].rstrip().endswith("q Back"))
            nested = view_of(scan)
            assert nested[1] == 0 and "Cached files" in nested[2], nested

        def assert_in_nested():
            current = view_of(scan)
            assert current[0] == nested[0], (current[0], nested[0])
            assert current[2].startswith(nested[2]), (current[2], nested[2])
            assert current[-1].rstrip().endswith("q Back"), current[-1]
            return current

        def verify_fresh_key():
            if name == "first scan":
                assert "Scanning this system" in scan.text() and scan.process.poll() is None
                # Both Down (escape sequence) and Ctrl-L must produce fresh frames
                # without a spurious Escape quitting the scan.
                scan.press(DOWN)
                scan.frame()
                assert "Scanning this system" in scan.text() and scan.process.poll() is None
                scan.press(b"\x0c")
                scan.frame()
                assert "Scanning this system" in scan.text() and scan.process.poll() is None
            else:
                if assert_in_nested()[1] != 0:
                    scan.press(HOME)
                    scan.until(lambda: assert_in_nested()[1] == 0)
                scan.press(DOWN)
                scan.until(lambda: assert_in_nested()[1] == 1)
                current = assert_in_nested()
                assert current[2] == nested[2] + " › File data", current[2]
                assert current[0][1].endswith("File data"), current[0]

        # Arm the deterministic hook on the first input poll that reports a
        # key. No input is sent until the stop or exit has been observed.
        if action == "flood":
            for index, delay in enumerate((0.0002, 0.0005, 0.001, 0.002, 0.004, 0.006)):
                burst = (b"k" + DOWN) * 50 if index % 2 else b"jk" * 100
                scan.press(burst)
                time.sleep(delay)
                scan.press(b"\x1a")
                suspend_and_resume(allow_output_flush=True)
                if name == "first scan":
                    assert "Scanning this system" in scan.text() and scan.process.poll() is None
                else:
                    assert_in_nested()
            verify_fresh_key()
            scan.press(b"jk" * 100)
            time.sleep(0.001)
            scan.press(b"\x03")
        else:
            gate.touch()
            scan.press(DOWN if mid_escape else b"j")
            scan.await_report(b"Input flushed after poll\n")
            if action == "suspend":
                suspend_and_resume()
                if name != "first scan":
                    assert view_of(scan) == nested, (view_of(scan), nested)
                verify_fresh_key()
                if name != "first scan":
                    scan.press(b"q")
                    scan.until(lambda: scan.screen.display[-1].rstrip().endswith("q Quit"))
                scan.exit()
                assert_restored(scan)
                return
        status = wait_job_status(scan, parse_frames=action != "flood")
        assert os.WIFSIGNALED(status) and os.WTERMSIG(status) == signal.SIGINT, status
        assert_restored(scan)


LITERAL = re.compile(r"""
    //[^\n]* | /\*.*?\*/ | /\+.*?\+/
  | (?<![\w])r"(?P<raw>[^"]*)" | `(?P<backtick>[^`]*)`
  | "(?P<string>(?:\\.|[^"\\])*)" | '(?P<char>\\[^']+|[^'\\\n])'
""", re.VERBOSE | re.DOTALL)
ESCAPE = re.compile(r"\\(u[0-9a-fA-F]{4}|U[0-9a-fA-F]{8}|x[0-9a-fA-F]{2}|&\w+;|.)", re.DOTALL)
BANNED = re.compile("census|budget|kcore|pfn|\u2014", re.IGNORECASE)


def literals(source):
    """The values of the string and character literals in D source."""
    def unescape(match):
        escape = match[1]
        if escape[0] in "uUx" and len(escape) > 1:
            return chr(int(escape[1:], 16))
        if escape == "&mdash;":
            return "\u2014"
        return {"n": "\n", "t": "\t", "r": "\r"}.get(escape, escape)

    for match in LITERAL.finditer(source):
        for kind in ("raw", "backtick"):
            if match[kind] is not None:
                yield match[kind]
        for kind in ("string", "char"):
            if match[kind] is not None:
                yield ESCAPE.sub(unescape, match[kind])


def wording(source_directory, help_text):
    sample = r"""a("x\u2014y"); // "no"
        /* "no" */ b('"', "q\"r", `s`, r"t\");"""
    assert list(literals(sample)) == ["x\u2014y", '"', 'q"r', "s", "t\\"]

    files = [path for path in Path(source_directory).rglob("*.d")
        if not path.name.endswith("_test.d")]
    found = [(path.name, literal) for path in files
        for literal in literals(path.read_text(encoding="utf-8"))]
    assert ("render.d", "q Quit") in found, len(found)
    # "/proc/kcore" is a path the program opens, not wording it shows, and
    # "start_pfn:" a key the program parses from /proc/zoneinfo.
    offending = [entry for entry in found
        if entry[1] not in ("/proc/kcore", "start_pfn:") and BANNED.search(entry[1])]
    assert not offending, offending
    assert "Fair share divides" in help_text
    assert not BANNED.search(help_text), BANNED.search(help_text)


if __name__ == "__main__":
    if sys.argv[1:2] == ["--input-flush"]:
        binary, fixture, name, kind = sys.argv[2:]
        with tempfile.TemporaryDirectory() as directory:
            input_flush_case(binary, Models(fixture, directory), name, kind)
        sys.exit()
    if sys.argv[1:2] == ["--job-control-case"]:
        binary, fixture, name, case = sys.argv[2:]
        with tempfile.TemporaryDirectory() as directory:
            job_control_case(binary, Models(fixture, directory), name, case)
        sys.exit()
    if sys.argv[1:2] == ["--job-control-suspend"]:
        job_control_suspend(*sys.argv[2:])
        sys.exit()
    if sys.argv[1:2] == ["--supervise-background-termination"]:
        supervise_background_termination(*sys.argv[2:])
        sys.exit()
    if sys.argv[1:2] == ["--oom"]:
        binary, fixture, trigger, stage = sys.argv[2:]
        assert trigger in ("worker", "result", "foreground", "coordinator", "eager")
        assert stage in ("first", "rescan")
        with tempfile.TemporaryDirectory() as directory:
            exits_without_memory(binary, Models(fixture, directory), trigger, stage == "rescan")
        sys.exit()
    burst_cases = {
        "slicing": sliced_input,
        "accounting-viewport": accounting_preserves_viewport,
        "accounting-resize": accounting_expansion_after_resize,
        "mixed": mixed_input_across_frames,
        "completion": completion_during_sliced_input,
        "termination": termination_during_sliced_input,
    }
    if sys.argv[1:2] == ["--input-burst"]:
        case, binary, fixture = sys.argv[2:]
        with tempfile.TemporaryDirectory() as directory:
            burst_cases[case](binary, Models(fixture, directory))
        print(f"PTY input burst {case} passed")
        sys.exit()
    binary, fixture, source = sys.argv[1:]
    for stage in ("first", "rescan", "browse", "ignored", "redraw", "bg-term",
                  "stop-term", "bg-fg", "help", "small", "orphan"):
        subprocess.run([sys.executable, __file__, "--job-control-suspend", binary, fixture, stage],
                       start_new_session=True, check=True, timeout=WAIT * 2)
    cases = ("masks", "fg", "bg-fg", "repeat-endwin", "repeat-raise", "repeat-tcflow",
             "endwin-term", "endwin-hangup", "orphan-foreground", "orphan-background",
             *(f"{stage}-{sig.name}" for stage in ("bg", "stop") for sig in TERMINATION_SIGNALS))
    for name in ("first scan", "rescan", "browser"):
        for kind in ("suspend", "interrupt", "escape-suspend", "escape-interrupt", "flood"):
            subprocess.run([sys.executable, __file__, "--input-flush", binary, fixture, name, kind],
                           start_new_session=True, check=True, timeout=WAIT * 2)
        for case in cases:
            subprocess.run([sys.executable, __file__, "--job-control-case", binary, fixture, name, case],
                           start_new_session=True, check=True, timeout=WAIT * 2)
    with tempfile.TemporaryDirectory() as directory:
        models = Models(fixture, directory)
        first_scan(binary, models)
        failed_first_scan(binary, models)
        error_on_scan_thread(binary, models)
        failed_check_on_worker(binary, models)
        for trigger in ("worker", "result", "foreground", "coordinator", "eager"):
            for rescanning in (False, True):
                exits_without_memory(binary, models, trigger, rescanning)
        limitations_that_do_not_fit(binary, models)
        overwide_grapheme(binary, models)
        unwritable_stderr(binary, models)
        keys_before_completion(binary, models)
        for case in burst_cases.values():
            case(binary, models)
        recorded_signal_wins(binary, models)
        signal_stops_queued_keys(binary, models)
        resize_signal_during_write(binary, models)
        signals_during_exit_report(binary, models)
        signals_during_setup(binary, models)
        thread_limit(binary, models)
        scans_during_collections(binary, models)
        help_and_redraw_keys(binary, models)
        percentage_is_rounded_down(binary, models)
        rescan_keeps_view(binary, models)
        rescan_keeps_overlays(binary, models)
        failed_rescan(binary, models)
        failed_engine_preparation(binary, models)
        saved_snapshot(binary, models)
        help_text = help_and_footer(binary, models)
        termination_signals(binary, models)
        termination_signals_during_stopped_output(binary, models)
        snapshot = models.saved("background-termination.json.gz", models.original)
        for sig in TERMINATION_SIGNALS:
            background_termination(binary, snapshot, sig)
        hangup(binary, models)
        ignored_signals(binary, models)
        error_with_blocked_worker(binary, models)
        hostile_reasons(binary, models)
        hostile_names(binary, models)
        idle_resources(binary, models)
        wording(source, help_text)
        measured = [quit_time(binary, models, rescanning) for rescanning in (False, True)]
        for times in measured:
            assert min(times) <= QUIT_BEST and max(times) <= QUIT_WORST, times
    print("PTY scan, rescan, signals, hostile names, idle and wording passed")
