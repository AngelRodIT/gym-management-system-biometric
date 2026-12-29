[CmdletBinding()]
param(
    [string]$RepoRoot,
    [string]$SqlServerInstance = "",
    [string]$OutputDirectory = "",
    [switch]$RequireSql
)

# Prueba de la ficha superpuesta de Miembros (#56, #81) sobre la aplicación compilada en Release: abre MainWindow con el
# esquema real en una base aislada, comprueba el comportamiento de la ficha y guarda capturas de los tres temas. Al final recorre
# el resto de las vistas con datos ficticios y guarda sus capturas en la subcarpeta «vistas» (artefacto diseno-clasico-capturas).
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
    // El vigía responde No a toda pregunta, salvo mientras una prueba confirma a propósito.
    private static volatile bool _responderSi;
    private static volatile bool _vigilar = true;
    // Lo que ocurre en el hilo de interfaz con la siguiente pregunta abierta, antes de responderla.
    private static volatile Action _conPreguntaAbierta;
    // Lo mismo con cualquier cuadro de mensaje, sea o no una pregunta.
    private static volatile Action _conMensajeAbierto;
    private static Dispatcher _interfaz;
    private static uint _hiloInterfaz;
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
        _interfaz = Dispatcher.CurrentDispatcher;
        _hiloInterfaz = GetCurrentThreadId();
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
        foreach (string origen in new[] { "Temas/Clasico.xaml", "Temas/Estilos.xaml" })
        {
            app.Resources.MergedDictionaries.Add(new ResourceDictionary { Source = new Uri(origen, UriKind.Relative) });
        }
        ComponentDispatcher.EnterThreadModal += (s, e) => Dispatcher.CurrentDispatcher.BeginInvoke(new Action(CerrarVentanasModales), DispatcherPriority.Loaded);
        Anotar("Recursos cargados");
        NotificadorCambioMiembro.OnMiembroModificado = BiometricCache.Invalidar;
        BiometricCache.ValidadorCadenaConexion = ValidadorConexionSql.ExigirCifradoSiEsRed;

        IniciarSesion();

        // Huellas sintéticas: el texto guardado son los bytes de la plantilla y dos plantillas coinciden si son iguales. El SDK real
        // (serializar, leer y comparar) necesita el runtime nativo de DigitalPersona, que no está en el runner: se valida con el lector.
        BiometricCache.SeamDeserializador = xml => Plantilla(xml);
        BiometricCache.SeamComparador = (a, b) => new CompareResult(Constants.ResultCode.DP_SUCCESS, a.Bytes.SequenceEqual(b.Bytes) ? 0 : int.MaxValue);
        Anotar("Sesión abierta");
        MainWindow ventana = new MainWindow { WindowStartupLocation = WindowStartupLocation.Manual, Left = 0, Top = 0 };
        app.MainWindow = ventana;
        ventana.Show();
        Anotar("Ventana principal visible");
        typeof(MainWindow).GetMethod("AbrirMiembros", Todo).Invoke(ventana, new object[] { null, false, false });
        Bombear();
        Anotar("Miembros abierto");

        MiembrosView vista = (MiembrosView)Campo<ContentControl>(ventana, "MainContent").Content;
        DataGrid tabla = Campo<DataGrid>(vista, "membersDataGrid");
        Border ficha = Campo<Border>(vista, "fichaPanel");
        Button huella = Campo<Button>(vista, "btnHuellaFicha");
        ProbarFiltroInicial(vista, tabla);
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
        Capturar(ventana, "ficha-clasico");

        // Los tres temas: la ficha usa los pinceles activos, no colores propios.
        bool temas = App.TemaActual == App.TemaVisual.Clasico && ReferenceEquals(ficha.Background, app.Resources["SheetBg"]);
        foreach (App.TemaVisual tema in new[] { App.TemaVisual.Oscuro, App.TemaVisual.Claro, App.TemaVisual.Clasico })
        {
            App.AplicarTema(tema);
            Bombear();
            temas = temas && App.TemaActual == tema && ReferenceEquals(ficha.Background, app.Resources["SheetBg"]);
            if (tema != App.TemaVisual.Clasico) Capturar(ventana, "ficha-" + tema.ToString().ToLowerInvariant());
        }
        Comprobar("La ficha toma los colores del tema activo (clásico, oscuro y claro)", temas, "Background = SheetBg del tema en los tres");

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
        string focoMenu = Teclear(Key.Escape);
        Comprobar("Con el menú «…» abierto (historial y comprobantes), Esc en el elemento enfocado cierra solo el menú",
            menuAbierto && menu.Items.Contains(historial) && !menu.IsOpen && ficha.Visibility == Visibility.Visible,
            "abierto=" + menuAbierto + ", foco=" + focoMenu + ", tras Esc: menú abierto=" + menu.IsOpen + ", ficha=" + ficha.Visibility);

        // Teclado: Esc cierra y devuelve el foco a la fila; Enter la vuelve a abrir con el foco en sus acciones.
        pago.Focus();
        Teclear(Key.Escape);
        DependencyObject enfocado = FocusManager.GetFocusedElement(ventana) as DependencyObject;
        DataGridRow filaFoco = Ancestro<DataGridRow>(enfocado);
        Comprobar("Esc cierra la ficha y devuelve el foco a la fila del socio",
            ficha.Visibility == Visibility.Collapsed && tabla.SelectedItem == null && filaFoco != null && Nombre(filaFoco.Item) == "Nicolás Martínez",
            "ficha=" + ficha.Visibility + ", foco=" + (enfocado == null ? "ninguno" : enfocado.GetType().Name) + ", fila=" + (filaFoco == null ? "-" : Nombre(filaFoco.Item)));
        Teclear(Key.Enter);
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
            pregunto && System.Windows.Forms.Application.OpenForms.Count == 0 && Escalar("SELECT COUNT_BIG(*) FROM dbo.Miembros WHERE nombre = N'Sofía Ramírez' AND huella = N'HUELLA_SOFIA';") == 1,
            "diálogos: " + string.Join(" / ", Dialogos));

        ProbarFormHuella();
        ProbarAltaHuellaRepetida();
        ProbarConfirmacionObsoleta();
        ProbarHuellaConRelevo();
        ProbarOtroPuesto();
        ProbarGuardarDesdeFicha(vista, tabla, ficha, huella);

        RadioButton todos = Campo<RadioButton>(vista, "chipTodos");
        todos.IsChecked = true;
        todos.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent, todos));
        Bombear();

        // Tras guardar, la lista recargada mantiene abierta la ficha del mismo socio.
        tabla.SelectedItem = Fila(tabla, "Nicolás Martínez");
        typeof(MiembrosView).GetMethod("CargarMiembros", Todo).Invoke(vista, null);
        Bombear();
        Comprobar("Al recargar, la ficha sigue en el mismo socio y muestra la huella registrada",
            ficha.Visibility == Visibility.Visible && Nombre(ficha.DataContext) == "Nicolás Martínez" && Equals(huella.Content, "Reemplazar"), "botón=" + huella.Content);

        lock (Dialogos)
        {
            Comprobar("No apareció ningún otro diálogo ni ventana modal",
                Dialogos.Count == 3 && Dialogos[0].Contains("Reemplazar huella") && Dialogos[1].Contains("Registro confirmado") && Dialogos[2].Contains("Huella de Irene Valdés guardada"),
                "diálogos: " + string.Join(" / ", Dialogos));
        }

        ProbarQuitarHuellaInterrumpida(vista, tabla, ficha);
        ProbarQuitarHuella(vista, tabla, ficha, huella);
        RecorrerVistas(ventana);
        ProbarSalidaConSqlDetenido();
    }

    // «Sí» solo vale en la ficha y la sesión en que se preguntó; un error de SQL no quita nada (#11).
    private static void ProbarQuitarHuellaInterrumpida(MiembrosView vista, DataGrid tabla, Border ficha)
    {
        const string nombre = "Nicolás Martínez";
        Button quitar = Campo<Button>(vista, "btnQuitarHuellaFicha");
        Func<Action, string[]> pulsarSi = entretanto =>
        {
            tabla.SelectedItem = Fila(tabla, nombre);
            Bombear();
            int previos;
            lock (Dialogos) previos = Dialogos.Count;
            _conPreguntaAbierta = entretanto;
            _responderSi = true;
            try { Pulsar(quitar); }
            finally { _responderSi = false; }
            Bombear();
            bool ocurrio = _conPreguntaAbierta == null;
            _conPreguntaAbierta = null;
            lock (Dialogos)
            {
                string[] nuevos = Dialogos.Skip(previos).ToArray();
                Dialogos.RemoveRange(previos, nuevos.Length);
                return ocurrio ? nuevos : new[] { "no apareció la pregunta" };
            }
        };
        string huellas = Resto(string.Empty);
        long auditados = Escalar("SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'SOCIO_QUITAR_HUELLA';");
        Func<bool> intactas = () => Resto(string.Empty) == huellas && Escalar("SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'SOCIO_QUITAR_HUELLA';") == auditados;
        Func<string[], bool> rechazo = d => d.Length == 2 && d[0].Contains("¿Quitar la huella de " + nombre) && d[1].Contains("la sesión o la ficha cambió");
        Action cerrar = () => Pulsar(Campo<Button>(vista, "btnCerrarFicha"));

        string[] avisos = pulsarSi(cerrar);
        Comprobar("Si la ficha se cierra con la pregunta abierta, «Sí» no quita la huella", rechazo(avisos) && !ficha.IsVisible && intactas(), "diálogos: " + string.Join(" / ", avisos));

        avisos = pulsarSi(() => tabla.SelectedItem = Fila(tabla, "Sofía Ramírez"));
        Comprobar("Si la ficha cambia de socio con la pregunta abierta, «Sí» no quita la huella de ninguno",
            rechazo(avisos) && Nombre(ficha.DataContext) == "Sofía Ramírez" && intactas(), "diálogos: " + string.Join(" / ", avisos));

        avisos = pulsarSi(() => { cerrar(); tabla.SelectedItem = Fila(tabla, nombre); });
        Comprobar("Cerrar y volver a abrir la misma ficha también exige preguntar otra vez", rechazo(avisos) && Nombre(ficha.DataContext) == nombre && intactas(), "diálogos: " + string.Join(" / ", avisos));

        bool mismoOperador = false;
        avisos = pulsarSi(() =>
        {
            long antes = SesionOperador.Actual.Id;
            SesionOperador.Cerrar();
            Entrar("admin.ficha", _claveAdmin);
            mismoOperador = SesionOperador.Actual.Id == antes;
        });
        Comprobar("Si la sesión se cierra y entra el mismo operador con la pregunta abierta, «Sí» no quita la huella",
            rechazo(avisos) && mismoOperador && intactas(), "mismo operador=" + mismoOperador + ", diálogos: " + string.Join(" / ", avisos));

        Escalar("ALTER TABLE dbo.AuditoriaOperaciones WITH NOCHECK ADD CONSTRAINT CK_PruebaQuitar CHECK (operacion <> N'SOCIO_QUITAR_HUELLA'); SELECT CAST(1 AS BIGINT);");
        try
        {
            // Segunda pulsación con la pregunta abierta: no abre otra. Después, SQL rechaza el retiro.
            avisos = pulsarSi(() => Pulsar(quitar));
        }
        finally
        {
            Escalar("ALTER TABLE dbo.AuditoriaOperaciones DROP CONSTRAINT CK_PruebaQuitar; SELECT CAST(1 AS BIGINT);");
        }
        Comprobar("Pulsar dos veces pregunta una sola vez, y un error de SQL se avisa, conserva la huella y deja repetir",
            avisos.Length == 2 && avisos[0].Contains("¿Quitar la huella de") && avisos[1].Contains("No se pudo confirmar si la huella se quitó") && intactas() && quitar.IsVisible && quitar.IsEnabled,
            "diálogos: " + string.Join(" / ", avisos));
    }

    // Quitar solo la huella (#11): desde la ficha, y desde otro puesto con la caché de este ya cargada.
    private static void ProbarQuitarHuella(MiembrosView vista, DataGrid tabla, Border ficha, Button huella)
    {
        const string nombre = "Nicolás Martínez";
        long id = Escalar("SELECT id FROM dbo.Miembros WHERE nombre = N'" + nombre + "';");
        Button quitar = Campo<Button>(vista, "btnQuitarHuellaFicha");
        TextBlock estado = Campo<TextBlock>(vista, "FichaHuella");
        int previos;
        lock (Dialogos) previos = Dialogos.Count;

        tabla.SelectedItem = Fila(tabla, "Irene Valdés");
        Bombear();
        tabla.SelectedItem = Fila(tabla, nombre);
        Bombear();
        TextBlock entero = new TextBlock { Text = estado.Text, FontSize = estado.FontSize, FontFamily = estado.FontFamily, FontWeight = estado.FontWeight };
        entero.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
        Comprobar("Con huella, la ficha ofrece «Quitar» con nombre accesible, sin recortar el estado ni el botón «Reemplazar»",
            quitar.IsVisible && System.Windows.Automation.AutomationProperties.GetName(quitar) == "Quitar huella" && huella.IsVisible && estado.Text == "Registrada" && estado.ActualWidth >= entero.DesiredSize.Width - 1,
            "estado " + N(estado.ActualWidth) + " de " + N(entero.DesiredSize.Width));

        Pulsar(quitar);
        Bombear();
        bool conservada = HuellaDe(nombre) == "HUELLA_NICOLAS";
        _responderSi = true;
        try { Pulsar(quitar); }
        finally { _responderSi = false; }
        Bombear();
        string[] avisos;
        lock (Dialogos) avisos = Dialogos.Skip(previos).ToArray();
        Comprobar("Quitar la huella pide confirmación (No la conserva) y deja al socio con su ficha abierta y sin huella",
            conservada && HuellaDe(nombre) == null && Escalar("SELECT COUNT_BIG(*) FROM dbo.Miembros WHERE id = " + id + ";") == 1
                && avisos.Length == 3 && avisos[0].Contains("¿Quitar la huella de " + nombre) && avisos[0].Contains("Se conservan el socio, sus pagos") && avisos[2].Contains("Se quitó la huella")
                && ficha.IsVisible && Nombre(ficha.DataContext) == nombre && !quitar.IsVisible && Equals(huella.Content, "Registrar") && Lectura("HUELLA_NICOLAS") == null
                && Escalar("SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'SOCIO_QUITAR_HUELLA' AND entidadId = " + id + ";") == 1,
            "conservada con No=" + conservada + ", huella=" + HuellaDe(nombre) + ", diálogos: " + string.Join(" / ", avisos));
        CapturarElemento(ficha, "ficha-huella-quitada");

        // Se registra otra y la quita «otro puesto»: sin el aviso local, aquí solo dbo.VersionHuellas puede descartar la copia en memoria.
        HuellaMiembro_conexion huellas = new HuellaMiembro_conexion();
        huellas.Guardar(id, "HUELLA_NICOLAS_2", null, Escalar("SELECT Version FROM dbo.VersionHuellas;"));
        bool antes = Lectura("HUELLA_NICOLAS_2") == id;
        long version = BiometricCache.Version;
        Action aviso = NotificadorCambioMiembro.OnMiembroModificado;
        NotificadorCambioMiembro.OnMiembroModificado = null;
        try { huellas.Quitar(id, huellas.ObtenerMarca(id)); }
        finally { NotificadorCambioMiembro.OnMiembroModificado = aviso; }
        bool cargada = BiometricCache.EstaCargada && BiometricCache.Version == version;
        long? retirada = Lectura("HUELLA_NICOLAS_2");
        Comprobar("Una huella quitada en otro puesto deja de admitirse en la siguiente lectura, aunque este la tuviera en memoria",
            antes && cargada && retirada == null, "antes=" + antes + ", caché cargada=" + cargada + ", retirada=" + retirada);

        // Las vistas que siguen esperan los datos y los diálogos de antes.
        huellas.Guardar(id, "HUELLA_NICOLAS", null, Escalar("SELECT Version FROM dbo.VersionHuellas;"));
        typeof(MiembrosView).GetMethod("CargarMiembros", Todo).Invoke(vista, null);
        Bombear();
        lock (Dialogos) Dialogos.RemoveRange(previos, Dialogos.Count - previos);
    }

    // Miembros abre en «Activos»; quien busca a un vencido debe enterarse de que existe.
    private static void ProbarFiltroInicial(MiembrosView vista, DataGrid tabla)
    {
        Button fuera = Campo<Button>(vista, "btnFueraFiltro");
        List<string> alAbrir = tabla.Items.Cast<DataRowView>().Select(f => (string)f["nombre"]).ToList();
        Comprobar("Miembros abre en «Activos», sin vencidos ni socios sin membresía", Campo<RadioButton>(vista, "chipActivos").IsChecked == true && alAbrir.Contains("Sofía Ramírez")
            && !alAbrir.Contains("Daniela Uribe") && !alAbrir.Contains("Irene Valdés") && fuera.Visibility == Visibility.Collapsed, string.Join(", ", alAbrir));

        Campo<TextBox>(vista, "txtSearch").Text = "Daniela";
        Bombear();
        bool avisa = tabla.Items.Count == 0 && fuera.Visibility == Visibility.Visible;
        string texto = Convert.ToString(fuera.Content);
        fuera.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent, fuera));
        Bombear();
        Comprobar("Buscar a un vencido desde «Activos» avisa y lo muestra con un clic", avisa && tabla.Items.Count == 1 && fuera.Visibility == Visibility.Collapsed
            && Campo<RadioButton>(vista, "chipTodos").IsChecked == true, texto);
        Campo<TextBox>(vista, "txtSearch").Text = "";
        Bombear();
    }

    // Con la base al día no hay aviso; si falta lo que crea la 011, la ventana principal lo dice sin impedir nada (#92).
    private static void ProbarAvisoMigraciones(MainWindow ventana)
    {
        Border aviso = Campo<Border>(ventana, "avisoMigraciones");
        bool alDia = !aviso.IsVisible && Campo<TextBlock>(ventana, "txtMigracionesDetalle").Text == string.Empty;
        Escalar("EXEC sys.sp_rename N'dbo.VersionHuellas', N'VersionHuellasApartada'; SELECT CAST(1 AS BIGINT);");
        try
        {
            typeof(MainWindow).GetMethod("ActualizarAvisoMigraciones", Todo).Invoke(ventana, null);
            Esperar(() => aviso.IsVisible);
        }
        finally
        {
            Escalar("EXEC sys.sp_rename N'dbo.VersionHuellasApartada', N'VersionHuellas'; SELECT CAST(1 AS BIGINT);");
        }

        string titulo = Campo<TextBlock>(ventana, "txtMigracionesTitulo").Text;
        string detalle = Campo<TextBlock>(ventana, "txtMigracionesDetalle").Text;
        bool visible = aviso.IsVisible;
        CapturarVentana(ventana, "20-aviso-migraciones");
        Pulsar(Campo<Button>(ventana, "ocultarMigracionesButton"));
        Bombear();
        Comprobar("La ventana principal avisa de la migración que falta y de lo que deja de funcionar, y el aviso se puede ocultar",
            alDia && visible && titulo.Contains("011") && detalle.Contains("no se pueden registrar ni reemplazar huellas") && !aviso.IsVisible, "al día sin aviso=" + alDia + " / " + titulo);
    }

    private static void RecorrerConfiguracion(MainWindow ventana, ContentControl contenido)
    {
        using (SqlConnection conn = new SqlConnection(_cs))
        using (SqlCommand cmd = new SqlCommand("INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro, fechaInicio, fechaFin) VALUES (N'Vencida Antigua', N'Inactivo', '20200101', '20200101', '20200201'), (N'Vencido Conservado', N'Inactivo', '20200101', '20200101', '20200301');", conn))
        {
            conn.Open();
            cmd.ExecuteNonQuery();
        }

        typeof(MainWindow).GetMethod("ActualizarAvisoLimpieza", Todo).Invoke(ventana, null);
        TextBlock menu = Campo<TextBlock>(ventana, "txtConfiguracion");
        Esperar(() => menu.Text != "Configuración");
        Navegar(ventana, "configuracionButton_Click");
        ConfiguracionView vista = (ConfiguracionView)contenido.Content;
        CapturarVentana(ventana, "18-configuracion");
        Comprobar("Configuración avisa en el menú de los socios por revisar y reúne limpieza, exportación, usuarios y auditoría", menu.Text == "Configuración (2)" && Campo<ComboBox>(vista, "cmbMeses").Text == "12 meses"
            && Campo<TextBlock>(vista, "txtPropuestos").Text.StartsWith("2 socios", StringComparison.Ordinal) && Campo<Button>(vista, "auditoriaButton").IsVisible && Campo<Button>(vista, "usuariosButton").IsVisible && typeof(MainWindow).GetField("usuariosButton", Todo) == null && typeof(MainWindow).GetField("bloquearAccesoButton", Todo) == null, menu.Text + " / " + Campo<TextBlock>(vista, "txtPropuestos").Text);

        // Como al renovar en este puesto: cambia el socio y Core lo notifica.
        const string vence = "UPDATE dbo.Miembros SET fechaFin = {0} WHERE nombre = N'Vencido Conservado'; SELECT CAST(1 AS BIGINT);";
        Escalar(string.Format(vence, "DATEADD(MONTH, 1, GETDATE())"));
        NotificadorCambioMiembro.Notificar();
        Esperar(() => menu.Text == "Configuración (1)");
        string trasRenovar = menu.Text;
        Escalar(string.Format(vence, "'20200301'"));
        NotificadorCambioMiembro.Notificar();
        Esperar(() => menu.Text == "Configuración (2)");
        Comprobar("El aviso del menú se actualiza cuando un socio propuesto renueva en este puesto", trasRenovar == "Configuración (1)" && menu.Text == "Configuración (2)", trasRenovar + " / " + menu.Text);

        LimpiezaWindow limpieza = new LimpiezaWindow { WindowStartupLocation = WindowStartupLocation.CenterScreen };
        limpieza.Show();
        Bombear();
        DataGrid lista = Campo<DataGrid>(limpieza, "dgSocios");
        object conservado = lista.Items.Cast<object>().Single(f => (string)f.GetType().GetProperty("Nombre").GetValue(f, null) == "Vencido Conservado");
        conservado.GetType().GetProperty("Elegido").SetValue(conservado, false, null);
        Bombear();
        CapturarVentana(limpieza, "19-limpieza");
        Button borrar = Campo<Button>(limpieza, "btnBorrar");
        string boton = Convert.ToString(borrar.Content);
        typeof(LimpiezaWindow).GetProperty("Confirmar", Todo).SetValue(limpieza, (Func<int, bool>)(n => false), null);
        borrar.Dispatcher.Invoke(new Action(() => borrar.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent, borrar))));
        Bombear();
        long trasNegar = Escalar("SELECT COUNT_BIG(*) FROM dbo.Miembros WHERE nombre LIKE N'Vencid% %';");
        typeof(LimpiezaWindow).GetProperty("Confirmar", Todo).SetValue(limpieza, (Func<int, bool>)(n => n == 1), null);
        borrar.Dispatcher.Invoke(new Action(() => borrar.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent, borrar))));
        Esperar(() => Campo<TextBlock>(limpieza, "txtEstado").Text.Contains("Respaldo:"));
        string estado = Campo<TextBlock>(limpieza, "txtEstado").Text;
        Comprobar("La limpieza no borra sin confirmar, y al confirmar borra solo a quien sigue marcado", boton == "Borrar a 1 socio" && trasNegar == 2 && estado.StartsWith("Se borró a 1 socio.", StringComparison.Ordinal)
            && Escalar("SELECT COUNT_BIG(*) FROM dbo.Miembros WHERE nombre = N'Vencida Antigua';") == 0 && Escalar("SELECT COUNT_BIG(*) FROM dbo.Miembros WHERE nombre = N'Vencido Conservado';") == 1, boton + " / " + estado);
        limpieza.Close();
    }

    // ---------- Recorrido de vistas (diseño clásico) ----------

    private static void RecorrerVistas(MainWindow ventana)
    {
        Directory.CreateDirectory(Path.Combine(_salida, "vistas"));
        SembrarDatosDeMuestra();
        ContentControl contenido = Campo<ContentControl>(ventana, "MainContent");

        Navegar(ventana, "InicioButton_Click");
        InicioView inicio = (InicioView)contenido.Content;
        Esperar(() => InicioCargado(inicio));
        Thread.Sleep(500);
        Bombear();
        CapturarVentana(ventana, "01-inicio");
        ScrollViewer menuLateral = Ancestro<ScrollViewer>(Campo<Button>(ventana, "accesoButton"));
        double pieMenu = Campo<Button>(ventana, "accesoButton").TransformToAncestor(ventana).Transform(new Point(0, Campo<Button>(ventana, "accesoButton").ActualHeight)).Y;
        Button ultimoBoton = Campo<Button>(ventana, "configuracionButton");
        double margenMenu = ventana.ActualHeight - ultimoBoton.TransformToAncestor(ventana).Transform(new Point(0, ultimoBoton.ActualHeight)).Y;
        Comprobar("Inicio muestra los cinco importes, los pagos recientes y los próximos vencimientos; el menú lateral cabe entero, con margen abajo",
            new[] { "txtTotalPagado", "txtTotalPagadoDias", "txtTotalPagadoSemana", "txtTotalPagadoMes", "txtTotalEsperado" }.All(n => Campo<TextBlock>(inicio, n).Text.StartsWith("$", StringComparison.Ordinal))
                && Campo<ItemsControl>(inicio, "icPagosRecientes").Items.Count > 0 && Campo<ItemsControl>(inicio, "icPorVencer").Items.Count > 0 && menuLateral.ScrollableHeight == 0 && Dentro(ultimoBoton, ventana) && margenMenu >= 12 && margenMenu <= 40
                && ultimoBoton.TransformToAncestor(ventana).Transform(new Point(0, 0)).Y >= pieMenu,
            "recientes=" + Campo<ItemsControl>(inicio, "icPagosRecientes").Items.Count + ", por vencer=" + Campo<ItemsControl>(inicio, "icPorVencer").Items.Count + ", margen bajo «Configuración»=" + N(margenMenu));
        ProbarTecladoEInicio(ventana, contenido, inicio, menuLateral);
        ProbarCargaDeInicio(ventana, contenido);
        ProbarRespuestasTardias(ventana, contenido);
        ProbarFallosDeInicio(ventana, contenido);
        ProbarRecorridoConTeclado(ventana, contenido);
        ProbarLegibilidad(ventana, contenido);

        Navegar(ventana, "miembrosButton_Click");
        DataGrid miembros = Campo<DataGrid>(contenido.Content, "membersDataGrid");
        CapturarVentana(ventana, "02-miembros");
        miembros.SelectedItem = Fila(miembros, "Sofía Ramírez");
        Bombear();
        CapturarVentana(ventana, "03-miembros-ficha");
        string[] alEliminar = ConfirmarConRelevo(contenido.Content, "trashButton_Click", Fila(miembros, "Sofía Ramírez"));
        Comprobar("Si entra otro operador con la pregunta de eliminar abierta, «Sí» no elimina al socio y se avisa (#122)",
            alEliminar.Length == 2 && alEliminar[1].Contains("No se eliminó al socio: la sesión cambió") && Escalar("SELECT COUNT_BIG(*) FROM dbo.Miembros WHERE nombre = N'Sofía Ramírez';") == 1
                && Escalar("SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'SOCIO_ELIMINAR';") == 0, "diálogos: " + string.Join(" / ", alEliminar));

        Navegar(ventana, "pagosButton_Click");
        PagosView pagos = (PagosView)contenido.Content;
        CapturarVentana(ventana, "04-pagos");
        DataGrid desglose = Campo<DataGrid>(pagos, "Desglose");
        DataGrid lista = Campo<DataGrid>(pagos, "ListaPagos");
        int todosLosPagos = lista.Items.Count;
        desglose.SelectedItem = desglose.Items.Cast<object>().First(d => Equals(d.GetType().GetProperty("Nombre").GetValue(d, null), "Premium"));
        Pulsar(Campo<Button>(pagos, "VerPagos"));
        Bombear();
        int soloPremium = lista.Items.Count;
        CapturarVentana(ventana, "05-pagos-lista-filtrada");
        bool filtrada = lista.IsVisible && !desglose.IsVisible && soloPremium > 0 && soloPremium < todosLosPagos
            && lista.Items.Cast<object>().All(f => Equals(f.GetType().GetProperty("NombreMembresia").GetValue(f, null), "Premium"));
        Pulsar(Campo<Button>(pagos, "QuitarFiltroPlan"));
        Bombear();
        bool completa = lista.Items.Count == todosLosPagos;
        Pulsar(Campo<Button>(pagos, "VerDesglose"));
        Bombear();
        Comprobar("Pagos: «Ver pagos» lista los del plan seleccionado, «Ver todos» quita el filtro y «Ver desglose» vuelve",
            filtrada && completa && desglose.IsVisible && !lista.IsVisible, "todos=" + todosLosPagos + ", Premium=" + soloPremium);

        Navegar(ventana, "membresiasButton_Click");
        DataGrid planes = Campo<DataGrid>(contenido.Content, "membershipsDataGrid");
        CapturarVentana(ventana, "06-membresias");
        DataRowView premium = planes.Items.Cast<DataRowView>().First(f => (string)f["Nombre"] == "Premium");
        Comprobar("Membresías muestra los planes en tabla con sus socios y su importe esperado",
            planes.Items.Count == 5 && (string)premium["SociosTexto"] != "—" && ((string)premium["EsperadoTexto"]).StartsWith("$", StringComparison.Ordinal),
            "planes=" + planes.Items.Count + ", Premium: socios=" + premium["SociosTexto"] + ", esperado=" + premium["EsperadoTexto"]);

        string[] alRetirar = ConfirmarConRelevo(contenido.Content, "retireButton_Click", planes.Items.Cast<DataRowView>().First(f => (string)f["Nombre"] == "Semanal"));
        Comprobar("Si entra otro operador con la pregunta de retirar un plan abierta, «Sí» no lo retira y se avisa (#122)",
            alRetirar.Length == 2 && alRetirar[1].Contains("No se retiró el plan: la sesión cambió") && Escalar("SELECT COUNT_BIG(*) FROM dbo.Membresias WHERE nombre = N'Semanal' AND activa = 1;") == 1
                && Escalar("SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'PLAN_RETIRAR';") == 0, "diálogos: " + string.Join(" / ", alRetirar));

        Navegar(ventana, "visitasButton_Click");
        VisitasView visitas = (VisitasView)contenido.Content;
        Button rapido = Descendientes<Button>(visitas).First(b => Equals(b.Tag, "80.00"));
        Pulsar(rapido);
        CapturarVentana(ventana, "07-visitas");
        Comprobar("Visitas conserva el precio rápido y los totales de hoy y del mes",
            Campo<TextBox>(visitas, "txtPrecio").Text == "80.00" && Campo<TextBlock>(visitas, "txtTotalHoy").Text == "$160.00",
            "precio=" + Campo<TextBox>(visitas, "txtPrecio").Text + ", hoy=" + Campo<TextBlock>(visitas, "txtTotalHoy").Text + ", mes=" + Campo<TextBlock>(visitas, "txtTotalMes").Text);

        RecorrerVentas(ventana, contenido);

        ToggleButton hamburguesa = Campo<ToggleButton>(ventana, "hamburguerMenu");
        hamburguesa.IsChecked = false;
        Bombear();
        CapturarVentana(ventana, "08-menu-compacto");
        hamburguesa.IsChecked = true;

        RecorrerConfiguracion(ventana, contenido);
        RecorrerAcceso();
        ProbarRelevoEnAcceso();
        ProbarBloqueoConMensajes();
        ProbarVentaIncierta(ventana, contenido);
        ProbarRelevoEnVentas(ventana, contenido);
        RecorrerCobro();

        ProbarAvisoMigraciones(ventana);

        Window[] otras = { new LoginWindow(), new UsuariosWindow(), new AuditoriaWindow() };
        string[] nombres = { "15-inicio-de-sesion", "16-usuarios", "17-auditoria" };
        for (int i = 0; i < otras.Length; i++)
        {
            otras[i].WindowStartupLocation = WindowStartupLocation.CenterScreen;
            otras[i].Show();
            Bombear();
            CapturarVentana(otras[i], nombres[i]);
            otras[i].Hide();
        }

        lock (Dialogos) Comprobar("Las vistas se abren sin avisos de error", Dialogos.Count == 3, "diálogos: " + string.Join(" / ", Dialogos.Skip(3)));
    }

    // El menú ya no tiene atajos de cobro, alta ni pase de día; se conservan Ctrl+K y «Registrar pago» de Inicio.
    private static void ProbarTecladoEInicio(MainWindow ventana, ContentControl contenido, InicioView inicio, ScrollViewer menuLateral)
    {
        string[] retirados = { "Registrar pago", "Nuevo miembro", "Pase de día" };
        bool sinBotones = !Descendientes<TextBlock>(menuLateral).Any(t => retirados.Contains(t.Text));
        Campo<Button>(ventana, "InicioButton").Focus();
        bool control = true, sinEfecto = true;
        foreach (Key tecla in new[] { Key.P, Key.N, Key.D })
        {
            control &= TeclearConControl(tecla);
            sinEfecto &= ReferenceEquals(contenido.Content, inicio);
        }
        Comprobar("El menú lateral no tiene los atajos retirados y Ctrl+P, Ctrl+N y Ctrl+D no cambian de vista",
            sinBotones && control && sinEfecto, "sin botones=" + sinBotones + ", Ctrl pulsado=" + control + ", sigue en Inicio=" + sinEfecto);

        TextBox busqueda = Campo<TextBox>(ventana, "txtBusquedaGlobal");
        control = TeclearConControl(Key.K);
        bool enfocada = busqueda.IsKeyboardFocused;
        busqueda.Text = "Sofía Ramírez";
        Teclear(Key.Enter);
        MiembrosView encontrados = contenido.Content as MiembrosView;
        int filas = encontrados == null ? -1 : Campo<DataGrid>(encontrados, "membersDataGrid").Items.Count;
        busqueda.Clear();
        Comprobar("Ctrl+K enfoca la búsqueda global y Enter abre Miembros filtrado", control && enfocada && filas == 1,
            "Ctrl pulsado=" + control + ", enfocada=" + enfocada + ", socios=" + filas);

        Navegar(ventana, "InicioButton_Click");
        Pulsar(Descendientes<Button>((InicioView)contenido.Content).First(b => Equals(b.Content, "Registrar pago")));
        Bombear();
        MiembrosView cobro = contenido.Content as MiembrosView;
        bool lista = cobro != null && Campo<TextBox>(cobro, "txtSearch").IsKeyboardFocused;
        Comprobar("«Registrar pago» de Inicio abre Miembros con la búsqueda enfocada", lista, "vista=" + contenido.Content.GetType().Name + ", búsqueda enfocada=" + lista);

        // El foco se pide una sola vez: si la misma vista vuelve a cargarse, no se lo quita a quien lo tenga.
        contenido.Content = null;
        Bombear();
        busqueda.Focus();
        contenido.Content = cobro;
        Bombear();
        bool respeta = busqueda.IsKeyboardFocused;

        // Cambio de vista antes de que Miembros llegue a cargarse, sin atender la cola entre medias.
        MethodInfo abrir = typeof(MainWindow).GetMethod("AbrirMiembros", Todo);
        abrir.Invoke(ventana, new object[] { null, false, true });
        MiembrosView abandonada = (MiembrosView)contenido.Content;
        Navegar(ventana, "visitasButton_Click");
        bool sinRobo = contenido.Content is VisitasView && busqueda.IsKeyboardFocused && !Campo<TextBox>(abandonada, "txtSearch").IsKeyboardFocusWithin;

        // Visitas posteriores: por el menú no se mueve el foco; al pedir otro cobro, sí.
        Navegar(ventana, "miembrosButton_Click");
        bool menuNoMueve = contenido.Content is MiembrosView && busqueda.IsKeyboardFocused;
        abrir.Invoke(ventana, new object[] { null, false, true });
        Bombear();
        bool segunda = Campo<TextBox>(contenido.Content, "txtSearch").IsKeyboardFocused;
        Comprobar("Preparar el cobro no quita el foco al recargar la vista ni si ya se cambió a otra, y vuelve a enfocar en la siguiente visita",
            respeta && sinRobo && menuNoMueve && segunda,
            "al recargar=" + respeta + ", tras cambiar de vista=" + sinRobo + ", por el menú=" + menuNoMueve + ", segundo cobro=" + segunda);
    }

    // ---------- Inicio: carga lenta, lista vacía, cambio de día y fallos (#12, #17) ----------

    private static bool Visible(InicioView inicio, string nombre) { return Campo<FrameworkElement>(inicio, nombre).IsVisible; }

    private static bool InicioCargado(InicioView inicio)
    {
        return Campo<TextBlock>(inicio, "txtTotalEsperado").Text.StartsWith("$", StringComparison.Ordinal) && Campo<ItemsControl>(inicio, "icPorVencer").Items.Count > 0
            && !Visible(inicio, "txtCargandoIngresos") && !Visible(inicio, "avisoIngresos") && !Visible(inicio, "panelErrorPorVencer");
    }

    private static List<string> PorVencer(InicioView inicio)
    {
        return Campo<ItemsControl>(inicio, "icPorVencer").Items.Cast<object>().Select(s => (string)s.GetType().GetProperty("Nombre").GetValue(s, null)).ToList();
    }

    private static void ProbarCargaDeInicio(MainWindow ventana, ContentControl contenido)
    {
        // Otro puesto retiene una tabla que leen los importes y los vencimientos: las consultas de Inicio no terminan hasta soltarla.
        InicioView inicio;
        bool cargando, navega;
        using (SqlConnection otro = new SqlConnection(_cs))
        {
            otro.Open();
            using (SqlTransaction bloqueo = otro.BeginTransaction())
            {
                using (SqlCommand cmd = new SqlCommand("SELECT COUNT(*) FROM dbo.Membresias WITH (TABLOCKX, HOLDLOCK);", otro, bloqueo)) cmd.ExecuteScalar();
                System.Diagnostics.Stopwatch reloj = System.Diagnostics.Stopwatch.StartNew();
                Navegar(ventana, "InicioButton_Click");
                inicio = (InicioView)contenido.Content;
                cargando = Visible(inicio, "txtCargandoIngresos") && new[] { "txtSinRecientes", "txtSinPorVencer" }.All(n => Visible(inicio, n) && Campo<TextBlock>(inicio, n).Text == "Cargando…")
                    && !Visible(inicio, "avisoIngresos") && !Visible(inicio, "panelErrorPorVencer");
                CapturarVentana(ventana, "21-inicio-cargando");
                Navegar(ventana, "visitasButton_Click");
                navega = contenido.Content is VisitasView && reloj.ElapsedMilliseconds < 15000;
                Navegar(ventana, "InicioButton_Click");
                inicio = (InicioView)contenido.Content;
                bloqueo.Rollback();
            }
        }
        Esperar(() => InicioCargado(inicio));
        Comprobar("Con la base lenta, Inicio dice «Cargando…», deja cambiar de vista y se completa al responder", cargando && navega && InicioCargado(inicio),
            "cargando=" + cargando + ", navega=" + navega + ", completo=" + InicioCargado(inicio));

        // El refresco se pide a mano. El monitor se detiene para que el ratón del equipo no cuente como actividad del operador.
        Campo<DispatcherTimer>(inicio, "_refresco").Stop();
        MethodInfo refrescar = typeof(InicioView).GetMethod("RefrescarTablero", Todo);
        Sistema_Gimnasio.Seguridad.MonitorInactividad monitor = Campo<Sistema_Gimnasio.Seguridad.MonitorInactividad>(ventana, "_monitorInactividad");
        monitor.Detener();
        DateTime actividad = SesionOperador.UltimaActividadUtc;
        const string mover = "UPDATE dbo.Miembros SET fechaFin = DATEADD(DAY, {0}, fechaFin) WHERE fechaFin IS NOT NULL; SELECT CAST(1 AS BIGINT);";
        Escalar(string.Format(mover, 5000));
        refrescar.Invoke(inicio, null);
        Esperar(() => PorVencer(inicio).Count == 0);
        bool vacia = PorVencer(inicio).Count == 0 && Visible(inicio, "txtSinPorVencer") && Campo<TextBlock>(inicio, "txtSinPorVencer").Text.StartsWith("Nadie vence", StringComparison.Ordinal) && !Visible(inicio, "panelErrorPorVencer");
        Escalar(string.Format(mover, -5000));
        refrescar.Invoke(inicio, null);
        Esperar(() => PorVencer(inicio).Contains("Bruno Salgado"));
        Comprobar("El refresco automático sigue a la base y distingue la lista vacía", vacia && PorVencer(inicio).Contains("Bruno Salgado"), "vacía=" + vacia + ", al final: " + string.Join(", ", PorVencer(inicio)));
        Comprobar("Ninguna carga ni refresco de Inicio renueva la sesión del operador", SesionOperador.EstaAutenticado && SesionOperador.UltimaActividadUtc == actividad,
            actividad.ToString("HH:mm:ss.fff") + " -> " + SesionOperador.UltimaActividadUtc.ToString("HH:mm:ss.fff"));
        monitor.Iniciar();
    }

    // Retiene las respuestas de Inicio, ya leídas de la base, para entregarlas cuando y en el orden que decida cada caso.
    private sealed class Respuestas
    {
        private readonly Queue<Action> _cola = new Queue<Action>();

        public Respuestas(InicioView inicio)
        {
            Action<Action> retener = entrega => { lock (_cola) _cola.Enqueue(entrega); };
            typeof(InicioView).GetField("_entregar", Todo).SetValue(inicio, retener);
        }

        // Espera a que la consulta termine sin atender la cola de la interfaz; null si nadie había pedido nada.
        public Action Tomar()
        {
            System.Diagnostics.Stopwatch reloj = System.Diagnostics.Stopwatch.StartNew();
            while (reloj.ElapsedMilliseconds < 15000)
            {
                lock (_cola) if (_cola.Count > 0) return _cola.Dequeue();
                Thread.Sleep(10);
            }
            return null;
        }
    }

    // Respuestas que llegan cuando ya no corresponden: a otra más reciente, a otra sesión, a otro día o a una vista retirada (#12, #17).
    private static void ProbarRespuestasTardias(MainWindow ventana, ContentControl contenido)
    {
        Navegar(ventana, "InicioButton_Click");
        InicioView inicio = (InicioView)contenido.Content;
        Esperar(() => InicioCargado(inicio));
        Campo<DispatcherTimer>(inicio, "_refresco").Stop();

        DateTime dia = DateTime.Today, reloj = dia.AddHours(10);
        Func<DateTime> ahora = () => reloj;
        typeof(InicioView).GetField("_ahora", Todo).SetValue(inicio, ahora);
        Respuestas respuestas = new Respuestas(inicio);
        Func<string, Action> pedir = metodo =>
        {
            typeof(InicioView).GetMethod(metodo, Todo).Invoke(inicio, new object[] { reloj.Date, true });
            return respuestas.Tomar();
        };
        const string lista = "CargarPorVencer", importes = "CargarIngresos";
        Func<bool> conBruno = () => PorVencer(inicio).Contains("Bruno Salgado");
        Func<string> total = () => Campo<TextBlock>(inicio, "txtTotalPagado").Text;
        Action<int> moverBruno = dias => Escalar("UPDATE dbo.Miembros SET fechaFin = DATEADD(DAY, " + dias + ", fechaFin) WHERE nombre = N'Bruno Salgado'; SELECT CAST(1 AS BIGINT);");
        Action cobrar = () => Escalar("INSERT INTO dbo.Visitas (nombre, fecha, precio) VALUES (N'Visita tardía', GETDATE(), 1000); SELECT CAST(1 AS BIGINT);");
        Action descobrar = () => Escalar("DELETE FROM dbo.Visitas WHERE nombre = N'Visita tardía'; SELECT CAST(1 AS BIGINT);");

        // Orden invertido: la primera lectura ve a Bruno por vencer y sin su cobro; se entrega después de la segunda.
        string antes = total();
        Action listaVieja = pedir(lista), importesViejos = pedir(importes);
        moverBruno(5000);
        cobrar();
        Action listaNueva = pedir(lista), importesNuevos = pedir(importes);
        listaNueva();
        importesNuevos();
        string cobrado = total();
        bool nuevas = !conBruno() && cobrado != antes;
        listaVieja();
        importesViejos();
        Comprobar("Una respuesta anterior entregada la última no pisa la lista ni los importes más recientes", nuevas && !conBruno() && total() == cobrado,
            "nuevas=" + nuevas + ", Bruno reaparece=" + conBruno() + ", total " + antes + " -> " + cobrado + " -> " + total());

        // Cambio de sesión con las lecturas pendientes: una se entrega ya con otro operador; la otra, tras volver a entrar el mismo.
        moverBruno(-5000);
        descobrar();
        Action listaDeA = pedir(lista), importesDeA = pedir(importes);
        string claveB = CrearOperador("relevo.ficha", "Relevo Ficha");
        Entrar("relevo.ficha", claveB);
        listaDeA();
        bool listaAjena = conBruno();
        Entrar("admin.ficha", _claveAdmin);
        importesDeA();
        bool importesAjenos = total() != cobrado;
        Comprobar("Lo que pidió una sesión no se entrega en otra, ni con otro operador ni al volver a entrar el mismo", !listaAjena && !importesAjenos,
            "con otro operador=" + listaAjena + ", al volver=" + importesAjenos);
        // Carga suspendida antes de su consulta: con la sesión retenida, ningún hilo puede leerla hasta que ya entró otro operador.
        Type autorizacion = typeof(Autorizacion);
        Entrar("relevo.ficha", claveB);
        OperadorAutenticado relevo = SesionOperador.Actual;
        List<long> validados = new List<long>();
        Func<long, OperadorResumen> validador = id => { lock (validados) validados.Add(id); return new OperadorResumen(id, "relevo.ficha", "Relevo Ficha", RolOperador.Admin, true, false, DateTime.UtcNow); };
        List<string> ligadas = new List<string>();
        foreach (string metodo in new[] { lista, importes })
        {
            Entrar("admin.ficha", _claveAdmin);
            autorizacion.GetMethod("ConfigurarValidadorOperador", Todo).Invoke(null, new object[] { validador });
            try
            {
                lock (typeof(SesionOperador).GetField("_sync", Todo).GetValue(null))
                {
                    typeof(InicioView).GetMethod(metodo, Todo).Invoke(inicio, new object[] { reloj.Date, true });
                    typeof(SesionOperador).GetMethod("Iniciar", Todo).Invoke(null, new object[] { relevo, null, false });
                }
                respuestas.Tomar();
                lock (validados) if (validados.Count == 0 && SesionOperador.Actual.Usuario == "relevo.ficha") ligadas.Add(metodo);
            }
            finally
            {
                autorizacion.GetMethod("RestablecerValidadorPorDefecto", Todo).Invoke(null, null);
            }
        }
        Comprobar("Una carga suspendida que se ejecuta con otra sesión no consulta en nombre del nuevo operador", ligadas.Count == 2, "ligadas a quien las pidió: " + string.Join(", ", ligadas) + "; validaciones del nuevo: " + validados.Count);
        Entrar("admin.ficha", _claveAdmin);
        pedir(lista)();
        pedir(importes)();
        bool alDia = conBruno() && total() == antes;

        // Medianoche. En ambos casos Inicio muestra los datos de ayer, de las 23:59, con otra carga pendiente.
        CultureInfo mexico = CultureInfo.GetCultureInfo("es-MX");
        TextBlock fecha = Campo<TextBlock>(inicio, "FechaTablero"), importe = Campo<TextBlock>(inicio, "txtTotalPagadoDias");
        string importeHoy = importe.Text, hoy = dia.ToString("D", mexico), ayer = dia.AddDays(-1).ToString("D", mexico);
        foreach (bool conRefresco in new[] { true, false })
        {
            reloj = dia.AddMinutes(-1);
            pedir(lista)();
            pedir(importes)();
            bool enAyer = fecha.Text == ayer;
            Action listaDeAyer = pedir(lista), importesDeAyer = pedir(importes);
            reloj = dia;
            // Con refresco, el día nuevo se pide aunque la carga de ayer siga pendiente; sin él, al llegar la respuesta de ayer.
            if (conRefresco) typeof(InicioView).GetMethod("RefrescarTablero", Todo).Invoke(inicio, null);
            else { listaDeAyer(); importesDeAyer(); }
            Action primera = respuestas.Tomar(), segunda = primera == null ? null : respuestas.Tomar();
            bool pedido = primera != null && segunda != null;
            if (pedido) { primera(); segunda(); }
            if (conRefresco) { listaDeAyer(); importesDeAyer(); }
            Comprobar("Una carga de las 23:59 pendiente a medianoche no se publica y se pide el día nuevo " + (conRefresco ? "(refresco)" : "(al responder)"),
                alDia && enAyer && pedido && fecha.Text == hoy && importe.Text == importeHoy && conBruno(), "ayer=" + enAyer + ", pide hoy=" + pedido + ", cabecera=" + fecha.Text + ", importe=" + importe.Text);
        }

        // La respuesta tarda siete minutos: el aviso de un fallo posterior lleva la hora de los datos, no la de su llegada.
        reloj = dia.AddHours(10);
        Action listaLenta = pedir(lista), importesLentos = pedir(importes);
        reloj = reloj.AddMinutes(7);
        listaLenta();
        importesLentos();
        Escalar("EXEC sys.sp_rename N'dbo.Membresias', N'MembresiasApartada'; SELECT CAST(1 AS BIGINT);");
        try
        {
            pedir(lista)();
            pedir(importes)();
        }
        finally
        {
            Escalar("EXEC sys.sp_rename N'dbo.MembresiasApartada', N'Membresias'; SELECT CAST(1 AS BIGINT);");
        }
        string avisoLista = Campo<TextBlock>(inicio, "txtErrorPorVencer").Text, avisoImportes = Campo<TextBlock>(inicio, "txtAvisoIngresos").Text;
        Comprobar("El aviso de un fallo indica la hora de los datos que siguen a la vista", avisoLista.Contains("10:00") && avisoImportes.Contains("10:00"), avisoLista + " / " + avisoImportes);

        // Vista retirada con lecturas pendientes: no se le entrega nada y, si vuelve a mostrarse, las pide de nuevo.
        moverBruno(5000);
        Action listaRetirada = pedir(lista);
        Navegar(ventana, "visitasButton_Click");
        listaRetirada();
        bool intacta = conBruno();
        contenido.Content = inicio;
        Bombear();
        Action unaVez = respuestas.Tomar(), otraVez = unaVez == null ? null : respuestas.Tomar();
        if (otraVez != null) { unaVez(); otraVez(); }
        Comprobar("Una vista retirada no recibe lo que quedó pendiente y lo vuelve a pedir si se muestra otra vez", intacta && otraVez != null && !conBruno(),
            "intacta=" + intacta + ", vuelve a pedir=" + (otraVez != null) + ", al día=" + !conBruno());
        moverBruno(-5000);

        Navegar(ventana, "InicioButton_Click");
        Esperar(() => InicioCargado((InicioView)contenido.Content));
    }

    private static void ProbarFallosDeInicio(MainWindow ventana, ContentControl contenido)
    {
        InicioView inicio = (InicioView)contenido.Content, nueva;
        Func<InicioView, bool> avisa = v => Visible(v, "avisoIngresos") && Visible(v, "panelErrorPorVencer");
        string total = Campo<TextBlock>(inicio, "txtTotalPagado").Text;
        List<string> vencen = PorVencer(inicio);
        bool conserva, sinDatos;
        Escalar("EXEC sys.sp_rename N'dbo.Membresias', N'MembresiasApartada'; SELECT CAST(1 AS BIGINT);");
        try
        {
            inicio.CargarTablero(DateTime.Today);
            Esperar(() => avisa(inicio));
            conserva = avisa(inicio) && Campo<TextBlock>(inicio, "txtTotalPagado").Text == total && vencen.Count > 0 && PorVencer(inicio).SequenceEqual(vencen) && Campo<ItemsControl>(inicio, "icPagosRecientes").Items.Count > 0
                && Campo<TextBlock>(inicio, "txtAvisoIngresos").Text.Contains("Se muestran los del") && Campo<TextBlock>(inicio, "txtErrorPorVencer").Text.Contains("Lista del");
            CapturarVentana(ventana, "22-inicio-fallo-con-datos");

            Navegar(ventana, "InicioButton_Click");
            nueva = (InicioView)contenido.Content;
            Esperar(() => avisa(nueva));
            sinDatos = avisa(nueva) && Campo<TextBlock>(nueva, "txtTotalPagado").Text == "—" && Campo<TextBlock>(nueva, "txtSinRecientes").Text == "Sin datos." && !Visible(nueva, "txtSinPorVencer");
            CapturarVentana(ventana, "23-inicio-fallo-sin-datos");
        }
        finally
        {
            Escalar("EXEC sys.sp_rename N'dbo.MembresiasApartada', N'Membresias'; SELECT CAST(1 AS BIGINT);");
        }

        foreach (Button reintentar in Descendientes<Button>(nueva).Where(b => b.IsVisible && Equals(b.Content, "Reintentar")).ToList()) Pulsar(reintentar);
        Esperar(() => InicioCargado(nueva));
        Comprobar("Si falla la consulta, Inicio conserva lo que ya mostraba, no afirma que esté vacío y «Reintentar» lo recupera", conserva && sinDatos && InicioCargado(nueva),
            "conserva=" + conserva + ", sin datos previos=" + sinDatos + ", recupera=" + InicioCargado(nueva));
    }

    // De la búsqueda global a la acción del socio sin ratón; de paso, nombre accesible y foco visible en los botones a la vista (#12).
    private static void ProbarRecorridoConTeclado(MainWindow ventana, ContentControl contenido)
    {
        List<string> faltan = new List<string>();
        Action revisar = () => faltan.AddRange(Descendientes<ButtonBase>(ventana).Where(b => b.IsVisible && b.Focusable && (b is Button || b is ToggleButton))
            .Where(b => b.FocusVisualStyle == null || (System.Windows.Automation.AutomationProperties.GetName(b) + (b.Content as string)).Length == 0)
            .Select(b => (b.Name.Length > 0 ? b.Name : Convert.ToString(b.Content)) + (b.FocusVisualStyle == null ? " (foco)" : " (nombre)")));
        revisar();

        TextBox busqueda = Campo<TextBox>(ventana, "txtBusquedaGlobal");
        busqueda.Focus();
        busqueda.Text = "Sofía";
        Teclear(Key.Enter);
        MiembrosView vista = contenido.Content as MiembrosView;
        if (vista == null) throw new Exception("La búsqueda global no abrió Miembros.");
        bool enBusqueda = Campo<TextBox>(vista, "txtSearch").IsKeyboardFocused;
        Teclear(Key.Down);
        DataGridRow fila = Ancestro<DataGridRow>(Keyboard.FocusedElement as DependencyObject);
        string estado = Campo<TextBlock>(vista, "FichaStatus").Text;
        bool enFila = fila != null && Nombre(fila.Item) == "Sofía Ramírez" && Campo<Border>(vista, "fichaPanel").IsVisible && estado == "Vence pronto";
        Teclear(Key.Enter);
        Button pago = Campo<Button>(vista, "btnPagoFicha");
        bool enAccion = pago.IsKeyboardFocused;
        revisar();
        CapturarVentana(ventana, "24-teclado-accion-enfocada");
        System.Windows.Documents.AdornerLayer capa = System.Windows.Documents.AdornerLayer.GetAdornerLayer(pago);
        Comprobar("Con el teclado se busca a un socio, se ve su estado y se llega a «Registrar pago»", enBusqueda && enFila && enAccion,
            "búsqueda=" + enBusqueda + ", fila=" + enFila + " (" + estado + "), acción=" + enAccion + ", contorno dibujado=" + (capa != null && capa.GetAdorners(pago) != null));
        Comprobar("Los botones de Inicio, Miembros, la ficha y la barra tienen nombre accesible y foco visible", faltan.Count == 0, "faltan: " + string.Join(", ", faltan.Distinct()));
        busqueda.Clear();
    }

    // Un puesto de 1366×768 deja libres, sin la barra de tareas, 1366×720 a escala 100 % y 1093×566 a 125 %, donde la ventana conserva
    // sus 1080 de ancho. La pantalla del runner es menor: la transformación da al contenido ese espacio exacto dentro de una ventana que cabe.
    private static void ProbarLegibilidad(MainWindow ventana, ContentControl contenido)
    {
        FrameworkElement raiz = (FrameworkElement)ventana.Content;
        double ancho = ventana.Width, alto = ventana.Height;
        try
        {
            foreach (KeyValuePair<string, Size> puesto in new Dictionary<string, Size> { { "100", new Size(1366, 720) }, { "125", new Size(1080, 566) } })
            {
                double factor = 1000 / puesto.Value.Width;
                raiz.LayoutTransform = new ScaleTransform(factor, factor);
                ventana.Width = 1000;
                ventana.Height = puesto.Value.Height * factor;
                List<string> fuera = new List<string>();
                Action<string, FrameworkElement> cabe = (n, x) => { if (!Dentro(x, ventana) || (x is TextBlock && Recortado((TextBlock)x))) fuera.Add(n); };

                Navegar(ventana, "InicioButton_Click");
                InicioView inicio = (InicioView)contenido.Content;
                Esperar(() => InicioCargado(inicio));
                Thread.Sleep(500);
                Bombear();
                foreach (string n in new[] { "txtTotalPagado", "txtTotalPagadoDias", "txtTotalPagadoSemana", "txtTotalPagadoMes", "txtTotalEsperado" }) cabe(n, Contenedor<Border>(Campo<TextBlock>(inicio, n)));
                foreach (string n in new[] { "Registrar pago", "Ver pagos →", "Ver todos →" }) cabe(n, Descendientes<Button>(inicio).First(b => Equals(b.Content, n)));
                DependencyObject primero = Campo<ItemsControl>(inicio, "icPorVencer").ItemContainerGenerator.ContainerFromIndex(0);
                cabe("Cobrar", Descendientes<Button>(primero).First());
                object porVencer = Campo<ItemsControl>(inicio, "icPorVencer").Items[0];
                cabe("estado por vencer", Descendientes<TextBlock>(primero).First(x => x.Text == (string)porVencer.GetType().GetProperty("EstadoTexto").GetValue(porVencer, null)));
                foreach (string n in new[] { "InicioButton", "configuracionButton", "closeButton" }) cabe(n, Campo<Button>(ventana, n));
                CapturarVentana(ventana, "25-inicio-1366x768-escala-" + puesto.Key);

                Navegar(ventana, "miembrosButton_Click");
                MiembrosView vista = (MiembrosView)contenido.Content;
                DataGrid tabla = Campo<DataGrid>(vista, "membersDataGrid");
                foreach (string n in new[] { "txtSearch", "chipTodos", "chipActivos", "chipVencen", "chipInactivos", "chipSinHuella" }) cabe(n, Campo<FrameworkElement>(vista, n));
                foreach (string n in new[] { "Actualizar estados", "Agregar miembro" }) cabe(n, Descendientes<Button>(vista).First(b => System.Windows.Automation.AutomationProperties.GetName(b) == n));
                DataRowView datos = (DataRowView)tabla.Items[0];
                List<TextBlock> textos = Descendientes<TextBlock>(tabla.ItemContainerGenerator.ContainerFromIndex(0)).ToList();
                foreach (string columna in new[] { "id", "EstadoEtiqueta", "VigenciaTexto", "VigenciaRango" }) cabe(columna, textos.First(x => x.Text == Convert.ToString(datos[columna])));
                CapturarVentana(ventana, "26-miembros-1366x768-escala-" + puesto.Key);

                tabla.SelectedItem = Fila(tabla, "Sofía Ramírez");
                Bombear();
                foreach (string n in new[] { "FichaStatus", "btnPagoFicha", "btnEditarFicha", "btnMasFicha", "btnCerrarFicha" }) cabe(n, Campo<FrameworkElement>(vista, n));
                CapturarVentana(ventana, "27-ficha-1366x768-escala-" + puesto.Key);
                Comprobar("A 1366×768 con escala " + puesto.Key + " %, los estados y las acciones de Inicio, Miembros y la ficha se ven enteros", fuera.Count == 0, "recortados o fuera: " + string.Join(", ", fuera));
            }
        }
        finally
        {
            raiz.LayoutTransform = Transform.Identity;
            ventana.Width = ancho;
            ventana.Height = alto;
            Bombear();
        }
    }

    // Texto con puntos suspensivos: ocupa menos de lo que mide sin límite.
    private static bool Recortado(TextBlock texto)
    {
        TextBlock libre = new TextBlock { Text = texto.Text, FontFamily = texto.FontFamily, FontSize = texto.FontSize, FontWeight = texto.FontWeight, FontStyle = texto.FontStyle, FontStretch = texto.FontStretch };
        libre.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
        return libre.DesiredSize.Width > texto.ActualWidth + 1.5;
    }

    private static void RecorrerAcceso()
    {
        SistemaAcceso acceso = new SistemaAcceso { Width = 1080, Height = 780 };
        acceso.Show();
        Esperar(() => Campo<ItemsControl>(acceso, "icPorVencer").Items.Count > 0);
        CapturarVentana(acceso, "09-acceso");
        TextBlock indicador = Campo<TextBlock>(acceso, "txtEstadoLector");
        Esperar(() => indicador.ToolTip != null);
        Comprobar("Sin lector, el motivo completo se ve sobre el indicador de la cabecera y la tarjeta no rechaza a nadie",
            indicador.Text == "Lector no detectado" && Convert.ToString(indicador.ToolTip).Length > 0 && Campo<TextBlock>(acceso, "txtDecision").Text.StartsWith("Esperando", StringComparison.Ordinal),
            "indicador=" + indicador.Text + ", motivo=" + indicador.ToolTip + ", tarjeta=" + Campo<TextBlock>(acceso, "txtDecision").Text);
        ProbarLecturaConAltaAbierta(acceso);

        Leer(acceso, "Sofía Ramírez", "Pago reciente");
        CapturarVentana(acceso, "10-acceso-permitido");
        bool permitido = Campo<TextBlock>(acceso, "txtTituloLectura").Text == "Acceso permitido" && Dentro(Campo<Button>(acceso, "btnCobrarRenovacion"), acceso);

        Leer(acceso, "Daniela Uribe", "Vencido");
        Button cobrar = Campo<Button>(acceso, "btnCobrarYPasar");
        Button noPasa = Campo<Button>(acceso, "btnNoPasa");
        CapturarVentana(acceso, "11-acceso-rechazado");
        bool rechazo = Campo<TextBlock>(acceso, "txtTituloLectura").Text == "No puede pasar" && Dentro(Campo<TextBlock>(acceso, "txtDecision"), acceso) && Dentro(cobrar, acceso) && Dentro(noPasa, acceso);
        bool intento = Campo<ItemsControl>(acceso, "icIntentaron").Items.Count == 1 && Campo<ItemsControl>(acceso, "icEntradasHoy").Items.Count >= 2;
        string conteo = "intentaron=" + Campo<ItemsControl>(acceso, "icIntentaron").Items.Count + ", entradas y rechazos=" + Campo<ItemsControl>(acceso, "icEntradasHoy").Items.Count;
        Pulsar(noPasa);
        Bombear();
        bool espera = !cobrar.IsVisible && Campo<TextBlock>(acceso, "txtDecision").Text.StartsWith("Esperando", StringComparison.Ordinal);
        acceso.Close();
        Comprobar("Acceso: la lectura admitida ofrece renovar; la rechazada, «Cobrar y dejar pasar» y «No pasa» a la vista, y queda en «Por cobrar» y «Entradas de hoy»",
            permitido && rechazo && intento && espera, "permitido=" + permitido + ", rechazo=" + rechazo + ", espera=" + espera + ", " + conteo);

        SistemaAcceso modo = new SistemaAcceso(true) { WindowState = WindowState.Normal, WindowStartupLocation = WindowStartupLocation.Manual, Left = 0, Top = 0, Width = 1366, Height = 768 };
        modo.Show();
        Esperar(() => Campo<ItemsControl>(modo, "icPorVencer").Items.Count > 0);
        CapturarVentana(modo, "12-modo-acceso");
        Comprobar("La pantalla bloqueada muestra desplegados «Por cobrar» y «Entradas de hoy», y la salida al panel",
            Dentro(Campo<Border>(modo, "tarjetaEntradas"), modo) && Dentro(Campo<ItemsControl>(modo, "icIntentaron"), modo) && Dentro(Campo<Button>(modo, "btnSalirModoAcceso"), modo), "por vencer=" + Campo<ItemsControl>(modo, "icPorVencer").Items.Count);
        // Se oculta en vez de cerrarse.
        modo.Hide();
        RecorrerAccesoBajo();
    }

    // Una huella ya aceptada cuyo registro aún no se ha confirmado cuando se pulsa «Nuevo socio»: no debe dejar la entrada (#88).
    // La consulta se retiene al abrir la conexión, antes de la transacción, para que el alta se abra siempre en medio.
    private static void ProbarLecturaConAltaAbierta(SistemaAcceso acceso)
    {
        FingerprintManager lector = FingerprintManager.Instance;
        long previas = Escalar("SELECT COUNT_BIG(*) FROM dbo.Asistencias;");
        object servicio = Campo<object>(acceso, "_servicioAsistencia");
        FieldInfo campoRepositorio = servicio.GetType().GetField("_repositorio", Todo);
        FieldInfo alAbrir = campoRepositorio.GetValue(servicio).GetType().GetField("alAbrirConexion", Todo);
        object repositorio = campoRepositorio.GetValue(servicio), alAbrirPrevio = alAbrir.GetValue(repositorio);
        bool enCurso = false, reservado = false, reanudo = true;
        string aviso = "no se abrió el alta";
        using (ManualResetEventSlim consultando = new ManualResetEventSlim())
        using (ManualResetEventSlim continuar = new ManualResetEventSlim())
        {
            Action<SqlConnection> retener = c => { consultando.Set(); continuar.Wait(20000); };
            alAbrir.SetValue(repositorio, retener);
            DispatcherTimer conAlta = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(150) };
            conAlta.Tick += (s, e) =>
            {
                FormAgregar alta = System.Windows.Forms.Application.OpenForms.OfType<FormAgregar>().FirstOrDefault(f => f.Visible);
                if (alta == null) return;
                conAlta.Stop();
                reservado = lector.Reservado;
                continuar.Set();
                Esperar(() => Campo<TextBlock>(acceso, "txtMotivoDecision").Text.Length > 0);
                reanudo = lector.IniciarVerificacion() || lector.ModoActual != FingerprintManager.Modo.Ninguno;
                aviso = Campo<TextBlock>(acceso, "txtMotivoDecision").Text;
                alta.Close();
            };
            try
            {
                EnviarLectura(acceso, "Sofía Ramírez", "Pago reciente");
                Esperar(() => consultando.IsSet);
                enCurso = consultando.IsSet;
                conAlta.Start();
                Pulsar(Campo<Button>(acceso, "btnNuevoSocio"));
            }
            finally
            {
                conAlta.Stop();
                continuar.Set();
                alAbrir.SetValue(repositorio, alAbrirPrevio);
            }

            Bombear();
        }

        long nuevas = Escalar("SELECT COUNT_BIG(*) FROM dbo.Asistencias;") - previas;
        Comprobar("Si se pulsa «Nuevo socio» mientras se registra una huella, no queda la entrada y nada reanuda la verificación hasta cerrarlo",
            enCurso && reservado && !reanudo && nuevas == 0 && aviso.Contains("interrumpió") && !lector.Reservado,
            "en curso=" + enCurso + ", reservado=" + reservado + ", reanudó=" + reanudo + ", entradas nuevas=" + nuevas + ", sigue reservado=" + lector.Reservado + ", aviso=" + aviso);
    }

    // 1280×720 al 150 % deja 853×480: con el lector averiado, la recepción depende de estos formularios.
    private static void RecorrerAccesoBajo()
    {
        SistemaAcceso bajo = new SistemaAcceso(true) { WindowState = WindowState.Normal, WindowStartupLocation = WindowStartupLocation.Manual, Left = 0, Top = 0, Width = 853, Height = 480 };
        bajo.Show();
        Bombear();
        Button opciones = Campo<Button>(bajo, "btnMasOpciones");
        List<string> fuera = new[] { "btnPaseDia", "btnNuevoSocio", "btnMasOpciones", "btnSalirModoAcceso" }.Where(n => !Dentro(Campo<Button>(bajo, n), bajo)).ToList();
        Leer(bajo, "Daniela Uribe", "Vencido");
        CapturarVentana(bajo, "12-modo-acceso-480-rechazado");
        foreach (string n in new[] { "btnCobrarYPasar", "btnNoPasa", "txtDecision", "tarjetaLector" }) if (!Dentro(Campo<FrameworkElement>(bajo, n), bajo)) fuera.Add(n);
        Comprobar("Pantalla bloqueada con 480 de alto: cabecera, lector, decisión y acciones dentro del área visible", fuera.Count == 0 && bajo.ActualHeight <= 480, "alto=" + N(bajo.ActualHeight) + ", fuera: " + string.Join(", ", fuera));

        fuera.Clear();
        // El lector es una ventana nativa: si siguiera visible, taparía los formularios aunque WPF los dé por visibles.
        IntPtr ventanaLector = Campo<System.Windows.Forms.Integration.WindowsFormsHost>(bajo, "winFormsHost").Child.Handle;
        bool lectorAntes = IsWindowVisible(ventanaLector);
        Pulsar(opciones);
        Bombear();
        bool lectorOculto = lectorAntes && !IsWindowVisible(ventanaLector);
        for (int i = 0; i < 1; i++)
        {
            Expander formulario = AbrirFormulario(bajo, i);
            foreach (string n in CamposFormulario(i)) if (!Dentro(Campo<FrameworkElement>(bajo, n), bajo)) fuera.Add(n);
            // Etiquetas recortadas: Dentro también falla si el texto no cabe en su columna.
            fuera.AddRange(Descendientes<TextBlock>(formulario).Where(x => VisualTreeHelper.GetParent(x) is StackPanel && x.IsVisible && x.Text.Length > 0 && !Dentro(x, bajo)).Select(x => "«" + x.Text + "»"));
            if (!VeredictoVisible(bajo)) fuera.Add("veredicto con el formulario " + (i + 1));
            CapturarVentana(bajo, "12-modo-acceso-480-formulario-" + (i + 1));
            formulario.IsExpanded = false;
            Bombear();
        }
        Comprobar("Pantalla bloqueada con 480 de alto: «Más opciones» abre la entrada manual con sus campos, etiquetas y botón dentro del área visible",
            fuera.Count == 0 && lectorOculto, "lector oculto=" + lectorOculto + ", fuera: " + string.Join(", ", fuera));

        // Lectura nueva con el panel abierto, con el nombre y el plan más largos que admite la base (100 caracteres).
        string nombre = Relleno("Maximiliana Guadalupe Fernández de la Garza y Montemayor "), plan = Relleno("Plan familiar anual con acceso ilimitado ");
        OtroPuesto("INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion, activa) VALUES (N'" + plan + "', 1, 600, N'Meses', 0);"
            + "INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia) VALUES (N'" + nombre + "', N'Inactivo', GETDATE(), DATEADD(DAY, -40, GETDATE()), DATEADD(DAY, -10, GETDATE()), SCOPE_IDENTITY());");
        Pulsar(Campo<Button>(bajo, "btnNoPasa"));
        Leer(bajo, nombre, plan);
        CapturarVentana(bajo, "12-modo-acceso-480-textos-largos");
        TextBlock txtPlan = Campo<TextBlock>(bajo, "txtMembresia");
        bool largos = nombre.Length == 100 && Campo<TextBlock>(bajo, "txtNombre").Text == nombre && txtPlan.Text == plan
            && Dentro(Campo<TextBlock>(bajo, "txtNombre"), bajo) && Dentro(txtPlan, bajo) && Dentro(Campo<TextBlock>(bajo, "txtFechaFin"), bajo);
        bool veredicto = VeredictoVisible(bajo);
        Pulsar(opciones);
        Bombear();
        bool vuelve = Dentro(Campo<Border>(bajo, "tarjetaLector"), bajo) && IsWindowVisible(ventanaLector) && !Campo<ScrollViewer>(bajo, "scrollFormularios").IsVisible && VeredictoVisible(bajo);
        Comprobar("Con «Más opciones» abierto, una lectura nueva con nombre y plan de 100 caracteres muestra el veredicto y sus acciones",
            largos && veredicto && vuelve, "datos=" + largos + ", veredicto=" + veredicto + " (" + Campo<TextBlock>(bajo, "txtDecision").Text + "), vuelve al lector=" + vuelve);

        // A ambos lados del umbral: cada formulario se alcanza y el veredicto no se pierde.
        fuera.Clear();
        bajo.Width = 1040;
        foreach (int alto in new[] { 480, 600, 719, 720, 721, 768 })
        {
            bajo.Height = alto;
            Bombear();
            bool compacta = alto < 720;
            if (Math.Abs(bajo.ActualHeight - alto) > 0.5 || opciones.IsVisible != compacta || Campo<ScrollViewer>(bajo, "scrollFormularios").IsVisible == compacta) fuera.Add(alto + ": distribución");
            if (compacta) { Pulsar(opciones); Bombear(); }
            for (int i = 0; i < 1; i++)
            {
                string[] campos = CamposFormulario(i);
                Expander formulario = AbrirFormulario(bajo, i);
                if (!Dentro(Campo<FrameworkElement>(bajo, campos[0]), bajo)) fuera.Add(alto + ": " + campos[0]);
                FrameworkElement boton = Campo<FrameworkElement>(bajo, campos[2]);
                boton.BringIntoView();
                Bombear();
                if (!Dentro(boton, bajo)) fuera.Add(alto + ": " + campos[2]);
                if (!VeredictoVisible(bajo)) fuera.Add(alto + ": veredicto");
                formulario.IsExpanded = false;
                Bombear();
            }
            if (alto == 720) CapturarVentana(bajo, "12-modo-acceso-720");
            if (compacta) { Pulsar(opciones); Bombear(); }
        }
        Comprobar("De 480 a 768 de alto, a ambos lados del umbral de 720, se alcanza la entrada manual y el veredicto sigue a la vista", fuera.Count == 0, "fuera: " + string.Join(", ", fuera));
        bajo.Hide();
    }

    private static string[] CamposFormulario(int i)
    {
        return new[]
        {
            new[] { "txtManualSocioId", "txtManualMotivo", "btnRegistrarManual" }
        }[i];
    }

    private static Expander AbrirFormulario(SistemaAcceso acceso, int i)
    {
        Expander formulario = Contenedor<Expander>(Campo<FrameworkElement>(acceso, CamposFormulario(i)[2]));
        formulario.IsExpanded = true;
        Bombear();
        return formulario;
    }

    private static bool VeredictoVisible(SistemaAcceso acceso)
    {
        TextBlock veredicto = Campo<TextBlock>(acceso, "txtDecision");
        return veredicto.Text.StartsWith("NO ADMITIR", StringComparison.Ordinal)
            && new FrameworkElement[] { veredicto, Campo<TextBlock>(acceso, "txtTituloLectura"), Campo<Button>(acceso, "btnCobrarYPasar"), Campo<Button>(acceso, "btnNoPasa") }.All(x => Dentro(x, acceso));
    }

    private static string Relleno(string texto)
    {
        while (texto.Length < 100) texto += texto;
        return texto.Substring(0, 99).Replace("'", "") + "Z";
    }

    private static void RecorrerCobro()
    {
        long id = Escalar("SELECT id FROM dbo.Miembros WHERE nombre = N'Daniela Uribe';");
        PagoButWindow cobro = new PagoButWindow(id);
        cobro.Show();
        Bombear();
        CapturarVentana(cobro, "13-cobro");
        ElegirPlanYMedio(cobro);
        ComboBox periodos = Campo<ComboBox>(cobro, "cmbPeriodos");
        bool porDefecto = Equals(periodos.SelectedItem, 1) && Dentro(periodos, cobro) && Dentro(Campo<Button>(cobro, "btnRevisarResumen"), cobro);
        periodos.SelectedItem = 3;
        Bombear();
        CapturarVentana(cobro, "13-cobro-tres-periodos");
        Pulsar(Campo<Button>(cobro, "btnRevisarResumen"));
        Esperar(() => Campo<Border>(cobro, "panelResumen").IsVisible);
        CapturarVentana(cobro, "13-cobro-resumen");
        bool resumen = Campo<Border>(cobro, "panelResumen").IsVisible && Dentro(Campo<Button>(cobro, "btnConfirmarCobro"), cobro) && Dentro(Campo<Button>(cobro, "btnModificarResumen"), cobro);
        string total = 1800m.ToString("C"), desglose = total + " (3 periodos × " + 600m.ToString("C") + ")";
        bool varios = Campo<TextBox>(cobro, "txtTotal").Text == total && Campo<TextBlock>(cobro, "txtResumenMonto").Text == desglose;
        Comprobar("El cobro clásico abre con un periodo y el resumen de tres muestra el total con su desglose (#60)", porDefecto && varios, "por defecto=" + porDefecto + ", resumen=" + Campo<TextBlock>(cobro, "txtResumenMonto").Text);
        cobro.Close();

        // Documento que se ve y se imprime: con varios periodos lleva el desglose; con uno es el de siempre.
        // Fecha sin hora (00:00:00) no inventa 00:00; fecha con hora real sí la muestra (#135).
        Func<int, DateTime, string> documento = (n, fechaDoc) =>
        {
            System.Windows.Documents.FlowDocument doc = ComprobanteDocumentoBuilder.ConstruirFlowDocument(new ComprobanteInterno
            {
                IdPago = 7, Folio = "COMP-000007", NombreSocio = "Prueba", Concepto = ComprobanteInterno.ConstruirConcepto("Premium", 1, "Meses", n), Fecha = fechaDoc,
                Monto = 600m * n, Periodos = n, PrecioPorPeriodo = 600m, MedioPago = "Efectivo", VigenciaInicio = new DateTime(2026, 8, 10), VigenciaFin = new DateTime(2026, 8, 10).AddMonths(n)
            }, true);
            return new System.Windows.Documents.TextRange(doc.ContentStart, doc.ContentEnd).Text;
        };
        string tres = documento(3, new DateTime(2026, 8, 10)), uno = documento(1, new DateTime(2026, 8, 10, 14, 35, 0));
        Comprobar("El comprobante (también reimpreso) desglosa periodos, precio por periodo, total y vigencia; con un periodo no cambia (#60, #135)",
            new[] { "× 3 periodos", "Periodos pagados:", "Precio por periodo:", 600m.ToString("C"), "Total:", total, "10/11/2026", "REIMPRESIÓN", "10/08/2026" }.All(tres.Contains)
                && !tres.Contains("00:00")
                && uno.Contains("Monto:") && !uno.Contains("eriodo") && uno.Contains("10/08/2026 14:35"), tres.Replace("\r", "").Replace("\n", " / "));

        PagoButWindow tactil = new PagoButWindow(id, true) { WindowState = WindowState.Normal, WindowStartupLocation = WindowStartupLocation.Manual, Left = 0, Top = 0, Width = 1366, Height = 768 };
        tactil.Show();
        Bombear();
        // Solo con los botones que toca el operador: plan, medio, efectivo exacto y revisar.
        PulsarVisible(Campo<ItemsControl>(tactil, "icTactilPlanes"), tactil, b => b.Tag is Membresias_agregar && ((Membresias_agregar)b.Tag).Nombre == "Premium");
        PulsarVisible(Campo<ItemsControl>(tactil, "icTactilMedios"), tactil, b => Equals(b.Tag, "Efectivo"));
        CapturarVentana(tactil, "14-cobro-tactil");
        Button revisar = Campo<Button>(tactil, "btnTactilCobrar");
        bool faltaba = !revisar.IsEnabled && Campo<TextBlock>(tactil, "txtTactilDiferencia").Text == "$600";
        PulsarVisible(Campo<ItemsControl>(tactil, "icTactilPeriodos"), tactil, b => Equals(b.Tag, "3"));
        faltaba &= Campo<TextBlock>(tactil, "txtTactilTotal").Text == "$1,800" && Campo<TextBlock>(tactil, "txtTactilDiferencia").Text == "$1,800";
        CapturarVentana(tactil, "14-cobro-tactil-tres-periodos");
        PulsarVisible(Campo<ItemsControl>(tactil, "icTactilPeriodos"), tactil, b => Equals(b.Tag, "1"));
        PulsarVisible(Campo<StackPanel>(tactil, "panelEfectivo"), tactil, b => Equals(b.Tag, "E"));
        bool completo = revisar.IsEnabled && Dentro(revisar, tactil) && Campo<TextBlock>(tactil, "txtTactilRecibido").Text == "$600";
        Pulsar(revisar);
        Esperar(() => Campo<Border>(tactil, "tactilResumen").IsVisible);
        CapturarVentana(tactil, "14-cobro-tactil-resumen");
        Button confirmar = Campo<Button>(tactil, "btnTactilConfirmar");
        bool resumenTactil = confirmar.IsEnabled && Dentro(confirmar, tactil) && Dentro(Campo<Button>(tactil, "btnTactilModificar"), tactil);
        Comprobar("El cobro clásico llega al resumen con sus acciones a la vista", resumen, "resumen=" + resumen);
        Comprobar("El cobro táctil llega al resumen pulsando sus botones (plan, Efectivo, Exacto y revisar)",
            faltaba && completo && resumenTactil && Campo<ItemsControl>(tactil, "icTactilPlanes").Items.Count == 4, "faltaba=" + faltaba + ", completo=" + completo + ", resumen=" + resumenTactil);
        tactil.Close();
        RecorrerAvisoCobroPrevio();
    }

    // Lo que queda en la base si la aplicación se cierra tras confirmarse un cobro, más un intento sin terminar: el aviso más largo (#107).
    private static void RecorrerAvisoCobroPrevio()
    {
        long id = Escalar("INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro) VALUES (N'Tomás Aviso', N'Sin Membresía', GETDATE()); SELECT CAST(SCOPE_IDENTITY() AS BIGINT);");
        long plan = Escalar("SELECT id FROM dbo.Membresias WHERE nombre = N'Premium';");
        Miembro_Conexion otroProceso = new Miembro_Conexion();
        ResumenCobro r = otroProceso.PrepararResumenCobro(id, plan, DateTime.Today, 3);
        otroProceso.RegistrarPago(id, plan, r.FechaPago, r.Monto, CobroReferencia.GenerarNueva(), "Efectivo", r.CrearInstantaneaPlan());
        otroProceso.RegistrarReferenciaPendiente(id, CobroReferencia.GenerarNueva());
        // Recién emitida solo deja volver a comprobar; pasado el margen se puede anular, que es lo que se recorre aquí.
        Escalar("UPDATE dbo.ReferenciasCobroEmitidas SET FechaEmisionUtc = DATEADD(MINUTE, -10, SYSUTCDATETIME()) WHERE IdMiembro = " + id + "; SELECT CAST(1 AS BIGINT);");

        PagoButWindow clasica = new PagoButWindow(id);
        clasica.Show();
        Esperar(() => Campo<Border>(clasica, "panelCobroPrevio").IsVisible);
        CapturarVentana(clasica, "13-cobro-aviso-previo");
        string texto = Campo<TextBlock>(clasica, "txtCobroPrevioDetalle").Text;
        bool enClasica = Dentro(Campo<Button>(clasica, "btnCobroPrevioCerrar"), clasica) && Dentro(Campo<Button>(clasica, "btnCobroPrevioContinuar"), clasica)
            && !Campo<Border>(clasica, "panelSeleccion").IsVisible && texto.Contains("COMP-") && texto.Contains("Periodos: 3") && texto.Contains(1800m.ToString("C"));
        Pulsar(Campo<Button>(clasica, "btnCobroPrevioCerrar"));
        Bombear();
        enClasica &= !clasica.IsVisible;

        PagoButWindow tactil = new PagoButWindow(id, true) { WindowState = WindowState.Normal, WindowStartupLocation = WindowStartupLocation.Manual, Left = 0, Top = 0, Width = 1366, Height = 768 };
        tactil.Show();
        Esperar(() => Campo<Border>(tactil, "tactilCobroPrevio").IsVisible);
        CapturarVentana(tactil, "14-cobro-tactil-aviso-previo");
        bool enTactil = Dentro(Campo<Button>(tactil, "btnTactilPrevioCerrar"), tactil) && Dentro(Campo<Button>(tactil, "btnTactilPrevioContinuar"), tactil)
            && !Campo<Grid>(tactil, "tactilSeleccion").IsVisible;
        Pulsar(Campo<Button>(tactil, "btnTactilPrevioContinuar"));
        Esperar(() => Campo<Grid>(tactil, "tactilSeleccion").IsVisible);
        enTactil &= Campo<Grid>(tactil, "tactilSeleccion").IsVisible;
        tactil.Close();
        Comprobar("Al abrir el cobro de un socio recién cobrado, las dos vistas avisan con las acciones a la vista; «No cobrar» cierra y continuar devuelve la captura (#107)",
            enClasica && enTactil && Escalar("SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE IdMiembro = " + id + ";") == 1, "clásica=" + enClasica + ", táctil=" + enTactil + ", texto=" + texto.Replace("\n", " / "));
    }

    private static void ElegirPlanYMedio(PagoButWindow cobro)
    {
        ComboBox planes = Campo<ComboBox>(cobro, "cmbMembresias");
        planes.SelectedItem = planes.Items.Cast<Membresias_agregar>().First(p => p.Nombre == "Premium");
        ComboBox medios = Campo<ComboBox>(cobro, "cmbMedioPago");
        medios.SelectedItem = medios.Items.Cast<string>().First(m => m == "Efectivo");
        Bombear();
    }

    // Lectura de huella ya identificada: entra por el mismo despachador que usa el lector y decide con los datos de SQL.
    private static void Leer(SistemaAcceso acceso, string nombre, string plan)
    {
        int eventos = Campo<ItemsControl>(acceso, "icEntradasHoy").Items.Count;
        EnviarLectura(acceso, nombre, plan);
        Esperar(() => Campo<TextBlock>(acceso, "txtNombre").Text == nombre && Campo<ItemsControl>(acceso, "icEntradasHoy").Items.Count > eventos);
    }

    private static void EnviarLectura(SistemaAcceso acceso, string nombre, string plan)
    {
        long id = Escalar("SELECT id FROM dbo.Miembros WHERE nombre = N'" + nombre + "';");
        object despachador = Campo<object>(acceso, "_despachadorLecturas");
        despachador.GetType().GetMethod("Verificador_HuellaVerificada", Todo).Invoke(despachador, new object[] { null, new UCVerifyFingerprint.HuellaVerificadaEventArgs(id, nombre, plan, DateTime.Today, FingerprintManager.Instance.Turno) });
    }

    private static void Navegar(MainWindow ventana, string manejador)
    {
        typeof(MainWindow).GetMethod(manejador, Todo).Invoke(ventana, new object[] { ventana, new RoutedEventArgs() });
        Bombear();
    }

    private static void Esperar(Func<bool> condicion, int limiteMs = 8000)
    {
        System.Diagnostics.Stopwatch reloj = System.Diagnostics.Stopwatch.StartNew();
        while (!condicion() && reloj.ElapsedMilliseconds < limiteMs) Bombear();
        Bombear();
    }

    private static IEnumerable<T> Descendientes<T>(DependencyObject nodo) where T : DependencyObject
    {
        for (int i = 0; i < VisualTreeHelper.GetChildrenCount(nodo); i++)
        {
            DependencyObject hijo = VisualTreeHelper.GetChild(nodo, i);
            if (hijo is T) yield return (T)hijo;
            foreach (T otro in Descendientes<T>(hijo)) yield return otro;
        }
    }

    private static T Contenedor<T>(DependencyObject nodo) where T : DependencyObject
    {
        while (nodo != null && !(nodo is T)) nodo = LogicalTreeHelper.GetParent(nodo);
        return nodo as T;
    }

    // Visible de verdad: completo dentro de la ventana y de cada zona desplazable que lo contiene, y sin recortar.
    private static bool Dentro(FrameworkElement elemento, Window ventana)
    {
        if (!elemento.IsVisible || elemento.ActualWidth <= 0 || elemento.ActualHeight <= 0 || LayoutInformation.GetLayoutClip(elemento) != null) return false;
        DependencyObject raiz = VisualTreeHelper.GetChild(ventana, 0);
        for (DependencyObject nodo = VisualTreeHelper.GetParent(elemento); nodo != null; nodo = VisualTreeHelper.GetParent(nodo))
        {
            if (!(nodo is ScrollContentPresenter) && nodo != raiz) continue;
            FrameworkElement marco = (FrameworkElement)nodo;
            Rect zona = elemento.TransformToAncestor(marco).TransformBounds(new Rect(elemento.RenderSize));
            if (zona.Left < -1 || zona.Top < -1 || zona.Right > marco.ActualWidth + 1 || zona.Bottom > marco.ActualHeight + 1) return false;
            if (nodo == raiz) return true;
        }
        return false;
    }

    private static void PulsarVisible(DependencyObject zona, Window ventana, Func<Button, bool> cual)
    {
        Button boton = Descendientes<Button>(zona).First(cual);
        if (!boton.IsEnabled || !Dentro(boton, ventana)) throw new Exception("El botón «" + boton.Content + "» no se puede pulsar");
        Pulsar(boton);
        Bombear();
    }

    // La plantilla de la ventana incluye su fondo; el control WinForms del lector no lo dibuja WPF y se añade aparte.
    private static void CapturarVentana(Window ventana, string nombre)
    {
        ventana.UpdateLayout();
        FrameworkElement raiz = (FrameworkElement)VisualTreeHelper.GetChild(ventana, 0);
        const double escala = 1.5;
        PixelFormat formato = PixelFormats.Pbgra32;
        int ancho = (int)Math.Ceiling(raiz.ActualWidth * escala), alto = (int)Math.Ceiling(raiz.ActualHeight * escala);
        RenderTargetBitmap vista = new RenderTargetBitmap(ancho, alto, 96 * escala, 96 * escala, formato);
        vista.Render(raiz);
        System.Windows.Forms.Integration.WindowsFormsHost lector = Descendientes<System.Windows.Forms.Integration.WindowsFormsHost>(raiz).FirstOrDefault();
        BitmapSource imagen = vista;
        if (lector != null && lector.IsVisible && lector.Child != null && lector.Child.Width > 0 && lector.Child.Height > 0)
        {
            Rect zona = lector.TransformToAncestor(raiz).TransformBounds(new Rect(lector.RenderSize));
            Anotar("Control del lector " + lector.Child.Size + ": " + string.Join("; ", lector.Child.Controls.Cast<System.Windows.Forms.Control>().Select(c => c.Name + " " + c.Bounds)));
            DrawingVisual dibujo = new DrawingVisual();
            using (System.Drawing.Bitmap bmp = new System.Drawing.Bitmap(lector.Child.Width, lector.Child.Height))
            using (MemoryStream memoria = new MemoryStream())
            {
                lector.Child.DrawToBitmap(bmp, new System.Drawing.Rectangle(0, 0, bmp.Width, bmp.Height));
                bmp.Save(memoria, System.Drawing.Imaging.ImageFormat.Png);
                memoria.Position = 0;
                BitmapFrame control = BitmapFrame.Create(memoria, BitmapCreateOptions.None, BitmapCacheOption.OnLoad);
                using (DrawingContext dc = dibujo.RenderOpen())
                {
                    dc.DrawImage(vista, new Rect(0, 0, raiz.ActualWidth, raiz.ActualHeight));
                    dc.DrawImage(control, zona);
                }
            }
            RenderTargetBitmap compuesta = new RenderTargetBitmap(ancho, alto, 96 * escala, 96 * escala, formato);
            compuesta.Render(dibujo);
            imagen = compuesta;
        }
        PngBitmapEncoder png = new PngBitmapEncoder();
        png.Frames.Add(BitmapFrame.Create(imagen));
        using (FileStream archivo = File.Create(Path.Combine(_salida, "vistas", nombre + ".png"))) png.Save(archivo);
        Anotar("Captura " + nombre);
    }

    // Ventas de productos (migraciones 016 y 017): catálogo y ventas ficticias creados con Core, y capturas de Vender, Historial, Catálogo
    // y el comprobante para la revisión visual.
    private static void RecorrerVentas(MainWindow ventana, ContentControl contenido)
    {
        Ventas_conexion core = new Ventas_conexion();
        long bebidas = core.GuardarCategoria(null, "Bebidas");
        long suplementos = core.GuardarCategoria(null, "Suplementos");
        long accesorios = core.GuardarCategoria(null, "Accesorios");
        core.GuardarProducto(null, bebidas, "Agua natural 1 L", 20m);
        core.GuardarProducto(null, bebidas, "Bebida isotónica 600 ml", 32m);
        core.GuardarProducto(null, suplementos, "Proteína en polvo (sobre)", 45.50m);
        core.GuardarProducto(null, suplementos, "Barra de proteína", 38m);
        core.GuardarProducto(null, accesorios, "Toalla de microfibra", 150m);
        core.GuardarProducto(null, accesorios, "Candado para casillero", 95m);
        List<Producto> catalogo = core.ListarProductos(false);
        Func<string, int, RenglonSolicitud> r = (n, c) => { Producto p = catalogo.Single(x => x.Nombre == n); return new RenglonSolicitud { ProductoId = p.Id, Cantidad = c, PrecioVisto = p.Precio }; };
        Func<SolicitudVenta, Venta> vender = s => { core.EmitirReferencia(s, core.RevisarVenta(s).UltimaEmision); return core.RegistrarVenta(s); };
        Venta primera = vender(new SolicitudVenta { ReferenciaOperacion = CobroReferencia.GenerarNueva(), MedioPago = "Efectivo", Renglones = { r("Agua natural 1 L", 2), r("Barra de proteína", 1) } });
        vender(new SolicitudVenta { ReferenciaOperacion = CobroReferencia.GenerarNueva(), MedioPago = "Tarjeta", Renglones = { r("Toalla de microfibra", 1) } });
        Venta cancelada = vender(new SolicitudVenta { ReferenciaOperacion = CobroReferencia.GenerarNueva(), MedioPago = "Transferencia", Renglones = { r("Proteína en polvo (sobre)", 3) } });
        core.CancelarVenta(cancelada.Id, "Se cobró por error");

        Navegar(ventana, "ventasButton_Click");
        VentasView vista = (VentasView)contenido.Content;
        DataGrid productos = Campo<DataGrid>(vista, "gridProductos");
        MethodInfo agregar = typeof(VentasView).GetMethod("Agregar", Todo);
        foreach (string n in new[] { "Bebida isotónica 600 ml", "Bebida isotónica 600 ml", "Proteína en polvo (sobre)", "Candado para casillero" })
            agregar.Invoke(vista, new object[] { catalogo.Single(x => x.Nombre == n) });
        Campo<ComboBox>(vista, "cmbMedioPago").SelectedIndex = 0;
        Bombear();
        CapturarVentana(ventana, "30-ventas-vender");
        Comprobar("Ventas muestra los productos a la venta, la venta en curso y su total",
            productos.Items.Count == 6 && Campo<ItemsControl>(vista, "listaCarrito").Items.Count == 3 && Campo<TextBlock>(vista, "txtTotalVenta").Text == "$204.50"
                && Campo<WrapPanel>(vista, "chipsCategorias").Children.Count == 4,
            "productos=" + productos.Items.Count + ", total=" + Campo<TextBlock>(vista, "txtTotalVenta").Text);

        Campo<RadioButton>(vista, "apartadoHistorial").IsChecked = true;
        Bombear();
        DataGrid historial = Campo<DataGrid>(vista, "gridVentas");
        historial.SelectedItem = historial.Items.Cast<Venta>().FirstOrDefault(v => v.Id == primera.Id);
        Bombear();
        CapturarVentana(ventana, "31-ventas-historial");
        Comprobar("El historial lista las ventas del día con su estado", historial.Items.Count == 3 && historial.Items.Cast<Venta>().Count(v => v.Cancelada) == 1,
            Campo<TextBlock>(vista, "txtResumenHistorial").Text);

        Campo<RadioButton>(vista, "apartadoCatalogo").IsChecked = true;
        Bombear();
        Campo<DataGrid>(vista, "gridCatalogo").SelectedIndex = 0;
        Bombear();
        CapturarVentana(ventana, "32-ventas-catalogo");
        Comprobar("El catálogo muestra categorías y productos para el administrador",
            Campo<ListBox>(vista, "listaCategorias").Items.Count == 3 && Campo<DataGrid>(vista, "gridCatalogo").Items.Count == 6 && Campo<TextBox>(vista, "txtNombreProducto").Text.Length > 0, "categorías=" + Campo<ListBox>(vista, "listaCategorias").Items.Count);

        foreach (Venta v in new[] { core.ObtenerVenta(primera.Id), core.ObtenerVenta(cancelada.Id) })
        {
            ComprobanteVentaWindow comprobante = new ComprobanteVentaWindow(v) { WindowStartupLocation = WindowStartupLocation.CenterScreen };
            comprobante.Show();
            Bombear();
            CapturarVentana(comprobante, v.Cancelada ? "34-ventas-comprobante-cancelada" : "33-ventas-comprobante");
            comprobante.Close();
        }

        Navegar(ventana, "pagosButton_Click");
        Bombear();
        CapturarVentana(ventana, "35-pagos-con-productos");
        Comprobar("Pagos muestra el neto de productos como ingreso aparte", Campo<ContentControl>(contenido.Content, "TotalProductos").Content as string == "$228.00",
            Campo<ContentControl>(contenido.Content, "TotalProductos").Content as string);
    }

    // ---------- Venta sin resultado conocido (PR #128) ----------

    private static VentasView AbrirVentas(MainWindow ventana, ContentControl contenido)
    {
        Navegar(ventana, "ventasButton_Click");
        return (VentasView)contenido.Content;
    }

    // Pulsa el botón y responde a lo que pregunte. Devuelve los diálogos que aparecieron, incluido el comprobante.
    private static string[] PulsarEnVentas(VentasView vista, string boton, bool responderSi)
    {
        int previos = DialogosPrevios();
        _responderSi = responderSi;
        try { Pulsar(Campo<Button>(vista, boton)); }
        finally { _responderSi = false; }
        Bombear();
        return TomarDialogos(previos);
    }

    private static string[] Vender(VentasView vista, string producto, bool responderSi = true)
    {
        Agregar(vista, producto);
        Campo<ComboBox>(vista, "cmbMedioPago").SelectedIndex = 0;
        return PulsarEnVentas(vista, "btnCobrar", responderSi);
    }

    private static void Agregar(VentasView vista, string producto)
    {
        Producto p = new Ventas_conexion().ListarProductos(false).Single(x => x.Nombre == producto);
        typeof(VentasView).GetMethod("Agregar", Todo).Invoke(vista, new object[] { p });
    }

    private static long VentasRegistradas() { return Escalar("SELECT COUNT_BIG(*) FROM dbo.Ventas;"); }

    // Lo que ve el operador: «cobrar» o el título de la venta pendiente.
    private static string EstadoVenta(VentasView vista)
    {
        bool cobrar = Campo<Button>(vista, "btnCobrar").IsVisible, pendiente = Campo<Border>(vista, "panelVentaPendiente").IsVisible;
        return cobrar == pendiente ? "cobrar=" + cobrar + " y pendiente=" + pendiente : cobrar ? "cobrar" : Campo<TextBlock>(vista, "txtPendienteTitulo").Text;
    }

    // Durante la acción, SQL Server corta la conexión al registrar una venta: con el COMMIT ya hecho o antes de empezar.
    private static void ConVentaCortada(bool trasConfirmar, Action accion, string corte = "RAISERROR(N'Conexión cortada por la prueba', 20, 1) WITH LOG;")
    {
        // Lo que envió la aplicación, para poder ejecutar después ese mismo intento como si SQL Server lo tuviera aún en curso.
        OtroPuesto("IF OBJECT_ID(N'dbo.PruebaIntentoVenta') IS NULL CREATE TABLE dbo.PruebaIntentoVenta (Token VARBINARY(32), Ref NVARCHAR(64), Medio NVARCHAR(40), Renglones XML, Total DECIMAL(10,2));");
        OtroPuesto("EXEC sp_rename N'dbo.usp_Venta_Registrar', N'usp_Venta_Registrar_Real';");
        try
        {
            OtroPuesto(@"CREATE PROCEDURE dbo.usp_Venta_Registrar @TokenSesion VARBINARY(32), @ReferenciaOperacion NVARCHAR(64), @MedioPago NVARCHAR(40), @Renglones XML,
                @TotalEsperado DECIMAL(10,2), @VentaId BIGINT = NULL OUTPUT, @Estado NVARCHAR(30) = NULL OUTPUT AS BEGIN "
                + (trasConfirmar ? "EXEC dbo.usp_Venta_Registrar_Real @TokenSesion, @ReferenciaOperacion, @MedioPago, @Renglones, @TotalEsperado, @VentaId OUTPUT, @Estado OUTPUT; " : "")
                + (trasConfirmar ? "" : "DELETE FROM dbo.PruebaIntentoVenta; INSERT INTO dbo.PruebaIntentoVenta VALUES (@TokenSesion, @ReferenciaOperacion, @MedioPago, @Renglones, @TotalEsperado); ")
                + corte + " END");
            accion();
        }
        finally { OtroPuesto("DROP PROCEDURE IF EXISTS dbo.usp_Venta_Registrar; EXEC sp_rename N'dbo.usp_Venta_Registrar_Real', N'usp_Venta_Registrar';"); }
    }

    // El intento cortado sigue vivo en el servidor y se ejecuta cuando la prueba lo suelta. Se retiene antes de entrar en el procedimiento
    // porque dentro solo espera 10 s cada bloqueo: el resultado no depende de lo que tarde la interfaz. test-ventas.ps1 lo retiene dentro.
    private static System.Threading.Tasks.Task<int> SeguirIntento(SqlConnection otroPuesto, out SqlTransaction retencion)
    {
        otroPuesto.Open();
        retencion = otroPuesto.BeginTransaction();
        using (SqlCommand cmd = new SqlCommand("EXEC sp_getapplock N'PruebaIntentoVenta', N'Exclusive', N'Transaction';", otroPuesto, retencion)) cmd.ExecuteNonQuery();
        System.Threading.Tasks.Task<int> intento = System.Threading.Tasks.Task.Run(() =>
        {
            try
            {
                Escalar(@"DECLARE @t VARBINARY(32), @r NVARCHAR(64), @m NVARCHAR(40), @x XML, @i DECIMAL(10,2);
                    SELECT @t = Token, @r = Ref, @m = Medio, @x = Renglones, @i = Total FROM dbo.PruebaIntentoVenta;
                    EXEC sp_getapplock N'PruebaIntentoVenta', N'Exclusive', N'Session';
                    EXEC sp_releaseapplock N'PruebaIntentoVenta', N'Session';
                    EXEC dbo.usp_Venta_Registrar @t, @r, @m, @x, @i; SELECT CAST(1 AS BIGINT);");
                return 0;
            }
            catch (SqlException ex) { return ex.Number; }
        });
        Esperar(() => Escalar("SELECT COUNT_BIG(*) FROM sys.dm_exec_requests WHERE blocking_session_id <> 0;") > 0);
        return intento;
    }

    private static string OperadorDeVenta(string filtro)
    {
        using (SqlConnection conn = new SqlConnection(_cs))
        using (SqlCommand cmd = new SqlCommand("SELECT TOP (1) OperadorUsuario FROM dbo.Ventas WHERE " + filtro + " ORDER BY id DESC;", conn))
        {
            conn.Open();
            return cmd.ExecuteScalar() as string ?? "ninguno";
        }
    }

    // El operador abandona una venta incierta que SQL Server aún puede registrar, y vende otra igual.
    private static void ProbarIntentoVivo(MainWindow ventana, ContentControl contenido, string producto)
    {
        foreach (bool terminaAntes in new[] { false, true })
        {
            long antes = VentasRegistradas();
            VentasView vista = AbrirVentas(ventana, contenido);
            ConVentaCortada(false, () => Vender(vista, producto));
            int resultado;
            string verificada, alSoltar, operador;
            string[] dialogos;
            using (SqlConnection otroPuesto = new SqlConnection(_cs))
            {
                SqlTransaction retencion;
                System.Threading.Tasks.Task<int> intento = SeguirIntento(otroPuesto, out retencion);
                Entrar("turno.ficha", null);
                vista = AbrirVentas(ventana, contenido);
                PulsarEnVentas(vista, "btnResolverVenta", false);
                verificada = EstadoVenta(vista);
                if (terminaAntes)
                {
                    retencion.Rollback();
                    intento.Wait(15000);
                }
                dialogos = PulsarEnVentas(vista, "btnSoltarVenta", false);
                alSoltar = EstadoVenta(vista);
                if (!terminaAntes)
                {
                    dialogos = PulsarEnVentas(vista, "btnCobrar", true);
                    retencion.Rollback();
                }
                resultado = intento.Wait(15000) ? intento.Result : -1;
                operador = OperadorDeVenta("1 = 1");
            }
            Entrar("admin.ficha", _claveAdmin);
            string detalle = "verificar: " + verificada + "; soltar: " + alSoltar + "; intento retenido=" + resultado + ", ventas=" + (VentasRegistradas() - antes) + ", operador=" + operador + ", diálogos: " + string.Join(" / ", dialogos);
            if (terminaAntes)
                Comprobar("Si el intento se registra antes de anularlo, anular muestra esa venta, a nombre de quien la cobró, y no se anula ni se cobra otra",
                    verificada == "La venta aún no está registrada" && resultado == 0 && dialogos.Length == 1 && dialogos[0].StartsWith("ComprobanteVentaWindow", StringComparison.Ordinal)
                        && alSoltar == "cobrar" && Campo<ItemsControl>(vista, "listaCarrito").Items.Count == 0 && VentasRegistradas() == antes + 1 && operador == "admin.ficha", detalle);
            else
                Comprobar("Un intento retenido en el servidor antes de bloquear su referencia, verificado y abandonado, ya no se registra: vender otra igual deja una sola venta, a nombre de quien la cobró",
                    verificada == "La venta aún no está registrada" && alSoltar == "cobrar" && dialogos.Length == 2 && resultado == 50156 && VentasRegistradas() == antes + 1 && operador == "turno.ficha", detalle);
        }
    }

    // Al reintentar una venta incierta, el precio ya es otro: cambiarla también exige anular antes el primer intento.
    private static void ProbarReintentoConOtroPrecio(MainWindow ventana, ContentControl contenido, string producto)
    {
        long antes = VentasRegistradas();
        VentasView vista = AbrirVentas(ventana, contenido);
        ConVentaCortada(false, () => Vender(vista, producto));
        string estado, mensaje;
        OtroPuesto("UPDATE dbo.Productos SET Precio = Precio + 1 WHERE Nombre = N'" + producto + "';");
        try
        {
            PulsarEnVentas(vista, "btnResolverVenta", false);
            PulsarEnVentas(vista, "btnResolverVenta", true);
            estado = EstadoVenta(vista);
            mensaje = Campo<TextBlock>(vista, "txtEstadoVenta").Text;
        }
        finally { OtroPuesto("UPDATE dbo.Productos SET Precio = Precio - 1 WHERE Nombre = N'" + producto + "';"); }
        Comprobar("Si al reintentar una venta incierta cambió el precio, el primer intento se anula antes de dejar cambiarla y no se cobra nada",
            estado == "cobrar" && mensaje.Contains("el catálogo cambió") && VentasRegistradas() == antes
                && Escalar("SELECT COUNT_BIG(*) FROM dbo.VentasReferenciasAnuladas a JOIN dbo.PruebaIntentoVenta p ON p.Ref = a.ReferenciaOperacion;") == 1, estado + ": " + mensaje);
    }

    // La aplicación se cierra: otra ejecución no recuerda nada de sus ventas.
    private static void OlvidarVentas()
    {
        Type tipo = typeof(VentasView).Assembly.GetType("Sistema_Gimnasio.VentaPendiente");
        tipo.GetProperty("Actual", Todo).SetValue(null, null, null);
        ((HashSet<long>)tipo.GetProperty("Conocidas", Todo).GetValue(null, null)).Clear();
        ((HashSet<string>)tipo.GetProperty("Descartadas", Todo).GetValue(null, null)).Clear();
    }

    // La aplicación se cierra con el intento aún vivo en SQL Server y, al reabrirla, se quiere repetir la misma venta (#129).
    private static void ProbarCierreConIntentoVivo(MainWindow ventana, ContentControl contenido, string producto)
    {
        foreach (bool terminaAntes in new[] { false, true })
        {
            long antes = VentasRegistradas();
            ConVentaCortada(false, () => Vender(AbrirVentas(ventana, contenido), producto));
            string alReabrir, texto, verificada = "", medio = "";
            string[] dialogos = new string[0];
            int resultado;
            using (SqlConnection otroPuesto = new SqlConnection(_cs))
            {
                SqlTransaction retencion;
                System.Threading.Tasks.Task<int> intento = SeguirIntento(otroPuesto, out retencion);
                OlvidarVentas();
                Entrar("turno.ficha", null);
                VentasView vista = AbrirVentas(ventana, contenido);
                alReabrir = EstadoVenta(vista);
                texto = Campo<TextBlock>(vista, "txtPendienteDetalle").Text;
                // Sin el aviso, nada impide cobrarla otra vez.
                if (alReabrir == "cobrar") dialogos = Vender(vista, producto);
                else if (terminaAntes)
                {
                    retencion.Rollback();
                    intento.Wait(15000);
                    dialogos = PulsarEnVentas(vista, "btnResolverVenta", false);
                    verificada = EstadoVenta(vista);
                }
                else
                {
                    CapturarVentana(ventana, "38-ventas-sin-terminar");
                    PulsarEnVentas(vista, "btnResolverVenta", false);
                    verificada = EstadoVenta(vista);
                    PulsarEnVentas(vista, "btnSoltarVenta", false);
                    medio = Campo<ComboBox>(vista, "cmbMedioPago").SelectedItem as string ?? "sin elegir";
                    Campo<ComboBox>(vista, "cmbMedioPago").SelectedIndex = 0;
                    dialogos = PulsarEnVentas(vista, "btnCobrar", true);
                }
                if (retencion.Connection != null) retencion.Rollback();
                resultado = intento.Wait(15000) ? intento.Result : -1;
            }
            Entrar("admin.ficha", _claveAdmin);
            string detalle = "al reabrir: " + alReabrir + " (" + texto + "); verificada: " + verificada + "; medio=" + medio + "; intento=" + resultado + ", ventas=" + (VentasRegistradas() - antes) + ", diálogos: " + string.Join(" / ", dialogos);
            bool avisa = alReabrir == "Resultado incierto: no cobres de nuevo" && texto.Contains("admin.ficha empezó a cobrar esta venta en este puesto");
            if (terminaAntes)
                Comprobar("Reabierta la aplicación con un intento vivo, si se registra antes de verificarlo se muestra su comprobante y hay una sola venta",
                    avisa && resultado == 0 && verificada == "cobrar" && dialogos.Length == 1 && dialogos[0].StartsWith("ComprobanteVentaWindow", StringComparison.Ordinal) && VentasRegistradas() == antes + 1, detalle);
            else
                Comprobar("Reabierta la aplicación con un intento vivo en SQL Server, Ventas avisa y exige verificarlo o anularlo; anulado, repetir la venta deja una sola",
                    avisa && verificada == "La venta aún no está registrada" && medio == "sin elegir" && resultado == 50156 && dialogos.Length == 2 && VentasRegistradas() == antes + 1, detalle);
        }

        // Un cobro rechazado (el precio cambió con la confirmación abierta) no es una venta sin terminar.
        {
            long antes = VentasRegistradas();
            VentasView vista = AbrirVentas(ventana, contenido);
            _conPreguntaAbierta = () => OtroPuesto("UPDATE dbo.Productos SET Precio = Precio + 1 WHERE Nombre = N'" + producto + "';");
            try { Vender(vista, producto); }
            finally { _conPreguntaAbierta = null; OtroPuesto("UPDATE dbo.Productos SET Precio = Precio - 1 WHERE Nombre = N'" + producto + "';"); }
            string mensaje = Campo<TextBlock>(vista, "txtEstadoVenta").Text;
            OlvidarVentas();
            string alReabrir = EstadoVenta(AbrirVentas(ventana, contenido));
            Comprobar("Una venta que el servidor rechazó no se confunde con una sin terminar al reabrir la aplicación", mensaje.Contains("el catálogo cambió") && alReabrir == "cobrar" && VentasRegistradas() == antes, mensaje + " -> " + alReabrir);
        }

        // SQL Server dejó de esperar un bloqueo: la venta queda pendiente, no como no cobrada.
        {
            long antes = VentasRegistradas();
            VentasView vista = AbrirVentas(ventana, contenido);
            ConVentaCortada(false, () => Vender(vista, producto), "THROW 50160, N'El servidor dejó de esperar.', 1;");
            string estado = EstadoVenta(vista), texto = Campo<TextBlock>(vista, "txtPendienteDetalle").Text;
            PulsarEnVentas(vista, "btnResolverVenta", false);
            PulsarEnVentas(vista, "btnSoltarVenta", false);
            Comprobar("Si el servidor deja de esperar un bloqueo, la venta queda pendiente de verificar y nunca como no cobrada",
                estado == "Resultado incierto: no cobres de nuevo" && texto.Contains("dejó de esperar") && !texto.Contains("No se cobró") && EstadoVenta(vista) == "cobrar" && VentasRegistradas() == antes, estado + ": " + texto);
        }
    }

    // Una venta igual anunciada en otro puesto y sin resolver: recién anunciada solo se avisa; pasado el margen hay que resolverla.
    private static void ProbarVentaEnOtroPuesto(MainWindow ventana, ContentControl contenido, string producto)
    {
        OlvidarVentas();
        long antes = VentasRegistradas();
        OtroPuesto(@"INSERT INTO dbo.VentasReferenciasEmitidas (ReferenciaOperacion, ContenidoHash, OperadorId, OperadorUsuario, PuestoId, Puesto, MedioPago, Renglones)
            SELECT N'venta-de-caja-2', 0x00, o.id, o.usuario, NEWID(), N'CAJA-2', N'Tarjeta', (SELECT 1 AS [@n], p.id AS [@p], 1 AS [@c], p.Precio AS [@precio] FROM dbo.Productos p WHERE p.Nombre = N'" + producto + @"' FOR XML PATH('r'), TYPE)
            FROM dbo.Operadores o WHERE o.usuario = N'turno.ficha';");
        const string anuladas = "SELECT COUNT_BIG(*) FROM dbo.VentasReferenciasAnuladas WHERE ReferenciaOperacion = N'venta-de-caja-2' AND OperadorUsuario = N'admin.ficha';";
        VentasView vista = AbrirVentas(ventana, contenido);
        string alAbrir = EstadoVenta(vista);
        string[] distinta = Vender(vista, "Toalla de microfibra");
        string[] igual = Vender(vista, producto);
        bool avisaIgual = igual.Length == 2 && igual[0].Contains("En otro puesto hay una venta igual sin terminar") && igual[0].Contains("CAJA-2");
        Comprobar("Una venta de otro puesto recién anunciada no impide vender ni se anula: otra venta se cobra sin nombrarlo y la misma, tras confirmar que es distinta",
            alAbrir == "cobrar" && distinta.Length == 2 && !distinta[0].Contains("otro puesto") && avisaIgual && VentasRegistradas() == antes + 2 && Escalar(anuladas) == 0,
            alAbrir + "; distinta: " + string.Join(" / ", distinta) + "; igual: " + string.Join(" / ", igual) + "; ventas=" + (VentasRegistradas() - antes));

        OtroPuesto("UPDATE dbo.VentasReferenciasEmitidas SET EmitidaUtc = DATEADD(MINUTE, -6, SYSUTCDATETIME()) WHERE ReferenciaOperacion = N'venta-de-caja-2';");
        vista = AbrirVentas(ventana, contenido);
        alAbrir = EstadoVenta(vista);
        string[] alCobrar = Vender(vista, producto);
        string estado = EstadoVenta(vista), texto = Campo<TextBlock>(vista, "txtPendienteDetalle").Text;
        PulsarEnVentas(vista, "btnResolverVenta", false);
        PulsarEnVentas(vista, "btnSoltarVenta", false);
        long trasAnular = VentasRegistradas();
        Campo<ComboBox>(vista, "cmbMedioPago").SelectedIndex = 0;
        string[] despues = PulsarEnVentas(vista, "btnCobrar", true);
        Comprobar("Pasados 5 minutos, la misma venta sin terminar en otro puesto hay que verificarla o anularla antes de cobrarla aquí",
            alAbrir == "cobrar" && alCobrar.Length == 0 && estado == "Resultado incierto: no cobres de nuevo" && texto.Contains("en el equipo CAJA-2") && trasAnular == antes + 2 && Escalar(anuladas) == 1
                && despues.Length == 2 && !despues[0].Contains("otro puesto") && VentasRegistradas() == antes + 3,
            alAbrir + " -> " + estado + ": " + texto + "; después: " + string.Join(" / ", despues) + "; ventas=" + (VentasRegistradas() - antes));

        // Base en la 016, sin la 017.
        antes = VentasRegistradas();
        string aviso, alIntentar;
        string[] dialogos;
        int enHistorial;
        OtroPuesto("EXEC sp_rename N'dbo.VentasReferenciasEmitidas', N'VentasReferenciasEmitidasPrueba';");
        try
        {
            vista = AbrirVentas(ventana, contenido);
            aviso = Campo<TextBlock>(vista, "txtEstadoVenta").Text;
            dialogos = Vender(vista, producto);
            alIntentar = Campo<TextBlock>(vista, "txtEstadoVenta").Text;
            CapturarVentana(ventana, "39-ventas-sin-migracion-017");
            Campo<RadioButton>(vista, "apartadoHistorial").IsChecked = true;
            Bombear();
            enHistorial = Campo<DataGrid>(vista, "gridVentas").Items.Count;
        }
        finally { OtroPuesto("EXEC sp_rename N'dbo.VentasReferenciasEmitidasPrueba', N'VentasReferenciasEmitidas';"); }
        Comprobar("Sin la migración 017, Ventas avisa al abrirla y no cobra; el historial sigue disponible",
            aviso.Contains("017_ventas_referencias_emitidas.sql") && alIntentar.StartsWith("No se cobró nada", StringComparison.Ordinal) && alIntentar.Contains("017") && dialogos.Length == 0 && VentasRegistradas() == antes && enHistorial > 0,
            aviso + " / " + alIntentar);
    }

    // Con la pregunta «¿Cobrar esta venta?» abierta, otra ventana de este equipo cobra la misma venta, u otro puesto la empieza.
    private static void ProbarMismaVentaConPreguntaAbierta(MainWindow ventana, ContentControl contenido, string producto)
    {
        foreach (bool enOtroPuesto in new[] { false, true })
        {
            long antes = VentasRegistradas();
            VentasView vista = AbrirVentas(ventana, contenido);
            Ventas_conexion otra = enOtroPuesto ? (Ventas_conexion)Activator.CreateInstance(typeof(Ventas_conexion), Todo, null, new object[] { _cs, null, (Guid?)Guid.NewGuid() }, null) : new Ventas_conexion();
            Producto p = otra.ListarProductos(false).Single(x => x.Nombre == producto);
            SolicitudVenta s = new SolicitudVenta { ReferenciaOperacion = CobroReferencia.GenerarNueva(), MedioPago = "Efectivo", Renglones = { new RenglonSolicitud { ProductoId = p.Id, Cantidad = 1, PrecioVisto = p.Precio } } };
            _conPreguntaAbierta = () =>
            {
                otra.EmitirReferencia(s, otra.RevisarVenta(s).UltimaEmision);
                if (!enOtroPuesto) otra.RegistrarVenta(s);
                // A la primera pregunta se responde «Sí»; a la siguiente, «No».
                _conPreguntaAbierta = () => _responderSi = false;
            };
            string[] dialogos;
            try { dialogos = Vender(vista, producto); }
            finally { _conPreguntaAbierta = null; }
            long registradas = VentasRegistradas() - antes;
            if (enOtroPuesto) otra.AnularReferencia(s.ReferenciaOperacion);
            Comprobar("Si con la confirmación abierta " + (enOtroPuesto ? "otro puesto empieza" : "otra ventana cobra") + " la misma venta, aceptarla no la cobra: se muestra y se vuelve a preguntar",
                dialogos.Length == 2 && !dialogos[0].Contains(enOtroPuesto ? "En otro puesto hay" : "Ya hay una venta") && dialogos[1].Contains(enOtroPuesto ? "En otro puesto hay una venta igual sin terminar" : "Ya hay una venta con los mismos productos")
                    && registradas == (enOtroPuesto ? 0 : 1) && EstadoVenta(vista) == "cobrar" && Campo<ItemsControl>(vista, "listaCarrito").Items.Count == 1,
                "ventas=" + registradas + ", diálogos: " + string.Join(" / ", dialogos));
        }
    }

    // Recorrido real de la vista con cada fallo posible alrededor del COMMIT.
    private static void ProbarVentaIncierta(MainWindow ventana, ContentControl contenido)
    {
        const string producto = "Candado para casillero";
        PropertyInfo pendiente = typeof(VentasView).Assembly.GetType("Sistema_Gimnasio.VentaPendiente").GetProperty("Actual", Todo);
        PrepararRelevo();

        // SQL registró la venta y se cortó la conexión: se cambia de sección, se bloquea y entra otro operador.
        {
            long antes = VentasRegistradas();
            VentasView vista = AbrirVentas(ventana, contenido);
            string[] alCobrar = null;
            ConVentaCortada(true, () => alCobrar = Vender(vista, producto));
            string trasFallo = EstadoVenta(vista);
            Navegar(ventana, "miembrosButton_Click");
            string trasSeccion = EstadoVenta(AbrirVentas(ventana, contenido));
            BloquearYEntrar("turno.ficha", null);
            vista = AbrirVentas(ventana, contenido);
            string trasBloqueo = EstadoVenta(vista);
            // Con la pendiente a la vista no se puede capturar otra cosa.
            Agregar(vista, "Toalla de microfibra");
            int renglones = Campo<ItemsControl>(vista, "listaCarrito").Items.Count;
            CapturarVentana(ventana, "36-ventas-pendiente");
            string[] alVerificar = PulsarEnVentas(vista, "btnResolverVenta", false);
            string mensaje = Campo<TextBlock>(vista, "txtEstadoVenta").Text, folio = "VTA-" + Escalar("SELECT MAX(id) FROM dbo.Ventas;").ToString("000000", CultureInfo.InvariantCulture);
            Comprobar("Si la conexión se corta después del COMMIT, la venta queda como resultado incierto; sobrevive a cambiar de sección, al bloqueo y a otro operador, y verificarla muestra la registrada sin cobrar otra vez",
                alCobrar.Length == 1 && new[] { trasFallo, trasSeccion, trasBloqueo }.All(e => e == "Resultado incierto: no cobres de nuevo") && renglones == 1
                    && alVerificar.Length == 1 && alVerificar[0].Contains(folio) && mensaje.Contains("ya estaba registrada") && mensaje.Contains(folio)
                    && VentasRegistradas() == antes + 1 && EstadoVenta(vista) == "cobrar" && Campo<ItemsControl>(vista, "listaCarrito").Items.Count == 0 && OperadorDeVenta("Folio = N'" + folio + "'") == "admin.ficha",
                "al cobrar: " + string.Join(" / ", alCobrar) + "; estados: " + trasFallo + " | " + trasSeccion + " | " + trasBloqueo + "; al verificar: " + string.Join(" / ", alVerificar) + "; " + mensaje + "; ventas=" + (VentasRegistradas() - antes) + ", operador=" + OperadorDeVenta("Folio = N'" + folio + "'"));

            string[] otraIgual = Vender(vista, producto);
            Comprobar("Una segunda venta igual, ya resuelta la anterior, se cobra sin avisos", otraIgual.Length == 2 && !otraIgual[0].Contains("Ya hay una venta") && VentasRegistradas() == antes + 2,
                string.Join(" / ", otraIgual));
            Entrar("admin.ficha", _claveAdmin);
        }

        // Se cortó antes de registrarla: solo tras comprobarlo puede otro operador reintentarla con la misma referencia, o anularla.
        foreach (bool reintentar in new[] { true, false })
        {
            long antes = VentasRegistradas();
            VentasView vista = AbrirVentas(ventana, contenido);
            ConVentaCortada(false, () => Vender(vista, producto));
            string trasFallo = EstadoVenta(vista);
            bool sinSalida = !Campo<Button>(vista, "btnSoltarVenta").IsVisible;
            object p = pendiente.GetValue(null, null);
            string referencia = p == null ? "" : ((SolicitudVenta)p.GetType().GetProperty("Solicitud", Todo).GetValue(p, null)).ReferenciaOperacion;
            Entrar("turno.ficha", null);
            vista = AbrirVentas(ventana, contenido);
            string[] alVerificar = PulsarEnVentas(vista, "btnResolverVenta", false);
            string verificada = EstadoVenta(vista), sinAnular = "Resultado incierto: no cobres de nuevo";
            long sinRegistrar = VentasRegistradas() - antes;
            if (reintentar) CapturarVentana(ventana, "37-ventas-sin-registrar");
            else
            {
                // Mientras no se pueda anular, sigue pendiente y no deja capturar otra.
                OtroPuesto("EXEC sp_rename N'dbo.usp_Venta_AnularReferencia', N'usp_Venta_AnularReferencia_Real';");
                try { PulsarEnVentas(vista, "btnSoltarVenta", false); }
                finally { OtroPuesto("EXEC sp_rename N'dbo.usp_Venta_AnularReferencia_Real', N'usp_Venta_AnularReferencia';"); }
                sinAnular = EstadoVenta(vista);
                PulsarEnVentas(vista, "btnResolverVenta", false);
                PulsarEnVentas(vista, "btnSoltarVenta", false);
            }
            string[] alCobrar = PulsarEnVentas(vista, reintentar ? "btnResolverVenta" : "btnCobrar", true);
            Comprobar("Si la conexión se corta antes de registrar la venta, otro operador la comprueba y se cobra una sola vez a su nombre, " + (reintentar ? "al reintentarla con la misma referencia" : "con otra referencia tras anular la primera; si no se puede anular, sigue pendiente"),
                trasFallo == "Resultado incierto: no cobres de nuevo" && sinSalida && alVerificar.Length == 0 && verificada == "La venta aún no está registrada" && sinAnular == "Resultado incierto: no cobres de nuevo" && sinRegistrar == 0 && alCobrar.Length == 2
                    && VentasRegistradas() == antes + 1 && Escalar("SELECT COUNT_BIG(*) FROM dbo.Ventas WHERE ReferenciaOperacion = N'" + referencia + "';") == (reintentar ? 1 : 0)
                    && Escalar("SELECT COUNT_BIG(*) FROM dbo.VentasReferenciasAnuladas WHERE ReferenciaOperacion = N'" + referencia + "' AND OperadorUsuario = N'turno.ficha';") == (reintentar ? 0 : 1)
                    && OperadorDeVenta("1 = 1") == "turno.ficha" && EstadoVenta(vista) == "cobrar",
                trasFallo + " -> " + verificada + "; sin poder anular: " + sinAnular + "; operador=" + OperadorDeVenta("1 = 1") + "; ventas=" + (VentasRegistradas() - antes) + ", diálogos: " + string.Join(" / ", alVerificar.Concat(alCobrar)));
            Entrar("admin.ficha", _claveAdmin);
        }

        ProbarMismaVentaConPreguntaAbierta(ventana, contenido, producto);
        ProbarIntentoVivo(ventana, contenido, producto);
        ProbarReintentoConOtroPrecio(ventana, contenido, producto);
        ProbarCierreConIntentoVivo(ventana, contenido, producto);
        ProbarVentaEnOtroPuesto(ventana, contenido, producto);

        // La venta se registra, pero no se puede leer su comprobante: al cobrar o, si además se perdió la respuesta, al verificar.
        foreach (bool alVerificarla in new[] { false, true })
        {
            long antes = VentasRegistradas();
            VentasView vista = AbrirVentas(ventana, contenido);
            string[] alCobrar;
            string estado, detalle;
            const string ocultar = "EXEC sp_rename N'dbo.VentasCanceladas', N'VentasCanceladasPrueba';";
            if (!alVerificarla) _conPreguntaAbierta = () => OtroPuesto(ocultar);
            try
            {
                alCobrar = null;
                if (!alVerificarla) alCobrar = Vender(vista, producto);
                else
                {
                    ConVentaCortada(true, () => alCobrar = Vender(vista, producto));
                    OtroPuesto(ocultar);
                    PulsarEnVentas(vista, "btnResolverVenta", false);
                }
                estado = EstadoVenta(vista);
                detalle = Campo<TextBlock>(vista, "txtPendienteDetalle").Text;
            }
            finally
            {
                _conPreguntaAbierta = null;
                OtroPuesto("IF OBJECT_ID(N'dbo.VentasCanceladasPrueba') IS NOT NULL EXEC sp_rename N'dbo.VentasCanceladasPrueba', N'VentasCanceladas';");
            }
            string[] alAbrir = PulsarEnVentas(AbrirVentas(ventana, contenido), "btnResolverVenta", false);
            Comprobar("Una venta confirmada cuyo comprobante no se pudo leer al " + (alVerificarla ? "verificarla" : "cobrarla") + " se anuncia como registrada, nunca como no confirmada, y su comprobante se abre después",
                alCobrar.Length == 1 && estado == "Venta registrada: no la cobres otra vez" && detalle.Contains("quedó cobrada") && !detalle.Contains("No se cobró")
                    && alAbrir.Length == 1 && alAbrir[0].StartsWith("ComprobanteVentaWindow", StringComparison.Ordinal) && VentasRegistradas() == antes + 1,
                estado + ": " + detalle + "; al abrirlo: " + string.Join(" / ", alAbrir) + "; ventas=" + (VentasRegistradas() - antes));
        }

        // La aplicación se cierra con la venta incierta: otra ejecución no sabe nada de ella ni de las anteriores.
        {
            long antes = VentasRegistradas();
            ConVentaCortada(true, () => Vender(AbrirVentas(ventana, contenido), producto));
            string folio = "VTA-" + Escalar("SELECT MAX(id) FROM dbo.Ventas;").ToString("000000", CultureInfo.InvariantCulture);
            OlvidarVentas();
            VentasView vista = AbrirVentas(ventana, contenido);
            string[] conNo = Vender(vista, producto, false);
            long trasNo = VentasRegistradas() - antes;
            string[] conSi = PulsarEnVentas(vista, "btnCobrar", true);
            string[] tercera = Vender(vista, producto);
            Comprobar("Tras cerrar la aplicación con una venta incierta, repetirla avisa de la registrada: «No» no cobra; «Sí» cobra la que es distinta y no se vuelve a avisar",
                conNo.Length == 1 && conNo[0].Contains("Ya hay una venta con los mismos productos") && conNo[0].Contains(folio) && trasNo == 1
                    && conSi.Length == 2 && conSi[0].Contains(folio) && tercera.Length == 2 && !tercera[0].Contains("Ya hay una venta") && VentasRegistradas() == antes + 3,
                "con No: " + string.Join(" / ", conNo) + "; ventas tras No=" + trasNo + "; después: " + string.Join(" / ", tercera) + "; ventas=" + (VentasRegistradas() - antes));
        }
    }

    // Entra otro operador con la confirmación abierta: «Sí» no vale en su sesión.
    private static void ProbarRelevoEnVentas(MainWindow ventana, ContentControl contenido)
    {
        long categoria = new Ventas_conexion().GuardarCategoria(null, "Categoría de prueba");
        const string retiros = "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion IN (N'CATEGORIA_RETIRAR', N'PRODUCTO_RETIRAR');";
        long retirosAntes = Escalar(retiros);
        VentasView vista = AbrirVentas(ventana, contenido);
        Campo<RadioButton>(vista, "apartadoCatalogo").IsChecked = true;
        Bombear();
        DataGrid catalogo = Campo<DataGrid>(vista, "gridCatalogo");
        Producto toalla = catalogo.Items.Cast<Producto>().Single(p => p.Nombre == "Toalla de microfibra");
        catalogo.SelectedItem = toalla;
        string[] alRetirarProducto = ConfirmarConRelevo(vista, "btnEstadoProducto_Click", null);
        ListBox categorias = Campo<ListBox>(vista, "listaCategorias");
        categorias.SelectedItem = categorias.Items.Cast<CategoriaProducto>().Single(c => c.Id == categoria);
        string[] alRetirarCategoria = ConfirmarConRelevo(vista, "btnEstadoCategoria_Click", null);
        Comprobar("Si entra otro operador con la pregunta de retirar un producto o una categoría abierta, «Sí» no los retira",
            alRetirarProducto.Length == 1 && alRetirarProducto[0].StartsWith("Retirar producto", StringComparison.Ordinal) && alRetirarCategoria.Length == 1 && alRetirarCategoria[0].StartsWith("Retirar categoría", StringComparison.Ordinal)
                && Escalar("SELECT COUNT_BIG(*) FROM dbo.Productos WHERE Activo = 1 AND id = " + toalla.Id + ";") == 1
                && Escalar("SELECT COUNT_BIG(*) FROM dbo.CategoriasProducto WHERE Activa = 1 AND id = " + categoria + ";") == 1 && Escalar(retiros) == retirosAntes,
            "diálogos: " + string.Join(" / ", alRetirarProducto.Concat(alRetirarCategoria)) + ", retiros=" + (Escalar(retiros) - retirosAntes));

        long canceladas = Escalar("SELECT COUNT_BIG(*) FROM dbo.VentasCanceladas;");
        vista = AbrirVentas(ventana, contenido);
        Campo<RadioButton>(vista, "apartadoHistorial").IsChecked = true;
        Bombear();
        DataGrid historial = Campo<DataGrid>(vista, "gridVentas");
        historial.SelectedItem = historial.Items.Cast<Venta>().First(v => !v.Cancelada);
        bool confirmada = false;
        EventHandler alAbrir = null;
        alAbrir = (s, e) =>
        {
            ComponentDispatcher.EnterThreadModal -= alAbrir;
            Dispatcher.CurrentDispatcher.BeginInvoke(new Action(() =>
            {
                Window dialogo = Application.Current.Windows.Cast<Window>().Last(w => w.Title == "Cancelar venta");
                Relevar();
                Pulsar(((StackPanel)dialogo.Content).Children.OfType<StackPanel>().Last().Children.OfType<Button>().First());
                confirmada = !dialogo.IsVisible;
            }), DispatcherPriority.Normal);
        };
        ComponentDispatcher.EnterThreadModal += alAbrir;
        string[] alCancelar = PulsarEnVentas(vista, "btnCancelarVenta", false);
        string entro = SesionOperador.Actual.Usuario;
        Entrar("admin.ficha", _claveAdmin);
        Comprobar("Si entra otro operador con la confirmación de cancelar una venta abierta, no se cancela", confirmada && entro == "turno.ficha" && alCancelar.Length == 0
            && Escalar("SELECT COUNT_BIG(*) FROM dbo.VentasCanceladas;") == canceladas, "confirmada=" + confirmada + ", entró=" + entro + ", diálogos: " + string.Join(" / ", alCancelar));
    }

    // Datos ficticios para que las vistas no salgan vacías: planes, socios, cobros y visitas de este mes y del anterior.
    private static void SembrarDatosDeMuestra()
    {
        OtroPuesto(@"
DECLARE @hoy DATETIME = CAST(CAST(GETDATE() AS DATE) AS DATETIME), @op BIGINT = (SELECT TOP (1) id FROM dbo.Operadores WHERE usuario = N'admin.ficha');
INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion, activa, fechaRetiro) VALUES
(N'Estudiante', 1, 450, N'Meses', 1, NULL), (N'Semanal', 7, 180, N'Días', 1, NULL), (N'Anual', 12, 5500, N'Meses', 1, NULL), (N'Promoción de apertura', 1, 399.50, N'Meses', 0, DATEADD(DAY, -40, @hoy));
INSERT INTO dbo.Miembros (nombre, telefono, direccion, edad, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia)
SELECT s.nombre, s.telefono, N'Calle Ficticia 100', s.edad, CASE WHEN s.fin < 0 THEN N'Inactivo' ELSE N'Activo' END, DATEADD(DAY, -200, @hoy), DATEADD(DAY, s.inicio, @hoy), DATEADD(DAY, s.fin, @hoy), m.id
FROM (VALUES (N'Bruno Salgado', N'55 0000 0101', 27, -30, 0, N'Premium'), (N'Camila Ortega', N'55 0000 0102', 22, -29, 1, N'Estudiante'), (N'Diego Lozano', N'55 0000 0103', 35, -27, 3, N'Premium'),
    (N'Elena Barrios', N'55 0000 0104', 41, -100, 265, N'Anual'), (N'Fabián Cordero', N'55 0000 0105', 19, -12, 18, N'Estudiante'), (N'Gabriela Núñez', N'55 0000 0106', 30, -3, 4, N'Semanal'),
    (N'Héctor Pineda', N'55 0000 0107', 52, -60, -8, N'Premium')) AS s(nombre, telefono, edad, inicio, fin, plan_)
JOIN dbo.Membresias m ON m.nombre = s.plan_;
INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, NombreSocioHistorico, NombrePlanHistorico, MedioPago, OperadorId, OperadorUsuario)
SELECT s.idMembresia, s.id, DATEADD(MINUTE, 540 + (s.id * 37) % 90, DATEADD(DAY, -d.dias, @hoy)), m.precio, s.nombre, m.nombre, CASE WHEN s.id % 2 = 0 THEN N'Efectivo' ELSE N'Tarjeta' END, @op, N'admin.ficha'
FROM dbo.Miembros s JOIN dbo.Membresias m ON m.id = s.idMembresia CROSS JOIN (VALUES (0), (1), (2), (4), (7), (11), (16), (33)) AS d(dias)
WHERE (s.id + d.dias) % 3 = 0 OR (d.dias = 0 AND m.nombre IN (N'Premium', N'Estudiante'));
INSERT INTO dbo.Visitas (nombre, fecha, precio) VALUES (N'Visitante Uno', DATEADD(HOUR, 9, @hoy), 80), (N'Visitante Dos', DATEADD(HOUR, 8, @hoy), 80), (N'Visitante Tres', DATEADD(HOUR, -5, @hoy), 50),
(N'Visitante Cuatro', DATEADD(HOUR, -7, @hoy), 80), (N'Visitante Cinco', DATEADD(HOUR, -54, @hoy), 100), (N'Visitante Seis', DATEADD(HOUR, -56, @hoy), 80);");
    }

    // Inicio de sesión real, como LoginWindow: el servidor emite el token que Core exige al guardar (sin él rechaza la operación y
    // cierra la sesión).
    private static void IniciarSesion()
    {
        _claveAdmin = CrearOperador("admin.ficha", "Admin Ficha");
        Entrar("admin.ficha", _claveAdmin);
    }

    private static string _claveAdmin;
    // Derivar la clave tarda varios segundos en .NET Framework: una sola clave sintética para todos los operadores de la prueba.
    private static readonly string _claveComun = "Ficha#" + Guid.NewGuid().ToString("N");
    private static ClaveHashResultado _hashComun;
    // Nombre y rol de cada operador creado.
    private static readonly Dictionary<string, string[]> _operadores = new Dictionary<string, string[]>();

    private static string CrearOperador(string usuario, string nombre, string rol = "admin")
    {
        if (_hashComun == null) _hashComun = ClaveHasher.GenerarHash(_claveComun);
        ClaveHashResultado hash = _hashComun;
        _operadores[usuario] = new[] { nombre, rol };
        using (SqlConnection conn = new SqlConnection(_cs))
        using (SqlCommand cmd = new SqlCommand("INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal, claveIteraciones, claveAlgoritmo) VALUES (@u, @n, @r, @h, @s, @i, @a);", conn))
        {
            cmd.Parameters.AddWithValue("@u", usuario);
            cmd.Parameters.AddWithValue("@n", nombre);
            cmd.Parameters.AddWithValue("@r", rol);
            cmd.Parameters.AddWithValue("@h", hash.HashBase64);
            cmd.Parameters.AddWithValue("@s", hash.SalBase64);
            cmd.Parameters.AddWithValue("@i", hash.Iteraciones);
            cmd.Parameters.AddWithValue("@a", hash.Algoritmo);
            conn.Open();
            cmd.ExecuteNonQuery();
        }
        return _claveComun;
    }

    private static bool _yaSeAutentico;

    // La primera vez, como LoginWindow. Después se pide al servidor otra sesión real sin volver a derivar la clave: con cada cambio de
    // operador la prueba pasaba de los 300 s en Windows. Los inicios de sesión de los bloqueos sí pasan por la ventana.
    private static void Entrar(string usuario, string clave)
    {
        if (_yaSeAutentico)
        {
            Type tipo = typeof(SesionOperador).Assembly.GetType("Gym_System.Core.Operadores_conexion");
            object conexion = Activator.CreateInstance(tipo, Todo, null, new object[0], null);
            byte[] token = (byte[])tipo.GetMethod("AbrirSesionServidor", Todo).Invoke(conexion, new object[] { usuario, _hashComun.HashBase64 });
            if (token == null) throw new Exception("El servidor no abrió la sesión de " + usuario);
            Relevar((OperadorAutenticado)Activator.CreateInstance(typeof(OperadorAutenticado), Todo, null,
                new object[] { Escalar("SELECT id FROM dbo.Operadores WHERE usuario = N'" + usuario + "';"), usuario, _operadores[usuario][0], _operadores[usuario][1], DateTime.UtcNow, false, token }, null));
            return;
        }

        _yaSeAutentico = true;
        ResultadoAutenticacion sesion = new ServicioOperadores().Autenticar(usuario, clave);
        if (!sesion.Exito || !SesionOperador.EstaAutenticado || !(bool)typeof(OperadorAutenticado).GetProperty("TieneSesionServidor", Todo).GetValue(SesionOperador.Actual, null))
        {
            throw new Exception("No se pudo iniciar sesión: " + sesion.MensajeError);
        }
    }

    private static void ProbarFormHuella()
    {
        long id = Escalar("SELECT id FROM dbo.Miembros WHERE nombre = N'Nicolás Martínez';");
        FormHuella form = new FormHuella(id, "Nicolás Martínez", null);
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

        // El dedo de Sofía no puede quedar también a nombre de Nicolás: el lector identificaría a la primera que coincidiera.
        Completar(form, "_captura", "HUELLA_SOFIA");
        guardar.PerformClick();
        Bombear();
        Comprobar("Un dedo ya registrado con otro socio se rechaza sin guardar ni decir de quién es",
            form.Visible && estado.Text.Contains("ya está registrada con otro socio") && !estado.Text.Contains("Sof") && HuellaDe("Nicolás Martínez") == null
                && Escalar("SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE entidadId = " + id + ";") == 0, "aviso: " + estado.Text);

        // El comparador falla con una huella registrada: no se sabe si la nueva es esa, así que no se guarda.
        Func<Fmd, Fmd, CompareResult> comparador = BiometricCache.SeamComparador;
        BiometricCache.SeamComparador = (a, b) => b.Bytes.SequenceEqual(Plantilla("HUELLA_DANIELA").Bytes) ? new CompareResult(Constants.ResultCode.DP_FAILURE, 0) : comparador(a, b);
        Completar(form, "_captura", "HUELLA_NICOLAS");
        guardar.PerformClick();
        Bombear();
        Comprobar("Si no se puede comparar con una huella registrada, no guarda, lo explica y permite reintentar",
            form.Visible && estado.Text.StartsWith("No se guardó") && estado.Text.Contains("miembro #") && Campo<System.Windows.Forms.Button>(form, "ReintentarBut").Visible && HuellaDe("Nicolás Martínez") == null,
            "aviso: " + estado.Text);
        BiometricCache.SeamComparador = comparador;

        long version = BiometricCache.Version;
        guardar.PerformClick();
        Bombear();
        long guardada = Escalar("SELECT COUNT_BIG(*) FROM dbo.Miembros WHERE id = " + id + " AND huella = N'HUELLA_NICOLAS';");
        long auditada = Escalar("SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'SOCIO_REGISTRAR_HUELLA' AND entidadId = " + id + ";");
        Comprobar("Con la captura completa guarda, audita, invalida la caché biométrica y cierra",
            form.DialogResult == System.Windows.Forms.DialogResult.OK && guardada == 1 && auditada == 1 && BiometricCache.Version > version && BiometricCache.NecesitaRecarga,
            "resultado=" + form.DialogResult + ", guardada=" + guardada + ", auditada=" + auditada + ", aviso=" + estado.Text);
        if (!form.IsDisposed) form.Dispose();
    }

    private static void ProbarAltaHuellaRepetida()
    {
        using (FormAgregar form = new FormAgregar())
        {
            form.Show();
            Campo<System.Windows.Forms.TextBox>(form, "NombreText").Text = "Socio Alta Ficha";
            Campo<System.Windows.Forms.TextBox>(form, "TelefonoText").Text = "5550008100";
            Campo<System.Windows.Forms.TextBox>(form, "DireccionText").Text = "Calle Prueba 81";
            Campo<System.Windows.Forms.TextBox>(form, "EdadText").Text = "30";
            Campo<System.Windows.Forms.Button>(form, "ContinuarBut").PerformClick();
            Bombear();
            System.Windows.Forms.Button aceptar = Campo<System.Windows.Forms.Button>(form, "AceptarBut");
            System.Windows.Forms.Label estado = Campo<System.Windows.Forms.Label>(form, "lblEstadoGuardado");
            Completar(form, "Huella", "HUELLA_SOFIA");
            aceptar.PerformClick();
            Bombear();
            bool rechazada = form.Visible && estado.Text.Contains("ya está registrada con otro socio") && Escalar("SELECT COUNT_BIG(*) FROM dbo.Miembros WHERE nombre = N'Socio Alta Ficha';") == 0;
            string aviso = estado.Text;
            Completar(form, "Huella", "HUELLA_ALTA");
            aceptar.PerformClick();
            Bombear();
            Comprobar("El alta también rechaza un dedo ya registrado, conserva los datos y se completa con otro dedo",
                rechazada && HuellaDe("Socio Alta Ficha") == "HUELLA_ALTA", "aviso: " + aviso + "; después: " + estado.Text);
        }
    }

    private static void ProbarConfirmacionObsoleta()
    {
        long id = Escalar("SELECT id FROM dbo.Miembros WHERE nombre = N'Daniela Uribe';");
        using (FormHuella form = new FormHuella(id, "Daniela Uribe", new HuellaMiembro_conexion().ObtenerMarca(id)))
        {
            form.Show();
            Bombear();
            int preguntas = 0;
            bool respuesta = false;
            Func<bool> preguntar = () => { preguntas++; return respuesta; };
            typeof(FormHuella).GetProperty("PreguntarReemplazo", Todo).SetValue(form, preguntar, null);
            System.Windows.Forms.Button guardar = Campo<System.Windows.Forms.Button>(form, "GuardarBut");

            // Se confirmó reemplazar HUELLA_DANIELA, pero otro puesto guardó otra mientras se capturaba.
            OtroPuesto("UPDATE dbo.Miembros SET huella = N'HUELLA_DANIELA_OTRO' WHERE id = " + id + ";");
            Completar(form, "_captura", "HUELLA_DANIELA_NUEVA");
            guardar.PerformClick();
            Bombear();
            bool conservada = preguntas == 1 && form.Visible && HuellaDe("Daniela Uribe") == "HUELLA_DANIELA_OTRO";
            respuesta = true;
            guardar.PerformClick();
            Bombear();
            Comprobar("Si la huella confirmada cambió en otro puesto, vuelve a preguntar y solo la reemplaza si se confirma otra vez",
                conservada && preguntas == 2 && form.DialogResult == System.Windows.Forms.DialogResult.OK && HuellaDe("Daniela Uribe") == "HUELLA_DANIELA_NUEVA",
                "conservada=" + conservada + ", preguntas=" + preguntas + ", huella=" + HuellaDe("Daniela Uribe"));
        }
    }

    // ---------- Relevo de operador en mitad de una acción (#122) ----------

    private static OperadorAutenticado _turnoSiguiente;
    private static string _claveTurno;
    // Usuario y clave con los que se inicia sesión en la ventana real tras un bloqueo. Mientras tanto la prueba no cierra ninguna otra ventana.
    private static string[] _entrarComo;
    // Lo que abre la sesión de quien entra cuando la ventana de inicio de sesión ya está a la vista, sin derivar otra vez la clave.
    private static Action _alVerInicioDeSesion;
    // Pulsa «Cerrar app» en el inicio de sesión.
    private static bool _cerrarDesdeLogin;
    // Lo que tardó en responder el último envío de credenciales en la ventana real.
    private static long _msIngresar;
    // Lo que ocurre con el siguiente aviso abierto, en vez de aceptarlo.
    private static Action _conAvisoAbierto;

    // Quien entra: una sesión real del servidor, abierta antes para que pueda empezar en el punto exacto de cada caso.
    private static void PrepararRelevo()
    {
        if (_turnoSiguiente != null) return;
        _claveTurno = CrearOperador("turno.ficha", "Turno Ficha");
        Entrar("turno.ficha", _claveTurno);
        _turnoSiguiente = SesionOperador.Actual;
        Entrar("admin.ficha", _claveAdmin);
    }

    private static void Relevar() { Relevar(_turnoSiguiente); }

    private static void Relevar(OperadorAutenticado entra) { typeof(SesionOperador).GetMethod("Iniciar", Todo).Invoke(null, new object[] { entra, null, false }); }

    // El botón «Bloquear» de la aplicación. Devuelve si, sin atender ningún mensaje, ya no hay sesión ni ventanas a la vista.
    private static bool Bloquear()
    {
        Window ventana = Application.Current.MainWindow;
        typeof(MainWindow).GetMethod("bloquearButton_Click", Todo).Invoke(ventana, new object[] { ventana, new RoutedEventArgs() });
        return !SesionOperador.EstaAutenticado && !Application.Current.Windows.Cast<Window>().Any(w => w.IsVisible);
    }

    // Sin clave, la sesión se abre sin derivarla.
    private static string[] BloquearYEntrar(string usuario, string clave)
    {
        int previos = DialogosPrevios();
        if (clave == null) _alVerInicioDeSesion = () => Entrar(usuario, null);
        else _entrarComo = new[] { usuario, clave };
        Bloquear();
        Esperar(() => SesionOperador.EstaAutenticado && (_entrarComo == null || SesionOperador.Actual.Usuario == _entrarComo[0]) && Application.Current.MainWindow.IsVisible);
        _entrarComo = null;
        return TomarDialogos(previos).Where(d => d.StartsWith("Entrada por revisar", StringComparison.Ordinal)).ToArray();
    }

    private static int DialogosPrevios() { lock (Dialogos) return Dialogos.Count; }

    private static string[] TomarDialogos(int previos)
    {
        lock (Dialogos)
        {
            string[] nuevos = Dialogos.Skip(previos).ToArray();
            Dialogos.RemoveRange(previos, nuevos.Length);
            return nuevos;
        }
    }

    // Pulsa la acción de una fila, entra otro operador con la pregunta abierta y se responde «Sí».
    private static string[] ConfirmarConRelevo(object vista, string manejador, DataRowView fila)
    {
        PrepararRelevo();
        int previos = DialogosPrevios();
        _conPreguntaAbierta = Relevar;
        _responderSi = true;
        try { vista.GetType().GetMethod(manejador, Todo).Invoke(vista, new object[] { new Button { DataContext = fila }, new RoutedEventArgs() }); }
        finally { _responderSi = false; }
        Bombear();
        bool relevado = _conPreguntaAbierta == null && SesionOperador.Actual.Usuario == "turno.ficha";
        _conPreguntaAbierta = null;
        string[] avisos = TomarDialogos(previos);
        Entrar("admin.ficha", _claveAdmin);
        return relevado ? avisos : new[] { "no hubo relevo" };
    }

    private static void ProbarHuellaConRelevo()
    {
        PrepararRelevo();
        long id = Escalar("SELECT id FROM dbo.Miembros WHERE nombre = N'Daniela Uribe';");
        string antes = HuellaDe("Daniela Uribe");
        int previos = DialogosPrevios();
        using (FormHuella form = new FormHuella(id, "Daniela Uribe", "la que había al confirmar"))
        {
            form.Show();
            Bombear();
            Func<bool> relevarYConfirmar = () => { Relevar(); return true; };
            typeof(FormHuella).GetProperty("PreguntarReemplazo", Todo).SetValue(form, relevarYConfirmar, null);
            Completar(form, "_captura", "HUELLA_RELEVO");
            Campo<System.Windows.Forms.Button>(form, "GuardarBut").PerformClick();
            Bombear();
            string[] avisos = TomarDialogos(previos);
            Comprobar("Si entra otro operador con la pregunta de la huella cambiada abierta, «Sí» no la guarda y se avisa (#122)",
                avisos.Length == 1 && avisos[0].Contains("No se guardó la huella: la sesión cambió") && HuellaDe("Daniela Uribe") == antes && form.DialogResult != System.Windows.Forms.DialogResult.OK,
                "huella=" + HuellaDe("Daniela Uribe") + ", diálogos: " + string.Join(" / ", avisos));
        }
        Entrar("admin.ficha", _claveAdmin);
    }

    // La entrada se registra en segundo plano: con la sesión retenida, ese hilo no puede leerla hasta que ya entró otro operador.
    private static void ProbarRelevoEnAcceso()
    {
        PrepararRelevo();
        long id = Escalar("INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia) SELECT N'Rita Relevo', N'Activo', GETDATE(), DATEADD(DAY, -5, GETDATE()), DATEADD(DAY, 60, GETDATE()), id FROM dbo.Membresias WHERE nombre = N'Premium'; SELECT CAST(SCOPE_IDENTITY() AS BIGINT);");
        Func<long> entradas = () => Escalar("SELECT COUNT_BIG(*) FROM dbo.Asistencias WHERE IdMiembro = " + id + ";");
        Action<SistemaAcceso> manual = a =>
        {
            Campo<TextBox>(a, "txtManualSocioId").Text = id.ToString(CultureInfo.InvariantCulture);
            Campo<TextBox>(a, "txtManualMotivo").Text = "Lector sin respuesta";
            Pulsar(Campo<Button>(a, "btnRegistrarManual"));
        };
        Func<string, Action<SistemaAcceso>> trasCobro = origen => a =>
            typeof(SistemaAcceso).GetMethod("RegistrarEntradaTrasCobro", Todo).Invoke(a, new object[] { id, origen, SesionOperador.Generacion });

        string[] nombres = { "manual", "tras cobro con huella", "tras cobro manual" };
        Action<SistemaAcceso>[] acciones = { manual, trasCobro(OrigenAsistencia.Huella), trasCobro(OrigenAsistencia.Manual) };
        List<string> fallos = new List<string>();
        string detalle = "";
        for (int i = 0; i < acciones.Length; i++)
        {
            // En la aplicación el bloqueo ya cerró la ventana cuando entra otro; la segunda vuelta la deja abierta para ver la tarjeta.
            foreach (bool cerrada in new[] { true, false })
            {
                SistemaAcceso acceso = new SistemaAcceso();
                acceso.Show();
                Bombear();
                int previos = DialogosPrevios();
                lock (typeof(SesionOperador).GetField("_sync", Todo).GetValue(null))
                {
                    acciones[i](acceso);
                    Relevar();
                }
                if (cerrada) acceso.Close();
                Esperar(() => DialogosPrevios() > previos);
                string[] avisos = TomarDialogos(previos);
                string enVentana = Campo<TextBlock>(acceso, "txtMotivoDecision").Text;
                if (avisos.Length != 1 || !avisos[0].Contains("socio " + id) || !avisos[0].Contains("NO quedó registrada") || entradas() != 0 || (!cerrada && !enVentana.Contains("No se registró la entrada")))
                    fallos.Add(nombres[i] + (cerrada ? " (cerrada)" : "") + ": entradas=" + entradas() + ", ventana=" + enVentana + ", diálogos=" + string.Join(" / ", avisos));
                detalle = string.Join(" / ", avisos);
                if (!cerrada) acceso.Close();
                Entrar("admin.ficha", _claveAdmin);
            }
        }
        Comprobar("Si entra otro operador antes de registrarse una entrada manual o tras un cobro, no queda a su nombre y se avisa de que no quedó, con la pantalla ya cerrada o abierta (#122)",
            fallos.Count == 0, fallos.Count == 0 ? detalle : string.Join(" | ", fallos));

        // El detalle solo lo ve quien tiene el permiso de esa operación; hasta entonces no se pierde.
        {
            string claveRecepcion = CrearOperador("recepcion.ficha", "Recepción Ficha", "recepcion");
            Entrar("recepcion.ficha", claveRecepcion);
            OperadorAutenticado recepcion = SesionOperador.Actual;
            Entrar("admin.ficha", _claveAdmin);
            // Un aviso reservado a administración. La operación que lo pide hoy es interna: se registra directamente.
            int previos = DialogosPrevios();
            Relevar(recepcion);
            typeof(MainWindow).GetMethod("RegistrarAvisoTrasLogin", Todo).Invoke(null, new object[] { PermisoOperacion.CargarAsistenciaContingencia, "La entrada de contingencia del socio " + id + " NO quedó registrada." });
            Esperar(() => DialogosPrevios() > previos);
            string[] sinPermiso = TomarDialogos(previos).Concat(BloquearYEntrar("recepcion.ficha", claveRecepcion)).ToArray();
            // Con el detalle a la vista, sin aceptar, se bloquea y entra recepción.
            bool oculto = false;
            _conAvisoAbierto = () =>
            {
                _entrarComo = new[] { "recepcion.ficha", claveRecepcion };
                oculto = Bloquear();
            };
            string[] sinAceptar = BloquearYEntrar("admin.ficha", _claveAdmin);
            // Primero lo cierra con la X, que no cuenta como leído (#125).
            bool cerradoConX = false;
            _conAvisoAbierto = () =>
            {
                Window aviso = Application.Current.Windows.Cast<Window>().First(w => w.Title == "Entrada por revisar" && w.IsVisible);
                aviso.Close();
                cerradoConX = !aviso.IsVisible;
            };
            string[] conX = BloquearYEntrar("admin.ficha", null);
            string[] conPermiso = BloquearYEntrar("admin.ficha", _claveAdmin), despues = BloquearYEntrar("admin.ficha", _claveAdmin);
            Func<string, bool> sinDatos = d => d.Contains("no puede ver el detalle") && !d.Contains("socio") && !d.Contains("contingencia") && !d.Any(char.IsDigit);
            string contingenciaPerdida = "La entrada de contingencia del socio " + id;
            Comprobar("Quien no tiene permiso ve un aviso sin datos de la contingencia perdida; el detalle espera a quien sí lo tiene y, aceptado, no se repite (#122)",
                sinPermiso.Length == 2 && sinPermiso.All(sinDatos) && conPermiso.Length == 1 && conPermiso[0].Contains(contingenciaPerdida) && despues.Length == 0,
                "sin permiso: " + string.Join(" / ", sinPermiso) + "; con permiso: " + string.Join(" / ", conPermiso) + "; después: " + string.Join(" / ", despues));
            Comprobar("Cerrar «Entrada por revisar» con la X no cuenta como leída: no insiste en esa sesión y vuelve a salir en la siguiente (#125)",
                cerradoConX && conX.Length == 1 && conX[0].Contains(contingenciaPerdida) && conPermiso.Length == 1 && conPermiso[0].Contains(contingenciaPerdida),
                "cerrado=" + cerradoConX + ", con la X: " + string.Join(" / ", conX) + "; en la sesión siguiente: " + string.Join(" / ", conPermiso));
            Comprobar("Bloquear con el detalle a la vista lo oculta; quien entra sin permiso no lo ve y vuelve a mostrarse a quien sí lo tiene (#122)",
                oculto && sinAceptar.Length == 2 && sinAceptar[0].Contains(contingenciaPerdida) && sinDatos(sinAceptar[1]) && conPermiso.Length == 1 && conPermiso[0].Contains(contingenciaPerdida),
                "oculto=" + oculto + ", al bloquear y entrar otro: " + string.Join(" / ", sinAceptar));
        }

        foreach (string estado in new[] { "en curso", "incierto", "confirmado" }) ProbarBloqueoConCobro(estado);
        ProbarMensajeSinSesion(id);

        // Ya confirmada en SQL cuando ocurre el relevo, pero sin mostrarse todavía: no se da por perdida.
        {
            SistemaAcceso acceso = new SistemaAcceso();
            acceso.Show();
            Bombear();
            int previos = DialogosPrevios();
            manual(acceso);
            System.Diagnostics.Stopwatch reloj = System.Diagnostics.Stopwatch.StartNew();
            while (entradas() == 0 && reloj.ElapsedMilliseconds < 8000) Thread.Sleep(20);
            Relevar();
            acceso.Close();
            Esperar(() => Campo<Button>(acceso, "btnRegistrarManual").IsEnabled);
            string[] avisos = TomarDialogos(previos);
            Entrar("admin.ficha", _claveAdmin);
            Comprobar("Una entrada ya registrada antes del relevo no se anuncia como perdida y sigue a nombre de quien la pidió (#122)",
                Campo<Button>(acceso, "btnRegistrarManual").IsEnabled && avisos.Length == 0 && entradas() == 1 && Escalar("SELECT COUNT_BIG(*) FROM dbo.Asistencias WHERE IdMiembro = " + id + " AND OperadorUsuario = N'admin.ficha';") == 1,
                "entradas=" + entradas() + ", avisos: " + string.Join(" / ", avisos));
        }

        // Con la conexión perdida al confirmar no se sabe si quedó: no se afirma que no.
        ResultadoAcceso incierto = ResultadoAcceso.NoDisponible(id, OrigenAsistencia.Manual, new TimeoutException());
        string sinConfirmar = (string)typeof(SistemaAcceso).GetMethod("AvisoTrasRelevo", Todo).Invoke(null, new object[] { "La entrada", System.Threading.Tasks.Task.FromResult(incierto), "Compruébalo." });
        Comprobar("Si además falló la conexión, el aviso dice que quedó sin confirmar, no que no quedó (#122)", sinConfirmar.Contains("sin confirmar") && !sinConfirmar.Contains("NO quedó"), sinConfirmar);
    }

    // «Cobrar y dejar pasar» cobrado de verdad en la vista táctil; con el cobro en ese estado se pulsa «Bloquear» y entra otro operador.
    private static void ProbarBloqueoConCobro(string estado)
    {
        long id = Escalar("INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro) VALUES (N'Cobro " + estado + "', N'Sin Membresía', GETDATE()); SELECT CAST(SCOPE_IDENTITY() AS BIGINT);");
        SistemaAcceso acceso = new SistemaAcceso();
        acceso.Show();
        Bombear();
        int previos = DialogosPrevios();
        bool alcanzado = false, bloqueada = false;
        PagoButWindow cobro = null;
        Func<PagoButWindow, string> estadoDe = v => Convert.ToString(typeof(CoordinadorEstadoCobro).GetProperty("EstadoActual").GetValue(Campo<object>(v, "_coordinador"), null));
        using (SqlConnection otroPuesto = new SqlConnection(_cs))
        {
            otroPuesto.Open();
            SqlTransaction retencion = null;
            EventHandler alAbrirCobro = null;
            alAbrirCobro = (s, e) =>
            {
                ComponentDispatcher.EnterThreadModal -= alAbrirCobro;
                Dispatcher.CurrentDispatcher.BeginInvoke(new Action(() =>
                {
                    cobro = Application.Current.Windows.OfType<PagoButWindow>().Last();
                    Bombear();
                    Pulsar(Descendientes<Button>(Campo<ItemsControl>(cobro, "icTactilPlanes")).First(b => b.Tag is Membresias_agregar && ((Membresias_agregar)b.Tag).Nombre == "Premium"));
                    Bombear();
                    Pulsar(Descendientes<Button>(Campo<ItemsControl>(cobro, "icTactilMedios")).First(b => Equals(b.Tag, "Efectivo")));
                    Bombear();
                    Pulsar(Descendientes<Button>(Campo<StackPanel>(cobro, "panelEfectivo")).First(b => Equals(b.Tag, "E")));
                    Bombear();
                    Pulsar(Campo<Button>(cobro, "btnTactilCobrar"));
                    Esperar(() => Campo<Border>(cobro, "tactilResumen").IsVisible);
                    if (estado == "en curso")
                    {
                        // Otro puesto está leyendo dbo.Pagos: se puede consultar, pero el cobro espera para escribir.
                        retencion = otroPuesto.BeginTransaction();
                        using (SqlCommand cmd = new SqlCommand("SELECT COUNT(*) FROM dbo.Pagos WITH (TABLOCK, HOLDLOCK);", otroPuesto, retencion)) cmd.ExecuteScalar();
                    }
                    if (estado == "incierto") Escalar("ALTER TABLE dbo.Pagos WITH NOCHECK ADD CONSTRAINT CK_PruebaIncierto CHECK (IdMiembro <> " + id + "); SELECT CAST(1 AS BIGINT);");
                    Pulsar(Campo<Button>(cobro, "btnTactilConfirmar"));
                    Func<bool> esperandoSql = () => Escalar("SELECT COUNT_BIG(*) FROM sys.dm_exec_requests WHERE blocking_session_id <> 0;") > 0;
                    string buscado = estado == "en curso" ? "EnCurso" : estado == "incierto" ? "ResultadoIncierto" : "Confirmado";
                    Esperar(() => estadoDe(cobro) == buscado && (estado != "en curso" || esperandoSql()));
                    alcanzado = estadoDe(cobro) == buscado && (estado != "en curso" || esperandoSql());
                    bloqueada = Bloquear();
                }), DispatcherPriority.Normal);
            };
            _entrarComo = new[] { "turno.ficha", _claveTurno };
            ComponentDispatcher.EnterThreadModal += alAbrirCobro;
            try
            {
                typeof(SistemaAcceso).GetMethod("AbrirCobro", Todo).Invoke(acceso, new object[] { id, true, OrigenAsistencia.Manual });
            }
            finally
            {
                ComponentDispatcher.EnterThreadModal -= alAbrirCobro;
                // El cobro en curso termina cuando ya entró el otro operador.
                Esperar(() => SesionOperador.EstaAutenticado && Application.Current.MainWindow.IsVisible);
                if (retencion != null) retencion.Rollback();
                if (estado == "incierto") Escalar("ALTER TABLE dbo.Pagos DROP CONSTRAINT CK_PruebaIncierto; SELECT CAST(1 AS BIGINT);");
            }
        }
        Esperar(() => SesionOperador.EstaAutenticado && Application.Current.MainWindow.IsVisible && !(bool)typeof(PagoButWindow).GetField("_cobroEnCurso", Todo).GetValue(cobro));
        _entrarComo = null;
        string[] dialogos = TomarDialogos(previos), avisos = dialogos.Where(d => d.StartsWith("Entrada por revisar", StringComparison.Ordinal)).ToArray();
        string entro = SesionOperador.Actual.Usuario;
        Entrar("admin.ficha", _claveAdmin);
        PagoButWindow reabierto = new PagoButWindow(id, true);
        string alReabrir = estadoDe(reabierto);
        reabierto.Close();
        long pagos = Escalar("SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE IdMiembro = " + id + ";"), entradas = Escalar("SELECT COUNT_BIG(*) FROM dbo.Asistencias WHERE IdMiembro = " + id + ";");
        Comprobar("Con el cobro " + estado + ", «Bloquear» cierra la sesión y oculta todo; quien entra solo ve el aviso de que la entrada no quedó registrada, y el cobro sin resolver espera al reabrirlo (#122)",
            alcanzado && bloqueada && entro == "turno.ficha" && dialogos.Length == 1 && pagos == (estado == "confirmado" ? 1 : 0) && entradas == 0 && alReabrir == (estado == "confirmado" ? "Seleccion" : "ResultadoIncierto")
                && avisos.Length == 1 && avisos[0].Contains("El cobro del socio " + id + (estado == "confirmado" ? " quedó confirmado" : " estaba sin confirmar")) && avisos[0].Contains("NO quedó registrada"),
            "alcanzado=" + alcanzado + ", bloqueada=" + bloqueada + ", entró=" + entro + ", pagos=" + pagos + ", entradas=" + entradas + ", al reabrir=" + alReabrir + ", diálogos: " + string.Join(" / ", dialogos));
    }

    // ---------- Bloqueo con cuadros de mensaje abiertos y con SQL detenido (#125) ----------

    // Pulsa «Bloquear» con el mensaje que abre la acción a la vista y entra otro operador. Devuelve qué falló; vacío si nada.
    private static string BloquearConMensaje(Action abrir, Action alVerLogin = null)
    {
        PrepararRelevo();
        const string denegadas = "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'PERMISO_DENEGADO';";
        long denegadasAntes = Escalar(denegadas);
        int previos = DialogosPrevios();
        bool oculto = false, terminado = false, terminoAntesDeEntrar = false;
        string error = null;
        _alVerInicioDeSesion = () =>
        {
            terminoAntesDeEntrar = terminado && !HayCuadros();
            if (alVerLogin != null) alVerLogin();
            Relevar();
        };
        _conMensajeAbierto = () => oculto = Bloquear() && !HayCuadros();
        // Si el bloqueo no los cierra, el vigía responde «Sí».
        _responderSi = true;
        try { abrir(); }
        catch (Exception ex) { error = ex.GetBaseException().Message; }
        terminado = true;
        Esperar(() => _alVerInicioDeSesion == null && SesionOperador.EstaAutenticado && Application.Current.MainWindow.IsVisible);
        _responderSi = false;
        _conMensajeAbierto = null;
        string entro = SesionOperador.Actual == null ? "nadie" : SesionOperador.Actual.Usuario;
        string[] dialogos = TomarDialogos(previos);
        long sinSesion = Escalar(denegadas) - denegadasAntes;
        Entrar("admin.ficha", _claveAdmin);
        return oculto && terminoAntesDeEntrar && error == null && entro == "turno.ficha" && dialogos.Length == 1 && sinSesion == 0 ? ""
            : "oculto=" + oculto + ", terminó antes de entrar otro=" + terminoAntesDeEntrar + ", error=" + error + ", entró=" + entro + ", operaciones sin sesión=" + sinSesion + ", diálogos: " + string.Join(" / ", dialogos);
    }

    private static bool HayCuadros() { return CuadrosVisibles() > 0; }

    private static int CuadrosVisibles()
    {
        int total = 0;
        EnumWindows((h, p) =>
        {
            uint pid;
            GetWindowThreadProcessId(h, out pid);
            StringBuilder clase = new StringBuilder(64);
            GetClassName(h, clase, 64);
            if (pid == GetCurrentProcessId() && clase.ToString() == "#32770" && IsWindowVisible(h)) total++;
            return true;
        }, IntPtr.Zero);
        return total;
    }

    // «Guardar» con la sesión cambiada o revocada: el formulario dice que no se guardó, no ofrece reintentar y el bloqueo lo cierra (#111).
    private static void ProbarGuardarSocioSinSesion()
    {
        const string sinGuardar = "SELECT COUNT_BIG(*) FROM dbo.Miembros WHERE nombre = N'Socio Sin Sesion' OR telefono = N'5550000111';";
        List<string> avisos = new List<string>();
        Func<System.Windows.Forms.Form, string> estado = form =>
        {
            string texto = Campo<System.Windows.Forms.Label>(form, "lblEstadoGuardado").Text;
            avisos.Add(texto);
            bool claro = texto.StartsWith("No se guardó") && texto.Contains("volver a capturar") && !texto.Contains("Verifique") && !Campo<System.Windows.Forms.Button>(form, "ReintentarBut").Visible;
            return claro && Escalar(sinGuardar) == 0 ? "" : "mal";
        };
        Action revocar = () => OtroPuesto("UPDATE dbo.SesionesOperador SET CerradaUtc = SYSUTCDATETIME() WHERE TokenHash = 0x" + BitConverter.ToString(HashSesionActual()).Replace("-", "") + ";");

        string alta, edicion;
        using (FormAgregar form = AltaCompleta())
        {
            // La misma cuenta abre otra sesión después de pulsar «Guardar» y antes de escribir.
            Completar(form, "Huella", "HUELLA_SIN_SESION");
            Func<Fmd, string> relevar = f => { Entrar("admin.ficha", _claveAdmin); return "HUELLA_SIN_SESION"; };
            typeof(FormAgregar).GetProperty("SerializarPlantilla", Todo).SetValue(form, relevar, null);
            Campo<System.Windows.Forms.Button>(form, "AceptarBut").PerformClick();
            alta = estado(form);
        }

        using (FormEditar form = new FormEditar(Escalar("SELECT id FROM dbo.Miembros WHERE nombre = N'Irene Valdés';")))
        {
            form.Show();
            Campo<System.Windows.Forms.TextBox>(form, "TelefonoText").Text = "5550000111";
            revocar();
            Campo<System.Windows.Forms.Button>(form, "ContinuarBut").PerformClick();
            edicion = estado(form);
            // Con otra sesión ya abierta, el bloqueo pendiente no llega a empezar.
            Entrar("admin.ficha", _claveAdmin);
        }

        string revocada;
        bool cerrada;
        using (FormAgregar form = AltaCompleta())
        {
            revocar();
            Campo<System.Windows.Forms.Button>(form, "AceptarBut").PerformClick();
            revocada = estado(form);
            bool visibleAlEntrar = true;
            _alVerInicioDeSesion = () => { visibleAlEntrar = form.Visible; Entrar("admin.ficha", _claveAdmin); };
            Esperar(() => _alVerInicioDeSesion == null && SesionOperador.EstaAutenticado && Application.Current.MainWindow.IsVisible);
            cerrada = !visibleAlEntrar && !form.Visible;
        }

        Comprobar("Si la sesión cambió o se revocó, el alta y la edición dicen que no se guardó y que hay que volver a capturar, sin ofrecer reintentar, y el bloqueo cierra el aviso (#111)",
            alta + edicion + revocada == "" && cerrada, "alta con otra sesión de la misma cuenta=" + alta + ", edición=" + edicion + ", alta revocada=" + revocada + ", cerrada al bloquear=" + cerrada + ", avisos: " + string.Join(" / ", avisos));
    }

    private static FormAgregar AltaCompleta()
    {
        FormAgregar form = new FormAgregar();
        form.Show();
        Campo<System.Windows.Forms.TextBox>(form, "NombreText").Text = "Socio Sin Sesion";
        Campo<System.Windows.Forms.TextBox>(form, "TelefonoText").Text = "5550000111";
        Campo<System.Windows.Forms.TextBox>(form, "DireccionText").Text = "Calle 111";
        Campo<System.Windows.Forms.TextBox>(form, "EdadText").Text = "30";
        Campo<System.Windows.Forms.Button>(form, "ContinuarBut").PerformClick();
        return form;
    }

    private static void ProbarBloqueoConMensajes()
    {
        PrepararRelevo();
        ProbarGuardarSocioSinSesion();
        ProbarBloquearPantalla();
        ProbarRespuestasAlBloquear();
        ProbarBloqueoConSqlDetenido();
        ProbarIngresoConRevocacionEnCurso();
        ProbarImpresionTrasBloqueo();

        // Lo que sigue a cada mensaje: recargar la lista, y mostrar una ventana que avisó antes de abrirse y que el bloqueo ya cerró.
        MiembrosView vista = new MiembrosView();
        DataRowView fila = Fila(Campo<DataGrid>(vista, "membersDataGrid"), "Sofía Ramírez");
        Action<string> pulsar = manejador => typeof(MiembrosView).GetMethod(manejador, Todo).Invoke(vista, new object[] { new Button { DataContext = fila }, new RoutedEventArgs() });
        string alRecargar = BloquearConMensaje(() => pulsar("ActualizarEstados_Click"));
        string alAbrir;
        Escalar("EXEC sp_rename N'dbo.Membresias', N'MembresiasPrueba'; SELECT CAST(1 AS BIGINT);");
        // También al volver a Inicio faltaría la tabla: se repone en cuanto se ve el inicio de sesión.
        Action reponer = () => Escalar("IF OBJECT_ID(N'dbo.MembresiasPrueba') IS NOT NULL EXEC sp_rename N'dbo.MembresiasPrueba', N'Membresias'; SELECT CAST(1 AS BIGINT);");
        try { alAbrir = BloquearConMensaje(() => pulsar("payButton_Click"), reponer); }
        finally { reponer(); }
        Comprobar("Lo que sigue a un mensaje cerrado por el bloqueo no actúa sin sesión: ni recarga, ni falla al mostrar una ventana ya cerrada, ni abre otro mensaje (#125)",
            alRecargar == "" && alAbrir == "", "al recargar: " + alRecargar + "; al abrir el cobro: " + alAbrir);
    }

    // «Bloquear pantalla» no abre otra ventana: conserva lo que se estaba escribiendo. El panel solo vuelve iniciando sesión, también si
    // la pantalla se cierra por otra vía (Alt+F4). Sin bloquear, cerrarla no pide nada.
    private static void ProbarBloquearPantalla()
    {
        MainWindow panel = (MainWindow)Application.Current.MainWindow;
        Func<SistemaAcceso> abrir = () =>
        {
            typeof(MainWindow).GetMethod("acessoButton_Click", Todo).Invoke(panel, new object[] { panel, new RoutedEventArgs() });
            Bombear();
            return Application.Current.Windows.OfType<SistemaAcceso>().Single(w => w.IsVisible);
        };
        SistemaAcceso libre = abrir();
        bool conBoton = Campo<Button>(libre, "btnBloquearPantalla").IsVisible && !Campo<Button>(libre, "btnSalirModoAcceso").IsVisible;
        libre.Close();
        Bombear();
        bool sinPedir = panel.IsVisible && SesionOperador.EstaAutenticado && SesionOperador.Actual.Usuario == "admin.ficha";

        List<string> fallos = new List<string>();
        foreach (bool conSalir in new[] { true, false })
        {
            SistemaAcceso acceso = abrir();
            Campo<TextBox>(acceso, "txtManualMotivo").Text = "A medio escribir";
            Pulsar(Campo<Button>(acceso, "btnBloquearPantalla"));
            Bombear();
            bool bloqueada = !panel.IsVisible && acceso.IsVisible && acceso.WindowState == WindowState.Maximized && acceso.WindowStyle == WindowStyle.None && SesionOperador.EstaAutenticado
                && !Campo<Button>(acceso, "btnBloquearPantalla").IsVisible && Dentro(Campo<Button>(acceso, "btnSalirModoAcceso"), acceso)
                && Application.Current.Windows.OfType<SistemaAcceso>().Count(w => w.IsVisible) == 1 && Campo<TextBox>(acceso, "txtManualMotivo").Text == "A medio escribir";
            _entrarComo = new[] { "turno.ficha", _claveTurno };
            if (conSalir) Pulsar(Campo<Button>(acceso, "btnSalirModoAcceso"));
            else acceso.Close();
            bool panelOculto = !panel.IsVisible && !SesionOperador.EstaAutenticado;
            Esperar(() => SesionOperador.EstaAutenticado && SesionOperador.Actual.Usuario == "turno.ficha" && panel.IsVisible);
            _entrarComo = null;
            if (!bloqueada || !panelOculto || !panel.IsVisible) fallos.Add((conSalir ? "Salir" : "cerrar") + ": bloqueada=" + bloqueada + ", panel oculto hasta entrar=" + panelOculto + ", vuelve=" + panel.IsVisible);
            Entrar("admin.ficha", _claveAdmin);
        }
        Comprobar("«Bloquear pantalla» deja el sistema de acceso a pantalla completa sin perder lo escrito y oculta el panel hasta iniciar sesión, también al cerrarla; sin bloquear, se cierra sin pedir nada",
            conBoton && sinPedir && fallos.Count == 0, "botón=" + conBoton + ", cierra sin pedir=" + sinPedir + ", " + string.Join(" | ", fallos));
    }

    // Varios cuadros a la vez, de WPF y de WinForms: cada uno se abre desde el bucle del anterior. Con el último a la vista se bloquea.
    private static void ProbarRespuestasAlBloquear()
    {
        Func<string>[] cuadros =
        {
            () => MessageBox.Show("¿Seguro?", "Sí o no", MessageBoxButton.YesNo).ToString(),
            () => MessageBox.Show("¿Seguro?", "Aceptar o cancelar", MessageBoxButton.OKCancel).ToString(),
            () => MessageBox.Show("¿Seguro?", "Sí, no o cancelar", MessageBoxButton.YesNoCancel).ToString(),
            () => System.Windows.Forms.MessageBox.Show("¿Seguro?", "WinForms", System.Windows.Forms.MessageBoxButtons.YesNo).ToString(),
            () => MessageBox.Show("Referencia sintética", "Informativo", MessageBoxButton.OK) == MessageBoxResult.Yes ? "Yes" : "cerrado"
        };
        string[] respuestas = new string[cuadros.Length];
        bool oculto = false, tardioAntesDeEntrar = false;
        int abiertos = 0, vistos = 0;
        _vigilar = false;
        // Si algo no avanza, vuelve a responderlos el vigía: 8 s desde el bloqueo. Abrirlos todos puede tardar más en un equipo lento.
        System.Threading.Timer rescate = new System.Threading.Timer(o => _vigilar = true, null, 40000, Timeout.Infinite);
        _alVerInicioDeSesion = () =>
        {
            tardioAntesDeEntrar = respuestas.All(r => r != null) && abiertos == cuadros.Length + 1 && !HayCuadros();
            Relevar();
        };
        Action paso = null;
        // Un temporizador por paso: el de un paso que abre un cuadro no vuelve a sonar hasta que ese cuadro se cierra.
        Action siguiente = () =>
        {
            DispatcherTimer turno = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(30) };
            turno.Tick += (s, e) => { turno.Stop(); paso(); };
            turno.Start();
        };
        paso = () =>
        {
            if (CuadrosVisibles() < abiertos) { siguiente(); return; }
            if (abiertos < cuadros.Length)
            {
                int i = abiertos++;
                siguiente();
                respuestas[i] = cuadros[i]();
                return;
            }

            vistos = CuadrosVisibles();
            // Este llega después de bloquear y antes del inicio de sesión.
            Dispatcher.CurrentDispatcher.BeginInvoke(new Action(() => { MessageBox.Show("Llega tarde", "Tardío"); abiertos++; }));
            rescate.Change(8000, Timeout.Infinite);
            oculto = Bloquear() && !HayCuadros();
        };
        siguiente();
        System.Diagnostics.Stopwatch reloj = System.Diagnostics.Stopwatch.StartNew();
        Esperar(() => _alVerInicioDeSesion == null && SesionOperador.EstaAutenticado && Application.Current.MainWindow.IsVisible, 50000);
        rescate.Dispose();
        _vigilar = true;
        _alVerInicioDeSesion = null;
        Entrar("admin.ficha", _claveAdmin);
        Comprobar("«Bloquear» cierra los cuadros de mensaje abiertos y responde «No» o «Cancelar», nunca «Sí»; uno que llega después también se cierra, y termina antes de que entre nadie (#125)",
            oculto && vistos == cuadros.Length && tardioAntesDeEntrar && string.Join(",", respuestas) == "No,Cancel,Cancel,No,cerrado",
            "a la vista=" + vistos + ", ocultos=" + oculto + ", antes de entrar=" + tardioAntesDeEntrar + ", respuestas=" + string.Join(",", respuestas) + ", ms=" + reloj.ElapsedMilliseconds);
    }

    // Otro puesto retiene la sesión de quien bloquea y toda la auditoría: ni la revocación ni la auditoría pueden terminar.
    private static SqlTransaction DetenerSql(SqlConnection otroPuesto, bool tambienAuditoria = true)
    {
        otroPuesto.Open();
        SqlTransaction retencion = otroPuesto.BeginTransaction();
        using (SqlCommand cmd = new SqlCommand("UPDATE dbo.SesionesOperador SET CerradaUtc = CerradaUtc WHERE CerradaUtc IS NULL AND TokenHash = @h; IF @@ROWCOUNT <> 1 THROW 50000, N'No está la sesión actual', 1;"
            + (tambienAuditoria ? " SELECT TOP (0) id FROM dbo.AuditoriaOperaciones WITH (TABLOCKX, HOLDLOCK);" : ""), otroPuesto, retencion))
        {
            cmd.Parameters.Add("@h", SqlDbType.VarBinary, 32).Value = HashSesionActual();
            cmd.ExecuteNonQuery();
        }
        return retencion;
    }

    private static byte[] HashSesionActual()
    {
        byte[] token = (byte[])typeof(OperadorAutenticado).GetProperty("TokenSesionServidor", Todo).GetValue(SesionOperador.Actual, null);
        using (System.Security.Cryptography.SHA256 sha = System.Security.Cryptography.SHA256.Create()) return sha.ComputeHash(token);
    }

    private static bool Revocada(byte[] hash)
    {
        return Escalar("SELECT COUNT_BIG(*) FROM dbo.SesionesOperador WITH (NOLOCK) WHERE CerradaUtc IS NOT NULL AND TokenHash = 0x" + BitConverter.ToString(hash).Replace("-", "") + ";") == 1;
    }

    private static int Pendientes() { return (int)typeof(SesionOperador).GetMethod("ContarPendientesRevocacion", Todo).Invoke(null, null); }

    private const string CierresDeAdmin = "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WITH (NOLOCK) WHERE operacion = N'SESION_LOGOUT' AND operadorUsuario = N'admin.ficha';";

    private static void ProbarBloqueoConSqlDetenido()
    {
        MiembrosView vista = new MiembrosView();
        DataRowView fila = Fila(Campo<DataGrid>(vista, "membersDataGrid"), "Sofía Ramírez");
        Esperar(() => Pendientes() == 0);
        byte[] sesion = HashSesionActual();
        long cierres = Escalar(CierresDeAdmin);
        int previos = DialogosPrevios();
        bool detenido = false, oculto = false, sinCompletar = false;
        long espera = -1;
        using (SqlConnection otroPuesto = new SqlConnection(_cs))
        {
            SqlTransaction retencion = null;
            System.Diagnostics.Stopwatch reloj = new System.Diagnostics.Stopwatch();
            _alVerInicioDeSesion = () =>
            {
                espera = reloj.ElapsedMilliseconds;
                sinCompletar = !Revocada(sesion) && Escalar(CierresDeAdmin) == cierres && Pendientes() == 1;
                Relevar();
            };
            _conMensajeAbierto = () =>
            {
                retencion = DetenerSql(otroPuesto);
                detenido = true;
                reloj.Start();
                oculto = Bloquear() && !HayCuadros();
            };
            _responderSi = true;
            typeof(MiembrosView).GetMethod("trashButton_Click", Todo).Invoke(vista, new object[] { new Button { DataContext = fila }, new RoutedEventArgs() });
            Esperar(() => _alVerInicioDeSesion == null && SesionOperador.EstaAutenticado && Application.Current.MainWindow.IsVisible);
            _responderSi = false;
            // La revocación agota sus 3 s y la auditoría queda esperando: SQL vuelve cuando ya entró otro operador.
            Esperar(() => Escalar("SELECT COUNT_BIG(*) FROM sys.dm_exec_requests r CROSS APPLY sys.dm_exec_sql_text(r.sql_handle) t WHERE r.blocking_session_id <> 0 AND t.text LIKE N'%INSERT INTO dbo.AuditoriaOperaciones%';") > 0);
            if (retencion != null) retencion.Rollback();
        }
        string entro = SesionOperador.Actual.Usuario;
        Esperar(() => Escalar(CierresDeAdmin) > cierres);
        long auditados = Escalar(CierresDeAdmin) - cierres;
        bool quedoPendiente = !Revocada(sesion) && Pendientes() == 1;
        ServicioOperadores.ReintentarRevocacionesPendientesSeguro();
        string[] dialogos = TomarDialogos(previos);
        Comprobar("Con SQL detenido y una pregunta abierta, el inicio de sesión sale enseguida; la auditoría queda a nombre de quien bloqueó aunque ya haya entrado otro, y la revocación, pendiente hasta reintentarla (#125)",
            detenido && oculto && espera >= 0 && espera < 10000 && sinCompletar && entro == "turno.ficha" && auditados == 1 && quedoPendiente && Revocada(sesion) && Pendientes() == 0,
            "oculto=" + oculto + ", ms hasta el inicio de sesión=" + espera + ", sin completar al verlo=" + sinCompletar + ", entró=" + entro + ", auditados=" + auditados + ", quedó pendiente=" + quedoPendiente + ", revocada al reintentar=" + Revocada(sesion));
        Comprobar("Bloquear con la pregunta de eliminar a un socio abierta no lo elimina ni abre otro mensaje (#125)",
            dialogos.Length == 1 && Escalar("SELECT COUNT_BIG(*) FROM dbo.Miembros WHERE nombre = N'Sofía Ramírez';") == 1, "diálogos: " + string.Join(" / ", dialogos));
        Entrar("admin.ficha", _claveAdmin);
    }

    // Solo está detenida la revocación de quien bloqueó: se comparan dos envíos reales de credenciales, con y sin ella en curso. La diferencia
    // no incluye lo que tarda en derivarse la clave.
    private static void ProbarIngresoConRevocacionEnCurso()
    {
        BloquearYEntrar("turno.ficha", _claveTurno);
        long normal = _msIngresar;
        ServicioOperadores.EsperarCierresEnCurso(TimeSpan.FromSeconds(10));
        Entrar("admin.ficha", _claveAdmin);
        byte[] sesion = HashSesionActual();
        long conRevocacion;
        bool enCurso;
        string entro;
        using (SqlConnection otroPuesto = new SqlConnection(_cs))
        {
            SqlTransaction retencion = DetenerSql(otroPuesto, false);
            BloquearYEntrar("turno.ficha", _claveTurno);
            conRevocacion = _msIngresar;
            enCurso = !Revocada(sesion) && Pendientes() == 1;
            entro = SesionOperador.Actual.Usuario;
            retencion.Rollback();
        }
        ServicioOperadores.EsperarCierresEnCurso(TimeSpan.FromSeconds(10));
        ServicioOperadores.ReintentarRevocacionesPendientesSeguro();
        // Sin el arreglo se suman los 3 s que agota el reintento.
        Comprobar("Quien entra con la revocación anterior todavía en curso no espera por ella al enviar sus credenciales, y la revocación no se pierde (#125)",
            enCurso && entro == "turno.ficha" && conRevocacion - normal < 2000 && Revocada(sesion) && Pendientes() == 0,
            "ms al enviar: normal=" + normal + ", con la revocación en curso=" + conRevocacion + "; en curso al entrar=" + enCurso + ", entró=" + entro + ", revocada después=" + Revocada(sesion));
        Entrar("admin.ficha", _claveAdmin);
    }

    // Las tres vías: el cobro confirmado, la reimpresión desde el historial y Ctrl+P en el visor. El diálogo de imprimir es del sistema: aquí
    // se sustituye por uno que, abierto, deja bloquear y entrar a otro operador, y después se acepta.
    private static void ProbarImpresionTrasBloqueo()
    {
        long id = Escalar("SELECT id FROM dbo.Miembros WHERE nombre = N'Cobro confirmado';");
        Func<ComprobanteInterno> comprobante = () => new Miembro_Conexion().ObtenerComprobantesPorMiembro(id).First();
        Action<Window> conCtrlP = v => ApplicationCommands.Print.Execute(null, Campo<FlowDocumentScrollViewer>(v, "docViewerComprobante"));
        Action<Window> conBoton = v => Pulsar(Campo<Button>(v, "btnImprimir"));
        // Abre el comprobante con el botón y, ya a la vista, lo imprime.
        Action<Button, Action<Window>> reimprimir = (ver, imprimir) =>
        {
            EventHandler alAbrir = null;
            alAbrir = (s, e) =>
            {
                ComponentDispatcher.EnterThreadModal -= alAbrir;
                Dispatcher.CurrentDispatcher.BeginInvoke(new Action(() =>
                {
                    Window reimpresion = Application.Current.Windows.Cast<Window>().Last(w => w is ComprobanteWindow || w is ComprobanteVentaWindow);
                    imprimir(reimpresion);
                    reimpresion.Close();
                }), DispatcherPriority.Normal);
            };
            ComponentDispatcher.EnterThreadModal += alAbrir;
            Pulsar(ver);
        };
        Action<Action<Window>> desdeHistorial = imprimir =>
        {
            HistorialComprobantesWindow historial = new HistorialComprobantesWindow(id, "Cobro confirmado");
            historial.Show();
            Bombear();
            DataGrid lista = Campo<DataGrid>(historial, "dgComprobantes");
            lista.SelectedItem = lista.Items[0];
            reimprimir(Campo<Button>(historial, "btnVerComprobante"), imprimir);
            historial.Close();
        };
        Action<Action<Window>> desdeVentas = imprimir =>
        {
            MainWindow panel = (MainWindow)Application.Current.MainWindow;
            VentasView ventas = AbrirVentas(panel, Campo<ContentControl>(panel, "MainContent"));
            Campo<RadioButton>(ventas, "apartadoHistorial").IsChecked = true;
            Bombear();
            Campo<DataGrid>(ventas, "gridVentas").SelectedIndex = 0;
            reimprimir(Campo<Button>(ventas, "btnVerComprobante"), imprimir);
        };
        Action desdeCobro = () =>
        {
            PagoButWindow cobro = new PagoButWindow(id);
            cobro.Show();
            Bombear();
            ((CoordinadorEstadoCobro)Campo<object>(cobro, "_coordinador")).RegistrarConfirmado(comprobante(), false);
            Pulsar(Campo<Button>(cobro, "btnImprimirComprobante"));
            cobro.Close();
        };
        Dictionary<string, Action> vias = new Dictionary<string, Action>
        {
            { "cobro", desdeCobro },
            { "historial", () => desdeHistorial(conBoton) },
            { "historial con Ctrl+P", () => desdeHistorial(conCtrlP) },
            { "venta", () => desdeVentas(conBoton) },
            { "venta con Ctrl+P", () => desdeVentas(conCtrlP) }
        };
        PropertyInfo[] seams = new[] { typeof(ComprobanteDocumentoBuilder), typeof(ComprobanteVentaDocumento) }.SelectMany(d => new[] { d.GetProperty("ElegirImpresora", Todo), d.GetProperty("Enviar", Todo) }).ToArray();
        object[] reales = seams.Select(s => s.GetValue(null, null)).ToArray();
        List<string> fallos = new List<string>();
        int pedidas = 0, enviadas = 0;
        bool bloquear = false, fallar = false;
        Func<PrintDialog, bool> aceptar = d =>
        {
            pedidas++;
            if (!bloquear) return true;
            _alVerInicioDeSesion = Relevar;
            Bloquear();
            Esperar(() => _alVerInicioDeSesion == null && SesionOperador.EstaAutenticado && Application.Current.MainWindow.IsVisible);
            if (fallar) throw new InvalidOperationException("Falló el diálogo de imprimir de la sesión anterior");
            return true;
        };
        Action<PrintDialog, ComprobanteInterno, bool> contar = (d, c, r) => enviadas++;
        Action<PrintDialog, Venta, bool> contarVenta = (d, c, r) => enviadas++;
        try
        {
            object[] pruebas = { aceptar, contar, aceptar, contarVenta };
            for (int i = 0; i < seams.Length; i++) seams[i].SetValue(null, pruebas[i], null);
            foreach (KeyValuePair<string, Action> via in vias)
            {
                // El diálogo que falla después del bloqueo tampoco puede avisar a quien entró: basta una vez por ventana.
                foreach (string modo in via.Key == "historial" || via.Key == "venta" ? new[] { "", "tras bloquear", "con fallo tras bloquear" } : new[] { "", "tras bloquear" })
                {
                    bool conBloqueo = modo.Length > 0;
                    pedidas = enviadas = 0;
                    bloquear = conBloqueo;
                    fallar = modo.StartsWith("con fallo", StringComparison.Ordinal);
                    int previos = DialogosPrevios();
                    // Sin bloqueo, la prueba no debe cerrar la ventana del comprobante; no se llega a ver ningún inicio de sesión.
                    if (!conBloqueo) _alVerInicioDeSesion = () => { };
                    via.Value();
                    _alVerInicioDeSesion = null;
                    Bombear();
                    string[] dialogos = TomarDialogos(previos);
                    if (pedidas != 1 || enviadas != (conBloqueo ? 0 : 1) || dialogos.Length != 0)
                        fallos.Add(via.Key + " " + modo + ": diálogos de imprimir=" + pedidas + ", impresos=" + enviadas + ", mensajes=" + string.Join(" / ", dialogos));
                    if (conBloqueo) Entrar("admin.ficha", _claveAdmin);
                }
            }
        }
        finally
        {
            for (int i = 0; i < seams.Length; i++) seams[i].SetValue(null, reales[i], null);
            _alVerInicioDeSesion = null;
        }
        Comprobar("Aceptar el diálogo de imprimir después de bloquear y entrar otro no imprime el comprobante ni muestra nada a quien entró, sea de un cobro o de una venta, con el botón o con Ctrl+P; sin bloqueo sí imprime (#125)",
            fallos.Count == 0, fallos.Count == 0 ? string.Join(", ", vias.Keys) : string.Join(" | ", fallos));
    }

    // OnExit de la aplicación, sin crear App (abriría su inicio de sesión). Al final: libera el lector y cierra la aplicación.
    private static void ProbarSalidaConSqlDetenido()
    {
        Esperar(() => Pendientes() == 0);
        byte[] sesion = HashSesionActual();
        long cierres = Escalar(CierresDeAdmin);
        App app = (App)System.Runtime.Serialization.FormatterServices.GetUninitializedObject(typeof(App));
        ExitEventArgs args = (ExitEventArgs)Activator.CreateInstance(typeof(ExitEventArgs), Todo, null, new object[] { 0 }, null);
        System.Diagnostics.Stopwatch reloj = new System.Diagnostics.Stopwatch();
        using (SqlConnection otroPuesto = new SqlConnection(_cs))
        {
            SqlTransaction retencion = DetenerSql(otroPuesto);
            reloj.Start();
            typeof(App).GetMethod("OnExit", Todo).Invoke(app, new object[] { args });
            reloj.Stop();
            Comprobar("Con SQL detenido, salir de la aplicación no espera más que el límite y deja la revocación pendiente (#125)",
                reloj.ElapsedMilliseconds >= 4000 && reloj.ElapsedMilliseconds < 8000 && !SesionOperador.EstaAutenticado && !Revocada(sesion) && Pendientes() == 1 && Escalar(CierresDeAdmin) == cierres,
                "ms=" + reloj.ElapsedMilliseconds + ", pendientes=" + Pendientes());
            retencion.Rollback();
        }
        ServicioOperadores.EsperarCierresEnCurso(TimeSpan.FromSeconds(10));
        ServicioOperadores.ReintentarRevocacionesPendientesSeguro();

        // Se bloquea y se pulsa «Cerrar app» en el inicio de sesión, con el cierre de quien bloqueó todavía en curso: SQL vuelve al segundo.
        Entrar("admin.ficha", _claveAdmin);
        byte[] bloqueada = HashSesionActual();
        cierres = Escalar(CierresDeAdmin);
        bool enCurso = false, completado = false;
        long ms = -1;
        using (SqlConnection otroPuesto = new SqlConnection(_cs))
        {
            SqlTransaction retencion = DetenerSql(otroPuesto);
            Application.Current.Exit += (s, e) =>
            {
                enCurso = !SesionOperador.EstaAutenticado && !Revocada(bloqueada) && Escalar(CierresDeAdmin) == cierres;
                System.Threading.Tasks.Task vuelve = System.Threading.Tasks.Task.Run(() => { Thread.Sleep(1000); retencion.Rollback(); });
                System.Diagnostics.Stopwatch salida = System.Diagnostics.Stopwatch.StartNew();
                typeof(App).GetMethod("OnExit", Todo).Invoke(app, new object[] { args });
                ms = salida.ElapsedMilliseconds;
                completado = Revocada(bloqueada) && Escalar(CierresDeAdmin) == cierres + 1;
                vuelve.Wait();
                // La prueba no arrancó con Application.Run: el bucle de mensajes lo termina ella.
                Dispatcher.CurrentDispatcher.BeginInvokeShutdown(DispatcherPriority.Normal);
            };
            _cerrarDesdeLogin = true;
            // Si no se llega a salir, la prueba falla en vez de colgarse.
            DispatcherTimer limite = new DispatcherTimer { Interval = TimeSpan.FromSeconds(20) };
            limite.Tick += (s, e) => Dispatcher.CurrentDispatcher.BeginInvokeShutdown(DispatcherPriority.Send);
            limite.Start();
            Bloquear();
            Dispatcher.Run();
        }
        Comprobar("Salir desde el inicio de sesión con el cierre anterior en curso espera a que se revoque y se audite, sin pasar del límite (#125)",
            enCurso && completado && ms < 8000 && Pendientes() == 0, "en curso al salir=" + enCurso + ", completado al terminar=" + completado + ", ms=" + ms + ", pendientes=" + Pendientes());
    }

    // La sesión termina sola (como al revocarla el servidor) y la ventana de cobro rechaza la operación antes de que la aplicación se bloquee.
    private static void ProbarMensajeSinSesion(long id)
    {
        List<string> mensajes = new List<string>();
        Func<string, string, MessageBoxButton, MessageBoxImage, MessageBoxResult> anotar = (texto, titulo, botones, icono) => { mensajes.Add(titulo); return MessageBoxResult.OK; };
        Func<Miembro_Conexion> miembros = () => new Miembro_Conexion();
        Func<Gym_System.Data.Membresias_conexion> planes = () => new Gym_System.Data.Membresias_conexion();
        PagoButWindow cobro = (PagoButWindow)Activator.CreateInstance(typeof(PagoButWindow), Todo, null, new object[] { id, new ControlReintentoCobro(), miembros, planes, anotar, false }, null);
        cobro.Show();
        Bombear();
        Pulsar(Campo<Button>(cobro, "btnRevisarResumen"));
        string conSesion = string.Join(", ", mensajes);
        mensajes.Clear();
        ElegirPlanYMedio(cobro);
        SesionOperador.Cerrar();
        Pulsar(Campo<Button>(cobro, "btnRevisarResumen"));
        Entrar("admin.ficha", _claveAdmin);
        cobro.Close();
        Comprobar("La ventana de cobro avisa con la sesión abierta y no abre ningún mensaje si la sesión ya terminó (#122)", conSesion == "Advertencia" && mensajes.Count == 0,
            "con sesión: " + conSesion + "; sin sesión: " + string.Join(", ", mensajes));
    }

    private static void ProbarOtroPuesto()
    {
        long sofia = Escalar("SELECT id FROM dbo.Miembros WHERE nombre = N'Sofía Ramírez';");
        bool antes = Lectura("HUELLA_SOFIA") == sofia && BiometricCache.EstaCargada;
        long consultas = BiometricCache.TotalConsultasBd;
        bool sinRecargar = Lectura("HUELLA_SOFIA") == sofia && BiometricCache.TotalConsultasBd == consultas;
        OtroPuesto("UPDATE dbo.Miembros SET huella = N'HUELLA_SOFIA_2' WHERE id = " + sofia + ";");
        long? retirada = Lectura("HUELLA_SOFIA");
        long? nueva = Lectura("HUELLA_SOFIA_2");
        Comprobar("Un reemplazo hecho en otro puesto se aplica en la siguiente lectura: el dedo retirado ya no entra y el nuevo sí",
            antes && sinRecargar && retirada == null && nueva == sofia, "antes=" + antes + ", sin recargar=" + sinRecargar + ", retirada=" + retirada + ", nueva=" + nueva);

        // Otro puesto se queda a mitad de guardar una huella: el lector no puede esperar los 30 s de SQL con alguien delante.
        using (SqlConnection conn = new SqlConnection(_cs))
        {
            conn.Open();
            using (SqlTransaction tx = conn.BeginTransaction())
            {
                using (SqlCommand cmd = new SqlCommand("UPDATE dbo.VersionHuellas SET Version = Version + 1 WHERE id = 1;", conn, tx)) cmd.ExecuteNonQuery();
                System.Diagnostics.Stopwatch espera = System.Diagnostics.Stopwatch.StartNew();
                BiometricMatchResult r = BiometricCache.Identificar(Plantilla("HUELLA_SOFIA_2"));
                espera.Stop();
                tx.Rollback();
                BiometricCache.ResetearCooldown();
                Comprobar("Si la versión de huellas no responde, el lector avisa en segundos y no identifica a nadie; al volver, funciona",
                    !r.Exitoso && r.DatosNoDisponibles && espera.ElapsedMilliseconds < 8000 && Lectura("HUELLA_SOFIA_2") == sofia, "espera=" + espera.ElapsedMilliseconds + " ms, aviso=" + r.MensajeError);
            }
        }
    }

    // Camino completo del operador: filtrar, abrir la ficha, Registrar, capturar y guardar en la ventana modal.
    private static void ProbarGuardarDesdeFicha(MiembrosView vista, DataGrid tabla, Border ficha, Button huella)
    {
        tabla.SelectedItem = Fila(tabla, "Maximiliano Alejandro Fernández de la Garza y Montemayor");
        Bombear();
        int posicionAntes = tabla.Items.IndexOf(Fila(tabla, "Irene Valdés"));
        RadioButton sinHuella = Campo<RadioButton>(vista, "chipSinHuella");
        sinHuella.IsChecked = true;
        sinHuella.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent, sinHuella));
        Campo<TextBox>(vista, "txtSearch").Text = "Irene";
        Bombear();
        bool fichaOculta = ficha.Visibility == Visibility.Collapsed;
        tabla.SelectedItem = Fila(tabla, "Irene Valdés");
        Bombear();
        int posicion = tabla.SelectedIndex;

        string otras = Resto("Irene Valdés");
        string aviso = "no se abrió la captura";
        DispatcherTimer capturar = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(150) };
        capturar.Tick += (s, e) =>
        {
            FormHuella form = System.Windows.Forms.Application.OpenForms.OfType<FormHuella>().FirstOrDefault(f => f.Visible);
            if (form == null || typeof(FormHuella).GetField("_captura", Todo).GetValue(form) == null) return;
            capturar.Stop();
            Completar(form, "_captura", "HUELLA_IRENE");
            Campo<System.Windows.Forms.Button>(form, "GuardarBut").PerformClick();
            aviso = Campo<System.Windows.Forms.Label>(form, "lblEstadoGuardado").Text;
            if (form.Visible) form.Close();
        };
        capturar.Start();
        Pulsar(huella);
        capturar.Stop();
        Bombear();
        Comprobar("Guardar desde la ficha con la lista filtrada escribe en el socio de la ficha y en ningún otro",
            fichaOculta && posicion == 0 && posicionAntes != 0 && HuellaDe("Irene Valdés") == "HUELLA_IRENE" && Resto("Irene Valdés") == otras,
            "ficha oculta al salir del filtro=" + fichaOculta + ", posición " + posicionAntes + " -> " + posicion + ", huella=" + HuellaDe("Irene Valdés") + ", aviso=" + aviso);
        Campo<TextBox>(vista, "txtSearch").Text = "";
        Bombear();
    }

    private static string Resto(string excepto)
    {
        using (SqlConnection conn = new SqlConnection(_cs))
        using (SqlCommand cmd = new SqlCommand("SELECT ISNULL((SELECT CONCAT(id, N'=', huella, N';') FROM dbo.Miembros WHERE nombre <> @n ORDER BY id FOR XML PATH('')), N'');", conn))
        {
            cmd.Parameters.AddWithValue("@n", excepto);
            conn.Open();
            return (string)cmd.ExecuteScalar();
        }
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

    // Entra por el gestor de entrada de WPF, como una pulsación: la recibe el elemento con foco de teclado, primero como
    // PreviewKeyDown y, si nadie la atiende, como KeyDown.
    private static string Teclear(Key tecla)
    {
        Visual enfocado = Keyboard.FocusedElement as Visual;
        if (enfocado == null) return "ninguno";
        InputManager.Current.ProcessInput(new KeyEventArgs(Keyboard.PrimaryDevice, PresentationSource.FromVisual(enfocado), Environment.TickCount, tecla) { RoutedEvent = Keyboard.PreviewKeyDownEvent });
        Bombear();
        return enfocado.GetType().Name;
    }

    // WPF lee los modificadores del estado de teclado del hilo: se marca Ctrl ahí. Devuelve si WPF lo vio pulsado.
    private static bool TeclearConControl(Key tecla)
    {
        byte[] previo = new byte[256];
        GetKeyboardState(previo);
        byte[] conControl = (byte[])previo.Clone();
        conControl[0x11] = conControl[0xA2] = 0x80; // VK_CONTROL y VK_LCONTROL
        SetKeyboardState(conControl);
        try
        {
            bool pulsado = Keyboard.Modifiers == ModifierKeys.Control;
            return Teclear(tecla) != "ninguno" && pulsado;
        }
        finally
        {
            SetKeyboardState(previo);
        }
    }

    private static Fmd Plantilla(string texto) { return BiometricCache.CrearFmdMock(Encoding.UTF8.GetBytes(texto)); }

    // Deja la captura completa con una plantilla sintética en un formulario con «Huella»/«_captura» y el seam de serialización.
    private static void Completar(System.Windows.Forms.Form form, string campoCaptura, string plantilla)
    {
        Func<Fmd, string> serializar = f => Encoding.UTF8.GetString(f.Bytes);
        form.GetType().GetProperty("SerializarPlantilla", Todo).SetValue(form, serializar, null);
        typeof(frmDBEnrollment).GetProperty("TemplateHuellaFinal").GetSetMethod(true).Invoke(Campo<frmDBEnrollment>(form, campoCaptura), new object[] { Plantilla(plantilla) });
    }

    private static string HuellaDe(string nombre)
    {
        using (SqlConnection conn = new SqlConnection(_cs))
        using (SqlCommand cmd = new SqlCommand("SELECT huella FROM dbo.Miembros WHERE nombre = @n;", conn))
        {
            cmd.Parameters.AddWithValue("@n", nombre);
            conn.Open();
            return cmd.ExecuteScalar() as string;
        }
    }

    // Otro puesto: escribe en la base sin pasar por este proceso, así que nadie invalida la caché de aquí.
    private static void OtroPuesto(string sql)
    {
        using (SqlConnection conn = new SqlConnection(_cs))
        using (SqlCommand cmd = new SqlCommand(sql, conn))
        {
            conn.Open();
            cmd.ExecuteNonQuery();
        }
    }

    private static long? Lectura(string plantilla)
    {
        BiometricMatchResult r = BiometricCache.Identificar(Plantilla(plantilla));
        return r.Exitoso ? r.IdMiembro : (long?)null;
    }

    private static void Bombear()
    {
        for (int i = 0; i < 3; i++)
        {
            BombearCola(DispatcherPriority.Loaded, 1000);
            BombearCola(DispatcherPriority.ApplicationIdle, 100);
            Thread.Sleep(60);
        }
    }

    // ApplicationIdle (<= Input) depende de TIMERID_BACKGROUND y puede quedar dormido en ITfMessagePump.GetMessageW
    // tras ciclos de ShowDialog/Hide hasta que venza el siguiente DispatcherTimer (p. ej. 15 s de MonitorInactividad).
    // Se vacía primero hasta Loaded (PostMessage directo) y se acota cada pasada despertando el hilo con WM_NULL.
    private static void BombearCola(DispatcherPriority prioridad, int limiteMs)
    {
        DispatcherFrame marco = new DispatcherFrame();
        DispatcherOperation op = Dispatcher.CurrentDispatcher.BeginInvoke(new Action(() => marco.Continue = false), prioridad);
        int terminado = 0;
        using (new System.Threading.Timer(o =>
        {
            if (Interlocked.Exchange(ref terminado, 1) != 0) return;
            marco.Continue = false;
            if (_hiloInterfaz != 0) PostThreadMessage(_hiloInterfaz, 0, IntPtr.Zero, IntPtr.Zero);
        }, null, limiteMs, Timeout.Infinite))
        {
            try
            {
                Dispatcher.PushFrame(marco);
            }
            finally
            {
                Interlocked.Exchange(ref terminado, 1);
                op.Abort();
            }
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

    // Un MessageBox bloquearía la prueba para siempre: se anota su texto y se responde No (Sí con _responderSi; Aceptar si no hay No).
    private static void VigilarDialogos()
    {
        while (true)
        {
            if (!_vigilar) { Thread.Sleep(100); continue; }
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
                // Todavía se está creando: se atiende en la vuelta siguiente.
                if (titulo.Length + texto.Length == 0) return true;
                lock (Dialogos) Dialogos.Add(titulo + ": " + texto);
                Anotar("Diálogo: " + titulo + ": " + texto);
                Action entretanto = _conMensajeAbierto ?? (GetDlgItem(h, 7) != IntPtr.Zero ? _conPreguntaAbierta : null);
                if (entretanto != null)
                {
                    _conPreguntaAbierta = _conMensajeAbierto = null;
                    // Con límite: si la acción abre otro diálogo, no termina hasta que este hilo lo responda.
                    DispatcherOperation accion = _interfaz.BeginInvoke(new Action(() =>
                    {
                        try { entretanto(); }
                        catch (Exception ex) { Anotar("Falló la acción con la pregunta abierta: " + ex.GetBaseException().Message); }
                    }));
                    if (accion.Wait(TimeSpan.FromSeconds(10)) != DispatcherOperationStatus.Completed) Anotar("La acción con la pregunta abierta sigue en curso a los 10 s");
                }
                PostMessage(h, 0x0111, GetDlgItem(h, 7) != IntPtr.Zero ? (IntPtr)(_responderSi ? 6 : 7) : (GetDlgItem(h, 1) != IntPtr.Zero ? (IntPtr)1 : (IntPtr)2), IntPtr.Zero);
                Thread.Sleep(300);
                return true;
            }, IntPtr.Zero);
            Thread.Sleep(100);
        }
    }

    // Una ventana WPF modal (p. ej. el inicio de sesión) también bloquearía la prueba: se anota su título y su texto y se cierra.
    private static void CerrarVentanasModales()
    {
        Window aviso = Application.Current.Windows.Cast<Window>().FirstOrDefault(w => w.Title == "Entrada por revisar" && w.IsVisible);
        if (aviso != null)
        {
            string textoAviso = aviso.Title + ": " + string.Join(" · ", Textos(aviso).Where(t => t != "Aceptar"));
            lock (Dialogos) Dialogos.Add(textoAviso);
            Anotar("Aviso: " + textoAviso);
            Action conAviso = _conAvisoAbierto;
            _conAvisoAbierto = null;
            if (conAviso != null) conAviso();
            else Pulsar(Descendientes<Button>(aviso).First(b => Equals(b.Content, "Aceptar")));
            return;
        }
        if (_cerrarDesdeLogin)
        {
            LoginWindow abierto = Application.Current.Windows.OfType<LoginWindow>().FirstOrDefault(w => w.IsVisible);
            if (abierto != null) Pulsar(Campo<Button>(abierto, "btnCancelar"));
            return;
        }
        if (_alVerInicioDeSesion != null)
        {
            LoginWindow visible = Application.Current.Windows.OfType<LoginWindow>().FirstOrDefault(w => w.IsVisible);
            if (visible == null) return;
            Action alVerlo = _alVerInicioDeSesion;
            _alVerInicioDeSesion = null;
            alVerlo();
            visible.DialogResult = true;
            return;
        }
        if (_entrarComo != null)
        {
            LoginWindow login = Application.Current.Windows.OfType<LoginWindow>().FirstOrDefault(w => w.IsVisible);
            if (login == null) return;
            Campo<TextBox>(login, "txtUsuario").Text = _entrarComo[0];
            Campo<PasswordBox>(login, "pwdClave").Password = _entrarComo[1];
            System.Diagnostics.Stopwatch envio = System.Diagnostics.Stopwatch.StartNew();
            Pulsar(Campo<Button>(login, "btnIngresar"));
            _msIngresar = envio.ElapsedMilliseconds;
            return;
        }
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
        Thread.Sleep(240000);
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
        Anotar("Bloqueo a los 240 s. Pila del hilo de interfaz:" + Environment.NewLine + pila);
    }

    private delegate bool EnumProc(IntPtr h, IntPtr p);
    [DllImport("user32.dll")] private static extern bool EnumWindows(EnumProc proc, IntPtr p);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("kernel32.dll")] private static extern uint GetCurrentProcessId();
    [DllImport("kernel32.dll")] private static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassName(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern IntPtr FindWindowEx(IntPtr padre, IntPtr hijo, string clase, string titulo);
    [DllImport("user32.dll")] private static extern IntPtr GetDlgItem(IntPtr h, int id);
    [DllImport("user32.dll")] private static extern bool GetKeyboardState(byte[] estado);
    [DllImport("user32.dll")] private static extern bool SetKeyboardState(byte[] estado);
    [DllImport("user32.dll")] private static extern bool PostMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] private static extern bool PostThreadMessage(uint idThread, uint msg, IntPtr w, IntPtr l);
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
    Add-Type -AssemblyName WindowsFormsIntegration
    $windowsFormsIntegration = [System.Windows.Forms.Integration.WindowsFormsHost].Assembly.Location
    $appRefs = @("Sistema_Gimnasio.exe", "BiometricApp.exe", "Gym_System.Core.dll", "DPUruNet.dll") | ForEach-Object { "/r:" + (Join-Path $tempDir $_) }
    $compileOut = & $cscExe /nologo /target:exe "/out:$harnessExe" /r:System.dll /r:System.Core.dll /r:System.Data.dll /r:System.Xml.dll /r:System.Drawing.dll /r:System.Windows.Forms.dll /r:$windowsFormsIntegration @wpfRefs @appRefs $harnessPath 2>&1
    if (-not (Test-Path -LiteralPath $harnessExe)) { throw "No compiló el arnés: $($compileOut -join '; ')" }

    Invoke-LotesSql $masterCs "CREATE DATABASE [$dbName];"
    $esquema = Get-Content -LiteralPath (Join-Path $RepoRoot "database\SistemaGimnasio.sql") -Raw -Encoding UTF8
    $esquema = [regex]::Replace($esquema, '(?im)^\s*USE\s+master\s*;.*$', '')
    $esquema = [regex]::Replace($esquema, '(?is)IF\s+DB_ID\s*\(\s*''SistemaGimnasio''\s*\)\s*IS\s*NULL\s*BEGIN\s*CREATE\s+DATABASE\s+SistemaGimnasio;\s*END', '')
    $esquema = [regex]::Replace($esquema, '(?im)^\s*USE\s+SistemaGimnasio\s*;', "USE [$dbName];")
    # LocalDB no define carpeta de respaldos y el producto se niega a borrar sin ella: se le da una. El respaldo sigue siendo real.
    $sinCarpeta = New-Object System.Data.SqlClient.SqlCommand("SELECT CASE WHEN SERVERPROPERTY('InstanceDefaultBackupPath') IS NULL THEN 1 ELSE 0 END;", (New-Object System.Data.SqlClient.SqlConnection($masterCs)))
    $sinCarpeta.Connection.Open()
    try {
        if ([int]$sinCarpeta.ExecuteScalar() -eq 1) {
            $respaldos = Join-Path $tempDir "respaldos"
            New-Item -ItemType Directory -Path $respaldos -Force | Out-Null
            $consulta = "SERVERPROPERTY('InstanceDefaultBackupPath')"
            if (-not $esquema.Contains($consulta)) { throw "El esquema ya no toma la carpeta de respaldos de $consulta." }
            $esquema = $esquema.Replace($consulta, "N'" + $respaldos.Replace("'", "''") + "'")
        }
    } finally { $sinCarpeta.Connection.Dispose() }
    Invoke-LotesSql $testCs $esquema
    # Datos sintéticos: vence pronto con huella, activo sin huella, vencido, sin membresía y textos largos.
    Invoke-LotesSql $testCs @"
DECLARE @p BIGINT, @hoy DATE = CAST(GETDATE() AS DATE);
INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES (N'Premium', 1, 600, N'Meses');
SET @p = SCOPE_IDENTITY();
INSERT INTO dbo.Miembros (nombre, telefono, direccion, edad, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia, huella) VALUES
(N'Sofía Ramírez', N'55 2233 9810', N'Av. Juárez 120, Centro', 29, N'Activo', '2025-03-12', DATEADD(DAY, -28, @hoy), DATEADD(DAY, 2, @hoy), @p, N'HUELLA_SOFIA'),
(N'Nicolás Martínez', N'55 1234 5678', N'Morelos 77', 34, N'Activo', '2025-06-21', DATEADD(DAY, -10, @hoy), DATEADD(DAY, 20, @hoy), @p, NULL),
(N'Daniela Uribe', N'55 4455 6677', N'Hidalgo 5', 31, N'Inactivo', '2025-01-08', DATEADD(DAY, -45, @hoy), DATEADD(DAY, -15, @hoy), @p, N'HUELLA_DANIELA'),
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
    if (-not $proc.WaitForExit(300000)) {
        $proc.Kill()
        Write-Host "--- Avance del arnés ---" -ForegroundColor Yellow
        Get-Content -LiteralPath $progressPath -Encoding UTF8 -ErrorAction SilentlyContinue | Select-Object -Last 80 | Out-Host
        throw "El arnés no terminó en 300 s; ver el avance de arriba y el artefacto."
    }
    if (-not (Test-Path -LiteralPath $resultPath)) { throw "El arnés terminó sin resultados (código $($proc.ExitCode))." }
    foreach ($linea in Get-Content -LiteralPath $resultPath -Encoding UTF8) {
        $partes = $linea -split "`t", 3
        Assert-Check $partes[1] ($partes[0] -eq "PASS") $partes[2]
    }
    Assert-Check "Se ejecutaron todas las comprobaciones de la ficha" ($passedChecks + $failedChecks -ge 35) "$($passedChecks + $failedChecks) comprobaciones"
} catch {
    Assert-Check "Prueba de la ficha de Miembros" $false $_.Exception.Message
} finally {
    [System.Data.SqlClient.SqlConnection]::ClearAllPools()
    try {
        Invoke-LotesSql $masterCs "IF DB_ID(N'$dbName') IS NOT NULL BEGIN ALTER DATABASE [$dbName] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$dbName]; END; DECLARE @b NVARCHAR(400); DECLARE c CURSOR LOCAL FOR SELECT f.physical_device_name FROM msdb.dbo.backupset b JOIN msdb.dbo.backupmediafamily f ON f.media_set_id = b.media_set_id WHERE b.database_name = N'$dbName'; OPEN c; FETCH NEXT FROM c INTO @b; WHILE @@FETCH_STATUS = 0 BEGIN EXEC master.sys.xp_delete_files @b; FETCH NEXT FROM c INTO @b; END;"
    } catch {
        Write-Host "[WARN] No se pudo eliminar la base temporal [$dbName]: $($_.Exception.Message)" -ForegroundColor Yellow
    }
    Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "Ficha de Miembros: $passedChecks pasaron, $failedChecks fallaron. Capturas en $OutputDirectory" -ForegroundColor Cyan
if ($failedChecks -gt 0) { exit 1 }
exit 0
