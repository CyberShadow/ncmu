provide_swap_and_hugepages(machine)
keep_dirty_pages(machine)
show("uname -r; nproc; free -m; grep cgroup2 /proc/self/mountinfo")

# Held for the cases that look at known memory, in the order they depend on each
# other.
HELD = ["private", "shared_a", "shared_b", "files", "swapped", "swapfork", "unmapped",
        "thp", "hugeanon", "hugefile", "clonevm", "special"]
for name in HELD:
    fixture(name)
# Settle what setting up left behind, without cleaning the dirty fixture.
machine.succeed("sleep 5")
