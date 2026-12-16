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
    $opsDocText = Get-Content -LiteralPath (Join-Path $RepoRoot "Docs\OPERATIONS.md") -Raw -Encoding UTF8

    Assert-Check "Migración 005 transaccional, idempotente, con FolioComprobante solo con MedioPago, CK_Pagos_Comprobante_Obligatorio y lotes separados" (
        ($mig005Text -match 'SET\s+ANSI_NULLS\s+ON') -and
        ($mig005Text -match 'SET\s+QUOTED_IDENTIFIER\s+ON') -and
        ($mig005Text -match 'SET\s+XACT_ABORT\s+ON') -and
        ($mig005Text -match 'BEGIN\s+TRANSACTION') -and
        ($mig005Text -match 'ROLLBACK\s+TRANSACTION') -and
        ($mig005Text -match "COL_LENGTH\s*\(\s*N'dbo\.Pagos'\s*,\s*N'MedioPago'\s*\)") -and
        ($mig005Text -match "COL_LENGTH\s*\(\s*N'dbo\.Pagos'\s*,\s*N'OperadorId'\s*\)") -and
        ($mig005Text -match 'WHEN\s+MedioPago\s+IS\s+NOT\s+NULL[\s\S]*?PERSISTED') -and
        ($mig005Text -match 'EXEC\s+sp_executesql[\s\S]*?FK_Pago_Operador') -and
        ($mig005Text -match 'CK_Pagos_Comprobante_Obligatorio') -and
        ($mig005Text -match 'EXEC\s+sp_executesql[\s\S]*?CREATE\s+UNIQUE\s+NONCLUSTERED\s+INDEX\s+UX_Pagos_FolioComprobante[\s\S]*?WHERE\s+MedioPago\s+IS\s+NOT\s+NULL') -and
        ($mig005Text -match 'SUM\s*\(\s*Monto\s*\)')
    ) "005_comprobantes.sql exige MedioPago y OperadorId en pagos nuevos, limita folio a pagos con medio y usa índice filtrado"

    Assert-Check "Migración 005 crea dbo.ReferenciasCobroAnuladas idempotente, append-only y con referencia única" (
        ($mig005Text -match "IF\s+OBJECT_ID\s*\(\s*N'dbo\.ReferenciasCobroAnuladas'\s*,\s*N'U'\s*\)\s+IS\s+NULL") -and
        ($mig005Text -match 'UX_ReferenciasCobroAnuladas_Referencia\s+UNIQUE\s*\(\s*ReferenciaOperacion\s*\)') -and
        ($mig005Text -match 'FK_ReferenciaAnulada_Operador') -and
        ($mig005Text -match 'GRANT\s+SELECT,\s*INSERT\s+ON\s+dbo\.ReferenciasCobroAnuladas') -and
        ($mig005Text -match 'DENY\s+UPDATE,\s*DELETE\s+ON\s+dbo\.ReferenciasCobroAnuladas') -and
        ($schemaText -match 'CREATE\s+TABLE\s+dbo\.ReferenciasCobroAnuladas') -and
        ($schemaText -match 'UX_ReferenciasCobroAnuladas_Referencia') -and
        ($leastPrivText -match 'GRANT\s+SELECT,\s*INSERT\s+ON\s+dbo\.ReferenciasCobroAnuladas\s+TO\s+\[rl_GymAppRuntime\]') -and
        ($leastPrivText -match 'DENY\s+UPDATE,\s*DELETE\s+ON\s+dbo\.ReferenciasCobroAnuladas\s+TO\s+\[rl_GymAppRuntime\]')
    ) "Anulación definitiva de referencias en 005, instalación limpia y privilegios mínimos"

    Assert-Check "PagoButWindow usa ObtenerOReutilizarReferenciaUnicaPorSocio (la función probada) y ofrece anulación en servidor" (
        ($pagoButCsText -match '_controlReintento\.ObtenerOReutilizarReferenciaUnicaPorSocio\s*\(') -and
        (-not ($pagoButCsText -match '_controlReintento\.ObtenerOReutilizarReferencia\s*\(')) -and
        ($pagoButXamlText -match 'x:Name="btnAnularPendiente"') -and
        ($pagoButXamlText -match 'Click="btnAnularPendiente_Click"') -and
        ($pagoButCsText -match '_controlReintento\.AnularPendienteEnServidor\s*\(') -and
        ($pagoButCsText -match 'catch\s*\(\s*ReferenciaCobroAnuladaException') -and
        ($pagoButCsText -match 'PuedeAnularPendiente')
    ) "La ventana genera referencias con la función cubierta por las pruebas y solo libera la pendiente tras anular en el servidor"

    Assert-Check "Docs/OPERATIONS.md: el simulacro manual inserta pagos compatibles con 005 (MedioPago y operador)" (
        -not [regex]::IsMatch($opsDocText, 'INSERT\s+INTO\s+dbo\.Pagos\s*\((?![^)]*MedioPago)[^)]*\)')
    ) "Ningún INSERT de dbo.Pagos en OPERATIONS.md omite MedioPago/OperadorId (CK_Pagos_Comprobante_Obligatorio rechazaría con 547)"

    Assert-Check "SistemaGimnasio.sql sincronizado con migración 005 (CK_Pagos_Comprobante_Obligatorio y UX_Pagos_FolioComprobante filtrado)" (
        ($schemaText -match 'MedioPago\s+NVARCHAR\s*\(\s*40\s*\)\s+NULL') -and
        ($schemaText -match 'OperadorId\s+BIGINT\s+NULL') -and
        ($schemaText -match 'VigenciaInicioHistorico\s+DATETIME\s+NULL') -and
        ($schemaText -match 'VigenciaFinHistorico\s+DATETIME\s+NULL') -and
        ($schemaText -match 'FolioComprobante\s+AS\s*\([\s\S]*?WHEN\s+MedioPago\s+IS\s+NOT\s+NULL[\s\S]*?PERSISTED') -and
        ($schemaText -match 'UX_Pagos_FolioComprobante[\s\S]*?WHERE\s+MedioPago\s+IS\s+NOT\s+NULL') -and
        ($schemaText -match 'FK_Pago_Operador') -and
        ($schemaText -match 'CK_Pagos_MedioPago_NoVacio') -and
        ($schemaText -match 'CK_Pagos_Comprobante_Obligatorio')
    ) "Instalación limpia y migración 005 definen el mismo esquema y restricciones"

    Assert-Check "App.config define MediosPagoPermitidos configurable (Efectivo,Tarjeta,Transferencia)" (
        ($appConfigText -match 'key="MediosPagoPermitidos"') -and
        ($appConfigText -match 'Efectivo,Tarjeta,Transferencia')
    ) "Lista configurable de medios de pago declarada en App.config"

    Assert-Check "Configure-SqlLeastPrivilege.sql conserva dbo.Pagos append-only (SELECT/INSERT, DENY UPDATE/DELETE)" (
        ($leastPrivText -match 'GRANT\s+SELECT,\s*INSERT\s+ON\s+dbo\.Pagos\s+TO\s+\[rl_GymAppRuntime\]') -and
        ($leastPrivText -match 'DENY\s+UPDATE,\s*DELETE\s+ON\s+dbo\.Pagos\s+TO\s+\[rl_GymAppRuntime\]')
    ) "rl_GymAppRuntime no puede modificar ni borrar pagos/comprobantes"

    Assert-Check "PagoButWindow persiste instantánea del plan al reabrir, bloquea descarte incierto y usa verificación bloqueante" (
        ($pagoButXamlText -match 'x:Name="cmbMedioPago"') -and
        ($pagoButXamlText -match 'x:Name="panelResumen"') -and
        ($pagoButXamlText -match 'x:Name="panelIncierto"') -and
        ($pagoButXamlText -match 'x:Name="panelConfirmado"') -and
        ($pagoButXamlText -match 'x:Name="btnVerificarCobro"') -and
        (-not ($pagoButXamlText -match 'btnDescartarPendiente')) -and
        (-not ($pagoButCsText -match 'btnDescartarPendiente_Click')) -and
        ($pagoButCsText -match 'PrepararResumenCobro\s*\(') -and
        ($pagoButCsText -match 'PlanModificadoDuranteCobroException') -and
        ($pagoButCsText -match 'GuardarContextoPendiente\s*\(') -and
        ($pagoButCsText -match 'TryObtenerPlanMostradoPendiente\s*\(') -and
        ($pagoButCsText -match 'VerificarPagoPendiente\s*\(') -and
        ($pagoButCsText -match 'CoordinadorEstadoCobro') -and
        ($pagoButCsText -match 'EstadoInterfazCobro\.EnCurso') -and
        ($pagoButCsText -match 'EstadoInterfazCobro\.Confirmado') -and
        ($pagoButCsText -match 'EstadoInterfazCobro\.ResultadoIncierto') -and
        ($pagoButCsText -match 'ComprobanteWindow') -and
        ($pagoButCsText -match 'ComprobanteDocumentoBuilder\.Imprimir')
    ) "PagoButWindow guarda PlanMostrado con la pendiente, elimina descarte inseguro de inciertas y verifica con bloqueo"

    Assert-Check "Miembros_Conexion usa WITH (READCOMMITTEDLOCK) y VerificarPagoPendiente para seguridad bajo RCSI" (
        ($miembrosConnText -match 'WITH\s*\(\s*READCOMMITTEDLOCK\s*\)') -and
        ($miembrosConnText -match 'public\s+PagoRegistrado\s+VerificarPagoPendiente\s*\(') -and
        ($miembrosConnText -match 'solicitud\.PlanMostrado\s*==\s*null') -and
        ($miembrosConnText -match 'ObtenerOCrearUnicaPorSocio')
    ) "Lectura bloqueante bajo RCSI, verificación con UPDLOCK en Miembros y exigencia de PlanMostrado en 005"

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

    Assert-Check "Docs/COMPROBANTES.md documenta decisiones, RCSI (#35), acuerdo con recepción y alcance no fiscal" (
        ($docCompText -match 'Efectivo') -and
        ($docCompText -match 'Tarjeta') -and
        ($docCompText -match 'Transferencia') -and
        ($docCompText -match 'acordarse con recepción') -and
        ($docCompText -match 'no fiscal') -and
        ($docCompText -match '005_comprobantes\.sql') -and
        ($docCompText -match 'READ_COMMITTED_SNAPSHOT') -and
        ($docCompText -match 'Resultado incierto')
    ) "Documentación de comprobantes completa y consistente"

    # ---------------------------------------------------------
    # Sección 2: Suite en memoria compilada en fresco con Roslyn csc.exe
    # ---------------------------------------------------------
    Write-Host "`n--- Sección 2: Pruebas en Memoria (Folio, Medios, Estados UI, Reapertura, Autorización) ---" -ForegroundColor Yellow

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
using System.Threading;
using System.Threading.Tasks;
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

                // 3. SolicitudCobro.CrearConfirmada exige resumen, medio de pago y consistencia de monto
                Ejecutar(resultados, "SolicitudCobro exige medio de pago válido y coherencia entre Monto y PlanMostrado", () =>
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
                    AssertLanza<ArgumentException>(() => new SolicitudCobro(
                        10, 2, CobroReferencia.GenerarNueva(), resumen.FechaPago, 999.00m, "Efectivo", resumen.CrearInstantaneaPlan()));

                    SolicitudCobro sol = SolicitudCobro.CrearConfirmada(resumen, "tarjeta", CobroReferencia.GenerarNueva());
                    if (sol.MedioPago != "Tarjeta" || sol.PlanMostrado == null || sol.PlanMostrado.PrecioPlan != 500.00m || sol.PlanMostrado.DuracionPlan != 1)
                        throw new Exception("SolicitudCobro.CrearConfirmada no conservó medio normalizado o instantánea de plan.");
                });

                // 4. Máquina de estados de la interfaz: EnCurso, Confirmado, ResultadoIncierto (sin descarte), PlanModificado
                Ejecutar(resultados, "CoordinadorEstadoCobro distingue EnCurso (bloqueado), Confirmado, ResultadoIncierto y PlanModificado", () =>
                {
                    CoordinadorEstadoCobro ui = new CoordinadorEstadoCobro();
                    ResumenCobro r1 = new ResumenCobro(
                        10, "Ana Prueba", 2, "Mensual", 500m, 1, "Meses",
                        new DateTime(2026, 8, 10), null, null,
                        new DateTime(2026, 8, 10), new DateTime(2026, 9, 10));

                    if (ui.EstadoActual != EstadoInterfazCobro.Seleccion || !ui.ControlesEdicionHabilitados)
                        throw new Exception("Estado inicial debe ser Seleccion con controles habilitados.");

                    ui.MostrarResumen(r1, "Efectivo");
                    if (ui.EstadoActual != EstadoInterfazCobro.Resumen || ui.ControlesEdicionHabilitados || !ui.PuedeConfirmarResumen)
                        throw new Exception("Estado Resumen debe bloquear edición y habilitar confirmación.");

                    string ref1 = CobroReferencia.GenerarNueva();
                    ui.IniciarGuardado(ref1);
                    if (ui.EstadoActual != EstadoInterfazCobro.EnCurso || ui.ControlesEdicionHabilitados || ui.PuedeConfirmarResumen || ui.PuedeIniciarNuevoCobro)
                        throw new Exception("Estado EnCurso debe bloquear edición, confirmación y nuevos cobros.");

                    ResumenCobro r2 = new ResumenCobro(
                        10, "Ana Prueba", 2, "Mensual", 600m, 1, "Meses",
                        new DateTime(2026, 8, 10), null, null,
                        new DateTime(2026, 8, 10), new DateTime(2026, 9, 10));
                    ui.RegistrarPlanModificado("Precio cambió 500 -> 600", r2);
                    if (ui.EstadoActual != EstadoInterfazCobro.Resumen || ui.UltimoResumen.PrecioPlan != 600m || string.IsNullOrWhiteSpace(ui.AvisoPlanModificado))
                        throw new Exception("Plan modificado debe volver a Resumen con nuevo precio y aviso.");

                    string ref2 = CobroReferencia.GenerarNueva();
                    ui.IniciarGuardado(ref2);
                    ui.RegistrarResultadoIncierto(ref2, "Timeout SQL", verificadoNoExiste: false, planMostrado: r2.CrearInstantaneaPlan(), medioPago: "Efectivo");
                    if (ui.EstadoActual != EstadoInterfazCobro.ResultadoIncierto ||
                        ui.ControlesEdicionHabilitados ||
                        ui.PuedeIniciarNuevoCobro ||
                        !ui.PuedeVerificarPendiente ||
                        ui.PuedeReintentarMismaReferencia ||
                        ui.PlanMostradoPendiente == null ||
                        ui.PlanMostradoPendiente.PrecioPlan != 600m)
                    {
                        throw new Exception("ResultadoIncierto debe conservar PlanMostradoPendiente, bloquear nuevo cobro y exigir verificar.");
                    }

                    AssertLanza<InvalidOperationException>(() => ui.MostrarResumen(r2, "Efectivo"));
                    AssertLanza<InvalidOperationException>(() => ui.VolverASeleccion());

                    ui.RegistrarVerificacionNoEncontrado();
                    if (ui.EstadoActual != EstadoInterfazCobro.ResultadoIncierto ||
                        ui.PuedeIniciarNuevoCobro ||
                        !ui.PuedeVerificarPendiente ||
                        !ui.PuedeReintentarMismaReferencia)
                    {
                        throw new Exception("Tras verificar no encontrado debe permitir reintento con misma ref y seguir bloqueando nuevo cobro.");
                    }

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

                // 5. Autorización fail-closed sin sesión y acceso para recepción en comprobantes y VerificarPagoPendiente
                Ejecutar(resultados, "PrepararResumenCobro, VerificarPagoPendiente y comprobantes exigen CobrarPlan y validan entradas", () =>
                {
                    Miembro_Conexion conn = new Miembro_Conexion(connNoSql);
                    AssertLanza<AutorizacionException>(() => conn.PrepararResumenCobro(1, 1, reloj));
                    AssertLanza<AutorizacionException>(() => conn.VerificarPagoPendiente(1, "REF-1"));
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
                        AssertLanza<ArgumentOutOfRangeException>(() => conn.VerificarPagoPendiente(0, "REF-1"));
                        AssertLanza<ArgumentException>(() => conn.VerificarPagoPendiente(1, "  "));
                        AssertLanza<ArgumentOutOfRangeException>(() => conn.ObtenerComprobantesPorMiembro(0));
                        AssertLanza<ArgumentOutOfRangeException>(() => conn.ObtenerComprobantePorPagoId(0));
                        AssertLanza<ArgumentException>(() => conn.ObtenerComprobantePorReferencia("  "));
                        AssertLanza<ArgumentException>(() => conn.ObtenerComprobantePorFolio("  "));
                    }
                });

                // 6. Bloqueante #1 (en memoria): ControlReintentoCobro persiste InstantaneaPlanMostrado y MedioPago al cerrar/reabrir ventana
                Ejecutar(resultados, "Bloqueante #1: ControlReintentoCobro persiste InstantaneaPlanMostrado y MedioPago al reabrir ventana", () =>
                {
                    RegistroReferenciasCobroPendientes reg = new RegistroReferenciasCobroPendientes();
                    DateTime fecha = new DateTime(2026, 8, 10);
                    InstantaneaPlanMostrado snapOriginal = new InstantaneaPlanMostrado(
                        "Plan Mensual", 500.00m, 1, "Meses", fecha, fecha.AddMonths(1));

                    // Ventana 1 registra referencia pendiente + contexto completo y se cierra sin confirmar
                    ControlReintentoCobro ventana1 = new ControlReintentoCobro(reg);
                    bool eraPend1;
                    string refPend = ventana1.ObtenerOReutilizarReferencia(15, 3, fecha, 500.00m, out eraPend1);
                    ventana1.GuardarContextoPendiente(15, 3, fecha, 500.00m, "transferencia", snapOriginal);

                    // Ventana 2 reabre y recupera referencia + MedioPago + InstantaneaPlanMostrado
                    ControlReintentoCobro ventana2 = new ControlReintentoCobro(reg);
                    ClaveOperacionCobro clave;
                    string refOut;
                    string medioOut;
                    InstantaneaPlanMostrado planOut;
                    if (!ventana2.TryObtenerPendientePorSocio(15, out clave, out refOut) || refOut != refPend)
                        throw new Exception("No recuperó referencia pendiente.");
                    if (!ventana2.TryObtenerMedioPagoPendiente(clave, out medioOut) || medioOut != "Transferencia")
                        throw new Exception("No recuperó MedioPago normalizado ('Transferencia').");
                    if (!ventana2.TryObtenerPlanMostradoPendiente(clave, out planOut) || planOut == null ||
                        planOut.NombrePlan != "Plan Mensual" || planOut.PrecioPlan != 500.00m ||
                        planOut.DuracionPlan != 1 || planOut.UnidadDuracion != "Meses" ||
                        planOut.NuevaVigenciaFin != fecha.AddMonths(1))
                    {
                        throw new Exception("No recuperó la instantánea completa del resumen (PlanMostrado) al reabrir la ventana.");
                    }

                    ventana2.ConfirmarCompletado(15, 3, fecha, 500.00m);
                    if (ventana2.TryObtenerMedioPagoPendiente(clave, out medioOut) ||
                        ventana2.TryObtenerPlanMostradoPendiente(clave, out planOut))
                    {
                        throw new Exception("ConfirmarCompletado no limpió MedioPago ni PlanMostrado pendientes.");
                    }
                });

                // 7. Bloqueante #2 (en memoria): ObtenerOReutilizarReferenciaUnicaPorSocio impide generar nuevo GUID mientras haya pendiente
                Ejecutar(resultados, "Bloqueante #2: ObtenerOReutilizarReferenciaUnicaPorSocio impide generar nueva referencia mientras exista pendiente", () =>
                {
                    RegistroReferenciasCobroPendientes reg = new RegistroReferenciasCobroPendientes();
                    ControlReintentoCobro ctrl = new ControlReintentoCobro(reg);
                    DateTime fecha = new DateTime(2026, 8, 10);

                    bool eraPend1;
                    string ref1 = ctrl.ObtenerOReutilizarReferenciaUnicaPorSocio(20, 1, fecha, 500m, out eraPend1);
                    if (eraPend1 || string.IsNullOrWhiteSpace(ref1))
                        throw new Exception("Primer intento no debía ser pendiente.");

                    // Reintento con la misma operación sí reutiliza ref1
                    bool eraPend2;
                    string refReintento = ctrl.ObtenerOReutilizarReferenciaUnicaPorSocio(20, 1, fecha, 500m, out eraPend2);
                    if (!eraPend2 || refReintento != ref1)
                        throw new Exception("El reintento no devolvió la misma referencia.");

                    // Intentar generar un GUID nuevo para el mismo socio (otro plan/fecha/importe) falla cerrado
                    AssertLanza<InvalidOperationException>(() =>
                    {
                        bool ep;
                        ctrl.ObtenerOReutilizarReferenciaUnicaPorSocio(20, 2, fecha.AddDays(1), 250m, out ep);
                    });

                    // Otro socio (21) sí puede iniciar su propia operación
                    bool eraPendOtro;
                    string refOtro = ctrl.ObtenerOReutilizarReferenciaUnicaPorSocio(21, 1, fecha, 500m, out eraPendOtro);
                    if (eraPendOtro || refOtro == ref1)
                        throw new Exception("Otro socio no pudo iniciar su operación.");

                    // Tras confirmar el socio 20, una segunda renovación legítima recibe GUID nuevo
                    ctrl.ConfirmarCompletado(20, 1, fecha, 500m);
                    bool eraPendNueva;
                    string refNueva = ctrl.ObtenerOReutilizarReferenciaUnicaPorSocio(20, 2, fecha.AddDays(1), 250m, out eraPendNueva);
                    if (eraPendNueva || refNueva == ref1)
                        throw new Exception("Tras confirmar, el socio 20 debía poder iniciar una nueva operación.");
                });

                // 7b. Anulación (en memoria): desde ResultadoIncierto solo se vuelve a Selección tras anular
                Ejecutar(resultados, "CoordinadorEstadoCobro: tras anular la pendiente vuelve a Selección sin resumen y permite un cobro nuevo", () =>
                {
                    CoordinadorEstadoCobro coord = new CoordinadorEstadoCobro();
                    coord.RegistrarResultadoIncierto(CobroReferencia.GenerarNueva(), "Intento en efectivo revertido.");
                    if (!coord.PuedeAnularPendiente || coord.PuedeIniciarNuevoCobro)
                        throw new Exception("Con referencia incierta debía poder anularse y no iniciar un cobro nuevo.");
                    AssertLanza<InvalidOperationException>(() => coord.VolverASeleccion());

                    coord.RegistrarAnulacion("Cobro pendiente anulado.");
                    if (coord.EstadoActual != EstadoInterfazCobro.Seleccion || coord.PuedeAnularPendiente ||
                        !coord.PuedeIniciarNuevoCobro || coord.UltimoResumen != null || coord.ReferenciaIncierta != null)
                        throw new Exception("Tras la anulación el coordinador no quedó en Selección limpia.");

                    ControlReintentoCobro sinPendiente = new ControlReintentoCobro(new RegistroReferenciasCobroPendientes());
                    AssertLanza<InvalidOperationException>(() => sinPendiente.AnularPendienteEnServidor(new Miembro_Conexion("Data Source=.;Initial Catalog=x;Integrated Security=True"), 30, "Motivo de prueba"));
                });

                // 8. Bloqueante #3 (en memoria): ComprobanteInterno no fabrica folio para pagos sin MedioPago
                Ejecutar(resultados, "Bloqueante #3: ComprobanteInterno.DesdePagoRegistrado devuelve null para pagos sin MedioPago ni folio", () =>
                {
                    PagoRegistrado sinMedio = new PagoRegistrado
                    {
                        Id = 99,
                        IdMiembro = 1,
                        IdMembresia = 1,
                        Fecha = reloj,
                        Monto = 500m,
                        MedioPago = null,
                        FolioComprobante = null
                    };
                    if (ComprobanteInterno.DesdePagoRegistrado(sinMedio) != null)
                        throw new Exception("Se fabricó un comprobante para un pago sin MedioPago ni FolioComprobante.");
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
            string rcsiAdminConnectionString,
            string rcsiRuntimeConnectionString,
            long adminOperadorId,
            long recepcionOperadorId,
            long rcsiOperadorId)
        {
            List<ComprobanteTestResultado> resultados = new List<ComprobanteTestResultado>();
            DateTime relojUtc = new DateTime(2026, 8, 10, 16, 0, 0, DateTimeKind.Utc);
            SesionOperador.ConfigurarRelojUtc(() => relojUtc);
            MedioPagoCatalogo.RestablecerPorDefecto();

            Autorizacion.ConfigurarValidadorOperador(id =>
            {
                if (id == recepcionOperadorId || id == rcsiOperadorId)
                {
                    return new OperadorResumen(id, "recep.sql.comp", "Recepcion SQL Comprobantes", RolOperador.Recepcion, true, false, relojUtc);
                }
                return new OperadorResumen(id, "admin.sql.comp", "Admin SQL Comprobantes", RolOperador.Admin, true, false, relojUtc);
            });

            if (adminOperadorId <= 0 || recepcionOperadorId <= 0 || rcsiOperadorId <= 0 ||
                adminOperadorId == recepcionOperadorId || adminOperadorId == rcsiOperadorId || recepcionOperadorId == rcsiOperadorId)
            {
                throw new InvalidOperationException("Fixture inválida: los IDs de operador deben ser positivos y distintos (admin=" +
                    adminOperadorId + ", recepcion=" + recepcionOperadorId + ", rcsi=" + rcsiOperadorId + ").");
            }

            OperadorAutenticado opAdmin = new OperadorAutenticado(
                adminOperadorId, "admin.sql.comp", "Admin SQL Comprobantes", RolOperador.Admin, relojUtc);
            OperadorAutenticado opRecep = new OperadorAutenticado(
                recepcionOperadorId, "recep.sql.comp", "Recepcion SQL Comprobantes", RolOperador.Recepcion, relojUtc);
            OperadorAutenticado opRcsi = new OperadorAutenticado(
                rcsiOperadorId, "recep.sql.comp", "Recepcion SQL Comprobantes", RolOperador.Recepcion, relojUtc);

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

                    // SQL 2: Medio de pago Y PlanMostrado obligatorios en BD con migración 005
                    Ejecutar(resultados, "SQL: Cobro sin medio de pago, con medio inválido o con PlanMostrado=null es rechazado sin insertar pagos", () =>
                    {
                        long pagosAntes;
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            pagosAntes = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                        }

                        DateTime fecha = new DateTime(2026, 8, 10, 10, 5, 0);
                        SolicitudCobro sinMedio = new SolicitudCobro(idSocioNuevo, idPlanMensual, CobroReferencia.GenerarNueva(), fecha, 500.00m);
                        SolicitudCobro sinPlanMostrado = new SolicitudCobro(idSocioNuevo, idPlanMensual, CobroReferencia.GenerarNueva(), fecha, 500.00m, "Efectivo", null);
                        AssertLanza<ArgumentException>(() => miembrosRuntime.RegistrarPagoIdempotente(sinMedio));
                        AssertLanza<ArgumentException>(() => miembrosRuntime.RegistrarPagoIdempotente(sinPlanMostrado));
                        AssertLanza<ArgumentException>(() => miembrosRuntime.RegistrarPago(idSocioNuevo, idPlanMensual, fecha, 500.00m, CobroReferencia.GenerarNueva(), "Efectivo", null));
                        AssertLanza<ArgumentException>(() => miembrosRuntime.RegistrarPago(idSocioNuevo, idPlanMensual, fecha, 500.00m, CobroReferencia.GenerarNueva(), ""));
                        AssertLanza<ArgumentException>(() => miembrosRuntime.RegistrarPago(idSocioNuevo, idPlanMensual, fecha, 500.00m, CobroReferencia.GenerarNueva(), "Cripto"));

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long pagosDespues = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                            if (pagosDespues != pagosAntes)
                                throw new Exception("Se insertaron pagos pese a faltar MedioPago o PlanMostrado.");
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

                    // SQL 7 (Bloqueante #1): Reabrir ventana tras intento revertido + plan modificado -> reintento con misma ref exige reconfirmación
                    Ejecutar(resultados, "SQL Bloqueante #1: Reintentar con misma referencia tras reabrir ventana conserva PlanMostrado y rechaza si el plan cambió", () =>
                    {
                        RegistroReferenciasCobroPendientes registro = new RegistroReferenciasCobroPendientes();
                        DateTime fecha = new DateTime(2026, 8, 10, 12, 0, 0);

                        // Ventana 1 muestra resumen ($650, 1 Meses), guarda pendiente + contexto, falla/revierte y cierra
                        ResumenCobro resumenV1 = miembrosRuntime.PrepararResumenCobro(idSocioNuevo, idPlanMensual, fecha);
                        ControlReintentoCobro ventana1 = new ControlReintentoCobro(registro);
                        bool eraPend1;
                        string refPendiente = ventana1.ObtenerOReutilizarReferenciaUnicaPorSocio(
                            idSocioNuevo, idPlanMensual, fecha, resumenV1.PrecioPlan, out eraPend1);
                        ventana1.GuardarContextoPendiente(
                            idSocioNuevo, idPlanMensual, fecha, resumenV1.PrecioPlan, "Tarjeta", resumenV1.CrearInstantaneaPlan());

                        // Mientras la ventana estuvo cerrada, admin edita precio ($650 -> $720) y duración (1 -> 2 Meses)
                        using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                        {
                            if (!planesRuntime.EditarMembresia(new Membresias_agregar(idPlanMensual, "Plan Mensual Comp", 2, 720.00m, "Meses")))
                                throw new Exception("No se pudo editar plan entre cierre y reapertura.");
                        }

                        long pagosAntes;
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            pagosAntes = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                        }

                        // Ventana 2 reabre, recupera referencia + medio + PlanMostrado, verifica en servidor (no existe) y reintenta con misma ref
                        ControlReintentoCobro ventana2 = new ControlReintentoCobro(registro);
                        ClaveOperacionCobro claveRec;
                        string refRec;
                        string medioRec;
                        InstantaneaPlanMostrado planRec;
                        if (!ventana2.TryObtenerPendientePorSocio(idSocioNuevo, out claveRec, out refRec) ||
                            !ventana2.TryObtenerMedioPagoPendiente(claveRec, out medioRec) ||
                            !ventana2.TryObtenerPlanMostradoPendiente(claveRec, out planRec) ||
                            refRec != refPendiente || planRec == null)
                        {
                            throw new Exception("Ventana 2 no recuperó referencia, medio de pago e instantánea del resumen.");
                        }

                        if (miembrosRuntime.VerificarPagoPendiente(idSocioNuevo, refRec) != null)
                            throw new Exception("La referencia revertida no debía existir todavía en SQL.");

                        PlanModificadoDuranteCobroException exReintento = null;
                        try
                        {
                            miembrosRuntime.RegistrarPago(
                                idSocioNuevo, claveRec.IdMembresia, claveRec.FechaPago, claveRec.Monto, refRec, medioRec, planRec);
                        }
                        catch (PlanModificadoDuranteCobroException ex)
                        {
                            exReintento = ex;
                        }

                        if (exReintento == null || exReintento.ResumenActualizado == null ||
                            exReintento.ResumenActualizado.PrecioPlan != 720.00m ||
                            exReintento.ResumenActualizado.DuracionPlan != 2)
                        {
                            throw new Exception("El reintento tras reabrir ventana no detectó el cambio de plan ($650/1M -> $720/2M).");
                        }

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long pagosDespues = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                            if (pagosDespues != pagosAntes)
                                throw new Exception("El reintento rechazado por cambio de plan insertó un pago indebido.");
                        }

                        // Tras reconfirmar con el resumen actualizado, el cobro sí se registra con $720 y 2 Meses
                        ResultadoRegistroPago reconf = miembrosRuntime.RegistrarPagoIdempotente(
                            SolicitudCobro.CrearConfirmada(exReintento.ResumenActualizado, medioRec, CobroReferencia.GenerarNueva()));
                        if (!reconf.Exitoso || reconf.Pago.Monto != 720.00m || reconf.Pago.DuracionPlanHistorico != 2)
                            throw new Exception("La reconfirmación posterior no aplicó el plan actualizado.");
                    });

                    // SQL 8: Recuperación tras resultado incierto (ya confirmado) recupera el pago original aunque el plan cambió después
                    Ejecutar(resultados, "SQL: Verificación tras resultado incierto recupera el pago original aunque el plan haya cambiado después (sin duplicar)", () =>
                    {
                        PagoRegistrado verificado = miembrosRuntime.VerificarPagoPendiente(idSocioNuevo, refEfectivo);
                        if (verificado == null || verificado.Id != idPagoEfectivo || verificado.FolioComprobante != folioEfectivo || verificado.MedioPago != "Efectivo")
                            throw new Exception("VerificarPagoPendiente no devolvió el pago con folio y medio de pago originales.");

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

                    // SQL 9: Reconsulta / reimpresión NO crea pagos, funciona para recepción/admin, y pagos legados sin medio NO tienen folio/comprobante
                    Ejecutar(resultados, "SQL: Reconsultar comprobantes no crea cargos, conserva datos tras baja y excluye pagos legados sin medio", () =>
                    {
                        long pagosAntes;
                        long auditsAntes;
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            pagosAntes = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                            auditsAntes = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'COBRO_PLAN';");
                        }

                        // Pago legado id=1 (sin MedioPago) NO devuelve comprobante ni tiene folio
                        if (miembrosRuntime.ObtenerComprobantePorPagoId(1) != null)
                            throw new Exception("Un pago legado sin MedioPago (id=1) no debe devolver comprobante.");

                        List<ComprobanteInterno> histRecep = miembrosRuntime.ObtenerComprobantesPorMiembro(idSocioNuevo);
                        if (histRecep.Count < 3 || histRecep.Any(c => string.IsNullOrWhiteSpace(c.MedioPago) || string.IsNullOrWhiteSpace(c.Folio)))
                            throw new Exception("Recepción no obtuvo comprobantes válidos con MedioPago y Folio.");

                        ComprobanteInterno porId = miembrosRuntime.ObtenerComprobantePorPagoId(idPagoEfectivo);
                        ComprobanteInterno porRef = miembrosRuntime.ObtenerComprobantePorReferencia(refEfectivo);
                        ComprobanteInterno porFolio = miembrosRuntime.ObtenerComprobantePorFolio(folioEfectivo);

                        if (porId == null || porRef == null || porFolio == null ||
                            porId.Folio != folioEfectivo || porRef.Folio != folioEfectivo || porFolio.IdPago != idPagoEfectivo ||
                            porId.Monto != 500.00m || porId.MedioPago != "Efectivo" || porId.OperadorUsuario != "recep.sql.comp")
                        {
                            throw new Exception("Reconsulta por Id/Referencia/Folio devolvió datos incompletos o distintos.");
                        }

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

                    // SQL 10 (Bloqueante #3): RegistrarPagoHistorial en BD 005 exige MedioPago y guarda OperadorId/Folio
                    Ejecutar(resultados, "SQL Bloqueante #3: RegistrarPagoHistorial exige MedioPago y registra OperadorId/Folio en BD 005", () =>
                    {
                        long pagosAntes;
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            pagosAntes = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                        }

                        AssertLanza<ArgumentException>(() =>
                            miembrosRuntime.RegistrarPagoHistorial(idPlanMensual, new DateTime(2026, 8, 10, 12, 30, 0), 720.00m, idSocioNuevo, CobroReferencia.GenerarNueva()));

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long pagosTrasRechazo = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                            if (pagosTrasRechazo != pagosAntes)
                                throw new Exception("RegistrarPagoHistorial sin MedioPago insertó una fila indebida.");
                        }

                        string refHist = CobroReferencia.GenerarNueva();
                        bool okHist = miembrosRuntime.RegistrarPagoHistorial(
                            idPlanMensual, new DateTime(2026, 8, 10, 12, 31, 0), 720.00m, idSocioNuevo, refHist, "Transferencia");
                        if (!okHist || miembrosRuntime.UltimoResultadoPago == null ||
                            miembrosRuntime.UltimoResultadoPago.Pago.MedioPago != "Transferencia" ||
                            miembrosRuntime.UltimoResultadoPago.Pago.OperadorId != recepcionOperadorId ||
                            string.IsNullOrWhiteSpace(miembrosRuntime.UltimoResultadoPago.FolioComprobante))
                        {
                            throw new Exception("RegistrarPagoHistorial con MedioPago no registró OperadorId o FolioComprobante.");
                        }
                    });

                    // SQL 11: Unicidad de FolioComprobante en pagos con MedioPago y NULL en legados sin MedioPago
                    Ejecutar(resultados, "SQL: Todos los pagos con MedioPago tienen FolioComprobante único y los legados sin MedioPago tienen NULL", () =>
                    {
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long conMedio = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE MedioPago IS NOT NULL;");
                            long foliosDistintos = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(DISTINCT FolioComprobante) FROM dbo.Pagos WHERE FolioComprobante IS NOT NULL;");
                            long legadosConFolio = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE MedioPago IS NULL AND FolioComprobante IS NOT NULL;");
                            long nuevosSinFolio = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE MedioPago IS NOT NULL AND (FolioComprobante IS NULL OR FolioComprobante NOT LIKE N'COMP-[0-9][0-9][0-9][0-9][0-9][0-9]%');");
                            if (conMedio < 5 || conMedio != foliosDistintos || legadosConFolio != 0 || nuevosSinFolio != 0)
                            {
                                throw new Exception("Inconsistencia de folios (se esperan conMedio>=5 y conMedio=distintos): conMedio=" + conMedio + ", distintos=" + foliosDistintos + ", legadosConFolio=" + legadosConFolio + ", nuevosSinFolio=" + nuevosSinFolio);
                            }
                        }
                    });

                    // SQL 13 (Ronda 2, bloqueante): anular la referencia pendiente tras un intento revertido
                    Ejecutar(resultados, "SQL Anulación: tras intento revertido, anular libera la pendiente, rechaza reintentos con la referencia anulada y permite cobrar con tarjeta", () =>
                    {
                        RegistroReferenciasCobroPendientes registro = new RegistroReferenciasCobroPendientes();
                        ControlReintentoCobro ventana = new ControlReintentoCobro(registro);
                        DateTime fecha = new DateTime(2026, 8, 10, 14, 0, 0);
                        ResumenCobro resumen = miembrosRuntime.PrepararResumenCobro(idSocioAnticipado, idPlanQuincenal, fecha);

                        // Intento en efectivo (camino de la ventana): pendiente + contexto; la transacción se revirtió (sin pago)
                        bool eraPend;
                        string refEfectivoRevertido = ventana.ObtenerOReutilizarReferenciaUnicaPorSocio(
                            idSocioAnticipado, idPlanQuincenal, fecha, resumen.PrecioPlan, out eraPend);
                        ventana.GuardarContextoPendiente(idSocioAnticipado, idPlanQuincenal, fecha, resumen.PrecioPlan, "Efectivo", resumen.CrearInstantaneaPlan());

                        // Mientras siga pendiente no se puede generar otra referencia (otro plan/medio)
                        AssertLanza<InvalidOperationException>(() =>
                        {
                            bool ep;
                            ventana.ObtenerOReutilizarReferenciaUnicaPorSocio(idSocioAnticipado, idPlanMensual, fecha, 720.00m, out ep);
                        });

                        long pagosAntes;
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            pagosAntes = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;");
                        }

                        // Una anulación que falla (motivo inválido) conserva la pendiente
                        AssertLanza<ArgumentException>(() => ventana.AnularPendienteEnServidor(miembrosRuntime, idSocioAnticipado, " "));
                        ClaveOperacionCobro claveTmp;
                        string refTmp;
                        if (!ventana.TryObtenerPendientePorSocio(idSocioAnticipado, out claveTmp, out refTmp) || refTmp != refEfectivoRevertido)
                            throw new Exception("Una anulación fallida liberó la referencia pendiente.");

                        ResultadoAnulacionReferencia anul = ventana.AnularPendienteEnServidor(miembrosRuntime, idSocioAnticipado, "El socio prefiere pagar con tarjeta");
                        if (anul.Estado != EstadoAnulacionReferencia.Anulada || !anul.IdAnulacion.HasValue || anul.ReferenciaOperacion != refEfectivoRevertido)
                            throw new Exception("La anulación no devolvió estado Anulada con su identificador.");
                        if (ventana.TryObtenerPendientePorSocio(idSocioAnticipado, out claveTmp, out refTmp))
                            throw new Exception("Tras anular en el servidor la pendiente local no se liberó.");

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long filaAnulada = EjecutarEscalarLong(conn,
                                "SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas WHERE id = @Id AND ReferenciaOperacion = @Ref AND IdMiembro = @M AND OperadorId = @Op AND OperadorUsuario = N'recep.sql.comp' AND Motivo = N'El socio prefiere pagar con tarjeta';",
                                new SqlParameter("@Id", anul.IdAnulacion.Value), new SqlParameter("@Ref", refEfectivoRevertido),
                                new SqlParameter("@M", idSocioAnticipado), new SqlParameter("@Op", recepcionOperadorId));
                            long auditAnul = EjecutarEscalarLong(conn,
                                "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'COBRO_ANULAR_REFERENCIA' AND entidadId = @Id AND operadorId = @Op AND detalle LIKE N'%' + @Ref + N'%';",
                                new SqlParameter("@Id", anul.IdAnulacion.Value), new SqlParameter("@Op", recepcionOperadorId), new SqlParameter("@Ref", refEfectivoRevertido));
                            if (filaAnulada != 1 || auditAnul != 1)
                                throw new Exception("Anulación sin registro (" + filaAnulada + ") o sin auditoría COBRO_ANULAR_REFERENCIA (" + auditAnul + ").");
                        }

                        // Reintentos con la referencia anulada: rechazados por todos los caminos de cobro, sin insertar pagos
                        InstantaneaPlanMostrado snap = resumen.CrearInstantaneaPlan();
                        AssertLanza<ReferenciaCobroAnuladaException>(() => miembrosRuntime.RegistrarPagoIdempotente(
                            new SolicitudCobro(idSocioAnticipado, idPlanQuincenal, refEfectivoRevertido, fecha, resumen.PrecioPlan, "Efectivo", snap)));
                        AssertLanza<ReferenciaCobroAnuladaException>(() => miembrosRuntime.RegistrarPago(
                            idSocioAnticipado, idPlanQuincenal, fecha, resumen.PrecioPlan, refEfectivoRevertido, "Tarjeta", snap));
                        AssertLanza<ReferenciaCobroAnuladaException>(() => miembrosRuntime.RegistrarPagoHistorial(
                            idPlanQuincenal, fecha, resumen.PrecioPlan, idSocioAnticipado, refEfectivoRevertido, "Efectivo"));

                        // Anular de nuevo es idempotente
                        ResultadoAnulacionReferencia otraVez = miembrosRuntime.AnularReferenciaPendiente(idSocioAnticipado, refEfectivoRevertido, "Reintento de anulación");
                        if (otraVez.Estado != EstadoAnulacionReferencia.YaAnulada || otraVez.IdAnulacion != anul.IdAnulacion)
                            throw new Exception("Repetir la anulación no fue idempotente (YaAnulada).");

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            if (EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;") != pagosAntes)
                                throw new Exception("Un reintento con la referencia anulada insertó un pago.");
                        }

                        // Cobro nuevo con tarjeta: referencia distinta y pago registrado
                        bool eraPendNueva;
                        string refTarjeta = ventana.ObtenerOReutilizarReferenciaUnicaPorSocio(
                            idSocioAnticipado, idPlanQuincenal, fecha, resumen.PrecioPlan, out eraPendNueva);
                        if (eraPendNueva || refTarjeta == refEfectivoRevertido)
                            throw new Exception("Tras anular no se generó una referencia nueva.");

                        ResultadoRegistroPago tarjeta = miembrosRuntime.RegistrarPagoIdempotente(
                            SolicitudCobro.CrearConfirmada(resumen, "Tarjeta", refTarjeta));
                        if (!tarjeta.Exitoso || tarjeta.FueReintentoIdempotente || tarjeta.Pago.MedioPago != "Tarjeta" || tarjeta.Comprobante == null)
                            throw new Exception("El cobro nuevo con tarjeta tras anular no se registró.");
                        ventana.ConfirmarCompletado(idSocioAnticipado, idPlanQuincenal, fecha, resumen.PrecioPlan);

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            if (EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos;") != pagosAntes + 1)
                                throw new Exception("El cobro con tarjeta no dejó exactamente un pago nuevo.");
                        }
                    });

                    // SQL 14: anular la referencia de un cobro que sí quedó registrado no anula y devuelve el comprobante
                    Ejecutar(resultados, "SQL Anulación: si el cobro ya existe la anulación falla, muestra su comprobante y no registra anulación; otro socio recibe conflicto", () =>
                    {
                        RegistroReferenciasCobroPendientes registro = new RegistroReferenciasCobroPendientes(() => refEfectivo);
                        ControlReintentoCobro ventana = new ControlReintentoCobro(registro);
                        bool eraPend;
                        ventana.ObtenerOReutilizarReferenciaUnicaPorSocio(idSocioNuevo, idPlanMensual, new DateTime(2026, 8, 10, 10, 10, 0), 500.00m, out eraPend);

                        ResultadoAnulacionReferencia r = ventana.AnularPendienteEnServidor(miembrosRuntime, idSocioNuevo, "Cancelación tras resultado incierto");
                        if (r.Estado != EstadoAnulacionReferencia.YaRegistrado || r.LiberaReferencia || r.PagoExistente == null ||
                            r.PagoExistente.Id != idPagoEfectivo || r.Comprobante == null || r.Comprobante.Folio != folioEfectivo)
                            throw new Exception("La anulación de un cobro ya registrado no devolvió el pago y su comprobante.");

                        ClaveOperacionCobro claveTmp;
                        string refTmp;
                        if (ventana.TryObtenerPendientePorSocio(idSocioNuevo, out claveTmp, out refTmp))
                            throw new Exception("La pendiente debía marcarse como completada al encontrarse el cobro.");

                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.AnularReferenciaPendiente(idSocioAnticipado, refEfectivo, "Socio equivocado"));

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            if (EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas WHERE ReferenciaOperacion = @Ref;", new SqlParameter("@Ref", refEfectivo)) != 0)
                                throw new Exception("Se registró una anulación para una referencia con pago existente.");
                        }
                    });

                    // SQL 12 (Bloqueante #2 / Issue #35): RCSI activado + transacción abierta concurrente
                    Ejecutar(resultados, "SQL Bloqueante #2 (#35): Con RCSI activado y transacción abierta, ObtenerPagoPorReferencia y VerificarPagoPendiente esperan y devuelven el pago confirmado", () =>
                    {
                        using (SesionOperador.UsarContextoTemporal(opRcsi, relojUtc))
                        {
                            long idPlanRcsi;
                            long idSocioRcsi;
                            using (SqlConnection c = new SqlConnection(rcsiAdminConnectionString))
                            {
                                c.Open();
                                long rcsiOn = EjecutarEscalarLong(c, "SELECT CAST(is_read_committed_snapshot_on AS BIGINT) FROM sys.databases WHERE name = DB_NAME();");
                                if (rcsiOn != 1)
                                    throw new Exception("La base de prueba RCSI no tiene READ_COMMITTED_SNAPSHOT activado.");
                                idPlanRcsi = EjecutarEscalarLong(c, "SELECT TOP 1 id FROM dbo.Membresias;");
                                idSocioRcsi = EjecutarEscalarLong(c, "SELECT TOP 1 id FROM dbo.Miembros;");
                            }

                            Miembro_Conexion rcsiClient = new Miembro_Conexion(rcsiRuntimeConnectionString);

                            // Caso A: Transacción concurrente ya insertó en dbo.Pagos (sin COMMIT todavía) bajo RCSI.
                            string refRcsiA = CobroReferencia.GenerarNueva();
                            using (SqlConnection txConn = new SqlConnection(rcsiAdminConnectionString))
                            {
                                txConn.Open();
                                long spidTx = EjecutarEscalarLong(txConn, "SELECT CAST(@@SPID AS BIGINT);");
                                using (SqlTransaction tx = txConn.BeginTransaction())
                                {
                                    using (SqlCommand cmdIns = new SqlCommand(@"
                                        INSERT INTO dbo.Pagos
                                            (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico,
                                             NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico,
                                             MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico)
                                        VALUES
                                            (@P, @M, '2026-08-10T13:00:00', 500.00, @Ref, N'Socio RCSI', N'Plan RCSI', 500.00, 1, N'Meses',
                                             N'Efectivo', @Op, N'recep.sql.comp', N'Recepcion SQL Comprobantes');", txConn, tx))
                                    {
                                        cmdIns.Parameters.AddWithValue("@P", idPlanRcsi);
                                        cmdIns.Parameters.AddWithValue("@M", idSocioRcsi);
                                        cmdIns.Parameters.AddWithValue("@Ref", refRcsiA);
                                        cmdIns.Parameters.AddWithValue("@Op", rcsiOperadorId);
                                        cmdIns.ExecuteNonQuery();
                                    }

                                    // Demostrar que una lectura normal SIN READCOMMITTEDLOCK devuelve 0 bajo RCSI (el bug original)
                                    using (SqlConnection snapConn = new SqlConnection(rcsiAdminConnectionString))
                                    {
                                        snapConn.Open();
                                        long sinBloqueo = EjecutarEscalarLong(snapConn, "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE ReferenciaOperacion = @Ref;", new SqlParameter("@Ref", refRcsiA));
                                        if (sinBloqueo != 0)
                                            throw new Exception("Bajo RCSI una lectura sin READCOMMITTEDLOCK debía ver 0 filas antes de COMMIT.");
                                    }

                                    // ObtenerPagoPorReferencia usa WITH (READCOMMITTEDLOCK): debe BLOQUEARSE esperando el COMMIT
                                    Task<PagoRegistrado> tareaConsulta = Task.Run(() => rcsiClient.ObtenerPagoPorReferencia(refRcsiA));
                                    EsperarBloqueoConstatado(rcsiAdminConnectionString, spidTx, tareaConsulta, "ObtenerPagoPorReferencia bajo RCSI");

                                    tx.Commit();

                                    if (!tareaConsulta.Wait(5000))
                                        throw new Exception("ObtenerPagoPorReferencia no completó tras COMMIT de la transacción concurrente.");

                                    PagoRegistrado encontrado = tareaConsulta.Result;
                                    if (encontrado == null || encontrado.ReferenciaOperacion != refRcsiA || string.IsNullOrWhiteSpace(encontrado.FolioComprobante))
                                        throw new Exception("ObtenerPagoPorReferencia devolvió vacío o incompleto tras el COMMIT bajo RCSI.");
                                }
                            }

                            // Caso B: Transacción concurrente tiene UPDLOCK en dbo.Miembros (pasos 1..4 de RegistrarPago, aún antes del INSERT en Pagos)
                            string refRcsiB = CobroReferencia.GenerarNueva();
                            using (SqlConnection txConn = new SqlConnection(rcsiAdminConnectionString))
                            {
                                txConn.Open();
                                long spidTx = EjecutarEscalarLong(txConn, "SELECT CAST(@@SPID AS BIGINT);");
                                using (SqlTransaction tx = txConn.BeginTransaction())
                                {
                                    using (SqlCommand cmdLock = new SqlCommand("SELECT Id FROM dbo.Miembros WITH (UPDLOCK, ROWLOCK) WHERE Id = @M;", txConn, tx))
                                    {
                                        cmdLock.Parameters.AddWithValue("@M", idSocioRcsi);
                                        cmdLock.ExecuteScalar();
                                    }

                                    // VerificarPagoPendiente adquiere UPDLOCK en Miembros + READCOMMITTEDLOCK en Pagos: espera incluso antes del INSERT
                                    Task<PagoRegistrado> tareaVerif = Task.Run(() => rcsiClient.VerificarPagoPendiente(idSocioRcsi, refRcsiB));
                                    EsperarBloqueoConstatado(rcsiAdminConnectionString, spidTx, tareaVerif, "VerificarPagoPendiente bajo RCSI (UPDLOCK del socio)");

                                    using (SqlCommand cmdIns = new SqlCommand(@"
                                        INSERT INTO dbo.Pagos
                                            (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico,
                                             NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico,
                                             MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico)
                                        VALUES
                                            (@P, @M, '2026-08-10T13:05:00', 500.00, @Ref, N'Socio RCSI', N'Plan RCSI', 500.00, 1, N'Meses',
                                             N'Tarjeta', @Op, N'recep.sql.comp', N'Recepcion SQL Comprobantes');", txConn, tx))
                                    {
                                        cmdIns.Parameters.AddWithValue("@P", idPlanRcsi);
                                        cmdIns.Parameters.AddWithValue("@M", idSocioRcsi);
                                        cmdIns.Parameters.AddWithValue("@Ref", refRcsiB);
                                        cmdIns.Parameters.AddWithValue("@Op", rcsiOperadorId);
                                        cmdIns.ExecuteNonQuery();
                                    }

                                    tx.Commit();

                                    if (!tareaVerif.Wait(5000))
                                        throw new Exception("VerificarPagoPendiente no completó tras COMMIT bajo RCSI.");

                                    PagoRegistrado encontradoB = tareaVerif.Result;
                                    if (encontradoB == null || encontradoB.ReferenciaOperacion != refRcsiB || encontradoB.MedioPago != "Tarjeta")
                                        throw new Exception("VerificarPagoPendiente no devolvió el pago recién confirmado tras esperar el bloqueo del socio bajo RCSI.");
                                }
                            }
                        }
                    });
                    // SQL 15 (Ronda 2): anulación concurrente con un cobro en curso bajo RCSI
                    Ejecutar(resultados, "SQL Anulación (#35): con RCSI y un cobro en curso con la misma referencia, la anulación espera el COMMIT y no deja pago y anulación a la vez", () =>
                    {
                        using (SesionOperador.UsarContextoTemporal(opRcsi, relojUtc))
                        {
                            long idPlanRcsi;
                            long idSocioRcsi;
                            using (SqlConnection c = new SqlConnection(rcsiAdminConnectionString))
                            {
                                c.Open();
                                idPlanRcsi = EjecutarEscalarLong(c, "SELECT TOP 1 id FROM dbo.Membresias;");
                                idSocioRcsi = EjecutarEscalarLong(c, "SELECT TOP 1 id FROM dbo.Miembros;");
                            }

                            Miembro_Conexion rcsiClient = new Miembro_Conexion(rcsiRuntimeConnectionString);
                            string refC = CobroReferencia.GenerarNueva();
                            Task<ResultadoAnulacionReferencia> tareaAnular;
                            using (SqlConnection txConn = new SqlConnection(rcsiAdminConnectionString))
                            {
                                txConn.Open();
                                long spidTx = EjecutarEscalarLong(txConn, "SELECT CAST(@@SPID AS BIGINT);");
                                using (SqlTransaction tx = txConn.BeginTransaction())
                                {
                                    // Cobro en curso: ya insertó el pago con refC, sin COMMIT (no toma el UPDLOCK del socio,
                                    // para que la espera dependa de la lectura bloqueante de dbo.Pagos de la anulación)
                                    using (SqlCommand cmdIns = new SqlCommand(@"
                                        INSERT INTO dbo.Pagos
                                            (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico,
                                             NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico,
                                             MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico)
                                        VALUES
                                            (@P, @M, '2026-08-10T13:20:00', 500.00, @Ref, N'Socio RCSI', N'Plan RCSI', 500.00, 1, N'Meses',
                                             N'Efectivo', @Op, N'recep.sql.comp', N'Recepcion SQL Comprobantes');", txConn, tx))
                                    {
                                        cmdIns.Parameters.AddWithValue("@P", idPlanRcsi);
                                        cmdIns.Parameters.AddWithValue("@M", idSocioRcsi);
                                        cmdIns.Parameters.AddWithValue("@Ref", refC);
                                        cmdIns.Parameters.AddWithValue("@Op", rcsiOperadorId);
                                        cmdIns.ExecuteNonQuery();
                                    }

                                    tareaAnular = Task.Run(() => rcsiClient.AnularReferenciaPendiente(idSocioRcsi, refC, "Cambio a tarjeta"));
                                    EsperarBloqueoConstatado(rcsiAdminConnectionString, spidTx, tareaAnular, "AnularReferenciaPendiente bajo RCSI");
                                    tx.Commit();
                                }
                            }

                            if (!tareaAnular.Wait(10000))
                                throw new Exception("La anulación no terminó tras el COMMIT del cobro concurrente.");

                            ResultadoAnulacionReferencia r = tareaAnular.Result;
                            if (r.Estado != EstadoAnulacionReferencia.YaRegistrado || r.PagoExistente == null || r.PagoExistente.ReferenciaOperacion != refC)
                                throw new Exception("La anulación concurrente no detectó el cobro confirmado (estado " + r.Estado + ").");

                            using (SqlConnection c = new SqlConnection(rcsiAdminConnectionString))
                            {
                                c.Open();
                                long pagos = EjecutarEscalarLong(c, "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE ReferenciaOperacion = @Ref;", new SqlParameter("@Ref", refC));
                                long anuladas = EjecutarEscalarLong(c, "SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas WHERE ReferenciaOperacion = @Ref;", new SqlParameter("@Ref", refC));
                                if (pagos != 1 || anuladas != 0)
                                    throw new Exception("Estado inconsistente tras anulación concurrente: pagos=" + pagos + ", anulaciones=" + anuladas + ".");
                            }
                        }
                    });

                    // SQL 16 (Ronda 2): cobro concurrente con una anulación en curso bajo RCSI
                    Ejecutar(resultados, "SQL Anulación (#35): con RCSI y una anulación en curso, el cobro con esa referencia espera el COMMIT y se rechaza sin insertar pago", () =>
                    {
                        using (SesionOperador.UsarContextoTemporal(opRcsi, relojUtc))
                        {
                            long idPlanRcsi;
                            long idSocioRcsi;
                            using (SqlConnection c = new SqlConnection(rcsiAdminConnectionString))
                            {
                                c.Open();
                                idPlanRcsi = EjecutarEscalarLong(c, "SELECT TOP 1 id FROM dbo.Membresias;");
                                idSocioRcsi = EjecutarEscalarLong(c, "SELECT TOP 1 id FROM dbo.Miembros;");
                            }

                            Miembro_Conexion rcsiClient = new Miembro_Conexion(rcsiRuntimeConnectionString);
                            string refD = CobroReferencia.GenerarNueva();
                            Task<ResultadoRegistroPago> tareaCobro;
                            using (SqlConnection txConn = new SqlConnection(rcsiAdminConnectionString))
                            {
                                txConn.Open();
                                long spidTx = EjecutarEscalarLong(txConn, "SELECT CAST(@@SPID AS BIGINT);");
                                using (SqlTransaction tx = txConn.BeginTransaction())
                                {
                                    using (SqlCommand cmdIns = new SqlCommand(@"
                                        INSERT INTO dbo.ReferenciasCobroAnuladas (ReferenciaOperacion, IdMiembro, Motivo, OperadorId, OperadorUsuario)
                                        VALUES (@Ref, @M, N'Anulación en curso', @Op, N'recep.sql.comp');", txConn, tx))
                                    {
                                        cmdIns.Parameters.AddWithValue("@Ref", refD);
                                        cmdIns.Parameters.AddWithValue("@M", idSocioRcsi);
                                        cmdIns.Parameters.AddWithValue("@Op", rcsiOperadorId);
                                        cmdIns.ExecuteNonQuery();
                                    }

                                    InstantaneaPlanMostrado snap = new InstantaneaPlanMostrado("Plan RCSI", 500.00m, 1, "Meses");
                                    tareaCobro = Task.Run(() => rcsiClient.RegistrarPagoIdempotente(
                                        new SolicitudCobro(idSocioRcsi, idPlanRcsi, refD, new DateTime(2026, 8, 10, 13, 30, 0), 500.00m, "Tarjeta", snap)));
                                    EsperarBloqueoConstatado(rcsiAdminConnectionString, spidTx, tareaCobro, "RegistrarPagoIdempotente bajo RCSI");
                                    tx.Commit();
                                }
                            }

                            Exception errorCobro = null;
                            try
                            {
                                if (!tareaCobro.Wait(10000))
                                    throw new Exception("El cobro no terminó tras el COMMIT de la anulación concurrente.");
                            }
                            catch (AggregateException agg)
                            {
                                errorCobro = agg.GetBaseException();
                            }

                            if (!(errorCobro is ReferenciaCobroAnuladaException))
                                throw new Exception("El cobro concurrente con una anulación en curso no se rechazó con ReferenciaCobroAnuladaException (" +
                                    (errorCobro == null ? "completó: " + tareaCobro.Result.Exitoso : errorCobro.GetType().Name + ": " + errorCobro.Message) + ").");

                            using (SqlConnection c = new SqlConnection(rcsiAdminConnectionString))
                            {
                                c.Open();
                                long pagos = EjecutarEscalarLong(c, "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE ReferenciaOperacion = @Ref;", new SqlParameter("@Ref", refD));
                                if (pagos != 0)
                                    throw new Exception("Se insertó un pago con una referencia anulada de forma concurrente.");
                            }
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

        /// <summary>
        /// Constata en sys.dm_exec_requests que la consulta de la tarea llegó a SQL Server y está esperando un
        /// bloqueo (wait_type LCK_*) retenido por la sesión de la transacción abierta, en lugar de suponerlo
        /// por un temporizador. Falla si la tarea termina antes o si no se observa la espera.
        /// </summary>
        private static void EsperarBloqueoConstatado(string monitorConnectionString, long spidBloqueador, Task tarea, string descripcion)
        {
            DateTime limite = DateTime.UtcNow.AddSeconds(20);
            using (SqlConnection mon = new SqlConnection(monitorConnectionString))
            {
                mon.Open();
                while (DateTime.UtcNow < limite)
                {
                    if (tarea.IsCompleted)
                        throw new Exception(descripcion + " terminó sin esperar el bloqueo de la transacción abierta (estado " + tarea.Status + ").");

                    long esperando = EjecutarEscalarLong(mon,
                        "SELECT COUNT_BIG(*) FROM sys.dm_exec_requests WHERE blocking_session_id = @Spid AND wait_type LIKE N'LCK[_]%';",
                        new SqlParameter("@Spid", (int)spidBloqueador));
                    if (esperando > 0)
                        return;

                    Thread.Sleep(20);
                }
            }

            throw new Exception(descripcion + ": no se observó en sys.dm_exec_requests una espera LCK_* bloqueada por la sesión " + spidBloqueador + ".");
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

    $minMemCases = 9
    if ($null -ne $compiledAssembly) {
        $runnerType = $compiledAssembly.GetType("Gym_System.Tests.ComprobantesSuiteRunner")
        $memResults = @($runnerType.GetMethod("EjecutarPruebasEnMemoria").Invoke($null, $null))
        foreach ($r in $memResults) {
            Assert-Check $r.Nombre ([bool]$r.Exito) $r.Detalle
        }
        Assert-Check "Suite en memoria ejecutó mínimo de $minMemCases casos" ($memResults.Count -ge $minMemCases) `
            "Casos en memoria ejecutados: $($memResults.Count) (mínimo esperado: $minMemCases)"
    } else {
        Assert-Check "Suite en memoria ejecutó mínimo de $minMemCases casos" $false "No se compiló el ensamblado de pruebas en memoria"
    }

    # ---------------------------------------------------------
    # Sección 3: Pruebas SQL Server en vivo (aisladas; sin SKIP con -RequireSql)
    # ---------------------------------------------------------
    Write-Host "`n--- Sección 3: Pruebas SQL Server en Vivo (Migración 005, Permisos, RCSI y Flujo Completo) ---" -ForegroundColor Yellow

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
        $rcsiDbName = "SistemaGimnasio_TestCompRcsi_$suffix"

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

            $rcsiDbBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($masterBuilder.ConnectionString)
            $rcsiDbBuilder["Initial Catalog"] = $rcsiDbName

            $runtimeDbBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
            $runtimeDbBuilder["Data Source"] = $SqlServerInstance
            $runtimeDbBuilder["Initial Catalog"] = $testDbName
            $runtimeDbBuilder["Integrated Security"] = $false
            $runtimeDbBuilder["User ID"] = $runtimeLogin
            $runtimeDbBuilder[$pwdKey] = $claveRuntime
            $runtimeDbBuilder["Connect Timeout"] = 15
            $runtimeDbBuilder["TrustServerCertificate"] = $true

            $rcsiRuntimeDbBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($runtimeDbBuilder.ConnectionString)
            $rcsiRuntimeDbBuilder["Initial Catalog"] = $rcsiDbName

            $createdDbs = New-Object System.Collections.Generic.List[string]
            $loginCreated = $false
            $isIntegratedOnly = $false

            try {
                $masterConn = New-Object System.Data.SqlClient.SqlConnection($masterBuilder.ConnectionString)
                $masterConn.Open()
                try {
                    $isIntegratedOnly = ([int](Invoke-SqlScalar -Connection $masterConn -Sql "SELECT CAST(SERVERPROPERTY('IsIntegratedSecurityOnly') AS INT);") -eq 1)

                    foreach ($db in @($testDbName, $cleanDbName, $rollbackDbName, $rcsiDbName)) {
                        [void](Invoke-SqlScalar -Connection $masterConn -Sql "CREATE DATABASE [$db];")
                        $createdDbs.Add($db)
                    }

                    # Activar READ_COMMITTED_SNAPSHOT en la base dedicada de prueba RCSI (#35)
                    [void](Invoke-SqlScalar -Connection $masterConn -Sql "ALTER DATABASE [$rcsiDbName] SET READ_COMMITTED_SNAPSHOT ON WITH ROLLBACK IMMEDIATE;")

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
    AND EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'UX_Pagos_FolioComprobante' AND object_id = OBJECT_ID(N'dbo.Pagos') AND is_unique = 1 AND has_filter = 1)
    AND EXISTS (SELECT 1 FROM sys.foreign_keys WHERE name = N'FK_Pago_Operador' AND parent_object_id = OBJECT_ID(N'dbo.Pagos'))
    AND EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_Pagos_MedioPago_NoVacio' AND parent_object_id = OBJECT_ID(N'dbo.Pagos'))
    AND EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_Pagos_Comprobante_Obligatorio' AND parent_object_id = OBJECT_ID(N'dbo.Pagos'))
    AND EXISTS (SELECT 1 FROM sys.key_constraints WHERE name = N'UX_ReferenciasCobroAnuladas_Referencia' AND parent_object_id = OBJECT_ID(N'dbo.ReferenciasCobroAnuladas') AND type = 'UQ')
    AND EXISTS (SELECT 1 FROM sys.foreign_keys WHERE name = N'FK_ReferenciaAnulada_Operador' AND parent_object_id = OBJECT_ID(N'dbo.ReferenciasCobroAnuladas'))
THEN 1 ELSE 0 END;
"@) -eq 1)
                    Assert-Check "SQL: Instalación limpia de database/SistemaGimnasio.sql incluye esquema 005" $cleanOk `
                        "dbo.Pagos con MedioPago, OperadorId, FolioComprobante persistido, UX_Pagos_FolioComprobante filtrado y CK_Pagos_Comprobante_Obligatorio; dbo.ReferenciasCobroAnuladas con referencia única"
                } finally {
                    $cleanConn.Close()
                    $cleanConn.Dispose()
                }

                # 3b. Rollback atómico de migración 005 ante falla intermedia (verifica error 547 en FK_Pago_Operador y reversión de columnas creadas en paso 1)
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

                    $rbAntesSinCols = ([int](Invoke-SqlScalar -Connection $rbConn -Sql "SELECT CASE WHEN COL_LENGTH(N'dbo.Pagos', N'MedioPago') IS NULL AND COL_LENGTH(N'dbo.Pagos', N'OperadorUsuario') IS NULL AND COL_LENGTH(N'dbo.Pagos', N'FolioComprobante') IS NULL THEN 1 ELSE 0 END;") -eq 1)

                    # Testigo de cambios: un trigger DDL (creado fuera de la transacción de 005) emite un PRINT por
                    # cada ALTER TABLE completado. Los mensajes viajan al cliente aunque la transacción se revierta,
                    # así que prueban que el paso 1 sí modificó dbo.Pagos antes de la falla y del rollback.
                    [void](Invoke-SqlScalar -Connection $rbConn -Sql "CREATE TRIGGER trg_rb005_testigo_ddl ON DATABASE FOR ALTER_TABLE AS BEGIN SET NOCOUNT ON; PRINT N'RB005_ALTER_TABLE_OK'; END;")
                    $rbMensajes = New-Object 'System.Collections.Generic.List[string]'
                    $rbHandler = [System.Data.SqlClient.SqlInfoMessageEventHandler]{
                        param($src, $evt)
                        foreach ($m in $evt.Errors) { [void]$rbMensajes.Add([string]$m.Message) }
                    }.GetNewClosure()
                    $rbConn.add_InfoMessage($rbHandler)

                    $rbSqlError = $null
                    try {
                        Invoke-SqlBatches -Connection $rbConn -SqlScript $mig005Text
                    } catch {
                        $e = $_.Exception
                        while ($null -ne $e -and -not ($e -is [System.Data.SqlClient.SqlException])) { $e = $e.InnerException }
                        $rbSqlError = $e
                    } finally {
                        $rbConn.remove_InfoMessage($rbHandler)
                    }

                    $rbFkFailure = ($null -ne $rbSqlError) -and
                        (@($rbSqlError.Errors | Where-Object { $_.Number -eq 547 -and $_.Message -match 'FK_Pago_Operador' }).Count -ge 1)

                    # SqlClient entrega los PRINT previos al error dentro de SqlException.Errors (clase <= 10) en lugar de InfoMessage
                    if ($null -ne $rbSqlError) {
                        foreach ($m in $rbSqlError.Errors) { if ($m.Class -le 10) { [void]$rbMensajes.Add([string]$m.Message) } }
                    }
                    # Paso 1 sobre esta fixture (OperadorId ya existe): MedioPago, OperadorUsuario, OperadorNombreHistorico,
                    # VigenciaInicioHistorico, VigenciaFinHistorico y FolioComprobante => 6 ALTER TABLE completados.
                    $rbAlteraciones = @($rbMensajes | Where-Object { $_ -eq 'RB005_ALTER_TABLE_OK' }).Count
                    $rbHuboCambios = ($rbAlteraciones -ge 6)
                    [void](Invoke-SqlScalar -Connection $rbConn -Sql "IF EXISTS (SELECT 1 FROM sys.triggers WHERE name = N'trg_rb005_testigo_ddl' AND parent_class = 0) DROP TRIGGER trg_rb005_testigo_ddl ON DATABASE;")

                    $rbClean = ([int](Invoke-SqlScalar -Connection $rbConn -Sql @"
SELECT CASE WHEN COL_LENGTH(N'dbo.Pagos', N'MedioPago') IS NULL
    AND COL_LENGTH(N'dbo.Pagos', N'OperadorUsuario') IS NULL
    AND COL_LENGTH(N'dbo.Pagos', N'OperadorNombreHistorico') IS NULL
    AND COL_LENGTH(N'dbo.Pagos', N'VigenciaInicioHistorico') IS NULL
    AND COL_LENGTH(N'dbo.Pagos', N'VigenciaFinHistorico') IS NULL
    AND COL_LENGTH(N'dbo.Pagos', N'FolioComprobante') IS NULL
    AND NOT EXISTS (SELECT 1 FROM sys.foreign_keys WHERE name = N'FK_Pago_Operador' AND parent_object_id = OBJECT_ID(N'dbo.Pagos'))
    AND NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'UX_Pagos_FolioComprobante' AND object_id = OBJECT_ID(N'dbo.Pagos'))
    AND NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_Pagos_Comprobante_Obligatorio' AND parent_object_id = OBJECT_ID(N'dbo.Pagos'))
    AND OBJECT_ID(N'dbo.ReferenciasCobroAnuladas', N'U') IS NULL
    AND @@TRANCOUNT = 0
THEN 1 ELSE 0 END;
"@) -eq 1)
                    $rbDetalle = if ($null -eq $rbSqlError) { "sin SqlException" } else { "SqlException $($rbSqlError.Number): $($rbSqlError.Message)" }
                    Assert-Check "SQL: Rollback atómico de migración 005 falla en FK_Pago_Operador (547) tras paso 1 y revierte todas las columnas" ($rbAntesSinCols -and $rbFkFailure -and $rbHuboCambios -and $rbClean) `
                        "Fallo verificado: $rbDetalle; ALTER TABLE completados antes de la falla: $rbAlteraciones (mínimo 6); revertidas: $rbClean"
                } finally {
                    $rbConn.Close()
                    $rbConn.Dispose()
                }

                # 3c. Preparar base RCSI dedicada (esquema limpio + datos + privilegios mínimos)
                $rcsiConn = New-Object System.Data.SqlClient.SqlConnection($rcsiDbBuilder.ConnectionString)
                $rcsiConn.Open()
                $rcsiOpId = 0L
                try {
                    $schemaRcsi = [System.Text.RegularExpressions.Regex]::Replace($schemaText, '(?im)^\s*USE\s+master\s*;.*$', '')
                    $schemaRcsi = [System.Text.RegularExpressions.Regex]::Replace($schemaRcsi, '(?is)IF\s+DB_ID\s*\(\s*''SistemaGimnasio''\s*\)\s*IS\s*NULL\s*BEGIN\s*CREATE\s+DATABASE\s+SistemaGimnasio;\s*END', '')
                    $schemaRcsi = [System.Text.RegularExpressions.Regex]::Replace($schemaRcsi, '(?im)^\s*USE\s+SistemaGimnasio\s*;', "USE [$rcsiDbName];")
                    Invoke-SqlBatches -Connection $rcsiConn -SqlScript $schemaRcsi

                    # IDs de operador disjuntos entre bases: el validador del harness resuelve el rol por id, y un
                    # IDENTITY recién creado en ambas bases daría id=1 a admin (BD principal) y a recepción (BD RCSI).
                    [void](Invoke-SqlScalar -Connection $rcsiConn -Sql "DBCC CHECKIDENT (N'dbo.Operadores', RESEED, 900000) WITH NO_INFOMSGS;")
                    $rcsiOpId = [long](Invoke-SqlScalar -Connection $rcsiConn -Sql "INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) OUTPUT INSERTED.id VALUES (N'recep.sql.comp', N'Recepcion SQL Comprobantes', N'recepcion', N'HASH_RCSI', N'SAL_RCSI');")
                    [void](Invoke-SqlScalar -Connection $rcsiConn -Sql @"
INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES (N'Plan RCSI', 1, 500.00, N'Meses');
INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro) VALUES (N'Socio RCSI', N'Sin Membresía', '2026-01-01');
"@)
                    $lpRcsi = $leastPrivText.Replace('$(AppSqlUser)', $runtimeLogin)
                    Invoke-SqlBatches -Connection $rcsiConn -SqlScript $lpRcsi
                } finally {
                    $rcsiConn.Close()
                    $rcsiConn.Dispose()
                }

                # 3d. Base legada -> migraciones 001 + 002 + 003 + 004 + 005 (dos veces: idempotencia) + privilegios + suite C#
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
    AND (SELECT COUNT(*) FROM dbo.Pagos WHERE MedioPago IS NULL AND FolioComprobante IS NULL) = 2
    AND EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'UX_Pagos_FolioComprobante' AND object_id = OBJECT_ID(N'dbo.Pagos') AND is_unique = 1 AND has_filter = 1)
    AND EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_Pagos_Comprobante_Obligatorio' AND parent_object_id = OBJECT_ID(N'dbo.Pagos'))
    AND OBJECT_ID(N'dbo.ReferenciasCobroAnuladas', N'U') IS NOT NULL
    AND (SELECT COUNT(*) FROM sys.tables WHERE name = N'ReferenciasCobroAnuladas') = 1
THEN 1 ELSE 0 END;
"@) -eq 1)
                    Assert-Check "SQL: Migración 005 (2 ejecuciones sobre 001–004) idempotente, conserva 2 pagos legados sin folio y activa CK_Pagos_Comprobante_Obligatorio" $migOk `
                        "2 pagos legados intactos (980.00) con FolioComprobante=NULL; restricción obligatoria activa para pagos nuevos"

                    $adminOpId = [long](Invoke-SqlScalar -Connection $adminConn -Sql "INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) OUTPUT INSERTED.id VALUES (N'admin.sql.comp', N'Admin SQL Comprobantes', N'admin', N'HASH_COMP_ADM', N'SAL_COMP_ADM');")
                    $recepOpId = [long](Invoke-SqlScalar -Connection $adminConn -Sql "INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) OUTPUT INSERTED.id VALUES (N'recep.sql.comp', N'Recepcion SQL Comprobantes', N'recepcion', N'HASH_COMP_REC', N'SAL_COMP_REC');")

                    $lpRendered = $leastPrivText.Replace('$(AppSqlUser)', $runtimeLogin)
                    Invoke-SqlBatches -Connection $adminConn -SqlScript $lpRendered

                    # Verificar con el login/rol restringido rl_GymAppRuntime:
                    # 1-2. DENY UPDATE/DELETE en dbo.Pagos (Error 229)
                    # 3. INSERT nuevo SIN MedioPago ni OperadorId -> Error 547 (CK_Pagos_Comprobante_Obligatorio)
                    # 4. INSERT nuevo con MedioPago vacío -> Error 547
                    # 5. INSERT nuevo con MedioPago pero OperadorId=NULL -> Error 547 (CK_Pagos_Comprobante_Obligatorio)
                    # 6. INSERT nuevo con OperadorId pero MedioPago=NULL -> Error 547
                    # 7. INSERT nuevo válido con MedioPago + OperadorId + OperadorUsuario -> OK con Folio COMP-xxxxxx
                    # El rol de la app no puede leer dbo.Operadores (#39): el Id del operador se resuelve con la conexión de administración.
                    $idOpComp = [long](Invoke-SqlScalar -Connection $adminConn -Sql "SELECT TOP 1 id FROM dbo.Operadores WHERE usuario = N'recep.sql.comp';")
                    $permSql = @"
SET NOCOUNT ON;
DECLARE @Ok INT = 0;
DECLARE @IdPlan BIGINT = (SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Comp');
DECLARE @IdSocio BIGINT = (SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = N'Socio Nuevo Comp');
DECLARE @IdOp BIGINT = $idOpComp;

BEGIN TRY UPDATE dbo.Pagos SET MedioPago = N'Efectivo'; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Ok += 1; END CATCH;
BEGIN TRY DELETE FROM dbo.Pagos; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Ok += 1; END CATCH;
BEGIN TRY
    INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico, NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico)
    VALUES (@IdPlan, @IdSocio, '2026-08-01', 500.00, N'ref-check-sin-nada', N'Socio Nuevo Comp', N'Plan Mensual Comp', 500.00, 1, N'Meses');
END TRY BEGIN CATCH IF ERROR_NUMBER() = 547 SET @Ok += 1; END CATCH;
BEGIN TRY
    INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico, NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico, MedioPago, OperadorId, OperadorUsuario)
    VALUES (@IdPlan, @IdSocio, '2026-08-01', 500.00, N'ref-check-vacio', N'Socio Nuevo Comp', N'Plan Mensual Comp', 500.00, 1, N'Meses', N'   ', @IdOp, N'recep.sql.comp');
END TRY BEGIN CATCH IF ERROR_NUMBER() = 547 SET @Ok += 1; END CATCH;
BEGIN TRY
    INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico, NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico, MedioPago, OperadorId, OperadorUsuario)
    VALUES (@IdPlan, @IdSocio, '2026-08-01', 500.00, N'ref-check-sin-op', N'Socio Nuevo Comp', N'Plan Mensual Comp', 500.00, 1, N'Meses', N'Efectivo', NULL, NULL);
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
                            $permCheckOk = ([int](Invoke-SqlScalar -Connection $rtConn -Sql $permSql) -eq 7)
                        } finally {
                            $rtConn.Close()
                            $rtConn.Dispose()
                        }
                    } else {
                        $permCheckOk = ([int](Invoke-SqlScalar -Connection $adminConn -Sql "EXECUTE AS USER = N'$runtimeLogin';`n$permSql`nREVERT;") -eq 7)
                    }

                    [void](Invoke-SqlScalar -Connection $adminConn -Sql "DELETE FROM dbo.Pagos WHERE ReferenciaOperacion = N'ref-rt-comp-001';")

                    # Anulación con el rol restringido: las mismas lecturas bloqueantes e INSERT que AnularReferenciaPendiente,
                    # y DENY UPDATE/DELETE sobre dbo.ReferenciasCobroAnuladas (229)
                    $anulPermSql = @"
SET NOCOUNT ON;
DECLARE @Ok INT = 0;
DECLARE @IdSocio BIGINT = (SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = N'Socio Nuevo Comp');
DECLARE @IdOp BIGINT = $idOpComp;
BEGIN TRY
    BEGIN TRANSACTION;
    SELECT @IdSocio = id FROM dbo.Miembros WITH (UPDLOCK, ROWLOCK) WHERE id = @IdSocio;
    IF NOT EXISTS (SELECT 1 FROM dbo.Pagos WITH (UPDLOCK, HOLDLOCK) WHERE ReferenciaOperacion = N'ref-anul-perm-001')
        AND NOT EXISTS (SELECT 1 FROM dbo.ReferenciasCobroAnuladas WITH (UPDLOCK, HOLDLOCK) WHERE ReferenciaOperacion = N'ref-anul-perm-001')
    BEGIN
        INSERT INTO dbo.ReferenciasCobroAnuladas (ReferenciaOperacion, IdMiembro, Motivo, OperadorId, OperadorUsuario)
        VALUES (N'ref-anul-perm-001', @IdSocio, N'Prueba de permisos', @IdOp, N'recep.sql.comp');
        SET @Ok += 1;
    END;
    COMMIT TRANSACTION;
END TRY BEGIN CATCH IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION; END CATCH;
BEGIN TRY UPDATE dbo.ReferenciasCobroAnuladas SET Motivo = N'alterado'; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Ok += 1; END CATCH;
BEGIN TRY DELETE FROM dbo.ReferenciasCobroAnuladas; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Ok += 1; END CATCH;
SELECT @Ok;
"@
                    $anulPermOk = $false
                    if (-not $isIntegratedOnly) {
                        $rtConn2 = New-Object System.Data.SqlClient.SqlConnection($runtimeDbBuilder.ConnectionString)
                        $rtConn2.Open()
                        try {
                            $anulPermOk = ([int](Invoke-SqlScalar -Connection $rtConn2 -Sql $anulPermSql) -eq 3)
                        } finally {
                            $rtConn2.Close()
                            $rtConn2.Dispose()
                        }
                    } else {
                        $anulPermOk = ([int](Invoke-SqlScalar -Connection $adminConn -Sql "EXECUTE AS USER = N'$runtimeLogin';`n$anulPermSql`nREVERT;") -eq 3)
                    }
                    $anulPersistida = ([long](Invoke-SqlScalar -Connection $adminConn -Sql "SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas WHERE ReferenciaOperacion = N'ref-anul-perm-001' AND Motivo = N'Prueba de permisos';") -eq 1)
                    [void](Invoke-SqlScalar -Connection $adminConn -Sql "DELETE FROM dbo.ReferenciasCobroAnuladas WHERE ReferenciaOperacion = N'ref-anul-perm-001';")

                    $modoAuth = if ($isIntegratedOnly) { "EXECUTE AS USER [$runtimeLogin] (LocalDB/Windows Auth)" } else { "login SQL dedicado [$runtimeLogin]" }
                    Assert-Check "SQL: rl_GymAppRuntime aplica DENY UPDATE/DELETE (229), exige MedioPago+OperadorId en nuevos pagos (547) y emite folio" $permCheckOk `
                        "Verificado con ${modoAuth}: 7/7 guardrails de permisos y CK_Pagos_Comprobante_Obligatorio cumplidos"
                    Assert-Check "SQL: rl_GymAppRuntime puede anular referencias (lecturas UPDLOCK/HOLDLOCK + INSERT) y no puede modificarlas ni borrarlas (229)" ($anulPermOk -and $anulPersistida) `
                        "Verificado con ${modoAuth}: anulación insertada=$anulPersistida, 3/3 esperado=$anulPermOk"
                } finally {
                    $adminConn.Close()
                    $adminConn.Dispose()
                }

                $effectiveRuntimeCs = if ($isIntegratedOnly) { $adminDbBuilder.ConnectionString } else { $runtimeDbBuilder.ConnectionString }
                $effectiveRcsiRuntimeCs = if ($isIntegratedOnly) { $rcsiDbBuilder.ConnectionString } else { $rcsiRuntimeDbBuilder.ConnectionString }
                $minSqlCases = 16
                if ($null -ne $compiledAssembly) {
                    $runnerType = $compiledAssembly.GetType("Gym_System.Tests.ComprobantesSuiteRunner")
                    $sqlResults = @($runnerType.GetMethod("EjecutarPruebasSqlEnVivo").Invoke($null, @(
                        $adminDbBuilder.ConnectionString,
                        $effectiveRuntimeCs,
                        $rcsiDbBuilder.ConnectionString,
                        $effectiveRcsiRuntimeCs,
                        [long]$adminOpId,
                        [long]$recepOpId,
                        [long]$rcsiOpId
                    )))
                    foreach ($r in $sqlResults) {
                        Assert-Check $r.Nombre ([bool]$r.Exito) $r.Detalle
                    }
                    Assert-Check "SQL: Suite C# en vivo ejecutó mínimo de $minSqlCases casos reales" ($sqlResults.Count -ge $minSqlCases) `
                        "Casos SQL en vivo ejecutados: $($sqlResults.Count) (mínimo esperado: $minSqlCases)"
                } else {
                    Assert-Check "SQL: Suite C# en vivo ejecutó mínimo de $minSqlCases casos reales" $false "No se pudo compilar el ensamblado C# para ejecutar pruebas SQL en vivo"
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
$minTotalChecks = if ($RequireSql) { 72 } else { 48 }
if ($script:totalChecks -lt $minTotalChecks) {
    Write-Host " Validación Issue #13: FALLO (se esperaban al menos $minTotalChecks comprobaciones, ejecutadas: $($script:totalChecks))" -ForegroundColor Red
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
