# The kernel counts no memory by cgroup: cgroup_disable=memory.
REASON = "Services are not identified: the cgroup v2 tree has no memory counters."


def wrapper(name):
    return ""


def check_guest():
    machine.succeed("grep -q cgroup_disable=memory /proc/cmdline")
    machine.fail("grep -qw memory /sys/fs/cgroup/cgroup.controllers")
    # The file is there all the same, and names no cgroup.
    machine.succeed("python3 -c 'b = open(\"/proc/kpagecgroup\", \"rb\").read(8 << 20);"
                    " assert b and not any(b)'")
