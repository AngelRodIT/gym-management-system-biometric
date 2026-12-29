[CmdletBinding()]
param(
    [string]$RepoRoot,
    [string]$SqlServerInstance = "",
    [switch]$RequireSql
)

# Aviso de migraciones pendientes al iniciar sesión (#92). La parte estática no necesita compilar ni SQL Server. La parte SQL
# aplica las migraciones de una en una sobre bases aisladas y, tras cada una, exige que la aplicación avise exactamente de las
# que siguen faltando, como administrador y con un login limitado a rl_GymAppRuntime. Usa Gym_System.Core.dll de Release.
# También prueba scripts/Reparar-ProcedimientosSesion.sql y el índice de la 015 con dos revocaciones de sesiones a la vez (#108).
# Ejecuta el bloque publicado en Docs/TROUBLESHOOTING.md, 1.4, con sqlcmd.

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

Write-Host "=== Aviso de migraciones pendientes (#92) ===" -ForegroundColor Cyan

$carpetaMigraciones = Join-Path $RepoRoot "database\migrations"
$fuente = Get-Content -LiteralPath (Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\ComprobacionMigraciones.cs") -Raw -Encoding UTF8
$principal = Get-Content -LiteralPath (Join-Path $RepoRoot "Sistema_Gimnasio\MainWindow.xaml.cs") -Raw -Encoding UTF8

$archivos = @(Get-ChildItem -LiteralPath $carpetaMigraciones -Filter "*.sql" -File | ForEach-Object { $_.Name } | Sort-Object)
$catalogo = @([regex]::Matches($fuente, 'new Migracion\("([^"]+)"') | ForEach-Object { $_.Groups[1].Value })
$sinIncluir = @($archivos | Where-Object { $catalogo -cnotcontains $_ })
$sobrantes = @($catalogo | Where-Object { $archivos -cnotcontains $_ })
Assert-Check "Toda migración de database/migrations está en la comprobación de la aplicación" ($archivos.Count -gt 0 -and $sinIncluir.Count -eq 0) `
    $(if ($sinIncluir.Count -gt 0) { "Añade a Catalogo, en ComprobacionMigraciones.cs: " + ($sinIncluir -join ", ") } else { "$($archivos.Count) migraciones" })
Assert-Check "La comprobación no nombra migraciones inexistentes y conserva el orden" ($sobrantes.Count -eq 0 -and ($catalogo -join "|") -ceq ($archivos -join "|")) ($sobrantes -join ", ")
$operadores = Get-Content -LiteralPath (Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Seguridad\Operadores_conexion.cs") -Raw -Encoding UTF8
$llamados = @([regex]::Matches($operadores, '"dbo\.(usp_\w+)"') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
$noVigilados = @($llamados | Where-Object { $fuente -cnotmatch ('Procedimiento\("' + $_ + '"\)') })
Assert-Check "Se comprueban todos los procedimientos del inicio de sesión y de usuarios" ($llamados.Count -gt 0 -and $noVigilados.Count -eq 0) `
    $(if ($noVigilados.Count -gt 0) { "Sin comprobar: " + ($noVigilados -join ", ") } else { "$($llamados.Count) procedimientos" })
Assert-Check "El aviso se consulta en segundo plano al iniciar sesión" (
    ($principal -match 'ActualizarAvisoMigraciones\(\);') -and ($principal -match 'Task\.Run\(\(\) => new ComprobacionMigraciones\(\)\.Comprobar\(\)\)'))

# El guion de reparación lleva una copia de estos procedimientos: debe ser la de la última migración que los crea (#108).
$reparacion = Get-Content -LiteralPath (Join-Path $RepoRoot "scripts\Reparar-ProcedimientosSesion.sql") -Raw -Encoding UTF8
$sha256 = [System.Security.Cryptography.SHA256]::Create()
foreach ($proc in @("usp_SesionOperador_ValidarEnTransaccion", "usp_SesionOperador_Abrir", "usp_Asistencia_RegistrarContingencia")) {
    $patron = "(?s)CREATE OR ALTER PROCEDURE dbo\.$proc\b.*?\nEND(?='(?!'))"
    $creadas = @(foreach ($archivo in $archivos) {
        $texto = (Get-Content -LiteralPath (Join-Path $carpetaMigraciones $archivo) -Raw -Encoding UTF8).Replace("`r", "")
        foreach ($m in [regex]::Matches($texto, $patron)) { [pscustomobject]@{ Archivo = $archivo; Texto = $m.Value } }
    })
    $copias = [regex]::Matches($reparacion.Replace("`r", ""), $patron)
    Assert-Check "La reparación instala la definición vigente de $proc" ($creadas.Count -ge 2 -and $copias.Count -eq 1 -and $copias[0].Value -ceq $creadas[-1].Texto) `
        "Debe ser copia literal de la que crea $($creadas[-1].Archivo)"
    # Texto que guarda SQL Server de la penúltima: la única que la reparación puede sustituir.
    $guardado = $creadas[-2].Texto.Replace("''", "'").Replace("CREATE OR ALTER PROCEDURE", "CREATE   PROCEDURE")
    $huella = "0x" + [BitConverter]::ToString($sha256.ComputeHash([System.Text.Encoding]::Unicode.GetBytes($guardado))).Replace("-", "")
    Assert-Check "La reparación solo sustituye la versión anterior exacta de $proc" ($reparacion.Contains("N'$proc', $huella,")) "La de $($creadas[-2].Archivo): $huella"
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
    private static string _servidor, _raiz, _sufijo, _powershell;

    private static void Comprobar(string nombre, bool ok, string detalle = "")
    {
        Console.WriteLine((ok ? "PASS" : "FAIL") + "\t" + nombre + "\t" + detalle.Replace("\r", " ").Replace("\n", " "));
    }

    private static string Cadena(string bd) { return _servidor + ";Pooling=False;Initial Catalog=" + bd; }

    private static string Leer(params string[] partes) { return File.ReadAllText(Path.Combine(new[] { _raiz }.Concat(partes).ToArray()), Encoding.UTF8); }

    private static void Lotes(string bd, string sql)
    {
        using (var c = new SqlConnection(Cadena(bd)))
        {
            c.Open();
            foreach (string lote in Regex.Split(sql, @"(?im)^\s*GO\s*$").Where(l => l.Trim().Length > 0))
                using (var k = new SqlCommand(lote, c) { CommandTimeout = 120 }) k.ExecuteNonQuery();
        }
    }

    private static ResultadoMigraciones Resultado(string bd, string login = null)
    {
        Action<SqlConnection> alAbrir = c =>
        {
            if (login != null) using (var k = new SqlCommand("EXECUTE AS LOGIN = N'" + login + "';", c)) k.ExecuteNonQuery();
        };
        return ((ComprobacionMigraciones)Activator.CreateInstance(typeof(ComprobacionMigraciones), Todo, null, new object[] { Cadena(bd), alAbrir }, null)).Comprobar();
    }

    private static string NoComprobables(ResultadoMigraciones r)
    {
        return string.Join(",", (IEnumerable<string>)typeof(ResultadoMigraciones).GetProperty("NoComprobables", Todo).GetValue(r, null));
    }

    private static string Resumen(ResultadoMigraciones r)
    {
        return "faltan=[" + string.Join(",", r.Faltan) + "] sin acceso=[" + string.Join(",", r.SinAcceso) + "] incompletas=[" + string.Join(",", r.Incompletas) + "] no comprobables=[" + NoComprobables(r) + "]";
    }

    private static bool Exacto(ResultadoMigraciones r, IEnumerable<string> faltan)
    {
        return r.Faltan.SequenceEqual(faltan) && r.SinAcceso.Count == 0 && r.Incompletas.Count == 0 && NoComprobables(r) == "";
    }

    // Con el rol, la 015 no se puede comprobar: tiene denegada dbo.SesionesOperador (desde la 006) y no ve sus índices. No se avisa.
    private static bool ExactoRol(ResultadoMigraciones r, params string[] faltan)
    {
        return r.Faltan.SequenceEqual(faltan.Where(f => f != "015")) && r.SinAcceso.Count == 0 && r.Incompletas.Count == 0 && NoComprobables(r) == "015";
    }

    // Migraciones que el diagnóstico del instalador da por ausentes, con su propia consulta.
    private static Dictionary<string, bool> Diagnostico(string bd, string login = null)
    {
        string consulta = Regex.Match(Leer("scripts", "GymPackage.Common.psm1"), "CommandText = @\"\\r?\\n(SELECT DB_NAME\\(\\).*?)\\r?\\n\"@", RegexOptions.Singleline).Groups[1].Value;
        var estados = new Dictionary<string, bool>();
        using (var c = new SqlConnection(Cadena(bd)))
        {
            c.Open();
            if (login != null) using (var k = new SqlCommand("EXECUTE AS LOGIN = N'" + login + "';", c)) k.ExecuteNonQuery();
            using (var k = new SqlCommand(consulta, c))
            using (SqlDataReader lector = k.ExecuteReader())
            {
                lector.Read();
                for (int i = 0; i < lector.FieldCount; i++)
                    if (lector.GetName(i).StartsWith("migracion", StringComparison.Ordinal)) estados[lector.GetName(i).Substring(9)] = Convert.ToInt32(lector.GetValue(i)) == 1;
                    else if (lector.GetName(i) == "triggerHuellas" || lector.GetName(i) == "sesionesVisible") estados[lector.GetName(i)] = Convert.ToInt32(lector.GetValue(i)) == 1;
            }
        }
        return estados;
    }

    // El diagnóstico solo mira el trigger de la 011 si existe su tabla, y no da por aplicada la 014 sin sus restricciones activas.
    private static bool MismoCriterio(Dictionary<string, bool> diagnostico, ResultadoMigraciones r, out string distintas)
    {
        distintas = string.Join(",", diagnostico.Where(d => d.Key != "sesionesVisible" && (d.Key == "triggerHuellas"
            ? diagnostico["011"] && d.Value == r.Incompletas.Contains("011")
            : d.Value == (r.Faltan.Contains(d.Key) || (d.Key == "014" && r.Incompletas.Contains("014"))))).Select(d => d.Key));
        return diagnostico.Count >= 10 && diagnostico.ContainsKey("triggerHuellas") && distintas == "";
    }

    private static void ComprobarTrigger(string bd, string app, string caso)
    {
        ResultadoMigraciones admin = Resultado(bd), rol = Resultado(bd, app);
        string distintas;
        bool paridad = MismoCriterio(Diagnostico(bd), admin, out distintas);
        Comprobar("Trigger de la 011 " + caso + ": se avisa de las huellas retiradas, como el diagnóstico", paridad &&
            new[] { admin, rol }.All(r => r.Faltan.Count == 0 && r.SinAcceso.Count == 0 && string.Join(",", r.Incompletas) == "011" && r.Titulo.Contains("011") && r.Detalle.Contains("huella retirada")),
            "administrador: " + Resumen(admin) + "; rol: " + Resumen(rol) + "; distintas=[" + distintas + "]");
    }

    private static void ComprobarRestriccionPeriodos(string bd, string app, string caso)
    {
        ResultadoMigraciones admin = Resultado(bd), rol = Resultado(bd, app);
        Dictionary<string, bool> diagnostico = Diagnostico(bd);
        string distintas;
        bool paridad = MismoCriterio(diagnostico, admin, out distintas);
        Comprobar(caso + ": el aviso la da por incompleta y el diagnóstico no la da por aplicada", paridad && !diagnostico["014"] &&
            new[] { admin, rol }.All(r => r.Faltan.Count == 0 && r.SinAcceso.Count == 0 && string.Join(",", r.Incompletas) == "014" && r.Titulo.Contains("014") &&
                r.Detalle.Contains("014 (incompleta)") && r.Solucion.Contains("las migraciones 014 a ") && !r.RequiereReparacion),
            "administrador: " + Resumen(admin) + "; rol: " + Resumen(rol) + "; distintas=[" + distintas + "]");
    }

    private static void SembrarDatos(string bd)
    {
        string emitida = Guid.NewGuid().ToString("N"), anulada = Guid.NewGuid().ToString("N");
        Lotes(bd, @"
INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal, claveIteraciones, claveAlgoritmo) VALUES (N'jefa', N'Jefa de Prueba', N'admin', N'HASH', N'SAL', 600000, N'PBKDF2-SHA256');
DECLARE @op BIGINT = SCOPE_IDENTITY();
INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES (N'Mensual', 1, 450, N'Meses');
DECLARE @plan BIGINT = SCOPE_IDENTITY();
INSERT INTO dbo.Miembros (nombre, telefono, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia, huella) VALUES (N'Socia de Prueba', N'5550001111', N'Activo', '20250101', '20250101', '20250201', @plan, N'HUELLA_FICTICIA');
DECLARE @socio BIGINT = SCOPE_IDENTITY();
INSERT INTO dbo.ReferenciasCobroEmitidas (ReferenciaOperacion, IdMiembro, OperadorId, OperadorUsuario) VALUES (N'" + emitida + @"', @socio, @op, N'jefa'), (N'" + anulada + @"', @socio, @op, N'jefa');
INSERT INTO dbo.ReferenciasCobroAnuladas (ReferenciaOperacion, IdMiembro, Motivo, OperadorId, OperadorUsuario) VALUES (N'" + anulada + @"', @socio, N'Prueba', @op, N'jefa');
INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico, NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico, MedioPago, OperadorId, OperadorUsuario, VigenciaInicioHistorico, VigenciaFinHistorico, AplicaVigencia)
 VALUES (@plan, @socio, '20250101', 450, N'" + emitida + @"', N'Socia de Prueba', N'Mensual', 450, 1, N'Meses', N'Efectivo', @op, N'jefa', '20250101', '20250201', 1);
INSERT INTO dbo.Visitas (nombre, fecha, precio) VALUES (N'Visitante', '20250102', 60);
INSERT INTO dbo.Asistencias (IdMiembro, Origen, NombreSocioHistorico) VALUES (@socio, N'HUELLA', N'Socia de Prueba');
INSERT INTO dbo.AuditoriaOperaciones (operadorId, operadorUsuario, operadorRol, categoria, operacion, resultado, trimestre) VALUES (@op, N'jefa', N'admin', N'SOCIOS', N'SOCIO_ALTA', N'EXITOSO', '2025-Q1');");
    }

    private static SortedDictionary<string, string> Pares(string bd, string sql)
    {
        var pares = new SortedDictionary<string, string>(StringComparer.Ordinal);
        using (var c = new SqlConnection(Cadena(bd)))
        {
            c.Open();
            using (var k = new SqlCommand(sql, c))
            using (SqlDataReader lector = k.ExecuteReader())
                while (lector.Read()) pares[lector.GetString(0)] = lector.GetString(1);
        }
        return pares;
    }

    // Incluye los triggers de base de datos, que no están en sys.objects, y si están deshabilitados.
    private static SortedDictionary<string, string> Definiciones(string bd)
    {
        return Pares(bd, "SELECT CONVERT(NVARCHAR(200), COALESCE(o.name, t.name)), CONVERT(NVARCHAR(MAX), CONCAT(t.is_disabled, N'|', m.definition)) " +
            "FROM sys.sql_modules m LEFT JOIN sys.objects o ON o.object_id = m.object_id LEFT JOIN sys.triggers t ON t.object_id = m.object_id;");
    }

    // Contenido completo de cada tabla, con las filas ordenadas.
    private static SortedDictionary<string, string> Filas(string bd)
    {
        var tablas = new SortedDictionary<string, string>(StringComparer.Ordinal);
        foreach (string tabla in Pares(bd, "SELECT CONVERT(NVARCHAR(200), name), N'' FROM sys.tables;").Keys)
        {
            var filas = new List<string>();
            using (var c = new SqlConnection(Cadena(bd)))
            {
                c.Open();
                using (var k = new SqlCommand("SELECT * FROM dbo.[" + tabla + "];", c))
                using (SqlDataReader lector = k.ExecuteReader())
                    while (lector.Read())
                        filas.Add(string.Join("|", Enumerable.Range(0, lector.FieldCount).Select(i => lector.GetName(i) + "=" +
                            (lector.IsDBNull(i) ? "NULL" : lector.GetValue(i) is byte[] ? BitConverter.ToString((byte[])lector.GetValue(i))
                                : lector.GetValue(i) is DateTime ? ((DateTime)lector.GetValue(i)).Ticks.ToString() : Convert.ToString(lector.GetValue(i))))));
            }
            filas.Sort(StringComparer.Ordinal);
            tablas[tabla] = string.Join("\n", filas);
        }
        return tablas;
    }

    private static string Diferencias(IDictionary<string, string> a, IDictionary<string, string> b)
    {
        return string.Join(",", a.Keys.Union(b.Keys).Where(k => !a.ContainsKey(k) || !b.ContainsKey(k) || a[k] != b[k]).OrderBy(k => k, StringComparer.Ordinal));
    }

    private static SqlException Error(Action accion)
    {
        try { accion(); return null; } catch (SqlException ex) { return ex; }
    }

    private static string Mensajes(string bd, string sql)
    {
        var mensajes = new List<string>();
        using (var c = new SqlConnection(Cadena(bd)))
        {
            c.InfoMessage += (s, e) => mensajes.Add(e.Message);
            c.Open();
            foreach (string lote in Regex.Split(sql, @"(?im)^\s*GO\s*$").Where(l => l.Trim().Length > 0))
                using (var k = new SqlCommand(lote, c)) k.ExecuteNonQuery();
        }
        return string.Join(" ", mensajes);
    }

    // Ejecuta el bloque publicado en la guía en un PowerShell nuevo, cambiando solo los cuatro valores que edita quien lo usa.
    // Devuelve el código y la salida sin espacios: PowerShell parte las líneas de los errores según el ancho de la consola.
    private static KeyValuePair<int, string> Guia(string bd, int desde, int hasta, string carpeta, string path = null)
    {
        string[] bloques = Regex.Matches(Leer("Docs", "TROUBLESHOOTING.md").Replace("\r", ""), @"(?ms)^ *```powershell\n(.*?)^ *```").Cast<Match>().Select(m => m.Groups[1].Value).Where(b => b.Contains("$vuelta")).ToArray();
        if (bloques.Length != 1) throw new Exception("La guía debe tener un único bloque de migraciones; hay " + bloques.Length);
        string bloque = bloques[0];
        foreach (KeyValuePair<string, string> valor in new Dictionary<string, string>
        {
            { "desde", desde.ToString() }, { "hasta", hasta.ToString() }, { "base", "'" + bd + "'" }, { "servidor", "'" + new SqlConnectionStringBuilder(_servidor).DataSource + "'" }
        })
        {
            var asignacion = new Regex(@"(?m)^( *\$" + valor.Key + @" = )(\d+|'[^'\n]*')$");
            if (asignacion.Matches(bloque).Count != 1) throw new Exception("La guía no asigna una sola vez $" + valor.Key);
            bloque = asignacion.Replace(bloque, m => m.Groups[1].Value + valor.Value);
        }

        string archivo = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "guia.ps1");
        File.WriteAllText(archivo, bloque, new UTF8Encoding(true));
        var inicio = new ProcessStartInfo(_powershell, "-NoProfile -ExecutionPolicy Bypass -File \"" + archivo + "\"") { WorkingDirectory = carpeta, UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true };
        inicio.EnvironmentVariables["SQLCMDLOGINTIMEOUT"] = "60";
        if (path != null) inicio.EnvironmentVariables["PATH"] = path;
        var salida = new StringBuilder();
        using (var proceso = new Process { StartInfo = inicio })
        {
            DataReceivedEventHandler anotar = (s, e) => { lock (salida) salida.AppendLine(e.Data); };
            proceso.OutputDataReceived += anotar;
            proceso.ErrorDataReceived += anotar;
            proceso.Start();
            proceso.BeginOutputReadLine();
            proceso.BeginErrorReadLine();
            proceso.WaitForExit();
            return new KeyValuePair<int, string>(proceso.ExitCode, Regex.Replace(salida.ToString(), @"\x1b\[[0-9;]*m|[\s|]+", ""));
        }
    }

    private static string Texto(SqlException ex) { return ex == null ? "sin error" : ex.Number + " " + ex.Message; }

    private static SortedDictionary<string, string> Permisos(string bd)
    {
        return Pares(bd, "SELECT CONVERT(NVARCHAR(400), CONCAT(USER_NAME(p.grantee_principal_id), N'|', o.name, N'|', p.permission_name COLLATE DATABASE_DEFAULT, N'|', p.minor_id)), CONVERT(NVARCHAR(60), p.state_desc) " +
            "FROM sys.database_permissions p JOIN sys.objects o ON o.object_id = p.major_id WHERE p.class = 1;");
    }

    // La migración 008 falla antes de confirmar, como si se cortara: todo lo suyo se revierte.
    private static SqlException Interrumpir008(string bd, string mig008)
    {
        const string confirmar = "    COMMIT TRANSACTION;\n\n    PRINT N'OK";
        string cortada = mig008.Replace("\r", "").Replace(confirmar, "    THROW 59999, N'Interrupción de prueba', 1;\n" + confirmar);
        return Error(() => Lotes(bd, cortada));
    }

    // Token de prueba de cada operador; solo su SHA-256 está en la base.
    private static string Token(int operador) { return "0x" + operador.ToString("X2") + new string('0', 62); }

    private static string Revocacion(string tipo, int sesion, int cuenta)
    {
        const string clave = "N'HASH', N'SAL', 600000, N'PBKDF2-SHA256', ";
        switch (tipo)
        {
            case "cambiar la clave propia": return "EXEC dbo.usp_Operador_CambiarClavePropia " + Token(sesion) + ", N'HASH', " + clave + "@ok OUTPUT;";
            case "restablecer claves": return "EXEC dbo.usp_Operador_RestablecerClave " + Token(sesion) + ", " + cuenta + ", " + clave + "1, @ok OUTPUT;";
            default: return "EXEC dbo.usp_Operador_ActualizarPerfil " + Token(sesion) + ", " + cuenta + ", N'Recepción', N'recepcion', 0, @ok OUTPUT;";
        }
    }

    // Dos administradores revocan sesiones de cuentas distintas a la vez. Los dos validan antes la suya, como hace cada
    // procedimiento, y las conservan bloqueadas: el resultado no depende del azar. Devuelve los errores y si la primera esperó.
    private static string RevocarALaVez(string bd, string tipo)
    {
        const string validar = "DECLARE @s BIGINT, @o BIGINT, @u NVARCHAR(50), @r NVARCHAR(20), @h NVARCHAR(256); EXEC dbo.usp_SesionOperador_ValidarEnTransaccion {0}, 1, 0, 50097, N'sin sesión', @s OUTPUT, @o OUTPUT, @u OUTPUT, @r OUTPUT, @h OUTPUT;";
        using (var a = new SqlConnection(Cadena(bd)))
        using (var b = new SqlConnection(Cadena(bd)))
        {
            Action<SqlConnection, string> ejecutar = (c, sql) => { using (var k = new SqlCommand(sql, c) { CommandTimeout = 60 }) k.ExecuteNonQuery(); };
            a.Open(); b.Open();
            foreach (KeyValuePair<SqlConnection, int> c in new Dictionary<SqlConnection, int> { { a, 1 }, { b, 2 } })
                ejecutar(c.Key, "BEGIN TRANSACTION; " + string.Format(validar, Token(c.Value)));

            Task<SqlException> primera = Task.Run(() => Error(() => ejecutar(a, "DECLARE @ok BIT; " + Revocacion(tipo, 1, 3))));
            bool espera = false;
            using (var vigia = new SqlConnection(Cadena(bd)))
            {
                vigia.Open();
                Stopwatch reloj = Stopwatch.StartNew();
                while (!espera && !primera.IsCompleted && reloj.ElapsedMilliseconds < 60000)
                {
                    using (var k = new SqlCommand("SELECT COUNT(*) FROM sys.dm_exec_requests WHERE database_id = DB_ID() AND blocking_session_id <> 0;", vigia)) espera = (int)k.ExecuteScalar() > 0;
                    if (!espera) Thread.Sleep(20);
                }
            }

            SqlException segunda = Error(() => ejecutar(b, "DECLARE @ok BIT; " + Revocacion(tipo, 2, 4)));
            int[] errores = new[] { primera.Result, segunda }.Where(e => e != null).Select(e => e.Number).ToArray();
            foreach (SqlConnection c in new[] { a, b }) ejecutar(c, "IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;");
            return (espera ? "espera" : "sin espera") + ", errores=[" + string.Join(",", errores) + "]";
        }
    }

    private static string RevocarTodas(string bd)
    {
        return string.Join("; ", new[] { "cambiar la clave propia", "restablecer claves", "desactivar cuentas" }.Select(t => RevocarALaVez(bd, t)));
    }

    private static string CrearBase(string nombre, string guion)
    {
        string bd = "Mig92" + nombre + _sufijo;
        Lotes("master", "CREATE DATABASE [" + bd + "];");
        Lotes(bd, guion.Replace("SistemaGimnasio", bd));
        return bd;
    }

    public static int Main(string[] args)
    {
        Console.OutputEncoding = new UTF8Encoding(false);
        _servidor = args[0]; _raiz = args[1]; _powershell = args[2];
        _sufijo = "_" + Guid.NewGuid().ToString("N").Substring(0, 10);
        string app = "app92" + _sufijo, suelto = "suelto92" + _sufijo;
        try
        {
            string clave = "Aa1!" + Guid.NewGuid().ToString("N");
            Lotes("master", "CREATE LOGIN [" + app + "] WITH PASSWORD = '" + clave + "'; CREATE LOGIN [" + suelto + "] WITH PASSWORD = '" + clave + "';");
            Correr(app, suelto);
        }
        catch (Exception ex) { Comprobar("La prueba terminó", false, ex.GetBaseException().ToString()); }
        finally
        {
            Lotes("master", "DECLARE @s NVARCHAR(MAX) = N''; SELECT @s += N'ALTER DATABASE ' + QUOTENAME(name) + N' SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE ' + QUOTENAME(name) + N';' " +
                "FROM sys.databases WHERE name LIKE N'Mig92%" + _sufijo.Replace("_", "[_]") + "'; EXEC(@s);");
            foreach (string login in new[] { app, suelto }) Lotes("master", "IF SUSER_ID(N'" + login + "') IS NOT NULL DROP LOGIN [" + login + "];");
        }
        return 0;
    }

    private static void Correr(string app, string suelto)
    {
        string[] archivos = Directory.GetFiles(Path.Combine(_raiz, "database", "migrations"), "*.sql").Select(Path.GetFileName).OrderBy(n => n, StringComparer.Ordinal).ToArray();
        string[] numeros = archivos.Select(a => a.Substring(0, 3)).ToArray();
        string privilegios = Leer("scripts", "Configure-SqlLeastPrivilege.sql").Replace("$(AppSqlUser)", app);

        // Una base que se va quedando en cada migración: se avisa de las posteriores, ni una más ni una menos.
        string bd = CrearBase("pasos", Leer("scripts", "fixtures", "SistemaGimnasio_v1_inicial.sql"));
        // Un cobro anterior a todas las migraciones, sin socio ni comprobante.
        Lotes(bd, "INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES (N'Antiguo', 1, 300, N'Meses'); INSERT INTO dbo.Pagos (IdMembresia, Fecha, Monto) VALUES (SCOPE_IDENTITY(), '20230101', 300);");
        for (int n = 0; n <= archivos.Length; n++)
        {
            string hasta = n == 0 ? "sin migraciones" : "hasta la " + numeros[n - 1];
            if (n > 0) Lotes(bd, Leer("database", "migrations", archivos[n - 1]));
            // El rol se configura una sola vez, al existir la 002: las siguientes migraciones conceden sus propios permisos.
            if (n == 2) Lotes(bd, privilegios);

            string[] pendientes = numeros.Skip(n).ToArray();
            ResultadoMigraciones admin = Resultado(bd);
            Comprobar("Base " + hasta + ", administrador", Exacto(admin, pendientes), Resumen(admin));
            if (n >= 2)
            {
                ResultadoMigraciones rol = Resultado(bd, app);
                Comprobar("Base " + hasta + ", rl_GymAppRuntime", n < 6 ? Exacto(rol, pendientes) : ExactoRol(rol, pendientes), Resumen(rol));
            }

            Dictionary<string, bool> diagnostico = Diagnostico(bd);
            string distintas;
            bool paridad = MismoCriterio(diagnostico, admin, out distintas);
            Comprobar("Base " + hasta + ", mismo criterio que el diagnóstico del instalador", paridad, "comparadas=" + diagnostico.Count + ", distintas=[" + distintas + "]");

            if (n == 6)
            {
                Comprobar("Una base en la 006 avisa de que no se pueden registrar huellas", admin.HayAviso && admin.Titulo.Contains("011") && admin.Detalle.Contains("011 · Huellas: no se pueden registrar"), admin.Titulo + " " + admin.Detalle);
            }
        }

        Stopwatch reloj = Stopwatch.StartNew();
        ResultadoMigraciones completa = Resultado(bd, app);
        Comprobar("Base al día: sin aviso y en poco tiempo", !completa.HayAviso && completa.Titulo == "" && completa.Detalle == "" && reloj.ElapsedMilliseconds < 3000, reloj.ElapsedMilliseconds + " ms");

        SembrarDatos(bd);

        // El inicio de sesión llama a los tres; si falta cualquiera, el aviso debe nombrar la 006.
        foreach (string proc in new[] { "usp_Operador_HayRegistrados", "usp_Operador_ObtenerParametrosClave", "usp_SesionOperador_Abrir" })
        {
            Lotes(bd, "EXEC sys.sp_rename N'dbo." + proc + "', N'" + proc + "_apartado';");
            ResultadoMigraciones admin = Resultado(bd), rol = Resultado(bd, app);
            Lotes(bd, "EXEC sys.sp_rename N'dbo." + proc + "_apartado', N'" + proc + "';");
            Comprobar("Sin " + proc + " se avisa de la 006", Exacto(admin, new[] { "006" }) && ExactoRol(rol, "006"), Resumen(rol));
        }

        Lotes(bd, "DISABLE TRIGGER dbo.TR_Miembros_VersionHuellas ON dbo.Miembros;");
        ComprobarTrigger(bd, app, "deshabilitado");
        Lotes(bd, "DENY VIEW DEFINITION ON dbo.Miembros TO [rl_GymAppRuntime];");
        ResultadoMigraciones oculto = Resultado(bd, app);
        Lotes(bd, "REVOKE VIEW DEFINITION ON dbo.Miembros FROM [rl_GymAppRuntime];");
        Comprobar("Si el rol no puede ver el trigger, no se avisa", !oculto.HayAviso && NoComprobables(oculto) == "011,015,018", Resumen(oculto));
        Lotes(bd, "DROP TRIGGER dbo.TR_Miembros_VersionHuellas;");
        ComprobarTrigger(bd, app, "ausente");
        Lotes(bd, Leer("database", "migrations", "011_version_huellas.sql"));
        Lotes(bd, "DISABLE TRIGGER dbo.TR_Miembros_VigenciaPago ON dbo.Miembros;");
        ResultadoMigraciones[] sinVinculo = { Resultado(bd), Resultado(bd, app) };
        Lotes(bd, Leer("database", "migrations", archivos.Single(a => a.StartsWith("018_", StringComparison.Ordinal))));
        Comprobar("Con el trigger de la 018 deshabilitado se avisa de que está incompleta, y volver a aplicarla lo activa",
            sinVinculo.All(r => r.Faltan.Count == 0 && string.Join(",", r.Incompletas) == "018" && r.Detalle.Contains("018 (incompleta)")) && !Resultado(bd, app).HayAviso, Resumen(sinVinculo[1]));
        ResultadoMigraciones repuesta = Resultado(bd, app);
        Comprobar("Volver a aplicar la 011 repone el trigger y quita el aviso", !repuesta.HayAviso, Resumen(repuesta));

        string mig014 = Leer("database", "migrations", "014_periodos_por_pago.sql");
        const string confiables = "SELECT name, CONCAT(is_disabled, is_not_trusted) FROM sys.check_constraints WHERE name IN (N'CK_Pagos_Periodos_Rango', N'CK_Pagos_Periodos_Coherente');";
        Func<string> estado014 = () => string.Join(",", Pares(bd, confiables).Select(p => p.Key + "=" + p.Value));
        const string sanas = "CK_Pagos_Periodos_Coherente=00,CK_Pagos_Periodos_Rango=00";
        Comprobar("En una base normal, las dos restricciones de la 014 quedan habilitadas y confiables", estado014() == sanas, estado014());
        foreach (string restriccion in new[] { "CK_Pagos_Periodos_Rango", "CK_Pagos_Periodos_Coherente" })
        {
            foreach (KeyValuePair<string, string> caso in new Dictionary<string, string>
            {
                { "deshabilitada", "ALTER TABLE dbo.Pagos NOCHECK CONSTRAINT " + restriccion + ";" },
                { "reactivada sin validar", "ALTER TABLE dbo.Pagos NOCHECK CONSTRAINT " + restriccion + "; ALTER TABLE dbo.Pagos CHECK CONSTRAINT " + restriccion + ";" },
                { "ausente", "ALTER TABLE dbo.Pagos DROP CONSTRAINT " + restriccion + ";" }
            })
            {
                Lotes(bd, caso.Value);
                ComprobarRestriccionPeriodos(bd, app, restriccion + " " + caso.Key);
                Lotes(bd, "DENY VIEW DEFINITION ON dbo.Pagos TO [rl_GymAppRuntime];");
                ResultadoMigraciones pagosOcultos = Resultado(bd, app);
                Lotes(bd, "REVOKE VIEW DEFINITION ON dbo.Pagos FROM [rl_GymAppRuntime];");
                Lotes(bd, mig014);
                ResultadoMigraciones conRestriccion = Resultado(bd, app);
                Comprobar("Volver a aplicar la 014 con " + restriccion + " " + caso.Key + " la deja confiable y quita el aviso; si el rol no puede verla, no se avisa",
                    estado014() == sanas && !conRestriccion.HayAviso && Diagnostico(bd)["014"] && !pagosOcultos.HayAviso && NoComprobables(pagosOcultos).Contains("014"),
                    estado014() + "; " + Resumen(conRestriccion) + "; oculta: " + Resumen(pagosOcultos));
            }
        }

        // Pagos incoherentes guardados mientras una restricción estaba deshabilitada y reactivada sin validar: la 014 no puede decir OK.
        foreach (string cambio in new[] { "Periodos = 3", "Periodos = 0" })
        {
            const string apagar = "ALTER TABLE dbo.Pagos NOCHECK CONSTRAINT CK_Pagos_Periodos_Rango, CK_Pagos_Periodos_Coherente;";
            Lotes(bd, apagar + " UPDATE dbo.Pagos SET " + cambio + " WHERE id = (SELECT MAX(id) FROM dbo.Pagos); ALTER TABLE dbo.Pagos CHECK CONSTRAINT CK_Pagos_Periodos_Rango, CK_Pagos_Periodos_Coherente;");
            string filasAntes = Filas(bd)["Pagos"], estadoAntes = estado014();
            SqlException rechazo = null;
            try { Lotes(bd, mig014); } catch (SqlException ex) { rechazo = ex; }
            bool intacta = Filas(bd)["Pagos"] == filasAntes && estado014() == estadoAntes && estadoAntes.Contains("=01");
            Lotes(bd, apagar + " UPDATE dbo.Pagos SET Periodos = 1;");
            Lotes(bd, mig014);
            Comprobar("Con un pago incoherente (" + cambio + ") la 014 falla con un mensaje claro sin cambiar nada, y se aplica al corregirlo",
                rechazo != null && rechazo.Number == 50141 && rechazo.Message.Contains("no cambió nada: hay 1 pago(s)") && intacta && estado014() == sanas,
                (rechazo == null ? "sin error" : rechazo.Number + " " + rechazo.Message) + "; intacta=" + intacta);
        }

        // Existe, pero la aplicación perdió el permiso: no se anuncia como migración que falta.
        Lotes(bd, "REVOKE EXECUTE ON dbo.usp_Limpieza_Respaldar FROM [rl_GymAppRuntime]; REVOKE SELECT ON dbo.VersionHuellas FROM [rl_GymAppRuntime];");
        ResultadoMigraciones sinPermiso = Resultado(bd, app);
        Comprobar("Un objeto sin permiso no se confunde con una migración ausente", sinPermiso.Faltan.Count == 0 && string.Join(",", sinPermiso.SinAcceso) == "011,013" && sinPermiso.Titulo.Contains("permiso"), Resumen(sinPermiso));

        Lotes(bd, "EXEC sys.sp_rename N'dbo.usp_Operador_HayRegistrados', N'usp_Operador_HayRegistrados_apartado';");
        ResultadoMigraciones mezcla = Resultado(bd, app);
        Comprobar("Con migraciones ausentes y permisos perdidos se indican las dos soluciones", string.Join(",", mezcla.Faltan) == "006" && string.Join(",", mezcla.SinAcceso) == "011,013" &&
            mezcla.Detalle.Contains("database/migrations") && mezcla.Detalle.Contains("Configure-SqlLeastPrivilege.sql"), mezcla.Detalle);

        Comprobar("La instrucción pide respaldar, no detenerse, llegar a la última migración y repetir si se interrumpe",
            mezcla.Solucion.Contains("respaldar") && mezcla.Solucion.Contains("sin detenerse") && mezcla.Solucion.Contains("006 a " + numeros.Last()) &&
            mezcla.Solucion.Contains("Si se interrumpe, debe repetir desde la 006"), mezcla.Solucion);

        // Se sigue la instrucción sobre una base con datos y se compara con otra recién creada con la cadena completa.
        Lotes(bd, "DROP PROCEDURE dbo.usp_Operador_HayRegistrados_apartado;");
        string referencia = CrearBase("cadena", Leer("scripts", "fixtures", "SistemaGimnasio_v1_inicial.sql"));
        foreach (string archivo in archivos) Lotes(referencia, Leer("database", "migrations", archivo));
        SortedDictionary<string, string> esperadas = Definiciones(referencia);
        SortedDictionary<string, string> filas = Filas(bd);

        foreach (string archivo in archivos.Where(a => string.CompareOrdinal(a.Substring(0, 3), "006") >= 0)) Lotes(bd, Leer("database", "migrations", archivo));
        Lotes(bd, privilegios);
        ResultadoMigraciones resuelta = Resultado(bd, app);
        Comprobar("Al seguir la instrucción del aviso, desaparece", !resuelta.HayAviso, Resumen(resuelta));
        string cambiadas = Diferencias(esperadas, Definiciones(bd));
        Comprobar("Los procedimientos, funciones y triggers quedan iguales que en una base recién creada con todas las migraciones", esperadas.Count > 20 && cambiadas == "", esperadas.Count + " definiciones, distintas=[" + cambiadas + "]");
        string tablas = Diferencias(filas, Filas(bd));
        string[] conDatos = { "Membresias", "Miembros", "Pagos", "Visitas", "Operadores", "Asistencias", "AuditoriaOperaciones", "ReferenciasCobroEmitidas", "ReferenciasCobroAnuladas", "VersionHuellas", "SecretosServidor" };
        Comprobar("Ninguna fila cambia al seguir la instrucción", conDatos.All(t => filas[t] != "") && tablas == "", filas.Count + " tablas, distintas=[" + tablas + "]");

        // Sin la validación interna de la 008, la 006 repone versiones anteriores: detenerse ahí no debe dejar la base sin aviso.
        Lotes(referencia, privilegios);
        SembrarDatos(referencia);
        SortedDictionary<string, string> filasReferencia = Filas(referencia), permisos = Permisos(referencia);
        Lotes(referencia, "DROP PROCEDURE dbo.usp_SesionOperador_ValidarEnTransaccion;");
        Lotes(referencia, Leer("database", "migrations", archivos.Single(x => x.StartsWith("006_", StringComparison.Ordinal))));
        string anteriores = Diferencias(esperadas, Definiciones(referencia));
        ResultadoMigraciones aMedias = Resultado(referencia), aMediasRol = Resultado(referencia, app);
        Comprobar("Si el proceso se detiene en la 006 con versiones anteriores, se sigue avisando de la 008", anteriores.Contains("usp_Operador_ObtenerParametrosClave") &&
            Exacto(aMedias, new[] { "008" }) && ExactoRol(aMediasRol, "008"), Resumen(aMediasRol) + "; versiones anteriores=[" + anteriores + "]");

        // En ese mismo estado la base conserva la 010: la 008 ya no repone la validación y falla. Con la reparación, repetir desde la 006 lo completa.
        string reparar = Leer("scripts", "Reparar-ProcedimientosSesion.sql");
        Action<string> desde006 = b => { foreach (string archivo in archivos.Where(a => string.CompareOrdinal(a.Substring(0, 3), "006") >= 0)) Lotes(b, Leer("database", "migrations", archivo)); };
        SqlException sinReparar = Error(() => desde006(referencia));
        Comprobar("Con la 010 aplicada, repetir las migraciones no repone la validación y el aviso pide antes la reparación", sinReparar != null &&
            new[] { Resultado(referencia), Resultado(referencia, app) }.All(r => r.Faltan.Contains("008") && r.RequiereReparacion && r.Solucion.Contains("ejecutar scripts/Reparar-ProcedimientosSesion.sql. Si con eso el aviso desaparece")),
            Texto(sinReparar) + "; " + aMediasRol.Solucion);
        string pasoAtrasado = Mensajes(referencia, reparar);
        bool avisoTrasReparar = Resultado(referencia, app).HayAviso;
        string trasReparar = Diferencias(esperadas, Definiciones(referencia));
        Comprobar("La reparación repone los tres procedimientos, también los que quedaron en la versión de la 006", trasReparar != "" &&
            !new[] { "usp_SesionOperador_ValidarEnTransaccion", "usp_SesionOperador_Abrir", "usp_Asistencia_RegistrarContingencia" }.Any(trasReparar.Split(',').Contains), "quedan para las migraciones=[" + trasReparar + "]");
        Comprobar("Si un intento anterior dejó otros en la versión de la 006, la reparación pide las migraciones aunque el aviso desaparezca",
            !avisoTrasReparar && pasoAtrasado.Contains("SIGUIENTE PASO: aplica las migraciones que indicaba el aviso, aunque deje de aparecer"), pasoAtrasado);
        desde006(referencia);
        string pendientesDef = Diferencias(esperadas, Definiciones(referencia)), pendientesFilas = Diferencias(filasReferencia, Filas(referencia)), pendientesPermisos = Diferencias(permisos, Permisos(referencia));
        ResultadoMigraciones repetida = Resultado(referencia), repetidaRol = Resultado(referencia, app);
        Comprobar("Tras la reparación, repetir desde la 006 repone todas las definiciones y permisos, no cambia filas y quita el aviso",
            pendientesDef + pendientesFilas + pendientesPermisos == "" && Exacto(repetida, new string[0]) && ExactoRol(repetidaRol),
            Resumen(repetidaRol) + "; definiciones=[" + pendientesDef + "], filas=[" + pendientesFilas + "], permisos=[" + pendientesPermisos + "]");

        foreach (string proc in new[] { "usp_SesionOperador_ValidarEnTransaccion", "usp_SesionOperador_Abrir", "usp_Asistencia_RegistrarContingencia" })
        {
            Lotes(referencia, "DROP PROCEDURE dbo." + proc + ";");
            ResultadoMigraciones sinProc = Resultado(referencia, app);
            string paso = Mensajes(referencia, reparar);
            Lotes(referencia, reparar);
            string distintas = Diferencias(esperadas, Definiciones(referencia)) + Diferencias(permisos, Permisos(referencia)) + Diferencias(filasReferencia, Filas(referencia));
            Comprobar("Borrar " + proc + " pide la reparación, que (dos veces) lo repone con sus permisos y sin tocar datos, y basta sin migraciones",
                sinProc.RequiereReparacion && sinProc.Detalle.Contains("Reparar-ProcedimientosSesion.sql") && sinProc.Detalle.Contains("si el script mostró AVISO, debe parar y consultar a soporte") && distintas == "" && !Resultado(referencia, app).HayAviso &&
                paso.Contains("SIGUIENTE PASO: inicia sesión. Si el aviso ya no aparece, has terminado: no apliques migraciones. Si sigue, aplica las que indica."), Resumen(sinProc) + "; distintas=[" + distintas + "]");
        }

        // Una corrección posterior que conserva todo el texto de una versión, anterior o vigente: no se toca. La versión anterior exacta, sí.
        foreach (string proc in new[] { "usp_SesionOperador_ValidarEnTransaccion", "usp_SesionOperador_Abrir", "usp_Asistencia_RegistrarContingencia" })
        {
            string anterior = Regex.Matches(Leer("database", "migrations", archivos.Single(x => x.StartsWith(proc == "usp_SesionOperador_ValidarEnTransaccion" ? "008_" : "006_", StringComparison.Ordinal))),
                @"CREATE OR ALTER PROCEDURE dbo\." + proc + @"\b.*?\nEND(?='(?!'))", RegexOptions.Singleline)[0].Value.Replace("''", "'");
            string vigente = Regex.Replace(esperadas[proc].Substring(1), @"^CREATE\s+PROCEDURE", "CREATE OR ALTER PROCEDURE");
            var conservadas = new List<string>();
            foreach (string corregida in new[] { anterior, vigente }.Select(x => Regex.Replace(x, @"\bSET NOCOUNT ON;", "SET NOCOUNT ON; SET LOCK_TIMEOUT 5000;")))
            {
                Lotes(referencia, corregida);
                string antes = Definiciones(referencia)[proc], mensajes = Mensajes(referencia, reparar);
                conservadas.Add((antes.Contains("LOCK_TIMEOUT") && Definiciones(referencia)[proc] == antes && mensajes.Contains("AVISO: dbo." + proc + " existe con una definición que este script no conoce. No se tocó, pero repetir las migraciones la reemplazaría por la oficial.") &&
                    mensajes.Contains("Si sigue, consulta a soporte antes de aplicarlas")).ToString());
            }
            Lotes(referencia, anterior);
            bool eraAnterior = Definiciones(referencia)[proc] != esperadas[proc];
            string repuesto = Mensajes(referencia, reparar), sinCambios = Mensajes(referencia, reparar);
            Comprobar("La reparación conserva una corrección de " + proc + " y lo dice; solo sustituye la versión anterior exacta",
                conservadas.All(x => x == "True") && eraAnterior && Definiciones(referencia)[proc] == esperadas[proc] && repuesto.Contains(proc + " estaba en la versión anterior") && sinCambios.Contains(proc + " ya tiene la definición vigente"),
                "conservadas=[" + string.Join(",", conservadas) + "]; " + repuesto);
        }

        // Con una definición desconocida y otros atrasados hay que parar: la 008 sustituye siempre Abrir.
        Lotes(referencia, Regex.Replace(esperadas["usp_SesionOperador_Abrir"].Substring(1), @"^CREATE\s+PROCEDURE", "CREATE OR ALTER PROCEDURE") + "\n-- corrección local de prueba");
        Lotes(referencia, "DROP PROCEDURE dbo.usp_SesionOperador_ValidarEnTransaccion; EXEC(N'CREATE OR ALTER PROCEDURE dbo.usp_Operador_Crear AS RETURN;');");
        string pasoParar = Mensajes(referencia, reparar);
        bool conservada = Definiciones(referencia)["usp_SesionOperador_Abrir"].Contains("corrección local");
        desde006(referencia);
        Comprobar("Con una corrección local y procedimientos atrasados, la reparación manda parar y consultar: las migraciones la reemplazan",
            pasoParar.Contains("SIGUIENTE PASO: para y consulta a soporte") && conservada && Diferencias(esperadas, Definiciones(referencia)) == "", pasoParar);

        // El bloque publicado en Docs/TROUBLESHOOTING.md, 1.4, tal cual, con la base de la prueba.
        // Si hay un número reservado por una rama paralela aún no integrada (p. ej. 019 de #135 antes de unirla con 020),
        // la carpeta temporal añade un marcador inocuo para ese hueco mientras siga ausente; al integrarse se usa _raiz directo.
        int ultima = int.Parse(numeros.Last());
        string carpetaGuia = _raiz;
        var presentesGuia = new HashSet<int>(numeros.Select(int.Parse));
        if (Enumerable.Range(1, ultima).Any(i => !presentesGuia.Contains(i)))
        {
            carpetaGuia = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "paquete_guia");
            string migGuia = Path.Combine(carpetaGuia, "database", "migrations");
            Directory.CreateDirectory(migGuia);
            foreach (string archivo in archivos) File.Copy(Path.Combine(_raiz, "database", "migrations", archivo), Path.Combine(migGuia, archivo));
            foreach (int hueco in Enumerable.Range(1, ultima).Where(i => !presentesGuia.Contains(i)))
                File.WriteAllText(Path.Combine(migGuia, hueco.ToString("000") + "_reservada_guia.sql"), "SET NOCOUNT ON;\r\nGO\r\n", new UTF8Encoding(true));
        }
        foreach (string[] borrados in new[]
        {
            new[] { "usp_SesionOperador_Cerrar" },
            new[] { "usp_SesionOperador_Cerrar", "usp_Operador_Crear", "usp_SesionOperador_VerificarVigente" },
            new[] { "usp_SesionOperador_VerificarVigente", "usp_SesionOperador_ConsultarVigencia", "usp_Pago_ObtenerNombreOperador", "usp_SesionOperador_ValidarEnTransaccion" },
            esperadas.Keys.Where(k => k.StartsWith("usp_", StringComparison.Ordinal)).ToArray()
        })
        {
            foreach (string proc in borrados) Lotes(referencia, "DROP PROCEDURE dbo." + proc + ";");
            ResultadoMigraciones sinVarios = Resultado(referencia, app);
            if (sinVarios.RequiereReparacion) Lotes(referencia, reparar);
            string desde = sinVarios.Faltan.First();
            KeyValuePair<int, string> guia = Guia(referencia, int.Parse(desde), ultima, carpetaGuia);
            string quedan = Diferencias(esperadas, Definiciones(referencia)) + Diferencias(permisos, Permisos(referencia)) + Diferencias(filasReferencia, Filas(referencia));
            Comprobar("Con " + (borrados.Length > 4 ? "todos los procedimientos borrados" : string.Join(" y ", borrados) + " borrado(s)") + ", el bloque de la guía los repone con sus permisos sin cambiar filas",
                guia.Key == 0 && guia.Value.Contains("Migracionescompletas:" + (ultima - int.Parse(desde) + 1) + "aplicadas.") && quedan == "" && !Resultado(referencia, app).HayAviso && sinVarios.RequiereReparacion == (borrados.Length == 4),
                (sinVarios.RequiereReparacion ? "con reparación, " : "") + "desde la " + desde + ", vueltas con fallos=" + Regex.Matches(guia.Value, "Vuelta[123]de3").Count + ", código " + guia.Key + "; distintas=[" + quedan + "]" + (guia.Key == 0 ? "" : guia.Value));
        }

        string temporal = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "paquete"), vacia = Path.Combine(temporal, "vacia"), incompleto = Path.Combine(temporal, "incompleto");
        Directory.CreateDirectory(vacia);
        Directory.CreateDirectory(Path.Combine(incompleto, "database", "migrations"));
        foreach (string archivo in Directory.GetFiles(Path.Combine(carpetaGuia, "database", "migrations"), "*.sql").Select(Path.GetFileName).Where(a => !a.StartsWith("010_", StringComparison.Ordinal)))
            File.Copy(Path.Combine(carpetaGuia, "database", "migrations", archivo), Path.Combine(incompleto, "database", "migrations", archivo));
        // Una carpeta con el nombre de la que falta no cuenta como archivo.
        Directory.CreateDirectory(Path.Combine(incompleto, "database", "migrations", archivos.First(a => a.StartsWith("010_", StringComparison.Ordinal))));
        Lotes(referencia, "DROP PROCEDURE dbo.usp_SesionOperador_Cerrar;");
        SortedDictionary<string, string> sinCerrar = Definiciones(referencia);
        var paradas = new Dictionary<string, KeyValuePair<KeyValuePair<int, string>, string>>
        {
            { "desde otra carpeta", new KeyValuePair<KeyValuePair<int, string>, string>(Guia(referencia, 6, ultima, vacia), "Nosehizonada:noexiste") },
            { "si falta un archivo", new KeyValuePair<KeyValuePair<int, string>, string>(Guia(referencia, 6, ultima, incompleto), "Nosehizonada:faltanosobranarchivosdelasmigraciones010.") },
            { "si falta la última", new KeyValuePair<KeyValuePair<int, string>, string>(Guia(referencia, 6, ultima + 1, carpetaGuia), "Nosehizonada:faltanosobranarchivosdelasmigraciones" + (ultima + 1).ToString("000") + ".") },
            { "sin sqlcmd", new KeyValuePair<KeyValuePair<int, string>, string>(Guia(referencia, 6, ultima, carpetaGuia, vacia), "Nosehizonada:noseencuentrasqlcmd") },
            { "si todas fallan", new KeyValuePair<KeyValuePair<int, string>, string>(Guia("NoExiste" + _sufijo, ultima, ultima, carpetaGuia), "LasmigracionesNOsecompletaron") }
        };
        foreach (var parada in paradas)
            Comprobar("El bloque de la guía, " + parada.Key + ", se detiene con un mensaje claro y no anuncia éxito",
                parada.Value.Key.Key != 0 && parada.Value.Key.Value.Contains(parada.Value.Value) && !parada.Value.Key.Value.Contains("Migracionescompletas") && Diferencias(sinCerrar, Definiciones(referencia)) == "",
                "código " + parada.Value.Key.Key + "; " + parada.Value.Key.Value);
        desde006(referencia);

        // Un corte real durante la 008: la base aún no tiene la 010 y basta con repetir desde la 006.
        string cortada = CrearBase("cortada", Leer("scripts", "fixtures", "SistemaGimnasio_v1_inicial.sql"));
        foreach (string archivo in archivos.Where(a => string.CompareOrdinal(a.Substring(0, 3), "008") < 0))
        {
            Lotes(cortada, Leer("database", "migrations", archivo));
            if (archivo.StartsWith("002_", StringComparison.Ordinal)) Lotes(cortada, privilegios);
        }
        SortedDictionary<string, string> hasta007 = Definiciones(cortada);
        SqlException corte = Interrumpir008(cortada, Leer("database", "migrations", archivos.Single(x => x.StartsWith("008_", StringComparison.Ordinal))));
        ResultadoMigraciones trasCorte = Resultado(cortada, app);
        SqlException rechazoReparar = Error(() => Lotes(cortada, reparar));
        Comprobar("Sin la 008, la reparación se niega con un mensaje claro y no cambia nada", rechazoReparar != null && rechazoReparar.Message.Contains("no tiene las migraciones 001 a 008") &&
            rechazoReparar.Message.Contains("No se cambió nada") && Diferencias(hasta007, Definiciones(cortada)) == "", Texto(rechazoReparar));
        desde006(cortada);
        string trasRepetir = Diferencias(esperadas, Definiciones(cortada));
        ResultadoMigraciones completada = Resultado(cortada), completadaRol = Resultado(cortada, app);
        Comprobar("Si la 008 se interrumpe, se avisa desde ella sin pedir la reparación, y repetir desde la 006 repone las definiciones y quita el aviso",
            corte != null && corte.Number == 59999 && ExactoRol(trasCorte, numeros.Where(n => string.CompareOrdinal(n, "008") >= 0).ToArray()) && !trasCorte.RequiereReparacion &&
            trasRepetir == "" && Exacto(completada, new string[0]) && ExactoRol(completadaRol), Texto(corte) + "; " + Resumen(trasCorte) + " -> " + Resumen(completadaRol) + "; distintas=[" + trasRepetir + "]");

        // Índice de la 015: sin él, dos revocaciones simultáneas de cuentas distintas acaban siempre en 1205.
        string sesiones = CrearBase("sesiones", Leer("database", "SistemaGimnasio.sql"));
        Lotes(sesiones, @"
SET IDENTITY_INSERT dbo.Operadores ON;
INSERT INTO dbo.Operadores (id, usuario, nombreCompleto, rol, claveHash, claveSal, claveIteraciones, claveAlgoritmo, requiereCambioClave)
 SELECT v.id, CONCAT(N'cuenta', v.id), CONCAT(N'Cuenta de Prueba ', v.id), v.rol, N'HASH', N'SAL', 600000, N'PBKDF2-SHA256', 0 FROM (VALUES (1, N'admin'), (2, N'admin'), (3, N'recepcion'), (4, N'recepcion')) AS v(id, rol);
SET IDENTITY_INSERT dbo.Operadores OFF;" + string.Concat(Enumerable.Range(1, 4).Select(o => @"
INSERT INTO dbo.SesionesOperador (OperadorId, TokenHash, ExpiraUtc, ExpiracionAbsolutaUtc) VALUES (" + o + ", HASHBYTES('SHA2_256', CONVERT(VARBINARY(32), " + Token(o) + ")), DATEADD(HOUR, 1, SYSUTCDATETIME()), DATEADD(HOUR, 12, SYSUTCDATETIME()));")));
        const string fluida = "sin espera, errores=[]; sin espera, errores=[]; sin espera, errores=[]", bloqueada = "espera, errores=[1205]; espera, errores=[1205]; espera, errores=[1205]";
        string nuevaBase = RevocarTodas(sesiones);
        Lotes(sesiones, "DROP INDEX IX_SesionesOperador_OperadorId ON dbo.SesionesOperador;");
        ResultadoMigraciones sinIndice = Resultado(sesiones);
        string sinElIndice = RevocarTodas(sesiones);
        string mig015 = Leer("database", "migrations", archivos.Single(x => x.StartsWith("015_", StringComparison.Ordinal)));
        SortedDictionary<string, string> filasSesiones = Filas(sesiones);
        Lotes(sesiones, mig015);
        Lotes(sesiones, mig015);
        string conElIndice = RevocarTodas(sesiones);
        Comprobar("Sin el índice de la 015, dos cambios de clave, restablecimientos o bajas a la vez se interbloquean (1205); solo se avisa de que todo funciona",
            sinElIndice == bloqueada && Exacto(sinIndice, new[] { "015" }) && sinIndice.Detalle.Contains("015 · Operadores: todo funciona"), sinElIndice + "; " + Resumen(sinIndice));
        // El diagnóstico del instalador la muestra sin exigirla; con la cuenta de la aplicación no se puede comprobar.
        Lotes(referencia, "DROP INDEX IX_SesionesOperador_OperadorId ON dbo.SesionesOperador;");
        Dictionary<string, bool> diagSin = Diagnostico(referencia), diagRol = Diagnostico(referencia, app);
        Lotes(referencia, mig015);
        Dictionary<string, bool> diagCon = Diagnostico(referencia);
        Comprobar("El diagnóstico distingue si la 015 está, falta o no se puede comprobar", !diagSin["015"] && diagSin["sesionesVisible"] && diagCon["015"] && !diagRol["015"] && !diagRol["sesionesVisible"]);
        Comprobar("Con el índice (esquema inicial o migración 015, dos veces) no se esperan ni fallan, y no cambian filas",
            nuevaBase == fluida && conElIndice == fluida && Diferencias(filasSesiones, Filas(sesiones)) == "" && Exacto(Resultado(sesiones), new string[0]), "esquema inicial: " + nuevaBase + "; migración: " + conElIndice);

        Lotes(bd, "CREATE USER [" + suelto + "] FOR LOGIN [" + suelto + "];");
        ResultadoMigraciones nada = Resultado(bd, suelto);
        Comprobar("Una cuenta sin ningún permiso no anuncia migraciones ausentes", nada.Faltan.Count == 0 && nada.SinAcceso.Count > 0 && NoComprobables(nada) == "009,012,015", Resumen(nada));

        // La instalación nueva no pasa por las migraciones. En solo lectura, cualquier escritura fallaría.
        string nueva = CrearBase("nueva", Leer("database", "SistemaGimnasio.sql"));
        Lotes(nueva, privilegios);
        Lotes("master", "ALTER DATABASE [" + nueva + "] SET READ_ONLY WITH ROLLBACK IMMEDIATE;");
        ResultadoMigraciones inicial = Resultado(nueva, app);
        string restriccionesNuevas = string.Join(",", Pares(nueva, confiables).Select(p => p.Key + "=" + p.Value));
        Comprobar("Instalación nueva: las restricciones de la 014 son confiables", restriccionesNuevas == sanas, restriccionesNuevas);
        Comprobar("Instalación nueva con database/SistemaGimnasio.sql, en solo lectura: sin aviso", ExactoRol(inicial), Resumen(inicial));

        Exception error = null;
        try { Resultado("NoExiste" + _sufijo); } catch (Exception ex) { error = ex.GetBaseException(); }
        Comprobar("Si no puede comprobarse, informa del error en vez de anunciar migraciones ausentes", error is SqlException, error == null ? "sin error" : error.GetType().Name);
    }
}
'@

$temporal = Join-Path ([System.IO.Path]::GetTempPath()) ("Migraciones_" + [Guid]::NewGuid().ToString("N"))
[void](New-Item -ItemType Directory -Path $temporal)
try {
    $cs = Join-Path $temporal "Prueba.cs"
    $exe = Join-Path $temporal "Prueba.exe"
    [System.IO.File]::WriteAllText($cs, $codigo, (New-Object System.Text.UTF8Encoding($true)))
    Copy-Item -LiteralPath $coreDll -Destination $temporal
    $salidaCsc = & $cscExe /nologo /utf8output /langversion:7.3 /target:exe "/out:$exe" "/reference:$coreDll" /reference:System.Data.dll /reference:System.Core.dll $cs 2>&1
    if ($LASTEXITCODE -ne 0) { Assert-Check "Compilación de la prueba" $false ($salidaCsc -join " "); exit 1 }

    $anterior = [Console]::OutputEncoding
    try {
        [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
        $lineas = @(& $exe "Data Source=$SqlServerInstance;Integrated Security=True;Connect Timeout=30" $RepoRoot (Get-Process -Id $PID).Path)
        $codigoSalida = $LASTEXITCODE
    } finally { [Console]::OutputEncoding = $anterior }

    foreach ($linea in $lineas) {
        $partes = ([string]$linea).Split("`t")
        if ($partes.Count -ge 3) { Assert-Check $partes[1] ($partes[0] -ceq "PASS") $partes[2] } else { Write-Host $linea }
    }
    Assert-Check "La prueba SQL se ejecutó completa" ($codigoSalida -eq 0 -and $lineas.Count -ge (3 * $archivos.Count)) "$($lineas.Count) comprobaciones, código $codigoSalida"
} finally {
    Remove-Item -LiteralPath $temporal -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "`nResultado: $passedChecks correctas, $failedChecks fallidas."
if ($failedChecks -gt 0) { exit 1 }
exit 0
