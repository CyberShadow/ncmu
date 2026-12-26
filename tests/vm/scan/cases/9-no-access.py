
# Where kernel memory or the addresses in it cannot be had, the scan is complete
# all the same and says why it does not name files.
machine.succeed("dmsetup info stall")
# Files that a process maps and files that none does, in this order: the Btrfs
# fixture compacts memory, which drains what was just written of the unmapped
# file, and nothing may be compacted once `files` has mapped its own.
for name in ("unmapped", "btrfs", "files"):
    fixture(name)


def without_btrfs_metadata(path):
    show(f"{GUEST}/check.py scan-log {path} {path}.log absent")
    show(f"{GUEST}/check.py lacks {path} 'type:Btrfs metadata' 'file:<metadata>'")


machine.succeed("sysctl -qw kernel.kptr_restrict=1")
for name, reason, command in (
        ("hidden-symbols", "the kernel hides its symbol addresses", "{}"),
        ("denied", "reading kernel memory is not permitted",
         "capsh --drop=cap_sys_rawio -- -c '{}'"),
        ("no-kcore", "this system shows no kernel memory",
         "unshare -m sh -c 'mount --bind /dev/null /proc/kcore && {}'")):
    machine.succeed(f"sysctl -qw kernel.kptr_restrict={2 if name == 'hidden-symbols' else 1}")
    sentence = ("Cached files are not named, except by the processes that map them, and kernel "
                f"objects are shown by type only: {reason}.")
    path = limitation(name, command, {sentence: ["type:Cached files|<not identified>",
                                                 "type:Kernel|Object caches (slab)",
                                                 "file:<not identified>"]})
    show(f"{IDENTITY} limited {path} '{reason}'")
    fixtures("unnamed", path, "/run/fixtures/{files,unmapped}.json")
    without_btrfs_metadata(path)
machine.succeed("sysctl -qw kernel.kptr_restrict=1")
# With kernel memory but without the Btrfs types, the scan names files, those on
# Btrfs too, and says what it cannot tell of them.
UNTOLD_BTRFS = ("Btrfs subvolumes and metadata are not told apart: the kernel does not describe "
                "its Btrfs types.")
path = limitation("no-btrfs-types",
                  "unshare -m sh -c 'mount --bind /dev/null /sys/kernel/btf/btrfs && {}'",
                  {UNTOLD_BTRFS: ["type:Cached files|File data"]})
# The rows of the Btrfs filesystem itself say it too.
show(f"{IDENTITY} without-btrfs-types {path}")
fixtures("told", path, "/run/fixtures/{files,unmapped,btrfs}.json")
without_btrfs_metadata(path)
stop_fixtures("files", "unmapped", "btrfs")
# Every file by itself: what the mappings alone say of the odd names.
machine.succeed(f"{IDENTITY} odd-mappings > /tmp/odd-before &&"
                " capsh --drop=cap_sys_rawio -- -c"
                " 'ncmu-scantest scan --threshold=0 /tmp/mapped-names.json.gz' &&"
                f" {IDENTITY} odd-mappings > /tmp/odd-after")
show(f"{IDENTITY} limited /tmp/mapped-names.json.gz 'reading kernel memory is not permitted'"
     " names /tmp/odd-before /tmp/odd-after")
show("for name in a b w held odd twins same shadow bound ipc1 ipc2; do systemctl stop id-$name; done")
