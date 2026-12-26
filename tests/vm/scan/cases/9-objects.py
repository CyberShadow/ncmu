# The folders behind the object caches, against what census.py --dentries counts.
OBJECTS = f"{GUEST}/objects.py"
# Inodes with cached pages and no dentry. Dropping the dentry cache takes the
# dentries of all that is not in use, so it comes before the folders are made.
show(f"{OBJECTS} unnamed /run/unnamed.facts")
machine.succeed("sync; echo 2 > /proc/sys/vm/drop_caches")
machine.succeed(f"systemd-run --unit=objects --service-type=notify {OBJECTS} setup")
show("cd /tmp && ncmu-scantest scan --threshold=0 /tmp/objects.json.gz")
show(f"{CENSUS} --dentries --top-dirs 100000 /tmp/dentries.json", timeout=1800)
show("cd /tmp && ncmu-scantest scan --threshold=0 /tmp/objects-after.json.gz")
machine.succeed(f"{GUEST}/check.py totals /tmp/objects.json.gz /tmp/objects-after.json.gz")
show(f"{OBJECTS} compare /tmp/dentries.json /run/unnamed.facts /tmp/objects.json.gz"
     " /tmp/objects-after.json.gz")

# Without the walks the object caches are by type, and everything else is as
# before.
output = show("cd /tmp && ncmu-scantest scan --threshold=0 --no-kernel-objects"
              " /tmp/by-type.json.gz")
assert "Kernel objects are shown by type only" not in output, output
machine.succeed(f"{GUEST}/check.py totals /tmp/by-type.json.gz")
show(f"{OBJECTS} skipped /tmp/objects-after.json.gz /tmp/by-type.json.gz")
machine.succeed("systemctl stop objects")
# The walk begins from the system's counts, and only a scan that walks reads
# them: with one that cannot be read, that scan fails and the other goes on.
BROKEN = "unshare -m sh -c 'mount --bind /dev/null /proc/sys/fs/inode-nr && cd /tmp && {}'"
show(BROKEN.format("ncmu-scantest scan --no-kernel-objects /tmp/no-count.json.gz"))
machine.succeed(f"{GUEST}/check.py totals /tmp/no-count.json.gz")
output = machine.fail(BROKEN.format("ncmu -o /tmp/broken-count.json.gz") + " 2>&1")
assert "Malformed count of kernel objects" in output, output

# Stopping the scan, and q, while the walk goes on: with enough dentries that
# it is seen to go on.
machine.succeed("python3 -c 'import os; [os.path.exists(f\"/ext4/absent{n}\")"
                " for n in range(3_000_000)]'", timeout=900)
show("ncmu-scantest stop", timeout=600)
# Give the real walk enough time to outlast the age of its last rendered count.
WALK = "systemd-run --scope -q -p CPUQuota=25% -- ncmu"
walk_times = []
for number in range(2):
    output = show(f"{WALK} -o /tmp/walk-reference-{number}.json.gz", timeout=600)
    [objects] = [line for line in output.splitlines() if line.startswith("Kernel objects: ")]
    walk_times.append(float(objects.split()[2]))
# Use the shorter whole-walk time even if one sample ran slower.
walk_seconds = min(walk_times)
print(f"Undisturbed object walk times: {walk_times}; using {walk_seconds:.3f} s")
for number in range(1, 11):
    print(f"Quit repetition {number} of 10")
    show(f"{GUEST}/interactive.py walk {walk_seconds} {WALK}", timeout=600)
