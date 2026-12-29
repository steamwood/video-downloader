# ============================================================================
# 3. Utility & Formatting Helpers
# ============================================================================
function New-CurlArgs($state, [string[]]$extraArgs) {
    $argsList = [System.Collections.Generic.List[string]]::new()
    $argsList.Add('-q')
    $argsList.Add('--proto');       $argsList.Add('=https')
    $argsList.Add('--proto-redir'); $argsList.Add('=https')
    $effProxy = if ($state -and -not [string]::IsNullOrWhiteSpace($state.Proxy)) { $state.Proxy.Trim() } else { Get-SystemProxyAddress }
    if (-not [string]::IsNullOrWhiteSpace($effProxy)) {
        $argsList.Add('-x')
        $argsList.Add($effProxy)
    }
    if ($extraArgs) { $argsList.AddRange($extraArgs) }
    return $argsList
}

function Extract-Urls([string]$text) {
    $res = [PSCustomObject]@{ Urls = @(); RawCount = 0; DuplicateCount = 0 }
    if ([string]::IsNullOrWhiteSpace($text)) { return $res }
    # Negative lookahead splits even glued-together pastes like "https://a...https://b..."
    $ms = [regex]::Matches($text, 'https?://(?:(?!https?://)[^\s"''<>])+')
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $list = [System.Collections.Generic.List[string]]::new()
    foreach ($m in $ms) {
        $u = $m.Value.TrimEnd(')', ']', '}', ',', '.', ';', '。', '！', '，', '；')
        if (-not (Test-WebUrl $u)) { continue }
        $res.RawCount++
        if ($seen.Add($u)) { $list.Add($u) } else { $res.DuplicateCount++ }
    }
    $res.Urls = @($list)
    return $res
}

function Test-WebUrl([string]$url) {
    $uri = $null
    return ($url -match '^https?://' -and $url -notmatch '[\s\x00-\x1f\x7f\\"]' -and
        [Uri]::TryCreate($url, [UriKind]::Absolute, [ref]$uri) -and $uri.Host -and
        -not $uri.UserInfo -and $uri.Port -ne 0)
}

function Detect-Site([string]$url) {
    if (-not (Test-WebUrl $url)) { return '通用站点' }
    $domain = ([Uri]$url).Host.TrimEnd('.')
    if ($domain -match '(^|\.)(bilibili\.com|b23\.tv|bili2233\.cn)$') { return 'Bilibili' }
    if ($domain -match '(^|\.)(youtube\.com|youtu\.be)$') { return 'YouTube' }
    if ($domain -match '(^|\.)(douyin\.com|iesdouyin\.com)$') { return 'Douyin' }
    if ($domain -match '(^|\.)(twitter\.com|x\.com)$') { return 'X/Twitter' }
    return '通用站点'
}

function Get-SiteFolderName([string]$site, [string]$url = '') {
    switch ($site) {
        'Bilibili'  { return 'Bilibili' }
        'YouTube'   { return 'YouTube' }
        'Douyin'    { return 'Douyin' }
        'X/Twitter' { return 'X_Twitter' }
    }
    if (-not [string]::IsNullOrWhiteSpace($url)) {
        try {
            $h = ([System.Uri]::new($url)).Host.ToLowerInvariant()
            if ($h -match '(^|\.)tiktok\.com$')       { return 'TikTok' }
            if ($h -match '(^|\.)nicovideo\.jp$')     { return 'Niconico' }
            if ($h -match '(^|\.)vimeo\.com$')        { return 'Vimeo' }
            if ($h -match '(^|\.)twitch\.tv$')        { return 'Twitch' }
            if ($h -match '(^|\.)instagram\.com$')    { return 'Instagram' }
            if ($h -match '(^|\.)weibo\.com$')        { return 'Weibo' }
            if ($h -match '(^|\.)xiaohongshu\.com$' -or $h -match '(^|\.)xhslink\.com$') { return 'Xiaohongshu' }
            if ($h -match '(^|\.)facebook\.com$' -or $h -match '(^|\.)fb\.watch$')       { return 'Facebook' }
            if ($h -match '(^|\.)acfun\.cn$')         { return 'AcFun' }
            if ($h -match '(^|\.)iqiyi\.com$')        { return 'iQIYI' }
            if ($h -match '(^|\.)v\.qq\.com$')         { return 'TencentVideo' }
            $cleanHost = ($h -replace '^(www\.|m\.)', '') -replace '[^a-zA-Z0-9\.\-_]', '_'
            if ($cleanHost.Trim('.') -and $cleanHost -notmatch '^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)') { return $cleanHost }
        } catch {}
    }
    return '其他站点'
}

function Get-EffectiveDownloadDir([string]$site, $state, [string]$url = '', [object]$overrideSiteSubfolder = $null) {
    $useSub = if ($null -ne $overrideSiteSubfolder) { [bool]$overrideSiteSubfolder } elseif ($state -and $null -ne $state.SiteSubfolder) { [bool]$state.SiteSubfolder } else { $true }
    $baseOut = if ($state -and -not [string]::IsNullOrWhiteSpace($state.DownloadDir)) { $state.DownloadDir } else { $DefaultDownloadDir }
    $dir = if ($useSub) { Join-Path $baseOut (Get-SiteFolderName $site $url) } else { $baseOut }
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    return $dir
}

function Write-UrlShortcutForMedia([string]$mediaPath, [string]$sourceUrl, $state) {
    if ($state -and $null -ne $state.SaveUrlShortcut -and -not [bool]$state.SaveUrlShortcut) { return }
    if ([string]::IsNullOrWhiteSpace($mediaPath) -or -not (Test-WebUrl $sourceUrl)) { return }
    if (-not (Test-Path -LiteralPath $mediaPath)) { return }
    try {
        $dir = Split-Path -Parent $mediaPath
        $base = [System.IO.Path]::GetFileNameWithoutExtension($mediaPath)
        $urlFile = Join-Path $dir "$base.url"
        # Windows .url INI shortcuts must NOT have a UTF-8 BOM or Explorer fails to parse [InternetShortcut]
        $content = "[InternetShortcut]`r`nURL=$($sourceUrl.Trim())`r`n"
        [System.IO.File]::WriteAllText($urlFile, $content, [System.Text.UTF8Encoding]::new($false))
    } catch {}
}

function Read-DownloadedEntries([string]$recordFile, [string]$fallbackUrl = '') {
    $list = [System.Collections.Generic.List[object]]::new()
    if ([string]::IsNullOrWhiteSpace($recordFile) -or -not (Test-Path -LiteralPath $recordFile)) { return @() }
    foreach ($line in (Get-Content -LiteralPath $recordFile -Encoding UTF8 -ErrorAction SilentlyContinue)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $fp = $line.Trim(); $su = $fallbackUrl
        $sepIdx = $line.IndexOf('@@URL@@')
        if ($line.StartsWith('[')) {
            try {
                $pair = ConvertFrom-Json -InputObject $line -ErrorAction Stop
                if ($pair.Count -ne 2) { continue }
                $fp = [string]$pair[0]
                if (Test-WebUrl $pair[1]) { $su = [string]$pair[1] }
            } catch { continue }
        } elseif ($sepIdx -ge 0) {
            $fp = $line.Substring(0, $sepIdx).Trim()
            $uCand = $line.Substring($sepIdx + 7).Trim()
            if (-not [string]::IsNullOrWhiteSpace($uCand) -and $uCand -ne 'NA') { $su = $uCand }
        }
        if (-not [string]::IsNullOrWhiteSpace($fp) -and (Test-Path -LiteralPath $fp)) {
            $list.Add([PSCustomObject]@{ FilePath = $fp; SourceUrl = $su })
        }
    }
    return @($list)
}

function Write-UrlShortcutsFromRecord([string]$recordFile, [string]$fallbackUrl, $state) {
    foreach ($entry in @(Read-DownloadedEntries $recordFile $fallbackUrl)) {
        Write-UrlShortcutForMedia -mediaPath $entry.FilePath -sourceUrl $entry.SourceUrl -state $state
    }
}

# Avoid stripping audio from an existing full download with the default title template.
$VideoOnlyTitle = [string[]]@('--replace-in-metadata', 'title', '\Z', ' [VideoOnly]')

function Strip-AudioTrackIfPresent([string]$mediaPath) {
    if (-not $mediaPath -or -not (Test-Path -LiteralPath $mediaPath -PathType Leaf)) { return $false }
    if (-not (Test-Path -LiteralPath $FfprobeExe) -or -not (Test-Path -LiteralPath $FfmpegExe)) { return $false }
    $probeArgs = @('-v','error','-show_entries','stream=codec_type','-of','csv=p=0','-select_streams')
    $audio = Invoke-ExeFirstLine $FfprobeExe ($probeArgs + @('a:0',$mediaPath))
    if ($audio.ExitCode -ne 0) { return $false }
    if (-not $audio.FirstLine) {
        $video = Invoke-ExeFirstLine $FfprobeExe ($probeArgs + @('V:0',$mediaPath))
        return ($video.ExitCode -eq 0 -and $video.FirstLine -eq 'video')
    }
    $dir = Split-Path -Parent $mediaPath
    $ext = [System.IO.Path]::GetExtension($mediaPath)
    $tmpOut = Join-Path $dir ("_noaud_{0}_{1}{2}" -f $PID, [Guid]::NewGuid().ToString('N').Substring(0, 6), $ext)
    Write-Host "  [纯视频处理] 检测到原流含音轨，正在无损剥离音轨..." -ForegroundColor DarkCyan
    $ffArgs = @('-hide_banner', '-loglevel', 'error', '-y', '-i', $mediaPath, '-map', '0:v:0', '-c:v', 'copy', '-an', '-map_metadata', '0')
    if ($ext -ieq '.mp4') { $ffArgs += @('-movflags', '+faststart') }
    $ffArgs += $tmpOut
    & $FfmpegExe @ffArgs 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $tmpOut) -and (Get-Item -LiteralPath $tmpOut).Length -gt 0) {
        try {
            $video = Invoke-ExeFirstLine $FfprobeExe ($probeArgs + @('V:0',$tmpOut))
            if ($video.ExitCode -ne 0 -or $video.FirstLine -ne 'video') { return $false }
            [IO.File]::Replace($tmpOut, $mediaPath, [NullString]::Value)
            Write-Host "  [纯视频完成] 已无损剥离音轨（仅保留视频画面）。" -ForegroundColor Green
            return $true
        } catch { return $false }
        finally { Remove-Item -LiteralPath $tmpOut -Force -ErrorAction SilentlyContinue }
    }
    Remove-Item -LiteralPath $tmpOut -Force -ErrorAction SilentlyContinue
    return $false
}

function Strip-AudioTracksFromRecord([string]$recordFile, [string]$fallbackUrl = '') {
    $entries = @(Read-DownloadedEntries $recordFile $fallbackUrl)
    $ok = ($entries.Count -gt 0)
    foreach ($entry in $entries) {
        if (-not (Strip-AudioTrackIfPresent $entry.FilePath)) { $ok = $false }
    }
    if (-not $ok) { Write-Host '[失败] 无法校验或去除音轨，请检查 FFmpeg 和输出目录。' -ForegroundColor Red }
    return $ok
}

function Test-RemoteVersionNewer([string]$remoteVer, [string]$localVer) {
    if ([string]::IsNullOrWhiteSpace($remoteVer) -or [string]::IsNullOrWhiteSpace($localVer)) { return $false }
    $r = $remoteVer.Trim().TrimStart('v', 'V')
    $l = $localVer.Trim().TrimStart('v', 'V')
    if ($r -eq $l) { return $false }
    $rp = @($r -split '[^0-9]+' | Where-Object { $_ -ne '' } | ForEach-Object { [long]$_ })
    $lp = @($l -split '[^0-9]+' | Where-Object { $_ -ne '' } | ForEach-Object { [long]$_ })
    if ($rp.Count -gt 0 -and $lp.Count -gt 0) {
        $max = [Math]::Max($rp.Count, $lp.Count)
        for ($i = 0; $i -lt $max; $i++) {
            $rv = if ($i -lt $rp.Count) { $rp[$i] } else { 0L }
            $lv = if ($i -lt $lp.Count) { $lp[$i] } else { 0L }
            if ($rv -gt $lv) { return $true }
            if ($rv -lt $lv) { return $false }
        }
        return $false
    }
    return ($r -ne $l)
}

function Get-FfmpegMetadataArgs([string]$sourceUrl, [int]$metaInputIndex = 0) {
    $mArgs = [System.Collections.Generic.List[string]]::new()
    $mArgs.Add('-map_metadata'); $mArgs.Add("$metaInputIndex")
    if (-not [string]::IsNullOrWhiteSpace($sourceUrl)) {
        $u = $sourceUrl.Trim()
        $mArgs.Add('-metadata'); $mArgs.Add("comment=$u")
        $mArgs.Add('-metadata'); $mArgs.Add("purl=$u")
    }
    return $mArgs.ToArray()
}

function Format-FileSize($bytes) {
    if ($null -eq $bytes -or $bytes -le 0) { return '未知' }
    if ($bytes -ge 1GB) { return ('{0:N2} GB' -f ($bytes / 1GB)) }
    if ($bytes -ge 1MB) { return ('{0:N1} MB' -f ($bytes / 1MB)) }
    if ($bytes -ge 1KB) { return ('{0:N0} KB' -f ($bytes / 1KB)) }
    return "$bytes B"
}

function Format-Duration($seconds) {
    if ($null -eq $seconds -or $seconds -le 0) { return '' }
    $ts = [TimeSpan]::FromSeconds([int]$seconds)
    if ($ts.TotalHours -ge 1) { return ('{0:D2}:{1:D2}:{2:D2}' -f [int]$ts.TotalHours, $ts.Minutes, $ts.Seconds) }
    return ('{0:D2}:{1:D2}' -f $ts.Minutes, $ts.Seconds)
}

function Format-CompactDate([string]$yyyymmdd) {
    if ($yyyymmdd -match '^(\d{4})(\d{2})(\d{2})$') { return "$($Matches[1])-$($Matches[2])-$($Matches[3])" }
    return $yyyymmdd
}

function Test-CheckIntervalDue([string]$lastCheckIso, [int]$intervalDays) {
    if ([string]::IsNullOrWhiteSpace($lastCheckIso)) { return $true }
    try { return (([DateTimeOffset]::Now - [DateTimeOffset]::Parse($lastCheckIso)).TotalDays -ge $intervalDays) }
    catch { return $true }
}

function Parse-RangeExpression([string]$expr, [int]$maxIndex) {
    $set = [System.Collections.Generic.HashSet[int]]::new()
    if ([string]::IsNullOrWhiteSpace($expr)) { return @() }
    $normalized = $expr -replace '[，、;\s]+', ',' -replace '[~～—–]', '-'
    foreach ($part in ($normalized -split ',')) {
        $p = $part.Trim()
        if ($p -match '^(\d+)-(\d+)$') {
            $a = [int]$Matches[1]; $b = [int]$Matches[2]
            if ($a -gt $b) { $tmp = $a; $a = $b; $b = $tmp }
            for ($k = [Math]::Max(1, $a); $k -le [Math]::Min($maxIndex, $b); $k++) { [void]$set.Add($k) }
        } elseif ($p -match '^(\d+)$') {
            $n = [int]$Matches[1]
            if ($n -ge 1 -and $n -le $maxIndex) { [void]$set.Add($n) }
        }
    }
    return @($set | Sort-Object)
}

function Format-CompactIndexSpec([int[]]$indices) {
    if (-not $indices -or $indices.Count -eq 0) { return '' }
    $sorted = @($indices | Sort-Object -Unique)
    $parts = [System.Collections.Generic.List[string]]::new()
    $start = $sorted[0]; $prev = $sorted[0]
    for ($i = 1; $i -lt $sorted.Count; $i++) {
        if ($sorted[$i] -eq ($prev + 1)) { $prev = $sorted[$i] }
        else {
            $parts.Add($(if ($start -eq $prev) { "$start" } else { "$start-$prev" }))
            $start = $sorted[$i]; $prev = $sorted[$i]
        }
    }
    $parts.Add($(if ($start -eq $prev) { "$start" } else { "$start-$prev" }))
    return ($parts -join ',')
}

