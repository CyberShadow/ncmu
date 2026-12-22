"""Merge measured census bytes into the snapshot factor tables."""
import argparse
from collections import Counter, defaultdict
import gzip
import json
from pathlib import Path
import sys

# Make the shared schema module available when this script runs with python -I.
sys.path.insert(0, str(Path(__file__).resolve().parent / "memory-model"))
from model_schema import (
    MODEL_FACTORS, SHMEM_TYPE, Captured, Decorated, Generated, captured, check_model, display_path,
    dump_model, factor_rows, hierarchy, hierarchy_index, hierarchy_node, hierarchy_paths, intern_path,
    load_model, make_factor, normalize_source_json, parse_census_date, parse_timestamp,
)

SLAB = ("Kernel", "Object caches (slab)")
DISK = ("Cached files", "File data")
REMAINDER = "<not identified>"
METADATA = ("Cached files", "Btrfs metadata")
BUFFERS = ("Cached files", "Block device buffers")
# Type of the page cache the census did not account for.
UNKNOWN_CACHE = ("Cached files", REMAINDER)
SHMEM = (SHMEM_TYPE,)
TYPE_HINTS = {METADATA: ["file"], UNKNOWN_CACHE: ["unit"]}
REMAINDER_NOTE = "ncmu could not tell which files or folders this memory belongs to."
PATH_DEPTH = 4096  # Matches the visit limit in cache-census/census.py.


UNIDENTIFIED = Generated(REMAINDER, "remainder")
UNRESOLVED_DIRECTORY = Generated("<unresolved directory>", "remainder")
UNRESOLVED_PATH = Generated("<unresolved path>", "remainder")
NO_CGROUP = Generated("<cgroup ID missing>", "remainder")  # As build-model.py names it.


class BudgetExceeded(ValueError):
    def __init__(self, budget, measured, label, units="bytes"):
        super().__init__(f"{label}: budget {budget}, census sum {measured}, excess {measured - budget}")
        self.figures = dict(check=label, budget=budget, census_sum=measured,
                            excess=measured - budget, units=units)


def remaining(budget, measured, label, units="bytes"):
    if measured > budget:
        raise BudgetExceeded(budget, measured, label, units)
    return budget - measured


def reject(notes, part, figures):
    notes["rejections"].append(dict(part=part, reason="census inconsistent with snapshot", **figures))


def fit_shared_budget(rows, budgets, label, part_for, notes):
    measured = sum(rows.values())
    failures = [
        dict(check=label, accounting=account, budget=budget, census_sum=measured,
             excess=measured - budget, units="bytes")
        for account, budget in zip(("fair", "represented"), budgets) if measured > budget
    ]
    if failures:
        # The smallest budget constrains the equal measured byte columns.
        limiting = min(failures, key=lambda failure: failure["budget"])
        for part in sorted({part_for(key) for key, size in rows.items() if size}):
            reject(notes, part, dict(limiting, aggregate_failures=failures))
        return {}, tuple(budgets)
    return rows, tuple(budget - measured for budget in budgets)


def components(path, label):
    parts = () if path == "/" else tuple(path[1:].split("/"))
    if not path.startswith("/") or any(part in ("", ".", "..") for part in parts):
        raise ValueError(f"{label}: expected a canonical absolute path, got {path!r}")
    return parts


def recorded_roots(mounts, label, noncanonical):
    roots = {}
    unusable = []
    seen = set()
    for mount in mounts:
        root, point = mount["root"], mount["point"]
        first = root not in seen
        seen.add(root)
        try:
            root_parts = components(root, label)
        except ValueError:
            root_parts = None
        try:
            point_parts = components(point, label)
        except ValueError:
            point_parts = None
        if root_parts is None or point_parts is None:
            noncanonical.add(f"{label} mount {mount.get('id', point)!r} ({point!r} from {root!r})")
            if first:
                unusable.append((root_parts, point.rstrip("/")))
        if first and root_parts is not None:
            roots[root_parts] = point_parts
    return roots, unusable


def candidate_locations(path, roots, label, unusable=(), stale=None, recorded_points=()):
    def matches(point):
        return path == point or path.startswith(point + "/")

    canonical = [(root, "/" + "/".join(point) if point else "", True)
                 for root, point in roots.items() if point is not None]
    candidates = [(root, point, False) for root, point in unusable]
    matching = [(root, point, placeable) for root, point, placeable in (*canonical, *candidates)
                if matches(point)]
    if not matching and not any(map(matches, recorded_points)):
        raise ValueError(f"{label}: path {path!r} matches no recorded mount root")

    result = set()
    unplaceable = False
    for root, point, placeable in matching:
        suffix = path[len(point) + 1:] if path != point else ""
        tail = tuple(suffix.split("/")) if path != point and path != "/" else ()
        if len(tail) >= PATH_DEPTH:
            continue
        source = None
        if root is not None and not any(part in ("", ".", "..") for part in tail):
            source = root + tail
            if any(source[:depth] in roots for depth in range(len(root) + 1, len(source) + 1)):
                continue
        result.add(source)
        unplaceable |= not placeable or source is None
    if not result:
        result.add(None)
        unplaceable = True
    if unplaceable and stale is not None:
        stale[label] += 1
    return result, unplaceable


def placements(path, roots, label, unusable=(), stale=None, recorded_points=()):
    locations, unplaceable = candidate_locations(path, roots, label, unusable, stale, recorded_points)
    return None if unplaceable else locations


def lower_bound(exact, nonexact):
    """Bound the union of the exact paths and each unplaced ranking."""
    prefixes = {path[:i] for path in exact for i in range(len(path) + 1)}
    cover = {}
    children = Counter()
    for prefix in sorted(prefixes, key=len, reverse=True):
        cover[prefix] = exact.get(prefix, children[prefix])
        if prefix:
            children[prefix[:-1]] += cover[prefix]
    exact_total = cover.get((), 0)

    def at(candidate, amount):
        if candidate is None:
            return max(exact_total, amount)
        replaced = cover.get(candidate, 0)
        size = max(amount, replaced)
        for i in range(len(candidate) - 1, -1, -1):
            ancestor = candidate[:i]
            if ancestor in exact:
                size = max(exact[ancestor], children[ancestor] - replaced + size)
                replaced = exact[ancestor]
        return exact_total - replaced + size

    bound = exact_total
    for candidates, amount in nonexact:
        minimum = min(at(path, amount) for path in ({None} if candidates is None else candidates))
        bound = max(bound, minimum)
    return bound


def human_size(size):
    for unit in ("B", "KiB", "MiB"):
        if size < 1024:
            return f"{size:.3g} {unit}"
        size /= 1024
    return f"{size:,.1f} GiB"


def superblock_labels(superblocks):
    """Name each superblock by device, shortest mount point and filesystem type."""
    labels = {}
    for sb in superblocks:
        point = min((mount["point"] for mount in sb["mounts"]), key=lambda p: (len(p), p), default="not mounted")
        label = f"{point} ({sb['fs']})"
        # s_id of a filesystem without a backing device repeats its type.
        if sb["id"] != sb["fs"]:
            label = f"{sb['id']} — {label}"
        labels[sb["superblock"]] = label
    shared = {label for label, count in Counter(labels.values()).items() if count > 1}
    for sb in superblocks:
        if labels[sb["superblock"]] in shared:
            labels[sb["superblock"]] += f" [{sb['device']}]"
    return labels


def superblock_note(sb):
    note = f"Device {sb['device']}."
    points = sorted({mount["point"] for mount in sb["mounts"]}, key=lambda p: (len(p), p))
    if points:
        note += " Mounted at " + ", ".join(points[:3])
        note += f" and {len(points) - 3} more." if len(points) > 3 else "."
        note += " Paths below start at the filesystem root."
    return note


class Filesystems:
    """The census superblocks, with their names and mounts."""

    def __init__(self, superblocks, notes):
        self.supers = {sb["superblock"]: sb for sb in superblocks}
        self.names = {sid: Generated(label) for sid, label in superblock_labels(superblocks).items()}
        self.devices = {sb["device"]: sb["superblock"] for sb in superblocks}
        if len(self.devices) != len(superblocks):
            raise ValueError("census superblocks share a device number")
        self.mounts = {sid: recorded_roots(sb["mounts"], self.names[sid].name, notes["noncanonical_mounts"])
                       for sid, sb in self.supers.items()}
        self.points = {sid: tuple(mount["point"].rstrip("/") for mount in sb["mounts"])
                       for sid, sb in self.supers.items()}
        self.notes = notes

    def locate(self, sid, path):
        if path is None:
            return {None}, True
        roots, unusable = self.mounts[sid]
        return candidate_locations(path, roots, self.names[sid].name, unusable, self.notes["stale_mount_paths"],
                                   self.points[sid])

    def place(self, sid, path):
        """Path components below the filesystem root of a namespace path, if certain."""
        if not any(path == point or path.startswith(point + "/") for point in self.points[sid]):
            return None
        candidates, unplaceable = self.locate(sid, path)
        return None if unplaceable or len(candidates) != 1 else next(iter(candidates))


def inode_file(filesystems, row, mapped_name, size):
    """The File path of one census inode and the name its mapped pages can be matched by."""
    sid, root, notes = row["superblock"], row["btrfs_root"], filesystems.notes
    fs = filesystems.names[sid]
    if row["kind"] == "btrfs_metadata":
        return (fs, Generated("<metadata>")), None
    suffix = f" [{row['inode']}:{row['generation']}]"
    if row["kind"] == "internal_shmem":
        leaf = Generated(suffix[1:]) if mapped_name is None else Decorated(mapped_name, suffix)
        return (fs, Generated(f"<{row['shmem_origin']}>"), leaf), None
    path = row["path"]
    name = None if path is None else path.rpartition("/")[2]
    candidates, unplaceable = filesystems.locate(sid, path)
    if not unplaceable and len(candidates) == 1:
        source = next(iter(candidates))
        notes["exact_inode_paths"][fs.name] += 1
        notes["exact_inode_bytes"][fs.name] += size
        file = (fs, *captured(*source[:-1]), Decorated(source[-1], suffix)) if source else (fs, Generated(suffix[1:]))
        return file, name
    prefix = (fs, Generated(f"Subvolume {root}")) if root is not None else (fs,)
    notes["unplaced_inode_rows"][fs.name] += 1
    notes["unplaced_inode_bytes"][fs.name] += size
    if path is not None:
        notes["unresolved_inode_bytes"][fs.name] += size
        notes["unresolved_inode_paths"][fs.name] += 1
    return (*prefix, Generated(UNRESOLVED_PATH.name + suffix, "remainder")), name


def folio_facts(census, filesystems, mapped_names):
    """Unmapped page cache by file, cgroup and state.

    Mapped pages are left to the snapshot's pagemap join. ``mapped_names``
    holds the snapshot's name of each mapped (superblock, inode), for inodes
    the census has no path for.

    Returns the facts and the census file of each listed (superblock, inode).
    """
    folios, page = census["folios"], census["page_size"]
    cgroups = {int(ident): path for ident, path in folios["cgroups"].items()}
    facts = []
    files = defaultdict(list)

    def add_rows(row, type_path, file):
        shared = SHMEM if row["kind"] in ("shmem", "internal_shmem") else DISK
        for cgroup, state, _, unmapped in row["rows"]:
            if unmapped:
                facts.append((shared, type_path, file, cgroup, cgroups.get(cgroup),
                              folios["states"][state], unmapped * page))

    types = dict(disk=DISK, btrfs_metadata=METADATA, buffers=BUFFERS, shmem=SHMEM, internal_shmem=SHMEM)
    for row in folios["inodes"]:
        key = row["superblock"], row["inode"]
        file, name = inode_file(filesystems, row, mapped_names.get(key), sum(r[3] for r in row["rows"]) * page)
        files[key].append((name, file))
        add_rows(row, types[row["kind"]], file)
    for row in folios["small"]:
        parts = [filesystems.names[row["superblock"]]]
        if row["kind"] == "btrfs_metadata":
            parts.append(Generated("<metadata>"))
        else:
            if row["btrfs_root"] is not None:
                parts.append(Generated(f"Subvolume {row['btrfs_root']}"))
            if row["shmem_origin"] is not None:
                parts.append(Generated(f"<{row['shmem_origin']}>"))
            parts.append(Generated(f"<{row['inodes']} smaller files>", "pruned", row["inodes"]))
        add_rows(row, types[row["kind"]], tuple(parts))
    return facts, files


def snapshot_files(model, filesystems, census_files):
    """Return a function giving a model File node its path under the census filesystem names."""
    tree = next(d for d in model["dimensions"] if d["id"] == "file")["hierarchies"][0]
    diagnostics = model["diagnostics"]
    mapped = diagnostics["mapped_paths"]
    roles = tree["role"] + [None] * (len(tree["name"]) - len(tree["role"]))

    def part(node):
        role = roles[node]
        if role is None:
            return Captured(tree["name"][node])
        return Generated(tree["name"][node], role, tree["count"].get(str(node)))

    def superblock(device):
        return filesystems.devices.get(device)

    def translate(node):
        nodes = []
        while node:
            nodes.append(node)
            node = tree["parent"][node]
        nodes.reverse()
        parts = tuple(map(part, nodes))
        if not parts:
            return parts
        top = parts[0].name
        sid = superblock(diagnostics["mapped_devices"].get(top))
        if sid is None:
            return parts
        fs = filesystems.names[sid]
        if str(nodes[-1]) in mapped:
            _, inode, name = mapped[str(nodes[-1])]
            base = name.removesuffix(" (deleted)").rpartition("/")[2]
            same = [file for listed, file in census_files.get((sid, inode), ()) if listed in (None, base)]
            if len(same) == 1:
                return same[0]
            if not name.startswith("/") or name.endswith(" (deleted)"):
                return (fs, *parts[1:])
            source = filesystems.place(sid, name)
            leaf = Decorated(base, f" [{inode}]")
            if source:
                return (fs, *captured(*source[:-1]), Decorated(source[-1], f" [{inode}]"))
            return (fs, UNRESOLVED_PATH, Decorated(name, leaf.suffix))
        # A bucket of pruned files. Its directory is what can be placed.
        depth = next((i for i in range(1, len(parts)) if parts[i].role is not None), len(parts))
        if not top.startswith("/") or depth < len(parts) and parts[depth].role != "pruned":
            return (fs, *parts[1:])
        directory = "/".join([top.rstrip("/"), *(p.name for p in parts[1:depth])]) or "/"
        source = filesystems.place(sid, directory)
        if source is None:
            return (fs, UNRESOLVED_PATH, *parts[1:])
        return (fs, *captured(*source), *parts[depth:])

    return translate


def census_rows(census, notes):
    """Directory and inode slab bytes by cache and file."""
    census = normalize_source_json(census)
    slab = defaultdict(dict)
    filesystems = Filesystems(census["superblocks"], notes)
    supers, names, locate = filesystems.supers, filesystems.names, filesystems.locate

    sizes = {cache: value["objsize"] for cache, value in census["slabs"]["slabinfo"][0].items()}

    def bytes_for(count, cache):
        if not count:
            return 0
        if sizes.get(cache) is None:
            notes["unknown_object_sizes"].add(cache)
            return None
        return count * sizes[cache]

    metrics = ("positive", "negative", "cursors", "inodes")
    ranked = defaultdict(list)
    dentry_report = census.get("dentries")
    if dentry_report is not None:
        for row in dentry_report["top_dirs"]:
            ranked[row["superblock"]].append(row)
    for sid, sb in supers.items():
        fs = names[sid]
        inode = sb["inode_slab"]
        inode_cache = inode["cache"]
        exact_groups = defaultdict(list)
        nonexact = []
        for row in ranked[sid]:
            candidates, unplaceable = locate(sid, row["path"])
            if not unplaceable and len(candidates) == 1:
                exact_groups[next(iter(candidates))].append(row)
            else:
                nonexact.append((candidates, row))
        exact = {}
        for path, group in exact_groups.items():
            if len(group) == 1:
                exact[path] = group[0]
            else:
                # The live walk and later path resolution can observe one
                # printed path more than once. Its union is not known.
                notes["duplicate_directory_paths"][fs.name] += len(group)
                nonexact.extend(({path}, row) for row in group)
        if exact:
            notes["exact_directory_paths"][fs.name] += len(exact)
        if nonexact:
            notes["unresolved_directory_paths"][fs.name] += len(nonexact)

        descendants = defaultdict(Counter)
        for path, row in exact.items():
            for i in range(len(path) - 1, -1, -1):
                parent = path[:i]
                if parent in exact:
                    descendants[parent].update({metric: row[metric] for metric in metrics})
                    break

        budgets = {}
        if inode_cache is not None:
            size = inode["attributed_bytes"]
            if size is None:
                size = bytes_for(inode["inodes"], inode_cache)
            if size is not None:
                budgets[inode_cache] = size
        dentries = sb.get("dentries")
        if dentries is not None:
            size = bytes_for(sum(dentries["total"][m] for m in metrics[:3]), "dentry")
            if size is not None:
                budgets["dentry"] = size

        def cache_count(row, cache):
            return sum(row[m] for m in metrics[:3]) if cache == "dentry" else row["inodes"]

        caches = ("dentry",) if inode_cache is None else ("dentry", inode_cache)
        for cache in caches:
            try:
                cache_metrics = metrics[:3] if cache == "dentry" else ("inodes",)
                exclusive = {
                    path: sum(remaining(row[metric], descendants[path][metric],
                                        f"{fs.name} {cache} directory /{'/'.join(path)} ({metric} count)",
                                        "objects") for metric in cache_metrics)
                    for path, row in exact.items()
                }
                exact_bytes = {path: bytes_for(cache_count(row, cache), cache) for path, row in exact.items()}
                unplaced = [(paths, bytes_for(cache_count(row, cache), cache)) for paths, row in nonexact]
                if None in exact_bytes.values() or any(size is None for _, size in unplaced):
                    if cache in budgets:
                        slab[cache][fs, UNIDENTIFIED] = budgets[cache]
                    continue
                if cache not in budgets and not any(exact_bytes.values()) and not any(size for _, size in unplaced):
                    continue
                part_rows = {(fs, *captured(*path)): bytes_for(count, cache)
                             for path, count in exclusive.items() if count}
                placed = sum(part_rows.values())
                bound = lower_bound(exact_bytes, unplaced)
                unidentified = remaining(budgets.get(cache, 0), bound, f"{fs.name} {cache} superblock")
            except BudgetExceeded as exc:
                reject(notes, f"{fs.name} {cache}", exc.figures)
                slab.setdefault(cache, {})
                continue
            part_rows[fs, UNRESOLVED_DIRECTORY] = bound - placed
            part_rows[fs, UNIDENTIFIED] = unidentified
            slab[cache].update(part_rows)
            if placed:
                notes["exact_directory_bytes"][fs.name, cache] = placed
            if bound > placed:
                notes["unresolved_directory_bytes"][fs.name, cache] = bound - placed

    for cache in notes["unknown_object_sizes"]:
        slab.setdefault(cache, {})
    return slab


def census_notes():
    return dict(rejections=[], reductions=[], unknown_object_sizes=set(), noncanonical_mounts=set(),
                stale_mount_paths=Counter(), duplicate_directory_paths=Counter(),
                exact_inode_paths=Counter(), exact_inode_bytes=Counter(),
                unplaced_inode_rows=Counter(), unplaced_inode_bytes=Counter(),
                unresolved_inode_bytes=Counter(), unresolved_inode_paths=Counter(),
                exact_directory_paths=Counter(), exact_directory_bytes={},
                unresolved_directory_paths=Counter(), unresolved_directory_bytes={})


def builder_blocks(model):
    blocks = model["blocks"]
    if tuple(block["source"] for block in blocks) != tuple(MODEL_FACTORS):
        raise ValueError("$.blocks: census merge requires the builder's block sources and order")
    for i, block in enumerate(blocks):
        dimensions = tuple(tuple(factor["dimensions"]) for factor in block["factors"])
        if dimensions != MODEL_FACTORS[block["source"]]:
            raise ValueError(f"$.blocks[{i}].factors: census merge requires the builder's factor order and dimensions")
    for i, dimension in enumerate(model["dimensions"]):
        if dimension["id"] in ("type", "file") and dimension["hierarchies"][0].get("leaf") is not None:
            raise ValueError(f"$.dimensions[{i}].hierarchies[0].leaf: census merge requires identity mapping")
    return {block["source"]: block for block in blocks}


def fit_cells(facts, budgets, names, notes):
    """Fit the census rows of each (class, unit, state) cell into the snapshot's count.

    A cell over its count loses the excess from its largest row, then from the
    next largest once that one is empty. Return the rows, each with the bytes
    kept and taken off, and what each cell has left.
    """
    cells = defaultdict(list)
    for shared, type_path, file, cgroup, path, state, size in facts:
        unit = ("<root>",) if path == "/" else None if path is None else tuple(path[1:].split("/"))
        cells[shared, unit, state, path if path is not None else f"cgroup {cgroup}"].append((type_path, file, size))
    fitted = []
    left = Counter(budgets)
    for (shared, unit, state, label), rows in sorted(cells.items(), key=lambda item: (item[0][0], item[0][3],
                                                                                     item[0][2])):
        key = shared, unit, state
        measured = sum(size for _, _, size in rows)
        excess = max(0, measured - left[key])
        if excess:
            notes["reductions"].append(dict(part=f"{names[shared]}, unit {label}, {state}", budget=left[key],
                                            census_sum=measured, excess=excess))
        left[key] -= measured - excess
        for type_path, file, size in sorted(rows, key=lambda row: (-row[2], display_path(row[1]), row[0])):
            reduced = min(size, excess)
            excess -= reduced
            fitted.append((type_path, file, unit, state, size - reduced, reduced))
    return fitted, +left


def path_nodes(tree, part):
    """Return a function giving the tree's node at a path of names, adding what is missing."""
    nodes, index = hierarchy_paths(tree), hierarchy_index(tree)

    def node(path):
        if path not in nodes:
            nodes[path] = intern_path(tree, index, (part(path[-1]),), parent=node(path[:-1]))
        return nodes[path]

    return node


def merge(model, census, census_date=None):
    check_model(model)
    blocks = builder_blocks(model)
    timestamp = census_date or census.get("captured_at")
    if timestamp is None:
        raise ValueError("census has no captured_at timestamp; supply --census-date")
    date = parse_census_date(timestamp)
    census = normalize_source_json(census)
    if "folios" not in census:
        raise ValueError("census has no folios section; run census.py with --folios")
    notes = census_notes()
    slab = census_rows(census, notes)
    filesystems = Filesystems(census["superblocks"], notes)
    dimensions = {d["id"]: d for d in model["dimensions"]}
    type_tree = dimensions["type"]["hierarchies"][0]
    old_file = dimensions["file"]["hierarchies"][0]

    mapped_names = {}
    for device, inode, name in model["diagnostics"]["mapped_paths"].values():
        if device in filesystems.devices:
            mapped_names[filesystems.devices[device], inode] = name.removesuffix(" (deleted)").rpartition("/")[2]
    facts, census_files = folio_facts(census, filesystems, mapped_names)

    file_tree = hierarchy("file", old_file["label"], old_file["key"], old_file["direct_label"])
    file_nodes = {}
    translate = snapshot_files(model, filesystems, census_files)
    moved = {}

    def file_node(path):
        return intern_path(file_tree, file_nodes, path)

    def move(node):
        if node not in moved:
            moved[node] = file_node(translate(node))
        return moved[node]

    type_nodes = hierarchy_paths(type_tree)
    type_paths = {node: path for path, node in type_nodes.items()}
    new_type_nodes = hierarchy_index(type_tree)

    def type_node(path):
        if path not in type_nodes:
            if path[:-1] not in type_nodes:
                raise ValueError(f"type hierarchy: missing builder path {path[:-1]!r}")
            part = Generated(path[-1], "remainder" if path == UNKNOWN_CACHE else None)
            node = intern_path(type_tree, new_type_nodes, (part,), parent=type_nodes[path[:-1]])
            type_nodes[path] = node
            type_paths[node] = path
            if path in TYPE_HINTS:
                type_tree.setdefault("hints", {})[str(node)] = TYPE_HINTS[path]
            if path == UNKNOWN_CACHE:
                type_tree.setdefault("notes", {})[str(node)] = REMAINDER_NOTE
        return type_nodes[path]

    cache = blocks["Unmapped disk cache"]
    for block in model["blocks"]:
        for factor in block["factors"]:
            if "file" in factor["dimensions"] and block is not cache:
                i = factor["dimensions"].index("file")
                factor["columns"][i] = [move(node) for node in factor["columns"][i]]

    # Unmapped pages per (class, unit, state), as the snapshot counted them.
    unit_paths = {node: path for path, node in hierarchy_paths(dimensions["unit"]["hierarchies"][0]).items()}
    state_paths = {node: path[-1] for path, node in hierarchy_paths(dimensions["state"]["hierarchies"][0]).items()
                   if path}
    # A cgroup or state the snapshot never counted has no node yet.
    unit_node = path_nodes(dimensions["unit"]["hierarchies"][0],
                           lambda name: NO_CGROUP if name == NO_CGROUP.name else Captured(name))
    state_node = path_nodes(dimensions["state"]["hierarchies"][0], Generated)
    process_tree = dimensions["process"]["hierarchies"][0]
    nobody = {value for value, node in enumerate(process_tree["leaf"]) if process_tree["name"][node] == "<none>"}
    ram = hierarchy_paths(dimensions["location"]["hierarchies"][0])["RAM",]
    budgets = Counter()
    cells = {}  # The process column value of each cell's rows.
    rows = {}

    def add(table, key, fair, represented):
        old = table.get(key, (0, 0))
        table[key] = old[0] + fair, old[1] + represented

    def budget(shared, unit, state, process, fair, represented):
        if fair != represented:
            raise ValueError("unmapped pages differ between the accountings")
        key = shared, unit_paths[unit], state_paths[state]
        budgets[key] += fair
        cells[key] = process

    # The disk block's mapped pages that pagemap did not show have no file.
    unidentified = file_node((UNIDENTIFIED,))
    for (location, unit, process, state), fair, represented in factor_rows(cache["factors"][0]):
        if process in nobody:
            budget(DISK, unit, state, process, fair, represented)
        else:
            add(rows, (type_node(DISK), location, unit, process, unidentified, state), fair, represented)

    measured = {}
    factor = blocks["Measured"]["factors"][0]
    dims = factor["dimensions"]
    t, u, p, st = (dims.index(dim) for dim in ("type", "unit", "process", "state"))
    for key, fair, represented in factor_rows(factor):
        if type_paths[key[t]] == SHMEM and key[p] in nobody:
            budget(SHMEM, key[u], key[st], key[p], fair, represented)
        else:
            add(measured, key, fair, represented)

    fitted, left = fit_cells(facts, budgets, {DISK: "disk cache", SHMEM: "in-memory files"}, notes)
    nobody_value = min(nobody)
    lowered = Counter()  # The bytes taken off each row.
    for type_path, file, unit, state, size, reduced in fitted:
        table = measured if type_path == SHMEM else rows
        key = (type_node(type_path), ram, unit_node(unit or (NO_CGROUP.name,)), nobody_value, file_node(file),
               state_node((state,)))
        add(table, key, size, size)
        if reduced:
            lowered[key] += reduced
    for (shared, unit, state), size in left.items():
        table = measured if shared == SHMEM else rows
        type_path = SHMEM if shared == SHMEM else UNKNOWN_CACHE
        add(table, (type_node(type_path), ram, unit_node(unit), cells[shared, unit, state], unidentified,
                    state_node((state,))), size, size)
    dimension_ids = MODEL_FACTORS["Measured"][0]
    for block, table in ((cache, rows), (blocks["Measured"], measured)):
        factor = make_factor(dimension_ids, table)
        if any(key in lowered for key in table):
            factor["reduced"] = [lowered[key] for key in table]
        block["factors"] = [factor]

    slab_block = blocks["Slab"]
    unresolved_directory_bytes = 0
    rows = {}
    budgets = defaultdict(Counter)
    for key, fair, represented in factor_rows(slab_block["factors"][1]):
        typ = type_paths[key[0]]
        if typ[:2] == SLAB and len(typ) == 3 and typ[-1] in slab:
            budgets[typ[-1]].update(fair=fair, represented=represented)
        else:
            rows[key] = (fair, represented)
    for cache_name, files in sorted(slab.items()):
        files, diff = fit_shared_budget(
            files, [budgets[cache_name][account] for account in ("fair", "represented")],
            f"Slab {cache_name}", lambda file: f"{file[0].name} {cache_name}", notes,
        )
        typ = (*SLAB, cache_name)
        unresolved_directory_bytes += sum(size for file, size in files.items()
                                          if file[-1] == UNRESOLVED_DIRECTORY)
        for file, size in files.items():
            if size:
                rows[type_node(typ), file_node(file)] = (size, size)
        if any(diff):
            rows[type_node(typ), unidentified] = diff
    slab_block["factors"][1] = make_factor(("type", "file"), rows)
    for sid, sb in filesystems.supers.items():
        if entry := file_nodes.get((0, filesystems.names[sid].name)):
            file_tree.setdefault("notes", {})[str(entry[1])] = superblock_note(sb)
    file_tree.setdefault("notes", {})[str(unidentified)] = REMAINDER_NOTE
    dimensions["file"]["hierarchies"][0] = file_tree
    # The builder's records of mapped files name nodes of its File tree.
    del model["diagnostics"]["mapped_paths"], model["diagnostics"]["mapped_devices"]
    dentry = hierarchy_paths(type_tree).get((*SLAB, "dentry"))
    if dentry is not None:
        type_tree.setdefault("hints", {})[str(dentry)] = ["file"]
    description = f"Cached files listed {date.isoformat()} at {parse_timestamp(census['folios']['started_at']):%H:%M}"
    if notes["unknown_object_sizes"]:
        description += "; unknown kernel object sizes: " + ", ".join(sorted(notes["unknown_object_sizes"]))
    unknown = []
    if count := sum(notes["unresolved_inode_paths"].values()):
        unknown.append(f"files: {count} ({human_size(sum(notes['unresolved_inode_bytes'].values()))})")
    if count := sum(notes["unresolved_directory_paths"].values()):
        unknown.append(f"folders: {count} ({human_size(unresolved_directory_bytes)})")
    if unknown:
        description += "; location unknown for " + ", ".join(unknown)
    if notes["noncanonical_mounts"]:
        description += "; unusual mounts: " + ", ".join(sorted(notes["noncanonical_mounts"]))
    for key, label in (("stale_mount_paths", "paths that changed while being read"),
                       ("duplicate_directory_paths", "folders listed twice")):
        if notes[key]:
            description += f"; {label}: " + ", ".join(
                f"{fs} ({count})" for fs, count in sorted(notes[key].items()))
    if notes["rejections"]:
        model.setdefault("diagnostics", {})["census_rejections"] = notes["rejections"]
        description += f"; kernel cache file lists ignored as inconsistent: {len(notes['rejections'])}"
    if notes["reductions"]:
        model.setdefault("diagnostics", {})["census_reductions"] = notes["reductions"]
    model["provenance"].append(description)
    check_model(model)
    for rejection in notes["rejections"]:
        accounting = f" ({rejection['accounting']})" if "accounting" in rejection else ""
        print(f"warning: {rejection['part']}: {rejection['reason']}; "
              f"{rejection['check']}{accounting}: budget {rejection['budget']}, "
              f"census sum {rejection['census_sum']}, excess {rejection['excess']} "
              f"{rejection['units']}", file=sys.stderr)
    for reduction in notes["reductions"]:
        print(f"note: {reduction['part']}: budget {reduction['budget']}, census sum {reduction['census_sum']}, "
              f"excess {reduction['excess']} bytes taken off the largest rows", file=sys.stderr)
    return model


def read(model, census, census_date=None):
    with gzip.open(model, "rt", encoding="utf-8") as source, open(census, encoding="utf-8") as later:
        return merge(load_model(source), json.load(later), census_date)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model")
    parser.add_argument("census")
    parser.add_argument("output")
    parser.add_argument("--census-date", help="ISO-8601 date or zoned datetime for a census without captured_at")
    args = parser.parse_args()
    try:
        model = read(args.model, args.census, args.census_date)
    except ValueError as exc:
        parser.error(str(exc))
    with gzip.open(args.output, "xt", encoding="utf-8") as output:
        dump_model(model, output)
    print("Census merge validated")


if __name__ == "__main__":
    main()
