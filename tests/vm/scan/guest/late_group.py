# Run inside the guest's GDB. The full scan opens meminfo after it reads the
# service tree and before it samples physical pages.
from pathlib import Path
import subprocess
import time

import gdb

for command in ("set pagination off", "handle all nostop noprint pass",
                "catch syscall openat",
                'condition 1 $_streq((char *) $rsi, "/proc/meminfo")', "run"):
    gdb.execute(command)
assert gdb.selected_inferior().pid, "The scan did not open meminfo"
gdb.execute("delete 1")

facts = Path("/run/fixtures/late_group.json")
assert not facts.exists()
subprocess.run(["systemd-run", "--unit=fix-late_group", "python3", "-B",
                str(Path(__file__).with_name("fixtures.py")), "late_group", str(facts)],
               check=True)
deadline = time.monotonic() + 30
while not facts.exists():
    assert time.monotonic() < deadline, "The late service did not charge its tmpfs pages"
    time.sleep(0.1)
gdb.execute("continue")
