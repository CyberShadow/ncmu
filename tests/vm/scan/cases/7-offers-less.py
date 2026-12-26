
# What can be taken from a system while it runs, with the fixtures held: the
# walks of inodes and dentries, PAGEMAP_SCAN, and sight of what is outside a
# container.
BY_TYPE = ("Kernel objects are shown by type only: the kernel lists its inodes and folders in a "
           "way that is not read.")
# The walks alone need `s_inodes`; naming files does not. A copy of the types
# in which that member has another name of the same length.
machine.succeed("python3 -c 'b = open(\"/sys/kernel/btf/vmlinux\", \"rb\").read();"
                " old = bytes(1) + b\"s_inodes\" + bytes(1); new = bytes(1) + b\"s_inodez\" + bytes(1);"
                " assert b.count(old) == 1;"
                " open(\"/tmp/btf\", \"wb\").write(b.replace(old, new))'")
NO_WALKS = "unshare -m sh -c 'mount --bind /tmp/btf /sys/kernel/btf/vmlinux && {}'"
path = limitation("no-walks", NO_WALKS, {BY_TYPE: ["type:Kernel|Object caches (slab)"]})
show(f"{GUEST}/check.py by-type {path}")
# The files are named all the same.
fixtures("told", path)

# Reading every word of pagemap, as on kernels without PAGEMAP_SCAN, against a
# scan of the same state.
show("cd /tmp && ncmu-scantest scan --threshold=0 /tmp/scanned.json.gz")
show("cd /tmp && ncmu-scantest scan --threshold=0 --full-read /tmp/full-read.json.gz")
for name in ("scanned", "full-read"):
    show(f"{GUEST}/check.py totals /tmp/{name}.json.gz")
    fixtures("told", f"/tmp/{name}.json.gz")
    machine.succeed(f"{GUEST}/check.py rows --same-guest /tmp/{name}.json.gz /run/fixtures/*.json"
                    f" > /tmp/{name}.rows")
show(f"{GUEST}/check.py same /tmp/scanned.rows /tmp/full-read.rows 0 swapped swapfork"
     " fix-clean fix-dirty fix-shared fix-unmapped")

# What a scan does not list is said from what /proc and the mounted cgroup tree
# list, not from the namespaces of the scan.
PROCESSES = "Processes outside this container are not listed: their memory is under <unknown>."
PROCESS_ROWS = ["process:<unknown>", "program:<unknown>"]
SERVICES = ("Services outside the mounted part of the cgroup tree are not listed: their memory, "
            "and memory charged to no service, is under <cgroup ID missing> or <unknown>.")
SERVICE_ROWS = ["unit:<cgroup ID missing>", "unit:<unknown>"]
UNKNOWN_PROCESSES = "Could not read /proc/2/stat. Whether /proc lists every process is not known."
ALL = {PROCESSES: PROCESS_ROWS, SERVICES: SERVICE_ROWS, UNKNOWN_PROCESSES: []}


def scanned(name, command, *said):
    """Scan by `command`, in which {} runs ncmu, and require of these sentences
    those `said` and no other."""
    return limitation(name, command, {sentence: ALL[sentence] for sentence in said},
                      unsaid=[sentence for sentence in ALL if sentence not in said])


# The scans above and this list everything.
assert show("stat -c %i /sys/fs/cgroup; cat /proc/2/comm").split() == ["1", "kthreadd"]
scanned("plain", "{}")
# A PID namespace below the first with the /proc of the first, and with its own.
path = scanned("host-proc", "unshare --pid --fork {}")
fixtures("told", path)
# It knows itself by the ID that /proc has for it, not by that in its namespace.
show(f"{GUEST}/check.py own-note {path}")
path = scanned("own-proc", "unshare --pid --fork --mount-proc {}", PROCESSES)
fixtures("no-processes", path)
# Process 2 is there and may not be read, which says nothing of the namespace.
machine.succeed("cat /proc/2/stat > /tmp/hidden-stat && chmod 000 /tmp/hidden-stat")
path = scanned("unread-2", "unshare -m sh -c 'mount --bind /tmp/hidden-stat /proc/2/stat"
               f" && {NO_DAC} \"{{}}\"'", UNKNOWN_PROCESSES)
fixtures("told", path)
# A cgroup namespace with the tree as the first one mounts it.
assert show("unshare --cgroup cat /proc/self/cgroup").strip() == "0::/"
scanned("host-cgroups", "unshare --cgroup {}")
# Part of the tree in the first cgroup namespace.
path = scanned("subtree", "unshare -m sh -c 'mkdir -p /tmp/subtree"
               " && mount --bind /sys/fs/cgroup/system.slice /tmp/subtree"
               " && umount -l /sys/fs/cgroup && {}'", SERVICES)
fixtures("told", path, "/run/fixtures/{private,shared_b,files,unmapped}.json")

# A container with real root: PID, mount and cgroup namespaces of its own, the
# capabilities kept. The fixtures already held are outside it.
CONTAINED = (f"systemd-run --wait --pipe -q --unit=container -p Delegate=yes"
             f" bash {REPO}/tests/vm/scan/guest/container.sh {REPO}/tests/vm/scan/guest")
# A scope would hold the client of the container's service alone.
# A service does not inherit what the driver of the terminal sets.
ON_TERMINAL = ("systemd-run -p CPUQuota=10% --setenv=TERM=xterm-256color --setenv=LC_ALL=C.UTF-8"
               " --setenv=NCMU_TEST_FRAME_MARKER=1")
path = limitation("container", f"{CONTAINED} /run/inner.json {{}}",
                  {PROCESSES: PROCESS_ROWS, SERVICES: SERVICE_ROWS}, unsaid=[UNKNOWN_PROCESSES],
                  terminal=CONTAINED.replace("systemd-run", ON_TERMINAL) + " /run/inner-terminal.json ncmu",
                  slowed="")
fixtures("outside", path, "/run/inner.json -- /run/fixtures/{private,thp,clonevm,swapped,"
         "swapfork,hugeanon,hugefile,files,shared_a,shared_b,unmapped}.json")
