# Security Policy

## Scope

The contracts in `src/` on the current `main` branch, and their deployments on
Base, Robinhood Chain and Arbitrum One listed in the
[README](README.md#deployments). The deploy scripts and the Safe batches in
`script/` are in scope too.

The contracts are immutable: a fix to one is a new deployment. What can be done
at once is to pause swaps or bridging, or to disable a source.

Vulnerabilities in 0x, Uniswap, OKX, Relay or Across belong with those projects.
How these contracts use them is in scope.

## Reporting a vulnerability

Do not open a public issue or pull request with vulnerability details, and do
not test an exploit against the live contracts or other people's funds. Use a
local fork.

Report it through
[GitHub private vulnerability reporting](https://github.com/use-agent-os/agent-os-dex-contracts/security/advisories/new).
If you cannot open that form, open a public issue that asks for a private contact
and says nothing else.

A useful report has:

- The contract, chain and commit or address affected.
- What an attacker can do, and what they need to do it.
- Steps to reproduce, ideally a Foundry test.

Never include private keys, API keys or seed phrases.

## Known limits and earlier findings

Please check [Known limits](README.md#known-limits) and the reports in
[`audits/`](audits/README.md) first. Those reports are reviews written by AI
models, not a formal third-party audit. A new way to exploit something listed
there is still worth reporting.

There is no bug bounty for this repository.
