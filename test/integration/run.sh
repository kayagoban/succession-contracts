#!/usr/bin/env bash
# The localnet integration suite — ONE command, ZERO flags.
#
# Boots a fresh anvil, runs the unit suite, then every scenario in
# test/integration/ against the live chain:
#
#   [1/7] boot anvil
#   [2/7] forge test (the unit suite — the nets)
#   [3/7] ceremony.py         the money-lane story (registry -> birth ->
#                             rotation -> guards -> value -> scrapes -> isolation)
#   [4/7] refuel.py           refuel-during-transact
#   [5/7] sovereign_exit.py   the registry-free exit
#   [6/7] coronation.py       the SignerIsChanged announcement + eth_getLogs
#   [7/7] message_lane.py     the serial message lane (SerialSigner): the
#                             vanilla schedule root, leaf-window binding, height
#                             binding, ceiling, graft renewal, stale window, window math
#
# Requirements: foundry (anvil, cast, forge), python3 with web3 + eth-account
# (+ eth-utils / eth-abi), and the repo's lib/ populated (forge install).
# Every scenario redeploys the current bytecode, so the suite always
# exercises whatever the repo holds.
#
# Usage:  bash test/integration/run.sh
# Env:    ANVIL_RPC  (default http://localhost:8545)
set -euo pipefail

cd "$(dirname "$0")/../.."          # repo root
export PATH="$HOME/.foundry/bin:$PATH"
RPC="${ANVIL_RPC:-http://localhost:8545}"

echo "=== [1/7] booting anvil ==="
pkill -x anvil 2>/dev/null || true
sleep 1
anvil --host 127.0.0.1 --port 8545 >/tmp/anvil.log 2>&1 &
# wait for the node to answer
for i in $(seq 1 30); do
  cast block-number --rpc-url "$RPC" >/dev/null 2>&1 && break
  sleep 1
done
cast block-number --rpc-url "$RPC" >/dev/null || { echo "anvil failed to boot; see /tmp/anvil.log"; exit 1; }
echo "anvil up on $RPC"

echo "=== [2/7] forge unit suite ==="
forge test 2>&1 | tail -3

echo "=== [3/7] ceremony ==="
python3 test/integration/ceremony.py --rpc "$RPC"

echo "=== [4/7] refuel-during-transact ==="
python3 test/integration/refuel.py --rpc "$RPC"

echo "=== [5/7] sovereign exit ==="
python3 test/integration/sovereign_exit.py --rpc "$RPC"

echo "=== [6/7] coronation (SignerIsChanged) ==="
python3 test/integration/coronation.py --rpc "$RPC"

echo "=== [7/7] message lane (SerialSigner) ==="
python3 test/integration/message_lane.py --rpc "$RPC"

echo "=== LOCALNET SUITE COMPLETE ==="
