
# The files behind cached memory, against what census.py --folios finds.
show(f"{IDENTITY} setup /run/identity.facts")
show("sleep 5")
# A suspended device queues writes, so their pages stay under writeback.
machine.succeed("dmsetup suspend --nolockfs --noflush stall")
machine.succeed(f"{IDENTITY} writeback /stall/id-writeback")
full_scan(show("cd /tmp && ncmu -o /tmp/identity.json.gz"))
show(f"{CENSUS} --folios --folio-min-bytes 1 /tmp/census.json", timeout=1800)
show("cd /tmp && ncmu-scantest scan --threshold=0 /tmp/identity-all.json.gz")
show(f"{CENSUS} --folios --folio-min-bytes 1 /tmp/census-after.json", timeout=1800)
# The census leaves what it loaded in the cache, so the scan whose coverage it
# measures comes after it.
show("cd /tmp && ncmu-scantest scan --threshold=0 /tmp/identity-after.json.gz")
machine.succeed("dmsetup resume stall")
machine.succeed(f"{GUEST}/check.py totals /tmp/identity.json.gz /tmp/identity-all.json.gz"
                " /tmp/identity-after.json.gz")
show(f"{IDENTITY} coverage /tmp/identity-after.json.gz /tmp/census.json")
show(f"{IDENTITY} compare /tmp/identity-all.json.gz /tmp/census.json /tmp/census-after.json /run/identity.facts")
