
# Name limits exercised by a delegated service running as an ordinary user.
NAMES = f"{GUEST}/names.py"
machine.succeed("install -d -o scanner -m 0700 /ext4/unit-a-names")
try:
    show("systemd-run --unit=unit-a-names -p User=scanner -p Delegate=memory"
         f' {NAMES} hold /ext4/unit-a-names "$(command -v unshare)"'
         ' "$(command -v ncmu-test-process-name)"', timeout=180)
    machine.wait_until_succeeds(
        "test -f /ext4/unit-a-names/ready.json || systemctl is-failed --quiet unit-a-names",
        timeout=180)
    machine.succeed("test -f /ext4/unit-a-names/ready.json || "
                    "(journalctl -u unit-a-names >&2; false)")
    output = show("ncmu -o /tmp/unit-a-names.json.gz")
    full_scan(output)
    assert "Mapping names beyond the scan's text allowance:" in output, output
    assert "Program names beyond the scan's text allowance:" in output, output
    import re
    peaks = re.findall(r"peak memory so far ([\d.]+) MiB", output)
    assert peaks and max(map(float, peaks)) < 1024, output
    object_size = machine.succeed("awk '$1 == \"vm_area_struct\" {print $4}' /proc/slabinfo").strip()
    print(f"Kernel vm_area_struct object size: {object_size} bytes")
    show(f"{GUEST}/check.py totals /tmp/unit-a-names.json.gz")
    show(f"{NAMES} verify /ext4/unit-a-names/ready.json /tmp/unit-a-names.json.gz")
    for mode, command in (
        ("kernel", "ncmu-scantest --threshold=0 scan /tmp/unit-a-maps.json.gz"),
        ("maps", "unshare -m sh -c 'mount --bind /dev/null /proc/kcore && "
                 "ncmu-scantest --threshold=0 scan /tmp/unit-a-maps.json.gz'"),
    ):
        show(command)
        show(f"{GUEST}/check.py totals /tmp/unit-a-maps.json.gz")
        show(f"{NAMES} verify-maps /ext4/unit-a-names/ready.json /tmp/unit-a-maps.json.gz {mode}")
finally:
    machine.succeed("systemctl stop unit-a-names && rm -rf /ext4/unit-a-names "
                    "/tmp/unit-a-names.json.gz /tmp/unit-a-maps.json.gz")
