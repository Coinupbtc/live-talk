param(
    [string]$TokenPath = "$env:USERPROFILE\.livetalk\token",
    [string]$LogPath = "$env:USERPROFILE\.livetalk\agent.log",
    [int]$Port = 8795
)

$ErrorActionPreference = "Stop"

function Write-AgentLog {
    param([string]$Message)
    try {
        $dir = Split-Path -Parent $LogPath
        if ($dir -and -not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
        $line = "{0} {1}" -f (Get-Date).ToString("yyyy-MM-dd HH:mm:ss.fff"), $Message
        Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8
    } catch {
        # Never fail the agent because logging failed.
    }
}

$token = ""
if (-not [string]::IsNullOrWhiteSpace($env:LIVE_TALK_SCREEN_TOKEN)) {
    $token = $env:LIVE_TALK_SCREEN_TOKEN.Trim()
} elseif (Test-Path -LiteralPath $TokenPath) {
    try {
        $token = [System.IO.File]::ReadAllText($TokenPath, [System.Text.Encoding]::UTF8).Trim()
    } catch {
        Write-AgentLog ("ERROR unable to read token file: " + $_.Exception.Message)
        exit 1
    }
} else {
    Write-AgentLog ("ERROR token not found. Set LIVE_TALK_SCREEN_TOKEN or create: " + $TokenPath)
    Write-Error ("Token not found. Set `$env:LIVE_TALK_SCREEN_TOKEN (32+ chars) or write it to " + $TokenPath)
    exit 1
}

if ([string]::IsNullOrEmpty($token) -or $token.Length -lt 32) {
    Write-AgentLog "ERROR token missing or shorter than 32 characters"
    exit 1
}

$code = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.Net;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows.Forms;

namespace LiveTalkScreenAgent
{
    public static class Agent
    {
        private const string MutexName = "Local\\LiveTalkScreenAgent";
        private static int _activeStreams = 0;
        private static HttpListener _listener = null;
        private static string _token = null;
        private static int _port = 8795;
        private static readonly object _actionLock = new object();

        [DllImport("user32.dll")]
        private static extern bool SetProcessDPIAware();

        [DllImport("user32.dll")]
        private static extern bool SetProcessDpiAwarenessContext(IntPtr value);

        [DllImport("user32.dll")]
        private static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);

        [DllImport("user32.dll")]
        private static extern bool IsWindowVisible(IntPtr hWnd);

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern int GetWindowTextLength(IntPtr hWnd);

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern int GetClassName(IntPtr hWnd, StringBuilder lpClassName, int nMaxCount);

        [DllImport("user32.dll")]
        private static extern IntPtr GetForegroundWindow();

        [DllImport("user32.dll")]
        private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

        [DllImport("user32.dll")]
        private static extern bool IsIconic(IntPtr hWnd);

        [DllImport("user32.dll")]
        private static extern bool SetForegroundWindow(IntPtr hWnd);

        [DllImport("user32.dll")]
        private static extern bool BringWindowToTop(IntPtr hWnd);

        [DllImport("user32.dll")]
        private static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);

        [DllImport("user32.dll")]
        private static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);

        [DllImport("kernel32.dll")]
        private static extern uint GetCurrentThreadId();

        [DllImport("winmm.dll")]
        private static extern uint timeBeginPeriod(uint uPeriod);

        [DllImport("winmm.dll")]
        private static extern uint timeEndPeriod(uint uPeriod);

        [DllImport("user32.dll")]
        private static extern bool GetCursorPos(out POINT lpPoint);

        [DllImport("user32.dll", SetLastError = true)]
        private static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);

        [DllImport("user32.dll")]
        private static extern IntPtr WindowFromPoint(POINT pt);

        [DllImport("user32.dll")]
        private static extern IntPtr GetAncestor(IntPtr hWnd, uint gaFlags);

        [DllImport("user32.dll")]
        private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

        private delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

        [StructLayout(LayoutKind.Sequential)]
        private struct POINT
        {
            public int X;
            public int Y;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct RECT
        {
            public int Left;
            public int Top;
            public int Right;
            public int Bottom;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct MOUSEINPUT
        {
            public int dx;
            public int dy;
            public uint mouseData;
            public uint dwFlags;
            public uint time;
            public IntPtr dwExtraInfo;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct KEYBDINPUT
        {
            public ushort wVk;
            public ushort wScan;
            public uint dwFlags;
            public uint time;
            public IntPtr dwExtraInfo;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct HARDWAREINPUT
        {
            public uint uMsg;
            public ushort wParamL;
            public ushort wParamH;
        }

        [StructLayout(LayoutKind.Explicit)]
        private struct INPUTUNION
        {
            [FieldOffset(0)]
            public MOUSEINPUT mi;
            [FieldOffset(0)]
            public KEYBDINPUT ki;
            [FieldOffset(0)]
            public HARDWAREINPUT hi;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct INPUT
        {
            public uint type;
            public INPUTUNION u;
        }

        private const uint INPUT_MOUSE = 0;
        private const uint INPUT_KEYBOARD = 1;
        private const uint KEYEVENTF_KEYUP = 0x0002;
        private const uint KEYEVENTF_UNICODE = 0x0004;
        private const uint KEYEVENTF_EXTENDEDKEY = 0x0001;
        private const uint MOUSEEVENTF_MOVE = 0x0001;
        private const uint MOUSEEVENTF_LEFTDOWN = 0x0002;
        private const uint MOUSEEVENTF_LEFTUP = 0x0004;
        private const uint MOUSEEVENTF_RIGHTDOWN = 0x0008;
        private const uint MOUSEEVENTF_RIGHTUP = 0x0010;
        private const uint MOUSEEVENTF_WHEEL = 0x0800;
        private const uint MOUSEEVENTF_VIRTUALDESK = 0x4000;
        private const uint MOUSEEVENTF_ABSOLUTE = 0x8000;
        private const int SW_RESTORE = 9;
        private const uint GA_ROOT = 2;
        private const uint GA_ROOTOWNER = 3;
        private const long ActionDeadlineMs = 22000;
        private const int MaxDrawSubSteps = 600;
        private const int MaxTextSubSteps = 2200;

        private static readonly string[] SensitiveKeywords = new string[]
        {
            "wallet", "crypto", "exchange", "seed phrase", "recovery phrase",
            "password manager", "1password", "bitwarden", "keepass", "credential", "password", "sign in",
            "login", "unlock", "2fa", "authenticator", "banking",
            "bank", "windows security", "user account control", "terminal", "powershell",
            "command prompt", "cmd.exe", "task manager", "visual studio code", "vscode"
        };

        private static readonly HashSet<string> SensitiveProcesses = BuildSensitiveProcesses();

        private static readonly Dictionary<string, string> OpenAppMap = BuildOpenAppMap();
        private static readonly Dictionary<string, string> CloseAppMap = BuildCloseAppMap();
        private static readonly Dictionary<string, byte[]> HotkeyMap = BuildHotkeyMap();

        private static HashSet<string> BuildSensitiveProcesses()
        {
            HashSet<string> s = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            s.Add("powershell");
            s.Add("pwsh");
            s.Add("cmd");
            s.Add("windowsterminal");
            s.Add("wt");
            s.Add("code");
            s.Add("taskmgr");
            s.Add("consent");
            s.Add("credentialuibroker");
            s.Add("1password");
            s.Add("bitwarden");
            s.Add("keepass");
            s.Add("keepassxc");
            s.Add("ledger live");
            s.Add("exodus");
            s.Add("conhost");
            s.Add("openconsole");
            s.Add("wsl");
            s.Add("bash");
            s.Add("mintty");
            s.Add("putty");
            s.Add("mstsc");
            s.Add("regedit");
            s.Add("explorer");
            s.Add("startmenuexperiencehost");
            s.Add("searchhost");
            s.Add("searchapp");
            s.Add("shellexperiencehost");
            s.Add("mmc");
            s.Add("msiexec");
            s.Add("runonce");
            s.Add("control");
            s.Add("powershell_ise");
            s.Add("cscript");
            s.Add("wscript");
            s.Add("mshta");
            s.Add("ssh");
            s.Add("cursor");
            return s;
        }

        private static Dictionary<string, string> BuildOpenAppMap()
        {
            Dictionary<string, string> m = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            m["paint"] = "mspaint.exe";
            m["mspaint"] = "mspaint.exe";
            m["notepad"] = "notepad.exe";
            m["calc"] = "calc.exe";
            m["calculator"] = "calc.exe";
            m["chrome"] = "chrome.exe";
            m["brave"] = "brave.exe";
            m["edge"] = "msedge.exe";
            m["spotify"] = "spotify:";
            m["discord"] = "discord:";
            m["steam"] = "steam://open/main";
            m["snip"] = "ms-screenclip:";
            m["snippingtool"] = "ms-screenclip:";
            m["settings"] = "ms-settings:";
            m["store"] = "ms-windows-store:";
            m["microsoftstore"] = "ms-windows-store:";
            m["word"] = "winword.exe";
            m["excel"] = "excel.exe";
            return m;
        }

        private static Dictionary<string, string> BuildCloseAppMap()
        {
            Dictionary<string, string> m = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            m["paint"] = "mspaint";
            m["mspaint"] = "mspaint";
            m["notepad"] = "notepad";
            m["calc"] = "CalculatorApp";
            m["calculator"] = "CalculatorApp";
            m["spotify"] = "Spotify";
            m["chrome"] = "chrome";
            m["brave"] = "brave";
            m["edge"] = "msedge";
            m["discord"] = "Discord";
            m["steam"] = "steam";
            m["settings"] = "SystemSettings";
            m["store"] = "WinStore.App";
            m["microsoftstore"] = "WinStore.App";
            m["snip"] = "SnippingTool";
            m["snippingtool"] = "SnippingTool";
            m["word"] = "WINWORD";
            m["excel"] = "EXCEL";
            return m;
        }

        private static Dictionary<string, byte[]> BuildHotkeyMap()
        {
            Dictionary<string, byte[]> m = new Dictionary<string, byte[]>(StringComparer.OrdinalIgnoreCase);
            m["enter"] = new byte[] { 0x0D };
            m["escape"] = new byte[] { 0x1B };
            m["tab"] = new byte[] { 0x09 };
            m["backspace"] = new byte[] { 0x08 };
            m["delete"] = new byte[] { 0x2E };
            m["del"] = new byte[] { 0x2E };
            m["space"] = new byte[] { 0x20 };
            m["up"] = new byte[] { 0x26 };
            m["down"] = new byte[] { 0x28 };
            m["left"] = new byte[] { 0x25 };
            m["right"] = new byte[] { 0x27 };
            m["home"] = new byte[] { 0x24 };
            m["end"] = new byte[] { 0x23 };
            m["pageup"] = new byte[] { 0x21 };
            m["pagedown"] = new byte[] { 0x22 };
            m["f5"] = new byte[] { 0x74 };
            m["f11"] = new byte[] { 0x7A };
            m["ctrl+c"] = new byte[] { 0x11, 0x43 };
            m["ctrl+v"] = new byte[] { 0x11, 0x56 };
            m["ctrl+x"] = new byte[] { 0x11, 0x58 };
            m["ctrl+z"] = new byte[] { 0x11, 0x5A };
            m["ctrl+y"] = new byte[] { 0x11, 0x59 };
            m["ctrl+a"] = new byte[] { 0x11, 0x41 };
            m["ctrl+n"] = new byte[] { 0x11, 0x4E };
            m["ctrl+s"] = new byte[] { 0x11, 0x53 };
            m["ctrl+l"] = new byte[] { 0x11, 0x4C };
            m["ctrl+t"] = new byte[] { 0x11, 0x54 };
            m["ctrl+w"] = new byte[] { 0x11, 0x57 };
            m["ctrl+f"] = new byte[] { 0x11, 0x46 };
            m["alt+tab"] = new byte[] { 0x12, 0x09 };
            m["alt+left"] = new byte[] { 0x12, 0x25 };
            m["alt+right"] = new byte[] { 0x12, 0x27 };
            m["win+d"] = new byte[] { 0x5B, 0x44 };
            m["win+up"] = new byte[] { 0x5B, 0x26 };
            m["win+down"] = new byte[] { 0x5B, 0x28 };
            m["win+left"] = new byte[] { 0x5B, 0x25 };
            m["win+right"] = new byte[] { 0x5B, 0x27 };
            return m;
        }

        private static void EnableDpiAwareness()
        {
            try
            {
                SetProcessDpiAwarenessContext(new IntPtr(-4));
                return;
            }
            catch
            {
                // Fall through to legacy API.
            }

            try
            {
                SetProcessDPIAware();
            }
            catch
            {
                // Best effort only.
            }
        }

        private static readonly object _logLock = new object();
        private static string _logPath = "";

        public static int Run(string token, int port, string logPath)
        {
            _token = token;
            _port = port;
            _logPath = string.IsNullOrEmpty(logPath)
                ? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".livetalk", "agent.log")
                : logPath;

            EnableDpiAwareness();

            bool createdNew = false;
            Mutex mutex = null;
            try
            {
                mutex = new Mutex(true, MutexName, out createdNew);
            }
            catch (Exception ex)
            {
                Log("ERROR mutex creation failed: " + ex.Message);
                return 1;
            }

            if (!createdNew)
            {
                Log("Already running");
                try { mutex.Dispose(); } catch { }
                return 0;
            }

            try
            {
                _listener = new HttpListener();
                _listener.Prefixes.Add("http://127.0.0.1:" + _port.ToString() + "/");
                _listener.Start();
                Log("Listening on http://127.0.0.1:" + _port.ToString() + "/ session=" + GetSessionId().ToString());

                while (_listener.IsListening)
                {
                    HttpListenerContext ctx = null;
                    try
                    {
                        ctx = _listener.GetContext();
                    }
                    catch (HttpListenerException)
                    {
                        break;
                    }
                    catch (ObjectDisposedException)
                    {
                        break;
                    }
                    catch (Exception ex)
                    {
                        Log("ERROR accept loop: " + ex.Message);
                        continue;
                    }

                    if (ctx == null)
                    {
                        continue;
                    }

                    ThreadPool.QueueUserWorkItem(delegate(object state)
                    {
                        HandleContext((HttpListenerContext)state);
                    }, ctx);
                }
            }
            catch (Exception ex)
            {
                Log("ERROR listener: " + ex.Message);
                return 1;
            }
            finally
            {
                try
                {
                    if (_listener != null)
                    {
                        if (_listener.IsListening)
                        {
                            _listener.Stop();
                        }
                        _listener.Close();
                    }
                }
                catch { }

                try { mutex.ReleaseMutex(); } catch { }
                try { mutex.Dispose(); } catch { }
            }

            return 0;
        }

        private static void Log(string message)
        {
            try
            {
                string logPath = string.IsNullOrEmpty(_logPath)
                    ? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".livetalk", "agent.log")
                    : _logPath;
                string dir = Path.GetDirectoryName(logPath);
                if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir))
                {
                    Directory.CreateDirectory(dir);
                }
                string line = DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss.fff") + " " + message + Environment.NewLine;
                lock (_logLock)
                {
                    File.AppendAllText(logPath, line, Encoding.UTF8);
                }
            }
            catch
            {
                // Ignore logging failures.
            }
        }

        private static int GetSessionId()
        {
            try
            {
                using (Process self = Process.GetCurrentProcess())
                {
                    return self.SessionId;
                }
            }
            catch
            {
                return -1;
            }
        }

        private static bool CheckAuth(HttpListenerRequest req, string expectedBearer)
        {
            if (req == null || string.IsNullOrEmpty(expectedBearer))
            {
                return false;
            }

            string header = req.Headers["Authorization"];
            if (header == null)
            {
                return false;
            }

            byte[] a = Encoding.UTF8.GetBytes(header);
            byte[] b = Encoding.UTF8.GetBytes(expectedBearer);

            int diff = a.Length ^ b.Length;
            int len = a.Length < b.Length ? a.Length : b.Length;
            for (int i = 0; i < len; i++)
            {
                diff |= a[i] ^ b[i];
            }
            return diff == 0;
        }

        private static void HandleContext(HttpListenerContext ctx)
        {
            HttpListenerRequest req = ctx.Request;
            HttpListenerResponse resp = ctx.Response;

            try
            {
                string expected = "Bearer " + _token;
                if (!CheckAuth(req, expected))
                {
                    WriteJson(resp, 401, "{\"ok\":false,\"error\":\"unauthorized\"}");
                    return;
                }

                string path = req.Url.AbsolutePath;
                if (path == null)
                {
                    path = "/";
                }

                if (string.Equals(path, "/health", StringComparison.OrdinalIgnoreCase))
                {
                    HandleHealth(resp);
                    return;
                }

                if (string.Equals(path, "/frame", StringComparison.OrdinalIgnoreCase))
                {
                    HandleFrame(req, resp);
                    return;
                }

                if (string.Equals(path, "/mjpeg", StringComparison.OrdinalIgnoreCase))
                {
                    HandleMjpeg(req, resp);
                    return;
                }

                if (string.Equals(path, "/action", StringComparison.OrdinalIgnoreCase))
                {
                    HandleAction(req, resp);
                    return;
                }

                WriteJson(resp, 404, "{\"ok\":false,\"error\":\"not found\"}");
            }
            catch (HttpListenerException)
            {
                SafeClose(resp);
            }
            catch (IOException)
            {
                SafeClose(resp);
            }
            catch (ObjectDisposedException)
            {
                SafeClose(resp);
            }
            catch (Exception ex)
            {
                Log("ERROR handler: " + ex.Message);
                try
                {
                    WriteJson(resp, 503, "{\"ok\":false,\"error\":\"capture failed\"}");
                }
                catch
                {
                    SafeClose(resp);
                }
            }
        }

        private static void SafeClose(HttpListenerResponse resp)
        {
            try
            {
                if (resp != null)
                {
                    resp.Close();
                }
            }
            catch { }
        }

        private static void WriteJson(HttpListenerResponse resp, int status, string json)
        {
            byte[] bytes = Encoding.UTF8.GetBytes(json);
            resp.StatusCode = status;
            resp.ContentType = "application/json";
            resp.Headers["Cache-Control"] = "no-store";
            resp.ContentLength64 = bytes.Length;
            using (Stream s = resp.OutputStream)
            {
                s.Write(bytes, 0, bytes.Length);
                s.Flush();
            }
            SafeClose(resp);
        }

        private static string JsonEscape(string s)
        {
            if (s == null)
            {
                return "";
            }
            StringBuilder sb = new StringBuilder(s.Length + 8);
            for (int i = 0; i < s.Length; i++)
            {
                char c = s[i];
                if (c == '\\')
                {
                    sb.Append("\\\\");
                }
                else if (c == '"')
                {
                    sb.Append("\\\"");
                }
                else if (c == '\r')
                {
                    sb.Append("\\r");
                }
                else if (c == '\n')
                {
                    sb.Append("\\n");
                }
                else if (c == '\t')
                {
                    sb.Append("\\t");
                }
                else if (c < 32)
                {
                    sb.Append("\\u");
                    sb.Append(((int)c).ToString("x4"));
                }
                else
                {
                    sb.Append(c);
                }
            }
            return sb.ToString();
        }

        private static void HandleHealth(HttpListenerResponse resp)
        {
            Screen[] screens = Screen.AllScreens;
            StringBuilder sb = new StringBuilder();
            sb.Append("{\"ok\":true,\"session_id\":");
            sb.Append(GetSessionId().ToString());
            sb.Append(",\"monitors\":[");

            for (int i = 0; i < screens.Length; i++)
            {
                Screen sc = screens[i];
                if (i > 0)
                {
                    sb.Append(",");
                }
                sb.Append("{\"index\":");
                sb.Append(i.ToString());
                sb.Append(",\"name\":\"");
                sb.Append(JsonEscape(sc.DeviceName));
                sb.Append("\",\"primary\":");
                sb.Append(sc.Primary ? "true" : "false");
                sb.Append(",\"x\":");
                sb.Append(sc.Bounds.X.ToString());
                sb.Append(",\"y\":");
                sb.Append(sc.Bounds.Y.ToString());
                sb.Append(",\"w\":");
                sb.Append(sc.Bounds.Width.ToString());
                sb.Append(",\"h\":");
                sb.Append(sc.Bounds.Height.ToString());
                sb.Append("}");
            }

            sb.Append("]}");
            WriteJson(resp, 200, sb.ToString());
        }

        private static int Clamp(int value, int min, int max)
        {
            if (value < min)
            {
                return min;
            }
            if (value > max)
            {
                return max;
            }
            return value;
        }

        private static int QueryInt(HttpListenerRequest req, string name, int defaultValue, int min, int max)
        {
            string raw = req.QueryString[name];
            if (string.IsNullOrEmpty(raw))
            {
                return Clamp(defaultValue, min, max);
            }
            int parsed;
            if (!int.TryParse(raw, out parsed))
            {
                return Clamp(defaultValue, min, max);
            }
            return Clamp(parsed, min, max);
        }

        private static ImageCodecInfo GetJpegCodec()
        {
            ImageCodecInfo[] codecs = ImageCodecInfo.GetImageEncoders();
            for (int i = 0; i < codecs.Length; i++)
            {
                if (string.Equals(codecs[i].MimeType, "image/jpeg", StringComparison.OrdinalIgnoreCase))
                {
                    return codecs[i];
                }
            }
            return null;
        }

        private static byte[] CaptureJpeg(int monitorIdx, int maxW, int quality)
        {
            return CaptureJpeg(monitorIdx, maxW, quality, false);
        }

        private static void DrawCoordinateGrid(Graphics g, int w, int h)
        {
            try
            {
                using (Pen majorPen = new Pen(Color.FromArgb(115, 0, 220, 255), 1.0f))
                using (Pen minorPen = new Pen(Color.FromArgb(45, 255, 210, 80), 1.0f))
                using (Font font = new Font("Consolas", 11.0f, FontStyle.Bold, GraphicsUnit.Pixel))
                using (Brush bgBrush = new SolidBrush(Color.FromArgb(185, 8, 12, 20)))
                using (Brush fgBrush = new SolidBrush(Color.FromArgb(245, 255, 224, 96)))
                {
                    for (int i = 1; i < 20; i++)
                    {
                        float frac = (float)i / 20.0f;
                        int x = (int)Math.Round(frac * w);
                        int y = (int)Math.Round(frac * h);
                        Pen p = (i % 2 == 0) ? majorPen : minorPen;
                        g.DrawLine(p, x, 0, x, h);
                        g.DrawLine(p, 0, y, w, y);
                        if (i % 2 == 0)
                        {
                            string lbl = (frac).ToString("0.0", System.Globalization.CultureInfo.InvariantCulture);
                            g.FillRectangle(bgBrush, x - 11, 2, 24, 14);
                            g.DrawString(lbl, font, fgBrush, x - 10, 3);
                            g.FillRectangle(bgBrush, 2, y - 7, 24, 14);
                            g.DrawString(lbl, font, fgBrush, 3, y - 6);
                        }
                    }
                }
            }
            catch { }
        }

        private static byte[] CaptureJpeg(int monitorIdx, int maxW, int quality, bool drawGrid)
        {
            Screen[] screens = Screen.AllScreens;
            if (screens == null || screens.Length == 0)
            {
                throw new InvalidOperationException("No screens available");
            }

            int idx = Clamp(monitorIdx, 0, screens.Length - 1);
            Rectangle bounds = screens[idx].Bounds;

            if (bounds.Width <= 0 || bounds.Height <= 0)
            {
                throw new InvalidOperationException("Invalid screen bounds");
            }

            int q = Clamp(quality, 1, 100);
            int targetW = maxW;
            if (targetW < 1)
            {
                targetW = bounds.Width;
            }

            using (Bitmap full = new Bitmap(bounds.Width, bounds.Height, PixelFormat.Format24bppRgb))
            {
                using (Graphics g = Graphics.FromImage(full))
                {
                    g.CopyFromScreen(bounds.X, bounds.Y, 0, 0, bounds.Size, CopyPixelOperation.SourceCopy);
                }

                Bitmap toEncode = null;
                try
                {
                    if (bounds.Width > targetW)
                    {
                        int dstW = targetW;
                        int dstH = Math.Max(1, (int)Math.Round(bounds.Height * (double)targetW / bounds.Width));
                        toEncode = new Bitmap(dstW, dstH, PixelFormat.Format24bppRgb);
                        using (Graphics rg = Graphics.FromImage(toEncode))
                        {
                            rg.InterpolationMode = InterpolationMode.HighQualityBicubic;
                            rg.PixelOffsetMode = PixelOffsetMode.HighQuality;
                            rg.DrawImage(full, new Rectangle(0, 0, dstW, dstH));
                        }
                    }
                    else
                    {
                        toEncode = new Bitmap(full);
                    }

                    if (drawGrid)
                    {
                        using (Graphics gg = Graphics.FromImage(toEncode))
                        {
                            DrawCoordinateGrid(gg, toEncode.Width, toEncode.Height);
                        }
                    }

                    ImageCodecInfo codec = GetJpegCodec();
                    if (codec == null)
                    {
                        throw new InvalidOperationException("JPEG codec not found");
                    }

                    using (MemoryStream ms = new MemoryStream())
                    {
                        using (EncoderParameters ep = new EncoderParameters(1))
                        {
                            using (EncoderParameter p = new EncoderParameter(System.Drawing.Imaging.Encoder.Quality, (long)q))
                            {
                                ep.Param[0] = p;
                                toEncode.Save(ms, codec, ep);
                            }
                        }
                        return ms.ToArray();
                    }
                }
                finally
                {
                    if (toEncode != null)
                    {
                        toEncode.Dispose();
                    }
                }
            }
        }

        private static void HandleFrame(HttpListenerRequest req, HttpListenerResponse resp)
        {
            int monitor = QueryInt(req, "monitor", 0, 0, 8);
            int maxW = QueryInt(req, "max_w", 1280, 320, 2560);
            int q = QueryInt(req, "q", 68, 35, 92);
            bool grid = QueryInt(req, "grid", 0, 0, 1) == 1;

            byte[] jpeg = CaptureJpeg(monitor, maxW, q, grid);

            resp.StatusCode = 200;
            resp.ContentType = "image/jpeg";
            resp.Headers["Cache-Control"] = "no-store";
            resp.ContentLength64 = jpeg.Length;

            using (Stream s = resp.OutputStream)
            {
                s.Write(jpeg, 0, jpeg.Length);
                s.Flush();
            }
            SafeClose(resp);
        }

        private static void HandleMjpeg(HttpListenerRequest req, HttpListenerResponse resp)
        {
            int monitor = QueryInt(req, "monitor", 0, 0, 8);
            int fps = QueryInt(req, "fps", 3, 1, 5);
            int maxW = QueryInt(req, "max_w", 1024, 320, 1920);
            int q = QueryInt(req, "q", 62, 35, 88);

            int active = Interlocked.Increment(ref _activeStreams);
            if (active > 8)
            {
                Interlocked.Decrement(ref _activeStreams);
                WriteJson(resp, 503, "{\"ok\":false,\"error\":\"too many streams\"}");
                return;
            }

            try
            {
                resp.StatusCode = 200;
                resp.ContentType = "multipart/x-mixed-replace; boundary=frame";
                resp.Headers["Cache-Control"] = "no-store, no-cache";
                resp.SendChunked = true;

                int interval = 1000 / fps;
                Stream output = resp.OutputStream;

                while (_listener != null && _listener.IsListening)
                {
                    System.Diagnostics.Stopwatch sw = System.Diagnostics.Stopwatch.StartNew();

                    byte[] jpeg = CaptureJpeg(monitor, maxW, q);

                    string header = "--frame\r\nContent-Type: image/jpeg\r\nContent-Length: " + jpeg.Length.ToString() + "\r\n\r\n";
                    byte[] headerBytes = Encoding.ASCII.GetBytes(header);
                    byte[] crlf = Encoding.ASCII.GetBytes("\r\n");

                    output.Write(headerBytes, 0, headerBytes.Length);
                    output.Write(jpeg, 0, jpeg.Length);
                    output.Write(crlf, 0, crlf.Length);
                    output.Flush();

                    int elapsed = (int)sw.ElapsedMilliseconds;
                    int sleep = Math.Max(20, interval - elapsed);
                    Thread.Sleep(sleep);
                }
            }
            catch (HttpListenerException)
            {
                // Client disconnected.
            }
            catch (IOException)
            {
                // Client disconnected.
            }
            catch (ObjectDisposedException)
            {
                // Listener or response disposed.
            }
            catch (Exception ex)
            {
                Log("ERROR mjpeg: " + ex.Message);
            }
            finally
            {
                Interlocked.Decrement(ref _activeStreams);
                SafeClose(resp);
            }
        }

        private static bool IsSensitiveTitle(string title)
        {
            if (string.IsNullOrEmpty(title))
            {
                return false;
            }
            string lower = title.ToLowerInvariant();
            for (int i = 0; i < SensitiveKeywords.Length; i++)
            {
                if (lower.IndexOf(SensitiveKeywords[i], StringComparison.Ordinal) >= 0)
                {
                    return true;
                }
            }
            return false;
        }

        private static bool IsSensitiveProcess(IntPtr hWnd)
        {
            try
            {
                if (hWnd == IntPtr.Zero)
                {
                    return false;
                }
                uint pid = 0;
                GetWindowThreadProcessId(hWnd, out pid);
                if (pid == 0)
                {
                    return false;
                }
                using (Process p = Process.GetProcessById((int)pid))
                {
                    string name = p.ProcessName;
                    if (string.IsNullOrEmpty(name))
                    {
                        return false;
                    }
                    return SensitiveProcesses.Contains(name.ToLowerInvariant());
                }
            }
            catch (System.ComponentModel.Win32Exception)
            {
                // Access denied on protected/elevated process (UAC/Security/admin shell) -> fail CLOSED.
                return true;
            }
            catch (UnauthorizedAccessException)
            {
                return true;
            }
            catch
            {
                return false;
            }
        }

        private static string GetWindowClass(IntPtr hWnd)
        {
            try
            {
                if (hWnd == IntPtr.Zero)
                {
                    return "";
                }
                StringBuilder sb = new StringBuilder(128);
                int len = GetClassName(hWnd, sb, sb.Capacity);
                if (len <= 0)
                {
                    return "";
                }
                return sb.ToString();
            }
            catch
            {
                return "";
            }
        }

        private static bool IsDesktopHostWindow(IntPtr hWnd)
        {
            try
            {
                if (hWnd == IntPtr.Zero)
                {
                    return false;
                }
                uint pid = 0;
                GetWindowThreadProcessId(hWnd, out pid);
                if (pid == 0)
                {
                    return false;
                }
                using (Process p = Process.GetProcessById((int)pid))
                {
                    if (!string.Equals(p.ProcessName, "explorer", StringComparison.OrdinalIgnoreCase))
                    {
                        return false;
                    }
                }
                string cls = GetWindowClass(hWnd);
                if (string.Equals(cls, "Progman", StringComparison.OrdinalIgnoreCase) ||
                    string.Equals(cls, "WorkerW", StringComparison.OrdinalIgnoreCase))
                {
                    return true;
                }
                IntPtr root = GetAncestor(hWnd, GA_ROOT);
                if (root != IntPtr.Zero && root != hWnd)
                {
                    string rcls = GetWindowClass(root);
                    if (string.Equals(rcls, "Progman", StringComparison.OrdinalIgnoreCase) ||
                        string.Equals(rcls, "WorkerW", StringComparison.OrdinalIgnoreCase))
                    {
                        return true;
                    }
                }
                return false;
            }
            catch
            {
                return false;
            }
        }

        private static bool IsSensitiveWindow(IntPtr hWnd)
        {
            if (hWnd == IntPtr.Zero)
            {
                return false;
            }
            if (IsSensitiveTitle(GetWindowTitle(hWnd)) || IsSensitiveProcess(hWnd))
            {
                return true;
            }
            IntPtr root = GetAncestor(hWnd, GA_ROOT);
            if (root != IntPtr.Zero && root != hWnd)
            {
                if (IsSensitiveTitle(GetWindowTitle(root)) || IsSensitiveProcess(root))
                {
                    return true;
                }
            }
            IntPtr rootOwner = GetAncestor(hWnd, GA_ROOTOWNER);
            if (rootOwner != IntPtr.Zero && rootOwner != hWnd && rootOwner != root)
            {
                if (IsSensitiveTitle(GetWindowTitle(rootOwner)) || IsSensitiveProcess(rootOwner))
                {
                    return true;
                }
            }
            return false;
        }

        private static bool IsSensitiveForegroundForPointer(IntPtr hWnd)
        {
            if (hWnd == IntPtr.Zero || IsDesktopHostWindow(hWnd))
            {
                return false;
            }
            return IsSensitiveWindow(hWnd);
        }

        private static bool IsSensitiveAtPoint(int px, int py)
        {
            IntPtr raw = WindowFromPoint(new POINT { X = px, Y = py });
            if (raw == IntPtr.Zero)
            {
                return false;
            }
            return IsSensitiveWindow(raw);
        }

        private static string SanitizeTitle(string title)
        {
            if (string.IsNullOrEmpty(title))
            {
                return "";
            }
            StringBuilder sb = new StringBuilder(title.Length);
            for (int i = 0; i < title.Length; i++)
            {
                char c = title[i];
                if (c == '\r' || c == '\n' || c == '\t' || char.IsControl(c))
                {
                    continue;
                }
                sb.Append(c);
                if (sb.Length >= 80)
                {
                    break;
                }
            }
            return sb.ToString();
        }

        private static string GetWindowTitle(IntPtr hWnd)
        {
            try
            {
                int len = GetWindowTextLength(hWnd);
                if (len <= 0)
                {
                    return "";
                }
                StringBuilder sb = new StringBuilder(len + 1);
                GetWindowText(hWnd, sb, sb.Capacity);
                return sb.ToString();
            }
            catch
            {
                return "";
            }
        }

        private static string GetActiveWindowTitle()
        {
            try
            {
                IntPtr h = GetForegroundWindow();
                if (h == IntPtr.Zero)
                {
                    return "";
                }
                return SanitizeTitle(GetWindowTitle(h));
            }
            catch
            {
                return "";
            }
        }

        private static List<string> ListVisibleWindowTitles(int maxCount)
        {
            List<string> titles = new List<string>();
            try
            {
                EnumWindows(delegate(IntPtr hWnd, IntPtr lParam)
                {
                    if (titles.Count >= maxCount)
                    {
                        return false;
                    }
                    if (!IsWindowVisible(hWnd))
                    {
                        return true;
                    }
                    string t = SanitizeTitle(GetWindowTitle(hWnd));
                    if (!string.IsNullOrEmpty(t))
                    {
                        titles.Add(t);
                    }
                    return true;
                }, IntPtr.Zero);
            }
            catch
            {
                // Best effort.
            }
            return titles;
        }

        private static IntPtr FindWindowByTitle(string target)
        {
            IntPtr found = IntPtr.Zero;
            if (string.IsNullOrEmpty(target))
            {
                return found;
            }
            string needle = target.ToLowerInvariant();
            try
            {
                EnumWindows(delegate(IntPtr hWnd, IntPtr lParam)
                {
                    if (!IsWindowVisible(hWnd))
                    {
                        return true;
                    }
                    string t = GetWindowTitle(hWnd);
                    if (!string.IsNullOrEmpty(t) && t.ToLowerInvariant().IndexOf(needle, StringComparison.Ordinal) >= 0)
                    {
                        found = hWnd;
                        return false;
                    }
                    return true;
                }, IntPtr.Zero);
            }
            catch
            {
                // Best effort.
            }
            return found;
        }

        private static Dictionary<string, object> ReadJsonBody(HttpListenerRequest req, out int errorStatus, out string errorMessage)
        {
            errorStatus = 0;
            errorMessage = null;
            const int MaxBytes = 16384;
            byte[] buffer = new byte[MaxBytes + 1];
            int total = 0;
            Stream input = req.InputStream;
            while (total < MaxBytes + 1)
            {
                int read = input.Read(buffer, total, (MaxBytes + 1) - total);
                if (read <= 0)
                {
                    break;
                }
                total += read;
            }
            if (total > MaxBytes)
            {
                errorStatus = 413;
                errorMessage = "Request body too large";
                return null;
            }
            if (total <= 0)
            {
                return new Dictionary<string, object>();
            }
            string body = Encoding.UTF8.GetString(buffer, 0, total);
            if (string.IsNullOrEmpty(body))
            {
                return new Dictionary<string, object>();
            }
            JavaScriptSerializer ser = new JavaScriptSerializer();
            ser.MaxJsonLength = MaxBytes * 4;
            object parsed;
            try
            {
                parsed = ser.DeserializeObject(body);
            }
            catch
            {
                errorStatus = 400;
                errorMessage = "Invalid JSON body";
                return null;
            }
            Dictionary<string, object> dict = parsed as Dictionary<string, object>;
            if (dict == null)
            {
                return new Dictionary<string, object>();
            }
            return dict;
        }

        private static string GetString(Dictionary<string, object> d, string key)
        {
            if (d == null || !d.ContainsKey(key))
            {
                return null;
            }
            object v = d[key];
            if (v == null)
            {
                return null;
            }
            return v.ToString();
        }

        private static bool TryGetDouble(Dictionary<string, object> d, string key, out double value)
        {
            value = 0.0;
            if (d == null || !d.ContainsKey(key))
            {
                return false;
            }
            object v = d[key];
            if (v == null || v is bool)
            {
                return false;
            }
            try
            {
                value = Convert.ToDouble(v, System.Globalization.CultureInfo.InvariantCulture);
                return true;
            }
            catch
            {
                return false;
            }
        }

        private static bool TryGetInt(Dictionary<string, object> d, string key, out int value)
        {
            value = 0;
            if (d == null || !d.ContainsKey(key))
            {
                return false;
            }
            object v = d[key];
            if (v == null || v is bool)
            {
                return false;
            }
            try
            {
                value = Convert.ToInt32(v, System.Globalization.CultureInfo.InvariantCulture);
                return true;
            }
            catch
            {
                return false;
            }
        }

        private static bool TryGetBool(Dictionary<string, object> d, string key, out bool value)
        {
            value = false;
            if (d == null || !d.ContainsKey(key))
            {
                return false;
            }
            object v = d[key];
            if (v is bool)
            {
                value = (bool)v;
                return true;
            }
            return false;
        }

        private static bool IsPrivateOrLoopbackHost(string host)
        {
            if (string.IsNullOrEmpty(host))
            {
                return true;
            }
            string h = host.Trim();
            if (h.StartsWith("[") && h.EndsWith("]") && h.Length > 2)
            {
                h = h.Substring(1, h.Length - 2);
            }
            h = h.TrimEnd('.').ToLowerInvariant();
            if (string.IsNullOrEmpty(h))
            {
                return true;
            }
            if (h == "localhost" || h.EndsWith(".localhost") || h.EndsWith(".local") ||
                h.EndsWith(".internal") || h.EndsWith(".arpa"))
            {
                return true;
            }
            IPAddress ip;
            if (IPAddress.TryParse(h, out ip))
            {
                return IsPrivateOrLoopbackAddress(ip);
            }
            if (h.IndexOf('.') < 0)
            {
                // Single-label internal/intranet hostnames fail closed.
                return true;
            }
            try
            {
                IPAddress[] resolved = Dns.GetHostAddresses(h);
                if (resolved == null || resolved.Length == 0)
                {
                    return true;
                }
                for (int i = 0; i < resolved.Length; i++)
                {
                    if (IsPrivateOrLoopbackAddress(resolved[i]))
                    {
                        return true;
                    }
                }
                return false;
            }
            catch
            {
                // Fail CLOSED on DNS resolution failures.
                return true;
            }
        }

        private static bool IsPrivateOrLoopbackAddress(IPAddress ip)
        {
            if (ip == null)
            {
                return true;
            }
            if (ip.AddressFamily == System.Net.Sockets.AddressFamily.InterNetwork)
            {
                byte[] b = ip.GetAddressBytes();
                if (b.Length != 4)
                {
                    return true;
                }
                if (b[0] == 127) { return true; }
                if (b[0] == 10) { return true; }
                if (b[0] == 100 && (b[1] & 0xC0) == 64) { return true; }
                if (b[0] == 172 && b[1] >= 16 && b[1] <= 31) { return true; }
                if (b[0] == 192 && b[1] == 168) { return true; }
                if (b[0] == 169 && b[1] == 254) { return true; }
                if (b[0] == 0) { return true; }
                if (b[0] >= 224) { return true; }
                return false;
            }
            if (ip.AddressFamily == System.Net.Sockets.AddressFamily.InterNetworkV6)
            {
                if (ip.IsIPv4MappedToIPv6)
                {
                    return IsPrivateOrLoopbackAddress(ip.MapToIPv4());
                }
                if (ip.IsIPv6LinkLocal || ip.IsIPv6SiteLocal || ip.IsIPv6Multicast)
                {
                    return true;
                }
                if (IPAddress.IPv6Loopback.Equals(ip) || IPAddress.IPv6Any.Equals(ip))
                {
                    return true;
                }
                byte[] b = ip.GetAddressBytes();
                if (b.Length != 16)
                {
                    return true;
                }
                // Unique local fc00::/7
                if ((b[0] & 0xFE) == 0xFC)
                {
                    return true;
                }
                // Link-local fe80::/10
                if (b[0] == 0xFE && (b[1] & 0xC0) == 0x80)
                {
                    return true;
                }
                // IPv4-compatible IPv6 ::/96 (covers ::127.0.0.1, ::1, ::)
                bool first12Zero = true;
                for (int i = 0; i < 12; i++)
                {
                    if (b[i] != 0)
                    {
                        first12Zero = false;
                        break;
                    }
                }
                if (first12Zero)
                {
                    return true;
                }
                // NAT64 well-known 64:ff9b::/96 and local-use 64:ff9b:1::/48
                if (b[0] == 0x00 && b[1] == 0x64 && b[2] == 0xFF && b[3] == 0x9B)
                {
                    return true;
                }
                // 6to4 2002::/16
                if (b[0] == 0x20 && b[1] == 0x02)
                {
                    return true;
                }
                // Teredo 2001:0000::/32
                if (b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x00 && b[3] == 0x00)
                {
                    return true;
                }
                // Discard-only 100::/64
                if (b[0] == 0x01 && b[1] == 0x00 && b[2] == 0x00 && b[3] == 0x00 &&
                    b[4] == 0x00 && b[5] == 0x00 && b[6] == 0x00 && b[7] == 0x00)
                {
                    return true;
                }
                return false;
            }
            return true;
        }

        private static uint SendMouseAbs(int px, int py, uint extraFlags)
        {
            Rectangle vs = SystemInformation.VirtualScreen;
            int vw = Math.Max(1, vs.Width - 1);
            int vh = Math.Max(1, vs.Height - 1);
            int ax = (int)Math.Round(((double)(px - vs.Left) * 65535.0) / (double)vw);
            int ay = (int)Math.Round(((double)(py - vs.Top) * 65535.0) / (double)vh);
            ax = Clamp(ax, 0, 65535);
            ay = Clamp(ay, 0, 65535);
            INPUT[] inp = new INPUT[1];
            inp[0].type = INPUT_MOUSE;
            inp[0].u.mi.dx = ax;
            inp[0].u.mi.dy = ay;
            inp[0].u.mi.dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK | extraFlags;
            return SendInput(1, inp, Marshal.SizeOf(typeof(INPUT)));
        }

        private static bool IsExtendedKey(byte vk)
        {
            if (vk == 0x5B)
            {
                return true;
            }
            if (vk >= 0x21 && vk <= 0x28)
            {
                return true;
            }
            if (vk == 0x2E)
            {
                return true;
            }
            return false;
        }

        private static void HandleAction(HttpListenerRequest req, HttpListenerResponse resp)
        {
            lock (_actionLock)
            {
                HandleActionCore(req, resp);
            }
        }

        private static void HandleActionCore(HttpListenerRequest req, HttpListenerResponse resp)
        {
            string loggedAction = "";
            try
            {
                if (!string.Equals(req.HttpMethod, "POST", StringComparison.OrdinalIgnoreCase))
                {
                    WriteJson(resp, 405, "{\"ok\":false,\"error\":\"method not allowed\"}");
                    return;
                }

                int bodyErrorStatus;
                string bodyErrorMessage;
                Dictionary<string, object> body = ReadJsonBody(req, out bodyErrorStatus, out bodyErrorMessage);
                if (bodyErrorStatus != 0)
                {
                    WriteJson(resp, bodyErrorStatus, "{\"ok\":false,\"error\":\"" + JsonEscape(bodyErrorMessage) + "\"}");
                    return;
                }

                string rawAct = GetString(body, "action");
                if (rawAct != null)
                {
                    loggedAction = rawAct.Trim().ToLowerInvariant();
                }

                Stopwatch actionSw = Stopwatch.StartNew();
                int statusCode = 200;
                string json = ExecuteSingleAction(body, actionSw, ActionDeadlineMs, out statusCode);
                WriteJson(resp, statusCode, json);
            }
            catch (Exception ex)
            {
                Log("ERROR action " + loggedAction + ": " + ex.Message);
                try
                {
                    WriteJson(resp, 500, "{\"ok\":false,\"error\":\"action failed\"}");
                }
                catch
                {
                    SafeClose(resp);
                }
            }
        }

        private static string ExecuteSingleAction(Dictionary<string, object> body, Stopwatch actionSw, long deadlineMs, out int statusCode)
        {
            statusCode = 200;
            if (actionSw.ElapsedMilliseconds >= deadlineMs)
            {
                statusCode = 408;
                return "{\"ok\":false,\"error\":\"Action time or step budget exceeded\"}";
            }
            string action = GetString(body, "action");
            if (action == null)
            {
                action = "";
            }
            action = action.Trim().ToLowerInvariant();

            if (action == "list_windows")
            {
                List<string> titles = ListVisibleWindowTitles(30);
                StringBuilder sb = new StringBuilder();
                sb.Append("{\"ok\":true,\"action\":\"list_windows\",\"active_window\":\"");
                sb.Append(JsonEscape(GetActiveWindowTitle()));
                sb.Append("\",\"windows\":[");
                for (int i = 0; i < titles.Count; i++)
                {
                    if (i > 0)
                    {
                        sb.Append(",");
                    }
                    sb.Append("\"");
                    sb.Append(JsonEscape(titles[i]));
                    sb.Append("\"");
                }
                sb.Append("]}");
                statusCode = 200;
                return sb.ToString();
            }

            if (action == "inspect_ui")
            {
                IntPtr fg = GetForegroundWindow();
                if (fg == IntPtr.Zero)
                {
                    statusCode = 404;
                    return "{\"ok\":false,\"error\":\"no active window\"}";
                }
                if (IsSensitiveWindow(fg))
                {
                    statusCode = 403;
                    return "{\"ok\":false,\"error\":\"Refused on sensitive window\"}";
                }
                int maxControls = 75;
                int tmpMax;
                if (TryGetInt(body, "max_controls", out tmpMax))
                {
                    maxControls = Clamp(tmpMax, 10, 120);
                }
                return InspectForegroundUi(fg, maxControls, actionSw, deadlineMs, out statusCode);
            }

            if (action == "open_app")
            {
                string target = GetString(body, "target");
                if (target == null)
                {
                    target = "";
                }
                target = target.Trim().ToLowerInvariant();
                string cmd;
                if (!OpenAppMap.TryGetValue(target, out cmd))
                {
                    StringBuilder sb = new StringBuilder();
                    sb.Append("{\"ok\":false,\"error\":\"unsupported app\",\"supported\":[");
                    bool first = true;
                    foreach (KeyValuePair<string, string> kv in OpenAppMap)
                    {
                        if (!first)
                        {
                            sb.Append(",");
                        }
                        first = false;
                        sb.Append("\"");
                        sb.Append(JsonEscape(kv.Key));
                        sb.Append("\"");
                    }
                    sb.Append("]}");
                    statusCode = 400;
                    return sb.ToString();
                }
                ProcessStartInfo psi = new ProcessStartInfo(cmd);
                psi.UseShellExecute = true;
                using (Process p = Process.Start(psi))
                {
                }
                int waitMs = 400;
                if (target == "paint" || target == "mspaint")
                {
                    waitMs = 1400;
                }
                int tmpWait;
                if (TryGetInt(body, "wait_ms", out tmpWait) || TryGetInt(body, "ms", out tmpWait))
                {
                    waitMs = Clamp(tmpWait, 200, 3000);
                }
                long remWait = deadlineMs - actionSw.ElapsedMilliseconds;
                if (remWait <= 0)
                {
                    statusCode = 408;
                    return "{\"ok\":false,\"error\":\"Action time or step budget exceeded\"}";
                }
                int actualWait = (waitMs > remWait) ? (int)remWait : waitMs;
                if (actualWait > 0)
                {
                    Thread.Sleep(actualWait);
                }
                IntPtr activeHwnd = GetForegroundWindow();
                if (activeHwnd == IntPtr.Zero || IsDesktopHostWindow(activeHwnd))
                {
                    string hintTitle = target;
                    if (target == "paint" || target == "mspaint") { hintTitle = "Paint"; }
                    else if (target == "notepad") { hintTitle = "Notepad"; }
                    else if (target == "calc" || target == "calculator") { hintTitle = "Calculator"; }
                    IntPtr foundWin = FindWindowByTitle(hintTitle);
                    if (foundWin != IntPtr.Zero && !IsSensitiveWindow(foundWin))
                    {
                        ForceForegroundWindow(foundWin);
                        activeHwnd = GetForegroundWindow();
                    }
                }
                StringBuilder ok = new StringBuilder();
                ok.Append("{\"ok\":true,\"action\":\"open_app\",\"target\":\"");
                ok.Append(JsonEscape(target));
                ok.Append("\",\"detail\":\"Opened ");
                ok.Append(JsonEscape(target));
                ok.Append("\",\"active_window\":\"");
                ok.Append(JsonEscape(GetActiveWindowTitle()));
                ok.Append("\"");
                AppendWindowRectJson(ok, activeHwnd);
                ok.Append("}");
                statusCode = 200;
                return ok.ToString();
            }

            if (action == "open_url")
            {
                string url = GetString(body, "url");
                if (url == null)
                {
                    url = GetString(body, "target");
                }
                if (url == null)
                {
                    url = "";
                }
                url = url.Trim();
                bool valid = false;
                Uri uri = null;
                if (url.Length > 0 && url.Length <= 500)
                {
                    bool hasBad = false;
                    for (int i = 0; i < url.Length; i++)
                    {
                        char c = url[i];
                        if (char.IsWhiteSpace(c) || char.IsControl(c))
                        {
                            hasBad = true;
                            break;
                        }
                    }
                    if (!hasBad)
                    {
                        if (Uri.TryCreate(url, UriKind.Absolute, out uri))
                        {
                            if (string.Equals(uri.Scheme, "http", StringComparison.OrdinalIgnoreCase) ||
                                string.Equals(uri.Scheme, "https", StringComparison.OrdinalIgnoreCase))
                            {
                                valid = true;
                            }
                        }
                    }
                }
                if (!valid || uri == null)
                {
                    statusCode = 400;
                    return "{\"ok\":false,\"error\":\"invalid url\"}";
                }
                if (IsPrivateOrLoopbackHost(uri.Host))
                {
                    statusCode = 400;
                    return "{\"ok\":false,\"error\":\"Private or loopback URLs are not allowed\"}";
                }
                string safeUrl = uri.AbsoluteUri;
                if (safeUrl.IndexOf('"') >= 0)
                {
                    statusCode = 400;
                    return "{\"ok\":false,\"error\":\"invalid url\"}";
                }
                bool launched = false;
                try
                {
                    ProcessStartInfo psi = new ProcessStartInfo(safeUrl);
                    psi.UseShellExecute = true;
                    using (Process p = Process.Start(psi))
                    {
                    }
                    launched = true;
                }
                catch (System.ComponentModel.Win32Exception)
                {
                    string[] browsers = new string[]
                    {
                        "C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe",
                        "C:\\Program Files\\BraveSoftware\\Brave-Browser\\Application\\brave.exe",
                        "C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe",
                        "C:\\Program Files\\Microsoft\\Edge\\Application\\msedge.exe",
                        "msedge.exe",
                        "chrome.exe"
                    };
                    for (int bi = 0; bi < browsers.Length && !launched; bi++)
                    {
                        try
                        {
                            string bpath = browsers[bi];
                            if (bpath.IndexOf('\\') >= 0 && !File.Exists(bpath))
                            {
                                continue;
                            }
                            ProcessStartInfo bpsi = new ProcessStartInfo(bpath, "\"" + safeUrl + "\"");
                            bpsi.UseShellExecute = (bpath.IndexOf('\\') < 0);
                            using (Process bp = Process.Start(bpsi))
                            {
                            }
                            launched = true;
                        }
                        catch
                        {
                            // Try next installed browser.
                        }
                    }
                }
                if (!launched)
                {
                    statusCode = 500;
                    return "{\"ok\":false,\"error\":\"no browser available to open url\"}";
                }
                long remUrl = deadlineMs - actionSw.ElapsedMilliseconds;
                if (remUrl > 0)
                {
                    Thread.Sleep(remUrl > 300 ? 300 : (int)remUrl);
                }
                StringBuilder ok = new StringBuilder();
                ok.Append("{\"ok\":true,\"action\":\"open_url\",\"url\":\"");
                ok.Append(JsonEscape(safeUrl));
                ok.Append("\",\"active_window\":\"");
                ok.Append(JsonEscape(GetActiveWindowTitle()));
                ok.Append("\"}");
                statusCode = 200;
                return ok.ToString();
            }

            if (action == "focus_window")
            {
                string target = GetString(body, "target");
                if (target == null)
                {
                    target = "";
                }
                target = target.Trim();
                if (target.Length == 0)
                {
                    statusCode = 400;
                    return "{\"ok\":false,\"error\":\"missing target\"}";
                }
                IntPtr hWnd = FindWindowByTitle(target);
                if (hWnd == IntPtr.Zero)
                {
                    statusCode = 404;
                    return "{\"ok\":false,\"error\":\"window not found\"}";
                }
                if (IsSensitiveWindow(hWnd))
                {
                    statusCode = 403;
                    return "{\"ok\":false,\"error\":\"Refused on sensitive window\"}";
                }
                bool fgOk = ForceForegroundWindow(hWnd);
                long remFocus = deadlineMs - actionSw.ElapsedMilliseconds;
                if (remFocus > 0)
                {
                    Thread.Sleep(remFocus > 150 ? 150 : (int)remFocus);
                }
                string matched = SanitizeTitle(GetWindowTitle(hWnd));
                StringBuilder ok = new StringBuilder();
                ok.Append("{\"ok\":true,\"action\":\"focus_window\",\"target\":\"");
                ok.Append(JsonEscape(target));
                ok.Append("\",\"matched\":\"");
                ok.Append(JsonEscape(matched));
                ok.Append("\",\"foreground\":");
                ok.Append(fgOk ? "true" : "false");
                ok.Append(",\"active_window\":\"");
                ok.Append(JsonEscape(GetActiveWindowTitle()));
                ok.Append("\"");
                AppendWindowRectJson(ok, hWnd);
                ok.Append("}");
                statusCode = 200;
                return ok.ToString();
            }

            if (action == "click" || action == "double_click" || action == "right_click")
            {
                if (IsSensitiveForegroundForPointer(GetForegroundWindow()))
                {
                    statusCode = 403;
                    return "{\"ok\":false,\"error\":\"Refused on sensitive window\"}";
                }
                double nx;
                double ny;
                if (!TryGetDouble(body, "x", out nx) || !TryGetDouble(body, "y", out ny))
                {
                    statusCode = 400;
                    return "{\"ok\":false,\"error\":\"missing x/y\"}";
                }
                if (double.IsNaN(nx) || double.IsInfinity(nx) || double.IsNaN(ny) || double.IsInfinity(ny))
                {
                    statusCode = 400;
                    return "{\"ok\":false,\"error\":\"x/y out of range\"}";
                }
                if (!(nx >= 0.0 && nx <= 1.0) || !(ny >= 0.0 && ny <= 1.0))
                {
                    statusCode = 400;
                    return "{\"ok\":false,\"error\":\"x/y out of range\"}";
                }
                int monitor = 0;
                int tmpMonitor;
                if (TryGetInt(body, "monitor", out tmpMonitor))
                {
                    monitor = tmpMonitor;
                }
                Screen[] screens = Screen.AllScreens;
                if (screens == null || screens.Length == 0)
                {
                    statusCode = 503;
                    return "{\"ok\":false,\"error\":\"no screens\"}";
                }
                int idx = Clamp(monitor, 0, screens.Length - 1);
                Rectangle bounds = screens[idx].Bounds;
                int px = bounds.X + (int)Math.Round(nx * (bounds.Width - 1));
                int py = bounds.Y + (int)Math.Round(ny * (bounds.Height - 1));
                if (IsSensitiveAtPoint(px, py))
                {
                    statusCode = 403;
                    return "{\"ok\":false,\"error\":\"Refused on sensitive window\"}";
                }
                bool uipiBlocked = false;
                bool leftDown = false;
                bool rightDown = false;
                try
                {
                    if (SendMouseAbs(px, py, 0) == 0)
                    {
                        uipiBlocked = true;
                    }
                    else
                    {
                        Thread.Sleep(25);
                        if (action == "right_click")
                        {
                            if (SendMouseAbs(px, py, MOUSEEVENTF_RIGHTDOWN) == 0)
                            {
                                uipiBlocked = true;
                            }
                            else
                            {
                                rightDown = true;
                                Thread.Sleep(20);
                                SendMouseAbs(px, py, MOUSEEVENTF_RIGHTUP);
                                rightDown = false;
                            }
                        }
                        else if (action == "double_click")
                        {
                            if (SendMouseAbs(px, py, MOUSEEVENTF_LEFTDOWN) == 0)
                            {
                                uipiBlocked = true;
                            }
                            else
                            {
                                leftDown = true;
                                SendMouseAbs(px, py, MOUSEEVENTF_LEFTUP);
                                leftDown = false;
                                Thread.Sleep(40);
                                if (SendMouseAbs(px, py, MOUSEEVENTF_LEFTDOWN) == 0)
                                {
                                    uipiBlocked = true;
                                }
                                else
                                {
                                    leftDown = true;
                                    SendMouseAbs(px, py, MOUSEEVENTF_LEFTUP);
                                    leftDown = false;
                                }
                            }
                        }
                        else
                        {
                            if (SendMouseAbs(px, py, MOUSEEVENTF_LEFTDOWN) == 0)
                            {
                                uipiBlocked = true;
                            }
                            else
                            {
                                leftDown = true;
                                Thread.Sleep(20);
                                SendMouseAbs(px, py, MOUSEEVENTF_LEFTUP);
                                leftDown = false;
                            }
                        }
                    }
                }
                finally
                {
                    if (leftDown)
                    {
                        SendMouseAbs(px, py, MOUSEEVENTF_LEFTUP);
                    }
                    if (rightDown)
                    {
                        SendMouseAbs(px, py, MOUSEEVENTF_RIGHTUP);
                    }
                }
                if (uipiBlocked)
                {
                    statusCode = 403;
                    return "{\"ok\":false,\"error\":\"Input blocked by Windows UIPI\"}";
                }
                StringBuilder ok = new StringBuilder();
                ok.Append("{\"ok\":true,\"action\":\"");
                ok.Append(JsonEscape(action));
                ok.Append("\",\"x\":");
                ok.Append(px.ToString());
                ok.Append(",\"y\":");
                ok.Append(py.ToString());
                ok.Append(",\"monitor\":");
                ok.Append(idx.ToString());
                ok.Append("}");
                statusCode = 200;
                return ok.ToString();
            }

            if (action == "drag")
            {
                if (IsSensitiveForegroundForPointer(GetForegroundWindow()))
                {
                    statusCode = 403;
                    return "{\"ok\":false,\"error\":\"Refused on sensitive window\"}";
                }
                double nx1;
                double ny1;
                double nx2;
                double ny2;
                if (!TryGetDouble(body, "x1", out nx1) || !TryGetDouble(body, "y1", out ny1) ||
                    !TryGetDouble(body, "x2", out nx2) || !TryGetDouble(body, "y2", out ny2))
                {
                    statusCode = 400;
                    return "{\"ok\":false,\"error\":\"missing x1/y1/x2/y2\"}";
                }
                if (double.IsNaN(nx1) || double.IsInfinity(nx1) || double.IsNaN(ny1) || double.IsInfinity(ny1) ||
                    double.IsNaN(nx2) || double.IsInfinity(nx2) || double.IsNaN(ny2) || double.IsInfinity(ny2))
                {
                    statusCode = 400;
                    return "{\"ok\":false,\"error\":\"x1/y1/x2/y2 out of range\"}";
                }
                if (!(nx1 >= 0.0 && nx1 <= 1.0) || !(ny1 >= 0.0 && ny1 <= 1.0) ||
                    !(nx2 >= 0.0 && nx2 <= 1.0) || !(ny2 >= 0.0 && ny2 <= 1.0))
                {
                    statusCode = 400;
                    return "{\"ok\":false,\"error\":\"x1/y1/x2/y2 out of range\"}";
                }
                int monitor = 0;
                int tmpMonitor;
                if (TryGetInt(body, "monitor", out tmpMonitor))
                {
                    monitor = tmpMonitor;
                }
                int steps = 16;
                int tmpSteps;
                if (TryGetInt(body, "steps", out tmpSteps))
                {
                    steps = Clamp(tmpSteps, 4, 40);
                }
                Screen[] screens = Screen.AllScreens;
                if (screens == null || screens.Length == 0)
                {
                    statusCode = 503;
                    return "{\"ok\":false,\"error\":\"no screens\"}";
                }
                int idx = Clamp(monitor, 0, screens.Length - 1);
                Rectangle bounds = screens[idx].Bounds;
                int px1 = bounds.X + (int)Math.Round(nx1 * (bounds.Width - 1));
                int py1 = bounds.Y + (int)Math.Round(ny1 * (bounds.Height - 1));
                int px2 = bounds.X + (int)Math.Round(nx2 * (bounds.Width - 1));
                int py2 = bounds.Y + (int)Math.Round(ny2 * (bounds.Height - 1));
                if (IsSensitiveAtPoint(px1, py1) || IsSensitiveAtPoint(px2, py2) ||
                    IsSensitiveAtPoint((px1 + px2) / 2, (py1 + py2) / 2))
                {
                    statusCode = 403;
                    return "{\"ok\":false,\"error\":\"Refused on sensitive window\"}";
                }
                int lastX = px1;
                int lastY = py1;
                bool buttonDown = false;
                bool uipiBlocked = false;
                bool sensitiveHit = false;
                bool budgetExceeded = false;
                try
                {
                    if (SendMouseAbs(px1, py1, 0) == 0)
                    {
                        uipiBlocked = true;
                    }
                    else
                    {
                        Thread.Sleep(25);
                        if (SendMouseAbs(px1, py1, MOUSEEVENTF_LEFTDOWN) == 0)
                        {
                            uipiBlocked = true;
                        }
                        else
                        {
                            buttonDown = true;
                            Thread.Sleep(25);
                            for (int i = 1; i <= steps; i++)
                            {
                                if (actionSw.ElapsedMilliseconds >= deadlineMs)
                                {
                                    budgetExceeded = true;
                                    break;
                                }
                                double t = (double)i / (double)steps;
                                int ix = px1 + (int)Math.Round((px2 - px1) * t);
                                int iy = py1 + (int)Math.Round((py2 - py1) * t);
                                if (IsSensitiveAtPoint(ix, iy))
                                {
                                    sensitiveHit = true;
                                    break;
                                }
                                lastX = ix;
                                lastY = iy;
                                if (SendMouseAbs(ix, iy, 0) == 0)
                                {
                                    uipiBlocked = true;
                                    break;
                                }
                                Thread.Sleep(10);
                            }
                            if (!uipiBlocked && !sensitiveHit && !budgetExceeded)
                            {
                                Thread.Sleep(20);
                            }
                        }
                    }
                }
                finally
                {
                    if (buttonDown)
                    {
                        SendMouseAbs(lastX, lastY, MOUSEEVENTF_LEFTUP);
                    }
                }
                if (sensitiveHit)
                {
                    statusCode = 403;
                    return "{\"ok\":false,\"error\":\"Refused on sensitive window\"}";
                }
                if (uipiBlocked)
                {
                    statusCode = 403;
                    return "{\"ok\":false,\"error\":\"Input blocked by Windows UIPI\"}";
                }
                if (budgetExceeded)
                {
                    statusCode = 408;
                    return "{\"ok\":false,\"error\":\"Action time or step budget exceeded\"}";
                }
                StringBuilder ok = new StringBuilder();
                ok.Append("{\"ok\":true,\"action\":\"drag\",\"x1\":");
                ok.Append(px1.ToString());
                ok.Append(",\"y1\":");
                ok.Append(py1.ToString());
                ok.Append(",\"x2\":");
                ok.Append(px2.ToString());
                ok.Append(",\"y2\":");
                ok.Append(py2.ToString());
                ok.Append(",\"monitor\":");
                ok.Append(idx.ToString());
                ok.Append(",\"steps\":");
                ok.Append(steps.ToString());
                ok.Append("}");
                statusCode = 200;
                return ok.ToString();
            }

            if (action == "draw_strokes")
            {
                if (IsSensitiveForegroundForPointer(GetForegroundWindow()))
                {
                    statusCode = 403;
                    return "{\"ok\":false,\"error\":\"Refused on sensitive window\"}";
                }
                if (body == null || !body.ContainsKey("strokes"))
                {
                    statusCode = 400;
                    return "{\"ok\":false,\"error\":\"missing strokes\"}";
                }
                object rawStrokes = body["strokes"];
                object[] strokeArr = rawStrokes as object[];
                if (strokeArr == null)
                {
                    statusCode = 400;
                    return "{\"ok\":false,\"error\":\"strokes must be an array\"}";
                }
                if (strokeArr.Length == 0 || strokeArr.Length > 16)
                {
                    statusCode = 400;
                    return "{\"ok\":false,\"error\":\"strokes count out of range\"}";
                }
                int monitor = 0;
                int tmpMonitor;
                if (TryGetInt(body, "monitor", out tmpMonitor))
                {
                    monitor = tmpMonitor;
                }
                int stepMs = 10;
                int tmpStepMs;
                if (TryGetInt(body, "step_ms", out tmpStepMs))
                {
                    stepMs = Clamp(tmpStepMs, 4, 25);
                }
                Screen[] screens = Screen.AllScreens;
                if (screens == null || screens.Length == 0)
                {
                    statusCode = 503;
                    return "{\"ok\":false,\"error\":\"no screens\"}";
                }
                int idx = Clamp(monitor, 0, screens.Length - 1);
                Rectangle bounds = screens[idx].Bounds;

                List<List<POINT>> strokes = new List<List<POINT>>();
                int totalPoints = 0;
                int estimatedSubSteps = 0;
                for (int si = 0; si < strokeArr.Length; si++)
                {
                    object[] pts = strokeArr[si] as object[];
                    if (pts == null)
                    {
                        statusCode = 400;
                        return "{\"ok\":false,\"error\":\"stroke must be an array of points\"}";
                    }
                    if (pts.Length == 0 || pts.Length > 80)
                    {
                        statusCode = 400;
                        return "{\"ok\":false,\"error\":\"stroke point count out of range\"}";
                    }
                    totalPoints += pts.Length;
                    if (totalPoints > 400)
                    {
                        statusCode = 400;
                        return "{\"ok\":false,\"error\":\"total points out of range\"}";
                    }
                    List<POINT> stroke = new List<POINT>();
                    for (int pi = 0; pi < pts.Length; pi++)
                    {
                        object[] pair = pts[pi] as object[];
                        if (pair == null || pair.Length != 2)
                        {
                            statusCode = 400;
                            return "{\"ok\":false,\"error\":\"point must be [x,y]\"}";
                        }
                        if (pair[0] == null || pair[1] == null || pair[0] is bool || pair[1] is bool)
                        {
                            statusCode = 400;
                            return "{\"ok\":false,\"error\":\"point coordinates invalid\"}";
                        }
                        double nx;
                        double ny;
                        try
                        {
                            nx = Convert.ToDouble(pair[0], System.Globalization.CultureInfo.InvariantCulture);
                            ny = Convert.ToDouble(pair[1], System.Globalization.CultureInfo.InvariantCulture);
                        }
                        catch
                        {
                            statusCode = 400;
                            return "{\"ok\":false,\"error\":\"point coordinates invalid\"}";
                        }
                        if (double.IsNaN(nx) || double.IsInfinity(nx) || double.IsNaN(ny) || double.IsInfinity(ny))
                        {
                            statusCode = 400;
                            return "{\"ok\":false,\"error\":\"point coordinates out of range\"}";
                        }
                        if (!(nx >= 0.0 && nx <= 1.0) || !(ny >= 0.0 && ny <= 1.0))
                        {
                            statusCode = 400;
                            return "{\"ok\":false,\"error\":\"point coordinates out of range\"}";
                        }
                        int px = bounds.X + (int)Math.Round(nx * (bounds.Width - 1));
                        int py = bounds.Y + (int)Math.Round(ny * (bounds.Height - 1));
                        stroke.Add(new POINT { X = px, Y = py });
                    }
                    if (stroke.Count == 1)
                    {
                        estimatedSubSteps += 1;
                    }
                    else
                    {
                        for (int pi = 1; pi < stroke.Count; pi++)
                        {
                            int dx = stroke[pi].X - stroke[pi - 1].X;
                            int dy = stroke[pi].Y - stroke[pi - 1].Y;
                            double dist = Math.Sqrt((double)dx * (double)dx + (double)dy * (double)dy);
                            int subSteps = 1;
                            if (dist > 14.0)
                            {
                                subSteps = (int)Math.Ceiling(dist / 10.0);
                                if (subSteps < 1) { subSteps = 1; }
                                if (subSteps > 60) { subSteps = 60; }
                            }
                            estimatedSubSteps += subSteps;
                        }
                    }
                    strokes.Add(stroke);
                }

                if (estimatedSubSteps > MaxDrawSubSteps)
                {
                    statusCode = 408;
                    return "{\"ok\":false,\"error\":\"Action time or step budget exceeded\"}";
                }

                // Check EVERY vertex of every stroke upfront before moving the cursor.
                for (int si = 0; si < strokes.Count; si++)
                {
                    List<POINT> stroke = strokes[si];
                    for (int pi = 0; pi < stroke.Count; pi++)
                    {
                        if (IsSensitiveAtPoint(stroke[pi].X, stroke[pi].Y))
                        {
                            statusCode = 403;
                            return "{\"ok\":false,\"error\":\"Refused on sensitive window\"}";
                        }
                    }
                }

                int totalSubSteps = 0;
                for (int si = 0; si < strokes.Count; si++)
                {
                    if (actionSw.ElapsedMilliseconds >= deadlineMs)
                    {
                        statusCode = 408;
                        return "{\"ok\":false,\"error\":\"Action time or step budget exceeded\"}";
                    }
                    List<POINT> stroke = strokes[si];
                    if (si > 0)
                    {
                        if (IsSensitiveForegroundForPointer(GetForegroundWindow()))
                        {
                            statusCode = 403;
                            return "{\"ok\":false,\"error\":\"Refused on sensitive window\"}";
                        }
                        for (int pi = 0; pi < stroke.Count; pi++)
                        {
                            if (IsSensitiveAtPoint(stroke[pi].X, stroke[pi].Y))
                            {
                                statusCode = 403;
                                return "{\"ok\":false,\"error\":\"Refused on sensitive window\"}";
                            }
                        }
                    }
                    if (stroke.Count == 1)
                    {
                        totalSubSteps++;
                        if (totalSubSteps > MaxDrawSubSteps)
                        {
                            statusCode = 408;
                            return "{\"ok\":false,\"error\":\"Action time or step budget exceeded\"}";
                        }
                        POINT p0 = stroke[0];
                        bool singleDown = false;
                        bool singleUipi = false;
                        try
                        {
                            if (SendMouseAbs(p0.X, p0.Y, 0) == 0)
                            {
                                singleUipi = true;
                            }
                            else
                            {
                                Thread.Sleep(20);
                                if (SendMouseAbs(p0.X, p0.Y, MOUSEEVENTF_LEFTDOWN) == 0)
                                {
                                    singleUipi = true;
                                }
                                else
                                {
                                    singleDown = true;
                                    Thread.Sleep(25);
                                }
                            }
                        }
                        finally
                        {
                            if (singleDown)
                            {
                                SendMouseAbs(p0.X, p0.Y, MOUSEEVENTF_LEFTUP);
                                Thread.Sleep(20);
                            }
                        }
                        if (singleUipi)
                        {
                            statusCode = 403;
                            return "{\"ok\":false,\"error\":\"Input blocked by Windows UIPI\"}";
                        }
                        continue;
                    }
                    int lastX = stroke[0].X;
                    int lastY = stroke[0].Y;
                    bool buttonDown = false;
                    bool uipiBlocked = false;
                    bool sensitiveHit = false;
                    bool budgetExceeded = false;
                    try
                    {
                        POINT p0 = stroke[0];
                        if (SendMouseAbs(p0.X, p0.Y, 0) == 0)
                        {
                            uipiBlocked = true;
                        }
                        else
                        {
                            Thread.Sleep(25);
                            if (SendMouseAbs(p0.X, p0.Y, MOUSEEVENTF_LEFTDOWN) == 0)
                            {
                                uipiBlocked = true;
                            }
                            else
                            {
                                buttonDown = true;
                                Thread.Sleep(25);
                                for (int pi = 1; pi < stroke.Count && !uipiBlocked && !sensitiveHit && !budgetExceeded; pi++)
                                {
                                    POINT a = stroke[pi - 1];
                                    POINT b = stroke[pi];
                                    int dx = b.X - a.X;
                                    int dy = b.Y - a.Y;
                                    double dist = Math.Sqrt((double)dx * (double)dx + (double)dy * (double)dy);
                                    int subSteps = 1;
                                    if (dist > 14.0)
                                    {
                                        subSteps = (int)Math.Ceiling(dist / 10.0);
                                        if (subSteps < 1)
                                        {
                                            subSteps = 1;
                                        }
                                        if (subSteps > 60)
                                        {
                                            subSteps = 60;
                                        }
                                    }
                                    for (int k = 1; k <= subSteps; k++)
                                    {
                                        totalSubSteps++;
                                        if (totalSubSteps > MaxDrawSubSteps || actionSw.ElapsedMilliseconds >= deadlineMs)
                                        {
                                            budgetExceeded = true;
                                            break;
                                        }
                                        double t = (double)k / (double)subSteps;
                                        int ix = a.X + (int)Math.Round(dx * t);
                                        int iy = a.Y + (int)Math.Round(dy * t);
                                        if (IsSensitiveAtPoint(ix, iy))
                                        {
                                            sensitiveHit = true;
                                            break;
                                        }
                                        lastX = ix;
                                        lastY = iy;
                                        if (SendMouseAbs(ix, iy, 0) == 0)
                                        {
                                            uipiBlocked = true;
                                            break;
                                        }
                                        Thread.Sleep(stepMs);
                                    }
                                }
                                if (!uipiBlocked && !sensitiveHit && !budgetExceeded)
                                {
                                    Thread.Sleep(20);
                                }
                            }
                        }
                    }
                    finally
                    {
                        if (buttonDown)
                        {
                            SendMouseAbs(lastX, lastY, MOUSEEVENTF_LEFTUP);
                            Thread.Sleep(25);
                        }
                    }
                    if (sensitiveHit)
                    {
                        statusCode = 403;
                        return "{\"ok\":false,\"error\":\"Refused on sensitive window\"}";
                    }
                    if (uipiBlocked)
                    {
                        statusCode = 403;
                        return "{\"ok\":false,\"error\":\"Input blocked by Windows UIPI\"}";
                    }
                    if (budgetExceeded)
                    {
                        statusCode = 408;
                        return "{\"ok\":false,\"error\":\"Action time or step budget exceeded\"}";
                    }
                }

                StringBuilder ok = new StringBuilder();
                ok.Append("{\"ok\":true,\"action\":\"draw_strokes\",\"strokes\":");
                ok.Append(strokes.Count.ToString());
                ok.Append(",\"points\":");
                ok.Append(totalPoints.ToString());
                ok.Append(",\"detail\":\"Drew ");
                ok.Append(strokes.Count.ToString());
                ok.Append(" strokes\"}");
                statusCode = 200;
                return ok.ToString();
            }

            if (action == "draw_text")
            {
                if (IsSensitiveForegroundForPointer(GetForegroundWindow()))
                {
                    statusCode = 403;
                    return "{\"ok\":false,\"error\":\"Refused on sensitive window\"}";
                }
                string text = GetString(body, "text");
                if (text == null)
                {
                    text = "";
                }
                text = text.Replace("\r\n", "\n").Replace("\r", "\n").Trim();
                if (text.Length == 0 || text.Length > 48)
                {
                    statusCode = 400;
                    return "{\"ok\":false,\"error\":\"text must be 1..48 characters\"}";
                }
                string[] lines = text.Split('\n');
                if (lines.Length > 4)
                {
                    statusCode = 400;
                    return "{\"ok\":false,\"error\":\"draw_text supports up to 4 lines\"}";
                }
                int monitor = 0;
                int tmpMonitor;
                if (TryGetInt(body, "monitor", out tmpMonitor))
                {
                    monitor = tmpMonitor;
                }
                Screen[] screens = Screen.AllScreens;
                if (screens == null || screens.Length == 0)
                {
                    statusCode = 503;
                    return "{\"ok\":false,\"error\":\"no screens\"}";
                }
                int idx = Clamp(monitor, 0, screens.Length - 1);
                Rectangle bounds = screens[idx].Bounds;

                double nx = 0.25;
                double ny = 0.36;
                double nh = 0.085;
                double tmpD;
                if (TryGetDouble(body, "x", out tmpD))
                {
                    if (double.IsNaN(tmpD) || double.IsInfinity(tmpD) || !(tmpD >= 0.05 && tmpD <= 0.90))
                    {
                        statusCode = 400;
                        return "{\"ok\":false,\"error\":\"x out of range\"}";
                    }
                    nx = tmpD;
                }
                if (TryGetDouble(body, "y", out tmpD))
                {
                    if (double.IsNaN(tmpD) || double.IsInfinity(tmpD) || !(tmpD >= 0.05 && tmpD <= 0.90))
                    {
                        statusCode = 400;
                        return "{\"ok\":false,\"error\":\"y out of range\"}";
                    }
                    ny = tmpD;
                }
                if (TryGetDouble(body, "height", out tmpD))
                {
                    if (double.IsNaN(tmpD) || double.IsInfinity(tmpD))
                    {
                        statusCode = 400;
                        return "{\"ok\":false,\"error\":\"height out of range\"}";
                    }
                    nh = tmpD;
                    if (nh < 0.03) { nh = 0.03; }
                    if (nh > 0.22) { nh = 0.22; }
                }
                int stepMs = 3;
                int tmpStepMs;
                if (TryGetInt(body, "step_ms", out tmpStepMs))
                {
                    stepMs = Clamp(tmpStepMs, 1, 15);
                }

                // Optional rainbow / multi-color palette clicks: [[x, y], ...] clicked between chars/words/lines.
                List<POINT> colorClicks = new List<POINT>();
                string colorMode = GetString(body, "color_mode");
                if (colorMode == null) { colorMode = "char"; }
                colorMode = colorMode.Trim().ToLowerInvariant();
                if (colorMode != "char" && colorMode != "word" && colorMode != "line")
                {
                    colorMode = "char";
                }
                if (body != null && body.ContainsKey("color_clicks") && body["color_clicks"] != null)
                {
                    object[] ccArr = body["color_clicks"] as object[];
                    if (ccArr == null || ccArr.Length > 16)
                    {
                        statusCode = 400;
                        return "{\"ok\":false,\"error\":\"color_clicks must be an array of up to 16 [x,y] points\"}";
                    }
                    for (int cci = 0; cci < ccArr.Length; cci++)
                    {
                        object[] pair = ccArr[cci] as object[];
                        if (pair == null || pair.Length != 2 || pair[0] == null || pair[1] == null ||
                            pair[0] is bool || pair[1] is bool)
                        {
                            statusCode = 400;
                            return "{\"ok\":false,\"error\":\"color_clicks entries must be [x,y]\"}";
                        }
                        double cxn;
                        double cyn;
                        try
                        {
                            cxn = Convert.ToDouble(pair[0], System.Globalization.CultureInfo.InvariantCulture);
                            cyn = Convert.ToDouble(pair[1], System.Globalization.CultureInfo.InvariantCulture);
                        }
                        catch
                        {
                            statusCode = 400;
                            return "{\"ok\":false,\"error\":\"color_clicks coordinates invalid\"}";
                        }
                        if (double.IsNaN(cxn) || double.IsInfinity(cxn) || double.IsNaN(cyn) || double.IsInfinity(cyn) ||
                            !(cxn >= 0.0 && cxn <= 1.0) || !(cyn >= 0.0 && cyn <= 1.0))
                        {
                            statusCode = 400;
                            return "{\"ok\":false,\"error\":\"color_clicks coordinates out of range\"}";
                        }
                        int cpx = bounds.X + (int)Math.Round(cxn * (bounds.Width - 1));
                        int cpy = bounds.Y + (int)Math.Round(cyn * (bounds.Height - 1));
                        if (IsSensitiveAtPoint(cpx, cpy))
                        {
                            statusCode = 403;
                            return "{\"ok\":false,\"error\":\"Refused on sensitive window\"}";
                        }
                        colorClicks.Add(new POINT { X = cpx, Y = cpy });
                    }
                }

                // Determine safe right/bottom limit inside window canvas (leave dark UI chrome margins).
                double maxRight = 0.77;
                double maxBottom = 0.82;
                RECT winRect;
                IntPtr fgWin = GetForegroundWindow();
                if (fgWin != IntPtr.Zero && !IsDesktopHostWindow(fgWin) && GetWindowRect(fgWin, out winRect))
                {
                    double rx2 = Math.Min(1.0, (double)(winRect.Right - bounds.X) / (double)Math.Max(1, bounds.Width - 1));
                    double ry2 = Math.Min(1.0, (double)(winRect.Bottom - bounds.Y) / (double)Math.Max(1, bounds.Height - 1));
                    if (rx2 > nx + 0.14) { maxRight = rx2 - 0.12; }
                    if (ry2 > ny + 0.12) { maxBottom = ry2 - 0.08; }
                }

                int maxCols = 1;
                for (int li = 0; li < lines.Length; li++)
                {
                    if (lines[li].Length > maxCols) { maxCols = lines[li].Length; }
                }

                double charH = nh * bounds.Height;
                double charW = charH * 0.62;
                double gapX = charW * 0.34;
                double lineGap = charH * 1.42;

                double availW = Math.Max(40.0, (maxRight - nx) * bounds.Width);
                double neededW = maxCols * charW + Math.Max(0, maxCols - 1) * gapX;
                if (neededW > availW)
                {
                    double sc = availW / neededW;
                    charW *= sc;
                    charH *= sc;
                    gapX *= sc;
                    lineGap *= sc;
                }
                double availH = Math.Max(40.0, (maxBottom - ny) * bounds.Height);
                double neededH = lines.Length * charH + Math.Max(0, lines.Length - 1) * (lineGap - charH);
                if (neededH > availH)
                {
                    double sc = availH / neededH;
                    charW *= sc;
                    charH *= sc;
                    gapX *= sc;
                    lineGap *= sc;
                }

                List<List<POINT>> strokes = new List<List<POINT>>();
                List<int> strokeColorIndex = new List<int>();
                int startPx = bounds.X + (int)Math.Round(nx * (bounds.Width - 1));
                int startPy = bounds.Y + (int)Math.Round(ny * (bounds.Height - 1));
                int charsDrawn = 0;
                int wordIdx = 0;

                for (int li = 0; li < lines.Length; li++)
                {
                    string lineStr = lines[li].ToUpperInvariant();
                    double curX = (double)startPx;
                    double curY = (double)startPy + li * lineGap;
                    bool inWord = false;
                    for (int ci = 0; ci < lineStr.Length; ci++)
                    {
                        char ch = lineStr[ci];
                        if (ch == ' ')
                        {
                            if (inWord)
                            {
                                wordIdx++;
                                inWord = false;
                            }
                            curX += charW * 0.65 + gapX;
                            continue;
                        }
                        inWord = true;
                        double[][][] glyph = GetVectorGlyph(ch);
                        if (glyph != null)
                        {
                            int colorSlot = -1;
                            if (colorClicks.Count > 0)
                            {
                                if (colorMode == "line") { colorSlot = li % colorClicks.Count; }
                                else if (colorMode == "word") { colorSlot = wordIdx % colorClicks.Count; }
                                else { colorSlot = charsDrawn % colorClicks.Count; }
                            }
                            charsDrawn++;
                            for (int gi = 0; gi < glyph.Length; gi++)
                            {
                                double[][] poly = glyph[gi];
                                List<POINT> st = new List<POINT>();
                                for (int pi = 0; pi < poly.Length; pi++)
                                {
                                    int px = (int)Math.Round(curX + poly[pi][0] * charW);
                                    int py = (int)Math.Round(curY + poly[pi][1] * charH);
                                    px = Clamp(px, bounds.X + 2, bounds.X + bounds.Width - 3);
                                    py = Clamp(py, bounds.Y + 2, bounds.Y + bounds.Height - 3);
                                    st.Add(new POINT { X = px, Y = py });
                                }
                                if (st.Count > 0)
                                {
                                    strokes.Add(st);
                                    strokeColorIndex.Add(colorSlot);
                                }
                            }
                        }
                        curX += charW + gapX;
                    }
                    if (inWord) { wordIdx++; }
                }

                if (strokes.Count == 0)
                {
                    statusCode = 400;
                    return "{\"ok\":false,\"error\":\"no drawable characters in text\"}";
                }

                int estimatedSubSteps = 0;
                for (int si = 0; si < strokes.Count; si++)
                {
                    List<POINT> stroke = strokes[si];
                    if (stroke.Count == 1)
                    {
                        estimatedSubSteps += 1;
                    }
                    else
                    {
                        for (int pi = 1; pi < stroke.Count; pi++)
                        {
                            int dx = stroke[pi].X - stroke[pi - 1].X;
                            int dy = stroke[pi].Y - stroke[pi - 1].Y;
                            double dist = Math.Sqrt((double)dx * (double)dx + (double)dy * (double)dy);
                            int subSteps = 1;
                            if (dist > 18.0)
                            {
                                subSteps = (int)Math.Ceiling(dist / 22.0);
                                if (subSteps < 1) { subSteps = 1; }
                                if (subSteps > 30) { subSteps = 30; }
                            }
                            estimatedSubSteps += subSteps;
                        }
                    }
                }
                if (estimatedSubSteps > MaxTextSubSteps)
                {
                    statusCode = 408;
                    return "{\"ok\":false,\"error\":\"Action time or step budget exceeded\"}";
                }

                // Upfront check EVERY vertex of every glyph stroke.
                for (int si = 0; si < strokes.Count; si++)
                {
                    List<POINT> stroke = strokes[si];
                    for (int pi = 0; pi < stroke.Count; pi++)
                    {
                        if (IsSensitiveAtPoint(stroke[pi].X, stroke[pi].Y))
                        {
                            statusCode = 403;
                            return "{\"ok\":false,\"error\":\"Refused on sensitive window\"}";
                        }
                    }
                }

                bool hiRes = (timeBeginPeriod(1) == 0);
                try
                {
                    int totalSubSteps = 0;
                    int lastColorSlot = -1;
                    for (int si = 0; si < strokes.Count; si++)
                    {
                        if (actionSw.ElapsedMilliseconds >= deadlineMs)
                        {
                            statusCode = 408;
                            return "{\"ok\":false,\"error\":\"Action time or step budget exceeded\"}";
                        }
                        List<POINT> stroke = strokes[si];
                        if (si > 0)
                        {
                            if (IsSensitiveForegroundForPointer(GetForegroundWindow()))
                            {
                                statusCode = 403;
                                return "{\"ok\":false,\"error\":\"Refused on sensitive window\"}";
                            }
                            for (int pi = 0; pi < stroke.Count; pi++)
                            {
                                if (IsSensitiveAtPoint(stroke[pi].X, stroke[pi].Y))
                                {
                                    statusCode = 403;
                                    return "{\"ok\":false,\"error\":\"Refused on sensitive window\"}";
                                }
                            }
                        }

                        // Click next color swatch if color_clicks changed for this character/word/line.
                        int wantColor = strokeColorIndex[si];
                        if (wantColor >= 0 && wantColor != lastColorSlot && wantColor < colorClicks.Count)
                        {
                            POINT swPt = colorClicks[wantColor];
                            if (IsSensitiveAtPoint(swPt.X, swPt.Y))
                            {
                                statusCode = 403;
                                return "{\"ok\":false,\"error\":\"Refused on sensitive window\"}";
                            }
                            bool swDown = false;
                            bool swUipi = false;
                            try
                            {
                                if (SendMouseAbs(swPt.X, swPt.Y, 0) == 0) { swUipi = true; }
                                else
                                {
                                    Thread.Sleep(8);
                                    if (SendMouseAbs(swPt.X, swPt.Y, MOUSEEVENTF_LEFTDOWN) == 0) { swUipi = true; }
                                    else
                                    {
                                        swDown = true;
                                        Thread.Sleep(10);
                                        SendMouseAbs(swPt.X, swPt.Y, MOUSEEVENTF_LEFTUP);
                                        swDown = false;
                                        Thread.Sleep(16);
                                    }
                                }
                            }
                            finally
                            {
                                if (swDown) { SendMouseAbs(swPt.X, swPt.Y, MOUSEEVENTF_LEFTUP); }
                            }
                            if (swUipi)
                            {
                                statusCode = 403;
                                return "{\"ok\":false,\"error\":\"Input blocked by Windows UIPI\"}";
                            }
                            lastColorSlot = wantColor;
                        }

                        int lastX = stroke[0].X;
                        int lastY = stroke[0].Y;
                        bool buttonDown = false;
                        bool uipiBlocked = false;
                        bool sensitiveHit = false;
                        bool budgetExceeded = false;
                        try
                        {
                            POINT p0 = stroke[0];
                            if (SendMouseAbs(p0.X, p0.Y, 0) == 0)
                            {
                                uipiBlocked = true;
                            }
                            else
                            {
                                Thread.Sleep(6);
                                if (SendMouseAbs(p0.X, p0.Y, MOUSEEVENTF_LEFTDOWN) == 0)
                                {
                                    uipiBlocked = true;
                                }
                                else
                                {
                                    buttonDown = true;
                                    Thread.Sleep(6);
                                    if (stroke.Count == 1)
                                    {
                                        totalSubSteps++;
                                        Thread.Sleep(8);
                                    }
                                    else
                                    {
                                        for (int pi = 1; pi < stroke.Count && !uipiBlocked && !sensitiveHit && !budgetExceeded; pi++)
                                        {
                                            POINT a = stroke[pi - 1];
                                            POINT b = stroke[pi];
                                            int dx = b.X - a.X;
                                            int dy = b.Y - a.Y;
                                            double dist = Math.Sqrt((double)dx * (double)dx + (double)dy * (double)dy);
                                            int subSteps = 1;
                                            if (dist > 18.0)
                                            {
                                                subSteps = (int)Math.Ceiling(dist / 22.0);
                                                if (subSteps < 1) { subSteps = 1; }
                                                if (subSteps > 30) { subSteps = 30; }
                                            }
                                            for (int k = 1; k <= subSteps; k++)
                                            {
                                                totalSubSteps++;
                                                if (totalSubSteps > MaxTextSubSteps || actionSw.ElapsedMilliseconds >= deadlineMs)
                                                {
                                                    budgetExceeded = true;
                                                    break;
                                                }
                                                double t = (double)k / (double)subSteps;
                                                int ix = a.X + (int)Math.Round(dx * t);
                                                int iy = a.Y + (int)Math.Round(dy * t);
                                                if (IsSensitiveAtPoint(ix, iy))
                                                {
                                                    sensitiveHit = true;
                                                    break;
                                                }
                                                lastX = ix;
                                                lastY = iy;
                                                if (SendMouseAbs(ix, iy, 0) == 0)
                                                {
                                                    uipiBlocked = true;
                                                    break;
                                                }
                                                Thread.Sleep(stepMs);
                                            }
                                        }
                                        if (!uipiBlocked && !sensitiveHit && !budgetExceeded)
                                        {
                                            Thread.Sleep(5);
                                        }
                                    }
                                }
                            }
                        }
                        finally
                        {
                            if (buttonDown)
                            {
                                SendMouseAbs(lastX, lastY, MOUSEEVENTF_LEFTUP);
                                Thread.Sleep(6);
                            }
                        }
                        if (sensitiveHit)
                        {
                            statusCode = 403;
                            return "{\"ok\":false,\"error\":\"Refused on sensitive window\"}";
                        }
                        if (uipiBlocked)
                        {
                            statusCode = 403;
                            return "{\"ok\":false,\"error\":\"Input blocked by Windows UIPI\"}";
                        }
                        if (budgetExceeded)
                        {
                            statusCode = 408;
                            return "{\"ok\":false,\"error\":\"Action time or step budget exceeded\"}";
                        }
                    }
                }
                finally
                {
                    if (hiRes) { timeEndPeriod(1); }
                }

                StringBuilder ok = new StringBuilder();
                ok.Append("{\"ok\":true,\"action\":\"draw_text\",\"chars\":");
                ok.Append(charsDrawn.ToString());
                ok.Append(",\"strokes\":");
                ok.Append(strokes.Count.ToString());
                ok.Append(",\"detail\":\"Painted ");
                ok.Append(charsDrawn.ToString());
                ok.Append(" characters\"}");
                statusCode = 200;
                return ok.ToString();
            }

            if (action == "wait")
            {
                int ms = 250;
                int tmpMs;
                if (TryGetInt(body, "ms", out tmpMs) || TryGetInt(body, "wait_ms", out tmpMs))
                {
                    ms = Clamp(tmpMs, 50, 3000);
                }
                if (actionSw.ElapsedMilliseconds + ms > deadlineMs)
                {
                    statusCode = 408;
                    return "{\"ok\":false,\"error\":\"Action time or step budget exceeded\"}";
                }
                Thread.Sleep(ms);
                StringBuilder ok = new StringBuilder();
                ok.Append("{\"ok\":true,\"action\":\"wait\",\"ms\":");
                ok.Append(ms.ToString());
                ok.Append("}");
                statusCode = 200;
                return ok.ToString();
            }

            if (action == "batch")
            {
                if (body == null || !body.ContainsKey("steps"))
                {
                    statusCode = 400;
                    return "{\"ok\":false,\"error\":\"missing steps\"}";
                }
                object rawSteps = body["steps"];
                object[] stepArr = rawSteps as object[];
                if (stepArr == null)
                {
                    statusCode = 400;
                    return "{\"ok\":false,\"error\":\"steps must be an array\"}";
                }
                if (stepArr.Length == 0 || stepArr.Length > 12)
                {
                    statusCode = 400;
                    return "{\"ok\":false,\"error\":\"steps count out of range\"}";
                }
                List<Dictionary<string, object>> steps = new List<Dictionary<string, object>>();
                for (int i = 0; i < stepArr.Length; i++)
                {
                    Dictionary<string, object> sd = stepArr[i] as Dictionary<string, object>;
                    if (sd == null)
                    {
                        statusCode = 400;
                        return "{\"ok\":false,\"error\":\"step must be an object\"}";
                    }
                    string sa = GetString(sd, "action");
                    if (sa != null && sa.Trim().ToLowerInvariant() == "batch")
                    {
                        statusCode = 400;
                        return "{\"ok\":false,\"error\":\"nested batch not allowed\"}";
                    }
                    steps.Add(sd);
                }
                int completed = 0;
                for (int i = 0; i < steps.Count; i++)
                {
                    if (actionSw.ElapsedMilliseconds >= deadlineMs)
                    {
                        statusCode = 408;
                        return "{\"ok\":false,\"error\":\"Action time or step budget exceeded\"}";
                    }
                    int stepStatus = 200;
                    string stepJson = ExecuteSingleAction(steps[i], actionSw, deadlineMs, out stepStatus);
                    if (stepStatus != 200)
                    {
                        statusCode = stepStatus;
                        return stepJson;
                    }
                    completed++;
                }
                StringBuilder ok = new StringBuilder();
                ok.Append("{\"ok\":true,\"action\":\"batch\",\"completed\":");
                ok.Append(completed.ToString());
                ok.Append(",\"detail\":\"Completed ");
                ok.Append(completed.ToString());
                ok.Append(" steps\",\"active_window\":\"");
                ok.Append(JsonEscape(GetActiveWindowTitle()));
                ok.Append("\"}");
                statusCode = 200;
                return ok.ToString();
            }

            if (action == "type_text")
            {
                if (IsSensitiveWindow(GetForegroundWindow()))
                {
                    statusCode = 403;
                    return "{\"ok\":false,\"error\":\"Refused on sensitive window\"}";
                }
                string text = GetString(body, "text");
                if (text == null)
                {
                    text = "";
                }
                if (text.Length > 300)
                {
                    text = text.Substring(0, 300);
                }
                int sent = 0;
                for (int i = 0; i < text.Length; i++)
                {
                    if (sent > 0 && (sent % 10) == 0)
                    {
                        if (IsSensitiveWindow(GetForegroundWindow()))
                        {
                            statusCode = 403;
                            return "{\"ok\":false,\"error\":\"Refused on sensitive window\"}";
                        }
                    }
                    char c = text[i];
                    if (c == '\r')
                    {
                        continue;
                    }
                    if (c == '\n')
                    {
                        INPUT[] enterDown = new INPUT[1];
                        enterDown[0].type = INPUT_KEYBOARD;
                        enterDown[0].u.ki.wVk = 0x0D;
                        enterDown[0].u.ki.wScan = 0;
                        enterDown[0].u.ki.dwFlags = 0;
                        enterDown[0].u.ki.time = 0;
                        enterDown[0].u.ki.dwExtraInfo = IntPtr.Zero;
                        uint r1 = SendInput(1, enterDown, Marshal.SizeOf(typeof(INPUT)));
                        if (r1 == 0)
                        {
                            statusCode = 403;
                            return "{\"ok\":false,\"error\":\"Input blocked by Windows UIPI or privilege boundary\"}";
                        }

                        INPUT[] enterUp = new INPUT[1];
                        enterUp[0].type = INPUT_KEYBOARD;
                        enterUp[0].u.ki.wVk = 0x0D;
                        enterUp[0].u.ki.wScan = 0;
                        enterUp[0].u.ki.dwFlags = KEYEVENTF_KEYUP;
                        enterUp[0].u.ki.time = 0;
                        enterUp[0].u.ki.dwExtraInfo = IntPtr.Zero;
                        uint r2 = SendInput(1, enterUp, Marshal.SizeOf(typeof(INPUT)));
                        if (r2 == 0)
                        {
                            statusCode = 403;
                            return "{\"ok\":false,\"error\":\"Input blocked by Windows UIPI or privilege boundary\"}";
                        }
                        sent++;
                        continue;
                    }
                    INPUT[] down = new INPUT[1];
                    down[0].type = INPUT_KEYBOARD;
                    down[0].u.ki.wVk = 0;
                    down[0].u.ki.wScan = (ushort)c;
                    down[0].u.ki.dwFlags = KEYEVENTF_UNICODE;
                    down[0].u.ki.time = 0;
                    down[0].u.ki.dwExtraInfo = IntPtr.Zero;
                    uint rd = SendInput(1, down, Marshal.SizeOf(typeof(INPUT)));
                    if (rd == 0)
                    {
                        statusCode = 403;
                        return "{\"ok\":false,\"error\":\"Input blocked by Windows UIPI or privilege boundary\"}";
                    }

                    INPUT[] up = new INPUT[1];
                    up[0].type = INPUT_KEYBOARD;
                    up[0].u.ki.wVk = 0;
                    up[0].u.ki.wScan = (ushort)c;
                    up[0].u.ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP;
                    up[0].u.ki.time = 0;
                    up[0].u.ki.dwExtraInfo = IntPtr.Zero;
                    uint ru = SendInput(1, up, Marshal.SizeOf(typeof(INPUT)));
                    if (ru == 0)
                    {
                        statusCode = 403;
                        return "{\"ok\":false,\"error\":\"Input blocked by Windows UIPI or privilege boundary\"}";
                    }
                    sent++;
                }
                StringBuilder ok = new StringBuilder();
                ok.Append("{\"ok\":true,\"action\":\"type_text\",\"chars\":");
                ok.Append(sent.ToString());
                ok.Append("}");
                statusCode = 200;
                return ok.ToString();
            }

            if (action == "hotkey")
            {
                string keys = GetString(body, "keys");
                if (keys == null)
                {
                    keys = GetString(body, "target");
                }
                if (keys == null)
                {
                    keys = "";
                }
                keys = keys.Trim().ToLowerInvariant();
                byte[] vks;
                if (!HotkeyMap.TryGetValue(keys, out vks))
                {
                    statusCode = 400;
                    return "{\"ok\":false,\"error\":\"unsupported hotkey\"}";
                }
                if (IsSensitiveWindow(GetForegroundWindow()))
                {
                    statusCode = 403;
                    return "{\"ok\":false,\"error\":\"Refused on sensitive window\"}";
                }
                int pressed = 0;
                bool uipiBlocked = false;
                try
                {
                    for (int i = 0; i < vks.Length; i++)
                    {
                        INPUT[] kDown = new INPUT[1];
                        kDown[0].type = INPUT_KEYBOARD;
                        kDown[0].u.ki.wVk = vks[i];
                        kDown[0].u.ki.wScan = 0;
                        kDown[0].u.ki.dwFlags = IsExtendedKey(vks[i]) ? KEYEVENTF_EXTENDEDKEY : 0;
                        kDown[0].u.ki.time = 0;
                        kDown[0].u.ki.dwExtraInfo = IntPtr.Zero;
                        if (SendInput(1, kDown, Marshal.SizeOf(typeof(INPUT))) == 0)
                        {
                            uipiBlocked = true;
                            break;
                        }
                        pressed++;
                        Thread.Sleep(15);
                    }
                }
                finally
                {
                    for (int i = pressed - 1; i >= 0; i--)
                    {
                        INPUT[] kUp = new INPUT[1];
                        kUp[0].type = INPUT_KEYBOARD;
                        kUp[0].u.ki.wVk = vks[i];
                        kUp[0].u.ki.wScan = 0;
                        kUp[0].u.ki.dwFlags = KEYEVENTF_KEYUP | (IsExtendedKey(vks[i]) ? KEYEVENTF_EXTENDEDKEY : 0);
                        kUp[0].u.ki.time = 0;
                        kUp[0].u.ki.dwExtraInfo = IntPtr.Zero;
                        try
                        {
                            SendInput(1, kUp, Marshal.SizeOf(typeof(INPUT)));
                        }
                        catch
                        {
                            // Best effort release.
                        }
                        Thread.Sleep(15);
                    }
                }
                if (uipiBlocked)
                {
                    statusCode = 403;
                    return "{\"ok\":false,\"error\":\"Input blocked by Windows UIPI\"}";
                }
                StringBuilder ok = new StringBuilder();
                ok.Append("{\"ok\":true,\"action\":\"hotkey\",\"keys\":\"");
                ok.Append(JsonEscape(keys));
                ok.Append("\"}");
                statusCode = 200;
                return ok.ToString();
            }

            if (action == "scroll")
            {
                if (IsSensitiveForegroundForPointer(GetForegroundWindow()))
                {
                    statusCode = 403;
                    return "{\"ok\":false,\"error\":\"Refused on sensitive window\"}";
                }
                int delta = 0;
                int tmpDelta;
                if (TryGetInt(body, "delta", out tmpDelta))
                {
                    delta = tmpDelta;
                }
                delta = Clamp(delta, -10, 10);
                double nx;
                double ny;
                bool hasXKey = body != null && body.ContainsKey("x") && body["x"] != null;
                bool hasYKey = body != null && body.ContainsKey("y") && body["y"] != null;
                bool hasX = TryGetDouble(body, "x", out nx);
                bool hasY = TryGetDouble(body, "y", out ny);
                if ((hasXKey && !hasX) || (hasYKey && !hasY))
                {
                    statusCode = 400;
                    return "{\"ok\":false,\"error\":\"x/y invalid\"}";
                }
                if (hasX != hasY)
                {
                    statusCode = 400;
                    return "{\"ok\":false,\"error\":\"scroll requires both x and y when positioning\"}";
                }
                if (hasX && (double.IsNaN(nx) || double.IsInfinity(nx)))
                {
                    statusCode = 400;
                    return "{\"ok\":false,\"error\":\"x/y out of range\"}";
                }
                if (hasY && (double.IsNaN(ny) || double.IsInfinity(ny)))
                {
                    statusCode = 400;
                    return "{\"ok\":false,\"error\":\"x/y out of range\"}";
                }
                if (hasX && hasY)
                {
                    if (!(nx >= 0.0 && nx <= 1.0) || !(ny >= 0.0 && ny <= 1.0))
                    {
                        statusCode = 400;
                        return "{\"ok\":false,\"error\":\"x/y out of range\"}";
                    }
                    int monitor = 0;
                    int tmpMonitor;
                    if (TryGetInt(body, "monitor", out tmpMonitor))
                    {
                        monitor = tmpMonitor;
                    }
                    Screen[] screens = Screen.AllScreens;
                    if (screens == null || screens.Length == 0)
                    {
                        statusCode = 503;
                        return "{\"ok\":false,\"error\":\"no screens\"}";
                    }
                    int idx = Clamp(monitor, 0, screens.Length - 1);
                    Rectangle bounds = screens[idx].Bounds;
                    int px = bounds.X + (int)Math.Round(nx * (bounds.Width - 1));
                    int py = bounds.Y + (int)Math.Round(ny * (bounds.Height - 1));
                    if (IsSensitiveAtPoint(px, py))
                    {
                        statusCode = 403;
                        return "{\"ok\":false,\"error\":\"Refused on sensitive window\"}";
                    }
                    if (SendMouseAbs(px, py, 0) == 0)
                    {
                        statusCode = 403;
                        return "{\"ok\":false,\"error\":\"Input blocked by Windows UIPI\"}";
                    }
                    Thread.Sleep(25);
                }
                else
                {
                    POINT cur;
                    if (!GetCursorPos(out cur))
                    {
                        statusCode = 403;
                        return "{\"ok\":false,\"error\":\"Unable to inspect window under cursor\"}";
                    }
                    if (IsSensitiveAtPoint(cur.X, cur.Y))
                    {
                        statusCode = 403;
                        return "{\"ok\":false,\"error\":\"Refused on sensitive window\"}";
                    }
                }
                INPUT[] wheelInp = new INPUT[1];
                wheelInp[0].type = INPUT_MOUSE;
                wheelInp[0].u.mi.mouseData = (uint)(delta * 120);
                wheelInp[0].u.mi.dwFlags = MOUSEEVENTF_WHEEL;
                if (SendInput(1, wheelInp, Marshal.SizeOf(typeof(INPUT))) == 0)
                {
                    statusCode = 403;
                    return "{\"ok\":false,\"error\":\"Input blocked by Windows UIPI\"}";
                }
                StringBuilder ok = new StringBuilder();
                ok.Append("{\"ok\":true,\"action\":\"scroll\",\"delta\":");
                ok.Append(delta.ToString());
                ok.Append("}");
                statusCode = 200;
                return ok.ToString();
            }

            if (action == "close_app")
            {
                string target = GetString(body, "target");
                if (target == null)
                {
                    target = "";
                }
                target = target.Trim().ToLowerInvariant();
                string procName;
                if (!CloseAppMap.TryGetValue(target, out procName))
                {
                    statusCode = 400;
                    return "{\"ok\":false,\"error\":\"unsupported app\"}";
                }
                bool forceClose = false;
                bool tmpForce;
                if (TryGetBool(body, "force", out tmpForce))
                {
                    forceClose = tmpForce;
                }
                int closed = 0;
                int stillRunning = 0;
                bool budgetExceeded = false;
                int mySession = -1;
                try
                {
                    using (Process self = Process.GetCurrentProcess())
                    {
                        mySession = self.SessionId;
                    }
                }
                catch { }
                Process[] procs = Process.GetProcessesByName(procName);
                try
                {
                    for (int i = 0; i < procs.Length; i++)
                    {
                        try
                        {
                            if (mySession >= 0 && procs[i].SessionId != mySession)
                            {
                                continue;
                            }
                            if (actionSw.ElapsedMilliseconds >= deadlineMs)
                            {
                                budgetExceeded = true;
                                break;
                            }
                            if (forceClose)
                            {
                                procs[i].Kill();
                                long rem = deadlineMs - actionSw.ElapsedMilliseconds;
                                int waitExit = rem > 1500 ? 1500 : (rem > 50 ? (int)rem : 50);
                                if (procs[i].WaitForExit(waitExit) || procs[i].HasExited)
                                {
                                    closed++;
                                }
                                else
                                {
                                    stillRunning++;
                                }
                            }
                            else
                            {
                                procs[i].CloseMainWindow();
                                long rem = deadlineMs - actionSw.ElapsedMilliseconds;
                                int waitExit = rem > 600 ? 600 : (rem > 50 ? (int)rem : 50);
                                if (procs[i].WaitForExit(waitExit) || procs[i].HasExited)
                                {
                                    closed++;
                                }
                                else
                                {
                                    stillRunning++;
                                }
                            }
                        }
                        catch (System.ComponentModel.Win32Exception)
                        {
                            stillRunning++;
                        }
                        catch (UnauthorizedAccessException)
                        {
                            stillRunning++;
                        }
                        catch
                        {
                            // Process already exited or disappeared.
                        }
                    }
                }
                finally
                {
                    for (int i = 0; i < procs.Length; i++)
                    {
                        try { procs[i].Dispose(); } catch { }
                    }
                }
                if (budgetExceeded)
                {
                    statusCode = 408;
                    return "{\"ok\":false,\"error\":\"Action time or step budget exceeded\"}";
                }
                StringBuilder ok = new StringBuilder();
                ok.Append("{\"ok\":true,\"action\":\"close_app\",\"target\":\"");
                ok.Append(JsonEscape(target));
                ok.Append("\",\"closed\":");
                ok.Append(closed.ToString());
                ok.Append(",\"still_running\":");
                ok.Append(stillRunning.ToString());
                ok.Append(",\"force\":");
                ok.Append(forceClose ? "true" : "false");
                ok.Append("}");
                statusCode = 200;
                return ok.ToString();
            }

            statusCode = 400;
            return "{\"ok\":false,\"error\":\"unknown action\"}";
        }

        private static string InspectForegroundUi(IntPtr hWnd, int maxControls, Stopwatch actionSw, long deadlineMs, out int statusCode)
        {
            statusCode = 200;
            StringBuilder sb = new StringBuilder();
            sb.Append("{\"ok\":true,\"action\":\"inspect_ui\",\"active_window\":\"");
            sb.Append(JsonEscape(SanitizeTitle(GetWindowTitle(hWnd))));
            sb.Append("\"");
            AppendWindowRectJson(sb, hWnd);
            sb.Append(",\"controls\":[");
            int added = 0;
            try
            {
                Screen[] screens = Screen.AllScreens;
                Rectangle b = (screens != null && screens.Length > 0) ? screens[0].Bounds : new Rectangle(0, 0, 1920, 1080);
                double bw = Math.Max(1.0, (double)(b.Width - 1));
                double bh = Math.Max(1.0, (double)(b.Height - 1));
                System.Windows.Automation.AutomationElement root = System.Windows.Automation.AutomationElement.FromHandle(hWnd);
                if (root != null)
                {
                    System.Windows.Automation.TreeWalker walker = System.Windows.Automation.TreeWalker.ControlViewWalker;
                    Queue<System.Windows.Automation.AutomationElement> q = new Queue<System.Windows.Automation.AutomationElement>();
                    q.Enqueue(root);
                    int visited = 0;
                    long uiStart = actionSw.ElapsedMilliseconds;
                    HashSet<string> seen = new HashSet<string>();
                    System.Globalization.CultureInfo inv = System.Globalization.CultureInfo.InvariantCulture;

                    while (q.Count > 0 && visited < 700 && added < maxControls)
                    {
                        if (actionSw.ElapsedMilliseconds >= deadlineMs || (actionSw.ElapsedMilliseconds - uiStart) >= 1400)
                        {
                            break;
                        }
                        System.Windows.Automation.AutomationElement el = q.Dequeue();
                        visited++;
                        try
                        {
                            System.Windows.Automation.AutomationElement child = walker.GetFirstChild(el);
                            int cCount = 0;
                            while (child != null && cCount < 80)
                            {
                                q.Enqueue(child);
                                cCount++;
                                try { child = walker.GetNextSibling(child); } catch { child = null; }
                            }
                        }
                        catch { }

                        try
                        {
                            if (el.Current.IsOffscreen) { continue; }
                            System.Windows.Automation.ControlType ctObj = el.Current.ControlType;
                            string ct = (ctObj != null && ctObj.ProgrammaticName != null)
                                ? ctObj.ProgrammaticName.Replace("ControlType.", "")
                                : "";
                            bool wantType = (ct == "Button" || ct == "Slider" || ct == "ListItem" ||
                                ct == "MenuItem" || ct == "ToggleButton" || ct == "SplitButton" ||
                                ct == "Edit" || ct == "ComboBox" || ct == "TabItem" ||
                                ct == "CheckBox" || ct == "RadioButton" || ct == "Hyperlink");
                            if (!wantType) { continue; }
                            string rawName = el.Current.Name;
                            string name = SanitizeTitle(rawName);
                            if (name.Length > 48) { name = name.Substring(0, 48); }
                            if (string.IsNullOrEmpty(name)) { continue; }
                            System.Windows.Rect r = el.Current.BoundingRectangle;
                            if (r.IsEmpty ||
                                double.IsNaN(r.Left) || double.IsNaN(r.Top) || double.IsNaN(r.Width) || double.IsNaN(r.Height) ||
                                double.IsInfinity(r.Left) || double.IsInfinity(r.Top) || double.IsInfinity(r.Width) || double.IsInfinity(r.Height) ||
                                r.Width < 4 || r.Height < 4)
                            {
                                continue;
                            }
                            double cx = Math.Max(0.0, Math.Min(1.0, ((r.Left + r.Width * 0.5) - b.X) / bw));
                            double cy = Math.Max(0.0, Math.Min(1.0, ((r.Top + r.Height * 0.5) - b.Y) / bh));
                            double x1 = Math.Max(0.0, Math.Min(1.0, (r.Left - b.X) / bw));
                            double y1 = Math.Max(0.0, Math.Min(1.0, (r.Top - b.Y) / bh));
                            double x2 = Math.Max(0.0, Math.Min(1.0, ((r.Left + r.Width) - b.X) / bw));
                            double y2 = Math.Max(0.0, Math.Min(1.0, ((r.Top + r.Height) - b.Y) / bh));
                            string dedup = name + "|" + cx.ToString("0.00", inv) + "|" + cy.ToString("0.00", inv);
                            if (!seen.Add(dedup)) { continue; }
                            if (added > 0) { sb.Append(","); }
                            sb.Append("{\"type\":\"");
                            sb.Append(JsonEscape(ct));
                            sb.Append("\",\"name\":\"");
                            sb.Append(JsonEscape(name));
                            sb.Append("\",\"x\":");
                            sb.Append(cx.ToString("0.000", inv));
                            sb.Append(",\"y\":");
                            sb.Append(cy.ToString("0.000", inv));
                            sb.Append(",\"rect\":[");
                            sb.Append(x1.ToString("0.000", inv));
                            sb.Append(",");
                            sb.Append(y1.ToString("0.000", inv));
                            sb.Append(",");
                            sb.Append(x2.ToString("0.000", inv));
                            sb.Append(",");
                            sb.Append(y2.ToString("0.000", inv));
                            sb.Append("]}");
                            added++;
                        }
                        catch { }
                    }
                }
            }
            catch { }
            sb.Append("],\"count\":");
            sb.Append(added.ToString());
            sb.Append("}");
            return sb.ToString();
        }

        private static bool ForceForegroundWindow(IntPtr hWnd)
        {
            if (hWnd == IntPtr.Zero || IsSensitiveWindow(hWnd))
            {
                return false;
            }
            uint curTid = GetCurrentThreadId();
            IntPtr fg = GetForegroundWindow();
            uint fgPid = 0;
            uint fgTid = (fg != IntPtr.Zero) ? GetWindowThreadProcessId(fg, out fgPid) : 0;
            bool attached = false;
            try
            {
                if (fgTid != 0 && fgTid != curTid)
                {
                    attached = AttachThreadInput(curTid, fgTid, true);
                }
                if (IsIconic(hWnd))
                {
                    ShowWindow(hWnd, SW_RESTORE);
                }
                BringWindowToTop(hWnd);
                return SetForegroundWindow(hWnd);
            }
            catch
            {
                return false;
            }
            finally
            {
                if (attached)
                {
                    try { AttachThreadInput(curTid, fgTid, false); } catch { }
                }
            }
        }

        private static void AppendWindowRectJson(StringBuilder sb, IntPtr hWnd)
        {
            try
            {
                if (hWnd == IntPtr.Zero) { return; }
                RECT r;
                if (!GetWindowRect(hWnd, out r)) { return; }
                Screen[] screens = Screen.AllScreens;
                if (screens == null || screens.Length == 0) { return; }
                Rectangle b = screens[0].Bounds;
                double x1 = Math.Max(0.0, Math.Min(1.0, (double)(r.Left - b.X) / (double)Math.Max(1, b.Width - 1)));
                double y1 = Math.Max(0.0, Math.Min(1.0, (double)(r.Top - b.Y) / (double)Math.Max(1, b.Height - 1)));
                double x2 = Math.Max(0.0, Math.Min(1.0, (double)(r.Right - b.X) / (double)Math.Max(1, b.Width - 1)));
                double y2 = Math.Max(0.0, Math.Min(1.0, (double)(r.Bottom - b.Y) / (double)Math.Max(1, b.Height - 1)));
                System.Globalization.CultureInfo inv = System.Globalization.CultureInfo.InvariantCulture;
                sb.Append(",\"rect\":{\"x1\":");
                sb.Append(x1.ToString("0.000", inv));
                sb.Append(",\"y1\":");
                sb.Append(y1.ToString("0.000", inv));
                sb.Append(",\"x2\":");
                sb.Append(x2.ToString("0.000", inv));
                sb.Append(",\"y2\":");
                sb.Append(y2.ToString("0.000", inv));
                sb.Append("}");
            }
            catch { }
        }

        private static double[][] P(params double[] coords)
        {
            int n = coords.Length / 2;
            double[][] arr = new double[n][];
            for (int i = 0; i < n; i++)
            {
                arr[i] = new double[] { coords[i * 2], coords[i * 2 + 1] };
            }
            return arr;
        }

        private static double[][][] GetVectorGlyph(char ch)
        {
            switch (ch)
            {
                case 'A': return new double[][][] { P(0.0,1.0, 0.5,0.0, 1.0,1.0), P(0.2,0.62, 0.8,0.62) };
                case 'B': return new double[][][] { P(0.0,0.0, 0.0,1.0, 0.72,1.0, 0.95,0.84, 0.95,0.62, 0.72,0.5, 0.0,0.5), P(0.0,0.0, 0.68,0.0, 0.88,0.14, 0.88,0.36, 0.68,0.5) };
                case 'C': return new double[][][] { P(0.95,0.2, 0.72,0.0, 0.28,0.0, 0.05,0.22, 0.05,0.78, 0.28,1.0, 0.72,1.0, 0.95,0.8) };
                case 'D': return new double[][][] { P(0.0,0.0, 0.0,1.0, 0.58,1.0, 0.92,0.76, 0.92,0.24, 0.58,0.0, 0.0,0.0) };
                case 'E': return new double[][][] { P(0.95,0.0, 0.05,0.0, 0.05,1.0, 0.95,1.0), P(0.05,0.5, 0.78,0.5) };
                case 'F': return new double[][][] { P(0.95,0.0, 0.05,0.0, 0.05,1.0), P(0.05,0.5, 0.78,0.5) };
                case 'G': return new double[][][] { P(0.95,0.2, 0.72,0.0, 0.28,0.0, 0.05,0.24, 0.05,0.76, 0.28,1.0, 0.74,1.0, 0.95,0.78, 0.95,0.52, 0.52,0.52) };
                case 'H': return new double[][][] { P(0.05,0.0, 0.05,1.0), P(0.95,0.0, 0.95,1.0), P(0.05,0.5, 0.95,0.5) };
                case 'I': return new double[][][] { P(0.2,0.0, 0.8,0.0), P(0.5,0.0, 0.5,1.0), P(0.2,1.0, 0.8,1.0) };
                case 'J': return new double[][][] { P(0.2,0.0, 0.85,0.0), P(0.65,0.0, 0.65,0.78, 0.45,1.0, 0.2,1.0, 0.05,0.82) };
                case 'K': return new double[][][] { P(0.05,0.0, 0.05,1.0), P(0.95,0.0, 0.05,0.55), P(0.32,0.4, 0.95,1.0) };
                case 'L': return new double[][][] { P(0.05,0.0, 0.05,1.0, 0.95,1.0) };
                case 'M': return new double[][][] { P(0.0,1.0, 0.0,0.0, 0.5,0.58, 1.0,0.0, 1.0,1.0) };
                case 'N': return new double[][][] { P(0.05,1.0, 0.05,0.0, 0.95,1.0, 0.95,0.0) };
                case 'O': return new double[][][] { P(0.5,0.0, 0.85,0.16, 0.95,0.5, 0.85,0.84, 0.5,1.0, 0.15,0.84, 0.05,0.5, 0.15,0.16, 0.5,0.0) };
                case 'P': return new double[][][] { P(0.05,1.0, 0.05,0.0, 0.7,0.0, 0.95,0.18, 0.95,0.38, 0.7,0.55, 0.05,0.55) };
                case 'Q': return new double[][][] { P(0.5,0.0, 0.85,0.16, 0.95,0.5, 0.85,0.84, 0.5,1.0, 0.15,0.84, 0.05,0.5, 0.15,0.16, 0.5,0.0), P(0.6,0.72, 1.0,1.0) };
                case 'R': return new double[][][] { P(0.05,1.0, 0.05,0.0, 0.7,0.0, 0.95,0.18, 0.95,0.38, 0.7,0.54, 0.05,0.54), P(0.52,0.54, 0.95,1.0) };
                case 'S': return new double[][][] { P(0.92,0.16, 0.7,0.0, 0.28,0.0, 0.06,0.18, 0.06,0.36, 0.28,0.48, 0.72,0.54, 0.94,0.68, 0.94,0.84, 0.72,1.0, 0.28,1.0, 0.06,0.84) };
                case 'T': return new double[][][] { P(0.0,0.0, 1.0,0.0), P(0.5,0.0, 0.5,1.0) };
                case 'U': return new double[][][] { P(0.05,0.0, 0.05,0.76, 0.28,1.0, 0.72,1.0, 0.95,0.76, 0.95,0.0) };
                case 'V': return new double[][][] { P(0.0,0.0, 0.5,1.0, 1.0,0.0) };
                case 'W': return new double[][][] { P(0.0,0.0, 0.22,1.0, 0.5,0.45, 0.78,1.0, 1.0,0.0) };
                case 'X': return new double[][][] { P(0.05,0.0, 0.95,1.0), P(0.95,0.0, 0.05,1.0) };
                case 'Y': return new double[][][] { P(0.0,0.0, 0.5,0.5, 1.0,0.0), P(0.5,0.5, 0.5,1.0) };
                case 'Z': return new double[][][] { P(0.05,0.0, 0.95,0.0, 0.05,1.0, 0.95,1.0) };
                case '0': return new double[][][] { P(0.5,0.0, 0.85,0.18, 0.95,0.5, 0.85,0.82, 0.5,1.0, 0.15,0.82, 0.05,0.5, 0.15,0.18, 0.5,0.0), P(0.2,0.82, 0.8,0.18) };
                case '1': return new double[][][] { P(0.22,0.22, 0.52,0.0, 0.52,1.0), P(0.18,1.0, 0.85,1.0) };
                case '2': return new double[][][] { P(0.06,0.22, 0.28,0.0, 0.72,0.0, 0.94,0.2, 0.94,0.4, 0.06,1.0, 0.96,1.0) };
                case '3': return new double[][][] { P(0.08,0.16, 0.3,0.0, 0.72,0.0, 0.92,0.18, 0.92,0.36, 0.68,0.5, 0.36,0.5), P(0.68,0.5, 0.94,0.66, 0.94,0.84, 0.72,1.0, 0.28,1.0, 0.06,0.84) };
                case '4': return new double[][][] { P(0.74,1.0, 0.74,0.0, 0.05,0.68, 0.96,0.68) };
                case '5': return new double[][][] { P(0.92,0.0, 0.12,0.0, 0.08,0.44, 0.7,0.44, 0.94,0.6, 0.94,0.82, 0.72,1.0, 0.26,1.0, 0.06,0.84) };
                case '6': return new double[][][] { P(0.86,0.14, 0.64,0.0, 0.28,0.0, 0.06,0.26, 0.06,0.78, 0.28,1.0, 0.72,1.0, 0.94,0.8, 0.94,0.6, 0.72,0.46, 0.06,0.46) };
                case '7': return new double[][][] { P(0.05,0.0, 0.95,0.0, 0.32,1.0) };
                case '8': return new double[][][] { P(0.5,0.5, 0.18,0.38, 0.12,0.18, 0.32,0.0, 0.68,0.0, 0.88,0.18, 0.82,0.38, 0.5,0.5, 0.14,0.64, 0.08,0.82, 0.28,1.0, 0.72,1.0, 0.92,0.82, 0.86,0.64, 0.5,0.5) };
                case '9': return new double[][][] { P(0.94,0.52, 0.28,0.52, 0.06,0.36, 0.06,0.18, 0.28,0.0, 0.72,0.0, 0.94,0.2, 0.94,0.76, 0.7,1.0, 0.24,1.0, 0.08,0.86) };
                case '!': return new double[][][] { P(0.5,0.0, 0.5,0.72), P(0.5,0.92, 0.5,0.98) };
                case '?': return new double[][][] { P(0.12,0.22, 0.32,0.0, 0.72,0.0, 0.92,0.2, 0.92,0.38, 0.5,0.58, 0.5,0.74), P(0.5,0.92, 0.5,0.98) };
                case '-': return new double[][][] { P(0.15,0.5, 0.85,0.5) };
                case '.': return new double[][][] { P(0.45,0.92, 0.55,0.92, 0.55,1.0, 0.45,1.0, 0.45,0.92) };
                case '+': return new double[][][] { P(0.12,0.5, 0.88,0.5), P(0.5,0.16, 0.5,0.84) };
                case '/': return new double[][][] { P(0.88,0.0, 0.12,1.0) };
                case ':': return new double[][][] { P(0.5,0.28, 0.5,0.36), P(0.5,0.74, 0.5,0.82) };
                case '\'': return new double[][][] { P(0.5,0.0, 0.45,0.26) };
                default: return null;
            }
        }
    }
}
'@

try {
    Add-Type -TypeDefinition $code -ReferencedAssemblies System.Drawing, System.Windows.Forms, System.Net, System.Web.Extensions, UIAutomationClient, UIAutomationTypes, WindowsBase -ErrorAction Stop
} catch {
    Write-AgentLog ("ERROR Add-Type failed: " + $_.Exception.Message)
    exit 1
}

Write-AgentLog ("Starting agent on port " + $Port)
$exitCode = [LiveTalkScreenAgent.Agent]::Run($token, $Port, $LogPath)
Write-AgentLog ("Agent exited with code " + $exitCode)
exit $exitCode