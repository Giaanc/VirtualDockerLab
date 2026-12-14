// vmdock: panel de la VM de Docker (docker-vm).
// Se abre minimizado en la consola clásica (conhost) cada vez que la VM se enciende (lo lanza docker-vm.ps1 con la tarea
// programada "docker-vm - ventana indicadora"). Muestra los contenedores, su actividad, su log, procesos, consumo
// y detalles. Ctrl+C en el menú apaga la VM (pregunta si hay contenedores en marcha); cerrar la ventana la apaga
// sin preguntar; si la VM se apaga por otro camino, el panel lo indica y se cierra.
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Net.Http;
using Spectre.Console;
using Spectre.Console.Rendering;

namespace PanelDockerVm;

/// <summary>
/// Configuración. Lo propio de cada equipo (dónde está vmrun.exe y cuál es la VM) se lee de
/// %LOCALAPPDATA%\docker-vm\config.json, que escribe instalar.ps1. En esa carpeta quedan también el
/// registro del panel y la posición de la ventana.
/// </summary>
static class Cfg
{
    public static readonly string Carpeta = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "docker-vm");
    public static readonly string Archivo = Path.Combine(Carpeta, "config.json");
    public static readonly string Vmrun = @"C:\Program Files\VMware\VMware Workstation\vmrun.exe";
    public static readonly string Vmx = "";
    public const string Host = "ssh://docker-vm-panel";   // alias SSH sin encendido automático (la VM ya está encendida)
    public static readonly string Log = Path.Combine(Carpeta, "panel.log");
    public const string Mutex = @"Local\docker-vm-monitor";
    public static readonly string Posicion = Path.Combine(Carpeta, "panel-ventana.txt");   // dónde estaba la ventana la última vez

    /// <summary>Carpeta donde está instalado el proyecto (el repositorio).</summary>
    public static readonly string Instalacion = "";
    /// <summary>Repositorio de GitHub (dueño/nombre) donde se mira si hay una versión nueva.</summary>
    public static readonly string Repositorio = "Giaanc/vmdock";
    public static readonly bool BuscarActualizaciones = true;
    /// <summary>Versión instalada según config.json (null en instalaciones anteriores a que se guardara).</summary>
    public static readonly string? Version;
    /// <summary>Dirección alternativa del archivo VERSION (para pruebas o copias propias del repositorio).</summary>
    public static readonly string? UrlVersion;

    /// <summary>Por qué no se pudo usar la configuración; null si está bien.</summary>
    public static readonly string? Error;

    static Cfg()
    {
        try
        {
            Directory.CreateDirectory(Carpeta);
            using var doc = JsonDocument.Parse(File.ReadAllText(Archivo));
            var raiz = doc.RootElement;
            // Un valor de otro tipo en una clave opcional no debe impedir que el panel arranque: se ignora.
            string? Texto(string clave) => raiz.TryGetProperty(clave, out var v) && v.ValueKind == JsonValueKind.String && v.GetString() is { Length: > 0 } s ? s : null;
            Vmrun = Texto("vmrun") ?? Vmrun;
            Vmx = Texto("vmx") ?? Vmx;
            Instalacion = Texto("instalacion") ?? Instalacion;
            Repositorio = Texto("repositorio") ?? Repositorio;
            UrlVersion = Texto("urlVersion");
            Version = Texto("version");
            if (raiz.TryGetProperty("buscarActualizaciones", out var b) && (b.ValueKind == JsonValueKind.False || string.Equals(Texto("buscarActualizaciones"), "false", StringComparison.OrdinalIgnoreCase)))
                BuscarActualizaciones = false;
            if (Vmx.Length == 0) Error = $"En {Archivo} falta \"vmx\" (la ruta del archivo .vmx de la VM).";
            else if (!File.Exists(Vmrun)) Error = $"No se encuentra vmrun.exe en {Vmrun}. Revisa \"vmrun\" en {Archivo}.";
        }
        catch (FileNotFoundException) { Error = $"Falta {Archivo}. Ejecuta instalar.ps1."; }
        catch (Exception e) { Error = $"No se pudo leer {Archivo}: {e.Message}"; }
    }
}

/// <summary>
/// Aviso de versión nueva. Como mucho una vez al día se lee el archivo VERSION publicado en el repositorio y se
/// compara con el de la carpeta instalada. Solo avisa: actualizar lo decide el usuario (tecla U, o actualizar.ps1).
/// Se desactiva con "buscarActualizaciones": false en config.json.
/// </summary>
static class Actualizacion
{
    static string Cache => Path.Combine(Cfg.Carpeta, "actualizacion.json");

    // Siempre con tres componentes: para System.Version, 1.1.0 es mayor que 1.1.
    static Version? Leer(string? texto) =>
        texto != null && Regex.IsMatch(texto.Trim(), @"^\d+(\.\d+){1,3}$") && Version.TryParse(texto.Trim(), out var v)
            ? new Version(v.Major, v.Minor, Math.Max(0, v.Build)) : null;

    public static Version? Instalada()
    {
        // Lo instalado lo dice config.json; el archivo VERSION del código solo vale si aquel no lo trae.
        if (Leer(Cfg.Version) is { } v) return v;
        try { return Cfg.Instalacion.Length == 0 ? null : Leer(File.ReadLines(Path.Combine(Cfg.Instalacion, "VERSION")).FirstOrDefault()); }
        catch { return null; }
    }

    /// <summary>
    /// Devuelve la versión publicada si es más nueva que la instalada, "" si no lo es, y null si no se pudo saber
    /// (sin red, por ejemplo): en ese caso se conserva lo que ya se supiera.
    /// </summary>
    public static string? Comprobar()
    {
        if (!Cfg.BuscarActualizaciones) return "";
        var local = Instalada();
        if (local == null) return null;
        Version? remota = null;
        try
        {
            // Lo consultado en las últimas 24 h vale; así no se hace una petición cada vez que se abre el panel.
            using var doc = JsonDocument.Parse(File.ReadAllText(Cache));
            var raiz = doc.RootElement;
            if (DateTime.TryParse(raiz.GetProperty("comprobado").GetString(), CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out var cuando)
                && DateTime.UtcNow - cuando.ToUniversalTime() is var edad && edad >= TimeSpan.Zero && edad.TotalHours < 24)
                remota = Leer(raiz.GetProperty("publicada").GetString());
        }
        catch { }
        if (remota == null)
        {
            try
            {
                string url = Cfg.UrlVersion ?? $"https://raw.githubusercontent.com/{Cfg.Repositorio}/main/VERSION";
                using var http = new HttpClient { Timeout = TimeSpan.FromSeconds(6) };
                remota = Leer(http.GetStringAsync(url).GetAwaiter().GetResult().Split('\n')[0]);
                if (remota != null)
                    File.WriteAllText(Cache, JsonSerializer.Serialize(new Dictionary<string, string> { ["comprobado"] = DateTime.UtcNow.ToString("o", CultureInfo.InvariantCulture), ["publicada"] = remota.ToString() }));
            }
            catch { }
        }
        if (remota == null) return null;
        return remota > local ? remota.ToString() : "";
    }

    /// <summary>Abre actualizar.ps1 en una ventana propia. Devuelve false si no se pudo.</summary>
    public static bool Abrir()
    {
        try
        {
            string script = Path.Combine(Cfg.Instalacion, "actualizar.ps1");
            if (!File.Exists(script)) return false;
            string ps = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
            Process.Start(new ProcessStartInfo(ps, $"-NoProfile -ExecutionPolicy Bypass -File \"{script}\" -Pausa") { UseShellExecute = true })?.Dispose();
            return true;
        }
        catch { return false; }
    }
}

static class Registro
{
    static readonly object L = new();
    public static void Escribir(string m)
    {
        lock (L)
        {
            try
            {
                var fi = new FileInfo(Cfg.Log);
                if (fi.Exists && fi.Length > 1_048_576) File.WriteAllText(Cfg.Log, "");
                File.AppendAllText(Cfg.Log, $"{DateTime.Now:yyyy-MM-dd HH:mm:ss} {m}{Environment.NewLine}");
            }
            catch { }
        }
    }
}

/// <summary>Proceso cuya salida (normal y de error) se va acumulando en una cola, línea a línea.</summary>
sealed class Flujo : IDisposable
{
    readonly Process _p;
    public readonly ConcurrentQueue<(bool Err, string Linea)> Lineas = new();
    public bool Vivo { get { try { return !_p.HasExited; } catch { return false; } } }

    public Flujo(string exe, IEnumerable<string> args)
    {
        var psi = new ProcessStartInfo(exe)
        {
            UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardOutput = true, RedirectStandardError = true,
            StandardOutputEncoding = Encoding.UTF8, StandardErrorEncoding = Encoding.UTF8,
        };
        foreach (var a in args) psi.ArgumentList.Add(a);
        _p = new Process { StartInfo = psi };
        _p.OutputDataReceived += (_, e) => { if (e.Data != null) Lineas.Enqueue((false, e.Data)); };
        _p.ErrorDataReceived += (_, e) => { if (e.Data != null) Lineas.Enqueue((true, e.Data)); };
        _p.Start();
        Hijos.Anotar(_p);
        _p.BeginOutputReadLine();
        _p.BeginErrorReadLine();
    }

    public void Dispose()
    {
        Hijos.Quitar(_p);
        try { if (!_p.HasExited) _p.Kill(true); } catch { }
        try { _p.Dispose(); } catch { }
    }
}

/// <summary>
/// Los procesos docker (y sus ssh) que el panel tiene abiertos. Al salir se cierran todos: corren sin consola,
/// así que cerrar la ventana no los alcanza y se quedarían colgados de una VM que se está apagando.
/// </summary>
static class Hijos
{
    static readonly ConcurrentDictionary<int, Process> _vivos = new();
    public static void Anotar(Process p) { try { _vivos[p.Id] = p; } catch { } }
    public static void Quitar(Process p) { try { _vivos.TryRemove(p.Id, out _); } catch { } }
    public static void CerrarTodos()
    {
        // Se quita cada uno por su clave: un Clear() al final borraria sin cerrar los que se anotaran entretanto.
        foreach (var par in _vivos.ToArray())
        {
            try { if (!par.Value.HasExited) par.Value.Kill(true); } catch { }
            _vivos.TryRemove(par.Key, out _);
        }
    }
}

/// <summary>Reloj que solo avanza: para plazos y esperas, que no deben notar un cambio de hora del sistema.</summary>
static class Reloj
{
    static readonly DateTime _inicio = DateTime.UtcNow;
    static readonly Stopwatch _sw = Stopwatch.StartNew();
    public static DateTime Ahora => _inicio + _sw.Elapsed;
}

static class Docker
{
    public static readonly string Exe = Buscar("docker.exe") ?? "docker";

    static string? Buscar(string nombre)
    {
        foreach (var d in (Environment.GetEnvironmentVariable("PATH") ?? "").Split(';', StringSplitOptions.RemoveEmptyEntries))
        {
            try { var f = Path.Combine(d.Trim(), nombre); if (File.Exists(f)) return f; } catch { }
        }
        return null;
    }

    static IEnumerable<string> Args(string[] a) => new[] { "-H", Cfg.Host }.Concat(a);

    public static (int Codigo, string Salida, string Error) Ejecutar(int timeoutMs, params string[] a)
    {
        var psi = new ProcessStartInfo(Exe)
        {
            UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardOutput = true, RedirectStandardError = true,
            StandardOutputEncoding = Encoding.UTF8, StandardErrorEncoding = Encoding.UTF8,
        };
        foreach (var x in Args(a)) psi.ArgumentList.Add(x);
        Process? p = null;
        try
        {
            p = Process.Start(psi)!;
            Hijos.Anotar(p);
            var o = p.StandardOutput.ReadToEndAsync();
            var e = p.StandardError.ReadToEndAsync();
            if (!p.WaitForExit(timeoutMs)) { try { p.Kill(true); } catch { } return (-1, "", "tiempo agotado"); }
            p.WaitForExit();
            return (p.ExitCode, o.Result, e.Result);
        }
        catch (Exception ex) { return (-1, "", ex.Message); }
        finally { if (p != null) { Hijos.Quitar(p); try { p.Dispose(); } catch { } } }
    }

    public static Flujo Seguir(params string[] a) => new(Exe, Args(a));
}

static class Vm
{
    /// <summary>
    /// false solo si vmrun contestó bien y la VM no está en su lista. Ante cualquier duda (vmrun falla, no contesta
    /// o contesta algo raro) devuelve true: es preferible un panel de más que una VM encendida sin panel.
    /// </summary>
    public static bool Encendida()
    {
        try
        {
            var psi = new ProcessStartInfo(Cfg.Vmrun, "-T ws list") { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true };
            using var p = Process.Start(psi)!;
            var lectura = p.StandardOutput.ReadToEndAsync();
            if (!p.WaitForExit(10_000)) { try { p.Kill(true); } catch { } return true; }
            p.WaitForExit();
            string s = lectura.Result;
            if (p.ExitCode != 0 || !s.Contains("Total running VMs", StringComparison.OrdinalIgnoreCase)) return true;
            var rutas = s.Split('\n').Select(l => l.Trim()).Where(l => l.Length > 0 && !l.StartsWith("Total running VMs", StringComparison.OrdinalIgnoreCase)).ToList();
            // Una ruta listada que no existe tal como se lee es una ruta con letras que la consola no supo
            // representar: podría ser la nuestra, así que cuenta como encendida.
            return rutas.Any(l => MismaRuta(l, Cfg.Vmx)) || rutas.Any(l => !File.Exists(l));
        }
        catch { return true; }
    }

    /// <summary>
    /// Compara dos rutas sin distinguir mayúsculas y tratando cualquier tramo de letras no ASCII como igual: vmrun
    /// escribe la ruta en una codificación que no tiene por qué ser la de esta consola, y una tilde mal leída no
    /// debe hacer pasar por apagada una VM encendida.
    /// </summary>
    public static bool MismaRuta(string a, string b)
    {
        static string Norm(string x)
        {
            x = x.Trim().Trim('"');
            if (x.Length == 0) return "";
            try { x = Path.GetFullPath(x); } catch { }
            return Regex.Replace(x.Replace('/', '\\').TrimEnd('\\').ToLowerInvariant(), @"[^\x00-\x7F]+", "?");
        }
        string na = Norm(a);
        return na.Length > 0 && na == Norm(b);
    }

    static string MarcaApagando => Path.Combine(Cfg.Carpeta, "apagando.txt");
    public static void QuitarMarcaApagando() { try { File.Delete(MarcaApagando); } catch { } }

    /// <summary>Pide a VMware el apagado ordenado. Devuelve el proceso de vmrun (o null) para poder ver si falló.</summary>
    public static Process? PedirApagado()
    {
        // Marca para docker-vm.ps1: si alguien usa docker mientras la VM termina de apagarse, tiene que esperar a
        // que acabe y volver a encenderla, en vez de conectar con una VM que se está yendo.
        try { File.WriteAllText(MarcaApagando, DateTime.UtcNow.Ticks.ToString(CultureInfo.InvariantCulture)); } catch { }
        return Process.Start(new ProcessStartInfo(Cfg.Vmrun, $"-T ws stop \"{Cfg.Vmx}\" soft") { UseShellExecute = false, CreateNoWindow = true });
    }

    /// <summary>
    /// El proceso de VMware que corresponde a esta VM. Si hay varias VMs encendidas se elige el que arrancó más
    /// cerca del momento en que VMware creó el candado (.lck) en la carpeta de esta.
    /// </summary>
    public static Process? Proceso()
    {
        static DateTime Inicio(Process p) { try { return p.StartTime; } catch { return DateTime.MinValue; } }
        var todos = Process.GetProcessesByName("vmware-vmx");
        if (todos.Length <= 1) return todos.FirstOrDefault();
        try
        {
            var candados = Directory.GetDirectories(Path.GetDirectoryName(Cfg.Vmx)!, "*.lck");
            if (candados.Length > 0)
            {
                var c = candados.Max(Directory.GetCreationTime);
                return todos.OrderBy(p => Math.Abs((Inicio(p) - c).TotalSeconds)).First();
            }
        }
        catch { }
        return todos.OrderByDescending(Inicio).First();
    }
}

/// <summary>Cerrar la ventana pide el apagado ordenado de la VM.</summary>
static class Cierre
{
    delegate bool Manejador(int tipo);
    [DllImport("kernel32.dll")] static extern bool SetConsoleCtrlHandler(Manejador h, bool add);
    static Manejador? _m;
    public static volatile bool Saliendo;

    public static void Instalar() { _m = AlCerrar; SetConsoleCtrlHandler(_m, true); }

    static bool AlCerrar(int tipo)
    {
        // 2 = ventana cerrada. 5 (cierre de sesión) y 6 (apagado del equipo) se atienden por si llegan, pero Windows
        // no se los entrega a un programa de consola que usa user32, como este: de eso se ocupa FinDeSesion.
        // Ctrl+C se lee como tecla.
        if (tipo != 2 && tipo != 5 && tipo != 6) return tipo == 0 || tipo == 1;
        if (Saliendo) return false;
        Saliendo = true;
        Ventana.GuardarPosicion();
        Registro.Escribir($"Ventana cerrada (señal {tipo}): se pide el apagado ordenado de la VM.");
        try { Vm.PedirApagado()?.Dispose(); Hijos.CerrarTodos(); Thread.Sleep(2500); Hijos.CerrarTodos(); }
        catch (Exception e) { Registro.Escribir("Error al pedir el apagado: " + e.Message); }
        return true;
    }
}

/// <summary>
/// Apagado ordenado de la VM cuando Windows cierra la sesión, se reinicia o se apaga. El aviso de consola no sirve
/// para esto (ver Cierre), así que se crea una ventana propia, nunca visible, que recibe WM_QUERYENDSESSION.
/// Mientras la VM se apaga se pide a Windows que espere (ShutdownBlockReasonCreate).
/// </summary>
static class FinDeSesion
{
    delegate IntPtr Procedimiento(IntPtr h, uint m, IntPtr w, IntPtr l);
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct WNDCLASS
    {
        public uint style; public Procedimiento lpfnWndProc; public int cbClsExtra, cbWndExtra;
        public IntPtr hInstance, hIcon, hCursor, hbrBackground; public string? lpszMenuName; public string lpszClassName;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct MSG { public IntPtr hwnd; public uint message; public IntPtr wParam, lParam; public uint time; public int x, y; }
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern ushort RegisterClassW(ref WNDCLASS c);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr CreateWindowExW(uint ex, string clase, string nombre, uint estilo, int x, int y, int w, int h, IntPtr padre, IntPtr menu, IntPtr inst, IntPtr param);
    [DllImport("user32.dll")] static extern IntPtr DefWindowProcW(IntPtr h, uint m, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] static extern int GetMessageW(out MSG m, IntPtr h, uint min, uint max);
    [DllImport("user32.dll")] static extern IntPtr DispatchMessageW(ref MSG m);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool ShutdownBlockReasonCreate(IntPtr h, string motivo);
    [DllImport("user32.dll")] static extern bool ShutdownBlockReasonDestroy(IntPtr h);
    [DllImport("kernel32.dll")] static extern IntPtr GetModuleHandleW(IntPtr nombre);

    public const string Clase = "docker-vm-fin-de-sesion";
    static Procedimiento? _proc; // retenido en un campo para que siga vivo mientras exista la ventana

    public static void Instalar()
    {
        var hilo = new Thread(() =>
        {
            try
            {
                _proc = Atender;
                var c = new WNDCLASS { lpfnWndProc = _proc, hInstance = GetModuleHandleW(IntPtr.Zero), lpszClassName = Clase };
                if (RegisterClassW(ref c) == 0) { Registro.Escribir("Aviso de fin de sesión: no se pudo registrar la clase de ventana (error " + Marshal.GetLastWin32Error() + ")."); return; }
                // De nivel superior aunque nunca se muestre: las ventanas "solo de mensajes" no reciben este aviso.
                var h = CreateWindowExW(0, Clase, "docker-vm", 0x80000000 /* WS_POPUP */, 0, 0, 0, 0, IntPtr.Zero, IntPtr.Zero, c.hInstance, IntPtr.Zero);
                if (h == IntPtr.Zero) { Registro.Escribir("Aviso de fin de sesión: no se pudo crear la ventana (error " + Marshal.GetLastWin32Error() + ")."); return; }
                while (GetMessageW(out var m, IntPtr.Zero, 0, 0) > 0) DispatchMessageW(ref m);
            }
            catch (Exception e) { Registro.Escribir("No se pudo preparar el aviso de fin de sesión: " + e.Message); }
        })
        { IsBackground = true, Name = "fin-de-sesion" };
        hilo.Start();
    }

    static IntPtr Atender(IntPtr h, uint m, IntPtr w, IntPtr l)
    {
        const uint WM_QUERYENDSESSION = 0x0011, WM_ENDSESSION = 0x0016;
        if (m == WM_QUERYENDSESSION)
        {
            // Solo se pregunta si se puede terminar; el usuario aún puede cancelar. Aquí no se apaga nada: se avisa
            // a Windows de que habrá que esperar. Si quien pregunta es un instalador que quiere cerrar programas
            // (ENDSESSION_CLOSEAPP) y no un apagado, la VM no tiene por qué apagarse.
            if (((long)l & 0x1) == 0) ShutdownBlockReasonCreate(h, "Apagando la VM de Docker…");
            return (IntPtr)1;
        }
        if (m == WM_ENDSESSION)
        {
            bool termina = w != IntPtr.Zero, instalador = ((long)l & 0x1) != 0;
            if (termina && !instalador)
            {
                // La sesión termina de verdad. Se pide siempre (repetirlo no hace daño) y se espera siempre, también
                // si el panel ya estaba apagando la VM: Windows aguarda mientras esta función no vuelva.
                Cierre.Saliendo = true;
                Ventana.GuardarPosicion();
                Registro.Escribir("Windows cierra la sesión o se apaga: se pide el apagado ordenado de la VM.");
                try
                {
                    // Marca para docker-vm.ps1: durante el cierre de sesión ningún programa debe volver a encenderla.
                    try { File.WriteAllText(Path.Combine(Cfg.Carpeta, "fin-de-sesion.txt"), DateTime.UtcNow.Ticks.ToString(CultureInfo.InvariantCulture)); } catch { }
                    Vm.PedirApagado()?.Dispose();
                    Hijos.CerrarTodos();
                    // Hasta 150 s: si la VM está actualizando su sistema, su apagado espera a que termine.
                    var espera = Stopwatch.StartNew();
                    bool encendida = true;
                    while (espera.Elapsed.TotalSeconds < 150 && (encendida = Vm.Encendida())) Thread.Sleep(250);
                    Registro.Escribir(encendida ? "La VM seguía encendida tras 150 s de espera." : "VM apagada.");
                }
                catch (Exception e) { Registro.Escribir("Error al pedir el apagado: " + e.Message); }
            }
            ShutdownBlockReasonDestroy(h);
            return IntPtr.Zero;
        }
        return DefWindowProcW(h, m, w, l);
    }
}

sealed record Contenedor(string Id, string Nombre, string Imagen, string Estado, string Status, string Puertos)
{
    public bool EnMarcha => Estado == "running";
}

sealed record Evento(DateTime Hora, string Icono, string Color, string Texto);

static class Formato
{
    public static string Duracion(string s)
    {
        s = s.Replace("Less than a second", "<1 s").Replace("About a minute", "~1 min").Replace("About an hour", "~1 h")
             .Replace("an hour", "1 h").Replace("a minute", "1 min");
        s = Regex.Replace(s, @"(\d+) seconds?", "$1 s");
        s = Regex.Replace(s, @"(\d+) minutes?", "$1 min");
        s = Regex.Replace(s, @"(\d+) hours?", "$1 h");
        s = Regex.Replace(s, @"(\d+) days?", "$1 d");
        s = Regex.Replace(s, @"(\d+) weeks?", "$1 sem");
        s = Regex.Replace(s, @"(\d+) months?", "$1 meses");
        s = Regex.Replace(s, @"(\d+) years?", "$1 años");
        return s;
    }

    /// <summary>Estado legible, tiempo y color a partir de State y Status de docker ps.</summary>
    public static (string Estado, string Tiempo, string Color) Estado(Contenedor c)
    {
        var st = c.Status ?? "";
        string salud = st.Contains("(healthy)") ? " · sano" : st.Contains("(unhealthy)") ? " · NO sano" : st.Contains("(health: starting)") ? " · arrancando" : "";
        switch (c.Estado)
        {
            case "running":
                {
                    var m = Regex.Match(st, @"^Up (.+?)(?: \(|$)");
                    return ("● en marcha" + salud, m.Success ? Duracion(m.Groups[1].Value) : "", salud.Contains("NO") ? "#e0af68" : "#9ece6a");
                }
            case "exited":
                {
                    var m = Regex.Match(st, @"^Exited \((-?\d+)\) (.+) ago");
                    if (!m.Success) return ("○ detenido", "", "#737aa2");
                    return ($"○ detenido ({m.Groups[1].Value})", "hace " + Duracion(m.Groups[2].Value), m.Groups[1].Value == "0" ? "#737aa2" : "#f7768e");
                }
            case "created": return ("○ creado", "", "#7aa2f7");
            case "restarting": return ("» reiniciando", "", "#e0af68");
            case "paused": return ("‖ pausado", "", "#e0af68");
            case "dead": return ("✖ muerto", "", "#f7768e");
            default: return (c.Estado, "", "#737aa2");
        }
    }

    public static string Puertos(string p) => string.Join("  ", (p ?? "").Split(',', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries)
        .Select(x => { var m = Regex.Match(x, @":(\d+)->(\d+)/(\w+)"); return m.Success ? $"{m.Groups[1].Value}→{m.Groups[2].Value}{(m.Groups[3].Value == "tcp" ? "" : "/" + m.Groups[3].Value)}" : null; })
        .Where(x => x != null).Distinct());

    public static string Cortar(string s, int n) => n <= 1 ? "" : s.Length <= n ? s : s[..(n - 1)] + "…";

    // Secuencias de escape (CSI, OSC terminado en BEL o en ESC \, y las de dos o tres caracteres) y, después,
    // cualquier otro carácter de control: un log no debe poder mandar órdenes a la consola ni hacerla pitar.
    static readonly Regex Ansi = new(@"\x1B(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1B]*(?:\x07|\x1B\\)?|[ -/]*[0-~])", RegexOptions.Compiled);
    static readonly Regex Control = new(@"[\x00-\x1F\x7F-\x9F]", RegexOptions.Compiled);
    public static string SinAnsi(string s) => Control.Replace(Ansi.Replace(s, "").Replace("\t", "    "), "");
    /// <summary>Como SinAnsi, pero conservando los saltos de línea.</summary>
    public static string Limpio(string? s) => string.Join("\n", (s ?? "").Split('\n').Select(SinAnsi));

    public static string Tecla(string k) => $"[#c0caf5 on #3b4261] {Markup.Escape(k)} [/]";

    public static string Barra(double pct, int ancho, string color)
    {
        pct = Math.Clamp(pct, 0, 100);
        int llenos = (int)Math.Round(pct / 100 * ancho);
        return $"[{color}]{new string('█', llenos)}[/][#292e42]{new string('█', ancho - llenos)}[/]";
    }

    public static string Grafico(IReadOnlyList<double> v, int ancho)
    {
        const string niveles = "▁▂▃▄▅▆▇█";
        if (v.Count == 0) return "";
        var datos = v.Skip(Math.Max(0, v.Count - ancho)).ToList();
        double max = Math.Max(5, datos.Max());
        return new string(datos.Select(x => niveles[(int)Math.Clamp(Math.Round(x / max * 7), 0, 7)]).ToArray());
    }

    public static double Porcentaje(string s) => double.TryParse((s ?? "").Trim().TrimEnd('%'), NumberStyles.Float, CultureInfo.InvariantCulture, out var d) ? d : 0;
}

sealed class Panel
{
    enum Modo { Menu, Log, Procesos, Consumo, Detalles, Confirmar, Apagando, Apagada }

    Modo _modo = Modo.Menu;
    List<Contenedor> _lista = new();
    int _sel;
    string? _selNombre;
    DateTime? _listaHora;
    string? _listaError;
    readonly List<Evento> _eventos = new();

    Flujo? _flujoEventos;
    DateTime _proximoEventos = DateTime.MinValue;
    Task<(List<Contenedor>? Lista, string? Error)>? _tareaLista;
    bool _listaSucia = true;
    DateTime _ultimoEvento = DateTime.MinValue, _proximaLista = DateTime.MinValue;
    Task<bool>? _tareaVm;
    DateTime _proximaVm = Reloj.Ahora.AddSeconds(5);
    int _lecturasApagada;

    readonly DateTime _desde;
    readonly Process? _procVm;

    Contenedor? _actual;
    Flujo? _flujoLog;
    readonly List<(DateTime? Hora, bool Err, string Texto)> _log = new();
    int _logDesp;
    bool _logTermino;

    Task<object?>? _tareaVista;
    (Modo Modo, string Nombre) _tareaVistaDe;
    object? _datosVista;
    string? _errorVista;
    DateTime _proximaVista, _horaVista;
    readonly List<double> _histCpu = new();

    string? _mensaje;
    DateTime _mensajeHasta;
    DateTime _apagadaDesde, _apagandoDesde;
    Task<bool>? _tareaApagado;
    bool _salir;
    DateTime _proximoTitulo, _proximaPosicion;
    string _estadoVentana = "";
    Task<string?>? _tareaVersion;
    string? _versionNueva;
    DateTime _proximaVersion = Reloj.Ahora.AddSeconds(15);
    int _anchoPrevio, _altoPrevio;

    public Panel()
    {
        _procVm = Vm.Proceso();
        try { _desde = _procVm?.StartTime ?? DateTime.Now; } catch { _desde = DateTime.Now; }
    }

    public void Ejecutar()
    {
        Console.OutputEncoding = Encoding.UTF8;
        Console.TreatControlCAsInput = true;
        Console.Write("\x1b[?1049h\x1b[?25l\x1b[2J");
        Registro.Escribir($"Panel abierto. VM encendida desde {_desde:HH:mm:ss}.");
        try
        {
            var reloj = Stopwatch.StartNew();
            long ultimoDibujo = -1000;
            bool sucio = true;
            while (!_salir)
            {
                sucio |= ProcesarEventos();
                sucio |= ProcesarTareas();
                Programar();
                sucio |= Teclas();
                if (sucio || reloj.ElapsedMilliseconds - ultimoDibujo >= 1000)
                {
                    Dibujar();
                    ultimoDibujo = reloj.ElapsedMilliseconds;
                    sucio = false;
                }
                Thread.Sleep(40);
            }
        }
        finally
        {
            _flujoEventos?.Dispose();
            _flujoLog?.Dispose();
            Console.Write("\x1b[?25h\x1b[?1049l");
        }
    }

    // ---------------------------------------------------------------- datos

    bool ProcesarEventos()
    {
        bool cambio = false;
        if (_flujoEventos == null) return false;
        while (_flujoEventos.Lineas.TryDequeue(out var l))
        {
            if (l.Err) continue;
            var ev = AEvento(l.Linea);
            if (ev == null) continue;
            _eventos.Insert(0, ev with { Texto = Formato.SinAnsi(ev.Texto) });
            if (_eventos.Count > 200) _eventos.RemoveAt(_eventos.Count - 1);
            _listaSucia = true;
            _ultimoEvento = Reloj.Ahora;
            Registro.Escribir(ev.Texto);
            cambio = true;
        }
        return cambio;
    }

    static Evento? AEvento(string json)
    {
        try
        {
            using var d = JsonDocument.Parse(json);
            var j = d.RootElement;
            string tipo = j.TryGetProperty("Type", out var t) ? t.GetString() ?? "" : "";
            string accion = j.TryGetProperty("Action", out var a) ? a.GetString() ?? "" : "";
            string Attr(string n) => j.TryGetProperty("Actor", out var ac) && ac.TryGetProperty("Attributes", out var at) && at.TryGetProperty(n, out var v) ? v.GetString() ?? "" : "";
            var hora = j.TryGetProperty("time", out var tm) && tm.TryGetInt64(out var s) ? DateTimeOffset.FromUnixTimeSeconds(s).LocalDateTime : DateTime.Now;
            string nombre = Attr("name"), imagen = Attr("image"), codigo = Attr("exitCode");
            if (tipo == "container")
            {
                if (accion == "create") return new(hora, "✚", "#7aa2f7", $"{nombre} creado ({imagen})");
                if (accion == "start") return new(hora, "►", "#9ece6a", $"{nombre} arrancado");
                if (accion == "restart") return new(hora, "»", "#9ece6a", $"{nombre} reiniciado");
                if (accion == "die") return new(hora, "■", codigo == "0" ? "#e0af68" : "#f7768e", $"{nombre} terminó (código {codigo})");
                if (accion == "destroy") return new(hora, "✖", "#737aa2", $"{nombre} eliminado");
                if (accion == "oom") return new(hora, "!", "#f7768e", $"{nombre} se quedó sin memoria");
                if (accion == "pause") return new(hora, "‖", "#e0af68", $"{nombre} pausado");
                if (accion == "unpause") return new(hora, "►", "#9ece6a", $"{nombre} reanudado");
                if (accion.StartsWith("health_status"))
                {
                    var e = accion.Replace("health_status:", "").Trim();
                    return new(hora, "♥", e == "healthy" ? "#9ece6a" : "#e0af68", $"{nombre}: salud {(e == "healthy" ? "correcta" : e)}");
                }
                return null;
            }
            if (tipo == "image")
            {
                string img = j.TryGetProperty("Actor", out var ac2) && ac2.TryGetProperty("ID", out var id) ? id.GetString() ?? nombre : nombre;
                if (accion == "pull") return new(hora, "↓", "#7dcfff", $"imagen descargada: {img}");
                if (accion == "delete") return new(hora, "✖", "#737aa2", $"imagen borrada: {img}");
                if (accion is "load" or "import") return new(hora, "↓", "#7dcfff", $"imagen cargada: {img}");
            }
        }
        catch { }
        return null;
    }

    static (List<Contenedor>? Lista, string? Error) LeerLista()
    {
        var r = Docker.Ejecutar(20_000, "ps", "-a", "--format", "{{json .}}");
        if (r.Codigo != 0) return (null, string.IsNullOrWhiteSpace(r.Error) ? "no se pudo leer la lista" : r.Error.Trim().Split('\n')[0]);
        var l = new List<Contenedor>();
        foreach (var linea in r.Salida.Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
        {
            try
            {
                using var d = JsonDocument.Parse(linea);
                var j = d.RootElement;
                string S(string n) => j.TryGetProperty(n, out var v) ? Formato.SinAnsi(v.GetString() ?? "") : "";
                l.Add(new Contenedor(S("ID"), S("Names"), S("Image"), S("State"), S("Status"), S("Ports")));
            }
            catch { }
        }
        return (l.OrderBy(c => c.EnMarcha ? 0 : 1).ThenBy(c => c.Nombre, StringComparer.OrdinalIgnoreCase).ToList(), null);
    }

    bool ProcesarTareas()
    {
        bool cambio = false;
        if (_tareaLista is { IsCompleted: true })
        {
            var (lista, error) = _tareaLista.Result;
            _tareaLista = null;
            if (lista != null)
            {
                _lista = lista;
                _listaHora = DateTime.Now;
                _listaError = null;
                int i = _selNombre == null ? -1 : _lista.FindIndex(c => c.Nombre == _selNombre);
                _sel = i >= 0 ? i : Math.Clamp(_sel, 0, Math.Max(0, _lista.Count - 1));
                _selNombre = _lista.Count > 0 ? _lista[_sel].Nombre : null;
                if (_actual != null) _actual = _lista.FirstOrDefault(c => c.Nombre == _actual.Nombre) ?? _actual;
            }
            else _listaError = Formato.Limpio(error);
            cambio = true;
        }
        if (_tareaVm is { IsCompleted: true })
        {
            bool encendida = _tareaVm.Result;
            _tareaVm = null;
            _lecturasApagada = encendida ? 0 : _lecturasApagada + 1;
            // Dos lecturas seguidas antes de darla por apagada: una sola puede ser un tropiezo de vmrun.
            if (_lecturasApagada >= 2 && _modo != Modo.Apagando && _modo != Modo.Apagada)
            {
                _modo = Modo.Apagada;
                _apagadaDesde = Reloj.Ahora;
                Registro.Escribir(Cierre.Saliendo ? "La VM ya está apagada; el panel se cierra." : "La VM se apagó por otro camino; el panel se cierra.");
                Cierre.Saliendo = true;
                _flujoEventos?.Dispose(); _flujoEventos = null;
                _flujoLog?.Dispose(); _flujoLog = null;
                cambio = true;
            }
            else if (encendida && _modo == Modo.Apagada)
            {
                // Alguien la volvió a encender antes de que el panel se cerrara: sigue haciendo falta.
                _modo = Modo.Menu;
                _actual = null;
                Cierre.Saliendo = false;
                _listaSucia = true;
                Registro.Escribir("La VM vuelve a estar encendida; el panel sigue abierto.");
                Aviso("La VM vuelve a estar encendida.");
                cambio = true;
            }
        }
        if (_tareaVista is { IsCompleted: true })
        {
            var tarea = _tareaVista;
            _tareaVista = null;
            // Si mientras tanto se cambió de vista o de contenedor, el resultado ya no corresponde: se descarta.
            if (_tareaVistaDe == (_modo, _actual?.Nombre ?? ""))
            {
                try { _datosVista = tarea.Result; _errorVista = null; }
                catch (Exception e) { _datosVista = null; _errorVista = Formato.Limpio(e.InnerException?.Message ?? e.Message); }
                if (_datosVista is string err) { _errorVista = Formato.Limpio(err); _datosVista = null; }
                if (_modo == Modo.Consumo && _datosVista is Dictionary<string, string> st) { _histCpu.Add(Formato.Porcentaje(st.GetValueOrDefault("CPUPerc", "0"))); if (_histCpu.Count > 120) _histCpu.RemoveAt(0); }
                _horaVista = DateTime.Now;
                cambio = true;
            }
            else _proximaVista = DateTime.MinValue;
        }
        if (_tareaVersion is { IsCompleted: true })
        {
            string? antes = _versionNueva;
            // null = no se pudo comprobar: se deja el aviso como estuviera.
            try { if (_tareaVersion.Result is { } v) _versionNueva = v.Length > 0 ? v : null; } catch { }
            _tareaVersion = null;
            if (_versionNueva != antes) cambio = true;
        }
        if (_flujoLog != null)
        {
            while (_flujoLog.Lineas.TryDequeue(out var l))
            {
                var t = Formato.SinAnsi(l.Linea);
                DateTime? h = null;
                var m = Regex.Match(t, @"^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.\d+)?Z ?");
                if (m.Success)
                {
                    h = DateTime.SpecifyKind(DateTime.ParseExact(m.Groups[1].Value, "yyyy-MM-ddTHH:mm:ss", CultureInfo.InvariantCulture), DateTimeKind.Utc).ToLocalTime();
                    t = t[m.Length..];
                }
                _log.Add((h, l.Err, t));
                if (_logDesp > 0) _logDesp++;   // si el usuario está mirando más arriba, no mover su vista
                cambio = true;
            }
            if (_log.Count > 5000) _log.RemoveRange(0, _log.Count - 5000);
            if (!_flujoLog.Vivo && !_logTermino && _flujoLog.Lineas.IsEmpty) { _logTermino = true; cambio = true; }
        }
        if (_modo == Modo.Apagada && (Reloj.Ahora - _apagadaDesde).TotalSeconds >= 10) _salir = true;
        if (_tareaApagado is { IsCompleted: true } && _modo == Modo.Apagando)
        {
            bool apagada = false;
            try { apagada = _tareaApagado.Result; } catch { }
            _tareaApagado = null;
            cambio = true;
            if (apagada) { _modo = Modo.Apagada; _apagadaDesde = Reloj.Ahora.AddSeconds(-7); _lecturasApagada = 2; }
            else
            {
                // No se apagó (el sistema de la VM no respondió, o tarda demasiado): el panel sigue, para no dejarla sin él.
                _modo = Modo.Menu;
                Cierre.Saliendo = false;
                _listaSucia = true;
                Aviso("La VM no se apagó: sigue encendida.");
            }
        }
        return cambio;
    }

    void Programar()
    {
        var ahora = Reloj.Ahora;
        if (ahora >= _proximaPosicion) { _proximaPosicion = ahora.AddSeconds(2); Ventana.GuardarPosicion(); }
        // El icono y el título acompañan al estado, también mientras la VM se apaga.
        string estadoVentana = _modo switch { Modo.Apagando => "apagando", Modo.Apagada => "apagada", _ => "encendida" };
        if (estadoVentana != _estadoVentana) { _estadoVentana = estadoVentana; _proximoTitulo = ahora; Ventana.Icono(estadoVentana); }
        if (ahora >= _proximoTitulo)
        {
            _proximoTitulo = ahora.AddSeconds(5);
            var t = DateTime.Now - _desde;
            Console.Title = _modo switch
            {
                Modo.Apagando => "docker-vm ◐ apagando…",
                Modo.Apagada => "docker-vm ○ apagada",
                _ => $"docker-vm ● encendida · {(int)t.TotalHours} h {t.Minutes:00} min · {_lista.Count(c => c.EnMarcha)} en marcha",
            };
        }
        // Mientras se muestra "apagada" se sigue mirando (más a menudo): si la VM reaparece, el panel no debe cerrarse.
        if (_tareaVm == null && _modo != Modo.Apagando && ahora >= _proximaVm)
        {
            _proximaVm = ahora.AddSeconds(_modo == Modo.Apagada || _lecturasApagada > 0 ? 2 : 5);
            _tareaVm = Task.Run(Vm.Encendida);
        }
        if (_modo is Modo.Apagando or Modo.Apagada || Cierre.Saliendo) return;
        if ((_flujoEventos == null || !_flujoEventos.Vivo) && ahora >= _proximoEventos)
        {
            _flujoEventos?.Dispose();
            try { _flujoEventos = Docker.Seguir("events", "--filter", "type=container", "--filter", "type=image", "--format", "{{json .}}"); } catch { _flujoEventos = null; }
            _proximoEventos = ahora.AddSeconds(10);
        }
        if (_tareaLista == null && ((_listaSucia && (ahora - _ultimoEvento).TotalMilliseconds > 600) || ahora >= _proximaLista))
        {
            _listaSucia = false;
            _proximaLista = ahora.AddSeconds(30);
            _tareaLista = Task.Run(LeerLista);
        }
        if (_tareaVersion == null && ahora >= _proximaVersion)
        {
            _proximaVersion = ahora.AddHours(6);
            _tareaVersion = Task.Run(Actualizacion.Comprobar);
        }
        if (_tareaVista == null && _actual != null && ahora >= _proximaVista)
        {
            var nombre = _actual.Nombre;
            _tareaVistaDe = (_modo, nombre);
            if (_modo == Modo.Procesos) { _proximaVista = ahora.AddSeconds(5); _tareaVista = Task.Run(() => LeerProcesos(nombre)); }
            else if (_modo == Modo.Consumo) { _proximaVista = ahora.AddSeconds(3); _tareaVista = Task.Run(() => LeerConsumo(nombre)); }
            else if (_modo == Modo.Detalles) { _proximaVista = DateTime.MaxValue; _tareaVista = Task.Run(() => LeerDetalles(nombre)); }
        }
    }

    static object? LeerProcesos(string nombre)
    {
        var r = Docker.Ejecutar(20_000, "top", nombre, "-eo", "pid,user,etime,pcpu,rss,args");
        if (r.Codigo != 0) return r.Error.Trim().Split('\n')[0];
        var filas = new List<string[]>();
        foreach (var l in r.Salida.Split('\n', StringSplitOptions.RemoveEmptyEntries).Skip(1))
        {
            var m = Regex.Match(l.TrimEnd(), @"^\s*(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(.*)$");
            if (m.Success) filas.Add(Enumerable.Range(1, 6).Select(i => Formato.SinAnsi(m.Groups[i].Value)).ToArray());
        }
        return filas;
    }

    static object? LeerConsumo(string nombre)
    {
        var r = Docker.Ejecutar(20_000, "stats", "--no-stream", "--format", "{{json .}}", nombre);
        if (r.Codigo != 0) return r.Error.Trim().Split('\n')[0];
        using var d = JsonDocument.Parse(r.Salida.Trim().Split('\n')[0]);
        return d.RootElement.EnumerateObject().ToDictionary(p => p.Name, p => Formato.SinAnsi(p.Value.ToString()));
    }

    static object? LeerDetalles(string nombre)
    {
        var r = Docker.Ejecutar(20_000, "inspect", nombre);
        if (r.Codigo != 0) return r.Error.Trim().Split('\n')[0];
        using var d = JsonDocument.Parse(r.Salida);
        var c = d.RootElement[0];
        var filas = new List<(string, string)>();
        string S(JsonElement e, string n) => e.TryGetProperty(n, out var v) && v.ValueKind != JsonValueKind.Null ? v.ToString() : "";
        var cfg = c.GetProperty("Config");
        var st = c.GetProperty("State");
        var ns = c.GetProperty("NetworkSettings");
        filas.Add(("Imagen", S(cfg, "Image")));
        var args = c.TryGetProperty("Args", out var ar) && ar.ValueKind == JsonValueKind.Array ? string.Join(" ", ar.EnumerateArray().Select(x => x.GetString())) : "";
        filas.Add(("Comando", $"{S(c, "Path")} {args}".Trim()));
        string Fecha(string s) => DateTime.TryParse(s, CultureInfo.InvariantCulture, DateTimeStyles.AdjustToUniversal | DateTimeStyles.AssumeUniversal, out var f) && f.Year > 1 ? f.ToLocalTime().ToString("yyyy-MM-dd HH:mm:ss") : "—";
        var estado = S(st, "Status");
        filas.Add(("Estado", estado == "running" ? "en marcha" : $"{estado} (código {S(st, "ExitCode")})"));
        filas.Add(("Arrancado", Fecha(S(st, "StartedAt"))));
        if (estado != "running") filas.Add(("Terminó", Fecha(S(st, "FinishedAt"))));
        filas.Add(("Reinicios", S(c, "RestartCount")));
        var puertos = new List<string>();
        if (ns.TryGetProperty("Ports", out var pts) && pts.ValueKind == JsonValueKind.Object)
            foreach (var p in pts.EnumerateObject())
            {
                if (p.Value.ValueKind != JsonValueKind.Array) { puertos.Add($"{p.Name} (sin publicar)"); continue; }
                foreach (var hp in p.Value.EnumerateArray().Select(x => S(x, "HostPort")).Distinct())
                    puertos.Add($"{p.Name} → http://host.docker.internal:{hp}");
            }
        filas.Add(("Puertos", puertos.Count > 0 ? string.Join("\n", puertos) : "ninguno publicado"));
        var montajes = c.TryGetProperty("Mounts", out var mt) && mt.ValueKind == JsonValueKind.Array
            ? mt.EnumerateArray().Select(m => $"{S(m, "Type")}: {(S(m, "Name") is { Length: > 0 } n ? n : S(m, "Source"))} → {S(m, "Destination")}").ToList() : new List<string>();
        filas.Add(("Montajes", montajes.Count > 0 ? string.Join("\n", montajes) : "ninguno"));
        var redes = ns.TryGetProperty("Networks", out var nw) && nw.ValueKind == JsonValueKind.Object
            ? nw.EnumerateObject().Select(n => $"{n.Name} ({S(n.Value, "IPAddress")})").ToList() : new List<string>();
        filas.Add(("Redes", redes.Count > 0 ? string.Join(", ", redes) : "—"));
        filas.Add(("ID", S(c, "Id") is { Length: >= 12 } id ? id[..12] : S(c, "Id")));
        filas.Add(("Variables", "no se muestran (suelen llevar contraseñas)"));
        return filas.Select(f => (f.Item1, Formato.Limpio(f.Item2))).ToList();
    }

    // ---------------------------------------------------------------- teclado

    bool Teclas()
    {
        bool cambio = false;
        while (Console.KeyAvailable)
        {
            var k = Console.ReadKey(true);
            // Solo Ctrl+C: AltGr llega como Ctrl+Alt, y en algunos teclados AltGr+C escribe una letra.
            bool ctrlC = k.Key == ConsoleKey.C && (k.Modifiers & (ConsoleModifiers.Control | ConsoleModifiers.Alt)) == ConsoleModifiers.Control;
            bool volver = k.Key is ConsoleKey.Escape or ConsoleKey.Backspace or ConsoleKey.LeftArrow || ctrlC || k.Key == ConsoleKey.Q;
            cambio = true;
            switch (_modo)
            {
                case Modo.Menu:
                    if (ctrlC) { PedirApagado(); break; }
                    switch (k.Key)
                    {
                        case ConsoleKey.UpArrow: Mover(-1); break;
                        case ConsoleKey.DownArrow: Mover(1); break;
                        case ConsoleKey.PageUp: Mover(-10); break;
                        case ConsoleKey.PageDown: Mover(10); break;
                        case ConsoleKey.Home: Mover(-10_000); break;
                        case ConsoleKey.End: Mover(10_000); break;
                        case ConsoleKey.Enter: case ConsoleKey.L: case ConsoleKey.RightArrow: AbrirLog(); break;
                        case ConsoleKey.P: AbrirVista(Modo.Procesos, true); break;
                        case ConsoleKey.R: AbrirVista(Modo.Consumo, true); break;
                        case ConsoleKey.D: AbrirVista(Modo.Detalles, false); break;
                        case ConsoleKey.A: _listaSucia = true; _ultimoEvento = DateTime.MinValue; Aviso("Actualizando la lista…"); break;
                        case ConsoleKey.U when _versionNueva != null:
                            Aviso(Actualizacion.Abrir() ? "Se abrió la actualización en otra ventana." : "No se encontró actualizar.ps1 en la carpeta de instalación.");
                            break;
                    }
                    break;
                case Modo.Log:
                    if (volver) { Volver(); break; }
                    int filas = Math.Max(3, Console.WindowHeight - 7);
                    if (k.Key == ConsoleKey.UpArrow) _logDesp++;
                    else if (k.Key == ConsoleKey.DownArrow) _logDesp = Math.Max(0, _logDesp - 1);
                    else if (k.Key == ConsoleKey.PageUp) _logDesp += filas;
                    else if (k.Key == ConsoleKey.PageDown) _logDesp = Math.Max(0, _logDesp - filas);
                    else if (k.Key == ConsoleKey.Home) _logDesp = int.MaxValue / 2;
                    else if (k.Key == ConsoleKey.End) _logDesp = 0;
                    break;
                case Modo.Procesos: case Modo.Consumo: case Modo.Detalles:
                    if (volver) { Volver(); break; }
                    if (k.Key is ConsoleKey.Enter or ConsoleKey.A) _proximaVista = DateTime.MinValue;
                    break;
                case Modo.Confirmar:
                    if (k.Key == ConsoleKey.S) Apagar("Ctrl+C en el panel (confirmado)");
                    else if (k.Key == ConsoleKey.N || volver) { _modo = Modo.Menu; Aviso("Cancelado: la VM sigue encendida."); }
                    break;
            }
        }
        return cambio;
    }

    void Mover(int d)
    {
        if (_lista.Count == 0) return;
        _sel = Math.Clamp(_sel + d, 0, _lista.Count - 1);
        _selNombre = _lista[_sel].Nombre;
    }

    void Aviso(string m) { _mensaje = m; _mensajeHasta = Reloj.Ahora.AddSeconds(4); }

    void AbrirLog()
    {
        if (_lista.Count == 0) return;
        _actual = _lista[_sel];
        _log.Clear(); _logDesp = 0; _logTermino = false;
        _flujoLog?.Dispose();
        _flujoLog = Docker.Seguir("logs", "-f", "--tail", "500", "--timestamps", _actual.Nombre);
        _modo = Modo.Log;
    }

    void AbrirVista(Modo m, bool requiereMarcha)
    {
        if (_lista.Count == 0) return;
        var c = _lista[_sel];
        if (requiereMarcha && !c.EnMarcha) { Aviso($"{c.Nombre} no está en marcha."); return; }
        _actual = c;
        _datosVista = null; _errorVista = null; _histCpu.Clear();
        _proximaVista = DateTime.MinValue;
        _modo = m;
    }

    void Volver()
    {
        _flujoLog?.Dispose(); _flujoLog = null;
        _modo = Modo.Menu;
        _actual = null;
    }

    void PedirApagado()
    {
        // Si no se sabe qué hay en marcha (la lista aún no llegó o falló), también se pregunta.
        if (_listaHora == null || _listaError != null || _lista.Any(c => c.EnMarcha)) _modo = Modo.Confirmar;
        else Apagar("Ctrl+C en el panel");
    }

    void Apagar(string motivo)
    {
        _modo = Modo.Apagando;
        _apagandoDesde = Reloj.Ahora;
        Cierre.Saliendo = true;
        _flujoEventos?.Dispose(); _flujoEventos = null;
        _flujoLog?.Dispose(); _flujoLog = null;
        Registro.Escribir($"Apagado pedido: {motivo}.");
        _tareaApagado = Task.Run(() =>
        {
            using var vmrun = Vm.PedirApagado();
            var espera = Stopwatch.StartNew();
            bool encendida = true;
            // Hasta 150 s: si la VM está actualizando su sistema, su apagado espera a que termine (como mucho 2 min).
            while (espera.Elapsed.TotalSeconds < 150 && (encendida = Vm.Encendida()))
            {
                // Si vmrun ya terminó con error y la VM sigue ahí, no hay nada que esperar.
                bool fallo = false;
                try { fallo = vmrun != null && vmrun.HasExited && vmrun.ExitCode != 0; } catch { }
                if (fallo && Vm.Encendida()) { Registro.Escribir("VMware no pudo apagar la VM; sigue encendida."); break; }
                Thread.Sleep(500);
            }
            if (encendida) { Vm.QuitarMarcaApagando(); if (espera.Elapsed.TotalSeconds >= 150) Registro.Escribir("La VM no se apagó en 150 s; sigue encendida."); }
            else Registro.Escribir("VM apagada.");
            return !encendida;
        });
    }

    // ---------------------------------------------------------------- dibujo

    void Dibujar()
    {
        int ancho = Math.Max(60, Console.WindowWidth), alto = Math.Max(16, Console.WindowHeight);
        if (ancho != _anchoPrevio || alto != _altoPrevio) { Console.Write("\x1b[2J"); _anchoPrevio = ancho; _altoPrevio = alto; }
        var raiz = new Layout("raiz").SplitRows(
            new Layout("cab").Size(3),
            new Layout("cuerpo").Size(alto - 5),
            new Layout("pie").Size(1));
        raiz["cab"].Update(Cabecera());
        raiz["cuerpo"].Update(Cuerpo(ancho, alto - 5));
        raiz["pie"].Update(Pie());

        var sw = new StringWriter();
        var consola = AnsiConsole.Create(new AnsiConsoleSettings
        {
            Ansi = AnsiSupport.Yes, ColorSystem = ColorSystemSupport.TrueColor,
            Out = new AnsiConsoleOutput(sw), Interactive = InteractionSupport.No,
        });
        // Se deja libre la última columna: escribir hasta el borde hace que la consola borre el último carácter.
        consola.Profile.Width = ancho - 1;
        consola.Profile.Height = alto - 1;
        consola.Profile.Capabilities.Unicode = true;
        consola.Write(raiz);
        var texto = sw.ToString().TrimEnd('\n', '\r').Replace("\r\n", "\n").Replace("\n", "\x1b[K\n");
        Console.Write("\x1b[?25l\x1b[H" + texto + "\x1b[K\x1b[J");
    }

    IRenderable Cabecera()
    {
        var t = DateTime.Now - _desde;
        string ram = "";
        try { if (_procVm != null) { _procVm.Refresh(); ram = $"  [#565f89]·[/]  RAM [bold]{_procVm.WorkingSet64 / 1073741824.0:N1} GB[/]"; } } catch { }
        int enMarcha = _lista.Count(c => c.EnMarcha);
        string estado = _modo switch
        {
            Modo.Apagando => "[bold #e0af68]● APAGANDO[/]",
            Modo.Apagada => "[bold #737aa2]○ APAGADA[/]",
            _ => "[bold #9ece6a]● ENCENDIDA[/]",
        };
        string ocupado = _tareaLista != null && _modo is not (Modo.Apagando or Modo.Apagada) ? "  [#565f89]· actualizando…[/]" : "";
        var linea = $"{estado}  [#565f89]·[/]  desde [bold]{_desde:HH:mm}[/]  [#565f89]·[/]  {(int)t.TotalHours} h {t.Minutes:00} min{ram}  [#565f89]·[/]  [bold]{enMarcha}[/] en marcha de {_lista.Count}{ocupado}{(_versionNueva != null ? $"  [#565f89]·[/]  [#e0af68]▲ versión {_versionNueva} disponible[/]" : "")}";
        var color = _modo switch { Modo.Apagando => Tema.Ambar, Modo.Apagada => Tema.Tenue, _ => Tema.Verde };
        return new Spectre.Console.Panel(new Markup(linea)) { Border = BoxBorder.Rounded, BorderStyle = new Style(color), Padding = new Padding(1, 0), Expand = true }
            .Header(" [bold #c0caf5]◆ docker-vm[/] ", Justify.Left);
    }

    IRenderable Pie()
    {
        string K(string k) => Formato.Tecla(k);
        if (_mensaje != null && Reloj.Ahora < _mensajeHasta) return new Markup($" [#e0af68]{Markup.Escape(_mensaje)}[/]");
        return _modo switch
        {
            Modo.Menu => new Markup($" {K("↑↓")} elegir {K("Enter")} log {K("P")} procesos {K("R")} consumo {K("D")} detalles {K("A")} actualizar {(_versionNueva != null ? K("U") + " nueva versión " : "")} [bold #1a1b26 on #f7768e] Ctrl+C [/] apagar VM [#565f89](cerrar también apaga)[/]"),
            Modo.Log => new Markup($" {K("Esc")} volver  {K("↑↓")} {K("RePág AvPág")} desplazar  {K("Inicio")} principio  {K("Fin")} en vivo   [#565f89]{(_logDesp > 0 ? "vista detenida, Fin para seguir en vivo" : "siguiendo en vivo")}[/]"),
            Modo.Procesos or Modo.Consumo or Modo.Detalles => new Markup($" {K("Esc")} volver  {K("Enter")} actualizar   [#565f89]{(_modo == Modo.Detalles ? "" : "se actualiza solo")}[/]"),
            Modo.Confirmar => new Markup($" {K("S")} sí, apagar   {K("N")} no"),
            _ => new Markup(""),
        };
    }

    IRenderable Cuerpo(int ancho, int alto)
    {
        return _modo switch
        {
            Modo.Menu => Menu(ancho, alto),
            Modo.Log => VistaLog(ancho, alto),
            Modo.Procesos => VistaProcesos(),
            Modo.Consumo => VistaConsumo(ancho),
            Modo.Detalles => VistaDetalles(),
            Modo.Confirmar => Confirmar(),
            Modo.Apagando => Aviso("●  Apagando la VM de forma ordenada…",
                $"{(Reloj.Ahora - _apagandoDesde).TotalSeconds:N0} s" + ((Reloj.Ahora - _apagandoDesde).TotalSeconds > 12 ? "\n\nSi la VM estaba actualizando su sistema, espera a que termine (hasta 2 minutos)." : ""), Tema.Ambar),
            _ => Aviso("○  La VM está apagada", $"Esta ventana se cierra en {Math.Max(0, 10 - (int)(Reloj.Ahora - _apagadaDesde).TotalSeconds)} s", Tema.Tenue),
        };
    }

    static IRenderable Aviso(string titulo, string detalle, Color color) =>
        new Spectre.Console.Panel(Align.Center(new Markup($"\n[bold]{Markup.Escape(titulo)}[/]\n\n[#737aa2]{Markup.Escape(detalle)}[/]\n"), VerticalAlignment.Middle))
        { Border = BoxBorder.Rounded, BorderStyle = new Style(color), Expand = true };

    IRenderable Menu(int ancho, int alto)
    {
        // La lista ocupa lo que necesita (como mínimo 5 líneas) y la actividad se queda con el resto.
        int altoTabla = Math.Clamp(Math.Max(1, _lista.Count) + 3, 5, Math.Max(5, alto - 6));
        int altoEventos = alto - altoTabla;
        var cuerpo = new Layout("menu").SplitRows(new Layout("tabla").Size(altoTabla), new Layout("eventos").Size(altoEventos));

        int capacidad = Math.Max(1, altoTabla - 3);
        int inicio = _lista.Count <= capacidad ? 0 : Math.Clamp(_sel - capacidad / 2, 0, _lista.Count - capacidad);
        var visibles = _lista.Skip(inicio).Take(capacidad).Select(c => (C: c, E: Formato.Estado(c), P: Formato.Puertos(c.Puertos))).ToList();

        // Las filas se componen a mano (sin rejilla) para que la selección sea una barra de lado a lado.
        int interior = Math.Max(40, ancho - 3);
        int wEstado = Math.Clamp(visibles.Select(v => v.E.Estado.Length).DefaultIfEmpty(6).Max(), 6, 26);
        int wTiempo = Math.Clamp(visibles.Select(v => v.E.Tiempo.Length).DefaultIfEmpty(6).Max(), 6, 16);
        int wPuertos = Math.Clamp(visibles.Select(v => v.P.Length).DefaultIfEmpty(7).Max(), 7, 40);
        int libre = interior - 16 - wEstado - wTiempo - wPuertos; // 4 de margen y marca, 3 entre columnas
        int wNombre = Math.Clamp(visibles.Select(v => v.C.Nombre.Length).DefaultIfEmpty(6).Max(), 6, Math.Max(6, Math.Min(36, libre / 2)));
        int wImagen = Math.Clamp(visibles.Select(v => v.C.Imagen.Length).DefaultIfEmpty(6).Max(), 6, Math.Max(6, Math.Min(44, libre - wNombre)));
        int sobra = Math.Max(0, libre - wNombre - wImagen);
        wNombre += Math.Min(sobra / 2, 12); wImagen += Math.Min(sobra / 2, 12);
        int usado = 16 + wNombre + wImagen + wEstado + wTiempo + wPuertos;

        static string Celda(string t, int w) => Markup.Escape(Formato.Cortar(t, w).PadRight(w));
        var filas = new List<string>
        {
            $"[#565f89]    {"NOMBRE".PadRight(wNombre)}   {"IMAGEN".PadRight(wImagen)}   {"ESTADO".PadRight(wEstado)}   {"TIEMPO".PadRight(wTiempo)}   PUERTOS[/]",
        };
        if (_lista.Count == 0)
            filas.Add("    " + (_listaError != null ? $"[#f7768e]{Markup.Escape(Formato.Cortar(_listaError, interior - 6))}[/]"
                : _listaHora == null ? "[#737aa2]leyendo…[/]" : "[#737aa2]No hay contenedores. Los que se creen aparecerán aquí.[/]"));
        for (int i = 0; i < visibles.Count; i++)
        {
            var (c, est, puertos) = visibles[i];
            bool s = inicio + i == _sel;
            string fila = $" {(s ? "[#7dcfff]►[/]" : " ")}  [{(c.EnMarcha ? "bold white" : "#a9b1d6")}]{Celda(c.Nombre, wNombre)}[/]   [#a9b1d6]{Celda(c.Imagen, wImagen)}[/]"
                        + $"   [{est.Color}]{Celda(est.Estado, wEstado)}[/]   [#737aa2]{Celda(est.Tiempo, wTiempo)}[/]   [#7dcfff]{Celda(puertos, wPuertos)}[/]"
                        + new string(' ', Math.Max(0, interior - usado));
            filas.Add(s ? $"[on #283457]{fila}[/]" : fila);
        }
        string tituloLista = _lista.Count > capacidad
            ? $" [bold #c0caf5]Contenedores[/] [#565f89]· {inicio + 1}-{inicio + visibles.Count} de {_lista.Count}[/] "
            : $" [bold #c0caf5]Contenedores[/] [#565f89]· {_lista.Count}[/] ";
        cuerpo["tabla"].Update(new Spectre.Console.Panel(new Markup(string.Join("\n", filas)) { Overflow = Overflow.Crop })
        { Border = BoxBorder.Rounded, BorderStyle = new Style(Tema.Borde), Expand = true, Padding = new Padding(0, 0) }.Header(tituloLista));

        var lineas = _eventos.Take(Math.Max(1, altoEventos - 2)).Select(e =>
            new Markup($"[#565f89]{e.Hora:HH:mm:ss}[/]  [{e.Color}]{e.Icono}[/]  {Markup.Escape(Formato.Cortar(e.Texto, ancho - 20))}")).Cast<IRenderable>().ToList();
        if (lineas.Count == 0) lineas.Add(new Markup("[#565f89]Sin actividad todavía. Aquí aparecerá lo que hagan los contenedores (arrancar, terminar, descargar imágenes…).[/]"));
        cuerpo["eventos"].Update(new Spectre.Console.Panel(new Rows(lineas)) { Border = BoxBorder.Rounded, BorderStyle = new Style(Tema.Borde), Expand = true }.Header(" [bold #c0caf5]Actividad[/] "));
        return cuerpo;
    }

    IRenderable VistaLog(int ancho, int alto)
    {
        var c = _actual!;
        int filas = Math.Max(1, alto - 2);
        int anchoTexto = Math.Max(20, ancho - 4 - 9);
        int necesarias = filas + _logDesp;
        var vis = new List<string>();
        for (int i = _log.Count - 1; i >= 0 && vis.Count < necesarias; i--)
        {
            var (h, err, t) = _log[i];
            var partes = new List<string>();
            for (int p = 0; p < Math.Max(1, t.Length); p += anchoTexto) partes.Add(t.Length == 0 ? "" : t.Substring(p, Math.Min(anchoTexto, t.Length - p)));
            for (int k = partes.Count - 1; k >= 0 && vis.Count < necesarias; k--)
            {
                string pref = k == 0 && h.HasValue ? $"[#565f89]{h:HH:mm:ss}[/] " : "         ";
                vis.Add(pref + (err ? "[#e0af68]" : "[#c0caf5]") + Markup.Escape(partes[k]) + "[/]");
            }
        }
        if (vis.Count < necesarias) _logDesp = Math.Max(0, vis.Count - filas);
        vis.Reverse();
        var ventana = vis.Take(filas).ToList();
        if (ventana.Count == 0) ventana.Add(_logTermino ? "[#737aa2]El contenedor no ha escrito nada.[/]" : "[#737aa2]Esperando líneas…[/]");
        if (_logTermino && _logDesp == 0 && ventana.Count < filas) ventana.Add("[#565f89]── fin del log: el contenedor no está en marcha ──[/]");
        var (estado, _, color) = Formato.Estado(c);
        string vivo = _logTermino ? "[#737aa2]terminado[/]" : _logDesp > 0 ? "[#e0af68]detenido[/]" : "[#9ece6a]● en vivo[/]";
        return new Spectre.Console.Panel(new Markup(string.Join("\n", ventana)))
        { Border = BoxBorder.Rounded, BorderStyle = new Style(Tema.Cian), Expand = true, Padding = new Padding(1, 0) }
            .Header($" [bold]Log[/] · [bold white]{Markup.Escape(c.Nombre)}[/] [#737aa2]({Markup.Escape(c.Imagen)})[/] · [{color}]{Markup.Escape(estado)}[/] · {vivo} ");
    }

    IRenderable Cargando() => new Markup(_errorVista != null ? $"[#f7768e]{Markup.Escape(_errorVista)}[/]" : "[#737aa2]cargando…[/]");

    IRenderable VistaProcesos()
    {
        var c = _actual!;
        IRenderable contenido;
        if (_datosVista is List<string[]> filas)
        {
            var t = new Table { Border = TableBorder.Simple, BorderStyle = new Style(Tema.Borde), Expand = true };
            foreach (var h in new[] { "PID", "Usuario", "Tiempo", "% CPU", "RAM", "Comando" }) t.AddColumn(new TableColumn($"[#a9b1d6]{h}[/]").NoWrap());
            foreach (var f in filas)
            {
                double rssKb = double.TryParse(f[4], NumberStyles.Float, CultureInfo.InvariantCulture, out var r) ? r : 0;
                string ram = rssKb >= 1048576 ? $"{rssKb / 1048576:N1} GB" : rssKb >= 1024 ? $"{rssKb / 1024:N0} MB" : $"{rssKb:N0} KB";
                t.AddRow(new Markup($"[#a9b1d6]{f[0]}[/]"), new Markup(Markup.Escape(f[1])), new Markup($"[#a9b1d6]{Markup.Escape(f[2])}[/]"),
                         new Markup($"[{(Formato.Porcentaje(f[3]) > 50 ? "#e0af68" : "white")}]{f[3]}[/]"), new Markup(ram), new Markup($"[#7dcfff]{Markup.Escape(f[5])}[/]"));
            }
            contenido = new Rows(new Markup($"[#737aa2]{filas.Count} proceso(s) · actualizado {_horaVista:HH:mm:ss}[/]"), t);
        }
        else contenido = Cargando();
        return new Spectre.Console.Panel(contenido) { Border = BoxBorder.Rounded, BorderStyle = new Style(Tema.Morado), Expand = true, Padding = new Padding(1, 0) }
            .Header($" [bold]Procesos[/] · [bold white]{Markup.Escape(c.Nombre)}[/] ");
    }

    IRenderable VistaConsumo(int ancho)
    {
        var c = _actual!;
        IRenderable contenido;
        if (_datosVista is Dictionary<string, string> s)
        {
            int wb = Math.Clamp(ancho / 3, 20, 50);
            double cpu = Formato.Porcentaje(s.GetValueOrDefault("CPUPerc", "0")), mem = Formato.Porcentaje(s.GetValueOrDefault("MemPerc", "0"));
            var g = new Grid().AddColumn(new GridColumn().NoWrap().PadRight(3)).AddColumn(new GridColumn().NoWrap().PadRight(2)).AddColumn(new GridColumn());
            g.AddRow(new Markup("[bold]CPU[/]"), new Markup(Formato.Barra(cpu, wb, cpu > 80 ? "#f7768e" : "#9ece6a")), new Markup($"[bold]{cpu:N1} %[/]  [#565f89](100 % = un núcleo)[/]"));
            g.AddRow(new Markup(""), new Markup($"[#9ece6a]{Formato.Grafico(_histCpu, wb)}[/]"), new Markup($"[#565f89]últimos {_histCpu.Count * 3} s[/]"));
            g.AddRow(new Markup(" "), new Markup(" "), new Markup(" "));
            g.AddRow(new Markup("[bold]RAM[/]"), new Markup(Formato.Barra(mem, wb, mem > 80 ? "#f7768e" : "#7dcfff")), new Markup($"[bold]{Markup.Escape(s.GetValueOrDefault("MemUsage", ""))}[/]  [#565f89]({mem:N1} %)[/]"));
            g.AddRow(new Markup(" "), new Markup(" "), new Markup(" "));
            var red = s.GetValueOrDefault("NetIO", " / ").Split(" / ");
            var disco = s.GetValueOrDefault("BlockIO", " / ").Split(" / ");
            g.AddRow(new Markup("[bold]Red[/]"), new Markup($"↓ [bold]{Markup.Escape(red.ElementAtOrDefault(0) ?? "")}[/]   ↑ [bold]{Markup.Escape(red.ElementAtOrDefault(1) ?? "")}[/]"), new Markup("[#565f89]recibido / enviado[/]"));
            g.AddRow(new Markup("[bold]Disco[/]"), new Markup($"lectura [bold]{Markup.Escape(disco.ElementAtOrDefault(0) ?? "")}[/]   escritura [bold]{Markup.Escape(disco.ElementAtOrDefault(1) ?? "")}[/]"), new Markup(""));
            g.AddRow(new Markup("[bold]Procesos[/]"), new Markup($"[bold]{Markup.Escape(s.GetValueOrDefault("PIDs", ""))}[/]"), new Markup(""));
            contenido = new Rows(new Markup($"[#737aa2]actualizado {_horaVista:HH:mm:ss}[/]\n"), g);
        }
        else contenido = Cargando();
        return new Spectre.Console.Panel(contenido) { Border = BoxBorder.Rounded, BorderStyle = new Style(Tema.Verde), Expand = true, Padding = new Padding(2, 1) }
            .Header($" [bold]Consumo[/] · [bold white]{Markup.Escape(c.Nombre)}[/] ");
    }

    IRenderable VistaDetalles()
    {
        var c = _actual!;
        IRenderable contenido;
        if (_datosVista is List<(string, string)> filas)
        {
            var g = new Grid().AddColumn(new GridColumn().NoWrap().PadRight(3)).AddColumn(new GridColumn());
            foreach (var (k, v) in filas) g.AddRow(new Markup($"[#737aa2]{Markup.Escape(k)}[/]"), new Markup(k == "Variables" ? $"[#565f89]{Markup.Escape(v)}[/]" : $"[white]{Markup.Escape(v)}[/]"));
            contenido = g;
        }
        else contenido = Cargando();
        return new Spectre.Console.Panel(contenido) { Border = BoxBorder.Rounded, BorderStyle = new Style(Tema.Azul), Expand = true, Padding = new Padding(2, 1) }
            .Header($" [bold]Detalles[/] · [bold white]{Markup.Escape(c.Nombre)}[/] ");
    }

    IRenderable Confirmar()
    {
        var enMarcha = _lista.Where(c => c.EnMarcha).Select(c => c.Nombre).ToList();
        string detalle = _listaHora == null || _listaError != null
            ? "[#e0af68]No se pudo leer la lista de contenedores:[/]\nno se sabe si hay alguno en marcha."
            : $"Hay [bold #e0af68]{enMarcha.Count}[/] contenedor(es) en marcha:\n[#e0af68]{Markup.Escape(string.Join(", ", enMarcha))}[/]";
        var txt = $"\n[bold]¿Apagar la VM de Docker?[/]\n\n{detalle}\n\n[#737aa2]Se detendrán.[/]\n\n{Formato.Tecla("S")} sí, apagar     {Formato.Tecla("N")} no\n";
        return new Spectre.Console.Panel(Align.Center(new Markup(txt).Justify(Justify.Center), VerticalAlignment.Middle))
        { Border = BoxBorder.Rounded, BorderStyle = new Style(Tema.Rojo), Expand = true };
    }
}

/// <summary>Colores de la interfaz: la paleta Tokyo Night, la misma que usa la ventana.</summary>
static class Tema
{
    public static readonly Color Verde = new(0x9e, 0xce, 0x6a), Ambar = new(0xe0, 0xaf, 0x68), Rojo = new(0xf7, 0x76, 0x8e),
        Azul = new(0x7a, 0xa2, 0xf7), Cian = new(0x7d, 0xcf, 0xff), Morado = new(0xbb, 0x9a, 0xf7),
        Tenue = new(0x56, 0x5f, 0x89), Borde = new(0x41, 0x48, 0x68);
}

/// <summary>Ajustes de la ventana de consola: secuencias VT, sin edición rápida y barra de título oscura.</summary>
static class Ventana
{
    [DllImport("kernel32.dll")] static extern IntPtr GetStdHandle(int n);
    [DllImport("kernel32.dll")] static extern bool GetConsoleMode(IntPtr h, out uint m);
    [DllImport("kernel32.dll")] static extern bool SetConsoleMode(IntPtr h, uint m);
    [DllImport("kernel32.dll")] static extern IntPtr GetConsoleWindow();
    [DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr h, int attr, ref int val, int size);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr LoadImage(IntPtr inst, string nombre, uint tipo, int cx, int cy, uint carga);
    [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] static extern uint GetDpiForWindow(IntPtr h);
    static string? _icono;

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
    static string _posicion = "";

    static MONITORINFO Monitor(IntPtr m) { var i = new MONITORINFO { cbSize = Marshal.SizeOf<MONITORINFO>() }; GetMonitorInfo(m, ref i); return i; }

    /// <summary>
    /// Dónde está la ventana, como "izq,arriba,der,abajo,maximizada", en las coordenadas de SetWindowPlacement.
    /// A la vista se toma su sitio real (GetWindowPlacement no refleja una ventana acoplada a media pantalla, y
    /// de una maximizada da el sitio anterior, que puede ser otro monitor); minimizada, el sitio al que volverá.
    /// </summary>
    static string? LeerPosicion(IntPtr w, out WINDOWPLACEMENT p)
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
                // Maximizada en un monitor distinto del de su tamaño normal: se lleva ese tamaño al monitor donde está.
                RECT a = Monitor(mr).rcMonitor, b = Monitor(mv).rcMonitor;
                int dx = b.L - a.L, dy = b.T - a.T;
                r = new RECT { L = r.L + dx, T = r.T + dy, R = r.R + dx, B = r.B + dy };
            }
        }
        else
        {
            max = false;
            if (GetWindowRect(w, out var real) && real.R - real.L >= 200)
            {
                var m = Monitor(MonitorFromRect(ref real, 2));
                int dx = m.rcWork.L - m.rcMonitor.L, dy = m.rcWork.T - m.rcMonitor.T; // de pantalla a área de trabajo
                r = new RECT { L = real.L - dx, T = real.T - dy, R = real.R - dx, B = real.B - dy };
            }
        }
        return $"{r.L},{r.T},{r.R},{r.B},{(max ? 1 : 0)}";
    }

    /// <summary>
    /// Devuelve la ventana al sitio (y al monitor) donde estaba la última vez, sin sacarla de minimizada.
    /// Si ese monitor ya no está conectado no hace nada: se queda donde Windows la ponga y la posición
    /// guardada se conserva por si el monitor vuelve.
    /// </summary>
    public static void RestaurarPosicion()
    {
        var w = GetConsoleWindow();
        if (w == IntPtr.Zero) return;
        var previo = IntPtr.Zero;
        try
        {
            previo = SetThreadDpiAwarenessContext((IntPtr)(-4)); // coordenadas reales en cualquier monitor
            _posicion = LeerPosicion(w, out var p) ?? "";
            if (!File.Exists(Cfg.Posicion)) return;
            var n = File.ReadAllText(Cfg.Posicion).Split(',').Select(x => int.Parse(x.Trim())).ToArray();
            if (n.Length < 5 || n[2] - n[0] < 200 || n[3] - n[1] < 100) return;
            // La barra de título tiene que caer en un monitor conectado.
            var barra = new RECT { L = n[0] + 40, T = n[1], R = n[2] - 40, B = n[1] + 30 };
            if (MonitorFromRect(ref barra, 0) == IntPtr.Zero) return;
            bool minimizada = IsIconic(w) || p.showCmd is 2 or 6 or 7;
            p.rc = new RECT { L = n[0], T = n[1], R = n[2], B = n[3] };
            p.flags = minimizada && n[4] == 1 ? 2 : 0;               // al restaurarla, que vuelva maximizada
            p.showCmd = minimizada ? 7 : 4;                           // sin activar en ningún caso (maximizar activaría)
            if (SetWindowPlacement(w, ref p)) _posicion = string.Join(",", n.Take(5));
        }
        catch { }
        finally { if (previo != IntPtr.Zero) SetThreadDpiAwarenessContext(previo); }
    }

    /// <summary>Guarda la posición de la ventana si ha cambiado (el usuario la movió, la cambió de tamaño o de monitor).</summary>
    public static void GuardarPosicion()
    {
        var previo = IntPtr.Zero;
        try
        {
            previo = SetThreadDpiAwarenessContext((IntPtr)(-4));
            var w = GetConsoleWindow();
            if (w == IntPtr.Zero || IsIconic(w)) return; // minimizada no se sabe más de lo ya guardado
            var s = LeerPosicion(w, out _);
            if (s == null || s == _posicion) return;
            File.WriteAllText(Cfg.Posicion, s);
            _posicion = s;
        }
        catch { }
        finally { if (previo != IntPtr.Zero) SetThreadDpiAwarenessContext(previo); }
    }

    /// <summary>Pone en la ventana y en la barra de tareas la ballena con el punto de estado: encendida, apagando o apagada.</summary>
    public static void Icono(string estado)
    {
        if (_icono == estado) return;
        _icono = estado;
        try
        {
            var w = GetConsoleWindow();
            // Iconos propios del usuario, si los puso en %LOCALAPPDATA%\docker-vm\iconos; si no, los del programa.
            string nombre = $"docker-vm-{estado}.ico";
            if (w == IntPtr.Zero) return;
            uint dpi = 96;
            try { dpi = Math.Max(96, GetDpiForWindow(w)); } catch { }
            int chico = (int)(16 * dpi / 96), grande = (int)(32 * dpi / 96);
            IntPtr hChico = IntPtr.Zero, hGrande = IntPtr.Zero;
            // Primero el del usuario; si no existe o no se puede cargar, el del programa.
            foreach (var ruta in new[] { System.IO.Path.Combine(Cfg.Carpeta, "iconos", nombre), System.IO.Path.Combine(AppContext.BaseDirectory, "iconos", nombre) })
            {
                if (!System.IO.File.Exists(ruta)) continue;
                hChico = LoadImage(IntPtr.Zero, ruta, 1, chico, chico, 0x10);    // IMAGE_ICON, LR_LOADFROMFILE
                hGrande = LoadImage(IntPtr.Zero, ruta, 1, grande, grande, 0x10);
                if (hChico != IntPtr.Zero && hGrande != IntPtr.Zero) break;
            }
            if (hChico != IntPtr.Zero) SendMessage(w, 0x80, IntPtr.Zero, hChico);   // WM_SETICON, ICON_SMALL
            if (hGrande != IntPtr.Zero) SendMessage(w, 0x80, (IntPtr)1, hGrande);   // ICON_BIG: el de la barra de tareas
        }
        catch { }
    }

    public static void Preparar()
    {
        RestaurarPosicion();
        try
        {
            var salida = GetStdHandle(-11);
            if (GetConsoleMode(salida, out var m)) SetConsoleMode(salida, m | 0x0004 | 0x0001); // VT + salida procesada
            var entrada = GetStdHandle(-10);
            if (GetConsoleMode(entrada, out var e)) SetConsoleMode(entrada, (e | 0x0080) & ~0x0040u); // extendido, sin edición rápida
            var w = GetConsoleWindow();
            int oscuro = 1;
            if (w != IntPtr.Zero) DwmSetWindowAttribute(w, 20, ref oscuro, 4); // DWMWA_USE_IMMERSIVE_DARK_MODE
            Icono("encendida");
        }
        catch { }
    }
}

static class Programa
{
    static int Main()
    {
        if (Cfg.Error != null)
        {
            Console.WriteLine("Panel de docker-vm: " + Cfg.Error);
            Console.WriteLine("Pulsa una tecla para cerrar.");
            try { Console.ReadKey(true); } catch { }
            return 1;
        }
        using var mutex = new Mutex(true, Cfg.Mutex, out bool creado);
        if (!creado) return 0;
        Ventana.Preparar();
        Cierre.Instalar();
        FinDeSesion.Instalar();
        try { new Panel().Ejecutar(); Ventana.GuardarPosicion(); }
        catch (Exception e)
        {
            Registro.Escribir("Error del panel: " + e);
            Console.Write("\x1b[?25h\x1b[?1049l");
            Console.WriteLine("El panel falló: " + e.Message);
            Console.WriteLine("La VM sigue encendida. Detalle en " + Cfg.Log);
            Console.WriteLine("Para apagarla, cierra esta ventana con la X.");
            Console.WriteLine("Si pulsas una tecla, el panel se cierra y la VM sigue encendida; volverá a abrirse con el siguiente comando docker.");
            try { Console.ReadKey(true); } catch { }
        }
        finally { Hijos.CerrarTodos(); }
        return 0;
    }
}
