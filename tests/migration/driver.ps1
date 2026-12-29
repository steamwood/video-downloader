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
function Read-Host { return $answers.Dequeue() }
function Invoke-Fixture($row) {
    $BaseDir = Join-Path $Sandbox $row.name
    $StateFile = Join-Path $BaseDir 'launcher.json'
    $DefaultDownloadDir = Join-Path $BaseDir 'old'
    $state = Load-LauncherState
    $newDir = Join-Path $BaseDir $row.target
    $answers = [Collections.Generic.Queue[string]]::new()
    if ($row.action -eq 'plan') {
        if ($null -ne $row.selected) {
            $plan = New-DownloadMigrationPlan $state.DownloadDir $newDir -SelectedMedia $row.selected
        } else { $plan = New-DownloadMigrationPlan $state.DownloadDir $newDir }
        [IO.File]::WriteAllText((Join-Path $DefaultDownloadDir 'late.bin'),'late')
        $pairs = foreach ($family in $plan.Families) {
            foreach ($item in $family.Files) {
                [PSCustomObject]@{source=$item.Source; target=$item.Target; bytes=$item.Bytes}
            }
        }
        return @{pairs=@($pairs); families=$plan.Families.Count}
    }
    if ($row.action -eq 'reject') {
        if ($row.name -eq 'protected-source') { $state.DownloadDir = $BaseDir }
        if ($row.name -eq 'protected-dest') { $BaseDir = $newDir }
        try { $null = New-DownloadMigrationPlan $state.DownloadDir $newDir }
        catch { return @{rejected=$true} }
        return @{rejected=$false}
    }
    if ($row.action -eq 'preview') { $answers.Enqueue('2'); $answers.Enqueue('') }
    elseif ($row.action -ne 'silent') { $answers.Enqueue([string]$row.answer) }
    $messages = @(Set-DownloadDirectoryWithMigration $state $newDir ($row.action -ne 'silent') 6>&1)
    return @{changed=$messages[-1]; path=$state.DownloadDir; output=($messages -join ' ')}
}
$rows = Get-Content (Join-Path $Sandbox cases.json) -Encoding UTF8 -Raw | ConvertFrom-Json
$result = @{}
foreach ($row in $rows) {
    try { $result[$row.name] = Invoke-Fixture $row }
    catch { $result[$row.name] = @{error="$($_.Exception.Message) at $($_.ScriptStackTrace)"} }
}
[IO.File]::WriteAllText((Join-Path $Sandbox result.json),($result | ConvertTo-Json -Depth 8),[Text.UTF8Encoding]::new($false))
