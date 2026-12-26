
# Criterion 3: reading pagemap through PAGEMAP_SCAN and reading every word of it
# give the same entries.
dumped = machine.succeed(
    "cat /run/fixtures/{thp,hugeanon,hugefile,special,swapped,swapfork,clonevm,files}.json"
    " | python3 -c 'import json, sys; d = json.JSONDecoder(); s = sys.stdin.read(); at = 0\n"
    "while at < len(s):\n f, at = d.raw_decode(s, at); print(*f[\"pids\"], end=\" \")'").strip()


def dump(name, options):
    """Dump the entries, and count the PAGEMAP_SCAN calls it took."""
    machine.succeed(f"strace -f -qq -e trace=ioctl -o /tmp/{name}.trace"
                    f" ncmu-scantest dump {options} {dumped} > /tmp/{name}.dump")
    return int(machine.succeed(f"grep -c PAGEMAP_SCAN /tmp/{name}.trace || true"))


assert dump("ioctl", "") > 0
assert dump("full", "--full-read") == 0
show(f"{GUEST}/check.py dumps /tmp/ioctl.dump /tmp/full.dump"
     " /run/fixtures/{thp,hugeanon,hugefile,special,swapped,swapfork,clonevm,files}.json")
