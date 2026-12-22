# Reviews of Bifrost

Bifrost has been reviewed by AI models. These are not audits by a security firm.

| Date | Model | Program | Version | Kind |
|---|---|---|---|---|
| 2026-06 | Gemini | | | code review: security, performance and robustness |
| 2026-06-11 | | Claude Code | 1.3.6 | code review, read only |
| 2026-06-20 | | | 1.4.14 | code review |
| 2026-06-22 | | Claude Code | 1.5.1 | code review |
| 2026-07-08 | | Claude Code | 2.1.2 | security and quality review |
| 2026-07-08 | DeepSeek V4 Flash | opencode | 2.1.2 | security and code quality review |
| 2026-07-08 | Qwen3.6-35B-A3B | opencode | 2.1.2 | code review |
| 2026-08-09 | Qwen3.6-35B-A3B | opencode | | security and code quality review |
| 2026-08-09 | DeepSeek | opencode | | cross-check of the Qwen review above |
| 2026-08-24 | Claude Opus 5 | Claude Code | 2.3.0 | cross analysis, read only |
| 2026-09-24 | | Claude Code | 2.3.2 | code review |
| 2026-09-27 | | Antigravity | 2.3.3 | architecture and security assessment |
| 2026-10-09 | MiMo V2.6 Flash | opencode | 2.3.9 | code review, read only |
| 2026-10-31 | | | 2.4.2 | readiness for open source: secrets, internal data, history and licence |
| 2026-11-08 | | Mistral Vibe | 2.5.0 | code review |
| 2026-11-12 | Gemini | | 2.5.0 | security audit |
| 2026-11-12 | MiMo V2.6 Flash | | 2.5.0 | security audit, read only |
| 2026-12-17 | mistral-5-0-flash | Mistral Vibe 3.2.4 | 2.5.4 | code, security and robustness review, read only |

The Gemini and MiMo security audits used Cloudflare's
[`security-audit`](https://github.com/cloudflare/security-audit-skill) skill.

Each finding is assessed against the code, and the ones that hold are fixed;
the CHANGELOG records the fixes.
