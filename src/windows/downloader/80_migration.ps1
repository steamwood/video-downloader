function Get-CheckedDownloadPath([string]$path) {
    # Reject ambiguous Windows aliases before GetFullPath can erase them.
    if (!$path -or $path -match '^[\\/]{2}|^[A-Za-z]:(?![\\/])|[\x00-\x1f*?"<>|]' -or
        ($path -replace '^[A-Za-z]:','').Contains(':')) { throw '请使用本地文件夹的完整路径。' }
    foreach ($segment in ($path -split '[\\/]')) {
        if ($segment -eq '.') { continue }
        # The generated alias must fit in eight characters including '~' and all digits.
        $short = $segment -match '^[^. ]+~[0-9]+(?:\.[^. ]{1,3})?$' -and $segment.Split('.')[0].Length -le 8
        if ($short -or $segment -match '[. ]$|^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)') {
            throw '路径中有歧义，请使用完整目录名。'
        }
    }
    $dir = [IO.DirectoryInfo]::new([IO.Path]::GetFullPath($path))
    for ($part = $dir; $null -ne $part; $part = $part.Parent) {
        try { $attrs = [IO.File]::GetAttributes($part.FullName) }
        catch [IO.FileNotFoundException] { continue }
        catch [IO.DirectoryNotFoundException] { continue }
        if ($attrs -band [IO.FileAttributes]::ReparsePoint) {
            throw '请选择实际文件夹，不能使用文件、链接或目录联接。'
        }
        if (!($attrs -band [IO.FileAttributes]::Directory)) {
            throw [IO.IOException]::new('请选择实际文件夹，不能使用文件。')
        }
    }
    if (!$dir.Parent) { throw '请选择驱动器中的子文件夹。' }
    return $dir.FullName.TrimEnd('\')
}

function Test-IsProtectedMigrateDir([string]$dirPath) {
    $full = $dirPath.TrimEnd('\')
    foreach ($protected in @($BaseDir, $env:USERPROFILE, [Environment]::GetFolderPath('Desktop'),
            [Environment]::GetFolderPath('MyDocuments'), $env:TEMP)) {
        if ($protected -and $full -ieq $protected.TrimEnd('\')) { return $true }
    }
    foreach ($protected in @($env:SystemRoot, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData)) {
        if (!$protected) { continue }
        $prefix = $protected.TrimEnd('\')
        if ($full -ieq $prefix -or $full.StartsWith("$prefix\",[StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Test-MigrationShortcut([IO.FileInfo]$link, [string]$outputBase) {
    # Read only the small two-line .url written by this launcher. Never execute it.
    if ($link.Length -gt 16384) { return $false }
    try {
        $stream = $link.OpenRead()
        try {
            $buffer = [byte[]]::new(16385)
            $n = $stream.Read($buffer,0,$buffer.Length)
            if ($n -ne $link.Length) { return $false }
            $body = [Text.UTF8Encoding]::new($false,$true).GetString($buffer,0,$n)
        } finally { $stream.Dispose() }
        if ($body -cnotmatch '\A\[InternetShortcut\]\r?\nURL=([^\r\n]+)\r?\n?\z') { return $false }
        $url = $Matches[1]
        if (!(Test-WebUrl $url)) { return $false }
        $uri = [Uri]$url
        $path = $uri.AbsolutePath.TrimEnd('/')
        $domain = $uri.Host.TrimEnd('.').ToLowerInvariant()
        # Do not let Uri canonicalize a different path into a supported item route.
        if ($url.Split([char[]]'?#')[0] -match '%|/\.\.?(/|$)' -or $uri.Query.Contains(';')) { return $false }
        $params = ($uri.Query -replace '^\?','').Split('&')
        if (@($params | Where-Object { $_.Split('=')[0].Contains('%') }).Count) { return $false }
        $itemId = ''
        $pagePattern = ''
        if ($domain -cmatch '^(?:[a-z0-9-]+\.)*bilibili\.com$') {
            if ($path -cmatch '^/bangumi/play/((?:ep|ss)[0-9]+)$') { $itemId = $Matches[1] }
            elseif ($path -cmatch '^/video/(BV[A-Za-z0-9]+|av[0-9]+)$') {
                $itemId = $Matches[1]
                $pages = @($params | Where-Object { $_ -cmatch '^p(=|$)' })
                if ($pages.Count) {
                    if ($pages.Count -ne 1 -or $pages[0] -cnotmatch '^p=([1-9][0-9]*)$') { return $false }
                    $pagePattern = '(?:_p' + $Matches[1] + ')?'
                }
            }
        } elseif ((Detect-Site $url) -eq 'YouTube') {
            if ($domain -match '(^|\.)youtu\.be$') {
                if ($path -cmatch '^/([A-Za-z0-9_-]+)$') { $itemId = $Matches[1] }
            } elseif ($uri.AbsolutePath -ceq '/watch') {
                $keys = @($params | Where-Object { $_ -cmatch '^v(=|$)' })
                if ($keys.Count -eq 1 -and $keys[0] -cmatch '^v=([A-Za-z0-9_-]+)$') { $itemId = $Matches[1] }
            } elseif ($path -cmatch '^/(?:shorts|live)/([A-Za-z0-9_-]+)$') { $itemId = $Matches[1] }
        } else {
            $routes = @(
                '(?:douyin\.com|iesdouyin\.com)/(?:share/)?(?:video|note)/([0-9]+)'
                '(?:x\.com|twitter\.com)/(?:[A-Za-z0-9_]+|i/web)/status/([0-9]+)(?:/video/[1-9][0-9]*)?'
                'tiktok\.com/@[A-Za-z0-9_.-]+/video/([0-9]+)'
                'vimeo\.com/(?:video/)?([0-9]+)'
                'nicovideo\.jp/watch/((?:sm|so|nm)?[0-9]+)'
                'twitch\.tv/videos/([0-9]+)'
                'instagram\.com/(?:reel|p|tv)/([A-Za-z0-9_-]+)'
                'weibo\.com/[0-9]+/([A-Za-z0-9]+)'
                'xiaohongshu\.com/(?:explore|discovery/item)/([A-Za-z0-9]+)'
                'facebook\.com/[A-Za-z0-9_.-]+/videos/([0-9]+)'
                'acfun\.cn/v/(ac[0-9]+)'
                'iqiyi\.com/(v_[A-Za-z0-9]+)\.html'
                'v\.qq\.com/x/(?:cover/[A-Za-z0-9]+|page)/([A-Za-z0-9]+)\.html'
            )
            foreach ($route in $routes) {
                if ("$domain$path" -cmatch ('^(?:[a-z0-9-]+\.)*' + $route + '$')) {
                    $itemId = $Matches[1]
                    break
                }
            }
        }
        if (!$itemId) { return $false }
        $fmt = '[0-9][A-Za-z0-9_-]*(?:\+[0-9][A-Za-z0-9_-]*)*'
        $tail = ' \[' + [regex]::Escape($itemId) + $pagePattern + '(?:(?:-|\] \[)' + $fmt + ')?\](?: \[(?:字幕|双语字幕|VideoOnly)\])?\z'
        return $outputBase -cmatch $tail
    } catch { return $false }
    return $false
}

function Get-MigrationCandidates([IO.FileInfo[]]$files, [string]$selected) {
    $media = '^\.(mp4|mkv|webm|mov|flv|m4v|mp3|m4a|aac|flac|opus|ogg|wav)$'
    $sub = '^(?:(?:\.[a-z]{2,3}(?:-[a-z0-9]{2,8})*)?\.(srt|ass|vtt)|\.(?:danmaku\.)?xml)$'
    $groups = @{}
    if ($selected) {
        if ([IO.Path]::GetExtension($selected) -notmatch $media -or
            !($files | Where-Object { $_.Name.Equals($selected,[StringComparison]::OrdinalIgnoreCase) })) { return }
        $chosen = [IO.Path]::GetFileNameWithoutExtension($selected)
    }
    foreach ($file in $files) {
        if ($selected) {
            if (!$file.Name.StartsWith("$chosen.",[StringComparison]::OrdinalIgnoreCase)) { continue }
            $suffix = $file.Name.Substring($chosen.Length)
            $base = $file.Name.Substring(0,$chosen.Length) -creplace ' \(migrated_[1-9][0-9]*\)$',''
        } else {
            if ($file.Name -cnotmatch '^(.+ \[[A-Za-z0-9_+.-]+\](?: \[(?:字幕|双语字幕)\])?)(?: \(migrated_[1-9][0-9]*\))?(\..+)$') { continue }
            $base = $Matches[1]; $suffix = $Matches[2]
        }
        if ($suffix -match '\.xml$' -and $base -cnotmatch ' \[(?:BV[A-Za-z0-9]+|(?:av|ss|ep)[0-9]+)(?:_p[0-9]+)?(?:-|\])') { continue }
        if ($suffix -notmatch $media -and $suffix -notmatch $sub -and
            $suffix -notmatch '^(\.desktop|\.url)$|\.(part|aria2|ytdl)$') { continue }
        $stem = $file.Name.Substring(0,$file.Name.Length - $suffix.Length)
        $key = $stem.Normalize().ToUpperInvariant()
        if (!$groups.ContainsKey($key)) {
            $groups[$key] = [PSCustomObject]@{
                Stem=$stem; Base=$base; MediaCount=0; Valid=$true; Members=@{}
            }
        }
        $group = $groups[$key]
        try {
            if ($group.Stem -cne $stem -or $group.Members.ContainsKey($suffix) -or
                ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -or !$file.Length -or
                (Get-Item -LiteralPath $file.FullName -Force -ErrorAction Stop).LinkType) {
                $group.Valid = $false
            }
        } catch { $group.Valid = $false }
        if ($suffix -match $media) { $group.MediaCount++ }
        elseif ($suffix -cne '.url' -and $suffix -notmatch $sub) { $group.Valid = $false }
        $group.Members[$suffix] = $file
    }
    $keys = [string[]]@($groups.Keys)
    [Array]::Sort($keys,[StringComparer]::Ordinal)
    foreach ($key in $keys) {
        $group = $groups[$key]
        if (!$group.Valid -or $group.MediaCount -ne 1) { continue }
        if ($selected) {
            if ($group.Members.ContainsKey('.url')) { continue }
        } elseif (!$group.Members.ContainsKey('.url') -or
            !(Test-MigrationShortcut $group.Members['.url'] $group.Base)) { continue }
        if ($group.Members.ContainsKey('.xml')) {
            # Plain XML can be a personal document. Never parse external entities.
            try {
                $stream = $group.Members['.xml'].OpenRead()
                try {
                    $buffer = [byte[]]::new(4096)
                    $n = $stream.Read($buffer,0,$buffer.Length)
                    $header = [Text.Encoding]::UTF8.GetString($buffer,0,$n).TrimStart([char]0xfeff)
                } finally { $stream.Dispose() }
                if ($header -cnotmatch '^\s*(?:<\?xml[^>]*>\s*)?<i>\s*(?:<chatserver>chat\.bilibili\.com</chatserver>|<d p=")') {
                    $group.Members.Remove('.xml')
                }
            } catch { continue }
        }
        $group
    }
}

function New-DownloadMigrationPlan([string]$oldDir, [string]$newDir, [string]$SelectedMedia) {
    $ErrorActionPreference = 'Stop'
    $oldRoot = Get-CheckedDownloadPath $oldDir
    $newRoot = Get-CheckedDownloadPath $newDir
    if (![IO.Directory]::Exists($oldRoot) -or $oldRoot -ieq $newRoot -or
        $oldRoot.StartsWith("$newRoot\",[StringComparison]::OrdinalIgnoreCase) -or
        (Test-IsProtectedMigrateDir $oldRoot) -or (Test-IsProtectedMigrateDir $newRoot)) {
        throw '无法预览，请检查原目录和目标目录。'
    }
    $manual = $PSBoundParameters.ContainsKey('SelectedMedia')
    $selected = ''
    $families = [Collections.Generic.List[object]]::new()
    if ($manual) {
        # Only compare against names found by the usual safe walk. Never open the input directly.
        $pick = $SelectedMedia.Replace('/','\')
        if ($pick.StartsWith("$oldRoot\",[StringComparison]::OrdinalIgnoreCase)) {
            $pick = $pick.Substring($oldRoot.Length+1)
        }
        if (!$pick -or $pick -match '^\\|[:*?"<>|\x00-\x1F]|(^|\\)\.|\\$') {
            return [PSCustomObject]@{SourceRoot=$oldRoot; TargetRoot=$newRoot; Families=$families.AsReadOnly(); Skipped=0}
        }
        $selected = [IO.Path]::GetFileName($pick)
        $chosenParent = [IO.Path]::GetDirectoryName($pick)
    }
    $pending = [Collections.Generic.Stack[IO.DirectoryInfo]]::new()
    $pending.Push([IO.DirectoryInfo]::new($oldRoot))
    $skipped = 0
    while ($pending.Count) {
        $folder = $pending.Pop()
        $rel = $folder.FullName.Substring($oldRoot.Length).TrimStart('\')
        try {
            # Recheck before enumerating. An invalid child must not prevent unrelated families.
            [void](Get-CheckedDownloadPath $folder.FullName)
            $subdirs = $folder.GetDirectories()
            $files = $folder.GetFiles()
        } catch {
            if (!$rel) { throw }
            $skipped++; continue
        }
        # A blocked child is local to that subtree. Reparse points still reject the plan.
        try {
            $target = Get-CheckedDownloadPath ([IO.Path]::Combine($newRoot,$rel))
            $occupied = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            if ([IO.Directory]::Exists($target)) {
                foreach ($existing in ([IO.DirectoryInfo]::new($target)).GetFileSystemInfos()) {
                    [void]$occupied.Add($existing.Name.Normalize())
                }
            }
        } catch [IO.IOException],[UnauthorizedAccessException] {
            if (!$rel) { throw }
            $skipped++; continue
        }
        foreach ($subdir in $subdirs) {
            if ($manual) {
                $child = [IO.Path]::Combine($rel,$subdir.Name)
                if (!("$chosenParent\").StartsWith("$child\",[StringComparison]::OrdinalIgnoreCase)) { continue }
            }
            if (($subdir.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
                $subdir.FullName -ieq $newRoot -or $subdir.Name.StartsWith('.') -or
                (Test-IsProtectedMigrateDir $subdir.FullName)) { $skipped++; continue }
            $pending.Push($subdir)
        }
        if ($manual -and !$rel.Equals($chosenParent,[StringComparison]::OrdinalIgnoreCase)) { continue }
        $skipped += $files.Count
        foreach ($group in (Get-MigrationCandidates $files $selected)) {
            $suffixes = [string[]]@($group.Members.Keys)
            [Array]::Sort($suffixes,[StringComparer]::Ordinal)
            for ($idx = 0; $idx -lt 10000; $idx++) {
                $name = if ($idx) { "$($group.Base) (migrated_$idx)" } else { $group.Stem }
                $conflict = $false
                $tooLong = $false
                foreach ($suffix in $suffixes) {
                    $leaf = $name + $suffix
                    if ($leaf.Length -gt 255 -or [IO.Path]::Combine($target,$leaf).Length -ge 260) { $tooLong = $true; break }
                    if ($occupied.Contains($leaf.Normalize())) { $conflict = $true; break }
                }
                if ($tooLong) { break }
                if ($conflict) { continue }
                $items = foreach ($suffix in $suffixes) {
                    $file = $group.Members[$suffix]
                    [void]$occupied.Add(($name + $suffix).Normalize())
                    [PSCustomObject]@{
                        Source=[IO.Path]::Combine($rel,$file.Name)
                        Target=[IO.Path]::Combine($rel,$name + $suffix)
                        Bytes=$file.Length
                        ModifiedUtcTicks=$file.LastWriteTimeUtc.Ticks
                    }
                }
                $families.Add([PSCustomObject]@{Files=[Array]::AsReadOnly([object[]]$items)})
                $skipped -= $items.Count
                break
            }
        }
    }
    # S4 must revalidate this snapshot, never expand it by rescanning the source.
    return [PSCustomObject]@{
        SourceRoot=$oldRoot; TargetRoot=$newRoot; Families=$families.AsReadOnly(); Skipped=$skipped
    }
}

# S4a only. The settings menu must stay on the read-only S3 path.
function Initialize-MigrationHandles {
    if ('VdMigrationIO' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

public sealed class VdMigrationSnapshot {
    public readonly string Json;
    public readonly bool Approved;
    public VdMigrationSnapshot(string json) { Json = json; }
    private VdMigrationSnapshot(string json, bool approved) { Json = json; Approved = approved; }
    public VdMigrationSnapshot Confirm() { return new VdMigrationSnapshot(Json, true); }
}

public static class VdMigrationIO {
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    private static extern bool CreateDirectoryW(string name, IntPtr security);
    public static void CreateSingleDirectory(string path) {
        if (!CreateDirectoryW(path, IntPtr.Zero)) throw new Win32Exception(Marshal.GetLastWin32Error());
    }
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    private static extern bool MoveFileExW(string from, string to, uint flags);
    public static void PublishJournal(string from, string to) {
        // MOVEFILE_WRITE_THROUGH, without MOVEFILE_REPLACE_EXISTING or cross-volume fallback.
        if (!MoveFileExW(from, to, 8)) throw new Win32Exception(Marshal.GetLastWin32Error());
    }
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    private static extern bool CreateHardLinkW(string name, string existing, IntPtr security);
    public static void Link(string from, string to) {
        if (!CreateHardLinkW(to, from, IntPtr.Zero)) throw new Win32Exception(Marshal.GetLastWin32Error());
    }
    public static bool SameTag(string expected, string actual) {
        if (expected.Length != 64 || actual.Length != 64) return false;
        int diff = 0;
        for (int i = 0; i < 64; i++) diff |= expected[i] ^ actual[i];
        return diff == 0;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Info {
        public uint Attributes;
        public System.Runtime.InteropServices.ComTypes.FILETIME Created, Accessed, Modified;
        public uint Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
    }
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    private static extern SafeFileHandle CreateFileW(string name, uint access, uint share,
        IntPtr security, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError=true)]
    private static extern bool GetFileInformationByHandle(SafeFileHandle h, out Info info);
    [DllImport("kernel32.dll", SetLastError=true)]
    private static extern bool ReadFile(SafeFileHandle h, byte[] buf, uint toRead, out uint read, IntPtr overlapped);
    [DllImport("kernel32.dll", SetLastError=true)]
    private static extern bool SetFilePointerEx(SafeFileHandle h, long dist, out long newPos, uint method);
    [DllImport("kernel32.dll", SetLastError=true)]
    private static extern bool SetFileInformationByHandle(SafeFileHandle h, int infoClass, ref byte deleteFile, uint size);

    // OPEN_EXISTING | OPEN_REPARSE_POINT. No delete sharing. Deny writers on source/target files.
    public static SafeFileHandle Open(string path, bool directory) {
        var h = CreateFileW(path, directory ? 0x80u : 0x80000000u, directory ? 3u : 1u,
            IntPtr.Zero, 3, directory ? 0x02200000u : 0x00200000u, IntPtr.Zero);
        if (h.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error());
        return h;
    }
    public static string Sha256KeepOpen(SafeFileHandle h, long expectedSize) {
        long pos;
        if (!SetFilePointerEx(h, 0, out pos, 0)) throw new Win32Exception(Marshal.GetLastWin32Error());
        using (var sha = System.Security.Cryptography.SHA256.Create()) {
            var buf = new byte[1048576];
            long total = 0;
            uint got;
            while (true) {
                if (!ReadFile(h, buf, (uint)buf.Length, out got, IntPtr.Zero))
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                if (got == 0) break;
                sha.TransformBlock(buf, 0, (int)got, null, 0);
                total += got;
            }
            sha.TransformFinalBlock(buf, 0, 0);
            if (total != expectedSize) throw new IOException("Migration digest length mismatch");
            return BitConverter.ToString(sha.Hash).Replace("-", "").ToLowerInvariant();
        }
    }
    public static void UnlinkVerified(string path, string expectedId, long size, long ticks, uint links, string expectedDigest) {
        // Exclusive DELETE | GENERIC_READ handle with OPEN_REPARSE_POINT -> verify identity (+ optional SHA256) -> FileDispositionInfo(1).
        var h = CreateFileW(path, 0x80010000u, 0u, IntPtr.Zero, 3, 0x00200000u, IntPtr.Zero);
        if (h.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error());
        using (h) {
            if (!String.Equals(Id(h, false, size, ticks, links), expectedId, StringComparison.Ordinal))
                throw new IOException("Unlink identity mismatch");
            if (!String.IsNullOrEmpty(expectedDigest)) {
                using (var sha = System.Security.Cryptography.SHA256.Create()) {
                    var buf = new byte[1048576];
                    long total = 0;
                    uint got;
                    while (true) {
                        if (!ReadFile(h, buf, (uint)buf.Length, out got, IntPtr.Zero))
                            throw new Win32Exception(Marshal.GetLastWin32Error());
                        if (got == 0) break;
                        sha.TransformBlock(buf, 0, (int)got, null, 0);
                        total += got;
                    }
                    sha.TransformFinalBlock(buf, 0, 0);
                    string actual = BitConverter.ToString(sha.Hash).Replace("-", "").ToLowerInvariant();
                    if (total != size || !String.Equals(actual, expectedDigest, StringComparison.Ordinal))
                        throw new IOException("Unlink digest mismatch");
                }
            }
            byte del = 1;
            if (!SetFileInformationByHandle(h, 4, ref del, 1))
                throw new Win32Exception(Marshal.GetLastWin32Error());
        }
    }
    public static string Id(SafeFileHandle h, bool directory, long size, long ticks) {
        return Id(h, directory, size, ticks, 1);
    }
    public static string Id(SafeFileHandle h, bool directory, long size, long ticks, uint links) {
        Info i;
        if (!GetFileInformationByHandle(h, out i)) throw new Win32Exception(Marshal.GetLastWin32Error());
        if ((i.Attributes & 0x400) != 0 || ((i.Attributes & 16) != 0) != directory ||
            (i.IndexLow == 0 && i.IndexHigh == 0)) throw new IOException("Invalid migration handle");
        if (!directory) {
            long written = ((long)i.Modified.dwHighDateTime << 32) | (uint)i.Modified.dwLowDateTime;
            if (i.Links != links || (((long)i.SizeHigh << 32) | i.SizeLow) != size ||
                (ticks != 0 && DateTime.FromFileTimeUtc(written).Ticks != ticks))
                throw new IOException("Migration file changed");
        }
        return String.Format("{0:X8}:{1:X8}{2:X8}", i.Volume, i.IndexHigh, i.IndexLow);
    }
}
'@
}

function Get-MigrationDirectoryChain([string]$path, $pins, [switch]$Anchor) {
    # A protected parent may anchor a checked descendant, but is never the migration target.
    $dir = [IO.DirectoryInfo]::new($path)
    if (!$Anchor -or $dir.Parent) { [void](Get-CheckedDownloadPath $path) }
    if (!$Anchor -and (Test-IsProtectedMigrateDir $dir.FullName)) { throw '迁移目录不可用。' }
    $paths = [Collections.Generic.Stack[string]]::new()
    for ($part = $dir; $part; $part = $part.Parent) { $paths.Push($part.FullName) }
    $ids = foreach ($name in $paths) {
        $handle = [VdMigrationIO]::Open($name,$true)
        $pins.Add($handle)
        [VdMigrationIO]::Id($handle,$true,0,0)
    }
    return ($ids -join '/')
}

function Assert-MigrationTargetsFree($family, [string[]]$PublishedLeaves) {
    $exempt = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    if ($PublishedLeaves) {
        foreach ($l in $PublishedLeaves) { if ($l) { [void]$exempt.Add($l) } }
    }
    $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in ([IO.DirectoryInfo]::new($family.Directory)).GetFileSystemInfos()) {
        if ($exempt.Contains($entry.Name)) { continue }
        [void]$names.Add($entry.Name.Normalize())
    }
    foreach ($file in $family.Files) {
        if (!$names.Add([IO.Path]::GetFileName($file.Target).Normalize())) { throw '目标已被占用。' }
    }
}

function Open-MigrationFamily($plan, $family, $pins, $sources, [switch]$AllowMissing, [string[]]$PublishedLeaves) {
    $rel = [IO.Path]::GetDirectoryName($family.Files[0].Source)
    foreach ($item in $family.Files) {
        foreach ($path in @($item.Source,$item.Target)) {
            if (!$path -or [IO.Path]::IsPathRooted($path) -or $path -match '[:/]|(^|\\)\.{1,2}(\\|$)|\\$' -or
                [IO.Path]::GetDirectoryName($path) -cne $rel) { throw '计划路径无效。' }
        }
    }
    $src = [IO.Path]::Combine($plan.SourceRoot,$rel)
    $dst = [IO.Path]::Combine($plan.TargetRoot,$rel)
    $srcChain = Get-MigrationDirectoryChain $src $pins
    $anchor = [IO.DirectoryInfo]::new((Get-CheckedDownloadPath $dst))
    if (Test-IsProtectedMigrateDir $anchor.FullName) { throw '迁移目录不可用。' }
    $missing = [Collections.Generic.Stack[string]]::new()
    while ($AllowMissing -and $anchor.Parent) {
        try { [void][IO.File]::GetAttributes($anchor.FullName); break }
        catch [IO.FileNotFoundException],[IO.DirectoryNotFoundException] {
            $missing.Push($anchor.Name)
            $anchor = $anchor.Parent
        }
    }
    $dstChain = Get-MigrationDirectoryChain $anchor.FullName $pins -Anchor:($missing.Count -gt 0)
    if (!$missing.Count -and $srcChain.Split('/')[-1] -eq $dstChain.Split('/')[-1]) { throw '迁移目录相同。' }
    $files = foreach ($item in $family.Files) {
        $h = [VdMigrationIO]::Open([IO.Path]::Combine($plan.SourceRoot,$item.Source),$false)
        $pins.Add($h)
        $sources.Add($h)
        $id = [VdMigrationIO]::Id($h,$false,$item.Bytes,$item.ModifiedUtcTicks)
        [PSCustomObject]@{Source=$item.Source; Target=$item.Target; Bytes=$item.Bytes
            ModifiedUtcTicks=$item.ModifiedUtcTicks; Id=$id}
    }
    $opened = [PSCustomObject]@{SourceChain=$srcChain; TargetChain=$dstChain; Directory=$dst
        Missing=$missing.ToArray(); Files=@($files)}
    if (!$missing.Count) { Assert-MigrationTargetsFree $opened $PublishedLeaves }
    return $opened
}

function New-MigrationSnapshot($plan) {
    # Call before displaying the confirmation. Display the immutable JSON copy, never the live plan.
    $ErrorActionPreference = 'Stop'
    Initialize-MigrationHandles
    $old = Get-CheckedDownloadPath $plan.SourceRoot
    $new = Get-CheckedDownloadPath $plan.TargetRoot
    if ($old -cne $plan.SourceRoot -or $new -cne $plan.TargetRoot -or $old -ieq $new -or
        $old.StartsWith("$new\",[StringComparison]::OrdinalIgnoreCase) -or
        (Test-IsProtectedMigrateDir $old) -or (Test-IsProtectedMigrateDir $new)) { throw '迁移根目录无效。' }
    $groups = foreach ($family in $plan.Families) {
        $pins = [Collections.Generic.List[IDisposable]]::new()
        try { Open-MigrationFamily $plan $family $pins ([Collections.Generic.List[object]]::new()) -AllowMissing }
        finally { foreach ($h in $pins) { $h.Dispose() } }
    }
    $copy = [PSCustomObject]@{SourceRoot=$old; TargetRoot=$new; Families=@($groups); Skipped=$plan.Skipped}
    return [VdMigrationSnapshot]::new(($copy | ConvertTo-Json -Depth 8 -Compress))
}

function Confirm-MigrationSnapshot($snapshot, [switch]$Approve) {
    if ($Approve -and $snapshot -is [VdMigrationSnapshot]) { return $snapshot.Confirm() }
}

function Initialize-MigrationDirectories($ticket) {
    # Execution only, before journal begin. Reopen the frozen members, never rescan the source.
    $ErrorActionPreference = 'Stop'
    if ($ticket -isnot [VdMigrationSnapshot] -or !$ticket.Approved) { throw '未确认迁移。' }
    $plan = $ticket.Json | ConvertFrom-Json
    if (!$plan.Families.Count -or !$ticket.Json.Equals((New-MigrationSnapshot $plan).Json)) {
        throw '确认后目录或文件已变化。'
    }
    $created = @{}
    $pins = [Collections.Generic.List[IDisposable]]::new()
    try {
        foreach ($family in $plan.Families) {
            if (!$family.Missing.Count) { continue }
            $anchor = [IO.DirectoryInfo]::new($family.Directory)
            foreach ($leaf in $family.Missing) { $anchor = $anchor.Parent }
            $parent = $anchor.FullName
            $chain = Get-MigrationDirectoryChain $parent $pins -Anchor
            if ($chain -cne $family.TargetChain) { throw '目标父目录已变化。' }
            foreach ($leaf in $family.Missing) {
                $parent = [IO.Path]::Combine($parent,$leaf)
                if (!$created.ContainsKey($parent)) {
                    # Create one component only. Never adopt an existing directory or junction.
                    [VdMigrationIO]::CreateSingleDirectory($parent)
                    $handle = [VdMigrationIO]::Open($parent,$true)
                    $pins.Add($handle)
                    $created[$parent] = [VdMigrationIO]::Id($handle,$true,0,0)
                }
                $chain += '/' + $created[$parent]
            }
            $family.TargetChain = $chain
            $family.Missing = @()
        }
        $ready = New-MigrationSnapshot $plan
        if (!$ready.Json.Equals(($plan | ConvertTo-Json -Depth 8 -Compress))) { throw '创建目录时文件或路径已变化。' }
        return $ready.Confirm()
    } finally {
        foreach ($h in $pins) { $h.Dispose() }
    }
}

function New-MigrationStageName { return '.vd-' + [Guid]::NewGuid().ToString('N') + '.part' }
function Sync-MigrationStage($handle) { $handle.Flush($true) }

function Copy-MigrationBytes($source, $stage, [long]$size) {
    $hash = [Security.Cryptography.SHA256]::Create()
    try {
        $buffer = [byte[]]::new(1048576)
        while (($n = $source.Read($buffer,0,$buffer.Length)) -gt 0) {
            [void]$hash.TransformBlock($buffer,0,$n,$null,0)
            $stage.Write($buffer,0,$n)
        }
        [void]$hash.TransformFinalBlock($buffer,0,0)
        $digest = [BitConverter]::ToString($hash.Hash)
        Sync-MigrationStage $stage
        $stage.Position = 0
        $hash.Initialize()
        if ($stage.Length -ne $size -or [BitConverter]::ToString($hash.ComputeHash($stage)) -cne $digest) {
            throw '暂存文件校验失败。'
        }
        return $digest.Replace('-','').ToLowerInvariant()
    } finally { $hash.Dispose() }
}

function New-MigrationStage($ticket, [int]$familyIndex, [int]$fileIndex, [string]$StageLeaf) {
    $ErrorActionPreference = 'Stop'
    if ($ticket -isnot [VdMigrationSnapshot] -or !$ticket.Approved -or $familyIndex -lt 0 -or $fileIndex -lt 0) {
        throw '没有确认此文件。'
    }
    $plan = $ticket.Json | ConvertFrom-Json
    if ($familyIndex -ge $plan.Families.Count) { throw '无此文件组。' }
    $family = $plan.Families[$familyIndex]
    if ($family.Missing.Count) { throw '尚未准备确认的目标目录。' }
    if ($fileIndex -ge $family.Files.Count) { throw '无此文件。' }
    $pins = [Collections.Generic.List[IDisposable]]::new()
    $sources = [Collections.Generic.List[object]]::new()
    try {
        $current = Open-MigrationFamily $plan $family $pins $sources
        if ($current.SourceChain -cne $family.SourceChain -or $current.TargetChain -cne $family.TargetChain) {
            throw '目录已变化。'
        }
        for ($i = 0; $i -lt $sources.Count; $i++) {
            if ($current.Files[$i].Id -cne $family.Files[$i].Id) { throw '源文件已变化。' }
        }
        $item = $family.Files[$fileIndex]
        $drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($current.Directory))
        if ($drive.AvailableFreeSpace -lt $item.Bytes) { throw '暂存空间不足。' }
        $source = [IO.FileStream]::new($sources[$fileIndex],[IO.FileAccess]::Read)
        $pins.Add($source)
        if (!$PSBoundParameters.ContainsKey('StageLeaf')) { $StageLeaf = New-MigrationStageName }
        if ($StageLeaf -cnotmatch '\A\.vd-[0-9a-f]{32}\.part\z') { throw '无效的暂存名。' }
        $path = [IO.Path]::Combine($current.Directory,$StageLeaf)
        if ($path.Length -ge 260) { throw '暂存路径过长。' }
        # Never delete by name on error. S4b needs a journal and a fresh no-replace commit.
        $stage = [IO.FileStream]::new($path,[IO.FileMode]::CreateNew,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
        $pins.Add($stage)
        $digest = Copy-MigrationBytes $source $stage $item.Bytes
        $stageId = [VdMigrationIO]::Id($stage.SafeFileHandle,$false,$item.Bytes,0)
        Assert-MigrationTargetsFree $current
        for ($i = 0; $i -lt $sources.Count; $i++) {
            $f = $family.Files[$i]
            if ([VdMigrationIO]::Id($sources[$i],$false,$f.Bytes,$f.ModifiedUtcTicks) -cne $f.Id) {
                throw '复制时源文件已变化。'
            }
        }
        return [PSCustomObject]@{Path=$path; Size=$item.Bytes; Sha256=$digest; Id=$stageId}
    } finally {
        for ($i = $pins.Count-1; $i -ge 0; $i--) { $pins[$i].Dispose() }
    }
}

# Immutable authenticated records, never instructions to remove or publish user data.
function Get-MigrationJournalTag([byte[]]$key, [string]$body) {
    $mac = [Security.Cryptography.HMACSHA256]::new($key)
    try { return [BitConverter]::ToString($mac.ComputeHash([Text.Encoding]::UTF8.GetBytes($body))).Replace('-','').ToLowerInvariant() }
    finally { $mac.Dispose() }
}

function Sync-MigrationJournal($stream) { $stream.Flush($true) }

function Write-MigrationJournalRecord($path, $key, [string]$body) {
    $tag = Get-MigrationJournalTag $key $body
    $data = [Text.Encoding]::UTF8.GetBytes($tag + [char]10 + $body)
    $temp = [IO.Path]::Combine([IO.Path]::GetDirectoryName($path),('.vd-' + [guid]::NewGuid().ToString('N') + '.tmp'))
    $stream = [IO.FileStream]::new($temp,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
    try {
        $stream.Write($data,0,$data.Length)
        Sync-MigrationJournal $stream
    } finally { $stream.Dispose() }
    # Failed writes may leave a temp. Never remove by name or replace a prior record.
    [VdMigrationIO]::PublishJournal($temp,$path)
    if (!$body.Equals((Read-MigrationJournalRecord $path $key $data.Length))) { throw '迁移日志回读不匹配。' }
}

function Read-MigrationJournalRecord($path, $key, [long]$limit) {
    $h = [VdMigrationIO]::Open($path,$false)
    try {
        $stream = [IO.FileStream]::new($h,[IO.FileAccess]::Read)
        try {
            if ($stream.Length -le 65 -or $stream.Length -gt $limit) { throw '迁移日志长度无效。' }
            [void][VdMigrationIO]::Id($h,$false,$stream.Length,0)
            $reader = [IO.StreamReader]::new($stream,[Text.UTF8Encoding]::new($false,$true),$false)
            try { $raw = $reader.ReadToEnd() } finally { $reader.Dispose() }
        } finally { $stream.Dispose() }
    } finally { $h.Dispose() }
    if ($raw.Length -le 65 -or $raw[64] -ne [char]10) { throw '迁移日志格式错误。' }
    $body = $raw.Substring(65)
    $expected = Get-MigrationJournalTag $key $body
    if (![VdMigrationIO]::SameTag($expected,$raw.Substring(0,64))) { throw '迁移日志认证失败。' }
    return $body
}

function New-MigrationFinalLink([string]$from, [string]$to) {
    # Both paths share a pinned directory. CreateHardLinkW fails if the destination exists.
    [VdMigrationIO]::Link($from,$to)
}

function Remove-MigrationVerifiedFile([string]$path, [string]$expectedId, [long]$size, [long]$ticks, [uint32]$links, [string]$expectedDigest = '') {
    [VdMigrationIO]::UnlinkVerified($path, $expectedId, $size, $ticks, $links, $expectedDigest)
}

function Get-AuthenticatedCommittedMember([string]$folder, [string]$task, [byte[]]$key, [string]$beginTag, [int]$group, [int]$idx) {
    $stem = "$task.$group.$idx"
    $iHdr = "VDJ2|$stem|intent|$beginTag" + [char]10
    $iBody = Read-MigrationJournalRecord ([IO.Path]::Combine($folder,"$stem.intent")) $key 1024
    if (!$iBody.StartsWith($iHdr,[StringComparison]::Ordinal)) { throw '成员意图不匹配。' }
    $leaf = $iBody.Substring($iHdr.Length)
    if ($leaf -cnotmatch '\A\.vd-[0-9a-f]{32}\.part\z') { throw '成员暂存名无效。' }
    $sPfx = "VDJ2|$stem|stage|" + (Get-MigrationJournalTag $key $iBody) + [char]10
    $sBody = Read-MigrationJournalRecord ([IO.Path]::Combine($folder,"$stem.stage")) $key 1024
    if (!$sBody.StartsWith($sPfx + "$leaf|",[StringComparison]::Ordinal)) { throw '成员暂存回执不匹配。' }
    $cExp = "VDJ2|$stem|commit|" + (Get-MigrationJournalTag $key $sBody)
    if (!$cExp.Equals((Read-MigrationJournalRecord ([IO.Path]::Combine($folder,"$stem.commit")) $key 1024))) {
        throw '成员提交意图不匹配。'
    }
    $payload = $sBody.Substring($sPfx.Length)
    $dExp = "VDJ2|$stem|committed|" + (Get-MigrationJournalTag $key $cExp) + [char]10 + $payload
    $dBody = Read-MigrationJournalRecord ([IO.Path]::Combine($folder,"$stem.committed")) $key 1024
    if (!$dExp.Equals($dBody)) { throw '成员提交回执不匹配。' }
    $parts = $payload.Split('|')
    if ($parts.Count -ne 4) { throw '成员提交回执格式无效。' }
    return [PSCustomObject]@{
        Leaf=$leaf; Id=$parts[1]; Size=[long]$parts[2]; Digest=$parts[3]
        CommittedTag=(Get-MigrationJournalTag $key $dBody)
    }
}

function Get-FileSha256FromHandle($handle) {
    $stream = [IO.FileStream]::new($handle,[IO.FileAccess]::Read)
    try {
        $hash = [Security.Cryptography.SHA256]::Create()
        try { return [BitConverter]::ToString($hash.ComputeHash($stream)).Replace('-','').ToLowerInvariant() }
        finally { $hash.Dispose() }
    } finally { $stream.Dispose() }
}

function Get-AuthenticatedSiblingTargets([string]$folder, [string]$task, [byte[]]$key, [string]$beginTag,
        $family, [int]$group, [int]$excludeIndex, $entries, $pins) {
    $exempt = [Collections.Generic.List[string]]::new()
    $destEntries = [IO.Directory]::GetFileSystemEntries($family.Directory)
    for ($sib = 0; $sib -lt $family.Files.Count; $sib++) {
        if ($sib -eq $excludeIndex) { continue }
        $sStem = "$task.$group.$sib"
        $cPath = [IO.Path]::Combine($folder,"$sStem.commit")
        $dPath = [IO.Path]::Combine($folder,"$sStem.committed")
        $hasC = ($entries -contains $cPath)
        $hasD = ($entries -contains $dPath)
        if ($hasD -and !$hasC) { throw '兄弟成员提交记录异常。' }
        if (!$hasC) { continue }
        $iHdr = "VDJ2|$sStem|intent|$beginTag" + [char]10
        $iBody = Read-MigrationJournalRecord ([IO.Path]::Combine($folder,"$sStem.intent")) $key 1024
        if (!$iBody.StartsWith($iHdr,[StringComparison]::Ordinal)) { throw '兄弟成员意图不匹配。' }
        $sLeaf = $iBody.Substring($iHdr.Length)
        if ($sLeaf -cnotmatch '\A\.vd-[0-9a-f]{32}\.part\z') { throw '兄弟成员暂存名无效。' }
        $sPfx = "VDJ2|$sStem|stage|" + (Get-MigrationJournalTag $key $iBody) + [char]10
        $sBody = Read-MigrationJournalRecord ([IO.Path]::Combine($folder,"$sStem.stage")) $key 1024
        if (!$sBody.StartsWith($sPfx + "$sLeaf|",[StringComparison]::Ordinal)) { throw '兄弟成员暂存回执不匹配。' }
        $cExp = "VDJ2|$sStem|commit|" + (Get-MigrationJournalTag $key $sBody)
        if (!$cExp.Equals((Read-MigrationJournalRecord $cPath $key 1024))) { throw '兄弟成员提交意图不匹配。' }
        $parts = $sBody.Substring($sPfx.Length).Split('|')
        if ($parts.Count -ne 4) { throw '兄弟成员暂存回执格式无效。' }
        $expId = $parts[1]; $expBytes = [long]$parts[2]; $expDigest = $parts[3]
        $tLeaf = [IO.Path]::GetFileName($family.Files[$sib].Target)
        $tPath = [IO.Path]::Combine($family.Directory,$tLeaf)
        if ($destEntries -cnotcontains $tPath) {
            if ($hasD) { throw '已提交的兄弟成员目标缺失。' }
            continue
        }
        $sPath = [IO.Path]::Combine($family.Directory,$sLeaf)
        $sh = [VdMigrationIO]::Open($sPath,$false); $pins.Add($sh)
        $th = [VdMigrationIO]::Open($tPath,$false); $pins.Add($th)
        if ([VdMigrationIO]::Id($sh,$false,$expBytes,0,2) -cne $expId -or
            [VdMigrationIO]::Id($th,$false,$expBytes,0,2) -cne $expId) {
            throw '兄弟成员目标身份不匹配。'
        }
        $sStream = [IO.FileStream]::new($sh,[IO.FileAccess]::Read); $pins.Add($sStream)
        $sHash = [Security.Cryptography.SHA256]::Create()
        try { $sDigest = [BitConverter]::ToString($sHash.ComputeHash($sStream)).Replace('-','').ToLowerInvariant() }
        finally { $sHash.Dispose() }
        if ($sDigest -cne $expDigest) { throw '兄弟成员内容不匹配。' }
        if ($hasD) {
            $dExp = "VDJ2|$sStem|committed|" + (Get-MigrationJournalTag $key $cExp) +
                [char]10 + $sBody.Substring($sPfx.Length)
            if (!$dExp.Equals((Read-MigrationJournalRecord $dPath $key 1024))) { throw '兄弟成员提交回执不匹配。' }
        }
        $exempt.Add($tLeaf)
    }
    return [string[]]$exempt.ToArray()
}

function Invoke-MigrationJournal([string]$directory, [string]$task, [byte[]]$key, $ticket,
        [string]$action, [int]$group, [int]$index) {
    $ErrorActionPreference = 'Stop'
    if ($ticket -isnot [VdMigrationSnapshot] -or !$ticket.Approved -or $key.Length -ne 32 -or
        $task -cnotmatch '\A[0-9a-f]{32}\z' -or
        $action -cnotin 'begin','stage','check','inspect','commit','commit-family','inspect-family','cleanup-family' -or
        $group -lt 0 -or $index -lt 0) { throw '迁移日志参数无效。' }
    $folder = Get-CheckedDownloadPath $directory
    $plan = $ticket.Json | ConvertFrom-Json
    foreach ($root in @($plan.SourceRoot,$plan.TargetRoot)) {
        if ($folder -ieq $root -or $folder.StartsWith("$root\",[StringComparison]::OrdinalIgnoreCase)) {
            throw '请使用独立日志目录。'
        }
    }
    $pins = [Collections.Generic.List[IDisposable]]::new()
    try {
        $chain = Get-MigrationDirectoryChain $folder $pins
        $folderId = $chain.Split('/')[-1]
        foreach ($f in $plan.Families) {
            if ($f.Missing.Count) { throw '请在开始日志前准备确认的目标目录。' }
            if ($folderId -in $f.SourceChain.Split('/')[-1],$f.TargetChain.Split('/')[-1]) {
                throw '日志目录与迁移目录重合。'
            }
        }
        $begin = "VDJ2|$task|begin|$chain" + [char]10 + $ticket.Json
        if ([Text.Encoding]::UTF8.GetByteCount($begin) + 65 -gt 8MB) { throw '迁移快照过大。' }
        $start = [IO.Path]::Combine($folder,"$task.begin")
        if ($action -ceq 'begin') { Write-MigrationJournalRecord $start $key $begin; return }
        if (!$begin.Equals((Read-MigrationJournalRecord $start $key 8MB))) { throw '迁移快照不匹配。' }
        if ($group -ge $plan.Families.Count) { throw '不在确认范围。' }
        $beginTag = Get-MigrationJournalTag $key $begin
        $family = $plan.Families[$group]
        if ($action -ceq 'commit-family') {
            $famPath = [IO.Path]::Combine($folder,"$task.$group.family")
            $entriesNow = [IO.Directory]::GetFileSystemEntries($folder)
            if ($entriesNow -contains $famPath) { throw '整组已提交，请先核对。' }
            for ($i = 0; $i -lt $family.Files.Count; $i++) {
                $iPath = [IO.Path]::Combine($folder,"$task.$group.$i.intent")
                $sPath = [IO.Path]::Combine($folder,"$task.$group.$i.stage")
                if ($entriesNow -notcontains $iPath -and $entriesNow -notcontains $sPath) {
                    [void](Invoke-MigrationJournal $directory $task $key $ticket 'stage' $group $i)
                } else {
                    $st = Invoke-MigrationJournal $directory $task $key $ticket 'inspect' $group $i
                    if ($st.Status -cne 'verified') {
                        throw "成员 $i 状态为 $($st.Status)，停止整组提交并保留原文件。"
                    }
                }
            }
            $cTags = [Collections.Generic.List[string]]::new()
            for ($i = 0; $i -lt $family.Files.Count; $i++) {
                $res = Invoke-MigrationJournal $directory $task $key $ticket 'commit' $group $i
                if ($res.Status -cne 'committed') { throw '成员提交未完成。' }
                $rec = Read-MigrationJournalRecord ([IO.Path]::Combine($folder,"$task.$group.$i.committed")) $key 1024
                $cTags.Add((Get-MigrationJournalTag $key $rec))
            }
            $famBody = "VDJ2|$task.$group|family|" + ($cTags -join '|')
            Write-MigrationJournalRecord $famPath $key $famBody
            $mRows = for ($i = 0; $i -lt $family.Files.Count; $i++) {
                [PSCustomObject]@{Index=$i; Path=[IO.Path]::Combine($plan.TargetRoot,$family.Files[$i].Target); Status='committed'}
            }
            return [PSCustomObject]@{Status='committed'; Group=$group; Members=@($mRows)}
        }
        if ($action -ceq 'cleanup-family') {
            $entriesNow = [IO.Directory]::GetFileSystemEntries($folder)
            $famPath = [IO.Path]::Combine($folder,"$task.$group.family")
            $clnPath = [IO.Path]::Combine($folder,"$task.$group.cleanup")
            $donePath = [IO.Path]::Combine($folder,"$task.$group.cleaned")
            if ($entriesNow -notcontains $famPath) { throw '整组尚未完成提交核验，禁止清理原文件。' }
            if ($entriesNow -contains $clnPath -or $entriesNow -contains $donePath) { throw '已有清理记录，请先核对状态。' }
            $metas = for ($i = 0; $i -lt $family.Files.Count; $i++) {
                Get-AuthenticatedCommittedMember $folder $task $key $beginTag $group $i
            }
            $famExp = "VDJ2|$task.$group|family|" + (($metas | ForEach-Object { $_.CommittedTag }) -join '|')
            $famRec = Read-MigrationJournalRecord $famPath $key 4096
            if (!$famExp.Equals($famRec)) { throw '整组提交回执不匹配，禁止清理原文件。' }
            $rel = [IO.Path]::GetDirectoryName($family.Files[0].Source)
            $srcDir = [IO.Path]::Combine($plan.SourceRoot,$rel)
            $dstDir = [IO.Path]::Combine($plan.TargetRoot,$rel)
            $srcChain = Get-MigrationDirectoryChain $srcDir $pins
            $dstChain = Get-MigrationDirectoryChain $dstDir $pins
            if ($srcChain -cne $family.SourceChain -or $dstChain -cne $family.TargetChain) {
                throw '迁移目录已变化，停止清理并保留原文件。'
            }
            # Full pre-cleanup verification of EVERY target, .part alias, and source (file handles closed after check).
            for ($i = 0; $i -lt $family.Files.Count; $i++) {
                $m = $metas[$i]; $f = $family.Files[$i]
                $tPath = [IO.Path]::Combine($dstDir,[IO.Path]::GetFileName($f.Target))
                $pPath = [IO.Path]::Combine($dstDir,$m.Leaf)
                $sPath = [IO.Path]::Combine($plan.SourceRoot,$f.Source)
                $th = [VdMigrationIO]::Open($tPath,$false)
                try {
                    if ([VdMigrationIO]::Id($th,$false,$m.Size,0,2) -cne $m.Id) { throw '目标文件身份不匹配。' }
                    if ((Get-FileSha256FromHandle $th) -cne $m.Digest) { throw '目标文件内容不匹配。' }
                } finally { $th.Dispose() }
                $ph = [VdMigrationIO]::Open($pPath,$false)
                try {
                    if ([VdMigrationIO]::Id($ph,$false,$m.Size,0,2) -cne $m.Id) { throw '暂存别名身份不匹配。' }
                } finally { $ph.Dispose() }
                $sh = [VdMigrationIO]::Open($sPath,$false)
                try {
                    if ([VdMigrationIO]::Id($sh,$false,$f.Bytes,$f.ModifiedUtcTicks,1) -cne $f.Id) { throw '源文件身份不匹配。' }
                    if ((Get-FileSha256FromHandle $sh) -cne $m.Digest) { throw '源文件内容不匹配。' }
                } finally { $sh.Dispose() }
            }
            $clnBody = "VDJ2|$task.$group|cleanup|" + (Get-MigrationJournalTag $key $famRec)
            Write-MigrationJournalRecord $clnPath $key $clnBody

            $retainedParts = [Collections.Generic.List[string]]::new()
            $retainedSources = [Collections.Generic.List[string]]::new()
            $verifiedTargets = @(for ($i = 0; $i -lt $family.Files.Count; $i++) {
                [IO.Path]::Combine($dstDir,[IO.Path]::GetFileName($family.Files[$i].Target))
            })
            # Phase A: unlink verified .part hard-link aliases first (sources stay 100% untouched).
            for ($i = 0; $i -lt $family.Files.Count; $i++) {
                $m = $metas[$i]
                $pPath = [IO.Path]::Combine($dstDir,$m.Leaf)
                try { Remove-MigrationVerifiedFile $pPath $m.Id $m.Size 0 2 }
                catch { $retainedParts.Add($pPath) }
            }
            if ($retainedParts.Count -gt 0) {
                for ($i = 0; $i -lt $family.Files.Count; $i++) {
                    $retainedSources.Add([IO.Path]::Combine($plan.SourceRoot,$family.Files[$i].Source))
                }
                return [PSCustomObject]@{
                    Status='cleanup_incomplete'; Group=$group
                    RetainedParts=@($retainedParts); RetainedSources=@($retainedSources)
                    VerifiedTargets=$verifiedTargets
                    Message='目标文件已写入，部分暂存别名未能清理；已保留全部原文件，请人工核对。'
                }
            }
            # Phase B..D: pin ALL target handles with FILE_SHARE_READ (denying write & delete/rename)
            # across full digest re-verification, source unlinks, final checks, and .cleaned receipt!
            $lockedTargets = [Collections.Generic.List[IDisposable]]::new()
            try {
                # Phase B: lock & re-verify ALL targets intact at nlink==1 (ID + full SHA-256) before touching ANY source!
                for ($i = 0; $i -lt $family.Files.Count; $i++) {
                    $m = $metas[$i]; $tPath = $verifiedTargets[$i]
                    $th = [VdMigrationIO]::Open($tPath,$false)
                    $lockedTargets.Add($th)
                    if ([VdMigrationIO]::Id($th,$false,$m.Size,0,1) -cne $m.Id) { throw '目标文件复核失败，目标已不可信，已保留全部原文件。' }
                    if ([VdMigrationIO]::Sha256KeepOpen($th,$m.Size) -cne $m.Digest) { throw '目标文件内容校验失败，目标已不可信，已保留全部原文件。' }
                }
                # Phase C: unlink verified sources one-by-one while holding all target no-write/no-delete locks.
                for ($i = 0; $i -lt $family.Files.Count; $i++) {
                    $m = $metas[$i]; $f = $family.Files[$i]
                    $sPath = [IO.Path]::Combine($plan.SourceRoot,$f.Source)
                    if ([VdMigrationIO]::Id($lockedTargets[$i],$false,$m.Size,0,1) -cne $m.Id) { throw '目标文件状态异常，停止清理。' }
                    try {
                        Remove-MigrationVerifiedFile $sPath $f.Id $f.Bytes $f.ModifiedUtcTicks 1 $m.Digest
                    } catch { $retainedSources.Add($sPath) }
                }
                if ($retainedSources.Count -gt 0) {
                    return [PSCustomObject]@{
                        Status='cleanup_incomplete'; Group=$group
                        RetainedParts=@(); RetainedSources=@($retainedSources)
                        VerifiedTargets=$verifiedTargets
                        Message='目标文件已安全写入并校验通过，部分原文件未能自动清理，请人工核对处理。'
                    }
                }
                # Phase D: confirm all pinned targets remain intact and no source/.part remains before writing .cleaned.
                $destAfter = [IO.Directory]::GetFileSystemEntries($dstDir)
                $srcAfter = [IO.Directory]::GetFileSystemEntries($srcDir)
                for ($i = 0; $i -lt $family.Files.Count; $i++) {
                    $m = $metas[$i]; $f = $family.Files[$i]
                    $pPath = [IO.Path]::Combine($dstDir,$m.Leaf)
                    $sPath = [IO.Path]::Combine($plan.SourceRoot,$f.Source)
                    if ($destAfter -contains $pPath -or $srcAfter -contains $sPath) { throw '清理后仍有残留文件，请人工核对。' }
                    if ([VdMigrationIO]::Id($lockedTargets[$i],$false,$m.Size,0,1) -cne $m.Id) { throw '目标文件复核失败。' }
                }
                $doneBody = "VDJ2|$task.$group|cleaned|" + (Get-MigrationJournalTag $key $clnBody)
                Write-MigrationJournalRecord $donePath $key $doneBody
            } finally {
                foreach ($lh in $lockedTargets) { try { $lh.Dispose() } catch {} }
            }
            return [PSCustomObject]@{
                Status='cleaned'; Group=$group
                RetainedParts=@(); RetainedSources=@(); VerifiedTargets=$verifiedTargets
            }
        }
        if ($action -ceq 'inspect-family') {
            $entriesNow = [IO.Directory]::GetFileSystemEntries($folder)
            $famPath = [IO.Path]::Combine($folder,"$task.$group.family")
            $clnPath = [IO.Path]::Combine($folder,"$task.$group.cleanup")
            $donePath = [IO.Path]::Combine($folder,"$task.$group.cleaned")
            if ($entriesNow -contains $donePath -and $entriesNow -notcontains $clnPath) { throw '清理回执缺少清理意图。' }
            if ($entriesNow -contains $clnPath) {
                if ($entriesNow -notcontains $famPath) { throw '清理记录缺少整组提交回执。' }
                $metas = for ($i = 0; $i -lt $family.Files.Count; $i++) {
                    Get-AuthenticatedCommittedMember $folder $task $key $beginTag $group $i
                }
                $famExp = "VDJ2|$task.$group|family|" + (($metas | ForEach-Object { $_.CommittedTag }) -join '|')
                $famRec = Read-MigrationJournalRecord $famPath $key 4096
                if (!$famExp.Equals($famRec)) { throw '整组提交回执不匹配。' }
                $clnExp = "VDJ2|$task.$group|cleanup|" + (Get-MigrationJournalTag $key $famRec)
                $clnRec = Read-MigrationJournalRecord $clnPath $key 1024
                if (!$clnExp.Equals($clnRec)) { throw '清理意图不匹配。' }
                $hasDone = ($entriesNow -contains $donePath)
                if ($hasDone) {
                    $doneExp = "VDJ2|$task.$group|cleaned|" + (Get-MigrationJournalTag $key $clnRec)
                    if (!$doneExp.Equals((Read-MigrationJournalRecord $donePath $key 1024))) { throw '清理完成回执不匹配。' }
                }
                $rel = [IO.Path]::GetDirectoryName($family.Files[0].Source)
                $srcDir = [IO.Path]::Combine($plan.SourceRoot,$rel)
                $dstDir = [IO.Path]::Combine($plan.TargetRoot,$rel)
                if ((Get-MigrationDirectoryChain $srcDir $pins) -cne $family.SourceChain -or
                    (Get-MigrationDirectoryChain $dstDir $pins) -cne $family.TargetChain) { throw '迁移目录已变化。' }
                $destEntries = [IO.Directory]::GetFileSystemEntries($dstDir)
                $srcEntries = [IO.Directory]::GetFileSystemEntries($srcDir)
                $retainedParts = [Collections.Generic.List[string]]::new()
                $retainedSources = [Collections.Generic.List[string]]::new()
                $mRows = [Collections.Generic.List[object]]::new()
                for ($i = 0; $i -lt $family.Files.Count; $i++) {
                    $m = $metas[$i]; $f = $family.Files[$i]
                    $tPath = [IO.Path]::Combine($dstDir,[IO.Path]::GetFileName($f.Target))
                    $pPath = [IO.Path]::Combine($dstDir,$m.Leaf)
                    $sPath = [IO.Path]::Combine($plan.SourceRoot,$f.Source)
                    $partExists = ($destEntries -ccontains $pPath)
                    $srcExists = ($srcEntries -ccontains $sPath)
                    $expLinks = if ($partExists) { 2 } else { 1 }
                    $th = [VdMigrationIO]::Open($tPath,$false)
                    try {
                        if ([VdMigrationIO]::Id($th,$false,$m.Size,0,$expLinks) -cne $m.Id) { throw '目标文件身份不匹配。' }
                        if ((Get-FileSha256FromHandle $th) -cne $m.Digest) { throw '目标文件内容不匹配。' }
                    } finally { $th.Dispose() }
                    if ($partExists) {
                        $ph = [VdMigrationIO]::Open($pPath,$false)
                        try { if ([VdMigrationIO]::Id($ph,$false,$m.Size,0,2) -cne $m.Id) { throw '暂存别名身份不匹配。' } }
                        finally { $ph.Dispose() }
                        $retainedParts.Add($pPath)
                    }
                    if ($srcExists) {
                        # Source may remain because it was locked or swapped by the user; never touch it, just record for review.
                        try {
                            $sh = [VdMigrationIO]::Open($sPath,$false)
                            try { [void]([VdMigrationIO]::Id($sh,$false,$f.Bytes,$f.ModifiedUtcTicks,1)) }
                            finally { $sh.Dispose() }
                        } catch {
                            if ($hasDone) { throw '源文件身份不匹配。' }
                        }
                        $retainedSources.Add($sPath)
                    }
                    $mSt = if (!$partExists -and !$srcExists) { 'cleaned' } else { 'cleanup_incomplete' }
                    $mRows.Add([PSCustomObject]@{Index=$i; Source=$f.Source; Target=$f.Target; Status=$mSt; Path=$tPath})
                }
                if ($hasDone) {
                    if ($retainedParts.Count -gt 0 -or $retainedSources.Count -gt 0) { throw '清理完成回执与残留文件不匹配。' }
                    return [PSCustomObject]@{Status='cleaned'; Group=$group; Members=@($mRows); RetainedParts=@(); RetainedSources=@()}
                }
                return [PSCustomObject]@{
                    Status='cleanup_incomplete'; Group=$group; Members=@($mRows)
                    RetainedParts=@($retainedParts); RetainedSources=@($retainedSources)
                    Message='目标文件已安全写入，清理尚未完成，请人工核对残留文件。'
                }
            }
            $mRows = [Collections.Generic.List[object]]::new()
            $cTags = [Collections.Generic.List[string]]::new()
            for ($i = 0; $i -lt $family.Files.Count; $i++) {
                $m = $family.Files[$i]
                $iPath = [IO.Path]::Combine($folder,"$task.$group.$i.intent")
                if ($entriesNow -notcontains $iPath) {
                    foreach ($ext in '.stage','.commit','.committed') {
                        if ($entriesNow -contains [IO.Path]::Combine($folder,"$task.$group.$i$ext")) { throw '成员日志残缺。' }
                    }
                    $mRows.Add([PSCustomObject]@{Index=$i; Source=$m.Source; Target=$m.Target
                        Status='unstarted'; Path=[IO.Path]::Combine($plan.TargetRoot,$m.Target)})
                    continue
                }
                $res = Invoke-MigrationJournal $directory $task $key $ticket 'inspect' $group $i
                $row = [PSCustomObject]@{Index=$i; Source=$m.Source; Target=$m.Target
                    Status=$res.Status; Path=$res.Path; Message=$res.Message}
                $mRows.Add($row)
                if ($res.Status -ceq 'committed') {
                    $rec = Read-MigrationJournalRecord ([IO.Path]::Combine($folder,"$task.$group.$i.committed")) $key 1024
                    $cTags.Add((Get-MigrationJournalTag $key $rec))
                }
            }
            $statuses = @($mRows | ForEach-Object { $_.Status })
            $allComm = (@($statuses | Where-Object { $_ -cne 'committed' }).Count -eq 0)
            $famStatus = if ($entriesNow -contains $famPath) {
                if (!$allComm) { throw '整组回执与成员状态不匹配。' }
                $expFam = "VDJ2|$task.$group|family|" + ($cTags -join '|')
                if (!$expFam.Equals((Read-MigrationJournalRecord $famPath $key 4096))) { throw '整组提交回执不匹配。' }
                'committed'
            } elseif ($allComm -or (@($statuses | Where-Object { $_ -cin 'committed','linked','pending' }).Count -gt 0)) {
                'partial'
            } elseif (@($statuses | Where-Object { $_ -cne 'verified' }).Count -eq 0) {
                'staged'
            } elseif (@($statuses | Where-Object { $_ -cne 'unstarted' }).Count -eq 0) {
                'unstarted'
            } else {
                'manual'
            }
            return [PSCustomObject]@{Status=$famStatus; Group=$group; Members=@($mRows)}
        }
        if ($index -ge $family.Files.Count) {
            throw '不在确认范围。'
        }
        $item = $family.Files[$index]
        $stem = "$task.$group.$index"
        $header = "VDJ2|$stem|intent|$beginTag" + [char]10
        $stageHeader = "VDJ2|$stem|stage|"
        $pending = [IO.Path]::Combine($folder,"$stem.intent")
        $record = [IO.Path]::Combine($folder,"$stem.stage")
        if ($action -ceq 'stage') {
            foreach ($entry in @($pending,$record)) {
                if ([IO.File]::Exists($entry) -or [IO.Directory]::Exists($entry)) { throw '已有暂存记录或未完成的意图。' }
            }
            $leaf = New-MigrationStageName
            if ($leaf -cnotmatch '\A\.vd-[0-9a-f]{32}\.part\z') { throw '无效的暂存名。' }
            if ([IO.Path]::Combine($family.Directory,$leaf).Length -ge 260) { throw '暂存路径过长。' }
            $intent = $header + $leaf
            Write-MigrationJournalRecord $pending $key $intent
            $result = New-MigrationStage $ticket $group $index -StageLeaf $leaf
            if (![IO.Path]::GetFileName($result.Path).Equals($leaf)) { throw '暂存文件与计划不符。' }
            $prefix = $stageHeader + (Get-MigrationJournalTag $key $intent) + [char]10
            Write-MigrationJournalRecord $record $key ($prefix + "$leaf|$($result.Id)|$($result.Size)|$($result.Sha256)")
            return $result
        }
        $intent = Read-MigrationJournalRecord $pending $key 1024
        if (!$intent.StartsWith($header,[StringComparison]::Ordinal)) { throw '迁移意图不匹配。' }
        $leaf = $intent.Substring($header.Length)
        $prefix = $stageHeader + (Get-MigrationJournalTag $key $intent) + [char]10
        if ($leaf -cnotmatch '\A\.vd-[0-9a-f]{32}\.part\z') { throw '无效的暂存名。' }
        $commitPath = [IO.Path]::Combine($folder,"$stem.commit")
        $receiptPath = [IO.Path]::Combine($folder,"$stem.committed")
        $entries = [IO.Directory]::GetFileSystemEntries($folder)
        $publishing = $entries -contains $commitPath
        $done = $entries -contains $receiptPath
        if (($done -and !$publishing) -or ($publishing -and $action -cne 'inspect')) {
            throw '已有提交记录，请先核对。'
        }
        $targetLeaf = [IO.Path]::GetFileName($item.Target)
        $allowed = [Collections.Generic.List[string]]::new()
        if ($publishing) { $allowed.Add($targetLeaf) }
        $sibLeaves = Get-AuthenticatedSiblingTargets $folder $task $key $beginTag $family $group $index $entries $pins
        foreach ($sl in $sibLeaves) { $allowed.Add($sl) }
        $sources = [Collections.Generic.List[object]]::new()
        $current = Open-MigrationFamily $plan $family $pins $sources -PublishedLeaves $allowed.ToArray()
        if ($current.SourceChain -cne $family.SourceChain -or $current.TargetChain -cne $family.TargetChain) {
            throw '目录已变化。'
        }
        for ($i = 0; $i -lt $sources.Count; $i++) {
            if ($current.Files[$i].Id -cne $family.Files[$i].Id) { throw '源文件已变化。' }
        }
        $path = [IO.Path]::Combine($current.Directory,$leaf)
        try { $body = Read-MigrationJournalRecord $record $key 1024 }
        catch {
            $fault = $_.Exception.GetBaseException()
            if ($publishing -or $action -cne 'inspect' -or $fault -isnot [ComponentModel.Win32Exception] -or
                $fault.NativeErrorCode -ne 2) { throw }
            return [PSCustomObject]@{Status='manual'; Path=$path
                Message='缺少已认证回执。保留原文件和暂存文件，人工核对后重新确认并新建任务。'}
        }
        if (!$body.StartsWith($prefix + "$leaf|",[StringComparison]::Ordinal)) { throw '暂存记录不匹配。' }
        $h = [VdMigrationIO]::Open($path,$false)
        $pins.Add($h)
        $targetPath = [IO.Path]::Combine($current.Directory,$targetLeaf)
        $linked = $publishing -and ([IO.Directory]::GetFileSystemEntries($current.Directory) -ccontains $targetPath)
        $links = if ($linked) { 2 } else { 1 }
        $id = [VdMigrationIO]::Id($h,$false,$item.Bytes,0,$links)
        if (!$body.StartsWith($prefix + "$leaf|$id|$($item.Bytes)|",[StringComparison]::Ordinal)) {
            throw '暂存身份不匹配。'
        }
        $stream = [IO.FileStream]::new($h,[IO.FileAccess]::Read)
        $pins.Add($stream)
        $hash = [Security.Cryptography.SHA256]::Create()
        try { $digest = [BitConverter]::ToString($hash.ComputeHash($stream)).Replace('-','').ToLowerInvariant() }
        finally { $hash.Dispose() }
        if (!$body.Equals($prefix + "$leaf|$id|$($item.Bytes)|$digest")) { throw '暂存身份或内容不匹配。' }
        if ($action -ceq 'check') {
            return [PSCustomObject]@{Path=$path; Size=$item.Bytes; Sha256=$digest; Id=$id}
        }
        # The authenticated stage binds the intent, task, exact member and approved parent chains.
        $commitBody = "VDJ2|$stem|commit|" + (Get-MigrationJournalTag $key $body)
        $receipt = "VDJ2|$stem|committed|" + (Get-MigrationJournalTag $key $commitBody) +
            [char]10 + "$leaf|$id|$($item.Bytes)|$digest"
        if ($publishing -and !$commitBody.Equals((Read-MigrationJournalRecord $commitPath $key 1024))) {
            throw '提交意图不匹配。'
        }
        if ($done -and (!$linked -or !$receipt.Equals((Read-MigrationJournalRecord $receiptPath $key 1024)))) {
            throw '提交回执或最终文件不匹配。'
        }
        $sourceStream = [IO.FileStream]::new($sources[$index],[IO.FileAccess]::Read)
        $pins.Add($sourceStream)
        $hash = [Security.Cryptography.SHA256]::Create()
        try { $sourceDigest = [BitConverter]::ToString($hash.ComputeHash($sourceStream)).Replace('-','').ToLowerInvariant() }
        finally { $hash.Dispose() }
        if ($sourceDigest -cne $digest) { throw '源文件内容已变化。' }
        if ($action -ceq 'commit') {
            Write-MigrationJournalRecord $commitPath $key $commitBody
            New-MigrationFinalLink $path $targetPath
        } elseif (!$publishing) {
            return [PSCustomObject]@{Status='verified'; Path=$path}
        } elseif (!$linked) {
            return [PSCustomObject]@{Status='pending'; Path=$targetPath}
        }
        # Stage remains pinned against writes and deletion until after receipt readback.
        $final = [VdMigrationIO]::Open($targetPath,$false)
        $pins.Add($final)
        if ([VdMigrationIO]::Id($h,$false,$item.Bytes,0,2) -cne $id -or
            [VdMigrationIO]::Id($final,$false,$item.Bytes,0,2) -cne $id) { throw '最终文件身份不匹配。' }
        if ($action -ceq 'commit') {
            Write-MigrationJournalRecord $receiptPath $key $receipt
            $done = $true
        }
        $status = if ($done) { 'committed' } else { 'linked' }
        return [PSCustomObject]@{Status=$status; Path=$targetPath}
    } finally {
        for ($i = $pins.Count-1; $i -ge 0; $i--) { $pins[$i].Dispose() }
    }
}

function Invoke-MigrationTask([string]$directory, [string]$vault, [string]$action,
        [string]$task, $ticket, [int]$group=0, [int]$index=0) {
    # Only inspect can reconstruct a snapshot. A task ID alone never authorizes staging or publication.
    $ErrorActionPreference = 'Stop'
    Initialize-MigrationHandles
    Add-Type -AssemblyName System.Security
    if ($action -cnotin 'begin','stage','inspect','commit','commit-family','inspect-family','cleanup-family') { throw '不支持此迁移操作。' }
    $logs = Get-CheckedDownloadPath $directory
    $store = Get-CheckedDownloadPath $vault
    if ($logs.StartsWith("$store\",[StringComparison]::OrdinalIgnoreCase) -or
        $store.StartsWith("$logs\",[StringComparison]::OrdinalIgnoreCase)) { throw '恢复目录必须与日志目录分开。' }
    if ($action -cnotin 'inspect','inspect-family') {
        if ($ticket -isnot [VdMigrationSnapshot] -or !$ticket.Approved) { throw '未确认迁移。' }
        $plan = $ticket.Json | ConvertFrom-Json
        foreach ($root in @($plan.SourceRoot,$plan.TargetRoot)) {
            if ($store -ieq $root -or $store.StartsWith("$root\",[StringComparison]::OrdinalIgnoreCase)) {
                throw '请使用独立的恢复目录。'
            }
        }
    }
    $key = $saved = $null
    $pins = [Collections.Generic.List[IDisposable]]::new()
    try {
        $chain = Get-MigrationDirectoryChain $logs $pins
        $privateChain = Get-MigrationDirectoryChain $store $pins
        if ($chain.Split('/')[-1] -eq $privateChain.Split('/')[-1]) { throw '请使用独立的恢复目录。' }
        if ($action -ceq 'begin') { $task = [guid]::NewGuid().ToString('N') }
        if ($task -cnotmatch '\A[0-9a-f]{32}\z') { throw '缺少有效的任务编号。' }
        $scope = [Security.Cryptography.DataProtectionScope]::CurrentUser
        $entropy = [Text.Encoding]::UTF8.GetBytes("VDJ2|$task|$chain|$privateChain")
        $path = [IO.Path]::Combine($store,"$task.key")
        if ($action -ceq 'begin') {
            $key = [byte[]]::new(32)
            $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
            try { $rng.GetBytes($key) } finally { $rng.Dispose() }
            $protected = [Security.Cryptography.ProtectedData]::Protect($key,$entropy,$scope)
            Invoke-MigrationJournal $logs $task $key $ticket begin $group $index
            $tmp = [IO.Path]::Combine($store,('.vd-' + [guid]::NewGuid().ToString('N') + '.tmp'))
            $stream = [IO.FileStream]::new($tmp,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
            try { $stream.Write($protected,0,$protected.Length); $stream.Flush($true) }
            finally { $stream.Dispose() }
            [VdMigrationIO]::PublishJournal($tmp,$path)
        }
        $h = [VdMigrationIO]::Open($path,$false)
        $pins.Add($h)
        $reader = [IO.FileStream]::new($h,[IO.FileAccess]::Read)
        $pins.Add($reader)
        if ($reader.Length -le 0 -or $reader.Length -gt 4096) { throw '恢复凭据长度异常。' }
        [void][VdMigrationIO]::Id($h,$false,$reader.Length,0)
        $data = [byte[]]::new($reader.Length)
        if ($reader.Read($data,0,$data.Length) -ne $data.Length) { throw '恢复凭据读取不完整。' }
        $saved = [Security.Cryptography.ProtectedData]::Unprotect($data,$entropy,$scope)
        if ($saved.Length -ne 32) { throw '恢复凭据异常。请保留文件并人工核对。' }
        if ($action -ceq 'begin') {
            if (![Collections.StructuralComparisons]::StructuralEqualityComparer.Equals($key,$saved)) {
                throw '恢复凭据回读不匹配。'
            }
            return $task
        }
        if ($action -cin 'inspect','inspect-family') {
            $begin = Read-MigrationJournalRecord ([IO.Path]::Combine($logs,"$task.begin")) $saved 8MB
            $header = "VDJ2|$task|begin|$chain" + [char]10
            if (!$begin.StartsWith($header,[StringComparison]::Ordinal)) { throw '任务或日志目录不匹配。' }
            $ticket = [VdMigrationSnapshot]::new($begin.Substring($header.Length)).Confirm()
        }
        return Invoke-MigrationJournal $logs $task $saved $ticket $action $group $index
    } catch {
        if ($action -cnotin 'inspect','inspect-family') { throw }
        throw [IO.InvalidDataException]::new('无法核实暂存记录。保留原文件和所有副本，人工核对后重新确认并新建任务。',$_.Exception)
    } finally {
        foreach ($secret in @($key,$saved)) {
            if ($null -ne $secret) { [Array]::Clear($secret,0,$secret.Length) }
        }
        for ($i = $pins.Count-1; $i -ge 0; $i--) { $pins[$i].Dispose() }
    }
}

function Get-MigrationPrivateDirs {
    $root = if (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
        [IO.Path]::Combine($env:LOCALAPPDATA, 'VideoDownloader', 'migration')
    } else {
        [IO.Path]::Combine([IO.Path]::GetTempPath(), 'VideoDownloader', 'migration')
    }
    $logs = [IO.Path]::Combine($root, 'logs')
    $vault = [IO.Path]::Combine($root, 'vault')
    [void][IO.Directory]::CreateDirectory($logs)
    [void][IO.Directory]::CreateDirectory($vault)
    return [PSCustomObject]@{ Logs = $logs; Vault = $vault }
}

function Show-DownloadMigrationPreview($plan, [bool]$AskConfirm = $false) {
    [long]$total = 0
    foreach ($family in $plan.Families) { foreach ($item in $family.Files) { $total += $item.Bytes } }
    Write-Host "$($plan.SourceRoot) → $($plan.TargetRoot)"
    Write-Host "可迁移 $($plan.Families.Count) 组，共 $(Format-FileSize $total)，跳过 $($plan.Skipped) 项。"
    foreach ($family in $plan.Families) {
        foreach ($item in $family.Files) { Write-Host "  $($item.Source) → $($item.Target)" }
    }
    if (!$AskConfirm -or !$plan.Families.Count) {
        [void](Read-Host $(if (!$plan.Families.Count) { '没有可迁移的文件，按回车返回' } else { '仅预览，未移动文件或更改目录。按回车返回' }))
        return $false
    }
    $confirm = Read-Host '输入 y 确认迁移以上文件并更改保存位置，直接回车取消'
    return ($null -ne $confirm -and $confirm.Trim() -ieq 'y')
}

function Invoke-ConfirmedDownloadMigration($approvedSnapshot) {
    $mutex = [Threading.Mutex]::new($false, 'Local\SteamwoodVideoDownloaderMigration')
    $locked = $false
    try {
        try { $locked = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $locked = $true }
        if (!$locked) { throw '已有另一个迁移任务正在运行，请稍后再试。' }
        $ready = Initialize-MigrationDirectories $approvedSnapshot
        $plan = $ready.Json | ConvertFrom-Json
        $dirs = Get-MigrationPrivateDirs
        $taskId = Invoke-MigrationTask $dirs.Logs $dirs.Vault 'begin' -Ticket $ready
        $cleaned = 0; $incomplete = 0; $failed = 0
        $retainedParts = [Collections.Generic.List[string]]::new()
        $retainedSources = [Collections.Generic.List[string]]::new()
        $errors = [Collections.Generic.List[string]]::new()
        for ($g = 0; $g -lt $plan.Families.Count; $g++) {
            try {
                $pub = Invoke-MigrationTask $dirs.Logs $dirs.Vault 'commit-family' -Task $taskId -Ticket $ready -Group $g
                if ($pub.Status -cne 'committed') { throw '整组提交未完成。' }
            } catch {
                $failed++
                $errors.Add("第 $($g + 1) 组提交失败：$($_.Exception.Message)")
                continue
            }
            try {
                $cln = Invoke-MigrationTask $dirs.Logs $dirs.Vault 'cleanup-family' -Task $taskId -Ticket $ready -Group $g
                if ($cln.Status -ceq 'cleaned') {
                    $cleaned++
                } else {
                    if ($cln.RetainedParts.Count -gt 0) {
                        $failed++
                        $errors.Add("第 $($g + 1) 组暂存文件未清理完，目标文件未完成复核。请保留原件和暂存文件，核对新目录。")
                    } else {
                        $incomplete++
                    }
                    foreach ($p in $cln.RetainedParts) { $retainedParts.Add($p) }
                    foreach ($s in $cln.RetainedSources) { $retainedSources.Add($s) }
                }
            } catch {
                $failed++
                $errors.Add("第 $($g + 1) 组目标核验或清理失败：$($_.Exception.Message)")
            }
        }
        return [PSCustomObject]@{
            TaskId=$taskId; Total=$plan.Families.Count; Cleaned=$cleaned; Incomplete=$incomplete; Failed=$failed
            RetainedParts=@($retainedParts); RetainedSources=@($retainedSources); Errors=@($errors)
        }
    } finally {
        if ($locked) { try { $mutex.ReleaseMutex() } catch {} }
        $mutex.Dispose()
    }
}

function Set-DownloadDirectoryWithMigration($state, [string]$newDirRaw, [bool]$Interactive = $true) {
    $ErrorActionPreference = 'Stop'
    $nd = $newDirRaw.Trim().Trim('"')
    if ([string]::IsNullOrWhiteSpace($nd)) { return $false }
    try {
        $newFull = Get-CheckedDownloadPath $nd
        $oldFull = [IO.Path]::GetFullPath($state.DownloadDir).TrimEnd('\')
        if ($newFull -ieq $oldFull -or (Test-IsProtectedMigrateDir $newFull)) {
            Write-Host '请选择其他下载文件夹。' -ForegroundColor Yellow
            return $false
        }
        if ($Interactive) {
            $answer = Read-Host '[1] 只改保存位置（默认）  [2] 预览并迁移历史下载  [3] 选单个无原链文件迁移  [0] 取消'
            if ($null -ne $answer -and $answer.Trim() -in @('2','3')) {
                if ($answer.Trim() -eq '3') {
                    $pick = Read-Host '粘贴原目录里的视频或音频路径（回车取消）'
                    if ([string]::IsNullOrWhiteSpace($pick)) { return $false }
                    $plan = New-DownloadMigrationPlan $state.DownloadDir $newFull -SelectedMedia $pick.Trim().Trim('"')
                } else { $plan = New-DownloadMigrationPlan $state.DownloadDir $newFull }
                if (!$plan.Families.Count) {
                    [void](Show-DownloadMigrationPreview $plan $false)
                    return $false
                }
                $snap = New-MigrationSnapshot $plan
                $frozenPlan = $snap.Json | ConvertFrom-Json
                if (!(Show-DownloadMigrationPreview $frozenPlan $true)) { return $false }
                $approved = Confirm-MigrationSnapshot $snap -Approve
                $run = Invoke-ConfirmedDownloadMigration $approved
                if ($run.Failed -gt 0) {
                    Write-Host "迁移未全部完成（成功 $($run.Cleaned + $run.Incomplete)/$($run.Total) 组，失败 $($run.Failed) 组）。" -ForegroundColor Yellow
                    Write-Host "任务编号：$($run.TaskId)；未完成组的原文件已保留，未更改保存位置，请先人工核对。" -ForegroundColor Yellow
                    foreach ($e in $run.Errors) { Write-Host "  - $e" -ForegroundColor Yellow }
                    return $false
                }
                $saved = $state.PSObject.Copy()
                $saved.DownloadDir = $newFull
                Save-LauncherState $saved
                $state.DownloadDir = $newFull
                if ($run.Incomplete -gt 0) {
                    Write-Host "已改为 $newFull，全部 $($run.Total) 组已写入目标，但有 $($run.Incomplete) 组原文件或临时文件未自动清理（任务 $($run.TaskId)），请人工核对：" -ForegroundColor Yellow
                    foreach ($p in ($run.RetainedParts + $run.RetainedSources)) { Write-Host "  - $p" -ForegroundColor Yellow }
                    foreach ($e in $run.Errors) { Write-Host "  - $e" -ForegroundColor Yellow }
                } else {
                    Write-Host "已迁移 $($run.Cleaned) 组并改为 $newFull，其余无关文件留在原处。" -ForegroundColor Green
                }
                return $true
            }
            if ($null -eq $answer -or $answer.Trim() -notin @('','1')) { return $false }
        }
        [void][IO.Directory]::CreateDirectory($newFull)
        $saved = $state.PSObject.Copy()
        $saved.DownloadDir = $newFull
        Save-LauncherState $saved
        $state.DownloadDir = $newFull
        Write-Host "已改为 $newFull，原文件留在原处。" -ForegroundColor Green
        return $true
    } catch {
        Write-Host "未更改下载目录：$($_.Exception.Message)" -ForegroundColor Yellow
        return $false
    }
}

