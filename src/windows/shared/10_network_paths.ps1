# ============================================================================
# Shared Windows Helpers: Network, URL Detection, Paths, Cookies & Shortcuts
# ============================================================================
function Get-SystemProxyAddress {
    try {
        $reg = Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction SilentlyContinue
        if ($reg -and $reg.ProxyEnable -eq 1 -and -not [string]::IsNullOrWhiteSpace([string]$reg.ProxyServer)) {
            $srv = ([string]$reg.ProxyServer).Trim()
            $cand = ''
            if ($srv -match '(?i)(?:^|;)https?=([^;\s]+)') { $cand = "http://$($Matches[1])" }
            elseif ($srv -match '(?i)(?:^|;)socks(?:5h?|4a?)?=([^;\s]+)') { $cand = "socks5://$($Matches[1])" }
            elseif ($srv -notmatch '[;=]' -and $srv -notmatch '^[a-zA-Z]+://') { $cand = "http://$srv" }
            elseif ($srv -notmatch '[;=]') { $cand = $srv }
            $uri = $null
            if ($cand -and $cand -notmatch '[\s\x00-\x1f\x7f"''`]' -and $cand -match '(?i)^(?:https?|socks[45]h?)://' -and
                [Uri]::TryCreate($cand, [UriKind]::Absolute, [ref]$uri) -and $uri.Host) {
                return $cand
            }
        }
    } catch {}
    return ''
}

function Test-WebUrl([string]$url) {
    $uri = $null
    return ($url -match '^https?://' -and $url -notmatch '[\s\x00-\x1f\x7f\\"]' -and
        [Uri]::TryCreate($url, [UriKind]::Absolute, [ref]$uri) -and $uri.Host -and
        -not $uri.UserInfo -and $uri.Port -ne 0)
}

function Detect-Site {
    param([Alias('u')][string]$url)
    if (-not (Test-WebUrl $url)) { return '通用站点' }
    $domain = ([Uri]$url).Host.TrimEnd('.')
    if ($domain -match '(^|\.)(bilibili\.com|b23\.tv|bili2233\.cn)$') { return 'Bilibili' }
    if ($domain -match '(^|\.)(youtube\.com|youtu\.be)$') { return 'YouTube' }
    if ($domain -match '(^|\.)(douyin\.com|iesdouyin\.com)$') { return 'Douyin' }
    if ($domain -match '(^|\.)(twitter\.com|x\.com)$') { return 'X/Twitter' }
    return '通用站点'
}

function Get-EffectiveDownloadDir {
    param(
        [string]$site,
        [Alias('cfg')]$state,
        [Alias('u')][string]$url = '',
        [object]$overrideSiteSubfolder = $null
    )
    $useSub = if ($null -ne $overrideSiteSubfolder) { [bool]$overrideSiteSubfolder } elseif ($state -and $null -ne $state.SiteSubfolder) { [bool]$state.SiteSubfolder } else { $true }
    $baseOut = if ($state -and -not [string]::IsNullOrWhiteSpace($state.DownloadDir)) { $state.DownloadDir } else { $DefaultDownloadDir }
    $dir = if ($useSub) { Join-Path $baseOut (Get-SiteFolderName $site $url) } else { $baseOut }
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    return $dir
}

function Resolve-CookieFile([string]$site) {
    if ($site -eq 'Bilibili') {
        $p = Join-Path $BaseDir 'bilibili_cookies.txt'
        if (Test-Path -LiteralPath $p) { return $p }
    } elseif ($site -eq 'YouTube') {
        $p = Join-Path $BaseDir 'youtube_cookies.txt'
        if (Test-Path -LiteralPath $p) { return $p }
    }
    $common = Join-Path $BaseDir 'cookies.txt'
    if (Test-Path -LiteralPath $common) { return $common }
    return $null
}

function Write-UrlShortcutForMedia {
    param(
        [string]$mediaPath,
        [string]$sourceUrl,
        [Alias('cfg')]$state
    )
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

