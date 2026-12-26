
# The first service tree cannot contain this fixture, but its charged pages
# must appear under the new service in both accountings.
try:
    full_scan(show(f"gdb -batch -nx --return-child-result"
                   f" -x {REPO}/tests/vm/scan/guest/late_group.py"
                   " --args $(readlink -f $(command -v ncmu)) -o /tmp/late-group.json.gz"))
    fixtures("told-files", "/tmp/late-group.json.gz", "/run/fixtures/late_group.json")
finally:
    machine.execute("rm -f /dev/shm/fix-late_group /run/fixtures/late_group.json;"
                    " systemctl stop fix-late_group")
