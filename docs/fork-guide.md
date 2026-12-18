# Fork guide: stand up your own spike VM

Written against repo state `0fbd26b` (Runs A to C merged). The spike itself,
its results and troubleshooting are in `docs/spike-nixos.md`; this guide
covers what a fork must change. Placeholders: `<org>` and `<repo>` are your
GitHub organisation and repository, `<mac-user>` is your macOS short user
name (`whoami`), `<your-public-key>` is one line of your own SSH public key.

## 1. Who this is for and what you get

This repo is the base that gets forked into an organisation to host the HPM
builder later. A fork gives you today:

- one disposable NixOS aarch64 VM, `spike-nixos`, in Parallels Desktop on
  your own Mac, installed from the official minimal ISO in about 6 minutes;
- a guest -> Mac reverse SSH tunnel (Mac `localhost:2232`) and an
  unprivileged `ai` user for agent jobs (no sudo);
- the Mac-side scripts that create, seed and recreate that VM, and
  eval-only `nix flake check` checks.

It is not a builder yet (section 7). Make the decision in section 5 before
adapting it for the HPM builder.

## 2. Prerequisites on the Mac

| Need | Check |
| --- | --- |
| Parallels Desktop with `prlctl` and `prlsrvctl` | `prlctl --version` |
| Nix with flakes enabled | `nix flake --help`; else add `experimental-features = nix-command flakes` to `~/.config/nix/nix.conf` |
| Remote Login (macOS sshd) on, for your user | System Settings, General, Sharing, Remote Login; or `sudo systemsetup -getremotelogin` |
| Mac sshd host key | `ls /etc/ssh/ssh_host_ed25519_key.pub` (`spike-seed.sh build` reads it) |
| `hdiutil`, `ssh-keygen`, `lsof`, `nc`, `rsync` | built into macOS |

Installer ISO: download the minimal ISO for 64-bit ARM (aarch64) from
https://nixos.org/download together with its published SHA-256, and compare:

    shasum -a 256 <nixos-minimal-aarch64-linux.iso>

`prlctl create -d` value: `recreate-vm.sh` needs it in
`SPIKE_VM_DISTRIBUTION`. Per `man prlctl`, this prints the list of values;
afterwards `prlctl list -a` must not show a new VM. The owner's value was
`linux`.

    prlctl create spike-nixos -d list

Shared network: the guest reaches the Mac at `tunnelTargetHost`, default
`10.211.55.2` in `hosts/default.nix`. That is the Mac's address on the
Parallels Shared network `10.211.55.0/24` (DHCP and DNS at `10.211.55.1`).
Check it:

    ifconfig | grep 'inet 10.211.55.'
    prlsrvctl net info Shared

If your Shared network uses another subnet, change `tunnelTargetHost` and
the `from="10.211.55.0/24"` part of `opts` in `scripts/spike-seed.sh`
together.

## 3. What the scripts change on the Mac

| Item | Created by | Removed by `teardown` |
| --- | --- | --- |
| one line tagged `build-vm-spike-nixos-tunnel` in `~/.ssh/authorized_keys`: only `-R localhost:2232`, only from `10.211.55.0/24`, no shell | `spike-seed.sh build` (rewritten on every build) | yes |
| `~/.ssh/authorized_keys.bak-build-vm`: copy taken before the first edit, never overwritten | `build` | no; restore or delete it yourself |
| state dir `~/.local/state/build-vm/spike-nixos` (honours `XDG_STATE_HOME`): `tunnel_key`, `ai_key`, `seed/`, `seed.iso`, `ssh_config`, `known_hosts` | `build` | yes, the whole dir |
| the seed CD device on the VM | `attach` | yes (`detach`) |
| ssh control sockets `~/.ssh/cm-*` | ssh via that `ssh_config` | no; they close 10 min after last use |
| the VM `spike-nixos` and its snapshots | `recreate-vm.sh` | no |

- Keys: `build` creates `tunnel_key` and `ai_key` only if absent, so a
  recreate reuses them; it always rewrites `seed.iso` and the tagged line.
  Keys never enter the repo and are never typed into the guest.
- The VM: `recreate-vm.sh` deletes an existing `spike-nixos`, with ALL its
  snapshots, only after you type its name. It then creates it (4 CPUs,
  8192 MB, Shared network, installer on cdrom0, boot order cdrom0 then
  hdd0, seed CD attached and connected). Every script refuses any other VM
  name.
- Port 2232: Mac `localhost:2232` forwards to the guest's sshd. After a
  guest kill, reset or snapshot switch, the dead session's Mac sshd keeps
  the port and the new tunnel fails. `spike-seed.sh unstick` kills only
  listeners that are your own `sshd`/`sshd-session` on loopback port 2232,
  refuses anything else, and reports (never kills) a new listener from a
  guest that already reconnected. `recreate-vm.sh` runs it for you.

`teardown` = detach the seed CD, remove the tagged line, delete the state
dir. Stop the VM first: with the VM running and the seed CD attached it
stops at the detach with an error, before removing anything. Full cleanup:

    bash scripts/spike-seed.sh teardown
    prlctl delete spike-nixos
    rm ~/.ssh/authorized_keys.bak-build-vm

## 4. Fork checklist

### 4.1 Repository references

The guest fetches `github:<org>/<repo>` WITHOUT credentials (install,
`nixos-rebuild --flake`, `spike-h2`), so every reference must point at your
fork. Inventory on an unmodified fork (this guide excluded):

    git grep -c vansweej -- . ':!flake.lock' ':!docs/fork-guide.md'

| File | Lines | Change |
| --- | --- | --- |
| `scripts/install.sh` | 2: `ref=` and the `nix eval` disk lookup | flake ref |
| `scripts/recreate-vm.sh` | 1: the printed console sequence | flake ref in the `nix run` line |
| `scripts/spike-h2.sh` | 1: `repo=` | flake ref |
| `flake.nix` | 2: install-app comment, `expectedMessage` in `macuser-assertion` | flake ref; message as below |
| `base.nix` | 2: `macUser` assertion `message`, deploy comment | the message names the owner's accounts: write your own and set `expectedMessage` in `flake.nix` to the same string |
| `README.md` | 1: install app | flake ref |
| `docs/spike-nixos.md` | 4: install, deploy, eval | flake ref |
| `docs/ssh-foundation.md` | 2: historical M0 notes | flake ref, or keep as history |

13 of those 15 lines are flake refs; replace them in one go, then edit the
two messages by hand:

    ORG=<org>; REPO=<repo>
    git grep -l 'github:vansweej/build-vm' -- . ':!docs/fork-guide.md' | xargs sed -i '' "s#github:vansweej/build-vm#github:${ORG}/${REPO}#g"

Confirm nothing is left (prints nothing) and the refs are yours (13):

    git grep -n vansweej -- . ':!docs/fork-guide.md'
    git grep -n "github:${ORG}/${REPO}" | grep -v docs/fork-guide.md | wc -l

### 4.2 hosts/default.nix

Find the owner's Mac user name everywhere BEFORE editing this file (6
lines on an unmodified fork; afterwards at most the 2 history lines in
`docs/ssh-foundation.md`):

    owner="$(sed -n 's/^ *macUser = "\(.*\)";/\1/p' hosts/default.nix)"; git grep -n "$owner"

| Field | Default | What it does | Fork value |
| --- | --- | --- | --- |
| `macUser` | the owner's user | Mac account the guest tunnel logs into (`macUser@tunnelTargetHost`); must be the user who runs the Mac scripts, because `build` edits that user's `~/.ssh/authorized_keys` | `"<mac-user>"` |
| `tunnelTargetHost` | `10.211.55.2` | Mac address on the Shared network | check (section 2) |
| `authorizedKeys` | the owner's key | keys that may log in as `root` and `parallels` on the guest (`base.nix`) | `[ "<your-public-key>" ]`, from `cat ~/.ssh/id_ed25519.pub`; replace, never append |
| `diskDevice` | `/dev/sda` | whole disk that disko wipes; `install.sh` refuses a non-block device | keep for Parallels (SATA) |
| `enableVmTest` | `false` | gates the VM smoke test | keep |

### 4.3 The VM name

`spike-nixos` is guarded in three scripts: `ALLOWED_VM` in
`scripts/spike-seed.sh` and `scripts/recreate-vm.sh`, and the `target`
check in `scripts/install.sh`. Keep the name unless it clashes on your Mac.
To rename, change every hit consistently: the `nixosConfigurations` names
and `hostName` in `flake.nix`, the `dev-merged` check, the probes
`spike-nixos-4a/4b/4b2` (also in `scripts/spike-h2.sh`), the printed
sequence and the docs. The state dir and the key tag follow the name.

    git grep -c spike-nixos -- . ':!docs/fork-guide.md'
    nix flake check

## 5. Decision to make before the HPM builder

Not decided here. The guest installs and rebuilds from the flake ref with
no GitHub credential (project rule: the VM holds no corporate secrets and
no GitHub credential). A PRIVATE repo in the organisation cannot be fetched
that way. Options:

- (a) Keep the fork readable without authentication. Only `public` works:
  GitHub `internal` visibility still requires a signed-in enterprise
  member.
- (b) A read-only token or deploy key on the VM. Breaks the no-credential
  rule; needs a policy decision and a rotation and revocation story.
- (c) Build the closure on the Mac and `nix copy` it to the VM instead of
  fetching from GitHub. Needs an aarch64-linux builder for the Mac (the
  checks here are eval-only) and a redesign of the install path (disko and
  `nixos-install` fetch the flake today).

Rate limit: unauthenticated GitHub API access allows 60 requests per hour
per public IP, and `github:` flake fetches use it; the guest and the Mac
share one public IP. The spike checked `remaining` before each H2 run:

    curl -s https://api.github.com/rate_limit

## 6. Quick start for a fork

Details for each step are in `docs/spike-nixos.md`.

1. Fork into `<org>` and clone it on the Mac.
2. Apply 4.1 (refs and the two messages) and 4.2 (`hosts/default.nix`).
3. Verify: `git grep -n vansweej -- . ':!docs/fork-guide.md'` prints
   nothing, and `nix flake check` passes.
4. Commit and push to `main` of `github:<org>/<repo>`, readable as decided
   in section 5.
5. Download the ISO and check its SHA-256 (section 2); find your
   `prlctl create -d` value.
6. Run `SPIKE_VM_DISTRIBUTION=<value> bash scripts/recreate-vm.sh <iso>`
   and type `spike-nixos` if it asks.
7. At the VM console, the printed lines (`setfont ter-v32n`, `sudo -i`,
   the `NIX_CONFIG` export, `nix run github:<org>/<repo>#install`,
   `poweroff`).
8. Mac: `prlctl set spike-nixos --device-set cdrom0 --disconnect`, then
   `prlctl start spike-nixos`; wait until
   `ssh -F ~/.local/state/build-vm/spike-nixos/ssh_config spike-nixos true`
   succeeds.
9. `poweroff` in the guest, then `bash scripts/spike-seed.sh detach` and
   `prlctl start spike-nixos`.
10. Snapshot: `prlctl snapshot spike-nixos -n clean-install`.
11. Optional H1 check on your network, at the guest console; compare with
    the H1 table in `docs/spike-nixos.md`:

    dig @8.8.8.8 nixos.org +time=3 +tries=1
    dig @8.8.8.8 nixos.org +tcp +time=3 +tries=1
    dig @10.211.55.1 nixos.org
    resolvectl status

## 7. What is NOT here yet for the HPM builder

- Prod `builder-base` has no tunnel; the README marks the Mac-to-guest
  `nix-builder` path as paused.
- Key enrollment and the tunnel design for a long-lived builder are
  undecided; the seed CD and port 2232 are spike-only.
- The HPM build itself was never started.
- The spike VM is disposable and guarded to the single name `spike-nixos`;
  the live-switch freeze seen before the spike was not reproduced and is
  still unexplained.

## 8. Appendix: H2 test helpers (not in the repo)

The spike kept these Mac-side helpers in `~/spike-results`, outside the
repo. Load them in zsh or bash from the repo root. `helpers.sh`:

    SSHCFG="$HOME/.local/state/build-vm/spike-nixos/ssh_config"
    wait_up() { i=0; while [ $i -lt 24 ]; do ssh -F "$SSHCFG" -o ControlMaster=no -o ControlPath=none -o ConnectTimeout=5 spike-nixos true 2>/dev/null && { echo "tunnel up after $((i*5)) s"; return 0; }; i=$((i+1)); sleep 5; done; echo "tunnel NOT up after 120 s"; return 1; }
    snap_id() { grep -oE '\{?[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\}?' "$1" | tail -n 1; }

- `SSHCFG`: the ssh config written by `spike-seed.sh build`.
- `wait_up`: polls the tunnel every 5 s for up to 120 s and prints how
  long it took.
- `snap_id FILE`: prints the last snapshot id in FILE, for example saved
  `prlctl snapshot` output.

`h2-env.sh` reads `guest-ip.txt` (the guest IPv4 address) and `tw.txt` (id
of the snapshot to restore before each run; it must contain `spike-h2`):

    . "$HOME/spike-results/helpers.sh"
    mkdir -p "$HOME/spike-results/h2"
    GUEST_IP="$(cat "$HOME/spike-results/guest-ip.txt")"
    TW="$(cat "$HOME/spike-results/tw.txt")"; echo "TW=$TW"
    restore_tw() { prlctl snapshot-switch spike-nixos -i "$TW" && bash scripts/spike-seed.sh unstick && wait_up; }
    monitor() { while :; do t="$(date +%T)"; if ssh -F "$SSHCFG" -o ControlMaster=no -o ControlPath=none -o ConnectTimeout=5 spike-nixos true 2>/dev/null; then tun=up; else tun=down; fi; if ping -c1 -t2 "$GUEST_IP" >/dev/null 2>&1; then png=up; else png=down; fi; if ssh -F "$SSHCFG" -o ControlMaster=no -o ControlPath=none -o ConnectTimeout=5 -o HostName="$GUEST_IP" -o Port=22 spike-nixos true 2>/dev/null; then dir=up; else dir=down; fi; cpu="$(ps -axo pcpu=,command= | grep -F 'prl_vm_app --vm-name spike-nixos' | grep -v grep | awk '{s+=$1} END {print s+0}')"; echo "$t tunnel=$tun ping=$png direct=$dir cpu=$cpu"; sleep 5; done | tee -a "$1"; }
    cap() { prlctl capture spike-nixos --file "$HOME/spike-results/h2/$1.png" && echo "captured $HOME/spike-results/h2/$1.png"; }
    pull() { rsync -av -e "ssh -F $SSHCFG" spike-nixos:/var/lib/spike-h2/ "$HOME/spike-results/h2/"; }

- `restore_tw`: switches to snapshot `TW`, frees the port, waits for the
  tunnel.
- `monitor LOG`: every 5 s, logs tunnel, ping, the direct port-22 path (no
  route from the Mac in the spike, so expect `down`) and VM CPU.
- `cap NAME`: saves a console screenshot as `h2/NAME.png`.
- `pull`: copies the guest evidence from `/var/lib/spike-h2`.

Lesson: `pull` writes to one fixed directory, and a second network's pull
once overwrote the first network's files. Pull each network into its own
directory instead (usage: `pull_to office`):

    pull_to() { d="$HOME/spike-results/h2-$1"; mkdir -p "$d"; rsync -av -e "ssh -F $SSHCFG" spike-nixos:/var/lib/spike-h2/ "$d/"; }
