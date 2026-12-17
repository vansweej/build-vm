#!/usr/bin/env bash
# recreate-vm.sh: rebuild the single spike VM spike-nixos from scratch,
# reproducibly: create the VM, attach the installer ISO and the NIXSEED seed
# CD, start it. The guest side is then ONE command at the VM console.
#
# Usage: SPIKE_VM_DISTRIBUTION=<value> bash scripts/recreate-vm.sh <nixos-aarch64-installer.iso> [vm-name]
# SPIKE_VM_DISTRIBUTION (required) is the `prlctl create -d` value recorded
# in manual gate M1 (~/spike-results/distribution.txt). vm-name defaults to
# spike-nixos; any other name is refused (single-VM policy). If spike-nixos
# already exists it is deleted, with ALL its snapshots, only after its name
# is typed to confirm.
set -euo pipefail

readonly ALLOWED_VM="spike-nixos"
readonly CPUS="4"
readonly MEMSIZE_MB="8192"

iso="${1:-}"
vm="${2:-$ALLOWED_VM}"
distribution="${SPIKE_VM_DISTRIBUTION:-}"
if [ "$vm" != "$ALLOWED_VM" ]; then
  echo "recreate-vm: refusing VM '${vm}': only ${ALLOWED_VM} may be touched" >&2
  exit 2
fi
if [ -z "$iso" ] || [ ! -f "$iso" ]; then
  echo "usage: SPIKE_VM_DISTRIBUTION=<value> bash scripts/recreate-vm.sh <nixos-aarch64-installer.iso> [${ALLOWED_VM}]" >&2
  exit 64
fi
if [ -z "$distribution" ]; then
  echo "recreate-vm: SPIKE_VM_DISTRIBUTION is not set; use the prlctl create -d value recorded in M1" >&2
  exit 78
fi

here="$(cd "$(dirname "$0")" && pwd)"
state="${XDG_STATE_HOME:-$HOME/.local/state}/build-vm/${vm}"

if prlctl status "$vm" >/dev/null 2>&1; then
  printf 'recreate-vm: %s exists. Type its name to DELETE it and all its snapshots: ' "$vm"
  read -r answer
  if [ "$answer" != "$vm" ]; then
    echo "recreate-vm: aborted, nothing changed" >&2
    exit 1
  fi
  prlctl stop "$vm" --kill || true
  prlctl delete "$vm"
fi

# The killed guest never closed its tunnel session: free Mac localhost:2232
# (refuses, and stops this script, if the listener is not our own sshd).
bash "${here}/spike-seed.sh" unstick "$vm"

rm -f "${state}/known_hosts"
bash "${here}/spike-seed.sh" build "$vm"

prlctl create "$vm" -d "$distribution"
prlctl set "$vm" --cpus "$CPUS" --memsize "$MEMSIZE_MB"
prlctl set "$vm" --device-set net0 --type shared
info="$(prlctl list -i "$vm")"
case "$info" in
  *cdrom0*) prlctl set "$vm" --device-set cdrom0 --image "$iso" ;;
  *) prlctl set "$vm" --device-add cdrom --image "$iso" ;;
esac
prlctl set "$vm" --device-bootorder "cdrom0 hdd0"
bash "${here}/spike-seed.sh" attach "$vm"
prlctl list -i "$vm"
prlctl start "$vm"

cat <<'EOF'
recreate-vm: OK spike-nixos started from the installer ISO with the seed CD.
At the spike-nixos console run:
  sudo nix --extra-experimental-features 'nix-command flakes' run github:vansweej/build-vm#install -- spike-nixos
Then in the guest: sudo poweroff
Then on the Mac:   prlctl set spike-nixos --device-set cdrom0 --disconnect && prlctl start spike-nixos
EOF
