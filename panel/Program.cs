// VirtualDockerLab: panel for the Docker VM (docker-vm).
// It opens minimized in the classic console (conhost) every time the VM starts (docker-vm.ps1 launches it through the
// scheduled task "docker-vm - panel"). It shows the containers, their activity, their log, processes, resource usage
// and details. Ctrl+C in the menu shuts the VM down (it asks first if containers are running); closing the window
// shuts it down without asking; if the VM is shut down some other way, the panel says so and closes.
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Net.Http;
using Spectre.Console;
using Spectre.Console.Rendering;

namespace PanelDockerVm;

/// <summary>
/// Configuration. What is specific to each machine (where vmrun.exe is and which VM it is) is read from
/// %LOCALAPPDATA%\docker-vm\config.json, written by install.ps1. That folder also holds the panel's log and the
/// window position.
/// </summary>
static class Config
{
    public static readonly string DataFolder = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "docker-vm");
    public static readonly string ConfigFile = Path.Combine(DataFolder, "config.json");
    public static readonly string Vmrun = @"C:\Program Files\VMware\VMware Workstation\vmrun.exe";
    public static readonly string Vmx = "";
    public const string Host = "ssh://docker-vm-panel";   // SSH alias without automatic start (the VM is already running)
    public static readonly string LogFile = Path.Combine(DataFolder, "panel.log");
    public const string MutexName = @"Local\docker-vm-monitor";
    public static readonly string WindowFile = Path.Combine(DataFolder, "window.txt");   // where the window was last time

    /// <summary>Folder where the project (the repository) is installed.</summary>
    public static readonly string InstallDir = "";
    /// <summary>GitHub repository (owner/name) where the panel looks for a new version.</summary>
    public static readonly string Repository = "Giaanc/VirtualDockerLab";
    public static readonly bool CheckForUpdates = true;
    /// <summary>Installed version according to config.json (null in installs made before it was saved there).</summary>
    public static readonly string? Version;
    /// <summary>Alternative address of the VERSION file (for testing or for your own copies of the repository).</summary>
    public static readonly string? VersionUrl;
    /// <summary>Two-letter code of the language saved in config.json; null means English, the default.</summary>
    public static readonly string? Language;

    /// <summary>Why the configuration could not be used; null if it is fine.</summary>
    public static readonly string? Error;

    static Config()
    {
        try
        {
            Directory.CreateDirectory(DataFolder);
            using var doc = JsonDocument.Parse(File.ReadAllText(ConfigFile));
            var root = doc.RootElement;
            // A value of another type in an optional key must not stop the panel from starting: it is ignored.
            string? ReadString(string key) => root.TryGetProperty(key, out var v) && v.ValueKind == JsonValueKind.String && v.GetString() is { Length: > 0 } s ? s : null;
            // Installs made with 1.0.0 have the Spanish key names: the old key is read when the new one is absent.
            string KeyOrOld(string key, string oldKey) => root.TryGetProperty(key, out _) ? key : oldKey;
            Vmrun = ReadString("vmrun") ?? Vmrun;
            Vmx = ReadString("vmx") ?? Vmx;
            InstallDir = ReadString(KeyOrOld("installDir", "instalacion")) ?? InstallDir;
            Repository = ReadString(KeyOrOld("repository", "repositorio")) ?? Repository;
            VersionUrl = ReadString(KeyOrOld("versionUrl", "urlVersion"));
            Version = ReadString("version");
            Language = ReadString("language");
            string updatesKey = KeyOrOld("checkForUpdates", "buscarActualizaciones");
            if (root.TryGetProperty(updatesKey, out var b) && (b.ValueKind == JsonValueKind.False || string.Equals(ReadString(updatesKey), "false", StringComparison.OrdinalIgnoreCase)))
                CheckForUpdates = false;
            if (Vmx.Length == 0) Error = I18n.T("{0} is missing from {1} (the path of the VM's .vmx file).", "\"vmx\"", ConfigFile);
            else if (!File.Exists(Vmrun)) Error = I18n.T("vmrun.exe was not found at {0}. Check {1} in {2}.", Vmrun, "\"vmrun\"", ConfigFile);
        }
        catch (FileNotFoundException) { Error = I18n.T("{0} is missing. Run install.ps1.", ConfigFile); }
        catch (Exception e) { Error = I18n.T("Could not read {0}: {1}", ConfigFile, e.Message); }
    }

    /// <summary>
    /// Saves in config.json the language chosen in the panel; the scripts read it from there too. The file is
    /// replaced in one step, because the script that runs before every docker command may be reading it right now.
    /// Returns null if it went well, or the reason if it did not.
    /// </summary>
    public static string? SaveLanguage(string code)
    {
        try
        {
            var root = JsonNode.Parse(File.ReadAllText(ConfigFile)) as JsonObject ?? throw new InvalidDataException(ConfigFile);
            root["language"] = code;
            string text = root.ToJsonString(new JsonSerializerOptions { WriteIndented = true, Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping }) + "\r\n";
            string temporary = ConfigFile + ".new";
            // With a BOM, like the installer writes it, so that Windows PowerShell 5.1 reads paths with accents right.
            File.WriteAllText(temporary, text, new UTF8Encoding(true));
            File.Move(temporary, ConfigFile, true);
            return null;
        }
        catch (Exception e) { return e.Message; }
    }
}

/// <summary>
/// Translation of the texts the user reads. English is the source language and lives in the code; another language is
/// a flat JSON table { "English text": "translated text" } in lang\&lt;code&gt;.json inside the installation folder.
/// The language comes from VDL_LANG, else from "language" in config.json, else from Windows. A missing or broken
/// table, or a missing entry, simply shows the English text.
/// </summary>
static class I18n
{
    static readonly object _gate = new();
    static volatile Dictionary<string, string>? _table;
    static volatile bool _loaded;

    /// <summary>Code of the language in use: "en" when no table was found for the one that was asked for.</summary>
    public static string Current { get; private set; } = "en";

    // English is the default. The language is the one in VDL_LANG, else the one saved in config.json (chosen in the
    // panel with F2, or with install.ps1 -Language), else English: it does not follow the language of Windows.
    // The first use can happen inside Config's static constructor (to word its error): by then the Config fields
    // read here already have their values.
    static void EnsureLoaded()
    {
        if (_loaded) return;
        lock (_gate)
        {
            if (_loaded) return;
            string? code = Environment.GetEnvironmentVariable("VDL_LANG");
            if (string.IsNullOrWhiteSpace(code)) code = Config.Language;
            Use(code);
            _loaded = true;
        }
    }

    static void Use(string? code)
    {
        Dictionary<string, string>? table = null;
        string current = "en";
        try
        {
            code = (code ?? "").Trim().ToLowerInvariant();
            // Only a plain language code: it becomes part of a file path.
            if (code != "en" && Regex.IsMatch(code, "^[a-z]{2,3}$") && Config.InstallDir.Length > 0)
            {
                string file = Path.Combine(Config.InstallDir, "lang", code + ".json");
                if (File.Exists(file))
                {
                    using var doc = JsonDocument.Parse(File.ReadAllText(file));
                    table = new Dictionary<string, string>(StringComparer.Ordinal);
                    foreach (var entry in doc.RootElement.EnumerateObject())
                        if (entry.Value.ValueKind == JsonValueKind.String) table[entry.Name] = entry.Value.GetString()!;
                    current = code;
                }
            }
        }
        catch { table = null; current = "en"; }
        _table = table;
        Current = current;
    }

    /// <summary>Switches to another language at once (the language list of the panel). A code without a table means English.</summary>
    public static void SetLanguage(string code)
    {
        lock (_gate) { Use(code); _loaded = true; }
    }

    /// <summary>English plus every language that has a table in the lang folder of the installation.</summary>
    public static List<string> Available()
    {
        var codes = new List<string> { "en" };
        try
        {
            if (Config.InstallDir.Length > 0)
                codes.AddRange(Directory.GetFiles(Path.Combine(Config.InstallDir, "lang"), "*.json")
                    .Select(f => Path.GetFileNameWithoutExtension(f).ToLowerInvariant())
                    .Where(c => c != "en" && Regex.IsMatch(c, "^[a-z]{2,3}$"))
                    .OrderBy(c => c, StringComparer.Ordinal));
        }
        catch { }
        return codes;
    }

    /// <summary>The name a language gives itself ("Español", "Deutsch"); its code if Windows does not know it.</summary>
    public static string NativeName(string code)
    {
        try
        {
            string name = CultureInfo.GetCultureInfo(code).NativeName;
            return name.Length > 0 ? char.ToUpper(name[0], CultureInfo.InvariantCulture) + name[1..] : code;
        }
        catch { return code; }
    }

    /// <summary>
    /// The text in the user's language (the English text itself when there is no translation), with {0}, {1}...
    /// replaced by the arguments when there are any. Never throws: a translation with a broken placeholder is shown
    /// without formatting.
    /// </summary>
    public static string T(string text, params object?[] args)
    {
        string s = text;
        try { EnsureLoaded(); if (_table is { } table && table.TryGetValue(text, out var translated)) s = translated; } catch { }
        if (args == null || args.Length == 0) return s;
        try { return string.Format(CultureInfo.CurrentCulture, s, args); }
        catch { return s; }
    }
}

/// <summary>Who makes the project and where to find them: what the About view (F1) shows.</summary>
static class About
{
    public const string Author = "Giaanc";
    public const string Web = "https://giaanc.cl/";
    public const string GitHub = "https://github.com/Giaanc";
    public const string KoFi = "https://ko-fi.com/giaanc";
    public const string Contact = "contacto@giaanc.cl";
    public static string Project => "https://github.com/" + Config.Repository;

    /// <summary>Opens an address with the default browser. It takes the focus, which is what the user asked for.</summary>
    public static bool Open(string url)
    {
        try { Process.Start(new ProcessStartInfo(url) { UseShellExecute = true })?.Dispose(); return true; }
        catch { return false; }
    }
}

/// <summary>
/// New version notice. At most once a day the VERSION file published in the repository is read and compared with the
/// one in the installed folder. It only notifies: updating is the user's decision (U key, or update.ps1).
/// It is turned off with "checkForUpdates": false in config.json.
/// </summary>
static class UpdateCheck
{
    static string CacheFile => Path.Combine(Config.DataFolder, "update-check.json");

    // Always with three components: for System.Version, 1.1.0 is greater than 1.1.
    static Version? Parse(string? text) =>
        text != null && Regex.IsMatch(text.Trim(), @"^\d+(\.\d+){1,3}$") && Version.TryParse(text.Trim(), out var v)
            ? new Version(v.Major, v.Minor, Math.Max(0, v.Build)) : null;

    public static Version? Installed()
    {
        // config.json says what is installed; the VERSION file of the code only counts if config.json does not have it.
        if (Parse(Config.Version) is { } v) return v;
        try { return Config.InstallDir.Length == 0 ? null : Parse(File.ReadLines(Path.Combine(Config.InstallDir, "VERSION")).FirstOrDefault()); }
        catch { return null; }
    }

    /// <summary>
    /// Returns the published version if it is newer than the installed one, "" if it is not, and null if it could not be
    /// found out (no network, for example): in that case whatever was already known is kept.
    /// </summary>
    public static string? Check()
    {
        if (!Config.CheckForUpdates) return "";
        var local = Installed();
        if (local == null) return null;
        Version? remote = null;
        try
        {
            // What was checked in the last 24 h still holds; this way there is no request every time the panel opens.
            using var doc = JsonDocument.Parse(File.ReadAllText(CacheFile));
            var root = doc.RootElement;
            if (DateTime.TryParse(root.GetProperty("checked").GetString(), CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out var when)
                && DateTime.UtcNow - when.ToUniversalTime() is var age && age >= TimeSpan.Zero && age.TotalHours < 24)
                remote = Parse(root.GetProperty("published").GetString());
        }
        catch { }
        if (remote == null)
        {
            try
            {
                string url = Config.VersionUrl ?? $"https://raw.githubusercontent.com/{Config.Repository}/main/VERSION";
                using var http = new HttpClient { Timeout = TimeSpan.FromSeconds(6) };
                remote = Parse(http.GetStringAsync(url).GetAwaiter().GetResult().Split('\n')[0]);
                if (remote != null)
                    File.WriteAllText(CacheFile, JsonSerializer.Serialize(new Dictionary<string, string> { ["checked"] = DateTime.UtcNow.ToString("o", CultureInfo.InvariantCulture), ["published"] = remote.ToString() }));
            }
            catch { }
        }
        if (remote == null) return null;
        return remote > local ? remote.ToString() : "";
    }

    /// <summary>Opens update.ps1 in its own window. Returns false if it could not.</summary>
    public static bool OpenUpdater()
    {
        try
        {
            string script = Path.Combine(Config.InstallDir, "update.ps1");
            if (!File.Exists(script)) return false;
            string ps = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
            Process.Start(new ProcessStartInfo(ps, $"-NoProfile -ExecutionPolicy Bypass -File \"{script}\" -Pause") { UseShellExecute = true })?.Dispose();
            return true;
        }
        catch { return false; }
    }
}

/// <summary>
/// Brings the files the project keeps inside the VM up to date with the installed version, by running
/// scripts\sync-vm.ps1 -IfNeeded -Quiet. cloud-init writes those files only when a VM is created, so without this a
/// later version of the project would never reach a VM that already exists. The panel is what lives for as long as
/// the VM is on, which is why it is the one that checks, every time it opens.
/// </summary>
static class VmFiles
{
    public enum Result { Current, Updated, Failed }

    public static Result Sync()
    {
        try
        {
            string script = Path.Combine(Config.InstallDir, "scripts", "sync-vm.ps1");
            if (Config.InstallDir.Length == 0 || !File.Exists(script)) return Result.Current;
            string ps = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
            var psi = new ProcessStartInfo(ps)
            {
                UseShellExecute = false, CreateNoWindow = true,
                RedirectStandardOutput = true, RedirectStandardError = true,
            };
            foreach (var a in new[] { "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", script, "-IfNeeded", "-Quiet" }) psi.ArgumentList.Add(a);
            using var p = Process.Start(psi)!;
            ChildProcesses.Add(p);
            try
            {
                var stdout = p.StandardOutput.ReadToEndAsync();
                var stderr = p.StandardError.ReadToEndAsync();
                // Long enough for a package that a new version needs to be downloaded and installed. If it is not, the
                // installation goes on inside the VM anyway and the next attempt finds it done.
                if (!p.WaitForExit(600_000))
                {
                    try { p.Kill(true); } catch { }
                    PanelLog.Write(I18n.T("The files inside the VM could not be brought up to date (code {0}): {1}", -1, I18n.T("timed out")));
                    return Result.Failed;
                }
                p.WaitForExit();
                // With -Quiet the script prints one line for programs: result=current, result=updated written=N removed=N...
                string line = Formatting.StripAnsi((stdout.Result.Split('\n').LastOrDefault(l => l.StartsWith("result=", StringComparison.Ordinal)) ?? "").Trim());
                if (p.ExitCode == 0) return Result.Current;
                if (p.ExitCode == 3)
                {
                    PanelLog.Write(I18n.T("The files inside the VM were brought up to date ({0}).", line));
                    return Result.Updated;
                }
                PanelLog.Write(I18n.T("The files inside the VM could not be brought up to date (code {0}): {1}", p.ExitCode, line.Length > 0 ? line : Formatting.StripAnsi(stderr.Result.Trim())));
                return Result.Failed;
            }
            finally { ChildProcesses.Remove(p); }
        }
        catch (Exception e)
        {
            PanelLog.Write(I18n.T("The files inside the VM could not be brought up to date (code {0}): {1}", -1, e.Message));
            return Result.Failed;
        }
    }
}

static class PanelLog
{
    static readonly object Sync = new();
    public static void Write(string message)
    {
        lock (Sync)
        {
            try
            {
                var fi = new FileInfo(Config.LogFile);
                if (fi.Exists && fi.Length > 1_048_576) File.WriteAllText(Config.LogFile, "");
                File.AppendAllText(Config.LogFile, $"{DateTime.Now:yyyy-MM-dd HH:mm:ss} {message}{Environment.NewLine}");
            }
            catch { }
        }
    }
}

/// <summary>Process whose output (standard and error) piles up in a queue, line by line.</summary>
sealed class StreamingProcess : IDisposable
{
    readonly Process _process;
    public readonly ConcurrentQueue<(bool Err, string Line)> Lines = new();
    public bool IsAlive { get { try { return !_process.HasExited; } catch { return false; } } }
    volatile bool _stdoutDone, _stderrDone;
    /// <summary>true when the process has ended and all of its output has been delivered (having ended is not enough).</summary>
    public bool Drained => _stdoutDone && _stderrDone;
    public int? ExitCode { get { try { return _process.HasExited ? _process.ExitCode : null; } catch { return null; } } }

    public StreamingProcess(string exe, IEnumerable<string> args)
    {
        var psi = new ProcessStartInfo(exe)
        {
            UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardOutput = true, RedirectStandardError = true,
            StandardOutputEncoding = Encoding.UTF8, StandardErrorEncoding = Encoding.UTF8,
        };
        foreach (var arg in args) psi.ArgumentList.Add(arg);
        _process = new Process { StartInfo = psi };
        _process.OutputDataReceived += (_, e) => { if (e.Data != null) Lines.Enqueue((false, e.Data)); else _stdoutDone = true; };
        _process.ErrorDataReceived += (_, e) => { if (e.Data != null) Lines.Enqueue((true, e.Data)); else _stderrDone = true; };
        _process.Start();
        ChildProcesses.Add(_process);
        _process.BeginOutputReadLine();
        _process.BeginErrorReadLine();
    }

    public void Dispose()
    {
        ChildProcesses.Remove(_process);
        try { if (!_process.HasExited) _process.Kill(true); } catch { }
        try { _process.Dispose(); } catch { }
    }
}

/// <summary>
/// The docker processes (and their ssh) the panel has open. On exit they are all closed: they run without a console,
/// so closing the window does not reach them and they would be left hanging on a VM that is shutting down.
/// </summary>
static class ChildProcesses
{
    static readonly ConcurrentDictionary<int, Process> _alive = new();
    public static void Add(Process p) { try { _alive[p.Id] = p; } catch { } }
    public static void Remove(Process p) { try { _alive.TryRemove(p.Id, out _); } catch { } }
    public static void KillAll()
    {
        // Each one is removed by its key: a Clear() at the end would remove, without closing them, any added meanwhile.
        foreach (var pair in _alive.ToArray())
        {
            try { if (!pair.Value.HasExited) pair.Value.Kill(true); } catch { }
            _alive.TryRemove(pair.Key, out _);
        }
    }
}

/// <summary>A clock that only moves forward: for deadlines and waits, which must not notice a change of the system time.</summary>
static class Clock
{
    static readonly DateTime _start = DateTime.UtcNow;
    static readonly Stopwatch _sw = Stopwatch.StartNew();
    public static DateTime Now => _start + _sw.Elapsed;
}

static class Docker
{
    public static readonly string Exe = FindInPath("docker.exe") ?? "docker";

    static string? FindInPath(string name)
    {
        foreach (var dir in (Environment.GetEnvironmentVariable("PATH") ?? "").Split(';', StringSplitOptions.RemoveEmptyEntries))
        {
            try { var f = Path.Combine(dir.Trim(), name); if (File.Exists(f)) return f; } catch { }
        }
        return null;
    }

    static IEnumerable<string> Args(string[] a) => new[] { "-H", Config.Host }.Concat(a);

    public static (int Code, string Output, string Error) Run(int timeoutMs, params string[] a)
    {
        var psi = new ProcessStartInfo(Exe)
        {
            UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardOutput = true, RedirectStandardError = true,
            StandardOutputEncoding = Encoding.UTF8, StandardErrorEncoding = Encoding.UTF8,
        };
        foreach (var arg in Args(a)) psi.ArgumentList.Add(arg);
        Process? p = null;
        try
        {
            p = Process.Start(psi)!;
            ChildProcesses.Add(p);
            var stdout = p.StandardOutput.ReadToEndAsync();
            var stderr = p.StandardError.ReadToEndAsync();
            if (!p.WaitForExit(timeoutMs)) { try { p.Kill(true); } catch { } return (-1, "", I18n.T("timed out")); }
            p.WaitForExit();
            return (p.ExitCode, stdout.Result, stderr.Result);
        }
        catch (Exception ex) { return (-1, "", ex.Message); }
        finally { if (p != null) { ChildProcesses.Remove(p); try { p.Dispose(); } catch { } } }
    }

    public static StreamingProcess Follow(params string[] a) => new(Exe, Args(a));
}

static class Vm
{
    /// <summary>
    /// false only if vmrun answered properly and the VM is not in its list. When in any doubt (vmrun fails, does not
    /// answer or answers something odd) it returns true: one panel too many is better than a running VM without a panel.
    /// </summary>
    public static bool IsRunning()
    {
        try
        {
            var psi = new ProcessStartInfo(Config.Vmrun, "-T ws list") { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true };
            using var p = Process.Start(psi)!;
            var output = p.StandardOutput.ReadToEndAsync();
            if (!p.WaitForExit(10_000)) { try { p.Kill(true); } catch { } return true; }
            p.WaitForExit();
            string s = output.Result;
            if (p.ExitCode != 0 || !s.Contains("Total running VMs", StringComparison.OrdinalIgnoreCase)) return true;
            var paths = s.Split('\n').Select(l => l.Trim()).Where(l => l.Length > 0 && !l.StartsWith("Total running VMs", StringComparison.OrdinalIgnoreCase)).ToList();
            // A listed path that does not exist as read is a path with letters the console could not represent:
            // it could be ours, so it counts as running.
            return paths.Any(l => SamePath(l, Config.Vmx)) || paths.Any(l => !File.Exists(l));
        }
        catch { return true; }
    }

    /// <summary>
    /// Compares two paths ignoring case and treating any run of non-ASCII letters as equal: vmrun writes the path in an
    /// encoding that need not be this console's, and a misread accent must not make a running VM look stopped.
    /// </summary>
    public static bool SamePath(string a, string b)
    {
        static string Normalize(string x)
        {
            x = x.Trim().Trim('"');
            if (x.Length == 0) return "";
            try { x = Path.GetFullPath(x); } catch { }
            return Regex.Replace(x.Replace('/', '\\').TrimEnd('\\').ToLowerInvariant(), @"[^\x00-\x7F]+", "?");
        }
        string na = Normalize(a);
        return na.Length > 0 && na == Normalize(b);
    }

    static string StoppingMarker => Path.Combine(Config.DataFolder, "stopping.txt");
    public static void DeleteStoppingMarker() { try { File.Delete(StoppingMarker); } catch { } }

    /// <summary>Asks VMware for an orderly shutdown. Returns the vmrun process (or null) so that a failure can be seen.</summary>
    public static Process? RequestShutdown()
    {
        // Marker for docker-vm.ps1: if someone uses docker while the VM is finishing its shutdown, it has to wait for it
        // to finish and start it again, instead of connecting to a VM that is going away.
        try { File.WriteAllText(StoppingMarker, DateTime.UtcNow.Ticks.ToString(CultureInfo.InvariantCulture)); } catch { }
        return Process.Start(new ProcessStartInfo(Config.Vmrun, $"-T ws stop \"{Config.Vmx}\" soft") { UseShellExecute = false, CreateNoWindow = true });
    }

    /// <summary>
    /// The VMware process that belongs to this VM. If several VMs are running, the one picked is the one that started
    /// closest to the moment VMware created the lock (.lck) in this VM's folder.
    /// </summary>
    public static Process? FindProcess()
    {
        static DateTime StartTime(Process p) { try { return p.StartTime; } catch { return DateTime.MinValue; } }
        var all = Process.GetProcessesByName("vmware-vmx");
        if (all.Length <= 1) return all.FirstOrDefault();
        try
        {
            var locks = Directory.GetDirectories(Path.GetDirectoryName(Config.Vmx)!, "*.lck");
            if (locks.Length > 0)
            {
                var c = locks.Max(Directory.GetCreationTime);
                return all.OrderBy(p => Math.Abs((StartTime(p) - c).TotalSeconds)).First();
            }
        }
        catch { }
        return all.OrderByDescending(StartTime).First();
    }
}

/// <summary>Closing the window requests an orderly shutdown of the VM.</summary>
static class CloseHandler
{
    delegate bool HandlerRoutine(int type);
    [DllImport("kernel32.dll")] static extern bool SetConsoleCtrlHandler(HandlerRoutine h, bool add);
    static HandlerRoutine? _handler;
    public static volatile bool Exiting;

    public static void Install() { _handler = OnCtrlEvent; SetConsoleCtrlHandler(_handler, true); }

    static bool OnCtrlEvent(int type)
    {
        // 2 = window closed. 5 (sign-out) and 6 (system shutdown) are handled in case they arrive, but Windows does not
        // deliver them to a console program that uses user32, like this one: SessionEnd takes care of that.
        // Ctrl+C is read as a key.
        if (type != 2 && type != 5 && type != 6) return type == 0 || type == 1;
        if (Exiting) return false;
        Exiting = true;
        ConsoleWindow.SavePosition();
        PanelLog.Write(I18n.T("Window closed (signal {0}): requesting an orderly shutdown of the VM.", type));
        try { Vm.RequestShutdown()?.Dispose(); ChildProcesses.KillAll(); Thread.Sleep(2500); ChildProcesses.KillAll(); }
        catch (Exception e) { PanelLog.Write(I18n.T("Error while requesting the shutdown: {0}", e.Message)); }
        return true;
    }
}

/// <summary>
/// Orderly shutdown of the VM when Windows signs out, restarts or shuts down. The console notification does not work
/// for this (see CloseHandler), so the panel creates its own window, never visible, that receives WM_QUERYENDSESSION.
/// While the VM shuts down, Windows is asked to wait (ShutdownBlockReasonCreate).
/// </summary>
static class SessionEnd
{
    delegate IntPtr WndProc(IntPtr h, uint m, IntPtr w, IntPtr l);
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct WNDCLASS
    {
        public uint style; public WndProc lpfnWndProc; public int cbClsExtra, cbWndExtra;
        public IntPtr hInstance, hIcon, hCursor, hbrBackground; public string? lpszMenuName; public string lpszClassName;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct MSG { public IntPtr hwnd; public uint message; public IntPtr wParam, lParam; public uint time; public int x, y; }
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern ushort RegisterClassW(ref WNDCLASS c);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr CreateWindowExW(uint ex, string className, string windowName, uint style, int x, int y, int w, int h, IntPtr parent, IntPtr menu, IntPtr inst, IntPtr param);
    [DllImport("user32.dll")] static extern IntPtr DefWindowProcW(IntPtr h, uint m, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] static extern int GetMessageW(out MSG m, IntPtr h, uint min, uint max);
    [DllImport("user32.dll")] static extern IntPtr DispatchMessageW(ref MSG m);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool ShutdownBlockReasonCreate(IntPtr h, string reason);
    [DllImport("user32.dll")] static extern bool ShutdownBlockReasonDestroy(IntPtr h);
    [DllImport("kernel32.dll")] static extern IntPtr GetModuleHandleW(IntPtr name);

    public const string ClassName = "docker-vm-session-end";
    static WndProc? _proc; // kept in a field so that it stays alive as long as the window exists

    public static void Install()
    {
        var thread = new Thread(() =>
        {
            try
            {
                _proc = HandleMessage;
                var c = new WNDCLASS { lpfnWndProc = _proc, hInstance = GetModuleHandleW(IntPtr.Zero), lpszClassName = ClassName };
                if (RegisterClassW(ref c) == 0) { PanelLog.Write(I18n.T("Session-end notice: could not register the window class (error {0}).", Marshal.GetLastWin32Error())); return; }
                // Top-level even though it is never shown: message-only windows do not receive this notification.
                var h = CreateWindowExW(0, ClassName, "docker-vm", 0x80000000 /* WS_POPUP */, 0, 0, 0, 0, IntPtr.Zero, IntPtr.Zero, c.hInstance, IntPtr.Zero);
                if (h == IntPtr.Zero) { PanelLog.Write(I18n.T("Session-end notice: could not create the window (error {0}).", Marshal.GetLastWin32Error())); return; }
                while (GetMessageW(out var m, IntPtr.Zero, 0, 0) > 0) DispatchMessageW(ref m);
            }
            catch (Exception e) { PanelLog.Write(I18n.T("Could not set up the session-end notice: {0}", e.Message)); }
        })
        { IsBackground = true, Name = "session-end" };
        thread.Start();
    }

    static IntPtr HandleMessage(IntPtr h, uint m, IntPtr w, IntPtr l)
    {
        const uint WM_QUERYENDSESSION = 0x0011, WM_ENDSESSION = 0x0016;
        if (m == WM_QUERYENDSESSION)
        {
            // This only asks whether the session can end; the user can still cancel. Nothing is shut down here: Windows
            // is told it will have to wait. If the one asking is an installer that wants to close programs
            // (ENDSESSION_CLOSEAPP) and not a shutdown, the VM has no reason to shut down.
            if (((long)l & 0x1) == 0) ShutdownBlockReasonCreate(h, I18n.T("Shutting down the Docker VM…"));
            return (IntPtr)1;
        }
        if (m == WM_ENDSESSION)
        {
            bool ending = w != IntPtr.Zero, installer = ((long)l & 0x1) != 0;
            if (ending && !installer)
            {
                // The session really is ending. The shutdown is always requested (repeating it does no harm) and always
                // waited for, also if the panel was already shutting the VM down: Windows waits until this function returns.
                CloseHandler.Exiting = true;
                ConsoleWindow.SavePosition();
                PanelLog.Write(I18n.T("Windows is signing out or shutting down: requesting an orderly shutdown of the VM."));
                try
                {
                    // Marker for docker-vm.ps1: while the session ends, no program must start the VM again.
                    try { File.WriteAllText(Path.Combine(Config.DataFolder, "session-ending.txt"), DateTime.UtcNow.Ticks.ToString(CultureInfo.InvariantCulture)); } catch { }
                    Vm.RequestShutdown()?.Dispose();
                    ChildProcesses.KillAll();
                    // Up to 150 s: if the VM is updating its system, its shutdown waits for that to finish.
                    var wait = Stopwatch.StartNew();
                    bool running = true;
                    while (wait.Elapsed.TotalSeconds < 150 && (running = Vm.IsRunning())) Thread.Sleep(250);
                    PanelLog.Write(running ? I18n.T("The VM was still running after waiting 150 s.") : I18n.T("VM shut down."));
                }
                catch (Exception e) { PanelLog.Write(I18n.T("Error while requesting the shutdown: {0}", e.Message)); }
            }
            ShutdownBlockReasonDestroy(h);
            return IntPtr.Zero;
        }
        return DefWindowProcW(h, m, w, l);
    }
}

sealed record Container(string Id, string Name, string Image, string State, string Status, string Ports)
{
    public bool IsRunning => State == "running";
}

sealed record ActivityEvent(DateTime Time, string Icon, string Color, string Text);

static class Formatting
{
    public static string ShortDuration(string s)
    {
        s = s.Replace("Less than a second", "<1 s").Replace("About a minute", "~1 min").Replace("About an hour", "~1 h")
             .Replace("an hour", "1 h").Replace("a minute", "1 min");
        s = Regex.Replace(s, @"(\d+) seconds?", "$1 s");
        s = Regex.Replace(s, @"(\d+) minutes?", "$1 min");
        s = Regex.Replace(s, @"(\d+) hours?", "$1 h");
        s = Regex.Replace(s, @"(\d+) days?", "$1 d");
        s = Regex.Replace(s, @"(\d+) weeks?", m => I18n.T("{0} weeks", m.Groups[1].Value));
        s = Regex.Replace(s, @"(\d+) months?", m => I18n.T("{0} months", m.Groups[1].Value));
        s = Regex.Replace(s, @"(\d+) years?", m => I18n.T("{0} years", m.Groups[1].Value));
        return s;
    }

    /// <summary>Readable state, time and color from the State and Status of docker ps.</summary>
    public static (string State, string Time, string Color) StateOf(Container c)
    {
        var st = c.Status ?? "";
        string health = st.Contains("(healthy)") ? " · " + I18n.T("healthy") : st.Contains("(unhealthy)") ? " · " + I18n.T("UNHEALTHY") : st.Contains("(health: starting)") ? " · " + I18n.T("starting") : "";
        // Decided from docker's text and not from the translated one.
        bool unhealthy = !st.Contains("(healthy)") && st.Contains("(unhealthy)");
        switch (c.State)
        {
            case "running":
                {
                    var m = Regex.Match(st, @"^Up (.+?)(?: \(|$)");
                    return ("● " + I18n.T("running") + health, m.Success ? ShortDuration(m.Groups[1].Value) : "", unhealthy ? "#e0af68" : "#9ece6a");
                }
            case "exited":
                {
                    var m = Regex.Match(st, @"^Exited \((-?\d+)\) (.+) ago");
                    if (!m.Success) return ("○ " + I18n.T("stopped"), "", "#737aa2");
                    return ($"○ {I18n.T("stopped")} ({m.Groups[1].Value})", I18n.T("{0} ago", ShortDuration(m.Groups[2].Value)), m.Groups[1].Value == "0" ? "#737aa2" : "#f7768e");
                }
            case "created": return ("○ " + I18n.T("created"), "", "#7aa2f7");
            case "restarting": return ("» " + I18n.T("restarting"), "", "#e0af68");
            case "paused": return ("‖ " + I18n.T("paused"), "", "#e0af68");
            case "dead": return ("✖ " + I18n.T("dead"), "", "#f7768e");
            default: return (c.State, "", "#737aa2");
        }
    }

    public static string Ports(string p) => string.Join("  ", (p ?? "").Split(',', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries)
        .Select(x => { var m = Regex.Match(x, @":(\d+)->(\d+)/(\w+)"); return m.Success ? $"{m.Groups[1].Value}→{m.Groups[2].Value}{(m.Groups[3].Value == "tcp" ? "" : "/" + m.Groups[3].Value)}" : null; })
        .Where(x => x != null).Distinct());

    public static string Truncate(string s, int n) => n <= 1 ? "" : s.Length <= n ? s : s[..(n - 1)] + "…";

    // Escape sequences (CSI, OSC ended by BEL or by ESC \, and the two- or three-character ones) and, after that, any
    // other control character: a log must not be able to send commands to the console or make it beep.
    static readonly Regex AnsiEscape = new(@"\x1B(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1B]*(?:\x07|\x1B\\)?|[ -/]*[0-~])", RegexOptions.Compiled);
    static readonly Regex ControlChars = new(@"[\x00-\x1F\x7F-\x9F]", RegexOptions.Compiled);
    public static string StripAnsi(string s) => ControlChars.Replace(AnsiEscape.Replace(s, "").Replace("\t", "    "), "");
    /// <summary>Like StripAnsi, but keeping the line breaks.</summary>
    public static string Clean(string? s) => string.Join("\n", (s ?? "").Split('\n').Select(StripAnsi));

    public static string KeyCap(string k) => $"[#c0caf5 on #3b4261] {Markup.Escape(k)} [/]";

    public static string Bar(double pct, int width, string color)
    {
        pct = Math.Clamp(pct, 0, 100);
        int filled = (int)Math.Round(pct / 100 * width);
        return $"[{color}]{new string('█', filled)}[/][#292e42]{new string('█', width - filled)}[/]";
    }

    public static string Sparkline(IReadOnlyList<double> v, int width)
    {
        const string levels = "▁▂▃▄▅▆▇█";
        if (v.Count == 0) return "";
        var data = v.Skip(Math.Max(0, v.Count - width)).ToList();
        double max = Math.Max(5, data.Max());
        return new string(data.Select(x => levels[(int)Math.Clamp(Math.Round(x / max * 7), 0, 7)]).ToArray());
    }

    public static double Percent(string s) => double.TryParse((s ?? "").Trim().TrimEnd('%'), NumberStyles.Float, CultureInfo.InvariantCulture, out var d) ? d : 0;
}

sealed class Dashboard
{
    enum Mode { Menu, Log, Processes, Usage, Details, Confirm, Stopping, Stopped, About, Language }
    List<string> _languages = new();
    int _languageIndex;

    Mode _mode = Mode.Menu;
    List<Container> _containers = new();
    int _selected;
    string? _selectedName;
    DateTime? _listTime;
    string? _listError;
    readonly List<ActivityEvent> _events = new();

    StreamingProcess? _eventStream;
    DateTime _nextEventStream = DateTime.MinValue;
    Task<(List<Container>? Containers, string? Error)>? _listTask;
    bool _listDirty = true;
    DateTime _lastEvent = DateTime.MinValue, _nextList = DateTime.MinValue;
    Task<bool>? _vmTask;
    DateTime _nextVmCheck = Clock.Now.AddSeconds(5);
    int _stoppedReadings;

    readonly DateTime _since;
    readonly Process? _vmProcess;

    Container? _current;
    StreamingProcess? _logStream;
    // Ns: Docker timestamp in nanoseconds since 1970 (0 if the line does not have one). Used to sort lines and to ask
    // for "what came before this line".
    readonly List<(long Ns, bool Err, string Text)> _log = new();
    int _logScroll;
    bool _logEnded;

    // History: when a log is opened only the last lines are fetched, so that it shows up instantly. The earlier part is
    // fetched in full when the user scrolls up to the start of what is loaded, and placed in front of it.
    enum History { NotLoaded, Loading, Complete, Truncated, Failed }
    const int InitialTail = 500;
    const int MaxLog = 200_000;
    History _history;
    StreamingProcess? _historyStream;
    readonly List<(long Ns, bool Err, string Text)> _earlierLog = new();
    long _logBoundary;          // timestamp of the first loaded line when the earlier part was requested
    bool _earlierLogTruncated, _logWantsMore, _logGoToTop, _logAtTop, _currentRemoved;
    int _earlierLogShown;
    static readonly Regex LogTimestamp = new(@"^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.(\d{1,9}))?Z ?", RegexOptions.Compiled);

    Task<object?>? _viewTask;
    (Mode Mode, string Name) _viewTaskFor;
    object? _viewData;
    string? _viewError;
    DateTime _nextView, _viewTime;
    readonly List<double> _cpuHistory = new();

    string? _notice;
    DateTime _noticeUntil;
    DateTime _stoppedSince, _stoppingSince;
    Task<bool>? _shutdownTask;
    bool _quit;
    DateTime _nextTitle, _nextPositionSave;
    string _windowState = "";
    Task<string?>? _versionTask;
    string? _newVersion;
    DateTime _nextVersionCheck = Clock.Now.AddSeconds(15);
    // The files inside the VM are checked once each time the panel opens, and a few more times if that fails
    // (the VM may still be starting).
    Task<VmFiles.Result>? _syncTask;
    DateTime _nextSync = Clock.Now.AddSeconds(8);
    int _syncAttempts;
    int _lastWidth, _lastHeight;

    public Dashboard()
    {
        _vmProcess = Vm.FindProcess();
        try { _since = _vmProcess?.StartTime ?? DateTime.Now; } catch { _since = DateTime.Now; }
    }

    public void Run()
    {
        Console.OutputEncoding = Encoding.UTF8;
        Console.TreatControlCAsInput = true;
        Console.Write("\x1b[?1049h\x1b[?25l\x1b[2J");
        PanelLog.Write(I18n.T("Panel opened. VM running since {0:HH:mm:ss}.", _since));
        try
        {
            var stopwatch = Stopwatch.StartNew();
            long lastDraw = -1000;
            bool dirty = true;
            while (!_quit)
            {
                dirty |= ProcessEvents();
                dirty |= ProcessTasks();
                Schedule();
                dirty |= HandleKeys();
                if (dirty || stopwatch.ElapsedMilliseconds - lastDraw >= 1000)
                {
                    Draw();
                    lastDraw = stopwatch.ElapsedMilliseconds;
                    dirty = false;
                }
                Thread.Sleep(40);
            }
        }
        finally
        {
            _eventStream?.Dispose();
            _logStream?.Dispose();
            _historyStream?.Dispose();
            Console.Write("\x1b[?25h\x1b[?1049l");
        }
    }

    // ---------------------------------------------------------------- data

    bool ProcessEvents()
    {
        bool changed = false;
        if (_eventStream == null) return false;
        while (_eventStream.Lines.TryDequeue(out var l))
        {
            if (l.Err) continue;
            var ev = ParseEvent(l.Line);
            if (ev == null) continue;
            // In the order they happened: the newest one is the last.
            _events.Add(ev with { Text = Formatting.StripAnsi(ev.Text) });
            if (_events.Count > 200) _events.RemoveAt(0);
            _listDirty = true;
            _lastEvent = Clock.Now;
            PanelLog.Write(ev.Text);
            changed = true;
        }
        return changed;
    }

    static ActivityEvent? ParseEvent(string json)
    {
        try
        {
            using var d = JsonDocument.Parse(json);
            var j = d.RootElement;
            string type = j.TryGetProperty("Type", out var t) ? t.GetString() ?? "" : "";
            string action = j.TryGetProperty("Action", out var a) ? a.GetString() ?? "" : "";
            string Attr(string n) => j.TryGetProperty("Actor", out var ac) && ac.TryGetProperty("Attributes", out var at) && at.TryGetProperty(n, out var v) ? v.GetString() ?? "" : "";
            var time = j.TryGetProperty("time", out var tm) && tm.TryGetInt64(out var s) ? DateTimeOffset.FromUnixTimeSeconds(s).LocalDateTime : DateTime.Now;
            string name = Attr("name"), image = Attr("image"), exitCode = Attr("exitCode");
            if (type == "container")
            {
                if (action == "create") return new(time, "✚", "#7aa2f7", I18n.T("{0} created ({1})", name, image));
                if (action == "start") return new(time, "►", "#9ece6a", I18n.T("{0} started", name));
                if (action == "restart") return new(time, "»", "#9ece6a", I18n.T("{0} restarted", name));
                if (action == "die") return new(time, "■", exitCode == "0" ? "#e0af68" : "#f7768e", I18n.T("{0} exited (code {1})", name, exitCode));
                if (action == "destroy") return new(time, "✖", "#737aa2", I18n.T("{0} removed", name));
                if (action == "oom") return new(time, "!", "#f7768e", I18n.T("{0} ran out of memory", name));
                if (action == "pause") return new(time, "‖", "#e0af68", I18n.T("{0} paused", name));
                if (action == "unpause") return new(time, "►", "#9ece6a", I18n.T("{0} resumed", name));
                if (action.StartsWith("health_status"))
                {
                    var e = action.Replace("health_status:", "").Trim();
                    return new(time, "♥", e == "healthy" ? "#9ece6a" : "#e0af68", e == "healthy" ? I18n.T("{0}: health OK", name) : I18n.T("{0}: health {1}", name, e));
                }
                return null;
            }
            if (type == "image")
            {
                string img = j.TryGetProperty("Actor", out var ac2) && ac2.TryGetProperty("ID", out var id) ? id.GetString() ?? name : name;
                if (action == "pull") return new(time, "↓", "#7dcfff", I18n.T("image pulled: {0}", img));
                if (action == "delete") return new(time, "✖", "#737aa2", I18n.T("image deleted: {0}", img));
                if (action is "load" or "import") return new(time, "↓", "#7dcfff", I18n.T("image loaded: {0}", img));
            }
        }
        catch { }
        return null;
    }

    static (List<Container>? Containers, string? Error) ReadContainerList()
    {
        var r = Docker.Run(20_000, "ps", "-a", "--format", "{{json .}}");
        if (r.Code != 0) return (null, string.IsNullOrWhiteSpace(r.Error) ? I18n.T("could not read the list") : r.Error.Trim().Split('\n')[0]);
        var list = new List<Container>();
        foreach (var line in r.Output.Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
        {
            try
            {
                using var d = JsonDocument.Parse(line);
                var j = d.RootElement;
                string S(string n) => j.TryGetProperty(n, out var v) ? Formatting.StripAnsi(v.GetString() ?? "") : "";
                list.Add(new Container(S("ID"), S("Names"), S("Image"), S("State"), S("Status"), S("Ports")));
            }
            catch { }
        }
        return (list.OrderBy(c => c.IsRunning ? 0 : 1).ThenBy(c => c.Name, StringComparer.OrdinalIgnoreCase).ToList(), null);
    }

    bool ProcessTasks()
    {
        bool changed = false;
        if (_listTask is { IsCompleted: true })
        {
            var (list, error) = _listTask.Result;
            _listTask = null;
            if (list != null)
            {
                _containers = list;
                _listTime = DateTime.Now;
                _listError = null;
                int i = _selectedName == null ? -1 : _containers.FindIndex(c => c.Name == _selectedName);
                _selected = i >= 0 ? i : Math.Clamp(_selected, 0, Math.Max(0, _containers.Count - 1));
                _selectedName = _containers.Count > 0 ? _containers[_selected].Name : null;
                if (_current != null)
                {
                    var stillThere = _containers.FirstOrDefault(c => c.Name == _current.Name);
                    _currentRemoved = stillThere == null;
                    _current = stillThere ?? _current;
                }
            }
            else _listError = Formatting.Clean(error);
            changed = true;
        }
        if (_vmTask is { IsCompleted: true })
        {
            bool running = _vmTask.Result;
            _vmTask = null;
            _stoppedReadings = running ? 0 : _stoppedReadings + 1;
            // Two readings in a row before taking it as off: a single one can be a vmrun hiccup.
            if (_stoppedReadings >= 2 && _mode != Mode.Stopping && _mode != Mode.Stopped)
            {
                _mode = Mode.Stopped;
                _stoppedSince = Clock.Now;
                PanelLog.Write(CloseHandler.Exiting ? I18n.T("The VM is already off; the panel is closing.") : I18n.T("The VM was shut down some other way; the panel is closing."));
                CloseHandler.Exiting = true;
                _eventStream?.Dispose(); _eventStream = null;
                CloseLog();
                changed = true;
            }
            else if (running && _mode == Mode.Stopped)
            {
                // Someone started it again before the panel closed: the panel is still needed.
                _mode = Mode.Menu;
                _current = null;
                CloseHandler.Exiting = false;
                _listDirty = true;
                PanelLog.Write(I18n.T("The VM is running again; the panel stays open."));
                Notify(I18n.T("The VM is running again."));
                changed = true;
            }
        }
        if (_viewTask is { IsCompleted: true })
        {
            var task = _viewTask;
            _viewTask = null;
            // If the view or the container changed in the meantime, the result no longer applies: it is discarded.
            if (_viewTaskFor == (_mode, _current?.Name ?? ""))
            {
                try { _viewData = task.Result; _viewError = null; }
                catch (Exception e) { _viewData = null; _viewError = Formatting.Clean(e.InnerException?.Message ?? e.Message); }
                if (_viewData is string err) { _viewError = Formatting.Clean(err); _viewData = null; }
                if (_mode == Mode.Usage && _viewData is Dictionary<string, string> st) { _cpuHistory.Add(Formatting.Percent(st.GetValueOrDefault("CPUPerc", "0"))); if (_cpuHistory.Count > 120) _cpuHistory.RemoveAt(0); }
                _viewTime = DateTime.Now;
                changed = true;
            }
            else _nextView = DateTime.MinValue;
        }
        if (_versionTask is { IsCompleted: true })
        {
            string? before = _newVersion;
            // null = it could not be checked: the notice is left as it was.
            try { if (_versionTask.Result is { } v) _newVersion = v.Length > 0 ? v : null; } catch { }
            _versionTask = null;
            if (_newVersion != before) changed = true;
        }
        if (_syncTask is { IsCompleted: true })
        {
            var result = VmFiles.Result.Failed;
            try { result = _syncTask.Result; } catch { }
            _syncTask = null;
            if (result == VmFiles.Result.Updated) { Notify(I18n.T("The files inside the VM were brought up to date.")); changed = true; }
            _nextSync = result == VmFiles.Result.Failed && _syncAttempts < 4 ? Clock.Now.AddMinutes(2) : DateTime.MaxValue;
        }
        if (_logStream != null)
        {
            while (_logStream.Lines.TryDequeue(out var l))
            {
                var (ns, t) = SplitLine(l.Line);
                // Standard output and error arrive through different pipes, so a line can arrive somewhat after a later
                // one: it is put in its place according to its timestamp.
                int pos = _log.Count;
                if (ns > 0) { int limit = Math.Max(0, _log.Count - 500); while (pos > limit && _log[pos - 1].Ns > ns) pos--; }
                _log.Insert(pos, (ns, l.Err, t));
                if (_logScroll > 0) _logScroll++;   // if the user is looking further up, do not move their view
                changed = true;
            }
            if (_log.Count > MaxLog + 20_000)
            {
                _log.RemoveRange(0, _log.Count - MaxLog);
                CloseHistory(); _history = History.Truncated;
            }
            if (_logStream.Drained && !_logEnded && _logStream.Lines.IsEmpty) { _logEnded = true; changed = true; }
        }
        if (_logWantsMore)
        {
            _logWantsMore = false;
            if (_mode == Mode.Log && _history == History.NotLoaded && _current != null && _log.Count > 0) { RequestHistory(); changed = true; }
        }
        if (_historyStream != null)
        {
            while (_historyStream.Lines.TryDequeue(out var l))
            {
                var (ns, t) = SplitLine(l.Line);
                _earlierLog.Add((ns, l.Err, t));
            }
            // Of a huge log the most recent part is kept, which is the part that joins what is already loaded.
            if (_earlierLog.Count > MaxLog + 20_000) { _earlierLog.RemoveRange(0, _earlierLog.Count - MaxLog); _earlierLogTruncated = true; }
            if (_earlierLog.Count / 2000 != _earlierLogShown) { _earlierLogShown = _earlierLog.Count / 2000; changed = true; }
            // Drained comes when the output closes, a moment before the process reports its exit code.
            if (_historyStream.Drained && _historyStream.ExitCode != null && _historyStream.Lines.IsEmpty) { FinishHistory(); changed = true; }
        }
        if (_mode == Mode.Stopped && (Clock.Now - _stoppedSince).TotalSeconds >= 10) _quit = true;
        if (_shutdownTask is { IsCompleted: true } && _mode == Mode.Stopping)
        {
            bool stopped = false;
            try { stopped = _shutdownTask.Result; } catch { }
            _shutdownTask = null;
            changed = true;
            if (stopped) { _mode = Mode.Stopped; _stoppedSince = Clock.Now.AddSeconds(-7); _stoppedReadings = 2; }
            else
            {
                // It did not shut down (the VM's system did not respond, or it takes too long): the panel stays, so as not to leave the VM without it.
                _mode = Mode.Menu;
                CloseHandler.Exiting = false;
                _listDirty = true;
                Notify(I18n.T("The VM did not shut down: it is still running."));
            }
        }
        return changed;
    }

    void Schedule()
    {
        var now = Clock.Now;
        if (now >= _nextPositionSave) { _nextPositionSave = now.AddSeconds(2); ConsoleWindow.SavePosition(); }
        // The icon and the title follow the state, also while the VM is shutting down.
        string windowState = _mode switch { Mode.Stopping => "stopping", Mode.Stopped => "stopped", _ => "running" };
        if (windowState != _windowState) { _windowState = windowState; _nextTitle = now; ConsoleWindow.SetIcon(windowState); }
        if (now >= _nextTitle)
        {
            _nextTitle = now.AddSeconds(5);
            var t = DateTime.Now - _since;
            Console.Title = _mode switch
            {
                Mode.Stopping => $"docker-vm ◐ {I18n.T("shutting down…")}",
                Mode.Stopped => $"docker-vm ○ {I18n.T("off")}",
                _ => $"docker-vm ● {I18n.T("on")} · {(int)t.TotalHours} h {t.Minutes:00} min · {I18n.T("{0} running", _containers.Count(c => c.IsRunning))}",
            };
        }
        // While "off" is shown the panel keeps checking (more often): if the VM comes back, the panel must not close.
        if (_vmTask == null && _mode != Mode.Stopping && now >= _nextVmCheck)
        {
            _nextVmCheck = now.AddSeconds(_mode == Mode.Stopped || _stoppedReadings > 0 ? 2 : 5);
            _vmTask = Task.Run(Vm.IsRunning);
        }
        if (_mode is Mode.Stopping or Mode.Stopped || CloseHandler.Exiting) return;
        if ((_eventStream == null || !_eventStream.IsAlive) && now >= _nextEventStream)
        {
            _eventStream?.Dispose();
            try { _eventStream = Docker.Follow("events", "--filter", "type=container", "--filter", "type=image", "--format", "{{json .}}"); } catch { _eventStream = null; }
            _nextEventStream = now.AddSeconds(10);
        }
        if (_listTask == null && ((_listDirty && (now - _lastEvent).TotalMilliseconds > 600) || now >= _nextList))
        {
            _listDirty = false;
            _nextList = now.AddSeconds(30);
            _listTask = Task.Run(ReadContainerList);
        }
        if (_syncTask == null && now >= _nextSync)
        {
            _nextSync = DateTime.MaxValue;
            _syncAttempts++;
            _syncTask = Task.Run(VmFiles.Sync);
        }
        if (_versionTask == null && now >= _nextVersionCheck)
        {
            _nextVersionCheck = now.AddHours(6);
            _versionTask = Task.Run(UpdateCheck.Check);
        }
        if (_viewTask == null && _current != null && now >= _nextView)
        {
            var name = _current.Name;
            _viewTaskFor = (_mode, name);
            if (_mode == Mode.Processes) { _nextView = now.AddSeconds(5); _viewTask = Task.Run(() => ReadProcesses(name)); }
            else if (_mode == Mode.Usage) { _nextView = now.AddSeconds(3); _viewTask = Task.Run(() => ReadUsage(name)); }
            else if (_mode == Mode.Details) { _nextView = DateTime.MaxValue; _viewTask = Task.Run(() => ReadDetails(name)); }
        }
    }

    static object? ReadProcesses(string name)
    {
        var r = Docker.Run(20_000, "top", name, "-eo", "pid,user,etime,pcpu,rss,args");
        if (r.Code != 0) return r.Error.Trim().Split('\n')[0];
        var rows = new List<string[]>();
        foreach (var l in r.Output.Split('\n', StringSplitOptions.RemoveEmptyEntries).Skip(1))
        {
            var m = Regex.Match(l.TrimEnd(), @"^\s*(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(.*)$");
            if (m.Success) rows.Add(Enumerable.Range(1, 6).Select(i => Formatting.StripAnsi(m.Groups[i].Value)).ToArray());
        }
        return rows;
    }

    static object? ReadUsage(string name)
    {
        var r = Docker.Run(20_000, "stats", "--no-stream", "--format", "{{json .}}", name);
        if (r.Code != 0) return r.Error.Trim().Split('\n')[0];
        using var d = JsonDocument.Parse(r.Output.Trim().Split('\n')[0]);
        return d.RootElement.EnumerateObject().ToDictionary(p => p.Name, p => Formatting.StripAnsi(p.Value.ToString()));
    }

    static object? ReadDetails(string name)
    {
        var r = Docker.Run(20_000, "inspect", name);
        if (r.Code != 0) return r.Error.Trim().Split('\n')[0];
        using var d = JsonDocument.Parse(r.Output);
        var c = d.RootElement[0];
        var rows = new List<(string, string)>();
        string S(JsonElement e, string n) => e.TryGetProperty(n, out var v) && v.ValueKind != JsonValueKind.Null ? v.ToString() : "";
        var cfg = c.GetProperty("Config");
        var st = c.GetProperty("State");
        var net = c.GetProperty("NetworkSettings");
        rows.Add((I18n.T("Image"), S(cfg, "Image")));
        var args = c.TryGetProperty("Args", out var ar) && ar.ValueKind == JsonValueKind.Array ? string.Join(" ", ar.EnumerateArray().Select(x => x.GetString())) : "";
        rows.Add((I18n.T("Command"), $"{S(c, "Path")} {args}".Trim()));
        string LocalTime(string s) => DateTime.TryParse(s, CultureInfo.InvariantCulture, DateTimeStyles.AdjustToUniversal | DateTimeStyles.AssumeUniversal, out var f) && f.Year > 1 ? f.ToLocalTime().ToString("yyyy-MM-dd HH:mm:ss") : "—";
        var status = S(st, "Status");
        rows.Add((I18n.T("Status"), status == "running" ? I18n.T("running") : I18n.T("{0} (code {1})", status, S(st, "ExitCode"))));
        rows.Add((I18n.T("Started"), LocalTime(S(st, "StartedAt"))));
        if (status != "running") rows.Add((I18n.T("Finished"), LocalTime(S(st, "FinishedAt"))));
        rows.Add((I18n.T("Restarts"), S(c, "RestartCount")));
        var ports = new List<string>();
        if (net.TryGetProperty("Ports", out var pts) && pts.ValueKind == JsonValueKind.Object)
            foreach (var p in pts.EnumerateObject())
            {
                if (p.Value.ValueKind != JsonValueKind.Array) { ports.Add(I18n.T("{0} (not published)", p.Name)); continue; }
                foreach (var hp in p.Value.EnumerateArray().Select(x => S(x, "HostPort")).Distinct())
                    ports.Add($"{p.Name} → http://host.docker.internal:{hp}");
            }
        rows.Add((I18n.T("Ports"), ports.Count > 0 ? string.Join("\n", ports) : I18n.T("none published")));
        var mounts = c.TryGetProperty("Mounts", out var mt) && mt.ValueKind == JsonValueKind.Array
            ? mt.EnumerateArray().Select(m => $"{S(m, "Type")}: {(S(m, "Name") is { Length: > 0 } n ? n : S(m, "Source"))} → {S(m, "Destination")}").ToList() : new List<string>();
        rows.Add((I18n.T("Mounts"), mounts.Count > 0 ? string.Join("\n", mounts) : I18n.T("none")));
        var networks = net.TryGetProperty("Networks", out var nw) && nw.ValueKind == JsonValueKind.Object
            ? nw.EnumerateObject().Select(n => $"{n.Name} ({S(n.Value, "IPAddress")})").ToList() : new List<string>();
        rows.Add((I18n.T("Networks"), networks.Count > 0 ? string.Join(", ", networks) : "—"));
        rows.Add(("ID", S(c, "Id") is { Length: >= 12 } id ? id[..12] : S(c, "Id")));
        rows.Add((I18n.T("Variables"), I18n.T("not shown (they often contain passwords)")));
        return rows.Select(f => (f.Item1, Formatting.Clean(f.Item2))).ToList();
    }

    // ---------------------------------------------------------------- keyboard

    bool HandleKeys()
    {
        bool changed = false;
        while (Console.KeyAvailable)
        {
            var k = Console.ReadKey(true);
            // Only Ctrl+C: AltGr arrives as Ctrl+Alt, and on some keyboards AltGr+C types a letter.
            bool ctrlC = k.Key == ConsoleKey.C && (k.Modifiers & (ConsoleModifiers.Control | ConsoleModifiers.Alt)) == ConsoleModifiers.Control;
            bool back = k.Key is ConsoleKey.Escape or ConsoleKey.Backspace or ConsoleKey.LeftArrow || ctrlC || k.Key == ConsoleKey.Q;
            changed = true;
            switch (_mode)
            {
                case Mode.Menu:
                    if (ctrlC) { AskToShutDown(); break; }
                    switch (k.Key)
                    {
                        case ConsoleKey.UpArrow: Move(-1); break;
                        case ConsoleKey.DownArrow: Move(1); break;
                        case ConsoleKey.PageUp: Move(-10); break;
                        case ConsoleKey.PageDown: Move(10); break;
                        case ConsoleKey.Home: Move(-10_000); break;
                        case ConsoleKey.End: Move(10_000); break;
                        case ConsoleKey.Enter: case ConsoleKey.L: case ConsoleKey.RightArrow: OpenLog(); break;
                        case ConsoleKey.P: OpenView(Mode.Processes, true); break;
                        case ConsoleKey.R: OpenView(Mode.Usage, true); break;
                        case ConsoleKey.D: OpenView(Mode.Details, false); break;
                        case ConsoleKey.A: _listDirty = true; _lastEvent = DateTime.MinValue; Notify(I18n.T("Refreshing the list…")); break;
                        case ConsoleKey.F1: _mode = Mode.About; break;
                        case ConsoleKey.F2:
                            _languages = I18n.Available();
                            _languageIndex = Math.Max(0, _languages.IndexOf(I18n.Current));
                            _mode = Mode.Language;
                            break;
                        case ConsoleKey.U when _newVersion != null:
                            Notify(UpdateCheck.OpenUpdater() ? I18n.T("The update opened in another window.") : I18n.T("update.ps1 was not found in the installation folder."));
                            break;
                    }
                    break;
                case Mode.Log:
                    if (back) { GoBack(); break; }
                    int rows = Math.Max(3, Console.WindowHeight - 7);
                    if (k.Key is ConsoleKey.UpArrow or ConsoleKey.DownArrow or ConsoleKey.PageUp or ConsoleKey.PageDown or ConsoleKey.End) _logGoToTop = false;
                    if (k.Key == ConsoleKey.UpArrow) _logScroll++;
                    else if (k.Key == ConsoleKey.DownArrow) _logScroll = Math.Max(0, _logScroll - 1);
                    else if (k.Key == ConsoleKey.PageUp) _logScroll += rows;
                    else if (k.Key == ConsoleKey.PageDown) _logScroll = Math.Max(0, _logScroll - rows);
                    else if (k.Key == ConsoleKey.Home)
                    {
                        // To the very beginning: if the earlier part is still to be fetched, it is fetched and the view goes there when done.
                        _logScroll = int.MaxValue / 2; _logGoToTop = true;
                        if (_history == History.Failed) _history = History.NotLoaded;
                    }
                    else if (k.Key == ConsoleKey.End) _logScroll = 0;
                    break;
                case Mode.Processes: case Mode.Usage: case Mode.Details:
                    if (back) { GoBack(); break; }
                    if (k.Key is ConsoleKey.Enter or ConsoleKey.A) _nextView = DateTime.MinValue;
                    break;
                case Mode.About:
                {
                    if (back) { _mode = Mode.Menu; break; }
                    string? url = k.Key switch
                    {
                        ConsoleKey.D1 or ConsoleKey.NumPad1 => About.Web,
                        ConsoleKey.D2 or ConsoleKey.NumPad2 => About.GitHub,
                        ConsoleKey.D3 or ConsoleKey.NumPad3 => About.KoFi,
                        ConsoleKey.D4 or ConsoleKey.NumPad4 => About.Project,
                        _ => null,
                    };
                    if (url != null) Notify(About.Open(url) ? I18n.T("Opened in the browser.") : I18n.T("The browser could not be opened."));
                    break;
                }
                case Mode.Language:
                {
                    if (back) { _mode = Mode.Menu; break; }
                    if (k.Key == ConsoleKey.UpArrow) _languageIndex = Math.Max(0, _languageIndex - 1);
                    else if (k.Key == ConsoleKey.DownArrow) _languageIndex = Math.Min(_languages.Count - 1, _languageIndex + 1);
                    else if (k.Key == ConsoleKey.Enter && _languages.Count > 0)
                    {
                        // Applied at once: every text is looked up when it is drawn. Saved so that the next start of
                        // the panel, and the scripts, use it too.
                        string code = _languages[_languageIndex];
                        I18n.SetLanguage(code);
                        string? error = Config.SaveLanguage(code);
                        _mode = Mode.Menu;
                        if (error == null) { Notify(I18n.T("Language: {0}", I18n.NativeName(code))); PanelLog.Write(I18n.T("Language: {0}", I18n.NativeName(code))); }
                        else Notify(I18n.T("The language could not be saved: {0}", error));
                    }
                    break;
                }
                case Mode.Confirm:
                    // S (yes in Spanish) and Y mean yes in any language, and so does the letter the hint shows.
                    if (k.Key is ConsoleKey.S or ConsoleKey.Y || IsLetter(k, I18n.T("Y"))) ShutDown(I18n.T("Ctrl+C in the panel (confirmed)"));
                    else if (k.Key == ConsoleKey.N || IsLetter(k, I18n.T("N")) || back) { _mode = Mode.Menu; Notify(I18n.T("Canceled: the VM is still running.")); }
                    break;
            }
        }
        return changed;
    }

    /// <summary>Whether the key typed is this letter (a translated one, so it is compared as text).</summary>
    static bool IsLetter(ConsoleKeyInfo k, string letter) => letter.Length == 1 && char.ToUpperInvariant(k.KeyChar) == char.ToUpperInvariant(letter[0]);

    void Move(int d)
    {
        if (_containers.Count == 0) return;
        _selected = Math.Clamp(_selected + d, 0, _containers.Count - 1);
        _selectedName = _containers[_selected].Name;
    }

    void Notify(string m) { _notice = m; _noticeUntil = Clock.Now.AddSeconds(4); }

    void OpenLog()
    {
        if (_containers.Count == 0) return;
        _current = _containers[_selected];
        CloseLog();
        _currentRemoved = false;
        _log.Clear(); _logScroll = 0; _logEnded = false;
        _history = History.NotLoaded; _logWantsMore = false; _logGoToTop = false;
        _logStream = Docker.Follow("logs", "-f", "--tail", InitialTail.ToString(CultureInfo.InvariantCulture), "--timestamps", _current.Name);
        _mode = Mode.Log;
    }

    void CloseLog()
    {
        _logStream?.Dispose(); _logStream = null;
        CloseHistory();
    }

    void CloseHistory()
    {
        _historyStream?.Dispose(); _historyStream = null;
        _earlierLog.Clear(); _earlierLog.TrimExcess();
        _earlierLogTruncated = false; _earlierLogShown = 0;
        if (_history == History.Loading) _history = History.NotLoaded;
    }

    /// <summary>Separates the timestamp Docker puts in front of each line (--timestamps) from the text.</summary>
    static (long Ns, string Text) SplitLine(string raw)
    {
        var t = Formatting.StripAnsi(raw);
        var m = LogTimestamp.Match(t);
        if (!m.Success) return (0, t);
        if (!DateTime.TryParseExact(m.Groups[1].Value, "yyyy-MM-ddTHH:mm:ss", CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal, out var seconds)) return (0, t);
        long fraction = m.Groups[2].Success ? long.Parse(m.Groups[2].Value.PadRight(9, '0'), CultureInfo.InvariantCulture) : 0;
        return ((seconds - DateTime.UnixEpoch).Ticks * 100 + fraction, t[m.Length..]);
    }

    static string DockerTimestamp(long ns) =>
        DateTime.UnixEpoch.AddTicks(ns / 1_000_000_000 * TimeSpan.TicksPerSecond).ToString("yyyy-MM-ddTHH:mm:ss", CultureInfo.InvariantCulture)
        + "." + (ns % 1_000_000_000).ToString("D9", CultureInfo.InvariantCulture) + "Z";

    /// <summary>Asks Docker for everything the container wrote before the first loaded line.</summary>
    void RequestHistory()
    {
        long first = _log.FirstOrDefault(l => l.Ns > 0).Ns;
        if (first == 0) { _history = History.Complete; return; }   // without timestamps there is no "earlier" to ask for
        CloseHistory();
        _logBoundary = first;
        try
        {
            _historyStream = Docker.Follow("logs", "--timestamps", "--until", DockerTimestamp(first), _current!.Name);
            _history = History.Loading;
        }
        catch { _historyStream = null; _history = History.Failed; }
        // The notice goes on a line above the first line: whoever is at the very top keeps it in view.
        if (_logAtTop || _logGoToTop) _logScroll = int.MaxValue / 2;
    }

    void FinishHistory()
    {
        bool ok = _historyStream?.ExitCode == 0;
        var older = ok ? SortByTimestamp(_earlierLog) : new();
        bool truncated = _earlierLogTruncated;
        CloseHistory();
        if (!ok) { _history = History.Failed; if (_logAtTop || _logGoToTop) _logScroll = int.MaxValue / 2; return; }
        // --until includes the line with that timestamp: what was already loaded is removed.
        while (older.Count > 0 && older[^1].Ns > _logBoundary) older.RemoveAt(older.Count - 1);
        foreach (var loaded in _log.TakeWhile(l => l.Ns == 0 || l.Ns == _logBoundary).Where(l => l.Ns == _logBoundary))
        {
            int i = older.FindLastIndex(v => v.Ns == _logBoundary && v.Err == loaded.Err && v.Text == loaded.Text);
            if (i >= 0) older.RemoveAt(i);
        }
        _log.InsertRange(0, older);
        if (_log.Count > MaxLog + 20_000) { _log.RemoveRange(0, _log.Count - MaxLog); truncated = true; }
        _history = truncated ? History.Truncated : History.Complete;
        if (_logGoToTop) _logScroll = int.MaxValue / 2;
    }

    /// <summary>Sorted by timestamp; a line without one stays behind the line that preceded it.</summary>
    static List<(long Ns, bool Err, string Text)> SortByTimestamp(List<(long Ns, bool Err, string Text)> l)
    {
        var keys = new long[l.Count];
        long previous = 0;
        for (int i = 0; i < l.Count; i++) { if (l[i].Ns > 0) previous = l[i].Ns; keys[i] = previous; }
        return Enumerable.Range(0, l.Count).OrderBy(i => keys[i]).Select(i => l[i]).ToList();
    }

    void OpenView(Mode m, bool needsRunning)
    {
        if (_containers.Count == 0) return;
        var c = _containers[_selected];
        if (needsRunning && !c.IsRunning) { Notify(I18n.T("{0} is not running.", c.Name)); return; }
        _current = c;
        _viewData = null; _viewError = null; _cpuHistory.Clear();
        _nextView = DateTime.MinValue;
        _mode = m;
    }

    void GoBack()
    {
        CloseLog();
        _log.Clear(); _log.TrimExcess();
        _mode = Mode.Menu;
        _current = null;
    }

    void AskToShutDown()
    {
        // If it is not known what is running (the list has not arrived yet or failed), the panel asks too.
        if (_listTime == null || _listError != null || _containers.Any(c => c.IsRunning)) _mode = Mode.Confirm;
        else ShutDown(I18n.T("Ctrl+C in the panel"));
    }

    void ShutDown(string reason)
    {
        _mode = Mode.Stopping;
        _stoppingSince = Clock.Now;
        CloseHandler.Exiting = true;
        _eventStream?.Dispose(); _eventStream = null;
        CloseLog();
        PanelLog.Write(I18n.T("Shutdown requested: {0}.", reason));
        _shutdownTask = Task.Run(() =>
        {
            using var vmrun = Vm.RequestShutdown();
            var wait = Stopwatch.StartNew();
            bool running = true;
            // Up to 150 s: if the VM is updating its system, its shutdown waits for that to finish (2 min at most).
            while (wait.Elapsed.TotalSeconds < 150 && (running = Vm.IsRunning()))
            {
                // If vmrun already ended with an error and the VM is still there, there is nothing to wait for.
                bool failed = false;
                try { failed = vmrun != null && vmrun.HasExited && vmrun.ExitCode != 0; } catch { }
                if (failed && Vm.IsRunning()) { PanelLog.Write(I18n.T("VMware could not shut down the VM; it is still running.")); break; }
                Thread.Sleep(500);
            }
            if (running) { Vm.DeleteStoppingMarker(); if (wait.Elapsed.TotalSeconds >= 150) PanelLog.Write(I18n.T("The VM did not shut down within 150 s; it is still running.")); }
            else PanelLog.Write(I18n.T("VM shut down."));
            return !running;
        });
    }

    // ---------------------------------------------------------------- drawing

    void Draw()
    {
        int width = Math.Max(60, Console.WindowWidth), height = Math.Max(16, Console.WindowHeight);
        if (width != _lastWidth || height != _lastHeight) { Console.Write("\x1b[2J"); _lastWidth = width; _lastHeight = height; }
        // The main menu has a second line of keys (About and Language).
        int footerRows = _mode == Mode.Menu ? 2 : 1;
        int bodyRows = height - 4 - footerRows;
        var root = new Layout("root").SplitRows(
            new Layout("header").Size(3),
            new Layout("body").Size(bodyRows),
            new Layout("footer").Size(footerRows));
        root["header"].Update(HeaderBar());
        root["body"].Update(Body(width, bodyRows));
        root["footer"].Update(Footer());

        var sw = new StringWriter();
        var renderer = AnsiConsole.Create(new AnsiConsoleSettings
        {
            Ansi = AnsiSupport.Yes, ColorSystem = ColorSystemSupport.TrueColor,
            Out = new AnsiConsoleOutput(sw), Interactive = InteractionSupport.No,
        });
        // The last column is left free: writing up to the edge makes the console erase the last character.
        renderer.Profile.Width = width - 1;
        renderer.Profile.Height = height - 1;
        renderer.Profile.Capabilities.Unicode = true;
        renderer.Write(root);
        var text = sw.ToString().TrimEnd('\n', '\r').Replace("\r\n", "\n").Replace("\n", "\x1b[K\n");
        Console.Write("\x1b[?25l\x1b[H" + text + "\x1b[K\x1b[J");
    }

    IRenderable HeaderBar()
    {
        var t = DateTime.Now - _since;
        string ram = "";
        try { if (_vmProcess != null) { _vmProcess.Refresh(); ram = $"  [#565f89]·[/]  RAM [bold]{_vmProcess.WorkingSet64 / 1073741824.0:N1} GB[/]"; } } catch { }
        int running = _containers.Count(c => c.IsRunning);
        string state = _mode switch
        {
            Mode.Stopping => $"[bold #e0af68]● {I18n.T("SHUTTING DOWN")}[/]",
            Mode.Stopped => $"[bold #737aa2]○ {I18n.T("OFF")}[/]",
            _ => $"[bold #9ece6a]● {I18n.T("ON")}[/]",
        };
        string busy = _listTask != null && _mode is not (Mode.Stopping or Mode.Stopped) ? $"  [#565f89]· {I18n.T("refreshing…")}[/]" : "";
        var line = $"{state}  [#565f89]·[/]  {I18n.T("since")} [bold]{_since:HH:mm}[/]  [#565f89]·[/]  {(int)t.TotalHours} h {t.Minutes:00} min{ram}  [#565f89]·[/]  {I18n.T("{0} of {1} running", $"[bold]{running}[/]", _containers.Count)}{busy}{(_newVersion != null ? $"  [#565f89]·[/]  [#e0af68]▲ {I18n.T("version {0} available", _newVersion)}[/]" : "")}";
        var color = _mode switch { Mode.Stopping => Theme.Amber, Mode.Stopped => Theme.Dim, _ => Theme.Green };
        return new Spectre.Console.Panel(new Markup(line)) { Border = BoxBorder.Rounded, BorderStyle = new Style(color), Padding = new Padding(1, 0), Expand = true }
            .Header(" [bold #c0caf5]◆ docker-vm[/] ", Justify.Left);
    }

    IRenderable Footer()
    {
        string K(string k) => Formatting.KeyCap(k);
        if (_notice != null && Clock.Now < _noticeUntil) return new Markup($" [#e0af68]{Markup.Escape(_notice)}[/]");
        return _mode switch
        {
            Mode.Menu => new Rows(
                new Markup($" {K("↑↓")} {I18n.T("select")} {K(I18n.T("Enter"))} {I18n.T("log")} {K("P")} {I18n.T("processes")} {K("R")} {I18n.T("usage")} {K("D")} {I18n.T("details")} {K("A")} {I18n.T("refresh")} {(_newVersion != null ? K("U") + " " + I18n.T("new version") + " " : "")} [bold #1a1b26 on #f7768e] {I18n.T("Ctrl+C")} [/] {I18n.T("shut down VM")} [#565f89]{I18n.T("(closing also shuts it down)")}[/]"),
                new Markup($" {K("F1")} {I18n.T("about")}  {K("F2")} {I18n.T("language")}  [#565f89]{Markup.Escape(I18n.NativeName(I18n.Current))}[/]")),
            Mode.Log => new Markup($" {K(I18n.T("Esc"))} {I18n.T("back")}  {K("↑↓")} {K(I18n.T("PgUp PgDn"))} {I18n.T("scroll")}  {K(I18n.T("Home"))} {I18n.T("beginning")}  {K(I18n.T("End"))} {I18n.T("live")}   [#565f89]{(_logScroll > 0 ? I18n.T("view paused, End to follow live") : I18n.T("following live"))}[/]"),
            Mode.Processes or Mode.Usage or Mode.Details => new Markup($" {K(I18n.T("Esc"))} {I18n.T("back")}  {K(I18n.T("Enter"))} {I18n.T("refresh")}   [#565f89]{(_mode == Mode.Details ? "" : I18n.T("refreshes automatically"))}[/]"),
            Mode.Confirm => new Markup($" {K(I18n.T("Y"))} {I18n.T("yes, shut down")}   {K(I18n.T("N"))} {I18n.T("no")}"),
            Mode.About => new Markup($" {K(I18n.T("Esc"))} {I18n.T("back")}   {K("1")} {K("2")} {K("3")} {K("4")} {I18n.T("open in the browser")}"),
            Mode.Language => new Markup($" {K("↑↓")} {I18n.T("select")}  {K(I18n.T("Enter"))} {I18n.T("apply")}  {K(I18n.T("Esc"))} {I18n.T("back")}"),
            _ => new Markup(""),
        };
    }

    IRenderable Body(int width, int height)
    {
        return _mode switch
        {
            Mode.Menu => MenuView(width, height),
            Mode.Log => LogView(width, height),
            Mode.Processes => ProcessesView(),
            Mode.Usage => UsageView(width),
            Mode.Details => DetailsView(),
            Mode.Confirm => ConfirmView(),
            Mode.About => AboutView(),
            Mode.Language => LanguageView(),
            Mode.Stopping => Banner("●  " + I18n.T("Shutting down the VM cleanly…"),
                $"{(Clock.Now - _stoppingSince).TotalSeconds:N0} s" + ((Clock.Now - _stoppingSince).TotalSeconds > 12 ? "\n\n" + I18n.T("If the VM was updating its system, it waits for that to finish (up to 2 minutes).") : ""), Theme.Amber),
            _ => Banner("○  " + I18n.T("The VM is off"), I18n.T("This window closes in {0} s", Math.Max(0, 10 - (int)(Clock.Now - _stoppedSince).TotalSeconds)), Theme.Dim),
        };
    }

    static IRenderable Banner(string title, string detail, Color color) =>
        new Spectre.Console.Panel(Align.Center(new Markup($"\n[bold]{Markup.Escape(title)}[/]\n\n[#737aa2]{Markup.Escape(detail)}[/]\n"), VerticalAlignment.Middle))
        { Border = BoxBorder.Rounded, BorderStyle = new Style(color), Expand = true };

    IRenderable MenuView(int width, int height)
    {
        // The list takes what it needs (at least 5 lines) and the activity gets the rest.
        int tableHeight = Math.Clamp(Math.Max(1, _containers.Count) + 3, 5, Math.Max(5, height - 6));
        int eventsHeight = height - tableHeight;
        var body = new Layout("menu").SplitRows(new Layout("table").Size(tableHeight), new Layout("events").Size(eventsHeight));

        int capacity = Math.Max(1, tableHeight - 3);
        int start = _containers.Count <= capacity ? 0 : Math.Clamp(_selected - capacity / 2, 0, _containers.Count - capacity);
        var visible = _containers.Skip(start).Take(capacity).Select(c => (C: c, S: Formatting.StateOf(c), P: Formatting.Ports(c.Ports))).ToList();

        // The rows are composed by hand (no grid) so that the selection is a bar from side to side.
        int inner = Math.Max(40, width - 3);
        int wState = Math.Clamp(visible.Select(v => v.S.State.Length).DefaultIfEmpty(6).Max(), 6, 26);
        int wTime = Math.Clamp(visible.Select(v => v.S.Time.Length).DefaultIfEmpty(6).Max(), 6, 16);
        int wPorts = Math.Clamp(visible.Select(v => v.P.Length).DefaultIfEmpty(7).Max(), 7, 40);
        int free = inner - 16 - wState - wTime - wPorts; // 4 for margin and marker, 3 between columns
        int wName = Math.Clamp(visible.Select(v => v.C.Name.Length).DefaultIfEmpty(6).Max(), 6, Math.Max(6, Math.Min(36, free / 2)));
        int wImage = Math.Clamp(visible.Select(v => v.C.Image.Length).DefaultIfEmpty(6).Max(), 6, Math.Max(6, Math.Min(44, free - wName)));
        int spare = Math.Max(0, free - wName - wImage);
        wName += Math.Min(spare / 2, 12); wImage += Math.Min(spare / 2, 12);
        int used = 16 + wName + wImage + wState + wTime + wPorts;

        static string Cell(string t, int w) => Markup.Escape(Formatting.Truncate(t, w).PadRight(w));
        var rows = new List<string>
        {
            $"[#565f89]    {I18n.T("NAME").PadRight(wName)}   {I18n.T("IMAGE").PadRight(wImage)}   {I18n.T("STATUS").PadRight(wState)}   {I18n.T("TIME").PadRight(wTime)}   {I18n.T("PORTS")}[/]",
        };
        if (_containers.Count == 0)
            rows.Add("    " + (_listError != null ? $"[#f7768e]{Markup.Escape(Formatting.Truncate(_listError, inner - 6))}[/]"
                : _listTime == null ? $"[#737aa2]{I18n.T("reading…")}[/]" : $"[#737aa2]{I18n.T("No containers. New ones will show up here.")}[/]"));
        for (int i = 0; i < visible.Count; i++)
        {
            var (c, info, ports) = visible[i];
            bool selected = start + i == _selected;
            string row = $" {(selected ? "[#7dcfff]►[/]" : " ")}  [{(c.IsRunning ? "bold white" : "#a9b1d6")}]{Cell(c.Name, wName)}[/]   [#a9b1d6]{Cell(c.Image, wImage)}[/]"
                        + $"   [{info.Color}]{Cell(info.State, wState)}[/]   [#737aa2]{Cell(info.Time, wTime)}[/]   [#7dcfff]{Cell(ports, wPorts)}[/]"
                        + new string(' ', Math.Max(0, inner - used));
            rows.Add(selected ? $"[on #283457]{row}[/]" : row);
        }
        string listTitle = _containers.Count > capacity
            ? $" [bold #c0caf5]{I18n.T("Containers")}[/] [#565f89]· {I18n.T("{0}-{1} of {2}", start + 1, start + visible.Count, _containers.Count)}[/] "
            : $" [bold #c0caf5]{I18n.T("Containers")}[/] [#565f89]· {_containers.Count}[/] ";
        body["table"].Update(new Spectre.Console.Panel(new Markup(string.Join("\n", rows)) { Overflow = Overflow.Crop })
        { Border = BoxBorder.Rounded, BorderStyle = new Style(Theme.Border), Expand = true, Padding = new Padding(0, 0) }.Header(listTitle));

        // Read like a log: what happened first is on top and the newest line is the last one. When they do not all
        // fit, the oldest ones go out of sight.
        int eventRows = Math.Max(1, eventsHeight - 2);
        var lines = _events.Skip(Math.Max(0, _events.Count - eventRows)).Select(e =>
            new Markup($"[#565f89]{e.Time:HH:mm:ss}[/]  [{e.Color}]{e.Icon}[/]  {Markup.Escape(Formatting.Truncate(e.Text, width - 20))}")).Cast<IRenderable>().ToList();
        if (lines.Count == 0) lines.Add(new Markup($"[#565f89]{I18n.T("No activity yet. What the containers do (start, exit, pull images…) will show up here.")}[/]"));
        body["events"].Update(new Spectre.Console.Panel(new Rows(lines)) { Border = BoxBorder.Rounded, BorderStyle = new Style(Theme.Border), Expand = true }.Header($" [bold #c0caf5]{I18n.T("Activity")}[/] "));
        return body;
    }

    IRenderable LogView(int width, int height)
    {
        var c = _current!;
        int rows = Math.Max(1, height - 2);
        int textWidth = Math.Max(20, width - 4 - 9);

        // Above the first line goes, when it applies, a line that says whether that is the beginning of the log.
        string? banner = _history switch
        {
            History.Loading => $"[#e0af68]── {I18n.T("loading earlier lines… {0:N0} lines", _earlierLog.Count)} ──[/]",
            History.Complete => $"[#565f89]── {I18n.T("beginning of the log")} ──[/]",
            History.Truncated => $"[#e0af68]── {I18n.T("the log is longer: the last {0:N0} lines start here (for the rest, use docker logs)", _log.Count)} ──[/]",
            History.Failed => $"[#f7768e]── {I18n.T("could not load the earlier lines; Home to retry")} ──[/]",
            _ => null,
        };

        // It walks from the bottom up counting screen lines, and only composes the ones that fit in the window: with a
        // log of hundreds of thousands of lines, composing them all on every repaint would be very slow.
        List<string> Compose(int scroll, out bool reachedTop, out int total)
        {
            var v = new List<string>(rows);
            int skip = scroll, i = _log.Count - 1;
            total = 0;
            for (; i >= 0 && v.Count < rows; i--)
            {
                var (ns, err, t) = _log[i];
                int n = Math.Max(1, (t.Length + textWidth - 1) / textWidth);
                total += n;
                if (skip >= n) { skip -= n; continue; }
                for (int k = n - 1 - skip; k >= 0 && v.Count < rows; k--)
                {
                    string part = t.Length == 0 ? "" : t.Substring(k * textWidth, Math.Min(textWidth, t.Length - k * textWidth));
                    string prefix = k == 0 && ns > 0 ? $"[#565f89]{DateTime.UnixEpoch.AddTicks(ns / 100).ToLocalTime():HH:mm:ss}[/] " : "         ";
                    v.Add(prefix + (err ? "[#e0af68]" : "[#c0caf5]") + Markup.Escape(part) + "[/]");
                }
                skip = 0;
            }
            reachedTop = i < 0;
            if (reachedTop && banner != null)
            {
                total++;
                if (skip > 0) skip--; else if (v.Count < rows) v.Add(banner);
            }
            if (!reachedTop) total = int.MaxValue;   // the top was not reached: there are screen lines left uncounted
            return v;
        }

        var vis = Compose(_logScroll, out bool atTop, out int lineCount);
        if (atTop)
        {
            // The first loaded line is in view: if the user has scrolled up to here, the earlier part is fetched.
            if (_logScroll > 0 && _history == History.NotLoaded) _logWantsMore = true;
            int max = Math.Max(0, lineCount - rows);
            if (_logScroll > max) { _logScroll = max; vis = Compose(_logScroll, out _, out _); }
            _logAtTop = _logScroll > 0 && _logScroll >= max;
        }
        else _logAtTop = false;
        vis.Reverse();
        var window = vis;
        if (_log.Count == 0 && window.Count == 0) window.Add(_logEnded ? $"[#737aa2]{I18n.T("The container has not written anything.")}[/]" : $"[#737aa2]{I18n.T("Waiting for lines…")}[/]");
        if (_logEnded && _logScroll == 0 && window.Count < rows) window.Add($"[#565f89]── {I18n.T("end of the log: the container is not running")} ──[/]");
        var (state, _, color) = Formatting.StateOf(c);
        if (_currentRemoved) (state, color) = (I18n.T("removed"), "#737aa2");
        string live = _logEnded ? $"[#737aa2]{I18n.T("ended")}[/]" : _logScroll > 0 ? $"[#e0af68]{I18n.T("view paused")}[/]" : $"[#9ece6a]● {I18n.T("live")}[/]";
        return new Spectre.Console.Panel(new Markup(string.Join("\n", window)))
        { Border = BoxBorder.Rounded, BorderStyle = new Style(Theme.Cyan), Expand = true, Padding = new Padding(1, 0) }
            .Header($" [bold]{I18n.T("Log")}[/] · [bold white]{Markup.Escape(c.Name)}[/] [#737aa2]({Markup.Escape(c.Image)})[/] · [{color}]{Markup.Escape(state)}[/] · {live} ");
    }

    IRenderable LoadingView() => new Markup(_viewError != null ? $"[#f7768e]{Markup.Escape(_viewError)}[/]" : $"[#737aa2]{I18n.T("loading…")}[/]");

    IRenderable ProcessesView()
    {
        var c = _current!;
        IRenderable content;
        if (_viewData is List<string[]> rows)
        {
            var t = new Table { Border = TableBorder.Simple, BorderStyle = new Style(Theme.Border), Expand = true };
            foreach (var h in new[] { "PID", I18n.T("User"), I18n.T("Time"), "% CPU", "RAM", I18n.T("Command") }) t.AddColumn(new TableColumn($"[#a9b1d6]{h}[/]").NoWrap());
            foreach (var f in rows)
            {
                double rssKb = double.TryParse(f[4], NumberStyles.Float, CultureInfo.InvariantCulture, out var r) ? r : 0;
                string ram = rssKb >= 1048576 ? $"{rssKb / 1048576:N1} GB" : rssKb >= 1024 ? $"{rssKb / 1024:N0} MB" : $"{rssKb:N0} KB";
                t.AddRow(new Markup($"[#a9b1d6]{f[0]}[/]"), new Markup(Markup.Escape(f[1])), new Markup($"[#a9b1d6]{Markup.Escape(f[2])}[/]"),
                         new Markup($"[{(Formatting.Percent(f[3]) > 50 ? "#e0af68" : "white")}]{f[3]}[/]"), new Markup(ram), new Markup($"[#7dcfff]{Markup.Escape(f[5])}[/]"));
            }
            content = new Rows(new Markup($"[#737aa2]{I18n.T("{0} process(es)", rows.Count)} · {I18n.T("updated {0:HH:mm:ss}", _viewTime)}[/]"), t);
        }
        else content = LoadingView();
        return new Spectre.Console.Panel(content) { Border = BoxBorder.Rounded, BorderStyle = new Style(Theme.Purple), Expand = true, Padding = new Padding(1, 0) }
            .Header($" [bold]{I18n.T("Processes")}[/] · [bold white]{Markup.Escape(c.Name)}[/] ");
    }

    IRenderable UsageView(int width)
    {
        var c = _current!;
        IRenderable content;
        if (_viewData is Dictionary<string, string> s)
        {
            int wb = Math.Clamp(width / 3, 20, 50);
            double cpu = Formatting.Percent(s.GetValueOrDefault("CPUPerc", "0")), mem = Formatting.Percent(s.GetValueOrDefault("MemPerc", "0"));
            var g = new Grid().AddColumn(new GridColumn().NoWrap().PadRight(3)).AddColumn(new GridColumn().NoWrap().PadRight(2)).AddColumn(new GridColumn());
            g.AddRow(new Markup("[bold]CPU[/]"), new Markup(Formatting.Bar(cpu, wb, cpu > 80 ? "#f7768e" : "#9ece6a")), new Markup($"[bold]{cpu:N1} %[/]  [#565f89]{I18n.T("(100 % = one core)")}[/]"));
            g.AddRow(new Markup(""), new Markup($"[#9ece6a]{Formatting.Sparkline(_cpuHistory, wb)}[/]"), new Markup($"[#565f89]{I18n.T("last {0} s", _cpuHistory.Count * 3)}[/]"));
            g.AddRow(new Markup(" "), new Markup(" "), new Markup(" "));
            g.AddRow(new Markup("[bold]RAM[/]"), new Markup(Formatting.Bar(mem, wb, mem > 80 ? "#f7768e" : "#7dcfff")), new Markup($"[bold]{Markup.Escape(s.GetValueOrDefault("MemUsage", ""))}[/]  [#565f89]({mem:N1} %)[/]"));
            g.AddRow(new Markup(" "), new Markup(" "), new Markup(" "));
            var net = s.GetValueOrDefault("NetIO", " / ").Split(" / ");
            var disk = s.GetValueOrDefault("BlockIO", " / ").Split(" / ");
            g.AddRow(new Markup($"[bold]{I18n.T("Network")}[/]"), new Markup($"↓ [bold]{Markup.Escape(net.ElementAtOrDefault(0) ?? "")}[/]   ↑ [bold]{Markup.Escape(net.ElementAtOrDefault(1) ?? "")}[/]"), new Markup($"[#565f89]{I18n.T("received / sent")}[/]"));
            g.AddRow(new Markup($"[bold]{I18n.T("Disk")}[/]"), new Markup($"{I18n.T("read")} [bold]{Markup.Escape(disk.ElementAtOrDefault(0) ?? "")}[/]   {I18n.T("write")} [bold]{Markup.Escape(disk.ElementAtOrDefault(1) ?? "")}[/]"), new Markup(""));
            g.AddRow(new Markup($"[bold]{I18n.T("Processes")}[/]"), new Markup($"[bold]{Markup.Escape(s.GetValueOrDefault("PIDs", ""))}[/]"), new Markup(""));
            content = new Rows(new Markup($"[#737aa2]{I18n.T("updated {0:HH:mm:ss}", _viewTime)}[/]\n"), g);
        }
        else content = LoadingView();
        return new Spectre.Console.Panel(content) { Border = BoxBorder.Rounded, BorderStyle = new Style(Theme.Green), Expand = true, Padding = new Padding(2, 1) }
            .Header($" [bold]{I18n.T("Usage")}[/] · [bold white]{Markup.Escape(c.Name)}[/] ");
    }

    IRenderable AboutView()
    {
        string K(string k) => Formatting.KeyCap(k);
        var links = new Grid().AddColumn(new GridColumn().NoWrap().PadRight(2)).AddColumn(new GridColumn().NoWrap().PadRight(3)).AddColumn(new GridColumn());
        links.AddRow(new Markup(K("1")), new Markup("[#737aa2]Web[/]"), new Markup($"[#7dcfff]{Markup.Escape(About.Web)}[/]"));
        links.AddRow(new Markup(K("2")), new Markup("[#737aa2]GitHub[/]"), new Markup($"[#7dcfff]{Markup.Escape(About.GitHub)}[/]"));
        links.AddRow(new Markup(K("3")), new Markup("[#737aa2]Ko-fi[/]"), new Markup($"[#7dcfff]{Markup.Escape(About.KoFi)}[/]  [#565f89]{Markup.Escape(I18n.T("to support the project"))}[/]"));
        links.AddRow(new Markup(K("4")), new Markup($"[#737aa2]{Markup.Escape(I18n.T("Project"))}[/]"), new Markup($"[#7dcfff]{Markup.Escape(About.Project)}[/]"));
        links.AddRow(new Markup(""), new Markup($"[#737aa2]{Markup.Escape(I18n.T("Contact"))}[/]"), new Markup($"[white]{Markup.Escape(About.Contact)}[/]"));
        var content = new Rows(
            new Markup($"[bold #c0caf5]VirtualDockerLab[/] [#737aa2]{Markup.Escape(Config.Version ?? "")}[/]"),
            new Markup($"[#a9b1d6]{Markup.Escape(I18n.T("Docker Engine on Windows inside a VMware Workstation VM that powers on by itself when you need it."))}[/]"),
            new Markup(""),
            new Markup($"[bold white]{Markup.Escape(I18n.T("Made by {0}", About.Author))}[/]"),
            new Markup($"[#a9b1d6]{Markup.Escape(I18n.T("I've been a software engineer for over 9 years and I'm passionate about programming and drinking coffee/tea while solving the world's problems!"))}[/]"),
            new Markup(""),
            links);
        return new Spectre.Console.Panel(content) { Border = BoxBorder.Rounded, BorderStyle = new Style(Theme.Purple), Expand = true, Padding = new Padding(2, 1) }
            .Header($" [bold]{I18n.T("About")}[/] ");
    }

    IRenderable LanguageView()
    {
        var rows = new List<IRenderable>();
        for (int i = 0; i < _languages.Count; i++)
        {
            string code = _languages[i];
            string name = Markup.Escape(I18n.NativeName(code));
            string inUse = code == I18n.Current ? $"  [#565f89]{Markup.Escape(I18n.T("in use"))}[/]" : "";
            rows.Add(i == _languageIndex
                ? new Markup($"[bold #9ece6a]►[/] [bold white]{name}[/] [#737aa2]{code}[/]{inUse}")
                : new Markup($"  [#a9b1d6]{name}[/] [#737aa2]{code}[/]{inUse}"));
        }
        if (rows.Count == 0) rows.Add(new Markup(""));
        return new Spectre.Console.Panel(new Rows(rows)) { Border = BoxBorder.Rounded, BorderStyle = new Style(Theme.Cyan), Expand = true, Padding = new Padding(2, 1) }
            .Header($" [bold]{I18n.T("Language")}[/] ");
    }

    IRenderable DetailsView()
    {
        var c = _current!;
        IRenderable content;
        if (_viewData is List<(string, string)> rows)
        {
            var g = new Grid().AddColumn(new GridColumn().NoWrap().PadRight(3)).AddColumn(new GridColumn());
            foreach (var (k, v) in rows) g.AddRow(new Markup($"[#737aa2]{Markup.Escape(k)}[/]"), new Markup(k == I18n.T("Variables") ? $"[#565f89]{Markup.Escape(v)}[/]" : $"[white]{Markup.Escape(v)}[/]"));
            content = g;
        }
        else content = LoadingView();
        return new Spectre.Console.Panel(content) { Border = BoxBorder.Rounded, BorderStyle = new Style(Theme.Blue), Expand = true, Padding = new Padding(2, 1) }
            .Header($" [bold]{I18n.T("Details")}[/] · [bold white]{Markup.Escape(c.Name)}[/] ");
    }

    IRenderable ConfirmView()
    {
        var running = _containers.Where(c => c.IsRunning).Select(c => c.Name).ToList();
        string detail = _listTime == null || _listError != null
            ? $"[#e0af68]{I18n.T("Could not read the container list:")}[/]\n{I18n.T("it is not known whether any is running.")}"
            : $"{I18n.T("{0} container(s) running:", $"[bold #e0af68]{running.Count}[/]")}\n[#e0af68]{Markup.Escape(string.Join(", ", running))}[/]";
        var txt = $"\n[bold]{I18n.T("Shut down the Docker VM?")}[/]\n\n{detail}\n\n[#737aa2]{I18n.T("They will be stopped.")}[/]\n\n{Formatting.KeyCap(I18n.T("Y"))} {I18n.T("yes, shut down")}     {Formatting.KeyCap(I18n.T("N"))} {I18n.T("no")}\n";
        return new Spectre.Console.Panel(Align.Center(new Markup(txt).Justify(Justify.Center), VerticalAlignment.Middle))
        { Border = BoxBorder.Rounded, BorderStyle = new Style(Theme.Red), Expand = true };
    }
}

/// <summary>Colors of the interface: the Tokyo Night palette, the same one the window uses.</summary>
static class Theme
{
    public static readonly Color Green = new(0x9e, 0xce, 0x6a), Amber = new(0xe0, 0xaf, 0x68), Red = new(0xf7, 0x76, 0x8e),
        Blue = new(0x7a, 0xa2, 0xf7), Cyan = new(0x7d, 0xcf, 0xff), Purple = new(0xbb, 0x9a, 0xf7),
        Dim = new(0x56, 0x5f, 0x89), Border = new(0x41, 0x48, 0x68);
}

/// <summary>Settings of the console window: VT sequences, no quick edit, and a dark title bar.</summary>
static class ConsoleWindow
{
    [DllImport("kernel32.dll")] static extern IntPtr GetStdHandle(int n);
    [DllImport("kernel32.dll")] static extern bool GetConsoleMode(IntPtr h, out uint m);
    [DllImport("kernel32.dll")] static extern bool SetConsoleMode(IntPtr h, uint m);
    [DllImport("kernel32.dll")] static extern IntPtr GetConsoleWindow();
    [DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr h, int attr, ref int val, int size);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr LoadImage(IntPtr inst, string name, uint type, int cx, int cy, uint load);
    [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] static extern uint GetDpiForWindow(IntPtr h);
    static string? _icon;

    [StructLayout(LayoutKind.Sequential)] struct POINT { public int X, Y; }
    [StructLayout(LayoutKind.Sequential)] struct RECT { public int L, T, R, B; }
    [StructLayout(LayoutKind.Sequential)] struct WINDOWPLACEMENT { public int length, flags, showCmd; public POINT ptMin, ptMax; public RECT rc; }
    [StructLayout(LayoutKind.Sequential)] struct MONITORINFO { public int cbSize; public RECT rcMonitor, rcWork; public uint dwFlags; }
    [DllImport("user32.dll")] static extern bool GetWindowPlacement(IntPtr h, ref WINDOWPLACEMENT p);
    [DllImport("user32.dll")] static extern bool SetWindowPlacement(IntPtr h, ref WINDOWPLACEMENT p);
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] static extern IntPtr MonitorFromRect(ref RECT r, uint flags);
    [DllImport("user32.dll")] static extern IntPtr MonitorFromWindow(IntPtr h, uint flags);
    [DllImport("user32.dll")] static extern bool GetMonitorInfo(IntPtr m, ref MONITORINFO i);
    [DllImport("user32.dll")] static extern IntPtr SetThreadDpiAwarenessContext(IntPtr c);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr h);
    static string _position = "";

    static MONITORINFO QueryMonitor(IntPtr m) { var i = new MONITORINFO { cbSize = Marshal.SizeOf<MONITORINFO>() }; GetMonitorInfo(m, ref i); return i; }

    /// <summary>
    /// Where the window is, as "left,top,right,bottom,maximized", in SetWindowPlacement coordinates.
    /// When it is in view its real place is taken (GetWindowPlacement does not reflect a window snapped to half the
    /// screen, and for a maximized one it gives the previous place, which can be on another monitor); when minimized,
    /// the place it will go back to.
    /// </summary>
    static string? ReadPosition(IntPtr w, out WINDOWPLACEMENT p)
    {
        p = new WINDOWPLACEMENT { length = Marshal.SizeOf<WINDOWPLACEMENT>() };
        if (w == IntPtr.Zero || !GetWindowPlacement(w, ref p)) return null;
        var r = p.rc;
        bool max;
        if (IsIconic(w)) max = (p.flags & 2) != 0;
        else if (p.showCmd == 3)
        {
            max = true;
            IntPtr mv = MonitorFromWindow(w, 2), mr = MonitorFromRect(ref r, 2);
            if (mv != mr && mv != IntPtr.Zero && mr != IntPtr.Zero)
            {
                // Maximized on a monitor other than the one of its normal size: that size is moved to the monitor where it is.
                RECT a = QueryMonitor(mr).rcMonitor, b = QueryMonitor(mv).rcMonitor;
                int dx = b.L - a.L, dy = b.T - a.T;
                r = new RECT { L = r.L + dx, T = r.T + dy, R = r.R + dx, B = r.B + dy };
            }
        }
        else
        {
            max = false;
            if (GetWindowRect(w, out var real) && real.R - real.L >= 200)
            {
                var m = QueryMonitor(MonitorFromRect(ref real, 2));
                int dx = m.rcWork.L - m.rcMonitor.L, dy = m.rcWork.T - m.rcMonitor.T; // from screen to work area
                r = new RECT { L = real.L - dx, T = real.T - dy, R = real.R - dx, B = real.B - dy };
            }
        }
        return $"{r.L},{r.T},{r.R},{r.B},{(max ? 1 : 0)}";
    }

    /// <summary>
    /// Puts the window back in the place (and on the monitor) where it was last time, without taking it out of
    /// minimized. If that monitor is no longer connected it does nothing: the window stays where Windows puts it and the
    /// saved position is kept in case the monitor comes back.
    /// </summary>
    public static void RestorePosition()
    {
        var w = GetConsoleWindow();
        if (w == IntPtr.Zero) return;
        var previous = IntPtr.Zero;
        try
        {
            previous = SetThreadDpiAwarenessContext((IntPtr)(-4)); // real coordinates on any monitor
            _position = ReadPosition(w, out var p) ?? "";
            if (!File.Exists(Config.WindowFile)) return;
            var n = File.ReadAllText(Config.WindowFile).Split(',').Select(x => int.Parse(x.Trim())).ToArray();
            if (n.Length < 5 || n[2] - n[0] < 200 || n[3] - n[1] < 100) return;
            // The title bar has to land on a connected monitor.
            var titleBar = new RECT { L = n[0] + 40, T = n[1], R = n[2] - 40, B = n[1] + 30 };
            if (MonitorFromRect(ref titleBar, 0) == IntPtr.Zero) return;
            bool minimized = IsIconic(w) || p.showCmd is 2 or 6 or 7;
            p.rc = new RECT { L = n[0], T = n[1], R = n[2], B = n[3] };
            p.flags = minimized && n[4] == 1 ? 2 : 0;               // when restored, it comes back maximized
            p.showCmd = minimized ? 7 : 4;                           // never activating it (maximizing would activate it)
            if (SetWindowPlacement(w, ref p)) _position = string.Join(",", n.Take(5));
        }
        catch { }
        finally { if (previous != IntPtr.Zero) SetThreadDpiAwarenessContext(previous); }
    }

    /// <summary>Saves the window position if it changed (the user moved it, resized it or moved it to another monitor).</summary>
    public static void SavePosition()
    {
        var previous = IntPtr.Zero;
        try
        {
            previous = SetThreadDpiAwarenessContext((IntPtr)(-4));
            var w = GetConsoleWindow();
            if (w == IntPtr.Zero || IsIconic(w)) return; // minimized, nothing is known beyond what is already saved
            var s = ReadPosition(w, out _);
            if (s == null || s == _position) return;
            File.WriteAllText(Config.WindowFile, s);
            _position = s;
        }
        catch { }
        finally { if (previous != IntPtr.Zero) SetThreadDpiAwarenessContext(previous); }
    }

    /// <summary>Puts the whale with the state dot on the window and on the taskbar: running, stopping or stopped.</summary>
    public static void SetIcon(string state)
    {
        if (_icon == state) return;
        _icon = state;
        try
        {
            var w = GetConsoleWindow();
            // The user's own icons, if they put them in %LOCALAPPDATA%\docker-vm\icons; otherwise the program's.
            string name = $"docker-vm-{state}.ico";
            if (w == IntPtr.Zero) return;
            uint dpi = 96;
            try { dpi = Math.Max(96, GetDpiForWindow(w)); } catch { }
            int small = (int)(16 * dpi / 96), big = (int)(32 * dpi / 96);
            IntPtr hSmall = IntPtr.Zero, hBig = IntPtr.Zero;
            // The user's first; if it does not exist or cannot be loaded, the program's.
            foreach (var path in new[] { System.IO.Path.Combine(Config.DataFolder, "icons", name), System.IO.Path.Combine(AppContext.BaseDirectory, "icons", name) })
            {
                if (!System.IO.File.Exists(path)) continue;
                hSmall = LoadImage(IntPtr.Zero, path, 1, small, small, 0x10);    // IMAGE_ICON, LR_LOADFROMFILE
                hBig = LoadImage(IntPtr.Zero, path, 1, big, big, 0x10);
                if (hSmall != IntPtr.Zero && hBig != IntPtr.Zero) break;
            }
            if (hSmall != IntPtr.Zero) SendMessage(w, 0x80, IntPtr.Zero, hSmall);   // WM_SETICON, ICON_SMALL
            if (hBig != IntPtr.Zero) SendMessage(w, 0x80, (IntPtr)1, hBig);   // ICON_BIG: the one on the taskbar
        }
        catch { }
    }

    public static void Setup()
    {
        RestorePosition();
        try
        {
            var output = GetStdHandle(-11);
            if (GetConsoleMode(output, out var m)) SetConsoleMode(output, m | 0x0004 | 0x0001); // VT + processed output
            var input = GetStdHandle(-10);
            if (GetConsoleMode(input, out var e)) SetConsoleMode(input, (e | 0x0080) & ~0x0040u); // extended flags, no quick edit
            var w = GetConsoleWindow();
            int dark = 1;
            if (w != IntPtr.Zero) DwmSetWindowAttribute(w, 20, ref dark, 4); // DWMWA_USE_IMMERSIVE_DARK_MODE
            SetIcon("running");
        }
        catch { }
    }
}

static class Program
{
    static int Main()
    {
        if (Config.Error != null)
        {
            Console.WriteLine(I18n.T("docker-vm panel: {0}", Config.Error));
            Console.WriteLine(I18n.T("Press a key to close."));
            try { Console.ReadKey(true); } catch { }
            return 1;
        }
        using var mutex = new Mutex(true, Config.MutexName, out bool created);
        if (!created) return 0;
        ConsoleWindow.Setup();
        CloseHandler.Install();
        SessionEnd.Install();
        try { new Dashboard().Run(); ConsoleWindow.SavePosition(); }
        catch (Exception e)
        {
            PanelLog.Write(I18n.T("Panel error: {0}", e));
            Console.Write("\x1b[?25h\x1b[?1049l");
            Console.WriteLine(I18n.T("The panel failed: {0}", e.Message));
            Console.WriteLine(I18n.T("The VM is still running. Details in {0}", Config.LogFile));
            Console.WriteLine(I18n.T("To shut it down, close this window with the X."));
            Console.WriteLine(I18n.T("If you press a key, the panel closes and the VM keeps running; it will open again with the next docker command."));
            try { Console.ReadKey(true); } catch { }
        }
        finally { ChildProcesses.KillAll(); }
        return 0;
    }
}
