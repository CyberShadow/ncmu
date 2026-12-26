
# Criterion 4: a capture read by build-model.py against the native scan of the
# same quiet machine. build-model.py counts mapped hugetlb pages twice, and in
# a guest this small cannot make up for it, so the pool is emptied meanwhile.
stop_fixtures("hugeanon", "hugefile")
machine.succeed("sysctl vm.nr_hugepages=0 && sleep 5")
# -P: the script's directory holds an inspect.py, which would hide Python's.
show(f"python3 -P -B {REPO}/tools/memory-snapshot/capture.py /tmp/capture --skip-crawl")
show("ncmu-scantest scan --threshold=0 --refs=/tmp/refs.jsonl /tmp/native.json.gz")
# The held memory is what it should be in the model that is compared.
fixtures("told", "/tmp/native.json.gz")
show(f"python3 -B {REPO}/tools/memory-model/build-model.py --threshold 0"
     " /tmp/capture /tmp/reference.json.gz")
show(f"{GUEST}/check.py compare /tmp/reference.json.gz /tmp/native.json.gz /tmp/refs.jsonl"
     " /run/fixtures/*.json")
machine.succeed("sysctl vm.nr_hugepages=32")
fixture("hugeanon")
fixture("hugefile")
