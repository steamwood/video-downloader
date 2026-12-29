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

    $dims = Get-VideoDimensions $rawFile
    $vw = $dims.Width; $vh = $dims.Height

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
