#!/usr/bin/env bash
#
# Fetches one live 0x quote for a fork test and prints it ABI-encoded as
#   (address to, bytes data, uint256 value, uint256 buyAmount, uint256 minBuyAmount)
# on stdout, which is what `vm.ffi` hands back to Solidity.
#
# Usage: quote.sh <chainId> <sellToken> <buyToken> <sellAmountRaw> <taker> <slippageBps>
#
# Two sources, picked by what is available:
#
#   ZEROX_API_KEY set   -> api.0x.org directly, with no integrator fee params.
#                          This is exactly the request the gateway sends on the
#                          contract path.
#   otherwise           -> the public gateway (QUOTE_GATEWAY, default the
#                          production host). Its calldata carries the 0x
#                          integrator fee as well, which changes the amounts
#                          but not the mechanics under test: the taker pays,
#                          and the output lands on the taker.
#
# The key goes to curl through a mode-0600 config file, never argv.

set -euo pipefail

CHAIN_ID="$1"
SELL="$2"
BUY="$3"
AMOUNT="$4"
TAKER="$5"
SLIPPAGE="$6"

NATIVE="0xeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# The free 0x tier and the gateway's own limiter both answer 429/503 under a
# burst, and a fork-test run is a burst. Back off and try again.
fetch() {
  local attempt
  for attempt in 1 2 3 4 5; do
    if curl -sS --fail-with-body --max-time 25 -o "$TMP/body.json" "$@" 2>"$TMP/curl.err" &&
      jq -e '.transaction.data' "$TMP/body.json" >/dev/null 2>&1; then
      return 0
    fi
    sleep $((attempt * 4))
  done
  echo "quote.sh: no usable quote after 5 attempts" >&2
  cat "$TMP/curl.err" "$TMP/body.json" >&2 2>/dev/null || true
  return 1
}

if [ -n "${ZEROX_API_KEY:-}" ]; then
  umask 077
  printf 'header = "0x-api-key: %s"\nheader = "0x-version: v2"\n' "$ZEROX_API_KEY" >"$TMP/curl.cfg"
  fetch -K "$TMP/curl.cfg" \
    "https://api.0x.org/swap/allowance-holder/quote?chainId=${CHAIN_ID}&sellToken=${SELL}&buyToken=${BUY}&sellAmount=${AMOUNT}&taker=${TAKER}&slippageBps=${SLIPPAGE}"
  BUY_AMOUNT="$(jq -er '.buyAmount' "$TMP/body.json")"
  MIN_BUY="$(jq -er '.minBuyAmount' "$TMP/body.json")"
else
  GATEWAY="${QUOTE_GATEWAY:-https://agg.useagentos.dev}"
  # The gateway names the native coin by symbol.
  [ "$(lower "$SELL")" = "$NATIVE" ] && SELL="ETH"
  [ "$(lower "$BUY")" = "$NATIVE" ] && BUY="ETH"
  fetch "${GATEWAY}/v1/quote?chain=${CHAIN_ID}&sell=${SELL}&buy=${BUY}&sellAmountRaw=${AMOUNT}&taker=${TAKER}&slippageBps=${SLIPPAGE}"
  BUY_AMOUNT="$(jq -er '.buyAmount.raw' "$TMP/body.json")"
  MIN_BUY="$(jq -er '.minBuyAmount.raw' "$TMP/body.json")"
fi

TO="$(jq -er '.transaction.to' "$TMP/body.json")"
DATA="$(jq -er '.transaction.data' "$TMP/body.json")"
VALUE="$(jq -er '.transaction.value' "$TMP/body.json")"

cast abi-encode "f(address,bytes,uint256,uint256,uint256)" "$TO" "$DATA" "$VALUE" "$BUY_AMOUNT" "$MIN_BUY"
