# The full scan as root against real kernels:
#   nix build --impure -L -f tests/vm/scan.nix lts pinnedLatest latest degraded
# A case is a file in scan/cases, run in order of its name in one guest. A
# fixture is a function in scan/guest/fixtures.py. A condition that takes a boot
# of its own has a guest of its own in `degraded`, with a script in
# scan/degraded.
# Full scans with a 2 GiB guest:
#   nix build --impure -L -f tests/vm/scan.nix memoryLts memoryPinnedLatest memoryLatest
# The time and memory of the walk of many inodes and dentries, apart from the
# test:
#   nix build --impure -L -f tests/vm/scan.nix size
let
  inherit (import ../../tools/cache-census/pins.nix) stable unstable;
  # A git reference, so that only tracked files reach the store.
  repo = builtins.getFlake "git+file://${toString ../..}";
  inherit (repo.legacyPackages.x86_64-linux) kernelProbe ncmu scanTest;
  # For the census.py that the scan is compared with.
  censusPython = stable.python3.withPackages
    (python: [ python.numpy (stable.callPackage ../../tools/cache-census/drgn.nix { }) ]);
  sharedMachine = pkgs: kernelPackages:
    import ../../tools/cache-census/machine.nix { inherit pkgs kernelPackages; };
  node = memory: packages: pkgs: kernelPackages: {
    imports = [ (sharedMachine pkgs kernelPackages).machine ];
    virtualisation.memorySize = pkgs.lib.mkForce memory;
    virtualisation.cores = pkgs.lib.mkForce 8;
    environment.systemPackages = [
      ncmu
      scanTest
      (pkgs.python3.withPackages (python: [ python.numpy python.pyte ]))
    ] ++ packages;
  };
  run = name: pkgs: kernelPackages: nodes: script:
    pkgs.testers.runNixOSTest {
      name = "ncmu-${name}-${kernelPackages.kernel.version}";
      skipTypeCheck = true;
      inherit nodes;
      testScript = ''
        REPO = "${repo.outPath}"
        CENSUS = "${censusPython}/bin/python3 -IB ${repo.outPath}/tests/vm/scan/guest/census_modes.py ${repo.outPath}/tools/cache-census/census.py"
      '' + script;
    };
  guest = name: memory: packages: script: pkgs: kernelPackages:
    run name pkgs kernelPackages
      { machine = node memory (packages pkgs) pkgs kernelPackages; }
      ((sharedMachine pkgs kernelPackages).setup + script pkgs.lib);
  files = map builtins.readFile;
  memory = guest "scan-2gib" 2048 (pkgs: [ pkgs.time ]) (_:
    builtins.concatStringsSep "" (files [ ./scan/helpers.py ./scan/prologue.py ./scan/memory.py ]));
  processName = pkgs: pkgs.runCommandCC "ncmu-test-process-name" {} ''
    mkdir -p "$out/bin"
    cc -O2 -Wall -Wextra -o "$out/bin/ncmu-test-process-name" ${./scan/guest/process-name.c}
  '';
  test = pkgs: kernelPackages:
    run "scan" pkgs kernelPackages {
      machine = { ... }: {
        imports = [ (node 3072 [ pkgs.libcap pkgs.gdb (processName pkgs) ] pkgs kernelPackages) ];
        users.users.scanner = { isNormalUser = true; extraGroups = [ "wheel" ]; };
        security.sudo.wheelNeedsPassword = false;
      };
    } ((sharedMachine pkgs kernelPackages).setup +
      pkgs.lib.concatStrings (files ([ ./scan/helpers.py ./scan/prologue.py ] ++
        map (name: ./scan/cases + "/${name}")
          (pkgs.lib.sort (a: b: a < b) (builtins.attrNames (builtins.readDir ./scan/cases))))));

  degradedKernel = unstable.linuxPackages_latest;
  plain = node 3072 [ ] unstable;
  degradedGuest = name: kernelPackages: module: script:
    run "scan-${name}" unstable kernelPackages
      { machine.imports = [ (plain kernelPackages) module ]; }
      ((sharedMachine unstable kernelPackages).setup +
       unstable.lib.concatStrings (files ([ ./scan/helpers.py ] ++ script)));
  # A second guest, `normal`, scans the same fixtures on a system that tells
  # services apart.
  withoutServices = name: kernelPackages: module: prelude:
    let
      inherit (sharedMachine unstable kernelPackages) setup;
    in run "scan-${name}" unstable kernelPackages {
      normal = plain degradedKernel;
      machine.imports = [ (plain kernelPackages) module ];
    } (setup + builtins.replaceStrings [ "machine." ] [ "normal." ] setup +
       unstable.lib.concatStrings (files [ ./scan/helpers.py prelude ./scan/degraded/no-services.py ]));
  degraded = {
    lockdown = degradedGuest "lockdown" degradedKernel { } [ ./scan/degraded/lockdown.py ];
    cgroupV1 = withoutServices "cgroup-v1"
      (unstable.linuxPackagesFor (degradedKernel.kernel.override {
        structuredExtraConfig.MEMCG_V1 = unstable.lib.kernel.yes;
      }))
      {
        # Mounted before the system's systemd, and kept from that of the initrd,
        # which would have it in v2 by then.
        boot.initrd.systemd.slices."-" = {
          overrideStrategy = "asDropin";
          sliceConfig.DisableControllers = "memory";
        };
        boot.postBootCommands = ''
          mkdir -p /cgroup-v1
          ${unstable.util-linux}/bin/mount -t cgroup -o memory cgroup /cgroup-v1
        '';
      }
      ./scan/degraded/cgroup-v1.py;
    noMemcg = withoutServices "no-memcg" degradedKernel
      { boot.kernelParams = [ "cgroup_disable=memory" ]; }
      ./scan/degraded/no-memcg.py;
    bare = run "scan-bare" unstable degradedKernel
      {
        machine = { lib, ... }: {
          imports = [ (plain degradedKernel) ];
          boot.supportedFilesystems.btrfs = lib.mkForce false;
          boot.blacklistedKernelModules = [ "btrfs" ];
        };
      }
      (unstable.lib.concatStrings (files [ ./scan/helpers.py ./scan/degraded/bare.py ]));
  };
in {
  inherit ncmu scanTest;
  lts = test stable stable.linuxPackages;
  pinnedLatest = test stable stable.linuxPackages_latest;
  latest = test unstable unstable.linuxPackages_latest;
  memoryLts = memory stable stable.linuxPackages;
  memoryPinnedLatest = memory stable stable.linuxPackages_latest;
  memoryLatest = memory unstable unstable.linuxPackages_latest;
  degraded = unstable.linkFarm "ncmu-scan-degraded" degraded // degraded;
  size = guest "scan-size" 4096 (_: [ kernelProbe ]) (_: builtins.readFile ./scan/size.py)
    unstable unstable.linuxPackages_latest;
}
