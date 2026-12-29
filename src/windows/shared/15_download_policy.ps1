# ============================================================================
# Shared Windows Helpers: Unified yt-dlp Transport, Proxy & Smart Aria2 Policy
# ============================================================================
function New-YtDlpCoreArgs {
    param(
        [string]$site,
        [string]$effectiveDir,
        $cfg,
        [int]$aria2Connections = 0,
        [bool]$forceNative = $false
    )
    $argsList = [System.Collections.Generic.List[string]]::new()
    $argsList.Add('--encoding');           $argsList.Add('utf-8')
    $argsList.Add('--ffmpeg-location');    $argsList.Add($BaseDir)
    $argsList.Add('--embed-metadata')
    $argsList.Add('--concurrent-fragments'); $argsList.Add('8')
    $argsList.Add('--http-chunk-size');    $argsList.Add('10M')
    $argsList.Add('--socket-timeout');     $argsList.Add('15')
    $argsList.Add('--retries');            $argsList.Add('6')
    $argsList.Add('--fragment-retries');   $argsList.Add('6')
    $argsList.Add('-S');                   $argsList.Add('res,fps,proto:https')
    $argsList.Add('-P');                   $argsList.Add($effectiveDir)

    $manualProxy = if ($cfg -and -not [string]::IsNullOrWhiteSpace([string]$cfg.Proxy)) { ([string]$cfg.Proxy).Trim() } else { '' }
    if ($manualProxy) { $argsList.Add('--proxy'); $argsList.Add($manualProxy) }

    $aria2Active = $false
    $aria2Conn   = 0
    $fallbackKey = 'native'
    if ($forceNative) {
        $fallbackKey = 'force_native'
    } elseif ($site -eq 'YouTube') {
        # Google googlevideo.com throttles parallel HTTP Range headers from aria2c;
        # yt-dlp native + 10M chunking sustains full edge throughput.
        $fallbackKey = 'youtube'
    } elseif ($cfg -and $cfg.UseAria2 -and (Test-Path -LiteralPath $Aria2Exe)) {
        $sysProxy = if (-not $manualProxy) { Get-SystemProxyAddress } else { '' }
        $effProxy = if ($manualProxy) { $manualProxy } else { $sysProxy }
        if ($effProxy -match '(?i)^socks') {
            $fallbackKey = 'socks'
        } elseif ($effProxy -and $effProxy -match '[\s\x00-\x1f\x7f"''`]') {
            $fallbackKey = 'bad_proxy'
        } else {
            $aria2Conn = if ($aria2Connections -gt 0) { $aria2Connections } elseif ($site -eq 'Bilibili') { 4 } else { 8 }
            $aria2Opts = "-x $aria2Conn -s $aria2Conn -k 1M --min-split-size=1M --file-allocation=none --check-certificate=true --connect-timeout=10 --timeout=15 --lowest-speed-limit=80K --max-tries=5 --retry-wait=1 --console-log-level=warn --summary-interval=0 --show-console-readout=true --human-readable=true --enable-color=false"
            if (-not $manualProxy -and $sysProxy) {
                $aria2Opts += " --all-proxy=$sysProxy"
            }
            $argsList.Add('--downloader');      $argsList.Add('http:aria2c')
            $argsList.Add('--downloader');      $argsList.Add('https:aria2c')
            $argsList.Add('--downloader-args'); $argsList.Add("aria2c:$aria2Opts")
            $aria2Active = $true
            $fallbackKey = 'aria2'
        }
    }

    return [PSCustomObject]@{
        BaseArgs         = $argsList
        Aria2Active      = $aria2Active
        Aria2Connections = $aria2Conn
        FallbackKey      = $fallbackKey
    }
}

