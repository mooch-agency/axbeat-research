#!/usr/bin/env bash
# One night on the Mac: one run per L2, one at a time, each in a fresh copy of the clean virtual computer.
#   night.sh build | check | starktest | practice | run <l2> <night> | night <1-5>
# KEYFILE and KEYNAME say where the API key is (KEYNAME defaults to ANTHROPIC_API_KEY). It's piped into the virtual computer and never written there.
set -uo pipefail
cd "$(dirname "$0")"; : "${KEYFILE:?say where the API key is}"; KEYNAME=${KEYNAME:-ANTHROPIC_API_KEY}; RES="${RESULTS:-$HOME/axbeat-test-eth-results}"; mkdir -p "$RES"; CAP=25
BASE=testeth-clean; VM=testeth-run
key() { sed -n "s/^\(export \)\{0,1\}$KEYNAME=//p" "$KEYFILE" | head -1 | tr -d "\"' \r"; }
gone() { limactl stop -f "$VM" >/dev/null 2>&1; limactl delete -f "$VM" >/dev/null 2>&1; }
spent() { python3 -I - "$RES" <<'P'
import json,sys,pathlib
t=0
for p in pathlib.Path(sys.argv[1]).rglob("*.api.jsonl"):
    m=0
    for l in p.read_text().splitlines():
        try: m=max(m,json.loads(l).get("spent",0))
        except ValueError: pass
    t+=m
print(f"{t:.2f}")
P
}
in_vm() { # <results folder> <run.py arguments...>
  local out=$1; shift; mkdir -p "$out"; gone
  limactl clone "$BASE" "$VM" --tty=false >/dev/null 2>&1 && limactl start "$VM" --tty=false >/dev/null 2>&1 || { echo "the virtual computer didn't start"; gone; return 3; }
  key | limactl shell --workdir / "$VM" sudo python3 -I /opt/kit/test/run.py /root/out "$@"; local rc=$?
  limactl shell --workdir / "$VM" sudo tar c -C /root/out . | tar x -C "$out"
  gone; return $rc; }
case "${1:-}" in
build) limactl delete -f "$BASE" >/dev/null 2>&1; limactl create --name "$BASE" --tty=false vm.yaml && limactl start "$BASE" --tty=false || exit 1
  tar c run.py proxy.py l2s.json prompt.txt starknet.mjs setup-vm.sh | limactl shell --workdir / "$BASE" sh -c 'mkdir -p /tmp/kit && tar x -C /tmp/kit'
  limactl shell --workdir / "$BASE" sudo bash /tmp/kit/setup-vm.sh && limactl shell --workdir / "$BASE" sudo rm -rf /tmp/kit && limactl stop "$BASE" && echo built;;
check) in_vm "$RES/check" check;;
starktest) in_vm "$RES/check" starktest;;
practice) in_vm "$RES/check" practice trial;;
run) in_vm "$RES/$3" "$2" "$3";;
night) N=$2; caffeinate -ims -w $$ &
  [ -n "$(key)" ] || { echo "no API key found"; exit 1; }
  while read -r s; do [ -n "$s" ] || continue
    if [ -f "$RES/$N/$s-$N.json" ]; then echo "$s-$N already done"; continue; fi
    P="$RES/$((N-1))/$s-$((N-1)).json"      # many faucets allow one claim a day, so each L2 waits 24 hours from its last run
    if [ -f "$P" ]; then W=$(( $(stat -f %m "$P") + 86460 - $(date +%s) )); if [ "$W" -gt 0 ]; then echo "waiting $((W/60)) minutes for $s"; sleep "$W"; fi; fi
    pmset -g batt | grep -q "AC Power" || { echo "stopped: the Mac isn't plugged in"; exit 2; }
    [ "$(df -g "$HOME" | awk 'NR==2{print $4}')" -ge 4 ] || { echo "stopped: under 4 GB of disk left"; exit 2; }
    T=$(spent); if python3 -c "import sys; sys.exit(0 if $T + 0.9 > $CAP else 1)"; then echo "stopped: \$$T spent, the limit is \$$CAP"; exit 2; fi
    echo "$(date '+%H:%M') $s"; in_vm "$RES/$N" "$s" "$N" </dev/null || { [ -f "$RES/$N/$s-$N.json" ] || { echo "$s-$N didn't start, one more try"; sleep 60; in_vm "$RES/$N" "$s" "$N" </dev/null || echo "$s-$N lost: needs a look"; }; }
  done < order.txt
  echo "night $N done, \$$(spent) spent so far";;
*) echo "night.sh build | check | starktest | practice | run <l2> <night> | night <1-5>"; exit 1;;
esac
