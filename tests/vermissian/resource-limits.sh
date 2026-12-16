#!/usr/bin/env bash
# Eval-only check of vermissian's memory, CPU and IO limits. Each value is the
# exact unit text the evaluated config writes, read with nix eval. Nothing is
# built and no unit is started.
#
# Usage: tests/vermissian/resource-limits.sh [flake-ref]
set -euo pipefail

flake="${1:-.}"
fail=0

# expect <label> <expression over c (config) and hm (joshsymonds HM config)> <expected>
expect() {
  local label=$1 expr=$2 want=$3 got
  got=$(nix eval --raw "$flake#nixosConfigurations.vermissian.config" \
    --apply "c: let hm = c.home-manager.users.joshsymonds; in $expr")
  if [ "$got" = "$want" ]; then
    printf 'ok    %s\n' "$label"
  else
    printf 'FAIL  %s\n  want: %s\n  got:  %s\n' "$label" "$want" "$got" >&2
    fail=1
  fi
}

# app.slice holds the terminal and orrery scopes: 48G RAM cap, 12G swap, no MemoryHigh.
expect "app.slice memory cap" \
  'hm.xdg.configFile."systemd/user/app.slice.d/memory.conf".text or "MISSING"' \
  "$(printf '[Slice]\nMemoryMax=48G\nMemorySwapMax=12G')"

# orrery-node keeps its place in app.slice and gets a floor plus CPU and IO priority.
expect "orrery-node resources" \
  'hm.xdg.configFile."systemd/user/orrery-node.service.d/resources.conf".text or "MISSING"' \
  "$(printf '[Service]\nMemoryLow=1G\nCPUWeight=200\nIOWeight=200')"

# user-1000.slice: user jobs stay off the system's CPU pairs and yield IO. NixOS
# writes asDropin slices as a drop-in, and its text is the unit's systemd.units text.
expect "user-1000.slice system drop-in" \
  'c.systemd.units."user-1000.slice".text or "MISSING"' \
  "$(printf '[Unit]\n\n[Slice]\nAllowedCPUs=2-15,18-31\nIOWeight=75')"

exit "$fail"
