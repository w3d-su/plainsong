# Agents load a 315-byte root, and the full rules move to project-reference.md

`AGENTS.md` is the root instruction file for Codex and Claude (`CLAUDE.md` imports it, and
`agent.md` is a symlink to it for the project generator and the acceptance harness). It
keeps three sentences: the maintainer decides when a change merges, the relevant
requirements in `project-reference.md` §§1–17 apply to every change, and release
performance work reads `docs/release-performance.md`. The text that was `agent.md` is
`project-reference.md` and is maintained there: a behavior change updates its section in
the same commit, and other documents and source comments cite `project-reference.md §N`.

Why: the old root put 93 KB into every session, about 34,700 tokens on the first request
(38,466 against 3,694 in the audit's runs). Rules that a machine can check moved into CI
in the same change (`Scripts/check-source-boundaries.sh`, `Scripts/ci/change_contracts.py`,
the cross-language protocol test), so they no longer depend on an agent having read them.

What the evidence does and does not show (`docs/evaluations/agent-context/`): the audit's
workers were a small model behind a file broker, on two tasks. On the encoder task every
arm scored 10/10. On the release-policy task the full root scored a median of 11/12 and
the two smaller arms scored 0. A 164-byte root that pointed at the release
gates scored 12, 12 and 12. The 315-byte root adopted here scored 0, 11 and 12 and missed
its registered rule that all three artifacts be valid. No architecture, cross-package or
collaboration task was run. The trial does not establish that the short root is as good as
the full one for the agents that work on this repository. Merging this change accepts that
risk for the smaller context. Rules that CI does not check bind only when an agent opens
the reference: the Zhuyin IME tests, the typing-latency statement, the branch and pull
request workflow, and the duty to update documentation.

Alternatives: keep the full `agent.md` loaded (rejected: its cost is paid by every session,
including ones the text does not bear on). A root of one or two kilobytes carrying the
rules CI cannot check plus a section index of the reference (not taken in this change;
it stays the first option if agents are seen skipping those rules). Citing the old text as
`14e1b24a:agent.md` (rejected: that commit is on a pull request branch and never reaches
`main`, so the citation cannot be opened from a normal clone).

Supersedes: the opening instruction of `agent.md` to read the whole file before writing
any code.
