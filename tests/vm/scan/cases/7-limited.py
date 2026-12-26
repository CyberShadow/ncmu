
# Criterion 9: what is shown where the page scan is not possible.
UNREAD = "The limited view could not tell which process this memory belongs to."
NOT_ROOT = UNREAD + " Without root, other users' processes cannot be read."
UNNAMED = "The limited view cannot tell which files hold this memory."
HIDDEN = "Limited view: physical page numbers are hidden on this system"


def limited(name, headline, run, unread=UNREAD):
    """`run` gives the command that runs the ncmu command it is given."""
    return limitation(name, run("{}"), {headline: []},
                      explained={unread: ["process:<unknown>", "program:<unknown>"],
                                 UNNAMED: ["file:<not identified>"]},
                      full=False)


NOT_REAL = "runuser -u nobody -- unshare --user --map-root-user "
nobody = limited("nobody", "Limited view: run with sudo for files and all processes",
                 lambda ncmu: f"runuser -u nobody -- {ncmu}", NOT_ROOT)
hidden = limited("hidden", HIDDEN, lambda ncmu: f"capsh --drop=cap_sys_admin -- -c '{ncmu}'")
nokpage = limited("nokpage", "Limited view: /proc/kpageflags cannot be read",
        lambda ncmu: f"unshare -m sh -c 'mount --bind /dev/null /proc/kpageflags && {ncmu}'")
# Root in a user namespace of its own, which is not root: a container of an
# unprivileged user.
userns = limited("userns", HIDDEN, lambda ncmu: NOT_REAL + ncmu)
# The counters of the cgroup tree's root, there and unreadable: an obstacle to
# the full scan, not a tree without counters. The services below are read.
NO_DAC = "capsh --drop=cap_dac_override,cap_dac_read_search -- -c"
machine.succeed("touch /tmp/unreadable && chmod 000 /tmp/unreadable")
unread = limited("unread-counters", "Limited view: /sys/fs/cgroup/memory.stat cannot be read",
                 lambda ncmu: "unshare -m sh -c 'mount --bind /tmp/unreadable /sys/fs/cgroup/memory.stat && "
                 f"{NO_DAC} \"{ncmu}\"'")
show(f"{GUEST}/check.py lacks {unread} 'unit:<service not identified>'")
# Root that may read the fixtures' processes puts them under their services, and
# so does each cached file under its own; the others cannot read them, and name
# none of them. Where one file alone is unreadable, root reads them all.
HELD_HERE = "/run/fixtures/{private,thp,files,unmapped,shared_b}.json"
for path in (hidden, nokpage, unread):
    fixtures("limited", path, HELD_HERE)
for path in (nobody, userns):
    fixtures("limited-unlisted", path, HELD_HERE)
