using System;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Runtime.CompilerServices;
using System.Text;
using System.Threading;

// check-running.exe [/panel-mutex:NAME]
// SSH runs it before every docker command (Match ... exec in ~/.ssh/config). It answers the usual case by itself: the VM
// is already running, it answers and its panel is open -> exit code 0. In any other case, or at the slightest doubt, it
// runs scripts\docker-vm.ps1 start, which decides everything else (start the VM, open the panel, wait for a shutdown to
// finish, refuse during an upgrade), and returns its exit code.
// It exists because of the cost: starting PowerShell just to see that the VM was running took about 0.3 s of CPU per
// docker command, most of what the whole command used. Keep it small: nothing that loads more of the .NET Framework
// (LINQ, Regex, JSON) on the usual path, and no decision here that docker-vm.ps1 does not take in the same way.
// /panel-mutex:NAME is for the tests, so that they do not depend on the real panel.
// Compiled with the .NET Framework csc.exe that ships with Windows (C# 5). ASCII only.
static class CheckRunning
{
    static int Main(string[] args)
    {
        string mutex = @"Local\docker-vm-monitor";   // same name as in panel\Program.cs and docker-vm.ps1
        foreach (string a in args) if (a.StartsWith("/panel-mutex:", StringComparison.Ordinal)) mutex = a.Substring(13);
        bool ready;
        try { ready = IsReady(mutex); } catch { ready = false; }
        return ready ? 0 : RunScript();
    }

    // The fast path of "docker-vm.ps1 start", in the same order.
    static bool IsReady(string mutex)
    {
        string data = Path.Combine(Environment.GetEnvironmentVariable("LOCALAPPDATA"), "docker-vm");
        // An Ubuntu upgrade or a Windows session that is ending: the script checks whether the marker still counts, and deletes
        // it if it does not, so these two never stay behind.
        if (File.Exists(Path.Combine(data, "upgrading.txt")) || File.Exists(Path.Combine(data, "session-ending.txt"))) return false;
        if (IsStopping(Path.Combine(data, "stopping.txt"))) return false;

        string json = File.ReadAllText(Path.Combine(data, "config.json"), Encoding.UTF8);
        string vmx = JsonString(json, "vmx"), ip = JsonString(json, "ip");
        if (string.IsNullOrEmpty(vmx) || string.IsNullOrEmpty(ip)) return false;
        // VMware keeps .lck folders next to the .vmx while the VM is running.
        if (Directory.GetFileSystemEntries(Path.GetDirectoryName(vmx), "*.lck").Length == 0) return false;

        Mutex panel;
        if (!Mutex.TryOpenExisting(mutex, out panel)) return false;   // the panel is not open: the script opens it
        panel.Dispose();
        return Answers(ip);
    }

    // The marker of a requested shutdown counts for 150 s and stays there afterwards, so its age has to be looked at.
    static bool IsStopping(string marker)
    {
        if (!File.Exists(marker)) return false;
        long ticks;
        long.TryParse(File.ReadAllText(marker).Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out ticks);
        return DateTime.UtcNow.Ticks - ticks < TimeSpan.TicksPerSecond * 150;
    }

    static bool Answers(string ip)
    {
        using (Socket s = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp))
        {
            IAsyncResult r = s.BeginConnect(new IPEndPoint(IPAddress.Parse(ip), 22), null, null);
            return r.AsyncWaitHandle.WaitOne(300) && s.Connected;
        }
    }

    // Value of a text property of config.json, a flat object written by ConvertTo-Json or by the panel. null if it is not
    // there or is not understood (then the script, which has a real parser, takes over).
    static string JsonString(string json, string name)
    {
        int i = json.IndexOf("\"" + name + "\"", StringComparison.Ordinal);
        if (i < 0) return null;
        i += name.Length + 2;
        while (i < json.Length && (json[i] == ':' || char.IsWhiteSpace(json[i]))) i++;
        if (i >= json.Length || json[i] != '"') return null;
        StringBuilder value = new StringBuilder();
        for (i++; i < json.Length; i++)
        {
            char c = json[i];
            if (c == '"') return value.ToString();
            if (c != '\\') { value.Append(c); continue; }
            if (++i >= json.Length) return null;
            c = json[i];
            if (c == '\\' || c == '/' || c == '"') value.Append(c);
            else if (c == 'u' && i + 4 < json.Length)
            {
                value.Append((char)int.Parse(json.Substring(i + 1, 4), NumberStyles.HexNumber, CultureInfo.InvariantCulture));
                i += 4;
            }
            else return null;
        }
        return null;
    }

    // Not inlined, so that the usual path does not even load what it needs.
    [MethodImpl(MethodImplOptions.NoInlining)]
    static int RunScript()
    {
        try
        {
            string root = Path.GetDirectoryName(AppDomain.CurrentDomain.BaseDirectory.TrimEnd('\\'));
            string script = Path.Combine(root, @"scripts\docker-vm.ps1");
            // Full path: with just "powershell.exe", Windows would look first in the folder docker is called from.
            string powershell = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
            ProcessStartInfo psi = new ProcessStartInfo(powershell,
                "-NoProfile -NonInteractive -ExecutionPolicy Bypass -OutputFormat Text -File \"" + script + "\" start");
            psi.UseShellExecute = false;   // same console and same error output: its messages reach whoever ran docker
            using (Process p = Process.Start(psi)) { p.WaitForExit(); return p.ExitCode; }
        }
        catch (Exception e) { Console.Error.WriteLine("docker-vm: " + e.Message); return 1; }
    }
}
