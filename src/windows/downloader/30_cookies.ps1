# ============================================================================
# 5. Account & Cookie Verification / Browser Direct-Read / Quick Import
# ============================================================================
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

function Inspect-CookieFileAuth([string]$filePath, [string[]]$keyNames) {
    if (-not $filePath -or -not (Test-Path -LiteralPath $filePath)) {
        return [PSCustomObject]@{ Exists = $false; HasAuth = $false; ValidAuth = $false; NearestExpiry = $null }
    }
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $hasAuth = $false; $validAuth = $false; $minExp = [long]::MaxValue
    foreach ($line in (Get-Content -LiteralPath $filePath -ErrorAction SilentlyContinue)) {
        $cleanLine = if ($line -and $line.StartsWith('#HttpOnly_')) { $line.Substring(10) } else { $line }
        if ([string]::IsNullOrWhiteSpace($cleanLine) -or $cleanLine.StartsWith('#')) { continue }
        $cols = $cleanLine -split "`t"
        if ($cols.Count -lt 7) { continue }
        if ($cols[5] -in $keyNames) {
            $hasAuth = $true
            $exp = 0L
            [void][long]::TryParse($cols[4], [ref]$exp)
            if ($exp -eq 0 -or $exp -gt $now) {
                $validAuth = $true
                if ($exp -gt 0 -and $exp -lt $minExp) { $minExp = $exp }
            }
        }
    }
    $expStr = if ($minExp -lt [long]::MaxValue) { [DateTimeOffset]::FromUnixTimeSeconds($minExp).ToLocalTime().ToString('yyyy-MM-dd') } else { '' }
    return [PSCustomObject]@{ Exists = $true; HasAuth = $hasAuth; ValidAuth = $validAuth; NearestExpiry = $expStr }
}

function ConvertTo-BilibiliAccountFromNavJson([string]$rawJson, [string]$cookieFile) {
    $leaf = Split-Path -Leaf $cookieFile
    if (-not [string]::IsNullOrWhiteSpace($rawJson)) {
        try {
            $j = $rawJson | ConvertFrom-Json
            if ($j.code -eq 0 -and $j.data.isLogin -eq $true) {
                $uname = [string]$j.data.uname
                $isVip = ($j.data.vipStatus -eq 1)
                $vipLabel = if ($isVip) {
                    if ($j.data.vipType -eq 2) { '年度大会员 · 可下4K/高码率' } else { '大会员 · 可下4K/高码率' }
                } else { '普通账号 · 最高1080P' }
                return [PSCustomObject]@{
                    Mode     = 'file'
                    IsLogin  = $true
                    IsVip    = $isVip
                    Uname    = $uname
                    Summary  = "已登录 [$uname] ($vipLabel)  [$leaf]"
                    Color    = 'Green'
                    ShortTag = "已登录: $uname ($vipLabel)"
                }
            }
            return [PSCustomObject]@{
                Mode     = 'file'
                IsLogin  = $false
                IsVip    = $false
                Summary  = "Cookie 已失效或未登录！($leaf) — 将被限制低画质，请按 K 重新导入"
                Color    = 'Red'
                ShortTag = 'Cookie已失效!'
            }
        } catch {}
    }

    $meta = Inspect-CookieFileAuth $cookieFile @('SESSDATA')
    if ($meta.ValidAuth) {
        return [PSCustomObject]@{
            Mode     = 'file'
            IsLogin  = $true
            IsVip    = $false
            Summary  = "已加载 $leaf（联网验活超时，本地 SESSDATA 有效$(if ($meta.NearestExpiry) { "至 $($meta.NearestExpiry)" })）"
            Color    = 'Yellow'
            ShortTag = "已加载 $leaf"
        }
    }
    return [PSCustomObject]@{
        Mode     = 'file'
        IsLogin  = $false
        IsVip    = $false
        Summary  = "$leaf 缺少有效 SESSDATA（未登录或已过期，请按 K 更新）"
        Color    = 'Red'
        ShortTag = 'Cookie无效!'
    }
}

function Get-FastLocalBilibiliStatus($state) {
    if ($state.CookieMode -eq 'browser') {
        $browser = $state.CookieBrowser
        return [PSCustomObject]@{
            Mode     = 'browser'
            IsLogin  = $null
            IsVip    = $false
            Summary  = "实时直读浏览器 ($browser) — 下载时自动读取当前登录态"
            Color    = 'Cyan'
            ShortTag = "浏览器直读 ($browser)"
        }
    }
    $cookieFile = Resolve-CookieFile 'Bilibili'
    if (-not $cookieFile) {
        return [PSCustomObject]@{
            Mode     = 'file'
            IsLogin  = $false
            IsVip    = $false
            Summary  = "未配置 Cookie（未登录常限 480P/720P，按 K 一键导入或切换浏览器直读）"
            Color    = 'DarkYellow'
            ShortTag = '未登录'
        }
    }
    $leaf = Split-Path -Leaf $cookieFile
    $meta = Inspect-CookieFileAuth $cookieFile @('SESSDATA')
    if ($meta.ValidAuth) {
        return [PSCustomObject]@{
            Mode     = 'file'
            IsLogin  = $true
            IsVip    = $false
            Summary  = "已加载 $leaf（本地有效$(if ($meta.NearestExpiry) { "至 $($meta.NearestExpiry)" })，后台验活中...）"
            Color    = 'DarkCyan'
            ShortTag = "已加载 $leaf"
        }
    }
    return [PSCustomObject]@{
        Mode     = 'file'
        IsLogin  = $false
        IsVip    = $false
        Summary  = "$leaf 缺少有效 SESSDATA（未登录或已过期，请按 K 更新）"
        Color    = 'Red'
        ShortTag = 'Cookie无效!'
    }
}

function Test-BilibiliLoginStatus($state) {
    if ($state.CookieMode -eq 'browser') { return (Get-FastLocalBilibiliStatus $state) }
    $cookieFile = Resolve-CookieFile 'Bilibili'
    if (-not $cookieFile) { return (Get-FastLocalBilibiliStatus $state) }
    $cArgs = New-CurlArgs $state @('-s', '--max-time', '5', '-b', $cookieFile, '-A', 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)', 'https://api.bilibili.com/x/web-interface/nav')
    $raw = (& curl.exe @cArgs 2>$null) -join ''
    return (ConvertTo-BilibiliAccountFromNavJson -rawJson $raw -cookieFile $cookieFile)
}

function Test-YouTubeCookieStatus($state) {
    if ($state.CookieMode -eq 'browser') {
        return [PSCustomObject]@{
            Summary = "实时直读浏览器 ($($state.CookieBrowser))"
            Color   = 'Cyan'
        }
    }
    $cookieFile = Resolve-CookieFile 'YouTube'
    if (-not $cookieFile) {
        return [PSCustomObject]@{
            Summary = "未配置（多数公开视频免登录可下；需登录视频按 K 导入）"
            Color   = 'Gray'
        }
    }
    $leaf = Split-Path -Leaf $cookieFile
    $meta = Inspect-CookieFileAuth $cookieFile @('SAPISID', '__Secure-3PAPISID', 'LOGIN_INFO', 'SID')
    if ($meta.ValidAuth) {
        $expNote = if ($meta.NearestExpiry) { "有效至 $($meta.NearestExpiry)" } else { '含有效登录态' }
        return [PSCustomObject]@{ Summary = "已加载 $leaf（$expNote）"; Color = 'Green' }
    }
    if ($meta.HasAuth) {
        return [PSCustomObject]@{ Summary = "$leaf 登录 Cookie 已过期，请按 K 重新导入"; Color = 'Red' }
    }
    return [PSCustomObject]@{ Summary = "$leaf 未含 YouTube 登录态（按 K 导入 youtube_cookies.txt）"; Color = 'DarkYellow' }
}

function Refresh-AccountStatuses($state) {
    $script:BiliAccount    = Test-BilibiliLoginStatus $state
    $script:YtCookieStatus = Test-YouTubeCookieStatus $state
}

function Test-BrowserCookieReadable([string]$browserName) {
    Write-Host "`n正在实测读取 $browserName 浏览器 Cookie..." -ForegroundColor Cyan
    $out = (& $YtDlpExe --cookies-from-browser $browserName --no-playlist --simulate --no-warnings --print '%(id)s' 'https://www.bilibili.com/video/BV1kjyYYjE3i/' 2>&1) | Out-String
    if ($LASTEXITCODE -eq 0) {
        return [PSCustomObject]@{ Ok = $true; Message = "实测通过！可以直接实时读取 $browserName 浏览器中的登录态。" }
    }
    $reason = if ($out -match 'Could not copy.*cookie database') {
        "$browserName 正在运行并锁定了 Cookie 数据库（且 Windows 版 Chrome/Edge 启用了 App-Bound 加密，外部程序通常无法解密）。"
    } elseif ($out -match 'DPAPI|decrypt') {
        "Windows 版 $browserName 启用了 App-Bound Encryption 加密保护，拒绝外部程序直接解密 Cookie。"
    } else {
        ($out -split "`r?`n" | Where-Object { $_ -match 'ERROR:' } | Select-Object -First 1)
    }
    return [PSCustomObject]@{ Ok = $false; Message = $reason }
}

function Import-CookieContent([string]$rawText, [string]$sourceLabel, $state) {
    if ([string]::IsNullOrWhiteSpace($rawText)) {
        Write-Host "[失败] $sourceLabel 内容为空。" -ForegroundColor Red
        return $false
    }
    $lines = @(
        $rawText -split "`r?`n" | ForEach-Object {
            if ($_ -and $_.StartsWith('#HttpOnly_')) { $_.Substring(10) } else { $_ }
        } | Where-Object { $_ -and -not $_.StartsWith('#') -and ($_ -split "`t").Count -ge 7 }
    )
    if ($lines.Count -eq 0) {
        Write-Host "[失败] $sourceLabel 不是有效的 Netscape cookies.txt 格式（请使用 Get cookies.txt LOCALLY 插件导出/复制）。" -ForegroundColor Red
        return $false
    }

    $hasBili = $false; $hasYt = $false
    foreach ($l in $lines) {
        $dom = ($l -split "`t")[0].ToLowerInvariant()
        if ($dom -like '*bilibili.com*') { $hasBili = $true }
        if ($dom -like '*youtube.com*' -or $dom -like '*google.com*') { $hasYt = $true }
    }

    $targetName = if ($hasBili -and -not $hasYt) { 'bilibili_cookies.txt' }
        elseif ($hasYt -and -not $hasBili)       { 'youtube_cookies.txt' }
        else                                     { 'cookies.txt' }

    $targetPath = Join-Path $BaseDir $targetName
    $tmpPath = Join-Path $BaseDir ("_tmp_ck_{0}_{1}.tmp" -f $PID, [Guid]::NewGuid().ToString('N').Substring(0, 8))
    try {
        [System.IO.File]::WriteAllText($tmpPath, $rawText.Trim() + "`r`n", [System.Text.UTF8Encoding]::new($false))
        if (Test-Path -LiteralPath $targetPath) {
            [System.IO.File]::Replace($tmpPath, $targetPath, [NullString]::Value)
        } else {
            [System.IO.File]::Move($tmpPath, $targetPath)
        }
    } finally {
        Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
    }
    $state.CookieMode = 'file'
    Save-LauncherState $state
    Write-Host "[已导入] 已保存到 $targetName（共 $($lines.Count) 条 Cookie），正在验证登录状态..." -ForegroundColor Green
    Refresh-AccountStatuses $state
    Write-Host "  B站账号 : $($script:BiliAccount.Summary)" -ForegroundColor $script:BiliAccount.Color
    Write-Host "  YouTube : $($script:YtCookieStatus.Summary)" -ForegroundColor $script:YtCookieStatus.Color
    return $true
}

function Import-LatestCookieFromDownloads($state) {
    $dlFolder = Join-Path $env:USERPROFILE 'Downloads'
    if (-not (Test-Path -LiteralPath $dlFolder)) {
        Write-Host "[提示] 未找到系统下载目录: $dlFolder" -ForegroundColor Yellow
        return
    }
    $candidates = @(
        Get-ChildItem -Path $dlFolder -Filter '*cookie*.txt' -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 8
    )
    if ($candidates.Count -eq 0) {
        Write-Host "`n[提示] 在 $dlFolder 中未找到名称含 cookie 的 .txt 文件。" -ForegroundColor Yellow
        Write-Host "请先在浏览器点 Get cookies.txt LOCALLY 插件的 Export 导出后再试。" -ForegroundColor Gray
        return
    }

    Write-Host "`n在系统「下载」目录找到以下最新 Cookie 文件：" -ForegroundColor Cyan
    for ($i = 0; $i -lt $candidates.Count; $i++) {
        $f = $candidates[$i]
        Write-Host ("  [{0}] {1}  ({2:yyyy-MM-dd HH:mm})" -f ($i + 1), $f.Name, $f.LastWriteTime)
    }
    $pick = (Read-Host "输入编号导入（直接回车导入最新第 [1] 个，输入 0 取消）").Trim()
    if ($pick -eq '0') { return }
    if ([string]::IsNullOrEmpty($pick)) { $pick = '1' }
    $idx = 0
    if (-not [int]::TryParse($pick, [ref]$idx) -or $idx -lt 1 -or $idx -gt $candidates.Count) {
        Write-Host "无效编号。" -ForegroundColor Red
        return
    }
    $chosen = $candidates[$idx - 1]
    $raw = [System.IO.File]::ReadAllText($chosen.FullName, [System.Text.UTF8Encoding]::new($false))
    Import-CookieContent -rawText $raw -sourceLabel $chosen.Name -state $state | Out-Null
}

function Show-CookieManager($state) {
    Sync-BackgroundMaintenance -state $state -WaitMs 1500
    while ($true) {
        Sync-BackgroundMaintenance -state $state -WaitMs 0
        Write-Host ""
        Write-Host "================ 账号与 Cookie 管理 ================" -ForegroundColor Cyan
        $modeLabel = if ($state.CookieMode -eq 'browser') { "实时直读浏览器 ($($state.CookieBrowser))" } else { '本地 Cookie 文件' }
        Write-Host "  当前模式 : $modeLabel" -ForegroundColor White
        Write-Host "  B站状态  : $($script:BiliAccount.Summary)" -ForegroundColor $script:BiliAccount.Color
        Write-Host "  YouTube  : $($script:YtCookieStatus.Summary)" -ForegroundColor $script:YtCookieStatus.Color
        Write-Host "----------------------------------------------------" -ForegroundColor DarkGray
        Write-Host "  [1] 立即刷新并联网验证 B 站 / YouTube 登录状态"
        Write-Host "  [2] 一键从系统「下载」目录导入最新 Cookie（Chrome/Edge 推荐）" -ForegroundColor Green
        Write-Host "  [3] 一键从剪贴板导入 Cookie（插件点 Copy 后按此项）" -ForegroundColor Green
        Write-Host "  [4] 开启「浏览器实时直读」（推荐 Firefox；自动读取当前登录网页）" -ForegroundColor Cyan
        Write-Host "  [5] 切回「本地 Cookie 文件」模式"
        Write-Host "  [6] 查看导出 Cookie 简明步骤"
        Write-Host "  [0] 返回主界面"
        Write-Host ""

        $sel = (Read-Host "请选择操作 [0-6]").Trim()
        switch ($sel) {
            '1' {
                Write-Host "`n正在验证账号状态..." -ForegroundColor Cyan
                Refresh-AccountStatuses $state
                Write-Host "  B站状态 : $($script:BiliAccount.Summary)" -ForegroundColor $script:BiliAccount.Color
                Write-Host "  YouTube : $($script:YtCookieStatus.Summary)" -ForegroundColor $script:YtCookieStatus.Color
            }
            '2' { Import-LatestCookieFromDownloads $state }
            '3' {
                if ([Console]::IsInputRedirected) {
                    Write-Host "[提示] 当前为非交互重定向输入，已跳过系统剪贴板读取。" -ForegroundColor Yellow
                    continue
                }
                $clip = ''
                try { $clip = Get-Clipboard -Raw -ErrorAction SilentlyContinue } catch {}
                Import-CookieContent -rawText $clip -sourceLabel '剪贴板' -state $state | Out-Null
            }
            '4' {
                Write-Host "`n请选择要直读的浏览器（Windows 下 Firefox 支持开着网页直接读取；Chrome/Edge 可能受系统加密限制）：" -ForegroundColor Yellow
                Write-Host "  [1] firefox（强烈推荐，开着浏览器即可实时同步登录态）"
                Write-Host "  [2] chrome"
                Write-Host "  [3] edge"
                Write-Host "  [4] brave"
                $bSel = (Read-Host "选择浏览器 [默认 1]").Trim()
                $browser = switch ($bSel) {
                    ''  { 'firefox' }
                    '1' { 'firefox' }
                    '2' { 'chrome' }
                    '3' { 'edge' }
                    '4' { 'brave' }
                    default { $null }
                }
                if (-not $browser) { Write-Host "无效选项。" -ForegroundColor Red; continue }
                $check = Test-BrowserCookieReadable $browser
                if ($check.Ok) {
                    $state.CookieMode = 'browser'
                    $state.CookieBrowser = $browser
                    Save-LauncherState $state
                    Refresh-AccountStatuses $state
                    Write-Host "[成功] $($check.Message)" -ForegroundColor Green
                } else {
                    Write-Host "[不可用] $($check.Message)" -ForegroundColor Red
                    Write-Host "建议：改用 Firefox 实时直读，或在 Chrome/Edge 用插件导出后按本菜单 [2]/[3] 一键导入。" -ForegroundColor Yellow
                }
            }
            '5' {
                $state.CookieMode = 'file'
                Save-LauncherState $state
                Refresh-AccountStatuses $state
                Write-Host "[已切换] 已切回本地 Cookie 文件模式。" -ForegroundColor Green
            }
            '6' {
                Write-Host "`n--- 获取 Cookie 极简步骤 ---" -ForegroundColor Cyan
                Write-Host "1. 方案 A（全自动）：在 Firefox 浏览器登录 B 站 / YouTube，在本菜单选 [4] 开启 Firefox 直读。"
                Write-Host "2. 方案 B（Chrome/Edge）：安装开源扩展「Get cookies.txt LOCALLY」："
                Write-Host "   - 打开已登录的 B 站网页，点插件上方单独的「Copy」或「Export」（切勿点 Export All Cookies）。"
                Write-Host "   - 回到本菜单按 [3]（剪贴板导入）或 [2]（下载目录导入），即可自动识别并验活。"
                Write-Host "   - YouTube 建议在无痕窗口登录后访问 https://www.youtube.com/robots.txt 导出并立刻关窗。"
            }
            '0' { return }
            ''  { return }
            default { Write-Host "无效选项。" -ForegroundColor Red }
        }
    }
}

