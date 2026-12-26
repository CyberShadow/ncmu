
# Too few descriptors lose nothing: the scan is complete, or fails and says why.
status, output = machine.execute("cd /tmp && (ulimit -n 16; ncmu -o /tmp/low.json.gz) 2>&1")
print(status, output)
if status == 0:
    full_scan(output)
    assert "could not be read" not in output, output
    machine.succeed(f"{GUEST}/check.py totals /tmp/low.json.gz")
    fixtures("told", "/tmp/low.json.gz")
else:
    assert "Cannot" in output and ("error 24" in output or "Too many open files" in output), output
    machine.fail("ls /tmp/low.json.gz* /tmp/.low.json.gz*")
stop_fixtures(*HELD)
