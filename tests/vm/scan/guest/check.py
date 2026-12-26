#!/usr/bin/env python3
"""What the VM tests require of a model.

check.py totals MODEL...
    Each model is valid and both of its accountings come to the machine's RAM
    and used swap.
check.py fixtures CONDITION MODEL FACTS... [-- FACTS...]
    Every fixture's memory is where CONDITION allows it, by service, process
    and file, in both accountings, and in no other row. The conditions:
    told: as the facts say, on a system that shows all of it.
    told-files: as the facts say for file-backed pages.
    untold: services are not told apart: every unit is <service not identified>.
    no-processes: /proc does not list the fixtures' processes.
    unnamed: kernel memory cannot be read: a file that no process maps has no
    name.
    limited: a limited view that lists the fixtures' processes.
    limited-unlisted: a limited view that cannot read them.
    outside: a scan in a container. The first FACTS are of processes inside,
    those after `--` of processes outside.
check.py states MODEL SENTENCE [HIERARCHY:NAME|NAME...]...
    The model's provenance has the sentence, and the note of each of these rows
    ends with it.
check.py notes MODEL SENTENCE HIERARCHY:NAME|NAME...
    The note of each of these rows ends with the sentence.
check.py unsaid MODEL SENTENCE...
    Neither the provenance nor any note has these.
check.py lacks MODEL HIERARCHY:NAME...
    No node of the hierarchy has this name, whatever [device:inode] follows it.
check.py own-note MODEL
    The note on ncmu's own memory is on the row of a process of ncmu.
check.py by-type MODEL
    No object cache is divided among folders.
check.py one-unit MODEL
    Every byte of every table with a Unit column is under
    <service not identified>.
check.py rows [--same-guest] MODEL FACTS...
    The rows that hold the fixtures' memory, as JSON. For two guests, processes
    are named by their fixtures and units left out; with --same-guest both stay.
check.py same ROWS ROWS TOLERANCE NAME...
    Two such outputs have the same rows, and both have rows of each NAME, a
    process or a part of a file's path. Anonymous memory may differ by TOLERANCE
    bytes, as a process can touch a page meanwhile.
check.py folder MODEL NAME COUNT
    The dentries and inodes of a folder of COUNT empty files are under it.
check.py compare REFERENCE NATIVE REFS FACTS...
    build-model.py's model of a capture and the native model of the same quiet
    machine agree.
check.py dumps IOCTL FULL FACTS...
    Two dumps of the same processes' pagemap entries are the same, and have the
    entries the facts count.
check.py share MODEL UNIT PROGRAM LEAST
    The processes of PROGRAM own at least this share of the anonymous memory
    charged to the service UNIT. Their sizes are printed with it.
check.py folders MODEL...
    Each model divides object caches among folders, as the walk of inodes and
    dentries does.
check.py trace STRACE [OUTPUT [DIAGNOSTICS]] [--readers] [--rescan-offset BYTES]
    Reject mutations and require PAGEMAP_SCAN. Check the output open and stderr
    writes for a save. With --readers, check kernel-memory descriptor isolation.
    With a rescan offset, require process scans on both sides of that offset."""

import argparse
from collections import defaultdict
import json
import os
from pathlib import Path
import re
import sys

REPO = Path(__file__).resolve().parents[4]
sys.path[:0] = [str(REPO / "tests"), str(REPO / "tools" / "memory-model")]

import compare_models as cm

MIB = 1024 * 1024
HUGE_POOL = ["Kernel", "Huge page pool"]
SWAP = ["Logical swap"]
UNTOLD = "<service not identified>"
# Where memory of services that the mounted tree does not list is.
UNLISTED = ("<cgroup ID missing>", "<unknown>")
# Criterion 4: how far system-wide sums of the two models may be apart. They
# are read one after the other by two programs, which each hold memory that the
# other does not see: a Python heap and buffers or ncmu's own, executables,
# libraries and outputs in the page cache, and the kernel's memory for all that.
TOLERANCE = 64 * MIB


def meminfo():
    return {name: int(value.split()[0]) * 1024
            for name, value in (line.split(":") for line in Path("/proc/meminfo").read_text().splitlines())}


def machine_bytes():
    present = sum(map(int, re.findall(r"^\s*present\s+(\d+)", Path("/proc/zoneinfo").read_text(), re.M)))
    memory = meminfo()
    return present * os.sysconf("SC_PAGE_SIZE") + memory["SwapTotal"] - memory["SwapFree"]


def totals(paths):
    for path in paths:
        model = cm.read(path)
        whole = [sum(block["totals"][i] for block in model["blocks"]) for i in range(2)]
        expected = machine_bytes()
        assert whole == [expected] * 2, f"{path}: totals {whole}, RAM and used swap {expected}"
        print(f"{path}: {expected:,} bytes in both accountings")


COVERAGE = "Resident cached files and shared memory: "


def scan_log(model_path, log_path, coverage=False):
    model = cm.read(model_path)
    log = Path(log_path).read_text().splitlines()
    # Phase summaries end at Arrange. Gap counts are the numeric suffixes
    # after that line; limitations and coverage have their own text.
    [end] = [i for i, line in enumerate(log) if line.startswith("Arrange: ")]
    printed = [line for line in log[end + 1:] if re.fullmatch(r".+: [0-9]+", line)]
    stored = [line for line in model["provenance"] if re.fullmatch(r".+: [0-9]+", line)]
    assert printed == stored, (printed, stored)
    if coverage == "absent":
        assert not any(line.startswith(COVERAGE) for line in log + model["provenance"])
    elif coverage:
        [line] = [line for line in log if line.startswith(COVERAGE)]
        assert model["provenance"] and model["provenance"][-1] == line, model["provenance"]
        assert log[-1] == line, log[end + 1:]
        verify_coverage(model, line)
        print(line)
    print(f"{model_path}: {len(printed)} printed gap counts match the model")


def verify_coverage(model, line):
    notes = cm.annotations(model)
    # A memfd lives on the kernel's internal shared-memory filesystem.
    descriptor = os.memfd_create("coverage-check")
    try:
        device = os.fstat(descriptor).st_dev
    finally:
        os.close(descriptor)
    internal = f"Device {os.major(device)}:{os.minor(device)}."
    sizes = [0] * 4
    for (kind, location, _, _, file, _), (_, represented) in cm.tables(model, False)["Measured"].items():
        if kind[0] not in ("Cached files", "In-memory files (tmpfs, shm)") or location != ("RAM",):
            continue
        if kind[-1] in ("Btrfs metadata", "Block device buffers"):
            category = 2
        elif file[-1] == "<not identified>":
            category = 3
        elif ("<deleted, still open>" in file
                or notes.get(("file", "notes", file[:1]), "").startswith(internal)):
            category = 1
        else:
            category = 0
        sizes[category] += represented
    numbers = re.fullmatch(
        re.escape(COVERAGE) + r"(\d+) bytes total"
        + "".join(rf", {name}: (\d+) bytes \((\d+)\.(\d)%\)"
                  for name in ("with a path", "identified without a path",
                               "filesystem metadata", "<not identified>")), line)
    assert numbers, line
    total, *parts = map(int, numbers.groups())
    assert total == sum(sizes) and parts[::3] == sizes, (line, sizes)
    rounded_total = accounted = 0
    for size, whole, decimal in zip(parts[::3], parts[1::3], parts[2::3]):
        accounted += size
        rounded = (2000 * accounted + total) // (2 * total) if total else 0
        assert rounded - rounded_total == 10 * whole + decimal, line
        rounded_total = rounded


def folders(paths):
    for path in paths:
        rows = cm.tables(cm.read(path), False)["Slab, factor 2"]
        # A File path of a folder names its filesystem and more.
        divided = {key[4] for key in rows if len(key[4]) > 1}
        assert divided, f"{path}: no object cache is divided among folders"
        print(f"{path}: object caches divided among {len(divided)} folders and entries")


def pid_of(key):
    match = key[3] and re.search(r"\((\d+)\)$", key[3][-1])
    return int(match[1]) if match else None


def selects(expected, key):
    type_, _, unit, process, file, state = key
    # A table without a column cannot say what the column should hold, so an
    # expectation of such a table names none.
    if expected["type"] is not None and \
            (type_ is None or list(type_[:len(expected["type"])]) != expected["type"]):
        return False
    pid = expected["pid"]
    if pid == "<none>":
        if process[-1] != "<none>":
            return False
    elif pid != "any":
        if pid_of(key) not in (pid if isinstance(pid, list) else [pid]):
            return False
    if expected["unit"] != "any" and (unit is None or unit[-1] != expected["unit"]):
        return False
    if expected["file"] is not None and (file is None or not file[-1].startswith(expected["file"])):
        return False
    return expected["state"] is None or (state is not None and state[-1] == expected["state"])


def read_facts(paths):
    return {Path(path).stem: json.loads(Path(path).read_text()) for path in paths}


KIB = 1024
# The counters that a limited view divides are read apart from the fixtures'
# own, and its split of a service's memory is an estimate.
ESTIMATE = MIB
# A service is charged for the pages of its interpreter's files that it was the
# first to read, which a limited view cannot tell from a fixture's files.
LIBRARIES = 12 * MIB
# How much more than the kernel reports for a listed process may be its row:
# the two are read apart.
LISTED = 8 * MIB
SWAP_PROCESSES, SWAP_PLACES = "Logical swap, factor 1", "Logical swap, factor 2"
NOT_IDENTIFIED = "<not identified>"


class Cell:
    """Rows that may hold bytes of a claim, and what they have to come to in each
    accounting, or None."""

    def __init__(self, allows, fair=None, represented=None):
        self.allows, self.ranges = allows, (fair, represented)


class Claim:
    """The rows of a table, or of all tables if it is None, that `belongs`
    picks: each has to be allowed by a cell, so that none of those bytes is
    anywhere else."""

    def __init__(self, what, table, belongs, cells):
        self.what, self.table, self.belongs, self.cells = what, table, belongs, cells


def judge(tables, claims):
    failed = []
    for claim in claims:
        mine = {(table, key): value for table, rows in tables.items() if claim.table in (None, table)
                for key, value in rows.items() if claim.belongs(key)}
        # Neither anonymous memory nor huge pages are a file's.
        stray = {row: value for row, value in mine.items()
                 if not any(cell.allows(row[1]) for cell in claim.cells)
                 or (is_anonymous(row[1]) or is_huge(row[1])) and row[1][4] not in (None, ("<none>",))}
        if stray:
            failed.append((claim.what, "stray rows", stray))
        for cell in claim.cells:
            rows = {row: value for row, value in mine.items() if cell.allows(row[1])}
            found = [sum(value[i] for value in rows.values()) for i in range(2)]
            for account, size, span in zip(("fair", "represented"), found, cell.ranges):
                if span is not None and not span[0] <= size <= span[1]:
                    failed.append((claim.what, account, size, span, rows))
            if any(cell.ranges):
                print(f"{claim.what}: {found}")
    for row in failed:
        print("FAILED", *row)
    assert claims and not failed, f"{len(failed)} claims not met"
    print(f"ok {len(claims)} claims")


def last(path):
    return path and path[-1]


def is_anonymous(key):
    return key[0] is not None and key[0][0] == cm.ANONYMOUS


def is_huge(key):
    return key[0] is not None and list(key[0][:2]) == HUGE_POOL


def expectations(facts, table="Measured", of=lambda expected: True):
    return [expected for one in facts.values() for expected in one["expect"]
            if expected["table"] == table and of(expected)]


def of_type(type_):
    return lambda expected: expected["type"][:len(type_)] == type_


def exactly(expected, **changed):
    """A cell for the rows that an expectation selects."""
    expected = {**expected, **changed}
    return Cell(lambda key: selects(expected, key), expected["fair"], expected["represented"])


def fixture_unit(name, one):
    """The service of a fixture's process."""
    found = {expected["unit"] for expected in one["expect"]
             if expected["table"] == "Measured" and expected["type"] == [cm.ANONYMOUS]}
    return found.pop() if found else f"fix-{name}.service"


def claimed(facts):
    """The fixtures that say where their memory is, with their service."""
    return [(name, set(one["pids"]), fixture_unit(name, one), {name: one})
            for name, one in facts.items() if one["expect"]]


def file_names(facts):
    return sorted({expected["file"] for expected in expectations(facts)
                   if (expected["file"] or "").startswith("fix-")})


def of_file(file):
    return lambda key: key[4] is not None and bare_name(key[4][-1]) == file


def file_total(facts, file):
    """The expectation that holds all of a file."""
    return whole(expectations(facts, of=lambda expected: expected["file"] == file))


def swap_of(pids):
    """Nothing swaps memory that no process refers to, so that no slot of a
    fixture can be under <none>."""
    return lambda key: pid_of(key) in pids or last(key[3]) == "<none>"


def total(spans):
    spans = list(spans)
    return [sum(span[0] for span in spans), sum(span[1] for span in spans)]


ACCOUNTS = ("fair", "represented")


def whole(found):
    """Of a fixture's expectations of one kind of memory, the one that holds all
    of it, or None."""
    return max(found, key=lambda expected: expected["fair"][0], default=None)


def told_claims(facts, untold=False):
    def moved(expected):
        return dict(expected, unit=UNTOLD) if untold and expected["unit"] != "any" else expected

    claims = []
    for name, pids, unit, own in claimed(facts):
        place = UNTOLD if untold else unit

        # Where units are not told apart, the unit tells nothing of whose a row is.
        def mine(key, pids=pids, unit=unit):
            return pid_of(key) in pids or not untold and last(key[2]) == unit

        anonymous = [exactly(moved(each)) for each in expectations(own, of=of_type([cm.ANONYMOUS]))]
        anonymous += [
            # Its interpreter's memory, of a fixture that says nothing of it.
            Cell(lambda key, pids=pids, place=place: pid_of(key) in pids and last(key[2]) == place),
            # What was swapped out and is in memory still is mapped by nothing.
            Cell(lambda key, place=place: last(key[2]) == place and last(key[3]) == "<none>"
                 and key[0][-1] == "Swap cache")]
        claims.append(Claim(f"anonymous memory of {name}", "Measured",
                            lambda key, mine=mine: is_anonymous(key) and mine(key), anonymous))
        claims.append(Claim(f"huge pages of {name}", "Measured",
                            lambda key, mine=mine: is_huge(key) and mine(key),
                            [exactly(moved(each)) for each in expectations(own, of=of_type(HUGE_POOL))]))
        claims.append(Claim(f"swap of {name}'s processes", SWAP_PROCESSES, swap_of(pids),
                            [exactly(each) for each in expectations(own, SWAP_PROCESSES)]))
        if not untold:
            claims.append(Claim(f"swap charged to {name}", SWAP_PLACES,
                                lambda key, unit=unit: last(key[2]) == unit,
                                [exactly(each) for each in expectations(own, SWAP_PLACES)]))
    charged = expectations(facts, SWAP_PLACES)
    if untold and charged:
        claims.append(Claim("swap charged to the fixtures", SWAP_PLACES, lambda key: True,
                            [Cell(lambda key: last(key[2]) == UNTOLD,
                                  total(each["fair"] for each in charged),
                                  total(each["represented"] for each in charged))]))
    claims += file_claims(facts, moved)
    assert claims, "Nothing is claimed"
    return claims


def file_claims(facts, adjust=lambda expected: expected):
    return [Claim(file, "Measured", of_file(file),
                  [exactly(adjust(each)) for each in
                   expectations(facts, of=lambda each: each["file"] == file)])
            for file in file_names(facts)]


def unnamed_claims(facts):
    """A file that no process maps is not named: its bytes are those of its type
    that its service is charged for and no process maps."""
    unmapped = [file for file in file_names(facts) if file_total(facts, file)["pid"] == "<none>"]
    assert unmapped, "No unmapped file"
    claims = [claim for claim in told_claims(facts) if claim.what not in unmapped]
    for file in unmapped:
        expected = file_total(facts, file)
        claims.append(Claim(f"{file}, not named", "Measured",
                            lambda key, expected=expected: list(key[0][:1]) == expected["type"][:1]
                            and last(key[2]) == expected["unit"],
                            [exactly(expected, file=NOT_IDENTIFIED)]))
        claims.append(Claim(f"the name {file}", "Measured", of_file(file), []))
    return claims


def unlisted_file_claims(facts, unit=None):
    """Files that are named, of processes that are not listed; `unit` is where
    all of them are, if not where the facts say."""
    claims = []
    for file in file_names(facts):
        expected = file_total(facts, file)
        process = "<none>" if expected["pid"] == "<none>" else "<unknown>"
        claims.append(Claim(file, "Measured", of_file(file),
                            [Cell(lambda key, expected=expected, process=process:
                                  list(key[0])[:len(expected["type"])] == expected["type"]
                                  and last(key[2]) == (unit or expected["unit"])
                                  and last(key[3]) == process
                                  and last(key[5]) == expected["state"],
                                  expected["fair"], expected["represented"])]))
    return claims


def no_processes_claims(facts):
    """Services are told apart, so each fixture's memory is exact by service."""
    claims = unlisted_file_claims(facts)
    for name, pids, unit, own in claimed(facts):
        sizes = expectations(own, of=of_type([cm.ANONYMOUS]))
        cells = [Cell(lambda key, unit=unit: last(key[2]) == unit and last(key[3]) == "<none>"
                      and key[0][-1] == "Swap cache")]
        found = whole(sizes)
        cells.append(Cell(lambda key, unit=unit: last(key[2]) == unit and last(key[3]) == "<unknown>",
                          *(found[account] if found else None for account in ACCOUNTS)))
        claims.append(Claim(f"anonymous memory of {name}", "Measured",
                            lambda key, pids=pids, unit=unit: is_anonymous(key)
                            and (pid_of(key) in pids or last(key[2]) == unit), cells))
        claims.append(Claim(f"swap charged to {name}", SWAP_PLACES,
                            lambda key, unit=unit: last(key[2]) == unit,
                            [exactly(each) for each in expectations(own, SWAP_PLACES)]))
    huge = expectations(facts, of=of_type(HUGE_POOL))
    pids = {pid for one in facts.values() for pid in one["pids"]}
    if huge:
        # Huge pages are charged to the root where hugetlb is not accounted.
        cells = []
        for unit in sorted({each["unit"] for each in huge}):
            here = [each for each in huge if each["unit"] == unit]
            cells.append(Cell(lambda key, unit=unit: last(key[2]) == unit and last(key[3]) == "<unknown>",
                              total(each["fair"] for each in here),
                              total(each["represented"] for each in here)))
        claims.append(Claim("huge pages of the fixtures", "Measured",
                            lambda key: is_huge(key) and (pid_of(key) in pids
                                                          or last(key[3]) == "<unknown>"), cells))
    swapped = [each for each in expectations(facts, SWAP_PROCESSES) if not isinstance(each["pid"], list)]
    if swapped:
        claims.append(Claim("swap of the fixtures' processes", SWAP_PROCESSES, swap_of(pids), []))
        # By process, a slot of theirs is not told from another unknown one, so
        # that only too little can be seen.
        claims.append(Claim("swap of unlisted processes", SWAP_PROCESSES,
                            lambda key: last(key[3]) == "<unknown>",
                            [Cell(lambda key: True, *[[sum(each[account][0] for each in swapped),
                                                       float("inf")]
                                                      for account in ("fair", "represented")])]))
    return claims


def limited_claims(facts, listed):
    """A limited view names no file, and divides memory by service from the
    counters. `listed` is whether it can read the fixtures' processes."""
    claims = []
    for name, pids, unit, own in claimed(facts):
        sizes = expectations(own, of=of_type([cm.ANONYMOUS]))
        found = whole(sizes)
        spans = [[found[account][0] - ESTIMATE, found[account][1] + ESTIMATE] if found else None
                 for account in ACCOUNTS]
        own_rows = lambda key, unit=unit: last(key[2]) == unit
        cells = [Cell(lambda key, own_rows=own_rows: own_rows(key) and last(key[3]) == "<none>")]
        if listed:
            cells += [Cell(lambda key, own_rows=own_rows, pids=pids: own_rows(key) and pid_of(key) in pids,
                           *spans),
                      # What the estimate leaves of the service, and of its processes.
                      Cell(lambda key, own_rows=own_rows: own_rows(key) and last(key[3]) == "<unknown>"),
                      Cell(lambda key, pids=pids: pid_of(key) in pids and last(key[2]) == "<unknown>")]
        else:
            cells.append(Cell(lambda key, own_rows=own_rows: own_rows(key) and last(key[3]) == "<unknown>",
                              *spans))
        claims.append(Claim(f"anonymous memory of {name}", "Measured",
                            lambda key, pids=pids, unit=unit: is_anonymous(key)
                            and (pid_of(key) in pids or last(key[2]) == unit), cells))
        claims.append(Claim(f"huge pages of {name}", "Measured",
                            lambda key, pids=pids: is_huge(key) and pid_of(key) in pids, []))
    files = defaultdict(lambda: [0, 0])
    for file in file_names(facts):
        expected = file_total(facts, file)
        # The view tells cached files from shared memory, and no further.
        sizes = files[expected["unit"], expected["type"][0]]
        for account, name in enumerate(ACCOUNTS):
            sizes[account] += expected[name][0]
        claims.append(Claim(f"the name {file}", None, of_file(file), []))
    for (unit, type_), sizes in files.items():
        spans = [[size - ESTIMATE, size + LIBRARIES] for size in sizes]
        claims.append(Claim(f"{type_} of {unit}", None,
                            lambda key, unit=unit, type_=type_: key[0] is not None and key[0][0] == type_
                            and last(key[2]) == unit and last(key[4]) == NOT_IDENTIFIED,
                            [Cell(lambda key: True, *spans)]))
    return claims


def listed_bounds(model, tables, exempt):
    """A listed process holds no more than the kernel reports of it. Memory that
    cannot be told apart from other unlisted memory is not told to be where it
    is, only that no listed process gains it.

    What is resident bounds both accountings: a process's fair bytes are shares
    of pages that it maps, and it represents none but such pages, each of which
    counts whole in its resident size. So for swap and what it refers to."""
    for pid, process in model["processes"].items():
        if int(pid) in exempt:
            continue
        for table, keep, bound in (
                ("Measured", lambda key: is_anonymous(key) or is_huge(key), process["rss_bytes"]),
                (SWAP_PROCESSES, lambda key: True, process["swap_ref_bytes"])):
            rows = [value for key, value in tables.get(table, {}).items()
                    if pid_of(key) == int(pid) and keep(key)]
            found = [sum(value[i] for value in rows) for i in range(2)]
            assert max(found) <= bound + LISTED, (process["program"], pid, table, found, bound)
    print(f"ok no listed process holds more than it reports, of {len(model['processes'])}")


def outside_claims(model, tables, inner, facts):
    """In a container, the files of processes outside are named, and nothing
    else of theirs can be told from the rest of what is outside."""
    claims = told_claims(inner) + unlisted_file_claims(facts, "<cgroup ID missing>")
    inside = {pid for one in inner.values() for pid in one["pids"]}
    for table, type_, keep in (("Measured", [cm.ANONYMOUS], is_anonymous),
                               ("Measured", HUGE_POOL, is_huge),
                               (SWAP_PROCESSES, SWAP, lambda key: True)):
        held = [whole(expectations({name: one}, table, of_type(type_))) for name, one in facts.items()]
        least = [[sum(each[account][0] for each in held if each), float("inf")] for account in ACCOUNTS]
        assert least[0][0], type_
        # The table of swap by process has no services.
        claims.append(Claim(f"{type_[-1]} of unlisted processes", table,
                            lambda key, keep=keep: keep(key) and last(key[3]) in ("<unknown>", "<none>")
                            and (key[2] is None or last(key[2]) in UNLISTED),
                            [Cell(lambda key: True, *least)]))
    held = [whole(expectations({name: one}, SWAP_PROCESSES)) for name, one in facts.items()]
    least = [[sum(each[account][0] for each in held if each), float("inf")] for account in ACCOUNTS]
    claims.append(Claim("swap of unlisted services", SWAP_PLACES, lambda key: last(key[2]) in UNLISTED,
                        [Cell(lambda key: True, *least)]))
    claims.append(Claim("free memory", "Measured",
                        lambda key: key[0] == ("Free", "Buddy allocator"),
                        [Cell(lambda key: last(key[2]) == "<cgroup ID missing>")]))
    # Pages stay charged to the cgroup where they were first used after a
    # process moves. Summing all listed services and processes keeps the bound
    # independent of moves while excluding the file pages of either service.
    anonymous = inner["inner"]["anonymous"]
    processes = model["processes"]
    missing = [pid for pid in processes if pid not in anonymous]
    assert len(missing) == 1 and processes[missing[0]]["program"] == "ncmu", missing
    bound = sum(anonymous[pid] for pid in processes if pid in anonymous)
    bound += processes[missing[0]]["rss_bytes"]
    found = [0, 0]
    for key, sizes in tables["Measured"].items():
        if (is_anonymous(key) or is_huge(key)) and last(key[2]) not in UNLISTED:
            for account in range(2):
                found[account] += sizes[account]
    assert max(found) <= bound + LISTED, ("Measured", found, bound)
    print(f"ok listed services hold {found}, bound {bound}, slack {bound + LISTED - max(found)}")

    swap = defaultdict(lambda: [0, 0])
    for key, sizes in tables.get(SWAP_PLACES, {}).items():
        unit = last(key[2])
        if unit not in UNLISTED:
            for account in range(2):
                swap[unit][account] += sizes[account]
    for unit, sizes in swap.items():
        assert max(sizes) <= LISTED, (SWAP_PLACES, unit, sizes, 0)
    listed_bounds(model, tables, inside)
    return claims


def fixtures(condition, model_path, arguments):
    split = arguments.index("--") if "--" in arguments else len(arguments)
    facts, outer = read_facts(arguments[:split]), read_facts(arguments[split + 1:])
    model = cm.read(model_path)
    tables = cm.tables(model, False)
    listed = {int(pid) for pid in model["processes"]}
    unlisted = {"no-processes": facts, "limited-unlisted": facts, "outside": outer}.get(condition, {})
    held = {pid for one in unlisted.values() for pid in one["pids"]}
    assert not held & listed, ("Processes that cannot be seen are listed", held & listed)
    if condition == "told":
        claims = told_claims(facts)
    elif condition == "told-files":
        claims = file_claims(facts)
    elif condition == "untold":
        claims = told_claims(facts, untold=True)
    elif condition == "unnamed":
        claims = unnamed_claims(facts)
    elif condition == "no-processes":
        claims = no_processes_claims(facts)
        listed_bounds(model, tables, set())
    elif condition == "limited":
        claims = limited_claims(facts, True)
    elif condition == "limited-unlisted":
        claims = limited_claims(facts, False)
        listed_bounds(model, tables, set())
    else:
        assert condition == "outside" and outer, condition
        claims = outside_claims(model, tables, facts, outer)
    if condition.startswith("limited"):
        files = {key[4][-1] for rows in tables.values() for key in rows if key[4] is not None}
        assert files <= {"<none>", NOT_IDENTIFIED}, files
    judge(tables, claims)


def states(model_path, sentence, rows):
    provenance = cm.read(model_path)["provenance"]
    assert sentence in provenance, (sentence, provenance)
    print(f"ok {sentence!r} is in the provenance")
    notes_end(model_path, sentence, rows)


def notes_end(model_path, sentence, rows):
    model = cm.read(model_path)
    notes = {(key[0], key[2]): note for key, note in cm.annotations(model).items()
             if key[1] == "notes"}
    for row in rows:
        hierarchy, _, path = row.partition(":")
        note = notes.get((hierarchy, tuple(path.split("|"))))
        assert note is not None and note.endswith(sentence), (row, note, notes)
    for row in rows:
        print(f"ok {row} says: {sentence}")


def unsaid(model_path, sentences):
    model = cm.read(model_path)
    said = [*model["provenance"],
            *(note for key, note in cm.annotations(model).items() if key[1] == "notes")]
    for sentence in sentences:
        found = [text for text in said if sentence in text]
        assert not found, (sentence, found)
        print(f"ok not said: {sentence}")


def bare_name(name):
    """A file's name without the device and inode that may follow it."""
    return re.sub(r" \[\d+:\d+\]$", "", name)


def lacks(model_path, rows):
    model = cm.read(model_path)
    trees = {tree["id"]: tree for dimension in model["dimensions"] for tree in dimension["hierarchies"]}
    for row in rows:
        hierarchy, _, name = row.partition(":")
        paths = [path for path, _ in cm.hierarchy_paths(trees[hierarchy]).items()]
        assert paths, hierarchy
        found = [path for path in paths if path and bare_name(path[-1]) == name]
        assert not found, (row, found)
    print(f"ok no {list(rows)}")


def holds(rows, size, what):
    found = [sum(value[i] for value in rows.values()) for i in range(2)]
    assert min(found) >= size, (what, found, size, rows)
    print(f"ok {what}: {found}, at least {size}")


def own_note(model_path):
    model = cm.read(model_path)
    noted = [key[2][-1] for key, note in cm.annotations(model).items()
             if key[:2] == ("process", "notes") and note.startswith("ncmu used up to ")]
    assert len(noted) == 1 and re.fullmatch(r"ncmu[\w-]* \(\d+\)", noted[0]), noted
    print(f"ok ncmu's own note is on {noted[0]}")


def judge_screens(scans, title, footer, sentences, never=()):
    """Each sentence is on a screen of the scan, and then in the title row or the
    footer. No screen matches any of `never`; then one has to show a phase after
    that of the services, whose line is complete by then."""
    for sentence in sentences:
        assert any(sentence in line for screen in scans for line in screen), \
            ("The scan screen did not say", sentence)
        assert sentence in title or sentence in footer, (sentence, title, footer)
    for pattern in never:
        found = [line for screen in [*scans, [title, footer]] for line in screen
                 if re.search(pattern, line)]
        assert not found, (pattern, found)
    if never:
        later = re.compile("▸ (Memory pages|Cached files|Kernel objects|Arrange)")
        assert any(later.search(line) for screen in scans for line in screen), \
            "No screen was seen after the services were read"


def by_type(model_path):
    files = {key[4] for key in cm.tables(cm.read(model_path), False)["Slab, factor 2"]}
    assert files == {("<none>",)}, files
    print("ok no object cache is divided among folders")


def one_unit(model_path):
    tables = cm.tables(cm.read(model_path), False)
    units = defaultdict(int)
    for rows in tables.values():
        for key, (fair, _) in rows.items():
            if key[2] is not None:
                units[tuple(key[2])] += fair
    assert set(units) == {(UNTOLD,)}, units
    print(f"ok {units[(UNTOLD,)]:,} bytes, all under {UNTOLD}")


def rows(arguments):
    same_guest = arguments[0] == "--same-guest"
    model_path, *facts_paths = arguments[same_guest:]
    facts = read_facts(facts_paths)
    owners = {pid: name for name, one in facts.items() for pid in one["pids"]}
    result = defaultdict(lambda: [0, 0])
    for table, entries in cm.tables(cm.read(model_path), False).items():
        for key, sizes in entries.items():
            type_, location, unit, process, file, state = key
            owner = owners.get(pid_of(key))
            # systemd names files and cgroup folders after the fixtures' services.
            fixture_file = file is not None and file[-1].startswith("fix-") \
                and ".service" not in file[-1]
            # Other memory of a fixture's process is its interpreter's.
            anonymous = owner is not None and \
                (table == "Logical swap, factor 1" or type_[:1] == (cm.ANONYMOUS,))
            if not (fixture_file or anonymous):
                continue
            who = owner or process and process[-1]
            if same_guest:
                who = [unit, who, pid_of(key)]
            total = result[json.dumps([table, type_, location, who, file, state])]
            total[0] += sizes[0]
            total[1] += sizes[1]
    print(json.dumps(result))


def named(key, name):
    _, _, _, who, file, _ = json.loads(key)
    return name in ((who[1],) if isinstance(who, list) else (who,)) \
        or name in map(bare_name, file or ())


def same(first, second, tolerance, *names):
    a, b = (json.loads(Path(path).read_text()) for path in (first, second))
    for name in names:
        for side in (a, b):
            assert any(named(key, name) and min(sizes) > 0 for key, sizes in side.items()), \
                f"No rows of {name}"
    failed = []
    for key in sorted(set(a) | set(b)):
        one, other = a.get(key, [0, 0]), b.get(key, [0, 0])
        allowed = int(tolerance) if cm.ANONYMOUS in json.loads(key)[1] else 0
        if any(abs(one[i] - other[i]) > allowed for i in range(2)):
            failed.append((key, one, other))
    print(f"{len(a)} and {len(b)} rows of the fixtures")
    for row in failed:
        print("FAILED (row, first, second):", row)
    tables = {json.loads(key)[0] for key in a}
    assert not failed and names, f"{len(failed)} rows differ"
    for table in sorted(tables):
        sizes = [sum(value[i] for key, value in a.items() if json.loads(key)[0] == table)
                 for i in range(2)]
        print(f"ok {table}: {sizes} bytes in the same rows of {', '.join(names)}")


def folder(model_path, name, count):
    entries = cm.tables(cm.read(model_path), False)["Slab, factor 2"]
    # No dentry or inode is smaller.
    for cache, size in (("dentry", 128), ("inode_cache", 500)):
        holds({key: value for key, value in entries.items()
               if key[0][-1].endswith(cache) and key[4][-1] == name},
              int(count) * size, f"{cache} of {name}")


def compare(reference_path, native_path, refs_path, facts_paths):
    facts = read_facts(facts_paths)
    pids = {pid for one in facts.values() for pid in one["pids"]}
    models = cm.read(reference_path), cm.read(native_path)
    sides = cm.tables(models[0], True), cm.tables(models[1], False)
    bounds, huge, _, _, _ = cm.references(refs_path)
    # build-model.py cannot be asked about hugetlb pages in a guest this small.
    assert not huge, "Compare without mapped huge pages"
    # The services that hold the fixtures' swap and unmapped tmpfs memory.
    swapping = {"fix-swapped.service", "fix-swapfork.service"}
    unmapped = "fix-unmapped.service"

    def owned(table, key):
        type_, unit, process, file = key[0], key[2], key[3], key[4]
        # The reference divides no object cache among folders, which include
        # those of the services' cgroups.
        if table == "Slab, factor 2":
            return False
        if table == "Logical swap, factor 2":
            return unit[-1] in swapping
        if file is not None and file[-1].startswith("fix-"):
            return True
        if table == "Measured" and type_[:1] == cm.SHMEM and unit[-1] == unmapped \
                and process[-1] == "<none>":
            return True
        return pid_of(key) in pids and (
            table == "Logical swap, factor 1" or type_[:1] == (cm.ANONYMOUS,))

    # The scan also knows where in its filesystem a file is, and the name of one
    # that nothing maps; build-model.py knows only the names of mappings.
    def plain(key):
        file = key[4]
        if file is None:
            return key
        nameless = key[3] is not None and key[3][-1] == "<none>"
        fixture = file[-1].startswith("fix-")
        # The unmapped fixture's service also holds its own facts file.
        if nameless and (fixture or key[2][-1] == unmapped and key[0][:1] == cm.SHMEM):
            return (*key[:4], cm.UNIDENTIFIED, *key[5:])
        return (*key[:4], file[-1:], *key[5:]) if fixture else key

    def summed(rows):
        result = defaultdict(lambda: [0, 0])
        for key, sizes in rows.items():
            result[plain(key)] = [result[plain(key)][i] + sizes[i] for i in range(2)]
        return dict(result)

    sides = tuple({table: summed(rows) for table, rows in side.items()} for side in sides)
    bounds = {(table, plain(key)): bound for (table, key), bound in bounds.items()}
    failed = []
    judged = defaultdict(int)
    for table in sorted(set(sides[0]) | set(sides[1])):
        rows = [side.get(table, {}) for side in sides]
        for key in set(rows[0]) | set(rows[1]):
            if not owned(table, key):
                continue
            old, new = (side.get(key, [0, 0]) for side in rows)
            judged[table] += 1
            if old[1] != new[1] or abs(old[0] - new[0]) > bounds.get((table, key), 0):
                failed.append((table, key, old, new))
    print("rows of the fixtures compared:", dict(judged))
    charged = {key[2][-1] for key in sides[1].get("Logical swap, factor 2", {})}
    assert swapping <= charged, f"Swap by service lacks {swapping - charged}"
    assert any(key[0][:1] == cm.SHMEM and key[2][-1] == unmapped and key[3][-1] == "<none>"
               for key in sides[1]["Measured"]), "No unmapped tmpfs row"
    for row in failed:
        print("FAILED fixture row (table, key, reference, native):", row)

    def sums(model, side):
        result = defaultdict(lambda: [0, 0])
        for source, sizes in cm.block_totals(model).items():
            result["block", source] = sizes
        for key, sizes in side["Measured"].items():
            name = key[0][0]
            if name == "Unexplained" or key[0][:2] == cm.HUGE_POOL:
                name = "Unexplained and Huge page pool"
            result["type", name] = [result["type", name][i] + sizes[i] for i in range(2)]
        return result

    old, new = sums(models[0], sides[0]), sums(models[1], sides[1])
    whole = [[sum(block["totals"][i] for block in model["blocks"]) for i in range(2)] for model in models]
    print(f"grand totals: reference {whole[0]}, native {whole[1]}")
    if whole[0] != whole[1]:
        failed.append("grand totals")
    for name in sorted(set(old) | set(new)):
        difference = [new.get(name, [0, 0])[i] - old.get(name, [0, 0])[i] for i in range(2)]
        good = all(abs(value) <= TOLERANCE for value in difference)
        print(f"{'ok' if good else 'FAILED'} {name}: native minus reference "
              f"{difference[0] / MIB:+.1f} MiB fair, {difference[1] / MIB:+.1f} MiB represented")
        if not good:
            failed.append(name)
    assert not failed, f"{len(failed)} differences beyond what is allowed"


def dumps(first, second, facts_paths):
    """Entries are compared without whether a page of a file is mapped only
    here: that says what other processes, the dumping one among them, have
    mapped at the moment of reading."""
    def read_dump(path):
        """The lines, and each process's words by address."""
        result, words = [], defaultdict(dict)
        for line in Path(path).read_text().splitlines():
            fields = line.split(" ", 2)
            if len(fields) == 2:
                word = int(fields[1], 16)
                if word >> 61 & 1:
                    word &= ~(1 << 56)
                line = f"{fields[0]} {word:x}"
                words[pid][int(fields[0], 16)] = word
            else:
                pid = int(fields[0])
            result.append(line)
        return result, words

    (a, words), (b, _) = read_dump(first), read_dump(second)
    different = [pair for pair in zip(a, b) if pair[0] != pair[1]]
    print(f"{len(a)} and {len(b)} lines, {len(different)} differ", *different[:20], sep="\n")
    assert a == b

    present = lambda word: word >> 63 & 1
    swapped = lambda word: word >> 62 & 1 and not present(word) and word & 31 < 23
    # PM_GUARD_REGION, or before it was told apart, a marker's swap type.
    guard = lambda word: word >> 58 & 1 or (word >> 62 & 1 and word & 31 == 31)
    for name, facts in read_facts(facts_paths).items():
        for expected in facts["entries"]:
            found = [word for address, word in words[expected["pid"]].items()
                     if expected["start"] <= address < expected["end"]]
            for kind, count in expected["counts"].items():
                if kind == "zero":
                    # One frame, mapped everywhere.
                    matching = [word for word in found if present(word)]
                    assert len({word & (1 << 55) - 1 for word in matching}) == 1, name
                else:
                    test = dict(present=present, swapped=swapped, guard=guard)[kind]
                    matching = [word for word in found if test(word)]
                print(f"{name}: {len(matching)} {kind} entries of {count}")
                assert len(matching) == count, (name, kind, len(matching), count)


def share(model_path, unit, program, least):
    model = cm.read(model_path)
    for pid, process in model["processes"].items():
        if process["program"] == program:
            print(f"{program} ({pid}) measured at {process['rss_bytes']:,} bytes resident")
    rows = cm.tables(model, False)["Measured"]
    anonymous = {key: sizes for key, sizes in rows.items()
                 if key[0][0] == cm.ANONYMOUS and key[2][-1] == unit}
    for account, name in enumerate(("fair", "represented")):
        whole = sum(sizes[account] for sizes in anonymous.values())
        own = sum(sizes[account] for key, sizes in anonymous.items()
                  if key[3][-1].startswith(program + " ("))
        print(f"{program} owns {own:,} of {whole:,} {name} bytes of anonymous memory in {unit}: "
              f"{own / whole:.1%}")
        assert own >= float(least) * whole


def calls(lines):
    """(thread, first line, last line, name, arguments, result) of each call of
    a trace of several threads, in the order the calls began."""
    result, open_ = [], {}
    for number, line in enumerate(lines):
        thread, rest = line.split(None, 1)
        resumed = re.match(r"<\.\.\. (\w+) resumed>(.*)", rest)
        if resumed:
            call = open_.pop(thread)
            assert call[3] == resumed[1], line
            call[2], call[4] = number, call[4] + resumed[2]
        elif call_ := re.match(r"(\w+)\((.*)", rest):
            call = [thread, number, number, call_[1], call_[2], None]
            result.append(call)
            if call[4].endswith("<unfinished ...>"):
                call[4] = call[4].removesuffix("<unfinished ...>")
                open_[thread] = call
                continue
        else:
            assert rest.startswith(("+++ ", "--- ")), line
            continue
        returned = re.search(r"\) += (-?\d+|\?)[^\"]*$", call[4])
        assert returned, line
        call[5] = None if returned[1] == "?" else int(returned[1])
    return result


def kernel_memory_flags(call):
    """The flags of an open call of /proc/kcore, else None. `call` starts at its
    arguments. strace puts the paths of descriptors on the lines too, so what is
    matched has its place among them."""
    found = re.match(r'(?:\w+(?:<[^<>]*>)?, )?"/proc/kcore", ([\w|]+)', call)
    return found and found[1]


def check_readers(traced, workers):
    """No descriptor of kernel memory is read by more than one thread at a time,
    and each worker's has its reads. A worker is through with a job when it says
    so on the descriptor that its completions are counted on."""
    opened, events, readers = {}, set(), set()
    # The open calls of kernel memory, by the line, and the jobs that read them.
    job, jobs = {}, []
    # The reads of the coordinator, which no job may run beside.
    alone = []
    coordinator = None
    for thread, first, last, name, arguments, result in traced:
        if name == "eventfd2":
            events.add(result)
        elif name == "openat" and kernel_memory_flags(arguments):
            coordinator = coordinator or thread
            assert thread == coordinator, "Kernel memory opened by a worker"
            opened[result] = first
        elif name == "close":
            opened.pop(int(re.match(r"\d+", arguments)[0]), None)
        elif name in ("pread64", "read", "readv", "preadv", "preadv2"):
            descriptor = int(re.match(r"\d+", arguments)[0])
            if descriptor in opened and thread == coordinator:
                alone.append((opened[descriptor], first, last))
            elif descriptor in opened:
                reading = job.setdefault(thread, {})
                span = reading.setdefault(opened[descriptor], [first, last])
                span[1] = last
        elif name == "write" and int(re.match(r"\d+", arguments)[0]) in events:
            if thread in job:
                jobs.append((thread, job.pop(thread)))
    jobs += job.items()
    assert jobs, "No worker read kernel memory"
    for thread, reading in jobs:
        assert len(reading) == 1, ("One job read several descriptors", thread, reading)
        readers |= set(reading)
    assert len(readers) == workers, ("Descriptors that workers read", readers)
    for number, (thread, reading) in enumerate(jobs):
        for other, more in jobs[number + 1:]:
            for descriptor in reading.keys() & more.keys():
                (first, last), (from_, to) = reading[descriptor], more[descriptor]
                assert thread == other or last < from_ or to < first, \
                    ("Two workers read one descriptor at once", thread, other, descriptor)
    for descriptor, first, last in alone:
        for thread, reading in jobs:
            if descriptor in reading:
                from_, to = reading[descriptor]
                assert last < from_ or to < first, \
                    ("The coordinator read a descriptor a worker was reading", thread, descriptor)
    print(f"{len(jobs)} jobs of {len({thread for thread, _ in jobs})} workers read "
          f"{len(readers)} descriptors of kernel memory, none of them at once")


OPEN = {"open", "openat", "openat2", "creat", "open_by_handle_at"}
HARMLESS = set("""
access arch_prctl brk clock_getres clock_gettime clock_nanosleep close close_range
epoll_create1 epoll_ctl epoll_pwait epoll_wait eventfd eventfd2 faccessat faccessat2
exit exit_group fstat fstatfs futex_waitv getcpu getcwd getdents getdents64
getegid geteuid getgid getgroups getpid getppid getrandom getresgid getresuid getrusage gettid getuid
lseek lstat mincore mremap munmap nanosleep newfstatat
pipe pipe2 poll ppoll pread64 preadv preadv2 pselect6 read readlink readlinkat readv
restart_syscall rseq rt_sigaction rt_sigpending rt_sigprocmask rt_sigreturn rt_sigsuspend
sched_getaffinity sched_getattr sched_yield select set_robust_list set_tid_address
sigaltstack stat statfs statx sysinfo timerfd_create timerfd_gettime times uname
""".split())
WRITES = {"write", "writev", "pwrite64", "pwritev", "pwritev2"}
TTY = re.compile(r"/dev/(?:tty(?:S\d+)?|pts/\d+)")
PROCESS = re.compile(r"/proc/(?:\d+|self|thread-self)(?:/|$)")
PROCESS_READ = re.compile(r"/proc/(?:\d+|self|thread-self)"
                          r"(?:/(?:stat|status|comm|cmdline|cgroup|maps|smaps_rollup|pagemap|mountinfo))?")
PROC_READ = set("""
/proc/meminfo /proc/zoneinfo /proc/iomem /proc/slabinfo /proc/vmallocinfo /proc/swaps
/proc/kpageflags /proc/kpagecount /proc/kpagecgroup /proc/kallsyms /proc/kcore
/proc/sys/fs/inode-nr /proc/sys/fs/dentry-state
""".split())

SYS_READ = {
    "/sys/devices/system/cpu/online",
    "/sys/kernel/btf/vmlinux", "/sys/kernel/btf/btrfs",
}
CGROUP_COUNTERS = {"memory.stat", "memory.current", "memory.swap.current", "memory.zswap.current"}


def allowed_read_path(path, directory=False):
    if path.startswith("//"):
        path = "/" + path.lstrip("/")
    if path == "/sys" or path.startswith("/sys/"):
        if path in SYS_READ:
            return True
        tree = "/sys/fs/cgroup"
        return (path == tree and directory or path.startswith(tree + "/")
                and (directory or Path(path).name in CGROUP_COUNTERS))
    if path.startswith("/proc/"):
        return path in PROC_READ or PROCESS_READ.fullmatch(path) is not None
    if path == "/dev" or path.startswith("/dev/"):
        return path == "/dev/null" or TTY.fullmatch(path) is not None
    return True


def trace_safety(lines, output=None, diagnostics=None, *, read_workers=None, rescan_line=None):
    """Check all attempted mutations, including ones the kernel refused."""
    traced = calls(lines)
    threads = {call[0] for call in traced}
    scans = [0] if rescan_line is None else [0, 0]
    outputs = stderr_writes = 0
    for _, first, _, name, arguments, result in traced:
        line = lines[first]
        if name in HARMLESS:
            continue
        if name in {"kill", "tkill", "tgkill"}:
            targets = arguments.split(", ")[:2 if name == "tgkill" else 1]
            assert all(target in threads for target in targets), line
        elif name == "execve":
            assert first == 0, line
        elif name in {"clone", "clone3"}:
            assert re.search(r"\bCLONE_THREAD\b", arguments), line
        elif name in {"prlimit64", "getpriority", "setpriority", "ioprio_get", "ioprio_set"}:
            prefix = {"prlimit64": "", "ioprio_get": "IOPRIO_WHO_PROCESS, ",
                      "ioprio_set": "IOPRIO_WHO_PROCESS, "}.get(name, "PRIO_PROCESS, ")
            target = re.match(rf"{prefix}(?:0|{'|'.join(threads)})(?:, |$)", arguments)
            assert target, line
            value = re.split(r"\)\s+=\s+", arguments[target.end():], maxsplit=1)[0].strip()
            if name == "setpriority":
                assert value == "19", line
            elif name == "ioprio_set":
                assert value in {
                    "IOPRIO_PRIO_VALUE(IOPRIO_CLASS_IDLE, 0)", "0x6000", "24576",
                }, line
        elif name == "dup":
            assert "</proc/kcore>" not in arguments, line
        elif name == "fcntl":
            command = re.match(r"\d+(?:<[^<>]*>)?, (F_\w+)\b", arguments)
            assert command and command[1] in ("F_GETFD", "F_GETFL", "F_SETFD", "F_SETFL",
                                               "F_DUPFD_CLOEXEC"), line
            if command[1] == "F_DUPFD_CLOEXEC":
                assert "</proc/kcore>" not in command[0], line
            if command[1] == "F_SETFL":
                assert not re.search(r"\b(?:O_ASYNC|FASYNC)\b", arguments), line
        elif name == "futex":
            operation = arguments.split(", ", 2)[1]
            # Waiting affects the caller. Waking or changing a futex must stay
            # within the process even if the address is a shared mapping.
            assert re.fullmatch(r"FUTEX_(?:WAIT(?:_BITSET)?(?:_PRIVATE)?(?:\|FUTEX_CLOCK_REALTIME)?"
                                r"|WAKE(?:_BITSET)?_PRIVATE)", operation), line
        elif name == "timerfd_settime":
            assert re.match(r"\d+<anon_inode:\[timerfd\]>,", arguments), line
        elif name == "madvise":
            assert re.search(r", MADV_DONTNEED(?:\s*\)|\s*$)", arguments), line
        elif name == "mprotect":
            # A shared file mapping can gain write access only if its descriptor
            # was opened for writing, which is limited to the terminal or output.
            continue
        elif name == "mmap":
            assert not ("PROT_WRITE" in arguments and "MAP_SHARED" in arguments
                        and "MAP_ANONYMOUS" not in arguments), line
        elif name in OPEN:
            paths = re.findall(r'"([^"]*)"', arguments)
            flags = re.sub(r'"(?:\\.|[^"\\])*"|<[^<>]*>', "", arguments)
            directory_open = re.search(r"\bO_DIRECTORY\b", flags) is not None
            if paths:
                path = Path(paths[0])
                if not path.is_absolute() and (directory := re.match(r"(?:AT_FDCWD|\d+)<(/[^<>]*)>,", arguments)):
                    path = Path(directory[1]) / path
                assert path.is_absolute() or path.name != "pagetypeinfo", line
                assert allowed_read_path(os.path.normpath(path), directory_open), line
            returned = re.search(r"\) += \d+<([^<>]+)>$", arguments)
            if returned:
                assert allowed_read_path(returned[1], directory_open), line
            writable = name == "creat" or re.search(
                r"\bO_(?:WRONLY|RDWR|CREAT|TRUNC|TMPFILE|APPEND)\b", flags)
            if writable:
                assert name != "open_by_handle_at", line
                assert paths, line
                requested = os.path.normpath(path)
                assert requested == output or TTY.fullmatch(requested), line
                if result is not None and result >= 0:
                    assert returned, line
                    actual = returned[1]
                    assert actual == requested or (requested == "/dev/tty" and
                                                     TTY.fullmatch(actual)), line
                    outputs += requested == output
        elif name in WRITES or name == "ioctl":
            descriptor = re.match(r"(\d+)<([^<>]+)>", arguments)
            path = descriptor[2] if descriptor else ""
            if name in WRITES:
                assert (path in (output, diagnostics) or TTY.fullmatch(path)
                        or path.startswith(("pipe:[", "anon_inode:[eventfd]"))), line
                stderr_writes += descriptor is not None and descriptor[1] == "2"
            else:
                request = re.match(r"\d+(?:<[^<>]*>)?, (\w+)", arguments)
                assert request, line
                if request[1] == "PAGEMAP_SCAN":
                    assert PROCESS.match(path) and path.endswith("/pagemap"), line
                    scans[rescan_line is not None and first >= rescan_line] += 1
                else:
                    assert not PROCESS.match(path), line
                    if request[1] in ("TCSETS", "TCSETSW", "TCSETSF"):
                        assert TTY.fullmatch(path), line
                    else:
                        assert request[1] in ("TCGETS", "TIOCGWINSZ", "FIOCLEX", "FIONCLEX"), line
        else:
            raise AssertionError(line)
    assert outputs == (1 if output is not None else 0), outputs
    if output is not None:
        assert stderr_writes, "No diagnostic write to stderr"
    assert all(scans), f"No PAGEMAP_SCAN in at least one scan: {scans}"
    print(f"{len(traced)} calls traced, PAGEMAP_SCAN by scan: {scans}")
    if read_workers is not None:
        check_readers(traced, read_workers)
        descriptors = [flags for _, _, _, name, args, _ in traced
                       if name == "openat" and (flags := kernel_memory_flags(args))]
        assert descriptors == ["O_RDONLY|O_CLOEXEC"] * (1 + read_workers), descriptors


def trace(path, output=None, diagnostics=None, readers=False, rescan_offset=None):
    raw = Path(path).read_bytes()
    lines = raw.decode().splitlines()
    rescan_line = None
    if rescan_offset is not None:
        assert 0 < rescan_offset < len(raw), (rescan_offset, len(raw))
        rescan_line = raw.count(b"\n", 0, rescan_offset)
    workers = max(1, min(4, os.sysconf("SC_NPROCESSORS_ONLN") // 2)) if readers else None
    trace_safety(lines, output, diagnostics, read_workers=workers, rescan_line=rescan_line)


def main():
    command, *arguments = sys.argv[1:]
    if command == "totals":
        totals(arguments)
    elif command == "scan-log":
        scan_log(*arguments)
    elif command == "folders":
        folders(arguments)
    elif command == "fixtures":
        fixtures(arguments[0], arguments[1], arguments[2:])
    elif command == "states":
        states(arguments[0], arguments[1], arguments[2:])
    elif command == "notes":
        notes_end(arguments[0], arguments[1], arguments[2:])
    elif command == "by-type":
        by_type(*arguments)
    elif command == "unsaid":
        unsaid(arguments[0], arguments[1:])
    elif command == "folder":
        folder(*arguments)
    elif command == "own-note":
        own_note(*arguments)
    elif command == "lacks":
        lacks(arguments[0], arguments[1:])
    elif command == "one-unit":
        one_unit(*arguments)
    elif command == "rows":
        rows(arguments)
    elif command == "same":
        same(*arguments)
    elif command == "compare":
        compare(*arguments[:3], arguments[3:])
    elif command == "dumps":
        dumps(*arguments[:2], arguments[2:])
    elif command == "share":
        share(*arguments)
    else:
        assert command == "trace", command
        parser = argparse.ArgumentParser(prog="check.py trace")
        parser.add_argument("path")
        parser.add_argument("output", nargs="?")
        parser.add_argument("diagnostics", nargs="?")
        parser.add_argument("--readers", action="store_true")
        parser.add_argument("--rescan-offset", type=int)
        trace(**vars(parser.parse_args(arguments)))


if __name__ == "__main__":
    main()
