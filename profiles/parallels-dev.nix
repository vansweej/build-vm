{
  pkgs,
  config,
  ...
}:

# parallels-dev: dev-only hacks for the disposable Parallels spike VM.
# NEVER import this into a prod config: base.nix asserts that
# buildVm.devHacks (set below) is false whenever buildVm.environment is
# "prod". Contents:
#   - console autologin as root (debugging with no network, no prl-tools);
#   - an `ai` user with NO sudo, reached from the Mac through the tunnel;
#   - spike-seed: copies per-VM keys from the NIXSEED seed CD (built on the
#     Mac by scripts/spike-seed.sh) into /var/lib, so no key is ever typed or
#     pasted between guest and Mac and no key lives in this repo. It runs
#     once per boot (exit 0 without the CD) and, via a udev rule, whenever
#     the CD appears later; it only copies keys, so a re-run is harmless;
#   - spike-h2: root-only console helper for the H2 freeze runs (source:
#     scripts/spike-h2.sh; evidence in the root-owned /var/lib/spike-h2),
#     so every guest console command stays short;
#   - spike-tunnel: autossh reverse tunnel guest -> Mac; the Mac's
#     localhost:2232 forwards to the guest's sshd. 2232 is spike-only on
#     purpose: the legacy nix-builder tunnel port may be held by other VMs.
#     The Mac pins the key with restrict/permitlisten/permitopen/from; the
#     guest pins the Mac host key. It restart-loops until spike-seed has
#     delivered the key.
let
  cfg = config.buildVm;
  seedDir = "/var/lib/spike-seed";
  tunnelDir = "/var/lib/spike-tunnel";
  seedLabelPath = "/dev/disk/by-label/NIXSEED";
  seedPath = [
    pkgs.coreutils
    pkgs.util-linux
    config.systemd.package
  ];
  # Shared by spike-seed (boot) and spike-seed-hotplug (udev). It only
  # copies keys, so it is safe to run again; without the CD it exits 0.
  seedScript = ''
    udevadm settle --timeout=30 || true
    if [ ! -e ${seedLabelPath} ]; then
      echo "spike-seed: no NIXSEED CD; nothing to import"
      exit 0
    fi
    mnt="$(mktemp -d)"
    mount -t iso9660 -o ro ${seedLabelPath} "$mnt"
    trap 'umount "$mnt"; rmdir "$mnt"' EXIT
    install -d -m 0755 -o root -g root ${seedDir} ${seedDir}/authorized_keys.d
    install -m 0644 -o root -g root "$mnt/ai_keys" ${seedDir}/authorized_keys.d/ai
    install -d -m 0700 -o spike-tunnel -g spike-tunnel ${tunnelDir}
    install -m 0600 -o spike-tunnel -g spike-tunnel "$mnt/tunnel_key" ${tunnelDir}/id_ed25519
    install -m 0644 -o spike-tunnel -g spike-tunnel "$mnt/mac_hostkey" ${tunnelDir}/known_hosts
    echo "spike-seed: imported keys from NIXSEED"
  '';
  # Root-only H2 console helper. writeShellApplication adds the shebang and
  # strict mode, and shellchecks the script when the guest builds it.
  spikeH2 = pkgs.writeShellApplication {
    name = "spike-h2";
    text = builtins.readFile ../scripts/spike-h2.sh;
  };
in
{
  buildVm.devHacks = true;

  services.getty.autologinUser = "root";

  # Large console font: guest console output is read from prlctl capture
  # screenshots. terminus_font provides ter-v32n (the installer ISO too).
  console.packages = [ pkgs.terminus_font ];
  console.font = "ter-v32n";

  environment.systemPackages = [
    pkgs.dig
    pkgs.rsync
    pkgs.tmux
    spikeH2
  ];

  users.users.ai = {
    isNormalUser = true;
    home = "/home/ai";
    linger = true;
  };

  users.users.spike-tunnel = {
    isSystemUser = true;
    group = "spike-tunnel";
    home = tunnelDir;
    createHome = true;
  };
  users.groups.spike-tunnel = { };

  # The ai public key arrives on the seed CD, never in this repo.
  services.openssh.authorizedKeysFiles = [ "${seedDir}/authorized_keys.d/%u" ];

  # The seed import runs from two units sharing seedScript:
  #   - spike-seed: once per boot from multi-user.target; a boot without
  #     the CD stays clean (exit 0). RemainAfterExit keeps a later
  #     nixos-rebuild switch, which re-starts active targets, from running
  #     it again mid-switch.
  #   - spike-seed-hotplug: started by udev (SYSTEMD_WANTS) whenever the CD
  #     appears, at boot or when connected later. The earlier .wants edge
  #     on the CD's device unit never started the import live.
  services.udev.extraRules = ''
    ACTION!="remove", SUBSYSTEM=="block", ENV{ID_FS_LABEL}=="NIXSEED", TAG+="systemd", ENV{SYSTEMD_WANTS}+="spike-seed-hotplug.service"
  '';

  systemd.services.spike-seed = {
    description = "Import per-VM spike keys from the NIXSEED seed CD (boot)";
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    path = seedPath;
    script = seedScript;
  };

  systemd.services.spike-seed-hotplug = {
    description = "Import per-VM spike keys from the NIXSEED seed CD (udev)";
    after = [ "spike-seed.service" ];
    serviceConfig.Type = "oneshot";
    path = seedPath;
    script = seedScript;
  };

  systemd.services.spike-tunnel = {
    description = "Reverse SSH tunnel guest -> Mac (Mac localhost:2232 -> guest sshd)";
    after = [
      "network-online.target"
      "spike-seed.service"
    ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];

    # Must be at the service top level, NOT under serviceConfig.
    environment.AUTOSSH_GATETIME = "0";

    path = [ pkgs.openssh ];

    serviceConfig = {
      User = "spike-tunnel";
      Restart = "always";
      RestartSec = 10;
      ExecStart = "${pkgs.autossh}/bin/autossh -M 0 -N -o ServerAliveInterval=15 -o ServerAliveCountMax=3 -o ExitOnForwardFailure=yes -o StrictHostKeyChecking=yes -o HostKeyAlias=spike-mac -o UserKnownHostsFile=${tunnelDir}/known_hosts -o IdentitiesOnly=yes -o ForwardAgent=no -i ${tunnelDir}/id_ed25519 -R localhost:2232:localhost:22 ${cfg.macUser}@${cfg.tunnelTargetHost}";
    };
  };
}
