#!/usr/bin/env bash
#
# Fetches one live OKX DEX swap for a fork test and prints it ABI-encoded as
#   (address to, bytes data, uint256 value, uint256 buyAmount, uint256 minBuyAmount)
# on stdout, which is what `vm.ffi` hands back to Solidity.
#
# Usage: okx-quote.sh <chainId> <sellToken> <buyToken> <sellAmountRaw> <executor> <slippageBps> [extra]
#
# `extra` is appended to the query string as it is, e.g. `disableRFQ=true`.
# The fork tests use it on their later attempts, when the best route cannot
# run under forge.
#
# Needs OKX_API_KEY, OKX_API_SECRET and OKX_API_PASSPHRASE. One call, exactly
# as the gateway makes it on the contract path: GET /api/v6/dex/aggregator/swap
# with the Executor as BOTH `userWalletAddress` and `swapReceiverAddress`, and
# no `feePercent` (the Router has already taken the fee).
#
#   userWalletAddress    is the address that calls the OKX router. Through our
#                        contracts that is the Executor, never the end user:
#                        OKX builds the swap for that caller, and a swap built
#                        for anyone else is one its router may refuse.
#   swapReceiverAddress  makes OKX answer with `dagSwapTo`, which names the
#                        payee in the calldata. Left out, the answer is
#                        `dagSwapByOrderId`, which pays whoever calls.
#
# The secret never reaches argv: the signature is made by python reading the
# environment, and the headers go to curl through a mode-0600 config file.

set -euo pipefail

CHAIN_ID="$1"
SELL="$2"
BUY="$3"
AMOUNT="$4"
EXECUTOR="$5"
SLIPPAGE="$6"
EXTRA="${7:-}"

for name in OKX_API_KEY OKX_API_SECRET OKX_API_PASSPHRASE; do
  if [ -z "${!name:-}" ]; then
    echo "okx-quote.sh: $name is not set" >&2
    exit 1
  fi
done

HOST="${OKX_API_HOST:-https://web3.okx.com}"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
umask 077

# The API takes slippage as a percentage: 100 bps is 1.
SLIPPAGE_PERCENT="$(jq -nr --argjson bps "$SLIPPAGE" '$bps / 100')"

REQUEST_PATH="/api/v6/dex/aggregator/swap?chainIndex=${CHAIN_ID}&amount=${AMOUNT}&fromTokenAddress=${SELL}&toTokenAddress=${BUY}&slippagePercent=${SLIPPAGE_PERCENT}&userWalletAddress=${EXECUTOR}&swapReceiverAddress=${EXECUTOR}"
[ -n "$EXTRA" ] && REQUEST_PATH="${REQUEST_PATH}&${EXTRA}"

# OK-ACCESS-SIGN = base64(HMAC-SHA256(timestamp + "GET" + path-with-query, secret)).
# Prints the timestamp and the signature, one per line.
sign() {
  REQUEST_PATH="$REQUEST_PATH" python3 - <<'PY'
import base64, datetime, hashlib, hmac, os

now = datetime.datetime.now(datetime.timezone.utc)
timestamp = now.strftime("%Y-%m-%dT%H:%M:%S.") + "%03dZ" % (now.microsecond // 1000)
message = timestamp + "GET" + os.environ["REQUEST_PATH"]
digest = hmac.new(os.environ["OKX_API_SECRET"].encode(), message.encode(), hashlib.sha256).digest()
print(timestamp)
print(base64.b64encode(digest).decode())
PY
}

# A signature is good for 30 seconds, so every attempt signs afresh. The API
# rate-limits a burst, and a fork-test run is a burst: back off and try again.
fetch() {
  local attempt signed timestamp signature
  for attempt in 1 2 3 4 5; do
    signed="$(sign)"
    timestamp="$(printf '%s\n' "$signed" | sed -n 1p)"
    signature="$(printf '%s\n' "$signed" | sed -n 2p)"
    printf 'header = "OK-ACCESS-KEY: %s"\nheader = "OK-ACCESS-SIGN: %s"\nheader = "OK-ACCESS-TIMESTAMP: %s"\nheader = "OK-ACCESS-PASSPHRASE: %s"\n' \
      "$OKX_API_KEY" "$signature" "$timestamp" "$OKX_API_PASSPHRASE" >"$TMP/curl.cfg"

    if curl -sS --max-time 25 -K "$TMP/curl.cfg" -o "$TMP/swap.json" "${HOST}${REQUEST_PATH}" 2>"$TMP/curl.err" &&
      jq -e '.code == "0" and (.data[0].tx.data | type == "string")' "$TMP/swap.json" >/dev/null 2>&1; then
      return 0
    fi
    sleep $((attempt * 3))
  done
  echo "okx-quote.sh: no usable answer after 5 attempts" >&2
  cat "$TMP/curl.err" "$TMP/swap.json" >&2 2>/dev/null || true
  return 1
}

fetch

TO="$(jq -er '.data[0].tx.to' "$TMP/swap.json")"
DATA="$(jq -er '.data[0].tx.data' "$TMP/swap.json")"
VALUE="$(jq -er '.data[0].tx.value' "$TMP/swap.json")"
BUY_AMOUNT="$(jq -er '.data[0].routerResult.toTokenAmount' "$TMP/swap.json")"
MIN_BUY="$(jq -er '.data[0].tx.minReceiveAmount' "$TMP/swap.json")"

cast abi-encode "f(address,bytes,uint256,uint256,uint256)" "$TO" "$DATA" "$VALUE" "$BUY_AMOUNT" "$MIN_BUY"
