# ============================================================================
# Shared Windows Helpers: Formatting, Process Control & Media Validation
# ============================================================================
function Format-Duration($seconds) {
    if ($null -eq $seconds -or [double]$seconds -le 0) { return '' }
    $ts = [TimeSpan]::FromSeconds([int][Math]::Round([double]$seconds))
    if ($ts.TotalHours -ge 1) { return ('{0:D2}:{1:D2}:{2:D2}' -f [int]$ts.TotalHours, $ts.Minutes, $ts.Seconds) }
    return ('{0:D2}:{1:D2}' -f $ts.Minutes, $ts.Seconds)
}

function Format-WinArgList([string[]]$argArray) {
    $quoted = [System.Collections.Generic.List[string]]::new()
    foreach ($a in $argArray) {
        if ($null -eq $a -or $a.Length -eq 0) { $quoted.Add('""'); continue }
        if ($a -notmatch '[\s"]') { $quoted.Add($a); continue }
        $escaped = [regex]::Replace($a, '(\\*)"', '$1$1\"')
        $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
        $quoted.Add('"' + $escaped + '"')
    }
    return ($quoted -join ' ')
}

function Stop-ProcessTree($proc) {
    if ($null -eq $proc) { return }
    try {
        if (-not $proc.HasExited) {
            $psi = [System.Diagnostics.ProcessStartInfo]::new('taskkill.exe', "/F /T /PID $($proc.Id)")
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $tk = [System.Diagnostics.Process]::Start($psi)
            if ($tk) { $tk.WaitForExit(4000) | Out-Null }
            if (-not $proc.HasExited) { try { $proc.Kill() } catch {} }
            try { [void]$proc.WaitForExit(1500) } catch {}
        }
    } catch {}
}

function Read-SharedTextTail([string]$path, [int]$maxBytes = 16384) {
    if ([string]::IsNullOrWhiteSpace($path) -or -not (Test-Path -LiteralPath $path)) { return '' }
    try {
        $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
        try {
            $len = $fs.Length
            if ($len -le 0) { return '' }
            $start = [Math]::Max(0L, $len - [long]$maxBytes)
            $fs.Position = $start
            $buf = New-Object byte[] ($len - $start)
            $read = $fs.Read($buf, 0, $buf.Length)
            if ($read -le 0) { return '' }
            return ([System.Text.UTF8Encoding]::new($false)).GetString($buf, 0, $read)
        } finally { $fs.Dispose() }
    } catch { return '' }
}

function Get-AudioCodecName([string]$videoPath) {
    $r = Invoke-ExeFirstLine $FfprobeExe @('-v', 'error', '-select_streams', 'a:0', '-show_entries', 'stream=codec_name', '-of', 'csv=p=0', $videoPath)
    return $r.FirstLine.ToLowerInvariant()
}

function Get-VideoDimensions([string]$videoPath) {
    $r = Invoke-ExeFirstLine $FfprobeExe @('-v', 'error', '-select_streams', 'v:0', '-show_entries', 'stream=width,height', '-of', 'csv=p=0:s=x', $videoPath)
    if ($r.FirstLine -match '^(\d+)x(\d+)$') { return [PSCustomObject]@{ Width = [int]$Matches[1]; Height = [int]$Matches[2] } }
    return [PSCustomObject]@{ Width = 1920; Height = 1080 }
}

function Test-ValidVideoOutput([string]$path) {
    if ([string]::IsNullOrWhiteSpace($path) -or -not (Test-Path -LiteralPath $path)) { return $false }
    try {
        if ((Get-Item -LiteralPath $path -ErrorAction Stop).Length -le 0) { return $false }
    } catch { return $false }
    if (-not (Test-Path -LiteralPath $FfprobeExe)) { return $true }
    $r = Invoke-ExeFirstLine $FfprobeExe @('-v', 'error', '-select_streams', 'v:0', '-show_entries', 'stream=codec_type', '-of', 'csv=p=0', $path)
    return ($r.ExitCode -eq 0 -and $r.FirstLine.Trim().ToLowerInvariant() -eq 'video')
}

