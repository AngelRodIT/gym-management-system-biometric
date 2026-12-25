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

    private static IDisposable Sesion(string usuario, string rol)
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
        MethodInfo usar = typeof(SesionOperador).GetMethod("UsarContextoTemporal", Todo);
        object[] a2 = usar.GetParameters().Select(p => p.ParameterType == typeof(OperadorAutenticado) ? ctor.Invoke(args) : p.HasDefaultValue ? p.DefaultValue : null).ToArray();
        return (IDisposable)usar.Invoke(null, a2);
    }

    private static LimpiezaSocios Limpieza()
    {
        // Sin pool: una conexión suplantada no puede volver a él.
        return (LimpiezaSocios)Activator.CreateInstance(typeof(LimpiezaSocios), Todo, null,
            new object[] { _cs + ";Pooling=False", (Action<SqlConnection>)Restringir }, null);
    }

    public static int Main(string[] args)
    {
        Console.OutputEncoding = new UTF8Encoding(false);
        _cs = args[0]; _login = args[1];
        string carpeta = args[2];
        try { Correr(carpeta); }
        catch (Exception ex) { Comprobar("La prueba terminó", false, ex.GetBaseException().ToString()); }
        return 0;
    }

    private static void Correr(string carpeta)
    {
        LimpiezaSocios limpieza = Limpieza();
        object auditoria = Activator.CreateInstance(typeof(Autorizacion).Assembly.GetType("Gym_System.Core.Auditoria_conexion"), Todo, null, new object[] { _cs }, null);
        typeof(Auditoria).GetMethod("ConfigurarRepositorio", Todo).Invoke(null, new[] { auditoria });

        using (Sesion("recep", RolOperador.Recepcion))
        {
            Comprobar("Recepción no puede configurar, limpiar ni exportar",
                Error(() => limpieza.ObtenerMeses()) is AutorizacionException && Error(() => limpieza.FijarMeses(3)) is AutorizacionException &&
                Error(() => limpieza.ObtenerPropuestos()) is AutorizacionException && Error(() => limpieza.Ejecutar(new long[] { 2 })) is AutorizacionException &&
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

        using (Sesion("jefa", RolOperador.Admin))
        {
            Comprobar("El plazo inicial es de 12 meses", limpieza.ObtenerMeses() == 12);
            List<SocioParaLimpieza> doce = limpieza.ObtenerPropuestos();
            Comprobar("Con 12 meses solo entra quien venció hace más de un año", string.Join(",", doce.Select(s => s.Nombre)) == "Vencido 13 meses,Vencido sin nombre en pagos",
                string.Join(",", doce.Select(s => s.Nombre + "=" + s.MesesVencido)));
            Comprobar("Fuera de 3 a 12 se rechaza", Error(() => limpieza.FijarMeses(2)) != null && Error(() => limpieza.FijarMeses(13)) != null && limpieza.ObtenerMeses() == 12);

            limpieza.FijarMeses(3);
            List<SocioParaLimpieza> tres = limpieza.ObtenerPropuestos();
            string nombres = string.Join(",", tres.Select(s => s.Nombre));
            Comprobar("Con 3 meses se añade quien venció hace 4; no entran activos, recientes, justo en el límite ni sin membresía",
                limpieza.ObtenerMeses() == 3 && nombres == "Vencido 13 meses,Vencido sin nombre en pagos,Vencido 4 meses,Renueva a tiempo,Excluido", nombres);
            Comprobar("El aviso cuenta solo a quienes se pueden borrar", limpieza.ContarPropuestos() == 4, limpieza.ContarPropuestos().ToString());
            Comprobar("El cambio de plazo queda auditado con su autor", Sql<int>("SELECT COUNT(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'CONFIGURACION_EDITAR' AND operadorUsuario = N'jefa' AND detalle LIKE N'%12 -> 3'") == 1);

            // Entre revisar y confirmar, un socio renueva en otro puesto. El excluido no se envía.
            long[] elegidos = tres.Where(s => s.Nombre != "Excluido").Select(s => s.Id).ToArray();
            Sql<int>("UPDATE dbo.Miembros SET fechaFin = DATEADD(MONTH, 1, GETDATE()) WHERE nombre = N'Renueva a tiempo'; SELECT 1");
            int pagosAntes = Sql<int>("SELECT COUNT(*) FROM dbo.Pagos");
            decimal totalAntes = Sql<decimal>("SELECT SUM(Monto) FROM dbo.Pagos");
            ResultadoLimpieza r = limpieza.Ejecutar(elegidos);
            Comprobar("Borra solo a los elegidos que siguen vencidos", r.Borrados == 2 && r.Omitidos == 2 &&
                Sql<int>("SELECT COUNT(*) FROM dbo.Miembros WHERE nombre IN (N'Vencido 13 meses', N'Vencido 4 meses')") == 0, "borrados=" + r.Borrados + ", omitidos=" + r.Omitidos);
            Comprobar("Se conservan el que renovó, el excluido y el que dejaría pagos sin titular",
                Sql<int>("SELECT COUNT(*) FROM dbo.Miembros WHERE nombre IN (N'Renueva a tiempo', N'Excluido', N'Vencido sin nombre en pagos', N'Activo', N'Sin membresía')") == 5);
            Comprobar("Los pagos y su total no cambian y conservan el nombre", Sql<int>("SELECT COUNT(*) FROM dbo.Pagos") == pagosAntes && Sql<decimal>("SELECT SUM(Monto) FROM dbo.Pagos") == totalAntes &&
                Sql<int>("SELECT COUNT(*) FROM dbo.Pagos WHERE IdMiembro IS NULL AND NombreSocioHistorico = N'Vencido 13 meses'") == 2);
            Comprobar("La entrada del socio borrado se conserva sin vínculo", Sql<int>("SELECT COUNT(*) FROM dbo.Asistencias WHERE IdMiembro IS NULL AND NombreSocioHistorico = N'Vencido 13 meses'") == 1);
            Comprobar("El respaldo previo es de esta base y contiene a los borrados", r.ArchivoRespaldo.EndsWith(".bak") &&
                Sql<int>("SELECT COUNT(*) FROM msdb.dbo.backupset b JOIN msdb.dbo.backupmediafamily f ON f.media_set_id = b.media_set_id WHERE f.physical_device_name = N'" + r.ArchivoRespaldo + "' AND b.database_name = DB_NAME() AND b.has_backup_checksums = 1") == 1, r.ArchivoRespaldo);
            Console.WriteLine("RESPALDO\t" + r.ArchivoRespaldo);
            Comprobar("Auditoría: un evento por socio y un resumen", Sql<int>("SELECT COUNT(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'SOCIO_ELIMINAR' AND motivo = N'Limpieza de socios vencidos'") == 2 &&
                Sql<int>("SELECT COUNT(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'SOCIO_LIMPIEZA' AND detalle LIKE N'Elegidos=4; Borrados=2;%'") == 1);

            // Si el respaldo no puede hacerse, no se borra a nadie.
            Sql<int>("EXEC(N'ALTER PROCEDURE dbo.usp_Limpieza_Respaldar @TokenSesion VARBINARY(32), @Archivo NVARCHAR(400) = NULL OUTPUT AS THROW 50121, N''sin espacio'', 1;'); SELECT 1");
            long excluido = Sql<long>("SELECT id FROM dbo.Miembros WHERE nombre = N'Excluido'");
            Exception fallo = Error(() => limpieza.Ejecutar(new[] { excluido }));
            Comprobar("Sin respaldo no se borra a nadie", fallo is SqlException && Sql<int>("SELECT COUNT(*) FROM dbo.Miembros WHERE nombre = N'Excluido'") == 1, fallo == null ? "sin error" : fallo.Message);

            ProbarExportacion(carpeta);
        }
    }

    private static ExportacionTrimestral new_Exportacion()
    {
        return (ExportacionTrimestral)Activator.CreateInstance(typeof(ExportacionTrimestral), Todo, null, new object[] { _cs }, null);
    }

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
        Comprobar("CSV: la exportación queda auditada", Sql<int>("SELECT COUNT(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'EXPORTAR_CSV' AND detalle = N'Trimestre=2024-T1; Pagos=4; Visitas=1'") == 1);

        using (File.Open(r.Archivos[1], FileMode.Open, FileAccess.Read, FileShare.Read))
        {
            Comprobar("CSV: un archivo abierto da error y no deja temporales", Error(() => exportacion.Exportar(carpeta, 2024, 1)) is IOException && Directory.GetFiles(carpeta, "*.tmp").Length == 0);
        }
        Comprobar("CSV: un trimestre vacío genera solo encabezados", exportacion.Exportar(carpeta, 2023, 2).Archivos.All(a => File.ReadAllLines(a).Length == 1));
    }
}
'@

$dbName = "SistemaGimnasio_TestConfig_" + [guid]::NewGuid().ToString("N").Substring(0, 8)
$login = "gymtest_" + $dbName.Substring($dbName.Length - 8)
$tempDir = Join-Path ([IO.Path]::GetTempPath()) $dbName
$masterCs = "Data Source=$SqlServerInstance;Initial Catalog=master;Integrated Security=True;Connect Timeout=30"
$testCs = "Data Source=$SqlServerInstance;Initial Catalog=$dbName;Integrated Security=True;Connect Timeout=30"
$respaldo = $null
try {
    New-Item -ItemType Directory -Path (Join-Path $tempDir "csv") -Force | Out-Null
    Copy-Item -LiteralPath $coreDll -Destination $tempDir
    $fuente = Join-Path $tempDir "Prueba.cs"; $exe = Join-Path $tempDir "Prueba.exe"
    [IO.File]::WriteAllText($fuente, $codigo, (New-Object System.Text.UTF8Encoding($true)))
    $salida = & $cscExe /nologo /target:exe "/out:$exe" /r:System.dll /r:System.Core.dll /r:System.Data.dll "/r:$(Join-Path $tempDir 'Gym_System.Core.dll')" $fuente 2>&1
    if (-not (Test-Path -LiteralPath $exe)) { throw "No compiló la prueba: $($salida -join '; ')" }

    Invoke-LotesSql $masterCs "CREATE DATABASE [$dbName];"
    $ddl = [regex]::Replace($esquema, '(?im)^\s*USE\s+master\s*;.*$', '')
    $ddl = [regex]::Replace($ddl, "(?is)IF\s+DB_ID\('SistemaGimnasio'\).*?END\s*;?", '')
    $ddl = [regex]::Replace($ddl, '(?im)^\s*USE\s+\[?SistemaGimnasio\]?\s*;.*$', '')
    Invoke-LotesSql $testCs $ddl

    # Como una base anterior a la 013: se retira lo que añade y se aplica dos veces.
    Invoke-LotesSql $testCs "DROP INDEX IX_Pagos_Fecha ON dbo.Pagos; DROP INDEX IX_Visitas_Fecha ON dbo.Visitas; DROP PROCEDURE dbo.usp_Configuracion_FijarMesesLimpieza; DROP PROCEDURE dbo.usp_Limpieza_Respaldar;"
    Invoke-LotesSql $testCs "CREATE ROLE rl_GymAppRuntime; CREATE LOGIN [$login] WITH PASSWORD = N'$([guid]::NewGuid().ToString())aA1!', CHECK_POLICY = OFF; CREATE USER [$login] FOR LOGIN [$login]; ALTER ROLE rl_GymAppRuntime ADD MEMBER [$login];"
    Invoke-LotesSql $testCs $mig
    Invoke-LotesSql $testCs $mig
    $objetos = Get-Escalar $testCs "SELECT (SELECT COUNT(*) FROM sys.indexes WHERE name IN (N'IX_Pagos_Fecha', N'IX_Visitas_Fecha')) + (SELECT COUNT(*) FROM sys.procedures WHERE name IN (N'usp_Configuracion_FijarMesesLimpieza', N'usp_Limpieza_Respaldar'));"
    Assert-Check "La migración 013 se aplica dos veces y crea índices y procedimientos" ([int]$objetos -eq 4) "$objetos de 4"

    $sqlPriv = $privilegios -replace '\$\(AppSqlUser\)', $login
    $sqlPriv = [regex]::Replace($sqlPriv, '(?im)^\s*:.*$', '')
    $sqlPriv = [regex]::Replace($sqlPriv, '(?im)^\s*USE\s+\[?SistemaGimnasio\]?\s*;?\s*$', '')
    Invoke-LotesSql $testCs $sqlPriv

    Invoke-LotesSql $testCs @"
INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal, claveIteraciones, claveAlgoritmo, activo, requiereCambioClave) VALUES
 (N'jefa', N'Jefa de Prueba', N'admin', N'HASH_jefa', N'SAL', 600000, N'PBKDF2-SHA256', 1, 0),
 (N'recep', N'Recepción de Prueba', N'recepcion', N'HASH_recep', N'SAL', 600000, N'PBKDF2-SHA256', 1, 0);
INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES (N'Mensual', 1, 450, N'Meses');
DECLARE @h DATETIME = CONVERT(DATE, GETDATE()), @p BIGINT = SCOPE_IDENTITY(), @op BIGINT = (SELECT id FROM dbo.Operadores WHERE usuario = N'jefa');
INSERT INTO dbo.Miembros (nombre, telefono, direccion, edad, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia, huella) VALUES
 (N'Activo', N'5550001111', N'Calle Privada 1', 30, N'Activo', @h, @h, DATEADD(DAY, 10, @h), @p, N'HUELLA_A'),
 (N'Vencido 13 meses', N'5550001111', N'Calle Privada 1', 30, N'Inactivo', @h, DATEADD(MONTH, -14, @h), DATEADD(MONTH, -13, @h), @p, N'HUELLA_B'),
 (N'Vencido sin nombre en pagos', NULL, NULL, NULL, N'Inactivo', @h, DATEADD(MONTH, -14, @h), DATEADD(DAY, 1, DATEADD(MONTH, -13, @h)), @p, NULL),
 (N'Vencido 4 meses', NULL, NULL, NULL, N'Inactivo', @h, DATEADD(MONTH, -5, @h), DATEADD(DAY, -2, DATEADD(MONTH, -4, @h)), @p, NULL),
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

    $psi = New-Object System.Diagnostics.ProcessStartInfo($exe, "`"$testCs`" `"$login`" `"$(Join-Path $tempDir 'csv')`"")
    $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $proc = [System.Diagnostics.Process]::Start($psi)
    $lineas = $proc.StandardOutput.ReadToEnd() -split "`r?`n"; $proc.WaitForExit()
    foreach ($linea in $lineas) {
        $partes = $linea -split "`t", 3
        if ($partes[0] -eq "RESPALDO") { $respaldo = $partes[1] }
        elseif ($partes.Count -eq 3) { Assert-Check $partes[1] ($partes[0] -eq "PASS") $partes[2] }
    }
    Assert-Check "Se ejecutaron todas las comprobaciones" ($passedChecks + $failedChecks -ge 31) "$($passedChecks + $failedChecks)"
} catch {
    Assert-Check "Prueba de configuración" $false $_.Exception.Message
} finally {
    [System.Data.SqlClient.SqlConnection]::ClearAllPools()
    # Borra solo el respaldo de esta base de prueba (la cuenta del servicio es la dueña del archivo).
    if ($respaldo -and ($respaldo -like "*$dbName*")) {
        try { Invoke-LotesSql $masterCs "EXEC master.sys.xp_delete_files N'$respaldo';" } catch { Write-Host "[WARN] Respaldo de prueba sin borrar: $respaldo" -ForegroundColor Yellow }
    }
    try {
        Invoke-LotesSql $masterCs "IF DB_ID(N'$dbName') IS NOT NULL BEGIN ALTER DATABASE [$dbName] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$dbName]; END; IF SUSER_ID(N'$login') IS NOT NULL DROP LOGIN [$login]; EXEC msdb.dbo.sp_delete_database_backuphistory N'$dbName';"
    } catch { Write-Host "[WARN] Limpieza de la base temporal: $($_.Exception.Message)" -ForegroundColor Yellow }
    Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "Configuración: $passedChecks pasaron, $failedChecks fallaron." -ForegroundColor Cyan
if ($failedChecks -gt 0) { exit 1 }
exit 0
