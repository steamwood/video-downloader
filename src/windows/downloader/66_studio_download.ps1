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

