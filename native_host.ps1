#Requires -Version 5.1
# Video Downloader Companion — Chrome / Edge Native Messaging Host (Windows)
# Protocol: 4-byte Little-Endian uint32 length prefix + UTF-8 JSON on stdin/stdout.
# Single-instance + IPC Queue architecture:
#   - Never kills an active download/burn window!
#   - If GUI is running: writes job into %TEMP%\vd_gui_inbox\ and brings window to front.
#   - Running GUI decides: same video -> focus only; idle -> switch draft in-place; busy -> keep active queue running & load new video for enqueue!
# IMPORTANT: NEVER write anything to PowerShell stdout (no Write-Output / Write-Host)!

$ErrorActionPreference = 'Stop'
$AppVersion   = 'v1.7.0'
$BaseDir      = Split-Path -Parent $MyInvocation.MyCommand.Path
$GuiScript    = Join-Path $BaseDir 'gui_downloader.ps1'
$InstanceFile = Join-Path $env:TEMP 'vd_gui_instance.json'
$InboxDir     = Join-Path $env:TEMP 'vd_gui_inbox'

$stdin  = [Console]::OpenStandardInput()
$stdout = [Console]::OpenStandardOutput()
$utf8NoBom = [System.Text.UTF8Encoding]::new($false)

Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class VdNativeWin32 {
    [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool AllowSetForegroundWindow(int dwProcessId);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct STARTUPINFO {
        public int cb; public string lpReserved; public string lpDesktop; public string lpTitle;
        public int dwX; public int dwY; public int dwXSize; public int dwYSize;
        public int dwXCountChars; public int dwYCountChars; public int dwFillAttribute;
        public int dwFlags; public short wShowWindow; public short cbReserved2;
        public IntPtr lpReserved2; public IntPtr hStdInput; public IntPtr hStdOutput; public IntPtr hStdError;
    }
    [StructLayout(LayoutKind.Sequential)]
    public struct PROCESS_INFORMATION {
        public IntPtr hProcess; public IntPtr hThread; public int dwProcessId; public int dwThreadId;
    }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool CreateProcessW(
        string lpApplicationName, string lpCommandLine, IntPtr lpProcessAttributes, IntPtr lpThreadAttributes,
        bool bInheritHandles, uint dwCreationFlags, IntPtr lpEnvironment, string lpCurrentDirectory,
        ref STARTUPINFO lpStartupInfo, out PROCESS_INFORMATION lpProcessInformation);
    [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr hObject);

    public static int StartDetachedNoWindow(string exePath, string args, string workDir) {
        STARTUPINFO si = new STARTUPINFO();
        si.cb = Marshal.SizeOf(typeof(STARTUPINFO));
        si.dwFlags = 0x00000001; // STARTF_USESHOWWINDOW
        si.wShowWindow = 0;      // SW_HIDE
        PROCESS_INFORMATION pi;
        string cmdLine = "\"" + exePath + "\" " + args;
        // Firefox closes its Native Messaging job after a one-shot reply.
        // Keep the user's independent WPF window alive after that reply.
        const uint hiddenGroup = 0x08000200; // CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP
        const uint independent = 0x01000000; // CREATE_BREAKAWAY_FROM_JOB
        bool ok = CreateProcessW(exePath, cmdLine, IntPtr.Zero, IntPtr.Zero, false,
            hiddenGroup | independent, IntPtr.Zero, workDir, ref si, out pi);
        if (!ok && Marshal.GetLastWin32Error() == 5) // job disallows breakaway
            ok = CreateProcessW(exePath, cmdLine, IntPtr.Zero, IntPtr.Zero, false,
                hiddenGroup, IntPtr.Zero, workDir, ref si, out pi);
        if (!ok) return 0;
        int pid = pi.dwProcessId;
        CloseHandle(pi.hThread);
        CloseHandle(pi.hProcess);
        return pid;
    }
}
"@ -ErrorAction SilentlyContinue

function Read-ExactBytes([System.IO.Stream]$stream, [int]$count) {
    $buf = New-Object byte[] $count
    $offset = 0
    while ($offset -lt $count) {
        $n = $stream.Read($buf, $offset, $count - $offset)
        if ($n -le 0) { return $null }
        $offset += $n
    }
    return ,$buf
}

function Send-NativeMessage($payloadObj) {
    $json = $payloadObj | ConvertTo-Json -Compress -Depth 6
    $bytes = $utf8NoBom.GetBytes($json)
    $lenBytes = [System.BitConverter]::GetBytes([uint32]$bytes.Length)
    $stdout.Write($lenBytes, 0, 4)
    $stdout.Write($bytes, 0, $bytes.Length)
    $stdout.Flush()
}

function Test-WebUrl([string]$url) {
    $uri = $null
    return ($url -match '^https?://' -and $url -notmatch '[\s\x00-\x1f\x7f\\"]' -and
        [Uri]::TryCreate($url, [UriKind]::Absolute, [ref]$uri) -and $uri.Host -and
        -not $uri.UserInfo -and $uri.Port -ne 0)
}

function Detect-SiteFromUrl([string]$url) {
    if (-not (Test-WebUrl $url)) { return '通用站点' }
    $domain = ([Uri]$url).Host.TrimEnd('.')
    if ($domain -match '(^|\.)(bilibili\.com|b23\.tv|bili2233\.cn)$') { return 'Bilibili' }
    if ($domain -match '(^|\.)(youtube\.com|youtu\.be)$') { return 'YouTube' }
    if ($domain -match '(^|\.)(douyin\.com|iesdouyin\.com)$') { return 'Douyin' }
    if ($domain -match '(^|\.)(twitter\.com|x\.com)$') { return 'X/Twitter' }
    return '通用站点'
}

function Get-CanonicalVideoKey([string]$url) {
    $u = ([string]$url).Trim()
    if ($u -match '(?i)^https?://(?:[a-z0-9-]+\.)*bilibili\.com/video/(BV[0-9A-Za-z]+|av\d+)') {
        $vid = $Matches[1]
        $pNum = '1'
        if ($u -match '(?i)[?&]p=(\d+)') { $pNum = $Matches[1] }
        return "bili:$($vid):p$pNum"
    }
    if ($u -match '(?i)^https?://(?:[a-z0-9-]+\.)*bilibili\.com/bangumi/play/(ep\d+|ss\d+)') {
        return "bili:$($Matches[1].ToLowerInvariant())"
    }
    if ($u -match '(?i)^https?://(?:[a-z0-9-]+\.)*(?:youtube\.com/watch\?[^#]*[?&]v=|youtube\.com/watch\?v=|youtu\.be/|youtube\.com/shorts/)([A-Za-z0-9_-]{6,})') {
        return "yt:$($Matches[1])"
    }
    try {
        $uri = [System.Uri]::new($u)
        $path = $uri.AbsolutePath.TrimEnd('/')
        return "$($uri.Scheme.ToLowerInvariant())://$($uri.Authority.ToLowerInvariant())$path$($uri.Query)"
    } catch {
        return $u.Split('#')[0].TrimEnd('/')
    }
}

function Write-FileAtomicUtf8NoBom([string]$destPath, [string]$content) {
    $dir = Split-Path -Parent $destPath
    if (-not (Test-Path -LiteralPath $dir)) {
        [void](New-Item -ItemType Directory -Path $dir -Force)
    }
    $tmp = Join-Path $dir ("_tmp_nm_{0}_{1}.tmp" -f $PID, [Guid]::NewGuid().ToString('N').Substring(0, 8))
    try {
        [IO.File]::WriteAllText($tmp, $content, $utf8NoBom)
        if (Test-Path -LiteralPath $destPath) {
            [IO.File]::Replace($tmp, $destPath, [NullString]::Value)
        } else {
            [IO.File]::Move($tmp, $destPath)
        }
    } finally {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
}

function Read-ExistingInstance {
    if (-not (Test-Path -LiteralPath $InstanceFile)) { return $null }
    try {
        $obj = [System.IO.File]::ReadAllText($InstanceFile, $utf8NoBom) | ConvertFrom-Json
        if (-not $obj -or -not $obj.pid) { return $null }
        $proc = Get-Process -Id ([int]$obj.pid) -ErrorAction SilentlyContinue
        if (-not $proc -or $proc.HasExited) { return $null }
        $pname = ([string]$proc.ProcessName).ToLowerInvariant()
        if ($pname -notin @('powershell','pwsh')) { return $null }
        if (-not $obj.processStartUtc -or $proc.StartTime.ToUniversalTime().Ticks -ne [long]$obj.processStartUtc) { return $null }
        $known = @()
        if ($obj.knownKeys) { $known = @($obj.knownKeys | ForEach-Object { [string]$_ }) }
        elseif ($obj.canonicalKey) { $known = @([string]$obj.canonicalKey) }
        return [PSCustomObject]@{
            Pid          = [int]$obj.pid
            Hwnd         = if ($obj.hwnd) { [IntPtr]::new([long]$obj.hwnd) } else { [IntPtr]::Zero }
            CanonicalKey = [string]$obj.canonicalKey
            KnownKeys    = $known
            IsBusy       = [bool]$obj.isBusy
            Url          = [string]$obj.url
            Process      = $proc
        }
    } catch { return $null }
}

function Write-InstanceState([int]$guiPid, [long]$hwnd, [string]$url, [string]$canonicalKey, [bool]$isBusy = $false) {
    $startTicks = 0L
    try {
        $gp = Get-Process -Id $guiPid -ErrorAction SilentlyContinue
        if ($gp -and -not $gp.HasExited) { $startTicks = $gp.StartTime.ToUniversalTime().Ticks }
    } catch {}
    $obj = @{
        pid             = $guiPid
        processStartUtc = $startTicks
        baseDir         = $BaseDir
        hwnd            = $hwnd
        url             = $url
        canonicalKey    = $canonicalKey
        knownKeys       = @($canonicalKey)
        isBusy          = $isBusy
        updatedAt       = (Get-Date).ToString('o')
    }
    Write-FileAtomicUtf8NoBom -destPath $InstanceFile -content ($obj | ConvertTo-Json -Compress)
}

function Focus-ExistingWindow([int]$targetPid, [IntPtr]$hwnd) {
    $h = $hwnd
    if ($h -eq [IntPtr]::Zero -or -not [VdNativeWin32]::IsWindow($h)) {
        for ($i = 0; $i -lt 25; $i++) {
            Start-Sleep -Milliseconds 60
            $cur = Read-ExistingInstance
            if ($cur -and $cur.Pid -eq $targetPid -and $cur.Hwnd -ne [IntPtr]::Zero -and [VdNativeWin32]::IsWindow($cur.Hwnd)) {
                $h = $cur.Hwnd
                break
            }
        }
    }
    if ($h -eq [IntPtr]::Zero) {
        try {
            $p = Get-Process -Id $targetPid -ErrorAction SilentlyContinue
            if ($p -and $p.MainWindowHandle -ne [IntPtr]::Zero) { $h = $p.MainWindowHandle }
        } catch {}
    }
    if ($h -ne [IntPtr]::Zero -and [VdNativeWin32]::IsWindow($h)) {
        if ([VdNativeWin32]::IsIconic($h)) {
            [void][VdNativeWin32]::ShowWindow($h, 9) # SW_RESTORE
        } else {
            [void][VdNativeWin32]::ShowWindow($h, 5) # SW_SHOW
        }
        [void][VdNativeWin32]::AllowSetForegroundWindow($targetPid)
        $SWP_FLAGS = [uint32](0x0001 -bor 0x0002 -bor 0x0040)
        [void][VdNativeWin32]::SetWindowPos($h, [IntPtr]::new(-1), 0, 0, 0, 0, $SWP_FLAGS)
        [void][VdNativeWin32]::SetWindowPos($h, [IntPtr]::new(-2), 0, 0, 0, 0, $SWP_FLAGS)
        [void][VdNativeWin32]::SetForegroundWindow($h)
        return $true
    }
    return $false
}

function Sync-SiteCookies([string]$site, [bool]$hasLoginCookie, [string]$cookiesNetscape) {
    $result = @{ Synced = $false; SyncedFile = ''; TempCookieFile = '' }
    if ([string]::IsNullOrWhiteSpace($cookiesNetscape)) { return $result }

    if ($site -eq 'Bilibili') {
        if ($hasLoginCookie -and $cookiesNetscape -match '(?m)\tSESSDATA\t\S+') {
            Write-FileAtomicUtf8NoBom -destPath (Join-Path $BaseDir 'bilibili_cookies.txt') -content $cookiesNetscape
            $result.Synced = $true; $result.SyncedFile = 'bilibili_cookies.txt'
        }
    } elseif ($site -eq 'YouTube') {
        if ($hasLoginCookie -and $cookiesNetscape -match '(?m)\t(SAPISID|__Secure-3PAPISID|LOGIN_INFO|SID)\t\S+') {
            Write-FileAtomicUtf8NoBom -destPath (Join-Path $BaseDir 'youtube_cookies.txt') -content $cookiesNetscape
            $result.Synced = $true; $result.SyncedFile = 'youtube_cookies.txt'
        }
    } else {
        $tmpCk = Join-Path $env:TEMP ("vd_cookie_{0}.txt" -f [Guid]::NewGuid().ToString('N').Substring(0, 12))
        [System.IO.File]::WriteAllText($tmpCk, $cookiesNetscape, $utf8NoBom)
        $result.Synced = $true; $result.SyncedFile = 'session'; $result.TempCookieFile = $tmpCk
    }
    return $result
}

function Start-MinimalGuiProcess([string]$jobFilePath) {
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $args  = "-STA -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$GuiScript`" -JobFile `"$jobFilePath`""
    return [VdNativeWin32]::StartDetachedNoWindow($psExe, $args, $BaseDir)
}

try {
    while ($true) {
        $lenBuf = Read-ExactBytes -stream $stdin -count 4
        if ($null -eq $lenBuf) { break }

        $msgLen = [System.BitConverter]::ToUInt32($lenBuf, 0)
        if ($msgLen -eq 0 -or $msgLen -gt 8388608) {
            Send-NativeMessage @{ ok = $false; error = "Invalid message length: $msgLen" }
            break
        }

        $payloadBuf = Read-ExactBytes -stream $stdin -count ([int]$msgLen)
        if ($null -eq $payloadBuf) { break }

        $rawJson = $utf8NoBom.GetString($payloadBuf)
        $msg = $null
        try {
            $msg = $rawJson | ConvertFrom-Json
        } catch {
            Send-NativeMessage @{ ok = $false; error = 'Malformed JSON payload' }
            continue
        }

        $action = if ($msg -and $msg.action) { [string]$msg.action } else { '' }

        if ($action -eq 'ping') {
            Send-NativeMessage @{
                ok       = $true
                version  = $AppVersion
                baseDir  = $BaseDir
                host     = 'windows'
                guiReady = (Test-Path -LiteralPath $GuiScript)
            }
            continue
        }

        if ($action -eq 'download') {
            $url = if ($msg.url) { ([string]$msg.url).Trim() } else { '' }
            if (-not (Test-WebUrl $url)) {
                Send-NativeMessage @{ ok = $false; error = '无效的网页链接（仅支持 http/https）' }
                continue
            }
            if (-not (Test-Path -LiteralPath $GuiScript)) {
                Send-NativeMessage @{ ok = $false; error = "未找到极简窗口程序 gui_downloader.ps1（$BaseDir）" }
                continue
            }

            $mode = if ($msg.mode) { [string]$msg.mode } else { 'window' }
            if ($mode -notin @('window', 'best_mp4', 'best_1080', 'video_only', 'audio_mp3')) { $mode = 'window' }

            $theme = if ($msg.theme -and ([string]$msg.theme) -in @('dark', 'light')) { [string]$msg.theme } else { 'system' }

            $site = Detect-SiteFromUrl $url
            $hasLogin = ($msg.hasLoginCookie -is [bool] -and $msg.hasLoginCookie)
            $ckText   = if ($msg.cookiesNetscape) { [string]$msg.cookiesNetscape } else { '' }
            $ckRes    = Sync-SiteCookies -site $site -hasLoginCookie $hasLogin -cookiesNetscape $ckText
            $canonKey = Get-CanonicalVideoKey $url

            $jobPayload = @{
                url            = $url
                canonicalKey   = $canonKey
                title          = if ($msg.title) { [string]$msg.title } else { '' }
                mode           = $mode
                theme          = $theme
                site           = $site
                cookieSynced   = [bool]$ckRes.Synced
                syncedFile     = [string]$ckRes.SyncedFile
                tempCookieFile = [string]$ckRes.TempCookieFile
                createdAt      = (Get-Date).ToString('o')
            }

            $mutex = [System.Threading.Mutex]::new($false, 'Local\SteamwoodVideoDownloaderSingleInstance')
            $locked = $false
            $delivered = $false
            $jobPath = $null
            try {
                try { $locked = $mutex.WaitOne(4000) } catch [System.Threading.AbandonedMutexException] { $locked = $true }
                if (-not $locked) { throw "下载队列繁忙，请稍后重试。" }
                $existing = Read-ExistingInstance

                if ($existing) {
                    $alreadyKnown = ($canonKey -cin $existing.KnownKeys)
                    # Deliver via IPC inbox (never kill running downloads!)
                    if (-not $alreadyKnown -or $mode -ne 'window') {
                        if (-not (Test-Path -LiteralPath $InboxDir)) {
                            [void](New-Item -ItemType Directory -Path $InboxDir -Force)
                        }
                        $inboxName = "{0}_{1}.json" -f [DateTime]::UtcNow.Ticks, [Guid]::NewGuid().ToString('N').Substring(0, 8)
                        Write-FileAtomicUtf8NoBom -destPath (Join-Path $InboxDir $inboxName) -content ($jobPayload | ConvertTo-Json -Depth 4)
                        $delivered = $true
                    } elseif ($ckRes.TempCookieFile -and (Test-Path -LiteralPath $ckRes.TempCookieFile)) {
                        Remove-Item -LiteralPath $ckRes.TempCookieFile -Force -ErrorAction SilentlyContinue
                    }

                    $focused = Focus-ExistingWindow -targetPid $existing.Pid -hwnd $existing.Hwnd
                    $act = if ($alreadyKnown) { 'focused' } elseif ($existing.IsBusy) { 'queued' } else { 'replaced' }
                    Send-NativeMessage @{
                        ok           = $true
                        version      = $AppVersion
                        site         = $site
                        cookieSynced = [bool]$ckRes.Synced
                        syncedFile   = [string]$ckRes.SyncedFile
                        actionTaken  = $act
                        focused      = $focused
                        pid          = $existing.Pid
                    }
                    continue
                }

                # Clean any stale orphaned inbox items from a crashed prior session
                if (Test-Path -LiteralPath $InboxDir) {
                    Get-ChildItem -LiteralPath $InboxDir -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d+_[a-f0-9]{8}\.json$' } | Remove-Item -Force -ErrorAction SilentlyContinue
                }

                $jobId = [Guid]::NewGuid().ToString('N').Substring(0, 12)
                $jobPath = Join-Path $env:TEMP "vd_gui_job_$jobId.json"
                [System.IO.File]::WriteAllText($jobPath, ($jobPayload | ConvertTo-Json -Depth 4), $utf8NoBom)

                $childPid = Start-MinimalGuiProcess -jobFilePath $jobPath
                if ($childPid -gt 0) {
                    $delivered = $true
                    Write-InstanceState -guiPid $childPid -hwnd 0 -url $url -canonicalKey $canonKey -isBusy ($mode -ne 'window')
                }
                Send-NativeMessage @{
                    ok           = ($childPid -gt 0)
                    version      = $AppVersion
                    site         = $site
                    cookieSynced = [bool]$ckRes.Synced
                    syncedFile   = [string]$ckRes.SyncedFile
                    actionTaken  = 'launched'
                    pid          = $childPid
                }
            } finally {
                if (-not $delivered) {
                    foreach ($item in @($jobPath, $ckRes.TempCookieFile)) {
                        if ($item) { Remove-Item -LiteralPath $item -Force -ErrorAction SilentlyContinue }
                    }
                }
                if ($locked) { try { $mutex.ReleaseMutex() } catch {} }
                $mutex.Dispose()
            }
            continue
        }

        Send-NativeMessage @{ ok = $false; error = "Unsupported action: $action" }
    }
} catch {
    try {
        Send-NativeMessage @{ ok = $false; error = $_.Exception.Message }
    } catch {}
}
