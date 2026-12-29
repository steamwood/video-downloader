#Requires -Version 5.1
$ErrorActionPreference = 'Stop'
$root = if ($env:VD_SOURCE) { $env:VD_SOURCE } else { (Get-Item $PSScriptRoot).Parent.Parent.FullName }
$cases = Get-Content -Raw -Encoding UTF8 (Join-Path $PSScriptRoot cases.json) | ConvertFrom-Json
$utf8NoBom = [Text.UTF8Encoding]::new($false)

function Assert-Value($actual, $expected, $label) {
    if (-not [object]::Equals($actual, $expected)) {
        throw "$file / $label expected [$expected] got [$actual]"
    }
}

function Test-EntryContract([string]$file, [string]$BaseDir) {
    # A separate scope per entry avoids resolving a missing WPF helper from CLI.
    $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root $file),[ref]$null,[ref]$errors)
    if ($errors.Count) { throw "$file parse failure $errors" }
    foreach ($fn in $ast.EndBlock.Statements) {
        if ($fn -is [Management.Automation.Language.FunctionDefinitionAst]) {
            . ([scriptblock]::Create($fn.Extent.Text))
        }
    }
    function Get-SystemProxyAddress { return '' }
    $cli = $file -eq 'downloader.ps1'
    $native = $file -eq 'native_host.ps1'
    $detect = if ($native) { 'Detect-SiteFromUrl' } else { 'Detect-Site' }
    [void][IO.Directory]::CreateDirectory($BaseDir)
    $DefaultDownloadDir = Join-Path $BaseDir '中文 空格'
    $StateFile = Join-Path $BaseDir 'launcher.json'
    $Aria2Exe = Join-Path $BaseDir 'aria2c.fixture'
    [IO.File]::WriteAllText($Aria2Exe,'fixture')
    foreach ($u in $cases.invalid) { Assert-Value (Test-WebUrl $u) $false 'invalid URL' }
    if (-not $native) {
        $load = if ($cli) { 'Load-LauncherState' } else { 'Load-LauncherConfig' }
        $cfg = & $load
        foreach ($p in $cases.defaults.PSObject.Properties) { Assert-Value $cfg.($p.Name) $p.Value $p.Name }
        Assert-Value $cfg.DownloadDir $DefaultDownloadDir 'default directory'
        if ($cli) { Assert-Value $cfg.AutoUpdate $true 'auto update' }
        $old = $cases.legacy.PSObject.Copy()
        $old | Add-Member NoteProperty DownloadDir (Join-Path $BaseDir 'custom')
        [IO.File]::WriteAllText($StateFile, ($old | ConvertTo-Json), $utf8NoBom)
        $read = & $load
        Assert-Value $read.CookieMode 'file' 'invalid mode'
        foreach ($name in 'Proxy','DownloadDir','CookieBrowser','PreferredEncoder','UseAria2','SiteSubfolder','SaveUrlShortcut') {
            Assert-Value $read.$name $old.$name $name
        }
        if ($cli) { Assert-Value $read.AutoUpdate $false 'disabled update' }
    }
    foreach ($r in $cases.routes) {
        $u = $r.url
        $site = & $detect $u
        $expected = if ($r.win) { $r.win } else { $r.site }
        Assert-Value $site $expected $u
        if (!$cli -and $r.key) { Assert-Value (Get-CanonicalVideoKey $u) $r.key $u }
        if ($native) { continue }
        $folder = if ($cli -and $r.cliFolder) { $r.cliFolder } elseif ($r.folder) { $r.folder } else { $r.site }
        $ctx = if ($cli) { New-YtDlpContext $site $cfg -url $u } else { Build-YtDlpBaseArgs $cfg $site $u '' $false $BaseDir }
        $opts = $ctx.BaseArgs
        foreach ($p in $cases.options.PSObject.Properties) {
            Assert-Value @($opts | Where-Object { $_ -ceq $p.Name }).Count 1 $p.Name
            Assert-Value $opts[$opts.IndexOf($p.Name)+1] $p.Value $p.Name
        }
        Assert-Value $opts.Contains('-P') $true 'destination option'
        Assert-Value $opts[$opts.IndexOf('-P')+1] (Join-Path $DefaultDownloadDir $folder) $u
        if ($opts -contains '--cookies' -or $opts -contains '--cookies-from-browser') { throw 'unexpected auth' }
        $n = $r.connections
        Assert-Value $opts.Contains('--downloader-args') ([bool]$n) $u
        if ($n) {
            $aria = $opts[$opts.IndexOf('--downloader-args')+1]
            if (!$aria.Contains("-x $n -s $n ") -or !$aria.Contains('--check-certificate=true')) { throw "aria $u" }
        }
    }
    if (!$native) {
        $cfg.Proxy = 'socks5://127.0.0.1:9'
        foreach ($use in $true,$false) {
            $cfg.UseAria2 = $use
            $ctx = if ($cli) { New-YtDlpContext 'Bilibili' $cfg } else { Build-YtDlpBaseArgs $cfg 'Bilibili' $cases.routes[0].url '' $false $BaseDir }
            Assert-Value $ctx.BaseArgs.Contains('--downloader') $false 'native fallback'
            $cfg.Proxy = ''
        }
        $catalog = Parse-MediaFormats $cases
        Assert-Value ($catalog.Videos.FormatId -join ',') 'v,mux' 'videos'
        Assert-Value ($catalog.Audios.FormatId -join ',') 'a' 'audio'
        Assert-Value $catalog.Videos[0].HasAudio $false 'split'
        Assert-Value $catalog.Videos[1].HasAudio $true 'unknown'
        $clip = Join-Path $BaseDir '中文 [1]@@URL@@.mp4'
        $link = [IO.Path]::ChangeExtension($clip,'.url')
        $rec = Join-Path $BaseDir 'record.jsonl'
        $url = $cases.routes[0].url
        [IO.File]::WriteAllText($clip,'fixture')
        [IO.File]::WriteAllText($rec,(ConvertTo-Json -InputObject @($clip,$url) -Compress),$utf8NoBom)
        $entry = @(Read-DownloadedEntries $rec)
        Assert-Value $entry[0].FilePath $clip 'record path'
        Assert-Value $entry[0].SourceUrl $url 'record url'
        Write-UrlShortcutForMedia $clip $url $read
        Assert-Value ([IO.File]::Exists($link)) $false 'shortcut off'
        Write-UrlShortcutForMedia $clip $url $cfg
        $expectedBytes = $utf8NoBom.GetBytes("[InternetShortcut]"+[Environment]::NewLine+"URL=$url"+[Environment]::NewLine)
        Assert-Value ([Convert]::ToBase64String([IO.File]::ReadAllBytes($link))) ([Convert]::ToBase64String($expectedBytes)) 'shortcut bytes'
    }
    if ($cli) {
        foreach ($r in $cases.ranges) {
            $expected = if ($r.windows) { $r.windows } else { $r.out }
            Assert-Value ((Parse-RangeExpression $r.text $r.max) -join ',') ($expected -join ',') $r.text
        }
        # Exercise actual dispatch. Intercept only menu input, maintenance and the process launch.
        $assignment = @($ast.EndBlock.Statements | Where-Object {
            $_ -is [Management.Automation.Language.AssignmentStatementAst] -and $_.Left.Extent.Text -eq '$VideoOnlyTitle'
        })
        Assert-Value $assignment.Count 1 'video title assignment'
        . ([scriptblock]::Create($assignment[0].Extent.Text))
        function Sync-BackgroundMaintenance($state, $WaitMs) {}
        function Read-Host { $selectedMode }
        function Invoke-YtDlpWithProgress($ytArgs, $barLabel) { $captured.Add($ytArgs); return 1 }
        foreach ($r in $cases.routes | Where-Object { $_.url.Contains('watch?') }) {
            $prefix = (New-YtDlpContext 'YouTube' $cfg -url $r.url).BaseArgs.ToArray()
            foreach ($pair in $cases.quick.PSObject.Properties) {
                $selectedMode = $pair.Name
                $captured = [Collections.Generic.List[object]]::new()
                $null = Invoke-Download $r.url $cfg 6>$null
                Assert-Value $captured.Count 1 'dispatch count'
                $expected = @($prefix)
                if ($r.radio -and $selectedMode -ne '5') { $expected += '--no-playlist' }
                $expected += @($pair.Value)
                $expected += @('--print-to-file','after_move:[%(filepath|null)j,%(webpage_url|null)j]',(Join-Path $BaseDir "_dl_rec_$PID.txt"),$r.url)
                Assert-Value ($captured[0] -join '|') ($expected -join '|') "quick $selectedMode"
            }
        }
        'PASS CLI quick dispatch / 5 modes x RD and standard playlist, downloader stubbed'
    }
    "PASS $file / $($cases.routes.Count) routes + entry-specific cases"
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) ("vd-rules-" + [guid]::NewGuid().ToString('N'))
try {
    foreach ($f in 'downloader.ps1','gui_downloader.ps1','native_host.ps1') {
        Test-EntryContract $f (Join-Path $tmp $f)
    }
} finally {
    if ([IO.Directory]::Exists($tmp)) { [IO.Directory]::Delete($tmp,$true) }
}
