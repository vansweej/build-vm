{
  macUser = "janvansweevelt";
  tunnelTargetHost = "10.211.55.2";
  authorizedKeys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJ1CCDrIAwTEKsXf5hEOzf5paPVdTpRGUjpGsSr2r0gI janvansweevelt@MACMWFT2V7XYJ"
  ];
  enableVmTest = false;

  # Whole-disk device for disk.nix (disko). Parallels attaches the VM disk
  # as SATA, which the installer sees as /dev/sda; scripts/install.sh
  # refuses to run if this is not a block device on the VM.
  diskDevice = "/dev/sda";
}
