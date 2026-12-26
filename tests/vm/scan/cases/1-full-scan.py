
# Criteria 1, 2 and 12: the installed program's scan.
full_scan(show("cd /tmp && ncmu -o /tmp/full.json.gz 2>/tmp/full.log && cat /tmp/full.log"))
machine.succeed(f"{GUEST}/check.py totals /tmp/full.json.gz")
fixtures("told", "/tmp/full.json.gz")
show(f"{GUEST}/check.py scan-log /tmp/full.json.gz /tmp/full.log coverage")
