using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

// start-minimized.exe [options] <program> [arguments]
// Starts a program with its window minimized, without showing any window of its own (it is not a console application).
// Options:
//   /show:N             ShowWindow mode for the launched program (default 7 = SW_SHOWMINNOACTIVE).
//   /title:X            initial console title; conhost uses it to read the settings in HKCU\Console\X.
//   /return-focus:MS    watches for MS milliseconds: if the newly created console keeps the focus while minimized
//                       or hidden (it happens when it is launched from Task Scheduler, even when "no activate" is
//                       requested), it hands the focus back to the window that had it.
//   /method:N           how to hand it back: 0 = SetForegroundWindow and, if that is not enough, hide the console and
//                       minimize it again (default); 1 = only the first; 2 = only the second.
//   /debug:PATH         writes what it is doing to PATH (no spaces).
// Used by the scheduled task "docker-vm - panel" to open the panel of the Docker VM.
// Compiled with the .NET Framework csc.exe that ships with Windows.
static class StartMinimized
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct STARTUPINFO
    {
        public int cb; public string lpReserved; public string lpDesktop; public string lpTitle;
        public int dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags;
        public short wShowWindow, cbReserved2;
        public IntPtr lpReserved2, hStdInput, hStdOutput, hStdError;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct PROCESS_INFORMATION { public IntPtr hProcess, hThread; public int dwProcessId, dwThreadId; }

    delegate bool EnumProc(IntPtr h, IntPtr l);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CreateProcess(string app, StringBuilder cmd, IntPtr pa, IntPtr ta, bool inherit, uint flags,
                                     IntPtr env, string dir, ref STARTUPINFO si, out PROCESS_INFORMATION pi);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr l);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] static extern bool IsWindow(IntPtr h);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr h);
    [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr h, int cmd);
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("winmm.dll")] static extern int timeBeginPeriod(int p);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct PROCESSENTRY32
    {
        public uint dwSize, cntUsage, th32ProcessID; public IntPtr th32DefaultHeapID;
        public uint th32ModuleID, cntThreads, th32ParentProcessID; public int pcPriClassBase; public uint dwFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string szExeFile;
    }
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr CreateToolhelp32Snapshot(uint flags, uint pid);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool Process32FirstW(IntPtr snap, ref PROCESSENTRY32 e);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool Process32NextW(IntPtr snap, ref PROCESSENTRY32 e);

    // Does the window belong to what we launched? A console is listed under the program running inside conhost,
    // so the launched process or any of its descendants counts. This avoids touching other programs' consoles.
    static bool IsOurs(IntPtr window, uint launched)
    {
        uint pid;
        if (GetWindowThreadProcessId(window, out pid) == 0 || pid == 0) return false;
        if (pid == launched) return true;
        var parents = new Dictionary<uint, uint>();
        IntPtr snap = CreateToolhelp32Snapshot(0x2, 0); // TH32CS_SNAPPROCESS
        if (snap == new IntPtr(-1)) return false;
        try
        {
            var e = new PROCESSENTRY32();
            e.dwSize = (uint)Marshal.SizeOf(typeof(PROCESSENTRY32));
            if (Process32FirstW(snap, ref e))
            {
                do { parents[e.th32ProcessID] = e.th32ParentProcessID; } while (Process32NextW(snap, ref e));
            }
        }
        finally { CloseHandle(snap); }
        uint current = pid;
        for (int i = 0; i < 6; i++)
        {
            uint parent;
            if (!parents.TryGetValue(current, out parent) || parent == 0) return false;
            if (parent == launched) return true;
            current = parent;
        }
        return false;
    }

    const string ConsoleClass = "ConsoleWindowClass";
    static string debugPath;
    static readonly Stopwatch clock = Stopwatch.StartNew();

    static void Log(string m)
    {
        if (debugPath == null) return;
        try { System.IO.File.AppendAllText(debugPath, clock.ElapsedMilliseconds.ToString().PadLeft(5) + " ms  " + m + Environment.NewLine); } catch { }
    }

    static string ClassOf(IntPtr h) { var c = new StringBuilder(64); GetClassName(h, c, 64); return c.ToString(); }
    static string Describe(IntPtr h)
    {
        if (h == IntPtr.Zero) return "(none)";
        var t = new StringBuilder(80); GetWindowText(h, t, 80);
        return ClassOf(h) + " '" + t + "'" + (IsWindowVisible(h) ? "" : " hidden") + (IsIconic(h) ? " minimized" : "");
    }

    static HashSet<IntPtr> Consoles()
    {
        var r = new HashSet<IntPtr>();
        EnumWindows(delegate (IntPtr h, IntPtr l) { if (ClassOf(h) == ConsoleClass) r.Add(h); return true; }, IntPtr.Zero);
        return r;
    }

    static int Main()
    {
        // Everything after the name of this executable and its options is passed on unchanged as the command line.
        string cl = Environment.CommandLine;
        int i;
        if (cl.Length > 0 && cl[0] == '"') { i = cl.IndexOf('"', 1); i = i < 0 ? cl.Length : i + 1; }
        else { i = cl.IndexOf(' '); if (i < 0) i = cl.Length; }
        string rest = cl.Substring(i).TrimStart();

        short showMode = 7;
        string title = null;
        int returnFocusMs = 0, method = 0;
        while (rest.StartsWith("/"))
        {
            int end = rest.IndexOf(' ');
            if (end < 0) end = rest.Length;
            string option = rest.Substring(0, end);
            int colon = option.IndexOf(':');
            string name = colon < 0 ? option : option.Substring(0, colon), value = colon < 0 ? "" : option.Substring(colon + 1);
            if (name == "/show") { short v; if (short.TryParse(value, out v)) showMode = v; } // a non-numeric value must not leave it hidden
            else if (name == "/title") title = value;
            else if (name == "/return-focus") int.TryParse(value, out returnFocusMs);
            else if (name == "/method") int.TryParse(value, out method);
            else if (name == "/debug") debugPath = value;
            else break; // not one of our options: the program starts here
            rest = rest.Substring(end).TrimStart();
        }
        if (rest.Length == 0) return 1;

        timeBeginPeriod(1);
        IntPtr previous = GetForegroundWindow();
        var previousConsoles = returnFocusMs > 0 ? Consoles() : new HashSet<IntPtr>();
        Log("window with focus before launching: " + Describe(previous));

        var si = new STARTUPINFO();
        si.cb = Marshal.SizeOf(typeof(STARTUPINFO));
        si.dwFlags = 0x1;          // STARTF_USESHOWWINDOW
        si.wShowWindow = showMode; // 7 = SW_SHOWMINNOACTIVE: minimized and not activated
        if (title != null) si.lpTitle = title;
        PROCESS_INFORMATION pi;
        if (!CreateProcess(null, new StringBuilder(rest), IntPtr.Zero, IntPtr.Zero, false, 0, IntPtr.Zero, null, ref si, out pi))
            return Marshal.GetLastWin32Error();
        uint launched = (uint)pi.dwProcessId;
        CloseHandle(pi.hThread);
        // The process handle is kept until the end: while it exists, Windows does not reuse its ID.
        Log("launched: " + rest);

        IntPtr lastForeground = previous;
        int handBacks = 0;
        while (clock.ElapsedMilliseconds < returnFocusMs && handBacks < 6)
        {
            IntPtr fg = GetForegroundWindow();
            if (fg != lastForeground) { Log("focus -> " + Describe(fg)); lastForeground = fg; }

            // The new console has the focus without being on screen: the keyboard would keep typing into it.
            // If the user opens it on purpose from the taskbar it is no longer minimized and is left alone.
            if (fg != IntPtr.Zero && fg != previous && !previousConsoles.Contains(fg) && ClassOf(fg) == ConsoleClass
                && (IsIconic(fg) || !IsWindowVisible(fg)) && IsOurs(fg, launched))
            {
                bool resolved = false;
                if (method != 2 && previous != IntPtr.Zero && IsWindow(previous))
                {
                    bool r = SetForegroundWindow(previous);
                    Thread.Sleep(1);
                    resolved = GetForegroundWindow() != fg;
                    Log("SetForegroundWindow(previous window) = " + r + "; resolved = " + resolved);
                }
                if (!resolved && method != 1)
                {
                    ShowWindow(fg, 0); // hiding the active window makes Windows activate the next one (the one in use)
                    ShowWindow(fg, 7);
                    Thread.Sleep(1);
                    Log("hide and minimize again; focus now: " + Describe(GetForegroundWindow()));
                }
                handBacks++;
            }
            Thread.Sleep(1);
        }
        CloseHandle(pi.hProcess);
        Log("end");
        return 0;
    }
}
