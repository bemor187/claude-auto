# AGENTS.md

Rules for every coding agent in this repo (Claude Code, GrokBot / Grok Build, local models, any other).

## File claims (owner rule, 2026-12-30)

All agents (Claude, GrokBot / Grok, local models, any other) coordinate through comments on GitHub issues and PRs. Before changing any file:
1. Check open issues and PRs for an active `CLAIM` comment on it.
2. If it is free, post your own `CLAIM` comment listing your files on your issue (or draft PR), then start.
3. The first claim on a file wins. If a file is taken, do not touch it: go back and pick another task.

Claims end when the PR merges or closes, on a `RELEASE` comment, or after 24 hours with no push or comment. Full protocol: [AGENT_CLAIMS.md](AGENT_CLAIMS.md).

Shared logs in this repo, never claimed (add only your own entry): `HANDOFF.md`, `promotion.md`.

## Freebuff

Freebuff works the issues labeled `lane:freebuff`. Its instructions and the paste-once prompt are in [FREEBUFF.md](FREEBUFF.md).

- Work on a branch named `freebuff/issue-N`, where N is the issue number. Never commit to `main`.
- Run the checks listed in FREEBUFF.md under "How a PR gets checked" before opening a PR.
- Open a pull request into `main` whose body says `Closes #N`.
- Never merge your own PR. Brian or Controller reviews and merges.
- Never commit secrets, tokens, passwords, .env files or personal data.
- Skip any issue labeled `needs-brian` or `blocked`.

## Capy

Capy works the issues labeled `lane:capy`.

- Work on a branch named `capy/issue-N`, where N is the issue number. Never commit to the default branch.
- Run the checks listed in FREEBUFF.md under "How a PR gets checked" before opening a PR.
- Open a pull request into `main` whose body says `Closes #N`.
- Never merge your own PR, and never turn on auto-merge.
- Never commit secrets, tokens, passwords, .env files or personal data.
- Skip any issue labeled `needs-brian` or `blocked`.

