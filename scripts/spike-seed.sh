#!/usr/bin/env bash
# spike-seed.sh: Mac-side key plumbing for the single spike VM spike-nixos.
#
# Usage: bash scripts/spike-seed.sh <build|attach|connect|detach|unstick|teardown> [vm-name]
# vm-name defaults to spike-nixos; any other name is refused (single-VM policy).
#
#   build     Create per-VM keys once (tunnel key, ai key) under the state dir,
#             write the NIXSEED seed ISO (tunnel private key, ai public key,
#             Mac sshd host key), (re)write ONE tagged, RESTRICTED line in
#             ~/.ssh/authorized_keys, and write an ssh_config for ai@guest
#             via Mac localhost:2232.
#   attach    Attach the seed ISO to the VM as a CD (VM must be stopped),
#             with --connect, then run connect; only warns if the CD is
#             still disconnected.
#   connect   Idempotent: prlctl list -i shows state=disconnected only for
#             a disconnected drive (a connected one has no state text), so
#             only such a seed CD gets --connect and a re-check (stopped or
#             running VM; on a running guest udev then starts
#             spike-seed-hotplug). Exits 1 if the seed CD line is missing or
#             still shows state=disconnected.
#   detach    Remove the seed CD from the VM (VM must be stopped).
#   unstick   Free Mac localhost:2232 after a guest reset or snapshot-switch.
#             The dead guest's TCP session never closes, so its Mac sshd
#             session keeps the forwarded port and the restored guest's
#             autossh fails with "remote port forwarding failed". Kills a
#             listener only if it is sshd/sshd-session, owned by the current
#             user and bound to loopback; refuses otherwise (never kills by
#             port alone). It waits until each KILLED pid has exited. A live
#             guest's autossh (AUTOSSH_GATETIME=0) reconnects within seconds,
#             so the port may already be held by a NEW listener when unstick
#             returns: that listener is validated and reported, never killed
#             in the same call.
#   teardown  detach, remove the tagged authorized_keys line, delete state.
#
# Port 2232 is spike-only on purpose: the legacy nix-builder tunnel port may
# be held by other VMs. Every subcommand is idempotent. No key is ever typed
# or pasted between Mac and guest, and no key is ever written inside this
# repository.
set -euo pipefail

readonly ALLOWED_VM="spike-nixos"
readonly TUNNEL_PORT="2232"
cmd="${1:-}"
vm="${2:-$ALLOWED_VM}"
if [ "$vm" != "$ALLOWED_VM" ]; then
  echo "spike-seed: refusing VM '${vm}': only ${ALLOWED_VM} may be touched" >&2
  exit 2
fi

state="${XDG_STATE_HOME:-$HOME/.local/state}/build-vm/${vm}"
seed_dir="${state}/seed"
iso="${state}/seed.iso"
tag="build-vm-${vm}-tunnel"
ak="${HOME}/.ssh/authorized_keys"
mac_hostkey_pub="/etc/ssh/ssh_host_ed25519_key.pub"
# restrict: no pty/agent/X11/forwarding; port-forwarding re-enables -L and -R;
# permitlisten pins -R to Mac localhost:2232 (keep equal to TUNNEL_PORT);
# permitopen to a dummy target fences -L; from= limits the key to the
# Parallels Shared network.
opts='restrict,port-forwarding,permitlisten="localhost:2232",permitopen="127.0.0.1:9",from="10.211.55.0/24",command="/usr/bin/false"'

require_stopped() {
  st="$(prlctl status "$vm" 2>&1 || true)"
  case "$st" in
    *stopped*) ;;
    *)
      echo "spike-seed: ${vm} must be stopped first (poweroff in the guest)" >&2
      exit 1
      ;;
  esac
}

remove_tagged_key() {
  if [ -f "$ak" ]; then
    tmp="$(mktemp)"
    grep -v " ${tag}\$" "$ak" >"$tmp" || true
    cat "$tmp" >"$ak"
    rm -f "$tmp"
  fi
}

seed_device() {
  info="$(prlctl list -i "$vm" 2>/dev/null || true)"
  printf '%s\n' "$info" | awk -v p="$iso" 'index($0, p) && !found { print $1; found = 1 }'
}

# seed_line: the whole prlctl list -i line of the seed CD (has its state).
seed_line() {
  info="$(prlctl list -i "$vm" 2>/dev/null || true)"
  printf '%s\n' "$info" | awk -v p="$iso" 'index($0, p) && !found { print; found = 1 }'
}

# connect_seed: make sure the attached seed CD is connected. prlctl list -i
# prints state=disconnected only for a disconnected drive; a connected
# drive's line has no state text (live-verified on a stopped and a running
# VM). A disconnected seed CD gets one --connect and a re-check. On a
# running guest a live connect makes udev start spike-seed-hotplug.
# Returns 1 if the seed CD line is missing or still shows
# state=disconnected.
connect_seed() {
  dev="$(seed_device)"
  dev="${dev%:}"
  case "$dev" in
    cdrom[0-9] | cdrom[0-9][0-9]) ;;
    *)
      echo "spike-seed: no seed CD attached to ${vm} ('${dev}'); run attach first" >&2
      return 1
      ;;
  esac
  line="$(seed_line)"
  if [ -z "$line" ]; then
    echo "spike-seed: ERROR: no prlctl list -i line for the seed CD on ${vm}" >&2
    return 1
  fi
  case "$line" in
    *state=disconnected*) ;;
    *)
      echo "spike-seed: OK ${dev} already connected on ${vm}"
      return 0
      ;;
  esac
  prlctl set "$vm" --device-set "$dev" --connect || true
  line="$(seed_line)"
  case "$line" in
    "")
      echo "spike-seed: ERROR: no prlctl list -i line for the seed CD on ${vm} after --connect" >&2
      return 1
      ;;
    *state=disconnected*)
      echo "spike-seed: ERROR: ${dev} is still disconnected: ${line}" >&2
      return 1
      ;;
  esac
  echo "spike-seed: OK ${dev} connected now on ${vm}"
}

listener_pids() {
  lsof -nP -iTCP:"$TUNNEL_PORT" -sTCP:LISTEN -t 2>/dev/null | sort -u || true
}

# check_listener PID: prints nothing and returns 0 if PID is this user's
# sshd/sshd-session listening only on loopback TUNNEL_PORT; otherwise prints
# the reason and returns 1. Never kills anything. Expects my_uid to be set.
# Word splitting of the listen-address list is intentional.
# shellcheck disable=SC2086
check_listener() {
  lpid="$1"
  comm="$(ps -o comm= -p "$lpid" 2>/dev/null || true)"
  name="${comm##*/}"
  owner_uid="$(ps -o uid= -p "$lpid" 2>/dev/null | tr -d ' ' || true)"
  addrs="$(lsof -nP -a -p "$lpid" -iTCP:"$TUNNEL_PORT" -sTCP:LISTEN -Fn 2>/dev/null | sed -n 's/^n//p' | tr '\n' ' ' || true)"
  case "$name" in
    sshd | sshd-session | "sshd: "* | "sshd-session: "*) ;;
    *)
      echo "pid ${lpid} (${comm}) on port ${TUNNEL_PORT} is not sshd"
      return 1
      ;;
  esac
  if [ "$owner_uid" != "$my_uid" ]; then
    echo "pid ${lpid} is owned by uid '${owner_uid}', not ${my_uid}"
    return 1
  fi
  if [ -z "$addrs" ]; then
    echo "cannot read the listen address of pid ${lpid}"
    return 1
  fi
  for addr in $addrs; do
    case "$addr" in
      "127.0.0.1:${TUNNEL_PORT}" | "[::1]:${TUNNEL_PORT}") ;;
      *)
        echo "pid ${lpid} listens on ${addr}, not loopback"
        return 1
        ;;
    esac
  done
  return 0
}

build() {
  umask 077
  mkdir -p "$seed_dir" "${HOME}/.ssh"
  if [ ! -f "${state}/tunnel_key" ]; then
    ssh-keygen -q -t ed25519 -N "" -C "$tag" -f "${state}/tunnel_key"
  fi
  if [ ! -f "${state}/ai_key" ]; then
    ssh-keygen -q -t ed25519 -N "" -C "build-vm-${vm}-ai" -f "${state}/ai_key"
  fi
  cp "${state}/tunnel_key" "${seed_dir}/tunnel_key"
  cp "${state}/ai_key.pub" "${seed_dir}/ai_keys"
  printf 'spike-mac %s\n' "$(cut -d' ' -f1,2 "$mac_hostkey_pub")" >"${seed_dir}/mac_hostkey"
  rm -f "$iso"
  hdiutil makehybrid -o "$iso" "$seed_dir" -iso -joliet -default-volume-name NIXSEED
  touch "$ak"
  chmod 600 "$ak"
  if [ ! -f "${ak}.bak-build-vm" ]; then
    cp "$ak" "${ak}.bak-build-vm"
  fi
  remove_tagged_key
  printf '%s %s %s\n' "$opts" "$(cut -d' ' -f1,2 "${state}/tunnel_key.pub")" "$tag" >>"$ak"
  cat >"${state}/ssh_config" <<EOF
Host ${vm}
  HostName localhost
  Port 2232
  User ai
  IdentityFile ${state}/ai_key
  IdentitiesOnly yes
  HostKeyAlias ${vm}
  UserKnownHostsFile ${state}/known_hosts
  StrictHostKeyChecking accept-new
  ForwardAgent no
  ControlMaster auto
  ControlPath ~/.ssh/cm-%C
  ControlPersist 10m
EOF
  echo "spike-seed: OK built ${iso}; ssh config at ${state}/ssh_config"
}

attach() {
  if [ ! -f "$iso" ]; then
    echo "spike-seed: ${iso} missing; run build first" >&2
    exit 1
  fi
  if [ -z "$(seed_device)" ]; then
    require_stopped
    prlctl set "$vm" --device-add cdrom --image "$iso" --connect
    echo "spike-seed: OK attached ${iso} to ${vm}"
  else
    echo "spike-seed: OK seed CD already attached to ${vm}"
  fi
  if ! connect_seed; then
    echo "spike-seed: WARNING: seed CD is still disconnected; after start run: bash scripts/spike-seed.sh connect" >&2
  fi
}

detach() {
  dev="$(seed_device)"
  dev="${dev%:}"
  if [ -z "$dev" ]; then
    echo "spike-seed: OK no seed CD attached to ${vm}"
    return 0
  fi
  case "$dev" in
    cdrom[0-9] | cdrom[0-9][0-9]) ;;
    *)
      echo "spike-seed: unexpected device name '${dev}'; not touching it" >&2
      exit 1
      ;;
  esac
  require_stopped
  prlctl set "$vm" --device-del "$dev"
  echo "spike-seed: OK detached ${dev} from ${vm}"
}

# Word splitting of the pid lists is intentional (pids contain no spaces).
# shellcheck disable=SC2086
unstick() {
  my_uid="$(id -u)"
  pids="$(listener_pids)"
  if [ -z "$pids" ]; then
    if nc -z localhost "$TUNNEL_PORT" 2>/dev/null; then
      echo "spike-seed: refusing: localhost:${TUNNEL_PORT} answers but no listener owned by uid ${my_uid} is visible; inspect it manually" >&2
      exit 1
    fi
    echo "spike-seed: OK nothing listens on localhost:${TUNNEL_PORT}; nothing to do"
    return 0
  fi
  for pid in $pids; do
    if ! reason="$(check_listener "$pid")"; then
      echo "spike-seed: refusing: ${reason}" >&2
      exit 1
    fi
  done
  freed=""
  for pid in $pids; do
    if kill "$pid" 2>/dev/null; then
      echo "spike-seed: killed pid ${pid} (sshd tunnel listener on localhost:${TUNNEL_PORT})"
    else
      echo "spike-seed: pid ${pid} already gone"
    fi
    freed="${freed}${freed:+ }${pid}"
  done
  for pid in $pids; do
    tries=0
    while kill -0 "$pid" 2>/dev/null; do
      tries=$((tries + 1))
      if [ "$tries" -gt 10 ]; then
        echo "spike-seed: killed pid ${pid} is still alive after 10 s" >&2
        exit 1
      fi
      sleep 1
    done
  done
  new_pids="$(listener_pids)"
  if [ -z "$new_pids" ]; then
    echo "spike-seed: OK freed; port now free"
    return 0
  fi
  for npid in $new_pids; do
    if reason="$(check_listener "$npid")"; then
      echo "spike-seed: OK freed old pid(s) ${freed}; port now held by pid ${npid} (guest reconnected)"
    else
      echo "spike-seed: WARNING: freed old pid(s) ${freed}, but the new listener is unexpected: ${reason}; not touching it" >&2
      exit 1
    fi
  done
}

teardown() {
  detach
  remove_tagged_key
  rm -rf "$state"
  echo "spike-seed: OK removed ${tag} from ${ak} and deleted ${state}"
}

case "$cmd" in
  build) build ;;
  attach) attach ;;
  connect) connect_seed ;;
  detach) detach ;;
  unstick) unstick ;;
  teardown) teardown ;;
  *)
    echo "usage: bash scripts/spike-seed.sh <build|attach|connect|detach|unstick|teardown> [${ALLOWED_VM}]" >&2
    exit 64
    ;;
esac
