# The guest of the VM tests, and how they set up its filesystems.
{ pkgs, kernelPackages }: {
  machine = {
    boot.kernelPackages = kernelPackages;
    boot.supportedFilesystems = [ "btrfs" ];
    boot.kernelModules = [ "dm_mod" ];
    virtualisation = {
      memorySize = 2048;
      cores = 2;
      emptyDiskImages = [ 768 768 256 ];
    };
    environment.systemPackages = with pkgs; [ btrfs-progs e2fsprogs util-linux strace lvm2 ];
  };
  setup = ''
    start_all()
    machine.wait_for_unit("multi-user.target")
    machine.succeed("test -r /sys/kernel/btf/vmlinux; mkfs.btrfs -n 16384 /dev/vdb; mkfs.ext4 /dev/vdc")
    machine.succeed("mkdir /btrfs /ext4; mount /dev/vdb /btrfs; mount /dev/vdc /ext4")
    machine.succeed("btrfs subvolume create /btrfs/subvol; mkdir /subvol; mount -o subvol=subvol /dev/vdb /subvol")
    machine.succeed("mount -o remount,huge=never /dev/shm")
  '';
}
