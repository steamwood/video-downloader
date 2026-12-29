# ============================================================================
# 1. Shared Engine Helpers
# ============================================================================
function Load-LauncherConfig {
    $cfg = [PSCustomObject]@{
        Proxy            = ''
        DownloadDir      = $DefaultDownloadDir
        CookieMode       = 'file'
        CookieBrowser    = 'firefox'
        PreferredEncoder = ''
        SiteSubfolder    = $true
        SaveUrlShortcut  = $true
        UseAria2         = $true
    }
    if (Test-Path -LiteralPath $StateFile) {
        try {
            $loaded = Get-Content -LiteralPath $StateFile -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($p in @('Proxy', 'DownloadDir', 'CookieMode', 'CookieBrowser', 'PreferredEncoder')) {
                if ($null -ne $loaded.$p -and ($p -ne 'DownloadDir' -or -not [string]::IsNullOrWhiteSpace([string]$loaded.$p))) {
                    $cfg.$p = [string]$loaded.$p
                }
            }
            foreach ($p in @('SiteSubfolder', 'SaveUrlShortcut', 'UseAria2')) {
                if ($null -ne $loaded.$p) { $cfg.$p = [bool]$loaded.$p }
            }
        } catch {}
    }
    if ($cfg.CookieMode -notin @('file', 'browser')) { $cfg.CookieMode = 'file' }
    if ([string]::IsNullOrWhiteSpace($cfg.CookieBrowser)) { $cfg.CookieBrowser = 'firefox' }
    return $cfg
}

function Test-WindowsDarkTheme {
    try {
        $v = (Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Name 'AppsUseLightTheme' -ErrorAction SilentlyContinue).AppsUseLightTheme
        if ($null -ne $v -and [int]$v -eq 0) { return $true }
    } catch {}
    return $false
}

function Get-CanonicalVideoKey([string]$url) {
    $u = ([string]$url).Trim()
    if ($u -match '(?i)^https?://(?:[a-z0-9-]+\.)*bilibili\.com/video/(BV[0-9A-Za-z]+|av\d+)') {
        $vid = $Matches[1]
        $pNum = '1'
        if ($u -match '(?i)[?&]p=(\d+)') { $pNum = $Matches[1] }
        return "bili:$($vid):p$pNum"
    }
    if ($u -match '(?i)^https?://(?:[a-z0-9-]+\.)*bilibili\.com/bangumi/play/(ep\d+|ss\d+)') { return "bili:$($Matches[1].ToLowerInvariant())" }
    if ($u -match '(?i)^https?://(?:[a-z0-9-]+\.)*(?:youtube\.com/watch\?[^#]*[?&]v=|youtube\.com/watch\?v=|youtu\.be/|youtube\.com/shorts/)([A-Za-z0-9_-]{6,})') {
        return "yt:$($Matches[1])"
    }
    try {
        $uri = [System.Uri]::new($u)
        return "$($uri.Scheme.ToLowerInvariant())://$($uri.Authority.ToLowerInvariant())$($uri.AbsolutePath.TrimEnd('/'))$($uri.Query)"
    } catch { return $u.Split('#')[0].TrimEnd('/') }
}

function Get-SiteFolderName([string]$site, [string]$u = '') {
    switch ($site) {
        'Bilibili'  { return 'Bilibili' }
        'YouTube'   { return 'YouTube' }
        'Douyin'    { return 'Douyin' }
        'X/Twitter' { return 'X_Twitter' }
    }
    if (-not [string]::IsNullOrWhiteSpace($u)) {
        try {
            $h = ([System.Uri]::new($u)).Host.ToLowerInvariant()
            if ($h -match '(^|\.)tiktok\.com$')       { return 'TikTok' }
            if ($h -match '(^|\.)nicovideo\.jp$')     { return 'Niconico' }
            if ($h -match '(^|\.)vimeo\.com$')        { return 'Vimeo' }
            if ($h -match '(^|\.)twitch\.tv$')        { return 'Twitch' }
            if ($h -match '(^|\.)instagram\.com$')    { return 'Instagram' }
            if ($h -match '(^|\.)weibo\.com$')        { return 'Weibo' }
            if ($h -match '(^|\.)xiaohongshu\.com$' -or $h -match '(^|\.)xhslink\.com$') { return 'Xiaohongshu' }
            if ($h -match '(^|\.)facebook\.com$' -or $h -match '(^|\.)fb\.watch$')       { return 'Facebook' }
            if ($h -match '(^|\.)acfun\.cn$')         { return 'AcFun' }
            $cleanHost = ($h -replace '^(www\.|m\.)', '') -replace '[^a-zA-Z0-9\.\-_]', '_'
            if ($cleanHost.Trim('.') -and $cleanHost -notmatch '^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)') { return $cleanHost }
        } catch {}
    }
    return '其他站点'
}

function Format-FileSize($bytes) {
    if ($null -eq $bytes -or $bytes -le 0) { return '未知大小' }
    $b = [double]$bytes
    if ($b -ge 1GB) { return ('{0:N2} GB' -f ($b / 1GB)) }
    if ($b -ge 1MB) { return ('{0:N1} MB' -f ($b / 1MB)) }
    if ($b -ge 1KB) { return ('{0:N0} KB' -f ($b / 1KB)) }
    return ('{0:N0} B' -f $b)
}

function Parse-HumanSizeToBytes([string]$s) {
    if ($s -match '^([0-9]+(?:\.[0-9]+)?)\s*(Ki?B|Mi?B|Gi?B|Ti?B|B)$') {
        $v = [double]$Matches[1]
        switch -Regex ($Matches[2]) {
            '^Ti?B$' { return $v * 1099511627776.0 }
            '^Gi?B$' { return $v * 1073741824.0 }
            '^Mi?B$' { return $v * 1048576.0 }
            '^Ki?B$' { return $v * 1024.0 }
            default  { return $v }
        }
    }
    return 0.0
}

function Invoke-ExeFirstLine([string]$exePath, [string[]]$exeArgs, [int]$timeoutMs = 15000) {
    if (-not (Test-Path -LiteralPath $exePath)) { return [PSCustomObject]@{ ExitCode = -1; FirstLine = '' } }
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $exePath
    $psi.Arguments = Format-WinArgList $exeArgs
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $utf8NoBom
    $psi.StandardErrorEncoding = $utf8NoBom
    $p = $null
    try {
        $p = [System.Diagnostics.Process]::Start($psi)
        $outTask = $p.StandardOutput.ReadToEndAsync()
        $errTask = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit($timeoutMs)) {
            try { $p.Kill() } catch {}
            return [PSCustomObject]@{ ExitCode = -1; FirstLine = '' }
        }
        if (-not [System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]@($outTask, $errTask), 1000)) {
            return [PSCustomObject]@{ ExitCode = -1; FirstLine = '' }
        }
        $outText = $outTask.Result
        $first = ''
        foreach ($ln in ($outText -split "`r?`n")) {
            $t = $ln.Trim()
            if ($t -ne '') { $first = $t; break }
        }
        return [PSCustomObject]@{ ExitCode = $p.ExitCode; FirstLine = $first }
    } catch {
        return [PSCustomObject]@{ ExitCode = -1; FirstLine = '' }
    } finally {
        if ($p) { $p.Dispose() }
    }
}

function Start-HiddenProcess([string]$exePath, [string[]]$argList, [string]$workDir, [string]$stdoutFile, [string]$stderrFile) {
    $cmdArgs = Format-WinArgList $argList
    $p = Start-Process -FilePath $exePath -ArgumentList $cmdArgs -WorkingDirectory $workDir -NoNewWindow -PassThru `
        -RedirectStandardOutput $stdoutFile -RedirectStandardError $stderrFile
    # CRITICAL (PS 5.1): Access .Handle immediately so .NET retains the Win32 handle and populates .ExitCode after exit!
    try { $null = $p.Handle } catch {}
    return $p
}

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
    $ffArgs = @('-hide_banner', '-loglevel', 'error', '-y', '-i', $mediaPath, '-map', '0:v:0', '-c:v', 'copy', '-an', '-map_metadata', '0')
    if ($ext -ieq '.mp4') { $ffArgs += @('-movflags', '+faststart') }
    $ffArgs += $tmpOut
    $r = Invoke-ExeFirstLine $FfmpegExe $ffArgs 120000
    if ($r.ExitCode -eq 0 -and (Test-Path -LiteralPath $tmpOut) -and (Get-Item -LiteralPath $tmpOut).Length -gt 0) {
        try {
            $video = Invoke-ExeFirstLine $FfprobeExe ($probeArgs + @('V:0',$tmpOut))
            if ($video.ExitCode -ne 0 -or $video.FirstLine -ne 'video') { return $false }
            [IO.File]::Replace($tmpOut, $mediaPath, [NullString]::Value)
            return $true
        } catch { return $false }
        finally { Remove-Item -LiteralPath $tmpOut -Force -ErrorAction SilentlyContinue }
    }
    Remove-Item -LiteralPath $tmpOut -Force -ErrorAction SilentlyContinue
    return $false
}

# ---- Format & Subtitle Parsers ----
function Get-VideoCodecShort([string]$vcodec) {
    if ($vcodec -eq 'unknown') { return '编码待确认' }
    $v = ([string]$vcodec).ToLowerInvariant()
    if ($v -like 'avc1*' -or $v -like 'h264*')                      { return 'H.264' }
    if ($v -like 'hev1*' -or $v -like 'hvc1*' -or $v -like 'hevc*') { return 'H.265' }
    if ($v -like 'av01*')                                           { return 'AV1' }
    if ($v -like 'vp09*' -or $v -like 'vp9*')                       { return 'VP9' }
    return $vcodec
}

function Get-AudioCodecShort([string]$acodec, [string]$ext) {
    if ($acodec -eq 'unknown') { return '编码待确认' }
    $a = ([string]$acodec).ToLowerInvariant()
    if ($a -like 'flac*')                        { return 'FLAC 无损' }
    if ($a -like 'ec-3*' -or $a -like 'ac-3*')   { return '杜比全景声' }
    if ($a -like 'mp4a*')                        { return 'AAC' }
    if ($a -like 'opus*')                        { return 'Opus' }
    if ($ext -eq 'mp3')                          { return 'MP3' }
    return $acodec
}

function Get-ResolutionLabel($w, $h) {
    $shortSide = if ($w -and $h) { [Math]::Min([int]$w, [int]$h) } elseif ($h) { [int]$h } else { 0 }
    if     ($shortSide -ge 4320) { return @{ Rank = 4320; Label = '8K' } }
    elseif ($shortSide -ge 2160) { return @{ Rank = 2160; Label = '4K' } }
    elseif ($shortSide -ge 1440) { return @{ Rank = 1440; Label = '2K' } }
    elseif ($shortSide -ge 1080) { return @{ Rank = 1080; Label = '1080P' } }
    elseif ($shortSide -ge 720)  { return @{ Rank = 720;  Label = '720P' } }
    elseif ($shortSide -ge 480)  { return @{ Rank = 480;  Label = '480P' } }
    elseif ($shortSide -gt 0)    { return @{ Rank = $shortSide; Label = "${shortSide}P" } }
    return @{ Rank = 0; Label = '标清' }
}

function Parse-MediaFormats($infoJson) {
    $videoItems = [System.Collections.Generic.List[object]]::new()
    $audioItems = [System.Collections.Generic.List[object]]::new()
    foreach ($f in $infoJson.formats) {
        $ext = [string]$f.ext
        $vc = if ($f.vcodec) { [string]$f.vcodec } else { 'unknown' }
        $ac = if ($f.acodec) { [string]$f.acodec } else { 'unknown' }
        # yt-dlp direct links can omit both codecs. Only 'none' rules out a stream.
        if ($ext -in @('mhtml','jpg','jpeg','png','webp','gif','vtt','srt')) { continue }
        if ($vc -eq 'unknown' -and $ext -in @('mp3','m4a','aac','flac','opus','ogg','wav','weba')) { $vc = 'none' }
        if ($vc -eq 'none' -and $ac -eq 'none') { continue }
        $sz = if ($f.filesize) { [double]$f.filesize } elseif ($f.filesize_approx) { [double]$f.filesize_approx } else { 0 }
        $tbr = if ($f.tbr) { [double]$f.tbr } elseif ($f.vbr) { [double]$f.vbr } elseif ($f.abr) { [double]$f.abr } else { 0 }
        $fps = if ($f.fps) { [int][Math]::Round([double]$f.fps) } else { 0 }
        $proto = if ($f.protocol) { ([string]$f.protocol).ToLowerInvariant() } else { '' }
        $isHls = ($proto -like 'm3u8*')

        if ($vc -ne 'none') {
            $res = Get-ResolutionLabel $f.width $f.height
            $cShort = Get-VideoCodecShort $vc
            $fpsTag = if ($fps -ge 50) { " ${fps}fps" } else { '' }
            $hlsTag = if ($isHls) { ' [HLS]' } else { '' }
            $szTag = if ($sz -gt 0) { " · $(Format-FileSize $sz)" } elseif ($tbr -gt 0) { " · $([int][Math]::Round($tbr))kbps" } else { '' }
            $videoItems.Add([PSCustomObject]@{
                FormatId    = [string]$f.format_id
                QualityRank = $res.Rank
                IsHls       = $isHls
                BitrateKbps = [int][Math]::Round($tbr)
                HasAudio    = ($ac -ne 'none')
                Label       = "$($res.Label)$fpsTag · $cShort$szTag$hlsTag"
            })
        } elseif ($ac -ne 'none') {
            $aShort = Get-AudioCodecShort $ac $ext
            $hlsTag = if ($isHls) { ' [HLS]' } else { '' }
            $brTag = if ($tbr -gt 0) { " $([int][Math]::Round($tbr))kbps" } else { '' }
            $audioItems.Add([PSCustomObject]@{
                FormatId    = [string]$f.format_id
                IsHls       = $isHls
                BitrateKbps = [int][Math]::Round($tbr)
                CodecShort  = $aShort
                Label       = "$aShort$brTag ($(if ($sz -gt 0) { Format-FileSize $sz } else { $ext }))$hlsTag"
            })
        }
    }
    $sortedVideos = @($videoItems | Sort-Object `
        @{ Expression = { $_.QualityRank }; Descending = $true }, `
        @{ Expression = { if ($_.IsHls) { 0 } else { 1 } }; Descending = $true }, `
        @{ Expression = { $_.BitrateKbps }; Descending = $true })
    $sortedAudios = @($audioItems | Sort-Object `
        @{ Expression = { if ($_.IsHls) { 0 } else { 1 } }; Descending = $true }, `
        @{ Expression = { $_.BitrateKbps }; Descending = $true })
    return [PSCustomObject]@{
        Title       = [string]$infoJson.title
        Uploader    = [string]$infoJson.uploader
        Duration    = Format-Duration $infoJson.duration
        DurationSec = if ($infoJson.duration) { [double]$infoJson.duration } else { 0.0 }
        Videos      = $sortedVideos
        Audios      = $sortedAudios
    }
}

function Get-SubtitleLangLabel([string]$code, [string]$rawName) {
    $map = @{
        'zh-hans'='简体中文'; 'zh-cn'='简体中文'; 'zh'='简体中文'; 'zh-orig'='中文(原声)'; 'ai-zh'='中文(AI)'
        'zh-hant'='繁体中文'; 'zh-tw'='繁体中文'; 'zh-hk'='繁体中文'
        'en'='英语'; 'en-us'='英语'; 'en-gb'='英语'; 'en-orig'='英语(原声)'; 'ai-en'='英语(AI)'
        'ja'='日语'; 'ja-jp'='日语'; 'ja-orig'='日语(原声)'; 'ai-ja'='日语(AI)'
        'ko'='韩语'; 'ko-kr'='韩语'; 'ko-orig'='韩语(原声)'; 'ai-ko'='韩语(AI)'
        'fr'='法语'; 'de'='德语'; 'es'='西班牙语'; 'ru'='俄语'
    }
    $lc = $code.ToLowerInvariant()
    if ($map.ContainsKey($lc)) { return $map[$lc] }
    if (-not [string]::IsNullOrWhiteSpace($rawName)) { return $rawName }
    return $code
}

function Get-SubtitleLangPriority([string]$code, [string]$source) {
    $lc = $code.ToLowerInvariant()
    if ($source -ne 'auto') {
        if     ($lc -in @('zh-hans','zh-cn','zh'))          { return 10 }
        elseif ($lc -like 'zh-hans*' -or $lc -like 'zh-cn*'){ return 12 }
        elseif ($lc -eq 'ai-zh' -or $lc -like 'ai-zh*')     { return 16 }
        elseif ($lc -like 'zh*')                            { return 20 }
        elseif ($lc -in @('en','en-orig','en-us','en-gb'))  { return 30 }
        elseif ($lc -like 'en*' -or $lc -like 'ai-en*')     { return 34 }
        elseif ($lc -in @('ja','ja-orig','ja-jp'))          { return 40 }
        elseif ($lc -like 'ja*' -or $lc -like 'ai-ja*')     { return 44 }
        elseif ($lc -like 'ko*' -or $lc -like 'ai-ko*')     { return 85 }
        return 100
    }
    # Auto captions: keep Chinese, English & Japanese near the top so users never hunt past 100 languages
    if     ($lc -in @('zh-hans','zh-cn','zh'))              { return 50 }
    elseif ($lc -like 'zh-hans*' -or $lc -like 'zh-cn*')    { return 52 }
    elseif ($lc -like 'zh*' -or $lc -like 'ai-zh*')         { return 56 }
    elseif ($lc -eq 'en-orig')                              { return 60 }
    elseif ($lc -in @('en','en-us','en-gb'))                { return 62 }
    elseif ($lc -like 'en*' -or $lc -like 'ai-en*')         { return 66 }
    elseif ($lc -eq 'ja-orig')                              { return 70 }
    elseif ($lc -in @('ja','ja-jp'))                        { return 72 }
    elseif ($lc -like 'ja*' -or $lc -like 'ai-ja*')         { return 76 }
    return 600
}

function Select-DefaultBilingualIndices([object[]]$tracks) {
    $res = @{ PriIdx = 0; SecComboIdx = 0 }
    if ($null -eq $tracks -or $tracks.Count -eq 0) { return $res }

    # 1. Pick Primary: ALWAYS prefer Chinese (Official Simplified -> AI-zh -> Official Traditional -> Auto Simplified -> Auto zh)
    $bestPriIdx = -1; $bestPriScore = 9999
    for ($i = 0; $i -lt $tracks.Count; $i++) {
        $lc  = ([string]$tracks[$i].Code).ToLowerInvariant()
        $src = [string]$tracks[$i].Source
        if ($lc -notmatch '^(ai-)?zh($|-)') { continue }
        $sc = if ($src -ne 'auto') {
            if     ($lc -in @('zh-hans','zh-cn','zh'))          { 10 }
            elseif ($lc -like 'zh-hans*' -or $lc -like 'zh-cn*'){ 12 }
            elseif ($lc -eq 'ai-zh' -or $lc -like 'ai-zh*')     { 16 }
            else                                                { 20 }
        } else {
            if     ($lc -in @('zh-hans','zh-cn','zh'))          { 30 }
            elseif ($lc -like 'zh-hans*' -or $lc -like 'zh-cn*'){ 32 }
            else                                                { 38 }
        }
        if ($sc -lt $bestPriScore) { $bestPriScore = $sc; $bestPriIdx = $i }
    }
    $priIdx = if ($bestPriIdx -ge 0) { $bestPriIdx } else { 0 }
    $res.PriIdx = $priIdx

    if ($tracks.Count -lt 2) { return $res }

    # 2. Pick Secondary: when Primary is Chinese -> prefer English (or Japanese if Japanese is official/original or English is absent!)
    $priCode = ([string]$tracks[$priIdx].Code).ToLowerInvariant()
    $priIsZh = ($priCode -match '^(ai-)?zh($|-)')
    $priIsEn = ($priCode -match '^(ai-)?en($|-)')
    $priIsJa = ($priCode -match '^(ai-)?(ja|jpn)($|-)')

    $bestSecIdx = -1; $bestSecScore = 9999
    for ($k = 0; $k -lt $tracks.Count; $k++) {
        if ($k -eq $priIdx) { continue }
        $lc  = ([string]$tracks[$k].Code).ToLowerInvariant()
        $src = [string]$tracks[$k].Source
        $isEn = ($lc -match '^(ai-)?en($|-)')
        $isJa = ($lc -match '^(ai-)?(ja|jpn)($|-)')

        $sc = 9999
        if ($priIsZh) {
            if ($isEn) {
                if ($src -ne 'auto') {
                    $sc = if ($lc -in @('en','en-orig','en-us','en-gb')) { 10 } else { 14 }
                } else {
                    $sc = if ($lc -eq 'en-orig') { 30 } elseif ($lc -in @('en','en-us','en-gb')) { 50 } else { 54 }
                }
            } elseif ($isJa) {
                if ($src -ne 'auto') {
                    $sc = if ($lc -in @('ja','ja-orig','ja-jp')) { 18 } else { 22 }
                } else {
                    $sc = if ($lc -eq 'ja-orig') { 32 } elseif ($lc -in @('ja','ja-jp')) { 60 } else { 64 }
                }
            }
        } elseif ($priIsEn) {
            if ($isJa) {
                $sc = if ($src -ne 'auto') { 10 } elseif ($lc -eq 'ja-orig') { 20 } else { 30 }
            }
        } elseif ($priIsJa) {
            if ($isEn) {
                $sc = if ($src -ne 'auto') { 10 } elseif ($lc -eq 'en-orig') { 20 } else { 30 }
            }
        } else {
            if ($isEn)     { $sc = if ($src -ne 'auto') { 10 } else { 30 } }
            elseif ($isJa) { $sc = if ($src -ne 'auto') { 20 } else { 40 } }
        }
        if ($sc -lt $bestSecScore) { $bestSecScore = $sc; $bestSecIdx = $k }
    }
    if ($bestSecIdx -ge 0) { $res.SecComboIdx = $bestSecIdx + 1 }
    return $res
}

function Get-WindowsSafeFileName([string]$name) {
    if ([string]::IsNullOrWhiteSpace($name)) { return 'video' }
    $s = $name.Trim()
    $s = $s -replace '\|', '｜' -replace ':', '：' -replace '\?', '？' -replace '\*', '＊' -replace '"', '＂' -replace '<', '＜' -replace '>', '＞' -replace '[/\\]', '_'
    $s = ($s -replace '[\x00-\x1F]', '').Trim(' ', '.')
    if ($s.Length -gt 140) { $s = $s.Substring(0, 140).Trim(' ', '.') }
    if ([string]::IsNullOrWhiteSpace($s)) { return 'video' }
    return $s
}

function Read-DirectBurnStreams([string]$recordFile, [string]$fallbackUrl, [string]$fallbackTitle) {
    if ([string]::IsNullOrWhiteSpace($recordFile) -or -not (Test-Path -LiteralPath $recordFile)) { return $null }
    $rawVid = ''; $rawAud = ''; $srcUrl = $fallbackUrl; $title = $fallbackTitle; $vidId = ''
    foreach ($line in (Get-Content -LiteralPath $recordFile -Encoding UTF8 -ErrorAction SilentlyContinue)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        if ($line.StartsWith('[')) {
            try {
                $row = ConvertFrom-Json -InputObject $line -ErrorAction Stop
                if ($row.Count -ne 6) { continue }
                $fp, $vc, $ac, $u, $ti, $id = $row
            } catch { continue }
        } elseif ($line -match '^(.*?)@@VC@@(.*?)@@AC@@(.*?)@@URL@@(.*?)@@TITLE@@(.*?)@@ID@@(.*)$') {
            $fp = $Matches[1].Trim(); $vc = $Matches[2].Trim(); $ac = $Matches[3].Trim()
            $u  = $Matches[4].Trim(); $ti = $Matches[5].Trim(); $id = $Matches[6].Trim()
        } else { continue }
        if (-not (Test-Path -LiteralPath $fp)) { continue }
        if (-not [string]::IsNullOrWhiteSpace($u) -and $u -ne 'NA')   { $srcUrl = $u }
        if (-not [string]::IsNullOrWhiteSpace($ti) -and $ti -ne 'NA') { $title = $ti }
        if (-not [string]::IsNullOrWhiteSpace($id) -and $id -ne 'NA') { $vidId = $id }
        if (-not $vc -or $vc -eq 'NA') {
            $probe = Invoke-ExeFirstLine $FfprobeExe @('-v','error','-select_streams','V:0','-show_entries','stream=codec_type','-of','csv=p=0',$fp)
            if ($probe.FirstLine -eq 'video') { $vc = 'unknown' }
            elseif ($probe.ExitCode -eq 0) { $ac = 'unknown' }
        }
        if ($vc -and $vc -ne 'none' -and $vc -ne 'NA') {
            if ([string]::IsNullOrEmpty($rawVid)) { $rawVid = $fp }
        } elseif ($ac -and $ac -ne 'none' -and $ac -ne 'NA') {
            if ([string]::IsNullOrEmpty($rawAud)) { $rawAud = $fp }
        }
    }
    if ([string]::IsNullOrEmpty($rawVid)) { return $null }
    $safeT = Get-WindowsSafeFileName $title
    $finalBase = if (-not [string]::IsNullOrWhiteSpace($vidId)) { "$safeT [$vidId]" } else { $safeT }
    return [PSCustomObject]@{
        FilePath     = $rawVid
        RawAudioPath = $rawAud
        SourceUrl    = $srcUrl
        FinalBase    = $finalBase
        IsDirectRaw  = $true
    }
}

function Get-AvailableSubtitleTracks($infoJson) {
    $tracks = [System.Collections.Generic.List[object]]::new()
    foreach ($pair in @(@{ Dict = $infoJson.subtitles; Source = 'official'; Tag = '官方' }, @{ Dict = $infoJson.automatic_captions; Source = 'auto'; Tag = '自动' })) {
        if (-not $pair.Dict) { continue }
        foreach ($prop in $pair.Dict.PSObject.Properties) {
            $code = [string]$prop.Name
            if ($code -ieq 'danmaku' -or $code -ieq 'live_chat') { continue }
            $fmts = @($prop.Value)
            $exts = @($fmts | ForEach-Object { [string]$_.ext } | Where-Object { $_ })
            if ($exts.Count -gt 0 -and @($exts | Where-Object { $_ -notin @('xml', 'live_chat') }).Count -eq 0) { continue }
            $rawName = ''; $inlineData = ''; $directUrl = ''; $directExt = ''
            foreach ($f in $fmts) {
                if (-not $rawName -and $f.name) { $rawName = [string]$f.name }
                if (-not $inlineData -and $f.data -and ([string]$f.ext -in @('srt','vtt',''))) { $inlineData = [string]$f.data }
            }
            # Pick best direct URL (prefer srt -> vtt -> ttml -> srv3), skipping m3u8_native playlists!
            foreach ($prefExt in @('srt', 'vtt', 'ttml', 'srv3')) {
                foreach ($f in $fmts) {
                    $fProto = if ($f.protocol) { [string]$f.protocol } else { '' }
                    $fUrl   = if ($f.url) { [string]$f.url } else { '' }
                    if ([string]$f.ext -ieq $prefExt -and $fUrl -and $fProto -ne 'm3u8_native' -and $fUrl -notmatch '(?i)manifest\.googlevideo\.com|\.m3u8') {
                        $directUrl = $fUrl; $directExt = $prefExt; break
                    }
                }
                if ($directUrl) { break }
            }
            $label = Get-SubtitleLangLabel $code $rawName
            $tag   = if ($pair.Source -eq 'official' -and $code -like 'ai-*') { 'AI' } else { $pair.Tag }
            $prio  = Get-SubtitleLangPriority $code $pair.Source
            $tracks.Add([PSCustomObject]@{
                Code = $code; Source = $pair.Source; Priority = $prio
                DisplayText = "$label [$tag] ($code)"
                InlineData  = $inlineData
                DirectUrl   = $directUrl
                DirectExt   = $directExt
            })
        }
    }
    return @($tracks | Sort-Object Priority, Code)
}

function Select-BestEncoderArgs($cfg) {
    $pref = if ($cfg -and $cfg.PreferredEncoder) { $cfg.PreferredEncoder } else { '' }
    $probeBase = @('-hide_banner', '-loglevel', 'error', '-f', 'lavfi', '-i', 'color=c=black:s=256x256:d=0.1', '-frames:v', '2')
    $cpu = [PSCustomObject]@{ Id = 'libx264'; Label = 'CPU libx264'; Args = @('-c:v','libx264','-preset','fast','-crf','19','-pix_fmt','yuv420p') }
    if ($pref -eq 'libx264') { return $cpu }
    $map = @{
        'hevc_nvenc_dual' = @{ Label = '双芯 NVENC H.265'; Args = @('-c:v','hevc_nvenc','-preset','p2','-split_encode_mode','forced','-rc','vbr','-cq','23','-b:v','0','-tag:v','hvc1','-pix_fmt','yuv420p') }
        'hevc_nvenc'      = @{ Label = 'NVENC H.265';     Args = @('-c:v','hevc_nvenc','-preset','p2','-rc','vbr','-cq','23','-b:v','0','-tag:v','hvc1','-pix_fmt','yuv420p') }
        'h264_nvenc'      = @{ Label = 'NVENC H.264';     Args = @('-c:v','h264_nvenc','-preset','p2','-rc','vbr','-cq','21','-b:v','0','-pix_fmt','yuv420p') }
        'hevc_qsv'        = @{ Label = 'Intel QSV H.265'; Args = @('-c:v','hevc_qsv','-preset','medium','-global_quality','23','-tag:v','hvc1','-pix_fmt','nv12') }
        'h264_qsv'        = @{ Label = 'Intel QSV H.264'; Args = @('-c:v','h264_qsv','-preset','medium','-global_quality','21','-pix_fmt','nv12') }
        'hevc_amf'        = @{ Label = 'AMD AMF H.265';   Args = @('-c:v','hevc_amf','-quality','balanced','-rc','cqp','-qp_i','23','-qp_p','23','-tag:v','hvc1','-pix_fmt','yuv420p') }
        'h264_amf'        = @{ Label = 'AMD AMF H.264';   Args = @('-c:v','h264_amf','-quality','balanced','-rc','cqp','-qp_i','21','-qp_p','21','-pix_fmt','yuv420p') }
    }
    $order = @('hevc_nvenc_dual','hevc_nvenc','h264_nvenc','hevc_qsv','h264_qsv','hevc_amf','h264_amf')
    if ($pref -and $map.ContainsKey($pref)) { $order = @($pref) + @($order | Where-Object { $_ -ne $pref }) }
    foreach ($id in $order) {
        $entry = $map[$id]
        $r = Invoke-ExeFirstLine $FfmpegExe @($probeBase + $entry.Args + @('-f','null','-'))
        if ($r.ExitCode -eq 0) { return [PSCustomObject]@{ Id = $id; Label = $entry.Label; Args = $entry.Args } }
    }
    return $cpu
}

function Build-YtDlpBaseArgs($cfg, [string]$site, [string]$u, [string]$tempCookieFile, [bool]$cookieSynced, [string]$taskWorkDir, [bool]$forceNative = $false) {
    $effDir = Get-EffectiveDownloadDir -site $site -cfg $cfg -u $u
    $argsList = [System.Collections.Generic.List[string]]::new()
    $argsList.Add('--encoding');            $argsList.Add('utf-8')
    $argsList.Add('--ffmpeg-location');     $argsList.Add($BaseDir)
    $argsList.Add('--embed-metadata')
    $argsList.Add('--concurrent-fragments'); $argsList.Add('8')
    $argsList.Add('--http-chunk-size');     $argsList.Add('10M')
    $argsList.Add('--socket-timeout');      $argsList.Add('15')
    $argsList.Add('--retries');             $argsList.Add('6')
    $argsList.Add('--fragment-retries');    $argsList.Add('6')
    $argsList.Add('-S');                    $argsList.Add('res,fps,proto:https')
    $argsList.Add('-P');                    $argsList.Add($effDir)

    $manualProxy = if (-not [string]::IsNullOrWhiteSpace($cfg.Proxy)) { $cfg.Proxy.Trim() } else { '' }
    if ($manualProxy) { $argsList.Add('--proxy'); $argsList.Add($manualProxy) }

    $usedAria2 = $false
    $engineNote = '普通下载'
    if ($forceNative) {
        $engineNote = '普通下载'
    } elseif ($site -eq 'YouTube') {
        $engineNote = '普通下载'
    } elseif ($cfg.UseAria2 -and (Test-Path -LiteralPath $Aria2Exe)) {
        $sysProxy = if (-not $manualProxy) { Get-SystemProxyAddress } else { '' }
        $effProxy = if ($manualProxy) { $manualProxy } else { $sysProxy }
        $proxySafeForAria2 = ([string]::IsNullOrEmpty($effProxy) -or ($effProxy -notmatch '(?i)^socks' -and $effProxy -notmatch '[\s\x00-\x1f\x7f"''`]'))
        if ($proxySafeForAria2) {
            $conn = if ($site -eq 'Bilibili') { 4 } else { 8 }
            $aria2Opts = "-x $conn -s $conn -k 1M --min-split-size=1M --file-allocation=none --check-certificate=true --connect-timeout=10 --timeout=15 --lowest-speed-limit=80K --max-tries=5 --retry-wait=1 --console-log-level=warn --summary-interval=0 --show-console-readout=true --human-readable=true --enable-color=false"
            if (-not $manualProxy -and $sysProxy) { $aria2Opts += " --all-proxy=$sysProxy" }
            $argsList.Add('--downloader');      $argsList.Add('http:aria2c')
            $argsList.Add('--downloader');      $argsList.Add('https:aria2c')
            $argsList.Add('--downloader-args'); $argsList.Add("aria2c:$aria2Opts")
            $usedAria2 = $true
            $engineNote = "多线程(${conn})"
        }
    }

    $runtimeCk = ''
    if (-not [string]::IsNullOrWhiteSpace($tempCookieFile) -and (Test-Path -LiteralPath $tempCookieFile)) {
        $runtimeCk = Join-Path $taskWorkDir 'runtime_cookies.txt'
        Copy-Item -LiteralPath $tempCookieFile -Destination $runtimeCk -Force
        $argsList.Add('--cookies'); $argsList.Add($runtimeCk)
    } elseif ($cookieSynced -or $cfg.CookieMode -eq 'file') {
        $srcCk = Resolve-CookieFile $site
        if ($srcCk) {
            $runtimeCk = Join-Path $taskWorkDir 'runtime_cookies.txt'
            Copy-Item -LiteralPath $srcCk -Destination $runtimeCk -Force
            $argsList.Add('--cookies'); $argsList.Add($runtimeCk)
        }
    } elseif ($cfg.CookieMode -eq 'browser') {
        $argsList.Add('--cookies-from-browser'); $argsList.Add($cfg.CookieBrowser)
    }

    return [PSCustomObject]@{
        BaseArgs     = $argsList
        EffectiveDir = $effDir
        EngineNote   = $engineNote
        UsedAria2    = $usedAria2
        RuntimeCk    = $runtimeCk
    }
}

function Test-HostFile([string]$path, [string]$pattern) {
    if (-not $path -or [IO.Path]::GetFileName($path) -notmatch $pattern) { return $false }
    try {
        $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
        return (-not $item.PSIsContainer -and $item.DirectoryName -eq [IO.Path]::GetFullPath($env:TEMP).TrimEnd('\','/') -and
                -not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint))
    } catch { return $false }
}

$sessionCookies = [System.Collections.Generic.HashSet[string]]::new()
$script:RecoveryFiles = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
function Normalize-IncomingJob($raw) {
    $u = if ($raw.url) { ([string]$raw.url).Trim() } else { '' }
    if (-not (Test-WebUrl $u)) { return $null }
    $site = Detect-Site $u
    $cookie = ''
    if (Test-HostFile $raw.tempCookieFile '^vd_cookie_[0-9a-f]{12}\.txt$') {
        $cookie = [string]$raw.tempCookieFile
        [void]$sessionCookies.Add($cookie)
    }
    $mode = if ($raw.mode -and ([string]$raw.mode) -in @('window','best_mp4','best_1080','video_only','audio_mp3')) { [string]$raw.mode } else { 'window' }
    $theme = if ($raw.theme -and ([string]$raw.theme) -in @('dark','light')) { [string]$raw.theme } else { 'system' }
    return [PSCustomObject]@{
        url            = $u
        canonicalKey   = Get-CanonicalVideoKey $u
        title          = if ($raw.title) { [string]$raw.title } else { $u }
        mode           = $mode
        theme          = $theme
        site           = $site
        cookieSynced   = if ($null -ne $raw.cookieSynced) { [bool]$raw.cookieSynced } else { $false }
        syncedFile     = if ($raw.syncedFile) { [string]$raw.syncedFile } else { '' }
        tempCookieFile = $cookie
    }
}

