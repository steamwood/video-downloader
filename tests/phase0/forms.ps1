#Requires -Version 5.1
param([Parameter(Mandatory=$true)][string]$Evidence)
$ErrorActionPreference = 'Stop'
$BaseDir = $env:VD_SOURCE
$IconFile = Join-Path $BaseDir 'app.ico'
$StateFile = Join-Path $BaseDir 'launcher.json'
$DefaultDownloadDir = Join-Path $BaseDir 'Downloads'
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $BaseDir 'downloader.ps1'),[ref]$null,[ref]$errors)
if ($errors.Count) { throw "$errors" }
foreach ($fn in $ast.EndBlock.Statements) {
    if ($fn -is [Management.Automation.Language.FunctionDefinitionAst]) {
        . ([scriptblock]::Create($fn.Extent.Text))
    }
}
$cases = Get-Content -Raw -Encoding UTF8 (Join-Path $PSScriptRoot 'cases.json') | ConvertFrom-Json
$cases | Add-Member NoteProperty title 'Phase 0'
$state = Load-LauncherState
$parsed = Parse-MediaFormats $cases
$script:AvailableEncoders = @([PSCustomObject]@{Id='libx264'; Short='CPU'; Label='CPU libx264'; IsGpu=$false})
Initialize-WinForms

function Find-ActionButton($control) {
    if ($control -is [Windows.Forms.Button] -and $control.Text.StartsWith('开始下载')) { $control }
    foreach ($child in $control.Controls) { Find-ActionButton $child }
}
# Only interact with forms owned by this dedicated process. No desktop screenshots or global input.
$timer = [Windows.Forms.Timer]::new()
$timer.Interval = 350
$timer.Add_Tick({
    $window = [Windows.Forms.Application]::OpenForms[0]
    if (!$window -or !$window.Visible) { return }
    $timer.Stop()
    try {
        $buttons = @(Find-ActionButton $window)
        if ($buttons.Count -ne 1 -or !$buttons[0].Enabled -or !$buttons[0].Visible) { throw 'primary action unavailable' }
        $bitmap = [Drawing.Bitmap]::new($window.Width, $window.Height)
        try {
            $window.DrawToBitmap($bitmap, [Drawing.Rectangle]::new(0,0,$window.Width,$window.Height))
            $bitmap.Save((Join-Path $Evidence "$kind.png"), [Drawing.Imaging.ImageFormat]::Png)
        } finally { $bitmap.Dispose() }
        $script:details = "$kind $($window.Width)x$($window.Height) scale=$script:DpiScale"
        $buttons[0].PerformClick()
    } catch {
        $script:problem = $_.Exception.Message
        $window.Close()
    }
})
try {
    foreach ($kind in 'single','batch') {
        $script:problem = $null
        $script:details = $null
        $timer.Start()
        $choice = if ($kind -eq 'single') {
            Show-DownloadStudioGui $parsed @() @() '' 'Bilibili' $state
        } else {
            Show-BatchStudioGui @($cases.routes[0].url, $cases.routes[4].url) $state
        }
        if ($script:problem) { throw $script:problem }
        if (!$choice -or !$script:details) { throw "No selection $kind" }
        "PASS WinForms $script:details default choice returned"
    }
} finally { $timer.Dispose() }
