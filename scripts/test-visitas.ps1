[CmdletBinding()]
param(
    [string]$RepoRoot,
    [string]$SqlServerInstance = "",
    [string]$DatabaseName = "",
    [switch]$RequireSql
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
Write-Host " Pruebas Automatizadas: Cobro de Visitas (Issue #5)" -ForegroundColor Cyan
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
# 1. Validación estática de VisitasView y capa Core
# ---------------------------------------------------------
Write-Host "`n--- Sección 1: Contratos estáticos de UI y Core ---" -ForegroundColor Yellow

$visitasAgregarPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Visitas_agregar.cs"
$visitasConexionPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Visitas_conexion.cs"
$visitasViewXamlPath = Join-Path $RepoRoot "Sistema_Gimnasio\VisitasView.xaml"
$visitasViewCsPath = Join-Path $RepoRoot "Sistema_Gimnasio\VisitasView.xaml.cs"

$allFilesExist = (Test-Path -LiteralPath $visitasAgregarPath) -and
                 (Test-Path -LiteralPath $visitasConexionPath) -and
                 (Test-Path -LiteralPath $visitasViewXamlPath) -and
                 (Test-Path -LiteralPath $visitasViewCsPath)

Assert-Check "Archivos de visitas presentes" $allFilesExist `
    $(if ($allFilesExist) { "Visitas_agregar.cs, Visitas_conexion.cs, VisitasView.xaml y VisitasView.xaml.cs existen" } else { "Falta alguno de los archivos esperados de visitas" })

if ($allFilesExist) {
    $agregarText = Get-Content -LiteralPath $visitasAgregarPath -Raw
    $conexionText = Get-Content -LiteralPath $visitasConexionPath -Raw
    $viewXamlText = Get-Content -LiteralPath $visitasViewXamlPath -Raw
    $viewCsText = Get-Content -LiteralPath $visitasViewCsPath -Raw

    $noDirectConvert = -not ($viewCsText -match 'Convert\.ToDecimal\s*\(')
    Assert-Check "VisitasView sin Convert.ToDecimal directo" $noDirectConvert `
        $(if ($noDirectConvert) { "VisitasView.xaml.cs no convierte txtPrecio directamente con Convert.ToDecimal" } else { "Se detectó Convert.ToDecimal directo en VisitasView.xaml.cs" })

    $usesServicio = $viewCsText -match 'VisitasCobroServicio' -and $viewCsText -match 'RegistrarCobro\s*\('
    Assert-Check "VisitasView delega en VisitasCobroServicio" $usesServicio `
        $(if ($usesServicio) { "VisitasView delega validación y persistencia en VisitasCobroServicio" } else { "VisitasView no invoca VisitasCobroServicio.RegistrarCobro" })

    $hasInlineErrors = ($viewXamlText -match 'x:Name="txtErrorNombre"') -and
                       ($viewXamlText -match 'x:Name="txtErrorPrecio"') -and
                       ($viewXamlText -match 'x:Name="txtErrorFecha"') -and
                       ($viewXamlText -match 'x:Name="borderEstadoFormulario"') -and
                       ($viewXamlText -match 'x:Name="txtEstadoFormulario"')
    Assert-Check "VisitasView define mensajes inline por campo y estado" $hasInlineErrors `
        $(if ($hasInlineErrors) { "Se encontraron los TextBlock inline para Nombre, Precio, Fecha y el banner de estado" } else { "Faltan controles inline de error/estado en VisitasView.xaml" })

    $hasMxnFormatInXaml = ($viewXamlText -match 'xml:lang="es-MX"') -and
                          ($viewXamlText -match 'StringFormat=C2,\s*ConverterCulture=es-MX') -and
                          ($viewXamlText -match 'StringFormat=dd/MM/yyyy,\s*ConverterCulture=es-MX')
    Assert-Check "VisitasView aplica moneda MXN y formato regional es-MX" $hasMxnFormatInXaml `
        $(if ($hasMxnFormatInXaml) { "VisitasView.xaml configura es-MX, formato C2 y fecha dd/MM/yyyy" } else { "Falta configuración de cultura es-MX o formatos en VisitasView.xaml" })

    $noUiInCore = -not (($agregarText + "`n" + $conexionText) -match '\bMessageBox\b|System\.Windows\.Forms')
    Assert-Check "Core de visitas sin MessageBox ni WinForms" $noUiInCore `
        $(if ($noUiInCore) { "Visitas_agregar.cs y Visitas_conexion.cs están desacoplados de UI" } else { "Se detectó acoplamiento a UI en Core de visitas" })

    $conexionHardened = ($conexionText -match 'VisitasValidador\.ValidarVisita') -and
                        ($conexionText -match 'filasAfectadas\s*<=\s*0') -and
                        ($conexionText -match 'SqlDbType\.Decimal') -and
                        ($conexionText -match '<\s*@FinMesExclusivo')
    Assert-Check "Visitas_conexion valida, tipa parámetros y usa rango semiabierto" $conexionHardened `
        $(if ($conexionHardened) { "Visitas_conexion valida antes de SQL, usa parámetros tipados, verifica filas afectadas y aplica < @FinMesExclusivo" } else { "Falta alguna salvaguarda en Visitas_conexion.cs" })
}

# ---------------------------------------------------------
# 2. Pruebas unitarias y de seams compiladas en fresco vía csc.exe
# ---------------------------------------------------------
Write-Host "`n--- Sección 2: Pruebas unitarias y seams de validación/cobro ---" -ForegroundColor Yellow

function Find-RoslynCsc {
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
$compiledAssembly = $null

if (-not $cscExe) {
    Assert-Check "Compilación en fresco con Roslyn csc.exe" $false "No se encontró csc.exe en Visual Studio/BuildTools ni en PATH"
} else {
    $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("VisitasTests_" + [System.Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
    $harnessPath = Join-Path $tempDir "VisitasTestHarness.cs"
    $tempDll = Join-Path $tempDir "VisitasTests.dll"

    $harnessCode = @'
using System;
using System.Collections.Generic;
using Gym_System.Core;

namespace Gym_System.Tests
{
    public sealed class RepositorioVisitasFalso : IRepositorioVisitas
    {
        public int Invocaciones { get; private set; }
        public List<Visitas_agregar> Registradas { get; } = new List<Visitas_agregar>();
        public Exception ErrorSimulado { get; set; }

        public void InsertarVisita(Visitas_agregar visita)
        {
            Invocaciones++;
            if (ErrorSimulado != null)
            {
                throw ErrorSimulado;
            }
            Registradas.Add(visita);
        }
    }

    public sealed class RepositorioAuditoriaNoOp : IRepositorioAuditoria
    {
        public long Insertar(EventoAuditoria evento) { return 1L; }
        public List<EventoAuditoria> Consultar(DateTime? desdeUtc, DateTime? hastaUtc, string categoria, string trimestre, bool incluirArchivados, int limite) { return new List<EventoAuditoria>(); }
        public List<ResumenTrimestreAuditoria> ObtenerResumenTrimestral() { return new List<ResumenTrimestreAuditoria>(); }
        public int MarcarTrimestreArchivado(string trimestre, long adminOperadorId, DateTime archivadoUtc) { return 0; }
    }

    public static class VisitasSuiteRunner
    {
        public static List<string> EjecutarPruebasUnitarias()
        {
            Auditoria.ConfigurarRepositorio(new RepositorioAuditoriaNoOp());
            OperadorAutenticado recepPrueba = new OperadorAutenticado(
                1L,
                "recep.visitas.test",
                "Recepcion Pruebas Visitas",
                RolOperador.Recepcion,
                DateTime.UtcNow);
            using (SesionOperador.UsarContextoTemporal(recepPrueba))
            {
                try
                {
                    return EjecutarPruebasUnitariasInterno();
                }
                finally
                {
                    Auditoria.RestablecerRepositorioPorDefecto();
                }
            }
        }

        private static List<string> EjecutarPruebasUnitariasInterno()
        {
            List<string> fallos = new List<string>();
            DateTime fechaValida = new DateTime(2026, 7, 23);

            // 1. Precio vacío -> error junto al campo, sin escribir en repositorio
            VerificarRechazo(fallos, "Precio vacío", "Visitante Prueba", "", fechaValida, false, exigirPrecio: true);
            VerificarRechazo(fallos, "Precio solo espacios", "Visitante Prueba", "   ", fechaValida, false, exigirPrecio: true);

            // 2. Formato inválido -> error junto al campo, sin escribir en repositorio
            string[] formatosInvalidos = new[] { "abc", "50,50", "1,23,456", "50..00", "50.", ".50", "50.123", "$", "50 pesos", "+50", "100000000.00" };
            foreach (string invalido in formatosInvalidos)
            {
                VerificarRechazo(fallos, "Formato inválido (" + invalido + ")", "Visitante Prueba", invalido, fechaValida, false, exigirPrecio: true);
            }

            // 3. Importe negativo -> error de importe negativo junto al campo, sin escribir en repositorio
            string[] negativos = new[] { "-1", "-50.00", "-$25.50", "$-10", "-0.01", "-0" };
            foreach (string neg in negativos)
            {
                RepositorioVisitasFalso repoNeg = new RepositorioVisitasFalso();
                VisitasCobroServicio svcNeg = new VisitasCobroServicio(repoNeg);
                VisitasCobroResultado resNeg = svcNeg.RegistrarCobro("Visitante Prueba", neg, fechaValida, false);
                if (resNeg.Exito || resNeg.PersistenciaEjecutada || !resNeg.ConservarFormulario ||
                    repoNeg.Invocaciones != 0 || resNeg.MensajeConfirmacion != null ||
                    string.IsNullOrWhiteSpace(resNeg.Validacion.ErrorPrecio) ||
                    resNeg.Validacion.ErrorPrecio.IndexOf("negativo", StringComparison.OrdinalIgnoreCase) < 0)
                {
                    fallos.Add("Importe negativo (" + neg + ") no produjo el rechazo esperado.");
                }
            }

            // 4. Fecha faltante, texto de fecha inválido y fecha fuera de rango SQL DATETIME
            VerificarRechazo(fallos, "Fecha faltante (null)", "Visitante Prueba", "50.00", null, false, exigirFecha: true);
            VerificarRechazo(fallos, "Fecha texto inválido", "Visitante Prueba", "50.00", fechaValida, true, exigirFecha: true);
            VerificarRechazo(fallos, "Fecha anterior a 1753", "Visitante Prueba", "50.00", new DateTime(1700, 1, 1), false, exigirFecha: true);

            // 5. Nombre vacío o mayor a 100 caracteres
            VerificarRechazo(fallos, "Nombre vacío", "   ", "50.00", fechaValida, false, exigirNombre: true);
            VerificarRechazo(fallos, "Nombre > 100 chars", new string('A', 101), "50.00", fechaValida, false, exigirNombre: true);

            // 6. Múltiples errores simultáneos
            {
                RepositorioVisitasFalso repo = new RepositorioVisitasFalso();
                VisitasCobroServicio svc = new VisitasCobroServicio(repo);
                VisitasCobroResultado res = svc.RegistrarCobro("", "abc", null, false);
                if (res.Exito || repo.Invocaciones != 0 ||
                    string.IsNullOrWhiteSpace(res.Validacion.ErrorNombre) ||
                    string.IsNullOrWhiteSpace(res.Validacion.ErrorPrecio) ||
                    string.IsNullOrWhiteSpace(res.Validacion.ErrorFecha))
                {
                    fallos.Add("Errores múltiples no reportaron mensajes simultáneos en Nombre, Precio y Fecha.");
                }
            }

            // 7. Moneda MXN y formato acordado + flujo válido con confirmación después de persistir
            {
                RepositorioVisitasFalso repo = new RepositorioVisitasFalso();
                VisitasCobroServicio svc = new VisitasCobroServicio(repo);
                VisitasCobroResultado res = svc.RegistrarCobro("  Visitante Sintético 01  ", "$1,250.50", fechaValida, false);
                if (!res.Exito || !res.PersistenciaEjecutada || res.ConservarFormulario ||
                    repo.Invocaciones != 1 || repo.Registradas.Count != 1 ||
                    repo.Registradas[0].Nombre != "Visitante Sintético 01" ||
                    repo.Registradas[0].Precio != 1250.50m ||
                    repo.Registradas[0].Fecha != fechaValida.Date ||
                    string.IsNullOrWhiteSpace(res.MensajeConfirmacion) ||
                    res.MensajeConfirmacion.IndexOf("$1,250.50 MXN", StringComparison.Ordinal) < 0 ||
                    res.MensajeConfirmacion.IndexOf("23/07/2026", StringComparison.Ordinal) < 0)
                {
                    fallos.Add("Flujo válido MXN ($1,250.50) no persistió o no generó confirmación esperada.");
                }
            }

            // 8. Importe 0.00 (cortesía) aceptado y formateado
            {
                RepositorioVisitasFalso repo = new RepositorioVisitasFalso();
                VisitasCobroServicio svc = new VisitasCobroServicio(repo);
                VisitasCobroResultado res = svc.RegistrarCobro("Visitante Cortesía", "0.00", fechaValida, false);
                if (!res.Exito || repo.Invocaciones != 1 || repo.Registradas[0].Precio != 0.00m)
                {
                    fallos.Add("Importe 0.00 no fue aceptado como pase no negativo.");
                }
            }

            // 9. Error de persistencia SQL -> conserva formulario y NO muestra confirmación
            {
                RepositorioVisitasFalso repo = new RepositorioVisitasFalso
                {
                    ErrorSimulado = new InvalidOperationException("Timeout simulado en SQL Server")
                };
                VisitasCobroServicio svc = new VisitasCobroServicio(repo);
                VisitasCobroResultado res = svc.RegistrarCobro("Visitante Sintético 02", "80.00", fechaValida, false);
                if (res.Exito || res.PersistenciaEjecutada || !res.ConservarFormulario ||
                    repo.Invocaciones != 1 || res.MensajeConfirmacion != null ||
                    string.IsNullOrWhiteSpace(res.ErrorPersistencia) ||
                    res.ErrorPersistencia.IndexOf("conservaron", StringComparison.OrdinalIgnoreCase) < 0)
                {
                    fallos.Add("Fallo de persistencia no conservó formulario o emitió confirmación indebida.");
                }
            }

            // 10. Validación defensiva en Visitas_conexion.InsertarVisita antes de abrir SQL
            {
                Visitas_conexion conexion = new Visitas_conexion("Server=.;Database=NoUsadaEnValidacion;Integrated Security=True;");
                bool lanzoArgumentException = false;
                try
                {
                    conexion.InsertarVisita(new Visitas_agregar { Nombre = "Prueba", Precio = -10m, Fecha = fechaValida });
                }
                catch (ArgumentException)
                {
                    lanzoArgumentException = true;
                }
                if (!lanzoArgumentException)
                {
                    fallos.Add("Visitas_conexion.InsertarVisita no rechazó defensivamente un precio negativo antes de SQL.");
                }
            }

            return fallos;
        }

        private static void VerificarRechazo(
            List<string> fallos,
            string etiqueta,
            string nombre,
            string precio,
            DateTime? fecha,
            bool fechaTextoInvalido,
            bool exigirNombre = false,
            bool exigirPrecio = false,
            bool exigirFecha = false)
        {
            RepositorioVisitasFalso repo = new RepositorioVisitasFalso();
            VisitasCobroServicio svc = new VisitasCobroServicio(repo);
            VisitasCobroResultado res = svc.RegistrarCobro(nombre, precio, fecha, fechaTextoInvalido);

            if (res.Exito || res.PersistenciaEjecutada || !res.ConservarFormulario ||
                repo.Invocaciones != 0 || res.MensajeConfirmacion != null)
            {
                fallos.Add(etiqueta + ": no bloqueó la escritura o no conservó el formulario.");
                return;
            }

            if (exigirNombre && string.IsNullOrWhiteSpace(res.Validacion.ErrorNombre))
            {
                fallos.Add(etiqueta + ": faltó mensaje inline en ErrorNombre.");
            }
            if (exigirPrecio && string.IsNullOrWhiteSpace(res.Validacion.ErrorPrecio))
            {
                fallos.Add(etiqueta + ": faltó mensaje inline en ErrorPrecio.");
            }
            if (exigirFecha && string.IsNullOrWhiteSpace(res.Validacion.ErrorFecha))
            {
                fallos.Add(etiqueta + ": faltó mensaje inline en ErrorFecha.");
            }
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
        $cscArgs = @("/nologo", "/target:library", "/out:$tempDll", "/r:System.Data.dll", "/r:System.Configuration.dll", "/r:System.Xml.dll", "/r:System.Core.dll", "$visitasAgregarPath", "$visitasConexionPath", "$harnessPath") + $segFiles
        $compileOut = & $cscExe @cscArgs 2>&1
        if (Test-Path -LiteralPath $tempDll) {
            $bytes = [System.IO.File]::ReadAllBytes($tempDll)
            $compiledAssembly = [System.Reflection.Assembly]::Load($bytes)
            Assert-Check "Compilación en fresco de Visitas Core" $true "Compilado con $cscExe"
        } else {
            Assert-Check "Compilación en fresco de Visitas Core" $false "Error de compilación: $($compileOut -join '; ')"
        }
    } catch {
        Assert-Check "Compilación en fresco de Visitas Core" $false "Excepción al compilar: $($_.Exception.Message)"
    } finally {
        Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

if ($null -ne $compiledAssembly) {
    try {
        $runnerType = $compiledAssembly.GetType("Gym_System.Tests.VisitasSuiteRunner")
        $fallos = $runnerType.GetMethod("EjecutarPruebasUnitarias").Invoke($null, $null)
        Assert-Check "Suite unitaria y seams de VisitasValidador/VisitasCobroServicio" ($fallos.Count -eq 0) `
            $(if ($fallos.Count -eq 0) { "Todos los casos de validación, formato MXN, conservación de formulario y orden de confirmación pasaron" } else { "Fallos: $($fallos -join ' | ')" })
    } catch {
        Assert-Check "Suite unitaria y seams de VisitasValidador/VisitasCobroServicio" $false "Excepción al ejecutar suite: $($_.Exception.Message)"
    }
}

# ---------------------------------------------------------
# 3. Prueba de integración con SQL Server aislado (opcional salvo -RequireSql)
# ---------------------------------------------------------
Write-Host "`n--- Sección 3: Prueba de integración con SQL aislado ---" -ForegroundColor Yellow

if ([string]::IsNullOrWhiteSpace($SqlServerInstance)) {
    if ($RequireSql) {
        Assert-Check "Parámetro -SqlServerInstance requerido" $false "Se especificó -RequireSql pero falta -SqlServerInstance (ej. '.\SQLEXPRESS01')"
    } else {
        Write-Host "[SKIP] Prueba con SQL aislado omitida (no se indicó -SqlServerInstance). Para ejecutarla en Windows con SQL Server:" -ForegroundColor DarkYellow
        Write-Host "       powershell -ExecutionPolicy Bypass -File scripts/test-visitas.ps1 -SqlServerInstance '.\SQLEXPRESS01' -RequireSql" -ForegroundColor DarkYellow
    }
} elseif ($null -eq $compiledAssembly) {
    Assert-Check "Prueba con SQL aislado" $false "No se puede ejecutar sin compilar previamente Visitas Core"
} else {
    $testDbName = if ([string]::IsNullOrWhiteSpace($DatabaseName)) {
        "SistemaGimnasio_TestVisitas_" + [System.Guid]::NewGuid().ToString("N").Substring(0, 8)
    } else {
        $DatabaseName.Trim()
    }

    # Guardrail absoluto: nunca tocar la base de datos de producción
    if ($testDbName -ieq "SistemaGimnasio" -or $testDbName -ieq "[SistemaGimnasio]") {
        Assert-Check "Guardrail de base aislada" $false "Prohibido ejecutar pruebas de integración sobre la base de producción 'SistemaGimnasio'."
    } else {
        $masterConnBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
        $masterConnBuilder["Data Source"] = $SqlServerInstance
        $masterConnBuilder["Initial Catalog"] = "master"
        $masterConnBuilder["Integrated Security"] = $true
        $masterConnBuilder["Connect Timeout"] = 10

        $testConnBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
        $testConnBuilder["Data Source"] = $SqlServerInstance
        $testConnBuilder["Initial Catalog"] = $testDbName
        $testConnBuilder["Integrated Security"] = $true
        $testConnBuilder["Connect Timeout"] = 10

        $dbCreated = $false
        try {
            $masterConn = New-Object System.Data.SqlClient.SqlConnection($masterConnBuilder.ConnectionString)
            $masterConn.Open()
            try {
                $cmdCreate = $masterConn.CreateCommand()
                $cmdCreate.CommandText = "CREATE DATABASE [$testDbName];"
                [void]$cmdCreate.ExecuteNonQuery()
                $dbCreated = $true
            } finally {
                $masterConn.Close()
                $masterConn.Dispose()
            }

            $setupConn = New-Object System.Data.SqlClient.SqlConnection($testConnBuilder.ConnectionString)
            $setupConn.Open()
            try {
                $cmdTable = $setupConn.CreateCommand()
                $cmdTable.CommandText = @"
CREATE TABLE dbo.Visitas
(
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    nombre NVARCHAR(100) NOT NULL,
    fecha DATETIME NOT NULL,
    precio DECIMAL(10,2) NOT NULL
);
"@
                [void]$cmdTable.ExecuteNonQuery()
            } finally {
                $setupConn.Close()
                $setupConn.Dispose()
            }

            $conexionType = $compiledAssembly.GetType("Gym_System.Core.Visitas_conexion")
            $servicioType = $compiledAssembly.GetType("Gym_System.Core.VisitasCobroServicio")
            $visitaType = $compiledAssembly.GetType("Gym_System.Core.Visitas_agregar")

            $conexionSql = [Activator]::CreateInstance($conexionType, @($testConnBuilder.ConnectionString))
            $servicioSql = [Activator]::CreateInstance($servicioType, @($conexionSql))

            # SQL Test A: Flujo válido persiste en SQL aislado y emite confirmación después
            $fechaPrueba = [DateTime]::new(2026, 7, 23)
            $resValido = $servicioSql.RegistrarCobro("Visitante Sintético SQL", "`$1,250.50", $fechaPrueba, $false)

            $verifyConn = New-Object System.Data.SqlClient.SqlConnection($testConnBuilder.ConnectionString)
            $verifyConn.Open()
            try {
                $cmdCount = $verifyConn.CreateCommand()
                $cmdCount.CommandText = "SELECT COUNT(*) FROM dbo.Visitas;"
                $countA = [int]$cmdCount.ExecuteScalar()

                $cmdRow = $verifyConn.CreateCommand()
                $cmdRow.CommandText = "SELECT TOP 1 nombre, fecha, precio FROM dbo.Visitas ORDER BY id DESC;"
                $reader = $cmdRow.ExecuteReader()
                $rowOk = $false
                if ($reader.Read()) {
                    $rowOk = ($reader.GetString(0) -eq "Visitante Sintético SQL") -and
                             ($reader.GetDateTime(1).Date -eq $fechaPrueba.Date) -and
                             ($reader.GetDecimal(2) -eq [decimal]1250.50)
                }
                $reader.Close()

                $okSqlA = $resValido.Exito -and $resValido.PersistenciaEjecutada -and (-not $resValido.ConservarFormulario) -and
                          ($resValido.MensajeConfirmacion -like '*$1,250.50 MXN*') -and ($countA -eq 1) -and $rowOk
                Assert-Check "SQL aislado - Flujo válido persiste y confirma después" $okSqlA `
                    $(if ($okSqlA) { "Registro persistido en [$testDbName].dbo.Visitas con formato MXN y confirmación posterior" } else { "Fallo en flujo válido SQL (Exito=$($resValido.Exito), Count=$countA, RowOk=$rowOk)" })

                # SQL Test B: Entradas inválidas no escriben en SQL
                [void]$servicioSql.RegistrarCobro("Visitante Inválido", "", $fechaPrueba, $false)
                [void]$servicioSql.RegistrarCobro("Visitante Inválido", "50,50", $fechaPrueba, $false)
                [void]$servicioSql.RegistrarCobro("Visitante Inválido", "-25.00", $fechaPrueba, $false)
                [void]$servicioSql.RegistrarCobro("Visitante Inválido", "50.00", $null, $false)
                $countB = [int]$cmdCount.ExecuteScalar()
                Assert-Check "SQL aislado - Entradas inválidas no escriben en dbo.Visitas" ($countB -eq 1) `
                    $(if ($countB -eq 1) { "Conteo intacto (1) tras 4 intentos inválidos" } else { "Se esperaban 1 fila, se encontraron $countB" })

                # SQL Test C: Fallo de escritura SQL conserva formulario, no emite confirmación y no inserta filas
                $cmdTrig = $verifyConn.CreateCommand()
                $cmdTrig.CommandText = @"
CREATE TRIGGER dbo.TR_Visitas_SimularFalloEscritura
ON dbo.Visitas
AFTER INSERT
AS
BEGIN
    RAISERROR(N'Fallo simulado de escritura SQL en prueba aislada', 16, 1);
    ROLLBACK TRANSACTION;
END;
"@
                [void]$cmdTrig.ExecuteNonQuery()

                $resFalloSql = $servicioSql.RegistrarCobro("Visitante Fallo SQL", "95.00", $fechaPrueba, $false)
                $countC = [int]$cmdCount.ExecuteScalar()

                $cmdDropTrig = $verifyConn.CreateCommand()
                $cmdDropTrig.CommandText = "DROP TRIGGER dbo.TR_Visitas_SimularFalloEscritura;"
                [void]$cmdDropTrig.ExecuteNonQuery()

                $okSqlC = (-not $resFalloSql.Exito) -and (-not $resFalloSql.PersistenciaEjecutada) -and
                          $resFalloSql.ConservarFormulario -and ($null -eq $resFalloSql.MensajeConfirmacion) -and
                          (-not [string]::IsNullOrWhiteSpace($resFalloSql.ErrorPersistencia)) -and ($countC -eq 1)
                Assert-Check "SQL aislado - Fallo de escritura conserva formulario sin confirmación" $okSqlC `
                    $(if ($okSqlC) { "Error SQL capturado de forma controlada; formulario conservado y conteo intacto ($countC)" } else { "Fallo al manejar error SQL (Exito=$($resFalloSql.Exito), Conservar=$($resFalloSql.ConservarFormulario), Count=$countC)" })

                # SQL Test D: ObtenerVisitasDelMesActual incluye último día del mes con hora 23:59:59
                $ahora = Get-Date
                $finMesConHora = ([DateTime]::new($ahora.Year, $ahora.Month, 1)).AddMonths(1).AddSeconds(-1)
                $visitaFinMes = [Activator]::CreateInstance($visitaType)
                $visitaFinMes.Nombre = "Visitante Fin de Mes"
                $visitaFinMes.Precio = [decimal]60.00
                $visitaFinMes.Fecha = $finMesConHora
                $conexionSql.InsertarVisita($visitaFinMes)

                $dtMes = $conexionSql.ObtenerVisitasDelMesActual()
                $encontroFinMes = $false
                foreach ($row in $dtMes.Rows) {
                    if ($row["nombre"] -eq "Visitante Fin de Mes") { $encontroFinMes = $true }
                }
                Assert-Check "SQL aislado - ObtenerVisitasDelMesActual usa rango semiabierto" $encontroFinMes `
                    $(if ($encontroFinMes) { "Visita del último día del mes a las 23:59:59 recuperada correctamente" } else { "La visita del último día del mes con hora 23:59:59 quedó excluida" })
            } finally {
                $verifyConn.Close()
                $verifyConn.Dispose()
            }
        } catch {
            Assert-Check "SQL aislado - Ejecución contra instancia '$SqlServerInstance'" $false "Error: $($_.Exception.Message)"
        } finally {
            if ($dbCreated) {
                try {
                    [System.Data.SqlClient.SqlConnection]::ClearAllPools()
                    $dropConn = New-Object System.Data.SqlClient.SqlConnection($masterConnBuilder.ConnectionString)
                    $dropConn.Open()
                    try {
                        $cmdDrop = $dropConn.CreateCommand()
                        $cmdDrop.CommandText = "ALTER DATABASE [$testDbName] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$testDbName];"
                        [void]$cmdDrop.ExecuteNonQuery()
                    } finally {
                        $dropConn.Close()
                        $dropConn.Dispose()
                    }
                } catch {
                    Write-Host "[WARN] No se pudo limpiar la base temporal [$testDbName]: $($_.Exception.Message)" -ForegroundColor Yellow
                }
            }
        }
    }
}

# ---------------------------------------------------------
# Resumen
# ---------------------------------------------------------
Write-Host "`n==========================================================" -ForegroundColor Cyan
if ($failedChecks -eq 0) {
    Write-Host " Resultado Visitas (Issue #5): TODOS LOS CHECKS PASARON (0 fallos)" -ForegroundColor Green
    Write-Host "==========================================================" -ForegroundColor Cyan
    exit 0
} else {
    Write-Host " Resultado Visitas (Issue #5): $failedChecks CHECK(S) FALLARON" -ForegroundColor Red
    Write-Host "==========================================================" -ForegroundColor Cyan
    exit 1
}
