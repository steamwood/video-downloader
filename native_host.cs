// Video Downloader Companion — Zero-Latency Native Messaging Host & Parallel SRT Translator (Windows)
// Compiled once locally via built-in Windows .NET Framework 4.x csc.exe (zero external dependencies):
//   csc.exe /nologo /optimize+ /target:exe /r:System.Web.Extensions.dll /out:native_host.exe native_host.cs
//
// Modes:
//   1) Default (no args): Chrome / Edge Native Messaging stdio host (4-byte LE uint32 + UTF-8 JSON)
//      -> ~15-25ms queue injection & focus (50x faster than PowerShell + Add-Type!)
//   2) --translate-srt <in.srt> <out.srt> <targetLang> [progFile] [proxyUrl]
//      -> Parallel batched Google Translate (gtx) engine to defeat YouTube timedtext HTTP 429!

using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;

namespace VideoDownloaderNativeHost
{
    internal static class Win32
    {
        [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr hWnd);
        [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
        [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
        [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
        [DllImport("user32.dll")] public static extern bool AllowSetForegroundWindow(int dwProcessId);
        [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        public struct STARTUPINFO
        {
            public int cb; public string lpReserved; public string lpDesktop; public string lpTitle;
            public int dwX; public int dwY; public int dwXSize; public int dwYSize;
            public int dwXCountChars; public int dwYCountChars; public int dwFillAttribute;
            public int dwFlags; public short wShowWindow; public short cbReserved2;
            public IntPtr lpReserved2; public IntPtr hStdInput; public IntPtr hStdOutput; public IntPtr hStdError;
        }

        [StructLayout(LayoutKind.Sequential)]
        public struct PROCESS_INFORMATION
        {
            public IntPtr hProcess; public IntPtr hThread; public int dwProcessId; public int dwThreadId;
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        public static extern bool CreateProcessW(
            string lpApplicationName, string lpCommandLine, IntPtr lpProcessAttributes, IntPtr lpThreadAttributes,
            bool bInheritHandles, uint dwCreationFlags, IntPtr lpEnvironment, string lpCurrentDirectory,
            ref STARTUPINFO lpStartupInfo, out PROCESS_INFORMATION lpProcessInformation);

        [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr hObject);

        public static int StartDetachedNoWindow(string exePath, string args, string workDir)
        {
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

    internal sealed class SrtCue
    {
        public long StartMs;
        public long EndMs;
        public string Timing;
        public string Text;
    }

    internal sealed class Program
    {
        private const string AppVersion = "v1.6.0";
        private static readonly UTF8Encoding Utf8NoBom = new UTF8Encoding(false);
        private static readonly JavaScriptSerializer Json = new JavaScriptSerializer { MaxJsonLength = 32 * 1024 * 1024 };

        private static string BaseDir;
        private static string GuiScript;
        private static string InstanceFile;
        private static string InboxDir;

        private static int Main(string[] args)
        {
            try
            {
                ServicePointManager.SecurityProtocol = (SecurityProtocolType)3072 | SecurityProtocolType.Tls12;
                ServicePointManager.DefaultConnectionLimit = 16;
            }
            catch { }

            if (args != null && args.Length >= 4 && string.Equals(args[0], "--translate-srt", StringComparison.OrdinalIgnoreCase))
            {
                string inSrt = args[1];
                string outSrt = args[2];
                string targetLang = args[3];
                string progFile = args.Length >= 5 ? args[4] : "";
                string proxyUrl = args.Length >= 6 ? args[5] : "";
                string cleanSrcOut = args.Length >= 7 ? args[6] : "";
                return RunTranslateSrt(inSrt, outSrt, targetLang, progFile, proxyUrl, cleanSrcOut);
            }

            BaseDir = Path.GetDirectoryName(typeof(Program).Assembly.Location);
            GuiScript = Path.Combine(BaseDir, "gui_downloader.ps1");
            string tmp = Path.GetTempPath();
            InstanceFile = Path.Combine(tmp, "vd_gui_instance.json");
            InboxDir = Path.Combine(tmp, "vd_gui_inbox");

            RunNativeMessagingLoop();
            return 0;
        }

        // =====================================================================
        // 1. Chrome / Edge Native Messaging Loop (Zero-Latency Binary Protocol)
        // =====================================================================
        private static void RunNativeMessagingLoop()
        {
            Stream stdin = Console.OpenStandardInput();
            Stream stdout = Console.OpenStandardOutput();
            try
            {
                while (true)
                {
                    byte[] lenBuf = ReadExact(stdin, 4);
                    if (lenBuf == null) break;
                    uint msgLen = BitConverter.ToUInt32(lenBuf, 0);
                    if (msgLen == 0 || msgLen > 8388608u)
                    {
                        SendNative(stdout, new Dictionary<string, object> {
                            { "ok", false }, { "error", "Invalid message length: " + msgLen }
                        });
                        break;
                    }
                    byte[] payloadBuf = ReadExact(stdin, (int)msgLen);
                    if (payloadBuf == null) break;

                    Dictionary<string, object> msg;
                    try
                    {
                        msg = Json.DeserializeObject(Utf8NoBom.GetString(payloadBuf)) as Dictionary<string, object>;
                    }
                    catch
                    {
                        SendNative(stdout, new Dictionary<string, object> {
                            { "ok", false }, { "error", "Malformed JSON payload" }
                        });
                        continue;
                    }

                    string action = GetStr(msg, "action");
                    if (action == "ping")
                    {
                        SendNative(stdout, new Dictionary<string, object> {
                            { "ok", true },
                            { "version", AppVersion },
                            { "baseDir", BaseDir },
                            { "host", "windows-native" },
                            { "guiReady", File.Exists(GuiScript) }
                        });
                        continue;
                    }

                    if (action == "download")
                    {
                        HandleDownloadAction(stdout, msg);
                        continue;
                    }

                    SendNative(stdout, new Dictionary<string, object> {
                        { "ok", false }, { "error", "Unsupported action: " + action }
                    });
                }
            }
            catch (Exception ex)
            {
                try
                {
                    SendNative(stdout, new Dictionary<string, object> {
                        { "ok", false }, { "error", ex.Message }
                    });
                }
                catch { }
            }
        }

        private static void HandleDownloadAction(Stream stdout, Dictionary<string, object> msg)
        {
            string url = GetStr(msg, "url").Trim();
            Uri target;
            if (!Uri.TryCreate(url, UriKind.Absolute, out target) ||
                (target.Scheme != "http" && target.Scheme != "https") ||
                target.Host.Length == 0 || target.UserInfo.Length != 0 || target.Port == 0 ||
                Regex.IsMatch(url, @"[\s\x00-\x1f\x7f\\""]"))
            {
                SendNative(stdout, new Dictionary<string, object> {
                    { "ok", false }, { "error", "无效的网页链接（仅支持 http/https）" }
                });
                return;
            }
            if (!File.Exists(GuiScript))
            {
                SendNative(stdout, new Dictionary<string, object> {
                    { "ok", false }, { "error", "未找到极简窗口程序 gui_downloader.ps1（" + BaseDir + "）" }
                });
                return;
            }

            string mode = GetStr(msg, "mode");
            if (mode != "window" && mode != "best_mp4" && mode != "best_1080" && mode != "video_only" && mode != "audio_mp3")
                mode = "window";

            string theme = GetStr(msg, "theme");
            if (theme != "dark" && theme != "light") theme = "system";

            string site = DetectSite(url);
            object login;
            bool hasLogin = msg.TryGetValue("hasLoginCookie", out login) && login is bool && (bool)login;
            string ckText = GetStr(msg, "cookiesNetscape");
            string syncedFile;
            string tempCookieFile;
            bool ckSynced = SyncSiteCookies(site, hasLogin, ckText, out syncedFile, out tempCookieFile);
            string canonKey = GetCanonicalVideoKey(url);

            Dictionary<string, object> jobPayload = new Dictionary<string, object> {
                { "url", url },
                { "canonicalKey", canonKey },
                { "title", GetStr(msg, "title") },
                { "mode", mode },
                { "theme", theme },
                { "site", site },
                { "cookieSynced", ckSynced },
                { "syncedFile", syncedFile },
                { "tempCookieFile", tempCookieFile },
                { "createdAt", DateTime.Now.ToString("o") }
            };

            using (Mutex mutex = new Mutex(false, @"Local\SteamwoodVideoDownloaderSingleInstance"))
            {
                bool locked = false;
                bool delivered = false;
                string jobPath = null;
                try
                {
                    try { locked = mutex.WaitOne(4000); }
                    catch (AbandonedMutexException) { locked = true; }

                    if (!locked) throw new TimeoutException("下载队列繁忙，请稍后重试。");
                    ExistingInstance existing = ReadExistingInstance();
                    if (existing != null)
                    {
                        bool alreadyKnown = existing.KnownKeys.Contains(canonKey);
                        if (!alreadyKnown || mode != "window")
                        {
                            Directory.CreateDirectory(InboxDir);
                            string inboxName = string.Format("{0}_{1}.json", DateTime.UtcNow.Ticks, Guid.NewGuid().ToString("N").Substring(0, 8));
                            WriteFileAtomic(Path.Combine(InboxDir, inboxName), Json.Serialize(jobPayload));
                            delivered = true;
                        }
                        else if (!string.IsNullOrEmpty(tempCookieFile) && File.Exists(tempCookieFile))
                        {
                            try { File.Delete(tempCookieFile); } catch { }
                        }

                        bool focused = FocusExistingWindow(existing.Pid, existing.Hwnd);
                        string act = alreadyKnown ? "focused" : (existing.IsBusy ? "queued" : "replaced");
                        SendNative(stdout, new Dictionary<string, object> {
                            { "ok", true },
                            { "version", AppVersion },
                            { "site", site },
                            { "cookieSynced", ckSynced },
                            { "syncedFile", syncedFile },
                            { "actionTaken", act },
                            { "focused", focused },
                            { "pid", existing.Pid }
                        });
                        return;
                    }

                    // Clean stale orphaned inbox items
                    if (Directory.Exists(InboxDir))
                    {
                        try
                        {
                            foreach (string f in Directory.GetFiles(InboxDir))
                            {
                                if (Regex.IsMatch(Path.GetFileName(f), @"^\d+_[a-f0-9]{8}\.json$"))
                                    try { File.Delete(f); } catch { }
                            }
                        }
                        catch { }
                    }

                    jobPath = Path.Combine(Path.GetTempPath(), "vd_gui_job_" + Guid.NewGuid().ToString("N").Substring(0, 12) + ".json");
                    File.WriteAllText(jobPath, Json.Serialize(jobPayload), Utf8NoBom);

                    int childPid = StartMinimalGuiProcess(jobPath);
                    if (childPid > 0)
                    {
                        delivered = true;
                        WriteInstanceState(childPid, 0L, url, canonKey, mode != "window");
                    }
                    SendNative(stdout, new Dictionary<string, object> {
                        { "ok", childPid > 0 },
                        { "version", AppVersion },
                        { "site", site },
                        { "cookieSynced", ckSynced },
                        { "syncedFile", syncedFile },
                        { "actionTaken", "launched" },
                        { "pid", childPid }
                    });
                }
                finally
                {
                    if (!delivered)
                    {
                        try { if (File.Exists(jobPath)) File.Delete(jobPath); } catch { }
                        try { if (File.Exists(tempCookieFile)) File.Delete(tempCookieFile); } catch { }
                    }
                    if (locked) { try { mutex.ReleaseMutex(); } catch { } }
                }
            }
        }

        private static byte[] ReadExact(Stream s, int count)
        {
            byte[] buf = new byte[count];
            int offset = 0;
            while (offset < count)
            {
                int n = s.Read(buf, offset, count - offset);
                if (n <= 0) return null;
                offset += n;
            }
            return buf;
        }

        private static void SendNative(Stream stdout, Dictionary<string, object> payload)
        {
            string jsonStr = Json.Serialize(payload);
            byte[] bytes = Utf8NoBom.GetBytes(jsonStr);
            byte[] lenBytes = BitConverter.GetBytes((uint)bytes.Length);
            stdout.Write(lenBytes, 0, 4);
            stdout.Write(bytes, 0, bytes.Length);
            stdout.Flush();
        }

        private static string GetStr(Dictionary<string, object> d, string key)
        {
            object v;
            if (d != null && d.TryGetValue(key, out v) && v != null) return Convert.ToString(v);
            return "";
        }

        private static bool GetBool(Dictionary<string, object> d, string key)
        {
            object v;
            if (d != null && d.TryGetValue(key, out v) && v != null)
            {
                try { return Convert.ToBoolean(v); } catch { }
            }
            return false;
        }

        private static string DetectSite(string url)
        {
            string host = new Uri(url).Host.TrimEnd('.');
            if (Regex.IsMatch(host, @"(^|\.)(bilibili\.com|b23\.tv|bili2233\.cn)$", RegexOptions.IgnoreCase)) return "Bilibili";
            if (Regex.IsMatch(host, @"(^|\.)(youtube\.com|youtu\.be)$", RegexOptions.IgnoreCase)) return "YouTube";
            if (Regex.IsMatch(host, @"(^|\.)(douyin\.com|iesdouyin\.com)$", RegexOptions.IgnoreCase)) return "Douyin";
            if (Regex.IsMatch(host, @"(^|\.)(twitter\.com|x\.com)$", RegexOptions.IgnoreCase)) return "X/Twitter";
            return "通用站点";
        }

        private static string GetCanonicalVideoKey(string url)
        {
            string u = (url ?? "").Trim();
            Match m = Regex.Match(u, @"^https?://(?:[a-z0-9-]+\.)*bilibili\.com/video/(BV[0-9A-Za-z]+|av\d+)", RegexOptions.IgnoreCase);
            if (m.Success)
            {
                string vid = m.Groups[1].Value;
                Match pm = Regex.Match(u, @"[?&]p=(\d+)", RegexOptions.IgnoreCase);
                string pNum = pm.Success ? pm.Groups[1].Value : "1";
                return "bili:" + vid + ":p" + pNum;
            }
            m = Regex.Match(u, @"^https?://(?:[a-z0-9-]+\.)*bilibili\.com/bangumi/play/(ep\d+|ss\d+)", RegexOptions.IgnoreCase);
            if (m.Success) return "bili:" + m.Groups[1].Value.ToLowerInvariant();

            m = Regex.Match(u, @"^https?://(?:[a-z0-9-]+\.)*(?:youtube\.com/watch\?[^#]*[?&]v=|youtube\.com/watch\?v=|youtu\.be/|youtube\.com/shorts/)([A-Za-z0-9_-]{6,})", RegexOptions.IgnoreCase);
            if (m.Success) return "yt:" + m.Groups[1].Value;

            try
            {
                Uri uri = new Uri(u);
                return uri.Scheme.ToLowerInvariant() + "://" + uri.Authority.ToLowerInvariant() + uri.AbsolutePath.TrimEnd('/') + uri.Query;
            }
            catch
            {
                int hashIdx = u.IndexOf('#');
                return (hashIdx >= 0 ? u.Substring(0, hashIdx) : u).TrimEnd('/');
            }
        }

        private static void WriteFileAtomic(string destPath, string content)
        {
            string dir = Path.GetDirectoryName(destPath);
            if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
            string tmp = Path.Combine(dir, string.Format("_tmp_nm_{0}_{1}.tmp", Process.GetCurrentProcess().Id, Guid.NewGuid().ToString("N").Substring(0, 8)));
            // A polling GUI must never observe a partial inbox item.
            try
            {
                File.WriteAllText(tmp, content, Utf8NoBom);
                if (File.Exists(destPath)) File.Replace(tmp, destPath, null);
                else File.Move(tmp, destPath);
            }
            finally { try { File.Delete(tmp); } catch { } }
        }

        private sealed class ExistingInstance
        {
            public int Pid;
            public IntPtr Hwnd;
            public HashSet<string> KnownKeys;
            public bool IsBusy;
        }

        private static ExistingInstance ReadExistingInstance()
        {
            if (!File.Exists(InstanceFile)) return null;
            try
            {
                string raw = File.ReadAllText(InstanceFile, Utf8NoBom);
                Dictionary<string, object> obj = Json.DeserializeObject(raw) as Dictionary<string, object>;
                if (obj == null || !obj.ContainsKey("pid")) return null;
                int pid = Convert.ToInt32(obj["pid"]);
                if (pid <= 0) return null;
                try
                {
                    Process p = Process.GetProcessById(pid);
                    if (p == null || p.HasExited) return null;
                    string pname = (p.ProcessName ?? "").ToLowerInvariant();
                    if (pname != "powershell" && pname != "pwsh") return null;
                    long savedStart = 0L;
                    if (obj.ContainsKey("processStartUtc") && obj["processStartUtc"] != null)
                    {
                        try { savedStart = Convert.ToInt64(obj["processStartUtc"]); } catch { }
                    }
                    if (savedStart > 0L)
                    {
                        long actualStart = p.StartTime.ToUniversalTime().Ticks;
                        if (Math.Abs(actualStart - savedStart) > TimeSpan.FromSeconds(5).Ticks) return null;
                    }
                }
                catch { return null; }

                long hwndVal = 0L;
                if (obj.ContainsKey("hwnd") && obj["hwnd"] != null)
                {
                    try { hwndVal = Convert.ToInt64(obj["hwnd"]); } catch { }
                }

                HashSet<string> keys = new HashSet<string>(StringComparer.Ordinal);
                object kk;
                if (obj.TryGetValue("knownKeys", out kk) && kk is IEnumerable)
                {
                    foreach (object item in (IEnumerable)kk)
                    {
                        if (item != null) keys.Add(Convert.ToString(item));
                    }
                }
                string ck = GetStr(obj, "canonicalKey");
                if (!string.IsNullOrEmpty(ck)) keys.Add(ck);

                return new ExistingInstance {
                    Pid = pid,
                    Hwnd = new IntPtr(hwndVal),
                    KnownKeys = keys,
                    IsBusy = GetBool(obj, "isBusy")
                };
            }
            catch { return null; }
        }

        private static void WriteInstanceState(int guiPid, long hwnd, string url, string canonicalKey, bool isBusy)
        {
            long startTicks = 0L;
            try
            {
                Process p = Process.GetProcessById(guiPid);
                if (p != null && !p.HasExited) startTicks = p.StartTime.ToUniversalTime().Ticks;
            }
            catch { }
            Dictionary<string, object> obj = new Dictionary<string, object> {
                { "pid", guiPid },
                { "processStartUtc", startTicks },
                { "baseDir", BaseDir },
                { "hwnd", hwnd },
                { "url", url },
                { "canonicalKey", canonicalKey },
                { "knownKeys", new string[] { canonicalKey } },
                { "isBusy", isBusy },
                { "updatedAt", DateTime.Now.ToString("o") }
            };
            WriteFileAtomic(InstanceFile, Json.Serialize(obj));
        }

        private static bool FocusExistingWindow(int targetPid, IntPtr hwnd)
        {
            IntPtr h = hwnd;
            if (h == IntPtr.Zero || !Win32.IsWindow(h))
            {
                for (int i = 0; i < 20; i++)
                {
                    Thread.Sleep(50);
                    ExistingInstance cur = ReadExistingInstance();
                    if (cur != null && cur.Pid == targetPid && cur.Hwnd != IntPtr.Zero && Win32.IsWindow(cur.Hwnd))
                    {
                        h = cur.Hwnd;
                        break;
                    }
                }
            }
            if (h == IntPtr.Zero)
            {
                try
                {
                    Process p = Process.GetProcessById(targetPid);
                    if (p != null && p.MainWindowHandle != IntPtr.Zero) h = p.MainWindowHandle;
                }
                catch { }
            }
            if (h != IntPtr.Zero && Win32.IsWindow(h))
            {
                Win32.ShowWindow(h, Win32.IsIconic(h) ? 9 : 5);
                Win32.AllowSetForegroundWindow(targetPid);
                uint swpFlags = 0x0001u | 0x0002u | 0x0040u;
                Win32.SetWindowPos(h, new IntPtr(-1), 0, 0, 0, 0, swpFlags);
                Win32.SetWindowPos(h, new IntPtr(-2), 0, 0, 0, 0, swpFlags);
                Win32.SetForegroundWindow(h);
                return true;
            }
            return false;
        }

        private static bool SyncSiteCookies(string site, bool hasLoginCookie, string cookiesNetscape, out string syncedFile, out string tempCookieFile)
        {
            syncedFile = "";
            tempCookieFile = "";
            if (!hasLoginCookie || string.IsNullOrWhiteSpace(cookiesNetscape)) return false;

            if (site == "Bilibili")
            {
                if (Regex.IsMatch(cookiesNetscape, @"\tSESSDATA\t\S+", RegexOptions.Multiline))
                {
                    WriteFileAtomic(Path.Combine(BaseDir, "bilibili_cookies.txt"), cookiesNetscape);
                    syncedFile = "bilibili_cookies.txt";
                    return true;
                }
            }
            else if (site == "YouTube")
            {
                if (Regex.IsMatch(cookiesNetscape, @"\t(SAPISID|__Secure-3PAPISID|LOGIN_INFO|SID)\t\S+", RegexOptions.Multiline))
                {
                    WriteFileAtomic(Path.Combine(BaseDir, "youtube_cookies.txt"), cookiesNetscape);
                    syncedFile = "youtube_cookies.txt";
                    return true;
                }
            }
            else
            {
                string tmpCk = Path.Combine(Path.GetTempPath(), "vd_cookie_" + Guid.NewGuid().ToString("N").Substring(0, 12) + ".txt");
                File.WriteAllText(tmpCk, cookiesNetscape, Utf8NoBom);
                syncedFile = "session";
                tempCookieFile = tmpCk;
                return true;
            }
            return false;
        }

        private static int StartMinimalGuiProcess(string jobFilePath)
        {
            string sysRoot = Environment.GetFolderPath(Environment.SpecialFolder.Windows);
            string psExe = Path.Combine(sysRoot, @"System32\WindowsPowerShell\v1.0\powershell.exe");
            string args = string.Format("-STA -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"{0}\" -JobFile \"{1}\"", GuiScript, jobFilePath);
            return Win32.StartDetachedNoWindow(psExe, args, BaseDir);
        }

        // =====================================================================
        // 2. Parallel Batched SRT Auto-Translator (Defeats YouTube HTTP 429!)
        // =====================================================================
        private static string MapGoogleTranslateLang(string code)
        {
            string lc = (code ?? "zh-CN").Trim().ToLowerInvariant();
            if (lc == "zh-hans" || lc == "zh-cn" || lc == "zh" || lc == "ai-zh" || lc.StartsWith("zh-hans") || lc.StartsWith("zh-cn"))
                return "zh-CN";
            if (lc == "zh-hant" || lc == "zh-tw" || lc == "zh-hk" || lc.StartsWith("zh-hant") || lc.StartsWith("zh-tw") || lc.StartsWith("zh-hk"))
                return "zh-TW";
            if (lc == "en" || lc.StartsWith("en-") || lc == "ai-en") return "en";
            if (lc == "ja" || lc.StartsWith("ja-") || lc == "ai-ja" || lc == "jpn") return "ja";
            if (lc == "ko" || lc.StartsWith("ko-") || lc == "ai-ko") return "ko";
            return lc;
        }

        private static long ParseSrtTimeMs(string t)
        {
            Match m = Regex.Match((t ?? "").Trim(), @"^(\d+):(\d{2}):(\d{2})[,\.](\d{1,3})$");
            if (!m.Success) return -1L;
            long h = long.Parse(m.Groups[1].Value);
            long mi = long.Parse(m.Groups[2].Value);
            long s = long.Parse(m.Groups[3].Value);
            long ms = long.Parse(m.Groups[4].Value.PadRight(3, '0'));
            return h * 3600000L + mi * 60000L + s * 1000L + ms;
        }

        private static string FormatSrtTimeMs(long ms)
        {
            if (ms < 0) ms = 0;
            long h = ms / 3600000L; ms %= 3600000L;
            long m = ms / 60000L; ms %= 60000L;
            long s = ms / 1000L; ms %= 1000L;
            return string.Format("{0:D2}:{1:D2}:{2:D2},{3:D3}", h, m, s, ms);
        }

        private static bool IsSoundTagCue(string s)
        {
            string t = (s ?? "").Trim();
            if (t.Length < 3 || t.Length > 28) return false;
            return (t.StartsWith("[") && t.EndsWith("]")) || (t.StartsWith("(") && t.EndsWith(")")) || (t.StartsWith("♪") && t.EndsWith("♪"));
        }

        private static bool EndsWithSentencePunct(string s)
        {
            string t = (s ?? "").TrimEnd();
            if (t.Length == 0) return false;
            char c = t[t.Length - 1];
            return c == '.' || c == '?' || c == '!' || c == '。' || c == '？' || c == '！' || c == '…';
        }

        private static bool IsMostlyCjk(string s)
        {
            if (string.IsNullOrEmpty(s)) return false;
            int cjk = 0, total = 0;
            foreach (char ch in s)
            {
                if (char.IsWhiteSpace(ch)) continue;
                total++;
                if ((ch >= 0x3040 && ch <= 0x30FF) || (ch >= 0x4E00 && ch <= 0x9FFF) || (ch >= 0xAC00 && ch <= 0xD7AF)) cjk++;
            }
            return total > 0 && (cjk * 2 >= total);
        }

        private static List<SrtCue> GroupAsrCues(List<SrtCue> cues)
        {
            if (cues.Count < 6) return cues;
            // First trim rolling YouTube SRT overlaps (where cue[i].EndMs extends past cue[i+1].StartMs)
            // so each cue reflects its true spoken span before contextual phrase grouping!
            for (int i = 0; i < cues.Count - 1; i++)
            {
                if (cues[i].StartMs >= 0 && cues[i + 1].StartMs > cues[i].StartMs + 50L && cues[i].EndMs > cues[i + 1].StartMs)
                {
                    cues[i].EndMs = cues[i + 1].StartMs;
                    cues[i].Timing = FormatSrtTimeMs(cues[i].StartMs) + " --> " + FormatSrtTimeMs(cues[i].EndMs);
                }
            }

            int punctCount = 0;
            foreach (SrtCue c in cues)
            {
                if (EndsWithSentencePunct(c.Text)) punctCount++;
            }
            // Only regroup unpunctuated auto-speech-recognition (ASR) captions; keep human-punctuated subtitles 1:1!
            if ((double)punctCount / cues.Count >= 0.25) return cues;

            List<SrtCue> grouped = new List<SrtCue>();
            foreach (SrtCue c in cues)
            {
                if (grouped.Count == 0 || c.StartMs < 0 || c.EndMs < 0 || IsSoundTagCue(c.Text))
                {
                    grouped.Add(c);
                    continue;
                }
                SrtCue prev = grouped[grouped.Count - 1];
                if (prev.StartMs < 0 || prev.EndMs < 0 || IsSoundTagCue(prev.Text) || EndsWithSentencePunct(prev.Text))
                {
                    grouped.Add(c);
                    continue;
                }

                long gap = c.StartMs - prev.EndMs;
                long span = c.EndMs - prev.StartMs;
                bool cjk = IsMostlyCjk(prev.Text) || IsMostlyCjk(c.Text);
                string combined = cjk ? (prev.Text + c.Text) : (prev.Text + " " + c.Text);
                int maxChars = cjk ? 36 : 115;
                int wordCount = cjk ? 0 : combined.Split(new char[] { ' ' }, StringSplitOptions.RemoveEmptyEntries).Length;

                if (gap <= 650L && span <= 7500L && combined.Length <= maxChars && (cjk || wordCount <= 20))
                {
                    prev.EndMs = Math.Max(prev.EndMs, c.EndMs);
                    prev.Text = combined;
                    prev.Timing = FormatSrtTimeMs(prev.StartMs) + " --> " + FormatSrtTimeMs(prev.EndMs);
                }
                else
                {
                    grouped.Add(c);
                }
            }
            return grouped;
        }

        private static List<SrtCue> ParseAndCleanSrt(string path)
        {
            string raw = File.ReadAllText(path, Utf8NoBom).TrimStart('\uFEFF').Replace("\r\n", "\n").Replace("\r", "\n");
            string[] blocks = Regex.Split(raw.Trim(), @"\n\n+");
            List<SrtCue> result = new List<SrtCue>();
            Regex tagRx = new Regex("<[^>]+>", RegexOptions.Compiled);
            Regex timeRx = new Regex(@"(\d+:\d{2}:\d{2}[,\.]\d{1,3})\s*-->\s*(\d+:\d{2}:\d{2}[,\.]\d{1,3})", RegexOptions.Compiled);

            foreach (string blk in blocks)
            {
                string[] rawLines = blk.Split('\n');
                List<string> lines = new List<string>();
                foreach (string rl in rawLines)
                {
                    string t = rl.Trim();
                    if (t.Length > 0) lines.Add(t);
                }
                if (lines.Count < 2) continue;
                int timeIdx = -1;
                Match tm = null;
                for (int i = 0; i < Math.Min(2, lines.Count); i++)
                {
                    Match m = timeRx.Match(lines[i]);
                    if (m.Success) { timeIdx = i; tm = m; break; }
                }
                if (timeIdx < 0 || timeIdx + 1 >= lines.Count) continue;

                long sMs = ParseSrtTimeMs(tm.Groups[1].Value);
                long eMs = ParseSrtTimeMs(tm.Groups[2].Value);
                if (eMs <= sMs) continue;

                List<string> txtLines = new List<string>();
                for (int j = timeIdx + 1; j < lines.Count; j++)
                {
                    string cl = tagRx.Replace(lines[j], "")
                        .Replace("\\h", " ")
                        .Replace("&amp;", "&").Replace("&lt;", "<").Replace("&gt;", ">")
                        .Replace("&quot;", "\"").Replace("&#39;", "'").Replace("&nbsp;", " ").Trim();
                    if (cl.Length > 0) txtLines.Add(cl);
                }
                if (txtLines.Count == 0) continue;

                // Deduplicate rolling YouTube auto-captions before contextual grouping
                string joined = string.Join(" ", txtLines.ToArray());
                if (result.Count > 0)
                {
                    SrtCue prev = result[result.Count - 1];
                    if (string.Equals(joined, prev.Text, StringComparison.Ordinal))
                    {
                        if (eMs > prev.EndMs)
                        {
                            prev.EndMs = eMs;
                            prev.Timing = FormatSrtTimeMs(prev.StartMs) + " --> " + FormatSrtTimeMs(prev.EndMs);
                        }
                        continue;
                    }
                    if (txtLines.Count >= 2 && prev.Text.EndsWith(txtLines[0], StringComparison.Ordinal))
                    {
                        txtLines.RemoveAt(0);
                        joined = string.Join(" ", txtLines.ToArray());
                    }
                }
                if (joined.Length == 0) continue;
                // Skip ultra-brief 10ms transition flashes when identical next line takes over
                if (eMs - sMs <= 30L && result.Count > 0 && IsSoundTagCue(joined) == false) continue;

                result.Add(new SrtCue {
                    StartMs = sMs,
                    EndMs = eMs,
                    Timing = FormatSrtTimeMs(sMs) + " --> " + FormatSrtTimeMs(eMs),
                    Text = joined
                });
            }
            return GroupAsrCues(result);
        }

        private static string[] TranslateLinesViaGtx(List<string> lines, string targetLang, IWebProxy proxy)
        {
            if (lines.Count == 0) return new string[0];
            string[] outArr = TryTranslateChunk(lines, targetLang, proxy);
            if (outArr != null && outArr.Length == lines.Count) return outArr;

            // If a batch merged/split newlines, recursively split in half until 100% aligned!
            if (lines.Count > 1)
            {
                int mid = lines.Count / 2;
                string[] left = TranslateLinesViaGtx(lines.GetRange(0, mid), targetLang, proxy);
                string[] right = TranslateLinesViaGtx(lines.GetRange(mid, lines.Count - mid), targetLang, proxy);
                string[] merged = new string[lines.Count];
                Array.Copy(left, 0, merged, 0, left.Length);
                Array.Copy(right, 0, merged, left.Length, right.Length);
                return merged;
            }
            // Single line fallback
            string[] single = TryTranslateChunk(lines, targetLang, proxy);
            if (single != null && single.Length > 0) return new string[] { string.Join(" ", single) };
            return new string[] { lines[0] };
        }

        private static string[] TryTranslateChunk(List<string> lines, string targetLang, IWebProxy proxy)
        {
            string joined = string.Join("\n", lines.ToArray());
            string bodyStr = "q=" + Uri.EscapeDataString(joined);
            byte[] bodyBytes = Utf8NoBom.GetBytes(bodyStr);
            string url = "https://translate.googleapis.com/translate_a/single?client=gtx&sl=auto&tl=" + Uri.EscapeDataString(targetLang) + "&dt=t";

            for (int attempt = 0; attempt < 3; attempt++)
            {
                try
                {
                    HttpWebRequest req = (HttpWebRequest)WebRequest.Create(url);
                    req.Method = "POST";
                    req.ContentType = "application/x-www-form-urlencoded; charset=UTF-8";
                    req.UserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36";
                    req.Timeout = 20000;
                    req.ReadWriteTimeout = 20000;
                    if (proxy != null) req.Proxy = proxy;
                    req.ContentLength = bodyBytes.Length;
                    using (Stream reqStream = req.GetRequestStream())
                    {
                        reqStream.Write(bodyBytes, 0, bodyBytes.Length);
                    }
                    using (HttpWebResponse resp = (HttpWebResponse)req.GetResponse())
                    using (StreamReader sr = new StreamReader(resp.GetResponseStream(), Encoding.UTF8))
                    {
                        string respText = sr.ReadToEnd();
                        object parsed = Json.DeserializeObject(respText);
                        object[] top = parsed as object[];
                        if (top == null || top.Length == 0) return null;
                        object[] segs = top[0] as object[];
                        if (segs == null) return null;
                        StringBuilder sb = new StringBuilder();
                        foreach (object segObj in segs)
                        {
                            object[] seg = segObj as object[];
                            if (seg != null && seg.Length > 0 && seg[0] != null)
                                sb.Append(Convert.ToString(seg[0]));
                        }
                        string full = sb.ToString().Replace("\r\n", "\n").Replace("\r", "\n");
                        return full.Split('\n');
                    }
                }
                catch
                {
                    if (attempt < 2) Thread.Sleep(400 * (attempt + 1));
                }
            }
            return null;
        }

        private static void WriteTransProgress(string progFile, int done, int total)
        {
            if (string.IsNullOrEmpty(progFile)) return;
            try
            {
                File.WriteAllText(progFile, string.Format("done={0}\ntotal={1}\n", done, total), Utf8NoBom);
            }
            catch { }
        }

        private static int RunTranslateSrt(string inSrt, string outSrt, string targetLangRaw, string progFile, string proxyUrl, string cleanSrcOut)
        {
            try
            {
                if (!File.Exists(inSrt))
                {
                    Console.Error.WriteLine("Input SRT not found: " + inSrt);
                    return 2;
                }
                List<SrtCue> cues = ParseAndCleanSrt(inSrt);
                if (cues.Count == 0)
                {
                    Console.Error.WriteLine("No cues found in input SRT");
                    return 3;
                }

                // Optionally emit identically-grouped clean source SRT so bilingual subtitles stay 100% phrase-locked!
                if (!string.IsNullOrWhiteSpace(cleanSrcOut))
                {
                    StringBuilder srcSb = new StringBuilder();
                    for (int i = 0; i < cues.Count; i++)
                    {
                        srcSb.Append(i + 1).Append("\r\n");
                        srcSb.Append(cues[i].Timing).Append("\r\n");
                        srcSb.Append(cues[i].Text).Append("\r\n\r\n");
                    }
                    File.WriteAllText(cleanSrcOut, srcSb.ToString(), Utf8NoBom);
                }

                string targetLang = MapGoogleTranslateLang(targetLangRaw);
                IWebProxy proxy = null;
                if (!string.IsNullOrWhiteSpace(proxyUrl))
                {
                    try { proxy = new WebProxy(proxyUrl.Trim()); } catch { }
                }

                // Pack cues into compact ~2800-char batches (max 65 lines per batch)
                List<Tuple<int, List<string>>> batches = new List<Tuple<int, List<string>>>();
                int idx = 0;
                while (idx < cues.Count)
                {
                    int startIdx = idx;
                    List<string> cur = new List<string>();
                    int chars = 0;
                    while (idx < cues.Count && cur.Count < 65)
                    {
                        string t = cues[idx].Text;
                        if (cur.Count > 0 && chars + t.Length + 1 > 2800) break;
                        cur.Add(t);
                        chars += t.Length + 1;
                        idx++;
                    }
                    batches.Add(Tuple.Create(startIdx, cur));
                }

                string[] translated = new string[cues.Count];
                int completedCues = 0;
                int failedBatches = 0;
                object progLock = new object();
                WriteTransProgress(progFile, 0, cues.Count);

                ParallelOptions po = new ParallelOptions { MaxDegreeOfParallelism = 4 };
                Parallel.For(0, batches.Count, po, b =>
                {
                    int startIdx = batches[b].Item1;
                    List<string> srcLines = batches[b].Item2;
                    string[] tr = TranslateLinesViaGtx(srcLines, targetLang, proxy);
                    bool anyChanged = false;
                    for (int k = 0; k < srcLines.Count; k++)
                    {
                        string val = (tr != null && k < tr.Length && !string.IsNullOrWhiteSpace(tr[k])) ? tr[k].Trim() : srcLines[k];
                        if (!string.Equals(val, srcLines[k], StringComparison.Ordinal)) anyChanged = true;
                        translated[startIdx + k] = val;
                    }
                    if (!anyChanged && srcLines.Count >= 5) Interlocked.Increment(ref failedBatches);
                    int nowDone = Interlocked.Add(ref completedCues, srcLines.Count);
                    lock (progLock)
                    {
                        WriteTransProgress(progFile, nowDone, cues.Count);
                    }
                });

                if (batches.Count > 0 && failedBatches == batches.Count)
                {
                    Console.Error.WriteLine("Translation service unreachable or returned untranslated text.");
                    return 4;
                }

                StringBuilder outSb = new StringBuilder();
                for (int i = 0; i < cues.Count; i++)
                {
                    outSb.Append(i + 1).Append("\r\n");
                    outSb.Append(cues[i].Timing).Append("\r\n");
                    outSb.Append(string.IsNullOrEmpty(translated[i]) ? cues[i].Text : translated[i]).Append("\r\n\r\n");
                }
                File.WriteAllText(outSrt, outSb.ToString(), Utf8NoBom);
                WriteTransProgress(progFile, cues.Count, cues.Count);
                return 0;
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine("Translate error: " + ex.Message);
                return 1;
            }
        }
    }
}
