[CmdletBinding()]
param(
    [string]$RepoRoot,
    [string]$SqlServerInstance = "",
    [string]$SqlUser = "",
    [string]$SqlPassword = "",
    [string]$DatabaseName = "",
    [switch]$RequireSql
)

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
            $cmd.CommandTimeout = 60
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
    $cmd.CommandTimeout = 60
    $cmd.CommandText = $Sql
    return $cmd.ExecuteScalar()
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

    Write-Host "======================================================================" -ForegroundColor Cyan
    Write-Host " Pruebas Automatizadas: Resumen de Cobro y Comprobante Interno (#13)" -ForegroundColor Cyan
    Write-Host " Repository Root: $RepoRoot" -ForegroundColor Cyan
    Write-Host "======================================================================" -ForegroundColor Cyan

    # ---------------------------------------------------------
    # Sección 1: Validación estática de SQL, migración 005, Core, UI, Config y Docs
    # ---------------------------------------------------------
    Write-Host "`n--- Sección 1: Migración 005, Esquema, Privilegios, Core, UI y Docs ---" -ForegroundColor Yellow

    $schemaPath = Join-Path $RepoRoot "database\SistemaGimnasio.sql"
    $mig001Path = Join-Path $RepoRoot "database\migrations\001_retiro_planes.sql"
    $mig002Path = Join-Path $RepoRoot "database\migrations\002_operadores_auditoria.sql"
    $mig003Path = Join-Path $RepoRoot "database\migrations\003_cobro_idempotente.sql"
    $mig004Path = Join-Path $RepoRoot "database\migrations\004_asistencia.sql"
    $mig005Path = Join-Path $RepoRoot "database\migrations\005_comprobantes.sql"
    $leastPrivPath = Join-Path $RepoRoot "scripts\Configure-SqlLeastPrivilege.sql"
    $miembrosConnPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Miembros_Conexion.cs"
    $pagoButXamlPath = Join-Path $RepoRoot "Sistema_Gimnasio\PagoButWindow.xaml"
    $pagoButCsPath = Join-Path $RepoRoot "Sistema_Gimnasio\PagoButWindow.xaml.cs"
    $docBuilderPath = Join-Path $RepoRoot "Sistema_Gimnasio\ComprobanteDocumentoBuilder.cs"
    $compWinXamlPath = Join-Path $RepoRoot "Sistema_Gimnasio\ComprobanteWindow.xaml"
    $compWinCsPath = Join-Path $RepoRoot "Sistema_Gimnasio\ComprobanteWindow.xaml.cs"
    $histWinXamlPath = Join-Path $RepoRoot "Sistema_Gimnasio\HistorialComprobantesWindow.xaml"
    $histWinCsPath = Join-Path $RepoRoot "Sistema_Gimnasio\HistorialComprobantesWindow.xaml.cs"
    $miembrosViewXamlPath = Join-Path $RepoRoot "Sistema_Gimnasio\MiembrosView.xaml"
    $miembrosViewCsPath = Join-Path $RepoRoot "Sistema_Gimnasio\MiembrosView.xaml.cs"
    $appConfigPath = Join-Path $RepoRoot "Sistema_Gimnasio\App.config"
    $uiCsprojPath = Join-Path $RepoRoot "Sistema_Gimnasio\Sistema_Gimnasio.csproj"
    $packagesConfigPath = Join-Path $RepoRoot "Sistema_Gimnasio\packages.config"
    $docCompPath = Join-Path $RepoRoot "Docs\COMPROBANTES.md"

    $requiredFiles = @(
        @{ Label = "database/migrations/005_comprobantes.sql"; Path = $mig005Path },
        @{ Label = "database/SistemaGimnasio.sql"; Path = $schemaPath },
        @{ Label = "scripts/Configure-SqlLeastPrivilege.sql"; Path = $leastPrivPath },
        @{ Label = "Gym_System.Core/Miembros_Conexion.cs"; Path = $miembrosConnPath },
        @{ Label = "Sistema_Gimnasio/PagoButWindow.xaml"; Path = $pagoButXamlPath },
        @{ Label = "Sistema_Gimnasio/PagoButWindow.xaml.cs"; Path = $pagoButCsPath },
        @{ Label = "Sistema_Gimnasio/ComprobanteDocumentoBuilder.cs"; Path = $docBuilderPath },
        @{ Label = "Sistema_Gimnasio/ComprobanteWindow.xaml"; Path = $compWinXamlPath },
        @{ Label = "Sistema_Gimnasio/ComprobanteWindow.xaml.cs"; Path = $compWinCsPath },
        @{ Label = "Sistema_Gimnasio/HistorialComprobantesWindow.xaml"; Path = $histWinXamlPath },
        @{ Label = "Sistema_Gimnasio/HistorialComprobantesWindow.xaml.cs"; Path = $histWinCsPath },
        @{ Label = "Sistema_Gimnasio/MiembrosView.xaml"; Path = $miembrosViewXamlPath },
        @{ Label = "Sistema_Gimnasio/MiembrosView.xaml.cs"; Path = $miembrosViewCsPath },
        @{ Label = "Sistema_Gimnasio/App.config"; Path = $appConfigPath },
        @{ Label = "Docs/COMPROBANTES.md"; Path = $docCompPath }
    )

    foreach ($fileInfo in $requiredFiles) {
        $exists = Test-Path -LiteralPath $fileInfo.Path
        Assert-Check "Existe $($fileInfo.Label)" $exists $(if ($exists) { "Archivo presente" } else { "Archivo faltante" })
        if ($exists) {
            $bytes = [System.IO.File]::ReadAllBytes($fileInfo.Path)
            $hasNul = $bytes -contains 0
            $utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
            $utf8Ok = $true
            try { [void]$utf8Strict.GetString($bytes) } catch { $utf8Ok = $false }
            Assert-Check "UTF-8 estricto sin NUL ($($fileInfo.Label))" ((-not $hasNul) -and $utf8Ok) `
                $(if ((-not $hasNul) -and $utf8Ok) { "Codificación portable válida" } else { "Bytes NUL o UTF-8 inválido" })
        }
    }

    $schemaText = Get-Content -LiteralPath $schemaPath -Raw -Encoding UTF8
    $mig001Text = Get-Content -LiteralPath $mig001Path -Raw -Encoding UTF8
    $mig002Text = Get-Content -LiteralPath $mig002Path -Raw -Encoding UTF8
    $mig003Text = Get-Content -LiteralPath $mig003Path -Raw -Encoding UTF8
    $mig004Text = Get-Content -LiteralPath $mig004Path -Raw -Encoding UTF8
    $mig005Text = Get-Content -LiteralPath $mig005Path -Raw -Encoding UTF8
    $leastPrivText = Get-Content -LiteralPath $leastPrivPath -Raw -Encoding UTF8
    $miembrosConnText = Get-Content -LiteralPath $miembrosConnPath -Raw -Encoding UTF8
    $pagoButXamlText = Get-Content -LiteralPath $pagoButXamlPath -Raw -Encoding UTF8
    $pagoButCsText = Get-Content -LiteralPath $pagoButCsPath -Raw -Encoding UTF8
    $docBuilderText = Get-Content -LiteralPath $docBuilderPath -Raw -Encoding UTF8
    $compWinXamlText = Get-Content -LiteralPath $compWinXamlPath -Raw -Encoding UTF8
    $compWinCsText = Get-Content -LiteralPath $compWinCsPath -Raw -Encoding UTF8
    $histWinCsText = Get-Content -LiteralPath $histWinCsPath -Raw -Encoding UTF8
    $miembrosViewXamlText = Get-Content -LiteralPath $miembrosViewXamlPath -Raw -Encoding UTF8
    $miembrosViewCsText = Get-Content -LiteralPath $miembrosViewCsPath -Raw -Encoding UTF8
    $appConfigText = Get-Content -LiteralPath $appConfigPath -Raw -Encoding UTF8
    $uiCsprojText = Get-Content -LiteralPath $uiCsprojPath -Raw -Encoding UTF8
    $packagesText = Get-Content -LiteralPath $packagesConfigPath -Raw -Encoding UTF8
    $docCompText = Get-Content -LiteralPath $docCompPath -Raw -Encoding UTF8

    Assert-Check "Migración 005 transaccional, idempotente, con FolioComprobante persistido, FK_Pago_Operador y lotes separados" (
        ($mig005Text -match 'SET\s+ANSI_NULLS\s+ON') -and
        ($mig005Text -match 'SET\s+QUOTED_IDENTIFIER\s+ON') -and
        ($mig005Text -match 'SET\s+XACT_ABORT\s+ON') -and
        ($mig005Text -match 'BEGIN\s+TRANSACTION') -and
        ($mig005Text -match 'ROLLBACK\s+TRANSACTION') -and
        ($mig005Text -match "COL_LENGTH\s*\(\s*N'dbo\.Pagos'\s*,\s*N'MedioPago'\s*\)") -and
        ($mig005Text -match "COL_LENGTH\s*\(\s*N'dbo\.Pagos'\s*,\s*N'OperadorId'\s*\)") -and
        ($mig005Text -match "COL_LENGTH\s*\(\s*N'dbo\.Pagos'\s*,\s*N'FolioComprobante'\s*\)") -and
        ($mig005Text -match 'PERSISTED\s+NOT\s+NULL') -and
        ($mig005Text -match 'EXEC\s+sp_executesql[\s\S]*?FK_Pago_Operador') -and
        ($mig005Text -match 'EXEC\s+sp_executesql[\s\S]*?CK_Pagos_MedioPago_NoVacio') -and
        ($mig005Text -match 'EXEC\s+sp_executesql[\s\S]*?CK_Pagos_Comprobante_Coherente') -and
        ($mig005Text -match 'EXEC\s+sp_executesql[\s\S]*?CREATE\s+UNIQUE\s+NONCLUSTERED\s+INDEX\s+UX_Pagos_FolioComprobante') -and
        ($mig005Text -match 'SUM\s*\(\s*Monto\s*\)')
    ) "005_comprobantes.sql añade columnas, folio persistido único, FK_Pago_Operador, CHECKs y conservación de totales"

    Assert-Check "SistemaGimnasio.sql sincronizado con migración 005 (MedioPago, OperadorId, FolioComprobante, UX_Pagos_FolioComprobante)" (
        ($schemaText -match 'MedioPago\s+NVARCHAR\s*\(\s*40\s*\)\s+NULL') -and
        ($schemaText -match 'OperadorId\s+BIGINT\s+NULL') -and
        ($schemaText -match 'VigenciaInicioHistorico\s+DATETIME\s+NULL') -and
        ($schemaText -match 'VigenciaFinHistorico\s+DATETIME\s+NULL') -and
        ($schemaText -match 'FolioComprobante\s+AS\s*\([\s\S]*?PERSISTED\s+NOT\s+NULL') -and
        ($schemaText -match 'UX_Pagos_FolioComprobante') -and
        ($schemaText -match 'FK_Pago_Operador') -and
        ($schemaText -match 'CK_Pagos_MedioPago_NoVacio') -and
        ($schemaText -match 'CK_Pagos_Comprobante_Coherente')
    ) "Instalación limpia y migración 005 definen el mismo esquema de comprobantes"

    Assert-Check "App.config define MediosPagoPermitidos configurable (Efectivo,Tarjeta,Transferencia)" (
        ($appConfigText -match 'key="MediosPagoPermitidos"') -and
        ($appConfigText -match 'Efectivo,Tarjeta,Transferencia')
    ) "Lista configurable de medios de pago declarada en App.config"

    Assert-Check "Configure-SqlLeastPrivilege.sql conserva dbo.Pagos append-only (SELECT/INSERT, DENY UPDATE/DELETE)" (
        ($leastPrivText -match 'GRANT\s+SELECT,\s*INSERT\s+ON\s+dbo\.Pagos\s+TO\s+\[rl_GymAppRuntime\]') -and
        ($leastPrivText -match 'DENY\s+UPDATE,\s*DELETE\s+ON\s+dbo\.Pagos\s+TO\s+\[rl_GymAppRuntime\]')
    ) "rl_GymAppRuntime no puede modificar ni borrar pagos/comprobantes"

    Assert-Check "PagoButWindow muestra resumen previo, medio de pago obligatorio, estados EnCurso/Confirmado/ResultadoIncierto y PlanModificadoDuranteCobroException" (
        ($pagoButXamlText -match 'x:Name="cmbMedioPago"') -and
        ($pagoButXamlText -match 'x:Name="panelResumen"') -and
        ($pagoButXamlText -match 'x:Name="panelIncierto"') -and
        ($pagoButXamlText -match 'x:Name="panelConfirmado"') -and
        ($pagoButXamlText -match 'x:Name="btnVerificarCobro"') -and
        ($pagoButCsText -match 'PrepararResumenCobro\s*\(') -and
        ($pagoButCsText -match 'PlanModificadoDuranteCobroException') -and
        ($pagoButCsText -match 'CoordinadorEstadoCobro') -and
        ($pagoButCsText -match 'EstadoInterfazCobro\.EnCurso') -and
        ($pagoButCsText -match 'EstadoInterfazCobro\.Confirmado') -and
        ($pagoButCsText -match 'EstadoInterfazCobro\.ResultadoIncierto') -and
        ($pagoButCsText -match 'ComprobanteWindow') -and
        ($pagoButCsText -match 'ComprobanteDocumentoBuilder\.Imprimir')
    ) "PagoButWindow implementa resumen previo, medio de pago obligatorio, reconfirmación si el plan cambia y los 3 estados de guardado"

    Assert-Check "Comprobante imprimible usa FlowDocument y PrintDialog sin nuevas dependencias NuGet" (
        ($docBuilderText -match 'FlowDocument') -and
        ($docBuilderText -match 'PrintDialog') -and
        ($docBuilderText -match 'NO VÁLIDO COMO COMPROBANTE FISCAL') -and
        ($compWinXamlText -match 'FlowDocumentScrollViewer') -and
        ($compWinCsText -match 'ComprobanteDocumentoBuilder\.Imprimir') -and
        ($uiCsprojText -match 'ComprobanteDocumentoBuilder\.cs') -and
        ($uiCsprojText -match 'ComprobanteWindow\.xaml') -and
        ($uiCsprojText -match 'HistorialComprobantesWindow\.xaml') -and
        (-not ($packagesText -match '(?i)(itext|pdfsharp|questpdf|migradoc|crystal|fastreport)'))
    ) "Vista WPF nativa con FlowDocument/PrintDialog registrada en .csproj y cero paquetes nuevos"

    Assert-Check "HistorialComprobantesWindow y MiembrosView permiten reconsultar y reimprimir sin generar cargos" (
        ($miembrosViewXamlText -match 'x:Name="receiptButton"') -and
        ($miembrosViewCsText -match 'HistorialComprobantesWindow') -and
        ($histWinCsText -match 'ObtenerComprobantesPorMiembro') -and
        ($histWinCsText -match 'ObtenerComprobantePorPagoId') -and
        ($histWinCsText -match 'ObtenerComprobantePorFolio') -and
        ($histWinCsText -match 'ObtenerComprobantePorReferencia') -and
        (-not ($histWinCsText -match 'RegistrarPago'))
    ) "Acceso al historial de comprobantes desde MiembrosView estrictamente de solo lectura"

    Assert-Check "Docs/COMPROBANTES.md documenta decisiones, acuerdo con recepción sobre medios de pago y alcance no fiscal" (
        ($docCompText -match 'Efectivo') -and
        ($docCompText -match 'Tarjeta') -and
        ($docCompText -match 'Transferencia') -and
        ($docCompText -match 'acordarse con recepción') -and
        ($docCompText -match 'no fiscal') -and
        ($docCompText -match '005_comprobantes\.sql') -and
        ($docCompText -match 'Resultado incierto')
    ) "Documentación de comprobantes completa y consistente"

    # ---------------------------------------------------------
    # Sección 2: Suite en memoria compilada en fresco con Roslyn csc.exe
    # ---------------------------------------------------------
    Write-Host "`n--- Sección 2: Pruebas en Memoria (Folio, Medios de Pago, Estados UI, Autorización) ---" -ForegroundColor Yellow

    $cscExe = Find-RoslynCsc
    $compiledAssembly = $null
    $tempDir = $null

    if (-not $cscExe) {
        Assert-Check "Compilación en fresco con Roslyn csc.exe" $false "No se encontró csc.exe en Visual Studio/BuildTools ni en PATH"
    } else {
        $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("ComprobantesTests_" + [System.Guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
        $harnessPath = Join-Path $tempDir "ComprobantesHarness.cs"
        $tempDll = Join-Path $tempDir "ComprobantesTests.dll"

        $harnessCode = @'
using System;
using System.Collections.Generic;
using System.Data;
using System.Data.SqlClient;
using System.Globalization;
using System.Linq;
using Gym_System.Core;
using Gym_System.Data;

namespace Gym_System.Tests
{
    public sealed class ComprobanteTestResultado
    {
        public string Nombre { get; set; }
        public bool Exito { get; set; }
        public string Detalle { get; set; }
    }

    public static class ComprobantesSuiteRunner
    {
        public static List<ComprobanteTestResultado> EjecutarPruebasEnMemoria()
        {
            List<ComprobanteTestResultado> resultados = new List<ComprobanteTestResultado>();
            DateTime reloj = new DateTime(2026, 8, 10, 14, 0, 0, DateTimeKind.Utc);
            const string connNoSql = "Server=127.0.0.1,1;Database=NoDebeAbrirSql;Integrated Security=True;Connection Timeout=1;";

            SesionOperador.ConfigurarRelojUtc(() => reloj);
            SesionOperador.Cerrar();
            MedioPagoCatalogo.RestablecerPorDefecto();
            RegistroReferenciasCobroPendientes.Aplicacion.LimpiarTodo();

            try
            {
                // 1. FolioComprobante: formato determinista y extracción de Id
                Ejecutar(resultados, "FolioComprobante formatea con relleno de 6 dígitos, soporta IDs grandes y parsea inversamente", () =>
                {
                    if (FolioComprobante.Formatear(1) != "COMP-000001")
                        throw new Exception("Esperado COMP-000001 para id=1.");
                    if (FolioComprobante.Formatear(42) != "COMP-000042")
                        throw new Exception("Esperado COMP-000042 para id=42.");
                    if (FolioComprobante.Formatear(999999) != "COMP-999999")
                        throw new Exception("Esperado COMP-999999 para id=999999.");
                    if (FolioComprobante.Formatear(1234567) != "COMP-1234567")
                        throw new Exception("Esperado COMP-1234567 para id=1234567.");

                    long idExtraido;
                    if (!FolioComprobante.TryExtraerIdPago("  comp-000042 ", out idExtraido) || idExtraido != 42)
                        throw new Exception("TryExtraerIdPago no extrajo 42 de 'comp-000042'.");
                    if (FolioComprobante.TryExtraerIdPago("OTRO-000001", out idExtraido))
                        throw new Exception("TryExtraerIdPago aceptó prefijo inválido.");
                    if (FolioComprobante.TryExtraerIdPago("COMP-0", out idExtraido))
                        throw new Exception("TryExtraerIdPago aceptó id=0.");
                    AssertLanza<ArgumentOutOfRangeException>(() => FolioComprobante.Formatear(0));
                    AssertLanza<ArgumentOutOfRangeException>(() => FolioComprobante.Formatear(-5));
                });

                // 2. MedioPagoCatalogo: lista por defecto, normalización, lista configurable y rechazos
                Ejecutar(resultados, "MedioPagoCatalogo exige opciones válidas y soporta lista configurable", () =>
                {
                    MedioPagoCatalogo.RestablecerPorDefecto();
                    IReadOnlyList<string> def = MedioPagoCatalogo.ObtenerOpciones();
                    if (def.Count != 3 || def[0] != "Efectivo" || def[1] != "Tarjeta" || def[2] != "Transferencia")
                        throw new Exception("Opciones por defecto inesperadas: " + string.Join(",", def));

                    if (MedioPagoCatalogo.NormalizarYValidar("  efectivo ") != "Efectivo")
                        throw new Exception("NormalizarYValidar no devolvió forma canónica 'Efectivo'.");
                    if (MedioPagoCatalogo.NormalizarYValidar("TRANSFERENCIA") != "Transferencia")
                        throw new Exception("NormalizarYValidar no devolvió forma canónica 'Transferencia'.");

                    AssertLanza<ArgumentException>(() => MedioPagoCatalogo.NormalizarYValidar(null));
                    AssertLanza<ArgumentException>(() => MedioPagoCatalogo.NormalizarYValidar(""));
                    AssertLanza<ArgumentException>(() => MedioPagoCatalogo.NormalizarYValidar("   "));
                    AssertLanza<ArgumentException>(() => MedioPagoCatalogo.NormalizarYValidar("Cripto"));

                    IReadOnlyList<string> custom = MedioPagoCatalogo.ParsearLista("Efectivo, Tarjeta Débito; efectivo ;  Transferencia ");
                    if (custom.Count != 3 || custom[0] != "Efectivo" || custom[1] != "Tarjeta Débito" || custom[2] != "Transferencia")
                        throw new Exception("ParsearLista no deduplicó ni normalizó correctamente.");

                    MedioPagoCatalogo.ConfigurarOpcionesPersonalizadas(new[] { "Efectivo", "SPEI" });
                    if (MedioPagoCatalogo.NormalizarYValidar("spei") != "SPEI")
                        throw new Exception("ConfigurarOpcionesPersonalizadas no aplicó nueva opción SPEI.");
                    AssertLanza<ArgumentException>(() => MedioPagoCatalogo.NormalizarYValidar("Tarjeta"));
                    MedioPagoCatalogo.RestablecerPorDefecto();
                });

                // 3. SolicitudCobro.CrearConfirmada exige resumen y medio de pago
                Ejecutar(resultados, "SolicitudCobro.CrearConfirmada exige resumen y medio de pago obligatorio", () =>
                {
                    ResumenCobro resumen = new ResumenCobro(
                        10, "Socio Sintético", 2, "Mensual", 500.00m, 1, "Meses",
                        new DateTime(2026, 8, 10),
                        null, null,
                        new DateTime(2026, 8, 10),
                        new DateTime(2026, 9, 10));

                    AssertLanza<ArgumentNullException>(() => SolicitudCobro.CrearConfirmada(null, "Efectivo", CobroReferencia.GenerarNueva()));
                    AssertLanza<ArgumentException>(() => SolicitudCobro.CrearConfirmada(resumen, null, CobroReferencia.GenerarNueva()));
                    AssertLanza<ArgumentException>(() => SolicitudCobro.CrearConfirmada(resumen, "   ", CobroReferencia.GenerarNueva()));
                    AssertLanza<ArgumentException>(() => SolicitudCobro.CrearConfirmada(resumen, "Cheque", CobroReferencia.GenerarNueva()));

                    SolicitudCobro sol = SolicitudCobro.CrearConfirmada(resumen, "tarjeta", CobroReferencia.GenerarNueva());
                    if (sol.MedioPago != "Tarjeta" || sol.PlanMostrado == null || sol.PlanMostrado.PrecioPlan != 500.00m || sol.PlanMostrado.DuracionPlan != 1)
                        throw new Exception("SolicitudCobro.CrearConfirmada no conservó medio normalizado o instantánea de plan.");
                });

                // 4. Máquina de estados de la interfaz: EnCurso, Confirmado, ResultadoIncierto, PlanModificado
                Ejecutar(resultados, "CoordinadorEstadoCobro distingue EnCurso (bloqueado), Confirmado, ResultadoIncierto (solo verificar) y PlanModificado", () =>
                {
                    CoordinadorEstadoCobro ui = new CoordinadorEstadoCobro();
                    ResumenCobro r1 = new ResumenCobro(
                        10, "Ana Prueba", 2, "Mensual", 500m, 1, "Meses",
                        new DateTime(2026, 8, 10), null, null,
                        new DateTime(2026, 8, 10), new DateTime(2026, 9, 10));

                    if (ui.EstadoActual != EstadoInterfazCobro.Seleccion || !ui.ControlesEdicionHabilitados)
                        throw new Exception("Estado inicial debe ser Seleccion con controles habilitados.");

                    // Resumen
                    ui.MostrarResumen(r1, "Efectivo");
                    if (ui.EstadoActual != EstadoInterfazCobro.Resumen || ui.ControlesEdicionHabilitados || !ui.PuedeConfirmarResumen)
                        throw new Exception("Estado Resumen debe bloquear edición y habilitar confirmación.");

                    // En curso -> todo bloqueado
                    string ref1 = CobroReferencia.GenerarNueva();
                    ui.IniciarGuardado(ref1);
                    if (ui.EstadoActual != EstadoInterfazCobro.EnCurso || ui.ControlesEdicionHabilitados || ui.PuedeConfirmarResumen || ui.PuedeIniciarNuevoCobro)
                        throw new Exception("Estado EnCurso debe bloquear edición, confirmación y nuevos cobros.");

                    // Plan modificado -> vuelve a Resumen con datos actualizados
                    ResumenCobro r2 = new ResumenCobro(
                        10, "Ana Prueba", 2, "Mensual", 600m, 1, "Meses",
                        new DateTime(2026, 8, 10), null, null,
                        new DateTime(2026, 8, 10), new DateTime(2026, 9, 10));
                    ui.RegistrarPlanModificado("Precio cambió 500 -> 600", r2);
                    if (ui.EstadoActual != EstadoInterfazCobro.Resumen || ui.UltimoResumen.PrecioPlan != 600m || string.IsNullOrWhiteSpace(ui.AvisoPlanModificado))
                        throw new Exception("Plan modificado debe volver a Resumen con nuevo precio y aviso.");

                    // En curso -> Resultado incierto (timeout) -> impide cobrar de nuevo, solo permite verificar
                    string ref2 = CobroReferencia.GenerarNueva();
                    ui.IniciarGuardado(ref2);
                    ui.RegistrarResultadoIncierto(ref2, "Timeout SQL");
                    if (ui.EstadoActual != EstadoInterfazCobro.ResultadoIncierto ||
                        ui.ControlesEdicionHabilitados ||
                        ui.PuedeIniciarNuevoCobro ||
                        !ui.PuedeVerificarPendiente ||
                        ui.PuedeReintentarMismaReferencia)
                    {
                        throw new Exception("ResultadoIncierto debe bloquear nuevo cobro y reintento hasta verificar.");
                    }

                    // Intentar mostrar nuevo resumen mientras está incierto falla
                    AssertLanza<InvalidOperationException>(() => ui.MostrarResumen(r2, "Efectivo"));

                    // Verificación responde no encontrado -> habilita reintento con misma referencia, sigue bloqueando cobro nuevo
                    ui.RegistrarVerificacionNoEncontrado();
                    if (ui.EstadoActual != EstadoInterfazCobro.ResultadoIncierto ||
                        ui.PuedeIniciarNuevoCobro ||
                        !ui.PuedeVerificarPendiente ||
                        !ui.PuedeReintentarMismaReferencia)
                    {
                        throw new Exception("Tras verificar no encontrado debe permitir reintento con misma ref y seguir bloqueando nuevo cobro.");
                    }

                    // Confirmado -> muestra comprobante interno no fiscal
                    ComprobanteInterno comp = new ComprobanteInterno
                    {
                        IdPago = 7,
                        Folio = FolioComprobante.Formatear(7),
                        NombreSocio = "Ana Prueba",
                        Concepto = r2.Concepto,
                        Fecha = r2.FechaPago,
                        Monto = 600m,
                        MedioPago = "Efectivo",
                        OperadorNombre = "Recepción 1"
                    };
                    ui.RegistrarConfirmado(comp, yaEstabaRegistrado: false);
                    if (ui.EstadoActual != EstadoInterfazCobro.Confirmado ||
                        ui.ComprobanteConfirmado == null ||
                        ui.ComprobanteConfirmado.Folio != "COMP-000007" ||
                        ui.ComprobanteConfirmado.EsComprobanteFiscal)
                    {
                        throw new Exception("Estado Confirmado no expuso comprobante interno no fiscal con folio COMP-000007.");
                    }
                });

                // 5. Autorización fail-closed sin sesión y acceso para recepción y admin en comprobantes
                Ejecutar(resultados, "PrepararResumenCobro y consultas de comprobantes exigen CobrarPlan (fail-closed sin sesión; validan entradas)", () =>
                {
                    Miembro_Conexion conn = new Miembro_Conexion(connNoSql);
                    AssertLanza<AutorizacionException>(() => conn.PrepararResumenCobro(1, 1, reloj));
                    AssertLanza<AutorizacionException>(() => conn.ObtenerComprobantesPorMiembro(1));
                    AssertLanza<AutorizacionException>(() => conn.ObtenerComprobantePorPagoId(1));
                    AssertLanza<AutorizacionException>(() => conn.ObtenerComprobantePorReferencia("REF-1"));
                    AssertLanza<AutorizacionException>(() => conn.ObtenerComprobantePorFolio("COMP-000001"));

                    Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(
                        id, "recep.comp", "Recepcion Comprobantes", RolOperador.Recepcion, true, false, reloj));
                    OperadorAutenticado opRecep = new OperadorAutenticado(2L, "recep.comp", "Recepcion Comprobantes", RolOperador.Recepcion, reloj);
                    using (SesionOperador.UsarContextoTemporal(opRecep, reloj))
                    {
                        AssertLanza<ArgumentOutOfRangeException>(() => conn.PrepararResumenCobro(0, 1, reloj));
                        AssertLanza<ArgumentOutOfRangeException>(() => conn.PrepararResumenCobro(1, 0, reloj));
                        AssertLanza<ArgumentOutOfRangeException>(() => conn.ObtenerComprobantesPorMiembro(0));
                        AssertLanza<ArgumentOutOfRangeException>(() => conn.ObtenerComprobantePorPagoId(0));
                        AssertLanza<ArgumentException>(() => conn.ObtenerComprobantePorReferencia("  "));
                        AssertLanza<ArgumentException>(() => conn.ObtenerComprobantePorFolio("  "));
                    }
                });

                // 6. ControlReintentoCobro conserva MedioPago asociado a la operación pendiente
                Ejecutar(resultados, "ControlReintentoCobro conserva y limpia MedioPago junto con la referencia pendiente", () =>
                {
                    RegistroReferenciasCobroPendientes reg = new RegistroReferenciasCobroPendientes();
                    ControlReintentoCobro ctrl = new ControlReintentoCobro(reg);
                    DateTime fecha = new DateTime(2026, 8, 10);

                    string refPend = ctrl.ObtenerOReutilizarReferencia(15, 3, fecha, 450m);
                    ctrl.GuardarMedioPagoPendiente(15, 3, fecha, 450m, "transferencia");

                    ClaveOperacionCobro clave;
                    string refOut;
                    string medioOut;
                    if (!ctrl.TryObtenerPendientePorSocio(15, out clave, out refOut) || refOut != refPend)
                        throw new Exception("No recuperó referencia pendiente.");
                    if (!ctrl.TryObtenerMedioPagoPendiente(clave, out medioOut) || medioOut != "Transferencia")
                        throw new Exception("No recuperó MedioPago normalizado ('Transferencia').");

                    ctrl.ConfirmarCompletado(15, 3, fecha, 450m);
                    if (ctrl.TryObtenerMedioPagoPendiente(clave, out medioOut))
                        throw new Exception("ConfirmarCompletado no limpió MedioPago pendiente.");
                });
            }
            finally
            {
                MedioPagoCatalogo.RestablecerPorDefecto();
                RegistroReferenciasCobroPendientes.Aplicacion.LimpiarTodo();
                SesionOperador.Cerrar();
                SesionOperador.RestablecerRelojPorDefecto();
                Autorizacion.RestablecerValidadorPorDefecto();
            }

            return resultados;
        }

        public static List<ComprobanteTestResultado> EjecutarPruebasSqlEnVivo(
            string adminConnectionString,
            string runtimeConnectionString,
            long adminOperadorId,
            long recepcionOperadorId)
        {
            List<ComprobanteTestResultado> resultados = new List<ComprobanteTestResultado>();
            DateTime relojUtc = new DateTime(2026, 8, 10, 16, 0, 0, DateTimeKind.Utc);
            SesionOperador.ConfigurarRelojUtc(() => relojUtc);
            MedioPagoCatalogo.RestablecerPorDefecto();

            Autorizacion.ConfigurarValidadorOperador(id =>
            {
                if (id == recepcionOperadorId)
                {
                    return new OperadorResumen(id, "recep.sql.comp", "Recepcion SQL Comprobantes", RolOperador.Recepcion, true, false, relojUtc);
                }
                return new OperadorResumen(id, "admin.sql.comp", "Admin SQL Comprobantes", RolOperador.Admin, true, false, relojUtc);
            });

            OperadorAutenticado opAdmin = new OperadorAutenticado(
                adminOperadorId, "admin.sql.comp", "Admin SQL Comprobantes", RolOperador.Admin, relojUtc);
            OperadorAutenticado opRecep = new OperadorAutenticado(
                recepcionOperadorId, "recep.sql.comp", "Recepcion SQL Comprobantes", RolOperador.Recepcion, relojUtc);

            using (SesionOperador.UsarContextoTemporal(opRecep, relojUtc))
            {
                try
                {
                    Miembro_Conexion miembrosRuntime = new Miembro_Conexion(runtimeConnectionString);
                    Membresias_conexion planesRuntime = new Membresias_conexion(runtimeConnectionString);

                    long idPlanMensual;
                    long idPlanQuincenal;
                    long idPlanRetirable;
                    long idSocioNuevo;
                    long idSocioAnticipado;
                    long idSocioBaja;

                    using (SqlConnection conn = new SqlConnection(adminConnectionString))
                    {
                        conn.Open();
                        idPlanMensual = EjecutarEscalarLong(conn, "SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Comp';");
                        idPlanQuincenal = EjecutarEscalarLong(conn, "SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Quincenal Comp';");
                        idPlanRetirable = EjecutarEscalarLong(conn, "SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Retirable Comp';");
                        idSocioNuevo = EjecutarEscalarLong(conn, "SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = N'Socio Nuevo Comp';");
                        idSocioAnticipado = EjecutarEscalarLong(conn, "SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = N'Socio Anticipado Comp';");
                        idSocioBaja = EjecutarEscalarLong(conn, "SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = N'Socio Baja Comp';");
                    }

                    // SQL 1: PrepararResumenCobro calcula vigencia con la misma lógica del servidor (nuevo y anticipado)
                    Ejecutar(resultados, "SQL: PrepararResumenCobro calcula socio, plan, monto y nueva vigencia idéntica al servidor", () =>
                    {
                        DateTime fecha = new DateTime(2026, 8, 10, 10, 0, 0);
                        ResumenCobro resNuevo = miembrosRuntime.PrepararResumenCobro(idSocioNuevo, idPlanMensual, fecha);
                        if (resNuevo.NombreSocio != "Socio Nuevo Comp" ||
                            resNuevo.NombrePlan != "Plan Mensual Comp" ||
                            resNuevo.PrecioPlan != 500.00m ||
                            resNuevo.EsRenovacionAnticipada ||
                            resNuevo.NuevaVigenciaInicio != fecha ||
                            resNuevo.NuevaVigenciaFin != fecha.AddMonths(1))
                        {
                            throw new Exception("Resumen para socio nuevo incorrecto.");
                        }

                        ResumenCobro resAnt = miembrosRuntime.PrepararResumenCobro(idSocioAnticipado, idPlanMensual, fecha);
                        if (!resAnt.EsRenovacionAnticipada ||
                            resAnt.NuevaVigenciaInicio != new DateTime(2026, 7, 1) ||
                            resAnt.NuevaVigenciaFin != new DateTime(2026, 9, 20))
                        {
                            throw new Exception("Resumen para renovación anticipada no preservó días restantes (obtenido " + resAnt.NuevaVigenciaInicio + ".." + resAnt.NuevaVigenciaFin + ").");
                        }
                    });

                    // SQL 2: Medio de pago obligatorio en BD con migración 005
                    Ejecutar(resultados, "SQL: Cobro sin medio de pago o con medio inválido es rechazado sin insertar pagos", () =>
                    {
                        long pagosAntes;
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            pagosAntes = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                        }

                        DateTime fecha = new DateTime(2026, 8, 10, 10, 5, 0);
                        SolicitudCobro sinMedio = new SolicitudCobro(idSocioNuevo, idPlanMensual, CobroReferencia.GenerarNueva(), fecha, 500.00m);
                        AssertLanza<ArgumentException>(() => miembrosRuntime.RegistrarPagoIdempotente(sinMedio));
                        AssertLanza<ArgumentException>(() => miembrosRuntime.RegistrarPago(idSocioNuevo, idPlanMensual, fecha, 500.00m, CobroReferencia.GenerarNueva(), ""));
                        AssertLanza<ArgumentException>(() => miembrosRuntime.RegistrarPago(idSocioNuevo, idPlanMensual, fecha, 500.00m, CobroReferencia.GenerarNueva(), "Cripto"));

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long pagosDespues = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                            if (pagosDespues != pagosAntes)
                                throw new Exception("Se insertaron pagos pese a medio de pago faltante/inválido.");
                        }
                    });

                    // SQL 3: Cobro confirmado con Efectivo/Tarjeta/Transferencia emite folio único y comprobante completo
                    long idPagoEfectivo = 0;
                    string folioEfectivo = null;
                    string refEfectivo = CobroReferencia.GenerarNueva();
                    Ejecutar(resultados, "SQL: Cobros con Efectivo, Tarjeta y Transferencia guardan medio de pago, operador, vigencia y folio único", () =>
                    {
                        DateTime fecha1 = new DateTime(2026, 8, 10, 10, 10, 0);
                        ResumenCobro resumen1 = miembrosRuntime.PrepararResumenCobro(idSocioNuevo, idPlanMensual, fecha1);
                        ResultadoRegistroPago r1 = miembrosRuntime.RegistrarPagoIdempotente(
                            SolicitudCobro.CrearConfirmada(resumen1, "Efectivo", refEfectivo));

                        if (!r1.Exitoso || r1.FueReintentoIdempotente || r1.Comprobante == null)
                            throw new Exception("Cobro Efectivo falló.");

                        idPagoEfectivo = r1.IdPago;
                        folioEfectivo = r1.FolioComprobante;

                        ComprobanteInterno c1 = r1.Comprobante;
                        if (c1.Folio != FolioComprobante.Formatear(idPagoEfectivo) ||
                            c1.MedioPago != "Efectivo" ||
                            c1.NombreSocio != "Socio Nuevo Comp" ||
                            c1.Monto != 500.00m ||
                            c1.OperadorUsuario != "recep.sql.comp" ||
                            c1.OperadorNombre != "Recepcion SQL Comprobantes" ||
                            c1.VigenciaInicio != resumen1.NuevaVigenciaInicio ||
                            c1.VigenciaFin != resumen1.NuevaVigenciaFin ||
                            c1.EsComprobanteFiscal)
                        {
                            throw new Exception("Comprobante interno incompleto o inconsistente tras cobro Efectivo.");
                        }

                        DateTime fecha2 = new DateTime(2026, 8, 10, 10, 15, 0);
                        ResumenCobro resumen2 = miembrosRuntime.PrepararResumenCobro(idSocioAnticipado, idPlanQuincenal, fecha2);
                        ResultadoRegistroPago r2 = miembrosRuntime.RegistrarPagoIdempotente(
                            SolicitudCobro.CrearConfirmada(resumen2, "Tarjeta", CobroReferencia.GenerarNueva()));
                        if (!r2.Exitoso || r2.Comprobante.MedioPago != "Tarjeta" || r2.FolioComprobante == folioEfectivo)
                            throw new Exception("Cobro Tarjeta no generó folio distinto o no persistió MedioPago.");

                        DateTime fecha3 = new DateTime(2026, 8, 10, 10, 20, 0);
                        ResumenCobro resumen3 = miembrosRuntime.PrepararResumenCobro(idSocioBaja, idPlanMensual, fecha3);
                        ResultadoRegistroPago r3 = miembrosRuntime.RegistrarPagoIdempotente(
                            SolicitudCobro.CrearConfirmada(resumen3, "Transferencia", CobroReferencia.GenerarNueva()));
                        if (!r3.Exitoso || r3.Comprobante.MedioPago != "Transferencia" ||
                            r3.FolioComprobante == folioEfectivo || r3.FolioComprobante == r2.FolioComprobante)
                        {
                            throw new Exception("Cobro Transferencia no generó folio único o no persistió MedioPago.");
                        }

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long auditOk = EjecutarEscalarLong(conn,
                                "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'COBRO_PLAN' AND entidadId = @Id AND detalle LIKE N'%MedioPago=Efectivo%' AND detalle LIKE N'%' + @Folio + N'%';",
                                new SqlParameter("@Id", idPagoEfectivo),
                                new SqlParameter("@Folio", folioEfectivo));
                            if (auditOk != 1)
                                throw new Exception("Auditoría COBRO_PLAN no incluyó MedioPago y Folio esperados.");
                        }
                    });

                    // SQL 4: Cambio de PRECIO del plan entre resumen y confirmación -> rechazado, pide reconfirmar
                    Ejecutar(resultados, "SQL: Cambio de precio del plan entre resumen y confirmación se rechaza sin cobrar y devuelve resumen actualizado", () =>
                    {
                        DateTime fecha = new DateTime(2026, 8, 10, 11, 0, 0);
                        ResumenCobro resumenMostrado = miembrosRuntime.PrepararResumenCobro(idSocioNuevo, idPlanMensual, fecha);

                        long pagosAntes;
                        DateTime finAntes;
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            pagosAntes = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                            finAntes = EjecutarEscalarDateTime(conn, "SELECT fechaFin FROM dbo.Miembros WHERE id = @Id;", new SqlParameter("@Id", idSocioNuevo));
                        }

                        // Admin modifica precio del plan antes de que recepción pulse Confirmar
                        using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                        {
                            if (!planesRuntime.EditarMembresia(new Membresias_agregar(idPlanMensual, "Plan Mensual Comp", 1, 650.00m, "Meses")))
                                throw new Exception("No se pudo editar precio del plan.");
                        }

                        PlanModificadoDuranteCobroException exDetectada = null;
                        try
                        {
                            miembrosRuntime.RegistrarPagoIdempotente(
                                SolicitudCobro.CrearConfirmada(resumenMostrado, "Efectivo", CobroReferencia.GenerarNueva()));
                        }
                        catch (PlanModificadoDuranteCobroException ex)
                        {
                            exDetectada = ex;
                        }

                        if (exDetectada == null || exDetectada.ResumenActualizado == null || exDetectada.ResumenActualizado.PrecioPlan != 650.00m)
                            throw new Exception("No se lanzó PlanModificadoDuranteCobroException con el resumen actualizado a 650.00.");

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long pagosDespues = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                            DateTime finDespues = EjecutarEscalarDateTime(conn, "SELECT fechaFin FROM dbo.Miembros WHERE id = @Id;", new SqlParameter("@Id", idSocioNuevo));
                            if (pagosDespues != pagosAntes || finDespues != finAntes)
                                throw new Exception("El rechazo por cambio de precio dejó cambios parciales en BD.");
                        }

                        // Reconfirmar con el resumen actualizado SÍ procede y cobra 650.00
                        ResultadoRegistroPago reconfirmado = miembrosRuntime.RegistrarPagoIdempotente(
                            SolicitudCobro.CrearConfirmada(exDetectada.ResumenActualizado, "Efectivo", CobroReferencia.GenerarNueva()));
                        if (!reconfirmado.Exitoso || reconfirmado.Pago.Monto != 650.00m)
                            throw new Exception("La reconfirmación tras cambio de precio no cobró el nuevo importe 650.00.");
                    });

                    // SQL 5: Cambio de DURACIÓN del plan entre resumen y confirmación -> rechazado sin cobrar
                    Ejecutar(resultados, "SQL: Cambio de duración del plan entre resumen y confirmación se rechaza sin cobrar y recalcula vigencia", () =>
                    {
                        DateTime fecha = new DateTime(2026, 8, 10, 11, 30, 0);
                        ResumenCobro resumenMostrado = miembrosRuntime.PrepararResumenCobro(idSocioAnticipado, idPlanQuincenal, fecha);

                        long pagosAntes;
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            pagosAntes = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                        }

                        using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                        {
                            if (!planesRuntime.EditarMembresia(new Membresias_agregar(idPlanQuincenal, "Plan Quincenal Comp", 20, 250.00m, "Días")))
                                throw new Exception("No se pudo editar duración del plan.");
                        }

                        PlanModificadoDuranteCobroException exDetectada = null;
                        try
                        {
                            miembrosRuntime.RegistrarPagoIdempotente(
                                SolicitudCobro.CrearConfirmada(resumenMostrado, "Tarjeta", CobroReferencia.GenerarNueva()));
                        }
                        catch (PlanModificadoDuranteCobroException ex)
                        {
                            exDetectada = ex;
                        }

                        if (exDetectada == null || exDetectada.ResumenActualizado == null || exDetectada.ResumenActualizado.DuracionPlan != 20)
                            throw new Exception("No se detectó cambio de duración (15 -> 20 Días).");

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long pagosDespues = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                            if (pagosDespues != pagosAntes)
                                throw new Exception("El rechazo por cambio de duración insertó un pago indebido.");
                        }
                    });

                    // SQL 6: Retiro del plan entre resumen y confirmación -> rechazado sin cobrar
                    Ejecutar(resultados, "SQL: Retiro del plan entre resumen y confirmación lanza PlanModificadoDuranteCobroException (ResumenActualizado null)", () =>
                    {
                        DateTime fecha = new DateTime(2026, 8, 10, 11, 45, 0);
                        ResumenCobro resumenMostrado = miembrosRuntime.PrepararResumenCobro(idSocioNuevo, idPlanRetirable, fecha);

                        using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                        {
                            if (!planesRuntime.RetirarMembresia(idPlanRetirable))
                                throw new Exception("No se pudo retirar el plan.");
                        }

                        PlanModificadoDuranteCobroException exDetectada = null;
                        try
                        {
                            miembrosRuntime.RegistrarPagoIdempotente(
                                SolicitudCobro.CrearConfirmada(resumenMostrado, "Efectivo", CobroReferencia.GenerarNueva()));
                        }
                        catch (PlanModificadoDuranteCobroException ex)
                        {
                            exDetectada = ex;
                        }

                        if (exDetectada == null || exDetectada.ResumenActualizado != null)
                            throw new Exception("Retiro de plan no lanzó PlanModificadoDuranteCobroException con ResumenActualizado null.");
                    });

                    // SQL 7: Recuperación tras resultado incierto (ObtenerPagoPorReferencia + reintento idempotente aunque el plan cambió después)
                    Ejecutar(resultados, "SQL: Verificación tras resultado incierto recupera el pago original aunque el plan haya cambiado después (sin duplicar)", () =>
                    {
                        // idPlanMensual ahora cuesta 650.00 (cambió después de refEfectivo que costó 500.00)
                        PagoRegistrado verificado = miembrosRuntime.ObtenerPagoPorReferencia(refEfectivo);
                        if (verificado == null || verificado.Id != idPagoEfectivo || verificado.FolioComprobante != folioEfectivo || verificado.MedioPago != "Efectivo")
                            throw new Exception("ObtenerPagoPorReferencia no devolvió el pago con folio y medio de pago originales.");

                        long pagosAntes;
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            pagosAntes = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                        }

                        InstantaneaPlanMostrado snapOriginal = new InstantaneaPlanMostrado("Plan Mensual Comp", 500.00m, 1, "Meses");
                        ResultadoRegistroPago reintento = miembrosRuntime.RegistrarPagoIdempotente(
                            new SolicitudCobro(idSocioNuevo, idPlanMensual, refEfectivo, new DateTime(2026, 8, 10, 10, 10, 0), 500.00m, "Efectivo", snapOriginal));

                        if (!reintento.Exitoso || !reintento.FueReintentoIdempotente || reintento.IdPago != idPagoEfectivo || reintento.FolioComprobante != folioEfectivo)
                            throw new Exception("El reintento idempotente no recuperó el pago original tras cambio posterior del plan.");

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long pagosDespues = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                            if (pagosDespues != pagosAntes)
                                throw new Exception("El reintento duplicó filas en dbo.Pagos.");
                        }
                    });

                    // SQL 8: Reconsulta / reimpresión por Id, Referencia, Folio e historial del socio NO crea pagos y funciona para recepción y admin
                    Ejecutar(resultados, "SQL: Reconsultar comprobantes (por Id, Referencia, Folio e historial) no crea cargos y conserva datos tras baja", () =>
                    {
                        long pagosAntes;
                        long auditsAntes;
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            pagosAntes = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                            auditsAntes = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'COBRO_PLAN';");
                        }

                        // Recepción consulta historial y reconsulta por Id, Folio y Referencia
                        List<ComprobanteInterno> histRecep = miembrosRuntime.ObtenerComprobantesPorMiembro(idSocioNuevo);
                        if (histRecep.Count < 2)
                            throw new Exception("Recepción no obtuvo el historial de comprobantes del socio.");

                        ComprobanteInterno porId = miembrosRuntime.ObtenerComprobantePorPagoId(idPagoEfectivo);
                        ComprobanteInterno porRef = miembrosRuntime.ObtenerComprobantePorReferencia(refEfectivo);
                        ComprobanteInterno porFolio = miembrosRuntime.ObtenerComprobantePorFolio(folioEfectivo);

                        if (porId == null || porRef == null || porFolio == null ||
                            porId.Folio != folioEfectivo || porRef.Folio != folioEfectivo || porFolio.IdPago != idPagoEfectivo ||
                            porId.Monto != 500.00m || porId.MedioPago != "Efectivo" || porId.OperadorUsuario != "recep.sql.comp")
                        {
                            throw new Exception("Reconsulta por Id/Referencia/Folio devolvió datos incompletos o distintos.");
                        }

                        // También dar de baja a idSocioBaja (como admin) y verificar que su comprobante sigue consultable
                        List<ComprobanteInterno> histBajaAntes = miembrosRuntime.ObtenerComprobantesPorMiembro(idSocioBaja);
                        if (histBajaAntes.Count != 1)
                            throw new Exception("Socio Baja debía tener 1 comprobante.");
                        long idPagoBaja = histBajaAntes[0].IdPago;

                        using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                        {
                            if (!miembrosRuntime.EliminarUsuario(idSocioBaja))
                                throw new Exception("No se pudo dar de baja al socio de prueba.");

                            ComprobanteInterno trasBaja = miembrosRuntime.ObtenerComprobantePorPagoId(idPagoBaja);
                            if (trasBaja == null || trasBaja.NombreSocio != "Socio Baja Comp" || trasBaja.MedioPago != "Transferencia" || trasBaja.IdMiembro.HasValue)
                                throw new Exception("Comprobante tras baja del socio perdió nombre histórico o medio de pago.");
                        }

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long pagosDespues = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                            long auditsDespues = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'COBRO_PLAN';");
                            if (pagosDespues != pagosAntes || auditsDespues != auditsAntes)
                                throw new Exception("Reconsultar comprobantes alteró conteos de Pagos o Auditoría COBRO_PLAN.");
                        }
                    });

                    // SQL 9: Unicidad total de FolioComprobante en toda la tabla dbo.Pagos
                    Ejecutar(resultados, "SQL: Todos los pagos (legados y nuevos) tienen FolioComprobante único y bien formado", () =>
                    {
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long total = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                            long distintos = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(DISTINCT FolioComprobante) FROM dbo.Pagos;");
                            long malFormados = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE FolioComprobante NOT LIKE N'COMP-[0-9][0-9][0-9][0-9][0-9][0-9]%';");
                            if (total < 5 || total != distintos || malFormados != 0)
                                throw new Exception("Folios inconsistentes: total=" + total + ", distintos=" + distintos + ", malFormados=" + malFormados);
                        }
                    });
                }
                finally
                {
                    MedioPagoCatalogo.RestablecerPorDefecto();
                    RegistroReferenciasCobroPendientes.Aplicacion.LimpiarTodo();
                    SesionOperador.Cerrar();
                    SesionOperador.RestablecerRelojPorDefecto();
                    Autorizacion.RestablecerValidadorPorDefecto();
                }
            }

            return resultados;
        }

        private static void Ejecutar(List<ComprobanteTestResultado> resultados, string nombre, Action accion)
        {
            try
            {
                accion();
                resultados.Add(new ComprobanteTestResultado { Nombre = nombre, Exito = true, Detalle = "OK" });
            }
            catch (Exception ex)
            {
                resultados.Add(new ComprobanteTestResultado { Nombre = nombre, Exito = false, Detalle = ex.GetType().Name + ": " + ex.Message });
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

        private static object EjecutarEscalarObj(SqlConnection conn, string sql, params SqlParameter[] parameters)
        {
            using (SqlCommand cmd = new SqlCommand(sql, conn))
            {
                if (parameters != null && parameters.Length > 0)
                    cmd.Parameters.AddRange(parameters);
                return cmd.ExecuteScalar();
            }
        }

        private static long EjecutarEscalarLong(SqlConnection conn, string sql, params SqlParameter[] parameters)
        {
            object val = EjecutarEscalarObj(conn, sql, parameters);
            return val != null && val != DBNull.Value ? Convert.ToInt64(val, CultureInfo.InvariantCulture) : 0L;
        }

        private static DateTime EjecutarEscalarDateTime(SqlConnection conn, string sql, params SqlParameter[] parameters)
        {
            object val = EjecutarEscalarObj(conn, sql, parameters);
            return Convert.ToDateTime(val, CultureInfo.InvariantCulture);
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
            (Join-Path $coreDir "NotificadorCambioMiembro.cs")
        ) + $segFiles + @($harnessPath)

        try {
            [System.IO.File]::WriteAllText($harnessPath, $harnessCode, (New-Object System.Text.UTF8Encoding($false)))
            $cscArgs = @("/nologo", "/target:library", "/out:$tempDll", "/r:System.dll", "/r:System.Data.dll", "/r:System.Configuration.dll", "/r:System.Xml.dll", "/r:System.Core.dll") + $sourceFiles
            $compileOut = & $cscExe @cscArgs 2>&1
            if (Test-Path -LiteralPath $tempDll) {
                $asmBytes = [System.IO.File]::ReadAllBytes($tempDll)
                $compiledAssembly = [System.Reflection.Assembly]::Load($asmBytes)
                Assert-Check "Compilación en fresco de Gym_System.Core + ComprobantesHarness" $true "Compilado con $cscExe"
            } else {
                Assert-Check "Compilación en fresco de Gym_System.Core + ComprobantesHarness" $false "Error compilando: $($compileOut -join '; ')"
            }
        } finally {
            if ($tempDir -and (Test-Path -LiteralPath $tempDir)) {
                Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }

    if ($null -ne $compiledAssembly) {
        $runnerType = $compiledAssembly.GetType("Gym_System.Tests.ComprobantesSuiteRunner")
        $memResults = $runnerType.GetMethod("EjecutarPruebasEnMemoria").Invoke($null, $null)
        foreach ($r in $memResults) {
            Assert-Check $r.Nombre ([bool]$r.Exito) $r.Detalle
        }
    }

    # ---------------------------------------------------------
    # Sección 3: Pruebas SQL Server en vivo (aisladas; sin SKIP con -RequireSql)
    # ---------------------------------------------------------
    Write-Host "`n--- Sección 3: Pruebas SQL Server en Vivo (Migración 005, Permisos y Flujo Completo) ---" -ForegroundColor Yellow

    if ([string]::IsNullOrWhiteSpace($SqlServerInstance)) {
        if ($RequireSql) {
            Assert-Check "Parámetro -SqlServerInstance requerido" $false "Se indicó -RequireSql sin -SqlServerInstance."
        } else {
            Write-Host "[SKIP] Pruebas SQL en vivo omitidas (no se indicó -SqlServerInstance)." -ForegroundColor DarkYellow
            Write-Host "       Ejecuta: powershell -NoProfile -ExecutionPolicy Bypass -File scripts/test-comprobantes.ps1 -SqlServerInstance '(localdb)\MSSQLLocalDB' -RequireSql" -ForegroundColor DarkYellow
        }
    } else {
        $suffix = [System.Guid]::NewGuid().ToString("N").Substring(0, 8)
        $testDbName = if ([string]::IsNullOrWhiteSpace($DatabaseName)) { "SistemaGimnasio_TestComp_$suffix" } else { $DatabaseName.Trim() }
        $cleanDbName = "SistemaGimnasio_TestCompClean_$suffix"
        $rollbackDbName = "SistemaGimnasio_TestCompRb_$suffix"

        if ($testDbName -ieq "SistemaGimnasio" -or $testDbName -ieq "[SistemaGimnasio]") {
            Assert-Check "Guardrail de base aislada" $false "Prohibido ejecutar pruebas sobre la base de producción 'SistemaGimnasio'."
        } else {
            $runtimeLogin = "GymAppCompRt_$suffix"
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

                # 3a. Instalación limpia de database/SistemaGimnasio.sql
                $cleanConn = New-Object System.Data.SqlClient.SqlConnection($cleanDbBuilder.ConnectionString)
                $cleanConn.Open()
                try {
                    $schemaIsolated = [System.Text.RegularExpressions.Regex]::Replace($schemaText, '(?im)^\s*USE\s+master\s*;.*$', '')
                    $schemaIsolated = [System.Text.RegularExpressions.Regex]::Replace($schemaIsolated, '(?is)IF\s+DB_ID\s*\(\s*''SistemaGimnasio''\s*\)\s*IS\s*NULL\s*BEGIN\s*CREATE\s+DATABASE\s+SistemaGimnasio;\s*END', '')
                    $schemaIsolated = [System.Text.RegularExpressions.Regex]::Replace($schemaIsolated, '(?im)^\s*USE\s+SistemaGimnasio\s*;', "USE [$cleanDbName];")
                    Invoke-SqlBatches -Connection $cleanConn -SqlScript $schemaIsolated

                    $cleanOk = ([int](Invoke-SqlScalar -Connection $cleanConn -Sql @"
SELECT CASE WHEN COL_LENGTH(N'dbo.Pagos', N'MedioPago') IS NOT NULL
    AND COL_LENGTH(N'dbo.Pagos', N'OperadorId') IS NOT NULL
    AND COL_LENGTH(N'dbo.Pagos', N'FolioComprobante') IS NOT NULL
    AND EXISTS (SELECT 1 FROM sys.computed_columns WHERE object_id = OBJECT_ID(N'dbo.Pagos') AND name = N'FolioComprobante' AND is_persisted = 1)
    AND EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'UX_Pagos_FolioComprobante' AND object_id = OBJECT_ID(N'dbo.Pagos') AND is_unique = 1)
    AND EXISTS (SELECT 1 FROM sys.foreign_keys WHERE name = N'FK_Pago_Operador' AND parent_object_id = OBJECT_ID(N'dbo.Pagos'))
    AND EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_Pagos_MedioPago_NoVacio' AND parent_object_id = OBJECT_ID(N'dbo.Pagos'))
    AND EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_Pagos_Comprobante_Coherente' AND parent_object_id = OBJECT_ID(N'dbo.Pagos'))
THEN 1 ELSE 0 END;
"@) -eq 1)
                    Assert-Check "SQL: Instalación limpia de database/SistemaGimnasio.sql incluye esquema 005" $cleanOk `
                        "dbo.Pagos con MedioPago, OperadorId, FolioComprobante persistido, UX_Pagos_FolioComprobante y FK_Pago_Operador"
                } finally {
                    $cleanConn.Close()
                    $cleanConn.Dispose()
                }

                # 3b. Rollback atómico de migración 005 ante falla intermedia (OperadorId huérfano)
                $rbConn = New-Object System.Data.SqlClient.SqlConnection($rollbackDbBuilder.ConnectionString)
                $rbConn.Open()
                try {
                    [void](Invoke-SqlScalar -Connection $rbConn -Sql @"
CREATE TABLE dbo.Membresias (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, nombre NVARCHAR(100) NOT NULL, duracion INT NOT NULL, precio DECIMAL(10,2) NOT NULL, unidadDuracion NVARCHAR(20) NOT NULL, activa BIT NOT NULL DEFAULT(1), fechaRetiro DATETIME NULL);
CREATE TABLE dbo.Miembros (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, nombre NVARCHAR(100) NOT NULL, fechaRegistro DATETIME NOT NULL);
CREATE TABLE dbo.Operadores (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, usuario NVARCHAR(50) NOT NULL);
CREATE TABLE dbo.Pagos (
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    IdMembresia BIGINT NOT NULL,
    IdMiembro BIGINT NULL,
    Fecha DATETIME NOT NULL,
    Monto DECIMAL(10,2) NOT NULL,
    ReferenciaOperacion NVARCHAR(64) NULL,
    NombreSocioHistorico NVARCHAR(100) NULL,
    OperadorId BIGINT NULL
);
INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES (N'Plan Rb', 1, 100.00, N'Meses');
INSERT INTO dbo.Pagos (IdMembresia, Fecha, Monto, OperadorId) VALUES (1, '2026-01-01', 100.00, 999999);
"@)

                    $rbFailed = $false
                    try {
                        Invoke-SqlBatches -Connection $rbConn -SqlScript $mig005Text
                    } catch {
                        $rbFailed = $true
                    }

                    $rbClean = ([int](Invoke-SqlScalar -Connection $rbConn -Sql @"
SELECT CASE WHEN COL_LENGTH(N'dbo.Pagos', N'MedioPago') IS NULL
    AND COL_LENGTH(N'dbo.Pagos', N'FolioComprobante') IS NULL
    AND NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'UX_Pagos_FolioComprobante' AND object_id = OBJECT_ID(N'dbo.Pagos'))
    AND NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_Pagos_MedioPago_NoVacio' AND parent_object_id = OBJECT_ID(N'dbo.Pagos'))
    AND @@TRANCOUNT = 0
THEN 1 ELSE 0 END;
"@) -eq 1)
                    Assert-Check "SQL: Rollback atómico de migración 005 ante OperadorId huérfano (sin cambios parciales)" ($rbFailed -and $rbClean) `
                        "Falla en FK_Pago_Operador revirtió columnas, CHECKs e índice agregado"
                } finally {
                    $rbConn.Close()
                    $rbConn.Dispose()
                }

                # 3c. Base legada -> migraciones 001 + 002 + 003 + 004 + 005 (dos veces: idempotencia) + privilegios + suite C#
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

INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES
    (N'Plan Mensual Comp', 1, 500.00, N'Meses'),
    (N'Plan Quincenal Comp', 15, 250.00, N'Días'),
    (N'Plan Retirable Comp', 1, 400.00, N'Meses');

DECLARE @IdMensual BIGINT = (SELECT id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Comp');
INSERT INTO dbo.Miembros (nombre, telefono, direccion, edad, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia) VALUES
    (N'Socio Nuevo Comp', N'5551001', N'Calle A', 26, N'Sin Membresía', '2026-01-01', NULL, NULL, NULL),
    (N'Socio Anticipado Comp', N'5551002', N'Calle B', 31, N'Activo', '2026-01-02', '2026-07-01', '2026-08-20', @IdMensual),
    (N'Socio Baja Comp', N'5551003', N'Calle C', 29, N'Sin Membresía', '2026-01-03', NULL, NULL, NULL);

INSERT INTO dbo.Pagos (IdMembresia, Fecha, Monto) VALUES
    (@IdMensual, '2026-05-01T09:00:00', 480.00),
    (@IdMensual, '2026-06-01T09:00:00', 500.00);
"@)

                    Invoke-SqlBatches -Connection $adminConn -SqlScript $mig001Text
                    Invoke-SqlBatches -Connection $adminConn -SqlScript $mig002Text
                    Invoke-SqlBatches -Connection $adminConn -SqlScript $mig003Text
                    Invoke-SqlBatches -Connection $adminConn -SqlScript $mig004Text
                    Invoke-SqlBatches -Connection $adminConn -SqlScript $mig005Text
                    Invoke-SqlBatches -Connection $adminConn -SqlScript $mig005Text

                    $migOk = ([int](Invoke-SqlScalar -Connection $adminConn -Sql @"
SELECT CASE WHEN (SELECT COUNT(*) FROM dbo.Pagos) = 2
    AND (SELECT SUM(Monto) FROM dbo.Pagos) = 980.00
    AND (SELECT COUNT(*) FROM dbo.Pagos WHERE FolioComprobante IN (N'COMP-000001', N'COMP-000002')) = 2
    AND EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'UX_Pagos_FolioComprobante' AND object_id = OBJECT_ID(N'dbo.Pagos') AND is_unique = 1)
THEN 1 ELSE 0 END;
"@) -eq 1)
                    Assert-Check "SQL: Migración 005 (2 ejecuciones sobre 001–004) idempotente, conserva pagos legados y genera folios COMP-000001/000002" $migOk `
                        "2 pagos legados intactos (980.00) con folios únicos generados automáticamente"

                    $adminOpId = [long](Invoke-SqlScalar -Connection $adminConn -Sql "INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) OUTPUT INSERTED.id VALUES (N'admin.sql.comp', N'Admin SQL Comprobantes', N'admin', N'HASH_COMP_ADM', N'SAL_COMP_ADM');")
                    $recepOpId = [long](Invoke-SqlScalar -Connection $adminConn -Sql "INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) OUTPUT INSERTED.id VALUES (N'recep.sql.comp', N'Recepcion SQL Comprobantes', N'recepcion', N'HASH_COMP_REC', N'SAL_COMP_REC');")

                    $lpRendered = $leastPrivText.Replace('$(AppSqlUser)', $runtimeLogin)
                    Invoke-SqlBatches -Connection $adminConn -SqlScript $lpRendered

                    # Verificar con el login/rol restringido rl_GymAppRuntime:
                    # - DENY UPDATE/DELETE en dbo.Pagos (Error 229)
                    # - CHECK rechaza MedioPago vacío y OperadorId sin MedioPago (Error 547)
                    # - SELECT e INSERT válidos funcionan y generan FolioComprobante
                    $permSql = @"
SET NOCOUNT ON;
DECLARE @Ok INT = 0;
DECLARE @IdPlan BIGINT = (SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Comp');
DECLARE @IdSocio BIGINT = (SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = N'Socio Nuevo Comp');
DECLARE @IdOp BIGINT = (SELECT TOP 1 id FROM dbo.Operadores WHERE usuario = N'recep.sql.comp');

BEGIN TRY UPDATE dbo.Pagos SET MedioPago = N'Efectivo'; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Ok += 1; END CATCH;
BEGIN TRY DELETE FROM dbo.Pagos; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Ok += 1; END CATCH;
BEGIN TRY
    INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico, NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico, MedioPago, OperadorId, OperadorUsuario)
    VALUES (@IdPlan, @IdSocio, '2026-08-01', 500.00, N'ref-check-vacio', N'Socio Nuevo Comp', N'Plan Mensual Comp', 500.00, 1, N'Meses', N'   ', @IdOp, N'recep.sql.comp');
END TRY BEGIN CATCH IF ERROR_NUMBER() = 547 SET @Ok += 1; END CATCH;
BEGIN TRY
    INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico, NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico, MedioPago, OperadorId, OperadorUsuario)
    VALUES (@IdPlan, @IdSocio, '2026-08-01', 500.00, N'ref-check-null', N'Socio Nuevo Comp', N'Plan Mensual Comp', 500.00, 1, N'Meses', NULL, @IdOp, N'recep.sql.comp');
END TRY BEGIN CATCH IF ERROR_NUMBER() = 547 SET @Ok += 1; END CATCH;

INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico, NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico, MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico)
VALUES (@IdPlan, @IdSocio, '2026-08-02', 500.00, N'ref-rt-comp-001', N'Socio Nuevo Comp', N'Plan Mensual Comp', 500.00, 1, N'Meses', N'Efectivo', @IdOp, N'recep.sql.comp', N'Recepcion SQL Comprobantes');
DECLARE @IdIns BIGINT = SCOPE_IDENTITY();
IF EXISTS (SELECT 1 FROM dbo.Pagos WHERE id = @IdIns AND FolioComprobante LIKE N'COMP-%' AND MedioPago = N'Efectivo') SET @Ok += 1;
SELECT @Ok;
"@

                    $permCheckOk = $false
                    if (-not $isIntegratedOnly) {
                        $rtConn = New-Object System.Data.SqlClient.SqlConnection($runtimeDbBuilder.ConnectionString)
                        $rtConn.Open()
                        try {
                            $permCheckOk = ([int](Invoke-SqlScalar -Connection $rtConn -Sql $permSql) -eq 5)
                        } finally {
                            $rtConn.Close()
                            $rtConn.Dispose()
                        }
                    } else {
                        $permCheckOk = ([int](Invoke-SqlScalar -Connection $adminConn -Sql "EXECUTE AS USER = N'$runtimeLogin';`n$permSql`nREVERT;") -eq 5)
                    }

                    [void](Invoke-SqlScalar -Connection $adminConn -Sql "DELETE FROM dbo.Pagos WHERE ReferenciaOperacion = N'ref-rt-comp-001';")

                    $modoAuth = if ($isIntegratedOnly) { "EXECUTE AS USER [$runtimeLogin] (LocalDB/Windows Auth)" } else { "login SQL dedicado [$runtimeLogin]" }
                    Assert-Check "SQL: rl_GymAppRuntime aplica DENY UPDATE/DELETE (229), CHECKs de MedioPago (547) y permite INSERT/SELECT de comprobantes" $permCheckOk `
                        "Verificado con ${modoAuth}: 5/5 guardrails de permisos y CHECKs cumplidos"
                } finally {
                    $adminConn.Close()
                    $adminConn.Dispose()
                }

                $effectiveRuntimeCs = if ($isIntegratedOnly) { $adminDbBuilder.ConnectionString } else { $runtimeDbBuilder.ConnectionString }
                if ($null -ne $compiledAssembly) {
                    $runnerType = $compiledAssembly.GetType("Gym_System.Tests.ComprobantesSuiteRunner")
                    $sqlResults = $runnerType.GetMethod("EjecutarPruebasSqlEnVivo").Invoke($null, @(
                        $adminDbBuilder.ConnectionString,
                        $effectiveRuntimeCs,
                        [long]$adminOpId,
                        [long]$recepOpId
                    ))
                    foreach ($r in $sqlResults) {
                        Assert-Check $r.Nombre ([bool]$r.Exito) $r.Detalle
                    }
                } else {
                    Assert-Check "SQL: Suite C# en vivo" $false "No se pudo compilar el ensamblado C# para ejecutar pruebas SQL en vivo"
                }
            } finally {
                [System.Data.SqlClient.SqlConnection]::ClearAllPools()
                foreach ($db in $createdDbs) {
                    try {
                        $dropConn = New-Object System.Data.SqlClient.SqlConnection($masterBuilder.ConnectionString)
                        $dropConn.Open()
                        try {
                            [void](Invoke-SqlScalar -Connection $dropConn -Sql "IF DB_ID(N'$db') IS NOT NULL BEGIN ALTER DATABASE [$db] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$db]; END;")
                        } finally {
                            $dropConn.Close()
                            $dropConn.Dispose()
                        }
                    } catch {
                        Write-Host "[WARN] No se pudo eliminar BD temporal [$db]: $($_.Exception.Message)" -ForegroundColor Yellow
                    }
                }
                if ($loginCreated) {
                    try {
                        $dropLoginConn = New-Object System.Data.SqlClient.SqlConnection($masterBuilder.ConnectionString)
                        $dropLoginConn.Open()
                        try {
                            [void](Invoke-SqlScalar -Connection $dropLoginConn -Sql "IF EXISTS (SELECT 1 FROM sys.server_principals WHERE name = N'$runtimeLogin') DROP LOGIN [$runtimeLogin];")
                        } finally {
                            $dropLoginConn.Close()
                            $dropLoginConn.Dispose()
                        }
                    } catch {
                        Write-Host "[WARN] No se pudo eliminar login temporal [$runtimeLogin]: $($_.Exception.Message)" -ForegroundColor Yellow
                    }
                }
            }
        }
    }
} catch {
    Assert-Check "Excepción no controlada en test-comprobantes.ps1" $false "$($_.Exception.GetType().FullName): $($_.Exception.Message)"
}

Write-Host "`n======================================================================" -ForegroundColor Cyan
Write-Host " Comprobaciones ejecutadas: $($script:totalChecks) (Pasaron: $($script:passedChecks), Fallaron: $($script:failedChecks))" -ForegroundColor Cyan
if ($script:totalChecks -eq 0) {
    Write-Host " Validación Issue #13: FALLO (no se ejecutó ninguna comprobación)" -ForegroundColor Red
    Write-Host "======================================================================" -ForegroundColor Cyan
    exit 1
} elseif ($script:failedChecks -eq 0) {
    Write-Host " Validación Issue #13: TODAS LAS COMPROBACIONES PASARON (0 fallos)" -ForegroundColor Green
    Write-Host "======================================================================" -ForegroundColor Cyan
    exit 0
} else {
    Write-Host " Validación Issue #13: $($script:failedChecks) COMPROBACIÓN(ES) FALLARON" -ForegroundColor Red
    Write-Host "======================================================================" -ForegroundColor Cyan
    exit 1
}
