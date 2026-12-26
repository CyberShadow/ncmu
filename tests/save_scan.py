"""Exercise the headless save command with synthetic collector results."""

import gzip
import json
import os
from pathlib import Path
import pty
import resource
import selectors
import signal
import stat
import subprocess
import sys
import tempfile
import unittest

from model_schema import check_model, load_model


BINARY, FIXTURE = map(os.path.abspath, sys.argv[1:3])
del sys.argv[1:3]
TIMEOUT = 30
FACTORY = b"Script factory invoked\n"
TERMINATION_SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
# What the collector reports for each check that a worker can fail.
WORKER_LOCATION = rb"@\S*scripted-collector\.d\(\d+\): "
WORKER_FAILURES = {
    "assert": rb"core\.exception\.AssertError" + WORKER_LOCATION + rb"the worker check is broken",
    "index": rb"core\.exception\.ArrayIndexError" + WORKER_LOCATION +
        rb"index \[5\] is out of bounds for array of length 4",
}


class SaveScanTest(unittest.TestCase):
    def setUp(self):
        directory = self.enterContext(tempfile.TemporaryDirectory())
        self.path = Path(directory) / "scan.json.gz"

    def environment(self, mode, **extra):
        return dict(os.environ, NCMU_TEST_MODE=mode, NCMU_TEST_FIXTURE=FIXTURE, **extra)

    def save(self, mode="success", **extra):
        return subprocess.run(
            [BINARY, "-o", self.path], env=self.environment(mode, **extra),
            capture_output=True, timeout=TIMEOUT, umask=0,
        )

    def start_scan(self, mode, *, ignored=(), blocked=()):
        def prepare():
            for sig in TERMINATION_SIGNALS:
                signal.signal(sig, signal.SIG_IGN if sig in ignored else signal.SIG_DFL)
            signal.pthread_sigmask(signal.SIG_UNBLOCK, TERMINATION_SIGNALS)
            signal.pthread_sigmask(signal.SIG_BLOCK, blocked)

        process = subprocess.Popen(
            [BINARY, "-o", self.path], env=self.environment(mode),
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            umask=0, preexec_fn=prepare,
        )
        self.addCleanup(self.finish_process, process)
        return process

    @staticmethod
    def finish_process(process):
        if process.poll() is None:
            process.kill()
        process.communicate(timeout=TIMEOUT)

    def await_marker(self, stream, marker):
        with selectors.DefaultSelector() as selector:
            selector.register(stream, selectors.EVENT_READ)
            received = bytearray()
            while marker not in received:
                self.assertTrue(selector.select(TIMEOUT), bytes(received))
                chunk = os.read(stream.fileno(), 4096)
                self.assertTrue(chunk, bytes(received))
                received.extend(chunk)

    def test_existing_file_is_untouched(self):
        self.path.write_bytes(b"existing file")
        result = self.save()
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertNotIn(FACTORY, result.stderr)
        self.assertEqual(self.path.read_bytes(), b"existing file")

    def test_existing_symlink_and_target_are_untouched(self):
        target = self.path.with_name("target")
        target.write_bytes(b"symlink target")
        self.path.symlink_to(target)
        result = self.save()
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertNotIn(FACTORY, result.stderr)
        self.assertEqual(self.path.readlink(), target)
        self.assertEqual(target.read_bytes(), b"symlink target")

    def test_successful_save_is_private_and_valid(self):
        result = self.save()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(stat.S_IMODE(self.path.stat().st_mode), 0o600)
        with gzip.open(self.path, "rt", encoding="utf-8") as stream:
            model = load_model(stream)
        check_model(model)
        with open(FIXTURE, encoding="utf-8") as stream:
            fixture = load_model(stream)
        self.assertEqual(model["captured_at"], fixture["captured_at"])
        self.assertEqual(model["blocks"], fixture["blocks"])
        self.assertIn(b"Scripted scan: ", result.stderr)

    def test_save_with_closed_standard_descriptors(self):
        for descriptors in ((0, 2), (0, 1, 2)):
            with self.subTest(descriptors=descriptors):
                def close_descriptors():
                    for fd in descriptors:
                        os.close(fd)

                result = subprocess.run(
                    [BINARY, "-o", self.path], env=self.environment("success"),
                    capture_output=True, timeout=TIMEOUT, preexec_fn=close_descriptors,
                )
                self.assertEqual(result.returncode, 0)
                with gzip.open(self.path, "rt", encoding="utf-8") as stream:
                    check_model(load_model(stream))
                self.path.unlink()

    def test_native_scan_states_the_limited_view_once(self):
        result = self.save("native")
        self.assertEqual(result.returncode, 0, result.stderr)
        headlines = [line for line in result.stderr.decode().splitlines()
            if line.startswith("Limited view:")]
        self.assertEqual(len(headlines), 1, result.stderr)
        with gzip.open(self.path, "rt", encoding="utf-8") as stream:
            self.assertEqual(json.load(stream)["provenance"].count(headlines[0]), 1)

    def test_failed_scan_removes_output(self):
        result = self.save("fail", NCMU_TEST_FAILURE="chosen scan failure")
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn(b"ncmu: chosen scan failure\n", result.stderr)
        self.assertFalse(os.path.lexists(self.path))

    def test_thread_limit_removes_output(self):
        limit = self.path.with_name("thread-limit")
        # The first creates the coordinator, the second its first worker.
        for threads, reason in ((1, b"Cannot start the scan thread"),
                (2, b"Cannot start scan worker")):
            with self.subTest(threads=threads):
                limit.write_text(str(threads))
                result = self.save(NCMU_TEST_THREAD_LIMIT=limit)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn(b"ncmu: " + reason + b"\n", result.stderr)
                self.assertFalse(os.path.lexists(self.path))

    def test_broken_stderr_does_not_wait_for_a_blocked_worker(self):
        reader, writer = os.pipe()
        try:
            os.set_blocking(writer, False)
            try:
                while True:
                    os.write(writer, b"x" * 4096)
            except BlockingIOError:
                pass
            os.set_blocking(writer, True)
            process = subprocess.Popen(
                [BINARY, "-o", self.path], env=self.environment("blocked", NCMU_TEST_SILENT="1"),
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=writer,
            )
            self.addCleanup(self.finish_process, process)
            os.close(writer)
            writer = -1
            # The full pipe holds the first progress line until the worker is in
            # its read, then breaks.
            self.await_marker(process.stdout, b"\0")
        finally:
            os.close(reader)
            if writer >= 0:
                os.close(writer)
        self.assertEqual(process.wait(timeout=TIMEOUT), 1)
        self.assertFalse(os.path.lexists(self.path))

    def test_error_on_scan_thread_removes_output(self):
        result = self.save("error")
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn(b"ncmu: core.exception.AssertError", result.stderr)
        self.assertIn(b"the scripted scan is broken", result.stderr)
        self.assertFalse(os.path.lexists(self.path))

    def test_failed_check_on_a_worker_removes_output(self):
        for check, reason in WORKER_FAILURES.items():
            for callee in ("inlined", "outlined"):
                for blocked in (False, True):
                    with self.subTest(check=check, callee=callee, blocked=blocked):
                        extra = dict(NCMU_TEST_CHECK=check, NCMU_TEST_CALLEE=callee,
                            NCMU_TEST_PROCESSORS="8")
                        if blocked:
                            extra["NCMU_TEST_BLOCKED"] = "1"
                        result = self.save("worker-check", **extra)
                        self.assertEqual(result.returncode, 1, result.stderr)
                        self.assertRegex(result.stderr,
                            rb"ncmu: " + reason)
                        self.assertFalse(os.path.lexists(self.path))

    def save_without_memory(self, trigger, tty=None):
        blocked, keep_open = os.pipe()
        extra = {}
        if trigger == "coordinator":
            extra["GLIBC_TUNABLES"] = "glibc.pthread.stack_cache_size=0"
        try:
            process = subprocess.Popen(
                [BINARY, "-o", self.path], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                stderr=subprocess.PIPE if tty is None else tty[1], pass_fds=(blocked,),
                env=self.environment("driven", NCMU_TEST_PROCESSORS="8",
                    NCMU_TEST_OOM=trigger, NCMU_TEST_CONTROL="0", NCMU_TEST_REPORT="1",
                    NCMU_TEST_BLOCK=str(blocked), **extra),
            )
            try:
                self.await_marker(process.stdout, b"Foreground waiting\n")
                self.assertTrue(self.path.is_file())
                if tty is not None:
                    process.stdin.write(b'["begin"]\n')
                    process.stdin.flush()
                    with os.fdopen(os.dup(tty[0]), "rb") as terminal:
                        self.await_marker(terminal, b"Processes")
                process.stdin.write(b'["oom"]\n')
                process.stdin.flush()
                self.await_marker(process.stdout, b"OOM armed\n")
                status = process.wait(timeout=10)
                if tty is None:
                    errors = process.stderr.read()
                else:
                    # Only one progress update and the fatal diagnostic can
                    # be written here, so all output fits before the child exits.
                    os.set_blocking(tty[0], False)
                    errors = bytearray()
                    while True:
                        try:
                            errors.extend(os.read(tty[0], 4096))
                        except BlockingIOError:
                            break
                self.assertEqual(status, 1, errors)
                self.assertFalse(os.path.lexists(self.path))
                return errors
            finally:
                self.finish_process(process)
        finally:
            os.close(blocked)
            os.close(keep_open)

    def test_worker_check_without_memory_removes_output(self):
        for trigger in ("worker", "result"):
            for terminal in (False, True):
                with self.subTest(trigger=trigger, terminal=terminal):
                    tty = pty.openpty() if terminal else ()
                    try:
                        errors = self.save_without_memory(trigger, tty or None)
                        self.assertRegex(errors, rb"ncmu: " + WORKER_FAILURES["assert"])
                    finally:
                        for fd in tty:
                            os.close(fd)

    def test_coordinator_without_memory_removes_output(self):
        errors = self.save_without_memory("coordinator")
        self.assertRegex(errors, rb"ncmu: core\.exception\.OutOfMemoryError@[^\r\n]+\(\d+\)")

    def test_foreground_progress_without_memory_removes_output(self):
        tty = pty.openpty()
        try:
            errors = self.save_without_memory("foreground", tty)
            self.assertRegex(errors, rb"ncmu: core\.exception\.OutOfMemoryError@[^\r\n]+\(\d+\)")
        finally:
            for fd in tty:
                os.close(fd)

    def test_failed_scan_sanitizes_raw_stderr(self):
        result = self.save("fail", NCMU_TEST_FAILURE="bad\x1b[31m\n\u202e\u2066text")
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertEqual(result.stderr, FACTORY + b"Scripted scan\nncmu: bad?[31m???text\n")

    def test_termination_signals_remove_output_during_worker_read(self):
        for sig in TERMINATION_SIGNALS:
            with self.subTest(signal=sig):
                process = self.start_scan("blocked")
                self.await_marker(process.stdout, b"\0")
                self.assertTrue(self.path.is_file())
                process.send_signal(sig)
                # Keep the writer open until the child exits. communicate()
                # would close stdin and release the blocked reader first.
                self.assertEqual(process.wait(timeout=TIMEOUT), -sig)
                self.assertFalse(os.path.lexists(self.path))

    def test_replacement_at_output_basename_survives_sigint(self):
        process = self.start_scan("pause")
        self.await_marker(process.stderr, b"Script ready\n")
        original = self.path.with_name("renamed-original")
        self.path.rename(original)
        self.path.write_bytes(b"replacement")
        process.send_signal(signal.SIGINT)
        self.assertEqual(process.wait(timeout=TIMEOUT), -signal.SIGINT)
        self.assertEqual(self.path.read_bytes(), b"replacement")
        self.assertEqual(original.read_bytes(), b"")

    def test_signal_during_summary_keeps_complete_output(self):
        process = self.start_scan("summary")
        self.await_marker(process.stderr, b"peak memory so far")
        process.send_signal(signal.SIGTERM)
        self.assertEqual(process.wait(timeout=TIMEOUT), -signal.SIGTERM)
        with gzip.open(self.path, "rt", encoding="utf-8") as stream:
            check_model(load_model(stream))

    def test_broken_stderr_during_summary_keeps_complete_output(self):
        process = self.start_scan("summary")
        self.await_marker(process.stderr, b"peak memory so far")
        process.stderr.close()
        process.stderr = None
        self.assertEqual(process.wait(timeout=TIMEOUT), 1)
        with gzip.open(self.path, "rt", encoding="utf-8") as stream:
            check_model(load_model(stream))

    def test_closed_stderr_removes_output(self):
        reader, writer = os.pipe()
        os.close(reader)
        try:
            result = subprocess.run(
                [BINARY, "-o", self.path], env=self.environment("quiet"),
                stdout=subprocess.DEVNULL, stderr=writer, timeout=TIMEOUT,
            )
        finally:
            os.close(writer)
        self.assertEqual(result.returncode, 1)
        self.assertFalse(os.path.lexists(self.path))

    def test_file_size_limit_removes_output(self):
        result = subprocess.run(
            [BINARY, "-o", self.path], env=self.environment("success"),
            capture_output=True, timeout=TIMEOUT,
            preexec_fn=lambda: resource.setrlimit(resource.RLIMIT_FSIZE, (1, 1)),
        )
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn(b"ncmu: ", result.stderr)
        self.assertFalse(os.path.lexists(self.path))

    def test_inherited_sighup_ignore_is_preserved(self):
        process = self.start_scan("pause", ignored=(signal.SIGHUP,))
        self.await_marker(process.stderr, b"Script ready\n")
        process.send_signal(signal.SIGHUP)
        _, errors = process.communicate(b"x", timeout=TIMEOUT)
        self.assertEqual(process.returncode, 0, errors)
        with gzip.open(self.path, "rt", encoding="utf-8") as stream:
            check_model(load_model(stream))

    def test_inherited_sigterm_mask_is_preserved(self):
        process = self.start_scan("pause", blocked=(signal.SIGTERM,))
        self.await_marker(process.stderr, b"Script ready\n")
        process.send_signal(signal.SIGTERM)
        _, errors = process.communicate(b"x", timeout=TIMEOUT)
        self.assertEqual(process.returncode, 0, errors)
        with gzip.open(self.path, "rt", encoding="utf-8") as stream:
            check_model(load_model(stream))

    def test_gc_and_stop_return_with_blocked_worker(self):
        result = subprocess.run(
            [BINARY], env=self.environment("worker-unit"),
            capture_output=True, timeout=TIMEOUT,
        )
        self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    unittest.main()
