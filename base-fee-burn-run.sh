#!/bin/bash
# base-fee-burn-run.sh — smoke the dedicated base fee burn on the local 4-node chain.
# Usage: ./base-fee-burn-run.sh A|B
# Phase A: four nodes on the new binary, run through block 1800.
# Phase B: pn2 on the baseline binary, three nodes on the new binary.
set -uo pipefail
cd "$(dirname "$0")" || exit 1
export PATH="$HOME/.foundry/bin:$PATH"
phase=${1:-A}
root=$(pwd)
case "$phase" in
  A|B) ;;
  *) echo "usage: $0 A|B" >&2; exit 2 ;;
esac

./stop-network.sh >/dev/null 2>&1 || true
./stop-rpc.sh >/dev/null 2>&1 || true
./reset.sh >/dev/null 2>&1 || true
mkdir -p results
log="results/base-fee-burn-$(date +%Y%m%d-%H%M%S)-$phase.log"
exec > >(tee "$log") 2>&1
echo "phase $phase start $(date '+%F %T')"
echo "binaries: new=$root/bin/new/XDC base=$root/bin/base/XDC"

if [ "$phase" = A ]; then
  XDC="$root/bin/new/XDC" ./start-network.sh >/dev/null || exit 1
  XDC="$root/bin/new/XDC" ./run-node.sh 3 >/dev/null || exit 1
else
  XDC="$root/bin/base/XDC" ./run-node.sh 2 >/dev/null || exit 1
  XDC="$root/bin/new/XDC" ./run-node.sh 0 1 3 >/dev/null || exit 1
fi

source tests/gas2500x-lib.sh
export PATH="$HOME/.foundry/bin:$PATH"
h2d() { [ -n "${1:-}" ] || { echo 0; return; }; python3 -c 'import sys; print(int(sys.argv[1],0))' "$1"; }
rpc2() { local url="http://127.0.0.1:8547" method=$1 params=${2:-[]}; rpc "$url" "$method" "$params" | jq -c '.result'; }
head2() { local h; h=$(rpc2 eth_blockNumber | jq -r .); case "$h" in 0x*) hex2dec "$h";; *) echo -1;; esac; }
block_hex() { printf '0x%x' "$1"; }

wait_rpc_up() {
  local t=0
  while [ "$(head3)" -le 0 ]; do
    [ "$t" -ge 60 ] && { echo "FAIL rpc not up"; return 1; }
    sleep 2; t=$((t+2))
  done
  echo "PASS rpc up head=$(head3)"
}

block_field() { rpc3 eth_getBlockByNumber "[\"$(block_hex "$1")\",false]" | jq -r ".$2 // empty"; }
base_fee_at() {
  local value
  for _ in 1 2 3 4 5; do
    value=$(base_fee "$1")
    [ "$value" != 0 ] && { echo "$value"; return 0; }
    sleep 2
  done
  echo 0
}
owner_at() { rpc3 eth_getOwnerByCoinbase "[\"$1\",\"$(block_hex "$2")\"]" | jq -r .; }
balance_at() { h2d "$(rpc3 eth_getBalance "[\"$1\",\"$(block_hex "$2")\"]" | jq -r .)"; }
verdict() { if [ "$2" = 0 ]; then echo "PASS $1"; else echo "FAIL $1"; fi; }

# send_at <gasprice> — send from pn0's funded signer and wait for its receipt
last_hash=; last_block=0; last_gas=0; last_miner=0x0; last_owner=0x0
send_at() {
  local gp=$1 hash bh out attempt
  for attempt in 1 2 3; do
    out=$(send_from PRIVATE_KEY_0 0x1234567890123456789012345678901234567890 0 "$gp" 2>&1) && { hash=$out; break; }
    echo "send attempt $attempt at $gp failed: $out"
    sleep 3
  done
  [ -n "$hash" ] || { echo "FAIL send at $gp"; return 1; }
  bh=$(hex2dec "$(receipt_field "$hash" blockNumber 90)")
  last_hash=$hash; last_block=$bh
  last_gas=$(hex2dec "$(receipt_field "$hash" gasUsed 10)")
  last_miner=$(block_field "$bh" miner)
  last_owner=$(owner_at "$last_miner" "$bh")
}

wait_rpc_up || exit 1

if [ "$phase" = A ]; then
  wait_head 60 300; verdict S1a-Prague-activation $?
  wait_head 150 300; verdict S1b-Osaka-activation $?
  bf=$(base_fee_at "$(block_hex 151)"); [ "$bf" = 12500000000 ]; verdict "S1b base fee $bf" $?

  # S2 must land after Osaka but before the dedicated burn fork at block 300
  h=$(head3)
  if [ "$h" -lt 290 ]; then
    send_at 13500000000
    bh=$last_block
    if [ "$bh" -ge 300 ]; then
      echo "SKIP S2 receipt landed at $bh (>= burn 300), restart phase A"
    else
      delta=$(( $(balance_at "$last_owner" "$bh") - $(balance_at "$last_owner" $((bh-1))) ))
      want=$(( last_gas * 13500000000 ))
      [ "$delta" = "$want" ]; verdict "S2 pre-burn owner delta=$delta want=$want block=$bh" $?
    fi
  else
    echo "SKIP S2 head already $h at send time"
  fi

  wait_head 300 600; verdict "S3 burn activation reached $(head3)" $?
  send_at 13500000000
  bh=$last_block; gas=$last_gas; owner=$last_owner
  sender=$(addr_of PRIVATE_KEY_0)
  od=$(( $(balance_at "$owner" "$bh") - $(balance_at "$owner" $((bh-1))) ))
  sd=$(( $(balance_at "$sender" $((bh-1))) - $(balance_at "$sender" "$bh") ))
  [ "$od" = "$(( gas * 1000000000 ))" ] && [ "$sd" = "$(( gas * 13500000000 ))" ]
  verdict "S3 post-burn owner=$od sender=$sd gas=$gas block=$bh" $?

  send_at 12500000000
  od=$(( $(balance_at "$last_owner" "$last_block") - $(balance_at "$last_owner" $((last_block-1))) ))
  [ "$od" = 0 ]; verdict "S4 exact-base-fee owner delta=$od" $?

  for spec in 'eth_call|[{"to":"0x0000000000000000000000000000000000000068","data":"0x"},"latest"]' \
              'eth_estimateGas|[{"to":"0x0000000000000000000000000000000000000068"}]' \
              'eth_gasPrice|[]' 'eth_feeHistory|[4,"latest",[25,75]]'; do
    IFS='|' read -r method params <<< "$spec"
    r=$(rpc3 "$method" "$params" | jq -r 'type')
    [ "$r" != null ]; verdict "S5 $method -> $r" $?
  done

  wait_head 1805 4800; verdict "S6 reached block $(head3)" $?
  # The current epoch's cached stats are only materialized on node startup.
  ./stop-network.sh >/dev/null 2>&1 || true
  XDC="$root/bin/new/XDC" ./start-network.sh >/dev/null || exit 1
  XDC="$root/bin/new/XDC" ./run-node.sh 3 >/dev/null || exit 1
  wait_rpc_up || exit 1
  # v2.burned at epoch E is cumulative baseFee x gasUsed over epochs 0..E-1
  # Epoch length is 900 in this fixture; epoch 2's preceding window ends at 1798.
  e=2; last=$((e*900 - 2))
  info=$(rpc3 XDPoS_getBlockInfoByEpochNum "$((e-1))")
  rpc_last=$(printf '%s' "$info" | jq -r '.lastBlock // empty')
  if [ -n "$rpc_last" ] && [ "$rpc_last" -gt 0 ]; then last=$rpc_last; fi
  if [ -n "$last" ] && [ "$last" -gt 0 ]; then
    sum=0; b=1
    while [ "$b" -le "$last" ]; do
      g=$(block_field "$b" gasUsed); [ -n "$g" ] && sum=$(( sum + 12500000000 * $(hex2dec "$g") ))
      b=$((b+1))
    done
    burned=
    for _ in 1 2 3 4 5 6; do
      burned=$(h2d "$(rpc2 eth_getTokenStats "\"$(printf '0x%x' "$e")\"" | jq -r '.v2.burned // empty')")
      [ -n "$burned" ] && [ "$burned" != 0 ] && break
      sleep 5
    done
    [ "$burned" = "$sum" ]; verdict "S6 epoch=$e last=$last header_sum=$sum v2.burned=$burned" $?
  else
    echo "FAIL S6 epoch info missing: $info"
  fi
else
  # Without a user tx after the burn fork the rule difference produces no state change,
  # so send one to force the state root divergence at a known block.
  wait_head 300 600; verdict "B reached burn fork at $(head3)" $?
  send_at 13500000000
  diverge=$((last_block - 1))
  echo "B tx at block $last_block, pn2 should stop at $diverge"
  wait_head $((last_block + 10)) 600; verdict "S7 chain advanced to $(head3)" $?
  h2=$(head2); sleep 12; h2b=$(head2)
  [ "$h2" = "$diverge" ] && [ "$h2b" = "$diverge" ]; verdict "S7 pn2 stuck at $h2/$h2b (want $diverge)" $?
  grep -iE 'invalid state root|invalid block|state root mismatch' "logs/pn2-$(date +%Y%m%d)*.log" 2>/dev/null | tail -3
  [ "$(head3)" -ge "$((last_block + 10))" ]; verdict "S7 new nodes at $(head3)" $?
fi

./stop-network.sh >/dev/null 2>&1 || true
echo "phase $phase end $(date '+%F %T') log=$log"
