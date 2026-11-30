# promotion.md — claude-auto

Last reviewed: 2026-11-29 (America/New_York).

## What it is

A PowerShell launcher for Claude Code on Windows. It runs `claude` on the subscription, and when a session ends on a usage-limit message it relaunches the same conversation (`claude --continue`) on another backend: Sonnet or Opus on the subscription, then Gemini (via claude-code-router), DeepSeek, or LM Studio. It saves the reset time and returns to the subscription when that time passes.

Public as of 2026-11-28, 11:06 PM ET. MIT license. Repo: https://github.com/bemor187/claude-auto

Weekend of 2026-11-28/29 project. It ties to pi-uploader only in this sense, which the files actually show: that same weekend Claude Code was installed on the pi-uploader overseer as a future (currently deferred) repairer, and pi-uploader's README already lists Claude Code as a way to submit upload jobs to the brain. claude-auto itself does not mention pi-uploader, is Windows-only, and is not running on the Pis.

## Current status

- Shipped as a public repo: `claude-auto.ps1`, README, MIT license. Two commits on `main` (`ec5b6db` initial, `f4214b7` license).
- Windows only (Windows PowerShell 5.1 or PowerShell 7+). Developed against Claude Code 2.1.3xx.
- Design rules that are worth repeating honestly: the subscription goes direct to Anthropic (no proxy); a backend never starts without its own credential; keys are never printed; no relaunch loops (hard cap of 4 launches).
- Known limits (do not paper over them): detection runs only after `claude` exits (on 2.1.3xx you press Esc, then `/exit`); one "You've hit your … limit" pattern is unconfirmed; a generic "Usage limit reached" line is treated as a session limit; DeepSeek plus Claude thinking blocks is untested.

## Real milestones

- Public launch, 2026-11-28: limit detection from the session transcript, model-family hop (Opus ↔ Sonnet), fallbacks to Gemini / DeepSeek / LM Studio, reset-time state file, `cc -SelfTest` / `-Status` / `-Reset`.

## Next up

Roadmap ideas only, not shipping: in-session model switching with a Claude Code mod, automatic fresh-session retry when a fallback rejects a continued transcript, and a watcher that tails the transcript and relaunches mid-session.

## Brag points

- Keeps Claude Code moving when a subscription usage limit hits, instead of sitting idle until reset.
- Subscription traffic never goes through a third-party proxy.
- Refuses to start a fallback that has no key, so the subscription token is not sent to the wrong URL.
- This weekend's pair with pi-uploader: Claude Code on the Windows box (this launcher) and Claude Code installed on the overseer as a deferred future repairer.

## Never claim

- In-session switching, a transcript watcher, or auto-retry of a rejected continued session — those are roadmap ideas.
- That it is anything other than Windows / PowerShell.
- That limit detection is perfect; the README documents known limitations.
- That it runs on the pi-uploader Pis, or that it is wired into the overseer repair loop.
- Invented reliability numbers, success rates, or "always catches the limit."

## Promo status

Public. Daily-build rotation. Lead weekend post for 2026-11-29 evening; do not repeat the morning "just open-sourced" line as the only hook — use the weekend + Claude Code / overseer tie, with the limits above.
