[CmdletBinding()]
param(
    [string]$RepoRoot,
    [string]$SqlServerInstance = "",
    [string]$SqlUser = "",
    [string]$SqlPassword = "",
    [switch]$RequireSql
)

# Pruebas de la issue #9: identificación, decisión de acceso y registro de asistencia.
# Sección 1: estáticas. Sección 2: en memoria (Roslyn). Sección 3: SQL Server en vivo (-SqlServerInstance / -RequireSql).
# Cualquier excepción no controlada cuenta como fallo (try/catch global) y el script termina con exit 1.

$ErrorActionPreference = "Stop"
$script:totalChecks = 0
$script:passedChecks = 0
$script:failedChecks = 0

function Assert-Check {
    param(
        [string]$Name,
        [bool]$Success,
        [string]$Message
    )
    $script:totalChecks++
    if ($Success) {
        $script:passedChecks++
        Write-Host "[PASS] $($Name): $Message" -ForegroundColor Green
    } else {
        $script:failedChecks++
        Write-Host "[FAIL] $($Name): $Message" -ForegroundColor Red
    }
}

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

function Invoke-SqlBatches {
    param(
        [System.Data.SqlClient.SqlConnection]$Connection,
        [string]$SqlScript
    )
    $batches = [System.Text.RegularExpressions.Regex]::Split($SqlScript, '(?im)^\s*GO\s*$')
    foreach ($batch in $batches) {
        if (-not [string]::IsNullOrWhiteSpace($batch)) {
            $cmd = $Connection.CreateCommand()
            $cmd.CommandTimeout = 120
            $cmd.CommandText = $batch
            [void]$cmd.ExecuteNonQuery()
        }
    }
}

function Invoke-SqlScalar {
    param(
        [System.Data.SqlClient.SqlConnection]$Connection,
        [string]$Sql
    )
    $cmd = $Connection.CreateCommand()
    $cmd.CommandTimeout = 120
    $cmd.CommandText = $Sql
    return $cmd.ExecuteScalar()
}

function Invoke-SqlNonQuery {
    param(
        [string]$ConnectionString,
        [string]$Sql
    )
    $c = New-Object System.Data.SqlClient.SqlConnection($ConnectionString)
    $c.Open()
    try {
        $cmd = $c.CreateCommand()
        $cmd.CommandTimeout = 120
        $cmd.CommandText = $Sql
        [void]$cmd.ExecuteNonQuery()
    } finally {
        $c.Close()
        $c.Dispose()
    }
}

try {
    if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
        if ($PSScriptRoot) {
            $RepoRoot = Split-Path -Parent $PSScriptRoot
        }
        if ([string]::IsNullOrWhiteSpace($RepoRoot) -or -not (Test-Path -LiteralPath $RepoRoot)) {
            $RepoRoot = (Get-Location).Path
        }
    }
    $RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path

    Write-Host "=================================================================" -ForegroundColor Cyan
    Write-Host " Pruebas Automatizadas: Decisión de acceso y asistencia (Issue #9)" -ForegroundColor Cyan
    Write-Host " Repository Root: $RepoRoot" -ForegroundColor Cyan
    Write-Host "=================================================================" -ForegroundColor Cyan

    # ---------------------------------------------------------
    # Sección 1: Validación estática
    # ---------------------------------------------------------
    Write-Host "`n--- Sección 1: Migración 004, esquema, privilegios, Core, UI, Docs y CI ---" -ForegroundColor Yellow

    $schemaPath = Join-Path $RepoRoot "database\SistemaGimnasio.sql"
    $mig001Path = Join-Path $RepoRoot "database\migrations\001_retiro_planes.sql"
    $mig002Path = Join-Path $RepoRoot "database\migrations\002_operadores_auditoria.sql"
    $mig003Path = Join-Path $RepoRoot "database\migrations\003_cobro_idempotente.sql"
    $mig004Path = Join-Path $RepoRoot "database\migrations\004_asistencia.sql"
    $leastPrivPath = Join-Path $RepoRoot "scripts\Configure-SqlLeastPrivilege.sql"
    $asistenciaPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Asistencia.cs"
    $coreCsprojPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Gym_System.Core.csproj"
    $permisoPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Seguridad\PermisoOperacion.cs"
    $autorizacionPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Seguridad\Autorizacion.cs"
    $accesoXamlPath = Join-Path $RepoRoot "Sistema_Gimnasio\SistemaAcceso.xaml"
    $accesoCsPath = Join-Path $RepoRoot "Sistema_Gimnasio\SistemaAcceso.xaml.cs"
    $operationsPath = Join-Path $RepoRoot "Docs\OPERATIONS.md"
    $asistenciaDocPath = Join-Path $RepoRoot "Docs\ASISTENCIA.md"
    $ciPath = Join-Path $RepoRoot ".github\workflows\ci.yml"
    $ciDocPath = Join-Path $RepoRoot "Docs\CI.md"

    foreach ($fileInfo in @(
        @{ Label = "database/migrations/004_asistencia.sql"; Path = $mig004Path },
        @{ Label = "database/SistemaGimnasio.sql"; Path = $schemaPath },
        @{ Label = "scripts/Configure-SqlLeastPrivilege.sql"; Path = $leastPrivPath },
        @{ Label = "Gym_System.Core/Asistencia.cs"; Path = $asistenciaPath },
        @{ Label = "Sistema_Gimnasio/SistemaAcceso.xaml"; Path = $accesoXamlPath },
        @{ Label = "Sistema_Gimnasio/SistemaAcceso.xaml.cs"; Path = $accesoCsPath },
        @{ Label = "Docs/OPERATIONS.md"; Path = $operationsPath },
        @{ Label = "Docs/ASISTENCIA.md"; Path = $asistenciaDocPath }
    )) {
        $exists = Test-Path -LiteralPath $fileInfo.Path
        Assert-Check "Existe $($fileInfo.Label)" $exists $(if ($exists) { "Archivo presente" } else { "Archivo faltante" })
        if ($exists) {
            $bytes = [System.IO.File]::ReadAllBytes($fileInfo.Path)
            $hasNul = $bytes -contains 0
            $utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
            $utf8Ok = $true
            try { [void]$utf8Strict.GetString($bytes) } catch { $utf8Ok = $false }
            Assert-Check "UTF-8 estricto sin NUL ($($fileInfo.Label))" ((-not $hasNul) -and $utf8Ok) $(if ((-not $hasNul) -and $utf8Ok) { "Codificación portable" } else { "Bytes NUL o UTF-8 inválido" })
        }
    }

    $schemaText = Get-Content -LiteralPath $schemaPath -Raw -Encoding UTF8
    $mig001Text = Get-Content -LiteralPath $mig001Path -Raw -Encoding UTF8
    $mig002Text = Get-Content -LiteralPath $mig002Path -Raw -Encoding UTF8
    $mig003Text = Get-Content -LiteralPath $mig003Path -Raw -Encoding UTF8
    $mig004Text = Get-Content -LiteralPath $mig004Path -Raw -Encoding UTF8
    $leastPrivText = Get-Content -LiteralPath $leastPrivPath -Raw -Encoding UTF8
    $asistenciaText = Get-Content -LiteralPath $asistenciaPath -Raw -Encoding UTF8
    $coreCsprojText = Get-Content -LiteralPath $coreCsprojPath -Raw -Encoding UTF8
    $permisoText = Get-Content -LiteralPath $permisoPath -Raw -Encoding UTF8
    $autorizacionText = Get-Content -LiteralPath $autorizacionPath -Raw -Encoding UTF8
    $accesoXamlText = Get-Content -LiteralPath $accesoXamlPath -Raw -Encoding UTF8
    $accesoCsText = Get-Content -LiteralPath $accesoCsPath -Raw -Encoding UTF8
    $operationsText = Get-Content -LiteralPath $operationsPath -Raw -Encoding UTF8
    $asistenciaDocText = if (Test-Path -LiteralPath $asistenciaDocPath) { Get-Content -LiteralPath $asistenciaDocPath -Raw -Encoding UTF8 } else { "" }
    $ciText = Get-Content -LiteralPath $ciPath -Raw -Encoding UTF8
    $ciDocText = Get-Content -LiteralPath $ciDocPath -Raw -Encoding UTF8

    Assert-Check "Migración 004 idempotente, atómica y con lotes separados" (
        ($mig004Text -match 'SET\s+XACT_ABORT\s+ON') -and
        ($mig004Text -match 'BEGIN\s+TRANSACTION') -and
        ($mig004Text -match 'ROLLBACK\s+TRANSACTION') -and
        ($mig004Text -match "IF\s+OBJECT_ID\s*\(\s*N'dbo\.Asistencias'\s*,\s*N'U'\s*\)\s+IS\s+NULL") -and
        ($mig004Text -match 'EXEC\s+sp_executesql\s+N''\s*CREATE\s+TABLE\s+dbo\.Asistencias') -and
        ($mig004Text -match 'FK_Asistencias_Miembro[\s\S]*?ON\s+DELETE\s+SET\s+NULL') -and
        ($mig004Text -match 'CK_Asistencias_Origen') -and
        ($mig004Text -match 'CK_Asistencias_ManualConOperador') -and
        ($mig004Text -match "IF\s+NOT\s+EXISTS[\s\S]*?IX_Asistencias_IdMiembro_FechaUtc") -and
        ($mig004Text -match 'GRANT\s+SELECT,\s*INSERT\s+ON\s+dbo\.Asistencias\s+TO\s+\[rl_GymAppRuntime\]') -and
        ($mig004Text -match 'DENY\s+UPDATE,\s*DELETE\s+ON\s+dbo\.Asistencias\s+TO\s+\[rl_GymAppRuntime\]')
    ) "004_asistencia.sql crea dbo.Asistencias con FK SET NULL, CHECKs, índice de ventana y permisos append-only"

    Assert-Check "Asistencias separada de Visitas (004 no altera dbo.Visitas)" (
        -not ($mig004Text -match 'ALTER\s+TABLE\s+dbo\.Visitas') -and
        -not ($mig004Text -match 'INSERT\s+INTO\s+dbo\.Visitas')
    ) "La migración no reutiliza ni modifica la tabla de pases de día"

    Assert-Check "SistemaGimnasio.sql sincronizado con dbo.Asistencias" (
        ($schemaText -match 'CREATE\s+TABLE\s+dbo\.Asistencias') -and
        ($schemaText -match 'FechaHora\s+DATETIME2\s*\(\s*3\s*\)\s+NOT\s+NULL[\s\S]*?DEFAULT\s*\(\s*SYSDATETIME\s*\(\s*\)\s*\)') -and
        ($schemaText -match 'FechaUtc\s+DATETIME2\s*\(\s*3\s*\)\s+NOT\s+NULL[\s\S]*?DEFAULT\s*\(\s*SYSUTCDATETIME\s*\(\s*\)\s*\)') -and
        ($schemaText -match "CK_Asistencias_Origen[\s\S]*?N'HUELLA',\s*N'MANUAL'") -and
        ($schemaText -match 'FK_Asistencias_Miembro[\s\S]*?ON\s+DELETE\s+SET\s+NULL') -and
        ($schemaText -match 'IX_Asistencias_IdMiembro_FechaUtc')
    ) "Instalación limpia y migración definen la misma tabla"

    Assert-Check "Configure-SqlLeastPrivilege.sql: SELECT/INSERT y DENY UPDATE/DELETE en dbo.Asistencias" (
        ($leastPrivText -match 'GRANT\s+SELECT,\s*INSERT\s+ON\s+dbo\.Asistencias\s+TO\s+\[rl_GymAppRuntime\]') -and
        ($leastPrivText -match 'DENY\s+UPDATE,\s*DELETE\s+ON\s+dbo\.Asistencias\s+TO\s+\[rl_GymAppRuntime\]') -and
        (-not ($leastPrivText -match 'GRANT\s+[^;]*UPDATE[^;]*ON\s+dbo\.Asistencias'))
    ) "rl_GymAppRuntime trata dbo.Asistencias como append-only"

    Assert-Check "Core: Asistencia.cs compilado en el csproj y permiso manual para recepción" (
        ($coreCsprojText -match '<Compile\s+Include="Asistencia\.cs"\s*/>') -and
        ($permisoText -match 'RegistrarAsistenciaManual\s*=\s*22') -and
        ($autorizacionText -match 'PermisosRecepcion[\s\S]*?PermisoOperacion\.RegistrarAsistenciaManual')
    ) "Gym_System.Core.csproj incluye Asistencia.cs; recepción y admin tienen RegistrarAsistenciaManual"

    Assert-Check "Core: decisión en transacción con bloqueo, hora del servidor y auditoría atómica" (
        ($asistenciaText -match 'dbo\.Miembros\s+AS\s+m\s+WITH\s*\(\s*UPDLOCK,\s*HOLDLOCK,\s*ROWLOCK\s*\)') -and
        ($asistenciaText -match 'dbo\.Asistencias\s+WITH\s*\(\s*UPDLOCK,\s*HOLDLOCK\s*\)') -and
        ($asistenciaText -match 'SYSDATETIME\(\)') -and
        ($asistenciaText -match 'SYSUTCDATETIME\(\)') -and
        ($asistenciaText -match 'DecisionAcceso\.Evaluar\s*\(\s*datos\s*,\s*ahoraLocal\s*\)') -and
        ($asistenciaText -match 'Auditoria\.RegistrarEnTransaccion\s*\(\s*conn\s*,\s*tx\s*,\s*evento\s*\)') -and
        ($asistenciaText -match 'Autorizacion\.Exigir\s*\(\s*PermisoOperacion\.RegistrarAsistenciaManual') -and
        ($asistenciaText -match 'Autorizacion\.Exigir\s*\(\s*PermisoOperacion\.OperarAcceso') -and
        ($asistenciaText -match 'ResultadoAcceso\.NoDisponible')
    ) "Asistencia_conexion bloquea la fila del socio y la ventana, usa SYSDATETIME y audita el manual en la misma transacción"

    Assert-Check "Core: sin caché de decisión (consulta SQL en cada acceso)" (
        -not ($asistenciaText -match 'static\s+(readonly\s+)?(Dictionary|ConcurrentDictionary|MemoryCache|List)<') -and
        -not ($asistenciaText -match 'BiometricCache')
    ) "Asistencia.cs no guarda socios ni decisiones en memoria estática"

    Assert-Check "UI: SistemaAcceso usa ServicioAsistencia y muestra decisión, motivo y siguiente paso" (
        ($accesoCsText -match 'new\s+ServicioAsistencia\s*\(') -and
        ($accesoCsText -match '\.RegistrarPorHuella\s*\(\s*idMiembro\s*\)') -and
        ($accesoCsText -match '\.RegistrarManual\s*\(\s*idMiembro\s*,\s*motivo\s*\)') -and
        ($accesoCsText -match 'decision\.Motivo') -and
        ($accesoCsText -match 'decision\.AccionSugerida') -and
        ($accesoCsText -match 'Task\.Run') -and
        (-not ($accesoCsText -match 'e\.FechaFin')) -and
        ($accesoXamlText -match 'x:Name="txtDecision"') -and
        ($accesoXamlText -match 'x:Name="txtMotivoDecision"') -and
        ($accesoXamlText -match 'x:Name="txtAccionDecision"') -and
        ($accesoXamlText -match 'x:Name="btnRegistrarManual"') -and
        ($accesoCsText -match 'verificador\.HuellaVerificada\s*-=\s*Verificador_HuellaVerificada')
    ) "La vigencia ya no se toma de la caché biométrica; la UI consulta Core fuera del hilo de UI"

    Assert-Check "Docs: contingencia SQL caído y decisiones documentadas" (
        ($operationsText -match 'Contingencia') -and
        ($operationsText -match '(?i)papel') -and
        ($operationsText -match '(?i)carga posterior') -and
        ($operationsText -match 'DatosNoDisponibles') -and
        ($asistenciaDocText -match 'AsistenciaVentanaMinutos') -and
        ($asistenciaDocText -match 'DatosNoDisponibles') -and
        ($asistenciaDocText -match 'UPDLOCK')
    ) "Docs/OPERATIONS.md describe la contingencia y Docs/ASISTENCIA.md las decisiones por defecto"

    Assert-Check "CI ejecuta test-asistencia.ps1 con SQL LocalDB obligatorio y Docs/CI.md lo lista" (
        ($ciText -match 'scripts/test-asistencia\.ps1\s+-SqlServerInstance\s+"\(localdb\)\\MSSQLLocalDB"\s+-RequireSql') -and
        ($ciDocText.Contains('scripts/test-asistencia.ps1'))
    ) "ci.yml y Docs/CI.md alineados"

    # ---------------------------------------------------------
    # Sección 2: Compilación en fresco y pruebas en memoria
    # ---------------------------------------------------------
    Write-Host "`n--- Sección 2: Suite en memoria (decisión pura, permisos, ventana y SQL caído) ---" -ForegroundColor Yellow

    $cscExe = Find-RoslynCsc
    $compiledAssembly = $null
    $tempDir = $null

    if (-not $cscExe) {
        Assert-Check "Compilación en fresco con Roslyn csc.exe" $false "No se encontró csc.exe en Visual Studio/BuildTools ni en PATH"
    } else {
        $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("AsistenciaTests_" + [System.Guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
        $harnessPath = Join-Path $tempDir "AsistenciaHarness.cs"
        $tempDll = Join-Path $tempDir "AsistenciaTests.dll"

        $harnessCode = @'
using System;
using System.Collections.Generic;
using System.Data;
using System.Data.SqlClient;
using System.Globalization;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Gym_System.Core;

namespace Gym_System.Tests
{
    public sealed class AsistenciaTestResultado
    {
        public string Nombre { get; set; }
        public bool Exito { get; set; }
        public string Detalle { get; set; }
    }

    internal sealed class RepositorioFalso : IRepositorioAsistencia
    {
        public int Llamadas;
        public SolicitudAsistencia Ultima;
        public Func<SolicitudAsistencia, ResultadoAcceso> Comportamiento;

        public ResultadoAcceso EvaluarYRegistrar(SolicitudAsistencia solicitud)
        {
            Interlocked.Increment(ref Llamadas);
            Ultima = solicitud;
            return Comportamiento(solicitud);
        }
    }

    public static class AsistenciaSuiteRunner
    {
        private const string ConnSqlCaido = "Server=127.0.0.1,1;Database=NoDebeAbrirSql;Integrated Security=True;Connect Timeout=1;Pooling=False;";

        private static DatosSocioAcceso Socio(DateTime? inicio, DateTime? fin, long? plan = 1)
        {
            return new DatosSocioAcceso { IdMiembro = 7, Existe = true, Nombre = "Socio Sintetico", IdMembresia = plan, NombrePlan = plan.HasValue ? "Plan Sintetico" : null, FechaInicio = inicio, FechaFin = fin };
        }

        public static List<AsistenciaTestResultado> EjecutarPruebasEnMemoria()
        {
            List<AsistenciaTestResultado> resultados = new List<AsistenciaTestResultado>();
            DateTime reloj = new DateTime(2026, 7, 5, 10, 0, 0, DateTimeKind.Utc);
            DateTime servidor = new DateTime(2026, 7, 5, 23, 59, 0);
            SesionOperador.ConfigurarRelojUtc(() => reloj);
            SesionOperador.Cerrar();

            OperadorAutenticado opRecep = new OperadorAutenticado(2L, "recep.mem", "Recepcion Memoria", RolOperador.Recepcion, reloj);
            Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "recep.mem", "Recepcion Memoria", RolOperador.Recepcion, true, false, reloj));

            try
            {
                Ejecutar(resultados, "Decisión: plan vigente (fin futuro y fin = hoy con hora 00:00) admite", () =>
                {
                    DecisionAcceso d1 = DecisionAcceso.Evaluar(Socio(new DateTime(2026, 6, 1), new DateTime(2026, 8, 1)), servidor);
                    DecisionAcceso d2 = DecisionAcceso.Evaluar(Socio(new DateTime(2026, 6, 5), new DateTime(2026, 7, 5)), servidor);
                    DecisionAcceso d3 = DecisionAcceso.Evaluar(Socio(new DateTime(2026, 7, 5, 18, 0, 0), new DateTime(2026, 7, 5, 9, 30, 0)), servidor);
                    if (d1.Estado != EstadoDecisionAcceso.Admitir || d2.Estado != EstadoDecisionAcceso.Admitir || d3.Estado != EstadoDecisionAcceso.Admitir)
                        throw new Exception("Se esperaba Admitir: " + d1.Estado + "/" + d2.Estado + "/" + d3.Estado);
                    if (!d1.PuedeAdmitir || d1.AccionSugerida != "Permitir el paso." || !d1.Motivo.Contains("01/08/2026"))
                        throw new Exception("Motivo o acción de Admitir incorrectos: " + d1.Motivo + " | " + d1.AccionSugerida);
                    if (d1.NombreSocio != "Socio Sintetico" || d1.NombrePlan != "Plan Sintetico" || d1.IdMiembro != 7)
                        throw new Exception("La decisión no conserva los datos mostrados a recepción.");
                });

                Ejecutar(resultados, "Decisión: plan vencido ayer no admite y sugiere cobrar renovación", () =>
                {
                    DecisionAcceso d = DecisionAcceso.Evaluar(Socio(new DateTime(2026, 6, 4), new DateTime(2026, 7, 4, 23, 59, 59)), servidor);
                    if (d.Estado != EstadoDecisionAcceso.Vencido || d.PuedeAdmitir)
                        throw new Exception("Se esperaba Vencido, obtenido " + d.Estado);
                    if (!d.Motivo.Contains("04/07/2026") || !d.AccionSugerida.Contains("renovación"))
                        throw new Exception("Motivo/acción de Vencido incompletos: " + d.Motivo + " | " + d.AccionSugerida);
                });

                Ejecutar(resultados, "Decisión: sin plan (sin fechaFin, con o sin idMembresia) no admite", () =>
                {
                    DecisionAcceso sinNada = DecisionAcceso.Evaluar(Socio(null, null, null), servidor);
                    DecisionAcceso planSinFin = DecisionAcceso.Evaluar(Socio(new DateTime(2026, 6, 1), null, 3), servidor);
                    if (sinNada.Estado != EstadoDecisionAcceso.SinPlan || planSinFin.Estado != EstadoDecisionAcceso.SinPlan)
                        throw new Exception("Se esperaba SinPlan: " + sinNada.Estado + "/" + planSinFin.Estado);
                    if (sinNada.PuedeAdmitir || planSinFin.PuedeAdmitir || string.IsNullOrWhiteSpace(sinNada.AccionSugerida))
                        throw new Exception("SinPlan no debe admitir y debe sugerir acción.");
                });

                Ejecutar(resultados, "Decisión: plan que inicia mañana no admite (PendienteInicio)", () =>
                {
                    DecisionAcceso d = DecisionAcceso.Evaluar(Socio(new DateTime(2026, 7, 6), new DateTime(2026, 8, 6)), servidor);
                    if (d.Estado != EstadoDecisionAcceso.PendienteInicio || d.PuedeAdmitir || !d.Motivo.Contains("06/07/2026"))
                        throw new Exception("Se esperaba PendienteInicio: " + d.Estado + " " + d.Motivo);
                });

                Ejecutar(resultados, "Decisión: socio inexistente (baja) no admite (NoEncontrado)", () =>
                {
                    DecisionAcceso d = DecisionAcceso.Evaluar(new DatosSocioAcceso { IdMiembro = 99, Existe = false }, servidor);
                    if (d.Estado != EstadoDecisionAcceso.NoEncontrado || d.PuedeAdmitir || d.NombreSocio != null)
                        throw new Exception("Se esperaba NoEncontrado sin datos del socio: " + d.Estado);
                });

                Ejecutar(resultados, "Decisión: DatosNoDisponibles nunca admite y remite a la contingencia", () =>
                {
                    DecisionAcceso d = DecisionAcceso.CrearDatosNoDisponibles(5, new TimeoutException("sin respuesta"));
                    if (d.Estado != EstadoDecisionAcceso.DatosNoDisponibles || d.PuedeAdmitir)
                        throw new Exception("DatosNoDisponibles admitió.");
                    if (!d.AccionSugerida.Contains("No admitir automáticamente") || !d.AccionSugerida.Contains("papel") || !d.DetalleTecnico.Contains("TimeoutException"))
                        throw new Exception("Acción o detalle de DatosNoDisponibles incompletos: " + d.AccionSugerida + " | " + d.DetalleTecnico);
                    AssertLanza<ArgumentNullException>(() => DecisionAcceso.Evaluar(null, servidor));
                });

                Ejecutar(resultados, "Decisión: cada estado tiene etiqueta, motivo y siguiente paso; solo Admitir permite el paso", () =>
                {
                    foreach (EstadoDecisionAcceso e in Enum.GetValues(typeof(EstadoDecisionAcceso)))
                    {
                        string etiqueta = DecisionAcceso.ObtenerEtiqueta(e);
                        if (string.IsNullOrWhiteSpace(etiqueta))
                            throw new Exception("Etiqueta vacía para " + e);
                        if ((e == EstadoDecisionAcceso.Admitir) != !etiqueta.StartsWith("NO ADMITIR", StringComparison.Ordinal))
                            throw new Exception("Etiqueta inconsistente para " + e + ": " + etiqueta);
                    }
                });

                Ejecutar(resultados, "Ventana configurable: AsistenciaVentanaMinutos válida se usa; inválida vuelve a 5", () =>
                {
                    if (ServicioAsistencia.LeerVentanaMinutos(null) != 5 ||
                        ServicioAsistencia.LeerVentanaMinutos("  ") != 5 ||
                        ServicioAsistencia.LeerVentanaMinutos("10") != 10 ||
                        ServicioAsistencia.LeerVentanaMinutos(" 1 ") != 1 ||
                        ServicioAsistencia.LeerVentanaMinutos("120") != 120 ||
                        ServicioAsistencia.LeerVentanaMinutos("0") != 5 ||
                        ServicioAsistencia.LeerVentanaMinutos("121") != 5 ||
                        ServicioAsistencia.LeerVentanaMinutos("-3") != 5 ||
                        ServicioAsistencia.LeerVentanaMinutos("cinco") != 5)
                        throw new Exception("LeerVentanaMinutos no aplicó valores por defecto/rango.");
                    RepositorioFalso repo = new RepositorioFalso();
                    AssertLanza<ArgumentNullException>(() => new ServicioAsistencia(null, TimeSpan.FromMinutes(5)));
                    AssertLanza<ArgumentOutOfRangeException>(() => new ServicioAsistencia(repo, TimeSpan.Zero));
                    AssertLanza<ArgumentOutOfRangeException>(() => new ServicioAsistencia(repo, TimeSpan.FromMinutes(121)));
                });

                Ejecutar(resultados, "Permisos: sin sesión, huella y manual lanzan AutorizacionException sin tocar el repositorio", () =>
                {
                    SesionOperador.Cerrar();
                    RepositorioFalso repo = new RepositorioFalso { Comportamiento = s => { throw new Exception("No debía llamarse."); } };
                    ServicioAsistencia svc = new ServicioAsistencia(repo, TimeSpan.FromMinutes(5));
                    AssertLanza<AutorizacionException>(() => svc.RegistrarPorHuella(10));
                    AssertLanza<AutorizacionException>(() => svc.RegistrarManual(10, "Lector sin respuesta"));
                    if (repo.Llamadas != 0) throw new Exception("El repositorio fue invocado sin sesión.");
                });

                Ejecutar(resultados, "Permisos: recepción y admin tienen RegistrarAsistenciaManual; rol desconocido no", () =>
                {
                    if (!Autorizacion.TienePermiso(RolOperador.Recepcion, PermisoOperacion.RegistrarAsistenciaManual) ||
                        !Autorizacion.TienePermiso(RolOperador.Admin, PermisoOperacion.RegistrarAsistenciaManual) ||
                        Autorizacion.TienePermiso("invitado", PermisoOperacion.RegistrarAsistenciaManual))
                        throw new Exception("Matriz de permisos incorrecta para RegistrarAsistenciaManual.");
                });

                Ejecutar(resultados, "Validación: ID inválido y motivo manual corto se rechazan antes del repositorio", () =>
                {
                    RepositorioFalso repo = new RepositorioFalso { Comportamiento = s => { throw new Exception("No debía llamarse."); } };
                    ServicioAsistencia svc = new ServicioAsistencia(repo, TimeSpan.FromMinutes(5));
                    using (SesionOperador.UsarContextoTemporal(opRecep, reloj))
                    {
                        AssertLanza<ArgumentOutOfRangeException>(() => svc.RegistrarPorHuella(0));
                        AssertLanza<ArgumentOutOfRangeException>(() => svc.RegistrarManual(-1, "Lector sin respuesta"));
                        AssertLanza<ArgumentException>(() => svc.RegistrarManual(10, null));
                        AssertLanza<ArgumentException>(() => svc.RegistrarManual(10, "  ok \n "));
                    }
                    if (repo.Llamadas != 0) throw new Exception("El repositorio fue invocado con datos inválidos.");
                });

                Ejecutar(resultados, "Solicitud: huella usa origen HUELLA y la ventana en segundos; manual pasa operador y motivo saneado", () =>
                {
                    RepositorioFalso repo = new RepositorioFalso
                    {
                        Comportamiento = s => new ResultadoAcceso { Decision = DecisionAcceso.Evaluar(Socio(null, new DateTime(2026, 8, 1)), new DateTime(2026, 7, 5)), Origen = s.Origen, AsistenciaRegistrada = true }
                    };
                    ServicioAsistencia svc = new ServicioAsistencia(repo, TimeSpan.FromMinutes(5));
                    using (SesionOperador.UsarContextoTemporal(opRecep, reloj))
                    {
                        ResultadoAcceso r1 = svc.RegistrarPorHuella(10);
                        if (repo.Ultima.Origen != OrigenAsistencia.Huella || repo.Ultima.VentanaSegundos != 300 || repo.Ultima.IdMiembro != 10 || repo.Ultima.Motivo != null || repo.Ultima.Operador.Id != 2L)
                            throw new Exception("Solicitud de huella incorrecta.");
                        if (!r1.Decision.PuedeAdmitir) throw new Exception("Resultado de huella perdido.");

                        svc.RegistrarManual(11, "  Lector\tsin   respuesta  ");
                        if (repo.Ultima.Origen != OrigenAsistencia.Manual || repo.Ultima.Motivo != "Lector sin respuesta" || repo.Ultima.Operador.Usuario != "recep.mem")
                            throw new Exception("Solicitud manual incorrecta: " + repo.Ultima.Motivo);
                    }
                });

                Ejecutar(resultados, "SQL caído (repositorio lanza): huella y manual devuelven DatosNoDisponibles sin excepción", () =>
                {
                    RepositorioFalso repo = new RepositorioFalso { Comportamiento = s => { throw new InvalidOperationException("Timeout expired. The timeout period elapsed prior to obtaining a connection."); } };
                    ServicioAsistencia svc = new ServicioAsistencia(repo, TimeSpan.FromMinutes(5));
                    using (SesionOperador.UsarContextoTemporal(opRecep, reloj))
                    {
                        ResultadoAcceso h = svc.RegistrarPorHuella(10);
                        ResultadoAcceso m = svc.RegistrarManual(10, "Lector sin respuesta");
                        foreach (ResultadoAcceso r in new[] { h, m })
                        {
                            if (r.Decision.Estado != EstadoDecisionAcceso.DatosNoDisponibles || r.Decision.PuedeAdmitir || r.AsistenciaRegistrada || r.AsistenciaId.HasValue)
                                throw new Exception("Un fallo de datos no produjo DatosNoDisponibles cerrado.");
                        }
                        if (h.Origen != OrigenAsistencia.Huella || m.Origen != OrigenAsistencia.Manual || h.Decision.IdMiembro != 10)
                            throw new Exception("Origen o socio perdidos en DatosNoDisponibles.");
                    }
                });

                Ejecutar(resultados, "SQL caído (conexión real a servidor inaccesible): Asistencia_conexion devuelve DatosNoDisponibles", () =>
                {
                    ServicioAsistencia svc = new ServicioAsistencia(new Asistencia_conexion(ConnSqlCaido), TimeSpan.FromMinutes(5));
                    using (SesionOperador.UsarContextoTemporal(opRecep, reloj))
                    {
                        ResultadoAcceso h = svc.RegistrarPorHuella(10);
                        ResultadoAcceso m = svc.RegistrarManual(10, "Lector sin respuesta");
                        if (h.Decision.Estado != EstadoDecisionAcceso.DatosNoDisponibles || m.Decision.Estado != EstadoDecisionAcceso.DatosNoDisponibles)
                            throw new Exception("Se esperaba DatosNoDisponibles: " + h.Decision.Estado + "/" + m.Decision.Estado);
                        if (h.Decision.PuedeAdmitir || m.Decision.PuedeAdmitir || string.IsNullOrWhiteSpace(h.Decision.DetalleTecnico))
                            throw new Exception("SQL caído admitió o perdió el detalle técnico.");
                    }
                });

                Ejecutar(resultados, "SQL caído durante la revalidación del operador: DatosNoDisponibles (falla cerrado)", () =>
                {
                    Autorizacion.ConfigurarValidadorOperador(id => { throw new InvalidOperationException("SQL no disponible al revalidar operador"); });
                    try
                    {
                        RepositorioFalso repo = new RepositorioFalso { Comportamiento = s => { throw new Exception("No debía llamarse."); } };
                        ServicioAsistencia svc = new ServicioAsistencia(repo, TimeSpan.FromMinutes(5));
                        using (SesionOperador.UsarContextoTemporal(opRecep, reloj))
                        {
                            ResultadoAcceso h = svc.RegistrarPorHuella(10);
                            ResultadoAcceso m = svc.RegistrarManual(10, "Lector sin respuesta");
                            if (h.Decision.Estado != EstadoDecisionAcceso.DatosNoDisponibles || m.Decision.Estado != EstadoDecisionAcceso.DatosNoDisponibles || repo.Llamadas != 0)
                                throw new Exception("La caída al revalidar operador no falló cerrado.");
                        }
                    }
                    finally
                    {
                        Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "recep.mem", "Recepcion Memoria", RolOperador.Recepcion, true, false, reloj));
                    }
                });
            }
            finally
            {
                SesionOperador.Cerrar();
                SesionOperador.RestablecerRelojPorDefecto();
                Autorizacion.RestablecerValidadorPorDefecto();
            }

            return resultados;
        }

        // ------------------------------------------------------------------
        // Pruebas SQL en vivo
        // ------------------------------------------------------------------

        private static Action<SqlConnection> CrearImpersonacion(string usuarioRuntime)
        {
            if (string.IsNullOrWhiteSpace(usuarioRuntime))
            {
                return null;
            }

            string escapado = usuarioRuntime.Replace("'", "''");
            return conn =>
            {
                using (SqlCommand cmd = conn.CreateCommand())
                {
                    cmd.CommandText = "EXECUTE AS USER = N'" + escapado + "';";
                    cmd.ExecuteNonQuery();
                }
            };
        }

        private static ServicioAsistencia CrearServicioRuntime(string runtimeCs, string impersonarUsuario, TimeSpan ventana)
        {
            return new ServicioAsistencia(new Asistencia_conexion(runtimeCs, CrearImpersonacion(impersonarUsuario)), ventana);
        }

        public static List<AsistenciaTestResultado> EjecutarPruebasSqlEnVivo(
            string adminCs,
            string runtimeCs,
            string impersonarUsuario,
            long adminOperadorId,
            long recepcionOperadorId)
        {
            List<AsistenciaTestResultado> resultados = new List<AsistenciaTestResultado>();
            DateTime relojUtc = new DateTime(2026, 7, 5, 16, 0, 0, DateTimeKind.Utc);
            SesionOperador.ConfigurarRelojUtc(() => relojUtc);
            Autorizacion.ConfigurarValidadorOperador(id => id == recepcionOperadorId
                ? new OperadorResumen(id, "recep.sql.asis", "Recepcion SQL Asistencia", RolOperador.Recepcion, true, false, relojUtc)
                : new OperadorResumen(id, "admin.sql.asis", "Admin SQL Asistencia", RolOperador.Admin, true, false, relojUtc));

            OperadorAutenticado opAdmin = new OperadorAutenticado(adminOperadorId, "admin.sql.asis", "Admin SQL Asistencia", RolOperador.Admin, relojUtc);
            OperadorAutenticado opRecep = new OperadorAutenticado(recepcionOperadorId, "recep.sql.asis", "Recepcion SQL Asistencia", RolOperador.Recepcion, relojUtc);

            // Puesto A: recepción con el login restringido (o EXECUTE AS USER sobre rl_GymAppRuntime en LocalDB).
            ServicioAsistencia puestoA = CrearServicioRuntime(runtimeCs, impersonarUsuario, TimeSpan.FromMinutes(5));

            try
            {
                using (SesionOperador.UsarContextoTemporal(opRecep, relojUtc))
                {
                    Ejecutar(resultados, "SQL: la regla cubre activo, vence hoy, sin plan, inicio futuro y socio inexistente con datos vivos", () =>
                    {
                        var casos = new[]
                        {
                            new { Nombre = "Socio Vigente", Esperado = EstadoDecisionAcceso.Admitir },
                            new { Nombre = "Socio Vence Hoy", Esperado = EstadoDecisionAcceso.Admitir },
                            new { Nombre = "Socio Sin Plan", Esperado = EstadoDecisionAcceso.SinPlan },
                            new { Nombre = "Socio Futuro", Esperado = EstadoDecisionAcceso.PendienteInicio },
                            new { Nombre = "Socio Vencido Renueva", Esperado = EstadoDecisionAcceso.Vencido }
                        };
                        foreach (var c in casos)
                        {
                            ResultadoAcceso r = puestoA.RegistrarPorHuella(IdSocio(adminCs, c.Nombre));
                            if (r.Decision.Estado != c.Esperado)
                                throw new Exception(c.Nombre + ": esperado " + c.Esperado + ", obtenido " + r.Decision.Estado + " (" + r.Decision.Motivo + " " + r.Decision.DetalleTecnico + ")");
                            if (r.AsistenciaRegistrada != (c.Esperado == EstadoDecisionAcceso.Admitir))
                                throw new Exception(c.Nombre + ": registro de asistencia inconsistente con la decisión.");
                        }
                        long maxId = Escalar(adminCs, "SELECT ISNULL(MAX(id), 0) FROM dbo.Miembros;");
                        ResultadoAcceso inexistente = puestoA.RegistrarPorHuella(maxId + 1000);
                        if (inexistente.Decision.Estado != EstadoDecisionAcceso.NoEncontrado || inexistente.AsistenciaRegistrada)
                            throw new Exception("Socio inexistente: " + inexistente.Decision.Estado);
                        long noAdmitidos = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.Asistencias a JOIN dbo.Miembros m ON m.id = a.IdMiembro WHERE m.nombre IN (N'Socio Sin Plan', N'Socio Futuro', N'Socio Vencido Renueva');");
                        if (noAdmitidos != 0) throw new Exception("Se registró asistencia de socios no admitidos: " + noAdmitidos);
                    });

                    Ejecutar(resultados, "SQL: acceso admitido queda en dbo.Asistencias con hora del servidor, origen HUELLA y operador", () =>
                    {
                        long id = IdSocio(adminCs, "Socio Vigente");
                        long filas = ContarAsistencias(adminCs, id);
                        if (filas != 1) throw new Exception("Se esperaba 1 entrada de Socio Vigente, hay " + filas);
                        using (SqlConnection conn = new SqlConnection(adminCs))
                        {
                            conn.Open();
                            using (SqlCommand cmd = new SqlCommand(@"
                                SELECT Origen, OperadorId, NombreSocioHistorico,
                                       ABS(DATEDIFF(SECOND, FechaHora, SYSDATETIME())) AS DifLocal,
                                       ABS(DATEDIFF(SECOND, FechaUtc, SYSUTCDATETIME())) AS DifUtc
                                FROM dbo.Asistencias WHERE IdMiembro = @Id;", conn))
                            {
                                cmd.Parameters.Add("@Id", SqlDbType.BigInt).Value = id;
                                using (SqlDataReader rd = cmd.ExecuteReader())
                                {
                                    rd.Read();
                                    if (rd.GetString(0) != OrigenAsistencia.Huella || rd.IsDBNull(1) || rd.GetInt64(1) != recepcionOperadorId || rd.GetString(2) != "Socio Vigente")
                                        throw new Exception("Origen, operador o nombre histórico incorrectos.");
                                    // El reloj del cliente está fijado en 2026-07-05 16:00 UTC: si la hora viniera del cliente la diferencia sería enorme.
                                    if (rd.GetInt32(3) > 120 || rd.GetInt32(4) > 120)
                                        throw new Exception("FechaHora/FechaUtc no corresponden a la hora del servidor (dif " + rd.GetInt32(3) + "s/" + rd.GetInt32(4) + "s).");
                                }
                            }
                        }
                    });

                    Ejecutar(resultados, "SQL: lectura repetida dentro de la ventana de 5 minutos no crea otra entrada", () =>
                    {
                        long id = IdSocio(adminCs, "Socio Vigente");
                        long existente = Escalar(adminCs, "SELECT MAX(id) FROM dbo.Asistencias WHERE IdMiembro = " + id + ";");
                        for (int i = 0; i < 3; i++)
                        {
                            ResultadoAcceso r = puestoA.RegistrarPorHuella(id);
                            if (!r.Decision.PuedeAdmitir || r.AsistenciaRegistrada || !r.YaRegistradaEnVentana || r.AsistenciaId != existente || !r.FechaHoraServidor.HasValue)
                                throw new Exception("La lectura repetida no se reconoció como duplicada (iteración " + i + ").");
                        }
                        // Otro puesto con su propio servicio también respeta la ventana (garantía en servidor, no en la UI).
                        ServicioAsistencia puestoB = CrearServicioRuntime(runtimeCs, impersonarUsuario, TimeSpan.FromMinutes(5));
                        ResultadoAcceso rb = puestoB.RegistrarPorHuella(id);
                        if (rb.AsistenciaRegistrada || !rb.YaRegistradaEnVentana)
                            throw new Exception("Un segundo puesto duplicó la entrada dentro de la ventana.");
                        if (ContarAsistencias(adminCs, id) != 1) throw new Exception("Se multiplicaron entradas dentro de la ventana.");
                    });

                    Ejecutar(resultados, "SQL: pasada la ventana (entrada previa con más de 5 minutos) se registra una nueva entrada", () =>
                    {
                        long id = IdSocio(adminCs, "Socio Vigente");
                        Ejecutar(adminCs, "UPDATE dbo.Asistencias SET FechaUtc = DATEADD(MINUTE, -6, FechaUtc), FechaHora = DATEADD(MINUTE, -6, FechaHora) WHERE IdMiembro = " + id + ";");
                        ResultadoAcceso r = puestoA.RegistrarPorHuella(id);
                        if (!r.AsistenciaRegistrada || r.YaRegistradaEnVentana)
                            throw new Exception("Tras la ventana no se registró una nueva entrada.");
                        if (ContarAsistencias(adminCs, id) != 2) throw new Exception("Se esperaban 2 entradas tras la ventana.");
                    });

                    Ejecutar(resultados, "SQL: ventana configurable (1 minuto) respeta el valor configurado", () =>
                    {
                        long id = IdSocio(adminCs, "Socio Vence Hoy");
                        ServicioAsistencia corto = CrearServicioRuntime(runtimeCs, impersonarUsuario, TimeSpan.FromMinutes(1));
                        Ejecutar(adminCs, "UPDATE dbo.Asistencias SET FechaUtc = DATEADD(SECOND, -90, FechaUtc) WHERE IdMiembro = " + id + ";");
                        // Entrada de hace 90 s: dentro de la ventana de 5 min (duplicada) pero fuera de la de 1 min (nueva).
                        ResultadoAcceso conLarga = puestoA.RegistrarPorHuella(id);
                        ResultadoAcceso conCorta = corto.RegistrarPorHuella(id);
                        if (conLarga.AsistenciaRegistrada || !conLarga.YaRegistradaEnVentana || !conCorta.AsistenciaRegistrada || ContarAsistencias(adminCs, id) != 2)
                            throw new Exception("La ventana configurada no se aplicó (larga=" + conLarga.AsistenciaRegistrada + ", corta=" + conCorta.AsistenciaRegistrada + ").");
                    });

                    for (int ronda = 1; ronda <= 3; ronda++)
                    {
                        int r0 = ronda;
                        Ejecutar(resultados, "SQL: " + 8 + " lecturas concurrentes del mismo socio desde conexiones distintas crean exactamente 1 entrada (ronda " + r0 + ")", () =>
                        {
                            long id = IdSocio(adminCs, "Socio Concurrente " + r0);
                            const int hilos = 8;
                            ResultadoAcceso[] res = new ResultadoAcceso[hilos];
                            Exception[] errores = new Exception[hilos];
                            using (Barrier barrera = new Barrier(hilos))
                            {
                                Thread[] ts = new Thread[hilos];
                                for (int i = 0; i < hilos; i++)
                                {
                                    int k = i;
                                    ts[k] = new Thread(() =>
                                    {
                                        try
                                        {
                                            ServicioAsistencia puesto = CrearServicioRuntime(runtimeCs, impersonarUsuario, TimeSpan.FromMinutes(5));
                                            barrera.SignalAndWait();
                                            res[k] = puesto.RegistrarPorHuella(id);
                                        }
                                        catch (Exception ex) { errores[k] = ex; }
                                    });
                                    ts[k].Start();
                                }
                                foreach (Thread t in ts) t.Join();
                            }
                            Exception err = errores.FirstOrDefault(e => e != null);
                            if (err != null) throw new Exception("Excepción concurrente: " + err.GetType().Name + ": " + err.Message);
                            if (res.Any(x => x == null || x.Decision.Estado != EstadoDecisionAcceso.Admitir))
                                throw new Exception("Alguna lectura concurrente no admitió: " + string.Join(",", res.Select(x => x == null ? "null" : x.Decision.Estado + ":" + x.Decision.DetalleTecnico)));
                            int registradas = res.Count(x => x.AsistenciaRegistrada);
                            int duplicadas = res.Count(x => x.YaRegistradaEnVentana);
                            long filas = ContarAsistencias(adminCs, id);
                            if (registradas != 1 || duplicadas != hilos - 1 || filas != 1)
                                throw new Exception("Concurrencia: registradas=" + registradas + ", duplicadas=" + duplicadas + ", filas=" + filas);
                            if (res.Select(x => x.AsistenciaId).Distinct().Count() != 1)
                                throw new Exception("Las lecturas concurrentes no apuntan a la misma entrada.");
                        });
                    }

                    Ejecutar(resultados, "SQL: renovación desde otro puesto (otra conexión) se refleja al instante sin caché", () =>
                    {
                        long id = IdSocio(adminCs, "Socio Vencido Renueva");
                        ResultadoAcceso antes = puestoA.RegistrarPorHuella(id);
                        if (antes.Decision.Estado != EstadoDecisionAcceso.Vencido || antes.AsistenciaRegistrada)
                            throw new Exception("Antes de renovar se esperaba Vencido: " + antes.Decision.Estado);

                        // Puesto B (caja, conexión de administración): cobra la renovación real por Miembro_Conexion.
                        using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                        {
                            long idPlan = Escalar(adminCs, "SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Base';");
                            ResultadoRegistroPago pago = new Miembro_Conexion(adminCs).RegistrarPagoIdempotente(
                                new SolicitudCobro(id, idPlan, CobroReferencia.GenerarNueva(), DateTime.Now, null));
                            if (!pago.Exitoso) throw new Exception("La renovación en el puesto B falló: " + pago.MotivoFallo);
                        }

                        ResultadoAcceso despues = puestoA.RegistrarPorHuella(id);
                        if (despues.Decision.Estado != EstadoDecisionAcceso.Admitir || !despues.AsistenciaRegistrada)
                            throw new Exception("Tras renovar en otro puesto se esperaba Admitir y entrada: " + despues.Decision.Estado + " " + despues.Decision.Motivo);
                    });

                    Ejecutar(resultados, "SQL: baja desde otro puesto se refleja al instante (NoEncontrado) y conserva el historial", () =>
                    {
                        long id = IdSocio(adminCs, "Socio Baja");
                        ResultadoAcceso antes = puestoA.RegistrarPorHuella(id);
                        if (!antes.AsistenciaRegistrada) throw new Exception("Antes de la baja se esperaba entrada registrada: " + antes.Decision.Estado);
                        long idAsistencia = antes.AsistenciaId.Value;

                        using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                        {
                            if (!new Miembro_Conexion(adminCs).EliminarUsuario(id))
                                throw new Exception("La baja en el puesto B no eliminó al socio.");
                        }

                        ResultadoAcceso despues = puestoA.RegistrarPorHuella(id);
                        if (despues.Decision.Estado != EstadoDecisionAcceso.NoEncontrado || despues.AsistenciaRegistrada || despues.YaRegistradaEnVentana)
                            throw new Exception("Tras la baja se esperaba NoEncontrado sin entrada: " + despues.Decision.Estado);

                        long conservada = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.Asistencias WHERE id = " + idAsistencia + " AND IdMiembro IS NULL AND NombreSocioHistorico = N'Socio Baja';");
                        if (conservada != 1) throw new Exception("La baja no conservó la entrada histórica con IdMiembro NULL.");
                    });

                    Ejecutar(resultados, "SQL: entrada manual con login restringido registra origen MANUAL, operador, motivo y auditoría atómica", () =>
                    {
                        long id = IdSocio(adminCs, "Socio Manual");
                        ResultadoAcceso r = puestoA.RegistrarManual(id, "Lector sin respuesta en recepción");
                        if (!r.Decision.PuedeAdmitir || !r.AsistenciaRegistrada || r.Origen != OrigenAsistencia.Manual)
                            throw new Exception("Manual no registró: " + r.Decision.Estado + " " + r.Decision.DetalleTecnico);
                        long fila = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.Asistencias WHERE id = " + r.AsistenciaId.Value +
                            " AND Origen = N'MANUAL' AND OperadorId = " + recepcionOperadorId + " AND OperadorUsuario = N'recep.sql.asis' AND Motivo = N'Lector sin respuesta en recepción';");
                        long audit = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ASISTENCIA_MANUAL' AND categoria = N'ACCESO' AND entidad = N'Asistencia' AND entidadId = " + r.AsistenciaId.Value +
                            " AND operadorId = " + recepcionOperadorId + " AND operadorRol = N'recepcion' AND resultado = N'EXITOSO' AND detalle LIKE N'%Resultado=REGISTRADA%' AND motivo = N'Lector sin respuesta en recepción';");
                        if (fila != 1 || audit != 1) throw new Exception("Fila manual=" + fila + ", auditoría=" + audit);

                        ResultadoAcceso repetida = puestoA.RegistrarManual(id, "Segundo intento manual");
                        if (repetida.AsistenciaRegistrada || !repetida.YaRegistradaEnVentana || ContarAsistencias(adminCs, id) != 1)
                            throw new Exception("La entrada manual repetida dentro de la ventana duplicó la asistencia.");
                        long auditDup = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ASISTENCIA_MANUAL' AND detalle LIKE N'%SocioId=" + id + ";%DUPLICADA_EN_VENTANA%';");
                        if (auditDup != 1) throw new Exception("El intento manual duplicado no quedó auditado.");
                    });

                    Ejecutar(resultados, "SQL: entrada manual de socio vencido usa la misma decisión, no registra y audita DENEGADO", () =>
                    {
                        long id = IdSocio(adminCs, "Socio Manual Vencido");
                        ResultadoAcceso r = puestoA.RegistrarManual(id, "Lector sin respuesta en recepción");
                        if (r.Decision.Estado != EstadoDecisionAcceso.Vencido || r.AsistenciaRegistrada || ContarAsistencias(adminCs, id) != 0)
                            throw new Exception("Manual de vencido: " + r.Decision.Estado + ", registrada=" + r.AsistenciaRegistrada);
                        long audit = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ASISTENCIA_MANUAL' AND resultado = N'DENEGADO' AND entidadId IS NULL AND detalle LIKE N'%SocioId=" + id + ";%Decision=Vencido%NO_ADMITIDO%';");
                        if (audit != 1) throw new Exception("No se auditó el intento manual denegado.");
                    });

                    Ejecutar(resultados, "SQL: si la auditoría falla, la entrada manual se revierte completa y el resultado es DatosNoDisponibles", () =>
                    {
                        long id = IdSocio(adminCs, "Socio Atomicidad");
                        string principal = string.IsNullOrWhiteSpace(impersonarUsuario) ? null : impersonarUsuario;
                        if (principal == null)
                        {
                            using (SqlConnection c = new SqlConnection(runtimeCs))
                            {
                                c.Open();
                                using (SqlCommand cmd = new SqlCommand("SELECT USER_NAME();", c)) principal = (string)cmd.ExecuteScalar();
                            }
                        }
                        string q = "[" + principal.Replace("]", "]]") + "]";
                        Ejecutar(adminCs, "DENY INSERT ON dbo.AuditoriaOperaciones TO " + q + ";");
                        try
                        {
                            ResultadoAcceso r = puestoA.RegistrarManual(id, "Lector sin respuesta en recepción");
                            if (r.Decision.Estado != EstadoDecisionAcceso.DatosNoDisponibles || r.AsistenciaRegistrada)
                                throw new Exception("Con la auditoría bloqueada se esperaba DatosNoDisponibles: " + r.Decision.Estado);
                        }
                        finally
                        {
                            Ejecutar(adminCs, "REVOKE INSERT ON dbo.AuditoriaOperaciones TO " + q + ";");
                        }
                        if (ContarAsistencias(adminCs, id) != 0)
                            throw new Exception("La entrada manual quedó persistida sin su auditoría.");
                    });
                }

                Ejecutar(resultados, "SQL: entrada manual sin sesión no toca SQL (AutorizacionException) y no deja filas", () =>
                {
                    SesionOperador.Cerrar();
                    long id = IdSocio(adminCs, "Socio Atomicidad");
                    AssertLanza<AutorizacionException>(() => puestoA.RegistrarManual(id, "Lector sin respuesta en recepción"));
                    AssertLanza<AutorizacionException>(() => puestoA.RegistrarPorHuella(id));
                    if (ContarAsistencias(adminCs, id) != 0) throw new Exception("Se registró asistencia sin sesión.");
                });
            }
            finally
            {
                SesionOperador.Cerrar();
                SesionOperador.RestablecerRelojPorDefecto();
                Autorizacion.RestablecerValidadorPorDefecto();
            }

            return resultados;
        }

        /// <summary>
        /// Se invoca con la base de pruebas OFFLINE: SQL caído real. Debe devolver DatosNoDisponibles sin excepción.
        /// </summary>
        public static List<AsistenciaTestResultado> EjecutarPruebaSqlCaido(string runtimeCs, string impersonarUsuario, long idMiembro, long recepcionOperadorId)
        {
            List<AsistenciaTestResultado> resultados = new List<AsistenciaTestResultado>();
            DateTime relojUtc = new DateTime(2026, 7, 5, 16, 0, 0, DateTimeKind.Utc);
            SesionOperador.ConfigurarRelojUtc(() => relojUtc);
            Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "recep.sql.asis", "Recepcion SQL Asistencia", RolOperador.Recepcion, true, false, relojUtc));
            OperadorAutenticado opRecep = new OperadorAutenticado(recepcionOperadorId, "recep.sql.asis", "Recepcion SQL Asistencia", RolOperador.Recepcion, relojUtc);
            try
            {
                using (SesionOperador.UsarContextoTemporal(opRecep, relojUtc))
                {
                    Ejecutar(resultados, "SQL caído (base OFFLINE): huella y manual devuelven DatosNoDisponibles y no admiten", () =>
                    {
                        ServicioAsistencia svc = CrearServicioRuntime(runtimeCs, impersonarUsuario, TimeSpan.FromMinutes(5));
                        ResultadoAcceso h = svc.RegistrarPorHuella(idMiembro);
                        ResultadoAcceso m = svc.RegistrarManual(idMiembro, "Lector sin respuesta en recepción");
                        if (h.Decision.Estado != EstadoDecisionAcceso.DatosNoDisponibles || m.Decision.Estado != EstadoDecisionAcceso.DatosNoDisponibles)
                            throw new Exception("Con la base OFFLINE se esperaba DatosNoDisponibles: " + h.Decision.Estado + "/" + m.Decision.Estado);
                        if (h.Decision.PuedeAdmitir || m.Decision.PuedeAdmitir || h.AsistenciaRegistrada || m.AsistenciaRegistrada)
                            throw new Exception("Con SQL caído se admitió o registró.");
                        if (!h.Decision.AccionSugerida.Contains("papel"))
                            throw new Exception("La acción no remite a la contingencia en papel.");
                    });
                }
            }
            finally
            {
                SesionOperador.Cerrar();
                SesionOperador.RestablecerRelojPorDefecto();
                Autorizacion.RestablecerValidadorPorDefecto();
            }

            return resultados;
        }

        private static long IdSocio(string cs, string nombre)
        {
            using (SqlConnection conn = new SqlConnection(cs))
            {
                conn.Open();
                using (SqlCommand cmd = new SqlCommand("SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = @N;", conn))
                {
                    cmd.Parameters.Add("@N", SqlDbType.NVarChar, 100).Value = nombre;
                    object v = cmd.ExecuteScalar();
                    if (v == null || v == DBNull.Value) throw new Exception("Socio sintético no encontrado: " + nombre);
                    return Convert.ToInt64(v, CultureInfo.InvariantCulture);
                }
            }
        }

        private static long ContarAsistencias(string cs, long idMiembro)
        {
            return Escalar(cs, "SELECT COUNT_BIG(*) FROM dbo.Asistencias WHERE IdMiembro = " + idMiembro.ToString(CultureInfo.InvariantCulture) + ";");
        }

        private static long Escalar(string cs, string sql)
        {
            using (SqlConnection conn = new SqlConnection(cs))
            {
                conn.Open();
                using (SqlCommand cmd = new SqlCommand(sql, conn))
                {
                    object v = cmd.ExecuteScalar();
                    return v != null && v != DBNull.Value ? Convert.ToInt64(v, CultureInfo.InvariantCulture) : 0L;
                }
            }
        }

        private static void Ejecutar(string cs, string sql)
        {
            using (SqlConnection conn = new SqlConnection(cs))
            {
                conn.Open();
                using (SqlCommand cmd = new SqlCommand(sql, conn))
                {
                    cmd.ExecuteNonQuery();
                }
            }
        }

        private static void Ejecutar(List<AsistenciaTestResultado> resultados, string nombre, Action accion)
        {
            try
            {
                accion();
                resultados.Add(new AsistenciaTestResultado { Nombre = nombre, Exito = true, Detalle = "OK" });
            }
            catch (Exception ex)
            {
                resultados.Add(new AsistenciaTestResultado { Nombre = nombre, Exito = false, Detalle = ex.GetType().Name + ": " + ex.Message });
            }
        }

        private static void AssertLanza<TException>(Action accion)
            where TException : Exception
        {
            try
            {
                accion();
            }
            catch (TException)
            {
                return;
            }
            catch (Exception ex)
            {
                throw new Exception("Se esperaba " + typeof(TException).Name + " pero lanzó " + ex.GetType().Name + ": " + ex.Message);
            }

            throw new Exception("No lanzó la excepción esperada: " + typeof(TException).Name);
        }
    }
}
'@

        $coreDir = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core"
        $segDir = Join-Path $coreDir "Seguridad"
        $segFiles = Get-ChildItem -LiteralPath $segDir -Filter "*.cs" -File | ForEach-Object { $_.FullName }
        $sourceFiles = @(
            (Join-Path $coreDir "Membresias_agregar.cs"),
            (Join-Path $coreDir "Membresias_conexion.cs"),
            (Join-Path $coreDir "Visitas_agregar.cs"),
            (Join-Path $coreDir "Visitas_conexion.cs"),
            (Join-Path $coreDir "Miembros_agregar.cs"),
            (Join-Path $coreDir "Miembros_Conexion.cs"),
            (Join-Path $coreDir "Pagos_agregar.cs"),
            (Join-Path $coreDir "Pagos_conexion.cs"),
            (Join-Path $coreDir "VigenciaCalculador.cs"),
            (Join-Path $coreDir "NotificadorCambioMiembro.cs"),
            (Join-Path $coreDir "Asistencia.cs")
        ) + $segFiles + @($harnessPath)

        try {
            [System.IO.File]::WriteAllText($harnessPath, $harnessCode, (New-Object System.Text.UTF8Encoding($false)))
            $cscArgs = @("/nologo", "/target:library", "/langversion:7.3", "/out:$tempDll", "/r:System.dll", "/r:System.Data.dll", "/r:System.Configuration.dll", "/r:System.Xml.dll", "/r:System.Core.dll") + $sourceFiles
            $compileOut = & $cscExe @cscArgs 2>&1
            if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $tempDll)) {
                $asmBytes = [System.IO.File]::ReadAllBytes($tempDll)
                $compiledAssembly = [System.Reflection.Assembly]::Load($asmBytes)
                Assert-Check "Compilación en fresco (C# 7.3) de Gym_System.Core + AsistenciaHarness" $true "Compilado con $cscExe"
            } else {
                Assert-Check "Compilación en fresco (C# 7.3) de Gym_System.Core + AsistenciaHarness" $false "Error compilando: $($compileOut -join '; ')"
            }
        } finally {
            if ($tempDir -and (Test-Path -LiteralPath $tempDir)) {
                Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }

    if ($null -ne $compiledAssembly) {
        $runnerType = $compiledAssembly.GetType("Gym_System.Tests.AsistenciaSuiteRunner")
        $memResults = $runnerType.GetMethod("EjecutarPruebasEnMemoria").Invoke($null, $null)
        foreach ($r in $memResults) {
            Assert-Check $r.Nombre ([bool]$r.Exito) $r.Detalle
        }
    }

    # ---------------------------------------------------------
    # Sección 3: SQL Server en vivo
    # ---------------------------------------------------------
    Write-Host "`n--- Sección 3: Pruebas SQL Server en vivo (-SqlServerInstance / -RequireSql) ---" -ForegroundColor Yellow

    if ([string]::IsNullOrWhiteSpace($SqlServerInstance)) {
        if ($RequireSql) {
            Assert-Check "Parámetro -SqlServerInstance requerido" $false "Se indicó -RequireSql sin -SqlServerInstance."
        } else {
            Write-Host "[SKIP] Pruebas SQL en vivo omitidas (no se indicó -SqlServerInstance). En CI se ejecutan con -RequireSql." -ForegroundColor DarkYellow
            Write-Host "       powershell -NoProfile -ExecutionPolicy Bypass -File scripts/test-asistencia.ps1 -SqlServerInstance '(localdb)\MSSQLLocalDB' -RequireSql" -ForegroundColor DarkYellow
        }
    } else {
        $suffix = [System.Guid]::NewGuid().ToString("N").Substring(0, 8)
        $testDbName = "SistemaGimnasio_TestAsis_$suffix"
        $cleanDbName = "SistemaGimnasio_TestAsisClean_$suffix"
        $rollbackDbName = "SistemaGimnasio_TestAsisRb_$suffix"
        $runtimeLogin = "GymAppAsisRt_$suffix"
        $claveRuntime = "GymRt#2026!" + [System.Guid]::NewGuid().ToString("N").Substring(0, 10)
        $pwdKey = "Pass" + "word"

        $masterBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
        $masterBuilder["Data Source"] = $SqlServerInstance
        $masterBuilder["Initial Catalog"] = "master"
        $masterBuilder["Connect Timeout"] = 15
        $masterBuilder["TrustServerCertificate"] = $true
        if ([string]::IsNullOrWhiteSpace($SqlUser)) {
            $masterBuilder["Integrated Security"] = $true
        } else {
            $masterBuilder["Integrated Security"] = $false
            $masterBuilder["User ID"] = $SqlUser
            $masterBuilder[$pwdKey] = $SqlPassword
        }

        $adminDbBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($masterBuilder.ConnectionString)
        $adminDbBuilder["Initial Catalog"] = $testDbName
        $cleanDbBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($masterBuilder.ConnectionString)
        $cleanDbBuilder["Initial Catalog"] = $cleanDbName
        $rollbackDbBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($masterBuilder.ConnectionString)
        $rollbackDbBuilder["Initial Catalog"] = $rollbackDbName

        $runtimeDbBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
        $runtimeDbBuilder["Data Source"] = $SqlServerInstance
        $runtimeDbBuilder["Initial Catalog"] = $testDbName
        $runtimeDbBuilder["Integrated Security"] = $false
        $runtimeDbBuilder["User ID"] = $runtimeLogin
        $runtimeDbBuilder[$pwdKey] = $claveRuntime
        $runtimeDbBuilder["Connect Timeout"] = 15
        $runtimeDbBuilder["TrustServerCertificate"] = $true

        # Conexión sin pool para EXECUTE AS USER (una conexión impersonada no puede volver al pool).
        $impersonatedBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($adminDbBuilder.ConnectionString)
        $impersonatedBuilder["Pooling"] = $false
        $impersonatedBuilder["Connect Timeout"] = 5

        $createdDbs = New-Object System.Collections.Generic.List[string]
        $loginCreated = $false
        $isIntegratedOnly = $false

        try {
            $masterConn = New-Object System.Data.SqlClient.SqlConnection($masterBuilder.ConnectionString)
            $masterConn.Open()
            try {
                $isIntegratedOnly = ([int](Invoke-SqlScalar -Connection $masterConn -Sql "SELECT CAST(SERVERPROPERTY('IsIntegratedSecurityOnly') AS INT);") -eq 1)
                foreach ($db in @($testDbName, $cleanDbName, $rollbackDbName)) {
                    [void](Invoke-SqlScalar -Connection $masterConn -Sql "CREATE DATABASE [$db];")
                    $createdDbs.Add($db)
                }
                [void](Invoke-SqlScalar -Connection $masterConn -Sql ("CREATE LOGIN [$runtimeLogin] WITH PASS" + "WORD = N'$claveRuntime', CHECK_POLICY = ON, CHECK_EXPIRATION = OFF;"))
                $loginCreated = $true
            } finally {
                $masterConn.Close()
                $masterConn.Dispose()
            }

            # 3a. Instalación limpia + 004 sobre esquema completo con rol existente (concede permisos)
            $cleanConn = New-Object System.Data.SqlClient.SqlConnection($cleanDbBuilder.ConnectionString)
            $cleanConn.Open()
            try {
                $schemaIsolated = [System.Text.RegularExpressions.Regex]::Replace($schemaText, '(?im)^\s*USE\s+master\s*;.*$', '')
                $schemaIsolated = [System.Text.RegularExpressions.Regex]::Replace($schemaIsolated, '(?is)IF\s+DB_ID\s*\(\s*''SistemaGimnasio''\s*\)\s*IS\s*NULL\s*BEGIN\s*CREATE\s+DATABASE\s+SistemaGimnasio;\s*END', '')
                $schemaIsolated = [System.Text.RegularExpressions.Regex]::Replace($schemaIsolated, '(?im)^\s*USE\s+SistemaGimnasio\s*;', "USE [$cleanDbName];")
                Invoke-SqlBatches -Connection $cleanConn -SqlScript $schemaIsolated

                $cleanOk = ([int](Invoke-SqlScalar -Connection $cleanConn -Sql @"
SELECT CASE WHEN OBJECT_ID(N'dbo.Asistencias', N'U') IS NOT NULL
    AND EXISTS (SELECT 1 FROM sys.foreign_keys WHERE name = N'FK_Asistencias_Miembro' AND parent_object_id = OBJECT_ID(N'dbo.Asistencias') AND delete_referential_action = 2)
    AND EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_Asistencias_ManualConOperador')
    AND EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_Asistencias_IdMiembro_FechaUtc' AND object_id = OBJECT_ID(N'dbo.Asistencias'))
THEN 1 ELSE 0 END;
"@) -eq 1)
                Assert-Check "SQL: instalación limpia de database/SistemaGimnasio.sql crea dbo.Asistencias" $cleanOk "Tabla, FK ON DELETE SET NULL, CHECK manual e índice de ventana presentes"

                $chkSql = @"
SET NOCOUNT ON;
DECLARE @ok INT = 0;
BEGIN TRY
    INSERT INTO dbo.Miembros (nombre, fechaRegistro) VALUES (N'Socio Check', SYSDATETIME());
    DECLARE @m BIGINT = SCOPE_IDENTITY();
    BEGIN TRY INSERT INTO dbo.Asistencias (IdMiembro, Origen, NombreSocioHistorico) VALUES (@m, N'MANUAL', N'Socio Check'); END TRY BEGIN CATCH IF ERROR_NUMBER() = 547 SET @ok += 1; END CATCH;
    BEGIN TRY INSERT INTO dbo.Asistencias (IdMiembro, Origen, NombreSocioHistorico) VALUES (@m, N'OTRO', N'Socio Check'); END TRY BEGIN CATCH IF ERROR_NUMBER() = 547 SET @ok += 1; END CATCH;
    INSERT INTO dbo.Asistencias (IdMiembro, Origen, NombreSocioHistorico) VALUES (@m, N'HUELLA', N'Socio Check');
    IF EXISTS (SELECT 1 FROM dbo.Asistencias WHERE IdMiembro = @m AND ABS(DATEDIFF(SECOND, FechaHora, SYSDATETIME())) < 60 AND ABS(DATEDIFF(SECOND, FechaUtc, SYSUTCDATETIME())) < 60) SET @ok += 1;
    DELETE FROM dbo.Asistencias WHERE IdMiembro = @m;
    DELETE FROM dbo.Miembros WHERE id = @m;
END TRY BEGIN CATCH SET @ok = -100; END CATCH;
SELECT @ok;
"@
                $chkOk = ([int](Invoke-SqlScalar -Connection $cleanConn -Sql $chkSql) -eq 3)
                Assert-Check "SQL: CHECKs rechazan manual sin operador/motivo y origen inválido; defaults usan hora del servidor" $chkOk "CK_Asistencias_ManualConOperador, CK_Asistencias_Origen y DEFAULT SYSDATETIME/SYSUTCDATETIME"

                [void](Invoke-SqlScalar -Connection $cleanConn -Sql "CREATE ROLE [rl_GymAppRuntime]; DROP TABLE dbo.Asistencias;")
                Invoke-SqlBatches -Connection $cleanConn -SqlScript $mig004Text
                Invoke-SqlBatches -Connection $cleanConn -SqlScript $mig004Text
                $permOk = ([int](Invoke-SqlScalar -Connection $cleanConn -Sql @"
SELECT CASE WHEN OBJECT_ID(N'dbo.Asistencias', N'U') IS NOT NULL AND (
    SELECT COUNT(*) FROM sys.database_permissions p
    WHERE p.major_id = OBJECT_ID(N'dbo.Asistencias') AND p.grantee_principal_id = DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime')
      AND ((p.permission_name IN (N'SELECT', N'INSERT') AND p.state = 'G') OR (p.permission_name IN (N'UPDATE', N'DELETE') AND p.state = 'D'))
) = 4 THEN 1 ELSE 0 END;
"@) -eq 1)
                Assert-Check "SQL: migración 004 (2 ejecuciones) sobre esquema completo concede SELECT/INSERT y DENY UPDATE/DELETE al rol existente" $permOk "Idempotente y con permisos append-only"
            } finally {
                $cleanConn.Close()
                $cleanConn.Dispose()
            }

            # 3b. Rollback atómico de 004 ante falla intermedia
            $rbConn = New-Object System.Data.SqlClient.SqlConnection($rollbackDbBuilder.ConnectionString)
            $rbConn.Open()
            try {
                [void](Invoke-SqlScalar -Connection $rbConn -Sql @"
CREATE TABLE dbo.Miembros (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, nombre NVARCHAR(100) NOT NULL);
CREATE TABLE dbo.Operadores (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY);
CREATE TABLE dbo.AuditoriaOperaciones (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY);
CREATE TABLE dbo.Asistencias (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, IdMiembro BIGINT NULL, FechaHora DATETIME2(3) NOT NULL DEFAULT SYSDATETIME(), FechaUtc DATETIME2(3) NOT NULL DEFAULT SYSUTCDATETIME());
INSERT INTO dbo.Asistencias (IdMiembro) VALUES (999999);
ALTER TABLE dbo.Asistencias WITH NOCHECK ADD CONSTRAINT FK_Asistencias_Miembro FOREIGN KEY (IdMiembro) REFERENCES dbo.Miembros(id);
"@)
                $rbFailed = $false
                try { Invoke-SqlBatches -Connection $rbConn -SqlScript $mig004Text } catch { $rbFailed = $true }
                $rbClean = ([int](Invoke-SqlScalar -Connection $rbConn -Sql "SELECT CASE WHEN EXISTS (SELECT 1 FROM sys.foreign_keys WHERE name = N'FK_Asistencias_Miembro' AND delete_referential_action = 0) AND NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_Asistencias_IdMiembro_FechaUtc') AND @@TRANCOUNT = 0 THEN 1 ELSE 0 END;") -eq 1)
                Assert-Check "SQL: migración 004 se revierte completa ante falla intermedia" ($rbFailed -and $rbClean) "La FK con huérfano falla al re-crearse y la FK original se conserva sin cambios parciales"
            } finally {
                $rbConn.Close()
                $rbConn.Dispose()
            }

            # 3c. Base legada -> 001 + 002 + 003 + 004 (dos veces) + privilegios mínimos + datos sintéticos
            $adminConn = New-Object System.Data.SqlClient.SqlConnection($adminDbBuilder.ConnectionString)
            $adminConn.Open()
            $adminOpId = 0L
            $recepOpId = 0L
            try {
                [void](Invoke-SqlScalar -Connection $adminConn -Sql @"
CREATE TABLE dbo.Membresias (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, nombre NVARCHAR(100) NOT NULL, duracion INT NOT NULL, precio DECIMAL(10,2) NOT NULL, unidadDuracion NVARCHAR(20) NOT NULL);
CREATE TABLE dbo.Miembros (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, nombre NVARCHAR(100) NOT NULL, telefono NVARCHAR(20) NULL, direccion NVARCHAR(200) NULL, edad INT NULL, estado NVARCHAR(20) NULL DEFAULT ('Activo'), fechaRegistro DATETIME NOT NULL, fechaInicio DATETIME NULL, fechaFin DATETIME NULL, idMembresia BIGINT NULL, huella NVARCHAR(MAX) NULL);
CREATE TABLE dbo.Pagos (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, IdMembresia BIGINT NOT NULL, Fecha DATETIME NOT NULL, Monto DECIMAL(10,2) NOT NULL);
CREATE TABLE dbo.Visitas (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, nombre NVARCHAR(100) NOT NULL, fecha DATETIME NOT NULL, precio DECIMAL(10,2) NOT NULL);
ALTER TABLE dbo.Miembros ADD CONSTRAINT FK_Miembro_Membresia FOREIGN KEY(idMembresia) REFERENCES dbo.Membresias(id);
ALTER TABLE dbo.Pagos ADD CONSTRAINT FK_Pago_Membresia FOREIGN KEY(IdMembresia) REFERENCES dbo.Membresias(id) ON DELETE CASCADE;
INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES (N'Plan Mensual Base', 1, 500.00, N'Meses');
INSERT INTO dbo.Visitas (nombre, fecha, precio) VALUES (N'Visitante Sintetico', '2026-06-01', 50.00);
"@)
                Invoke-SqlBatches -Connection $adminConn -SqlScript $mig001Text
                Invoke-SqlBatches -Connection $adminConn -SqlScript $mig002Text
                Invoke-SqlBatches -Connection $adminConn -SqlScript $mig003Text
                Invoke-SqlBatches -Connection $adminConn -SqlScript $mig004Text
                Invoke-SqlBatches -Connection $adminConn -SqlScript $mig004Text

                $migOk = ([int](Invoke-SqlScalar -Connection $adminConn -Sql "SELECT CASE WHEN OBJECT_ID(N'dbo.Asistencias', N'U') IS NOT NULL AND (SELECT COUNT(*) FROM dbo.Visitas) = 1 AND (SELECT COUNT(*) FROM sys.foreign_keys WHERE name = N'FK_Asistencias_Miembro' AND delete_referential_action = 2) = 1 THEN 1 ELSE 0 END;") -eq 1)
                Assert-Check "SQL: base legada con 001..004 (004 dos veces) crea dbo.Asistencias sin tocar dbo.Visitas" $migOk "Migración idempotente; pases de día intactos"

                $adminOpId = [long](Invoke-SqlScalar -Connection $adminConn -Sql "INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) OUTPUT INSERTED.id VALUES (N'admin.sql.asis', N'Admin SQL Asistencia', N'admin', N'HASH_ASIS_TEST', N'SAL_ASIS_TEST');")
                $recepOpId = [long](Invoke-SqlScalar -Connection $adminConn -Sql "INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) OUTPUT INSERTED.id VALUES (N'recep.sql.asis', N'Recepcion SQL Asistencia', N'recepcion', N'HASH_RECEP_ASIS', N'SAL_RECEP_ASIS');")

                [void](Invoke-SqlScalar -Connection $adminConn -Sql @"
DECLARE @Hoy DATE = CAST(SYSDATETIME() AS DATE);
DECLARE @Plan BIGINT = (SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Base');
INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia) VALUES
    (N'Socio Vigente', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan),
    (N'Socio Vence Hoy', N'Activo', '2026-01-01', DATEADD(DAY, -30, @Hoy), @Hoy, @Plan),
    (N'Socio Sin Plan', N'Sin Membresía', '2026-01-01', NULL, NULL, NULL),
    (N'Socio Futuro', N'Activo', '2026-01-01', DATEADD(DAY, 2, @Hoy), DATEADD(DAY, 32, @Hoy), @Plan),
    (N'Socio Vencido Renueva', N'Activo', '2026-01-01', DATEADD(DAY, -31, @Hoy), DATEADD(DAY, -1, @Hoy), @Plan),
    (N'Socio Baja', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan),
    (N'Socio Concurrente 1', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan),
    (N'Socio Concurrente 2', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan),
    (N'Socio Concurrente 3', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan),
    (N'Socio Manual', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan),
    (N'Socio Manual Vencido', N'Activo', '2026-01-01', DATEADD(DAY, -40, @Hoy), DATEADD(DAY, -10, @Hoy), @Plan),
    (N'Socio Atomicidad', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan),
    (N'Socio Cascada', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan);
SELECT 1;
"@)

                $lpRendered = $leastPrivText.Replace('$(AppSqlUser)', $runtimeLogin)
                Invoke-SqlBatches -Connection $adminConn -SqlScript $lpRendered

                $lpPermOk = ([int](Invoke-SqlScalar -Connection $adminConn -Sql @"
SELECT CASE WHEN (
    SELECT COUNT(*) FROM sys.database_permissions p
    WHERE p.major_id = OBJECT_ID(N'dbo.Asistencias') AND p.grantee_principal_id = DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime')
      AND ((p.permission_name IN (N'SELECT', N'INSERT') AND p.state = 'G') OR (p.permission_name IN (N'UPDATE', N'DELETE') AND p.state = 'D'))
) = 4 AND IS_ROLEMEMBER(N'rl_GymAppRuntime', N'$runtimeLogin') = 1 THEN 1 ELSE 0 END;
"@) -eq 1)
                Assert-Check "SQL: Configure-SqlLeastPrivilege.sql deja dbo.Asistencias en SELECT/INSERT + DENY UPDATE/DELETE" $lpPermOk "rl_GymAppRuntime append-only en asistencia y login de prueba miembro del rol"

                $runtimeRawSql = @"
SET NOCOUNT ON;
DECLARE @Denegados INT = 0;
DECLARE @IdCascada BIGINT = (SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = N'Socio Cascada');
INSERT INTO dbo.Asistencias (IdMiembro, Origen, NombreSocioHistorico) VALUES (@IdCascada, N'HUELLA', N'Socio Cascada');
DECLARE @IdAsis BIGINT = SCOPE_IDENTITY();
BEGIN TRY UPDATE dbo.Asistencias SET Origen = N'MANUAL' WHERE id = @IdAsis; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Denegados += 1; END CATCH;
BEGIN TRY DELETE FROM dbo.Asistencias WHERE id = @IdAsis; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Denegados += 1; END CATCH;
DELETE FROM dbo.Miembros WHERE id = @IdCascada;
DECLARE @CascadaOk INT = (SELECT COUNT(*) FROM dbo.Asistencias WHERE id = @IdAsis AND IdMiembro IS NULL AND NombreSocioHistorico = N'Socio Cascada');
SELECT CASE WHEN @Denegados = 2 AND @CascadaOk = 1 THEN 1 ELSE 0 END;
"@
                $rawOk = $false
                if (-not $isIntegratedOnly) {
                    $rtConn = New-Object System.Data.SqlClient.SqlConnection($runtimeDbBuilder.ConnectionString)
                    $rtConn.Open()
                    try { $rawOk = ([int](Invoke-SqlScalar -Connection $rtConn -Sql $runtimeRawSql) -eq 1) } finally { $rtConn.Close(); $rtConn.Dispose() }
                } else {
                    $rawOk = ([int](Invoke-SqlScalar -Connection $adminConn -Sql "EXECUTE AS USER = N'$runtimeLogin';`n$runtimeRawSql`nREVERT;") -eq 1)
                }
                $modoAuth = if ($isIntegratedOnly) { "EXECUTE AS USER [$runtimeLogin] (LocalDB, solo Windows)" } else { "login SQL dedicado [$runtimeLogin]" }
                Assert-Check "SQL: el login restringido inserta asistencia, recibe 229 en UPDATE/DELETE y la baja del socio aplica SET NULL" $rawOk "Verificado con $modoAuth"
            } finally {
                $adminConn.Close()
                $adminConn.Dispose()
            }

            # 3d. Suite C# en vivo con el login restringido
            $runtimeCsEff = if ($isIntegratedOnly) { $impersonatedBuilder.ConnectionString } else { $runtimeDbBuilder.ConnectionString }
            $impersonar = if ($isIntegratedOnly) { $runtimeLogin } else { "" }
            Write-Host "Modo de autenticación del puesto de recepción en pruebas: $modoAuth" -ForegroundColor Cyan

            if ($null -ne $compiledAssembly) {
                $runnerType = $compiledAssembly.GetType("Gym_System.Tests.AsistenciaSuiteRunner")
                $sqlResults = $runnerType.GetMethod("EjecutarPruebasSqlEnVivo").Invoke($null, @(
                    $adminDbBuilder.ConnectionString,
                    $runtimeCsEff,
                    $impersonar,
                    [long]$adminOpId,
                    [long]$recepOpId
                ))
                foreach ($r in $sqlResults) {
                    Assert-Check $r.Nombre ([bool]$r.Exito) $r.Detalle
                }

                # 3e. SQL caído real: base OFFLINE durante el acceso, luego ONLINE y sin filas nuevas
                $verifConn = New-Object System.Data.SqlClient.SqlConnection($adminDbBuilder.ConnectionString)
                $verifConn.Open()
                try {
                    $idVigente = [long](Invoke-SqlScalar -Connection $verifConn -Sql "SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = N'Socio Atomicidad';")
                    $antes = [long](Invoke-SqlScalar -Connection $verifConn -Sql "SELECT COUNT_BIG(*) FROM dbo.Asistencias;")
                } finally { $verifConn.Close(); $verifConn.Dispose() }

                [System.Data.SqlClient.SqlConnection]::ClearAllPools()
                Invoke-SqlNonQuery -ConnectionString $masterBuilder.ConnectionString -Sql "ALTER DATABASE [$testDbName] SET OFFLINE WITH ROLLBACK IMMEDIATE;"
                try {
                    $downResults = $runnerType.GetMethod("EjecutarPruebaSqlCaido").Invoke($null, @($runtimeCsEff, $impersonar, [long]$idVigente, [long]$recepOpId))
                    foreach ($r in $downResults) {
                        Assert-Check $r.Nombre ([bool]$r.Exito) $r.Detalle
                    }
                } finally {
                    Invoke-SqlNonQuery -ConnectionString $masterBuilder.ConnectionString -Sql "ALTER DATABASE [$testDbName] SET ONLINE;"
                    [System.Data.SqlClient.SqlConnection]::ClearAllPools()
                }

                $verifConn2 = New-Object System.Data.SqlClient.SqlConnection($adminDbBuilder.ConnectionString)
                $verifConn2.Open()
                try {
                    $despues = [long](Invoke-SqlScalar -Connection $verifConn2 -Sql "SELECT COUNT_BIG(*) FROM dbo.Asistencias;")
                } finally { $verifConn2.Close(); $verifConn2.Dispose() }
                Assert-Check "SQL caído: al volver ONLINE no hay entradas creadas durante la caída" ($antes -eq $despues) "Asistencias antes=$antes, después=$despues"
            } else {
                Assert-Check "SQL: suite C# en vivo" $false "No se pudo compilar el ensamblado C# para ejecutar pruebas SQL en vivo"
            }
        } finally {
            [System.Data.SqlClient.SqlConnection]::ClearAllPools()
            foreach ($db in $createdDbs) {
                try {
                    Invoke-SqlNonQuery -ConnectionString $masterBuilder.ConnectionString -Sql "IF DB_ID(N'$db') IS NOT NULL BEGIN ALTER DATABASE [$db] SET ONLINE; ALTER DATABASE [$db] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$db]; END;"
                } catch {
                    Write-Host "[WARN] No se pudo eliminar BD temporal [$db]: $($_.Exception.Message)" -ForegroundColor Yellow
                }
            }
            if ($loginCreated) {
                try {
                    Invoke-SqlNonQuery -ConnectionString $masterBuilder.ConnectionString -Sql "IF EXISTS (SELECT 1 FROM sys.server_principals WHERE name = N'$runtimeLogin') DROP LOGIN [$runtimeLogin];"
                } catch {
                    Write-Host "[WARN] No se pudo eliminar login temporal [$runtimeLogin]: $($_.Exception.Message)" -ForegroundColor Yellow
                }
            }
        }
    }
} catch {
    $errPos = if ($_.InvocationInfo) { $_.InvocationInfo.PositionMessage } else { "" }
    $inner = $_.Exception
    while ($null -ne $inner.InnerException) { $inner = $inner.InnerException }
    Assert-Check "Excepción no controlada en test-asistencia.ps1" $false "$($inner.GetType().FullName): $($inner.Message) $errPos"
}

Write-Host "`n=================================================================" -ForegroundColor Cyan
Write-Host " Comprobaciones ejecutadas: $($script:totalChecks) (Pasaron: $($script:passedChecks), Fallaron: $($script:failedChecks))" -ForegroundColor Cyan
if ($script:totalChecks -eq 0) {
    Write-Host " Validación Issue #9: FALLO (no se ejecutó ninguna comprobación)" -ForegroundColor Red
    Write-Host "=================================================================" -ForegroundColor Cyan
    exit 1
} elseif ($script:failedChecks -eq 0) {
    Write-Host " Validación Issue #9: TODAS LAS COMPROBACIONES PASARON (0 fallos)" -ForegroundColor Green
    Write-Host "=================================================================" -ForegroundColor Cyan
    exit 0
} else {
    Write-Host " Validación Issue #9: $($script:failedChecks) COMPROBACIÓN(ES) FALLARON" -ForegroundColor Red
    Write-Host "=================================================================" -ForegroundColor Cyan
    exit 1
}
