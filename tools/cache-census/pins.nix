# The nixpkgs, and with them the kernels, that the VM tests run on.
{
  stable = (builtins.getFlake "github:NixOS/nixpkgs/ac62194c3917d5f474c1a844b6fd6da2db95077d").legacyPackages.x86_64-linux;
  unstable = (builtins.getFlake "github:NixOS/nixpkgs/23bf3288d87fd6d46b0f2ef6e7050b770839f5d6").legacyPackages.x86_64-linux;
}
