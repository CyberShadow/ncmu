# ncmu.kernel against real kernels:
#   nix build --impure -L -f tests/vm/kernel-reader.nix lts pinnedLatest latest
let
  inherit (import ../../tools/cache-census/pins.nix) stable unstable;
  # A git reference, so that only tracked files reach the store.
  probe = (builtins.getFlake "git+file://${toString ../..}").legacyPackages.x86_64-linux.kernelProbe;
  test = pkgs: kernelPackages:
    let shared = import ../../tools/cache-census/machine.nix { inherit pkgs kernelPackages; };
    in pkgs.testers.runNixOSTest {
      name = "ncmu-kernel-reader-${kernelPackages.kernel.version}";
      nodes.machine = {
        imports = [ shared.machine ];
        environment.systemPackages = [ probe ];
      };
      testScript = shared.setup + ''
        print(machine.succeed("uname -r"))
        print(machine.succeed("ncmu-kernel-probe check /ext4"))

        machine.succeed("strace -f -qq -e trace=open,openat,openat2,creat,ptrace,bpf,init_module,finit_module,delete_module -o /tmp/probe.trace ncmu-kernel-probe check /ext4")
        trace = machine.succeed("cat /tmp/probe.trace")
        assert '"/proc/kcore", O_RDONLY|O_CLOEXEC' in trace, trace
        assert '"/proc/kallsyms", O_RDONLY' in trace, trace
        writes = [line for line in trace.splitlines()
                  if any(flag in line for flag in ("O_WRONLY", "O_RDWR", "O_CREAT", "O_TRUNC", "creat("))]
        assert not writes, writes
        assert not any(call in trace for call in ("ptrace(", "bpf(", "_module(")), trace

        # Folders with known contents on the quiet filesystems. Their files'
        # dentries and inodes stay in memory, of which there is plenty.
        folders = []
        holders: list[str] = []
        for top in ("/ext4", "/btrfs", "/subvol"):
            machine.succeed(f"mkdir -p {top}/walk/a {top}/walk/b {top}/walk/empty")
            machine.succeed(f"for i in $(seq 20); do echo x > {top}/walk/a/f$i; done")
            machine.succeed(f"for i in $(seq 5); do ! stat {top}/walk/a/missing$i 2>/dev/null; done")
            machine.succeed(f"for i in $(seq 7); do echo x > {top}/walk/b/g$i; done")
            machine.succeed(f"ln {top}/walk/a/f1 {top}/walk/b/link")
            machine.succeed(f"echo x > {top}/walk/b/gone")
            # Removed only once it is held open, which lasts beyond the walks.
            held = f"/tmp/held-{len(holders)}"
            holders.append(machine.succeed(f"(exec < {top}/walk/b/gone; touch {held}; exec sleep infinity) > /dev/null 2>&1 & echo $!").strip())
            machine.wait_until_succeeds(f"test -e {held}")
            machine.succeed(f"rm {top}/walk/b/gone")
            folders += [f"{top}/walk", f"{top}/walk/a", f"{top}/walk/b", f"{top}/walk/empty"]
        # One below the mount at /.
        machine.succeed("mkdir -p /walk/c && touch /walk/c/1 /walk/c/2 /walk/c/3")
        folders.append("/walk/c")

        walked = machine.succeed("strace -f -qq -e trace=open,openat,openat2,creat,ptrace,bpf,init_module,finit_module,delete_module -o /tmp/walk.trace ncmu-kernel-probe walk 2 " + " ".join(folders))
        print(walked)
        trace = machine.succeed("cat /tmp/walk.trace")
        assert '"/proc/kcore", O_RDONLY|O_CLOEXEC' in trace, trace
        writes = [line for line in trace.splitlines()
                  if any(flag in line for flag in ("O_WRONLY", "O_RDWR", "O_CREAT", "O_TRUNC", "creat("))]
        assert not writes, writes
        assert not any(call in trace for call in ("ptrace(", "bpf(", "_module(")), trace
        print("one worker, for the time per object:")
        print(machine.succeed("ncmu-kernel-probe walk 1"))

        # A list that changes while it is followed may end with a gap, which what
        # is asserted below does not allow for. The descriptors that are held are
        # listed right after the walk.
        def walk_without_gaps(arguments):
            for _ in range(5):
                output = machine.succeed(f"ncmu-kernel-probe walk 2 {arguments} && echo held: && " + "{ find /proc/[0-9]*/fd -type l -printf '%l\\n' 2>/dev/null; true; }")
                walk, held = output.split("held:\n")
                print(walk)
                if not any(line.startswith("gap ") for line in walk.splitlines()):
                    return walk, held.splitlines()
            raise Exception("every walk had gaps")

        walked, links = walk_without_gaps(" ".join(folders))
        machine.succeed("kill -0 " + " ".join(holders))
        found = {}
        for line in walked.splitlines():
            if line.startswith("folder ") and not line.endswith(": not in the tree"):
                path, counts = line[len("folder "):].split(": ")
                dentries, inodes = counts.split(", ")
                found[path] = (int(dentries.split()[0]), int(inodes.split()[0]))
        for top in ("/ext4", "/btrfs", "/subvol"):
            walk, a, b = (found[f"{top}/walk{sub}"] for sub in ("", "/a", "/b"))
            # 20 files and 5 names that are not there; the other link, 7 files
            # and the removed one.
            assert (a[0], b[0]) == (25, 9), (top, found)
            # The file with two links counts in one of its folders.
            assert a[1] in (19, 20) and a[1] + b[1] == 28, (top, found)
            # The three folders in it, and what is in them.
            assert walk == (3 + 25 + 9, 3 + 28), (top, found)
            # It has no entries, so no node, which is not the same as no count.
            assert f"folder {top}/walk/empty: not in the tree" in walked.splitlines(), walked
        assert found["/walk/c"] == (3, 3), found

        # What the walk cannot reach are the objects that are in no folder and no
        # list of their filesystem, as those of sockets, pipes and event
        # descriptors. A process holds most of them by a descriptor whose link is
        # not a path.
        total = {}
        for line in walked.splitlines():
            if line.startswith("total "):
                what, rest = line[len("total "):].split(": walked ")
                count, counted = rest.split(", counted by the kernel ")
                before, after = counted.removesuffix(" after").split(" before and ")
                total[what] = (int(count), int(before), int(after))
        links = [link for link in links if not link.startswith("/") or link.startswith("/memfd:")]
        named = {link for link in links if link.startswith(("socket:", "pipe:", "pidfd:"))}
        # Descriptors of one anon_inode link can be of one file or of several.
        unnamed = [link for link in links if link not in named]
        print(f"not walked: {total}, held: {len(named)} sockets, pipes and pidfds, {len(unnamed)} other descriptors")
        # 32: block devices and shared memory that only the kernel holds, and
        # what the probe itself holds.
        # The counters are of two moments, and what lived only between them is in
        # neither. 64: more than the entries a /proc/PID folder has, so what one
        # short-lived process can add there.
        def assert_walked(what, allowed):
            count, before, after = total[what]
            assert min(before, after) - allowed <= count <= max(before, after) + 64, (what, total, links)

        assert_walked("dentries", len(named) + len(unnamed) + 32)
        # 64: sockets that the kernel holds without any file (25 to 36 here), and
        # the single inodes of anon_inodefs, drm and the like.
        assert_walked("inodes", len(named) + 64)

        # A folder can change between being found and being opened. The loop keeps
        # a new process at the head of /proc: it looks one up before it ends the
        # one before. /proc must not be lost for that.
        def proc_entries(output):
            line = next(line for line in output.splitlines() if line.startswith("filesystem /proc (proc),"))
            return int(line.split('"dentry":')[1].split(",")[0].rstrip("]"))

        quiet = proc_entries(walked)
        churn = machine.succeed("(old=; while :; do sleep infinity & new=$!; test -e /proc/$new; kill $old || true; old=$new; test -e /tmp/churning || touch /tmp/churning; done) > /dev/null 2>&1 & echo $!").strip()
        machine.wait_until_succeeds("test -e /tmp/churning")
        under_churn = [proc_entries(machine.succeed("ncmu-kernel-probe walk 2")) for _ in range(100)]
        # It still ran after the walks.
        machine.succeed("rm /tmp/churning")
        machine.wait_until_succeeds("test -e /tmp/churning")
        machine.succeed("kill " + churn)
        lost = [count for count in under_churn if count < quiet // 2]
        print(f"/proc under churn: {len(lost)} of {len(under_churn)} walks lost it, {quiet} entries when quiet, {sorted(under_churn)}")
        # A change while the list is followed can still end it, but that is rare.
        # Were the first entry read when the folder was found, nearly every walk
        # would lose /proc.
        assert len(lost) <= 20, (quiet, under_churn)

        restrict = machine.succeed("sysctl -n kernel.kptr_restrict").strip()
        machine.succeed("sysctl -w kernel.kptr_restrict=2")
        hidden = machine.succeed("ncmu-kernel-probe access")
        machine.succeed("sysctl -w kernel.kptr_restrict=" + restrict)
        assert hidden == "access: hiddenSymbols\n", hidden
        restored = machine.succeed("ncmu-kernel-probe access")
        assert restored == "access: ok\n", restored
        denied = machine.succeed("runuser -u nobody -- $(command -v ncmu-kernel-probe) access")
        assert denied == "access: denied\n", denied

        results = {}
        for what in ("none", "btf", "btrfs", "symbols"):
            fields = machine.succeed("ncmu-kernel-probe measure " + what).split()
            results[what] = (int(fields[1]), int(fields[2]))
        print("measurements (microseconds, peak KiB):", results)
        for what, before in (("btf", "none"), ("btrfs", "btf"), ("symbols", "none")):
            micros, peak = results[what]
            print(f"{what}: {micros / 1000:.1f} ms, peak {peak} KiB, {peak - results[before][1]} KiB above {before}")
      '';
    };
in {
  inherit probe;
  lts = test stable stable.linuxPackages;
  pinnedLatest = test stable stable.linuxPackages_latest;
  latest = test unstable unstable.linuxPackages_latest;
}
