# Where services are not told apart, against the normal scan of another guest
# with the same fixtures.
NAMES = ["private", "shared_a", "shared_b", "files", "unmapped", "swapped", "swapfork",
         "clonevm", "hugeanon", "hugefile", "objects"]
UNTOLD = "<service not identified>"

for node, wrap in ((normal, lambda name: ""), (machine, wrapper)):
    provide_swap_and_hugepages(node)
    keep_dirty_pages(node)
    for name in NAMES:
        fixture(name, node=node, wrapper=wrap(name))
    node.succeed("sleep 5")
    show("uname -r; nproc; free -m; grep cgroup /proc/self/mountinfo;"
         " cat /sys/fs/cgroup/cgroup.controllers", node=node)
check_guest()

# Nowhere is a count of services that were not read.
path = limitation("no-services", "{}", {REASON: [f"unit:{UNTOLD}"]}, never=[r"\b0 services"])
show(f"{GUEST}/check.py one-unit {path}")
show(f"{GUEST}/check.py lacks {path} 'unit:<cgroup ID missing>' 'unit:<unknown>' 'unit:<n/a>'"
     " 'unit:<root>'")
fixtures("untold", path)

# The files, processes and kernel objects are those of a normal scan.
for node, name in ((normal, "normal"), (machine, "degraded")):
    show(f"cd /tmp && ncmu-scantest scan --threshold=0 /tmp/{name}-scan.json.gz", node=node)
    show(f"{GUEST}/check.py totals /tmp/{name}-scan.json.gz", node=node)
    fixtures("told" if name == "normal" else "untold", f"/tmp/{name}-scan.json.gz", node=node)
    node.succeed(f"{GUEST}/check.py rows /tmp/{name}-scan.json.gz /run/fixtures/*.json"
                 f" > /tmp/{name}.rows")
    show(f"{GUEST}/check.py folder /tmp/{name}-scan.json.gz fix-objects 3000", node=node)
machine.succeed(f"echo {shlex.quote(normal.succeed('cat /tmp/normal.rows'))} > /tmp/normal.rows")
show(f"{GUEST}/check.py same /tmp/normal.rows /tmp/degraded.rows 1048576 private swapped swapfork"
     " clonevm fix-clean fix-dirty fix-shared fix-unmapped fix-objects")

# What the scan asks of the kernel without services.
read_trace = trace_command(readers=True)
machine.succeed(f"{read_trace} -o /tmp/scan.trace ncmu -o /tmp/traced.json.gz")
show(f"{GUEST}/check.py trace /tmp/scan.trace /tmp/traced.json.gz --readers")
