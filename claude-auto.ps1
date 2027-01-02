<#
.SYNOPSIS
  Launch Claude Code on the subscription, and fall back to another backend when a usage limit is hit.

.USAGE
  .\claude-auto.ps1                     # auto: subscription unless a saved limit is still active
  .\claude-auto.ps1 -Continue           # same, resuming the last conversation in this folder
  .\claude-auto.ps1 -Backend gemini     # force the first launch onto a backend (sub|gemini|deepseek|lmstudio)
  .\claude-auto.ps1 -Status             # show the saved state and which backend auto would pick
  .\claude-auto.ps1 -Reset              # delete the saved state (go back to subscription)
  .\claude-auto.ps1 -SelfTest           # offline parser/detection tests + endpoint checks
  .\claude-auto.ps1 -- --verbose        # anything after the named params goes to claude

.NOTES
  - Subscription runs get every ANTHROPIC_* routing variable cleared, so they talk only to Anthropic.
  - Backend variables are set only around the child claude process and restored afterwards.
  - API keys are read from env vars and never printed.
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    [ValidateSet('auto', 'sub', 'gemini', 'deepseek', 'lmstudio')]
    [string]$Backend = 'auto',
    [switch]$Continue,
    [switch]$Status,
    [switch]$Reset,
    [switch]$SelfTest,
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$ClaudeArgs
)

Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
$StateFile    = Join-Path $HOME '.claude-auto-state.json'
$ProjectsDir  = Join-Path $HOME '.claude\projects'
$MaxLaunches  = 4          # hard cap on relaunches per invocation (loop guard)

# Set to $false if `claude --continue` on DeepSeek fails on transcripts with Claude
# thinking blocks. Then the DeepSeek fallback starts a fresh session instead.
# NOT YET VERIFIED. See -SelfTest and the README notes in the reply.
$DeepSeekContinue = $true

$DeepSeekModel = if ($env:DEEPSEEK_MODEL) { $env:DEEPSEEK_MODEL } else { 'deepseek-flash' }

# Session/weekly-limit fallback: the first backend in this list whose credentials are set.
$FallbackOrder = @('gemini', 'deepseek')

# Gemini goes through claude-code-router (ccr) running locally. Only Gemini traffic goes there;
# subscription runs never touch it. CCR_CLIENT_KEY is a CCR client key (created in `ccr ui`),
# NOT the Gemini key. The Gemini key lives in CCR's provider settings.
$CcrGateway = [Environment]::GetEnvironmentVariable('CCR_GATEWAY_URL', 'Process')
if (-not $CcrGateway) { $CcrGateway = [Environment]::GetEnvironmentVariable('CCR_GATEWAY_URL', 'User') }
if (-not $CcrGateway) { $CcrGateway = 'http://127.0.0.1:3456' }

# ===========================================================================
# >>> LIMIT DETECTION PATTERNS: EDIT THESE AFTER THE FIRST REAL HIT <<<
#
# Only transcript lines that Claude Code itself writes are checked:
#   - type "system" lines (their top-level "content" string), e.g. the one already
#     recorded by Claude Code 2.1.302 in a real transcript:
#       "Usage limit reached · continuing automatically at 8:30pm · esc to cancel"
#   - assistant lines with "isApiErrorMessage": true (message.content[].text), which is
#     how API errors are stored, e.g. "Login expired · Please run /login".
# User/assistant chat text is never checked, so quoting a limit message doesn't trigger it.
#
# Each pattern needs a named group "reset". Group "kind" is optional:
# session|weekly → DeepSeek; opus|sonnet → switch model family. Missing kind = session.
# The "You've hit your ... limit" form was given by the user and has NOT been seen
# in a transcript on this PC yet.
# ===========================================================================
$LimitPatterns = @(
    '(?i)hit your (?<kind>session|weekly|opus|sonnet)\b[^·\r\n]*?limit\s*·\s*resets\s+(?:at\s+)?(?<reset>[^·\r\n]+)'
    '(?i)usage limit reached\s*·\s*(?:continuing automatically at|resets(?:\s+at)?)\s+(?<reset>[^·\r\n]+)'
)

# Every variable that can redirect Claude Code. All are cleared for subscription runs.
$ManagedVars = @(
    'ANTHROPIC_BASE_URL', 'ANTHROPIC_API_KEY', 'ANTHROPIC_AUTH_TOKEN', 'ANTHROPIC_MODEL',
    'ANTHROPIC_DEFAULT_HAIKU_MODEL', 'ANTHROPIC_DEFAULT_SONNET_MODEL', 'ANTHROPIC_DEFAULT_OPUS_MODEL',
    'ANTHROPIC_SMALL_FAST_MODEL', 'CLAUDE_CODE_SUBAGENT_MODEL', 'CLAUDE_CODE_ATTRIBUTION_HEADER',
    'CLAUDE_CODE_USE_BEDROCK', 'CLAUDE_CODE_USE_VERTEX'
)

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
function Write-StatusLine([string]$Text, [string]$Color = 'Cyan') {
    Write-Host "[claude-auto] $Text" -ForegroundColor $Color
}

function Get-EnvValue([string]$Name) {
    # Current process first, then the User registry (setx doesn't reach shells that are already open).
    $v = [Environment]::GetEnvironmentVariable($Name, 'Process')
    if (-not $v) { $v = [Environment]::GetEnvironmentVariable($Name, 'User') }
    return $v
}

function ConvertTo-Utc($Value) {
    if ($null -eq $Value) { return $null }
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    try { return [DateTimeOffset]::Parse([string]$Value, [Globalization.CultureInfo]::InvariantCulture).UtcDateTime } catch { return $null }
}

function Read-State {
    $s = @{ subBlockedUntil = $null; opusBlockedUntil = $null; sonnetBlockedUntil = $null; lastReason = $null }
    if (Test-Path $StateFile) {
        try {
            $j = Get-Content $StateFile -Raw | ConvertFrom-Json
            foreach ($k in @('subBlockedUntil', 'opusBlockedUntil', 'sonnetBlockedUntil', 'lastReason')) {
                if ($j.PSObject.Properties[$k]) { $s[$k] = $j.$k }
            }
        } catch { Write-StatusLine "State file unreadable, ignoring it: $StateFile" 'Yellow' }
    }
    return $s
}

function Save-State($s) {
    $out = [ordered]@{}
    foreach ($k in @('subBlockedUntil', 'opusBlockedUntil', 'sonnetBlockedUntil', 'lastReason')) { $out[$k] = $s[$k] }
    $out['updated'] = (Get-Date).ToString('o')
    $out | ConvertTo-Json | Set-Content -Path $StateFile -Encoding UTF8
}

function Test-Active($iso) {
    $t = ConvertTo-Utc $iso
    return ($null -ne $t -and $t -gt [DateTime]::UtcNow)
}

function Format-Local($iso) {
    $t = ConvertTo-Utc $iso
    if ($null -eq $t) { return '?' }
    return $t.ToLocalTime().ToString('ddd MMM d h:mm tt')
}

# Parse "3:45pm", "8:30pm", "3pm", "Mon 12:00am", "Mon 12:00am (America/New_York)",
# "Jan 3, 5pm", "Jan 3 at 5:30pm", "January 3 5pm", "17:00", "Wed 17:00" into a local DateTime.
# A time already past rolls to the next day (or next week for a weekday). A dated time uses
# the year of $Now and rolls to the next year if already past. Returns $null if unparseable.
function ConvertFrom-ResetText([string]$Text, [datetime]$Now = (Get-Date)) {
    if (-not $Text) { return $null }
    $t = ($Text -replace '\(.*?\)', '').Trim()

    # Dated form: "<Mon> <d>[,] [at] <h>[:mm][am|pm]", e.g. "Jan 3, 5pm", "Jan 3 at 5:30pm", "January 3 5pm".
    $dm = [regex]::Match($t, '(?i)^(?<mon>jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\.?\s+(?<day>\d{1,2})(?:st|nd|rd|th)?\s*(?:,|\bat\b)?\s*(?<h>\d{1,2})(?::(?<min>\d{2}))?\s*(?<ap>am|pm)?\b')
    if ($dm.Success) {
        $months = @{ jan = 1; january = 1; feb = 2; february = 2; mar = 3; march = 3; apr = 4; april = 4; may = 5
                     jun = 6; june = 6; jul = 7; july = 7; aug = 8; august = 8; sep = 9; sept = 9; september = 9
                     oct = 10; october = 10; nov = 11; november = 11; dec = 12; december = 12 }
        $month = $months[$dm.Groups['mon'].Value.ToLower()]
        $day = [int]$dm.Groups['day'].Value
        $h = [int]$dm.Groups['h'].Value
        $min = if ($dm.Groups['min'].Success) { [int]$dm.Groups['min'].Value } else { 0 }
        if ($day -lt 1 -or $day -gt [DateTime]::DaysInMonth($Now.Year, $month) -or $min -gt 59) { return $null }
        if ($dm.Groups['ap'].Success) {
            if ($h -lt 1 -or $h -gt 12) { return $null }
            $h = $h % 12
            if ($dm.Groups['ap'].Value -ieq 'pm') { $h += 12 }
        } else {
            # 24-hour form needs HH:mm.
            if (-not $dm.Groups['min'].Success -or $h -gt 23) { return $null }
        }
        $candidate = Get-Date -Year $Now.Year -Month $month -Day $day -Hour $h -Minute $min -Second 0 -Millisecond 0
        if ($candidate -le $Now) { $candidate = $candidate.AddYears(1) }
        return $candidate
    }

    # 12-hour form with optional weekday: "3:45pm", "3pm", "Mon 12:00am".
    $m = [regex]::Match($t, '(?i)^(?:(?<dow>mon|tue|wed|thu|fri|sat|sun)[a-z]*\.?,?\s+)?(?<h>\d{1,2})(?::(?<min>\d{2}))?\s*(?<ap>am|pm)\b')
    if ($m.Success) {
        $h = [int]$m.Groups['h'].Value
        $min = if ($m.Groups['min'].Success) { [int]$m.Groups['min'].Value } else { 0 }
        if ($h -lt 1 -or $h -gt 12 -or $min -gt 59) { return $null }
        $h = $h % 12
        if ($m.Groups['ap'].Value -ieq 'pm') { $h += 12 }
        $candidate = $Now.Date.AddHours($h).AddMinutes($min)
    } else {
        # 24-hour form with optional weekday: "17:00", "Wed 17:00".
        $m = [regex]::Match($t, '(?i)^(?:(?<dow>mon|tue|wed|thu|fri|sat|sun)[a-z]*\.?,?\s+)?(?<h>\d{1,2}):(?<min>\d{2})\b')
        if (-not $m.Success) { return $null }
        $h = [int]$m.Groups['h'].Value
        $min = [int]$m.Groups['min'].Value
        if ($h -gt 23 -or $min -gt 59) { return $null }
        $candidate = $Now.Date.AddHours($h).AddMinutes($min)
    }

    if ($m.Groups['dow'].Success) {
        $days = @{ sun = 0; mon = 1; tue = 2; wed = 3; thu = 4; fri = 5; sat = 6 }
        $target = $days[$m.Groups['dow'].Value.Substring(0, 3).ToLower()]
        $delta = ($target - [int]$Now.DayOfWeek + 7) % 7
        $candidate = $candidate.AddDays($delta)
        if ($candidate -le $Now) { $candidate = $candidate.AddDays(7) }
    } elseif ($candidate -le $Now) {
        $candidate = $candidate.AddDays(1)
    }
    return $candidate
}

function Get-ResetUtc([string]$Text) {
    $local = ConvertFrom-ResetText $Text
    if ($null -eq $local) {
        Write-StatusLine "Could not parse reset time '$Text'; assuming 1 hour from now." 'Yellow'
        $local = (Get-Date).AddHours(1)
    }
    return $local.ToUniversalTime()
}

# Search transcripts for a limit message written at or after $SinceUtc.
# Returns @{ Kind; ResetText; Text; Timestamp; File } for the newest match, or $null.
function Find-LimitMessage([datetime]$SinceUtc, [string]$Root = $ProjectsDir) {
    if (-not (Test-Path $Root)) { return $null }
    $files = Get-ChildItem -Path $Root -Recurse -Filter *.jsonl -File -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTimeUtc -ge $SinceUtc.AddSeconds(-5) }
    $best = $null
    foreach ($f in $files) {
        # Cheap text prefilter before JSON parsing.
        $hits = Select-String -Path $f.FullName -Pattern 'limit' -SimpleMatch -ErrorAction SilentlyContinue
        foreach ($h in $hits) {
            try { $o = $h.Line | ConvertFrom-Json } catch { continue }
            if (-not $o.PSObject.Properties['timestamp']) { continue }   # metadata lines have none
            $ts = ConvertTo-Utc $o.timestamp
            if ($null -eq $ts -or $ts -lt $SinceUtc) { continue }        # only THIS run's messages

            $texts = @()
            $type = if ($o.PSObject.Properties['type']) { $o.type } else { '' }
            if ($type -eq 'system' -and $o.PSObject.Properties['content'] -and $o.content -is [string]) {
                $texts += $o.content
            } elseif ($type -eq 'assistant' -and $o.PSObject.Properties['isApiErrorMessage'] -and $o.isApiErrorMessage) {
                foreach ($c in @($o.message.content)) {
                    if ($c -is [string]) { $texts += $c }
                    elseif ($c.PSObject.Properties['text']) { $texts += $c.text }
                }
            } else { continue }

            foreach ($txt in $texts) {
                foreach ($p in $LimitPatterns) {
                    $m = [regex]::Match($txt, $p)
                    if (-not $m.Success) { continue }
                    $kind = if ($m.Groups['kind'].Success) { $m.Groups['kind'].Value.ToLower() } else { 'session' }
                    if ($null -eq $best -or $ts -gt $best.Timestamp) {
                        $best = @{ Kind = $kind; ResetText = $m.Groups['reset'].Value.Trim(); Text = $txt; Timestamp = $ts; File = $f.FullName }
                    }
                    break
                }
            }
        }
    }
    return $best
}

function Test-BackendConfigured([string]$Name) {
    switch ($Name) {
        'gemini'   { return [bool](Get-EnvValue 'CCR_CLIENT_KEY') }
        'deepseek' { return [bool](Get-EnvValue 'DEEPSEEK_API_KEY') }
        'lmstudio' { return [bool](Get-EnvValue 'LMSTUDIO_MODEL') }
        default    { return $true }
    }
}

# First configured backend in $FallbackOrder (or the first entry, which will then report what's missing).
function Get-FallbackBackend {
    foreach ($b in $FallbackOrder) { if (Test-BackendConfigured $b) { return $b } }
    return $FallbackOrder[0]
}

# Decide backend + model for an auto launch from saved state.
function Get-AutoChoice($s) {
    if (Test-Active $s.subBlockedUntil) {
        return @{ Backend = (Get-FallbackBackend); Model = $null; Why = "subscription limited until $(Format-Local $s.subBlockedUntil)" }
    }
    $opus = Test-Active $s.opusBlockedUntil
    $sonnet = Test-Active $s.sonnetBlockedUntil
    if ($opus -and $sonnet) {
        return @{ Backend = (Get-FallbackBackend); Model = $null; Why = 'both Opus and Sonnet limited' }
    }
    if ($opus) { return @{ Backend = 'sub'; Model = 'sonnet'; Why = "Opus limited until $(Format-Local $s.opusBlockedUntil)" } }
    if ($sonnet) { return @{ Backend = 'sub'; Model = 'opus'; Why = "Sonnet limited until $(Format-Local $s.sonnetBlockedUntil)" } }
    return @{ Backend = 'sub'; Model = $null; Why = 'no active limits' }
}

# Remove "--model X" / "--model=X" from passthrough args (used when we pick the model).
function Remove-ModelArg([string[]]$ArgList) {
    $out = New-Object System.Collections.Generic.List[string]
    $skip = $false
    foreach ($a in @($ArgList)) {
        if ($skip) { $skip = $false; continue }
        if ($a -eq '--model') { $skip = $true; continue }
        if ($a -like '--model=*') { continue }
        $out.Add($a)
    }
    return , $out.ToArray()
}

function Get-BackendEnv([string]$Name) {
    switch ($Name) {
        'sub' { return @{} }   # everything in $ManagedVars stays cleared
        'gemini' {
            $ck = Get-EnvValue 'CCR_CLIENT_KEY'
            # Without a client key, Claude Code could fall back to sending the subscription OAuth token
            # to the gateway. Never allow that.
            if (-not $ck) { throw 'CCR_CLIENT_KEY is not set (create a client key in `ccr ui` > API Keys). Refusing to launch Gemini.' }
            $v = @{
                ANTHROPIC_BASE_URL   = $CcrGateway
                ANTHROPIC_AUTH_TOKEN = $ck
            }
            # Optional: model name as CCR expects it. If unset, CCR's default route decides.
            $m = Get-EnvValue 'CCR_MODEL'
            if ($m) {
                foreach ($n in 'ANTHROPIC_MODEL', 'ANTHROPIC_DEFAULT_HAIKU_MODEL', 'ANTHROPIC_DEFAULT_SONNET_MODEL', 'ANTHROPIC_DEFAULT_OPUS_MODEL') { $v[$n] = $m }
            }
            return $v
        }
        'deepseek' {
            $key = Get-EnvValue 'DEEPSEEK_API_KEY'
            # Without a key, Claude Code could fall back to sending the subscription OAuth token
            # to the custom base URL. Never allow that.
            if (-not $key) { throw 'DEEPSEEK_API_KEY is not set. Refusing to launch DeepSeek (subscription credentials must never go to a third party).' }
            return @{
                ANTHROPIC_BASE_URL             = 'https://api.deepseek.com/anthropic'
                ANTHROPIC_API_KEY              = $key
                ANTHROPIC_MODEL                = $DeepSeekModel
                ANTHROPIC_DEFAULT_HAIKU_MODEL  = $DeepSeekModel
                ANTHROPIC_DEFAULT_SONNET_MODEL = $DeepSeekModel
                ANTHROPIC_DEFAULT_OPUS_MODEL   = $DeepSeekModel
            }
        }
        'lmstudio' {
            $model = Get-EnvValue 'LMSTUDIO_MODEL'
            if (-not $model) { throw 'LMSTUDIO_MODEL is not set (e.g. setx LMSTUDIO_MODEL "gemma-4-26b-a4b-it").' }
            return @{
                ANTHROPIC_BASE_URL             = 'http://localhost:1234'
                ANTHROPIC_AUTH_TOKEN           = 'lmstudio'
                ANTHROPIC_MODEL                = $model
                ANTHROPIC_DEFAULT_HAIKU_MODEL  = $model
                ANTHROPIC_DEFAULT_SONNET_MODEL = $model
                ANTHROPIC_DEFAULT_OPUS_MODEL   = $model
                CLAUDE_CODE_ATTRIBUTION_HEADER = '0'
            }
        }
    }
}

# Clear all routing vars, apply a backend's vars, and return the previous values for Restore-ClaudeEnv.
# (claude itself is run as a bare statement in the main loop: capturing its output, e.g.
#  `$x = SomeFunction` around it, would redirect stdout and break the interactive UI.)
function Set-ClaudeEnv([hashtable]$Vars) {
    $saved = @{}
    foreach ($n in $ManagedVars) { $saved[$n] = [Environment]::GetEnvironmentVariable($n, 'Process') }
    foreach ($n in $ManagedVars) { [Environment]::SetEnvironmentVariable($n, $null, 'Process') }
    foreach ($k in $Vars.Keys) { [Environment]::SetEnvironmentVariable($k, $Vars[$k], 'Process') }
    return $saved
}

function Restore-ClaudeEnv([hashtable]$Saved) {
    foreach ($n in $ManagedVars) { [Environment]::SetEnvironmentVariable($n, $Saved[$n], 'Process') }
}

function Test-CcrGateway {
    try {
        $u = [Uri]$CcrGateway
        $c = New-Object Net.Sockets.TcpClient
        $ok = $c.ConnectAsync($u.Host, $u.Port).Wait(1500) -and $c.Connected
        $c.Close()
        return $ok
    } catch { return $false }
}

# Start the ccr service (detached, localhost only) if its gateway isn't listening.
function Start-CcrGateway {
    if (Test-CcrGateway) { return }
    if (-not (Get-Command ccr -ErrorAction SilentlyContinue)) { throw 'ccr (claude-code-router) is not on PATH.' }
    Write-StatusLine "Starting claude-code-router on 127.0.0.1..." 'DarkCyan'
    # Its output includes the management URL with a token in it, so it is discarded.
    & ccr start --host 127.0.0.1 --no-open *> $null
    for ($i = 0; $i -lt 20 -and -not (Test-CcrGateway); $i++) { Start-Sleep -Milliseconds 500 }
    if (-not (Test-CcrGateway)) { throw "ccr gateway not reachable at $CcrGateway. Open ``ccr ui`` and check Server." }
}

function Write-BackendLine([string]$BackendName, [string]$Model, [string]$Why, [string]$Verb = 'Starting') {
    $label = switch ($BackendName) {
        'sub'      { 'Claude subscription' + $(if ($Model) { " (--model $Model)" } else { '' }) }
        'gemini'   { "Gemini via ccr ($(if (Get-EnvValue 'CCR_MODEL') { Get-EnvValue 'CCR_MODEL' } else { 'CCR default route' }))" }
        'deepseek' { "DeepSeek ($DeepSeekModel)" }
        'lmstudio' { "LM Studio ($(Get-EnvValue 'LMSTUDIO_MODEL'))" }
    }
    $color = switch ($BackendName) { 'sub' { 'Green' } 'gemini' { 'Blue' } 'deepseek' { 'Magenta' } 'lmstudio' { 'Yellow' } }
    Write-StatusLine "$Verb on $label - $Why" $color
}

# ---------------------------------------------------------------------------
# Self test
# ---------------------------------------------------------------------------
function Invoke-SelfTest {
    $pass = 0; $fail = 0
    function Check($name, $cond) {
        if ($cond) { $script:pass++; Write-Host "  PASS $name" -ForegroundColor Green }
        else { $script:fail++; Write-Host "  FAIL $name" -ForegroundColor Red }
    }
    $script:pass = 0; $script:fail = 0

    Write-Host 'Reset-time parsing (fixed "now" = Wed 2026-11-25 14:00 local):'
    $now = Get-Date -Year 2026 -Month 11 -Day 25 -Hour 14 -Minute 0 -Second 0 -Millisecond 0
    Check '3:45pm -> today 15:45'         ((ConvertFrom-ResetText '3:45pm' $now) -eq $now.Date.AddHours(15).AddMinutes(45))
    Check '1:30pm (past) -> tomorrow'    ((ConvertFrom-ResetText '1:30pm' $now) -eq $now.Date.AddDays(1).AddHours(13).AddMinutes(30))
    Check '12:00am -> tomorrow 00:00'    ((ConvertFrom-ResetText '12:00am' $now) -eq $now.Date.AddDays(1))
    Check '12pm (past) -> tomorrow noon' ((ConvertFrom-ResetText '12pm' $now) -eq $now.Date.AddDays(1).AddHours(12))
    Check 'Mon 12:00am -> Mon Nov 30'    ((ConvertFrom-ResetText 'Mon 12:00am' $now) -eq (Get-Date '2026-11-30 00:00'))
    Check 'Wed 1pm (past) -> next Wed'   ((ConvertFrom-ResetText 'Wed 1pm' $now) -eq (Get-Date '2026-12-02 13:00'))
    Check 'Wed 5pm -> today'             ((ConvertFrom-ResetText 'Wed 5pm' $now) -eq (Get-Date '2026-11-25 17:00'))
    Check '8:30pm (America/New_York)'    ((ConvertFrom-ResetText '8:30pm (America/New_York)' $now) -eq $now.Date.AddHours(20).AddMinutes(30))
    Check 'garbage -> $null'             ($null -eq (ConvertFrom-ResetText 'soon' $now))
    $jan2 = Get-Date -Year 2027 -Month 1 -Day 2 -Hour 12 -Minute 0 -Second 0 -Millisecond 0
    Check 'Jan 3, 5pm -> Jan 3 17:00'          ((ConvertFrom-ResetText 'Jan 3, 5pm' $jan2) -eq (Get-Date '2027-01-03 17:00'))
    Check 'Jan 3 at 5:30pm -> Jan 3 17:30'     ((ConvertFrom-ResetText 'Jan 3 at 5:30pm' $jan2) -eq (Get-Date '2027-01-03 17:30'))
    Check 'January 3 5pm -> Jan 3 17:00'       ((ConvertFrom-ResetText 'January 3 5pm' $jan2) -eq (Get-Date '2027-01-03 17:00'))
    Check '17:00 -> today 17:00'               ((ConvertFrom-ResetText '17:00' $jan2) -eq (Get-Date '2027-01-02 17:00'))
    Check 'Wed 17:00 -> Wed Jan 6 17:00'       ((ConvertFrom-ResetText 'Wed 17:00' $jan2) -eq (Get-Date '2027-01-06 17:00'))
    Check 'Dec 31, 11pm -> Dec 31 23:00'       ((ConvertFrom-ResetText 'Dec 31, 11pm' $jan2) -eq (Get-Date '2027-12-31 23:00'))
    Check 'Jan 1, 11pm (past) -> next year'    ((ConvertFrom-ResetText 'Jan 1, 11pm' $jan2) -eq (Get-Date '2028-01-01 23:00'))
    Check 'Feb 30, 5pm -> $null'               ($null -eq (ConvertFrom-ResetText 'Feb 30, 5pm' $jan2))

    Write-Host 'Transcript detection (synthetic transcripts in a temp folder):'
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("claude-auto-test-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path (Join-Path $tmp 'D--proj') -Force | Out-Null
    try {
        $start = [DateTime]::UtcNow
        $old = $start.AddHours(-3).ToString('o'); $new = $start.AddSeconds(2).ToString('o')
        $f = Join-Path $tmp 'D--proj\s.jsonl'
        $lines = @(
            # Old limit message (before this run): must be ignored.
            (@{ type = 'system'; subtype = 'informational'; content = 'Usage limit reached · continuing automatically at 8:30pm · esc to cancel'; timestamp = $old } | ConvertTo-Json -Compress),
            # User quoting a limit message: must be ignored.
            (@{ type = 'user'; message = @{ role = 'user'; content = "You've hit your session limit · resets 3:45pm" }; timestamp = $new } | ConvertTo-Json -Compress -Depth 5),
            # Metadata line without timestamp: ignored.
            '{"type":"last-prompt","lastPrompt":"limit"}'
        )
        Set-Content -Path $f -Value $lines -Encoding UTF8
        Check 'old/quoted messages ignored' ($null -eq (Find-LimitMessage $start $tmp))

        $apiErr = @{ type = 'assistant'; isApiErrorMessage = $true; error = 'rate_limit'; timestamp = $new
                     message = @{ model = '<synthetic>'; role = 'assistant'; content = @(@{ type = 'text'; text = "You've hit your Opus limit · resets 3:45pm" }) } } | ConvertTo-Json -Compress -Depth 6
        Add-Content -Path $f -Value $apiErr -Encoding UTF8
        $r = Find-LimitMessage $start $tmp
        Check 'API-error "Opus limit" -> kind opus, reset 3:45pm' ($r -and $r.Kind -eq 'opus' -and $r.ResetText -eq '3:45pm')

        Set-Content -Path $f -Value (@{ type = 'system'; subtype = 'informational'; content = 'Usage limit reached · continuing automatically at 8:30pm · esc to cancel'; timestamp = $new } | ConvertTo-Json -Compress) -Encoding UTF8
        $r = Find-LimitMessage $start $tmp
        Check 'real 2.1.302 system message -> kind session, reset 8:30pm' ($r -and $r.Kind -eq 'session' -and $r.ResetText -eq '8:30pm')

        Set-Content -Path $f -Value (@{ type = 'assistant'; isApiErrorMessage = $true; timestamp = $new; message = @{ content = @(@{ type = 'text'; text = "You've hit your weekly limit · resets Mon 12:00am" }) } } | ConvertTo-Json -Compress -Depth 6) -Encoding UTF8
        $r = Find-LimitMessage $start $tmp
        Check 'weekly limit -> kind weekly, reset "Mon 12:00am"' ($r -and $r.Kind -eq 'weekly' -and $r.ResetText -eq 'Mon 12:00am')
    } finally { Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue }

    Write-Host 'Auto choice from state:'
    $fut = [DateTime]::UtcNow.AddHours(1).ToString('o'); $past = [DateTime]::UtcNow.AddHours(-1).ToString('o')
    Check 'no state -> sub'                ((Get-AutoChoice @{ subBlockedUntil = $null; opusBlockedUntil = $null; sonnetBlockedUntil = $null }).Backend -eq 'sub')
    Check 'expired session -> sub'         ((Get-AutoChoice @{ subBlockedUntil = $past; opusBlockedUntil = $null; sonnetBlockedUntil = $null }).Backend -eq 'sub')
    $fb = Get-FallbackBackend
    Check "active session -> fallback ($fb)" ((Get-AutoChoice @{ subBlockedUntil = $fut; opusBlockedUntil = $null; sonnetBlockedUntil = $null }).Backend -eq $fb)
    $c = Get-AutoChoice @{ subBlockedUntil = $null; opusBlockedUntil = $fut; sonnetBlockedUntil = $null }
    Check 'opus limited -> sub + sonnet'   ($c.Backend -eq 'sub' -and $c.Model -eq 'sonnet')
    Check "both families -> fallback ($fb)" ((Get-AutoChoice @{ subBlockedUntil = $null; opusBlockedUntil = $fut; sonnetBlockedUntil = $fut }).Backend -eq $fb)
    $a = Remove-ModelArg @('--model', 'opus', '-p', 'x', '--model=haiku')
    Check 'Remove-ModelArg'                (($a -join ' ') -eq '-p x')

    Write-Host "Offline tests: $script:pass passed, $script:fail failed." -ForegroundColor $(if ($script:fail) { 'Red' } else { 'Green' })

    Write-Host 'Endpoint checks:'
    try {
        $r = Invoke-RestMethod http://localhost:1234/api/v0/models -TimeoutSec 5
        $loaded = @($r.data | Where-Object { $_.state -eq 'loaded' } | ForEach-Object { $_.id })
        Write-Host "  LM Studio up. Loaded: $(if ($loaded.Count) { $loaded -join ', ' } else { '(none; JIT loading on first request)' })"
    } catch { Write-Host "  LM Studio not reachable at http://localhost:1234 ($($_.Exception.Message))" -ForegroundColor Yellow }

    $ck = Get-EnvValue 'CCR_CLIENT_KEY'
    if (-not $ck) {
        Write-Host '  Gemini/ccr: CCR_CLIENT_KEY not set; skipped.' -ForegroundColor Yellow
    } elseif (-not (Test-CcrGateway)) {
        Write-Host "  Gemini/ccr: gateway not listening at $CcrGateway (run: ccr start --host 127.0.0.1 --no-open); skipped." -ForegroundColor Yellow
    } else {
        $gm = Get-EnvValue 'CCR_MODEL'
        $gbody = @{ model = $(if ($gm) { $gm } else { 'claude-sonnet-4-5' }); max_tokens = 16; messages = @(@{ role = 'user'; content = 'Reply with OK.' }) } | ConvertTo-Json -Depth 5 -Compress
        try {
            $resp = Invoke-WebRequest -Uri ($CcrGateway.TrimEnd('/') + '/v1/messages') -Method Post -ContentType 'application/json' -Body ([Text.Encoding]::UTF8.GetBytes($gbody)) `
                -Headers @{ Authorization = "Bearer $ck"; 'x-api-key' = $ck; 'anthropic-version' = '2023-06-01' } -TimeoutSec 60 -UseBasicParsing
            $j = $resp.Content | ConvertFrom-Json
            $txt = (@($j.content) | Where-Object { $_.type -eq 'text' } | ForEach-Object { $_.text }) -join ' '
            Write-Host "  Gemini via ccr: HTTP $($resp.StatusCode), model=$($j.model), reply='$txt'" -ForegroundColor Green
        } catch {
            $code = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 'no response' }
            $msg = ''
            try { $msg = (New-Object IO.StreamReader $_.Exception.Response.GetResponseStream()).ReadToEnd() } catch {}
            if ($msg.Length -gt 300) { $msg = $msg.Substring(0, 300) }
            Write-Host "  Gemini via ccr: HTTP $code $msg" -ForegroundColor Red
        }
    }

    $key = Get-EnvValue 'DEEPSEEK_API_KEY'
    if (-not $key) { Write-Host '  DeepSeek: DEEPSEEK_API_KEY not set; skipped.' -ForegroundColor Yellow; return }
    $hdr = @{ 'x-api-key' = $key; 'anthropic-version' = '2023-06-01' }
    $tests = [ordered]@{
        'tiny request' = @{ model = $DeepSeekModel; max_tokens = 16; messages = @(@{ role = 'user'; content = 'Reply with OK.' }) }
        # Simulates --continue of a Claude transcript: an assistant turn with a Claude thinking block + signature.
        'history with Claude thinking block' = @{ model = $DeepSeekModel; max_tokens = 16; messages = @(
            @{ role = 'user'; content = 'Say hi.' },
            @{ role = 'assistant'; content = @(
                @{ type = 'thinking'; thinking = 'The user wants a greeting.'; signature = 'EqoBCkgIARABGAIiQL2Fake0SignatureFromAnthropicXyz==' },
                @{ type = 'text'; text = 'Hi!' }) },
            @{ role = 'user'; content = 'Reply with OK.' }) }
    }
    foreach ($name in $tests.Keys) {
        $body = $tests[$name] | ConvertTo-Json -Depth 8 -Compress
        try {
            $resp = Invoke-WebRequest -Uri 'https://api.deepseek.com/anthropic/v1/messages' -Method Post -Headers $hdr -ContentType 'application/json' -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 60 -UseBasicParsing
            Write-Host "  DeepSeek $name : HTTP $($resp.StatusCode)" -ForegroundColor Green
        } catch {
            $code = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 'no response' }
            $msg = ''
            try { $msg = (New-Object IO.StreamReader $_.Exception.Response.GetResponseStream()).ReadToEnd() } catch {}
            if ($msg.Length -gt 300) { $msg = $msg.Substring(0, 300) }
            Write-Host "  DeepSeek $name : HTTP $code $msg" -ForegroundColor Red
        }
    }
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
if ($SelfTest) { Invoke-SelfTest; return }

if ($Reset) {
    if (Test-Path $StateFile) { Remove-Item $StateFile; Write-StatusLine "Removed $StateFile" }
    else { Write-StatusLine 'No state file.' }
    return
}

$state = Read-State
if ($Status) {
    Write-Host "State file: $StateFile"
    foreach ($k in @('subBlockedUntil', 'opusBlockedUntil', 'sonnetBlockedUntil')) {
        $v = $state[$k]
        $txt = if ($v) { "$(Format-Local $v)$(if (Test-Active $v) { ' (active)' } else { ' (expired)' })" } else { '-' }
        Write-Host ("  {0,-19} {1}" -f $k, $txt)
    }
    if ($state.lastReason) { Write-Host "  lastReason          $($state.lastReason)" }
    $c = Get-AutoChoice $state
    Write-BackendLine $c.Backend $c.Model $c.Why 'Auto would start'
    return
}

$passArgs = @($ClaudeArgs | Where-Object { $_ -ne $null -and $_ -ne '--' })
if ($Backend -eq 'auto') {
    $choice = Get-AutoChoice $state
} else {
    $choice = @{ Backend = $Backend; Model = $null; Why = 'forced with -Backend' }
}
$continueNext = [bool]$Continue

for ($launch = 1; $launch -le $MaxLaunches; $launch++) {
    $argList = @()
    if ($continueNext) { $argList += '--continue' }
    $extra = $passArgs
    if ($choice.Model) { $extra = Remove-ModelArg $passArgs; $argList += @('--model', $choice.Model) }
    $argList += $extra

    Write-BackendLine $choice.Backend $choice.Model $choice.Why $(if ($launch -eq 1) { 'Starting' } else { 'Relaunching' })
    $runStart = [DateTime]::UtcNow
    try {
        $vars = Get-BackendEnv $choice.Backend
        if ($choice.Backend -eq 'gemini') { Start-CcrGateway }
    } catch { Write-StatusLine $_.Exception.Message 'Red'; exit 1 }
    $savedEnv = Set-ClaudeEnv $vars
    try {
        & claude @argList
        $code = $LASTEXITCODE
    } finally {
        Restore-ClaudeEnv $savedEnv
    }

    # Only subscription runs are checked for Anthropic limit messages.
    if ($choice.Backend -ne 'sub') { exit $code }

    $hit = Find-LimitMessage $runStart
    if ($null -eq $hit) { exit $code }

    $resetUtc = Get-ResetUtc $hit.ResetText
    $resetIso = $resetUtc.ToString('o')
    Write-StatusLine "Limit detected ($($hit.Kind)): `"$($hit.Text)`"; resets $(Format-Local $resetIso)" 'Yellow'

    $state = Read-State
    $state.lastReason = "$($hit.Kind) limit at $((Get-Date).ToString('s')): $($hit.Text)"
    switch ($hit.Kind) {
        'opus'   { $state.opusBlockedUntil = $resetIso }
        'sonnet' { $state.sonnetBlockedUntil = $resetIso }
        default  { $state.subBlockedUntil = $resetIso }
    }
    Save-State $state

    $choice = Get-AutoChoice $state
    $continueNext = $true
    if ($choice.Backend -eq 'deepseek' -and -not $DeepSeekContinue) {
        $continueNext = $false
        $choice.Why += ' (fresh session: $DeepSeekContinue is off)'
    }
}
Write-StatusLine "Stopped after $MaxLaunches launches (loop guard)." 'Red'
