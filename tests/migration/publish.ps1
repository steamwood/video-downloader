#Requires -Version 5.1
param([string]$Sandbox, [ValidateSet('write','read')][string]$Phase)
$ErrorActionPreference = 'Stop'
if ($Sandbox -ne $env:TEMP -or (Split-Path $Sandbox -Leaf) -notlike 'vd-link-*') { throw 'fixture required' }
$errors = $null
$root = (Get-Item $PSScriptRoot).Parent.Parent.FullName
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root downloader.ps1),[ref]$null,[ref]$errors)
if ($errors.Count) { throw "$errors" }
foreach ($fn in $ast.EndBlock.Statements) {
    if ($fn -is [Management.Automation.Language.FunctionDefinitionAst]) {
        . ([scriptblock]::Create($fn.Extent.Text))
    }
}
$spec = Get-Content (Join-Path $Sandbox spec.json) -Raw | ConvertFrom-Json
if ($Phase -eq 'read') { function New-DownloadMigrationPlan { throw 'reader rescanned source' } }
$realLink = (Get-Command New-MigrationFinalLink -CommandType Function).ScriptBlock
$realSync = (Get-Command Sync-MigrationJournal -CommandType Function).ScriptBlock
function Invoke-Case($case) {
    $BaseDir = Join-Path $Sandbox $case
    $old = Join-Path $BaseDir old
    $new = Join-Path $BaseDir new
    $logs = Join-Path $BaseDir logs
    $vault = Join-Path $BaseDir vault
    $idFile = Join-Path $BaseDir task
    $rival = Join-Path $new $spec.media
    $backup = Join-Path $BaseDir original
    if ($Phase -eq 'read') {
        $job,$idx = [IO.File]::ReadAllText($idFile).Split(' ')
        try { $result = Invoke-MigrationTask $logs $vault inspect -Task $job -Index $idx }
        catch [IO.InvalidDataException] { if ($spec.states.$case -eq 'refused') { return }; throw }
        if ($result.Status -ne $spec.states.$case) { throw "$case unexpected status $($result.Status)" }
        if ($result.Status -in 'linked','committed') {
            $expected = if ($case -eq 'collision') { Join-Path $new $spec.renamed } else { $rival }
            if ($result.Path -ne $expected) { throw 'wrong target' }
        }
        return
    }
    $plan = New-DownloadMigrationPlan $old $new
    $idx = [Array]::IndexOf([object[]]$plan.Families[0].Files.Source,$spec.media)
    if ($idx -lt 0) { throw 'missing media' }
    $ticket = Confirm-MigrationSnapshot (New-MigrationSnapshot $plan) -Approve
    $job = Invoke-MigrationTask $logs $vault begin -Ticket $ticket
    [IO.File]::WriteAllText($idFile,"$job $idx")
    $stage = Invoke-MigrationTask $logs $vault stage -Task $job -Ticket $ticket -Index $idx
    function Submit-Member($approval) { Invoke-MigrationTask $logs $vault commit -Task $job -Ticket $approval -Index $idx }
    function Assert-Refused($approval) {
        try { $null = Submit-Member $approval } catch { return }
        throw "unexpected success $case"
    }
    Assert-Refused $null
    if ($case -eq 'occupied') { [IO.File]::WriteAllText($rival,'rival') }
    if ($case -eq 'source') {
        $media = Join-Path $old $spec.media
        $stamp = [IO.File]::GetLastWriteTimeUtc($media)
        $bytes = [IO.File]::ReadAllBytes($media)
        $bytes[0] = 33
        [IO.File]::WriteAllBytes($media,$bytes)
        [IO.File]::SetLastWriteTimeUtc($media,$stamp)
    }
    if ($case -eq 'parent') {
        [IO.Directory]::Move($new,$backup)
        [void][IO.Directory]::CreateDirectory($new)
        [IO.File]::Copy((Join-Path $backup ([IO.Path]::GetFileName($stage.Path))),$stage.Path)
    }
    if ($case -eq 'substitute') {
        [IO.File]::Move($stage.Path,$backup)
        [IO.File]::Copy($backup,$stage.Path)
    }
    $counter = @{n=0}
    function Sync-MigrationJournal($stream) {
        $counter.n++
        if (($case -eq 'intent_flush' -and $counter.n -eq 1) -or
            ($case -eq 'receipt_flush' -and $counter.n -eq 2)) { throw 'simulated flush' }
        & $realSync $stream
    }
    function New-MigrationFinalLink($from,$to) {
        if ([IO.Directory]::GetFiles($logs,'*.commit').Length -ne 1) { throw 'missing commit intent' }
        if ($case -eq 'before') { [Environment]::Exit(71) }
        if ($case -eq 'race') { [IO.File]::WriteAllText($rival,'rival') }
        if ($case -eq 'unsupported') { throw 'unsupported' }
        & $realLink $from $to
        if ($case -eq 'after') { [Environment]::Exit(72) }
    }
    if ($case -in $spec.success) {
        if ((Submit-Member $ticket).Status -ne 'committed') { throw 'missing receipt' }
        Assert-Refused $ticket
    } else { Assert-Refused $ticket }
}
foreach ($case in $spec.cases) { Invoke-Case $case }
