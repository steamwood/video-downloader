#Requires -Version 5.1
# Simulated release metadata + transport. Real old menu code, parsing, copy and rollback.
param([string]$Candidate='8bb263a')
$ErrorActionPreference='Stop'
$root = (Get-Item $PSScriptRoot).Parent.Parent.FullName
$BaseDir = Join-Path ([IO.Path]::GetTempPath()) ("vd-update-" + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($BaseDir)
try {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $current = Join-Path $BaseDir 'downloader.ps1'
    $StateFile = Join-Path $BaseDir 'launcher.json'
    $AppVersion = 'v1.6.3'
    $AppRepo = 'steamwood/video-downloader'
    foreach ($rev in '659632c662b1c655d5edcd9c64b6a10fcfd68a40',$Candidate) {
        $sha = git -C $root rev-parse --verify --end-of-options "$rev^{commit}"
        if ($LASTEXITCODE -or $sha -notmatch '^[0-9a-f]{40}$') { throw 'bad ref' }
        $zip = Join-Path $BaseDir "$sha.zip"
        git -C $root -c core.autocrlf=false archive --format=zip "--output=$zip" $sha -- downloader.ps1
        if ($LASTEXITCODE) { throw 'archive failed' }
        [IO.Compression.ZipFile]::ExtractToDirectory($zip,(Join-Path $BaseDir $sha))
        $scriptPath = Join-Path $BaseDir "$sha\downloader.ps1"
        if ($rev -eq $Candidate) { $payload = $scriptPath }
        else { Copy-Item -LiteralPath $scriptPath -Destination $current }
    }
    $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($current,[ref]$null,[ref]$errors)
    if ($errors.Count) { throw "$errors" }
    $allowed = 'Show-UpdateManager','Invoke-LauncherSelfUpdate','Load-LauncherState',
        'Save-LauncherState','New-CurlArgs','Test-RemoteVersionNewer','Read-YesNoPrompt','Format-CompactDate'
    foreach ($fn in $ast.EndBlock.Statements) {
        if ($fn -is [Management.Automation.Language.FunctionDefinitionAst] -and $fn.Name -in $allowed) {
            . ([scriptblock]::Create($fn.Extent.Text))
        }
    }
    function Sync-BackgroundMaintenance($state,$WaitMs) {}
    function Get-SystemProxyAddress { return '' }
    function curl.exe { return 'https://example.invalid/releases/tag/v99.0.0' }
    function Read-Host { return $answers.Dequeue() }
    function Invoke-GitHubDownload($state, $url, $dest, $timeout) {
        if ($url -cne 'https://raw.githubusercontent.com/steamwood/video-downloader/v99.0.0/downloader.ps1' -or
            $dest -ne "$current.new") { throw 'unexpected target' }
        $attempts.Add($case)
        switch ($case) {
            'truncated' { [IO.File]::WriteAllText($dest,'# short') }
            'syntax' { [IO.File]::WriteAllText($dest,(' ' * 50100) + 'function {') }
            'valid' { Copy-Item -LiteralPath $payload -Destination $dest }
            default { throw 'unexpected download' }
        }
        return $true
    }
    $oldHash = (Get-FileHash -LiteralPath $current).Hash
    $newHash = (Get-FileHash -LiteralPath $payload).Hash
    if ($oldHash -eq $newHash) { throw 'candidate must differ from public baseline' }
    $DefaultDownloadDir = Join-Path $BaseDir 'Downloads'
    $state = Load-LauncherState
    $attempts = [Collections.Generic.List[string]]::new()
    foreach ($case in 'truncated','syntax','valid','rollback') {
        $menu = if ($case -eq 'rollback') { '7' } else { '6' }
        $answers = [Collections.Generic.Queue[string]]::new()
        foreach ($value in $menu,'y','0') { $answers.Enqueue($value) }
        Show-UpdateManager $state 6>$null
        $expected = if ($case -eq 'valid') { $newHash } else { $oldHash }
        if ($answers.Count -or (Get-FileHash -LiteralPath $current).Hash -ne $expected -or
            (Test-Path -LiteralPath "$current.new")) { throw "bad result $case" }
        if ($case -in 'valid','rollback') {
            if ((Get-FileHash -LiteralPath "$current.bak").Hash -ne $oldHash) { throw 'bad backup' }
        } elseif (Test-Path -LiteralPath "$current.bak") { throw 'early replacement' }
        "PASS U -> $menu $case"
    }
    if (($attempts -join ',') -ne 'truncated,syntax,valid') { throw 'unexpected attempts' }
    "old=$oldHash candidate=$newHash simulated transport"
} finally { [IO.Directory]::Delete($BaseDir,$true) }
