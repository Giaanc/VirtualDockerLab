using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

// iniciar-minimizado.exe [opciones] <programa> [argumentos]
// Lanza un programa con su ventana minimizada, sin mostrar ninguna ventana propia (es una aplicación sin consola).
// Opciones:
//   /mostrar:N          modo de ShowWindow para el programa lanzado (por defecto 7 = SW_SHOWMINNOACTIVE).
//   /titulo:X           título inicial de la consola; conhost lo usa para leer la configuración de HKCU\Console\X.
//   /devolver-foco:MS   vigila durante MS milisegundos: si la consola recién creada se queda con el foco estando
//                       minimizada u oculta (pasa al lanzarla desde el Programador de tareas, aunque se pida
//                       "sin activar"), se lo devuelve a la ventana que lo tenía.
//   /metodo:N           cómo devolverlo: 0 = SetForegroundWindow y, si no basta, ocultar la consola y volver a
//                       minimizarla (por defecto); 1 = solo lo primero; 2 = solo lo segundo.
//   /depurar:RUTA       escribe en RUTA (sin espacios) lo que va haciendo.
// Lo usa la tarea programada "docker-vm - ventana indicadora" para abrir el panel de la VM de Docker.
// Se compila con el csc.exe de .NET Framework incluido en Windows.
static class IniciarMinimizado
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

    // ¿La ventana es de lo que lanzamos? La consola figura a nombre del programa que corre dentro de conhost,
    // así que vale el proceso lanzado o cualquiera que descienda de él. Evita tocar consolas de otros programas.
    static bool EsNuestra(IntPtr ventana, uint lanzado)
    {
        uint pid;
        if (GetWindowThreadProcessId(ventana, out pid) == 0 || pid == 0) return false;
        if (pid == lanzado) return true;
        var padres = new Dictionary<uint, uint>();
        IntPtr snap = CreateToolhelp32Snapshot(0x2, 0); // TH32CS_SNAPPROCESS
        if (snap == new IntPtr(-1)) return false;
        try
        {
            var e = new PROCESSENTRY32();
            e.dwSize = (uint)Marshal.SizeOf(typeof(PROCESSENTRY32));
            if (Process32FirstW(snap, ref e))
            {
                do { padres[e.th32ProcessID] = e.th32ParentProcessID; } while (Process32NextW(snap, ref e));
            }
        }
        finally { CloseHandle(snap); }
        uint actual = pid;
        for (int i = 0; i < 6; i++)
        {
            uint padre;
            if (!padres.TryGetValue(actual, out padre) || padre == 0) return false;
            if (padre == lanzado) return true;
            actual = padre;
        }
        return false;
    }

    const string ClaseConsola = "ConsoleWindowClass";
    static string depurar;
    static readonly Stopwatch reloj = Stopwatch.StartNew();

    static void Log(string m)
    {
        if (depurar == null) return;
        try { System.IO.File.AppendAllText(depurar, reloj.ElapsedMilliseconds.ToString().PadLeft(5) + " ms  " + m + Environment.NewLine); } catch { }
    }

    static string Clase(IntPtr h) { var c = new StringBuilder(64); GetClassName(h, c, 64); return c.ToString(); }
    static string Desc(IntPtr h)
    {
        if (h == IntPtr.Zero) return "(ninguna)";
        var t = new StringBuilder(80); GetWindowText(h, t, 80);
        return Clase(h) + " '" + t + "'" + (IsWindowVisible(h) ? "" : " oculta") + (IsIconic(h) ? " minimizada" : "");
    }

    static HashSet<IntPtr> Consolas()
    {
        var r = new HashSet<IntPtr>();
        EnumWindows(delegate (IntPtr h, IntPtr l) { if (Clase(h) == ClaseConsola) r.Add(h); return true; }, IntPtr.Zero);
        return r;
    }

    static int Main()
    {
        // Todo lo que va tras el nombre de este ejecutable y sus opciones se pasa tal cual como línea de órdenes.
        string cl = Environment.CommandLine;
        int i;
        if (cl.Length > 0 && cl[0] == '"') { i = cl.IndexOf('"', 1); i = i < 0 ? cl.Length : i + 1; }
        else { i = cl.IndexOf(' '); if (i < 0) i = cl.Length; }
        string resto = cl.Substring(i).TrimStart();

        short modo = 7;
        string titulo = null;
        int devolverMs = 0, metodo = 0;
        while (resto.StartsWith("/"))
        {
            int fin = resto.IndexOf(' ');
            if (fin < 0) fin = resto.Length;
            string op = resto.Substring(0, fin);
            int dp = op.IndexOf(':');
            string nombre = dp < 0 ? op : op.Substring(0, dp), valor = dp < 0 ? "" : op.Substring(dp + 1);
            if (nombre == "/mostrar") { short v; if (short.TryParse(valor, out v)) modo = v; } // un valor no numérico no debe dejarla oculta
            else if (nombre == "/titulo") titulo = valor;
            else if (nombre == "/devolver-foco") int.TryParse(valor, out devolverMs);
            else if (nombre == "/metodo") int.TryParse(valor, out metodo);
            else if (nombre == "/depurar") depurar = valor;
            else break; // no es una opción nuestra: empieza el programa
            resto = resto.Substring(fin).TrimStart();
        }
        if (resto.Length == 0) return 1;

        timeBeginPeriod(1);
        IntPtr previa = GetForegroundWindow();
        var consolasPrevias = devolverMs > 0 ? Consolas() : new HashSet<IntPtr>();
        Log("ventana con el foco antes de lanzar: " + Desc(previa));

        var si = new STARTUPINFO();
        si.cb = Marshal.SizeOf(typeof(STARTUPINFO));
        si.dwFlags = 0x1;      // STARTF_USESHOWWINDOW
        si.wShowWindow = modo; // 7 = SW_SHOWMINNOACTIVE: minimizada y sin activarse
        if (titulo != null) si.lpTitle = titulo;
        PROCESS_INFORMATION pi;
        if (!CreateProcess(null, new StringBuilder(resto), IntPtr.Zero, IntPtr.Zero, false, 0, IntPtr.Zero, null, ref si, out pi))
            return Marshal.GetLastWin32Error();
        uint lanzado = (uint)pi.dwProcessId;
        CloseHandle(pi.hThread);
        // El handle del proceso se conserva hasta el final: mientras exista, Windows no reutiliza su identificador.
        Log("lanzado: " + resto);

        IntPtr anterior = previa;
        int devoluciones = 0;
        while (reloj.ElapsedMilliseconds < devolverMs && devoluciones < 6)
        {
            IntPtr fg = GetForegroundWindow();
            if (fg != anterior) { Log("foco -> " + Desc(fg)); anterior = fg; }

            // La consola nueva tiene el foco sin estar a la vista: el teclado se quedaría escribiendo en ella.
            // Si el usuario la abre a propósito desde la barra de tareas ya no está minimizada y no se toca.
            if (fg != IntPtr.Zero && fg != previa && !consolasPrevias.Contains(fg) && Clase(fg) == ClaseConsola
                && (IsIconic(fg) || !IsWindowVisible(fg)) && EsNuestra(fg, lanzado))
            {
                bool resuelto = false;
                if (metodo != 2 && previa != IntPtr.Zero && IsWindow(previa))
                {
                    bool r = SetForegroundWindow(previa);
                    Thread.Sleep(1);
                    resuelto = GetForegroundWindow() != fg;
                    Log("SetForegroundWindow(ventana previa) = " + r + "; resuelto = " + resuelto);
                }
                if (!resuelto && metodo != 1)
                {
                    ShowWindow(fg, 0); // al ocultar la ventana activa, Windows activa la siguiente (la que se estaba usando)
                    ShowWindow(fg, 7);
                    Thread.Sleep(1);
                    Log("ocultar y volver a minimizar; foco ahora: " + Desc(GetForegroundWindow()));
                }
                devoluciones++;
            }
            Thread.Sleep(1);
        }
        CloseHandle(pi.hProcess);
        Log("fin");
        return 0;
    }
}
