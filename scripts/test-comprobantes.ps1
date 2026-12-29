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

# Sesión de operador emitida como DBA (equivale a dbo.usp_SesionOperador_Abrir sin pasar por la contraseña). Devuelve el token.
function New-SesionOperadorPrueba {
    param(
        [System.Data.SqlClient.SqlConnection]$Connection,
        [long]$OperadorId,
        [ValidateSet("Vigente", "Caducada", "Cerrada")][string]$Estado = "Vigente"
    )
    $token = New-Object byte[] 32
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($token) } finally { $rng.Dispose() }
    $expira = if ($Estado -eq "Caducada") { "DATEADD(MINUTE, -5, SYSUTCDATETIME())" } else { "DATEADD(HOUR, 6, SYSUTCDATETIME())" }
    $cerrada = if ($Estado -eq "Cerrada") { "SYSUTCDATETIME()" } else { "NULL" }
    [void](Invoke-SqlScalar -Connection $Connection -Sql @"
INSERT INTO dbo.SesionesOperador (OperadorId, TokenHash, EmitidaUtc, UltimaActividadUtc, ExpiraUtc, ExpiracionAbsolutaUtc, CerradaUtc)
VALUES ($OperadorId, HASHBYTES('SHA2_256', $(ConvertTo-SqlHex $token)), DATEADD(MINUTE, -30, SYSUTCDATETIME()), DATEADD(MINUTE, -30, SYSUTCDATETIME()), $expira, DATEADD(HOUR, 6, SYSUTCDATETIME()), $cerrada);
"@)
    return ,$token
}

# Huella de esquema: la consulta indicada más el SHA-256 de cada módulo. En los módulos solo se iguala lo que no forma parte del
# objeto (comentarios del script antes de CREATE, CRLF/LF y espacios al final de línea o del texto); el resto del cuerpo cuenta.
function Get-HuellaEsquema([System.Data.SqlClient.SqlConnection]$Connection, [string]$Sql) {
    $lineas = @(([string](Invoke-SqlScalar -Connection $Connection -Sql $Sql)).Split('~') | Where-Object { $_ })
    $modulos = New-Object System.Collections.Generic.List[object]
    $cmd = $Connection.CreateCommand()
    # OBJECT_NAME no resuelve los triggers de base (parent_class = 0).
    $cmd.CommandText = "SELECT ISNULL(OBJECT_NAME(m.object_id), t.name + CASE WHEN t.is_disabled = 1 THEN N' (deshabilitado)' ELSE N'' END), m.definition FROM sys.sql_modules m LEFT JOIN sys.triggers t ON t.object_id = m.object_id;"
    $lector = $cmd.ExecuteReader()
    try { while ($lector.Read()) { $modulos.Add(@($lector.GetString(0), $lector.GetString(1))) } } finally { $lector.Close() }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        foreach ($m in $modulos) {
            $texto = $m[1].Substring([Math]::Max(0, $m[1].IndexOf("CREATE ", [System.StringComparison]::Ordinal))).Replace("`r`n", "`n")
            $texto = [regex]::Replace($texto, '[ \t]+(?=\n|$)', '').TrimEnd()
            $lineas += "MOD $($m[0]) " + [System.BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($texto))).Replace("-", "")
        }
    } finally { $sha.Dispose() }
    return $lineas
}

function ConvertTo-SqlHex([byte[]]$Bytes) {
    return "0x" + [System.BitConverter]::ToString($Bytes).Replace("-", "")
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
    $mig006Path = Join-Path $RepoRoot "database\migrations\006_asistencia_endurecida.sql"
    $mig007Path = Join-Path $RepoRoot "database\migrations\007_anulacion_titularidad.sql"
    $mig008Path = Join-Path $RepoRoot "database\migrations\008_sesiones_autorizacion_transaccional.sql"
    $mig007HistPath = Join-Path $RepoRoot "scripts\fixtures\007_anulacion_titularidad_historica.sql"
    $mig010Path = Join-Path $RepoRoot "database\migrations\010_referencias_cobro_con_sesion.sql"
    $mig012Path = Join-Path $RepoRoot "database\migrations\012_importes_no_negativos.sql"
    $mig014Path = Join-Path $RepoRoot "database\migrations\014_periodos_por_pago.sql"
    $leastPrivPath = Join-Path $RepoRoot "scripts\Configure-SqlLeastPrivilege.sql"
    $miembrosConnPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Miembros_Conexion.cs"
    $pagoButXamlPath = Join-Path $RepoRoot "Sistema_Gimnasio\PagoButWindow.xaml"
    $pagoButCsPath = Join-Path $RepoRoot "Sistema_Gimnasio\PagoButWindow.xaml.cs"
    $pagoTactilCsPath = Join-Path $RepoRoot "Sistema_Gimnasio\PagoButWindow.Tactil.cs"
    $vigenciaVistaCsPath = Join-Path $RepoRoot "Sistema_Gimnasio\VigenciaVista.cs"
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
        @{ Label = "database/migrations/007_anulacion_titularidad.sql"; Path = $mig007Path },
        @{ Label = "database/migrations/010_referencias_cobro_con_sesion.sql"; Path = $mig010Path },
        @{ Label = "database/migrations/012_importes_no_negativos.sql"; Path = $mig012Path },
        @{ Label = "database/migrations/014_periodos_por_pago.sql"; Path = $mig014Path },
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
    $mig006Text = Get-Content -LiteralPath $mig006Path -Raw -Encoding UTF8
    $mig007Text = Get-Content -LiteralPath $mig007Path -Raw -Encoding UTF8
    $mig008Text = Get-Content -LiteralPath $mig008Path -Raw -Encoding UTF8
    $mig007HistText = Get-Content -LiteralPath $mig007HistPath -Raw -Encoding UTF8
    $mig010Text = Get-Content -LiteralPath $mig010Path -Raw -Encoding UTF8
    $mig012Text = Get-Content -LiteralPath $mig012Path -Raw -Encoding UTF8
    $mig014Text = Get-Content -LiteralPath $mig014Path -Raw -Encoding UTF8
    $leastPrivText = Get-Content -LiteralPath $leastPrivPath -Raw -Encoding UTF8
    $miembrosConnText = Get-Content -LiteralPath $miembrosConnPath -Raw -Encoding UTF8
    $autorizacionText = Get-Content -LiteralPath (Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Seguridad\Autorizacion.cs") -Raw -Encoding UTF8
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
        ($mig005Text -match 'DENY\s+INSERT,\s*UPDATE,\s*DELETE\s+ON\s+dbo\.ReferenciasCobroAnuladas') -and
        ($schemaText -match 'CREATE\s+TABLE\s+dbo\.ReferenciasCobroAnuladas') -and
        ($schemaText -match 'UX_ReferenciasCobroAnuladas_Referencia') -and
        ($leastPrivText -match 'DENY\s+INSERT,\s*UPDATE,\s*DELETE\s+ON\s+dbo\.ReferenciasCobroAnuladas\s+TO\s+\[rl_GymAppRuntime\]')
    ) "Anulación definitiva de referencias en 005, instalación limpia y privilegios mínimos sin degradar 007"

    Assert-Check "Migración 007 crea dbo.ReferenciasCobroEmitidas y DENY INSERT directo en ambas tablas; la 010 crea los procedimientos validados (#43 r2, #69)" (
        ($mig007Text -match 'SET\s+ANSI_NULLS\s+ON') -and
        ($mig007Text -match 'SET\s+QUOTED_IDENTIFIER\s+ON') -and
        ($mig007Text -match 'SET\s+XACT_ABORT\s+ON') -and
        ($mig007Text -match 'BEGIN\s+TRANSACTION') -and
        ($mig007Text -match 'ROLLBACK\s+TRANSACTION') -and
        ($mig007Text -match "IF\s+OBJECT_ID\s*\(\s*N'dbo\.ReferenciasCobroEmitidas'\s*,\s*N'U'\s*\)\s+IS\s+NULL") -and
        ($mig007Text -match 'UX_ReferenciasCobroEmitidas_Referencia\s+UNIQUE\s*\(\s*ReferenciaOperacion\s*\)') -and
        ($mig007Text -match 'CK_ReferenciasCobroEmitidas_IdMiembro') -and
        ($mig007Text -match 'FK_ReferenciaEmitida_Operador') -and
        ($mig010Text -match 'CREATE\s+OR\s+ALTER\s+PROCEDURE\s+dbo\.usp_ReferenciaCobro_Emitir[\s\S]*?WITH\s+EXECUTE\s+AS\s+OWNER') -and
        ($mig010Text -match 'CREATE\s+OR\s+ALTER\s+PROCEDURE\s+dbo\.usp_ReferenciaCobro_Anular[\s\S]*?WITH\s+EXECUTE\s+AS\s+OWNER') -and
        ($mig007Text -match 'DENY\s+INSERT,\s*UPDATE,\s*DELETE\s+ON\s+dbo\.ReferenciasCobroEmitidas\s+TO\s+\[rl_GymAppRuntime\]') -and
        ($mig007Text -match 'DENY\s+INSERT,\s*UPDATE,\s*DELETE\s+ON\s+dbo\.ReferenciasCobroAnuladas\s+TO\s+\[rl_GymAppRuntime\]') -and
        ($mig010Text -match 'GRANT\s+EXECUTE\s+ON\s+dbo\.usp_ReferenciaCobro_Emitir\s+TO\s+\[rl_GymAppRuntime\]') -and
        ($mig010Text -match 'GRANT\s+EXECUTE\s+ON\s+dbo\.usp_ReferenciaCobro_Anular\s+TO\s+\[rl_GymAppRuntime\]') -and
        ($schemaText -match 'CREATE\s+TABLE\s+dbo\.ReferenciasCobroEmitidas') -and
        ($schemaText -match 'UX_ReferenciasCobroEmitidas_Referencia') -and
        ($schemaText -match 'CREATE\s+OR\s+ALTER\s+PROCEDURE\s+dbo\.usp_ReferenciaCobro_Emitir') -and
        ($schemaText -match 'CREATE\s+OR\s+ALTER\s+PROCEDURE\s+dbo\.usp_ReferenciaCobro_Anular') -and
        ($leastPrivText -match 'DENY\s+INSERT,\s*UPDATE,\s*DELETE\s+ON\s+dbo\.ReferenciasCobroEmitidas\s+TO\s+\[rl_GymAppRuntime\]') -and
        ($leastPrivText -match 'GRANT\s+EXECUTE\s+ON\s+dbo\.usp_ReferenciaCobro_Emitir\s+TO\s+\[rl_GymAppRuntime\]') -and
        ($leastPrivText -match 'GRANT\s+EXECUTE\s+ON\s+dbo\.usp_ReferenciaCobro_Anular\s+TO\s+\[rl_GymAppRuntime\]')
    ) "Titularidad y altas por procedimiento validado en 007/010, SistemaGimnasio.sql y Configure-SqlLeastPrivilege.sql"

    $idxAnulPagoCheck = $miembrosConnText.IndexOf('SELECT CASE WHEN EXISTS (SELECT 1 FROM dbo.Pagos WITH (UPDLOCK, HOLDLOCK) WHERE ReferenciaOperacion = @Ref) THEN 1 ELSE 0 END;')
    $idxAnulSin007Check = $miembrosConnText.IndexOf('"007_anulacion_titularidad.sql",')
    Assert-Check "Migración 007 refuerza titularidad en servidor, excluye referencias ya pagadas del backfill y Anular consulta Pagos antes de exigir 007 (#43 r2)" (
        ($mig007Text -match 'UX_ReferenciasCobroEmitidas_ReferenciaMiembro\s+UNIQUE\s*\(\s*ReferenciaOperacion\s*,\s*IdMiembro\s*\)') -and
        ($mig007Text -match 'FK_ReferenciaAnulada_Emision\s+FOREIGN\s+KEY\s*\(\s*ReferenciaOperacion\s*,\s*IdMiembro\s*\)\s*REFERENCES\s+dbo\.ReferenciasCobroEmitidas\s*\(\s*ReferenciaOperacion\s*,\s*IdMiembro\s*\)') -and
        ($mig007Text -match 'CK_ReferenciasCobroAnuladas_IdMiembroAlta\s+CHECK\s*\(\s*IdMiembro\s+IS\s+NOT\s+NULL') -and
        ($mig007Text -match 'INSERT\s+INTO\s+dbo\.ReferenciasCobroEmitidas[\s\S]{0,200}FROM\s+dbo\.ReferenciasCobroAnuladas[\s\S]{0,400}NOT\s+EXISTS\s*\(\s*SELECT\s+1\s+FROM\s+dbo\.Pagos') -and
        ($mig007Text -match 'is_disabled\s*=\s*1') -and
        ($schemaText -match 'UX_ReferenciasCobroEmitidas_ReferenciaMiembro\s+UNIQUE\s*\(\s*ReferenciaOperacion\s*,\s*IdMiembro\s*\)') -and
        ($schemaText -match 'FK_ReferenciaAnulada_Emision\s+FOREIGN\s+KEY\s*\(\s*ReferenciaOperacion\s*,\s*IdMiembro\s*\)') -and
        ($schemaText -match 'CK_ReferenciasCobroAnuladas_IdMiembroAlta') -and
        ($autorizacionText -match 'class\s+EsquemaIncompletoException') -and
        ($miembrosConnText -match 'dbo\.usp_ReferenciaCobro_Emitir') -and
        ($miembrosConnText -match 'dbo\.usp_ReferenciaCobro_Anular') -and
        ($idxAnulPagoCheck -ge 0) -and ($idxAnulSin007Check -gt $idxAnulPagoCheck)
    ) "007 omite referencias pagadas en el backfill; AnularReferenciaPendiente devuelve primero el comprobante si el pago existe y usa procedimientos validados"

    # #35: la comparación de referencias vive en una sola función SQL, idéntica en la 007 y en la instalación limpia.
    $patronFnCanonica = '(?s)CREATE OR ALTER FUNCTION dbo\.fn_ReferenciaCobro_Canonica.*?\nEND'
    $fnMig007 = [regex]::Match($mig007Text, $patronFnCanonica).Value.Replace("''", "'")
    $fnSchema = [regex]::Match($schemaText, $patronFnCanonica).Value
    Assert-Check "fn_ReferenciaCobro_Canonica es idéntica en 007 y SistemaGimnasio.sql y la usan Emitir y Anular (#35)" (
        ($fnSchema.Length -gt 0) -and ($fnMig007 -ceq $fnSchema) -and
        (-not ($mig007Text -match 'TRANSLATE\s*\(')) -and
        ([regex]::Matches($mig010Text, 'dbo\.fn_ReferenciaCobro_Canonica\(@PagoRef\)').Count -eq 2) -and
        ([regex]::Matches($schemaText, 'dbo\.fn_ReferenciaCobro_Canonica\(@PagoRef\)').Count -eq 2)
    ) "Una sola regla de comparación entre Pagos.ReferenciaOperacion y el detalle de auditoría"

    # #69: una sola definición de cada procedimiento, sin operador declarado, en la 010 y en la instalación limpia; la 007 no los crea.
    $extraerProc = {
        param($Texto, $Nombre)
        [regex]::Match($Texto, "(?s)CREATE OR ALTER PROCEDURE dbo\.$Nombre\b.*?\nEND(?=';|\r?\nGO)").Value
    }
    $procsIguales = $true
    foreach ($nombreProc in @('usp_ReferenciaCobro_Emitir', 'usp_ReferenciaCobro_Anular')) {
        $procMig = (& $extraerProc $mig010Text $nombreProc).Replace("''", "'")
        $procSchema = & $extraerProc $schemaText $nombreProc
        $procsIguales = $procsIguales -and ($procSchema.Length -gt 0) -and ($procMig -ceq $procSchema) -and
            ($procSchema -match '@TokenSesion VARBINARY\(32\),') -and
            (-not ($procSchema -match '(?m)^    @Operador(Id|Usuario)\b[^=]*,\s*$')) -and
            ($procSchema.IndexOf('usp_SesionOperador_ValidarEnTransaccion') -gt 0) -and
            ($procSchema.IndexOf('usp_SesionOperador_ValidarEnTransaccion') -lt $procSchema.IndexOf('FROM dbo.Miembros'))
    }
    $valMig010 = (& $extraerProc $mig010Text 'usp_SesionOperador_ValidarEnTransaccion').Replace("''", "'")
    Assert-Check "Emitir y Anular exigen el token de la sesión y son idénticos en 010 y SistemaGimnasio.sql; la 007 no los crea ni concede EXECUTE (#69)" (
        $procsIguales -and
        ($valMig010.Length -gt 0) -and ($valMig010 -ceq (& $extraerProc $schemaText 'usp_SesionOperador_ValidarEnTransaccion')) -and
        (-not ($mig007Text -match 'PROCEDURE\s+dbo\.usp_ReferenciaCobro_')) -and
        (-not ($mig007Text -match 'GRANT\s+EXECUTE'))
    ) "Ninguna versión del repositorio instala procedimientos que acepten un operador declarado"

    Assert-Check "PagoButWindow protege todos los manejadores async void y vincula referencia antes del cobro (#43)" (
        ($pagoButCsText -match 'btnVerificarCobro_Click[\s\S]{0,200}try[\s\S]{0,200}EjecutarVerificacionCobroAsync[\s\S]{0,200}catch\s*\(\s*Exception\s+ex\s*\)[\s\S]{0,120}ManejarErrorInesperadoAsync') -and
        ($pagoButCsText -match 'btnAnularPendiente_Click[\s\S]{0,200}try[\s\S]{0,200}EjecutarAnulacionPendienteAsync[\s\S]{0,200}catch\s*\(\s*Exception\s+ex\s*\)[\s\S]{0,120}ManejarErrorInesperadoAsync') -and
        ($pagoButCsText -match 'regPagoButton_Click[\s\S]{0,200}try[\s\S]{0,200}EjecutarConfirmacionCobroAsync[\s\S]{0,200}catch\s*\(\s*Exception\s+ex\s*\)[\s\S]{0,120}ManejarErrorInesperadoAsync') -and
        ($pagoButCsText -match 'conexion\.RegistrarReferenciaPendiente\s*\(\s*_idMiembro\s*,\s*referenciaOperacion\s*,\s*fechaPago\s*\)')
    ) "Ningún manejador async void deja escapar excepciones y la referencia se vincula al socio antes de cobrar"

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

    # La 007 histórica es la que se publicó en main antes de la 010 (commit 7ec5854): se comprueba con su identificador de blob de git.
    $bytesHist = [System.Text.Encoding]::UTF8.GetBytes($mig007HistText.Replace("`r`n", "`n"))
    $shaBlob = [System.Security.Cryptography.SHA1]::Create()
    try { $blobHist = [System.BitConverter]::ToString($shaBlob.ComputeHash([byte[]]([System.Text.Encoding]::ASCII.GetBytes("blob $($bytesHist.Length)`0") + $bytesHist))).Replace("-", "").ToLowerInvariant() } finally { $shaBlob.Dispose() }
    Assert-Check "El ensayo usa la 007 histórica real (#69)" ($blobHist -eq '9b1d7a6a59cbbabeb001bbc7cf7d0dcc5f6ea45e') "blob $blobHist"

    # El arnés WPF declara el panel táctil a mano: cada botón debe seguir conectado en el XAML al mismo manejador.
    $botonesTactiles = @{
        btnTactilVolver = 'TactilVolver_Click'
        btnTactilCobrar = 'TactilCobrar_Click'
        btnTactilModificar = 'TactilModificar_Click'
        btnTactilConfirmar = 'TactilConfirmar_Click'
        btnTactilVerificar = 'TactilVerificar_Click'
        btnTactilReintentar = 'TactilReintentar_Click'
        btnTactilAnular = 'TactilAnular_Click'
        btnTactilPrevioCerrar = 'TactilVolver_Click'
        btnTactilPrevioContinuar = 'TactilPrevioContinuar_Click'
    }
    $botonesDesalineados = @($botonesTactiles.Keys | Where-Object {
        -not [regex]::IsMatch($pagoButXamlText, "<Button\b[^>]*x:Name=""$_""[^>]*Click=""$($botonesTactiles[$_])""")
    })
    Assert-Check "El panel táctil de PagoButWindow.xaml conecta sus botones a los manejadores que prueba el arnés (#69)" ($botonesDesalineados.Count -eq 0) `
        $(if ($botonesDesalineados.Count -eq 0) { "$($botonesTactiles.Count) botones táctiles alineados" } else { "Desalineados: $($botonesDesalineados -join ', ')" })

    # Cada dato en su propia fila: dos en la misma se dibujarían una sobre otra.
    $filasResumenTactil = @('txtTactilResPlan', 'txtTactilResMonto', 'txtTactilResMedio', 'txtTactilResFecha', 'txtTactilResVigencia', 'txtTactilResEfectivo' | ForEach-Object {
        $datoTactil = [regex]::Match($pagoButXamlText, "<TextBlock\b[^>]*x:Name=""$_""[^>]*>").Value
        if ($datoTactil) { [regex]::Match($datoTactil, 'Grid\.Row="(\d+)"').Groups[1].Value }
    })
    Assert-Check "El resumen táctil muestra la fecha de pago junto a plan, monto, medio y vigencia, cada dato en su fila (#13)" (
        ($filasResumenTactil.Count -eq 6) -and (@($filasResumenTactil | Select-Object -Unique).Count -eq 6) -and
        ($pagoButXamlText -match '<TextBlock\b[^>]*Text="Fecha de pago"[^>]*/>\s*<TextBlock\b[^>]*x:Name="txtTactilResFecha"')
    ) "Filas: $($filasResumenTactil -join ', ')"

    Assert-Check "El aviso de cobro previo se comprueba al abrir y al confirmar, antes de emitir la referencia (#107)" (
        ($pagoButCsText -match 'Loaded\s*\+=\s*Window_Loaded') -and
        ($pagoButCsText -match 'Window_Loaded[\s\S]{0,200}ComprobarCobroPrevioAlAbrirAsync') -and
        ($pagoButCsText -match 'private\s+async\s+Task\s+EjecutarConfirmacionCobroAsync[\s\S]*ConsultarCobroPrevioAsync\s*\([\s\S]*_controlReintento\.ObtenerOReutilizarReferenciaUnicaPorSocio') -and
        ($pagoButXamlText -match '<Button\b[^>]*x:Name="btnCobroPrevioCerrar"[^>]*Click="btnCobroPrevioCerrar_Click"') -and
        ($pagoButXamlText -match '<Button\b[^>]*x:Name="btnCobroPrevioContinuar"[^>]*Click="btnCobroPrevioContinuar_Click"')
    ) "Una sola ventana cubre Inicio, Miembros y el cobro táctil"

    Assert-Check "PagoButWindow ofrece los periodos en las dos vistas y el comprobante impreso lleva el desglose (#60)" (
        ($pagoButXamlText -match '<ComboBox\b[^>]*x:Name="cmbPeriodos"[^>]*SelectionChanged="cmbPeriodos_SelectionChanged"') -and
        ($pagoButXamlText -match 'x:Name="icTactilPeriodos"[\s\S]{0,700}Click="TactilPeriodos_Click"') -and
        ($docBuilderText -match '"Periodos pagados:"') -and ($docBuilderText -match '"Precio por periodo:"') -and ($docBuilderText -match '"Total:"')
    ) "Selector conectado y campos de periodos, precio por periodo y total en el documento"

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
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Threading;
using Gym_System.Core;
using Gym_System.Data;
using Sistema_Gimnasio;

namespace BiometricApp
{
    public static class BiometricCache
    {
        public static int VecesInvalidado { get; set; }
        public static void Invalidar()
        {
            VecesInvalidado++;
        }
    }
}

namespace Sistema_Gimnasio
{
    public sealed class ComprobanteWindow : Window
    {
        public ComprobanteWindow(ComprobanteInterno comprobante, bool esReimpresion = false)
        {
        }
    }

    public static class ComprobanteDocumentoBuilder
    {
        public static void Imprimir(ComprobanteInterno comprobante, bool esReimpresion = false)
        {
        }
    }

    public partial class PagoButWindow
    {
        internal TextBlock txtSocioEncabezado;
        internal TextBlock txtVigenciaActual;
        internal Border bannerEstado;
        internal TextBlock txtEstadoTitulo;
        internal TextBlock txtEstadoDetalle;
        internal ProgressBar pbGuardando;
        internal Border bannerPlanModificado;
        internal TextBlock txtPlanModificadoDetalle;
        internal Border panelSeleccion;
        internal ComboBox cmbMembresias;
        internal TextBox txtPrecio;
        internal ComboBox cmbPeriodos;
        internal TextBox txtTotal;
        internal DatePicker datePickerPago;
        internal ComboBox cmbMedioPago;
        internal Button btnRevisarResumen;
        internal Border panelResumen;
        internal TextBlock txtResumenSocio;
        internal TextBlock txtResumenPlan;
        internal TextBlock txtResumenMonto;
        internal TextBlock txtResumenMedioPago;
        internal TextBlock txtResumenFecha;
        internal TextBlock txtResumenVigencia;
        internal Button btnModificarResumen;
        internal Button btnConfirmarCobro;
        internal Border panelCobroPrevio;
        internal TextBlock txtCobroPrevioTitulo;
        internal TextBlock txtCobroPrevioDetalle;
        internal Button btnCobroPrevioCerrar;
        internal Button btnCobroPrevioContinuar;
        internal Border panelIncierto;
        internal TextBlock txtInciertoDetalle;
        internal TextBlock txtInciertoReferencia;
        internal Button btnAnularPendiente;
        internal Button btnReintentarMismaRef;
        internal Button btnVerificarCobro;
        internal Border panelConfirmado;
        internal TextBlock txtConfirmadoTitulo;
        internal TextBlock txtCompFolio;
        internal TextBlock txtCompSocio;
        internal TextBlock txtCompConcepto;
        internal TextBlock txtCompFecha;
        internal TextBlock txtCompMonto;
        internal TextBlock txtCompMedioPago;
        internal TextBlock txtCompVigencia;
        internal TextBlock txtCompOperador;
        internal Button btnVerComprobante;
        internal Button btnImprimirComprobante;
        internal Button btnCerrarConfirmado;

        // Panel táctil (PagoButWindow.Tactil.cs): mismos nombres, tipos y manejadores que PagoButWindow.xaml.
        internal Grid vistaClasica;
        internal Grid panelTactil;
        internal TextBlock txtTactilVence;
        internal TextBlock txtTactilNueva;
        internal Button btnTactilVolver;
        internal TextBlock txtTactilIniciales;
        internal TextBlock txtTactilNombre;
        internal TextBlock txtTactilEstadoSocio;
        internal Border tactilAviso;
        internal TextBlock txtTactilAviso;
        internal Grid tactilSeleccion;
        internal ItemsControl icTactilPlanes;
        internal ItemsControl icTactilPeriodos;
        internal Button btnTactilCobrar;
        internal ItemsControl icTactilMedios;
        internal TextBlock txtTactilTotal;
        internal StackPanel panelEfectivo;
        internal TextBlock txtTactilRecibido;
        internal Border bdTactilDiferencia;
        internal TextBlock txtTactilDiferenciaEtiqueta;
        internal TextBlock txtTactilDiferencia;
        internal Border tactilResumen;
        internal TextBlock txtTactilResPlan;
        internal TextBlock txtTactilResMonto;
        internal TextBlock txtTactilResMedio;
        internal TextBlock txtTactilResFecha;
        internal TextBlock txtTactilResVigencia;
        internal TextBlock txtTactilResEfectivoEtiqueta;
        internal TextBlock txtTactilResEfectivo;
        internal ProgressBar pbTactil;
        internal TextBlock txtTactilResEstado;
        internal Button btnTactilModificar;
        internal Button btnTactilConfirmar;
        internal Border tactilCobroPrevio;
        internal TextBlock txtTactilCobroPrevioTitulo;
        internal TextBlock txtTactilCobroPrevioDetalle;
        internal Button btnTactilPrevioCerrar;
        internal Button btnTactilPrevioContinuar;
        internal Border tactilIncierto;
        internal TextBlock txtTactilInciertoDetalle;
        internal TextBlock txtTactilInciertoReferencia;
        internal ProgressBar pbTactilIncierto;
        internal Button btnTactilVerificar;
        internal Button btnTactilReintentar;
        internal Button btnTactilAnular;
        internal Border tactilConfirmado;
        internal TextBlock txtTactilPasa;
        internal TextBlock txtTactilConfirmadoDetalle;
        internal TextBlock txtTactilCambio;
        internal TextBlock txtTactilFolio;

        internal void TocarPlan(Membresias_agregar plan) { TactilPlan_Click(new Button { Tag = plan }, new RoutedEventArgs()); }
        internal void TocarPeriodos(string periodos) { TactilPeriodos_Click(new Button { Tag = periodos }, new RoutedEventArgs()); }
        internal void TocarMedio(string medio) { TactilMedio_Click(new Button { Tag = medio }, new RoutedEventArgs()); }
        internal void TocarBillete(string valor) { TactilBillete_Click(new Button { Tag = valor }, new RoutedEventArgs()); }

        public void InitializeComponent()
        {
            vistaClasica = new Grid();
            panelTactil = new Grid();
            txtTactilVence = new TextBlock();
            txtTactilNueva = new TextBlock();
            btnTactilVolver = new Button();
            btnTactilVolver.Click += TactilVolver_Click;
            txtTactilIniciales = new TextBlock();
            txtTactilNombre = new TextBlock();
            txtTactilEstadoSocio = new TextBlock();
            tactilAviso = new Border();
            txtTactilAviso = new TextBlock();
            tactilSeleccion = new Grid();
            icTactilPlanes = new ItemsControl();
            icTactilPeriodos = new ItemsControl();
            btnTactilCobrar = new Button();
            btnTactilCobrar.Click += TactilCobrar_Click;
            icTactilMedios = new ItemsControl();
            txtTactilTotal = new TextBlock();
            panelEfectivo = new StackPanel();
            txtTactilRecibido = new TextBlock();
            bdTactilDiferencia = new Border();
            txtTactilDiferenciaEtiqueta = new TextBlock();
            txtTactilDiferencia = new TextBlock();
            tactilResumen = new Border();
            txtTactilResPlan = new TextBlock();
            txtTactilResMonto = new TextBlock();
            txtTactilResMedio = new TextBlock();
            txtTactilResFecha = new TextBlock();
            txtTactilResVigencia = new TextBlock();
            txtTactilResEfectivoEtiqueta = new TextBlock();
            txtTactilResEfectivo = new TextBlock();
            pbTactil = new ProgressBar();
            txtTactilResEstado = new TextBlock();
            btnTactilModificar = new Button();
            btnTactilModificar.Click += TactilModificar_Click;
            btnTactilConfirmar = new Button();
            btnTactilConfirmar.Click += TactilConfirmar_Click;
            tactilCobroPrevio = new Border();
            txtTactilCobroPrevioTitulo = new TextBlock();
            txtTactilCobroPrevioDetalle = new TextBlock();
            btnTactilPrevioCerrar = new Button();
            btnTactilPrevioCerrar.Click += TactilVolver_Click;
            btnTactilPrevioContinuar = new Button();
            btnTactilPrevioContinuar.Click += TactilPrevioContinuar_Click;
            tactilIncierto = new Border();
            txtTactilInciertoDetalle = new TextBlock();
            txtTactilInciertoReferencia = new TextBlock();
            pbTactilIncierto = new ProgressBar();
            btnTactilVerificar = new Button();
            btnTactilVerificar.Click += TactilVerificar_Click;
            btnTactilReintentar = new Button();
            btnTactilReintentar.Click += TactilReintentar_Click;
            btnTactilAnular = new Button();
            btnTactilAnular.Click += TactilAnular_Click;
            tactilConfirmado = new Border();
            txtTactilPasa = new TextBlock();
            txtTactilConfirmadoDetalle = new TextBlock();
            txtTactilCambio = new TextBlock();
            txtTactilFolio = new TextBlock();
            txtSocioEncabezado = new TextBlock();
            txtVigenciaActual = new TextBlock();
            bannerEstado = new Border();
            txtEstadoTitulo = new TextBlock();
            txtEstadoDetalle = new TextBlock();
            pbGuardando = new ProgressBar { Visibility = Visibility.Collapsed };
            bannerPlanModificado = new Border { Visibility = Visibility.Collapsed };
            txtPlanModificadoDetalle = new TextBlock();
            panelSeleccion = new Border();
            cmbMembresias = new ComboBox();
            cmbMembresias.SelectionChanged += cmbMembresias_SelectionChanged;
            txtPrecio = new TextBox();
            txtTotal = new TextBox();
            cmbPeriodos = new ComboBox();
            cmbPeriodos.SelectionChanged += cmbPeriodos_SelectionChanged;
            datePickerPago = new DatePicker();
            datePickerPago.SelectedDateChanged += datePickerPago_SelectedDateChanged;
            cmbMedioPago = new ComboBox();
            btnRevisarResumen = new Button();
            btnRevisarResumen.Click += btnRevisarResumen_Click;
            panelResumen = new Border { Visibility = Visibility.Collapsed };
            txtResumenSocio = new TextBlock();
            txtResumenPlan = new TextBlock();
            txtResumenMonto = new TextBlock();
            txtResumenMedioPago = new TextBlock();
            txtResumenFecha = new TextBlock();
            txtResumenVigencia = new TextBlock();
            btnModificarResumen = new Button();
            btnModificarResumen.Click += btnModificarResumen_Click;
            btnConfirmarCobro = new Button();
            btnConfirmarCobro.Click += regPagoButton_Click;
            panelCobroPrevio = new Border { Visibility = Visibility.Collapsed };
            txtCobroPrevioTitulo = new TextBlock();
            txtCobroPrevioDetalle = new TextBlock();
            btnCobroPrevioCerrar = new Button();
            btnCobroPrevioCerrar.Click += btnCobroPrevioCerrar_Click;
            btnCobroPrevioContinuar = new Button();
            btnCobroPrevioContinuar.Click += btnCobroPrevioContinuar_Click;
            panelIncierto = new Border { Visibility = Visibility.Collapsed };
            txtInciertoDetalle = new TextBlock();
            txtInciertoReferencia = new TextBlock();
            btnAnularPendiente = new Button();
            btnAnularPendiente.Click += btnAnularPendiente_Click;
            btnReintentarMismaRef = new Button { Visibility = Visibility.Collapsed };
            btnReintentarMismaRef.Click += regPagoButton_Click;
            btnVerificarCobro = new Button();
            btnVerificarCobro.Click += btnVerificarCobro_Click;
            panelConfirmado = new Border { Visibility = Visibility.Collapsed };
            txtConfirmadoTitulo = new TextBlock();
            txtCompFolio = new TextBlock();
            txtCompSocio = new TextBlock();
            txtCompConcepto = new TextBlock();
            txtCompFecha = new TextBlock();
            txtCompMonto = new TextBlock();
            txtCompMedioPago = new TextBlock();
            txtCompVigencia = new TextBlock();
            txtCompOperador = new TextBlock();
            btnVerComprobante = new Button();
            btnVerComprobante.Click += btnVerComprobante_Click;
            btnImprimirComprobante = new Button();
            btnImprimirComprobante.Click += btnImprimirComprobante_Click;
            btnCerrarConfirmado = new Button();
            btnCerrarConfirmado.Click += btnCerrarConfirmado_Click;
            this.Closing += Window_Closing;
        }
    }
}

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

                // 3b. Varios periodos (#60): importe = precio × periodos, la instantánea es la única fuente y un periodo no cambia nada
                Ejecutar(resultados, "Varios periodos (#60): total, concepto y solicitud salen del resumen; solo se admiten 1, 2, 3 o 6", () =>
                {
                    Func<int, ResumenCobro> resumenDe = n => new ResumenCobro(
                        10, "Socio Sintético", 2, "Mensual", 349.50m, 1, "Meses", new DateTime(2026, 8, 10), null, null,
                        new DateTime(2026, 8, 10), new DateTime(2026, 8, 10).AddMonths(n), n);

                    if (string.Join(",", PeriodosCobro.Opciones) != "1,2,3,6" || PeriodosCobro.PorDefecto != 1)
                        throw new Exception("Opciones de periodos inesperadas.");

                    ResumenCobro uno = resumenDe(1);
                    if (uno.Monto != 349.50m || uno.Concepto != "Membresía Mensual (1 Meses)" || PeriodosCobro.Desglose(1, 349.50m).Length != 0)
                        throw new Exception("Un solo periodo no se comporta como antes (" + uno.Monto + ", " + uno.Concepto + ").");

                    ResumenCobro tres = resumenDe(3);
                    SolicitudCobro solicitud = SolicitudCobro.CrearConfirmada(tres, "Efectivo", CobroReferencia.GenerarNueva());
                    if (tres.Monto != 1048.50m || tres.PrecioPlan != 349.50m || tres.Concepto != "Membresía Mensual (1 Meses) × 3 periodos" ||
                        solicitud.Monto != 1048.50m || solicitud.Periodos != 3 || solicitud.PlanMostrado.Total != 1048.50m)
                        throw new Exception("El resumen de 3 periodos no llegó completo a la solicitud (" + solicitud.Monto + ", " + solicitud.Periodos + ").");

                    // Importe de un periodo con un resumen de tres, y al revés: no se acepta.
                    AssertLanza<ArgumentException>(() => new SolicitudCobro(10, 2, CobroReferencia.GenerarNueva(), tres.FechaPago, 349.50m, "Efectivo", tres.CrearInstantaneaPlan()));
                    AssertLanza<ArgumentException>(() => new SolicitudCobro(10, 2, CobroReferencia.GenerarNueva(), uno.FechaPago, 1048.50m, "Efectivo", uno.CrearInstantaneaPlan()));
                    foreach (int invalido in new[] { -1, 0, 4, 5, 7, 12 })
                    {
                        int n = invalido;
                        AssertLanza<ArgumentOutOfRangeException>(() => resumenDe(n));
                        AssertLanza<ArgumentOutOfRangeException>(() => new InstantaneaPlanMostrado("Mensual", 349.50m, 1, "Meses", null, null, n));
                        AssertLanza<ArgumentOutOfRangeException>(() => VigenciaCalculador.CalcularVigenciaPeriodos(null, null, new DateTime(2026, 8, 10), 1, "Meses", n));
                    }

                    // El total, no solo el precio, debe caber en DECIMAL(10,2).
                    AssertLanza<ArgumentException>(() => new ResumenCobro(10, "S", 2, "Caro", 50000000m, 1, "Meses", new DateTime(2026, 8, 10), null, null,
                        new DateTime(2026, 8, 10), new DateTime(2026, 10, 10), 2));
                });

                Ejecutar(resultados, "Varios periodos (#60): la vigencia es la de cobrarlos de uno en uno, también a fin de mes, en bisiesto y con planes por días", () =>
                {
                    DateTime?[] fines = { null, new DateTime(2026, 1, 15), new DateTime(2026, 2, 28), new DateTime(2026, 12, 31, 18, 30, 0), new DateTime(2028, 1, 31) };
                    DateTime[] fechas = { new DateTime(2026, 1, 31), new DateTime(2026, 8, 31, 10, 5, 0), new DateTime(2027, 12, 31), new DateTime(2028, 2, 29) };
                    var planes = new[] { Tuple.Create(1, "Meses"), Tuple.Create(2, "Meses"), Tuple.Create(12, "Meses"), Tuple.Create(1, "Días"), Tuple.Create(15, "Días"), Tuple.Create(30, "Días") };
                    foreach (DateTime? fin in fines)
                    foreach (DateTime fecha in fechas)
                    foreach (var plan in planes)
                    foreach (int n in PeriodosCobro.Opciones)
                    {
                        DateTime? inicioUno = fin.HasValue ? (DateTime?)fin.Value.AddMonths(-1) : null;
                        DateTime? finUno = fin;
                        for (int i = 0; i < n; i++)
                        {
                            var paso = VigenciaCalculador.CalcularVigencia(inicioUno, finUno, fecha, plan.Item1, plan.Item2);
                            inicioUno = paso.FechaInicio;
                            finUno = paso.FechaFin;
                        }

                        var juntos = VigenciaCalculador.CalcularVigenciaPeriodos(fin.HasValue ? (DateTime?)fin.Value.AddMonths(-1) : null, fin, fecha, plan.Item1, plan.Item2, n);
                        if (juntos.FechaInicio != inicioUno.Value || juntos.FechaFin != finUno.Value)
                            throw new Exception(n + " periodos de " + plan.Item1 + " " + plan.Item2 + " desde " + fecha + " (fin previo " + fin + "): " + juntos.FechaFin + " en vez de " + finUno + ".");
                    }

                    var enero = VigenciaCalculador.CalcularVigenciaPeriodos(null, null, new DateTime(2026, 1, 31), 1, "Meses", 3);
                    var dias = VigenciaCalculador.CalcularVigenciaPeriodos(new DateTime(2026, 7, 1), new DateTime(2026, 8, 20), new DateTime(2026, 8, 10), 15, "Días", 6);
                    if (enero.FechaInicio != new DateTime(2026, 1, 31) || enero.FechaFin != new DateTime(2026, 4, 28) ||
                        dias.FechaInicio != new DateTime(2026, 7, 1) || dias.FechaFin != new DateTime(2026, 11, 18))
                        throw new Exception("Vigencias de referencia incorrectas: " + enero.FechaFin + ", " + dias.FechaFin + ".");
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
                    AssertLanza<AutorizacionException>(() => conn.RegistrarReferenciaPendiente(1, "REF-1"));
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
                        AssertLanza<ArgumentOutOfRangeException>(() => conn.RegistrarReferenciaPendiente(0, "REF-1"));
                        AssertLanza<ArgumentException>(() => conn.RegistrarReferenciaPendiente(1, "  "));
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

                // 7b. Anulación (en memoria): permite EnCurso -> Selección y ResultadoIncierto -> Selección; rechaza otros estados (#43 #1)
                Ejecutar(resultados, "CoordinadorEstadoCobro: RegistrarAnulacion permite transición EnCurso -> Selección y ResultadoIncierto -> Selección (#43)", () =>
                {
                    CoordinadorEstadoCobro coord = new CoordinadorEstadoCobro();
                    // Desde Selección no procede anular
                    AssertLanza<InvalidOperationException>(() => coord.RegistrarAnulacion("Sin pendiente."));

                    string ref1 = CobroReferencia.GenerarNueva();
                    coord.RegistrarResultadoIncierto(ref1, "Intento en efectivo revertido.", verificadoNoExiste: false, medioPago: "Efectivo");
                    if (!coord.PuedeAnularPendiente || coord.PuedeIniciarNuevoCobro)
                        throw new Exception("Con referencia incierta debía poder anularse y no iniciar un cobro nuevo.");
                    AssertLanza<InvalidOperationException>(() => coord.VolverASeleccion());

                    // Secuencia real de la ventana: ResultadoIncierto -> IniciarGuardado (EnCurso) -> RegistrarAnulacion -> Selección
                    coord.IniciarGuardado(ref1, "Anulando en el servidor...");
                    if (coord.EstadoActual != EstadoInterfazCobro.EnCurso)
                        throw new Exception("IniciarGuardado debía pasar a EnCurso.");

                    coord.RegistrarAnulacion("Cobro pendiente anulado.");
                    if (coord.EstadoActual != EstadoInterfazCobro.Seleccion || coord.PuedeAnularPendiente ||
                        !coord.PuedeIniciarNuevoCobro || !coord.ControlesEdicionHabilitados ||
                        coord.UltimoResumen != null || coord.ReferenciaIncierta != null || coord.MedioPagoSeleccionado != null)
                        throw new Exception("Tras EnCurso -> RegistrarAnulacion el coordinador no quedó en Selección limpia.");

                    // También sigue permitida la transición directa desde ResultadoIncierto
                    coord.RegistrarResultadoIncierto(CobroReferencia.GenerarNueva(), "Segunda incierta.");
                    coord.RegistrarAnulacion("Anulada desde ResultadoIncierto.");
                    if (coord.EstadoActual != EstadoInterfazCobro.Seleccion || !coord.PuedeIniciarNuevoCobro)
                        throw new Exception("Tras ResultadoIncierto -> RegistrarAnulacion no quedó en Selección.");

                    // Desde Confirmado no se permite anular
                    coord.RegistrarConfirmado(new ComprobanteInterno { IdPago = 5, Folio = FolioComprobante.Formatear(5), MedioPago = "Tarjeta" }, false);
                    AssertLanza<InvalidOperationException>(() => coord.RegistrarAnulacion("No debe anular confirmado."));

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

                // 9. Bloqueante #1 (en memoria / WPF STA): ningún manejador async void de PagoButWindow deja escapar excepciones (#43)
                Ejecutar(resultados, "PagoButWindow (#43 #1): ningún manejador async void deja escapar excepciones no controladas", () =>
                {
                    Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(
                        id, "recep.ui", "Recepcion UI", RolOperador.Recepcion, true, false, reloj));
                    OperadorAutenticado opUi = new OperadorAutenticado(3L, "recep.ui", "Recepcion UI", RolOperador.Recepcion, reloj);
                    using (SesionOperador.UsarContextoTemporal(opUi, reloj))
                    {
                        EjecutarEnStaConDispatcher((registrarErrorNoControlado) =>
                        {
                            RegistroReferenciasCobroPendientes reg = new RegistroReferenciasCobroPendientes();
                            ControlReintentoCobro ctrl = new ControlReintentoCobro(reg);
                            DateTime fecha = new DateTime(2026, 8, 10);
                            bool ep;
                            ctrl.ObtenerOReutilizarReferenciaUnicaPorSocio(77, 1, fecha, 500m, out ep);
                            ctrl.GuardarContextoPendiente(77, 1, fecha, 500m, "Efectivo",
                                new InstantaneaPlanMostrado("Plan Mensual", 500m, 1, "Meses", fecha, fecha.AddMonths(1)));

                            bool lanzarEnMensaje = false;
                            PagoButWindow win = new PagoButWindow(
                                77,
                                ctrl,
                                () => new Miembro_Conexion(connNoSql),
                                () => new Membresias_conexion(connNoSql),
                                (msg, title, btn, img) =>
                                {
                                    if (lanzarEnMensaje)
                                        throw new InvalidOperationException("Fallo simulado en cuadro de diálogo");
                                    return MessageBoxResult.Yes;
                                });

                            if (win.Coordinador.EstadoActual != EstadoInterfazCobro.ResultadoIncierto)
                                throw new Exception("La ventana con pendiente debía iniciar en ResultadoIncierto.");

                            // 1) Forzar excepción antes del try interno en btnAnularPendiente_Click (MessageBox falla)
                            lanzarEnMensaje = true;
                            win.btnAnularPendiente.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                            EsperarFinCobroEnDispatcher(win, 5000);
                            if (win.CobroEnCurso)
                                throw new Exception("CobroEnCurso quedó bloqueado tras error inesperado en btnAnularPendiente_Click.");

                            // 2) Forzar excepción en regPagoButton_Click (MessageBox falla en validación previa)
                            win.btnConfirmarCobro.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                            EsperarFinCobroEnDispatcher(win, 5000);
                            if (win.CobroEnCurso)
                                throw new Exception("CobroEnCurso quedó bloqueado tras error inesperado en regPagoButton_Click.");

                            // 3) Forzar fallo en btnVerificarCobro_Click (conexión no alcanzable)
                            lanzarEnMensaje = false;
                            win.btnVerificarCobro.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                            EsperarFinCobroEnDispatcher(win, 10000);
                            if (win.CobroEnCurso)
                                throw new Exception("CobroEnCurso quedó bloqueado tras error en btnVerificarCobro_Click.");
                        });
                    }
                });

                // Reintento de un cobro cuyo intento anterior pudo confirmarse en SQL: si la sesión cambia al revalidarla, no se da por no cobrado (#12)
                Ejecutar(resultados, "PagoButWindow (#12): si entra otro operador al reintentar una pendiente, el cobro sigue sin resolver y no se da por rechazado", () =>
                {
                    Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "recep.ui", "Recepcion UI", RolOperador.Recepcion, true, false, reloj));
                    DateTime ahora = reloj;
                    Func<long, OperadorAutenticado> operador = id => new OperadorAutenticado(id, "recep.ui", "Recepcion UI", RolOperador.Recepcion, reloj, false, Enumerable.Repeat((byte)id, 32).ToArray());
                    using (SesionOperador.UsarContextoTemporal(operador(3), reloj))
                    {
                        SesionOperador.ConfigurarRelojUtc(() => ahora);
                        try
                        {
                            EjecutarEnStaConDispatcher((registrarErrorNoControlado) =>
                            {
                                ControlReintentoCobro ctrl = new ControlReintentoCobro(new RegistroReferenciasCobroPendientes());
                                DateTime fecha = new DateTime(2026, 8, 10);
                                bool ep;
                                string referencia = ctrl.ObtenerOReutilizarReferenciaUnicaPorSocio(77, 1, fecha, 500m, out ep);
                                ctrl.GuardarContextoPendiente(77, 1, fecha, 500m, "Efectivo", new InstantaneaPlanMostrado("Plan Mensual", 500m, 1, "Meses", fecha, fecha.AddMonths(1)));
                                PagoButWindow win = new PagoButWindow(77, ctrl, () => new Miembro_Conexion(connNoSql), () => new Membresias_conexion(connNoSql), (msg, title, btn, img) => MessageBoxResult.OK);
                                win.Coordinador.RegistrarVerificacionNoEncontrado();

                                // El servidor acepta la sesión del operador 3 cuando ya entró el 4.
                                SesionOperador.RenovadorSesionServidor = t => { SesionOperador.Cerrar(); SesionOperador.Iniciar(operador(4), ahora); return true; };
                                ahora = reloj.AddMinutes(5);
                                win.btnConfirmarCobro.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                                EsperarFinCobroEnDispatcher(win, 10000);
                                ClaveOperacionCobro clave;
                                string pendiente;
                                if (win.CobroEnCurso || win.Coordinador.EstadoActual != EstadoInterfazCobro.ResultadoIncierto || win.Coordinador.ReferenciaIncierta != referencia
                                    || !ctrl.TryObtenerPendientePorSocio(77, out clave, out pendiente) || pendiente != referencia)
                                    throw new Exception("Estado=" + win.Coordinador.EstadoActual + ", mensaje=" + win.Coordinador.MensajeEstado);
                                if (SesionOperador.Actual == null || SesionOperador.Actual.Id != 4L)
                                    throw new Exception("El reintento del operador anterior afectó a la sesión del nuevo.");
                            });
                        }
                        finally
                        {
                            SesionOperador.RenovadorSesionServidor = null;
                            SesionOperador.ConfigurarRelojUtc(() => reloj);
                        }
                    }
                });

                // Cada paso del cobro en segundo plano se ejecuta cuando ya entró otro operador (#120).
                Ejecutar(resultados, "Cobro (#120): con la sesión de quien confirmó, ningún paso se ejecuta en la sesión de otro operador", () =>
                {
                    Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "recep.ui", "Recepcion UI", RolOperador.Recepcion, true, false, reloj));
                    using (SesionOperador.UsarContextoTemporal(new OperadorAutenticado(3L, "recep.ui", "Recepcion UI", RolOperador.Recepcion, reloj), reloj))
                    {
                        Miembro_Conexion conexion = new Miembro_Conexion(connNoSql) { SesionEsperada = SesionOperador.Generacion };
                        ControlReintentoCobro ctrl = new ControlReintentoCobro(new RegistroReferenciasCobroPendientes());
                        bool ep;
                        string referencia = ctrl.ObtenerOReutilizarReferenciaUnicaPorSocio(77, 1, reloj, 500m, out ep);
                        InstantaneaPlanMostrado plan = new InstantaneaPlanMostrado("Plan Mensual", 500m, 1, "Meses", reloj, reloj.AddMonths(1));
                        Action[] pasos =
                        {
                            () => conexion.VerificarPagoPendiente(77, referencia),
                            () => conexion.ConsultarCobrosPrevios(77, referencia),
                            () => conexion.RegistrarReferenciaPendiente(77, referencia),
                            () => conexion.RegistrarPago(77, 1, reloj, 500m, referencia, "Efectivo", plan),
                            () => conexion.AnularReferenciaPendiente(77, referencia, "Prueba 120"),
                            () => ctrl.AnularPendienteEnServidor(conexion, 77, "Prueba 120")
                        };

                        foreach (Action paso in pasos)
                            AssertLanza<SqlException>(paso);   // en su propia sesión se autorizan y llegan a SQL, que aquí no responde

                        // Otro operador, y también el mismo que vuelve a entrar: es otra sesión.
                        foreach (long entra in new[] { 4L, 3L })
                        {
                            SesionOperador.Iniciar(new OperadorAutenticado(entra, "recep.ui", "Recepcion UI", RolOperador.Recepcion, reloj), reloj);
                            foreach (Action paso in pasos)
                                AssertLanza<AutorizacionException>(paso);
                            if (SesionOperador.Actual == null || SesionOperador.Actual.Id != entra)
                                throw new Exception("El rechazo cerró la sesión del operador que entró.");
                        }

                        ClaveOperacionCobro clave;
                        string pendiente;
                        if (!ctrl.TryObtenerPendientePorSocio(77, out clave, out pendiente) || pendiente != referencia)
                            throw new Exception("El rechazo perdió la referencia pendiente.");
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

            return resultados;
        }

        /// <summary>
        /// Bloqueante #1 (ronda 1 de #43): base con la 005 actual aplicada pero SIN la 007 (actualización parcial).
        /// Sin dbo.ReferenciasCobroEmitidas no puede validarse la titularidad, así que la anulación debe fallar
        /// con EsquemaIncompletoException sin escribir anulaciones ni auditoría (antes del arreglo se insertaba).
        /// </summary>
        public static List<ComprobanteTestResultado> EjecutarPruebasEsquemaSin007(
            string adminConnectionString,
            string runtimeConnectionString,
            long operadorId,
            long idSocioA,
            long idSocioB)
        {
            List<ComprobanteTestResultado> resultados = new List<ComprobanteTestResultado>();
            DateTime relojUtc = new DateTime(2026, 8, 10, 16, 0, 0, DateTimeKind.Utc);
            SesionOperador.ConfigurarRelojUtc(() => relojUtc);
            Autorizacion.ConfigurarValidadorOperador(id =>
                new OperadorResumen(id, "recep.upg005", "Recepcion Upgrade 005", RolOperador.Recepcion, true, false, relojUtc));
            OperadorAutenticado op = new OperadorAutenticado(
                operadorId, "recep.upg005", "Recepcion Upgrade 005", RolOperador.Recepcion, relojUtc);

            try
            {
                using (SesionOperador.UsarContextoTemporal(op, relojUtc))
                {
                    Ejecutar(resultados, "SQL Bloqueante #1 (#43 r1): con 005 sin 007, AnularReferenciaPendiente falla con EsquemaIncompletoException (ni el titular ni otro socio anulan) sin escribir anulación ni auditoría", () =>
                    {
                        Miembro_Conexion miembros = new Miembro_Conexion(runtimeConnectionString);
                        long anuladasAntes;
                        long auditAntes;
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            if (EjecutarEscalarLong(conn, "SELECT CASE WHEN OBJECT_ID(N'dbo.ReferenciasCobroAnuladas', N'U') IS NOT NULL AND OBJECT_ID(N'dbo.ReferenciasCobroEmitidas', N'U') IS NULL THEN 1 ELSE 0 END;") != 1)
                            {
                                throw new Exception("Fixture inválida: se esperaba la 005 aplicada sin la 007.");
                            }

                            anuladasAntes = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas;");
                            auditAntes = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'COBRO_ANULAR_REFERENCIA';");
                        }

                        string refA = "ref-sin007-a-" + Guid.NewGuid().ToString("N").Substring(0, 8);
                        // El registro de titularidad no puede persistirse sin la 007 (el cobro sigue funcionando)
                        miembros.RegistrarReferenciaPendiente(idSocioA, refA);

                        // Menor (#43 r2): con 005 sin 007, si el pago YA existe se devuelve primero su comprobante
                        // al titular (sin exigir 007 ni anular nada) y a otro socio se le rechaza con conflicto.
                        ResultadoAnulacionReferencia resPagadaA = miembros.AnularReferenciaPendiente(
                            idSocioA,
                            "ref-upg005-comp-1",
                            "Comprobante existente con 005 sin 007");
                        if (resPagadaA.Estado != EstadoAnulacionReferencia.YaRegistrado ||
                            resPagadaA.LiberaReferencia ||
                            resPagadaA.PagoExistente == null ||
                            resPagadaA.Comprobante == null ||
                            resPagadaA.Comprobante.Folio != "COMP-000002")
                        {
                            throw new Exception("Con 005 sin 007, un pago ya registrado debía devolver primero su comprobante COMP-000002 (estado=" +
                                resPagadaA.Estado + ", folio=" + (resPagadaA.Comprobante != null ? resPagadaA.Comprobante.Folio : "null") + ").");
                        }

                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembros.AnularReferenciaPendiente(idSocioB, "ref-upg005-comp-1", "Otro socio sobre pago existente sin 007"));

                        EsquemaIncompletoException exCruzada = null;
                        try { miembros.AnularReferenciaPendiente(idSocioB, refA, "Anulacion cruzada sin 007"); }
                        catch (EsquemaIncompletoException ex) { exCruzada = ex; }
                        if (exCruzada == null)
                            throw new Exception("La anulación cruzada (socio B sobre la referencia de A) con 005 sin 007 no falló con EsquemaIncompletoException.");
                        if (exCruzada.MigracionRequerida != "007_anulacion_titularidad.sql" || exCruzada.Message.IndexOf("007_anulacion_titularidad.sql", StringComparison.Ordinal) < 0)
                            throw new Exception("El mensaje de esquema incompleto no indica la migración 007: " + exCruzada.Message);

                        AssertLanza<EsquemaIncompletoException>(() => miembros.AnularReferenciaPendiente(idSocioA, refA, "Anulacion del titular sin 007"));

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long anuladasDespues = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas;");
                            long auditDespues = EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'COBRO_ANULAR_REFERENCIA';");
                            if (anuladasDespues != anuladasAntes || auditDespues != auditAntes)
                                throw new Exception("Con esquema incompleto se escribieron anulaciones (" + anuladasAntes + "->" + anuladasDespues + ") o auditoría (" + auditAntes + "->" + auditDespues + ").");
                        }
                    });
                }
            }
            finally
            {
                SesionOperador.RestablecerRelojPorDefecto();
                Autorizacion.RestablecerValidadorPorDefecto();
            }

            return resultados;
        }

        /// <summary>
        /// #69: base creada solo con SistemaGimnasio.sql. El cobro, posterior a la emisión, se rechaza si otro puesto revocó la
        /// sesión o si falta el procedimiento que la verifica; con sesión vigente se registra.
        /// </summary>
        public static List<ComprobanteTestResultado> EjecutarPruebasInstalacionLimpia(
            string adminConnectionString,
            string runtimeConnectionString,
            long operadorId,
            byte[] tokenRevocable,
            byte[] tokenVigente)
        {
            List<ComprobanteTestResultado> resultados = new List<ComprobanteTestResultado>();
            DateTime relojUtc = new DateTime(2026, 8, 10, 16, 0, 0, DateTimeKind.Utc);
            SesionOperador.ConfigurarRelojUtc(() => relojUtc);
            Autorizacion.ConfigurarValidadorOperador(id =>
                new OperadorResumen(id, "recep.limpia", "Recepcion Limpia", RolOperador.Recepcion, true, false, relojUtc));
            Func<byte[], OperadorAutenticado> operador = token => new OperadorAutenticado(
                operadorId, "recep.limpia", "Recepcion Limpia", RolOperador.Recepcion, relojUtc, false, token);
            try
            {
                using (SqlConnection conn = new SqlConnection(adminConnectionString))
                {
                    conn.Open();
                    long idSocio = EjecutarEscalarLong(conn, "INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro) VALUES (N'Socio Cobro Limpio', N'Sin Membresía', '2026-01-01'); SELECT CAST(SCOPE_IDENTITY() AS BIGINT);");
                    long idPlan = EjecutarEscalarLong(conn, "INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) OUTPUT INSERTED.id VALUES (N'Plan Limpio', 1, 300.00, N'Meses');");
                    Func<long> pagos = () => EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE IdMiembro = @S;", new SqlParameter("@S", idSocio));
                    Miembro_Conexion miembros = new Miembro_Conexion(runtimeConnectionString);

                    Ejecutar(resultados, "SQL (#69): en una instalación limpia, un cobro tras la revocación remota de la sesión se rechaza sin pago", () =>
                    {
                        using (SesionOperador.UsarContextoTemporal(operador(tokenRevocable), relojUtc))
                        {
                            ResumenCobro resumen = miembros.PrepararResumenCobro(idSocio, idPlan, DateTime.Today);
                            string referencia = CobroReferencia.GenerarNueva();
                            miembros.RegistrarReferenciaPendiente(idSocio, referencia);
                            EjecutarEscalarObj(conn, "EXEC dbo.usp_SesionOperador_Cerrar @TokenSesion = @T;", new SqlParameter("@T", SqlDbType.VarBinary, 32) { Value = tokenRevocable });
                            AssertLanza<AutorizacionException>(() => miembros.RegistrarPagoIdempotente(SolicitudCobro.CrearConfirmada(resumen, "Efectivo", referencia)));
                        }
                        if (pagos() != 0)
                            throw new Exception("Se registró un pago con la sesión revocada.");
                    });

                    Ejecutar(resultados, "SQL (#69): si falta dbo.usp_SesionOperador_VerificarVigente, el cobro y la visita fallan cerrados (EsquemaIncompletoException) y con el procedimiento se registran", () =>
                    {
                        using (SesionOperador.UsarContextoTemporal(operador(tokenVigente), relojUtc))
                        {
                            ResumenCobro resumen = miembros.PrepararResumenCobro(idSocio, idPlan, DateTime.Today);
                            string referencia = CobroReferencia.GenerarNueva();
                            miembros.RegistrarReferenciaPendiente(idSocio, referencia);
                            Visitas_agregar visita = new Visitas_agregar { Nombre = "Visita Limpia", Fecha = DateTime.Today, Precio = 50m };
                            Visitas_conexion visitas = new Visitas_conexion(runtimeConnectionString);
                            EjecutarEscalarObj(conn, "EXEC sp_rename N'dbo.usp_SesionOperador_VerificarVigente', N'usp_SesionOperador_VerificarVigente_oculto';");
                            try
                            {
                                AssertLanza<EsquemaIncompletoException>(() => miembros.RegistrarPagoIdempotente(SolicitudCobro.CrearConfirmada(resumen, "Efectivo", referencia)));
                                AssertLanza<EsquemaIncompletoException>(() => visitas.InsertarVisita(visita));
                            }
                            finally
                            {
                                EjecutarEscalarObj(conn, "EXEC sp_rename N'dbo.usp_SesionOperador_VerificarVigente_oculto', N'usp_SesionOperador_VerificarVigente';");
                            }
                            if (pagos() != 0 || EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Visitas;") != 0)
                                throw new Exception("Se guardó un pago o una visita sin poder verificar la sesión.");
                            if (!miembros.RegistrarPagoIdempotente(SolicitudCobro.CrearConfirmada(resumen, "Efectivo", referencia)).Exitoso || pagos() != 1)
                                throw new Exception("Con la sesión vigente el cobro no se registró.");
                        }
                    });
                }
            }
            finally
            {
                SesionOperador.RestablecerRelojPorDefecto();
                Autorizacion.RestablecerValidadorPorDefecto();
            }

            return resultados;
        }

        /// <summary>
        /// #69: base con la 007 y procedimientos ausentes o de la versión anterior (operador declarado). Ni se cobra ni se
        /// anula: falla con EsquemaIncompletoException que pide la 010, sin escribir nada.
        /// </summary>
        public static List<ComprobanteTestResultado> EjecutarPruebasEsquemaSin010(
            string adminConnectionString,
            string runtimeConnectionString,
            long operadorId,
            long idSocio,
            string escenario)
        {
            List<ComprobanteTestResultado> resultados = new List<ComprobanteTestResultado>();
            DateTime relojUtc = new DateTime(2026, 8, 10, 16, 0, 0, DateTimeKind.Utc);
            SesionOperador.ConfigurarRelojUtc(() => relojUtc);
            Autorizacion.ConfigurarValidadorOperador(id =>
                new OperadorResumen(id, "recep.upg005", "Recepcion Upgrade 005", RolOperador.Recepcion, true, false, relojUtc));
            OperadorAutenticado op = new OperadorAutenticado(
                operadorId, "recep.upg005", "Recepcion Upgrade 005", RolOperador.Recepcion, relojUtc);
            try
            {
                using (SesionOperador.UsarContextoTemporal(op, relojUtc))
                {
                    Ejecutar(resultados, "SQL (#69): con la 007 y " + escenario + ", emitir, cobrar y anular fallan con EsquemaIncompletoException (010) sin escribir nada", () =>
                    {
                        const string sqlFilas = "SELECT (SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroEmitidas) + (SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas) + (SELECT COUNT_BIG(*) FROM dbo.Pagos) + (SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones);";
                        Miembro_Conexion miembros = new Miembro_Conexion(runtimeConnectionString);
                        ResumenCobro resumen = miembros.PrepararResumenCobro(idSocio, 1, DateTime.Today);
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long antes = EjecutarEscalarLong(conn, sqlFilas);
                            Action[] operaciones = new Action[]
                            {
                                () => miembros.RegistrarReferenciaPendiente(idSocio, CobroReferencia.GenerarNueva()),
                                () => miembros.RegistrarPagoIdempotente(SolicitudCobro.CrearConfirmada(resumen, "Efectivo", CobroReferencia.GenerarNueva())),
                                () => miembros.AnularReferenciaPendiente(idSocio, CobroReferencia.GenerarNueva(), "Anulacion sin 010")
                            };
                            for (int i = 0; i < operaciones.Length; i++)
                            {
                                EsquemaIncompletoException error = null;
                                try { operaciones[i](); }
                                catch (EsquemaIncompletoException ex) { error = ex; }
                                if (error == null || error.MigracionRequerida != "010_referencias_cobro_con_sesion.sql")
                                    throw new Exception("La operación " + i + " no pidió la migración 010 (" + (error == null ? "sin excepción" : error.Message) + ").");
                            }
                            long despues = EjecutarEscalarLong(conn, sqlFilas);
                            if (despues != antes)
                                throw new Exception("Con el esquema incompleto se escribieron filas (" + antes + " -> " + despues + ").");
                        }
                    });
                }
            }
            finally
            {
                SesionOperador.RestablecerRelojPorDefecto();
                Autorizacion.RestablecerValidadorPorDefecto();
            }

            return resultados;
        }

        /// <summary>
        /// #60: aplicación nueva sobre una base que aún no tiene la 014. Cobra un periodo como siempre y rechaza varios con
        /// EsquemaIncompletoException, al preparar el resumen y al registrar, sin escribir nada.
        /// </summary>
        public static List<ComprobanteTestResultado> EjecutarPruebasPeriodosSin014(
            string adminConnectionString,
            string runtimeConnectionString,
            long operadorId,
            byte[] token)
        {
            List<ComprobanteTestResultado> resultados = new List<ComprobanteTestResultado>();
            DateTime relojUtc = new DateTime(2026, 8, 10, 16, 0, 0, DateTimeKind.Utc);
            SesionOperador.ConfigurarRelojUtc(() => relojUtc);
            Autorizacion.ConfigurarValidadorOperador(id =>
                new OperadorResumen(id, "recep.sql.comp", "Recepcion SQL Comprobantes", RolOperador.Recepcion, true, false, relojUtc));
            OperadorAutenticado op = new OperadorAutenticado(
                operadorId, "recep.sql.comp", "Recepcion SQL Comprobantes", RolOperador.Recepcion, relojUtc, false, token);
            try
            {
                using (SesionOperador.UsarContextoTemporal(op, relojUtc))
                {
                    Ejecutar(resultados, "SQL (#60): sin la migración 014 se cobra un periodo y se rechazan varios sin escribir nada", () =>
                    {
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long idSocio = EjecutarEscalarLong(conn, "INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro) OUTPUT INSERTED.id VALUES (N'Socio Sin 014', N'Sin Membresía', '2026-01-12');");
                            long idPlan = EjecutarEscalarLong(conn, "SELECT id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Comp';");
                            Miembro_Conexion miembros = new Miembro_Conexion(runtimeConnectionString);
                            DateTime fecha = DateTime.Today;

                            foreach (Action varios in new Action[]
                            {
                                () => miembros.PrepararResumenCobro(idSocio, idPlan, fecha, 3),
                                () => miembros.RegistrarPago(idSocio, idPlan, fecha, 1500m, CobroReferencia.GenerarNueva(), "Efectivo",
                                    new InstantaneaPlanMostrado("Plan Mensual Comp", 500m, 1, "Meses", fecha, fecha.AddMonths(3), 3))
                            })
                            {
                                EsquemaIncompletoException error = null;
                                try { varios(); }
                                catch (EsquemaIncompletoException ex) { error = ex; }
                                if (error == null || error.MigracionRequerida != "014_periodos_por_pago.sql")
                                    throw new Exception("Cobrar varios periodos no pidió la migración 014.");
                            }

                            const string estado = "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE IdMiembro = @S;";
                            if (EjecutarEscalarLong(conn, estado, new SqlParameter("@S", idSocio)) != 0 ||
                                EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Miembros WHERE id = @S AND fechaFin IS NOT NULL;", new SqlParameter("@S", idSocio)) != 0)
                                throw new Exception("El rechazo dejó un pago o cambió la vigencia.");

                            string referencia = CobroReferencia.GenerarNueva();
                            ResultadoRegistroPago r = miembros.RegistrarPagoIdempotente(
                                SolicitudCobro.CrearConfirmada(miembros.PrepararResumenCobro(idSocio, idPlan, fecha), "Efectivo", referencia));
                            ComprobanteInterno leido = miembros.ObtenerComprobantePorReferencia(referencia);
                            if (!r.Exitoso || r.Pago.Periodos != 1 || r.Pago.Monto != 500m || r.VigenciaFin != fecha.AddMonths(1) ||
                                leido == null || leido.Periodos != 1 || leido.Monto != 500m ||
                                EjecutarEscalarLong(conn, estado, new SqlParameter("@S", idSocio)) != 1)
                                throw new Exception("Sin la 014 no se cobró un periodo como siempre.");
                        }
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

        public static List<ComprobanteTestResultado> EjecutarPruebasSqlEnVivo(
            string adminConnectionString,
            string runtimeConnectionString,
            string rcsiAdminConnectionString,
            string rcsiRuntimeConnectionString,
            long adminOperadorId,
            long recepcionOperadorId,
            long rcsiOperadorId,
            byte[] tokenAdmin,
            byte[] tokenRecepcion,
            byte[] tokenRcsi)
        {
            List<ComprobanteTestResultado> resultados = new List<ComprobanteTestResultado>();
            DateTime relojUtc = new DateTime(2026, 8, 10, 16, 0, 0, DateTimeKind.Utc);
            SesionOperador.ConfigurarRelojUtc(() => relojUtc);
            MedioPagoCatalogo.RestablecerPorDefecto();

            // Recepción solo cobra con la fecha de hoy (#78): los casos con fechas fijas cobran con el rol de administración y los que cobran
            // hoy, desde la ventana de varios periodos en adelante, con el de recepción.
            string rolCaja = RolOperador.Admin;
            Autorizacion.ConfigurarValidadorOperador(id =>
            {
                if (id == recepcionOperadorId || id == rcsiOperadorId)
                {
                    return new OperadorResumen(id, "recep.sql.comp", "Recepcion SQL Comprobantes", rolCaja, true, false, relojUtc);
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
                adminOperadorId, "admin.sql.comp", "Admin SQL Comprobantes", RolOperador.Admin, relojUtc, false, tokenAdmin);
            OperadorAutenticado opRecep = new OperadorAutenticado(
                recepcionOperadorId, "recep.sql.comp", "Recepcion SQL Comprobantes", RolOperador.Recepcion, relojUtc, false, tokenRecepcion);
            OperadorAutenticado opFechaFija = new OperadorAutenticado(
                recepcionOperadorId, "recep.sql.comp", "Recepcion SQL Comprobantes", RolOperador.Admin, relojUtc, false, tokenRecepcion);
            OperadorAutenticado opRcsi = new OperadorAutenticado(
                rcsiOperadorId, "recep.sql.comp", "Recepcion SQL Comprobantes", RolOperador.Admin, relojUtc, false, tokenRcsi);

            using (SesionOperador.UsarContextoTemporal(opFechaFija, relojUtc))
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
                                idSocioNuevo, claveRec.IdMembresia, claveRec.FechaPago, claveRec.Monto, refRec, medioRec, planRec, Reconocidos(miembrosRuntime, idSocioNuevo));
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

                        // Intento en efectivo (camino de la ventana): pendiente + contexto + titularidad registrada en servidor; la transacción se revirtió (sin pago)
                        bool eraPend;
                        string refEfectivoRevertido = ventana.ObtenerOReutilizarReferenciaUnicaPorSocio(
                            idSocioAnticipado, idPlanQuincenal, fecha, resumen.PrecioPlan, out eraPend);
                        ventana.GuardarContextoPendiente(idSocioAnticipado, idPlanQuincenal, fecha, resumen.PrecioPlan, "Efectivo", resumen.CrearInstantaneaPlan());
                        miembrosRuntime.RegistrarReferenciaPendiente(idSocioAnticipado, refEfectivoRevertido);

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

                    // SQL 12 (Bloqueante #2 / Issue #35 + Menor #1 de #43): RCSI activado mediante camino REAL de cobro
                    Ejecutar(resultados, "SQL Bloqueante #2 (#35/#43): Con RCSI y cobro real en curso, ObtenerPagoPorReferencia y VerificarPagoPendiente esperan y devuelven el pago confirmado", () =>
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

                            // Caso A: Cobro REAL (RegistrarPago) pausado en AuditoriaOperaciones (ya ejecutó INSERT INTO dbo.Pagos sin COMMIT) bajo RCSI.
                            DateTime fechaA = new DateTime(2026, 8, 10, 13, 0, 0);
                            ResumenCobro resA = rcsiClient.PrepararResumenCobro(idSocioRcsi, idPlanRcsi, fechaA);
                            string refRcsiA = CobroReferencia.GenerarNueva();
                            rcsiClient.RegistrarReferenciaPendiente(idSocioRcsi, refRcsiA);
                            Task<bool> tareaCobroA;
                            Task<PagoRegistrado> tareaConsulta;
                            using (SqlConnection holdAuditConn = new SqlConnection(rcsiAdminConnectionString))
                            {
                                holdAuditConn.Open();
                                long spidHoldAudit = EjecutarEscalarLong(holdAuditConn, "SELECT CAST(@@SPID AS BIGINT);");
                                using (SqlTransaction txHold = holdAuditConn.BeginTransaction())
                                {
                                    using (SqlCommand cmdHold = new SqlCommand("SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WITH (TABLOCKX);", holdAuditConn, txHold))
                                    {
                                        cmdHold.ExecuteScalar();
                                    }

                                    tareaCobroA = Task.Run(() => rcsiClient.RegistrarPago(
                                        idSocioRcsi, idPlanRcsi, fechaA, resA.PrecioPlan, refRcsiA, "Efectivo", resA.CrearInstantaneaPlan()));
                                    long spidCobroA = EsperarSpidBloqueadoPor(rcsiAdminConnectionString, spidHoldAudit, tareaCobroA, "RegistrarPago pausado en AuditoriaOperaciones bajo RCSI");

                                    // Demostrar que una lectura normal SIN READCOMMITTEDLOCK devuelve 0 bajo RCSI (el bug original)
                                    using (SqlConnection snapConn = new SqlConnection(rcsiAdminConnectionString))
                                    {
                                        snapConn.Open();
                                        long sinBloqueo = EjecutarEscalarLong(snapConn, "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE ReferenciaOperacion = @Ref;", new SqlParameter("@Ref", refRcsiA));
                                        if (sinBloqueo != 0)
                                            throw new Exception("Bajo RCSI una lectura sin READCOMMITTEDLOCK debía ver 0 filas antes de COMMIT.");
                                    }

                                    // ObtenerPagoPorReferencia usa WITH (READCOMMITTEDLOCK): debe BLOQUEARSE directamente sobre spidCobroA
                                    tareaConsulta = Task.Run(() => rcsiClient.ObtenerPagoPorReferencia(refRcsiA));
                                    EsperarSpidBloqueadoPor(rcsiAdminConnectionString, spidCobroA, tareaConsulta, "ObtenerPagoPorReferencia esperando a RegistrarPago bajo RCSI");

                                    txHold.Commit();
                                }
                            }

                            if (!tareaCobroA.Wait(10000) || !tareaCobroA.Result)
                                throw new Exception("RegistrarPago real en Caso A RCSI no completó exitosamente.");
                            if (!tareaConsulta.Wait(10000))
                                throw new Exception("ObtenerPagoPorReferencia no completó tras COMMIT de RegistrarPago bajo RCSI.");

                            PagoRegistrado encontrado = tareaConsulta.Result;
                            if (encontrado == null || encontrado.ReferenciaOperacion != refRcsiA || string.IsNullOrWhiteSpace(encontrado.FolioComprobante))
                                throw new Exception("ObtenerPagoPorReferencia devolvió vacío o incompleto tras el COMMIT bajo RCSI.");

                            // Caso B: Cobro REAL (RegistrarPago) pausado en dbo.Membresias (ya tomó UPDLOCK en dbo.Miembros, aún antes del INSERT en Pagos)
                            DateTime fechaB = new DateTime(2026, 8, 10, 13, 5, 0);
                            ResumenCobro resB = rcsiClient.PrepararResumenCobro(idSocioRcsi, idPlanRcsi, fechaB);
                            string refRcsiB = CobroReferencia.GenerarNueva();
                            rcsiClient.RegistrarReferenciaPendiente(idSocioRcsi, refRcsiB);
                            long[] reconocidosB = Reconocidos(rcsiClient, idSocioRcsi);
                            Task<bool> tareaCobroB;
                            Task<PagoRegistrado> tareaVerif;
                            using (SqlConnection holdPlanConn = new SqlConnection(rcsiAdminConnectionString))
                            {
                                holdPlanConn.Open();
                                long spidHoldPlan = EjecutarEscalarLong(holdPlanConn, "SELECT CAST(@@SPID AS BIGINT);");
                                using (SqlTransaction txHold = holdPlanConn.BeginTransaction())
                                {
                                    using (SqlCommand cmdHold = new SqlCommand("SELECT id FROM dbo.Membresias WITH (XLOCK, ROWLOCK) WHERE id = @P;", holdPlanConn, txHold))
                                    {
                                        cmdHold.Parameters.AddWithValue("@P", idPlanRcsi);
                                        cmdHold.ExecuteScalar();
                                    }

                                    tareaCobroB = Task.Run(() => rcsiClient.RegistrarPago(
                                        idSocioRcsi, idPlanRcsi, fechaB, resB.PrecioPlan, refRcsiB, "Tarjeta", resB.CrearInstantaneaPlan(), reconocidosB));
                                    long spidCobroB = EsperarSpidBloqueadoPor(rcsiAdminConnectionString, spidHoldPlan, tareaCobroB, "RegistrarPago pausado en Membresias (con UPDLOCK en Miembros)");

                                    // VerificarPagoPendiente adquiere UPDLOCK en Miembros: debe esperar directamente a spidCobroB incluso antes del INSERT en Pagos
                                    tareaVerif = Task.Run(() => rcsiClient.VerificarPagoPendiente(idSocioRcsi, refRcsiB));
                                    EsperarSpidBloqueadoPor(rcsiAdminConnectionString, spidCobroB, tareaVerif, "VerificarPagoPendiente esperando UPDLOCK de RegistrarPago bajo RCSI");

                                    txHold.Commit();
                                }
                            }

                            if (!tareaCobroB.Wait(10000) || !tareaCobroB.Result)
                                throw new Exception("RegistrarPago real en Caso B RCSI no completó exitosamente.");
                            if (!tareaVerif.Wait(10000))
                                throw new Exception("VerificarPagoPendiente no completó tras COMMIT bajo RCSI.");

                            PagoRegistrado encontradoB = tareaVerif.Result;
                            if (encontradoB == null || encontradoB.ReferenciaOperacion != refRcsiB || encontradoB.MedioPago != "Tarjeta")
                                throw new Exception("VerificarPagoPendiente no devolvió el pago recién confirmado tras esperar el bloqueo del socio bajo RCSI.");
                        }
                    });

                    // SQL 15 (Menor #1 de #43): anulación concurrente con LOS TRES caminos REALES de cobro bajo RCSI (RegistrarPago, RegistrarPagoIdempotente, RegistrarPagoHistorial)
                    Ejecutar(resultados, "SQL Anulación RCSI (#43): los tres caminos reales de cobro (incluido RegistrarPagoHistorial) bloquean a AnularReferenciaPendiente por UPDLOCK en Miembros", () =>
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
                            string[] caminos = new[] { "RegistrarPago", "RegistrarPagoIdempotente", "RegistrarPagoHistorial" };
                            for (int i = 0; i < caminos.Length; i++)
                            {
                                string camino = caminos[i];
                                DateTime fechaCamino = new DateTime(2026, 8, 10, 13, 20 + i, 0);
                                ResumenCobro resumenCamino = rcsiClient.PrepararResumenCobro(idSocioRcsi, idPlanRcsi, fechaCamino);
                                string refC = CobroReferencia.GenerarNueva();
                                long[] reconocidosC = Reconocidos(rcsiClient, idSocioRcsi);
                                rcsiClient.RegistrarReferenciaPendiente(idSocioRcsi, refC);

                                Task tareaCobro;
                                Task<ResultadoAnulacionReferencia> tareaAnular;
                                using (SqlConnection holdPlanConn = new SqlConnection(rcsiAdminConnectionString))
                                {
                                    holdPlanConn.Open();
                                    long spidHoldPlan = EjecutarEscalarLong(holdPlanConn, "SELECT CAST(@@SPID AS BIGINT);");
                                    using (SqlTransaction txHold = holdPlanConn.BeginTransaction())
                                    {
                                        // Bloquea SOLO dbo.Membresias: el cobro real toma primero UPDLOCK en dbo.Miembros y se detiene
                                        // aquí ANTES de insertar en dbo.Pagos. Como ambos usan la misma sesión, Anular ya espera en la fila del
                                        // operador; el UPDLOCK de Miembros (el que serializa a dos puestos distintos) se comprueba aparte.
                                        using (SqlCommand cmdHold = new SqlCommand("SELECT id FROM dbo.Membresias WITH (XLOCK, ROWLOCK) WHERE id = @P;", holdPlanConn, txHold))
                                        {
                                            cmdHold.Parameters.AddWithValue("@P", idPlanRcsi);
                                            cmdHold.ExecuteScalar();
                                        }

                                        if (camino == "RegistrarPago")
                                        {
                                            tareaCobro = Task.Run(() =>
                                            {
                                                if (!rcsiClient.RegistrarPago(idSocioRcsi, idPlanRcsi, fechaCamino, resumenCamino.PrecioPlan, refC, "Efectivo", resumenCamino.CrearInstantaneaPlan(), reconocidosC))
                                                    throw new Exception("RegistrarPago devolvió false.");
                                            });
                                        }
                                        else if (camino == "RegistrarPagoIdempotente")
                                        {
                                            tareaCobro = Task.Run(() =>
                                            {
                                                ResultadoRegistroPago res = rcsiClient.RegistrarPagoIdempotente(
                                                    SolicitudCobro.CrearConfirmada(resumenCamino, "Tarjeta", refC));
                                                if (!res.Exitoso)
                                                    throw new Exception("RegistrarPagoIdempotente devolvió Exitoso=false.");
                                            });
                                        }
                                        else
                                        {
                                            tareaCobro = Task.Run(() =>
                                            {
                                                if (!rcsiClient.RegistrarPagoHistorial(idPlanRcsi, fechaCamino, resumenCamino.PrecioPlan, idSocioRcsi, refC, "Transferencia"))
                                                    throw new Exception("RegistrarPagoHistorial devolvió false.");
                                            });
                                        }

                                        long spidCobro = EsperarSpidBloqueadoPor(rcsiAdminConnectionString, spidHoldPlan, tareaCobro, camino + " pausado en Membresias bajo RCSI");
                                        ExigirSocioBloqueado(rcsiAdminConnectionString, idSocioRcsi, camino);

                                        tareaAnular = Task.Run(() => rcsiClient.AnularReferenciaPendiente(idSocioRcsi, refC, "Cambio a otro medio (" + camino + ")"));
                                        EsperarSpidBloqueadoPor(rcsiAdminConnectionString, spidCobro, tareaAnular, "AnularReferenciaPendiente esperando UPDLOCK de " + camino + " bajo RCSI");

                                        txHold.Commit();
                                    }
                                }

                                if (!tareaCobro.Wait(10000))
                                    throw new Exception(camino + " no terminó tras liberar el plan.");
                                if (!tareaAnular.Wait(10000))
                                    throw new Exception("AnularReferenciaPendiente no terminó tras COMMIT de " + camino + ".");

                                ResultadoAnulacionReferencia r = tareaAnular.Result;
                                if (r.Estado != EstadoAnulacionReferencia.YaRegistrado || r.PagoExistente == null || r.PagoExistente.ReferenciaOperacion != refC)
                                    throw new Exception("Con " + camino + " la anulación concurrente no detectó el cobro confirmado (estado " + r.Estado + ").");

                                using (SqlConnection c = new SqlConnection(rcsiAdminConnectionString))
                                {
                                    c.Open();
                                    long pagos = EjecutarEscalarLong(c, "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE ReferenciaOperacion = @Ref;", new SqlParameter("@Ref", refC));
                                    long anuladas = EjecutarEscalarLong(c, "SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas WHERE ReferenciaOperacion = @Ref;", new SqlParameter("@Ref", refC));
                                    if (pagos != 1 || anuladas != 0)
                                        throw new Exception("Estado inconsistente tras " + camino + " concurrente: pagos=" + pagos + ", anulaciones=" + anuladas + ".");
                                }
                            }
                        }
                    });

                    // SQL 16 (Menor #1 de #43): los tres caminos REALES de cobro concurrentes con una AnularReferenciaPendiente REAL en curso bajo RCSI
                    Ejecutar(resultados, "SQL Anulación RCSI (#43): con AnularReferenciaPendiente real en curso, los tres caminos de cobro esperan el COMMIT y se rechazan sin insertar pago", () =>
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
                            string[] caminos = new[] { "RegistrarPago", "RegistrarPagoIdempotente", "RegistrarPagoHistorial" };
                            for (int i = 0; i < caminos.Length; i++)
                            {
                                string camino = caminos[i];
                                DateTime fechaCamino = new DateTime(2026, 8, 10, 13, 30 + i, 0);
                                ResumenCobro resumenCamino = rcsiClient.PrepararResumenCobro(idSocioRcsi, idPlanRcsi, fechaCamino);
                                string refD = CobroReferencia.GenerarNueva();
                                rcsiClient.RegistrarReferenciaPendiente(idSocioRcsi, refD);

                                Task<ResultadoAnulacionReferencia> tareaAnular;
                                Task tareaCobro;
                                using (SqlConnection holdAuditConn = new SqlConnection(rcsiAdminConnectionString))
                                {
                                    holdAuditConn.Open();
                                    long spidHoldAudit = EjecutarEscalarLong(holdAuditConn, "SELECT CAST(@@SPID AS BIGINT);");
                                    using (SqlTransaction txHold = holdAuditConn.BeginTransaction())
                                    {
                                        // Bloquea SOLO dbo.AuditoriaOperaciones: AnularReferenciaPendiente real adquiere UPDLOCK en Miembros
                                        // e inserta en dbo.ReferenciasCobroAnuladas antes de pausarse esperando auditoría.
                                        using (SqlCommand cmdHold = new SqlCommand("SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WITH (TABLOCKX);", holdAuditConn, txHold))
                                        {
                                            cmdHold.ExecuteScalar();
                                        }

                                        tareaAnular = Task.Run(() => rcsiClient.AnularReferenciaPendiente(idSocioRcsi, refD, "Anulación real concurrente (" + camino + ")"));
                                        long spidAnular = EsperarSpidBloqueadoPor(rcsiAdminConnectionString, spidHoldAudit, tareaAnular, "AnularReferenciaPendiente pausada en AuditoriaOperaciones");
                                        ExigirSocioBloqueado(rcsiAdminConnectionString, idSocioRcsi, "AnularReferenciaPendiente");

                                        if (camino == "RegistrarPago")
                                        {
                                            tareaCobro = Task.Run(() => rcsiClient.RegistrarPago(
                                                idSocioRcsi, idPlanRcsi, fechaCamino, resumenCamino.PrecioPlan, refD, "Tarjeta", resumenCamino.CrearInstantaneaPlan()));
                                        }
                                        else if (camino == "RegistrarPagoIdempotente")
                                        {
                                            tareaCobro = Task.Run(() => rcsiClient.RegistrarPagoIdempotente(
                                                SolicitudCobro.CrearConfirmada(resumenCamino, "Tarjeta", refD)));
                                        }
                                        else
                                        {
                                            tareaCobro = Task.Run(() => rcsiClient.RegistrarPagoHistorial(
                                                idPlanRcsi, fechaCamino, resumenCamino.PrecioPlan, idSocioRcsi, refD, "Tarjeta"));
                                        }

                                        EsperarSpidBloqueadoPor(rcsiAdminConnectionString, spidAnular, tareaCobro, camino + " esperando a AnularReferenciaPendiente bajo RCSI");
                                        txHold.Commit();
                                    }
                                }

                                if (!tareaAnular.Wait(10000) || tareaAnular.Result.Estado != EstadoAnulacionReferencia.Anulada)
                                    throw new Exception("AnularReferenciaPendiente real no completó con estado Anulada (" + camino + ").");

                                Exception errorCobro = null;
                                try
                                {
                                    if (!tareaCobro.Wait(10000))
                                        throw new Exception(camino + " no terminó tras COMMIT de la anulación concurrente.");
                                }
                                catch (AggregateException agg)
                                {
                                    errorCobro = agg.GetBaseException();
                                }

                                if (!(errorCobro is ReferenciaCobroAnuladaException))
                                    throw new Exception(camino + " concurrente con anulación real en curso no lanzó ReferenciaCobroAnuladaException (" +
                                        (errorCobro == null ? "completó sin excepción" : errorCobro.GetType().Name + ": " + errorCobro.Message) + ").");

                                using (SqlConnection c = new SqlConnection(rcsiAdminConnectionString))
                                {
                                    c.Open();
                                    long pagos = EjecutarEscalarLong(c, "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE ReferenciaOperacion = @Ref;", new SqlParameter("@Ref", refD));
                                    long anuladas = EjecutarEscalarLong(c, "SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas WHERE ReferenciaOperacion = @Ref;", new SqlParameter("@Ref", refD));
                                    if (pagos != 0 || anuladas != 1)
                                        throw new Exception("Estado inconsistente tras " + camino + " concurrente con anulación: pagos=" + pagos + ", anulaciones=" + anuladas + ".");
                                }
                            }
                        }
                    });

                    // Emitidas hace más del margen en que otro puesto puede estar cobrando con ellas (#107).
                    Action<long> envejecerIntentos = id =>
                    {
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            EjecutarEscalarObj(conn, "UPDATE dbo.ReferenciasCobroEmitidas SET FechaEmisionUtc = DATEADD(MINUTE, -@M, SYSUTCDATETIME()) WHERE IdMiembro = @S;",
                                new SqlParameter("@M", AvisoCobroPrevio.MinutosEsperaReferencia + 1), new SqlParameter("@S", id));
                        }
                    };

                    // SQL 17 (Bloqueante #1 de #43 — secuencia REAL de PagoButWindow en WPF STA contra SQL en vivo)
                    Ejecutar(resultados, "SQL Bloqueante #1 (#43): PagoButWindow real recorre ResultadoIncierto -> clic anular -> EnCurso -> Anulada -> nuevo cobro con Tarjeta, y catch ReferenciaCobroAnuladaException desde EnCurso", () =>
                    {
                        EjecutarEnStaConDispatcher((registrarErrorNoControlado) =>
                        {
                            RegistroReferenciasCobroPendientes registroUi = new RegistroReferenciasCobroPendientes();
                            ControlReintentoCobro ctrlUi = new ControlReintentoCobro(registroUi);
                            DateTime fechaWin = new DateTime(2026, 8, 10, 15, 0, 0);
                            ResumenCobro resPrevio = miembrosRuntime.PrepararResumenCobro(idSocioAnticipado, idPlanQuincenal, fechaWin);

                            // 1) Preparar pendiente real en servidor (simula intento en efectivo revertido/incierto)
                            bool ep1;
                            string refWin1 = ctrlUi.ObtenerOReutilizarReferenciaUnicaPorSocio(
                                idSocioAnticipado, idPlanQuincenal, fechaWin, resPrevio.PrecioPlan, out ep1);
                            ctrlUi.GuardarContextoPendiente(
                                idSocioAnticipado, idPlanQuincenal, fechaWin, resPrevio.PrecioPlan, "Efectivo", resPrevio.CrearInstantaneaPlan());
                            miembrosRuntime.RegistrarReferenciaPendiente(idSocioAnticipado, refWin1);

                            List<string> mensajesMostrados = new List<string>();
                            PagoButWindow win = new PagoButWindow(
                                idSocioAnticipado,
                                ctrlUi,
                                () => new Miembro_Conexion(runtimeConnectionString),
                                () => new Membresias_conexion(runtimeConnectionString),
                                (msg, title, btn, img) =>
                                {
                                    mensajesMostrados.Add(title + ": " + msg);
                                    return btn == MessageBoxButton.YesNo ? MessageBoxResult.Yes : MessageBoxResult.OK;
                                });

                            if (win.Coordinador.EstadoActual != EstadoInterfazCobro.ResultadoIncierto ||
                                win.panelIncierto.Visibility != Visibility.Visible ||
                                !win.btnAnularPendiente.IsEnabled ||
                                win.cmbMedioPago.IsEnabled ||
                                win.btnRevisarResumen.IsEnabled)
                            {
                                throw new Exception("Al abrir con pendiente, PagoButWindow no quedó en ResultadoIncierto con anulación habilitada y edición bloqueada.");
                            }

                            // 2) Pulsar «Anular cobro pendiente» -> pasa síncronamente a EnCurso antes del await
                            win.btnAnularPendiente.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                            if (!win.CobroEnCurso ||
                                win.Coordinador.EstadoActual != EstadoInterfazCobro.EnCurso ||
                                win.pbGuardando.Visibility != Visibility.Visible ||
                                win.btnAnularPendiente.IsEnabled ||
                                win.cmbMedioPago.IsEnabled)
                            {
                                throw new Exception("Tras pulsar «Anular cobro pendiente», PagoButWindow no entró a EnCurso con controles bloqueados.");
                            }

                            // 3) Esperar confirmación del servidor en el Dispatcher real
                            EsperarFinCobroEnDispatcher(win, 15000);

                            if (win.CobroEnCurso ||
                                win.Coordinador.EstadoActual != EstadoInterfazCobro.Seleccion ||
                                win.panelIncierto.Visibility != Visibility.Collapsed ||
                                win.panelSeleccion.Visibility != Visibility.Visible ||
                                !win.cmbMembresias.IsEnabled ||
                                !win.cmbMedioPago.IsEnabled ||
                                !win.datePickerPago.IsEnabled ||
                                !win.btnRevisarResumen.IsEnabled ||
                                win.cmbMedioPago.SelectedIndex != -1)
                            {
                                throw new Exception("Tras anulación confirmada en servidor, PagoButWindow quedó bloqueada (Estado=" +
                                    win.Coordinador.EstadoActual + ", CobroEnCurso=" + win.CobroEnCurso +
                                    ", panelIncierto=" + win.panelIncierto.Visibility + ", cmbMedioPago.IsEnabled=" + win.cmbMedioPago.IsEnabled +
                                    ", Mensaje=" + win.Coordinador.MensajeEstado + ").");
                            }

                            // 3b) La anulación de la referencia original quedó persistida en SQL (para este socio y sin pago)
                            using (SqlConnection connVerif = new SqlConnection(adminConnectionString))
                            {
                                connVerif.Open();
                                long anulacionesRef1 = EjecutarEscalarLong(connVerif,
                                    "SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas WHERE ReferenciaOperacion = @Ref AND IdMiembro = @IdMiembro;",
                                    new SqlParameter("@Ref", SqlDbType.NVarChar, 64) { Value = refWin1 },
                                    new SqlParameter("@IdMiembro", SqlDbType.BigInt) { Value = idSocioAnticipado });
                                long anulacionesRef1Total = EjecutarEscalarLong(connVerif,
                                    "SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas WHERE ReferenciaOperacion = @Ref;",
                                    new SqlParameter("@Ref", SqlDbType.NVarChar, 64) { Value = refWin1 });
                                long pagosRef1 = EjecutarEscalarLong(connVerif,
                                    "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE ReferenciaOperacion = @Ref;",
                                    new SqlParameter("@Ref", SqlDbType.NVarChar, 64) { Value = refWin1 });
                                if (anulacionesRef1 != 1 || anulacionesRef1Total != 1 || pagosRef1 != 0)
                                {
                                    throw new Exception("La ventana pasó a Selección pero SQL no refleja la anulación de la referencia original " + refWin1 +
                                        " (anulacionesSocio=" + anulacionesRef1 + ", anulacionesTotal=" + anulacionesRef1Total + ", pagos=" + pagosRef1 + ").");
                                }
                            }

                            // 4) Cobro nuevo con Tarjeta desde la misma ventana ya desbloqueada
                            List<Membresias_agregar> planesCombo = win.cmbMembresias.ItemsSource as List<Membresias_agregar>;
                            if (planesCombo == null || planesCombo.Count == 0)
                                throw new Exception("cmbMembresias quedó vacío tras anular.");
                            win.cmbMembresias.SelectedItem = planesCombo.Find(p => p.id == idPlanQuincenal);
                            win.cmbMedioPago.SelectedItem = "Tarjeta";
                            win.datePickerPago.SelectedDate = fechaWin;
                            envejecerIntentos(idSocioAnticipado); // los que dejaron sin resolver los casos anteriores

                            win.btnRevisarResumen.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                            if (win.Coordinador.EstadoActual != EstadoInterfazCobro.Resumen || !win.btnConfirmarCobro.IsEnabled)
                                throw new Exception("Tras anular no permitió preparar resumen para nuevo cobro con Tarjeta (Estado=" + win.Coordinador.EstadoActual + ").");

                            win.btnConfirmarCobro.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                            if (!win.CobroEnCurso || win.Coordinador.EstadoActual != EstadoInterfazCobro.EnCurso)
                                throw new Exception("El nuevo cobro con Tarjeta no pasó a EnCurso.");

                            EsperarFinCobroEnDispatcher(win, 15000);
                            // El socio ya tiene cobros de esta misma suite: al confirmar se avisa (#107) y el operador lo reconoce.
                            if (win.panelCobroPrevio.Visibility != Visibility.Visible)
                                throw new Exception("El cobro reciente del socio no se avisó al confirmar.");
                            win.btnCobroPrevioContinuar.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                            EsperarFinCobroEnDispatcher(win, 15000);
                            win.btnConfirmarCobro.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                            EsperarFinCobroEnDispatcher(win, 15000);
                            if (win.CobroEnCurso ||
                                win.Coordinador.EstadoActual != EstadoInterfazCobro.Confirmado ||
                                win.Coordinador.ComprobanteConfirmado == null ||
                                win.Coordinador.ComprobanteConfirmado.MedioPago != "Tarjeta" ||
                                win.Coordinador.ComprobanteConfirmado.ReferenciaOperacion == refWin1)
                            {
                                throw new Exception("El nuevo cobro con Tarjeta tras anular no se confirmó correctamente (Estado=" +
                                    win.Coordinador.EstadoActual + ", Mensaje=" + win.Coordinador.MensajeEstado + ").");
                            }

                            // 5) Secuencia real del catch (ReferenciaCobroAnuladaException) desde EnCurso en PagoButWindow
                            RegistroReferenciasCobroPendientes reg2 = new RegistroReferenciasCobroPendientes();
                            ControlReintentoCobro ctrl2 = new ControlReintentoCobro(reg2);
                            DateTime fechaWin2 = new DateTime(2026, 8, 10, 15, 10, 0);
                            ResumenCobro res2 = miembrosRuntime.PrepararResumenCobro(idSocioNuevo, idPlanMensual, fechaWin2);
                            bool ep2;
                            string refAnuladaExterna = ctrl2.ObtenerOReutilizarReferenciaUnicaPorSocio(
                                idSocioNuevo, idPlanMensual, fechaWin2, res2.PrecioPlan, out ep2);
                            ctrl2.GuardarContextoPendiente(
                                idSocioNuevo, idPlanMensual, fechaWin2, res2.PrecioPlan, "Efectivo", res2.CrearInstantaneaPlan());
                            miembrosRuntime.RegistrarReferenciaPendiente(idSocioNuevo, refAnuladaExterna);
                            // Otro puesto o sesión anula esa referencia en el servidor antes de que esta ventana reintente
                            miembrosRuntime.AnularReferenciaPendiente(idSocioNuevo, refAnuladaExterna, "Anulada desde otro puesto");

                            PagoButWindow win2 = new PagoButWindow(
                                idSocioNuevo,
                                ctrl2,
                                () => new Miembro_Conexion(runtimeConnectionString),
                                () => new Membresias_conexion(runtimeConnectionString),
                                (msg, title, btn, img) => MessageBoxResult.OK);

                            // Verificar primero (no existe en Pagos -> habilita Reintentar con misma referencia)
                            win2.btnVerificarCobro.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                            EsperarFinCobroEnDispatcher(win2, 15000);
                            if (!win2.Coordinador.PuedeReintentarMismaReferencia || !win2.btnReintentarMismaRef.IsEnabled)
                                throw new Exception("Tras verificar no encontrado debía habilitar btnReintentarMismaRef.");

                            // Reintentar -> EnCurso -> SQL lanza ReferenciaCobroAnuladaException -> catch llama RegistrarAnulacion desde EnCurso
                            win2.btnReintentarMismaRef.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                            if (!win2.CobroEnCurso || win2.Coordinador.EstadoActual != EstadoInterfazCobro.EnCurso)
                                throw new Exception("El reintento con referencia anulada debía pasar primero a EnCurso.");

                            EsperarFinCobroEnDispatcher(win2, 15000);
                            // Pendiente preparada a mano, sin los cobros anteriores del socio reconocidos (#107): se reconocen y se reintenta.
                            if (win2.Coordinador.AvisoCobroPrevio == null)
                                throw new Exception("Al reintentar no se avisó de los cobros anteriores del socio.");
                            envejecerIntentos(idSocioNuevo);
                            for (int i = 0; i < 2 && win2.Coordinador.AvisoCobroPrevio != null; i++)
                            {
                                win2.btnCobroPrevioContinuar.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                                EsperarFinCobroEnDispatcher(win2, 15000);
                            }
                            win2.btnReintentarMismaRef.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                            EsperarFinCobroEnDispatcher(win2, 15000);
                            ClaveOperacionCobro cTmp;
                            string rTmp;
                            if (win2.CobroEnCurso ||
                                win2.Coordinador.EstadoActual != EstadoInterfazCobro.Seleccion ||
                                !win2.cmbMedioPago.IsEnabled ||
                                !win2.btnRevisarResumen.IsEnabled ||
                                ctrl2.TryObtenerPendientePorSocio(idSocioNuevo, out cTmp, out rTmp))
                            {
                                throw new Exception("Tras catch ReferenciaCobroAnuladaException desde EnCurso la ventana no volvió a Selección limpia (Estado=" +
                                    win2.Coordinador.EstadoActual + ", CobroEnCurso=" + win2.CobroEnCurso + ").");
                            }
                        });
                    });

                    // SQL 18 (Bloqueante #2 de #43): anulación con Pagos.IdMiembro NULL (dos socios dados de baja)
                    Ejecutar(resultados, "SQL Bloqueante #2 (#43): anulación con Pagos.IdMiembro NULL valida auditoría COBRO_PLAN y rechaza conflicto entre dos socios dados de baja", () =>
                    {
                        long idSocioBajaA;
                        long idSocioBajaB;
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            idSocioBajaA = EjecutarEscalarLong(conn,
                                "INSERT INTO dbo.Miembros (nombre, telefono, direccion, edad, estado, fechaRegistro) OUTPUT INSERTED.id VALUES (N'Socio Baja A #43', N'5559001', N'Dir A', 30, N'Sin Membresía', '2026-01-10');");
                            idSocioBajaB = EjecutarEscalarLong(conn,
                                "INSERT INTO dbo.Miembros (nombre, telefono, direccion, edad, estado, fechaRegistro) OUTPUT INSERTED.id VALUES (N'Socio Baja B #43', N'5559002', N'Dir B', 32, N'Sin Membresía', '2026-01-11');");
                        }

                        DateTime fechaBaja = new DateTime(2026, 8, 10, 16, 0, 0);
                        ResumenCobro resA = miembrosRuntime.PrepararResumenCobro(idSocioBajaA, idPlanQuincenal, fechaBaja);
                        string refBajaA = CobroReferencia.GenerarNueva();
                        ResultadoRegistroPago pagoA = miembrosRuntime.RegistrarPagoIdempotente(
                            SolicitudCobro.CrearConfirmada(resA, "Efectivo", refBajaA));
                        if (!pagoA.Exitoso)
                            throw new Exception("No se pudo registrar pago para Socio Baja A.");

                        // También registrar un segundo pago para probar auditoría contradictoria al final
                        ResumenCobro resA2 = miembrosRuntime.PrepararResumenCobro(idSocioBajaA, idPlanQuincenal, fechaBaja.AddMinutes(1));
                        string refBajaA2 = CobroReferencia.GenerarNueva();
                        ResultadoRegistroPago pagoA2 = miembrosRuntime.RegistrarPagoIdempotente(
                            SolicitudCobro.CrearConfirmada(resA2, "Tarjeta", refBajaA2));
                        if (!pagoA2.Exitoso)
                            throw new Exception("No se pudo registrar segundo pago para Socio Baja A.");

                        // Dar de baja a AMBOS socios (Pagos.IdMiembro queda NULL y ninguno existe en dbo.Miembros)
                        using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                        {
                            if (!miembrosRuntime.EliminarUsuario(idSocioBajaA) || !miembrosRuntime.EliminarUsuario(idSocioBajaB))
                                throw new Exception("No se pudo dar de baja a ambos socios de prueba.");
                        }

                        // 1) Socio B (también dado de baja) pide anular refBajaA -> DEBE ser Conflicto (NO devolver comprobante de A)
                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.AnularReferenciaPendiente(idSocioBajaB, refBajaA, "Intento desde socio B dado de baja"));

                        // 2) Socio activo tampoco puede recibir el comprobante huérfano de A
                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.AnularReferenciaPendiente(idSocioNuevo, refBajaA, "Intento desde socio activo"));

                        // 3) Socio A (titular original demostrado por auditoría COBRO_PLAN EXITOSO) sí recibe YaRegistrado con su comprobante
                        ResultadoAnulacionReferencia propioA = miembrosRuntime.AnularReferenciaPendiente(idSocioBajaA, refBajaA, "Consulta desde socio A dado de baja");
                        if (propioA.Estado != EstadoAnulacionReferencia.YaRegistrado ||
                            propioA.PagoExistente == null ||
                            propioA.PagoExistente.Id != pagoA.IdPago ||
                            propioA.Comprobante == null ||
                            propioA.Comprobante.Folio != pagoA.FolioComprobante)
                        {
                            throw new Exception("Socio A dado de baja no recuperó su propio comprobante verificado por auditoría.");
                        }

                        // 4) Un evento COBRO_PLAN con resultado ERROR atribuido a B no engaña la verificación
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            using (SqlCommand cmdErr = new SqlCommand(@"
                                INSERT INTO dbo.AuditoriaOperaciones (operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, detalle, resultado, trimestre)
                                VALUES (@Op, N'recep.sql.comp', N'recepcion', N'COBRO', N'COBRO_PLAN', N'Pago', @PagoId, @Det, N'ERROR', N'2026-Q3');", conn))
                            {
                                cmdErr.Parameters.AddWithValue("@Op", recepcionOperadorId);
                                cmdErr.Parameters.AddWithValue("@PagoId", pagoA.IdPago);
                                cmdErr.Parameters.AddWithValue("@Det", "SocioId=" + idSocioBajaB + "; falso error");
                                cmdErr.ExecuteNonQuery();
                            }
                        }

                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.AnularReferenciaPendiente(idSocioBajaB, refBajaA, "Auditoría ERROR no otorga titularidad"));

                        // #35: ese evento ERROR contradice la auditoría del pago de A, así que tampoco A puede probar ya
                        // la titularidad por auditoría: falla cerrado sin anular ni mostrar el comprobante ni recuperar el pago.
                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.AnularReferenciaPendiente(idSocioBajaA, refBajaA, "Auditoría contradictoria (ERROR) sobre el pago de A"));
                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.RegistrarPagoIdempotente(SolicitudCobro.CrearConfirmada(resA, "Efectivo", refBajaA)));

                        // 5) Auditoría EXITOSO contradictoria sobre pagoA2 -> fail-closed para ambos
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            using (SqlCommand cmdDup = new SqlCommand(@"
                                INSERT INTO dbo.AuditoriaOperaciones (operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, detalle, resultado, trimestre)
                                VALUES (@Op, N'recep.sql.comp', N'recepcion', N'COBRO', N'COBRO_PLAN', N'Pago', @PagoId, @Det, N'EXITOSO', N'2026-Q3');", conn))
                            {
                                cmdDup.Parameters.AddWithValue("@Op", recepcionOperadorId);
                                cmdDup.Parameters.AddWithValue("@PagoId", pagoA2.IdPago);
                                cmdDup.Parameters.AddWithValue("@Det", "SocioId=" + idSocioBajaB + "; contradictorio");
                                cmdDup.ExecuteNonQuery();
                            }
                        }

                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.AnularReferenciaPendiente(idSocioBajaB, refBajaA2, "Auditoría contradictoria B"));
                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.AnularReferenciaPendiente(idSocioBajaA, refBajaA2, "Auditoría contradictoria A"));

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long anuladas = EjecutarEscalarLong(conn,
                                "SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas WHERE ReferenciaOperacion IN (@R1, @R2);",
                                new SqlParameter("@R1", refBajaA), new SqlParameter("@R2", refBajaA2));
                            if (anuladas != 0)
                                throw new Exception("No debía registrarse ninguna anulación para pagos ya confirmados.");
                        }
                    });

                    // SQL 19 (Bloqueante #3 de #43): anular referencia pendiente con id de otro socio se rechaza sin afectar reintento legítimo de A
                    Ejecutar(resultados, "SQL Bloqueante #3 (#43): anulación cruzada de referencia pendiente de A con id de B se rechaza sin afectar el reintento legítimo de A", () =>
                    {
                        DateTime fechaCross = new DateTime(2026, 8, 10, 16, 30, 0);
                        ResumenCobro resumenA = miembrosRuntime.PrepararResumenCobro(idSocioNuevo, idPlanQuincenal, fechaCross);

                        // Caso 1: Referencia emitida en servidor para socio A (idSocioNuevo)
                        string refPendA = CobroReferencia.GenerarNueva();
                        miembrosRuntime.RegistrarReferenciaPendiente(idSocioNuevo, refPendA);

                        // Socio B (idSocioAnticipado) intenta anular refPendA -> DEBE rechazarse con ConflictoReferenciaOperacionException
                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.AnularReferenciaPendiente(idSocioAnticipado, refPendA, "Anulación cruzada con id de socio B"));

                        // Referencia nunca emitida en servidor tampoco puede ser anulada por B
                        string refSinEmitir = CobroReferencia.GenerarNueva();
                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.AnularReferenciaPendiente(idSocioAnticipado, refSinEmitir, "Anulación de referencia no emitida"));

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long anulCruzada = EjecutarEscalarLong(conn,
                                "SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas WHERE ReferenciaOperacion IN (@R1, @R2);",
                                new SqlParameter("@R1", refPendA), new SqlParameter("@R2", refSinEmitir));
                            long auditCruzada = EjecutarEscalarLong(conn,
                                "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'COBRO_ANULAR_REFERENCIA' AND (detalle LIKE N'%' + @R1 + N'%' OR detalle LIKE N'%' + @R2 + N'%');",
                                new SqlParameter("@R1", refPendA), new SqlParameter("@R2", refSinEmitir));
                            if (anulCruzada != 0 || auditCruzada != 0)
                                throw new Exception("La anulación cruzada dejó fila en ReferenciasCobroAnuladas (" + anulCruzada + ") o auditoría (" + auditCruzada + ").");
                        }

                        // El reintento legítimo de socio A con refPendA sigue funcionando sin quedar bloqueado
                        ResultadoRegistroPago cobroLegitimoA = miembrosRuntime.RegistrarPagoIdempotente(
                            SolicitudCobro.CrearConfirmada(resumenA, "Efectivo", refPendA));
                        if (!cobroLegitimoA.Exitoso || cobroLegitimoA.Pago.IdMiembro != idSocioNuevo || cobroLegitimoA.ReferenciaOperacion != refPendA)
                            throw new Exception("El reintento legítimo de socio A tras el rechazo de anulación cruzada falló.");

                        // Caso 2: Intento de cobro de A que se revierte (p. ej. instantánea desactualizada -> PlanModificadoDuranteCobroException):
                        // la titularidad ya quedó registrada fuera de la transacción revertida
                        string refRevertidaA = CobroReferencia.GenerarNueva();
                        InstantaneaPlanMostrado snapDesactualizado = new InstantaneaPlanMostrado("Plan Quincenal Comp", 999.00m, 20, "Días");
                        AssertLanza<PlanModificadoDuranteCobroException>(() =>
                            miembrosRuntime.RegistrarPago(idSocioNuevo, idPlanQuincenal, fechaCross.AddMinutes(5), 999.00m, refRevertidaA, "Tarjeta", snapDesactualizado, Reconocidos(miembrosRuntime, idSocioNuevo)));

                        // B intenta anular o cobrar usando refRevertidaA -> ambos rechazados por titularidad
                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.AnularReferenciaPendiente(idSocioAnticipado, refRevertidaA, "Anulación cruzada tras intento revertido"));
                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.RegistrarPago(idSocioAnticipado, idPlanQuincenal, fechaCross.AddMinutes(5), 250.00m, refRevertidaA, "Tarjeta", resumenA.CrearInstantaneaPlan()));

                        // Socio A (titular) SÍ puede anular su propia referencia revertida y la auditoría se atribuye a A
                        ResultadoAnulacionReferencia anulA = miembrosRuntime.AnularReferenciaPendiente(idSocioNuevo, refRevertidaA, "Anulación legítima del socio titular A");
                        if (anulA.Estado != EstadoAnulacionReferencia.Anulada || !anulA.IdAnulacion.HasValue)
                            throw new Exception("El socio titular A no pudo anular su propia referencia revertida.");

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            long auditA = EjecutarEscalarLong(conn,
                                "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'COBRO_ANULAR_REFERENCIA' AND entidadId = @Id AND detalle LIKE @Patron;",
                                new SqlParameter("@Id", anulA.IdAnulacion.Value),
                                new SqlParameter("@Patron", "SocioId=" + idSocioNuevo + "; Ref=" + refRevertidaA));
                            if (auditA != 1)
                                throw new Exception("La auditoría de anulación legítima de A no se atribuyó a SocioId=" + idSocioNuevo + ".");
                        }
                    });

                    // SQL 20 (#69 punto 2): una emisión previa atribuida a otro socio B en ReferenciasCobroEmitidas
                    // nunca bloquea el reintento legítimo del socio A que realmente pagó esa referencia (Pagos prevalece).
                    Ejecutar(resultados, "SQL (#69 punto 2): reintento de A recupera su pago aunque exista una emisión histórica contradictoria a nombre de B", () =>
                    {
                        DateTime fecha69 = new DateTime(2026, 8, 10, 17, 0, 0);
                        ResumenCobro resumen69 = miembrosRuntime.PrepararResumenCobro(idSocioNuevo, idPlanQuincenal, fecha69);
                        string refContrad69 = CobroReferencia.GenerarNueva();
                        ResultadoRegistroPago pago69 = miembrosRuntime.RegistrarPagoIdempotente(
                            SolicitudCobro.CrearConfirmada(resumen69, "Efectivo", refContrad69));
                        if (!pago69.Exitoso)
                            throw new Exception("No se pudo registrar el pago base para la prueba #69 punto 2.");

                        // Simular emisión errónea atribuida a socio B (como la que dejaba el backfill anterior de 007)
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            using (SqlCommand cmdFix = new SqlCommand(
                                "UPDATE dbo.ReferenciasCobroEmitidas SET IdMiembro = @SocioB WHERE ReferenciaOperacion = @Ref;",
                                conn))
                            {
                                cmdFix.Parameters.AddWithValue("@SocioB", idSocioAnticipado);
                                cmdFix.Parameters.AddWithValue("@Ref", refContrad69);
                                if (cmdFix.ExecuteNonQuery() != 1)
                                    throw new Exception("No se pudo preparar la emisión contradictoria en ReferenciasCobroEmitidas.");
                            }
                        }

                        // A debe poder reintentar y recuperar su pago sin ser rechazado antes de consultar dbo.Pagos
                        ResultadoRegistroPago reintento69 = miembrosRuntime.RegistrarPagoIdempotente(
                            SolicitudCobro.CrearConfirmada(resumen69, "Efectivo", refContrad69));
                        if (!reintento69.Exitoso || !reintento69.FueReintentoIdempotente || reintento69.IdPago != pago69.IdPago)
                            throw new Exception("El reintento de A falló o no recuperó el pago existente ante emisión contradictoria a nombre de B.");

                        miembrosRuntime.RegistrarReferenciaPendiente(idSocioNuevo, refContrad69);

                        // B sigue rechazado por titularidad real del pago (tanto en reintento como en emisión y anulación)
                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.RegistrarPagoIdempotente(new SolicitudCobro(idSocioAnticipado, idPlanQuincenal, refContrad69, fecha69, 250.00m)));
                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.RegistrarReferenciaPendiente(idSocioAnticipado, refContrad69));
                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.AnularReferenciaPendiente(idSocioAnticipado, refContrad69, "Intento cruzado con emisión contradictoria"));
                    });

                    Func<string, long> crearSocio = nombre =>
                    {
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            return EjecutarEscalarLong(conn,
                                "INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro) OUTPUT INSERTED.id VALUES (@N, N'Sin Membresía', '2026-01-12');",
                                new SqlParameter("@N", nombre));
                        }
                    };
                    Action<long> darDeBaja = id =>
                    {
                        using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                        {
                            if (!miembrosRuntime.EliminarUsuario(id))
                                throw new Exception("No se pudo dar de baja al socio " + id + ".");
                        }
                    };
                    Action<long, string> agregarEventoCobro = (idPago, resultado) =>
                    {
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            if (EjecutarEscalarLong(conn, @"
                                INSERT INTO dbo.AuditoriaOperaciones (operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, detalle, resultado, trimestre)
                                OUTPUT INSERTED.id
                                SELECT TOP (1) operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, detalle, @R, trimestre
                                FROM dbo.AuditoriaOperaciones WHERE operacion = N'COBRO_PLAN' AND entidad = N'Pago' AND entidadId = @Id AND resultado = N'EXITOSO';",
                                new SqlParameter("@R", resultado), new SqlParameter("@Id", idPago)) <= 0)
                                throw new Exception("No se pudo preparar el evento COBRO_PLAN " + resultado + ".");
                        }
                    };

                    // SQL (#100): con el login restringido de la aplicación, «Eliminar» ve el cobro iniciado por recepción
                    Ejecutar(resultados, "SQL (#100): no se elimina a un socio con un cobro sin resolver; tras anularlo, sí", () =>
                    {
                        long idPendiente = crearSocio("Socio Cobro Pendiente");
                        string refPendiente = miembrosRuntime.RegistrarReferenciaPendiente(idPendiente, CobroReferencia.GenerarNueva());
                        AssertLanza<SocioNoEliminableException>(() => darDeBaja(idPendiente));
                        miembrosRuntime.AnularReferenciaPendiente(idPendiente, refPendiente, "Prueba de baja");
                        darDeBaja(idPendiente);
                    });

                    // SQL 21 (#35 r1): Core y SQL comparan igual una referencia con espacios internos repetidos
                    Ejecutar(resultados, "SQL (#35): una referencia con espacios repetidos se recupera igual en Core y en los procedimientos tras la baja del socio", () =>
                    {
                        long idSocioEsp = crearSocio("Socio Espacios");
                        string refEsp = "OP  CAJA" + (char)0x00A0 + (char)0x2003 + "7   " + Guid.NewGuid().ToString("N").Substring(0, 8);
                        ResumenCobro resumenEsp = miembrosRuntime.PrepararResumenCobro(idSocioEsp, idPlanQuincenal, new DateTime(2026, 8, 10, 17, 10, 0));
                        SolicitudCobro solEsp = SolicitudCobro.CrearConfirmada(resumenEsp, "Efectivo", refEsp);
                        ResultadoRegistroPago pagoEsp = miembrosRuntime.RegistrarPagoIdempotente(solEsp);
                        if (!pagoEsp.Exitoso)
                            throw new Exception("No se registró el pago con espacios repetidos.");
                        darDeBaja(idSocioEsp);

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            string guardada = (string)EjecutarEscalarObj(conn, "SELECT ReferenciaOperacion FROM dbo.Pagos WHERE id = @Id;", new SqlParameter("@Id", pagoEsp.IdPago));
                            string detalle = (string)EjecutarEscalarObj(conn, "SELECT detalle FROM dbo.AuditoriaOperaciones WHERE operacion = N'COBRO_PLAN' AND entidadId = @Id;", new SqlParameter("@Id", pagoEsp.IdPago));
                            if (guardada != refEsp || detalle.Contains(refEsp))
                                throw new Exception("La prueba no reproduce la diferencia de espacios entre Pagos y auditoría.");

                            // Paridad de la regla para cada espacio Unicode que CobroReferencia.Normalizar deja pasar.
                            for (int c = 1; c <= 0xFFFF; c++)
                            {
                                if (!char.IsWhiteSpace((char)c) || char.IsControl((char)c))
                                    continue;
                                string muestra = "A" + (char)c + (char)c + " B" + (char)c + "c";
                                string enSql = (string)EjecutarEscalarObj(conn, "SELECT dbo.fn_ReferenciaCobro_Canonica(@R);", new SqlParameter("@R", SqlDbType.NVarChar, 64) { Value = muestra });
                                if (enSql != "A B c" || AuditoriaSanitizador.ColapsarEspacios(muestra) != enSql)
                                    throw new Exception("Core y SQL difieren para U+" + c.ToString("X4") + ": '" + enSql + "'.");
                            }
                        }

                        // RegistrarPagoIdempotente y RegistrarReferenciaPendiente pasan por usp_ReferenciaCobro_Emitir (antes: 50075).
                        ResultadoRegistroPago reintentoEsp = miembrosRuntime.RegistrarPagoIdempotente(solEsp);
                        if (!reintentoEsp.Exitoso || !reintentoEsp.FueReintentoIdempotente || reintentoEsp.IdPago != pagoEsp.IdPago)
                            throw new Exception("El titular no recuperó su pago con espacios repetidos.");
                        miembrosRuntime.RegistrarReferenciaPendiente(idSocioEsp, refEsp);
                        ResultadoAnulacionReferencia anulEsp = miembrosRuntime.AnularReferenciaPendiente(idSocioEsp, refEsp, "Consulta del titular");
                        PagoRegistrado verifEsp = miembrosRuntime.VerificarPagoPendiente(idSocioEsp, refEsp);
                        if (anulEsp.Estado != EstadoAnulacionReferencia.YaRegistrado || verifEsp == null || verifEsp.Id != pagoEsp.IdPago)
                            throw new Exception("Anular o verificar no reconoció el pago del titular con espacios repetidos.");
                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.RegistrarReferenciaPendiente(idSocioEsp + 100000, refEsp));
                    });

                    // SQL 22 (#35 r1): VerificarPagoPendiente aplica la misma titularidad que el reintento y la anulación
                    Ejecutar(resultados, "SQL (#35): VerificarPagoPendiente solo devuelve el pago a su titular y falla con auditoría contradictoria", () =>
                    {
                        long idTitular = crearSocio("Socio Verificar");
                        string refVerif = CobroReferencia.GenerarNueva();
                        ResumenCobro resumenVerif = miembrosRuntime.PrepararResumenCobro(idTitular, idPlanQuincenal, new DateTime(2026, 8, 10, 17, 20, 0));
                        ResultadoRegistroPago pagoVerif = miembrosRuntime.RegistrarPagoIdempotente(SolicitudCobro.CrearConfirmada(resumenVerif, "Efectivo", refVerif));

                        if (miembrosRuntime.VerificarPagoPendiente(idTitular, refVerif).Id != pagoVerif.IdPago)
                            throw new Exception("El titular activo no recibió su pago.");
                        AssertLanza<ConflictoReferenciaOperacionException>(() => miembrosRuntime.VerificarPagoPendiente(idSocioNuevo, refVerif));

                        darDeBaja(idTitular);
                        if (miembrosRuntime.VerificarPagoPendiente(idTitular, refVerif).Id != pagoVerif.IdPago)
                            throw new Exception("El titular dado de baja no recibió su pago.");
                        AssertLanza<ConflictoReferenciaOperacionException>(() => miembrosRuntime.VerificarPagoPendiente(idSocioNuevo, refVerif));
                        AssertLanza<ConflictoReferenciaOperacionException>(() => miembrosRuntime.VerificarPagoPendiente(idTitular + 100000, refVerif));

                        agregarEventoCobro(pagoVerif.IdPago, "ERROR");
                        AssertLanza<ConflictoReferenciaOperacionException>(() => miembrosRuntime.VerificarPagoPendiente(idTitular, refVerif));

                        if (miembrosRuntime.VerificarPagoPendiente(idTitular, CobroReferencia.GenerarNueva()) != null)
                            throw new Exception("Una referencia sin pago debe devolver null, no conflicto.");
                    });

                    // SQL 23 (#35 r1): la ventana real no muestra el comprobante de un pago ajeno o con auditoría contradictoria
                    Ejecutar(resultados, "SQL (#35): PagoButWindow real no muestra comprobante ajeno ni con auditoría contradictoria al verificar o reintentar", () =>
                    {
                        EjecutarEnStaConDispatcher((registrarErrorNoControlado) =>
                        {
                            DateTime fechaUi = new DateTime(2026, 8, 10, 17, 30, 0);
                            List<string> mensajes = new List<string>();
                            Func<long, ControlReintentoCobro, PagoButWindow> abrir = (idSocio, ctrl) => new PagoButWindow(
                                idSocio,
                                ctrl,
                                () => new Miembro_Conexion(runtimeConnectionString),
                                () => new Membresias_conexion(runtimeConnectionString),
                                (msg, title, btn, img) => { mensajes.Add(title); return MessageBoxResult.OK; });
                            Func<ControlReintentoCobro, ResumenCobro, string> dejarPendiente = (ctrl, resumen) =>
                            {
                                bool eraPendiente;
                                string referencia = ctrl.ObtenerOReutilizarReferenciaUnicaPorSocio(resumen.IdMiembro, resumen.IdMembresia, fechaUi, resumen.PrecioPlan, out eraPendiente);
                                ctrl.GuardarContextoPendiente(resumen.IdMiembro, resumen.IdMembresia, fechaUi, resumen.PrecioPlan, "Efectivo", resumen.CrearInstantaneaPlan());
                                return referencia;
                            };
                            Action<PagoButWindow, ControlReintentoCobro, long, string> exigirConflicto = (win, ctrl, idSocio, caso) =>
                            {
                                EsperarFinCobroEnDispatcher(win, 15000);
                                ClaveOperacionCobro clave;
                                string referencia;
                                if (win.CobroEnCurso || win.Coordinador.ComprobanteConfirmado != null ||
                                    win.Coordinador.EstadoActual != EstadoInterfazCobro.Seleccion ||
                                    win.panelConfirmado.Visibility == Visibility.Visible ||
                                    ctrl.TryObtenerPendientePorSocio(idSocio, out clave, out referencia) ||
                                    mensajes.Count != 1 || mensajes[0] != "Conflicto de operación")
                                {
                                    throw new Exception(caso + ": se esperaba conflicto sin comprobante (Estado=" + win.Coordinador.EstadoActual +
                                        ", Mensajes=" + string.Join(",", mensajes) + ", Detalle=" + win.Coordinador.MensajeEstado + ").");
                                }
                                mensajes.Clear();
                            };

                            // a) «Verificar» sobre el pago de un socio dado de baja con EXITOSO + ERROR
                            long idTitular = crearSocio("Socio Ventana Contradictoria");
                            ControlReintentoCobro ctrlA = new ControlReintentoCobro(new RegistroReferenciasCobroPendientes());
                            ResumenCobro resumenA = miembrosRuntime.PrepararResumenCobro(idTitular, idPlanQuincenal, fechaUi);
                            string refA = dejarPendiente(ctrlA, resumenA);
                            ResultadoRegistroPago pagoA = miembrosRuntime.RegistrarPagoIdempotente(SolicitudCobro.CrearConfirmada(resumenA, "Efectivo", refA));
                            darDeBaja(idTitular);
                            agregarEventoCobro(pagoA.IdPago, "ERROR");
                            PagoButWindow winA = abrir(idTitular, ctrlA);
                            winA.btnVerificarCobro.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                            exigirConflicto(winA, ctrlA, idTitular, "Verificar con auditoría contradictoria");

                            // b) «Reintentar»: al verificar no había pago, pero otro socio lo registra antes del reintento.
                            //    Control nuevo sobre el mismo registro, como al reabrir la ventana (sin clave activa).
                            RegistroReferenciasCobroPendientes registroB = new RegistroReferenciasCobroPendientes();
                            string refB = dejarPendiente(new ControlReintentoCobro(registroB), miembrosRuntime.PrepararResumenCobro(idSocioNuevo, idPlanQuincenal, fechaUi));
                            ControlReintentoCobro ctrlB = new ControlReintentoCobro(registroB);
                            PagoButWindow winB = abrir(idSocioNuevo, ctrlB);
                            winB.btnVerificarCobro.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                            EsperarFinCobroEnDispatcher(winB, 15000);
                            if (!winB.btnReintentarMismaRef.IsEnabled || mensajes.Count != 0)
                                throw new Exception("Sin pago registrado, verificar debía habilitar el reintento.");
                            long idOtro = crearSocio("Socio Ventana Ajeno");
                            if (!miembrosRuntime.RegistrarPagoIdempotente(SolicitudCobro.CrearConfirmada(
                                miembrosRuntime.PrepararResumenCobro(idOtro, idPlanQuincenal, fechaUi), "Tarjeta", refB)).Exitoso)
                                throw new Exception("No se registró el pago ajeno de la prueba.");
                            winB.btnReintentarMismaRef.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                            exigirConflicto(winB, ctrlB, idSocioNuevo, "Reintentar con pago ajeno");
                        });
                    });

                    // SQL 24 (#69 punto 1): la identidad sale del token; sin sesión de servidor Core no emite, cobra ni anula
                    Ejecutar(resultados, "SQL (#69 punto 1): Core sin sesión de servidor no emite, cobra ni anula; con sesión, emisión y anulación quedan a nombre del operador del token", () =>
                    {
                        long idSocio69 = crearSocio("Socio Sin Sesion 69");
                        ResumenCobro resumen69 = miembrosRuntime.PrepararResumenCobro(idSocio69, idPlanQuincenal, new DateTime(2026, 8, 10, 18, 0, 0));
                        string refEmitida = CobroReferencia.GenerarNueva();
                        miembrosRuntime.RegistrarReferenciaPendiente(idSocio69, refEmitida);

                        // Declara el id y usuario reales de recepción, pero no tiene token.
                        OperadorAutenticado opSinSesion = new OperadorAutenticado(
                            recepcionOperadorId, "recep.sql.comp", "Recepcion SQL Comprobantes", RolOperador.Recepcion, relojUtc);
                        string refSinSesion = CobroReferencia.GenerarNueva();
                        Action[] intentos = new Action[]
                        {
                            () => miembrosRuntime.RegistrarReferenciaPendiente(idSocio69, refSinSesion),
                            () => miembrosRuntime.RegistrarPagoIdempotente(SolicitudCobro.CrearConfirmada(resumen69, "Efectivo", refSinSesion)),
                            // La referencia ya la emitió esta misma instancia: el cobro no repite la emisión y su transacción debe rechazarlo sola.
                            () => miembrosRuntime.RegistrarPagoIdempotente(SolicitudCobro.CrearConfirmada(resumen69, "Efectivo", refEmitida)),
                            () => miembrosRuntime.RegistrarPagoHistorial(idPlanQuincenal, resumen69.FechaPago, resumen69.PrecioPlan, idSocio69, refEmitida, "Efectivo"),
                            () => miembrosRuntime.AnularReferenciaPendiente(idSocio69, refEmitida, "Anulacion sin sesion")
                        };
                        foreach (Action intento in intentos)
                        {
                            using (SesionOperador.UsarContextoTemporal(opSinSesion, relojUtc))
                            {
                                AssertLanza<AutorizacionException>(intento);
                            }
                        }

                        ResultadoAnulacionReferencia anulada;
                        using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                        {
                            anulada = miembrosRuntime.AnularReferenciaPendiente(idSocio69, refEmitida, "Anulacion con sesion admin");
                        }

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            if (EjecutarEscalarLong(conn, "SELECT (SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroEmitidas WHERE ReferenciaOperacion = @R) + (SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE ReferenciaOperacion IN (@R, @E));", new SqlParameter("@R", refSinSesion), new SqlParameter("@E", refEmitida)) != 0)
                                throw new Exception("Sin sesión de servidor quedó una emisión o un pago.");
                            if (EjecutarEscalarLong(conn, "SELECT OperadorId FROM dbo.ReferenciasCobroEmitidas WHERE ReferenciaOperacion = @R;", new SqlParameter("@R", refEmitida)) != recepcionOperadorId)
                                throw new Exception("La emisión no quedó a nombre del operador del token.");
                            if (EjecutarEscalarLong(conn, @"SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas AS a
                                INNER JOIN dbo.AuditoriaOperaciones AS au ON au.operacion = N'COBRO_ANULAR_REFERENCIA' AND au.entidadId = a.id
                                WHERE a.id = @Id AND a.OperadorId = @Op AND a.OperadorUsuario = N'admin.sql.comp' AND au.operadorId = @Op AND au.operadorRol = N'admin';",
                                new SqlParameter("@Id", anulada.IdAnulacion.Value), new SqlParameter("@Op", adminOperadorId)) != 1)
                                throw new Exception("La anulación o su auditoría no quedaron a nombre del operador del token.");
                        }
                    });

                    // SQL 24b (#69): la hora se lee después de esperar los bloqueos; una sesión que caduca en la espera no autoriza ni se renueva
                    Ejecutar(resultados, "SQL (#69): una sesión que caduca mientras espera el bloqueo no autoriza la emisión, la verificación ni la renovación", () =>
                    {
                        long idSocioCad = crearSocio("Socio Sesion Caduca");
                        string refCad = CobroReferencia.GenerarNueva();
                        string[] nombres = new[] { "emisión", "verificación", "renovación" };
                        for (int i = 0; i < nombres.Length; i++)
                        {
                            byte[] token = Guid.NewGuid().ToByteArray().Concat(Guid.NewGuid().ToByteArray()).ToArray();
                            using (SqlConnection hold = new SqlConnection(adminConnectionString))
                            {
                                hold.Open();
                                long idSesion = EjecutarEscalarLong(hold, @"INSERT INTO dbo.SesionesOperador (OperadorId, TokenHash, ExpiraUtc, ExpiracionAbsolutaUtc)
                                    OUTPUT INSERTED.id VALUES (@Op, HASHBYTES('SHA2_256', @T), DATEADD(HOUR, 1, SYSUTCDATETIME()), DATEADD(HOUR, 1, SYSUTCDATETIME()));",
                                    new SqlParameter("@Op", recepcionOperadorId), new SqlParameter("@T", SqlDbType.VarBinary, 32) { Value = token });
                                long spidHold = EjecutarEscalarLong(hold, "SELECT CAST(@@SPID AS BIGINT);");
                                Task<string> tarea;
                                using (SqlTransaction tx = hold.BeginTransaction())
                                {
                                    // Único bloqueo que usa esta transacción, tomado antes de lanzar la llamada: la fila, siempre por su clave primaria.
                                    // Buscarla por TokenHash pediría además la clave de ese índice, que la llamada ya retiene mientras espera la fila:
                                    // interbloqueo (1205). Y con UPDLOCK, no X, la llamada pasa siempre su primera lectura (la del candidato) y espera
                                    // donde interesa: al bloquear la sesión, con el operador ya bloqueado.
                                    using (SqlCommand cmd = new SqlCommand("SELECT id FROM dbo.SesionesOperador WITH (UPDLOCK, ROWLOCK, HOLDLOCK) WHERE id = @Id;", hold, tx))
                                    {
                                        cmd.Parameters.AddWithValue("@Id", idSesion);
                                        if (cmd.ExecuteScalar() == null)
                                            throw new Exception(nombres[i] + ": no se encontró la sesión que había que retener.");
                                    }

                                    int caso = i;
                                    tarea = Task.Run(() => EjecutarProcedimientoConToken(runtimeConnectionString, caso, token, idSocioCad, refCad));
                                    EsperarSpidBloqueadoPor(adminConnectionString, spidHold, tarea, nombres[i] + " esperando la fila de la sesión");
                                    // La llamada empezó con la sesión vigente (una hora) y ya espera el bloqueo: solo entonces se fija la caducidad,
                                    // posterior al inicio de la espera, y se deja pasar. No depende de lo que tarde la llamada en llegar aquí (#83).
                                    using (SqlCommand cmd = new SqlCommand(@"
                                        DECLARE @Expira DATETIME2(3) = DATEADD(MILLISECOND, 200, SYSUTCDATETIME());
                                        UPDATE dbo.SesionesOperador SET ExpiraUtc = @Expira WHERE id = @Id;
                                        WHILE SYSUTCDATETIME() <= DATEADD(MILLISECOND, 200, @Expira) WAITFOR DELAY '00:00:00.100';", hold, tx))
                                    {
                                        cmd.Parameters.AddWithValue("@Id", idSesion);
                                        cmd.ExecuteNonQuery();
                                    }
                                    tx.Commit();
                                }

                                if (!tarea.Wait(15000))
                                    throw new Exception(nombres[i] + ": no terminó tras soltar el bloqueo.");
                                if (tarea.Result != "RECHAZADA")
                                    throw new Exception(nombres[i] + ": la sesión caducada durante la espera se aceptó (" + tarea.Result + ").");
                            }
                        }
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            if (EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroEmitidas WHERE ReferenciaOperacion = @R;", new SqlParameter("@R", refCad)) != 0)
                                throw new Exception("La sesión caducada durante la espera emitió la referencia.");
                        }
                    });

                    // SQL 25 (#75): la ventana emite la referencia y cobra con la misma instancia; el cobro no repite la emisión
                    Ejecutar(resultados, "SQL (#75): el cobro no repite la transacción de emisión que la misma instancia acaba de confirmar", () =>
                    {
                        long idSocio75 = crearSocio("Socio Una Emision 75");
                        ResumenCobro resumen75 = miembrosRuntime.PrepararResumenCobro(idSocio75, idPlanQuincenal, new DateTime(2026, 8, 10, 18, 10, 0));
                        string ref75 = CobroReferencia.GenerarNueva();
                        miembrosRuntime.RegistrarReferenciaPendiente(idSocio75, ref75);
                        using (SqlConnection hold = new SqlConnection(adminConnectionString))
                        {
                            hold.Open();
                            using (SqlTransaction tx = hold.BeginTransaction())
                            {
                                // Solo la emisión lee la fila emitida: si el cobro la repitiera, esperaría aquí.
                                using (SqlCommand cmd = new SqlCommand("SELECT id FROM dbo.ReferenciasCobroEmitidas WITH (XLOCK, HOLDLOCK) WHERE ReferenciaOperacion = @R;", hold, tx))
                                {
                                    cmd.Parameters.AddWithValue("@R", ref75);
                                    if (cmd.ExecuteScalar() == null)
                                        throw new Exception("La referencia no quedó emitida.");
                                }

                                Task<ResultadoRegistroPago> cobro = Task.Run(() => miembrosRuntime.RegistrarPagoIdempotente(SolicitudCobro.CrearConfirmada(resumen75, "Efectivo", ref75)));
                                bool termino = cobro.Wait(10000);
                                tx.Rollback();
                                if (!termino)
                                {
                                    cobro.Wait(30000);
                                    throw new Exception("El cobro repitió la emisión de la referencia.");
                                }
                                if (!cobro.Result.Exitoso)
                                    throw new Exception("El cobro no se registró.");
                            }
                        }
                    });

                    // SQL 26 (#69): panel táctil real (PagoButWindow.Tactil.cs) contra SQL
                    Ejecutar(resultados, "SQL (#69): el panel táctil de PagoButWindow anula el pendiente, vuelve a la selección y cobra en efectivo", () =>
                    {
                        long idSocioT = crearSocio("Socio Tactil");
                        EjecutarEnStaConDispatcher((registrarErrorNoControlado) =>
                        {
                            DateTime fechaT = new DateTime(2026, 8, 10, 18, 20, 0);
                            ControlReintentoCobro ctrl = new ControlReintentoCobro(new RegistroReferenciasCobroPendientes());
                            ResumenCobro resumen = miembrosRuntime.PrepararResumenCobro(idSocioT, idPlanQuincenal, fechaT);
                            bool eraPendiente;
                            string refT = ctrl.ObtenerOReutilizarReferenciaUnicaPorSocio(idSocioT, idPlanQuincenal, fechaT, resumen.PrecioPlan, out eraPendiente);
                            ctrl.GuardarContextoPendiente(idSocioT, idPlanQuincenal, fechaT, resumen.PrecioPlan, "Efectivo", resumen.CrearInstantaneaPlan());
                            miembrosRuntime.RegistrarReferenciaPendiente(idSocioT, refT);

                            PagoButWindow win = new PagoButWindow(
                                idSocioT,
                                ctrl,
                                () => new Miembro_Conexion(runtimeConnectionString),
                                () => new Membresias_conexion(runtimeConnectionString),
                                (msg, title, btn, img) => btn == MessageBoxButton.YesNo ? MessageBoxResult.Yes : MessageBoxResult.OK,
                                modoTactil: true);

                            if (win.panelTactil.Visibility != Visibility.Visible || win.vistaClasica.Visibility != Visibility.Collapsed ||
                                win.NombreSocio != "Socio Tactil" ||
                                win.tactilIncierto.Visibility != Visibility.Visible || win.tactilSeleccion.Visibility != Visibility.Collapsed ||
                                !win.btnTactilAnular.IsEnabled || !win.btnTactilVerificar.IsEnabled || win.btnTactilReintentar.Visibility != Visibility.Collapsed)
                                throw new Exception("Con un cobro pendiente el panel táctil no abrió en resultado incierto con anulación habilitada (Estado=" + win.Coordinador.EstadoActual + ").");

                            win.btnTactilAnular.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                            if (!win.CobroEnCurso || win.btnTactilAnular.IsEnabled || win.btnTactilVolver.IsEnabled ||
                                win.tactilIncierto.Visibility != Visibility.Visible || win.pbTactilIncierto.Visibility != Visibility.Visible)
                                throw new Exception("Al anular, el panel táctil no mostró el progreso con los botones bloqueados.");
                            EsperarFinCobroEnDispatcher(win, 15000);
                            if (win.Coordinador.EstadoActual != EstadoInterfazCobro.Seleccion || win.tactilSeleccion.Visibility != Visibility.Visible ||
                                win.tactilIncierto.Visibility != Visibility.Collapsed || win.tactilAviso.Visibility != Visibility.Visible ||
                                !win.btnTactilVolver.IsEnabled || win.btnTactilCobrar.IsEnabled)
                                throw new Exception("Tras anular, el panel táctil no volvió a la selección con aviso (Estado=" + win.Coordinador.EstadoActual + ", " + win.Coordinador.MensajeEstado + ").");

                            List<Membresias_agregar> planes = win.cmbMembresias.ItemsSource as List<Membresias_agregar>;
                            win.TocarPlan(planes.Find(p => p.id == idPlanQuincenal));
                            win.TocarMedio("Efectivo");
                            if (win.panelEfectivo.Visibility != Visibility.Visible || win.btnTactilCobrar.IsEnabled)
                                throw new Exception("En efectivo no debe poder cobrarse antes de cubrir el importe.");
                            win.TocarBillete("E");
                            if (!win.btnTactilCobrar.IsEnabled)
                                throw new Exception("Con el importe exacto debía habilitarse el cobro (" + win.btnTactilCobrar.Content + ").");
                            win.btnTactilCobrar.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                            if (win.tactilResumen.Visibility != Visibility.Visible || !win.btnTactilConfirmar.IsEnabled)
                                throw new Exception("El panel táctil no mostró el resumen confirmable.");
                            win.btnTactilConfirmar.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                            EsperarFinCobroEnDispatcher(win, 15000);
                            if (!win.CobroConfirmado || win.tactilConfirmado.Visibility != Visibility.Visible || win.tactilResumen.Visibility != Visibility.Collapsed ||
                                win.Coordinador.ComprobanteConfirmado.ReferenciaOperacion == refT)
                                throw new Exception("El cobro táctil no quedó confirmado con una referencia nueva (Estado=" + win.Coordinador.EstadoActual + ", " + win.Coordinador.MensajeEstado + ").");

                            using (SqlConnection conn = new SqlConnection(adminConnectionString))
                            {
                                conn.Open();
                                if (EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas WHERE ReferenciaOperacion = @R AND IdMiembro = @S;", new SqlParameter("@R", refT), new SqlParameter("@S", idSocioT)) != 1 ||
                                    EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE IdMiembro = @S AND MedioPago = N'Efectivo';", new SqlParameter("@S", idSocioT)) != 1)
                                    throw new Exception("SQL no refleja una anulación y un único pago del socio.");
                            }
                        });
                    });

                    // SQL 27 (#69): anular una referencia que el servidor atribuye a otro socio es un conflicto claro, no un resultado incierto
                    Ejecutar(resultados, "SQL (#69): PagoButWindow muestra el conflicto al anular una referencia de otro socio y libera la pendiente, en las dos vistas", () =>
                    {
                        long idTitular = crearSocio("Socio Titular Conflicto");
                        long idAjeno = crearSocio("Socio Ajeno Conflicto");
                        EjecutarEnStaConDispatcher((registrarErrorNoControlado) =>
                        {
                            DateTime fechaC = new DateTime(2026, 8, 10, 18, 30, 0);
                            foreach (bool tactil in new[] { false, true })
                            {
                                string refC = CobroReferencia.GenerarNueva();
                                miembrosRuntime.RegistrarReferenciaPendiente(idTitular, refC);
                                ControlReintentoCobro ctrl = new ControlReintentoCobro(new RegistroReferenciasCobroPendientes(() => refC));
                                ResumenCobro resumen = miembrosRuntime.PrepararResumenCobro(idAjeno, idPlanQuincenal, fechaC);
                                bool eraPendiente;
                                ctrl.ObtenerOReutilizarReferenciaUnicaPorSocio(idAjeno, idPlanQuincenal, fechaC, resumen.PrecioPlan, out eraPendiente);
                                ctrl.GuardarContextoPendiente(idAjeno, idPlanQuincenal, fechaC, resumen.PrecioPlan, "Efectivo", resumen.CrearInstantaneaPlan());

                                List<string> avisos = new List<string>();
                                PagoButWindow win = new PagoButWindow(
                                    idAjeno,
                                    ctrl,
                                    () => new Miembro_Conexion(runtimeConnectionString),
                                    () => new Membresias_conexion(runtimeConnectionString),
                                    (msg, title, btn, img) =>
                                    {
                                        if (btn == MessageBoxButton.YesNo) return MessageBoxResult.Yes;
                                        avisos.Add(title);
                                        return MessageBoxResult.OK;
                                    },
                                    modoTactil: tactil);
                                (tactil ? win.btnTactilAnular : win.btnAnularPendiente).RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                                EsperarFinCobroEnDispatcher(win, 15000);

                                ClaveOperacionCobro clave;
                                string pendiente;
                                if (win.CobroEnCurso || win.Coordinador.EstadoActual != EstadoInterfazCobro.Seleccion ||
                                    avisos.Count != 1 || avisos[0] != "Conflicto de operación" ||
                                    ctrl.TryObtenerPendientePorSocio(idAjeno, out clave, out pendiente))
                                    throw new Exception("tactil=" + tactil + ": estado " + win.Coordinador.EstadoActual + ", avisos [" + string.Join(",", avisos) + "], " + win.Coordinador.MensajeEstado);

                                using (SqlConnection conn = new SqlConnection(adminConnectionString))
                                {
                                    conn.Open();
                                    if (EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas WHERE ReferenciaOperacion = @R;", new SqlParameter("@R", refC)) != 0)
                                        throw new Exception("tactil=" + tactil + ": se anuló la referencia de otro socio.");
                                }
                            }
                        });
                    });

                    // SQL 28 (#78): un plan anterior con precio negativo no se cobra por ninguna vía; uno de cortesía (0) sí
                    Ejecutar(resultados, "SQL (#78): un plan con precio negativo no se cobra en Core ni en las dos vistas de PagoButWindow, y uno de cortesía (0) sí", () =>
                    {
                        long idSocioImp = crearSocio("Socio Importes");
                        long idPlanNeg;
                        long idPlanCero;
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            const string altaPlan = "INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) OUTPUT INSERTED.id VALUES (@N, 1, @P, N'Meses');";
                            EjecutarEscalarObj(conn, "ALTER TABLE dbo.Membresias NOCHECK CONSTRAINT CK_Membresias_Precio_NoNegativo;");
                            idPlanNeg = EjecutarEscalarLong(conn, altaPlan, new SqlParameter("@N", "Plan Negativo Previo"), new SqlParameter("@P", SqlDbType.Decimal) { Value = -10m });
                            EjecutarEscalarObj(conn, "ALTER TABLE dbo.Membresias CHECK CONSTRAINT CK_Membresias_Precio_NoNegativo;");
                            idPlanCero = EjecutarEscalarLong(conn, altaPlan, new SqlParameter("@N", "Plan Cortesia"), new SqlParameter("@P", SqlDbType.Decimal) { Value = 0m });
                        }

                        DateTime fechaI = new DateTime(2026, 8, 10, 19, 0, 0);
                        AssertLanza<ArgumentException>(() => miembrosRuntime.PrepararResumenCobro(idSocioImp, idPlanNeg, fechaI));
                        AssertLanza<ArgumentException>(() => miembrosRuntime.RegistrarPago(idSocioImp, idPlanNeg, fechaI, null, CobroReferencia.GenerarNueva(), "Efectivo",
                            new InstantaneaPlanMostrado("Plan Negativo Previo", 10m, 1, "Meses")));
                        AssertLanza<ArgumentException>(() => miembrosRuntime.RegistrarPagoHistorial(idPlanNeg, fechaI, 10m, idSocioImp, CobroReferencia.GenerarNueva(), "Efectivo"));

                        EjecutarEnStaConDispatcher((registrarErrorNoControlado) =>
                        {
                            foreach (bool tactil in new[] { false, true })
                            {
                                List<string> avisos = new List<string>();
                                PagoButWindow win = new PagoButWindow(
                                    idSocioImp,
                                    new ControlReintentoCobro(new RegistroReferenciasCobroPendientes()),
                                    () => new Miembro_Conexion(runtimeConnectionString),
                                    () => new Membresias_conexion(runtimeConnectionString),
                                    (msg, title, btn, img) => { avisos.Add(title); return MessageBoxResult.OK; },
                                    modoTactil: tactil);
                                List<Membresias_agregar> planes = win.cmbMembresias.ItemsSource as List<Membresias_agregar>;
                                Action<long> elegir = idPlan =>
                                {
                                    if (tactil)
                                    {
                                        win.TocarPlan(planes.Find(p => p.id == idPlan));
                                        win.TocarMedio("Efectivo");
                                    }
                                    else
                                    {
                                        win.cmbMembresias.SelectedItem = planes.Find(p => p.id == idPlan);
                                        win.cmbMedioPago.SelectedItem = "Efectivo";
                                    }
                                };

                                elegir(idPlanNeg);
                                if (tactil && win.btnTactilCobrar.IsEnabled)
                                    throw new Exception("El panel táctil habilitó cobrar un plan negativo (" + win.btnTactilCobrar.Content + ").");
                                envejecerIntentos(idSocioImp);
                                win.btnRevisarResumen.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                                if (win.Coordinador.EstadoActual != EstadoInterfazCobro.Seleccion || avisos.Count != 1 || avisos[0] != "Precio inválido")
                                    throw new Exception("tactil=" + tactil + ": el plan negativo no se rechazó (Estado=" + win.Coordinador.EstadoActual + ", avisos [" + string.Join(",", avisos) + "]).");

                                elegir(idPlanCero);
                                if (tactil && !win.btnTactilCobrar.IsEnabled)
                                    throw new Exception("El panel táctil no permitió la cortesía (" + win.btnTactilCobrar.Content + ").");
                                (tactil ? win.btnTactilCobrar : win.btnRevisarResumen).RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                                (tactil ? win.btnTactilConfirmar : win.btnConfirmarCobro).RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                                EsperarFinCobroEnDispatcher(win, 15000);
                                // Antes hay que reconocer las referencias de los rechazos de arriba y, la segunda vez, la primera cortesía (#107).
                                if (win.Coordinador.AvisoCobroPrevio == null)
                                    throw new Exception("tactil=" + tactil + ": no se avisó de lo anterior del socio.");
                                (tactil ? win.btnTactilPrevioContinuar : win.btnCobroPrevioContinuar).RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                                EsperarFinCobroEnDispatcher(win, 15000);
                                (tactil ? win.btnTactilConfirmar : win.btnConfirmarCobro).RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                                EsperarFinCobroEnDispatcher(win, 15000);
                                if (!win.CobroConfirmado || win.Coordinador.ComprobanteConfirmado.Monto != 0m)
                                    throw new Exception("tactil=" + tactil + ": la cortesía no se confirmó (Estado=" + win.Coordinador.EstadoActual + ", " + win.Coordinador.MensajeEstado + ").");
                            }
                        });

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            if (EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE IdMembresia = @P;", new SqlParameter("@P", idPlanNeg)) != 0 ||
                                EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE IdMiembro = @S AND IdMembresia = @P AND Monto = 0;", new SqlParameter("@S", idSocioImp), new SqlParameter("@P", idPlanCero)) != 2)
                                throw new Exception("SQL no refleja cero cobros del plan negativo y dos cortesías.");
                        }
                    });

                    // SQL 29 (#78): un pago negativo confirmado antes de la 012 se recupera por su referencia; uno nuevo nunca se inserta
                    Ejecutar(resultados, "SQL (#78): el reintento de un pago negativo anterior lo recupera por todas las vías, anularlo devuelve su comprobante y un negativo nuevo no se inserta", () =>
                    {
                        long idSocioPrevio = crearSocio("Socio Pago Previo");
                        DateTime fechaP = new DateTime(2026, 7, 1, 10, 0, 0);
                        const string refPrevia = "ref-negativo-previo";
                        long idPagoPrevio;
                        Func<long> pagosSocio = () =>
                        {
                            using (SqlConnection conn = new SqlConnection(adminConnectionString))
                            {
                                conn.Open();
                                return EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE IdMiembro = @S;", new SqlParameter("@S", idSocioPrevio));
                            }
                        };
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            EjecutarEscalarObj(conn, "ALTER TABLE dbo.Pagos NOCHECK CONSTRAINT CK_Pagos_Monto_NoNegativo, CK_Pagos_PrecioPlanHistorico_NoNegativo;");
                            idPagoPrevio = EjecutarEscalarLong(conn, @"
                                INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico, NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico, MedioPago, OperadorId, OperadorUsuario)
                                OUTPUT INSERTED.id
                                VALUES (@P, @S, @F, -10, @R, N'Socio Pago Previo', N'Plan Quincenal Comp', -10, 15, N'Días', N'Efectivo', @O, N'recep.sql.comp');",
                                new SqlParameter("@P", idPlanQuincenal), new SqlParameter("@S", idSocioPrevio), new SqlParameter("@F", fechaP),
                                new SqlParameter("@R", refPrevia), new SqlParameter("@O", recepcionOperadorId));
                            EjecutarEscalarObj(conn, "ALTER TABLE dbo.Pagos CHECK CONSTRAINT CK_Pagos_Monto_NoNegativo, CK_Pagos_PrecioPlanHistorico_NoNegativo;");
                        }

                        InstantaneaPlanMostrado mostrado = new InstantaneaPlanMostrado("Plan Quincenal Comp", -10m, 15, "Días");
                        Action<string, ResultadoRegistroPago> exigirRecuperado = (via, r) =>
                        {
                            if (r == null || !r.Exitoso || !r.FueReintentoIdempotente || r.IdPago != idPagoPrevio || pagosSocio() != 1)
                                throw new Exception(via + " no recuperó el pago anterior.");
                        };
                        miembrosRuntime.RegistrarPago(idSocioPrevio, idPlanQuincenal, fechaP, -10m, refPrevia, "Efectivo", mostrado);
                        exigirRecuperado("RegistrarPago", miembrosRuntime.UltimoResultadoPago);
                        exigirRecuperado("RegistrarPagoIdempotente", miembrosRuntime.RegistrarPagoIdempotente(
                            new SolicitudCobro(idSocioPrevio, idPlanQuincenal, refPrevia, fechaP, -10m, "Efectivo", mostrado)));
                        miembrosRuntime.RegistrarPagoHistorial(idPlanQuincenal, fechaP, -10m, idSocioPrevio, refPrevia, "Efectivo");
                        exigirRecuperado("RegistrarPagoHistorial", miembrosRuntime.UltimoResultadoPago);
                        AssertLanza<ConflictoReferenciaOperacionException>(() =>
                            miembrosRuntime.RegistrarPagoHistorial(idPlanQuincenal, fechaP, -11m, idSocioPrevio, refPrevia, "Efectivo"));

                        ResultadoAnulacionReferencia anulacion = miembrosRuntime.AnularReferenciaPendiente(idSocioPrevio, refPrevia, "Pago previo negativo");
                        if (anulacion.Estado != EstadoAnulacionReferencia.YaRegistrado || anulacion.Comprobante == null ||
                            anulacion.Comprobante.IdPago != idPagoPrevio || anulacion.Comprobante.Monto != -10m)
                            throw new Exception("Anular la referencia ya pagada no devolvió YaRegistrado con su comprobante (Estado=" + anulacion.Estado + ").");

                        // ArgumentException (Core), no SqlException: el negativo nuevo no llega a la restricción de SQL.
                        AssertLanza<ArgumentException>(() => miembrosRuntime.RegistrarPago(idSocioPrevio, idPlanQuincenal, fechaP, -0.01m, CobroReferencia.GenerarNueva(), "Efectivo",
                            new InstantaneaPlanMostrado("Plan Quincenal Comp", -0.01m, 15, "Días")));
                        AssertLanza<ArgumentException>(() => miembrosRuntime.RegistrarPagoIdempotente(
                            new SolicitudCobro(idSocioPrevio, idPlanQuincenal, CobroReferencia.GenerarNueva(), fechaP, -10m, "Efectivo", mostrado)));
                        AssertLanza<ArgumentException>(() => miembrosRuntime.RegistrarPagoHistorial(idPlanQuincenal, fechaP, -10m, idSocioPrevio, CobroReferencia.GenerarNueva(), "Efectivo"));
                        if (pagosSocio() != 1)
                            throw new Exception("Se insertó un pago negativo nuevo.");
                    });

                    // ---- #60: varios periodos de un plan en una sola operación ----
                    Func<string, int, decimal, string, long> crearPlan = (nombre, duracion, precio, unidad) =>
                    {
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            return EjecutarEscalarLong(conn, "INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) OUTPUT INSERTED.id VALUES (@N, @D, @P, @U);",
                                new SqlParameter("@N", nombre), new SqlParameter("@D", duracion), new SqlParameter("@P", SqlDbType.Decimal) { Value = precio }, new SqlParameter("@U", unidad));
                        }
                    };
                    // «pagos|importe|fin de vigencia|eventos COBRO_PLAN» del socio: una sola lectura para comprobar todo o nada.
                    Func<long, string> estadoSocio = id =>
                    {
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            return Convert.ToString(EjecutarEscalarObj(conn, @"
                                SELECT CONCAT((SELECT COUNT(*) FROM dbo.Pagos WHERE IdMiembro = m.id), N'|',
                                    (SELECT ISNULL(SUM(Monto), 0) FROM dbo.Pagos WHERE IdMiembro = m.id), N'|', CONVERT(NVARCHAR(30), m.fechaFin, 126), N'|',
                                    (SELECT COUNT(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'COBRO_PLAN' AND detalle LIKE CONCAT(N'SocioId=', m.id, N';%')))
                                FROM dbo.Miembros m WHERE m.id = @S;", new SqlParameter("@S", id)), CultureInfo.InvariantCulture);
                        }
                    };
                    long idPlanMes60 = crearPlan("Plan Mes 60", 1, 349.50m, "Meses");
                    long idPlanDias60 = crearPlan("Plan Dias 60", 15, 200m, "Días");
                    long idPlanCero60 = crearPlan("Plan Cortesia 60", 1, 0m, "Meses");

                    Ejecutar(resultados, "SQL (#60): 3 periodos generan un pago, un folio, un evento de auditoría y un comprobante con desglose, igual al reimprimir", () =>
                    {
                        long socio = crearSocio("Socio Tres Periodos");
                        DateTime fecha = new DateTime(2026, 1, 31, 10, 0, 0);
                        string referencia = CobroReferencia.GenerarNueva();
                        ResumenCobro resumen = miembrosRuntime.PrepararResumenCobro(socio, idPlanMes60, fecha, 3);
                        ResultadoRegistroPago r = miembrosRuntime.RegistrarPagoIdempotente(SolicitudCobro.CrearConfirmada(resumen, "Efectivo", referencia));
                        if (!r.Exitoso || r.FueReintentoIdempotente || estadoSocio(socio) != "1|1048.50|2026-04-28T10:00:00|1")
                            throw new Exception("Estado tras cobrar 3 periodos: " + estadoSocio(socio));

                        ComprobanteInterno[] copias =
                        {
                            r.Comprobante,
                            miembrosRuntime.ObtenerComprobantePorPagoId(r.IdPago),
                            miembrosRuntime.ObtenerComprobantePorReferencia(referencia),
                            miembrosRuntime.ObtenerComprobantePorFolio(r.FolioComprobante),
                            miembrosRuntime.ObtenerComprobantesPorMiembro(socio).Single(),
                            ComprobanteInterno.DesdePagoRegistrado(miembrosRuntime.VerificarPagoPendiente(socio, referencia))
                        };
                        for (int i = 0; i < copias.Length; i++)
                        {
                            ComprobanteInterno c = copias[i];
                            if (c == null || c.Folio != r.FolioComprobante || c.Periodos != 3 || c.PrecioPorPeriodo != 349.50m || c.Monto != 1048.50m ||
                                c.Concepto != "Membresía Plan Mes 60 (1 Meses) × 3 periodos" || c.VigenciaInicio != fecha || c.VigenciaFin != new DateTime(2026, 4, 28, 10, 0, 0))
                                throw new Exception("Comprobante " + i + " sin el desglose esperado.");
                        }

                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            if (EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'COBRO_PLAN' AND entidadId = @P AND detalle LIKE N'%Monto=1048.50 MXN%Periodos=3; PrecioPorPeriodo=349.50';", new SqlParameter("@P", r.IdPago)) != 1)
                                throw new Exception("La auditoría no recoge el desglose.");
                        }
                    });

                    Ejecutar(resultados, "SQL (#60): cobrar N periodos juntos da la misma vigencia y el mismo importe que cobrarlos de uno en uno, por meses y por días", () =>
                    {
                        foreach (long plan in new[] { idPlanMes60, idPlanDias60 })
                        foreach (int n in PeriodosCobro.Opciones)
                        foreach (bool vigente in new[] { false, true })
                        {
                            long juntos = crearSocio("Juntos"), sueltos = crearSocio("Sueltos");
                            DateTime fecha = new DateTime(2026, 8, 31, 11, 0, 0);
                            using (SqlConnection conn = new SqlConnection(adminConnectionString))
                            {
                                conn.Open();
                                EjecutarEscalarObj(conn, "UPDATE dbo.Miembros SET fechaInicio = '2026-07-30', fechaFin = @F WHERE id IN (@A, @B);",
                                    new SqlParameter("@F", vigente ? new DateTime(2026, 9, 30) : new DateTime(2026, 8, 30)), new SqlParameter("@A", juntos), new SqlParameter("@B", sueltos));
                            }

                            miembrosRuntime.RegistrarPagoIdempotente(SolicitudCobro.CrearConfirmada(
                                miembrosRuntime.PrepararResumenCobro(juntos, plan, fecha, n), "Tarjeta", CobroReferencia.GenerarNueva()));
                            for (int i = 0; i < n; i++)
                            {
                                miembrosRuntime.RegistrarPagoIdempotente(SolicitudCobro.CrearConfirmada(
                                    miembrosRuntime.PrepararResumenCobro(sueltos, plan, fecha), "Tarjeta", CobroReferencia.GenerarNueva()));
                            }

                            string[] a = estadoSocio(juntos).Split('|'), b = estadoSocio(sueltos).Split('|');
                            if (a[0] != "1" || b[0] != n.ToString(CultureInfo.InvariantCulture) || a[1] != b[1] || a[2] != b[2])
                                throw new Exception("n=" + n + ", vigente=" + vigente + ": juntos " + string.Join("|", a) + ", sueltos " + string.Join("|", b));
                        }
                    });

                    Ejecutar(resultados, "SQL (#60): reintentar con la misma referencia devuelve el mismo pago y con otro número de periodos se rechaza, también en una cortesía", () =>
                    {
                        foreach (long plan in new[] { idPlanMes60, idPlanCero60 })
                        {
                            long socio = crearSocio("Socio Reintento 60");
                            DateTime fecha = new DateTime(2026, 8, 10, 12, 0, 0);
                            string referencia = CobroReferencia.GenerarNueva();
                            ResumenCobro dos = miembrosRuntime.PrepararResumenCobro(socio, plan, fecha, 2);
                            ResumenCobro uno = miembrosRuntime.PrepararResumenCobro(socio, plan, fecha);
                            ResumenCobro seis = miembrosRuntime.PrepararResumenCobro(socio, plan, fecha, 6);
                            ResultadoRegistroPago primero = miembrosRuntime.RegistrarPagoIdempotente(SolicitudCobro.CrearConfirmada(dos, "Efectivo", referencia));
                            string estado = estadoSocio(socio);
                            ResultadoRegistroPago segundo = new Miembro_Conexion(runtimeConnectionString).RegistrarPagoIdempotente(SolicitudCobro.CrearConfirmada(dos, "Efectivo", referencia));
                            if (!segundo.FueReintentoIdempotente || segundo.IdPago != primero.IdPago || segundo.Comprobante.Periodos != 2)
                                throw new Exception("El reintento no devolvió el mismo pago de 2 periodos.");
                            AssertLanza<ConflictoReferenciaOperacionException>(() => miembrosRuntime.RegistrarPagoIdempotente(SolicitudCobro.CrearConfirmada(uno, "Efectivo", referencia)));
                            AssertLanza<ConflictoReferenciaOperacionException>(() => miembrosRuntime.RegistrarPagoIdempotente(SolicitudCobro.CrearConfirmada(seis, "Efectivo", referencia)));
                            if (estadoSocio(socio) != estado)
                                throw new Exception("Los reintentos cambiaron el estado: " + estado + " -> " + estadoSocio(socio));
                        }
                    });

                    Ejecutar(resultados, "SQL (#60): todo o nada: con el precio cambiado o un fallo al auditar no queda pago ni vigencia parcial, y la reconfirmación conserva los periodos", () =>
                    {
                        long socio = crearSocio("Socio Todo O Nada");
                        long plan = crearPlan("Plan Cambia 60", 1, 100m, "Meses");
                        DateTime fecha = new DateTime(2026, 8, 10, 12, 30, 0);
                        ResumenCobro mostrado = miembrosRuntime.PrepararResumenCobro(socio, plan, fecha, 3);
                        string vacio = estadoSocio(socio);
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            EjecutarEscalarObj(conn, "UPDATE dbo.Membresias SET precio = 120 WHERE id = @P;", new SqlParameter("@P", plan));
                            PlanModificadoDuranteCobroException cambio = null;
                            try { miembrosRuntime.RegistrarPagoIdempotente(SolicitudCobro.CrearConfirmada(mostrado, "Efectivo", CobroReferencia.GenerarNueva())); }
                            catch (PlanModificadoDuranteCobroException ex) { cambio = ex; }
                            if (cambio == null || cambio.ResumenActualizado.Periodos != 3 || cambio.ResumenActualizado.Monto != 360m || estadoSocio(socio) != vacio)
                                throw new Exception("El cambio de precio no devolvió un resumen de 3 periodos sin cobrar (" + estadoSocio(socio) + ").");

                            string referencia = CobroReferencia.GenerarNueva();
                            SolicitudCobro reconfirmada = SolicitudCobro.CrearConfirmada(cambio.ResumenActualizado, "Efectivo", referencia);
                            EjecutarEscalarObj(conn, "CREATE TRIGGER dbo.TR_Falla60 ON dbo.AuditoriaOperaciones AFTER INSERT AS IF EXISTS (SELECT 1 FROM inserted WHERE operacion = N'COBRO_PLAN') THROW 50999, N'fallo simulado', 1;");
                            try { AssertLanza<SqlException>(() => miembrosRuntime.RegistrarPagoIdempotente(reconfirmada)); }
                            finally { EjecutarEscalarObj(conn, "DROP TRIGGER dbo.TR_Falla60;"); }
                            if (estadoSocio(socio) != vacio)
                                throw new Exception("Un fallo a mitad dejó cambios: " + estadoSocio(socio));

                            if (!miembrosRuntime.RegistrarPagoIdempotente(reconfirmada).Exitoso || estadoSocio(socio) != "1|360.00|2026-11-10T12:30:00|1")
                                throw new Exception("Reintentar con la misma referencia no cobró la operación completa: " + estadoSocio(socio));
                        }
                    });

                    Ejecutar(resultados, "SQL (#60): anular cubre la operación completa y un cobro ya registrado devuelve su comprobante de varios periodos", () =>
                    {
                        long socio = crearSocio("Socio Anula 60");
                        DateTime fecha = new DateTime(2026, 8, 10, 13, 0, 0);
                        ResumenCobro resumen = miembrosRuntime.PrepararResumenCobro(socio, idPlanMes60, fecha, 6);
                        string anulada = CobroReferencia.GenerarNueva(), pagada = CobroReferencia.GenerarNueva(), vacio = estadoSocio(socio);
                        miembrosRuntime.RegistrarReferenciaPendiente(socio, anulada);
                        if (miembrosRuntime.AnularReferenciaPendiente(socio, anulada, "Cancela 6 periodos").Estado != EstadoAnulacionReferencia.Anulada)
                            throw new Exception("No se anuló la referencia.");
                        AssertLanza<ReferenciaCobroAnuladaException>(() => miembrosRuntime.RegistrarPagoIdempotente(SolicitudCobro.CrearConfirmada(resumen, "Efectivo", anulada)));
                        if (estadoSocio(socio) != vacio)
                            throw new Exception("La referencia anulada dejó periodos cobrados: " + estadoSocio(socio));

                        miembrosRuntime.RegistrarPagoIdempotente(SolicitudCobro.CrearConfirmada(resumen, "Efectivo", pagada));
                        ResultadoAnulacionReferencia yaPagada = miembrosRuntime.AnularReferenciaPendiente(socio, pagada, "Ya estaba cobrada");
                        if (yaPagada.Estado != EstadoAnulacionReferencia.YaRegistrado || yaPagada.Comprobante.Periodos != 6 || yaPagada.Comprobante.Monto != 2097m)
                            throw new Exception("Anular un cobro registrado no devolvió su comprobante de 6 periodos.");
                    });

                    Ejecutar(resultados, "SQL (#60): los reportes suman el importe completo una vez, el día del cobro, y el ingreso esperado sigue siendo un periodo por socio activo", () =>
                    {
                        long socio = crearSocio("Socio Reportes 60");
                        long plan = crearPlan("Plan Reportes 60", 1, 400m, "Meses");
                        DateTime fecha = new DateTime(2031, 3, 5, 9, 0, 0);
                        Pagos_conexion reportes = new Pagos_conexion(runtimeConnectionString);
                        ResumenCobro resumen = miembrosRuntime.PrepararResumenCobro(socio, plan, fecha, 3);
                        decimal esperadoAntes;
                        using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                            esperadoAntes = reportes.ObtenerTotalEsperadoPagado();
                        miembrosRuntime.RegistrarPagoIdempotente(SolicitudCobro.CrearConfirmada(resumen, "Tarjeta", CobroReferencia.GenerarNueva()));
                        using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                        {
                            List<PagoPeriodo> lista = reportes.ObtenerPagosDelPeriodo(fecha, fecha);
                            if (reportes.ObtenerTotalDias(fecha) != 1200m || reportes.ObtenerTotalSemana(fecha) != 1200m || reportes.ObtenerTotalMes(fecha) != 1200m ||
                                reportes.ObtenerTotalIngresosRango(fecha, fecha) != 1200m || reportes.ObtenerTotalIngresosRango(fecha.AddDays(1), fecha.AddMonths(4)) != 0m ||
                                reportes.ObtenerPagosSemanaActual(fecha).Sum(d => d.Total) != 1200m || reportes.ReportePagosConNombreMembresia(fecha, fecha).Single().Monto != 1200m ||
                                lista.Count != 1 || lista[0].Monto != 1200m)
                                throw new Exception("Los reportes no suman 1200.00 una sola vez el día del cobro.");
                            decimal esperado = reportes.ObtenerTotalEsperadoPagado() - esperadoAntes;
                            Pagos_agregar fila = reportes.ObtenerReporteMembresiasActivos().Single(p => p.IdMembresia == plan);
                            if (esperado != 400m || fila.TotalUsuarios != 1 || fila.TotalEsperado != 400m)
                                throw new Exception("El ingreso esperado cambió en " + esperado + " (debía ser un periodo: 400.00).");
                        }
                    });

                    Ejecutar(resultados, "SQL (#60): la base rechaza un pago de varios periodos incoherente y una aplicación anterior sigue registrando un periodo", () =>
                    {
                        long socio = crearSocio("Socio Restricciones 60");
                        const string alta = @"
                            INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico, NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico,
                                UnidadDuracionHistorico, MedioPago, OperadorId, OperadorUsuario, VigenciaInicioHistorico, VigenciaFinHistorico, AplicaVigencia{0})
                            OUTPUT INSERTED.id
                            VALUES (@P, @S, '2026-08-10', @M, CONVERT(NVARCHAR(64), NEWID()), N'Socio', N'Plan Mes 60', 349.50, 1, N'Meses', N'Efectivo', @O, N'recep.sql.comp', {1}{2});";
                        Func<decimal, string, string, string> probar = (monto, vigencia, periodos) =>
                        {
                            try
                            {
                                using (SqlConnection conn = new SqlConnection(runtimeConnectionString))
                                {
                                    conn.Open();
                                    long id = EjecutarEscalarLong(conn, string.Format(CultureInfo.InvariantCulture, alta, periodos == null ? "" : ", Periodos", vigencia, periodos == null ? "" : ", " + periodos),
                                        new SqlParameter("@P", idPlanMes60), new SqlParameter("@S", socio), new SqlParameter("@M", SqlDbType.Decimal) { Value = monto }, new SqlParameter("@O", recepcionOperadorId));
                                    return "ok:" + EjecutarEscalarLong(conn, "SELECT Periodos FROM dbo.Pagos WHERE id = @Id;", new SqlParameter("@Id", id));
                                }
                            }
                            catch (SqlException ex) when (ex.Number == 547)
                            {
                                return ex.Message.Contains("CK_Pagos_Periodos_Rango") ? "rango" : ex.Message.Contains("CK_Pagos_Periodos_Coherente") ? "coherente" : ex.Message;
                            }
                        };
                        const string completa = "'2026-08-10', '2026-10-10', 1";
                        string obtenido = string.Join(",", new[]
                        {
                            probar(349.50m, completa, null), probar(699m, completa, "2"), probar(349.50m, completa, "2"), probar(699m, "'2026-08-10', NULL, 1", "2"),
                            probar(699m, "'2026-08-10', '2026-10-10', NULL", "2"), probar(699m, "'2026-08-10', '2026-10-10', 0", "2"), probar(0m, completa, "0"), probar(4543.50m, completa, "13")
                        });
                        // El 0 y el 13 incumplen el rango (el 0 también la coherencia: SQL Server informa solo de una).
                        if (!System.Text.RegularExpressions.Regex.IsMatch(obtenido, "^ok:1,ok:2,coherente,coherente,coherente,coherente,(rango|coherente),rango$"))
                            throw new Exception("Resultados: " + obtenido);
                    });

                    rolCaja = RolOperador.Recepcion;
                    SesionOperador.UsarContextoTemporal(opRecep, relojUtc); // la sesión anterior la restaura el using de fuera

                    Ejecutar(resultados, "SQL (#60): PagoButWindow cobra 3 periodos en las dos vistas, abre con 1 y conserva los periodos de un cobro pendiente al reabrir", () =>
                    {
                        EjecutarEnStaConDispatcher((registrarErrorNoControlado) =>
                        {
                            foreach (bool tactil in new[] { false, true })
                            {
                                long socio = crearSocio("Socio Ventana 60");
                                RegistroReferenciasCobroPendientes registro = new RegistroReferenciasCobroPendientes();
                                Func<PagoButWindow> abrir = () => new PagoButWindow(
                                    socio,
                                    new ControlReintentoCobro(registro),
                                    () => new Miembro_Conexion(runtimeConnectionString),
                                    () => new Membresias_conexion(runtimeConnectionString),
                                    (msg, title, btn, img) => MessageBoxResult.OK,
                                    modoTactil: tactil);
                                PagoButWindow win = abrir();
                                Membresias_agregar plan = ((List<Membresias_agregar>)win.cmbMembresias.ItemsSource).Find(p => p.id == idPlanMes60);
                                if (!Equals(win.cmbPeriodos.SelectedItem, 1))
                                    throw new Exception("La ventana no abre con un periodo.");
                                if (tactil)
                                {
                                    win.TocarPlan(plan);
                                    win.TocarPeriodos("3");
                                    win.TocarMedio("Efectivo");
                                    if (win.btnTactilCobrar.IsEnabled)
                                        throw new Exception("Permite cobrar 3 periodos sin efectivo.");
                                    win.TocarBillete("E");
                                    win.btnTactilCobrar.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                                }
                                else
                                {
                                    win.cmbMembresias.SelectedItem = plan;
                                    win.cmbPeriodos.SelectedItem = 3;
                                    win.cmbMedioPago.SelectedItem = "Efectivo";
                                    if (win.txtTotal.Text != 1048.50m.ToString("C", CultureInfo.CurrentCulture))
                                        throw new Exception("Total mostrado: " + win.txtTotal.Text);
                                    win.btnRevisarResumen.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                                }

                                string desglose = 1048.50m.ToString("C", CultureInfo.CurrentCulture) + " (3 periodos × " + 349.50m.ToString("C", CultureInfo.CurrentCulture) + ")";
                                if (win.Coordinador.EstadoActual != EstadoInterfazCobro.Resumen || win.cmbPeriodos.IsEnabled ||
                                    (tactil ? win.txtTactilResMonto : win.txtResumenMonto).Text != desglose)
                                    throw new Exception("tactil=" + tactil + ": resumen sin desglose (" + win.txtResumenMonto.Text + ").");
                                string fechaMostrada = (tactil ? win.txtTactilResFecha : win.txtResumenFecha).Text;
                                if (fechaMostrada != win.Coordinador.UltimoResumen.FechaPago.ToString("dd/MM/yyyy", CultureInfo.CurrentCulture))
                                    throw new Exception("tactil=" + tactil + ": el resumen no muestra la fecha de pago (" + fechaMostrada + ").");

                                // Primer intento sin respuesta: queda pendiente y se reabre la ventana.
                                ResumenCobro r = win.Coordinador.UltimoResumen;
                                ControlReintentoCobro previo = new ControlReintentoCobro(registro);
                                bool eraPendiente;
                                string referencia = previo.ObtenerOReutilizarReferenciaUnicaPorSocio(socio, r.IdMembresia, r.FechaPago, r.Monto, out eraPendiente);
                                previo.GuardarContextoPendiente(socio, r.IdMembresia, r.FechaPago, r.Monto, "Efectivo", r.CrearInstantaneaPlan());
                                miembrosRuntime.RegistrarReferenciaPendiente(socio, referencia);
                                win = abrir();
                                if (win.Coordinador.EstadoActual != EstadoInterfazCobro.ResultadoIncierto || !Equals(win.cmbPeriodos.SelectedItem, 3) || !win.Coordinador.MensajeEstado.Contains("3 periodos"))
                                    throw new Exception("tactil=" + tactil + ": al reabrir se perdió el número de periodos (" + win.Coordinador.MensajeEstado + ").");
                                (tactil ? win.btnTactilVerificar : win.btnVerificarCobro).RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                                EsperarFinCobroEnDispatcher(win, 15000);
                                (tactil ? win.btnTactilReintentar : win.btnReintentarMismaRef).RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                                EsperarFinCobroEnDispatcher(win, 15000);
                                ComprobanteInterno c = win.Coordinador.ComprobanteConfirmado;
                                if (!win.CobroConfirmado || c.Periodos != 3 || c.ReferenciaOperacion != referencia || win.txtCompMonto.Text != desglose || !estadoSocio(socio).StartsWith("1|1048.50|", StringComparison.Ordinal))
                                    throw new Exception("tactil=" + tactil + ": el reintento no cobró los 3 periodos una vez (" + win.Coordinador.MensajeEstado + ", " + estadoSocio(socio) + ").");
                            }
                        });
                    });

                    // ---- #107: la aplicación se cierra con un cobro sin respuesta ----
                    // Cada ventana recibe un registro de pendientes vacío, como un programa recién abierto u otro puesto.
                    Func<long, bool, PagoButWindow> abrirNueva = (socio, tactil) => new PagoButWindow(
                        socio,
                        new ControlReintentoCobro(new RegistroReferenciasCobroPendientes()),
                        () => new Miembro_Conexion(runtimeConnectionString),
                        () => new Membresias_conexion(runtimeConnectionString),
                        (msg, title, btn, img) => MessageBoxResult.OK,
                        modoTactil: tactil);
                    Action<Button> pulsar = boton => boton.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
                    Action<PagoButWindow> llegarAlResumen = win =>
                    {
                        win.cmbMembresias.SelectedItem = ((List<Membresias_agregar>)win.cmbMembresias.ItemsSource).Find(p => p.id == idPlanMes60);
                        win.cmbMedioPago.SelectedItem = "Tarjeta";
                        pulsar(win.btnRevisarResumen);
                        if (win.Coordinador.EstadoActual != EstadoInterfazCobro.Resumen)
                            throw new Exception("No se llegó al resumen: " + win.Coordinador.MensajeEstado);
                    };
                    Action<PagoButWindow, bool> confirmar = (win, tactil) =>
                    {
                        pulsar(tactil ? win.btnTactilConfirmar : win.btnConfirmarCobro);
                        EsperarFinCobroEnDispatcher(win, 15000);
                    };
                    Action<PagoButWindow, bool> continuar = (win, tactil) =>
                    {
                        pulsar(tactil ? win.btnTactilPrevioContinuar : win.btnCobroPrevioContinuar);
                        EsperarFinCobroEnDispatcher(win, 15000);
                    };
                    Func<PagoButWindow, bool, bool> avisa = (win, tactil) =>
                        win.Coordinador.AvisoCobroPrevio != null && !win.Coordinador.PuedeConfirmarResumen && !win.Coordinador.ControlesEdicionHabilitados &&
                        (tactil
                            ? win.tactilCobroPrevio.Visibility == Visibility.Visible && win.tactilSeleccion.Visibility != Visibility.Visible && win.tactilResumen.Visibility != Visibility.Visible && win.tactilIncierto.Visibility != Visibility.Visible
                            : win.panelCobroPrevio.Visibility == Visibility.Visible && win.panelSeleccion.Visibility != Visibility.Visible && win.panelResumen.Visibility != Visibility.Visible && win.panelIncierto.Visibility != Visibility.Visible);
                    // El otro proceso: emite la referencia y SQL confirma el cobro. Nadie recibe la respuesta.
                    Func<long, int, string> cobrarYCerrar = (socio, periodos) =>
                    {
                        Miembro_Conexion otro = new Miembro_Conexion(runtimeConnectionString);
                        ResumenCobro r = otro.PrepararResumenCobro(socio, idPlanMes60, DateTime.Today, periodos);
                        string referencia = CobroReferencia.GenerarNueva();
                        otro.RegistrarReferenciaPendiente(socio, referencia);
                        if (!otro.RegistrarPago(socio, idPlanMes60, r.FechaPago, r.Monto, referencia, "Efectivo", r.CrearInstantaneaPlan(), Reconocidos(otro, socio)))
                            throw new Exception("No se registró el cobro previo.");
                        return referencia;
                    };
                    Func<long, string> pagosDe = socio => string.Join("|", estadoSocio(socio).Split('|').Take(2));
                    Func<string, string, long> contar = (tabla, filtro) =>
                    {
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            return EjecutarEscalarLong(conn, "SELECT COUNT_BIG(*) FROM dbo." + tabla + " WHERE " + filtro + ";");
                        }
                    };

                    // Cobro real de otro puesto detenido con el socio ya bloqueado (espera el plan): «mientras» corre con él sin confirmar.
                    Action<long, long[], Action<long>, Action<long>> cobroEnPausa = (socio, reconocidos, mientras, alConfirmar) =>
                    {
                        Miembro_Conexion otro = new Miembro_Conexion(runtimeConnectionString);
                        ResumenCobro r = otro.PrepararResumenCobro(socio, idPlanMes60, DateTime.Today);
                        string referencia = CobroReferencia.GenerarNueva();
                        otro.RegistrarReferenciaPendiente(socio, referencia);
                        Task<bool> cobro;
                        using (SqlConnection hold = new SqlConnection(adminConnectionString))
                        {
                            hold.Open();
                            long spidHold = EjecutarEscalarLong(hold, "SELECT CAST(@@SPID AS BIGINT);");
                            using (SqlTransaction tx = hold.BeginTransaction())
                            {
                                using (SqlCommand cmd = new SqlCommand("SELECT id FROM dbo.Membresias WITH (XLOCK, ROWLOCK) WHERE id = @P;", hold, tx))
                                {
                                    cmd.Parameters.AddWithValue("@P", idPlanMes60);
                                    cmd.ExecuteScalar();
                                }
                                cobro = Task.Run(() => otro.RegistrarPago(socio, idPlanMes60, r.FechaPago, r.Monto, referencia, "Efectivo", r.CrearInstantaneaPlan(), reconocidos));
                                mientras(EsperarSpidBloqueadoPor(adminConnectionString, spidHold, cobro, "Cobro del otro puesto"));
                                tx.Commit();
                            }
                        }
                        if (!cobro.Wait(10000) || !cobro.Result)
                            throw new Exception("El cobro del otro puesto no terminó.");
                        alConfirmar(otro.UltimoResultadoPago.IdPago);
                    };

                    Ejecutar(resultados, "SQL (#107): si la aplicación se cierra tras el COMMIT, al reabrir las dos vistas avisan con los datos del cobro; «No cobrar» no lo repite y continuar permite otro", () =>
                    {
                        EjecutarEnStaConDispatcher((registrarErrorNoControlado) =>
                        {
                            foreach (bool tactil in new[] { false, true })
                            {
                                long socio = crearSocio("Socio Cierre 107");
                                string referencia = cobrarYCerrar(socio, 6);
                                PagoRegistrado pago = miembrosRuntime.VerificarPagoPendiente(socio, referencia);
                                DateTime registrado;
                                using (SqlConnection conn = new SqlConnection(adminConnectionString))
                                {
                                    conn.Open();
                                    // El reloj de este puesto de prueba marca otra fecha: la hora mostrada debe ser la del servidor.
                                    registrado = EjecutarEscalarDateTime(conn, "SELECT FechaEmisionUtc FROM dbo.ReferenciasCobroEmitidas WHERE ReferenciaOperacion = @R;", new SqlParameter("@R", referencia));
                                }

                                PagoButWindow win = abrirNueva(socio, tactil);
                                AbrirConComprobacion(win);
                                string texto = (tactil ? win.txtTactilCobroPrevioDetalle : win.txtCobroPrevioDetalle).Text;
                                string[] esperado =
                                {
                                    DateTime.SpecifyKind(registrado, DateTimeKind.Utc).ToLocalTime().ToString("dd/MM/yyyy 'a las' HH:mm", CultureInfo.CurrentCulture),
                                    pago.FolioComprobante, "Plan Mes 60", "Periodos: 6", 2097m.ToString("C", CultureInfo.CurrentCulture), "Efectivo", "recep.sql.comp"
                                };
                                if (!avisa(win, tactil) || !esperado.All(texto.Contains))
                                    throw new Exception("tactil=" + tactil + ": al reabrir no se avisó con los datos del cobro (" + texto + ").");

                                pulsar(tactil ? win.btnTactilPrevioCerrar : win.btnCobroPrevioCerrar);
                                if (pagosDe(socio) != "1|2097.00")
                                    throw new Exception("tactil=" + tactil + ": «No cobrar» cambió los pagos: " + estadoSocio(socio));

                                // Segundo cobro legítimo: se reconoce una vez y no se vuelve a preguntar por el mismo cobro.
                                win = abrirNueva(socio, tactil);
                                AbrirConComprobacion(win);
                                continuar(win, tactil);
                                if (win.Coordinador.AvisoCobroPrevio != null || !win.btnRevisarResumen.IsEnabled)
                                    throw new Exception("tactil=" + tactil + ": continuar no devolvió la captura.");
                                llegarAlResumen(win);
                                confirmar(win, tactil);
                                if (!win.CobroConfirmado || pagosDe(socio) != "2|2446.50")
                                    throw new Exception("tactil=" + tactil + ": el segundo cobro no quedó registrado una vez (" + win.Coordinador.MensajeEstado + ", " + estadoSocio(socio) + ").");
                            }
                        });
                    });

                    Ejecutar(resultados, "SQL (#107): un cobro hecho desde otro puesto con la ventana ya abierta se avisa al confirmar, sin cargo ni referencia nueva, y sin respuesta del servidor no se cobra", () =>
                    {
                        EjecutarEnStaConDispatcher((registrarErrorNoControlado) =>
                        {
                            foreach (bool tactil in new[] { false, true })
                            {
                                long socio = crearSocio("Socio Dos Puestos 107");
                                PagoButWindow win = abrirNueva(socio, tactil);
                                AbrirConComprobacion(win);
                                if (win.Coordinador.AvisoCobroPrevio != null)
                                    throw new Exception("tactil=" + tactil + ": avisó sin cobros previos.");
                                llegarAlResumen(win);
                                cobrarYCerrar(socio, 1);
                                confirmar(win, tactil);
                                if (!avisa(win, tactil) || win.Coordinador.EstadoActual != EstadoInterfazCobro.Resumen || pagosDe(socio) != "1|349.50" ||
                                    contar("ReferenciasCobroEmitidas", "IdMiembro = " + socio) != 1)
                                    throw new Exception("tactil=" + tactil + ": al confirmar no se detuvo antes de cobrar (Estado=" + win.Coordinador.EstadoActual + ", " + estadoSocio(socio) + ").");

                                // Tras reconocerlo, la vigencia del resumen ya no vale: el servidor la rechaza y se reconfirma. La referencia
                                // de ese rechazo queda emitida sin pago y no debe provocar un aviso falso.
                                continuar(win, tactil);
                                confirmar(win, tactil);
                                if (string.IsNullOrEmpty(win.Coordinador.AvisoPlanModificado) || pagosDe(socio) != "1|349.50")
                                    throw new Exception("tactil=" + tactil + ": se esperaba reconfirmar la vigencia (Estado=" + win.Coordinador.EstadoActual + ").");
                                confirmar(win, tactil);
                                if (!win.CobroConfirmado || pagosDe(socio) != "2|699.00")
                                    throw new Exception("tactil=" + tactil + ": la reconfirmación no cobró una vez (" + win.Coordinador.MensajeEstado + ", " + estadoSocio(socio) + ").");
                            }

                            long sinRed = crearSocio("Socio Sin Red 107");
                            string cs = runtimeConnectionString;
                            PagoButWindow corte = new PagoButWindow(
                                sinRed,
                                new ControlReintentoCobro(new RegistroReferenciasCobroPendientes()),
                                () => new Miembro_Conexion(cs),
                                () => new Membresias_conexion(runtimeConnectionString),
                                (msg, title, btn, img) => MessageBoxResult.OK);
                            llegarAlResumen(corte);
                            cs = "Server=127.0.0.1,1;Database=NoDebeAbrirSql;Integrated Security=True;Connection Timeout=1;";
                            confirmar(corte, false);
                            if (corte.Coordinador.EstadoActual != EstadoInterfazCobro.Seleccion || !pagosDe(sinRed).StartsWith("0|", StringComparison.Ordinal))
                                throw new Exception("Sin poder comprobar, el cobro no se detuvo (Estado=" + corte.Coordinador.EstadoActual + ").");
                        });
                    });

                    Ejecutar(resultados, "SQL (#107): dos puestos que comprueban a la vez no cobran los dos: el pago que aparece entre la comprobación y el registro revierte el segundo y se muestra", () =>
                    {
                        // Dos conexiones de la aplicación: B comprueba sin ver nada y registra mientras A tiene su cobro sin confirmar.
                        long socioCore = crearSocio("Socio Simultaneo 107");
                        Miembro_Conexion puestoB = new Miembro_Conexion(runtimeConnectionString);
                        ResumenCobro rb = puestoB.PrepararResumenCobro(socioCore, idPlanMes60, DateTime.Today);
                        AvisoCobroPrevio antes = puestoB.ConsultarCobrosPrevios(socioCore);
                        if (antes.Cobros.Count + antes.Referencias.Count != 0)
                            throw new Exception("B no debía ver nada al comprobar.");
                        string refB = CobroReferencia.GenerarNueva();
                        puestoB.RegistrarReferenciaPendiente(socioCore, refB);
                        long idA = 0;
                        Task<bool> cobroB = null;
                        cobroEnPausa(socioCore, new long[0], spidA =>
                        {
                            cobroB = Task.Run(() => puestoB.RegistrarPago(socioCore, idPlanMes60, rb.FechaPago, rb.Monto, refB, "Tarjeta", rb.CrearInstantaneaPlan(), new long[0]));
                            EsperarSpidBloqueadoPor(adminConnectionString, spidA, cobroB, "Cobro de B esperando al de A");
                        }, id => idA = id);
                        CobroPrevioSinReconocerException rechazo = null;
                        try { cobroB.Wait(10000); }
                        catch (AggregateException ex) { rechazo = ex.GetBaseException() as CobroPrevioSinReconocerException; }
                        if (rechazo == null || rechazo.Aviso.Cobros.Single().Id != idA || pagosDe(socioCore) != "1|349.50")
                            throw new Exception("B no se detuvo con el cobro de A (" + cobroB.Status + ", " + estadoSocio(socioCore) + ").");

                        // Reconocido el de A, B puede cobrar; y repetir su referencia devuelve su pago aunque no reconozca nada.
                        rb = puestoB.PrepararResumenCobro(socioCore, idPlanMes60, DateTime.Today);
                        if (!puestoB.RegistrarPago(socioCore, idPlanMes60, rb.FechaPago, rb.Monto, refB, "Tarjeta", rb.CrearInstantaneaPlan(), new[] { idA }))
                            throw new Exception("Con el cobro de A reconocido, B no pudo cobrar.");
                        long idB = puestoB.UltimoResultadoPago.IdPago;
                        Miembro_Conexion reintento = new Miembro_Conexion(runtimeConnectionString);
                        if (!reintento.RegistrarPago(socioCore, idPlanMes60, rb.FechaPago, rb.Monto, refB, "Tarjeta", rb.CrearInstantaneaPlan(), new long[0]) ||
                            !reintento.UltimoResultadoPago.FueReintentoIdempotente || reintento.UltimoResultadoPago.IdPago != idB || pagosDe(socioCore) != "2|699.00")
                            throw new Exception("El reintento con la misma referencia cambió: " + estadoSocio(socioCore));

                        // Sin orden fijado y sin indicar nada reconocido, como quien olvida el argumento: gane quien gane, el otro se detiene.
                        for (int vuelta = 0; vuelta < 5; vuelta++)
                        {
                            long socioCarrera = crearSocio("Socio Carrera Simultanea 107");
                            Miembro_Conexion[] puestos = { new Miembro_Conexion(runtimeConnectionString), new Miembro_Conexion(runtimeConnectionString) };
                            ResumenCobro mostrado = puestos[0].PrepararResumenCobro(socioCarrera, idPlanMes60, DateTime.Today);
                            string[] refs = { CobroReferencia.GenerarNueva(), CobroReferencia.GenerarNueva() };
                            string[] finales = new string[2];
                            using (Barrier salida = new Barrier(2))
                            {
                                Task[] carrera = Enumerable.Range(0, 2).Select(i => Task.Run(() =>
                                {
                                    puestos[i].RegistrarReferenciaPendiente(socioCarrera, refs[i]);
                                    if (!salida.SignalAndWait(10000))
                                        throw new TimeoutException("los dos puestos no se sincronizaron en 10 s y la carrera no se probó");
                                    try { finales[i] = puestos[i].RegistrarPago(socioCarrera, idPlanMes60, mostrado.FechaPago, mostrado.Monto, refs[i], "Efectivo", mostrado.CrearInstantaneaPlan()) ? "cobrado" : "rechazado"; }
                                    catch (CobroPrevioSinReconocerException ex) { finales[i] = ex.Aviso.Cobros.Single().ReferenciaOperacion == refs[1 - i] ? "detenido" : "otro cobro"; }
                                })).ToArray();
                                try { Task.WaitAll(carrera); }
                                catch (AggregateException ex) { throw new Exception("Vuelta " + vuelta + ": " + string.Join("; ", ex.InnerExceptions.Select(x => x.Message).Distinct())); }
                            }
                            if (string.Join(",", finales.OrderBy(x => x)) != "cobrado,detenido" || pagosDe(socioCarrera) != "1|349.50")
                                throw new Exception("Vuelta " + vuelta + ": " + string.Join(",", finales) + ", " + estadoSocio(socioCarrera));
                        }

                        // Ventana real: pasa su comprobación y queda detenida al emitir; entonces otra conexión registra el pago. No toca la
                        // vigencia, para que solo pueda detenerla la comprobación dentro de la transacción.
                        EjecutarEnStaConDispatcher((registrarErrorNoControlado) =>
                        {
                            foreach (bool tactil in new[] { false, true })
                            {
                                long socio = crearSocio("Socio Entre Medias 107");
                                PagoButWindow win = abrirNueva(socio, tactil);
                                AbrirConComprobacion(win);
                                llegarAlResumen(win);
                                using (SqlConnection hold = new SqlConnection(adminConnectionString))
                                using (SqlConnection monitor = new SqlConnection(adminConnectionString))
                                {
                                    hold.Open();
                                    monitor.Open();
                                    long spid = EjecutarEscalarLong(hold, "SELECT CAST(@@SPID AS BIGINT);");
                                    using (SqlTransaction tx = hold.BeginTransaction())
                                    {
                                        using (SqlCommand cmd = new SqlCommand("UPDATE dbo.SesionesOperador SET EmitidaUtc = EmitidaUtc WHERE OperadorId = @O;", hold, tx))
                                        {
                                            cmd.Parameters.AddWithValue("@O", recepcionOperadorId);
                                            cmd.ExecuteNonQuery();
                                        }

                                        pulsar(tactil ? win.btnTactilConfirmar : win.btnConfirmarCobro);
                                        DateTime limite = DateTime.UtcNow.AddSeconds(15);
                                        while (EjecutarEscalarLong(monitor, "SELECT COUNT_BIG(*) FROM sys.dm_exec_requests WHERE blocking_session_id = @S;", new SqlParameter("@S", (int)spid)) == 0)
                                        {
                                            if (DateTime.UtcNow > limite || !win.CobroEnCurso)
                                                throw new Exception("tactil=" + tactil + ": la ventana no llegó a emitir (" + win.Coordinador.MensajeEstado + ").");
                                            DrenarDispatcher(Dispatcher.CurrentDispatcher, 30);
                                        }

                                        using (SqlCommand cmd = new SqlCommand(@"
                                            DECLARE @R NVARCHAR(64) = CONVERT(NVARCHAR(64), NEWID());
                                            INSERT INTO dbo.ReferenciasCobroEmitidas (ReferenciaOperacion, IdMiembro, OperadorId, OperadorUsuario) VALUES (@R, @S, @O, N'recep.sql.comp');
                                            INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico, NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico,
                                                UnidadDuracionHistorico, MedioPago, OperadorId, OperadorUsuario, VigenciaInicioHistorico, VigenciaFinHistorico, AplicaVigencia)
                                            VALUES (@P, @S, CONVERT(DATE, GETDATE()), 349.50, @R, N'Socio', N'Plan Mes 60', 349.50, 1, N'Meses', N'Efectivo', @O, N'recep.sql.comp', '2026-08-10', '2026-09-10', 1);", hold, tx))
                                        {
                                            cmd.Parameters.AddWithValue("@S", socio);
                                            cmd.Parameters.AddWithValue("@P", idPlanMes60);
                                            cmd.Parameters.AddWithValue("@O", recepcionOperadorId);
                                            cmd.ExecuteNonQuery();
                                        }
                                        tx.Commit();
                                    }
                                }

                                EsperarFinCobroEnDispatcher(win, 15000);
                                if (!avisa(win, tactil) || win.Coordinador.AvisoCobroPrevio.Cobros.Count != 1 || win.Coordinador.EstadoActual != EstadoInterfazCobro.Resumen || pagosDe(socio) != "1|349.50")
                                    throw new Exception("tactil=" + tactil + ": el pago aparecido entre medias no detuvo el cobro (Estado=" + win.Coordinador.EstadoActual + ", " + win.Coordinador.MensajeEstado + ", " + estadoSocio(socio) + ").");
                                continuar(win, tactil);
                                confirmar(win, tactil);
                                if (!win.CobroConfirmado || pagosDe(socio) != "2|699.00")
                                    throw new Exception("tactil=" + tactil + ": reconocido el cobro, no se pudo hacer el segundo (" + win.Coordinador.MensajeEstado + ", " + estadoSocio(socio) + ").");
                            }
                        });
                    });

                    Ejecutar(resultados, "SQL (#107): una referencia emitida sin pago se avisa; recién emitida no se anula, porque otro puesto puede estar cobrando, y pasado el margen sí; si se cobró entretanto no se anula y se avisa del cobro", () =>
                    {
                        EjecutarEnStaConDispatcher((registrarErrorNoControlado) =>
                        {
                            foreach (bool tactil in new[] { false, true })
                            {
                                long socio = crearSocio("Socio Intento 107");
                                Miembro_Conexion otro = new Miembro_Conexion(runtimeConnectionString);
                                ResumenCobro r = otro.PrepararResumenCobro(socio, idPlanMes60, DateTime.Today);
                                string perdida = CobroReferencia.GenerarNueva();
                                otro.RegistrarReferenciaPendiente(socio, perdida);

                                PagoButWindow win = abrirNueva(socio, tactil);
                                AbrirConComprobacion(win);
                                if (!avisa(win, tactil) || !(tactil ? win.txtTactilCobroPrevioDetalle : win.txtCobroPrevioDetalle).Text.Contains(perdida))
                                    throw new Exception("tactil=" + tactil + ": no se avisó del intento sin terminar.");
                                continuar(win, tactil);
                                AssertLanza<ReferenciaRecienEmitidaException>(() => miembrosRuntime.AnularReferenciaPendiente(socio, perdida, "Prueba 107", true));
                                if (!avisa(win, tactil) || !win.Coordinador.AvisoCobroPrevio.HayCobroEnCurso || contar("ReferenciasCobroAnuladas", "IdMiembro = " + socio) != 0)
                                    throw new Exception("tactil=" + tactil + ": se pudo anular o saltar un intento recién emitido.");
                                envejecerIntentos(socio);
                                continuar(win, tactil);   // vuelve a comprobar: ya no puede estar en curso
                                if (!avisa(win, tactil) || win.Coordinador.AvisoCobroPrevio.HayCobroEnCurso)
                                    throw new Exception("tactil=" + tactil + ": pasado el margen no se ofreció anular.");
                                continuar(win, tactil);
                                if (win.Coordinador.AvisoCobroPrevio != null || contar("ReferenciasCobroAnuladas", "ReferenciaOperacion = N'" + perdida + "' AND IdMiembro = " + socio) != 1)
                                    throw new Exception("tactil=" + tactil + ": continuar no anuló el intento.");
                                AssertLanza<ReferenciaCobroAnuladaException>(() => otro.RegistrarPago(socio, idPlanMes60, r.FechaPago, r.Monto, perdida, "Efectivo", r.CrearInstantaneaPlan()));
                                llegarAlResumen(win);
                                confirmar(win, tactil);
                                if (!win.CobroConfirmado || pagosDe(socio) != "1|349.50")
                                    throw new Exception("tactil=" + tactil + ": no se cobró una sola vez tras anular (" + estadoSocio(socio) + ").");

                                // A tiene el dinero y acaba de emitir: B insiste, A cobra sin tropiezo y B ve ese cobro.
                                long enCurso = crearSocio("Socio En Curso 107");
                                r = otro.PrepararResumenCobro(enCurso, idPlanMes60, DateTime.Today);
                                string deA = CobroReferencia.GenerarNueva();
                                otro.RegistrarReferenciaPendiente(enCurso, deA);
                                win = abrirNueva(enCurso, tactil);
                                AbrirConComprobacion(win);
                                continuar(win, tactil);
                                if (!otro.RegistrarPago(enCurso, idPlanMes60, r.FechaPago, r.Monto, deA, "Efectivo", r.CrearInstantaneaPlan(), new long[0]))
                                    throw new Exception("tactil=" + tactil + ": B impidió el cobro en curso de A.");
                                continuar(win, tactil);
                                if (!avisa(win, tactil) || win.Coordinador.AvisoCobroPrevio.Cobros.Count != 1 || win.Coordinador.AvisoCobroPrevio.Referencias.Count != 0 || pagosDe(enCurso) != "1|349.50")
                                    throw new Exception("tactil=" + tactil + ": al volver a comprobar no se mostró el cobro de A.");

                                long carrera = crearSocio("Socio Carrera 107");
                                r = otro.PrepararResumenCobro(carrera, idPlanMes60, DateTime.Today);
                                string viva = CobroReferencia.GenerarNueva();
                                otro.RegistrarReferenciaPendiente(carrera, viva);
                                envejecerIntentos(carrera);
                                win = abrirNueva(carrera, tactil);
                                AbrirConComprobacion(win);
                                otro.RegistrarPago(carrera, idPlanMes60, r.FechaPago, r.Monto, viva, "Efectivo", r.CrearInstantaneaPlan());
                                continuar(win, tactil);
                                if (!avisa(win, tactil) || win.Coordinador.AvisoCobroPrevio.Cobros.Count != 1 || win.Coordinador.AvisoCobroPrevio.Referencias.Count != 0 ||
                                    contar("ReferenciasCobroAnuladas", "ReferenciaOperacion = N'" + viva + "'") != 0 || pagosDe(carrera) != "1|349.50")
                                    throw new Exception("tactil=" + tactil + ": el cobro terminado entretanto no se avisó (" + estadoSocio(carrera) + ").");
                            }
                        });
                    });

                    Ejecutar(resultados, "SQL (#107): reintentar una pendiente avisa de lo cobrado después y no de lo que ya se reconoció al confirmarla", () =>
                    {
                        EjecutarEnStaConDispatcher((registrarErrorNoControlado) =>
                        {
                            foreach (bool cobroPosterior in new[] { false, true })
                            {
                                long socio = crearSocio("Socio Reintento 107");
                                long idPrevio = miembrosRuntime.VerificarPagoPendiente(socio, cobrarYCerrar(socio, 1)).Id;
                                RegistroReferenciasCobroPendientes registro = new RegistroReferenciasCobroPendientes();
                                ControlReintentoCobro ctrl = new ControlReintentoCobro(registro);
                                ResumenCobro r = miembrosRuntime.PrepararResumenCobro(socio, idPlanMes60, DateTime.Today);
                                bool eraPendiente;
                                string propia = ctrl.ObtenerOReutilizarReferenciaUnicaPorSocio(socio, r.IdMembresia, r.FechaPago, r.Monto, out eraPendiente);
                                ctrl.GuardarContextoPendiente(socio, r.IdMembresia, r.FechaPago, r.Monto, "Tarjeta", r.CrearInstantaneaPlan());
                                ctrl.GuardarCobrosReconocidos(propia, new[] { idPrevio });
                                miembrosRuntime.RegistrarReferenciaPendiente(socio, propia);
                                PagoButWindow win = new PagoButWindow(socio, new ControlReintentoCobro(registro), () => new Miembro_Conexion(runtimeConnectionString),
                                    () => new Membresias_conexion(runtimeConnectionString), (msg, title, btn, img) => MessageBoxResult.OK);
                                AbrirConComprobacion(win);
                                pulsar(win.btnVerificarCobro);
                                EsperarFinCobroEnDispatcher(win, 15000);
                                if (cobroPosterior)
                                    cobrarYCerrar(socio, 1);
                                pulsar(win.btnReintentarMismaRef);
                                EsperarFinCobroEnDispatcher(win, 15000);
                                bool correcto = cobroPosterior
                                    ? avisa(win, false) && win.Coordinador.AvisoCobroPrevio.Cobros.Count == 1 && win.Coordinador.EstadoActual == EstadoInterfazCobro.ResultadoIncierto
                                    : win.CobroConfirmado && win.Coordinador.ComprobanteConfirmado.ReferenciaOperacion == propia;
                                if (!correcto || pagosDe(socio) != "2|699.00")
                                    throw new Exception("cobroPosterior=" + cobroPosterior + ": Estado=" + win.Coordinador.EstadoActual + ", " + win.Coordinador.MensajeEstado + ", " + estadoSocio(socio));
                            }
                        });
                    });

                    Ejecutar(resultados, "SQL (#107): la consulta usa 12 horas del servidor aunque el reloj del puesto esté mal, no mezcla socios ni referencias resueltas y espera a un cobro en curso", () =>
                    {
                        long socio = crearSocio("Socio Ventana Horas 107"), ajeno = crearSocio("Socio Ajeno 107");
                        cobrarYCerrar(ajeno, 1);
                        string referencia = cobrarYCerrar(socio, 1);
                        string anulada = CobroReferencia.GenerarNueva(), suelta = CobroReferencia.GenerarNueva();
                        miembrosRuntime.RegistrarReferenciaPendiente(socio, anulada);
                        miembrosRuntime.AnularReferenciaPendiente(socio, anulada, "Prueba 107");
                        miembrosRuntime.RegistrarReferenciaPendiente(socio, suelta);
                        long idPago = miembrosRuntime.VerificarPagoPendiente(socio, referencia).Id;
                        Action<int, int, int> envejecer = (horasEmision, horasAuditoria, horasSuelta) =>
                        {
                            using (SqlConnection conn = new SqlConnection(adminConnectionString))
                            {
                                conn.Open();
                                EjecutarEscalarObj(conn, @"
                                    UPDATE dbo.AuditoriaOperaciones SET fechaUtc = DATEADD(HOUR, -@A, SYSUTCDATETIME()) WHERE operacion = N'COBRO_PLAN' AND entidadId = @Id;
                                    UPDATE dbo.ReferenciasCobroEmitidas SET FechaEmisionUtc = DATEADD(HOUR, -@E, SYSUTCDATETIME()) WHERE ReferenciaOperacion = @P;
                                    UPDATE dbo.ReferenciasCobroEmitidas SET FechaEmisionUtc = DATEADD(HOUR, -@S, SYSUTCDATETIME()) WHERE ReferenciaOperacion = @R;",
                                    new SqlParameter("@A", horasAuditoria), new SqlParameter("@Id", idPago), new SqlParameter("@E", horasEmision), new SqlParameter("@P", referencia),
                                    new SqlParameter("@S", horasSuelta), new SqlParameter("@R", suelta));
                            }
                        };
                        Func<string, string> consultar = propia =>
                        {
                            AvisoCobroPrevio a = miembrosRuntime.ConsultarCobrosPrevios(socio, propia);
                            return string.Join(",", a.Cobros.Select(c => c.ReferenciaOperacion == referencia ? "pago" : "otro")) + "|" +
                                string.Join(",", a.Referencias.Select(x => x.ReferenciaOperacion == suelta ? "suelta" : "otra"));
                        };

                        List<string> obtenido = new List<string>();
                        obtenido.Add(consultar(null));
                        // El reloj de este puesto de prueba marca otra fecha: la auditoría del cobro debe llevar la del servidor.
                        if (contar("AuditoriaOperaciones", "operacion = N'COBRO_PLAN' AND entidadId = " + idPago + " AND ABS(DATEDIFF(MINUTE, fechaUtc, SYSUTCDATETIME())) <= 2") != 1)
                            throw new Exception("La auditoría del cobro lleva el reloj del puesto.");
                        envejecer(11, 11, 11);
                        obtenido.Add(consultar(null));
                        envejecer(13, 13, 13);           // por debajo de las 24 h de un plan de un día
                        obtenido.Add(consultar(null));
                        envejecer(13, 1, 13);            // referencia de ayer que se reintentó y cobró hace una hora
                        obtenido.Add(consultar(null));
                        envejecer(13, -30, 13);          // lo mismo, registrado por una versión anterior con el reloj 30 h adelantado
                        obtenido.Add(consultar(null));
                        envejecer(48, 48, 72);           // pendiente de hace 3 días y cobro posterior a ella
                        obtenido.Add(consultar(suelta));
                        envejecer(96, 96, 72);           // el cobro ya constaba cuando se emitió
                        obtenido.Add(consultar(suelta));
                        if (string.Join(" ", obtenido) != "pago|suelta pago|suelta | pago| pago| pago| |")
                            throw new Exception("Resultados: " + string.Join(" ", obtenido));

                        envejecer(0, 0, 0);
                        long idEnCurso = 0;
                        Task<AvisoCobroPrevio> tarea = null;
                        cobroEnPausa(socio, new[] { idPago }, spidA =>
                        {
                            tarea = Task.Run(() => miembrosRuntime.ConsultarCobrosPrevios(socio));
                            EsperarSpidBloqueadoPor(adminConnectionString, spidA, tarea, "ConsultarCobrosPrevios esperando a un cobro en curso");
                        }, id => idEnCurso = id);
                        if (!tarea.Result.Cobros.Any(c => c.Id == idEnCurso))
                            throw new Exception("La consulta no vio el cobro por el que esperó.");
                    });

                    // ---- #120: la sesión cambia entre dos pasos del cobro ----
                    // El relevo ocurre cuando ya se autorizaron «tras» operaciones: al reanudar la ventana después de la última o, si aún
                    // no hubo ninguna en segundo plano, al crear la conexión. Sin esperas: siempre en el mismo punto.
                    // «entra» es quien inicia sesión en ese momento; null: nadie, sino que se corta la conexión.
                    Action<string, int, EstadoInterfazCobro, int, int, OperadorAutenticado, int> probarRelevoCon = (accion, tras, estado, pagos, anuladas, entra, intentos) =>
                    {
                        Func<long, OperadorResumen> validador = id => id == recepcionOperadorId
                            ? new OperadorResumen(id, "recep.sql.comp", "Recepcion SQL Comprobantes", RolOperador.Recepcion, true, false, relojUtc)
                            : new OperadorResumen(id, "admin.sql.comp", "Admin SQL Comprobantes", RolOperador.Admin, true, false, relojUtc);
                        int autorizadas = 0;
                        bool vigilar = false, relevado = false, cortado = false;
                        bool mismoOperador = entra != null && entra.Id == recepcionOperadorId;
                        Action relevarSiToca = () =>
                        {
                            if (!vigilar || relevado || Volatile.Read(ref autorizadas) != tras) return;
                            relevado = true;
                            if (entra != null) SesionOperador.Iniciar(entra, relojUtc);
                            else cortado = true;
                        };
                        Autorizacion.ConfigurarValidadorOperador(id =>
                        {
                            if (vigilar && cortado) throw new InvalidOperationException("corte de red de prueba");
                            if (vigilar) Interlocked.Increment(ref autorizadas);
                            return validador(id);
                        });
                        try
                        {
                            using (SesionOperador.UsarContextoTemporal(opRecep, relojUtc))
                            EjecutarEnStaConDispatcher((registrarErrorNoControlado) =>
                            {
                                SynchronizationContext.SetSynchronizationContext(new ContextoConRelevo(Dispatcher.CurrentDispatcher, relevarSiToca));
                                long socio = crearSocio("Socio Relevo 120");
                                ControlReintentoCobro ctrl = new ControlReintentoCobro(new RegistroReferenciasCobroPendientes());
                                string referencia = null;
                                if (accion == "continuar")
                                {
                                    for (int i = 0; i < intentos; i++)
                                        miembrosRuntime.RegistrarReferenciaPendiente(socio, CobroReferencia.GenerarNueva());
                                    envejecerIntentos(socio);
                                }
                                else if (accion != "cobrar" && accion != "abrir")
                                {
                                    // Un intento anterior del mismo operador que quedó sin respuesta, cobrado o no.
                                    ResumenCobro r = miembrosRuntime.PrepararResumenCobro(socio, idPlanMes60, DateTime.Today);
                                    bool eraPendiente;
                                    referencia = ctrl.ObtenerOReutilizarReferenciaUnicaPorSocio(socio, r.IdMembresia, r.FechaPago, r.Monto, out eraPendiente);
                                    ctrl.GuardarContextoPendiente(socio, r.IdMembresia, r.FechaPago, r.Monto, "Tarjeta", r.CrearInstantaneaPlan());
                                    miembrosRuntime.RegistrarReferenciaPendiente(socio, referencia);
                                    if (pagos == 1)
                                        miembrosRuntime.RegistrarPago(socio, r.IdMembresia, r.FechaPago, r.Monto, referencia, "Tarjeta", r.CrearInstantaneaPlan());
                                }

                                string ultimoMensaje = null;
                                Func<PagoButWindow> abrir = () => new PagoButWindow(
                                    socio,
                                    ctrl,
                                    () => { relevarSiToca(); return new Miembro_Conexion(runtimeConnectionString); },
                                    () => new Membresias_conexion(runtimeConnectionString),
                                    (msg, title, btn, img) => { ultimoMensaje = msg; return MessageBoxResult.Yes; });
                                PagoButWindow win = abrir();
                                Action<bool, string> exigir = (correcto, detalle) =>
                                {
                                    if (!correcto)
                                        throw new Exception(accion + ", relevo tras " + tras + ": " + detalle + " (Estado=" + win.Coordinador.EstadoActual + ", " + win.Coordinador.MensajeEstado + ", " + estadoSocio(socio) + ").");
                                };
                                if (accion == "cobrar") llegarAlResumen(win);
                                if (accion == "reintentar") win.Coordinador.RegistrarVerificacionNoEncontrado();
                                if (accion == "continuar") AbrirConComprobacion(win);
                                string[] previas = accion == "continuar" ? win.Coordinador.AvisoCobroPrevio.Referencias.Select(x => x.ReferenciaOperacion).ToArray() : new string[0];

                                vigilar = true;
                                if (accion == "abrir")
                                {
                                    AssertLanza<AutorizacionException>(() => AbrirConComprobacion(win));
                                }
                                else
                                {
                                    pulsar(accion == "cobrar" ? win.btnConfirmarCobro : accion == "reintentar" ? win.btnReintentarMismaRef : accion == "verificar" ? win.btnVerificarCobro :
                                        accion == "anular" ? win.btnAnularPendiente : win.btnCobroPrevioContinuar);
                                    EsperarFinCobroEnDispatcher(win, 15000);
                                }
                                vigilar = false;

                                exigir(relevado && !win.CobroEnCurso && SesionOperador.Actual != null && SesionOperador.Actual.Id == (entra ?? opRecep).Id, "no hubo relevo o afectó a quien entró");
                                exigir(win.Coordinador.EstadoActual == estado && pagosDe(socio).StartsWith(pagos + "|", StringComparison.Ordinal) &&
                                    contar("ReferenciasCobroAnuladas", "IdMiembro = " + socio) == anuladas, "estado inesperado");
                                string deQuienEntro = "IdMiembro = " + socio + " AND OperadorId = " + adminOperadorId;
                                exigir(contar("Pagos", deQuienEntro) + contar("ReferenciasCobroEmitidas", deQuienEntro) + contar("ReferenciasCobroAnuladas", deQuienEntro) == 0, "quedó algo a nombre de quien entró");
                                if (accion == "continuar")
                                {
                                    // El aviso ya no presenta como pendiente lo que SQL anuló: dice qué quedó anulado y qué no.
                                    AvisoCobroPrevio aMedias = win.Coordinador.AvisoCobroPrevio;
                                    exigir(aMedias != null && aMedias.RevisionIncompleta != null, "se dio por revisado el intento anterior");
                                    string[] hechas = previas.Where(x => contar("ReferenciasCobroAnuladas", "ReferenciaOperacion = N'" + x + "'") == 1).ToArray();
                                    string[] faltan = previas.Except(hechas).ToArray();
                                    Func<string, bool> loCuenta = texto => texto != null &&
                                        (hechas.Length == 0 ? !texto.Contains("Anulado, sin ningún cargo:") : texto.Contains("Anulado, sin ningún cargo: " + string.Join(", ", hechas))) &&
                                        (faltan.Length == 0 || texto.Contains((entra != null ? "Sin anular: " : "Sin confirmar si se anuló: ") + string.Join(", ", faltan)));
                                    exigir(previas.Length == intentos && aMedias.Referencias.Select(x => x.ReferenciaOperacion).SequenceEqual(faltan) &&
                                        loCuenta(win.txtCobroPrevioDetalle.Text) && loCuenta(ultimoMensaje), "el aviso no dice qué quedó anulado: " + win.txtCobroPrevioDetalle.Text + " / " + ultimoMensaje);
                                    exigir(!win.txtCobroPrevioDetalle.Text.Contains("sin ningún cargo registrado") && (faltan.Length == 0 || win.txtCobroPrevioDetalle.Text.Contains("sin comprobar si ya se cobró")), "se afirmó que no hay cargo sin haberlo comprobado");
                                    exigir(Equals(win.btnCobroPrevioContinuar.Content, "Volver a comprobar"), "se ofreció continuar con datos sin comprobar");

                                    // Volver a comprobar no anula nada: pregunta al servidor y solo muestra lo que de verdad falta.
                                    continuar(win, false);
                                    AvisoCobroPrevio alDia = win.Coordinador.AvisoCobroPrevio;
                                    exigir(contar("ReferenciasCobroAnuladas", "IdMiembro = " + socio) == anuladas, "volver a comprobar anuló algo");
                                    exigir(faltan.Length == 0 ? alDia == null : alDia != null && alDia.RevisionIncompleta == null && alDia.Referencias.Select(x => x.ReferenciaOperacion).SequenceEqual(faltan), "el aviso no se puso al día");
                                    if (faltan.Length > 0) continuar(win, false);
                                    exigir(win.Coordinador.AvisoCobroPrevio == null && win.btnRevisarResumen.IsEnabled && contar("ReferenciasCobroAnuladas", "IdMiembro = " + socio) == intentos &&
                                        pagosDe(socio).StartsWith("0|", StringComparison.Ordinal), "no se terminó de revisar");
                                    return;
                                }

                                ClaveOperacionCobro clave;
                                string pendiente;
                                bool hayPendiente = ctrl.TryObtenerPendientePorSocio(socio, out clave, out pendiente);
                                exigir(hayPendiente == (estado == EstadoInterfazCobro.ResultadoIncierto), "pendiente=" + hayPendiente);
                                string enPantalla = hayPendiente ? win.txtInciertoDetalle.Text : win.txtEstadoDetalle.Text;
                                if (accion == "cobrar" && estado != EstadoInterfazCobro.Confirmado)
                                    exigir(enPantalla == ultimoMensaje && enPantalla.Contains(hayPendiente ? "no confirmó el cobro" : "no se confirmó y no hay ningún cargo") &&
                                        enPantalla.Contains("la sesión cambió") && !enPantalla.Contains("Inicia sesión"), "el texto no dice que no se confirmó: " + enPantalla);
                                if (!hayPendiente) return;
                                exigir(enPantalla == ultimoMensaje && enPantalla.Contains("«Verificar estado del cobro»") && enPantalla.Contains("reintentarlo con la misma referencia"), "el texto no dice qué hacer: " + enPantalla);
                                exigir(win.Coordinador.ReferenciaIncierta == pendiente && (referencia == null || pendiente == referencia) &&
                                    !win.Coordinador.PuedeReintentarMismaReferencia && win.Coordinador.PuedeVerificarPendiente && win.Coordinador.PuedeAnularPendiente, "no quedó por verificar");

                                // Quien entró lo verifica y, solo si no existe, lo confirma en su sesión: un único cargo. Si es el mismo operador, desde
                                // la misma ventana; otro la vuelve a abrir.
                                if (!mismoOperador) win = abrir();
                                pulsar(win.btnVerificarCobro);
                                EsperarFinCobroEnDispatcher(win, 15000);
                                if (pagos == 0)
                                {
                                    exigir(win.Coordinador.PuedeReintentarMismaReferencia, "no se pudo verificar");
                                    pulsar(win.btnReintentarMismaRef);
                                    EsperarFinCobroEnDispatcher(win, 15000);
                                }
                                exigir(win.CobroConfirmado && pagosDe(socio) == "1|349.50" && contar("Pagos", "ReferenciaOperacion = N'" + pendiente + "' AND OperadorId = " +
                                    (pagos == 0 ? entra.Id : recepcionOperadorId)) == 1, "no se resolvió con un solo cargo");
                            });
                        }
                        finally
                        {
                            Autorizacion.ConfigurarValidadorOperador(validador);
                        }
                    };

                    Action<string, int, EstadoInterfazCobro, int, int> probarRelevo = (accion, tras, estado, pagos, anuladas) => probarRelevoCon(accion, tras, estado, pagos, anuladas, opAdmin, 1);

                    EstadoInterfazCobro porVerificar = EstadoInterfazCobro.ResultadoIncierto;
                    Ejecutar(resultados, "SQL (#120): relevo antes de comprobar cobros previos: no se emite ni se cobra nada", () => probarRelevo("cobrar", 1, EstadoInterfazCobro.Seleccion, 0, 0));
                    Ejecutar(resultados, "SQL (#120): relevo antes de emitir la referencia: sin cargo y pendiente de verificar", () => probarRelevo("cobrar", 2, porVerificar, 0, 0));
                    Ejecutar(resultados, "SQL (#120): relevo entre la emisión y RegistrarPago: el cobro no queda a nombre de quien entró, sino pendiente de verificar", () => probarRelevo("cobrar", 3, porVerificar, 0, 0));
                    Ejecutar(resultados, "SQL (#120): relevo con el cobro ya confirmado en SQL: se muestra confirmado, a nombre de quien cobró", () => probarRelevo("cobrar", 4, EstadoInterfazCobro.Confirmado, 1, 0));
                    foreach (int tras in new[] { 1, 2, 3, 4 })
                        Ejecutar(resultados, "SQL (#120): relevo en el reintento de una pendiente, tras " + tras + " de sus 5 autorizaciones: sin cargo y sigue pendiente", () => probarRelevo("reintentar", tras, porVerificar, 0, 0));
                    Ejecutar(resultados, "SQL (#120): relevo al reintentar una pendiente que ya se cobró: no se da por no cobrada ni se cobra otra vez", () => probarRelevo("reintentar", 1, porVerificar, 1, 0));
                    Ejecutar(resultados, "SQL (#120): relevo al verificar una pendiente sin cobrar: no se ofrece reintentarla sin verificar", () => probarRelevo("verificar", 1, porVerificar, 0, 0));
                    Ejecutar(resultados, "SQL (#120): relevo al verificar una pendiente ya cobrada: sigue por verificar y no se cobra otra vez", () => probarRelevo("verificar", 1, porVerificar, 1, 0));
                    Ejecutar(resultados, "SQL (#120): relevo antes de anular la pendiente: no se anula", () => probarRelevo("anular", 1, porVerificar, 0, 0));
                    Ejecutar(resultados, "SQL (#120): relevo antes de anular el intento de otro puesto: no se anula y el aviso lo dice", () => probarRelevo("continuar", 0, EstadoInterfazCobro.Seleccion, 0, 0));
                    Ejecutar(resultados, "SQL (#120): relevo tras anular el único intento y antes de volver a consultar: el aviso dice que quedó anulado", () => probarRelevo("continuar", 1, EstadoInterfazCobro.Seleccion, 0, 1));
                    Ejecutar(resultados, "SQL (#120): relevo entre dos anulaciones: el aviso dice cuál quedó anulada y cuál no, y solo ofrece volver a comprobar", () => probarRelevoCon("continuar", 1, EstadoInterfazCobro.Seleccion, 0, 1, opAdmin, 2));
                    Ejecutar(resultados, "SQL (#120): si vuelve a entrar el mismo operador entre dos anulaciones, el aviso también queda al día", () => probarRelevoCon("continuar", 1, EstadoInterfazCobro.Seleccion, 0, 1, opRecep, 2));
                    Ejecutar(resultados, "SQL (#120): si se corta la conexión entre dos anulaciones, el aviso dice cuál quedó anulada y cuál está sin confirmar", () => probarRelevoCon("continuar", 1, EstadoInterfazCobro.Seleccion, 0, 1, null, 2));
                    foreach (int tras in new[] { 2, 3 })
                        Ejecutar(resultados, "SQL (#120): el mismo operador vuelve a entrar antes de " + (tras == 2 ? "emitir" : "RegistrarPago") + ": no se confirma y lo resuelve en la misma ventana con un solo cargo", () => probarRelevoCon("cobrar", tras, porVerificar, 0, 0, opRecep, 1));
                    Ejecutar(resultados, "SQL (#120): el mismo operador vuelve a entrar al reintentar una pendiente ya cobrada: al verificarla ve su comprobante, sin otro cargo", () => probarRelevoCon("reintentar", 1, porVerificar, 1, 0, opRecep, 1));
                    Ejecutar(resultados, "SQL (#120): relevo al abrir el cobro: la comprobación no se hace en la sesión de quien entró", () => probarRelevo("abrir", 0, EstadoInterfazCobro.Seleccion, 0, 0));

                    // ---- #78: recepción cobra siempre con la fecha del día; solo administración puede usar otra ----
                    // Mover la zona del gimnasio de UTC-12 a UTC+14 cambia de día en el servidor a cualquier hora: es la medianoche, sin esperarla.
                    Action<string> fijarZona = zona =>
                    {
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            EjecutarEscalarObj(conn, "DELETE FROM dbo.ConfiguracionGimnasio WHERE Clave = N'ZonaHorariaGimnasio'; IF @Z <> N'' INSERT INTO dbo.ConfiguracionGimnasio (Clave, Valor) VALUES (N'ZonaHorariaGimnasio', @Z);",
                                new SqlParameter("@Z", zona));
                        }
                    };
                    string zonaPrevia;
                    using (SqlConnection conn = new SqlConnection(adminConnectionString))
                    {
                        conn.Open();
                        zonaPrevia = EjecutarEscalarObj(conn, "SELECT Valor FROM dbo.ConfiguracionGimnasio WHERE Clave = N'ZonaHorariaGimnasio';") as string ?? string.Empty;
                    }
                    const string zonaAntes = "Dateline Standard Time", zonaDespues = "Line Islands Standard Time";
                    Func<long, long> escrito = socio => contar("Pagos", "IdMiembro = " + socio) + contar("ReferenciasCobroEmitidas", "IdMiembro = " + socio) +
                        contar("Miembros", "id = " + socio + " AND fechaFin IS NOT NULL");
                    Func<Miembro_Conexion, long, DateTime, string, bool> cobrarPlan = (conexion, socio, fecha, referencia) =>
                    {
                        ResumenCobro r = conexion.PrepararResumenCobro(socio, idPlanMes60, fecha);
                        return conexion.RegistrarPago(socio, idPlanMes60, fecha, r.Monto, referencia, "Efectivo", r.CrearInstantaneaPlan(), Reconocidos(conexion, socio));
                    };

                    Ejecutar(resultados, "SQL (#78): recepción no cobra planes ni visitas con otra fecha llamando directamente a Core; con la de hoy sí, y administración con cualquiera", () =>
                    {
                        long socio = crearSocio("Socio Fecha 78");
                        Visitas_conexion visitas = new Visitas_conexion(runtimeConnectionString);
                        DateTime hoy = miembrosRuntime.ObtenerFechaDelDia();
                        string denegados = "operacion = N'PERMISO_DENEGADO' AND operadorId = " + recepcionOperadorId + " AND detalle LIKE N'Permiso=CobrarFechaDistinta;%'";
                        long auditadosAntes = contar("AuditoriaOperaciones", denegados);
                        Auditoria.ConfigurarRepositorio(new Auditoria_conexion(runtimeConnectionString));
                        // La última es de hoy, pero la columna DATETIME la guardaría como las 00:00 de mañana.
                        foreach (DateTime fecha in new[] { hoy.AddDays(-1), hoy.AddDays(1).AddHours(9), hoy.AddYears(-1), hoy.AddDays(1).AddMilliseconds(-1) })
                        {
                            Action[] vias =
                            {
                                () => cobrarPlan(miembrosRuntime, socio, fecha, CobroReferencia.GenerarNueva()),
                                () => miembrosRuntime.RegistrarPagoIdempotente(SolicitudCobro.CrearConfirmada(miembrosRuntime.PrepararResumenCobro(socio, idPlanMes60, fecha), "Efectivo", CobroReferencia.GenerarNueva())),
                                () => miembrosRuntime.RegistrarPagoHistorial(idPlanMes60, fecha, 349.50m, socio, CobroReferencia.GenerarNueva(), "Efectivo"),
                                () => miembrosRuntime.RegistrarReferenciaPendiente(socio, CobroReferencia.GenerarNueva(), fecha),
                                () => visitas.InsertarVisita(new Visitas_agregar { Nombre = "Visita Fecha 78", Fecha = fecha, Precio = 50m })
                            };
                            foreach (Action via in vias)
                            {
                                FechaCobroNoPermitidaException rechazo = null;
                                try { via(); }
                                catch (FechaCobroNoPermitidaException ex) { rechazo = ex; }
                                if (rechazo == null || rechazo.FechaSolicitada != fecha.AddMilliseconds(1).Date || rechazo.FechaDelDia != hoy || !rechazo.Message.Contains("Solo un administrador"))
                                    throw new Exception("Vía " + Array.IndexOf(vias, via) + " con " + fecha.ToString("yyyy-MM-dd HH:mm:ss.fff", CultureInfo.InvariantCulture) + ": " + (rechazo == null ? "sin rechazo" : rechazo.Message));
                            }
                        }
                        Auditoria.RestablecerRepositorioPorDefecto();
                        if (escrito(socio) != 0 || contar("Visitas", "nombre = N'Visita Fecha 78'") != 0)
                            throw new Exception("Un cobro rechazado dejó un pago, una visita, una referencia o vigencia.");
                        if (contar("AuditoriaOperaciones", denegados) != auditadosAntes + 20)
                            throw new Exception("Los 20 rechazos no quedaron auditados.");

                        if (!cobrarPlan(miembrosRuntime, socio, hoy, CobroReferencia.GenerarNueva()))
                            throw new Exception("Recepción no pudo cobrar con la fecha de hoy.");
                        visitas.InsertarVisita(new Visitas_agregar { Nombre = "Visita Fecha 78", Fecha = hoy.AddDays(1).AddMilliseconds(-3), Precio = 50m });
                        using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                        {
                            if (!cobrarPlan(miembrosRuntime, socio, hoy.AddDays(-3), CobroReferencia.GenerarNueva()))
                                throw new Exception("Administración no pudo cobrar con otra fecha.");
                            visitas.InsertarVisita(new Visitas_agregar { Nombre = "Visita Fecha 78", Fecha = hoy.AddDays(-3), Precio = 50m });
                        }
                        string deHaceTresDias = "Fecha = '" + hoy.AddDays(-3).ToString("yyyyMMdd", CultureInfo.InvariantCulture) + "'";
                        if (contar("Pagos", "IdMiembro = " + socio) != 2 || contar("Pagos", deHaceTresDias + " AND IdMiembro = " + socio) != 1 || contar("Visitas", deHaceTresDias + " AND nombre = N'Visita Fecha 78'") != 1)
                            throw new Exception("Los cobros permitidos no guardaron su fecha.");
                    });

                    Ejecutar(resultados, "SQL (#78): pasada la medianoche del gimnasio, reintentar una referencia ya aceptada conserva su fecha, también la que eligió un administrador, y no sirve para otra", () =>
                    {
                        try
                        {
                            fijarZona(zonaAntes);
                            DateTime ayer = miembrosRuntime.ObtenerFechaDelDia();
                            long socio = crearSocio("Socio Medianoche 78"), socioAdmin = crearSocio("Socio Admin 78");
                            string referencia = CobroReferencia.GenerarNueva(), deAdmin = CobroReferencia.GenerarNueva();
                            miembrosRuntime.RegistrarReferenciaPendiente(socio, referencia, ayer);
                            DateTime elegida = ayer.AddDays(-10);
                            using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                                miembrosRuntime.RegistrarReferenciaPendiente(socioAdmin, deAdmin, elegida);

                            fijarZona(zonaDespues);
                            DateTime hoy = miembrosRuntime.ObtenerFechaDelDia();
                            if (hoy <= ayer || Math.Abs((DateTime.UtcNow.AddHours(14) - hoy).TotalHours - 12) > 12.1)
                                throw new Exception("El día no salió de la zona del gimnasio en el servidor (" + ayer + " -> " + hoy + ").");

                            Miembro_Conexion otra = new Miembro_Conexion(runtimeConnectionString);
                            AssertLanza<FechaCobroNoPermitidaException>(() => cobrarPlan(otra, socio, ayer.AddDays(-1), referencia));
                            AssertLanza<FechaCobroNoPermitidaException>(() => cobrarPlan(otra, socioAdmin, elegida.AddDays(1), deAdmin));
                            AssertLanza<FechaCobroNoPermitidaException>(() => cobrarPlan(otra, socio, ayer, CobroReferencia.GenerarNueva()));
                            if (contar("Pagos", "IdMiembro IN (" + socio + "," + socioAdmin + ")") != 0)
                                throw new Exception("Se cobró con una fecha que no era la de la referencia.");

                            // Aceptar hoy la misma referencia con otra fecha no le quita la original.
                            otra.RegistrarReferenciaPendiente(socio, referencia, hoy);
                            ResumenCobro r = otra.PrepararResumenCobro(socio, idPlanMes60, ayer);
                            if (!cobrarPlan(otra, socio, ayer, referencia) || !cobrarPlan(otra, socioAdmin, elegida, deAdmin))
                                throw new Exception("Recepción no pudo terminar el cobro pendiente con su fecha original.");
                            if (contar("Pagos", "ReferenciaOperacion = N'" + referencia + "' AND Fecha = '" + ayer.ToString("yyyyMMdd", CultureInfo.InvariantCulture) + "'") != 1 ||
                                contar("Pagos", "ReferenciaOperacion = N'" + deAdmin + "' AND Fecha = '" + elegida.ToString("yyyyMMdd", CultureInfo.InvariantCulture) + "'") != 1)
                                throw new Exception("El cobro pendiente cambió de fecha.");

                            // Ya pagada: repetirla devuelve su pago aunque la fecha no sea la de hoy.
                            if (!otra.RegistrarPago(socio, idPlanMes60, ayer, r.Monto, referencia, "Efectivo", r.CrearInstantaneaPlan()) || !otra.UltimoResultadoPago.FueReintentoIdempotente)
                                throw new Exception("No se recuperó el pago ya registrado de ayer.");
                        }
                        finally
                        {
                            fijarZona(zonaPrevia);
                        }
                    });

                    Ejecutar(resultados, "SQL (#78): PagoButWindow, en sus dos vistas, muestra la fecha a recepción sin dejar cambiarla, pide reconfirmar tras la medianoche y termina un pendiente de ayer", () =>
                    {
                        EjecutarEnStaConDispatcher((registrarErrorNoControlado) =>
                        {
                            try
                            {
                                foreach (bool tactil in new[] { false, true })
                                {
                                    fijarZona(zonaAntes);
                                    DateTime ayer = miembrosRuntime.ObtenerFechaDelDia();
                                    long socio = crearSocio("Socio Ventana 78");
                                    ControlReintentoCobro ctrl = new ControlReintentoCobro(new RegistroReferenciasCobroPendientes());
                                    string mensaje = null;
                                    Func<PagoButWindow> abrir = () => new PagoButWindow(
                                        socio,
                                        ctrl,
                                        () => new Miembro_Conexion(runtimeConnectionString),
                                        () => new Membresias_conexion(runtimeConnectionString),
                                        (msg, title, btn, img) => { mensaje = msg; return MessageBoxResult.OK; },
                                        modoTactil: tactil);
                                    PagoButWindow win = abrir();
                                    Action<bool, string> exigir = (correcto, detalle) =>
                                    {
                                        if (!correcto)
                                            throw new Exception("tactil=" + tactil + ": " + detalle + " (Estado=" + win.Coordinador.EstadoActual + ", fecha=" + win.datePickerPago.SelectedDate + ", " + win.Coordinador.MensajeEstado + ", " + mensaje + ").");
                                    };
                                    Func<string> fechaResumen = () => (tactil ? win.txtTactilResFecha : win.txtResumenFecha).Text;
                                    Func<DateTime, string> corta = fecha => fecha.ToString("dd/MM/yyyy", CultureInfo.CurrentCulture);
                                    exigir(!win.datePickerPago.IsEnabled && win.datePickerPago.SelectedDate == ayer, "recepción puede cambiar la fecha o no ve la del servidor");
                                    exigir(System.Windows.Automation.AutomationProperties.GetName(win.datePickerPago) == "Fecha de pago. " + FechaCobro.AvisoSoloAdministrador &&
                                        ToolTipService.GetShowOnDisabled(win.datePickerPago) &&
                                        (!tactil || System.Windows.Automation.AutomationProperties.GetHelpText(win.txtTactilResFecha) == FechaCobro.AvisoSoloAdministrador), "falta el motivo para lectores de pantalla");
                                    llegarAlResumen(win);
                                    exigir(fechaResumen() == corta(ayer), "el resumen no lleva la fecha del servidor: " + fechaResumen());

                                    // 23:58 -> 00:01 con el resumen a la vista.
                                    fijarZona(zonaDespues);
                                    DateTime hoy = miembrosRuntime.ObtenerFechaDelDia();
                                    confirmar(win, tactil);
                                    exigir(win.Coordinador.EstadoActual == EstadoInterfazCobro.Seleccion && escrito(socio) == 0 && mensaje != null && mensaje.Contains(corta(hoy)) &&
                                        win.datePickerPago.SelectedDate == hoy && !win.datePickerPago.IsEnabled && Equals(win.cmbMedioPago.SelectedItem, "Tarjeta") && win.cmbMembresias.SelectedItem != null,
                                        "no pidió reconfirmar con la fecha nueva o dejó algo escrito");
                                    pulsar(win.btnRevisarResumen);
                                    exigir(fechaResumen() == corta(hoy), "el resumen nuevo no lleva la fecha nueva: " + fechaResumen());
                                    confirmar(win, tactil);
                                    exigir(win.CobroConfirmado && win.Coordinador.ComprobanteConfirmado.Fecha.Date == hoy && FechaCobro.TieneHora(win.Coordinador.ComprobanteConfirmado.Fecha), "no se cobró con la fecha nueva y su hora real");

                                    // Abierta desde ayer sin resumen: al revisarlo ya sale la fecha de hoy.
                                    fijarZona(zonaAntes);
                                    socio = crearSocio("Socio Abierta 78");
                                    win = abrir();
                                    fijarZona(zonaDespues);
                                    llegarAlResumen(win);
                                    exigir(fechaResumen() == corta(hoy) && win.datePickerPago.SelectedDate == hoy, "revisó con la fecha de ayer");

                                    // Pendiente de ayer: recepción lo verifica y lo reintenta con su fecha.
                                    fijarZona(zonaAntes);
                                    socio = crearSocio("Socio Pendiente 78");
                                    ResumenCobro r = miembrosRuntime.PrepararResumenCobro(socio, idPlanMes60, ayer);
                                    bool eraPendiente;
                                    string referencia = ctrl.ObtenerOReutilizarReferenciaUnicaPorSocio(socio, r.IdMembresia, r.FechaPago, r.Monto, out eraPendiente);
                                    ctrl.GuardarContextoPendiente(socio, r.IdMembresia, r.FechaPago, r.Monto, "Tarjeta", r.CrearInstantaneaPlan());
                                    miembrosRuntime.RegistrarReferenciaPendiente(socio, referencia, r.FechaPago);
                                    fijarZona(zonaDespues);
                                    win = abrir();
                                    exigir(win.Coordinador.EstadoActual == EstadoInterfazCobro.ResultadoIncierto && win.datePickerPago.SelectedDate == ayer, "no abrió el pendiente con su fecha");
                                    pulsar(tactil ? win.btnTactilVerificar : win.btnVerificarCobro);
                                    EsperarFinCobroEnDispatcher(win, 15000);
                                    pulsar(tactil ? win.btnTactilReintentar : win.btnReintentarMismaRef);
                                    EsperarFinCobroEnDispatcher(win, 15000);
                                    exigir(win.CobroConfirmado && win.Coordinador.ComprobanteConfirmado.Fecha == ayer && win.Coordinador.ComprobanteConfirmado.ReferenciaOperacion == referencia, "el pendiente no se cobró con su fecha original");

                                    // Administración conserva la elección de fecha en la vista clásica.
                                    if (tactil) continue;
                                    using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                                    {
                                        socio = crearSocio("Socio Administrador 78");
                                        win = abrir();
                                        exigir(win.datePickerPago.IsEnabled, "administración no puede cambiar la fecha");
                                        win.datePickerPago.SelectedDate = ayer.AddDays(-5);
                                        llegarAlResumen(win);
                                        confirmar(win, false);
                                        exigir(win.CobroConfirmado && win.Coordinador.ComprobanteConfirmado.Fecha == ayer.AddDays(-5), "administración no cobró con la fecha elegida");
                                    }
                                }
                            }
                            finally
                            {
                                fijarZona(zonaPrevia);
                                Autorizacion.ConfigurarValidadorOperador(id => id == recepcionOperadorId
                                    ? new OperadorResumen(id, "recep.sql.comp", "Recepcion SQL Comprobantes", RolOperador.Recepcion, true, false, relojUtc)
                                    : new OperadorResumen(id, "admin.sql.comp", "Admin SQL Comprobantes", RolOperador.Admin, true, false, relojUtc));
                            }
                        });
                    });

                    Ejecutar(resultados, "SQL (#78): un pendiente de ayer cuya fecha ya no consta nunca se da por no cobrado: se recupera si otro intento lo confirmó y, si no, se verifica o se anula y se cobra con la fecha de hoy", () =>
                    {
                        EjecutarEnStaConDispatcher((registrarErrorNoControlado) =>
                        {
                            Action alReanudar = null;
                            SynchronizationContext.SetSynchronizationContext(new ContextoConRelevo(Dispatcher.CurrentDispatcher, () => { if (alReanudar != null) alReanudar(); }));
                            try
                            {
                                foreach (bool tactil in new[] { false, true })
                                foreach (string caso in new[] { "confirmado por otro intento", "sin poder comprobarlo", "sin confirmar", "programa reiniciado" })
                                {
                                    alReanudar = null;
                                    fijarZona(zonaAntes);
                                    DateTime ayer = miembrosRuntime.ObtenerFechaDelDia();
                                    long socio = crearSocio("Socio Olvido 78");
                                    ControlReintentoCobro ctrl = new ControlReintentoCobro(new RegistroReferenciasCobroPendientes());
                                    ResumenCobro r = miembrosRuntime.PrepararResumenCobro(socio, idPlanMes60, ayer);
                                    bool eraPendiente;
                                    string referencia = ctrl.ObtenerOReutilizarReferenciaUnicaPorSocio(socio, r.IdMembresia, r.FechaPago, r.Monto, out eraPendiente);
                                    ctrl.GuardarContextoPendiente(socio, r.IdMembresia, r.FechaPago, r.Monto, "Efectivo", r.CrearInstantaneaPlan());
                                    miembrosRuntime.RegistrarReferenciaPendiente(socio, referencia, ayer);
                                    envejecerIntentos(socio);
                                    fijarZona(zonaDespues);
                                    DateTime hoy = miembrosRuntime.ObtenerFechaDelDia();

                                    bool reiniciado = caso == "programa reiniciado";
                                    if (reiniciado) ctrl = new ControlReintentoCobro(new RegistroReferenciasCobroPendientes());
                                    if (caso != "confirmado por otro intento") FechaCobro.Olvidar(referencia);
                                    string mensaje = string.Empty;
                                    PagoButWindow win = new PagoButWindow(
                                        socio,
                                        ctrl,
                                        () => new Miembro_Conexion(runtimeConnectionString),
                                        () => new Membresias_conexion(runtimeConnectionString),
                                        (msg, title, btn, img) => { mensaje = msg; return MessageBoxResult.Yes; },
                                        modoTactil: tactil);
                                    Action<bool, string> exigir = (correcto, detalle) =>
                                    {
                                        if (!correcto)
                                            throw new Exception(caso + ", tactil=" + tactil + ": " + detalle + " (Estado=" + win.Coordinador.EstadoActual + ", " + win.Coordinador.MensajeEstado + " / " + mensaje + ", " + estadoSocio(socio) + ").");
                                    };
                                    Func<bool> sigueIncierto = () => win.Coordinador.EstadoActual == EstadoInterfazCobro.ResultadoIncierto && win.Coordinador.ReferenciaIncierta == referencia &&
                                        !(mensaje + win.Coordinador.MensajeEstado).Contains("ningún cargo");
                                    Action reintentar = () =>
                                    {
                                        win.Coordinador.RegistrarVerificacionNoEncontrado();
                                        pulsar(tactil ? win.btnTactilReintentar : win.btnReintentarMismaRef);
                                        EsperarFinCobroEnDispatcher(win, 15000);
                                    };

                                    if (caso == "confirmado por otro intento")
                                    {
                                        // Justo después de la consulta inicial, que no lo encontró.
                                        alReanudar = () => { alReanudar = null; cobrarPlan(new Miembro_Conexion(runtimeConnectionString), socio, ayer, referencia); };
                                        reintentar();
                                        exigir(alReanudar == null && win.CobroConfirmado && win.Coordinador.EsReintentoConfirmado && win.Coordinador.ComprobanteConfirmado.Fecha == ayer &&
                                            pagosDe(socio).StartsWith("1|", StringComparison.Ordinal), "no recuperó el pago confirmado");
                                        // También llamando a Core: la referencia ya está pagada y no hay nada que rechazar.
                                        miembrosRuntime.RegistrarReferenciaPendiente(socio, referencia, ayer);
                                        continue;
                                    }

                                    if (caso == "sin poder comprobarlo")
                                    {
                                        // Autorizaciones: la ventana, la consulta inicial, los cobros previos, la emisión y la consulta del pago, que falla.
                                        int autorizadas = 0;
                                        Autorizacion.ConfigurarValidadorOperador(id =>
                                        {
                                            if (Interlocked.Increment(ref autorizadas) == 5) throw new InvalidOperationException("corte de red de prueba");
                                            return new OperadorResumen(id, "recep.sql.comp", "Recepcion SQL Comprobantes", RolOperador.Recepcion, true, false, relojUtc);
                                        });
                                        reintentar();
                                        exigir(autorizadas == 5 && sigueIncierto() && win.Coordinador.MensajeEstado.Contains("corte de red"), "no quedó por verificar");
                                        continue;
                                    }

                                    if (reiniciado)
                                    {
                                        AbrirConComprobacion(win);
                                        exigir(avisa(win, tactil) && win.Coordinador.AvisoCobroPrevio.Referencias.Single().ReferenciaOperacion == referencia, "no avisó del intento de ayer");
                                        continuar(win, tactil);
                                    }
                                    else
                                    {
                                        reintentar();
                                        exigir(sigueIncierto() && win.Coordinador.MensajeEstado.Contains("Anular cobro pendiente"), "no ofreció verificar o anular");
                                        pulsar(tactil ? win.btnTactilAnular : win.btnAnularPendiente);
                                        EsperarFinCobroEnDispatcher(win, 15000);
                                    }

                                    exigir(win.Coordinador.EstadoActual == EstadoInterfazCobro.Seleccion && win.datePickerPago.SelectedDate == hoy && contar("ReferenciasCobroAnuladas", "ReferenciaOperacion = N'" + referencia + "'") == 1, "no anuló el intento de ayer");
                                    llegarAlResumen(win);
                                    confirmar(win, tactil);
                                    exigir(win.CobroConfirmado && win.Coordinador.ComprobanteConfirmado.Fecha.Date == hoy && FechaCobro.TieneHora(win.Coordinador.ComprobanteConfirmado.Fecha) && pagosDe(socio).StartsWith("1|", StringComparison.Ordinal), "no cobró de nuevo con la fecha de hoy y su hora real");
                                }
                            }
                            finally
                            {
                                fijarZona(zonaPrevia);
                                Autorizacion.ConfigurarValidadorOperador(id => id == recepcionOperadorId
                                    ? new OperadorResumen(id, "recep.sql.comp", "Recepcion SQL Comprobantes", RolOperador.Recepcion, true, false, relojUtc)
                                    : new OperadorResumen(id, "admin.sql.comp", "Admin SQL Comprobantes", RolOperador.Admin, true, false, relojUtc));
                            }
                        });
                    });

                    // ---- #16 (migración 018): vigencia que encontró cada cobro y pago que dio la actual ----
                    Func<string, string> valor = consulta =>
                    {
                        using (SqlConnection conn = new SqlConnection(adminConnectionString))
                        {
                            conn.Open();
                            return Convert.ToString(EjecutarEscalarObj(conn, consulta), CultureInfo.InvariantCulture);
                        }
                    };
                    Action<string> ejecutar = lote => valor(lote + " SELECT 0;");
                    Func<long, string> ficha = socio => valor("SELECT CONCAT(CONVERT(NVARCHAR(30), fechaInicio, 126), N'|', CONVERT(NVARCHAR(30), fechaFin, 126), N'|', idMembresia, N'|', VigenciaPagoId) FROM dbo.Miembros WHERE id = " + socio + ";");
                    Func<long, string> previa = pago => valor("SELECT CONCAT(CONVERT(NVARCHAR(30), VigenciaInicioPrevia, 126), N'|', CONVERT(NVARCHAR(30), VigenciaFinPrevia, 126), N'|', IdMembresiaPrevia, N'|', VigenciaPagoIdPrevio, N'|', VigenciaPreviaGuardada) FROM dbo.Pagos WHERE id = " + pago + ";");
                    Func<long, string> vinculo = socio => valor("SELECT ISNULL(CONVERT(NVARCHAR(20), VigenciaPagoId), N'NULL') FROM dbo.Miembros WHERE id = " + socio + ";");
                    // Cobra y devuelve el id del pago; comprueba que guardó la ficha tal como estaba y que la nueva vigencia es suya.
                    Func<long, long, int, long> cobrarYComprobar = (socio, plan, periodos) =>
                    {
                        string antes = ficha(socio);
                        ResumenCobro r = miembrosRuntime.PrepararResumenCobro(socio, plan, DateTime.Today, periodos);
                        if (!miembrosRuntime.RegistrarPago(socio, plan, DateTime.Today, r.Monto, CobroReferencia.GenerarNueva(), "Efectivo", r.CrearInstantaneaPlan(), Reconocidos(miembrosRuntime, socio)))
                            throw new Exception("No se registró el cobro.");
                        long pago = miembrosRuntime.UltimoResultadoPago.Pago.Id;
                        if (previa(pago) != antes + "|1") throw new Exception("La ficha era " + antes + " y el pago guardó " + previa(pago) + ".");
                        if (vinculo(socio) != pago.ToString(CultureInfo.InvariantCulture)) throw new Exception("La ficha no señala el pago " + pago + ": " + ficha(socio));
                        if (contar("Pagos", "id = " + pago + " AND DiaRegistro = dbo.fn_DiaGimnasio() AND RegistradoUtc > DATEADD(MINUTE, -5, SYSUTCDATETIME())") != 1) throw new Exception("Falta la hora o el día de registro.");
                        return pago;
                    };
                    // Lo que hará cancelar un cobro: devolver los cuatro valores.
                    Action<long, long> restaurar = (socio, pago) => ejecutar("UPDATE m SET fechaInicio = p.VigenciaInicioPrevia, fechaFin = p.VigenciaFinPrevia, idMembresia = p.IdMembresiaPrevia, VigenciaPagoId = p.VigenciaPagoIdPrevio FROM dbo.Miembros m JOIN dbo.Pagos p ON p.id = " + pago + " WHERE m.id = " + socio + ";");

                    Ejecutar(resultados, "SQL (#16): alta, renovación, cambio de plan, varios periodos y vencida guardan la vigencia anterior; deshacer dos seguidos devuelve cada una con su pago, y la copia sobrevive a la baja", () =>
                    {
                        long socio = crearSocio("Socio Previa 16");
                        string sinVigencia = ficha(socio);
                        if (sinVigencia != "|||") throw new Exception("El socio nuevo ya tenía vigencia: " + sinVigencia);
                        long alta = cobrarYComprobar(socio, idPlanMes60, 1);
                        string trasAlta = ficha(socio);
                        long renovacion = cobrarYComprobar(socio, idPlanMes60, 1);
                        string trasRenovacion = ficha(socio);
                        long cambio = cobrarYComprobar(socio, idPlanDias60, 1);
                        long varios = cobrarYComprobar(socio, idPlanMes60, 3);
                        restaurar(socio, varios);
                        restaurar(socio, cambio);
                        if (ficha(socio) != trasRenovacion) throw new Exception("Tras deshacer dos: " + ficha(socio) + " y era " + trasRenovacion);
                        restaurar(socio, renovacion);
                        if (ficha(socio) != trasAlta) throw new Exception("Tras deshacer tres: " + ficha(socio) + " y era " + trasAlta);
                        restaurar(socio, alta);
                        if (ficha(socio) != sinVigencia) throw new Exception("Deshacer el alta no lo dejó sin vigencia: " + ficha(socio));

                        long vencido = crearSocio("Socio Vencido 16");
                        cobrarYComprobar(vencido, idPlanMes60, 1);
                        ejecutar("UPDATE dbo.Miembros SET fechaInicio = '20240101', fechaFin = '20240201', estado = N'Inactivo' WHERE id = " + vencido + ";");
                        long trasVencer = cobrarYComprobar(vencido, idPlanMes60, 1);
                        string copia = previa(trasVencer);
                        if (!copia.StartsWith("2024-01-01T00:00:00|2024-02-01T00:00:00|" + idPlanMes60 + "||", StringComparison.Ordinal)) throw new Exception("La vencida guardó " + copia);
                        ejecutar("DELETE FROM dbo.Miembros WHERE id = " + vencido + ";"); // el mismo borrado que la baja y la limpieza
                        if (previa(trasVencer) != copia || contar("Pagos", "id = " + trasVencer + " AND IdMiembro IS NULL") != 1) throw new Exception("La baja del socio cambió la copia: " + previa(trasVencer));
                    });

                    Ejecutar(resultados, "SQL (#16): un pago que no aplica vigencia no guarda nada ni cambia la ficha, y un cobro revertido la deja como estaba", () =>
                    {
                        long socio = crearSocio("Socio Sin Aplicar 16");
                        cobrarYComprobar(socio, idPlanMes60, 1);
                        string antes = ficha(socio);
                        string referencia = CobroReferencia.GenerarNueva();
                        if (!miembrosRuntime.RegistrarPagoHistorial(idPlanMes60, DateTime.Today, 349.50m, socio, referencia, "Efectivo")) throw new Exception("No se registró el pago histórico.");
                        long historico = contar("Pagos", "ReferenciaOperacion = N'" + referencia + "' AND AplicaVigencia = 0 AND VigenciaPreviaGuardada = 0 AND COALESCE(VigenciaInicioPrevia, VigenciaFinPrevia) IS NULL AND IdMembresiaPrevia IS NULL AND VigenciaPagoIdPrevio IS NULL");
                        if (historico != 1 || ficha(socio) != antes) throw new Exception("histórico=" + historico + ", ficha " + antes + " -> " + ficha(socio));

                        long pagos = contar("Pagos", "IdMiembro = " + socio);
                        ejecutar("EXEC(N'CREATE TRIGGER dbo.TR_Prueba16 ON dbo.AuditoriaOperaciones AFTER INSERT AS THROW 50099, N''Falla simulada'', 1;');");
                        try { AssertLanza<SqlException>(() => cobrarYComprobar(socio, idPlanMes60, 1)); }
                        finally { ejecutar("DROP TRIGGER dbo.TR_Prueba16;"); }
                        if (contar("Pagos", "IdMiembro = " + socio) != pagos || ficha(socio) != antes) throw new Exception("El cobro revertido cambió la ficha: " + antes + " -> " + ficha(socio));
                    });

                    Ejecutar(resultados, "SQL (#16): el vínculo con el pago sobrevive a editar la ficha y al cambio de estado masivo, y se pierde si la vigencia cambia por otra vía", () =>
                    {
                        long socio = crearSocio("Socio Vinculo 16"), otro = crearSocio("Socio Otro 16");
                        long pago = cobrarYComprobar(socio, idPlanMes60, 1), ajeno = cobrarYComprobar(otro, idPlanMes60, 1);
                        string intacta = ficha(socio), suyo = pago.ToString(CultureInfo.InvariantCulture);
                        string donde = " WHERE id = " + socio + ";";
                        // Vuelve a la vigencia del pago con su vínculo, asignado en el mismo UPDATE.
                        string reponer = "UPDATE dbo.Miembros SET VigenciaPagoId = NULL" + donde + " UPDATE m SET fechaInicio = p.VigenciaInicioHistorico, fechaFin = p.VigenciaFinHistorico, idMembresia = p.IdMembresia, VigenciaPagoId = p.id FROM dbo.Miembros m JOIN dbo.Pagos p ON p.id = " + pago + " WHERE m.id = " + socio + ";";

                        ejecutar("UPDATE dbo.Miembros SET nombre = N'Socio Vinculo Editado', telefono = N'5550001616', estado = N'Inactivo'" + donde);
                        if (miembrosRuntime.ActualizarEstadosMasivo() < 2) throw new Exception("El cambio masivo no alcanzó a los socios.");
                        if (ficha(socio) != intacta || vinculo(otro) != ajeno.ToString(CultureInfo.InvariantCulture)) throw new Exception("Editar la ficha o el cambio masivo quitó el vínculo.");

                        string[] pierden =
                        {
                            "UPDATE dbo.Miembros SET fechaFin = DATEADD(DAY, 1, fechaFin)" + donde,
                            "UPDATE dbo.Miembros SET fechaInicio = NULL" + donde,
                            "UPDATE dbo.Miembros SET idMembresia = NULL" + donde,
                            "UPDATE dbo.Miembros SET idMembresia = " + idPlanDias60 + donde,
                            // Lo que hace al cobrar una versión anterior de la aplicación.
                            "UPDATE dbo.Miembros SET FechaInicio = GETDATE(), FechaFin = DATEADD(MONTH, 2, GETDATE()), IdMembresia = " + idPlanMes60 + ", Estado = 'Activo'" + donde,
                            "UPDATE dbo.Miembros SET fechaFin = DATEADD(DAY, 1, fechaFin), VigenciaPagoId = VigenciaPagoId" + donde,
                            "UPDATE dbo.Miembros SET fechaFin = DATEADD(DAY, 1, fechaFin)" + donde + " UPDATE dbo.Miembros SET fechaFin = DATEADD(DAY, -1, fechaFin)" + donde,
                            "UPDATE dbo.Miembros SET VigenciaPagoId = " + ajeno + donde,
                            "UPDATE dbo.Miembros SET VigenciaPagoId = 987654321" + donde,
                            "UPDATE dbo.Miembros SET VigenciaPagoId = NULL" + donde + " UPDATE dbo.Miembros SET fechaFin = DATEADD(DAY, 1, fechaFin), VigenciaPagoId = " + pago + donde
                        };
                        foreach (string via in pierden)
                        {
                            ejecutar(reponer);
                            if (ficha(socio) != intacta) throw new Exception("Asignar el pago correcto no repuso el vínculo: " + ficha(socio));
                            ejecutar(via);
                            if (vinculo(socio) != "NULL") throw new Exception("Conservó el vínculo " + vinculo(socio) + " tras: " + via);
                        }

                        // Un pago del socio que no aplicó vigencia tampoco vale, aunque coincidan las fechas.
                        ejecutar(reponer + " UPDATE dbo.Miembros SET VigenciaPagoId = NULL" + donde + " UPDATE dbo.Pagos SET AplicaVigencia = 0 WHERE id = " + pago + "; UPDATE dbo.Miembros SET VigenciaPagoId = " + pago + donde);
                        string noAplicado = vinculo(socio);
                        ejecutar("UPDATE dbo.Pagos SET AplicaVigencia = 1 WHERE id = " + pago + "; " + reponer);
                        if (noAplicado != "NULL" || vinculo(socio) != suyo) throw new Exception("Vínculo con AplicaVigencia = 0: " + noAplicado + "; repuesto: " + vinculo(socio));

                        // Varias filas en un UPDATE: cada una por separado. Con triggers recursivos tampoco falla.
                        string basePrueba = valor("SELECT QUOTENAME(DB_NAME());");
                        ejecutar("ALTER DATABASE " + basePrueba + " SET RECURSIVE_TRIGGERS ON;");
                        try
                        {
                            ejecutar("UPDATE dbo.Miembros SET telefono = N'5550001617', fechaFin = CASE WHEN id = " + otro + " THEN DATEADD(DAY, 1, fechaFin) ELSE fechaFin END WHERE id IN (" + socio + ", " + otro + ");");
                        }
                        finally { ejecutar("ALTER DATABASE " + basePrueba + " SET RECURSIVE_TRIGGERS OFF;"); }
                        if (vinculo(socio) != suyo || vinculo(otro) != "NULL") throw new Exception("Varias filas: " + vinculo(socio) + " y " + vinculo(otro));
                    });

                    // ---- #135: hora real en cobros de hoy, sin inventar hora en otras fechas ni registros anteriores ----
                    Ejecutar(resultados, "SQL (#135): cobro de membresía de hoy guarda la hora real sin romper vigencias, idempotencia ni reportes; otras fechas y registros previos no inventan hora", () =>
                    {
                        // Regla pura: fecha de hoy sin hora toma la hora real (00:00:00 exactas -> 00:00:01); otras fechas o con hora explícita se conservan.
                        DateTime diaPuro = new DateTime(2026, 12, 29);
                        DateTime conHora = FechaCobro.CombinarHoraSiEsHoy(diaPuro, new DateTime(2026, 12, 29, 14, 3, 25));
                        DateTime medianocheReal = FechaCobro.CombinarHoraSiEsHoy(diaPuro, new DateTime(2026, 12, 29, 0, 0, 0));
                        DateTime pasadaPura = FechaCobro.CombinarHoraSiEsHoy(diaPuro.AddDays(-1), new DateTime(2026, 12, 29, 14, 3, 25));
                        DateTime explicita = FechaCobro.CombinarHoraSiEsHoy(new DateTime(2026, 12, 29, 9, 15, 0), new DateTime(2026, 12, 29, 14, 3, 25));
                        if (conHora != new DateTime(2026, 12, 29, 14, 3, 25) || !FechaCobro.TieneHora(conHora) ||
                            medianocheReal != new DateTime(2026, 12, 29, 0, 0, 1) || !FechaCobro.TieneHora(medianocheReal) ||
                            FechaCobro.FormatearFechaOHora(medianocheReal, CultureInfo.InvariantCulture) != "29/12/2026 00:00" ||
                            pasadaPura != diaPuro.AddDays(-1) || FechaCobro.TieneHora(pasadaPura) ||
                            FechaCobro.FormatearFechaOHora(pasadaPura, CultureInfo.InvariantCulture) != "28/12/2026" ||
                            explicita != new DateTime(2026, 12, 29, 9, 15, 0))
                            throw new Exception("Regla pura CombinarHoraSiEsHoy/FormatearFechaOHora incorrecta.");

                        // Formato en Pagos recientes (ActividadReciente.FechaTexto) y Pagos del periodo (PagoPeriodo.FechaVisible): sin inventar 0:00 / 00:00.
                        DateTime hoyLocal = DateTime.Today;
                        ActividadReciente hoySinHora = new ActividadReciente { Fecha = hoyLocal };
                        ActividadReciente hoyConHora = new ActividadReciente { Fecha = hoyLocal.AddHours(14).AddMinutes(3) };
                        ActividadReciente ayerSinHora = new ActividadReciente { Fecha = hoyLocal.AddDays(-1) };
                        ActividadReciente antiguaSinHora = new ActividadReciente { Fecha = new DateTime(2026, 1, 15) };
                        if (hoySinHora.FechaTexto != "Hoy" || hoyConHora.FechaTexto != "Hoy 14:03" ||
                            ayerSinHora.FechaTexto != "Ayer" || antiguaSinHora.FechaTexto != "15/01/2026")
                            throw new Exception("ActividadReciente.FechaTexto incorrecto: " + hoySinHora.FechaTexto + " / " + hoyConHora.FechaTexto + " / " + ayerSinHora.FechaTexto + " / " + antiguaSinHora.FechaTexto);

                        // Cobro real de hoy: guarda hora del servidor, mantiene vigencia en día calendario, soporta reintento idempotente y cuadra reportes.
                        long socio = crearSocio("Socio Hora 135");
                        DateTime hoySrv = miembrosRuntime.ObtenerFechaDelDia();
                        string refHoy = CobroReferencia.GenerarNueva();
                        ResumenCobro resHoy = miembrosRuntime.PrepararResumenCobro(socio, idPlanMes60, hoySrv);
                        if (!miembrosRuntime.RegistrarPago(socio, idPlanMes60, hoySrv, resHoy.Monto, refHoy, "Efectivo", resHoy.CrearInstantaneaPlan(), Reconocidos(miembrosRuntime, socio)))
                            throw new Exception("No se registró el cobro de hoy.");
                        ComprobanteInterno compHoy = miembrosRuntime.UltimoResultadoPago.Comprobante;
                        if (compHoy == null || compHoy.Fecha.Date != hoySrv || !FechaCobro.TieneHora(compHoy.Fecha) || !compHoy.FechaVisible.Contains(":"))
                            throw new Exception("El comprobante de hoy no guardó ni mostró hora real: " + (compHoy == null ? "null" : compHoy.Fecha.ToString("O") + " / " + compHoy.FechaVisible));

                        // Vigencia del socio queda en día calendario (00:00:00), no desplazada por la hora del cobro.
                        string vigSocio = valor("SELECT CONCAT(CONVERT(NVARCHAR(30), fechaInicio, 126), N'|', CONVERT(NVARCHAR(30), fechaFin, 126)) FROM dbo.Miembros WHERE id = " + socio + ";");
                        if (vigSocio != resHoy.NuevaVigenciaInicio.ToString("yyyy-MM-dd'T'00:00:00", CultureInfo.InvariantCulture) + "|" + resHoy.NuevaVigenciaFin.ToString("yyyy-MM-dd'T'00:00:00", CultureInfo.InvariantCulture))
                            throw new Exception("La vigencia se desplazó por la hora del cobro: " + vigSocio);

                        // Reintento idempotente con fecha sin hora (hoySrv) devuelve el mismo pago con la hora original.
                        if (!miembrosRuntime.RegistrarPago(socio, idPlanMes60, hoySrv, resHoy.Monto, refHoy, "Efectivo", resHoy.CrearInstantaneaPlan(), Reconocidos(miembrosRuntime, socio)) ||
                            !miembrosRuntime.UltimoResultadoPago.FueReintentoIdempotente ||
                            miembrosRuntime.UltimoResultadoPago.Pago.Fecha != compHoy.Fecha)
                            throw new Exception("El reintento idempotente no conservó la hora original.");

                        // Cobro de administración con fecha pasada: conserva 00:00:00 y no inventa hora en comprobante ni listados.
                        DateTime fechaPasada = hoySrv.AddDays(-4);
                        string refPasada = CobroReferencia.GenerarNueva();
                        using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                        {
                            ResumenCobro resPas = miembrosRuntime.PrepararResumenCobro(socio, idPlanMes60, fechaPasada);
                            if (!miembrosRuntime.RegistrarPago(socio, idPlanMes60, fechaPasada, resPas.Monto, refPasada, "Tarjeta", resPas.CrearInstantaneaPlan(), Reconocidos(miembrosRuntime, socio)))
                                throw new Exception("Admin no pudo cobrar con fecha pasada.");
                            ComprobanteInterno compPas = miembrosRuntime.UltimoResultadoPago.Comprobante;
                            if (compPas == null || compPas.Fecha != fechaPasada || FechaCobro.TieneHora(compPas.Fecha) || compPas.FechaVisible.Contains(":"))
                                throw new Exception("El cobro con fecha pasada inventó una hora: " + (compPas == null ? "null" : compPas.Fecha.ToString("O") + " / " + compPas.FechaVisible));

                            Pagos_conexion reportes = new Pagos_conexion(runtimeConnectionString);
                            PagoPeriodo ppHoy = reportes.ObtenerPagosDelPeriodo(hoySrv, hoySrv).FirstOrDefault(p => p.IdPago == compHoy.IdPago);
                            PagoPeriodo ppPas = reportes.ObtenerPagosDelPeriodo(fechaPasada, fechaPasada).FirstOrDefault(p => p.IdPago == compPas.IdPago);
                            if (ppHoy == null || !ppHoy.FechaVisible.Contains(":") || ppPas == null || ppPas.FechaVisible.Contains(":"))
                                throw new Exception("ObtenerPagosDelPeriodo no incluyó o no formateó bien los cobros: hoy=" + (ppHoy == null ? "null" : ppHoy.FechaVisible) + ", pasada=" + (ppPas == null ? "null" : ppPas.FechaVisible));
                            if (reportes.ObtenerTotalDias(hoySrv) < compHoy.Monto)
                                throw new Exception("ObtenerTotalDias no incluyó el cobro de hoy con hora real.");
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

        private static void EjecutarEnStaConDispatcher(Action<Action<Exception>> accion)
        {
            Exception errorPrincipal = null;
            Exception errorNoControlado = null;
            Thread sta = new Thread(() =>
            {
                Dispatcher dispatcher = Dispatcher.CurrentDispatcher;
                SynchronizationContext.SetSynchronizationContext(new DispatcherSynchronizationContext(dispatcher));
                DispatcherUnhandledExceptionEventHandler handler = (s, e) =>
                {
                    if (errorNoControlado == null)
                        errorNoControlado = e.Exception;
                    e.Handled = true;
                };
                dispatcher.UnhandledException += handler;
                try
                {
                    accion(ex => { if (errorNoControlado == null) errorNoControlado = ex; });
                    DrenarDispatcher(dispatcher, 150);
                }
                catch (Exception ex)
                {
                    errorPrincipal = ex;
                }
                finally
                {
                    dispatcher.UnhandledException -= handler;
                    dispatcher.InvokeShutdown();
                }
            });
            sta.SetApartmentState(ApartmentState.STA);
            sta.Start();
            if (!sta.Join(45000))
                throw new Exception("Tiempo de espera agotado en el hilo STA de PagoButWindow.");
            if (errorNoControlado != null)
                throw new Exception("Excepción no controlada escapada de manejador async void en PagoButWindow: " + errorNoControlado.GetType().Name + ": " + errorNoControlado.Message);
            if (errorPrincipal != null)
                throw errorPrincipal;
        }

        // Reanuda en el Dispatcher lo que sigue a cada await y ejecuta antes «alReanudar»: el punto exacto entre dos pasos en segundo plano (#120).
        private sealed class ContextoConRelevo : SynchronizationContext
        {
            private readonly Dispatcher _dispatcher;
            private readonly Action _alReanudar;

            internal ContextoConRelevo(Dispatcher dispatcher, Action alReanudar)
            {
                _dispatcher = dispatcher;
                _alReanudar = alReanudar;
            }

            public override void Post(SendOrPostCallback d, object state)
            {
                _dispatcher.BeginInvoke(DispatcherPriority.Normal, (Action)(() =>
                {
                    SynchronizationContext previo = Current;
                    SetSynchronizationContext(this);
                    try
                    {
                        _alReanudar();
                        d(state);
                    }
                    finally
                    {
                        SetSynchronizationContext(previo);
                    }
                }));
            }
        }

        private static void DrenarDispatcher(Dispatcher dispatcher, int maxMs)
        {
            DateTime fin = DateTime.UtcNow.AddMilliseconds(maxMs);
            while (DateTime.UtcNow < fin)
            {
                DispatcherFrame frame = new DispatcherFrame();
                dispatcher.BeginInvoke(DispatcherPriority.Background, new DispatcherOperationCallback(f =>
                {
                    ((DispatcherFrame)f).Continue = false;
                    return null;
                }), frame);
                Dispatcher.PushFrame(frame);
                Thread.Sleep(15);
            }
        }

        // Los cobros recientes que ese operador ya vio y reconoció (#107).
        private static long[] Reconocidos(Miembro_Conexion conexion, long idSocio)
        {
            return conexion.ConsultarCobrosPrevios(idSocio).Cobros.Select(c => c.Id).ToArray();
        }

        // Lo que dispara Loaded al mostrar la ventana; el arnés no la muestra.
        private static void AbrirConComprobacion(PagoButWindow win)
        {
            Task tarea = win.ComprobarCobroPrevioAlAbrirAsync();
            DateTime limite = DateTime.UtcNow.AddSeconds(15);
            while (!tarea.IsCompleted && DateTime.UtcNow < limite)
                DrenarDispatcher(Dispatcher.CurrentDispatcher, 15);
            if (!tarea.IsCompleted)
                throw new Exception("La comprobación al abrir no terminó.");
            tarea.GetAwaiter().GetResult();
        }

        private static void EsperarFinCobroEnDispatcher(PagoButWindow win, int timeoutMs)
        {
            Dispatcher dispatcher = Dispatcher.CurrentDispatcher;
            DateTime limite = DateTime.UtcNow.AddMilliseconds(timeoutMs);
            while (win.CobroEnCurso && DateTime.UtcNow < limite)
            {
                DispatcherFrame frame = new DispatcherFrame();
                dispatcher.BeginInvoke(DispatcherPriority.Background, new DispatcherOperationCallback(f =>
                {
                    ((DispatcherFrame)f).Continue = false;
                    return null;
                }), frame);
                Dispatcher.PushFrame(frame);
                Thread.Sleep(15);
            }
            DrenarDispatcher(dispatcher, 100);
        }

        /// <summary>
        /// Constata en sys.dm_exec_requests que la consulta de la tarea llegó a SQL Server y está esperando un
        /// bloqueo (wait_type LCK_*) retenido por spidBloqueador, devolviendo el session_id de la sesión bloqueada.
        /// Falla si la tarea termina antes o si no se observa la espera.
        /// </summary>
        private static long EsperarSpidBloqueadoPor(string monitorConnectionString, long spidBloqueador, Task tarea, string descripcion)
        {
            DateTime limite = DateTime.UtcNow.AddSeconds(20);
            using (SqlConnection mon = new SqlConnection(monitorConnectionString))
            {
                mon.Open();
                while (DateTime.UtcNow < limite)
                {
                    if (tarea.IsCompleted)
                    {
                        string detalleTarea = tarea.IsFaulted && tarea.Exception != null
                            ? " (" + tarea.Exception.GetBaseException().GetType().Name + ": " + tarea.Exception.GetBaseException().Message + ")"
                            : " (estado " + tarea.Status + ")";
                        throw new Exception(descripcion + " terminó sin esperar el bloqueo de la sesión " + spidBloqueador + detalleTarea + ".");
                    }

                    object val = EjecutarEscalarObj(mon,
                        "SELECT TOP 1 CAST(session_id AS BIGINT) FROM sys.dm_exec_requests WHERE blocking_session_id = @Spid AND database_id = DB_ID() AND wait_type LIKE N'LCK[_]%';",
                        new SqlParameter("@Spid", (int)spidBloqueador));
                    if (val != null && val != DBNull.Value)
                        return Convert.ToInt64(val, CultureInfo.InvariantCulture);

                    Thread.Sleep(20);
                }
            }

            throw new Exception(descripcion + ": no se observó en sys.dm_exec_requests una espera LCK_* bloqueada por la sesión " + spidBloqueador + ".");
        }

        /// <summary>0 = emisión, 1 = verificación en transacción, 2 = renovación. Devuelve RECHAZADA o ACEPTADA.</summary>
        private static string EjecutarProcedimientoConToken(string connectionString, int caso, byte[] token, long idSocio, string referencia)
        {
            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlTransaction tx = conn.BeginTransaction())
                using (SqlCommand cmd = new SqlCommand(
                    caso == 0 ? "dbo.usp_ReferenciaCobro_Emitir" : caso == 1 ? "dbo.usp_SesionOperador_VerificarVigente" : "dbo.usp_SesionOperador_Renovar", conn, tx))
                {
                    cmd.CommandType = CommandType.StoredProcedure;
                    cmd.Parameters.Add("@TokenSesion", SqlDbType.VarBinary, 32).Value = token;
                    SqlParameter vigente = null;
                    if (caso == 0)
                    {
                        cmd.Parameters.Add("@ReferenciaOperacion", SqlDbType.NVarChar, 64).Value = referencia;
                        cmd.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = idSocio;
                    }
                    else if (caso == 2)
                    {
                        vigente = cmd.Parameters.Add("@Vigente", SqlDbType.Bit);
                        vigente.Direction = ParameterDirection.Output;
                        cmd.Parameters.Add("@ExpiraUtc", SqlDbType.DateTime2).Direction = ParameterDirection.Output;
                    }

                    try
                    {
                        cmd.ExecuteNonQuery();
                    }
                    catch (SqlException ex) when (ex.Number == 50097)
                    {
                        return "RECHAZADA";
                    }

                    tx.Commit();
                    return vigente != null && !Convert.ToBoolean(vigente.Value) ? "RECHAZADA" : "ACEPTADA";
                }
            }
        }

        private static void ExigirSocioBloqueado(string adminConnectionString, long idSocio, string quien)
        {
            using (SqlConnection conn = new SqlConnection(adminConnectionString))
            {
                conn.Open();
                try
                {
                    EjecutarEscalarLong(conn, "SELECT id FROM dbo.Miembros WITH (UPDLOCK, ROWLOCK, NOWAIT) WHERE id = @Id;", new SqlParameter("@Id", idSocio));
                }
                catch (SqlException ex) when (ex.Number == 1222)
                {
                    return;
                }
            }
            throw new Exception(quien + " no mantiene el UPDLOCK del socio en dbo.Miembros.");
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
            (Join-Path $coreDir "LimpiezaSocios.cs"),
            (Join-Path $coreDir "Pagos_agregar.cs"),
            (Join-Path $coreDir "Pagos_conexion.cs"),
            (Join-Path $coreDir "VigenciaCalculador.cs"),
            (Join-Path $coreDir "NotificadorCambioMiembro.cs"),
            $pagoButCsPath,
            $pagoTactilCsPath,
            $vigenciaVistaCsPath
        ) + $segFiles + @($harnessPath)

        try {
            Add-Type -AssemblyName WindowsBase
            Add-Type -AssemblyName PresentationCore
            Add-Type -AssemblyName PresentationFramework
            Add-Type -AssemblyName System.Xaml
            $windowsBasePath = [System.Windows.Threading.Dispatcher].Assembly.Location
            $presentationCorePath = [System.Windows.UIElement].Assembly.Location
            $presentationFrameworkPath = [System.Windows.Window].Assembly.Location
            $systemXamlPath = [System.Windows.Markup.XamlReader].Assembly.Location

            [System.IO.File]::WriteAllText($harnessPath, $harnessCode, (New-Object System.Text.UTF8Encoding($false)))
            $cscArgs = @(
                "/nologo", "/target:library", "/out:$tempDll",
                "/r:System.dll", "/r:System.Data.dll", "/r:System.Configuration.dll", "/r:System.Xml.dll", "/r:System.Core.dll",
                "/r:$windowsBasePath", "/r:$presentationCorePath", "/r:$presentationFrameworkPath", "/r:$systemXamlPath"
            ) + $sourceFiles
            $compileOut = & $cscExe @cscArgs 2>&1
            if (Test-Path -LiteralPath $tempDll) {
                $asmBytes = [System.IO.File]::ReadAllBytes($tempDll)
                $compiledAssembly = [System.Reflection.Assembly]::Load($asmBytes)
                Assert-Check "Compilación en fresco de Gym_System.Core + PagoButWindow + ComprobantesHarness" $true "Compilado con $cscExe"
            } else {
                Assert-Check "Compilación en fresco de Gym_System.Core + PagoButWindow + ComprobantesHarness" $false "Error compilando: $($compileOut -join '; ')"
            }
        } finally {
            if ($tempDir -and (Test-Path -LiteralPath $tempDir)) {
                Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }

    $minMemCases = 12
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
    Write-Host "`n--- Sección 3: Pruebas SQL Server en Vivo (Migraciones 005/007, Actualización, Permisos, RCSI y Flujo Completo) ---" -ForegroundColor Yellow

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
        $upgrade005DbName = "SistemaGimnasio_TestCompUpg005_$suffix"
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

            $upgrade005DbBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($masterBuilder.ConnectionString)
            $upgrade005DbBuilder["Initial Catalog"] = $upgrade005DbName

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

            $upgrade005RuntimeDbBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($runtimeDbBuilder.ConnectionString)
            $upgrade005RuntimeDbBuilder["Initial Catalog"] = $upgrade005DbName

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

                    foreach ($db in @($testDbName, $cleanDbName, $rollbackDbName, $upgrade005DbName, $rcsiDbName)) {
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
    AND EXISTS (SELECT 1 FROM sys.key_constraints WHERE name = N'UX_ReferenciasCobroEmitidas_Referencia' AND parent_object_id = OBJECT_ID(N'dbo.ReferenciasCobroEmitidas') AND type = 'UQ')
    AND EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_ReferenciasCobroEmitidas_IdMiembro' AND parent_object_id = OBJECT_ID(N'dbo.ReferenciasCobroEmitidas'))
    AND EXISTS (SELECT 1 FROM sys.foreign_keys WHERE name = N'FK_ReferenciaEmitida_Operador' AND parent_object_id = OBJECT_ID(N'dbo.ReferenciasCobroEmitidas'))
    AND EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_ReferenciasCobroEmitidas_IdMiembro' AND object_id = OBJECT_ID(N'dbo.ReferenciasCobroEmitidas'))
    AND OBJECT_ID(N'dbo.usp_ReferenciaCobro_Emitir', N'P') IS NOT NULL
    AND OBJECT_ID(N'dbo.usp_ReferenciaCobro_Anular', N'P') IS NOT NULL
THEN 1 ELSE 0 END;
"@) -eq 1)
                    Assert-Check "SQL: Instalación limpia de database/SistemaGimnasio.sql incluye esquemas 005 y 007" $cleanOk `
                        "dbo.Pagos, dbo.ReferenciasCobroAnuladas, dbo.ReferenciasCobroEmitidas y procedimientos validados creados"

                    # #69: SistemaGimnasio.sql por sí solo (sin migraciones) ya exige la sesión y atribuye la emisión al operador del token.
                    $cleanOpId = [long](Invoke-SqlScalar -Connection $cleanConn -Sql "INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) OUTPUT INSERTED.id VALUES (N'recep.limpia', N'Recepcion Limpia', N'recepcion', N'HASH_LIM', N'SAL_LIM');")
                    $cleanSocioId = [long](Invoke-SqlScalar -Connection $cleanConn -Sql "INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro) VALUES (N'Socio Limpia', N'Sin Membresía', '2026-01-01'); SELECT CAST(SCOPE_IDENTITY() AS BIGINT);")
                    $cleanTok = ConvertTo-SqlHex (New-SesionOperadorPrueba -Connection $cleanConn -OperadorId $cleanOpId)
                    $cleanSesionOk = ([int](Invoke-SqlScalar -Connection $cleanConn -Sql @"
SET NOCOUNT ON;
DECLARE @Ok INT = 0, @Estado NVARCHAR(30), @IdAnul BIGINT;
BEGIN TRY EXEC dbo.usp_ReferenciaCobro_Emitir @TokenSesion = NULL, @ReferenciaOperacion = N'ref-limpia-sin', @IdMiembro = $cleanSocioId; END TRY
BEGIN CATCH IF ERROR_NUMBER() = 50097 SET @Ok += 1; END CATCH;
EXEC dbo.usp_ReferenciaCobro_Emitir @TokenSesion = $cleanTok, @ReferenciaOperacion = N'ref-limpia', @IdMiembro = $cleanSocioId, @Estado = @Estado OUTPUT;
IF @Estado = N'EMITIDA' SET @Ok += 1;
BEGIN TRY EXEC dbo.usp_ReferenciaCobro_Anular @TokenSesion = NULL, @ReferenciaOperacion = N'ref-limpia', @IdMiembro = $cleanSocioId, @Motivo = N'Sin sesion'; END TRY
BEGIN CATCH IF ERROR_NUMBER() = 50097 SET @Ok += 1; END CATCH;
EXEC dbo.usp_ReferenciaCobro_Anular @TokenSesion = $cleanTok, @ReferenciaOperacion = N'ref-limpia', @IdMiembro = $cleanSocioId, @Motivo = N'Con sesion', @IdAnulacion = @IdAnul OUTPUT, @Estado = @Estado OUTPUT;
IF @Estado = N'ANULADA' SET @Ok += 1;
IF (SELECT COUNT(*) FROM dbo.ReferenciasCobroEmitidas) = 1
    AND EXISTS (SELECT 1 FROM dbo.ReferenciasCobroAnuladas WHERE id = @IdAnul AND OperadorId = $cleanOpId AND OperadorUsuario = N'recep.limpia') SET @Ok += 1;
SELECT @Ok;
"@) -eq 5)
                    Assert-Check "SQL (#69): la instalación limpia sin migraciones exige la sesión del operador en emisión y anulación" $cleanSesionOk "sin token 50097 en ambos; con token, a nombre del operador de la sesión"

                    # #69: Core sobre la instalación limpia (login restringido), paridad con las migraciones y objetos que Core invoca.
                    Invoke-SqlBatches -Connection $cleanConn -SqlScript $leastPrivText.Replace('$(AppSqlUser)', $runtimeLogin)
                    $cleanRuntimeBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($runtimeDbBuilder.ConnectionString)
                    $cleanRuntimeBuilder["Initial Catalog"] = $cleanDbName
                    $limpiaResults = @()
                    if ($null -ne $compiledAssembly) {
                        $limpiaResults = @($compiledAssembly.GetType("Gym_System.Tests.ComprobantesSuiteRunner").GetMethod("EjecutarPruebasInstalacionLimpia").Invoke($null, @(
                            $cleanDbBuilder.ConnectionString,
                            $(if ($isIntegratedOnly) { $cleanDbBuilder.ConnectionString } else { $cleanRuntimeBuilder.ConnectionString }),
                            [long]$cleanOpId,
                            [byte[]](New-SesionOperadorPrueba -Connection $cleanConn -OperadorId $cleanOpId),
                            [byte[]](New-SesionOperadorPrueba -Connection $cleanConn -OperadorId $cleanOpId))))
                        foreach ($r in $limpiaResults) { Assert-Check $r.Nombre ([bool]$r.Exito) $r.Detalle }
                    }
                    Assert-Check "SQL (#69): las pruebas C# sobre la instalación limpia se ejecutaron" ($limpiaResults.Count -eq 2) "Casos: $($limpiaResults.Count)"

                    $coreCs = @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core") -Filter "*.cs" -File -Recurse | Where-Object { $_.FullName -notmatch '[\\/](obj|bin)[\\/]' })
                    $procsCore = @($coreCs | ForEach-Object { [regex]::Matches((Get-Content -LiteralPath $_.FullName -Raw -Encoding UTF8), '"dbo\.(usp_\w+)"') } | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
                    $procsAusentes = @($procsCore | Where-Object { [int](Invoke-SqlScalar -Connection $cleanConn -Sql "SELECT COUNT(*) FROM sys.database_permissions WHERE major_id = OBJECT_ID(N'dbo.$_', N'P') AND grantee_principal_id = DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime') AND permission_name = N'EXECUTE' AND state = 'G';") -ne 1 })
                    Assert-Check "SQL (#69): SistemaGimnasio.sql crea todos los procedimientos que invoca Core y el rol puede ejecutarlos" (($procsCore.Count -ge 15) -and ($procsAusentes.Count -eq 0)) `
                        "$($procsCore.Count) procedimientos en Core; ausentes o sin EXECUTE: [$($procsAusentes -join ', ')]"

                    $huellaEsquemaSql = @"
SELECT (SELECT l + N'~' FROM (
    SELECT N'COL ' + t.name + N'.' + c.name + N' ' + ty.name + N' ' + CONCAT(c.max_length, N',', c.precision, N',', c.scale, N',', c.is_nullable, N',', c.is_identity) AS l
        FROM sys.tables t JOIN sys.columns c ON c.object_id = t.object_id JOIN sys.types ty ON ty.user_type_id = c.user_type_id
    UNION ALL SELECT N'FK ' + name + N' ' + OBJECT_NAME(parent_object_id) + N' ' + delete_referential_action_desc FROM sys.foreign_keys
    UNION ALL SELECT N'IX ' + OBJECT_NAME(i.object_id) + N'.' + i.name + CONCAT(N' ', i.is_unique, N' ', i.filter_definition) FROM sys.indexes i JOIN sys.tables t ON t.object_id = i.object_id WHERE i.name IS NOT NULL AND i.is_primary_key = 0
    UNION ALL SELECT N'CK ' + OBJECT_NAME(parent_object_id) + N' ' + definition FROM sys.check_constraints
    UNION ALL SELECT N'DF ' + OBJECT_NAME(parent_object_id) + N'.' + COL_NAME(parent_object_id, parent_column_id) + N' ' + definition FROM sys.default_constraints
    UNION ALL SELECT N'PER ' + OBJECT_NAME(major_id) + N' ' + permission_name + N' ' + state_desc FROM sys.database_permissions WHERE class = 1 AND grantee_principal_id = DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime') AND major_id > 0
) AS x ORDER BY l COLLATE Latin1_General_100_BIN2 FOR XML PATH(''), TYPE).value('.', 'NVARCHAR(MAX)');
"@
                    $lineasLimpia = @(Get-HuellaEsquema $cleanConn $huellaEsquemaSql)
                    foreach ($mig in @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot "database\migrations") -Filter "*.sql" -File | Sort-Object Name)) {
                        Invoke-SqlBatches -Connection $cleanConn -SqlScript (Get-Content -LiteralPath $mig.FullName -Raw -Encoding UTF8)
                    }
                    $lineasMigrada = @(Get-HuellaEsquema $cleanConn $huellaEsquemaSql)
                    $difEsquema = @(Compare-Object -ReferenceObject $lineasLimpia -DifferenceObject $lineasMigrada)
                    Assert-Check "SQL (#69): paridad: aplicar todas las migraciones sobre SistemaGimnasio.sql no cambia tablas, restricciones, módulos ni permisos" (($lineasLimpia.Count -gt 200) -and ($difEsquema.Count -eq 0)) `
                        "$($lineasLimpia.Count) elementos; diferencias: $((@($difEsquema | Select-Object -First 10 | ForEach-Object { "$($_.SideIndicator) $($_.InputObject)" })) -join '; ')"

                    # Reejecutar la 006 o la 008 después de la 010 no devuelve la lectura de la hora anterior a los bloqueos.
                    Invoke-SqlBatches -Connection $cleanConn -SqlScript $mig006Text
                    Invoke-SqlBatches -Connection $cleanConn -SqlScript $mig008Text
                    $difReejecucion = @(Compare-Object -ReferenceObject $lineasMigrada -DifferenceObject @(Get-HuellaEsquema $cleanConn $huellaEsquemaSql))
                    Assert-Check "SQL (#69): reejecutar la 006 y la 008 tras la 010 conserva los procedimientos de sesión corregidos" ($difReejecucion.Count -eq 0) "Diferencias: $($difReejecucion.Count)"

                    # #69: protección en el servidor. La 007 histórica real (la que instalaba los procedimientos sin sesión) falla y se
                    # revierte entera sobre una base con la 010, aunque la ejecute un instalador antiguo o el DBA a mano.
                    $filasSql = "SELECT CONCAT((SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroEmitidas), N'|', (SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas), N'|', (SELECT COUNT_BIG(*) FROM dbo.Pagos), N'|', @@TRANCOUNT);"
                    $antesHist = @(Get-HuellaEsquema $cleanConn $huellaEsquemaSql); $filasAntesHist = [string](Invoke-SqlScalar -Connection $cleanConn -Sql $filasSql)
                    $errorHist = ""
                    try { Invoke-SqlBatches -Connection $cleanConn -SqlScript $mig007HistText } catch { $errorHist = $_.Exception.Message }
                    $despuesHist = @(Get-HuellaEsquema $cleanConn $huellaEsquemaSql)
                    $difHist = @(Compare-Object -ReferenceObject $antesHist -DifferenceObject $despuesHist)
                    Assert-Check "SQL (#69): la 007 histórica sobre una base con la 010 falla y se revierte sin cambiar esquema, permisos ni datos" (
                        ($errorHist -match 'ya tiene la migraci.n 010') -and ($difHist.Count -eq 0) -and ([string](Invoke-SqlScalar -Connection $cleanConn -Sql $filasSql) -eq $filasAntesHist)
                    ) "error: $errorHist; diferencias=$($difHist.Count)"

                    # Cada procedimiento por separado, con CREATE OR ALTER y con ALTER; una versión nueva que sí exige la sesión se admite.
                    $ddlRechazados = 0
                    foreach ($ddl in @(
                        "CREATE OR ALTER PROCEDURE dbo.usp_ReferenciaCobro_Emitir @OperadorId BIGINT AS SELECT 1;",
                        "ALTER PROCEDURE dbo.usp_ReferenciaCobro_Anular @OperadorId BIGINT AS SELECT 1;",
                        "ALTER PROCEDURE dbo.usp_ReferenciaCobro_Anular @TokenSesion VARBINARY(32), @OperadorId BIGINT AS SELECT 1;"
                    )) { try { [void](Invoke-SqlScalar -Connection $cleanConn -Sql $ddl) } catch { if ($_.Exception.Message -match 'ya tiene la migraci.n 010') { $ddlRechazados++ } } }
                    $ddlAdmitido = $true
                    try {
                        [void](Invoke-SqlScalar -Connection $cleanConn -Sql "BEGIN TRANSACTION; EXEC(N'ALTER PROCEDURE dbo.usp_ReferenciaCobro_Anular @TokenSesion VARBINARY(32), @Nuevo INT = 0 AS SELECT 1;'); ROLLBACK;")
                        [void](Invoke-SqlScalar -Connection $cleanConn -Sql "BEGIN TRANSACTION; EXEC(N'CREATE PROCEDURE dbo.usp_AjenoEnsayo @OperadorId BIGINT AS SELECT 1;'); ROLLBACK;")
                    } catch { $ddlAdmitido = $false }
                    $difDdl = @(Compare-Object -ReferenceObject $antesHist -DifferenceObject @(Get-HuellaEsquema $cleanConn $huellaEsquemaSql))
                    Assert-Check "SQL (#69): el trigger de base rechaza cualquier Emitir/Anular sin sesión y admite versiones nuevas con token y procedimientos ajenos" (($ddlRechazados -eq 3) -and $ddlAdmitido -and ($difDdl.Count -eq 0)) "rechazados=$ddlRechazados/3; admitidos=$ddlAdmitido; diferencias=$($difDdl.Count)"

                    # #78: importes no negativos. Las altas se prueban con las restricciones de SistemaGimnasio.sql y con las de la 012
                    # creadas sobre una base que ya tenía negativos (se conservan y no estorban a retirar el plan ni a dar de baja al socio).
                    $ckImportes = "N'CK_Membresias_Precio_NoNegativo', N'CK_Pagos_Monto_NoNegativo', N'CK_Pagos_PrecioPlanHistorico_NoNegativo', N'CK_Visitas_Precio_NoNegativo'"
                    $estadoCkSql = "SELECT CONCAT(COUNT(*), N'|', SUM(CAST(is_disabled AS INT)), N'|', SUM(CAST(is_not_trusted AS INT))) FROM sys.check_constraints WHERE name IN ($ckImportes);"
                    $altasImporteSql = @"
SET NOCOUNT ON;
SET XACT_ABORT OFF; -- la conexión hereda el ON de las migraciones, que anularía la transacción al primer 547
DECLARE @Ok INT = 0, @Plan BIGINT;
BEGIN TRANSACTION;
INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES (N'Cortesia 78', 1, 0, N'Meses'); SET @Plan = SCOPE_IDENTITY();
INSERT INTO dbo.Visitas (nombre, fecha, precio) VALUES (N'Cortesia 78', '2026-08-01', 0);
INSERT INTO dbo.Pagos (IdMembresia, Fecha, Monto, PrecioPlanHistorico, MedioPago, OperadorId, OperadorUsuario) VALUES (@Plan, '2026-08-01', 0, 0, N'Efectivo', $cleanOpId, N'recep.limpia');
SET @Ok += 1;
BEGIN TRY INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES (N'Neg 78', 1, -0.01, N'Meses'); END TRY
BEGIN CATCH IF ERROR_NUMBER() = 547 AND ERROR_MESSAGE() LIKE N'%CK[_]Membresias[_]Precio[_]NoNegativo%' SET @Ok += 1; END CATCH;
BEGIN TRY UPDATE dbo.Membresias SET precio = -1 WHERE id = @Plan; END TRY
BEGIN CATCH IF ERROR_NUMBER() = 547 SET @Ok += 1; END CATCH;
BEGIN TRY INSERT INTO dbo.Visitas (nombre, fecha, precio) VALUES (N'Neg 78', '2026-08-01', -0.01); END TRY
BEGIN CATCH IF ERROR_NUMBER() = 547 AND ERROR_MESSAGE() LIKE N'%CK[_]Visitas[_]Precio[_]NoNegativo%' SET @Ok += 1; END CATCH;
BEGIN TRY INSERT INTO dbo.Pagos (IdMembresia, Fecha, Monto, MedioPago, OperadorId, OperadorUsuario) VALUES (@Plan, '2026-08-01', -0.01, N'Efectivo', $cleanOpId, N'recep.limpia'); END TRY
BEGIN CATCH IF ERROR_NUMBER() = 547 AND ERROR_MESSAGE() LIKE N'%CK[_]Pagos[_]Monto[_]NoNegativo%' SET @Ok += 1; END CATCH;
BEGIN TRY INSERT INTO dbo.Pagos (IdMembresia, Fecha, Monto, PrecioPlanHistorico, MedioPago, OperadorId, OperadorUsuario) VALUES (@Plan, '2026-08-01', 1, -0.01, N'Efectivo', $cleanOpId, N'recep.limpia'); END TRY
BEGIN CATCH IF ERROR_NUMBER() = 547 AND ERROR_MESSAGE() LIKE N'%CK[_]Pagos[_]PrecioPlanHistorico[_]NoNegativo%' SET @Ok += 1; END CATCH;
ROLLBACK;
SELECT @Ok;
"@
                    $ckLimpia = [string](Invoke-SqlScalar -Connection $cleanConn -Sql $estadoCkSql)
                    $altasLimpia = [int](Invoke-SqlScalar -Connection $cleanConn -Sql $altasImporteSql)
                    Assert-Check "SQL (#78): la instalación limpia rechaza importes negativos en planes, cobros y visitas y admite 0 (cortesía)" (($ckLimpia -eq '4|0|0') -and ($altasLimpia -eq 6)) "restricciones|deshabilitadas|sin verificar=$ckLimpia; comprobaciones=$altasLimpia/6"

                    $socio78 = [long](Invoke-SqlScalar -Connection $cleanConn -Sql @"
SET NOCOUNT ON;
ALTER TABLE dbo.Membresias DROP CONSTRAINT CK_Membresias_Precio_NoNegativo;
ALTER TABLE dbo.Pagos DROP CONSTRAINT CK_Pagos_Monto_NoNegativo, CK_Pagos_PrecioPlanHistorico_NoNegativo;
ALTER TABLE dbo.Visitas DROP CONSTRAINT CK_Visitas_Precio_NoNegativo;
DECLARE @Socio BIGINT, @Plan BIGINT;
INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro) VALUES (N'Socio Previo 78', N'Activo', '2026-01-01'); SET @Socio = SCOPE_IDENTITY();
INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES (N'Previo 78', 1, -50, N'Meses'); SET @Plan = SCOPE_IDENTITY();
INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico, NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico, MedioPago, OperadorId, OperadorUsuario)
VALUES (@Plan, @Socio, '2026-07-01', -50, N'ref-previo-78', N'Socio Previo 78', N'Previo 78', -50, 1, N'Meses', N'Efectivo', $cleanOpId, N'recep.limpia');
INSERT INTO dbo.Visitas (nombre, fecha, precio) VALUES (N'Previo 78', '2026-07-01', -20);
SELECT @Socio;
"@)
                    $datos78Sql = "SELECT CONCAT((SELECT CONCAT(COUNT(*), N'/', SUM(precio)) FROM dbo.Membresias), N'|', (SELECT CONCAT(COUNT(*), N'/', SUM(Monto), N'/', SUM(PrecioPlanHistorico)) FROM dbo.Pagos), N'|', (SELECT CONCAT(COUNT(*), N'/', SUM(precio)) FROM dbo.Visitas));"
                    $negativos78Sql = "SELECT CONCAT((SELECT COUNT(*) FROM dbo.Membresias WHERE precio = -50), N'|', (SELECT COUNT(*) FROM dbo.Pagos WHERE Monto = -50 AND PrecioPlanHistorico = -50), N'|', (SELECT COUNT(*) FROM dbo.Visitas WHERE precio = -20));"
                    $datosAntes78 = [string](Invoke-SqlScalar -Connection $cleanConn -Sql $datos78Sql)
                    Invoke-SqlBatches -Connection $cleanConn -SqlScript $mig012Text
                    $ckPrevios = [string](Invoke-SqlScalar -Connection $cleanConn -Sql $estadoCkSql)
                    [void](Invoke-SqlScalar -Connection $cleanConn -Sql "ALTER TABLE dbo.Pagos NOCHECK CONSTRAINT CK_Pagos_Monto_NoNegativo;")
                    Invoke-SqlBatches -Connection $cleanConn -SqlScript $mig012Text
                    $ckReejecutada = [string](Invoke-SqlScalar -Connection $cleanConn -Sql $estadoCkSql)
                    $datosDespues78 = [string](Invoke-SqlScalar -Connection $cleanConn -Sql $datos78Sql)
                    $negativos78 = [string](Invoke-SqlScalar -Connection $cleanConn -Sql $negativos78Sql)
                    $altasMigrada = [int](Invoke-SqlScalar -Connection $cleanConn -Sql $altasImporteSql)
                    Assert-Check "SQL (#78): la 012 (dos ejecuciones) conserva los importes negativos anteriores, reactiva una restricción deshabilitada y rechaza los nuevos" (
                        ($ckPrevios -eq '4|0|4') -and ($ckReejecutada -eq '4|0|4') -and ($negativos78 -eq '1|1|1') -and ($datosDespues78 -ceq $datosAntes78) -and ($altasMigrada -eq 6)
                    ) "restricciones=$ckPrevios -> $ckReejecutada; datos $datosAntes78 -> $datosDespues78; negativos conservados=$negativos78; comprobaciones=$altasMigrada/6"

                    $tok78 = ConvertTo-SqlHex (New-SesionOperadorPrueba -Connection $cleanConn -OperadorId $cleanOpId)
                    $anular78 = [string](Invoke-SqlScalar -Connection $cleanConn -Sql @"
SET NOCOUNT ON;
DECLARE @Emision NVARCHAR(30), @Anulacion NVARCHAR(30), @IdAnul BIGINT;
EXEC dbo.usp_ReferenciaCobro_Emitir @TokenSesion = $tok78, @ReferenciaOperacion = N'ref-previo-78', @IdMiembro = $socio78, @Estado = @Emision OUTPUT;
EXEC dbo.usp_ReferenciaCobro_Anular @TokenSesion = $tok78, @ReferenciaOperacion = N'ref-previo-78', @IdMiembro = $socio78, @Motivo = N'Pago previo negativo', @IdAnulacion = @IdAnul OUTPUT, @Estado = @Anulacion OUTPUT;
SELECT CONCAT(@Emision, N'|', @Anulacion, N'|', (SELECT COUNT(*) FROM dbo.ReferenciasCobroAnuladas WHERE ReferenciaOperacion = N'ref-previo-78'), N'|', (SELECT FolioComprobante FROM dbo.Pagos WHERE ReferenciaOperacion = N'ref-previo-78'));
"@)
                    Assert-Check "SQL (#78): con la 012, la referencia de un pago negativo anterior sigue reconocida como pagada, conserva su folio y no se anula" ($anular78 -match '^YA_PAGADA\|YA_REGISTRADO\|0\|COMP-\d{6}$') "emisión|anulación|anuladas|folio: $anular78"

                    $gestion78 = ""
                    try {
                        $gestion78 = [string](Invoke-SqlScalar -Connection $cleanConn -Sql @"
SET NOCOUNT ON;
UPDATE dbo.Membresias SET activa = 0, fechaRetiro = GETDATE() WHERE nombre = N'Previo 78';
DELETE FROM dbo.Miembros WHERE id = $socio78;
UPDATE dbo.Membresias SET precio = 50 WHERE nombre = N'Previo 78';
SELECT CONCAT((SELECT COUNT(*) FROM dbo.Pagos WHERE Monto = -50 AND IdMiembro IS NULL), N'|', (SELECT COUNT(*) FROM dbo.Membresias WHERE nombre = N'Previo 78' AND activa = 0 AND precio = 50));
"@)
                    } catch { $gestion78 = $_.Exception.Message }
                    Assert-Check "SQL (#78): con la 012, un plan negativo anterior se puede retirar y corregir, y su socio darse de baja sin perder el pago" ($gestion78 -eq '1|1') "resultado: $gestion78"

                    # #69 (a): la función canónica no depende del nivel de compatibilidad (TRANSLATE exigía SQL Server 2017 en adelante).
                    [void](Invoke-SqlScalar -Connection $cleanConn -Sql "ALTER DATABASE [$cleanDbName] SET COMPATIBILITY_LEVEL = 120;")
                    $canonica120 = [string](Invoke-SqlScalar -Connection $cleanConn -Sql "SELECT dbo.fn_ReferenciaCobro_Canonica(N' OP  CAJA' + NCHAR(160) + NCHAR(8195) + N'7' + NCHAR(9) + N'x  ');")
                    Assert-Check "SQL (#69): fn_ReferenciaCobro_Canonica funciona con COMPATIBILITY_LEVEL = 120" ($canonica120 -ceq 'OP CAJA 7 x') "resultado='$canonica120'"
                } finally {
                    $cleanConn.Close()
                    $cleanConn.Dispose()
                }

                # 3b. Rollback atómico de migración 005 ante falla intermedia (verifica error 547 en FK_Pago_Operador y reversión de columnas creadas en paso 1)
                #     y fallo cerrado de migración 007 sin dbo.ReferenciasCobroAnuladas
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

                    # Migración 007 falla cerrado si falta dbo.ReferenciasCobroAnuladas (de 005)
                    $mig007FalloPrereq = $false
                    try {
                        Invoke-SqlBatches -Connection $rbConn -SqlScript $mig007Text
                    } catch {
                        $mig007FalloPrereq = $_.Exception.Message -match 'ReferenciasCobroAnuladas'
                    }
                    $mig007SinTabla = ([int](Invoke-SqlScalar -Connection $rbConn -Sql "SELECT CASE WHEN OBJECT_ID(N'dbo.ReferenciasCobroEmitidas', N'U') IS NULL AND @@TRANCOUNT = 0 THEN 1 ELSE 0 END;") -eq 1)
                    Assert-Check "SQL: Migración 007 falla cerrado si falta dbo.ReferenciasCobroAnuladas (migración 005 previa)" ($mig007FalloPrereq -and $mig007SinTabla) `
                        "Prerrequisito verificado sin crear dbo.ReferenciasCobroEmitidas ni dejar transacciones abiertas"
                } finally {
                    $rbConn.Close()
                    $rbConn.Dispose()
                }

                # 3b2 (Menor #2 de #43): Actualización desde la versión anterior de la 005 (sin ReferenciasCobroAnuladas)
                #     con comprobantes ya emitidos y rl_GymAppRuntime ya configurado
                $upgConn = New-Object System.Data.SqlClient.SqlConnection($upgrade005DbBuilder.ConnectionString)
                $upgConn.Open()
                try {
                    [void](Invoke-SqlScalar -Connection $upgConn -Sql @"
CREATE TABLE dbo.Membresias (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, nombre NVARCHAR(100) NOT NULL, duracion INT NOT NULL, precio DECIMAL(10,2) NOT NULL, unidadDuracion NVARCHAR(20) NOT NULL);
CREATE TABLE dbo.Miembros (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, nombre NVARCHAR(100) NOT NULL, telefono NVARCHAR(20) NULL, direccion NVARCHAR(200) NULL, edad INT NULL, estado NVARCHAR(20) NULL DEFAULT ('Activo'), fechaRegistro DATETIME NOT NULL, fechaInicio DATETIME NULL, fechaFin DATETIME NULL, idMembresia BIGINT NULL, huella NVARCHAR(MAX) NULL);
CREATE TABLE dbo.Pagos (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, IdMembresia BIGINT NOT NULL, Fecha DATETIME NOT NULL, Monto DECIMAL(10,2) NOT NULL);
CREATE TABLE dbo.Visitas (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, nombre NVARCHAR(100) NOT NULL, fecha DATETIME NOT NULL, precio DECIMAL(10,2) NOT NULL);
ALTER TABLE dbo.Miembros ADD CONSTRAINT FK_Miembro_Membresia FOREIGN KEY(idMembresia) REFERENCES dbo.Membresias(id);
ALTER TABLE dbo.Pagos ADD CONSTRAINT FK_Pago_Membresia FOREIGN KEY(IdMembresia) REFERENCES dbo.Membresias(id) ON DELETE CASCADE;

INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES (N'Plan Upgrade 005', 1, 500.00, N'Meses');
INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro) VALUES (N'Socio Upgrade 005', N'Sin Membresía', '2026-01-01');
INSERT INTO dbo.Pagos (IdMembresia, Fecha, Monto) VALUES (1, '2026-04-01T09:00:00', 480.00);
"@)

                    Invoke-SqlBatches -Connection $upgConn -SqlScript $mig001Text
                    Invoke-SqlBatches -Connection $upgConn -SqlScript $mig002Text
                    Invoke-SqlBatches -Connection $upgConn -SqlScript $mig003Text
                    Invoke-SqlBatches -Connection $upgConn -SqlScript $mig004Text
                    Invoke-SqlBatches -Connection $upgConn -SqlScript $mig005Text

                    # Simular exactamente la versión anterior de 005 (antes de añadir ReferenciasCobroAnuladas):
                    # retirar ReferenciasCobroAnuladas, emitir comprobantes reales y configurar rl_GymAppRuntime antes del upgrade.
                    [void](Invoke-SqlScalar -Connection $upgConn -Sql "DROP TABLE dbo.ReferenciasCobroAnuladas;")

                    $upgOpId = [long](Invoke-SqlScalar -Connection $upgConn -Sql "INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) OUTPUT INSERTED.id VALUES (N'recep.upg005', N'Recepcion Upgrade 005', N'recepcion', N'HASH_UPG', N'SAL_UPG');")
                    [void](Invoke-SqlScalar -Connection $upgConn -Sql @"
INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico, NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico, MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico, VigenciaInicioHistorico, VigenciaFinHistorico)
VALUES
    (1, 1, '2026-07-01T10:00:00', 500.00, N'ref-upg005-comp-1', N'Socio Upgrade 005', N'Plan Upgrade 005', 500.00, 1, N'Meses', N'Efectivo', $upgOpId, N'recep.upg005', N'Recepcion Upgrade 005', '2026-07-01', '2026-08-01'),
    (1, 1, '2026-08-01T10:00:00', 500.00, N'ref-upg005-comp-2', N'Socio Upgrade 005', N'Plan Upgrade 005', 500.00, 1, N'Meses', N'Tarjeta',  $upgOpId, N'recep.upg005', N'Recepcion Upgrade 005', '2026-08-01', '2026-09-01');
"@)

                    # Configurar rl_GymAppRuntime ANTES del upgrade (cuando ni ReferenciasCobroAnuladas ni ReferenciasCobroEmitidas existen)
                    $lpUpg = $leastPrivText.Replace('$(AppSqlUser)', $runtimeLogin)
                    Invoke-SqlBatches -Connection $upgConn -SqlScript $lpUpg

                    $preUpgOk = ([int](Invoke-SqlScalar -Connection $upgConn -Sql @"
SELECT CASE WHEN OBJECT_ID(N'dbo.ReferenciasCobroAnuladas', N'U') IS NULL
    AND OBJECT_ID(N'dbo.ReferenciasCobroEmitidas', N'U') IS NULL
    AND (SELECT COUNT(*) FROM dbo.Pagos) = 3
    AND (SELECT COUNT(*) FROM dbo.Pagos WHERE FolioComprobante IN (N'COMP-000002', N'COMP-000003')) = 2
    AND (SELECT COUNT(*) FROM dbo.Pagos WHERE MedioPago IS NULL AND FolioComprobante IS NULL) = 1
    AND EXISTS (SELECT 1 FROM sys.database_principals WHERE name = N'rl_GymAppRuntime' AND type = 'R')
THEN 1 ELSE 0 END;
"@) -eq 1)

                    # Ejecutar actualización con 005 actual SIN re-ejecutar Configure-SqlLeastPrivilege.sql
                    Invoke-SqlBatches -Connection $upgConn -SqlScript $mig005Text

                    # Bloqueante #1 (#43 r1): actualización parcial (005 sin 007). La anulación debe fallar con
                    # EsquemaIncompletoException, tanto la cruzada (B sobre referencia de A) como la del titular.
                    $upgSocioB = [long](Invoke-SqlScalar -Connection $upgConn -Sql "INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro) OUTPUT INSERTED.id VALUES (N'Socio B Upgrade 005', N'Sin Membresía', '2026-01-02');")
                    $sin007Results = @()
                    if ($null -ne $compiledAssembly) {
                        $upgEffectiveRuntimeCs = if ($isIntegratedOnly) { $upgrade005DbBuilder.ConnectionString } else { $upgrade005RuntimeDbBuilder.ConnectionString }
                        $runnerSin007 = $compiledAssembly.GetType("Gym_System.Tests.ComprobantesSuiteRunner")
                        $sin007Results = @($runnerSin007.GetMethod("EjecutarPruebasEsquemaSin007").Invoke($null, @(
                            $upgrade005DbBuilder.ConnectionString,
                            $upgEffectiveRuntimeCs,
                            [long]$upgOpId,
                            [long]1,
                            [long]$upgSocioB
                        )))
                        foreach ($r in $sin007Results) {
                            Assert-Check $r.Nombre ([bool]$r.Exito) $r.Detalle
                        }
                    }
                    Assert-Check "SQL Bloqueante #1 (#43 r1): la prueba C# sobre base 005 sin 007 se ejecutó" ($sin007Results.Count -ge 1) `
                        "Casos ejecutados sobre 005 sin 007: $($sin007Results.Count)"

                    # Anulaciones creadas por la 005 antes de la 007 (como las insertaba la aplicación anterior),
                    # incluida una histórica sin socio (IdMiembro NULL)
                    [void](Invoke-SqlScalar -Connection $upgConn -Sql @"
INSERT INTO dbo.ReferenciasCobroAnuladas (ReferenciaOperacion, IdMiembro, Motivo, OperadorId, OperadorUsuario)
VALUES (N'ref-upg005-anul-pre', 1, N'Anulada antes de 007', $upgOpId, N'recep.upg005'),
       (N'ref-upg005-anul-null', NULL, N'Anulada sin socio antes de 007', $upgOpId, N'recep.upg005');
"@)

                    # Aplicar 007 (dos veces). No crea los procedimientos: hasta la 010 no se puede emitir, cobrar ni anular (#69).
                    Invoke-SqlBatches -Connection $upgConn -SqlScript $mig007Text
                    Invoke-SqlBatches -Connection $upgConn -SqlScript $mig007Text

                    $backfillOk = ([int](Invoke-SqlScalar -Connection $upgConn -Sql @"
SELECT CASE WHEN (SELECT COUNT(*) FROM dbo.ReferenciasCobroEmitidas WHERE ReferenciaOperacion = N'ref-upg005-anul-pre' AND IdMiembro = 1 AND OperadorUsuario = N'recep.upg005') = 1
    AND NOT EXISTS (SELECT 1 FROM dbo.ReferenciasCobroEmitidas WHERE ReferenciaOperacion = N'ref-upg005-anul-null')
    AND (SELECT COUNT(*) FROM dbo.ReferenciasCobroAnuladas) = 2
    AND EXISTS (SELECT 1 FROM sys.key_constraints WHERE name = N'UX_ReferenciasCobroEmitidas_ReferenciaMiembro' AND parent_object_id = OBJECT_ID(N'dbo.ReferenciasCobroEmitidas') AND type = 'UQ')
    AND EXISTS (SELECT 1 FROM sys.foreign_keys WHERE name = N'FK_ReferenciaAnulada_Emision' AND parent_object_id = OBJECT_ID(N'dbo.ReferenciasCobroAnuladas') AND referenced_object_id = OBJECT_ID(N'dbo.ReferenciasCobroEmitidas') AND is_disabled = 0 AND is_not_trusted = 0)
    AND (SELECT COUNT(*) FROM sys.foreign_key_columns fkc JOIN sys.foreign_keys fk ON fk.object_id = fkc.constraint_object_id WHERE fk.name = N'FK_ReferenciaAnulada_Emision') = 2
    AND EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_ReferenciasCobroAnuladas_IdMiembroAlta' AND is_disabled = 0 AND is_not_trusted = 1)
THEN 1 ELSE 0 END;
"@) -eq 1)
                    Assert-Check "SQL Bloqueante #2 (#43 r1): 007 completa la emisión de anulaciones previas (backfill) y crea FK compuesta confiable; la histórica sin socio queda exenta (CK WITH NOCHECK)" $backfillOk `
                        "ref-upg005-anul-pre -> emisión socio 1; ref-upg005-anul-null sin emisión; FK_ReferenciaAnulada_Emision (2 columnas, trusted) y CK_ReferenciasCobroAnuladas_IdMiembroAlta"

                    # 007 aplicada sobre una 007 anterior (sin clave compuesta, FK ni CK) que dejó pasar:
                    # - una anulación cruzada por INSERT directo (referencia emitida a 1 anulada para B),
                    # - otra anulación sin emisión (no pagada),
                    # - (#43 r2 a) anulaciones históricas sobre referencias YA PAGADAS (una de socio 1 y otra con Pagos.IdMiembro NULL):
                    #   el backfill de 007 NO debe atribuir a socio B ninguna referencia ya pagada.
                    [void](Invoke-SqlScalar -Connection $upgConn -Sql @"
ALTER TABLE dbo.ReferenciasCobroAnuladas DROP CONSTRAINT FK_ReferenciaAnulada_Emision;
ALTER TABLE dbo.ReferenciasCobroAnuladas DROP CONSTRAINT CK_ReferenciasCobroAnuladas_IdMiembroAlta;
ALTER TABLE dbo.ReferenciasCobroEmitidas DROP CONSTRAINT UX_ReferenciasCobroEmitidas_ReferenciaMiembro;
INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico, NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico, MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico, VigenciaInicioHistorico, VigenciaFinHistorico)
VALUES (1, NULL, '2026-08-05T10:00:00', 100.00, N'ref-upg007-pagada-null', N'Socio Dado Baja Hist', N'Plan Upgrade 005', 100.00, 1, N'Meses', N'Efectivo', $upgOpId, N'recep.upg005', N'Recepcion Upgrade 005', '2026-08-05', '2026-09-05');
INSERT INTO dbo.ReferenciasCobroEmitidas (ReferenciaOperacion, IdMiembro, OperadorId, OperadorUsuario)
VALUES (N'ref-upg007-cruzada', 1, $upgOpId, N'recep.upg005');
INSERT INTO dbo.ReferenciasCobroAnuladas (ReferenciaOperacion, IdMiembro, Motivo, OperadorId, OperadorUsuario)
VALUES (N'ref-upg007-cruzada', $upgSocioB, N'Cruzada con 007 anterior', $upgOpId, N'recep.upg005'),
       (N'ref-upg007-sinemision', 1, N'Sin emision con 007 anterior', $upgOpId, N'recep.upg005'),
       (N'ref-upg005-comp-1', $upgSocioB, N'Anulacion contradictoria de pago socio 1', $upgOpId, N'recep.upg005'),
       (N'ref-upg007-pagada-null', $upgSocioB, N'Anulacion contradictoria de pago socio baja', $upgOpId, N'recep.upg005');
"@)
                    $prev007Ok = ([int](Invoke-SqlScalar -Connection $upgConn -Sql "SELECT CASE WHEN OBJECT_ID(N'FK_ReferenciaAnulada_Emision', N'F') IS NULL AND OBJECT_ID(N'UX_ReferenciasCobroEmitidas_ReferenciaMiembro', N'UQ') IS NULL THEN 1 ELSE 0 END;") -eq 1)
                    Invoke-SqlBatches -Connection $upgConn -SqlScript $mig007Text
                    Invoke-SqlBatches -Connection $upgConn -SqlScript $mig007Text
                    $prev007Ok = $prev007Ok -and ([int](Invoke-SqlScalar -Connection $upgConn -Sql @"
SELECT CASE WHEN (SELECT COUNT(*) FROM dbo.ReferenciasCobroEmitidas WHERE ReferenciaOperacion = N'ref-upg007-sinemision' AND IdMiembro = 1) = 1
    AND (SELECT COUNT(*) FROM dbo.ReferenciasCobroEmitidas WHERE ReferenciaOperacion = N'ref-upg007-cruzada') = 1
    AND (SELECT IdMiembro FROM dbo.ReferenciasCobroEmitidas WHERE ReferenciaOperacion = N'ref-upg007-cruzada') = 1
    AND NOT EXISTS (SELECT 1 FROM dbo.ReferenciasCobroEmitidas WHERE ReferenciaOperacion = N'ref-upg005-comp-1')
    AND NOT EXISTS (SELECT 1 FROM dbo.ReferenciasCobroEmitidas WHERE ReferenciaOperacion = N'ref-upg007-pagada-null')
    AND (SELECT COUNT(*) FROM dbo.ReferenciasCobroAnuladas) = 6
    AND EXISTS (SELECT 1 FROM sys.key_constraints WHERE name = N'UX_ReferenciasCobroEmitidas_ReferenciaMiembro' AND type = 'UQ')
    AND EXISTS (SELECT 1 FROM sys.foreign_keys WHERE name = N'FK_ReferenciaAnulada_Emision' AND is_disabled = 0 AND is_not_trusted = 1)
    AND EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_ReferenciasCobroAnuladas_IdMiembroAlta' AND is_disabled = 0)
THEN 1 ELSE 0 END;
"@) -eq 1)
                    Assert-Check "SQL Bloqueante (#43 r2 a): 007 sobre una 007 anterior es idempotente, completa emisiones faltantes y nunca atribuye en backfill referencias ya pagadas (con o sin IdMiembro)" $prev007Ok `
                        "ref-upg005-comp-1 y ref-upg007-pagada-null sin emisión en ReferenciasCobroEmitidas; ref-upg007-cruzada conserva socio 1; FK_ReferenciaAnulada_Emision activa (WITH NOCHECK)"

                    # #69 punto 2: si una 007 anterior YA había creado emisiones erróneas por backfill para referencias
                    # ya pagadas (socio 1 o pago huérfano con IdMiembro NULL), reaplicar la 007 las repara sin perder
                    # pagos ni anulaciones y mantiene FK_ReferenciaAnulada_Emision activa.
                    [void](Invoke-SqlScalar -Connection $upgConn -Sql @"
INSERT INTO dbo.ReferenciasCobroEmitidas (ReferenciaOperacion, IdMiembro, OperadorId, OperadorUsuario)
VALUES (N'ref-upg005-comp-1', $upgSocioB, $upgOpId, N'recep.upg005'),
       (N'ref-upg007-pagada-null', $upgSocioB, $upgOpId, N'recep.upg005');
-- El pago huérfano solo contradice la emisión de B porque su auditoría EXITOSO demuestra que era de otro socio.
INSERT INTO dbo.AuditoriaOperaciones (operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, detalle, resultado, trimestre)
SELECT $upgOpId, N'recep.upg005', N'recepcion', N'COBRO', N'COBRO_PLAN', N'Pago', id, N'SocioId=9999; PlanId=1; Ref=ref-upg007-pagada-null', N'EXITOSO', N'2026-Q3'
FROM dbo.Pagos WHERE ReferenciaOperacion = N'ref-upg007-pagada-null';
"@)
                    Invoke-SqlBatches -Connection $upgConn -SqlScript $mig007Text
                    Invoke-SqlBatches -Connection $upgConn -SqlScript $mig007Text
                    $repair007Ok = ([int](Invoke-SqlScalar -Connection $upgConn -Sql @"
SELECT CASE WHEN NOT EXISTS (SELECT 1 FROM dbo.ReferenciasCobroEmitidas WHERE ReferenciaOperacion = N'ref-upg005-comp-1')
    AND NOT EXISTS (SELECT 1 FROM dbo.ReferenciasCobroEmitidas WHERE ReferenciaOperacion = N'ref-upg007-pagada-null')
    AND (SELECT COUNT(*) FROM dbo.ReferenciasCobroEmitidas WHERE ReferenciaOperacion = N'ref-upg007-sinemision' AND IdMiembro = 1) = 1
    AND (SELECT IdMiembro FROM dbo.ReferenciasCobroEmitidas WHERE ReferenciaOperacion = N'ref-upg007-cruzada') = 1
    AND (SELECT COUNT(*) FROM dbo.ReferenciasCobroAnuladas) = 6
    AND (SELECT COUNT(*) FROM dbo.Pagos) = 4
    AND (SELECT SUM(Monto) FROM dbo.Pagos) = 1580.00
    AND EXISTS (SELECT 1 FROM sys.foreign_keys WHERE name = N'FK_ReferenciaAnulada_Emision' AND is_disabled = 0 AND is_not_trusted = 1)
    AND EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_ReferenciasCobroAnuladas_IdMiembroAlta' AND is_disabled = 0)
THEN 1 ELSE 0 END;
"@) -eq 1)
                    Assert-Check "SQL (#69 punto 2): reaplicar 007 repara emisiones erróneas del backfill anterior que contradicen pagos existentes y conserva FK activa" $repair007Ok `
                        "ref-upg005-comp-1 y ref-upg007-pagada-null retiradas de ReferenciasCobroEmitidas; emisiones válidas, pagos (4) y anulaciones (6) intactos; FK_ReferenciaAnulada_Emision habilitada"

                    # #69: sin los procedimientos de la 010, o con los de la 007 anterior (operador declarado), Core falla cerrado;
                    # Configure-SqlLeastPrivilege.sql retira el EXECUTE sobre la versión anterior.
                    $probarSin010 = {
                        param([string]$Escenario)
                        if ($null -eq $compiledAssembly) { return @() }
                        $csSin010 = if ($isIntegratedOnly) { $upgrade005DbBuilder.ConnectionString } else { $upgrade005RuntimeDbBuilder.ConnectionString }
                        return @($compiledAssembly.GetType("Gym_System.Tests.ComprobantesSuiteRunner").GetMethod("EjecutarPruebasEsquemaSin010").Invoke($null, @(
                            $upgrade005DbBuilder.ConnectionString, $csSin010, [long]$upgOpId, [long]1, $Escenario)))
                    }
                    $sinProcs = ([int](Invoke-SqlScalar -Connection $upgConn -Sql "SELECT COUNT(*) FROM sys.procedures WHERE name LIKE N'usp[_]ReferenciaCobro[_]%';") -eq 0)
                    $sin010Results = @(& $probarSin010 "sin procedimientos")
                    [void](Invoke-SqlScalar -Connection $upgConn -Sql @"
EXEC(N'CREATE PROCEDURE dbo.usp_ReferenciaCobro_Emitir @ReferenciaOperacion NVARCHAR(64), @IdMiembro BIGINT, @OperadorId BIGINT, @OperadorUsuario NVARCHAR(50), @ExigirSocioExistente BIT = 1, @Estado NVARCHAR(30) = NULL OUTPUT WITH EXECUTE AS OWNER AS
INSERT INTO dbo.ReferenciasCobroEmitidas (ReferenciaOperacion, IdMiembro, OperadorId, OperadorUsuario) VALUES (@ReferenciaOperacion, @IdMiembro, @OperadorId, @OperadorUsuario);');
EXEC(N'CREATE PROCEDURE dbo.usp_ReferenciaCobro_Anular @ReferenciaOperacion NVARCHAR(64), @IdMiembro BIGINT, @Motivo NVARCHAR(250), @OperadorId BIGINT, @OperadorUsuario NVARCHAR(50), @IdAnulacion BIGINT = NULL OUTPUT, @Estado NVARCHAR(30) = NULL OUTPUT WITH EXECUTE AS OWNER AS
INSERT INTO dbo.ReferenciasCobroAnuladas (ReferenciaOperacion, IdMiembro, Motivo, OperadorId, OperadorUsuario) VALUES (@ReferenciaOperacion, @IdMiembro, @Motivo, @OperadorId, @OperadorUsuario);');
GRANT EXECUTE ON dbo.usp_ReferenciaCobro_Emitir TO [rl_GymAppRuntime];
GRANT EXECUTE ON dbo.usp_ReferenciaCobro_Anular TO [rl_GymAppRuntime];
"@)
                    $sin010Results += @(& $probarSin010 "los procedimientos anteriores")
                    foreach ($r in $sin010Results) { Assert-Check $r.Nombre ([bool]$r.Exito) $r.Detalle }
                    $grantsProcSql = "SELECT COUNT(*) FROM sys.database_permissions WHERE major_id IN (OBJECT_ID(N'dbo.usp_ReferenciaCobro_Emitir'), OBJECT_ID(N'dbo.usp_ReferenciaCobro_Anular')) AND grantee_principal_id = DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime') AND permission_name = N'EXECUTE' AND state = 'G';"
                    $grantsAntes = [int](Invoke-SqlScalar -Connection $upgConn -Sql $grantsProcSql)
                    Invoke-SqlBatches -Connection $upgConn -SqlScript $lpUpg
                    $grantsTrasPrivilegios = [int](Invoke-SqlScalar -Connection $upgConn -Sql $grantsProcSql)

                    # 010 sin la 008 falla cerrado y no toca nada; con ella (dos veces) sustituye la versión anterior.
                    $mig010SinPrereq = $false
                    try { Invoke-SqlBatches -Connection $upgConn -SqlScript $mig010Text } catch { $mig010SinPrereq = $_.Exception.Message -match '008' }
                    Invoke-SqlBatches -Connection $upgConn -SqlScript $mig006Text
                    Invoke-SqlBatches -Connection $upgConn -SqlScript $mig008Text
                    Invoke-SqlBatches -Connection $upgConn -SqlScript $mig010Text
                    Invoke-SqlBatches -Connection $upgConn -SqlScript $mig010Text
                    $firmaProcsSql = @"
SELECT CONVERT(VARCHAR(64), HASHBYTES('SHA2_256', OBJECT_DEFINITION(OBJECT_ID(N'dbo.usp_ReferenciaCobro_Emitir')) + OBJECT_DEFINITION(OBJECT_ID(N'dbo.usp_ReferenciaCobro_Anular'))), 2)
    + N'|' + (SELECT STRING_AGG(CAST(OBJECT_NAME(object_id) + name AS NVARCHAR(MAX)), N',') WITHIN GROUP (ORDER BY object_id, parameter_id) FROM sys.parameters
       WHERE object_id IN (OBJECT_ID(N'dbo.usp_ReferenciaCobro_Emitir'), OBJECT_ID(N'dbo.usp_ReferenciaCobro_Anular')));
"@
                    $firma010 = [string](Invoke-SqlScalar -Connection $upgConn -Sql $firmaProcsSql)
                    Invoke-SqlBatches -Connection $upgConn -SqlScript $mig007Text
                    $firmaTras007 = [string](Invoke-SqlScalar -Connection $upgConn -Sql $firmaProcsSql)
                    Assert-Check "SQL (#69): la 010 exige la 008, sustituye los procedimientos con operador declarado y reejecutar la 007 no los reinstala" (
                        $sinProcs -and $mig010SinPrereq -and ($grantsAntes -eq 2) -and ($grantsTrasPrivilegios -eq 0) -and
                        ([int](Invoke-SqlScalar -Connection $upgConn -Sql $grantsProcSql) -eq 2) -and
                        ($firma010 -match '@TokenSesion') -and (-not ($firma010 -match '@Operador')) -and ($firmaTras007 -ceq $firma010)
                    ) "007 sin procedimientos=$sinProcs; 010 sin 008 rechazada=$mig010SinPrereq; EXECUTE versión anterior $grantsAntes -> $grantsTrasPrivilegios; firma tras 007 igual=$($firmaTras007 -ceq $firma010)"
                    Assert-Check "SQL (#69): las pruebas C# sobre la 007 sin la 010 se ejecutaron" ($sin010Results.Count -eq 2) "Casos: $($sin010Results.Count)"

                    $postUpgSchemaOk = ([int](Invoke-SqlScalar -Connection $upgConn -Sql @"
SELECT CASE WHEN OBJECT_ID(N'dbo.ReferenciasCobroAnuladas', N'U') IS NOT NULL
    AND OBJECT_ID(N'dbo.ReferenciasCobroEmitidas', N'U') IS NOT NULL
    AND OBJECT_ID(N'dbo.usp_ReferenciaCobro_Emitir', N'P') IS NOT NULL
    AND OBJECT_ID(N'dbo.usp_ReferenciaCobro_Anular', N'P') IS NOT NULL
    AND (SELECT COUNT(*) FROM dbo.Pagos) = 4
    AND (SELECT SUM(Monto) FROM dbo.Pagos) = 1580.00
    AND (SELECT COUNT(*) FROM dbo.Pagos WHERE FolioComprobante IN (N'COMP-000002', N'COMP-000003')) = 2
    AND (SELECT COUNT(*) FROM dbo.Pagos WHERE MedioPago IS NULL AND FolioComprobante IS NULL) = 1
THEN 1 ELSE 0 END;
"@) -eq 1)

                    # Re-ejecutar 005 sobre una base que ya tiene 007 no debe debilitar el DENY INSERT directo de 007
                    Invoke-SqlBatches -Connection $upgConn -SqlScript $mig005Text

                    # Verificar que rl_GymAppRuntime ya configurado recibió automáticamente DENY INSERT/UPDATE/DELETE directos
                    # y GRANT EXECUTE sobre los procedimientos validados (sin re-ejecutar Configure-SqlLeastPrivilege.sql)
                    $upgTok = ConvertTo-SqlHex (New-SesionOperadorPrueba -Connection $upgConn -OperadorId $upgOpId)
                    $upgPermSql = @"
SET NOCOUNT ON;
DECLARE @Ok INT = 0;
DECLARE @IdOp BIGINT = $upgOpId;
DECLARE @Tok VARBINARY(32) = $upgTok;
DECLARE @Estado NVARCHAR(30) = NULL;
DECLARE @IdAnul BIGINT = NULL;

BEGIN TRY
    INSERT INTO dbo.ReferenciasCobroEmitidas (ReferenciaOperacion, IdMiembro, OperadorId, OperadorUsuario)
    VALUES (N'ref-upg-direct-emit', 1, @IdOp, N'recep.upg005');
END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Ok += 1; END CATCH;
BEGIN TRY UPDATE dbo.ReferenciasCobroEmitidas SET IdMiembro = 2; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Ok += 1; END CATCH;
BEGIN TRY DELETE FROM dbo.ReferenciasCobroEmitidas; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Ok += 1; END CATCH;

BEGIN TRY
    INSERT INTO dbo.ReferenciasCobroAnuladas (ReferenciaOperacion, IdMiembro, Motivo, OperadorId, OperadorUsuario)
    VALUES (N'ref-upg-direct-anul', 1, N'Directo prohibido', @IdOp, N'recep.upg005');
END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Ok += 1; END CATCH;
BEGIN TRY UPDATE dbo.ReferenciasCobroAnuladas SET Motivo = N'alterado'; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Ok += 1; END CATCH;
BEGIN TRY DELETE FROM dbo.ReferenciasCobroAnuladas; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Ok += 1; END CATCH;

EXEC dbo.usp_ReferenciaCobro_Emitir
    @ReferenciaOperacion = N'ref-upg-rt-001',
    @IdMiembro = 1,
    @TokenSesion = @Tok,
    @ExigirSocioExistente = 1,
    @Estado = @Estado OUTPUT;
IF @Estado = N'EMITIDA' AND EXISTS (SELECT 1 FROM dbo.ReferenciasCobroEmitidas WHERE ReferenciaOperacion = N'ref-upg-rt-001' AND IdMiembro = 1) SET @Ok += 1;

BEGIN TRY
    EXEC dbo.usp_ReferenciaCobro_Anular
        @ReferenciaOperacion = N'ref-upg-rt-001',
        @IdMiembro = $upgSocioB,
        @Motivo = N'Cruzada tras upgrade',
        @TokenSesion = @Tok,
        @IdAnulacion = @IdAnul OUTPUT,
        @Estado = @Estado OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50075 SET @Ok += 1; END CATCH;

EXEC dbo.usp_ReferenciaCobro_Anular
    @ReferenciaOperacion = N'ref-upg-rt-001',
    @IdMiembro = 1,
    @Motivo = N'Upgrade 005 verificado',
    @TokenSesion = @Tok,
    @IdAnulacion = @IdAnul OUTPUT,
    @Estado = @Estado OUTPUT;
IF @Estado = N'ANULADA' AND @IdAnul IS NOT NULL AND EXISTS (SELECT 1 FROM dbo.ReferenciasCobroAnuladas WHERE ReferenciaOperacion = N'ref-upg-rt-001' AND IdMiembro = 1) SET @Ok += 1;
SELECT @Ok;
"@
                    $upgPermOk = $false
                    if (-not $isIntegratedOnly) {
                        $upgRtConn = New-Object System.Data.SqlClient.SqlConnection($upgrade005RuntimeDbBuilder.ConnectionString)
                        $upgRtConn.Open()
                        try {
                            $upgPermOk = ([int](Invoke-SqlScalar -Connection $upgRtConn -Sql $upgPermSql) -eq 9)
                        } finally {
                            $upgRtConn.Close()
                            $upgRtConn.Dispose()
                        }
                    } else {
                        $upgPermOk = ([int](Invoke-SqlScalar -Connection $upgConn -Sql "EXECUTE AS USER = N'$runtimeLogin';`n$upgPermSql`nREVERT;") -eq 9)
                    }

                    Assert-Check "SQL Menor #2 (#43 r2): actualización desde 005 anterior con comprobantes emitidos y rl_GymAppRuntime ya configurado aplica DENY INSERT directo y altas por procedimiento (conservado al re-ejecutar 005)" ($preUpgOk -and $postUpgSchemaOk -and $upgPermOk) `
                        "pre=$preUpgOk, postSchemaYComprobantes=$postUpgSchemaOk, permisosAutomaticosRlGymAppRuntime=$upgPermOk (9/9 sin re-ejecutar Configure-SqlLeastPrivilege)"

                    # #35 r1: la reparación de la 007 solo retira emisiones positivamente contradichas. Cada caso es una emisión
                    # con su anulación y un pago huérfano de la misma referencia; Eventos = resultado|socio|ref en la auditoría (y, si
                    # hay cuarto campo, el prefijo tal como lo compara Core, que distingue mayúsculas).
                    $casosReparacion = @(
                        @{ Ref = 'ref-r1-legitimo';       Socio = 9101; Conserva = $true;  Eventos = @('EXITOSO|9101|ref-r1-legitimo', 'ERROR|9101|ref-r1-legitimo') },
                        @{ Ref = 'ref-r1-error-ajeno';    Socio = 9102; Conserva = $true;  Eventos = @('EXITOSO|9102|ref-r1-error-ajeno', 'ERROR|9999|ref-r1-error-ajeno') },
                        @{ Ref = 'ref-r1-sin-auditoria';  Socio = 9103; Conserva = $true;  Eventos = @() },
                        @{ Ref = 'ref-r1-solo-error';     Socio = 9104; Conserva = $true;  Eventos = @('ERROR|9999|ref-r1-solo-error') },
                        @{ Ref = 'ref-r1-dos-exitosos';   Socio = 9105; Conserva = $true;  Eventos = @('EXITOSO|9105|ref-r1-dos-exitosos', 'EXITOSO|9999|ref-r1-dos-exitosos') },
                        @{ Ref = 'ref-r1-otra-ref';       Socio = 9106; Conserva = $true;  Eventos = @('EXITOSO|9999|otra-referencia') },
                        @{ Ref = 'ref  r1   espacios';    Socio = 9107; Conserva = $true;  Eventos = @('EXITOSO|9107|ref r1 espacios') },
                        @{ Ref = 'ref-r1-contradicha';    Socio = 9108; Conserva = $false; Eventos = @('EXITOSO|9999|ref-r1-contradicha', 'ERROR|9108|ref-r1-contradicha') },
                        @{ Ref = 'ref-r1-prefijo';        Socio = 9110; Conserva = $true;  Eventos = @('EXITOSO|9999|ref-r1-prefijo|socioid') },
                        @{ Ref = 'ref  r1   contradicha'; Socio = 9109; Conserva = $false; Eventos = @('EXITOSO|9999|ref r1 contradicha') }
                    )
                    foreach ($caso in $casosReparacion) {
                        $sqlEventos = ''
                        foreach ($evento in $caso.Eventos) {
                            $partes = $evento.Split('|')
                            $prefijo = if ($partes.Count -gt 3) { $partes[3] } else { 'SocioId' }
                            $sqlEventos += "INSERT INTO dbo.AuditoriaOperaciones (operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, detalle, resultado, trimestre) VALUES ($upgOpId, N'recep.upg005', N'recepcion', N'COBRO', N'COBRO_PLAN', N'Pago', @Pago, N'$prefijo=$($partes[1]); PlanId=1; Ref=$($partes[2]); MedioPago=Efectivo', N'$($partes[0])', N'2026-Q3');`n"
                        }
                        [void](Invoke-SqlScalar -Connection $upgConn -Sql @"
DECLARE @Pago BIGINT;
INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico, NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico, MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico)
VALUES (1, NULL, '2026-08-06', 100.00, N'$($caso.Ref)', N'Socio Baja R1', N'Plan Upgrade 005', 100.00, 1, N'Meses', N'Efectivo', $upgOpId, N'recep.upg005', N'Recepcion Upgrade 005');
SET @Pago = SCOPE_IDENTITY();
$sqlEventos
INSERT INTO dbo.ReferenciasCobroEmitidas (ReferenciaOperacion, IdMiembro, OperadorId, OperadorUsuario) VALUES (N'$($caso.Ref)', $($caso.Socio), $upgOpId, N'recep.upg005');
INSERT INTO dbo.ReferenciasCobroAnuladas (ReferenciaOperacion, IdMiembro, Motivo, OperadorId, OperadorUsuario) VALUES (N'$($caso.Ref)', $($caso.Socio), N'Caso reparacion r1', $upgOpId, N'recep.upg005');
"@)
                    }

                    # Huella de datos y restricciones: la segunda ejecución no debe cambiar ni una fila ni recrear la FK/CK.
                    $huellaSql = @"
SELECT CONVERT(VARCHAR(64), HASHBYTES('SHA2_256', CONCAT(
    (SELECT * FROM dbo.ReferenciasCobroEmitidas ORDER BY id FOR XML RAW), N'|',
    (SELECT * FROM dbo.ReferenciasCobroAnuladas ORDER BY id FOR XML RAW), N'|',
    (SELECT * FROM dbo.Pagos ORDER BY id FOR XML RAW), N'|',
    (SELECT * FROM dbo.AuditoriaOperaciones ORDER BY id FOR XML RAW), N'|',
    OBJECT_ID(N'dbo.FK_ReferenciaAnulada_Emision', N'F'), N'|', OBJECT_ID(N'dbo.CK_ReferenciasCobroAnuladas_IdMiembroAlta', N'C'))), 2);
"@
                    $huellaPrevia = [string](Invoke-SqlScalar -Connection $upgConn -Sql $huellaSql)
                    Invoke-SqlBatches -Connection $upgConn -SqlScript $mig007Text
                    $huellaPrimera = [string](Invoke-SqlScalar -Connection $upgConn -Sql $huellaSql)
                    Invoke-SqlBatches -Connection $upgConn -SqlScript $mig007Text
                    $huellaSegunda = [string](Invoke-SqlScalar -Connection $upgConn -Sql $huellaSql)

                    foreach ($caso in $casosReparacion) {
                        $vinculadas = [int](Invoke-SqlScalar -Connection $upgConn -Sql @"
SELECT COUNT(*) FROM dbo.ReferenciasCobroAnuladas AS a
INNER JOIN dbo.ReferenciasCobroEmitidas AS e ON e.ReferenciaOperacion = a.ReferenciaOperacion AND e.IdMiembro = a.IdMiembro
WHERE a.ReferenciaOperacion = N'$($caso.Ref)' AND a.IdMiembro = $($caso.Socio);
"@)
                        $esperadas = if ($caso.Conserva) { 1 } else { 0 }
                        $accion = if ($caso.Conserva) { 'conserva' } else { 'retira' }
                        Assert-Check "SQL (#35 r1): 007 $accion la emisión de '$($caso.Ref)'" ($vinculadas -eq $esperadas) `
                            "eventos=[$($caso.Eventos -join ', ')], emisión del socio $($caso.Socio) vinculada a su anulación=$vinculadas (esperado $esperadas)"
                    }
                    Assert-Check "SQL (#35 r1): la segunda ejecución de la 007 no modifica datos ni restricciones" (
                        ($huellaPrimera.Length -eq 64) -and ($huellaPrimera -ne $huellaPrevia) -and ($huellaSegunda -eq $huellaPrimera)
                    ) "SHA-256 de emitidas, anuladas, pagos, auditoría y FK/CK: 1ª=$huellaPrimera, 2ª=$huellaSegunda"

                    $fk547 = [int](Invoke-SqlScalar -Connection $upgConn -Sql @"
SET NOCOUNT ON;
DECLARE @Ok INT = 0;
BEGIN TRY INSERT INTO dbo.ReferenciasCobroAnuladas (ReferenciaOperacion, IdMiembro, Motivo, OperadorId, OperadorUsuario) VALUES (N'ref-r1-sin-emision', 9101, N'Sin emision', $upgOpId, N'recep.upg005'); END TRY
BEGIN CATCH IF ERROR_NUMBER() = 547 AND ERROR_MESSAGE() LIKE N'%FK_ReferenciaAnulada_Emision%' SET @Ok += 1; END CATCH;
INSERT INTO dbo.ReferenciasCobroEmitidas (ReferenciaOperacion, IdMiembro, OperadorId, OperadorUsuario) VALUES (N'ref-r1-de-otro', 9101, $upgOpId, N'recep.upg005');
BEGIN TRY INSERT INTO dbo.ReferenciasCobroAnuladas (ReferenciaOperacion, IdMiembro, Motivo, OperadorId, OperadorUsuario) VALUES (N'ref-r1-de-otro', 9102, N'De otro socio', $upgOpId, N'recep.upg005'); END TRY
BEGIN CATCH IF ERROR_NUMBER() = 547 AND ERROR_MESSAGE() LIKE N'%FK_ReferenciaAnulada_Emision%' SET @Ok += 1; END CATCH;
BEGIN TRY DELETE FROM dbo.ReferenciasCobroEmitidas WHERE ReferenciaOperacion = N'ref-r1-legitimo'; END TRY
BEGIN CATCH IF ERROR_NUMBER() = 547 AND ERROR_MESSAGE() LIKE N'%FK_ReferenciaAnulada_Emision%' SET @Ok += 1; END CATCH;
SELECT @Ok;
"@)
                    Assert-Check "SQL (#35 r1): tras reparar, FK_ReferenciaAnulada_Emision rechaza con 547 anulaciones sin emisión o de otro socio y borrar la emisión vinculada" ($fk547 -eq 3) `
                        "Errores 547 de la FK: $fk547/3"
                } finally {
                    $upgConn.Close()
                    $upgConn.Dispose()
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
                    # Como en el instalador: esquema inicial y después las migraciones que redefinen los procedimientos de sesión y cobro.
                    Invoke-SqlBatches -Connection $rcsiConn -SqlScript $mig008Text
                    Invoke-SqlBatches -Connection $rcsiConn -SqlScript $mig010Text
                    $rcsiToken = New-SesionOperadorPrueba -Connection $rcsiConn -OperadorId $rcsiOpId
                    $lpRcsi = $leastPrivText.Replace('$(AppSqlUser)', $runtimeLogin)
                    Invoke-SqlBatches -Connection $rcsiConn -SqlScript $lpRcsi
                } finally {
                    $rcsiConn.Close()
                    $rcsiConn.Dispose()
                }

                # 3d. Base legada -> migraciones 001 + 002 + 003 + 004 + 005 (x2) + 006 + 007 (x2) + 008 + 010 (x2) + privilegios + suite C#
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
                    Invoke-SqlBatches -Connection $adminConn -SqlScript $mig006Text
                    Invoke-SqlBatches -Connection $adminConn -SqlScript $mig007Text
                    Invoke-SqlBatches -Connection $adminConn -SqlScript $mig007Text
                    Invoke-SqlBatches -Connection $adminConn -SqlScript $mig008Text
                    Invoke-SqlBatches -Connection $adminConn -SqlScript $mig010Text
                    Invoke-SqlBatches -Connection $adminConn -SqlScript $mig010Text
                    Invoke-SqlBatches -Connection $adminConn -SqlScript $mig012Text
                    Invoke-SqlBatches -Connection $adminConn -SqlScript $mig012Text

                    $migOk = ([int](Invoke-SqlScalar -Connection $adminConn -Sql @"
SELECT CASE WHEN (SELECT COUNT(*) FROM dbo.Pagos) = 2
    AND (SELECT SUM(Monto) FROM dbo.Pagos) = 980.00
    AND (SELECT COUNT(*) FROM dbo.Pagos WHERE MedioPago IS NULL AND FolioComprobante IS NULL) = 2
    AND EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'UX_Pagos_FolioComprobante' AND object_id = OBJECT_ID(N'dbo.Pagos') AND is_unique = 1 AND has_filter = 1)
    AND EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_Pagos_Comprobante_Obligatorio' AND parent_object_id = OBJECT_ID(N'dbo.Pagos'))
    AND OBJECT_ID(N'dbo.ReferenciasCobroAnuladas', N'U') IS NOT NULL
    AND OBJECT_ID(N'dbo.ReferenciasCobroEmitidas', N'U') IS NOT NULL
    AND (SELECT COUNT(*) FROM sys.tables WHERE name IN (N'ReferenciasCobroAnuladas', N'ReferenciasCobroEmitidas')) = 2
THEN 1 ELSE 0 END;
"@) -eq 1)
                    Assert-Check "SQL: Migraciones 005 y 007 (2 ejecuciones cada una sobre 001–004) idempotentes, conservan 2 pagos legados sin folio y crean tablas de anulación/titularidad" $migOk `
                        "2 pagos legados intactos (980.00) con FolioComprobante=NULL; ReferenciasCobroAnuladas y ReferenciasCobroEmitidas activas"

                    $adminOpId = [long](Invoke-SqlScalar -Connection $adminConn -Sql "INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) OUTPUT INSERTED.id VALUES (N'admin.sql.comp', N'Admin SQL Comprobantes', N'admin', N'HASH_COMP_ADM', N'SAL_COMP_ADM');")
                    $recepOpId = [long](Invoke-SqlScalar -Connection $adminConn -Sql "INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) OUTPUT INSERTED.id VALUES (N'recep.sql.comp', N'Recepcion SQL Comprobantes', N'recepcion', N'HASH_COMP_REC', N'SAL_COMP_REC');")

                    $adminToken = New-SesionOperadorPrueba -Connection $adminConn -OperadorId $adminOpId
                    $recepToken = New-SesionOperadorPrueba -Connection $adminConn -OperadorId $recepOpId
                    $tokRecepHex = ConvertTo-SqlHex $recepToken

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

                    # Anulación y titularidad con el rol restringido (#43 r2 b):
                    # - DENY INSERT, UPDATE, DELETE directo (229) en ReferenciasCobroEmitidas y ReferenciasCobroAnuladas
                    # - Altas únicamente vía dbo.usp_ReferenciaCobro_Emitir y dbo.usp_ReferenciaCobro_Anular con validación en servidor
                    #   (socio existente, sesión vigente de un operador activo, sin pago previo, sin anulación/emisión cruzada, auditoría atómica)
                    $idOpInactivo = [long](Invoke-SqlScalar -Connection $adminConn -Sql "INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal, activo) OUTPUT INSERTED.id VALUES (N'op.inactivo.perm', N'Operador Inactivo Perm', N'recepcion', N'HASH_INAC', N'SAL_INAC', 0);")
                    [void](Invoke-SqlScalar -Connection $adminConn -Sql @"
DECLARE @IdPlanPerm BIGINT = (SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Comp');
DECLARE @IdSocioPerm BIGINT = (SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = N'Socio Nuevo Comp');
INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico, NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico, MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico)
VALUES (@IdPlanPerm, @IdSocioPerm, '2026-08-03', 500.00, N'ref-perm-pagada', N'Socio Nuevo Comp', N'Plan Mensual Comp', 500.00, 1, N'Meses', N'Efectivo', $idOpComp, N'recep.sql.comp', N'Recepcion SQL Comprobantes');
"@)

                    $tokInactivoHex = ConvertTo-SqlHex (New-SesionOperadorPrueba -Connection $adminConn -OperadorId $idOpInactivo)
                    $anulPermSql = @"
SET NOCOUNT ON;
DECLARE @Ok INT = 0;
DECLARE @IdSocio BIGINT = (SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = N'Socio Nuevo Comp');
DECLARE @IdSocioB BIGINT = (SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = N'Socio Anticipado Comp');
DECLARE @IdOp BIGINT = $idOpComp;
DECLARE @Tok VARBINARY(32) = $tokRecepHex;
DECLARE @TokInactivo VARBINARY(32) = $tokInactivoHex;
DECLARE @Estado NVARCHAR(30) = NULL;
DECLARE @IdAnul BIGINT = NULL;
DECLARE @IdAnulDup BIGINT = NULL;

-- 1..6: DENY INSERT, UPDATE, DELETE directo en ambas tablas (229)
BEGIN TRY
    INSERT INTO dbo.ReferenciasCobroEmitidas (ReferenciaOperacion, IdMiembro, OperadorId, OperadorUsuario)
    VALUES (N'ref-direct-emit-block', @IdSocio, @IdOp, N'recep.sql.comp');
END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Ok += 1; END CATCH;
BEGIN TRY UPDATE dbo.ReferenciasCobroEmitidas SET IdMiembro = @IdSocio + 1; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Ok += 1; END CATCH;
BEGIN TRY DELETE FROM dbo.ReferenciasCobroEmitidas; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Ok += 1; END CATCH;
BEGIN TRY
    INSERT INTO dbo.ReferenciasCobroAnuladas (ReferenciaOperacion, IdMiembro, Motivo, OperadorId, OperadorUsuario)
    VALUES (N'ref-direct-anul-block', @IdSocio, N'Directo prohibido', @IdOp, N'recep.sql.comp');
END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Ok += 1; END CATCH;
BEGIN TRY UPDATE dbo.ReferenciasCobroAnuladas SET Motivo = N'alterado'; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Ok += 1; END CATCH;
BEGIN TRY DELETE FROM dbo.ReferenciasCobroAnuladas; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Ok += 1; END CATCH;

-- 7..12: Validaciones de dbo.usp_ReferenciaCobro_Emitir
EXEC dbo.usp_ReferenciaCobro_Emitir
    @ReferenciaOperacion = N'ref-anul-perm-001',
    @IdMiembro = @IdSocio,
    @TokenSesion = @Tok,
    @ExigirSocioExistente = 1,
    @Estado = @Estado OUTPUT;
IF @Estado = N'EMITIDA' AND EXISTS (SELECT 1 FROM dbo.ReferenciasCobroEmitidas WITH (READCOMMITTEDLOCK) WHERE ReferenciaOperacion = N'ref-anul-perm-001' AND IdMiembro = @IdSocio) SET @Ok += 1;

EXEC dbo.usp_ReferenciaCobro_Emitir
    @ReferenciaOperacion = N'ref-anul-perm-001',
    @IdMiembro = @IdSocio,
    @TokenSesion = @Tok,
    @ExigirSocioExistente = 1,
    @Estado = @Estado OUTPUT;
IF @Estado = N'YA_EMITIDA' SET @Ok += 1;

BEGIN TRY
    EXEC dbo.usp_ReferenciaCobro_Emitir
        @ReferenciaOperacion = N'ref-anul-perm-001',
        @IdMiembro = @IdSocioB,
        @TokenSesion = @Tok,
        @ExigirSocioExistente = 1,
        @Estado = @Estado OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50075 SET @Ok += 1; END CATCH;

BEGIN TRY
    EXEC dbo.usp_ReferenciaCobro_Emitir
        @ReferenciaOperacion = N'ref-perm-pagada',
        @IdMiembro = @IdSocioB,
        @TokenSesion = @Tok,
        @ExigirSocioExistente = 1,
        @Estado = @Estado OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50075 SET @Ok += 1; END CATCH;

BEGIN TRY
    EXEC dbo.usp_ReferenciaCobro_Emitir
        @ReferenciaOperacion = N'ref-socio-inexistente',
        @IdMiembro = 99999999,
        @TokenSesion = @Tok,
        @ExigirSocioExistente = 1,
        @Estado = @Estado OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50074 SET @Ok += 1; END CATCH;

BEGIN TRY
    EXEC dbo.usp_ReferenciaCobro_Emitir
        @ReferenciaOperacion = N'ref-op-inactivo',
        @IdMiembro = @IdSocio,
        @TokenSesion = @TokInactivo,
        @ExigirSocioExistente = 1,
        @Estado = @Estado OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50097 SET @Ok += 1; END CATCH;

-- 13..19: Validaciones de dbo.usp_ReferenciaCobro_Anular
BEGIN TRY
    EXEC dbo.usp_ReferenciaCobro_Anular
        @ReferenciaOperacion = N'ref-anul-perm-001',
        @IdMiembro = @IdSocioB,
        @Motivo = N'Cruzada por procedimiento',
        @TokenSesion = @Tok,
        @IdAnulacion = @IdAnul OUTPUT,
        @Estado = @Estado OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50075 SET @Ok += 1; END CATCH;

BEGIN TRY
    EXEC dbo.usp_ReferenciaCobro_Anular
        @ReferenciaOperacion = N'ref-anul-perm-noemit',
        @IdMiembro = @IdSocioB,
        @Motivo = N'Referencia no emitida',
        @TokenSesion = @Tok,
        @IdAnulacion = @IdAnul OUTPUT,
        @Estado = @Estado OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50077 SET @Ok += 1; END CATCH;

BEGIN TRY
    EXEC dbo.usp_ReferenciaCobro_Anular
        @ReferenciaOperacion = N'ref-perm-pagada',
        @IdMiembro = @IdSocioB,
        @Motivo = N'Anular pago de otro socio',
        @TokenSesion = @Tok,
        @IdAnulacion = @IdAnul OUTPUT,
        @Estado = @Estado OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50075 SET @Ok += 1; END CATCH;

EXEC dbo.usp_ReferenciaCobro_Anular
    @ReferenciaOperacion = N'ref-perm-pagada',
    @IdMiembro = @IdSocio,
    @Motivo = N'Anular pago ya registrado',
    @TokenSesion = @Tok,
    @IdAnulacion = @IdAnul OUTPUT,
    @Estado = @Estado OUTPUT;
IF @Estado = N'YA_REGISTRADO' AND @IdAnul IS NULL AND NOT EXISTS (SELECT 1 FROM dbo.ReferenciasCobroAnuladas WHERE ReferenciaOperacion = N'ref-perm-pagada') SET @Ok += 1;

BEGIN TRY
    EXEC dbo.usp_ReferenciaCobro_Anular
        @ReferenciaOperacion = N'ref-anul-perm-001',
        @IdMiembro = @IdSocio,
        @Motivo = N'Operador inactivo',
        @TokenSesion = @TokInactivo,
        @IdAnulacion = @IdAnul OUTPUT,
        @Estado = @Estado OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50097 SET @Ok += 1; END CATCH;

EXEC dbo.usp_ReferenciaCobro_Anular
    @ReferenciaOperacion = N'ref-anul-perm-001',
    @IdMiembro = @IdSocio,
    @Motivo = N'Prueba de permisos',
    @TokenSesion = @Tok,
    @IdAnulacion = @IdAnul OUTPUT,
    @Estado = @Estado OUTPUT;
IF @Estado = N'ANULADA' AND @IdAnul IS NOT NULL
    AND EXISTS (SELECT 1 FROM dbo.ReferenciasCobroAnuladas WHERE id = @IdAnul AND ReferenciaOperacion = N'ref-anul-perm-001' AND IdMiembro = @IdSocio)
    AND EXISTS (SELECT 1 FROM dbo.AuditoriaOperaciones WHERE operacion = N'COBRO_ANULAR_REFERENCIA' AND entidadId = @IdAnul AND operadorId = @IdOp AND detalle LIKE N'%ref-anul-perm-001%')
    SET @Ok += 1;

EXEC dbo.usp_ReferenciaCobro_Anular
    @ReferenciaOperacion = N'ref-anul-perm-001',
    @IdMiembro = @IdSocio,
    @Motivo = N'Prueba de permisos',
    @TokenSesion = @Tok,
    @IdAnulacion = @IdAnulDup OUTPUT,
    @Estado = @Estado OUTPUT;
IF @Estado = N'YA_ANULADA' AND @IdAnulDup = @IdAnul SET @Ok += 1;

SELECT @Ok;
"@
                    $anulPermOk = $false
                    if (-not $isIntegratedOnly) {
                        $rtConn2 = New-Object System.Data.SqlClient.SqlConnection($runtimeDbBuilder.ConnectionString)
                        $rtConn2.Open()
                        try {
                            $anulPermOk = ([int](Invoke-SqlScalar -Connection $rtConn2 -Sql $anulPermSql) -eq 19)
                        } finally {
                            $rtConn2.Close()
                            $rtConn2.Dispose()
                        }
                    } else {
                        $anulPermOk = ([int](Invoke-SqlScalar -Connection $adminConn -Sql "EXECUTE AS USER = N'$runtimeLogin';`n$anulPermSql`nREVERT;") -eq 19)
                    }

                    # #69 punto 1: el login restringido que conoce el id y el usuario de una cuenta activa, pero no tiene una sesión vigente,
                    # no puede emitir ni anular a su nombre (antes bastaban @OperadorId y @OperadorUsuario).
                    $idOpClavePend = [long](Invoke-SqlScalar -Connection $adminConn -Sql "INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal, requiereCambioClave) OUTPUT INSERTED.id VALUES (N'op.clavepend.perm', N'Operador Clave Pendiente', N'recepcion', N'HASH_CP', N'SAL_CP', 1);")
                    [void](Invoke-SqlScalar -Connection $adminConn -Sql "INSERT INTO dbo.ReferenciasCobroEmitidas (ReferenciaOperacion, IdMiembro, OperadorId, OperadorUsuario) SELECT TOP 1 N'ref-sesion-emitida', id, $idOpComp, N'recep.sql.comp' FROM dbo.Miembros WHERE nombre = N'Socio Nuevo Comp';")
                    $aleatorio = New-Object byte[] 32
                    $rngSesion = [System.Security.Cryptography.RandomNumberGenerator]::Create()
                    try { $rngSesion.GetBytes($aleatorio) } finally { $rngSesion.Dispose() }
                    $casosSesion = @(
                        @{ Nombre = 'sin token';          Token = 'NULL'; Error = 50097 },
                        @{ Nombre = 'token corto';        Token = '0x01'; Error = 50097 },
                        @{ Nombre = 'token inventado';    Token = (ConvertTo-SqlHex $aleatorio); Error = 50097 },
                        @{ Nombre = 'sesión cerrada';     Token = (ConvertTo-SqlHex (New-SesionOperadorPrueba -Connection $adminConn -OperadorId $idOpComp -Estado Cerrada)); Error = 50097 },
                        @{ Nombre = 'sesión caducada';    Token = (ConvertTo-SqlHex (New-SesionOperadorPrueba -Connection $adminConn -OperadorId $idOpComp -Estado Caducada)); Error = 50097 },
                        @{ Nombre = 'cuenta inactiva';    Token = $tokInactivoHex; Error = 50097 },
                        @{ Nombre = 'cambio de clave pendiente'; Token = (ConvertTo-SqlHex (New-SesionOperadorPrueba -Connection $adminConn -OperadorId $idOpClavePend)); Error = 50078 }
                    )
                    $sinSesionSql = "SET NOCOUNT ON;`nDECLARE @Err NVARCHAR(MAX) = N'';`nDECLARE @S BIGINT = (SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = N'Socio Nuevo Comp');`n"
                    $erroresEsperados = ""
                    foreach ($caso in $casosSesion) {
                        $sinSesionSql += @"
BEGIN TRY EXEC dbo.usp_ReferenciaCobro_Emitir @TokenSesion = $($caso.Token), @ReferenciaOperacion = N'ref-sin-sesion', @IdMiembro = @S; SET @Err += N'0,'; END TRY
BEGIN CATCH SET @Err += CAST(ERROR_NUMBER() AS NVARCHAR(10)) + N','; END CATCH;
BEGIN TRY EXEC dbo.usp_ReferenciaCobro_Anular @TokenSesion = $($caso.Token), @ReferenciaOperacion = N'ref-sesion-emitida', @IdMiembro = @S, @Motivo = N'Suplantacion'; SET @Err += N'0,'; END TRY
BEGIN CATCH SET @Err += CAST(ERROR_NUMBER() AS NVARCHAR(10)) + N','; END CATCH;

"@
                        $erroresEsperados += "$($caso.Error),$($caso.Error),"
                    }
                    # La llamada de la versión anterior (operador declarado) ya no existe: 201 (falta @TokenSesion) u 8145 (parámetro desconocido).
                    $sinSesionSql += @"
BEGIN TRY EXEC dbo.usp_ReferenciaCobro_Emitir @ReferenciaOperacion = N'ref-sin-sesion', @IdMiembro = @S, @OperadorId = $idOpComp, @OperadorUsuario = N'recep.sql.comp'; SET @Err += N'0,'; END TRY
BEGIN CATCH SET @Err += CASE WHEN ERROR_NUMBER() IN (201, 8145) THEN N'FIRMA,' ELSE CAST(ERROR_NUMBER() AS NVARCHAR(10)) + N',' END; END CATCH;
BEGIN TRY EXEC dbo.usp_ReferenciaCobro_Anular @ReferenciaOperacion = N'ref-sesion-emitida', @IdMiembro = @S, @Motivo = N'Suplantacion', @OperadorId = $idOpComp, @OperadorUsuario = N'recep.sql.comp'; SET @Err += N'0,'; END TRY
BEGIN CATCH SET @Err += CASE WHEN ERROR_NUMBER() IN (201, 8145) THEN N'FIRMA,' ELSE CAST(ERROR_NUMBER() AS NVARCHAR(10)) + N',' END; END CATCH;
SELECT @Err;
"@
                    $erroresEsperados += "FIRMA,FIRMA,"
                    if (-not $isIntegratedOnly) {
                        $rtSesion = New-Object System.Data.SqlClient.SqlConnection($runtimeDbBuilder.ConnectionString)
                        $rtSesion.Open()
                        try { $erroresSinSesion = [string](Invoke-SqlScalar -Connection $rtSesion -Sql $sinSesionSql) } finally { $rtSesion.Close(); $rtSesion.Dispose() }
                    } else {
                        $erroresSinSesion = [string](Invoke-SqlScalar -Connection $adminConn -Sql "EXECUTE AS USER = N'$runtimeLogin';`n$sinSesionSql`nREVERT;")
                    }
                    $filasSinSesion = [int](Invoke-SqlScalar -Connection $adminConn -Sql @"
SELECT (SELECT COUNT(*) FROM dbo.ReferenciasCobroEmitidas WHERE ReferenciaOperacion = N'ref-sin-sesion')
     + (SELECT COUNT(*) FROM dbo.ReferenciasCobroAnuladas WHERE ReferenciaOperacion = N'ref-sesion-emitida')
     + (SELECT COUNT(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'COBRO_ANULAR_REFERENCIA' AND detalle LIKE N'%ref-sesion-emitida%');
"@)
                    Assert-Check "SQL (#69 punto 1): el login restringido sin sesión vigente no emite ni anula a nombre de una cuenta activa" (($erroresSinSesion -ceq $erroresEsperados) -and ($filasSinSesion -eq 0)) `
                        "casos: $(@($casosSesion | ForEach-Object { $_.Nombre }) -join ', ') y firma anterior; errores=$erroresSinSesion (esperados $erroresEsperados); filas escritas=$filasSinSesion"

                    # Defensa en profundidad: incluso con conexión dbo, FK_ReferenciaAnulada_Emision y CK_ReferenciasCobroAnuladas_IdMiembroAlta
                    # rechazan (547) un INSERT directo cruzado, no emitido o sin socio.
                    $defensa547Ok = ([int](Invoke-SqlScalar -Connection $adminConn -Sql @"
SET NOCOUNT ON;
DECLARE @Ok INT = 0;
DECLARE @IdSocio BIGINT = (SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = N'Socio Nuevo Comp');
DECLARE @IdSocioB BIGINT = (SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = N'Socio Anticipado Comp');
INSERT INTO dbo.ReferenciasCobroEmitidas (ReferenciaOperacion, IdMiembro, OperadorId, OperadorUsuario)
VALUES (N'ref-anul-perm-002', @IdSocio, $idOpComp, N'recep.sql.comp');
BEGIN TRY
    INSERT INTO dbo.ReferenciasCobroAnuladas (ReferenciaOperacion, IdMiembro, Motivo, OperadorId, OperadorUsuario)
    VALUES (N'ref-anul-perm-002', @IdSocioB, N'Cruzada directa dbo', $idOpComp, N'recep.sql.comp');
END TRY BEGIN CATCH IF ERROR_NUMBER() = 547 AND ERROR_MESSAGE() LIKE N'%FK_ReferenciaAnulada_Emision%' SET @Ok += 1; END CATCH;
BEGIN TRY
    INSERT INTO dbo.ReferenciasCobroAnuladas (ReferenciaOperacion, IdMiembro, Motivo, OperadorId, OperadorUsuario)
    VALUES (N'ref-anul-perm-noemit', @IdSocioB, N'No emitida directa dbo', $idOpComp, N'recep.sql.comp');
END TRY BEGIN CATCH IF ERROR_NUMBER() = 547 AND ERROR_MESSAGE() LIKE N'%FK_ReferenciaAnulada_Emision%' SET @Ok += 1; END CATCH;
BEGIN TRY
    INSERT INTO dbo.ReferenciasCobroAnuladas (ReferenciaOperacion, IdMiembro, Motivo, OperadorId, OperadorUsuario)
    VALUES (N'ref-anul-perm-002', NULL, N'Sin socio directa dbo', $idOpComp, N'recep.sql.comp');
END TRY BEGIN CATCH IF ERROR_NUMBER() = 547 AND ERROR_MESSAGE() LIKE N'%CK_ReferenciasCobroAnuladas_IdMiembroAlta%' SET @Ok += 1; END CATCH;
SELECT @Ok;
"@) -eq 3)

                    $anulPersistida = ([long](Invoke-SqlScalar -Connection $adminConn -Sql "SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas WHERE ReferenciaOperacion = N'ref-anul-perm-001' AND Motivo = N'Prueba de permisos';") -eq 1)
                    $emitPersistida = ([long](Invoke-SqlScalar -Connection $adminConn -Sql "SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroEmitidas WHERE ReferenciaOperacion = N'ref-anul-perm-001';") -eq 1)
                    [void](Invoke-SqlScalar -Connection $adminConn -Sql @"
DELETE FROM dbo.AuditoriaOperaciones WHERE operacion = N'COBRO_ANULAR_REFERENCIA' AND detalle LIKE N'%ref-anul-perm-001%';
DELETE FROM dbo.ReferenciasCobroAnuladas WHERE ReferenciaOperacion IN (N'ref-anul-perm-001', N'ref-anul-perm-002', N'ref-anul-perm-noemit', N'ref-perm-pagada');
DELETE FROM dbo.ReferenciasCobroEmitidas WHERE ReferenciaOperacion IN (N'ref-anul-perm-001', N'ref-anul-perm-002', N'ref-perm-pagada', N'ref-socio-inexistente', N'ref-op-inactivo');
DELETE FROM dbo.Pagos WHERE ReferenciaOperacion = N'ref-perm-pagada';
DELETE FROM dbo.ReferenciasCobroEmitidas WHERE ReferenciaOperacion = N'ref-sesion-emitida';
DELETE FROM dbo.SesionesOperador WHERE OperadorId IN ($idOpInactivo, $idOpClavePend);
DELETE FROM dbo.Operadores WHERE id IN ($idOpInactivo, $idOpClavePend);
"@)

                    $modoAuth = if ($isIntegratedOnly) { "EXECUTE AS USER [$runtimeLogin] (LocalDB/Windows Auth)" } else { "login SQL dedicado [$runtimeLogin]" }
                    Assert-Check "SQL: rl_GymAppRuntime aplica DENY UPDATE/DELETE (229), exige MedioPago+OperadorId en nuevos pagos (547) y emite folio" $permCheckOk `
                        "Verificado con ${modoAuth}: 7/7 guardrails de permisos y CK_Pagos_Comprobante_Obligatorio cumplidos"
                    Assert-Check "SQL (#43 r2 b): rl_GymAppRuntime tiene DENY INSERT/UPDATE/DELETE directo (229) en ReferenciasCobroEmitidas y ReferenciasCobroAnuladas, opera solo por procedimientos validados y las restricciones 547 siguen activas" ($anulPermOk -and $defensa547Ok -and $anulPersistida -and $emitPersistida) `
                        "Verificado con ${modoAuth}: emitida=$emitPersistida, anulada=$anulPersistida, procedimientos+DENY(19/19)=$anulPermOk, defensa547(3/3)=$defensa547Ok"

                    # #35: validar en servidor (usp_ReferenciaCobro_Emitir y usp_ReferenciaCobro_Anular) que un pago huérfano
                    # (IdMiembro NULL) exige un único COBRO_PLAN EXITOSO del socio Y de la misma referencia, y falla cerrado
                    # (50075) si la referencia del detalle no coincide o si existe un evento ERROR contradictorio.
                    $idPagoHuerfanoRefMal = [long](Invoke-SqlScalar -Connection $adminConn -Sql @"
DECLARE @IdPlanH BIGINT = (SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Comp');
DECLARE @IdPagoH BIGINT;
INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico, NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico, MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico)
VALUES (@IdPlanH, NULL, '2026-08-04', 500.00, N'ref-perm-huerfano-refmal', N'Socio Baja Proc 1', N'Plan Mensual Comp', 500.00, 1, N'Meses', N'Efectivo', $idOpComp, N'recep.sql.comp', N'Recepcion SQL Comprobantes');
SET @IdPagoH = CAST(SCOPE_IDENTITY() AS BIGINT);
INSERT INTO dbo.AuditoriaOperaciones (operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, detalle, resultado, trimestre)
VALUES ($idOpComp, N'recep.sql.comp', N'recepcion', N'COBRO', N'COBRO_PLAN', N'Pago', @IdPagoH, N'SocioId=888801; PlanId=1; Plan=Mensual; Monto=500.00 MXN; Fecha=2026-08-04; Ref=otra-ref-distinta', N'EXITOSO', N'2026-Q3');
SELECT @IdPagoH;
"@)
                    $idPagoHuerfanoOk = [long](Invoke-SqlScalar -Connection $adminConn -Sql @"
DECLARE @IdPlanH BIGINT = (SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Comp');
DECLARE @IdPagoH BIGINT;
INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico, NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico, MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico)
VALUES (@IdPlanH, NULL, '2026-08-04', 500.00, N'ref-perm-huerfano-ok', N'Socio Baja Proc 2', N'Plan Mensual Comp', 500.00, 1, N'Meses', N'Efectivo', $idOpComp, N'recep.sql.comp', N'Recepcion SQL Comprobantes');
SET @IdPagoH = CAST(SCOPE_IDENTITY() AS BIGINT);
INSERT INTO dbo.AuditoriaOperaciones (operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, detalle, resultado, trimestre)
VALUES ($idOpComp, N'recep.sql.comp', N'recepcion', N'COBRO', N'COBRO_PLAN', N'Pago', @IdPagoH, N'SocioId=888802; PlanId=1; Plan=Mensual; Monto=500.00 MXN; Fecha=2026-08-04; Ref=ref-perm-huerfano-ok; MedioPago=Efectivo', N'EXITOSO', N'2026-Q3');
SELECT @IdPagoH;
"@)
                    # Pagos huérfanos con espacios repetidos (la auditoría guarda uno) y con la referencia en otra capitalización.
                    [void](Invoke-SqlScalar -Connection $adminConn -Sql @"
DECLARE @IdPlanH BIGINT = (SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Comp');
INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico, NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico, MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico)
VALUES (@IdPlanH, NULL, '2026-08-04', 500.00, N'ref  perm   espacios', N'Socio Baja Proc 3', N'Plan Mensual Comp', 500.00, 1, N'Meses', N'Efectivo', $idOpComp, N'recep.sql.comp', N'Recepcion SQL Comprobantes'),
       (@IdPlanH, NULL, '2026-08-04', 500.00, N'ref-perm-caso', N'Socio Baja Proc 4', N'Plan Mensual Comp', 500.00, 1, N'Meses', N'Efectivo', $idOpComp, N'recep.sql.comp', N'Recepcion SQL Comprobantes'),
       (@IdPlanH, NULL, '2026-08-04', 500.00, N'ref-perm-prefijo', N'Socio Baja Proc 5', N'Plan Mensual Comp', 500.00, 1, N'Meses', N'Efectivo', $idOpComp, N'recep.sql.comp', N'Recepcion SQL Comprobantes');
INSERT INTO dbo.AuditoriaOperaciones (operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, detalle, resultado, trimestre)
SELECT $idOpComp, N'recep.sql.comp', N'recepcion', N'COBRO', N'COBRO_PLAN', N'Pago', id,
    CASE ReferenciaOperacion WHEN N'ref-perm-caso' THEN N'SocioId=888804; Ref=REF-PERM-CASO; MedioPago=Efectivo'
        WHEN N'ref-perm-prefijo' THEN N'socioid=888805; Ref=ref-perm-prefijo; MedioPago=Efectivo' ELSE N'SocioId=888803; Ref=ref perm espacios; MedioPago=Efectivo' END,
    N'EXITOSO', N'2026-Q3'
FROM dbo.Pagos WHERE ReferenciaOperacion IN (N'ref  perm   espacios', N'ref-perm-caso', N'ref-perm-prefijo');
"@)
                    $proc35Sql = @"
SET NOCOUNT ON;
DECLARE @Ok INT = 0;
DECLARE @Estado NVARCHAR(30) = NULL;
DECLARE @IdAnul BIGINT = NULL;

-- 1..2: Unico EXITOSO con Ref distinta en detalle -> 50075 en Emitir y Anular
BEGIN TRY
    EXEC dbo.usp_ReferenciaCobro_Emitir
        @ReferenciaOperacion = N'ref-perm-huerfano-refmal',
        @IdMiembro = 888801,
        @TokenSesion = $tokRecepHex,
        @ExigirSocioExistente = 0,
        @Estado = @Estado OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50075 SET @Ok += 1; END CATCH;

BEGIN TRY
    EXEC dbo.usp_ReferenciaCobro_Anular
        @ReferenciaOperacion = N'ref-perm-huerfano-refmal',
        @IdMiembro = 888801,
        @Motivo = N'Ref distinta en auditoria',
        @TokenSesion = $tokRecepHex,
        @IdAnulacion = @IdAnul OUTPUT,
        @Estado = @Estado OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50075 SET @Ok += 1; END CATCH;

-- 3..4: Unico EXITOSO con mismo socio y misma Ref -> YA_PAGADA / YA_REGISTRADO
EXEC dbo.usp_ReferenciaCobro_Emitir
    @ReferenciaOperacion = N'ref-perm-huerfano-ok',
    @IdMiembro = 888802,
    @TokenSesion = $tokRecepHex,
    @ExigirSocioExistente = 0,
    @Estado = @Estado OUTPUT;
IF @Estado = N'YA_PAGADA' SET @Ok += 1;

EXEC dbo.usp_ReferenciaCobro_Anular
    @ReferenciaOperacion = N'ref-perm-huerfano-ok',
    @IdMiembro = 888802,
    @Motivo = N'Pago huerfano valido',
    @TokenSesion = $tokRecepHex,
    @IdAnulacion = @IdAnul OUTPUT,
    @Estado = @Estado OUTPUT;
IF @Estado = N'YA_REGISTRADO' AND @IdAnul IS NULL SET @Ok += 1;

-- 5..6: Referencia con espacios repetidos: mismo resultado que Core
BEGIN TRY
    EXEC dbo.usp_ReferenciaCobro_Emitir @ReferenciaOperacion = N'ref  perm   espacios', @IdMiembro = 888803,
        @TokenSesion = $tokRecepHex, @ExigirSocioExistente = 0, @Estado = @Estado OUTPUT;
    IF @Estado = N'YA_PAGADA' SET @Ok += 1;
    EXEC dbo.usp_ReferenciaCobro_Anular @ReferenciaOperacion = N'ref  perm   espacios', @IdMiembro = 888803, @Motivo = N'Espacios repetidos',
        @TokenSesion = $tokRecepHex, @IdAnulacion = @IdAnul OUTPUT, @Estado = @Estado OUTPUT;
    IF @Estado = N'YA_REGISTRADO' AND @IdAnul IS NULL SET @Ok += 1;
END TRY BEGIN CATCH SET @Ok -= 100; END CATCH;

-- 7..8: La auditoría nombra la referencia con otra capitalización: Core compara ordinal, SQL también -> 50075
BEGIN TRY
    EXEC dbo.usp_ReferenciaCobro_Emitir @ReferenciaOperacion = N'ref-perm-caso', @IdMiembro = 888804,
        @TokenSesion = $tokRecepHex, @ExigirSocioExistente = 0, @Estado = @Estado OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50075 SET @Ok += 1; END CATCH;
BEGIN TRY
    EXEC dbo.usp_ReferenciaCobro_Anular @ReferenciaOperacion = N'ref-perm-caso', @IdMiembro = 888804, @Motivo = N'Otra capitalizacion',
        @TokenSesion = $tokRecepHex, @IdAnulacion = @IdAnul OUTPUT, @Estado = @Estado OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50075 SET @Ok += 1; END CATCH;

-- 9..10 (#69): el prefijo del socio también distingue mayúsculas, como Core -> 50075
BEGIN TRY
    EXEC dbo.usp_ReferenciaCobro_Emitir @ReferenciaOperacion = N'ref-perm-prefijo', @IdMiembro = 888805,
        @TokenSesion = $tokRecepHex, @ExigirSocioExistente = 0, @Estado = @Estado OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50075 SET @Ok += 1; END CATCH;
BEGIN TRY
    EXEC dbo.usp_ReferenciaCobro_Anular @ReferenciaOperacion = N'ref-perm-prefijo', @IdMiembro = 888805, @Motivo = N'Prefijo en minusculas',
        @TokenSesion = $tokRecepHex, @IdAnulacion = @IdAnul OUTPUT, @Estado = @Estado OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50075 SET @Ok += 1; END CATCH;

SELECT @Ok;
"@
                    $proc35Part1Ok = $false
                    if (-not $isIntegratedOnly) {
                        $rtConn3 = New-Object System.Data.SqlClient.SqlConnection($runtimeDbBuilder.ConnectionString)
                        $rtConn3.Open()
                        try { $proc35Part1Ok = ([int](Invoke-SqlScalar -Connection $rtConn3 -Sql $proc35Sql) -eq 10) } finally { $rtConn3.Close(); $rtConn3.Dispose() }
                    } else {
                        $proc35Part1Ok = ([int](Invoke-SqlScalar -Connection $adminConn -Sql "EXECUTE AS USER = N'$runtimeLogin';`n$proc35Sql`nREVERT;") -eq 10)
                    }

                    # Agregar un evento ERROR contradictorio sobre ref-perm-huerfano-ok -> ambos procedimientos fallan cerrado (50075)
                    [void](Invoke-SqlScalar -Connection $adminConn -Sql @"
INSERT INTO dbo.AuditoriaOperaciones (operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, detalle, resultado, trimestre)
VALUES ($idOpComp, N'recep.sql.comp', N'recepcion', N'COBRO', N'COBRO_PLAN', N'Pago', $idPagoHuerfanoOk, N'SocioId=888802; PlanId=1; Ref=ref-perm-huerfano-ok', N'ERROR', N'2026-Q3');
"@)
                    $proc35ErrSql = @"
SET NOCOUNT ON;
DECLARE @Ok INT = 0;
DECLARE @Estado NVARCHAR(30) = NULL;
DECLARE @IdAnul BIGINT = NULL;

BEGIN TRY
    EXEC dbo.usp_ReferenciaCobro_Emitir
        @ReferenciaOperacion = N'ref-perm-huerfano-ok',
        @IdMiembro = 888802,
        @TokenSesion = $tokRecepHex,
        @ExigirSocioExistente = 0,
        @Estado = @Estado OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50075 SET @Ok += 1; END CATCH;

BEGIN TRY
    EXEC dbo.usp_ReferenciaCobro_Anular
        @ReferenciaOperacion = N'ref-perm-huerfano-ok',
        @IdMiembro = 888802,
        @Motivo = N'Auditoria contradictoria ERROR',
        @TokenSesion = $tokRecepHex,
        @IdAnulacion = @IdAnul OUTPUT,
        @Estado = @Estado OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50075 SET @Ok += 1; END CATCH;

SELECT @Ok;
"@
                    $proc35Part2Ok = $false
                    if (-not $isIntegratedOnly) {
                        $rtConn4 = New-Object System.Data.SqlClient.SqlConnection($runtimeDbBuilder.ConnectionString)
                        $rtConn4.Open()
                        try { $proc35Part2Ok = ([int](Invoke-SqlScalar -Connection $rtConn4 -Sql $proc35ErrSql) -eq 2) } finally { $rtConn4.Close(); $rtConn4.Dispose() }
                    } else {
                        $proc35Part2Ok = ([int](Invoke-SqlScalar -Connection $adminConn -Sql "EXECUTE AS USER = N'$runtimeLogin';`n$proc35ErrSql`nREVERT;") -eq 2)
                    }

                    [void](Invoke-SqlScalar -Connection $adminConn -Sql @"
DELETE FROM dbo.AuditoriaOperaciones WHERE operacion = N'COBRO_PLAN' AND entidad = N'Pago' AND entidadId IN
    (SELECT id FROM dbo.Pagos WHERE id IN ($idPagoHuerfanoRefMal, $idPagoHuerfanoOk) OR ReferenciaOperacion IN (N'ref  perm   espacios', N'ref-perm-caso', N'ref-perm-prefijo'));
DELETE FROM dbo.Pagos WHERE id IN ($idPagoHuerfanoRefMal, $idPagoHuerfanoOk) OR ReferenciaOperacion IN (N'ref  perm   espacios', N'ref-perm-caso', N'ref-perm-prefijo');
"@)
                    Assert-Check "SQL (#35): usp_ReferenciaCobro_Emitir y usp_ReferenciaCobro_Anular exigen único COBRO_PLAN EXITOSO con mismo socio y misma Ref en pagos huérfanos y fallan cerrado ante ERROR (50075)" ($proc35Part1Ok -and $proc35Part2Ok) `
                        "Verificado con ${modoAuth}: ref-distinta+ok+espacios+capitalización(10/10)=$proc35Part1Ok, contradiccion-ERROR(2/2)=$proc35Part2Ok"
                } finally {
                    $adminConn.Close()
                    $adminConn.Dispose()
                }

                $effectiveRuntimeCs = if ($isIntegratedOnly) { $adminDbBuilder.ConnectionString } else { $runtimeDbBuilder.ConnectionString }
                $effectiveRcsiRuntimeCs = if ($isIntegratedOnly) { $rcsiDbBuilder.ConnectionString } else { $rcsiRuntimeDbBuilder.ConnectionString }
                $minSqlCases = 48

                # #60: la aplicación nueva sobre la base sin la 014; después se aplica dos veces y los pagos anteriores quedan con un periodo.
                if ($null -ne $compiledAssembly) {
                    $sin014Results = @($compiledAssembly.GetType("Gym_System.Tests.ComprobantesSuiteRunner").GetMethod("EjecutarPruebasPeriodosSin014").Invoke($null, @(
                        $adminDbBuilder.ConnectionString,
                        $effectiveRuntimeCs,
                        [long]$recepOpId,
                        [byte[]]$recepToken)))
                    foreach ($r in $sin014Results) { Assert-Check $r.Nombre ([bool]$r.Exito) $r.Detalle }
                    Assert-Check "SQL (#60): la prueba C# sobre la base sin la 014 se ejecutó" ($sin014Results.Count -eq 1) "Casos: $($sin014Results.Count)"
                }
                $conn014 = New-Object System.Data.SqlClient.SqlConnection($adminDbBuilder.ConnectionString)
                $conn014.Open()
                try {
                    $resumen014 = "SELECT CONCAT(COUNT(*), N'|', SUM(Monto), N'|', CHECKSUM_AGG(CHECKSUM(id, IdMiembro, Fecha, Monto, ReferenciaOperacion, FolioComprobante, VigenciaFinHistorico))) FROM dbo.Pagos;"
                    $antes014 = [string](Invoke-SqlScalar -Connection $conn014 -Sql $resumen014)
                    Invoke-SqlBatches -Connection $conn014 -SqlScript $mig014Text
                    Invoke-SqlBatches -Connection $conn014 -SqlScript $mig014Text
                    $despues014 = [string](Invoke-SqlScalar -Connection $conn014 -Sql $resumen014)
                    $distintos014 = [int](Invoke-SqlScalar -Connection $conn014 -Sql "SELECT COUNT(*) FROM dbo.Pagos WHERE Periodos <> 1;")
                    Assert-Check "SQL (#60): la migración 014 (dos veces) deja los pagos existentes intactos y con un periodo" (
                        ($antes014 -eq $despues014) -and ($distintos014 -eq 0) -and ($antes014 -notlike '0|*')
                    ) "pagos|importe|resumen: $antes014 -> $despues014; con otro número de periodos: $distintos014"
                    # La suite en vivo corre con la 018 (sin la 011: el arnés da de alta socios con OUTPUT); la de cobro idempotente, sin ella.
                    foreach ($mig in @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot "database\migrations") -Filter "*.sql" -File | Where-Object { $_.Name -match '^(013|01[5-9]|0[2-9]\d)_' } | Sort-Object Name)) {
                        Invoke-SqlBatches -Connection $conn014 -SqlScript (Get-Content -LiteralPath $mig.FullName -Raw -Encoding UTF8)
                    }
                    $previas018 = [string](Invoke-SqlScalar -Connection $conn014 -Sql "SELECT CONCAT(COUNT(*), N'|', COUNT(RegistradoUtc) + COUNT(DiaRegistro) + COUNT(VigenciaFinPrevia) + SUM(CAST(VigenciaPreviaGuardada AS INT))) FROM dbo.Pagos;")
                    Assert-Check "SQL (#16): la migración 018 conserva los pagos existentes y no completa ninguno" (($previas018 -match '^[1-9]\d*\|0$') -and ($despues014 -eq [string](Invoke-SqlScalar -Connection $conn014 -Sql $resumen014))) "pagos|completados: $previas018"
                } finally { $conn014.Dispose() }
                if ($null -ne $compiledAssembly) {
                    $runnerType = $compiledAssembly.GetType("Gym_System.Tests.ComprobantesSuiteRunner")
                    $sqlResults = @($runnerType.GetMethod("EjecutarPruebasSqlEnVivo").Invoke($null, @(
                        $adminDbBuilder.ConnectionString,
                        $effectiveRuntimeCs,
                        $rcsiDbBuilder.ConnectionString,
                        $effectiveRcsiRuntimeCs,
                        [long]$adminOpId,
                        [long]$recepOpId,
                        [long]$rcsiOpId,
                        [byte[]]$adminToken,
                        [byte[]]$recepToken,
                        [byte[]]$rcsiToken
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
$minTotalChecks = if ($RequireSql) { 199 } else { 53 }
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
