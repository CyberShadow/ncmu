# container.sh GUEST FACTS COMMAND...
#
# Run COMMAND, which scans, in PID, mount and cgroup namespaces of its own with
# the capabilities kept, beside the fixture `inner` in the cgroup `app`. Run in
# a service with Delegate=yes, whose cgroup is the top of the container's. The
# fixture's facts and the namespace's anonymous memory are left in FACTS.
set -eu
# A transient service has next to no PATH.
export PATH=/run/current-system/sw/bin

guest=$1
facts=$2
shift 2

case ${STAGE-} in
    '')
        export STAGE=namespace
        export TOP=/sys/fs/cgroup$(cut -d: -f3 /proc/self/cgroup)
        exec unshare --cgroup bash "$0" "$guest" "$facts" "$@"
        ;;
    namespace)
        # A cgroup with processes gives its children no controllers.
        mkdir "$TOP/init" "$TOP/app"
        echo $$ > "$TOP/init/cgroup.procs"
        echo +memory > "$TOP/cgroup.subtree_control"
        export STAGE=contained
        exec unshare --mount --pid --fork --mount-proc bash "$0" "$guest" "$facts" "$@"
        ;;
    contained)
        mount -t cgroup2 none /sys/fs/cgroup
        rm -f "$facts"
        # Keep app setup on one CPU so we can drain its pending LRU batches.
        (taskset -pc 0 "$BASHPID" > /dev/null
         echo "$BASHPID" > /sys/fs/cgroup/app/cgroup.procs
         exec python3 -B "$guest/fixtures.py" inner "$facts") > /dev/null 2>&1 &
        until [ -e "$facts" ]; do
            kill -0 $!
            sleep 0.1
        done
        echo 1 > /sys/fs/cgroup/app/cgroup.freeze
        until grep -qx 'frozen 1' /sys/fs/cgroup/app/cgroup.events; do
            kill -0 "$!"
        done
        python3 -B - "$facts" <<'PYTHON'
import ctypes
import json
import mmap
import os
from pathlib import Path
import sys

# After startup unmaps a page, a per-CPU LRU batch can hold its last
# reference and its app charge. mlock and munlock drain those batches
# on the calling CPU. Use our own page, leaving the frozen app alone.
os.sched_setaffinity(0, {0})
page = os.sysconf("SC_PAGE_SIZE")
libc = ctypes.CDLL(None, use_errno=True)
with mmap.mmap(-1, page) as area:
    address = ctypes.c_void_p(ctypes.addressof(ctypes.c_char.from_buffer(area)))
    assert libc.mlock(address, ctypes.c_size_t(page)) == 0, os.strerror(ctypes.get_errno())
    assert libc.munlock(address, ctypes.c_size_t(page)) == 0, os.strerror(ctypes.get_errno())

path = Path(sys.argv[1])
facts = json.loads(path.read_text())
anonymous = {}
for process in Path("/proc").iterdir():
    pid = process.name
    if pid.isdecimal() and int(pid) != os.getpid():
        rollup = (process / "smaps_rollup").read_text()
        line, = (line for line in rollup.splitlines() if line.startswith("Anonymous:"))
        anonymous[pid] = int(line.split()[1]) * 1024
facts["anonymous"] = anonymous
path.write_text(json.dumps(facts))
PYTHON
        # Its end is that of the namespace, and of the fixture.
        "$@"
        ;;
esac
