# ============================================================================
# 7. Shared WinForms UI Helpers & Visual Pickers
# ============================================================================
$script:DpiScale = 1.0

function Initialize-WinForms {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    [System.Windows.Forms.Application]::EnableVisualStyles()
    try {
        if (-not ([System.Management.Automation.PSTypeName]'Win32DpiHelper').Type) {
            Add-Type -TypeDefinition 'using System.Runtime.InteropServices; public static class Win32DpiHelper { [DllImport("user32.dll")] public static extern bool SetProcessDPIAware(); }'
        }
        [void][Win32DpiHelper]::SetProcessDPIAware()
    } catch {}
    try {
        $g = [System.Drawing.Graphics]::FromHwnd([IntPtr]::Zero)
        $script:DpiScale = [Math]::Max(1.0, ($g.DpiX / 96.0))
        $g.Dispose()
    } catch {
        $script:DpiScale = 1.0
    }
}

function Scale-Px([int]$px) {
    return [int][Math]::Round($px * $script:DpiScale)
}

function New-StyledForm([string]$title, [int]$width, [int]$height, [int]$minW, [int]$minH) {
    $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $w  = [Math]::Min((Scale-Px $width),  [int]([Math]::Floor($wa.Width  * 0.92)))
    $h  = [Math]::Min((Scale-Px $height), [int]([Math]::Floor($wa.Height * 0.90)))
    $mw = [Math]::Min((Scale-Px $minW),   $w)
    $mh = [Math]::Min((Scale-Px $minH),   $h)

    $form = New-Object System.Windows.Forms.Form
    $form.Text = $title
    $form.Size = New-Object System.Drawing.Size($w, $h)
    $form.MinimumSize = New-Object System.Drawing.Size($mw, $mh)
    $form.StartPosition = 'CenterScreen'
    $form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5)
    $form.BackColor = [System.Drawing.Color]::FromArgb(248, 249, 251)
    if (Test-Path -LiteralPath $IconFile) {
        try { $form.Icon = New-Object System.Drawing.Icon($IconFile) } catch {}
    }
    $form.TopMost = $true
    $form.Add_Shown({ $form.TopMost = $false; $form.Activate() })
    return $form
}

function New-StyledGrid($columnsSpec) {
    $grid = New-Object System.Windows.Forms.DataGridView
    $grid.Dock = 'Fill'
    $grid.AllowUserToAddRows = $false
    $grid.AllowUserToDeleteRows = $false
    $grid.AllowUserToResizeRows = $false
    $grid.RowHeadersVisible = $false
    $grid.SelectionMode = 'FullRowSelect'
    $grid.MultiSelect = $false
    $grid.BackgroundColor = [System.Drawing.Color]::White
    $grid.BorderStyle = 'FixedSingle'
    $grid.GridColor = [System.Drawing.Color]::FromArgb(230, 234, 240)
    $grid.AlternatingRowsDefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(247, 250, 253)
    $grid.DefaultCellStyle.SelectionBackColor = [System.Drawing.Color]::FromArgb(214, 234, 255)
    $grid.DefaultCellStyle.SelectionForeColor = [System.Drawing.Color]::FromArgb(20, 35, 55)
    $grid.DefaultCellStyle.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 4), (Scale-Px 2), (Scale-Px 4), (Scale-Px 2))
    $grid.RowTemplate.Height = Scale-Px 30
    $grid.ColumnHeadersHeight = Scale-Px 34
    $grid.ColumnHeadersHeightSizeMode = 'DisableResizing'
    $grid.EnableHeadersVisualStyles = $false
    $grid.ColumnHeadersDefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(236, 242, 248)
    $grid.ColumnHeadersDefaultCellStyle.ForeColor = [System.Drawing.Color]::FromArgb(30, 45, 65)
    $grid.ColumnHeadersDefaultCellStyle.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5, [System.Drawing.FontStyle]::Bold)
    $grid.AutoSizeColumnsMode = 'Fill'

    $colChk = New-Object System.Windows.Forms.DataGridViewCheckBoxColumn
    $colChk.HeaderText = '选'
    $colChk.AutoSizeMode = 'None'
    $colChk.Width = Scale-Px 42
    $colChk.MinimumWidth = Scale-Px 38
    $colChk.Resizable = 'False'
    $colChk.ReadOnly = $false
    [void]$grid.Columns.Add($colChk)

    foreach ($def in $columnsSpec) {
        $c = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
        $c.Name = $def.Name; $c.HeaderText = $def.Header
        $c.ReadOnly = $true; $c.SortMode = 'NotSortable'
        if ($def.Fit) {
            $c.AutoSizeMode = 'AllCells'
            $c.MinimumWidth = Scale-Px $(if ($def.MinW) { $def.MinW } else { 64 })
        } else {
            $c.AutoSizeMode = 'Fill'
            $c.FillWeight = $def.Weight
        }
        [void]$grid.Columns.Add($c)
    }
    return $grid
}

function Bind-GridCheckboxToggle($grid, [scriptblock]$onChanged) {
    $grid.Add_CellClick({
        param($sender, $e)
        if ($e.RowIndex -lt 0 -or $e.ColumnIndex -eq 0) { return }
        $cell = $sender.Rows[$e.RowIndex].Cells[0]
        $cell.Value = -not ([bool]$cell.Value)
        $sender.EndEdit() | Out-Null
        & $onChanged
    }.GetNewClosure())
    $grid.Add_CurrentCellDirtyStateChanged({
        param($sender, $e)
        if ($sender.IsCurrentCellDirty) {
            $sender.CommitEdit([System.Windows.Forms.DataGridViewDataErrorContexts]::Commit) | Out-Null
            & $onChanged
        }
    }.GetNewClosure())
}

# ============================================================================
# 7B. Subtitle Parser, Bilingual ASS Builder & Unified Download Studio GUI
# ============================================================================
function Get-SubtitleLangLabel([string]$code, [string]$rawName) {
    $map = @{
        'zh-hans' = '简体中文'; 'zh-cn' = '简体中文'; 'zh' = '简体中文'; 'ai-zh' = '中文 (AI)'
        'zh-hant' = '繁体中文'; 'zh-tw' = '繁体中文 (台湾)'; 'zh-hk' = '繁体中文 (香港)'
        'en' = '英语'; 'en-us' = '英语 (美式)'; 'en-gb' = '英语 (英式)'; 'en-orig' = '英语 (原声)'; 'ai-en' = '英语 (AI)'
        'ja' = '日语'; 'ja-jp' = '日语'; 'ai-ja' = '日语 (AI)'
        'ko' = '韩语'; 'ko-kr' = '韩语'; 'ai-ko' = '韩语 (AI)'
        'fr' = '法语'; 'ai-fr' = '法语 (AI)'
        'de' = '德语'; 'ai-de' = '德语 (AI)'
        'es' = '西班牙语'; 'ai-es' = '西班牙语 (AI)'
        'ru' = '俄语'; 'ai-ru' = '俄语 (AI)'
        'pt' = '葡萄牙语'; 'ai-pt' = '葡萄牙语 (AI)'
        'it' = '意大利语'; 'ai-it' = '意大利语 (AI)'
        'ar' = '阿拉伯语'; 'ai-ar' = '阿拉伯语 (AI)'
        'th' = '泰语'; 'ai-th' = '泰语 (AI)'
        'id' = '印尼语'; 'ai-id' = '印尼语 (AI)'
        'vi' = '越南语'; 'ai-vi' = '越南语 (AI)'
    }
    $lc = $code.ToLowerInvariant()
    if ($map.ContainsKey($lc)) { return $map[$lc] }
    if (-not [string]::IsNullOrWhiteSpace($rawName)) { return $rawName }
    return $code
}

function Get-SubtitleLangPriority([string]$code, [string]$source) {
    $lc = $code.ToLowerInvariant()
    $base = if     ($lc -in @('zh-hans', 'zh-cn', 'zh'))                           { 10 }
            elseif ($lc -like 'zh-hans*' -or $lc -like 'zh-cn*')                   { 12 }
            elseif ($lc -eq 'ai-zh')                                               { 16 }
            elseif ($lc -in @('zh-hant', 'zh-tw', 'zh-hk') -or $lc -like 'zh*')    { 20 }
            elseif ($lc -in @('en', 'en-orig', 'en-us', 'en-gb'))                  { 30 }
            elseif ($lc -like 'en*')                                               { 33 }
            elseif ($lc -eq 'ai-en')                                               { 36 }
            elseif ($lc -in @('ja', 'ja-jp') -or $lc -like 'ja*')                  { 40 }
            elseif ($lc -eq 'ai-ja')                                               { 46 }
            elseif ($lc -in @('ko', 'ko-kr') -or $lc -like 'ko*')                  { 50 }
            elseif ($lc -eq 'ai-ko')                                               { 56 }
            elseif ($lc -match '^(ai-)?(fr|de|es|ru|pt|it)\b')                     { 70 }
            else                                                                   { 100 }
    if ($source -eq 'auto') { $base += 500 }
    return $base
}

function Get-AvailableSubtitleTracks($infoJson) {
    $tracks = [System.Collections.Generic.List[object]]::new()
    foreach ($pair in @(@{ Dict = $infoJson.subtitles; Source = 'official'; Tag = '官方/人工' }, @{ Dict = $infoJson.automatic_captions; Source = 'auto'; Tag = '自动/机翻' })) {
        if (-not $pair.Dict) { continue }
        foreach ($prop in $pair.Dict.PSObject.Properties) {
            $code = [string]$prop.Name
            if ($code -ieq 'danmaku' -or $code -ieq 'live_chat') { continue }
            $fmts = @($prop.Value)
            $exts = @($fmts | ForEach-Object { [string]$_.ext } | Where-Object { $_ })
            if ($exts.Count -gt 0 -and @($exts | Where-Object { $_ -notin @('xml', 'live_chat') }).Count -eq 0) { continue }
            $rawName = ''
            foreach ($f in $fmts) { if ($f.name) { $rawName = [string]$f.name; break } }
            $label = Get-SubtitleLangLabel $code $rawName
            $tag   = if ($pair.Source -eq 'official' -and $code -like 'ai-*') { '平台AI' } else { $pair.Tag }
            $prio  = Get-SubtitleLangPriority $code $pair.Source
            $tracks.Add([PSCustomObject]@{
                Code        = $code
                Source      = $pair.Source
                SourceTag   = $tag
                LangLabel   = $label
                Priority    = $prio
                DisplayText = "$label [$tag] ($code)"
            })
        }
    }
    return @($tracks | Sort-Object Priority, Code)
}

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
            $clean = ($lines[$j] -replace '<[^>]+>', '') -replace '&amp;', '&' -replace '&lt;', '<' -replace '&gt;', '>' -replace '&quot;', '"' -replace '&#39;', "'" -replace '&nbsp;', ' '
            $clean = $clean.Trim()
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
    return $cleaned
}

function Get-VideoDimensions([string]$videoPath) {
    $r = Invoke-ExeFirstLine $FfprobeExe @('-v', 'error', '-select_streams', 'v:0', '-show_entries', 'stream=width,height', '-of', 'csv=p=0:s=x', $videoPath)
    if ($r.FirstLine -match '^(\d+)x(\d+)$') { return [PSCustomObject]@{ Width = [int]$Matches[1]; Height = [int]$Matches[2] } }
    return [PSCustomObject]@{ Width = 1920; Height = 1080 }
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

function Test-HasDualNvenc {
    return (@(Get-AvailableEncoders | Where-Object { $_.Id -eq 'hevc_nvenc_dual' }).Count -gt 0)
}

function Test-SupportsDualSegmentBurn($encObj) {
    if ($null -eq $encObj) { return $false }
    return ((Test-HasDualNvenc) -and ($encObj.Id -in @('hevc_nvenc_dual', 'h264_nvenc')))
}

function Get-AvailableEncoders {
    if ($null -ne $script:AvailableEncoders) { return $script:AvailableEncoders }
    $list = [System.Collections.Generic.List[object]]::new()

    if (Test-Path -LiteralPath $FfmpegExe) {
        $probeBase = @('-hide_banner', '-loglevel', 'error', '-f', 'lavfi', '-i', 'color=c=black:s=256x256:d=0.1', '-frames:v', '2')

        # 1. NVIDIA NVENC (probe Dual-NVENC HEVC -> Single-NVENC HEVC -> H.264 NVENC)
        $hasNvenc = $false; $hasDualHevc = $false
        & $FfmpegExe @($probeBase + @('-c:v','hevc_nvenc','-preset','p2','-split_encode_mode','forced','-rc','vbr','-cq','23','-b:v','0','-pix_fmt','yuv420p','-f','null','-')) 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) {
            $hasNvenc = $true; $hasDualHevc = $true
            $list.Add([PSCustomObject]@{ Id = 'hevc_nvenc_dual'; IsGpu = $true; Label = '极速双芯 GPU：NVIDIA HEVC 双引擎（H.265，最快且省体积）'; Short = '双NVENC' })
        }
        if (-not $hasDualHevc) {
            & $FfmpegExe @($probeBase + @('-c:v','hevc_nvenc','-preset','p2','-rc','vbr','-cq','23','-b:v','0','-pix_fmt','yuv420p','-f','null','-')) 2>$null | Out-Null
            if ($LASTEXITCODE -eq 0) {
                $hasNvenc = $true
                $list.Add([PSCustomObject]@{ Id = 'hevc_nvenc'; IsGpu = $true; Label = '省空间 GPU：NVIDIA HEVC (H.265 高画质小体积)'; Short = 'NVENC' })
            }
        }
        & $FfmpegExe @($probeBase + @('-c:v','h264_nvenc','-preset','p2','-rc','vbr','-cq','21','-b:v','0','-pix_fmt','yuv420p','-f','null','-')) 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) {
            $hasNvenc = $true
            $list.Add([PSCustomObject]@{ Id = 'h264_nvenc'; IsGpu = $true; Label = '高兼容 GPU：NVIDIA H.264 极速档（全设备/老剪辑软件通吃）'; Short = 'NVENC' })
        }

        # 2. Intel QSV / AMD AMF (probe if no NVIDIA discrete GPU present)
        if (-not $hasNvenc) {
            & $FfmpegExe @($probeBase + @('-c:v','hevc_qsv','-global_quality','23','-pix_fmt','nv12','-f','null','-')) 2>$null | Out-Null
            if ($LASTEXITCODE -eq 0) {
                $list.Add([PSCustomObject]@{ Id = 'hevc_qsv'; IsGpu = $true; Label = 'GPU 加速：Intel QSV HEVC 核显编码 (H.265 省体积)'; Short = 'QSV' })
            }
            & $FfmpegExe @($probeBase + @('-c:v','h264_qsv','-global_quality','21','-pix_fmt','nv12','-f','null','-')) 2>$null | Out-Null
            if ($LASTEXITCODE -eq 0) {
                $list.Add([PSCustomObject]@{ Id = 'h264_qsv'; IsGpu = $true; Label = 'GPU 加速：Intel QSV H.264 核显编码 (高兼容)'; Short = 'QSV' })
            }
            & $FfmpegExe @($probeBase + @('-c:v','hevc_amf','-quality','balanced','-rc','cqp','-qp_i','23','-qp_p','23','-pix_fmt','yuv420p','-f','null','-')) 2>$null | Out-Null
            if ($LASTEXITCODE -eq 0) {
                $list.Add([PSCustomObject]@{ Id = 'hevc_amf'; IsGpu = $true; Label = 'GPU 加速：AMD AMF HEVC (H.265 省体积)'; Short = 'AMF' })
            }
            & $FfmpegExe @($probeBase + @('-c:v','h264_amf','-quality','balanced','-rc','cqp','-qp_i','21','-qp_p','21','-pix_fmt','yuv420p','-f','null','-')) 2>$null | Out-Null
            if ($LASTEXITCODE -eq 0) {
                $list.Add([PSCustomObject]@{ Id = 'h264_amf'; IsGpu = $true; Label = 'GPU 加速：AMD AMF H.264 (高兼容)'; Short = 'AMF' })
            }
        }
    }

    $list.Add([PSCustomObject]@{ Id = 'libx264'; IsGpu = $false; Label = 'CPU 软件压制（libx264，全电脑通用/最稳兜底）'; Short = 'CPU' })
    $script:AvailableEncoders = @($list)
    return $script:AvailableEncoders
}

function Get-AudioCodecName([string]$videoPath) {
    $r = Invoke-ExeFirstLine $FfprobeExe @('-v', 'error', '-select_streams', 'a:0', '-show_entries', 'stream=codec_name', '-of', 'csv=p=0', $videoPath)
    return $r.FirstLine.ToLowerInvariant()
}

function Get-EncoderFfmpegArgs([string]$encoderId, [int]$qualityTier, [switch]$SingleEngineWorker) {
    switch ($encoderId) {
        'hevc_nvenc_dual' {
            $cq = @(23, 19, 27)[$qualityTier]
            $splitMode = if ($SingleEngineWorker) { 'disabled' } else { 'forced' }
            if ($qualityTier -eq 1) {
                return @('-c:v', 'hevc_nvenc', '-preset', 'p5', '-tune', 'hq', '-split_encode_mode', $splitMode, '-rc', 'vbr', '-cq', "$cq", '-b:v', '0', '-tag:v', 'hvc1', '-pix_fmt', 'yuv420p')
            }
            return @('-c:v', 'hevc_nvenc', '-preset', 'p2', '-split_encode_mode', $splitMode, '-rc', 'vbr', '-cq', "$cq", '-b:v', '0', '-tag:v', 'hvc1', '-pix_fmt', 'yuv420p')
        }
        'hevc_nvenc' {
            $cq = @(23, 19, 27)[$qualityTier]
            if ($qualityTier -eq 1) {
                return @('-c:v', 'hevc_nvenc', '-preset', 'p5', '-tune', 'hq', '-rc', 'vbr', '-cq', "$cq", '-b:v', '0', '-tag:v', 'hvc1', '-pix_fmt', 'yuv420p')
            }
            return @('-c:v', 'hevc_nvenc', '-preset', 'p2', '-rc', 'vbr', '-cq', "$cq", '-b:v', '0', '-tag:v', 'hvc1', '-pix_fmt', 'yuv420p')
        }
        'h264_nvenc' {
            $cq = @(21, 17, 25)[$qualityTier]
            if ($qualityTier -eq 1) {
                return @('-c:v', 'h264_nvenc', '-preset', 'p5', '-tune', 'hq', '-rc', 'vbr', '-cq', "$cq", '-b:v', '0', '-pix_fmt', 'yuv420p')
            }
            return @('-c:v', 'h264_nvenc', '-preset', 'p2', '-rc', 'vbr', '-cq', "$cq", '-b:v', '0', '-pix_fmt', 'yuv420p')
        }
        'hevc_qsv' {
            $q = @(23, 19, 27)[$qualityTier]
            return @('-c:v', 'hevc_qsv', '-preset', 'medium', '-global_quality', "$q", '-tag:v', 'hvc1', '-pix_fmt', 'nv12')
        }
        'h264_qsv' {
            $q = @(21, 17, 25)[$qualityTier]
            return @('-c:v', 'h264_qsv', '-preset', 'medium', '-global_quality', "$q", '-pix_fmt', 'nv12')
        }
        'hevc_amf' {
            $q = @(23, 19, 27)[$qualityTier]; $qual = @('balanced', 'quality', 'speed')[$qualityTier]
            return @('-c:v', 'hevc_amf', '-quality', $qual, '-rc', 'cqp', '-qp_i', "$q", '-qp_p', "$q", '-tag:v', 'hvc1', '-pix_fmt', 'yuv420p')
        }
        'h264_amf' {
            $q = @(21, 17, 25)[$qualityTier]; $qual = @('balanced', 'quality', 'speed')[$qualityTier]
            return @('-c:v', 'h264_amf', '-quality', $qual, '-rc', 'cqp', '-qp_i', "$q", '-qp_p', "$q", '-pix_fmt', 'yuv420p')
        }
        default {
            $crf = @(19, 16, 23)[$qualityTier]; $preset = @('fast', 'medium', 'veryfast')[$qualityTier]
            return @('-c:v', 'libx264', '-preset', $preset, '-crf', "$crf", '-pix_fmt', 'yuv420p')
        }
    }
}

function Show-DownloadStudioGui($parsed, $tracks, $entries, [string]$playlistTitle, [string]$site, $state) {
    Initialize-WinForms
    $encoders  = @(Get-AvailableEncoders)
    $isMultiP  = ($entries -and $entries.Count -gt 1)
    $epTotal   = if ($isMultiP) { $entries.Count } else { 1 }
    $hasSubs   = ($tracks -and $tracks.Count -gt 0)
    $offCnt    = @($tracks | Where-Object { $_.Source -eq 'official' }).Count
    $autoCnt   = @($tracks | Where-Object { $_.Source -eq 'auto' }).Count

    $form = New-StyledForm "下载工作台 - $site" 1180 820 960 680

    $root = New-Object System.Windows.Forms.TableLayoutPanel
    $root.Dock = 'Fill'; $root.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 14), (Scale-Px 12), (Scale-Px 14), (Scale-Px 12))
    $root.ColumnCount = 1; $root.RowCount = 3
    [void]$root.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    [void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    $form.Controls.Add($root)

    # ---- Top Header Banner ----
    $hdr = New-Object System.Windows.Forms.FlowLayoutPanel
    $hdr.Dock = 'Fill'; $hdr.FlowDirection = 'TopDown'; $hdr.AutoSize = $true; $hdr.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, (Scale-Px 8))

    $lblTitle = New-Object System.Windows.Forms.Label
    $lblTitle.AutoSize = $true; $lblTitle.MaximumSize = New-Object System.Drawing.Size(($form.ClientSize.Width - (Scale-Px 48)), 0)
    $lblTitle.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10.5, [System.Drawing.FontStyle]::Bold)
    $lblTitle.ForeColor = [System.Drawing.Color]::FromArgb(25, 35, 50)
    $displayTitle = if ($isMultiP -and -not [string]::IsNullOrWhiteSpace($playlistTitle)) { $playlistTitle } else { $parsed.Title }
    $meta = @()
    if ($isMultiP)        { $meta += "共 $epTotal P / 集" }
    if ($parsed.Uploader) { $meta += "作者: $($parsed.Uploader)" }
    if ($parsed.Duration) { $meta += "时长: $($parsed.Duration)" }
    $lblTitle.Text = "$displayTitle$(if ($meta.Count -gt 0) { "   ($($meta -join ' | '))" })"
    $hdr.Controls.Add($lblTitle)

    if ($site -eq 'Bilibili' -and $script:BiliAccount) {
        $lblAuth = New-Object System.Windows.Forms.Label
        $lblAuth.AutoSize = $true; $lblAuth.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.8)
        $extraNote = ''
        if ($parsed.MaxQualityRank -gt 0 -and $parsed.MaxQualityRank -le 720) {
            $extraNote = if ($script:BiliAccount.IsLogin -eq $true) { '  |  原片最高 720P' }
                         else { '  |  未登录（最高 720P，返回按 K 登录）' }
        }
        $lblAuth.Text = "B站账号：$($script:BiliAccount.ShortTag)$extraNote"
        $lblAuth.ForeColor = if ($script:BiliAccount.IsLogin -eq $false) { [System.Drawing.Color]::FromArgb(190, 40, 40) } else { [System.Drawing.Color]::FromArgb(30, 120, 60) }
        $hdr.Controls.Add($lblAuth)
    }
    $root.Controls.Add($hdr, 0, 0)

    # ---- Center 3-Tab Studio ----
    $tabs = New-Object System.Windows.Forms.TabControl
    $tabs.Dock = 'Fill'
    $tabs.Padding = New-Object System.Drawing.Point((Scale-Px 14), (Scale-Px 6))
    $tabs.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5)

    $tabFmt = New-Object System.Windows.Forms.TabPage
    $tabFmt.Text = "1. 画质 ($($parsed.Videos.Count) 视频 / $($parsed.Audios.Count) 音频)"
    $tabFmt.BackColor = [System.Drawing.Color]::FromArgb(248, 249, 251)

    $tabSub = New-Object System.Windows.Forms.TabPage
    $tabSub.Text = if ($hasSubs) { "2. 字幕 ($($tracks.Count))" } else { "2. 字幕 (无)" }
    $tabSub.BackColor = [System.Drawing.Color]::FromArgb(248, 249, 251)

    $tabEp = New-Object System.Windows.Forms.TabPage
    $tabEp.Text = if ($isMultiP) { "3. 选集 ($epTotal 集)" } else { "3. 选集" }
    $tabEp.BackColor = [System.Drawing.Color]::FromArgb(248, 249, 251)

    [void]$tabs.TabPages.Add($tabFmt)
    [void]$tabs.TabPages.Add($tabSub)
    [void]$tabs.TabPages.Add($tabEp)
    $root.Controls.Add($tabs, 0, 1)

    # ================= TAB 1: 画质与格式 =================
    $fmtLayout = New-Object System.Windows.Forms.TableLayoutPanel
    $fmtLayout.Dock = 'Fill'; $fmtLayout.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 10), (Scale-Px 8), (Scale-Px 10), (Scale-Px 8))
    $fmtLayout.ColumnCount = 1; $fmtLayout.RowCount = 3
    [void]$fmtLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    foreach ($rs in @(@('Percent', 57), @('Percent', 43), @('AutoSize', 0))) {
        [void]$fmtLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::$($rs[0]), $rs[1])))
    }
    $tabFmt.Controls.Add($fmtLayout)

    $grpVideo = New-Object System.Windows.Forms.GroupBox
    $grpVideo.Text = "视频"
    $grpVideo.Dock = 'Fill'; $grpVideo.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 8), (Scale-Px 6), (Scale-Px 8), (Scale-Px 8))
    $grpVideo.ForeColor = [System.Drawing.Color]::FromArgb(30, 60, 110)

    $gridVideo = New-StyledGrid @(
        @{ Name = 'Quality'; Header = '画质'; Weight = 48 },
        @{ Name = 'Codec';   Header = '编码'; Weight = 52 },
        @{ Name = 'Size';    Header = '大小'; Fit = $true; MinW = 86 },
        @{ Name = 'Bitrate'; Header = '码率'; Fit = $true; MinW = 72 },
        @{ Name = 'Id';      Header = 'ID';   Fit = $true; MinW = 72 }
    )
    $defV = 0
    for ($i = 0; $i -lt $parsed.Videos.Count; $i++) { if ($parsed.Videos[$i].CodecFamily -eq 'H264') { $defV = $i; break } }
    for ($i = 0; $i -lt $parsed.Videos.Count; $i++) {
        $v = $parsed.Videos[$i]
        $br = if ($v.BitrateKbps -gt 0) { "$($v.BitrateKbps)k" } else { '-' }
        $ri = $gridVideo.Rows.Add(($i -eq $defV), $v.DisplayQuality, $v.CodecDesc, $v.SizeText, $br, $v.FormatId)
        $gridVideo.Rows[$ri].Tag = $v
        $gridVideo.Rows[$ri].Cells['Codec'].ToolTipText = "编码: $($v.CodecRaw) | 格式: $($v.Ext)"
    }
    $grpVideo.Controls.Add($gridVideo)
    $fmtLayout.Controls.Add($grpVideo, 0, 0)

    $grpAudio = New-Object System.Windows.Forms.GroupBox
    $grpAudio.Text = "音频"
    $grpAudio.Dock = 'Fill'; $grpAudio.Padding = New-Object System.Windows.Forms.Padding(8, 6, 8, 8)
    $grpAudio.ForeColor = [System.Drawing.Color]::FromArgb(30, 60, 110)

    $gridAudio = New-StyledGrid @(
        @{ Name = 'Codec';   Header = '音轨'; Weight = 100 },
        @{ Name = 'Ext';     Header = '格式'; Fit = $true; MinW = 64 },
        @{ Name = 'Size';    Header = '大小'; Fit = $true; MinW = 86 },
        @{ Name = 'Bitrate'; Header = '码率'; Fit = $true; MinW = 72 },
        @{ Name = 'Id';      Header = 'ID';   Fit = $true; MinW = 72 }
    )
    for ($i = 0; $i -lt $parsed.Audios.Count; $i++) {
        $a = $parsed.Audios[$i]
        $lbl = "$(if ($i -eq 0) { '[最高] ' })$($a.CodecDesc)$(if ($a.Lang) { " ($($a.Lang))" })"
        $br = if ($a.BitrateKbps -gt 0) { "$($a.BitrateKbps)k" } else { '-' }
        $ri = $gridAudio.Rows.Add(($i -eq 0), $lbl, $a.Ext, $a.SizeText, $br, $a.FormatId)
        $gridAudio.Rows[$ri].Tag = $a
        $gridAudio.Rows[$ri].Cells['Codec'].ToolTipText = "编码: $($a.CodecRaw) | 格式: $($a.Ext)"
    }
    $grpAudio.Controls.Add($gridAudio)
    $fmtLayout.Controls.Add($grpAudio, 0, 1)

    $fmtTools = New-Object System.Windows.Forms.FlowLayoutPanel; $fmtTools.Dock = 'Fill'; $fmtTools.AutoSize = $true; $fmtTools.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 6), 0, (Scale-Px 2))
    $bPad = New-Object System.Windows.Forms.Padding((Scale-Px 8), (Scale-Px 3), (Scale-Px 8), (Scale-Px 3))
    $btnH264  = New-Object System.Windows.Forms.Button; $btnH264.Text = '最佳 H.264'; $btnH264.AutoSize = $true; $btnH264.Padding = $bPad
    $btnH265  = New-Object System.Windows.Forms.Button; $btnH265.Text = '最佳 H.265/AV1'; $btnH265.AutoSize = $true; $btnH265.Padding = $bPad
    $btnVidOnly = New-Object System.Windows.Forms.Button; $btnVidOnly.Text = '只要画面'; $btnVidOnly.AutoSize = $true; $btnVidOnly.Padding = $bPad
    $btnAudio = New-Object System.Windows.Forms.Button; $btnAudio.Text = '只要声音'; $btnAudio.AutoSize = $true; $btnAudio.Padding = $bPad
    $btnClear = New-Object System.Windows.Forms.Button; $btnClear.Text = '清空'; $btnClear.AutoSize = $true; $btnClear.Padding = $bPad
    $chkAudioMp3 = New-Object System.Windows.Forms.CheckBox; $chkAudioMp3.Text = '只要声音时转 MP3'; $chkAudioMp3.AutoSize = $true; $chkAudioMp3.Margin = New-Object System.Windows.Forms.Padding((Scale-Px 14), (Scale-Px 6), 0, 0)
    $fmtTools.Controls.AddRange(@($btnH264, $btnH265, $btnVidOnly, $btnAudio, $btnClear, $chkAudioMp3))
    $fmtLayout.Controls.Add($fmtTools, 0, 2)

    # ================= TAB 2: 字幕 =================
    $tabSub.AutoScroll = $true
    $subLayout = New-Object System.Windows.Forms.TableLayoutPanel
    $subLayout.Dock = 'Top'; $subLayout.AutoSize = $true; $subLayout.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 16), (Scale-Px 14), (Scale-Px 16), (Scale-Px 14))
    $subLayout.ColumnCount = 1; $subLayout.RowCount = 4
    [void]$subLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    for ($i = 0; $i -lt 4; $i++) {
        [void]$subLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    }
    $tabSub.Controls.Add($subLayout)

    $chkSubEnable = New-Object System.Windows.Forms.CheckBox
    $chkSubEnable.AutoSize = $true
    $chkSubEnable.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10, [System.Drawing.FontStyle]::Bold)
    $chkSubEnable.ForeColor = if ($hasSubs) { [System.Drawing.Color]::FromArgb(20, 95, 180) } else { [System.Drawing.Color]::Gray }
    $chkSubEnable.Text = if ($hasSubs) { "加字幕（共 $($tracks.Count) 条：官方 $offCnt，自动 $autoCnt）" } else { "没有可用字幕" }
    $chkSubEnable.Enabled = $hasSubs
    $chkSubEnable.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, (Scale-Px 10))
    $subLayout.Controls.Add($chkSubEnable, 0, 0)

    $subQuickBar = New-Object System.Windows.Forms.FlowLayoutPanel; $subQuickBar.Dock = 'Fill'; $subQuickBar.AutoSize = $true; $subQuickBar.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, (Scale-Px 12))
    $lblSubQ = New-Object System.Windows.Forms.Label; $lblSubQ.Text = '快捷:'; $lblSubQ.AutoSize = $true; $lblSubQ.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 6), (Scale-Px 8), 0)
    $btnZhEn   = New-Object System.Windows.Forms.Button; $btnZhEn.Text = '中英双语'; $btnZhEn.AutoSize = $true; $btnZhEn.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 8), (Scale-Px 3), (Scale-Px 8), (Scale-Px 3)); $btnZhEn.Enabled = $hasSubs
    $btnZhJa   = New-Object System.Windows.Forms.Button; $btnZhJa.Text = '中日双语'; $btnZhJa.AutoSize = $true; $btnZhJa.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 8), (Scale-Px 3), (Scale-Px 8), (Scale-Px 3)); $btnZhJa.Enabled = $hasSubs
    $btnZhOnly = New-Object System.Windows.Forms.Button; $btnZhOnly.Text = '只加中文'; $btnZhOnly.AutoSize = $true; $btnZhOnly.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 8), (Scale-Px 3), (Scale-Px 8), (Scale-Px 3)); $btnZhOnly.Enabled = $hasSubs
    $btnSubOff = New-Object System.Windows.Forms.Button; $btnSubOff.Text = '关闭'; $btnSubOff.AutoSize = $true; $btnSubOff.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 8), (Scale-Px 3), (Scale-Px 8), (Scale-Px 3)); $btnSubOff.Enabled = $hasSubs
    $subQuickBar.Controls.AddRange(@($lblSubQ, $btnZhEn, $btnZhJa, $btnZhOnly, $btnSubOff))
    $subLayout.Controls.Add($subQuickBar, 0, 1)

    $grpSub = New-Object System.Windows.Forms.GroupBox
    $grpSub.Text = '字幕设置'
    $grpSub.Dock = 'Fill'; $grpSub.AutoSize = $true; $grpSub.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 14), (Scale-Px 10), (Scale-Px 14), (Scale-Px 12))
    $grpSub.ForeColor = [System.Drawing.Color]::FromArgb(30, 60, 110)

    $subTbl = New-Object System.Windows.Forms.TableLayoutPanel
    $subTbl.Dock = 'Fill'; $subTbl.AutoSize = $true; $subTbl.ColumnCount = 2; $subTbl.RowCount = 6
    [void]$subTbl.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
    [void]$subTbl.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    for ($i = 0; $i -lt 6; $i++) { [void]$subTbl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize))) }

    function Add-SubRow($rowIdx, [string]$lblText, $ctrl) {
        $l = New-Object System.Windows.Forms.Label
        $l.Text = $lblText; $l.AutoSize = $true; $l.Anchor = 'Left'
        $l.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 8), (Scale-Px 14), (Scale-Px 8))
        $l.ForeColor = [System.Drawing.Color]::FromArgb(35, 45, 60)
        $ctrl.Dock = 'Fill'; $ctrl.Margin = New-Object System.Windows.Forms.Padding((Scale-Px 4), (Scale-Px 6), (Scale-Px 4), (Scale-Px 6))
        $subTbl.Controls.Add($l, 0, $rowIdx); $subTbl.Controls.Add($ctrl, 1, $rowIdx)
    }

    $cmbPri = New-Object System.Windows.Forms.ComboBox; $cmbPri.DropDownStyle = 'DropDownList'
    $cmbSec = New-Object System.Windows.Forms.ComboBox; $cmbSec.DropDownStyle = 'DropDownList'
    [void]$cmbSec.Items.Add('不加副字幕')
    if ($hasSubs) {
        foreach ($t in $tracks) { [void]$cmbPri.Items.Add($t.DisplayText); [void]$cmbSec.Items.Add($t.DisplayText) }
        # Default bilingual selection: Primary = Chinese, Secondary = English (or Japanese)
        $defPriIdx = -1; $bestPriSc = 9999
        for ($i = 0; $i -lt $tracks.Count; $i++) {
            $lc = ([string]$tracks[$i].Code).ToLowerInvariant(); $src = [string]$tracks[$i].Source
            if ($lc -notmatch '^(ai-)?zh($|-)') { continue }
            $sc = if ($src -ne 'auto') {
                if ($lc -in @('zh-hans','zh-cn','zh')) { 10 } elseif ($lc -like 'zh-hans*' -or $lc -like 'zh-cn*') { 12 } elseif ($lc -like 'ai-zh*') { 16 } else { 20 }
            } else {
                if ($lc -in @('zh-hans','zh-cn','zh')) { 30 } elseif ($lc -like 'zh-hans*' -or $lc -like 'zh-cn*') { 32 } else { 38 }
            }
            if ($sc -lt $bestPriSc) { $bestPriSc = $sc; $defPriIdx = $i }
        }
        if ($defPriIdx -lt 0) { $defPriIdx = 0 }
        $cmbPri.SelectedIndex = $defPriIdx

        $defSecCombo = 0; $bestSecSc = 9999
        $priLc = ([string]$tracks[$defPriIdx].Code).ToLowerInvariant()
        $priIsZh = ($priLc -match '^(ai-)?zh($|-)')
        for ($k = 0; $k -lt $tracks.Count; $k++) {
            if ($k -eq $defPriIdx) { continue }
            $lc = ([string]$tracks[$k].Code).ToLowerInvariant(); $src = [string]$tracks[$k].Source
            $isEn = ($lc -match '^(ai-)?en($|-)'); $isJa = ($lc -match '^(ai-)?(ja|jpn)($|-)')
            $sc = 9999
            if ($priIsZh) {
                if ($isEn)     { $sc = if ($src -ne 'auto') { if ($lc -in @('en','en-orig','en-us','en-gb')) { 10 } else { 14 } } elseif ($lc -eq 'en-orig') { 30 } elseif ($lc -in @('en','en-us','en-gb')) { 50 } else { 54 } }
                elseif ($isJa) { $sc = if ($src -ne 'auto') { if ($lc -in @('ja','ja-orig','ja-jp')) { 18 } else { 22 } } elseif ($lc -eq 'ja-orig') { 32 } elseif ($lc -in @('ja','ja-jp')) { 60 } else { 64 } }
            } elseif ($priLc -match '^(ai-)?en($|-)' -and $isJa) {
                $sc = if ($src -ne 'auto') { 10 } elseif ($lc -eq 'ja-orig') { 20 } else { 30 }
            } elseif ($priLc -match '^(ai-)?(ja|jpn)($|-)' -and $isEn) {
                $sc = if ($src -ne 'auto') { 10 } elseif ($lc -eq 'en-orig') { 20 } else { 30 }
            }
            if ($sc -lt $bestSecSc) { $bestSecSc = $sc; $defSecCombo = $k + 1 }
        }
        $cmbSec.SelectedIndex = $defSecCombo
    } else {
        [void]$cmbPri.Items.Add('无字幕')
        $cmbPri.SelectedIndex = 0
        $cmbSec.SelectedIndex = 0
    }

    $cmbBurnMode = New-Object System.Windows.Forms.ComboBox; $cmbBurnMode.DropDownStyle = 'DropDownList'
    $cmbBurnMode.Items.AddRange(@(
        '压进画面 MP4（直接显示）',
        '封装进 MKV（可开关）'
    ))
    $cmbBurnMode.SelectedIndex = 0

    $cmbFontSize = New-Object System.Windows.Forms.ComboBox; $cmbFontSize.DropDownStyle = 'DropDownList'
    $cmbFontSize.Items.AddRange(@('小', '标准', '大'))
    $cmbFontSize.SelectedIndex = 1

    $cmbCrf = New-Object System.Windows.Forms.ComboBox; $cmbCrf.DropDownStyle = 'DropDownList'
    $cmbCrf.Items.AddRange(@('均衡', '高画质', '省空间'))
    $cmbCrf.SelectedIndex = 0

    $cmbHwAccel = New-Object System.Windows.Forms.ComboBox; $cmbHwAccel.DropDownStyle = 'DropDownList'
    $defEncIdx = 0
    for ($i = 0; $i -lt $encoders.Count; $i++) {
        [void]$cmbHwAccel.Items.Add($encoders[$i].Label)
        if ($state -and $state.PreferredEncoder -and $encoders[$i].Id -eq $state.PreferredEncoder) { $defEncIdx = $i }
    }
    $cmbHwAccel.SelectedIndex = $defEncIdx

    Add-SubRow 0 '主字幕:' $cmbPri
    Add-SubRow 1 '副字幕:' $cmbSec
    Add-SubRow 2 '方式:' $cmbBurnMode
    Add-SubRow 3 '字号:' $cmbFontSize
    Add-SubRow 4 '画质:' $cmbCrf
    Add-SubRow 5 '编码器:' $cmbHwAccel
    $grpSub.Controls.Add($subTbl)
    $subLayout.Controls.Add($grpSub, 0, 2)

    $subChkPanel = New-Object System.Windows.Forms.FlowLayoutPanel; $subChkPanel.Dock = 'Fill'; $subChkPanel.AutoSize = $true; $subChkPanel.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 10), 0, (Scale-Px 6))
    $chkDelRaw   = New-Object System.Windows.Forms.CheckBox; $chkDelRaw.Text = '压完删原片'; $chkDelRaw.AutoSize = $true; $chkDelRaw.Checked = $true; $chkDelRaw.Margin = New-Object System.Windows.Forms.Padding((Scale-Px 4), (Scale-Px 3), (Scale-Px 18), (Scale-Px 3))
    $chkKeepAss  = New-Object System.Windows.Forms.CheckBox; $chkKeepAss.Text = '保留 .ass'; $chkKeepAss.AutoSize = $true; $chkKeepAss.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 3), (Scale-Px 18), (Scale-Px 3))
    $chkExtraSub = New-Object System.Windows.Forms.CheckBox; $chkExtraSub.Text = '同时下弹幕/全部字幕'; $chkExtraSub.AutoSize = $true; $chkExtraSub.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 3), 0, (Scale-Px 3))
    $subChkPanel.Controls.AddRange(@($chkDelRaw, $chkKeepAss, $chkExtraSub))
    $subLayout.Controls.Add($subChkPanel, 0, 3)

    # ================= TAB 3: 选集 =================
    $gridEp = $null
    $chkSubfolder = New-Object System.Windows.Forms.CheckBox
    $chkSubfolder.Text = '按合集建文件夹'
    $chkSubfolder.AutoSize = $true; $chkSubfolder.Checked = $true

    if ($isMultiP) {
        $epLayout = New-Object System.Windows.Forms.TableLayoutPanel
        $epLayout.Dock = 'Fill'; $epLayout.Padding = New-Object System.Windows.Forms.Padding(10, 8, 10, 8)
        $epLayout.ColumnCount = 1; $epLayout.RowCount = 3
        [void]$epLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
        [void]$epLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
        [void]$epLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
        [void]$epLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
        $tabEp.Controls.Add($epLayout)

        $epBar = New-Object System.Windows.Forms.FlowLayoutPanel; $epBar.Dock = 'Fill'; $epBar.AutoSize = $true; $epBar.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, (Scale-Px 6))
        $lblR = New-Object System.Windows.Forms.Label; $lblR.Text = '范围:'; $lblR.AutoSize = $true; $lblR.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 6), (Scale-Px 4), 0)
        $txtRange = New-Object System.Windows.Forms.TextBox; $txtRange.Width = Scale-Px 155; $txtRange.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 3), (Scale-Px 4), 0)
        $btnRange = New-Object System.Windows.Forms.Button; $btnRange.Text = '应用 (1-5,8)'; $btnRange.AutoSize = $true; $btnRange.Padding = $bPad
        $btnEpAll  = New-Object System.Windows.Forms.Button; $btnEpAll.Text = '全选'; $btnEpAll.AutoSize = $true; $btnEpAll.Padding = $bPad
        $btnEpNone = New-Object System.Windows.Forms.Button; $btnEpNone.Text = '全不选'; $btnEpNone.AutoSize = $true; $btnEpNone.Padding = $bPad
        $btnEpInv  = New-Object System.Windows.Forms.Button; $btnEpInv.Text = '反选'; $btnEpInv.AutoSize = $true; $btnEpInv.Padding = $bPad
        $lblFind = New-Object System.Windows.Forms.Label; $lblFind.Text = '  搜索:'; $lblFind.AutoSize = $true; $lblFind.Margin = New-Object System.Windows.Forms.Padding((Scale-Px 6), (Scale-Px 6), (Scale-Px 4), 0)
        $txtFind = New-Object System.Windows.Forms.TextBox; $txtFind.Width = Scale-Px 170; $txtFind.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 3), 0, 0)
        $epBar.Controls.AddRange(@($lblR, $txtRange, $btnRange, $btnEpAll, $btnEpNone, $btnEpInv, $lblFind, $txtFind))
        $epLayout.Controls.Add($epBar, 0, 0)

        $gridEp = New-StyledGrid @(
            @{ Name = 'PNum';     Header = '集数'; Fit = $true; MinW = 66 },
            @{ Name = 'EpTitle';  Header = '标题'; Weight = 100 },
            @{ Name = 'Duration'; Header = '时长'; Fit = $true; MinW = 76 }
        )
        for ($i = 0; $i -lt $epTotal; $i++) {
            $ep = $entries[$i]
            $idxNum = if ($ep.playlist_index) { [int]$ep.playlist_index } else { $i + 1 }
            $epTitle = if ($ep.title) { [string]$ep.title } else { "第 $idxNum 集" }
            $dur = if ($ep.duration) { Format-Duration $ep.duration } else { '-' }
            $ri = $gridEp.Rows.Add($true, "P$idxNum", $epTitle, $dur)
            $gridEp.Rows[$ri].Tag = $idxNum
        }
        $epLayout.Controls.Add($gridEp, 0, 1)

        $epOpt = New-Object System.Windows.Forms.FlowLayoutPanel; $epOpt.Dock = 'Fill'; $epOpt.AutoSize = $true; $epOpt.Margin = New-Object System.Windows.Forms.Padding(0, 6, 0, 0)
        $epOpt.Controls.Add($chkSubfolder)
        $epLayout.Controls.Add($epOpt, 0, 2)
    } else {
        $lblSingle = New-Object System.Windows.Forms.Label
        $lblSingle.Dock = 'Fill'; $lblSingle.TextAlign = 'MiddleCenter'
        $lblSingle.ForeColor = [System.Drawing.Color]::FromArgb(100, 110, 125)
        $lblSingle.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10)
        $lblSingle.Text = "单集视频，无需选集。"
        $tabEp.Controls.Add($lblSingle)
    }

    # ---- Shared Bottom Action Bar ----
    $bottomBar = New-Object System.Windows.Forms.TableLayoutPanel
    $bottomBar.Dock = 'Fill'; $bottomBar.AutoSize = $true; $bottomBar.ColumnCount = 2; $bottomBar.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 10), 0, 0)
    [void]$bottomBar.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$bottomBar.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))

    $lblSummary = New-Object System.Windows.Forms.Label
    $lblSummary.Dock = 'Fill'; $lblSummary.TextAlign = 'MiddleLeft'
    $lblSummary.ForeColor = [System.Drawing.Color]::FromArgb(30, 60, 110)
    $lblSummary.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.2, [System.Drawing.FontStyle]::Bold)

    $rightBtns = New-Object System.Windows.Forms.FlowLayoutPanel; $rightBtns.Dock = 'Fill'; $rightBtns.FlowDirection = 'RightToLeft'; $rightBtns.WrapContents = $false; $rightBtns.AutoSize = $true
    $btnCancel = New-Object System.Windows.Forms.Button; $btnCancel.Text = '取消'; $btnCancel.Size = New-Object System.Drawing.Size((Scale-Px 92), (Scale-Px 40)); $btnCancel.DialogResult = 'Cancel'
    $btnOk = New-Object System.Windows.Forms.Button; $btnOk.Text = '开始下载'; $btnOk.Size = New-Object System.Drawing.Size((Scale-Px 220), (Scale-Px 40))
    $btnOk.BackColor = [System.Drawing.Color]::FromArgb(25, 118, 210); $btnOk.ForeColor = [System.Drawing.Color]::White; $btnOk.FlatStyle = 'Flat'
    $btnOk.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.8, [System.Drawing.FontStyle]::Bold)
    $rightBtns.Controls.AddRange(@($btnCancel, $btnOk))

    $bottomBar.Controls.Add($lblSummary, 0, 0); $bottomBar.Controls.Add($rightBtns, 1, 0)
    $root.Controls.Add($bottomBar, 0, 2)

    # ---- Reactive State Sync ----
    $refreshAll = {
        $vc = 0; $ac = 0
        foreach ($r in $gridVideo.Rows) {
            if ([bool]$r.Cells[0].Value) { $vc++; $r.DefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(232, 245, 233) }
            else { $r.DefaultCellStyle.BackColor = [System.Drawing.Color]::Empty }
        }
        foreach ($r in $gridAudio.Rows) {
            if ([bool]$r.Cells[0].Value) { $ac++; $r.DefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(232, 245, 233) }
            else { $r.DefaultCellStyle.BackColor = [System.Drawing.Color]::Empty }
        }
        $epCnt = 1
        if ($isMultiP -and $gridEp) {
            $epCnt = 0
            foreach ($r in $gridEp.Rows) {
                if ([bool]$r.Cells[0].Value) { $epCnt++; $r.DefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(232, 245, 233) }
                else { $r.DefaultCellStyle.BackColor = [System.Drawing.Color]::Empty }
            }
        }

        $subOn = ($hasSubs -and $chkSubEnable.Checked)
        $grpSub.Enabled = $subOn
        $chkDelRaw.Enabled = $subOn
        $chkKeepAss.Enabled = $subOn
        $cmbCrf.Enabled = ($subOn -and $cmbBurnMode.SelectedIndex -eq 0)
        $cmbHwAccel.Enabled = ($subOn -and $cmbBurnMode.SelectedIndex -eq 0)

        $fmtPart = if ($vc -gt 0 -and $ac -gt 0) { "$vc 视频 + $ac 音频" }
            elseif ($vc -gt 0) { "$vc 个画面(无声)" }
            elseif ($ac -gt 0) { "$ac 个声音" }
            else { "未选" }

        $subPart = '不加字幕'
        if ($subOn -and $vc -gt 0) {
            $pTr = $tracks[$cmbPri.SelectedIndex]
            $sTr = if ($cmbSec.SelectedIndex -gt 0) { $tracks[$cmbSec.SelectedIndex - 1] } else { $null }
            if ($sTr -and $sTr.Code -eq $pTr.Code -and $sTr.Source -eq $pTr.Source) { $sTr = $null }
            $selEnc   = $encoders[$cmbHwAccel.SelectedIndex]
            $modeWord = if ($cmbBurnMode.SelectedIndex -eq 0) { "MP4·$($selEnc.Short)" } else { 'MKV' }
            $subPart = if ($sTr) { "双语($($pTr.LangLabel)+$($sTr.LangLabel)) $modeWord" } else { "字幕($($pTr.LangLabel)) $modeWord" }
        } elseif ($subOn -and $vc -eq 0) {
            $subPart = '纯音频不加字幕'
        }

        $epPart = if ($isMultiP) { "$epCnt/$epTotal 集" } else { '单集' }
        $lblSummary.Text = "$epPart  |  $fmtPart  |  $subPart"

        $canRun = (($vc -gt 0 -or $ac -gt 0) -and $epCnt -gt 0)
        $btnOk.Enabled = $canRun
        $btnOk.Text = if (-not $canRun) { '请先勾选' }
            elseif ($isMultiP) { "开始下载 ($epCnt 集)" }
            else { '开始下载' }
    }.GetNewClosure()

    Bind-GridCheckboxToggle $gridVideo $refreshAll
    Bind-GridCheckboxToggle $gridAudio $refreshAll
    if ($isMultiP -and $gridEp) { Bind-GridCheckboxToggle $gridEp $refreshAll }

    $btnH264.Add_Click({
        $picked = $false
        foreach ($r in $gridVideo.Rows) { $m = (-not $picked -and $r.Tag.CodecFamily -eq 'H264'); $r.Cells[0].Value = $m; if ($m) { $picked = $true } }
        if (-not $picked -and $gridVideo.Rows.Count -gt 0) { $gridVideo.Rows[0].Cells[0].Value = $true }
        for ($i = 0; $i -lt $gridAudio.Rows.Count; $i++) { $gridAudio.Rows[$i].Cells[0].Value = ($i -eq 0) }
        & $refreshAll
    })
    $btnH265.Add_Click({
        $picked = $false
        foreach ($r in $gridVideo.Rows) { $m = (-not $picked -and ($r.Tag.CodecFamily -in @('H265', 'AV1'))); $r.Cells[0].Value = $m; if ($m) { $picked = $true } }
        if (-not $picked -and $gridVideo.Rows.Count -gt 0) { $gridVideo.Rows[0].Cells[0].Value = $true }
        for ($i = 0; $i -lt $gridAudio.Rows.Count; $i++) { $gridAudio.Rows[$i].Cells[0].Value = ($i -eq 0) }
        & $refreshAll
    })
    $btnVidOnly.Add_Click({
        $anyV = $false
        foreach ($r in $gridVideo.Rows) { if ([bool]$r.Cells[0].Value) { $anyV = $true; break } }
        if (-not $anyV -and $gridVideo.Rows.Count -gt 0) { $gridVideo.Rows[0].Cells[0].Value = $true }
        foreach ($r in $gridAudio.Rows) { $r.Cells[0].Value = $false }
        & $refreshAll
    })
    $btnAudio.Add_Click({
        foreach ($r in $gridVideo.Rows) { $r.Cells[0].Value = $false }
        for ($i = 0; $i -lt $gridAudio.Rows.Count; $i++) { $gridAudio.Rows[$i].Cells[0].Value = ($i -eq 0) }
        & $refreshAll
    })
    $btnClear.Add_Click({
        foreach ($r in $gridVideo.Rows) { $r.Cells[0].Value = $false }
        foreach ($r in $gridAudio.Rows) { $r.Cells[0].Value = $false }
        & $refreshAll
    })

    $findSubIdx = {
        param([string]$pattern)
        for ($i = 0; $i -lt $tracks.Count; $i++) { if ($tracks[$i].Code -match $pattern) { return $i } }
        return -1
    }.GetNewClosure()

    $btnZhEn.Add_Click({
        $zi = & $findSubIdx '(?i)^(zh-hans|zh-cn|zh|ai-zh)'
        if ($zi -lt 0) { $zi = & $findSubIdx '(?i)^zh' }
        $ei = & $findSubIdx '(?i)^(en|ai-en)'
        if ($zi -ge 0) { $cmbPri.SelectedIndex = $zi }
        if ($ei -ge 0) { $cmbSec.SelectedIndex = $ei + 1; $chkSubEnable.Checked = $true; & $refreshAll }
        else { [System.Windows.Forms.MessageBox]::Show('当前视频未检测到英文字幕。', '提示', 'OK', 'Information') | Out-Null }
    })
    $btnZhJa.Add_Click({
        $zi = & $findSubIdx '(?i)^(zh-hans|zh-cn|zh|ai-zh)'
        if ($zi -lt 0) { $zi = & $findSubIdx '(?i)^zh' }
        $ji = & $findSubIdx '(?i)^(ja|ai-ja)'
        if ($zi -ge 0) { $cmbPri.SelectedIndex = $zi }
        if ($ji -ge 0) { $cmbSec.SelectedIndex = $ji + 1; $chkSubEnable.Checked = $true; & $refreshAll }
        else { [System.Windows.Forms.MessageBox]::Show('当前视频未检测到日文字幕。', '提示', 'OK', 'Information') | Out-Null }
    })
    $btnZhOnly.Add_Click({
        $zi = & $findSubIdx '(?i)^(zh-hans|zh-cn|zh|ai-zh)'
        if ($zi -lt 0) { $zi = & $findSubIdx '(?i)^zh' }
        if ($zi -ge 0) { $cmbPri.SelectedIndex = $zi; $cmbSec.SelectedIndex = 0; $chkSubEnable.Checked = $true; & $refreshAll }
        else { [System.Windows.Forms.MessageBox]::Show('当前视频未检测到中文字幕。', '提示', 'OK', 'Information') | Out-Null }
    })
    $btnSubOff.Add_Click({ $chkSubEnable.Checked = $false; & $refreshAll })
    $chkSubEnable.Add_CheckedChanged($refreshAll)
    $cmbPri.Add_SelectedIndexChanged($refreshAll)
    $cmbSec.Add_SelectedIndexChanged($refreshAll)
    $cmbBurnMode.Add_SelectedIndexChanged($refreshAll)
    $cmbHwAccel.Add_SelectedIndexChanged($refreshAll)

    if ($isMultiP -and $gridEp) {
        $btnEpAll.Add_Click({ foreach ($r in $gridEp.Rows) { if ($r.Visible) { $r.Cells[0].Value = $true } }; & $refreshAll })
        $btnEpNone.Add_Click({ foreach ($r in $gridEp.Rows) { if ($r.Visible) { $r.Cells[0].Value = $false } }; & $refreshAll })
        $btnEpInv.Add_Click({ foreach ($r in $gridEp.Rows) { if ($r.Visible) { $r.Cells[0].Value = -not ([bool]$r.Cells[0].Value) } }; & $refreshAll })
        $btnRange.Add_Click({
            $picked = @(Parse-RangeExpression $txtRange.Text $epTotal)
            if ($picked.Count -eq 0) {
                [System.Windows.Forms.MessageBox]::Show("请输入有效范围，例如：1-5,8,10-12（1 ~ $epTotal）", "提示", 'OK', 'Information') | Out-Null
                return
            }
            $set = [System.Collections.Generic.HashSet[int]]::new([int[]]$picked)
            foreach ($r in $gridEp.Rows) { $r.Cells[0].Value = $set.Contains([int]$r.Tag) }
            & $refreshAll
        })
        $txtFind.Add_TextChanged({
            $kw = $txtFind.Text.Trim()
            foreach ($r in $gridEp.Rows) {
                $r.Visible = ([string]::IsNullOrEmpty($kw) -or
                    ([string]$r.Cells['EpTitle'].Value).IndexOf($kw, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -or
                    ([string]$r.Cells['PNum'].Value).IndexOf($kw, [System.StringComparison]::OrdinalIgnoreCase) -ge 0)
            }
        })
        # Start on Episode Selection tab when given a multi-P playlist
        $tabs.SelectedTab = $tabEp
    }

    $btnOk.Add_Click({ $form.DialogResult = 'OK'; $form.Close() })
    & $refreshAll

    if ($form.ShowDialog() -ne 'OK') { $form.Dispose(); return $null }

    $priTrack = if ($hasSubs -and $chkSubEnable.Checked) { $tracks[$cmbPri.SelectedIndex] } else { $null }
    $secTrack = if ($priTrack -and $cmbSec.SelectedIndex -gt 0) { $tracks[$cmbSec.SelectedIndex - 1] } else { $null }
    if ($secTrack -and $secTrack.Code -eq $priTrack.Code -and $secTrack.Source -eq $priTrack.Source) { $secTrack = $null }

    $selectedEps = if ($isMultiP -and $gridEp) {
        @($gridEp.Rows | Where-Object { [bool]$_.Cells[0].Value } | ForEach-Object { [int]$_.Tag })
    } else { @() }

    $chosenEncoder = $encoders[$cmbHwAccel.SelectedIndex]
    if ($state -and $state.PreferredEncoder -ne $chosenEncoder.Id) {
        $state.PreferredEncoder = $chosenEncoder.Id
        Save-LauncherState $state
    }

    $result = [PSCustomObject]@{
        Videos        = @($gridVideo.Rows | Where-Object { [bool]$_.Cells[0].Value } | ForEach-Object { $_.Tag })
        Audios        = @($gridAudio.Rows | Where-Object { [bool]$_.Cells[0].Value } | ForEach-Object { $_.Tag })
        AudioMp3      = $chkAudioMp3.Checked
        IsMultiP      = $isMultiP
        EpIndices     = $selectedEps
        EpTotal       = $epTotal
        UseSubfolder  = $chkSubfolder.Checked
        SubEnabled    = ($null -ne $priTrack)
        PrimarySub    = $priTrack
        SecondarySub  = $secTrack
        HardBurn      = ($cmbBurnMode.SelectedIndex -eq 0)
        FontScale     = @(0.85, 1.0, 1.2)[$cmbFontSize.SelectedIndex]
        QualityTier   = $cmbCrf.SelectedIndex
        EncoderObj    = $chosenEncoder
        DeleteRaw     = $chkDelRaw.Checked
        KeepAss       = $chkKeepAss.Checked
        WriteExtraSub = $chkExtraSub.Checked
    }
    $form.Dispose()
    return $result
}

