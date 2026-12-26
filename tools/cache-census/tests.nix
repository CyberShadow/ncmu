let
  inherit (import ./pins.nix) unstable;
  pkgs = (import ./pins.nix).stable;
  python = pkgs.python3.withPackages (ps: [ ps.numpy (pkgs.callPackage ./drgn.nix { }) ]);
in {
  inherit python;
  lts = pkgs.callPackage ./vm.nix { inherit python; kernelPackages = pkgs.linuxPackages; };
  pinnedLatest = pkgs.callPackage ./vm.nix { inherit python; kernelPackages = pkgs.linuxPackages_latest; };
  latest = unstable.callPackage ./vm.nix { inherit python; kernelPackages = unstable.linuxPackages_latest; copyMethod = "copy_from_machine"; };
  latestVersion = unstable.linuxPackages_latest.kernel.version;
}
