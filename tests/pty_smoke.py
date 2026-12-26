"""Exercise the interactive UI using the synthetic gzip fixture."""

import errno
import fcntl
import gzip
import json
import os
import pty
import re
import select
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time
import tty
from contextlib import contextmanager

import pyte


TIMEOUT = 5
HOME = b"\x1bOH"
END = b"\x1bOF"
SHIFT_TAB = b"\x1b[Z"


def name_text(line):
    """A tree line without its trailing space and split tag."""
    return re.sub(r" ▸ by \w+$", "", line.rstrip())


class Screen(pyte.Screen):
    """pyte with CSI S, which ncurses uses to shift rows and pyte ignores."""

    def scroll_up(self, count=1):
        self.save_cursor()
        margins = self.margins
        self.cursor.y = margins.bottom if margins else self.lines - 1
        # pyte passes 0 for an omitted parameter, which means one row.
        for _ in range(count or 1):
            self.index()
        self.restore_cursor()


class ByteStream(pyte.ByteStream):
    csi = {**pyte.ByteStream.csi, "S": "scroll_up"}


class Terminal:
    def __init__(self, master, process):
        self.master = master
        self.process = process
        self.screen = Screen(100, 30)
        self.stream = ByteStream(self.screen)
        self.frames = 0
        self.pending = b""
        self.output = bytearray()

    def close(self):
        if self.master >= 0:
            os.close(self.master)
            self.master = -1

    def read(self, deadline):
        remaining = max(0, deadline - time.monotonic())
        assert select.select([self.master], [], [], remaining)[0], (
            f"Timed out after frame {self.frames}: {self.output[-4096:]!r}"
        )
        try:
            chunk = os.read(self.master, 4096)
        except OSError as error:
            if error.errno != errno.EIO:  # Linux reports PTY hangup as EIO.
                raise
            return b""
        self.output.extend(chunk)
        return chunk

    markers = re.compile(rb"\x1b]2;ncmu-frame:(\d+);([0-9a-f]*);([0-9a-f]*)\x07")

    def consume_frame(self):
        marker = self.markers.search(self.pending)
        if marker is None:
            return False
        assert int(marker[1]) == self.frames + 1, marker[0]
        self.phase, self.count = (bytes.fromhex(part.decode()).decode(errors="replace")
                                  for part in marker.groups()[1:])
        self.stream.feed(self.pending[:marker.start()])
        self.pending = self.pending[marker.end():]
        self.frames += 1
        return True

    def frame(self, timeout=TIMEOUT):
        deadline = time.monotonic() + timeout
        while not self.consume_frame():
            chunk = self.read(deadline)
            assert chunk, f"Terminal closed before frame {self.frames + 1}: {self.output[-4096:]!r}"
            self.pending += chunk

    def key(self, key, *, timeout=TIMEOUT):
        os.write(self.master, key)
        self.frame(timeout)

    def resize(self, width, height):
        self.screen.resize(lines=height, columns=width)
        set_size(self.master, width, height)
        self.process.send_signal(signal.SIGWINCH)
        self.frame()

    def quit(self):
        os.write(self.master, b"q")
        deadline = time.monotonic() + TIMEOUT
        while self.read(deadline):
            pass
        status = self.process.wait(timeout=max(0, deadline - time.monotonic()))
        assert status == 0, (status, self.output[-4096:])

    def tree_row(self, name):
        for row, line in enumerate(self.screen.display[8:-6], start=8):
            if name_text(line[57:]).endswith(name):
                return row, line
        raise AssertionError(f"Missing tree row {name!r}: {self.screen.display}")

    def select(self, name):
        row, _ = self.tree_row(name)
        self.key(HOME)
        if row > 8:
            self.key(b"j" * (row - 8))
        assert self.screen.display[row][47] == "▏", self.screen.display[row]

    def panel(self):
        return " ".join(" ".join(line[:29] for line in self.screen.display[7:-6]).split())


def set_size(fd, width, height):
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", height, width, 0, 0))


@contextmanager
def run(binary, fixture, colorterm="", *, size=(100, 30), queued_key=b"", **overrides):
    master, slave = pty.openpty()
    terminal = None

    def prepare():
        signal.signal(signal.SIGWINCH, signal.SIG_DFL)
        signal.pthread_sigmask(signal.SIG_UNBLOCK, (signal.SIGWINCH,))

    try:
        try:
            set_size(slave, *size)
            if queued_key:
                tty.setcbreak(slave)
                os.write(master, queued_key)
            process = subprocess.Popen(
                [binary, fixture],
                stdin=slave,
                stdout=slave,
                stderr=slave,
                preexec_fn=prepare,
                env={
                    **{key: value for key, value in os.environ.items() if key != "ESCDELAY"},
                    "TERM": "xterm-256color",
                    "COLORTERM": colorterm,
                    "LC_ALL": "C.UTF-8",
                    "NCMU_TEST_FRAME_MARKER": "1",
                    "NCMU_FRAME_STATS": "1",
                    **overrides,
                },
            )
        finally:
            os.close(slave)
        try:
            terminal = Terminal(master, process)
            terminal.screen.resize(lines=size[1], columns=size[0])
            yield terminal
        finally:
            if process.poll() is None:
                process.kill()
                process.wait(timeout=TIMEOUT)
    finally:
        if terminal is None:
            os.close(master)
        else:
            terminal.close()


def navigation(binary, fixture):
    with run(binary, fixture) as terminal:
        terminal.frame()
        screen = terminal.screen
        buttons = screen.display[1]
        assert "[2 Location]" in buttons, buttons
        assert screen.buffer[1][buttons.index("[2 Location]")].bg == "3a3a3a"
        assert screen.display[3].strip().startswith("RAM + swap ")
        assert screen.display[8][47] == "▏", screen.display[8]
        assert name_text(screen.display[8][57:]).endswith("RAM + swap"), screen.display[8]
        terminal.tree_row("Cached files")
        terminal.tree_row("Swap (logical size)")

        terminal.key(b"3")
        terminal.tree_row("user.slice")
        assert "›by unit›" in screen.display[3]
        terminal.key(b"1")
        terminal.select("Cached files")
        terminal.key(b"l")
        terminal.select("File data")
        assert "Split by: File (continued from Type)" in terminal.panel(), terminal.panel()
        terminal.key(b"\r")
        assert screen.display[8][47] == "▏" and name_text(screen.display[8]).endswith("File data")
        terminal.key(b"1")
        assert "Type is fully split here" in screen.display[-1], screen.display[-1]
        terminal.key(b" ")
        assert not any(name_text(line[57:]).endswith(" /") for line in screen.display[8:-6])
        terminal.key(b"6")
        terminal.tree_row("/")
        assert "[6 File]•" in screen.display[1]
        terminal.key(b"q")
        row, line = terminal.tree_row("File data")
        assert name_text(screen.display[8]).endswith("RAM + swap") and line[47] == "▏", screen.display
        terminal.key(HOME)

        terminal.key(b"2")
        terminal.select("Swap (logical size)")
        assert "Swapped data at its logical size" in terminal.panel(), terminal.panel()
        terminal.key(b"l")
        terminal.tree_row("Compressed in RAM")
        terminal.tree_row("On swap device")
        terminal.key(HOME)
        assert "RAM + swap" in screen.display[0]
        terminal.key(b"c")
        legend = "\n".join(screen.display[-5:-2])
        assert all(label in legend for label in ("RAM", "Swap")), legend

        terminal.key(b"4")
        terminal.select("shell (10)")
        _, fair = terminal.tree_row("shell (10)")
        assert "15.6 KiB" in fair, fair
        terminal.key(b"a")
        assert "represented" in screen.display[0]
        _, represented = terminal.tree_row("shell (10)")
        assert "15.7 KiB" in represented and represented[47] == "▏", represented

        terminal.key(b"l")
        terminal.select("editor (11)")
        panel = terminal.panel()
        for metric in ("Fair: 13.7 KiB", "Represented: 12.8 KiB", "RSS: 1.56 KiB"):
            assert metric in panel, panel

        terminal.key(b"?")
        assert screen.display[0].strip() == "ncmu Help"
        help_text = " ".join(" ".join(screen.display).split())
        for control in ("* Fold everything else", "1–7 Split", "a Toggle fair share", "c Cycle colouring"):
            assert control in help_text, help_text
        terminal.key(b"\x1b")

        for width in (80, 60):
            terminal.resize(width, 16)
            assert all(label in screen.display[5] for label in ("SHARE OF VIEW", "SIZE", "NAME"))
            assert "7 State" in screen.display[1] and "q Quit" in screen.display[-1]
        terminal.quit()

        stats = re.search(
            rb"NCMU_FRAME_STATS max=[\d.]+ ms mean=[\d.]+ ms frames=(\d+)"
            rb" cpu-max=([\d.]+) ms cpu-mean=([\d.]+) ms",
            terminal.output,
        )
        assert stats, terminal.output[-4096:]
        frames, maximum, mean = stats.groups()
        assert int(frames) >= 1 and 0 <= float(mean) <= float(maximum) < 100, stats[0]
        print(stats[0].decode())


def startup_key(binary, fixture):
    with run(binary, fixture, queued_key=b"j") as terminal:
        terminal.frame()
        terminal.frame()
        assert terminal.screen.display[9][47] == "▏", terminal.screen.display[9]
        terminal.quit()

        stats = re.search(rb"NCMU_FRAME_STATS max=([\d.]+) ms mean=[\d.]+ ms frames=1\b",
                          terminal.output)
        assert stats, terminal.output[-4096:]
        assert 0 < float(stats[1]) < TIMEOUT * 1000, stats[0]


def saved_help(binary, fixture):
    with run(binary, fixture, size=(100, 40)) as terminal:
        terminal.frame()
        screen = terminal.screen
        terminal.key(b"?")
        assert screen.display[0].strip() == "ncmu Help", screen.display[0]
        rescan_controls = [line.strip() for line in screen.display[1:-1]
                           if line.lstrip().startswith("r ")]
        terminal.key(b"\x1b")
        terminal.key(b"r")
        footer = screen.display[-1].strip()
        assert footer.startswith("A saved snapshot. ncmu without a file scans this system."), footer
        terminal.quit()
        assert not rescan_controls, f"Saved help offers rescan: {rescan_controls}"


def back_restores_cursor(binary, fixture):
    with run(binary, fixture) as terminal:
        terminal.frame()
        for back in (b"\x1b", b"\x7f", b"q"):
            terminal.select("Kernel")
            expected, _ = terminal.tree_row("Kernel")
            terminal.key(b"\r")
            assert name_text(terminal.screen.display[8]).endswith("Kernel")
            terminal.key(back)
            row, line = terminal.tree_row("Kernel")
            assert row == expected and line[47] == "▏", terminal.screen.display
            terminal.key(HOME)
        terminal.quit()


def split_cycling(binary, fixture):
    with run(binary, fixture) as terminal:
        terminal.frame()
        screen = terminal.screen
        assert screen.display[8].rstrip().endswith("RAM + swap ▸ by location"), screen.display[8]
        terminal.select("Cached files")
        for key, dimension in ((b"\t", "unit"), (b"\t", "process"), (SHIFT_TAB, "unit")):
            terminal.key(key)
            row, line = terminal.tree_row("Cached files")
            assert line.rstrip().endswith(f"Cached files ▸ by {dimension}"), screen.display
            assert line[47] == "▏", screen.display
        # The new split opens past its own rows into the free space.
        # A unit holding only its own cached bytes has nothing below it.
        terminal.tree_row("user.slice")
        assert not any(name_text(line[57:]).endswith("<direct>") for line in screen.display[8:-6])
        terminal.tree_row("Kernel")
        terminal.key(b"*")
        row, line = terminal.tree_row("Cached files")
        assert line[47] == "▏", screen.display
        terminal.tree_row("user.slice")
        terminal.tree_row("more")
        assert not any(name_text(line[57:]).endswith("Kernel") for line in screen.display[8:-6])
        terminal.quit()


def indexed_colors(binary, fixture):
    with run(binary, fixture, colorterm="truecolor") as terminal:
        terminal.frame()
        terminal.key(b"j")
        terminal.quit()
        sgr = re.findall(rb"\x1b\[([\d:;]+)m", terminal.output)
        for indexed in (b"38;5;153", b"48;5;237"):
            assert any(re.search(rb"(?:^|;)" + indexed + rb"(?:;|$)", code) for code in sgr), (
                indexed, sgr
            )
        assert not any(re.search(rb"(?:^|;)[34]8(?:;2(?:;|$)|:2:)", code) for code in sgr), sgr


def ansi_colors(binary, fixture):
    with run(binary, fixture, TERM="xterm") as terminal:
        terminal.frame()
        screen = terminal.screen
        cue = screen.buffer[8][47]
        assert (cue.data, cue.bg) == ("▏", "blue"), cue
        terminal.key(b"j")
        assert screen.buffer[8][47].data == " "
        assert screen.buffer[9][47].data == "▏"
        terminal.quit()
        sgr = re.findall(rb"\x1b\[([\d:;]+)m", terminal.output)
        assert not any(re.search(rb"(?:^|;)[34]8[;:]", code) for code in sgr), sgr


def terminal_hangup(binary, fixture):
    with run(binary, fixture) as terminal:
        terminal.frame()
        terminal.close()
        assert terminal.process.wait(timeout=TIMEOUT) == 1


def kernel_size(binary, fixture):
    with run(binary, fixture, size=(60, 15), COLUMNS="100", LINES="30") as terminal:
        terminal.frame()
        assert terminal.screen.display[0].startswith("Window too small")
        terminal.resize(60, 16)
        assert terminal.screen.display[3].strip().startswith("RAM + swap ")
        terminal.quit()


def monochrome(binary, fixture):
    with run(binary, fixture, TERM="vt100") as terminal:
        deadline = time.monotonic() + TIMEOUT
        while terminal.read(deadline):
            pass
        assert terminal.process.wait(timeout=TIMEOUT) == 1
        assert b"The terminal must support at least 8 colours" in terminal.output


def resize_keeps_scrolled_rows(binary, fixture):
    with run(binary, fixture) as terminal:
        terminal.frame()
        terminal.key(END)
        selected = terminal.screen.display[3].split()
        assert selected[3] == "›", selected
        terminal.resize(60, 16)
        assert terminal.screen.display[3].split() == selected
        assert any(line[14] == "▏" for line in terminal.screen.display[7:-6])
        terminal.key(b"i")
        assert terminal.screen.display[3].split() == selected
        assert any(line[14] == "▏" for line in terminal.screen.display[7:-6])
        terminal.quit()


def lowered_rows(binary, fixture):
    """A row lowered to fit its block is reported by a row of no size."""
    with gzip.open(fixture, "rt", encoding="utf-8") as source:
        model = json.load(source)
    factor = model["blocks"][0]["factors"][0]
    factor["reduced"] = [0] * len(factor["fair"])
    factor["reduced"][factor["fair"].index(40)] = 10
    with tempfile.TemporaryDirectory() as directory:
        path = os.path.join(directory, "model.json.gz")
        with gzip.open(path, "wt", encoding="utf-8") as output:
            json.dump(model, output)
        with run(binary, path) as terminal:
            terminal.frame()
            terminal.select("<changed while measuring>")
            _, line = terminal.tree_row("<changed while measuring>")
            assert " 0 B " in line, line
            assert "it had grown by 10 B." in terminal.panel(), terminal.panel()
            terminal.quit()


def reduced_total_overflow(binary, fixture):
    with gzip.open(fixture, "rt", encoding="utf-8") as source:
        model = json.load(source)
    for factor, amount in ((model["blocks"][0]["factors"][0], (1 << 63) - 2),
                           (model["blocks"][1]["factors"][1], 2)):
        factor["reduced"] = [0] * len(factor["fair"])
        factor["reduced"][0] = amount

    with tempfile.TemporaryDirectory() as directory:
        path = os.path.join(directory, "overflow.json.gz")
        with gzip.open(path, "wt", encoding="utf-8") as output:
            json.dump(model, output)
        process = subprocess.run([binary, path], stdin=subprocess.DEVNULL, start_new_session=True,
                                 capture_output=True, text=True, timeout=TIMEOUT)

    assert process.returncode > 0, (process.returncode, process.stderr)
    assert "$.blocks[1].factors[1].reduced[0]: model reduced total overflow" in process.stderr, process.stderr
    assert "assert" not in process.stderr.lower(), process.stderr


if __name__ == "__main__":
    binary, fixture = sys.argv[1:]
    reduced_total_overflow(binary, fixture)
    navigation(binary, fixture)
    startup_key(binary, fixture)
    saved_help(binary, fixture)
    back_restores_cursor(binary, fixture)
    split_cycling(binary, fixture)
    indexed_colors(binary, fixture)
    ansi_colors(binary, fixture)
    terminal_hangup(binary, fixture)
    kernel_size(binary, fixture)
    monochrome(binary, fixture)
    resize_keeps_scrolled_rows(binary, fixture)
    lowered_rows(binary, fixture)
    print("PTY navigation, resize, help, colours, and terminal hangup passed")
