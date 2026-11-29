# ScholarScript Auto-Pipeline v3.0
# Drop any document on your Desktop -> auto-ingest -> YouTube match -> build -> deploy
# Hardened: token validation, verified push, Pages-deploy check, _Failed quarantine.
$projectDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$uploadsDir = "$projectDir\uploads"
$desktopDrop = Join-Path ([Environment]::GetFolderPath('Desktop')) "ScholarScript Drop"
$stagingDir = "$desktopDrop\_staging"
$processedDir = "$desktopDrop\_Processed"
$failedDir = "$desktopDrop\_Failed"
$mediaDir = "$projectDir\themes\classic\media"
$logFile = "$projectDir\desktop-drop.log"
$lockFile = "$env:TEMP\scholarscript-drop.lock"
$repoSlug = "dasguptateach-web/ScholarScript"
$repoWeb = "https://github.com/$repoSlug.git"

Set-Location $projectDir

# Refresh PATH (git may have been installed after this session started)
$machinePath = [Environment]::GetEnvironmentVariable("PATH","Machine")
$userPath = [Environment]::GetEnvironmentVariable("PATH","User")
$env:PATH = "$machinePath;$userPath"

# Auto-detect Python (skip the Windows Store stub in WindowsApps)
$pythonExe = $null
$cands = @(
  "$env:LOCALAPPDATA\Programs\Python\Python313\python.exe",
  "$env:LOCALAPPDATA\Programs\Python\Python312\python.exe",
  "$env:LOCALAPPDATA\Programs\Python\Python311\python.exe",
  "C:\Python313\python.exe", "C:\Python312\python.exe", "C:\Python311\python.exe", "C:\Python310\python.exe"
)
foreach ($c in $cands) { if (Test-Path $c) { $pythonExe = $c; break } }
if (-not $pythonExe) {
  $found = Get-Command python -ErrorAction SilentlyContinue
  if ($found -and $found.Source -notlike '*WindowsApps*') { $pythonExe = $found.Source }
}
if (-not $pythonExe) { $pythonExe = "python" }

$tokenFile = "$projectDir\.github_token"
if (Test-Path $tokenFile) { $env:GITHUB_TOKEN = (Get-Content $tokenFile -Raw).Trim() }

foreach ($d in @($uploadsDir, $desktopDrop, $stagingDir, $processedDir, $failedDir)) {
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}

if (Test-Path $lockFile) {
    $pid2 = try { (Get-Content $lockFile -Raw).Trim() } catch { "" }
    $running = $pid2 -and (Get-Process -Id $pid2 -ErrorAction SilentlyContinue)
    if ($running) { exit }
}
$pid | Out-File $lockFile -Encoding utf8 -Force

function Log {
    param([string]$Msg)
    $line = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $Msg"
    try { Add-Content -Path $logFile -Value $line -ErrorAction Stop } catch {}
}

function Wait-FileReady {
    param([string]$Path, [int]$MaxWait = 15)
    for ($i = 0; $i -lt $MaxWait; $i++) {
        if (-not (Test-Path $Path)) { return $false }
        try {
            $size1 = (Get-Item $Path -ErrorAction Stop).Length
            Start-Sleep -Seconds 1
            $size2 = (Get-Item $Path -ErrorAction Stop).Length
            if ($size1 -eq $size2 -and $size1 -gt 0) {
                $s = [System.IO.File]::Open($Path, 'Open', 'Read', 'None')
                $s.Close()
                return $true
            }
        } catch { Start-Sleep -Seconds 1 }
    }
    return $false
}

function Safe-Copy {
    param([string]$Src, [string]$Dst)
    for ($i = 0; $i -lt 10; $i++) {
        try { Copy-Item -LiteralPath $Src -Destination $Dst -Force -ErrorAction Stop; return $true }
        catch { Start-Sleep -Seconds 1 }
    }
    return $false
}

function Safe-Move {
    param([string]$Src, [string]$Dst)
    for ($i = 0; $i -lt 10; $i++) {
        try { Move-Item -LiteralPath $Src -Destination $Dst -Force -ErrorAction Stop; return $true }
        catch { Start-Sleep -Seconds 1 }
    }
    return $false
}

function Run-WithTimeout {
    param([string]$Command, [int]$TimeoutSeconds)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "powershell.exe"
    $psi.Arguments = "-ExecutionPolicy Bypass -NoProfile -Command $Command"
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.WorkingDirectory = $projectDir
    $psi.EnvironmentVariables["PATH"] = [Environment]::GetEnvironmentVariable("PATH", "Machine") + ";" + [Environment]::GetEnvironmentVariable("PATH", "User")
    if ($env:GITHUB_TOKEN) { $psi.EnvironmentVariables["GITHUB_TOKEN"] = $env:GITHUB_TOKEN }
    $p = [System.Diagnostics.Process]::Start($psi)
    # Read output asynchronously so a full pipe buffer can never deadlock the child
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    if ($p.WaitForExit($TimeoutSeconds * 1000)) {
        $out = $outTask.Result
        $err = $errTask.Result
        $lines = ($out + $err) -split "`n"
        return $lines, ($p.ExitCode -eq 0)
    }
    $p.Kill()
    return @("TIMEOUT after ${TimeoutSeconds}s"), $false
}

function Get-Timestamp { return Get-Date -Format "yyyyMMdd-HHmmss" }

function Test-GitHubToken {
    param([string]$Token)
    if (-not $Token) { return $false }
    try {
        $r = Invoke-WebRequest -Uri "https://api.github.com/user" `
            -Headers @{ Authorization = "Bearer $Token"; "User-Agent" = "ScholarScript-Pipeline" } `
            -UseBasicParsing -TimeoutSec 10
        return ($r.StatusCode -eq 200)
    } catch { return $false }
}

function Get-RemoteMainSha {
    $line = git ls-remote $repoWeb refs/heads/main 2>$null
    if ($line -and $line -match '^[0-9a-f]{40}') { return $Matches[0] }
    return $null
}

function Test-PagesDeploy {
    param([string]$Sha, [int]$MaxSeconds = 180)
    $api = "https://api.github.com/repos/$repoSlug/actions/runs?head_sha=$Sha&per_page=10"
    $deadline = (Get-Date).AddSeconds($MaxSeconds)
    while ((Get-Date) -lt $deadline) {
        try {
            $runs = (Invoke-RestMethod -Uri $api -TimeoutSec 15 `
                -Headers @{ "User-Agent" = "ScholarScript-Pipeline" }).workflow_runs
            $run = $runs | Where-Object { $_.name -match 'Pages|Deploy' } | Select-Object -First 1
            if ($run) {
                if ($run.status -eq 'completed') { return $run.conclusion }
                return "running"
            }
        } catch { }
        Start-Sleep -Seconds 10
    }
    return "unknown"
}

function Process-Batch {
    $allFileNames = @()
    $staged = @()
    $hasMedia = $false
    $mediaExts = '.jpg','.jpeg','.png','.gif','.webp','.svg','.bmp','.mp4','.mov','.webm','.mkv','.avi','.mpg','.mpeg','.m4v','.mp3','.wav','.aac','.flac'
    Get-ChildItem -LiteralPath $desktopDrop -File | Where-Object { $_.Name -notmatch '^_' } | ForEach-Object {
        $f = $_.FullName; $name = $_.Name
        $ext = [IO.Path]::GetExtension($name).ToLower()
        if ($ext -in $mediaExts) {
            if (Wait-FileReady $f) {
                if (-not (Test-Path $mediaDir)) { New-Item -ItemType Directory -Path $mediaDir -Force | Out-Null }
                if (Safe-Move $f "$mediaDir\$name") { Log "MEDIA $name -> themes\classic\media"; $allFileNames += $name; $hasMedia = $true }
            } else { Log "TIMEOUT $name (still in use)" }
            return
        }
        if ($ext -notin '.pdf','.doc','.docx','.txt','.tex','.odt','.rtf') {
            # Unsupported: don't strand in _staging - archive immediately
            if (Wait-FileReady $f) {
                if (Safe-Move $f "$processedDir\$name") { Log "SKIP $name (unsupported) -> _Processed" }
            } else { Log "TIMEOUT $name (still in use)" }
            return
        }
        if (Wait-FileReady $f) {
            if (Safe-Move $f "$stagingDir\$name") { Log "STAGE $name"; $staged += "$stagingDir\$name"; $allFileNames += $name }
        } else { Log "TIMEOUT $name (still in use)" }
    }
    if ($staged.Count -eq 0 -and -not $hasMedia) { return }

    foreach ($s in $staged) {
        $name = Split-Path $s -Leaf
        if (Safe-Copy $s "$uploadsDir\$name") { Log "COPY $name" }
    }

    # ── STEP 1/9: INGEST ─────────────────────────────────────
    $ok = $true
    Log "=== STEP 1/9: Ingesting documents ==="
    $r, $ok = Run-WithTimeout "& '$pythonExe' -m scholarscript ingest 2>&1" 120
    if (-not $ok) { Log "  INGEST FAILED or TIMEOUT" }
    foreach ($l in $r) { Log "  $l" }

    # ── STEP 2/9: FIX TABLES ─────────────────────────────────
    if ($ok) {
        Log "=== STEP 2/9: Fixing table formatting ==="
        $r, $tblOk = Run-WithTimeout "& '$pythonExe' fix_tables.py 2>&1" 30
        foreach ($l in $r) { Log "  $l" }
    }

    # ── STEP 3/9: FORMAT MCQs ────────────────────────────────
    if ($ok) {
        Log "=== STEP 3/9: Formatting MCQs ==="
        $r, $mcqOk = Run-WithTimeout "& '$pythonExe' format_mcqs.py 2>&1" 60
        foreach ($l in $r) { Log "  $l" }
    }

    # ── STEP 4/9: BUILD INTERACTIVE TESTS ────────────────────
    if ($ok) {
        Log "=== STEP 4/9: Building interactive tests ==="
        $r, $testOk = Run-WithTimeout "& '$pythonExe' -m scholarscript.test_parser 2>&1" 60
        foreach ($l in $r) { Log "  $l" }
    }

    # ── STEP 5/9: YOUTUBE MATCH ──────────────────────────────
    if ($ok) {
        Log "=== STEP 5/9: Matching YouTube videos ==="
        $r, $ytOk = Run-WithTimeout "& '$pythonExe' youtube_agent.py 2>&1" 180
        foreach ($l in $r) { Log "  $l" }
        if (-not $ytOk) { Log "  YouTube step had issues (non-fatal, continuing)" }
    }

    # ── STEP 6/9: BUILD ──────────────────────────────────────
    if ($ok) {
        Log "=== STEP 6/9: Building site ==="
        $r, $ok = Run-WithTimeout "& '$pythonExe' -m scholarscript build 2>&1" 120
        if (-not $ok) { Log "  BUILD FAILED" }
        foreach ($l in $r) { Log "  $l" }
    }

    # ── STEP 7/9: COMMIT & PUSH (with verification) ──────────
    $localSha = $null
    if ($ok) {
        $ts = Get-Timestamp; $pushed = $false
        Log "=== STEP 7/9: Committing and pushing to GitHub ==="

        if (Test-Path $tokenFile) { $env:GITHUB_TOKEN = (Get-Content $tokenFile -Raw).Trim() }
        $pushUrl = $null
        if ($env:GITHUB_TOKEN) {
            if (Test-GitHubToken $env:GITHUB_TOKEN) {
                # One-shot push URL: token never written to .git/config
                $pushUrl = "https://dasguptateach-web:$env:GITHUB_TOKEN@github.com/$repoSlug.git"
                Log "  Using .github_token (validated OK)"
            } else {
                Log "  WARNING: .github_token is invalid/expired - using stored Windows credentials instead"
            }
        }

        $out = ""
        try { git add -A 2>&1 | Out-Null } catch { Log "  ADD EX: $_" }
        try { $out = git commit -m "Auto-deploy $ts" 2>&1 } catch { Log "  COMMIT EX: $_" }
        if ("$out" -match 'nothing to commit|nothing changed') { Log "  Nothing new to commit" }

        for ($attempt = 0; $attempt -lt 3 -and -not $pushed; $attempt++) {
            if ($attempt -gt 0) { Start-Sleep -Seconds 3; Log "  Retry $($attempt+1)..." }
            try {
                git fetch origin 2>&1 | Out-Null
                $out = git merge -X ours origin/main --no-edit 2>&1
                if ($LASTEXITCODE -ne 0) {
                    if ("$out" -match 'conflict|CONFLICT|merge failed') {
                        Log "  Conflict resolving..."; git merge --abort 2>$null
                        git merge -X theirs origin/main --no-edit 2>$null
                        if ($LASTEXITCODE -ne 0) { git merge --abort 2>$null }
                    }
                }
                if ($pushUrl) { $out = git push $pushUrl "HEAD:main" 2>&1 }
                else { $out = git push origin "HEAD:main" 2>&1 }
                if ($LASTEXITCODE -eq 0 -or "$out" -match 'Everything up-to-date') {
                    # Verify the remote actually has our commit
                    $localSha = (git rev-parse HEAD 2>$null)
                    if ($localSha) { $localSha = $localSha.Trim() }
                    $remoteSha = Get-RemoteMainSha
                    if ($remoteSha -and $localSha -and $remoteSha -eq $localSha) {
                        Log "  Pushed! (verified: remote HEAD = $($localSha.Substring(0,7)))"
                    } else {
                        Log "  Push command succeeded (remote check unavailable)"
                    }
                    $pushed = $true
                }
                elseif ("$out" -match 'rejected|fetch first|non-fast-forward') {
                    Log "  Behind remote - pulling..."
                    git pull --no-rebase origin main --no-edit 2>$null
                }
                else { Log "  PUSH ERROR: $out" }
            } catch { Log "  GIT EX: $_" }
        }
        if (-not $pushed) {
            Log "  PUSH FAILED after 3 attempts"
            $ok = $false
        }
    }

    # ── STEP 8/9: VERIFY GITHUB PAGES DEPLOYMENT ─────────────
    if ($ok -and $pushed -and $localSha) {
        Log "=== STEP 8/9: Verifying GitHub Pages deployment ==="
        $conclusion = Test-PagesDeploy $localSha
        if ($conclusion -eq 'success') {
            Log "  DEPLOY VERIFIED: GitHub Pages build succeeded"
        } elseif ($conclusion -eq 'running') {
            Log "  Deploy still running (non-fatal)"
        } else {
            Log "  DEPLOY CHECK: $conclusion (see GitHub Actions for details)"
            if ($conclusion -eq 'failure') { $ok = $false }
        }
    }

    # ── STEP 9/9: FINALIZE ───────────────────────────────────
    if ($ok) {
        Log "=== STEP 9/9: Done! ==="
        Log "Files: $($allFileNames -join ', ')"
        foreach ($s in $staged) {
            $name = Split-Path $s -Leaf
            Safe-Move $s "$processedDir\$name" | Out-Null
        }
        Log "Archived to _Processed"
    } else {
        Log "FAILED - files quarantined in _Failed (fix the issue, then re-drop them)"
        foreach ($s in $staged) {
            $name = Split-Path $s -Leaf
            Safe-Move $s "$failedDir\$name" | Out-Null
        }
    }
}

Log "Auto-Pipeline v3.0 started (project: $projectDir)"

while ($true) {
    $files = Get-ChildItem -LiteralPath $desktopDrop -File | Where-Object { $_.Name -notmatch '^_' }
    if ($files) { Process-Batch }
    Start-Sleep -Seconds 3
}
