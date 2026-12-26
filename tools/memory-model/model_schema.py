"""Invariants, timestamp parsing and model text encoding shared by the model builder and merge."""

from dataclasses import dataclass
from datetime import date, datetime, timedelta, timezone
import json
import re


ROLES = ("remainder", "outside", "pruned")
DATE = r"([0-9]{4})-([0-9]{2})-([0-9]{2})"
TIMESTAMP = re.compile(
    DATE + r"T([0-9]{2}):([0-9]{2}):([0-9]{2})(?:\.([0-9]+))?"
    r"(Z|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])"
)
BYTE_ESCAPES = {0xDC00 + byte: f"%{byte:02X}" for byte in range(0x80, 0x100)}
TEXT_ESCAPES = {ord("%"): "%25", **BYTE_ESCAPES}
TEXT_ESCAPE = re.compile(r"%(25|[89A-F][0-9A-F])?")


def normalize_source_text(value):
    return value.encode("utf-8", "surrogateescape").decode("utf-8", "surrogateescape")


def require_canonical_text(value):
    if normalize_source_text(value) != value:
        raise ValueError("non-canonical model text: escaped bytes form valid UTF-8")


def encode_text(value):
    require_canonical_text(value)
    return value.translate(TEXT_ESCAPES)


def decode_text(value):
    value.encode("utf-8")

    def unescape(match):
        byte = match[1]
        if byte is None:
            raise ValueError(f"invalid model text escape at offset {match.start()}")
        return "%" if byte == "25" else chr(0xDC00 + int(byte, 16))

    decoded = TEXT_ESCAPE.sub(unescape, value)
    require_canonical_text(decoded)
    return decoded


def map_model_text(value, transform):
    if isinstance(value, str):
        return transform(value)
    if isinstance(value, dict):
        result = {}
        for key, item in value.items():
            name = transform(key) if isinstance(key, str) else key
            if name in result:
                raise ValueError(f"duplicate object key after text conversion: {name!r}")
            result[name] = map_model_text(item, transform)
        return result
    if isinstance(value, (list, tuple)):
        return [map_model_text(item, transform) for item in value]
    if value is None or isinstance(value, (bool, int, float)):
        return value
    raise TypeError(f"unsupported model value type: {type(value).__name__}")


def normalize_source_json(value):
    return map_model_text(value, normalize_source_text)


def encode_model_text(value):
    return map_model_text(value, encode_text)


def dump_model(model, stream):
    json.dump(encode_model_text(model), stream, separators=(",", ":"), ensure_ascii=True)


class ObjectPairs(list):
    pass


def json_member(path, key):
    if re.fullmatch(r"[A-Za-z_][A-Za-z_0-9]*", key):
        return f"{path}.{key}"
    return f"{path}[{json.dumps(key, ensure_ascii=True)}]"


def load_model(stream):
    def decode(value, path):
        if isinstance(value, ObjectPairs):
            result = {}
            for raw_key, item in value:
                key_path = json_member(path, raw_key)
                key = decode(raw_key, key_path)
                require(key not in result, key_path, "duplicate JSON key")
                result[key] = decode(item, key_path)
            return result
        if isinstance(value, list):
            return [decode(item, f"{path}[{i}]") for i, item in enumerate(value)]
        if isinstance(value, str):
            try:
                return decode_text(value)
            except ValueError as exc:
                raise ValueError(f"{path}: {exc}") from exc
        return value

    return decode(json.load(stream, object_pairs_hook=ObjectPairs), "$")


def display_text(value):
    return value.translate(BYTE_ESCAPES)


def parse_timestamp(value):
    match = TIMESTAMP.fullmatch(value) if isinstance(value, str) else None
    if match is None:
        raise ValueError("expected YYYY-MM-DDTHH:MM:SS[.fraction](Z|±HH:MM)")
    *fields, fraction, zone = match.groups()
    microsecond = int((fraction or "").ljust(6, "0")[:6])
    if zone == "Z":
        tz = timezone.utc
    else:
        offset = timedelta(hours=int(zone[1:3]), minutes=int(zone[4:6]))
        tz = timezone(offset if zone[0] == "+" else -offset)
    return datetime(*map(int, fields), microsecond=microsecond, tzinfo=tz)


def parse_census_date(value):
    if isinstance(value, str) and (match := re.fullmatch(DATE, value)):
        return date(*map(int, match.groups()))
    return parse_timestamp(value).date()


DIMENSIONS = (
    ("type", "Type"), ("location", "Location"), ("unit", "Unit"),
    ("process", "Process"), ("file", "File"), ("state", "State"),
)
ACCOUNTS = ("fair", "represented")


@dataclass(frozen=True)
class Captured:
    text: str
    role = count = None

    @property
    def name(self):
        return self.text


@dataclass(frozen=True)
class Generated:
    name: str
    role: str | None = None
    count: int | None = None


@dataclass(frozen=True)
class Decorated:
    text: str
    suffix: str
    role = count = None

    @property
    def name(self):
        return self.text + self.suffix


@dataclass(frozen=True)
class Loaded:
    name: str


def captured(*texts):
    return tuple(map(Captured, texts))


def generated(*names):
    return tuple(map(Generated, names))


def display_path(path):
    return tuple(part.name for part in path)


RAM = generated("RAM")
SHMEM_TYPE = "In-memory files (tmpfs, shm)"
SWAP = generated("Swap")
SWAP_PLACEMENT = {"Compressed in RAM": None, "On swap device": None,
                  "<not attributed>": "remainder"}
MODEL_FACTORS = {
    "Measured": (tuple(dim for dim, _ in DIMENSIONS),),
    "Unmapped disk cache": (("location", "unit", "process", "state"), ("type", "file")),
    "Slab": (("location", "unit", "process", "state"), ("type", "file")),
    "vmalloc": (("location", "unit", "process", "state", "file"), ("type",)),
    "Logical swap": (("type", "process", "file", "state"), ("location", "unit")),
}


def require(condition, path, message):
    if not condition:
        raise ValueError(f"{path}: {message}")


def check_fields(value, path, required, optional=None):
    require(type(value) is dict, path, "expected object")
    allowed = required | (optional or {})
    for key in value:
        require(key in allowed, f"{path}.{key}", "unknown field")
    for key, types in required.items():
        require(key in value, f"{path}.{key}", "missing required field")
        kinds = types if isinstance(types, tuple) else (types,)
        require(type(value[key]) in kinds, f"{path}.{key}", "unexpected field type")
    for key, types in (optional or {}).items():
        if key in value:
            kinds = types if isinstance(types, tuple) else (types,)
            require(type(value[key]) in kinds, f"{path}.{key}", "unexpected field type")


def check_names(values, path):
    for i, value in enumerate(values):
        require(type(value) is str, f"{path}[{i}]", "expected string")


def check_node_key(value, size, path):
    bound = str(size)
    require(type(value) is str and (len(value), value) < (len(bound), bound)
            and re.fullmatch(r"0|[1-9][0-9]*", value) is not None,
            path, "node ID out of range")


def check_model(model):
    check_fields(model, "$", dict(schema_version=int, captured_at=str,
                                 provenance=list, dimensions=list, blocks=list, processes=dict),
                 dict(diagnostics=dict))
    require(model["schema_version"] == 3, "$.schema_version", "expected 3")
    try:
        parse_timestamp(model["captured_at"])
    except ValueError as exc:
        raise ValueError(f"$.captured_at: {exc}") from exc
    check_names(model["provenance"], "$.provenance")
    reference_totals = dict(rss_bytes=0, swap_ref_bytes=0)
    for pid, process in model["processes"].items():
        path = f"$.processes[{pid!r}]"
        require(type(pid) is str and re.fullmatch(r"[1-9][0-9]*", pid) is not None,
                path, "expected decimal PID key")
        check_fields(process, path, dict(program=str, comm=str, ppid=int,
                                        uid=(int, type(None)), unit=str, rss_bytes=int,
                                        swap_ref_bytes=int))
        for field in ("ppid", "rss_bytes", "swap_ref_bytes"):
            check_bytes(process[field], f"{path}.{field}")
        for field in reference_totals:
            reference_totals[field] += process[field]
            require(reference_totals[field] <= (1 << 63) - 1, f"{path}.{field}", "process reference total overflow")
        if process["uid"] is not None:
            require(process["uid"] >= 0, path + ".uid", "expected nonnegative integer")
    hierarchy_ids = {*dict(DIMENSIONS), "program"}
    sizes = {}
    location = None
    for d, dimension in enumerate(model["dimensions"]):
        path = f"$.dimensions[{d}]"
        check_fields(dimension, path, dict(id=str, label=str, hierarchies=list))
        dim = dimension["id"]
        require(dim not in sizes, path + ".id", "duplicate dimension")
        ids = ("process", "program") if dim == "process" else (dim,)
        require(len(dimension["hierarchies"]) == len(ids),
                path + ".hierarchies", f"expected {ids}")
        for h, (hierarchy, expected_id) in enumerate(zip(dimension["hierarchies"], ids)):
            prefix = f"{path}.hierarchies[{h}]"
            optional = dict(role=list, count=dict, leaf=(list, type(None)), notes=dict)
            if dim == "type":
                optional.update(hints=dict, kernel=dict)
            check_fields(hierarchy, prefix, dict(id=str, label=str, key=str, direct_label=str,
                                                 parent=list, name=list), optional)
            require(hierarchy["id"] == expected_id, prefix + ".id", f"expected {expected_id}")
            parents = hierarchy["parent"]
            names = hierarchy["name"]
            roles = hierarchy.get("role", [])
            require(len(parents) == len(names) and bool(parents),
                    prefix + ".name", "expected one name per node")
            require(len(roles) <= len(parents), prefix + ".role", "too many roles")
            check_names(names, prefix + ".name")
            require(names[0] == "", prefix + ".name[0]", "expected empty root name")
            require(type(parents[0]) is int and parents[0] == -1,
                    prefix + ".parent[0]", "expected root sentinel -1")
            siblings = set()
            for node, (parent, name) in enumerate(zip(parents[1:], names[1:]), 1):
                require(type(parent) is int and 0 <= parent < node,
                        f"{prefix}.parent[{node}]", "parent must precede child")
                require((parent, name) not in siblings, f"{prefix}.name[{node}]",
                        "duplicate sibling name")
                siblings.add((parent, name))
            for node, role in enumerate(roles):
                require(role is None or role in ROLES, f"{prefix}.role[{node}]", "unknown role")
            require(not roles or roles[0] is None, prefix + ".role[0]", "expected null root role")
            for node, count in hierarchy.get("count", {}).items():
                check_node_key(node, len(roles), f"{prefix}.count[{node}]")
                require(roles[int(node)] == "pruned" and type(count) is int and count > 0,
                        f"{prefix}.count[{node}]", "expected positive count for a pruned node")
            for node, role in enumerate(roles):
                require(role != "pruned" or str(node) in hierarchy.get("count", {}),
                        f"{prefix}.count[{node}]", "missing pruned count")
            for node, hints in hierarchy.get("hints", {}).items():
                hint_path = f"{prefix}.hints[{node}]"
                check_node_key(node, len(names), hint_path)
                require(type(hints) is list, hint_path, "expected array of hierarchy IDs")
                for i, hint in enumerate(hints):
                    require(type(hint) is str and hint in hierarchy_ids,
                            f"{hint_path}[{i}]", "unknown hierarchy")
            for field in ("kernel", "notes"):
                for node, text in hierarchy.get(field, {}).items():
                    text_path = f"{prefix}.{field}[{node}]"
                    check_node_key(node, len(names), text_path)
                    require(type(text) is str, text_path, "expected string")
            leaf = hierarchy.get("leaf")
            if leaf is not None:
                for i, node in enumerate(leaf):
                    require(type(node) is int and 0 <= node < len(parents),
                            f"{prefix}.leaf[{i}]", "node out of range")
            if dim == "location":
                require(leaf is None, prefix + ".leaf", "expected identity location mapping")
                location = check_location(hierarchy, roles, prefix)
            if dim == "process":
                require(leaf is not None, prefix + ".leaf", "expected explicit PID mapping")
            size = len(parents) if leaf is None else len(leaf)
            require(sizes.setdefault(dim, size) == size, prefix + ".leaf",
                    "hierarchies must cover the same column domain")
        if dim == "process":
            check_pid_mapping(dimension["hierarchies"], model["processes"], path)
    require(sizes.keys() == dict(DIMENSIONS).keys(), "$.dimensions", "wrong dimension set")
    reduced_total = 0
    for b, block in enumerate(model["blocks"]):
        path = f"$.blocks[{b}]"
        check_fields(block, path, dict(source=str, totals=list, factors=list))
        totals = block["totals"]
        require(len(totals) == 2, path + ".totals", "expected fair and represented")
        for i, total in enumerate(totals):
            check_bytes(total, f"{path}.totals[{i}]")
        seen = set()
        for f, factor in enumerate(block["factors"]):
            prefix = f"{path}.factors[{f}]"
            check_fields(factor, prefix, dict(dimensions=list, columns=list, fair=list, represented=list),
                         dict(reduced=list))
            dimensions, columns = factor["dimensions"], factor["columns"]
            rows = len(factor["fair"])
            require(bool(dimensions) and len(dimensions) == len(columns),
                    prefix + ".columns", "expected a column per dimension")
            for c, (dim, column) in enumerate(zip(dimensions, columns)):
                require(type(dim) is str and dim in sizes and dim not in seen, f"{prefix}.dimensions[{c}]",
                        "unknown or repeated dimension")
                seen.add(dim)
                require(type(column) is list, f"{prefix}.columns[{c}]", "expected array")
                require(len(column) == rows, f"{prefix}.columns[{c}]", "wrong row count")
                for i, value in enumerate(column):
                    value_path = f"{prefix}.columns[{c}][{i}]"
                    require(type(value) is int and 0 <= value < sizes[dim],
                            value_path, "value out of range")
                    if dim == "location":
                        require(value in location, value_path, "expected RAM or a Swap placement")
            cells = {}
            for row, key in enumerate(zip(*columns)):
                previous = cells.setdefault(key, row)
                require(previous == row, prefix + ".columns",
                        f"duplicate dimension tuple at rows {previous} and {row}")
            for account, total in zip(ACCOUNTS, totals):
                amounts = factor[account]
                require(len(amounts) == rows, f"{prefix}.{account}", "wrong row count")
                for i, amount in enumerate(amounts):
                    check_bytes(amount, f"{prefix}.{account}[{i}]")
                require(sum(amounts) == total, f"{prefix}.{account}", "sum differs from block total")
            if "reduced" in factor:
                # A lowered row has to be locatable in every hierarchy, or be a file of an
                # object cache, whose size by type the cache itself gives.
                require(len(dimensions) == len(sizes) or set(dimensions) == {"type", "file"},
                        prefix + ".reduced", "expected a factor of all dimensions, or of type and file")
                require(len(factor["reduced"]) == rows, prefix + ".reduced", "wrong row count")
                for i, amount in enumerate(factor["reduced"]):
                    reduced_path = f"{prefix}.reduced[{i}]"
                    check_bytes(amount, reduced_path)
                    reduced_total += amount
                    require(reduced_total <= (1 << 63) - 1, reduced_path, "model reduced total overflow")
        require(seen == sizes.keys(), path + ".factors", f"missing dimensions {sorted(sizes.keys() - seen)}")


def check_pid_mapping(hierarchies, processes, path):
    shared = []
    ordinary = {}
    for h, tree in enumerate(hierarchies):
        used_nodes = {}
        roles = tree.get("role", [])
        for i, node in enumerate(tree["leaf"]):
            entry = f"{path}.hierarchies[{h}].leaf[{i}]"
            role = roles[node] if node < len(roles) else None
            name = tree["name"][node]
            if role is None:
                pid = re.search(r" \(([1-9][0-9]*)\)$", name)
                require(pid is not None and pid[1] in processes, entry, "expected PID in processes")
                key = pid[1]
                require(name == f"{processes[key]['program']} ({key})", entry,
                        "PID name disagrees with processes")
                if h == 0:
                    previous = ordinary.setdefault(key, i)
                    require(previous == i, entry, f"PID {key} already has column value {previous}")
            else:
                key = None if role == "pruned" else name
            if role != "pruned":
                previous = used_nodes.setdefault(node, i)
                require(previous == i, entry, f"non-pruned node already mapped by column value {previous}")
            identity = role, key
            if h == 0:
                shared.append(identity)
            else:
                require(identity == shared[i], entry, "PID identity disagrees with Process leaf map")


def check_location(tree, roles, path):
    parents, names = tree["parent"], tree["name"]
    roots = {names[node]: node for node, parent in enumerate(parents) if parent == 0}
    require("RAM" in roots, path + ".name", "missing RAM location")
    allowed_values = set()
    for node, (parent, name) in enumerate(zip(parents[1:], names[1:]), 1):
        role = roles[node] if node < len(roles) else None
        if parent == 0:
            require(name in ("RAM", "Swap"), f"{path}.name[{node}]", "unknown location root")
            require(role is None, f"{path}.role[{node}]", "expected null location root role")
            if name == "RAM":
                allowed_values.add(node)
        else:
            require(parent == roots.get("Swap"), f"{path}.parent[{node}]",
                    "only Swap has placement children")
            require(name in SWAP_PLACEMENT, f"{path}.name[{node}]", "unknown swap placement")
            require(role == SWAP_PLACEMENT[name], f"{path}.role[{node}]", "invalid swap placement role")
            allowed_values.add(node)
    return allowed_values


def check_bytes(value, path):
    require(type(value) is int and value >= 0, path, "expected nonnegative integer bytes")


def hierarchy_node(hierarchy, value):
    leaf = hierarchy.get("leaf")
    return value if leaf is None else leaf[value]


def ancestor_at_top(hierarchy, node):
    while hierarchy["parent"][node] > 0:
        node = hierarchy["parent"][node]
    return node


def hierarchy(id_, label, key, direct_label="<direct>"):
    return dict(id=id_, label=label, key=key, direct_label=direct_label,
                parent=[-1], name=[""], role=[None], count={}, leaf=None)


def hierarchy_paths(tree):
    paths = [()]
    for parent, name in zip(tree["parent"][1:], tree["name"][1:]):
        paths.append((*paths[parent], name))
    return dict(zip(paths, range(len(paths))))


def hierarchy_index(tree):
    return {(parent, name): (Loaded(name), node)
            for node, (parent, name) in enumerate(zip(tree["parent"], tree["name"])) if node}


def intern_path(tree, index, path, parent=0):
    for part in path:
        if type(part) not in (Captured, Generated, Decorated):
            raise TypeError(f"{tree['id']} hierarchy: expected a typed path component, got {part!r}")
        key = parent, part.name
        if key in index:
            previous, node = index[key]
            if previous != part:
                raise ValueError(f"{tree['id']} hierarchy: conflicting captured/generated identities "
                                 f"at {display_path(path)!r}")
        else:
            node = len(tree["name"])
            index[key] = (part, node)
            tree["parent"].append(parent)
            tree["name"].append(part.name)
            roles = tree.setdefault("role", [])
            roles.extend([None] * (node - len(roles)))
            roles.append(part.role)
            if part.count is not None:
                tree.setdefault("count", {})[str(node)] = part.count
        parent = node
    return parent


def factor_rows(factor):
    return zip(zip(*factor["columns"]), factor["fair"], factor["represented"])


def make_factor(dimensions, rows):
    return dict(dimensions=list(dimensions),
                columns=[[key[i] for key in rows] for i in range(len(dimensions))],
                fair=[amounts[0] for amounts in rows.values()],
                represented=[amounts[1] for amounts in rows.values()])
