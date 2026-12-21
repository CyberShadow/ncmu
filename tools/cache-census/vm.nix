{ pkgs, kernelPackages, python, copyMethod ? "copy_from_vm" }:
let
  censusScripts = pkgs.linkFarm "ncmu-cache-census" [
    { name = "census.py"; path = ./census.py; }
    { name = "summarize.py"; path = ./summarize.py; }
  ];
in
pkgs.testers.runNixOSTest {
  name = "ncmu-drgn-census-${kernelPackages.kernel.version}";
  nodes.machine = {
    boot.kernelPackages = kernelPackages;
    boot.supportedFilesystems = [ "btrfs" ];
    virtualisation = {
      memorySize = 2048;
      cores = 2;
      emptyDiskImages = [ 768 768 ];
    };
    environment.systemPackages = with pkgs; [ btrfs-progs e2fsprogs util-linux strace ];
  };
  testScript = ''
    import json
    start_all()
    machine.wait_for_unit("multi-user.target")
    machine.succeed("test -r /sys/kernel/btf/vmlinux; mkfs.btrfs -n 16384 /dev/vdb; mkfs.ext4 /dev/vdc")
    machine.succeed("mkdir /btrfs /ext4; mount /dev/vdb /btrfs; mount /dev/vdc /ext4")
    machine.succeed("btrfs subvolume create /btrfs/subvol; mkdir /subvol; mount -o subvol=subvol /dev/vdb /subvol")
    machine.succeed("mount -o remount,huge=never /dev/shm")
    machine.succeed("mkdir /ramfs; mount -t ramfs ramfs /ramfs")
    print(machine.succeed("${python}/bin/python -IB ${./workload.py} ${python}/bin/python ${censusScripts}/census.py ${pkgs.python3}/bin/python3"))
    machine.succeed("strace -qq -f --seccomp-bpf -e trace=open,openat,openat2,creat,ptrace,init_module,finit_module,delete_module,unlink,unlinkat,ioprio_set,setpriority -o /tmp/census.trace ionice -c3 ${python}/bin/python -IB ${censusScripts}/census.py --xarray --dentries --top 5 --top-xa 5 --top-dirs 5 /tmp/audit.json")
    trace = machine.succeed("cat /tmp/census.trace")
    assert '"/proc/kcore", O_RDONLY' in trace
    assert '"/proc/slabinfo", O_RDONLY' in trace
    assert '"/sys/' not in trace, [line for line in trace.splitlines() if '"/sys/' in line]
    assert "ptrace(" not in trace and "_module(" not in trace
    assert "unlink(" not in trace and "unlinkat(" not in trace
    assert "IOPRIO_CLASS_IDLE" in trace and "setpriority(PRIO_PROCESS, 0, 19)" in trace
    writes = [line for line in trace.splitlines() if any(flag in line for flag in ("O_WRONLY", "O_RDWR", "creat("))]
    assert len(writes) == 1 and '"/tmp/audit.json", O_WRONLY|O_CREAT|O_EXCL' in writes[0], writes
    machine.${copyMethod}("/tmp/census.trace")
    for name in ("without-xarray", "xarray-only", "baseline", "churn", "audit", "metrics"):
        machine.${copyMethod}("/tmp/" + name + ".json")
    print(json.loads(machine.succeed("cat /tmp/metrics.json")))
  '';
}
