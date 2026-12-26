# The memory controller is mounted as cgroup v1, beside a cgroup v2 tree that
# names the services without counting their memory.
REASON = "Services are not identified: the system uses cgroup v1."


def wrapper(name):
    return f"bash {REPO}/tests/vm/scan/guest/v1-group.sh {name}"


def check_guest():
    machine.succeed("grep -q ' - cgroup .*memory' /proc/self/mountinfo")
    machine.fail("grep -qw memory /sys/fs/cgroup/cgroup.controllers")
    # What a scan that read them would take for the IDs of services.
    machine.succeed("python3 -c 'b = open(\"/proc/kpagecgroup\", \"rb\").read(8 << 20);"
                    " assert any(b)'")
    show("cat /proc/$(systemctl show -P MainPID fix-private)/cgroup")
    usage = int(show("cat /cgroup-v1/private/memory.usage_in_bytes"))
    assert usage > 32 << 20, usage
