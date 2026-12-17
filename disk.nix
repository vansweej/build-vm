{
  config,
  lib,
  hostCfg,
  ...
}:

# Declarative disk layout (disko). disko generates fileSystems from the GPT
# partition labels below, so a re-rolled VM needs no per-host disk edits.
# The only per-host input is the whole-disk device (buildVm.diskDevice).
{
  options.buildVm.diskDevice = lib.mkOption {
    type = lib.types.str;
    default = hostCfg.diskDevice;
    description = "Whole-disk device that disko partitions (e.g. /dev/sda on a Parallels SATA disk).";
  };

  config.disko.devices.disk.main = {
    type = "disk";
    device = config.buildVm.diskDevice;
    content = {
      type = "gpt";
      partitions = {
        ESP = {
          size = "512M";
          type = "EF00";
          content = {
            type = "filesystem";
            format = "vfat";
            mountpoint = "/boot";
            mountOptions = [ "umask=0077" ];
          };
        };
        root = {
          size = "100%";
          content = {
            type = "filesystem";
            format = "ext4";
            mountpoint = "/";
          };
        };
      };
    };
  };
}
