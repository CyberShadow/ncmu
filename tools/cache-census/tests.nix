let
  pkgs = (builtins.getFlake "github:NixOS/nixpkgs/ac62194c3917d5f474c1a844b6fd6da2db95077d").legacyPackages.x86_64-linux;
  unstable = (builtins.getFlake "github:NixOS/nixpkgs/23bf3288d87fd6d46b0f2ef6e7050b770839f5d6").legacyPackages.x86_64-linux;
  python = pkgs.python3.withPackages (ps: [ ps.numpy (pkgs.callPackage ./drgn.nix { }) ]);
in {
  inherit python;
  lts = pkgs.callPackage ./vm.nix { inherit python; kernelPackages = pkgs.linuxPackages; };
  pinnedLatest = pkgs.callPackage ./vm.nix { inherit python; kernelPackages = pkgs.linuxPackages_latest; };
  latest = unstable.callPackage ./vm.nix { inherit python; kernelPackages = unstable.linuxPackages_latest; copyMethod = "copy_from_machine"; };
  latestVersion = unstable.linuxPackages_latest.kernel.version;
}
