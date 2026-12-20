"""Exercise the interactive UI using the synthetic gzip fixture."""

import errno
import fcntl
import os
import pty
import re
import select
import signal
import struct
import subprocess
import sys
import termios
import time
from contextlib import contextmanager

import pyte


TIMEOUT = 5
RIGHT = b"\x1bOC"
LEFT = b"\x1bOD"


class Terminal:
    def __init__(self, master, process):
        self.master = master
        self.process = process
        self.screen = pyte.Screen(100, 30)
        self.stream = pyte.ByteStream(self.screen)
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

    def frame(self, timeout=TIMEOUT):
        deadline = time.monotonic() + timeout
        marker = f"\x1b]2;ncmu-frame:{self.frames + 1}\x07".encode()
        while marker not in self.pending:
            chunk = self.read(deadline)
            assert chunk, f"Terminal closed before {marker!r}: {self.output[-4096:]!r}"
            self.pending += chunk
        frame, self.pending = self.pending.split(marker, 1)
        self.stream.feed(frame)
        self.frames += 1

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

    def breadcrumb(self, name, size):
        assert self.screen.display[3].split() == (name + " " + size).split(), (
            self.screen.display[3]
        )

    def selected(self, row, name, size):
        line = self.screen.display[row]
        assert line[47] == "▏", line
        assert line[48:56] == size, line
        assert line[57:].rstrip().endswith(name), line
        cells = self.screen.buffer[row]
        # xterm index 237 is the palette's selection background.
        assert all(cells[x].bg == "3a3a3a" for x in range(47, len(line))), line

    def has_tree_row(self, name):
        return any(line[57:].rstrip().endswith(name) for line in self.screen.display[8:-5])


def set_size(fd, width, height):
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", height, width, 0, 0))


@contextmanager
def run(binary, fixture, colorterm="", *, size=(100, 30), **overrides):
    master, slave = pty.openpty()
    terminal = None
    try:
        try:
            set_size(slave, *size)
            process = subprocess.Popen(
                [binary, fixture],
                stdin=slave,
                stdout=slave,
                stderr=slave,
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
        assert screen.display[1].startswith(" [1 Type]"), screen.display[1]
        terminal.breadcrumb("RAM", "6.05 KiB")
        headings = screen.display[6]
        assert headings[30:47].strip() == "SHARE OF VIEW", headings
        assert headings[48:56].strip() == "SIZE", headings
        assert headings[60:].strip() == "NAME", headings
        terminal.selected(8, "Free", "4.00 KiB")
        # xterm indexes 103 (Free) and 240 (selected parent span), decoded by pyte.
        assert screen.buffer[8][30].bg == "8787af"
        edge = screen.buffer[8][41]
        assert (edge.data, edge.fg, edge.bg) == ("▎", "8787af", "585858"), edge
        assert terminal.has_tree_row("fixture filesystem")

        terminal.key(b"j")
        terminal.selected(9, "Cached files", "1.95 KiB")
        assert screen.buffer[8][30].bg == "8787af"
        assert screen.buffer[8][41].bg == "4e4e4e"
        assert screen.buffer[8][48].bg == "121212"

        terminal.key(b" ")
        assert not terminal.has_tree_row("fixture filesystem")
        terminal.key(RIGHT)
        assert terminal.has_tree_row("fixture filesystem")
        terminal.key(RIGHT)
        terminal.breadcrumb("RAM", "6.05 KiB")
        terminal.selected(10, "fixture filesystem", "1.95 KiB")
        terminal.key(b"k")
        terminal.selected(9, "Cached files", "1.95 KiB")

        terminal.key(b"\r")
        terminal.breadcrumb("RAM › Cached files", "1.95 KiB")
        terminal.selected(8, "fixture filesystem", "1.95 KiB")
        assert terminal.has_tree_row("File data")

        terminal.key(b"j")
        terminal.selected(9, "Btrfs metadata", "1.56 KiB")
        terminal.key(LEFT)
        terminal.selected(8, "fixture filesystem", "1.95 KiB")
        terminal.key(LEFT)
        assert not terminal.has_tree_row("File data")
        terminal.key(LEFT)
        terminal.breadcrumb("RAM › Cached files", "1.95 KiB")
        terminal.selected(8, "fixture filesystem", "1.95 KiB")

        terminal.key(b"\x1b", timeout=0.8)
        terminal.breadcrumb("RAM", "6.05 KiB")
        terminal.selected(9, "Cached files", "1.95 KiB")
        assert terminal.has_tree_row("File data")

        terminal.key(b"\r")
        terminal.breadcrumb("RAM › Cached files", "1.95 KiB")
        terminal.key(b"q")
        terminal.breadcrumb("RAM", "6.05 KiB")
        terminal.selected(9, "Cached files", "1.95 KiB")
        terminal.key(b"\x1b", timeout=0.8)
        terminal.breadcrumb("RAM", "6.05 KiB")
        terminal.selected(9, "Cached files", "1.95 KiB")

        terminal.key(b"\r")
        terminal.breadcrumb("RAM › Cached files", "1.95 KiB")
        terminal.key(b"?")
        assert screen.display[0].strip() == "ncmu Help", screen.display[0]
        terminal.resize(50, 10)
        assert screen.display[0].startswith("Window too small"), screen.display[0]
        terminal.key(b"?")
        assert screen.display[0].startswith("Window too small"), screen.display[0]
        terminal.key(b"\x7f")
        assert screen.display[0].startswith("Window too small"), screen.display[0]
        terminal.resize(100, 30)
        terminal.breadcrumb("RAM", "6.05 KiB")
        terminal.selected(9, "Cached files", "1.95 KiB")

        terminal.key(b"2")
        assert screen.display[1].strip() == "1 Type  [2 Units]  3 Processes  4 Files"
        terminal.key(b"j")
        terminal.selected(9, "fixture.service", "    12 B")
        terminal.key(b"m")
        assert "Swap ·" in screen.display[0], screen.display[0]
        terminal.breadcrumb("Swap", "36 B")
        terminal.selected(9, "fixture.service", "    12 B")

        terminal.key(b"m")
        assert "Not yet on disk ·" in screen.display[0], screen.display[0]
        terminal.key(b"m")
        terminal.key(b"3")
        assert "[3 Processes]" in screen.display[1], screen.display[1]
        assert "parent tree" in screen.display[1], screen.display[1]
        terminal.key(b"j")
        terminal.selected(9, "fixture-alpha (101)", "     9 B")
        terminal.key(b"a")
        assert "RAM · represented ·" in screen.display[0], screen.display[0]
        terminal.selected(8, "fixture-alpha (101)", "    10 B")
        terminal.key(b"t")
        assert "program grouping" in screen.display[1], screen.display[1]
        terminal.selected(8, "fixture-alpha", "    10 B")
        terminal.key(b"1")
        terminal.selected(9, "Cached files", "1.95 KiB")

        terminal.resize(80, 24)
        terminal.breadcrumb("RAM", "6.05 KiB")
        assert screen.display[6].startswith(" SELECTED"), screen.display[6]
        terminal.key(b"?")
        assert screen.display[0].strip() == "ncmu Help", screen.display[0]
        terminal.key(b"\x1b")
        terminal.breadcrumb("RAM", "6.05 KiB")

        terminal.resize(60, 16)
        assert "? Help" in screen.display[-1] and "q Quit" in screen.display[-1]
        terminal.key(b"\x1bOH")
        terminal.key(b"\r")
        footer = screen.display[-1]
        assert "no children" in footer and "? Help" in footer and "q Quit" in footer, footer
        legend = "\n".join(screen.display[-6:-2])
        for label in ("Reserved at boot", "Unexplained", "Unresolved cache"):
            assert label in legend, legend
        terminal.key(b"?")
        assert screen.display[0].strip() == "ncmu Help", screen.display[0]
        assert "Everything they use" not in "\n".join(screen.display)
        before = screen.display[1]
        terminal.key(b"\x1bOB")
        assert screen.display[1] != before
        terminal.key(b"\x1b[6~")
        scrolled = " ".join(" ".join(screen.display).split())
        assert "Everything they use counts mapped bytes, including shared bytes." in scrolled, scrolled
        assert "Represented assigns each page wholly" in scrolled
        terminal.key(b"\x1b[5~")
        assert screen.display[1] == before
        terminal.key(b"\x1b")
        terminal.breadcrumb("RAM", "6.05 KiB")
        terminal.quit()

        stats = re.search(
            rb"NCMU_FRAME_STATS max=([\d.]+) ms mean=([\d.]+) ms frames=(\d+)",
            terminal.output,
        )
        assert stats, terminal.output[-4096:]
        maximum, mean, frames = stats.groups()
        assert int(frames) >= 1 and 0 <= float(mean) <= float(maximum) < 100, stats[0]
        print(stats[0].decode())


def indexed_colors(binary, fixture):
    with run(binary, fixture, colorterm="truecolor") as terminal:
        terminal.frame()
        terminal.key(b"j")
        terminal.quit()
        sgr = re.findall(rb"\x1b\[([\d:;]+)m", terminal.output)
        for indexed in (b"38;5;103", b"48;5;103", b"48;5;239", b"48;5;240"):
            assert any(re.search(rb"(?:^|;)" + indexed + rb"(?:;|$)", code) for code in sgr), (
                indexed, sgr
            )
        assert not any(re.search(rb"(?:^|;)[34]8(?:;2(?:;|$)|:2:)", code) for code in sgr), sgr


def ansi_colors(binary, fixture):
    with run(binary, fixture, TERM="xterm") as terminal:
        terminal.frame()
        screen = terminal.screen
        edge = screen.buffer[8][41]
        assert (edge.data, edge.fg, edge.bg) == ("▎", "white", "black"), edge
        cue = screen.buffer[8][47]
        assert (cue.data, cue.fg, cue.bg) == ("▏", "white", "blue"), cue
        terminal.key(b"j")
        edge = screen.buffer[8][41]
        assert (edge.data, edge.fg, edge.bg) == ("▎", "white", "green"), edge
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
        terminal.breadcrumb("RAM", "6.05 KiB")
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
        terminal.key(b"\x1bOF")
        terminal.resize(60, 16)
        terminal.key(b"j")

        def pin_is_visible():
            return any(line.rstrip().endswith("Unresolved cache") and
                       ("├─" in line or "└─" in line) for line in terminal.screen.display)

        assert pin_is_visible()
        terminal.resize(60, 16)
        assert pin_is_visible()
        terminal.key(b"\t")
        assert pin_is_visible()
        terminal.quit()


if __name__ == "__main__":
    binary, fixture = sys.argv[1:]
    navigation(binary, fixture)
    indexed_colors(binary, fixture)
    ansi_colors(binary, fixture)
    terminal_hangup(binary, fixture)
    kernel_size(binary, fixture)
    monochrome(binary, fixture)
    resize_keeps_scrolled_rows(binary, fixture)
    print("PTY navigation, resize, help, colours, and terminal hangup passed")
