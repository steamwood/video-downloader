function Invoke-SubtitleTrackFetch($ctx, $track, [string]$workDir, [string]$prefix, [string]$url, [string]$playlistItem = '') {
    $dl = [System.Collections.Generic.List[string]]::new()
    $dl.AddRange($ctx.BaseArgs)
    if (-not [string]::IsNullOrEmpty($playlistItem)) {
        $dl.AddRange([string[]]@('--yes-playlist', '-I', $playlistItem))
    } else {
        $dl.Add('--no-playlist')
    }
    $dl.AddRange([string[]]@('--skip-download', '--no-embed-thumbnail', '--no-write-thumbnail'))
    $prefix += '_' + [guid]::NewGuid().ToString('N')
    if ($track.Source -eq 'official') { $dl.Add('--write-subs') } else { $dl.Add('--write-auto-subs') }
    $dl.AddRange([string[]]@('--sub-langs', $track.Code, '--convert-subs', 'srt', '-P', "home:$workDir", '-P', "subtitle:$workDir", '-o', "$prefix.%(ext)s", $url))
    & $YtDlpExe @dl 2>&1 | ForEach-Object {
        $l = if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } else { [string]$_ }
        if ($l -match '^ERROR:')          { Write-Host $l -ForegroundColor Red }
        elseif ($l -match '^WARNING:')    { Write-Host $l -ForegroundColor Yellow }
        elseif ($l -match 'Downloading subtitles:|Writing video subtitles') { Write-Host $l -ForegroundColor DarkGray }
    }
    if ($LASTEXITCODE -ne 0) { return $null }
    $found = Get-ChildItem -LiteralPath $workDir -Filter "$prefix*.srt" -File -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($found) { return $found.FullName }
    return $null
}

function Get-VideoDurationSeconds([string]$videoPath) {
    $r = Invoke-ExeFirstLine $FfprobeExe @('-v', 'error', '-show_entries', 'format=duration', '-of', 'csv=p=0', $videoPath)
    $val = 0.0
    if ([double]::TryParse($r.FirstLine, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$val) -and $val -gt 0) {
        return $val
    }
    return 0.0
}

function Get-AudioArgsForVideo([string]$videoPath) {
    $audioCodec = Get-AudioCodecName $videoPath
    if ([string]::IsNullOrEmpty($audioCodec)) {
        return [PSCustomObject]@{ Args = @('-an'); Note = '纯视频无音轨' }
    }
    if ($audioCodec -in @('aac', 'mp3', 'ac3', 'eac3', 'opus')) {
        return [PSCustomObject]@{ Args = @('-c:a', 'copy'); Note = '音轨无损直拷' }
    }
    return [PSCustomObject]@{ Args = @('-c:a', 'aac', '-b:a', '192k'); Note = '音轨转 AAC 192k' }
}

function Invoke-SplitBurnOnVideo(
    [string]$videoPath,
    [string]$priSrt,
    [string]$secSrt,
    $choice,
    [string]$workDir,
    [double]$totalSec,
    [string]$outFile,
    [string]$outDir,
    [string]$outBase,
    [string]$tag,
    $encObj,
    [string[]]$audioArgs,
    [string]$audioNote,
    [string]$SourceUrl = '',
    $State = $null
) {
    if ($totalSec -lt 8.0) { return $false }
    $concatTmp = Join-Path $outDir ("_tmp_burn_{0}.mp4" -f [guid]::NewGuid().ToString('N'))
    $splitDir = Join-Path $workDir 'split_dual'
    if (Test-Path -LiteralPath $splitDir) { Remove-Item -LiteralPath $splitDir -Recurse -Force -ErrorAction SilentlyContinue }
    New-Item -ItemType Directory -Path $splitDir -Force | Out-Null

    $origTitle = 'yt-dlp 视频下载器 (B站 / YouTube / 全站)'
    try { $origTitle = $Host.UI.RawUI.WindowTitle } catch {}
    $procs = @()

    try {
        # 1. Locate exact video keyframe nearest midpoint
        $mid = $totalSec / 2.0
        $rStart = [Math]::Max(0.0, $mid - 20.0)
        $rEnd   = [Math]::Min($totalSec, $mid + 20.0)
        $inv    = [System.Globalization.CultureInfo]::InvariantCulture
        $ivSpec = ('{0:F2}%{1:F2}' -f $rStart, $rEnd).Replace(',', '.')
        $bestPts = $mid; $bestDist = [double]::MaxValue

        $kfLines = & $FfprobeExe -v error -read_intervals $ivSpec -select_streams v:0 -skip_frame nokey -show_entries frame=pts_time -of csv=p=0 $videoPath 2>$null
        foreach ($kl in $kfLines) {
            if ([string]::IsNullOrWhiteSpace($kl)) { continue }
            $tok = ($kl.Trim().Split(',')[0]).Trim()
            $val = 0.0
            if ([double]::TryParse($tok, [System.Globalization.NumberStyles]::Float, $inv, [ref]$val)) {
                if ($val -gt ($totalSec * 0.2) -and $val -lt ($totalSec * 0.8)) {
                    $dist = [Math]::Abs($val - $mid)
                    if ($dist -lt $bestDist) { $bestDist = $dist; $bestPts = $val }
                }
            }
        }
        $splitTimeStr = $bestPts.ToString('F3', $inv)

        Write-Host "正在无损切分超长视频为 2 段（切分关键帧: $(Format-Duration $bestPts)），准备双 NVENC 并行硬压..." -ForegroundColor Cyan
        $segListPath = Join-Path $splitDir 'seg_list.csv'
        $segPattern  = Join-Path $splitDir 'seg_%02d.mkv'
        & $FfmpegExe -hide_banner -loglevel error -y -i $videoPath -map '0:v:0' -map '0:a?' -c copy -f segment -segment_times $splitTimeStr -reset_timestamps 1 -segment_list $segListPath -segment_list_type csv $segPattern 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0) { return $false }

        $segs = @(Get-ChildItem -LiteralPath $splitDir -Filter 'seg_*.mkv' -File -ErrorAction SilentlyContinue | Sort-Object Name)
        if ($segs.Count -ne 2 -or -not (Test-ValidVideoOutput $segs[0].FullName) -or -not (Test-ValidVideoOutput $segs[1].FullName)) { return $false }

        $d0 = Get-VideoDurationSeconds $segs[0].FullName
        $d1 = Get-VideoDurationSeconds $segs[1].FullName
        if ($d0 -lt 1.0 -or $d1 -lt 1.0) { return $false }

        # Determine exact Segment-1 start PTS relative to Segment-0 start from FFmpeg's segment_list CSV
        $splitActualSec = $d0
        if (Test-Path -LiteralPath $segListPath) {
            $csvLines = @(Get-Content -LiteralPath $segListPath -Encoding UTF8 | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            if ($csvLines.Count -ge 2) {
                $p0f = $csvLines[0] -split ','
                $p1f = $csvLines[1] -split ','
                $s0 = 0.0; $s1 = 0.0
                if ($p0f.Count -ge 2 -and $p1f.Count -ge 2 -and
                    [double]::TryParse($p0f[1], [System.Globalization.NumberStyles]::Float, $inv, [ref]$s0) -and
                    [double]::TryParse($p1f[1], [System.Globalization.NumberStyles]::Float, $inv, [ref]$s1)) {
                    $delta = $s1 - $s0
                    if ($delta -gt 0.5 -and $delta -lt ($totalSec - 0.5)) { $splitActualSec = $delta }
                }
            }
        }

        # 2. Generate time-window-aligned ASS scripts for each segment (plus full ASS if KeepAss)
        $dims = Get-VideoDimensions $videoPath
        Build-MergedAssFile -primarySrt $priSrt -secondarySrt $secSrt -outAssPath (Join-Path $splitDir 'seg_00.ass') -videoW $dims.Width -videoH $dims.Height -fontScale $choice.FontScale -clipStartSec 0.0 -clipEndSec $splitActualSec -shiftSec 0.0
        Build-MergedAssFile -primarySrt $priSrt -secondarySrt $secSrt -outAssPath (Join-Path $splitDir 'seg_01.ass') -videoW $dims.Width -videoH $dims.Height -fontScale $choice.FontScale -clipStartSec $splitActualSec -clipEndSec -1.0 -shiftSec (-$splitActualSec)
        if ($choice.KeepAss) {
            Build-MergedAssFile -primarySrt $priSrt -secondarySrt $secSrt -outAssPath (Join-Path $splitDir 'merged.ass') -videoW $dims.Width -videoH $dims.Height -fontScale $choice.FontScale
        }

        # 3. Launch 2 parallel single-engine NVENC processes with identical codec/GOP parameters
        $vArgs = Get-EncoderFfmpegArgs $encObj.Id $choice.QualityTier -SingleEngineWorker
        $preIn = if ($encObj.IsGpu) { @('-hwaccel', 'auto') } else { @() }

        Write-Host "正在启动双 NVENC 并行分段压制（$($encObj.Short) × 2 路，每路独占 1 颗硬件引擎 + 独立字幕渲染，$audioNote）..." -ForegroundColor Cyan

        $prog0 = Join-Path $splitDir 'prog_00.txt'; $prog1 = Join-Path $splitDir 'prog_01.txt'
        $args0 = @('-nostdin', '-hide_banner', '-loglevel', 'error', '-nostats', '-progress', 'prog_00.txt', '-y') + $preIn + @('-i', $segs[0].Name, '-map', '0:v:0', '-map', '0:a?', '-vf', 'ass=seg_00.ass') + $vArgs + $audioArgs + @('out_00.mp4')
        $args1 = @('-nostdin', '-hide_banner', '-loglevel', 'error', '-nostats', '-progress', 'prog_01.txt', '-y') + $preIn + @('-i', $segs[1].Name, '-map', '0:v:0', '-map', '0:a?', '-vf', 'ass=seg_01.ass') + $vArgs + $audioArgs + @('out_01.mp4')

        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        Enter-CancelCapture
        $p0 = Start-ManagedProcess $FfmpegExe $args0 $splitDir (Join-Path $splitDir 'o0.log') (Join-Path $splitDir 'e0.log')
        $p1 = Start-ManagedProcess $FfmpegExe $args1 $splitDir (Join-Path $splitDir 'o1.log') (Join-Path $splitDir 'e1.log')
        $procs = @($p0, $p1)

        $sumDur = $d0 + $d1
        $totalDisp = Format-Duration $sumDur
        $lastRedirected = -25; $lastTick = [DateTime]::MinValue; $barActive = $false

        while (-not ($p0.HasExited -and $p1.HasExited)) {
            if (Test-CancelKeyPressed) {
                if ($barActive) { Clear-InlineProgressLine; $barActive = $false }
                Write-Host "[已急停] 收到急停指令，正在立即终止双路分段压制（无字幕原片已完好保留）..." -ForegroundColor Yellow
                Stop-ProcessTree $p0
                Stop-ProcessTree $p1
                return $false
            }
            $r0 = Read-FfmpegProgressFile $prog0
            $r1 = Read-FfmpegProgressFile $prog1
            $done0 = if ($p0.HasExited -or $r0.IsEnd) { $d0 } else { [Math]::Min($d0, $r0.OutTimeSec) }
            $done1 = if ($p1.HasExited -or $r1.IsEnd) { $d1 } else { [Math]::Min($d1, $r1.OutTimeSec) }
            $doneSum = $done0 + $done1
            $pct = [Math]::Min(99.9, ($doneSum / [Math]::Max(0.1, $sumDur)) * 100.0)

            $combSpd = 0.0
            if (-not $p0.HasExited) { $combSpd += $r0.SpeedNum }
            if (-not $p1.HasExited) { $combSpd += $r1.SpeedNum }
            if ($combSpd -le 0.05 -and $sw.Elapsed.TotalSeconds -gt 0.5) { $combSpd = $doneSum / $sw.Elapsed.TotalSeconds }
            $spdDisp = if ($combSpd -gt 0.05) { ('合计 {0:F1}x' -f $combSpd) } else { '双路编码中' }
            $etaText = if ($combSpd -gt 0.05 -and $sumDur -gt $doneSum) { "剩余 $(Format-Duration (($sumDur - $doneSum) / $combSpd))" } else { '剩余 --:--' }
            $doneDisp = if ($doneSum -gt 0.5) { Format-Duration $doneSum } else { '00:00' }
            $detail  = "$doneDisp/$totalDisp | $spdDisp | $etaText | Esc急停"

            $now = [DateTime]::UtcNow
            if ([Console]::IsOutputRedirected) {
                $bucket = [int]([Math]::Floor($pct / 25.0) * 25)
                if ($bucket -gt $lastRedirected) {
                    $lastRedirected = $bucket
                    Write-InlineProgressBar -label '双路分段' -percent $pct -detailText $detail
                }
            } else {
                $barActive = $true
                Write-InlineProgressBar -label '双路分段' -percent $pct -detailText $detail
                if (($now - $lastTick).TotalMilliseconds -ge 200) {
                    $lastTick = $now
                    Set-TerminalProgressState 1 ([int][Math]::Round($pct)) ("[{0:F1}% 双路分段] {1}" -f $pct, $origTitle)
                }
            }
            Start-Sleep -Milliseconds 100
        }
        $sw.Stop()

        $ok0 = ($p0.ExitCode -eq 0 -and (Test-Path -LiteralPath (Join-Path $splitDir 'out_00.mp4')))
        $ok1 = ($p1.ExitCode -eq 0 -and (Test-Path -LiteralPath (Join-Path $splitDir 'out_01.mp4')))
        if (-not ($ok0 -and $ok1)) {
            if ($barActive -and -not [Console]::IsOutputRedirected) { [Console]::WriteLine() }
            return $false
        }

        $avgSpd = if ($sw.Elapsed.TotalSeconds -gt 0.05) { $sumDur / $sw.Elapsed.TotalSeconds } else { 0.0 }
        Write-InlineProgressBar -label '双路分段' -percent 100.0 -detailText ("$totalDisp/$totalDisp | 均速 {0:F1}x | 正在无损拼接..." -f $avgSpd) -Completed
        $barActive = $false

        # 4. Lossless concat + inherit original video metadata & source URL (UTF-8 without BOM required by FFmpeg concat demuxer)
        $concatList = Join-Path $splitDir 'concat_list.txt'
        [System.IO.File]::WriteAllText($concatList, "file 'out_00.mp4'`nfile 'out_01.mp4'`n", [System.Text.UTF8Encoding]::new($false))
        $catMetaArgs = Get-FfmpegMetadataArgs -sourceUrl $SourceUrl -metaInputIndex 1
        Push-Location -LiteralPath $splitDir
        try {
            $catArgs = @('-hide_banner', '-loglevel', 'error', '-y', '-f', 'concat', '-safe', '0', '-i', 'concat_list.txt', '-i', $videoPath, '-map', '0:v:0', '-map', '0:a?') + $catMetaArgs + @('-c', 'copy', '-movflags', '+faststart', $concatTmp)
            & $FfmpegExe @catArgs 2>$null | Out-Null
            $catExit = $LASTEXITCODE
        } finally { Pop-Location }

        if ($catExit -ne 0 -or $script:CancelRequested -or -not (Test-ValidVideoOutput $concatTmp)) { return $false }
        try { [IO.File]::Move($concatTmp, $outFile) } catch { return $false }

        if ($choice.KeepAss -and (Test-Path -LiteralPath (Join-Path $splitDir 'merged.ass'))) {
            Copy-Item -LiteralPath (Join-Path $splitDir 'merged.ass') -Destination (Join-Path $outDir "$outBase [$tag].ass") -Force
        }
        Write-UrlShortcutForMedia -mediaPath $outFile -sourceUrl $SourceUrl -state $State
        if ($choice.DeleteRaw -and ($videoPath -ne $outFile)) {
            Remove-Item -LiteralPath $videoPath -Force -ErrorAction SilentlyContinue
        } elseif (-not $choice.DeleteRaw) {
            Write-UrlShortcutForMedia -mediaPath $videoPath -sourceUrl $SourceUrl -state $State
        }
        Write-Host ("[双路成片完成] {0}  (总耗时 {1:F1}s，等效 {2:F1}x)" -f $outFile, $sw.Elapsed.TotalSeconds, $avgSpd) -ForegroundColor Green
        return $true
    } finally {
        Exit-CancelCapture
        Remove-Item -LiteralPath $concatTmp -Force -ErrorAction SilentlyContinue
        foreach ($pr in $procs) { Stop-ProcessTree $pr }
        Set-TerminalProgressState 0 0 $origTitle
        if (Test-Path -LiteralPath $splitDir) { Remove-Item -LiteralPath $splitDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

function Invoke-BurnSubtitleOnVideo(
    [string]$videoPath,
    [string]$priSrt,
    [string]$secSrt,
    $choice,
    [string]$workDir,
    [string]$SplitDecision = 'ask',
    [int]$LongThresholdSec = 1800,
    [string]$SourceUrl = '',
    $State = $null
) {
    $dims     = Get-VideoDimensions $videoPath
    $totalSec = Get-VideoDurationSeconds $videoPath
    $outDir   = Split-Path -Parent $videoPath
    $outBase  = [System.IO.Path]::GetFileNameWithoutExtension($videoPath)
    $tag      = if ($secSrt) { '双语字幕' } else { '字幕' }
    $outExt   = if ($choice.HardBurn) { '.mp4' } else { '.mkv' }
    $outFile  = Join-Path $outDir "$outBase [$tag]$outExt"
    if (Test-Path -LiteralPath $outFile) {
        Write-Host "[失败] 已存在同名字幕成片，请先改名或移走：$outFile" -ForegroundColor Red
        return $false
    }

    $encObj   = if ($choice.EncoderObj) { $choice.EncoderObj } else { @(Get-AvailableEncoders)[0] }
    $audInfo  = Get-AudioArgsForVideo $videoPath
    $audioArgs = $audInfo.Args
    $audioNote = $audInfo.Note

    # Auto-detect long videos (>= 30 min) on Dual-NVENC hardware for 2-segment parallel burn
    if ($choice.HardBurn -and (Test-SupportsDualSegmentBurn $encObj) -and $totalSec -ge $LongThresholdSec) {
        $useSplit = $false
        if ($SplitDecision -eq 'yes') {
            $useSplit = $true
        } elseif ($SplitDecision -eq 'ask') {
            $minLabel = [Math]::Max(1, [int][Math]::Round($LongThresholdSec / 60.0))
            Write-Host "`n[超长视频加速] 检测到视频时长 $(Format-Duration $totalSec)（≥ $minLabel 分钟），且当前显卡支持双 NVENC 硬件并行：" -ForegroundColor Yellow
            Write-Host "  自动无损切分 2 段同时硬压字幕再无损拼接（同编码器零画质跳变，H.264 提速最高 1.9x / HEVC 提速约 1.3x）。" -ForegroundColor Gray
            $useSplit = Read-YesNoPrompt '是否启用「超长视频双路分段并行压制」？' $true
        }
        if ($useSplit) {
            if (Invoke-SplitBurnOnVideo -videoPath $videoPath -priSrt $priSrt -secSrt $secSrt -choice $choice -workDir $workDir -totalSec $totalSec -outFile $outFile -outDir $outDir -outBase $outBase -tag $tag -encObj $encObj -audioArgs $audioArgs -audioNote $audioNote -SourceUrl $SourceUrl -State $State) {
                return $true
            }
            if ($script:CancelRequested) {
                Write-UrlShortcutForMedia -mediaPath $videoPath -sourceUrl $SourceUrl -state $State
                return $false
            }
            Write-Host "[提示] 分段并行压制未通过，自动回退为标准单路压制..." -ForegroundColor Yellow
        }
    }

    $assPath = Join-Path $workDir 'merged.ass'
    Build-MergedAssFile -primarySrt $priSrt -secondarySrt $secSrt -outAssPath $assPath -videoW $dims.Width -videoH $dims.Height -fontScale $choice.FontScale
    $metaArgs = Get-FfmpegMetadataArgs -sourceUrl $SourceUrl -metaInputIndex 0
    $tmpOut   = Join-Path $outDir ("_tmp_burn_{0}_{1}{2}" -f $PID, [Guid]::NewGuid().ToString('N').Substring(0, 6), $outExt)

    if ($choice.HardBurn) {
        Write-Host "正在使用 $($encObj.Label) 硬压字幕（$audioNote），请稍候..." -ForegroundColor Cyan
    } else {
        Write-Host "正在软封装双语字幕到 MKV（不重编码秒完成）..." -ForegroundColor Cyan
    }

    Push-Location -LiteralPath $workDir
    try {
        if ($choice.HardBurn) {
            # Build ordered fallback chain: Chosen Encoder -> H.264 same-vendor GPU (if HEVC fails) -> CPU libx264
            $chain = [System.Collections.Generic.List[object]]::new()
            $chain.Add($encObj)
            $fallbackH264Map = @{ 'hevc_nvenc_dual' = 'h264_nvenc'; 'hevc_nvenc' = 'h264_nvenc'; 'hevc_qsv' = 'h264_qsv'; 'hevc_amf' = 'h264_amf' }
            if ($fallbackH264Map.ContainsKey($encObj.Id)) {
                $fbId = $fallbackH264Map[$encObj.Id]
                $fbGpu = Get-AvailableEncoders | Where-Object { $_.Id -eq $fbId } | Select-Object -First 1
                if ($fbGpu) { $chain.Add($fbGpu) }
            }
            if ($encObj.Id -ne 'libx264') {
                $chain.Add([PSCustomObject]@{ Id = 'libx264'; IsGpu = $false; Label = 'CPU 软件压制 (libx264)'; Short = 'CPU' })
            }

            $ffExit = 1
            for ($k = 0; $k -lt $chain.Count; $k++) {
                $curEnc = $chain[$k]
                $curAud = if ($k -eq 0) { $audioArgs } else { @('-c:a', 'aac', '-b:a', '192k') }
                if ($k -gt 0) {
                    Remove-Item -LiteralPath $tmpOut -Force -ErrorAction SilentlyContinue
                    Write-Host "[提示] 上一编码器未通过，自动回退为 $($curEnc.Label) 继续压制..." -ForegroundColor Yellow
                }
                $vArgs  = Get-EncoderFfmpegArgs $curEnc.Id $choice.QualityTier
                $preIn  = if ($curEnc.IsGpu) { @('-hwaccel', 'auto') } else { @() }
                $ffArgs = @('-y') + $preIn + @('-i', $videoPath, '-map', '0:v:0', '-map', '0:a?', '-vf', 'ass=merged.ass') + $vArgs + $curAud + $metaArgs + @('-movflags', '+faststart', $tmpOut)
                $ffExit = Invoke-FfmpegWithProgress -ffArgs $ffArgs -totalSeconds $totalSec -barLabel "$($curEnc.Short)压制"
                if ($ffExit -eq -99 -or $script:CancelRequested) { break }
                if ($ffExit -eq 0 -and (Test-ValidVideoOutput $tmpOut)) { break }
                $ffExit = 1
            }
        } else {
            $mkvArgs = @('-hide_banner', '-loglevel', 'warning', '-y', '-i', $videoPath, '-i', 'merged.ass', '-map', '0:v:0', '-map', '0:a?', '-map', '1:0') + $metaArgs + @('-c', 'copy', '-disposition:s:0', 'default', $tmpOut)
            & $FfmpegExe @mkvArgs | Out-Host
            $ffExit = $LASTEXITCODE
        }
    } finally { Pop-Location }

    if ($ffExit -eq -99 -or $script:CancelRequested) {
        Remove-Item -LiteralPath $tmpOut -Force -ErrorAction SilentlyContinue
        Write-UrlShortcutForMedia -mediaPath $videoPath -sourceUrl $SourceUrl -state $State
        return $false
    }
    if ($ffExit -ne 0 -or -not (Test-ValidVideoOutput $tmpOut)) {
        Remove-Item -LiteralPath $tmpOut -Force -ErrorAction SilentlyContinue
        Write-UrlShortcutForMedia -mediaPath $videoPath -sourceUrl $SourceUrl -state $State
        Write-Host "[失败] FFmpeg 压制字幕失败（无字幕原片已保留: $videoPath）。" -ForegroundColor Red
        return $false
    }
    if (Test-Path -LiteralPath $outFile) {
        Remove-Item -LiteralPath $tmpOut -Force -ErrorAction SilentlyContinue
        Write-UrlShortcutForMedia -mediaPath $videoPath -sourceUrl $SourceUrl -state $State
        Write-Host "[失败] 已存在同名字幕成片，请先改名或移走：$outFile" -ForegroundColor Red
        return $false
    }
    try {
        [System.IO.File]::Move($tmpOut, $outFile)
    } catch {
        Remove-Item -LiteralPath $tmpOut -Force -ErrorAction SilentlyContinue
        Write-UrlShortcutForMedia -mediaPath $videoPath -sourceUrl $SourceUrl -state $State
        Write-Host "[失败] 写入字幕成片失败：$($_.Exception.Message)" -ForegroundColor Red
        return $false
    }
    if ($choice.KeepAss) { Copy-Item -LiteralPath $assPath -Destination (Join-Path $outDir "$outBase [$tag].ass") -Force }
    Write-UrlShortcutForMedia -mediaPath $outFile -sourceUrl $SourceUrl -state $State
    if ($choice.DeleteRaw -and ($videoPath -ne $outFile)) { Remove-Item -LiteralPath $videoPath -Force -ErrorAction SilentlyContinue }
    elseif (-not $choice.DeleteRaw) { Write-UrlShortcutForMedia -mediaPath $videoPath -sourceUrl $SourceUrl -state $State }
    Write-Host "[成片完成] $outFile" -ForegroundColor Green
    return $true
}

