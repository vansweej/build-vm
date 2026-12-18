# spike-nixos: the disposable Parallels spike VM

Status: spike complete (2026-12-18), repo at `ad7b871` (Runs A, B and B2
merged). This document supersedes the spike-related parts of
`docs/ssh-foundation.md`.

## What it is

- One Parallels VM, `spike-nixos`, on the Mac. Every script in this repo
  refuses any other VM name (`ALLOWED_VM` guard), and every `prlctl`
  command names only `spike-nixos`. Other VMs are never touched.
- NixOS aarch64 from this flake: `nixosConfigurations.spike-nixos`
  (`environment = "dev"` plus `profiles/parallels-dev.nix`). The probes
  `spike-nixos-4a`, `spike-nixos-4b` and `spike-nixos-4b2` each add one
  change (see H2).
- Disk: disko (`disk.nix`) on `buildVm.diskDevice` (`/dev/sda`), GPT
  partition labels `disk-main-ESP` (vfat, `/boot`) and `disk-main-root`
  (ext4, `/`). No UUIDs anywhere.
- Network: DHCP on any `en*` NIC via systemd-networkd; DNS from the lease
  via systemd-resolved with `FallbackDNS` empty. No nameserver is
  configured anywhere in this repo.
- `base.nix` asserts that the dev profile is never combined with
  `environment = "prod"`. Prod `builder-base` has no tunnel and no
  console autologin.

## The parallels-dev profile (dev only)

| Piece | What it does |
| --- | --- |
| console autologin | root on the VM console, for debugging without network |
| `ai` user | normal user, not in wheel, no sudo; lingers, so `systemd-run --user` jobs survive logout |
| `spike-tunnel` | autossh reverse tunnel guest -> Mac `10.211.55.2`; Mac `localhost:2232` forwards to the guest's sshd |
| `spike-seed` | boot unit (multi-user.target, RemainAfterExit): imports the keys from the NIXSEED seed CD; exits 0 without the CD |
| `spike-seed-hotplug` | the same import, started by a udev rule (`SYSTEMD_WANTS`) whenever the CD appears, at boot or on a live connect |
| `spike-h2` | root-only console helper for the H2 runs; evidence goes to the root-owned `/var/lib/spike-h2` |
| console font | `ter-v32n` (terminus), so console screenshots are legible |

The tunnel key is pinned on the Mac by one tagged line in
`~/.ssh/authorized_keys`, with these options:

    restrict,port-forwarding,permitlisten="localhost:2232",permitopen="127.0.0.1:9",from="10.211.55.0/24",command="/usr/bin/false"

The guest pins the Mac host key (`HostKeyAlias=spike-mac`). Port 2232 is
spike-only, because the legacy builder tunnel port may be held by other
VMs. Keys are never typed or pasted and never live in this repo: they
travel on the per-VM seed CD built on the Mac.

## Mac-side scripts

| Command | Purpose |
| --- | --- |
| `bash scripts/spike-seed.sh build` | per-VM keys, the NIXSEED seed ISO, the tagged `authorized_keys` line and `~/.local/state/build-vm/spike-nixos/ssh_config` |
| `bash scripts/spike-seed.sh attach` | add the seed CD with `--connect` (VM stopped), then run `connect` |
| `bash scripts/spike-seed.sh connect` | idempotent: connect the seed CD if `prlctl list -i` shows `state=disconnected` |
| `bash scripts/spike-seed.sh detach` | remove the seed CD (VM stopped) |
| `bash scripts/spike-seed.sh unstick` | free a stale Mac `localhost:2232` listener after a guest reset or a snapshot restore |
| `bash scripts/spike-seed.sh teardown` | detach, remove the tagged key line, delete the state dir |
| `SPIKE_VM_DISTRIBUTION=<value> bash scripts/recreate-vm.sh <iso>` | delete (after you type the name) and recreate the VM, connect both CDs, boot the installer |
| `nix run github:vansweej/build-vm#install` | runs `scripts/install.sh` on the installer: disko, then `nixos-install` of `spike-nixos` |

`unstick` kills a listener only if it is sshd or sshd-session, owned by
the current user and bound to loopback; it never kills by port alone. It
waits until each killed pid has exited. A live guest reconnects within
seconds, so a new listener is validated and reported, never killed.

Reach the guest as `ai`:

    ssh -F ~/.local/state/build-vm/spike-nixos/ssh_config spike-nixos

## Recreate from scratch (proven 2026-12-18)

Mac, repo root (`<value>` is the `prlctl create -d` value; here `linux`):

    SPIKE_VM_DISTRIBUTION=<value> bash scripts/recreate-vm.sh <nixos-minimal-aarch64-linux.iso>

Type `spike-nixos` to confirm the delete. Then at the VM console, one
line at a time (there is no clipboard in the guest):

    setfont ter-v32n
    sudo -i
    export NIX_CONFIG='experimental-features = nix-command flakes'
    nix run github:vansweej/build-vm#install
    poweroff

Then on the Mac:

    prlctl set spike-nixos --device-set cdrom0 --disconnect && prlctl start spike-nixos

Wait until `ssh -F ~/.local/state/build-vm/spike-nixos/ssh_config
spike-nixos true` succeeds. Then run `poweroff` in the guest and, on the
Mac, `bash scripts/spike-seed.sh detach` and `prlctl start spike-nixos`.

Recorded run:
- about 6 min 20 s in total;
- the script printed `OK cdrom0 already connected` and `OK cdrom1 already connected`, and no firmware menu appeared;
- the install printed `OK spike-nixos installed`;
- the tunnel was up 20 s after the first disk boot, with no manual seed start, and 15 s after the start that followed the detach.

The only human actions: run the script, type the VM name, the five console lines, one Mac command, then the detach.

## Deploying a repo change to the existing VM

Merge and push to `main`, then at the console (root):

    nixos-rebuild boot --flake github:vansweej/build-vm#spike-nixos --refresh
    reboot

Use `boot` plus `reboot` for deploys. Confirm that
`readlink -f /run/current-system` on the guest equals
`nix eval --raw github:vansweej/build-vm/<REV>#nixosConfigurations.spike-nixos.config.system.build.toplevel.outPath`
on the Mac, then retake the working snapshot.

## Results

### H1: does a hardcoded public resolver fail where DHCP DNS works?

| Network | Mac to 8.8.8.8 | Guest to 8.8.8.8 / 1.1.1.1 | Guest to 10.211.55.1 (DHCP DNS) | Verdict |
| --- | --- | --- | --- | --- |
| home | UDP 36 ms, TCP 57 ms | answers over UDP and TCP | NOERROR, 11-63 ms | refuted |
| office | UDP and TCP time out | UDP and TCP time out | NOERROR, 7 ms over UDP and TCP | supported |

At the office, public resolvers are blocked upstream of Parallels, for
the Mac as well, so this is not Parallels-specific. The DHCP-provided
resolver worked on both networks, which is why the repo configures no
resolver at all.

### H2: does a live `nixos-rebuild switch` freeze the VM?

Each run started from a snapshot and was pinned to one REV (home
`11bb729`, office `ad7b871`).

| Arm | Change | Home | Office | Cost seen |
| --- | --- | --- | --- | --- |
| 4a | /etc marker only | 3/3 ok, switch 2-3 s | 1/1 ok, 3 s | none |
| 4b | MTU 1400, networkd in place | 3/3 ok, applied live | 1/1 ok | tunnel stayed up |
| 4b2 | networkd + resolved swapped for dhcpcd | 3/3 ok, switch 4-5 s | 1/1 ok, 9 s | IP .29 -> .28; tunnel down up to about 60 s, autossh recovered by itself |
| 4c | `nixos-rebuild boot` of 4b2, then reboot | 3/3 ok | 1/1 ok | tunnel down about 15-30 s |

Verdict: the freeze was NOT reproduced (home 12/12, office 4/4, a thin
sample). This establishes only that this configuration family can
live-switch on these revs. It does not explain the original freeze;
possible causes lie outside this test (the earlier hardcoded DNS, a
different guest, Parallels tools).

### AI loop

rsync of a work directory to `spike-nixos:work/` worked. A
`systemd-run --user` job (log file plus a trailing `EXIT` marker) ran for
2 minutes, survived dropping the ssh master connection, and ended with
`EXIT 0`; no tmux fallback was needed.

### Snapshots of the recreated VM

`clean-install` = `{c134c184-6ef1-4761-a809-baead836513f}` (VM id
`{1c521956-daa1-4d6e-bc0d-dc5abe338c33}`).

## Findings and fixes

| Id | Finding | Fix |
| --- | --- | --- |
| A | setting the installer image left cdrom0 disconnected; the VM landed in the EDK2 firmware menu | `recreate-vm.sh` connects cdrom0 and re-checks it after start |
| B | the stock installer ISO does not enable flakes | the `export NIX_CONFIG=...` console line; `install.sh` defaults to `spike-nixos` |
| C | the seed CD (cdrom1) was added disconnected | `attach` uses `--device-add ... --connect`, then `connect` |
| D | a device-unit `.wants` edge never started the seed import: with systemd in stage 1 (`boot.initrd.systemd.enable = true`) the device unit is already plugged before switch-root | a boot unit plus a udev `SYSTEMD_WANTS` hotplug unit; verified at boot and on a live hot connect |
| E | `prlctl list -i` prints no state text for a connected CD, only `state=disconnected` for a disconnected one | both scripts test only for `state=disconnected` |
| F | user `ai` cannot read the system journal | journal evidence comes from the root console and `/var/lib/spike-h2` |
| G | after a snapshot restore the guest clock was about 3.5 min behind while `timedatectl` said synchronized | `spike-h2` restarts systemd-timesyncd before a run (`h2 clock step s=1` seen) |
| H | a Mac-side copy with fixed file names overwrote three raw home run files | results kept from screenshots, monitor logs and the ledger; copy each network to its own directory |

## Troubleshooting

| Symptom | Action |
| --- | --- |
| tunnel down after a reset or snapshot restore, `remote port forwarding failed` | `bash scripts/spike-seed.sh unstick`, then wait up to 120 s |
| VM shows the EDK2 firmware menu | `prlctl set spike-nixos --device-set cdrom0 --connect`, then `prlctl reset spike-nixos` |
| keys not imported, tunnel never comes up | `bash scripts/spike-seed.sh connect` (a live connect starts `spike-seed-hotplug`); check `journalctl -b -u 'spike-seed*'` at the console |
| guest clock behind after a restore | `systemctl restart systemd-timesyncd` at the console (`spike-h2` does this) |
| `spike-h2: command not found` | a snapshot from before Run B was restored; restore a newer one |
| tunnel down for about a minute after the 4b2 switch | expected: the stack swap changes the IP; autossh recovers |

## Forking this repo

To fork this repo, adapt it and stand up your own spike VM, see `docs/fork-guide.md`.

## Caveats

- The H1 verdicts hold only for the recorded networks (home, office) and
  network conditions.
- The H2 results hold only for the recorded REVs, nixpkgs input and VM;
  the office sample is one run per arm.
- The original live-switch freeze was not reproduced and remains
  unexplained.
- Parallels guest tools were never installed in the spike.
