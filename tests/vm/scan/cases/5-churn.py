
# Criterion 6: processes, files and services that come and go during the scans.
machine.succeed(f"systemd-run --unit=churn -p Delegate=yes -p KillMode=mixed"
                f" {GUEST}/churn.py /run/churn.count")
machine.wait_until_succeeds(f"{GUEST}/churn.py ready /run/churn.count", timeout=120)
total = 0
minimum_created = minimum_removed = float("inf")
for number in range(20):
    # The counts directly before and after the scan: processes started and
    # ended, and files made on each of the three filesystems.
    output = machine.succeed(
        f"{GUEST}/churn.py scan /run/churn.count /tmp/churn-{number}.json.gz /tmp/churn.log",
        timeout=300)
    counts, log = output.split("\n", 1)
    started, ended, *made, created, removed = map(int, counts.split())
    print(f"scan {number}: {started} processes started and {ended} ended during it, "
          f"files made: {made}, and {created} services created, {removed} removed")
    full_scan(log)
    # What the scan could not read or place, too.
    print(log)
    assert started > 0 and ended > 0, counts
    assert len(made) == 3 and all(count > 0 for count in made), counts
    assert created > 0 and removed > 0, counts
    minimum_created = min(minimum_created, created)
    minimum_removed = min(minimum_removed, removed)
    total += ended
    machine.succeed(f"{GUEST}/check.py totals /tmp/churn-{number}.json.gz")
    show(f"{GUEST}/check.py scan-log /tmp/churn-{number}.json.gz /tmp/churn.log")
    fixtures("told", f"/tmp/churn-{number}.json.gz")
    show(f"{GUEST}/check.py folders /tmp/churn-{number}.json.gz")
machine.succeed("systemctl is-active churn && systemctl stop churn")
show("journalctl -u churn -o cat | grep -Fx 'All churn workers finished'")
# Nothing the workload set out to do failed.
machine.fail("journalctl -u churn | grep -E 'Traceback|Error'")
print(f"{total} processes ended during the 20 scans; minimum per scan: "
      f"{minimum_created} services created, {minimum_removed} removed")
show("zcat /tmp/churn-19.json.gz | python3 -c 'import json, sys;"
     " print(*json.load(sys.stdin)[\"provenance\"], sep=chr(10))'")
