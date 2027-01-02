# claude-auto

A PowerShell launcher for [Claude Code](https://code.claude.com) on Windows that keeps you working when your Claude subscription hits a usage limit.

It runs `claude` normally on your subscription. When a session ends on a usage-limit message, it relaunches the same conversation (`claude --continue`) on another backend:

| Limit hit | What claude-auto does |
| --- | --- |
| **Opus** limit | Relaunches on the subscription with `--model sonnet` |
| **Sonnet** limit | Relaunches on the subscription with `--model opus` |
| **Session** or **weekly** limit (or both model families limited) | Relaunches on the first configured fallback: **Gemini** (via claude-code-router), then **DeepSeek** |

It saves the reset time, so later launches start on the right backend. Once the reset time passes, it goes back to the subscription automatically.

```
PS> cc
[claude-auto] Starting on Claude subscription - no active limits
  ... you work until the limit hits, press Esc, then /exit ...
[claude-auto] Limit detected (session): "Usage limit reached · continuing automatically at 8:30pm · esc to cancel"; resets Sun Nov 29 8:30 PM
[claude-auto] Relaunching on DeepSeek (deepseek-flash) - subscription limited until Sun Nov 29 8:30 PM
```

---

## Contents

- [Design principles](#design-principles)
- [Requirements](#requirements)
- [Installation](#installation)
- [Backends](#backends)
- [Usage](#usage)
- [How limit detection works](#how-limit-detection-works)
- [State file](#state-file)
- [Self-test](#self-test)
- [Configuration reference](#configuration-reference)
- [Testing it on a real limit](#testing-it-on-a-real-limit)
- [Troubleshooting](#troubleshooting)
- [Known limitations](#known-limitations)
- [Security notes](#security-notes)
- [Ideas / roadmap](#ideas--roadmap)

---

## Design principles

1. **The subscription goes direct to Anthropic.** Subscription runs clear every variable that could redirect Claude Code (`ANTHROPIC_BASE_URL`, `ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN`, model overrides, Bedrock/Vertex switches). Your OAuth login never goes through a proxy or a third-party tool.
2. **A backend never starts without its own credential.** If a fallback backend had no API key, Claude Code could send your subscription token to that third-party URL. claude-auto refuses to start a backend whose credential is missing.
3. **Environment changes are scoped to the child process.** Backend variables are set just before `claude` starts and restored right after it exits, even on error. Your shell is left unchanged.
4. **Keys are never printed or logged.** They are read from environment variables. The status line shows the backend name only.
5. **No relaunch loops.** Only limit messages written during the current run count, and there is a hard cap of 4 launches per invocation.

## Requirements

- Windows with **Windows PowerShell 5.1** or **PowerShell 7+**
- **Claude Code** on `PATH` (`claude --version`). Developed against 2.1.3xx.
- For each fallback you want to use:
  - **Gemini**: [claude-code-router](https://github.com/musistudio/claude-code-router) (`npm i -g @musistudio/claude-code-router`, v3.x) and a Google Gemini API key
  - **DeepSeek**: a DeepSeek API key with a **positive balance**
  - **LM Studio**: LM Studio with its local server enabled on port 1234

## Installation

1. Clone the repo somewhere permanent:

   ```powershell
   git clone https://github.com/<you>/claude-auto.git C:\tools\claude-auto
   ```

2. Allow local scripts, if you haven't already:

   ```powershell
   Set-ExecutionPolicy -Scope CurrentUser RemoteSigned
   ```

3. Add a `cc` shortcut to your PowerShell profile:

   ```powershell
   if (-not (Test-Path $PROFILE)) { New-Item -ItemType File -Force $PROFILE | Out-Null }
   Add-Content $PROFILE "function cc { & 'C:\tools\claude-auto\claude-auto.ps1' @args }"
   ```

4. Set the credentials for the backends you'll use (see [Backends](#backends)), then run:

   ```powershell
   cc -SelfTest
   ```

> **Encoding note:** `claude-auto.ps1` is saved as UTF-8 **with BOM**. Windows PowerShell 5.1 reads BOM-less files as ANSI, which would garble the `·` characters in the detection regexes. Keep the BOM if you edit the file.

## Backends

### `sub`: Claude subscription (default)

- **What it uses:** your normal Claude Code login.
- **Configuration:** none. All routing variables are cleared for this run.

### `gemini`: Google Gemini via claude-code-router

Claude Code only speaks the Anthropic Messages API, and Google's Gemini API doesn't accept that format. [claude-code-router](https://github.com/musistudio/claude-code-router) (ccr) runs a local gateway that translates between the two. claude-auto starts the gateway when needed, bound to `127.0.0.1` only. Only Gemini sessions go through it.

**One-time setup (ccr v3.x)**

ccr 3.x keeps its settings in a local database under `%APPDATA%\claude-code-router`, so setup is done in its web UI:

1. Run `ccr ui`. This starts the service and opens the management UI.
2. **Providers:** add Google Gemini, paste your Gemini API key, and add the model you want (for example the latest Gemini Pro model).
3. **Routing:** make that model the default route.
4. **API Keys:** create a CCR *client key*. This is what Claude Code uses to authenticate to the gateway; it is not the Gemini key.
5. **Server:** confirm the gateway is running. The default is `http://127.0.0.1:3456`.
6. Store the client key for claude-auto. Run this in your own terminal so the key stays out of shared logs:

   ```powershell
   setx CCR_CLIENT_KEY "<ccr client key>"
   ```

7. Optional: `setx CCR_MODEL "<model name as ccr expects it>"`. If it's unset, ccr's default route picks the model.

> ⚠️ ccr can import "a locally logged-in agent account". **Don't import your Claude subscription account into ccr.** That would send your subscription login through a third-party tool, which this project exists to avoid.

**Environment set for the child process**

```
ANTHROPIC_BASE_URL   = $env:CCR_GATEWAY_URL (default http://127.0.0.1:3456)
ANTHROPIC_AUTH_TOKEN = $env:CCR_CLIENT_KEY
ANTHROPIC_MODEL, ANTHROPIC_DEFAULT_{HAIKU,SONNET,OPUS}_MODEL = $env:CCR_MODEL   (only if set)
```

### `deepseek`: DeepSeek (native Anthropic-compatible endpoint)

DeepSeek accepts Anthropic-format requests at `https://api.deepseek.com/anthropic`, so no translator is needed.

```powershell
setx DEEPSEEK_API_KEY "sk-..."        # run in your own terminal
setx DEEPSEEK_MODEL  "deepseek-flash" # optional; this is the default
```

**Environment set for the child process**

```
ANTHROPIC_BASE_URL = https://api.deepseek.com/anthropic
ANTHROPIC_API_KEY  = $env:DEEPSEEK_API_KEY
ANTHROPIC_MODEL, ANTHROPIC_DEFAULT_{HAIKU,SONNET,OPUS}_MODEL = $env:DEEPSEEK_MODEL (default deepseek-flash)
```

DeepSeek returns **HTTP 402** when the account balance is zero. `cc -SelfTest` reports this.

Claude Code may ask once whether to use the custom `ANTHROPIC_API_KEY`. Approve it.

### `lmstudio`: local models through LM Studio

Recent LM Studio versions serve an Anthropic-compatible `/v1/messages` endpoint on the local server.

```powershell
setx LMSTUDIO_MODEL "<model id from GET http://localhost:1234/v1/models>"
```

**Environment set for the child process**

```
ANTHROPIC_BASE_URL             = http://localhost:1234
ANTHROPIC_AUTH_TOKEN           = lmstudio
ANTHROPIC_MODEL, ANTHROPIC_DEFAULT_{HAIKU,SONNET,OPUS}_MODEL = $env:LMSTUDIO_MODEL
CLAUDE_CODE_ATTRIBUTION_HEADER = 0
```

LM Studio is never chosen automatically. Use `-Backend lmstudio`, or add it to `$FallbackOrder`. Small local models struggle with Claude Code's long tool-heavy prompts, so pick the largest coding model your hardware can run, with a large context window.

## Usage

```powershell
cc                         # auto: subscription unless a saved limit is still active
cc -Continue               # same, but resume the last conversation in this folder
cc -Backend gemini         # force the first launch onto a backend: sub | gemini | deepseek | lmstudio
cc -Status                 # show saved limits and which backend auto would pick
cc -Reset                  # forget saved limits (go back to the subscription now)
cc -SelfTest               # offline tests + live endpoint checks
cc -- --verbose            # anything after the named parameters is passed to claude
cc -Continue -- -p "status?"
```

- **`-Backend`** forces only the **first** launch. If a forced `sub` run then hits a limit, claude-auto still switches.
- **Exit code** is `claude`'s exit code. If a backend can't start (for example a missing key), it is `1`.
- **Relaunches** always use `--continue`. The one exception is `$DeepSeekContinue = $false`; see [Configuration reference](#configuration-reference).
- **`--model` and family switches:** if you passed `--model` and claude-auto switches model family, your `--model` is replaced.

### Status line colours

| Colour | Meaning |
| --- | --- |
| Green | Claude subscription |
| Blue | Gemini via ccr |
| Magenta | DeepSeek |
| Yellow | LM Studio, or a limit-detected / warning message |
| Red | Error (backend refused, loop guard reached) |

## How limit detection works

When `claude` exits after a **subscription** run, claude-auto reads Claude Code's own session transcripts. Fallback runs are never checked: their errors look different, and checking them could cause loops.

### Where transcripts live

```
%USERPROFILE%\.claude\projects\<project-folder-with-separators-replaced-by-dashes>\<session-id>.jsonl
```

Each file holds one JSON object per line.

- **Timestamps:** conversation, system and error lines have a UTC `timestamp`. Metadata lines (`ai-title`, `last-prompt`, `mode`, `permission-mode`, …) have none, and claude-auto ignores them.

- **API errors** are stored as synthetic assistant messages:

  ```json
  {"type":"assistant","isApiErrorMessage":true,"error":"authentication_failed",
   "message":{"model":"<synthetic>","content":[{"type":"text","text":"Login expired · Please run /login"}]},
   "timestamp":"2026-11-20T19:25:15.304Z", ...}
  ```

- **Usage-limit notices** (as recorded by Claude Code 2.1.302) are system lines:

  ```json
  {"type":"system","subtype":"informational",
   "content":"Usage limit reached · continuing automatically at 8:30pm · esc to cancel",
   "timestamp":"2026-11-02T00:34:03.504Z", ...}
  ```

  Shortly before the hard limit, Claude Code also injects a meta *user* line with `"usageLimitNote":"wrap_up"`. claude-auto doesn't act on that one.

### What claude-auto checks

1. **Files:** every `*.jsonl` under `~/.claude/projects` modified since the run started, including other projects, since limits are account-wide.
2. **Lines:** only lines with a `timestamp` at or after the run's start. An old limit message in a `--continue`d transcript can't trigger a relaunch.
3. **Line types:** only Claude Code's own messages. That means `type: "system"` lines (their `content` string) and assistant lines with `isApiErrorMessage: true`. Ordinary chat text is never matched, so quoting a limit message in a prompt is harmless.
4. **Patterns:** the text is matched against `$LimitPatterns`, a clearly marked block near the top of the script.

```powershell
$LimitPatterns = @(
    '(?i)hit your (?<kind>session|weekly|opus|sonnet)\b[^·\r\n]*?limit\s*·\s*resets\s+(?:at\s+)?(?<reset>[^·\r\n]+)'
    '(?i)usage limit reached\s*·\s*(?:continuing automatically at|resets(?:\s+at)?)\s+(?<reset>[^·\r\n]+)'
)
```

- **`reset` group** (required): the reset time text.
- **`kind` group** (optional): `session`, `weekly`, `opus` or `sonnet`. If it's missing, the limit is treated as `session`.

> **Status of the patterns:** the second pattern matches a real transcript line. The first ("You've hit your … limit · resets …") is based on the message Claude Code shows on screen and **has not yet been checked against a recorded transcript**. If a real limit isn't detected, see [Testing it on a real limit](#testing-it-on-a-real-limit) to adjust it.

### Reset-time parsing

Reset times are read as **local** time:

| Text | Result (if "now" is Wed 14:00) |
| --- | --- |
| `3:45pm` | today 15:45 |
| `1:30pm` | tomorrow 13:30 (already past, so it rolls to the next day) |
| `12:00am` | tomorrow 00:00 |
| `Mon 12:00am` | next Monday 00:00 |
| `Wed 1pm` | next Wednesday 13:00 (rolls a week) |
| `8:30pm (America/New_York)` | today 20:30. The trailing zone label is ignored. |
| `17:00` | today 17:00 (24-hour time, no am/pm; rolls to the next day if already past) |
| `Wed 17:00` | next Wednesday 17:00 (today if it is still ahead) |
| `Jan 3, 5pm` | Jan 3 17:00 of the current year (next year if that moment is already past) |
| `Jan 3 at 5:30pm` | Jan 3 17:30 of the current year (next year if already past). The comma and `at` are optional, so `Jan 3 5pm`, `Jan 3, 5:30pm` and `January 3 5pm` work too. Month names can be 3 letters or full, any case. |
| `Jan 3, 17:00` | Jan 3 17:00 (24-hour time after a date) |
| anything else | now + 1 hour, with a warning |

## State file

`%USERPROFILE%\.claude-auto-state.json`:

```json
{
  "subBlockedUntil": "2026-11-30T01:30:00.0000000Z",
  "opusBlockedUntil": null,
  "sonnetBlockedUntil": null,
  "lastReason": "session limit at 2026-11-28T21:54:12: Usage limit reached · continuing automatically at 8:30pm · esc to cancel",
  "updated": "2026-11-28T21:54:12-05:00"
}
```

Auto mode decides as follows:

1. If `subBlockedUntil` is still in the future, it uses the first configured fallback.
2. If both Opus and Sonnet are blocked, it also uses the first configured fallback.
3. If only Opus is blocked, it uses the subscription with `--model sonnet`.
4. If only Sonnet is blocked, it uses the subscription with `--model opus`.
5. Otherwise it uses the plain subscription.

Expired entries are simply ignored. `cc -Reset` deletes the file.

## Self-test

`cc -SelfTest` runs:

- **Offline unit tests:**
  - reset-time parsing
  - transcript detection against synthetic transcripts in a temp folder: old messages ignored, quoted chat ignored, metadata ignored, and each message format recognized
  - the auto-choice logic and argument handling
- **Live checks:**
  - **LM Studio:** whether the server is up, and which models are loaded
  - **Gemini via ccr:** a tiny `/v1/messages` request through the gateway, if `CCR_CLIENT_KEY` is set and the gateway is listening
  - **DeepSeek:** a tiny request, and a request whose history contains a Claude **thinking block** with a signature. The second one simulates what `--continue` sends after a Claude session.

No key is ever printed. Only HTTP status codes and short error bodies are shown.

## Configuration reference

### Variables at the top of `claude-auto.ps1`

| Variable | Default | Purpose |
| --- | --- | --- |
| `$FallbackOrder` | `@('gemini','deepseek')` | Backends tried for session/weekly limits. The first one with credentials wins. |
| `$DeepSeekContinue` | `$true` | Set to `$false` if DeepSeek rejects `--continue` on Claude transcripts. The fallback then starts a fresh session. |
| `$LimitPatterns` | see above | Detection regexes |
| `$MaxLaunches` | `4` | Loop guard |
| `$StateFile` | `~/.claude-auto-state.json` | State location |

### Environment variables

Process values take priority; otherwise the User-level values set with `setx` are used, so a new shell isn't needed after `setx`.

| Variable | Used by |
| --- | --- |
| `CCR_CLIENT_KEY` | gemini (required) |
| `CCR_MODEL` | gemini (optional) |
| `CCR_GATEWAY_URL` | gemini (optional, default `http://127.0.0.1:3456`) |
| `DEEPSEEK_API_KEY` | deepseek (required) |
| `DEEPSEEK_MODEL` | deepseek (optional, default `deepseek-flash`) |
| `LMSTUDIO_MODEL` | lmstudio (required) |

## Testing it on a real limit

1. Run `cc -SelfTest` and make sure your fallback's live check returns HTTP 200.
2. Work normally with `cc`.
3. When the usage-limit message appears, Claude Code 2.1.3xx waits ("continuing automatically at …") instead of exiting. Press **Esc**, then type **`/exit`**.
4. You should see a yellow `Limit detected (...)` line, then a `Relaunching on ...` line.
5. If nothing happens, look at what was recorded. Run this from the project's transcript folder:

   ```powershell
   cd "$env:USERPROFILE\.claude\projects\<your-project-folder>"
   Get-ChildItem *.jsonl | Sort LastWriteTime | Select -Last 1 |
     Select-String -Pattern 'limit' | Select -Last 3 | % { $_.Line.Substring(0, [Math]::Min(600, $_.Line.Length)) }
   ```

   Then update `$LimitPatterns` to match the line's `content` (system line) or `message.content[].text` (API error line). Please open an issue with the exact message text, so the pattern can be fixed for everyone.
6. Run `cc -Status` to check the stored reset time.

## Troubleshooting

| Symptom | Cause / fix |
| --- | --- |
| `Refusing to launch DeepSeek` / `Refusing to launch Gemini` | The required credential env var isn't set. This is deliberate. |
| DeepSeek HTTP **402** | The DeepSeek account has no balance. Top it up. |
| DeepSeek HTTP **401** | Wrong or revoked key |
| `ccr gateway not reachable` | Run `ccr ui`, check **Server**, and make sure a provider, a model and a client key exist |
| Gemini requests fail with a model error | Set `CCR_MODEL` to the exact name ccr expects, or fix ccr's default route |
| Limit message shown but no relaunch | You must exit Claude Code (Esc, then `/exit`). If it still doesn't switch, the pattern didn't match; see above. |
| Garbled `Â·` characters or the patterns never match | The script lost its UTF-8 BOM. Re-save it as "UTF-8 with BOM". |
| Extra arguments ignored or rejected | Put Claude Code arguments after `--`: `cc -- --model opus` |
| Claude Code's interface looks broken | Don't wrap the launcher in something that captures its output (`$x = cc`). claude needs the real console. |

## Known limitations

- **Detection runs only after `claude` exits.** Claude Code 2.1.3xx waits on a limit instead of exiting, so you have to exit by hand.
- **The "You've hit your … limit" pattern is unconfirmed.** It hasn't been seen in a recorded transcript yet.
- **The generic "Usage limit reached" notice doesn't say which limit was hit.** It's treated as a session limit, so it goes to the fallback rather than switching model family.
- **DeepSeek and thinking blocks are untested.** Whether DeepSeek accepts `--continue` on transcripts containing Claude thinking blocks depends on DeepSeek's server. Use `cc -SelfTest`, and set `$DeepSeekContinue = $false` if it fails.
- **Gemini's quality depends on ccr.** Tool-use translation and model behaviour come from ccr and Gemini; expect differences from Claude.
- **Windows only** (PowerShell, `setx`, User-level environment).

## Security notes

- No secrets are stored in this repo or written by the script. The state file holds timestamps and the limit message only.
- Keys are read from environment variables at launch and passed only to the child `claude` process.
- Set keys with `setx` **in your own terminal**, not inside an AI coding session, so they don't end up in transcripts.
- User-level environment variables are stored in the registry (`HKCU\Environment`) in plain text. That's the same exposure as any `setx` key; use a secret manager if that's a concern.
- claude-auto starts ccr with `--host 127.0.0.1` and discards its output, because that output includes a management URL with an access token.

## Ideas / roadmap

- **In-session model switching with a Claude Code mod.** A `turn.step` hook can send a request to a different model (`yield* next({ ...e, model })`). API/usage-limit errors are not documented as visible to hooks. However, `$.session.usage().rateLimits` (`{ kind, percentUsed, resetsAt }`) and the `session.measure` event could switch Opus to Sonnet **before** the limit is reached.
- **Automatic fresh-session retry** when a fallback rejects a continued transcript.
- **Detection without exiting:** a watcher that tails the transcript and relaunches on the fly.

Contributions and real-world limit message samples are welcome.

## License

[MIT](LICENSE)
