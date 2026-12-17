#!/usr/bin/env bash
# recreate-vm.sh: rebuild the single spike VM spike-nixos from scratch,
# reproducibly: create the VM, attach the installer ISO and the NIXSEED seed
# CD, connect both CDs, start it. The guest side is then a short typed
# sequence at the VM console (printed at the end; no clipboard needed).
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
  *) prlctl set "$vm" --device-add cdrom --image "$iso" --connect ;;
esac
# A newly set image showed state=disconnected and the VM then landed in
# the EDK2 firmware menu, so connect cdrom0 before the first start.
if ! prlctl set "$vm" --device-set cdrom0 --connect; then
  echo "recreate-vm: WARNING: cdrom0 --connect failed while stopped; see the check after start" >&2
fi
prlctl set "$vm" --device-bootorder "cdrom0 hdd0"
bash "${here}/spike-seed.sh" attach "$vm"
prlctl list -i "$vm"
prlctl start "$vm"
sleep 5
# Re-read the CD state now that the VM runs. Only state=connected counts.
info="$(prlctl list -i "$vm")"
cd0="$(printf '%s\n' "$info" | awk '$1 ~ /^cdrom0/ && !found { print; found = 1 }')"
case "$cd0" in
  *state=connected*) echo "recreate-vm: OK cdrom0: ${cd0}" ;;
  *)
    echo "recreate-vm: WARNING: cdrom0 not confirmed connected: ${cd0}" >&2
    echo "recreate-vm: if the console shows the EDK2 firmware menu, run:" >&2
    echo "  prlctl set ${vm} --device-set cdrom0 --connect" >&2
    echo "  prlctl reset ${vm}" >&2
    ;;
esac
bash "${here}/spike-seed.sh" connect "$vm" || true

cat <<'EOF'
recreate-vm: OK spike-nixos started from the installer ISO with the seed CD.
Type at the spike-nixos console, one line at a time:
  setfont ter-v32n
  sudo -i
  export NIX_CONFIG='experimental-features = nix-command flakes'
  nix run github:vansweej/build-vm#install
  poweroff
setfont is optional (bigger font). install defaults to spike-nixos
and asks before it wipes the disk.
Then on the Mac (repo root):
  prlctl set spike-nixos --device-set cdrom0 --disconnect
  prlctl start spike-nixos
  bash scripts/spike-seed.sh connect
EOF
