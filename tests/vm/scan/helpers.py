# What every case can use.

import shlex

GUEST = f"python3 -B {REPO}/tests/vm/scan/guest"
IDENTITY = f"{GUEST}/identity.py"


def show(command, timeout=900, node=None):
    """Run a command in the guest and print what it says."""
    output = (node or machine).succeed(command + " 2>&1", timeout=timeout)
    print(output)
    return output


def trace_command(readers=False):
    # With three million objects, tracing reads took over 120 s. Filtering out
    # reads with seccomp kept the complete mutation trace under ten seconds.
    excluded = "" if readers else " -e trace=!read,readv,pread64,preadv,preadv2"
    return "strace --seccomp-bpf -f -y -v -qq -s 16" + excluded


def full_scan(output, *sentences):
    """The output of `ncmu -o` has to be that of a full scan, and to have each
    sentence as a line."""
    assert "Memory pages:" in output and "Limited view" not in output, output
    for sentence in sentences:
        assert sentence in output.splitlines(), (sentence, output)


def fixture(name, wait=True, node=None, wrapper=""):
    """Run a fixture of guest/fixtures.py as the service fix-NAME. `wrapper`
    runs it."""
    node = node or machine
    facts = f"/run/fixtures/{name}.json"
    node.succeed(f"systemd-run --unit=fix-{name} {wrapper} {GUEST}/fixtures.py {name} {facts}")
    if wait:
        node.wait_until_succeeds(
            f"test -e {facts} || systemctl is-failed fix-{name}", timeout=180)
        node.succeed(f"test -e {facts} || (journalctl -u fix-{name} >&2; false)")


def stop_fixtures(*names):
    for name in names:
        machine.succeed(f"systemctl stop fix-{name}; rm -f /run/fixtures/{name}.json")


# The scan screen is drawn ten times a second at most, and the scan of a small
# guest can be over in two of those.
SLOWED = "systemd-run --scope -q -p CPUQuota=10% --"


def says(sentences, command, node=None, slowed=SLOWED, never=()):
    """On a terminal, the scan screen and then the title or the footer say each
    sentence, and no screen matches any of `never`. `slowed` runs the command."""
    quoted = " ".join([*(f"--never {shlex.quote(pattern)}" for pattern in never),
                       *(shlex.quote(sentence) for sentence in sentences)])
    show(f"{GUEST}/interactive.py says {quoted} -- {slowed} {command}", node=node, timeout=600)


def limitation(name, command, said, explained={}, unsaid=(), never=(), full=True,
               terminal=None, slowed=SLOWED):
    """What a scan says of a condition, everywhere that it has to. `command` is
    a shell command in which {} stands for ncmu's own, and `said` maps each
    sentence to the rows that carry it as their note; `explained` likewise, of
    what only rows say. Each sentence is in the -o output, the provenance, the
    notes of its rows, on the scan screen and in the title or the footer. None
    of `unsaid` is in the model, and nothing matches `never` on a terminal.
    `full` is whether a full scan runs. Returns the path of the model."""
    path = f"/tmp/{name}.json.gz"
    output = show("cd /tmp && " + command.format(f"ncmu -o {path}") + f" > {path}.log 2>&1 && cat {path}.log")
    if full:
        full_scan(output, *said)
    else:
        assert "Memory pages:" not in output, output
        for sentence in said:
            assert sentence in output.splitlines(), (sentence, output)
    show(f"{GUEST}/check.py totals {path}")
    for sentences, check in ((said, "states"), (explained, "notes")):
        for sentence, rows in sentences.items():
            quoted = " ".join(map(shlex.quote, [sentence, *rows]))
            show(f"{GUEST}/check.py {check} {path} {quoted}")
    if unsaid:
        quoted = " ".join(map(shlex.quote, unsaid))
        show(f"{GUEST}/check.py unsaid {path} {quoted}")
    if said or never:
        says(list(said), terminal or command.format("ncmu"), slowed=slowed, never=never)
    return path


def fixtures(condition, path, facts="/run/fixtures/*.json", node=None):
    """Every fixture's memory is where `condition` allows it; see check.py."""
    show(f"{GUEST}/check.py fixtures {condition} {path} {facts}", node=node)


def provide_swap_and_hugepages(node):
    node.succeed("dd if=/dev/zero of=/ext4/swap bs=1M count=384 status=none && chmod 600 /ext4/swap")
    node.succeed("mkswap /ext4/swap && swapon /ext4/swap")
    node.succeed("sysctl vm.nr_hugepages=32")


def keep_dirty_pages(node):
    """No page is written back on its own, so that the fixtures' states stay."""
    node.succeed("sysctl vm.dirty_expire_centisecs=360000 vm.dirty_writeback_centisecs=0"
                 " vm.dirty_background_ratio=50 vm.dirty_ratio=80")
    node.succeed("mkdir -p /run/fixtures /hugetlb && mount -t hugetlbfs none /hugetlb")
