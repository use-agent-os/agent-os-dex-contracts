#!/usr/bin/env bash
#
# Fetches one live Uniswap Trading API quote for a fork test and prints it
# ABI-encoded as
#   (address to, bytes data, uint256 value, uint256 buyAmount, uint256 minBuyAmount)
# on stdout, which is what `vm.ffi` hands back to Solidity.
#
# Usage: uniswap-quote.sh <chainId> <sellToken> <buyToken> <sellAmountRaw> <swapper> <slippageBps> [protocols]
#
# `protocols` is a comma-separated list, default V2,V3,V4. The fork tests fall
# back to V2,V3 when a v4 route cannot run under forge.
#
# Needs UNISWAP_API_KEY. Two calls, exactly as the gateway makes them on the
# contract path: POST /quote with the Executor as `swapper` and no
# `integratorFees` (the Router has already taken the fee), then POST /swap for
# the calldata. `x-permit2-disabled: true` asks for the approve-then-swap flow:
# an ERC-20 sell goes through Uniswap's SwapProxy, a native sell straight to
# the Universal Router. The Executor cannot sign a Permit2 message, so the
# default flow is not an option.
#
# The key goes to curl through a mode-0600 config file, never argv.

set -euo pipefail

CHAIN_ID="$1"
SELL="$2"
BUY="$3"
AMOUNT="$4"
SWAPPER="$5"
SLIPPAGE="$6"
PROTOCOLS="${7:-V2,V3,V4}"

if [ -z "${UNISWAP_API_KEY:-}" ]; then
  echo "uniswap-quote.sh: UNISWAP_API_KEY is not set" >&2
  exit 1
fi

HOST="${UNISWAP_API_HOST:-https://trade-api.gateway.uniswap.org/v1}"
NATIVE="0xeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
UNISWAP_NATIVE="0x0000000000000000000000000000000000000000"
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# Uniswap names the native coin by the zero address.
[ "$(lower "$SELL")" = "$NATIVE" ] && SELL="$UNISWAP_NATIVE"
[ "$(lower "$BUY")" = "$NATIVE" ] && BUY="$UNISWAP_NATIVE"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

umask 077
printf 'header = "x-api-key: %s"\nheader = "x-permit2-disabled: true"\nheader = "content-type: application/json"\n' \
  "$UNISWAP_API_KEY" >"$TMP/curl.cfg"

# post <path> <body file> <output file> <jq test the answer must pass>
# The API rate-limits a burst, and a fork-test run is a burst. Back off and
# try again.
post() {
  local attempt
  for attempt in 1 2 3 4 5; do
    if curl -sS --fail-with-body --max-time 25 -K "$TMP/curl.cfg" -X POST \
      --data-binary "@$2" -o "$3" "${HOST}$1" 2>"$TMP/curl.err" &&
      jq -e "$4" "$3" >/dev/null 2>&1; then
      return 0
    fi
    sleep $((attempt * 4))
  done
  echo "uniswap-quote.sh: no usable answer from $1 after 5 attempts" >&2
  cat "$TMP/curl.err" "$3" >&2 2>/dev/null || true
  return 1
}

# The API takes slippage as a percentage: 100 bps is 1.
jq -n \
  --arg sell "$SELL" --arg buy "$BUY" --arg amount "$AMOUNT" --arg swapper "$SWAPPER" \
  --arg protocols "$PROTOCOLS" --argjson chain "$CHAIN_ID" --argjson bps "$SLIPPAGE" '{
    type: "EXACT_INPUT",
    tokenIn: $sell,
    tokenOut: $buy,
    tokenInChainId: $chain,
    tokenOutChainId: $chain,
    amount: $amount,
    swapper: $swapper,
    slippageTolerance: ($bps / 100),
    routingPreference: "BEST_PRICE",
    protocols: ($protocols | split(",")),
    urgency: "normal"
  }' >"$TMP/quote-request.json"

# Only a classic AMM route is a transaction the Executor can send; a UniswapX
# order is a signed intent.
post /quote "$TMP/quote-request.json" "$TMP/quote.json" '.routing == "CLASSIC" and .quote.input.amount'

jq '{quote: .quote, refreshGasPrice: true, simulateTransaction: false, urgency: "normal"}' \
  "$TMP/quote.json" >"$TMP/swap-request.json"
post /swap "$TMP/swap-request.json" "$TMP/swap.json" '.swap.data'

# With no integrator fee there is one output and it is the swapper's.
BUY_AMOUNT="$(jq -er '[.quote.aggregatedOutputs[] | select(.fee != true)][0].amount' "$TMP/quote.json")"
MIN_BUY="$(jq -er '[.quote.aggregatedOutputs[] | select(.fee != true)][0].minAmount' "$TMP/quote.json")"

TO="$(jq -er '.swap.to' "$TMP/swap.json")"
DATA="$(jq -er '.swap.data' "$TMP/swap.json")"
# Hex on the wire ("0x00", "0x2386f26fc10000").
VALUE="$(cast to-dec "$(jq -er '.swap.value' "$TMP/swap.json")")"

cast abi-encode "f(address,bytes,uint256,uint256,uint256)" "$TO" "$DATA" "$VALUE" "$BUY_AMOUNT" "$MIN_BUY"
