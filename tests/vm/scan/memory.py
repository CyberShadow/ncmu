# The same fixtures as the full scan, in a 2 GiB guest.
import re

output = show("cd /tmp && /run/current-system/sw/bin/time -f 'Kernel peak RSS: %M KiB' ncmu -o /tmp/memory.json.gz")
full_scan(output)
show(f"{GUEST}/check.py totals /tmp/memory.json.gz")

units = {"B": 1, "KiB": 1024, "MiB": 1024**2, "GiB": 1024**3}
reported = [float(size) * units[unit] for size, unit in
            re.findall(r"peak memory so far ([\d.]+) ([KMGT]iB|B)", output)]
[rss] = re.findall(r"^Kernel peak RSS: (\d+) KiB$", output, re.MULTILINE)
assert max(reported) <= 150 * units["MiB"], output
assert int(rss) <= 150 * 1024, output
