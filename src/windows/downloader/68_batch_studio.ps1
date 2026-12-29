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

function New-TrackPickerView([scriptblock]$onApply, [scriptblock]$onCancel, [string]$applyText = '应用到此链接', [string]$cancelText = '返回列表') {
    $panel = New-Object System.Windows.Forms.TableLayoutPanel
    $panel.Dock = 'Fill'
    $panel.BackColor = [System.Drawing.Color]::FromArgb(248, 249, 251)
    $panel.ColumnCount = 1; $panel.RowCount = 4
    [void]$panel.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$panel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    [void]$panel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$panel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    [void]$panel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))

    $bPad = New-Object System.Windows.Forms.Padding((Scale-Px 8), (Scale-Px 3), (Scale-Px 8), (Scale-Px 3))

    # Top bar inside embedded view
    $topRow = New-Object System.Windows.Forms.TableLayoutPanel
    $topRow.Dock = 'Fill'; $topRow.AutoSize = $true; $topRow.ColumnCount = 2; $topRow.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, (Scale-Px 8))
    [void]$topRow.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
    [void]$topRow.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))

    $btnBack = New-Object System.Windows.Forms.Button; $btnBack.Text = '返回列表'; $btnBack.AutoSize = $true; $btnBack.Padding = $bPad
    $btnBack.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 2), (Scale-Px 12), 0)

    $hdr = New-Object System.Windows.Forms.FlowLayoutPanel; $hdr.Dock = 'Fill'; $hdr.FlowDirection = 'TopDown'; $hdr.AutoSize = $true
    $lblT = New-Object System.Windows.Forms.Label; $lblT.AutoSize = $true
    $lblT.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10, [System.Drawing.FontStyle]::Bold); $lblT.ForeColor = [System.Drawing.Color]::FromArgb(25, 35, 50)
    $lblU = New-Object System.Windows.Forms.Label; $lblU.AutoSize = $true; $lblU.ForeColor = [System.Drawing.Color]::FromArgb(95, 105, 120); $lblU.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.8)
    $hdr.Controls.AddRange(@($lblT, $lblU))
    $topRow.Controls.Add($btnBack, 0, 0); $topRow.Controls.Add($hdr, 1, 0)
    $panel.Controls.Add($topRow, 0, 0)

    # Center Video + Audio Split Panel
    $split = New-Object System.Windows.Forms.TableLayoutPanel
    $split.Dock = 'Fill'; $split.ColumnCount = 1; $split.RowCount = 2
    [void]$split.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$split.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 58)))
    [void]$split.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 42)))

    $grpV = New-Object System.Windows.Forms.GroupBox
    $grpV.Text = '视频 (0)'
    $grpV.Dock = 'Fill'; $grpV.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 8), (Scale-Px 6), (Scale-Px 8), (Scale-Px 8)); $grpV.ForeColor = [System.Drawing.Color]::FromArgb(30, 60, 110)

    $gridV = New-StyledGrid @(
        @{ Name = 'Qual';  Header = '画质'; Weight = 32 },
        @{ Name = 'Codec'; Header = '编码'; Weight = 36 },
        @{ Name = 'Size';  Header = '大小'; Fit = $true; MinW = 86 },
        @{ Name = 'Rate';  Header = '码率'; Fit = $true; MinW = 68 },
        @{ Name = 'Fid';   Header = 'ID';   Fit = $true; MinW = 64 }
    )
    $grpV.Controls.Add($gridV)

    $grpA = New-Object System.Windows.Forms.GroupBox
    $grpA.Text = '音频 (0)'
    $grpA.Dock = 'Fill'; $grpA.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 8), (Scale-Px 6), (Scale-Px 8), (Scale-Px 8)); $grpA.ForeColor = [System.Drawing.Color]::FromArgb(30, 60, 110)

    $gridA = New-StyledGrid @(
        @{ Name = 'Desc'; Header = '音轨'; Weight = 60 },
        @{ Name = 'Ext';  Header = '格式'; Fit = $true; MinW = 58 },
        @{ Name = 'Size'; Header = '大小'; Fit = $true; MinW = 86 },
        @{ Name = 'Rate'; Header = '码率'; Fit = $true; MinW = 68 },
        @{ Name = 'Fid';  Header = 'ID';   Fit = $true; MinW = 64 }
    )
    $grpA.Controls.Add($gridA)

    $split.Controls.Add($grpV, 0, 0); $split.Controls.Add($grpA, 0, 1)
    $panel.Controls.Add($split, 0, 1)

    # Quick Buttons Bar
    $qBar = New-Object System.Windows.Forms.FlowLayoutPanel; $qBar.Dock = 'Fill'; $qBar.AutoSize = $true; $qBar.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 6), 0, (Scale-Px 4))
    $btnBestH264 = New-Object System.Windows.Forms.Button; $btnBestH264.Text = '最佳 H.264'; $btnBestH264.AutoSize = $true; $btnBestH264.Padding = $bPad
    $btnBestH265 = New-Object System.Windows.Forms.Button; $btnBestH265.Text = '最佳 H.265/AV1'; $btnBestH265.AutoSize = $true; $btnBestH265.Padding = $bPad
    $btnOnlyVid  = New-Object System.Windows.Forms.Button; $btnOnlyVid.Text  = '只要画面'; $btnOnlyVid.AutoSize = $true; $btnOnlyVid.Padding = $bPad
    $btnOnlyAud  = New-Object System.Windows.Forms.Button; $btnOnlyAud.Text  = '只要声音'; $btnOnlyAud.AutoSize = $true; $btnOnlyAud.Padding = $bPad
    $chkMp3      = New-Object System.Windows.Forms.CheckBox; $chkMp3.Text = '转 MP3'; $chkMp3.AutoSize = $true; $chkMp3.Margin = New-Object System.Windows.Forms.Padding((Scale-Px 10), (Scale-Px 6), 0, 0)
    $qBar.Controls.AddRange(@($btnBestH264, $btnBestH265, $btnOnlyVid, $btnOnlyAud, $chkMp3))
    $panel.Controls.Add($qBar, 0, 2)

    # Bottom Bar
    $bot = New-Object System.Windows.Forms.TableLayoutPanel; $bot.Dock = 'Fill'; $bot.AutoSize = $true; $bot.ColumnCount = 2; $bot.Margin = New-Object System.Windows.Forms.Padding(0, (Scale-Px 6), 0, 0)
    [void]$bot.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$bot.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
    $lblPick = New-Object System.Windows.Forms.Label; $lblPick.Dock = 'Fill'; $lblPick.TextAlign = 'MiddleLeft'; $lblPick.ForeColor = [System.Drawing.Color]::FromArgb(30, 60, 110); $lblPick.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.2, [System.Drawing.FontStyle]::Bold)
    $rBtns = New-Object System.Windows.Forms.FlowLayoutPanel; $rBtns.Dock = 'Fill'; $rBtns.FlowDirection = 'RightToLeft'; $rBtns.WrapContents = $false; $rBtns.AutoSize = $true
    $btnCan = New-Object System.Windows.Forms.Button; $btnCan.Text = $cancelText; $btnCan.Size = New-Object System.Drawing.Size((Scale-Px 96), (Scale-Px 38))
    $btnApp = New-Object System.Windows.Forms.Button; $btnApp.Text = $applyText; $btnApp.Size = New-Object System.Drawing.Size((Scale-Px 148), (Scale-Px 38))
    $btnApp.BackColor = [System.Drawing.Color]::FromArgb(25, 118, 210); $btnApp.ForeColor = [System.Drawing.Color]::White; $btnApp.FlatStyle = 'Flat'; $btnApp.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5, [System.Drawing.FontStyle]::Bold)
    $rBtns.Controls.AddRange(@($btnCan, $btnApp))
    $bot.Controls.Add($lblPick, 0, 0); $bot.Controls.Add($rBtns, 1, 0)
    $panel.Controls.Add($bot, 0, 3)

    # Single-selection sync per grid (clicking a row selects only that row)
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
    }.GetNewClosure())
    $btnBestH265.Add_Click({
        $hit = $false
        foreach ($r in $gridV.Rows) { $m = (-not $hit -and $r.Tag.CodecFamily -in @('H265', 'AV1')); $r.Cells[0].Value = $m; if ($m) { $hit = $true } }
        if (-not $hit -and $gridV.Rows.Count -gt 0) { $gridV.Rows[0].Cells[0].Value = $true }
        for ($i = 0; $i -lt $gridA.Rows.Count; $i++) { $gridA.Rows[$i].Cells[0].Value = ($i -eq 0) }
        & $syncPick
    }.GetNewClosure())
    $btnOnlyVid.Add_Click({
        $anyV = $false
        foreach ($r in $gridV.Rows) { if ([bool]$r.Cells[0].Value) { $anyV = $true; break } }
        if (-not $anyV -and $gridV.Rows.Count -gt 0) { $gridV.Rows[0].Cells[0].Value = $true }
        foreach ($r in $gridA.Rows) { $r.Cells[0].Value = $false }
        & $syncPick
    }.GetNewClosure())
    $btnOnlyAud.Add_Click({
        foreach ($r in $gridV.Rows) { $r.Cells[0].Value = $false }
        for ($i = 0; $i -lt $gridA.Rows.Count; $i++) { $gridA.Rows[$i].Cells[0].Value = ($i -eq 0) }
        & $syncPick
    }.GetNewClosure())
    $chkMp3.Add_CheckedChanged($syncPick)

    $buildSelection = {
        $vPick = ($gridV.Rows | Where-Object { [bool]$_.Cells[0].Value } | Select-Object -First 1)
        $aPick = ($gridA.Rows | Where-Object { [bool]$_.Cells[0].Value } | Select-Object -First 1)
        $vObj  = if ($vPick) { $vPick.Tag } else { $null }
        $aObj  = if ($aPick) { $aPick.Tag } else { $null }
        if ($null -eq $vObj -and $null -eq $aObj) { return $null }

        $spec = ''; $sum = ''; $isAudOnly = $false; $isVidOnly = $false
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
        return [PSCustomObject]@{
            FormatSpec           = $spec
            ReplaceEmbeddedAudio = ($vObj -and $vObj.HasAudio -and $aObj -and $aObj.CodecRaw -ne 'embedded')
            Summary              = $sum
            IsAudioOnly          = $isAudOnly
            IsVideoOnly          = $isVidOnly
            AudioMp3             = ($isAudOnly -and $chkMp3.Checked)
            NeedsAudioExtract    = ($isAudOnly -and $aObj -and $aObj.CodecRaw -eq 'embedded')
        }
    }.GetNewClosure()

    $loadData = {
        param($parsed, [string]$site, [string]$url, $existingTrack)
        $meta = @(); if ($parsed.Uploader) { $meta += "作者: $($parsed.Uploader)" }; if ($parsed.Duration) { $meta += "时长: $($parsed.Duration)" }
        $lblT.Text = "[$site] $($parsed.Title)$(if ($meta.Count -gt 0) { "   ($($meta -join ' | '))" })"
        $lblU.Text = $url
        $grpV.Text = "视频 ($($parsed.Videos.Count))"
        $grpA.Text = "音频 ($($parsed.Audios.Count))"
        $gridV.Rows.Clear()
        $gridA.Rows.Clear()

        $wantVId = ''; $wantAId = ''
        $hasExisting = ($null -ne $existingTrack -and -not [string]::IsNullOrWhiteSpace([string]$existingTrack.FormatSpec))
        if ($hasExisting) {
            $sp = ([string]$existingTrack.FormatSpec).Split('+')
            if ($existingTrack.IsAudioOnly) { $wantAId = $sp[0] }
            elseif ($sp.Count -ge 2) { $wantVId = $sp[0]; $wantAId = $sp[1] }
            else { $wantVId = $sp[0] }
        }
        for ($i = 0; $i -lt $parsed.Videos.Count; $i++) {
            $v = $parsed.Videos[$i]
            $sel = if ($hasExisting) { ($v.FormatId -eq $wantVId) } else { ($i -eq 0) }
            $ri = $gridV.Rows.Add($sel, $v.DisplayQuality, $v.CodecDesc, $v.SizeText, $v.BitrateText, $v.FormatId)
            $gridV.Rows[$ri].Tag = $v
            $gridV.Rows[$ri].Cells['Codec'].ToolTipText = "编码: $($v.CodecRaw) | 协议: $($v.Protocol) | 格式: $($v.Ext)"
        }
        for ($i = 0; $i -lt $parsed.Audios.Count; $i++) {
            $a = $parsed.Audios[$i]
            $sel = if ($hasExisting) { ($a.FormatId -eq $wantAId) } else { ($i -eq 0) }
            $tagA = if ($i -eq 0) { "[最高] $($a.CodecDesc)" } else { $a.CodecDesc }
            $ri = $gridA.Rows.Add($sel, $tagA, $a.Ext, $a.SizeText, $a.BitrateText, $a.FormatId)
            $gridA.Rows[$ri].Tag = $a
            $gridA.Rows[$ri].Cells['Desc'].ToolTipText = "编码: $($a.CodecRaw) | 协议: $($a.Protocol)"
        }
        $chkMp3.Checked = [bool]($hasExisting -and $existingTrack.AudioMp3)
        & $syncPick
    }.GetNewClosure()

    $btnBack.Add_Click({ & $onCancel }.GetNewClosure())
    $btnCan.Add_Click({ & $onCancel }.GetNewClosure())
    $btnApp.Add_Click({
        $picked = & $buildSelection
        if ($picked) { & $onApply $picked }
    }.GetNewClosure())

    return [PSCustomObject]@{
        Panel    = $panel
        GridV    = $gridV
        GridA    = $gridA
        BtnBack  = $btnBack
        BtnApply = $btnApp
        BtnCancel = $btnCan
        Load     = $loadData
    }
}

function Show-TrackPickerDialog($parsed, [string]$site, [string]$url) {
    Initialize-WinForms
    $form = New-StyledForm "选视频和音频 - $site" 1100 720 880 580
    $form.Padding = New-Object System.Windows.Forms.Padding((Scale-Px 14), (Scale-Px 12), (Scale-Px 14), (Scale-Px 12))
    $chosen = [ref]$null
    $view = New-TrackPickerView -applyText '确定' -cancelText '取消' `
        -onApply  { param($p); $chosen.Value = $p; $form.DialogResult = 'OK'; $form.Close() }.GetNewClosure() `
        -onCancel { $form.DialogResult = 'Cancel'; $form.Close() }.GetNewClosure()
    $view.BtnBack.Visible = $false
    $form.Controls.Add($view.Panel)
    & $view.Load $parsed $site $url $null
    $ok = ($form.ShowDialog() -eq 'OK')
    $form.Dispose()
    if ($ok) { return $chosen.Value }
    return $null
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
    $lblSubHdr = New-Object System.Windows.Forms.Label; $lblSubHdr.AutoSize = $true
    $lblSubHdr.ForeColor = if ($script:BiliAccount -and $script:BiliAccount.IsLogin -eq $false) { [System.Drawing.Color]::FromArgb(190, 40, 40) } else { [System.Drawing.Color]::FromArgb(85, 95, 110) }
    $lblSubHdr.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.8)
    $lblSubHdr.Text = "保存到：$($state.DownloadDir)   |   B站：$(if ($script:BiliAccount) { $script:BiliAccount.ShortTag } else { '未核验' })"
    $hdr.Controls.AddRange(@($lblTitle, $lblSubHdr))
    $root.Controls.Add($hdr, 0, 0)

    # Center Host Panel (switches cleanly between 3-Tab Studio and In-Window Track Picker — zero popup-on-popup!)
    $centerHost = New-Object System.Windows.Forms.Panel
    $centerHost.Dock = 'Fill'
    $root.Controls.Add($centerHost, 0, 1)

    # 3-Tab Studio
    $tabs = New-Object System.Windows.Forms.TabControl
    $tabs.Dock = 'Fill'; $tabs.Padding = New-Object System.Drawing.Point((Scale-Px 14), (Scale-Px 6))
    $tabs.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5)

    $tabUrls = New-Object System.Windows.Forms.TabPage; $tabUrls.Text = "1. 链接列表 ($total)"; $tabUrls.BackColor = [System.Drawing.Color]::FromArgb(248, 249, 251)
    $tabQual = New-Object System.Windows.Forms.TabPage; $tabQual.Text = "2. 画质规则";           $tabQual.BackColor = [System.Drawing.Color]::FromArgb(248, 249, 251); $tabQual.AutoScroll = $true
    $tabSub  = New-Object System.Windows.Forms.TabPage; $tabSub.Text  = "3. 字幕";               $tabSub.BackColor  = [System.Drawing.Color]::FromArgb(248, 249, 251); $tabSub.AutoScroll  = $true
    [void]$tabs.TabPages.AddRange(@($tabUrls, $tabQual, $tabSub))
    $centerHost.Controls.Add($tabs)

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
    $btnPickTrack = New-Object System.Windows.Forms.Button; $btnPickTrack.Text = '单独选轨'; $btnPickTrack.AutoSize = $true; $btnPickTrack.Padding = $bPad
    $btnPickTrack.BackColor = [System.Drawing.Color]::FromArgb(230, 242, 255); $btnPickTrack.ForeColor = [System.Drawing.Color]::FromArgb(15, 75, 160); $btnPickTrack.FlatStyle = 'Flat'
    $btnResetTrack = New-Object System.Windows.Forms.Button; $btnResetTrack.Text = '恢复默认'; $btnResetTrack.AutoSize = $true; $btnResetTrack.Padding = $bPad
    $btnProbeTitles = New-Object System.Windows.Forms.Button; $btnProbeTitles.Text = '获取标题'; $btnProbeTitles.AutoSize = $true; $btnProbeTitles.Padding = $bPad
    $lblBatchNotice = New-Object System.Windows.Forms.Label; $lblBatchNotice.AutoSize = $true; $lblBatchNotice.Visible = $false
    $lblBatchNotice.ForeColor = [System.Drawing.Color]::FromArgb(190, 40, 40); $lblBatchNotice.Margin = New-Object System.Windows.Forms.Padding((Scale-Px 8), (Scale-Px 6), 0, 0)
    $uBar.Controls.AddRange(@($btnUAll, $btnUNone, $btnUInv, $btnPickTrack, $btnResetTrack, $btnProbeTitles, $lblBatchNotice))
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

    # Embedded In-Window Track Picker (replaces nested modal dialog)
    $activePickerRow = [ref]$null
    $pickerViewRef = [ref]$null
    $closePickerView = {
        $activePickerRow.Value = $null
        if ($pickerViewRef.Value) { $pickerViewRef.Value.Panel.Visible = $false }
        $tabs.Visible = $true
        $bottomBar.Visible = $true
    }.GetNewClosure()

    $pickerView = New-TrackPickerView -applyText '应用到此链接' -cancelText '取消返回' `
        -onApply {
            param($picked)
            $row = $activePickerRow.Value
            if ($row -and $picked) {
                $row.Tag.CustomTrack = $picked
                $row.Cells['Track'].Value = $picked.Summary
                $row.Cells[0].Value = $true
                & $refreshBatch
            }
            & $closePickerView
        }.GetNewClosure() `
        -onCancel { & $closePickerView }.GetNewClosure()
    $pickerViewRef.Value = $pickerView
    $pickerView.Panel.Visible = $false
    $centerHost.Controls.Add($pickerView.Panel)

    $form.KeyPreview = $true
    $form.Add_KeyDown({
        param($s, $e)
        if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Escape -and $pickerView.Panel.Visible) {
            & $closePickerView
            $e.Handled = $true
            $e.SuppressKeyPress = $true
        }
    }.GetNewClosure())

    $openTrackPickerForRow = {
        param($row)
        if ($null -eq $row) { return }
        $lblBatchNotice.Visible = $false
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
            $lblBatchNotice.Text = "未能解析该链接轨道，请检查网络、代理或 Cookie 后重试"
            $lblBatchNotice.Visible = $true
            return
        }
        $activePickerRow.Value = $row
        & $pickerView.Load $item.Parsed $item.Site $item.Url $item.CustomTrack
        $tabs.Visible = $false
        $bottomBar.Visible = $false
        $pickerView.Panel.Visible = $true
        $pickerView.Panel.BringToFront()
    }.GetNewClosure()

    # In Batch URL grid: single-click selects row safely; checkbox toggles inclusion; double-click or explicit button opens in-window track picker!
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
        if ($null -eq $r) {
            $lblBatchNotice.Text = '请先选中列表中的某一行链接'
            $lblBatchNotice.Visible = $true
            return
        }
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

