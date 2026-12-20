"""Invariants, timestamp parsing and model text encoding shared by the model builder and merge."""

from collections import Counter
from datetime import date, datetime, timedelta, timezone
import json
import re


STRUCTURAL_NAMES = {
    "<own mappings>", "<direct charges>", "<direct attribution>", "<root cgroup>",
    "<deleted, still open>", "<block device buffers>",
}
STRUCTURAL_PATTERN = re.compile(r"<(?:device [0-9]+:[0-9]+|inode [0-9]+)>")
ROLES = ("remainder", "outside", "pruned")
DATE = r"([0-9]{4})-([0-9]{2})-([0-9]{2})"
TIMESTAMP = re.compile(
    DATE + r"T([0-9]{2}):([0-9]{2}):([0-9]{2})(?:\.([0-9]+))?"
    r"(Z|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])"
)
TEXT_ESCAPES = {ord("%"): "%25",
                **{0xDC00 + byte: f"%{byte:02X}" for byte in range(0x80, 0x100)}}
TEXT_ESCAPE = re.compile(r"%(25|[89A-F][0-9A-F])?")


def encode_text(value):
    encoded = value.translate(TEXT_ESCAPES)
    encoded.encode("utf-8")
    return encoded


def decode_text(value):
    value.encode("utf-8")

    def unescape(match):
        byte = match[1]
        if byte is None:
            raise ValueError(f"invalid model text escape at offset {match.start()}")
        return "%" if byte == "25" else chr(0xDC00 + int(byte, 16))

    return TEXT_ESCAPE.sub(unescape, value)


def map_model_text(value, transform):
    if isinstance(value, str):
        return transform(value)
    if isinstance(value, dict):
        return {transform(key) if isinstance(key, str) else key: map_model_text(item, transform)
                for key, item in value.items()}
    if isinstance(value, (list, tuple)):
        return [map_model_text(item, transform) for item in value]
    if value is None or isinstance(value, (bool, int, float)):
        return value
    raise TypeError(f"unsupported model value type: {type(value).__name__}")


def encode_model_text(value):
    return map_model_text(value, encode_text)


def decode_model_text(value):
    return map_model_text(value, decode_text)


def dump_model(model, stream):
    json.dump(encode_model_text(model), stream, separators=(",", ":"), ensure_ascii=True)


def load_model(stream):
    return decode_model_text(json.load(stream))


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


def check_generated_name(name, role, path):
    assert role in (None, "normal", *ROLES), ("invalid role", path, role)
    assert (
        role in ROLES
        or name in STRUCTURAL_NAMES
        or STRUCTURAL_PATTERN.fullmatch(name)
        or (role == "normal" and not (name.startswith("<") and name.endswith(">")))
    ), ("unclassified generated name", path)


def check_amounts(node, path):
    size = node["bytes"]
    types = node["types"]
    assert type(size) is int and size >= 0, ("invalid byte total", path)
    assert all(type(value) is int and value >= 0 for value in types.values()), (
        "invalid composition", path)
    assert sum(types.values()) == size, ("composition differs from byte total", path)
    rss = node.get("rss_bytes", 0)
    assert type(rss) is int and rss >= 0, ("invalid RSS", path)


def check_siblings(names, path):
    seen = set()
    for name in names:
        assert name not in seen, ("duplicate sibling name", (*path, name))
        seen.add(name)


def check_tree(node, parent_path=(), *, finalize=False):
    name = node["name"]
    path = (*parent_path, name)
    role = node.get("role")
    assert "role" not in node or role in ROLES, (
        "invalid role", path, role)
    if role == "pruned":
        count = node.get("count")
        assert type(count) is int and count > 0, ("invalid pruned count", path, count)
    else:
        assert "count" not in node, ("count on a non-pruned node", path)
    if "_generated" in node:
        decision = node["_generated"]
        check_generated_name(name, decision, path)
        assert role == (decision if decision in ROLES else None), ("generated role mismatch", path)
    check_amounts(node, path)
    if children := node.get("children"):
        check_siblings((child["name"] for child in children), path)
        composition = Counter()
        for child in children:
            check_tree(child, path, finalize=finalize)
            composition.update(child["types"])
        assert sum(child["bytes"] for child in children) == node["bytes"], (
            "child byte total differs from parent", path)
        assert composition == Counter(node["types"]), ("child composition differs from parent", path)
    if finalize:
        node.pop("_generated", None)


def check_model(model, *, finalize=False):
    version = model.get("schema_version")
    assert type(version) is int and version == 2, "expected model schema_version 2"
    parse_timestamp(model.get("captured_at"))
    provenance = model.get("provenance")
    assert isinstance(provenance, list) and all(isinstance(item, str) for item in provenance), (
        "expected provenance to be a list of strings")
    for perspective, axes in model["trees"].items():
        for axis, root in axes.items():
            check_tree(root, (perspective, axis), finalize=finalize)
