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
        $script:App.ProbeBar.Visibility = 'Collapsed'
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
        $script:App.ProbeBar.Visibility = 'Collapsed'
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
    $script:App.ProbeBar.Visibility = 'Collapsed'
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
function Get-SelectedMode {
    if ($script:App.Mode1080.IsChecked)      { return 'best_1080' }
    if ($script:App.ModeVideoOnly.IsChecked) { return 'video_only' }
    if ($script:App.ModeAudioMp3.IsChecked)  { return 'audio_mp3' }
    return 'best_mp4'
}

function New-DownloadTask($jobObj, $planObj) {
    $script:App.TaskSeq++
    $tid = $script:App.TaskSeq
    $tDir = Join-Path $script:App.RootWorkDir ("task_$tid")
    [void](New-Item -ItemType Directory -Path $tDir -Force)
    $subDir = Join-Path $tDir 'subs'
    [void](New-Item -ItemType Directory -Path $subDir -Force)

    # Preserve tempCookieFile in task directory so draft switches never delete it
    $taskCk = ''
    if ($jobObj.tempCookieFile -and (Test-Path -LiteralPath $jobObj.tempCookieFile)) {
        $taskCk = Join-Path $tDir 'session_cookie.txt'
        Copy-Item -LiteralPath $jobObj.tempCookieFile -Destination $taskCk -Force
    }

    $modeLabel = if ($planObj.IsAudioOnly) { '只要声音 MP3' }
                 elseif ($planObj.IsVideoOnly) { '只要画面' }
                 elseif ($planObj.SelMode -eq 'best_1080') { '最高 1080P' }
                 else { '最高画质 MP4' }
    if ($planObj.WantSub) {
        $modeLabel += if ($planObj.SecTrack) { ' + 双语字幕' } else { ' + 字幕' }
    }

    return [PSCustomObject]@{
        Id             = $tid
        Url            = $jobObj.url
        CanonicalKey   = $jobObj.canonicalKey
        Title          = $jobObj.title
        Site           = $jobObj.site
        CookieSynced   = [bool]$jobObj.cookieSynced
        TempCookieFile = $taskCk
        WorkDir        = $tDir
        SubDir         = $subDir
        EffDir         = Get-EffectiveDownloadDir -site $jobObj.site -cfg $script:App.Cfg -u $jobObj.url
        Plan           = $planObj
        ModeSummary    = $modeLabel
        Status           = 'waiting'   # waiting | downloading | sub_pri | sub_sec | sub_src | sub_trans | burning | done | error | cancelled
        Pct              = 0.0
        Stage            = '排队等待中'
        Detail           = ''
        ErrorMsg         = ''
        SubWarning       = ''
        PriHit429        = $false
        PriAutoTranslated = $false
        SubSrcTrack      = $null
        SubTransProgFile = ''
        SubTransOutSrt   = ''
        SubTransCleanSrc = ''
        SubTransErrFile  = ''
        DlLogOut       = (Join-Path $tDir 'dl.out')
        DlLogErr       = (Join-Path $tDir 'dl.err')
        DlRecFile      = (Join-Path $tDir 'downloaded_paths.txt')
        DlStartTime    = [DateTime]::Now
        UsedAria2      = $false
        RetriedNative  = $false
        StreamLabel    = ''
        RuntimeCk      = ''
        BurnQueue      = [System.Collections.Generic.Queue[object]]::new()
        BurnCurrent    = $null
        PriSrtPath     = ''
        SecSrtPath     = ''
        SubOutLog      = ''
        SubErrLog      = ''
        SubPrefix      = ''
        SubUsedCurl    = $false
        SubRetriedYt   = $false
        BurnTotalSec     = 0.0
        ProbeDurationSec = if ($planObj.PSObject.Properties['ProbeDurationSec']) { [double]$planObj.ProbeDurationSec } else { 0.0 }
        BurnStartTime    = [DateTime]::UtcNow
        BurnProgFile     = ''
        BurnErrFile    = ''
        BurnAssPath      = ''
        BurnOutPath      = ''
        BurnFinalOutPath = ''
        BurnEncLabel     = ''
        ForceCpuFallback = $false
        LastSavedFile  = ''
        SavedFiles     = [System.Collections.Generic.List[string]]::new()
    }
}

function Enqueue-CurrentDraft {
    if ($script:App.VideoCombo.SelectedIndex -eq 1 -and $script:App.AudioCombo.SelectedIndex -eq 1) {
        Sync-SelectionState 'combo'; return
    }
    if ($PreviewMode) {
        $script:App.HasPendingDraft = $false
        $script:App.LastResultOk = $true
        $script:App.ResultCard.Visibility = 'Visible'
        $script:App.ResultTitleText.Text = '预览模式'
        $script:App.ResultDetailText.Text = '界面正常，未实际下载。'
        $script:App.AutoCloseRow.Visibility = 'Collapsed'
        $script:App.IdleActions.Visibility = 'Collapsed'
        $script:App.DoneActions.Visibility = 'Visible'
        $script:App.OpenFolderBtn.Visibility = 'Collapsed'
        return
    }
    if (-not $script:App.DraftJob) { return }

    Stop-DraftProbe
    $script:App.ProbeBar.Visibility = 'Collapsed'

    $selMode     = Get-SelectedMode
    $noVideo     = ($script:App.VideoCombo.SelectedIndex -eq 1)
    $noAudio     = ($script:App.AudioCombo.SelectedIndex -eq 1)
    $isAudioOnly = ($noVideo -or $selMode -eq 'audio_mp3')
    $isVideoOnly = (-not $isAudioOnly -and ($noAudio -or $selMode -eq 'video_only'))

    $customVid = $null; $customAud = $null
    if (-not $noVideo -and $script:App.Parsed -and $script:App.VideoCombo.SelectedIndex -ge 2) {
        $vIdx = $script:App.VideoCombo.SelectedIndex - 2
        if ($vIdx -lt $script:App.Parsed.Videos.Count) { $customVid = $script:App.Parsed.Videos[$vIdx] }
    }
    if (-not $noAudio -and $script:App.Parsed -and $script:App.AudioCombo.SelectedIndex -ge 2) {
        $aIdx = $script:App.AudioCombo.SelectedIndex - 2
        if ($aIdx -lt $script:App.Parsed.Audios.Count) { $customAud = $script:App.Parsed.Audios[$aIdx] }
    }

    $wantSub = ($script:App.SubEnableCheck.IsChecked -eq $true -and $script:App.SubTracks.Count -gt 0 -and -not $isAudioOnly)
    $priTrack = $null; $secTrack = $null
    if ($wantSub) {
        $pIdx = $script:App.SubPriCombo.SelectedIndex
        if ($pIdx -ge 0 -and $pIdx -lt $script:App.SubTracks.Count) { $priTrack = $script:App.SubTracks[$pIdx] }
        $sIdx = $script:App.SubSecCombo.SelectedIndex
        if ($sIdx -gt 0 -and ($sIdx - 1) -lt $script:App.SubTracks.Count) {
            $cand = $script:App.SubTracks[$sIdx - 1]
            if ($priTrack -and $cand.Code -ne $priTrack.Code) { $secTrack = $cand }
        }
        if ($null -eq $priTrack) { $wantSub = $false }
    }

    $multiPIdx = $script:App.MultiPModeCombo.SelectedIndex
    $playlistSpec = ''
    $useNoPlaylist = $true
    if ($script:App.MultiPCount -gt 1) {
        if ($multiPIdx -eq 1) { $useNoPlaylist = $false }
        elseif ($multiPIdx -eq 2) {
            $useNoPlaylist = $false
            $playlistSpec = $script:App.MultiPRangeBox.Text.Trim()
            $rangeOk = $false
            if ($playlistSpec -notmatch '\d{10}' -and $playlistSpec -match '^\d+(?:\s*-\s*\d+)?(?:\s*,\s*\d+(?:\s*-\s*\d+)?)*$') {
                $rangeOk = $true
                foreach ($tok in ($playlistSpec -split ',')) {
                    $t = $tok.Trim()
                    if ($t -match '^(\d+)\s*-\s*(\d+)$') {
                        $sN = [int]$Matches[1]; $eN = [int]$Matches[2]
                        if ($sN -lt 1 -or $eN -lt $sN -or $eN -gt $script:App.MultiPCount) { $rangeOk = $false; break }
                    } else {
                        $sN = [int]$t
                        if ($sN -lt 1 -or $sN -gt $script:App.MultiPCount) { $rangeOk = $false; break }
                    }
                }
            }
            if (-not $rangeOk) {
                $script:App.VideoMetaText.Text = "集数格式不对（示例：1-3,5，范围 1..$($script:App.MultiPCount)）"
                $script:App.MultiPRangeBox.Focus() | Out-Null
                return
            }
            $playlistSpec = ($playlistSpec -replace '\s+', '')
        }
    }

    $hardBurn  = ($script:App.SubMethodCombo.SelectedIndex -eq 0)
    $deleteRaw = ($script:App.SubDelRawCheck.IsChecked -eq $true)
    # Direct-Burn Pipeline: download raw video + raw audio + subs -> ONE single FFmpeg GPU pass (skip intermediate MP4 merge!)
    $directBurn = ($wantSub -and $hardBurn -and $deleteRaw -and $useNoPlaylist -and -not $isAudioOnly)

    $plan = [PSCustomObject]@{
        SelMode       = $selMode
        IsAudioOnly   = $isAudioOnly
        IsVideoOnly   = $isVideoOnly
        CustomVid     = $customVid
        CustomAud     = $customAud
        WantSub          = $wantSub
        PriTrack         = $priTrack
        SecTrack         = $secTrack
        AllSubTracks     = @($script:App.SubTracks)
        HardBurn      = $hardBurn
        DeleteRaw     = $deleteRaw
        DirectBurn    = $directBurn
        KeepAss       = ($script:App.SubKeepAssCheck.IsChecked -eq $true)
        UseNoPlaylist    = $useNoPlaylist
        PlaylistSpec     = $playlistSpec
        ProbeDurationSec = if ($script:App.Parsed -and $script:App.Parsed.DurationSec) { [double]$script:App.Parsed.DurationSec } else { 0.0 }
    }

    $task = New-DownloadTask -jobObj $script:App.DraftJob -planObj $plan
    $script:App.Tasks.Add($task)
    $script:App.HasPendingDraft = $false
    # Collapse expanded drawer so live ProgressCard is immediately visible front-and-center
    if ($script:App.AdvExpanded) {
        $script:App.AdvExpanded = $false
        $script:App.AdvDrawer.Visibility = 'Collapsed'
        $script:App.AdvToggleBtn.Content = '更多选项（画质 / 选集 / 字幕）▾'
    }
    $script:App.QueueUiDirty = $true
    Pump-TaskQueue
    Refresh-LayoutVisibility
    if ($script:App.ActiveTask) { Sync-ActiveProgressUi -task $script:App.ActiveTask -flushQueueNow $true }
}

function Enqueue-QuickJob($jobObj) {
    if ($script:App.CloseTimer) { $script:App.CloseTimer.Stop(); $script:App.AutoCloseRow.Visibility = 'Collapsed' }
    $m = $jobObj.mode
    $plan = [PSCustomObject]@{
        SelMode       = $m
        IsAudioOnly   = ($m -eq 'audio_mp3')
        IsVideoOnly   = ($m -eq 'video_only')
        CustomVid     = $null
        CustomAud     = $null
        WantSub       = $false
        PriTrack      = $null
        SecTrack      = $null
        HardBurn      = $true
        DeleteRaw     = $true
        DirectBurn    = $false
        KeepAss       = $false
        UseNoPlaylist = $true
        PlaylistSpec  = ''
    }
    $task = New-DownloadTask -jobObj $jobObj -planObj $plan
    $script:App.Tasks.Add($task)
    if ($script:App.Tasks.Count -eq 1 -and -not $script:App.HasPendingDraft) {
        $script:App.DraftJob = $jobObj
        $script:App.SiteChipText.Text = $jobObj.site
        $script:App.VideoTitleText.Text = $jobObj.title
        $script:App.DestDirText.Text = $task.EffDir
        $script:App.ProbeBar.Visibility = 'Collapsed'
        Update-CookieChipVisual
    }
    $script:App.QueueUiDirty = $true
    Pump-TaskQueue
    Refresh-LayoutVisibility
}

function Start-TaskDownloadProcess($task, [bool]$forceNative = $false) {
    if (-not (Test-Path -LiteralPath $YtDlpExe)) {
        $task.Status = 'error'; $task.ErrorMsg = '缺少 yt-dlp.exe，请先打开主启动器完成首次部署'
        $script:App.ActiveTask = $null; $script:App.QueueUiDirty = $true; Pump-TaskQueue; return
    }

    $ctx = Build-YtDlpBaseArgs -cfg $script:App.Cfg -site $task.Site -u $task.Url `
        -tempCookieFile $task.TempCookieFile -cookieSynced $task.CookieSynced -taskWorkDir $task.WorkDir -forceNative $forceNative
    $task.EffDir      = $ctx.EffectiveDir
    $task.UsedAria2   = $ctx.UsedAria2
    $task.RuntimeCk   = $ctx.RuntimeCk
    $task.DlStartTime = [DateTime]::Now
    $task.StreamLabel = ''

    $plan = $task.Plan
    $ytArgs = [System.Collections.Generic.List[string]]::new($ctx.BaseArgs)
    $ytArgs.Add('--newline')
    $ytArgs.Add('--progress')
    if ($plan.IsVideoOnly) { $ytArgs.AddRange([string[]]@('--replace-in-metadata','title','\Z',' [VideoOnly]')) }

    if ($plan.DirectBurn) {
        # Direct-Burn Mode: download raw separate video & audio tracks into task temp dir — ZERO wasted intermediate MP4 merge!
        $ytArgs.Add('--no-playlist')
        $ytArgs.Add('--no-embed-thumbnail')
        $ytArgs.Add('--no-write-thumbnail')
        $ytArgs.Add('-P'); $ytArgs.Add("home:$($task.WorkDir)")
        $ytArgs.Add('-o'); $ytArgs.Add('raw_%(id)s_%(format_id)s.%(ext)s')

        $vSel = if ($plan.CustomVid) {
                    $cH = [int]$plan.CustomVid.QualityRank
                    if ($cH -gt 0) { "$($plan.CustomVid.FormatId)/bv*[height<=$cH]/bv*" } else { "$($plan.CustomVid.FormatId)/bv*" }
                }
                elseif ($plan.SelMode -eq 'best_1080') { 'bv*[height<=1080]/bv*' }
                else { 'bv*' }
        $aSel = if ($plan.CustomAud) { "$($plan.CustomAud.FormatId)/ba" } else { 'ba' }

        if ($plan.IsVideoOnly) {
            $ytArgs.Add('-f'); $ytArgs.Add($(if ($plan.CustomVid) { $plan.CustomVid.FormatId } else { 'bv*[acodec=none]/bv*' }))
        } elseif ($plan.CustomVid -and $plan.CustomVid.HasAudio -and -not $plan.CustomAud) {
            $ytArgs.Add('-f'); $ytArgs.Add($plan.CustomVid.FormatId)
        } else {
            # Comma separates video and audio into independent raw files without running yt-dlp Merger!
            $ytArgs.Add('-f'); $ytArgs.Add("$vSel,$aSel")
        }

        if (Test-Path -LiteralPath $task.DlRecFile) { Remove-Item -LiteralPath $task.DlRecFile -Force -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $task.DlLogOut)  { Remove-Item -LiteralPath $task.DlLogOut  -Force -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $task.DlLogErr)  { Remove-Item -LiteralPath $task.DlLogErr  -Force -ErrorAction SilentlyContinue }
        $ytArgs.Add('--print-to-file'); $ytArgs.Add('after_move:[%(filepath)j,%(vcodec|null)j,%(acodec|null)j,%(webpage_url|null)j,%(title|null)j,%(id|null)j]'); $ytArgs.Add($task.DlRecFile)
        $ytArgs.Add($task.Url)
    } else {
        $ytArgs.Add('--embed-thumbnail')
        if ($plan.UseNoPlaylist) {
            $ytArgs.Add('--no-playlist')
        } else {
            $ytArgs.Add('--yes-playlist')
            $ytArgs.Add('-o'); $ytArgs.Add('%(playlist_title|合集)s/P%(playlist_index)02d - %(title)s [%(id)s].%(ext)s')
            if (-not [string]::IsNullOrWhiteSpace($plan.PlaylistSpec)) { $ytArgs.Add('--playlist-items'); $ytArgs.Add($plan.PlaylistSpec) }
        }

        if ($plan.IsAudioOnly) {
            $aFmt = if ($plan.CustomAud) { "$($plan.CustomAud.FormatId)/ba/b" } else { 'ba/b' }
            $ytArgs.Add('-f'); $ytArgs.Add($aFmt)
            $ytArgs.Add('-x'); $ytArgs.Add('--audio-format'); $ytArgs.Add('mp3'); $ytArgs.Add('--audio-quality'); $ytArgs.Add('0')
        } elseif ($plan.IsVideoOnly) {
            $vFmt = if ($plan.CustomVid) {
                $cap = [int]$plan.CustomVid.QualityRank
                if ($cap -gt 0) { "$($plan.CustomVid.FormatId)/bv*[height<=$cap][acodec=none]/bv*[height<=$cap]/bv*[acodec=none]/bv*" }
                else { "$($plan.CustomVid.FormatId)/bv*[acodec=none]/bv*" }
            } else { 'bv*[acodec=none]/bv*' }
            $ytArgs.Add('-f'); $ytArgs.Add($vFmt)
            $ytArgs.Add('--merge-output-format'); $ytArgs.Add('mp4')
        } elseif ($plan.CustomVid -and $plan.CustomAud) {
            if ($plan.CustomVid.HasAudio) {
                # Keep the explicit track, discard only the mixed stream's own audio.
                $ytArgs.AddRange([string[]]@('--audio-multistreams', '--postprocessor-args', 'Merger+ffmpeg_o:-map -0:a?'))
            }
            # Graceful multi-P fallback: exact P1 IDs -> exact vid + best aud -> <= chosen resolution cap + best aud -> global best!
            $vidId = $plan.CustomVid.FormatId; $audId = $plan.CustomAud.FormatId; $cap = [int]$plan.CustomVid.QualityRank
            $fmtSpec = if ($cap -gt 0) {
                "$vidId+$audId/$vidId+ba/bv*[height<=$cap]+$audId/bv*[height<=$cap]+ba/b[height<=$cap]/bv*+ba/b"
            } else {
                "$vidId+$audId/$vidId+ba/bv*+$audId/bv*+ba/b"
            }
            $ytArgs.Add('-f'); $ytArgs.Add($fmtSpec)
            $ytArgs.Add('--merge-output-format'); $ytArgs.Add('mp4')
        } elseif ($plan.CustomVid) {
            $vidId = $plan.CustomVid.FormatId; $cap = [int]$plan.CustomVid.QualityRank
            $fmtSpec = if ($plan.CustomVid.HasAudio) {
                if ($cap -gt 0) { "$vidId/b[height<=$cap]/bv*[height<=$cap]+ba/bv*+ba/b" } else { "$vidId/bv*+ba/b" }
            } else {
                if ($cap -gt 0) { "$vidId+ba/bv*[height<=$cap]+ba/b[height<=$cap]/bv*+ba/b" } else { "$vidId+ba/$vidId/bv*+ba/b" }
            }
            $ytArgs.Add('-f'); $ytArgs.Add($fmtSpec)
            $ytArgs.Add('--merge-output-format'); $ytArgs.Add('mp4')
        } elseif ($plan.CustomAud) {
            $vBase = if ($plan.SelMode -eq 'best_1080') { 'bv*[height<=1080]' } else { 'bv*' }
            $ytArgs.Add('-f'); $ytArgs.Add("$vBase+$($plan.CustomAud.FormatId)/$vBase+ba/bv*+ba/b")
            $ytArgs.Add('--merge-output-format'); $ytArgs.Add('mp4')
        } elseif ($plan.SelMode -eq 'best_1080') {
            $ytArgs.Add('-f'); $ytArgs.Add('bv*[height<=1080]+ba/b[height<=1080]/bv*+ba/b')
            $ytArgs.Add('--merge-output-format'); $ytArgs.Add('mp4')
        } else {
            $ytArgs.Add('-f'); $ytArgs.Add('bv*+ba/b')
            $ytArgs.Add('--merge-output-format'); $ytArgs.Add('mp4')
        }

        if (Test-Path -LiteralPath $task.DlRecFile) { Remove-Item -LiteralPath $task.DlRecFile -Force -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $task.DlLogOut)  { Remove-Item -LiteralPath $task.DlLogOut  -Force -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $task.DlLogErr)  { Remove-Item -LiteralPath $task.DlLogErr  -Force -ErrorAction SilentlyContinue }
        $ytArgs.Add('--print-to-file'); $ytArgs.Add('after_move:[%(filepath|null)j,%(webpage_url|null)j]'); $ytArgs.Add($task.DlRecFile)
        $ytArgs.Add($task.Url)
    }

    $task.Status = 'downloading'
    $task.Pct    = 0.0
    $task.Stage  = "下载中 · $($ctx.EngineNote)"
    $task.Detail = '连接中...'
    $script:App.ActiveTask = $task

    try {
        $script:App.ActiveProc = Start-HiddenProcess -exePath $YtDlpExe -argList $ytArgs.ToArray() `
            -workDir $BaseDir -stdoutFile $task.DlLogOut -stderrFile $task.DlLogErr
    } catch {
        $task.Status = 'error'; $task.ErrorMsg = "启动下载失败：$($_.Exception.Message)"
        $script:App.ActiveTask = $null
    }
    $script:App.QueueUiDirty = $true
    Refresh-LayoutVisibility
    Sync-ActiveProgressUi -task $task -flushQueueNow $true
}

function Pump-TaskQueue {
    if ($null -ne $script:App.ActiveTask) { return }
    $next = $null
    foreach ($t in $script:App.Tasks) {
        if ($t.Status -eq 'waiting') { $next = $t; break }
    }
    if ($null -ne $next) {
        Start-TaskDownloadProcess -task $next -forceNative $false
        return
    }
    # All queued tasks finished!
    if ($script:App.Tasks.Count -gt 0 -and -not $script:App.HasPendingDraft) {
        Show-CompletionSummary
    } else {
        Refresh-LayoutVisibility
    }
}

# ---- Fixed \r-aware Progress Parser (Fixes aria2c 0.0% stuck bar!) ----
function Parse-DownloadTailProgress([string]$tail, [string]$priorStreamLabel = '') {
    $res = @{ HasPct = $false; Pct = 0.0; Stage = ''; Detail = ''; StreamLabel = $priorStreamLabel }
    if ([string]::IsNullOrWhiteSpace($tail)) { return $res }

    # CRITICAL: Split on BOTH \r\n, standalone \r (aria2c in-place updates!), and \n!
    $frames = @($tail -split "`r`n|`r|`n")

    # Detect latest stream destination tag (video vs audio)
    for ($k = $frames.Count - 1; $k -ge 0; $k--) {
        $f = $frames[$k].Trim()
        if ($f -match '^\[download\]\s+Destination:\s+(.+)$') {
            $dst = $Matches[1]
            if ($dst -match '\.(m4a|opus|mp3|webm|aac|flac)$' -or $dst -match '\.f302\d\d\.') { $res.StreamLabel = '音轨' }
            else { $res.StreamLabel = '视频轨' }
            break
        }
    }

    for ($i = $frames.Count - 1; $i -ge 0; $i--) {
        $ln = $frames[$i].Trim()
        if ($ln -eq '') { continue }
        if ($ln -match '^\[Merger\]')         { $res.HasPct = $true; $res.Pct = 99.0; $res.Stage = '合并音视频...'; $res.Detail = '即将完成'; return $res }
        if ($ln -match '^\[ExtractAudio\]')   { $res.HasPct = $true; $res.Pct = 97.0; $res.Stage = '转 MP3...'; $res.Detail = '转换中'; return $res }
        if ($ln -match '^\[EmbedThumbnail\]') { $res.HasPct = $true; $res.Pct = 99.5; $res.Stage = '写入封面...'; $res.Detail = '即将完成'; return $res }
        if ($ln -match '^\[download\]\s+100%\s+of\s+(\S+)\s+in\s+(\S+)(?:\s+at\s+(\S+))?') {
            $res.HasPct = $true; $res.Pct = 100.0
            $res.Detail = "已完成 · 总计 $($Matches[1]) · 耗时 $($Matches[2])"
            return $res
        }
        if ($ln -match '^\[download\]\s+(\d+(?:\.\d+)?)%\s+of\s+~?(\S+)(?:\s+at\s+(\S+))?(?:\s+ETA\s+(\S+))?') {
            $res.HasPct = $true; $res.Pct = [double]$Matches[1]
            $spd = if ($Matches[3]) { $Matches[3] } else { '计算中' }
            $eta = if ($Matches[4]) { " · 剩余 $($Matches[4])" } else { '' }
            $pfx = if ($res.StreamLabel) { "$($res.StreamLabel) · " } else { '' }
            $res.Detail = "$pfx$spd · 总计 $($Matches[2])$eta"
            return $res
        }
        # aria2c readout: [#abc 12MiB/1.5GiB(0%) CN:4 DL:16MiB ETA:1m35s] (percentage group optional!)
        if ($ln -match '\[\#[0-9a-fA-F]+\s+([0-9.]+[A-Za-z]+)/([0-9.]+[A-Za-z]+)(?:\((\d+)%\))?\s+CN:(\d+)\s+DL:([0-9.]+[A-Za-z]+)(?:\s+ETA:([^\]]+))?\]') {
            $doneStr = $Matches[1]; $totStr = $Matches[2]; $pctInt = $Matches[3]
            $cn = $Matches[4]; $dl = $Matches[5]; $etaRaw = $Matches[6]
            $doneB = Parse-HumanSizeToBytes $doneStr
            $totB  = Parse-HumanSizeToBytes $totStr
            $pct = if ($totB -gt 0 -and $doneB -ge 0) { [Math]::Min(100.0, ($doneB / $totB) * 100.0) }
                   elseif ($pctInt) { [double]$pctInt } else { 0.0 }
            $res.HasPct = $true; $res.Pct = [Math]::Round($pct, 1)
            $eta = if ($etaRaw) { " · 剩余 $($etaRaw.Trim())" } else { '' }
            $pfx = if ($res.StreamLabel) { "$($res.StreamLabel) · " } else { '' }
            $res.Detail = "$pfx${dl}/s (${cn}线程) · $doneStr / $totStr$eta"
            return $res
        }
    }
    return $res
}

# ---- Non-Blocking 3-Tier Subtitle Acquisition (0ms Embedded -> Direct Signed URL -> yt-dlp Fallback) ----
function Publish-DirectRemux($arguments, $destination) {
    $tmp = Join-Path (Split-Path -Parent $destination) ("_tmp_remux_{0}{1}" -f [guid]::NewGuid().ToString('N'), [IO.Path]::GetExtension($destination))
    try {
        $arguments.Add($tmp)
        $r = Invoke-ExeFirstLine $FfmpegExe $arguments.ToArray() 180000
        if ($r.ExitCode -ne 0 -or -not (Test-ValidVideoOutput $tmp)) { return $false }
        [IO.File]::Move($tmp, $destination)
        return $true
    } catch { return $false }
    finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}

function Save-RawDirectEntryWithoutBurn($task, $entry, [switch]$StreamsOnly) {
    # Zero-data-loss fallback when subtitles couldn't be obtained or burn failed in Direct-Burn mode:
    # 1) Losslessly remux raw video + raw audio into final MP4 in $task.EffDir
    # 2) If MP4 container rejects codecs (e.g. VP9/Opus), remux losslessly into MKV in $task.EffDir
    # 3) If remuxing fails completely, move raw files OUT of %TEMP% into $task.EffDir so Closing never deletes them!
    if ($entry.IsDirectRaw) {
        $hasAud = ($entry.RawAudioPath -and (Test-Path -LiteralPath $entry.RawAudioPath) -and -not $task.Plan.IsVideoOnly)
        if (-not $StreamsOnly) {
            $outMp4 = Join-Path $task.EffDir "$($entry.FinalBase).mp4"
            if (Test-Path -LiteralPath $outMp4) {
                $outMp4 = Join-Path $task.EffDir "$($entry.FinalBase) [$([guid]::NewGuid().ToString('N').Substring(0,8))].mp4"
            }
            $ffArgs = [System.Collections.Generic.List[string]]::new()
            $ffArgs.Add('-hide_banner'); $ffArgs.Add('-loglevel'); $ffArgs.Add('error'); $ffArgs.Add('-y')
            $ffArgs.Add('-i'); $ffArgs.Add($entry.FilePath)
            if ($hasAud) {
                $ffArgs.Add('-i'); $ffArgs.Add($entry.RawAudioPath)
                $ffArgs.Add('-map'); $ffArgs.Add('0:v:0'); $ffArgs.Add('-map'); $ffArgs.Add('1:a:0')
                $aCodec = Get-AudioCodecName $entry.RawAudioPath
                $ffArgs.Add('-c:v'); $ffArgs.Add('copy')
                if ($aCodec -in @('aac','mp3','ac3','eac3')) { $ffArgs.Add('-c:a'); $ffArgs.Add('copy') }
                else { $ffArgs.Add('-c:a'); $ffArgs.Add('aac'); $ffArgs.Add('-b:a'); $ffArgs.Add('192k') }
            } else {
                $ffArgs.Add('-map'); $ffArgs.Add('0:v:0'); $ffArgs.Add('-c:v'); $ffArgs.Add('copy')
                if ($task.Plan.IsVideoOnly) { $ffArgs.Add('-an') } else { $ffArgs.Add('-map'); $ffArgs.Add('0:a:0?'); $ffArgs.Add('-c:a'); $ffArgs.Add('copy') }
            }
            $ffArgs.Add('-map_metadata'); $ffArgs.Add('0')
            $ffArgs.Add('-metadata'); $ffArgs.Add("comment=$($entry.SourceUrl)")
            $ffArgs.Add('-movflags'); $ffArgs.Add('+faststart')
            if (Publish-DirectRemux $ffArgs $outMp4) {
                Write-UrlShortcutForMedia -mediaPath $outMp4 -sourceUrl $entry.SourceUrl -cfg $script:App.Cfg
                $task.LastSavedFile = $outMp4
                $task.SavedFiles.Add($outMp4)
                return
            }

            # Tier 2: Lossless MKV remux (supports VP9/AV1/Opus/FLAC natively)
            $outMkv = Join-Path $task.EffDir "$($entry.FinalBase).mkv"
            if (Test-Path -LiteralPath $outMkv) {
                $outMkv = Join-Path $task.EffDir "$($entry.FinalBase) [$([guid]::NewGuid().ToString('N').Substring(0,8))].mkv"
            }
            $mkvArgs = [System.Collections.Generic.List[string]]::new()
            $mkvArgs.Add('-hide_banner'); $mkvArgs.Add('-loglevel'); $mkvArgs.Add('error'); $mkvArgs.Add('-y')
            $mkvArgs.Add('-i'); $mkvArgs.Add($entry.FilePath)
            if ($hasAud) {
                $mkvArgs.Add('-i'); $mkvArgs.Add($entry.RawAudioPath)
                $mkvArgs.Add('-map'); $mkvArgs.Add('0:v:0'); $mkvArgs.Add('-map'); $mkvArgs.Add('1:a:0')
                $mkvArgs.Add('-c'); $mkvArgs.Add('copy')
            } else {
                $mkvArgs.Add('-map'); $mkvArgs.Add('0:v:0'); $mkvArgs.Add('-c:v'); $mkvArgs.Add('copy')
                if ($task.Plan.IsVideoOnly) { $mkvArgs.Add('-an') } else { $mkvArgs.Add('-map'); $mkvArgs.Add('0:a:0?'); $mkvArgs.Add('-c:a'); $mkvArgs.Add('copy') }
            }
            $mkvArgs.Add('-map_metadata'); $mkvArgs.Add('0')
            $mkvArgs.Add('-metadata'); $mkvArgs.Add("comment=$($entry.SourceUrl)")
            if (Publish-DirectRemux $mkvArgs $outMkv) {
                Write-UrlShortcutForMedia -mediaPath $outMkv -sourceUrl $entry.SourceUrl -cfg $script:App.Cfg
                $task.LastSavedFile = $outMkv
                $task.SavedFiles.Add($outMkv)
                return
            }

        }
        # Tier 3: Rescue raw stream file(s) out of %TEMP% into $task.EffDir so Closing never deletes them!
        try {
            $vExt = [System.IO.Path]::GetExtension($entry.FilePath)
            if ([string]::IsNullOrWhiteSpace($vExt)) { $vExt = '.mp4' }
            $rescueVid = Join-Path $task.EffDir "$($entry.FinalBase) [raw]$vExt"
            if (Test-Path -LiteralPath $rescueVid) {
                $rescueVid = Join-Path $task.EffDir "$($entry.FinalBase) [raw_$([guid]::NewGuid().ToString('N').Substring(0,6))]$vExt"
            }
            [IO.File]::Move($entry.FilePath, $rescueVid)
            if ($hasAud -and (Test-Path -LiteralPath $entry.RawAudioPath)) {
                $aExt = [System.IO.Path]::GetExtension($entry.RawAudioPath)
                if ([string]::IsNullOrWhiteSpace($aExt)) { $aExt = '.m4a' }
                $rescueAud = Join-Path $task.EffDir "$($entry.FinalBase) [raw_audio]$aExt"
                if (Test-Path -LiteralPath $rescueAud) {
                    $rescueAud = Join-Path $task.EffDir "$($entry.FinalBase) [raw_audio_$([guid]::NewGuid().ToString('N').Substring(0,6))]$aExt"
                }
                [IO.File]::Move($entry.RawAudioPath, $rescueAud)
                $task.SavedFiles.Add($rescueAud)
            }
            Write-UrlShortcutForMedia -mediaPath $rescueVid -sourceUrl $entry.SourceUrl -cfg $script:App.Cfg
            $task.LastSavedFile = $rescueVid
            $task.SavedFiles.Add($rescueVid)
            return
        } catch {
            $task.Status = 'error'
            foreach ($rawPath in @($entry.FilePath, $entry.RawAudioPath)) {
                if ($rawPath -and [IO.File]::Exists($rawPath)) { [void]$script:RecoveryFiles.Add($rawPath) }
            }
            $task.ErrorMsg = "原始流转存未完成，请检查目标目录和临时目录 $($task.WorkDir) ：$($_.Exception.Message)"
            return
        }
    }
    Write-UrlShortcutForMedia -mediaPath $entry.FilePath -sourceUrl $entry.SourceUrl -cfg $script:App.Cfg
    $task.LastSavedFile = $entry.FilePath
    $task.SavedFiles.Add($entry.FilePath)
}

function Ensure-NativeHostExe {
    if (Test-Path -LiteralPath $NativeHostExe) { return $NativeHostExe }
    $csc = Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    if ((Test-Path -LiteralPath $csc) -and (Test-Path -LiteralPath $NativeHostCs)) {
        $r = Invoke-ExeFirstLine $csc @('/nologo','/optimize+','/target:exe','/r:System.Web.Extensions.dll',"/out:$NativeHostExe",$NativeHostCs) 20000
        if ($r.ExitCode -eq 0 -and (Test-Path -LiteralPath $NativeHostExe)) { return $NativeHostExe }
    }
    return ''
}

function Find-OriginalSpeechTrack([object[]]$tracks, [object]$excludeTrack) {
    if ($null -eq $tracks -or $tracks.Count -eq 0) { return $null }
    $exCode = if ($excludeTrack) { [string]$excludeTrack.Code } else { '' }
    # Priority 1: Non-translated native track (YouTube original speech track has NO &tlang= in DirectUrl!)
    foreach ($tr in $tracks) {
        if ([string]$tr.Code -eq $exCode) { continue }
        if (-not [string]::IsNullOrWhiteSpace([string]$tr.DirectUrl) -and ([string]$tr.DirectUrl -notmatch '(?i)[?&]tlang=')) {
            return $tr
        }
    }
    # Priority 2: Explicit -orig or official track
    foreach ($tr in $tracks) {
        if ([string]$tr.Code -eq $exCode) { continue }
        if (([string]$tr.Code) -match '(?i)-orig$' -or [string]$tr.Source -eq 'official') { return $tr }
    }
    # Priority 3: Standard en / ja fallback
    foreach ($pat in @('^(ai-)?en($|-)','^(ai-)?(ja|jpn)($|-)')) {
        foreach ($tr in $tracks) {
            if ([string]$tr.Code -eq $exCode) { continue }
            if (([string]$tr.Code).ToLowerInvariant() -match $pat) { return $tr }
        }
    }
    return $null
}

function Start-AsyncSubtitleTranslate($task, [string]$sourceSrt, [string]$targetCode) {
    $exe = Ensure-NativeHostExe
    if ([string]::IsNullOrWhiteSpace($exe) -or [string]::IsNullOrWhiteSpace($sourceSrt) -or -not (Test-Path -LiteralPath $sourceSrt)) {
        return $false
    }
    $tag = [Guid]::NewGuid().ToString('N').Substring(0, 6)
    $outSrt      = Join-Path $task.SubDir "trans_${tag}.$targetCode.srt"
    $cleanSrcSrt = Join-Path $task.SubDir "trans_src_${tag}.srt"
    $progFile    = Join-Path $task.SubDir "trans_prog_${tag}.txt"
    $outLog      = Join-Path $task.SubDir "trans_out_${tag}.txt"
    $errLog      = Join-Path $task.SubDir "trans_err_${tag}.txt"

    $effProxy = if (-not [string]::IsNullOrWhiteSpace($script:App.Cfg.Proxy)) { $script:App.Cfg.Proxy.Trim() } else { Get-SystemProxyAddress }
    $tArgs = [System.Collections.Generic.List[string]]::new()
    $tArgs.Add('--translate-srt'); $tArgs.Add($sourceSrt); $tArgs.Add($outSrt); $tArgs.Add($targetCode); $tArgs.Add($progFile)
    $tArgs.Add($(if (-not [string]::IsNullOrWhiteSpace($effProxy)) { $effProxy } else { '' }))
    $tArgs.Add($cleanSrcSrt)

    $task.SubTransProgFile = $progFile
    $task.SubTransOutSrt   = $outSrt
    $task.SubTransCleanSrc = $cleanSrcSrt
    $task.SubTransErrFile  = $errLog
    $task.Status           = 'sub_trans'
    $task.Pct              = 18.0
    $task.Stage            = "翻译字幕 ($targetCode)"
    $task.Detail           = '正在翻译...'
    $script:App.ActiveProc = Start-HiddenProcess -exePath $exe -argList $tArgs.ToArray() `
        -workDir $task.SubDir -stdoutFile $outLog -stderrFile $errLog
    Sync-ActiveProgressUi -task $task -flushQueueNow $true
    return $true
}

function Start-AsyncSubtitleFetch($task, [object]$track, [string]$prefix, [string]$nextStatus, [bool]$forceYtDlp = $false) {
    $task.SubPrefix   = $prefix
    $task.SubOutLog   = Join-Path $task.SubDir "${prefix}_out.txt"
    $task.SubErrLog   = Join-Path $task.SubDir "${prefix}_err.txt"
    $task.SubUsedCurl = $false
    $task.Status      = $nextStatus
    $task.Pct         = switch ($nextStatus) { 'sub_pri' { 8.0 } 'sub_sec' { 14.0 } default { 12.0 } }
    $task.Detail      = if ($task.BurnCurrent.FinalBase) { $task.BurnCurrent.FinalBase } else { Split-Path -Leaf $task.BurnCurrent.FilePath }
    $roleLbl          = switch ($nextStatus) { 'sub_pri' { '主字幕' } 'sub_sec' { '副字幕' } default { '原声底轨' } }

    # Tier 1 (0ms Instant!): Use embedded subtitle text already returned by Bilibili probe JSON!
    if (-not $forceYtDlp -and $task.Plan.UseNoPlaylist -and -not [string]::IsNullOrWhiteSpace($track.InlineData)) {
        $dstInline = Join-Path $task.SubDir "$prefix.$($track.Code).srt"
        [System.IO.File]::WriteAllText($dstInline, $track.InlineData, $utf8NoBom)
        $task.Stage = "读取$roleLbl · $($track.Code)"
        Sync-ActiveProgressUi -task $task -flushQueueNow $true
        $script:App.ActiveProc = $null
        Complete-SubtitleFetchStep -task $task -track $track -stepStatus $nextStatus
        return
    }

    # Tier 2 (Direct Signed URL via curl.exe — 0 extra yt-dlp/Deno webpage hits, minimizes YouTube 429!)
    $curlExe = Join-Path $env:SystemRoot 'System32\curl.exe'
    if (-not $forceYtDlp -and $task.Plan.UseNoPlaylist -and -not [string]::IsNullOrWhiteSpace($track.DirectUrl) -and (Test-WebUrl $track.DirectUrl) -and (Test-Path -LiteralPath $curlExe)) {
        $ext = if ($track.DirectExt) { $track.DirectExt } else { 'vtt' }
        $dstRaw = Join-Path $task.SubDir "$prefix.$($track.Code).$ext"
        $cArgs = [System.Collections.Generic.List[string]]::new()
        $cArgs.Add('-q'); $cArgs.Add('--proto'); $cArgs.Add('=https,http'); $cArgs.Add('--proto-redir'); $cArgs.Add('=https,http')
        $cArgs.Add('-fsSL'); $cArgs.Add('--retry'); $cArgs.Add('1'); $cArgs.Add('--retry-delay'); $cArgs.Add('1')
        $cArgs.Add('--connect-timeout'); $cArgs.Add('12'); $cArgs.Add('--max-time'); $cArgs.Add('35')
        $cArgs.Add('-A'); $cArgs.Add('Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36')
        $effProxy = if (-not [string]::IsNullOrWhiteSpace($script:App.Cfg.Proxy)) { $script:App.Cfg.Proxy.Trim() } else { Get-SystemProxyAddress }
        if ($effProxy) { $cArgs.Add('-x'); $cArgs.Add($effProxy) }
        if ($task.RuntimeCk -and (Test-Path -LiteralPath $task.RuntimeCk)) { $cArgs.Add('-b'); $cArgs.Add($task.RuntimeCk) }
        $cArgs.Add('-o'); $cArgs.Add($dstRaw)
        $cArgs.Add($track.DirectUrl)

        $task.SubUsedCurl = $true
        $task.Stage = "下载$roleLbl · $($track.Code)"
        $script:App.ActiveProc = Start-HiddenProcess -exePath $curlExe -argList $cArgs.ToArray() `
            -workDir $task.SubDir -stdoutFile $task.SubOutLog -stderrFile $task.SubErrLog
        Sync-ActiveProgressUi -task $task -flushQueueNow $true
        return
    }

    # Tier 3 (Standard yt-dlp fallback for multi-P episodes or tracks without direct URL)
    $subArgs = [System.Collections.Generic.List[string]]::new()
    $subArgs.Add('--encoding'); $subArgs.Add('utf-8')
    $subArgs.Add('--no-warnings'); $subArgs.Add('--no-playlist'); $subArgs.Add('--skip-download')
    $subArgs.Add('--no-write-thumbnail'); $subArgs.Add('--ignore-no-formats-error')
    $subArgs.Add('--sleep-subtitles'); $subArgs.Add('2')
    $subArgs.Add('--ffmpeg-location'); $subArgs.Add($BaseDir)
    if ($track.Source -eq 'auto') { $subArgs.Add('--write-auto-subs') } else { $subArgs.Add('--write-subs') }
    $subArgs.Add('--sub-langs'); $subArgs.Add($track.Code)
    $subArgs.Add('--convert-subs'); $subArgs.Add('srt')
    if (-not [string]::IsNullOrWhiteSpace($script:App.Cfg.Proxy)) { $subArgs.Add('--proxy'); $subArgs.Add($script:App.Cfg.Proxy.Trim()) }
    if ($task.RuntimeCk -and (Test-Path -LiteralPath $task.RuntimeCk)) { $subArgs.Add('--cookies'); $subArgs.Add($task.RuntimeCk) }
    elseif ($script:App.Cfg.CookieMode -eq 'browser') { $subArgs.Add('--cookies-from-browser'); $subArgs.Add($script:App.Cfg.CookieBrowser) }
    $subArgs.Add('-P'); $subArgs.Add($task.SubDir)
    $subArgs.Add('-o'); $subArgs.Add("$prefix.%(ext)s")
    $subArgs.Add($task.BurnCurrent.SourceUrl)

    $task.Stage = "下载$roleLbl · $($track.Code)"
    $script:App.ActiveProc = Start-HiddenProcess -exePath $YtDlpExe -argList $subArgs.ToArray() `
        -workDir $BaseDir -stdoutFile $task.SubOutLog -stderrFile $task.SubErrLog
    Sync-ActiveProgressUi -task $task -flushQueueNow $true
}

function Complete-SubtitleFetchStep($task, [object]$track, [string]$stepStatus) {
    $srt = Find-OrConvertFetchedSrt -subDir $task.SubDir -prefix $task.SubPrefix -langCode $track.Code
    if ([string]::IsNullOrWhiteSpace($srt) -and $task.SubUsedCurl -and -not $task.SubRetriedYt) {
        $curlErr = (Read-SharedTextTail $task.SubErrLog 1024).Trim()
        # If direct URL expired (403/404) or curl failed for non-429 reason, refresh via yt-dlp once
        if ($curlErr -notmatch '429') {
            $task.SubRetriedYt = $true
            Start-AsyncSubtitleFetch -task $task -track $track -prefix $task.SubPrefix -nextStatus $stepStatus -forceYtDlp $true
            return
        }
    }
    $task.SubRetriedYt = $false

    if ($stepStatus -eq 'sub_pri') {
        $task.PriSrtPath = $srt
        if ([string]::IsNullOrWhiteSpace($srt)) {
            $subErr = (Read-SharedTextTail $task.SubErrLog 1024).Trim()
            if ($subErr -match '429') {
                $task.PriHit429 = $true
                $task.SubWarning = "主字幕 $($track.Code) 触发 YouTube HTTP 429 频控"
            } elseif ($subErr -match 'ERROR:\s*(.+)') {
                $task.SubWarning = "字幕拉取失败：$($Matches[1])"
            } else {
                $task.SubWarning = "未能拉取到 $($track.Code) 字幕"
            }
        }
        # Bilingual: always fetch secondary track first (also doubles as clean translation source when Pri hit 429!)
        if ($task.Plan.SecTrack) {
            $tag2 = [Guid]::NewGuid().ToString('N').Substring(0, 6)
            Start-AsyncSubtitleFetch -task $task -track $task.Plan.SecTrack -prefix "sec_$tag2" -nextStatus 'sub_sec'
            return
        }
        if (-not [string]::IsNullOrWhiteSpace($task.PriSrtPath)) {
            Start-TaskFfmpegBurn $task
        } elseif ($task.PriHit429) {
            # Single-language 429 bypass: fetch native non-tlang speech track, then auto-translate into target language!
            $origTrack = Find-OriginalSpeechTrack -tracks $task.Plan.AllSubTracks -excludeTrack $task.Plan.PriTrack
            if ($origTrack) {
                $task.SubSrcTrack = $origTrack
                $tagS = [Guid]::NewGuid().ToString('N').Substring(0, 6)
                Start-AsyncSubtitleFetch -task $task -track $origTrack -prefix "src_$tagS" -nextStatus 'sub_src'
                return
            }
            Save-RawDirectEntryWithoutBurn -task $task -entry $task.BurnCurrent
            Begin-NextBurnEntryForTask $task
        } else {
            Save-RawDirectEntryWithoutBurn -task $task -entry $task.BurnCurrent
            Begin-NextBurnEntryForTask $task
        }
    } elseif ($stepStatus -eq 'sub_src') {
        if (-not [string]::IsNullOrWhiteSpace($srt)) {
            if (Start-AsyncSubtitleTranslate -task $task -sourceSrt $srt -targetCode $task.Plan.PriTrack.Code) {
                return
            }
        }
        Save-RawDirectEntryWithoutBurn -task $task -entry $task.BurnCurrent
        Begin-NextBurnEntryForTask $task
    } else {
        # stepStatus -eq 'sub_sec'
        $task.SecSrtPath = $srt
        if ([string]::IsNullOrWhiteSpace($task.PriSrtPath) -and -not [string]::IsNullOrWhiteSpace($task.SecSrtPath)) {
            # Bilingual 429 bypass: translate the freshly fetched clean original secondary SRT into primary target language!
            if ($task.PriHit429 -and (Start-AsyncSubtitleTranslate -task $task -sourceSrt $task.SecSrtPath -targetCode $task.Plan.PriTrack.Code)) {
                return
            }
            # Fallback if translation unavailable: promote secondary subtitle to single-language burn
            $task.PriSrtPath = $task.SecSrtPath
            $task.SecSrtPath = ''
            $task.SubWarning = "$($task.SubWarning)；已自动改用副字幕 $($task.Plan.SecTrack.Code) 压制"
            Start-TaskFfmpegBurn $task
        } elseif (-not [string]::IsNullOrWhiteSpace($task.PriSrtPath)) {
            if ([string]::IsNullOrWhiteSpace($task.SecSrtPath)) {
                $task.SubWarning = "副字幕 $($task.Plan.SecTrack.Code) 未拉取到，已使用主字幕单语压制"
            }
            Start-TaskFfmpegBurn $task
        } else {
            Save-RawDirectEntryWithoutBurn -task $task -entry $task.BurnCurrent
            Begin-NextBurnEntryForTask $task
        }
    }
}

function Find-OrConvertFetchedSrt([string]$subDir, [string]$prefix, [string]$langCode = '') {
    if (-not [string]::IsNullOrWhiteSpace($langCode)) {
        $exact = Join-Path $subDir "$prefix.$langCode.srt"
        if (Test-Path -LiteralPath $exact) { return $exact }
    }
    $srts = @(Get-ChildItem -LiteralPath $subDir -File -Filter "$prefix*.srt" -ErrorAction SilentlyContinue)
    if ($srts.Count -gt 0) { return $srts[0].FullName }
    # Fallback: if yt-dlp saved .vtt/.ass without converting, convert cleanly with ffmpeg
    $others = @(Get-ChildItem -LiteralPath $subDir -File -Filter "$prefix*" -ErrorAction SilentlyContinue | Where-Object { $_.Extension -in @('.vtt','.ass','.ssa','.ttml','.srv3') })
    if ($others.Count -gt 0 -and (Test-Path -LiteralPath $FfmpegExe)) {
        $dstSrt = Join-Path $subDir "$prefix.conv.srt"
        $r = Invoke-ExeFirstLine $FfmpegExe @('-hide_banner','-loglevel','error','-y','-i',$others[0].FullName,$dstSrt) 30000
        if ($r.ExitCode -eq 0 -and (Test-Path -LiteralPath $dstSrt) -and (Get-Item -LiteralPath $dstSrt).Length -gt 10) {
            return $dstSrt
        }
    }
    return ''
}

function Begin-NextBurnEntryForTask($task) {
    if ($task.Status -eq 'error') {
        $script:App.ActiveTask = $null
        $script:App.QueueUiDirty = $true
        Pump-TaskQueue
        return
    }
    if ($task.BurnQueue.Count -eq 0) {
        $task.Status = 'done'
        $task.Pct    = 100.0
        if ($task.LastSavedFile) { $script:App.LastSavedFile = $task.LastSavedFile }
        $script:App.LastSavedDir = $task.EffDir
        $script:App.ActiveTask   = $null
        $script:App.QueueUiDirty = $true
        Pump-TaskQueue
        return
    }
    $entry = $task.BurnQueue.Dequeue()
    # Never let cancellation of a later episode delete a completed output.
    $task.BurnOutPath      = ''
    $task.BurnFinalOutPath = ''
    $task.BurnCurrent       = $entry
    $task.PriSrtPath        = ''
    $task.SecSrtPath        = ''
    $task.PriHit429         = $false
    $task.PriAutoTranslated = $false
    $task.SubSrcTrack       = $null
    $tag = [Guid]::NewGuid().ToString('N').Substring(0, 6)
    Start-AsyncSubtitleFetch -task $task -track $task.Plan.PriTrack -prefix "pri_$tag" -nextStatus 'sub_pri'
}

function Start-TaskFfmpegBurn($task) {
    $plan    = $task.Plan
    $entry   = $task.BurnCurrent
    $rawFile = $entry.FilePath
    $rawAud  = if ($entry.PSObject.Properties['RawAudioPath']) { [string]$entry.RawAudioPath } else { '' }
    $hasSeparateAud = (-not [string]::IsNullOrWhiteSpace($rawAud) -and (Test-Path -LiteralPath $rawAud) -and -not $plan.IsVideoOnly)
    $srcUrl  = $entry.SourceUrl
    $tag     = [Guid]::NewGuid().ToString('N').Substring(0, 6)

    # Immediately paint transition state BEFORE ffprobe / ASS merge / encoder probe!
    $task.Status        = 'burning'
    $task.Pct           = 1.0
    $task.BurnStartTime = [DateTime]::UtcNow
    $task.Stage         = if ($plan.HardBurn) { '准备压制字幕...' } else { '准备封装字幕...' }
    $task.Detail        = '准备中...'
    Sync-ActiveProgressUi -task $task -flushQueueNow $true

    $dimR = Invoke-ExeFirstLine $FfprobeExe @('-v','error','-select_streams','v:0','-show_entries','stream=width,height','-of','csv=p=0:s=x',$rawFile)
    $vw = 1920; $vh = 1080
    if ($dimR.FirstLine -match '^(\d+)x(\d+)$') { $vw = [int]$Matches[1]; $vh = [int]$Matches[2] }

    # 4-tier duration resolution so % bar NEVER fails on raw DASH / WebM streams where format=duration is N/A!
    $totSec = 0.0
    $durR = Invoke-ExeFirstLine $FfprobeExe @('-v','error','-show_entries','format=duration','-of','default=nw=1:nk=1',$rawFile)
    [void][double]::TryParse($durR.FirstLine, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$totSec)
    if ($totSec -le 0.1) {
        $durR2 = Invoke-ExeFirstLine $FfprobeExe @('-v','error','-select_streams','v:0','-show_entries','stream=duration','-of','default=nw=1:nk=1',$rawFile)
        [void][double]::TryParse($durR2.FirstLine, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$totSec)
    }
    if ($totSec -le 0.1 -and $hasSeparateAud) {
        $durR3 = Invoke-ExeFirstLine $FfprobeExe @('-v','error','-show_entries','format=duration','-of','default=nw=1:nk=1',$rawAud)
        [void][double]::TryParse($durR3.FirstLine, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$totSec)
    }
    if ($totSec -le 0.1 -and $task.ProbeDurationSec -gt 0.1) {
        $totSec = [double]$task.ProbeDurationSec
    }
    $task.BurnTotalSec = $totSec

    $assName = "merged_$tag.ass"
    $assPath = Join-Path $task.SubDir $assName
    Build-MergedAssFile -primarySrt $task.PriSrtPath -secondarySrt $task.SecSrtPath -outAssPath $assPath -videoW $vw -videoH $vh
    $task.BurnAssPath = $assPath

    $dir  = if ($entry.PSObject.Properties['IsDirectRaw'] -and $entry.IsDirectRaw) { $task.EffDir } else { Split-Path -Parent $rawFile }
    $base = if ($entry.PSObject.Properties['FinalBase'] -and -not [string]::IsNullOrWhiteSpace($entry.FinalBase)) { $entry.FinalBase } else { [System.IO.Path]::GetFileNameWithoutExtension($rawFile) }
    $subTag = if (-not [string]::IsNullOrWhiteSpace($task.SecSrtPath)) { '[双语字幕]' } else { '[字幕]' }
    $outExt = if ($plan.HardBurn) { '.mp4' } else { '.mkv' }
    $outPath = Join-Path $dir "$base $subTag$outExt"
    if (Test-Path -LiteralPath $outPath) {
        Save-RawDirectEntryWithoutBurn $task $entry
        if ($task.BurnQueue.Count -gt 0) {
            # Multi-P: skip only this colliding episode and preserve remaining episodes!
            $task.SubWarning = "部分分P已存在同名字幕成片，已保留原片并跳过覆盖：$outPath"
            Begin-NextBurnEntryForTask $task
            return
        }
        $task.Status = 'error'
        $task.ErrorMsg = "已存在同名字幕成片，请先改名或移走：$outPath"
        $script:App.ActiveTask = $null
        $script:App.QueueUiDirty = $true
        Pump-TaskQueue
        return
    }
    $tmpBurnPath = Join-Path $dir ("_tmp_burn_{0}_{1}{2}" -f $PID, $tag, $outExt)
    $task.BurnFinalOutPath = $outPath
    $task.BurnOutPath      = $tmpBurnPath
    $progName              = "ffprog_$tag.txt"
    $task.BurnProgFile     = Join-Path $task.SubDir $progName
    $task.BurnErrFile      = Join-Path $task.SubDir "fferr_$tag.txt"

    $ffArgs = [System.Collections.Generic.List[string]]::new()
    $ffArgs.Add('-nostdin'); $ffArgs.Add('-hide_banner'); $ffArgs.Add('-loglevel'); $ffArgs.Add('error'); $ffArgs.Add('-y')
    # Run ffmpeg with working dir = $task.SubDir so both -progress and ass= use clean relative filenames (zero Windows drive-colon issues!)
    $ffArgs.Add('-progress'); $ffArgs.Add($progName); $ffArgs.Add('-nostats')

    if ($plan.HardBurn) {
        if ($task.ForceCpuFallback) {
            $enc = Select-BestEncoderArgs @{ PreferredEncoder = 'libx264' }
        } else {
            if ($null -eq $script:App.CachedEncoder) {
                $script:App.CachedEncoder = Select-BestEncoderArgs $script:App.Cfg
            }
            $enc = $script:App.CachedEncoder
        }
        $task.BurnEncLabel = $enc.Label
        $ffArgs.Add('-i'); $ffArgs.Add($rawFile)
        if ($hasSeparateAud) {
            # Direct-Burn: raw video (input 0) + raw audio (input 1) + ASS -> ONE pass!
            $ffArgs.Add('-i'); $ffArgs.Add($rawAud)
            $ffArgs.Add('-map'); $ffArgs.Add('0:v:0'); $ffArgs.Add('-map'); $ffArgs.Add('1:a:0')
            $audCodec = Get-AudioCodecName $rawAud
        } else {
            $ffArgs.Add('-map'); $ffArgs.Add('0:v:0')
            if ($plan.IsVideoOnly) {
                $audCodec = ''
            } else {
                $audCodec = Get-AudioCodecName $rawFile
                if (-not [string]::IsNullOrEmpty($audCodec)) { $ffArgs.Add('-map'); $ffArgs.Add('0:a:0') }
            }
        }
        $ffArgs.Add('-vf'); $ffArgs.Add("ass=$assName")
        $ffArgs.AddRange([string[]]$enc.Args)
        if ([string]::IsNullOrEmpty($audCodec)) { $ffArgs.Add('-an') }
        elseif ($audCodec -eq 'aac')           { $ffArgs.Add('-c:a'); $ffArgs.Add('copy') }
        else                                   { $ffArgs.Add('-c:a'); $ffArgs.Add('aac'); $ffArgs.Add('-b:a'); $ffArgs.Add('192k') }
        $ffArgs.Add('-map_metadata'); $ffArgs.Add('0')
        $ffArgs.Add('-metadata'); $ffArgs.Add("comment=$srcUrl")
        $ffArgs.Add('-movflags'); $ffArgs.Add('+faststart')
        $ffArgs.Add($tmpBurnPath)
        $task.Stage = "压制字幕 · $($enc.Label)"
    } else {
        $task.BurnEncLabel = 'MKV 软封'
        $ffArgs.Add('-i'); $ffArgs.Add($rawFile)
        $ffArgs.Add('-i'); $ffArgs.Add($assPath)
        $ffArgs.Add('-map'); $ffArgs.Add('0'); $ffArgs.Add('-map'); $ffArgs.Add('1')
        $ffArgs.Add('-c'); $ffArgs.Add('copy'); $ffArgs.Add('-c:s'); $ffArgs.Add('ass')
        $ffArgs.Add('-disposition:s:0'); $ffArgs.Add('default')
        $ffArgs.Add('-map_metadata'); $ffArgs.Add('0')
        $ffArgs.Add('-metadata'); $ffArgs.Add("comment=$srcUrl")
        $ffArgs.Add($tmpBurnPath)
        $task.Stage = '封装 MKV 字幕...'
    }

    $task.Status        = 'burning'
    $task.Pct           = 1.5
    $task.BurnStartTime = [DateTime]::UtcNow
    $task.Detail        = "$($task.BurnEncLabel) · 启动中..."
    $script:App.ActiveProc = Start-HiddenProcess -exePath $FfmpegExe -argList $ffArgs.ToArray() `
        -workDir $task.SubDir -stdoutFile (Join-Path $task.SubDir "ffout_$tag.txt") -stderrFile $task.BurnErrFile
    Sync-ActiveProgressUi -task $task -flushQueueNow $true
}

# ---- Queue Action Helpers ----
function Stop-TaskById([int]$tid) {
    $t = $script:App.ActiveTask
    if ($null -eq $t -or $t.Id -ne $tid) { return }
    if ($script:App.ActiveProc) { Stop-ProcessTree $script:App.ActiveProc; $script:App.ActiveProc = $null }
    # Other jobs can write to the same folder. Keep partial files for resume.
    if ($t.Status -eq 'burning' -and $t.BurnOutPath -and (Test-Path -LiteralPath $t.BurnOutPath)) {
        Remove-Item -LiteralPath $t.BurnOutPath -Force -ErrorAction SilentlyContinue
    }
    if ($t.Status -in @('burning','sub_pri','sub_sec','sub_src','sub_trans') -and $t.BurnCurrent.IsDirectRaw) {
        Save-RawDirectEntryWithoutBurn $t $t.BurnCurrent -StreamsOnly
    }
    if ($t.Status -ne 'error') {
        $t.Status   = 'cancelled'
        $t.ErrorMsg = '已停止，未下完的文件已保留，可重试续传。'
    }
    $script:App.ActiveTask   = $null
    $script:App.QueueUiDirty = $true
    Pump-TaskQueue
}

function Remove-WaitingTaskById([int]$tid) {
    for ($i = $script:App.Tasks.Count - 1; $i -ge 0; $i--) {
        if ($script:App.Tasks[$i].Id -eq $tid -and $script:App.Tasks[$i].Status -eq 'waiting') {
            $script:App.Tasks.RemoveAt($i)
            break
        }
    }
    $script:App.QueueUiDirty = $true
    Refresh-LayoutVisibility
}

function Retry-TaskById([int]$tid) {
    foreach ($t in $script:App.Tasks) {
        if ($t.Id -eq $tid -and $t.Status -in @('error','cancelled')) {
            $t.Status = 'waiting'; $t.ErrorMsg = ''; $t.SubWarning = ''; $t.Pct = 0.0; $t.RetriedNative = $false
            break
        }
    }
    $script:App.QueueUiDirty = $true
    Pump-TaskQueue
    Refresh-LayoutVisibility
}

function Open-TaskFolderById([int]$tid) {
    if ($script:App.CloseTimer) { $script:App.CloseTimer.Stop(); $script:App.AutoCloseRow.Visibility = 'Collapsed' }
    foreach ($t in $script:App.Tasks) {
        if ($t.Id -eq $tid) {
            if ($t.LastSavedFile -and (Test-Path -LiteralPath $t.LastSavedFile)) {
                Start-Process explorer.exe -ArgumentList "/select,`"$($t.LastSavedFile)`""
            } elseif (Test-Path -LiteralPath $t.EffDir) {
                Start-Process explorer.exe -ArgumentList "`"$($t.EffDir)`""
            }
            return
        }
    }
}

