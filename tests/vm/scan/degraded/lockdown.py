# Lockdown at confidentiality, which cannot be undone, so it is a guest of its
# own.
provide_swap_and_hugepages(machine)
keep_dirty_pages(machine)
NAMES = ["private", "shared_a", "shared_b", "files", "unmapped", "swapped", "swapfork",
         "clonevm"]
for name in NAMES:
    fixture(name)
machine.succeed("sleep 5")
show("uname -r; nproc; free -m")
full_scan(show("cd /tmp && ncmu -o /tmp/before.json.gz"))
fixtures("told", "/tmp/before.json.gz")

machine.succeed("echo confidentiality > /sys/kernel/security/lockdown")
show("cat /sys/kernel/security/lockdown")
machine.fail("dd if=/proc/kcore of=/dev/null bs=4096 count=1")
REASON = "reading kernel memory is not permitted"
SENTENCE = ("Cached files are not named, except by the processes that map them, and kernel "
            f"objects are shown by type only: {REASON}.")
path = limitation("lockdown", "{}", {SENTENCE: ["type:Cached files|<not identified>",
                                                "type:Kernel|Object caches (slab)",
                                                "file:<not identified>"]})
show(f"{IDENTITY} limited {path} '{REASON}'")
fixtures("unnamed", path)
show(f"{GUEST}/check.py lacks {path} 'type:Btrfs metadata' 'file:<metadata>'")
