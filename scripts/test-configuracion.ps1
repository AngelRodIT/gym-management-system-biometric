[CmdletBinding()]
param(
    [string]$RepoRoot,
    [string]$SqlServerInstance = "",
    [switch]$RequireSql
)

# Configuración, limpieza de socios vencidos y exportación trimestral (migración 013) contra una base aislada.
# Usa Gym_System.Core.dll compilado en Release y un login restringido a rl_GymAppRuntime, como en producción.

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

Write-Host "=== Configuración, limpieza de socios y exportación (migración 013) ===" -ForegroundColor Cyan

$migPath = Join-Path $RepoRoot "database\migrations\013_configuracion_limpieza.sql"
$esquemaPath = Join-Path $RepoRoot "database\SistemaGimnasio.sql"
$mig = Get-Content -LiteralPath $migPath -Raw -Encoding UTF8
$esquema = Get-Content -LiteralPath $esquemaPath -Raw -Encoding UTF8
$privilegios = Get-Content -LiteralPath (Join-Path $RepoRoot "scripts\Configure-SqlLeastPrivilege.sql") -Raw -Encoding UTF8

# El cuerpo de cada procedimiento es el mismo en la migración (texto dinámico, comillas dobladas) y en el esquema inicial.
foreach ($proc in @("usp_Configuracion_FijarMesesLimpieza", "usp_Limpieza_Respaldar")) {
    $enMig = [regex]::Match($mig, "(?s)N'(CREATE OR ALTER PROCEDURE dbo\.$proc.*?\nEND)';").Groups[1].Value.Replace("''", "'").Replace("`r", "")
    $enBase = [regex]::Match($esquema, "(?s)(CREATE OR ALTER PROCEDURE dbo\.$proc.*?\nEND)\r?\nGO").Groups[1].Value.Replace("`r", "")
    Assert-Check "Paridad de $proc entre migración y esquema" (($enMig.Length -gt 200) -and ($enMig -ceq $enBase)) "$($enMig.Length) caracteres"
    Assert-Check "$proc exige administrador y tiene permiso de ejecución" (($enMig -match '@ExigirAdmin = 1') -and ($privilegios -match "GRANT EXECUTE ON dbo\.$proc TO \[rl_GymAppRuntime\]"))
}

if ([string]::IsNullOrWhiteSpace($SqlServerInstance)) {
    if ($RequireSql) { Assert-Check "SQL Server" $false "Falta -SqlServerInstance" }
    else { Write-Host "[SKIP] Indica -SqlServerInstance para la fase SQL." -ForegroundColor DarkYellow }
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
using System.Data.SqlClient;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using Gym_System.Core;

public static class Prueba
{
    private const BindingFlags Todo = BindingFlags.Instance | BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic;
    private static string _cs, _login, _respaldos;

    private static void Comprobar(string nombre, bool ok, string detalle = "")
    {
        Console.WriteLine((ok ? "PASS" : "FAIL") + "\t" + nombre + "\t" + detalle.Replace("\r", " ").Replace("\n", " "));
    }

    private static T Sql<T>(string sql)
    {
        using (var c = new SqlConnection(_cs)) { c.Open(); using (var k = new SqlCommand(sql, c)) return (T)Convert.ChangeType(k.ExecuteScalar(), typeof(T)); }
    }

    private static void Restringir(SqlConnection c)
    {
        using (var k = new SqlCommand("EXECUTE AS LOGIN = N'" + _login + "';", c)) k.ExecuteNonQuery();
    }

    private static Exception Error(Action a)
    {
        try { a(); return null; } catch (Exception ex) { return ex; }
    }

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
                        for (int i = 0; i < 100 && !tarea.IsCompleted && Sql<int>(EnEspera) == 0; i++) System.Threading.Thread.Sleep(50);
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

    private const string EnEspera = "SELECT COUNT(*) FROM sys.dm_exec_requests WHERE blocking_session_id <> 0 AND database_id = DB_ID()";

    private static LimpiezaSocios Limpieza() { return Con<LimpiezaSocios>(0, null); }

    // La primera conexión de la última operación: en la limpieza, la que la reserva y borra.
    private static SqlConnection _primera;

    // Ejecuta una acción justo al abrir la conexión número «apertura» de la operación. La limpieza abre dos: la que reserva, lee y borra, y
    // la del respaldo. En ella el momento 3 es el cierre de la segunda: terminó el respaldo y todavía no empezó el borrado.
    private static T Con<T>(int apertura, Action accion) { return Con<T>(n => { if (n == apertura) accion(); }); }

    private static T Con<T>(Action<int> alAbrir)
    {
        int abiertas = 0;
        // Sin pool: una conexión suplantada no puede volver a él.
        return (T)Activator.CreateInstance(typeof(T), Todo, null, new object[] { _cs + ";Pooling=False", (Action<SqlConnection>)(c =>
        {
            alAbrir(++abiertas);
            if (abiertas == 1) _primera = c;
            if (abiertas == 2 && typeof(T) == typeof(LimpiezaSocios)) c.StateChange += (o, e) => { if (e.CurrentState == System.Data.ConnectionState.Closed) alAbrir(3); };
            Restringir(c);
        }) }, null);
    }

    private static long Vencido(string nombre)
    {
        return Sql<long>("INSERT INTO dbo.Miembros (nombre, telefono, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia, huella) " +
            "SELECT N'" + nombre + "', N'5550002222', N'Inactivo', GETDATE(), DATEADD(MONTH, -6, CONVERT(DATE, GETDATE())), DATEADD(MONTH, -5, CONVERT(DATE, GETDATE())), MIN(id), N'HUELLA_ORIGINAL' FROM dbo.Membresias; " +
            "SELECT CAST(SCOPE_IDENTITY() AS BIGINT);");
    }

    private static bool Existe(long id) { return Sql<int>("SELECT COUNT(*) FROM dbo.Miembros WHERE id = " + id) == 1; }

    private static string Emitir(long id, int diasAtras)
    {
        string referencia = CobroReferencia.GenerarNueva();
        Sql<int>("INSERT INTO dbo.ReferenciasCobroEmitidas (ReferenciaOperacion, IdMiembro, OperadorId, OperadorUsuario, FechaEmisionUtc) SELECT N'" + referencia + "', " + id +
            ", id, usuario, DATEADD(DAY, -" + diasAtras + ", SYSUTCDATETIME()) FROM dbo.Operadores WHERE usuario = N'recep'; SELECT 1");
        return referencia;
    }

    private static int Respaldos() { return Sql<int>("SELECT COUNT(*) FROM msdb.dbo.backupset WHERE database_name = DB_NAME()"); }

    // Cambia de dónde sale la carpeta en el procedimiento real de esta base; el resto, incluido BACKUP DATABASE, se ejecuta tal cual.
    private static void FijarCarpeta(string expresion)
    {
        string actual = Sql<string>("SELECT definition FROM sys.sql_modules WHERE object_id = OBJECT_ID(N'dbo.usp_Limpieza_Respaldar')");
        string nueva = Regex.Replace(actual, @"CONVERT\(NVARCHAR\(260\), [^;]*\);", m => "CONVERT(NVARCHAR(260), " + expresion + ");");
        nueva = new Regex(@"CREATE\s+(OR\s+ALTER\s+)?PROCEDURE").Replace(nueva, "ALTER PROCEDURE", 1);
        if (nueva.IndexOf("CONVERT(NVARCHAR(260), " + expresion + ");", StringComparison.Ordinal) < 0) throw new InvalidOperationException("No se encontró la carpeta en usp_Limpieza_Respaldar.");
        using (var c = new SqlConnection(_cs)) { c.Open(); using (var k = new SqlCommand(nueva, c)) k.ExecuteNonQuery(); }
    }

    // Espera a que otra sesión de esta base quede realmente detenida por un bloqueo de «quien».
    private static bool EsperarBloqueadoPor(int quien)
    {
        for (int i = 0; i < 300; i++)
        {
            if (Sql<int>("SELECT COUNT(*) FROM sys.dm_exec_requests WHERE database_id = DB_ID() AND blocking_session_id = " + quien) > 0) return true;
            Thread.Sleep(100);
        }
        return false;
    }

    // Proceso aparte, como otro puesto: cobra con el código real de la aplicación y la sesión de recepción.
    private static void Cobrar(long id, string referencia)
    {
        ConfigurarAuditoria();
        using (Sesion("recep", RolOperador.Recepcion))
        {
            Miembro_Conexion conexion = new Miembro_Conexion(_cs);
            ResumenCobro resumen = conexion.PrepararResumenCobro(id, Sql<long>("SELECT MIN(id) FROM dbo.Membresias"), DateTime.Now);
            bool cobrado = conexion.RegistrarPago(id, resumen.IdMembresia, resumen.FechaPago, resumen.Monto, referencia, "Efectivo", resumen.CrearInstantaneaPlan());
            Console.WriteLine(cobrado ? "COBRADO" : "RECHAZADO");
        }
    }

    // El primer paso del cobro real: registra la referencia. El cobro queda iniciado y sin resolver.
    private static void IniciarCobro(long id, string referencia)
    {
        ConfigurarAuditoria();
        using (Sesion("recep", RolOperador.Recepcion)) new Miembro_Conexion(_cs).RegistrarReferenciaPendiente(id, referencia);
        Console.WriteLine("INICIADO");
    }

    // Otro puesto que reservó la limpieza y se queda justo antes de pedir el respaldo hasta que se cierra el proceso.
    private static void LimpiarSinTerminar(long id)
    {
        ConfigurarAuditoria();
        using (Sesion("jefa2", RolOperador.Admin))
        {
            Exception ex = Error(() => Con<LimpiezaSocios>(2, () => { Console.WriteLine("RESERVADA"); Thread.Sleep(Timeout.Infinite); }).Ejecutar(new[] { id }, 3));
            Console.WriteLine(ex == null ? "TERMINADA" : ex.Message);
        }
    }

    private static Process OtroPuesto(string accion, long id, string referencia)
    {
        return Process.Start(new ProcessStartInfo(typeof(Prueba).Assembly.Location, "\"" + _cs + "\" \"" + _login + "\" " + accion + " " + id + " " + referencia)
            { UseShellExecute = false, RedirectStandardOutput = true });
    }

    private static void ConfigurarAuditoria()
    {
        object auditoria = Activator.CreateInstance(typeof(Autorizacion).Assembly.GetType("Gym_System.Core.Auditoria_conexion"), Todo, null, new object[] { _cs }, null);
        typeof(Auditoria).GetMethod("ConfigurarRepositorio", Todo).Invoke(null, new[] { auditoria });
    }

    public static int Main(string[] args)
    {
        Console.OutputEncoding = new UTF8Encoding(false);
        _cs = args[0]; _login = args[1];
        if (args[2] == "cobrar") { Cobrar(long.Parse(args[3]), args[4]); return 0; }
        if (args[2] == "iniciar") { IniciarCobro(long.Parse(args[3]), args[4]); return 0; }
        if (args[2] == "limpiar") { LimpiarSinTerminar(long.Parse(args[3])); return 0; }
        string carpeta = args[2];
        _respaldos = args[3];
        try { Correr(carpeta); }
        catch (Exception ex) { Comprobar("La prueba terminó", false, ex.GetBaseException().ToString()); }
        return 0;
    }

    private static void Correr(string carpeta)
    {
        LimpiezaSocios limpieza = Limpieza();
        int meses;
        ConfigurarAuditoria();

        using (Sesion("recep", RolOperador.Recepcion))
        {
            Comprobar("Recepción no puede configurar, limpiar ni exportar",
                Error(() => limpieza.ObtenerMeses()) is AutorizacionException && Error(() => limpieza.FijarMeses(3)) is AutorizacionException &&
                Error(() => limpieza.ObtenerPropuestos(out meses)) is AutorizacionException && Error(() => limpieza.Ejecutar(new long[] { 2 }, 12)) is AutorizacionException &&
                Error(() => new_Exportacion().Exportar(carpeta, 2026, 1)) is AutorizacionException);

            // Aunque se salte Core, el servidor comprueba el rol del token.
            OperadorAutenticado actual = SesionOperador.Actual;
            byte[] token = (byte[])typeof(OperadorAutenticado).GetProperty("TokenSesionServidor", Todo).GetValue(actual, null);
            foreach (string proc in new[] { "usp_Configuracion_FijarMesesLimpieza", "usp_Limpieza_Respaldar" })
            {
                Exception ex = Error(() =>
                {
                    using (var c = new SqlConnection(_cs + ";Pooling=False"))
                    {
                        c.Open(); Restringir(c);
                        using (var k = new SqlCommand("dbo." + proc, c) { CommandType = System.Data.CommandType.StoredProcedure })
                        {
                            k.Parameters.AddWithValue("@TokenSesion", token);
                            if (proc.Contains("Meses")) k.Parameters.AddWithValue("@Meses", 3);
                            k.ExecuteNonQuery();
                        }
                    }
                });
                Comprobar("El servidor rechaza " + proc + " con el token de recepción", ex is SqlException, ex == null ? "aceptado" : ex.Message);
            }
        }

        // Se pidieron en una sesión y se ejecutan cuando ya entró otra administradora: no se hacen a su nombre (#120).
        using (Sesion("jefa2", RolOperador.Admin))
        {
            long deJefa2 = SesionOperador.Generacion;
            using (Sesion("jefa", RolOperador.Admin))
            {
                const string estado = "SELECT CONCAT((SELECT COUNT(*) FROM dbo.Miembros), '|', (SELECT COUNT(*) FROM dbo.AuditoriaOperaciones))";
                string antes = Sql<string>(estado);
                int respaldos = Respaldos(), archivos = Directory.GetFiles(carpeta).Length;
                long vencido = Sql<long>("SELECT id FROM dbo.Miembros WHERE nombre = N'Vencido 13 meses'");
                Comprobar("La limpieza, la exportación y el aviso pedidos en otra sesión no se ejecutan en la actual",
                    Error(() => limpieza.Ejecutar(new[] { vencido }, 12, deJefa2)) is AutorizacionException &&
                    Error(() => new_Exportacion().Exportar(carpeta, 2024, 1, deJefa2)) is AutorizacionException &&
                    Error(() => limpieza.ContarPropuestos(deJefa2)) is AutorizacionException && SesionOperador.EstaAutenticado &&
                    Sql<string>(estado) == antes && Respaldos() == respaldos && Directory.GetFiles(carpeta).Length == archivos, antes + " -> " + Sql<string>(estado));
            }
        }

        using (Sesion("jefa", RolOperador.Admin))
        {
            Comprobar("El plazo inicial es de 12 meses", limpieza.ObtenerMeses() == 12);
            ProbarRelevoDeLaMismaCuenta();
            List<SocioParaLimpieza> doce = limpieza.ObtenerPropuestos(out meses);
            Comprobar("Con 12 meses solo entra quien venció hace más de un año", string.Join(",", doce.Select(s => s.Nombre)) == "Vencido 13 meses,Vencido sin nombre en pagos",
                string.Join(",", doce.Select(s => s.Nombre + "=" + s.MesesVencido)));
            Comprobar("Fuera de 3 a 12 se rechaza", Error(() => limpieza.FijarMeses(2)) != null && Error(() => limpieza.FijarMeses(13)) != null && limpieza.ObtenerMeses() == 12);

            limpieza.FijarMeses(3);
            List<SocioParaLimpieza> tres = limpieza.ObtenerPropuestos(out meses);
            string nombres = string.Join(",", tres.Select(s => s.Nombre));
            Comprobar("Con 3 meses se añade quien venció hace 4; no entran activos, recientes, justo en el límite ni sin membresía",
                limpieza.ObtenerMeses() == 3 && meses == 3 && nombres == "Vencido 13 meses,Vencido sin nombre en pagos,Vencido 4 meses,Renueva a tiempo,Excluido", nombres);
            Comprobar("El aviso cuenta solo a quienes se pueden borrar", limpieza.ContarPropuestos() == 4, limpieza.ContarPropuestos().ToString());
            Comprobar("El cambio de plazo queda auditado con su autor", Sql<int>("SELECT COUNT(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'CONFIGURACION_EDITAR' AND operadorUsuario = N'jefa' AND detalle LIKE N'%12 -> 3'") == 1);

            // Sin carpeta de respaldos el producto se niega. LocalDB no tiene ninguna: después se le da una para hacer respaldos reales.
            string original = Sql<int>("SELECT CASE WHEN SERVERPROPERTY('InstanceDefaultBackupPath') IS NULL THEN 1 ELSE 0 END") == 1
                ? "N'" + _respaldos.Replace("'", "''") + "'" : "SERVERPROPERTY('InstanceDefaultBackupPath')";
            FijarCarpeta("NULL");
            Exception sinCarpeta = Error(() => limpieza.Ejecutar(tres.Select(s => s.Id), 3));
            Comprobar("Sin carpeta de respaldos en la instancia no se borra a nadie", sinCarpeta is SqlException && sinCarpeta.Message.Contains("carpeta de respaldos") && tres.All(s => Existe(s.Id)),
                sinCarpeta == null ? "sin error" : sinCarpeta.Message);
            FijarCarpeta(original);

            // Entre revisar y confirmar, un socio renueva en otro puesto. El excluido no se envía.
            long[] elegidos = tres.Where(s => s.Nombre != "Excluido").Select(s => s.Id).ToArray();
            Sql<int>("UPDATE dbo.Miembros SET fechaFin = DATEADD(MONTH, 1, GETDATE()) WHERE nombre = N'Renueva a tiempo'; SELECT 1");
            int pagosAntes = Sql<int>("SELECT COUNT(*) FROM dbo.Pagos");
            decimal totalAntes = Sql<decimal>("SELECT SUM(Monto) FROM dbo.Pagos");
            ResultadoLimpieza r = limpieza.Ejecutar(elegidos, 3);
            Comprobar("Borra solo a los elegidos que siguen vencidos", r.Borrados == 2 && r.Omitidos == 2 &&
                Sql<int>("SELECT COUNT(*) FROM dbo.Miembros WHERE nombre IN (N'Vencido 13 meses', N'Vencido 4 meses')") == 0, "borrados=" + r.Borrados + ", omitidos=" + r.Omitidos);
            Comprobar("Se conservan el que renovó, el excluido y el que dejaría pagos sin titular",
                Sql<int>("SELECT COUNT(*) FROM dbo.Miembros WHERE nombre IN (N'Renueva a tiempo', N'Excluido', N'Vencido sin nombre en pagos', N'Activo', N'Sin membresía')") == 5);
            Comprobar("Los pagos y su total no cambian y conservan el nombre", Sql<int>("SELECT COUNT(*) FROM dbo.Pagos") == pagosAntes && Sql<decimal>("SELECT SUM(Monto) FROM dbo.Pagos") == totalAntes &&
                Sql<int>("SELECT COUNT(*) FROM dbo.Pagos WHERE IdMiembro IS NULL AND NombreSocioHistorico = N'Vencido 13 meses'") == 2);
            Comprobar("La entrada del socio borrado se conserva sin vínculo", Sql<int>("SELECT COUNT(*) FROM dbo.Asistencias WHERE IdMiembro IS NULL AND NombreSocioHistorico = N'Vencido 13 meses'") == 1);
            Comprobar("El respaldo previo es de esta base", r.ArchivoRespaldo.EndsWith(".bak") &&
                Sql<int>("SELECT COUNT(*) FROM msdb.dbo.backupset b JOIN msdb.dbo.backupmediafamily f ON f.media_set_id = b.media_set_id WHERE f.physical_device_name = N'" + r.ArchivoRespaldo + "' AND b.database_name = DB_NAME() AND b.has_backup_checksums = 1") == 1, r.ArchivoRespaldo);
            ComprobarRestauracion(r.ArchivoRespaldo);
            Comprobar("Auditoría: un evento por socio y un resumen", Sql<int>("SELECT COUNT(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'SOCIO_ELIMINAR' AND motivo = N'Limpieza de socios vencidos'") == 2 &&
                Sql<int>("SELECT COUNT(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'SOCIO_LIMPIEZA' AND detalle LIKE N'Elegidos=4; Borrados=2; Cambiados=0; CobroPendiente=0; Respaldo=%.bak'") == 1);

            ProbarCobrosPendientes(limpieza);
            ProbarCambiosDuranteElRespaldo();
            ProbarCambioDeIdaYVuelta();
            ProbarPlazo(limpieza);
            ProbarCobroEnCurso(limpieza);
            ProbarExcepcionSinTexto(limpieza);
            ProbarEliminar();
            ProbarEliminarConCobroSimultaneo();
            ProbarExcepcionSimultanea();
            ProbarLimpiezasSimultaneas(limpieza);
            ProbarReservaPerdida(limpieza);
            ProbarInterbloqueo(false);
            ProbarInterbloqueoEnvuelto(ProbarInterbloqueo(true));

            // Si el respaldo no puede hacerse, no se borra a nadie.
            Sql<int>("EXEC(N'ALTER PROCEDURE dbo.usp_Limpieza_Respaldar @TokenSesion VARBINARY(32), @Archivo NVARCHAR(400) = NULL OUTPUT AS THROW 50121, N''sin espacio'', 1;'); SELECT 1");
            long excluido = Sql<long>("SELECT id FROM dbo.Miembros WHERE nombre = N'Excluido'");
            Exception fallo = Error(() => limpieza.Ejecutar(new[] { excluido }, 3));
            Comprobar("Sin respaldo no se borra a nadie", fallo is SqlException && Sql<int>("SELECT COUNT(*) FROM dbo.Miembros WHERE nombre = N'Excluido'") == 1, fallo == null ? "sin error" : fallo.Message);

            ProbarExportacion(carpeta);
        }
    }

    private static void ComprobarRestauracion(string archivo)
    {
        string copia = Sql<string>("SELECT DB_NAME() + N'_restaurada'");
        string mover = Sql<string>("DECLARE @c NCHAR(1) = NCHAR(39); SELECT STRING_AGG(CONVERT(NVARCHAR(MAX), N', MOVE ' + @c + name + @c + N' TO ' + @c + REPLACE(physical_name, DB_NAME(), DB_NAME() + N'_restaurada') + @c), N'') FROM sys.database_files");
        try
        {
            Sql<int>("RESTORE DATABASE [" + copia + "] FROM DISK = N'" + archivo + "' WITH CHECKSUM" + mover + "; SELECT 1");
            Comprobar("Al restaurar el respaldo vuelven las filas, las huellas y los vínculos borrados",
                Sql<int>("SELECT COUNT(*) FROM [" + copia + "].dbo.Miembros WHERE (nombre = N'Vencido 13 meses' AND huella = N'HUELLA_B' AND telefono = N'5550001111') OR (nombre = N'Vencido 4 meses' AND huella = N'HUELLA_C')") == 2 &&
                Sql<int>("SELECT COUNT(*) FROM [" + copia + "].dbo.Pagos p JOIN [" + copia + "].dbo.Miembros m ON m.id = p.IdMiembro WHERE m.nombre = N'Vencido 13 meses'") == 2);
        }
        finally
        {
            Sql<int>("IF DB_ID(N'" + copia + "') IS NOT NULL DROP DATABASE [" + copia + "]; SELECT 1");
        }
    }

    private static void ProbarCobrosPendientes(LimpiezaSocios limpieza)
    {
        long pendiente = Vencido("Cobro pendiente"), abandonada = Vencido("Cobro abandonado"), anulada = Vencido("Cobro anulado"), pagada = Vencido("Cobro pagado");
        Emitir(pendiente, 0);
        Emitir(abandonada, LimpiezaSocios.DiasCobroPendiente + 1);
        string refAnulada = Emitir(anulada, 0), refPagada = Emitir(pagada, 0);
        Sql<int>("INSERT INTO dbo.ReferenciasCobroAnuladas (ReferenciaOperacion, IdMiembro, Motivo, OperadorId, OperadorUsuario) SELECT N'" + refAnulada + "', " + anulada + ", N'Prueba', id, usuario FROM dbo.Operadores WHERE usuario = N'recep'; " +
            "INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico, NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico, MedioPago, OperadorId, OperadorUsuario) " +
            "SELECT (SELECT MIN(id) FROM dbo.Membresias), " + pagada + ", '20250601', 450, N'" + refPagada + "', N'Cobro pagado', N'Mensual', 450, 1, N'Meses', N'Efectivo', id, usuario FROM dbo.Operadores WHERE usuario = N'recep'; SELECT 1");
        int meses;
        List<SocioParaLimpieza> lista = limpieza.ObtenerPropuestos(out meses);
        Func<long, ImpedimentoLimpieza> impedimento = id => lista.Single(s => s.Id == id).Impedimento;
        Comprobar("La lista marca el cobro pendiente y no el abandonado, el anulado ni el pagado", impedimento(pendiente) == ImpedimentoLimpieza.CobroPendiente &&
            impedimento(abandonada) == ImpedimentoLimpieza.Ninguno && impedimento(anulada) == ImpedimentoLimpieza.Ninguno && impedimento(pagada) == ImpedimentoLimpieza.Ninguno &&
            limpieza.ContarPropuestos() == lista.Count(s => s.Impedimento == ImpedimentoLimpieza.Ninguno), string.Join(",", lista.Select(s => s.Nombre + "=" + s.Impedimento)));
        ResultadoLimpieza r = limpieza.Ejecutar(new[] { pendiente, abandonada, anulada, pagada }, 3);
        Comprobar("No se borra a quien tiene un cobro pendiente, aunque se elija", r.Borrados == 3 && r.ConCobroPendiente == 1 && r.Omitidos == 1 && Existe(pendiente), "borrados=" + r.Borrados + ", pendientes=" + r.ConCobroPendiente);
    }

    private static void ProbarCambiosDuranteElRespaldo()
    {
        long igual = Vencido("Sin cambios"), telefono = Vencido("Cambia teléfono"), huella = Vencido("Cambia huella"), entrada = Vencido("Nueva entrada"), cobro = Vencido("Inicia un cobro");
        // Con el nivel de compatibilidad de una base restaurada de SQL Server 2014.
        int nivel = Sql<int>("SELECT compatibility_level FROM sys.databases WHERE database_id = DB_ID()");
        Sql<int>("DECLARE @s NVARCHAR(200) = N'ALTER DATABASE [' + DB_NAME() + N'] SET COMPATIBILITY_LEVEL = 120'; EXEC(@s); SELECT 1");
        try
        {
            ResultadoLimpieza r = Con<LimpiezaSocios>(3, () =>
            {
                Sql<int>("UPDATE dbo.Miembros SET telefono = N'5559998888' WHERE id = " + telefono + "; UPDATE dbo.Miembros SET huella = N'HUELLA_NUEVA' WHERE id = " + huella +
                    "; INSERT INTO dbo.Asistencias (IdMiembro, Origen, NombreSocioHistorico) VALUES (" + entrada + ", N'HUELLA', N'Nueva entrada'); SELECT 1");
                Emitir(cobro, 0);
            }).Ejecutar(new[] { igual, telefono, huella, entrada, cobro }, 3);
            Comprobar("Lo que cambió después de empezar el respaldo se conserva y se informa; lo demás se borra (compatibilidad 120)",
                r.Borrados == 1 && r.Cambiados == 3 && r.ConCobroPendiente == 1 && r.Omitidos == 4 && !Existe(igual) && Existe(telefono) && Existe(entrada) && Existe(cobro) &&
                Sql<string>("SELECT huella FROM dbo.Miembros WHERE id = " + huella) == "HUELLA_NUEVA", "borrados=" + r.Borrados + ", cambiados=" + r.Cambiados + ", pendientes=" + r.ConCobroPendiente);
        }
        finally
        {
            Sql<int>("DECLARE @s NVARCHAR(200) = N'ALTER DATABASE [' + DB_NAME() + N'] SET COMPATIBILITY_LEVEL = " + nivel + "'; EXEC(@s); SELECT 1");
        }
    }

    // El respaldo solo tiene el valor intermedio B; al borrar, el dato ya volvió a ser A. Con el código real que edita y guarda huellas.
    private static void ProbarCambioDeIdaYVuelta()
    {
        long huella = Vencido("Huella ida y vuelta"), telefono = Vencido("Teléfono ida y vuelta"), pago = Vencido("Pago corregido"), igual = Vencido("Sin cambios con pago");
        Sql<int>("INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, NombreSocioHistorico, NombrePlanHistorico, MedioPago, OperadorId, OperadorUsuario) " +
            "SELECT m.idMembresia, m.id, '20250601', 450, m.nombre, N'Mensual', N'Efectivo', o.id, o.usuario FROM dbo.Miembros m CROSS JOIN dbo.Operadores o WHERE m.id IN (" + pago + ", " + igual + ") AND o.usuario = N'jefa'; SELECT 1");
        var huellas = (HuellaMiembro_conexion)Activator.CreateInstance(typeof(HuellaMiembro_conexion), Todo, null, new object[] { _cs, null }, null);
        Action<string, string> cambiar = (plantilla, numero) =>
        {
            huellas.Guardar(huella, plantilla, huellas.ObtenerMarca(huella), Sql<long>("SELECT Version FROM dbo.VersionHuellas"));
            new Miembro_Conexion(_cs).ActualizarMiembroCampos(new MiembroEdicionSolicitud { IdUsuario = telefono, ActualizarTelefono = true, Telefono = numero });
        };
        ResultadoLimpieza r = Con<LimpiezaSocios>(n =>
        {
            if (n == 2) cambiar("HUELLA_INTERMEDIA", "5557776666");
            if (n != 3) return;
            cambiar("HUELLA_ORIGINAL", "5550002222");
            Sql<int>("UPDATE dbo.Pagos SET Monto = 400 WHERE IdMiembro = " + pago + "; SELECT 1");
        }).Ejecutar(new[] { huella, telefono, pago, igual }, 3);
        Comprobar("Un dato que cambió y volvió a su valor durante el respaldo, o un pago corregido, también conserva al socio",
            Sql<int>("SELECT COUNT(*) FROM dbo.Miembros WHERE id IN (" + huella + ", " + telefono + ") AND huella = N'HUELLA_ORIGINAL' AND telefono = N'5550002222'") == 2 &&
            r.Cambiados == 3 && r.Borrados == 1 && Existe(pago) && !Existe(igual), "borrados=" + r.Borrados + ", cambiados=" + r.Cambiados);
    }

    // Cada operación es de la sesión exacta que la autorizó, aunque quien entre sea la misma cuenta (#132).
    private static void ProbarRelevoDeLaMismaCuenta()
    {
        const string estado = "SELECT CONCAT((SELECT COUNT(*) FROM dbo.Miembros), '|', (SELECT MAX(Valor) FROM dbo.ConfiguracionGimnasio WHERE Clave = N'LimpiezaMesesVencido'), '|', (SELECT COUNT(*) FROM dbo.AuditoriaOperaciones WHERE resultado = N'EXITOSO'))";
        List<string> fallos = ConRelevo("jefa", estado, new Dictionary<string, Action<Action>> { { "plazo", relevar => Con<LimpiezaSocios>(1, relevar).FijarMeses(5) } });
        Comprobar("Si la misma cuenta sale y vuelve a entrar con el cambio de plazo ya autorizado, no se guarda y no se cierra la sesión nueva", fallos.Count == 0, string.Join(" | ", fallos));

        long vencido = Sql<long>("SELECT id FROM dbo.Miembros WHERE nombre = N'Vencido 13 meses'");
        int respaldos = Respaldos();
        List<string> alLimpiar = new List<string>();
        // Al reservar la limpieza, al empezar el respaldo y entre el respaldo y el borrado.
        foreach (int momento in new[] { 1, 2, 3 })
        {
            using (Sesion("jefa", RolOperador.Admin))
            {
                OperadorAutenticado entra = Entrante("jefa", RolOperador.Admin);
                string antes = Sql<string>(estado);
                Exception ex = Error(() => Con<LimpiezaSocios>(momento, () => Relevar(entra)).Ejecutar(new[] { vencido }, 12));
                if (!(ex is AutorizacionException) || Sql<string>(estado) != antes || !ReferenceEquals(SesionOperador.Actual, entra) || Respaldos() != respaldos + (momento == 3 ? 1 : 0))
                {
                    alLimpiar.Add("momento " + momento + ": " + (ex == null ? "sin error" : ex.Message) + ", respaldos=" + (Respaldos() - respaldos));
                }
            }
        }
        Comprobar("Si la misma cuenta sale y vuelve a entrar durante la limpieza, no se borra a nadie, no se respalda después del relevo y no se cierra la sesión nueva", alLimpiar.Count == 0, string.Join(" | ", alLimpiar));
    }

    private static void ProbarPlazo(LimpiezaSocios limpieza)
    {
        long socio = Vencido("Plazo");
        int antes = Respaldos();
        limpieza.FijarMeses(12);
        Exception alConfirmar = Error(() => limpieza.Ejecutar(new[] { socio }, 3));
        Comprobar("Si el plazo cambió desde que se mostró la lista, ni respalda ni borra", alConfirmar is InvalidOperationException && Existe(socio) && Respaldos() == antes, alConfirmar == null ? "sin error" : alConfirmar.Message);

        limpieza.FijarMeses(3);
        Exception alBorrar = Error(() => Con<LimpiezaSocios>(3, () => Sql<int>("UPDATE dbo.ConfiguracionGimnasio SET Valor = N'12' WHERE Clave = N'LimpiezaMesesVencido'; SELECT 1")).Ejecutar(new[] { socio }, 3));
        Comprobar("Si el plazo cambia durante el respaldo, no se borra a nadie", alBorrar is InvalidOperationException && Existe(socio) && Respaldos() == antes + 1, alBorrar == null ? "sin error" : alBorrar.Message);

        limpieza.FijarMeses(3);
        using (var otro = new SqlConnection(_cs))
        {
            otro.Open();
            SqlTransaction tx = null;
            int spid;
            using (var k = new SqlCommand("SELECT @@SPID", otro)) spid = Convert.ToInt32(k.ExecuteScalar());
            // El borrado se detiene a la mitad, con el plazo ya comprobado: otra sesión bloquea al socio después del respaldo.
            Task<ResultadoLimpieza> tarea = Task.Run(() => Con<LimpiezaSocios>(3, () =>
            {
                tx = otro.BeginTransaction();
                using (var k = new SqlCommand("UPDATE dbo.Miembros SET estado = estado WHERE id = " + socio, otro, tx)) k.ExecuteNonQuery();
            }).Ejecutar(new[] { socio }, 3));
            bool detenida = EsperarBloqueadoPor(spid);
            Exception cambio = Error(() => Sql<int>("SET LOCK_TIMEOUT 500; UPDATE dbo.ConfiguracionGimnasio SET Valor = N'12' WHERE Clave = N'LimpiezaMesesVencido'; SELECT 1"));
            tx.Rollback();
            ResultadoLimpieza r = tarea.Result;
            Comprobar("Mientras se borra, nadie puede cambiar el plazo", detenida && cambio is SqlException && ((SqlException)cambio).Number == 1222 && r.Borrados == 1 && limpieza.ObtenerMeses() == 3,
                "detenida=" + detenida + ", cambio=" + (cambio == null ? "aceptado" : cambio.Message));
        }
    }

    private static void ProbarCobroEnCurso(LimpiezaSocios limpieza)
    {
        long socio = Vencido("Cobro en curso");
        using (var caja = new SqlConnection(_cs))
        {
            caja.Open();
            SqlTransaction tx = caja.BeginTransaction();
            int spidPlan;
            // Se retiene el plan con UPDLOCK, que no estorba al resumen previo: el cobro real se detiene a la mitad, con el socio ya bloqueado.
            using (var k = new SqlCommand("SELECT COUNT(*) FROM dbo.Membresias WITH (UPDLOCK, HOLDLOCK); SELECT @@SPID", caja, tx))
            using (SqlDataReader lector = k.ExecuteReader()) { lector.NextResult(); lector.Read(); spidPlan = Convert.ToInt32(lector.GetValue(0)); }
            using (Process cobro = OtroPuesto("cobrar", socio, CobroReferencia.GenerarNueva()))
            {
                Task<string> salida = cobro.StandardOutput.ReadToEndAsync();
                bool cobroDetenido = EsperarBloqueadoPor(spidPlan);
                int spidCobro = cobroDetenido ? Sql<int>("SELECT MIN(session_id) FROM sys.dm_exec_requests WHERE database_id = DB_ID() AND blocking_session_id = " + spidPlan) : -1;
                Task<ResultadoLimpieza> tarea = Task.Run(() => limpieza.Ejecutar(new[] { socio }, 3));
                bool limpiezaDetenida = EsperarBloqueadoPor(spidCobro);
                tx.Rollback();
                ResultadoLimpieza r = tarea.Result;
                cobro.WaitForExit();
                Comprobar("Con un cobro en curso la limpieza espera, y al terminar conserva al socio que acaba de renovar", cobroDetenido && limpiezaDetenida && salida.Result.Contains("COBRADO") &&
                    r.Borrados == 0 && r.Cambiados == 1 && Sql<int>("SELECT COUNT(*) FROM dbo.Miembros m JOIN dbo.Pagos p ON p.IdMiembro = m.id WHERE m.id = " + socio + " AND m.fechaFin > GETDATE()") == 1,
                    "cobro detenido=" + cobroDetenido + ", limpieza detenida=" + limpiezaDetenida + ", cobro=" + salida.Result.Trim() + ", borrados=" + r.Borrados + ", cambiados=" + r.Cambiados);
            }
        }
    }

    private static void ProbarExcepcionSinTexto(LimpiezaSocios limpieza)
    {
        long socio = Vencido("Entró con excepción"), antiguo = Vencido("Excepción antigua");
        object repositorio = Activator.CreateInstance(typeof(Autorizacion).Assembly.GetType("Gym_System.Core.ExcepcionesAcceso_conexion"), Todo, null, new object[] { _cs }, null);
        var servicio = (ServicioExcepcionesAcceso)Activator.CreateInstance(typeof(ServicioExcepcionesAcceso), Todo, null, new[] { repositorio }, null);
        servicio.RegistrarExcepcion(socio, "  ", DecisionAccesoExcepcion.Permitido, "Olvidó renovar");
        // Registrada antes de esta versión, sin nombre.
        Sql<int>("INSERT INTO dbo.ExcepcionesAcceso (miembroId, decision, motivo, operadorId, operadorUsuario) SELECT " + antiguo + ", N'PERMITIDO', N'Prueba antigua', id, usuario FROM dbo.Operadores WHERE usuario = N'jefa'; SELECT 1");
        int meses;
        ImpedimentoLimpieza impedimento = limpieza.ObtenerPropuestos(out meses).Single(s => s.Id == antiguo).Impedimento;
        ResultadoLimpieza r = limpieza.Ejecutar(new[] { socio, antiguo }, 3);
        Comprobar("Una excepción registrada solo con el ID conserva el nombre tras borrar al socio; una antigua sin nombre lo impide", r.Borrados == 1 && !Existe(socio) && Existe(antiguo) &&
            impedimento == ImpedimentoLimpieza.SinNombreGuardado && Sql<int>("SELECT COUNT(*) FROM dbo.ExcepcionesAcceso WHERE miembroId IS NULL AND socioReferencia = N'Entró con excepción'") == 1);
    }

    private static int Bajas(long id) { return Sql<int>("SELECT COUNT(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'SOCIO_ELIMINAR' AND entidadId = " + id); }

    private static ImpedimentoLimpieza? Rechazo(Exception ex) { return ex is SocioNoEliminableException ? ((SocioNoEliminableException)ex).Impedimento : (ImpedimentoLimpieza?)null; }

    // «Eliminar» en la ficha de Miembros (#100): los mismos impedimentos que la limpieza, también para socios vigentes.
    private static void ProbarEliminar()
    {
        Miembro_Conexion miembros = new Miembro_Conexion(_cs);
        long vigente = Vencido("Eliminar con cobro pendiente"), abandonado = Vencido("Eliminar con cobro abandonado"), anulado = Vencido("Eliminar con cobro anulado");
        Sql<int>("UPDATE dbo.Miembros SET estado = N'Activo', fechaFin = DATEADD(MONTH, 1, GETDATE()) WHERE id = " + vigente + "; SELECT 1");
        string referencia = Emitir(vigente, LimpiezaSocios.DiasCobroPendiente - 1), refAnulada = Emitir(anulado, 0);
        Emitir(abandonado, LimpiezaSocios.DiasCobroPendiente + 1);

        Exception ex = Error(() => miembros.EliminarUsuario(vigente));
        Comprobar("Eliminar: con un cobro pendiente no borra ni audita la baja, y explica cómo resolverlo", Rechazo(ex) == ImpedimentoLimpieza.CobroPendiente && Existe(vigente) && Bajas(vigente) == 0 &&
            ex.Message.Contains("sin resolver") && ex.Message.Contains("Anular cobro pendiente") && ex.Message.Contains("espera a que termine") && ex.Message.Contains("no aparecen o siguen deshabilitados") && ex.Message.Contains("30 días"), ex == null ? "sin error" : ex.Message);

        miembros.AnularReferenciaPendiente(vigente, referencia, "Prueba de baja");
        miembros.AnularReferenciaPendiente(anulado, refAnulada, "Prueba de baja");
        Comprobar("Eliminar: anulado o abandonado hace más de 30 días, el cobro ya no lo impide", miembros.EliminarUsuario(vigente) && miembros.EliminarUsuario(anulado) && miembros.EliminarUsuario(abandonado) &&
            !Existe(vigente) && !Existe(anulado) && !Existe(abandonado) && Bajas(vigente) == 1);
        Comprobar("Eliminar: un socio que ya no existe devuelve false sin auditar otra baja", !miembros.EliminarUsuario(vigente) && Bajas(vigente) == 1);

        long conPago = Sql<long>("SELECT id FROM dbo.Miembros WHERE nombre = N'Vencido sin nombre en pagos'"), conExcepcion = Sql<long>("SELECT id FROM dbo.Miembros WHERE nombre = N'Excepción antigua'");
        Exception pago = Error(() => miembros.EliminarUsuario(conPago)), excepcion = Error(() => miembros.EliminarUsuario(conExcepcion));
        Comprobar("Eliminar: pagos o excepciones sin nombre guardado conservan a su titular", Rechazo(pago) == ImpedimentoLimpieza.SinNombreGuardado && Rechazo(excepcion) == ImpedimentoLimpieza.SinNombreGuardado &&
            Sql<int>("SELECT (SELECT COUNT(*) FROM dbo.Pagos WHERE IdMiembro = " + conPago + ") + (SELECT COUNT(*) FROM dbo.ExcepcionesAcceso WHERE miembroId = " + conExcepcion + ")") == 2, pago == null ? "sin error" : pago.Message);
    }

    private static void ProbarEliminarConCobroSimultaneo()
    {
        long socio = Vencido("Eliminar durante un cobro");
        string referencia = CobroReferencia.GenerarNueva();
        Miembro_Conexion miembros = new Miembro_Conexion(_cs);
        using (var caja = new SqlConnection(_cs))
        {
            caja.Open();
            SqlTransaction tx = caja.BeginTransaction();
            int spidCaja;
            // El otro puesto se detiene al iniciar el cobro: ya bloqueó al socio, pero todavía no escribió la referencia.
            using (var k = new SqlCommand("SELECT COUNT(*) FROM dbo.ReferenciasCobroAnuladas WITH (TABLOCKX, HOLDLOCK); SELECT @@SPID", caja, tx))
            using (SqlDataReader lector = k.ExecuteReader()) { lector.NextResult(); lector.Read(); spidCaja = Convert.ToInt32(lector.GetValue(0)); }
            using (Process inicio = OtroPuesto("iniciar", socio, referencia))
            {
                Task<string> salida = inicio.StandardOutput.ReadToEndAsync();
                bool inicioDetenido = EsperarBloqueadoPor(spidCaja);
                int spidInicio = inicioDetenido ? Sql<int>("SELECT MIN(session_id) FROM sys.dm_exec_requests WHERE database_id = DB_ID() AND blocking_session_id = " + spidCaja) : -1;
                Task<Exception> tarea = Task.Run(() => Error(() => miembros.EliminarUsuario(socio)));
                bool bajaDetenida = EsperarBloqueadoPor(spidInicio);
                tx.Rollback();
                Exception ex = tarea.Result;
                inicio.WaitForExit();
                Comprobar("Eliminar: si otro puesto está iniciando un cobro, espera y conserva al socio", inicioDetenido && bajaDetenida && salida.Result.Contains("INICIADO") &&
                    Rechazo(ex) == ImpedimentoLimpieza.CobroPendiente && Existe(socio) && Bajas(socio) == 0,
                    "inicio detenido=" + inicioDetenido + ", baja detenida=" + bajaDetenida + ", inicio=" + salida.Result.Trim() + ", error=" + (ex == null ? "ninguno" : ex.Message));
            }
        }

        using (Process cobro = OtroPuesto("cobrar", socio, referencia))
        {
            string salida = cobro.StandardOutput.ReadToEnd();
            cobro.WaitForExit();
            Comprobar("Eliminar: ese cobro se completa después y, ya pagado, la baja conserva el pago con el nombre", salida.Contains("COBRADO") && miembros.EliminarUsuario(socio) && !Existe(socio) &&
                Sql<int>("SELECT COUNT(*) FROM dbo.Pagos WHERE ReferenciaOperacion = N'" + referencia + "' AND IdMiembro IS NULL AND NombreSocioHistorico = N'Eliminar durante un cobro'") == 1, salida.Trim());
        }
    }

    // Otro puesto con una versión anterior a #97 registra una excepción solo con el ID, sin nombre, mientras se borra al socio.
    // Con lectura normal y con lectura versionada (RCSI), desde «Eliminar» y desde la limpieza.
    private static void ProbarExcepcionSimultanea()
    {
        try
        {
            foreach (bool versionada in new[] { false, true })
            {
                FijarLecturaVersionada(versionada);
                foreach (bool enLimpieza in new[] { false, true })
                {
                    string caso = (enLimpieza ? "Limpieza" : "Eliminar") + (versionada ? " con RCSI" : "") + ": ";
                    ProbarExcepcionYaEscrita(caso, enLimpieza);
                    ProbarExcepcionTrasComprobar(caso, enLimpieza, versionada);
                }
            }
        }
        finally { FijarLecturaVersionada(false); }
        ProbarExcepcionDuranteLaRevision();
    }

    // La limpieza se detiene mientras revisa a los elegidos, antes de borrar: recepción sigue registrando excepciones.
    private static void ProbarExcepcionDuranteLaRevision()
    {
        long borrado = Vencido("Limpieza sin novedad"), conservado = Vencido("Entra durante la limpieza");
        using (var otro = new SqlConnection(_cs))
        {
            otro.Open();
            SqlTransaction tx = null;
            int spid;
            using (var k = new SqlCommand("SELECT @@SPID", otro)) spid = Convert.ToInt32(k.ExecuteScalar());
            Task<ResultadoLimpieza> tarea = Task.Run(() => Con<LimpiezaSocios>(3, () =>
            {
                tx = otro.BeginTransaction();
                using (var k = new SqlCommand("SELECT COUNT(*) FROM dbo.ReferenciasCobroEmitidas WITH (TABLOCKX, HOLDLOCK)", otro, tx)) k.ExecuteScalar();
            }).Ejecutar(new[] { borrado, conservado }, 3));
            bool detenida = EsperarBloqueadoPor(spid);
            string insertar = "SET LOCK_TIMEOUT 500; INSERT INTO dbo.ExcepcionesAcceso (miembroId, socioReferencia, decision, motivo, operadorId, operadorUsuario) " +
                "SELECT m.id, m.nombre, N'PERMITIDO', N'Durante la limpieza', o.id, o.usuario FROM dbo.Miembros m CROSS JOIN dbo.Operadores o WHERE o.usuario = N'recep' AND m.id = ";
            Exception ajena = Error(() => Sql<int>(insertar + "(SELECT MIN(id) FROM dbo.Miembros WHERE nombre = N'Activo'); SELECT 1"));
            Exception propia = Error(() => Sql<int>(insertar + conservado + "; SELECT 1"));
            tx.Rollback();
            ResultadoLimpieza r = tarea.Result;
            Comprobar("Limpieza: mientras revisa no detiene a recepción, y conserva a quien recibe una excepción sin dejar auditada su baja", detenida && ajena == null && propia == null &&
                r.Borrados == 1 && r.Cambiados == 1 && !Existe(borrado) && Existe(conservado) && Bajas(borrado) == 1 && Bajas(conservado) == 0,
                "detenida=" + detenida + ", excepciones=" + ((ajena ?? propia) == null ? "registradas" : (ajena ?? propia).Message) + ", borrados=" + r.Borrados + ", cambiados=" + r.Cambiados);
        }
    }

    private static void FijarLecturaVersionada(bool activa)
    {
        SqlConnection.ClearAllPools();
        Sql<int>("DECLARE @s NVARCHAR(300) = N'ALTER DATABASE [' + DB_NAME() + N'] SET READ_COMMITTED_SNAPSHOT " + (activa ? "ON" : "OFF") + " WITH ROLLBACK IMMEDIATE'; EXEC(@s); SELECT 1");
        if (Sql<bool>("SELECT is_read_committed_snapshot_on FROM sys.databases WHERE database_id = DB_ID()") != activa) throw new InvalidOperationException("No cambió READ_COMMITTED_SNAPSHOT.");
    }

    // «antes» se ejecuta justo antes de la transacción que borra; en la limpieza, después del respaldo.
    private static Task<Exception> Borrar(long socio, bool enLimpieza, Action antes)
    {
        if (!enLimpieza) antes();
        return Task.Run(() => Error(() =>
        {
            if (enLimpieza) Con<LimpiezaSocios>(3, antes).Ejecutar(new[] { socio }, 3);
            else new Miembro_Conexion(_cs).EliminarUsuario(socio);
        }));
    }

    private static string InsertarExcepcion(long socio)
    {
        return "INSERT INTO dbo.ExcepcionesAcceso (miembroId, decision, motivo, operadorId, operadorUsuario) SELECT " + socio + ", N'PERMITIDO', N'Puesto sin actualizar', id, usuario FROM dbo.Operadores WHERE usuario = N'recep'; ";
    }

    private const string SinTitular = "SELECT COUNT(*) FROM dbo.ExcepcionesAcceso WHERE miembroId IS NULL AND socioReferencia IS NULL";

    private static void ProbarExcepcionYaEscrita(string caso, bool enLimpieza)
    {
        long socio = Vencido("Excepción en curso");
        using (var otro = new SqlConnection(_cs))
        {
            otro.Open();
            SqlTransaction tx = null;
            int spid;
            using (var k = new SqlCommand("SELECT @@SPID", otro)) spid = Convert.ToInt32(k.ExecuteScalar());
            Task<Exception> tarea = Borrar(socio, enLimpieza, () =>
            {
                tx = otro.BeginTransaction();
                using (var k = new SqlCommand(InsertarExcepcion(socio), otro, tx)) k.ExecuteNonQuery();
            });
            bool detenido = EsperarBloqueadoPor(spid);
            tx.Commit();
            Exception ex = tarea.Result;
            Comprobar(caso + "si otro puesto está registrando una excepción sin nombre, espera y conserva al socio", detenido && Existe(socio) && Sql<int>(SinTitular) == 0 &&
                (enLimpieza ? ex == null : Rechazo(ex) == ImpedimentoLimpieza.SinNombreGuardado), "detenido=" + detenido + ", error=" + (ex == null ? "ninguno" : ex.Message));
        }
    }

    private static void ProbarExcepcionTrasComprobar(string caso, bool enLimpieza, bool versionada)
    {
        long socio = Vencido("Excepción tardía");
        using (var otro = new SqlConnection(_cs))
        {
            otro.Open();
            SqlTransaction tx = null;
            int spid;
            using (var k = new SqlCommand("SELECT @@SPID", otro)) spid = Convert.ToInt32(k.ExecuteScalar());
            // «Eliminar» se detiene a media comprobación, antes de pedir el DELETE. Con RCSI esa lectura no
            // espera a nadie, y la limpieza vuelve a comprobar en el propio DELETE: ahí un bloqueo compartido del socio detiene solo el DELETE.
            string pausa = !enLimpieza && !versionada ? "SELECT COUNT(*) FROM dbo.ReferenciasCobroEmitidas WITH (TABLOCKX, HOLDLOCK)"
                : "SELECT COUNT(*) FROM dbo.Miembros WITH (REPEATABLEREAD, ROWLOCK) WHERE id = " + socio;
            Task<Exception> tarea = Borrar(socio, enLimpieza, () =>
            {
                tx = otro.BeginTransaction();
                using (var k = new SqlCommand(pausa, otro, tx)) k.ExecuteScalar();
            });
            bool detenido = EsperarBloqueadoPor(spid);
            SqlException espera = Error(() => Sql<int>("SET LOCK_TIMEOUT 500; " + InsertarExcepcion(socio) + "SELECT 1")) as SqlException;
            tx.Rollback();
            Exception ex = tarea.Result;
            SqlException despues = Error(() => Sql<int>(InsertarExcepcion(socio) + "SELECT 1")) as SqlException;
            Comprobar(caso + "una excepción sin nombre no se cuela entre la comprobación y el borrado", detenido && espera != null && espera.Number == 1222 && ex == null && !Existe(socio) &&
                despues != null && despues.Number == 547 && Sql<int>(SinTitular) == 0,
                "detenido=" + detenido + ", excepción=" + (espera == null ? "registrada" : espera.Message) + ", borrado=" + (ex == null ? "sin error" : ex.Message));
        }
    }

    private const string Reservas = "SELECT COUNT(*) FROM sys.dm_tran_locks WHERE resource_type = N'APPLICATION' AND resource_database_id = DB_ID() AND request_status = N'GRANT'";

    private static bool EsperarSinReserva()
    {
        for (int i = 0; i < 300; i++)
        {
            if (Sql<int>(Reservas) == 0) return true;
            Thread.Sleep(100);
        }
        return false;
    }

    // Issue #109: una sola limpieza a la vez en la base, con el login restringido y desde dos procesos.
    private static void ProbarLimpiezasSimultaneas(LimpiezaSocios limpieza)
    {
        long socio = Vencido("Dos limpiezas"), suelto = Vencido("Eliminar con la limpieza reservada");
        using (Process otro = OtroPuesto("limpiar", socio, ""))
        {
            try
            {
                string estado = otro.StandardOutput.ReadLine();
                int respaldos = Respaldos();
                Stopwatch reloj = Stopwatch.StartNew();
                Exception ex = Error(() => limpieza.Ejecutar(new[] { socio }, 3));
                reloj.Stop();
                Comprobar("Con una limpieza en curso, el segundo puesto recibe enseguida un aviso y ni respalda ni borra", estado == "RESERVADA" && ex is InvalidOperationException &&
                    ex.Message.Contains("Otro puesto") && reloj.Elapsed.TotalSeconds < 10 && Respaldos() == respaldos && Existe(socio) && Bajas(socio) == 0,
                    "otro=" + estado + ", ms=" + reloj.ElapsedMilliseconds + ", " + (ex == null ? "sin error" : ex.Message));

                reloj.Restart();
                bool eliminado = new Miembro_Conexion(_cs).EliminarUsuario(suelto);
                Comprobar("«Eliminar» no espera a la reserva de una limpieza en curso en otro puesto", eliminado && !Existe(suelto) && reloj.Elapsed.TotalSeconds < 10 && Sql<int>(Reservas) == 1, "ms=" + reloj.ElapsedMilliseconds);
            }
            finally
            {
                if (!otro.HasExited) otro.Kill();
                otro.WaitForExit();
            }
        }

        bool libre = EsperarSinReserva();
        bool intacto = Existe(socio);
        ResultadoLimpieza r = limpieza.Ejecutar(new[] { socio }, 3);
        Comprobar("Si el programa se cierra a mitad de una limpieza, no borra a nadie y otro puesto puede hacerla", libre && intacto && r.Borrados == 1 && !Existe(socio) && EsperarSinReserva(),
            "libre=" + libre + ", intacto=" + intacto + ", borrados=" + r.Borrados);
    }

    // La reserva se pierde entre el respaldo y el borrado, y otro puesto completa entonces su propia limpieza.
    private static void ProbarReservaPerdida(LimpiezaSocios limpieza)
    {
        foreach (bool corte in new[] { true, false })
        {
            long socio = Vencido("Reserva perdida"), ajeno = Vencido("De la otra limpieza");
            ResultadoLimpieza otra = null;
            Exception ex = Error(() => Con<LimpiezaSocios>(3, () =>
            {
                if (corte) Sql<int>("KILL " + Sql<int>(Reservas.Replace("COUNT(*)", "MIN(request_session_id)")) + "; SELECT 1");
                else using (var k = new SqlCommand("EXEC sys.sp_releaseapplock @Resource = N'SistemaGimnasio.LimpiezaSocios', @LockOwner = 'Session'", _primera)) k.ExecuteNonQuery();
                if (EsperarSinReserva()) otra = limpieza.Ejecutar(new[] { ajeno }, 3);
            }).Ejecutar(new[] { socio, ajeno }, 3));
            Comprobar("Si " + (corte ? "se corta la conexión" : "se pierde la reserva") + " tras el respaldo, esa limpieza no borra a nadie y no estorba a la siguiente",
                (corte ? ex != null : ex is InvalidOperationException && ex.Message.Contains("No se borró a nadie")) && otra != null && otra.Borrados == 1 && Existe(socio) && Bajas(socio) == 0 &&
                Bajas(ajeno) == 1 && EsperarSinReserva() && limpieza.Ejecutar(new[] { socio }, 3).Borrados == 1, ex == null ? "sin error" : ex.Message);
        }
    }

    // Interbloqueo real: el borrado tiene al socio y espera las referencias; la otra operación las tiene y pide al socio.
    private static SqlException ProbarInterbloqueo(bool enLimpieza)
    {
        long socio = Vencido("Interbloqueo");
        using (var otro = new SqlConnection(_cs))
        {
            otro.Open();
            SqlTransaction tx = null;
            int spid;
            using (var k = new SqlCommand("SET DEADLOCK_PRIORITY HIGH; SELECT @@SPID", otro)) spid = Convert.ToInt32(k.ExecuteScalar());
            Task<Exception> tarea = Borrar(socio, enLimpieza, () =>
            {
                tx = otro.BeginTransaction();
                using (var k = new SqlCommand("SELECT COUNT(*) FROM dbo.ReferenciasCobroEmitidas WITH (TABLOCKX, HOLDLOCK)", otro, tx)) k.ExecuteScalar();
            });
            bool detenido = EsperarBloqueadoPor(spid);
            Exception ajena = Error(() => { using (var k = new SqlCommand("UPDATE dbo.Miembros SET estado = estado WHERE id = " + socio, otro, tx)) k.ExecuteNonQuery(); });
            tx.Rollback();
            Exception ex = tarea.Result;
            SqlException causa = ex == null ? null : ex.InnerException as SqlException;
            bool intacto = Existe(socio) && Bajas(socio) == 0 && Sql<int>(Reservas) == 0;
            Exception repetir = Borrar(socio, enLimpieza, () => { }).Result;
            Comprobar((enLimpieza ? "Limpieza" : "Eliminar") + ": si se interbloquea con otra operación, avisa sin borrar ni auditar nada, y al repetir borra", detenido && ajena == null && ex is InvalidOperationException &&
                causa != null && causa.Number == 1205 && ex.Message.Contains("otra operación en curso") && ex.Message.Contains("Inténtalo de nuevo") && intacto && repetir == null && !Existe(socio) && Bajas(socio) == 1,
                "detenido=" + detenido + ", intacto=" + intacto + ", " + (ex == null ? "sin error" : ex.Message));
            return causa;
        }
    }

    // El mismo 1205 real, dentro de otras excepciones.
    private static void ProbarInterbloqueoEnvuelto(SqlException causa)
    {
        Exception envuelta = new ApplicationException("exterior", new InvalidOperationException("intermedia", causa));
        MethodInfo reconocer = typeof(LimpiezaSocios).GetMethod("EsInterbloqueo", Todo);
        Func<Exception, bool> es = e => (bool)reconocer.Invoke(null, new object[] { e });
        long socio = Vencido("Interbloqueo envuelto");
        Exception ex = Error(() => Con<LimpiezaSocios>(2, () => { throw envuelta; }).Ejecutar(new[] { socio }, 3));
        Comprobar("Un interbloqueo envuelto en otras excepciones también se reconoce, y la limpieza da el mismo aviso", causa != null && es(causa) && es(envuelta) &&
            !es(new ApplicationException("otro", new InvalidOperationException("error"))) && ex is InvalidOperationException && ex.Message.Contains("otra operación en curso") &&
            ex.InnerException == envuelta && Existe(socio) && Bajas(socio) == 0 && Sql<int>(Reservas) == 0, ex == null ? "sin error" : ex.Message);

        // El aviso a la interfaz va después del COMMIT: si falla, no puede decir que no se borró a nadie.
        Action previo = NotificadorCambioMiembro.OnMiembroModificado;
        NotificadorCambioMiembro.OnMiembroModificado = () => { throw envuelta; };
        try { ex = Error(() => new Miembro_Conexion(_cs).EliminarUsuario(socio)); }
        finally { NotificadorCambioMiembro.OnMiembroModificado = previo; }
        Comprobar("Eliminar: un fallo posterior al borrado no se presenta como un borrado cancelado", ex == null && !Existe(socio) && Bajas(socio) == 1, ex == null ? "sin error" : ex.Message);
    }

    private static ExportacionTrimestral new_Exportacion() { return Con<ExportacionTrimestral>(0, null); }

    private static void ProbarExportacion(string carpeta)
    {
        ExportacionTrimestral exportacion = new_Exportacion();
        ResultadoExportacion r = exportacion.Exportar(carpeta, 2024, 1);
        string[] pagos = File.ReadAllLines(r.Archivos[0]), resumen = File.ReadAllLines(r.Archivos[1]), visitas = File.ReadAllLines(r.Archivos[2]);
        byte[] bytes = File.ReadAllBytes(r.Archivos[0]);
        string todo = string.Join("\n", pagos.Concat(resumen).Concat(visitas));

        Comprobar("CSV: tres archivos UTF-8 con BOM y nombre del trimestre", r.Archivos.Count == 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && Path.GetFileName(r.Archivos[0]) == "Pagos_por_miembro_2024-T1.csv");
        Comprobar("CSV: incluye el primer y el último instante del trimestre y nada de fuera", r.Pagos == 4 && r.Visitas == 1 && pagos.Length == 5 && visitas.Length == 2, "pagos=" + r.Pagos + ", visitas=" + r.Visitas);
        Comprobar("CSV: el detalle lleva plan, fecha, monto, medio y folio", pagos.Any(l => l.Contains("\"Vencido 13 meses\",\"Mensual\",2024-01-01,450.00,\"Efectivo\",\"COMP-")), pagos.Last());
        Comprobar("CSV: el resumen suma por miembro, también si fue borrado", resumen.Any(l => l == ",\"Vencido 13 meses\",2,900.00,2024-03-31"), string.Join(" / ", resumen));
        Comprobar("CSV: los totales coinciden con la base", resumen.Skip(1).Sum(l => decimal.Parse(l.Split(',')[3], System.Globalization.CultureInfo.InvariantCulture)) ==
            Sql<decimal>("SELECT SUM(Monto) FROM dbo.Pagos WHERE Fecha >= '20240101' AND Fecha < '20240401'"));
        Comprobar("CSV: neutraliza fórmulas y comillas", todo.Contains("\"'=HYPERLINK(\"\"x\"\")\""), visitas.Last());
        Comprobar("CSV: sin teléfono, dirección ni huella", !todo.Contains("5550001111") && !todo.Contains("Calle Privada") && !todo.Contains("HUELLA_"));
        string auditada = UltimosEventos(2);
        Comprobar("CSV: la exportación queda auditada con su autorización y su resultado, unidos por el mismo identificador", Regex.IsMatch(auditada,
            @"^EXPORTAR_CSV_AUTORIZAR EXITOSO jefa Trimestre=2024-T1; Pagos=4; Visitas=1; Exportacion=(\w{32}); Estado=Autorizada, sin publicar todavía\|EXPORTAR_CSV EXITOSO jefa Trimestre=2024-T1; Pagos=4; Visitas=1; Exportacion=\1$") && r.Aviso == null, auditada);

        // Con cualquiera de los tres abierto, los tres anteriores quedan como estaban.
        for (int i = 0; i < 3; i++)
        {
            string[] previos = EscribirPrevios(r.Archivos);
            Exception abierto;
            using (File.Open(r.Archivos[i], FileMode.Open, FileAccess.Read, FileShare.Read)) abierto = Error(() => exportacion.Exportar(carpeta, 2024, 1));
            Comprobar("CSV: con " + Path.GetFileName(r.Archivos[i]) + " abierto se conservan los tres anteriores", abierto is IOException && r.Archivos.Select(File.ReadAllText).SequenceEqual(previos) &&
                Directory.GetFiles(carpeta).Length == 3 && UltimosEventos(1).StartsWith("EXPORTAR_CSV ERROR jefa "), (abierto == null ? "sin error" : abierto.Message) + " / " + UltimosEventos(1));
        }

        string[] antes = EscribirPrevios(r.Archivos);
        ProbarFallosAlPublicar(carpeta, r.Archivos, antes);
        ProbarRespuestasPerdidas(carpeta, r.Archivos);
        ProbarPublicacionSinTransaccion(carpeta, r.Archivos);
        antes = EscribirPrevios(r.Archivos);
        ProbarSesionDeExportacion(carpeta, r.Archivos, antes);
        ProbarDosPuestosExportando(carpeta, r.Archivos, antes);

        exportacion.Exportar(carpeta, 2024, 1);
        Comprobar("CSV: al repetir la exportación se reemplazan los tres", File.ReadAllLines(r.Archivos[0]).SequenceEqual(pagos) && File.ReadAllLines(r.Archivos[1]).SequenceEqual(resumen) &&
            File.ReadAllLines(r.Archivos[2]).SequenceEqual(visitas) && Directory.GetFiles(carpeta).Length == 3);
        Comprobar("CSV: un trimestre vacío genera solo encabezados", exportacion.Exportar(carpeta, 2023, 2).Archivos.All(a => File.ReadAllLines(a).Length == 1));
    }

    private static string[] EscribirPrevios(IEnumerable<string> archivos)
    {
        return archivos.Select((a, i) => { File.WriteAllText(a, "exportación anterior " + i); return "exportación anterior " + i; }).ToArray();
    }

    // Los últimos eventos de exportación, del más antiguo al más reciente: «operación resultado operador detalle», separados por «|».
    private static string UltimosEventos(int cuantos)
    {
        return Sql<string>("SELECT ISNULL(STUFF((SELECT N'|' + operacion + N' ' + resultado + N' ' + operadorUsuario + N' ' + detalle FROM (SELECT TOP (" + cuantos +
            ") * FROM dbo.AuditoriaOperaciones WHERE operacion LIKE N'EXPORTAR[_]CSV%' ORDER BY id DESC) t ORDER BY id FOR XML PATH(N''), TYPE).value(N'.', N'NVARCHAR(MAX)'), 1, 1, N''), N'')");
    }

    private static ExportacionTrimestral ConMover(ExportacionTrimestral exportacion, Action<string, string> mover)
    {
        typeof(ExportacionTrimestral).GetProperty("MoverArchivo", Todo).SetValue(exportacion, mover);
        return exportacion;
    }

    private static void ProbarFallosAlPublicar(string carpeta, List<string> archivos, string[] antes)
    {
        const string cuantos = "SELECT COUNT(*) FROM dbo.AuditoriaOperaciones WHERE operacion LIKE N'EXPORTAR[_]CSV%'";
        Func<bool> comoAntes = () => archivos.Select(File.ReadAllText).SequenceEqual(antes) && Directory.GetFiles(carpeta).Length == 3;
        Func<Exception, string> texto = e => (e == null ? "sin error" : e.GetType().Name + ": " + e.Message) + " / " + UltimosEventos(2);

        // Fallo al colocar el tercero, con los dos primeros ya reemplazados. El segundo caso es una red que completa el movimiento y aun así da error.
        foreach (bool completado in new[] { false, true })
        {
            Exception aMedias = Error(() => ConMover(new_Exportacion(), (de, a) =>
            {
                bool tercero = de.EndsWith(".tmp") && a == archivos[2];
                if (!tercero || completado) File.Move(de, a);
                if (tercero) throw new IOException("sin red");
            }).Exportar(carpeta, 2024, 1));
            Comprobar("CSV: si falla el último archivo" + (completado ? " aunque llegara a moverse" : "") + ", vuelven los tres anteriores y la auditoría lo anota como error",
                aMedias is IOException && !(aMedias is ExportacionIncompletaException) && comoAntes() &&
                Regex.IsMatch(UltimosEventos(2), @"^EXPORTAR_CSV_AUTORIZAR EXITOSO jefa .*\|EXPORTAR_CSV ERROR jefa .*; Estado=No publicada, la carpeta quedó como estaba$"), texto(aMedias));
        }

        // Falla el segundo y otro programa tiene abierto el primero, ya publicado: no se puede deshacer y el usuario sabe qué quedó.
        Exception incompleta = Error(() => ConMover(new_Exportacion(), (de, a) =>
        {
            if (de.EndsWith(".tmp") && a == archivos[1]) throw new IOException("sin red");
            if (de == archivos[0] && a.EndsWith(".tmp")) throw new IOException("en uso");
            File.Move(de, a);
        }).Exportar(carpeta, 2024, 1));
        string[] apartados = Directory.GetFiles(carpeta, "*.anterior");
        Comprobar("CSV: si no se puede deshacer, el aviso dice qué archivo quedó nuevo y dónde está el anterior, y la auditoría no afirma un éxito",
            incompleta is ExportacionIncompletaException && apartados.Length == 1 && File.ReadAllText(apartados[0]) == antes[0] && File.ReadAllText(archivos[0]) != antes[0] &&
            File.ReadAllText(archivos[1]) == antes[1] && File.ReadAllText(archivos[2]) == antes[2] && Directory.GetFiles(carpeta).Length == 4 &&
            incompleta.Message.Contains("«" + Path.GetFileName(archivos[0]) + "» quedó con los datos nuevos y el anterior se llama «" + Path.GetFileName(apartados[0]) + "»") &&
            !incompleta.Message.Contains("«" + Path.GetFileName(archivos[1]) + "»") &&
            Regex.IsMatch(UltimosEventos(1), "^EXPORTAR_CSV ERROR jefa .*; Estado=Incompleta; Revisar=Pagos_por_miembro_2024-T1.csv y sus .anterior$"), texto(incompleta));
        foreach (string apartado in apartados) File.Delete(apartado);
        EscribirPrevios(archivos);

        // La base rechaza la autorización: no se mueve ni un archivo.
        int previos = Sql<int>(cuantos), movidos = 0;
        Sql<int>("ALTER TABLE dbo.AuditoriaOperaciones WITH NOCHECK ADD CONSTRAINT CK_PruebaExportacion CHECK (operacion <> N'EXPORTAR_CSV_AUTORIZAR'); SELECT 1");
        Exception sinAuditoria;
        try { sinAuditoria = Error(() => ConMover(new_Exportacion(), (de, a) => { movidos++; File.Move(de, a); }).Exportar(carpeta, 2024, 1)); }
        finally { Sql<int>("ALTER TABLE dbo.AuditoriaOperaciones DROP CONSTRAINT CK_PruebaExportacion; SELECT 1"); }
        Comprobar("CSV: si no se confirma la autorización, no se toca ningún archivo", sinAuditoria is SqlException && sinAuditoria.Message.Contains("CK_PruebaExportacion") && movidos == 0 && comoAntes() && Sql<int>(cuantos) == previos, texto(sinAuditoria));

        // La tercera conexión anota el resultado. Si falla, el fallo original no se pierde y el aviso lo dice.
        Exception doble = Error(() => ConMover(Con<ExportacionTrimestral>(3, () => { throw new InvalidOperationException("sin SQL"); }), (de, a) =>
        {
            if (de.EndsWith(".tmp")) throw new IOException("sin red");
            File.Move(de, a);
        }).Exportar(carpeta, 2024, 1));
        Comprobar("CSV: si tampoco se puede anotar el fallo, el usuario lo sabe y solo consta la autorización", doble is IOException && doble.Message.Contains("sin red") &&
            doble.Message.Contains("Tampoco se pudo confirmar") && comoAntes() && UltimosEventos(1).StartsWith("EXPORTAR_CSV_AUTORIZAR "), texto(doble));

        ResultadoExportacion sinResultado = Con<ExportacionTrimestral>(3, () => { throw new InvalidOperationException("sin SQL"); }).Exportar(carpeta, 2024, 1);
        Comprobar("CSV: si se publica pero no se puede anotar el resultado, el usuario recibe un aviso y solo consta la autorización", sinResultado.Aviso != null &&
            sinResultado.Archivos.Count == 3 && !archivos.Select(File.ReadAllText).Intersect(antes).Any() && UltimosEventos(1).StartsWith("EXPORTAR_CSV_AUTORIZAR "), sinResultado.Aviso + " / " + UltimosEventos(1));

        // El COMMIT del resultado se completa y después se pierde la conexión: el aviso no puede afirmar que no quedó registrado.
        int aperturas = 0;
        var perdida = (ExportacionTrimestral)Activator.CreateInstance(typeof(ExportacionTrimestral), Todo, null, new object[] { _cs + ";Pooling=False", (Action<SqlConnection>)(c =>
        {
            Restringir(c);
            if (++aperturas == 3) c.StateChange += (o, e) => { if (e.CurrentState == System.Data.ConnectionState.Closed) throw new InvalidOperationException("respuesta perdida"); };
        }) }, null);
        ResultadoExportacion sinRespuesta = perdida.Exportar(carpeta, 2024, 1);
        Comprobar("CSV: si se pierde la respuesta del último COMMIT, el aviso solo dice que no se pudo confirmar", sinRespuesta.Aviso != null && sinRespuesta.Aviso.Contains("no se pudo confirmar") &&
            !sinRespuesta.Aviso.Contains("consta") && UltimosEventos(1).StartsWith("EXPORTAR_CSV EXITOSO jefa "), sinRespuesta.Aviso + " / " + UltimosEventos(1));
    }

    // La carpeta de red completa un movimiento pero se pierde la respuesta.
    private static void ProbarRespuestasPerdidas(string carpeta, List<string> archivos)
    {
        Func<Exception, string> texto = e => (e == null ? "sin error" : e.GetType().Name + ": " + e.Message) + " / " + UltimosEventos(1);

        // Al apartar el primero, y la red sigue cortada: nada se puede deshacer ni comprobar.
        string[] antes = EscribirPrevios(archivos);
        bool cortada = false;
        ExportacionTrimestral exportacion = ConMover(new_Exportacion(), (de, a) =>
        {
            if (!cortada) File.Move(de, a);
            cortada = true;
            throw new IOException("sin red");
        });
        typeof(ExportacionTrimestral).GetProperty("ListarArchivos", Todo).SetValue(exportacion, (Func<string, string[]>)(c =>
        {
            if (cortada) throw new IOException("sin red");
            return Directory.GetFiles(c);
        }));
        Exception corte = Error(() => exportacion.Exportar(carpeta, 2024, 1));
        string[] apartados = Directory.GetFiles(carpeta, "*.anterior");
        Comprobar("CSV: si la red se corta al apartar el primero, no se afirma que la carpeta quedó como estaba y se dice qué revisar", corte is ExportacionIncompletaException &&
            apartados.Length == 1 && File.ReadAllText(apartados[0]) == antes[0] && corte.Message.Contains("No se pudo comprobar") && corte.Message.Contains("«" + Path.GetFileName(apartados[0]) + "»") &&
            archivos.All(a => corte.Message.Contains("«" + Path.GetFileName(a) + "»")) &&
            Regex.IsMatch(UltimosEventos(1), "^EXPORTAR_CSV ERROR jefa .*; Estado=Sin comprobar; Revisar=Pagos_por_miembro_2024-T1.csv, Resumen_por_miembro_2024-T1.csv, Visitas_2024-T1.csv y sus .anterior$"), texto(corte));
        foreach (string apartado in apartados) File.Delete(apartado);

        // Al apartar cada uno, y la red vuelve enseguida. Después, además, en cada movimiento de vuelta.
        foreach (bool tambienAlVolver in new[] { false, true })
        {
            for (int i = 0; i < 3; i++)
            {
                antes = EscribirPrevios(archivos);
                Exception breve = Error(() => ConMover(new_Exportacion(), (de, a) =>
                {
                    File.Move(de, a);
                    bool vuelta = de.EndsWith(".anterior") || a.EndsWith(".tmp");
                    if (tambienAlVolver ? vuelta || (de.EndsWith(".tmp") && a == archivos[i]) : de == archivos[i]) throw new IOException("respuesta perdida");
                }).Exportar(carpeta, 2024, 1));
                Comprobar("CSV: si se pierde la respuesta " + (tambienAlVolver ? "al colocar " + Path.GetFileName(archivos[i]) + " y al deshacer" : "al apartar " + Path.GetFileName(archivos[i])) +
                    ", se comprueba que los tres anteriores están en su sitio", breve is IOException && !(breve is ExportacionIncompletaException) && breve.Message == "respuesta perdida" &&
                    archivos.Select(File.ReadAllText).SequenceEqual(antes) && Directory.GetFiles(carpeta).Length == 3 && UltimosEventos(1).EndsWith("Estado=No publicada, la carpeta quedó como estaba"), texto(breve));
            }
        }

        // Sin archivos previos, el nuevo que se colocó sin respuesta también se retira.
        foreach (string archivo in archivos) File.Delete(archivo);
        Exception primera = Error(() => ConMover(new_Exportacion(), (de, a) => { File.Move(de, a); if (a == archivos[1]) throw new IOException("respuesta perdida"); }).Exportar(carpeta, 2024, 1));
        Comprobar("CSV: si falla la primera exportación del trimestre, no queda ningún archivo", primera is IOException && !(primera is ExportacionIncompletaException) && Directory.GetFiles(carpeta).Length == 0, texto(primera));
    }

    // Antes de mover el primer archivo la autorización ya se lee desde otra conexión y la sesión puede revocarse sin esperar; la publicación autorizada termina.
    private static void ProbarPublicacionSinTransaccion(string carpeta, List<string> archivos)
    {
        string[] antes = EscribirPrevios(archivos);
        string alEmpezar = null;
        int transacciones = -1;
        bool intactos = false;
        Exception revocar = null;
        ResultadoExportacion r;
        using (Sesion("jefa3", RolOperador.Admin)) r = ConMover(new_Exportacion(), (de, a) =>
        {
            if (alEmpezar == null)
            {
                intactos = archivos.Select(File.ReadAllText).SequenceEqual(antes);
                transacciones = Sql<int>("SELECT COUNT(*) FROM sys.dm_tran_session_transactions t JOIN sys.dm_exec_sessions s ON s.session_id = t.session_id WHERE s.database_id = DB_ID() AND s.session_id <> @@SPID");
                revocar = Error(() => Sql<int>("SET LOCK_TIMEOUT 2000; UPDATE s SET CerradaUtc = SYSUTCDATETIME() FROM dbo.SesionesOperador s JOIN dbo.Operadores o ON o.id = s.OperadorId WHERE o.usuario = N'jefa3'; " +
                    "UPDATE dbo.Operadores SET nombreCompleto = nombreCompleto WHERE usuario = N'jefa3'; SELECT 1"));
                alEmpezar = Error(() => Sql<int>("SET LOCK_TIMEOUT 2000; SELECT COUNT(*) FROM dbo.AuditoriaOperaciones")) == null ? UltimosEventos(1) : "bloqueada";
            }
            File.Move(de, a);
        }).Exportar(carpeta, 2024, 1);
        Comprobar("CSV: la autorización está confirmada antes de mover el primer archivo y no queda ninguna transacción abierta", intactos && transacciones == 0 &&
            alEmpezar != null && alEmpezar.StartsWith("EXPORTAR_CSV_AUTORIZAR EXITOSO jefa3 "), "transacciones=" + transacciones + ", " + alEmpezar);
        Comprobar("CSV: revocar la sesión durante la publicación no espera, y la exportación ya autorizada termina a nombre de quien la inició", revocar == null && r.Aviso == null &&
            !archivos.Select(File.ReadAllText).Intersect(antes).Any() && UltimosEventos(1).StartsWith("EXPORTAR_CSV EXITOSO jefa3 "), (revocar == null ? "" : revocar.Message + " / ") + UltimosEventos(1));
    }

    // La sesión termina mientras se leen los datos (primera conexión): ni archivos nuevos ni auditoría a nombre de nadie más.
    private static void ProbarSesionDeExportacion(string carpeta, List<string> archivos, string[] antes)
    {
        const string auditadas = "SELECT COUNT(*) FROM dbo.AuditoriaOperaciones WHERE operacion LIKE N'EXPORTAR[_]CSV%'";
        int previas = Sql<int>(auditadas);
        var casos = new Dictionary<string, Action>
        {
            { "se cierra", () => SesionOperador.Cerrar() },
            { "cambia a otro administrador", () => Sesion("jefa2", RolOperador.Admin) },
            { "se revoca desde otro puesto", () => Sql<int>("UPDATE s SET CerradaUtc = SYSUTCDATETIME() FROM dbo.SesionesOperador s JOIN dbo.Operadores o ON o.id = s.OperadorId WHERE o.usuario = N'jefa3'; SELECT 1") }
        };
        foreach (KeyValuePair<string, Action> caso in casos)
        {
            Exception ex;
            using (Sesion("jefa3", RolOperador.Admin)) ex = Error(() => Con<ExportacionTrimestral>(1, caso.Value).Exportar(carpeta, 2024, 1));
            Comprobar("CSV: si la sesión " + caso.Key + " durante la lectura, no se publica nada", ex is AutorizacionException && Sql<int>(auditadas) == previas &&
                archivos.Select(File.ReadAllText).SequenceEqual(antes) && Directory.GetFiles(carpeta).Length == 3, ex == null ? "sin error" : ex.Message);
        }

        // Otro puesto la revoca con los temporales ya escritos (la segunda conexión es la que valida y confirma la autorización).
        int escritos = 0;
        Exception tarde;
        using (Sesion("jefa3", RolOperador.Admin)) tarde = Error(() => Con<ExportacionTrimestral>(2, () =>
        {
            escritos = Directory.GetFiles(carpeta, "*.tmp").Length;
            casos["se revoca desde otro puesto"]();
        }).Exportar(carpeta, 2024, 1));
        Comprobar("CSV: si la sesión se revoca con los temporales ya escritos, no se publica nada", escritos == 3 && tarde is AutorizacionException && Sql<int>(auditadas) == previas &&
            archivos.Select(File.ReadAllText).SequenceEqual(antes) && Directory.GetFiles(carpeta).Length == 3, "temporales=" + escritos + ", " + (tarde == null ? "sin error" : tarde.Message));
    }

    private static void ProbarDosPuestosExportando(string carpeta, List<string> archivos, string[] antes)
    {
        Exception segundo = null;
        bool intactos = false;
        Con<ExportacionTrimestral>(1, () =>
        {
            segundo = Error(() => new_Exportacion().Exportar(carpeta, 2024, 1));
            intactos = archivos.Select(File.ReadAllText).SequenceEqual(antes);
        }).Exportar(carpeta, 2024, 1);
        Comprobar("CSV: un segundo puesto no puede exportar a la vez en la misma carpeta, y el primero termina", segundo is InvalidOperationException && segundo.Message.Contains("Otro puesto") && intactos &&
            !archivos.Select(File.ReadAllText).SequenceEqual(antes) && Directory.GetFiles(carpeta).Length == 3, segundo == null ? "sin error" : segundo.Message);
    }
}
'@

$dbName = "SistemaGimnasio_TestConfig_" + [guid]::NewGuid().ToString("N").Substring(0, 8)
$login = "gymtest_" + $dbName.Substring($dbName.Length - 8)
$tempDir = Join-Path ([IO.Path]::GetTempPath()) $dbName
$masterCs = "Data Source=$SqlServerInstance;Initial Catalog=master;Integrated Security=True;Connect Timeout=30"
$testCs = "Data Source=$SqlServerInstance;Initial Catalog=$dbName;Integrated Security=True;Connect Timeout=30"
$respaldos = Join-Path $tempDir "respaldos"
try {
    New-Item -ItemType Directory -Path (Join-Path $tempDir "csv"), $respaldos -Force | Out-Null
    Copy-Item -LiteralPath $coreDll -Destination $tempDir
    $fuente = Join-Path $tempDir "Prueba.cs"; $exe = Join-Path $tempDir "Prueba.exe"
    [IO.File]::WriteAllText($fuente, $codigo, (New-Object System.Text.UTF8Encoding($true)))
    $salida = & $cscExe /nologo /target:exe "/out:$exe" /r:System.dll /r:System.Core.dll /r:System.Data.dll "/r:$(Join-Path $tempDir 'Gym_System.Core.dll')" $fuente 2>&1
    if (-not (Test-Path -LiteralPath $exe)) { throw "No compiló la prueba: $($salida -join '; ')" }

    # Base que llega hasta la 012 real: el esquema histórico v1 y las migraciones 001 a 012 en orden, con sus privilegios.
    Invoke-LotesSql $masterCs "CREATE DATABASE [$dbName];"
    $ddl = Get-Content -LiteralPath (Join-Path $RepoRoot "scripts\fixtures\SistemaGimnasio_v1_inicial.sql") -Raw -Encoding UTF8
    $ddl = [regex]::Replace($ddl, '(?im)^\s*USE\s+master\s*;.*$', '')
    $ddl = [regex]::Replace($ddl, "(?is)IF\s+DB_ID\('SistemaGimnasio'\).*?END\s*;?", '')
    $ddl = [regex]::Replace($ddl, '(?im)^\s*USE\s+\[?SistemaGimnasio\]?\s*;.*$', '')
    Invoke-LotesSql $testCs $ddl
    $anteriores013 = @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot "database\migrations") -Filter "*.sql" | Where-Object { $_.Name -lt "013" } | Sort-Object Name)
    foreach ($archivo in $anteriores013) { Invoke-LotesSql $testCs (Get-Content -LiteralPath $archivo.FullName -Raw -Encoding UTF8) }

    Invoke-LotesSql $testCs "IF DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime') IS NULL CREATE ROLE rl_GymAppRuntime; CREATE LOGIN [$login] WITH PASSWORD = N'$([guid]::NewGuid().ToString())aA1!', CHECK_POLICY = OFF; CREATE USER [$login] FOR LOGIN [$login]; ALTER ROLE rl_GymAppRuntime ADD MEMBER [$login];"
    $sqlPriv = $privilegios -replace '\$\(AppSqlUser\)', $login
    $sqlPriv = [regex]::Replace($sqlPriv, '(?im)^\s*:.*$', '')
    $sqlPriv = [regex]::Replace($sqlPriv, '(?im)^\s*USE\s+\[?SistemaGimnasio\]?\s*;?\s*$', '')
    Invoke-LotesSql $testCs $sqlPriv

    Invoke-LotesSql $testCs @"
INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal, claveIteraciones, claveAlgoritmo, activo, requiereCambioClave) VALUES
 (N'jefa', N'Jefa de Prueba', N'admin', N'HASH_jefa', N'SAL', 600000, N'PBKDF2-SHA256', 1, 0),
 (N'jefa2', N'Jefa Dos', N'admin', N'HASH_jefa2', N'SAL', 600000, N'PBKDF2-SHA256', 1, 0),
 (N'jefa3', N'Jefa Tres', N'admin', N'HASH_jefa3', N'SAL', 600000, N'PBKDF2-SHA256', 1, 0),
 (N'recep', N'Recepción de Prueba', N'recepcion', N'HASH_recep', N'SAL', 600000, N'PBKDF2-SHA256', 1, 0);
INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES (N'Mensual', 1, 450, N'Meses');
DECLARE @h DATETIME = CONVERT(DATE, GETDATE()), @p BIGINT = SCOPE_IDENTITY(), @op BIGINT = (SELECT id FROM dbo.Operadores WHERE usuario = N'jefa');
INSERT INTO dbo.Miembros (nombre, telefono, direccion, edad, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia, huella) VALUES
 (N'Activo', N'5550001111', N'Calle Privada 1', 30, N'Activo', @h, @h, DATEADD(DAY, 10, @h), @p, N'HUELLA_A'),
 (N'Vencido 13 meses', N'5550001111', N'Calle Privada 1', 30, N'Inactivo', @h, DATEADD(MONTH, -14, @h), DATEADD(MONTH, -13, @h), @p, N'HUELLA_B'),
 (N'Vencido sin nombre en pagos', NULL, NULL, NULL, N'Inactivo', @h, DATEADD(MONTH, -14, @h), DATEADD(DAY, 1, DATEADD(MONTH, -13, @h)), @p, NULL),
 (N'Vencido 4 meses', NULL, NULL, NULL, N'Inactivo', @h, DATEADD(MONTH, -5, @h), DATEADD(DAY, -2, DATEADD(MONTH, -4, @h)), @p, N'HUELLA_C'),
 (N'Renueva a tiempo', NULL, NULL, NULL, N'Inactivo', @h, DATEADD(MONTH, -5, @h), DATEADD(DAY, -1, DATEADD(MONTH, -4, @h)), @p, NULL),
 (N'Excluido', NULL, NULL, NULL, N'Inactivo', @h, DATEADD(MONTH, -5, @h), DATEADD(MONTH, -4, @h), @p, NULL),
 (N'Justo en el límite', NULL, NULL, NULL, N'Inactivo', @h, DATEADD(MONTH, -4, @h), DATEADD(MONTH, -3, @h), @p, NULL),
 (N'Vencido ayer', NULL, NULL, NULL, N'Inactivo', @h, DATEADD(MONTH, -1, @h), DATEADD(DAY, -1, @h), @p, NULL),
 (N'Sin membresía', NULL, NULL, NULL, N'Sin Membresía', DATEADD(YEAR, -2, @h), NULL, NULL, NULL, NULL);
INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, NombreSocioHistorico, NombrePlanHistorico, MedioPago, OperadorId, OperadorUsuario)
SELECT @p, m.id, f.Fecha, 450, CASE WHEN m.nombre LIKE N'%sin nombre%' THEN NULL ELSE m.nombre END, N'Mensual', N'Efectivo', @op, N'jefa'
FROM dbo.Miembros m JOIN (VALUES
 (N'Vencido 13 meses', CONVERT(DATETIME, '20240101')), (N'Vencido 13 meses', '20240331 23:59:59.997'), (N'Activo', '20231231 23:59:59.997'),
 (N'Activo', '20240215'), (N'Activo', '20240401'), (N'Vencido sin nombre en pagos', '20240301')) f(Nombre, Fecha) ON f.Nombre = m.nombre;
INSERT INTO dbo.Visitas (nombre, fecha, precio) VALUES (N'=HYPERLINK("x")', '20240210', 60), (N'Fuera', '20240401', 60);
INSERT INTO dbo.Asistencias (IdMiembro, Origen, NombreSocioHistorico) SELECT id, N'HUELLA', nombre FROM dbo.Miembros WHERE nombre = N'Vencido 13 meses';
"@

    # Actualización a la 013, dos veces: añade sus objetos y permisos sin tocar los datos.
    $contarObjetos = "SELECT (SELECT COUNT(*) FROM sys.indexes WHERE name IN (N'IX_Pagos_Fecha', N'IX_Visitas_Fecha')) + (SELECT COUNT(*) FROM sys.procedures p WHERE p.name IN (N'usp_Configuracion_FijarMesesLimpieza', N'usp_Limpieza_Respaldar') AND EXISTS (SELECT 1 FROM sys.database_permissions d WHERE d.major_id = p.object_id AND d.permission_name = N'EXECUTE' AND d.state = 'G' AND d.grantee_principal_id = DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime')));"
    $resumenDatos = "SELECT CONCAT((SELECT CHECKSUM_AGG(CHECKSUM(*)) FROM dbo.Miembros), '|', (SELECT CHECKSUM_AGG(CHECKSUM(*)) FROM dbo.Pagos), '|', (SELECT CHECKSUM_AGG(CHECKSUM(*)) FROM dbo.Visitas), '|', (SELECT CHECKSUM_AGG(CHECKSUM(*)) FROM dbo.Asistencias), '|', (SELECT COUNT(*) FROM dbo.Pagos));"
    $objetosAntes = [int](Get-Escalar $testCs $contarObjetos); $datosAntes = Get-Escalar $testCs $resumenDatos
    Invoke-LotesSql $testCs $mig
    Invoke-LotesSql $testCs $mig
    $objetos = [int](Get-Escalar $testCs $contarObjetos); $datosDespues = Get-Escalar $testCs $resumenDatos
    Assert-Check "Una base en la 012 real se actualiza a la 013 (dos veces) sin cambiar datos" (($anteriores013.Count -eq 12) -and ($objetosAntes -eq 0) -and ($objetos -eq 4) -and ($datosAntes -eq $datosDespues)) "objetos: $objetosAntes -> $objetos; datos: $datosAntes -> $datosDespues"
    Invoke-LotesSql $testCs $sqlPriv

    $psi = New-Object System.Diagnostics.ProcessStartInfo($exe, "`"$testCs`" `"$login`" `"$(Join-Path $tempDir 'csv')`" `"$respaldos`"")
    $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $proc = [System.Diagnostics.Process]::Start($psi)
    $lineas = $proc.StandardOutput.ReadToEnd() -split "`r?`n"; $proc.WaitForExit()
    foreach ($linea in $lineas) {
        $partes = $linea -split "`t", 3
        if ($partes.Count -eq 3) { Assert-Check $partes[1] ($partes[0] -eq "PASS") $partes[2] }
    }
    Assert-Check "Se ejecutaron todas las comprobaciones" ($passedChecks + $failedChecks -ge 94) "$($passedChecks + $failedChecks)"
} catch {
    Assert-Check "Prueba de configuración" $false $_.Exception.Message
} finally {
    [System.Data.SqlClient.SqlConnection]::ClearAllPools()
    # Borra solo los respaldos de esta base de prueba (la cuenta del servicio es la dueña de los archivos; en LocalDB van en la carpeta temporal).
    try {
        Invoke-LotesSql $masterCs "DECLARE @b NVARCHAR(400); DECLARE c CURSOR LOCAL FOR SELECT f.physical_device_name FROM msdb.dbo.backupset b JOIN msdb.dbo.backupmediafamily f ON f.media_set_id = b.media_set_id WHERE b.database_name = N'$dbName'; OPEN c; FETCH NEXT FROM c INTO @b; WHILE @@FETCH_STATUS = 0 BEGIN EXEC master.sys.xp_delete_files @b; FETCH NEXT FROM c INTO @b; END;"
    } catch { Write-Host "[WARN] Respaldos de prueba sin borrar: $($_.Exception.Message)" -ForegroundColor Yellow }
    try {
        Invoke-LotesSql $masterCs "IF DB_ID(N'${dbName}_restaurada') IS NOT NULL DROP DATABASE [${dbName}_restaurada]; IF DB_ID(N'$dbName') IS NOT NULL BEGIN ALTER DATABASE [$dbName] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$dbName]; END; IF SUSER_ID(N'$login') IS NOT NULL DROP LOGIN [$login]; EXEC msdb.dbo.sp_delete_database_backuphistory N'$dbName';"
    } catch { Write-Host "[WARN] Limpieza de la base temporal: $($_.Exception.Message)" -ForegroundColor Yellow }
    Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "Configuración: $passedChecks pasaron, $failedChecks fallaron." -ForegroundColor Cyan
if ($failedChecks -gt 0) { exit 1 }
exit 0
