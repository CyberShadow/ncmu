
# Criterion 7: the browser, a rescan that keeps the view, and q during a scan;
# with memory that takes the scan long enough to be seen. Criterion 12: its
# phases then.
show(f"{GUEST}/interactive.py processes", timeout=600)
fixture("large")
show(f"{GUEST}/interactive.py", timeout=600)
stop_fixtures("later")

# Criterion 8: ncmu's own memory, in a service of its own.
full_scan(show("systemd-run --unit=own --wait -q ncmu -o /tmp/own.json.gz; journalctl -u own -o cat"))
machine.succeed(f"{GUEST}/check.py totals /tmp/own.json.gz")
show(f"{GUEST}/check.py share /tmp/own.json.gz own.service ncmu 0.9")
stop_fixtures("large")
