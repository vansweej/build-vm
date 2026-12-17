# shellcheck shell=bash
# build-vm-install: one-command install of a build-vm NixOS config.
# Wrapped by flake.nix (apps.aarch64-linux.install) via writeShellApplication,
# which adds strict mode and puts disko and util-linux on PATH. Run as root
# from the official NixOS aarch64 installer ISO. DESTRUCTIVE: disko wipes
# buildVm.diskDevice (default /dev/sda) after its own confirmation prompt.

target="${1:-spike-nixos}"
if [ "$target" != "spike-nixos" ]; then
  echo "build-vm-install: refusing target '${target}': only spike-nixos may be installed" >&2
  exit 2
fi
if [ "$(id -u)" -ne 0 ]; then
  echo "build-vm-install: must run as root (prefix with sudo)" >&2
  exit 1
fi

ref="github:vansweej/build-vm#${target}"
export NIX_CONFIG="experimental-features = nix-command flakes"

lsblk -o NAME,SIZE,TYPE,MODEL
dev="$(nix eval --raw "github:vansweej/build-vm#nixosConfigurations.${target}.config.buildVm.diskDevice")"
if [ ! -b "$dev" ]; then
  echo "build-vm-install: buildVm.diskDevice '${dev}' is not a block device on this VM; fix diskDevice in hosts/default.nix via a repo change" >&2
  exit 1
fi
echo "build-vm-install: target disk ${dev}"
disko --mode destroy,format,mount --flake "$ref"
nixos-install --flake "$ref" --no-root-passwd --no-channel-copy
echo "build-vm-install: OK ${target} installed; poweroff, disconnect the installer ISO, boot from disk"
