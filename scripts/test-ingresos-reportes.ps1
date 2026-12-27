[CmdletBinding()]
param(
    [string]$RepoRoot,
    [string]$SqlServerInstance = "",
    [string]$SqlUser = "",
    [string]$SqlPassword = ""
)

if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
    if ($PSScriptRoot) {
        $RepoRoot = Split-Path -Parent $PSScriptRoot
    }
    if ([string]::IsNullOrWhiteSpace($RepoRoot) -or -not (Test-Path -LiteralPath $RepoRoot)) {
        $RepoRoot = (Get-Location).Path
    }
}
$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path

$ErrorActionPreference = "Continue"
$failedChecks = 0

Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host " Pruebas Automatizadas: Ingresos y Reportes (Issue #3)" -ForegroundColor Cyan
Write-Host " Repository Root: $RepoRoot" -ForegroundColor Cyan
Write-Host "==========================================================" -ForegroundColor Cyan

function Assert-Check {
    param(
        [string]$Name,
        [bool]$Success,
        [string]$Message
    )
    if ($Success) {
        Write-Host "[PASS] $($Name): $Message" -ForegroundColor Green
    } else {
        Write-Host "[FAIL] $($Name): $Message" -ForegroundColor Red
        $script:failedChecks++
    }
}

# ---------------------------------------------------------
# Sección 1: Contratos estáticos de Core, UI y SQL
# ---------------------------------------------------------
Write-Host "`n--- Sección 1: Contratos estáticos de Pagos_conexion, InicioView y SQL ---" -ForegroundColor Yellow

$pagosAgregarPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Pagos_agregar.cs"
$pagosConexionPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Pagos_conexion.cs"
$inicioXamlPath = Join-Path $RepoRoot "Sistema_Gimnasio\InicioView.xaml"
$inicioCsPath = Join-Path $RepoRoot "Sistema_Gimnasio\InicioView.xaml.cs"
$verifySqlPath = Join-Path $RepoRoot "scripts\verify-ingresos-reportes.sql"

$allFilesExist = (Test-Path -LiteralPath $pagosAgregarPath) -and
                 (Test-Path -LiteralPath $pagosConexionPath) -and
                 (Test-Path -LiteralPath $inicioXamlPath) -and
                 (Test-Path -LiteralPath $inicioCsPath) -and
                 (Test-Path -LiteralPath $verifySqlPath)

Assert-Check "Archivos de ingresos y reportes presentes" $allFilesExist `
    $(if ($allFilesExist) { "Pagos_agregar.cs, Pagos_conexion.cs, InicioView.xaml(.cs) y verify-ingresos-reportes.sql existen" } else { "Falta alguno de los archivos esperados" })

if ($allFilesExist) {
    $pagosConexionText = Get-Content -LiteralPath $pagosConexionPath -Raw
    $inicioXamlText = Get-Content -LiteralPath $inicioXamlPath -Raw
    $inicioCsText = Get-Content -LiteralPath $inicioCsPath -Raw

    # 1. Una sola fuente de ingresos: dbo.vw_Ingresos (migración 016: pagos, visitas, productos y ventas canceladas) o, en una
    #    base sin la 016, pagos + visitas con UNION ALL. Protegida contra NULL y con escala DECIMAL(18, 2).
    $esquemaIngresosText = Get-Content -LiteralPath (Join-Path $RepoRoot "database\SistemaGimnasio.sql") -Raw -Encoding UTF8
    $vistaIngresos = [regex]::Match($esquemaIngresosText, '(?s)CREATE OR ALTER VIEW dbo\.vw_Ingresos(.*?)\r?\nGO').Groups[1].Value
    $fuenteUnica = ($pagosConexionText -match 'IngresosSinVentas\s*=\s*\r?\n?\s*"\(SELECT N''MEMBRESIA''[^;]*FROM dbo\.Pagos AS p "\s*\+\s*\r?\n?\s*"UNION ALL SELECT N''VISITA''[^;]*FROM dbo\.Visitas AS v\)"') -and
                   ($pagosConexionText -match 'OBJECT_ID\(N''dbo\.vw_Ingresos'', N''V''\) IS NOT NULL') -and
                   ($vistaIngresos -match 'FROM dbo\.Pagos') -and ($vistaIngresos -match 'FROM dbo\.Visitas') -and
                   ($vistaIngresos -match 'FROM dbo\.Ventas') -and ($vistaIngresos -match 'FROM dbo\.VentasCanceladas') -and ($vistaIngresos -match '-s\.Total')
    Assert-Check "Inicio y Pagos leen una sola fuente de ingresos (dbo.vw_Ingresos o pagos + visitas)" $fuenteUnica `
        $(if ($fuenteUnica) { "dbo.vw_Ingresos suma membresías, visitas y productos y resta las canceladas; sin la 016, Pagos + Visitas" } else { "Falta la fuente única de ingresos en Pagos_conexion.cs o en dbo.vw_Ingresos" })

    $sumaIngresos = $pagosConexionText -match 'SumaIngresos\s*=\s*@"\s*SELECT\s+CAST\s*\(\s*ISNULL\s*\(\s*SUM\s*\(\s*CAST\s*\(\s*i\.Importe\s+AS\s+DECIMAL\s*\(\s*18\s*,\s*2\s*\)\s*\)\s*\)\s*,\s*0\s*\)\s*AS\s+DECIMAL\s*\(\s*18\s*,\s*2\s*\)\s*\)\s*AS\s+Total\s+FROM\s+\{Ingresos\}\s+AS\s+i"'
    $obtenerTotalMatch = [regex]::Match($pagosConexionText, 'public\s+decimal\s+ObtenerTotal\s*\(\)\s*\{([\s\S]*?)return\s+total;')
    $totalUsesIsNull = $sumaIngresos -and $obtenerTotalMatch.Success -and ($obtenerTotalMatch.Groups[1].Value -match 'ConIngresos\s*\(\s*SumaIngresos')
    Assert-Check "ObtenerTotal protege con ISNULL el acumulado" $totalUsesIsNull `
        $(if ($totalUsesIsNull) { "ObtenerTotal suma la fuente única con ISNULL(..., 0)" } else { "ObtenerTotal puede devolver NULL si las tablas están vacías" })

    # 1b. Todas las tarjetas suman la misma fuente con escala DECIMAL(18, 2) (evita truncado SQL decimal(38,2)+decimal(38,2)->decimal(38,1))
    $metodosSumaCombinada = @(
        @{ Nombre = "ObtenerTotal"; Patron = 'public\s+decimal\s+ObtenerTotal\s*\(\)\s*\{([\s\S]*?)return\s+total;' },
        @{ Nombre = "ObtenerTotalDias"; Patron = 'public\s+decimal\s+ObtenerTotalDias\s*\(\s*DateTime\s+fechaReferencia\s*\)\s*\{([\s\S]*?)return\s+total;' },
        @{ Nombre = "ObtenerTotalSemana"; Patron = 'public\s+decimal\s+ObtenerTotalSemana\s*\(\s*DateTime\s+fechaReferencia\s*\)\s*\{([\s\S]*?)return\s+total;' },
        @{ Nombre = "ObtenerTotalMes"; Patron = 'public\s+decimal\s+ObtenerTotalMes\s*\(\s*DateTime\s+fechaReferencia\s*\)\s*\{([\s\S]*?)return\s+total;' },
        @{ Nombre = "ObtenerTotalIngresosRango"; Patron = 'public\s+decimal\s+ObtenerTotalIngresosRango\s*\([^)]*\)\s*\{([\s\S]*?)return\s+total;' }
    )
    $fallosEscala = @()
    foreach ($mInfo in $metodosSumaCombinada) {
        $mMatch = [regex]::Match($pagosConexionText, $mInfo.Patron)
        if (-not $mMatch.Success -or -not ($mMatch.Groups[1].Value -match 'ConIngresos\s*\(\s*SumaIngresos')) { $fallosEscala += $mInfo.Nombre }
    }
    Assert-Check "Sumas de ingresos preservan escala DECIMAL(18, 2) en todas las tarjetas" ($sumaIngresos -and $fallosEscala.Count -eq 0) `
        $(if ($sumaIngresos -and $fallosEscala.Count -eq 0) { "ObtenerTotal, ObtenerTotalDias, ObtenerTotalSemana, ObtenerTotalMes y ObtenerTotalIngresosRango suman la misma fuente en DECIMAL(18, 2)" } else { "Posible pérdida de segundo decimal en: $($fallosEscala -join ', ')" })

    # 2. Sin DATEPART(WEEK ni SET LANGUAGE en Pagos_conexion
    $noDatepartWeek = -not ($pagosConexionText -match 'DATEPART\s*\(\s*WEEK')
    Assert-Check "Pagos_conexion sin DATEPART(WEEK)" $noDatepartWeek `
        $(if ($noDatepartWeek) { "Ninguna consulta depende de DATEPART(WEEK) ni @@DATEFIRST" } else { "Se detectó DATEPART(WEEK) en Pagos_conexion.cs" })

    $noSetLanguage = -not ($pagosConexionText -match 'SET\s+LANGUAGE')
    Assert-Check "Pagos_conexion sin SET LANGUAGE" $noSetLanguage `
        $(if ($noSetLanguage) { "Ninguna consulta muta SET LANGUAGE en la conexión SQL" } else { "Se detectó SET LANGUAGE en Pagos_conexion.cs" })

    # 3. ObtenerTotalSemana usa rango semiabierto Lunes-FinExclusivo igual que el gráfico
    $totalSemanaMatch = [regex]::Match($pagosConexionText, 'public\s+decimal\s+ObtenerTotalSemana\s*\(\s*DateTime\s+fechaReferencia\s*\)\s*\{([\s\S]*?)return\s+total;')
    $semanaAlineada = $totalSemanaMatch.Success -and
                      ($totalSemanaMatch.Groups[1].Value -match 'CalcularSemanaLunesADomingo') -and
                      ($totalSemanaMatch.Groups[1].Value -match '(?:i\.)?Fecha\s*>=\s*@Lunes\s+AND\s+(?:i\.)?Fecha\s*<\s*@FinExclusivo')
    Assert-Check "ObtenerTotalSemana usa el mismo rango [Lunes, FinExclusivo) que el gráfico" $semanaAlineada `
        $(if ($semanaAlineada) { "ObtenerTotalSemana comparte CalcularSemanaLunesADomingo y rango semiabierto" } else { "ObtenerTotalSemana no usa el rango semiabierto compartido" })

    # 4. ObtenerPagosPorSemanaDelMesActual incluye Pagos + Visitas
    $semanasMesMatch = [regex]::Match($pagosConexionText, 'ObtenerPagosPorSemanaDelMesActual\s*\(\s*DateTime\s+fechaReferencia\s*\)\s*\{([\s\S]*?)return\s+lista;')
    $semanasMesIncluyeVisitas = $semanasMesMatch.Success -and
                                ($semanasMesMatch.Groups[1].Value -match 'ConIngresos\s*\(') -and
                                ($semanasMesMatch.Groups[1].Value -match 'FROM\s+\{Ingresos\}\s+AS\s+i')
    Assert-Check "ObtenerPagosPorSemanaDelMesActual incluye Pagos y Visitas" $semanasMesIncluyeVisitas `
        $(if ($semanasMesIncluyeVisitas) { "El gráfico semanal del mes lee la fuente única de ingresos (Pagos, Visitas y productos)" } else { "ObtenerPagosPorSemanaDelMesActual omite Visitas" })

    # 5. ObtenerPagosPorMesDeCadaAnio lee TotalGeneral (no columna 2 / solo pagos)
    $mensualAnualMatch = [regex]::Match($pagosConexionText, 'ObtenerPagosPorMesDeCadaAnio\s*\(\)\s*\{([\s\S]*?)return\s+lista;')
    $mensualLeeTotalGeneral = $mensualAnualMatch.Success -and
                              ($mensualAnualMatch.Groups[1].Value -match 'reader\["TotalGeneral"\]') -and
                              (-not ($mensualAnualMatch.Groups[1].Value -match 'GetDecimal\s*\(\s*2\s*\)'))
    Assert-Check "ObtenerPagosPorMesDeCadaAnio lee TotalGeneral" $mensualLeeTotalGeneral `
        $(if ($mensualLeeTotalGeneral) { "Lee TotalGeneral (Pagos + Visitas) por nombre de columna" } else { "ObtenerPagosPorMesDeCadaAnio sigue leyendo índice erróneo" })

    # 6. Menor de #20: planes retirados sin socios activos no ensucian el reporte de activos
    $activosMatch = [regex]::Match($pagosConexionText, 'ObtenerReporteMembresiasActivos\s*\(\)\s*\{([\s\S]*?)return\s+lista;')
    $esperadoMatch = [regex]::Match($pagosConexionText, 'ObtenerTotalEsperadoPagado\s*\(\)\s*\{([\s\S]*?)return\s+total;')
    $filtraRetiradosSinActividad = $activosMatch.Success -and $esperadoMatch.Success -and
                                   ($activosMatch.Groups[1].Value -match 'HAVING\s+m\.activa\s*=\s*1\s+OR\s+COUNT\s*\(\s*DISTINCT\s+u\.Id\s*\)\s*>\s*0') -and
                                   ($esperadoMatch.Groups[1].Value -match 'HAVING\s+m\.activa\s*=\s*1\s+OR\s+COUNT\s*\(\s*DISTINCT\s+u\.Id\s*\)\s*>\s*0') -and
                                   ($esperadoMatch.Groups[1].Value -match 'ISNULL\s*\(\s*SUM\s*\(\s*TotalEsperado\s*\)\s*,\s*0\s*\)')
    Assert-Check "Planes retirados sin socios activos excluidos de reporte activos y total esperado" $filtraRetiradosSinActividad `
        $(if ($filtraRetiradosSinActividad) { "Ambas consultas aplican HAVING m.activa = 1 OR COUNT(DISTINCT u.Id) > 0" } else { "Falta filtro contable de planes retirados sin actividad" })

    # 7. Reportes históricos de ingresos NO filtran m.activa = 1
    $histMatch = [regex]::Match($pagosConexionText, 'ReportePagosConNombreMembresia[\s\S]*?return\s+lista;')
    $histConservaRetirados = $histMatch.Success -and (-not ($histMatch.Value -match 'activa\s*=\s*1'))
    Assert-Check "ReportePagosConNombreMembresia conserva ingresos históricos de planes retirados" $histConservaRetirados `
        $(if ($histConservaRetirados) { "Los pagos históricos de planes retirados siguen contabilizándose" } else { "ReportePagosConNombreMembresia filtra indebidamente activa = 1" })

    # 8. Seam de cadena de conexión en Pagos_conexion
    $hasConnSeam = $pagosConexionText -match 'public\s+Pagos_conexion\s*\(\s*string\s+\w+\s*\)'
    Assert-Check "Pagos_conexion expone constructor seam con connectionString" $hasConnSeam `
        $(if ($hasConnSeam) { "Constructor Pagos_conexion(string) disponible para pruebas aisladas" } else { "Falta constructor Pagos_conexion(string)" })

    # 9. InicioView usa única fechaReferencia y proyección insensible a mayúsculas
    $inicioConsistente = ($inicioCsText -match 'public\s+void\s+CargarTablero\s*\(\s*DateTime\s+fechaReferencia\s*\)') -and
                         ($inicioCsText -match 'ReportesPeriodoCalculador\.ProyectarMontosSemanaActual') -and
                         ($inicioCsText -match 'ReportesPeriodoCalculador\.NombresDiasSemana')
    Assert-Check "InicioView comparte fechaReferencia y proyecta días vía ReportesPeriodoCalculador" $inicioConsistente `
        $(if ($inicioConsistente) { "InicioView alinea tarjetas y gráficos bajo una sola fecha de referencia" } else { "InicioView no centraliza fechaReferencia o proyección semanal" })

    # 10. InicioView.xaml es XML válido con ShowLabels="True"
    $xamlValid = $false
    try {
        [xml]$null = $inicioXamlText
        $xamlValid = ($inicioXamlText -match 'ShowLabels="True"')
    } catch {
        $xamlValid = $false
    }
    Assert-Check "InicioView.xaml bien formado y con etiquetas de ejes visibles" $xamlValid `
        $(if ($xamlValid) { "InicioView.xaml parsea como XML válido con ShowLabels=True" } else { "InicioView.xaml inválido o sin etiquetas visibles" })

    # 11. verify-ingresos-reportes.sql es UTF-8 estricto sin bytes NUL
    $sqlBytes = [System.IO.File]::ReadAllBytes($verifySqlPath)
    $hasNul = $sqlBytes -contains 0
    $utf8Ok = $true
    try {
        $utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
        [void]$utf8Strict.GetString($sqlBytes)
    } catch {
        $utf8Ok = $false
    }
    Assert-Check "verify-ingresos-reportes.sql UTF-8 estricto sin bytes NUL" ((-not $hasNul) -and $utf8Ok) `
        $(if ((-not $hasNul) -and $utf8Ok) { "Script SQL en UTF-8 estricto sin bytes NUL" } else { "Problema de codificación en verify-ingresos-reportes.sql" })

    # 12. verify-ingresos-reportes.sql valida centavos significativos (45.57 y 0.01) y escala 2
    $verifySqlText = Get-Content -LiteralPath $verifySqlPath -Raw
    $cubreCentavos = ($verifySqlText -match '45\.57') -and ($verifySqlText -match '0\.01') -and ($verifySqlText -match '45\.58') -and ($verifySqlText -match "SQL_VARIANT_PROPERTY\s*\([^)]*,\s*'Scale'\)")
    Assert-Check "verify-ingresos-reportes.sql valida preservación del segundo decimal (45.57 y 0.01)" $cubreCentavos `
        $(if ($cubreCentavos) { "Escenario 3 comprueba 45.57, 0.01, 45.58 y SQL_VARIANT_PROPERTY Scale = 2" } else { "Falta cobertura de centavos significativos en verify-ingresos-reportes.sql" })
}

# ---------------------------------------------------------
# Sección 2: Pruebas unitarias compiladas en fresco vía Roslyn csc.exe
# ---------------------------------------------------------
Write-Host "`n--- Sección 2: Pruebas unitarias de ReportesPeriodoCalculador (Roslyn csc.exe) ---" -ForegroundColor Yellow

function Find-RoslynCsc {
    if (-not [string]::IsNullOrWhiteSpace($env:ROSLYN_CSC_PATH) -and (Test-Path -LiteralPath $env:ROSLYN_CSC_PATH)) {
        return $env:ROSLYN_CSC_PATH
    }

    $vsWhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
    if (Test-Path -LiteralPath $vsWhere) {
        $installPaths = & $vsWhere -all -products * -requires Microsoft.Component.MSBuild -property installationPath 2>$null
        foreach ($path in $installPaths) {
            if ([string]::IsNullOrWhiteSpace($path)) { continue }
            $candidate = Join-Path $path "MSBuild\Current\Bin\Roslyn\csc.exe"
            if (Test-Path -LiteralPath $candidate) { return $candidate }
        }
    }

    $candidates = @(
        "${env:ProgramFiles}\Microsoft Visual Studio\18\Enterprise\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles}\Microsoft Visual Studio\18\Professional\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles}\Microsoft Visual Studio\18\Community\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles(x86)}\Microsoft Visual Studio\18\BuildTools\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles}\Microsoft Visual Studio\2022\Enterprise\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles}\Microsoft Visual Studio\2022\Professional\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles}\Microsoft Visual Studio\2022\Community\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles(x86)}\Microsoft Visual Studio\2022\BuildTools\MSBuild\Current\Bin\Roslyn\csc.exe"
    )
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }

    $cmd = Get-Command "csc.exe" -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }

    return $null
}

$cscExe = Find-RoslynCsc
if (-not $cscExe) {
    Assert-Check "Compilación en fresco con Roslyn csc.exe" $false "No se encontró csc.exe en Visual Studio/BuildTools ni en PATH"
} else {
    $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("IngresosTests_" + [System.Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
    $harnessPath = Join-Path $tempDir "IngresosTestHarness.cs"
    $tempDll = Join-Path $tempDir "IngresosTests.dll"

    $harnessCode = @'
using System;
using System.Collections.Generic;
using System.Linq;
using Gym_System.Core;

namespace Gym_System.Tests
{
    public static class IngresosSuiteRunner
    {
        public static List<string> EjecutarPruebasUnitarias()
        {
            List<string> fallos = new List<string>();

            // 1. Convención de inicio de semana = Lunes
            if (ReportesPeriodoCalculador.PrimerDiaSemana != DayOfWeek.Monday)
            {
                fallos.Add("PrimerDiaSemana debe ser DayOfWeek.Monday.");
            }

            // 2. Fin de día: intervalo semiabierto [00:00:00.000, día siguiente 00:00:00.000)
            var rangoDia = ReportesPeriodoCalculador.CalcularRangoDia(new DateTime(2025, 12, 31, 23, 59, 59));
            if (rangoDia.Inicio != new DateTime(2025, 12, 31, 0, 0, 0) ||
                rangoDia.FinExclusivo != new DateTime(2026, 1, 1, 0, 0, 0))
            {
                fallos.Add("CalcularRangoDia no produjo el intervalo semiabierto esperado para 2025-12-31.");
            }

            // 3. Semana Lunes-Domingo cruzando de año (Lun 2025-12-29 a Dom 2026-01-04)
            DateTime[] diasSemanaCruce = new[]
            {
                new DateTime(2025, 12, 29, 0, 0, 0),
                new DateTime(2025, 12, 30, 12, 0, 0),
                new DateTime(2025, 12, 31, 23, 59, 59),
                new DateTime(2026, 1, 1, 0, 0, 0),
                new DateTime(2026, 1, 2, 15, 30, 0),
                new DateTime(2026, 1, 3, 20, 0, 0),
                new DateTime(2026, 1, 4, 23, 59, 59)
            };

            foreach (DateTime fecha in diasSemanaCruce)
            {
                var sem = ReportesPeriodoCalculador.CalcularSemanaLunesADomingo(fecha);
                if (sem.Lunes != new DateTime(2025, 12, 29) ||
                    sem.Domingo != new DateTime(2026, 1, 4) ||
                    sem.FinExclusivo != new DateTime(2026, 1, 5))
                {
                    fallos.Add("Cruce de año incorrecto para fecha " + fecha.ToString("yyyy-MM-dd HH:mm:ss"));
                }
            }

            // Lunes siguiente arranca nueva semana
            var semSiguiente = ReportesPeriodoCalculador.CalcularSemanaLunesADomingo(new DateTime(2026, 1, 5));
            if (semSiguiente.Lunes != new DateTime(2026, 1, 5) ||
                semSiguiente.Domingo != new DateTime(2026, 1, 11) ||
                semSiguiente.FinExclusivo != new DateTime(2026, 1, 12))
            {
                fallos.Add("Semana siguiente (2026-01-05) calculada incorrectamente.");
            }

            // 4. Año bisiesto (2024-02-29)
            var semBisiesto = ReportesPeriodoCalculador.CalcularSemanaLunesADomingo(new DateTime(2024, 2, 29));
            if (semBisiesto.Lunes != new DateTime(2024, 2, 26) ||
                semBisiesto.Domingo != new DateTime(2024, 3, 3) ||
                semBisiesto.FinExclusivo != new DateTime(2024, 3, 4))
            {
                fallos.Add("Semana en año bisiesto (2024-02-29) calculada incorrectamente.");
            }

            var mesBisiesto = ReportesPeriodoCalculador.CalcularRangoMes(new DateTime(2024, 2, 15));
            if (mesBisiesto.InicioMes != new DateTime(2024, 2, 1) ||
                mesBisiesto.UltimoDiaMes != new DateTime(2024, 2, 29) ||
                mesBisiesto.FinExclusivo != new DateTime(2024, 3, 1))
            {
                fallos.Add("Rango mensual en febrero bisiesto (2024-02) incorrecto.");
            }

            // 5. Semanas del mes: partición continua sin huecos ni solapes (Enero 2026 y Febrero 2026)
            var semanasEne2026 = ReportesPeriodoCalculador.CalcularSemanasDelMes(new DateTime(2026, 1, 15));
            if (semanasEne2026.Count != 5 ||
                semanasEne2026[0].LunesSemana != new DateTime(2025, 12, 29) ||
                semanasEne2026[0].InicioVisible != new DateTime(2026, 1, 1) ||
                semanasEne2026[0].FinVisible != new DateTime(2026, 1, 4) ||
                semanasEne2026[4].InicioVisible != new DateTime(2026, 1, 26) ||
                semanasEne2026[4].FinVisible != new DateTime(2026, 1, 31))
            {
                fallos.Add("Partición semanal de Enero 2026 incorrecta.");
            }

            var semanasFeb2026 = ReportesPeriodoCalculador.CalcularSemanasDelMes(new DateTime(2026, 2, 1));
            if (semanasFeb2026.Count != 5 ||
                semanasFeb2026[0].InicioVisible != new DateTime(2026, 2, 1) ||
                semanasFeb2026[0].FinVisible != new DateTime(2026, 2, 1) ||
                semanasFeb2026[4].InicioVisible != new DateTime(2026, 2, 23) ||
                semanasFeb2026[4].FinVisible != new DateTime(2026, 2, 28))
            {
                fallos.Add("Partición semanal de Febrero 2026 (mes que inicia en domingo) incorrecta.");
            }

            // 6. Proyección semanal de gráfico: insensible a mayúsculas, suma exacta y base vacía = 7 ceros
            decimal[] vacio = ReportesPeriodoCalculador.ProyectarMontosSemanaActual(new List<(string, decimal)>());
            if (vacio.Length != 7 || vacio.Sum() != 0m)
            {
                fallos.Add("ProyectarMontosSemanaActual con entrada vacía debe devolver 7 ceros.");
            }

            var muestraMixta = new List<(string Dia, decimal Total)>
            {
                ("lunes", 400.00m),
                ("MIÉRCOLES", 410.00m),
                ("Jueves", 300.00m),
                ("domingo", 70.00m)
            };
            decimal[] proyectado = ReportesPeriodoCalculador.ProyectarMontosSemanaActual(muestraMixta);
            if (proyectado.Length != 7 ||
                proyectado[0] != 400.00m ||
                proyectado[1] != 0m ||
                proyectado[2] != 410.00m ||
                proyectado[3] != 300.00m ||
                proyectado[4] != 0m ||
                proyectado[5] != 0m ||
                proyectado[6] != 70.00m ||
                proyectado.Sum() != 1180.00m)
            {
                fallos.Add("ProyectarMontosSemanaActual falló en mapeo de días o suma total (esperado 1180.00).");
            }

            // 7. Nombres de días consistentes con fechas reales
            if (ReportesPeriodoCalculador.ObtenerNombreDiaSemana(new DateTime(2025, 12, 29)) != "Lunes" ||
                ReportesPeriodoCalculador.ObtenerNombreDiaSemana(new DateTime(2026, 1, 1)) != "Jueves" ||
                ReportesPeriodoCalculador.ObtenerNombreDiaSemana(new DateTime(2026, 1, 4)) != "Domingo")
            {
                fallos.Add("ObtenerNombreDiaSemana no devolvió los nombres esperados para Lunes/Jueves/Domingo.");
            }

            // 8. Constructor seam rechaza cadena vacía
            bool lanzoArgEx = false;
            try
            {
                var _ = new Pagos_conexion("   ");
            }
            catch (ArgumentException)
            {
                lanzoArgEx = true;
            }
            if (!lanzoArgEx)
            {
                fallos.Add("Pagos_conexion(string) debe lanzar ArgumentException con cadena vacía.");
            }

            return fallos;
        }
    }
}
'@

    try {
        [System.IO.File]::WriteAllText($harnessPath, $harnessCode, (New-Object System.Text.UTF8Encoding($false)))
        $seguridadDir = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Seguridad"
        $segFiles = @()
        if (Test-Path -LiteralPath $seguridadDir) {
            $segFiles = Get-ChildItem -LiteralPath $seguridadDir -Filter "*.cs" -File | ForEach-Object { $_.FullName }
        }
        $cscArgs = @("/nologo", "/target:library", "/r:System.dll", "/r:System.Core.dll", "/r:System.Data.dll", "/r:System.Configuration.dll", "/r:System.Xml.dll", "/out:$tempDll", "$pagosAgregarPath", "$pagosConexionPath", "$harnessPath") + $segFiles
        $compileOutput = & $cscExe @cscArgs 2>&1

        if (Test-Path -LiteralPath $tempDll) {
            Assert-Check "Compilación Roslyn de Pagos_conexion + harness" $true "Compilado en fresco sin errores ($cscExe)"
            $asmBytes = [System.IO.File]::ReadAllBytes($tempDll)
            $asm = [System.Reflection.Assembly]::Load($asmBytes)
            $runnerType = $asm.GetType("Gym_System.Tests.IngresosSuiteRunner")
            $method = $runnerType.GetMethod("EjecutarPruebasUnitarias")
            $fallos = $method.Invoke($null, @())

            if ($fallos.Count -eq 0) {
                Assert-Check "Pruebas unitarias ReportesPeriodoCalculador (8 casos)" $true "Todos los casos de calendario, cruce de año, fin de día y proyección semanal pasaron"
            } else {
                Assert-Check "Pruebas unitarias ReportesPeriodoCalculador" $false ($fallos -join " | ")
            }
        } else {
            Assert-Check "Compilación Roslyn de Pagos_conexion + harness" $false "Error compilando: $($compileOutput -join '; ')"
        }
    } catch {
        Assert-Check "Ejecución de pruebas unitarias Roslyn" $false $_.Exception.Message
    } finally {
        if (Test-Path -LiteralPath $tempDir) {
            Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

# ---------------------------------------------------------
# Sección 3: Verificación opcional en vivo contra SQL Server (sqlcmd)
# ---------------------------------------------------------
if (-not [string]::IsNullOrWhiteSpace($SqlServerInstance)) {
    Write-Host "`n--- Sección 3: Verificación SQL Server aislada vía sqlcmd ---" -ForegroundColor Yellow
    $sqlcmd = Get-Command sqlcmd -ErrorAction SilentlyContinue
    if ($null -eq $sqlcmd) {
        Assert-Check "sqlcmd disponible para verificación SQL" $false "sqlcmd no encontrado en PATH"
    } else {
        Push-Location $RepoRoot
        try {
            $argsList = @("-S", $SqlServerInstance, "-b", "-i", $verifySqlPath)
            if (-not [string]::IsNullOrWhiteSpace($SqlUser)) {
                $argsList += @("-U", $SqlUser, "-P", $SqlPassword, "-C")
            } else {
                $argsList += @("-E")
            }
            $sqlOutput = & $sqlcmd.Source @argsList 2>&1
            $sqlExit = $LASTEXITCODE
            $sqlOutput | ForEach-Object { Write-Host $_ }
            Assert-Check "Verificación SQL Server en vivo (verify-ingresos-reportes.sql)" ($sqlExit -eq 0) `
                $(if ($sqlExit -eq 0) { "6/6 escenarios SQL Server pasaron" } else { "sqlcmd terminó con código $sqlExit" })
        } finally {
            Pop-Location
        }
    }
}

Write-Host "`n==========================================================" -ForegroundColor Cyan
if ($failedChecks -eq 0) {
    Write-Host " Issue #3 Validation: ALL CHECKS PASSED (0 failures)" -ForegroundColor Green
    Write-Host "==========================================================" -ForegroundColor Cyan
    exit 0
} else {
    Write-Host " Issue #3 Validation: $failedChecks CHECK(S) FAILED" -ForegroundColor Red
    Write-Host "==========================================================" -ForegroundColor Cyan
    exit 1
}
