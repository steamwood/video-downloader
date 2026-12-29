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

function Invoke-StudioDownload([string]$url, [string]$site, $state, $ctx) {
    Write-Host "`n正在解析视频画质、分 P 与字幕信息，请稍候（按 Esc/Ctrl+C 可取消）..." -ForegroundColor Cyan

    # Single-call probe for single videos (gets formats + subtitles + multi-P status in one round-trip!)
    $flatInfo = Fetch-YtDlpJson $ctx @('--yes-playlist', '--flat-playlist', '--write-subs', '--write-auto-subs') $url
    if ($script:CancelRequested) { return $null }
    if (-not $flatInfo) {
        Write-Host "[失败] 无法解析视频信息，请检查网络、代理或链接。" -ForegroundColor Red
        return $false
    }

    $entries = if ($flatInfo.entries) { @($flatInfo.entries) } else { @() }
    $isMultiP = ($entries.Count -gt 1)
    $playlistTitle = if ($isMultiP -and $flatInfo.title) { [string]$flatInfo.title } else { '' }

    $detailInfo = $flatInfo
    if ($isMultiP -or (-not $flatInfo.formats)) {
        Write-Host "检测到多 P / 合集（共 $($entries.Count) 集），正在读取第 1 集的画质与字幕详情（按 Esc/Ctrl+C 可取消）..." -ForegroundColor DarkCyan
        $detailInfo = Fetch-YtDlpJson $ctx @('--yes-playlist', '-I', '1', '--write-subs', '--write-auto-subs') $url
        if ($script:CancelRequested) { return $null }
        if (-not $detailInfo) {
            Write-Host "[失败] 无法读取剧集画质与字幕信息。" -ForegroundColor Red
            return $false
        }
        if (-not $detailInfo.formats -and $detailInfo.entries -and $detailInfo.entries.Count -gt 0) { $detailInfo = $detailInfo.entries[0] }
    }

    $parsed = Parse-MediaFormats $detailInfo
    $tracks = @(Get-AvailableSubtitleTracks $detailInfo)
    if ($parsed.Videos.Count -eq 0 -and $parsed.Audios.Count -eq 0) {
        Write-Host "[提示] 未解析到独立流，将使用默认最佳画质直接下载。" -ForegroundColor Yellow
        $recFile = Join-Path $BaseDir ("_dl_rec_{0}.txt" -f $PID)
        try {
            $dl = [System.Collections.Generic.List[string]]::new()
            $dl.AddRange($ctx.BaseArgs)
            $dl.AddRange([string[]]@('--print-to-file', 'after_move:[%(filepath|null)j,%(webpage_url|null)j]', $recFile, $url))
            $ok = ((Invoke-YtDlpWithProgress -ytArgs $dl.ToArray() -barLabel '下载') -eq 0)
            if ($ok) { Write-UrlShortcutsFromRecord -recordFile $recFile -fallbackUrl $url -state $state }
            return $ok
        } finally {
            if (Test-Path -LiteralPath $recFile) { Remove-Item -LiteralPath $recFile -Force -ErrorAction SilentlyContinue }
        }
    }

    Write-Host "解析完成（$($parsed.Videos.Count) 视频轨 / $($parsed.Audios.Count) 音轨 / $($tracks.Count) 条字幕$(if ($isMultiP) { " / 共 $($entries.Count) P" })），已弹出可视化工作台..." -ForegroundColor Green
    $choice = Show-DownloadStudioGui -parsed $parsed -tracks $tracks -entries $entries -playlistTitle $playlistTitle -site $site -state $state
    if ($null -eq $choice) { Write-Host "已取消下载。" -ForegroundColor Yellow; return $null }

    # Build format job queue
    $jobs = [System.Collections.Generic.List[object]]::new()
    if ($choice.Videos.Count -gt 0) {
        $pa = if ($choice.Audios.Count -gt 0) { $choice.Audios[0] } else { $null }
        foreach ($v in $choice.Videos) {
            $isVidOnly = ($null -eq $pa -or ($pa.CodecRaw -eq 'embedded' -and -not $v.HasAudio))
            $hasExplicitAud = ($null -ne $pa -and $pa.CodecRaw -ne 'embedded')
            $baseSpec = if ($isVidOnly) { $v.FormatId } elseif ($hasExplicitAud) { "$($v.FormatId)+$($pa.FormatId)" } else { $v.FormatId }
            # On multi-P videos, append resolution-capped fallback matching video-only vs video+audio intent
            $capH = [int]$v.QualityRank
            $spec = if ($choice.IsMultiP) {
                if ($isVidOnly) {
                    if ($capH -gt 0) { "$baseSpec/bv*[height<=$capH][acodec=none]/bv*[height<=$capH]/bv*[acodec=none]/bv*" } else { "$baseSpec/bv*[acodec=none]/bv*" }
                } else {
                    if ($capH -gt 0) { "$baseSpec/$($v.FormatId)+ba/bv*[height<=$capH]+ba/b[height<=$capH]/bv*+ba/b" } else { "$baseSpec/bv*+ba/b" }
                }
            } else { $baseSpec }
            $lbl  = "$($v.DisplayQuality) [$($v.CodecShort)]$(if ($hasExplicitAud) { " + $($pa.CodecShort)" } elseif ($isVidOnly) { ' [纯视频·无音频]' })"
            $jobs.Add([PSCustomObject]@{ FormatSpec = $spec; ReplaceEmbeddedAudio = ($hasExplicitAud -and $v.HasAudio); Label = $lbl; IsAudioOnly = $false; IsVideoOnly = $isVidOnly })
        }
        for ($i = 1; $i -lt $choice.Audios.Count; $i++) {
            $a = $choice.Audios[$i]
            $spec = if ($choice.IsMultiP) { "$($a.FormatId)/ba/b" } else { $a.FormatId }
            $jobs.Add([PSCustomObject]@{ FormatSpec = $spec; Label = "纯音频: $($a.CodecShort) ($($a.BitrateKbps)k)"; IsAudioOnly = $true; IsVideoOnly = $false; NeedsAudioExtract = ($a.CodecRaw -eq 'embedded') })
        }
    } else {
        foreach ($a in $choice.Audios) {
            $spec = if ($choice.IsMultiP) { "$($a.FormatId)/ba/b" } else { $a.FormatId }
            $jobs.Add([PSCustomObject]@{ FormatSpec = $spec; Label = "纯音频: $($a.CodecShort) ($($a.BitrateKbps)k)"; IsAudioOnly = $true; IsVideoOnly = $false; NeedsAudioExtract = ($a.CodecRaw -eq 'embedded') })
        }
    }

    $pad       = if ($choice.EpTotal -ge 100) { '03d' } else { '02d' }
    $multiFmt  = ($jobs.Count -gt 1)
    $allOk     = $true
    $burnSubs  = ($choice.SubEnabled -and $choice.Videos.Count -gt 0)
    $isMultiEpSelected = ($choice.IsMultiP -and $choice.EpIndices.Count -gt 1)

    # ---- Auto-Prompt for Multi-P Pure Download Parallel Pool ----
    if ($isMultiEpSelected -and -not $burnSubs -and $jobs.Count -eq 1) {
        Write-Host "`n[多 P 下载加速] 检测到已选择 $($choice.EpIndices.Count) 个分 P：" -ForegroundColor Yellow
        Write-Host "  启用「双路并发下载」（同时下载 2 个分 P，每路自动限制 4 线程分片防风控）。" -ForegroundColor Gray
        if (Read-YesNoPrompt '是否启用「多 P 双路并发下载」加速？' $true) {
            $job = $jobs[0]
            $poolTasks = [System.Collections.Generic.List[object]]::new()
            foreach ($epIdx in $choice.EpIndices) {
                $extra = [System.Collections.Generic.List[string]]::new()
                $extra.AddRange([string[]]@('--yes-playlist', '-I', "$epIdx", '-f', $job.FormatSpec))
                Add-SelectedAudioMapping $extra $job
                if ($choice.WriteExtraSub) { $extra.AddRange([string[]]@('--write-subs', '--all-subs')) }
                if ($job.IsAudioOnly -and $choice.AudioMp3) { $extra.AddRange([string[]]@('-x', '--audio-format', 'mp3', '--audio-quality', '0')) }
                elseif ($job.IsAudioOnly -and $job.NeedsAudioExtract) { $extra.Add('-x') }
                if ($choice.UseSubfolder) { $extra.AddRange([string[]]@('-o', "%(playlist_title)s/P%(playlist_index)$pad - %(title)s [%(id)s].%(ext)s")) }
                $poolTasks.Add([PSCustomObject]@{
                    Label       = "P$epIdx ($($job.Label))"
                    ShortTag    = "P$epIdx"
                    FailKey     = "P$epIdx"
                    Site        = $site
                    Url         = $url
                    IsVideoOnly = [bool]$job.IsVideoOnly
                    ExtraArgs   = $extra.ToArray()
                })
            }
            $poolRes = Invoke-ParallelDownloadPool -tasks $poolTasks.ToArray() -state $state -maxWorkers 2 -stopOnError $false
            if ($poolRes.Canceled -or $script:CancelRequested) { return $null }
            return ($poolRes.FailedKeys.Count -eq 0)
        }
    }

    # ---- Auto-Prompt for Single Long Video (>= 30 min) Hard-Burn OR Multi-P Subtitle Burn Pipeline ----
    $singleSplitDecision = 'ask'
    $useBurnPipe = $false
    $burnPipe    = $null

    if ($isMultiEpSelected -and $burnSubs) {
        Write-Host "`n[多 P 压制加速] 检测到已选择 $($choice.EpIndices.Count) 个分 P 且启用字幕压制：" -ForegroundColor Yellow
        Write-Host "  - 边下边压流水线：下载下一集的同时，后台持续压制已完成的分 P" -ForegroundColor Gray
        Write-Host "  - 智能并行与长尾救援：双 NVENC 并发 2 路；若存在超长分 P（≥30 分钟）自动优化调度并在尾集切分双打" -ForegroundColor Gray
        $useBurnPipe = Read-YesNoPrompt '是否启用「多 P 边下边压 + 智能并行压制」？' $true
        if ($useBurnPipe) { $burnPipe = New-BurnPipeline -choice $choice -State $state }
    } elseif (-not $isMultiEpSelected -and $burnSubs -and $choice.HardBurn) {
        $estDur = if ($detailInfo.duration) { [double]$detailInfo.duration } else { 0.0 }
        if ($estDur -ge 1800 -and (Test-SupportsDualSegmentBurn $choice.EncoderObj)) {
            Write-Host "`n[超长视频加速] 检测到本视频时长 $(Format-Duration $estDur)（≥ 30 分钟），且当前显卡支持双 NVENC 硬件并行：" -ForegroundColor Yellow
            Write-Host "  下载完成后自动无损切分 2 段同时硬压字幕再无损拼接（同编码器零画质跳变，H.264 提速最高 1.9x / HEVC 提速约 1.3x）。" -ForegroundColor Gray
            $singleSplitDecision = if (Read-YesNoPrompt '是否启用「超长视频双路分段并行压制」？' $true) { 'yes' } else { 'no' }
        }
    }

    # Determine episode batches: per-episode when burning subtitles on multi-P, or single compact range otherwise
    $epBatches = if ($choice.IsMultiP -and $burnSubs) {
        @($choice.EpIndices | ForEach-Object {
            $eDur = 0.0
            if ($_ -ge 1 -and $_ -le $entries.Count -and $entries[$_ - 1].duration) { $eDur = [double]$entries[$_ - 1].duration }
            [PSCustomObject]@{ Spec = "$_"; Label = "P$_"; Duration = $eDur }
        })
    } elseif ($choice.IsMultiP) {
        $compact = Format-CompactIndexSpec $choice.EpIndices
        @([PSCustomObject]@{ Spec = $compact; Label = "分 P ($compact)"; Duration = 0.0 })
    } else {
        @([PSCustomObject]@{ Spec = ''; Label = '单 P'; Duration = 0.0 })
    }

    # LPT (Longest-Job-First) Smart Ordering for Multi-P Burn Pipeline when durations vary & a >= 30 min episode exists
    if ($useBurnPipe -and $epBatches.Count -gt 2) {
        $knownDurs = @($epBatches | Where-Object { $_.Duration -gt 0 } | ForEach-Object { $_.Duration })
        if ($knownDurs.Count -eq $epBatches.Count) {
            $maxD = ($knownDurs | Measure-Object -Maximum).Maximum
            $minD = ($knownDurs | Measure-Object -Minimum).Minimum
            if ($maxD -ge 1800 -and $minD -gt 0 -and ($maxD / $minD) -ge 2.0) {
                $epBatches = @($epBatches | Sort-Object Duration -Descending)
                Write-Host "[智能调度·长片优先] 检测到多 P 中含超长集（最长 $(Format-Duration $maxD)），已按时长从长到短优先调度（成片仍保留原 P 序号）！" -ForegroundColor DarkCyan
            }
        }
    }

    $videoJobsCount = @($jobs | Where-Object { -not $_.IsAudioOnly }).Count
    $totalBurnOps   = $epBatches.Count * $videoJobsCount
    $doneBurnOps    = 0

    $workDir = Join-Path $BaseDir ("_sub_work_{0}" -f $PID)
    try {
        foreach ($ep in $epBatches) {
            if ($script:CancelRequested) { break }
            if ($burnPipe) { [void](Poll-BurnPipeline $burnPipe) }
            $priSrt = $null; $secSrt = $null
            if ($burnSubs) {
                if (Test-Path -LiteralPath $workDir) { Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue }
                New-Item -ItemType Directory -Path $workDir -Force | Out-Null
                Write-Host "`n[$($ep.Label)] 正在下载所选字幕..." -ForegroundColor Cyan
                Write-Host "  主字幕 : $($choice.PrimarySub.DisplayText)" -ForegroundColor White
                $priSrt = Invoke-SubtitleTrackFetch $ctx $choice.PrimarySub $workDir 'sub1' $url $ep.Spec
                if ($choice.SecondarySub) {
                    Write-Host "  副字幕 : $($choice.SecondarySub.DisplayText)" -ForegroundColor White
                    $secSrt = Invoke-SubtitleTrackFetch $ctx $choice.SecondarySub $workDir 'sub2' $url $ep.Spec
                }
                if (-not $priSrt) {
                    Write-Host "[警告] $($ep.Label) 未获取到主字幕，将仅下载视频原片。" -ForegroundColor Yellow
                }
            }

            for ($j = 0; $j -lt $jobs.Count; $j++) {
                if ($script:CancelRequested) { break }
                $job = $jobs[$j]
                Write-Host "`n[$($ep.Label) | 任务 $($j + 1)/$($jobs.Count)] $($job.Label)  (按 Esc/Ctrl+C 可急停取消)" -ForegroundColor Cyan
                Write-Host "------------------------------------------------------------" -ForegroundColor DarkGray

                $dl = [System.Collections.Generic.List[string]]::new()
                $dl.AddRange($ctx.BaseArgs)
                if ($choice.IsMultiP) { $dl.AddRange([string[]]@('--yes-playlist', '-I', $ep.Spec)) }
                else                  { $dl.Add('--no-playlist') }

                $dl.AddRange([string[]]@('-f', $job.FormatSpec))
                Add-SelectedAudioMapping $dl $job
                if ($choice.WriteExtraSub -and $j -eq 0) { $dl.AddRange([string[]]@('--write-subs', '--all-subs')) }
                if ($job.IsAudioOnly -and $choice.AudioMp3) { $dl.AddRange([string[]]@('-x', '--audio-format', 'mp3', '--audio-quality', '0')) }
                elseif ($job.IsAudioOnly -and $job.NeedsAudioExtract) { $dl.Add('-x') }

                if ($choice.IsMultiP -and $choice.UseSubfolder) {
                    $tpl = if ($multiFmt) { "%(playlist_title)s/P%(playlist_index)$pad - %(title)s [%(id)s-%(format_id)s].%(ext)s" }
                           else           { "%(playlist_title)s/P%(playlist_index)$pad - %(title)s [%(id)s].%(ext)s" }
                    $dl.AddRange([string[]]@('-o', $tpl))
                } elseif ($multiFmt) {
                    $dl.AddRange([string[]]@('-o', '%(title)s [%(id)s-%(format_id)s].%(ext)s'))
                }

                $willBurn   = ($burnSubs -and -not $job.IsAudioOnly -and $priSrt)
                if (-not (Test-Path -LiteralPath $workDir)) { New-Item -ItemType Directory -Path $workDir -Force | Out-Null }
                $pathRecord = Join-Path $workDir "downloaded_path_$j.txt"
                if (Test-Path -LiteralPath $pathRecord) { Remove-Item -LiteralPath $pathRecord -Force -ErrorAction SilentlyContinue }
                if ($job.IsVideoOnly) { $dl.AddRange($VideoOnlyTitle) }
                $dl.AddRange([string[]]@('--print-to-file', 'after_move:[%(filepath|null)j,%(webpage_url|null)j]', $pathRecord))

                $dl.Add($url)
                $dlExit = Invoke-YtDlpWithProgress -ytArgs $dl.ToArray() -barLabel '下载'
                Write-Host "------------------------------------------------------------" -ForegroundColor DarkGray

                if ($dlExit -eq -99 -or $script:CancelRequested) { break }
                if ($dlExit -ne 0) {
                    $allOk = $false
                    if (-not $job.IsAudioOnly) { $doneBurnOps++ }
                    continue
                }
                if ($job.IsVideoOnly -and -not (Strip-AudioTracksFromRecord $pathRecord $url)) {
                    $allOk = $false
                    $doneBurnOps++
                    continue
                }
                if ($willBurn) {
                    $entriesDl = @(Read-DownloadedEntries $pathRecord $url)
                    $lastEnt   = if ($entriesDl.Count -gt 0) { $entriesDl[$entriesDl.Count - 1] } else { $null }
                    if ($lastEnt) {
                        $doneBurnOps++
                        $remAfter = [Math]::Max(0, $totalBurnOps - $doneBurnOps)
                        if ($burnPipe) {
                            Submit-BurnPipelineJob -pipe $burnPipe -videoPath $lastEnt.FilePath -priSrt $priSrt -secSrt $secSrt -itemLabel "$($ep.Label) · $($job.Label)" -failKey "$($ep.Label)" -remainingAfterThis $remAfter -SourceUrl $lastEnt.SourceUrl
                            if ($script:CancelRequested) { break }
                        } else {
                            if (-not (Invoke-BurnSubtitleOnVideo -videoPath $lastEnt.FilePath -priSrt $priSrt -secSrt $secSrt -choice $choice -workDir $workDir -SplitDecision $singleSplitDecision -SourceUrl $lastEnt.SourceUrl -State $state)) {
                                if ($script:CancelRequested) { break }
                                $allOk = $false
                            }
                        }
                    } else {
                        Write-Host "[警告] 未定位到已下载的视频文件，已跳过字幕压制。" -ForegroundColor Yellow
                        Write-UrlShortcutsFromRecord -recordFile $pathRecord -fallbackUrl $url -state $state
                    }
                } else {
                    Write-UrlShortcutsFromRecord -recordFile $pathRecord -fallbackUrl $url -state $state
                }
            }
            if ($script:CancelRequested) { break }
        }
        if ($burnPipe -and -not $script:CancelRequested) {
            Complete-BurnPipeline $burnPipe
            if ($burnPipe.FailedCount -gt 0) { $allOk = $false }
        }
    } finally {
        if ($burnPipe) { Stop-BurnPipeline -pipe $burnPipe -PreserveRaw:$script:CancelRequested }
        if (Test-Path -LiteralPath $workDir) { Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
    if ($script:CancelRequested) { return $null }
    return $allOk
}

function Invoke-Download([string]$url, $state) {
    Sync-BackgroundMaintenance -state $state -WaitMs 0
    $script:CancelRequested = $false
    $sessionStart = [DateTime]::Now
    $site = Detect-Site $url
    if (-not (Test-Path -LiteralPath $state.DownloadDir)) { New-Item -ItemType Directory -Path $state.DownloadDir -Force | Out-Null }

    $ctx = New-YtDlpContext -site $site -state $state -url $url
    $shouldPause = $false
    try {
        Write-Host ""
        Write-Host "目标站点 : $site" -ForegroundColor Green
        Write-Host "保存位置 : $($ctx.EffectiveDownloadDir)" -ForegroundColor Gray
        Write-Host "解析链接 : $url" -ForegroundColor White
        $authHint = if ($site -eq 'Bilibili' -and $script:BiliAccount) { " ($($script:BiliAccount.ShortTag))" } else { '' }
        Write-Host "凭据来源 : $($ctx.CookieLabel)$authHint" -ForegroundColor DarkGreen
        Write-Host "下载引擎 : $($ctx.Aria2Note)" -ForegroundColor $(if ($ctx.Aria2Active) { 'DarkCyan' } else { 'Gray' })
        Write-Host ""
        Write-Host "请选择下载模式（直接回车默认 [1]）：" -ForegroundColor Yellow
        Write-Host "  [1] 极速下载：最佳画质 MP4（自动合并音视频 + 封面/元数据）"
        Write-Host "  [2] 可视化下载工作台（一站式：选画质/编码 + 多P选集 + 单语/双语字幕压制）" -ForegroundColor Cyan
        Write-Host "  [3] 省空间：最高 1080P MP4"
        Write-Host "  [4] 仅提取音频：MP3 最高音质"
        Write-Host "  [5] 仅下载当前单 P / 单集（不下载合集/列表）"
        Write-Host "  [6] 仅下载纯视频（无音频，最高画质画面）"
        Write-Host "  [0] 取消返回"
        Write-Host ""

        $mode = (Read-Host "模式编号 [默认 1]").Trim()
        if ([string]::IsNullOrEmpty($mode)) { $mode = '1' }
        if ($mode -eq '0') { return }

        $result = $null
        if ($mode -eq '2') {
            $result = Invoke-StudioDownload -url $url -site $site -state $state -ctx $ctx
        } else {
            $recFile = Join-Path $BaseDir ("_dl_rec_{0}.txt" -f $PID)
            if (Test-Path -LiteralPath $recFile) { Remove-Item -LiteralPath $recFile -Force -ErrorAction SilentlyContinue }
            try {
                $dl = [System.Collections.Generic.List[string]]::new()
                $dl.AddRange($ctx.BaseArgs)
                if ($mode -in @('1','3','4','6') -and $url -match '(?i)youtube\.com/watch\?(?:[^#]*&)?v=[A-Za-z0-9_-]+' -and $url -match '(?i)[?&]list=RD') {
                    Write-Host "[提示] 检测到 YouTube 自动混音电台链接 (list=RD...)，已自动仅下载当前单视频（如需整张列表请选 [2] 可视化工作台）。" -ForegroundColor DarkCyan
                    $dl.Add('--no-playlist')
                }
                switch ($mode) {
                    '1' { }
                    '3' { $dl.AddRange([string[]]@('-f', 'bv*[height<=1080]+ba/b[height<=1080]/bv*+ba/b')) }
                    '4' { $dl.AddRange([string[]]@('-x', '--audio-format', 'mp3', '--audio-quality', '0')) }
                    '5' { $dl.Add('--no-playlist') }
                    '6' { $dl.AddRange($VideoOnlyTitle); $dl.AddRange([string[]]@('-f', 'bv*[acodec=none]/bv*')) }
                    default { Write-Host "无效选项，已取消。" -ForegroundColor Red; return }
                }
                $dl.AddRange([string[]]@('--print-to-file', 'after_move:[%(filepath|null)j,%(webpage_url|null)j]', $recFile, $url))
                Write-Host "`n开始下载（过程中随时按 Esc 或 Ctrl+C 可立即急停并取消）..." -ForegroundColor Cyan
                Write-Host "------------------------------------------------------------" -ForegroundColor DarkGray
                $dlExit = Invoke-YtDlpWithProgress -ytArgs $dl.ToArray() -barLabel '下载'
                Write-Host "------------------------------------------------------------" -ForegroundColor DarkGray
                $result = if ($dlExit -eq -99 -or $script:CancelRequested) { $null } else { ($dlExit -eq 0) }
                if ($result -eq $true) {
                    if ($mode -eq '6') { $result = Strip-AudioTracksFromRecord -recordFile $recFile -fallbackUrl $url }
                    Write-UrlShortcutsFromRecord -recordFile $recFile -fallbackUrl $url -state $state
                }
            } finally {
                if (Test-Path -LiteralPath $recFile) { Remove-Item -LiteralPath $recFile -Force -ErrorAction SilentlyContinue }
            }
        }

        if ($script:CancelRequested) {
            Clear-PartialDownloadFiles -dirs @($ctx.EffectiveDownloadDir) -sinceTime $sessionStart
            Write-Host "[已取消] 当前任务已急停取消，已安全返回主界面。" -ForegroundColor Yellow
        } elseif ($result -eq $true) {
            Write-Host "[完成] 已保存到: $($ctx.EffectiveDownloadDir)" -ForegroundColor Green
        } elseif ($result -eq $false) {
            Write-Host "[失败] 下载未成功完成。" -ForegroundColor Red
            Show-DownloadFailureHint $site $state
        }
        $shouldPause = $true
    } finally {
        Dispose-YtDlpContext $ctx
    }
    if ($shouldPause) {
        Write-Host ""
        Read-Host "按回车键继续"
    }
}

function Find-BestTrackByLangGroup($tracks, [string]$langGroup) {
    if (-not $tracks -or $tracks.Count -eq 0 -or [string]::IsNullOrEmpty($langGroup)) { return $null }
    $patterns = switch ($langGroup) {
        'zh-hans' { @('(?i)^(zh-hans|zh-cn|zh)$', '(?i)^zh-hans', '(?i)^ai-zh$', '(?i)^zh') }
        'zh-hant' { @('(?i)^(zh-hant|zh-tw|zh-hk)', '(?i)^zh') }
        'en'      { @('(?i)^(en|en-orig|en-us|en-gb)$', '(?i)^en', '(?i)^ai-en$') }
        'ja'      { @('(?i)^(ja|ja-jp)$', '(?i)^ja', '(?i)^ai-ja$') }
        'ko'      { @('(?i)^(ko|ko-kr)$', '(?i)^ko', '(?i)^ai-ko$') }
        default   { @() }
    }
    foreach ($pat in $patterns) {
        $hit = $tracks | Where-Object { $_.Code -match $pat } | Select-Object -First 1
        if ($hit) { return $hit }
    }
    return $null
}

# yt-dlp otherwise discards the selected audio when the video already has one.
function Add-SelectedAudioMapping($target, $selection) {
    if ($selection.ReplaceEmbeddedAudio) {
        $target.AddRange([string[]]@('--audio-multistreams', '--postprocessor-args', 'Merger+ffmpeg_o:-map -0:a?'))
    }
}

function Build-BatchFormatSpec([int]$resIdx, [int]$vCodecIdx, [int]$aCodecIdx) {
    # $resIdx: 0=不限, 1=4K(2160), 2=2K(1440), 3=1080P, 4=720P, 5=仅纯音频
    # $vCodecIdx: 0=最佳, 1=H.264, 2=H.265, 3=AV1, 4=VP9
    # $aCodecIdx: 0=最佳, 1=AAC/M4A, 2=Opus, 3=FLAC无损, 4=不要音频(纯视频)
    $aFilter = switch ($aCodecIdx) {
        1 { 'ba[acodec^=mp4a]/ba[ext=m4a]/ba' }
        2 { 'ba[acodec^=opus]/ba' }
        3 { 'ba[acodec^=flac]/ba[ext=flac]/ba' }
        4 { '' }
        default { 'ba' }
    }
    if ($resIdx -eq 5) {
        return $(if ($aFilter) { $aFilter } else { 'ba/b' })
    }

    $hCap = switch ($resIdx) {
        1 { '[height<=2160]' }
        2 { '[height<=1440]' }
        3 { '[height<=1080]' }
        4 { '[height<=720]' }
        default { '' }
    }
    $vCandidates = @(switch ($vCodecIdx) {
        1 { @("bv*$hCap[vcodec^=avc1]", "bv*$hCap[vcodec^=h264]", "bv*$hCap") }
        2 { @("bv*$hCap[vcodec^=hev1]", "bv*$hCap[vcodec^=hvc1]", "bv*$hCap[vcodec^=hevc]", "bv*$hCap") }
        3 { @("bv*$hCap[vcodec^=av01]", "bv*$hCap[vcodec^=av1]", "bv*$hCap") }
        4 { @("bv*$hCap[vcodec^=vp9]",  "bv*$hCap[vcodec^=vp09]", "bv*$hCap") }
        default { @("bv*$hCap") }
    })

    if ($aCodecIdx -eq 4) {
        $seenV = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        $uniqV = [System.Collections.Generic.List[string]]::new()
        foreach ($x in $vCandidates) {
            $noAud = "${x}[acodec=none]"
            if ($seenV.Add($noAud)) { $uniqV.Add($noAud) }
        }
        foreach ($x in (@($vCandidates) + @('bv*[acodec=none]', 'bv*'))) { if ($seenV.Add($x)) { $uniqV.Add($x) } }
        return ($uniqV -join '/')
    }

    $aPrimary = switch ($aCodecIdx) {
        1 { 'ba[acodec^=mp4a]' }
        2 { 'ba[acodec^=opus]' }
        3 { 'ba[acodec^=flac]' }
        default { 'ba' }
    }
    $seenF = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $parts = [System.Collections.Generic.List[string]]::new()
    foreach ($vc in $vCandidates) {
        if ($seenF.Add("$vc+$aPrimary")) { $parts.Add("$vc+$aPrimary") }
        if ($aPrimary -ne 'ba' -and $seenF.Add("$vc+ba")) { $parts.Add("$vc+ba") }
    }
    if ($hCap -and $seenF.Add("b$hCap")) { $parts.Add("b$hCap") }
    if ($seenF.Add('bv*+ba')) { $parts.Add('bv*+ba') }
    if ($seenF.Add('b'))      { $parts.Add('b') }
    return ($parts -join '/')
}

function Show-TrackPickerDialog($parsed, [string]$site, [string]$url) {
    Initialize-WinForms
    $form = New-StyledForm "选视频和音频 - $site" 1100 720 880 580

    $root = New-Object System.Windows.Forms.TableLayoutPanel
    $root.Dock = 'Fill'; $root.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 14), (Scale-Px 12), (Scale-Px 14), (Scale-Px 12))
    $root.ColumnCount = 1; $root.RowCount = 4
    [void]$root.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    [void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    [void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    $form.Controls.Add($root)

    # Top Title Banner
    $hdr = New-Object System.Windows.Forms.FlowLayoutPanel; $hdr.Dock = 'Fill'; $hdr.FlowDirection = 'TopDown'; $hdr.AutoSize = $true; $hdr.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, (Scale-Px 8))
    $lblT = New-Object System.Windows.Forms.Label; $lblT.AutoSize = $true; $lblT.MaximumSize = New-Object System.Drawing.Size(($form.ClientSize.Width - (Scale-Px 48)), 0)
    $lblT.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10.2, [System.Drawing.FontStyle]::Bold); $lblT.ForeColor = [System.Drawing.Color]::FromArgb(25, 35, 50)
    $meta = @(); if ($parsed.Uploader) { $meta += "作者: $($parsed.Uploader)" }; if ($parsed.Duration) { $meta += "时长: $($parsed.Duration)" }
    $lblT.Text = "$($parsed.Title)$(if ($meta.Count -gt 0) { "   ($($meta -join ' | '))" })"
    $lblU = New-Object System.Windows.Forms.Label; $lblU.AutoSize = $true; $lblU.ForeColor = [System.Drawing.Color]::FromArgb(95, 105, 120); $lblU.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.5); $lblU.Text = $url
    $hdr.Controls.AddRange(@($lblT, $lblU))
    $root.Controls.Add($hdr, 0, 0)

    # Center Video + Audio Split Panel
    $split = New-Object System.Windows.Forms.TableLayoutPanel
    $split.Dock = 'Fill'; $split.ColumnCount = 1; $split.RowCount = 2
    [void]$split.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$split.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 58)))
    [void]$split.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 42)))

    $grpV = New-Object System.Windows.Forms.GroupBox
    $grpV.Text = "视频 ($($parsed.Videos.Count))"
    $grpV.Dock = 'Fill'; $grpV.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 8), (Scale-Px 6), (Scale-Px 8), (Scale-Px 8)); $grpV.ForeColor = [System.Drawing.Color]::FromArgb(30, 60, 110)

    $gridV = New-StyledGrid @(
        @{ Name = 'Qual';  Header = '画质'; Weight = 32 },
        @{ Name = 'Codec'; Header = '编码'; Weight = 36 },
        @{ Name = 'Size';  Header = '大小'; Fit = $true; MinW = 86 },
        @{ Name = 'Rate';  Header = '码率'; Fit = $true; MinW = 68 },
        @{ Name = 'Fid';   Header = 'ID';   Fit = $true; MinW = 64 }
    )
    for ($i = 0; $i -lt $parsed.Videos.Count; $i++) {
        $v = $parsed.Videos[$i]
        $ri = $gridV.Rows.Add(($i -eq 0), $v.DisplayQuality, $v.CodecDesc, $v.SizeText, $v.BitrateText, $v.FormatId)
        $gridV.Rows[$ri].Tag = $v
        $gridV.Rows[$ri].Cells['Codec'].ToolTipText = "编码: $($v.CodecRaw) | 协议: $($v.Protocol) | 格式: $($v.Ext)"
    }
    $grpV.Controls.Add($gridV)

    $grpA = New-Object System.Windows.Forms.GroupBox
    $grpA.Text = "音频 ($($parsed.Audios.Count))"
    $grpA.Dock = 'Fill'; $grpA.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 8), (Scale-Px 6), (Scale-Px 8), (Scale-Px 8)); $grpA.ForeColor = [System.Drawing.Color]::FromArgb(30, 60, 110)

    $gridA = New-StyledGrid @(
        @{ Name = 'Desc'; Header = '音轨'; Weight = 60 },
        @{ Name = 'Ext';  Header = '格式'; Fit = $true; MinW = 58 },
        @{ Name = 'Size'; Header = '大小'; Fit = $true; MinW = 86 },
        @{ Name = 'Rate'; Header = '码率'; Fit = $true; MinW = 68 },
        @{ Name = 'Fid';  Header = 'ID';   Fit = $true; MinW = 64 }
    )
    for ($i = 0; $i -lt $parsed.Audios.Count; $i++) {
        $a = $parsed.Audios[$i]
        $tagA = if ($i -eq 0) { "[最高] $($a.CodecDesc)" } else { $a.CodecDesc }
        $ri = $gridA.Rows.Add(($i -eq 0), $tagA, $a.Ext, $a.SizeText, $a.BitrateText, $a.FormatId)
        $gridA.Rows[$ri].Tag = $a
        $gridA.Rows[$ri].Cells['Desc'].ToolTipText = "编码: $($a.CodecRaw) | 协议: $($a.Protocol)"
    }
    $grpA.Controls.Add($gridA)

    $split.Controls.Add($grpV, 0, 0); $split.Controls.Add($grpA, 0, 1)
    $root.Controls.Add($split, 0, 1)

    # Quick Buttons Bar
    $bPad = New-Object System.Windows.Forms.Padding((Scale-Px 8), (Scale-Px 3), (Scale-Px 8), (Scale-Px 3))
    $qBar = New-Object System.Windows.Forms.FlowLayoutPanel; $qBar.Dock = 'Fill'; $qBar.AutoSize = $true; $qBar.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 6), 0, (Scale-Px 4))
    $btnBestH264 = New-Object System.Windows.Forms.Button; $btnBestH264.Text = '最佳 H.264'; $btnBestH264.AutoSize = $true; $btnBestH264.Padding = $bPad
    $btnBestH265 = New-Object System.Windows.Forms.Button; $btnBestH265.Text = '最佳 H.265/AV1'; $btnBestH265.AutoSize = $true; $btnBestH265.Padding = $bPad
    $btnOnlyVid  = New-Object System.Windows.Forms.Button; $btnOnlyVid.Text  = '只要画面'; $btnOnlyVid.AutoSize = $true; $btnOnlyVid.Padding = $bPad
    $btnOnlyAud  = New-Object System.Windows.Forms.Button; $btnOnlyAud.Text  = '只要声音'; $btnOnlyAud.AutoSize = $true; $btnOnlyAud.Padding = $bPad
    $chkMp3      = New-Object System.Windows.Forms.CheckBox; $chkMp3.Text = '转 MP3'; $chkMp3.AutoSize = $true; $chkMp3.Margin = New-Object System.Windows.Forms.Padding((Scale-Px 10), (Scale-Px 6), 0, 0)
    $qBar.Controls.AddRange(@($btnBestH264, $btnBestH265, $btnOnlyVid, $btnOnlyAud, $chkMp3))
    $root.Controls.Add($qBar, 0, 2)

    # Bottom Bar
    $bot = New-Object System.Windows.Forms.TableLayoutPanel; $bot.Dock = 'Fill'; $bot.AutoSize = $true; $bot.ColumnCount = 2; $bot.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 6), 0, 0)
    [void]$bot.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$bot.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
    $lblPick = New-Object System.Windows.Forms.Label; $lblPick.Dock = 'Fill'; $lblPick.TextAlign = 'MiddleLeft'; $lblPick.ForeColor = [System.Drawing.Color]::FromArgb(30, 60, 110); $lblPick.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.2, [System.Drawing.FontStyle]::Bold)
    $rBtns = New-Object System.Windows.Forms.FlowLayoutPanel; $rBtns.Dock = 'Fill'; $rBtns.FlowDirection = 'RightToLeft'; $rBtns.WrapContents = $false; $rBtns.AutoSize = $true
    $btnCan = New-Object System.Windows.Forms.Button; $btnCan.Text = '取消'; $btnCan.Size = New-Object System.Drawing.Size((Scale-Px 88), (Scale-Px 38)); $btnCan.DialogResult = 'Cancel'
    $btnApp = New-Object System.Windows.Forms.Button; $btnApp.Text = '确定'; $btnApp.Size = New-Object System.Drawing.Size((Scale-Px 140), (Scale-Px 38))
    $btnApp.BackColor = [System.Drawing.Color]::FromArgb(25, 118, 210); $btnApp.ForeColor = [System.Drawing.Color]::White; $btnApp.FlatStyle = 'Flat'; $btnApp.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5, [System.Drawing.FontStyle]::Bold)
    $rBtns.Controls.AddRange(@($btnCan, $btnApp))
    $bot.Controls.Add($lblPick, 0, 0); $bot.Controls.Add($rBtns, 1, 0)
    $root.Controls.Add($bot, 0, 3)

    # Enforce single selection per grid (click row toggles itself and unchecks others)
    $syncPick = {
        $selV = $null; $selA = $null
        foreach ($r in $gridV.Rows) {
            if ([bool]$r.Cells[0].Value) { $selV = $r.Tag; $r.DefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(232, 245, 233) }
            else { $r.DefaultCellStyle.BackColor = [System.Drawing.Color]::Empty }
        }
        foreach ($r in $gridA.Rows) {
            if ([bool]$r.Cells[0].Value) { $selA = $r.Tag; $r.DefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(232, 245, 233) }
            else { $r.DefaultCellStyle.BackColor = [System.Drawing.Color]::Empty }
        }
        $chkMp3.Enabled = ($null -eq $selV -and $null -ne $selA)
        if ($selV -and $selA -and -not $selV.HasAudio) {
            $lblPick.Text = "已选: $($selV.DisplayQuality) [$($selV.CodecShort)] + $($selA.CodecShort)  (ID: $($selV.FormatId)+$($selA.FormatId))"
        } elseif ($selV) {
            $lblPick.Text = "已选: $($selV.DisplayQuality) [$($selV.CodecShort)]$(if (-not $selV.HasAudio) { ' [无音轨]' })  (ID: $($selV.FormatId))"
        } elseif ($selA) {
            $lblPick.Text = "已选纯音频: $($selA.CodecShort) ($($selA.BitrateText))$(if ($chkMp3.Checked) { ' -> MP3' })  (ID: $($selA.FormatId))"
        } else {
            $lblPick.Text = '请至少勾选 1 条视频源或音频源'
        }
        $btnApp.Enabled = ($null -ne $selV -or $null -ne $selA)
    }.GetNewClosure()

    $bindSingleSelect = {
        param($g)
        $g.Add_CellClick({
            param($s, $e)
            if ($e.RowIndex -lt 0) { return }
            $target = $s.Rows[$e.RowIndex]
            $newVal = if ($e.ColumnIndex -eq 0) { [bool]$target.Cells[0].Value } else { -not ([bool]$target.Cells[0].Value) }
            foreach ($r in $s.Rows) { $r.Cells[0].Value = $false }
            $target.Cells[0].Value = $newVal
            $s.EndEdit() | Out-Null
            & $syncPick
        }.GetNewClosure())
        $g.Add_CurrentCellDirtyStateChanged({
            param($s, $e)
            if ($s.IsCurrentCellDirty) {
                $idx = $s.CurrentCell.RowIndex
                $s.CommitEdit([System.Windows.Forms.DataGridViewDataErrorContexts]::Commit) | Out-Null
                $v = [bool]$s.Rows[$idx].Cells[0].Value
                if ($v) {
                    for ($k = 0; $k -lt $s.Rows.Count; $k++) { if ($k -ne $idx) { $s.Rows[$k].Cells[0].Value = $false } }
                }
                & $syncPick
            }
        }.GetNewClosure())
    }
    & $bindSingleSelect $gridV
    & $bindSingleSelect $gridA

    $btnBestH264.Add_Click({
        $hit = $false
        foreach ($r in $gridV.Rows) { $m = (-not $hit -and $r.Tag.CodecFamily -eq 'H264'); $r.Cells[0].Value = $m; if ($m) { $hit = $true } }
        if (-not $hit -and $gridV.Rows.Count -gt 0) { $gridV.Rows[0].Cells[0].Value = $true }
        for ($i = 0; $i -lt $gridA.Rows.Count; $i++) { $gridA.Rows[$i].Cells[0].Value = ($i -eq 0) }
        & $syncPick
    })
    $btnBestH265.Add_Click({
        $hit = $false
        foreach ($r in $gridV.Rows) { $m = (-not $hit -and $r.Tag.CodecFamily -in @('H265', 'AV1')); $r.Cells[0].Value = $m; if ($m) { $hit = $true } }
        if (-not $hit -and $gridV.Rows.Count -gt 0) { $gridV.Rows[0].Cells[0].Value = $true }
        for ($i = 0; $i -lt $gridA.Rows.Count; $i++) { $gridA.Rows[$i].Cells[0].Value = ($i -eq 0) }
        & $syncPick
    })
    $btnOnlyVid.Add_Click({
        $anyV = $false
        foreach ($r in $gridV.Rows) { if ([bool]$r.Cells[0].Value) { $anyV = $true; break } }
        if (-not $anyV -and $gridV.Rows.Count -gt 0) { $gridV.Rows[0].Cells[0].Value = $true }
        foreach ($r in $gridA.Rows) { $r.Cells[0].Value = $false }
        & $syncPick
    })
    $btnOnlyAud.Add_Click({
        foreach ($r in $gridV.Rows) { $r.Cells[0].Value = $false }
        for ($i = 0; $i -lt $gridA.Rows.Count; $i++) { $gridA.Rows[$i].Cells[0].Value = ($i -eq 0) }
        & $syncPick
    })
    $chkMp3.Add_CheckedChanged($syncPick)
    $btnApp.Add_Click({ $form.DialogResult = 'OK'; $form.Close() })

    & $syncPick
    if ($form.ShowDialog() -ne 'OK') { $form.Dispose(); return $null }

    $vPick = ($gridV.Rows | Where-Object { [bool]$_.Cells[0].Value } | Select-Object -First 1)
    $aPick = ($gridA.Rows | Where-Object { [bool]$_.Cells[0].Value } | Select-Object -First 1)
    $vObj  = if ($vPick) { $vPick.Tag } else { $null }
    $aObj  = if ($aPick) { $aPick.Tag } else { $null }

    $spec = ''
    $sum  = ''
    $isAudOnly = $false
    $isVidOnly = $false
    if ($vObj -and $aObj -and $aObj.CodecRaw -ne 'embedded') {
        $spec = "$($vObj.FormatId)+$($aObj.FormatId)"
        $sum  = "[手动] $($vObj.DisplayQuality) [$($vObj.CodecShort)] + $($aObj.CodecShort) ($spec)"
    } elseif ($vObj) {
        $spec = $vObj.FormatId
        $isVidOnly = ($null -eq $aObj -or ($aObj.CodecRaw -eq 'embedded' -and -not $vObj.HasAudio))
        $sum  = "[手动$(if ($isVidOnly) { '纯视频' })] $($vObj.DisplayQuality) [$($vObj.CodecShort)] ($spec)"
    } elseif ($aObj) {
        $spec = $aObj.FormatId
        $isAudOnly = $true
        $sum  = "[手动纯音] $($aObj.CodecShort) ($($aObj.BitrateText))$(if ($chkMp3.Checked) { ' -> MP3' }) ($spec)"
    }
    $out = [PSCustomObject]@{
        FormatSpec        = $spec
        ReplaceEmbeddedAudio = ($vObj -and $vObj.HasAudio -and $aObj -and $aObj.CodecRaw -ne 'embedded')
        Summary           = $sum
        IsAudioOnly       = $isAudOnly
        IsVideoOnly       = $isVidOnly
        AudioMp3          = ($isAudOnly -and $chkMp3.Checked)
        NeedsAudioExtract = ($isAudOnly -and $aObj -and $aObj.CodecRaw -eq 'embedded')
    }
    $form.Dispose()
    return $out
}

function Show-BatchStudioGui([string[]]$urls, $state) {
    Initialize-WinForms
    $encoders = @(Get-AvailableEncoders)
    $total    = $urls.Count

    $form = New-StyledForm "批量下载 ($total 个链接)" 1180 820 960 680

    $root = New-Object System.Windows.Forms.TableLayoutPanel
    $root.Dock = 'Fill'; $root.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 14), (Scale-Px 12), (Scale-Px 14), (Scale-Px 12))
    $root.ColumnCount = 1; $root.RowCount = 3
    [void]$root.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    [void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    $form.Controls.Add($root)

    # Header
    $hdr = New-Object System.Windows.Forms.FlowLayoutPanel
    $hdr.Dock = 'Fill'; $hdr.FlowDirection = 'TopDown'; $hdr.AutoSize = $true; $hdr.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, (Scale-Px 8))
    $lblTitle = New-Object System.Windows.Forms.Label; $lblTitle.AutoSize = $true
    $lblTitle.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10.5, [System.Drawing.FontStyle]::Bold)
    $lblTitle.ForeColor = [System.Drawing.Color]::FromArgb(25, 35, 50)
    $lblTitle.Text = "批量下载 · 共 $total 个链接"
    $lblSubHdr = New-Object System.Windows.Forms.Label; $lblSubHdr.AutoSize = $true; $lblSubHdr.ForeColor = [System.Drawing.Color]::FromArgb(30, 120, 60)
    $lblSubHdr.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.8)
    $lblSubHdr.Text = "保存到：$($state.DownloadDir)   |   B站：$(if ($script:BiliAccount) { $script:BiliAccount.ShortTag } else { '未核验' })"
    $hdr.Controls.AddRange(@($lblTitle, $lblSubHdr))
    $root.Controls.Add($hdr, 0, 0)

    # 3-Tab Studio
    $tabs = New-Object System.Windows.Forms.TabControl
    $tabs.Dock = 'Fill'; $tabs.Padding = New-Object System.Drawing.Point((Scale-Px 14), (Scale-Px 6))
    $tabs.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5)

    $tabUrls = New-Object System.Windows.Forms.TabPage; $tabUrls.Text = "1. 链接列表 ($total)"; $tabUrls.BackColor = [System.Drawing.Color]::FromArgb(248, 249, 251)
    $tabQual = New-Object System.Windows.Forms.TabPage; $tabQual.Text = "2. 画质规则";           $tabQual.BackColor = [System.Drawing.Color]::FromArgb(248, 249, 251); $tabQual.AutoScroll = $true
    $tabSub  = New-Object System.Windows.Forms.TabPage; $tabSub.Text  = "3. 字幕";               $tabSub.BackColor  = [System.Drawing.Color]::FromArgb(248, 249, 251); $tabSub.AutoScroll  = $true
    [void]$tabs.TabPages.AddRange(@($tabUrls, $tabQual, $tabSub))
    $root.Controls.Add($tabs, 0, 1)

    $bPad = New-Object System.Windows.Forms.Padding((Scale-Px 8), (Scale-Px 3), (Scale-Px 8), (Scale-Px 3))

    # ================= TAB 1: 链接列表 =================
    $uLayout = New-Object System.Windows.Forms.TableLayoutPanel
    $uLayout.Dock = 'Fill'; $uLayout.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 10), (Scale-Px 8), (Scale-Px 10), (Scale-Px 8))
    $uLayout.ColumnCount = 1; $uLayout.RowCount = 3
    [void]$uLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$uLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    [void]$uLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$uLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    $tabUrls.Controls.Add($uLayout)

    $uBar = New-Object System.Windows.Forms.FlowLayoutPanel; $uBar.Dock = 'Fill'; $uBar.AutoSize = $true; $uBar.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, (Scale-Px 6))
    $btnUAll  = New-Object System.Windows.Forms.Button; $btnUAll.Text = '全选'; $btnUAll.AutoSize = $true; $btnUAll.Padding = $bPad
    $btnUNone = New-Object System.Windows.Forms.Button; $btnUNone.Text = '全不选'; $btnUNone.AutoSize = $true; $btnUNone.Padding = $bPad
    $btnUInv  = New-Object System.Windows.Forms.Button; $btnUInv.Text = '反选'; $btnUInv.AutoSize = $true; $btnUInv.Padding = $bPad
    $btnPickTrack = New-Object System.Windows.Forms.Button; $btnPickTrack.Text = '单独选轨...'; $btnPickTrack.AutoSize = $true; $btnPickTrack.Padding = $bPad
    $btnPickTrack.BackColor = [System.Drawing.Color]::FromArgb(230, 242, 255); $btnPickTrack.ForeColor = [System.Drawing.Color]::FromArgb(15, 75, 160); $btnPickTrack.FlatStyle = 'Flat'
    $btnResetTrack = New-Object System.Windows.Forms.Button; $btnResetTrack.Text = '恢复默认'; $btnResetTrack.AutoSize = $true; $btnResetTrack.Padding = $bPad
    $btnProbeTitles = New-Object System.Windows.Forms.Button; $btnProbeTitles.Text = '获取标题'; $btnProbeTitles.AutoSize = $true; $btnProbeTitles.Padding = $bPad
    $uBar.Controls.AddRange(@($btnUAll, $btnUNone, $btnUInv, $btnPickTrack, $btnResetTrack, $btnProbeTitles))
    $uLayout.Controls.Add($uBar, 0, 0)

    $gridUrls = New-StyledGrid @(
        @{ Name = 'Idx';   Header = '#';    Fit = $true; MinW = 54 },
        @{ Name = 'Site';  Header = '平台'; Fit = $true; MinW = 78 },
        @{ Name = 'Url';   Header = '链接'; Weight = 42 },
        @{ Name = 'Title'; Header = '标题'; Weight = 28 },
        @{ Name = 'Track'; Header = '轨道'; Weight = 30 }
    )
    for ($i = 0; $i -lt $total; $i++) {
        $u = $urls[$i]
        $s = Detect-Site $u
        $ri = $gridUrls.Rows.Add($true, "#$($i + 1)", $s, $u, '未获取', '默认规则（双击可单选）')
        $gridUrls.Rows[$ri].Tag = [PSCustomObject]@{ Url = $u; Site = $s; Parsed = $null; CustomTrack = $null }
    }
    $uLayout.Controls.Add($gridUrls, 0, 1)

    $uOpt = New-Object System.Windows.Forms.FlowLayoutPanel; $uOpt.Dock = 'Fill'; $uOpt.AutoSize = $true; $uOpt.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 6), 0, 0)
    $chkNoPlaylist = New-Object System.Windows.Forms.CheckBox; $chkNoPlaylist.Text = '多P链接只下当前集'; $chkNoPlaylist.AutoSize = $true; $chkNoPlaylist.Checked = $true
    $uOpt.Controls.Add($chkNoPlaylist)
    $uLayout.Controls.Add($uOpt, 0, 2)

    # ================= TAB 2: 画质规则 =================
    $qLayout = New-Object System.Windows.Forms.TableLayoutPanel
    $qLayout.Dock = 'Top'; $qLayout.AutoSize = $true; $qLayout.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 16), (Scale-Px 12), (Scale-Px 16), (Scale-Px 12))
    $qLayout.ColumnCount = 1; $qLayout.RowCount = 3
    [void]$qLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    for ($i = 0; $i -lt 3; $i++) { [void]$qLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize))) }
    $tabQual.Controls.Add($qLayout)

    $qQuick = New-Object System.Windows.Forms.FlowLayoutPanel; $qQuick.Dock = 'Fill'; $qQuick.AutoSize = $true; $qQuick.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, (Scale-Px 10))
    $lblQQ = New-Object System.Windows.Forms.Label; $lblQQ.Text = '快捷:'; $lblQQ.AutoSize = $true; $lblQQ.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 6), (Scale-Px 8), 0)
    $btnPreBest  = New-Object System.Windows.Forms.Button; $btnPreBest.Text  = '最高 MP4'; $btnPreBest.AutoSize = $true; $btnPreBest.Padding = $bPad
    $btnPreH264  = New-Object System.Windows.Forms.Button; $btnPreH264.Text  = 'H.264 + AAC'; $btnPreH264.AutoSize = $true; $btnPreH264.Padding = $bPad
    $btnPreH265  = New-Object System.Windows.Forms.Button; $btnPreH265.Text  = 'H.265'; $btnPreH265.AutoSize = $true; $btnPreH265.Padding = $bPad
    $btnPre1080  = New-Object System.Windows.Forms.Button; $btnPre1080.Text  = '最高 1080P'; $btnPre1080.AutoSize = $true; $btnPre1080.Padding = $bPad
    $btnPreVid   = New-Object System.Windows.Forms.Button; $btnPreVid.Text   = '只要画面'; $btnPreVid.AutoSize = $true; $btnPreVid.Padding = $bPad
    $btnPreAudio = New-Object System.Windows.Forms.Button; $btnPreAudio.Text = '只要声音 MP3'; $btnPreAudio.AutoSize = $true; $btnPreAudio.Padding = $bPad
    $qQuick.Controls.AddRange(@($lblQQ, $btnPreBest, $btnPreH264, $btnPreH265, $btnPre1080, $btnPreVid, $btnPreAudio))
    $qLayout.Controls.Add($qQuick, 0, 0)

    $grpQual = New-Object System.Windows.Forms.GroupBox
    $grpQual.Text = '统一规则'
    $grpQual.Dock = 'Fill'; $grpQual.AutoSize = $true; $grpQual.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 14), (Scale-Px 10), (Scale-Px 14), (Scale-Px 12))
    $grpQual.ForeColor = [System.Drawing.Color]::FromArgb(30, 60, 110)

    $qTbl = New-Object System.Windows.Forms.TableLayoutPanel
    $qTbl.Dock = 'Fill'; $qTbl.AutoSize = $true; $qTbl.ColumnCount = 2; $qTbl.RowCount = 6
    [void]$qTbl.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
    [void]$qTbl.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    for ($i = 0; $i -lt 6; $i++) { [void]$qTbl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize))) }

    function Add-BatchQualRow($rowIdx, [string]$lblText, $ctrl) {
        $l = New-Object System.Windows.Forms.Label; $l.Text = $lblText; $l.AutoSize = $true; $l.Anchor = 'Left'
        $l.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 8), (Scale-Px 14), (Scale-Px 8)); $l.ForeColor = [System.Drawing.Color]::FromArgb(35, 45, 60)
        $ctrl.Dock = 'Fill'; $ctrl.Margin = New-Object System.Windows.Forms.Padding((Scale-Px 4), (Scale-Px 5), (Scale-Px 4), (Scale-Px 5))
        $qTbl.Controls.Add($l, 0, $rowIdx); $qTbl.Controls.Add($ctrl, 1, $rowIdx)
    }

    $cmbRes = New-Object System.Windows.Forms.ComboBox; $cmbRes.DropDownStyle = 'DropDownList'
    $cmbRes.Items.AddRange(@('不限最高', '最高 4K', '最高 2K', '最高 1080P', '最高 720P', '不要画面（只要声音）'))
    $cmbRes.SelectedIndex = 0

    $cmbVCodec = New-Object System.Windows.Forms.ComboBox; $cmbVCodec.DropDownStyle = 'DropDownList'
    $cmbVCodec.Items.AddRange(@('自动', '优先 H.264', '优先 H.265', '优先 AV1', '优先 VP9'))
    $cmbVCodec.SelectedIndex = 0

    $cmbACodec = New-Object System.Windows.Forms.ComboBox; $cmbACodec.DropDownStyle = 'DropDownList'
    $cmbACodec.Items.AddRange(@('自动最高', '优先 AAC', '优先 Opus', '优先 FLAC', '不要声音（只要画面）'))
    $cmbACodec.SelectedIndex = 0

    $cmbContainer = New-Object System.Windows.Forms.ComboBox; $cmbContainer.DropDownStyle = 'DropDownList'
    $cmbContainer.Items.AddRange(@('MP4', 'MKV', '原格式'))
    $cmbContainer.SelectedIndex = 0

    $chkCustomFmt = New-Object System.Windows.Forms.CheckBox; $chkCustomFmt.Text = '手写 yt-dlp -f 规则'; $chkCustomFmt.AutoSize = $true; $chkCustomFmt.ForeColor = [System.Drawing.Color]::FromArgb(35, 45, 60)
    $txtCustomFmt = New-Object System.Windows.Forms.TextBox; $txtCustomFmt.Font = New-Object System.Drawing.Font('Consolas', 9.5); $txtCustomFmt.ReadOnly = $true

    Add-BatchQualRow 0 '分辨率上限:' $cmbRes
    Add-BatchQualRow 1 '视频编码:'   $cmbVCodec
    Add-BatchQualRow 2 '音频编码:'   $cmbACodec
    Add-BatchQualRow 3 '输出格式:'   $cmbContainer
    Add-BatchQualRow 4 '自定义:'     $chkCustomFmt
    Add-BatchQualRow 5 '-f 规则:'    $txtCustomFmt
    $grpQual.Controls.Add($qTbl)
    $qLayout.Controls.Add($grpQual, 0, 1)

    $qOpt = New-Object System.Windows.Forms.FlowLayoutPanel; $qOpt.Dock = 'Fill'; $qOpt.FlowDirection = 'TopDown'; $qOpt.AutoSize = $true; $qOpt.Margin = New-Object System.Windows.Forms.Padding((Scale-Px 4), (Scale-Px 10), 0, 0)
    $chkBatchMp3   = New-Object System.Windows.Forms.CheckBox; $chkBatchMp3.Text   = '只要声音时转 MP3'; $chkBatchMp3.AutoSize = $true; $chkBatchMp3.Checked = $true; $chkBatchMp3.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 3), 0, (Scale-Px 5))
    $chkSkipErr    = New-Object System.Windows.Forms.CheckBox; $chkSkipErr.Text    = '出错跳过继续'; $chkSkipErr.AutoSize = $true; $chkSkipErr.Checked = $true; $chkSkipErr.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 3), 0, (Scale-Px 5))
    $chkSiteFolder = New-Object System.Windows.Forms.CheckBox; $chkSiteFolder.Text = '按平台建文件夹'; $chkSiteFolder.AutoSize = $true; $chkSiteFolder.Checked = [bool]$state.SiteSubfolder; $chkSiteFolder.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 3), 0, (Scale-Px 5))
    $qOpt.Controls.AddRange(@($chkBatchMp3, $chkSkipErr, $chkSiteFolder))
    $qLayout.Controls.Add($qOpt, 0, 2)

    # ================= TAB 3: 字幕 =================
    $sLayout = New-Object System.Windows.Forms.TableLayoutPanel
    $sLayout.Dock = 'Top'; $sLayout.AutoSize = $true; $sLayout.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 16), (Scale-Px 14), (Scale-Px 16), (Scale-Px 14))
    $sLayout.ColumnCount = 1; $sLayout.RowCount = 4
    [void]$sLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    for ($i = 0; $i -lt 4; $i++) { [void]$sLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize))) }
    $tabSub.Controls.Add($sLayout)

    $chkSubEnable = New-Object System.Windows.Forms.CheckBox; $chkSubEnable.AutoSize = $true
    $chkSubEnable.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10, [System.Drawing.FontStyle]::Bold)
    $chkSubEnable.ForeColor = [System.Drawing.Color]::FromArgb(20, 95, 180)
    $chkSubEnable.Text = '批量加字幕'
    $chkSubEnable.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, (Scale-Px 10))
    $sLayout.Controls.Add($chkSubEnable, 0, 0)

    $sQuick = New-Object System.Windows.Forms.FlowLayoutPanel; $sQuick.Dock = 'Fill'; $sQuick.AutoSize = $true; $sQuick.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, (Scale-Px 12))
    $lblSQ = New-Object System.Windows.Forms.Label; $lblSQ.Text = '快捷:'; $lblSQ.AutoSize = $true; $lblSQ.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 6), (Scale-Px 8), 0)
    $btnBZhEn   = New-Object System.Windows.Forms.Button; $btnBZhEn.Text = '中英双语'; $btnBZhEn.AutoSize = $true; $btnBZhEn.Padding = $bPad
    $btnBZhJa   = New-Object System.Windows.Forms.Button; $btnBZhJa.Text = '中日双语'; $btnBZhJa.AutoSize = $true; $btnBZhJa.Padding = $bPad
    $btnBZhOnly = New-Object System.Windows.Forms.Button; $btnBZhOnly.Text = '只加中文'; $btnBZhOnly.AutoSize = $true; $btnBZhOnly.Padding = $bPad
    $btnBSubOff = New-Object System.Windows.Forms.Button; $btnBSubOff.Text = '关闭'; $btnBSubOff.AutoSize = $true; $btnBSubOff.Padding = $bPad
    $sQuick.Controls.AddRange(@($lblSQ, $btnBZhEn, $btnBZhJa, $btnBZhOnly, $btnBSubOff))
    $sLayout.Controls.Add($sQuick, 0, 1)

    $grpBSub = New-Object System.Windows.Forms.GroupBox
    $grpBSub.Text = '字幕设置'
    $grpBSub.Dock = 'Fill'; $grpBSub.AutoSize = $true; $grpBSub.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 14), (Scale-Px 10), (Scale-Px 14), (Scale-Px 12))
    $grpBSub.ForeColor = [System.Drawing.Color]::FromArgb(30, 60, 110)

    $bSubTbl = New-Object System.Windows.Forms.TableLayoutPanel
    $bSubTbl.Dock = 'Fill'; $bSubTbl.AutoSize = $true; $bSubTbl.ColumnCount = 2; $bSubTbl.RowCount = 6
    [void]$bSubTbl.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
    [void]$bSubTbl.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    for ($i = 0; $i -lt 6; $i++) { [void]$bSubTbl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize))) }

    function Add-BatchSubRow($rowIdx, [string]$lblText, $ctrl) {
        $l = New-Object System.Windows.Forms.Label; $l.Text = $lblText; $l.AutoSize = $true; $l.Anchor = 'Left'
        $l.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 8), (Scale-Px 14), (Scale-Px 8)); $l.ForeColor = [System.Drawing.Color]::FromArgb(35, 45, 60)
        $ctrl.Dock = 'Fill'; $ctrl.Margin = New-Object System.Windows.Forms.Padding((Scale-Px 4), (Scale-Px 6), (Scale-Px 4), (Scale-Px 6))
        $bSubTbl.Controls.Add($l, 0, $rowIdx); $bSubTbl.Controls.Add($ctrl, 1, $rowIdx)
    }

    $langCodes  = @('zh-hans', 'en', 'ja', 'ko', 'zh-hant')
    $langLabels = @('简体中文', '英语', '日语', '韩语', '繁体中文')

    $cmbBPri = New-Object System.Windows.Forms.ComboBox; $cmbBPri.DropDownStyle = 'DropDownList'; $cmbBPri.Items.AddRange($langLabels); $cmbBPri.SelectedIndex = 0
    $cmbBSec = New-Object System.Windows.Forms.ComboBox; $cmbBSec.DropDownStyle = 'DropDownList'; [void]$cmbBSec.Items.Add('不加副字幕'); $cmbBSec.Items.AddRange($langLabels); $cmbBSec.SelectedIndex = 0

    $cmbBBurn = New-Object System.Windows.Forms.ComboBox; $cmbBBurn.DropDownStyle = 'DropDownList'
    $cmbBBurn.Items.AddRange(@('压进画面 MP4（直接显示）', '封装进 MKV（可开关）'))
    $cmbBBurn.SelectedIndex = 0

    $cmbBFont = New-Object System.Windows.Forms.ComboBox; $cmbBFont.DropDownStyle = 'DropDownList'; $cmbBFont.Items.AddRange(@('小', '标准', '大')); $cmbBFont.SelectedIndex = 1
    $cmbBCrf  = New-Object System.Windows.Forms.ComboBox; $cmbBCrf.DropDownStyle  = 'DropDownList'; $cmbBCrf.Items.AddRange(@('均衡', '高画质', '省空间')); $cmbBCrf.SelectedIndex = 0

    $cmbBHw = New-Object System.Windows.Forms.ComboBox; $cmbBHw.DropDownStyle = 'DropDownList'
    $defEncIdx = 0
    for ($i = 0; $i -lt $encoders.Count; $i++) {
        [void]$cmbBHw.Items.Add($encoders[$i].Label)
        if ($state -and $state.PreferredEncoder -and $encoders[$i].Id -eq $state.PreferredEncoder) { $defEncIdx = $i }
    }
    $cmbBHw.SelectedIndex = $defEncIdx

    Add-BatchSubRow 0 '主字幕:' $cmbBPri
    Add-BatchSubRow 1 '副字幕:' $cmbBSec
    Add-BatchSubRow 2 '方式:'   $cmbBBurn
    Add-BatchSubRow 3 '字号:'   $cmbBFont
    Add-BatchSubRow 4 '画质:'   $cmbBCrf
    Add-BatchSubRow 5 '编码器:' $cmbBHw
    $grpBSub.Controls.Add($bSubTbl)
    $sLayout.Controls.Add($grpBSub, 0, 2)

    $bChkPanel = New-Object System.Windows.Forms.FlowLayoutPanel; $bChkPanel.Dock = 'Fill'; $bChkPanel.AutoSize = $true; $bChkPanel.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 10), 0, (Scale-Px 6))
    $chkBDelRaw   = New-Object System.Windows.Forms.CheckBox; $chkBDelRaw.Text = '压完删原片'; $chkBDelRaw.AutoSize = $true; $chkBDelRaw.Checked = $true; $chkBDelRaw.Margin = New-Object System.Windows.Forms.Padding((Scale-Px 4), (Scale-Px 3), (Scale-Px 18), (Scale-Px 3))
    $chkBKeepAss  = New-Object System.Windows.Forms.CheckBox; $chkBKeepAss.Text = '保留 .ass'; $chkBKeepAss.AutoSize = $true; $chkBKeepAss.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 3), (Scale-Px 18), (Scale-Px 3))
    $chkBExtraSub = New-Object System.Windows.Forms.CheckBox; $chkBExtraSub.Text = '同时下弹幕/全部字幕'; $chkBExtraSub.AutoSize = $true; $chkBExtraSub.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 3), 0, (Scale-Px 3))
    $bChkPanel.Controls.AddRange(@($chkBDelRaw, $chkBKeepAss, $chkBExtraSub))
    $sLayout.Controls.Add($bChkPanel, 0, 3)

    # ---- Bottom Shared Action Bar ----
    $bottomBar = New-Object System.Windows.Forms.TableLayoutPanel
    $bottomBar.Dock = 'Fill'; $bottomBar.AutoSize = $true; $bottomBar.ColumnCount = 2; $bottomBar.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 10), 0, 0)
    [void]$bottomBar.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$bottomBar.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))

    $lblSummary = New-Object System.Windows.Forms.Label; $lblSummary.Dock = 'Fill'; $lblSummary.TextAlign = 'MiddleLeft'
    $lblSummary.ForeColor = [System.Drawing.Color]::FromArgb(30, 60, 110); $lblSummary.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.2, [System.Drawing.FontStyle]::Bold)

    $rightBtns = New-Object System.Windows.Forms.FlowLayoutPanel; $rightBtns.Dock = 'Fill'; $rightBtns.FlowDirection = 'RightToLeft'; $rightBtns.WrapContents = $false; $rightBtns.AutoSize = $true
    $btnCancel = New-Object System.Windows.Forms.Button; $btnCancel.Text = '取消'; $btnCancel.Size = New-Object System.Drawing.Size((Scale-Px 92), (Scale-Px 40)); $btnCancel.DialogResult = 'Cancel'
    $btnOk = New-Object System.Windows.Forms.Button; $btnOk.Text = '开始批量下载'; $btnOk.Size = New-Object System.Drawing.Size((Scale-Px 230), (Scale-Px 40))
    $btnOk.BackColor = [System.Drawing.Color]::FromArgb(25, 118, 210); $btnOk.ForeColor = [System.Drawing.Color]::White; $btnOk.FlatStyle = 'Flat'
    $btnOk.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.8, [System.Drawing.FontStyle]::Bold)
    $rightBtns.Controls.AddRange(@($btnCancel, $btnOk))
    $bottomBar.Controls.Add($lblSummary, 0, 0); $bottomBar.Controls.Add($rightBtns, 1, 0)
    $root.Controls.Add($bottomBar, 0, 2)

    $shortLangNames = @('简体中文', '英语', '日语', '韩语', '繁体中文')
    $resShortNames  = @('不限最高', '≤4K', '≤2K', '≤1080P', '≤720P', '纯音频')
    $vcShortNames   = @('自动编码', 'H.264', 'H.265', 'AV1', 'VP9')
    $acShortNames   = @('最高音质', 'AAC', 'Opus', 'FLAC', '无音频')

    $refreshBatch = {
        $cnt = 0; $customCnt = 0
        foreach ($r in $gridUrls.Rows) {
            $isChk = [bool]$r.Cells[0].Value
            if ($isChk) {
                $cnt++
                if ($r.Tag.CustomTrack) {
                    $customCnt++
                    $r.DefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(225, 240, 255)
                } else {
                    $r.DefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(232, 245, 233)
                }
            } else {
                $r.DefaultCellStyle.BackColor = [System.Drawing.Color]::Empty
            }
        }
        $isAudioOnly = ($cmbRes.SelectedIndex -eq 5)
        if ($isAudioOnly -and $cmbACodec.SelectedIndex -eq 4) { $cmbACodec.SelectedIndex = 0 }
        $isVideoOnly = (-not $isAudioOnly -and $cmbACodec.SelectedIndex -eq 4)
        $cmbVCodec.Enabled    = (-not $isAudioOnly) -and (-not $chkCustomFmt.Checked)
        $cmbRes.Enabled       = (-not $chkCustomFmt.Checked)
        $cmbACodec.Enabled    = (-not $chkCustomFmt.Checked)
        $cmbContainer.Enabled = (-not $isAudioOnly)
        $chkBatchMp3.Enabled  = $isAudioOnly
        $txtCustomFmt.ReadOnly = (-not $chkCustomFmt.Checked)
        if (-not $chkCustomFmt.Checked) {
            $txtCustomFmt.Text = Build-BatchFormatSpec $cmbRes.SelectedIndex $cmbVCodec.SelectedIndex $cmbACodec.SelectedIndex
        }

        $subOn = ($chkSubEnable.Checked -and -not $isAudioOnly)
        $grpBSub.Enabled    = $chkSubEnable.Checked
        $chkBDelRaw.Enabled = $chkSubEnable.Checked
        $chkBKeepAss.Enabled = $chkSubEnable.Checked
        $cmbBCrf.Enabled    = ($chkSubEnable.Checked -and $cmbBBurn.SelectedIndex -eq 0)
        $cmbBHw.Enabled     = ($chkSubEnable.Checked -and $cmbBBurn.SelectedIndex -eq 0)

        $qWord = if ($chkCustomFmt.Checked) { '自定义 -f 规则' }
                 elseif ($isAudioOnly)      { "纯音频($($acShortNames[$cmbACodec.SelectedIndex]))$(if ($chkBatchMp3.Checked) { '->MP3' })" }
                 elseif ($isVideoOnly)      { "纯视频无声($($resShortNames[$cmbRes.SelectedIndex])/$($vcShortNames[$cmbVCodec.SelectedIndex]))" }
                 else                       { "$($resShortNames[$cmbRes.SelectedIndex])/$($vcShortNames[$cmbVCodec.SelectedIndex])+$($acShortNames[$cmbACodec.SelectedIndex])" }
        if ($customCnt -gt 0) { $qWord = "$qWord (含 $customCnt 项手动选轨)" }

        $subWord = '不加字幕'
        if ($subOn) {
            $pName = $shortLangNames[$cmbBPri.SelectedIndex]
            $sName = if ($cmbBSec.SelectedIndex -gt 0 -and ($cmbBSec.SelectedIndex - 1) -ne $cmbBPri.SelectedIndex) { $shortLangNames[$cmbBSec.SelectedIndex - 1] } else { '' }
            $enc   = $encoders[$cmbBHw.SelectedIndex]
            $mw    = if ($cmbBBurn.SelectedIndex -eq 0) { "MP4·$($enc.Short)" } else { 'MKV' }
            $subWord = if ($sName) { "双语($pName+$sName) $mw" } else { "字幕($pName) $mw" }
        } elseif ($chkSubEnable.Checked -and $isAudioOnly) {
            $subWord = '纯音频不加字幕'
        }

        $lblSummary.Text = "已选 $cnt/$total 项  |  $qWord  |  $subWord"
        $btnOk.Enabled = ($cnt -gt 0)
        $btnOk.Text = if ($cnt -gt 0) { "开始下载 ($cnt 项)" } else { '请至少选 1 个' }
    }.GetNewClosure()

    $openTrackPickerForRow = {
        param($row)
        if ($null -eq $row) { return }
        $item = $row.Tag
        if ($null -eq $item.Parsed) {
            $oldTitle = $row.Cells['Title'].Value
            $row.Cells['Title'].Value = '正在解析可用视频/音轨...'
            $btnPickTrack.Enabled = $false
            [System.Windows.Forms.Application]::DoEvents()
            $tmpCtx = New-YtDlpContext -site $item.Site -state $state
            try {
                $info = Fetch-YtDlpJson $tmpCtx @('--no-playlist', '--playlist-items', '1') $item.Url
                if ($info) {
                    if (-not $info.formats -and $info.entries -and $info.entries.Count -gt 0) { $info = $info.entries[0] }
                    $item.Parsed = Parse-MediaFormats $info
                    $row.Cells['Title'].Value = if ($item.Parsed.Title) { $item.Parsed.Title } else { $oldTitle }
                } else {
                    $row.Cells['Title'].Value = '解析失败（可重试）'
                }
            } finally {
                Dispose-YtDlpContext $tmpCtx
                $btnPickTrack.Enabled = $true
            }
        }
        if ($null -eq $item.Parsed -or ($item.Parsed.Videos.Count -eq 0 -and $item.Parsed.Audios.Count -eq 0)) {
            [System.Windows.Forms.MessageBox]::Show("未能解析出该链接的独立视频/音频轨道：`n$($item.Url)`n`n可检查网络、代理或 Cookie 后重试。", '解析提示', 'OK', 'Warning') | Out-Null
            return
        }
        $picked = Show-TrackPickerDialog -parsed $item.Parsed -site $item.Site -url $item.Url
        if ($picked) {
            $item.CustomTrack = $picked
            $row.Cells['Track'].Value = $picked.Summary
            $row.Cells[0].Value = $true
            & $refreshBatch
        }
    }.GetNewClosure()

    # In Batch URL grid: checkbox column toggles check; double-clicking any row opens exact track picker!
    $gridUrls.Add_CurrentCellDirtyStateChanged({
        param($sender, $e)
        if ($sender.IsCurrentCellDirty) {
            $sender.CommitEdit([System.Windows.Forms.DataGridViewDataErrorContexts]::Commit) | Out-Null
            & $refreshBatch
        }
    }.GetNewClosure())
    $gridUrls.Add_CellDoubleClick({
        param($sender, $e)
        if ($e.RowIndex -lt 0 -or $e.ColumnIndex -eq 0) { return }
        & $openTrackPickerForRow $sender.Rows[$e.RowIndex]
    }.GetNewClosure())

    $btnPickTrack.Add_Click({
        $r = if ($gridUrls.SelectedRows.Count -gt 0) { $gridUrls.SelectedRows[0] } elseif ($gridUrls.CurrentRow) { $gridUrls.CurrentRow } else { $null }
        if ($null -eq $r) { [System.Windows.Forms.MessageBox]::Show('请先点击选中列表中的某一行链接。', '提示', 'OK', 'Information') | Out-Null; return }
        & $openTrackPickerForRow $r
    })
    $btnResetTrack.Add_Click({
        $r = if ($gridUrls.SelectedRows.Count -gt 0) { $gridUrls.SelectedRows[0] } elseif ($gridUrls.CurrentRow) { $gridUrls.CurrentRow } else { $null }
        if ($null -ne $r) {
            $r.Tag.CustomTrack = $null
            $r.Cells['Track'].Value = '默认规则（双击可单选）'
            & $refreshBatch
        }
    })
    $btnUAll.Add_Click({ foreach ($r in $gridUrls.Rows) { $r.Cells[0].Value = $true }; & $refreshBatch })
    $btnUNone.Add_Click({ foreach ($r in $gridUrls.Rows) { $r.Cells[0].Value = $false }; & $refreshBatch })
    $btnUInv.Add_Click({ foreach ($r in $gridUrls.Rows) { $r.Cells[0].Value = -not ([bool]$r.Cells[0].Value) }; & $refreshBatch })

    $btnProbeTitles.Add_Click({
        $btnProbeTitles.Enabled = $false; $btnProbeTitles.Text = '正在解析标题...'
        foreach ($r in $gridUrls.Rows) {
            $item = $r.Tag
            $r.Cells['Title'].Value = '解析中...'
            [System.Windows.Forms.Application]::DoEvents()
            $tmpCtx = New-YtDlpContext -site $item.Site -state $state
            try {
                $pArgs = [System.Collections.Generic.List[string]]::new()
                $pArgs.AddRange($tmpCtx.BaseArgs)
                $pArgs.AddRange([string[]]@('--no-playlist', '--flat-playlist', '--no-warnings', '--print', '%(title)s', $item.Url))
                $t = (Invoke-ExeFirstLine $YtDlpExe $pArgs.ToArray() 15000).FirstLine
                $r.Cells['Title'].Value = if (-not [string]::IsNullOrWhiteSpace($t)) { $t.Trim() } else { '无法解析（下载时再试）' }
            } finally { Dispose-YtDlpContext $tmpCtx }
            [System.Windows.Forms.Application]::DoEvents()
        }
        $btnProbeTitles.Text = '标题解析完成'; $btnProbeTitles.Enabled = $true
    })

    $btnPreBest.Add_Click({  $chkCustomFmt.Checked = $false; $cmbRes.SelectedIndex = 0; $cmbVCodec.SelectedIndex = 0; $cmbACodec.SelectedIndex = 0; $cmbContainer.SelectedIndex = 0; & $refreshBatch })
    $btnPreH264.Add_Click({  $chkCustomFmt.Checked = $false; $cmbRes.SelectedIndex = 0; $cmbVCodec.SelectedIndex = 1; $cmbACodec.SelectedIndex = 1; $cmbContainer.SelectedIndex = 0; & $refreshBatch })
    $btnPreH265.Add_Click({  $chkCustomFmt.Checked = $false; $cmbRes.SelectedIndex = 0; $cmbVCodec.SelectedIndex = 2; $cmbACodec.SelectedIndex = 0; $cmbContainer.SelectedIndex = 0; & $refreshBatch })
    $btnPre1080.Add_Click({  $chkCustomFmt.Checked = $false; $cmbRes.SelectedIndex = 3; $cmbVCodec.SelectedIndex = 0; $cmbACodec.SelectedIndex = 0; $cmbContainer.SelectedIndex = 0; & $refreshBatch })
    $btnPreVid.Add_Click({   $chkCustomFmt.Checked = $false; $cmbRes.SelectedIndex = 0; $cmbVCodec.SelectedIndex = 0; $cmbACodec.SelectedIndex = 4; $cmbContainer.SelectedIndex = 0; & $refreshBatch })
    $btnPreAudio.Add_Click({ $chkCustomFmt.Checked = $false; $cmbRes.SelectedIndex = 5; $cmbACodec.SelectedIndex = 0; $chkBatchMp3.Checked = $true; & $refreshBatch })

    $btnBZhEn.Add_Click({ $cmbBPri.SelectedIndex = 0; $cmbBSec.SelectedIndex = 2; $chkSubEnable.Checked = $true; & $refreshBatch })
    $btnBZhJa.Add_Click({ $cmbBPri.SelectedIndex = 0; $cmbBSec.SelectedIndex = 3; $chkSubEnable.Checked = $true; & $refreshBatch })
    $btnBZhOnly.Add_Click({ $cmbBPri.SelectedIndex = 0; $cmbBSec.SelectedIndex = 0; $chkSubEnable.Checked = $true; & $refreshBatch })
    $btnBSubOff.Add_Click({ $chkSubEnable.Checked = $false; & $refreshBatch })

    $cmbRes.Add_SelectedIndexChanged($refreshBatch)
    $cmbVCodec.Add_SelectedIndexChanged($refreshBatch)
    $cmbACodec.Add_SelectedIndexChanged($refreshBatch)
    $cmbContainer.Add_SelectedIndexChanged($refreshBatch)
    $chkCustomFmt.Add_CheckedChanged($refreshBatch)
    $chkBatchMp3.Add_CheckedChanged($refreshBatch)
    $chkSubEnable.Add_CheckedChanged($refreshBatch)
    $cmbBPri.Add_SelectedIndexChanged($refreshBatch)
    $cmbBSec.Add_SelectedIndexChanged($refreshBatch)
    $cmbBBurn.Add_SelectedIndexChanged($refreshBatch)
    $cmbBHw.Add_SelectedIndexChanged($refreshBatch)
    $btnOk.Add_Click({ $form.DialogResult = 'OK'; $form.Close() })

    & $refreshBatch
    if ($form.ShowDialog() -ne 'OK') { $form.Dispose(); return $null }

    $chosenEnc = $encoders[$cmbBHw.SelectedIndex]
    if ($state -and $state.PreferredEncoder -ne $chosenEnc.Id) {
        $state.PreferredEncoder = $chosenEnc.Id
        Save-LauncherState $state
    }

    $priLang = $langCodes[$cmbBPri.SelectedIndex]
    $secLang = if ($cmbBSec.SelectedIndex -gt 0 -and ($cmbBSec.SelectedIndex - 1) -ne $cmbBPri.SelectedIndex) { $langCodes[$cmbBSec.SelectedIndex - 1] } else { '' }
    $mergeFmt = @('mp4', 'mkv', '')[$cmbContainer.SelectedIndex]
    $uniFmt   = if ($chkCustomFmt.Checked -and -not [string]::IsNullOrWhiteSpace($txtCustomFmt.Text)) { $txtCustomFmt.Text.Trim() }
                else { Build-BatchFormatSpec $cmbRes.SelectedIndex $cmbVCodec.SelectedIndex $cmbACodec.SelectedIndex }
    $uniAudioOnly = ($cmbRes.SelectedIndex -eq 5 -and -not $chkCustomFmt.Checked)
    $uniVideoOnly = (-not $uniAudioOnly -and $cmbACodec.SelectedIndex -eq 4 -and -not $chkCustomFmt.Checked)

    $selectedItems = [System.Collections.Generic.List[object]]::new()
    foreach ($r in $gridUrls.Rows) {
        if (-not [bool]$r.Cells[0].Value) { continue }
        $it = $r.Tag
        $ct = $it.CustomTrack
        $selectedItems.Add([PSCustomObject]@{
            Url         = $it.Url
            Site        = $it.Site
            FormatSpec  = if ($ct) { $ct.FormatSpec }  else { $uniFmt }
            IsAudioOnly = if ($ct) { $ct.IsAudioOnly } else { $uniAudioOnly }
            IsVideoOnly = if ($ct) { [bool]$ct.IsVideoOnly } else { $uniVideoOnly }
            AudioMp3          = if ($ct) { $ct.AudioMp3 }    else { ($uniAudioOnly -and $chkBatchMp3.Checked) }
            NeedsAudioExtract = if ($ct) { [bool]$ct.NeedsAudioExtract } else { $false }
            ReplaceEmbeddedAudio = ($ct -and $ct.ReplaceEmbeddedAudio)
            TrackLabel        = if ($ct) { $ct.Summary }     else { '' }
        })
    }

    $res = [PSCustomObject]@{
        SelectedItems = @($selectedItems)
        SelectedUrls  = @($selectedItems | ForEach-Object { $_.Url })
        MergeFormat   = $mergeFmt
        NoPlaylist    = $chkNoPlaylist.Checked
        SkipOnError   = $chkSkipErr.Checked
        SiteSubfolder = $chkSiteFolder.Checked
        SubEnabled    = ($chkSubEnable.Checked -and @($selectedItems | Where-Object { -not $_.IsAudioOnly }).Count -gt 0)
        PrimaryLang   = $priLang
        SecondaryLang = $secLang
        HardBurn      = ($cmbBBurn.SelectedIndex -eq 0)
        FontScale     = @(0.85, 1.0, 1.2)[$cmbBFont.SelectedIndex]
        QualityTier   = $cmbBCrf.SelectedIndex
        EncoderObj    = $chosenEnc
        DeleteRaw     = $chkBDelRaw.Checked
        KeepAss       = $chkBKeepAss.Checked
        WriteExtraSub = $chkBExtraSub.Checked
    }
    $form.Dispose()
    return $res
}

function Invoke-BatchDownload([string[]]$urls, $state, [int]$duplicateCount = 0) {
    Sync-BackgroundMaintenance -state $state -WaitMs 0
    $script:CancelRequested = $false
    $sessionStart = [DateTime]::Now
    Write-Host ""
    Write-Host "============================================================" -ForegroundColor Cyan
    Write-Host "  检测到批量下载：共 $($urls.Count) 个独立视频链接$(if ($duplicateCount -gt 0) { "（已自动去除 $duplicateCount 条重复）" })" -ForegroundColor Cyan
    Write-Host "============================================================" -ForegroundColor Cyan
    for ($i = 0; $i -lt $urls.Count; $i++) {
        $s = Detect-Site $urls[$i]
        Write-Host ("  [{0}] [{1}] {2}" -f ($i + 1), $s, $urls[$i]) -ForegroundColor White
    }
    Write-Host ""
    Write-Host "请选择批量下载模式（直接回车默认 [1]）：" -ForegroundColor Yellow
    Write-Host "  [1] 批量极速下载：全部按最佳画质 MP4 依次下载"
    Write-Host "  [2] 批量可视化工作台（支持统一音视频编码策略 + 逐条手动挑选具体视频/音轨 + 双语字幕压制）" -ForegroundColor Cyan
    Write-Host "  [3] 逐个打开完整单视频工作台（每个链接独立选画质、多 P 选集与字幕）" -ForegroundColor Cyan
    Write-Host "  [4] 批量省空间：全部按最高 1080P MP4 下载"
    Write-Host "  [5] 批量仅提取音频：全部转为 MP3 最高音质"
    Write-Host "  [6] 批量仅下载纯视频：全部无音频，仅保留最高画质画面"
    Write-Host "  [0] 取消返回"
    Write-Host ""

    $mode = (Read-Host "模式编号 [默认 1]").Trim()
    if ([string]::IsNullOrEmpty($mode)) { $mode = '1' }
    if ($mode -eq '0') { return }

    if ($mode -eq '3') {
        for ($i = 0; $i -lt $urls.Count; $i++) {
            $script:CancelRequested = $false
            $u = $urls[$i]; $s = Detect-Site $u
            Write-Host "`n================ [逐个工作台 $($i + 1)/$($urls.Count)] [$s] ================" -ForegroundColor Cyan
            Write-Host "链接: $u" -ForegroundColor White
            $ctx = New-YtDlpContext -site $s -state $state -url $u
            try {
                $r = Invoke-StudioDownload -url $u -site $s -state $state -ctx $ctx
                if ($script:CancelRequested) {
                    Clear-PartialDownloadFiles -dirs @($ctx.EffectiveDownloadDir) -sinceTime $sessionStart
                    Write-Host "[已急停] 已终止第 $($i + 1) 个任务。" -ForegroundColor Yellow
                    if (($i + 1) -lt $urls.Count -and -not (Read-YesNoPrompt '是否继续处理下一个链接？（选 n 返回主界面）' $false)) { break }
                } elseif ($r -eq $true) { Write-Host "[完成] 第 $($i + 1) 个链接处理完成。" -ForegroundColor Green }
                elseif ($r -eq $false) { Write-Host "[失败] 第 $($i + 1) 个链接处理失败。" -ForegroundColor Red; Show-DownloadFailureHint $s $state }
            } finally { Dispose-YtDlpContext $ctx }
        }
        Write-Host ""
        Read-Host "处理结束，按回车键返回主界面"
        return
    }

    $cfg = $null
    if ($mode -eq '2') {
        $cfg = Show-BatchStudioGui -urls $urls -state $state
        if ($null -eq $cfg -or $cfg.SelectedItems.Count -eq 0) {
            Write-Host "已取消批量下载。" -ForegroundColor Yellow
            Start-Sleep -Milliseconds 700
            return
        }
    } elseif ($mode -in @('1', '4', '5', '6')) {
        $resIdx = switch ($mode) { '1' { 0 } '4' { 3 } '5' { 5 } '6' { 0 } }
        $audIdx = if ($mode -eq '6') { 4 } else { 0 }
        $fSpec  = Build-BatchFormatSpec $resIdx 0 $audIdx
        $isAud  = ($mode -eq '5')
        $isVid  = ($mode -eq '6')
        $items  = @($urls | ForEach-Object {
            [PSCustomObject]@{ Url = $_; Site = (Detect-Site $_); FormatSpec = $fSpec; IsAudioOnly = $isAud; IsVideoOnly = $isVid; AudioMp3 = $isAud; TrackLabel = '' }
        })
        $cfg = [PSCustomObject]@{
            SelectedItems = $items
            SelectedUrls  = $urls
            MergeFormat   = 'mp4'
            NoPlaylist    = $true
            SkipOnError   = $true
            SiteSubfolder = [bool]$state.SiteSubfolder
            SubEnabled    = $false
            PrimaryLang   = ''
            SecondaryLang = ''
            HardBurn      = $true
            FontScale     = 1.0
            QualityTier   = 0
            EncoderObj    = @(Get-AvailableEncoders)[0]
            DeleteRaw     = $true
            KeepAss       = $false
            WriteExtraSub = $false
        }
    } else {
        Write-Host "无效选项，已取消。" -ForegroundColor Red
        Start-Sleep -Milliseconds 700
        return
    }

    if (-not (Test-Path -LiteralPath $state.DownloadDir)) { New-Item -ItemType Directory -Path $state.DownloadDir -Force | Out-Null }

    $okCount = 0; $failList = [System.Collections.Generic.List[string]]::new()

    # ---- Auto-Prompt for Batch Pure Download Parallel Pool (when SubEnabled is OFF) ----
    if ($cfg.SelectedItems.Count -gt 1 -and -not $cfg.SubEnabled) {
        Write-Host "`n[批量下载加速] 检测到批量任务共 $($cfg.SelectedItems.Count) 个独立视频：" -ForegroundColor Yellow
        Write-Host "  启用「双路并发下载」（同时下载 2 个视频，每路自动限制 4 线程分片防站点风控）。" -ForegroundColor Gray
        if (Read-YesNoPrompt '是否启用「批量双路并发下载」加速？' $true) {
            $poolTasks = [System.Collections.Generic.List[object]]::new()
            for ($i = 0; $i -lt $cfg.SelectedItems.Count; $i++) {
                $it = $cfg.SelectedItems[$i]
                $u = $it.Url; $s = $it.Site
                $extra = [System.Collections.Generic.List[string]]::new()
                if ($cfg.NoPlaylist) { $extra.Add('--no-playlist') }
                if (-not [string]::IsNullOrWhiteSpace($it.FormatSpec)) { $extra.AddRange([string[]]@('-f', $it.FormatSpec)) }
                Add-SelectedAudioMapping $extra $it
                if ($it.IsAudioOnly -and $it.AudioMp3) {
                    $extra.AddRange([string[]]@('-x', '--audio-format', 'mp3', '--audio-quality', '0'))
                } elseif ($it.IsAudioOnly -and $it.NeedsAudioExtract) {
                    $extra.Add('-x')
                } elseif (-not $it.IsAudioOnly -and -not [string]::IsNullOrWhiteSpace($cfg.MergeFormat)) {
                    $extra.AddRange([string[]]@('--merge-output-format', $cfg.MergeFormat))
                }
                if ($cfg.WriteExtraSub) { $extra.AddRange([string[]]@('--write-subs', '--all-subs')) }
                $poolTasks.Add([PSCustomObject]@{
                    Label         = "批量 $($i + 1)/$($cfg.SelectedItems.Count) [$s]$(if ($it.TrackLabel) { " $($it.TrackLabel)" })"
                    ShortTag      = "#$($i + 1)"
                    FailKey       = $u
                    Site          = $s
                    Url           = $u
                    SiteSubfolder = $cfg.SiteSubfolder
                    IsVideoOnly   = [bool]$it.IsVideoOnly
                    ExtraArgs     = $extra.ToArray()
                })
            }
            $poolRes = Invoke-ParallelDownloadPool -tasks $poolTasks.ToArray() -state $state -maxWorkers 2 -stopOnError (-not $cfg.SkipOnError)
            $okCount = $poolRes.OkCount
            foreach ($fk in $poolRes.FailedKeys) { $failList.Add($fk) }

            if ($poolRes.Canceled -or $script:CancelRequested) {
                Clear-PartialDownloadFiles -dirs $poolRes.TouchedDirs -sinceTime $sessionStart
                Write-Host "`n============================================================" -ForegroundColor Yellow
                Write-Host "  批量下载已急停取消：已完成 $okCount / $($cfg.SelectedItems.Count)（已完成的成片不受影响）" -ForegroundColor Yellow
                Write-Host "  保存目录：$($state.DownloadDir)" -ForegroundColor Gray
                Write-Host "============================================================" -ForegroundColor Yellow
            } else {
                Write-Host "`n============================================================" -ForegroundColor Cyan
                Write-Host "  批量下载结束：成功 $okCount / $($cfg.SelectedItems.Count)，失败 $($failList.Count)" -ForegroundColor $(if ($failList.Count -eq 0) { 'Green' } else { 'Yellow' })
                Write-Host "  保存目录：$($state.DownloadDir)" -ForegroundColor Gray
                if ($failList.Count -gt 0) {
                    Write-Host "  失败链接：" -ForegroundColor Red
                    foreach ($fu in $failList) { Write-Host "    - $fu" -ForegroundColor Red }
                }
                Write-Host "============================================================" -ForegroundColor Cyan
            }
            Write-Host ""
            Read-Host "按回车键继续"
            return
        }
    }

    # ---- Auto-Prompt for Batch Burn Pipeline (when SubEnabled is ON) ----
    $burnPipe = $null
    if ($cfg.SelectedItems.Count -gt 1 -and $cfg.SubEnabled) {
        Write-Host "`n[批量压制加速] 检测到批量任务共 $($cfg.SelectedItems.Count) 个视频且启用字幕压制：" -ForegroundColor Yellow
        Write-Host "  - 边下边压流水线：下载下一个视频的同时，后台并行压制已完成视频" -ForegroundColor Gray
        Write-Host "  - 批量+超长智能仲裁：队列繁忙时整片并发（免切分/零接缝），若最后一条超过 30 分钟且 GPU 有空闲则自动长尾分段双打" -ForegroundColor Gray
        if (Read-YesNoPrompt '是否启用「批量边下边压 + 智能并行压制」？' $true) {
            $burnPipe = New-BurnPipeline -choice $cfg -State $state
        }
    }

    $workDir     = Join-Path $BaseDir ("_sub_work_{0}" -f $PID)
    $touchedDirs = [System.Collections.Generic.List[string]]::new()

    try {
        for ($i = 0; $i -lt $cfg.SelectedItems.Count; $i++) {
            if ($script:CancelRequested) { break }
            if ($burnPipe) { [void](Poll-BurnPipeline $burnPipe) }
            $it = $cfg.SelectedItems[$i]
            $u = $it.Url; $s = $it.Site
            Write-Host "`n================ [批量 $($i + 1)/$($cfg.SelectedItems.Count)] [$s] (Esc/Ctrl+C急停) ================" -ForegroundColor Cyan
            Write-Host "链接: $u" -ForegroundColor White
            if ($it.TrackLabel) { Write-Host "轨道: $($it.TrackLabel)" -ForegroundColor DarkCyan }

            $ctx = New-YtDlpContext -site $s -state $state -url $u -overrideSiteSubfolder $cfg.SiteSubfolder
            $touchedDirs.Add($ctx.EffectiveDownloadDir)
            try {
                $priSrt = $null; $secSrt = $null
                $doSubHere = ($cfg.SubEnabled -and -not $it.IsAudioOnly)
                if ($doSubHere) {
                    if (Test-Path -LiteralPath $workDir) { Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue }
                    New-Item -ItemType Directory -Path $workDir -Force | Out-Null
                    Write-Host "正在探测该视频可用字幕..." -ForegroundColor DarkCyan
                    $subInfo = Fetch-YtDlpJson $ctx @('--no-playlist', '--playlist-items', '1', '--write-subs', '--write-auto-subs') $u
                    if ($script:CancelRequested) { break }
                    if ($subInfo) {
                        if (-not $subInfo.formats -and $subInfo.entries -and $subInfo.entries.Count -gt 0) { $subInfo = $subInfo.entries[0] }
                        $avail = @(Get-AvailableSubtitleTracks $subInfo)
                        $pTrack = Find-BestTrackByLangGroup $avail $cfg.PrimaryLang
                        $sTrack = if ($cfg.SecondaryLang) { Find-BestTrackByLangGroup $avail $cfg.SecondaryLang } else { $null }
                        if ($sTrack -and $pTrack -and $sTrack.Code -eq $pTrack.Code -and $sTrack.Source -eq $pTrack.Source) { $sTrack = $null }
                        if ($pTrack) {
                            Write-Host "  匹配主字幕: $($pTrack.DisplayText)" -ForegroundColor White
                            $priSrt = Invoke-SubtitleTrackFetch $ctx $pTrack $workDir 'sub1' $u
                            if ($sTrack) {
                                Write-Host "  匹配副字幕: $($sTrack.DisplayText)" -ForegroundColor White
                                $secSrt = Invoke-SubtitleTrackFetch $ctx $sTrack $workDir 'sub2' $u
                            }
                        } else {
                            Write-Host "[提示] 该视频未检测到匹配的字幕，将仅下载原视频并继续。" -ForegroundColor Yellow
                        }
                    }
                }

                $dl = [System.Collections.Generic.List[string]]::new()
                $dl.AddRange($ctx.BaseArgs)
                if ($cfg.NoPlaylist) { $dl.Add('--no-playlist') }

                if (-not [string]::IsNullOrWhiteSpace($it.FormatSpec)) { $dl.AddRange([string[]]@('-f', $it.FormatSpec)) }
                Add-SelectedAudioMapping $dl $it
                if ($it.IsAudioOnly -and $it.AudioMp3) {
                    $dl.AddRange([string[]]@('-x', '--audio-format', 'mp3', '--audio-quality', '0'))
                } elseif ($it.IsAudioOnly -and $it.NeedsAudioExtract) {
                    $dl.Add('-x')
                } elseif (-not $it.IsAudioOnly -and -not [string]::IsNullOrWhiteSpace($cfg.MergeFormat)) {
                    $dl.AddRange([string[]]@('--merge-output-format', $cfg.MergeFormat))
                }

                if ($cfg.WriteExtraSub) { $dl.AddRange([string[]]@('--write-subs', '--all-subs')) }

                if (-not (Test-Path -LiteralPath $workDir)) { New-Item -ItemType Directory -Path $workDir -Force | Out-Null }
                $pathRecord = Join-Path $workDir "batch_path_$i.txt"
                if (Test-Path -LiteralPath $pathRecord) { Remove-Item -LiteralPath $pathRecord -Force -ErrorAction SilentlyContinue }
                if ($it.IsVideoOnly) { $dl.AddRange($VideoOnlyTitle) }
                $dl.AddRange([string[]]@('--print-to-file', 'after_move:[%(filepath|null)j,%(webpage_url|null)j]', $pathRecord))

                $dl.Add($u)
                Write-Host "------------------------------------------------------------" -ForegroundColor DarkGray
                $rc = Invoke-YtDlpWithProgress -ytArgs $dl.ToArray() -barLabel ("批量$($i + 1)/$($cfg.SelectedItems.Count)")
                Write-Host "------------------------------------------------------------" -ForegroundColor DarkGray

                if ($rc -eq -99 -or $script:CancelRequested) { break }
                $itemOk = ($rc -eq 0)
                $submittedToPipe = $false
                if ($itemOk -and $it.IsVideoOnly) {
                    $itemOk = Strip-AudioTracksFromRecord $pathRecord $u
                }
                if ($itemOk) {
                    if ($doSubHere -and $priSrt) {
                        $ents    = @(Read-DownloadedEntries $pathRecord $u)
                        $lastEnt = if ($ents.Count -gt 0) { $ents[$ents.Count - 1] } else { $null }
                        if ($lastEnt) {
                            if ($burnPipe) {
                                $remAfter = $cfg.SelectedItems.Count - 1 - $i
                                Submit-BurnPipelineJob -pipe $burnPipe -videoPath $lastEnt.FilePath -priSrt $priSrt -secSrt $secSrt -itemLabel "批量 $($i + 1)/$($cfg.SelectedItems.Count) [$s]" -failKey $u -remainingAfterThis $remAfter -SourceUrl $lastEnt.SourceUrl
                                $submittedToPipe = $true
                                if ($script:CancelRequested) { break }
                            } else {
                                $itemOk = Invoke-BurnSubtitleOnVideo -videoPath $lastEnt.FilePath -priSrt $priSrt -secSrt $secSrt -choice $cfg -workDir $workDir -SourceUrl $lastEnt.SourceUrl -State $state
                                if ($script:CancelRequested) { break }
                            }
                        } else {
                            Write-Host "[警告] 未定位到已下载的视频文件，已跳过字幕压制。" -ForegroundColor Yellow
                            Write-UrlShortcutsFromRecord -recordFile $pathRecord -fallbackUrl $u -state $state
                        }
                    } else {
                        Write-UrlShortcutsFromRecord -recordFile $pathRecord -fallbackUrl $u -state $state
                    }
                }

                if (-not $submittedToPipe) {
                    if ($itemOk) { $okCount++ }
                    else {
                        $failList.Add($u)
                        Show-DownloadFailureHint $s $state
                        if (-not $cfg.SkipOnError) { break }
                    }
                }
            } finally {
                Dispose-YtDlpContext $ctx
            }
        }
        if ($burnPipe) {
            if (-not $script:CancelRequested) { Complete-BurnPipeline $burnPipe }
            $okCount += $burnPipe.CompletedCount
            foreach ($fl in $burnPipe.FailedLabels) { $failList.Add($fl) }
        }
    } finally {
        if ($burnPipe) { Stop-BurnPipeline -pipe $burnPipe -PreserveRaw:$script:CancelRequested }
        if (Test-Path -LiteralPath $workDir) { Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue }
    }

    if ($script:CancelRequested) {
        Clear-PartialDownloadFiles -dirs $touchedDirs.ToArray() -sinceTime $sessionStart
        Write-Host "`n============================================================" -ForegroundColor Yellow
        Write-Host "  批量任务已急停取消：已完成 $okCount / $($cfg.SelectedItems.Count)（已完成成片均已保留）" -ForegroundColor Yellow
        Write-Host "  保存目录：$($state.DownloadDir)" -ForegroundColor Gray
        Write-Host "============================================================" -ForegroundColor Yellow
    } else {
        Write-Host "`n============================================================" -ForegroundColor Cyan
        Write-Host "  批量下载结束：成功 $okCount / $($cfg.SelectedItems.Count)，失败 $($failList.Count)" -ForegroundColor $(if ($failList.Count -eq 0) { 'Green' } else { 'Yellow' })
        Write-Host "  保存目录：$($state.DownloadDir)" -ForegroundColor Gray
        if ($failList.Count -gt 0) {
            Write-Host "  失败链接：" -ForegroundColor Red
            foreach ($fu in $failList) { Write-Host "    - $fu" -ForegroundColor Red }
        }
        Write-Host "============================================================" -ForegroundColor Cyan
    }
    Write-Host ""
    Read-Host "按回车键继续"
}

