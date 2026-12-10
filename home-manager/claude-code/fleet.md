# The Fleet

For orientation when the user references another machine. The user is on the
host described in `host.md`. **Do not volunteer that work should move
elsewhere unprompted** — if Josh is doing something on this box, assume
there's a reason. Only suggest a different host when explicitly asked, or
when the current host genuinely cannot do the task (e.g. CUDA work off-gnomon).

All hosts are reachable from each other by hostname (LAN DNS or tailscale
MagicDNS). Use hostnames, not IPs. Ninuan is a laptop and does not accept SSH.
EC2 fleet boxes join the tailnet too, but they are not home hosts; see
Cloud workers (ec2) below.

- **vermissian** — headless NixOS dev box. Ryzen 9 9955HX (16c/32t), 64 GB RAM,
  AMD iGPU. Highest-throughput compile target.
- **gnomon** — NixOS desktop. Ryzen 7 9800X3D (8c, SMT off), 64 GB RAM,
  **RTX 5070 Ti 16 GB**. Only host with discrete GPU / CUDA.
- **ultraviolet** — headless NixOS home server. i3-12300HL, 64 GB RAM. Runs
  Home Assistant, the *arr media stack + SABnzbd, Jellyfin, atticd nix cache,
  cloudflared tunnels, Shimmer and other self-hosted apps. Tailscale exit node.
- **ninuan** — macOS, Apple M5 MacBook Pro. Portable work. No inbound SSH.
- **bluedesert** — small NixOS box, Pentium N4200 + 4 GB. Z-Wave / Home
  Assistant proxy. Resource-constrained; no Claude Code installed there.
- **echelon** — small NixOS box on a separate LAN, reachable via tailscale.
  Same hardware class as bluedesert.

## Builds

**A host's system is built only on that host.** Never build one host's closure
fresh on another: `nixos-rebuild --target-host <host>` always goes with
`--build-host <host>`, or run `update` on the host itself. CUDA builds only on
gnomon. Substituting from a cache (attic on ultraviolet, cache.nixos.org) is
fine. The one exception is bluedesert, which ultraviolet builds. The nix
daemons enforce this (modules/nix/own-builds.nix): a closure built on the wrong
host fails within seconds.

## Useful infra
- **NAS**: Synology DS218+ at `172.31.0.100` (`blackbox`). NFS shares: video,
  music, books, backup, creative. Per-share IP allowlists; vermissian has wide
  access. all_squash → uid 1024, gid 100.
- **Home LAN**: 172.31.0.0/24 (vermissian, gnomon, ultraviolet, bluedesert, NAS).
- **Tailnet**: every host above is on tailscale; ultraviolet and echelon offer
  exit-node service.

## Cloud workers (ec2)

Ephemeral NixOS boxes run in us-west-2 or eu-west-1 for work that outgrows
the home hosts. The `ec2` command runs on vermissian and gnomon, the only
hosts with its AWS credentials.

- `ec2 up <class> [--spot-only]` starts a box of a class. `ec2 up <class> --type
  <t>` puts it on type t with the class's name, tags, disk and toplevel; the
  class's module must suit t. `ec2 up --type <t> --disk <gb> [--spot |
  --spot-only]` starts an ad-hoc box; `--disk` is at most 512. `ec2 help` lists
  the classes. A class takes no `--disk` or `--spot`. `ec2 up` refuses, before
  any launch work, a launch that would take the fleet past the warden's 128 vCPU
  cap; the refusal names the fleet total and the box.
- `ec2 up <class> [--override-input <input> <flake-url>]...` builds the class
  toplevel with those flake input overrides. The flag repeats and works only
  for class launches.
- Several `ec2 up` launches on one host that need a new base image in the same
  region build it once. Each other launch prints a line saying it is waiting for
  the base image, waits for that build, and reuses its image.
- A class with `reboot = true` deploys with switch-to-configuration boot,
  reboots, and waits for a new boot id before the ready line. `<name> ready`
  stays the last stdout line.
- A spot launch makes one EC2 Fleet request (instant, price-capacity-optimized)
  per region, offering the type and the class's `spotFallbackTypes` in every
  zone of the region that offers them; EC2 Fleet picks the pool. Regions go in
  AWS spot placement score order, ties to the cheaper spot price, and a region
  with no spot capacity passes the launch to the next with a one-line note.
  Then, unless `--spot-only`, on-demand with the class's own type, cheapest
  region first, zone by zone. The launch prints `market spot <zone>` (with the
  type appended when it is a fallback) or `market on-demand` before the ready
  line. `--spot-only` (class or ad hoc) makes spot attempts only, never
  on-demand. With no region placing a box, the launch fails naming spot. A
  `spot = false` class refuses it. Ad hoc, it implies `--spot`.
- `ec2 ls` lists pending and running boxes. `ec2 down <name>` terminates one.
  `ec2 console <name>` prints a box's serial console. It reads the live box with
  that name, or with none live the newest terminated one. It works for up to an
  hour after the box ends.
- Names are `<class>-xxx`, or `ec2-xxx` for ad-hoc boxes. Connect with
  `ssh joshsymonds@<name>`. A box keeps its name on the tailnet across reboots.
- A box powers off and terminates after `idleMinutes` with no ssh session, load
  of 1.0 or more, or busyCommand exiting 0. An ssh session counts only when a
  process in its scope is not sshd-session, VBCSCompiler (the Roslyn compiler
  server), or a dotnet MSBuild node (dotnet with MSBuild.dll and /nodemode: in
  its command line); a plain dotnet process still counts. It also terminates at
  `maxHours`. Defaults are 60 minutes idle and 24 hours max.
- The idle guard writes `ec2-fleet-heartbeat <epoch>` to the serial console
  every 30 seconds. The guard powers off a box unreachable (tailnet, sshd) or
  unable to start work (a user.slice unit) for 30 minutes.
- A memory bound caps user.slice at 85% of the box's RAM. Ssh sessions, user
  units (`systemd-run --user`) and Nix builds share it; sshd, tailscaled and
  the idle guard sit outside it. A class sets another percentage with
  `ec2Fleet.memoryMaxPercent` (an integer from 1 to 99). Past the bound the
  kernel OOM-kills inside the slice. Boxes have no swap or zram.
- systemd-oomd also kills the heaviest-reclaiming unit under user.slice when
  memory pressure stalls it 60% of the time for 30 seconds. User managers
  default to OOMPolicy=kill, so a scope or service that loses a process to a
  memory kill is stopped and never exits 0.
- Each memory kill appends one line per killed unit to
  `/run/ec2-memory-kills`, readable by any user and cleared at boot. A line is
  `<ISO-8601 UTC time to the second> <unit> <kernel|oomd>`, with single
  spaces, for example `2026-11-10T22:24:15Z ec2-memory-thrash.service oomd`.
  `kernel` is the kernel's OOM killer; `oomd` is the pressure kill. The unit
  is the one killed: a bare process in an ssh session names that session's
  scope (`session-5.scope`), a user unit its unit name, and app.slice can
  appear for kills under it.
- A job that exits with status 137 may have been memory-killed.
  Read the kill file.
- A command over ssh that exits 255 on a box that answers a new ssh had its
  own session scope killed. Read the kill file.
- A `systemd-run --wait` unit that fails with result oom-kill was killed for
  memory. Read the kill file.
- A Nix daemon error can mean the daemon and its builds were memory-killed.
  Read the kill file.
- The warden terminates the newest boxes while fleet boxes total more than 128
  vCPU, and any box up past its `fleet-max-hours` tag (default 24; a tag above
  48 counts as 24). It also terminates a box whose volumes are not one gp3 root
  volume of at most 512 GB, at 3000 IOPS and 125 MB/s, with DeleteOnTermination
  true. It deletes unattached fleet volumes. `ec2 up` refuses a launch that
  would pass the cap.
- The warden terminates a running box at least 15 minutes up whose newest
  heartbeat is over 15 minutes old, so stopping or crashing the guard ends the
  box.
- Budget is $1,200/month (budget `ec2-fleet`). AWS emails at 50%, 80% and
  100%; at 100% RunInstances, CreateFleet and snapshot creation are denied. The
  launcher can read the budget (`budgets:ViewBudget`); its spend figure lags by
  hours.
- Boxes carry tag:ec2 and cannot reach ultraviolet, the NAS, or the home LAN.
  They hold no agenix secrets. Boxes of a class with `cache = true` carry IAM
  role ec2-fleet-cache, which can open sessions on bucket
  joshsymonds-ec2-fleet-cache--usw2-az1--x-s3 and nothing else. The class's
  prefix is mounted read-write (Mountpoint) at its path, owned by its user:
  commonframe uses /home/cf/.cache/commonframe with prefix commonframe/.
  Objects expire after 14 days. Other boxes carry no role. Keep it that way.
- Boot never waits on the cache mount; a failed mount leaves a cold local
  directory. The bucket is S3 Express One Zone in us-west-2, zone usw2-az1, so
  Ireland boxes reach it cross-region. A box starts warm only when its
  commonframe Sim build matches the one that baked the cache.
- Classes are defined in `hosts/ec2/classes.nix`, with modules in
  `hosts/ec2/classes/`.
