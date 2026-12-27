[CmdletBinding()]
param(
    [string]$RepoRoot,
    [string]$SqlServerInstance = "",
    [switch]$RequireSql
)

# Ventas de productos (migraciones 016 y 017) contra una base aislada que llega a la 015 real.
# Usa Gym_System.Core.dll compilado en Release y un login restringido a rl_GymAppRuntime, como en producción.
# Cubre los criterios de aceptación de la fase 1: permisos, total y folio, precios históricos, precio cambiado durante la
# venta, reintento sin duplicar, productos retirados, cancelación (resta el día en que se cancela), reportes que cuadran con
# la suma directa en SQL y membresías y visitas sin cambios. También la referencia emitida antes de cobrar (#129): intento
# retenido en SQL mientras se repite la venta, otros puestos, límite de espera de bloqueos y versiones que no coinciden.

if ([string]::IsNullOrWhiteSpace($RepoRoot)) { $RepoRoot = Split-Path -Parent $PSScriptRoot }
$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path
$ErrorActionPreference = "Stop"
$passedChecks = 0
$failedChecks = 0

function Assert-Check {
    param([string]$Name, [bool]$Success, [string]$Message = "")
    if ($Success) { $script:passedChecks++; Write-Host "[PASS] $($Name): $Message" -ForegroundColor Green }
    else { $script:failedChecks++; Write-Host "[FAIL] $($Name): $Message" -ForegroundColor Red }
}

function Invoke-LotesSql {
    param([string]$ConnectionString, [string]$SqlScript)
    $conn = New-Object System.Data.SqlClient.SqlConnection($ConnectionString)
    $conn.Open()
    try {
        foreach ($lote in [regex]::Split($SqlScript, '(?im)^\s*GO\s*$')) {
            if ([string]::IsNullOrWhiteSpace($lote)) { continue }
            $cmd = $conn.CreateCommand(); $cmd.CommandTimeout = 120; $cmd.CommandText = $lote
            [void]$cmd.ExecuteNonQuery()
        }
    } finally { $conn.Dispose() }
}

function Get-Escalar {
    param([string]$ConnectionString, [string]$Sql)
    $conn = New-Object System.Data.SqlClient.SqlConnection($ConnectionString)
    $conn.Open()
    try { $cmd = $conn.CreateCommand(); $cmd.CommandText = $Sql; return $cmd.ExecuteScalar() } finally { $conn.Dispose() }
}

Write-Host "=== Ventas de productos (migraciones 016 y 017) ===" -ForegroundColor Cyan

$migPath = Join-Path $RepoRoot "database\migrations\016_ventas_productos.sql"
$esquemaPath = Join-Path $RepoRoot "database\SistemaGimnasio.sql"
$mig = Get-Content -LiteralPath $migPath -Raw -Encoding UTF8
$mig17 = Get-Content -LiteralPath (Join-Path $RepoRoot "database\migrations\017_ventas_referencias_emitidas.sql") -Raw -Encoding UTF8
$esquema = Get-Content -LiteralPath $esquemaPath -Raw -Encoding UTF8
$privilegios = Get-Content -LiteralPath (Join-Path $RepoRoot "scripts\Configure-SqlLeastPrivilege.sql") -Raw -Encoding UTF8

# El cuerpo de cada procedimiento y de la vista es el mismo en la migración (texto dinámico, comillas dobladas) y en el esquema inicial.
# La 017 sustituye los de la venta: cuenta la última migración que lo define.
$procedimientos = @("usp_CategoriaProducto_Guardar", "usp_CategoriaProducto_CambiarEstado", "usp_Producto_Guardar", "usp_Producto_CambiarEstado", "usp_Venta_EmitirReferencia", "usp_Venta_Registrar", "usp_Venta_AnularReferencia", "usp_Venta_Cancelar")
foreach ($proc in $procedimientos) {
    $deVenta = $proc -like "usp_Venta_*"
    $enMig = [regex]::Match($(if ($deVenta) { $mig17 } else { $mig }), "(?s)N'(CREATE OR ALTER PROCEDURE dbo\.$proc\b.*?\nEND)';").Groups[1].Value.Replace("''", "'").Replace("`r", "")
    $enBase = [regex]::Match($esquema, "(?s)(CREATE OR ALTER PROCEDURE dbo\.$proc\b.*?\nEND)\r?\nGO").Groups[1].Value.Replace("`r", "")
    Assert-Check "Paridad de $proc entre migración y esquema" (($enMig.Length -gt 500) -and ($enMig -ceq $enBase)) "$($enMig.Length) caracteres"
    $admin = if ($proc -in "usp_Venta_EmitirReferencia", "usp_Venta_Registrar", "usp_Venta_AnularReferencia") { $enMig -match '@ExigirAdmin = 0' -and $enMig -match "NOT IN \(N'admin', N'recepcion'\)" } else { $enMig -match '@ExigirAdmin = 1' }
    Assert-Check "$proc valida el token y el rol, y tiene permiso de ejecución" ($admin -and ($enMig -match 'usp_SesionOperador_ValidarEnTransaccion') -and
        ($privilegios -match "GRANT EXECUTE ON dbo\.$proc TO \[rl_GymAppRuntime\]") -and (($mig + $mig17) -match "GRANT EXECUTE ON dbo\.$proc TO \[rl_GymAppRuntime\]"))
    if ($deVenta) {
        Assert-Check "$proc espera cada bloqueo 10 s como máximo y lo dice con un error propio (50160)" (($enMig.IndexOf("SET LOCK_TIMEOUT 10000;") -gt 0) -and
            ($enMig.IndexOf("SET LOCK_TIMEOUT 10000;") -lt $enMig.IndexOf("BEGIN TRANSACTION")) -and ($enMig -match "IF ERROR_NUMBER\(\) = 1222\s+THROW 50160, "))
    }
}
$constantes = Get-Content -LiteralPath (Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Miembros_Conexion.cs") -Raw -Encoding UTF8
$margen = [regex]::Match($constantes, 'MinutosEsperaReferencia = (\d+);').Groups[1].Value; $horas = [regex]::Match($constantes, 'HorasVentana = (\d+);').Groups[1].Value
Assert-Check "El servidor usa el mismo margen y el mismo límite que la aplicación" (($mig17 -match "DATEADD\(MINUTE, -$margen, SYSUTCDATETIME\(\)\)") -and ($mig17 -match "DATEADD\(HOUR, -$horas, SYSUTCDATETIME\(\)\)")) "$margen min, $horas h"
$vistaMig = [regex]::Match($mig, "(?s)N'(CREATE OR ALTER VIEW dbo\.vw_Ingresos.*?);';").Groups[1].Value.Replace("''", "'").Replace("`r", "")
$vistaBase = [regex]::Match($esquema, "(?s)(CREATE OR ALTER VIEW dbo\.vw_Ingresos.*?);\r?\nGO").Groups[1].Value.Replace("`r", "")
Assert-Check "Paridad de dbo.vw_Ingresos entre migración y esquema" (($vistaMig.Length -gt 200) -and ($vistaMig -ceq $vistaBase)) "$($vistaMig.Length) caracteres"
foreach ($tabla in @("CategoriasProducto", "Productos", "Ventas", "VentasDetalle", "VentasCanceladas", "VentasReferenciasAnuladas", "VentasReferenciasEmitidas")) {
    Assert-Check "dbo.$($tabla): la aplicación solo lee (privilegios y migración)" (
        ($privilegios -match "DENY INSERT, UPDATE, DELETE ON dbo\.$tabla TO \[rl_GymAppRuntime\]") -and (($mig + $mig17) -match "DENY INSERT, UPDATE, DELETE ON dbo\.$tabla TO \[rl_GymAppRuntime\]"))
}

if ([string]::IsNullOrWhiteSpace($SqlServerInstance)) {
    if ($RequireSql) { Assert-Check "SQL Server" $false "Falta -SqlServerInstance" }
    else { Write-Host "[SKIP] Indica -SqlServerInstance para la fase SQL." -ForegroundColor DarkYellow }
    Write-Host "Ventas: $passedChecks pasaron, $failedChecks fallaron." -ForegroundColor Cyan
    if ($failedChecks -gt 0) { exit 1 }; exit 0
}

$coreDll = Join-Path $RepoRoot "Sistema_Gimnasio\bin\Release\Gym_System.Core.dll"
if (-not (Test-Path -LiteralPath $coreDll)) { Write-Host "[FAIL] Compila antes la solución en Release." -ForegroundColor Red; exit 1 }
$cscExe = $env:ROSLYN_CSC_PATH
$vsWhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
if ([string]::IsNullOrWhiteSpace($cscExe) -and (Test-Path -LiteralPath $vsWhere)) {
    $cscExe = & $vsWhere -all -products * -requires Microsoft.Component.MSBuild -property installationPath 2>$null |
        ForEach-Object { Join-Path $_ "MSBuild\Current\Bin\Roslyn\csc.exe" } | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
}
if ([string]::IsNullOrWhiteSpace($cscExe)) { Write-Host "[FAIL] No se encontró csc.exe de Roslyn." -ForegroundColor Red; exit 1 }

$codigo = @'
using System;
using System.Collections.Generic;
using System.Data;
using System.Data.SqlClient;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Text;
using Gym_System.Core;

public static class Prueba
{
    private const BindingFlags Todo = BindingFlags.Instance | BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic;
    private static string _cs, _login;

    private static void Comprobar(string nombre, bool ok, string detalle = "")
    {
        Console.WriteLine((ok ? "PASS" : "FAIL") + "\t" + nombre + "\t" + (detalle ?? "").Replace("\r", " ").Replace("\n", " "));
    }

    private static T Sql<T>(string sql)
    {
        using (var c = new SqlConnection(_cs)) { c.Open(); using (var k = new SqlCommand(sql, c)) { object v = k.ExecuteScalar(); return v == null || v == DBNull.Value ? default(T) : (T)Convert.ChangeType(v, typeof(T), CultureInfo.InvariantCulture); } }
    }

    private static void Restringir(SqlConnection c)
    {
        using (var k = new SqlCommand("EXECUTE AS LOGIN = N'" + _login + "';", c)) k.ExecuteNonQuery();
    }

    private static Exception Error(Action a)
    {
        try { a(); return null; } catch (Exception ex) { return ex; }
    }

    private static string Texto(Exception ex) { return ex == null ? "sin error" : ex.GetType().Name + ": " + ex.Message; }

    // Un operador con su propio token de servidor, sin abrir todavía su sesión en el puesto.
    private static OperadorAutenticado Entrante(string usuario, string rol)
    {
        Assembly core = typeof(Autorizacion).Assembly;
        long id = Sql<long>("SELECT id FROM dbo.Operadores WHERE usuario = N'" + usuario + "'");
        object repo = Activator.CreateInstance(core.GetType("Gym_System.Core.Operadores_conexion"), Todo, null, new object[] { _cs }, null);
        byte[] token = (byte[])repo.GetType().GetMethod("AbrirSesionServidor", Todo).Invoke(repo, new object[] { usuario, "HASH_" + usuario });
        ConstructorInfo ctor = typeof(OperadorAutenticado).GetConstructors(Todo).OrderByDescending(c => c.GetParameters().Length).First();
        object[] args = ctor.GetParameters().Select(p =>
            p.ParameterType == typeof(byte[]) ? token :
            p.ParameterType == typeof(long) ? (object)id :
            p.ParameterType == typeof(DateTime) ? DateTime.UtcNow :
            p.ParameterType == typeof(string) ? (p.Name == "rol" ? rol : p.Name == "usuario" ? usuario : "Prueba " + usuario) :
            p.HasDefaultValue ? p.DefaultValue : Activator.CreateInstance(p.ParameterType)).ToArray();
        return (OperadorAutenticado)ctor.Invoke(args);
    }

    private static IDisposable Sesion(string usuario, string rol)
    {
        MethodInfo usar = typeof(SesionOperador).GetMethod("UsarContextoTemporal", Todo);
        object[] a2 = usar.GetParameters().Select(p => p.ParameterType == typeof(OperadorAutenticado) ? Entrante(usuario, rol) : p.HasDefaultValue ? p.DefaultValue : null).ToArray();
        return (IDisposable)usar.Invoke(null, a2);
    }

    private static void Relevar(OperadorAutenticado entra) { typeof(SesionOperador).GetMethod("Iniciar", Todo).Invoke(null, new object[] { entra, null, false }); }

    // Con la operación ya autorizada, la misma administradora sale y vuelve a entrar. Su sesión anterior sigue vigente en el servidor (no se
    // pudo revocar) salvo en «revocada». Devuelve lo que falló: la operación tiene que rechazarse sin cambiar nada ni cerrar la sesión nueva.
    private static List<string> ConRelevo(string usuario, string estado, Dictionary<string, Action<Action>> operaciones)
    {
        List<string> fallos = new List<string>();
        foreach (KeyValuePair<string, Action<Action>> operacion in operaciones)
        foreach (string momento in new[] { "al ejecutar", "revocada", "en curso" })
        {
            using (Sesion(usuario, RolOperador.Admin))
            {
                OperadorAutenticado entra = Entrante(usuario, RolOperador.Admin);
                string antes = Sql<string>(estado);
                byte[] anterior = (byte[])typeof(OperadorAutenticado).GetProperty("TokenSesionServidor", Todo).GetValue(SesionOperador.Actual, null);
                Exception ex = null;
                bool esperaba = true;
                if (momento != "en curso")
                {
                    ex = Error(() => operacion.Value(() =>
                    {
                        Relevar(entra);
                        if (momento == "revocada")
                        {
                            Sql<int>("UPDATE dbo.SesionesOperador SET CerradaUtc = SYSUTCDATETIME() WHERE TokenHash = HASHBYTES('SHA2_256', 0x" + BitConverter.ToString(anterior).Replace("-", "") + "); SELECT @@ROWCOUNT");
                        }
                    }));
                }
                else
                {
                    using (SqlConnection otra = new SqlConnection(_cs))
                    {
                        otra.Open();
                        SqlTransaction tx = otra.BeginTransaction();
                        using (SqlCommand k = new SqlCommand("SELECT nombreCompleto FROM dbo.Operadores WITH (UPDLOCK, HOLDLOCK) WHERE usuario = N'" + usuario + "'", otra, tx)) k.ExecuteScalar();
                        var tarea = System.Threading.Tasks.Task.Run(() => Error(() => operacion.Value(() => { })));
                        for (int i = 0; i < 100 && !tarea.IsCompleted && Sql<int>(Bloqueadas) == 0; i++) System.Threading.Thread.Sleep(50);
                        esperaba = !tarea.IsCompleted;
                        Relevar(entra);
                        tx.Rollback();
                        ex = tarea.Result;
                    }
                }

                if (!(ex is AutorizacionException) || !esperaba || Sql<string>(estado) != antes || !ReferenceEquals(SesionOperador.Actual, entra))
                {
                    fallos.Add(operacion.Key + ", " + momento + ": " + (ex == null ? "sin error" : ex.GetType().Name + ": " + ex.Message) + ", esperaba=" + esperaba + ", sin cambios=" + (Sql<string>(estado) == antes) +
                        ", sesión nueva abierta=" + ReferenceEquals(SesionOperador.Actual, entra));
                }
            }
        }

        return fallos;
    }

    private static byte[] Token()
    {
        return (byte[])((byte[])typeof(OperadorAutenticado).GetProperty("TokenSesionServidor", Todo).GetValue(SesionOperador.Actual, null)).Clone();
    }

    private static void ConfigurarAuditoria()
    {
        object auditoria = Activator.CreateInstance(typeof(Autorizacion).Assembly.GetType("Gym_System.Core.Auditoria_conexion"), Todo, null, new object[] { _cs }, null);
        typeof(Auditoria).GetMethod("ConfigurarRepositorio", Todo).Invoke(null, new[] { auditoria });
    }

    // Como la aplicación: login restringido a rl_GymAppRuntime.
    private static Ventas_conexion Ventas(string puesto = null, string equipo = null)
    {
        return (Ventas_conexion)Activator.CreateInstance(typeof(Ventas_conexion), Todo, null,
            new object[] { _cs + ";Pooling=False" + (equipo == null ? "" : ";Workstation ID=" + equipo), (Action<SqlConnection>)Restringir, (Guid?)Puesto(puesto) }, null);
    }

    // El identificador que cada instalación guarda en su equipo.
    private static Guid Puesto(string nombre) { return new Guid(System.Security.Cryptography.MD5.Create().ComputeHash(Encoding.UTF8.GetBytes(nombre ?? "este"))); }

    private static void Emitir(Ventas_conexion ventas, SolicitudVenta solicitud, long? sesion = null)
    {
        ventas.EmitirReferencia(solicitud, ventas.RevisarVenta(solicitud, sesion).UltimaEmision, sesion);
    }

    // Como la pantalla: anunciar la venta en el servidor y después cobrarla.
    private static Venta Vender(Ventas_conexion ventas, SolicitudVenta solicitud, long? sesion = null)
    {
        Emitir(ventas, solicitud, sesion);
        return ventas.RegistrarVenta(solicitud, sesion);
    }

    // Los parámetros de una venta para llamar al procedimiento sin pasar por Core.
    private static Action<SqlCommand> ParametrosVenta(byte[] token, SolicitudVenta s, bool conTotal = true)
    {
        return k =>
        {
            k.Parameters.AddWithValue("@TokenSesion", token); k.Parameters.AddWithValue("@ReferenciaOperacion", s.ReferenciaOperacion); k.Parameters.AddWithValue("@MedioPago", s.MedioPago);
            k.Parameters.Add("@Renglones", SqlDbType.Xml).Value = string.Concat(s.Renglones.Select((r, i) => "<r n=\"" + (i + 1) + "\" p=\"" + r.ProductoId + "\" c=\"" + r.Cantidad + "\" precio=\"" + D(r.PrecioVisto) + "\"/>"));
            if (conTotal) k.Parameters.AddWithValue("@TotalEsperado", s.TotalEsperado);
            else { k.Parameters.AddWithValue("@PuestoId", Puesto(null)); k.Parameters.AddWithValue("@UltimaEmisionVista", Sql<long>("SELECT ISNULL(MAX(id), 0) FROM dbo.VentasReferenciasEmitidas WITH (READPAST)")); }
        };
    }

    // Otra conexión retiene lo que bloquea la instrucción mientras dura la acción.
    private static void Reteniendo(string bloquear, Action accion)
    {
        using (SqlConnection otra = new SqlConnection(_cs))
        {
            otra.Open();
            SqlTransaction tx = otra.BeginTransaction();
            using (SqlCommand k = new SqlCommand(bloquear, otra, tx)) k.ExecuteNonQuery();
            try { accion(); } finally { tx.Rollback(); }
        }
    }

    // SQL directo con el login de la aplicación, saltándose Core.
    private static Exception ComoAplicacion(string sql, Action<SqlCommand> parametros = null, CommandType tipo = CommandType.Text)
    {
        return Error(() =>
        {
            using (var c = new SqlConnection(_cs + ";Pooling=False"))
            {
                c.Open(); Restringir(c);
                using (var k = new SqlCommand(sql, c) { CommandType = tipo })
                {
                    if (parametros != null) parametros(k);
                    k.ExecuteNonQuery();
                }
            }
        });
    }

    // Otra conexión toma el bloqueo de la referencia, como los procedimientos, y un segundo después escribe y confirma.
    private static void ConReferenciaEnCurso(string referencia, string escribir, Action accion)
    {
        using (SqlConnection otra = new SqlConnection(_cs))
        {
            otra.Open();
            SqlTransaction tx = otra.BeginTransaction();
            using (SqlCommand k = new SqlCommand("SELECT id FROM dbo.Ventas WITH (FORCESEEK (UX_Ventas_ReferenciaOperacion (ReferenciaOperacion)), UPDLOCK, HOLDLOCK) WHERE ReferenciaOperacion = N'" + referencia + "';", otra, tx)) k.ExecuteScalar();
            System.Threading.Tasks.Task confirmar = System.Threading.Tasks.Task.Run(() =>
            {
                System.Threading.Thread.Sleep(1000);
                using (SqlCommand k = new SqlCommand(string.Format(escribir, referencia), otra, tx)) k.ExecuteNonQuery();
                tx.Commit();
            });
            accion();
            confirmar.Wait();
        }
    }

    private static bool Numero(Exception ex, int numero) { return ex is SqlException && ((SqlException)ex).Number == numero; }
    private static bool SinPermiso(Exception ex) { return ex is SqlException && (((SqlException)ex).Number == 229 || ((SqlException)ex).Number == 230); }

    private static Producto P(string nombre) { return Ventas().ListarProductos(Autorizacion.TienePermisoActual(PermisoOperacion.GestionarProductos)).Single(p => p.Nombre == nombre); }

    private static SolicitudVenta Pedido(string referencia, string medio, params object[] pares)
    {
        SolicitudVenta s = new SolicitudVenta { ReferenciaOperacion = referencia, MedioPago = medio };
        for (int i = 0; i < pares.Length; i += 2)
        {
            Producto p = (Producto)pares[i];
            s.Renglones.Add(new RenglonSolicitud { ProductoId = p.Id, Cantidad = (int)pares[i + 1], PrecioVisto = p.Precio });
        }
        return s;
    }

    private const string Bloqueadas = "SELECT COUNT(*) FROM sys.dm_exec_requests WHERE blocking_session_id <> 0 AND database_id = DB_ID()";
    private static int Ventas_() { return Sql<int>("SELECT COUNT(*) FROM dbo.Ventas"); }
    private static string D(decimal d) { return d.ToString("0.00", CultureInfo.InvariantCulture); }

    // Suma directa en SQL, sin la vista: pagos + visitas + ventas - ventas canceladas en el rango [desde, hasta).
    private static decimal Directa(DateTime? desde = null, DateTime? hasta = null, bool conVentas = true)
    {
        string f = desde.HasValue
            ? " >= '" + desde.Value.ToString("yyyyMMdd", CultureInfo.InvariantCulture) + "' AND {0} < '" + hasta.Value.ToString("yyyyMMdd", CultureInfo.InvariantCulture) + "'"
            : null;
        Func<string, string> donde = col => f == null ? "" : " WHERE " + col + string.Format(f, col);
        return Sql<decimal>("SELECT CAST(ISNULL((SELECT SUM(Monto) FROM dbo.Pagos" + donde("Fecha") + "), 0) + ISNULL((SELECT SUM(precio) FROM dbo.Visitas" + donde("fecha") +
            "), 0)" + (conVentas ? " + ISNULL((SELECT SUM(Total) FROM dbo.Ventas" + donde("FechaHora") + "), 0) - ISNULL((SELECT SUM(v.Total) FROM dbo.VentasCanceladas c JOIN dbo.Ventas v ON v.id = c.VentaId" +
            donde("c.FechaHora") + "), 0)" : "") + " AS DECIMAL(18, 2))");
    }

    // Todo lo que muestran Inicio y Pagos, en una línea comparable.
    private static string Reportes(DateTime hoy, out Dictionary<string, decimal> valores)
    {
        Pagos_conexion p = new Pagos_conexion(_cs);
        var semana = ReportesPeriodoCalculador.CalcularSemanaLunesADomingo(hoy);
        var mes = ReportesPeriodoCalculador.CalcularRangoMes(hoy);
        valores = new Dictionary<string, decimal>
        {
            { "total", p.ObtenerTotal() },
            { "dia", p.ObtenerTotalDias(hoy) },
            { "ayer", p.ObtenerTotalIngresosRango(hoy.AddDays(-1), hoy.AddDays(-1)) },
            { "semana", p.ObtenerTotalSemana(hoy) },
            { "mes", p.ObtenerTotalMes(hoy) },
            { "rangoMes", p.ObtenerTotalIngresosRango(mes.InicioMes, mes.UltimoDiaMes) },
            { "graficaSemana", p.ObtenerPagosSemanaActual(hoy).Sum(x => x.Total) },
            { "graficaMes", p.ObtenerPagosPorSemanaDelMesActual(hoy).Sum(x => x.Total) },
            { "graficaAnios", p.ObtenerPagosPorMesDeCadaAnio().Sum(x => x.Total) },
            { "rangoSemana", p.ObtenerTotalIngresosRango(semana.Lunes, semana.Domingo) }
        };
        return string.Join(";", valores.Select(kv => kv.Key + "=" + D(kv.Value)));
    }

    // Lo propio de membresías y visitas, que no debe cambiar con las ventas.
    private static string MembresiasYVisitas(DateTime hoy)
    {
        Pagos_conexion p = new Pagos_conexion(_cs);
        DateTime desde = hoy.AddYears(-3);
        var visitas = p.ObtenerTotalesVisitasPorFecha(desde, hoy);
        return string.Join("|", p.ReportePagosConNombreMembresia(desde, hoy).Select(x => x.NombreMembresia + "=" + D(x.Monto))) +
            "|visitas=" + D(visitas.TotalVisitas) + "/" + visitas.TotalIds +
            "|pagosPeriodo=" + p.ObtenerPagosDelPeriodo(desde, hoy).Count +
            "|esperado=" + D(p.ObtenerTotalEsperadoPagado()) +
            "|recientes=" + string.Join(",", p.ObtenerActividadReciente(50).Where(a => !a.EsProducto).Select(a => a.Titulo + ":" + D(a.Monto)));
    }

    public static int Main(string[] args)
    {
        Console.OutputEncoding = new UTF8Encoding(false);
        _cs = args[0]; _login = args[1];
        string archivoBase = args[3];
        try
        {
            ConfigurarAuditoria();
            if (args[2] == "base") { Base(archivoBase); return 0; }
            if (args[2] == "sin017") { Sin017(); return 0; }
            if (args[2] == "tras016") { Tras016(); return 0; }
            if (args[2] == "vender016") { Vender016(archivoBase + ".016"); return 0; }
            if (args[2] == "anterior") { VentaAnterior(archivoBase + ".016"); return 0; }
            Correr(archivoBase);
        }
        catch (Exception ex) { Comprobar("La prueba terminó", false, ex.ToString()); }
        return 0;
    }

    // Antes de la 016: los reportes, con el código nuevo, sobre una base que aún no tiene ventas.
    private static void Base(string archivo)
    {
        using (Sesion("jefa", RolOperador.Admin))
        {
            Dictionary<string, decimal> v;
            string reportes = Reportes(DateTime.Today, out v);
            File.WriteAllText(archivo, reportes + "\n" + MembresiasYVisitas(DateTime.Today) + "\n" + D(Directa(conVentas: false)), Encoding.UTF8);
            Comprobar("Sin la migración 016, Inicio y Pagos funcionan y cuadran con pagos + visitas", v["total"] == Directa(conVentas: false) && v["total"] > 0 &&
                v["dia"] == Directa(DateTime.Today, DateTime.Today.AddDays(1), false), reportes);
            ResultadoMigraciones r = new ComprobacionMigraciones_(_cs).Comprobar();
            Comprobar("Sin la 016, el aviso de migraciones la indica", r.Faltan.Contains("016") && r.Detalle.Contains("Ventas:"), string.Join(",", r.Faltan));
            Exception sinEsquema = Error(() => Ventas().ListarProductos(false));
            Comprobar("Sin la 016, Ventas avisa que falta la migración y no falla de otra forma", sinEsquema is EsquemaIncompletoException && sinEsquema.Message.Contains("016"), Texto(sinEsquema));
        }
    }

    // Aplicación nueva sobre una base en la 016: no cobra sin poder anunciar la venta; lo demás funciona.
    private static void Sin017()
    {
        using (Sesion("jefa", RolOperador.Admin))
        {
            Ventas_conexion ventas = Ventas();
            SolicitudVenta s = new SolicitudVenta { ReferenciaOperacion = CobroReferencia.GenerarNueva(), MedioPago = "Efectivo", Renglones = { new RenglonSolicitud { ProductoId = 1, Cantidad = 1, PrecioVisto = 1m } } };
            Exception alAbrir = Error(() => ventas.ListarIntentosSinResolver()), alCobrar = Error(() => Vender(ventas, s));
            Comprobar("Con la 016 y sin la 017, abrir Ventas y cobrar avisan de la migración que falta y no se cobra",
                new[] { alAbrir, alCobrar }.All(e => e is EsquemaIncompletoException && e.Message.Contains("017") && e.Message.Contains("no se puede cobrar")) && Ventas_() == 0, Texto(alAbrir) + " / " + Texto(alCobrar));
            Exception resto = Error(() => { ventas.ListarProductos(true); ventas.ListarCategorias(true); ventas.ListarVentas(DateTime.Today, DateTime.Today); Dictionary<string, decimal> v; Reportes(DateTime.Today, out v); });
            ResultadoMigraciones r = new ComprobacionMigraciones_(_cs).Comprobar();
            Comprobar("Sin la 017 el catálogo, el historial y los reportes siguen igual, y el aviso de migraciones indica solo esa", resto == null && r.Faltan.SequenceEqual(new[] { "017" }) && r.Detalle.Contains("Ventas:"),
                Texto(resto) + " / " + r.Detalle);
        }
    }

    // Reejecutar la 016 devuelve el procedimiento anterior, que no exige la emisión: lo impide la tabla.
    private static void Tras016()
    {
        using (Sesion("recep", RolOperador.Recepcion))
        {
            int antes = Ventas_();
            Producto agua = P("Agua 1 L");
            Exception anterior = ComoAplicacion("dbo.usp_Venta_Registrar", ParametrosVenta(Token(), Pedido(CobroReferencia.GenerarNueva(), "Efectivo", agua, 1)), CommandType.StoredProcedure);
            Comprobar("Si se reejecuta la 016 después de la 017, una aplicación anterior sigue sin poder registrar una venta sin emitir", Numero(anterior, 547) && Ventas_() == antes, Texto(anterior));
            ResultadoMigraciones r = new ComprobacionMigraciones_(_cs).Comprobar();
            Exception alAnular = Error(() => Ventas().AnularReferencia(CobroReferencia.GenerarNueva()));
            Comprobar("Si se reejecuta la 016 sin la 017 después, el aviso de migraciones pide la 017 y anular lo dice", r.Faltan.SequenceEqual(new[] { "017" }) && alAnular is EsquemaIncompletoException && alAnular.Message.Contains("017"),
                string.Join(",", r.Faltan) + " / " + Texto(alAnular));
        }
    }

    // Base en la 016: vende la aplicación de entonces, sin emitir. Guarda la referencia y los reportes.
    private static void Vender016(string archivo)
    {
        using (Sesion("recep", RolOperador.Recepcion))
        {
            SolicitudVenta s = Pedido(CobroReferencia.GenerarNueva(), "Tarjeta", P("Agua 1 L"), 8);
            Exception error = ComoAplicacion("dbo.usp_Venta_Registrar", ParametrosVenta(Token(), s), CommandType.StoredProcedure);
            if (error != null) throw error;
            Dictionary<string, decimal> v;
            using (Sesion("jefa", RolOperador.Admin)) File.WriteAllLines(archivo, new[] { s.ReferenciaOperacion, Reportes(DateTime.Today, out v), D(s.TotalEsperado) });
        }
    }

    // La misma venta, ya con la 017: no tiene emisión y sigue siendo una venta como las demás.
    private static void VentaAnterior(string archivo)
    {
        string[] linea = File.ReadAllLines(archivo);
        decimal total = decimal.Parse(linea[2], CultureInfo.InvariantCulture);
        DateTime hoy = DateTime.Today;
        using (Sesion("jefa", RolOperador.Admin))
        {
            Ventas_conexion ventas = Ventas();
            Dictionary<string, decimal> antes, despues;
            string reportes = Reportes(hoy, out antes);
            Venta v = ventas.ListarVentas(hoy, hoy).SingleOrDefault(x => x.ReferenciaOperacion == linea[0]);
            bool sinEmision = Sql<int>("SELECT COUNT(*) FROM dbo.VentasReferenciasEmitidas WHERE ReferenciaOperacion = N'" + linea[0] + "'") == 0;
            Comprobar("Una venta anterior a la 017 sigue en el historial, con su comprobante, y en los reportes",
                sinEmision && v != null && !v.Cancelada && v.Total == total && ventas.ObtenerVenta(v.Id).Renglones.Single().Cantidad == 8 && reportes == linea[1] && antes["total"] == Directa(), reportes + " / " + linea[1]);
            bool cancelada = v != null && ventas.CancelarVenta(v.Id, "Anterior a la 017");
            Reportes(hoy, out despues);
            Comprobar("Una venta anterior a la 017 se puede cancelar y se resta de los reportes",
                cancelada && ventas.ListarVentas(hoy, hoy).Single(x => x.Id == v.Id).Cancelada && despues["dia"] == antes["dia"] - total && despues["total"] == antes["total"] - total && despues["total"] == Directa(),
                D(antes["total"]) + " -> " + D(despues["total"]));
        }
    }

    private static void Correr(string archivoBase)
    {
        string[] linea = File.ReadAllLines(archivoBase, Encoding.UTF8);
        DateTime hoy = DateTime.Today;
        Dictionary<string, decimal> antes = null, valores = null;

        using (Sesion("jefa", RolOperador.Admin))
        {
            Comprobar("Con la 016 y la 017, y sin ventas, Inicio y Pagos dan exactamente lo mismo que antes", Reportes(hoy, out antes) == linea[0] && MembresiasYVisitas(hoy) == linea[1],
                Reportes(hoy, out antes) + " / " + linea[0]);
            ResultadoMigraciones r = new ComprobacionMigraciones_(_cs).Comprobar();
            Comprobar("Con la 016 y la 017 el aviso de migraciones no las reclama", !r.Faltan.Concat(r.SinAcceso).Concat(r.Incompletas).Any(m => m == "016" || m == "017"), r.Detalle);
        }

        Ventas_conexion ventas = Ventas();

        // ----- Catálogo: solo administración, también saltándose Core -----
        using (Sesion("recep", RolOperador.Recepcion))
        {
            Comprobar("Recepción no puede crear, editar ni retirar categorías o productos desde Core",
                Error(() => ventas.GuardarCategoria(null, "Bebidas")) is AutorizacionException && Error(() => ventas.GuardarProducto(null, 1, "Agua", 10)) is AutorizacionException &&
                Error(() => ventas.CambiarEstadoProducto(1, false)) is AutorizacionException && Error(() => ventas.CambiarEstadoCategoria(1, false)) is AutorizacionException &&
                Error(() => ventas.ListarProductos(true)) is AutorizacionException && Error(() => ventas.CancelarVenta(1, null)) is AutorizacionException);

            byte[] token = Token();
            Exception porProcedimiento = ComoAplicacion("dbo.usp_CategoriaProducto_Guardar", k => { k.Parameters.AddWithValue("@TokenSesion", token); k.Parameters.AddWithValue("@Nombre", "Atajo"); }, CommandType.StoredProcedure);
            Exception directo = ComoAplicacion("INSERT INTO dbo.CategoriasProducto (Nombre) VALUES (N'Atajo');");
            Comprobar("El servidor tampoco deja a recepción cambiar el catálogo: ni con su token ni con SQL directo",
                Numero(porProcedimiento, 50097) && SinPermiso(directo) && Sql<int>("SELECT COUNT(*) FROM dbo.CategoriasProducto") == 0, Texto(porProcedimiento) + " / " + Texto(directo));
        }

        long bebidas, suplementos;
        Producto agua, proteina, barra;
        using (Sesion("jefa", RolOperador.Admin))
        {
            bebidas = ventas.GuardarCategoria(null, "  Bebidas ");
            suplementos = ventas.GuardarCategoria(null, "Suplementos");
            Exception doble = Error(() => ventas.GuardarCategoria(null, "bebidas"));
            Comprobar("Un administrador crea categorías; dos activas no se llaman igual", bebidas > 0 && suplementos > 0 && doble is VentasException && ((VentasException)doble).Numero == 50155 &&
                Sql<string>("SELECT Nombre FROM dbo.CategoriasProducto WHERE id = " + bebidas) == "Bebidas", Texto(doble));

            ventas.GuardarProducto(null, bebidas, "Agua 1 L", 20m);
            ventas.GuardarProducto(null, suplementos, "Proteína en polvo", 45.50m);
            ventas.GuardarProducto(null, suplementos, "Barra de proteína", 30m);
            Exception negativo = Error(() => ventas.GuardarProducto(null, bebidas, "Gratis", -1m));
            Exception tresDecimales = Error(() => ventas.GuardarProducto(null, bebidas, "Raro", 1.005m));
            Comprobar("Crea productos con precio; rechaza precios negativos o con más de dos decimales", ventas.ListarProductos(false).Count == 3 && negativo is ArgumentException && tresDecimales is ArgumentException,
                Texto(negativo));

            Exception conProductos = Error(() => ventas.CambiarEstadoCategoria(bebidas, false));
            Comprobar("No se retira una categoría con productos activos", conProductos is VentasException && ((VentasException)conProductos).Numero == 50154 &&
                ventas.ListarCategorias(false).Count == 2, Texto(conProductos));
            Comprobar("Las altas del catálogo quedan auditadas a nombre del administrador",
                Sql<int>("SELECT COUNT(*) FROM dbo.AuditoriaOperaciones WHERE categoria = N'VENTA' AND operadorUsuario = N'jefa' AND operacion IN (N'CATEGORIA_CREAR', N'PRODUCTO_CREAR')") == 5);
            agua = P("Agua 1 L");
            proteina = P("Proteína en polvo");
            barra = P("Barra de proteína");
        }


        Venta primera, segunda;
        string referencia = CobroReferencia.GenerarNueva();

        // ----- Venta en recepción -----
        using (Sesion("recep", RolOperador.Recepcion))
        {
            Comprobar("Recepción ve solo lo que se vende, sin poder ver el catálogo completo", ventas.ListarProductos(false).Count == 3 && ventas.ListarCategorias(false).Count == 2 &&
                Error(() => ventas.ListarCategorias(true)) is AutorizacionException);

            DateTime antesDeVender = DateTime.Now.AddSeconds(-5);
            primera = Vender(ventas, Pedido(referencia, "Efectivo", agua, 2, proteina, 1));
            Comprobar("Una venta con varios productos y cantidades guarda el total correcto y un solo folio",
                primera.Total == 85.50m && primera.Folio == "VTA-000001" && primera.Renglones.Count == 2 && Ventas_() == 1 &&
                Sql<int>("SELECT COUNT(*) FROM dbo.VentasDetalle WHERE VentaId = " + primera.Id) == 2 &&
                Sql<decimal>("SELECT SUM(Importe) FROM dbo.VentasDetalle WHERE VentaId = " + primera.Id) == 85.50m && !primera.EraExistente,
                primera.Folio + " " + D(primera.Total));
            Comprobar("El servidor pone la hora y el operador; queda auditada en la misma operación",
                primera.FechaHora >= antesDeVender && primera.FechaHora <= DateTime.Now.AddSeconds(5) && primera.OperadorUsuario == "recep" && primera.MedioPago == "Efectivo" &&
                Sql<int>("SELECT COUNT(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'VENTA_REGISTRAR' AND entidadId = " + primera.Id + " AND operadorUsuario = N'recep' AND detalle LIKE N'Folio=VTA-000001; Total=85.50 MXN%'") == 1,
                primera.FechaHora.ToString("s"));

            Venta repetida = Vender(ventas, Pedido(referencia, "Efectivo", agua, 2, proteina, 1));
            Comprobar("Repetir la confirmación tras una falla no duplica la venta", repetida.EraExistente && repetida.Id == primera.Id && Ventas_() == 1 &&
                Sql<int>("SELECT COUNT(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'VENTA_REGISTRAR'") == 1);

            Exception otroContenido = Error(() => Vender(ventas, Pedido(referencia, "Efectivo", agua, 3)));
            Exception otroMedio = Error(() => Vender(ventas, Pedido(referencia, "Tarjeta", agua, 2, proteina, 1)));
            Comprobar("La misma referencia con otro contenido o medio de pago se rechaza", otroContenido is VentasException && ((VentasException)otroContenido).Numero == 50153 &&
                otroMedio is VentasException && Ventas_() == 1, Texto(otroContenido));

            Exception sinMedio = Error(() => Vender(ventas, Pedido(CobroReferencia.GenerarNueva(), "", agua, 1)));
            Exception vacia = Error(() => Vender(ventas, Pedido(CobroReferencia.GenerarNueva(), "Efectivo")));
            Exception cero = Error(() => Vender(ventas, new SolicitudVenta { ReferenciaOperacion = CobroReferencia.GenerarNueva(), MedioPago = "Efectivo",
                Renglones = { new RenglonSolicitud { ProductoId = agua.Id, Cantidad = 0, PrecioVisto = agua.Precio } } }));
            Comprobar("Sin medio de pago, sin productos o con cantidad 0 no se vende", sinMedio is ArgumentException && vacia is ArgumentException && cero is ArgumentException && Ventas_() == 1);

            byte[] token = Token();
            SolicitudVenta aUnPeso = new SolicitudVenta { ReferenciaOperacion = CobroReferencia.GenerarNueva(), MedioPago = "Efectivo", Renglones = { new RenglonSolicitud { ProductoId = agua.Id, Cantidad = 5, PrecioVisto = 1m } } };
            Exception emitida = ComoAplicacion("dbo.usp_Venta_EmitirReferencia", ParametrosVenta(token, aUnPeso, false), CommandType.StoredProcedure);
            Exception precioInventado = ComoAplicacion("dbo.usp_Venta_Registrar", ParametrosVenta(token, aUnPeso), CommandType.StoredProcedure);
            Exception insertDirecto = ComoAplicacion("INSERT INTO dbo.Ventas (FechaHora, Total, MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico, ReferenciaOperacion) SELECT GETDATE(), 1, N'Efectivo', id, usuario, usuario, N'x' FROM dbo.Operadores WHERE usuario = N'recep';");
            Exception tocar = ComoAplicacion("UPDATE dbo.Ventas SET Total = 0;");
            Exception borrar = ComoAplicacion("DELETE FROM dbo.VentasDetalle;");
            Comprobar("Saltándose Core no se cobra a otro precio ni se escriben, cambian o borran ventas", emitida == null && Numero(precioInventado, 50152) && SinPermiso(insertDirecto) && SinPermiso(tocar) && SinPermiso(borrar) &&
                Ventas_() == 1 && Sql<decimal>("SELECT Total FROM dbo.Ventas WHERE id = " + primera.Id) == 85.50m, Texto(precioInventado) + " / " + Texto(tocar));

            segunda = Vender(ventas, Pedido(CobroReferencia.GenerarNueva(), "Tarjeta", barra, 1));
        }

        // ----- Precio cambiado y producto retirado -----
        using (Sesion("jefa", RolOperador.Admin))
        {
            ventas.GuardarProducto(agua.Id, bebidas, "Agua 1 L", 22m);
            Venta guardada = ventas.ObtenerVenta(primera.Id);
            Comprobar("Cambiar el precio después no altera la venta ni su comprobante",
                guardada.Total == 85.50m && guardada.Renglones.First(r => r.ProductoId == agua.Id).PrecioUnitario == 20m && guardada.Renglones.First(r => r.ProductoId == agua.Id).Importe == 40m &&
                P("Agua 1 L").Precio == 22m && Sql<int>("SELECT COUNT(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'PRODUCTO_EDITAR' AND detalle LIKE N'%Precio: 20.00 -> 22.00%'") == 1);

            ventas.CambiarEstadoProducto(barra.Id, false);
        }

        using (Sesion("recep", RolOperador.Recepcion))
        {
            string otra = CobroReferencia.GenerarNueva();
            Exception viejo = Error(() => Vender(ventas, Pedido(otra, "Efectivo", agua, 1)));
            Comprobar("Si el precio cambia mientras se vende, el sistema avisa y no cobra el importe anterior", viejo is CatalogoCambiadoException && Ventas_() == 2, Texto(viejo));

            Venta actualizada = Vender(ventas, Pedido(CobroReferencia.GenerarNueva(), "Efectivo", P("Agua 1 L"), 1));
            Comprobar("Con el precio vigente la misma venta se cobra", actualizada.Total == 22m && Ventas_() == 3);

            Exception retirado = Error(() => Vender(ventas, Pedido(CobroReferencia.GenerarNueva(), "Efectivo", barra, 1)));
            Venta anterior = ventas.ObtenerVenta(segunda.Id);
            Comprobar("Un producto retirado no se puede vender y sigue visible en ventas anteriores",
                retirado is CatalogoCambiadoException && !ventas.ListarProductos(false).Any(p => p.Id == barra.Id) && anterior.Renglones.Single().Nombre == "Barra de proteína" &&
                ventas.ListarVentas(hoy, hoy).Any(v => v.Id == segunda.Id && v.ProductosTexto == "Barra de proteína"), Texto(retirado));
        }

        // Una sesión confirmó la venta y, al ejecutarse, ya entró otra: no se cobra a su nombre (#120).
        using (Sesion("recep", RolOperador.Recepcion))
        {
            long deRecep = SesionOperador.Generacion;
            using (Sesion("jefa", RolOperador.Admin))
            {
                Exception cruzada = Error(() => Vender(ventas, Pedido(CobroReferencia.GenerarNueva(), "Efectivo", P("Agua 1 L"), 1), deRecep));
                Comprobar("Una venta confirmada en otra sesión no se registra en la actual", cruzada is AutorizacionException && Ventas_() == 3, Texto(cruzada));
            }
        }

        // ----- Reportes con ventas -----
        Func<string> cuadre = () =>
        {
            Reportes(hoy, out valores);
            var semana = ReportesPeriodoCalculador.CalcularSemanaLunesADomingo(hoy);
            var mes = ReportesPeriodoCalculador.CalcularRangoMes(hoy);
            var esperado = new Dictionary<string, decimal>
            {
                { "total", Directa() }, { "graficaAnios", Directa() },
                { "dia", Directa(hoy, hoy.AddDays(1)) }, { "ayer", Directa(hoy.AddDays(-1), hoy) },
                { "semana", Directa(semana.Lunes, semana.FinExclusivo) }, { "graficaSemana", Directa(semana.Lunes, semana.FinExclusivo) }, { "rangoSemana", Directa(semana.Lunes, semana.FinExclusivo) },
                { "mes", Directa(mes.InicioMes, mes.FinExclusivo) }, { "rangoMes", Directa(mes.InicioMes, mes.FinExclusivo) }, { "graficaMes", Directa(mes.InicioMes, mes.FinExclusivo) }
            };
            return string.Join(";", esperado.Where(kv => valores[kv.Key] != kv.Value).Select(kv => kv.Key + "=" + D(valores[kv.Key]) + " (SQL " + D(kv.Value) + ")"));
        };

        using (Sesion("jefa", RolOperador.Admin))
        {
            Pagos_conexion pagos = new Pagos_conexion(_cs);
            string diferencias = cuadre();
            var productos = pagos.ObtenerTotalesProductosPorFecha(hoy, hoy);
            Comprobar("Inicio, Pagos y la suma directa en SQL coinciden con ventas", diferencias.Length == 0 && valores["total"] == antes["total"] + 85.50m + 30m + 22m, diferencias);
            Comprobar("Pagos muestra los productos aparte", productos.TotalProductos == 137.50m && productos.Ventas == 3 && productos.Canceladas == 0, D(productos.TotalProductos) + "/" + productos.Ventas);
            Comprobar("Los cobros de membresías y visitas dan los mismos resultados que antes", MembresiasYVisitas(hoy) == linea[1], MembresiasYVisitas(hoy));
            List<ActividadReciente> recientes = pagos.ObtenerActividadReciente(50);
            Comprobar("Los movimientos recientes incluyen las ventas", recientes.Count(a => a.EsProducto) == 3 && recientes.Any(a => a.EsProducto && a.Titulo == "Agua 1 L ×2 y 1 más" && a.Monto == 85.50m),
                string.Join(", ", recientes.Where(a => a.EsProducto).Select(a => a.Titulo + "=" + D(a.Monto))));

            // El rol de la aplicación puede leer la vista de ingresos.
            Comprobar("La aplicación lee dbo.vw_Ingresos con sus permisos", ComoAplicacion("SELECT COUNT(*) FROM dbo.vw_Ingresos;") == null);
        }

        // ----- Cancelación -----
        // Venta de ayer (la escribe el DBA en la prueba): cancelarla hoy no cambia el día de ayer.
        long deAyer = Sql<long>(@"DECLARE @op BIGINT = (SELECT id FROM dbo.Operadores WHERE usuario = N'recep'), @id BIGINT;
            INSERT INTO dbo.VentasReferenciasEmitidas (ReferenciaOperacion, OperadorId, OperadorUsuario, PuestoId, Puesto, MedioPago, Renglones, ContenidoHash) VALUES (N'venta-de-ayer', @op, N'recep', NEWID(), N'PRUEBA', N'Efectivo', N'', 0x00);
            INSERT INTO dbo.Ventas (FechaHora, Total, MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico, ReferenciaOperacion)
            VALUES (DATEADD(DAY, -1, CONVERT(DATETIME, CONVERT(DATE, GETDATE()))) + '12:00', 40, N'Efectivo', @op, N'recep', N'Recepción', N'venta-de-ayer');
            SET @id = SCOPE_IDENTITY();
            INSERT INTO dbo.VentasDetalle (VentaId, Renglon, ProductoId, NombreHistorico, CategoriaHistorica, PrecioUnitario, Cantidad, Importe)
            VALUES (@id, 1, " + agua.Id + @", N'Agua 1 L', N'Bebidas', 20, 2, 40);
            SELECT @id;");

        using (Sesion("recep", RolOperador.Recepcion))
        {
            byte[] token = Token();
            Exception directo = ComoAplicacion("dbo.usp_Venta_Cancelar", k => { k.Parameters.AddWithValue("@TokenSesion", token); k.Parameters.AddWithValue("@VentaId", primera.Id); }, CommandType.StoredProcedure);
            Exception insert = ComoAplicacion("INSERT INTO dbo.VentasCanceladas (VentaId, FechaHora, OperadorId, OperadorUsuario, OperadorNombreHistorico) SELECT " + primera.Id + ", GETDATE(), id, usuario, usuario FROM dbo.Operadores WHERE usuario = N'recep';");
            Comprobar("Recepción no puede cancelar ventas: ni desde Core ni con su token ni con SQL directo", Error(() => ventas.CancelarVenta(primera.Id, "x")) is AutorizacionException &&
                Numero(directo, 50097) && SinPermiso(insert) && Sql<int>("SELECT COUNT(*) FROM dbo.VentasCanceladas") == 0, Texto(directo));
        }

        using (Sesion("jefa", RolOperador.Admin))
        {
            Dictionary<string, decimal> conVentas;
            Reportes(hoy, out conVentas);
            bool cancelada = ventas.CancelarVenta(primera.Id, "   ");
            bool otraVez = ventas.CancelarVenta(primera.Id, "de nuevo");
            bool deAyerCancelada = ventas.CancelarVenta(deAyer, "  Cliente devolvió\n el producto ");
            Venta v = ventas.ObtenerVenta(primera.Id);
            Comprobar("Un administrador cancela la venta completa, con motivo opcional; la venta se conserva",
                cancelada && !otraVez && deAyerCancelada && v.Cancelada && v.MotivoCancelacion == null && v.Renglones.Count == 2 && v.Total == 85.50m && Ventas_() == 4 &&
                Sql<int>("SELECT COUNT(*) FROM dbo.VentasCanceladas") == 2 &&
                Sql<string>("SELECT Motivo FROM dbo.VentasCanceladas WHERE VentaId = " + deAyer) == "Cliente devolvió el producto" &&
                Sql<int>("SELECT COUNT(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'VENTA_CANCELAR' AND operadorUsuario = N'jefa'") == 2);

            string diferencias = cuadre();
            Comprobar("Inicio, Pagos y la suma directa en SQL coinciden con ventas canceladas", diferencias.Length == 0, diferencias);
            Comprobar("La cancelación resta el día en que se hace; los días anteriores no cambian",
                valores["dia"] == conVentas["dia"] - 85.50m - 40m && valores["ayer"] == conVentas["ayer"] && valores["total"] == conVentas["total"] - 85.50m - 40m,
                "hoy " + D(conVentas["dia"]) + " -> " + D(valores["dia"]) + ", ayer " + D(conVentas["ayer"]) + " -> " + D(valores["ayer"]));
            var productos = new Pagos_conexion(_cs).ObtenerTotalesProductosPorFecha(hoy, hoy);
            Comprobar("Pagos muestra el neto de productos del periodo", productos.TotalProductos == 137.50m - 85.50m - 40m && productos.Ventas == 3 && productos.Canceladas == 2,
                D(productos.TotalProductos));
            Comprobar("El historial marca la venta cancelada", ventas.ListarVentas(hoy, hoy).Single(x => x.Id == primera.Id).Cancelada &&
                new Pagos_conexion(_cs).ObtenerActividadReciente(50).Any(a => a.EsProducto && a.Titulo == "Venta cancelada" && a.Monto == -85.50m));
        }

        // ----- Resultado sin confirmar: con el login de la aplicación, que no puede escribir en dbo.Ventas -----
        using (Sesion("recep", RolOperador.Recepcion))
        {
            Producto actual = P("Agua 1 L");
            string sinLeer = CobroReferencia.GenerarNueva();
            int antesDeFallar = Ventas_();
            Exception sinComprobante, alBuscar, alAnular;
            SolicitudVenta pedidoSinLeer = Pedido(sinLeer, "Efectivo", actual, 7);
            Emitir(ventas, pedidoSinLeer);
            Sql<int>("EXEC sp_rename N'dbo.VentasCanceladas', N'VentasCanceladasPrueba';");
            try
            {
                sinComprobante = Error(() => ventas.RegistrarVenta(pedidoSinLeer));
                alBuscar = Error(() => ventas.BuscarVentaPorReferencia(sinLeer));
                alAnular = Error(() => ventas.AnularReferencia(sinLeer));
            }
            finally { Sql<int>("EXEC sp_rename N'dbo.VentasCanceladasPrueba', N'VentasCanceladas';"); }
            Venta encontrada = ventas.BuscarVentaPorReferencia(sinLeer);
            Comprobar("Si la venta está registrada y falla la lectura del comprobante, al cobrar, al verificar o al anular, el error dice que quedó registrada y cuál es",
                Ventas_() == antesDeFallar + 1 && encontrada != null && encontrada.Total == 154m &&
                new[] { sinComprobante, alBuscar, alAnular }.All(e => e is VentaSinComprobanteException && ((VentaSinComprobanteException)e).VentaId == encontrada.Id),
                Texto(sinComprobante) + " / " + Texto(alBuscar) + " / " + Texto(alAnular));
            Comprobar("Una referencia sin venta se verifica como inexistente", ventas.BuscarVentaPorReferencia(CobroReferencia.GenerarNueva()) == null);

            // Otra conexión tiene el bloqueo de la referencia y aún no ha escrito nada: verificar, anular y registrar esperan a que termine.
            const string insertarVenta = @"INSERT INTO dbo.VentasReferenciasEmitidas (ReferenciaOperacion, OperadorId, OperadorUsuario, PuestoId, Puesto, MedioPago, Renglones, ContenidoHash)
                SELECT N'{0}', id, usuario, NEWID(), N'PRUEBA', N'Efectivo', N'', 0x00 FROM dbo.Operadores WHERE usuario = N'recep';
                INSERT INTO dbo.Ventas (FechaHora, Total, MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico, ReferenciaOperacion)
                SELECT GETDATE(), 1, N'Efectivo', id, usuario, usuario, N'{0}' FROM dbo.Operadores WHERE usuario = N'recep';";
            const string insertarAnulacion = "INSERT INTO dbo.VentasReferenciasAnuladas (ReferenciaOperacion, OperadorId, OperadorUsuario) SELECT N'{0}', id, usuario FROM dbo.Operadores WHERE usuario = N'recep';";
            string buscada = CobroReferencia.GenerarNueva(), anulada = CobroReferencia.GenerarNueva(), registrada = CobroReferencia.GenerarNueva();
            Venta trasEsperar = null, alAnularEnCurso = null;
            ConReferenciaEnCurso(buscada, insertarVenta, () => trasEsperar = ventas.BuscarVentaPorReferencia(buscada));
            Comprobar("Verificar espera a un registro en curso con la misma referencia", trasEsperar != null && trasEsperar.ReferenciaOperacion == buscada);
            ConReferenciaEnCurso(anulada, insertarVenta, () => alAnularEnCurso = ventas.AnularReferencia(anulada));
            Comprobar("Anular espera a un registro en curso y devuelve la venta sin anular nada", alAnularEnCurso != null && alAnularEnCurso.ReferenciaOperacion == anulada &&
                Sql<int>("SELECT COUNT(*) FROM dbo.VentasReferenciasAnuladas") == 0);
            int antesDeAnular = Ventas_();
            Exception trasAnulacion = null;
            ConReferenciaEnCurso(registrada, insertarAnulacion, () => trasAnulacion = Error(() => Vender(ventas, Pedido(registrada, "Efectivo", actual, 1))));
            Comprobar("Registrar espera a una anulación en curso de la misma referencia y se rechaza", trasAnulacion is VentasException && ((VentasException)trasAnulacion).Numero == 50156 && Ventas_() == antesDeAnular, Texto(trasAnulacion));

            string abandonada = CobroReferencia.GenerarNueva();
            Venta primeraAnulacion = ventas.AnularReferencia(abandonada), repetida2 = ventas.AnularReferencia(abandonada);
            Exception tardia = Error(() => Vender(ventas, Pedido(abandonada, "Efectivo", actual, 1)));
            byte[] token = Token();
            Exception sinToken = ComoAplicacion("dbo.usp_Venta_AnularReferencia", k => { k.Parameters.Add("@TokenSesion", SqlDbType.VarBinary, 32).Value = DBNull.Value; k.Parameters.AddWithValue("@ReferenciaOperacion", "sin-token"); }, CommandType.StoredProcedure);
            Exception directa = ComoAplicacion("DELETE FROM dbo.VentasReferenciasAnuladas;"), insertada = ComoAplicacion(string.Format(insertarAnulacion, "directa"));
            Comprobar("Una referencia anulada nunca se registra; anularla otra vez no hace nada más y queda auditada una sola vez a nombre del operador",
                primeraAnulacion == null && repetida2 == null && tardia is VentasException && ((VentasException)tardia).Numero == 50156 && Ventas_() == antesDeAnular &&
                Sql<int>("SELECT COUNT(*) FROM dbo.VentasReferenciasAnuladas WHERE ReferenciaOperacion = N'" + abandonada + "' AND OperadorUsuario = N'recep'") == 1 &&
                Sql<int>("SELECT COUNT(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'VENTA_ANULAR_REFERENCIA' AND operadorUsuario = N'recep' AND detalle = N'Ref=" + abandonada + "'") == 1, Texto(tardia));
            Comprobar("Anular exige el token de la sesión; la aplicación no escribe ni borra anulaciones con SQL directo", Numero(sinToken, 50097) && SinPermiso(directa) && SinPermiso(insertada), Texto(sinToken) + " / " + Texto(directa));

            Func<int, int> iguales = cantidad => ventas.ListarVentasIgualesRecientes(Pedido(CobroReferencia.GenerarNueva(), "Tarjeta", actual, cantidad)).Count(v => v.Id == encontrada.Id);
            int igual = iguales(7), otraCantidad = iguales(6), conOtro = ventas.ListarVentasIgualesRecientes(Pedido("x", "Efectivo", actual, 7, proteina, 1)).Count;
            Sql<int>("UPDATE dbo.Ventas SET RegistradoUtc = DATEADD(MINUTE, -11 * 60 - 55, SYSUTCDATETIME()), FechaHora = DATEADD(MINUTE, -11 * 60 - 55, SYSDATETIME()) WHERE id = " + encontrada.Id);
            int dentro = iguales(7);
            Sql<int>("UPDATE dbo.Ventas SET RegistradoUtc = DATEADD(MINUTE, -12 * 60 - 5, SYSUTCDATETIME()) WHERE id = " + encontrada.Id);
            int fuera = iguales(7);
            Sql<int>("UPDATE dbo.Ventas SET RegistradoUtc = SYSUTCDATETIME() WHERE id = " + encontrada.Id);
            using (Sesion("jefa", RolOperador.Admin)) ventas.CancelarVenta(encontrada.Id, null);
            int yaCancelada = iguales(7);
            Comprobar("Avisa de las ventas con los mismos productos y cantidades de las últimas 12 horas, sin contar canceladas",
                igual == 1 && otraCantidad == 0 && conOtro == 0 && dentro == 1 && fuera == 0 && yaCancelada == 0,
                string.Join(",", new[] { igual, otraCantidad, conOtro, dentro, fuera, yaCancelada }));
        }

        ProbarReferenciasEmitidas(ventas);
        ProbarRelevoDeLaMismaCuenta();
    }

    // ----- Cada operación es de la sesión exacta que la autorizó (#132) -----
    private static void ProbarRelevoDeLaMismaCuenta()
    {
        long categoria, vacia, producto, vendida;
        SolicitudVenta emitir, registrar, anular;
        long vista;
        using (Sesion("jefa", RolOperador.Admin))
        {
            Ventas_conexion ventas = Ventas();
            categoria = ventas.GuardarCategoria(null, "Relevo");
            vacia = ventas.GuardarCategoria(null, "Relevo vacía");
            producto = ventas.GuardarProducto(null, categoria, "Barra de relevo", 10m);
            Producto barra = P("Barra de relevo");
            vendida = Vender(ventas, Pedido(CobroReferencia.GenerarNueva(), "Efectivo", barra, 1)).Id;
            registrar = Pedido(CobroReferencia.GenerarNueva(), "Efectivo", barra, 2);
            Emitir(ventas, registrar);
            anular = Pedido(CobroReferencia.GenerarNueva(), "Efectivo", barra, 3);
            Emitir(ventas, anular);
            emitir = Pedido(CobroReferencia.GenerarNueva(), "Efectivo", barra, 4);
            vista = ventas.RevisarVenta(emitir).UltimaEmision;
        }

        // En un orden en el que todas son válidas. Cada una abre una sola conexión, ya autorizada.
        var operaciones = new Dictionary<string, Action<Ventas_conexion>>
        {
            { "anunciar", v => v.EmitirReferencia(emitir, vista) },
            { "registrar", v => { if (v.RegistrarVenta(registrar).EraExistente) throw new InvalidOperationException("ya existía"); } },
            { "anular", v => { if (v.AnularReferencia(anular.ReferenciaOperacion) != null) throw new InvalidOperationException("no anuló"); } },
            { "cancelar", v => { if (!v.CancelarVenta(vendida, null)) throw new InvalidOperationException("ya cancelada"); } },
            { "guardar producto", v => v.GuardarProducto(producto, categoria, "Barra de relevo", 11m) },
            { "retirar producto", v => v.CambiarEstadoProducto(producto, false) },
            { "guardar categoría", v => v.GuardarCategoria(categoria, "Relevo editada") },
            { "retirar categoría", v => v.CambiarEstadoCategoria(vacia, false) }
        };
        const string estado = @"SELECT CONCAT((SELECT * FROM dbo.CategoriasProducto ORDER BY id FOR XML PATH('c')), (SELECT * FROM dbo.Productos ORDER BY id FOR XML PATH('p')),
            (SELECT COUNT(*) FROM dbo.Ventas), N'|', (SELECT COUNT(*) FROM dbo.VentasCanceladas), N'|', (SELECT COUNT(*) FROM dbo.VentasReferenciasEmitidas), N'|', (SELECT COUNT(*) FROM dbo.VentasReferenciasAnuladas), N'|',
            (SELECT COUNT(*) FROM dbo.AuditoriaOperaciones WHERE resultado = N'EXITOSO'))";
        Func<Action<SqlConnection>, Ventas_conexion> con = alAbrir => (Ventas_conexion)Activator.CreateInstance(typeof(Ventas_conexion), Todo, null,
            new object[] { _cs + ";Pooling=False", (Action<SqlConnection>)(c => { Restringir(c); alAbrir(c); }), (Guid?)Puesto(null) }, null);

        List<string> fallos = ConRelevo("jefa", estado, operaciones.ToDictionary(o => o.Key, o => (Action<Action>)(relevar => o.Value(con(c => relevar())))));
        Comprobar("Si la misma cuenta sale y vuelve a entrar con la operación ya autorizada, no se vende, anula, cancela ni cambia el catálogo, y no se cierra la sesión nueva", fallos.Count == 0, string.Join(" | ", fallos));

        // La sesión cambia con la operación ya confirmada: se da por hecha.
        List<string> trasConfirmar = new List<string>();
        foreach (var operacion in operaciones)
        {
            using (Sesion("jefa", RolOperador.Admin))
            {
                OperadorAutenticado entra = Entrante("jefa", RolOperador.Admin);
                string antes = Sql<string>(estado);
                Exception ex = Error(() => operacion.Value(con(c => c.StateChange += (o, e) => { if (e.CurrentState == ConnectionState.Closed) Relevar(entra); })));
                if (ex != null || Sql<string>(estado) == antes || !ReferenceEquals(SesionOperador.Actual, entra)) trasConfirmar.Add(operacion.Key + ": " + Texto(ex));
            }
        }
        Comprobar("Si la sesión cambia con la operación ya confirmada en SQL, no se presenta como fallida", trasConfirmar.Count == 0, string.Join(" | ", trasConfirmar));
    }

    // ----- La venta se anuncia en el servidor antes de cobrarla (#129) -----
    private static void ProbarReferenciasEmitidas(Ventas_conexion ventas)
    {
        Producto agua, proteina;
        Func<string, int> emitidas = referencia => Sql<int>("SELECT COUNT(*) FROM dbo.VentasReferenciasEmitidas WHERE ReferenciaOperacion = N'" + referencia + "'");
        using (Sesion("recep", RolOperador.Recepcion))
        {
            agua = P("Agua 1 L"); proteina = P("Proteína en polvo");
            // Las que rechazó el servidor en las pruebas anteriores: la pantalla las anula.
            foreach (IntentoVenta i in ventas.ListarIntentosSinResolver()) ventas.AnularReferencia(i.ReferenciaOperacion);

            byte[] token = Token();
            int antes = Ventas_();
            SolicitudVenta sinEmitir = Pedido(CobroReferencia.GenerarNueva(), "Efectivo", agua, 1);
            Exception anterior = ComoAplicacion("dbo.usp_Venta_Registrar", ParametrosVenta(token, sinEmitir), CommandType.StoredProcedure);
            Exception desdeCore = Error(() => ventas.RegistrarVenta(sinEmitir));
            Comprobar("Una aplicación anterior, que no emite la referencia, no puede cobrar y el error dice que hay que actualizarla",
                Numero(anterior, 50158) && anterior.Message.Contains("Actualízala") && desdeCore is VentasException && ((VentasException)desdeCore).Numero == 50158 && Ventas_() == antes, Texto(anterior));

            SolicitudVenta s = Pedido(CobroReferencia.GenerarNueva(), "Tarjeta", agua, 2, proteina, 1);
            Emitir(ventas, s);
            Emitir(ventas, s);
            Exception otroContenido = Error(() => Emitir(ventas, Pedido(s.ReferenciaOperacion, "Tarjeta", agua, 3)));
            Exception otroAlRegistrar = Error(() => ventas.RegistrarVenta(Pedido(s.ReferenciaOperacion, "Tarjeta", agua, 3)));
            Exception otroMedio = Error(() => ventas.RegistrarVenta(Pedido(s.ReferenciaOperacion, "Efectivo", agua, 2, proteina, 1)));
            Exception sinToken = ComoAplicacion("dbo.usp_Venta_EmitirReferencia", k => { ParametrosVenta(token, Pedido("sin-token", "Efectivo", agua, 1), false)(k); k.Parameters["@TokenSesion"].Value = new byte[32]; }, CommandType.StoredProcedure);
            Exception directa = ComoAplicacion("INSERT INTO dbo.VentasReferenciasEmitidas (ReferenciaOperacion, OperadorId, OperadorUsuario, PuestoId, Puesto, MedioPago, Renglones, ContenidoHash) VALUES (N'directa', 1, N'recep', NEWID(), N'x', N'Efectivo', N'', 0x00);");
            Exception borrar = ComoAplicacion("DELETE FROM dbo.VentasReferenciasEmitidas;");
            Comprobar("Emitir guarda una sola vez operador, puesto y productos, no cobra nada, y ni emitir ni registrar aceptan después otro contenido",
                emitidas(s.ReferenciaOperacion) == 1 && Ventas_() == antes && new[] { otroContenido, otroAlRegistrar, otroMedio }.All(e => e is VentasException && ((VentasException)e).Numero == 50153) &&
                Sql<int>("SELECT COUNT(*) FROM dbo.VentasReferenciasEmitidas WHERE ReferenciaOperacion = N'" + s.ReferenciaOperacion + "' AND OperadorUsuario = N'recep' AND Puesto <> N'' AND ABS(DATEDIFF(SECOND, EmitidaUtc, SYSUTCDATETIME())) < 60") == 1,
                Texto(otroContenido) + " / " + Texto(otroAlRegistrar));
            Comprobar("Emitir exige el token de la sesión; la aplicación no escribe ni borra emisiones con SQL directo", Numero(sinToken, 50097) && SinPermiso(directa) && SinPermiso(borrar), Texto(sinToken) + " / " + Texto(directa));

            // Qué ve cada puesto de una venta anunciada y sin resolver, según el tiempo que lleva.
            SolicitudVenta repetida = Pedido(CobroReferencia.GenerarNueva(), "Efectivo", proteina, 1, agua, 2), distinta = Pedido(CobroReferencia.GenerarNueva(), "Efectivo", agua, 2);
            Func<string, string> visto = puesto =>
            {
                IntentoVenta i = Ventas(puesto).ListarIntentosSinResolver().SingleOrDefault(x => x.ReferenciaOperacion == s.ReferenciaOperacion);
                return i == null ? "nada" : (i.EsDeEstePuesto ? "propio" : "ajeno") + (i.EsReciente ? "+reciente" : "") + (i.ImpideCobrar(repetida) ? "+impide la misma" : "") + (i.ImpideCobrar(distinta) ? "+impide otra" : "");
            };
            Action<int> hace = minutos => Sql<int>("UPDATE dbo.VentasReferenciasEmitidas SET EmitidaUtc = DATEADD(MINUTE, -" + minutos + ", SYSUTCDATETIME()) WHERE ReferenciaOperacion = N'" + s.ReferenciaOperacion + "'");
            Func<string, Exception> anular = puesto => Error(() => Ventas(puesto).AnularReferencia(s.ReferenciaOperacion));
            string propio = visto(null), ajeno = visto("CAJA-2");
            // Un equipo con el mismo nombre no es el mismo puesto, y este lo sigue siendo aunque cambie de nombre.
            string mismoNombre = Sql<string>("SELECT Puesto FROM dbo.VentasReferenciasEmitidas WHERE ReferenciaOperacion = N'" + s.ReferenciaOperacion + "'");
            Func<Ventas_conexion, bool> esPropio = c => c.ListarIntentosSinResolver().Single(i => i.ReferenciaOperacion == s.ReferenciaOperacion).EsDeEstePuesto;
            Comprobar("El puesto es la instalación y no el nombre del equipo", !esPropio(Ventas("CAJA-2", mismoNombre)) && esPropio(Ventas(null, "RENOMBRADO")), mismoNombre);
            Exception ajenaReciente = Error(() => Ventas("CAJA-2", mismoNombre).AnularReferencia(s.ReferenciaOperacion));
            Exception sinPuesto = ComoAplicacion("dbo.usp_Venta_AnularReferencia", k => { k.Parameters.AddWithValue("@TokenSesion", token); k.Parameters.AddWithValue("@ReferenciaOperacion", s.ReferenciaOperacion); }, CommandType.StoredProcedure);
            Comprobar("El servidor no anula lo que otro puesto anunció hace menos de 5 minutos, aunque se llame al procedimiento directamente",
                ajenaReciente is VentasException && ((VentasException)ajenaReciente).Numero == 50161 && Numero(sinPuesto, 50161) &&
                Sql<int>("SELECT COUNT(*) FROM dbo.VentasReferenciasAnuladas WHERE ReferenciaOperacion = N'" + s.ReferenciaOperacion + "'") == 0, Texto(ajenaReciente) + " / " + Texto(sinPuesto));
            hace(6);
            string propioDespues = visto(null), ajenoDespues = visto("CAJA-2");
            hace(12 * 60 + 5);
            string viejo = visto(null);
            hace(0);
            Comprobar("Sin resolver, impide cobrar en su puesto; en otro, solo la misma venta y pasados 5 minutos; a las 12 horas ya no cuenta",
                propio == "propio+reciente+impide la misma+impide otra" && ajeno == "ajeno+reciente" && propioDespues == "propio+impide la misma+impide otra" && ajenoDespues == "ajeno+impide la misma" && viejo == "nada",
                string.Join(" | ", propio, ajeno, propioDespues, ajenoDespues, viejo));

            IntentoVenta recuperado = ventas.ListarIntentosSinResolver().Single();
            Venta alReintentar = ventas.RegistrarVenta(recuperado.CrearSolicitud());
            Comprobar("El intento guardado basta para reintentarlo con su referencia, y registrado deja de estar pendiente",
                recuperado.OperadorUsuario == "recep" && recuperado.Renglones.Select(r => r.Nombre).SequenceEqual(new[] { "Agua 1 L", "Proteína en polvo" }) && alReintentar.ReferenciaOperacion == s.ReferenciaOperacion &&
                alReintentar.Total == s.TotalEsperado && alReintentar.MedioPago == "Tarjeta" && Ventas_() == antes + 1 && ventas.ListarIntentosSinResolver().Count == 0);
        }

        using (Sesion("recep", RolOperador.Recepcion))
        {
            int antes = Ventas_();
            Action<string, int> hace = (referencia, minutos) => Sql<int>("UPDATE dbo.VentasReferenciasEmitidas SET EmitidaUtc = DATEADD(MINUTE, -" + minutos + ", SYSUTCDATETIME()) WHERE ReferenciaOperacion = N'" + referencia + "'");

            // Si se pierde el identificador, el intento propio pasa a ser de otro puesto: se puede anular pasado el margen.
            SolicitudVenta perdida = Pedido(CobroReferencia.GenerarNueva(), "Efectivo", agua, 9);
            Emitir(ventas, perdida);
            Exception antesDelMargen = Error(() => Ventas("reinstalado").AnularReferencia(perdida.ReferenciaOperacion));
            hace(perdida.ReferenciaOperacion, 6);
            Exception despuesDelMargen = Error(() => Ventas("reinstalado").AnularReferencia(perdida.ReferenciaOperacion));
            Comprobar("Un intento de un puesto que perdió su identificador se puede anular pasado el margen", antesDelMargen is VentasException && despuesDelMargen == null &&
                Error(() => ventas.RegistrarVenta(perdida)) is VentasException && Ventas_() == antes, Texto(antesDelMargen) + " / " + Texto(despuesDelMargen));

            // El límite del registro es el de la consulta: lo que ya no se muestra como sin resolver no puede registrarse.
            SolicitudVenta caducada = Pedido(CobroReferencia.GenerarNueva(), "Efectivo", agua, 9), aTiempo = Pedido(CobroReferencia.GenerarNueva(), "Efectivo", agua, 10);
            Emitir(ventas, caducada); hace(caducada.ReferenciaOperacion, 12 * 60 + 1);
            Emitir(ventas, aTiempo); hace(aTiempo.ReferenciaOperacion, 12 * 60 - 1);
            List<string> vistas = ventas.ListarIntentosSinResolver().Select(i => i.ReferenciaOperacion).ToList();
            Exception alRegistrar = Error(() => ventas.RegistrarVenta(caducada));
            bool registrada = ventas.RegistrarVenta(aTiempo) != null;
            Comprobar("A las 12 horas un intento deja de mostrarse y desde entonces el servidor ya no lo registra",
                vistas.SequenceEqual(new[] { aTiempo.ReferenciaOperacion }) && alRegistrar is VentasException && ((VentasException)alRegistrar).Numero == 50156 && registrada && Ventas_() == antes + 1, Texto(alRegistrar));

            // Dos ventanas con la misma venta en pantalla: una cobra y la otra acepta después su pregunta, abierta desde antes.
            antes = Ventas_();
            SolicitudVenta una = Pedido(CobroReferencia.GenerarNueva(), "Efectivo", agua, 11, proteina, 1), otra = Pedido(CobroReferencia.GenerarNueva(), "Tarjeta", proteina, 1, agua, 11);
            RevisionVenta vistaPorUna = ventas.RevisarVenta(una), vistaPorOtra = Ventas("CAJA-2").RevisarVenta(otra);
            ventas.EmitirReferencia(una, vistaPorUna.UltimaEmision);
            Exception enCurso = Error(() => Ventas("CAJA-2").EmitirReferencia(otra, vistaPorOtra.UltimaEmision));
            ventas.RegistrarVenta(una);
            Exception yaRegistrada = Error(() => Ventas("CAJA-2").EmitirReferencia(otra, vistaPorOtra.UltimaEmision));
            bool distintaPasa = Error(() => ventas.EmitirReferencia(Pedido(CobroReferencia.GenerarNueva(), "Efectivo", agua, 11), vistaPorUna.UltimaEmision)) == null;
            vistaPorOtra = Ventas("CAJA-2").RevisarVenta(otra);
            Comprobar("Si otra ventana u otro puesto empezó o cobró la misma venta después de revisarla, el servidor la rechaza y al revisar otra vez se ve",
                new[] { enCurso, yaRegistrada }.All(e => e is VentasException && ((VentasException)e).Numero == VentasException.OtraIgual) && emitidas(otra.ReferenciaOperacion) == 0 && distintaPasa && Ventas_() == antes + 1 &&
                vistaPorOtra.Iguales.Any(v => v.ReferenciaOperacion == una.ReferenciaOperacion), Texto(enCurso) + " / " + Texto(yaRegistrada));
            Ventas("CAJA-2").EmitirReferencia(otra, vistaPorOtra.UltimaEmision);
            Ventas("CAJA-2").RegistrarVenta(otra);
            Venta seguida = Vender(ventas, Pedido(CobroReferencia.GenerarNueva(), "Efectivo", agua, 11, proteina, 1));
            Comprobar("Vista la anterior, otra venta igual se cobra; dos seguidas en el mismo puesto, también", !seguida.EraExistente && Ventas_() == antes + 3);
            foreach (IntentoVenta i in ventas.ListarIntentosSinResolver()) ventas.AnularReferencia(i.ReferenciaOperacion);
        }

        // El intento caduca mientras espera el bloqueo de sus productos.
        using (Sesion("recep", RolOperador.Recepcion))
        {
            int antes = Ventas_();
            SolicitudVenta alLimite = Pedido(CobroReferencia.GenerarNueva(), "Efectivo", agua, 13);
            Emitir(ventas, alLimite);
            Action<SqlCommand> parametros = ParametrosVenta(Token(), alLimite);
            string vigente = "SELECT CASE WHEN EmitidaUtc > DATEADD(HOUR, -12, SYSUTCDATETIME()) THEN 1 ELSE 0 END FROM dbo.VentasReferenciasEmitidas WHERE ReferenciaOperacion = N'" + alLimite.ReferenciaOperacion + "'";
            System.Threading.Tasks.Task<Exception> registro = null;
            bool esperaba = false, vigenteAlEsperar = false;
            Reteniendo("UPDATE dbo.Productos SET Precio = Precio WHERE id = " + agua.Id + ";", () =>
            {
                Sql<int>("UPDATE dbo.VentasReferenciasEmitidas SET EmitidaUtc = DATEADD(SECOND, 4, DATEADD(HOUR, -12, SYSUTCDATETIME())) WHERE ReferenciaOperacion = N'" + alLimite.ReferenciaOperacion + "'");
                registro = System.Threading.Tasks.Task.Run(() => ComoAplicacion("dbo.usp_Venta_Registrar", parametros, CommandType.StoredProcedure));
                for (int i = 0; i < 60 && Sql<int>(Bloqueadas) == 0; i++) System.Threading.Thread.Sleep(50);
                vigenteAlEsperar = Sql<int>(vigente) == 1;
                for (int i = 0; i < 100 && Sql<int>(vigente) == 1; i++) System.Threading.Thread.Sleep(50);
                esperaba = !registro.IsCompleted;
            });
            Comprobar("Un intento que cumple las 12 horas mientras espera a sus productos no se registra", vigenteAlEsperar && esperaba && Numero(registro.Result, 50156) && Ventas_() == antes,
                "vigente al esperar=" + vigenteAlEsperar + ", esperaba=" + esperaba + ", " + Texto(registro.Result));
        }

        // Con bloqueos, sin versiones de fila: una anulación sin confirmar solo hace esperar a quien vende lo mismo.
        using (Sesion("jefa", RolOperador.Admin))
        {
            byte[] deJefa = Token();
            using (Sesion("recep", RolOperador.Recepcion))
            {
                SolicitudVenta anulada = Pedido(CobroReferencia.GenerarNueva(), "Efectivo", agua, 14), igual = Pedido(CobroReferencia.GenerarNueva(), "Efectivo", agua, 14), distinta = Pedido(CobroReferencia.GenerarNueva(), "Efectivo", agua, 15);
                Action<SqlCommand> parametrosIgual = ParametrosVenta(Token(), igual, false), parametrosDistinta = ParametrosVenta(deJefa, distinta, false);
                long vista = ventas.RevisarVenta(anulada).UltimaEmision;
                Emitir(ventas, anulada);
                System.Threading.Tasks.Task<Exception> tareaIgual = null;
                Exception alEmitirDistinta = null;
                bool igualEspera = false;
                System.Diagnostics.Stopwatch reloj = new System.Diagnostics.Stopwatch();
                Reteniendo("INSERT INTO dbo.VentasReferenciasAnuladas (ReferenciaOperacion, OperadorId, OperadorUsuario) SELECT N'" + anulada.ReferenciaOperacion + "', id, usuario FROM dbo.Operadores WHERE usuario = N'jefa';", () =>
                {
                    tareaIgual = System.Threading.Tasks.Task.Run(() => ComoAplicacion("dbo.usp_Venta_EmitirReferencia", k => { parametrosIgual(k); k.Parameters["@UltimaEmisionVista"].Value = vista; }, CommandType.StoredProcedure));
                    for (int i = 0; i < 100 && Sql<int>(Bloqueadas) == 0; i++) System.Threading.Thread.Sleep(50);
                    reloj.Start();
                    alEmitirDistinta = ComoAplicacion("dbo.usp_Venta_EmitirReferencia", parametrosDistinta, CommandType.StoredProcedure);
                    reloj.Stop();
                    igualEspera = !tareaIgual.IsCompleted;
                });
                Comprobar("Con una anulación sin confirmar, la misma venta espera y una distinta se anuncia enseguida", alEmitirDistinta == null && reloj.ElapsedMilliseconds < 3000 && igualEspera && Numero(tareaIgual.Result, 50159) &&
                    Sql<int>("SELECT CAST(is_read_committed_snapshot_on AS INT) FROM sys.databases WHERE database_id = DB_ID()") == 0,
                    "distinta: " + Texto(alEmitirDistinta) + " en " + reloj.ElapsedMilliseconds + " ms; igual esperaba=" + igualEspera + ", " + Texto(tareaIgual.Result));

                // Una emisión sin confirmar puede tener un id menor que otra distinta ya confirmada: lo que vio el operador se mide entre las iguales.
                SolicitudVenta lenta = Pedido(CobroReferencia.GenerarNueva(), "Efectivo", agua, 16), rapida = Pedido(CobroReferencia.GenerarNueva(), "Efectivo", agua, 17), repetida = Pedido(CobroReferencia.GenerarNueva(), "Efectivo", agua, 16);
                RevisionVenta revision;
                using (SqlConnection c = new SqlConnection(_cs))
                {
                    c.Open();
                    SqlTransaction tx = c.BeginTransaction();
                    using (SqlCommand k = new SqlCommand("dbo.usp_Venta_EmitirReferencia", c, tx) { CommandType = CommandType.StoredProcedure }) { ParametrosVenta(deJefa, lenta, false)(k); k.ExecuteNonQuery(); }
                    Emitir(ventas, rapida);
                    revision = ventas.RevisarVenta(repetida);
                    tx.Commit();
                }
                Exception trasConfirmar = Error(() => ventas.EmitirReferencia(repetida, revision.UltimaEmision));
                Comprobar("Una venta igual confirmada después de revisarla se detecta aunque entretanto se anunciara otra distinta", trasConfirmar is VentasException && ((VentasException)trasConfirmar).Numero == VentasException.OtraIgual && emitidas(repetida.ReferenciaOperacion) == 0, Texto(trasConfirmar));
                foreach (IntentoVenta i in ventas.ListarIntentosSinResolver()) ventas.AnularReferencia(i.ReferenciaOperacion);
            }
        }

        // Dos emisiones iguales a la vez, la primera aún sin confirmar. Con versiones de fila la segunda no la vería: tiene que esperarla.
        SqlConnection.ClearAllPools();
        Sql<int>("DECLARE @s NVARCHAR(400) = N'ALTER DATABASE ' + QUOTENAME(DB_NAME()) + N' SET READ_COMMITTED_SNAPSHOT ON WITH ROLLBACK IMMEDIATE;'; EXEC (@s);");
        try
        {
            using (Sesion("jefa", RolOperador.Admin))
            {
                byte[] deJefa = Token();
                using (Sesion("recep", RolOperador.Recepcion))
                {
                    SolicitudVenta una = Pedido(CobroReferencia.GenerarNueva(), "Efectivo", agua, 12), otra = Pedido(CobroReferencia.GenerarNueva(), "Efectivo", agua, 12);
                    byte[] deRecep = Token();
                    Action<SqlCommand> parametrosOtra = ParametrosVenta(deRecep, otra, false);
                    long vista = Sql<long>("SELECT ISNULL(MAX(id), 0) FROM dbo.VentasReferenciasEmitidas");
                    System.Threading.Tasks.Task<Exception> segunda;
                    bool esperaba;
                    using (SqlConnection c = new SqlConnection(_cs))
                    {
                        c.Open();
                        SqlTransaction tx = c.BeginTransaction();
                        using (SqlCommand k = new SqlCommand("dbo.usp_Venta_EmitirReferencia", c, tx) { CommandType = CommandType.StoredProcedure }) { ParametrosVenta(deJefa, una, false)(k); k.ExecuteNonQuery(); }
                        segunda = System.Threading.Tasks.Task.Run(() => ComoAplicacion("dbo.usp_Venta_EmitirReferencia", k => { parametrosOtra(k); k.Parameters["@UltimaEmisionVista"].Value = vista; }, CommandType.StoredProcedure));
                        esperaba = !segunda.Wait(1500);
                        tx.Commit();
                    }
                    Comprobar("Dos emisiones iguales a la vez van de una en una: solo pasa la primera", esperaba && Numero(segunda.Result, 50159) && emitidas(una.ReferenciaOperacion) == 1 && emitidas(otra.ReferenciaOperacion) == 0,
                        "esperaba=" + esperaba + ", " + Texto(segunda.Result));
                    ventas.AnularReferencia(una.ReferenciaOperacion);
                }
            }
        }
        finally
        {
            SqlConnection.ClearAllPools();
            Sql<int>("DECLARE @s NVARCHAR(400) = N'ALTER DATABASE ' + QUOTENAME(DB_NAME()) + N' SET READ_COMMITTED_SNAPSHOT OFF WITH ROLLBACK IMMEDIATE;'; EXEC (@s);");
        }

        // El identificador de la instalación se guarda y no cambia; si se pierde o no se puede guardar, hay otro.
        {
            MethodInfo obtener = typeof(Ventas_conexion).Assembly.GetType("Gym_System.Core.IdentificadorPuesto").GetMethod("Obtener", Todo);
            string carpeta = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "puesto"), ocupada = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "ocupada");
            Func<string, Guid> leer = c => (Guid)obtener.Invoke(null, new object[] { c });
            Guid primero = leer(carpeta), segundo = leer(carpeta);
            int archivos = Directory.GetFiles(carpeta).Length;
            File.WriteAllText(Path.Combine(carpeta, "puesto.txt"), "dañado");
            Guid reparado = leer(carpeta), trasReparar = leer(carpeta);
            // De solo lectura no se puede reescribir, pero el que ya tiene sigue siendo el de este puesto.
            File.SetAttributes(Path.Combine(carpeta, "puesto.txt"), FileAttributes.ReadOnly);
            Guid soloLectura = leer(carpeta);
            File.SetAttributes(Path.Combine(carpeta, "puesto.txt"), FileAttributes.Normal);
            File.WriteAllText(ocupada, "no es una carpeta");
            Guid sinGuardar = leer(ocupada);
            Comprobar("El identificador del puesto se conserva entre ejecuciones, también si el archivo es de solo lectura; dañado o sin poder guardarse, se usa otro", primero != Guid.Empty && primero == segundo && archivos == 1 &&
                reparado != primero && reparado != Guid.Empty && reparado == trasReparar && soloLectura == reparado && sinGuardar != Guid.Empty, primero + " / " + reparado + " / " + sinGuardar);
        }

        // Varias instancias que arrancan a la vez, sin archivo o con uno dañado, acaban con el mismo identificador.
        {
            MethodInfo obtener = typeof(Ventas_conexion).Assembly.GetType("Gym_System.Core.IdentificadorPuesto").GetMethod("Obtener", Todo);
            string carpeta = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "carrera"), ruta = Path.Combine(carpeta, "puesto.txt");
            Guid deOtra = Guid.NewGuid();
            List<string> distintos = new List<string>();
            foreach (string inicial in new[] { null, "dañado" })
            {
                // La otra instancia ya creó el archivo (o está sustituyendo el dañado) y aún no ha terminado de escribirlo.
                Directory.CreateDirectory(carpeta);
                if (inicial != null) File.WriteAllText(ruta, inicial);
                System.Threading.Tasks.Task<Guid> esta;
                using (FileStream f = new FileStream(ruta, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None))
                {
                    esta = System.Threading.Tasks.Task.Run(() => (Guid)obtener.Invoke(null, new object[] { carpeta }));
                    esta.Wait(200);
                    byte[] suyo = Encoding.ASCII.GetBytes(deOtra.ToString("D"));
                    f.SetLength(0); f.Write(suyo, 0, suyo.Length);
                }
                if (esta.Result != deOtra || File.ReadAllText(ruta) != deOtra.ToString("D")) distintos.Add("escribiendo otra (" + (inicial ?? "sin archivo") + "): " + esta.Result);
                Directory.Delete(carpeta, true);

                for (int vuelta = 0; vuelta < 25; vuelta++)
                {
                    if (inicial != null) { Directory.CreateDirectory(carpeta); File.WriteAllText(ruta, inicial); }
                    Guid[] ids = new Guid[6];
                    System.Threading.Barrier salida = new System.Threading.Barrier(ids.Length);
                    System.Threading.Thread[] hilos = Enumerable.Range(0, ids.Length).Select(i => new System.Threading.Thread(() => { salida.SignalAndWait(); ids[i] = (Guid)obtener.Invoke(null, new object[] { carpeta }); })).ToArray();
                    foreach (System.Threading.Thread h in hilos) h.Start();
                    foreach (System.Threading.Thread h in hilos) h.Join();
                    if (ids.Distinct().Count() != 1 || File.ReadAllText(ruta) != ids[0].ToString("D")) distintos.Add("a la vez (" + (inicial ?? "sin archivo") + "): " + ids.Distinct().Count());
                    Directory.Delete(carpeta, true);
                }
            }
            Comprobar("Varias instancias que arrancan a la vez usan el mismo identificador, sin archivo o con uno dañado", distintos.Count == 0, distintos.Count + " fallos; " + distintos.FirstOrDefault());
        }

        // La aplicación se cerró con el intento retenido en SQL. Al reabrirla, sin nada en memoria, se repite la misma venta.
        foreach (bool terminaAntes in new[] { false, true })
        {
            SolicitudVenta primera;
            byte[] tokenPrimera;
            using (Sesion("recep", RolOperador.Recepcion))
            {
                primera = Pedido(CobroReferencia.GenerarNueva(), "Efectivo", agua, 4);
                Emitir(ventas, primera);
                tokenPrimera = Token();
                int antes = Ventas_();
                System.Threading.Tasks.Task<Exception> intento = null;
                string detalle = "";
                bool avisa = false;
                Venta alAnular = null;
                Action reabrir = () =>
                {
                    using (Sesion("jefa", RolOperador.Admin))
                    {
                        SolicitudVenta otraVez = Pedido(CobroReferencia.GenerarNueva(), "Efectivo", agua, 4);
                        IntentoVenta sinResolver = Ventas().ListarIntentosSinResolver().SingleOrDefault(i => i.ImpideCobrar(otraVez));
                        // Sin el aviso solo quedaría la consulta de ventas iguales, que aún no ve nada, y se cobraría.
                        detalle = "intento visto=" + (sinResolver != null) + ", ventas iguales=" + Ventas().ListarVentasIgualesRecientes(otraVez).Count;
                        avisa = sinResolver != null && sinResolver.ReferenciaOperacion == primera.ReferenciaOperacion;
                        if (!terminaAntes)
                        {
                            if (avisa) alAnular = Ventas().AnularReferencia(sinResolver.ReferenciaOperacion);
                            Vender(Ventas(), otraVez);
                        }
                    }
                };
                Reteniendo("SELECT nombreCompleto FROM dbo.Operadores WITH (UPDLOCK, HOLDLOCK) WHERE usuario = N'recep';", () =>
                {
                    intento = System.Threading.Tasks.Task.Run(() => ComoAplicacion("dbo.usp_Venta_Registrar", ParametrosVenta(tokenPrimera, primera), CommandType.StoredProcedure));
                    for (int i = 0; i < 100 && Sql<int>("SELECT COUNT(*) FROM sys.dm_exec_requests WHERE blocking_session_id <> 0") == 0; i++) System.Threading.Thread.Sleep(50);
                    reabrir();
                });
                Exception resultado = intento.Result;
                if (terminaAntes) using (Sesion("jefa", RolOperador.Admin)) alAnular = Ventas().AnularReferencia(primera.ReferenciaOperacion);
                detalle += ", intento retenido: " + Texto(resultado) + ", ventas=" + (Ventas_() - antes);
                if (terminaAntes)
                    Comprobar("Si el intento retenido termina registrándose antes de anularlo, anular devuelve esa venta y hay una sola", avisa && resultado == null && alAnular != null && alAnular.ReferenciaOperacion == primera.ReferenciaOperacion && Ventas_() == antes + 1, detalle);
                else
                    Comprobar("Con el intento retenido en SQL y la aplicación reabierta, se reconoce, se anula y repetir la venta deja una sola", avisa && alAnular == null && Numero(resultado, 50156) && Ventas_() == antes + 1, detalle);
            }
        }

        using (Sesion("recep", RolOperador.Recepcion))
        {
            // El intento ya escribió la venta y no ha confirmado: se ve como sin resolver, sin esperarlo.
            SolicitudVenta s = Pedido(CobroReferencia.GenerarNueva(), "Efectivo", agua, 5);
            Emitir(ventas, s);
            System.Diagnostics.Stopwatch reloj = new System.Diagnostics.Stopwatch();
            bool sinResolver = false;
            Reteniendo("INSERT INTO dbo.Ventas (FechaHora, Total, MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico, ReferenciaOperacion) SELECT GETDATE(), 1, N'Efectivo', id, usuario, usuario, N'" + s.ReferenciaOperacion + "' FROM dbo.Operadores WHERE usuario = N'recep';", () =>
            {
                reloj.Start();
                sinResolver = Ventas("CAJA-2").ListarIntentosSinResolver().Any(i => i.ReferenciaOperacion == s.ReferenciaOperacion);
                reloj.Stop();
            });
            Comprobar("Buscar intentos sin resolver no espera a una venta en curso de otro puesto: la cuenta como sin resolver", sinResolver && reloj.ElapsedMilliseconds < 5000, reloj.ElapsedMilliseconds + " ms");

            // Un bloqueo largo: el servidor deja de esperar antes que la aplicación y la venta no se da por no cobrada.
            int antes = Ventas_();
            Exception alRegistrar = null, alAnular = null;
            long msRegistrar = 0, msAnular = 0;
            Reteniendo("UPDATE dbo.Productos SET Precio = Precio WHERE id = " + agua.Id + ";", () =>
            {
                reloj.Restart(); alRegistrar = Error(() => ventas.RegistrarVenta(s)); msRegistrar = reloj.ElapsedMilliseconds;
            });
            Reteniendo("SELECT id FROM dbo.Ventas WITH (FORCESEEK (UX_Ventas_ReferenciaOperacion (ReferenciaOperacion)), UPDLOCK, HOLDLOCK) WHERE ReferenciaOperacion = N'" + s.ReferenciaOperacion + "';", () =>
            {
                reloj.Restart(); alAnular = Error(() => ventas.AnularReferencia(s.ReferenciaOperacion)); msAnular = reloj.ElapsedMilliseconds;
            });
            bool sigue = ventas.ListarIntentosSinResolver().Any(i => i.ReferenciaOperacion == s.ReferenciaOperacion);
            Comprobar("Si algo bloquea la venta, registrar y anular dejan de esperar a los 10 s con un error claro que no es un rechazo, y sigue pendiente",
                Numero(alRegistrar, 50160) && alRegistrar.Message.Contains("Verifica su estado") && Numero(alAnular, 50160) && msRegistrar >= 9000 && msRegistrar < 25000 && msAnular >= 9000 && msAnular < 25000 && sigue && Ventas_() == antes,
                Texto(alRegistrar) + " (" + msRegistrar + " ms) / " + Texto(alAnular) + " (" + msAnular + " ms)");
            Venta despues = ventas.RegistrarVenta(s);
            Comprobar("Liberado el bloqueo, el mismo intento se registra una sola vez", !despues.EraExistente && Ventas_() == antes + 1);
        }
    }

    // Comprobación de migraciones con el login de la aplicación.
    private sealed class ComprobacionMigraciones_
    {
        private readonly ComprobacionMigraciones _c;
        public ComprobacionMigraciones_(string cs)
        {
            _c = (ComprobacionMigraciones)Activator.CreateInstance(typeof(ComprobacionMigraciones), Todo, null, new object[] { cs + ";Pooling=False", (Action<SqlConnection>)Restringir }, null);
        }
        public ResultadoMigraciones Comprobar() { return _c.Comprobar(); }
    }
}
'@

$dbName = "SistemaGimnasio_TestVentas_" + [guid]::NewGuid().ToString("N").Substring(0, 8)
$login = "gymtest_" + $dbName.Substring($dbName.Length - 8)
$tempDir = Join-Path ([IO.Path]::GetTempPath()) $dbName
$masterCs = "Data Source=$SqlServerInstance;Initial Catalog=master;Integrated Security=True;Connect Timeout=30"
$testCs = "Data Source=$SqlServerInstance;Initial Catalog=$dbName;Integrated Security=True;Connect Timeout=30"
try {
    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
    Copy-Item -LiteralPath $coreDll -Destination $tempDir
    $fuente = Join-Path $tempDir "Prueba.cs"; $exe = Join-Path $tempDir "Prueba.exe"
    [IO.File]::WriteAllText($fuente, $codigo, (New-Object System.Text.UTF8Encoding($true)))
    $salida = & $cscExe /nologo /target:exe "/out:$exe" /r:System.dll /r:System.Core.dll /r:System.Data.dll "/r:$(Join-Path $tempDir 'Gym_System.Core.dll')" $fuente 2>&1
    if (-not (Test-Path -LiteralPath $exe)) { throw "No compiló la prueba: $($salida -join '; ')" }

    # Base que llega hasta la 015 real: el esquema histórico v1 y las migraciones 001 a 015 en orden, con sus privilegios.
    Invoke-LotesSql $masterCs "CREATE DATABASE [$dbName];"
    $ddl = Get-Content -LiteralPath (Join-Path $RepoRoot "scripts\fixtures\SistemaGimnasio_v1_inicial.sql") -Raw -Encoding UTF8
    $ddl = [regex]::Replace($ddl, '(?im)^\s*USE\s+master\s*;.*$', '')
    $ddl = [regex]::Replace($ddl, "(?is)IF\s+DB_ID\('SistemaGimnasio'\).*?END\s*;?", '')
    $ddl = [regex]::Replace($ddl, '(?im)^\s*USE\s+\[?SistemaGimnasio\]?\s*;.*$', '')
    Invoke-LotesSql $testCs $ddl
    $anteriores = @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot "database\migrations") -Filter "*.sql" | Where-Object { $_.Name -lt "016" } | Sort-Object Name)
    foreach ($archivo in $anteriores) { Invoke-LotesSql $testCs (Get-Content -LiteralPath $archivo.FullName -Raw -Encoding UTF8) }

    Invoke-LotesSql $testCs "IF DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime') IS NULL CREATE ROLE rl_GymAppRuntime; CREATE LOGIN [$login] WITH PASSWORD = N'$([guid]::NewGuid().ToString())aA1!', CHECK_POLICY = OFF; CREATE USER [$login] FOR LOGIN [$login]; ALTER ROLE rl_GymAppRuntime ADD MEMBER [$login];"
    $sqlPriv = $privilegios -replace '\$\(AppSqlUser\)', $login
    $sqlPriv = [regex]::Replace($sqlPriv, '(?im)^\s*:.*$', '')
    $sqlPriv = [regex]::Replace($sqlPriv, '(?im)^\s*USE\s+\[?SistemaGimnasio\]?\s*;?\s*$', '')
    Invoke-LotesSql $testCs $sqlPriv

    # Datos reales de membresías y visitas: hoy, ayer, este mes y el año pasado.
    Invoke-LotesSql $testCs @"
INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal, claveIteraciones, claveAlgoritmo, activo, requiereCambioClave) VALUES
 (N'jefa', N'Jefa de Prueba', N'admin', N'HASH_jefa', N'SAL', 600000, N'PBKDF2-SHA256', 1, 0),
 (N'recep', N'Recepción de Prueba', N'recepcion', N'HASH_recep', N'SAL', 600000, N'PBKDF2-SHA256', 1, 0);
INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES (N'Mensual', 1, 450, N'Meses'), (N'Semanal', 1, 150, N'Semanas');
DECLARE @h DATETIME = CONVERT(DATE, GETDATE()), @m BIGINT = (SELECT MIN(id) FROM dbo.Membresias), @s BIGINT = (SELECT MAX(id) FROM dbo.Membresias), @op BIGINT = (SELECT id FROM dbo.Operadores WHERE usuario = N'recep');
INSERT INTO dbo.Miembros (nombre, telefono, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia) VALUES
 (N'Ana Activa', N'5550001111', N'Activo', @h, @h, DATEADD(MONTH, 1, @h), @m), (N'Beto Semanal', NULL, N'Activo', @h, @h, DATEADD(DAY, 7, @h), @s);
INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, NombreSocioHistorico, NombrePlanHistorico, MedioPago, OperadorId, OperadorUsuario)
SELECT f.Plan_, (SELECT MIN(id) FROM dbo.Miembros), f.Fecha, f.Monto, N'Ana Activa', N'Mensual', N'Efectivo', @op, N'recep'
FROM (VALUES (@m, DATEADD(HOUR, 9, @h), 450.00), (@s, DATEADD(HOUR, 10, DATEADD(DAY, -1, @h)), 150.00), (@m, DATEADD(YEAR, -1, @h), 400.00), (@m, DATEADD(DAY, -20, @h), 450.00)) f(Plan_, Fecha, Monto);
INSERT INTO dbo.Visitas (nombre, fecha, precio) VALUES (N'Visita hoy', DATEADD(HOUR, 8, @h), 60), (N'Visita ayer', DATEADD(DAY, -1, @h), 50), (N'Visita antigua', DATEADD(MONTH, -14, @h), 80);
"@

    function Invoke-Arnes {
        param([string]$Modo)
        $psi = New-Object System.Diagnostics.ProcessStartInfo($exe, "`"$testCs`" `"$login`" $Modo `"$(Join-Path $tempDir 'base.txt')`"")
        $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
        $proc = [System.Diagnostics.Process]::Start($psi)
        $proc.StandardOutput.ReadToEnd() -split "`r?`n"; $proc.WaitForExit()
    }
    $lineasBase = @(Invoke-Arnes "base")

    # Actualización a la 016 y a la 017, dos veces cada una: añade sus objetos y permisos sin tocar los datos.
    $resumenDatos = "SELECT CONCAT((SELECT CHECKSUM_AGG(CHECKSUM(*)) FROM dbo.Miembros), '|', (SELECT CHECKSUM_AGG(CHECKSUM(*)) FROM dbo.Pagos), '|', (SELECT CHECKSUM_AGG(CHECKSUM(*)) FROM dbo.Visitas), '|', (SELECT COUNT(*) FROM dbo.Pagos), '|', (SELECT COUNT(*) FROM dbo.AuditoriaOperaciones));"
    $contarObjetos = "SELECT (SELECT COUNT(*) FROM sys.tables WHERE name IN (N'CategoriasProducto', N'Productos', N'Ventas', N'VentasDetalle', N'VentasCanceladas', N'VentasReferenciasAnuladas', N'VentasReferenciasEmitidas')) + (SELECT COUNT(*) FROM sys.views WHERE name = N'vw_Ingresos') + (SELECT COUNT(*) FROM sys.procedures p WHERE p.name IN (N'usp_CategoriaProducto_Guardar', N'usp_CategoriaProducto_CambiarEstado', N'usp_Producto_Guardar', N'usp_Producto_CambiarEstado', N'usp_Venta_Registrar', N'usp_Venta_Cancelar', N'usp_Venta_AnularReferencia', N'usp_Venta_EmitirReferencia') AND EXISTS (SELECT 1 FROM sys.database_permissions d WHERE d.major_id = p.object_id AND d.permission_name = N'EXECUTE' AND d.state = 'G' AND d.grantee_principal_id = DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime')));"
    $datosAntes = Get-Escalar $testCs $resumenDatos; $objetosAntes = [int](Get-Escalar $testCs $contarObjetos)
    Invoke-LotesSql $testCs $mig
    Invoke-LotesSql $testCs $mig
    $datosCon016 = Get-Escalar $testCs $resumenDatos
    $lineasBase += Invoke-Arnes "sin017"
    $datosAntes017 = Get-Escalar $testCs $resumenDatos
    Invoke-LotesSql $testCs $mig17
    Invoke-LotesSql $testCs $mig17
    $datosDespues = Get-Escalar $testCs $resumenDatos; $objetos = [int](Get-Escalar $testCs $contarObjetos)
    Assert-Check "Una base en la 015 real se actualiza a la 016 y a la 017 (dos veces cada una) sin cambiar datos" (($anteriores.Count -eq 15) -and ($objetosAntes -eq 0) -and ($objetos -eq 16) -and ($datosAntes -eq $datosCon016) -and ($datosAntes017 -eq $datosDespues)) "objetos: $objetosAntes -> $objetos; datos: $datosAntes -> $datosCon016; $datosAntes017 -> $datosDespues"
    Invoke-LotesSql $testCs $sqlPriv

    function Write-Arnes {
        param([string[]]$Lineas)
        foreach ($linea in $Lineas) {
            $partes = $linea -split "`t", 3
            if ($partes.Count -eq 3) { Assert-Check $partes[1] ($partes[0] -eq "PASS") $partes[2] }
        }
    }
    Write-Arnes ($lineasBase + @(Invoke-Arnes "ventas"))

    # Reejecutar la 016 con ventas ya registradas no cambia nada.
    $ventasAntes = Get-Escalar $testCs "SELECT CONCAT((SELECT CHECKSUM_AGG(CHECKSUM(*)) FROM dbo.Ventas), '|', (SELECT CHECKSUM_AGG(CHECKSUM(*)) FROM dbo.VentasDetalle), '|', (SELECT CHECKSUM_AGG(CHECKSUM(*)) FROM dbo.VentasCanceladas), '|', (SELECT CHECKSUM_AGG(CHECKSUM(*)) FROM dbo.Productos), '|', (SELECT COUNT(*) FROM dbo.Ventas));"
    Invoke-LotesSql $testCs $mig
    $ventasDespues = Get-Escalar $testCs "SELECT CONCAT((SELECT CHECKSUM_AGG(CHECKSUM(*)) FROM dbo.Ventas), '|', (SELECT CHECKSUM_AGG(CHECKSUM(*)) FROM dbo.VentasDetalle), '|', (SELECT CHECKSUM_AGG(CHECKSUM(*)) FROM dbo.VentasCanceladas), '|', (SELECT CHECKSUM_AGG(CHECKSUM(*)) FROM dbo.Productos), '|', (SELECT COUNT(*) FROM dbo.Ventas));"
    Assert-Check "Reejecutar la 016 conserva el catálogo y las ventas" ($ventasAntes -eq $ventasDespues) "$ventasAntes -> $ventasDespues"

    Write-Arnes @(Invoke-Arnes "tras016")
    # Actualización real desde la 016: una venta registrada antes de la 017, sin emisión, sigue igual después.
    Invoke-LotesSql $testCs "ALTER TABLE dbo.Ventas DROP CONSTRAINT FK_Ventas_ReferenciaEmitida; DROP PROCEDURE dbo.usp_Venta_EmitirReferencia; DROP TABLE dbo.VentasReferenciasEmitidas;"
    Write-Arnes @(Invoke-Arnes "vender016")
    $sumaVentas = "SELECT CONCAT((SELECT CHECKSUM_AGG(CHECKSUM(*)) FROM dbo.Ventas), '|', (SELECT CHECKSUM_AGG(CHECKSUM(*)) FROM dbo.VentasDetalle), '|', (SELECT COUNT(*) FROM dbo.Ventas));"
    $ventasAntes = Get-Escalar $testCs $sumaVentas
    Invoke-LotesSql $testCs $mig17
    $ventasDespues = Get-Escalar $testCs $sumaVentas
    $repuesta = [int](Get-Escalar $testCs "SELECT CASE WHEN OBJECT_DEFINITION(OBJECT_ID(N'dbo.usp_Venta_Registrar')) LIKE N'%THROW 50158%' AND EXISTS (SELECT 1 FROM sys.foreign_keys WHERE name = N'FK_Ventas_ReferenciaEmitida' AND is_disabled = 0) THEN 1 ELSE 0 END;")
    Assert-Check "Aplicar la 017 después de la 016 repone sus procedimientos y conserva las ventas anteriores" (($ventasAntes -eq $ventasDespues) -and ($repuesta -eq 1)) "$ventasAntes -> $ventasDespues"
    Write-Arnes @(Invoke-Arnes "anterior")

    # Una base de pruebas con la 016 anterior, que no tenía la anulación de intentos.
    Invoke-LotesSql $testCs "DROP PROCEDURE dbo.usp_Venta_AnularReferencia; DROP TABLE dbo.VentasReferenciasAnuladas;"
    Invoke-LotesSql $testCs $sqlPriv
    $sinAnulacion = [int](Get-Escalar $testCs $contarObjetos)
    Invoke-LotesSql $testCs $mig
    $conAnulacion = [int](Get-Escalar $testCs $contarObjetos)
    $permisosAnulacion = [int](Get-Escalar $testCs "SELECT COUNT(*) FROM sys.database_permissions WHERE major_id = OBJECT_ID(N'dbo.VentasReferenciasAnuladas') AND grantee_principal_id = DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime') AND (state = 'G' AND permission_name = N'SELECT' OR state = 'D' AND permission_name IN (N'INSERT', N'UPDATE', N'DELETE'));")
    Assert-Check "Sobre la 016 anterior de pruebas, los privilegios se aplican y la 016 añade la anulación con sus permisos" (($sinAnulacion -eq 14) -and ($conAnulacion -eq 16) -and ($permisosAnulacion -eq 4)) "objetos: $sinAnulacion -> $conAnulacion; permisos: $permisosAnulacion"

    Assert-Check "Se ejecutaron todas las comprobaciones" ($passedChecks + $failedChecks -ge 105) "$($passedChecks + $failedChecks)"
} catch {
    Assert-Check "Prueba de ventas" $false $_.Exception.Message
} finally {
    [System.Data.SqlClient.SqlConnection]::ClearAllPools()
    try {
        Invoke-LotesSql $masterCs "IF DB_ID(N'$dbName') IS NOT NULL BEGIN ALTER DATABASE [$dbName] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$dbName]; END; IF SUSER_ID(N'$login') IS NOT NULL DROP LOGIN [$login];"
    } catch { Write-Host "[WARN] Limpieza de la base temporal: $($_.Exception.Message)" -ForegroundColor Yellow }
    Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "Ventas: $passedChecks pasaron, $failedChecks fallaron." -ForegroundColor Cyan
if ($failedChecks -gt 0) { exit 1 }
exit 0
