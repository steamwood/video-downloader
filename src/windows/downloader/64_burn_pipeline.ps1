# ============================================================================
# 8B. Background Burn Pipeline (Download-While-Burning + Dual-NVENC + Long-Tail Rescue)
#     & 2-Way Parallel Pure Download Pool
# ============================================================================
function New-BurnPipeline($choice, [int]$longThresholdSec = 1800, $State = $null) {
    $encObj   = if ($choice.EncoderObj) { $choice.EncoderObj } else { @(Get-AvailableEncoders)[0] }
    $maxSlots = if ($choice.HardBurn -and (Test-SupportsDualSegmentBurn $encObj)) { 2 } else { 1 }
    return [PSCustomObject]@{
        Choice           = $choice
        State            = $State
        EncoderObj       = $encObj
        MaxSlots         = $maxSlots
        LongThresholdSec = $longThresholdSec
        ActiveJobs       = [System.Collections.Generic.List[object]]::new()
        CompletedCount   = 0
        FailedCount      = 0
        FailedLabels     = [System.Collections.Generic.List[string]]::new()
        NextJobId        = 0
    }
}

function Poll-BurnPipeline($pipe, [switch]$BreakLineBeforeLog) {
    $reaped = $false
    $stillActive = [System.Collections.Generic.List[object]]::new()
    foreach ($job in $pipe.ActiveJobs) {
        if (-not $job.Proc.HasExited) {
            $stillActive.Add($job)
            continue
        }
        $reaped = $true
        if ($BreakLineBeforeLog) { Clear-InlineProgressLine; $BreakLineBeforeLog = $false }

        $ok = ($job.Proc.ExitCode -eq 0 -and (Test-ValidVideoOutput $job.TempOutput))
        if ($ok) {
            try { [IO.File]::Move($job.TempOutput, $job.OutFile) } catch { $ok = $false }
        }
        if ($ok) {
            if ($pipe.Choice.KeepAss -and (Test-Path -LiteralPath $job.AssPath)) {
                Copy-Item -LiteralPath $job.AssPath -Destination (Join-Path $job.OutDir "$($job.OutBase) [$($job.Tag)].ass") -Force
            }
            Write-UrlShortcutForMedia -mediaPath $job.OutFile -sourceUrl $job.SourceUrl -state $pipe.State
            if ($pipe.Choice.DeleteRaw -and ($job.VideoPath -ne $job.OutFile)) {
                Remove-Item -LiteralPath $job.VideoPath -Force -ErrorAction SilentlyContinue
            } elseif (-not $pipe.Choice.DeleteRaw) {
                Write-UrlShortcutForMedia -mediaPath $job.VideoPath -sourceUrl $job.SourceUrl -state $pipe.State
            }
            $pipe.CompletedCount++
            Write-Host "[后台成片完成] $($job.Label) -> $($job.OutFile)" -ForegroundColor Green
        } else {
            Remove-Item -LiteralPath $job.TempOutput -Force -ErrorAction SilentlyContinue
            Write-Host "[后台回退] $($job.Label) 后台并行压制未通过，转为 CPU 稳健重压..." -ForegroundColor Yellow
            $fallbackChoice = $pipe.Choice.PSObject.Copy()
            $fallbackChoice.EncoderObj = [PSCustomObject]@{ Id = 'libx264'; IsGpu = $false; Label = 'CPU 软件压制 (libx264)'; Short = 'CPU' }
            $fbOk = Invoke-BurnSubtitleOnVideo -videoPath $job.VideoPath -priSrt $job.PriSrt -secSrt $job.SecSrt -choice $fallbackChoice -workDir $job.SlotDir -SplitDecision 'no' -SourceUrl $job.SourceUrl -State $pipe.State
            if ($fbOk) { $pipe.CompletedCount++ }
            else       { $pipe.FailedCount++; $pipe.FailedLabels.Add($job.FailKey) }
        }
        if (Test-Path -LiteralPath $job.SlotDir) { Remove-Item -LiteralPath $job.SlotDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
    $pipe.ActiveJobs = $stillActive
    return $reaped
}

function Show-BurnPipelineProgress($pipe, [string]$barLabel, [string]$origTitle, [ref]$lastTickRef) {
    if ($pipe.ActiveJobs.Count -eq 0) { return }
    $doneSum = 0.0; $totSum = 0.0; $spdSum = 0.0
    foreach ($j in $pipe.ActiveJobs) {
        $r = Read-FfmpegProgressFile $j.ProgPath
        $d = [Math]::Max(1.0, $j.TotalSec)
        $totSum  += $d
        $doneSum += if ($j.Proc.HasExited -or $r.IsEnd) { $d } else { [Math]::Min($d, $r.OutTimeSec) }
        if (-not $j.Proc.HasExited) { $spdSum += $r.SpeedNum }
    }
    $pct = [Math]::Min(99.9, ($doneSum / [Math]::Max(1.0, $totSum)) * 100.0)
    $spdDisp = if ($spdSum -gt 0.05) { ('合计 {0:F1}x' -f $spdSum) } else { '编码中' }
    $etaText = if ($spdSum -gt 0.05 -and $totSum -gt $doneSum) { "剩余 $(Format-Duration (($totSum - $doneSum) / $spdSum))" } else { '剩余 --:--' }
    $detail  = "并发 $($pipe.ActiveJobs.Count)/$($pipe.MaxSlots) 路 | $spdDisp | $etaText"
    if (-not [Console]::IsOutputRedirected) {
        Write-InlineProgressBar -label $barLabel -percent $pct -detailText $detail
        $now = [DateTime]::UtcNow
        if (($now - $lastTickRef.Value).TotalMilliseconds -ge 250) {
            $lastTickRef.Value = $now
            Set-TerminalProgressState 1 ([int][Math]::Round($pct)) ("[{0:F1}% {1}] {2}" -f $pct, $barLabel, $origTitle)
        }
    }
}

function Wait-BurnPipelineSlot($pipe) {
    [void](Poll-BurnPipeline $pipe)
    if ($pipe.ActiveJobs.Count -lt $pipe.MaxSlots) { return }

    $origTitle = 'yt-dlp 视频下载器 (B站 / YouTube / 全站)'
    try { $origTitle = $Host.UI.RawUI.WindowTitle } catch {}
    $lastTick = [DateTime]::MinValue
    $barShown = $false
    Write-Host "[背压控流] 后台 $($pipe.MaxSlots) 路压制槽位已满，等待任一成片释放槽位与磁盘空间（按 Esc/Ctrl+C 可急停）..." -ForegroundColor DarkCyan
    Enter-CancelCapture
    try {
        while ($pipe.ActiveJobs.Count -ge $pipe.MaxSlots) {
            if (Test-CancelKeyPressed) {
                if ($barShown) { Clear-InlineProgressLine; $barShown = $false }
                Write-Host "[已急停] 正在立即终止全部后台压制进程（无字幕原片已保留）..." -ForegroundColor Yellow
                Stop-BurnPipeline -pipe $pipe -PreserveRaw
                return
            }
            Show-BurnPipelineProgress -pipe $pipe -barLabel '并行压制' -origTitle $origTitle -lastTickRef ([ref]$lastTick)
            $barShown = $true
            Start-Sleep -Milliseconds 100
            if (Poll-BurnPipeline $pipe -BreakLineBeforeLog) { $barShown = $false }
        }
        if ($barShown) { Clear-InlineProgressLine }
    } finally {
        Exit-CancelCapture
        Set-TerminalProgressState 0 0 $origTitle
    }
}

function Submit-BurnPipelineJob(
    $pipe,
    [string]$videoPath,
    [string]$priSrt,
    [string]$secSrt,
    [string]$itemLabel,
    [string]$failKey,
    [int]$remainingAfterThis,
    [string]$SourceUrl = ''
) {
    [void](Poll-BurnPipeline $pipe)
    $totalSec = Get-VideoDurationSeconds $videoPath
    $isLongTail = ($remainingAfterThis -eq 0 -and $pipe.Choice.HardBurn -and (Test-SupportsDualSegmentBurn $pipe.EncoderObj) -and $totalSec -ge $pipe.LongThresholdSec)

    # Smart Coexistence Arbitration:
    # - When queue is busy (remaining > 0 or another slot active): assign whole video to 1 dedicated NVENC slot (zero split overhead).
    # - Long-Tail Rescue: if this is the LAST item, >= 30 min, and GPU has no other active burn slot -> automatically engage 2-segment split!
    if ($isLongTail -and $pipe.ActiveJobs.Count -eq 0) {
        $thrMin = [Math]::Max(1, [int][Math]::Round($pipe.LongThresholdSec / 60.0))
        Write-Host "[智能调度·长尾救援] 最后一项「$itemLabel」时长 $(Format-Duration $totalSec) ≥ $thrMin 分钟且 GPU 双核空闲，自动切换双路分段并行压制！" -ForegroundColor Yellow
        $slotDir = Join-Path $BaseDir ("_sub_work_{0}_s{1}" -f $PID, $pipe.NextJobId)
        $pipe.NextJobId++
        New-Item -ItemType Directory -Path $slotDir -Force | Out-Null
        try {
            $ok = Invoke-BurnSubtitleOnVideo -videoPath $videoPath -priSrt $priSrt -secSrt $secSrt -choice $pipe.Choice -workDir $slotDir -SplitDecision 'yes' -LongThresholdSec $pipe.LongThresholdSec -SourceUrl $SourceUrl -State $pipe.State
            if ($ok) { $pipe.CompletedCount++ } else { $pipe.FailedCount++; $pipe.FailedLabels.Add($failKey) }
        } finally {
            if (Test-Path -LiteralPath $slotDir) { Remove-Item -LiteralPath $slotDir -Recurse -Force -ErrorAction SilentlyContinue }
        }
        return
    }

    Wait-BurnPipelineSlot $pipe
    if ($script:CancelRequested) { return }

    # Re-check Long-Tail Rescue in case waiting emptied all other active slots
    if ($isLongTail -and $pipe.ActiveJobs.Count -eq 0) {
        Write-Host "[智能调度·长尾救援] 其余后台任务已全部结束，最后一项超长视频「$itemLabel」自动启用双路分段并行压制！" -ForegroundColor Yellow
        $slotDir = Join-Path $BaseDir ("_sub_work_{0}_s{1}" -f $PID, $pipe.NextJobId)
        $pipe.NextJobId++
        New-Item -ItemType Directory -Path $slotDir -Force | Out-Null
        try {
            $ok = Invoke-BurnSubtitleOnVideo -videoPath $videoPath -priSrt $priSrt -secSrt $secSrt -choice $pipe.Choice -workDir $slotDir -SplitDecision 'yes' -LongThresholdSec $pipe.LongThresholdSec -SourceUrl $SourceUrl -State $pipe.State
            if ($ok) { $pipe.CompletedCount++ } else { $pipe.FailedCount++; $pipe.FailedLabels.Add($failKey) }
        } finally {
            if (Test-Path -LiteralPath $slotDir) { Remove-Item -LiteralPath $slotDir -Recurse -Force -ErrorAction SilentlyContinue }
        }
        return
    }

    $slotDir = Join-Path $BaseDir ("_sub_work_{0}_s{1}" -f $PID, $pipe.NextJobId)
    $pipe.NextJobId++
    New-Item -ItemType Directory -Path $slotDir -Force | Out-Null

    # Copy SRTs into isolated slot dir so fallback remains intact even if caller cleans up its own workDir
    $slotPri = Join-Path $slotDir 'pri.srt'
    Copy-Item -LiteralPath $priSrt -Destination $slotPri -Force
    $slotSec = $null
    if (-not [string]::IsNullOrWhiteSpace($secSrt) -and (Test-Path -LiteralPath $secSrt)) {
        $slotSec = Join-Path $slotDir 'sec.srt'
        Copy-Item -LiteralPath $secSrt -Destination $slotSec -Force
    }

    $dims    = Get-VideoDimensions $videoPath
    $assPath = Join-Path $slotDir 'merged.ass'
    Build-MergedAssFile -primarySrt $slotPri -secondarySrt $slotSec -outAssPath $assPath -videoW $dims.Width -videoH $dims.Height -fontScale $pipe.Choice.FontScale

    $outDir  = Split-Path -Parent $videoPath
    $outBase = [System.IO.Path]::GetFileNameWithoutExtension($videoPath)
    $tag     = if ($slotSec) { '双语字幕' } else { '字幕' }
    $outExt  = if ($pipe.Choice.HardBurn) { '.mp4' } else { '.mkv' }
    $outFile = Join-Path $outDir "$outBase [$tag]$outExt"
    if (Test-Path -LiteralPath $outFile) {
        Write-Host "[失败] 已存在同名字幕成片，请先改名或移走：$outFile" -ForegroundColor Red
        $pipe.FailedCount++
        $pipe.FailedLabels.Add($failKey)
        Remove-Item -LiteralPath $slotDir -Recurse -Force -ErrorAction SilentlyContinue
        return
    }
    $tempOutput = Join-Path $outDir ("_tmp_burn_{0}{1}" -f [guid]::NewGuid().ToString('N'), $outExt)
    $progPath = Join-Path $slotDir 'prog.txt'
    $metaArgs = Get-FfmpegMetadataArgs -sourceUrl $SourceUrl -metaInputIndex 0

    if ($pipe.Choice.HardBurn) {
        $audInfo = Get-AudioArgsForVideo $videoPath
        $singleW = ($pipe.MaxSlots -gt 1)
        $vArgs   = Get-EncoderFfmpegArgs $pipe.EncoderObj.Id $pipe.Choice.QualityTier -SingleEngineWorker:$singleW
        $preIn   = if ($pipe.EncoderObj.IsGpu) { @('-hwaccel', 'auto') } else { @() }
        $ffArgs  = @('-nostdin', '-hide_banner', '-loglevel', 'error', '-nostats', '-progress', 'prog.txt', '-y') + $preIn + @('-i', $videoPath, '-map', '0:v:0', '-map', '0:a?', '-vf', 'ass=merged.ass') + $vArgs + $audInfo.Args + $metaArgs + @('-movflags', '+faststart', $tempOutput)
    } else {
        $ffArgs  = @('-nostdin', '-hide_banner', '-loglevel', 'error', '-nostats', '-progress', 'prog.txt', '-y', '-i', $videoPath, '-i', 'merged.ass', '-map', '0:v:0', '-map', '0:a?', '-map', '1:0') + $metaArgs + @('-c', 'copy', '-disposition:s:0', 'default', $tempOutput)
    }

    $proc = Start-ManagedProcess $FfmpegExe $ffArgs $slotDir (Join-Path $slotDir 'ff_out.log') (Join-Path $slotDir 'ff_err.log')
    $pipe.ActiveJobs.Add([PSCustomObject]@{
        Label     = $itemLabel
        FailKey   = $failKey
        SourceUrl = $SourceUrl
        VideoPath = $videoPath
        OutFile   = $outFile
        TempOutput = $tempOutput
        OutDir    = $outDir
        OutBase   = $outBase
        Tag       = $tag
        AssPath   = $assPath
        PriSrt    = $slotPri
        SecSrt    = $slotSec
        SlotDir   = $slotDir
        ProgPath  = $progPath
        TotalSec  = $totalSec
        Proc      = $proc
    })
    $nextHint = if ($remainingAfterThis -gt 0) { '，继续下载下一项...' } else { '，正在等待后台收尾...' }
    $longNote = if ($totalSec -ge $pipe.LongThresholdSec -and $remainingAfterThis -gt 0) { ' [超长片整片并行·免切分]' } else { '' }
    Write-Host "[后台压制启动] $itemLabel$longNote（并发 $($pipe.ActiveJobs.Count)/$($pipe.MaxSlots) 路，$($pipe.EncoderObj.Short)）$nextHint" -ForegroundColor Cyan
}

function Complete-BurnPipeline($pipe) {
    if ($null -eq $pipe) { return }
    [void](Poll-BurnPipeline $pipe)
    if ($pipe.ActiveJobs.Count -eq 0) { return }

    Write-Host "`n所有视频已下载完成，正在等待剩余 $($pipe.ActiveJobs.Count) 路后台压制收尾（按 Esc/Ctrl+C 可急停）..." -ForegroundColor Cyan
    $origTitle = 'yt-dlp 视频下载器 (B站 / YouTube / 全站)'
    try { $origTitle = $Host.UI.RawUI.WindowTitle } catch {}
    $lastTick = [DateTime]::MinValue
    $barShown = $false
    Enter-CancelCapture
    try {
        while ($pipe.ActiveJobs.Count -gt 0) {
            if (Test-CancelKeyPressed) {
                if ($barShown) { Clear-InlineProgressLine; $barShown = $false }
                Write-Host "[已急停] 正在立即终止剩余后台压制进程（无字幕原片已保留）..." -ForegroundColor Yellow
                Stop-BurnPipeline -pipe $pipe -PreserveRaw
                return
            }
            Show-BurnPipelineProgress -pipe $pipe -barLabel '后台收尾' -origTitle $origTitle -lastTickRef ([ref]$lastTick)
            $barShown = $true
            Start-Sleep -Milliseconds 100
            if (Poll-BurnPipeline $pipe -BreakLineBeforeLog) { $barShown = $false }
        }
        if ($barShown) { Clear-InlineProgressLine }
    } finally {
        Exit-CancelCapture
        Set-TerminalProgressState 0 0 $origTitle
    }
}

function Stop-BurnPipeline($pipe, [switch]$PreserveRaw) {
    if ($null -eq $pipe) { return }
    foreach ($j in $pipe.ActiveJobs) {
        Stop-ProcessTree $j.Proc
        if ($j.TempOutput) { Remove-Item -LiteralPath $j.TempOutput -Force -ErrorAction SilentlyContinue }
        if ($PreserveRaw) {
            Write-UrlShortcutForMedia -mediaPath $j.VideoPath -sourceUrl $j.SourceUrl -state $pipe.State
        }
        if ($j.SlotDir -and (Test-Path -LiteralPath $j.SlotDir)) { Remove-Item -LiteralPath $j.SlotDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
    $pipe.ActiveJobs.Clear()
}

function Invoke-ParallelDownloadPool([object[]]$tasks, $state, [int]$maxWorkers = 2, [bool]$stopOnError = $false) {
    $dlRoot = Join-Path $BaseDir ("_dl_work_{0}" -f $PID)
    if (Test-Path -LiteralPath $dlRoot) { Remove-Item -LiteralPath $dlRoot -Recurse -Force -ErrorAction SilentlyContinue }
    New-Item -ItemType Directory -Path $dlRoot -Force | Out-Null

    $origTitle = 'yt-dlp 视频下载器 (B站 / YouTube / 全站)'
    try { $origTitle = $Host.UI.RawUI.WindowTitle } catch {}

    $active      = [System.Collections.Generic.List[object]]::new()
    $okCount     = 0
    $failKeys    = [System.Collections.Generic.List[string]]::new()
    $touchedDirs = [System.Collections.Generic.List[string]]::new()
    $nextIdx     = 0
    $total       = $tasks.Count
    $halted      = $false
    $canceled    = $false
    $barShown    = $false
    $lastTick    = [DateTime]::MinValue

    Write-Host "`n已启动双路并发下载（最多 $maxWorkers 并发，每路限 4 线程分片防风控，共 $total 项 | 按 Esc/Ctrl+C 急停）..." -ForegroundColor Cyan
    Enter-CancelCapture
    try {
        while (($nextIdx -lt $total -and -not $halted) -or $active.Count -gt 0) {
            if (Test-CancelKeyPressed) {
                if ($barShown) { Clear-InlineProgressLine; $barShown = $false }
                Write-Host "[已急停] 收到急停指令，正在立即终止全部并发下载进程..." -ForegroundColor Yellow
                $canceled = $true; $halted = $true
                foreach ($w in $active) {
                    Stop-ProcessTree $w.Proc
                    Dispose-YtDlpContext $w.Ctx
                }
                $active.Clear()
                break
            }

            while ($active.Count -lt $maxWorkers -and $nextIdx -lt $total -and -not $halted) {
                $t = $tasks[$nextIdx]
                $wId = $nextIdx
                $nextIdx++
                $ovSub = if ($null -ne $t.PSObject.Properties['SiteSubfolder']) { $t.SiteSubfolder } else { $null }
                $wCtx = New-YtDlpContext -site $t.Site -state $state -workerSuffix "w$wId" -url $t.Url -overrideSiteSubfolder $ovSub -aria2Connections 4
                $touchedDirs.Add($wCtx.EffectiveDownloadDir)
                $wOut = Join-Path $dlRoot "w_${wId}_out.log"
                $wErr = Join-Path $dlRoot "w_${wId}_err.log"
                $wRec = Join-Path $dlRoot "w_${wId}_rec.txt"

                $argsList = [System.Collections.Generic.List[string]]::new()
                $argsList.AddRange([string[]]@(
                    '--newline', '--color', 'never', '--progress-delta', '0.25',
                    '--progress-template', 'download:@@PROG@@|%(progress._percent_str)s|%(progress.status)s|%(progress._speed_str)s|%(info.vcodec)s|%(info.acodec)s',
                    '--progress-template', 'postprocess:@@POST@@|%(progress.postprocessor)s|%(progress.status)s',
                    '--print-to-file', 'after_move:[%(filepath|null)j,%(webpage_url|null)j]', $wRec
                ))
                $argsList.AddRange($wCtx.BaseArgs)
                # Override BaseArgs's -N 8 down to 4 per worker (2 workers x 4 = 8 total) to prevent site rate-limiting
                $argsList.AddRange([string[]]@('--concurrent-fragments', '4'))
                if ($t.ExtraArgs) { $argsList.AddRange([string[]]$t.ExtraArgs) }
                if ($t.IsVideoOnly) { $argsList.AddRange($VideoOnlyTitle) }
                $argsList.Add($t.Url)

                $proc = Start-ManagedProcess $YtDlpExe $argsList.ToArray() $dlRoot $wOut $wErr
                $active.Add([PSCustomObject]@{ Task = $t; Ctx = $wCtx; Proc = $proc; OutLog = $wOut; ErrLog = $wErr; RecFile = $wRec; MaxPct = 0.0; SawVideo = $false })
                if ($barShown) { Clear-InlineProgressLine; $barShown = $false }
                Write-Host "[开始下载] $($t.Label)" -ForegroundColor DarkCyan
            }

            $still = [System.Collections.Generic.List[object]]::new()
            $pctSum = 0.0; $progTags = [System.Collections.Generic.List[string]]::new()
            foreach ($w in $active) {
                if ($w.Proc.HasExited) {
                    if ($barShown) { Clear-InlineProgressLine; $barShown = $false }
                    $ok = ($w.Proc.ExitCode -eq 0)
                    Dispose-YtDlpContext $w.Ctx
                    if ($ok -and $w.Task.IsVideoOnly) {
                        $ok = Strip-AudioTracksFromRecord -recordFile $w.RecFile -fallbackUrl $w.Task.Url
                    }
                    if ($ok) {
                        Write-UrlShortcutsFromRecord -recordFile $w.RecFile -fallbackUrl $w.Task.Url -state $state
                        $okCount++
                        Write-Host "[下载完成] $($w.Task.Label)" -ForegroundColor Green
                    } else {
                        $failKeys.Add($w.Task.FailKey)
                        Write-Host "[下载失败] $($w.Task.Label)" -ForegroundColor Red
                        $errTail = (Read-SharedTextTail $w.ErrLog 1024).Trim()
                        if ($errTail) {
                            $errLine = ($errTail -split "`r?`n" | Where-Object { $_ -match '^ERROR:' } | Select-Object -Last 1)
                            if ($errLine) { Write-Host "  $errLine" -ForegroundColor Red }
                        }
                        Show-DownloadFailureHint $w.Task.Site $state
                        if ($stopOnError) { $halted = $true }
                    }
                } else {
                    $still.Add($w)
                    $pr = Read-YtDlpProgressFile $w.OutLog $w.SawVideo
                    if ($pr.SawVideo) { $w.SawVideo = $true }
                    if ($pr.Percent -gt $w.MaxPct) { $w.MaxPct = $pr.Percent }
                    $pctSum += $w.MaxPct
                    $progTags.Add("$($w.Task.ShortTag) $($pr.StageText)")
                }
            }
            $active = $still

            if ($active.Count -gt 0 -and -not [Console]::IsOutputRedirected) {
                $doneTotal  = $okCount + $failKeys.Count
                $overallPct = [Math]::Min(99.5, (($doneTotal * 100.0) + $pctSum) / [Math]::Max(1, $total))
                $detail = "完成 $doneTotal/$total | " + ($progTags -join '  +  ') + ' | Esc急停'
                Write-InlineProgressBar -label '双路下载' -percent $overallPct -detailText $detail
                $barShown = $true
                $now = [DateTime]::UtcNow
                if (($now - $lastTick).TotalMilliseconds -ge 250) {
                    $lastTick = $now
                    Set-TerminalProgressState 1 ([int][Math]::Round($overallPct)) ("[{0:F1}% 双路下载] {1}" -f $overallPct, $origTitle)
                }
            }
            if ($active.Count -gt 0) { Start-Sleep -Milliseconds 100 }
        }
        if ($barShown) { Clear-InlineProgressLine; $barShown = $false }
        if (-not $canceled) {
            $finalDetail = "完成 $okCount/$total$(if ($failKeys.Count -gt 0) { " (失败 $($failKeys.Count))" }) | 全部结束"
            Write-InlineProgressBar -label '双路下载' -percent 100.0 -detailText $finalDetail -Completed
        }
    } finally {
        Exit-CancelCapture
        foreach ($w in $active) {
            Stop-ProcessTree $w.Proc
            Dispose-YtDlpContext $w.Ctx
        }
        Set-TerminalProgressState 0 0 $origTitle
        if (Test-Path -LiteralPath $dlRoot) { Remove-Item -LiteralPath $dlRoot -Recurse -Force -ErrorAction SilentlyContinue }
    }
    return [PSCustomObject]@{ OkCount = $okCount; FailedKeys = @($failKeys); Canceled = $canceled; TouchedDirs = @($touchedDirs) }
}

