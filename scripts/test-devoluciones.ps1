[CmdletBinding()]
param(
    [string]$RepoRoot,
    [string]$SqlServerInstance = "",
    [switch]$RequireSql
)

# Devoluciones de membresías y ventas desde Configuración (migración 020, issue #139).
# Prueba estática (paridad, BOM, permisos, reutilización de usp_Venta_Cancelar) y fase SQL + UI contra base aislada con rl_GymAppRuntime.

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

Write-Host "=== Devoluciones de membresías y ventas (migración 020, #139) ===" -ForegroundColor Cyan

$mig20Path = Join-Path $RepoRoot "database\migrations\020_devoluciones_membresias_ventas.sql"
$esquemaPath = Join-Path $RepoRoot "database\SistemaGimnasio.sql"
$privPath = Join-Path $RepoRoot "scripts\Configure-SqlLeastPrivilege.sql"
$devCsPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Devoluciones.cs"
$cfgXamlPath = Join-Path $RepoRoot "Sistema_Gimnasio\ConfiguracionView.xaml"
$cfgCsPath = Join-Path $RepoRoot "Sistema_Gimnasio\ConfiguracionView.xaml.cs"

$mig20Bytes = [IO.File]::ReadAllBytes($mig20Path)
Assert-Check "La migración 020 lleva BOM UTF-8" ($mig20Bytes.Length -ge 3 -and $mig20Bytes[0] -eq 0xEF -and $mig20Bytes[1] -eq 0xBB -and $mig20Bytes[2] -eq 0xBF) "UTF-8 BOM"

$mig20 = Get-Content -LiteralPath $mig20Path -Raw -Encoding UTF8
$esquema = Get-Content -LiteralPath $esquemaPath -Raw -Encoding UTF8
$privilegios = Get-Content -LiteralPath $privPath -Raw -Encoding UTF8
$devCs = Get-Content -LiteralPath $devCsPath -Raw -Encoding UTF8
$cfgXaml = Get-Content -LiteralPath $cfgXamlPath -Raw -Encoding UTF8
$cfgCs = Get-Content -LiteralPath $cfgCsPath -Raw -Encoding UTF8

foreach ($proc in @("usp_Pago_Devolver", "usp_Venta_Cancelar")) {
    $enMig = [regex]::Match($mig20, "(?s)N'(CREATE OR ALTER PROCEDURE dbo\.$proc\b.*?\nEND)';").Groups[1].Value.Replace("''", "'").Replace("`r", "")
    $enBase = [regex]::Match($esquema, "(?s)(CREATE OR ALTER PROCEDURE dbo\.$proc\b.*?\nEND)\r?\nGO").Groups[1].Value.Replace("`r", "")
    Assert-Check "Paridad de $proc entre migración 020 y esquema inicial" (($enMig.Length -gt 500) -and ($enMig -ceq $enBase)) "$($enMig.Length) caracteres"
    Assert-Check "$proc exige administrador en servidor, LOCK_TIMEOUT 10 s y permiso EXECUTE" (
        ($enMig -match '@ExigirAdmin = 1') -and
        ($enMig -match 'usp_SesionOperador_ValidarEnTransaccion') -and
        ($enMig.IndexOf("SET LOCK_TIMEOUT 10000;") -gt 0) -and
        ($enMig.IndexOf("SET LOCK_TIMEOUT 10000;") -lt $enMig.IndexOf("BEGIN TRANSACTION")) -and
        ($enMig -match "IF ERROR_NUMBER\(\) = 1222\s+THROW 50160, ") -and
        ($privilegios -match "GRANT EXECUTE ON dbo\.$proc TO \[rl_GymAppRuntime\]") -and
        ($mig20 -match "GRANT EXECUTE ON dbo\.$proc TO \[rl_GymAppRuntime\]")
    ) $proc
}

$vistaMig = [regex]::Match($mig20, "(?s)N'(CREATE OR ALTER VIEW dbo\.vw_Ingresos.*?);';").Groups[1].Value.Replace("''", "'").Replace("`r", "")
$vistaBase = [regex]::Match($esquema, "(?s)(CREATE OR ALTER VIEW dbo\.vw_Ingresos.*?);\r?\nGO").Groups[1].Value.Replace("`r", "")
Assert-Check "Paridad de dbo.vw_Ingresos entre migración 020 y esquema inicial" (($vistaMig.Length -gt 200) -and ($vistaMig -ceq $vistaBase) -and ($vistaMig -match "MEMBRESIA_DEVUELTA")) "$($vistaMig.Length) caracteres"
Assert-Check "dbo.PagosDevoluciones: la aplicación solo lee (privilegios y migración 020)" (
    ($privilegios -match "GRANT SELECT ON dbo\.PagosDevoluciones TO \[rl_GymAppRuntime\]") -and
    ($privilegios -match "DENY INSERT, UPDATE, DELETE ON dbo\.PagosDevoluciones TO \[rl_GymAppRuntime\]") -and
    ($mig20 -match "GRANT SELECT ON dbo\.PagosDevoluciones TO \[rl_GymAppRuntime\]") -and
    ($mig20 -match "DENY INSERT, UPDATE, DELETE ON dbo\.PagosDevoluciones TO \[rl_GymAppRuntime\]")
) "SELECT + DENY I/U/D"
Assert-Check "Core reutiliza dbo.usp_Venta_Cancelar para devolver ventas y Configuración enlaza Devoluciones" (
    ($devCs -match '"dbo\.usp_Venta_Cancelar"') -and
    ($devCs -match '"dbo\.usp_Pago_Devolver"') -and
    ($cfgXaml -match 'x:Name="btnDevoluciones"') -and
    ($cfgCs -match 'PermisoOperacion\.DevolverCobros') -and
    ($cfgCs -match 'new DevolucionesWindow\(\)')
) "Devoluciones.cs + ConfiguracionView"

if ([string]::IsNullOrWhiteSpace($SqlServerInstance)) {
    if ($RequireSql) { Assert-Check "SQL Server" $false "Falta -SqlServerInstance" }
    else { Write-Host "[SKIP] Indica -SqlServerInstance para la fase SQL y UI." -ForegroundColor DarkYellow }
    Write-Host "Devoluciones: $passedChecks pasaron, $failedChecks fallaron." -ForegroundColor Cyan
    if ($failedChecks -gt 0) { exit 1 }; exit 0
}

$coreDll = Join-Path $RepoRoot "Sistema_Gimnasio\bin\Release\Gym_System.Core.dll"
$appExe = Join-Path $RepoRoot "Sistema_Gimnasio\bin\Release\Sistema_Gimnasio.exe"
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
using System.Threading;
using System.Threading.Tasks;
using Gym_System.Core;

public static class PruebaDevoluciones
{
    private const BindingFlags Todo = BindingFlags.Instance | BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic;
    private static string _cs, _login;

    private static void Comprobar(string nombre, bool ok, string detalle = "")
    {
        Console.WriteLine((ok ? "PASS" : "FAIL") + "\t" + nombre + "\t" + detalle.Replace("\r", " ").Replace("\n", " "));
    }

    private static T Sql<T>(string sql)
    {
        using (var c = new SqlConnection(_cs))
        {
            c.Open();
            using (var k = new SqlCommand(sql, c))
            {
                object v = k.ExecuteScalar();
                return v == null || v == DBNull.Value ? default(T) : (T)Convert.ChangeType(v, typeof(T), CultureInfo.InvariantCulture);
            }
        }
    }

    private static void Exec(string sql)
    {
        using (var c = new SqlConnection(_cs))
        {
            c.Open();
            using (var k = new SqlCommand(sql, c)) k.ExecuteNonQuery();
        }
    }

    private static void Restringir(SqlConnection c)
    {
        using (var k = new SqlCommand("EXECUTE AS LOGIN = N'" + _login + "';", c)) k.ExecuteNonQuery();
    }

    private static Exception ComoAplicacion(string sql, Action<SqlCommand> paramsFn = null, CommandType tipo = CommandType.Text)
    {
        try
        {
            using (var c = new SqlConnection(_cs))
            {
                c.Open();
                Restringir(c);
                using (var k = new SqlCommand(sql, c) { CommandType = tipo })
                {
                    paramsFn?.Invoke(k);
                    k.ExecuteNonQuery();
                }
            }
            return null;
        }
        catch (Exception ex) { return ex; }
    }

    private static Exception Error(Action a)
    {
        try { a(); return null; } catch (Exception ex) { return ex; }
    }

    private static bool Numero(Exception ex, int numero)
    {
        SqlException s = ex as SqlException;
        if (s != null) return s.Number == numero;
        DevolucionException d = ex as DevolucionException;
        if (d != null) return d.Numero == numero;
        VentasException v = ex as VentasException;
        return v != null && v.Numero == numero;
    }

    private static string Texto(Exception ex)
    {
        if (ex == null) return "sin error";
        SqlException s = ex as SqlException;
        if (s != null) return "Sql(" + s.Number + "): " + s.Message;
        DevolucionException d = ex as DevolucionException;
        if (d != null) return "Dev(" + d.Numero + "): " + d.Message;
        VentasException v = ex as VentasException;
        if (v != null) return "Venta(" + v.Numero + "): " + v.Message;
        return ex.GetType().Name + ": " + ex.Message;
    }

    private static Devoluciones_conexion Devoluciones()
    {
        return (Devoluciones_conexion)Activator.CreateInstance(typeof(Devoluciones_conexion), Todo, null,
            new object[] { _cs, (Action<SqlConnection>)Restringir }, null);
    }

    private static Ventas_conexion Ventas()
    {
        return (Ventas_conexion)Activator.CreateInstance(typeof(Ventas_conexion), Todo, null,
            new object[] { _cs, (Action<SqlConnection>)Restringir, (Guid?)Guid.Parse("11111111-1111-1111-1111-111111111111") }, null);
    }

    private static Visitas_conexion Visitas()
    {
        return (Visitas_conexion)Activator.CreateInstance(typeof(Visitas_conexion), Todo, null,
            new object[] { _cs, (Action<SqlConnection>)Restringir }, null);
    }

    /// <summary>Bloquea una fila desde otra conexión hasta liberarla: quien la necesite agota sus 10 s de espera (50160).</summary>
    private static T ConFilaBloqueada<T>(string tabla, long id, Func<T> accion)
    {
        using (var c = new SqlConnection(_cs))
        {
            c.Open();
            using (SqlTransaction tx = c.BeginTransaction())
            {
                using (var k = new SqlCommand("SELECT id FROM dbo." + tabla + " WITH (XLOCK, HOLDLOCK, ROWLOCK) WHERE id = " + id + ";", c, tx)) k.ExecuteScalar();
                T resultado = accion();
                tx.Rollback();
                return resultado;
            }
        }
    }

    private static Miembro_Conexion Miembros()
    {
        return new Miembro_Conexion(_cs);
    }

    private static Pagos_conexion Pagos()
    {
        return new Pagos_conexion(_cs);
    }

    private static ExportacionTrimestral Exportacion()
    {
        return (ExportacionTrimestral)Activator.CreateInstance(typeof(ExportacionTrimestral), Todo, null,
            new object[] { _cs, (Action<SqlConnection>)Restringir }, null);
    }

    private static IDisposable Sesion(string usuario, string rol)
    {
        Assembly core = typeof(Autorizacion).Assembly;
        long id = Sql<long>("SELECT id FROM dbo.Operadores WHERE usuario = N'" + usuario + "'");
        object repo = Activator.CreateInstance(core.GetType("Gym_System.Core.Operadores_conexion"), Todo, null, new object[] { _cs }, null);
        byte[] token = (byte[])repo.GetType().GetMethod("AbrirSesionServidor", Todo).Invoke(repo, new object[] { usuario, "HASH_" + usuario });
        ConstructorInfo ctor = typeof(OperadorAutenticado).GetConstructors(Todo).OrderByDescending(c => c.GetParameters().Length).First();
        OperadorAutenticado op = (OperadorAutenticado)ctor.Invoke(new object[] { id, usuario, "Prueba " + usuario, rol, DateTime.UtcNow, false, token });
        MethodInfo usar = typeof(SesionOperador).GetMethod("UsarContextoTemporal", Todo);
        object[] a2 = usar.GetParameters().Select(p => p.ParameterType == typeof(OperadorAutenticado) ? (object)op : p.HasDefaultValue ? p.DefaultValue : null).ToArray();
        IDisposable ctx = (IDisposable)usar.Invoke(null, a2);
        typeof(Autorizacion).GetMethod("ConfigurarValidadorOperador", Todo).Invoke(null, new object[]
        {
            (Func<long, OperadorResumen>)(oid => new OperadorResumen(oid, usuario, "Prueba " + usuario, rol, true, false, DateTime.UtcNow))
        });
        typeof(Auditoria).GetMethod("ConfigurarRepositorio", Todo).Invoke(null, new object[]
        {
            Activator.CreateInstance(core.GetType("Gym_System.Core.Auditoria_conexion"), Todo, null, new object[] { _cs }, null)
        });
        return new Cierre(ctx);
    }

    private static byte[] Token()
    {
        return (byte[])((byte[])typeof(OperadorAutenticado).GetProperty("TokenSesionServidor", Todo).GetValue(SesionOperador.Actual, null)).Clone();
    }

    private sealed class Cierre : IDisposable
    {
        private readonly IDisposable _ctx;
        public Cierre(IDisposable ctx) { _ctx = ctx; }
        public void Dispose()
        {
            _ctx.Dispose();
            typeof(Autorizacion).GetMethod("RestablecerValidadorPorDefecto", Todo).Invoke(null, null);
            typeof(Auditoria).GetMethod("RestablecerRepositorioPorDefecto", Todo).Invoke(null, null);
        }
    }

    private static PagoRegistrado CobrarPlan(long idMiembro, long idMembresia, DateTime fecha, decimal monto, string medio, long[] cobrosReconocidos = null)
    {
        Miembro_Conexion mc = Miembros();
        InstantaneaPlanMostrado plan = mc.PrepararResumenCobro(idMiembro, idMembresia, fecha).CrearInstantaneaPlan();
        SolicitudCobro sol = new SolicitudCobro(idMiembro, idMembresia, CobroReferencia.GenerarNueva(), fecha, monto, medio, plan);
        if (cobrosReconocidos != null)
        {
            mc.RegistrarPago(idMiembro, idMembresia, fecha, monto, sol.ReferenciaOperacion, medio, plan, cobrosReconocidos);
            return mc.UltimoResultadoPago.Pago;
        }
        ResultadoRegistroPago res = (ResultadoRegistroPago)typeof(Miembro_Conexion).GetMethod("RegistrarPagoIdempotente", Todo).Invoke(mc, new object[] { sol });
        return res.Pago;
    }

    private static Venta VenderProducto(long productoId, decimal precio, int cantidad, string medio)
    {
        Ventas_conexion v = Ventas();
        SolicitudVenta s = new SolicitudVenta
        {
            ReferenciaOperacion = CobroReferencia.GenerarNueva(),
            MedioPago = medio,
            Renglones = { new RenglonSolicitud { ProductoId = productoId, Cantidad = cantidad, PrecioVisto = precio } }
        };
        long vista = v.RevisarVenta(s).UltimaEmision;
        v.EmitirReferencia(s, vista);
        return v.RegistrarVenta(s);
    }

    public static int Main(string[] args)
    {
        Console.OutputEncoding = new UTF8Encoding(false);
        _cs = args[0];
        _login = args[1];
        try
        {
            Correr();
        }
        catch (Exception ex)
        {
            Comprobar("La prueba de devoluciones terminó sin excepción no controlada", false, ex.ToString());
        }
        return 0;
    }

    private static void Correr()
    {
        DateTime hoy = Sql<DateTime>("SELECT dbo.fn_DiaGimnasio();");
        long planMensual = Sql<long>("SELECT id FROM dbo.Membresias WHERE nombre = N'Mensual'");
        long planSemanal = Sql<long>("SELECT id FROM dbo.Membresias WHERE nombre = N'Semanal'");
        long prodAgua;

        using (Sesion("jefa", RolOperador.Admin))
        {
            long cat = Ventas().GuardarCategoria(null, "Bebidas");
            prodAgua = Ventas().GuardarProducto(null, cat, "Agua 1 L", 25m);
        }

        // ---- 1. Alta de socio + 2 pagos consecutivos (alta + renovación) ----
        long socio1 = Sql<long>("INSERT INTO dbo.Miembros (nombre, telefono, estado, fechaRegistro) VALUES (N'Carlos Socio', N'5551112222', N'Inactivo', GETDATE()); SELECT CAST(SCOPE_IDENTITY() AS BIGINT);");
        PagoRegistrado pago1, pago2;
        using (Sesion("jefa", RolOperador.Admin))
        {
            pago1 = CobrarPlan(socio1, planMensual, hoy.AddDays(-2), 450m, "Efectivo");
            pago2 = CobrarPlan(socio1, planMensual, hoy, 450m, "Tarjeta");
        }

        DateTime finTrasPago1 = pago1.VigenciaFinHistorico.Value;
        DateTime finTrasPago2 = pago2.VigenciaFinHistorico.Value;
        Comprobar("Precondición 018: pago2 guarda la vigencia previa de pago1 y Miembros apunta a pago2",
            Sql<long>("SELECT VigenciaPagoId FROM dbo.Miembros WHERE id = " + socio1) == pago2.Id &&
            Sql<int>("SELECT CAST(VigenciaPreviaGuardada AS INT) FROM dbo.Pagos WHERE id = " + pago2.Id) == 1 &&
            Sql<long>("SELECT VigenciaPagoIdPrevio FROM dbo.Pagos WHERE id = " + pago2.Id) == pago1.Id,
            "fin1=" + finTrasPago1.ToString("yyyy-MM-dd") + ", fin2=" + finTrasPago2.ToString("yyyy-MM-dd"));

        // ---- 2. Seguridad: recepción bloqueada (Core, SP directo y SQL directo) + sesión revocada ----
        using (Sesion("recep", RolOperador.Recepcion))
        {
            byte[] tokRecep = Token();
            Devoluciones_conexion dev = Devoluciones();
            Exception coreListar = Error(() => dev.ListarPagos(hoy.AddDays(-7), hoy));
            Exception coreDevPago = Error(() => dev.DevolverPago(pago2.Id, "Motivo valido", CobroReferencia.GenerarNueva()));
            Exception coreDevVenta = Error(() => dev.DevolverVenta(1, "Motivo valido", CobroReferencia.GenerarNueva()));
            Exception spDirecto = ComoAplicacion("dbo.usp_Pago_Devolver", k =>
            {
                k.Parameters.AddWithValue("@TokenSesion", tokRecep);
                k.Parameters.AddWithValue("@PagoId", pago2.Id);
                k.Parameters.AddWithValue("@Motivo", "Intento recepcion");
                k.Parameters.AddWithValue("@ReferenciaOperacion", CobroReferencia.GenerarNueva());
            }, CommandType.StoredProcedure);
            Exception insertDirecto = ComoAplicacion("INSERT INTO dbo.PagosDevoluciones (PagoId, Importe, MedioPago, Motivo, FechaHora, DiaRegistro, OperadorId, OperadorUsuario, OperadorNombreHistorico, ReferenciaOperacion, VigenciaRestaurada) VALUES (" + pago2.Id + ", 450, N'Tarjeta', N'Hack', GETDATE(), CONVERT(DATE, GETDATE()), 1, N'recep', N'Recep', N'REFHACK', 0);");

            Comprobar("Recepción no puede listar ni devolver membresías ni ventas (Core, SP con token y SQL directo)",
                coreListar is AutorizacionException && coreDevPago is AutorizacionException && coreDevVenta is AutorizacionException &&
                Numero(spDirecto, 50097) && Numero(insertDirecto, 229) && Sql<int>("SELECT COUNT(*) FROM dbo.PagosDevoluciones") == 0,
                Texto(spDirecto) + " / " + Texto(insertDirecto));
        }

        using (Sesion("jefa", RolOperador.Admin))
        {
            byte[] tokRevocado = Token();
            Exec("UPDATE dbo.SesionesOperador SET CerradaUtc = SYSUTCDATETIME() WHERE OperadorId = (SELECT id FROM dbo.Operadores WHERE usuario = N'jefa');");
            Exception spRevocado = ComoAplicacion("dbo.usp_Pago_Devolver", k =>
            {
                k.Parameters.AddWithValue("@TokenSesion", tokRevocado);
                k.Parameters.AddWithValue("@PagoId", pago2.Id);
                k.Parameters.AddWithValue("@Motivo", "Sesion revocada");
                k.Parameters.AddWithValue("@ReferenciaOperacion", CobroReferencia.GenerarNueva());
            }, CommandType.StoredProcedure);
            Comprobar("Sesión de administrador revocada en el servidor es rechazada por usp_Pago_Devolver (50097)",
                Numero(spRevocado, 50097) && Sql<int>("SELECT COUNT(*) FROM dbo.PagosDevoluciones") == 0, Texto(spRevocado));
        }

        // ---- 3. Cobro con cobro posterior vigente: SIEMPRE rechazado (50185), incluso con confirmación ----
        using (Sesion("jefa", RolOperador.Admin))
        {
            Devoluciones_conexion dev = Devoluciones();
            Exception exPosterior = Error(() => dev.DevolverPago(pago1.Id, "Intento devolver primero el viejo", CobroReferencia.GenerarNueva(), confirmarSinRestaurarVigencia: true));
            Comprobar("Membresía con cobro posterior vigente se rechaza indicando el cobro posterior (50185)",
                Numero(exPosterior, DevolucionException.CobroPosterior) && exPosterior.Message.Contains(pago2.FolioComprobante) &&
                Sql<int>("SELECT COUNT(*) FROM dbo.PagosDevoluciones") == 0, Texto(exPosterior));

            // Validación de motivo corto/vacío
            Exception exMotivo = Error(() => dev.DevolverPago(pago2.Id, "ab", CobroReferencia.GenerarNueva()));
            Exception exSpMotivo = ComoAplicacion("dbo.usp_Pago_Devolver", k =>
            {
                k.Parameters.AddWithValue("@TokenSesion", Token());
                k.Parameters.AddWithValue("@PagoId", pago2.Id);
                k.Parameters.AddWithValue("@Motivo", "  ");
                k.Parameters.AddWithValue("@ReferenciaOperacion", CobroReferencia.GenerarNueva());
            }, CommandType.StoredProcedure);
            Comprobar("Motivo obligatorio (mínimo 3 caracteres) en Core y SQL (50180)",
                exMotivo is ArgumentException && Numero(exSpMotivo, 50180), Texto(exMotivo) + " / " + Texto(exSpMotivo));
        }

        // ---- 4. Devolución encadenada: pago2 -> vuelve a pago1; pago1 -> vuelve a sin vigencia (Inactivo) + reintento idempotente + doble devolución ----
        using (Sesion("jefa", RolOperador.Admin))
        {
            Devoluciones_conexion dev = Devoluciones();
            int notificaciones = 0;
            Action prevNotif = NotificadorCambioMiembro.OnMiembroModificado;
            NotificadorCambioMiembro.OnMiembroModificado = () => notificaciones++;
            try
            {
                string refPago2 = CobroReferencia.GenerarNueva();
                ResultadoDevolucionPago r2 = dev.DevolverPago(pago2.Id, "  Cobro duplicado por error  ", refPago2);
                DateTime finRestaurado = Sql<DateTime>("SELECT fechaFin FROM dbo.Miembros WHERE id = " + socio1);
                long vigIdRestaurado = Sql<long>("SELECT VigenciaPagoId FROM dbo.Miembros WHERE id = " + socio1);
                string estadoRestaurado = Sql<string>("SELECT estado FROM dbo.Miembros WHERE id = " + socio1);

                Comprobar("Devolver pago2 restaura vigencia exacta de pago1, conserva pago2, usa mismo medio, audita y notifica caché",
                    !r2.EraExistente && r2.VigenciaRestaurada && r2.MedioPago == "Tarjeta" && r2.Importe == 450m && r2.FolioDevolucion.StartsWith("DEV-") &&
                    finRestaurado == finTrasPago1 && vigIdRestaurado == pago1.Id && estadoRestaurado == "Activo" && notificaciones == 1 &&
                    Sql<int>("SELECT COUNT(*) FROM dbo.Pagos WHERE id = " + pago2.Id) == 1 &&
                    Sql<string>("SELECT Motivo FROM dbo.PagosDevoluciones WHERE id = " + r2.DevolucionId) == "Cobro duplicado por error" &&
                    Sql<int>("SELECT COUNT(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'PAGO_DEVOLVER' AND entidadId = " + pago2.Id + " AND operadorUsuario = N'jefa' AND motivo = N'Cobro duplicado por error'") == 1,
                    r2.FolioDevolucion + ", fin=" + finRestaurado.ToString("yyyy-MM-dd") + ", vigId=" + vigIdRestaurado);

                // Reintento idempotente con la MISMA referencia (incluso simulando que ya pasaron 10 días desde el cobro!)
                Exec("UPDATE dbo.Pagos SET DiaRegistro = DATEADD(DAY, -10, dbo.fn_DiaGimnasio()) WHERE id = " + pago2.Id);
                ResultadoDevolucionPago r2Retry = dev.DevolverPago(pago2.Id, "Cobro duplicado por error", refPago2);
                Comprobar("Reintento idempotente con la misma referencia (incluso pasado el plazo) devuelve el mismo registro sin duplicar",
                    r2Retry.EraExistente && r2Retry.DevolucionId == r2.DevolucionId && r2Retry.FolioDevolucion == r2.FolioDevolucion &&
                    notificaciones == 1 &&
                    Sql<int>("SELECT COUNT(*) FROM dbo.PagosDevoluciones WHERE PagoId = " + pago2.Id) == 1 &&
                    Sql<int>("SELECT COUNT(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'PAGO_DEVOLVER' AND entidadId = " + pago2.Id) == 1,
                    "eraExistente=" + r2Retry.EraExistente);

                // Doble devolución con OTRA referencia -> rechazada (50182)
                Exception exDoble = Error(() => dev.DevolverPago(pago2.Id, "Segundo intento", CobroReferencia.GenerarNueva()));
                Comprobar("Doble devolución de membresía con otra referencia se rechaza (50182)",
                    Numero(exDoble, DevolucionException.YaDevuelto) && Sql<int>("SELECT COUNT(*) FROM dbo.PagosDevoluciones WHERE PagoId = " + pago2.Id) == 1,
                    Texto(exDoble));

                // Reutilizar la misma referencia en OTRO pago -> rechazada (50182)
                Exception exRefOtra = Error(() => dev.DevolverPago(pago1.Id, "Otro pago misma ref", refPago2));
                Comprobar("Reutilizar una referencia de devolución en otro cobro se rechaza (50182)",
                    Numero(exRefOtra, DevolucionException.YaDevuelto) && Sql<int>("SELECT COUNT(*) FROM dbo.PagosDevoluciones WHERE PagoId = " + pago1.Id) == 0,
                    Texto(exRefOtra));

                // Comprobante interno refleja la devolución
                ComprobanteInterno comp = Miembros().ObtenerComprobantePorPagoId(pago2.Id);
                Comprobar("ComprobanteInterno marca el cobro como devuelto con su folio y motivo",
                    comp != null && comp.Devuelto && comp.FolioDevolucion == r2.FolioDevolucion && comp.MotivoDevolucion == "Cobro duplicado por error",
                    comp == null ? "null" : "devuelto=" + comp.Devuelto + ", folio=" + comp.FolioDevolucion);

                // Ahora devolvemos pago1 (encadenada): el socio vuelve a quedar sin vigencia e Inactivo
                ResultadoDevolucionPago r1 = dev.DevolverPago(pago1.Id, "Cliente cancela alta", CobroReferencia.GenerarNueva());
                bool sinVigencia = Sql<int>("SELECT CASE WHEN fechaInicio IS NULL AND fechaFin IS NULL AND idMembresia IS NULL AND VigenciaPagoId IS NULL AND estado = N'Inactivo' THEN 1 ELSE 0 END FROM dbo.Miembros WHERE id = " + socio1) == 1;
                Comprobar("Devolución encadenada de pago1 deja al socio sin vigencia e Inactivo",
                    !r1.EraExistente && r1.VigenciaRestaurada && r1.MedioPago == "Efectivo" && sinVigencia && notificaciones == 2,
                    "estado=" + Sql<string>("SELECT estado FROM dbo.Miembros WHERE id = " + socio1));

                // Acceso biométrico / contingencia refleja de inmediato que ya no tiene vigencia
                DecisionAcceso dec = DecisionAcceso.Evaluar(new DatosSocioAcceso
                {
                    IdMiembro = socio1,
                    Existe = true,
                    Nombre = "Carlos Socio",
                    IdMembresia = Sql<int>("SELECT CASE WHEN idMembresia IS NULL THEN 0 ELSE 1 END FROM dbo.Miembros WHERE id = " + socio1) == 0 ? (long?)null : planMensual,
                    FechaFin = null
                }, hoy);
                Comprobar("DecisionAcceso refleja inmediatamente la falta de vigencia tras la devolución",
                    dec.Estado == EstadoDecisionAcceso.SinPlan, dec.Estado.ToString());

                // Volver a cobrar tras devolver no dispara un falso aviso de cobro previo
                Miembro_Conexion mcRecobro = Miembros();
                InstantaneaPlanMostrado planRecobro = mcRecobro.PrepararResumenCobro(socio1, planSemanal, hoy).CrearInstantaneaPlan();
                Exception exAviso = Error(() => mcRecobro.RegistrarPago(socio1, planSemanal, hoy, 150m, CobroReferencia.GenerarNueva(), "Efectivo", planRecobro));
                Comprobar("Tras devolver los cobros previos, cobrar de nuevo al socio no dispara un falso aviso de cobro duplicado",
                    exAviso == null && mcRecobro.UltimoResultadoPago != null && mcRecobro.UltimoResultadoPago.Exitoso, Texto(exAviso));
                // Devolvemos este recobro para dejar limpio el escenario siguiente
                if (mcRecobro.UltimoResultadoPago != null && mcRecobro.UltimoResultadoPago.Pago != null)
                {
                    dev.DevolverPago(mcRecobro.UltimoResultadoPago.Pago.Id, "Limpieza recobro de prueba", CobroReferencia.GenerarNueva());
                }
            }
            finally { NotificadorCambioMiembro.OnMiembroModificado = prevNotif; }
        }

        // ---- 5. Cobro anterior a la 018 (sin vigencia previa guardada) y vigencia modificada fuera de la app ----
        long socioPre018 = Sql<long>("INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia) VALUES (N'Elena Antigua', N'Activo', GETDATE(), CONVERT(DATE, GETDATE()), DATEADD(MONTH, 1, CONVERT(DATE, GETDATE())), " + planMensual + "); SELECT CAST(SCOPE_IDENTITY() AS BIGINT);");
        long pagoPre018 = Sql<long>(@"INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico, NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico, MedioPago, OperadorId, OperadorUsuario, VigenciaInicioHistorico, VigenciaFinHistorico, AplicaVigencia, RegistradoUtc, DiaRegistro, VigenciaPreviaGuardada)
            VALUES (" + planMensual + ", " + socioPre018 + ", DATEADD(DAY, -1, CONVERT(DATE, GETDATE())), 450, N'" + CobroReferencia.GenerarNueva() + "', N'Elena Antigua', N'Mensual', 450, 1, N'Meses', N'Transferencia', (SELECT id FROM dbo.Operadores WHERE usuario = N'jefa'), N'jefa', CONVERT(DATE, GETDATE()), DATEADD(MONTH, 1, CONVERT(DATE, GETDATE())), 1, NULL, NULL, 0); SELECT CAST(SCOPE_IDENTITY() AS BIGINT);");

        using (Sesion("jefa", RolOperador.Admin))
        {
            Devoluciones_conexion dev = Devoluciones();
            DateTime finAntes = Sql<DateTime>("SELECT fechaFin FROM dbo.Miembros WHERE id = " + socioPre018);

            Exception sinConfirmar = Error(() => dev.DevolverPago(pagoPre018, "Devolucion pre-018", CobroReferencia.GenerarNueva(), confirmarSinRestaurarVigencia: false));
            ResultadoDevolucionPago confirmado = dev.DevolverPago(pagoPre018, "Devolucion pre-018 confirmada", CobroReferencia.GenerarNueva(), confirmarSinRestaurarVigencia: true);
            DateTime finDespues = Sql<DateTime>("SELECT fechaFin FROM dbo.Miembros WHERE id = " + socioPre018);

            Comprobar("Cobro sin vigencia previa (anterior a la 018) exige confirmación expresa (50186) y al confirmar no toca dbo.Miembros",
                Numero(sinConfirmar, DevolucionException.RequiereConfirmacionVigencia) &&
                !confirmado.VigenciaRestaurada && confirmado.MedioPago == "Transferencia" &&
                finAntes == finDespues && Sql<string>("SELECT estado FROM dbo.Miembros WHERE id = " + socioPre018) == "Activo" &&
                Sql<int>("SELECT COUNT(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'PAGO_DEVOLVER' AND entidadId = " + pagoPre018 + " AND detalle LIKE N'%ConfirmadaSinRestaurar=1%'") == 1,
                Texto(sinConfirmar) + " / " + confirmado.VigenciaDetalle);
        }

        // ---- 6. Vigencia modificada fuera de la app (TR_Miembros_VigenciaPago borra VigenciaPagoId) ----
        long socioEditado = Sql<long>("INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro) VALUES (N'Diego Editado', N'Inactivo', GETDATE()); SELECT CAST(SCOPE_IDENTITY() AS BIGINT);");
        PagoRegistrado pagoEditado;
        using (Sesion("jefa", RolOperador.Admin))
        {
            pagoEditado = CobrarPlan(socioEditado, planSemanal, hoy, 150m, "Efectivo");
            Exec("UPDATE dbo.Miembros SET fechaFin = DATEADD(DAY, 15, fechaFin) WHERE id = " + socioEditado);
            DateTime finManual = Sql<DateTime>("SELECT fechaFin FROM dbo.Miembros WHERE id = " + socioEditado);
            Devoluciones_conexion dev = Devoluciones();
            Exception exMod = Error(() => dev.DevolverPago(pagoEditado.Id, "Vigencia manual", CobroReferencia.GenerarNueva(), false));
            ResultadoDevolucionPago rMod = dev.DevolverPago(pagoEditado.Id, "Vigencia manual confirmada", CobroReferencia.GenerarNueva(), true);
            Comprobar("Si la vigencia cambió fuera de la app, exige confirmación expresa (50186) y conserva la vigencia actual",
                Numero(exMod, DevolucionException.RequiereConfirmacionVigencia) && !rMod.VigenciaRestaurada &&
                Sql<DateTime>("SELECT fechaFin FROM dbo.Miembros WHERE id = " + socioEditado) == finManual,
                Texto(exMod) + " / " + rMod.VigenciaDetalle);
        }

        // ---- 7. Plazo de 7 días (día 7 permitido, día 8 rechazado) y sin medio de pago ----
        long socioPlazo = Sql<long>("INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro) VALUES (N'Sofia Plazo', N'Inactivo', GETDATE()); SELECT CAST(SCOPE_IDENTITY() AS BIGINT);");
        PagoRegistrado pagoDia7, pagoDia8;
        using (Sesion("jefa", RolOperador.Admin))
        {
            pagoDia8 = CobrarPlan(socioPlazo, planSemanal, hoy.AddDays(-8), 150m, "Efectivo");
            Exec("UPDATE dbo.Pagos SET DiaRegistro = DATEADD(DAY, -8, dbo.fn_DiaGimnasio()) WHERE id = " + pagoDia8.Id);
            Exception ex8 = Error(() => Devoluciones().DevolverPago(pagoDia8.Id, "Fuera de plazo", CobroReferencia.GenerarNueva()));
            Comprobar("Cobro de membresía de hace 8 días se rechaza por plazo vencido (50184)",
                Numero(ex8, DevolucionException.PlazoVencido), Texto(ex8));

            long socioDia7 = Sql<long>("INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro) VALUES (N'Luis Dia7', N'Inactivo', GETDATE()); SELECT CAST(SCOPE_IDENTITY() AS BIGINT);");
            pagoDia7 = CobrarPlan(socioDia7, planSemanal, hoy.AddDays(-7), 150m, "Efectivo");
            Exec("UPDATE dbo.Pagos SET DiaRegistro = DATEADD(DAY, -7, dbo.fn_DiaGimnasio()) WHERE id = " + pagoDia7.Id);
            ResultadoDevolucionPago r7 = Devoluciones().DevolverPago(pagoDia7.Id, "Justo en el dia 7", CobroReferencia.GenerarNueva());
            Comprobar("Cobro de membresía de hace exactamente 7 días naturales sí se permite devolver",
                !r7.EraExistente && r7.VigenciaRestaurada && r7.Importe == 150m, r7.FolioDevolucion);

            Exec("ALTER TABLE dbo.Pagos NOCHECK CONSTRAINT CK_Pagos_Comprobante_Obligatorio;");
            long pagoSinMedio;
            try
            {
                pagoSinMedio = Sql<long>("INSERT INTO dbo.Pagos (IdMembresia, Fecha, Monto, MedioPago, AplicaVigencia) VALUES (" + planSemanal + ", GETDATE(), 150, NULL, 0); SELECT CAST(SCOPE_IDENTITY() AS BIGINT);");
            }
            finally
            {
                Exec("ALTER TABLE dbo.Pagos CHECK CONSTRAINT CK_Pagos_Comprobante_Obligatorio;");
            }
            Exception exSinMedio = Error(() => Devoluciones().DevolverPago(pagoSinMedio, "Sin medio", CobroReferencia.GenerarNueva()));
            Comprobar("Cobro sin medio de pago registrado se rechaza (50183)",
                Numero(exSinMedio, DevolucionException.SinMedioPago), Texto(exSinMedio));
        }

        // ---- 8. Socio eliminado (IdMiembro = NULL) y pago histórico (AplicaVigencia = 0) ----
        using (Sesion("jefa", RolOperador.Admin))
        {
            long pagoHuerfano = Sql<long>("INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, NombreSocioHistorico, NombrePlanHistorico, MedioPago, OperadorId, OperadorUsuario, AplicaVigencia) VALUES (" + planSemanal + ", NULL, GETDATE(), 150, N'Borrado', N'Semanal', N'Efectivo', (SELECT id FROM dbo.Operadores WHERE usuario = N'jefa'), N'jefa', 1); SELECT CAST(SCOPE_IDENTITY() AS BIGINT);");
            long pagoHistorico = Sql<long>("INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, NombreSocioHistorico, NombrePlanHistorico, MedioPago, OperadorId, OperadorUsuario, AplicaVigencia) VALUES (" + planSemanal + ", " + socio1 + ", GETDATE(), 150, N'Carlos Socio', N'Semanal', N'Efectivo', (SELECT id FROM dbo.Operadores WHERE usuario = N'jefa'), N'jefa', 0); SELECT CAST(SCOPE_IDENTITY() AS BIGINT);");
            ResultadoDevolucionPago rh1 = Devoluciones().DevolverPago(pagoHuerfano, "Socio eliminado", CobroReferencia.GenerarNueva());
            ResultadoDevolucionPago rh2 = Devoluciones().DevolverPago(pagoHistorico, "Asiento historico", CobroReferencia.GenerarNueva());
            Comprobar("Socio eliminado y pago con AplicaVigencia=0 devuelven el importe sin exigir confirmación de vigencia",
                !rh1.VigenciaRestaurada && !rh2.VigenciaRestaurada && rh1.Importe == 150m && rh2.Importe == 150m,
                rh1.VigenciaDetalle + " | " + rh2.VigenciaDetalle);
        }

        // ---- 9. Devolución de ventas reutilizando usp_Venta_Cancelar (plazo 7 días, idempotencia, doble devolución, motivo) ----
        Venta ventaOk, ventaDia8;
        using (Sesion("jefa", RolOperador.Admin))
        {
            ventaOk = VenderProducto(prodAgua, 25m, 4, "Tarjeta");
            ventaDia8 = VenderProducto(prodAgua, 25m, 2, "Efectivo");
            Exec("UPDATE dbo.Ventas SET FechaHora = DATEADD(DAY, -8, FechaHora) WHERE id = " + ventaDia8.Id);

            Devoluciones_conexion dev = Devoluciones();
            Exception exVenta8 = Error(() => dev.DevolverVenta(ventaDia8.Id, "Venta vieja", CobroReferencia.GenerarNueva()));
            Exception exVenta8Hist = Error(() => Ventas().CancelarVenta(ventaDia8.Id, "Desde historial"));
            Comprobar("Venta de hace 8 días se rechaza en Devoluciones y en Ventas -> Historial (50162)",
                Numero(exVenta8, DevolucionException.VentaPlazoVencido) && Numero(exVenta8Hist, 50162),
                Texto(exVenta8) + " / " + Texto(exVenta8Hist));

            string refVenta = CobroReferencia.GenerarNueva();
            ResultadoDevolucionVenta rv1 = dev.DevolverVenta(ventaOk.Id, "Producto defectuoso", refVenta);
            // Envejecer la venta a 10 días y reintentar con la misma referencia -> idempotente!
            Exec("UPDATE dbo.Ventas SET FechaHora = DATEADD(DAY, -10, FechaHora) WHERE id = " + ventaOk.Id);
            ResultadoDevolucionVenta rvRetry = dev.DevolverVenta(ventaOk.Id, "Producto defectuoso", refVenta);
            Exception exVentaDoble = Error(() => dev.DevolverVenta(ventaOk.Id, "Otra vez", CobroReferencia.GenerarNueva()));

            Comprobar("DevolverVenta reutiliza usp_Venta_Cancelar: guarda medio/importe/ref, reintenta idempotente y rechaza doble devolución (50164)",
                !rv1.EraExistente && rv1.Importe == 100m && rv1.MedioPago == "Tarjeta" &&
                rvRetry.EraExistente && Numero(exVentaDoble, DevolucionException.VentaYaDevuelta) &&
                Sql<string>("SELECT MedioPago FROM dbo.VentasCanceladas WHERE VentaId = " + ventaOk.Id) == "Tarjeta" &&
                Sql<decimal>("SELECT Importe FROM dbo.VentasCanceladas WHERE VentaId = " + ventaOk.Id) == 100m &&
                Sql<string>("SELECT ReferenciaOperacion FROM dbo.VentasCanceladas WHERE VentaId = " + ventaOk.Id) == refVenta &&
                Sql<int>("SELECT COUNT(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'VENTA_CANCELAR' AND entidadId = " + ventaOk.Id) == 1,
                Texto(exVentaDoble));
        }

        // ---- 9b. Bloqueo agotado (50160): no es un rechazo definitivo y la misma referencia sirve para reintentar ----
        using (Sesion("jefa", RolOperador.Admin))
        {
            Devoluciones_conexion dev = Devoluciones();
            long socioBloq = Sql<long>("INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro) VALUES (N'Bloqueo', N'Inactivo', GETDATE()); SELECT CAST(SCOPE_IDENTITY() AS BIGINT);");
            PagoRegistrado pagoBloq = CobrarPlan(socioBloq, planSemanal, hoy, 150m, "Efectivo");
            Venta ventaBloq = VenderProducto(prodAgua, 25m, 3, "Efectivo");
            string refPago = CobroReferencia.GenerarNueva(), refVentaBloq = CobroReferencia.GenerarNueva();
            Exception exPago = ConFilaBloqueada("Pagos", pagoBloq.Id, () => Error(() => dev.DevolverPago(pagoBloq.Id, "Con bloqueo", refPago)));
            Exception exVenta = ConFilaBloqueada("Ventas", ventaBloq.Id, () => Error(() => dev.DevolverVenta(ventaBloq.Id, "Con bloqueo", refVentaBloq)));
            int guardadas = Sql<int>("SELECT (SELECT COUNT(*) FROM dbo.PagosDevoluciones WHERE PagoId = " + pagoBloq.Id + ") + (SELECT COUNT(*) FROM dbo.VentasCanceladas WHERE VentaId = " + ventaBloq.Id + ");");
            ResultadoDevolucionPago rPago = dev.DevolverPago(pagoBloq.Id, "Con bloqueo", refPago);
            ResultadoDevolucionVenta rVenta = dev.DevolverVenta(ventaBloq.Id, "Con bloqueo", refVentaBloq);
            Comprobar("Un bloqueo agotado (50160) llega como resultado incierto, no como rechazo, y se reintenta con la misma referencia",
                exPago is SqlException && Numero(exPago, DevolucionException.BloqueoAgotado) && exVenta is SqlException && Numero(exVenta, DevolucionException.BloqueoAgotado) &&
                guardadas == 0 && !rPago.EraExistente && !rVenta.EraExistente, Texto(exPago) + " / " + Texto(exVenta));
        }

        // ---- 10. Cuadre total de ingresos, reportes, actividad reciente y exportación trimestral ----
        using (Sesion("jefa", RolOperador.Admin))
        {
            Pagos_conexion p = Pagos();

            // Cobros con hora real (019): el pase de día y las membresías de hoy la guardan y siguen contando en su día.
            decimal hoyAntes = p.ObtenerTotalIngresosRango(hoy, hoy);
            bool yaRegistrada;
            DateTime? fechaVisita;
            string refVisita = Visitas().EmitirReferencia(new Visitas_agregar { Nombre = "Visita con hora", Precio = 80m, Fecha = hoy }, "Efectivo", 0).ReferenciaOperacion;
            Visitas().RegistrarVisita(refVisita, null, out yaRegistrada, out fechaVisita);
            decimal hoyConVisita = p.ObtenerTotalIngresosRango(hoy, hoy);
            long socioHora = Sql<long>("INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro) VALUES (N'Cobro con hora', N'Inactivo', GETDATE()); SELECT CAST(SCOPE_IDENTITY() AS BIGINT);");
            PagoRegistrado pagoHora = CobrarPlan(socioHora, planSemanal, hoy, 150m, "Efectivo");
            decimal hoyConPago = p.ObtenerTotalIngresosRango(hoy, hoy);
            Devoluciones().DevolverPago(pagoHora.Id, "Cobro con hora", CobroReferencia.GenerarNueva());
            decimal hoyTrasDevolver = p.ObtenerTotalIngresosRango(hoy, hoy);
            Comprobar("Con la hora real de la 019, un pase de día y una membresía suman hoy y la devolución resta exactamente su importe",
                fechaVisita.HasValue && fechaVisita.Value.Date == hoy && fechaVisita.Value.TimeOfDay > TimeSpan.Zero &&
                pagoHora.Fecha.Date == hoy && pagoHora.Fecha.TimeOfDay > TimeSpan.Zero &&
                hoyConVisita == hoyAntes + 80m && hoyConPago == hoyConVisita + 150m && hoyTrasDevolver == hoyConVisita &&
                Sql<int>("SELECT COUNT(*) FROM dbo.PagosDevoluciones d JOIN dbo.Pagos g ON g.id = d.PagoId WHERE g.id = " + pagoHora.Id + " AND d.FechaHora >= g.Fecha") == 1,
                hoyAntes + " -> " + hoyConVisita + " -> " + hoyConPago + " -> " + hoyTrasDevolver + "; visita " + fechaVisita + ", cobro " + pagoHora.Fecha);

            DateTime desde = hoy.AddDays(-15);
            decimal totalRango = p.ObtenerTotalIngresosRango(desde, hoy);
            decimal planesRango = p.ReportePagosConNombreMembresia(desde, hoy).Sum(x => x.Monto);
            decimal visitasRango = p.ObtenerTotalesVisitasPorFecha(desde, hoy).TotalVisitas;
            decimal productosRango = p.ObtenerTotalesProductosPorFecha(desde, hoy).TotalProductos;
            decimal sumaPagosPeriodo = p.ObtenerPagosDelPeriodo(desde, hoy).Sum(x => x.Monto);
            decimal directaSql = Sql<decimal>(@"
                SELECT CAST(
                    ISNULL((SELECT SUM(Monto) FROM dbo.Pagos WHERE Fecha >= @d AND Fecha < @h), 0)
                  - ISNULL((SELECT SUM(Importe) FROM dbo.PagosDevoluciones WHERE FechaHora >= @d AND FechaHora < @h), 0)
                  + ISNULL((SELECT SUM(precio) FROM dbo.Visitas WHERE fecha >= @d AND fecha < @h), 0)
                  + ISNULL((SELECT SUM(Total) FROM dbo.Ventas WHERE FechaHora >= @d AND FechaHora < @h), 0)
                  - ISNULL((SELECT SUM(v.Total) FROM dbo.VentasCanceladas c JOIN dbo.Ventas v ON v.id = c.VentaId WHERE c.FechaHora >= @d AND c.FechaHora < @h), 0)
                AS DECIMAL(18,2));".Replace("@d", "'" + desde.ToString("yyyyMMdd") + "'").Replace("@h", "'" + hoy.AddDays(1).ToString("yyyyMMdd") + "'"));

            decimal totalGeneral = p.ObtenerTotal();
            decimal totalMes = p.ObtenerTotalMes(hoy);
            decimal sumaSemanasMes = p.ObtenerPagosPorSemanaDelMesActual(hoy).Sum(s => s.Total);
            decimal totalSemana = p.ObtenerTotalSemana(hoy);
            decimal sumaDiasSemana = p.ObtenerPagosSemanaActual(hoy).Sum(d => d.Total);
            List<ActividadReciente> recientes = p.ObtenerActividadReciente(50);

            Comprobar("Totales e ingresos de Inicio y Pagos descuentan membresías devueltas y ventas canceladas con cuadre exacto",
                totalRango == directaSql && (planesRango + visitasRango + productosRango) == totalRango &&
                sumaPagosPeriodo == planesRango && totalMes == sumaSemanasMes && totalSemana == sumaDiasSemana &&
                recientes.Any(a => a.Titulo == "Membresía devuelta" && a.Monto == -450m) &&
                recientes.Any(a => a.Titulo == "Venta cancelada" && a.Monto == -100m),
                "rango=" + totalRango + ", sql=" + directaSql + ", planes=" + planesRango + ", periodo=" + sumaPagosPeriodo + ", total=" + totalGeneral);

            // Exportación trimestral descuenta devoluciones en Resumen_por_miembro y las incluye en Pagos_por_miembro
            string dirCsv = Path.Combine(Path.GetTempPath(), "DevCsv_" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(dirCsv);
            try
            {
                int trim = ((hoy.Month - 1) / 3) + 1;
                ResultadoExportacion res = Exportacion().Exportar(dirCsv, hoy.Year, trim);
                string[] detalleCsv = File.ReadAllLines(res.Archivos[0]);
                string[] resumenCsv = File.ReadAllLines(res.Archivos[1]);
                decimal sumaResumen = resumenCsv.Skip(1).Sum(l => decimal.Parse(l.Split(',')[3], CultureInfo.InvariantCulture));
                DateTime iniT = new DateTime(hoy.Year, (trim - 1) * 3 + 1, 1);
                DateTime finT = iniT.AddMonths(3);
                decimal netoTrimSql = Sql<decimal>(
                    "SELECT ISNULL((SELECT SUM(Monto) FROM dbo.Pagos WHERE Fecha >= '" + iniT.ToString("yyyyMMdd") + "' AND Fecha < '" + finT.ToString("yyyyMMdd") + "'), 0) " +
                    "- ISNULL((SELECT SUM(Importe) FROM dbo.PagosDevoluciones WHERE FechaHora >= '" + iniT.ToString("yyyyMMdd") + "' AND FechaHora < '" + finT.ToString("yyyyMMdd") + "'), 0);");
                Comprobar("Exportación trimestral conserva cobros originales, añade filas de devolución y cuadra el neto en el resumen",
                    detalleCsv.Any(l => l.Contains("Devolución ·") && l.Contains("-450.00")) && sumaResumen == netoTrimSql,
                    "resumen=" + sumaResumen + ", sql=" + netoTrimSql);
            }
            finally { Directory.Delete(dirCsv, true); }
        }

        // ---- 11. Concurrencia (RCSI OFF y RCSI ON): dos devoluciones simultáneas del mismo cobro ----
        foreach (bool rcsi in new[] { false, true })
        {
            Exec("ALTER DATABASE CURRENT SET READ_COMMITTED_SNAPSHOT " + (rcsi ? "ON" : "OFF") + " WITH ROLLBACK IMMEDIATE;");
            long socioConc = Sql<long>("INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro) VALUES (N'Conc " + (rcsi ? "ON" : "OFF") + "', N'Inactivo', GETDATE()); SELECT CAST(SCOPE_IDENTITY() AS BIGINT);");
            PagoRegistrado pagoConc;
            byte[] tokAdmin;
            using (Sesion("jefa", RolOperador.Admin))
            {
                pagoConc = CobrarPlan(socioConc, planSemanal, hoy, 150m, "Efectivo");
                tokAdmin = Token();
            }

            ManualResetEventSlim barrera = new ManualResetEventSlim(false);
            Task<Exception>[] tareas = Enumerable.Range(0, 2).Select(i => Task.Run(() =>
            {
                barrera.Wait();
                return ComoAplicacion("dbo.usp_Pago_Devolver", k =>
                {
                    k.Parameters.AddWithValue("@TokenSesion", tokAdmin);
                    k.Parameters.AddWithValue("@PagoId", pagoConc.Id);
                    k.Parameters.AddWithValue("@Motivo", "Carrera " + i);
                    k.Parameters.AddWithValue("@ReferenciaOperacion", CobroReferencia.GenerarNueva());
                }, CommandType.StoredProcedure);
            })).ToArray();
            barrera.Set();
            Task.WaitAll(tareas);

            int okCount = tareas.Count(t => t.Result == null);
            int dupCount = tareas.Count(t => Numero(t.Result, 50182));
            Comprobar("Concurrencia doble devolución (RCSI " + (rcsi ? "ON" : "OFF") + "): exactamente 1 éxito, 1 rechazo 50182 y 0 deadlocks",
                okCount == 1 && dupCount == 1 && Sql<int>("SELECT COUNT(*) FROM dbo.PagosDevoluciones WHERE PagoId = " + pagoConc.Id) == 1,
                "ok=" + okCount + ", dup=" + dupCount + ", errores=[" + string.Join("; ", tareas.Where(t => t.Result != null).Select(t => Texto(t.Result))) + "]");
        }
    }
}
'@

$tempDir = Join-Path ([IO.Path]::GetTempPath()) ("Devoluciones_" + [Guid]::NewGuid().ToString("N"))
$dbName = "GymDevoluciones_" + [Guid]::NewGuid().ToString("N").Substring(0, 10)
$login = "app_dev_" + [Guid]::NewGuid().ToString("N").Substring(0, 8)
$masterCs = "Server=$SqlServerInstance;Database=master;Integrated Security=True;TrustServerCertificate=True;"
$testCs = "Server=$SqlServerInstance;Database=$dbName;Integrated Security=True;TrustServerCertificate=True;Pooling=False;"

[void](New-Item -ItemType Directory -Path $tempDir)
try {
    Copy-Item -LiteralPath $coreDll -Destination $tempDir
    $fuente = Join-Path $tempDir "PruebaDevoluciones.cs"
    $exe = Join-Path $tempDir "PruebaDevoluciones.exe"
    [IO.File]::WriteAllText($fuente, $codigo, (New-Object System.Text.UTF8Encoding($true)))
    $salida = & $cscExe /nologo /target:exe /langversion:7.3 "/out:$exe" /r:System.dll /r:System.Core.dll /r:System.Data.dll "/r:$(Join-Path $tempDir 'Gym_System.Core.dll')" $fuente 2>&1
    if (-not (Test-Path -LiteralPath $exe)) { throw "No compiló la prueba: $($salida -join '; ')" }

    # Base migrada paso a paso (v1 + 001..020 y la 020 otra vez)
    Invoke-LotesSql $masterCs "CREATE DATABASE [$dbName];"
    $ddl = Get-Content -LiteralPath (Join-Path $RepoRoot "scripts\fixtures\SistemaGimnasio_v1_inicial.sql") -Raw -Encoding UTF8
    $ddl = [regex]::Replace($ddl, '(?im)^\s*USE\s+master\s*;.*$', '')
    $ddl = [regex]::Replace($ddl, "(?is)IF\s+DB_ID\('SistemaGimnasio'\).*?END\s*;?", '')
    $ddl = [regex]::Replace($ddl, '(?im)^\s*USE\s+\[?SistemaGimnasio\]?\s*;.*$', '')
    Invoke-LotesSql $testCs $ddl

    $migraciones = @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot "database\migrations") -Filter "*.sql" | Sort-Object Name)
    foreach ($archivo in $migraciones) { Invoke-LotesSql $testCs (Get-Content -LiteralPath $archivo.FullName -Raw -Encoding UTF8) }
    Invoke-LotesSql $testCs $mig20 # idempotente

    Invoke-LotesSql $testCs "IF DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime') IS NULL CREATE ROLE rl_GymAppRuntime; CREATE LOGIN [$login] WITH PASSWORD = N'$([guid]::NewGuid().ToString())aA1!', CHECK_POLICY = OFF; CREATE USER [$login] FOR LOGIN [$login]; ALTER ROLE rl_GymAppRuntime ADD MEMBER [$login];"
    $sqlPriv = $privilegios -replace '\$\(AppSqlUser\)', $login
    $sqlPriv = [regex]::Replace($sqlPriv, '(?im)^\s*:.*$', '')
    $sqlPriv = [regex]::Replace($sqlPriv, '(?im)^\s*USE\s+\[?SistemaGimnasio\]?\s*;?\s*$', '')
    Invoke-LotesSql $testCs $sqlPriv

    Invoke-LotesSql $testCs @"
INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal, claveIteraciones, claveAlgoritmo, activo, requiereCambioClave) VALUES
 (N'jefa', N'Jefa de Prueba', N'admin', N'HASH_jefa', N'SAL', 600000, N'PBKDF2-SHA256', 1, 0),
 (N'recep', N'Recepción de Prueba', N'recepcion', N'HASH_recep', N'SAL', 600000, N'PBKDF2-SHA256', 1, 0);
INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES (N'Mensual', 1, 450, N'Meses'), (N'Semanal', 7, 150, N'Días');
"@

    $psi = New-Object System.Diagnostics.ProcessStartInfo($exe, "`"$testCs`" `"$login`"")
    $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $proc = [System.Diagnostics.Process]::Start($psi)
    $lineas = @($proc.StandardOutput.ReadToEnd() -split "`r?`n")
    $proc.WaitForExit()
    foreach ($linea in $lineas) {
        $partes = $linea -split "`t", 3
        if ($partes.Count -eq 3) { Assert-Check $partes[1] ($partes[0] -eq "PASS") $partes[2] }
    }

    # Reejecutar la 020 con devoluciones ya registradas conserva todos los datos
    $antes = Get-Escalar $testCs "SELECT CONCAT((SELECT COUNT(*) FROM dbo.PagosDevoluciones), '|', (SELECT CHECKSUM_AGG(CHECKSUM(*)) FROM dbo.PagosDevoluciones), '|', (SELECT COUNT(*) FROM dbo.VentasCanceladas));"
    Invoke-LotesSql $testCs $mig20
    $despues = Get-Escalar $testCs "SELECT CONCAT((SELECT COUNT(*) FROM dbo.PagosDevoluciones), '|', (SELECT CHECKSUM_AGG(CHECKSUM(*)) FROM dbo.PagosDevoluciones), '|', (SELECT COUNT(*) FROM dbo.VentasCanceladas));"
    Assert-Check "Reejecutar la migración 020 conserva todas las devoluciones existentes" ($antes -eq $despues) "$antes -> $despues"

    # Arnés de interfaz WPF (DevolucionesWindow) si existe Sistema_Gimnasio.exe
    if (Test-Path -LiteralPath $appExe) {
        $codigoUi = @'
using System;
using System.Collections.Generic;
using System.Data.SqlClient;
using System.Linq;
using System.Reflection;
using System.Text;
using System.Windows;
using System.Windows.Controls;
using Gym_System.Core;
using Sistema_Gimnasio;

// Se ejecuta en un AppDomain propio: Application.ResourceAssembly solo se puede fijar donde no hay ensamblado de entrada.
public sealed class PruebaDevolucionesUi : MarshalByRefObject
{
    private const BindingFlags Todo = BindingFlags.Instance | BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic;

    private static T Campo<T>(object o, string nombre) { return (T)o.GetType().GetField(nombre, Todo).GetValue(o); }

    [STAThread]
    public static int Main(string[] args)
    {
        AppDomain dominio = AppDomain.CreateDomain("devoluciones", null, new AppDomainSetup { ApplicationBase = AppDomain.CurrentDomain.BaseDirectory });
        PruebaDevolucionesUi prueba = (PruebaDevolucionesUi)dominio.CreateInstanceAndUnwrap(typeof(PruebaDevolucionesUi).Assembly.FullName, typeof(PruebaDevolucionesUi).FullName);
        prueba.Ejecutar(args[0], args[1]);
        // Con los resultados escritos se termina en seco: salir puede esperar para siempre a los hilos de WPF.
        System.Diagnostics.Process.GetCurrentProcess().Kill();
        return 0;
    }

    public void Ejecutar(string cs, string login)
    {
        Console.OutputEncoding = new UTF8Encoding(false);
        Application app = null;
        IDisposable ctxUi = null;
        try
        {
            Application.ResourceAssembly = typeof(App).Assembly;
            app = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
            foreach (string origen in new[] { "Temas/Clasico.xaml", "Temas/Estilos.xaml" })
            {
                app.Resources.MergedDictionaries.Add(new ResourceDictionary { Source = new Uri(origen, UriKind.Relative) });
            }

            long adminId;
            using (var c = new SqlConnection(cs))
            {
                c.Open();
                using (var k = new SqlCommand("SELECT id FROM dbo.Operadores WHERE usuario = N'jefa';", c)) adminId = Convert.ToInt64(k.ExecuteScalar());
            }
            Assembly core = typeof(Autorizacion).Assembly;
            object repo = Activator.CreateInstance(core.GetType("Gym_System.Core.Operadores_conexion"), Todo, null, new object[] { cs }, null);
            byte[] token = (byte[])repo.GetType().GetMethod("AbrirSesionServidor", Todo).Invoke(repo, new object[] { "jefa", "HASH_jefa" });
            ConstructorInfo ctor = typeof(OperadorAutenticado).GetConstructors(Todo).OrderByDescending(c => c.GetParameters().Length).First();
            OperadorAutenticado op = (OperadorAutenticado)ctor.Invoke(new object[] { adminId, "jefa", "Prueba jefa", RolOperador.Admin, DateTime.UtcNow, false, token });
            MethodInfo usar = typeof(SesionOperador).GetMethod("UsarContextoTemporal", Todo);
            object[] a2 = usar.GetParameters().Select(p => p.ParameterType == typeof(OperadorAutenticado) ? (object)op : p.HasDefaultValue ? p.DefaultValue : null).ToArray();
            ctxUi = (IDisposable)usar.Invoke(null, a2);
            typeof(Autorizacion).GetMethod("ConfigurarValidadorOperador", Todo).Invoke(null, new object[]
            {
                (Func<long, OperadorResumen>)(oid => new OperadorResumen(oid, "jefa", "Prueba jefa", RolOperador.Admin, true, false, DateTime.UtcNow))
            });
            typeof(Auditoria).GetMethod("ConfigurarRepositorio", Todo).Invoke(null, new object[]
            {
                Activator.CreateInstance(core.GetType("Gym_System.Core.Auditoria_conexion"), Todo, null, new object[] { cs }, null)
            });

            // Nuevo pago y nueva venta para devolver desde la ventana WPF
            long planId, socioId, prodId;
            using (var c = new SqlConnection(cs))
            {
                c.Open();
                using (var k = new SqlCommand("SELECT id FROM dbo.Membresias WHERE nombre = N'Semanal';", c)) planId = Convert.ToInt64(k.ExecuteScalar());
                using (var k = new SqlCommand("INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro) VALUES (N'UI Socio', N'Inactivo', GETDATE()); SELECT CAST(SCOPE_IDENTITY() AS BIGINT);", c)) socioId = Convert.ToInt64(k.ExecuteScalar());
                using (var k = new SqlCommand("SELECT TOP 1 id FROM dbo.Productos;", c)) prodId = Convert.ToInt64(k.ExecuteScalar());
            }
            Miembro_Conexion mc = new Miembro_Conexion(cs);
            InstantaneaPlanMostrado planUi = mc.PrepararResumenCobro(socioId, planId, DateTime.Today).CrearInstantaneaPlan();
            mc.RegistrarPago(socioId, planId, DateTime.Today, 150m, CobroReferencia.GenerarNueva(), "Efectivo", planUi);
            PagoRegistrado pagoUi = mc.UltimoResultadoPago.Pago;

            Action<SqlConnection> restringir = c => { using (var k = new SqlCommand("EXECUTE AS LOGIN = N'" + login + "';", c)) k.ExecuteNonQuery(); };
            Ventas_conexion vc = (Ventas_conexion)Activator.CreateInstance(typeof(Ventas_conexion), Todo, null, new object[] { cs, restringir, (Guid?)Guid.NewGuid() }, null);
            SolicitudVenta sv = new SolicitudVenta { ReferenciaOperacion = CobroReferencia.GenerarNueva(), MedioPago = "Efectivo", Renglones = { new RenglonSolicitud { ProductoId = prodId, Cantidad = 1, PrecioVisto = 25m } } };
            vc.EmitirReferencia(sv, vc.RevisarVenta(sv).UltimaEmision);
            Venta ventaUi = vc.RegistrarVenta(sv);

            Devoluciones_conexion dc = (Devoluciones_conexion)Activator.CreateInstance(typeof(Devoluciones_conexion), Todo, null, new object[] { cs, restringir }, null);
            DevolucionesWindow win = (DevolucionesWindow)Activator.CreateInstance(typeof(DevolucionesWindow), Todo, null, new object[] { dc }, null);
            typeof(DevolucionesWindow).GetProperty("ConfirmarDevolucionPago", Todo).SetValue(win, (Func<PagoParaDevolucion, Tuple<bool, string, bool>>)(p => Tuple.Create(true, "Devolucion desde UI", false)), null);
            typeof(DevolucionesWindow).GetProperty("ConfirmarDevolucionVenta", Todo).SetValue(win, (Func<VentaParaDevolucion, Tuple<bool, string>>)(v => Tuple.Create(true, "Venta devuelta desde UI")), null);

            DataGrid gridPagos = Campo<DataGrid>(win, "gridPagos");
            List<PagoParaDevolucion> pagos = (List<PagoParaDevolucion>)gridPagos.ItemsSource;
            PagoParaDevolucion filaPago = pagos.Single(p => p.IdPago == pagoUi.Id);
            gridPagos.SelectedItem = filaPago;
            Button btnPago = Campo<Button>(win, "btnDevolverPago");
            bool habilitadoAntes = btnPago.IsEnabled;
            typeof(DevolucionesWindow).GetMethod("btnDevolverPago_Click", Todo).Invoke(win, new object[] { btnPago, new RoutedEventArgs() });
            bool deshabilitadoDespues = !btnPago.IsEnabled;
            string estadoPago = Campo<TextBlock>(win, "txtEstado").Text;
            Console.WriteLine((habilitadoAntes && deshabilitadoDespues && estadoPago.Contains("Devolución DEV-") ? "PASS" : "FAIL") +
                "\tUI WPF: DevolucionesWindow devuelve una membresía, actualiza estado y deshabilita doble devolución\t" + estadoPago);

            RadioButton tabVentas = Campo<RadioButton>(win, "apartadoVentas");
            tabVentas.IsChecked = true;
            DataGrid gridVentas = Campo<DataGrid>(win, "gridVentas");
            List<VentaParaDevolucion> ventas = (List<VentaParaDevolucion>)gridVentas.ItemsSource;
            VentaParaDevolucion filaVenta = ventas.Single(v => v.Id == ventaUi.Id);
            gridVentas.SelectedItem = filaVenta;
            Button btnVenta = Campo<Button>(win, "btnDevolverVenta");
            bool vHabAntes = btnVenta.IsEnabled;
            typeof(DevolucionesWindow).GetMethod("btnDevolverVenta_Click", Todo).Invoke(win, new object[] { btnVenta, new RoutedEventArgs() });
            bool vDeshabDespues = !btnVenta.IsEnabled;
            string estadoVenta = Campo<TextBlock>(win, "txtEstado").Text;
            Console.WriteLine((vHabAntes && vDeshabDespues && estadoVenta.Contains(ventaUi.Folio) ? "PASS" : "FAIL") +
                "\tUI WPF: DevolucionesWindow devuelve una venta reutilizando usp_Venta_Cancelar\t" + estadoVenta);

            // Bloqueo agotado (50160): el aviso y la referencia se conservan aunque entretanto se complete otra devolución.
            Func<string, object> escalar = sql =>
            {
                using (var c = new SqlConnection(cs)) { c.Open(); using (var k = new SqlCommand(sql, c)) return k.ExecuteScalar(); }
            };
            Func<Venta> vender = () =>
            {
                SolicitudVenta s = new SolicitudVenta { ReferenciaOperacion = CobroReferencia.GenerarNueva(), MedioPago = "Efectivo", Renglones = { new RenglonSolicitud { ProductoId = prodId, Cantidad = 1, PrecioVisto = 25m } } };
                vc.EmitirReferencia(s, vc.RevisarVenta(s).UltimaEmision);
                return vc.RegistrarVenta(s);
            };
            long socioBloq = Convert.ToInt64(escalar("INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro) VALUES (N'UI Bloqueo', N'Inactivo', GETDATE()); SELECT CAST(SCOPE_IDENTITY() AS BIGINT);"));
            mc.RegistrarPago(socioBloq, planId, DateTime.Today, 150m, CobroReferencia.GenerarNueva(), "Efectivo", mc.PrepararResumenCobro(socioBloq, planId, DateTime.Today).CrearInstantaneaPlan());
            PagoRegistrado pagoBloq = mc.UltimoResultadoPago.Pago;
            Venta ventaBloq = vender(), otraVenta = vender();
            Border panel = Campo<Border>(win, "panelReintento");
            TextBlock aviso = Campo<TextBlock>(win, "txtReintentoDetalle");
            Func<string> referencia = () => System.Text.RegularExpressions.Regex.Match(aviso.Text, @"\(ref\. ([^)]+)\)").Groups[1].Value;
            Action<string> pulsar = nombre => typeof(DevolucionesWindow).GetMethod(nombre, Todo).Invoke(win, new object[] { win, new RoutedEventArgs() });
            Action<long> devolverVenta = id =>
            {
                pulsar("btnBuscar_Click");
                gridVentas.SelectedItem = ((List<VentaParaDevolucion>)gridVentas.ItemsSource).Single(v => v.Id == id);
                pulsar("btnDevolverVenta_Click");
            };
            Action<string, long, Action> conBloqueo = (tabla, id, accion) =>
            {
                using (var c = new SqlConnection(cs))
                {
                    c.Open();
                    using (SqlTransaction tx = c.BeginTransaction())
                    {
                        using (var k = new SqlCommand("SELECT id FROM dbo." + tabla + " WITH (XLOCK, HOLDLOCK, ROWLOCK) WHERE id = " + id + ";", c, tx)) k.ExecuteScalar();
                        accion();
                        tx.Rollback();
                    }
                }
            };

            Campo<RadioButton>(win, "apartadoMembresias").IsChecked = true;
            gridPagos.SelectedItem = ((List<PagoParaDevolucion>)gridPagos.ItemsSource).Single(p => p.IdPago == pagoBloq.Id);
            conBloqueo("Pagos", pagoBloq.Id, () => pulsar("btnDevolverPago_Click"));
            string refPago = referencia();
            bool pagoPendiente = panel.Visibility == Visibility.Visible && refPago.Length > 0 && aviso.Text.Contains(pagoBloq.FolioComprobante);

            tabVentas.IsChecked = true;
            devolverVenta(otraVenta.Id);
            bool sigueTrasOtra = Campo<TextBlock>(win, "txtEstado").Text.Contains(otraVenta.Folio) && panel.Visibility == Visibility.Visible && referencia() == refPago;

            // Una segunda sin confirmar no sustituye a la primera; volver a devolverla desde la lista conserva su referencia.
            conBloqueo("Ventas", ventaBloq.Id, () => devolverVenta(ventaBloq.Id));
            string refVentaBloq = referencia();
            bool dosPendientes = refVentaBloq != refPago && aviso.Text.Contains(ventaBloq.Folio) && aviso.Text.Contains(pagoBloq.FolioComprobante);
            devolverVenta(ventaBloq.Id);
            bool ventaResuelta = (string)escalar("SELECT ReferenciaOperacion FROM dbo.VentasCanceladas WHERE VentaId = " + ventaBloq.Id) == refVentaBloq && referencia() == refPago;

            pulsar("btnReintentar_Click");
            string refGuardada = escalar("SELECT ReferenciaOperacion FROM dbo.PagosDevoluciones WHERE PagoId = " + pagoBloq.Id) as string;
            bool pagoResuelto = refGuardada == refPago && panel.Visibility == Visibility.Collapsed;
            Console.WriteLine((pagoPendiente && sigueTrasOtra && dosPendientes && ventaResuelta && pagoResuelto ? "PASS" : "FAIL") +
                "\tUI WPF: un bloqueo agotado (50160) conserva aviso y referencia, también al completar otra devolución, y se reintenta con ella\t" +
                "pendiente=" + pagoPendiente + ", sigue tras otra=" + sigueTrasOtra + ", dos=" + dosPendientes + ", venta=" + ventaResuelta + ", cobro=" + pagoResuelto);
        }
        catch (Exception ex)
        {
            Console.WriteLine("FAIL\tUI WPF: DevolucionesWindow\t" + ex.ToString().Replace("\r", " ").Replace("\n", " "));
        }
        finally
        {
            if (ctxUi != null) ctxUi.Dispose();
            SesionOperador.Cerrar();
            typeof(Autorizacion).GetMethod("RestablecerValidadorPorDefecto", Todo).Invoke(null, null);
            typeof(Auditoria).GetMethod("RestablecerRepositorioPorDefecto", Todo).Invoke(null, null);
            if (app != null) app.Shutdown();
        }
    }
}
'@
        $uiDir = Join-Path $tempDir "ui"
        [void](New-Item -ItemType Directory -Path $uiDir)
        Copy-Item -Path (Join-Path (Split-Path -Parent $appExe) "*") -Destination $uiDir -Force
        $fuenteUi = Join-Path $uiDir "PruebaDevolucionesUi.cs"
        $exeUi = Join-Path $uiDir "PruebaDevolucionesUi.exe"
        [IO.File]::WriteAllText($fuenteUi, $codigoUi, (New-Object System.Text.UTF8Encoding($true)))
        $wpfDir = Join-Path ([Runtime.InteropServices.RuntimeEnvironment]::GetRuntimeDirectory()) "WPF"
        $salidaUi = & $cscExe /nologo /target:exe /langversion:7.3 "/out:$exeUi" `
            /r:System.dll /r:System.Core.dll /r:System.Data.dll /r:System.Xaml.dll `
            "/r:$(Join-Path $wpfDir 'PresentationCore.dll')" "/r:$(Join-Path $wpfDir 'PresentationFramework.dll')" "/r:$(Join-Path $wpfDir 'WindowsBase.dll')" `
            "/r:$(Join-Path $uiDir 'Gym_System.Core.dll')" "/r:$(Join-Path $uiDir 'Sistema_Gimnasio.exe')" $fuenteUi 2>&1
        if (-not (Test-Path -LiteralPath $exeUi)) {
            Assert-Check "Compilación del arnés WPF de DevolucionesWindow" $false ($salidaUi -join "; ")
        } else {
            $psiUi = New-Object System.Diagnostics.ProcessStartInfo($exeUi, "`"$testCs`" `"$login`"")
            $psiUi.UseShellExecute = $false; $psiUi.RedirectStandardOutput = $true; $psiUi.StandardOutputEncoding = [Text.Encoding]::UTF8
            $procUi = [System.Diagnostics.Process]::Start($psiUi)
            $lineasUi = @($procUi.StandardOutput.ReadToEnd() -split "`r?`n")
            $procUi.WaitForExit()
            foreach ($linea in $lineasUi) {
                $partes = $linea -split "`t", 3
                if ($partes.Count -eq 3) { Assert-Check $partes[1] ($partes[0] -eq "PASS") $partes[2] }
            }
        }
    }

    Assert-Check "Se ejecutaron todas las comprobaciones de devoluciones" ($passedChecks + $failedChecks -ge 28) "$($passedChecks + $failedChecks)"
} catch {
    Assert-Check "Prueba de devoluciones" $false $_.Exception.Message
} finally {
    [System.Data.SqlClient.SqlConnection]::ClearAllPools()
    try {
        Invoke-LotesSql $masterCs "IF DB_ID(N'$dbName') IS NOT NULL BEGIN ALTER DATABASE [$dbName] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$dbName]; END; IF SUSER_ID(N'$login') IS NOT NULL DROP LOGIN [$login];"
    } catch { Write-Host "[WARN] Limpieza de la base temporal: $($_.Exception.Message)" -ForegroundColor Yellow }
    Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "Devoluciones: $passedChecks pasaron, $failedChecks fallaron." -ForegroundColor Cyan
if ($failedChecks -gt 0) { exit 1 }
exit 0
