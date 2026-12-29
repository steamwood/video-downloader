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
    if ($script:App.CloseTimer) { $script:App.CloseTimer.Stop(); $script:App.AutoCloseRow.Visibility = 'Collapsed' }
    $script:App.ProbeBar.IsIndeterminate = $false
    $script:App.ProbeBar.Visibility = 'Hidden'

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
        $script:App.AdvToggleBtn.Content = '更多选项（画质 / 选集 / 字幕）'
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
        $script:App.ProbeBar.IsIndeterminate = $false
        $script:App.ProbeBar.Visibility = 'Hidden'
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
        $script:App.QueueUiDirty = $true
        Pump-TaskQueue
        return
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


# ---- Queue Action Helpers ----
function Stop-TaskById([int]$tid) {
    $t = $script:App.ActiveTask
    if ($null -eq $t -or $t.Id -ne $tid) { return }
    if ($script:App.ActiveProc) { Stop-ProcessTree $script:App.ActiveProc; $script:App.ActiveProc = $null }
    # Other jobs can write to the same folder. Keep partial files for resume.
    if ($t.Status -eq 'burning' -and $t.BurnOutPath -and (Test-Path -LiteralPath $t.BurnOutPath)) {
        Remove-Item -LiteralPath $t.BurnOutPath -Force -ErrorAction SilentlyContinue
    }
    if ($t.Status -in @('burning','sub_pri','sub_sec','sub_src','sub_trans') -and $null -ne $t.BurnCurrent -and $t.BurnCurrent.PSObject.Properties['IsDirectRaw'] -and $t.BurnCurrent.IsDirectRaw) {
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

function Reset-TaskForRetry($t) {
    if ($t.WorkDir -and $null -ne $script:RecoveryFiles -and $script:RecoveryFiles.Count -gt 0 -and (Test-Path -LiteralPath $t.WorkDir)) {
        $protectedSet = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $hasProtected = $false
        try {
            $normDir = [IO.Path]::GetFullPath($t.WorkDir).TrimEnd('\') + '\'
            foreach ($rf in $script:RecoveryFiles) {
                if ([string]::IsNullOrWhiteSpace($rf)) { continue }
                $rfFull = try { [IO.Path]::GetFullPath($rf) } catch { $rf }
                [void]$protectedSet.Add($rfFull)
                if ($rfFull.StartsWith($normDir, [StringComparison]::OrdinalIgnoreCase)) { $hasProtected = $true }
            }
        } catch { $hasProtected = $true }
        if ($hasProtected) {
            $oldWorkDir = $t.WorkDir
            $rootBase = if ($script:App -and $script:App.RootWorkDir) { $script:App.RootWorkDir } else { Split-Path -Parent $oldWorkDir }
            $newDir = Join-Path $rootBase ("task_$($t.Id)_r$([Guid]::NewGuid().ToString('N').Substring(0,6))")
            $newSub = Join-Path $newDir 'subs'
            [void](New-Item -ItemType Directory -Path $newSub -Force)
            if ($t.TempCookieFile -and (Test-Path -LiteralPath $t.TempCookieFile)) {
                $newCk = Join-Path $newDir 'session_cookie.txt'
                Copy-Item -LiteralPath $t.TempCookieFile -Destination $newCk -Force
                $t.TempCookieFile = $newCk
            } else {
                $t.TempCookieFile = ''
            }
            # Preserve RecoveryFiles-protected raw streams; delete only unprotected temp files/cookies/logs.
            Get-ChildItem -LiteralPath $oldWorkDir -File -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object {
                if (-not $protectedSet.Contains($_.FullName) -and -not $script:RecoveryFiles.Contains($_.FullName)) {
                    Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue
                }
            }
            foreach ($d in @(Get-ChildItem -LiteralPath $oldWorkDir -Directory -Recurse -Force -ErrorAction SilentlyContinue | Sort-Object { $_.FullName.Length } -Descending)) {
                if (@(Get-ChildItem -LiteralPath $d.FullName -Force -ErrorAction SilentlyContinue).Count -eq 0) {
                    Remove-Item -LiteralPath $d.FullName -Force -ErrorAction SilentlyContinue
                }
            }
            $t.WorkDir   = $newDir
            $t.SubDir    = $newSub
            $t.DlLogOut  = (Join-Path $newDir 'dl.out')
            $t.DlLogErr  = (Join-Path $newDir 'dl.err')
            $t.DlRecFile = (Join-Path $newDir 'downloaded_paths.txt')
            $t.RuntimeCk = ''
        }
    }
    $t.Status            = 'waiting'
    $t.Stage             = '排队等待中'
    $t.Detail            = ''
    $t.ErrorMsg          = ''
    $t.SubWarning        = ''
    $t.Pct               = 0.0
    $t.RetriedNative     = $false
    $t.StreamLabel       = ''
    $t.PriHit429         = $false
    $t.PriAutoTranslated = $false
    $t.PriSrtPath        = ''
    $t.SecSrtPath        = ''
    $t.SubSrcTrack       = $null
    $t.SubUsedCurl       = $false
    $t.SubRetriedYt      = $false
    $t.SubTransProgFile  = ''
    $t.SubTransOutSrt    = ''
    $t.SubTransCleanSrc  = ''
    $t.SubTransErrFile   = ''
    if ($t.BurnQueue) { $t.BurnQueue.Clear() }
    $t.BurnCurrent       = $null
    $t.BurnOutPath       = ''
    $t.BurnFinalOutPath  = ''
    $t.ForceCpuFallback  = $false
}

function Remove-WaitingTaskById([int]$tid) {
    $removed = $null
    for ($i = $script:App.Tasks.Count - 1; $i -ge 0; $i--) {
        if ($script:App.Tasks[$i].Id -eq $tid -and $script:App.Tasks[$i].Status -eq 'waiting') {
            $removed = $script:App.Tasks[$i]
            $script:App.Tasks.RemoveAt($i)
            break
        }
    }
    if ($removed -and $removed.WorkDir -and (Test-Path -LiteralPath $removed.WorkDir)) {
        $protectedSet = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $hasProtected = $false
        if ($null -ne $script:RecoveryFiles -and $script:RecoveryFiles.Count -gt 0) {
            try {
                $normDir = [IO.Path]::GetFullPath($removed.WorkDir).TrimEnd('\') + '\'
                foreach ($rf in $script:RecoveryFiles) {
                    if ([string]::IsNullOrWhiteSpace($rf)) { continue }
                    $rfFull = try { [IO.Path]::GetFullPath($rf) } catch { $rf }
                    [void]$protectedSet.Add($rfFull)
                    if ($rfFull.StartsWith($normDir, [StringComparison]::OrdinalIgnoreCase)) { $hasProtected = $true }
                }
            } catch { $hasProtected = $true }
        }
        if (-not $hasProtected) {
            Remove-Item -LiteralPath $removed.WorkDir -Recurse -Force -ErrorAction SilentlyContinue
        } else {
            # Preserve RecoveryFiles-protected raw streams; delete only unprotected temp files/cookies/logs.
            Get-ChildItem -LiteralPath $removed.WorkDir -File -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object {
                if (-not $protectedSet.Contains($_.FullName) -and -not $script:RecoveryFiles.Contains($_.FullName)) {
                    Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue
                }
            }
            foreach ($d in @(Get-ChildItem -LiteralPath $removed.WorkDir -Directory -Recurse -Force -ErrorAction SilentlyContinue | Sort-Object { $_.FullName.Length } -Descending)) {
                if (@(Get-ChildItem -LiteralPath $d.FullName -Force -ErrorAction SilentlyContinue).Count -eq 0) {
                    Remove-Item -LiteralPath $d.FullName -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }
    $script:App.QueueUiDirty = $true
    Refresh-LayoutVisibility
}

function Retry-TaskById([int]$tid) {
    if ($script:App.CloseTimer) { $script:App.CloseTimer.Stop(); $script:App.AutoCloseRow.Visibility = 'Collapsed' }
    foreach ($t in $script:App.Tasks) {
        if ($t.Id -eq $tid -and $t.Status -in @('error','cancelled')) {
            Reset-TaskForRetry $t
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

