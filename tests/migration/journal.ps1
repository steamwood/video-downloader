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
$sync = (Get-Command Sync-MigrationJournal -CommandType Function).ScriptBlock
function Invoke-JournalCase($case) {
    $BaseDir = Join-Path $Sandbox $case
    $old = Join-Path $BaseDir old
    $new = Join-Path $BaseDir new
    $logs = Join-Path $BaseDir logs
    $plan = New-DownloadMigrationPlan $old $new
    $idx = [Array]::IndexOf([object[]]$plan.Families[0].Files.Source,$spec.media)
    if ($idx -le 0) { throw 'need media and sibling' }
    $snap = New-MigrationSnapshot $plan
    $ticket = Confirm-MigrationSnapshot $snap -Approve
    $task = 'a' * 32
    $key = [byte[]]::new(32)
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($key)
    if ($case -eq 'interrupted') { $key = [byte[]](1..32) }
    $record = Join-Path $logs "$task.0.$idx.stage"
    $counter = @{n=0}
    function Sync-MigrationJournal($stream) {
        $counter.n++
        if ($counter.n -eq 2 -and $case -eq 'intent-flush') { throw 'simulated intent flush' }
        if (($counter.n -eq 1 -and $case -eq 'begin-flush') -or ($counter.n -eq 3 -and $case -eq 'stage-flush')) {
            throw 'simulated journal flush'
        }
        & $sync $stream
        if ($spec.writer -and $counter.n -eq 3) { [Environment]::Exit(73) }
        if ($counter.n -eq 1 -and $case -eq 'publish-race') {
            [IO.File]::WriteAllText((Join-Path $logs "$task.begin"),'rival')
        }
    }
    function Invoke-Record($action) { Invoke-MigrationJournal $logs $task $key $ticket $action 0 $idx }
    function Assert-Refused($action) {
        try { $null = Invoke-Record $action } catch { return $_.Exception.Message }
        throw "unexpected success: $case $action"
    }
    if ($case -eq 'interrupted' -and !$spec.writer) {
        $null = Assert-Refused check
        return Assert-Refused stage
    }
    if ($case -eq 'unconfirmed') { $ticket = $snap }
    if ($case -eq 'invalid-id') { $task = '../bad' }
    if ($case -in 'unconfirmed','invalid-id','begin-flush','publish-race') { return Assert-Refused begin }
    $null = Invoke-Record begin
    if ($case -eq 'unknown') {
        [IO.File]::Copy((Join-Path $old $spec.media),(Join-Path $new $spec.stage))
        return Assert-Refused check
    }
    if ($case -eq 'intent-flush') { return Assert-Refused stage }
    if ($case -eq 'stage-rival') {
        [IO.File]::WriteAllText((Join-Path $new $spec.stage),'rival')
        function New-MigrationStageName { return $spec.stage }
        $null = Assert-Refused stage
        $null = Assert-Refused check
        return Assert-Refused stage
    }
    if ($case -eq 'stage-flush') {
        $reason = Assert-Refused stage
        $null = Assert-Refused check
        $null = Assert-Refused stage
        return $reason
    }
    $receipt = Invoke-Record stage
    $check = Invoke-Record check
    if (!$check.Id -or $check.Id -cne $receipt.Id -or $check.Path -cne $receipt.Path -or
        $check.Sha256 -cne $receipt.Sha256 -or $check.Size -ne $receipt.Size) { throw 'receipt mismatch' }
    if ($case -eq 'read') { return 'verified' }
    if ($case -eq 'repeat') {
        $reason = Assert-Refused stage
        $null = Invoke-Record check
        return $reason
    }
    if ($case -eq 'sibling') {
        $sub = [IO.Directory]::GetFiles($old,'*.srt')[0]
        [IO.File]::WriteAllText($sub,'changed')
    }
    if ($case -eq 'intent-corrupt') {
        $intent = [IO.Path]::ChangeExtension($record,'intent')
        $leaf = [IO.Path]::GetFileName($receipt.Path)
        [IO.File]::WriteAllText($intent,[IO.File]::ReadAllText($intent).Replace($leaf,$spec.stage))
    }
    if ($case -eq 'wrong-key') { $key[0] = $key[0] -bxor 1 }
    if ($case -eq 'wrong-plan') {
        $plan.Skipped++
        $ticket = Confirm-MigrationSnapshot (New-MigrationSnapshot $plan) -Approve
    }
    if ($case -eq 'truncated') {
        $bytes = [IO.File]::ReadAllBytes($record)
        [IO.File]::WriteAllBytes($record,$bytes[0..($bytes.Length-2)])
    }
    if ($case -eq 'forged') {
        $body = [IO.File]::ReadAllText($record)
        $leaf = [IO.Path]::GetFileName($receipt.Path)
        if (!$body.Contains($leaf)) { throw 'stage name missing' }
        [IO.File]::WriteAllText($record,$body.Replace($leaf,$spec.stage))
        [IO.File]::Copy($receipt.Path,(Join-Path $new $spec.stage))
    }
    if ($case -eq 'other-file') {
        $idx = 0
        foreach ($ext in 'intent','stage') {
            [IO.File]::Copy([IO.Path]::ChangeExtension($record,$ext),(Join-Path $logs "$task.0.0.$ext"))
        }
    }
    if ($case -eq 'other-task') {
        $task = 'b' * 32
        foreach ($p in [IO.Directory]::GetFiles($logs)) {
            [IO.File]::Copy($p,(Join-Path $logs ([IO.Path]::GetFileName($p).Replace(('a'*32),$task))))
        }
    }
    if ($case -eq 'replaced') {
        [IO.File]::Move($receipt.Path,(Join-Path $BaseDir saved))
        [IO.File]::Copy((Join-Path $old $spec.media),$receipt.Path)
    }
    if ($case -eq 'damaged') {
        $bytes = [IO.File]::ReadAllBytes($receipt.Path)
        $bytes[0] = 33
        [IO.File]::WriteAllBytes($receipt.Path,$bytes)
    }
    if ($case -eq 'occupied') { [IO.File]::WriteAllText((Join-Path $new $spec.media),'rival') }
    return Assert-Refused check
}
$results = @{}
foreach ($case in $spec.cases) { $results[$case] = Invoke-JournalCase $case }
[IO.File]::WriteAllText((Join-Path $Sandbox result.json),($results | ConvertTo-Json -Depth 5),[Text.UTF8Encoding]::new($false))
