# shellcheck shell=bash
# spike-h2: root-only console helper for the spike-nixos H2 freeze runs.
# Installed by profiles/parallels-dev.nix via writeShellApplication, which
# adds the shebang and strict mode (errexit, nounset, pipefail). The guest
# has no clipboard and a small console, so each H2 console action is one
# short command:
#   spike-h2 run <4a|4b|4b2> <n>  build, then switch in a transient unit
#   spike-h2 boot4c <n>           build, then boot 4b2 in a transient
#                                 unit, then reboot after 15 s
#   spike-h2 post4c <n>           checks and journals after that reboot
#   spike-h2 collect <arm> <n>    unit and previous-boot journals after
#                                 a freeze and reset
# The flake rev is only read from /home/ai/spike-rev. Evidence goes ONLY
# to the root-owned /var/lib/spike-h2 (0755 dir, 0644 files), never
# through a path the ai user can write; it holds journal text, no keys.
# Screen lines are cut to 60 columns (ter-v32n is about 64 wide) and the
# summary is reprinted last, ending with one machine-readable line:
#   spike-h2: DONE <label> <n> rc=<rc>

out="/var/lib/spike-h2"
rev_file="/home/ai/spike-rev"
probe="/etc/spike-freeze-probe"
syspath="/run/wrappers/bin:/run/current-system/sw/bin"
repo="github:vansweej/build-vm"
summary="/dev/null"
tag="none"
act=""

usage() {
  echo "usage: spike-h2 run <4a|4b|4b2> <n>" >&2
  echo "       spike-h2 boot4c <n>" >&2
  echo "       spike-h2 post4c <n>" >&2
  echo "       spike-h2 collect <4a|4b|4b2|4c> <n>" >&2
  echo "       n is 1 to 9" >&2
  exit 64
}

die() {
  echo "spike-h2: FAIL $*" >&2
  exit 1
}

# say LINE: append LINE to the summary file; show it cut to 60 columns.
say() {
  printf 'h2 %s\n' "$*" >>"$summary"
  printf 'h2 %s\n' "$*" | cut -c 1-60
}

check_n() {
  case "$1" in
    [1-9]) ;;
    *) usage ;;
  esac
}

check_arm() {
  case "$1" in
    4a | 4b | 4b2) ;;
    *) usage ;;
  esac
}

# prep TAG KIND: root check, safe root-owned evidence dir, fresh summary.
prep() {
  if [ "$(id -u)" -ne 0 ]; then
    die "run me as root at the console"
  fi
  umask 022
  if [ -L "$out" ]; then
    die "${out} is a symlink"
  fi
  install -d -m 0755 -o root -g root "$out"
  if [ "$(stat -c %u "$out")" != "0" ]; then
    die "${out} is not owned by root"
  fi
  tag="$1"
  summary="${out}/${tag}-${2}-summary.txt"
  : >"$summary"
}

# read_rev: read and validate the pinned rev; the file is never written.
read_rev() {
  if [ ! -f "$rev_file" ] || [ -L "$rev_file" ]; then
    die "${rev_file} is missing or a symlink"
  fi
  if [ "$(wc -c <"$rev_file")" -gt 64 ]; then
    die "${rev_file} is too large"
  fi
  rev=""
  IFS= read -r rev <"$rev_file" || true
  case "$rev" in
    "" | *[!0-9a-f]*) die "bad rev in ${rev_file}" ;;
  esac
  if [ "${#rev}" -ne 40 ]; then
    die "rev in ${rev_file} is not 40 hex chars"
  fi
}

# first_iface: the first network interface that is not lo.
first_iface() {
  for dev in /sys/class/net/*; do
    if [ "${dev##*/}" != "lo" ]; then
      echo "${dev##*/}"
      return 0
    fi
  done
  echo "none"
}

# ipv4 IFACE: the first IPv4 address/prefix on IFACE, or nothing.
ipv4() {
  ip -4 -br addr show "$1" 2>/dev/null | awk 'NR == 1 { print $3 }' || true
}

# nameservers: the resolv.conf nameserver addresses on one line.
nameservers() {
  awk '$1 == "nameserver" { print $2 }' /etc/resolv.conf 2>/dev/null | tr '\n' ' ' || true
}

# wait_net: after a network stack swap, wait up to 30 s for an IPv4
# address and a resolv.conf nameserver before evaluating them.
wait_net() {
  waited=0
  while [ "$waited" -lt 30 ]; do
    if [ -n "$(ipv4 "$iface")" ] && [ -n "$(nameservers)" ]; then
      break
    fi
    waited=$((waited + 1))
    sleep 1
  done
  say "net wait s=${waited}"
}

# clock_step: a snapshot restore leaves the clock minutes behind while
# timedatectl still says synchronized, so restart systemd-timesyncd and
# wait up to 30 s for its "Initial clock synchronization" journal line.
# Not stepping within 30 s is reported, never a failure.
clock_step() {
  since="$(date '+%Y-%m-%d %H:%M:%S')"
  systemctl restart systemd-timesyncd 2>/dev/null || true
  stepped="no"
  cwait=0
  while [ "$cwait" -lt 30 ]; do
    tlog="$(journalctl -u systemd-timesyncd -o cat --no-pager --since "$since" 2>/dev/null || true)"
    case "$tlog" in
      *"Initial clock synchronization"*)
        stepped="yes"
        break
        ;;
    esac
    cwait=$((cwait + 1))
    sleep 1
  done
  if [ "$stepped" = "yes" ]; then
    say "clock step s=${cwait}"
  else
    say "clock step none"
  fi
}

# precheck: refuse unless restored from tunnel-works-b; record the start.
precheck() {
  if [ -e "$probe" ]; then
    die "${probe} exists: restore tunnel-works-b first"
  fi
  read_rev
  clock_step
  iface="$(first_iface)"
  ip_before="$(ipv4 "$iface")"
  printf '%s\n' "$ip_before" >"${out}/${tag}-ip-before.txt"
  ntp="$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)"
  say "pre t=$(date -u +%T) ntp=${ntp} rev=${rev:0:12}"
  say "pre iface=${iface} ip=${ip_before}"
}

# build_cfg NAME: nixos-rebuild build of the pinned config NAME, so the
# closure is present before any activation; sets build_rc.
build_cfg() {
  build_rc=0
  cd /root || die "cannot cd to /root"
  t0="$(date +%s)"
  nixos-rebuild build --flake "${repo}/${rev}#${1}" 2>&1 | tee "${out}/${tag}-build.txt" || build_rc=$?
  t1="$(date +%s)"
  say "build rc=${build_rc} s=$((t1 - t0)) cfg=${1}"
}

# sync_start: flush the journal and page cache every 2 s, so a hard reset
# loses at most about 2 s of journal.
sync_start() {
  sync_unit="spike-sync-${tag}"
  sync_rc=0
  systemctl reset-failed "$sync_unit" 2>/dev/null || true
  systemd-run --unit="$sync_unit" --setenv=PATH="$syspath" /bin/sh -c 'while :; do journalctl --sync; sync; sleep 2; done' || sync_rc=$?
  say "sync unit=${sync_unit} rc=${sync_rc}"
}

sync_stop() {
  systemctl stop "$sync_unit" 2>/dev/null || true
}

# run_unit UNIT VERB CFG: nixos-rebuild VERB of the pinned CFG inside the
# transient unit UNIT (it survives the console); sets unit_rc.
run_unit() {
  unit_rc=0
  systemctl reset-failed "$1" 2>/dev/null || true
  t0="$(date +%s)"
  say "${2} start t=$(date -u +%T)"
  systemd-run --unit="$1" --wait --setenv=PATH="$syspath" nixos-rebuild "$2" --flake "${repo}/${rev}#${3}" || unit_rc=$?
  t1="$(date +%s)"
  say "${2} rc=${unit_rc} s=$((t1 - t0)) t=$(date -u +%T)"
}

# arm_checks ARM: the arm-specific post-checks (Runbook Phase 8 Step 2.3).
arm_checks() {
  case "$1" in
    4b2 | 4c) wait_net ;;
  esac
  got="$(cat "$probe" 2>/dev/null || echo MISSING)"
  say "probe=${got}"
  ip_after="$(ipv4 "$iface")"
  changed="no"
  if [ "$ip_after" != "$ip_before" ]; then
    changed="yes"
  fi
  say "ip=${ip_after} ip_changed=${changed}"
  case "$1" in
    4b)
      mtu="$(ip link show "$iface" 2>/dev/null | grep -o 'mtu [0-9]*' || true)"
      dns="$(resolvectl dns "$iface" 2>&1 || true)"
      say "4b ${mtu} (want mtu 1400)"
      say "4b dns=${dns##*: }"
      ;;
    4b2 | 4c)
      act="$(systemctl is-active dhcpcd systemd-networkd systemd-resolved | tr '\n' ' ' || true)"
      say "dhcpcd,networkd,resolved=${act}"
      say "(want active inactive inactive)"
      ;;
  esac
  say "resolv.conf ns=$(nameservers)"
}

# report LABEL N RC: reprint the summary cut to 60 columns (the build log
# scrolled it away), then print the machine-readable DONE line.
report() {
  say "files=${out}/${tag}-*.txt"
  echo "spike-h2: summary ${tag}"
  cut -c 1-60 "$summary"
  echo "spike-h2: DONE ${1} ${2} rc=${3}"
}

do_run() {
  check_arm "$1"
  check_n "$2"
  prep "${1}-${2}" run
  precheck
  sync_start
  build_cfg "spike-nixos-${1}"
  if [ "$build_rc" -ne 0 ]; then
    sync_stop
    say "STOP build failed (not a freeze)"
    report "$1" "$2" "$build_rc"
    exit 1
  fi
  run_unit "spike-switch-${tag}" switch "spike-nixos-${1}"
  arm_checks "$1"
  journalctl -u "spike-switch-${tag}" -o short-monotonic --no-pager >"${out}/${tag}-switch.txt" 2>&1 || true
  journalctl -b -o short-monotonic --no-pager 2>&1 | tail -n 300 >"${out}/${tag}-journal.txt" || true
  sync_stop
  report "$1" "$2" "$unit_rc"
}

do_boot4c() {
  check_n "$1"
  prep "4c-${1}" boot
  precheck
  build_cfg "spike-nixos-4b2"
  if [ "$build_rc" -ne 0 ]; then
    say "STOP build failed (not a freeze)"
    report boot4c "$1" "$build_rc"
    exit 1
  fi
  run_unit "spike-boot-${tag}" boot "spike-nixos-4b2"
  if [ "$unit_rc" -ne 0 ]; then
    say "STOP nixos-rebuild boot failed; not rebooting"
    report boot4c "$1" "$unit_rc"
    exit 1
  fi
  say "reboot in 15 s; then: spike-h2 post4c ${1}"
  report boot4c "$1" 0
  sleep 15
  systemctl reboot
}

do_post4c() {
  check_n "$1"
  prep "4c-${1}" post
  cut -c 1-60 "${out}/${tag}-boot-summary.txt" 2>/dev/null || true
  iface="$(first_iface)"
  ip_before="$(cat "${out}/${tag}-ip-before.txt" 2>/dev/null || echo unknown)"
  say "post t=$(date -u +%T)"
  arm_checks 4c
  journalctl -u "spike-boot-${tag}" -o short-monotonic --no-pager >"${out}/${tag}-boot-unit.txt" 2>&1 || true
  journalctl -b -1 -o short-monotonic --no-pager 2>&1 | tail -n 300 >"${out}/${tag}-journal-b1.txt" || true
  journalctl -b -o short-monotonic --no-pager 2>&1 | tail -n 300 >"${out}/${tag}-journal.txt" || true
  rc=1
  case "${got}|${act}" in
    "4b2:"*"|active "*) rc=0 ;;
  esac
  report post4c "$1" "$rc"
}

do_collect() {
  case "$1" in
    4a | 4b | 4b2)
      unit="spike-switch-${1}-${2}"
      kind="switch"
      ;;
    4c)
      unit="spike-boot-4c-${2}"
      kind="boot-unit"
      ;;
    *) usage ;;
  esac
  check_n "$2"
  prep "${1}-${2}" collect
  ufile="${out}/${tag}-${kind}.txt"
  jb1="${out}/${tag}-journal-b1.txt"
  jb2="${out}/${tag}-journal-b2.txt"
  journalctl -u "$unit" -o short-monotonic --no-pager >"$ufile" 2>&1 || true
  journalctl -b -1 -o short-monotonic --no-pager 2>&1 | tail -n 300 >"$jb1" || true
  journalctl -b -2 -o short-monotonic --no-pager 2>&1 | tail -n 300 >"$jb2" || true
  tail -n 8 "$jb1" | cut -c 1-60 || true
  lines="$(wc -l <"$ufile")"
  say "collect t=$(date -u +%T) unit=${unit} lines=${lines}"
  rc=0
  if [ "$lines" -le 1 ]; then
    rc=1
  fi
  report "collect-${1}" "$2" "$rc"
}

case "${1:-}" in
  run) do_run "${2:-}" "${3:-}" ;;
  boot4c) do_boot4c "${2:-}" ;;
  post4c) do_post4c "${2:-}" ;;
  collect) do_collect "${2:-}" "${3:-}" ;;
  *) usage ;;
esac
