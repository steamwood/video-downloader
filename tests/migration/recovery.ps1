#Requires -Version 5.1
param([string]$Sandbox, [ValidateSet('write','read','retry')][string]$Phase)
$ErrorActionPreference = 'Stop'
if ($Sandbox -ne $env:TEMP -or (Split-Path $Sandbox -Leaf) -notlike 'vd-recover-*') { throw 'fixture required' }
$errors = $null
$root = (Get-Item $PSScriptRoot).Parent.Parent.FullName
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root downloader.ps1),[ref]$null,[ref]$errors)
if ($errors.Count) { throw "$errors" }
foreach ($fn in $ast.EndBlock.Statements) {
    if ($fn -is [Management.Automation.Language.FunctionDefinitionAst]) {
        . ([scriptblock]::Create($fn.Extent.Text))
    }
}
if ($Phase -eq 'read') { function New-DownloadMigrationPlan { throw 'reader rescanned source' } }
function Invoke-Case([string]$case) {
    $BaseDir = Join-Path $Sandbox $case
    $old = Join-Path $BaseDir old
    $new = Join-Path $BaseDir new
    $logs = Join-Path $BaseDir logs
    $vault = Join-Path $BaseDir vault
    $idFile = Join-Path $BaseDir id
    function Assert-Refused([scriptblock]$operation) {
        try { $null = & $operation } catch {
            if ($Phase -eq 'read' -and $_.Exception -isnot [IO.InvalidDataException]) { throw }
            return
        }
        throw "unexpected success $case"
    }
    if ($Phase -eq 'write') {
        $snap = New-MigrationSnapshot (New-DownloadMigrationPlan $old $new)
        $ticket = Confirm-MigrationSnapshot $snap -Approve
        Assert-Refused { Invoke-MigrationTask $logs $vault begin -Ticket $snap }
        $task = Invoke-MigrationTask $logs $vault begin -Ticket $ticket
        [IO.File]::WriteAllText($idFile,$task)
        Assert-Refused { Invoke-MigrationTask $logs $vault stage -Task $task }
        if ($case -eq 'crash') {
            function Sync-MigrationStage($handle) { $handle.Flush($true); [Environment]::Exit(73) }
        }
        $null = Invoke-MigrationTask $logs $vault stage -Task $task -Ticket $ticket
        if ($case -eq 'family') {
            $null = Invoke-MigrationTask $logs $vault stage -Task $task -Ticket $ticket -Index 1
        }
        return
    }
    $task = [IO.File]::ReadAllText($idFile)
    if ($Phase -eq 'retry') {
        if ($case -ne 'crash') { return }
        $ticket = Confirm-MigrationSnapshot (New-MigrationSnapshot (New-DownloadMigrationPlan $old $new)) -Approve
        Assert-Refused { Invoke-MigrationTask $logs $vault stage -Task $task -Ticket $ticket }
        $fresh = Invoke-MigrationTask $logs $vault begin -Ticket $ticket
        if ($fresh -eq $task) { throw 'reused ID' }
        $null = Invoke-MigrationTask $logs $vault stage -Task $fresh -Ticket $ticket
        if ((Invoke-MigrationTask $logs $vault inspect -Task $fresh).Status -ne 'verified') { throw 'retry failed' }
        return
    }
    if ($case -in 'verified','family') {
        if ((Invoke-MigrationTask $logs $vault inspect -Task $task).Status -ne 'verified') { throw 'not verified' }
        if ($case -eq 'family') {
            if ((Invoke-MigrationTask $logs $vault inspect -Task $task -Index 1).Status -ne 'verified') { throw 'sibling' }
            Assert-Refused { Invoke-MigrationTask $logs $vault inspect -Task $task -Index 2 }
        }
    } elseif ($case -eq 'crash') {
        $result = Invoke-MigrationTask $logs $vault inspect -Task $task
        if ($result.Status -ne 'manual' -or !$result.Message -or
            $result.Path -ne [IO.Directory]::GetFiles($new)[0]) { throw 'missing manual status' }
    } else { Assert-Refused { Invoke-MigrationTask $logs $vault inspect -Task $task } }
}
foreach ($case in (Get-Content (Join-Path $Sandbox cases.json) -Raw | ConvertFrom-Json)) { Invoke-Case $case }
