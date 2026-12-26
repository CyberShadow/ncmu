# The walk of many inodes and dentries: its time, the scan's peak memory and
# gaps, several times. Run apart from the test, by the `size` target.
import re

FILES, FOLDERS, MISSING = 540_000, 400, 200_000
# The least of each that the walk has to meet.
LEAST = 500_000


def show(command, timeout=900):
    output = machine.succeed(command + " 2>&1", timeout=timeout)
    print(output)
    return output


show("uname -r; nproc; free -m")
# Files of a tmpfs, which takes no disk, in folders large enough to be shown,
# and names that are not there on ext4.
machine.succeed("mkdir /many && mount -t tmpfs -o size=2G,nr_inodes=2m none /many")
machine.succeed(
    "python3 -c 'import os\n"
    f"for folder in range({FOLDERS}):\n"
    "    os.mkdir(f\"/many/{folder}\")\n"
    f"    for number in range({FILES // FOLDERS}):\n"
    "        os.close(os.open(f\"/many/{folder}/file-{number}\", os.O_CREAT | os.O_WRONLY))\n"
    f"for number in range({MISSING}):\n"
    "    os.path.exists(f\"/ext4/missing-{number}\")\n'", timeout=1800)
machine.succeed("sync; sleep 5")

for run in range(3):
    show("uptime")
    output = show("cd /tmp && ncmu-scantest scan /tmp/size-%d.json.gz" % run)
    phase = re.search(r"Kernel objects: ([0-9.]+) s, .*, ([0-9,]+) objects", output)
    seconds, objects = float(phase[1]), int(phase[2].replace(",", ""))
    assert objects >= 2 * LEAST, objects
    print(f"run {run}: {objects} objects walked in {seconds} s, "
          f"{1e6 * seconds / objects:.3f} us each")
show("cd /tmp && ncmu-scantest scan --threshold=0 /tmp/size-all.json.gz")
show("python3 -c 'import gzip, json; "
     "print(*json.load(gzip.open(\"/tmp/size-0.json.gz\"))[\"provenance\"], sep=chr(10))'")
for workers in (1, 4):
    output = show(f"ncmu-kernel-probe walk {workers}"
                  " | grep -E 'total|walked .* objects|peak|gap'")
    for kind in ("inodes", "dentries"):
        walked = int(re.search(rf"total {kind}: walked (\d+)", output)[1])
        assert walked >= LEAST, (kind, walked)
show("ncmu-kernel-probe inode-list")
