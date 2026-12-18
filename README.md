# build-vm

NixOS flake for a Parallels-hosted builder VM used as a remote Nix
builder from a macOS host.

## Shape

- `flake.nix` exposes `mkBuilder { role, hostCfg, system, hostName,
  environment, profiles }`, which builds a `nixosSystem` from disko +
  `./disk.nix` + `./base.nix`, plus `./roles/${role}.nix` for any role
  other than `"base"`, plus any extra `profiles` modules.
- `nixosConfigurations.builder-base` is the prod `role = "base"` instance.
- `nixosConfigurations.spike-nixos` is the dev-only spike VM
  (`environment = "dev"` plus `./profiles/parallels-dev.nix`);
  `spike-nixos-4a`, `spike-nixos-4b` and `spike-nixos-4b2` are its
  switch-freeze probes. `base.nix` asserts that the dev profile is never
  used with `environment = "prod"`. See `docs/spike-nixos.md`.
- `apps.aarch64-linux.install` (`nix run github:vansweej/build-vm#install`)
  installs `spike-nixos` from the NixOS installer ISO (disko, then
  `nixos-install`). `devShells.default` carries shellcheck, shfmt and the
  plan-cycle parse hook. The `checks` are eval-only (aarch64-darwin).
- `hosts/default.nix` carries the per-host config (`hostCfg`): whole-disk
  device for disko, tunnel target, the Mac-side user to tunnel to
  (`macUser`, must be set per host), and authorized SSH keys. Address and
  DNS come from DHCP on any `en*` NIC; no resolver address is configured
  anywhere in this repo.

## Milestone M0

This repository is at M0: `base.nix` only — boot/fs/stateVersion floor,
DHCP networking (systemd-networkd + resolved, DNS from the lease), sshd +
passwordless sudo for the `parallels` user. Filesystems come from
`disk.nix` (disko partition labels). The `autossh` reverse tunnel now lives
only in `profiles/parallels-dev.nix` (spike, Mac `localhost:2232`). No role
modules yet.

M0 was built and verified in an **interactive session**: the artifact
(this flake, `base.nix`, the eval-time checks) was written solo, then two
live legs proved it against real Parallels VMs — a throwaway Ubuntu guest
for transport only, then a fresh NixOS guest for the full handshake. See
`docs/ssh-foundation.md` for the full runbook, the manual gate table, and
current status.

## Two SSH hops

There are two distinct SSH relationships in this setup — keep them separate:

1. **Mac → guest store hop.** The Mac uses `~/.ssh/nix-builder` /
   `/etc/nix/nix-builder-key` to open `ssh-ng://nix-builder` into the
   guest, to run it as a remote Nix builder.
   (Paused: the prod `builder-base` reverse tunnel was removed from
   `base.nix` by the spike work, so this Mac-to-guest `nix-builder` path
   is paused until a prod tunnel is reintroduced.)
2. **Guest → Mac autossh hop.** The guest authenticates outbound to the
   Mac's Remote Login as `macUser`, using a key generated **on the
   guest**, whose public half must be appended to `macUser`'s
   `~/.ssh/authorized_keys` on the Mac. This is what the reverse tunnel
   (`-R 2222:localhost:22`, legacy; removed from `base.nix`) rides on.

Conflating these two hops is the single most common failure mode here;
see `docs/ssh-foundation.md` for the diagnosis path.

## Spike VM (`spike-nixos`)

See `docs/spike-nixos.md` for the dev profile, the Mac-side scripts
(`scripts/spike-seed.sh`, `scripts/recreate-vm.sh`, `scripts/install.sh`),
the recreate procedure and the recorded H1/H2 results. For the spike, the
guest-to-Mac tunnel key is generated on the Mac and delivered on a per-VM
seed CD, which supersedes the "key generated on the guest" description
above; the spike tunnel uses Mac `localhost:2232`. After a guest reset or
a snapshot restore, run `bash scripts/spike-seed.sh unstick`.

To fork this repo and stand up your own spike VM, see `docs/fork-guide.md`.
