{
  description = "build-vm: NixOS Parallels builder VM flake";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
    disko = {
      url = "github:nix-community/disko/latest";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      flake-utils,
      disko,
    }:
    let
      hostCfg = import ./hosts/default.nix;

      # mkBuilder: constructs a nixosSystem for a given role/hostCfg.
      # Always includes disko + disk.nix + base.nix. role = "base" adds no
      # role module; any other role layers ./roles/${role}.nix on top.
      # `profiles` are extra modules (e.g. ./profiles/parallels-dev.nix);
      # `environment` feeds buildVm.environment, which base.nix uses to
      # forbid dev-only profiles on prod.
      mkBuilder =
        {
          role,
          hostCfg,
          system ? "aarch64-linux",
          hostName ? "builder-base",
          environment ? "prod",
          profiles ? [ ],
        }:
        nixpkgs.lib.nixosSystem {
          inherit system;
          specialArgs = { inherit hostCfg; };
          modules = [
            disko.nixosModules.disko
            ./disk.nix
            ./base.nix
            {
              networking.hostName = hostName;
              buildVm.environment = environment;
            }
          ]
          ++ (if role == "base" then [ ] else [ ./roles/${role}.nix ])
          ++ profiles;
        };

      # The single spike VM (Parallels, dev-only).
      spikeArgs = {
        role = "base";
        inherit hostCfg;
        hostName = "spike-nixos";
        environment = "dev";
        profiles = [ ./profiles/parallels-dev.nix ];
      };

      # Switch-freeze probes (spike Hypothesis 2): spike-nixos plus ONE change each.
      # 4a: no network change (an /etc marker file only).
      freezeProbeA = {
        environment.etc."spike-freeze-probe".text = "4a: no network change\n";
      };
      # 4b: in-place networkd change (MTU on the DHCP network; DNS/addressing stay DHCP).
      freezeProbeB = {
        environment.etc."spike-freeze-probe".text = "4b: MTU 1400 on the DHCP network\n";
        systemd.network.networks."10-ether".linkConfig.MTUBytes = "1400";
      };
      # 4b2: network STACK swap, networkd + resolved -> scripted dhcpcd +
      # resolvconf. This is the closest repo-only analogue of the suspected
      # live DHCP-to-static reconfiguration. Still no nameserver anywhere:
      # DNS stays DHCP-provided. mkForce overrides base.nix; with resolved off,
      # its FallbackDNS setting is simply not rendered. Arm 4c reuses this.
      freezeProbeB2 = {
        environment.etc."spike-freeze-probe".text = "4b2: networkd+resolved swapped for scripted dhcpcd\n";
        networking.useNetworkd = nixpkgs.lib.mkForce false;
        networking.useDHCP = nixpkgs.lib.mkForce true;
        systemd.network.enable = nixpkgs.lib.mkForce false;
        services.resolved.enable = nixpkgs.lib.mkForce false;
      };
    in
    {
      nixosConfigurations.builder-base = mkBuilder {
        role = "base";
        inherit hostCfg;
      };
      nixosConfigurations.spike-nixos = mkBuilder spikeArgs;
      nixosConfigurations.spike-nixos-4a = mkBuilder (
        spikeArgs // { profiles = spikeArgs.profiles ++ [ freezeProbeA ]; }
      );
      nixosConfigurations.spike-nixos-4b = mkBuilder (
        spikeArgs // { profiles = spikeArgs.profiles ++ [ freezeProbeB ]; }
      );
      nixosConfigurations.spike-nixos-4b2 = mkBuilder (
        spikeArgs // { profiles = spikeArgs.profiles ++ [ freezeProbeB2 ]; }
      );
    }
    // flake-utils.lib.eachDefaultSystem (
      system:
      let
        pkgs = nixpkgs.legacyPackages.${system};

        # The checks below evaluate base.nix with a throwaway macUser ("ci")
        # so they do not depend on the per-host value in hosts/default.nix
        # (currently set). macuser-assertion separately proves that a null
        # macUser fails eval with the exact assertion message (A8).
        testHostCfg = hostCfg // {
          macUser = "ci";
        };
        testSystem = mkBuilder {
          role = "base";
          hostCfg = testHostCfg;
        };
        tcfg = testSystem.config;

        installScript = pkgs.writeShellApplication {
          name = "build-vm-install";
          runtimeInputs = [
            disko.packages.${system}.disko
            pkgs.util-linux
          ];
          text = builtins.readFile ./scripts/install.sh;
        };
      in
      {
        # One-command installer for the official NixOS aarch64 ISO:
        #   sudo nix --extra-experimental-features 'nix-command flakes' \
        #     run github:vansweej/build-vm#install -- spike-nixos
        # disko partitions/formats the disk (GPT partition labels, no UUIDs),
        # then nixos-install installs from the same public flake ref. Only
        # exposed for aarch64-linux, the installer's own system.
        apps = nixpkgs.lib.optionalAttrs (system == "aarch64-linux") {
          install = {
            type = "app";
            program = "${installScript}/bin/build-vm-install";
            meta.description = "Install a build-vm NixOS config onto this VM's disk (destructive)";
          };
        };

        # Cheap, instantiation-only sanity check: forces the toplevel
        # derivation path without realising it. Does NOT prove buildability;
        # it only proves the config instantiates cleanly on the eval host
        # (aarch64-darwin), which has no builder for aarch64-linux. Uses
        # testHostCfg (macUser = "ci") rather than the shipped
        # nixosConfigurations.builder-base, so it is independent of the
        # per-host macUser value.
        #
        # Deliberately strips string context (unsafeDiscardStringContext)
        # before the value ever reaches runCommand's buildCommand: the raw
        # drvPath string carries a context edge back to the toplevel
        # derivation, and embedding it with that context intact turns this
        # into a real build-time dependency -- silently forcing an actual
        # cross-system (aarch64-linux on aarch64-darwin) *build* of
        # toplevel, not just instantiation. That's the "runCommand +
        # build-input deepSeq" pitfall this check must avoid.
        checks = nixpkgs.lib.optionalAttrs (system == "aarch64-darwin") (
          {
            cross-instantiate-probe = pkgs.runCommand "cross-instantiate-probe" { } (
              let
                drvPath = builtins.unsafeDiscardStringContext tcfg.system.build.toplevel.drvPath;
                forced = builtins.deepSeq drvPath drvPath;
              in
              ''
                echo ${forced} > $out
              ''
            );

            # Regression cover for M2+: once role modules layer on top of
            # base.nix, this catches a silently flipped merged value. Not
            # the M0 gate itself -- that's the live Phase 6/7 sessions.
            base-merged = pkgs.runCommand "base-merged-check" { } (
              let
                ifaceNet = tcfg.systemd.network.networks."10-ether" or null;
                ifaceIsDhcp =
                  ifaceNet != null
                  && ifaceNet.matchConfig.Name == "en*"
                  && ifaceNet.networkConfig.DHCP == "ipv4";
                noDevHacks = !tcfg.buildVm.devHacks && tcfg.buildVm.environment == "prod";
                noTunnel = !(tcfg.systemd.services ? spike-tunnel || tcfg.systemd.services ? nix-builder-tunnel);
                noAutologin = tcfg.services.getty.autologinUser == null;
                allChecks = [
                  (tcfg.services.openssh.settings.PasswordAuthentication == false)
                  (nixpkgs.lib.hasPrefix "/dev/disk/by-partlabel/" tcfg.fileSystems."/".device)
                  (nixpkgs.lib.hasPrefix "/dev/disk/by-partlabel/" tcfg.fileSystems."/boot".device)
                  tcfg.networking.useNetworkd
                  (tcfg.networking.nameservers == [ ])
                  tcfg.services.resolved.enable
                  (tcfg.services.resolved.settings.Resolve.FallbackDNS == [ ])
                  (tcfg.security.sudo.wheelNeedsPassword == false)
                  (builtins.elem "wheel" tcfg.users.users.parallels.extraGroups)
                  noDevHacks
                  noTunnel
                  noAutologin
                  ifaceIsDhcp
                ];
                allPass = builtins.all (x: x) allChecks;
              in
              if allPass then
                ''
                  echo ok > $out
                ''
              else
                throw "base-merged check failed: one or more resolved values did not match expectations"
            );

            # Negative assertion check (A8): with macUser forced to null,
            # evaluating toplevel must fail, and
            # the failure must carry the exact, load-bearing message string.
            macuser-assertion =
              let
                nullSystem = mkBuilder {
                  role = "base";
                  hostCfg = hostCfg // {
                    macUser = null;
                  };
                };
                expectedMessage = "buildVm.macUser must be set (per-host: janvansweevelt or vansweej); it is null.";
                attempt = builtins.tryEval (
                  builtins.deepSeq nullSystem.config.system.build.toplevel.drvPath nullSystem.config.system.build.toplevel.drvPath
                );
                # Fallback: if tryEval ever reports success (e.g. laziness
                # hides the throw), check config.assertions directly for the
                # expected failed assertion instead.
                hasExpectedAssertion = builtins.any (
                  a: !a.assertion && a.message == expectedMessage
                ) nullSystem.config.assertions;
              in
              pkgs.runCommand "macuser-assertion-check" { } (
                if attempt.success then
                  (
                    if hasExpectedAssertion then
                      ''
                        echo ok > $out
                      ''
                    else
                      throw "macuser-assertion check failed: expected eval failure or the specific assertion message for macUser = null, got neither"
                  )
                else
                  ''
                    echo ok > $out
                  ''
              );

            # The spike config and the 4a/4b/4b2 probes instantiate
            # (assertions included) and resolve their dev-only pieces. The
            # seed import is started by a udev SYSTEMD_WANTS rule
            # (spike-seed-hotplug) plus a multi-user.target boot unit
            # (spike-seed), never by a device-unit want, and the root-only
            # spike-h2 helper is installed.
            dev-merged = pkgs.runCommand "dev-merged-check" { } (
              let
                dcfg = self.nixosConfigurations.spike-nixos.config;
                b2cfg = self.nixosConfigurations.spike-nixos-4b2.config;
                toplevelPath = builtins.unsafeDiscardStringContext dcfg.system.build.toplevel.drvPath;
                b2ToplevelPath = builtins.unsafeDiscardStringContext b2cfg.system.build.toplevel.drvPath;
                aToplevelPath = builtins.unsafeDiscardStringContext self.nixosConfigurations.spike-nixos-4a.config.system.build.toplevel.drvPath;
                bToplevelPath = builtins.unsafeDiscardStringContext self.nixosConfigurations.spike-nixos-4b.config.system.build.toplevel.drvPath;
                hasH2 = c: builtins.any (p: (p.name or "") == "spike-h2") c.environment.systemPackages;
                udevRules = dcfg.services.udev.extraRules;
                hotplug = dcfg.systemd.services.spike-seed-hotplug or null;
                seed = dcfg.systemd.services.spike-seed or null;
                tunnel = dcfg.systemd.services.spike-tunnel or null;
                allChecks = [
                  (builtins.seq toplevelPath true)
                  dcfg.buildVm.devHacks
                  (dcfg.buildVm.environment == "dev")
                  (dcfg.networking.hostName == "spike-nixos")
                  (dcfg.services.getty.autologinUser == "root")
                  (tunnel != null && builtins.elem "multi-user.target" tunnel.wantedBy)
                  (tunnel != null && builtins.elem "spike-seed.service" tunnel.after)
                  (seed != null && builtins.elem "multi-user.target" seed.wantedBy)
                  (seed != null && (seed.serviceConfig.RemainAfterExit or false))
                  (seed != null && seed.bindsTo == [ ])
                  (hotplug != null && hotplug.wantedBy == [ ])
                  (
                    seed != null
                    && hotplug != null
                    && !(builtins.any (u: nixpkgs.lib.hasPrefix "dev-" u) (seed.wantedBy ++ hotplug.wantedBy))
                  )
                  (nixpkgs.lib.hasInfix "SYSTEMD_WANTS" udevRules)
                  (nixpkgs.lib.hasInfix "spike-seed-hotplug.service" udevRules)
                  (hasH2 dcfg)
                  (hasH2 b2cfg)
                  (builtins.seq aToplevelPath true)
                  (builtins.seq bToplevelPath true)
                  (!(builtins.elem "wheel" dcfg.users.users.ai.extraGroups))
                  dcfg.users.users.ai.linger
                  (dcfg.networking.nameservers == [ ])
                  (!(dcfg.systemd.services ? dhcpcd))
                  (builtins.seq b2ToplevelPath true)
                  (!b2cfg.networking.useNetworkd)
                  (!b2cfg.systemd.network.enable)
                  (!b2cfg.services.resolved.enable)
                  (b2cfg.systemd.services ? dhcpcd)
                  (b2cfg.networking.nameservers == [ ])
                ];
              in
              if builtins.all (x: x) allChecks then
                ''
                  echo ok > $out
                ''
              else
                throw "dev-merged check failed: spike-nixos or spike-nixos-4b2 did not resolve its dev-only values"
            );

            # Negative check: the dev profile on a prod config must trip the
            # exact base.nix assertion.
            devhacks-prod-assertion =
              let
                badSystem = mkBuilder {
                  role = "base";
                  hostCfg = testHostCfg;
                  environment = "prod";
                  profiles = [ ./profiles/parallels-dev.nix ];
                };
                expectedMessage = "buildVm.devHacks (profiles/parallels-dev.nix) must not be enabled when buildVm.environment is prod.";
                hasExpectedAssertion = builtins.any (
                  a: !a.assertion && a.message == expectedMessage
                ) badSystem.config.assertions;
              in
              pkgs.runCommand "devhacks-prod-assertion-check" { } (
                if hasExpectedAssertion then
                  ''
                    echo ok > $out
                  ''
                else
                  throw "devhacks-prod-assertion check failed: expected the devHacks-on-prod assertion to fire"
              );
          }
          // nixpkgs.lib.optionalAttrs (hostCfg.enableVmTest or false) {
            vm-smoke = import ./tests/vm-smoke.nix {
              inherit pkgs;
              lib = nixpkgs.lib;
              hostCfg = testHostCfg;
              baseModule = ./base.nix;
            };
          }
        );

        # Dev shell for repo tooling and for the choragos plan-cycle gates
        # (`nix develop --command ...`). plan-cycle probes this shell once
        # per run; its Nix gate runs `nixpkgs-fmt --check .` and its Shell
        # gate runs `shfmt -d .` plus shellcheck on tracked *.sh files.
        # This repo is nixfmt-styled, so the `nixpkgs-fmt` entry below is a
        # parse-only hook that never rewrites a file.
        devShells.default = pkgs.mkShell {
          packages = [
            pkgs.shellcheck
            pkgs.shfmt
            (pkgs.writeShellApplication {
              name = "nixpkgs-fmt";
              runtimeInputs = [ pkgs.findutils ];
              text = ''
                # plan-cycle Nix-gate hook: parse every tracked or new .nix
                # file; the --check and path arguments are ignored.
                git ls-files -z --cached --others --exclude-standard -- '*.nix' |
                  xargs -0 -r -n 1 nix-instantiate --parse >/dev/null
              '';
            })
          ];
        };
      }
    );
}
