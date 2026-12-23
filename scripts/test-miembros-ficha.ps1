[CmdletBinding()]
param(
    [string]$RepoRoot,
    [string]$SqlServerInstance = "",
    [string]$OutputDirectory = "",
    [switch]$RequireSql
)

# Prueba de la ficha superpuesta de Miembros (#56, #81) sobre la aplicación compilada en Release: abre MainWindow con el
# esquema real en una base aislada, comprueba el comportamiento de la ficha y guarda capturas de ambos temas.
# No sustituye la validación manual en Windows 11 con el lector físico: aquí la captura de huella es sintética.

if ([string]::IsNullOrWhiteSpace($RepoRoot)) { $RepoRoot = Split-Path -Parent $PSScriptRoot }
$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path
$ErrorActionPreference = "Stop"
$passedChecks = 0
$failedChecks = 0

function Assert-Check {
    param([string]$Name, [bool]$Success, [string]$Message)
    if ($Success) {
        $script:passedChecks++
        Write-Host "[PASS] $($Name): $Message" -ForegroundColor Green
    } else {
        $script:failedChecks++
        Write-Host "[FAIL] $($Name): $Message" -ForegroundColor Red
    }
}

function Invoke-LotesSql {
    param([string]$ConnectionString, [string]$SqlScript)
    $conn = New-Object System.Data.SqlClient.SqlConnection($ConnectionString)
    $conn.Open()
    try {
        foreach ($lote in [regex]::Split($SqlScript, '(?im)^\s*GO\s*$')) {
            if ([string]::IsNullOrWhiteSpace($lote)) { continue }
            $cmd = $conn.CreateCommand()
            $cmd.CommandTimeout = 120
            $cmd.CommandText = $lote
            [void]$cmd.ExecuteNonQuery()
        }
    } finally {
        $conn.Dispose()
    }
}

Write-Host "=== Ficha superpuesta de Miembros (#56, #81) ===" -ForegroundColor Cyan

if ([string]::IsNullOrWhiteSpace($SqlServerInstance)) {
    if ($RequireSql) {
        Write-Host "[FAIL] Falta -SqlServerInstance (p. ej. '(localdb)\MSSQLLocalDB')." -ForegroundColor Red
        exit 1
    }
    Write-Host "[SKIP] Indica -SqlServerInstance '(localdb)\MSSQLLocalDB' para ejecutar la prueba de la ficha." -ForegroundColor DarkYellow
    exit 0
}

$binDir = Join-Path $RepoRoot "Sistema_Gimnasio\bin\Release"
if (-not (Test-Path -LiteralPath (Join-Path $binDir "Sistema_Gimnasio.exe"))) {
    Write-Host "[FAIL] Compila antes la solución en Release: falta $binDir\Sistema_Gimnasio.exe" -ForegroundColor Red
    exit 1
}
if ([string]::IsNullOrWhiteSpace($OutputDirectory)) { $OutputDirectory = Join-Path $RepoRoot "artifacts\ficha-miembros" }
New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null
$OutputDirectory = (Resolve-Path -LiteralPath $OutputDirectory).Path
# Rastro desde el principio: así el artefacto se publica aunque falle la preparación o el arnés se bloquee.
$progressPath = Join-Path $OutputDirectory "avance.txt"
Set-Content -LiteralPath $progressPath -Value "Preparación de la prueba" -Encoding UTF8

$vsWhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$cscExe = $env:ROSLYN_CSC_PATH
if ([string]::IsNullOrWhiteSpace($cscExe) -and (Test-Path -LiteralPath $vsWhere)) {
    $cscExe = & $vsWhere -all -products * -requires Microsoft.Component.MSBuild -property installationPath 2>$null |
        ForEach-Object { Join-Path $_ "MSBuild\Current\Bin\Roslyn\csc.exe" } |
        Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
}
if ([string]::IsNullOrWhiteSpace($cscExe)) {
    Write-Host "[FAIL] No se encontró csc.exe de Roslyn." -ForegroundColor Red
    exit 1
}

$harnessCode = @'
using System;
using System.Collections.Generic;
using System.Data;
using System.Data.SqlClient;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using BiometricApp;
using DPUruNet;
using Gym_System.Core;
using Sistema_Gimnasio;
using Sistema_Gimnasio.Views;

// Se ejecuta en un AppDomain propio: así GymDbConnection apunta a la base de pruebas y los recursos de la app se resuelven igual que en producción.
public sealed class PruebaFicha : MarshalByRefObject
{
    private const BindingFlags Todo = BindingFlags.Instance | BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic;
    private static readonly List<string> Dialogos = new List<string>();
    private static readonly List<string> Resultados = new List<string>();
    private static string _salida;
    private static string _cs;

    [STAThread]
    public static int Main(string[] args)
    {
        AppDomain dominio = AppDomain.CreateDomain("ficha", null, new AppDomainSetup
        {
            ApplicationBase = AppDomain.CurrentDomain.BaseDirectory,
            ConfigurationFile = args[0]
        });
        PruebaFicha prueba = (PruebaFicha)dominio.CreateInstanceAndUnwrap(typeof(PruebaFicha).Assembly.FullName, typeof(PruebaFicha).FullName);
        string[] lineas = prueba.Ejecutar(args[1], args[2]);
        File.WriteAllLines(Path.Combine(args[1], "resultados.txt"), lineas, new UTF8Encoding(true));
        // Con los resultados escritos se termina en seco: Environment.Exit puede esperar para siempre a los hilos de WPF o del SDK.
        System.Diagnostics.Process.GetCurrentProcess().Kill();
        return 0;
    }

    public string[] Ejecutar(string salida, string cs)
    {
        _salida = salida;
        _cs = cs;
        Anotar("Inicio");
        Thread interfaz = Thread.CurrentThread;
        new Thread(VigilarDialogos) { IsBackground = true }.Start();
        new Thread(() => ReportarBloqueo(interfaz)) { IsBackground = true }.Start();
        try
        {
            Correr();
        }
        catch (Exception ex)
        {
            Exception raiz = ex.GetBaseException();
            Resultados.Add("FAIL\tLa prueba terminó\t" + raiz.GetType().Name + ": " + raiz.Message + " " + (raiz.StackTrace ?? "").Replace("\r", "").Replace("\n", " | "));
        }
        return Resultados.ToArray();
    }

    private static void Correr()
    {
        // No se crea App: su constructor encola OnStartup, que abre el inicio de sesión modal en cuanto se atiende la cola.
        // Se cargan los mismos diccionarios que App.xaml y la sesión se abre abajo por el contexto de pruebas.
        Application.ResourceAssembly = typeof(App).Assembly;
        Application app = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
        foreach (string origen in new[] { "Temas/Oscuro.xaml", "Temas/Estilos.xaml" })
        {
            app.Resources.MergedDictionaries.Add(new ResourceDictionary { Source = new Uri(origen, UriKind.Relative) });
        }
        ComponentDispatcher.EnterThreadModal += (s, e) => Dispatcher.CurrentDispatcher.BeginInvoke(new Action(CerrarVentanasModales), DispatcherPriority.Loaded);
        Anotar("Recursos cargados");
        NotificadorCambioMiembro.OnMiembroModificado = BiometricCache.Invalidar;
        BiometricCache.ValidadorCadenaConexion = ValidadorConexionSql.ExigirCifradoSiEsRed;

        long idOp = Escalar("SELECT id FROM dbo.Operadores WHERE usuario = N'admin.ficha';");
        Func<long, OperadorResumen> validador = id => new OperadorResumen(id, "admin.ficha", "Admin Ficha", RolOperador.Admin, true, false, DateTime.UtcNow);
        typeof(Autorizacion).GetMethod("ConfigurarValidadorOperador", Todo).Invoke(null, new object[] { validador });
        object operador = typeof(OperadorAutenticado).GetConstructors(Todo).First(c => c.GetParameters().Length == 7)
            .Invoke(new object[] { idOp, "admin.ficha", "Admin Ficha", RolOperador.Admin, DateTime.UtcNow, false, null });
        typeof(SesionOperador).GetMethod("UsarContextoTemporal", Todo).Invoke(null, new object[] { operador, null });

        Anotar("Sesión abierta");
        MainWindow ventana = new MainWindow { WindowStartupLocation = WindowStartupLocation.Manual, Left = 0, Top = 0 };
        app.MainWindow = ventana;
        ventana.Show();
        Anotar("Ventana principal visible");
        typeof(MainWindow).GetMethod("AbrirMiembros", Todo).Invoke(ventana, new object[] { null, false, false, false });
        Bombear();
        Anotar("Miembros abierto");

        MiembrosView vista = (MiembrosView)Campo<ContentControl>(ventana, "MainContent").Content;
        DataGrid tabla = Campo<DataGrid>(vista, "membersDataGrid");
        Border ficha = Campo<Border>(vista, "fichaPanel");
        Button huella = Campo<Button>(vista, "btnHuellaFicha");
        Button pago = Campo<Button>(vista, "btnPagoFicha");
        ContextMenu menu = Campo<ContextMenu>(vista, "menuFicha");

        Comprobar("La vista carga los socios con la ficha cerrada", tabla.Items.Count == 5 && ficha.Visibility == Visibility.Collapsed && Dialogos.Count == 0,
            "socios=" + tabla.Items.Count + ", ficha=" + ficha.Visibility + ", diálogos=" + string.Join(" / ", Dialogos));

        double anchoAntes = tabla.ActualWidth;
        double[] columnasAntes = tabla.Columns.Select(c => c.ActualWidth).ToArray();
        tabla.SelectedItem = Fila(tabla, "Sofía Ramírez");
        Bombear();
        Rect zona = ficha.TransformToAncestor(vista).TransformBounds(new Rect(ficha.RenderSize));
        Rect zonaTabla = tabla.TransformToAncestor(vista).TransformBounds(new Rect(tabla.RenderSize));
        Comprobar("Al seleccionar un socio la ficha se superpone y la tabla no cambia de ancho",
            ficha.Visibility == Visibility.Visible && tabla.ActualWidth == anchoAntes && columnasAntes.SequenceEqual(tabla.Columns.Select(c => c.ActualWidth)) && zona.IntersectsWith(zonaTabla),
            "tabla " + N(anchoAntes) + " -> " + N(tabla.ActualWidth) + ", ficha x=" + N(zona.Left) + ".." + N(zona.Right));
        Comprobar("La ficha queda a la derecha y ocupa el alto de la vista",
            vista.ActualWidth - zona.Right <= 12 && zona.Top <= 1 && vista.ActualHeight - zona.Bottom <= 17, "ficha " + N(zona.Top) + ".." + N(zona.Bottom) + " de " + N(vista.ActualHeight));
        Comprobar("La fila Huella ofrece Reemplazar o Registrar según el socio", Equals(huella.Content, "Reemplazar") && huella.IsVisible, "con huella: " + huella.Content);
        Capturar(ventana, "ficha-oscuro");

        // Ambos temas: la ficha usa los pinceles activos, no colores propios.
        bool temas = ReferenceEquals(ficha.Background, app.Resources["SheetBg"]);
        App.AplicarTema(App.TemaVisual.Claro);
        Bombear();
        temas = temas && ReferenceEquals(ficha.Background, app.Resources["SheetBg"]);
        Capturar(ventana, "ficha-claro");
        App.AplicarTema(App.TemaVisual.Oscuro);
        Bombear();
        Comprobar("La ficha toma los colores del tema activo (oscuro y claro)", temas, "Background = SheetBg del tema en ambos");

        tabla.SelectedItem = Fila(tabla, "Nicolás Martínez");
        Bombear();
        Comprobar("Un socio sin huella puede registrarla desde su ficha", Equals(huella.Content, "Registrar") && huella.IsVisible, "sin huella: " + huella.Content);
        Capturar(ventana, "ficha-sin-huella");

        // Menú «…»: contiene el historial y comprobantes; Esc con el menú abierto no cierra la ficha.
        Pulsar(Campo<Button>(vista, "btnMasFicha"));
        Bombear();
        bool menuAbierto = menu.IsOpen;
        MenuItem historial = Campo<MenuItem>(vista, "receiptButton");
        if (menuAbierto) CapturarElemento(menu, "ficha-menu");
        Tecla(vista, vista, Key.Escape);
        Comprobar("El menú «…» abre el historial y comprobantes, y Esc no cierra la ficha mientras está abierto",
            menuAbierto && menu.Items.Contains(historial) && ficha.Visibility == Visibility.Visible, "abierto=" + menuAbierto);
        menu.IsOpen = false;
        Bombear();

        // Teclado: Esc cierra y devuelve el foco a la fila; Enter la vuelve a abrir con el foco en sus acciones.
        pago.Focus();
        Tecla(vista, pago, Key.Escape);
        Bombear();
        DependencyObject enfocado = FocusManager.GetFocusedElement(ventana) as DependencyObject;
        DataGridRow filaFoco = Ancestro<DataGridRow>(enfocado);
        Comprobar("Esc cierra la ficha y devuelve el foco a la fila del socio",
            ficha.Visibility == Visibility.Collapsed && tabla.SelectedItem == null && filaFoco != null && Nombre(filaFoco.Item) == "Nicolás Martínez",
            "ficha=" + ficha.Visibility + ", foco=" + (enfocado == null ? "ninguno" : enfocado.GetType().Name) + ", fila=" + (filaFoco == null ? "-" : Nombre(filaFoco.Item)));
        if (enfocado is UIElement) Tecla(vista, (UIElement)enfocado, Key.Enter);
        Bombear();
        Comprobar("Enter sobre la fila abre la ficha con el foco en Registrar pago",
            ficha.Visibility == Visibility.Visible && ReferenceEquals(FocusManager.GetFocusedElement(ventana), pago), "ficha=" + ficha.Visibility);
        Pulsar(Campo<Button>(vista, "btnCerrarFicha"));
        Bombear();
        Comprobar("La X cierra la ficha", ficha.Visibility == Visibility.Collapsed && tabla.SelectedItem == null, "ficha=" + ficha.Visibility);

        // Casos límite de contenido.
        tabla.SelectedItem = tabla.Items.Cast<DataRowView>().First(f => Nombre(f).StartsWith("Maximiliano", StringComparison.Ordinal));
        Bombear();
        Capturar(ventana, "ficha-nombre-largo");
        tabla.SelectedItem = Fila(tabla, "Irene Valdés");
        Bombear();
        Capturar(ventana, "ficha-sin-membresia");

        // Reemplazo: responder No (el vigía responde No a toda pregunta) no abre la captura ni cambia nada.
        tabla.SelectedItem = Fila(tabla, "Sofía Ramírez");
        Bombear();
        Pulsar(huella);
        Bombear();
        bool pregunto;
        lock (Dialogos) pregunto = Dialogos.Count == 1 && Dialogos[0].Contains("Reemplazar huella");
        Comprobar("Reemplazar pide confirmación y responder No conserva la huella",
            pregunto && System.Windows.Forms.Application.OpenForms.Count == 0 && Escalar("SELECT COUNT_BIG(*) FROM dbo.Miembros WHERE nombre = N'Sofía Ramírez' AND huella = N'HUELLA_SINTETICA';") == 1,
            "diálogos: " + string.Join(" / ", Dialogos));

        ProbarFormHuella();

        // Tras guardar, la lista recargada mantiene abierta la ficha del mismo socio.
        tabla.SelectedItem = Fila(tabla, "Nicolás Martínez");
        typeof(MiembrosView).GetMethod("CargarMiembros", Todo).Invoke(vista, null);
        Bombear();
        Comprobar("Al recargar, la ficha sigue en el mismo socio y muestra la huella registrada",
            ficha.Visibility == Visibility.Visible && Nombre(ficha.DataContext) == "Nicolás Martínez" && Equals(huella.Content, "Reemplazar"), "botón=" + huella.Content);

        lock (Dialogos)
        {
            Comprobar("No apareció ningún otro diálogo ni ventana modal", Dialogos.Count == 1, "diálogos: " + string.Join(" / ", Dialogos));
        }
    }

    private static void ProbarFormHuella()
    {
        long id = Escalar("SELECT id FROM dbo.Miembros WHERE nombre = N'Nicolás Martínez';");
        FormHuella form = new FormHuella(id, "Nicolás Martínez", false);
        form.Show();
        Bombear();
        System.Windows.Forms.Button guardar = Campo<System.Windows.Forms.Button>(form, "GuardarBut");
        System.Windows.Forms.Label estado = Campo<System.Windows.Forms.Label>(form, "lblEstadoGuardado");
        guardar.PerformClick();
        Bombear();
        Comprobar("Guardar sin las 4 capturas avisa y no escribe",
            form.Visible && estado.Text.Contains("4 capturas") && Escalar("SELECT COUNT_BIG(*) FROM dbo.Miembros WHERE id = " + id + " AND huella IS NULL;") == 1, "aviso: " + estado.Text);
        using (System.Drawing.Bitmap bmp = new System.Drawing.Bitmap(form.Width, form.Height))
        {
            form.DrawToBitmap(bmp, new System.Drawing.Rectangle(0, 0, form.Width, form.Height));
            bmp.Save(Path.Combine(_salida, "registrar-huella.png"), System.Drawing.Imaging.ImageFormat.Png);
        }

        // Plantilla sintética en lugar de la captura física: valida guardado, auditoría y caché. Serializar una real exige el
        // runtime nativo de DigitalPersona, que no está en el runner: queda para la validación con el lector.
        Func<Fmd, string> serializar = plantilla => "HUELLA_SINTETICA_NUEVA";
        typeof(FormHuella).GetProperty("SerializarPlantilla", Todo).SetValue(form, serializar, null);
        frmDBEnrollment captura = Campo<frmDBEnrollment>(form, "_captura");
        typeof(frmDBEnrollment).GetProperty("TemplateHuellaFinal").GetSetMethod(true).Invoke(captura, new object[] { BiometricCache.CrearFmdMock(new byte[] { 1, 2, 3 }) });
        long version = BiometricCache.Version;
        guardar.PerformClick();
        Bombear();
        long guardada = Escalar("SELECT COUNT_BIG(*) FROM dbo.Miembros WHERE id = " + id + " AND huella = N'HUELLA_SINTETICA_NUEVA';");
        long auditada = Escalar("SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'SOCIO_REGISTRAR_HUELLA' AND entidadId = " + id + ";");
        Comprobar("Con la captura completa guarda, audita, invalida la caché biométrica y cierra",
            form.DialogResult == System.Windows.Forms.DialogResult.OK && guardada == 1 && auditada == 1 && BiometricCache.Version > version && BiometricCache.NecesitaRecarga,
            "resultado=" + form.DialogResult + ", guardada=" + guardada + ", auditada=" + auditada + ", aviso=" + estado.Text);
        if (!form.IsDisposed) form.Dispose();
    }

    // ---------- Utilidades ----------

    private static T Campo<T>(object objeto, string nombre) where T : class
    {
        T valor = objeto.GetType().GetField(nombre, Todo).GetValue(objeto) as T;
        if (valor == null) throw new Exception("No se encontró " + nombre + " en " + objeto.GetType().Name);
        return valor;
    }

    private static string Nombre(object fila) { return ((DataRowView)fila).Row["nombre"].ToString(); }

    private static DataRowView Fila(DataGrid tabla, string nombre) { return tabla.Items.Cast<DataRowView>().First(f => Nombre(f) == nombre); }

    private static T Ancestro<T>(DependencyObject nodo) where T : DependencyObject
    {
        while (nodo != null && !(nodo is T)) nodo = VisualTreeHelper.GetParent(nodo);
        return nodo as T;
    }

    private static void Pulsar(Button boton) { boton.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent, boton)); }

    private static void Tecla(Visual raiz, UIElement destino, Key tecla)
    {
        destino.RaiseEvent(new KeyEventArgs(Keyboard.PrimaryDevice, PresentationSource.FromVisual(raiz), Environment.TickCount, tecla) { RoutedEvent = Keyboard.PreviewKeyDownEvent });
    }

    private static void Bombear()
    {
        for (int i = 0; i < 3; i++)
        {
            Dispatcher.CurrentDispatcher.Invoke(new Action(() => { }), DispatcherPriority.ApplicationIdle);
            Thread.Sleep(60);
        }
    }

    private static void Capturar(Window ventana, string nombre)
    {
        CapturarElemento((FrameworkElement)ventana.Content, nombre);
    }

    private static void CapturarElemento(FrameworkElement elemento, string nombre)
    {
        const double escala = 1.5;
        RenderTargetBitmap bmp = new RenderTargetBitmap((int)Math.Ceiling(elemento.ActualWidth * escala), (int)Math.Ceiling(elemento.ActualHeight * escala), 96 * escala, 96 * escala, PixelFormats.Pbgra32);
        bmp.Render(elemento);
        PngBitmapEncoder png = new PngBitmapEncoder();
        png.Frames.Add(BitmapFrame.Create(bmp));
        using (FileStream archivo = File.Create(Path.Combine(_salida, nombre + ".png"))) png.Save(archivo);
    }

    private static void Comprobar(string nombre, bool ok, string detalle)
    {
        Resultados.Add((ok ? "PASS" : "FAIL") + "\t" + nombre + "\t" + detalle.Replace("\r", "").Replace("\n", " "));
        // Rastro para saber en qué punto quedó si el proceso se bloquea.
        Anotar(nombre);
    }

    private static void Anotar(string texto)
    {
        lock (Dialogos) File.AppendAllText(Path.Combine(_salida, "avance.txt"), texto + Environment.NewLine, Encoding.UTF8);
    }

    private static string N(double v) { return v.ToString("0.#", CultureInfo.InvariantCulture); }

    private static long Escalar(string sql)
    {
        using (SqlConnection conn = new SqlConnection(_cs))
        using (SqlCommand cmd = new SqlCommand(sql, conn))
        {
            conn.Open();
            return Convert.ToInt64(cmd.ExecuteScalar(), CultureInfo.InvariantCulture);
        }
    }

    // Un MessageBox bloquearía la prueba para siempre: se anota su texto y se responde No (o Aceptar si no hay No).
    private static void VigilarDialogos()
    {
        while (true)
        {
            EnumWindows((h, p) =>
            {
                uint pid;
                GetWindowThreadProcessId(h, out pid);
                StringBuilder clase = new StringBuilder(64);
                GetClassName(h, clase, 64);
                if (pid != GetCurrentProcessId() || clase.ToString() != "#32770" || !IsWindowVisible(h)) return true;
                StringBuilder titulo = new StringBuilder(256);
                GetWindowText(h, titulo, 256);
                StringBuilder texto = new StringBuilder(1024);
                IntPtr hijo = IntPtr.Zero;
                while ((hijo = FindWindowEx(h, hijo, "Static", null)) != IntPtr.Zero)
                {
                    StringBuilder parte = new StringBuilder(1024);
                    GetWindowText(hijo, parte, 1024);
                    texto.Append(parte);
                }
                lock (Dialogos) Dialogos.Add(titulo + ": " + texto);
                Anotar("Diálogo: " + titulo + ": " + texto);
                PostMessage(h, 0x0111, GetDlgItem(h, 7) != IntPtr.Zero ? (IntPtr)7 : (GetDlgItem(h, 1) != IntPtr.Zero ? (IntPtr)1 : (IntPtr)2), IntPtr.Zero);
                Thread.Sleep(300);
                return true;
            }, IntPtr.Zero);
            Thread.Sleep(100);
        }
    }

    // Una ventana WPF modal (p. ej. el inicio de sesión) también bloquearía la prueba: se anota su título y su texto y se cierra.
    private static void CerrarVentanasModales()
    {
        foreach (Window abierta in Application.Current.Windows.Cast<Window>().ToList())
        {
            if (abierta is MainWindow || !abierta.IsVisible) continue;
            string texto = abierta.GetType().Name + " «" + abierta.Title + "»: " + string.Join(" · ", Textos(abierta).Where(t => !string.IsNullOrWhiteSpace(t)));
            lock (Dialogos) Dialogos.Add(texto);
            Anotar("Ventana modal: " + texto);
            abierta.Close();
        }
    }

    private static IEnumerable<string> Textos(DependencyObject nodo)
    {
        TextBlock bloque = nodo as TextBlock;
        if (bloque != null) yield return bloque.Text;
        for (int i = 0; i < VisualTreeHelper.GetChildrenCount(nodo); i++)
        {
            foreach (string texto in Textos(VisualTreeHelper.GetChild(nodo, i))) yield return texto;
        }
    }

    // Si la prueba no acaba, deja la pantalla y la pila del hilo de interfaz antes de que el script mate el proceso.
    private static void ReportarBloqueo(Thread interfaz)
    {
        Thread.Sleep(120000);
        try
        {
            System.Drawing.Rectangle pantalla = System.Windows.Forms.SystemInformation.VirtualScreen;
            using (System.Drawing.Bitmap bmp = new System.Drawing.Bitmap(pantalla.Width, pantalla.Height))
            {
                using (System.Drawing.Graphics g = System.Drawing.Graphics.FromImage(bmp)) g.CopyFromScreen(pantalla.Location, System.Drawing.Point.Empty, pantalla.Size);
                bmp.Save(Path.Combine(_salida, "bloqueo.png"), System.Drawing.Imaging.ImageFormat.Png);
            }
        }
        catch (Exception ex) { Anotar("Sin captura de pantalla: " + ex.Message); }
#pragma warning disable 618
        interfaz.Suspend();
        string pila;
        try { pila = new System.Diagnostics.StackTrace(interfaz, false).ToString(); }
        finally { interfaz.Resume(); }
#pragma warning restore 618
        Anotar("Bloqueo a los 120 s. Pila del hilo de interfaz:" + Environment.NewLine + pila);
    }

    private delegate bool EnumProc(IntPtr h, IntPtr p);
    [DllImport("user32.dll")] private static extern bool EnumWindows(EnumProc proc, IntPtr p);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("kernel32.dll")] private static extern uint GetCurrentProcessId();
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassName(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern IntPtr FindWindowEx(IntPtr padre, IntPtr hijo, string clase, string titulo);
    [DllImport("user32.dll")] private static extern IntPtr GetDlgItem(IntPtr h, int id);
    [DllImport("user32.dll")] private static extern bool PostMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
}
'@

$dbName = "SistemaGimnasio_TestFicha_" + [System.Guid]::NewGuid().ToString("N").Substring(0, 8)
$tempDir = Join-Path ([System.IO.Path]::GetTempPath()) $dbName
$masterCs = "Data Source=$SqlServerInstance;Initial Catalog=master;Integrated Security=True;Connect Timeout=30"
$testCs = "Data Source=$SqlServerInstance;Initial Catalog=$dbName;Integrated Security=True;Connect Timeout=30"
try {
    # Copia de los binarios: el arnés necesita las DLL a su lado y no debe ensuciar bin\Release (se empaqueta).
    Copy-Item -LiteralPath $binDir -Destination $tempDir -Recurse
    foreach ($dll in Get-ChildItem -LiteralPath (Join-Path $RepoRoot "libs") -Filter "DP*.dll") {
        Copy-Item -LiteralPath $dll.FullName -Destination $tempDir -Force
    }
    $harnessPath = Join-Path $tempDir "PruebaFicha.cs"
    $harnessExe = Join-Path $tempDir "PruebaFicha.exe"
    [System.IO.File]::WriteAllText($harnessPath, $harnessCode, (New-Object System.Text.UTF8Encoding($true)))

    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml
    $wpfRefs = @([System.Windows.Window], [System.Windows.UIElement], [System.Windows.DependencyObject], [System.Xaml.XamlReader]) |
        ForEach-Object { "/r:$($_.Assembly.Location)" } | Select-Object -Unique
    $appRefs = @("Sistema_Gimnasio.exe", "BiometricApp.exe", "Gym_System.Core.dll", "DPUruNet.dll") | ForEach-Object { "/r:" + (Join-Path $tempDir $_) }
    $compileOut = & $cscExe /nologo /target:exe "/out:$harnessExe" /r:System.dll /r:System.Core.dll /r:System.Data.dll /r:System.Xml.dll /r:System.Drawing.dll /r:System.Windows.Forms.dll @wpfRefs @appRefs $harnessPath 2>&1
    if (-not (Test-Path -LiteralPath $harnessExe)) { throw "No compiló el arnés: $($compileOut -join '; ')" }

    Invoke-LotesSql $masterCs "CREATE DATABASE [$dbName];"
    $esquema = Get-Content -LiteralPath (Join-Path $RepoRoot "database\SistemaGimnasio.sql") -Raw -Encoding UTF8
    $esquema = [regex]::Replace($esquema, '(?im)^\s*USE\s+master\s*;.*$', '')
    $esquema = [regex]::Replace($esquema, '(?is)IF\s+DB_ID\s*\(\s*''SistemaGimnasio''\s*\)\s*IS\s*NULL\s*BEGIN\s*CREATE\s+DATABASE\s+SistemaGimnasio;\s*END', '')
    $esquema = [regex]::Replace($esquema, '(?im)^\s*USE\s+SistemaGimnasio\s*;', "USE [$dbName];")
    Invoke-LotesSql $testCs $esquema
    # Datos sintéticos: vence pronto con huella, activo sin huella, vencido, sin membresía y textos largos.
    Invoke-LotesSql $testCs @"
INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) VALUES (N'admin.ficha', N'Admin Ficha', N'admin', N'HASH_FICHA', N'SAL_FICHA');
DECLARE @p BIGINT, @hoy DATE = CAST(GETDATE() AS DATE);
INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES (N'Premium', 1, 600, N'Meses');
SET @p = SCOPE_IDENTITY();
INSERT INTO dbo.Miembros (nombre, telefono, direccion, edad, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia, huella) VALUES
(N'Sofía Ramírez', N'55 2233 9810', N'Av. Juárez 120, Centro', 29, N'Activo', '2025-03-12', DATEADD(DAY, -28, @hoy), DATEADD(DAY, 2, @hoy), @p, N'HUELLA_SINTETICA'),
(N'Nicolás Martínez', N'55 1234 5678', N'Morelos 77', 34, N'Activo', '2025-06-21', DATEADD(DAY, -10, @hoy), DATEADD(DAY, 20, @hoy), @p, NULL),
(N'Daniela Uribe', N'55 4455 6677', N'Hidalgo 5', 31, N'Inactivo', '2025-01-08', DATEADD(DAY, -45, @hoy), DATEADD(DAY, -15, @hoy), @p, N'HUELLA_SINTETICA'),
(N'Irene Valdés', NULL, NULL, NULL, N'Activo', '2026-01-02', NULL, NULL, NULL, NULL),
(N'Maximiliano Alejandro Fernández de la Garza y Montemayor', N'+52 55 1100 2299 x44', N'Privada de los Cedros Poniente 1450, Interior 12-B, Colonia Lomas de San Ángel Inn', 41, N'Activo', '2026-01-03', DATEADD(DAY, -5, @hoy), DATEADD(DAY, 25, @hoy), @p, NULL);
"@

    $configPath = Join-Path $tempDir "PruebaFicha.ui.config"
    $config = [xml](Get-Content -LiteralPath (Join-Path $tempDir "Sistema_Gimnasio.exe.config") -Raw -Encoding UTF8)
    $config.SelectSingleNode("//connectionStrings/add[@name='GymDbConnection']").SetAttribute("connectionString", $testCs)
    $config.Save($configPath)

    $resultPath = Join-Path $OutputDirectory "resultados.txt"
    Remove-Item -LiteralPath $resultPath -Force -ErrorAction SilentlyContinue
    Add-Content -LiteralPath $progressPath -Value "Arnés compilado y base creada" -Encoding UTF8
    $proc = Start-Process -FilePath $harnessExe -ArgumentList "`"$configPath`" `"$OutputDirectory`" `"$testCs`"" -PassThru -NoNewWindow
    if (-not $proc.WaitForExit(180000)) {
        $proc.Kill()
        Write-Host "--- Avance del arnés ---" -ForegroundColor Yellow
        Get-Content -LiteralPath $progressPath -Encoding UTF8 -ErrorAction SilentlyContinue | Select-Object -First 80 | Out-Host
        throw "El arnés no terminó en 180 s; ver el avance de arriba y el artefacto."
    }
    if (-not (Test-Path -LiteralPath $resultPath)) { throw "El arnés terminó sin resultados (código $($proc.ExitCode))." }
    foreach ($linea in Get-Content -LiteralPath $resultPath -Encoding UTF8) {
        $partes = $linea -split "`t", 3
        Assert-Check $partes[1] ($partes[0] -eq "PASS") $partes[2]
    }
    Assert-Check "Se ejecutaron todas las comprobaciones de la ficha" ($passedChecks + $failedChecks -ge 15) "$($passedChecks + $failedChecks) comprobaciones"
} catch {
    Assert-Check "Prueba de la ficha de Miembros" $false $_.Exception.Message
} finally {
    [System.Data.SqlClient.SqlConnection]::ClearAllPools()
    try {
        Invoke-LotesSql $masterCs "IF DB_ID(N'$dbName') IS NOT NULL BEGIN ALTER DATABASE [$dbName] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$dbName]; END;"
    } catch {
        Write-Host "[WARN] No se pudo eliminar la base temporal [$dbName]: $($_.Exception.Message)" -ForegroundColor Yellow
    }
    Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "Ficha de Miembros: $passedChecks pasaron, $failedChecks fallaron. Capturas en $OutputDirectory" -ForegroundColor Cyan
if ($failedChecks -gt 0) { exit 1 }
exit 0
