# Parse all three scripts and execute only selected, UI-independent functions.
$ErrorActionPreference = 'Stop'
$root = if ($env:VD_SOURCE) { $env:VD_SOURCE } else { Split-Path -Parent $PSScriptRoot }
$utf8NoBom = [Text.UTF8Encoding]::new($false)
$FfmpegExe = (Get-Command ffmpeg -CommandType Application | Select-Object -First 1).Source
$FfprobeExe = (Get-Command ffprobe -CommandType Application | Select-Object -First 1).Source
$tmp = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
$oldTemp = $env:TEMP
[void][IO.Directory]::CreateDirectory($tmp)
try {
    $env:TEMP = $tmp
    $sessionCookies = [Collections.Generic.HashSet[string]]::new()
    foreach ($file in 'downloader.ps1','gui_downloader.ps1','native_host.ps1') {
        $errors = $null
        $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root $file), [ref]$null, [ref]$errors)
        if ($errors.Count) { throw "$file parse failure $errors" }
        $selected = 'Detect-Site','Detect-SiteFromUrl','Test-WebUrl','Get-SiteFolderName','Normalize-IncomingJob','Test-HostFile',
                    'Format-WinArgList','Invoke-ExeFirstLine','Get-AudioCodecName','Strip-AudioTrackIfPresent','Get-CanonicalVideoKey',
                    'Get-VideoCodecInfo','Get-VideoCodecShort','Get-AudioCodecInfo','Get-AudioCodecShort','Get-ResolutionLabel',
                    'Parse-MediaFormats','Format-FileSize','Format-Duration','Read-DownloadedEntries','Select-BestEncoderArgs',
                    'Test-ValidVideoOutput','Add-SelectedAudioMapping','Read-ExistingInstance','Publish-DirectRemux',
                    'Save-RawDirectEntryWithoutBurn','Write-UrlShortcutForMedia','Read-DirectBurnStreams','Get-WindowsSafeFileName','Extract-Urls','Parse-RangeExpression'
        foreach ($f in $ast.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -in $selected }, $false)) {
            . ([scriptblock]::Create($f.Extent.Text))
        }
        $detect = if ($file -eq 'native_host.ps1') { 'Detect-SiteFromUrl' } else { 'Detect-Site' }
        if ((& $detect 'https://example.org/?q=youtube.com') -eq 'YouTube') { throw "Incorrect query routing in $file" }
        if ((& $detect 'https://m.YouTube.com:443/') -ne 'YouTube') { throw 'Subdomain' }
        if ((Test-WebUrl "https://example.org/foo`nbar") -or (Test-WebUrl 'https://name@example.org')) { throw 'Invalid URL accepted' }
        if ($file -ne 'native_host.ps1') {
            if ((Get-SiteFolderName 'other' 'https://notvimeo.com') -eq 'Vimeo') { throw 'Wrong folder' }
            $direct = Parse-MediaFormats @{formats=@(
                @{format_id='mp4';ext='mp4';vcodec=$null;acodec=$null}
                @{format_id='sb';ext='mhtml'}
                @{format_id='none';ext='webm';vcodec='none';acodec='none'}
            )}
            if ($direct.Videos.Count -ne 1 -or -not $direct.Videos[0].HasAudio) { throw 'Direct stream lost' }
            $split = Parse-MediaFormats @{formats=@(
                @{format_id='v';ext='mp4';vcodec='avc1';acodec='none'}
                @{format_id='a';ext='m4a';vcodec='none';acodec='aac'}
            )}
            if ($split.Videos.Count -ne 1 -or $split.Audios.Count -ne 1 -or $split.Videos[0].HasAudio) { throw 'Split stream regression' }
            if ($file -eq 'downloader.ps1') {
                if ($direct.Audios.Count -ne 1 -or $direct.Audios[0].FormatId -ne 'mp4') { throw 'Missing muxed option' }
                $mapping = [Collections.Generic.List[string]]::new()
                Add-SelectedAudioMapping $mapping @{}
                if ($mapping.Count) { throw 'Changed default audio selection' }
                Add-SelectedAudioMapping $mapping @{ReplaceEmbeddedAudio=$true}
                if ($mapping.Count -ne 3 -or $mapping[2] -ne 'Merger+ffmpeg_o:-map -0:a?') { throw 'Mixed audio mapping' }
                if ((Parse-RangeExpression '3-1,3,5,99' 6) -join ',' -ne '1,2,3,5') { throw 'Range handling' }
                $urls = Extract-Urls "https://example.org/1https://example.org/2`nhttps://example.org/1"
                if ($urls.Urls.Count -ne 2 -or $urls.DuplicateCount -ne 1) { throw 'Paste deduplication' }
            }
            $clip = Join-Path $tmp "$file test [1].mp4"
            & $FfmpegExe -v error -f lavfi -i 'color=blue:s=96x64:r=10' -f lavfi -i 'anullsrc=r=44100:cl=mono' -t 0.7 -c:v libx264 -c:a aac $clip
            if ($LASTEXITCODE -ne 0) { throw 'Fixture generation failed' }
            $path = Join-Path $tmp 'example@@URL@@[1].mp4'
            Copy-Item -LiteralPath $clip -Destination $path -Force
            $record = Join-Path $tmp 'downloaded.txt'
            $url = 'https://example.org/?x=@@URL@@'
            $json = ConvertTo-Json -InputObject @($path,$url) -Compress
            [IO.File]::WriteAllLines($record,@($json,"$clip@@URL@@$url"),$utf8NoBom)
            $items = @(Read-DownloadedEntries $record)
            if ($items.Count -ne 2 -or $items[0].FilePath -ne $path -or $items[1].SourceUrl -ne $url) { throw 'Record decoding' }
            if ($file -eq 'gui_downloader.ps1') {
                $json = ConvertTo-Json -InputObject @($path,$null,$null,$url,'test@@ID@@title','1') -Compress
                [IO.File]::WriteAllText($record,$json,$utf8NoBom)
                $raw = Read-DirectBurnStreams $record $url 'clip'
                if ($raw.FilePath -ne $path -or $raw.FinalBase -ne 'test@@ID@@title [1]') { throw 'Direct burn metadata' }
                if ((Select-BestEncoderArgs @{PreferredEncoder='libx264'}).Id -ne 'libx264') { throw 'CPU preference' }
            }
            if (-not (Test-ValidVideoOutput $clip)) { throw 'Valid small clip rejected' }
            if (-not (Strip-AudioTrackIfPresent $clip)) { throw 'Video-only processing failed' }
            if (-not (Strip-AudioTrackIfPresent $clip)) { throw 'Video-only processing not idempotent' }
            [IO.File]::WriteAllText($path,'broken')
            if (Test-ValidVideoOutput $path) { throw 'Invalid output accepted' }
            if ((Strip-AudioTrackIfPresent $path) -or [IO.File]::ReadAllText($path) -ne 'broken') { throw 'Invalid media reported as success or overwritten' }
            $streams = @(& $FfprobeExe -v error -show_entries stream=codec_type -of 'csv=p=0' $clip)
            if ($streams.Count -ne 1 -or $streams[0] -ne 'video') { throw 'Video-only output invalid' }
        }
        if ($file -eq 'gui_downloader.ps1') {
            $script:App = @{Cfg=@{SaveUrlShortcut=$false}}
            $script:RecoveryFiles = [Collections.Generic.HashSet[string]]::new()
            $task = @{EffDir=$tmp;WorkDir=$tmp;Plan=@{};SavedFiles=[Collections.Generic.List[string]]::new()}
            $lossless = Join-Path $tmp 'source.mkv'
            & $FfmpegExe -v error -i $clip -c:v huffyuv $lossless
            if ($LASTEXITCODE) { throw 'HuffYUV fixture generation failed' }
            $raw = @{IsDirectRaw=$true;FilePath=$lossless;FinalBase='remux';SourceUrl=$url}
            $sentinel = Join-Path $tmp 'remux.mp4'
            [IO.File]::WriteAllText($sentinel,'keep')
            Save-RawDirectEntryWithoutBurn $task $raw
            if ($task.LastSavedFile -ne (Join-Path $tmp 'remux.mkv') -or -not (Test-ValidVideoOutput $task.LastSavedFile)) { throw 'MKV rescue failed' }
            if ([IO.File]::ReadAllText($sentinel) -ne 'keep') { throw 'Existing MP4 overwritten' }
            $task.EffDir = Join-Path $tmp 'missing'
            Save-RawDirectEntryWithoutBurn $task $raw -StreamsOnly
            if ($task.Status -ne 'error' -or !$script:RecoveryFiles.Contains($lossless) -or ![IO.File]::Exists($lossless)) { throw 'Lost inaccessible rescue' }
            $job = Normalize-IncomingJob @{url='https://vimeo.com/1';site='YouTube';tempCookieFile=$clip}
            if ($job.site -eq 'YouTube' -or $job.tempCookieFile) { throw 'Unexpected site or file' }
            $ck = Join-Path $tmp 'vd_cookie_abcdef012345.txt'
            [IO.File]::WriteAllText($ck,'mock')
            $job = Normalize-IncomingJob @{url='https://vimeo.com/1';tempCookieFile=$ck}
            if ($job.tempCookieFile -ne $ck -or -not $sessionCookies.Contains($ck)) { throw 'Lost managed cookie' }
            $result = Invoke-ExeFirstLine $FfmpegExe @('-hide_banner','-loglevel','error','-re','-f','lavfi','-i','color=blue','-t','4','-f','null','-') 150
            if ($result.ExitCode -ne -1) { throw 'Timeout ignored' }
        }
        if ($file -eq 'native_host.ps1') {
            $InstanceFile = Join-Path $tmp 'state.json'
            $state = @{pid=$PID;processStartUtc=(Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks}
            [IO.File]::WriteAllText($InstanceFile,($state|ConvertTo-Json))
            if (!(Read-ExistingInstance)) { throw 'Matching instance refused' }
            $state.processStartUtc -= [TimeSpan]::TicksPerSecond
            [IO.File]::WriteAllText($InstanceFile,($state|ConvertTo-Json))
            if (Read-ExistingInstance) { throw 'Stale process identity reused' }
        }
        Write-Output "PASS $file"
    }
} finally {
    $env:TEMP = $oldTemp
    [IO.Directory]::Delete($tmp, $true)
}
