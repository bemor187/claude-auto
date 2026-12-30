# Agent claims: one agent per file

Owner rule (2026-12-30, owner's words): "all agents communicate through github comments on issues and pr. The first to comment on working on a file gets it. the rest get sent back to get another task. We want to eliminate any double work or two agents changing the same files."

This applies to every agent in this repo (Claude Code, GrokBot / Grok Build, Cline, local models, any other) and to people working beside them. Agents coordinate **only** through comments on GitHub issues and pull requests, never through chat or local notes, so every agent sees the same record.

## 1. Before you change anything: check
1. Pick the issue you will work on. If there is none, open one first, so the claim has a home.
2. List every file you expect to change or create.
3. Look for an active claim on any of those files. Search the comments of open issues and of open PRs for each path, for example in GitHub's search box
   `repo:<owner>/<repo> is:open in:comments "demo/car.js"`, or from a shell (the API needs `is:issue` and `is:pr` as two searches):
   `gh api -X GET search/issues -f q='repo:<owner>/<repo> is:open is:issue in:comments "demo/car.js"'`
   `gh api -X GET search/issues -f q='repo:<owner>/<repo> is:open is:pr in:comments "demo/car.js"'`
   Also read the comments on any open issue or PR on the same area. Search can lag a minute, so the re-check in section 2, step 3 still counts.
4. A claim is active until its release (section 4). An active claim on a file means the file is taken.

## 2. Claim: first comment wins
1. If none of your files is taken, post this as a comment on your issue (or your draft PR when there is no issue):

   ```
   CLAIM agent:<your name> branch:<your branch>
   files:
   - path/to/file1
   - path/to/file2
   ```

   Folders are fine (`demo/metro/`) and cover every file in them. Keep the list as narrow as the work.
2. Only start editing after your CLAIM comment is posted.
3. Right after posting, search again. If another active CLAIM on one of your files has an **earlier** comment time than yours, that agent got there first: post `RELEASE agent:<your name>` on your issue, change nothing, and go pick another task. The earliest comment time on GitHub decides; nothing else does.

## 3. When a file is already taken
- Do not edit it, not even a one-line fix. Go back and take another task whose files are free.
- If your task cannot be done without that file, comment on the holder's issue or PR:
  `WAITING agent:<your name> on path/to/file - need: <what you need changed>`
  Then work on something else. The holder may make your change in their PR; otherwise claim the file once it is released.
- Never take over another agent's branch.

## 4. Release
A claim ends when any of these happens:
- The PR that carries it is merged or closed. No comment needed.
- The agent drops the work and comments `RELEASE agent:<name>` (optionally with the files it lets go of).
- It goes stale: no push to its branch and no comment from its agent for **24 hours**. Another agent may then take it by posting a new CLAIM that links the stale one and says `(stale claim taken over)`.
- The owner says so. The owner can move or end any claim at any time.

## 5. Changing a claim mid-task
- Need another file? Check it and claim it with a new CLAIM comment before you touch it. If it is taken, follow section 3.
- Done with some files early? Post `RELEASE agent:<name>` with just those files.

## 6. In the pull request
- Link the claim comment and list the claimed files under **Claimed files** in the PR description.
- The PR changes only claimed files. Anything else, claim first.

## 7. Shared log files
Some files are logs that every PR adds to (the repo's own rule file names them, for example `CHANGELOG.md` or `HANDOFF.md`). They are never claimed. Add only your own entry, never edit or reorder another agent's entry, and if your branch conflicts there, rebase and keep both entries.

## 8. Ownership rules still win
A file or area that the owner gave to one agent (see this repo's `CLAUDE.md` / `AGENTS.md`) counts as permanently claimed by that agent. Other agents do not claim it; they follow section 3.
