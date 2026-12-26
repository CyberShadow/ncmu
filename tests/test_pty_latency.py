"""Liveness checks for the PTY latency benchmark."""

import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest


BROWSER = """
import os
from pathlib import Path
import threading
import time
import tty

tty.setraw(0)
Path(__file__).with_suffix(".pid").write_text(str(os.getpid()))
def phase(name):
    with open(os.environ["NCMU_BENCH_LOG"], "a") as log:
        log.write(f"{name:22} | {time.monotonic() * 1000}\\n")

event_log = os.environ["NCMU_BENCH_EVENTS"]
def event(name, fields="0 0"):
    with open(event_log, "a") as events:
        events.write(f"{name} {time.monotonic_ns()} {fields}\\n")

def complete():
    event("scan-taken")
    event("drawn")
    event("scan-complete", "1000")

event("scan-start")
phase("Arrange")
if mode == "first-fail":
    event("scan-failed", b"first scan failed".hex())
    raise SystemExit(1)
complete()
if mode == "slow-setup":
    assert os.read(0, 1) == b"x"
    event("wake")
    event("key")
    event("stop")
    time.sleep(2.5)
    event("resume")
    event("drawn")
assert os.read(0, 1) == b"r"
event("scan-start")
if mode == "fail":
    event("scan-failed", b"synthetic failure".hex())
if mode == "after-arrange":
    phase("Arrange")
if mode == "no-read":
    time.sleep(60)
if mode == "exit":
    raise SystemExit(7)
if mode in ("missing-key", "slow-setup"):
    phase("Arrange")
    complete()
if mode == "progress":
    def scan():
        for name in ("Prepare", "Processes", "Memory pages", "Cached files", "Arrange"):
            time.sleep(0.8)
            phase(name)
        complete()

    threading.Thread(target=scan).start()

with open(event_log, "a", buffering=1) as events:
    key = b"r"
    count = 0
    while key:
        for kind in ("wake", "key", "drawn"):
            if (mode, key, kind) != ("missing-key", b"r", "key"):
                events.write(f"{kind} {time.monotonic_ns()} 0 0\\n")
        if mode == "slow-setup":
            count += 1
            Path(__file__).with_suffix(".count").write_text(str(count))
        key = os.read(0, 1)
"""


class PtyLatencyTest(unittest.TestCase):
    def run_browser(self, mode, timeout, interval=0.015, *, optimized=False, setup=""):
        harness = Path(__file__).with_name("pty_latency.py")
        with tempfile.TemporaryDirectory() as directory:
            fake = Path(directory) / "browser"
            pid_file = fake.with_suffix(".pid")
            fake.write_text(f"#!{sys.executable}\nmode = {mode!r}\n" + BROWSER)
            fake.chmod(0o700)

            result = subprocess.run(
                [sys.executable, *(["-O"] if optimized else []), harness, fake,
                 "--rescans=1", f"--interval={interval}", f"--setup={setup}",
                 f"--timeout={timeout}"],
                capture_output=True, text=True, timeout=35,
            )
            self.assertFalse(Path("/proc", pid_file.read_text()).exists())
            if mode == "slow-setup" and result.returncode == 0:
                measured = fake.with_suffix(".count").read_text()
                self.assertIn(f"{measured} keys in 1 rescans", result.stdout)
            return result

    def test_failed_rescan_reports_reason_and_reaps_browser(self):
        result = self.run_browser("fail", 60)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("RuntimeError: Scan failed while waiting for rescan 1: synthetic failure", result.stderr)

    def test_browser_exit_reports_status_and_reaps_browser(self):
        result = self.run_browser("exit", 60)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("RuntimeError: The browser ended (7)", result.stderr)

    def test_stalled_rescan_times_out_and_reaps_browser(self):
        result = self.run_browser("stall", 3)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("RuntimeError: No phase progress while waiting for rescan 1", result.stderr)

    def test_first_scan_failure_reports_reason(self):
        result = self.run_browser("first-fail", 60)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Scan failed while waiting for the first scan: first scan failed", result.stderr)

    def test_arrange_is_not_completion(self):
        result = self.run_browser("after-arrange", 3)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("No phase progress while waiting for rescan 1", result.stderr)

    def test_full_input_queue_does_not_block_the_deadline(self):
        result = self.run_browser("no-read", 3, interval=0.00005)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("No phase progress while waiting for rescan 1", result.stderr)

    def test_advancing_rescan_can_take_longer_than_timeout(self):
        result = self.run_browser("progress", 3)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("keys in 1 rescans", result.stdout)


    def test_missing_key_fails_under_optimization(self):
        result = self.run_browser("missing-key", 3, optimized=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertRegex(result.stderr, r"RuntimeError: \d+ keys, \d+ drawn")
        self.assertNotIn("keys in 1 rescans", result.stdout)

    def test_slow_setup_is_not_part_of_the_rescan_statistics(self):
        result = self.run_browser("slow-setup", 10, setup="x")
        self.assertEqual(result.returncode, 0, result.stderr)
        summary = next(line for line in result.stdout.splitlines() if line.startswith("All "))
        fields = summary.split()
        self.assertLess(float(fields[5]), 1500, result.stdout)
        self.assertIn("0 stops for collections", result.stdout)
        frames = result.stdout.split("longest from waking to drawn:", 1)[1].splitlines()[1:]
        for frame in frames:
            if frame.startswith("  "):
                self.assertLess(float(frame.split()[-4]), 1500, result.stdout)

    def test_rescan_is_reserved_to_the_driver(self):
        harness = Path(__file__).with_name("pty_latency.py")
        for option in ("keys", "setup"):
            with self.subTest(option=option):
                result = subprocess.run(
                    [sys.executable, harness, "/no-browser", f"--{option}=jr"],
                    capture_output=True, text=True, timeout=10,
                )
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn("r is reserved for the driver", result.stderr)

    def test_nonfinite_timing_options_are_rejected(self):
        harness = Path(__file__).with_name("pty_latency.py")
        for option in ("timeout", "interval"):
            for value in ("nan", "inf", "-inf"):
                with self.subTest(option=option, value=value):
                    result = subprocess.run(
                        [sys.executable, harness, "/no-browser", f"--{option}={value}"],
                        capture_output=True, text=True, timeout=10,
                    )
                    self.assertEqual(result.returncode, 2, result.stderr)
                    self.assertIn("interval and timeout must be finite and positive", result.stderr)


@unittest.skipUnless(os.environ.get("NCMU_TEST_HOSTBENCH"), "requires ncmu-hostbench")
class HostBenchTest(unittest.TestCase):
    def run_fault(self, fault):
        tests = Path(__file__).with_name("pty_latency.py").parent
        with tempfile.TemporaryDirectory() as directory:
            pid_file = Path(directory) / "browser.pid"
            result = subprocess.run(
                [sys.executable, tests / "pty_latency.py", os.environ["NCMU_TEST_HOSTBENCH"],
                 "--rescans=1", "--interval=0.015", "--timeout=4"],
                env={**os.environ, "NCMU_BENCH_TEST_FAULT": fault,
                     "NCMU_BENCH_TEST_PID": str(pid_file),
                     "NCMU_BENCH_TEST_FIXTURE": str(tests / "fixtures/model.json")},
                capture_output=True, text=True, timeout=20,
            )
            self.assertFalse(Path("/proc", pid_file.read_text()).exists())
            self.assertNotEqual(result.returncode, 0, (result.stdout, result.stderr))
            self.assertNotIn("keys in 1 rescans", result.stdout)
            return result.stderr

    def test_real_factory_failure_on_first_scan(self):
        error = self.run_fault("first-create")
        self.assertIn("Scan failed while waiting for the first scan: "
                      "The benchmark collector could not be created", error)

    def test_real_factory_failure_on_rescan(self):
        error = self.run_fault("rescan-create")
        self.assertIn("Scan failed while waiting for rescan 1: "
                      "The benchmark collector could not be created", error)

    def test_real_collector_failure_reaches_harness(self):
        error = self.run_fault("fail")
        self.assertIn("Scan failed while waiting for rescan 1: "
                      "The benchmark collector failed its rescan", error)

    def test_real_collector_stall_after_arrange_is_not_completion(self):
        error = self.run_fault("stall")
        self.assertIn("No phase progress while waiting for rescan 1", error)


class ReportSequenceTest(unittest.TestCase):
    def test_full_and_synthetic_collectors_issue_the_same_reports(self):
        # Both call the same reporting code, but their different inputs are
        # read in separate collect() methods. Check their call order, including
        # reports made from read callbacks and repeated calls to the same helper.
        tests = Path(__file__).resolve().parent
        source = Path(os.environ.get("NCMU_TEST_SOURCE", tests.parent / "source"))

        def code(path):
            return re.sub(r"//[^\n]*|/\*[\s\S]*?\*/", "", path.read_text())

        full = code(source / "ncmu/collect/full.d")
        synthetic = code(tests / "hostbench.d")
        expected = (
            "beginPhase prepared beginPhase processBatches processesDone "
            "beginPhase expectObjects servicesStarted servicesRead systemDone "
            "beginPhase pagesRead pagesRead pagesDone "
            "beginPhase countedWork countedWork filesDone "
            "beginPhase countedWork objectsDone beginPhase endPhase"
        ).split()
        calls = r"\b(" + "|".join(sorted(set(expected) | {"updateWork", "expectWork"})) + r")\b"
        for name, collector_code in [("full", full), ("synthetic", synthetic)]:
            with self.subTest(collector=name):
                body = collector_code.split("protected override ScanResult collect()", 1)[1]
                body = body.split("\n        return result;", 1)[0]
                self.assertEqual(re.findall(calls, body), expected)

        shared = full.split("abstract class FullScanProgress", 1)[1]
        shared = shared.split("private void reportProcessBatches", 1)[0]
        self.assertEqual(re.findall(r"\b(beginPhase|endPhase|updateWork|expectWork)\b", shared),
                         ("expectWork expectWork endPhase updateWork endPhase expectWork "
                          "updateWork updateWork endPhase updateWork endPhase updateWork "
                          "endPhase endPhase").split())

        tree = synthetic.split("private Cgroup[] readTree(", 1)[1].split("return groups;", 1)[0]
        self.assertEqual(re.findall(r"\bprogress\(", tree), ["progress("] * 3)


        # The real cgroup walk and the shared file and object walks emit the
        # reports that reach the callbacks checked above.
        for module, count in [("readers", 1), ("files", 2), ("objects", 2)]:
            with self.subTest(walk=module):
                walk = code(source / f"ncmu/collect/{module}.d")
                self.assertEqual(len(re.findall(r"\bprogress\(", walk)), count)

        collector = code(source / "ncmu/collect/collector.d")
        reports = collector.split("protected final void beginPhase()", 1)[1]
        reports = reports.split("protected abstract ScanResult collect()", 1)[0]
        self.assertEqual(re.findall(r"\bphaseState\(PhaseState\.(\w+),", reports),
                         ["active", "active", "done"])


if __name__ == "__main__":
    unittest.main()
