{
  lib,
  pkgs,
  config,
  hostCfg,
  ...
}:

let
  cfg = config.buildVm;
in
{
  options.buildVm = {
    macUser = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = hostCfg.macUser;
      description = "Mac-side user the guest tunnels back to over autossh (used by profiles/parallels-dev.nix). Must be set per-host.";
    };
    tunnelTargetHost = lib.mkOption {
      type = lib.types.str;
      default = hostCfg.tunnelTargetHost;
      description = "Host (Mac) that the guest's autossh reverse tunnel connects to (used by profiles/parallels-dev.nix).";
    };
    authorizedKeys = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = hostCfg.authorizedKeys;
      description = "Public keys authorized for the parallels and root users on the guest.";
    };
    environment = lib.mkOption {
      type = lib.types.enum [
        "prod"
        "dev"
      ];
      default = "prod";
      description = "Deployment environment. Dev-only hacks (profiles/parallels-dev.nix) are forbidden when this is prod.";
    };
    devHacks = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Set to true only by profiles/parallels-dev.nix (console autologin, reverse tunnel, seed-CD key import).";
    };
  };

  config = {
    # Unfree gate: scoped to this module only, and scoped to prl-tools only.
    # Must live inside the NixOS nixpkgs instance (not at the flake level),
    # or hardware.parallels.enable fails trying to build unfree prl-tools.
    nixpkgs.config.allowUnfreePredicate = pkg: builtins.elem (pkgs.lib.getName pkg) [ "prl-tools" ];

    assertions = [
      {
        assertion = cfg.macUser != null;
        message = "buildVm.macUser must be set (per-host: janvansweevelt or vansweej); it is null.";
      }
      {
        assertion = !(cfg.devHacks && cfg.environment == "prod");
        message = "buildVm.devHacks (profiles/parallels-dev.nix) must not be enabled when buildVm.environment is prod.";
      }
      {
        assertion = null == config.services.getty.autologinUser || cfg.devHacks;
        message = "services.getty.autologinUser is only allowed with buildVm.devHacks (profiles/parallels-dev.nix).";
      }
    ];

    # --- Boot/stateVersion floor -------------------------------------------
    # Filesystems are not declared here: disk.nix (disko) owns the layout and
    # generates them from GPT partition labels, so a re-rolled VM needs no
    # per-host disk edits (the old per-host UUID stubs had to be edited on
    # every re-roll in Phase 7). Never place the Nix store on prl_fs (the
    # Parallels shared filesystem) -- it does not support what the store needs.
    boot.loader.systemd-boot.enable = lib.mkDefault true;
    # false, not true: a precaution, not a confirmed fix. Live `nixos-rebuild
    # switch` repeatedly froze this VM hard (0% CPU, network unreachable,
    # needed a hypervisor-level reset) during Phase 7, and EFI NVRAM writes
    # were one suspect. Disabling this did NOT, by itself, stop the freeze --
    # it kept happening on live `switch` afterwards too. The freeze was only
    # avoided by using `nixos-rebuild boot` + a clean `reboot` instead of a
    # live `switch` (see docs/ssh-foundation.md). Left disabled here because
    # it's a safe no-op for an ESP that boots via its ext fallback path
    # anyway, not because it was proven to matter.
    boot.loader.efi.canTouchEfiVariables = lib.mkDefault false;

    system.stateVersion = "24.05";

    # Flakes on the installed system: the guest only ever deploys with
    # `nixos-rebuild ... --flake github:vansweej/build-vm[/<rev>]#<name>`.
    nix.settings.experimental-features = [
      "nix-command"
      "flakes"
    ];

    # --- DHCP networking via systemd-networkd + resolved -------------------
    # Address AND DNS come from the Parallels Shared-network DHCP lease. No
    # resolver address is ever configured in this repo. Hypothesis 1 is
    # UNDER TEST in the spike-nixos runs (not confirmed): the hardcoded
    # public resolver used before failed on the corporate network path
    # while the DHCP-provided resolver worked. FallbackDNS is set empty so
    # systemd-resolved cannot silently fall back to its compiled-in public
    # resolvers. The network matches any en* NIC by name glob, so there is
    # no per-host interface name. The guest's own address does not matter:
    # the Mac reaches the guest only through a guest-initiated reverse
    # tunnel.
    networking.useDHCP = false;
    networking.useNetworkd = true;
    systemd.network.enable = true;
    systemd.network.networks."10-ether" = {
      matchConfig.Name = "en*";
      networkConfig.DHCP = "ipv4";
      linkConfig.RequiredForOnline = "routable";
    };
    services.resolved.enable = true;
    services.resolved.settings.Resolve.FallbackDNS = [ ];

    # --- sshd, users, passwordless sudo ------------------------------------
    services.openssh = {
      enable = true;
      settings = {
        PasswordAuthentication = false;
        KbdInteractiveAuthentication = false;
        PermitRootLogin = "prohibit-password";
      };
    };

    users.users.parallels = {
      isNormalUser = true;
      home = "/home/parallels";
      extraGroups = [ "wheel" ]; # load-bearing: sudo fails without this regardless of the flag below
      openssh.authorizedKeys.keys = cfg.authorizedKeys;
    };

    users.users.root.openssh.authorizedKeys.keys = cfg.authorizedKeys;

    # A5: parallels is key-only with no password, so default NixOS sudo
    # (which requires a password) fails closed. This, plus parallels staying
    # in wheel above, is what makes passwordless sudo actually work.
    security.sudo.wheelNeedsPassword = false;

    # Parallels guest tools spike: pulls unfree prl-tools via the predicate
    # above. Historically x86-centric with no confirmed prior aarch64 usage.
    #
    # STATUS (Phase 7, live): still UNRESOLVED, not confirmed either way.
    # Enabled it once and the VM froze solid during `nixos-rebuild switch`
    # activation. But every live `switch` attempt froze the same way
    # afterwards too, including with this line removed -- the freeze turned
    # out to be tied to live `switch` activation generally (specifically
    # suspected: a live DHCP->static networking reconfiguration), not
    # specifically to prl-tools. The option is left unset here: it was
    # commented out for M0 purely out of caution (plan resolution path (b)),
    # and the spike runs with no prl-tools at all. The actual aarch64
    # prl-tools outcome is still an open question. See docs/ssh-foundation.md
    # Open Decisions -- do not treat this as a confirmed finding.

  };
}
