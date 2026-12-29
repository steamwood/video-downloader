# ============================================================================
# Shared Windows Helpers: Unified Sweep-Line Zero-Overlap Bilingual ASS Engine
# ============================================================================
function Convert-SrtTimeToMs([string]$t) {
    if ($t -match '^(\d+):(\d{2}):(\d{2})[,\.](\d{1,3})$') {
        $ms = $Matches[4].PadRight(3, '0')
        return ([int]$Matches[1] * 3600000L) + ([int]$Matches[2] * 60000L) + ([int]$Matches[3] * 1000L) + [int]$ms
    }
    return 0L
}

function Format-AssTime([long]$ms) {
    if ($ms -lt 0) { $ms = 0 }
    $cs = [int][Math]::Round($ms / 10.0)
    $h  = [int][Math]::Floor($cs / 360000); $cs = $cs % 360000
    $m  = [int][Math]::Floor($cs / 6000);   $cs = $cs % 6000
    $s  = [int][Math]::Floor($cs / 100);    $c  = $cs % 100
    return ('{0}:{1:D2}:{2:D2}.{3:D2}' -f $h, $m, $s, $c)
}

function Parse-SrtFile([string]$srtPath) {
    $raw = [System.IO.File]::ReadAllText($srtPath, [System.Text.UTF8Encoding]::new($false))
    $raw = $raw.TrimStart([char]0xFEFF) -replace "`r`n", "`n" -replace "`r", "`n"
    $rawCues = [System.Collections.Generic.List[object]]::new()

    foreach ($blk in ($raw -split "\n\n+")) {
        $lines = @($blk -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
        if ($lines.Count -lt 2) { continue }
        $timeIdx = -1
        for ($i = 0; $i -lt [Math]::Min(2, $lines.Count); $i++) {
            if ($lines[$i] -match '(\d+:\d{2}:\d{2}[,\.]\d{1,3})\s*-->\s*(\d+:\d{2}:\d{2}[,\.]\d{1,3})') { $timeIdx = $i; break }
        }
        if ($timeIdx -lt 0 -or $timeIdx + 1 -ge $lines.Count) { continue }
        $startMs = Convert-SrtTimeToMs $Matches[1]
        $endMs   = Convert-SrtTimeToMs $Matches[2]
        if ($endMs -le $startMs) { continue }

        $textLines = [System.Collections.Generic.List[string]]::new()
        for ($j = $timeIdx + 1; $j -lt $lines.Count; $j++) {
            $clean = (($lines[$j] -replace '<[^>]+>', '') -replace '\\h', ' ' -replace '&amp;', '&' -replace '&lt;', '<' -replace '&gt;', '>' -replace '&quot;', '"' -replace '&#39;', "'" -replace '&nbsp;', ' ').Trim()
            if ($clean -ne '') { $textLines.Add($clean) }
        }
        if ($textLines.Count -gt 0) { $rawCues.Add([PSCustomObject]@{ StartMs = $startMs; EndMs = $endMs; Lines = $textLines }) }
    }

    # Deduplicate YouTube rolling auto-caption overlap lines and micro-glitches
    $cleaned = [System.Collections.Generic.List[object]]::new()
    foreach ($cue in $rawCues) {
        $curLines = [System.Collections.Generic.List[string]]::new($cue.Lines)
        if ($cleaned.Count -gt 0) {
            $prev = $cleaned[$cleaned.Count - 1]
            if (($curLines -join "`n") -eq ($prev.Lines -join "`n") -and ($cue.StartMs - $prev.EndMs) -le 150) {
                if ($cue.EndMs -gt $prev.EndMs) { $prev.EndMs = $cue.EndMs }
                continue
            }
            if (($cue.EndMs - $cue.StartMs) -lt 45 -and $curLines.Count -eq 1 -and $prev.Lines.Contains($curLines[0])) { continue }
            if ($curLines.Count -ge 2 -and $prev.Lines.Count -ge 1 -and $curLines[0] -eq $prev.Lines[$prev.Lines.Count - 1] -and ($cue.StartMs - $prev.EndMs) -le 180) {
                $curLines.RemoveAt(0)
            }
        }
        if ($curLines.Count -gt 0) { $cleaned.Add([PSCustomObject]@{ StartMs = $cue.StartMs; EndMs = $cue.EndMs; Lines = $curLines }) }
    }
    return @($cleaned)
}

function Normalize-SubtitleTrackCues(
    [object[]]$cues,
    [bool]$doSlice = $false,
    [long]$winStartMs = 0L,
    [long]$winEndMs = [long]::MaxValue,
    [long]$shiftMs = 0L
) {
    $sliced = [System.Collections.Generic.List[object]]::new()
    foreach ($c in $cues) {
        if ($null -eq $c -or $null -eq $c.Lines -or $c.Lines.Count -eq 0) { continue }
        $s = [long]$c.StartMs; $e = [long]$c.EndMs
        if ($doSlice) {
            $s = [Math]::Max($s, $winStartMs)
            $e = [Math]::Min($e, $winEndMs)
            if (($e - $s) -lt 20L) { continue }
            $s = [Math]::Max(0L, $s + $shiftMs)
            $e = [Math]::Max($s + 20L, $e + $shiftMs)
        }
        if ($e -le $s) { continue }
        $sliced.Add([PSCustomObject]@{ StartMs = $s; EndMs = $e; Lines = [System.Collections.Generic.List[string]]::new($c.Lines) })
    }
    if ($sliced.Count -eq 0) { return @() }

    $ordered = @($sliced | Sort-Object StartMs, EndMs)
    $norm = [System.Collections.Generic.List[object]]::new()
    foreach ($c in $ordered) {
        $txtKey = ($c.Lines -join "`n")
        if ($norm.Count -gt 0) {
            $prev = $norm[$norm.Count - 1]
            if ($c.StartMs -lt $prev.EndMs) {
                if ($txtKey -eq ($prev.Lines -join "`n")) {
                    if ($c.EndMs -gt $prev.EndMs) { $prev.EndMs = $c.EndMs }
                    continue
                }
                if (($c.StartMs - $prev.StartMs) -ge 40L) {
                    $prev.EndMs = $c.StartMs
                    if (($prev.EndMs - $prev.StartMs) -lt 40L) { $norm.RemoveAt($norm.Count - 1) }
                } else {
                    foreach ($ln in $c.Lines) {
                        if (-not $prev.Lines.Contains($ln)) { $prev.Lines.Add($ln) }
                    }
                    if ($c.EndMs -gt $prev.EndMs) { $prev.EndMs = $c.EndMs }
                    continue
                }
            }
        }
        $norm.Add($c)
    }
    return @($norm)
}

function Build-MergedAssFile(
    [string]$primarySrt,
    [string]$secondarySrt,
    [string]$outAssPath,
    [int]$videoW,
    [int]$videoH,
    [double]$fontScale = 1.0,
    [double]$clipStartSec = -1.0,
    [double]$clipEndSec = -1.0,
    [double]$shiftSec = 0.0
) {
    if ($videoH -gt $videoW) {
        $playX = 1080; $playY = [int][Math]::Round(1080.0 * $videoH / [Math]::Max(1, $videoW))
        $priSize = [int][Math]::Round(50 * $fontScale); $secSize = [int][Math]::Round(36 * $fontScale)
        $marginLR = 54; $baseMarginV = 88
    } else {
        $playY = 1080; $playX = [int][Math]::Round(1080.0 * $videoW / [Math]::Max(1, $videoH))
        $priSize = [int][Math]::Round(54 * $fontScale); $secSize = [int][Math]::Round(38 * $fontScale)
        $marginLR = 48; $baseMarginV = 34
    }

    $hasDual    = (-not [string]::IsNullOrWhiteSpace($secondarySrt) -and (Test-Path -LiteralPath $secondarySrt))
    $doSlice    = ($clipStartSec -ge 0.0 -or $clipEndSec -gt 0.0 -or $shiftSec -ne 0.0)
    $winStartMs = if ($clipStartSec -ge 0.0) { [long][Math]::Round($clipStartSec * 1000.0) } else { 0L }
    $winEndMs   = if ($clipEndSec -gt 0.0)   { [long][Math]::Round($clipEndSec * 1000.0) }   else { [long]::MaxValue }
    $shiftMs    = [long][Math]::Round($shiftSec * 1000.0)

    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.AppendLine('[Script Info]')
    [void]$sb.AppendLine('ScriptType: v4.00+')
    [void]$sb.AppendLine("PlayResX: $playX")
    [void]$sb.AppendLine("PlayResY: $playY")
    [void]$sb.AppendLine('WrapStyle: 0')
    [void]$sb.AppendLine('ScaledBorderAndShadow: yes')
    [void]$sb.AppendLine('Collisions: Normal')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('[V4+ Styles]')
    [void]$sb.AppendLine('Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding')
    [void]$sb.AppendLine("Style: SubPrimary,Microsoft YaHei,$priSize,&H00FFFFFF,&H000000FF,&H00000000,&H80000000,-1,0,0,0,100,100,0,0,1,2.8,1.4,2,$marginLR,$marginLR,$baseMarginV,1")
    [void]$sb.AppendLine("Style: SubSecondary,Microsoft YaHei,$secSize,&H007AE8FF,&H000000FF,&H00000000,&H80000000,0,0,0,0,100,100,0,0,1,2.2,1.2,2,$marginLR,$marginLR,$baseMarginV,1")
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('[Events]')
    [void]$sb.AppendLine('Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text')

    $priRaw  = @(Parse-SrtFile $primarySrt)
    $priNorm = @(Normalize-SubtitleTrackCues -cues $priRaw -doSlice $doSlice -winStartMs $winStartMs -winEndMs $winEndMs -shiftMs $shiftMs)
    $secNorm = if ($hasDual) {
        $secRaw = @(Parse-SrtFile $secondarySrt)
        @(Normalize-SubtitleTrackCues -cues $secRaw -doSlice $doSlice -winStartMs $winStartMs -winEndMs $winEndMs -shiftMs $shiftMs)
    } else { @() }

    if ($secNorm.Count -eq 0) {
        foreach ($c in $priNorm) {
            $txt = ($c.Lines -join '\N').Replace('{', '\{').Replace('}', '\}')
            [void]$sb.AppendLine("Dialogue: 0,$(Format-AssTime $c.StartMs),$(Format-AssTime $c.EndMs),SubPrimary,,0,0,0,,$txt")
        }
        [System.IO.File]::WriteAllText($outAssPath, $sb.ToString(), [System.Text.UTF8Encoding]::new($true))
        return
    }

    # O((N+M) log(N+M)) timeline sweep-line: merge both languages into ONE unified non-overlapping Layer-0 layout box
    # using standard ASS v4+ {\rSubSecondary} tag so multi-line wrapping can NEVER overlap!
    $events = [System.Collections.Generic.List[object]]::new()
    foreach ($c in $priNorm) {
        $events.Add([PSCustomObject]@{ Time = $c.StartMs; Delta = 1;  Track = 1; Cue = $c })
        $events.Add([PSCustomObject]@{ Time = $c.EndMs;   Delta = -1; Track = 1; Cue = $c })
    }
    foreach ($c in $secNorm) {
        $events.Add([PSCustomObject]@{ Time = $c.StartMs; Delta = 1;  Track = 2; Cue = $c })
        $events.Add([PSCustomObject]@{ Time = $c.EndMs;   Delta = -1; Track = 2; Cue = $c })
    }
    $sortedEv = @($events | Sort-Object Time, Delta)

    $curPri = $null; $curSec = $null
    $merged = [System.Collections.Generic.List[object]]::new()
    $idx = 0; $evCnt = $sortedEv.Count
    while ($idx -lt $evCnt) {
        $t = $sortedEv[$idx].Time
        while ($idx -lt $evCnt -and $sortedEv[$idx].Time -eq $t) {
            $ev = $sortedEv[$idx]
            if ($ev.Track -eq 1) {
                if ($ev.Delta -eq -1) { if ([object]::ReferenceEquals($curPri, $ev.Cue)) { $curPri = $null } }
                else                  { $curPri = $ev.Cue }
            } else {
                if ($ev.Delta -eq -1) { if ([object]::ReferenceEquals($curSec, $ev.Cue)) { $curSec = $null } }
                else                  { $curSec = $ev.Cue }
            }
            $idx++
        }
        if ($idx -ge $evCnt) { break }
        $tNext = $sortedEv[$idx].Time
        if (($tNext - $t) -lt 40L -or ($null -eq $curPri -and $null -eq $curSec)) { continue }

        if ($null -ne $curPri -and $null -ne $curSec) {
            $pTxt = ($curPri.Lines -join '\N').Replace('{', '\{').Replace('}', '\}')
            $sTxt = ($curSec.Lines -join '\N').Replace('{', '\{').Replace('}', '\}')
            $style = 'SubPrimary'
            $aText = "$pTxt\N{\rSubSecondary}$sTxt"
        } elseif ($null -ne $curPri) {
            $style = 'SubPrimary'
            $aText = ($curPri.Lines -join '\N').Replace('{', '\{').Replace('}', '\}')
        } else {
            $style = 'SubSecondary'
            $aText = ($curSec.Lines -join '\N').Replace('{', '\{').Replace('}', '\}')
        }

        if ($merged.Count -gt 0) {
            $prevM = $merged[$merged.Count - 1]
            if ($prevM.Style -eq $style -and $prevM.Text -eq $aText -and ($t - $prevM.EndMs) -le 60L) {
                $prevM.EndMs = $tNext
                continue
            }
        }
        $merged.Add([PSCustomObject]@{ StartMs = $t; EndMs = $tNext; Style = $style; Text = $aText })
    }

    foreach ($m in $merged) {
        [void]$sb.AppendLine("Dialogue: 0,$(Format-AssTime $m.StartMs),$(Format-AssTime $m.EndMs),$($m.Style),,0,0,0,,$($m.Text)")
    }
    [System.IO.File]::WriteAllText($outAssPath, $sb.ToString(), [System.Text.UTF8Encoding]::new($true))
}

