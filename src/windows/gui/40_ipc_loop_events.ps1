# ============================================================================
# 8. Live IPC Inbox Receiver (Single-Instance Queue Injection)
# ============================================================================
function Receive-IncomingInboxJob($inJob) {
    # Live webpage theme sync unless user manually toggled theme
    if (-not $script:App.UserLockedTheme -and $inJob.theme -in @('dark','light')) {
        $script:App.ThemeSource = $inJob.theme
        $wantDark = ($inJob.theme -eq 'dark')
        if ($wantDark -ne $script:App.IsDark) { Apply-AppTheme $wantDark }
    }

    # Check if already present in pending draft or active/waiting queue
    if ($script:App.HasPendingDraft -and $script:App.DraftJob -and $script:App.DraftJob.canonicalKey -ceq $inJob.canonicalKey) {
        if ($inJob.mode -eq 'window') { return }
        # Quick-mode click on the same video promotes the pending draft cleanly into the queue without duplication
        Stop-DraftProbe
        $script:App.HasPendingDraft = $false
    }
    foreach ($t in $script:App.Tasks) {
        if ($t.CanonicalKey -ceq $inJob.canonicalKey -and $t.Status -in @('waiting','downloading','sub_pri','sub_sec','sub_src','sub_trans','burning')) {
            $script:App.QueueUiDirty = $true
            Refresh-LayoutVisibility
            return
        }
    }

    if ($script:App.CloseTimer) { $script:App.CloseTimer.Stop(); $script:App.AutoCloseRow.Visibility = 'Collapsed' }

    # If all prior tasks were already finished and a new URL arrives, clear old finished history cleanly
    if (-not (Has-RunningOrWaitingTasks) -and -not $script:App.HasPendingDraft) {
        $script:App.Tasks.Clear()
    }

    if ($inJob.mode -ne 'window') {
        # Direct 1-click mode -> straight into queue!
        Enqueue-QuickJob $inJob
    } else {
        # Interactive window mode -> load into top draft card without touching any active download!
        Load-DraftJob $inJob
    }
}

function Poll-InboxFiles {
    if (-not (Test-Path -LiteralPath $InboxDir)) { return }
    $files = @(Get-ChildItem -LiteralPath $InboxDir -File -Filter '*.json' -ErrorAction SilentlyContinue | Sort-Object Name)
    foreach ($f in $files) {
        if ($f.Name -notmatch '^\d+_[a-f0-9]{8}\.json$') { continue }
        try {
            try { $json = [IO.File]::ReadAllText($f.FullName, $utf8NoBom) }
            catch [IO.IOException] { continue } # locked by writer or antivirus, retry next tick
            $raw = ConvertFrom-Json -InputObject $json -ErrorAction Stop
            Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop
            if ($raw -and $raw.url) {
                $nj = Normalize-IncomingJob $raw
                if ($nj) { Receive-IncomingInboxJob $nj }
            }
        } catch [IO.IOException] {
            continue
        } catch {
            Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue
            Write-Warning "无法载入队列任务 $($f.Name)：$($_.Exception.Message)"
        }
    }
}

# ============================================================================
# 9. Master 80ms Non-Blocking DispatcherTimer Loop
# ============================================================================
$script:App.PollTimer = [System.Windows.Threading.DispatcherTimer]::new()
$script:App.PollTimer.Interval = [TimeSpan]::FromMilliseconds(40)
$script:App.PollTimer.Add_Tick({
    # 1) Poll IPC inbox for newly clicked videos from Chrome/Edge
    Poll-InboxFiles

    # 2) Live OS theme linkage (check every 2.5s when following system theme)
    if (-not $script:App.UserLockedTheme -and $script:App.ThemeSource -eq 'system' -and (([DateTime]::UtcNow - $script:App.LastOsThemeTick).TotalSeconds -ge 2.5)) {
        $script:App.LastOsThemeTick = [DateTime]::UtcNow
        $sysDark = Test-WindowsDarkTheme
        if ($sysDark -ne $script:App.IsDark) { Apply-AppTheme $sysDark }
    }

    # 3) Check draft background metadata probe
    if ($script:App.ProbeProc -and $script:App.ProbeProc.HasExited) {
        $script:App.ProbeProc = $null
        Apply-DraftProbeResults
    }
    if ($script:App.FlatProc -and $script:App.FlatProc.HasExited) {
        $script:App.FlatProc = $null
        Apply-DraftFlatResult
    }

    # 4) Poll active queue task
    $t = $script:App.ActiveTask
    if ($null -ne $t -and $null -ne $script:App.ActiveProc) {
        # ---- State: downloading ----
        if ($t.Status -eq 'downloading') {
            $tail = Read-SharedTextTail $t.DlLogOut
            $prog = Parse-DownloadTailProgress -tail $tail -priorStreamLabel $t.StreamLabel
            $t.StreamLabel = $prog.StreamLabel
            if ($prog.HasPct) {
                $t.Pct = $prog.Pct
                if ($prog.Stage)  { $t.Stage  = $prog.Stage }
                if ($prog.Detail) { $t.Detail = $prog.Detail }
                if ($script:App.ProgressCard.Visibility -eq 'Visible') {
                    $script:App.ProgStageText.Text  = $t.Stage
                    $script:App.ProgDetailText.Text = $t.Detail
                    Set-SingleProgressBarPercent $t.Pct
                }
                $script:App.QueueUiDirty = $true
            }

            if ($script:App.ActiveProc.HasExited) {
                $rc = $script:App.ActiveProc.ExitCode
                $script:App.ActiveProc = $null
                if ($rc -ne 0) {
                    $errTail = (Read-SharedTextTail $t.DlLogErr 4096).Trim()
                    # Automatic fallback: if aria2c hit PCDN TLS/socket error, retry ONCE with native OpenSSL engine!
                    if ($t.UsedAria2 -and -not $t.RetriedNative -and ($errTail -match 'aria2c exited with code')) {
                        $t.RetriedNative = $true
                        Start-TaskDownloadProcess -task $t -forceNative $true
                        return
                    }
                    $errLines = @($errTail -split "`r?`n" | Where-Object { $_ -match 'ERROR:' })
                    $msg = if ($errLines.Count -gt 0) { $errLines[$errLines.Count - 1] } elseif ($errTail) { ($errTail -split "`r?`n")[-1] } else { "退出码 $rc" }
                    $t.Status   = 'error'
                    $t.ErrorMsg = $msg
                    $script:App.ActiveTask   = $null
                    $script:App.QueueUiDirty = $true
                    Pump-TaskQueue
                    return
                }

                $t.Pct = 100.0
                if ($script:App.ProgressCard.Visibility -eq 'Visible') { Set-SingleProgressBarPercent 100 }
                $plan = $t.Plan

                if ($plan.DirectBurn) {
                    $dbEntry = Read-DirectBurnStreams -recordFile $t.DlRecFile -fallbackUrl $t.Url -fallbackTitle $t.Title
                    if ($null -eq $dbEntry) {
                        $t.Status = 'error'; $t.ErrorMsg = '未能定位下载的原始视频流，请重试。'
                        $script:App.ActiveTask = $null; $script:App.QueueUiDirty = $true; Pump-TaskQueue; return
                    }
                    $t.BurnQueue.Clear()
                    $t.BurnQueue.Enqueue($dbEntry)
                    Begin-NextBurnEntryForTask $t
                    return
                }

                $entries = @(Read-DownloadedEntries -recordFile $t.DlRecFile -fallbackUrl $t.Url)
                if (-not $entries.Count) {
                    $t.Status = 'error'
                    $t.ErrorMsg = '未能定位下载成片，请检查下载目录及配置。'
                    $script:App.ActiveTask = $null
                    $script:App.QueueUiDirty = $true
                    Pump-TaskQueue
                    return
                }
                if ($plan.IsVideoOnly) {
                    $t.Stage = '去除音轨...'
                    foreach ($e in $entries) {
                        if (-not (Strip-AudioTrackIfPresent $e.FilePath)) {
                            $t.Status = 'error'
                            $t.ErrorMsg = '无法校验或去除音轨，请检查 FFmpeg 和输出目录。'
                            $script:App.ActiveTask = $null
                            $script:App.QueueUiDirty = $true
                            Pump-TaskQueue
                            return
                        }
                    }
                }

                if ($plan.WantSub -and $entries.Count -gt 0) {
                    $t.BurnQueue.Clear()
                    foreach ($e in $entries) { $t.BurnQueue.Enqueue($e) }
                    Begin-NextBurnEntryForTask $t
                    return
                }

                foreach ($e in $entries) {
                    Write-UrlShortcutForMedia -mediaPath $e.FilePath -sourceUrl $e.SourceUrl -cfg $script:App.Cfg
                    $t.LastSavedFile = $e.FilePath
                    $t.SavedFiles.Add($e.FilePath)
                }
                if ($t.LastSavedFile) { $script:App.LastSavedFile = $t.LastSavedFile }
                $script:App.LastSavedDir = $t.EffDir
                $t.Status = 'done'
                $script:App.ActiveTask   = $null
                $script:App.QueueUiDirty = $true
                Pump-TaskQueue
                return
            }
        }
        # ---- State: async primary subtitle fetch ----
        elseif ($t.Status -eq 'sub_pri') {
            if ($script:App.ProgressCard.Visibility -eq 'Visible') {
                $script:App.ProgStageText.Text  = $t.Stage
                $script:App.ProgDetailText.Text = $t.Detail
                Set-SingleProgressBarPercent $t.Pct
            }
            if ($script:App.ActiveProc.HasExited) {
                $script:App.ActiveProc = $null
                Complete-SubtitleFetchStep -task $t -track $t.Plan.PriTrack -stepStatus 'sub_pri'
                return
            }
        }
        # ---- State: async secondary subtitle fetch ----
        elseif ($t.Status -eq 'sub_sec') {
            Sync-ActiveProgressUi -task $t -flushQueueNow $false
            if ($script:App.ActiveProc.HasExited) {
                $script:App.ActiveProc = $null
                Complete-SubtitleFetchStep -task $t -track $t.Plan.SecTrack -stepStatus 'sub_sec'
                return
            }
        }
        # ---- State: async original speech subtitle fetch (for single-lang 429 translation bypass) ----
        elseif ($t.Status -eq 'sub_src') {
            Sync-ActiveProgressUi -task $t -flushQueueNow $false
            if ($script:App.ActiveProc.HasExited) {
                $script:App.ActiveProc = $null
                Complete-SubtitleFetchStep -task $t -track $t.SubSrcTrack -stepStatus 'sub_src'
                return
            }
        }
        # ---- State: async parallel SRT auto-translation (YouTube HTTP 429 bypass!) ----
        elseif ($t.Status -eq 'sub_trans') {
            $tTail = Read-SharedTextTail $t.SubTransProgFile 512
            if ($tTail) {
                $dCnt = 0; $totCnt = 0
                foreach ($ln in ($tTail -split "`r?`n")) {
                    if ($ln -match '^done=(\d+)')  { $dCnt   = [int]$Matches[1] }
                    elseif ($ln -match '^total=(\d+)') { $totCnt = [int]$Matches[1] }
                }
                if ($totCnt -gt 0) {
                    $t.Pct = [Math]::Round([Math]::Min(96.0, 18.0 + ($dCnt / [double]$totCnt) * 78.0), 1)
                    $t.Detail = "已翻译 $dCnt / $totCnt 句"
                }
            }
            Sync-ActiveProgressUi -task $t -flushQueueNow $false
            if ($script:App.ActiveProc.HasExited) {
                $rc = $script:App.ActiveProc.ExitCode
                $script:App.ActiveProc = $null
                if ($rc -eq 0 -and (Test-Path -LiteralPath $t.SubTransOutSrt) -and (Get-Item -LiteralPath $t.SubTransOutSrt).Length -gt 20) {
                    $t.PriSrtPath        = $t.SubTransOutSrt
                    if (-not [string]::IsNullOrWhiteSpace($t.SecSrtPath) -and -not [string]::IsNullOrWhiteSpace($t.SubTransCleanSrc) -and (Test-Path -LiteralPath $t.SubTransCleanSrc)) {
                        # Swap secondary SRT to the identically phrase-grouped source so bilingual lines lock 1:1!
                        $t.SecSrtPath = $t.SubTransCleanSrc
                    }
                    $t.PriAutoTranslated = $true
                    $t.SubWarning        = ''
                    Start-TaskFfmpegBurn $t
                } elseif (-not [string]::IsNullOrWhiteSpace($t.SecSrtPath)) {
                    # Translation failed (network/proxy), still gracefully burn the available secondary subtitle!
                    $t.PriSrtPath = $t.SecSrtPath
                    $t.SecSrtPath = ''
                    $t.SubWarning = "$($t.SubWarning)；自动译制未连通，已改用副字幕 $($t.Plan.SecTrack.Code) 压制"
                    Start-TaskFfmpegBurn $t
                } else {
                    Save-RawDirectEntryWithoutBurn -task $t -entry $t.BurnCurrent
                    Begin-NextBurnEntryForTask $t
                }
                return
            }
        }
        # ---- State: async GPU FFmpeg subtitle burn ----
        elseif ($t.Status -eq 'burning') {
            $pTail   = Read-SharedTextTail $t.BurnProgFile 8192
            $fp      = Parse-FfmpegProgressTail $pTail
            $elapsed = [Math]::Max(0.1, ([DateTime]::UtcNow - $t.BurnStartTime).TotalSeconds)

            if ($fp.HasTime -and $fp.OutSec -gt 0.0) {
                $spdPart = if ($fp.Speed) { " · 倍速 $($fp.Speed)" } elseif ($fp.Fps) { " · $($fp.Fps)fps" } else { '' }
                if ($t.BurnTotalSec -gt 0.1) {
                    $t.Pct = [Math]::Round([Math]::Min(99.5, [Math]::Max(0.5, ($fp.OutSec / $t.BurnTotalSec) * 100.0)), 1)
                    $remSec = [Math]::Max(0.0, $t.BurnTotalSec - $fp.OutSec)
                    $rate = if ($fp.SpeedNum -gt 0.05) { $fp.SpeedNum } else { $fp.OutSec / $elapsed }
                    $etaPart = if ($rate -gt 0.05) { " · 剩余 $(Format-Duration ($remSec / $rate))" } else { '' }
                    $t.Detail = "$($t.BurnEncLabel) · $(Format-Duration $fp.OutSec) / $(Format-Duration $t.BurnTotalSec)$spdPart$etaPart"
                } else {
                    $t.Pct = [Math]::Round([Math]::Min(92.0, 12.0 + ($elapsed * 2.5)), 1)
                    $frPart = if ($fp.Frame -gt 0) { "（第 $($fp.Frame) 帧）" } else { '' }
                    $t.Detail = "$($t.BurnEncLabel) · 已压制 $(Format-Duration $fp.OutSec)$frPart$spdPart"
                }
            } else {
                $t.Pct = [Math]::Round([Math]::Min(5.0, [Math]::Max(1.5, 1.5 + ($elapsed * 0.8))), 1)
                $t.Detail = "$($t.BurnEncLabel) · 启动中（$([int][Math]::Floor($elapsed))s）..."
            }
            Sync-ActiveProgressUi -task $t -flushQueueNow $false

            if ($script:App.ActiveProc.HasExited) {
                $rc = $script:App.ActiveProc.ExitCode
                $script:App.ActiveProc = $null
                $plan  = $t.Plan
                $entry = $t.BurnCurrent

                if ($rc -eq 0 -and (Test-ValidVideoOutput $t.BurnOutPath)) {
                    $finalOut = $t.BurnFinalOutPath
                    if (Test-Path -LiteralPath $finalOut) {
                        Remove-Item -LiteralPath $t.BurnOutPath -Force -ErrorAction SilentlyContinue
                        Save-RawDirectEntryWithoutBurn -task $t -entry $entry
                        if ($t.BurnQueue.Count -gt 0) {
                            $t.SubWarning = "部分分P已存在同名字幕成片，已保留原片并跳过覆盖：$finalOut"
                            Begin-NextBurnEntryForTask $t
                        } else {
                            $t.Status   = 'error'
                            $t.ErrorMsg = "已存在同名字幕成片，请先改名或移走：$finalOut"
                            $script:App.ActiveTask   = $null
                            $script:App.QueueUiDirty = $true
                            Pump-TaskQueue
                        }
                        return
                    }
                    try {
                        [System.IO.File]::Move($t.BurnOutPath, $finalOut)
                    } catch {
                        Remove-Item -LiteralPath $t.BurnOutPath -Force -ErrorAction SilentlyContinue
                        $t.Status   = 'error'
                        $t.ErrorMsg = "保存字幕成片失败（原视频已保留）：$($_.Exception.Message)"
                        Save-RawDirectEntryWithoutBurn -task $t -entry $entry
                        $script:App.ActiveTask   = $null
                        $script:App.QueueUiDirty = $true
                        Pump-TaskQueue
                        return
                    }
                    $t.BurnOutPath = ''
                    Write-UrlShortcutForMedia -mediaPath $finalOut -sourceUrl $entry.SourceUrl -cfg $script:App.Cfg
                    if ($plan.KeepAss -and (Test-Path -LiteralPath $t.BurnAssPath)) {
                        $assDest = Join-Path (Split-Path -Parent $finalOut) ("$([System.IO.Path]::GetFileNameWithoutExtension($finalOut)).ass")
                        Copy-Item -LiteralPath $t.BurnAssPath -Destination $assDest -Force -ErrorAction SilentlyContinue
                    }
                    if ($plan.DeleteRaw -and (Test-Path -LiteralPath $entry.FilePath)) {
                        Remove-Item -LiteralPath $entry.FilePath -Force -ErrorAction SilentlyContinue
                    }
                    if ($entry.PSObject.Properties['RawAudioPath'] -and $entry.RawAudioPath -and (Test-Path -LiteralPath $entry.RawAudioPath)) {
                        Remove-Item -LiteralPath $entry.RawAudioPath -Force -ErrorAction SilentlyContinue
                    }
                    $t.LastSavedFile = $finalOut
                    $t.SavedFiles.Add($finalOut)
                    Begin-NextBurnEntryForTask $t
                } else {
                    if ($t.BurnOutPath -and (Test-Path -LiteralPath $t.BurnOutPath)) {
                        Remove-Item -LiteralPath $t.BurnOutPath -Force -ErrorAction SilentlyContinue
                    }
                    $t.BurnOutPath = ''
                    if ($plan.HardBurn -and -not $t.ForceCpuFallback -and $script:App.CachedEncoder -and $script:App.CachedEncoder.Id -ne 'libx264') {
                        # Task-local CPU fallback so a single bad clip never permanently disables GPU for later tasks
                        $t.ForceCpuFallback = $true
                        Start-TaskFfmpegBurn $t
                        return
                    }
                    $errTail = (Read-SharedTextTail $t.BurnErrFile 2048).Trim()
                    $t.Status   = 'error'
                    $t.ErrorMsg = "字幕压制失败（原视频已保留）：$(if ($errTail) { $errTail } else { "FFmpeg 退出码 $rc" })"
                    Save-RawDirectEntryWithoutBurn -task $t -entry $entry
                    $script:App.ActiveTask   = $null
                    $script:App.QueueUiDirty = $true
                    Pump-TaskQueue
                }
                return
            }
        }
    }

    # 5) Throttled queue panel redraw (max ~4 fps so buttons stay easy to click!)
    if ($script:App.QueueUiDirty -and (([DateTime]::UtcNow - $script:App.LastQueueRedraw).TotalMilliseconds -ge 250)) {
        Render-QueuePanel
    }
})

# ============================================================================
# 10. Event Handlers & Lifecycle
# ============================================================================
$window.Add_SourceInitialized({
    if ([string]::IsNullOrWhiteSpace($ScreenshotOut)) {
        try {
            $script:App.Hwnd = ([System.Windows.Interop.WindowInteropHelper]::new($script:App.Win)).Handle.ToInt64()
            Update-InstanceRegistryFile
        } catch {}
    }
})

$script:App.TopBar.Add_MouseLeftButtonDown({
    if ($_.ChangedButton -eq 'Left') { try { $script:App.Win.DragMove() } catch {} }
})

$script:App.ThemeBtn.Add_Click({
    $script:App.UserLockedTheme = $true
    Apply-AppTheme (-not $script:App.IsDark)
})

$script:App.MinBtn.Add_Click({ $script:App.Win.WindowState = 'Minimized' })
$script:App.CloseBtn.Add_Click({ $script:App.Win.Close() })
$script:App.FinishCloseBtn.Add_Click({ $script:App.Win.Close() })

$script:App.CancelIdleBtn.Add_Click({
    if (Has-RunningOrWaitingTasks) {
        # Don't kill running downloads — simply dismiss the pending draft & return to live queue view!
        Stop-DraftProbe
        $script:App.HasPendingDraft = $false
        Refresh-LayoutVisibility
    } else {
        $script:App.Win.Close()
    }
})

$script:App.AdvToggleBtn.Add_Click({
    $script:App.AdvExpanded = -not $script:App.AdvExpanded
    if ($script:App.AdvExpanded) {
        $script:App.AdvDrawer.Visibility = 'Visible'
        $script:App.AdvToggleBtn.Content = '收起选项 ▴'
    } else {
        $script:App.AdvDrawer.Visibility = 'Collapsed'
        $script:App.AdvToggleBtn.Content = '更多选项（画质 / 选集 / 字幕）▾'
    }
})

$script:App.MultiPChip.Add_MouseLeftButtonUp({
    if (-not $script:App.AdvExpanded) {
        $script:App.AdvExpanded = $true
        $script:App.AdvDrawer.Visibility = 'Visible'
        $script:App.AdvToggleBtn.Content = '收起选项 ▴'
    }
})

$script:App.ModeBestMp4.Add_Checked({   Sync-SelectionState 'mode' })
$script:App.Mode1080.Add_Checked({      Sync-SelectionState 'mode' })
$script:App.ModeVideoOnly.Add_Checked({ Sync-SelectionState 'mode' })
$script:App.ModeAudioMp3.Add_Checked({  Sync-SelectionState 'mode' })
$script:App.VideoCombo.Add_SelectionChanged({ Sync-SelectionState 'combo' })
$script:App.AudioCombo.Add_SelectionChanged({ Sync-SelectionState 'combo' })
$script:App.MultiPModeCombo.Add_SelectionChanged({ $script:App.MultiPRangeBox.IsEnabled = ($script:App.MultiPModeCombo.SelectedIndex -eq 2) })
$script:App.SubEnableCheck.Add_Checked({   $script:App.SubOptionsPanel.Visibility = 'Visible' })
$script:App.SubEnableCheck.Add_Unchecked({ $script:App.SubOptionsPanel.Visibility = 'Collapsed' })

$script:App.StartBtn.Add_Click({ Enqueue-CurrentDraft })

$script:App.StopBtn.Add_Click({
    if ($script:App.ActiveTask) { Stop-TaskById $script:App.ActiveTask.Id }
})

$script:App.RetryBtn.Add_Click({
    if ($script:App.CloseTimer) { $script:App.CloseTimer.Stop(); $script:App.AutoCloseRow.Visibility = 'Collapsed' }
    foreach ($t in $script:App.Tasks) {
        if ($t.Status -in @('error','cancelled')) {
            Reset-TaskForRetry $t
        }
    }
    $script:App.QueueUiDirty = $true
    Pump-TaskQueue
    Refresh-LayoutVisibility
})

$script:App.ClearDoneQueueBtn.Add_Click({
    for ($i = $script:App.Tasks.Count - 1; $i -ge 0; $i--) {
        if ($script:App.Tasks[$i].Status -in @('done','error','cancelled')) {
            $script:App.Tasks.RemoveAt($i)
        }
    }
    $script:App.QueueUiDirty = $true
    Refresh-LayoutVisibility
})

$script:App.StayOpenBtn.Add_Click({
    if ($script:App.CloseTimer) { $script:App.CloseTimer.Stop() }
    $script:App.AutoCloseRow.Visibility = 'Collapsed'
})

$script:App.OpenFolderBtn.Add_Click({
    if ($script:App.CloseTimer) { $script:App.CloseTimer.Stop() }
    $script:App.AutoCloseRow.Visibility = 'Collapsed'
    if ($script:App.LastSavedFile -and (Test-Path -LiteralPath $script:App.LastSavedFile)) {
        Start-Process explorer.exe -ArgumentList "/select,`"$($script:App.LastSavedFile)`""
    } elseif ($script:App.LastSavedDir -and (Test-Path -LiteralPath $script:App.LastSavedDir)) {
        Start-Process explorer.exe -ArgumentList "`"$($script:App.LastSavedDir)`""
    }
})

$window.Add_ContentRendered({
    $script:App.PollTimer.Start()

    if ($initJob.mode -ne 'window' -and -not $PreviewMode) {
        $script:App.HasPendingDraft = $false
        Enqueue-QuickJob $initJob
    } else {
        Load-DraftJob $initJob
    }

    if ($PreviewMode -and $PreviewQueue) {
        # Populate realistic running + waiting queue items for visual inspection
        $fake1 = [PSCustomObject]@{ Id=101; Site='YouTube'; Title='Hell''s Kitchen Season 10 Ep.1 (Full Episode)'; ModeSummary='最高画质 MP4 + 双语字幕'; Status='downloading'; Pct=46.8; Stage='下载中 · 普通下载'; Detail='视频轨 · 14.2MiB/s · 总计 286MiB · 剩余 00:11'; ErrorMsg=''; SubWarning='' }
        $fake2 = [PSCustomObject]@{ Id=102; Site='Bilibili'; Title='【官方 MV】Never Gonna Give You Up - Rick Astley'; ModeSummary='只要画面 + 字幕'; Status='waiting'; Pct=0.0; Stage='排队中'; Detail=''; ErrorMsg=''; SubWarning='' }
        $script:App.Tasks.Add($fake1)
        $script:App.Tasks.Add($fake2)
        Refresh-LayoutVisibility
    }

    if (-not [string]::IsNullOrWhiteSpace($ScreenshotOut)) {
        if ($ExpandForScreenshot) {
            $script:App.AdvExpanded = $true
            $script:App.AdvDrawer.Visibility = 'Visible'
            $script:App.AdvToggleBtn.Content = '收起选项 ▴'
            $script:App.SubEnableCheck.IsChecked = $true
            $script:App.SubOptionsPanel.Visibility = 'Visible'
            $script:App.Win.UpdateLayout()
        }
        $snapTimer = [System.Windows.Threading.DispatcherTimer]::new()
        $snapTimer.Interval = [TimeSpan]::FromMilliseconds(260)
        $snapTimer.Add_Tick({
            $this.Stop()
            try {
                $script:App.Win.UpdateLayout()
                $dpi = 1.5
                $wPx = [int][Math]::Ceiling($script:App.Win.ActualWidth * $dpi)
                $hPx = [int][Math]::Ceiling($script:App.Win.ActualHeight * $dpi)
                $rtb = [System.Windows.Media.Imaging.RenderTargetBitmap]::new($wPx, $hPx, 96.0 * $dpi, 96.0 * $dpi, [System.Windows.Media.PixelFormats]::Pbgra32)
                $dv  = [System.Windows.Media.DrawingVisual]::new()
                $dc  = $dv.RenderOpen()
                $bgHex = if ($script:App.IsDark) { '#121316' } else { '#EEF2F6' }
                $dc.DrawRectangle(([System.Windows.Media.BrushConverter]::new()).ConvertFromString($bgHex), $null, [System.Windows.Rect]::new(0, 0, $script:App.Win.ActualWidth, $script:App.Win.ActualHeight))
                $vb  = [System.Windows.Media.VisualBrush]::new($script:App.Win)
                $dc.DrawRectangle($vb, $null, [System.Windows.Rect]::new(0, 0, $script:App.Win.ActualWidth, $script:App.Win.ActualHeight))
                $dc.Close()
                $rtb.Render($dv)
                $enc = [System.Windows.Media.Imaging.PngBitmapEncoder]::new()
                $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($rtb))
                $fs = [System.IO.File]::Open($ScreenshotOut, [System.IO.FileMode]::Create)
                try { $enc.Save($fs) } finally { $fs.Dispose() }
            } catch {}
            $script:App.Win.Close()
        })
        $snapTimer.Start()
    }
})

$window.Add_Closing({
    param($sender, $cancelEv)
    if ([string]::IsNullOrWhiteSpace($ScreenshotOut)) {
        # Return a decision from the mutex callback. Assignments there are local to its scope.
        $canClose = Invoke-WithInstanceMutex {
            # If auto-closing from countdown and a new job just landed in inbox, cancel close and process it!
            if (Test-Path -LiteralPath $InboxDir) {
                $pending = @(Get-ChildItem -LiteralPath $InboxDir -File -Filter '*.json' -ErrorAction SilentlyContinue)
                if ($pending.Name -match '^\d+_[a-f0-9]{8}\.json$') { return $false }
            }
            if (Test-Path -LiteralPath $InstanceFile) {
                try {
                    $curI = [System.IO.File]::ReadAllText($InstanceFile, $utf8NoBom) | ConvertFrom-Json
                    if ($curI -and [int]$curI.pid -eq $PID -and (-not $curI.processStartUtc -or [long]$curI.processStartUtc -eq $script:ProcessStartUtcTicks)) {
                        Remove-Item -LiteralPath $InstanceFile -Force -ErrorAction SilentlyContinue
                    }
                } catch {}
            }
            return $true
        }
        if (-not $canClose) {
            $wasAuto = [bool]$script:App.AutoClosing
            $script:App.AutoClosing = $false
            $cancelEv.Cancel = $true
            if ($script:App.CloseTimer) { $script:App.CloseTimer.Stop(); $script:App.AutoCloseRow.Visibility = 'Collapsed' }
            Poll-InboxFiles
            if (($null -eq $canClose -or $wasAuto) -and $script:App.CloseTimer -and -not $script:App.HasPendingDraft -and -not (Has-RunningOrWaitingTasks)) {
                $script:App.CountdownSec = 1
                $script:App.CloseTimer.Start()
            }
            return
        }
    }
    if ($script:App.PollTimer)  { $script:App.PollTimer.Stop() }
    if ($script:App.CloseTimer) { $script:App.CloseTimer.Stop() }
    Stop-DraftProbe
    if ($script:App.ActiveProc) { Stop-ProcessTree $script:App.ActiveProc }
    $active = $script:App.ActiveTask
    if ($active -and $active.BurnOutPath) {
        Remove-Item -LiteralPath $active.BurnOutPath -Force -ErrorAction SilentlyContinue
    }
    if ($active -and $active.Status -in @('burning','sub_pri','sub_sec','sub_src','sub_trans') -and $null -ne $active.BurnCurrent -and $active.BurnCurrent.PSObject.Properties['IsDirectRaw'] -and $active.BurnCurrent.IsDirectRaw) {
        Save-RawDirectEntryWithoutBurn $active $active.BurnCurrent -StreamsOnly
    }
    if (Test-Path -LiteralPath $script:App.RootWorkDir) {
        if ($script:RecoveryFiles.Count -eq 0) {
            Remove-Item -LiteralPath $script:App.RootWorkDir -Recurse -Force -ErrorAction SilentlyContinue
        } else {
            # A destination may go offline. Keep only unsaved streams, never session cookies or logs.
            Get-ChildItem -LiteralPath $script:App.RootWorkDir -File -Recurse -Force | ForEach-Object {
                if (-not $script:RecoveryFiles.Contains($_.FullName)) {
                    Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }
    foreach ($file in $sessionCookies) {
        Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
    }
    if (Test-HostFile $script:App.JobFile '^vd_gui_job_[0-9a-f]{12}\.json$') {
        Remove-Item -LiteralPath $script:App.JobFile -Force -ErrorAction SilentlyContinue
    }
})

[void]$window.ShowDialog()
