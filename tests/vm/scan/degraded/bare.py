# No Btrfs, not even the module, and no swap.
start_all()
machine.wait_for_unit("multi-user.target")
machine.succeed("mkfs.ext4 /dev/vdc && mkdir /ext4 && mount /dev/vdc /ext4")
machine.succeed("mount -o remount,huge=never /dev/shm")
keep_dirty_pages(machine)
machine.succeed("sysctl vm.nr_hugepages=32")
NAMES = ["private", "shared_a", "shared_b", "files", "unmapped", "clonevm", "hugeanon",
         "hugefile"]
for name in NAMES:
    fixture(name)
machine.succeed("sleep 5")
show("uname -r; nproc; free -m; cat /proc/swaps /proc/filesystems")
machine.fail("grep -w btrfs /proc/filesystems")
machine.fail("test -e /sys/kernel/btf/btrfs")
machine.succeed("test $(wc -l < /proc/swaps) = 1")

path = "/tmp/bare.json.gz"
full_scan(show(f"cd /tmp && ncmu -o {path} 2>{path}.log && cat {path}.log"))
show(f"{GUEST}/check.py scan-log {path} {path}.log coverage")
show(f"{GUEST}/check.py totals {path}")
fixtures("told", path)
show(f"{GUEST}/check.py lacks {path} 'location:Swap' 'type:Logical swap' 'type:Btrfs metadata'"
     " 'type:Zswap pool (holds compressed swap)' 'type:Graphics driver (GPU)'")
show(f"{GUEST}/check.py unsaid {path} 'Btrfs subvolumes and metadata are not told apart'")
