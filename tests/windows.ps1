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
                    'Format-WinArgList','Invoke-ExeFirstLine','Get-AudioCodecName','Strip-AudioTrackIfPresent','Get-CanonicalVideoKey'
        foreach ($f in $ast.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -in $selected }, $false)) {
            . ([scriptblock]::Create($f.Extent.Text))
        }
        $detect = if ($file -eq 'native_host.ps1') { 'Detect-SiteFromUrl' } else { 'Detect-Site' }
        if ((& $detect 'https://example.org/?q=youtube.com') -eq 'YouTube') { throw "Incorrect query routing in $file" }
        if ((& $detect 'https://m.YouTube.com:443/') -ne 'YouTube') { throw 'Subdomain' }
        if ((Test-WebUrl "https://example.org/foo`nbar") -or (Test-WebUrl 'https://name@example.org')) { throw 'Invalid URL accepted' }
        if ($file -ne 'native_host.ps1') {
            if ((Get-SiteFolderName 'other' 'https://notvimeo.com') -eq 'Vimeo') { throw 'Wrong folder' }
            $clip = Join-Path $tmp "$file test [1].mp4"
            & $FfmpegExe -v error -f lavfi -i 'color=blue:s=96x64:r=10' -f lavfi -i 'anullsrc=r=44100:cl=mono' -t 0.7 -c:v libx264 -c:a aac $clip
            if ($LASTEXITCODE -ne 0) { throw 'Fixture generation failed' }
            Strip-AudioTrackIfPresent $clip
            $streams = @(& $FfprobeExe -v error -show_entries stream=codec_type -of 'csv=p=0' $clip)
            if ($streams.Count -ne 1 -or $streams[0] -ne 'video') { throw 'Video-only output invalid' }
        }
        if ($file -eq 'gui_downloader.ps1') {
            $job = Normalize-IncomingJob @{url='https://vimeo.com/1';site='YouTube';tempCookieFile=$clip}
            if ($job.site -eq 'YouTube' -or $job.tempCookieFile) { throw 'Unexpected site or file' }
            $ck = Join-Path $tmp 'vd_cookie_abcdef012345.txt'
            [IO.File]::WriteAllText($ck,'mock')
            $job = Normalize-IncomingJob @{url='https://vimeo.com/1';tempCookieFile=$ck}
            if ($job.tempCookieFile -ne $ck -or -not $sessionCookies.Contains($ck)) { throw 'Lost managed cookie' }
            $result = Invoke-ExeFirstLine $FfmpegExe @('-hide_banner','-loglevel','error','-re','-f','lavfi','-i','color=blue','-t','4','-f','null','-') 150
            if ($result.ExitCode -ne -1) { throw 'Timeout ignored' }
        }
        Write-Output "PASS $file"
    }
} finally {
    $env:TEMP = $oldTemp
    [IO.Directory]::Delete($tmp, $true)
}
