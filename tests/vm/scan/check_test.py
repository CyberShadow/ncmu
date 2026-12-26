#!/usr/bin/env python3
"""The checks of the VM tests fail on a model or a screen that is wrong.

usage: check_test.py

Each condition of `check.py fixtures` gets an invented model that it accepts.
Then the bytes of every row are moved, in one accounting at a time, to another
service, process or file, which it has to refuse; and each kind of text that
`limitation` requires is taken away in turn."""

import contextlib
import gzip
import io
import json
from pathlib import Path
import shlex
import sys
import tempfile
from types import SimpleNamespace

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE / "guest"))

import check
import churn
import identity
import interactive
import fixtures

MIB = 1024 * 1024
ANONYMOUS = (*fixtures.ANONYMOUS, "heap")
FILE_DATA, SHMEM = tuple(fixtures.FILE_DATA), tuple(fixtures.SHMEM)
HUGE, SWAP, FREE = tuple(fixtures.HUGE_POOL), tuple(fixtures.SWAP), ("Free", "Buddy allocator")
UNTOLD, MISSING = check.UNTOLD, "<cgroup ID missing>"
COLUMNS = dict(zip(("type", "location", "unit", "process", "file", "state"), range(6)))
# The dimensions of each table.
TABLES = {"Measured": tuple(COLUMNS),
          check.SWAP_PROCESSES: ("type", "process", "file", "state"),
          check.SWAP_PLACES: ("location", "unit")}

PIDS = {"private": 11, "files": 12, "unmapped": 13, "swapped": 14, "hugeanon": 15, "inner": 16}
NCMU, OTHER = 30, 99
INNER_ANONYMOUS, SHELL_ANONYMOUS = 32 * MIB, 16 * MIB


def facts():
    """What the fixtures say, as they write it."""
    def rows(*arguments, **named):
        return fixtures.rows(*arguments, **named)

    private, files, unmapped, swapped, huge, inner = PIDS.values()
    swap = [32 * MIB, 33 * MIB]
    return {
        "private": [rows(fixtures.ANONYMOUS, fixtures.near(64 * MIB), pid=private,
                         unit="fix-private.service", state="<n/a>")],
        "files": [rows(fixtures.FILE_DATA, 16 * MIB, pid=files, unit="fix-files.service",
                       file="fix-clean", state="clean")],
        "unmapped": [rows(fixtures.SHMEM, 16 * MIB, pid="<none>", unit="fix-unmapped.service",
                          file="fix-unmapped", state="dirty")],
        "swapped": [rows(fixtures.SWAP, 32 * MIB, pid=swapped, table=check.SWAP_PROCESSES,
                         state="<n/a>"),
                    rows(None, 32 * MIB, unit="fix-swapped.service", table=check.SWAP_PLACES,
                         fair=swap, represented=swap)],
        "hugeanon": [rows(fixtures.HUGE_POOL, 32 * MIB, pid=huge, unit="<root>", file="<none>",
                          state="<n/a>")],
        "inner": [rows(fixtures.ANONYMOUS, fixtures.near(32 * MIB), pid=inner, unit="app",
                       state="<n/a>"),
                  rows(fixtures.FILE_DATA, 8 * MIB, pid=inner, unit="app", file="fix-inner",
                       state="clean")],
    }


def process_program(pid):
    return "ncmu" if pid == NCMU else "sh"


def row(type_, size, unit, process="<none>", file="<none>", state="<n/a>"):
    """A row of the measured table. A process is its fixture's name or a PID."""
    process = PIDS.get(process, process)
    if isinstance(process, int):
        process = f"{process_program(process)} ({process})"
    return "Measured", [type_, ("RAM",), unit, process, file, state], [size, size]


def swap_rows(unit, process, size=32 * MIB):
    process = f"sh ({PIDS[process]})" if process in PIDS else process
    return [(check.SWAP_PROCESSES, [SWAP, process, "<none>", "<n/a>"], [size, size]),
            (check.SWAP_PLACES, [("Swap", "On swap device"), unit], [size, size])]


def tree(name, paths):
    """A hierarchy with these paths, and the node of each."""
    nodes = {(): 0}
    parents, names = [-1], [""]
    for path in paths:
        for length in range(1, len(path) + 1):
            if path[:length] not in nodes:
                nodes[path[:length]] = len(names)
                parents.append(nodes[path[:length - 1]])
                names.append(path[length - 1])
    roles = [{"<none>": "outside", "<unknown>": "remainder"}.get(each) if name == "process" else None
             for each in names]
    return dict(id=name, label=name, key="k", direct_label="<direct>", parent=parents, name=names,
                role=roles), nodes


def path_of(value):
    return value if isinstance(value, tuple) else (value,)


def build(rows, listed, provenance=(), notes=()):
    """A model of these rows that lists these PIDs; `notes` are of hierarchy,
    path and text."""
    trees, nodes = {}, {}
    for dimension, column in COLUMNS.items():
        paths = [path_of(values[TABLES[table].index(dimension)]) for table, values, _ in rows
                 if dimension in TABLES[table]]
        if dimension == "process":
            paths += [(f"{process_program(pid)} ({pid})",) for pid in listed]
        paths += [path for hierarchy, path, _ in notes if hierarchy == dimension]
        if dimension == "location":
            paths += [("RAM",), ("Swap",)]
        trees[dimension], nodes[dimension] = tree(dimension, paths)
    for hierarchy, path, text in notes:
        trees[hierarchy].setdefault("notes", {})[str(nodes[hierarchy][path])] = text
    process = trees["process"]
    process["leaf"] = list(range(1, len(process["name"])))
    program = dict(process, id="program")
    program.pop("notes", None)
    blocks = []
    for source, tables in (("Measured", ["Measured"]),
                           ("Logical swap", [check.SWAP_PROCESSES, check.SWAP_PLACES])):
        factors = []
        for table in tables:
            cells = {}
            for name, values, sizes in rows:
                if name != table:
                    continue
                key = tuple(nodes[d][path_of(v)] - (d == "process") for d, v in zip(TABLES[table], values))
                cell = cells.setdefault(key, [0, 0])
                cell[0] += sizes[0]
                cell[1] += sizes[1]
            factors.append(dict(dimensions=list(TABLES[table]),
                                columns=[[key[i] for key in cells] for i in range(len(TABLES[table]))],
                                fair=[sizes[0] for sizes in cells.values()],
                                represented=[sizes[1] for sizes in cells.values()]))
        totals = [sum(factors[0][account]) for account in ("fair", "represented")]
        blocks.append(dict(source=source, totals=totals, factors=factors))
    dimensions = [dict(id=d, label=d, hierarchies=[trees[d]] + ([program] if d == "process" else []))
                  for d in COLUMNS]
    rss = {PIDS["inner"]: 40 * MIB, NCMU: MIB, OTHER: 20 * MIB}
    processes = {str(pid): dict(program=process_program(pid), comm="sh", ppid=1,
                                uid=0, unit="/app" if pid == PIDS["inner"] else "/init",
                                rss_bytes=rss.get(pid, 64 * MIB),
                                swap_ref_bytes=32 * MIB if pid == PIDS["swapped"] else 0)
                 for pid in listed}
    return dict(schema_version=3, captured_at="2026-01-02T03:04:05Z", provenance=list(provenance),
                dimensions=dimensions, blocks=blocks, processes=processes)


def conditions():
    """For each condition: the rows of a model that it accepts, the PIDs listed,
    and the fixtures whose facts it is given."""
    told = [
        row(ANONYMOUS, 64 * MIB, "fix-private.service", "private"),
        row(FILE_DATA, 16 * MIB, "fix-files.service", "files", "fix-clean", "clean"),
        row(SHMEM, 16 * MIB, "fix-unmapped.service", file="fix-unmapped", state="dirty"),
        row(HUGE, 32 * MIB, "<root>", "hugeanon"),
        *swap_rows("fix-swapped.service", "swapped"),
    ]
    held = ["private", "files", "unmapped", "swapped", "hugeanon"]
    listed = [PIDS[name] for name in held] + [NCMU, OTHER]
    yield "told", told, listed, held
    yield "untold", [
        (table, [UNTOLD if (dimension == "unit") else value
                 for dimension, value in zip(TABLES[table], values)], sizes)
        for table, values, sizes in told], listed, held
    yield "unnamed", [*told[:2],
                      row(SHMEM, 16 * MIB, "fix-unmapped.service", file="<not identified>",
                          state="dirty"), *told[3:]], listed, held
    yield "no-processes", [
        row(ANONYMOUS, 64 * MIB, "fix-private.service", "<unknown>"),
        row(FILE_DATA, 16 * MIB, "fix-files.service", "<unknown>", "fix-clean", "clean"),
        told[2],
        row(HUGE, 32 * MIB, "<root>", "<unknown>"),
        *swap_rows("fix-swapped.service", "<unknown>"),
    ], [NCMU, OTHER], held
    view = ["private", "files", "unmapped"]
    cached = [row(FILE_DATA, 16 * MIB, "fix-files.service", file="<not identified>"),
              row(SHMEM, 16 * MIB, "fix-unmapped.service", file="<not identified>")]
    yield "limited", [row(ANONYMOUS, 64 * MIB, "fix-private.service", "private"), *cached], \
        [PIDS[name] for name in view] + [OTHER], view
    yield "limited-unlisted", [row(ANONYMOUS, 64 * MIB, "fix-private.service", "<unknown>"),
                               *cached], [NCMU, OTHER], view
    yield "outside", [
        row(ANONYMOUS, 32 * MIB, "app", "inner"),
        row(FILE_DATA, 8 * MIB, "app", "inner", "fix-inner", "clean"),
        row(ANONYMOUS, 64 * MIB, MISSING, "<unknown>"),
        row(FILE_DATA, 16 * MIB, MISSING, "<unknown>", "fix-clean", "clean"),
        row(SHMEM, 16 * MIB, MISSING, file="fix-unmapped", state="dirty"),
        row(HUGE, 32 * MIB, MISSING, "<unknown>"),
        row(FREE, 100 * MIB, MISSING),
        *swap_rows(MISSING, "<unknown>"),
    ], [PIDS["inner"], NCMU, OTHER], ["inner", "--", *held]


def quietly(function, *arguments):
    with contextlib.redirect_stdout(io.StringIO()):
        function(*arguments)


def refused(function, *arguments):
    try:
        quietly(function, *arguments)
    except AssertionError:
        return True
    return False


class Directory:
    def __init__(self, path):
        self.path = Path(path)
        for name, expect in facts().items():
            fixture = dict(pids=[PIDS[name]], expect=expect)
            if name == "inner":
                fixture["anonymous"] = {str(PIDS["inner"]): INNER_ANONYMOUS,
                                        str(OTHER): SHELL_ANONYMOUS}
            (self.path / f"{name}.json").write_text(json.dumps(fixture))

    def save(self, model):
        path = self.path / "model.json.gz"
        with gzip.open(path, "wt") as stream:
            json.dump(model, stream)
        return str(path)

    def arguments(self, names):
        return [name if name == "--" else str(self.path / f"{name}.json") for name in names]


def moves(rows):
    """Each of the rows with its bytes of one accounting in another service,
    process or file."""
    for index, (table, values, sizes) in enumerate(rows):
        for dimension, decoy in (("unit", "other.service"), ("process", f"sh ({OTHER})"),
                                 ("file", "other-file")):
            if dimension not in TABLES[table]:
                continue
            column = TABLES[table].index(dimension)
            # A limited view's cached files have no process, and no claim is of
            # the process of free memory or the file of swap.
            if dimension == "process" and (values[0] == FREE or table == "Measured"
                                           and values[4] == "<not identified>" and values[3] == "<none>"):
                continue
            if dimension == "file" and table != "Measured" or values[0] == FREE and dimension == "file":
                continue
            for account in (0, 1):
                moved = list(values)
                moved[column] = decoy
                taken, left = [0, 0], list(sizes)
                taken[account], left[account] = sizes[account], 0
                changed = rows[:index] + [(table, values, left), (table, moved, taken)] + rows[index + 1:]
                # The other table of swap has to keep the same total.
                yield f"{table} {values} {dimension} account {account}", changed


def test_moved_process_charges(directory):
    condition, rows, listed, names = next(each for each in conditions() if each[0] == "outside")
    charged = row(ANONYMOUS, SHELL_ANONYMOUS, "init", OTHER)
    model = build([*rows, charged], listed)
    arguments = directory.arguments(names)
    quietly(check.fixtures, condition, directory.save(model), arguments)
    # The shell moved to app, but its pages are still charged to init.
    model["processes"][str(OTHER)]["unit"] = "/app"
    quietly(check.fixtures, condition, directory.save(model), arguments)
    print("ok charges retained by the old service after a process moved")


def test_outside_service_bound(directory):
    condition, rows, listed, names = next(each for each in conditions() if each[0] == "outside")
    rows = [*rows, row(ANONYMOUS, SHELL_ANONYMOUS, "init", OTHER)]
    arguments = directory.arguments(names)
    extra = 16 * MIB
    for type_ in (ANONYMOUS, HUGE):
        table, outside, _ = row(type_, extra, MISSING, "<unknown>")
        _, inside, _ = row(type_, extra, "init", "<unknown>")
        model = build([*rows, (table, outside, [extra, extra])], listed)
        quietly(check.fixtures, condition, directory.save(model), arguments)
        processes = model["processes"]
        bound = INNER_ANONYMOUS + SHELL_ANONYMOUS + processes[str(NCMU)]["rss_bytes"]
        for account in (0, 1):
            left = [extra, extra]
            left[account] = 0
            moved = [0, 0]
            moved[account] = extra
            found = [INNER_ANONYMOUS + SHELL_ANONYMOUS + size for size in moved]
            assert bound + check.LISTED < max(found) <= sum(
                process["rss_bytes"] for process in processes.values()) + check.LISTED
            path = directory.save(build([*rows, (table, outside, left), (table, inside, moved)], listed))
            try:
                quietly(check.fixtures, condition, path, arguments)
            except AssertionError as error:
                assert error.args[0][:3] == ("Measured", found, bound), (type_, account, error)
            else:
                raise AssertionError(("outside memory accepted under init", type_, account))
    print("ok outside anonymous and huge pages refused by the listed service bound")


def test_attribution(directory):
    total = 0
    for condition, rows, listed, names in conditions():
        arguments = directory.arguments(names)
        quietly(check.fixtures, condition, directory.save(build(rows, listed)), arguments)
        for what, changed in moves(rows):
            path = directory.save(build(changed, listed))
            assert refused(check.fixtures, condition, path, arguments), (condition, "accepted", what)
            total += 1
    print(f"ok {total} moves of bytes refused")


def test_listed_bounds(directory):
    """With enough unlisted memory besides the fixtures' for what has to be at
    least there, only the bound on what is listed can catch bytes that left it
    for a listed process or service."""
    background = 128 * MIB
    for condition, rows, listed, names in conditions():
        if condition not in ("no-processes", "limited-unlisted", "outside"):
            continue
        unit = MISSING if condition == "outside" else "other.service"
        arguments = directory.arguments(names)
        unlisted = [row(ANONYMOUS, background, unit, "<unknown>")]
        if condition != "limited-unlisted":
            unlisted += swap_rows(unit, "<unknown>", background)
        # To a listed process, and in a container, where services
        # are listed with their processes, to a listed service.
        gains = [(unit, f"sh ({OTHER})")]
        if condition == "outside":
            gains.append(("init", "<unknown>"))
        for table, values, _ in unlisted:
            for gaining_unit, process in gains:
                if table == check.SWAP_PLACES and process != "<unknown>" and gaining_unit == unit:
                    continue
                if table == check.SWAP_PROCESSES and process == "<unknown>":
                    continue
                moved = list(values)
                for dimension, decoy in (("unit", gaining_unit), ("process", process)):
                    if dimension in TABLES[table]:
                        moved[TABLES[table].index(dimension)] = decoy
                for account in (0, 1):
                    taken = [0, 0]
                    taken[account] = 32 * MIB
                    changed = [(table, values, [-size for size in taken]), (table, moved, taken)]
                    good = directory.save(build(rows + unlisted, listed))
                    quietly(check.fixtures, condition, good, arguments)
                    path = directory.save(build(rows + unlisted + changed, listed))
                    assert refused(check.fixtures, condition, path, arguments), \
                        (condition, "accepted", table, moved, account)
    print("ok bytes gained by what is listed refused")


def test_swap_to_no_process(directory):
    """A slot that no fixture's process holds is not under <none> either."""
    condition, rows, listed, names = next(each for each in conditions() if each[0] == "untold")
    for process, accepted in (("<unknown>", True), ("<none>", False)):
        more = [(table, values, [MIB, MIB]) for table, values, _ in swap_rows(UNTOLD, process)]
        # What is charged is within the range of the fixtures' own.
        path = directory.save(build(rows + more, listed))
        assert refused(check.fixtures, condition, path, directory.arguments(names)) != accepted, process
    print("ok swap under <none> refused")


SAID, EXPLAINED = "Something is not shown: why.", "Only rows say this."
UNSAID = "Something else is not shown."


def test_text(directory):
    """`limitation` fails when any one of the places leaves the sentence out."""
    rows = next(rows for condition, rows, _, _ in conditions() if condition == "told")
    listed = [*PIDS.values(), NCMU]
    good = dict(
        output=f"Memory pages: 0.1 s\n{SAID}\n", provenance=[SAID],
        notes={("unit", ("fix-private.service",)): SAID, ("unit", ("fix-files.service",)): SAID,
               ("file", ("fix-clean",)): EXPLAINED},
        screens=[["Scanning this system", SAID], ["Scanning this system", "▸ Memory pages"]],
        title="ncmu", footer=SAID)
    said = {SAID: ["unit:fix-private.service", "unit:fix-files.service"]}
    explained = {EXPLAINED: ["file:fix-clean"]}

    def scan(seen):
        """Run `limitation` against a program that shows `seen`."""
        path = directory.save(build(rows, listed, seen["provenance"],
                                    [(*key, text) for key, text in seen["notes"].items()]))

        def show(command, timeout=900, node=None):
            if command.startswith("cd /tmp && "):
                return seen["output"]
            arguments = shlex.split(command.split("check.py ", 1)[1])
            name, arguments = arguments[0], arguments[2:]
            if name == "states":
                quietly(check.states, path, arguments[0], arguments[1:])
            elif name == "notes":
                quietly(check.notes_end, path, arguments[0], arguments[1:])
            elif name == "unsaid":
                quietly(check.unsaid, path, arguments)
            else:
                assert name == "totals", name

        def says(sentences, command, node=None, slowed="", never=()):
            check.judge_screens(seen["screens"], seen["title"], seen["footer"], sentences, never)

        helpers = {"REPO": str(HERE.parents[2])}
        exec((HERE / "helpers.py").read_text(), helpers)
        helpers.update(show=show, says=says)
        quietly(lambda: helpers["limitation"]("case", "{}", said, explained, [UNSAID],
                                              [r"\b0 services"]))

    def without(**change):
        return {**good, **change}

    scan(good)
    broken = {
        "the sentence in the output of -o": without(output="Memory pages: 0.1 s\n"),
        "the provenance": without(provenance=[]),
        "a sentence that is not to be said": without(provenance=[SAID, UNSAID]),
        "the scan screen": without(screens=[["Scanning this system", "▸ Memory pages"]]),
        "title and footer": without(footer="ncmu"),
        "a count of no services on the scan screen":
            without(screens=[*good["screens"], ["▸ Memory pages", "System and services 0 services"]]),
        "no screen after the services were read": without(screens=[["Scanning this system", SAID]]),
    }
    for key in good["notes"]:
        broken[f"the note of {key}"] = without(
            notes={other: text for other, text in good["notes"].items() if other != key})
    for what, seen in broken.items():
        assert refused(scan, seen), ("accepted without", what)
    print(f"ok {len(broken)} missing or wrong texts refused")


def test_own_note(directory):
    note = "ncmu used up to 1 MiB while scanning."
    for name, accepted in (("ncmu (30)", True), ("sh (99)", False)):
        rows = [row(ANONYMOUS, MIB, "init", "<unknown>")]
        model = build(rows, [], notes=[("process", (name,), note)])
        # The model lists the process that the note is on.
        pid = name.rsplit("(", 1)[1][:-1]
        model["processes"][pid] = dict(program=name.split()[0], comm="c", ppid=1, uid=0, unit="/",
                                       rss_bytes=0, swap_ref_bytes=0)
        assert refused(check.own_note, directory.save(model)) != accepted, name
    print("ok ncmu's note on another process refused")


def test_trace(directory):
    scan = "12 ioctl(3</proc/4/pagemap>, PAGEMAP_SCAN, {}) = 0"
    save = '12 openat(4</tmp>, "output", O_WRONLY|O_CREAT) = 5</tmp/output>'
    baseline = [scan, save, '12 write(5</tmp/output>, "", 0) = 0',
                '12 write(2<pipe:[20]>, "", 0) = 0',
                '12 write(2</dev/ttyS0>, "", 0) = 0', "12 tgkill(12, 12, 0) = 0"]
    quietly(check.trace_safety, [*baseline,
                                 '12 openat(AT_FDCWD, "/dev/tty", O_RDWR) = 6</dev/pts/2>',
                                 '12 openat(AT_FDCWD, "/sys/devices/system/cpu/online", O_RDONLY) = 7',
                                 '12 openat(AT_FDCWD, "/sys/fs/cgroup/session", O_RDONLY|O_DIRECTORY) = 8',
                                 '12 openat(8</sys/fs/cgroup/session>, "memory.stat", O_RDONLY) = 9',
                                 '12 setpriority(PRIO_PROCESS, 0, 19)  = 0',
                                 '12 setpriority(PRIO_PROCESS, 0, 19 <unfinished ...>',
                                 '12 <... setpriority resumed>) = 0',
                                 '12 ioprio_set(IOPRIO_WHO_PROCESS, 0, IOPRIO_PRIO_VALUE(IOPRIO_CLASS_IDLE, 0)) = 0',
                                 '12 madvise(0x1000, 4096, MADV_DONTNEED) = 0',
                                 '12 madvise(0x1000, 4096, MADV_DONTNEED <unfinished ...>',
                                 '12 <... madvise resumed>) = 0'], "/tmp/output")
    for requested, returned in (("/tmp/output", "/tmp/other"),
                                ("/dev/tty", "/tmp/other"),
                                ("/dev/pts/2", "/dev/pts/3")):
        opened = f'12 openat(AT_FDCWD, "{requested}", O_RDWR) = 6<{returned}>'
        assert refused(check.trace_safety, [*baseline, opened], "/tmp/output"), opened
    for returned in ("/dev/mem", "/proc/kmsg", "/sys/power/state"):
        opened = f'12 openat(AT_FDCWD, "/tmp/link", O_RDONLY) = 6<{returned}>'
        assert refused(check.trace_safety, [*baseline, opened], "/tmp/output"), opened
    for missing in (
            lambda line: "openat(" in line,
            lambda line: "write(2<" in line,
            lambda line: "PAGEMAP_SCAN" in line):
        shortened = [line for line in baseline if not missing(line)]
        assert refused(check.trace_safety, shortened, "/tmp/output"), shortened

    assert refused(lambda: check.trace_safety(baseline, "/tmp/output", read_workers=1))
    assert refused(lambda: check.trace_safety(baseline, "/tmp/output", rescan_line=len(baseline)))
    quietly(lambda: check.trace_safety([*baseline, scan], "/tmp/output", rescan_line=len(baseline)))

    opened = ['12 openat(AT_FDCWD, "/proc/kcore", O_RDONLY|O_CLOEXEC) = 6</proc/kcore>',
              '12 openat(AT_FDCWD, "/proc/kcore", O_RDONLY|O_CLOEXEC) = 7</proc/kcore>']
    worker = '13 pread64(6</proc/kcore>, "", 0, 0) = 0'
    begin = '13 pread64(6</proc/kcore>, <unfinished ...>'
    end = '13 <... pread64 resumed>"", 0, 0) = 0'
    same = '14 pread64(6</proc/kcore>, "", 0, 0) = 0'
    other = '13 pread64(7</proc/kcore>, "", 0, 0) = 0'
    coordinator = '12 pread64(6</proc/kcore>, "", 0, 0) = 0'
    quietly(check.check_readers, check.calls([*opened, worker, same, coordinator]), 1)
    for reads, workers, reason in (
            ([begin, same, end], 1, "Two workers read one descriptor at once"),
            ([worker, other], 2, "One job read several descriptors"),
            ([begin, coordinator, end], 1,
             "The coordinator read a descriptor a worker was reading")):
        try:
            check.check_readers(check.calls([*opened, *reads]), workers)
        except AssertionError as error:
            assert error.args[0][0] == reason, error
        else:
            raise AssertionError(reason)
    for duplicate in ('12 dup(6</proc/kcore>) = 8</proc/kcore>',
                      '12 fcntl(6</proc/kcore>, F_DUPFD_CLOEXEC, 0) = 8</proc/kcore>'):
        assert refused(check.trace_safety, [*baseline, *opened, duplicate], "/tmp/output")

    for call in (
            'open_by_handle_at(3, {}, O_WRONLY)',
            'openat(AT_FDCWD, "/etc/example", O_RDWR)',
            'openat2(AT_FDCWD, "/proc/sys/example", {flags=O_WRONLY}, 24)',
            'creat("/tmp/other", 0600)',
            'write(5</proc/sys/example>, "", 0)',
            'writev(5</sys/example>, [], 0)',
            'pwrite64(5</sys/fs/cgroup/example/memory.max>, "", 0, 0)',
            'pwritev(5</sys/fs/cgroup/example/memory.max>, [], 0, 0)',
            'pwritev2(5</sys/fs/cgroup/example/memory.max>, [], 0, 0, 0)',
            'ioctl(3</proc/4/mem>, FIOCLEX)',
            'kill(4, SIGTERM)', 'tkill(4, SIGTERM)', 'tgkill(12, 4, SIGTERM)',
            'openat(AT_FDCWD, "/proc/pagetypeinfo", O_RDONLY)',
            'openat(3</proc>, "pagetypeinfo", O_RDONLY)',
            'openat(AT_FDCWD, "/dev/mem", O_RDONLY)',
            'openat(3</proc>, "kmsg", O_RDONLY)',
            'openat(AT_FDCWD, "/sys/power/state", O_RDONLY)',
            'openat(AT_FDCWD, "//sys/power/state", O_RDONLY)',
            'openat(AT_FDCWD, "//proc/kmsg", O_RDONLY)',
            'openat(AT_FDCWD, "//dev/mem", O_RDONLY)',
            'openat(8</sys/fs/cgroup/session>, "cgroup.kill", O_RDONLY)',
            'setpriority(PRIO_PROCESS, 0, -20)',
            'ioprio_set(IOPRIO_WHO_PROCESS, 0, IOPRIO_PRIO_VALUE(IOPRIO_CLASS_RT, 0))',
            'prlimit64(99, RLIMIT_AS, NULL, NULL)',
            'madvise(0x1000, 4096, MADV_REMOVE)',
            'madvise(0x1000, 4096, MADV_SOFT_OFFLINE)',
            'madvise(0x1000, 4096, MADV_HWPOISON)',
            'membarrier(MEMBARRIER_CMD_GLOBAL, 0, 0)',
            'futex(0x1000, FUTEX_WAKE, 1)',
            'fcntl(2</dev/ttyS0>, F_SETFL, O_ASYNC)',
            'ioctl(5</dev/other>, TCSETSW, {})',
            *(f"{name}()" for name in """
                rename renameat renameat2 unlink unlinkat mkdir mkdirat truncate ftruncate
                chmod fchmod fchmodat fchmodat2 chown fchown lchown fchownat mount
                mount_setattr move_mount umount2 process_vm_writev perf_event_open
                ptrace bpf init_module finit_module delete_module sethostname setdomainname
                setxattrat process_madvise invented_syscall
            """.split())):
        assert refused(check.trace_safety, [*baseline, f"12 {call} = -1 EPERM"],
                       "/tmp/output"), call


def test_scan_log(directory):
    row_ = row(FILE_DATA, 4096, "<root>", file="named", state="clean")
    coverage = (check.COVERAGE + "4096 bytes total, with a path: 4096 bytes (100.0%), "
                "identified without a path: 0 bytes (0.0%), filesystem metadata: 0 bytes (0.0%), "
                "<not identified>: 0 bytes (0.0%)")
    gap = "Lists of inodes that could not be read to the end: 2"
    limitation = "A source was unavailable."
    ordered = [limitation, gap, coverage]
    encoded = [line.replace("%", "%25") for line in ordered]
    model = directory.save(build([row_], [], provenance=encoded))
    log = Path(model).with_name("scan.log")
    phase = "Arrange: 0.020 s, peak memory so far 18.0 MiB\n"
    def write(lines):
        log.write_text(phase + "\n".join(lines) + "\n")

    write(ordered)
    quietly(check.scan_log, model, log, True)
    assert refused(check.scan_log, model, log, "absent")
    for wrong in ("", gap.replace(": 2", ": 3")):
        write([limitation, wrong, coverage])
        assert refused(check.scan_log, model, log, True), wrong
    write([limitation, coverage, gap])
    assert refused(check.scan_log, model, log, True)
    write(ordered)
    directory.save(build([row_], [], provenance=[encoded[0], encoded[2], encoded[1]]))
    assert refused(check.scan_log, model, log, True)
    directory.save(build([row(FILE_DATA, 8192, "<root>", file="named", state="clean")],
                         [], provenance=encoded))
    assert refused(check.scan_log, model, log, True)


def test_rescan(directory):
    def terminal(timestamp, message=""):
        return SimpleNamespace(screen=SimpleNamespace(display=[
            f"ncmu · Snapshot {timestamp}", "SHARE OF VIEW", message]))
    assert interactive.completed(terminal("new"), "old") == "new"
    assert refused(interactive.completed, terminal("old"), "old")
    assert refused(interactive.completed, terminal("new", "Rescan failed: memory"), "old")


def test_metadata_total(directory):
    kind, location, process, path, state = ("Cached files", "Btrfs metadata"), ("RAM",), (
        "<none>",), ("btrfs", "<metadata>"), ("clean",)
    keys = [(kind, location, (unit,), process, path, state) for unit in ("a", "b")]
    before = {("/a", "clean", False): 4096, ("/b", "clean", False): 8192}
    after = {("/a", "clean", False): 8192, ("/b", "clean", False): 4096}
    expected = [("Btrfs metadata", path, lambda key: key[0] == kind, before, [])]
    assert not identity.differences(expected, list(zip(keys, ([4096] * 2, [8192] * 2))), after)
    assert identity.differences(expected, list(zip(keys, ([8192] * 2, [8192] * 2))), after)
    assert identity.differences(expected, list(zip(keys, ([4096] * 2, [4096] * 2))), after)


def test_churn_counts(directory):
    # A worker's update is immediately visible through an independent read map.
    import mmap

    path = directory.path / "counts"
    with path.open("w+b") as count:
        count.truncate(churn.COUNTER_BYTES)
        with mmap.mmap(count.fileno(), 0) as writer, mmap.mmap(count.fileno(), 0,
                                                             access=mmap.ACCESS_READ) as reader:
            before = churn.totals(reader)
            with memoryview(writer).cast("Q") as words:
                words[churn.COLUMNS + 5] = 3
            assert [b - a for a, b in zip(before, churn.totals(reader))] == [0, 0, 0, 0, 0, 3, 0]
            assert refused(churn.totals, reader[:8])


def main():
    with tempfile.TemporaryDirectory() as path:
        directory = Directory(path)
        for test in (test_moved_process_charges, test_outside_service_bound, test_attribution,
                     test_listed_bounds, test_swap_to_no_process, test_text, test_own_note, test_trace, test_scan_log, test_rescan, test_metadata_total, test_churn_counts):
            test(directory)


if __name__ == "__main__":
    main()
