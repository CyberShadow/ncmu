
# Criterion 5: what the whole scan asks of the kernel.
TRACE = trace_command()
read_trace = trace_command(readers=True)
machine.succeed(f"{read_trace} -o /tmp/scan.trace ncmu -o /tmp/traced.json.gz")
show(f"{GUEST}/check.py trace /tmp/scan.trace /tmp/traced.json.gz --readers")
path = "/tmp/browser.trace"
split = int(show(f"{GUEST}/interactive.py trace {path} {TRACE} -o {path} ncmu", timeout=600))
show(f"{GUEST}/check.py trace {path} --rescan-offset {split}")
# The traced scan walked inodes and dentries.
show(f"{GUEST}/check.py folders /tmp/traced.json.gz")
# strace shows that the calls are PAGEMAP_SCAN; their flags are in memory.
output = show(f"gdb -batch -nx -x {REPO}/tests/vm/scan/guest/scan_arguments.py"
              " --args $(readlink -f $(command -v ncmu)) -o /tmp/debugged.json.gz")
assert "flags: [0]" in output, output
