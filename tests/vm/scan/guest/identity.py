#!/usr/bin/env python3
"""Files of known kinds in the cache, and what a scan has to say of them.

identity.py setup FACTS
    Make the files, cached and held by services of their own, and write to
    FACTS what identifies each of them.
identity.py hold NAME ACTION...
    The body of one of those services.
identity.py writeback PATH
    Put a whole cached file under writeback. The device under it has to be
    suspended, or the state does not last.
identity.py limited MODEL REASON
    The model of a scan that could not read kernel memory says so.
identity.py without-btrfs-types MODEL
    The model of a scan without Btrfs types says what that leaves untold.
identity.py compare MODEL CENSUS-BEFORE CENSUS-AFTER FACTS
    The model has every file of FACTS at one path, in the filesystem the census
    finds it in, and by service, state and mapped or not holds of it what
    `census.py --folios` found. Btrfs metadata must lie within the before and
    after measurements. Changed copies of the model's rows fail.
identity.py coverage MODEL CENSUS
    Nearly all bytes of linked regular files on mounted filesystems are
    named."""

from collections import Counter, defaultdict
import ctypes
import json
import mmap
import os
from pathlib import Path
import re
import runpy
import signal
import stat
import struct
import subprocess
import sys

REPO = Path(__file__).resolve().parents[4]
MIB = 1024 * 1024
PAGE = os.sysconf("SC_PAGE_SIZE")
LIBC = ctypes.CDLL(None, use_errno=True)
CLONE_NEWNS, CLONE_NEWIPC = 0x20000, 0x8000000
MS_REC, MS_PRIVATE = 0x4000, 0x40000
SYNC_FILE_RANGE_WRITE = 2
# Names that the kernel writes differently in maps than a directory lists them.
# A long mount point, so that the filesystem is still named by its shorter ones.
AWAY = "/id-elsewhere/mounted/well/away"
ODD_NAMES = ["new\nline", "back\\012slash", "kept (deleted)", "gone"]
HERE = os.path.abspath(__file__)


def check(result):
    assert result != -1, os.strerror(ctypes.get_errno())
    return result


def drop(path, size):
    """A file of this size on disk, with none of it cached."""
    with open(path, "xb") as stream:
        stream.write(os.urandom(size))
        stream.flush()
        os.fsync(stream.fileno())
        os.posix_fadvise(stream.fileno(), 0, 0, os.POSIX_FADV_DONTNEED)


class Holder:
    """What one service holds. Its actions are the methods."""

    def __init__(self):
        self.held = []
        self.facts = {}

    def cache(self, path, offset, size):
        """Bring exactly this range into the cache, charged to this service."""
        descriptor = os.open(path, os.O_RDONLY)
        os.posix_fadvise(descriptor, 0, 0, os.POSIX_FADV_RANDOM)
        for at in range(offset, offset + size, PAGE):
            assert len(os.pread(descriptor, PAGE, at)) == PAGE
        os.close(descriptor)

    def write(self, path, size):
        with open(path, "wb", buffering=0) as stream:
            assert stream.write(os.urandom(size)) == size

    def map(self, path, offset, size, *, lock=False):
        # ctypes needs a writable view to take its address. Use a shared
        # mapping so faulting it in with mlock keeps the file's own pages.
        with open(path, "r+b" if lock else "rb") as stream:
            area = mmap.mmap(stream.fileno(), size,
                             access=mmap.ACCESS_WRITE if lock else mmap.ACCESS_READ,
                             offset=offset)
        if lock:
            address = ctypes.addressof(ctypes.c_char.from_buffer(area))
            check(LIBC.mlock(ctypes.c_void_p(address), ctypes.c_size_t(size)))
        for at in range(0, size, PAGE):
            area[at]
        self.held.append(area)

    def folio(self, path, index):
        """Say what page `index` of a mapped file is, and the first page of the
        folio it would be in if that is all of the file's first 2 MiB."""
        with open("/proc/self/maps") as maps:
            [start] = [int(line.split("-")[0], 16) for line in maps if line.rstrip().endswith(path)]
        with open("/proc/self/pagemap", "rb") as pagemap:
            pagemap.seek(start // PAGE * 8)
            entry = int.from_bytes(pagemap.read(8), sys.byteorder)
        assert entry >> 63, hex(entry)
        frame = entry & (1 << 55) - 1
        with open("/proc/kpageflags", "rb") as flags:
            for label, at in (("page", frame), ("head", frame - index)):
                flags.seek(at * 8)
                self.facts[f"folio {label}"] = int.from_bytes(flags.read(8), sys.byteorder)

    def fact(self, label, descriptor):
        self.facts[label] = os.fstat(descriptor).st_ino

    def deleted(self, path, size):
        self.write(path, size)
        descriptor = os.open(path, os.O_RDONLY)
        os.fsync(descriptor)
        os.unlink(path)
        self.fact("deleted", descriptor)
        self.held.append(descriptor)

    def memfd(self, size):
        descriptor = os.memfd_create("id-memfd")
        assert os.write(descriptor, os.urandom(size)) == size
        self.fact("memfd", descriptor)
        self.held.append(descriptor)

    def sysv(self, size, attached=False):
        """A segment of the service's IPC namespace."""
        LIBC.shmat.restype = ctypes.c_void_p
        # IPC_PRIVATE, IPC_CREAT and the owner's permissions.
        ident = check(LIBC.shmget(0, ctypes.c_size_t(size), 0o1600))
        address = LIBC.shmat(ident, None, 0)
        assert address != ctypes.c_void_p(-1).value, os.strerror(ctypes.get_errno())
        ctypes.memset(address, 1, size)
        if not attached:
            assert LIBC.shmdt(ctypes.c_void_p(address)) == 0
        # The inode of a segment has the segment's id as its number.
        self.facts["sysv"] = ident

    def separate_sysv(self, size):
        """An attached segment of an IPC namespace of the service's own, where
        ids start over."""
        check(LIBC.unshare(CLONE_NEWIPC))
        self.sysv(size, attached=True)

    def shadow(self, device, subvolume, point, path, size):
        """Map a file of another subvolume, mounted at `point` in a mount
        namespace of the service's own."""
        check(LIBC.unshare(CLONE_NEWNS))
        check(LIBC.mount(None, b"/", None, MS_REC | MS_PRIVATE, None))
        # One filesystem cannot be mounted over its own mount.
        check(LIBC.umount2(point.encode(), 0))
        check(LIBC.mount(device.encode(), point.encode(), b"btrfs", 0,
                         f"subvol={subvolume}".encode()))
        self.map(path, 0, size)
        self.facts["shadow"] = os.stat(path).st_ino

    def contained(self, size):
        """A filesystem that only this service's mount namespace has."""
        check(LIBC.unshare(CLONE_NEWNS))
        check(LIBC.mount(None, b"/", None, MS_REC | MS_PRIVATE, None))
        check(LIBC.mount(b"contained", b"/mnt", b"tmpfs", 0, None))
        self.write("/mnt/id-contained", size)
        stat = os.stat("/mnt/id-contained")
        self.facts["contained"] = stat.st_ino
        self.facts["contained device"] = stat.st_dev

    def odd(self, directory, size):
        os.mkdir(directory)
        for name in ODD_NAMES:
            path = f"{directory}/{name}"
            self.write(path, size)
            # Or it is written back at some time, and its state with it.
            with open(path, "rb") as stream:
                os.fsync(stream.fileno())
            # Keep mapped and unmapped cache in the same file. mlock covers
            # the VMA, but a partly mapped large folio may remain evictable.
            self.map(path, 0, size // 2, lock=True)
            self.facts[name] = os.stat(path).st_ino
        os.unlink(f"{directory}/gone")


def hold(name, actions):
    holder = Holder()
    for action in actions:
        method, *arguments = json.loads(action)
        getattr(holder, method)(*arguments)
    ready = Path(f"/run/identity/{name}.json")
    partial = ready.with_suffix(".partial")
    partial.write_text(json.dumps(holder.facts))
    partial.rename(ready)
    while True:
        signal.pause()


def service(name, *actions):
    """Run a holder as the service id-NAME and return what it says."""
    subprocess.run(["systemd-run", "--quiet", f"--unit=id-{name}", "python3", "-B", HERE, "hold",
                    name, *map(json.dumps, actions)], check=True)
    ready = Path(f"/run/identity/{name}.json")
    for _ in range(1200):
        if ready.exists():
            return json.loads(ready.read_text())
        assert subprocess.run(["systemctl", "is-failed", "--quiet", f"id-{name}"]).returncode, name
        signal.sigtimedwait([], 0.1)
    raise AssertionError(f"id-{name} did not finish")


def unit(name):
    return f"id-{name}.service"


def group(name):
    """The cgroup of a service."""
    return f"/system.slice/{unit(name)}"


def setup(facts_path):
    os.makedirs("/run/identity")
    for directory in ("/ovl", "/ext4/id-over/lower", "/ext4/id-over/upper",
                      "/ext4/id-over/work", "/stall", "/huge", "/mnt"):
        os.makedirs(directory, exist_ok=True)

    def run(command):
        subprocess.run(command, shell=True, check=True)

    run("echo 0 $(blockdev --getsz /dev/vdd) linear /dev/vdd 0 | dmsetup create stall")
    # Without a journal: a commit that waits for the suspended device would
    # block the writes that put the file under writeback.
    run("mkfs.ext4 -q -O ^has_journal /dev/mapper/stall && mount /dev/mapper/stall /stall")
    run("mount -t tmpfs -o huge=always tmpfs /huge")
    run("mount -t overlay overlay -o lowerdir=/ext4/id-over/lower,upperdir=/ext4/id-over/upper,"
        "workdir=/ext4/id-over/work /ovl")

    # What is on disk and clean.
    drop("/ext4/id-shared", 8 * MIB)
    for path in ("/ext4/id-exited", "/stall/id-writeback", "/subvol/id-subvol"):
        drop(path, 4 * MIB)
    # Btrfs keeps file data this small in its metadata.
    for index in range(4096):
        Path(f"/btrfs/id-meta-{index}").write_bytes(b"inlined")
    # A new subvolume numbers its files from the start, as another one does.
    twins = []
    for number, name, size in ((1, "one", 2 * MIB), (2, "two", MIB)):
        run(f"btrfs subvolume create /btrfs/id-sv{number}")
        twins.append((f"/btrfs/id-sv{number}/id-twin-{name}", size))
        drop(*twins[-1])
    assert len({os.stat(path).st_ino for path, _ in twins}) == 1, twins
    # Two files that differ in nothing but their subvolume, one of which is
    # mounted on its own, and a snapshot of that one, to mount where it is.
    for name, size in (("first", 2 * MIB), ("second", MIB)):
        run(f"btrfs subvolume create /btrfs/id-{name}")
        drop(f"/btrfs/id-{name}/id-same", size)
    run(f"mkdir -p {AWAY} && mount -o subvol=id-second /dev/vdb {AWAY}")
    run("btrfs subvolume snapshot /btrfs/id-second /btrfs/id-snap")
    same = {"first": "/btrfs/id-first/id-same", "second": f"{AWAY}/id-same"}
    assert len({os.stat(path).st_ino for path in same.values()}) == 1, same
    # One file under two names.
    os.makedirs("/ext4/id-bound")
    os.makedirs("/id-bind")
    drop("/ext4/id-bound/id-twice", 2 * MIB)
    run("mount --bind /ext4/id-bound /id-bind")
    os.sync()

    service("a", ["cache", "/ext4/id-shared", 0, 4 * MIB])
    found = service("b", ["cache", "/ext4/id-shared", 4 * MIB, 4 * MIB],
                    ["map", "/ext4/id-shared", 0, 4 * MIB],
                    ["cache", "/subvol/id-subvol", 0, 4 * MIB])
    found |= service("w", ["cache", "/stall/id-writeback", 0, 4 * MIB])
    # This one ends, so its cgroup goes and its cache stays.
    subprocess.run(["systemd-run", "--quiet", "--wait", "--unit=id-exited", "python3", "-c",
                    "open('/ext4/id-exited', 'rb').read()"], check=True)
    found |= service("held", ["deleted", "/ext4/id-deleted", 4 * MIB], ["memfd", 4 * MIB],
                     ["sysv", 4 * MIB], ["contained", 4 * MIB],
                     ["write", "/ext4/id-dirty", 4 * MIB], ["write", "/ovl/id-overlay", 4 * MIB],
                     ["write", "/huge/id-huge", 4 * MIB],
                     # One page of a huge folio.
                     ["map", "/huge/id-huge", 9 * PAGE, PAGE], ["folio", "/huge/id-huge", 9])
    found |= service("odd", ["odd", "/ext4/id-odd", 64 * 1024])
    service("twins", *(["map", path, 0, size] for path, size in twins))
    service("same", ["map", same["first"], 0, 2 * MIB], ["map", same["second"], 0, MIB])
    shadow = service("shadow", ["shadow", "/dev/vdb", "id-snap", AWAY, same["second"], MIB])
    assert shadow["shadow"] == os.stat(same["second"]).st_ino, shadow
    service("bound", ["map", "/ext4/id-bound/id-twice", 0, MIB],
            ["map", "/id-bind/id-twice", MIB, MIB])
    segments = {name: service(name, ["separate_sysv", size])["sysv"]
                for name, size in (("ipc1", 2 * MIB), ("ipc2", MIB))}
    assert set(segments.values()) == {found["sysv"]}, (segments, found["sysv"])
    # The partly mapped file is in a large folio: the mapped page is a tail of
    # a compound page that starts where the file does, and a huge one.
    head, tail, huge = 1 << 15, 1 << 16, 1 << 22
    assert found["folio page"] & (tail | huge) == tail | huge, hex(found["folio page"])
    assert found["folio head"] & (head | huge) == head | huge, hex(found["folio head"])

    def file(label, name, *keys, path=None, inode=None, origin=None, folders=(), device=None,
             service=None):
        """`path` is as the census writes it, if it can find one, and if not,
        `device` or `origin` says which filesystem the inode number is of;
        `folders` are those between the filesystem and the file in the model;
        `keys` are (cgroup, state, mapped) that both have to have, among
        others. `service` tells apart files that have everything else alike:
        only its cgroup holds pages of this one."""
        return dict(label=label, name=name, path=path, origin=origin, keys=keys,
                    folders=folders, device=device, service=service,
                    inode=os.stat(path).st_ino if inode is None else inode)

    files = [
        file("shared", "id-shared", [group("a"), "clean", True], [group("b"), "clean", False],
             path="/ext4/id-shared"),
        file("exited", "id-exited", path="/ext4/id-exited"),
        file("writeback", "id-writeback", [group("w"), "writeback", False],
             path="/stall/id-writeback"),
        file("dirty", "id-dirty", [group("held"), "dirty", False], path="/ext4/id-dirty"),
        file("huge folio", "id-huge", [group("held"), "dirty", True],
             [group("held"), "dirty", False], path="/huge/id-huge"),
        file("overlay", "id-overlay", [group("held"), "dirty", False],
             path="/ext4/id-over/upper/id-overlay", folders=["id-over", "upper"]),
        file("subvolume", "id-subvol", [group("b"), "clean", False], path="/subvol/id-subvol",
             folders=["subvol"]),
        file("deleted", "id-deleted", [group("held"), "clean", False], inode=found["deleted"],
             folders=["<deleted, still open>"], device=os.stat("/ext4").st_dev),
        file("memfd", "memfd:id-memfd", [group("held"), "dirty", False], inode=found["memfd"],
             origin="memfd", folders=["<memfd>"]),
        file("sysv", "SYSV00000000", [group("held"), "dirty", False], inode=found["sysv"],
             origin="sysv", folders=["<sysv>"], service="held"),
        # Mounted nowhere that the census looks, so it has no path for it.
        file("contained", "id-contained", [group("held"), "dirty", False], inode=found["contained"],
             device=found["contained device"]),
    ]
    for name in ODD_NAMES:
        deleted = name == "gone"
        files.append(file(f"odd {name!r}", name, [group("odd"), "clean", True],
                          [group("odd"), "clean", False], inode=found[name],
                          path=None if deleted else f"/ext4/id-odd/{name}",
                          device=os.stat("/ext4").st_dev if deleted else None,
                          folders=["<deleted, still open>", "id-odd"] if deleted else ["id-odd"]))
    for name, segment in segments.items():
        files.append(file(f"sysv of {name}", "SYSV00000000", [group(name), "dirty", True],
                          inode=segment, origin="sysv", folders=["<sysv>"], service=name))
    for path, _ in twins:
        files.append(file(path, os.path.basename(path), [group("twins"), "clean", True],
                          path=path, folders=[os.path.basename(os.path.dirname(path))]))
    for name, path in same.items():
        files.append(file(f"same name, {name}", "id-same", [group("same"), "clean", True],
                          path=path, folders=[f"id-{name}"]))
    # The census has no mount for the snapshot but that of the whole filesystem.
    files.append(file("same name, snapshot", "id-same", [group("shadow"), "clean", True],
                      path="/btrfs/id-snap/id-same", inode=shadow["shadow"], folders=["id-snap"]))
    # The census starts a path at the nearest mount.
    files.append(file("two names", "id-twice", [group("bound"), "clean", True],
                      path="/id-bind/id-twice", folders=["id-bound"]))
    Path(facts_path).write_text(json.dumps(files))


def writeback(path):
    descriptor = os.open(path, os.O_RDWR)
    size = os.fstat(descriptor).st_size
    # Writeback of a page starts from dirty; then every page is dirtied again.
    assert os.pwrite(descriptor, os.urandom(size), 0) == size
    check(LIBC.sync_file_range(descriptor, ctypes.c_long(0), ctypes.c_long(0),
                               SYNC_FILE_RANGE_WRITE))
    assert os.pwrite(descriptor, os.urandom(size), 0) == size


def device_number(text):
    """A device as `ncmu` writes it, from the major:minor of the census."""
    return os.makedev(*map(int, text.split(":")))


def census_rows(folios, entries):
    """{(cgroup, state, mapped): bytes} of rows of the census."""
    result = defaultdict(int)
    for entry in entries:
        for cgroup, state, mapped, unmapped in entry["rows"]:
            path = folios["cgroups"][str(cgroup)]
            for flag, pages in ((True, mapped), (False, unmapped)):
                if pages:
                    result[path, folios["states"][state], flag] += pages * PAGE
    return dict(result)


def model_rows(rows):
    """The same of rows of the model, for both accountings."""
    result = defaultdict(lambda: [0, 0])
    for (_, _, service_, process, _, state), sizes in rows:
        path = "/" if service_ == ("<root>",) else "/" + "/".join(service_)
        key = path, state[-1], process[-1] != "<none>"
        result[key] = [result[key][i] + sizes[i] for i in range(2)]
    return dict(result)


def differences(expected, rows, metadata_after):
    """What the rows of the model do not have of the expected files: each has a
    name to report it by, the File path its bytes are at, the rows it takes
    from the model, {(cgroup, state, mapped): bytes} and keys among those."""
    result = []
    for label, path, select, sizes, keys in expected:
        chosen = [(key, value) for key, value in rows if select(key)]
        actual = model_rows(chosen)
        if label == "Btrfs metadata":
            low_total, high_total = sorted((sum(sizes.values()), sum(metadata_after.values())))
            within = all(low_total <= sum(value[account] for value in actual.values()) <= high_total
                         for account in range(2))
            for key in sizes.keys() | metadata_after.keys() | actual.keys():
                low, high = sorted((sizes.get(key, 0), metadata_after.get(key, 0)))
                fair, represented = actual.get(key, (0, 0))
                within &= low <= fair == represented <= high
        else:
            within = actual == {key: [size, size] for key, size in sizes.items()}
        if not (sizes and all(key in sizes for key in keys)
                and all(key[4] == path for key, _ in chosen) and within):
            result.append((label, path, sorted(sizes.items()), chosen))
    return result


def compare(model_path, census_path, after_path, facts_path):
    sys.path[:0] = [str(REPO / "tests"), str(REPO / "tools" / "memory-model")]
    import compare_models as cm

    model = cm.read(model_path)
    rows = list(cm.tables(model, False)["Measured"].items())
    report = json.loads(Path(census_path).read_text())
    folios, supers = report["folios"], report["superblocks"]
    merge = runpy.run_path(str(REPO / "tools" / "merge-cache-census.py"))
    # The model writes a colon where the census tool has a dash.
    labels = {number: label.replace(" \u2014 ", ": ", 1)
              for number, label in merge["superblock_labels"](supers).items()}
    notes = {key[2]: note for key, note in cm.annotations(model).items() if key[1] == "notes"}

    expected, filesystems, numbered = [], {}, []
    facts = json.loads(Path(facts_path).read_text())
    shared = Counter(fact["name"] for fact in facts)
    for fact in facts:
        entries = [entry for entry in folios["inodes"] if entry["inode"] == fact["inode"]
                   and entry["path"] == fact["path"]
                   and fact["device"] in
                   (None, device_number(supers[entry["superblock"]]["device"]))
                   and (fact["origin"] is None or entry.get("shmem_origin") == fact["origin"])
                   and (fact["service"] is None or
                        {folios["cgroups"][str(row[0])] for row in entry["rows"]} ==
                        {group(fact["service"])})]
        assert len(entries) == 1, (fact, entries)
        superblock = supers[entries[0]["superblock"]]
        filesystems[superblock["superblock"]] = superblock
        leaf = f"{fact['name']} [{device_number(superblock['device'])}:{fact['inode']}]"
        path = (labels[superblock["superblock"]], *fact["folders"], leaf)
        if fact["service"] is None and shared[fact["name"]] > 1:
            select = lambda key, path=path: key[4] == path
        elif fact["service"] is None:
            select = lambda key, leaf=leaf: key[4] is not None and key[4][-1] == leaf
        else:
            # One of several files of this name, which the model numbers.
            names = re.compile(re.escape(leaf) + r"( //\d+)?")
            cgroup = tuple(group(fact["service"]).split("/")[1:])
            select = lambda key, names=names, cgroup=cgroup: (
                key[2] == cgroup and key[4] is not None and names.fullmatch(key[4][-1]) is not None)
            [found] = {key[4] for key, _ in rows if select(key)}
            assert found[:-1] == path[:-1], (found, path)
            path = found
            numbered.append(path)
        expected.append((fact["label"], path, select, census_rows(folios, entries),
                         [tuple(key) for key in fact["keys"]]))
    assert len(set(numbered)) == len(numbered) == 3, numbered

    def btrfs_metadata(sample):
        [btrfs] = [sb for sb in sample["superblocks"] if sb["fs"] == "btrfs"]
        number = btrfs["superblock"]
        folios = sample["folios"]
        rows = [entry for entry in (*folios["inodes"], *folios["small"])
                if entry["kind"] == "btrfs_metadata" and entry["superblock"] == number]
        return btrfs, census_rows(folios, rows)

    btrfs, metadata_before = btrfs_metadata(report)
    _, metadata_after = btrfs_metadata(json.loads(Path(after_path).read_text()))
    filesystems[btrfs["superblock"]] = btrfs
    expected.append(("Btrfs metadata", (labels[btrfs["superblock"]], "<metadata>"),
                     lambda key: key[0][-1] == "Btrfs metadata", metadata_before, []))
    metadata_native = model_rows([(key, value) for key, value in rows
                                  if key[0][-1] == "Btrfs metadata"])
    print(f"Btrfs metadata bytes before/native/after: {sum(metadata_before.values())}/"
          f"{sum(value[0] for value in metadata_native.values())}/{sum(metadata_after.values())}")

    failed = differences(expected, rows, metadata_after)
    for label, path, sizes, chosen in failed:
        print(f"FAILED {label}: census {sizes} at {path}")
        print(*(f"    {key} {value}" for key, value in chosen), sep="\n")
    assert not failed, f"Differences: {[label for label, *_ in failed]}"
    for label, path, _, sizes, _ in expected:
        print(f"ok {label}: {path} {sorted(sizes.items())}")

    for number, superblock in filesystems.items():
        note = notes.get((labels[number],))
        wanted = merge["superblock_note"](superblock)
        assert note == wanted, (labels[number], note, wanted)
        print(f"ok {labels[number]}: {note}")

    # The comparison has to see each of these wrong attributions.
    def changed(label, column, change, first_only=False):
        [(_, _, select, _, _)] = [item for item in expected if item[0] == label]
        result, done = [], False
        for key, value in rows:
            if select(key) and not (first_only and done):
                key = (*key[:column], change(key[column]), *key[column + 1:])
                done = True
            result.append((key, value))
        assert done, label
        return result

    excess = max(sum(metadata_before.values()), sum(metadata_after.values())) + PAGE
    oversized = [(key, [excess, excess] if key[0][-1] == "Btrfs metadata" else value)
                 for key, value in rows]
    assert [item[0] for item in differences(expected, oversized, metadata_after)] == ["Btrfs metadata"]

    other = labels[btrfs["superblock"]]
    for mutation, label, mutated in (
            ("wrong filesystem", "shared", changed("shared", 4, lambda p: (other, *p[1:]))),
            ("wrong filesystem of metadata", "Btrfs metadata",
             changed("Btrfs metadata", 4, lambda p: ("elsewhere", *p[1:]))),
            ("folders in the wrong order", "overlay",
             changed("overlay", 4, lambda p: (p[0], p[2], p[1], p[3]))),
            ("service under another parent", "shared",
             changed("shared", 2, lambda p: ("other.slice", p[-1]))),
            ("two segments at one path", "sysv of ipc1",
             changed("sysv of ipc1", 4, lambda p: numbered[0])),
            ("subvolume of the file of the same number", "/btrfs/id-sv1/id-twin-one",
             changed("/btrfs/id-sv1/id-twin-one", 4, lambda p: (p[0], "id-sv2", p[-1]))),
            ("one file at two paths", "shared",
             changed("shared", 4, lambda p: (p[0], "elsewhere", p[-1]), first_only=True))):
        found = [name for name, *_ in differences(expected, mutated, metadata_after)]
        assert label in found, (mutation, found)
        print(f"ok the comparison sees a {mutation}: {found}")


def links(superblocks):
    """{(superblock, device as stat gives it, inode): paths from the
    filesystem's root} of the files with several links on these superblocks."""
    with open("/proc/self/mountinfo") as mounts:
        points = {line.split()[4] for line in mounts}
    result = defaultdict(set)
    for number, superblock in superblocks.items():
        for mount in superblock["mounts"]:
            top = mount["point"]
            device = os.lstat(top).st_dev
            for directory, below, names in os.walk(top):
                # Another mount, also a bind of this filesystem, is not this
                # path's part of it.
                below[:] = [name for name in below
                            if os.path.join(directory, name) not in points]
                for name in names:
                    path = os.path.join(directory, name)
                    found = os.lstat(path)
                    if found.st_nlink > 1 and found.st_dev == device \
                            and stat.S_ISREG(found.st_mode):
                        relative = mount["root"].rstrip("/") + path[len(top.rstrip("/")):]
                        result[number, found.st_dev, found.st_ino].add(
                            tuple(part for part in relative.split("/") if part))
    return result


def coverage(model_path, census_path):
    """The share of the bytes of all linked regular files on mounted
    filesystems that the model has named. A file counts on its filesystem at
    the path the census tells, or at any of its links. Where the census tells no
    path, it counts where the model names it on its filesystem by its number."""
    sys.path[:0] = [str(REPO / "tests"), str(REPO / "tools" / "memory-model")]
    import compare_models as cm

    model = cm.read(model_path)
    rows = list(cm.tables(model, False)["Measured"].items())
    report = json.loads(Path(census_path).read_text())
    folios, supers = report["folios"], report["superblocks"]
    merge = runpy.run_path(str(REPO / "tools" / "merge-cache-census.py"))
    labels = {number: label.replace(" \u2014 ", ": ", 1)
              for number, label in merge["superblock_labels"](supers).items()}

    files = []
    for entry in folios["inodes"]:
        superblock = supers[entry["superblock"]]
        if not (entry["kind"] in ("disk", "shmem") and superblock["mounts"]
                and stat.S_ISREG(entry["mode"]) and entry["links"]):
            continue
        relative = None
        for mount in sorted(superblock["mounts"], key=lambda m: -len(m["point"])):
            point = mount["point"].rstrip("/")
            if entry["path"] and (entry["path"] == point or entry["path"].startswith(point + "/")):
                below = mount["root"].rstrip("/") + entry["path"][len(point):]
                relative = tuple(part for part in below.split("/") if part)
                break
        files.append((entry, relative))
    assert files, "The census lists no file"

    real = links({entry["superblock"]: supers[entry["superblock"]]
                  for entry, _ in files if entry["links"] > 1})

    def paths(entry, relative):
        """The paths that the model may have this file at."""
        if entry["links"] == 1:
            return set() if relative is None else {relative}
        found = set()
        for (number, device, inode), aliases in real.items():
            if number == entry["superblock"] and inode == entry["inode"] and (
                    relative is None or os.lstat(entry["path"]).st_dev == device):
                found |= aliases
        assert relative is None or relative in found, (entry["path"], found)
        return found

    listed = [(labels[entry["superblock"]],
               (device_number(supers[entry["superblock"]]["device"]), entry["inode"]),
               entry["pages"] * PAGE, relative, paths(entry, relative), entry)
              for entry, relative in files]

    def covered(rows):
        # The named bytes by filesystem and number, and by path below it.
        named, on = defaultdict(int), defaultdict(int)
        for key, (_, represented) in rows:
            path = key[4]
            if path is None or len(path) < 2 or "<not identified>" in path \
                    or "<deleted, still open>" in path:
                continue
            ident = re.search(r" \[(\d+):(\d+)\](?: //\d+)?$", path[-1])
            if ident:
                number = tuple(map(int, ident.groups()))
                named[path[0], (*path[1:-1], path[-1][:ident.start()]), number] += represented
                on[path[0], number] += represented

        results, claimed = [], defaultdict(int)
        # Those found by a path first: what is left of a number is of the others.
        for label, number, size, relative, expected, entry in sorted(
                listed, key=lambda item: not item[4]):
            if expected:
                found = sum(named[label, path, number] for path in expected)
            else:
                found = on[label, number] - claimed[label, number]
            found = min(found, size)
            claimed[label, number] += found
            results.append((size, found, relative, entry))
        return results

    results = covered(rows)
    # What the census could not give a file might all be of such files.
    unknown = (folios["unmatched"]["pages"] + folios["uncharged_pages"]) * PAGE
    total = sum(size for size, *_ in results) + unknown
    have = sum(found for _, found, *_ in results)
    print(f"{have:,} of {total:,} bytes of linked regular files on mounted filesystems "
          f"are named: {have / total:.4%}")
    exact = [(size, found) for size, found, relative, entry in results
             if relative is not None and entry["links"] == 1]
    print(f"    of those with one path in the census: {sum(f for _, f in exact):,} of "
          f"{sum(s for s, _ in exact):,} bytes are at that path")
    for name, chosen in (
            ("no path in the census", [r for r in results if r[2] is None]),
            ("several links", [r for r in results if r[2] is not None and r[3]["links"] > 1])):
        print(f"    {name}: {len(chosen)} files, {sum(r[1] for r in chosen):,} of "
              f"{sum(r[0] for r in chosen):,} bytes named")
    print(f"    census could not give a file: {unknown:,} bytes")
    missed = sorted(((size - found, str(entry["path"]), entry["inode"])
                     for size, found, _, entry in results if found < size), reverse=True)
    print(f"    largest misses: {missed[:5]}")
    print(f"    census gaps: {report['gaps']}")
    print(*model["provenance"], sep="\n")
    assert have >= 0.99 * total

    def lowered(moved):
        return sum(found for _, found, *_ in covered(moved))

    # Equal names get numbers, which change nothing of what is named.
    moved = [((*key[:4], (*key[4][:-1], key[4][-1] + " //2"), *key[5:]), value)
             if key[4] is not None and key[4][-1].endswith("]") else (key, value)
             for key, value in rows]
    assert lowered(moved) == have, (lowered(moved), have)
    print("ok numbered names count as before")

    # A file somewhere else must not count.
    for mutation, name, change in (
            ("another filesystem", "id-shared", lambda p: ("elsewhere", *p[1:])),
            ("another folder", "id-overlay", lambda p: (p[0], "id-over", "lower", p[-1])),
            ("another subvolume", "id-twin-one", lambda p: (p[0], "id-sv2", p[-1]))):
        moved, count = [], 0
        for key, value in rows:
            if key[4] is not None and key[4][-1].startswith(name + " ["):
                key = (*key[:4], change(key[4]), *key[5:])
                count += 1
            moved.append((key, value))
        lower = lowered(moved)
        assert count and lower < have, (mutation, count, lower, have)
        print(f"ok {mutation} lowers the coverage by {have - lower:,} bytes")

    # A model that leaves half of the named bytes unnamed does not pass.
    def numbered_file(key):
        return key[4] is not None and re.search(r" \[\d+:\d+\](?: //\d+)?$", key[4][-1])

    moved, left = [], sum(value[1] for key, value in rows if numbered_file(key)) // 2
    for key, value in rows:
        if left > 0 and numbered_file(key):
            key = (*key[:4], ("<not identified>",), *key[5:])
            left -= value[1]
        moved.append((key, value))
    lower = lowered(moved)
    assert 0 < lower < 0.99 * total, (lower, total)
    print(f"ok half of the named bytes unnamed gives {lower / total:.4%}, which fails")


def odd_mappings():
    """Record the guest's observations independently of ncmu."""
    pid = int(subprocess.check_output(["systemctl", "show", "-p", "MainPID", "--value", "id-odd"]))
    proc = Path("/proc") / str(pid)
    word = struct.Struct("=Q")

    def read_at(stream, index):
        stream.seek(index * word.size)
        return word.unpack(stream.read(word.size))[0]

    with (proc / "pagemap").open("rb", buffering=0) as pages, \
            open("/proc/kpagecount", "rb", buffering=0) as counts, \
            open("/proc/kpageflags", "rb", buffering=0) as flags:
        for line in (proc / "maps").read_text().splitlines():
            if "/ext4/id-odd/" not in line:
                continue
            start, end = (int(value, 16) for value in line.split()[0].split("-"))
            entries = []
            for address in range(start, end, PAGE):
                entry = read_at(pages, address // PAGE)
                if entry >> 63:
                    pfn = entry & ((1 << 55) - 1)
                    entries.append((True, pfn, read_at(counts, pfn), hex(read_at(flags, pfn))))
                else:
                    entries.append((False, hex(entry)))
            print(line.split("/ext4/id-odd/", 1)[1], entries)


def limited(model_path, reason, names=None, *odd_evidence):
    """The model says why files are not named, on the rows without names too, and
    names those that processes map by their mappings; with `names`, every file
    by itself, check the names that the mappings cannot tell apart."""
    sys.path[:0] = [str(REPO / "tests"), str(REPO / "tools" / "memory-model")]
    import compare_models as cm

    model = cm.read(model_path)
    text = ("Cached files are not named, except by the processes that map them, and kernel "
            f"objects are shown by type only: {reason}.")
    assert text in model["provenance"], model["provenance"]
    notes = {(key[0], key[2]): note for key, note in cm.annotations(model).items()
             if key[1] == "notes"}
    for row in (("type", ("Cached files", "<not identified>")), ("file", ("<not identified>",))):
        assert notes.get(row) == text, (row, notes.get(row))
    assert notes.get(("type", ("Kernel", "Object caches (slab)")), "").endswith(text), notes
    # No object cache is divided among folders.
    assert {key[4] for key in cm.tables(model, False)["Slab, factor 2"]} == {("<none>",)}
    rows = list(cm.tables(model, False)["Measured"].items())
    assert any(key[4] == ("<not identified>",) for key, _ in rows)
    mapped = defaultdict(set)
    for key, _ in rows:
        if key[4] is not None and key[3][-1] != "<none>" and key[4][-1] not in ("<none>", "<not identified>"):
            mapped[key[2][-1]].add(key[4])
    print(*sorted(mapped[unit("odd")]), sep="\n")
    if names is None:
        return
    # The path of each mapped odd file, its name as maps has it. It writes
    # a newline as \012, and ends the name of a deleted file with " (deleted)",
    # which also a file may be named.
    # Lists, so that a second entry of one name is seen.
    found = sorted(path[:-1] + (path[-1].rsplit(" [", 1)[0],) for path in mapped[unit("odd")])
    expected = sorted([
        ("/ext4", "id-odd", "new\\012line"),
        ("/ext4", "id-odd", "back\\012slash"),
        ("/ext4", "<deleted, still open>", "/ext4/id-odd/kept (deleted)"),
        ("/ext4", "<deleted, still open>", "/ext4/id-odd/gone (deleted)"),
    ])
    if found != expected:
        for label, path in zip(("Before", "After"), odd_evidence):
            print(f"{label} scan (present, PFN, mapcount, flags; raw entry if absent):")
            print(Path(path).read_text(), end="")
        print("Rows of the odd-name fixture and unattributed cached-file rows")
        for key, sizes in rows:
            type_, _, service, _, path, _ = key
            if ((service and service[-1] == unit("odd")) or
                (type_ and type_[0] == "Cached files" and path and "<not identified>" in path)):
                print(repr(key), sizes)
    assert found == expected, found
    # Two Btrfs files of one inode number keep their own names.
    found = sorted(path[:-1] + (path[-1].rsplit(" [", 1)[0],) for path in mapped[unit("twins")])
    assert found == [("/btrfs", "id-sv1", "id-twin-one"), ("/btrfs", "id-sv2", "id-twin-two")], found

    def placed(service_, leaf):
        return sorted(path[:-1] + (path[-1].rsplit(" [", 1)[0],) for path in mapped[unit(service_)]
                      if path[-1].startswith(leaf + " ["))

    # Files of one name and number on two subvolumes have the paths that the
    # full scan gives them, and a file mapped by two names that translate to
    # one path has one node.
    assert placed("same", "id-same") == [
        ("/btrfs", "id-first", "id-same"), ("/btrfs", "id-second", "id-same")], mapped[unit("same")]
    # What maps says of the snapshot is what it says of the file it covers.
    assert placed("shadow", "id-same") == [("/btrfs", "id-second", "id-same")], mapped[unit("shadow")]
    assert placed("bound", "id-twice") == [("/ext4", "id-bound", "id-twice")], mapped[unit("bound")]
    # A SysV segment with the id 0 has a name.
    for name in ("ipc1", "ipc2"):
        [path] = mapped[unit(name)]
        assert path[-1].startswith("/SYSV00000000 (deleted) ["), path


def without_btrfs_types(model_path):
    """The model says on the rows of a Btrfs filesystem what it cannot tell."""
    sys.path[:0] = [str(REPO / "tests"), str(REPO / "tools" / "memory-model")]
    import compare_models as cm

    model = cm.read(model_path)
    text = ("Btrfs subvolumes and metadata are not told apart: the kernel does not describe "
            "its Btrfs types.")
    assert text in model["provenance"], model["provenance"]
    notes = {(key[0], key[2]): note for key, note in cm.annotations(model).items()
             if key[1] == "notes"}
    rows = list(cm.tables(model, False)["Measured"].items())
    [btrfs] = {key[4][0] for key, _ in rows
               if key[4] is not None and key[4][0].endswith("(btrfs)")}
    assert notes[("file", (btrfs,))].endswith(" " + text), notes[("file", (btrfs,))]
    for row in (("type", ("Cached files", "File data")), ("file", (btrfs, "<not identified>"))):
        assert notes.get(row) == text, (row, notes.get(row))
    print("ok", btrfs, notes[("file", (btrfs,))])


def main():
    command, *arguments = sys.argv[1:]
    if command == "setup":
        setup(*arguments)
    elif command == "hold":
        hold(arguments[0], arguments[1:])
    elif command == "writeback":
        writeback(*arguments)
    elif command == "compare":
        compare(*arguments)
    elif command == "odd-mappings":
        odd_mappings()
    elif command == "limited":
        limited(*arguments)
    elif command == "without-btrfs-types":
        without_btrfs_types(*arguments)
    else:
        assert command == "coverage", command
        coverage(*arguments)


if __name__ == "__main__":
    main()
