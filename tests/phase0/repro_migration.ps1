#Requires -Version 5.1
# Known issues, isolated synthetic files only. Not a passing safety gate.
$ErrorActionPreference = 'Stop'
$root = if ($env:VD_SOURCE) { $env:VD_SOURCE } else { (Get-Item $PSScriptRoot).Parent.Parent.FullName }
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'downloader.ps1'),[ref]$null,[ref]$errors)
if ($errors.Count) { throw "$errors" }
foreach ($fn in $ast.EndBlock.Statements) {
    if ($fn -is [Management.Automation.Language.FunctionDefinitionAst]) {
        . ([scriptblock]::Create($fn.Extent.Text))
    }
}
$BaseDir = Join-Path ([IO.Path]::GetTempPath()) ("vd-risk-" + [guid]::NewGuid().ToString('N'))
$StateFile = Join-Path $BaseDir 'launcher.json'
$old = Join-Path $BaseDir 'old'
$new = Join-Path $BaseDir 'new'
function Read-Host([string]$Prompt) {
    if (!$Prompt.Contains('[Y/n]') -or !$Prompt.Contains('3 ')) { throw 'unexpected preview' }
    [IO.File]::WriteAllText((Join-Path $old 'after-preview.bin'),'late')
    return ''
}
try {
    [void][IO.Directory]::CreateDirectory($old)
    [void][IO.Directory]::CreateDirectory($new)
    foreach ($name in 'clip.mp4','clip.url','personal.doc') {
        [IO.File]::WriteAllText((Join-Path $old $name),'source')
    }
    [IO.File]::WriteAllText((Join-Path $new 'clip.mp4'),'existing')
    $state = Load-LauncherState
    $state.DownloadDir = $old
    if (!(Set-DownloadDirectoryWithMigration $state $new $true)) { throw 'change rejected' }
    $expected = @{'clip.mp4'='existing';'clip (migrated_1).mp4'='source';'clip.url'='source';'personal.doc'='source';'after-preview.bin'='late'}
    foreach ($name in $expected.Keys) {
        if ([IO.File]::ReadAllText((Join-Path $new $name)) -cne $expected[$name] -or [IO.File]::Exists((Join-Path $old $name))) { throw $name }
    }
    'REPRODUCED Windows: default yes, unrelated file, rescan, detached link'
} finally {
    if ([IO.Directory]::Exists($BaseDir)) { [IO.Directory]::Delete($BaseDir,$true) }
}
