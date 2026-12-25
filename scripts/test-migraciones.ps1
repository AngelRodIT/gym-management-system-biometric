[CmdletBinding()]
param(
    [string]$RepoRoot,
    [string]$SqlServerInstance = "",
    [switch]$RequireSql
)

# Aviso de migraciones pendientes al iniciar sesión (#92). La parte estática no necesita compilar ni SQL Server. La parte SQL
# aplica las migraciones de una en una sobre bases aisladas y, tras cada una, exige que la aplicación avise exactamente de las
# que siguen faltando, como administrador y con un login limitado a rl_GymAppRuntime. Usa Gym_System.Core.dll de Release.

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
Assert-Check "El aviso se consulta en segundo plano al iniciar sesión" (
    ($principal -match 'ActualizarAvisoMigraciones\(\);') -and ($principal -match 'Task\.Run\(\(\) => new ComprobacionMigraciones\(\)\.Comprobar\(\)\)'))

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
using Gym_System.Core;

public static class Prueba
{
    private const BindingFlags Todo = BindingFlags.Instance | BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic;
    private static string _servidor, _raiz, _sufijo;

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
        return "faltan=[" + string.Join(",", r.Faltan) + "] sin acceso=[" + string.Join(",", r.SinAcceso) + "] no comprobables=[" + NoComprobables(r) + "]";
    }

    private static bool Exacto(ResultadoMigraciones r, IEnumerable<string> faltan)
    {
        return r.Faltan.SequenceEqual(faltan) && r.SinAcceso.Count == 0 && NoComprobables(r) == "";
    }

    // Migraciones que el diagnóstico del instalador da por ausentes, con su propia consulta.
    private static Dictionary<string, bool> Diagnostico(string bd)
    {
        string consulta = Regex.Match(Leer("scripts", "GymPackage.Common.psm1"), "CommandText = @\"\\r?\\n(SELECT DB_NAME\\(\\).*?)\\r?\\n\"@", RegexOptions.Singleline).Groups[1].Value;
        var estados = new Dictionary<string, bool>();
        using (var c = new SqlConnection(Cadena(bd)))
        {
            c.Open();
            using (var k = new SqlCommand(consulta, c))
            using (SqlDataReader lector = k.ExecuteReader())
            {
                lector.Read();
                for (int i = 0; i < lector.FieldCount; i++)
                    if (lector.GetName(i).StartsWith("migracion", StringComparison.Ordinal)) estados[lector.GetName(i).Substring(9)] = Convert.ToInt32(lector.GetValue(i)) == 1;
            }
        }
        return estados;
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
        _servidor = args[0]; _raiz = args[1];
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
                Comprobar("Base " + hasta + ", rl_GymAppRuntime", Exacto(rol, pendientes), Resumen(rol));
            }

            Dictionary<string, bool> diagnostico = Diagnostico(bd);
            string distintas = string.Join(",", diagnostico.Where(d => d.Value == admin.Faltan.Contains(d.Key)).Select(d => d.Key));
            Comprobar("Base " + hasta + ", mismo criterio que el diagnóstico del instalador", diagnostico.Count >= 8 && distintas == "", "comparadas=" + diagnostico.Count + ", distintas=[" + distintas + "]");

            if (n == 6)
            {
                Comprobar("Una base en la 006 avisa de que no se pueden registrar huellas", admin.HayAviso && admin.Titulo.Contains("011") && admin.Detalle.Contains("011 · Huellas: no se pueden registrar"), admin.Titulo + " " + admin.Detalle);
            }
        }

        Stopwatch reloj = Stopwatch.StartNew();
        ResultadoMigraciones completa = Resultado(bd, app);
        Comprobar("Base al día: sin aviso y en poco tiempo", !completa.HayAviso && completa.Titulo == "" && completa.Detalle == "" && reloj.ElapsedMilliseconds < 3000, reloj.ElapsedMilliseconds + " ms");

        // Existe, pero la aplicación perdió el permiso: no se anuncia como migración que falta.
        Lotes(bd, "REVOKE EXECUTE ON dbo.usp_Limpieza_Respaldar FROM [rl_GymAppRuntime]; REVOKE SELECT ON dbo.VersionHuellas FROM [rl_GymAppRuntime];");
        ResultadoMigraciones sinPermiso = Resultado(bd, app);
        Comprobar("Un objeto sin permiso no se confunde con una migración ausente", sinPermiso.Faltan.Count == 0 && string.Join(",", sinPermiso.SinAcceso) == "011,013" && sinPermiso.Titulo.Contains("permiso"), Resumen(sinPermiso));

        Lotes(bd, "CREATE USER [" + suelto + "] FOR LOGIN [" + suelto + "];");
        ResultadoMigraciones nada = Resultado(bd, suelto);
        Comprobar("Una cuenta sin ningún permiso no anuncia migraciones ausentes", nada.Faltan.Count == 0 && nada.SinAcceso.Count > 0 && NoComprobables(nada) == "009,012", Resumen(nada));

        // La instalación nueva no pasa por las migraciones. En solo lectura, cualquier escritura fallaría.
        string nueva = CrearBase("nueva", Leer("database", "SistemaGimnasio.sql"));
        Lotes(nueva, privilegios);
        Lotes("master", "ALTER DATABASE [" + nueva + "] SET READ_ONLY WITH ROLLBACK IMMEDIATE;");
        ResultadoMigraciones inicial = Resultado(nueva, app);
        Comprobar("Instalación nueva con database/SistemaGimnasio.sql, en solo lectura: sin aviso", Exacto(inicial, new string[0]), Resumen(inicial));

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
        $lineas = @(& $exe "Data Source=$SqlServerInstance;Integrated Security=True;Connect Timeout=30" $RepoRoot)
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
