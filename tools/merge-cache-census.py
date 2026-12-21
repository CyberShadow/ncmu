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
    MODEL_FACTORS, Decorated, Generated, captured, check_model, dump_model, factor_rows,
    hierarchy_index, hierarchy_paths, intern_path, load_model, make_factor, normalize_source_json,
    parse_census_date,
)

SLAB = ("Kernel", "Object caches (slab)")
DISK = ("Cached files", "File data")
REMAINDER = "<not identified>"
PATH_DEPTH = 4096  # Matches the visit limit in cache-census/census.py.


UNIDENTIFIED = Generated(REMAINDER, "remainder")
UNRESOLVED_DIRECTORY = Generated("<unresolved directory>", "remainder")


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
    note = f"Superblock {sb['superblock']}, device {sb['device']}."
    points = sorted({mount["point"] for mount in sb["mounts"]}, key=lambda p: (len(p), p))
    if points:
        note += " Mounted at " + ", ".join(points[:3])
        note += f" and {len(points) - 3} more." if len(points) > 3 else "."
        note += " Paths below start at the filesystem root."
    return note


def census_rows(census, notes):
    census = normalize_source_json(census)
    disk = {}
    disk_parts = defaultdict(dict)
    slab = defaultdict(dict)
    page = census["page_size"]
    supers = {r["superblock"]: r for r in census["superblocks"]}
    names = {sid: Generated(label) for sid, label in superblock_labels(census["superblocks"]).items()}
    mounts = {sid: recorded_roots(sb["mounts"], names[sid].name, notes["noncanonical_mounts"])
              for sid, sb in supers.items()}
    recorded_points = {sid: tuple(mount["point"].rstrip("/") for mount in sb["mounts"])
                       for sid, sb in supers.items()}

    def locate(sid, path):
        if path is None:
            return {None}, True
        roots, unusable = mounts[sid]
        return candidate_locations(path, roots, names[sid].name, unusable, notes["stale_mount_paths"],
                                   recorded_points[sid])

    top = Counter()
    for row in census["top_inodes"]:
        if row["kind"] != "disk":
            continue
        sid, root = row["superblock"], row["btrfs_root"]
        measured = row["pages"] * page
        if measured and root is not None:
            declared_roots = supers[sid]["btrfs_roots"]
            if root not in declared_roots and str(root) not in declared_roots:
                raise ValueError(f"{names[sid].name}: top inode {row['inode']} has {measured} bytes "
                                 f"for undeclared Btrfs root {root}")
        candidates, unplaceable = locate(sid, row["path"])
        suffix = f" [{row['inode']}:{row['generation']}]"
        if not unplaceable and len(candidates) == 1:
            source = next(iter(candidates))
            file = ((names[sid], *captured(*source[:-1]), Decorated(source[-1], suffix))
                    if source else (names[sid], Generated(suffix[1:])))
            notes["exact_inode_paths"][names[sid].name] += 1
            notes["exact_inode_bytes"][names[sid].name] += measured
        else:
            prefix = (names[sid], Generated(f"Subvolume {root}")) if root is not None else (names[sid],)
            file = (*prefix, Generated("<unresolved path>" + suffix, "remainder"))
            notes["unplaced_inode_rows"][names[sid].name] += 1
            notes["unplaced_inode_bytes"][names[sid].name] += measured
            if row["path"] is not None:
                notes["unresolved_inode_bytes"][names[sid].name] += measured
                notes["unresolved_inode_paths"][names[sid].name] += 1
        key = DISK, file
        part_rows = disk_parts[sid]
        part_rows[key] = part_rows.get(key, 0) + measured
        top[sid, root] += measured
    for sid, sb in supers.items():
        if sb["kind"] != "disk":
            continue
        fs = names[sid]
        try:
            meta = sb["btrfs_tree_pages_in_list"] * page
            data = remaining(sb["pages"] * page, meta, f"{fs.name} page cache")
            part_rows = disk_parts[sid]
            part_rows[("Cached files", "Btrfs metadata"), (fs, Generated("<metadata>"))] = meta
            roots = {int(root): pages * page for root, pages in sb["btrfs_roots"].items()}
            roots[None] = remaining(data, sum(roots.values()), f"{fs.name} file data")
            for root, size in roots.items():
                prefix = (fs, Generated(f"Subvolume {root}")) if root is not None else (fs,)
                label = fs.name if root is None else f"{fs.name} Subvolume {root}"
                part_rows[DISK, (*prefix, UNIDENTIFIED)] = remaining(
                    size, top[sid, root], f"{label} file data")
        except BudgetExceeded as exc:
            reject(notes, f"{fs.name} disk cache", exc.figures)
        else:
            disk.update(part_rows)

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
    return disk, slab


def census_notes():
    return dict(rejections=[], unknown_object_sizes=set(), noncanonical_mounts=set(),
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


def merge(model, census, census_date=None):
    check_model(model)
    blocks = builder_blocks(model)
    timestamp = census_date or census.get("captured_at")
    if timestamp is None:
        raise ValueError("census has no captured_at timestamp; supply --census-date")
    date = parse_census_date(timestamp)
    notes = census_notes()
    disk, slab = census_rows(census, notes)
    dimensions = {d["id"]: d for d in model["dimensions"]}
    type_tree = dimensions["type"]["hierarchies"][0]
    file_tree = dimensions["file"]["hierarchies"][0]
    type_nodes = hierarchy_paths(type_tree)
    file_nodes = hierarchy_index(file_tree)
    type_paths = {node: path for path, node in type_nodes.items()}
    new_type_nodes = hierarchy_index(type_tree)

    def encode(type_path, file_path):
        if type_path not in type_nodes:
            if type_path != ("Cached files", "Btrfs metadata") or ("Cached files",) not in type_nodes:
                raise ValueError(f"type hierarchy: missing builder path {type_path!r}")
            node = intern_path(type_tree, new_type_nodes, (Generated("Btrfs metadata"),),
                               parent=type_nodes["Cached files",])
            type_nodes[type_path] = node
            type_tree.setdefault("hints", {})[str(node)] = ["file"]
        return type_nodes[type_path], intern_path(file_tree, file_nodes, file_path)

    cache = blocks["Unmapped disk cache"]
    disk, diff = fit_shared_budget(disk, cache["totals"], "Unmapped disk cache",
                                   lambda key: f"{key[1][0].name} disk cache", notes)
    rows = {encode(typ, file): (size, size) for (typ, file), size in disk.items() if size}
    if any(diff):
        rows[encode(DISK, (UNIDENTIFIED,))] = diff
    cache["factors"][1] = make_factor(("type", "file"), rows)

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
                rows[encode(typ, file)] = (size, size)
        if any(diff):
            rows[encode(typ, (UNIDENTIFIED,))] = diff
    slab_block["factors"][1] = make_factor(("type", "file"), rows)
    census = normalize_source_json(census)
    labels = superblock_labels(census["superblocks"])
    for sb in census["superblocks"]:
        if entry := file_nodes.get((0, labels[sb["superblock"]])):
            file_tree.setdefault("notes", {})[str(entry[1])] = superblock_note(sb)
    dentry = hierarchy_paths(type_tree).get((*SLAB, "dentry"))
    if dentry is not None:
        type_tree.setdefault("hints", {})[str(dentry)] = ["file"]
    description = f"cache census {date.isoformat()} (measured bytes)"
    if notes["unknown_object_sizes"]:
        description += "; unavailable census object sizes: " + ", ".join(sorted(notes["unknown_object_sizes"]))
    if notes["unresolved_inode_paths"] or notes["unresolved_directory_paths"]:
        description += (f"; unresolved mount paths: {sum(notes['unresolved_inode_paths'].values())} inodes "
                        f"({sum(notes['unresolved_inode_bytes'].values())} bytes), "
                        f"{sum(notes['unresolved_directory_paths'].values())} directory rankings "
                        f"({unresolved_directory_bytes} bytes in unresolved directory rows)")
    if notes["noncanonical_mounts"]:
        description += "; non-canonical mounts: " + ", ".join(sorted(notes["noncanonical_mounts"]))
    for key, label in (("stale_mount_paths", "live mount-root paths"),
                       ("duplicate_directory_paths", "duplicate live directory rankings")):
        if notes[key]:
            description += f"; unplaced {label}: " + ", ".join(
                f"{fs} ({count})" for fs, count in sorted(notes[key].items()))
    if notes["rejections"]:
        model.setdefault("diagnostics", {})["census_rejections"] = notes["rejections"]
        description += f"; {len(notes['rejections'])} census parts rejected"
    model["provenance"].append(description)
    check_model(model)
    for rejection in notes["rejections"]:
        accounting = f" ({rejection['accounting']})" if "accounting" in rejection else ""
        print(f"warning: {rejection['part']}: {rejection['reason']}; "
              f"{rejection['check']}{accounting}: budget {rejection['budget']}, "
              f"census sum {rejection['census_sum']}, excess {rejection['excess']} "
              f"{rejection['units']}", file=sys.stderr)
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
