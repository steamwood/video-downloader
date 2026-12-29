# ============================================================================
# 6. Media Format Translation & Parser
# ============================================================================
function Get-VideoCodecInfo([string]$vcodec) {
    if ([string]::IsNullOrWhiteSpace($vcodec) -or $vcodec -eq 'none') { return @{ Family = 'none'; Short = '无视频'; Desc = '纯音频' } }
    if ($vcodec -eq 'unknown') { return @{ Family = 'unknown'; Short = '未知'; Desc = '编码待确认' } }
    $v = $vcodec.ToLowerInvariant()
    if ($v -like 'avc1*' -or $v -like 'h264*')                              { return @{ Family = 'H264'; Short = 'H.264'; Desc = 'H.264 (兼容性最好，全设备/剪辑软件通吃)' } }
    if ($v -like 'hev1*' -or $v -like 'hvc1*' -or $v -like 'hevc*' -or $v -like 'h265*') { return @{ Family = 'H265'; Short = 'H.265'; Desc = 'H.265 (画质高、体积省一半，主流播放器支持)' } }
    if ($v -like 'av01*' -or $v -like 'av1*')                               { return @{ Family = 'AV1';  Short = 'AV1';   Desc = 'AV1 (最新编码、压缩率最高，适合新设备观看)' } }
    if ($v -like 'vp9*'  -or $v -like 'vp09*')                              { return @{ Family = 'VP9';  Short = 'VP9';   Desc = 'VP9 (YouTube常用高清编码，兼容性良好)' } }
    if ($v -like 'vp8*')                                                    { return @{ Family = 'VP8';  Short = 'VP8';   Desc = 'VP8 (旧版网页视频编码)' } }
    return @{ Family = $vcodec; Short = $vcodec; Desc = "$vcodec (其他视频编码)" }
}

function Get-AudioCodecInfo([string]$acodec, [string]$ext) {
    if ([string]::IsNullOrWhiteSpace($acodec) -or $acodec -eq 'none') { return @{ Short = '无音频'; Desc = '纯视频流' } }
    if ($acodec -eq 'unknown') { return @{ Short = '未知'; Desc = '编码待确认' } }
    $a = $acodec.ToLowerInvariant()
    if ($a -like 'flac*')                              { return @{ Short = 'FLAC';   Desc = 'FLAC 无损音质 (收藏首选)' } }
    if ($a -like 'ec-3*' -or $a -like 'ac-3*' -or $a -like 'eac3*') { return @{ Short = 'Dolby';  Desc = '杜比全景声 / 多声道环绕音' } }
    if ($a -like 'opus*')                              { return @{ Short = 'Opus';   Desc = 'Opus 高效高音质 (YouTube 推荐音轨)' } }
    if ($a -like 'mp4a.40.2*')                         { return @{ Short = 'AAC-LC'; Desc = 'AAC 标准音质 (MP4 最兼容)' } }
    if ($a -like 'mp4a.40.5*')                         { return @{ Short = 'HE-AAC'; Desc = 'HE-AAC 低码率省流量音质' } }
    if ($a -like 'mp4a*' -or $a -like 'aac*')          { return @{ Short = 'AAC';    Desc = 'AAC 音频 (通用兼容)' } }
    return @{ Short = $acodec; Desc = "$acodec ($ext)" }
}

function Get-ResolutionLabel($width, $height) {
    if (-not $width -or -not $height) { return @{ Rank = 0; Label = '未知分辨率'; Detail = '未知' } }
    $w = [int]$width; $h = [int]$height
    $shortSide = [Math]::Min($w, $h)
    $longSide  = [Math]::Max($w, $h)
    $orient = if ($h -gt $w) { ' 竖屏' } elseif (($w / [double]$h) -ge 2.05) { ' 超宽屏' } else { '' }

    if     ($shortSide -ge 4300 -or $longSide -ge 7600) { $rank = 4320; $tier = '8K 超高清' }
    elseif ($shortSide -ge 2100 -or $longSide -ge 3800) { $rank = 2160; $tier = '4K 超清' }
    elseif ($shortSide -ge 1400 -or $longSide -ge 2500) { $rank = 1440; $tier = '2K 高清' }
    elseif ($shortSide -ge 1050 -or $longSide -ge 1900) { $rank = 1080; $tier = '1080P 全高清' }
    elseif ($shortSide -ge 700  -or $longSide -ge 1260) { $rank = 720;  $tier = '720P 高清' }
    elseif ($shortSide -ge 460  -or $longSide -ge 840)  { $rank = 480;  $tier = '480P 清晰' }
    elseif ($shortSide -ge 340  -or $longSide -ge 620)  { $rank = 360;  $tier = '360P 流畅' }
    else                                                { $rank = $shortSide; $tier = "${shortSide}P" }

    return @{ Rank = $rank; Label = "${tier}${orient}"; Detail = "${w}x${h}" }
}

function Parse-MediaFormats($infoJson) {
    $videoItems = [System.Collections.Generic.List[object]]::new()
    $audioItems = [System.Collections.Generic.List[object]]::new()

    foreach ($f in $infoJson.formats) {
        $ext    = [string]$f.ext
        $vcodec = if ($f.vcodec) { [string]$f.vcodec } else { 'unknown' }
        $acodec = if ($f.acodec) { [string]$f.acodec } else { 'unknown' }
        # yt-dlp direct links can omit both codecs. Only 'none' rules out a stream.
        if ($ext -in @('mhtml','jpg','jpeg','png','webp','gif','vtt','srt')) { continue }
        if ($vcodec -eq 'unknown' -and $ext -in @('mp3','m4a','aac','flac','opus','ogg','wav','weba')) { $vcodec = 'none' }
        if ($vcodec -eq 'none' -and $acodec -eq 'none') { continue }

        $sizeBytes = if ($f.filesize) { [double]$f.filesize } elseif ($f.filesize_approx) { [double]$f.filesize_approx } else { 0 }
        $vbr = if ($f.vbr) { [double]$f.vbr } elseif ($f.tbr -and $acodec -eq 'none') { [double]$f.tbr } else { 0 }
        $abr = if ($f.abr) { [double]$f.abr } elseif ($f.tbr -and $vcodec -eq 'none') { [double]$f.tbr } else { 0 }
        $tbr = if ($f.tbr) { [double]$f.tbr } else { $vbr + $abr }
        $fps = if ($f.fps) { [int][Math]::Round([double]$f.fps) } else { 0 }
        $proto = if ($f.protocol) { ([string]$f.protocol).ToLowerInvariant() } else { '' }
        $isHls = ($proto -like 'm3u8*')

        if ($vcodec -ne 'none') {
            $res = Get-ResolutionLabel $f.width $f.height
            $vc  = Get-VideoCodecInfo $vcodec
            $hasAudio = ($acodec -ne 'none')
            $desc = if ($acodec -eq 'unknown') { "$($vc.Desc) [音轨待确认]" } elseif ($hasAudio) { "$($vc.Desc) [已含音频]" } else { $vc.Desc }
            if ($isHls) { $desc = "$desc [HLS分片·较慢]" }
            $videoItems.Add([PSCustomObject]@{
                FormatId     = [string]$f.format_id
                Ext          = $ext
                Protocol     = $proto
                IsHls        = $isHls
                QualityRank  = $res.Rank
                ResLabel     = $res.Label
                ResDetail    = $res.Detail
                Fps          = $fps
                CodecFamily  = $vc.Family
                CodecShort   = $vc.Short
                CodecRaw     = $vcodec
                CodecDesc    = $desc
                BitrateKbps  = [int][Math]::Round($tbr)
                BitrateText  = if ($tbr -gt 0) { "$([int][Math]::Round($tbr))k" } else { '-' }
                SizeBytes    = $sizeBytes
                SizeText     = if ($isHls -and $sizeBytes -gt 0) { "约 $(Format-FileSize $sizeBytes)" } else { Format-FileSize $sizeBytes }
                HasAudio     = $hasAudio
                TierTag      = ''
                DynamicRange = if ($f.dynamic_range -and $f.dynamic_range -ne 'SDR') { [string]$f.dynamic_range } else { '' }
            })
        } elseif ($acodec -ne 'none') {
            $ac = Get-AudioCodecInfo $acodec $ext
            $aDesc = if ($isHls) { "$($ac.Desc) [HLS分片·较慢]" } else { $ac.Desc }
            $aBrVal = [int][Math]::Round($(if ($abr -gt 0) { $abr } else { $tbr }))
            $audioItems.Add([PSCustomObject]@{
                FormatId    = [string]$f.format_id
                Ext         = $ext
                Protocol    = $proto
                IsHls       = $isHls
                CodecShort  = $ac.Short
                CodecRaw    = $acodec
                CodecDesc   = $aDesc
                BitrateKbps = $aBrVal
                BitrateText = if ($aBrVal -gt 0) { "${aBrVal}k" } else { '-' }
                SizeBytes   = $sizeBytes
                SizeText    = Format-FileSize $sizeBytes
                Lang        = if ($f.language) { [string]$f.language } else { '' }
            })
        }
    }

    # With muxed-only formats an empty audio grid would silently select video-only.
    if (-not $audioItems.Count) {
        $mux = $videoItems | Where-Object HasAudio | Sort-Object QualityRank,BitrateKbps -Descending | Select-Object -First 1
        if ($mux) {
            $audioItems.Add([PSCustomObject]@{
                FormatId = $mux.FormatId; Ext = $mux.Ext; IsHls = $mux.IsHls
                CodecShort = '内嵌'; CodecDesc = '保留视频内嵌音轨（如有）'; CodecRaw = 'embedded'
                BitrateKbps = 0; BitrateText = '-'; SizeBytes = 0; SizeText = '-'; Lang = ''
            })
        }
    }

    # Only compare non-HLS direct streams when assigning [高码率] badge (YouTube m3u8 reports inflated peak bandwidth!)
    foreach ($g in ($videoItems | Where-Object { -not $_.IsHls } | Group-Object { "$($_.QualityRank)|$($_.CodecFamily)" })) {
        if ($g.Count -ge 2) {
            $sorted = $g.Group | Sort-Object BitrateKbps -Descending
            if ($sorted[1].BitrateKbps -gt 0 -and ($sorted[0].BitrateKbps / $sorted[1].BitrateKbps) -ge 1.35) {
                $sorted[0].TierTag = '高码率'
            }
        }
    }
    foreach ($v in $videoItems) {
        $tags = [System.Collections.Generic.List[string]]::new()
        if ($v.TierTag)      { $tags.Add($v.TierTag) }
        if ($v.DynamicRange) { $tags.Add($v.DynamicRange) }
        if ($v.Fps -ge 50)   { $tags.Add("$($v.Fps)帧") }
        $tagStr = if ($tags.Count -gt 0) { " [$($tags -join '/')]" } else { '' }
        $v | Add-Member -NotePropertyName 'DisplayQuality' -NotePropertyValue "$($v.ResLabel)$tagStr ($($v.ResDetail)$(if ($v.Fps) { " $($v.Fps)fps" }))" -Force
    }

    $codecRank = @{ 'H264' = 3; 'H265' = 2; 'VP9' = 2; 'AV1' = 1 }
    # Prefer direct HTTPS streams over segmented HLS (m3u8) at the same resolution so downloads run at full line speed
    $sortedVideos = @($videoItems | Sort-Object `
        @{ Expression = { $_.QualityRank }; Descending = $true }, `
        @{ Expression = { if ($_.IsHls) { 0 } else { 1 } }; Descending = $true }, `
        @{ Expression = { if ($_.TierTag) { 1 } else { 0 } }; Descending = $true }, `
        @{ Expression = { $_.BitrateKbps }; Descending = $true }, `
        @{ Expression = { if ($codecRank.ContainsKey($_.CodecFamily)) { $codecRank[$_.CodecFamily] } else { 0 } }; Descending = $true })

    $sortedAudios = @($audioItems | Sort-Object `
        @{ Expression = { if ($_.IsHls) { 0 } else { 1 } }; Descending = $true }, `
        @{ Expression = { if ($_.CodecShort -eq 'FLAC') { 3 } elseif ($_.CodecShort -eq 'Dolby') { 2 } else { 1 } }; Descending = $true }, `
        @{ Expression = { $_.BitrateKbps }; Descending = $true }, `
        @{ Expression = { $_.SizeBytes }; Descending = $true })

    return [PSCustomObject]@{
        Title          = [string]$infoJson.title
        Uploader       = [string]$infoJson.uploader
        Duration       = Format-Duration $infoJson.duration
        MaxQualityRank = if ($sortedVideos.Count -gt 0) { $sortedVideos[0].QualityRank } else { 0 }
        Videos         = $sortedVideos
        Audios         = $sortedAudios
    }
}

