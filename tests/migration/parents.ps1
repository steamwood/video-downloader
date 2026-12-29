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
function Invoke-ParentCase($case) {
    $BaseDir = Join-Path $Sandbox $case
    $old = Join-Path $BaseDir old
    $parent = Join-Path $BaseDir parent
    $new = Join-Path $parent new
    $site = Join-Path $new Bilibili
    $one = Join-Path $site one
    $saved = Join-Path $BaseDir saved
    $plan = New-DownloadMigrationPlan $old $new
    $snap = New-MigrationSnapshot $plan
    if ($plan.Families.Count -ne 3 -or [IO.Directory]::Exists($site) -or
        [IO.Directory]::Exists($new) -ne ($case -notin 'missing','replaced','cancel')) { throw 'preview changed target' }
    $ticket = Confirm-MigrationSnapshot $snap -Approve:($case -ne 'cancel')
    if ($case -eq 'cancel') {
        if ($null -ne $ticket) { throw 'approved cancel' }
        $ticket = $snap
    }
    if ($case -eq 'replaced') {
        [IO.Directory]::Move($parent,$saved)
        [void][IO.Directory]::CreateDirectory($parent)
    }
    if ($case -eq 'occupied') { [void][IO.Directory]::CreateDirectory($site) }
    if ($case -eq 'source-change') { [IO.File]::WriteAllText((Join-Path $old $spec.sub),'changed') }
    if ($case -eq 'late') { [void][IO.Directory]::CreateDirectory((Join-Path $old late)) }
    try { $ready = Initialize-MigrationDirectories $ticket }
    catch {
        if ($case -notin 'cancel','replaced','occupied','source-change') { throw }
        return 'refused'
    }
    $copy = $ready.Json | ConvertFrom-Json
    $i = [Array]::IndexOf([object[]]$copy.Families.Directory,$one)
    if ($i -lt 0 -or $copy.Families.Count -ne 3) { throw 'plan changed' }
    if ($case -eq 'after') {
        [IO.Directory]::Move($one,$saved)
        [void][IO.Directory]::CreateDirectory($one)
        try { $null = New-MigrationStage $ready $i 0 } catch { return 'changed' }
        throw 'staged into a substituted directory'
    }
    $receipt = New-MigrationStage $ready $i 0
    if ([IO.Path]::GetDirectoryName($receipt.Path) -ne $one) { throw 'wrong parent' }
    return 'ok'
}
$results = @{}
foreach ($case in $spec.cases) { $results[$case] = Invoke-ParentCase $case }
[IO.File]::WriteAllText((Join-Path $Sandbox result.json),($results | ConvertTo-Json),[Text.UTF8Encoding]::new($false))
