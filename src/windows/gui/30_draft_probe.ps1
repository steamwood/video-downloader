# ============================================================================
# 6. Draft Loader & Background Metadata Probe (With --write-subs --write-auto-subs!)
# ============================================================================
function Stop-DraftProbe {
    if ($script:App.ProbeProc) { Stop-ProcessTree $script:App.ProbeProc; $script:App.ProbeProc = $null }
    if ($script:App.FlatProc)  { Stop-ProcessTree $script:App.FlatProc;  $script:App.FlatProc  = $null }
}

function Load-DraftJob($j) {
    if ($script:App.CloseTimer) { $script:App.CloseTimer.Stop() }
    Stop-DraftProbe

    $script:App.DraftJob        = $j
    $script:App.HasPendingDraft = $true
    $script:App.Parsed          = $null
    $script:App.SubTracks       = @()
    $script:App.MultiPCount     = 1
    $script:App.SubHintBase     = '解析中...'

    $dDir = Join-Path $script:App.RootWorkDir ("draft_{0}" -f [Guid]::NewGuid().ToString('N').Substring(0, 6))
    [void](New-Item -ItemType Directory -Path $dDir -Force)
    $script:App.DraftWorkDir = $dDir
    $script:App.ProbeOut = Join-Path $dDir 'probe.json'
    $script:App.ProbeErr = Join-Path $dDir 'probe.err'
    $script:App.FlatOut  = Join-Path $dDir 'flat.json'
    $script:App.FlatErr  = Join-Path $dDir 'flat.err'

    $effDir = Get-EffectiveDownloadDir -site $j.site -cfg $script:App.Cfg -u $j.url
    $script:App.SiteChipText.Text   = $j.site
    $script:App.VideoTitleText.Text = $j.title
    $script:App.VideoMetaText.Text  = '解析中，可直接点开始'
    $script:App.DestDirText.Text    = $effDir
    $script:App.ProbeBar.Visibility = 'Visible'
    $script:App.ProbeBar.IsIndeterminate = $true
    $script:App.MultiPChip.Visibility  = 'Collapsed'
    $script:App.MultiPPanel.Visibility = 'Collapsed'
    $script:App.MultiPModeCombo.SelectedIndex = 0
    $script:App.MultiPRangeBox.Text = '1'
    $script:App.MultiPRangeBox.IsEnabled = $false
    Update-CookieChipVisual

    $script:App.SyncingUi = $true
    try {
        $script:App.VideoCombo.Items.Clear()
        [void]$script:App.VideoCombo.Items.Add('自动最高')
        [void]$script:App.VideoCombo.Items.Add('不要画面')
        $script:App.VideoCombo.SelectedIndex = 0

        $script:App.AudioCombo.Items.Clear()
        [void]$script:App.AudioCombo.Items.Add('自动最高')
        [void]$script:App.AudioCombo.Items.Add('不要声音')
        $script:App.AudioCombo.SelectedIndex = 0

        $script:App.SubPriCombo.Items.Clear()
        [void]$script:App.SubPriCombo.Items.Add('无字幕')
        $script:App.SubPriCombo.SelectedIndex = 0
        $script:App.SubSecCombo.Items.Clear()
        [void]$script:App.SubSecCombo.Items.Add('不加副字幕')
        $script:App.SubSecCombo.SelectedIndex = 0
        $script:App.SubEnableCheck.IsChecked = $false
        $script:App.SubOptionsPanel.Visibility = 'Collapsed'

        switch ($j.mode) {
            'best_1080'  { $script:App.Mode1080.IsChecked      = $true }
            'video_only' { $script:App.ModeVideoOnly.IsChecked = $true }
            'audio_mp3'  { $script:App.ModeAudioMp3.IsChecked  = $true }
            default      { $script:App.ModeBestMp4.IsChecked   = $true }
        }
    } finally {
        $script:App.SyncingUi = $false
    }
    Sync-SelectionState 'mode'
    Refresh-LayoutVisibility
    Start-DraftProbe
}

function Start-DraftProbe {
    $j = $script:App.DraftJob
    if (-not $j) { return }
    if ($PreviewMode) {
        $script:App.ProbeBar.IsIndeterminate = $false
        $script:App.ProbeBar.Visibility = 'Hidden'
        $script:App.VideoMetaText.Text = '示例频道 · 12:34 · 最高 4K · 3 条字幕'
        $script:App.SyncingUi = $true
        $script:App.VideoCombo.Items.Clear()
        [void]$script:App.VideoCombo.Items.Add('自动最高')
        [void]$script:App.VideoCombo.Items.Add('不要画面')
        [void]$script:App.VideoCombo.Items.Add('4K 60fps · H.265 · 184.2 MB')
        [void]$script:App.VideoCombo.Items.Add('1080P 60fps · H.264 · 72.5 MB')
        $script:App.VideoCombo.SelectedIndex = 0
        $script:App.AudioCombo.Items.Clear()
        [void]$script:App.AudioCombo.Items.Add('自动最高')
        [void]$script:App.AudioCombo.Items.Add('不要声音')
        [void]$script:App.AudioCombo.Items.Add('FLAC 无损 920kbps (42.1 MB)')
        $script:App.AudioCombo.SelectedIndex = 0
        $script:App.SyncingUi = $false

        $script:App.MultiPCount = 5
        $script:App.MultiPChip.Visibility = 'Visible'
        $script:App.MultiPChipText.Text = '多P · 共 5 集'
        $script:App.MultiPPanel.Visibility = 'Visible'
        $script:App.MultiPLabel.Text = '选集（共 5 集）'
        $script:App.SubHintBase = '共 3 条'
        $script:App.SubStatusHint.Text = $script:App.SubHintBase
        $script:App.SubPriCombo.Items.Clear()
        [void]$script:App.SubPriCombo.Items.Add('简体中文 [官方] (zh-Hans)')
        [void]$script:App.SubPriCombo.Items.Add('英语 [官方] (en)')
        $script:App.SubPriCombo.SelectedIndex = 0
        $script:App.SubSecCombo.Items.Clear()
        [void]$script:App.SubSecCombo.Items.Add('不加副字幕')
        [void]$script:App.SubSecCombo.Items.Add('英语 [官方] (en)')
        $script:App.SubSecCombo.SelectedIndex = 1
        Sync-SelectionState 'combo'
        return
    }
    if (-not (Test-Path -LiteralPath $YtDlpExe)) {
        $script:App.ProbeBar.IsIndeterminate = $false
        $script:App.ProbeBar.Visibility = 'Hidden'
        $script:App.VideoMetaText.Text = '缺少 yt-dlp.exe，请先打开主程序'
        return
    }

    $ctx = Build-YtDlpBaseArgs -cfg $script:App.Cfg -site $j.site -u $j.url `
        -tempCookieFile $j.tempCookieFile -cookieSynced $j.cookieSynced -taskWorkDir $script:App.DraftWorkDir

    $probeArgs = [System.Collections.Generic.List[string]]::new()
    $probeArgs.Add('--encoding'); $probeArgs.Add('utf-8')
    $probeArgs.Add('--no-warnings'); $probeArgs.Add('--no-playlist')
    $probeArgs.Add('--write-subs'); $probeArgs.Add('--write-auto-subs')
    $probeArgs.Add('--dump-single-json')
    if (-not [string]::IsNullOrWhiteSpace($script:App.Cfg.Proxy)) {
        $probeArgs.Add('--proxy'); $probeArgs.Add($script:App.Cfg.Proxy.Trim())
    }
    if ($ctx.RuntimeCk -and (Test-Path -LiteralPath $ctx.RuntimeCk)) {
        $probeArgs.Add('--cookies'); $probeArgs.Add($ctx.RuntimeCk)
    } elseif ($script:App.Cfg.CookieMode -eq 'browser') {
        $probeArgs.Add('--cookies-from-browser'); $probeArgs.Add($script:App.Cfg.CookieBrowser)
    }
    $probeArgs.Add($j.url)

    try {
        $script:App.ProbeProc = Start-HiddenProcess -exePath $YtDlpExe -argList $probeArgs.ToArray() `
            -workDir $BaseDir -stdoutFile $script:App.ProbeOut -stderrFile $script:App.ProbeErr
    } catch {}

    if ($j.url -match '(?i)(bilibili\.com/video/|bilibili\.com/bangumi/|list=)') {
        $flatArgs = [System.Collections.Generic.List[string]]::new()
        $flatArgs.Add('--encoding'); $flatArgs.Add('utf-8')
        $flatArgs.Add('--no-warnings'); $flatArgs.Add('--flat-playlist'); $flatArgs.Add('--dump-single-json')
        if (-not [string]::IsNullOrWhiteSpace($script:App.Cfg.Proxy)) { $flatArgs.Add('--proxy'); $flatArgs.Add($script:App.Cfg.Proxy.Trim()) }
        if ($ctx.RuntimeCk -and (Test-Path -LiteralPath $ctx.RuntimeCk)) { $flatArgs.Add('--cookies'); $flatArgs.Add($ctx.RuntimeCk) }
        $flatArgs.Add($j.url)
        try {
            $script:App.FlatProc = Start-HiddenProcess -exePath $YtDlpExe -argList $flatArgs.ToArray() `
                -workDir $BaseDir -stdoutFile $script:App.FlatOut -stderrFile $script:App.FlatErr
        } catch {}
    }
}

function Apply-DraftProbeResults {
    $script:App.ProbeBar.IsIndeterminate = $false
    $script:App.ProbeBar.Visibility = 'Hidden'
    if (-not (Test-Path -LiteralPath $script:App.ProbeOut)) {
        $script:App.VideoMetaText.Text = '可直接点开始下载'
        $script:App.SubHintBase = '无字幕'
        $script:App.SubStatusHint.Text = $script:App.SubHintBase
        return
    }
    try {
        $raw = [System.IO.File]::ReadAllText($script:App.ProbeOut, $utf8NoBom)
        if ([string]::IsNullOrWhiteSpace($raw)) { return }
        $json = $raw | ConvertFrom-Json
        $parsed = Parse-MediaFormats $json
        $tracks = @(Get-AvailableSubtitleTracks $json)
        $script:App.Parsed    = $parsed
        $script:App.SubTracks = $tracks

        if (-not [string]::IsNullOrWhiteSpace($parsed.Title)) {
            $script:App.VideoTitleText.Text = $parsed.Title
            if ($script:App.DraftJob) { $script:App.DraftJob.title = $parsed.Title }
        }
        $metaParts = [System.Collections.Generic.List[string]]::new()
        if ($parsed.Uploader) { $metaParts.Add($parsed.Uploader) }
        if ($parsed.Duration) { $metaParts.Add($parsed.Duration) }
        if ($parsed.Videos.Count -gt 0) { $metaParts.Add("最高 $($parsed.Videos[0].Label.Split('·')[0].Trim())") }
        if ($tracks.Count -gt 0) { $metaParts.Add("$($tracks.Count) 条字幕") }
        if ($metaParts.Count -gt 0) { $script:App.VideoMetaText.Text = ($metaParts -join ' · ') }

        $prevVidIdx = $script:App.VideoCombo.SelectedIndex
        $prevAudIdx = $script:App.AudioCombo.SelectedIndex
        $script:App.SyncingUi = $true
        try {
            $script:App.VideoCombo.Items.Clear()
            [void]$script:App.VideoCombo.Items.Add('自动最高')
            [void]$script:App.VideoCombo.Items.Add('不要画面')
            foreach ($v in $parsed.Videos) { [void]$script:App.VideoCombo.Items.Add($v.Label) }
            $script:App.VideoCombo.SelectedIndex = if ($prevVidIdx -eq 1) { 1 } else { 0 }

            $script:App.AudioCombo.Items.Clear()
            [void]$script:App.AudioCombo.Items.Add('自动最高')
            [void]$script:App.AudioCombo.Items.Add('不要声音')
            foreach ($a in $parsed.Audios) { [void]$script:App.AudioCombo.Items.Add($a.Label) }
            $script:App.AudioCombo.SelectedIndex = if ($prevAudIdx -eq 1) { 1 } else { 0 }
        } finally {
            $script:App.SyncingUi = $false
        }

        if ($tracks.Count -gt 0) {
            $script:App.SubHintBase = "共 $($tracks.Count) 条"
            $subSel = Select-DefaultBilingualIndices $tracks
            $script:App.SubPriCombo.Items.Clear()
            foreach ($t in $tracks) { [void]$script:App.SubPriCombo.Items.Add($t.DisplayText) }
            $script:App.SubPriCombo.SelectedIndex = $subSel.PriIdx

            $script:App.SubSecCombo.Items.Clear()
            [void]$script:App.SubSecCombo.Items.Add('不加副字幕')
            foreach ($t in $tracks) { [void]$script:App.SubSecCombo.Items.Add($t.DisplayText) }
            $script:App.SubSecCombo.SelectedIndex = $subSel.SecComboIdx
        } else {
            $script:App.SubHintBase = '无字幕'
            $script:App.SubEnableCheck.IsChecked = $false
        }
        Sync-SelectionState 'combo'
    } catch {
        $script:App.VideoMetaText.Text = '可直接点开始下载'
    }
}

function Apply-DraftFlatResult {
    if (-not (Test-Path -LiteralPath $script:App.FlatOut)) { return }
    try {
        $raw = [System.IO.File]::ReadAllText($script:App.FlatOut, $utf8NoBom)
        if ([string]::IsNullOrWhiteSpace($raw)) { return }
        $j = $raw | ConvertFrom-Json
        $entries = @($j.entries)
        if ($entries.Count -gt 1) {
            $script:App.MultiPCount = $entries.Count
            $script:App.MultiPChip.Visibility = 'Visible'
            $script:App.MultiPChipText.Text = "多P · 共 $($entries.Count) 集"
            $script:App.MultiPPanel.Visibility = 'Visible'
            $script:App.MultiPLabel.Text = "选集（共 $($entries.Count) 集）"
            $script:App.MultiPRangeBox.Text = "1-$($entries.Count)"
        }
    } catch {}
}

# ============================================================================
# 7. Task Factory, Queue Runner & 100% Non-Blocking Subtitle + Burn Pipeline
# ============================================================================
