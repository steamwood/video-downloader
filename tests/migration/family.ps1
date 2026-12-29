#Requires -Version 5.1
param([string]$Sandbox, [ValidateSet('write','read')][string]$Phase)
$ErrorActionPreference = 'Stop'
if ($Sandbox -ne $env:TEMP -or (Split-Path $Sandbox -Leaf) -notlike 'vd-fam-*') { throw 'fixture required' }
$errors = $null
$root = (Get-Item $PSScriptRoot).Parent.Parent.FullName
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root downloader.ps1),[ref]$null,[ref]$errors)
if ($errors.Count) { throw "$errors" }
foreach ($fn in $ast.EndBlock.Statements) {
    if ($fn -is [Management.Automation.Language.FunctionDefinitionAst]) {
        . ([scriptblock]::Create($fn.Extent.Text))
    }
}
$spec = Get-Content (Join-Path $Sandbox spec.json) -Encoding UTF8 -Raw | ConvertFrom-Json
if ($Phase -eq 'read') { function New-DownloadMigrationPlan { throw 'reader rescanned source' } }
$realLink = (Get-Command New-MigrationFinalLink -CommandType Function).ScriptBlock
$realUnlink = (Get-Command Remove-MigrationVerifiedFile -CommandType Function).ScriptBlock

function Invoke-FamilyCase([string]$case) {
    $BaseDir = Join-Path $Sandbox $case
    $old = Join-Path $BaseDir old
    $new = Join-Path $BaseDir new
    $logs = Join-Path $BaseDir logs
    $vault = Join-Path $BaseDir vault
    $idFile = Join-Path $BaseDir task
    $subNew = Join-Path $new 'Bilibili\合集'

    if ($Phase -eq 'read') {
        $job = [IO.File]::ReadAllText($idFile).Trim()
        if ($case -in 'tampered_sibling','forged_family','cleanup_refused_damaged_target','partial_race') {
            $failed = $false
            try { $null = Invoke-MigrationTask $logs $vault 'inspect-family' -Task $job -Group 0 }
            catch [IO.InvalidDataException] { $failed = $true }
            if (!$failed) { throw "$case inspect-family should fail closed" }
            return
        }
        $res = Invoke-MigrationTask $logs $vault 'inspect-family' -Task $job -Group 0
        if ($case -in 'complete','collision_desktop') {
            if ($res.Status -cne 'cleaned') { throw "$case expected cleaned, got $($res.Status)" }
            if ($res.RetainedParts.Count -ne 0 -or $res.RetainedSources.Count -ne 0) { throw "$case unexpected retained files" }
        } elseif ($case -in 'partial_before','partial_after','partial_unsupported') {
            if ($res.Status -cne 'partial') { throw "$case expected partial, got $($res.Status)" }
            if ($res.Members[0].Status -cne 'committed') { throw "$case member 0 expected committed" }
            if ($case -eq 'partial_before' -and $res.Members[1].Status -cne 'pending') { throw "$case member 1 expected pending" }
            if ($case -eq 'partial_after' -and $res.Members[1].Status -cne 'linked') { throw "$case member 1 expected linked" }
            if ($case -eq 'partial_unsupported' -and $res.Members[1].Status -cne 'pending') { throw "$case member 1 expected pending" }
        } elseif ($case -eq 'cleanup_refused_uncommitted') {
            if ($res.Status -cne 'staged') { throw "$case expected staged, got $($res.Status)" }
        } elseif ($case -in 'cleanup_part_blocked','cleanup_source_blocked','cleanup_crash') {
            if ($res.Status -cne 'cleanup_incomplete') { throw "$case expected cleanup_incomplete, got $($res.Status)" }
            if ($res.RetainedSources.Count -lt 1) { throw "$case expected retained sources" }
            if ($case -eq 'cleanup_part_blocked' -and ($res.RetainedParts.Count -lt 1 -or $res.RetainedSources.Count -ne 4)) {
                throw "$case expected retained parts and all 4 sources"
            }
        } else {
            throw "unhandled case $case"
        }
        return
    }

    $plan = New-DownloadMigrationPlan $old $new
    if ($plan.Families.Count -ne 1 -or $plan.Families[0].Files.Count -ne 4) { throw "$case unexpected plan count" }
    $snap = New-MigrationSnapshot $plan
    $approved = Confirm-MigrationSnapshot $snap -Approve
    $ready = if ($case -eq 'complete') { Initialize-MigrationDirectories $approved } else { $approved }
    $job = Invoke-MigrationTask $logs $vault begin -Ticket $ready
    [IO.File]::WriteAllText($idFile,$job)

    if ($case -eq 'cleanup_refused_uncommitted') {
        for ($i = 0; $i -lt 4; $i++) { [void](Invoke-MigrationTask $logs $vault stage -Task $job -Ticket $ready -Group 0 -Index $i) }
        $refused = $false
        try { $null = Invoke-MigrationTask $logs $vault 'cleanup-family' -Task $job -Ticket $ready -Group 0 } catch { $refused = $true }
        if (!$refused) { throw 'cleanup-family must refuse uncommitted family' }
        return
    }

    $linkCounter = @{n=0}
    $unlinkCounter = @{n=0}
    function New-MigrationFinalLink([string]$from, [string]$to) {
        $linkCounter.n++
        if ($linkCounter.n -eq 2) {
            if ($case -eq 'partial_before') { [Environment]::Exit(74) }
            if ($case -eq 'partial_race') { [IO.File]::WriteAllText($to,'rival-race') }
            if ($case -eq 'partial_unsupported') { throw 'unsupported link' }
        }
        & $realLink $from $to
        if ($linkCounter.n -eq 2 -and $case -eq 'partial_after') { [Environment]::Exit(75) }
    }
    function Remove-MigrationVerifiedFile([string]$path, [string]$expectedId, [long]$size, [long]$ticks, [uint32]$links, [string]$expectedDigest = '') {
        $unlinkCounter.n++
        if ($case -eq 'cleanup_part_blocked' -and $unlinkCounter.n -eq 2) { throw [IO.IOException]::new('simulated part unlink blocked') }
        if ($case -eq 'cleanup_source_blocked' -and $unlinkCounter.n -eq 6) { throw [UnauthorizedAccessException]::new('simulated source locked') }
        if ($case -eq 'cleanup_crash' -and $unlinkCounter.n -eq 6) { [Environment]::Exit(76) }
        & $realUnlink $path $expectedId $size $ticks $links $expectedDigest
    }

    if ($case -in 'partial_before','partial_after','partial_race','partial_unsupported') {
        $failed = $false
        try { $null = Invoke-MigrationTask $logs $vault 'commit-family' -Task $job -Ticket $ready -Group 0 } catch { $failed = $true }
        if (!$failed) { throw "$case commit-family should have failed" }
        $refused = $false
        try { $null = Invoke-MigrationTask $logs $vault 'cleanup-family' -Task $job -Ticket $ready -Group 0 } catch { $refused = $true }
        if (!$refused) { throw "$case cleanup-family must refuse partial family" }
        return
    }

    if ($case -eq 'forged_family') {
        for ($i = 0; $i -lt 4; $i++) { [void](Invoke-MigrationTask $logs $vault stage -Task $job -Ticket $ready -Group 0 -Index $i) }
        [void](Invoke-MigrationTask $logs $vault commit -Task $job -Ticket $ready -Group 0 -Index 0)
        Copy-Item -LiteralPath (Join-Path $logs "$job.0.0.committed") -Destination (Join-Path $logs "$job.0.family") -Force
        $refused = $false
        try { $null = Invoke-MigrationTask $logs $vault 'cleanup-family' -Task $job -Ticket $ready -Group 0 } catch { $refused = $true }
        if (!$refused) { throw 'forged .family must be refused' }
        return
    }

    $res = Invoke-MigrationTask $logs $vault 'commit-family' -Task $job -Ticket $ready -Group 0
    if ($res.Status -cne 'committed') { throw "$case expected committed" }

    if ($case -eq 'tampered_sibling') {
        $t0 = Join-Path $subNew ([IO.Path]::GetFileName($plan.Families[0].Files[0].Target))
        [VdMigrationIO]::Link($t0, (Join-Path $BaseDir 'extra-3rd-link'))
        return
    }

    if ($case -eq 'cleanup_refused_damaged_target') {
        $t0 = Join-Path $subNew ([IO.Path]::GetFileName($plan.Families[0].Files[0].Target))
        $bytes = [IO.File]::ReadAllBytes($t0); $bytes[0] = $bytes[0] -bxor 0xFF
        [IO.File]::WriteAllBytes($t0,$bytes)
        $refused = $false
        try { $null = Invoke-MigrationTask $logs $vault 'cleanup-family' -Task $job -Ticket $ready -Group 0 } catch { $refused = $true }
        if (!$refused) { throw 'damaged target must block cleanup-family' }
        return
    }

    $cln = Invoke-MigrationTask $logs $vault 'cleanup-family' -Task $job -Ticket $ready -Group 0
    if ($case -in 'complete','collision_desktop') {
        if ($cln.Status -cne 'cleaned') { throw "$case expected cleaned, got $($cln.Status)" }
    } elseif ($case -in 'cleanup_part_blocked','cleanup_source_blocked') {
        if ($cln.Status -cne 'cleanup_incomplete') { throw "$case expected cleanup_incomplete, got $($cln.Status)" }
    }
}

foreach ($c in $spec.cases) { Invoke-FamilyCase $c }
