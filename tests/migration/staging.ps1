#Requires -Version 5.1
param([Parameter(Mandatory=$true)][string]$Sandbox)
$ErrorActionPreference = 'Stop'
$errors = $null
$root = (Get-Item $PSScriptRoot).Parent.Parent.FullName
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root downloader.ps1),[ref]$null,[ref]$errors)
if ($errors.Count) { throw "$errors" }
foreach ($fn in $ast.EndBlock.Statements) {
    if ($fn -is [Management.Automation.Language.FunctionDefinitionAst]) {
        . ([scriptblock]::Create($fn.Extent.Text))
    }
}
$spec = Get-Content (Join-Path $Sandbox cases.json) -Encoding UTF8 -Raw | ConvertFrom-Json
$originalSync = (Get-Command Sync-MigrationStage -CommandType Function).ScriptBlock
function Invoke-StageCase([string]$case) {
    $BaseDir = Join-Path $Sandbox $case
    $old = Join-Path $BaseDir old
    $new = Join-Path $BaseDir new
    $media = Join-Path $old $spec.media
    $plan = New-DownloadMigrationPlan $old $new
    $idx = [Array]::IndexOf([object[]]$plan.Families[0].Files.Source,$spec.media)
    if ($idx -lt 0) { throw 'no media in plan' }
    $snap = New-MigrationSnapshot $plan
    if ($null -ne (Confirm-MigrationSnapshot $snap)) { throw 'approved by default' }
    $ticket = Confirm-MigrationSnapshot $snap -Approve:($case -ne 'cancel')
    if ($case -eq 'natural') {
        $receipt = New-MigrationStage $ticket 0 $idx
        $h = [VdMigrationIO]::Open($receipt.Path,$false)
        try {
            if ([VdMigrationIO]::Id($h,$false,$receipt.Size,0) -cne $receipt.Id) { throw 'wrong stage identity' }
        } finally { $h.Dispose() }
        return @{status='ok';path=$receipt.Path;size=$receipt.Size;sha256=$receipt.Sha256}
    }
    if ($case -eq 'cancel') {
        if ($null -ne $ticket) { throw 'approved cancel' }
        return @{status='cancel'}
    }
    if ($case -eq 'unconfirmed') { $ticket = $snap }
    if ($case -eq 'outside') { $idx = -1 }
    if ($case -eq 'copy') {
        $plan.Families[0].Files[$idx].Target = '..\escaped.mp4'
        [IO.File]::WriteAllText((Join-Path $old late.txt),'late')
    }
    if ($case -eq 'replace-source') {
        $stamp = [IO.File]::GetLastWriteTimeUtc($media)
        $saved = Join-Path $old saved
        [IO.File]::Move($media,$saved)
        [IO.File]::Copy($saved,$media)
        [IO.File]::SetLastWriteTimeUtc($media,$stamp)
        if ([IO.File]::GetLastWriteTimeUtc($media) -ne $stamp) { throw 'stamp mismatch' }
    }
    if ($case -eq 'changed-sibling') { [IO.File]::WriteAllText((Join-Path $old $spec.sub),'changed') }
    if ($case -eq 'replace-parent') {
        [IO.Directory]::Move($new,(Join-Path $BaseDir saved-dir))
        [void][IO.Directory]::CreateDirectory($new)
    }
    if ($case -eq 'occupied') { [IO.File]::WriteAllText((Join-Path $new $spec.sub),'other') }
    function New-MigrationStageName {
        if ($case -eq 'stage-race') { [IO.File]::WriteAllText((Join-Path $new $spec.stage),'other') }
        return $spec.stage
    }
    function Sync-MigrationStage($handle) {
        if ($case -eq 'late-final') { [IO.File]::WriteAllText((Join-Path $new $spec.media),'other') }
        if ($case -eq 'corrupt') { $handle.Position = 0; $handle.WriteByte(33) }
        if ($case -eq 'flush-error') { throw 'simulated fsync' }
        & $originalSync $handle
    }
    try { $receipt = New-MigrationStage $ticket 0 $idx }
    catch { return @{status='refused';reason=$_.Exception.Message} }
    return @{status='ok';path=$receipt.Path;size=$receipt.Size;sha256=$receipt.Sha256}
}
$results = @{}
foreach ($case in $spec.cases) { $results[$case] = Invoke-StageCase $case }
[IO.File]::WriteAllText((Join-Path $Sandbox result.json),($results | ConvertTo-Json -Depth 5),[Text.UTF8Encoding]::new($false))
