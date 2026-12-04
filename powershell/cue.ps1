# powershell/cue.ps1 - Windows PowerShell & pwsh adapter for cue

$script:CueVersion = "0.3.2"
$script:CuePluginDir = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
if (-not $env:CUE_HOME) {
    $primaryCue = Join-Path $HOME ".cue"
    $fallbackCue = Join-Path $HOME ".cuee"
    $isManagedPrimary = (Test-Path $primaryCue -PathType Container) -and (
        (Test-Path (Join-Path $primaryCue ".cue_home")) -or
        (Test-Path (Join-Path $primaryCue "config.json"))
    )
    $isManagedFallback = (Test-Path $fallbackCue -PathType Container) -and (
        (Test-Path (Join-Path $fallbackCue ".cue_home")) -or
        (Test-Path (Join-Path $fallbackCue "config.json"))
    )
    if ($isManagedPrimary) {
        $env:CUE_HOME = $primaryCue
    } elseif ($isManagedFallback) {
        $env:CUE_HOME = $fallbackCue
    } elseif (Test-Path $primaryCue) {
        $env:CUE_HOME = $fallbackCue
    } else {
        $env:CUE_HOME = $primaryCue
    }
}

foreach ($sub in @("projects", "cache", "logs")) {
    $dir = Join-Path $env:CUE_HOME $sub
    if (-not (Test-Path $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
}
$markerFile = Join-Path $env:CUE_HOME ".cue_home"
if (-not (Test-Path $markerFile)) {
    Set-Content -Path $markerFile -Value "cue" -ErrorAction SilentlyContinue
}

function Get-CuePython {
    if ($env:CUE_PYTHON -and (Get-Command $env:CUE_PYTHON -ErrorAction SilentlyContinue)) {
        return $env:CUE_PYTHON
    }
    foreach ($cand in @("python", "python3", "py")) {
        $cmd = Get-Command $cand -ErrorAction SilentlyContinue
        if ($cmd) { return $cand }
    }
    return $null
}

function Invoke-CueCli {
    param([Parameter(ValueFromRemainingArguments = $true)][string[]]$CliArgs)
    $py = Get-CuePython
    if (-not $py) {
        Write-Warning "cue: Python 3 not found in PATH."
        return
    }
    $prevPyPath = $env:PYTHONPATH
    $env:PYTHONPATH = if ($prevPyPath) { "$script:CuePluginDir$([IO.Path]::PathSeparator)$prevPyPath" } else { $script:CuePluginDir }
    try {
        if ($CliArgs.Count -gt 0 -and ($CliArgs[0] -eq "jump" -or $CliArgs[0] -eq "j")) {
            $rest = if ($CliArgs.Count -gt 1) { $CliArgs[1..($CliArgs.Count - 1)] } else { @() }
            $jumpArgs = @("-m", "engine.cli", "jump", "--print-path") + $rest
            $target = if ($py -eq "py") { & py -3 @jumpArgs } else { & $py @jumpArgs }
            if ($target -and (Test-Path ($target | Select-Object -First 1))) {
                Set-Location ($target | Select-Object -First 1)
            }
            return
        }
        if ($py -eq "py") {
            & py -3 -m engine.cli @CliArgs
        } else {
            & $py -m engine.cli @CliArgs
        }
    } finally {
        $env:PYTHONPATH = $prevPyPath
    }
}

Set-Alias -Name cue -Value Invoke-CueCli -Scope Global

$script:CueLastDir = ""
$script:CueLastHistId = -1
$script:CueOriginalPrompt = $function:prompt
$script:CueSessionCmds = [System.Collections.Generic.List[hashtable]]::new()

function Resolve-CueProjectRoot {
    param([string]$TargetDir)
    $cur = $TargetDir
    try { $cur = (Resolve-Path -LiteralPath $TargetDir).Path } catch {}
    $homeReal = $HOME
    try { $homeReal = (Resolve-Path -LiteralPath $HOME).Path } catch {}
    $walk = $cur
    while ($walk -and ($walk -ne $homeReal)) {
        if (Test-Path (Join-Path $walk ".git")) {
            return $walk
        }
        $parent = Split-Path -Parent $walk
        if (-not $parent -or $parent -eq $walk) { break }
        $walk = $parent
    }
    return $cur
}

function Add-CueSessionCommand {
    param([string]$TargetDir, [string]$CmdText, [int]$ExitCode)
    $clean = ($CmdText -replace "[\r\n\t]+", " ").Trim()
    if (-not $clean -or ($clean -eq "cue") -or $clean.StartsWith("cue ")) { return }
    if ($clean -match "(sk-or-v1-|sk-[A-Za-z0-9_-]{20,}|AIza[A-Za-z0-9_-]{20,}|gsk_[A-Za-z0-9_-]{20,}|ghp_[A-Za-z0-9]{20,})") { return }
    $root = Resolve-CueProjectRoot -TargetDir $TargetDir
    for ($i = $script:CueSessionCmds.Count - 1; $i -ge 0; $i--) {
        if ($script:CueSessionCmds[$i].Root -eq $root -and $script:CueSessionCmds[$i].Cmd -eq $clean) {
            $script:CueSessionCmds.RemoveAt($i)
        }
    }
    $script:CueSessionCmds.Insert(0, @{ Root = $root; Cmd = $clean; ExitCode = $ExitCode })
    if ($script:CueSessionCmds.Count -gt 150) {
        $script:CueSessionCmds.RemoveAt($script:CueSessionCmds.Count - 1)
    }
}

function Start-CueBackgroundAnalyze {
    param([string]$TargetDir)
    $py = Get-CuePython
    if (-not $py) { return }
    $argList = if ($py -eq "py") { "-3 -m engine.cli analyze --dir `"$TargetDir`" --quiet" } else { "-m engine.cli analyze --dir `"$TargetDir`" --quiet" }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $py
    $psi.Arguments = $argList
    $psi.CreateNoWindow = $true
    $psi.UseShellExecute = $false
    $psi.EnvironmentVariables["PYTHONPATH"] = $script:CuePluginDir
    $psi.EnvironmentVariables["CUE_HOME"] = $env:CUE_HOME
    try { [System.Diagnostics.Process]::Start($psi) | Out-Null } catch {}
}

function Show-CueDropdown {
    $line = ""
    $cursor = 0
    [Microsoft.PowerShell.PSConsoleReadLine]::GetBufferState([ref]$line, [ref]$cursor)
    $curDir = (Get-Location).Path
    $curRoot = Resolve-CueProjectRoot -TargetDir $curDir
    $projName = Split-Path -Leaf $curRoot

    $items = @()
    $seen = @{}
    $jsonOut = Invoke-CueCli suggest --dir "$curDir" --input "$line" --limit 10 --json 2>$null | Out-String
    if ($jsonOut) {
        try {
            $parsed = $jsonOut | ConvertFrom-Json
            foreach ($it in @($parsed.suggestions)) {
                if ($it.cmd -and -not $seen.ContainsKey($it.cmd)) {
                    $seen[$it.cmd] = $true
                    $items += $it
                }
            }
        } catch {}
    }

    foreach ($sc in $script:CueSessionCmds) {
        if ($sc.Root -eq $curRoot -and $sc.Cmd -and -not $seen.ContainsKey($sc.Cmd)) {
            if (-not $line -or $sc.Cmd.ToLower().Contains($line.Trim().ToLower())) {
                $seen[$sc.Cmd] = $true
                $rsn = if ($sc.ExitCode -eq 0) { "✓ just now (session)" } else { "✗$($sc.ExitCode) just now (session)" }
                $items = @([pscustomobject]@{ cmd = $sc.Cmd; source = "proj"; reason = $rsn }) + $items
            }
        }
    }
    if ($items.Count -eq 0) { return }

    $idx = 0
    $maxShow = [Math]::Min($items.Count, 8)
    $items = $items[0..($maxShow - 1)]

    $draw = {
        param($selectedIdx)
        Write-Host ""
        Write-Host "╭─ ✦ cue · $projName · ↑/↓ select · Enter fill · Esc cancel ─────────╮" -ForegroundColor DarkGray
        for ($i = 0; $i -lt $items.Count; $i++) {
            $it = $items[$i]
            $ptr = if ($i -eq $selectedIdx) { "❯" } else { " " }
            $badge = $it.source.ToUpper().PadRight(4).Substring(0, 4)
            $cmdText = $it.cmd
            if ($cmdText.Length -gt 34) { $cmdText = $cmdText.Substring(0, 33) + "…" }
            $rsnText = $it.reason
            if ($rsnText.Length -gt 24) { $rsnText = $rsnText.Substring(0, 23) + "…" }
            $row = " $ptr [$badge] $($cmdText.PadRight(34)) $($rsnText.PadRight(24)) "
            if ($i -eq $selectedIdx) {
                Write-Host $row -BackgroundColor DarkCyan -ForegroundColor White
            } else {
                Write-Host $row -ForegroundColor Gray
            }
        }
        Write-Host "╰────────────────────────────────────────────────────────────────────╯" -ForegroundColor DarkGray
    }

    & $draw $idx
    while ($true) {
        $key = [System.Console]::ReadKey($true)
        if ($key.Key -eq [System.ConsoleKey]::Enter) {
            [Microsoft.PowerShell.PSConsoleReadLine]::Replace(0, $line.Length, $items[$idx].cmd)
            break
        }
        if ($key.Key -eq [System.ConsoleKey]::Escape) {
            break
        }
        if ($key.Key -eq [System.ConsoleKey]::UpArrow) {
            $idx = ($idx - 1 + $items.Count) % $items.Count
            & $draw $idx
        } elseif ($key.Key -eq [System.ConsoleKey]::DownArrow) {
            $idx = ($idx + 1) % $items.Count
            & $draw $idx
        }
    }
    [Microsoft.PowerShell.PSConsoleReadLine]::InvokePrompt()
}

# Migrate legacy ~/.tawh config if ~/.cue/config.json doesn't exist yet
$cueCfg = Join-Path $env:CUE_HOME "config.json"
$legacyCfg = Join-Path (Join-Path $HOME ".tawh") "config.json"
if ((-not (Test-Path $cueCfg)) -and (Test-Path $legacyCfg)) {
    Invoke-CueCli status | Out-Null
}

# Onboarding check on first interactive session
if (($env:CUE_NO_ONBOARD -ne "1") -and (-not (Test-Path $cueCfg))) {
    Invoke-CueCli onboard
}

function Invoke-CueStartupUpdateCheck {
    if ($env:CUE_NO_UPDATE_CHECK -eq "1") { return }
    $cfgFile = Join-Path $env:CUE_HOME "config.json"
    if (Test-Path $cfgFile) {
        try {
            $cfgObj = Get-Content -Path $cfgFile -Raw | ConvertFrom-Json
            if ($cfgObj.auto_update_check -eq $false) { return }
        } catch {}
    }
    $py = Get-CuePython
    if (-not $py) { return }
    $upFile = Join-Path (Join-Path $env:CUE_HOME "cache") "update_check.json"
    if (-not (Test-Path $upFile)) {
        $argStr = if ($py -eq "py") { "-3 -m engine.cli update --check --background" } else { "-m engine.cli update --check --background" }
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $py
        $psi.Arguments = $argStr
        $psi.CreateNoWindow = $true
        $psi.UseShellExecute = $false
        $psi.EnvironmentVariables["PYTHONPATH"] = $script:CuePluginDir
        $psi.EnvironmentVariables["CUE_HOME"] = $env:CUE_HOME
        try { [System.Diagnostics.Process]::Start($psi) | Out-Null } catch {}
        return
    }
    try {
        $prevPy = $env:PYTHONPATH
        $env:PYTHONPATH = if ($prevPy) { "$script:CuePluginDir$([IO.Path]::PathSeparator)$prevPy" } else { $script:CuePluginDir }
        $jsonOut = (if ($py -eq "py") { & py -3 -m engine.cli update --check --json 2>$null } else { & $py -m engine.cli update --check --json 2>$null }) | Out-String
        $env:PYTHONPATH = $prevPy
        $st = $jsonOut | ConvertFrom-Json
        if ($st.should_prompt) {
            $ans = Read-Host "★ cue: Update available (v$($st.current_version) -> v$($st.latest_version)). Do you want to update now (y/N)"
            Invoke-CueCli update --mark-prompted $st.latest_version | Out-Null
            if ($ans -match "^(?i)y(es)?$") {
                Invoke-CueCli update --yes --force
            } else {
                Write-Host "  Skipped. Run ``cue update`` anytime." -ForegroundColor DarkGray
            }
        }
    } catch {}
}

Invoke-CueStartupUpdateCheck

function global:prompt {
    $lastSuccess = $?
    $lastExit = $LASTEXITCODE
    $curDir = (Get-Location).Path

    if ($curDir -ne $script:CueLastDir) {
        $script:CueLastDir = $curDir
        Start-CueBackgroundAnalyze -TargetDir $curDir
    }

    $hist = Get-History -Count 1 -ErrorAction SilentlyContinue
    if ($hist -and ($hist.Id -ne $script:CueLastHistId)) {
        $script:CueLastHistId = $hist.Id
        $cmdLine = $hist.CommandLine.Trim()
        if ($cmdLine -and (-not $cmdLine.StartsWith("cue"))) {
            $code = if ($lastSuccess -and ($lastExit -eq 0 -or $null -eq $lastExit)) { 0 } elseif ($lastExit) { [int]$lastExit } else { 1 }
            Add-CueSessionCommand -TargetDir $curDir -CmdText $cmdLine -ExitCode $code
            Invoke-CueCli record --dir "$curDir" --exit-code $code --no-ai -- "$cmdLine" | Out-Null
            if ($code -ne 0) {
                Invoke-CueCli fix --dir "$curDir" --exit-code $code --no-ai "$cmdLine"
            }
        }
    }

    if ($script:CueOriginalPrompt) {
        & $script:CueOriginalPrompt
    } else {
        "PS $curDir> "
    }
}

if (Get-Module -ListAvailable -Name PSReadLine) {
    Set-PSReadLineKeyHandler -Chord "Ctrl+Spacebar" -ScriptBlock { Show-CueDropdown }
    Set-PSReadLineKeyHandler -Chord "F2" -ScriptBlock { Show-CueDropdown }
}
