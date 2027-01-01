# Freebuff queue: claude-auto

Freebuff works the issues labeled [`lane:freebuff`](https://github.com/bemor187/claude-auto/issues?q=is%3Aopen+label%3Alane%3Afreebuff) in this repo. Brian starts each Freebuff session by hand and pastes the prompt below once.

PRs must come from branches named `freebuff/issue-N`, where N is the issue number. Freebuff never merges its own PRs.

## Paste this into Freebuff

```text
Work the Freebuff queue for bemor187/claude-auto. Read AGENTS.md and FREEBUFF.md first and follow them.

Repeat until the queue is empty or I stop you:
0. First, fix any of your open PRs labeled freebuff-changes-requested, using the reviewer comment. Read the comments with `gh pr view <PR> --comments`, check out that PR with `gh pr checkout <PR>`, fix what the reviewer reported, rerun the checks, push to the same branch, and comment on the PR saying what you changed. Keep the same PR open; the reviewer checks the new commit. Skip anything labeled needs-brian or blocked.
1. Run `git checkout main` and `git pull`.
2. List the queue: `gh issue list -R bemor187/claude-auto --state open --label lane:freebuff --search "sort:created-asc" --limit 100`.
3. Pick the oldest open lane:freebuff issue that has no open PR for it. Check with `gh pr list --state open --search "<N> in:title,body"` and skip the issue if a PR already mentions it. Also skip any issue labeled needs-brian or blocked.
4. If nothing is left to pick, say "Queue empty" and stop.
5. Read the whole issue, including its comments. Post a CLAIM comment on it listing the files you will touch, as AGENTS.md describes.
6. Create the branch `freebuff/issue-<N>` from main and do only what the issue asks.
7. Run the checks listed under "How a PR gets checked" in FREEBUFF.md. Fix what fails and run them again until they pass. If you can't make them pass, say why in the PR.
8. Commit, push the branch, and open a PR into main with `gh pr create`. The PR title names the change, the body includes `Closes #<N>`, and it lists the checks you ran and their results.
9. Go back to step 1 and take the next issue.

Rules:
- PRs must come from branches named `freebuff/issue-N`, where N is the issue number.
- Never merge a PR, never push to main, and never close an issue yourself.
- Never commit secrets, tokens, passwords, .env files or personal data.
- Don't change GitHub workflows, deploy config or files the issue doesn't call for.
- One issue per branch and per PR. If an issue is too big for one session, comment on it saying what's left and move on.
```

## How a PR gets checked

An automatic reviewer uses this list to check each Freebuff PR.

Run from the repo root:

```bash
pwsh -File claude-auto.ps1 -SelfTest
```

The README documents `cc -SelfTest`. Run it on Windows PowerShell.

Every PR must also:

- come from a branch named `freebuff/issue-N`;
- say `Closes #N` in its body and change only what that issue asks;
- contain no secrets, tokens or personal data, and no changes to workflows or deploy config unless the issue asks for them.
