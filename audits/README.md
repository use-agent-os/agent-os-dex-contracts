# Reviews

These reports were written by AI models. They are not a formal third-party
audit, and none of the contracts has had one.

| Report | Reviewer | Date | Revision | Covers |
|---|---|---|---|---|
| [GPT-6.2 Sol](audit-by-gpt-6.2-sol-2026-11-18.md) | GPT-6.2 Sol | 2026-11-18 | `56926a6` | Router, Executor, WrapAdapter |
| [Gemini 4 Carbon](audit-by-gemini-4-carbon-2026-11-18.md) | Gemini 4 Carbon | 2026-11-18 | `56926a6`, fixes at `9c7ce15` | Router, Executor, WrapAdapter |
| [Opus 5.5](audit-by-opus-5.5-2026-11-22.md) | Claude Opus 5.5 | 2026-11-22 | `6b332f9` | The same three, with all five sources and the live configuration |
| [Bridge, GPT-6.2 Sol](agentos-bridge-audit-by-gpt-6.2-sol-2026-11-22.md) | GPT-6.2 Sol | 2026-11-22 | `add7cae` | Bridge |
| [Bridge, Gemini 4 Carbon](agentos-bridge-audit-by-gemini-4-carbon-2026-11-22.md) | Gemini 4 Carbon | 2026-11-22 | `add7cae` | Bridge |

How to read them:

- Each report describes the revision it names, on the date it names. Later
  changes are not reflected: the Bridge reports, for example, predate the
  Bridge's deployment and the `across-v5` source. The
  [main README](../README.md) has the current state.
- Line links point at the current files and may have moved since the revision
  reviewed.
- Some findings are still open. The Opus 5.5 report lists the status of the
  2026-11-18 findings.
- The findings are as the reviewer wrote them. The only edits made since are to
  wording: duplicate non-English question text was removed from headings, and
  internal repository names were replaced with "the DEX API" and "the DEX
  frontend".

To report a vulnerability, see [SECURITY.md](../SECURITY.md).
