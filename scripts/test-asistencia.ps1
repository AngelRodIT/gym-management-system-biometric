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
    $mig005Path = Join-Path $RepoRoot "database\migrations\005_comprobantes.sql"
    $mig006Path = Join-Path $RepoRoot "database\migrations\006_asistencia_endurecida.sql"
    $mig007Path = Join-Path $RepoRoot "database\migrations\007_anulacion_titularidad.sql"
    $mig008Path = Join-Path $RepoRoot "database\migrations\008_sesiones_autorizacion_transaccional.sql"
    $mig009Path = Join-Path $RepoRoot "database\migrations\009_auditoria_rechazo_huella.sql"
    $mig010Path = Join-Path $RepoRoot "database\migrations\010_referencias_cobro_con_sesion.sql"
    $fingerprintMgrPath = Join-Path $RepoRoot "BiometricApp\BiometricApp\BiometricApp\FingerprintManager.cs"
    $leastPrivPath = Join-Path $RepoRoot "scripts\Configure-SqlLeastPrivilege.sql"
    $asistenciaPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Asistencia.cs"
    $coreCsprojPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Gym_System.Core.csproj"
    $permisoPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Seguridad\PermisoOperacion.cs"
    $autorizacionPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Seguridad\Autorizacion.cs"
    $accesoXamlPath = Join-Path $RepoRoot "Sistema_Gimnasio\SistemaAcceso.xaml"
    $accesoCsPath = Join-Path $RepoRoot "Sistema_Gimnasio\SistemaAcceso.xaml.cs"
    $despachadorAccesoPath = Join-Path $RepoRoot "Sistema_Gimnasio\Seguridad\DespachadorLecturasAcceso.cs"
    $appCsPath = Join-Path $RepoRoot "Sistema_Gimnasio\App.xaml.cs"
    $operationsPath = Join-Path $RepoRoot "Docs\OPERATIONS.md"
    $asistenciaDocPath = Join-Path $RepoRoot "Docs\ASISTENCIA.md"
    $deployDocPath = Join-Path $RepoRoot "Docs\DEPLOYMENT.md"
    $ciPath = Join-Path $RepoRoot ".github\workflows\ci.yml"
    $ciDocPath = Join-Path $RepoRoot "Docs\CI.md"
    $mainWindowPath = Join-Path $RepoRoot "Sistema_Gimnasio\MainWindow.xaml.cs"
    $ucVerifyPath = Join-Path $RepoRoot "BiometricApp\BiometricApp\BiometricApp\UCVerifyFingerprint.cs"
    $bioCachePath = Join-Path $RepoRoot "BiometricApp\BiometricApp\BiometricApp\BiometricCache.cs"
    $dpurunetDllPath = Join-Path $RepoRoot "libs\DPUruNet.dll"

    foreach ($fileInfo in @(
        @{ Label = "database/migrations/004_asistencia.sql"; Path = $mig004Path },
        @{ Label = "database/migrations/006_asistencia_endurecida.sql"; Path = $mig006Path },
        @{ Label = "database/migrations/008_sesiones_autorizacion_transaccional.sql"; Path = $mig008Path },
        @{ Label = "database/migrations/009_auditoria_rechazo_huella.sql"; Path = $mig009Path },
        @{ Label = "database/migrations/010_referencias_cobro_con_sesion.sql"; Path = $mig010Path },
        @{ Label = "database/SistemaGimnasio.sql"; Path = $schemaPath },
        @{ Label = "scripts/Configure-SqlLeastPrivilege.sql"; Path = $leastPrivPath },
        @{ Label = "Gym_System.Core/Asistencia.cs"; Path = $asistenciaPath },
        @{ Label = "Sistema_Gimnasio/SistemaAcceso.xaml"; Path = $accesoXamlPath },
        @{ Label = "Sistema_Gimnasio/SistemaAcceso.xaml.cs"; Path = $accesoCsPath },
        @{ Label = "Sistema_Gimnasio/Seguridad/DespachadorLecturasAcceso.cs"; Path = $despachadorAccesoPath },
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
    $mig005Text = Get-Content -LiteralPath $mig005Path -Raw -Encoding UTF8
    $mig006Text = Get-Content -LiteralPath $mig006Path -Raw -Encoding UTF8
    $mig007Text = Get-Content -LiteralPath $mig007Path -Raw -Encoding UTF8
    $mig008Text = Get-Content -LiteralPath $mig008Path -Raw -Encoding UTF8
    $mig010Text = Get-Content -LiteralPath $mig010Path -Raw -Encoding UTF8
    $mig009Text = if (Test-Path -LiteralPath $mig009Path) { Get-Content -LiteralPath $mig009Path -Raw -Encoding UTF8 } else { "" }
    $fingerprintMgrText = Get-Content -LiteralPath $fingerprintMgrPath -Raw -Encoding UTF8
    $leastPrivText = Get-Content -LiteralPath $leastPrivPath -Raw -Encoding UTF8
    $asistenciaText = Get-Content -LiteralPath $asistenciaPath -Raw -Encoding UTF8
    $coreCsprojText = Get-Content -LiteralPath $coreCsprojPath -Raw -Encoding UTF8
    $permisoText = Get-Content -LiteralPath $permisoPath -Raw -Encoding UTF8
    $autorizacionText = Get-Content -LiteralPath $autorizacionPath -Raw -Encoding UTF8
    $auditoriaText = Get-Content -LiteralPath (Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Seguridad\Auditoria.cs") -Raw -Encoding UTF8
    $auditoriaConexionText = Get-Content -LiteralPath (Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Seguridad\Auditoria_conexion.cs") -Raw -Encoding UTF8
    $accesoXamlText = Get-Content -LiteralPath $accesoXamlPath -Raw -Encoding UTF8
    $accesoCsText = Get-Content -LiteralPath $accesoCsPath -Raw -Encoding UTF8
    $despachadorAccesoText = Get-Content -LiteralPath $despachadorAccesoPath -Raw -Encoding UTF8
    $appCsText = Get-Content -LiteralPath $appCsPath -Raw -Encoding UTF8
    $operationsText = Get-Content -LiteralPath $operationsPath -Raw -Encoding UTF8
    $asistenciaDocText = if (Test-Path -LiteralPath $asistenciaDocPath) { Get-Content -LiteralPath $asistenciaDocPath -Raw -Encoding UTF8 } else { "" }
    $deployDocText = Get-Content -LiteralPath $deployDocPath -Raw -Encoding UTF8
    $ciText = Get-Content -LiteralPath $ciPath -Raw -Encoding UTF8
    $ciDocText = Get-Content -LiteralPath $ciDocPath -Raw -Encoding UTF8
    $mainWindowText = Get-Content -LiteralPath $mainWindowPath -Raw -Encoding UTF8
    $ucVerifyText = Get-Content -LiteralPath $ucVerifyPath -Raw -Encoding UTF8
    $bioCacheText = Get-Content -LiteralPath $bioCachePath -Raw -Encoding UTF8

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
        ($asistenciaText -match 'DecisionAcceso\.Evaluar\s*\(\s*datos\s*,\s*ahoraGimnasio\s*\)') -and
        ($asistenciaText -match 'DecisionAcceso\.Evaluar\s*\(\s*datos\s*,\s*declarada\s*\)') -and
        ($asistenciaText -match 'Auditoria\.RegistrarEnTransaccion\s*\(\s*conn\s*,\s*tx\s*,\s*evento\s*\)') -and
        ($asistenciaText -match 'TryExigir\s*\(\s*PermisoOperacion\.RegistrarAsistenciaManual') -and
        ($asistenciaText -match 'TryExigir\s*\(\s*PermisoOperacion\.CargarAsistenciaContingencia') -and
        ($asistenciaText -match 'Autorizacion\.Exigir\s*\(\s*PermisoOperacion\.OperarAcceso') -and
        ($asistenciaText -match 'ResultadoAcceso\.NoDisponible')
    ) "Asistencia_conexion bloquea la fila del socio y la ventana, usa SYSDATETIME y audita el manual en la misma transacción"

    Assert-Check "Core: sin plan asignado nunca admite (idMembresia NULL -> SinPlan antes de mirar fechaFin)" (
        ($asistenciaText -match 'if\s*\(\s*!datos\.IdMembresia\.HasValue\s*\|\|\s*!datos\.FechaFin\.HasValue\s*\)')
    ) "DecisionAcceso.Evaluar trata idMembresia NULL como SinPlan aunque quede una fechaFin futura"

    Assert-Check "Core: contingencia por hora declarada, permiso solo admin y ventana centrada" (
        ($permisoText -match 'CargarAsistenciaContingencia\s*=\s*23') -and
        (-not ($autorizacionText -match 'PermisosRecepcion[^}]*CargarAsistenciaContingencia')) -and
        ($schemaText -match 'FechaUtc\s*<\s*DATEADD\(SECOND,\s*@VentanaSegundos,\s*@FechaUtc\)') -and
        ($asistenciaText -match 'ValidarContingenciaContraServidor') -and
        ($asistenciaText -match 'OperacionAuditoria\.AsistenciaContingencia') -and
        ($schemaText -match "N'HUELLA',\s*N'MANUAL',\s*N'CONTINGENCIA'") -and
        ($mig004Text -match "N''HUELLA'',\s*N''MANUAL'',\s*N''CONTINGENCIA''") -and
        ($schemaText -match 'FechaRegistroUtc\s+DATETIME2') -and
        ($schemaText -match 'Origen\s+NVARCHAR\s*\(\s*20\s*\)') -and
        ($asistenciaText -match '"@Origen",\s*SqlDbType\.NVarChar,\s*20') -and
        ($mig004Text -match "COL_LENGTH\s*\(\s*N'dbo\.Asistencias'\s*,\s*N'FechaRegistroUtc'\s*\)\s+IS\s+NULL")
    ) "RegistrarCargaContingencia: CONTINGENCIA en esquema y 004 (idempotente sobre tablas previas), FechaRegistroUtc y deduplicación alrededor de la hora declarada"

    Assert-Check "SQL: CONTINGENCIA solo por procedimiento validado (EXECUTE AS OWNER) y trigger contra INSERT directo" (
        ($schemaText -match 'CREATE\s+OR\s+ALTER\s+PROCEDURE\s+dbo\.usp_Asistencia_RegistrarContingencia[\s\S]*?WITH\s+EXECUTE\s+AS\s+OWNER[\s\S]*?INSERT\s+INTO\s+dbo\.AuditoriaOperaciones') -and
        ($schemaText -match "CREATE\s+OR\s+ALTER\s+TRIGGER\s+dbo\.TR_Asistencias_ContingenciaSoloPorProcedimiento[\s\S]*?AFTER\s+INSERT[\s\S]*?Origen\s*=\s*N'CONTINGENCIA'[\s\S]*?THROW\s+50099") -and
        ($mig004Text -match 'usp_Asistencia_RegistrarContingencia[\s\S]*?WITH\s+EXECUTE\s+AS\s+OWNER') -and
        ($mig004Text -match 'TR_Asistencias_ContingenciaSoloPorProcedimiento') -and
        ($mig004Text -match 'GRANT\s+EXECUTE\s+ON\s+dbo\.usp_Asistencia_RegistrarContingencia\s+TO\s+\[rl_GymAppRuntime\]') -and
        ($leastPrivText -match 'GRANT\s+EXECUTE\s+ON\s+dbo\.usp_Asistencia_RegistrarContingencia\s+TO\s+\[rl_GymAppRuntime\]') -and
        ($asistenciaText -match '"dbo\.usp_Asistencia_RegistrarContingencia"') -and
        ($asistenciaText -match 'SELECT\s+CAST\(SCOPE_IDENTITY\(\)\s+AS\s+BIGINT\)') -and
        (-not ($asistenciaText -match 'OUTPUT\s+INSERTED'))
    ) "El rol de la app solo puede crear filas CONTINGENCIA mediante el procedimiento que valida y audita; sin OUTPUT (incompatible con triggers)"

    Assert-Check "Core: contingencia exige zona, regla de la zona en la fecha declarada, sin tolerancia de minuto e historial de pagos" (
        ($asistenciaText -match 'if\s*\(\s*_zonaHoraria\s*==\s*null\s*\)[\s\S]{0,200}throw\s+new\s+InvalidOperationException') -and
        ($asistenciaText -match 'zona\.IsAmbiguousTime\s*\(\s*local\s*\)') -and
        ($asistenciaText -match 'zona\.IsInvalidTime\s*\(\s*local\s*\)') -and
        ($asistenciaText -match 'FechaUtcDeclarada\.Value\s*>\s*ahoraUtc') -and
        (-not ($asistenciaText -match 'AddMinutes\(1\)')) -and
        (-not ($asistenciaText -match 'ahoraServidorLocal\s*-\s*ahoraUtc')) -and
        ($asistenciaText -match 'VigenciaHistorica\.Evaluar\s*\(\s*LeerHistorialPagos') -and
        ($asistenciaText -match 'requiereRevision\s*=\s*true') -and
        ($schemaText -match 'RequiereRevision\s+BIT\s+NOT\s+NULL') -and
        ($mig004Text -match "UPDATE\s+dbo\.Asistencias\s+SET\s+FechaRegistroUtc\s*=\s*FechaUtc")
    ) "Conversión por regla de zona (no desfase actual), horas ambiguas/inexistentes, comparación exacta, «a revisar» y FechaRegistroUtc derivada al migrar"

    Assert-Check "UI: toda lectura (sin coincidencia o error del lector) toma número y muestra «no identificado»" (
        ($ucVerifyText -match 'event\s+EventHandler<AvisoLectorEventArgs>\s+LecturaNoIdentificada') -and
        ($ucVerifyText -match 'else\s*\{[\s\S]{0,600}NotificarLecturaNoIdentificada\s*\(\s*motivo\s*,\s*turno\s*,\s*recibida\s*\)') -and
        ($ucVerifyText -match 'ErrorLector\s*\+=\s*OnErrorLectorDispositivo') -and
        ($ucVerifyText -match 'OnErrorLectorDispositivo[\s\S]{0,400}NotificarLecturaNoIdentificada') -and
        ($accesoCsText -match 'verificador\.LecturaNoIdentificada\s*\+=\s*Verificador_LecturaNoIdentificada') -and
        ($accesoCsText -match 'verificador\.LecturaNoIdentificada\s*-=\s*Verificador_LecturaNoIdentificada') -and
        ($accesoCsText -match 'Verificador_LecturaNoIdentificada[\s\S]{0,200}_despachadorLecturas\.Verificador_LecturaNoIdentificada') -and
        ($despachadorAccesoText -match 'Verificador_LecturaNoIdentificada[\s\S]{0,700}_coordinadorSolicitudes\.Iniciar\(e\.Turno,\s*e\.Recibida\)[\s\S]{0,600}DecisionAcceso\.CrearNoIdentificado')
    ) "UCVerifyFingerprint avisa siempre; SistemaAcceso invalida resultados pendientes"

    Assert-Check "UI: el sistema de acceso ya no ofrece la hoja de contingencia ni las excepciones de acceso" (
        ($accesoXamlText -notmatch 'ontingencia|xcepci') -and
        ($accesoCsText -notmatch 'RegistrarCargaContingencia|ServicioExcepcionesAcceso')
    ) "Quedan en Core y en la base para conservar el historial"

    Assert-Check "Core: zona horaria del gimnasio configurable" (
        ($asistenciaText -match 'ClaveConfigZonaHoraria\s*=\s*"ZonaHorariaGimnasio"') -and
        ($asistenciaText -match 'TimeZoneInfo\.ConvertTimeFromUtc\s*\(\s*ahoraUtc') -and
        ($accesoCsText -notmatch 'DateTime\.Now')
    ) "La fecha de decisión sale de SYSUTCDATETIME convertida a ZonaHorariaGimnasio (o SYSDATETIME si está vacía)"

    Assert-Check "UI: solo la última solicitud publica e incremento atómico antes de encolar en Dispatcher" (
        ($accesoCsText -match 'CoordinadorSolicitudesAcceso') -and
        ($accesoCsText -match 'long\s+solicitud\s*=\s*_coordinadorSolicitudes\.Iniciar\(\);[\s\S]{0,200}EjecutarAccesoConSolicitud') -and
        ($despachadorAccesoText -match 'Verificador_LecturaNoIdentificada[\s\S]{0,400}long\?\s+solicitud\s*=\s*_coordinadorSolicitudes\.Iniciar\(e\.Turno,\s*e\.Recibida\);\s*if\s*\(!solicitud\.HasValue\)\s*return;[\s\S]{0,400}dispatcher\.BeginInvoke') -and
        ($despachadorAccesoText -match 'Verificador_IdentificacionNoDisponible[\s\S]{0,400}long\?\s+solicitud\s*=\s*_coordinadorSolicitudes\.Iniciar\(e\.Turno,\s*e\.Recibida\);\s*if\s*\(!solicitud\.HasValue\)\s*return;[\s\S]{0,400}dispatcher\.BeginInvoke') -and
        ($despachadorAccesoText -match 'Verificador_HuellaVerificada[\s\S]{0,400}long\?\s+solicitud\s*=\s*_coordinadorSolicitudes\.Iniciar\(e\.Turno\);\s*if\s*\(!solicitud\.HasValue\)\s*return;[\s\S]{0,600}dispatcher\.BeginInvoke') -and
        ($accesoCsText -match '_coordinadorSolicitudes\.PublicarSiVigente\s*\(\s*solicitud\s*,\s*\(\)\s*=>\s*PublicarResultado\s*\(')
    ) "Todos los manejadores de captura incrementan atómicamente el número de secuencia antes de encolar en Dispatcher"

    $cuerpoVigentes = [regex]::Match($bioCacheText, 'private\s+static\s+string\s+AsegurarHuellasVigentes\(\)[\s\S]*?\n        \}\r?\n').Value
    Assert-Check "UI: fallos de SQL antes de decidir llegan al panel como DatosNoDisponibles" (
        ($bioCacheText -match 'public\s+bool\s+DatosNoDisponibles') -and
        # Identificar no compara con nada hasta tener las huellas vigentes, y cualquier motivo por el que no las haya es DatosNoDisponibles.
        ($bioCacheText -match 'BiometricMatchResult\s+Identificar\([\s\S]{0,300}string\s+error\s*=\s*AsegurarHuellasVigentes\(\);\s*if\s*\(error\s*!=\s*null\)\s*\{\s*return\s+new\s+BiometricMatchResult\s*\{\s*Exitoso\s*=\s*false,\s*DatosNoDisponibles\s*=\s*true[\s\S]{0,900}BuscarCoincidencia\(') -and
        # Los tres fallos (en espera tras un error, carga fallida y versión que no se puede consultar) y el agotar reintentos devuelven motivo;
        # solo se da por buena la caché que cargó esta llamada o cuya versión se acaba de comprobar.
        ($cuerpoVigentes -match 'if\s*\(EnCooldown\)\s*\{\s*return\s+"[\s\S]*CargarPlantillasInterno\([\s\S]*if\s*\(EnCooldown\)\s*\{\s*return\s+"[\s\S]*DescartarSiCambioOtroPuesto\(\);\s*\}\s*catch\s*\(Exception\s+ex\)\s*\{\s*RegistrarFalloCarga\(ex\.Message\);\s*return\s+"[\s\S]*return\s+"[^"]+";\s*\}\s*$') -and
        ([regex]::Matches($cuerpoVigentes, 'return\s+null;').Count -eq 2) -and
        ($cuerpoVigentes -match 'if\s*\(CargarPlantillasInterno\(false\)\)\s*\{\s*return\s+null;') -and
        ($cuerpoVigentes -match 'if\s*\(CacheUtilizable\)\s*\{\s*return\s+null;') -and
        ($bioCacheText -match 'SeamCadenaConexion') -and
        ($ucVerifyText -match 'event\s+EventHandler<AvisoLectorEventArgs>\s+IdentificacionNoDisponible') -and
        ($ucVerifyText -match 'match\.DatosNoDisponibles[\s\S]{0,300}IdentificacionNoDisponible\?\.Invoke') -and
        ($accesoCsText -match 'verificador\.IdentificacionNoDisponible\s*\+=\s*Verificador_IdentificacionNoDisponible') -and
        ($accesoCsText -match 'verificador\.IdentificacionNoDisponible\s*-=\s*Verificador_IdentificacionNoDisponible') -and
        ($accesoCsText -match 'Verificador_IdentificacionNoDisponible[\s\S]{0,200}_despachadorLecturas\.Verificador_IdentificacionNoDisponible') -and
        ($despachadorAccesoText -match 'Verificador_IdentificacionNoDisponible[\s\S]{0,800}ResultadoAcceso\.NoDisponible') -and
        ($accesoCsText -match 'ServicioAsistencia\.ComprobarAperturaVistaAcceso\(\)') -and
        (-not ($accesoCsText -match 'Autorizacion\.Exigir\s*\(')) -and
        ($mainWindowText -match 'acessoButton_Click[\s\S]{0,900}catch\s*\(\s*Exception\s+ex\s*\)[\s\S]{0,120}MostrarDatosNoDisponibles') -and
        ($mainWindowText -match 'EjecutarConPermiso[\s\S]{0,700}catch\s*\(\s*System\.Data\.SqlClient\.SqlException')
    ) "Caché vacía/invalidada con SQL caído -> evento IdentificacionNoDisponible -> panel ámbar; SQL caído al abrir Acceso -> vista en contingencia / mensaje controlado"

    Assert-Check "Core: el rechazo por huella de un socio identificado se guarda deduplicado y sin alterar la decisión (#59)" (
        ($asistenciaText -match 'const\s+int\s+VentanaRechazoHuellaSegundos\s*=\s*60\s*;') -and
        ($auditoriaText -match 'AccesoRechazoHuella\s*=\s*"ACCESO_RECHAZO_HUELLA"') -and
        ($asistenciaText -match 'RegistrarRechazoHuellaSeguro\s*\(\s*solicitud\s*,\s*resultadoConfirmado\s*,\s*ahoraUtcConfirmado\s*\)') -and
        ($asistenciaText -match 'OperacionAuditoria\.AccesoRechazoHuella') -and
        ($asistenciaText -match 'string\.Equals\(\s*solicitud\.Origen\s*,\s*OrigenAsistencia\.Huella') -and
        ($asistenciaText -match 'EstadoDecisionAcceso\.Vencido[\s\S]{0,120}EstadoDecisionAcceso\.SinPlan[\s\S]{0,120}EstadoDecisionAcceso\.PendienteInicio') -and
        (-not ($asistenciaText -match 'private\s+void\s+RegistrarRechazoHuellaSeguro[\s\S]{0,2500}EstadoDecisionAcceso\.NoIdentificado')) -and
        ($auditoriaConexionText -match "WHERE\s+NOT\s+EXISTS[\s\S]*?dbo\.AuditoriaOperaciones\s+WITH\s*\(\s*UPDLOCK,\s*HOLDLOCK\s*\)\s+WHERE\s+operacion\s*=\s*N'ACCESO_RECHAZO_HUELLA'[\s\S]*?fechaUtc\s*>\s*DATEADD\(SECOND,\s*-@VentanaSegundos,\s*@FechaUtc\)\s+AND\s+fechaUtc\s*<\s*DATEADD\(SECOND,\s*@VentanaSegundos,\s*@FechaUtc\)") -and
        ($auditoriaConexionText -match 'ventanaSegundos\s*<=\s*0[\s\S]*?ArgumentOutOfRangeException') -and
        ($mig009Text -match "CREATE\s+(UNIQUE\s+)?NONCLUSTERED\s+INDEX\s+IX_AuditoriaOperaciones_RechazoHuella[\s\S]*?\(\s*entidadId\s*,\s*motivo\s*,\s*fechaUtc\s+DESC\s*\)[\s\S]*?WHERE\s+operacion\s*=\s*N'{1,2}ACCESO_RECHAZO_HUELLA'{1,2}") -and
        ($mig009Text -match "IF\s+NOT\s+EXISTS[\s\S]*?IX_AuditoriaOperaciones_RechazoHuella") -and
        ($schemaText -match "IX_AuditoriaOperaciones_RechazoHuella[\s\S]*?WHERE\s+operacion\s*=\s*N'ACCESO_RECHAZO_HUELLA'") -and
        ($asistenciaText -match 'private\s+void\s+RegistrarRechazoHuellaSeguro[\s\S]*?catch\s*\{\s*//[^}]*\}')
    ) "Asistencia.cs guarda ACCESO_RECHAZO_HUELLA (ventana de 60 s, INSERT ... WHERE NOT EXISTS) solo para Vencido/SinPlan/PendienteInicio de socios identificados por huella, tras el commit y con catch que no altera la decisión"

    Assert-Check "Core: el rechazo por huella se escribe en segundo plano, sin esperar, con conexión propia acotada a 3 s y misma identidad (#59)" (
        ($asistenciaText -match 'internal\s+Action<Action>\s+PlanificadorRechazoHuella') -and
        ($asistenciaText -match 'planificadorRechazoHuella\s*=\s*tarea\s*=>\s*Task\.Run\(\s*tarea\s*\)') -and
        ($asistenciaText -match 'TimeoutRechazoHuellaSegundos\s*=\s*3\s*;') -and
        ($asistenciaText -match 'tx\.Commit\(\)[\s\S]*?RegistrarRechazoHuellaSeguro\(\s*solicitud') -and
        ($asistenciaText -match 'PlanificadorRechazoHuella\(\s*\(\)\s*=>\s*GuardarRechazoHuellaEnSegundoPlano\(\s*evento\s*\)\s*\)') -and
        ($asistenciaText -match 'private\s+void\s+GuardarRechazoHuellaEnSegundoPlano[\s\S]*?AbrirConexionAcotada\(\s*TimeoutRechazoHuellaSegundos\s*\)[\s\S]*?InsertarRechazoHuellaSiNoHayReciente\(\s*conn\s*,\s*evento\s*,\s*VentanaRechazoHuellaSegundos\s*\)') -and
        ($asistenciaText -match 'SqlConnectionStringBuilder[\s\S]*?ConnectTimeout\s*=\s*connectTimeoutSegundos[\s\S]*?alAbrirConexion\?\.Invoke\(\s*conn\s*\)') -and
        (-not ($asistenciaText -match 'RegistrarRechazoHuellaSeguro\s*\(\s*conn')) -and
        (-not ($asistenciaText -match 'PlanificadorRechazoHuella[^;]*\.(Wait|Result|GetAwaiter)')) -and
        ($auditoriaConexionText -match 'CommandTimeout\s*=\s*3\s*;[\s\S]*?InsertarRechazoHuellaSiNoHayReciente|InsertarRechazoHuellaSiNoHayReciente[\s\S]*?CommandTimeout\s*=\s*3\s*;')
    ) "RegistrarPorHuella lanza el guardado tras el commit y no lo espera; la escritura abre su conexión (ConnectTimeout y CommandTimeout de 3 s, alAbrirConexion) y conserva el INSERT deduplicado"

    Assert-Check "Migración 009 (#59): sin conteo global de filas de auditoría, para no bloquear despliegues concurrentes" (
        ($mig009Text.Length -gt 0) -and
        (-not ($mig009Text -match '(?m)^[^-\r\n]*COUNT_BIG\s*\(')) -and
        (-not ($mig009Text -match 'THROW\s+50109')) -and
        ($mig009Text -match 'CREATE\s+NONCLUSTERED\s+INDEX\s+IX_AuditoriaOperaciones_RechazoHuella')
    ) "009 solo crea el índice si falta (idempotente), sin COUNT_BIG antes/después"
    Assert-Check "Rechazo por huella: AbrirConexionAcotada también acota ConnectTimeout = 0 (espera infinita) al tope de 3 s" (
        ($asistenciaText -match 'builder\.ConnectTimeout\s*==\s*0\s*\|\|\s*builder\.ConnectTimeout\s*>\s*connectTimeoutSegundos')
    ) "Una cadena con Connect Timeout=0 no deja la escritura en segundo plano esperando sin límite"

    Assert-Check "Core: sin caché de decisión (consulta SQL en cada acceso)" (
        -not ($asistenciaText -match 'static\s+(readonly\s+)?(Dictionary|ConcurrentDictionary|MemoryCache|List)<[^>]+>\s+_?\w+\s*(=|;)') -and
        -not ($asistenciaText -match 'BiometricCache')
    ) "Asistencia.cs no guarda socios ni decisiones en memoria estática"

    Assert-Check "UI: SistemaAcceso usa ServicioAsistencia y muestra decisión, motivo y siguiente paso" (
        ($accesoCsText -match 'new\s+ServicioAsistencia\s*\(') -and
        ($accesoCsText -match '\.RegistrarPorHuella\s*\(\s*idMiembro\s*,\s*\(\)\s*=>\s*FingerprintManager\.Instance\.SigueEnRecepcion\(turno\)\s*\)') -and
        ($accesoCsText -match '\.RegistrarManual\s*\(\s*idMiembro\s*,\s*motivo\s*,\s*sesion\s*\)') -and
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

    Assert-Check "Migración 006 (#39): procedimiento de contingencia con transacción propia o punto de guardado y XACT_ABORT" (
        ($mig006Text -match "CREATE\s+OR\s+ALTER\s+PROCEDURE\s+dbo\.usp_Asistencia_RegistrarContingencia[\s\S]*?SET\s+XACT_ABORT\s+ON[\s\S]*?@@TRANCOUNT\s*=\s*0[\s\S]*?BEGIN\s+TRANSACTION[\s\S]*?SAVE\s+TRANSACTION\s+sp_AsistenciaContingencia[\s\S]*?INSERT\s+INTO\s+dbo\.Asistencias[\s\S]*?INSERT\s+INTO\s+dbo\.AuditoriaOperaciones[\s\S]*?COMMIT\s+TRANSACTION[\s\S]*?ROLLBACK\s+TRANSACTION\s+sp_AsistenciaContingencia") -and
        ($schemaText -match "SAVE\s+TRANSACTION\s+sp_AsistenciaContingencia") -and
        ($mig004Text -match "IF\s+OBJECT_ID\s*\(\s*N'dbo\.SesionesOperador'\s*,\s*N'U'\s*\)\s+IS\s+NULL\s+EXEC\s+sp_executesql\s+N'CREATE\s+OR\s+ALTER\s+PROCEDURE\s+dbo\.usp_Asistencia_RegistrarContingencia")
    ) "La entrada y su auditoría se confirman juntas también en autocommit; reejecutar la 004 no degrada el procedimiento de la 006"

    Assert-Check "Migración 006 (#39): operador por sesión del servidor y hora local derivada de la UTC en el servidor" (
        ($mig006Text -match "CREATE\s+TABLE\s+dbo\.SesionesOperador") -and
        ($mig006Text -match "CRYPT_GEN_RANDOM\s*\(\s*32\s*\)") -and
        ($mig006Text -match "HASHBYTES\(''SHA2_256'',\s*@Token\)") -and
        ($mig006Text -match "usp_Asistencia_RegistrarContingencia\s+@TokenSesion\s+VARBINARY\(32\)") -and
        (-not ([regex]::Match($mig006Text, "PROCEDURE\s+dbo\.usp_Asistencia_RegistrarContingencia[\s\S]*?\bAS\s+BEGIN").Value -match "@OperadorId|@FechaHora\s+DATETIME2|@InicioLocal|@FinLocal")) -and
        ($mig006Text -match "AT\s+TIME\s+ZONE\s+@Zona") -and
        ($mig006Text -match "DENY\s+SELECT,\s*INSERT,\s*UPDATE,\s*DELETE\s+ON\s+dbo\.SesionesOperador\s+TO\s+\[rl_GymAppRuntime\]") -and
        ($leastPrivText -match "DENY\s+SELECT,\s*INSERT,\s*UPDATE,\s*DELETE\s+ON\s+dbo\.SesionesOperador\s+TO\s+\[rl_GymAppRuntime\]") -and
        ($leastPrivText -match "GRANT\s+EXECUTE\s+ON\s+dbo\.usp_SesionOperador_Abrir") -and
        ($schemaText -match "CREATE\s+TABLE\s+dbo\.SesionesOperador") -and
        ($schemaText -match "CREATE\s+TABLE\s+dbo\.ConfiguracionGimnasio") -and
        ($asistenciaText -match '"@TokenSesion",\s*SqlDbType\.VarBinary,\s*32') -and
        (-not ([regex]::Match($asistenciaText, 'private static void RegistrarContingenciaEnServidor[\s\S]*?cmd\.ExecuteNonQuery').Value -match '"@OperadorId"|"@FechaHora"|"@InicioLocal"|"@FinLocal"'))
    ) "El procedimiento no recibe Id de operador ni hora local; SesionesOperador inaccesible para la app salvo por procedimiento"

    Assert-Check "Migración 006 (#39 R1+R2): dbo.Operadores protegida (DENY SELECT de toda la tabla, DENY INSERT/UPDATE/DELETE) y gestión por SPs, reparación exacta sin umbral 60 s y TLS en red" (
        ($leastPrivText -match "DENY\s+SELECT\s+ON\s+dbo\.Operadores\s+TO\s+\[rl_GymAppRuntime\]") -and
        (-not ($leastPrivText -match "GRANT\s+SELECT\s+ON\s+dbo\.Operadores")) -and
        (-not ($mig006Text -match "GRANT\s+SELECT\s+ON\s+dbo\.Operadores")) -and
        ($leastPrivText -match "DENY\s+INSERT,\s*UPDATE\s+ON\s+dbo\.Operadores\s+TO\s+\[rl_GymAppRuntime\]") -and
        ($leastPrivText -match "DENY\s+DELETE\s+ON\s+dbo\.Operadores\s+TO\s+\[rl_GymAppRuntime\]") -and
        ($mig006Text -match "DENY\s+SELECT\s+ON\s+dbo\.Operadores\s+TO\s+\[rl_GymAppRuntime\]") -and
        ($mig006Text -match "PROCEDURE\s+dbo\.usp_Operador_ObtenerParametrosClave") -and
        ($mig006Text -match "PROCEDURE\s+dbo\.usp_Operador_Crear") -and
        ($mig006Text -match "PROCEDURE\s+dbo\.usp_Operador_ActualizarPerfil") -and
        ($mig006Text -match "PROCEDURE\s+dbo\.usp_Operador_RestablecerClave") -and
        ($mig006Text -match "PROCEDURE\s+dbo\.usp_Operador_CambiarClavePropia") -and
        ($mig006Text -match "PROCEDURE\s+dbo\.usp_SesionOperador_Renovar") -and
        ($mig006Text -match "PROCEDURE\s+dbo\.usp_SesionOperador_CerrarPorHash") -and
        ($mig006Text -match "PROCEDURE\s+dbo\.usp_Asistencia_RepararFechaRegistroUtc") -and
        ($mig006Text -match "AplicaVigencia\s+BIT\s+NULL") -and
        (-not ($mig006Text -match 'ABS\(DATEDIFF\(SECOND,[^\)]+FechaRegistroUtc\)\)\s*>\s*60')) -and
        ($deployDocText -match 'Encrypt=True;TrustServerCertificate=False') -and
        (-not ($deployDocText -match 'Encrypt=False;TrustServerCertificate=True')) -and
        ($appCsText -match 'ReintentarRevocacionesPendientesSeguro') -and
        ($appCsText -match 'BiometricCache\.ValidadorCadenaConexion\s*=\s*ValidadorConexionSql\.ExigirCifradoSiEsRed') -and
        ($coreCsprojText -match '<Compile\s+Include="Seguridad\\ValidadorConexionSql\.cs"\s*/>')
    ) "Operadores endurecida, SPs completos, reparación exacta sin umbral 60 s, reintento al arrancar y TLS obligatorio en DEPLOYMENT.md"

    Assert-Check "Migración 006 (#39 R2): sal falsa HMAC sin enumeración, limitación de intentos, Abrir bajo UPDLOCK/HOLDLOCK en una transacción, 50078 por cambio de clave pendiente, ventana de 12 min y reparación solo con marca del DBA" (
        ($mig006Text -match "CREATE\s+OR\s+ALTER\s+FUNCTION\s+dbo\.fn_Operador_HmacUsuario") -and
        ($mig006Text -match "CREATE\s+TABLE\s+dbo\.SecretosServidor") -and ($mig006Text -match "CREATE\s+TABLE\s+dbo\.IntentosLoginFallidos") -and
        ($schemaText -match "CREATE\s+TABLE\s+dbo\.SecretosServidor") -and ($schemaText -match "CREATE\s+OR\s+ALTER\s+FUNCTION\s+dbo\.fn_Operador_HmacUsuario") -and
        ([regex]::Match($mig006Text, "PROCEDURE\s+dbo\.usp_SesionOperador_Abrir[\s\S]*?\nEND';").Value -match "BEGIN\s+TRANSACTION;[\s\S]*FROM\s+dbo\.Operadores\s+WITH\s+\(UPDLOCK,\s*HOLDLOCK\)[\s\S]*INSERT\s+INTO\s+dbo\.SesionesOperador") -and
        ($mig006Text -match "THROW\s+50079") -and ((([regex]::Matches($mig006Text, "THROW\s+50078")).Count) -ge 6) -and
        (-not ($mig006Text -match "DATEADD\(MINUTE,\s*10,\s*@Ahora\)")) -and
        (-not ($mig006Text -match "SIN_MARCA_004'' *\)")) -and (-not ($mig006Text -match "sys\.default_constraints")) -and
        ($leastPrivText -match "GRANT\s+EXECUTE\s+ON\s+dbo\.usp_Operador_Listar") -and ($leastPrivText -match "DENY\s+EXECUTE\s+ON\s+dbo\.fn_Operador_HmacUsuario")
    ) "Sin token admin no se enumeran cuentas; credencial y token se comparan e insertan atómicamente; servidor exige el cambio de clave; reparación sin adivinar"

    # Menor R2: el incremento atómico de la secuencia debe ocurrir en el hilo de captura ANTES de Dispatcher.BeginInvoke, nunca dentro.
    $incFuera = $true; $detInc = @()
    foreach ($h in @("Verificador_HuellaVerificada", "Verificador_IdentificacionNoDisponible", "Verificador_LecturaNoIdentificada")) {
        $mDel = ($accesoCsText -match "private\s+void\s+$h\s*\([^)]*\)\s*\{\s*_despachadorLecturas\.$h\s*\(")
        $mH = [regex]::Match($despachadorAccesoText, "public\s+void\s+$h\s*\([^)]*\)\s*\{(?<pre>[\s\S]*?)dispatcher\.BeginInvoke\s*\((?<post>[\s\S]*?)\r?\n        \}")
        $okH = $mDel -and $mH.Success -and ($mH.Groups['pre'].Value -match '_coordinadorSolicitudes\.Iniciar\(e\.Turno(?:,\s*e\.Recibida)?\)') -and -not ($mH.Groups['post'].Value -match '\.Iniciar\(')
        if (-not $okH) { $incFuera = $false }
        $detInc += "$h=$okH"
    }
    Assert-Check "UI (#39 R2 menor): en los manejadores de producción de SistemaAcceso/DespachadorLecturasAcceso, _coordinadorSolicitudes.Iniciar() se ejecuta antes de Dispatcher.BeginInvoke y nunca dentro" $incFuera ($detInc -join "; ")

    # Punto 5 R2: el instalador aplica la misma política TLS que la app (Gym_System.Core.ValidadorConexionSql del paquete).
    $installGymText = Get-Content -LiteralPath (Join-Path $RepoRoot "scripts\Install-Gym.ps1") -Raw -Encoding UTF8
    Assert-Check "Instalador (#39 R2): usa Test-GymConnectionStringTls con el Gym_System.Core.dll del paquete; en red nueva genera Encrypt=True y en actualización cancela o migra con -MigrarCadenaConexionTls" (
        ($installGymText -match '\[switch\]\$MigrarCadenaConexionTls') -and
        ($installGymText -match 'Test-GymConnectionStringTls\s+-ConnectionString\s+\$defaultCs\s+-CoreAssemblyPath\s+\$coreDllNueva') -and
        ($installGymText -match 'Add-GymConnectionStringTls\s+-ConnectionString\s+\$defaultCs') -and
        ($installGymText -match 'Test-GymConnectionStringTls\s+-ConnectionString\s+\$effTls\.ConnectionString') -and
        ($installGymText -match 'if\s*\(-not\s+\$MigrarCadenaConexionTls\)\s*\{\s*throw')
    ) "Política de conexión idéntica a la app"

    Assert-Check "UI (#39): toda captura descartada (incompleta o sin características) invalida la decisión pendiente" (
        ($fingerprintMgrText -match 'event\s+EventHandler<AvisoLectorEventArgs>\s+CapturaDescartada') -and
        ($fingerprintMgrText -match 'captureResult\s*==\s*null\)\s*\{\s*NotificarCapturaDescartada') -and
        ($fingerprintMgrText -match 'ResultCode\s*!=\s*Constants\.ResultCode\.DP_SUCCESS\)\s*\{[\s\S]{0,300}NotificarCapturaDescartada') -and
        ($fingerprintMgrText -match 'Fmd\s+fmd\s*=\s*ExtraerCaracteristicas\(captureResult\.Data\);\s*if\s*\(turno\s*!=\s*Turno\)') -and
        ($fingerprintMgrText -match 'else\s+if\s*\(fmd\s*==\s*null\)\s*\{\s*NotificarCapturaDescartada\([^;]*turno,\s*modoSolicitado,\s*recibida\);\s*IniciarCaptura\(\);') -and
        ($fingerprintMgrText -match 'CreateFmdFromFid\([^;]*;\s*return\s+resultado\.ResultCode\s*==\s*Constants\.ResultCode\.DP_SUCCESS\s*\?\s*resultado\.Data\s*:\s*null;') -and
        # Muestra de una petición anterior (tras repetir, detener o cambiar de modo): también avisa antes de volver a capturar.
        ($fingerprintMgrText -match 'if\s*\(turno\s*!=\s*Turno\)\s*\{\s*DescartarMuestraAnterior\(') -and
        ($fingerprintMgrText -match 'if\s*\(turno\s*!=\s*Turno\)\s*\{[^{}]{0,200}DescartarMuestraAnterior\(turno,\s*modoSolicitado,\s*true,\s*recibida\);\s*\}\s*else\s+if\s*\(fmd\s*==\s*null\)\s*\{[^{}]*\}\s*else\s+if\s*\(modoSolicitado\s*==\s*Modo\.Verificacion\)') -and
        ($fingerprintMgrText -match 'void\s+DescartarMuestraAnterior\([^)]*\)\s*\{\s*if\s*\(_modoActual\s*==\s*Modo\.Verificacion[^{]*\{\s*EmitirCapturaDescartada\([^;]*,\s*turno,\s*recibida\);[\s\S]{0,60}IniciarCaptura\(\);') -and
        # Respuesta tardía de una petición abandonada: avisa si pudo ser un toque y no pide otra.
        ($fingerprintMgrText -match 'if\s*\(!pendiente\)\s*\{[^{}]*if\s*\(PuedeSerToque\(captureResult\)\)\s*\{\s*NotificarCapturaDescartada\([^;]*turno,\s*modoSolicitado,\s*recibida\);\s*\}\s*return;') -and
        ($ucVerifyText -match 'CapturaDescartada\s*\+=\s*OnCapturaDescartada') -and
        ($ucVerifyText -match 'CapturaDescartada\s*-=\s*OnCapturaDescartada') -and
        ($ucVerifyText -match 'OnCapturaDescartada[\s\S]{0,500}NotificarLecturaNoIdentificada')
    ) "FingerprintManager notifica las capturas descartadas y UCVerifyFingerprint las reenvía como lectura no identificada"

    Assert-Check "Docs: contingencia SQL caído y decisiones documentadas" (
        ($operationsText -match 'Contingencia') -and
        ($operationsText -match '(?i)papel') -and
        ($operationsText -match '(?i)carga posterior') -and
        ($operationsText -match 'DatosNoDisponibles') -and
        ($asistenciaDocText -match 'AsistenciaVentanaMinutos') -and
        ($asistenciaDocText -match 'DatosNoDisponibles') -and
        ($asistenciaDocText -match 'UPDLOCK') -and
        ($asistenciaDocText -match 'ZonaHorariaGimnasio') -and
        ($operationsText -match 'Conciliaci') -and
        ($operationsText -match 'ASISTENCIA_CONTINGENCIA') -and
        ($operationsText -match 'ZonaHorariaGimnasio')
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
using System.IO;
using System.Linq;
using System.Security.Cryptography;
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

    internal sealed class AuditoriaFalsa : IRepositorioAuditoria
    {
        public Action<EventoAuditoria> AlInsertar;
        public long Insertar(EventoAuditoria evento) { AlInsertar(evento); return 1L; }
        public List<EventoAuditoria> Consultar(DateTime? desdeUtc, DateTime? hastaUtc, string categoria, string trimestre, bool incluirArchivados, int limite) { return new List<EventoAuditoria>(); }
        public List<ResumenTrimestreAuditoria> ObtenerResumenTrimestral() { return new List<ResumenTrimestreAuditoria>(); }
        public int MarcarTrimestreArchivado(string trimestre, long adminOperadorId, DateTime archivadoUtc, EventoAuditoria eventoArchivo) { return 0; }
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

                Ejecutar(resultados, "Decisión: sin plan asignado (idMembresia NULL) con fechaFin futura no admite (SinPlan)", () =>
                {
                    DecisionAcceso d = DecisionAcceso.Evaluar(Socio(new DateTime(2026, 6, 1), new DateTime(2026, 9, 1), null), servidor);
                    if (d.Estado != EstadoDecisionAcceso.SinPlan || d.PuedeAdmitir)
                        throw new Exception("Socio sin plan asignado con fechaFin residual admitido: " + d.Estado);
                    if (!d.Motivo.Contains("no tiene un plan asignado"))
                        throw new Exception("Motivo de SinPlan inesperado: " + d.Motivo);
                });

                Ejecutar(resultados, "UI: resultado lento de Ana (vigente) no se pinta sobre Bruno (vencido) que terminó antes", () =>
                {
                    CoordinadorSolicitudesAcceso coord = new CoordinadorSolicitudesAcceso();
                    List<string> panel = new List<string>();
                    object sync = new object();
                    using (ManualResetEventSlim brunoPublicado = new ManualResetEventSlim(false))
                    {
                        long sAna = coord.Iniciar();
                        Task<bool> ana = Task.Run(() =>
                        {
                            brunoPublicado.Wait(5000); // Ana tarda: termina después de Bruno
                            lock (sync) return coord.PublicarSiVigente(sAna, () => panel.Add("ADMITIR Ana"));
                        });
                        long sBruno = coord.Iniciar();
                        Task<bool> bruno = Task.Run(() =>
                        {
                            bool ok;
                            lock (sync) ok = coord.PublicarSiVigente(sBruno, () => panel.Add("VENCIDO Bruno"));
                            brunoPublicado.Set();
                            return ok;
                        });
                        Task.WaitAll(ana, bruno);
                        if (!bruno.Result || ana.Result)
                            throw new Exception("Bruno publicado=" + bruno.Result + ", Ana publicada=" + ana.Result);
                    }
                    if (panel.Count != 1 || panel[panel.Count - 1] != "VENCIDO Bruno")
                        throw new Exception("El panel no refleja a la última persona: " + string.Join(" | ", panel));

                    // 30 solicitudes que terminan en orden inverso: solo la última se muestra.
                    long[] ss = new long[30];
                    for (int i = 0; i < ss.Length; i++) ss[i] = coord.Iniciar();
                    int publicadas = 0;
                    string ultima = null;
                    for (int i = ss.Length - 1; i >= 0; i--)
                    {
                        int k = i;
                        if (coord.PublicarSiVigente(ss[k], () => ultima = "solicitud " + k)) publicadas++;
                    }
                    if (publicadas != 1 || ultima != "solicitud 29")
                        throw new Exception("Con resultados desordenados se publicaron " + publicadas + " (última=" + ultima + ").");
                    AssertLanza<ArgumentNullException>(() => coord.PublicarSiVigente(ss[29], null));
                });

                Ejecutar(resultados, "Calendario: ZonaHorariaGimnasio vacía usa SQL; válida se resuelve; desconocida es error de configuración", () =>
                {
                    if (ServicioAsistencia.ResolverZonaHoraria(null) != null || ServicioAsistencia.ResolverZonaHoraria("  ") != null)
                        throw new Exception("Zona vacía debería devolver null (hora local del servidor SQL).");
                    TimeZoneInfo utc = ServicioAsistencia.ResolverZonaHoraria(" UTC ");
                    if (utc == null || utc.Id != "UTC")
                        throw new Exception("No se resolvió la zona UTC.");
                    AssertLanza<InvalidOperationException>(() => ServicioAsistencia.ResolverZonaHoraria("Zona/Inexistente Gimnasio"));
                    RepositorioFalso repo = new RepositorioFalso { Comportamiento = s => new ResultadoAcceso { Decision = DecisionAcceso.CrearDatosNoDisponibles(1, null), Origen = s.Origen } };
                    using (SesionOperador.UsarContextoTemporal(opRecep, reloj))
                    {
                        new ServicioAsistencia(repo, TimeSpan.FromMinutes(5), utc).RegistrarPorHuella(3);
                    }
                    if (repo.Ultima.ZonaHoraria == null || repo.Ultima.ZonaHoraria.Id != "UTC")
                        throw new Exception("La zona del gimnasio no llegó al repositorio.");
                });

                Ejecutar(resultados, "Apertura de la vista: sin sesión lanza AutorizacionException; SQL caído al revalidar -> DatosNoDisponibles", () =>
                {
                    SesionOperador.Cerrar();
                    AssertLanza<AutorizacionException>(() => ServicioAsistencia.ComprobarAperturaVistaAcceso());
                    using (SesionOperador.UsarContextoTemporal(opRecep, reloj))
                    {
                        if (ServicioAsistencia.ComprobarAperturaVistaAcceso() != null)
                            throw new Exception("Con sesión y operador vigente la apertura debería devolver null.");
                        Autorizacion.ConfigurarValidadorOperador(id => { throw new InvalidOperationException("SQL no disponible"); });
                        try
                        {
                            DecisionAcceso d = ServicioAsistencia.ComprobarAperturaVistaAcceso();
                            if (d == null || d.Estado != EstadoDecisionAcceso.DatosNoDisponibles || d.PuedeAdmitir)
                                throw new Exception("SQL caído al abrir la vista no produjo DatosNoDisponibles.");
                        }
                        finally
                        {
                            Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "recep.mem", "Recepcion Memoria", RolOperador.Recepcion, true, false, reloj));
                        }
                    }
                });

                Ejecutar(resultados, "Contingencia: solo admin; periodo, hora dentro de la caída y motivo se validan antes de SQL", () =>
                {
                    DateTime ini = new DateTime(2026, 7, 4, 8, 0, 0);
                    DateTime fin = new DateTime(2026, 7, 4, 12, 0, 0);
                    RepositorioFalso repo = new RepositorioFalso { Comportamiento = s => new ResultadoAcceso { Decision = DecisionAcceso.Evaluar(Socio(null, new DateTime(2026, 8, 1)), s.FechaHoraDeclarada.Value), Origen = s.Origen, AsistenciaRegistrada = true } };
                    ServicioAsistencia svc = new ServicioAsistencia(repo, TimeSpan.FromMinutes(5), TimeZoneInfo.FindSystemTimeZoneById("Pacific Standard Time"));
                    using (SesionOperador.UsarContextoTemporal(opRecep, reloj))
                    {
                        AssertLanza<AutorizacionException>(() => svc.RegistrarCargaContingencia(10, ini.AddHours(1), ini, fin, "Hoja de contingencia 1"));
                    }
                    if (Autorizacion.TienePermiso(RolOperador.Recepcion, PermisoOperacion.CargarAsistenciaContingencia) ||
                        !Autorizacion.TienePermiso(RolOperador.Admin, PermisoOperacion.CargarAsistenciaContingencia))
                        throw new Exception("La carga de contingencia debe ser solo de administración.");

                    OperadorAutenticado opAdminMem = new OperadorAutenticado(1L, "admin.mem", "Admin Memoria", RolOperador.Admin, reloj);
                    Autorizacion.ConfigurarValidadorOperador(id => id == 1L
                        ? new OperadorResumen(id, "admin.mem", "Admin Memoria", RolOperador.Admin, true, false, reloj)
                        : new OperadorResumen(id, "recep.mem", "Recepcion Memoria", RolOperador.Recepcion, true, false, reloj));
                    using (SesionOperador.UsarContextoTemporal(opAdminMem, reloj))
                    {
                        AssertLanza<ArgumentException>(() => svc.RegistrarCargaContingencia(10, ini.AddHours(1), fin, ini, "Hoja de contingencia 1"));
                        AssertLanza<ArgumentException>(() => svc.RegistrarCargaContingencia(10, ini.AddHours(1), ini, ini.AddDays(8), "Hoja de contingencia 1"));
                        AssertLanza<ArgumentException>(() => svc.RegistrarCargaContingencia(10, ini.AddMinutes(-1), ini, fin, "Hoja de contingencia 1"));
                        AssertLanza<ArgumentException>(() => svc.RegistrarCargaContingencia(10, fin.AddMinutes(1), ini, fin, "Hoja de contingencia 1"));
                        AssertLanza<ArgumentException>(() => svc.RegistrarCargaContingencia(10, ini.AddHours(1), ini, fin, "hoja"));
                        if (repo.Llamadas != 0) throw new Exception("El repositorio fue invocado con datos de contingencia inválidos.");

                        svc.RegistrarCargaContingencia(10, new DateTime(2026, 7, 4, 9, 0, 45), ini, fin, "Hoja de contingencia 1, línea 3");
                        SolicitudAsistencia u = repo.Ultima;
                        if (u.Origen != OrigenAsistencia.Contingencia || u.FechaHoraDeclarada != new DateTime(2026, 7, 4, 9, 0, 0) ||
                            u.InicioCaida != ini || u.FinCaida != fin || u.Operador.Id != 1L || u.Motivo != "Hoja de contingencia 1, línea 3" ||
                            u.FechaUtcDeclarada != new DateTime(2026, 7, 4, 16, 0, 0) || u.InicioCaidaUtc != new DateTime(2026, 7, 4, 15, 0, 0) || u.FinCaidaUtc != new DateTime(2026, 7, 4, 19, 0, 0))
                            throw new Exception("Solicitud de contingencia incorrecta (UTC " + u.FechaUtcDeclarada + ").");
                    }
                    Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "recep.mem", "Recepcion Memoria", RolOperador.Recepcion, true, false, reloj));
                });

                Ejecutar(resultados, "Contingencia: sin ZonaHorariaGimnasio se rechaza con mensaje claro antes de SQL", () =>
                {
                    RepositorioFalso repo = new RepositorioFalso { Comportamiento = s => { throw new Exception("No debía llamarse."); } };
                    ServicioAsistencia sinZona = new ServicioAsistencia(repo, TimeSpan.FromMinutes(5));
                    OperadorAutenticado opAdminMem = new OperadorAutenticado(1L, "admin.mem", "Admin Memoria", RolOperador.Admin, reloj);
                    Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "admin.mem", "Admin Memoria", RolOperador.Admin, true, false, reloj));
                    try
                    {
                        using (SesionOperador.UsarContextoTemporal(opAdminMem, reloj))
                        {
                            try
                            {
                                sinZona.RegistrarCargaContingencia(10, new DateTime(2026, 7, 4, 9, 0, 0), new DateTime(2026, 7, 4, 8, 0, 0), new DateTime(2026, 7, 4, 12, 0, 0), "Hoja de contingencia 1");
                                throw new Exception("Sin zona no se rechazó la carga.");
                            }
                            catch (InvalidOperationException ex)
                            {
                                if (!ex.Message.Contains("ZonaHorariaGimnasio")) throw new Exception("Mensaje poco claro: " + ex.Message);
                            }
                        }
                        if (repo.Llamadas != 0) throw new Exception("Sin zona se llegó al repositorio.");
                    }
                    finally
                    {
                        Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "recep.mem", "Recepcion Memoria", RolOperador.Recepcion, true, false, reloj));
                    }
                });

                Ejecutar(resultados, "Cambio de horario: la hora de la hoja usa la regla de la zona en esa fecha; inexistente se rechaza; repetida exige desambiguar", () =>
                {
                    TimeZoneInfo pst = TimeZoneInfo.FindSystemTimeZoneById("Pacific Standard Time");
                    // Regla de cada fecha, no el desfase actual: invierno -8 h, verano -7 h.
                    if (ServicioAsistencia.ConvertirHoraGimnasioAUtc(new DateTime(2026, 1, 15, 10, 0, 0), pst, DesambiguacionHora.NoIndicada) != new DateTime(2026, 1, 15, 18, 0, 0) ||
                        ServicioAsistencia.ConvertirHoraGimnasioAUtc(new DateTime(2026, 7, 15, 10, 0, 0), pst, DesambiguacionHora.NoIndicada) != new DateTime(2026, 7, 15, 17, 0, 0))
                        throw new Exception("La conversión no usó la regla de la zona de cada fecha.");
                    // 2026-03-08 02:30 no existe (02:00 -> 03:00).
                    AssertLanza<ArgumentException>(() => ServicioAsistencia.ConvertirHoraGimnasioAUtc(new DateTime(2026, 3, 8, 2, 30, 0), pst, DesambiguacionHora.PrimeraOcurrencia));
                    // 2026-11-01 01:30 ocurre dos veces (02:00 -> 01:00).
                    DateTime ambigua = new DateTime(2026, 11, 1, 1, 30, 0);
                    AssertLanza<ArgumentException>(() => ServicioAsistencia.ConvertirHoraGimnasioAUtc(ambigua, pst, DesambiguacionHora.NoIndicada));
                    DateTime primera = ServicioAsistencia.ConvertirHoraGimnasioAUtc(ambigua, pst, DesambiguacionHora.PrimeraOcurrencia);
                    DateTime segunda = ServicioAsistencia.ConvertirHoraGimnasioAUtc(ambigua, pst, DesambiguacionHora.SegundaOcurrencia);
                    if (primera != new DateTime(2026, 11, 1, 8, 30, 0) || segunda != new DateTime(2026, 11, 1, 9, 30, 0) || primera.Kind != DateTimeKind.Utc)
                        throw new Exception("Desambiguación incorrecta: " + primera + " / " + segunda);

                    // A través del servicio: la hora ambigua sin desambiguar se rechaza antes del repositorio; con ella se envía el UTC correcto.
                    RepositorioFalso repo = new RepositorioFalso { Comportamiento = s => new ResultadoAcceso { Decision = DecisionAcceso.Evaluar(Socio(null, new DateTime(2026, 12, 1)), s.FechaHoraDeclarada.Value), Origen = s.Origen, AsistenciaRegistrada = true } };
                    ServicioAsistencia svc = new ServicioAsistencia(repo, TimeSpan.FromMinutes(5), pst);
                    OperadorAutenticado opAdminMem = new OperadorAutenticado(1L, "admin.mem", "Admin Memoria", RolOperador.Admin, reloj);
                    Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "admin.mem", "Admin Memoria", RolOperador.Admin, true, false, reloj));
                    try
                    {
                        using (SesionOperador.UsarContextoTemporal(opAdminMem, reloj))
                        {
                            DateTime ini = new DateTime(2026, 11, 1, 0, 0, 0), fin = new DateTime(2026, 11, 1, 4, 0, 0);
                            AssertLanza<ArgumentException>(() => svc.RegistrarCargaContingencia(10, ambigua, ini, fin, "Hoja de contingencia 4"));
                            AssertLanza<ArgumentException>(() => svc.RegistrarCargaContingencia(10, new DateTime(2026, 3, 8, 2, 30, 0), new DateTime(2026, 3, 8, 0, 0, 0), new DateTime(2026, 3, 8, 5, 0, 0), "Hoja de contingencia 5"));
                            if (repo.Llamadas != 0) throw new Exception("Una hora ambigua/inexistente llegó al repositorio.");
                            svc.RegistrarCargaContingencia(10, ambigua, ini, fin, "Hoja de contingencia 4", DesambiguacionHora.SegundaOcurrencia);
                            // Límites con la interpretación más amplia: 00:00 PDT = 07:00Z; 04:00 PST = 12:00Z.
                            if (repo.Ultima.FechaUtcDeclarada != segunda || repo.Ultima.InicioCaidaUtc != new DateTime(2026, 11, 1, 7, 0, 0) || repo.Ultima.FinCaidaUtc != new DateTime(2026, 11, 1, 12, 0, 0))
                                throw new Exception("UTC enviado al repositorio incorrecto: " + repo.Ultima.FechaUtcDeclarada + " " + repo.Ultima.InicioCaidaUtc + " " + repo.Ultima.FinCaidaUtc);
                        }
                    }
                    finally
                    {
                        Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "recep.mem", "Recepcion Memoria", RolOperador.Recepcion, true, false, reloj));
                    }
                });

                Ejecutar(resultados, "UI: una lectura sin coincidencia tras una pendiente invalida el resultado tardío de Ana y muestra «no identificado»", () =>
                {
                    CoordinadorSolicitudesAcceso coord = new CoordinadorSolicitudesAcceso();
                    List<string> panel = new List<string>();
                    long sAna = coord.Iniciar();                                  // huella de Ana: consulta SQL en curso
                    long sSinCoincidencia = coord.Iniciar();                      // otra persona: huella sin coincidencia
                    DecisionAcceso noId = DecisionAcceso.CrearNoIdentificado("La huella no coincide con ningún socio registrado.");
                    if (!coord.PublicarSiVigente(sSinCoincidencia, () => panel.Add(noId.EtiquetaEstado)))
                        throw new Exception("La lectura sin coincidencia no se publicó.");
                    bool anaPublicada = coord.PublicarSiVigente(sAna, () => panel.Add("ADMITIR"));
                    if (anaPublicada || panel.Count != 1 || panel[0] != "NO ADMITIR: no identificado")
                        throw new Exception("El resultado tardío de Ana se pintó con otra persona delante: " + string.Join(" | ", panel));
                    if (noId.PuedeAdmitir || noId.Estado != EstadoDecisionAcceso.NoIdentificado || !noId.AccionSugerida.StartsWith("No admitir"))
                        throw new Exception("La decisión «no identificado» no es de no admisión.");
                });

                Ejecutar(resultados, "UI (#136): fallo o desconexión del lector indica reconectarlo y ofrece entrada manual sin pedir volver a colocar el dedo", () =>
                {
                    foreach (string motivo in new[] { "El lector biométrico fue desconectado o presentó una falla de hardware.", "Código interno 0x1F", null })
                    {
                        DecisionAcceso fallo = DecisionAcceso.CrearFalloLector(motivo);
                        if (fallo.PuedeAdmitir || fallo.IdMiembro.HasValue || fallo.Estado != EstadoDecisionAcceso.NoIdentificado || fallo.EtiquetaEstado != "NO ADMITIR: no identificado")
                            throw new Exception("Estado inesperado para fallo del lector: " + fallo.Estado + " / " + fallo.EtiquetaEstado);
                        string accion = fallo.AccionSugerida ?? string.Empty;
                        if (!accion.StartsWith("No admitir.", StringComparison.Ordinal) ||
                            accion.IndexOf("reconectar", StringComparison.OrdinalIgnoreCase) < 0 ||
                            accion.IndexOf("entrada manual", StringComparison.OrdinalIgnoreCase) < 0 ||
                            accion.IndexOf("dedo", StringComparison.OrdinalIgnoreCase) >= 0)
                            throw new Exception("Siguiente paso incorrecto para fallo del lector: " + accion);
                        if (fallo.Motivo.IndexOf("Huella no reconocida", StringComparison.OrdinalIgnoreCase) >= 0)
                            throw new Exception("El motivo atribuyó un fallo de hardware a huella no reconocida: " + fallo.Motivo);
                    }

                    DecisionAcceso huellaNoReconocida = DecisionAcceso.CrearNoIdentificado("El lector no devolvió la captura.");
                    if (huellaNoReconocida.PuedeAdmitir ||
                        huellaNoReconocida.AccionSugerida.IndexOf("dedo", StringComparison.OrdinalIgnoreCase) < 0 ||
                        huellaNoReconocida.AccionSugerida.IndexOf("entrada manual", StringComparison.OrdinalIgnoreCase) < 0 ||
                        huellaNoReconocida.AccionSugerida.IndexOf("reconectar", StringComparison.OrdinalIgnoreCase) >= 0)
                        throw new Exception("Una lectura no reconocida cambió de acción sugerida por contener texto del lector: " + huellaNoReconocida.AccionSugerida);
                });

                Ejecutar(resultados, "UI: la carga histórica se describe en neutro (registrada / a revisar / ya registrada / no registrada), nunca ADMITIR", () =>
                {
                    DateTime h = new DateTime(2026, 7, 4, 9, 0, 0);
                    DecisionAcceso admitida = DecisionAcceso.Evaluar(Socio(null, new DateTime(2026, 8, 1)), h);
                    DecisionAcceso pendiente = DecisionAcceso.Evaluar(Socio(new DateTime(2026, 7, 10), new DateTime(2026, 8, 10)), h);
                    var casos = new[]
                    {
                        new { R = new ResultadoAcceso { Decision = admitida, AsistenciaRegistrada = true, FechaHoraServidor = h }, Titulo = "Entrada histórica registrada", Accion = false },
                        new { R = new ResultadoAcceso { Decision = pendiente, AsistenciaRegistrada = true, RequiereRevision = true, FechaHoraServidor = h }, Titulo = "Entrada histórica registrada (a revisar)", Accion = false },
                        new { R = new ResultadoAcceso { Decision = admitida, YaRegistradaEnVentana = true, FechaHoraServidor = h }, Titulo = "Entrada histórica ya registrada (no se duplica)", Accion = false },
                        new { R = new ResultadoAcceso { Decision = DecisionAcceso.Evaluar(new DatosSocioAcceso { IdMiembro = 9, Existe = false }, h) }, Titulo = "Entrada histórica no registrada", Accion = true },
                        new { R = ResultadoAcceso.NoDisponible(9, OrigenAsistencia.Contingencia, new TimeoutException("x")), Titulo = "Entrada histórica no cargada: datos no disponibles", Accion = true }
                    };
                    foreach (var c in casos)
                    {
                        PresentacionCargaHistorica p = PresentacionCargaHistorica.Describir(c.R);
                        string texto = p.Titulo + " " + p.Detalle;
                        if (p.Titulo != c.Titulo || p.RequiereAccion != c.Accion)
                            throw new Exception("Presentación inesperada: " + p.Titulo + " (acción=" + p.RequiereAccion + ")");
                        if (texto.Contains("ADMITIR") || texto.Contains("Permitir el paso"))
                            throw new Exception("La carga histórica muestra una orden de admisión: " + texto);
                    }
                });

                Ejecutar(resultados, "Vigencia histórica: el historial de pagos cubre una fecha anterior a la renovación", () =>
                {
                    List<PagoVigenciaHistorico> pagos = new List<PagoVigenciaHistorico>
                    {
                        new PagoVigenciaHistorico { Fecha = new DateTime(2026, 9, 10), Duracion = 1, UnidadDuracion = "Meses" },   // renovación tras vencer
                        new PagoVigenciaHistorico { Fecha = new DateTime(2026, 6, 1), Duracion = 1, UnidadDuracion = "Meses" },    // 01/06 - 01/07
                        new PagoVigenciaHistorico { Fecha = new DateTime(2026, 6, 25), Duracion = 15, UnidadDuracion = "Días" }    // anticipada: hasta 16/07
                    };
                    DateTime i, f;
                    if (!VigenciaHistorica.CubreFecha(pagos, new DateTime(2026, 7, 10, 9, 0, 0), out i, out f) || f != new DateTime(2026, 7, 16))
                        throw new Exception("No se reconoció la vigencia anticipada del 10/07 (fin=" + f + ").");
                    if (VigenciaHistorica.CubreFecha(pagos, new DateTime(2026, 8, 1), out i, out f))
                        throw new Exception("Una fecha sin plan (01/08) se dio por cubierta.");
                    if (!VigenciaHistorica.CubreFecha(pagos, new DateTime(2026, 9, 20), out i, out f) || i != new DateTime(2026, 9, 10))
                        throw new Exception("No se reconoció el periodo de la renovación.");
                    if (VigenciaHistorica.CubreFecha(null, new DateTime(2026, 7, 10), out i, out f) || VigenciaHistorica.CubreFecha(new List<PagoVigenciaHistorico>(), new DateTime(2026, 7, 10), out i, out f))
                        throw new Exception("Sin pagos no puede haber vigencia histórica.");
                });

                Ejecutar(resultados, "Vigencia histórica (#39): se reconstruye en el orden real de aplicación (id); un pago fechado antes pero registrado después deja la fecha «a revisar»", () =>
                {
                    DateTime i, f;
                    // Orden real: id 1 cobrado el 10/09 (10/09 - 10/10); id 2, registrado después pero fechado el 01/06.
                    // Por fecha parecería que el 15/06 estaba cubierto (01/06 - 01/07), pero esa vigencia nunca se aplicó:
                    // al registrarse, el pago del 01/06 extendió el periodo vigente (10/09 - 10/11).
                    List<PagoVigenciaHistorico> desordenados = new List<PagoVigenciaHistorico>
                    {
                        new PagoVigenciaHistorico { Id = 2, Fecha = new DateTime(2026, 6, 1), Duracion = 1, UnidadDuracion = "Meses" },
                        new PagoVigenciaHistorico { Id = 1, Fecha = new DateTime(2026, 9, 10), Duracion = 1, UnidadDuracion = "Meses" }
                    };
                    ResultadoVigenciaHistorica r = VigenciaHistorica.Evaluar(desordenados, new DateTime(2026, 6, 15, 10, 0, 0), out i, out f);
                    if (r != ResultadoVigenciaHistorica.Inconsistente)
                        throw new Exception("Un pago fechado antes pero registrado después no se marcó inconsistente: " + r + " (" + i + " - " + f + ").");
                    if (VigenciaHistorica.CubreFecha(desordenados, new DateTime(2026, 6, 15, 10, 0, 0), out i, out f))
                        throw new Exception("CubreFecha confirmó una vigencia que nunca se aplicó.");

                    // Mismo historial en orden de aplicación coherente: sí cubre.
                    List<PagoVigenciaHistorico> ordenados = new List<PagoVigenciaHistorico>
                    {
                        new PagoVigenciaHistorico { Id = 2, Fecha = new DateTime(2026, 9, 10), Duracion = 1, UnidadDuracion = "Meses" },
                        new PagoVigenciaHistorico { Id = 1, Fecha = new DateTime(2026, 6, 1), Duracion = 1, UnidadDuracion = "Meses" }
                    };
                    if (VigenciaHistorica.Evaluar(ordenados, new DateTime(2026, 6, 15), out i, out f) != ResultadoVigenciaHistorica.Cubre || i != new DateTime(2026, 6, 1))
                        throw new Exception("El historial coherente no cubrió el 15/06.");
                });

                Ejecutar(resultados, "Vigencia histórica (#135): dos cobros del mismo día, el primero con hora y el segundo a las 00:00, no son inconsistentes", () =>
                {
                    DateTime i, f;
                    List<PagoVigenciaHistorico> mismoDia = new List<PagoVigenciaHistorico>
                    {
                        new PagoVigenciaHistorico { Id = 1, Fecha = new DateTime(2026, 6, 1, 17, 30, 0), Duracion = 1, UnidadDuracion = "Meses" },
                        new PagoVigenciaHistorico { Id = 2, Fecha = new DateTime(2026, 6, 1), Duracion = 1, UnidadDuracion = "Meses" }
                    };
                    ResultadoVigenciaHistorica r = VigenciaHistorica.Evaluar(mismoDia, new DateTime(2026, 7, 15), out i, out f);
                    if (r != ResultadoVigenciaHistorica.Cubre || i.Date != new DateTime(2026, 6, 1) || f.Date != new DateTime(2026, 8, 1))
                        throw new Exception("Dos cobros del mismo día no cubrieron el 15/07: " + r + " (" + i + " - " + f + ").");

                    // Un día anterior sigue siendo inconsistente, aunque la diferencia sea de minutos.
                    mismoDia[1].Fecha = new DateTime(2026, 5, 31, 23, 59, 0);
                    r = VigenciaHistorica.Evaluar(mismoDia, new DateTime(2026, 6, 15), out i, out f);
                    if (r != ResultadoVigenciaHistorica.Inconsistente)
                        throw new Exception("Un cobro fechado el día anterior no se marcó inconsistente: " + r + ".");
                });

                Ejecutar(resultados, "Cambio de horario (#39): caída de la 1.ª 01:50 a la 2.ª 01:10 se valida en UTC tras convertir con la ocurrencia indicada", () =>
                {
                    TimeZoneInfo pst = TimeZoneInfo.FindSystemTimeZoneById("Pacific Standard Time");
                    RepositorioFalso repo = new RepositorioFalso { Comportamiento = s => new ResultadoAcceso { Decision = DecisionAcceso.Evaluar(Socio(null, new DateTime(2026, 12, 1)), s.FechaHoraDeclarada.Value), Origen = s.Origen, AsistenciaRegistrada = true } };
                    ServicioAsistencia svc = new ServicioAsistencia(repo, TimeSpan.FromMinutes(5), pst);
                    OperadorAutenticado opAdminMem = new OperadorAutenticado(1L, "admin.mem", "Admin Memoria", RolOperador.Admin, reloj);
                    Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "admin.mem", "Admin Memoria", RolOperador.Admin, true, false, reloj));
                    try
                    {
                        using (SesionOperador.UsarContextoTemporal(opAdminMem, reloj))
                        {
                            // 2026-11-01: 01:50 PDT (1.ª) = 08:50Z; 01:10 PST (2.ª) = 09:10Z. En hora local 01:10 < 01:50, en UTC es posterior.
                            DateTime ini = new DateTime(2026, 11, 1, 1, 50, 0), fin = new DateTime(2026, 11, 1, 1, 10, 0);
                            svc.RegistrarCargaContingencia(10, new DateTime(2026, 11, 1, 1, 5, 0), ini, fin, "Hoja de contingencia 8, línea 1",
                                DesambiguacionHora.SegundaOcurrencia, DesambiguacionHora.PrimeraOcurrencia, DesambiguacionHora.SegundaOcurrencia);
                            SolicitudAsistencia u = repo.Ultima;
                            if (u == null || u.InicioCaidaUtc != new DateTime(2026, 11, 1, 8, 50, 0) || u.FinCaidaUtc != new DateTime(2026, 11, 1, 9, 10, 0) || u.FechaUtcDeclarada != new DateTime(2026, 11, 1, 9, 5, 0))
                                throw new Exception("La caída válida durante el atraso del reloj no llegó con los UTC correctos.");
                            // Por defecto (interpretación más amplia de los extremos) también es válida.
                            svc.RegistrarCargaContingencia(10, new DateTime(2026, 11, 1, 1, 55, 0), ini, fin, "Hoja de contingencia 8, línea 2", DesambiguacionHora.PrimeraOcurrencia);
                            if (repo.Llamadas != 2) throw new Exception("La carga con los extremos por defecto no llegó al repositorio.");
                            // Al revés (de la 2.ª 01:10 a la 1.ª 01:50) el fin es anterior en UTC: se rechaza.
                            AssertLanza<ArgumentException>(() => svc.RegistrarCargaContingencia(10, new DateTime(2026, 11, 1, 1, 30, 0), fin, ini, "Hoja de contingencia 8, línea 3",
                                DesambiguacionHora.PrimeraOcurrencia, DesambiguacionHora.SegundaOcurrencia, DesambiguacionHora.PrimeraOcurrencia));
                            if (repo.Llamadas != 2) throw new Exception("Una caída con fin anterior al inicio en UTC llegó al repositorio.");
                        }
                    }
                    finally
                    {
                        Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "recep.mem", "Recepcion Memoria", RolOperador.Recepcion, true, false, reloj));
                    }
                });

                Ejecutar(resultados, "Cambio de horario (#39 menor): fin de caída en la 1.ª 01:20 cargado en la 2.ª 01:15 (09:15Z) se acepta al elegir 1.ª ocurrencia del fin", () =>
                {
                    TimeZoneInfo pst = TimeZoneInfo.FindSystemTimeZoneById("Pacific Standard Time");
                    // 2026-11-01 en Pacífico (atraso 02:00->01:00): 1.ª 01:20 = 08:20Z (PDT); 2.ª 01:15 = 09:15Z (PST); 2.ª 01:20 = 09:20Z (futura respecto a 09:15Z).
                    DateTime ahoraSegunda0115Utc = new DateTime(2026, 11, 1, 9, 15, 0, DateTimeKind.Utc);
                    RepositorioFalso repo = new RepositorioFalso
                    {
                        Comportamiento = s =>
                        {
                            Asistencia_conexion.ValidarContingenciaContraServidor(s, ahoraSegunda0115Utc);
                            return new ResultadoAcceso { Decision = DecisionAcceso.Evaluar(Socio(null, new DateTime(2026, 12, 1)), s.FechaHoraDeclarada.Value), Origen = s.Origen, AsistenciaRegistrada = true };
                        }
                    };
                    ServicioAsistencia svc = new ServicioAsistencia(repo, TimeSpan.FromMinutes(5), pst);
                    OperadorAutenticado opAdminMem = new OperadorAutenticado(1L, "admin.mem", "Admin Memoria", RolOperador.Admin, reloj);
                    Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "admin.mem", "Admin Memoria", RolOperador.Admin, true, false, reloj));
                    try
                    {
                        using (SesionOperador.UsarContextoTemporal(opAdminMem, reloj))
                        {
                            DateTime inicio = new DateTime(2026, 11, 1, 0, 30, 0);
                            DateTime entrada = new DateTime(2026, 11, 1, 1, 5, 0);
                            DateTime fin = new DateTime(2026, 11, 1, 1, 20, 0);

                            // Sin elegir la 1.ª ocurrencia del fin (por defecto 2.ª = 09:20Z), se rechaza como fin futuro frente a 09:15Z.
                            try
                            {
                                svc.RegistrarCargaContingencia(10, entrada, inicio, fin, "Hoja DST fin por defecto", DesambiguacionHora.PrimeraOcurrencia);
                                throw new Exception("El fin por defecto (2.ª 01:20 = 09:20Z) se aceptó a las 09:15Z.");
                            }
                            catch (ArgumentException ex)
                            {
                                if (ex.ParamName != "finCaida") throw new Exception("ParamName inesperado: " + ex.ParamName);
                            }

                            // Al indicar PrimeraOcurrencia para el fin (1.ª 01:20 = 08:20Z <= 09:15Z), se acepta con UTC exactos.
                            ResultadoAcceso ok = svc.RegistrarCargaContingencia(
                                10,
                                entrada,
                                inicio,
                                fin,
                                "Hoja DST fin 1ra 01:20",
                                DesambiguacionHora.PrimeraOcurrencia,
                                DesambiguacionHora.PrimeraOcurrencia,
                                DesambiguacionHora.PrimeraOcurrencia);
                            if (!ok.AsistenciaRegistrada || repo.Ultima == null ||
                                repo.Ultima.InicioCaidaUtc != new DateTime(2026, 11, 1, 7, 30, 0, DateTimeKind.Utc) ||
                                repo.Ultima.FechaUtcDeclarada != new DateTime(2026, 11, 1, 8, 5, 0, DateTimeKind.Utc) ||
                                repo.Ultima.FinCaidaUtc != new DateTime(2026, 11, 1, 8, 20, 0, DateTimeKind.Utc))
                            {
                                throw new Exception("No se aceptó el fin en la 1.ª 01:20 cargado en la 2.ª 01:15 con los UTC esperados.");
                            }
                        }
                    }
                    finally
                    {
                        Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "recep.mem", "Recepcion Memoria", RolOperador.Recepcion, true, false, reloj));
                    }
                });

                Ejecutar(resultados, "Vigencia histórica (#39 R1): excluye asientos de RegistrarPagoHistorial (AplicaVigencia=false) y marca indeterminados (null) «a revisar»", () =>
                {
                    DateTime i, f;
                    List<PagoVigenciaHistorico> soloHistorial = new List<PagoVigenciaHistorico>
                    {
                        new PagoVigenciaHistorico { Id = 1, Fecha = new DateTime(2026, 6, 1), Duracion = 1, UnidadDuracion = "Meses", AplicaVigencia = false }
                    };
                    if (VigenciaHistorica.Evaluar(soloHistorial, new DateTime(2026, 6, 15), out i, out f) != ResultadoVigenciaHistorica.NoCubre)
                        throw new Exception("Un asiento de RegistrarPagoHistorial (AplicaVigencia=false) no fue excluido.");

                    List<PagoVigenciaHistorico> indeterminado = new List<PagoVigenciaHistorico>
                    {
                        new PagoVigenciaHistorico { Id = 1, Fecha = new DateTime(2026, 6, 1), Duracion = 1, UnidadDuracion = "Meses", AplicaVigencia = null }
                    };
                    if (VigenciaHistorica.Evaluar(indeterminado, new DateTime(2026, 6, 15), out i, out f) != ResultadoVigenciaHistorica.Inconsistente)
                        throw new Exception("Un pago legado de origen indeterminado (AplicaVigencia=null) no quedó «a revisar».");

                    // Pago aplicado real + asiento solo histórico en medio: solo cuenta el aplicado.
                    List<PagoVigenciaHistorico> mixto = new List<PagoVigenciaHistorico>
                    {
                        new PagoVigenciaHistorico { Id = 1, Fecha = new DateTime(2026, 6, 1), Duracion = 1, UnidadDuracion = "Meses", AplicaVigencia = true },
                        new PagoVigenciaHistorico { Id = 2, Fecha = new DateTime(2026, 7, 5), Duracion = 1, UnidadDuracion = "Meses", AplicaVigencia = false }
                    };
                    if (VigenciaHistorica.Evaluar(mixto, new DateTime(2026, 6, 15), out i, out f) != ResultadoVigenciaHistorica.Cubre)
                        throw new Exception("El pago aplicado real no cubrió el 15/06.");
                    if (VigenciaHistorica.Evaluar(mixto, new DateTime(2026, 7, 15), out i, out f) != ResultadoVigenciaHistorica.NoCubre)
                        throw new Exception("El asiento histórico del 05/07 confirmó falsamente el 15/07.");
                });

                Ejecutar(resultados, "Seguridad red (#39 R1): ValidadorConexionSql rechaza red sin TLS verificado y permite local/LocalDB sin TLS", () =>
                {
                    string[] remotasInseguras = new[]
                    {
                        "Data Source=192.168.1.50,1433;Initial Catalog=SistemaGimnasio;User ID=u;Encrypt=False;TrustServerCertificate=True",
                        "Data Source=sql-gimnasio.local,1433;Initial Catalog=SistemaGimnasio;User ID=u;Encrypt=True;TrustServerCertificate=True",
                        "Data Source=tcp:10.0.0.5,1433;Initial Catalog=SistemaGimnasio;User ID=u"
                    };
                    foreach (string cs in remotasInseguras)
                    {
                        AssertLanza<InvalidOperationException>(() => ValidadorConexionSql.ExigirCifradoSiEsRed(cs));
                        AssertLanza<InvalidOperationException>(() => new Operadores_conexion(cs));
                        AssertLanza<InvalidOperationException>(() => new Asistencia_conexion(cs));
                        AssertLanza<InvalidOperationException>(() => new Miembro_Conexion(cs));
                    }

                    ValidadorConexionSql.ExigirCifradoSiEsRed("Data Source=sql-gimnasio.local,1433;Initial Catalog=SistemaGimnasio;User ID=u;Encrypt=True;TrustServerCertificate=False");
                    foreach (string localCs in new[]
                    {
                        "Data Source=.\\SQLEXPRESS01;Initial Catalog=SistemaGimnasio;Integrated Security=True",
                        "Data Source=(localdb)\\MSSQLLocalDB;Initial Catalog=SistemaGimnasio;Integrated Security=True",
                        "Server=127.0.0.1,1433;Database=SistemaGimnasio;Integrated Security=True",
                        "Server=localhost;Database=SistemaGimnasio;Integrated Security=True",
                        "Server=[::1],1433;Database=SistemaGimnasio;Integrated Security=True",
                        "Data Source=lpc:SQLHOST;Initial Catalog=SistemaGimnasio;Integrated Security=True"
                    })
                    {
                        ValidadorConexionSql.ExigirCifradoSiEsRed(localCs);
                    }
                });

                Ejecutar(resultados, "Sesión (#39 R1): revocación síncrona con timeout corto, persistencia solo de SHA-256 ante fallo y reintento tras reinicio", () =>
                {
                    string archivoTmp = Path.Combine(Path.GetTempPath(), "revocar_test_" + Guid.NewGuid().ToString("N") + ".txt");
                    TimeSpan timeoutPrevio = SesionOperador.TimeoutRevocacionServidor;
                    string rutaPrevia = SesionOperador.RutaArchivoPendientesRevocacion;
                    Action<byte[]> cerrPrev = SesionOperador.CerradorSesionServidor;
                    Action<byte[]> cerrHashPrev = SesionOperador.CerradorHashSesionServidor;
                    try
                    {
                        SesionOperador.RutaArchivoPendientesRevocacion = archivoTmp;
                        SesionOperador.LimpiarPendientesRevocacionEnMemoriaYDisco();
                        SesionOperador.TimeoutRevocacionServidor = TimeSpan.FromMilliseconds(200);

                        byte[] tokOk = new byte[32];
                        byte[] tokFail = new byte[32];
                        byte[] tokTimeout = new byte[32];
                        for (int k = 0; k < 32; k++) { tokOk[k] = (byte)(k + 1); tokFail[k] = (byte)(k + 40); tokTimeout[k] = (byte)(k + 90); }

                        // 1) Revocación síncrona: al volver de Cerrar() ya se invocó y completó.
                        int invocacionesSync = 0;
                        SesionOperador.CerradorSesionServidor = t => { Thread.Sleep(30); Interlocked.Increment(ref invocacionesSync); };
                        SesionOperador.Iniciar(new OperadorAutenticado(1L, "admin.mem", "Admin", RolOperador.Admin, reloj, false, tokOk), reloj);
                        SesionOperador.Cerrar();
                        if (invocacionesSync != 1 || SesionOperador.ContarPendientesRevocacion() != 0)
                            throw new Exception("La revocación síncrona no completó antes de regresar de Cerrar().");

                        // 2) Fallo de red + timeout corto: persiste solo SHA-256 (nunca token en claro) y sobrevive reinicio.
                        SesionOperador.CerradorSesionServidor = t => { throw new IOException("SQL caído"); };
                        SesionOperador.Iniciar(new OperadorAutenticado(1L, "admin.mem", "Admin", RolOperador.Admin, reloj, false, tokFail), reloj);
                        SesionOperador.Cerrar();

                        SesionOperador.CerradorSesionServidor = t => { Thread.Sleep(2000); };
                        SesionOperador.Iniciar(new OperadorAutenticado(1L, "admin.mem", "Admin", RolOperador.Admin, reloj, false, tokTimeout), reloj);
                        DateTime antes = DateTime.UtcNow;
                        SesionOperador.Cerrar();
                        if ((DateTime.UtcNow - antes).TotalMilliseconds > 1500)
                            throw new Exception("Cerrar() no respetó el timeout corto de revocación.");

                        if (!File.Exists(archivoTmp))
                            throw new Exception("No se persistieron los tokens pendientes en disco.");
                        string contenido = File.ReadAllText(archivoTmp);
                        string tokenFailHex = BitConverter.ToString(tokFail).Replace("-", "");
                        if (contenido.IndexOf(tokenFailHex, StringComparison.OrdinalIgnoreCase) >= 0)
                            throw new Exception("El archivo en disco contiene el token en claro en lugar de su SHA-256.");

                        // Simular reinicio limpiando solo memoria: al reintentar debe revocar ambos hashes desde disco.
                        SesionOperador.LimpiarSoloMemoriaPendientesParaPruebas();
                        List<string> hashesRevocados = new List<string>();
                        int rev = SesionOperador.ReintentarRevocacionesPendientes(h => hashesRevocados.Add(BitConverter.ToString(h).Replace("-", "")));
                        if (rev != 2 || hashesRevocados.Count != 2 || SesionOperador.ContarPendientesRevocacion() != 0 || File.Exists(archivoTmp))
                            throw new Exception("Reintento tras reinicio: rev=" + rev + ", pendientes=" + SesionOperador.ContarPendientesRevocacion());
                    }
                    finally
                    {
                        SesionOperador.LimpiarPendientesRevocacionEnMemoriaYDisco();
                        SesionOperador.RutaArchivoPendientesRevocacion = rutaPrevia;
                        SesionOperador.TimeoutRevocacionServidor = timeoutPrevio;
                        SesionOperador.CerradorSesionServidor = cerrPrev;
                        SesionOperador.CerradorHashSesionServidor = cerrHashPrev;
                    }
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

                Ejecutar(resultados, "Sesión (#47/#64): ValidarSinRenovar (huella) usa verificación sin renovar y nunca llama a RenovadorSesionServidor ni con intervalo vencido; si el servidor rechaza bloquea con MotivoFinServidor; Exigir (manual) sí renueva", () =>
                {
                    Func<byte[], bool> renovadorPrevio = SesionOperador.RenovadorSesionServidor;
                    Func<byte[], bool> verificadorPrevio = SesionOperador.VerificadorVigenciaSesionServidor;
                    Action<byte[]> cerradorPrevio = SesionOperador.CerradorSesionServidor;
                    TimeSpan intervaloPrevio = SesionOperador.IntervaloRenovacionServidor;
                    int cierresServidor = 0;
                    int renovacionesServidor = 0;
                    int verificacionesServidor = 0;
                    try
                    {
                        SesionOperador.IntervaloRenovacionServidor = TimeSpan.FromMinutes(2);
                        SesionOperador.CerradorSesionServidor = t => Interlocked.Increment(ref cierresServidor);
                        RepositorioFalso repo = new RepositorioFalso
                        {
                            Comportamiento = s => new ResultadoAcceso { Decision = DecisionAcceso.Evaluar(Socio(null, new DateTime(2026, 8, 1)), new DateTime(2026, 7, 5)), Origen = s.Origen, AsistenciaRegistrada = true }
                        };
                        ServicioAsistencia svc = new ServicioAsistencia(repo, TimeSpan.FromMinutes(5));

                        // a1) Huella (ValidarSinRenovar) con intervalo de renovación vencido: el servidor ya no reconoce el token (verificación = false) y NUNCA llama a Renovador.
                        SesionOperador.RenovadorSesionServidor = t => { Interlocked.Increment(ref renovacionesServidor); return true; };
                        SesionOperador.VerificadorVigenciaSesionServidor = t => { Interlocked.Increment(ref verificacionesServidor); return false; };
                        DateTime relojVencidoIntervalo = reloj.AddMinutes(5);
                        SesionOperador.ConfigurarRelojUtc(() => relojVencidoIntervalo);
                        OperadorAutenticado opServidor = new OperadorAutenticado(2L, "recep.mem", "Recepcion Memoria", RolOperador.Recepcion, reloj, false, new byte[32]);
                        using (SesionOperador.UsarContextoTemporal(opServidor, reloj))
                        {
                            string msg = null;
                            try { svc.RegistrarPorHuella(10); } catch (AutorizacionException ex) { msg = ex.Message; }
                            if (msg != SesionOperador.MotivoFinServidor) throw new Exception("La huella no lanzó AutorizacionException con el motivo del servidor: " + (msg ?? "(sin excepción)"));
                            if (repo.Llamadas != 0) throw new Exception("La asistencia se registró pese a que el servidor rechazó la sesión.");
                            if (renovacionesServidor != 0) throw new Exception("ValidarSinRenovar invocó RenovadorSesionServidor (" + renovacionesServidor + ").");
                            if (verificacionesServidor != 1) throw new Exception("ValidarSinRenovar no invocó VerificadorVigenciaSesionServidor con intervalo vencido (" + verificacionesServidor + ").");
                            if (SesionOperador.Actual != null) throw new Exception("La sesión quedó abierta tras el rechazo del servidor (huella).");
                            if (SesionOperador.UltimoMotivoCierre != SesionOperador.MotivoFinServidor) throw new Exception("UltimoMotivoCierre no conservó MotivoFinServidor tras huella.");
                            if (cierresServidor != 1) throw new Exception("No se intentó cerrar la sesión en el servidor (" + cierresServidor + ").");
                            AssertLanza<AutorizacionException>(() => svc.RegistrarManual(10, "Lector sin respuesta"));
                            if (repo.Llamadas != 0) throw new Exception("La entrada manual llegó al repositorio sin sesión.");
                        }

                        // a2) Manual (Exigir): el servidor ya no reconoce el token (renovación = false) -> bloquea y no ejecuta.
                        SesionOperador.RenovadorSesionServidor = t => { Interlocked.Increment(ref renovacionesServidor); return false; };
                        OperadorAutenticado opServidorManual = new OperadorAutenticado(2L, "recep.mem", "Recepcion Memoria", RolOperador.Recepcion, reloj, false, new byte[32]);
                        using (SesionOperador.UsarContextoTemporal(opServidorManual, reloj))
                        {
                            string msgManual = null;
                            try { svc.RegistrarManual(10, "Lector sin respuesta"); } catch (AutorizacionException ex) { msgManual = ex.Message; }
                            if (msgManual != SesionOperador.MotivoFinServidor) throw new Exception("Exigir no lanzó AutorizacionException con MotivoFinServidor: " + (msgManual ?? "(sin excepción)"));
                            if (repo.Llamadas != 0) throw new Exception("La entrada manual llegó al repositorio pese a que el servidor rechazó la sesión.");
                            if (SesionOperador.Actual != null) throw new Exception("La sesión quedó abierta tras el rechazo del servidor (Exigir).");
                            if (SesionOperador.UltimoMotivoCierre != SesionOperador.MotivoFinServidor) throw new Exception("UltimoMotivoCierre no conservó MotivoFinServidor tras Exigir.");
                            if (cierresServidor != 2) throw new Exception("Exigir no intentó cerrar la sesión en el servidor (" + cierresServidor + ").");
                        }

                        // b) Fallo transitorio de la verificación sin renovar (SQL caído o tiempo agotado): no invalida la sesión y la lectura se registra sin renovar.
                        int renovacionesAntesTrans = renovacionesServidor;
                        SesionOperador.VerificadorVigenciaSesionServidor = t => { Interlocked.Increment(ref verificacionesServidor); throw new InvalidOperationException("SQL caído"); };
                        OperadorAutenticado opTransitorio = new OperadorAutenticado(2L, "recep.mem", "Recepcion Memoria", RolOperador.Recepcion, reloj, false, new byte[32]);
                        using (SesionOperador.UsarContextoTemporal(opTransitorio, reloj))
                        {
                            ResultadoAcceso r = svc.RegistrarPorHuella(10);
                            if (repo.Llamadas != 1 || !r.AsistenciaRegistrada || SesionOperador.Actual == null)
                                throw new Exception("Un fallo transitorio de la verificación bloqueó la lectura de huella.");
                            if (renovacionesServidor != renovacionesAntesTrans)
                                throw new Exception("RegistrarPorHuella llamó a RenovadorSesionServidor ante fallo transitorio.");
                        }

                        // c) Verificación aceptada con intervalo vencido: la huella NO llama a Renovador ni mueve UltimaActividadUtc (#64); la manual posterior SÍ llama a Renovador y actualiza UltimaActividadUtc.
                        int renovacionesAntesVigente = renovacionesServidor;
                        int verificacionesAntesVigente = verificacionesServidor;
                        SesionOperador.RenovadorSesionServidor = t => { Interlocked.Increment(ref renovacionesServidor); return true; };
                        SesionOperador.VerificadorVigenciaSesionServidor = t => { Interlocked.Increment(ref verificacionesServidor); return true; };
                        OperadorAutenticado opVigente = new OperadorAutenticado(2L, "recep.mem", "Recepcion Memoria", RolOperador.Recepcion, reloj, false, new byte[32]);
                        using (SesionOperador.UsarContextoTemporal(opVigente, reloj))
                        {
                            svc.RegistrarPorHuella(11);
                            if (repo.Llamadas != 2 || SesionOperador.Actual == null) throw new Exception("Con la verificación aceptada la lectura no se registró.");
                            if (verificacionesServidor != verificacionesAntesVigente + 1) throw new Exception("La huella no consultó VerificadorVigenciaSesionServidor tras vencer el intervalo.");
                            if (renovacionesServidor != renovacionesAntesVigente) throw new Exception("La huella renovó en el servidor al vencer el intervalo de renovación.");
                            if (SesionOperador.UltimaActividadUtc != reloj) throw new Exception("RegistrarPorHuella renovó UltimaActividadUtc (" + SesionOperador.UltimaActividadUtc + " != " + reloj + ").");

                            svc.RegistrarManual(11, "Lector sin respuesta");
                            if (repo.Llamadas != 3 || SesionOperador.UltimaActividadUtc != relojVencidoIntervalo) throw new Exception("RegistrarManual no renovó UltimaActividadUtc.");
                            if (renovacionesServidor != renovacionesAntesVigente + 1) throw new Exception("RegistrarManual posterior a una huella no renovó en el servidor (la huella no debe retrasar la renovación real).");
                        }
                    }
                    finally
                    {
                        SesionOperador.ConfigurarRelojUtc(() => reloj);
                        SesionOperador.RenovadorSesionServidor = renovadorPrevio;
                        SesionOperador.VerificadorVigenciaSesionServidor = verificadorPrevio;
                        SesionOperador.CerradorSesionServidor = cerradorPrevio;
                        SesionOperador.IntervaloRenovacionServidor = intervaloPrevio;
                    }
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

                Ejecutar(resultados, "Cierre (#122): al bloquear o salir, la sesión local ya está cerrada y el token revocado cuando se escribe la auditoría, que conserva operador, operación y hora", () =>
                {
                    Action<byte[]> cerradorPrevio = SesionOperador.CerradorSesionServidor;
                    try
                    {
                        foreach (bool porInactividad in new[] { false, true })
                        {
                            byte revocado = 0;
                            List<string> auditados = new List<string>();
                            Auditoria.ConfigurarRepositorio(new AuditoriaFalsa
                            {
                                AlInsertar = e => auditados.Add(e.Operacion + "|" + e.OperadorId + "|" + e.OperadorUsuario + "|" + (e.FechaUtc == reloj) + "|sesión=" + SesionOperador.EstaAutenticado + "|revocado=" + revocado)
                            });
                            byte[] token = new byte[32];
                            token[0] = 9;
                            SesionOperador.Iniciar(new OperadorAutenticado(2L, "recep.mem", "Recepcion Memoria", RolOperador.Recepcion, reloj, false, token), reloj);
                            SesionOperador.CerradorSesionServidor = t => revocado = t[0];
                            new ServicioOperadores(new Operadores_conexion(ConnSqlCaido), new ControlIntentosLogin()).CerrarSesion(porInactividad, reloj);
                            string esperado = (porInactividad ? "SESION_BLOQUEO_INACTIVIDAD" : "SESION_LOGOUT") + "|2|recep.mem|True|sesión=False|revocado=9";
                            if (string.Join(" / ", auditados) != esperado) throw new Exception("Se esperaba " + esperado + " y se obtuvo " + string.Join(" / ", auditados));
                        }
                    }
                    finally
                    {
                        SesionOperador.CerradorSesionServidor = cerradorPrevio;
                        Auditoria.RestablecerRepositorioPorDefecto();
                        SesionOperador.Cerrar();
                    }
                });

                Ejecutar(resultados, "Cierre (#125): con SQL detenido, bloquear no espera; la revocación queda pendiente si no se completa y la auditoría conserva a quien cerró aunque ya haya entrado otro", () =>
                {
                    Action<byte[]> cerradorPrevio = SesionOperador.CerradorSesionServidor;
                    string rutaPrevia = SesionOperador.RutaArchivoPendientesRevocacion;
                    string ruta = Path.Combine(Path.GetTempPath(), "gym_cierre_" + Guid.NewGuid().ToString("N") + ".txt");
                    ServicioOperadores servicio = new ServicioOperadores(new Operadores_conexion(ConnSqlCaido), new ControlIntentosLogin());
                    Func<byte, string, OperadorAutenticado> operador = (id, usuario) =>
                    {
                        byte[] token = new byte[32];
                        token[0] = id;
                        return new OperadorAutenticado(id, usuario, "Operador Memoria", RolOperador.Recepcion, reloj, false, token);
                    };
                    try
                    {
                        SesionOperador.LimpiarSoloMemoriaPendientesParaPruebas();
                        SesionOperador.RutaArchivoPendientesRevocacion = ruta;
                        foreach (bool responde in new[] { true, false })
                        {
                            using (ManualResetEventSlim sql = new ManualResetEventSlim(false))
                            {
                                byte revocado = 0;
                                List<string> auditados = new List<string>();
                                Auditoria.ConfigurarRepositorio(new AuditoriaFalsa
                                {
                                    AlInsertar = e => auditados.Add(e.Operacion + "|" + e.OperadorId + "|" + e.OperadorUsuario + "|" + (e.FechaUtc == reloj) + "|abierta=" + SesionOperador.Actual.Usuario)
                                });
                                SesionOperador.Iniciar(operador(5, "sale.mem"), reloj);
                                // Con límite: si el cierre esperara a SQL, la prueba falla en vez de colgarse.
                                SesionOperador.CerradorSesionServidor = t =>
                                {
                                    sql.Wait(15000);
                                    if (!responde) throw new InvalidOperationException("SQL caído");
                                    revocado = t[0];
                                };
                                servicio.CerrarSesionSinEsperar(true, reloj);
                                if (SesionOperador.EstaAutenticado || sql.IsSet || revocado != 0 || auditados.Count != 0) throw new Exception("El cierre esperó a SQL.");
                                // Anotada en disco antes de intentarlo: si la aplicación termina ahora, el siguiente arranque la reintenta.
                                if (!File.Exists(ruta) || SesionOperador.ContarPendientesRevocacion() != 1) throw new Exception("La revocación sin completar no quedó pendiente.");
                                if (ServicioOperadores.EsperarCierresEnCurso(TimeSpan.FromMilliseconds(50))) throw new Exception("La salida dio por terminado un cierre en curso.");

                                SesionOperador.Iniciar(operador(6, "entra.mem"), reloj);
                                sql.Set();
                                if (!ServicioOperadores.EsperarCierresEnCurso(TimeSpan.FromSeconds(10))) throw new Exception("El cierre no terminó al responder SQL.");
                                string esperado = "SESION_BLOQUEO_INACTIVIDAD|5|sale.mem|True|abierta=entra.mem";
                                if (string.Join(" / ", auditados) != esperado) throw new Exception("Se esperaba " + esperado + " y se obtuvo " + string.Join(" / ", auditados));
                                if (SesionOperador.Actual.Usuario != "entra.mem") throw new Exception("El cierre anterior afectó a la sesión de quien entró.");
                                if (revocado != (responde ? 5 : 0) || SesionOperador.ContarPendientesRevocacion() != (responde ? 0 : 1))
                                    throw new Exception("responde=" + responde + ": revocado=" + revocado + ", pendientes=" + SesionOperador.ContarPendientesRevocacion());
                            }
                        }
                    }
                    finally
                    {
                        SesionOperador.CerradorSesionServidor = cerradorPrevio;
                        Auditoria.RestablecerRepositorioPorDefecto();
                        SesionOperador.Cerrar();
                        SesionOperador.LimpiarPendientesRevocacionEnMemoriaYDisco();
                        SesionOperador.RutaArchivoPendientesRevocacion = rutaPrevia;
                    }
                });

                Ejecutar(resultados, "Pendientes (#125): el archivo de revocaciones se sustituye de una vez, nunca se reescribe el que ya existe, y conserva el formato", () =>
                {
                    Action<byte[]> cerradorPrevio = SesionOperador.CerradorSesionServidor;
                    string rutaPrevia = SesionOperador.RutaArchivoPendientesRevocacion;
                    string carpeta = Path.Combine(Path.GetTempPath(), "gym_pendientes_" + Guid.NewGuid().ToString("N"));
                    string ruta = Path.Combine(carpeta, "pendientes.txt");
                    Action<byte> cerrarSinSql = id =>
                    {
                        byte[] token = new byte[32];
                        token[0] = id;
                        SesionOperador.Iniciar(new OperadorAutenticado(id, "op.mem", "Operador Memoria", RolOperador.Recepcion, reloj, false, token), reloj);
                        SesionOperador.Cerrar();
                    };
                    try
                    {
                        SesionOperador.LimpiarSoloMemoriaPendientesParaPruebas();
                        SesionOperador.RutaArchivoPendientesRevocacion = ruta;
                        SesionOperador.CerradorSesionServidor = t => { throw new InvalidOperationException("SQL caído"); };
                        cerrarSinSql(11);
                        string primero = File.ReadAllText(ruta);
                        // Quien tiene abierto el archivo anterior lo sigue viendo entero: el nuevo es otro archivo que ocupa su lugar.
                        using (StreamReader anterior = new StreamReader(new FileStream(ruta, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)))
                        {
                            cerrarSinSql(12);
                            string leido = anterior.ReadToEnd();
                            if (leido != primero) throw new Exception("Se reescribió el archivo existente: " + leido.Length + " caracteres, antes " + primero.Length + ".");
                        }

                        string[] lineas = File.ReadAllLines(ruta);
                        if (lineas.Length != 2 || lineas.Any(l => !System.Text.RegularExpressions.Regex.IsMatch(l, "^[0-9A-F]{64}[|][0-9T:.-]+Z$"))) throw new Exception("Formato inesperado: " + string.Join(" / ", lineas));
                        if (Directory.GetFiles(carpeta, "*.tmp").Length != 0) throw new Exception("Quedó un archivo temporal.");

                        // Un temporal a medias de un proceso que terminó no cuenta ni estorba.
                        File.WriteAllText(ruta + ".tmp", new string('A', 64));
                        SesionOperador.LimpiarSoloMemoriaPendientesParaPruebas();
                        if (SesionOperador.ContarPendientesRevocacion() != 2) throw new Exception("Un temporal a medias afectó a los pendientes.");
                        cerrarSinSql(13);
                        if (File.ReadAllLines(ruta).Length != 3 || Directory.GetFiles(carpeta, "*.tmp").Length != 0) throw new Exception("Un temporal a medias impidió guardar.");
                    }
                    finally
                    {
                        SesionOperador.CerradorSesionServidor = cerradorPrevio;
                        SesionOperador.LimpiarPendientesRevocacionEnMemoriaYDisco();
                        SesionOperador.RutaArchivoPendientesRevocacion = rutaPrevia;
                        if (Directory.Exists(carpeta)) Directory.Delete(carpeta, true);
                    }
                });

                Ejecutar(resultados, "Pendientes (#125): terminar antes de publicar conserva la lista, si no se puede sustituir se escribe directamente y dos instancias no se pisan", () =>
                {
                    string rutaPrevia = SesionOperador.RutaArchivoPendientesRevocacion;
                    Action<string, string> publicar = SesionOperador.PublicarPendientes;
                    TimeSpan esperaPrevia = SesionOperador.EsperaOtraInstanciaPendientes;
                    string carpeta = Path.Combine(Path.GetTempPath(), "gym_instancias_" + Guid.NewGuid().ToString("N"));
                    string ruta = Path.Combine(carpeta, "pendientes.txt"), interrumpida = Path.Combine(carpeta, "interrumpida");
                    // Otra copia del ensamblado, con su propia memoria: lo mismo que otra instancia de la aplicación.
                    Type otra = System.Reflection.Assembly.Load((byte[])AppDomain.CurrentDomain.GetData("AsistenciaTests.dll")).GetType("Gym_System.Core.SesionOperador", true);
                    const System.Reflection.BindingFlags estatico = System.Reflection.BindingFlags.Static | System.Reflection.BindingFlags.NonPublic;
                    Func<Type, byte, string> anotar = (instancia, id) =>
                    {
                        byte[] token = new byte[32];
                        token[0] = id;
                        return (string)instancia.GetMethod("RegistrarPendienteRevocacion", estatico).Invoke(null, new object[] { token });
                    };
                    Type esta = typeof(SesionOperador);
                    Func<string[]> guardados = () => File.ReadAllLines(ruta).Select(l => l.Split('|')[0]).OrderBy(h => h, StringComparer.Ordinal).ToArray();
                    Action<string, string[]> exigir = (caso, hashes) =>
                    {
                        if (!guardados().SequenceEqual(hashes.OrderBy(h => h, StringComparer.Ordinal))) throw new Exception(caso + ": quedaron " + guardados().Length + " de " + hashes.Length + ".");
                        if (Directory.GetFiles(carpeta, "*.tmp").Length != 0) throw new Exception(caso + ": quedó un archivo temporal.");
                    };
                    try
                    {
                        if (otra == esta) throw new Exception("No se cargó otra copia del ensamblado.");
                        SesionOperador.LimpiarSoloMemoriaPendientesParaPruebas();
                        SesionOperador.RutaArchivoPendientesRevocacion = ruta;
                        otra.GetProperty("RutaArchivoPendientesRevocacion", estatico).SetValue(null, ruta, null);
                        otra.GetProperty("EsperaOtraInstanciaPendientes", estatico).SetValue(null, TimeSpan.FromSeconds(20), null);
                        otra.GetMethod("ConfigurarRelojUtc", estatico).Invoke(null, new object[] { new Func<DateTime>(() => reloj) });
                        string a = anotar(esta, 21);

                        // 1) El proceso termina con el temporal escrito y sin publicar: se guarda cómo quedó la carpeta en ese instante.
                        string enEseInstante = null;
                        SesionOperador.PublicarPendientes = (temporal, destino) =>
                        {
                            enEseInstante = File.ReadAllText(destino);
                            Directory.CreateDirectory(interrumpida);
                            foreach (string f in Directory.GetFiles(carpeta).Where(f => !f.EndsWith(".lock", StringComparison.Ordinal))) File.Copy(f, Path.Combine(interrumpida, Path.GetFileName(f)));
                            publicar(temporal, destino);
                        };
                        string b = anotar(esta, 22);
                        SesionOperador.PublicarPendientes = publicar;
                        exigir("Publicado", new[] { a, b });
                        if (enEseInstante == null || !enEseInstante.StartsWith(a, StringComparison.Ordinal) || enEseInstante.Contains(b)) throw new Exception("Antes de publicar, el archivo ya no tenía la lista anterior.");
                        SesionOperador.RutaArchivoPendientesRevocacion = Path.Combine(interrumpida, "pendientes.txt");
                        SesionOperador.LimpiarSoloMemoriaPendientesParaPruebas();
                        List<byte[]> revocados = new List<byte[]>();
                        SesionOperador.ReintentarRevocacionesPendientes(h => revocados.Add(h));
                        if (revocados.Count != 1 || Directory.GetFiles(interrumpida).Any(f => !f.EndsWith(".lock", StringComparison.Ordinal)))
                            throw new Exception("El arranque siguiente no recuperó la lista anterior: " + revocados.Count + " de 1, o dejó archivos.");
                        SesionOperador.RutaArchivoPendientesRevocacion = ruta;
                        SesionOperador.LimpiarSoloMemoriaPendientesParaPruebas();

                        // 2) No se deja sustituir.
                        SesionOperador.PublicarPendientes = (temporal, destino) => { throw new UnauthorizedAccessException("Sin permiso de eliminación"); };
                        string c = anotar(esta, 23);
                        exigir("Sin poder sustituir", new[] { a, b, c });

                        // 3) La otra instancia anota uno cuando esta ya leyó la lista y todavía no la publicó.
                        Task<string> deLaOtra = null;
                        SesionOperador.PublicarPendientes = (temporal, destino) =>
                        {
                            deLaOtra = Task.Run(() => anotar(otra, 24));
                            deLaOtra.Wait(500);
                            publicar(temporal, destino);
                        };
                        string d = anotar(esta, 25);
                        SesionOperador.PublicarPendientes = publicar;
                        if (!deLaOtra.Wait(20000)) throw new Exception("La otra instancia no terminó de anotar.");
                        exigir("Dos instancias", new[] { a, b, c, d, deLaOtra.Result });

                        // 4) La otra instancia no suelta el archivo: no se espera más que el límite, no se escribe y el pendiente sigue en memoria.
                        string e;
                        using (new FileStream(ruta + ".lock", FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None))
                        {
                            System.Diagnostics.Stopwatch espera = System.Diagnostics.Stopwatch.StartNew();
                            e = anotar(esta, 26);
                            if (espera.ElapsedMilliseconds >= 3000) throw new Exception("Esperó " + espera.ElapsedMilliseconds + " ms a la otra instancia.");
                            exigir("Sin la exclusión", new[] { a, b, c, d, deLaOtra.Result });
                            if (SesionOperador.ContarPendientesRevocacion() != 6) throw new Exception("El pendiente no quedó en memoria.");
                        }

                        string f2 = anotar(esta, 27);
                        exigir("Al soltarla", new[] { a, b, c, d, deLaOtra.Result, e, f2 });
                    }
                    finally
                    {
                        SesionOperador.PublicarPendientes = publicar;
                        SesionOperador.EsperaOtraInstanciaPendientes = esperaPrevia;
                        SesionOperador.LimpiarPendientesRevocacionEnMemoriaYDisco();
                        SesionOperador.RutaArchivoPendientesRevocacion = rutaPrevia;
                        if (Directory.Exists(carpeta)) Directory.Delete(carpeta, true);
                    }
                });

                // Lo que pide un operador se ejecuta en segundo plano: puede empezar cuando ya entró otro.
                Ejecutar(resultados, "Relevo (#122): la entrada manual, la de tras un cobro y la contingencia solo las registra la sesión que las pidió; la lectura del lector sigue a nombre de la sesión abierta", () =>
                {
                    RepositorioFalso repo = new RepositorioFalso
                    {
                        Comportamiento = s => new ResultadoAcceso { Decision = DecisionAcceso.Evaluar(Socio(null, new DateTime(2026, 8, 1)), new DateTime(2026, 7, 5)), Origen = s.Origen, AsistenciaRegistrada = true }
                    };
                    ServicioAsistencia svc = new ServicioAsistencia(repo, TimeSpan.FromMinutes(5), TimeZoneInfo.Utc);
                    DateTime hora = new DateTime(2026, 7, 4, 9, 0, 0);
                    Dictionary<string, Func<long, ResultadoAcceso>> pedidas = new Dictionary<string, Func<long, ResultadoAcceso>>
                    {
                        { "manual", sesion => svc.RegistrarManual(10, "Lector sin respuesta", sesion) },
                        { "tras cobro con huella", sesion => svc.RegistrarPorHuella(10, null, sesion) },
                        { "contingencia", sesion => svc.RegistrarCargaContingencia(10, hora, hora.AddHours(-1), hora.AddHours(1), "Hoja de contingencia 1", sesionEsperada: sesion) }
                    };
                    OperadorAutenticado opA = new OperadorAutenticado(2L, "a.mem", "Operador A", RolOperador.Admin, reloj);
                    OperadorAutenticado opB = new OperadorAutenticado(3L, "b.mem", "Operador B", RolOperador.Admin, reloj);
                    int validados = 0;
                    Autorizacion.ConfigurarValidadorOperador(id => { validados++; return new OperadorResumen(id, "x.mem", "Operador", RolOperador.Admin, true, false, reloj); });
                    try
                    {
                        using (SesionOperador.UsarContextoTemporal(opA, reloj))
                        {
                            long sesionA = SesionOperador.Generacion;
                            foreach (KeyValuePair<string, Func<long, ResultadoAcceso>> pedida in pedidas)
                            {
                                int previas = repo.Llamadas;
                                pedida.Value(sesionA);
                                if (repo.Llamadas != previas + 1 || repo.Ultima.Operador.Id != 2L || repo.Ultima.GeneracionSesion != sesionA)
                                    throw new Exception(pedida.Key + ": sin relevo no se registró a nombre de quien la pidió.");

                                // Otro operador, el mismo que vuelve a entrar y nadie.
                                foreach (OperadorAutenticado entra in new[] { opB, opA, null })
                                {
                                    using (SesionOperador.UsarContextoTemporal(entra, reloj))
                                    {
                                        validados = 0;
                                        AssertLanza<AutorizacionException>(() => pedida.Value(sesionA));
                                        if (repo.Llamadas != previas + 1 || validados != 0)
                                            throw new Exception(pedida.Key + ": tras el relevo llegó al repositorio o validó a quien entró (" + (entra == null ? "nadie" : entra.Usuario) + ").");
                                    }
                                }
                            }

                            using (SesionOperador.UsarContextoTemporal(opB, reloj))
                            {
                                svc.RegistrarPorHuella(10, () => true);
                                if (repo.Ultima.Operador.Id != 3L || repo.Ultima.GeneracionSesion != SesionOperador.Generacion)
                                    throw new Exception("La lectura del lector dejó de registrarse a nombre de la sesión abierta.");
                            }
                        }
                    }
                    finally
                    {
                        Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "recep.mem", "Recepcion Memoria", RolOperador.Recepcion, true, false, reloj));
                    }
                });

                Ejecutar(resultados, "Inactividad: lecturas sucesivas por huella no alargan los 10 minutos de sesión; una entrada manual sí (#68)", () =>
                {
                    DateTime inicio = reloj;
                    DateTime ahora = inicio;
                    SesionOperador.ConfigurarRelojUtc(() => ahora);
                    try
                    {
                        RepositorioFalso repo = new RepositorioFalso
                        {
                            Comportamiento = s => new ResultadoAcceso { Decision = DecisionAcceso.Evaluar(Socio(null, new DateTime(2026, 8, 1)), new DateTime(2026, 7, 5)), Origen = s.Origen, AsistenciaRegistrada = true }
                        };
                        ServicioAsistencia svc = new ServicioAsistencia(repo, TimeSpan.FromMinutes(5));

                        // Solo lecturas del lector: la sesión caduca a los 10 minutos de la última acción del operador.
                        using (SesionOperador.UsarContextoTemporal(opRecep, inicio))
                        {
                            foreach (int minuto in new[] { 3, 6, 9 })
                            {
                                ahora = inicio.AddMinutes(minuto);
                                svc.RegistrarPorHuella(10);
                                if (SesionOperador.UltimaActividadUtc != inicio)
                                    throw new Exception("La lectura del minuto " + minuto + " contó como actividad del operador.");
                            }
                            ahora = inicio.AddMinutes(10);
                            AssertLanza<AutorizacionException>(() => svc.RegistrarPorHuella(10));
                            if (repo.Llamadas != 3 || SesionOperador.Actual != null)
                                throw new Exception("A los 10 minutos la lectura debía rechazarse y cerrar la sesión (llamadas=" + repo.Llamadas + ").");
                        }

                        // La entrada manual del minuto 9 sí es actividad: la sesión llega hasta el minuto 19.
                        ahora = inicio;
                        using (SesionOperador.UsarContextoTemporal(opRecep, inicio))
                        {
                            ahora = inicio.AddMinutes(9);
                            svc.RegistrarManual(10, "Lector sin respuesta");
                            if (SesionOperador.UltimaActividadUtc != ahora)
                                throw new Exception("La entrada manual no contó como actividad del operador.");
                            ahora = inicio.AddMinutes(18);
                            svc.RegistrarPorHuella(10);
                            ahora = inicio.AddMinutes(19);
                            AssertLanza<AutorizacionException>(() => svc.RegistrarPorHuella(10));
                            if (repo.Llamadas != 5)
                                throw new Exception("Se esperaban 5 llamadas al repositorio, hay " + repo.Llamadas);
                        }
                    }
                    finally
                    {
                        SesionOperador.ConfigurarRelojUtc(() => reloj);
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

        // Repositorio de las pruebas SQL: el guardado del rechazo por huella (#59) corre en línea, así que al volver
        // RegistrarPorHuella la fila ya existe y las comprobaciones son deterministas (sin esperas ni sondeos).
        private static Asistencia_conexion CrearRepoRuntime(string runtimeCs, string impersonarUsuario)
        {
            Asistencia_conexion repo = new Asistencia_conexion(runtimeCs, CrearImpersonacion(impersonarUsuario));
            repo.PlanificadorRechazoHuella = tarea => tarea();
            return repo;
        }

        private static ServicioAsistencia CrearServicioRuntime(string runtimeCs, string impersonarUsuario, TimeSpan ventana)
        {
            return new ServicioAsistencia(CrearRepoRuntime(runtimeCs, impersonarUsuario), ventana);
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

            // Zona del gimnasio fijada por el DBA (dbo.ConfiguracionGimnasio): la misma que usa el puesto de contingencia.
            Ejecutar(adminCs, "EXEC dbo.usp_Configuracion_FijarZonaHoraria @Zona = N'" + ZonaDelServidor(adminCs).Id.Replace("'", "''") + "';");
            // Sesiones emitidas por el servidor (migración 006): la identidad de la contingencia sale del token, no del Id.
            Operadores_conexion operadoresSql = new Operadores_conexion(adminCs);
            byte[] tokenAdmin = operadoresSql.AbrirSesionServidor("admin.sql.asis", "HASH_ASIS_TEST");
            byte[] tokenRecep = operadoresSql.AbrirSesionServidor("recep.sql.asis", "HASH_RECEP_ASIS");
            if (tokenAdmin == null || tokenAdmin.Length != 32 || tokenRecep == null || tokenRecep.Length != 32)
                throw new Exception("usp_SesionOperador_Abrir no devolvió tokens de 32 bytes.");
            OperadorAutenticado opAdmin = new OperadorAutenticado(adminOperadorId, "admin.sql.asis", "Admin SQL Asistencia", RolOperador.Admin, relojUtc, false, tokenAdmin);
            OperadorAutenticado opRecep = new OperadorAutenticado(recepcionOperadorId, "recep.sql.asis", "Recepcion SQL Asistencia", RolOperador.Recepcion, relojUtc, false, tokenRecep);

            // Puesto A: recepción con el login restringido (o EXECUTE AS USER sobre rl_GymAppRuntime en LocalDB).
            ServicioAsistencia puestoA = CrearServicioRuntime(runtimeCs, impersonarUsuario, TimeSpan.FromMinutes(5));
            // Carga de contingencia: exige ZonaHorariaGimnasio; se usa la zona que coincide con la hora local del servidor.
            ServicioAsistencia puestoCont = new ServicioAsistencia(CrearRepoRuntime(runtimeCs, impersonarUsuario), TimeSpan.FromMinutes(5), ZonaDelServidor(adminCs));

            try
            {
                using (SesionOperador.UsarContextoTemporal(opRecep, relojUtc))
                {
                    Ejecutar(resultados, "SQL: la regla cubre activo, vence hoy, sin plan (también con fechaFin residual), inicio futuro y socio inexistente con datos vivos", () =>
                    {
                        var casos = new[]
                        {
                            new { Nombre = "Socio Vigente", Esperado = EstadoDecisionAcceso.Admitir },
                            new { Nombre = "Socio Vence Hoy", Esperado = EstadoDecisionAcceso.Admitir },
                            new { Nombre = "Socio Sin Plan", Esperado = EstadoDecisionAcceso.SinPlan },
                            new { Nombre = "Socio Sin Plan Con Fecha", Esperado = EstadoDecisionAcceso.SinPlan },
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
                        long noAdmitidos = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.Asistencias a JOIN dbo.Miembros m ON m.id = a.IdMiembro WHERE m.nombre IN (N'Socio Sin Plan', N'Socio Sin Plan Con Fecha', N'Socio Futuro', N'Socio Vencido Renueva');");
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
                            ResultadoRegistroPago pago = CobrarConResumen(new Miembro_Conexion(adminCs), id, idPlan, DateTime.Now);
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

                    Ejecutar(resultados, "SQL (#122): una entrada pedida por otra sesión no deja entrada ni auditoría; al repetirla queda una sola, a nombre de quien la repite", () =>
                    {
                        Ejecutar(adminCs, @"
                            DECLARE @Hoy DATE = CAST(SYSDATETIME() AS DATE);
                            DECLARE @Plan BIGINT = (SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Base');
                            INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia) VALUES
                                (N'Socio Relevo Acceso', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan);");
                        long id = IdSocio(adminCs, "Socio Relevo Acceso");
                        string auditados = "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion IN (N'ASISTENCIA_MANUAL', N'ASISTENCIA_CONTINGENCIA') AND detalle LIKE N'%SocioId=" + id + ";%';";
                        DateTime hora = DateTime.Now.AddHours(-3);
                        long sesion = SesionOperador.Generacion;
                        using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                        {
                            AssertLanza<AutorizacionException>(() => puestoA.RegistrarManual(id, "Lector sin respuesta en recepción", sesion));
                            AssertLanza<AutorizacionException>(() => puestoA.RegistrarPorHuella(id, null, sesion));
                            AssertLanza<AutorizacionException>(() => puestoCont.RegistrarCargaContingencia(id, hora, hora.AddHours(-1), hora.AddHours(1), "Hoja de contingencia 122", sesionEsperada: sesion));
                            if (ContarAsistencias(adminCs, id) != 0 || Escalar(adminCs, auditados) != 0)
                                throw new Exception("La entrada de la sesión anterior dejó " + ContarAsistencias(adminCs, id) + " filas y " + Escalar(adminCs, auditados) + " auditorías.");

                            ResultadoAcceso propia = puestoA.RegistrarManual(id, "Lector sin respuesta en recepción", SesionOperador.Generacion);
                            ResultadoAcceso repetida = puestoA.RegistrarManual(id, "Lector sin respuesta en recepción", SesionOperador.Generacion);
                            if (!propia.AsistenciaRegistrada || !repetida.YaRegistradaEnVentana || ContarAsistencias(adminCs, id) != 1 ||
                                Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.Asistencias WHERE IdMiembro = " + id + " AND OperadorId = " + adminOperadorId + ";") != 1)
                                throw new Exception("La entrada repetida por quien entró no quedó una sola vez a su nombre.");
                        }
                    });

                    Ejecutar(resultados, "SQL: si se abre un alta entre el INSERT y el COMMIT, la huella no registra la entrada ni el rechazo; si no se abre, sí (#88)", () =>
                    {
                        Ejecutar(adminCs, @"
                            DECLARE @Hoy DATE = CAST(SYSDATETIME() AS DATE);
                            DECLARE @Plan BIGINT = (SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Base');
                            INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia) VALUES
                                (N'Socio Alta Abierta', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan),
                                (N'Socio Alta Abierta Vencido', N'Activo', '2026-01-01', DATEADD(DAY, -40, @Hoy), DATEADD(DAY, -10, @Hoy), @Plan);");
                        foreach (string nombre in new[] { "Socio Alta Abierta", "Socio Alta Abierta Vencido" })
                        {
                            long id = IdSocio(adminCs, nombre);
                            string rechazos = "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ACCESO_RECHAZO_HUELLA' AND entidadId = " + id + ";";
                            bool vigente = true;
                            Asistencia_conexion repo = CrearRepoRuntime(runtimeCs, impersonarUsuario);
                            repo.PlanificadorRechazoHuella = tarea => tarea();
                            repo.AntesDeConfirmarEnBloqueo = () => vigente = false;
                            ServicioAsistencia puesto = new ServicioAsistencia(repo, TimeSpan.FromMinutes(5));
                            ResultadoAcceso r = puesto.RegistrarPorHuella(id, () => vigente);
                            if (r.AsistenciaRegistrada || r.YaRegistradaEnVentana || r.AsistenciaId.HasValue || r.Decision.Estado != EstadoDecisionAcceso.NoIdentificado || !r.Decision.Motivo.Contains("interrumpió"))
                                throw new Exception(nombre + ": con el alta abierta devolvió " + r.Decision.Estado + ", registrada=" + r.AsistenciaRegistrada);
                            if (ContarAsistencias(adminCs, id) != 0 || Escalar(adminCs, rechazos) != 0)
                                throw new Exception(nombre + ": quedó algo registrado con el alta abierta.");

                            repo.AntesDeConfirmarEnBloqueo = null;
                            vigente = true;
                            r = puesto.RegistrarPorHuella(id, () => vigente);
                            bool admitido = nombre == "Socio Alta Abierta";
                            if (r.AsistenciaRegistrada != admitido || ContarAsistencias(adminCs, id) != (admitido ? 1 : 0) || Escalar(adminCs, rechazos) != (admitido ? 0 : 1))
                                throw new Exception(nombre + ": sin alta devolvió " + r.Decision.Estado + ", registrada=" + r.AsistenciaRegistrada);
                        }
                    });

                    Ejecutar(resultados, "SQL: rechazo por huella de socio identificado se guarda una sola vez por socio y motivo dentro de la ventana (#59)", () =>
                    {
                        long id = IdSocio(adminCs, "Socio Rechazo Dedup");
                        string filtro = "operacion = N'ACCESO_RECHAZO_HUELLA' AND entidadId = " + id + " AND motivo = N'Vencido'";
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE " + filtro + ";") != 0)
                            throw new Exception("El socio de la prueba no debía tener rechazos previos.");
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.AuditoriaOperaciones') AND name = N'IX_AuditoriaOperaciones_RechazoHuella' AND has_filter = 1;") != 1)
                            throw new Exception("Falta el índice filtrado IX_AuditoriaOperaciones_RechazoHuella (la migración 009 no se aplicó a la base de la prueba).");
                        for (int i = 0; i < 3; i++)
                        {
                            ResultadoAcceso r = puestoA.RegistrarPorHuella(id);
                            if (r.Decision.Estado != EstadoDecisionAcceso.Vencido || r.AsistenciaRegistrada)
                                throw new Exception("La decisión cambió al guardar el rechazo: " + r.Decision.Estado);
                        }
                        long exactas = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE " + filtro +
                            " AND categoria = N'ACCESO' AND entidad = N'Socio' AND resultado = N'DENEGADO' AND operadorId = " + recepcionOperadorId +
                            " AND operadorRol = N'recepcion' AND detalle LIKE N'%SocioId=" + id + ";%Decision=Vencido%NO_ADMITIDO%'" +
                            " AND ABS(DATEDIFF(SECOND, fechaUtc, SYSUTCDATETIME())) < 120;");
                        long total = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE " + filtro + ";");
                        if (total != 1 || exactas != 1)
                            throw new Exception("Tres lecturas seguidas debían dejar 1 registro con socio, operador y hora del servidor (total=" + total + ", exactas=" + exactas + ").");

                        // Fuera de la ventana vuelve a guardarse: se envejece el registro previo (solo en esta prueba, como admin).
                        Ejecutar(adminCs, "UPDATE dbo.AuditoriaOperaciones SET fechaUtc = DATEADD(SECOND, -120, fechaUtc) WHERE " + filtro + ";");
                        puestoA.RegistrarPorHuella(id);
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE " + filtro + ";") != 2)
                            throw new Exception("Pasada la ventana debía guardarse un segundo rechazo.");

                        // Un socio admitido o inexistente no genera este registro.
                        long vigente = IdSocio(adminCs, "Socio Vigente");
                        puestoA.RegistrarPorHuella(vigente);
                        long inexistente = Escalar(adminCs, "SELECT ISNULL(MAX(id), 0) + 1000 FROM dbo.Miembros;");
                        puestoA.RegistrarPorHuella(inexistente);
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ACCESO_RECHAZO_HUELLA' AND entidadId IN (" + vigente + ", " + inexistente + ");") != 0)
                            throw new Exception("Admitidos e inexistentes no deben guardarse como rechazo por huella.");

                        // Un rechazo manual del socio vencido no cuenta como rechazo por huella.
                        long manualVencido = IdSocio(adminCs, "Socio Manual Vencido");
                        puestoA.RegistrarManual(manualVencido, "Lector sin respuesta en recepción");
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ACCESO_RECHAZO_HUELLA' AND entidadId = " + manualVencido + ";") != 0)
                            throw new Exception("Un rechazo manual no debe guardarse como rechazo por huella.");
                    });

                    Ejecutar(resultados, "SQL: el mismo socio con otro motivo dentro de la ventana deja otro registro y la repetición no añade un tercero (#59)", () =>
                    {
                        long id = IdSocio(adminCs, "Socio Rechazo Motivos");
                        string baseFiltro = "operacion = N'ACCESO_RECHAZO_HUELLA' AND entidadId = " + id;
                        try
                        {
                            puestoA.RegistrarPorHuella(id);                      // Vencido
                            Ejecutar(adminCs, "UPDATE dbo.Miembros SET idMembresia = NULL, fechaInicio = NULL, fechaFin = NULL, estado = N'Sin Membresía' WHERE id = " + id + ";");
                            ResultadoAcceso sinPlan = puestoA.RegistrarPorHuella(id);   // SinPlan, dentro de la misma ventana
                            if (sinPlan.Decision.Estado != EstadoDecisionAcceso.SinPlan)
                                throw new Exception("Se esperaba SinPlan tras quitar el plan: " + sinPlan.Decision.Estado);
                            puestoA.RegistrarPorHuella(id);                      // repetición: sin tercer registro
                            puestoA.RegistrarPorHuella(id);
                            long vencido = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE " + baseFiltro + " AND motivo = N'Vencido';");
                            long sinPlanFilas = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE " + baseFiltro + " AND motivo = N'SinPlan';");
                            long total = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE " + baseFiltro + ";");
                            if (vencido != 1 || sinPlanFilas != 1 || total != 2)
                                throw new Exception("Se esperaba 1 Vencido + 1 SinPlan (vencido=" + vencido + ", sinPlan=" + sinPlanFilas + ", total=" + total + ").");
                        }
                        finally
                        {
                            Ejecutar(adminCs, "UPDATE dbo.Miembros SET idMembresia = (SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Base'), " +
                                "fechaInicio = DATEADD(DAY, -40, CAST(SYSDATETIME() AS DATE)), fechaFin = DATEADD(DAY, -10, CAST(SYSDATETIME() AS DATE)), estado = N'Activo' WHERE id = " + id + ";");
                        }
                    });

                    Ejecutar(resultados, "SQL: PendienteInicio se guarda; si guardar el rechazo falla (DENY INSERT) la decisión se mantiene y se intentó el insert (#59)", () =>
                    {
                        long futuro = IdSocio(adminCs, "Socio Rechazo Futuro");
                        ResultadoAcceso f = puestoA.RegistrarPorHuella(futuro);
                        if (f.Decision.Estado != EstadoDecisionAcceso.PendienteInicio || f.AsistenciaRegistrada)
                            throw new Exception("Se esperaba PendienteInicio sin entrada: " + f.Decision.Estado);
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ACCESO_RECHAZO_HUELLA' AND entidadId = " + futuro + " AND motivo = N'PendienteInicio' AND resultado = N'DENEGADO';") != 1)
                            throw new Exception("El rechazo PendienteInicio no quedó guardado.");

                        long id = IdSocio(adminCs, "Socio Rechazo Auditoria");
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
                        string cuenta = "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ACCESO_RECHAZO_HUELLA' AND entidadId = " + id + ";";
                        long antes = Escalar(adminCs, cuenta);
                        Ejecutar(adminCs, "DENY INSERT ON dbo.AuditoriaOperaciones TO " + q + ";");
                        try
                        {
                            ResultadoAcceso r = puestoA.RegistrarPorHuella(id);
                            if (r.Decision.Estado != EstadoDecisionAcceso.Vencido || r.AsistenciaRegistrada)
                                throw new Exception("Con la auditoría bloqueada la decisión debía mantenerse: " + r.Decision.Estado);
                        }
                        finally
                        {
                            Ejecutar(adminCs, "REVOKE INSERT ON dbo.AuditoriaOperaciones TO " + q + ";");
                        }
                        if (Escalar(adminCs, cuenta) != antes)
                            throw new Exception("Con DENY INSERT no debía quedar ninguna fila nueva.");

                        // Restablecido el permiso, la misma lectura sí guarda el rechazo: el intento anterior sí se hizo y falló.
                        puestoA.RegistrarPorHuella(id);
                        if (Escalar(adminCs, cuenta) != antes + 1)
                            throw new Exception("Con el permiso restablecido el rechazo debía guardarse.");
                    });

                    Ejecutar(resultados, "SQL: el rechazo por huella no retrasa la decisión: con la escritura retenida el resultado ya volvió sin fila y, al soltarla, queda exactamente 1 (#59)", () =>
                    {
                        long id = IdSocio(adminCs, "Socio Rechazo Retenido");
                        string cuenta = "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ACCESO_RECHAZO_HUELLA' AND entidadId = " + id + " AND motivo = N'Vencido';";
                        List<Action> retenidas = new List<Action>();
                        Asistencia_conexion repoRetenido = CrearRepoRuntime(runtimeCs, impersonarUsuario);
                        repoRetenido.PlanificadorRechazoHuella = tarea => retenidas.Add(tarea);   // encola sin ejecutar: la escritura queda retenida
                        ServicioAsistencia retenido = new ServicioAsistencia(repoRetenido, TimeSpan.FromMinutes(5));

                        ResultadoAcceso r = retenido.RegistrarPorHuella(id);
                        if (r == null || r.Decision.Estado != EstadoDecisionAcceso.Vencido || r.AsistenciaRegistrada)
                            throw new Exception("La decisión debía volver Vencido sin entrada aunque la escritura siga retenida.");
                        if (retenidas.Count != 1)
                            throw new Exception("Se esperaba una escritura de rechazo retenida, hay " + retenidas.Count);
                        if (Escalar(adminCs, cuenta) != 0)
                            throw new Exception("Con la escritura retenida aún no debía existir la fila: el resultado no espera a la auditoría.");

                        // Segunda lectura mientras la primera sigue retenida (otro puesto): tampoco espera ni escribe todavía.
                        ResultadoAcceso r2 = retenido.RegistrarPorHuella(id);
                        if (r2.Decision.Estado != EstadoDecisionAcceso.Vencido || retenidas.Count != 2 || Escalar(adminCs, cuenta) != 0)
                            throw new Exception("La segunda lectura debía volver con ambas escrituras retenidas y sin fila (retenidas=" + retenidas.Count + ").");

                        foreach (Action tarea in retenidas) tarea();   // se sueltan las dos escrituras
                        long filas = Escalar(adminCs, cuenta);
                        if (filas != 1)
                            throw new Exception("Al soltar las dos escrituras la deduplicación debía dejar 1 fila, hay " + filas);
                    });

                    Ejecutar(resultados, "SQL: escrituras de rechazos liberadas en orden inverso: a más de 60 s se guardan ambos y a menos de 60 s solo uno (#68)", () =>
                    {
                        long id = IdSocio(adminCs, "Socio Rechazo Orden");
                        string filtro = "operacion = N'ACCESO_RECHAZO_HUELLA' AND entidadId = " + id + " AND motivo = N'Vencido'";
                        string cuenta = "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE " + filtro + ";";
                        List<Action> retenidas = new List<Action>();
                        List<Exception> fallos = new List<Exception>();
                        Asistencia_conexion repo = CrearRepoRuntime(runtimeCs, impersonarUsuario);
                        repo.PlanificadorRechazoHuella = tarea => retenidas.Add(tarea);
                        repo.AlTerminarRechazoHuella = (insertado, error) => { if (error != null) fallos.Add(error); };
                        ServicioAsistencia puesto = new ServicioAsistencia(repo, TimeSpan.FromMinutes(5));

                        // Dos lecturas con la escritura retenida; se libera primero la segunda. La separación entre eventos se
                        // simula moviendo la fila ya guardada (solo en esta prueba, como admin), para no esperar más de un minuto.
                        puesto.RegistrarPorHuella(id);
                        puesto.RegistrarPorHuella(id);
                        if (retenidas.Count != 2 || Escalar(adminCs, cuenta) != 0)
                            throw new Exception("Se esperaban 2 escrituras retenidas sin filas (retenidas=" + retenidas.Count + ").");
                        retenidas[1]();
                        if (Escalar(adminCs, cuenta) != 1)
                            throw new Exception("La segunda lectura, liberada primero, debía guardarse.");

                        // Segundo evento 30 s posterior: misma ventana, el primero sigue siendo duplicado.
                        Ejecutar(adminCs, "UPDATE dbo.AuditoriaOperaciones SET fechaUtc = DATEADD(SECOND, 30, fechaUtc) WHERE " + filtro + ";");
                        retenidas[0]();
                        if (fallos.Count != 0 || Escalar(adminCs, cuenta) != 1)
                            throw new Exception("A 30 s debía quedar 1 fila (filas=" + Escalar(adminCs, cuenta) + ", fallos=" + fallos.Count + ").");

                        // Segundo evento 70 s posterior: fuera de la ventana, el primero no puede perderse.
                        Ejecutar(adminCs, "UPDATE dbo.AuditoriaOperaciones SET fechaUtc = DATEADD(SECOND, 40, fechaUtc) WHERE " + filtro + ";");
                        retenidas[0]();
                        if (fallos.Count != 0 || Escalar(adminCs, cuenta) != 2)
                            throw new Exception("A 70 s debían quedar los 2 rechazos (filas=" + Escalar(adminCs, cuenta) + ", fallos=" + fallos.Count + ").");
                    });

                    Ejecutar(resultados, "SQL: un timeout absorbido al guardar el rechazo se distingue de un duplicado aunque el número de filas sea el mismo (#68)", () =>
                    {
                        long id = IdSocio(adminCs, "Socio Rechazo Timeout");
                        List<bool> insertados = new List<bool>();
                        List<Exception> errores = new List<Exception>();
                        Asistencia_conexion repo = CrearRepoRuntime(runtimeCs, impersonarUsuario);
                        repo.AlTerminarRechazoHuella = (insertado, error) => { insertados.Add(insertado); errores.Add(error); };
                        ServicioAsistencia puesto = new ServicioAsistencia(repo, TimeSpan.FromMinutes(5));

                        puesto.RegistrarPorHuella(id);   // se guarda
                        puesto.RegistrarPorHuella(id);   // duplicado
                        using (SqlConnection bloqueo = new SqlConnection(adminCs))
                        {
                            bloqueo.Open();
                            using (SqlTransaction tx = bloqueo.BeginTransaction())
                            {
                                using (SqlCommand cmd = new SqlCommand("SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WITH (TABLOCKX, HOLDLOCK);", bloqueo, tx))
                                    cmd.ExecuteScalar();
                                ResultadoAcceso r = puesto.RegistrarPorHuella(id);   // agota los 3 s de la escritura
                                if (r.Decision.Estado != EstadoDecisionAcceso.Vencido)
                                    throw new Exception("El timeout de la auditoría alteró la decisión: " + r.Decision.Estado);
                                tx.Rollback();
                            }
                        }
                        if (insertados.Count != 3 || !insertados[0] || insertados[1] || insertados[2])
                            throw new Exception("Se esperaba guardado, duplicado y fallo: " + string.Join(", ", insertados));
                        SqlException timeout = errores[2] as SqlException;
                        if (errores[0] != null || errores[1] != null || timeout == null || timeout.Number != -2)
                            throw new Exception("Solo la tercera escritura debía fallar, por timeout: " + (errores[2] == null ? "(sin error)" : errores[2].Message));
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ACCESO_RECHAZO_HUELLA' AND entidadId = " + id + ";") != 1)
                            throw new Exception("Debía quedar 1 fila.");
                    });

                    Ejecutar(resultados, "SQL: con el planificador por defecto (Task.Run) la escritura se completa en segundo plano y un planificador que falla no altera la decisión (#59)", () =>
                    {
                        long id = IdSocio(adminCs, "Socio Rechazo Planificador");
                        string cuenta = "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ACCESO_RECHAZO_HUELLA' AND entidadId = " + id + " AND motivo = N'Vencido';";
                        Asistencia_conexion repoTarea = CrearRepoRuntime(runtimeCs, impersonarUsuario);
                        Task ultima = null;
                        repoTarea.PlanificadorRechazoHuella = tarea => { ultima = Task.Run(tarea); };   // el mismo Task.Run del valor por defecto, pero se conserva para esperarlo
                        ResultadoAcceso r = new ServicioAsistencia(repoTarea, TimeSpan.FromMinutes(5)).RegistrarPorHuella(id);
                        if (r.Decision.Estado != EstadoDecisionAcceso.Vencido || r.AsistenciaRegistrada)
                            throw new Exception("La decisión cambió con la escritura en segundo plano: " + r.Decision.Estado);
                        if (ultima == null) throw new Exception("No se lanzó la escritura en segundo plano.");
                        ultima.Wait();
                        if (Escalar(adminCs, cuenta) != 1)
                            throw new Exception("Terminada la tarea de fondo debía existir 1 fila.");

                        long idFalla = IdSocio(adminCs, "Socio Rechazo Planificador Falla");
                        Asistencia_conexion repoFalla = CrearRepoRuntime(runtimeCs, impersonarUsuario);
                        repoFalla.PlanificadorRechazoHuella = tarea => { throw new InvalidOperationException("planificador roto"); };
                        ResultadoAcceso rf = new ServicioAsistencia(repoFalla, TimeSpan.FromMinutes(5)).RegistrarPorHuella(idFalla);
                        if (rf.Decision.Estado != EstadoDecisionAcceso.Vencido || rf.AsistenciaRegistrada)
                            throw new Exception("Un planificador que falla no debía alterar la decisión: " + rf.Decision.Estado);
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ACCESO_RECHAZO_HUELLA' AND entidadId = " + idFalla + ";") != 0)
                            throw new Exception("Sin escritura lanzada no debía haber fila.");
                    });

                    Ejecutar(resultados, "SQL: 8 lecturas concurrentes por huella del mismo socio vencido, desde conexiones distintas, guardan exactamente 1 rechazo (#59)", () =>
                    {
                        long id = IdSocio(adminCs, "Socio Rechazo Concurrente");
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.AuditoriaOperaciones') AND name = N'IX_AuditoriaOperaciones_RechazoHuella' AND has_filter = 1;") != 1)
                            throw new Exception("Falta el índice filtrado IX_AuditoriaOperaciones_RechazoHuella (la migración 009 no se aplicó a la base de la prueba).");
                        const int hilos = 8;
                        ResultadoAcceso[] res = new ResultadoAcceso[hilos];
                        Exception[] errores = new Exception[hilos];
                        bool?[] insertados = new bool?[hilos];
                        Exception[] fallosEscritura = new Exception[hilos];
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
                                        Asistencia_conexion repo = CrearRepoRuntime(runtimeCs, impersonarUsuario);
                                        repo.AlTerminarRechazoHuella = (insertado, error) => { insertados[k] = insertado; fallosEscritura[k] = error; };
                                        ServicioAsistencia puesto = new ServicioAsistencia(repo, TimeSpan.FromMinutes(5));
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
                        if (res.Any(x => x == null || x.Decision.Estado != EstadoDecisionAcceso.Vencido || x.AsistenciaRegistrada))
                            throw new Exception("Alguna lectura concurrente no devolvió Vencido sin entrada.");
                        // Las 7 escrituras sin fila deben ser duplicados reales, no fallos absorbidos (timeout, interbloqueo) (#68).
                        Exception fallo = fallosEscritura.FirstOrDefault(e => e != null);
                        if (fallo != null)
                            throw new Exception("Fallaron " + fallosEscritura.Count(e => e != null) + " escrituras concurrentes: " + fallo.GetType().Name + ": " + fallo.Message);
                        if (insertados.Any(x => !x.HasValue) || insertados.Count(x => x == true) != 1)
                            throw new Exception("Se esperaban 8 escrituras terminadas y 1 inserción: " + string.Join(", ", insertados));
                        long filas = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ACCESO_RECHAZO_HUELLA' AND entidadId = " + id + " AND motivo = N'Vencido';");
                        if (filas != 1) throw new Exception("Las lecturas concurrentes debían dejar 1 rechazo, hay " + filas);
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

                Ejecutar(resultados, "SQL: el día de la regla lo define ZonaHorariaGimnasio cuando difiere del servidor", () =>
                {
                  using (SesionOperador.UsarContextoTemporal(opRecep, relojUtc))
                  {
                    DateTime utcServidor;
                    DateTime hoyServidor;
                    using (SqlConnection conn = new SqlConnection(adminCs))
                    {
                        conn.Open();
                        using (SqlCommand cmd = new SqlCommand("SELECT SYSUTCDATETIME(), CAST(SYSDATETIME() AS DATE);", conn))
                        using (SqlDataReader rd = cmd.ExecuteReader())
                        {
                            rd.Read();
                            utcServidor = DateTime.SpecifyKind(rd.GetDateTime(0), DateTimeKind.Utc);
                            hoyServidor = rd.GetDateTime(1);
                        }
                    }
                    // Margen de 15 min para que la fecha local de la zona no cambie durante la prueba.
                    TimeZoneInfo manana = TimeZoneInfo.GetSystemTimeZones().FirstOrDefault(z =>
                        TimeZoneInfo.ConvertTimeFromUtc(utcServidor, z).Date == hoyServidor.AddDays(1) &&
                        TimeZoneInfo.ConvertTimeFromUtc(utcServidor.AddMinutes(15), z).Date == hoyServidor.AddDays(1));
                    TimeZoneInfo ayer = TimeZoneInfo.GetSystemTimeZones().FirstOrDefault(z =>
                        TimeZoneInfo.ConvertTimeFromUtc(utcServidor, z).Date == hoyServidor.AddDays(-1) &&
                        TimeZoneInfo.ConvertTimeFromUtc(utcServidor.AddMinutes(15), z).Date == hoyServidor.AddDays(-1));
                    if (manana == null && ayer == null) throw new Exception("No hay zona horaria con otra fecha para la prueba.");

                    string hoySql = hoyServidor.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
                    string sqlSocio = manana != null
                        ? "INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia) SELECT N'Socio Zona', N'Activo', '2026-01-01', DATEADD(DAY, -10, '" + hoySql + "'), '" + hoySql + "', (SELECT TOP 1 id FROM dbo.Membresias);"
                        : "INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia) SELECT N'Socio Zona', N'Activo', '2026-01-01', '" + hoySql + "', DATEADD(DAY, 30, '" + hoySql + "'), (SELECT TOP 1 id FROM dbo.Membresias);";
                    Ejecutar(adminCs, sqlSocio);
                    long id = IdSocio(adminCs, "Socio Zona");

                    TimeZoneInfo zona = manana ?? ayer;
                    EstadoDecisionAcceso esperado = manana != null ? EstadoDecisionAcceso.Vencido : EstadoDecisionAcceso.PendienteInicio;
                    ServicioAsistencia conZona = new ServicioAsistencia(CrearRepoRuntime(runtimeCs, impersonarUsuario), TimeSpan.FromMinutes(5), zona);
                    ResultadoAcceso rz = conZona.RegistrarPorHuella(id);
                    if (rz.Decision.Estado != esperado || rz.AsistenciaRegistrada)
                        throw new Exception("Con zona " + zona.Id + " se esperaba " + esperado + ", obtenido " + rz.Decision.Estado + " " + rz.Decision.Motivo);

                    ResultadoAcceso rs = puestoA.RegistrarPorHuella(id);
                    if (rs.Decision.Estado != EstadoDecisionAcceso.Admitir || !rs.AsistenciaRegistrada)
                        throw new Exception("Sin zona (día del servidor) se esperaba Admitir: " + rs.Decision.Estado);
                  }
                });

                Ejecutar(resultados, "SQL: apertura de la vista con el validador real de operadores (dbo.Operadores) con SQL disponible", () =>
                {
                    Autorizacion.ConfigurarValidadorOperador(id => new Operadores_conexion(adminCs).ObtenerPorId(id));
                    try
                    {
                        using (SesionOperador.UsarContextoTemporal(opRecep, relojUtc))
                        {
                            DecisionAcceso d = ServicioAsistencia.ComprobarAperturaVistaAcceso();
                            if (d != null) throw new Exception("Con SQL disponible la apertura devolvió " + d.Estado + ": " + d.DetalleTecnico);
                        }
                    }
                    finally
                    {
                        Autorizacion.ConfigurarValidadorOperador(id => id == recepcionOperadorId
                            ? new OperadorResumen(id, "recep.sql.asis", "Recepcion SQL Asistencia", RolOperador.Recepcion, true, false, relojUtc)
                            : new OperadorResumen(id, "admin.sql.asis", "Admin SQL Asistencia", RolOperador.Admin, true, false, relojUtc));
                    }
                });

                Ejecutar(resultados, "SQL: carga de contingencia conserva 09:00 y 10:00 del mismo socio, deduplica por hora declarada y audita", () =>
                {
                    long id = IdSocio(adminCs, "Socio Contingencia");
                    DateTime ahora = DateTime.MinValue;
                    using (SqlConnection conn = new SqlConnection(adminCs))
                    {
                        conn.Open();
                        using (SqlCommand cmd = new SqlCommand("SELECT SYSDATETIME();", conn)) ahora = (DateTime)cmd.ExecuteScalar();
                    }
                    if (ahora.Second >= 45)
                    {
                        // Evitar cruzar de minuto durante la prueba del minuto siguiente.
                        Thread.Sleep(TimeSpan.FromSeconds(61 - ahora.Second));
                        using (SqlConnection conn = new SqlConnection(adminCs))
                        {
                            conn.Open();
                            using (SqlCommand cmd = new SqlCommand("SELECT SYSDATETIME();", conn)) ahora = (DateTime)cmd.ExecuteScalar();
                        }
                    }
                    DateTime baseMin = new DateTime(ahora.Year, ahora.Month, ahora.Day, ahora.Hour, ahora.Minute, 0);
                    DateTime ini = baseMin.AddHours(-4), fin = baseMin.AddMinutes(-30);
                    DateTime h1 = baseMin.AddHours(-3), h2 = baseMin.AddHours(-2);

                    using (SesionOperador.UsarContextoTemporal(opRecep, relojUtc))
                    {
                        AssertLanza<AutorizacionException>(() => puestoCont.RegistrarCargaContingencia(id, h1, ini, fin, "Hoja de contingencia 1, línea 1"));
                    }

                    using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                    {
                        ResultadoAcceso r1 = puestoCont.RegistrarCargaContingencia(id, h1, ini, fin, "Hoja de contingencia 1, línea 1");
                        ResultadoAcceso r2 = puestoCont.RegistrarCargaContingencia(id, h2, ini, fin, "Hoja de contingencia 1, línea 2");
                        if (!r1.AsistenciaRegistrada || !r2.AsistenciaRegistrada || r1.Origen != OrigenAsistencia.Contingencia)
                            throw new Exception("Las dos entradas reales (con 1 h de diferencia) no se registraron: r1=" + r1.Decision.Estado + "/" + r1.AsistenciaRegistrada + ", r2=" + r2.Decision.Estado + "/" + r2.AsistenciaRegistrada + " " + r2.Decision.DetalleTecnico);

                        ResultadoAcceso r1bis = puestoCont.RegistrarCargaContingencia(id, h1, ini, fin, "Hoja de contingencia 1, línea 1 (repetida)");
                        ResultadoAcceso r1cerca = puestoCont.RegistrarCargaContingencia(id, h1.AddMinutes(3), ini, fin, "Hoja de contingencia 1, línea 9");
                        if (r1bis.AsistenciaRegistrada || !r1bis.YaRegistradaEnVentana || r1bis.AsistenciaId != r1.AsistenciaId || r1cerca.AsistenciaRegistrada || !r1cerca.YaRegistradaEnVentana)
                            throw new Exception("Cargar de nuevo la misma línea (o a 3 min) duplicó la entrada.");

                        // Un minuto de adelanto ya es futuro (comparación al instante exacto, sin tolerancia).
                        AssertLanza<ArgumentException>(() => puestoCont.RegistrarCargaContingencia(id, baseMin.AddMinutes(1), baseMin.AddHours(-1), baseMin.AddMinutes(1), "Hoja con un minuto de adelanto"));
                        AssertLanza<ArgumentException>(() => puestoCont.RegistrarCargaContingencia(id, baseMin.AddMinutes(20), baseMin.AddHours(-1), baseMin.AddMinutes(30), "Hoja con hora futura"));
                        AssertLanza<ArgumentException>(() => puestoCont.RegistrarCargaContingencia(id, baseMin.AddDays(-39), baseMin.AddDays(-40), baseMin.AddDays(-39).AddHours(2), "Hoja demasiado antigua"));
                        AssertLanza<ArgumentException>(() => puestoCont.RegistrarCargaContingencia(id, baseMin.AddHours(-5), ini, fin, "Hora fuera del periodo"));
                    }

                    if (ContarAsistencias(adminCs, id) != 2) throw new Exception("Se esperaban exactamente 2 entradas de contingencia, hay " + ContarAsistencias(adminCs, id));
                    string h1Sql = h1.ToString("yyyy-MM-ddTHH:mm:ss", CultureInfo.InvariantCulture);
                    string h2Sql = h2.ToString("yyyy-MM-ddTHH:mm:ss", CultureInfo.InvariantCulture);
                    long filasHora = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.Asistencias WHERE IdMiembro = " + id + " AND Origen = N'CONTINGENCIA' AND OperadorId = " + adminOperadorId +
                        " AND FechaHora IN ('" + h1Sql + "', '" + h2Sql + "') AND ABS(DATEDIFF(SECOND, FechaRegistroUtc, SYSUTCDATETIME())) < 300 AND DATEDIFF(MINUTE, FechaUtc, FechaRegistroUtc) >= 25;");
                    if (filasHora != 2) throw new Exception("Las entradas no conservan la hora declarada / la hora de carga (" + filasHora + ").");
                    long auditReg = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ASISTENCIA_CONTINGENCIA' AND resultado = N'EXITOSO' AND operadorId = " + adminOperadorId + " AND detalle LIKE N'%SocioId=" + id + ";%Resultado=REGISTRADA%HoraDeclarada=%Caida=%';");
                    long auditDup = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ASISTENCIA_CONTINGENCIA' AND detalle LIKE N'%SocioId=" + id + ";%DUPLICADA_EN_VENTANA%';");
                    long auditH1 = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ASISTENCIA_CONTINGENCIA' AND detalle LIKE N'%HoraDeclarada=" + h1.ToString("yyyy-MM-dd HH:mm", CultureInfo.InvariantCulture) + "%' AND motivo = N'Hoja de contingencia 1, línea 1';");
                    if (auditReg != 2 || auditDup != 2 || auditH1 != 1)
                        throw new Exception("Auditoría de contingencia: registradas=" + auditReg + ", duplicadas=" + auditDup + ", h1=" + auditH1);
                });

                Ejecutar(resultados, "SQL: contingencia evalúa la regla en la fecha de la hoja (plan vencido después de la entrada)", () =>
                {
                    long id = IdSocio(adminCs, "Socio Vencio Ayer");
                    using (SesionOperador.UsarContextoTemporal(opRecep, relojUtc))
                    {
                        ResultadoAcceso hoy = puestoA.RegistrarPorHuella(id);
                        if (hoy.Decision.Estado != EstadoDecisionAcceso.Vencido) throw new Exception("Hoy debería estar Vencido: " + hoy.Decision.Estado);
                    }
                    DateTime ayer = DateTime.MinValue;
                    using (SqlConnection conn = new SqlConnection(adminCs))
                    {
                        conn.Open();
                        using (SqlCommand cmd = new SqlCommand("SELECT CAST(DATEADD(DAY, -1, CAST(SYSDATETIME() AS DATE)) AS DATETIME);", conn)) ayer = (DateTime)cmd.ExecuteScalar();
                    }
                    using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                    {
                        ResultadoAcceso r = puestoCont.RegistrarCargaContingencia(id, ayer.AddHours(10), ayer.AddHours(8), ayer.AddHours(12), "Hoja de contingencia 2, línea 1");
                        if (r.Decision.Estado != EstadoDecisionAcceso.Admitir || !r.AsistenciaRegistrada)
                            throw new Exception("La entrada de ayer (plan vigente ayer) no se aceptó: " + r.Decision.Estado + " " + r.Decision.Motivo + " " + r.Decision.DetalleTecnico);
                    }
                });

                Ejecutar(resultados, "SQL: tras renovar, una entrada en papel cubierta por el plan anterior se acepta por el historial de pagos", () =>
                {
                    long id = IdSocio(adminCs, "Socio Historial");
                    long idPlan = Escalar(adminCs, "SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Base';");
                    DateTime hoy = DateTime.MinValue;
                    using (SqlConnection conn = new SqlConnection(adminCs))
                    {
                        conn.Open();
                        using (SqlCommand cmd = new SqlCommand("SELECT CAST(CAST(SYSDATETIME() AS DATE) AS DATETIME);", conn)) hoy = (DateTime)cmd.ExecuteScalar();
                    }
                    using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                    {
                        Miembro_Conexion caja = new Miembro_Conexion(adminCs);
                        // Plan anterior pagado hace 40 días (vigente hasta hace ~10 días) y renovación hoy (ya vencido: reinicia hoy).
                        if (!CobrarConResumen(caja, id, idPlan, hoy.AddDays(-40).AddHours(10)).Exitoso ||
                            !CobrarConResumen(caja, id, idPlan, hoy.AddHours(9)).Exitoso)
                            throw new Exception("No se pudieron registrar los pagos del escenario.");

                        DateTime declarada = hoy.AddDays(-15).AddHours(10);
                        using (SesionOperador.UsarContextoTemporal(opRecep, relojUtc))
                        {
                            ResultadoAcceso hoyHuella = puestoA.RegistrarPorHuella(id);
                            if (!hoyHuella.Decision.PuedeAdmitir) throw new Exception("Tras renovar hoy debería admitir: " + hoyHuella.Decision.Estado);
                        }
                        ResultadoAcceso r = puestoCont.RegistrarCargaContingencia(id, declarada, declarada.AddHours(-2), declarada.AddHours(2), "Hoja de contingencia 3, línea 1");
                        if (r.Decision.Estado != EstadoDecisionAcceso.Admitir || !r.AsistenciaRegistrada || r.RequiereRevision || !r.Decision.Motivo.Contains("historial de pagos"))
                            throw new Exception("La entrada cubierta por el plan anterior no se aceptó por historial: " + r.Decision.Estado + " " + r.Decision.Motivo + " " + r.Decision.DetalleTecnico + " revisar=" + r.RequiereRevision);
                    }
                    long fila = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.Asistencias WHERE IdMiembro = " + id + " AND Origen = N'CONTINGENCIA' AND RequiereRevision = 0;");
                    if (fila != 1) throw new Exception("No quedó la entrada histórica sin revisión (" + fila + ").");
                });

                Ejecutar(resultados, "SQL: sin historial que confirme la vigencia, la entrada en papel se registra «a revisar» y se audita (no se pierde)", () =>
                {
                    long id = IdSocio(adminCs, "Socio Sin Historial");
                    long idPlan = Escalar(adminCs, "SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Base';");
                    DateTime hoy = DateTime.MinValue;
                    using (SqlConnection conn = new SqlConnection(adminCs))
                    {
                        conn.Open();
                        using (SqlCommand cmd = new SqlCommand("SELECT CAST(CAST(SYSDATETIME() AS DATE) AS DATETIME);", conn)) hoy = (DateTime)cmd.ExecuteScalar();
                    }
                    using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                    {
                        // Plan anterior asignado sin pago (alta/edición) y renovación hoy: el plan actual empieza hoy.
                        if (!CobrarConResumen(new Miembro_Conexion(adminCs), id, idPlan, hoy.AddHours(9)).Exitoso)
                            throw new Exception("No se pudo registrar la renovación del escenario.");
                        DateTime declarada = hoy.AddDays(-15).AddHours(10);
                        ResultadoAcceso r = puestoCont.RegistrarCargaContingencia(id, declarada, declarada.AddHours(-2), declarada.AddHours(2), "Hoja de contingencia 3, línea 2");
                        if (!r.AsistenciaRegistrada || !r.RequiereRevision || r.Decision.PuedeAdmitir)
                            throw new Exception("Se esperaba entrada registrada «a revisar»: registrada=" + r.AsistenciaRegistrada + ", revisar=" + r.RequiereRevision + ", " + r.Decision.Estado + " " + r.Decision.DetalleTecnico);
                        if (PresentacionCargaHistorica.Describir(r).Titulo != "Entrada histórica registrada (a revisar)")
                            throw new Exception("La presentación no indica «a revisar».");
                    }
                    long fila = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.Asistencias WHERE IdMiembro = " + id + " AND Origen = N'CONTINGENCIA' AND RequiereRevision = 1;");
                    long audit = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ASISTENCIA_CONTINGENCIA' AND detalle LIKE N'%SocioId=" + id + ";%Decision=PendienteInicio%Resultado=REGISTRADA%Revision=A_REVISAR%';");
                    if (fila != 1 || audit != 1) throw new Exception("Fila a revisar=" + fila + ", auditoría=" + audit);
                });

                Ejecutar(resultados, "SQL (#39): Id de un admin con la sesión de servidor de recepción se rechaza (50097) y no deja filas ni auditoría", () =>
                {
                    long id = IdSocio(adminCs, "Socio Identidad");
                    DateTime ahora = DateTime.MinValue;
                    using (SqlConnection conn = new SqlConnection(adminCs))
                    {
                        conn.Open();
                        using (SqlCommand cmd = new SqlCommand("SELECT SYSDATETIME();", conn)) ahora = (DateTime)cmd.ExecuteScalar();
                    }
                    DateTime h = new DateTime(ahora.Year, ahora.Month, ahora.Day, ahora.Hour, ahora.Minute, 0).AddHours(-2);
                    long auditAntes = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ASISTENCIA_CONTINGENCIA';");

                    // El puesto declara ser el admin (Id y rol), pero la sesión del servidor es la de recepción.
                    OperadorAutenticado suplantado = new OperadorAutenticado(adminOperadorId, "admin.sql.asis", "Admin SQL Asistencia", RolOperador.Admin, relojUtc, false, tokenRecep);
                    OperadorAutenticado sinSesion = new OperadorAutenticado(adminOperadorId, "admin.sql.asis", "Admin SQL Asistencia", RolOperador.Admin, relojUtc);
                    foreach (OperadorAutenticado op in new[] { suplantado, sinSesion })
                    {
                        using (SesionOperador.UsarContextoTemporal(op, relojUtc))
                        {
                            AssertLanza<AutorizacionException>(() => puestoCont.RegistrarCargaContingencia(id, h, h.AddHours(-1), h.AddHours(1), "Hoja de contingencia 9, línea 1"));
                        }
                    }
                    if (ContarAsistencias(adminCs, id) != 0) throw new Exception("La sesión de recepción registró una entrada atribuida al admin.");
                    if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ASISTENCIA_CONTINGENCIA';") != auditAntes)
                        throw new Exception("El intento rechazado dejó auditoría de contingencia.");

                    // Con la sesión del admin sí se registra, atribuida al operador del token.
                    using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                    {
                        ResultadoAcceso r = puestoCont.RegistrarCargaContingencia(id, h, h.AddHours(-1), h.AddHours(1), "Hoja de contingencia 9, línea 2");
                        if (!r.AsistenciaRegistrada || r.FechaHoraServidor != h)
                            throw new Exception("Con la sesión del admin no se registró la entrada (o la hora devuelta no es la declarada): " + r.Decision.Estado + " " + r.FechaHoraServidor);
                    }
                    if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.Asistencias WHERE IdMiembro = " + id + " AND OperadorId = " + adminOperadorId + " AND OperadorUsuario = N'admin.sql.asis';") != 1)
                        throw new Exception("La entrada no quedó atribuida al operador del token.");

                    // Tras cerrar la sesión en el servidor, el mismo token deja de valer.
                    byte[] tokenEfimero = operadoresSql.AbrirSesionServidor("admin.sql.asis", "HASH_ASIS_TEST");
                    operadoresSql.CerrarSesionServidor(tokenEfimero);
                    using (SesionOperador.UsarContextoTemporal(new OperadorAutenticado(adminOperadorId, "admin.sql.asis", "Admin SQL Asistencia", RolOperador.Admin, relojUtc, false, tokenEfimero), relojUtc))
                    {
                        AssertLanza<AutorizacionException>(() => puestoCont.RegistrarCargaContingencia(id, h.AddMinutes(-30), h.AddHours(-1), h.AddHours(1), "Hoja de contingencia 9, línea 3"));
                    }
                    if (ContarAsistencias(adminCs, id) != 1) throw new Exception("Una sesión cerrada registró una entrada.");
                });

                Ejecutar(resultados, "SQL (#39): entrada en el pasado con fin de caída futuro se rechaza (no se mezcla con la hora futura)", () =>
                {
                    long id = IdSocio(adminCs, "Socio Identidad");
                    long antes = ContarAsistencias(adminCs, id);
                    DateTime ahora = DateTime.MinValue;
                    using (SqlConnection conn = new SqlConnection(adminCs))
                    {
                        conn.Open();
                        using (SqlCommand cmd = new SqlCommand("SELECT SYSDATETIME();", conn)) ahora = (DateTime)cmd.ExecuteScalar();
                    }
                    DateTime baseMin = new DateTime(ahora.Year, ahora.Month, ahora.Day, ahora.Hour, ahora.Minute, 0);
                    using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                    {
                        try
                        {
                            puestoCont.RegistrarCargaContingencia(id, baseMin.AddHours(-3), baseMin.AddHours(-4), baseMin.AddMinutes(30), "Hoja con fin de caída futuro");
                            throw new Exception("Una caída con fin futuro se aceptó.");
                        }
                        catch (ArgumentException ex)
                        {
                            if (ex.ParamName != "finCaida") throw new Exception("Se rechazó por otra causa (" + ex.ParamName + "): " + ex.Message);
                        }
                    }
                    if (ContarAsistencias(adminCs, id) != antes) throw new Exception("La caída con fin futuro dejó una entrada.");
                });

                Ejecutar(resultados, "SQL (#39): un pago fechado antes pero registrado después no confirma la vigencia: la entrada queda «a revisar»", () =>
                {
                    long id = IdSocio(adminCs, "Socio Orden Pagos");
                    long idPlan = Escalar(adminCs, "SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Base';");
                    DateTime hoy = DateTime.MinValue;
                    using (SqlConnection conn = new SqlConnection(adminCs))
                    {
                        conn.Open();
                        using (SqlCommand cmd = new SqlCommand("SELECT CAST(CAST(SYSDATETIME() AS DATE) AS DATETIME);", conn)) hoy = (DateTime)cmd.ExecuteScalar();
                    }
                    using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                    {
                        Miembro_Conexion caja = new Miembro_Conexion(adminCs);
                        // Primero se cobra hoy; DESPUÉS se registra un pago fechado hace 40 días. Ordenado por fecha, el pago
                        // antiguo «cubriría» hace 15 días, pero al aplicarse solo extendió el periodo que empieza hoy.
                        if (!CobrarConResumen(caja, id, idPlan, hoy.AddHours(9)).Exitoso ||
                            !CobrarConResumen(caja, id, idPlan, hoy.AddDays(-40).AddHours(10)).Exitoso)
                            throw new Exception("No se pudieron registrar los pagos del escenario.");
                        DateTime declarada = hoy.AddDays(-15).AddHours(10);
                        ResultadoAcceso r = puestoCont.RegistrarCargaContingencia(id, declarada, declarada.AddHours(-2), declarada.AddHours(2), "Hoja de contingencia 3, línea 3");
                        if (!r.AsistenciaRegistrada || !r.RequiereRevision || r.Decision.PuedeAdmitir)
                            throw new Exception("Se esperaba entrada «a revisar» (orden de pagos inconsistente): registrada=" + r.AsistenciaRegistrada + ", revisar=" + r.RequiereRevision + ", " + r.Decision.Estado + " " + r.Decision.Motivo);
                    }
                    if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.Asistencias WHERE IdMiembro = " + id + " AND Origen = N'CONTINGENCIA' AND RequiereRevision = 1;") != 1)
                        throw new Exception("No quedó la entrada marcada a revisar.");
                });

                Ejecutar(resultados, "SQL (#39 R1): asiento de RegistrarPagoHistorial (sin extender vigencia) queda excluido de la vigencia histórica y deja la entrada «a revisar»", () =>
                {
                    long id = IdSocio(adminCs, "Socio Pago Historial");
                    long idPlan = Escalar(adminCs, "SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Base';");
                    DateTime hoy = DateTime.MinValue;
                    using (SqlConnection conn = new SqlConnection(adminCs))
                    {
                        conn.Open();
                        using (SqlCommand cmd = new SqlCommand("SELECT CAST(CAST(SYSDATETIME() AS DATE) AS DATETIME);", conn)) hoy = (DateTime)cmd.ExecuteScalar();
                    }
                    using (SesionOperador.UsarContextoTemporal(opAdmin, relojUtc))
                    {
                        Miembro_Conexion caja = new Miembro_Conexion(adminCs);
                        bool okHist = caja.RegistrarPagoHistorial(idPlan, hoy.AddDays(-40).AddHours(10), 500m, id, CobroReferencia.GenerarNueva(), "Efectivo");
                        if (!okHist) throw new Exception("No se pudo registrar el asiento de RegistrarPagoHistorial.");
                        long marcadosCero = Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE IdMiembro = " + id + " AND AplicaVigencia = 0 AND VigenciaInicioHistorico IS NULL;");
                        if (marcadosCero != 1) throw new Exception("El asiento de RegistrarPagoHistorial no quedó marcado con AplicaVigencia=0 (" + marcadosCero + ").");

                        DateTime declarada = hoy.AddDays(-15).AddHours(10);
                        ResultadoAcceso r = puestoCont.RegistrarCargaContingencia(id, declarada, declarada.AddHours(-2), declarada.AddHours(2), "Hoja de contingencia historial puro");
                        if (!r.AsistenciaRegistrada || !r.RequiereRevision || r.Decision.PuedeAdmitir)
                            throw new Exception("Un asiento de RegistrarPagoHistorial confirmó falsamente la vigencia: estado=" + r.Decision.Estado + ", revisar=" + r.RequiereRevision + ", motivo=" + r.Decision.Motivo);
                    }
                    if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.Asistencias WHERE IdMiembro = " + id + " AND Origen = N'CONTINGENCIA' AND RequiereRevision = 1;") != 1)
                        throw new Exception("No quedó registrada la entrada «a revisar» para Socio Pago Historial.");
                });

                Ejecutar(resultados, "SQL (#39 R1): con el login restringido, flujos legítimos de ServicioOperadores (login PBKDF2, alta, edición, reset y cambio propio) pasan por SPs sin leer claveHash; suplantación rechazada", () =>
                {
                    // 1) Bootstrap de admin real PBKDF2 por DBA (igual que scripts/Initialize-FirstAdmin.ps1).
                    const string claveAdminReal = "AdminReal#2026!";
                    const string claveRecepTemp = "RecepTemp#2026!";
                    const string claveRecepReset = "RecepReset#2026!";
                    const string claveRecepPropia = "RecepPropia#2026!";
                    ClaveHashResultado hAdmin = ClaveHasher.GenerarHash(claveAdminReal);
                    long idAdminReal;
                    using (SqlConnection conn = new SqlConnection(adminCs))
                    {
                        conn.Open();
                        using (SqlCommand cmd = new SqlCommand(@"
                            INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal, claveIteraciones, claveAlgoritmo, activo, requiereCambioClave)
                            OUTPUT INSERTED.id
                            VALUES (N'admin.r1.real', N'Admin R1 Real', N'admin', @H, @S, @I, @A, 1, 0);", conn))
                        {
                            cmd.Parameters.Add("@H", SqlDbType.NVarChar, 256).Value = hAdmin.HashBase64;
                            cmd.Parameters.Add("@S", SqlDbType.NVarChar, 128).Value = hAdmin.SalBase64;
                            cmd.Parameters.Add("@I", SqlDbType.Int).Value = hAdmin.Iteraciones;
                            cmd.Parameters.Add("@A", SqlDbType.NVarChar, 40).Value = hAdmin.Algoritmo;
                            idAdminReal = Convert.ToInt64(cmd.ExecuteScalar(), CultureInfo.InvariantCulture);
                        }
                    }

                    Operadores_conexion opsRuntime = new Operadores_conexion(runtimeCs, CrearImpersonacion(impersonarUsuario));
                    ServicioOperadores svcOps = new ServicioOperadores(opsRuntime, new ControlIntentosLogin());
                    Autorizacion.ConfigurarValidadorOperador(id => opsRuntime.ObtenerPorId(id));
                    try
                    {
                        // 2) Login con clave errónea falla.
                        ResultadoAutenticacion bad = svcOps.Autenticar("admin.r1.real", "ClaveErronea#999", relojUtc);
                        if (bad.Exito) throw new Exception("Login con contraseña errónea devolvió éxito.");

                        // 3) Login legítimo como admin con login restringido (usa usp_Operador_ObtenerParametrosClave + usp_SesionOperador_Abrir).
                        ResultadoAutenticacion okA = svcOps.Autenticar("admin.r1.real", claveAdminReal, relojUtc);
                        if (!okA.Exito || okA.Operador == null || okA.Operador.Id != idAdminReal || !okA.Operador.TieneSesionServidor)
                            throw new Exception("Login legítimo de admin con rol restringido falló: " + okA.MensajeError);
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'SESION_LOGIN' AND operadorId = " + idAdminReal + " AND resultado = N'EXITOSO';") < 1)
                            throw new Exception("usp_SesionOperador_Abrir no auditó SESION_LOGIN.");

                        // 4) Alta de operador por admin vía usp_Operador_Crear.
                        OperadorResumen nuevaRecep = svcOps.CrearOperador("recep.r1.real", "Recepcion R1 Real", RolOperador.Recepcion, claveRecepTemp, true, relojUtc);
                        if (nuevaRecep == null || nuevaRecep.Id <= 0)
                            throw new Exception("CrearOperador por admin no devolvió cuenta creada.");
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'OPERADOR_CREAR' AND entidadId = " + nuevaRecep.Id + " AND operadorId = " + idAdminReal + ";") != 1)
                            throw new Exception("usp_Operador_Crear no auditó atómicamente.");

                        // 5) Edición de nombre/estado/rol vía usp_Operador_ActualizarPerfil.
                        OperadorResumen editada = svcOps.EditarOperador(nuevaRecep.Id, "Recepcion R1 Editada", RolOperador.Recepcion, true, relojUtc);
                        if (editada.NombreCompleto != "Recepcion R1 Editada")
                            throw new Exception("EditarOperador no actualizó el nombre.");
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'OPERADOR_EDITAR' AND entidadId = " + nuevaRecep.Id + " AND operadorId = " + idAdminReal + ";") != 1)
                            throw new Exception("usp_Operador_ActualizarPerfil no auditó atómicamente.");

                        // 6) Restablecimiento de clave por admin vía usp_Operador_RestablecerClave.
                        svcOps.RestablecerClave(nuevaRecep.Id, claveRecepReset, true, relojUtc);
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'OPERADOR_RESTABLECER_CLAVE' AND entidadId = " + nuevaRecep.Id + " AND operadorId = " + idAdminReal + ";") != 1)
                            throw new Exception("usp_Operador_RestablecerClave no auditó atómicamente.");

                        svcOps.CerrarSesion(false, relojUtc);

                        // 7) Login de recepción con la contraseña restablecida + cambio propio (usp_Operador_CambiarClavePropia).
                        ResultadoAutenticacion okR = svcOps.Autenticar("recep.r1.real", claveRecepReset, relojUtc);
                        if (!okR.Exito || okR.Operador == null || !okR.Operador.TieneSesionServidor)
                            throw new Exception("Login de recepción tras reset falló: " + okR.MensajeError);

                        // Contraseña actual incorrecta rechazada en servidor.
                        AssertLanza<InvalidOperationException>(() => svcOps.CambiarClavePropia("OtraClave#123", claveRecepPropia, relojUtc));
                        // Cambio propio legítimo.
                        svcOps.CambiarClavePropia(claveRecepReset, claveRecepPropia, relojUtc);
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'OPERADOR_CAMBIAR_CLAVE' AND entidadId = " + nuevaRecep.Id + " AND operadorId = " + nuevaRecep.Id + ";") != 1)
                            throw new Exception("usp_Operador_CambiarClavePropia no auditó atómicamente.");

                        // Suplantación: identidad en memoria dice admin pero token de servidor es de recepción -> 50081 -> AutorizacionException.
                        byte[] tokenRecepReal = okR.Operador.TokenSesionServidor;
                        using (SesionOperador.UsarContextoTemporal(new OperadorAutenticado(idAdminReal, "admin.r1.real", "Admin R1 Real", RolOperador.Admin, relojUtc, false, tokenRecepReal), relojUtc))
                        {
                            ClaveHashResultado hTmp = ClaveHasher.GenerarHash("ClaveIntruso#2026!");
                            EventoAuditoria evDummy = Auditoria.ConstruirEvento(CategoriaAuditoria.Operador, OperacionAuditoria.OperadorCrear, "Operador", null, null, "dummy", ResultadoAuditoria.Exitoso, relojUtc, SesionOperador.Actual);
                            AssertLanza<AutorizacionException>(() => opsRuntime.Crear("intruso.r1", "Intruso", RolOperador.Admin, hTmp, false, idAdminReal, relojUtc, evDummy));
                            AssertLanza<AutorizacionException>(() => opsRuntime.ActualizarPerfilConProteccionUltimoAdmin(nuevaRecep.Id, "Hack", RolOperador.Admin, true, relojUtc, evDummy));
                            AssertLanza<AutorizacionException>(() => opsRuntime.ActualizarClave(idAdminReal, hTmp, false, relojUtc, evDummy));
                        }

                        svcOps.CerrarSesion(false, relojUtc);

                        // Tras cambio propio, la clave anterior ya no abre sesión y la nueva sí.
                        if (svcOps.Autenticar("recep.r1.real", claveRecepReset, relojUtc).Exito)
                            throw new Exception("La clave anterior de recepción siguió abriendo sesión tras CambiarClavePropia.");
                        ResultadoAutenticacion okR2 = svcOps.Autenticar("recep.r1.real", claveRecepPropia, relojUtc);
                        if (!okR2.Exito) throw new Exception("La nueva clave propia de recepción no abrió sesión: " + okR2.MensajeError);
                        svcOps.CerrarSesion(false, relojUtc);
                    }
                    finally
                    {
                        SesionOperador.Cerrar();
                        Autorizacion.ConfigurarValidadorOperador(id => id == recepcionOperadorId
                            ? new OperadorResumen(id, "recep.sql.asis", "Recepcion SQL Asistencia", RolOperador.Recepcion, true, false, relojUtc)
                            : new OperadorResumen(id, "admin.sql.asis", "Admin SQL Asistencia", RolOperador.Admin, true, false, relojUtc));
                    }
                });

                Ejecutar(resultados, "SQL (#39 R1+R2): camino real de cierre revoca síncronamente; fallo persiste SHA-256 y reintenta al siguiente inicio; expiración deslizante de 12 min con tope de 12 h; si la renovación devuelve false la app cierra la sesión", () =>
                {
                    string archivoTmp = Path.Combine(Path.GetTempPath(), "revocar_sql_" + Guid.NewGuid().ToString("N") + ".txt");
                    string rutaPrevia = SesionOperador.RutaArchivoPendientesRevocacion;
                    TimeSpan intPrevio = SesionOperador.IntervaloRenovacionServidor;
                    Operadores_conexion opsRuntime = new Operadores_conexion(runtimeCs, CrearImpersonacion(impersonarUsuario));
                    ServicioOperadores svcOps = new ServicioOperadores(opsRuntime, new ControlIntentosLogin());
                    Autorizacion.ConfigurarValidadorOperador(id => opsRuntime.ObtenerPorId(id));
                    try
                    {
                        SesionOperador.RutaArchivoPendientesRevocacion = archivoTmp;
                        SesionOperador.LimpiarPendientesRevocacionEnMemoriaYDisco();

                        // 1) Abrir sesión real y verificar ventana inicial de 10 min (600 s) y tope de 12 h.
                        ResultadoAutenticacion r1 = svcOps.Autenticar("admin.r1.real", "AdminReal#2026!", relojUtc);
                        if (!r1.Exito || r1.Operador == null || !r1.Operador.TieneSesionServidor)
                            throw new Exception("No se pudo abrir sesión real para prueba de cierre.");
                        byte[] tok1 = r1.Operador.TokenSesionServidor;
                        string hash1Hex;
                        using (SHA256 sha = SHA256.Create()) hash1Hex = "0x" + BitConverter.ToString(sha.ComputeHash(tok1)).Replace("-", "");

                        long ventanaSegs = Escalar(adminCs, "SELECT DATEDIFF(SECOND, EmitidaUtc, ExpiraUtc) FROM dbo.SesionesOperador WHERE TokenHash = " + hash1Hex + ";");
                        long topeHoras = Escalar(adminCs, "SELECT DATEDIFF(HOUR, EmitidaUtc, ExpiracionAbsolutaUtc) FROM dbo.SesionesOperador WHERE TokenHash = " + hash1Hex + ";");
                        if (ventanaSegs != 720 || topeHoras != 12 || SesionOperador.VentanaDeslizanteServidor < SesionOperador.TiempoInactividadPorDefecto + SesionOperador.IntervaloRenovacionPorDefecto)
                            throw new Exception("La sesión no nació con ventana deslizante de 12 min (>= bloqueo local 10 min + renovación 2 min) y tope de 12 h: segs=" + ventanaSegs + ", h=" + topeHoras);

                        // 2) Camino real de cierre voluntario (logout): inmediatamente al regresar ya está cerrada en SQL (sin sleep).
                        svcOps.CerrarSesion(porInactividad: false, ahoraUtc: relojUtc);
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.SesionesOperador WHERE TokenHash = " + hash1Hex + " AND CerradaUtc IS NOT NULL;") != 1)
                            throw new Exception("CerrarSesion (logout) no revocó de forma síncrona la sesión en SQL.");

                        // 3) Camino real de bloqueo por inactividad: revoca síncronamente.
                        ResultadoAutenticacion r2 = svcOps.Autenticar("admin.r1.real", "AdminReal#2026!", relojUtc);
                        byte[] tok2 = r2.Operador.TokenSesionServidor;
                        string hash2Hex;
                        using (SHA256 sha = SHA256.Create()) hash2Hex = "0x" + BitConverter.ToString(sha.ComputeHash(tok2)).Replace("-", "");
                        svcOps.CerrarSesion(porInactividad: true, ahoraUtc: relojUtc);
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.SesionesOperador WHERE TokenHash = " + hash2Hex + " AND CerradaUtc IS NOT NULL;") != 1)
                            throw new Exception("CerrarSesion (bloqueo por inactividad) no revocó de forma síncrona la sesión en SQL.");

                        // 4) Fallo al cerrar: registra SHA-256 en disco; tras simular reinicio, el siguiente inicio/conexión la revoca en SQL.
                        ResultadoAutenticacion r3 = svcOps.Autenticar("admin.r1.real", "AdminReal#2026!", relojUtc);
                        byte[] tok3 = r3.Operador.TokenSesionServidor;
                        string hash3Hex;
                        using (SHA256 sha = SHA256.Create()) hash3Hex = "0x" + BitConverter.ToString(sha.ComputeHash(tok3)).Replace("-", "");
                        SesionOperador.CerradorSesionServidor = t => { throw new IOException("Fallo de red simulado al cerrar"); };
                        svcOps.CerrarSesion(porInactividad: false, ahoraUtc: relojUtc);
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.SesionesOperador WHERE TokenHash = " + hash3Hex + " AND CerradaUtc IS NULL;") != 1)
                            throw new Exception("La sesión debió quedar abierta en SQL tras el fallo simulado.");
                        SesionOperador.LimpiarSoloMemoriaPendientesParaPruebas();
                        int revocados = SesionOperador.ReintentarRevocacionesPendientes(h => opsRuntime.CerrarSesionServidorPorHash(h));
                        if (revocados != 1 || Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.SesionesOperador WHERE TokenHash = " + hash3Hex + " AND CerradaUtc IS NOT NULL;") != 1)
                            throw new Exception("El reintento tras reinicio no revocó la sesión pendiente en SQL (revocados=" + revocados + ").");

                        // 5) Expiración deslizante: simular que quedan 2 min -> RegistrarActividad extiende ~12 min; si expiró se rechaza y la app cierra la sesión.
                        ResultadoAutenticacion r4 = svcOps.Autenticar("admin.r1.real", "AdminReal#2026!", relojUtc);
                        byte[] tok4 = r4.Operador.TokenSesionServidor;
                        string hash4Hex;
                        using (SHA256 sha = SHA256.Create()) hash4Hex = "0x" + BitConverter.ToString(sha.ComputeHash(tok4)).Replace("-", "");
                        Ejecutar(adminCs, "UPDATE dbo.SesionesOperador SET ExpiraUtc = DATEADD(MINUTE, 2, SYSUTCDATETIME()) WHERE TokenHash = " + hash4Hex + ";");
                        SesionOperador.IntervaloRenovacionServidor = TimeSpan.Zero;
                        if (!SesionOperador.RegistrarActividad(relojUtc.AddMinutes(3)))
                            throw new Exception("RegistrarActividad no renovó sesión local vigente.");
                        long restanteDespues = Escalar(adminCs, "SELECT DATEDIFF(SECOND, SYSUTCDATETIME(), ExpiraUtc) FROM dbo.SesionesOperador WHERE TokenHash = " + hash4Hex + ";");
                        if (restanteDespues < 660 || restanteDespues > 725)
                            throw new Exception("La expiración deslizante no se extendió a ~12 min tras actividad: restante=" + restanteDespues + "s.");

                        // Tope absoluto: con 3 min de vida absoluta restante, la renovación no pasa del tope (ExpiraUtc = ExpiracionAbsolutaUtc).
                        Ejecutar(adminCs, "UPDATE dbo.SesionesOperador SET ExpiracionAbsolutaUtc = DATEADD(MINUTE, 3, SYSUTCDATETIME()), ExpiraUtc = DATEADD(MINUTE, 1, SYSUTCDATETIME()) WHERE TokenHash = " + hash4Hex + ";");
                        if (!opsRuntime.RenovarSesionServidor(tok4))
                            throw new Exception("usp_SesionOperador_Renovar no renovó una sesión vigente cerca del tope absoluto.");
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.SesionesOperador WHERE TokenHash = " + hash4Hex + " AND ExpiraUtc = ExpiracionAbsolutaUtc AND DATEDIFF(SECOND, SYSUTCDATETIME(), ExpiraUtc) <= 180;") != 1)
                            throw new Exception("La renovación sobrepasó el tope absoluto de la sesión.");

                        // Simular >10 min inactiva en SQL: renovación devuelve false y el procedimiento rechaza con 50097.
                        // Se envejece la sesión de forma coherente (emitida hace 20 min, última actividad hace 10 min 5 s) para respetar CK_SesionesOperador_Expira (ExpiraUtc > EmitidaUtc).
                        Ejecutar(adminCs, "UPDATE dbo.SesionesOperador SET EmitidaUtc = DATEADD(MINUTE, -20, SYSUTCDATETIME()), UltimaActividadUtc = DATEADD(SECOND, -605, SYSUTCDATETIME()), ExpiraUtc = DATEADD(SECOND, -5, SYSUTCDATETIME()) WHERE TokenHash = " + hash4Hex + ";");
                        if (opsRuntime.RenovarSesionServidor(tok4))
                            throw new Exception("usp_SesionOperador_Renovar renovó una sesión ya expirada por inactividad.");

                        // (#39 R2) Estado de la app: la renovación real devuelve false -> RegistrarActividad lo refleja, la sesión queda
                        // finalizada con el motivo del servidor y la siguiente operación la cierra (mismo flujo que la inactividad).
                        if (SesionOperador.RegistrarActividad(relojUtc.AddMinutes(4)))
                            throw new Exception("RegistrarActividad ignoró el false de la renovación en el servidor.");
                        if (!SesionOperador.EstaInactiva(null, relojUtc.AddMinutes(4)) || SesionOperador.MotivoFinSesion != SesionOperador.MotivoFinServidor)
                            throw new Exception("La app no marcó la sesión como finalizada por el servidor: motivo=" + (SesionOperador.MotivoFinSesion ?? "(null)"));
                        string msgBloqueo = null;
                        try { Autorizacion.ExigirAutenticado("Operación tras rechazo del servidor"); }
                        catch (AutorizacionException exB) { msgBloqueo = exB.Message; }
                        if (msgBloqueo != SesionOperador.MotivoFinServidor || SesionOperador.Actual != null)
                            throw new Exception("Tras el rechazo del servidor la app no bloqueó/cerró la sesión: mensaje=" + (msgBloqueo ?? "(sin excepción)") + ", sesión local abierta=" + (SesionOperador.Actual != null));
                        DateTime ahoraSrv = DateTime.MinValue;
                        using (SqlConnection conn = new SqlConnection(adminCs))
                        {
                            conn.Open();
                            using (SqlCommand cmd = new SqlCommand("SELECT SYSDATETIME();", conn)) ahoraSrv = (DateTime)cmd.ExecuteScalar();
                        }
                        DateTime hExp = new DateTime(ahoraSrv.Year, ahoraSrv.Month, ahoraSrv.Day, ahoraSrv.Hour, ahoraSrv.Minute, 0).AddHours(-2);
                        long idSoc = IdSocio(adminCs, "Socio Identidad");
                        AssertLanza<AutorizacionException>(() => puestoCont.RegistrarCargaContingencia(idSoc, hExp, hExp.AddHours(-1), hExp.AddHours(1), "Hoja con sesión expirada"));
                        SesionOperador.Cerrar();
                    }
                    finally
                    {
                        SesionOperador.Cerrar();
                        SesionOperador.LimpiarPendientesRevocacionEnMemoriaYDisco();
                        SesionOperador.RutaArchivoPendientesRevocacion = rutaPrevia;
                        SesionOperador.IntervaloRenovacionServidor = intPrevio;
                        Autorizacion.ConfigurarValidadorOperador(id => id == recepcionOperadorId
                            ? new OperadorResumen(id, "recep.sql.asis", "Recepcion SQL Asistencia", RolOperador.Recepcion, true, false, relojUtc)
                            : new OperadorResumen(id, "admin.sql.asis", "Admin SQL Asistencia", RolOperador.Admin, true, false, relojUtc));
                    }
                });

                Ejecutar(resultados, "SQL (#125): quien inicia sesión no espera por la revocación en curso de la sesión anterior ni por su reintento, y ninguna se pierde", () =>
                {
                    string rutaPrevia = SesionOperador.RutaArchivoPendientesRevocacion;
                    TimeSpan timeoutPrevio = SesionOperador.TimeoutRevocacionServidor;
                    Action<SqlConnection> impersonar = CrearImpersonacion(impersonarUsuario);
                    int hiloPrueba = Thread.CurrentThread.ManagedThreadId;
                    using (ManualResetEventSlim sql = new ManualResetEventSlim(true))
                    {
                        // Solo se detiene lo que se hace en otro hilo: la revocación en curso y su reintento.
                        Operadores_conexion ops = new Operadores_conexion(runtimeCs, conn =>
                        {
                            if (Thread.CurrentThread.ManagedThreadId != hiloPrueba) sql.Wait(60000);
                            if (impersonar != null) impersonar(conn);
                        });
                        ServicioOperadores servicio = new ServicioOperadores(ops, new ControlIntentosLogin());
                        try
                        {
                            SesionOperador.RutaArchivoPendientesRevocacion = Path.Combine(Path.GetTempPath(), "gym_reintento_" + Guid.NewGuid().ToString("N") + ".txt");
                            SesionOperador.LimpiarPendientesRevocacionEnMemoriaYDisco();
                            // Muy por encima de lo que tarda en derivarse la clave.
                            SesionOperador.TimeoutRevocacionServidor = TimeSpan.FromSeconds(30);
                            ResultadoAutenticacion sale = servicio.Autenticar("admin.r1.real", "AdminReal#2026!", relojUtc);
                            if (!sale.Exito) throw new Exception("No se abrió la primera sesión: " + sale.MensajeError);
                            string hash;
                            using (SHA256 sha = SHA256.Create()) hash = "0x" + BitConverter.ToString(sha.ComputeHash(sale.Operador.TokenSesionServidor)).Replace("-", "");
                            ServicioOperadores.EsperarCierresEnCurso(TimeSpan.FromSeconds(10));

                            sql.Reset();
                            servicio.CerrarSesionSinEsperar(false, relojUtc);
                            System.Diagnostics.Stopwatch espera = System.Diagnostics.Stopwatch.StartNew();
                            ResultadoAutenticacion entra = servicio.Autenticar("admin.r1.real", "AdminReal#2026!", relojUtc);
                            espera.Stop();
                            if (!entra.Exito || espera.ElapsedMilliseconds >= 20000) throw new Exception("El inicio de sesión esperó a la revocación anterior: éxito=" + entra.Exito + ", ms=" + espera.ElapsedMilliseconds);
                            if (SesionOperador.ContarPendientesRevocacion() != 1) throw new Exception("La revocación en curso dejó de estar pendiente.");

                            sql.Set();
                            if (!ServicioOperadores.EsperarCierresEnCurso(TimeSpan.FromSeconds(20))) throw new Exception("La revocación o su reintento no terminaron.");
                            if (SesionOperador.ContarPendientesRevocacion() != 0 || Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.SesionesOperador WHERE TokenHash = " + hash + " AND CerradaUtc IS NOT NULL;") != 1)
                                throw new Exception("La sesión anterior no quedó revocada al volver SQL.");

                            // Pendiente de antes, sin ningún cierre en curso: el inicio de sesión la reintenta.
                            SesionOperador.CerradorSesionServidor = t => { throw new IOException("Fallo de red simulado al cerrar"); };
                            using (SHA256 sha = SHA256.Create()) hash = "0x" + BitConverter.ToString(sha.ComputeHash(entra.Operador.TokenSesionServidor)).Replace("-", "");
                            servicio.CerrarSesion(false, relojUtc);
                            if (SesionOperador.ContarPendientesRevocacion() != 1) throw new Exception("El cierre fallido no quedó pendiente.");
                            servicio.Autenticar("admin.r1.real", "clave equivocada", relojUtc);
                            if (!ServicioOperadores.EsperarCierresEnCurso(TimeSpan.FromSeconds(20)) || SesionOperador.ContarPendientesRevocacion() != 0
                                || Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.SesionesOperador WHERE TokenHash = " + hash + " AND CerradaUtc IS NOT NULL;") != 1)
                                throw new Exception("El inicio de sesión no reintentó la revocación pendiente.");
                        }
                        finally
                        {
                            sql.Set();
                            ServicioOperadores.EsperarCierresEnCurso(TimeSpan.FromSeconds(20));
                            SesionOperador.Cerrar();
                            SesionOperador.LimpiarPendientesRevocacionEnMemoriaYDisco();
                            SesionOperador.RutaArchivoPendientesRevocacion = rutaPrevia;
                            SesionOperador.TimeoutRevocacionServidor = timeoutPrevio;
                        }
                    }
                });

                Ejecutar(resultados, "SQL: entrada manual sin sesión no toca SQL (AutorizacionException) y no deja filas", () =>
                {
                    SesionOperador.Cerrar();
                    long id = IdSocio(adminCs, "Socio Atomicidad");
                    AssertLanza<AutorizacionException>(() => puestoA.RegistrarManual(id, "Lector sin respuesta en recepción"));
                    AssertLanza<AutorizacionException>(() => puestoA.RegistrarPorHuella(id));
                    if (ContarAsistencias(adminCs, id) != 0) throw new Exception("Se registró asistencia sin sesión.");
                });

                Ejecutar(resultados, "SQL (#68 punto 2 + #47 Bloqueante 3): huella a 9:59 bloqueada no registra si la sesión se cierra, caduca o se revoca en SQL; con intervalo de renovación vencido la huella NUNCA desliza ExpiraUtc ni UltimaActividadUtc, detecta revocación sin renovar y la manual sí renueva", () =>
                {
                    DateTime relojControl = relojUtc;
                    TimeSpan intervaloPrev = SesionOperador.IntervaloRenovacionServidor;
                    Action<byte[]> cerradorPrev = SesionOperador.CerradorSesionServidor;
                    Func<byte[], bool> renovadorPrev = SesionOperador.RenovadorSesionServidor;
                    Func<byte[], bool> verificadorPrev = SesionOperador.VerificadorVigenciaSesionServidor;
                    long idOp68 = 0L;
                    int renovacionesSql = 0;
                    try
                    {
                        SesionOperador.ConfigurarRelojUtc(() => relojControl);
                        SesionOperador.IntervaloRenovacionServidor = TimeSpan.FromMinutes(10);
                        SesionOperador.CerradorSesionServidor = t => operadoresSql.CerrarSesionServidor(t);
                        SesionOperador.RenovadorSesionServidor = t => { Interlocked.Increment(ref renovacionesSql); return operadoresSql.RenovarSesionServidor(t); };
                        SesionOperador.VerificadorVigenciaSesionServidor = t => operadoresSql.ConsultarVigenciaSesionServidor(t);

                        Ejecutar(adminCs, @"
                            DECLARE @Hoy DATE = CAST(SYSDATETIME() AS DATE);
                            DECLARE @Plan BIGINT = (SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Base');
                            INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia) VALUES
                                (N'Socio Carrera 68 Cierre', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan),
                                (N'Socio Carrera 68 Inactividad', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan),
                                (N'Socio Carrera 68 Revocacion', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan),
                                (N'Socio Carrera 68 ManualRen', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan);
                            INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal)
                            VALUES (N'recep.carrera68', N'Recepcion Carrera 68', N'recepcion', N'HASH_CARRERA68', N'SAL_CARRERA68');");

                        long idCierre = IdSocio(adminCs, "Socio Carrera 68 Cierre");
                        long idInact = IdSocio(adminCs, "Socio Carrera 68 Inactividad");
                        long idRevoc = IdSocio(adminCs, "Socio Carrera 68 Revocacion");
                        long idManualRen = IdSocio(adminCs, "Socio Carrera 68 ManualRen");
                        idOp68 = Escalar(adminCs, "SELECT id FROM dbo.Operadores WHERE usuario = N'recep.carrera68';");

                        Autorizacion.ConfigurarValidadorOperador(id =>
                        {
                            if (id == idOp68) return new OperadorResumen(id, "recep.carrera68", "Recepcion Carrera 68", RolOperador.Recepcion, true, false, relojUtc);
                            if (id == recepcionOperadorId) return new OperadorResumen(id, "recep.sql.asis", "Recepcion SQL Asistencia", RolOperador.Recepcion, true, false, relojUtc);
                            return new OperadorResumen(id, "admin.sql.asis", "Admin SQL Asistencia", RolOperador.Admin, true, false, relojUtc);
                        });

                        Func<long, OperadorAutenticado, Action, Tuple<AutorizacionException, bool>> ejecutarCarreraBloqueo = (idSocio, opCaso, accionDuranteBloqueo) =>
                        {
                            relojControl = relojUtc.AddMinutes(9).AddSeconds(59);
                            using (SesionOperador.UsarContextoTemporal(opCaso, relojUtc))
                            {
                                using (SqlConnection connLock = new SqlConnection(adminCs))
                                {
                                    connLock.Open();
                                    using (SqlTransaction txLock = connLock.BeginTransaction())
                                    {
                                        int lockSpid;
                                        using (SqlCommand cmdLock = new SqlCommand("UPDATE dbo.Miembros SET telefono = telefono WHERE id = @Id; SELECT CAST(@@SPID AS INT);", connLock, txLock))
                                        {
                                            cmdLock.Parameters.Add("@Id", SqlDbType.BigInt).Value = idSocio;
                                            lockSpid = Convert.ToInt32(cmdLock.ExecuteScalar(), CultureInfo.InvariantCulture);
                                        }

                                        Task<ResultadoAcceso> tarea = Task.Run(() => puestoA.RegistrarPorHuella(idSocio));
                                        DateTime limite = DateTime.UtcNow.AddSeconds(10);
                                        bool bloqueada = false;
                                        while (DateTime.UtcNow < limite)
                                        {
                                            if (tarea.IsCompleted)
                                            {
                                                txLock.Rollback();
                                                Exception early = tarea.Exception != null ? tarea.Exception.GetBaseException() : null;
                                                throw new Exception("La lectura terminó antes de esperar el bloqueo SQL: " + (early != null ? early.GetType().Name + ": " + early.Message : "sin excepción"));
                                            }

                                            if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM sys.dm_exec_requests WHERE blocking_session_id = " + lockSpid.ToString(CultureInfo.InvariantCulture) + ";") >= 1)
                                            {
                                                bloqueada = true;
                                                break;
                                            }

                                            Thread.Sleep(25);
                                        }

                                        if (!bloqueada)
                                        {
                                            txLock.Rollback();
                                            throw new Exception("No se observó a la lectura esperando el bloqueo SQL sobre dbo.Miembros.");
                                        }

                                        try
                                        {
                                            accionDuranteBloqueo();
                                        }
                                        finally
                                        {
                                            txLock.Rollback();
                                        }

                                        AutorizacionException authEx = null;
                                        try
                                        {
                                            if (!tarea.Wait(TimeSpan.FromSeconds(15)))
                                            {
                                                throw new Exception("La lectura no terminó tras liberar el bloqueo SQL.");
                                            }
                                        }
                                        catch (AggregateException agg)
                                        {
                                            authEx = agg.GetBaseException() as AutorizacionException;
                                            if (authEx == null) throw;
                                        }

                                        return Tuple.Create(authEx, SesionOperador.Actual == null);
                                    }
                                }
                            }
                        };

                        // 1) Cierre local (simula MonitorInactividad a los 10:00) mientras espera el bloqueo sobre dbo.Miembros.
                        byte[] tok68a = operadoresSql.AbrirSesionServidor("recep.sql.asis", "HASH_RECEP_ASIS");
                        string hash68aHex;
                        using (SHA256 sha = SHA256.Create()) hash68aHex = "0x" + BitConverter.ToString(sha.ComputeHash(tok68a)).Replace("-", "");
                        OperadorAutenticado op68a = new OperadorAutenticado(recepcionOperadorId, "recep.sql.asis", "Recepcion SQL Asistencia", RolOperador.Recepcion, relojUtc, false, tok68a);
                        Task cerrarAsincrono = null;
                        Tuple<AutorizacionException, bool> r1 = ejecutarCarreraBloqueo(idCierre, op68a, () =>
                        {
                            relojControl = relojUtc.AddMinutes(10);
                            cerrarAsincrono = Task.Run(() => SesionOperador.Cerrar());
                            DateTime limC = DateTime.UtcNow.AddSeconds(5);
                            while (DateTime.UtcNow < limC && SesionOperador.Actual != null) Thread.Sleep(10);
                            if (SesionOperador.Actual != null) throw new Exception("Caso 1: SesionOperador.Cerrar no marcó la sesión local como cerrada.");
                        });
                        if (cerrarAsincrono == null || !cerrarAsincrono.Wait(TimeSpan.FromSeconds(10))) throw new Exception("Caso 1: Cerrar() no finalizó tras liberar el bloqueo.");
                        if (r1.Item1 == null || !r1.Item2) throw new Exception("Caso 1 (cierre local): no lanzó AutorizacionException o la sesión siguió abierta.");
                        if (ContarAsistencias(adminCs, idCierre) != 0) throw new Exception("Caso 1 (cierre local): se registró asistencia tras cerrarse la sesión.");
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.SesionesOperador WHERE TokenHash = " + hash68aHex + " AND CerradaUtc IS NOT NULL;") != 1)
                            throw new Exception("Caso 1 (cierre local): la sesión no quedó revocada en dbo.SesionesOperador.");

                        // 2) Caducidad por inactividad (el reloj cruza 10:00 antes de que dispare el monitor) mientras espera el bloqueo SQL.
                        byte[] tok68b = operadoresSql.AbrirSesionServidor("recep.sql.asis", "HASH_RECEP_ASIS");
                        string hash68bHex;
                        using (SHA256 sha = SHA256.Create()) hash68bHex = "0x" + BitConverter.ToString(sha.ComputeHash(tok68b)).Replace("-", "");
                        OperadorAutenticado op68b = new OperadorAutenticado(recepcionOperadorId, "recep.sql.asis", "Recepcion SQL Asistencia", RolOperador.Recepcion, relojUtc, false, tok68b);
                        Tuple<AutorizacionException, bool> r2 = ejecutarCarreraBloqueo(idInact, op68b, () =>
                        {
                            relojControl = relojUtc.AddMinutes(10).AddSeconds(1);
                        });
                        if (r2.Item1 == null || !r2.Item2) throw new Exception("Caso 2 (inactividad sin monitor): no lanzó AutorizacionException o no cerró la sesión local.");
                        if (ContarAsistencias(adminCs, idInact) != 0) throw new Exception("Caso 2 (inactividad sin monitor): se registró asistencia pasada la inactividad.");
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.SesionesOperador WHERE TokenHash = " + hash68bHex + " AND CerradaUtc IS NOT NULL;") != 1)
                            throw new Exception("Caso 2 (inactividad sin monitor): la revocación en SQL no completó tras revertir la transacción.");

                        // 3) Revocación remota en SQL (restablecimiento de clave en curso en otro puesto):
                        // con orden canónico Operadores -> SesionesOperador -> Miembros, la huella espera al COMMIT del reset y falla con MotivoFinServidor.
                        byte[] tok68c = operadoresSql.AbrirSesionServidor("recep.carrera68", "HASH_CARRERA68");
                        OperadorAutenticado op68c = new OperadorAutenticado(idOp68, "recep.carrera68", "Recepcion Carrera 68", RolOperador.Recepcion, relojUtc, false, tok68c);
                        relojControl = relojUtc.AddMinutes(9).AddSeconds(59);
                        using (SesionOperador.UsarContextoTemporal(op68c, relojUtc))
                        {
                            using (SqlConnection connReset = new SqlConnection(adminCs))
                            {
                                connReset.Open();
                                using (SqlTransaction txReset = connReset.BeginTransaction())
                                {
                                    int resetSpid;
                                    using (SqlCommand cmdSpid = new SqlCommand("SELECT CAST(@@SPID AS INT);", connReset, txReset))
                                        resetSpid = Convert.ToInt32(cmdSpid.ExecuteScalar(), CultureInfo.InvariantCulture);

                                    using (SqlCommand cmdR = new SqlCommand("dbo.usp_Operador_RestablecerClave", connReset, txReset))
                                    {
                                        cmdR.CommandType = CommandType.StoredProcedure;
                                        cmdR.Parameters.Add("@TokenSesion", SqlDbType.VarBinary, 32).Value = tokenAdmin;
                                        cmdR.Parameters.Add("@OperadorId", SqlDbType.BigInt).Value = idOp68;
                                        cmdR.Parameters.Add("@ClaveHash", SqlDbType.NVarChar, 256).Value = "HASH_CARRERA68_NUEVA";
                                        cmdR.Parameters.Add("@ClaveSal", SqlDbType.NVarChar, 128).Value = "SAL_CARRERA68_NUEVA";
                                        cmdR.Parameters.Add("@ClaveIteraciones", SqlDbType.Int).Value = 600000;
                                        cmdR.Parameters.Add("@ClaveAlgoritmo", SqlDbType.NVarChar, 40).Value = "PBKDF2-SHA256";
                                        cmdR.Parameters.Add("@RequiereCambioClave", SqlDbType.Bit).Value = false;
                                        SqlParameter pAct = cmdR.Parameters.Add("@Actualizado", SqlDbType.Bit);
                                        pAct.Direction = ParameterDirection.Output;
                                        cmdR.ExecuteNonQuery();
                                    }

                                    Task<ResultadoAcceso> tareaRev = Task.Run(() => puestoA.RegistrarPorHuella(idRevoc));
                                    DateTime limRev = DateTime.UtcNow.AddSeconds(10);
                                    bool esperoReset = false;
                                    while (DateTime.UtcNow < limRev)
                                    {
                                        if (tareaRev.IsCompleted)
                                        {
                                            txReset.Rollback();
                                            Exception early = tareaRev.Exception != null ? tareaRev.Exception.GetBaseException() : null;
                                            throw new Exception("Caso 3: la huella terminó antes de esperar el restablecimiento: " + (early != null ? early.GetType().Name + ": " + early.Message : "sin excepción"));
                                        }

                                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM sys.dm_exec_requests WHERE blocking_session_id = " + resetSpid.ToString(CultureInfo.InvariantCulture) + ";") >= 1)
                                        {
                                            esperoReset = true;
                                            break;
                                        }

                                        Thread.Sleep(25);
                                    }

                                    if (!esperoReset)
                                    {
                                        txReset.Rollback();
                                        throw new Exception("Caso 3: la huella no esperó el bloqueo sobre dbo.Operadores del restablecimiento.");
                                    }

                                    txReset.Commit();

                                    AutorizacionException authRev = null;
                                    try
                                    {
                                        if (!tareaRev.Wait(TimeSpan.FromSeconds(15))) throw new Exception("Caso 3: la huella no terminó tras confirmar el reset.");
                                    }
                                    catch (AggregateException agg)
                                    {
                                        authRev = agg.GetBaseException() as AutorizacionException;
                                        if (authRev == null) throw;
                                    }

                                    if (authRev == null || authRev.Message != SesionOperador.MotivoFinServidor || SesionOperador.Actual != null)
                                        throw new Exception("Caso 3 (revocación remota): se esperaba AutorizacionException con MotivoFinServidor y sesión local cerrada; obtenido=" + (authRev != null ? authRev.Message : "(null)") + ", actual=" + (SesionOperador.Actual == null ? "null" : SesionOperador.Actual.Usuario));
                                    if (ContarAsistencias(adminCs, idRevoc) != 0) throw new Exception("Caso 3 (revocación remota): se registró asistencia con el token ya revocado.");
                                }
                            }
                        }

                        // 4) Bloqueante 3: con el intervalo de renovación VENCIDO (2 min, reloj en +5 min), la huella NUNCA
                        //    invoca usp_SesionOperador_Renovar ni desliza ExpiraUtc ni UltimaActividadUtc en SQL.
                        SesionOperador.IntervaloRenovacionServidor = TimeSpan.FromMinutes(2);
                        renovacionesSql = 0;
                        byte[] tok68d = operadoresSql.AbrirSesionServidor("recep.sql.asis", "HASH_RECEP_ASIS");
                        string hash68dHex;
                        using (SHA256 sha = SHA256.Create()) hash68dHex = "0x" + BitConverter.ToString(sha.ComputeHash(tok68d)).Replace("-", "");
                        Ejecutar(adminCs, "UPDATE dbo.SesionesOperador SET UltimaActividadUtc = DATEADD(MINUTE, -6, SYSUTCDATETIME()), ExpiraUtc = DATEADD(MINUTE, 6, SYSUTCDATETIME()) WHERE TokenHash = " + hash68dHex + ";");
                        DateTime expiraAntes;
                        DateTime ultActAntes;
                        using (SqlConnection cExp = new SqlConnection(adminCs))
                        {
                            cExp.Open();
                            using (SqlCommand cmdE = new SqlCommand("SELECT ExpiraUtc, UltimaActividadUtc FROM dbo.SesionesOperador WHERE TokenHash = " + hash68dHex + ";", cExp))
                            using (SqlDataReader rdE = cmdE.ExecuteReader())
                            {
                                rdE.Read();
                                expiraAntes = rdE.GetDateTime(0);
                                ultActAntes = rdE.GetDateTime(1);
                            }
                        }
                        relojControl = relojUtc.AddMinutes(5);
                        OperadorAutenticado op68d = new OperadorAutenticado(recepcionOperadorId, "recep.sql.asis", "Recepcion SQL Asistencia", RolOperador.Recepcion, relojUtc, false, tok68d);
                        using (SesionOperador.UsarContextoTemporal(op68d, relojUtc))
                        {
                            ResultadoAcceso ok68 = puestoA.RegistrarPorHuella(idRevoc);
                            if (!ok68.AsistenciaRegistrada || SesionOperador.UltimaActividadUtc != relojUtc)
                                throw new Exception("Caso 4 (intervalo vencido): no registró asistencia o alteró UltimaActividadUtc local.");
                            if (renovacionesSql != 0)
                                throw new Exception("Caso 4 (Bloqueante 3): RegistrarPorHuella con intervalo vencido llamó a RenovadorSesionServidor (" + renovacionesSql + ").");

                            DateTime expiraDespues;
                            DateTime ultActDespues;
                            using (SqlConnection cExp = new SqlConnection(adminCs))
                            {
                                cExp.Open();
                                using (SqlCommand cmdE = new SqlCommand("SELECT ExpiraUtc, UltimaActividadUtc FROM dbo.SesionesOperador WHERE TokenHash = " + hash68dHex + ";", cExp))
                                using (SqlDataReader rdE = cmdE.ExecuteReader())
                                {
                                    rdE.Read();
                                    expiraDespues = rdE.GetDateTime(0);
                                    ultActDespues = rdE.GetDateTime(1);
                                }
                            }
                            if (expiraDespues != expiraAntes || ultActDespues != ultActAntes)
                                throw new Exception("Caso 4 (Bloqueante 3): huella con intervalo vencido deslizó ExpiraUtc/UltimaActividadUtc en SQL (" + expiraAntes + " -> " + expiraDespues + ").");

                            // 4b) Si se revoca en SQL y vuelve a vencer el intervalo, la siguiente huella detecta la revocación sin renovar.
                            operadoresSql.CerrarSesionServidor(tok68d);
                            relojControl = relojUtc.AddMinutes(8);
                            string msgRevHuella = null;
                            try { puestoA.RegistrarPorHuella(idManualRen); } catch (AutorizacionException ex) { msgRevHuella = ex.Message; }
                            if (msgRevHuella != SesionOperador.MotivoFinServidor || SesionOperador.Actual != null || renovacionesSql != 0)
                                throw new Exception("Caso 4b: huella tras revocación con intervalo vencido falló en detectar revocación sin renovar (" + (msgRevHuella ?? "sin excepción") + ", ren=" + renovacionesSql + ").");
                        }

                        // 4c) Una operación manual posterior con sesión vigente SÍ renueva ExpiraUtc en SQL.
                        byte[] tok68e = operadoresSql.AbrirSesionServidor("recep.sql.asis", "HASH_RECEP_ASIS");
                        string hash68eHex;
                        using (SHA256 sha = SHA256.Create()) hash68eHex = "0x" + BitConverter.ToString(sha.ComputeHash(tok68e)).Replace("-", "");
                        Ejecutar(adminCs, "UPDATE dbo.SesionesOperador SET UltimaActividadUtc = DATEADD(MINUTE, -6, SYSUTCDATETIME()), ExpiraUtc = DATEADD(MINUTE, 6, SYSUTCDATETIME()) WHERE TokenHash = " + hash68eHex + ";");
                        DateTime expiraManualAntes;
                        using (SqlConnection cExp = new SqlConnection(adminCs))
                        {
                            cExp.Open();
                            using (SqlCommand cmdE = new SqlCommand("SELECT ExpiraUtc FROM dbo.SesionesOperador WHERE TokenHash = " + hash68eHex + ";", cExp))
                                expiraManualAntes = (DateTime)cmdE.ExecuteScalar();
                        }
                        relojControl = relojUtc.AddMinutes(5);
                        OperadorAutenticado op68e = new OperadorAutenticado(recepcionOperadorId, "recep.sql.asis", "Recepcion SQL Asistencia", RolOperador.Recepcion, relojUtc, false, tok68e);
                        using (SesionOperador.UsarContextoTemporal(op68e, relojUtc))
                        {
                            ResultadoAcceso man68 = puestoA.RegistrarManual(idManualRen, "Entrada manual que sí renueva");
                            if (!man68.AsistenciaRegistrada || renovacionesSql < 1)
                                throw new Exception("Caso 4c: entrada manual no renovó sesión en servidor.");
                        }
                        DateTime expiraManualDespues;
                        using (SqlConnection cExp = new SqlConnection(adminCs))
                        {
                            cExp.Open();
                            using (SqlCommand cmdE = new SqlCommand("SELECT ExpiraUtc FROM dbo.SesionesOperador WHERE TokenHash = " + hash68eHex + ";", cExp))
                                expiraManualDespues = (DateTime)cmdE.ExecuteScalar();
                        }
                        if (expiraManualDespues <= expiraManualAntes)
                            throw new Exception("Caso 4c: entrada manual no deslizó ExpiraUtc en SQL.");
                        operadoresSql.CerrarSesionServidor(tok68e);
                    }
                    finally
                    {
                        SesionOperador.Cerrar();
                        SesionOperador.ConfigurarRelojUtc(() => relojUtc);
                        SesionOperador.IntervaloRenovacionServidor = intervaloPrev;
                        SesionOperador.CerradorSesionServidor = cerradorPrev;
                        SesionOperador.RenovadorSesionServidor = renovadorPrev;
                        SesionOperador.VerificadorVigenciaSesionServidor = verificadorPrev;
                        Autorizacion.ConfigurarValidadorOperador(id => id == recepcionOperadorId
                            ? new OperadorResumen(id, "recep.sql.asis", "Recepcion SQL Asistencia", RolOperador.Recepcion, true, false, relojUtc)
                            : new OperadorResumen(id, "admin.sql.asis", "Admin SQL Asistencia", RolOperador.Admin, true, false, relojUtc));
                    }
                });

                Ejecutar(resultados, "SQL (#47 Bloqueante 4): cierre local entre INSERT y validación final revierte sin interbloqueo; cierre concurrente entre comprobación final y COMMIT espera al bloqueo de sesión hasta confirmar, sin congelar la UI", () =>
                {
                    Action<byte[]> cerradorPrev = SesionOperador.CerradorSesionServidor;
                    Func<byte[], bool> verificadorPrev = SesionOperador.VerificadorVigenciaSesionServidor;
                    try
                    {
                        SesionOperador.CerradorSesionServidor = t => operadoresSql.CerrarSesionServidor(t);
                        SesionOperador.VerificadorVigenciaSesionServidor = t => operadoresSql.ConsultarVigenciaSesionServidor(t);

                        Ejecutar(adminCs, @"
                            DECLARE @Hoy DATE = CAST(SYSDATETIME() AS DATE);
                            DECLARE @Plan BIGINT = (SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Base');
                            INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia) VALUES
                                (N'Socio Carrera Commit A', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan),
                                (N'Socio Carrera Commit B', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan);");
                        long idCommitA = IdSocio(adminCs, "Socio Carrera Commit A");
                        long idCommitB = IdSocio(adminCs, "Socio Carrera Commit B");

                        // 4a) Cierre local justo después del INSERT y ANTES de ConfirmarConSesionContinuaVigente:
                        //     Cerrar() marca _actual = null y espera en SQL; asistencia detecta cierre, revierte tx sin deadlock y Cerrar() termina revocando.
                        byte[] tok4a = operadoresSql.AbrirSesionServidor("recep.sql.asis", "HASH_RECEP_ASIS");
                        string hash4aHex;
                        using (SHA256 sha = SHA256.Create()) hash4aHex = "0x" + BitConverter.ToString(sha.ComputeHash(tok4a)).Replace("-", "");
                        OperadorAutenticado op4a = new OperadorAutenticado(recepcionOperadorId, "recep.sql.asis", "Recepcion SQL Asistencia", RolOperador.Recepcion, relojUtc, false, tok4a);
                        Asistencia_conexion repo4a = CrearRepoRuntime(runtimeCs, impersonarUsuario);
                        Task tareaCerrar4a = null;
                        repo4a.AntesDeValidacionFinal = () =>
                        {
                            tareaCerrar4a = Task.Run(() => SesionOperador.Cerrar());
                            DateTime lim = DateTime.UtcNow.AddSeconds(5);
                            while (DateTime.UtcNow < lim && SesionOperador.Actual != null) Thread.Sleep(10);
                            if (SesionOperador.Actual != null) throw new Exception("4a: Cerrar() no cerró la sesión local antes de la comprobación final.");
                        };
                        ServicioAsistencia svc4a = new ServicioAsistencia(repo4a, TimeSpan.FromMinutes(5));
                        using (SesionOperador.UsarContextoTemporal(op4a, relojUtc))
                        {
                            AssertLanza<AutorizacionException>(() => svc4a.RegistrarPorHuella(idCommitA));
                        }
                        if (tareaCerrar4a == null || !tareaCerrar4a.Wait(TimeSpan.FromSeconds(10)))
                            throw new Exception("4a: Cerrar() quedó bloqueado/interbloqueado tras el rollback de asistencia.");
                        if (ContarAsistencias(adminCs, idCommitA) != 0)
                            throw new Exception("4a: se confirmó asistencia pese a cerrarse la sesión antes de confirmar.");
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.SesionesOperador WHERE TokenHash = " + hash4aHex + " AND CerradaUtc IS NOT NULL;") != 1)
                            throw new Exception("4a: Cerrar() no revocó el token en dbo.SesionesOperador.");

                        // 4b) Cierre concurrente disparado ENTRE la comprobación final y tx.Commit() (dentro de AntesDeConfirmarEnBloqueo):
                        //     el bloqueo de sesión se mantiene hasta tx.Commit(), por lo que Cerrar() NO puede cerrar la sesión antes del COMMIT
                        //     (sin el arreglo, Cerrar() pondría Actual=null antes de tx.Commit()), y tras el COMMIT termina sin deadlock.
                        byte[] tok4b = operadoresSql.AbrirSesionServidor("recep.sql.asis", "HASH_RECEP_ASIS");
                        string hash4bHex;
                        using (SHA256 sha = SHA256.Create()) hash4bHex = "0x" + BitConverter.ToString(sha.ComputeHash(tok4b)).Replace("-", "");
                        OperadorAutenticado op4b = new OperadorAutenticado(recepcionOperadorId, "recep.sql.asis", "Recepcion SQL Asistencia", RolOperador.Recepcion, relojUtc, false, tok4b);
                        Asistencia_conexion repo4b = CrearRepoRuntime(runtimeCs, impersonarUsuario);
                        Task tareaCerrar4b = null;
                        bool cerroAntesDeCommit = false;
                        bool sesionSeguiaAbiertaAlCommit = false;
                        bool uiLibreDuranteCommit = false;
                        repo4b.AntesDeConfirmarEnBloqueo = () =>
                        {
                            tareaCerrar4b = Task.Run(() => SesionOperador.Cerrar());
                            // Dar margen real al hilo de cierre: si _sync estuviera libre, marcaría _actual=null de inmediato.
                            cerroAntesDeCommit = tareaCerrar4b.Wait(250);
                            sesionSeguiaAbiertaAlCommit = SesionOperador.Actual != null;
                            // Un COMMIT detenido (SQL cortado) no debe congelar la UI: otro hilo sigue leyendo la sesión y registrando actividad.
                            Task<bool> lecturaUi = Task.Run(() =>
                                SesionOperador.EstaAutenticado && !SesionOperador.EstaInactiva() && SesionOperador.RegistrarActividad());
                            uiLibreDuranteCommit = lecturaUi.Wait(2000) && lecturaUi.Result;
                        };
                        ServicioAsistencia svc4b = new ServicioAsistencia(repo4b, TimeSpan.FromMinutes(5));
                        using (SesionOperador.UsarContextoTemporal(op4b, relojUtc))
                        {
                            ResultadoAcceso res4b = svc4b.RegistrarPorHuella(idCommitB);
                            if (!res4b.AsistenciaRegistrada) throw new Exception("4b: el COMMIT no se completó.");
                            // Dentro del contexto: al salir se restaura la sesión previa y Cerrar() ya no encontraría la de esta prueba.
                            if (tareaCerrar4b == null || !tareaCerrar4b.Wait(TimeSpan.FromSeconds(10)))
                                throw new Exception("4b: Cerrar() no finalizó sin interbloqueo tras completar tx.Commit().");
                        }
                        if (cerroAntesDeCommit || !sesionSeguiaAbiertaAlCommit)
                            throw new Exception("4b: carrera abierta — Cerrar() logró cerrar la sesión entre la comprobación final y tx.Commit() (cerroAntes=" + cerroAntesDeCommit + ", abiertaAlCommit=" + sesionSeguiaAbiertaAlCommit + ").");
                        if (!uiLibreDuranteCommit)
                            throw new Exception("4b: leer la sesión o registrar actividad desde otro hilo quedó bloqueado o devolvió false mientras duraba el COMMIT.");
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.SesionesOperador WHERE TokenHash = " + hash4bHex + " AND CerradaUtc IS NOT NULL;") != 1)
                            throw new Exception("4b: la sesión no quedó revocada en SQL tras el COMMIT.");
                    }
                    finally
                    {
                        SesionOperador.Cerrar();
                        SesionOperador.CerradorSesionServidor = cerradorPrev;
                        SesionOperador.VerificadorVigenciaSesionServidor = verificadorPrev;
                    }
                });

                Ejecutar(resultados, "SQL (#47 Bloqueante 5): orden de bloqueo unificado (Operadores -> SesionesOperador -> Miembros) evita interbloqueo 1205 entre asistencia en vivo y contingencia concurrentes", () =>
                {
                    Ejecutar(adminCs, @"
                        DECLARE @Hoy DATE = CAST(SYSDATETIME() AS DATE);
                        DECLARE @Plan BIGINT = (SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Base');
                        INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia) VALUES
                            (N'Socio Orden Bloqueo 47', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan),
                            (N'Socio Concurrente 1205', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan);");
                    long idOrden = IdSocio(adminCs, "Socio Orden Bloqueo 47");
                    long idConc = IdSocio(adminCs, "Socio Concurrente 1205");

                    byte[] tokAdminConc = operadoresSql.AbrirSesionServidor("admin.sql.asis", "HASH_ASIS_TEST");
                    OperadorAutenticado opAdminConc = new OperadorAutenticado(adminOperadorId, "admin.sql.asis", "Admin SQL Asistencia", RolOperador.Admin, relojUtc, false, tokAdminConc);
                    string zonaId = ZonaDelServidor(adminCs).Id;

                    try
                    {
                        // 5a) Comprobación determinista del orden: mientras otro hilo retiene dbo.Operadores, asistencia en vivo
                        //     se bloquea en dbo.Operadores SIN haber bloqueado todavía dbo.Miembros (NOWAIT sobre Miembros pasa).
                        using (SesionOperador.UsarContextoTemporal(opAdminConc, relojUtc))
                        {
                            using (SqlConnection connHold = new SqlConnection(adminCs))
                            {
                                connHold.Open();
                                using (SqlTransaction txHold = connHold.BeginTransaction())
                                {
                                    int holdSpid;
                                    using (SqlCommand cmdHold = new SqlCommand("UPDATE dbo.Operadores SET fechaActualizacionUtc = fechaActualizacionUtc WHERE id = @Id; SELECT CAST(@@SPID AS INT);", connHold, txHold))
                                    {
                                        cmdHold.Parameters.Add("@Id", SqlDbType.BigInt).Value = adminOperadorId;
                                        holdSpid = Convert.ToInt32(cmdHold.ExecuteScalar(), CultureInfo.InvariantCulture);
                                    }

                                    Task<ResultadoAcceso> tareaVivo = Task.Run(() => puestoA.RegistrarPorHuella(idOrden));
                                    DateTime lim = DateTime.UtcNow.AddSeconds(10);
                                    bool bloqueadaEnOp = false;
                                    while (DateTime.UtcNow < lim)
                                    {
                                        if (tareaVivo.IsCompleted)
                                        {
                                            txHold.Rollback();
                                            throw new Exception("5a: la asistencia en vivo no esperó el bloqueo de dbo.Operadores.");
                                        }
                                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM sys.dm_exec_requests WHERE blocking_session_id = " + holdSpid.ToString(CultureInfo.InvariantCulture) + ";") >= 1)
                                        {
                                            bloqueadaEnOp = true;
                                            break;
                                        }
                                        Thread.Sleep(25);
                                    }
                                    if (!bloqueadaEnOp)
                                    {
                                        txHold.Rollback();
                                        throw new Exception("5a: no se observó la espera sobre dbo.Operadores.");
                                    }

                                    // Si vivo hubiera bloqueado Miembros antes que Operadores, NOWAIT lanzaría SQL 1222.
                                    using (SqlConnection connNowait = new SqlConnection(adminCs))
                                    {
                                        connNowait.Open();
                                        using (SqlCommand cmdNw = new SqlCommand("SELECT id FROM dbo.Miembros WITH (UPDLOCK, ROWLOCK, NOWAIT) WHERE id = @Id;", connNowait))
                                        {
                                            cmdNw.Parameters.Add("@Id", SqlDbType.BigInt).Value = idOrden;
                                            object val = cmdNw.ExecuteScalar();
                                            if (val == null || val == DBNull.Value) throw new Exception("5a: socio no encontrado con NOWAIT.");
                                        }
                                    }

                                    txHold.Rollback();
                                    if (!tareaVivo.Wait(TimeSpan.FromSeconds(15))) throw new Exception("5a: la lectura no completó tras soltar Operadores.");
                                }
                            }
                        }

                        // 5b) Carrera concurrente (15 rondas sincronizadas con Barrier) entre asistencia en vivo (Core) y
                        //     dbo.usp_Asistencia_RegistrarContingencia directa en SQL (y también RegistrarCargaContingencia en Core)
                        //     sobre el MISMO operador admin y el MISMO socio -> 0 interbloqueos 1205.
                        int interbloqueosCore = 0;
                        int errores1205Sql = 0;
                        Asistencia_conexion repoConc = CrearRepoRuntime(runtimeCs, impersonarUsuario);
                        repoConc.AlDetectarInterbloqueo = ex => Interlocked.Increment(ref interbloqueosCore);
                        ServicioAsistencia svcLiveConc = new ServicioAsistencia(repoConc, TimeSpan.FromMinutes(1));
                        Asistencia_conexion repoContConc = CrearRepoRuntime(runtimeCs, impersonarUsuario);
                        repoContConc.AlDetectarInterbloqueo = ex => Interlocked.Increment(ref interbloqueosCore);
                        ServicioAsistencia svcContConc = new ServicioAsistencia(repoContConc, TimeSpan.FromMinutes(1), ZonaDelServidor(adminCs));

                        using (SesionOperador.UsarContextoTemporal(opAdminConc, relojUtc))
                        {
                            for (int ronda = 0; ronda < 15; ronda++)
                            {
                                int rIdx = ronda;
                                using (Barrier barrera = new Barrier(2))
                                {
                                    Exception errA = null;
                                    Exception errB = null;
                                    Task tLive = Task.Run(() =>
                                    {
                                        barrera.SignalAndWait();
                                        try
                                        {
                                            if ((rIdx % 2) == 0)
                                                svcLiveConc.RegistrarManual(idConc, "Prueba concurrencia 1205 ronda " + rIdx);
                                            else
                                                svcLiveConc.RegistrarPorHuella(idConc);
                                        }
                                        catch (Exception ex) { errA = ex; }
                                    });
                                    Task tCont = Task.Run(() =>
                                    {
                                        barrera.SignalAndWait();
                                        try
                                        {
                                            if (rIdx < 10)
                                            {
                                                using (SqlConnection cCont = new SqlConnection(adminCs))
                                                {
                                                    cCont.Open();
                                                    using (SqlCommand cmdC = new SqlCommand(@"
                                                        DECLARE @aid BIGINT, @ya BIT, @fhe DATETIME2(3), @fhr DATETIME2(3);
                                                        DECLARE @ahora DATETIME2(3) = SYSUTCDATETIME();
                                                        DECLARE @fU DATETIME2(3) = DATEADD(MINUTE, @MinAtras, @ahora);
                                                        DECLARE @iU DATETIME2(3) = DATEADD(MINUTE, -15, @fU);
                                                        DECLARE @fin DATETIME2(3) = DATEADD(MINUTE, 15, @fU);
                                                        EXEC dbo.usp_Asistencia_RegistrarContingencia
                                                            @TokenSesion = @Tok, @IdMiembro = @IdM, @FechaUtc = @fU, @InicioUtc = @iU, @FinUtc = @fin,
                                                            @ZonaHorariaPuesto = @Zona, @VentanaSegundos = 60, @Motivo = @Mot,
                                                            @NombreSocio = N'Socio Concurrente 1205', @Decision = N'Admitir', @RequiereRevision = 0,
                                                            @AsistenciaId = @aid OUTPUT, @YaRegistrada = @ya OUTPUT, @FechaHoraExistente = @fhe OUTPUT, @FechaHoraRegistrada = @fhr OUTPUT;", cCont))
                                                    {
                                                        cmdC.Parameters.Add("@Tok", SqlDbType.VarBinary, 32).Value = tokAdminConc;
                                                        cmdC.Parameters.Add("@IdM", SqlDbType.BigInt).Value = idConc;
                                                        cmdC.Parameters.Add("@MinAtras", SqlDbType.Int).Value = -60 - (rIdx * 20);
                                                        cmdC.Parameters.Add("@Zona", SqlDbType.NVarChar, 128).Value = zonaId;
                                                        cmdC.Parameters.Add("@Mot", SqlDbType.NVarChar, 300).Value = "Hoja concurrencia 1205 ronda " + rIdx;
                                                        cmdC.ExecuteNonQuery();
                                                    }
                                                }
                                            }
                                            else
                                            {
                                                DateTime baseLocal = TimeZoneInfo.ConvertTimeFromUtc(DateTime.UtcNow.AddMinutes(-60 - (rIdx * 20)), ZonaDelServidor(adminCs));
                                                svcContConc.RegistrarCargaContingencia(
                                                    idConc,
                                                    baseLocal,
                                                    baseLocal.AddMinutes(-15),
                                                    baseLocal.AddMinutes(15),
                                                    "Hoja Core concurrencia 1205 ronda " + rIdx);
                                            }
                                        }
                                        catch (SqlException ex) when (ex.Number == 1205)
                                        {
                                            Interlocked.Increment(ref errores1205Sql);
                                            errB = ex;
                                        }
                                        catch (Exception ex) { errB = ex; }
                                    });
                                    Task.WaitAll(tLive, tCont);
                                    if (errA != null) throw new Exception("5b ronda " + rIdx + " (vivo): " + errA.GetType().Name + ": " + errA.Message);
                                    if (errB != null) throw new Exception("5b ronda " + rIdx + " (contingencia): " + errB.GetType().Name + ": " + errB.Message);
                                }
                            }
                        }

                        if (interbloqueosCore != 0 || errores1205Sql != 0)
                            throw new Exception("Se detectaron interbloqueos 1205 (core=" + interbloqueosCore + ", sql=" + errores1205Sql + ").");
                    }
                    finally
                    {
                        operadoresSql.CerrarSesionServidor(tokAdminConc);
                    }
                });

                Ejecutar(resultados, "SQL (#47 Bloqueante 2 + Menor 4): cobros (RegistrarPagoIdempotente y RegistrarPagoHistorial) revalidan la sesión dentro de la transacción y rechazan tras revocación o cierre local; reimpresión con OperadorNombreHistorico NULL resuelve nombre completo", () =>
                {
                    Action<byte[]> cerradorPrev = SesionOperador.CerradorSesionServidor;
                    Func<byte[], bool> renovadorPrev = SesionOperador.RenovadorSesionServidor;
                    try
                    {
                        SesionOperador.CerradorSesionServidor = t => operadoresSql.CerrarSesionServidor(t);
                        SesionOperador.RenovadorSesionServidor = t => operadoresSql.RenovarSesionServidor(t);

                        Ejecutar(adminCs, @"
                            DECLARE @Hoy DATE = CAST(SYSDATETIME() AS DATE);
                            DECLARE @Plan BIGINT = (SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Base');
                            INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia) VALUES
                                (N'Socio Cobro Revoc 47', N'Activo', '2026-01-01', DATEADD(DAY, -31, @Hoy), DATEADD(DAY, -1, @Hoy), @Plan),
                                (N'Socio Cobro Cierre 47', N'Activo', '2026-01-01', DATEADD(DAY, -31, @Hoy), DATEADD(DAY, -1, @Hoy), @Plan),
                                (N'Socio Cobro Hist 47', N'Activo', '2026-01-01', DATEADD(DAY, -31, @Hoy), DATEADD(DAY, -1, @Hoy), @Plan);
                            INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) VALUES
                                (N'recep.pago47a', N'Recepcion Pago 47A', N'recepcion', N'HASH_PAGO47A', N'SAL_PAGO47A'),
                                (N'recep.pago47b', N'Recepcion Pago 47B', N'recepcion', N'HASH_PAGO47B', N'SAL_PAGO47B');");

                        long idPlanBase = Escalar(adminCs, "SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Base';");
                        long idSocioPagoA = IdSocio(adminCs, "Socio Cobro Revoc 47");
                        long idSocioPagoB = IdSocio(adminCs, "Socio Cobro Cierre 47");
                        long idSocioPagoH = IdSocio(adminCs, "Socio Cobro Hist 47");
                        long idOpPagoA = Escalar(adminCs, "SELECT id FROM dbo.Operadores WHERE usuario = N'recep.pago47a';");
                        long idOpPagoB = Escalar(adminCs, "SELECT id FROM dbo.Operadores WHERE usuario = N'recep.pago47b';");

                        Autorizacion.ConfigurarValidadorOperador(id =>
                        {
                            if (id == idOpPagoA) return new OperadorResumen(id, "recep.pago47a", "Recepcion Pago 47A", RolOperador.Recepcion, true, false, relojUtc);
                            if (id == idOpPagoB) return new OperadorResumen(id, "recep.pago47b", "Recepcion Pago 47B", RolOperador.Recepcion, true, false, relojUtc);
                            if (id == recepcionOperadorId) return new OperadorResumen(id, "recep.sql.asis", "Recepcion SQL Asistencia", RolOperador.Recepcion, true, false, relojUtc);
                            return new OperadorResumen(id, "admin.sql.asis", "Admin SQL Asistencia", RolOperador.Admin, true, false, relojUtc);
                        });

                        Miembro_Conexion caja = new Miembro_Conexion(adminCs);
                        DateTime fechaPago = DateTime.Today;

                        // 2a) RegistrarPagoIdempotente frente a restablecimiento remoto en curso: espera a Operadores,
                        //     tras el COMMIT del reset recibe 50097 -> AutorizacionException, 0 pagos, vigencia intacta.
                        //     La referencia se emite antes con la misma instancia, así que quien espera es la transacción del cobro
                        //     y no la de la emisión (que tiene su propia prueba, «emis47»).
                        byte[] tokPagoA = operadoresSql.AbrirSesionServidor("recep.pago47a", "HASH_PAGO47A");
                        OperadorAutenticado opPagoA = new OperadorAutenticado(idOpPagoA, "recep.pago47a", "Recepcion Pago 47A", RolOperador.Recepcion, relojUtc, false, tokPagoA);
                        using (SesionOperador.UsarContextoTemporal(opPagoA, relojUtc))
                        {
                            ResumenCobro resumenA = caja.PrepararResumenCobro(idSocioPagoA, idPlanBase, fechaPago);
                            SolicitudCobro solA = SolicitudCobro.CrearConfirmada(resumenA, "Efectivo", CobroReferencia.GenerarNueva());
                            caja.RegistrarReferenciaPendiente(idSocioPagoA, solA.ReferenciaOperacion);

                            using (SqlConnection connReset = new SqlConnection(adminCs))
                            {
                                connReset.Open();
                                using (SqlTransaction txReset = connReset.BeginTransaction())
                                {
                                    int resetSpid;
                                    using (SqlCommand cmdSpid = new SqlCommand("SELECT CAST(@@SPID AS INT);", connReset, txReset))
                                        resetSpid = Convert.ToInt32(cmdSpid.ExecuteScalar(), CultureInfo.InvariantCulture);

                                    using (SqlCommand cmdR = new SqlCommand("dbo.usp_Operador_RestablecerClave", connReset, txReset))
                                    {
                                        cmdR.CommandType = CommandType.StoredProcedure;
                                        cmdR.Parameters.Add("@TokenSesion", SqlDbType.VarBinary, 32).Value = tokenAdmin;
                                        cmdR.Parameters.Add("@OperadorId", SqlDbType.BigInt).Value = idOpPagoA;
                                        cmdR.Parameters.Add("@ClaveHash", SqlDbType.NVarChar, 256).Value = "HASH_PAGO47A_NUEVA";
                                        cmdR.Parameters.Add("@ClaveSal", SqlDbType.NVarChar, 128).Value = "SAL_PAGO47A_NUEVA";
                                        cmdR.Parameters.Add("@ClaveIteraciones", SqlDbType.Int).Value = 600000;
                                        cmdR.Parameters.Add("@ClaveAlgoritmo", SqlDbType.NVarChar, 40).Value = "PBKDF2-SHA256";
                                        cmdR.Parameters.Add("@RequiereCambioClave", SqlDbType.Bit).Value = false;
                                        SqlParameter pAct = cmdR.Parameters.Add("@Actualizado", SqlDbType.Bit);
                                        pAct.Direction = ParameterDirection.Output;
                                        cmdR.ExecuteNonQuery();
                                    }

                                    Task<ResultadoRegistroPago> tareaPago = Task.Run(() => caja.RegistrarPagoIdempotente(solA));
                                    DateTime lim = DateTime.UtcNow.AddSeconds(10);
                                    bool espero = false;
                                    while (DateTime.UtcNow < lim)
                                    {
                                        if (tareaPago.IsCompleted)
                                        {
                                            txReset.Rollback();
                                            Exception early = tareaPago.Exception != null ? tareaPago.Exception.GetBaseException() : null;
                                            throw new Exception("2a: RegistrarPagoIdempotente terminó sin esperar el bloqueo sobre dbo.Operadores: " + (early != null ? early.GetType().Name + ": " + early.Message : "confirmó el cobro"));
                                        }
                                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM sys.dm_exec_requests WHERE blocking_session_id = " + resetSpid.ToString(CultureInfo.InvariantCulture) + ";") >= 1)
                                        {
                                            espero = true;
                                            break;
                                        }
                                        Thread.Sleep(25);
                                    }
                                    if (!espero)
                                    {
                                        txReset.Rollback();
                                        throw new Exception("2a: no se observó a RegistrarPagoIdempotente esperando el restablecimiento.");
                                    }

                                    txReset.Commit();
                                    AutorizacionException authPago = null;
                                    try
                                    {
                                        if (!tareaPago.Wait(TimeSpan.FromSeconds(15))) throw new Exception("2a: el cobro no finalizó tras el reset.");
                                    }
                                    catch (AggregateException agg)
                                    {
                                        authPago = agg.GetBaseException() as AutorizacionException;
                                        if (authPago == null) throw;
                                    }

                                    if (authPago == null || authPago.Message != SesionOperador.MotivoFinServidor || SesionOperador.Actual != null)
                                        throw new Exception("2a: el cobro no fue rechazado con MotivoFinServidor tras revocación.");
                                }
                            }
                        }
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE IdMiembro = " + idSocioPagoA.ToString(CultureInfo.InvariantCulture) + ";") != 0)
                            throw new Exception("2a: se registró un pago tras revocarse la sesión.");

                        // 2b) RegistrarPagoIdempotente frente a cierre local mientras espera dbo.Miembros -> rollback, 0 pagos, sin deadlock.
                        byte[] tokPagoB = operadoresSql.AbrirSesionServidor("recep.sql.asis", "HASH_RECEP_ASIS");
                        OperadorAutenticado opPagoB = new OperadorAutenticado(recepcionOperadorId, "recep.sql.asis", "Recepcion SQL Asistencia", RolOperador.Recepcion, relojUtc, false, tokPagoB);
                        using (SesionOperador.UsarContextoTemporal(opPagoB, relojUtc))
                        {
                            ResumenCobro resumenB = caja.PrepararResumenCobro(idSocioPagoB, idPlanBase, fechaPago);
                            SolicitudCobro solB = SolicitudCobro.CrearConfirmada(resumenB, "Efectivo", CobroReferencia.GenerarNueva());
                            caja.RegistrarReferenciaPendiente(idSocioPagoB, solB.ReferenciaOperacion); // la transacción que espera es la del cobro
                            using (SqlConnection connLockM = new SqlConnection(adminCs))
                            {
                                connLockM.Open();
                                using (SqlTransaction txLockM = connLockM.BeginTransaction())
                                {
                                    int spidM;
                                    using (SqlCommand cmdLm = new SqlCommand("UPDATE dbo.Miembros SET telefono = telefono WHERE id = @Id; SELECT CAST(@@SPID AS INT);", connLockM, txLockM))
                                    {
                                        cmdLm.Parameters.Add("@Id", SqlDbType.BigInt).Value = idSocioPagoB;
                                        spidM = Convert.ToInt32(cmdLm.ExecuteScalar(), CultureInfo.InvariantCulture);
                                    }

                                    Task<ResultadoRegistroPago> tareaPagoB = Task.Run(() => caja.RegistrarPagoIdempotente(solB));
                                    DateTime lim = DateTime.UtcNow.AddSeconds(10);
                                    bool bloqM = false;
                                    while (DateTime.UtcNow < lim)
                                    {
                                        if (tareaPagoB.IsCompleted)
                                        {
                                            txLockM.Rollback();
                                            throw new Exception("2b: el cobro terminó antes de esperar dbo.Miembros.");
                                        }
                                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM sys.dm_exec_requests WHERE blocking_session_id = " + spidM.ToString(CultureInfo.InvariantCulture) + ";") >= 1)
                                        {
                                            bloqM = true;
                                            break;
                                        }
                                        Thread.Sleep(25);
                                    }
                                    if (!bloqM) { txLockM.Rollback(); throw new Exception("2b: no se observó bloqueo sobre dbo.Miembros."); }

                                    Task cerrarB = Task.Run(() => SesionOperador.Cerrar());
                                    DateTime limC = DateTime.UtcNow.AddSeconds(5);
                                    while (DateTime.UtcNow < limC && SesionOperador.Actual != null) Thread.Sleep(10);
                                    txLockM.Rollback();

                                    AutorizacionException authB = null;
                                    try { if (!tareaPagoB.Wait(TimeSpan.FromSeconds(15))) throw new Exception("2b: timeout en cobro."); }
                                    catch (AggregateException agg) { authB = agg.GetBaseException() as AutorizacionException; if (authB == null) throw; }
                                    if (!cerrarB.Wait(TimeSpan.FromSeconds(10))) throw new Exception("2b: timeout en Cerrar().");
                                    if (authB == null) throw new Exception("2b: se esperaba AutorizacionException tras cierre local durante cobro.");
                                }
                            }
                        }
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE IdMiembro = " + idSocioPagoB.ToString(CultureInfo.InvariantCulture) + ";") != 0)
                            throw new Exception("2b: se registró un pago tras cerrarse la sesión local.");

                        // 2c) RegistrarPagoHistorial también rechaza si el token fue revocado en el servidor.
                        byte[] tokPagoH = operadoresSql.AbrirSesionServidor("recep.pago47b", "HASH_PAGO47B");
                        OperadorAutenticado opPagoH = new OperadorAutenticado(idOpPagoB, "recep.pago47b", "Recepcion Pago 47B", RolOperador.Recepcion, relojUtc, false, tokPagoH);
                        operadoresSql.CerrarSesionServidor(tokPagoH);
                        using (SesionOperador.UsarContextoTemporal(opPagoH, relojUtc))
                        {
                            AssertLanza<AutorizacionException>(() => caja.RegistrarPagoHistorial(idPlanBase, fechaPago, 500m, idSocioPagoH, CobroReferencia.GenerarNueva(), "Efectivo"));
                        }
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE IdMiembro = " + idSocioPagoH.ToString(CultureInfo.InvariantCulture) + ";") != 0)
                            throw new Exception("2c: RegistrarPagoHistorial confirmó un pago con token revocado.");

                        // Menor 4: reimpresión con OperadorNombreHistorico NULL resuelve nombre completo vía dbo.usp_Pago_ObtenerNombreOperador
                        //          (no muestra solo el usuario) y funciona también bajo rl_GymAppRuntime.
                        long idPagoSinNombre = Escalar(adminCs, @"
                            INSERT INTO dbo.Pagos
                                (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico,
                                 NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico,
                                 MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico, VigenciaInicioHistorico, VigenciaFinHistorico)
                            OUTPUT INSERTED.id
                            VALUES
                                (" + idPlanBase.ToString(CultureInfo.InvariantCulture) + ", " + idSocioPagoH.ToString(CultureInfo.InvariantCulture) + @",
                                 GETDATE(), 500.00, N'ref-reimpresion-null-47', N'Socio Cobro Hist 47',
                                 N'Plan Mensual Base', 500.00, 1, N'Meses',
                                 N'Efectivo', " + recepcionOperadorId.ToString(CultureInfo.InvariantCulture) + @", N'recep.sql.asis', NULL,
                                 CAST(GETDATE() AS DATE), DATEADD(MONTH, 1, CAST(GETDATE() AS DATE)));");

                        byte[] tokReimp = operadoresSql.AbrirSesionServidor("recep.sql.asis", "HASH_RECEP_ASIS");
                        OperadorAutenticado opReimp = new OperadorAutenticado(recepcionOperadorId, "recep.sql.asis", "Recepcion SQL Asistencia", RolOperador.Recepcion, relojUtc, false, tokReimp);
                        try
                        {
                            // Verificar ejecución del SP bajo rl_GymAppRuntime (sin SELECT directo en dbo.Operadores) y rechazo sin token.
                            using (SqlConnection cRt = new SqlConnection(runtimeCs))
                            {
                                cRt.Open();
                                if (!string.IsNullOrWhiteSpace(impersonarUsuario))
                                {
                                    using (SqlCommand cmdImp = new SqlCommand("EXECUTE AS USER = N'" + impersonarUsuario.Replace("'", "''") + "';", cRt))
                                        cmdImp.ExecuteNonQuery();
                                }

                                using (SqlCommand cmdNom = new SqlCommand("dbo.usp_Pago_ObtenerNombreOperador", cRt))
                                {
                                    cmdNom.CommandType = CommandType.StoredProcedure;
                                    cmdNom.Parameters.Add("@TokenSesion", SqlDbType.VarBinary, 32).Value = tokReimp;
                                    cmdNom.Parameters.Add("@PagoId", SqlDbType.BigInt).Value = idPagoSinNombre;
                                    SqlParameter pNom = cmdNom.Parameters.Add("@NombreCompleto", SqlDbType.NVarChar, 120);
                                    pNom.Direction = ParameterDirection.Output;
                                    cmdNom.ExecuteNonQuery();
                                    string nomRt = pNom.Value != null && pNom.Value != DBNull.Value ? Convert.ToString(pNom.Value, CultureInfo.InvariantCulture) : null;
                                    if (nomRt != "Recepcion SQL Asistencia")
                                        throw new Exception("Menor 4 (runtime SP): esperado 'Recepcion SQL Asistencia', obtenido '" + (nomRt ?? "null") + "'.");
                                }

                                using (SqlCommand cmdSinTok = new SqlCommand("dbo.usp_Pago_ObtenerNombreOperador", cRt))
                                {
                                    cmdSinTok.CommandType = CommandType.StoredProcedure;
                                    cmdSinTok.Parameters.Add("@TokenSesion", SqlDbType.VarBinary, 32).Value = DBNull.Value;
                                    cmdSinTok.Parameters.Add("@PagoId", SqlDbType.BigInt).Value = idPagoSinNombre;
                                    SqlParameter pNom = cmdSinTok.Parameters.Add("@NombreCompleto", SqlDbType.NVarChar, 120);
                                    pNom.Direction = ParameterDirection.Output;
                                    cmdSinTok.ExecuteNonQuery();
                                    if (pNom.Value != null && pNom.Value != DBNull.Value)
                                        throw new Exception("Menor 4 (runtime SP sin token): devolvió nombre sin sesión válida.");
                                }
                            }

                            using (SesionOperador.UsarContextoTemporal(opReimp, relojUtc))
                            {
                                ComprobanteInterno compId = caja.ObtenerComprobantePorPagoId(idPagoSinNombre);
                                if (compId == null || compId.OperadorNombre != "Recepcion SQL Asistencia" || compId.OperadorVisible != "Recepcion SQL Asistencia (recep.sql.asis)")
                                    throw new Exception("Menor 4 (ObtenerComprobantePorPagoId): OperadorNombre='" + (compId != null ? compId.OperadorNombre : "null") + "', OperadorVisible='" + (compId != null ? compId.OperadorVisible : "null") + "'.");

                                List<ComprobanteInterno> compsLista = caja.ObtenerComprobantesPorMiembro(idSocioPagoH);
                                ComprobanteInterno compLista = compsLista.Find(c => c.IdPago == idPagoSinNombre);
                                if (compLista == null || compLista.OperadorNombre != "Recepcion SQL Asistencia" || compLista.OperadorVisible != "Recepcion SQL Asistencia (recep.sql.asis)")
                                    throw new Exception("Menor 4 (ObtenerComprobantesPorMiembro): no resolvió nombre completo cuando OperadorNombreHistorico era NULL.");
                            }
                        }
                        finally
                        {
                            operadoresSql.CerrarSesionServidor(tokReimp);
                        }
                    }
                    finally
                    {
                        SesionOperador.Cerrar();
                        SesionOperador.CerradorSesionServidor = cerradorPrev;
                        SesionOperador.RenovadorSesionServidor = renovadorPrev;
                        Autorizacion.ConfigurarValidadorOperador(id => id == recepcionOperadorId
                            ? new OperadorResumen(id, "recep.sql.asis", "Recepcion SQL Asistencia", RolOperador.Recepcion, true, false, relojUtc)
                            : new OperadorResumen(id, "admin.sql.asis", "Admin SQL Asistencia", RolOperador.Admin, true, false, relojUtc));
                    }
                });

                Ejecutar(resultados, "SQL (#47 r2): AnularReferenciaPendiente revalida el token antes de bloquear al socio y confirma con la sesión abierta: revocación remota y cierre local no dejan anulación ni auditoría; una revocación posterior espera al COMMIT", () =>
                    ConSesionesSql47(adminCs, operadoresSql, relojUtc, "anul47", (caja, idOp, usuario) =>
                    {
                        long idSocio = CrearSocio47(adminCs, "Socio Anulacion 47");

                        // a) Revocación remota (restablecimiento de clave) en curso: la anulación espera en dbo.Operadores y se rechaza.
                        string refA = CobroReferencia.GenerarNueva();
                        using (SesionOperador.UsarContextoTemporal(AbrirOperador47(operadoresSql, idOp, usuario, relojUtc), relojUtc))
                        {
                            caja.RegistrarReferenciaPendiente(idSocio, refA);
                            AutorizacionException ex = EjecutarConBloqueo47(
                                adminCs,
                                tx => RestablecerClave47(tx, tokenAdmin, idOp, usuario),
                                () => caja.AnularReferenciaPendiente(idSocio, refA, "Revocacion remota 47"),
                                null,
                                confirmarBloqueo: true);
                            if (ex == null || ex.Message != SesionOperador.MotivoFinServidor || SesionOperador.Actual != null)
                                throw new Exception("a) la anulación no se rechazó con MotivoFinServidor (" + (ex == null ? "confirmó" : ex.Message) + ").");
                        }
                        ExigirSinAnulacion47(adminCs, refA, "a) revocación remota");

                        // a2) Token ya revocado en el servidor antes de empezar.
                        OperadorAutenticado opRevocado = AbrirOperador47(operadoresSql, idOp, usuario, relojUtc);
                        operadoresSql.CerrarSesionServidor(opRevocado.TokenSesionServidor);
                        using (SesionOperador.UsarContextoTemporal(opRevocado, relojUtc))
                        {
                            AssertLanza<AutorizacionException>(() => caja.AnularReferenciaPendiente(idSocio, refA, "Token revocado 47"));
                        }
                        ExigirSinAnulacion47(adminCs, refA, "a2) token revocado");

                        // b) Cierre local mientras espera el bloqueo de dbo.Miembros: se revierte al confirmar.
                        using (SesionOperador.UsarContextoTemporal(AbrirOperador47(operadoresSql, idOp, usuario, relojUtc), relojUtc))
                        {
                            Task cerrar = null;
                            AutorizacionException ex = EjecutarConBloqueo47(
                                adminCs,
                                tx => BloquearSocio47(tx, idSocio),
                                () => caja.AnularReferenciaPendiente(idSocio, refA, "Cierre local 47"),
                                () => cerrar = CerrarLocal47(),
                                confirmarBloqueo: false);
                            if (!cerrar.Wait(TimeSpan.FromSeconds(10))) throw new Exception("b) Cerrar() no terminó tras revertir la anulación.");
                            if (ex == null) throw new Exception("b) la anulación se confirmó con la sesión local cerrada.");
                        }
                        ExigirSinAnulacion47(adminCs, refA, "b) cierre local");

                        // c) Revocación que llega mientras la anulación ya validó y espera a dbo.Miembros: debe esperar a su COMMIT.
                        using (SesionOperador.UsarContextoTemporal(AbrirOperador47(operadoresSql, idOp, usuario, relojUtc), relojUtc))
                        {
                            Task reset = null;
                            bool resetAdelantado = false;
                            AutorizacionException ex = EjecutarConBloqueo47(
                                adminCs,
                                tx => BloquearSocio47(tx, idSocio),
                                () =>
                                {
                                    ResultadoAnulacionReferencia anulada = caja.AnularReferenciaPendiente(idSocio, refA, "Anulacion valida 47");
                                    if (anulada.Estado != EstadoAnulacionReferencia.Anulada) throw new Exception("c) estado " + anulada.Estado);
                                },
                                () =>
                                {
                                    reset = Task.Run(() => RestablecerClaveYConfirmar47(adminCs, tokenAdmin, idOp, usuario));
                                    resetAdelantado = reset.Wait(1000);
                                },
                                confirmarBloqueo: false);
                            if (ex != null) throw new Exception("c) la anulación con sesión vigente se rechazó: " + ex.Message);
                            if (resetAdelantado) throw new Exception("c) la revocación se confirmó mientras la anulación seguía en curso.");
                            if (!reset.Wait(TimeSpan.FromSeconds(15))) throw new Exception("c) el restablecimiento no terminó tras el COMMIT de la anulación.");
                        }
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas WHERE ReferenciaOperacion = N'" + refA + "' AND Motivo = N'Anulacion valida 47';") != 1)
                            throw new Exception("c) la anulación válida no quedó registrada exactamente una vez.");
                    }));

                Ejecutar(resultados, "SQL (#47 r2): la emisión de la referencia (RegistrarReferenciaPendiente y los dos cobros) valida el token antes de insertar: sesión revocada o cerrada no deja filas en dbo.ReferenciasCobroEmitidas", () =>
                    ConSesionesSql47(adminCs, operadoresSql, relojUtc, "emis47", (caja, idOp, usuario) =>
                    {
                        long idSocio = CrearSocio47(adminCs, "Socio Emision 47");
                        long idPlan = Escalar(adminCs, "SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Base';");
                        string sqlEmitidas = "SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroEmitidas WHERE IdMiembro = " + idSocio.ToString(CultureInfo.InvariantCulture) + ";";

                        Action<ResumenCobro>[] caminos = new Action<ResumenCobro>[]
                        {
                            resumen => caja.RegistrarReferenciaPendiente(idSocio, CobroReferencia.GenerarNueva()),
                            resumen => caja.RegistrarPagoIdempotente(SolicitudCobro.CrearConfirmada(resumen, "Efectivo", CobroReferencia.GenerarNueva())),
                            resumen => caja.RegistrarPagoHistorial(idPlan, DateTime.Today, 500m, idSocio, CobroReferencia.GenerarNueva(), "Efectivo")
                        };
                        for (int i = 0; i < caminos.Length; i++)
                        {
                            Action<ResumenCobro> camino = caminos[i];
                            OperadorAutenticado op = AbrirOperador47(operadoresSql, idOp, usuario, relojUtc);
                            using (SesionOperador.UsarContextoTemporal(op, relojUtc))
                            {
                                ResumenCobro resumen = caja.PrepararResumenCobro(idSocio, idPlan, DateTime.Today);
                                operadoresSql.CerrarSesionServidor(op.TokenSesionServidor);
                                AssertLanza<AutorizacionException>(() => camino(resumen));
                            }
                            if (Escalar(adminCs, sqlEmitidas) != 0) throw new Exception("Camino " + i + ": con el token revocado se insertó la referencia emitida.");

                            using (SesionOperador.UsarContextoTemporal(AbrirOperador47(operadoresSql, idOp, usuario, relojUtc), relojUtc))
                            {
                                ResumenCobro resumen = caja.PrepararResumenCobro(idSocio, idPlan, DateTime.Today);
                                Task cerrar = null;
                                AutorizacionException ex = EjecutarConBloqueo47(
                                    adminCs,
                                    tx => BloquearSocio47(tx, idSocio),
                                    () => camino(resumen),
                                    () => cerrar = CerrarLocal47(),
                                    confirmarBloqueo: false);
                                if (!cerrar.Wait(TimeSpan.FromSeconds(10))) throw new Exception("Camino " + i + ": Cerrar() no terminó.");
                                if (ex == null) throw new Exception("Camino " + i + ": continuó con la sesión local cerrada.");
                            }
                            if (Escalar(adminCs, sqlEmitidas) != 0) throw new Exception("Camino " + i + ": con la sesión local cerrada se insertó la referencia emitida.");
                        }

                        using (SesionOperador.UsarContextoTemporal(AbrirOperador47(operadoresSql, idOp, usuario, relojUtc), relojUtc))
                        {
                            caja.RegistrarReferenciaPendiente(idSocio, CobroReferencia.GenerarNueva());
                        }
                        if (Escalar(adminCs, sqlEmitidas) != 1) throw new Exception("Con sesión vigente la referencia no se emitió.");
                    }));

                Ejecutar(resultados, "SQL (#47 r2): la transacción de los dos cobros, posterior a la emisión, también valida el token y confirma con la sesión abierta: una revocación remota espera a su COMMIT y un cierre local la revierte sin pago", () =>
                    ConSesionesSql47(adminCs, operadoresSql, relojUtc, "cobro47", (caja, idOp, usuario) =>
                    {
                        long idSocio = CrearSocio47(adminCs, "Socio Cobro Tx 47");
                        long idPlan = Escalar(adminCs, "SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Base';");
                        string sqlPagos = "SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE IdMiembro = " + idSocio.ToString(CultureInfo.InvariantCulture) + ";";
                        // La emisión no toca dbo.Membresias: quien espera este bloqueo es siempre la transacción del cobro.
                        Action<SqlTransaction> bloquearPlan = tx =>
                        {
                            using (SqlCommand cmd = new SqlCommand("SELECT id FROM dbo.Membresias WITH (XLOCK, ROWLOCK) WHERE id = @Id;", tx.Connection, tx))
                            {
                                cmd.Parameters.Add("@Id", SqlDbType.BigInt).Value = idPlan;
                                cmd.ExecuteScalar();
                            }
                        };
                        Action<ResumenCobro>[] caminos = new Action<ResumenCobro>[]
                        {
                            resumen => caja.RegistrarPagoIdempotente(SolicitudCobro.CrearConfirmada(resumen, "Efectivo", CobroReferencia.GenerarNueva())),
                            resumen => caja.RegistrarPagoHistorial(idPlan, DateTime.Today, 500m, idSocio, CobroReferencia.GenerarNueva(), "Efectivo")
                        };
                        for (int i = 0; i < caminos.Length; i++)
                        {
                            Action<ResumenCobro> camino = caminos[i];
                            using (SesionOperador.UsarContextoTemporal(AbrirOperador47(operadoresSql, idOp, usuario, relojUtc), relojUtc))
                            {
                                ResumenCobro resumen = caja.PrepararResumenCobro(idSocio, idPlan, DateTime.Today);
                                Task cerrar = null;
                                AutorizacionException ex = EjecutarConBloqueo47(adminCs, bloquearPlan, () => camino(resumen), () => cerrar = CerrarLocal47(), confirmarBloqueo: false);
                                if (!cerrar.Wait(TimeSpan.FromSeconds(10))) throw new Exception("Cobro " + i + ": Cerrar() no terminó.");
                                if (ex == null || Escalar(adminCs, sqlPagos) != i) throw new Exception("Cobro " + i + ": se confirmó con la sesión local cerrada.");
                            }

                            using (SesionOperador.UsarContextoTemporal(AbrirOperador47(operadoresSql, idOp, usuario, relojUtc), relojUtc))
                            {
                                ResumenCobro resumen = caja.PrepararResumenCobro(idSocio, idPlan, DateTime.Today);
                                Task reset = null;
                                bool resetAdelantado = false;
                                AutorizacionException ex = EjecutarConBloqueo47(adminCs, bloquearPlan, () => camino(resumen), () =>
                                {
                                    reset = Task.Run(() => RestablecerClaveYConfirmar47(adminCs, tokenAdmin, idOp, usuario));
                                    resetAdelantado = reset.Wait(1000);
                                }, confirmarBloqueo: false);
                                if (!reset.Wait(TimeSpan.FromSeconds(15))) throw new Exception("Cobro " + i + ": el restablecimiento no terminó.");
                                if (resetAdelantado) throw new Exception("Cobro " + i + ": la revocación se confirmó con el cobro en curso.");
                                if (ex != null || Escalar(adminCs, sqlPagos) != i + 1) throw new Exception("Cobro " + i + ": con sesión vigente no quedó registrado: " + (ex != null ? ex.Message : "sin pago"));
                            }
                        }
                    }));

                Ejecutar(resultados, "SQL (#47 r2): la carga de contingencia usa la misma confirmación final: un cierre local entre el INSERT y el COMMIT la revierte sin fila ni auditoría", () =>
                {
                    Action<byte[]> cerradorPrev = SesionOperador.CerradorSesionServidor;
                    try
                    {
                        SesionOperador.CerradorSesionServidor = t => operadoresSql.CerrarSesionServidor(t);
                        long idSocio = CrearSocio47(adminCs, "Socio Contingencia 47");
                        TimeZoneInfo zona = ZonaDelServidor(adminCs);
                        DateTime hora = TimeZoneInfo.ConvertTimeFromUtc(DateTime.UtcNow.AddMinutes(-90), zona);
                        string sqlAudit = "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ASISTENCIA_CONTINGENCIA' AND motivo = N'Hoja cierre local 47';";
                        Func<Asistencia_conexion, ResultadoAcceso> cargar = r => new ServicioAsistencia(r, TimeSpan.FromMinutes(5), zona)
                            .RegistrarCargaContingencia(idSocio, hora, hora.AddMinutes(-30), hora.AddMinutes(30), "Hoja cierre local 47");

                        Asistencia_conexion repo = CrearRepoRuntime(runtimeCs, impersonarUsuario);
                        Task cerrar = null;
                        repo.AntesDeValidacionFinal = () => cerrar = CerrarLocal47();
                        using (SesionOperador.UsarContextoTemporal(new OperadorAutenticado(adminOperadorId, "admin.sql.asis", "Admin SQL Asistencia", RolOperador.Admin, relojUtc, false, operadoresSql.AbrirSesionServidor("admin.sql.asis", "HASH_ASIS_TEST")), relojUtc))
                        {
                            AssertLanza<AutorizacionException>(() => cargar(repo));
                        }
                        if (cerrar == null || !cerrar.Wait(TimeSpan.FromSeconds(10))) throw new Exception("Cerrar() no terminó tras revertir la contingencia.");
                        if (ContarAsistencias(adminCs, idSocio) != 0 || Escalar(adminCs, sqlAudit) != 0)
                            throw new Exception("La contingencia se confirmó con la sesión local cerrada.");

                        using (SesionOperador.UsarContextoTemporal(new OperadorAutenticado(adminOperadorId, "admin.sql.asis", "Admin SQL Asistencia", RolOperador.Admin, relojUtc, false, operadoresSql.AbrirSesionServidor("admin.sql.asis", "HASH_ASIS_TEST")), relojUtc))
                        {
                            if (!cargar(CrearRepoRuntime(runtimeCs, impersonarUsuario)).AsistenciaRegistrada)
                                throw new Exception("Con la sesión abierta la contingencia no se registró.");
                        }
                        if (ContarAsistencias(adminCs, idSocio) != 1 || Escalar(adminCs, sqlAudit) != 1)
                            throw new Exception("La contingencia válida no dejó exactamente una fila y una auditoría.");
                    }
                    finally
                    {
                        SesionOperador.Cerrar();
                        SesionOperador.CerradorSesionServidor = cerradorPrev;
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

        // ---- Apoyo de las pruebas de sesión #47 (ronda 2) ----

        private static void ConSesionesSql47(string adminCs, Operadores_conexion operadoresSql, DateTime relojUtc, string sufijo, Action<Miembro_Conexion, long, string> prueba)
        {
            Action<byte[]> cerradorPrev = SesionOperador.CerradorSesionServidor;
            Func<byte[], bool> renovadorPrev = SesionOperador.RenovadorSesionServidor;
            string usuario = "recep." + sufijo;
            try
            {
                SesionOperador.CerradorSesionServidor = t => operadoresSql.CerrarSesionServidor(t);
                SesionOperador.RenovadorSesionServidor = t => operadoresSql.RenovarSesionServidor(t);
                Ejecutar(adminCs, "INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) VALUES (N'" + usuario + "', N'Recepcion " + sufijo + "', N'recepcion', N'HASH_" + usuario + "', N'SAL_" + usuario + "');");
                long idOp = Escalar(adminCs, "SELECT id FROM dbo.Operadores WHERE usuario = N'" + usuario + "';");
                Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, usuario, "Recepcion " + sufijo, RolOperador.Recepcion, true, false, relojUtc));
                prueba(new Miembro_Conexion(adminCs), idOp, usuario);
            }
            finally
            {
                SesionOperador.Cerrar();
                SesionOperador.CerradorSesionServidor = cerradorPrev;
                SesionOperador.RenovadorSesionServidor = renovadorPrev;
                Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "admin.sql.asis", "Admin SQL Asistencia", RolOperador.Admin, true, false, relojUtc));
            }
        }

        private static long CrearSocio47(string adminCs, string nombre)
        {
            Ejecutar(adminCs, @"
                DECLARE @Hoy DATE = CAST(SYSDATETIME() AS DATE);
                INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia)
                VALUES (N'" + nombre + @"', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy),
                        (SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Mensual Base'));");
            return IdSocio(adminCs, nombre);
        }

        private static OperadorAutenticado AbrirOperador47(Operadores_conexion operadoresSql, long idOp, string usuario, DateTime relojUtc)
        {
            byte[] token = operadoresSql.AbrirSesionServidor(usuario, "HASH_" + usuario);
            if (token == null || token.Length != 32) throw new Exception("No se abrió sesión de servidor para " + usuario + ".");
            return new OperadorAutenticado(idOp, usuario, usuario, RolOperador.Recepcion, relojUtc, false, token);
        }

        // Restablece a la misma clave: revoca las sesiones abiertas y permite volver a abrir otra en el caso siguiente.
        private static void RestablecerClave47(SqlTransaction tx, byte[] tokenAdmin, long idOp, string usuario)
        {
            using (SqlCommand cmd = new SqlCommand("dbo.usp_Operador_RestablecerClave", tx.Connection, tx))
            {
                cmd.CommandType = CommandType.StoredProcedure;
                cmd.Parameters.Add("@TokenSesion", SqlDbType.VarBinary, 32).Value = tokenAdmin;
                cmd.Parameters.Add("@OperadorId", SqlDbType.BigInt).Value = idOp;
                cmd.Parameters.Add("@ClaveHash", SqlDbType.NVarChar, 256).Value = "HASH_" + usuario;
                cmd.Parameters.Add("@ClaveSal", SqlDbType.NVarChar, 128).Value = "SAL_" + usuario;
                cmd.Parameters.Add("@ClaveIteraciones", SqlDbType.Int).Value = 600000;
                cmd.Parameters.Add("@ClaveAlgoritmo", SqlDbType.NVarChar, 40).Value = "PBKDF2-SHA256";
                cmd.Parameters.Add("@RequiereCambioClave", SqlDbType.Bit).Value = false;
                cmd.Parameters.Add("@Actualizado", SqlDbType.Bit).Direction = ParameterDirection.Output;
                cmd.ExecuteNonQuery();
            }
        }

        private static void RestablecerClaveYConfirmar47(string adminCs, byte[] tokenAdmin, long idOp, string usuario)
        {
            using (SqlConnection conn = new SqlConnection(adminCs))
            {
                conn.Open();
                using (SqlTransaction tx = conn.BeginTransaction())
                {
                    RestablecerClave47(tx, tokenAdmin, idOp, usuario);
                    tx.Commit();
                }
            }
        }

        private static void BloquearSocio47(SqlTransaction tx, long idSocio)
        {
            using (SqlCommand cmd = new SqlCommand("UPDATE dbo.Miembros SET telefono = telefono WHERE id = @Id;", tx.Connection, tx))
            {
                cmd.Parameters.Add("@Id", SqlDbType.BigInt).Value = idSocio;
                cmd.ExecuteNonQuery();
            }
        }

        // Lanza Cerrar() (como el bloqueo por inactividad) y vuelve cuando la sesión local ya está cerrada; la revocación SQL sigue en la tarea.
        private static Task CerrarLocal47()
        {
            Task cerrar = Task.Run(() => SesionOperador.Cerrar());
            DateTime limite = DateTime.UtcNow.AddSeconds(5);
            while (DateTime.UtcNow < limite && SesionOperador.Actual != null) Thread.Sleep(10);
            if (SesionOperador.Actual != null) throw new Exception("Cerrar() no marcó la sesión local como cerrada.");
            return cerrar;
        }

        /// <summary>
        /// Retiene un bloqueo en otra conexión, lanza la operación, comprueba que espera ese bloqueo, ejecuta la acción intermedia
        /// y lo suelta. Devuelve la AutorizacionException de la operación o null si terminó bien; cualquier otro error se propaga.
        /// </summary>
        private static AutorizacionException EjecutarConBloqueo47(string adminCs, Action<SqlTransaction> bloquear, Action operacion, Action duranteEspera, bool confirmarBloqueo)
        {
            using (SqlConnection conn = new SqlConnection(adminCs))
            {
                conn.Open();
                using (SqlTransaction tx = conn.BeginTransaction())
                {
                    int spid;
                    using (SqlCommand cmd = new SqlCommand("SELECT CAST(@@SPID AS INT);", conn, tx))
                        spid = Convert.ToInt32(cmd.ExecuteScalar(), CultureInfo.InvariantCulture);
                    bloquear(tx);

                    Task tarea = Task.Run(operacion);
                    DateTime limite = DateTime.UtcNow.AddSeconds(10);
                    while (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM sys.dm_exec_requests WHERE blocking_session_id = " + spid.ToString(CultureInfo.InvariantCulture) + ";") == 0)
                    {
                        if (tarea.IsCompleted) throw new Exception("La operación terminó sin esperar el bloqueo: " + (tarea.Exception != null ? tarea.Exception.GetBaseException().Message : "sin excepción"));
                        if (DateTime.UtcNow > limite) throw new Exception("No se observó a la operación esperando el bloqueo.");
                        Thread.Sleep(25);
                    }

                    if (duranteEspera != null) duranteEspera();
                    if (confirmarBloqueo) tx.Commit(); else tx.Rollback();

                    try
                    {
                        if (!tarea.Wait(TimeSpan.FromSeconds(20))) throw new Exception("La operación no terminó tras soltar el bloqueo.");
                        return null;
                    }
                    catch (AggregateException agg)
                    {
                        AutorizacionException auth = agg.GetBaseException() as AutorizacionException;
                        if (auth == null) throw;
                        return auth;
                    }
                }
            }
        }

        private static void ExigirSinAnulacion47(string adminCs, string referencia, string caso)
        {
            if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.ReferenciasCobroAnuladas WHERE ReferenciaOperacion = N'" + referencia + "';") != 0)
                throw new Exception(caso + ": quedó una anulación confirmada.");
            if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'COBRO_ANULAR_REFERENCIA' AND detalle LIKE N'%" + referencia + "%';") != 0)
                throw new Exception(caso + ": quedó auditada una anulación que no se confirmó.");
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

                // Validador de operador REAL (dbo.Operadores) contra la base OFFLINE: la revalidación falla por SQL.
                Autorizacion.ConfigurarValidadorOperador(id => new Operadores_conexion(runtimeCs).ObtenerPorId(id));
                using (SesionOperador.UsarContextoTemporal(opRecep, relojUtc))
                {
                    Ejecutar(resultados, "SQL caído (base OFFLINE, validador real de operadores): abrir la vista y leer huella dan DatosNoDisponibles sin excepción", () =>
                    {
                        DecisionAcceso apertura = ServicioAsistencia.ComprobarAperturaVistaAcceso();
                        if (apertura == null || apertura.Estado != EstadoDecisionAcceso.DatosNoDisponibles || apertura.PuedeAdmitir)
                            throw new Exception("La apertura con SQL caído no produjo DatosNoDisponibles.");
                        ServicioAsistencia svc = CrearServicioRuntime(runtimeCs, impersonarUsuario, TimeSpan.FromMinutes(5));
                        ResultadoAcceso h = svc.RegistrarPorHuella(idMiembro);
                        ResultadoAcceso m = svc.RegistrarManual(idMiembro, "Lector sin respuesta en recepción");
                        if (h.Decision.Estado != EstadoDecisionAcceso.DatosNoDisponibles || m.Decision.Estado != EstadoDecisionAcceso.DatosNoDisponibles || h.AsistenciaRegistrada || m.AsistenciaRegistrada)
                            throw new Exception("Huella/manual con validador real y SQL caído: " + h.Decision.Estado + "/" + m.Decision.Estado);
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

        private static TimeZoneInfo ZonaDelServidor(string cs)
        {
            DateTime local;
            DateTime utc;
            using (SqlConnection conn = new SqlConnection(cs))
            {
                conn.Open();
                using (SqlCommand cmd = new SqlCommand("SELECT SYSDATETIME(), SYSUTCDATETIME();", conn))
                using (SqlDataReader rd = cmd.ExecuteReader())
                {
                    rd.Read();
                    local = rd.GetDateTime(0);
                    utc = DateTime.SpecifyKind(rd.GetDateTime(1), DateTimeKind.Utc);
                }
            }
            foreach (TimeZoneInfo z in new[] { TimeZoneInfo.Local, TimeZoneInfo.Utc })
            {
                if (Math.Abs((TimeZoneInfo.ConvertTimeFromUtc(utc, z) - local).TotalSeconds) < 90) return z;
            }
            throw new Exception("No se encontró una zona que coincida con la hora local del servidor SQL.");
        }

        // Cobro con la API vigente (#40): resumen previo del servidor -> instantánea PlanMostrado, medio de pago y referencia nueva.
        private static ResultadoRegistroPago CobrarConResumen(Miembro_Conexion caja, long idMiembro, long idPlan, DateTime fechaPago)
        {
            ResumenCobro resumen = caja.PrepararResumenCobro(idMiembro, idPlan, fechaPago);
            return caja.RegistrarPagoIdempotente(SolicitudCobro.CrearConfirmada(resumen, "Efectivo", CobroReferencia.GenerarNueva()));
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
            (Join-Path $coreDir "LimpiezaSocios.cs"),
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
                # La prueba de dos instancias (#125) carga otra copia.
                [AppDomain]::CurrentDomain.SetData("AsistenciaTests.dll", $asmBytes)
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

    # Caché biométrica real (BiometricApp/BiometricCache.cs + libs/DPUruNet.dll) para la prueba de SQL caído con caché vacía/invalidada.
    $bioCacheType = $null
    if ($cscExe -and (Test-Path -LiteralPath $dpurunetDllPath)) {
        $bioTemp = Join-Path ([System.IO.Path]::GetTempPath()) ("AsistenciaBioCache_" + [System.Guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path $bioTemp -Force | Out-Null
        $bioDll = Join-Path $bioTemp "AsistenciaBioCache.dll"
        try {
            $bioArgs = @("/nologo", "/target:library", "/langversion:7.3", "/out:$bioDll", "/reference:$dpurunetDllPath", "/r:System.dll", "/r:System.Core.dll", "/r:System.Data.dll", "/r:System.Configuration.dll", $bioCachePath)
            $bioOut = & $cscExe @bioArgs 2>&1
            if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $bioDll)) {
                [void][System.Reflection.Assembly]::LoadFrom($dpurunetDllPath)
                $bioAsm = [System.Reflection.Assembly]::Load([System.IO.File]::ReadAllBytes($bioDll))
                $bioCacheType = $bioAsm.GetType("BiometricApp.BiometricCache")
                Assert-Check "Compilación en fresco de BiometricApp/BiometricCache.cs (caché real para la prueba OFFLINE)" ($null -ne $bioCacheType) "Compilado con DPUruNet.dll"
            } else {
                Assert-Check "Compilación en fresco de BiometricApp/BiometricCache.cs (caché real para la prueba OFFLINE)" $false "Error compilando: $($bioOut -join '; ')"
            }
        } finally {
            Remove-Item -LiteralPath $bioTemp -Recurse -Force -ErrorAction SilentlyContinue
        }
    } else {
        Assert-Check "Compilación en fresco de BiometricApp/BiometricCache.cs (caché real para la prueba OFFLINE)" $false "Falta csc.exe o libs/DPUruNet.dll"
    }

    # TLS en red (#39 R1) también para la caché biométrica: las plantillas de huella no viajan por red sin Encrypt=True/TrustServerCertificate=False.
    if (($null -ne $bioCacheType) -and ($null -ne $compiledAssembly)) {
        $bfTls = [System.Reflection.BindingFlags]'Public,Static'
        $pValTls = $bioCacheType.GetProperty('ValidadorCadenaConexion', $bfTls)
        $pCadTls = $bioCacheType.GetProperty('SeamCadenaConexion', $bfTls)
        $mConsTls = $bioCacheType.GetMethod('ConsultarPlantillasDesdeBd', [System.Reflection.BindingFlags]'NonPublic,Static')
        $valCoreTls = $compiledAssembly.GetType('Gym_System.Core.ValidadorConexionSql')
        $okTls = $false; $detTls = ''
        if (($null -eq $pValTls) -or ($null -eq $pCadTls) -or ($null -eq $mConsTls) -or ($null -eq $valCoreTls)) {
            $detTls = "Falta BiometricCache.ValidadorCadenaConexion/SeamCadenaConexion/ConsultarPlantillasDesdeBd o ValidadorConexionSql"
        } else {
            $delTls = [Delegate]::CreateDelegate([Action[string]], $valCoreTls.GetMethod('ExigirCifradoSiEsRed'))
            $errRed = $null; $errSinPolitica = $null
            try {
                # a) Cadena de red sin TLS verificado (TEST-NET 192.0.2.0/24): rechazada por la política antes de abrir conexión.
                $pValTls.SetValue($null, $delTls)
                $pCadTls.SetValue($null, 'Data Source=192.0.2.10,1433;Initial Catalog=SistemaGimnasio;User ID=u;Password=p;Encrypt=False;TrustServerCertificate=True;Connect Timeout=1')
                $swTls = [System.Diagnostics.Stopwatch]::StartNew()
                try { [void]$mConsTls.Invoke($null, @()) } catch { $e = $_.Exception; while ($null -ne $e.InnerException) { $e = $e.InnerException }; $errRed = $e }
                $swTls.Stop()
                # b) Sin política configurada y sin seam (cadena de GymDbConnection): fail-closed sin conectar.
                $pValTls.SetValue($null, $null)
                $pCadTls.SetValue($null, $null)
                try { [void]$mConsTls.Invoke($null, @()) } catch { $e = $_.Exception; while ($null -ne $e.InnerException) { $e = $e.InnerException }; $errSinPolitica = $e }
            } finally {
                $pValTls.SetValue($null, $null)
                $pCadTls.SetValue($null, $null)
            }
            # Si no hay GymDbConnection en el host de pruebas la carga devuelve vacía sin conectar (no hay cadena que validar); ambas salidas son seguras.
            $okRed = ($errRed -is [System.InvalidOperationException]) -and ($errRed.Message -match 'TLS') -and ($swTls.ElapsedMilliseconds -lt 900)
            $okSinPol = ($null -eq $errSinPolitica) -or (($errSinPolitica -is [System.InvalidOperationException]) -and ($errSinPolitica.Message -match 'ValidadorCadenaConexion'))
            $okTls = $okRed -and $okSinPol
            $detTls = "red sin TLS: $(if ($errRed) { $errRed.GetType().Name + ': ' + $errRed.Message } else { 'sin excepción' }) ($($swTls.ElapsedMilliseconds) ms); sin política: $(if ($errSinPolitica) { $errSinPolitica.GetType().Name + ': ' + $errSinPolitica.Message } else { 'sin cadena configurada' })"
        }
        Assert-Check "Seguridad red (#39 R1): BiometricCache rechaza cargar plantillas por red sin TLS verificado y es fail-closed sin política configurada" $okTls $detTls
    } else {
        Assert-Check "Seguridad red (#39 R1): BiometricCache rechaza cargar plantillas por red sin TLS verificado y es fail-closed sin política configurada" $false "No se compiló BiometricCache.cs o el ensamblado de Core"
    }

    # Punto 5 R2: funciones del instalador con el MISMO validador de la app (cargado desde un Gym_System.Core compilado en fresco).
    if (($null -ne $compiledAssembly) -and ($null -ne $asmBytes)) {
        $tlsTemp = Join-Path ([System.IO.Path]::GetTempPath()) ("AsistenciaTlsInst_" + [System.Guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path $tlsTemp -Force | Out-Null
        try {
            $coreTmpDll = Join-Path $tlsTemp "Gym_System.Core.dll"
            [System.IO.File]::WriteAllBytes($coreTmpDll, $asmBytes)
            Import-Module (Join-Path $RepoRoot "scripts\GymPackage.Common.psm1") -Force
            $csRed = "Data Source=sql-gimnasio.local,1433;Initial Catalog=SistemaGimnasio;Integrated Security=True"
            $rechazoRed = Test-GymConnectionStringTls -ConnectionString $csRed -CoreAssemblyPath $coreTmpDll
            $csRedTls = Add-GymConnectionStringTls -ConnectionString $csRed
            $rechazoTls = Test-GymConnectionStringTls -ConnectionString $csRedTls -CoreAssemblyPath $coreTmpDll
            $rechazoTrust = Test-GymConnectionStringTls -ConnectionString ($csRed + ";Encrypt=True;TrustServerCertificate=True") -CoreAssemblyPath $coreTmpDll
            $rechazoLocal = Test-GymConnectionStringTls -ConnectionString "Data Source=(localdb)\MSSQLLocalDB;Initial Catalog=SistemaGimnasio;Integrated Security=True" -CoreAssemblyPath $coreTmpDll
            $bTls = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($csRedTls)
            $okInst = (-not [string]::IsNullOrWhiteSpace($rechazoRed)) -and ($rechazoRed -match 'TLS') -and ($null -eq $rechazoTls) -and
                (-not [string]::IsNullOrWhiteSpace($rechazoTrust)) -and ($null -eq $rechazoLocal) -and $bTls.Encrypt -and (-not $bTls.TrustServerCertificate) -and ($bTls.DataSource -eq 'sql-gimnasio.local,1433')
            Assert-Check "Instalador (#39 R2): Test-GymConnectionStringTls aplica el validador de la app (red sin TLS o con TrustServerCertificate=True rechazada; LocalDB aceptada) y Add-GymConnectionStringTls genera una cadena aceptada" $okInst "red=$rechazoRed; con TLS=$rechazoTls; trust=$(-not [string]::IsNullOrWhiteSpace($rechazoTrust)); local=$rechazoLocal"
        } finally {
            Remove-Item -LiteralPath $tlsTemp -Recurse -Force -ErrorAction SilentlyContinue
        }
    } else {
        Assert-Check "Instalador (#39 R2): Test-GymConnectionStringTls aplica el validador de la app" $false "No se compiló Gym_System.Core"
    }

    # Captura descartada (#39 + R1 + #47 menor): FingerprintManager -> UCVerifyFingerprint -> manejador real DespachadorLecturasAcceso.Verificador_LecturaNoIdentificada -> Dispatcher real (orden FIFO).
    if ($cscExe -and (Test-Path -LiteralPath $dpurunetDllPath) -and (Test-Path -LiteralPath $despachadorAccesoPath) -and ($null -ne $compiledAssembly)) {
        $bioUiTemp = Join-Path ([System.IO.Path]::GetTempPath()) ("AsistenciaBioUi_" + [System.Guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path $bioUiTemp -Force | Out-Null
        $bioUiDll = Join-Path $bioUiTemp "AsistenciaBioUi.dll"
        $dispHarnessPath = Join-Path $bioUiTemp "DispatcherRaceHarness.cs"
        $bioDir = Join-Path $RepoRoot "BiometricApp\BiometricApp\BiometricApp"
        $coreAsisPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Asistencia.cs"
        try {
            Add-Type -AssemblyName WindowsBase
            $windowsBaseDll = [System.Windows.Threading.Dispatcher].Assembly.Location
            $dispHarnessCode = @'
using System;
using System.Collections.Generic;
using System.Reflection;
using System.Threading;
using System.Windows.Threading;
using BiometricApp;
using DPUruNet;
using Gym_System.Core;
using Sistema_Gimnasio.Seguridad;

namespace Gym_System.Tests
{
    public static class CapturaDescartadaDispatcherTest
    {
        public static string Ejecutar()
        {
            FingerprintManager mgr = FingerprintManager.Instance;
            UCVerifyFingerprint uc = new UCVerifyFingerprint();
            CoordinadorSolicitudesAcceso coord = new CoordinadorSolicitudesAcceso();
            List<string> panel = new List<string>();
            List<string> ordenEjecucion = new List<string>();
            Dispatcher uiDispatcher = null;
            ManualResetEventSlim uiLista = new ManualResetEventSlim(false);
            ManualResetEventSlim uiPausada = new ManualResetEventSlim(false);
            ManualResetEventSlim liberarColaUi = new ManualResetEventSlim(false);
            ManualResetEventSlim todoTerminado = new ManualResetEventSlim(false);
            Exception errorUi = null;

            Thread hiloUi = new Thread(() =>
            {
                try
                {
                    uiDispatcher = Dispatcher.CurrentDispatcher;
                    uiLista.Set();
                    Dispatcher.Run();
                }
                catch (Exception ex) { errorUi = ex; }
                finally { todoTerminado.Set(); }
            });
            hiloUi.SetApartmentState(ApartmentState.STA);
            hiloUi.IsBackground = true;
            hiloUi.Start();

            if (!uiLista.Wait(5000)) throw new Exception("Dispatcher STA no inició.");

            try
            {
                MethodInfo miOnDescartada = typeof(UCVerifyFingerprint).GetMethod(
                    "OnCapturaDescartada",
                    BindingFlags.NonPublic | BindingFlags.Instance);
                EventHandler<AvisoLectorEventArgs> delUc = (EventHandler<AvisoLectorEventArgs>)Delegate.CreateDelegate(typeof(EventHandler<AvisoLectorEventArgs>), uc, miOnDescartada);
                mgr.CapturaDescartada += delUc;

                // Manejador REAL de producción (DespachadorLecturasAcceso.Verificador_LecturaNoIdentificada, invocado por SistemaAcceso):
                DespachadorLecturasAcceso despachador = new DespachadorLecturasAcceso(
                    coord,
                    () => uiDispatcher,
                    () => true,
                    (solicitud, idMiembro, turno) => panel.Add("HUELLA " + idMiembro),
                    (solicitud, resultado) =>
                    {
                        ordenEjecucion.Add("DESCARTADA");
                        panel.Add("NO ADMITIR: " + resultado.Decision.Estado + " (" + resultado.Decision.Motivo + ")");
                    });
                uc.LecturaNoIdentificada += despachador.Verificador_LecturaNoIdentificada;

                // 1) Pausar la cola del Dispatcher real para poder encolar el resultado de Ana ANTES de la invalidación.
                uiDispatcher.BeginInvoke((Action)(() =>
                {
                    uiPausada.Set();
                    liberarColaUi.Wait(5000);
                }));
                if (!uiPausada.Wait(5000)) throw new Exception("El hilo UI no alcanzó el punto de pausa.");

                // 2) Resultado ya completado de Ana encolado PRIMERO en la cola FIFO del Dispatcher real.
                long sAna = coord.Iniciar();
                uiDispatcher.BeginInvoke((Action)(() =>
                {
                    ordenEjecucion.Add("ANA");
                    coord.PublicarSiVigente(sAna, () => panel.Add("ADMITIR Ana"));
                }));

                // 3) Antes de que el Dispatcher ejecute a Ana, llega una captura descartada en el hilo de captura.
                Thread hiloCaptura = new Thread(() =>
                {
                    mgr.SimularCapturaDescartada("Captura incompleta (DP_QUALITY_SCANNER_FAILURE). Vuelva a colocar el dedo.");
                });
                hiloCaptura.Start();
                if (!hiloCaptura.Join(5000)) throw new Exception("El hilo de captura no terminó.");

                // 4) Soltar la cola real: ANA se ejecuta primero en el Dispatcher, pero ya quedó invalidada y se descarta.
                uiDispatcher.BeginInvoke((Action)(() => uiDispatcher.BeginInvokeShutdown(DispatcherPriority.Background)));
                liberarColaUi.Set();
                if (!todoTerminado.Wait(5000)) throw new Exception("El Dispatcher no drenó la cola a tiempo.");
                if (errorUi != null) throw errorUi;

                if (ordenEjecucion.Count != 2 || ordenEjecucion[0] != "ANA" || ordenEjecucion[1] != "DESCARTADA")
                    throw new Exception("Orden de ejecución del Dispatcher inesperado: " + string.Join(" -> ", ordenEjecucion));
                if (panel.Count != 1 || !panel[0].StartsWith("NO ADMITIR: NoIdentificado", StringComparison.Ordinal))
                    throw new Exception("Ana se pintó o faltó no identificado: " + string.Join(" | ", panel));

                return "Dispatcher real + DespachadorLecturasAcceso ejecutó " + string.Join(" -> ", ordenEjecucion) + "; panel=" + string.Join(" | ", panel);
            }
            finally
            {
                liberarColaUi.Set();
                if (uiDispatcher != null && !uiDispatcher.HasShutdownStarted)
                    uiDispatcher.BeginInvokeShutdown(DispatcherPriority.Send);
                try { uc.Dispose(); } catch { }
                FingerprintManager.ResetearParaPruebas();
            }
        }
    }

    // Del callback del SDK a la tarjeta de la recepción, con el control, el despachador, el coordinador y el Dispatcher de producción (#88).
    // La entrada manual entra como en SistemaAcceso: pide su número al coordinador sin pasar por el lector.
    public static class LecturaTardiaTest
    {
        public static string Ejecutar()
        {
            string[] momentos = { "al extraer sin éxito", "al extraer con error", "al extraer", "al entregar", "al identificar", "sin coincidencia", "sin SQL" };
            List<string> hechos = new List<string>();
            try
            {
                foreach (string momento in momentos)
                {
                    bool identifica = momento == "al extraer" || momento == "al entregar" || momento == "al identificar";
                    string vigente = identifica ? "HUELLA 1" : momento == "sin SQL" ? "DatosNoDisponibles" : "NoIdentificado";
                    Exigir(Probar(momento, ""), vigente, momento + ", lectura vigente");
                    // Alta abierta y cerrada mientras se procesa el dedo: la decisión de la persona anterior ya no vale...
                    Exigir(Probar(momento, "alta"), "NoIdentificado", momento + ", con un alta en medio");
                    // ...pero una entrada manual hecha después del alta no se sustituye.
                    Exigir(Probar(momento, "alta+manual"), "MANUAL", momento + ", con un alta y una entrada manual en medio");
                    // Sin alta el turno no cambia: tampoco se sustituye, salvo por una huella identificada, que registra su propia entrada (#90).
                    Exigir(Probar(momento, "manual"), identifica ? vigente : "MANUAL", momento + ", con una entrada manual en el mismo turno");
                    Exigir(Probar(momento, "manual+alta"), "MANUAL", momento + ", con una entrada manual y después un alta");
                    // Un dedo puesto después de la entrada manual sí cuenta, aunque tampoco sirva.
                    Exigir(Probar(momento, "manual", true), vigente, momento + ", con otro toque después de la entrada manual");
                    hechos.Add(momento);
                }

                // Sin nada que extraer ni identificar: el hilo del lector se detiene entre la llegada de la respuesta y el aviso. En «al volver
                // a pedir» lo que falla es la petición siguiente a un toque que no sirvió.
                foreach (string momento in new[] { "captura incompleta", "sin respuesta", "sin petición", "lector perdido", "al volver a pedir" })
                {
                    Exigir(Probar(momento, ""), "NoIdentificado", momento + ", lectura vigente");
                    Exigir(Probar(momento, "manual"), "MANUAL", momento + ", con una entrada manual antes del aviso");
                    // El lector perdido ya no entrega más toques.
                    if (momento != "lector perdido") Exigir(Probar(momento, "manual", true), "NoIdentificado", momento + ", con otro toque después de la entrada manual");
                    hechos.Add(momento);
                }
            }
            finally
            {
                BiometricCache.SeamVersionHuellas = null;
                BiometricCache.SeamCargadorDatos = null;
                BiometricCache.SeamComparador = null;
                BiometricCache.Limpiar();
                FingerprintManager.ResetearParaPruebas();
            }

            return "Lectura vigente, con un alta, una entrada manual o ambas en medio, y con otro toque posterior: " + string.Join(", ", hechos);
        }

        private static void Exigir(string obtenido, string esperado, string caso)
        {
            if (obtenido != esperado) throw new Exception(caso + ": la tarjeta muestra «" + obtenido + "» (esperado «" + esperado + "»).");
        }

        // Devuelve lo último que se pintó en la tarjeta. enMedio es lo que hace el operador mientras se procesa el dedo.
        private static string Probar(string momento, string enMedio, bool otroToque = false)
        {
            FingerprintManager.ResetearParaPruebas();
            FingerprintManager lector = FingerprintManager.Instance;
            CoordinadorSolicitudesAcceso coord = new CoordinadorSolicitudesAcceso(() => lector.Turno);
            Dispatcher dispatcher = Dispatcher.CurrentDispatcher;
            string tarjeta = "ANTERIOR";
            Action operar = () =>
            {
                string[] pasos = enMedio.Split(new[] { '+' }, StringSplitOptions.RemoveEmptyEntries);
                enMedio = "";
                foreach (string paso in pasos)
                {
                    if (paso == "alta")
                    {
                        lector.Reservar(coord);
                        lector.Liberar(coord);
                        lector.IniciarVerificacion();
                        continue;
                    }

                    long solicitud = coord.Iniciar();
                    dispatcher.BeginInvoke((Action)(() => coord.PublicarSiVigente(solicitud, () => tarjeta = "MANUAL")));
                }
            };

            Fmd huella = BiometricCache.CrearFmdMock(new byte[] { 9, 0, 0 });
            BiometricCache.Limpiar();
            BiometricCache.SeamVersionHuellas = () => 1;
            BiometricCache.SeamCargadorDatos = () =>
            {
                if (momento != "sin SQL") return new[] { new BiometricRecord(1, "Socio 1", "Plan", DateTime.Today, huella) };
                operar();
                throw new InvalidOperationException("SQL caído");
            };
            BiometricCache.SeamComparador = (a, b) =>
            {
                if (momento == "al identificar" || momento == "sin coincidencia") operar();
                return new CompareResult(Constants.ResultCode.DP_SUCCESS, momento == "sin coincidencia" ? int.MaxValue : 0);
            };

            Reader pendiente = null;
            lector.SeamDetectarLector = () => new Reader { Description = (Reader.ReaderDescription)System.Runtime.Serialization.FormatterServices.GetUninitializedObject(typeof(Reader.ReaderDescription)) };
            lector.SeamAbrirLector = l => Constants.ResultCode.DP_SUCCESS;
            lector.SeamCerrarLector = l => { };
            lector.SeamCancelarMuestra = () => { };
            lector.SeamPedirMuestra = l =>
            {
                bool primera = pendiente == null;
                pendiente = l;
                if (primera || momento != "al volver a pedir") return Constants.ResultCode.DP_SUCCESS;
                operar();
                return Constants.ResultCode.DP_FAILURE;
            };
            lector.SeamExtraerCaracteristicas = f =>
            {
                if (momento.StartsWith("al extraer")) operar();
                if (momento == "al extraer con error") throw new InvalidOperationException("extracción interrumpida");
                return momento == "al extraer sin éxito" ? null : huella;
            };
            if (momento == "al entregar") lector.HuellaParaVerificar += (s, e) => operar();

            using (UCVerifyFingerprint uc = new UCVerifyFingerprint())
            {
                DespachadorLecturasAcceso despachador = new DespachadorLecturasAcceso(
                    coord,
                    () => dispatcher,
                    () => true,
                    (solicitud, idMiembro, turno) => tarjeta = "HUELLA " + idMiembro,
                    (solicitud, resultado) => tarjeta = resultado.Decision.Estado.ToString());
                uc.HuellaVerificada += despachador.Verificador_HuellaVerificada;
                uc.IdentificacionNoDisponible += despachador.Verificador_IdentificacionNoDisponible;
                uc.LecturaNoIdentificada += despachador.Verificador_LecturaNoIdentificada;
                // Con «sin SQL» la precarga del control no debe consumir el fallo: se carga al leer. Se cambia antes de crear la ventana
                // porque en Windows crearla ya puede ejecutar su Load.
                Func<IEnumerable<BiometricRecord>> cargador = BiometricCache.SeamCargadorDatos;
                BiometricCache.SeamCargadorDatos = () => new BiometricRecord[0];
                if (uc.Handle == IntPtr.Zero) throw new Exception("Sin ventana.");
                typeof(UCVerifyFingerprint).GetMethod("UCVerifyFingerprint_Load", BindingFlags.NonPublic | BindingFlags.Instance).Invoke(uc, new object[] { uc, EventArgs.Empty });
                if (!SpinWait.SpinUntil(() => pendiente != null && BiometricCache.EstaCargada, 10000)) throw new Exception(momento + ": la recepción no empezó a leer (muestra pedida: " + (pendiente != null) + ", plantillas cargadas: " + BiometricCache.EstaCargada + ", fallo: " + uc.UltimoFallo + ").");
                BiometricCache.SeamCargadorDatos = cargador;
                BiometricCache.Invalidar();

                // La persona anterior tiene su decisión en pantalla; se pone otro dedo.
                coord.Iniciar();
                Delegate callback = (Delegate)typeof(Reader).GetField("On_Captured", BindingFlags.Instance | BindingFlags.NonPublic).GetValue(pendiente);
                bool sinImagen = momento == "captura incompleta" || momento == "lector perdido" || momento == "al volver a pedir";
                CaptureResult respuesta = momento == "sin respuesta" ? null : new CaptureResult(
                    momento == "lector perdido" ? Constants.ResultCode.DP_DEVICE_FAILURE : Constants.ResultCode.DP_SUCCESS,
                    Constants.CaptureQuality.DP_QUALITY_GOOD, 0,
                    sinImagen ? null : (Fid)System.Runtime.Serialization.FormatterServices.GetUninitializedObject(typeof(Fid)));
                Action entregar = () => callback.DynamicInvoke(new object[] { respuesta });
                if (momento == "sin petición") typeof(FingerprintManager).GetField("_capturandoFlag", BindingFlags.Instance | BindingFlags.NonPublic).SetValue(lector, 0);
                if (momento == "captura incompleta" || momento == "sin respuesta" || momento == "sin petición" || momento == "lector perdido") EntregarEnPausa(lector, entregar, operar);
                else entregar();
                dispatcher.Invoke(new Action(() => { }), DispatcherPriority.Background);
                if (otroToque)
                {
                    // Lo que quede en la tarjeta tiene que haberlo publicado el segundo toque.
                    tarjeta = "SIN PUBLICAR";
                    entregar();
                    dispatcher.Invoke(new Action(() => { }), DispatcherPriority.Background);
                }
            }

            return tarjeta;
        }

        // El callback llega en el hilo del lector y se queda esperando el candado del administrador, que toma nada más recibir la respuesta.
        // Entretanto actúa el operador y después el callback sigue hasta avisar.
        private static void EntregarEnPausa(FingerprintManager lector, Action entregar, Action operar)
        {
            object candado = typeof(FingerprintManager).GetField("_peticion", BindingFlags.Instance | BindingFlags.NonPublic).GetValue(lector);
            Exception error = null;
            Thread hilo = new Thread(() => { try { entregar(); } catch (Exception ex) { error = ex; } });
            hilo.IsBackground = true;
            lock (candado)
            {
                hilo.Start();
                System.Diagnostics.Stopwatch detenido = new System.Diagnostics.Stopwatch();
                // Detenido un rato seguido: no es una espera pasajera anterior al candado.
                bool enPausa = SpinWait.SpinUntil(() =>
                {
                    if ((hilo.ThreadState & ThreadState.WaitSleepJoin) == 0) detenido.Reset();
                    else detenido.Start();
                    return detenido.ElapsedMilliseconds >= 100;
                }, 10000);
                if (!enPausa) throw new Exception("El hilo del lector no se detuvo en el candado.");
                operar();
            }

            if (!hilo.Join(10000)) throw new Exception("El hilo del lector no terminó.");
            if (error != null) throw error;
        }
    }

    // Issue #136: del callback del SDK a DecisionAcceso a través de UCVerifyFingerprint y DespachadorLecturasAcceso.
    // Distingue fallo/desconexión del lector de una huella no reconocida o captura descartada mediante AvisoLectorEventArgs.FalloLector.
    public static class FalloLectorAccesoTest
    {
        public static string Ejecutar()
        {
            List<string> hechos = new List<string>();
            try
            {
                Probar("desconexion", true);
                hechos.Add("desconexion (DP_DEVICE_FAILURE)");
                Probar("error generico", true);
                hechos.Add("error generico sin palabras clave");
                Probar("sin coincidencia", false);
                hechos.Add("huella sin coincidencia");
                Probar("captura descartada", false);
                hechos.Add("captura descartada con texto de lector");
            }
            finally
            {
                BiometricCache.SeamVersionHuellas = null;
                BiometricCache.SeamCargadorDatos = null;
                BiometricCache.SeamComparador = null;
                BiometricCache.Limpiar();
                FingerprintManager.ResetearParaPruebas();
            }

            return "Distinguió fallo de hardware de huella no reconocida sin registrar entrada: " + string.Join(", ", hechos);
        }

        private static void Probar(string caso, bool esperaFalloLector)
        {
            FingerprintManager.ResetearParaPruebas();
            FingerprintManager lector = FingerprintManager.Instance;
            CoordinadorSolicitudesAcceso coord = new CoordinadorSolicitudesAcceso(() => lector.Turno);
            Dispatcher dispatcher = Dispatcher.CurrentDispatcher;
            int verificaciones = 0;
            ResultadoAcceso publicado = null;
            AvisoLectorEventArgs ultimoAviso = null;

            Fmd huella = BiometricCache.CrearFmdMock(new byte[] { 9, 0, 0 });
            BiometricCache.Limpiar();
            BiometricCache.SeamVersionHuellas = () => 1;
            BiometricCache.SeamCargadorDatos = () => new[] { new BiometricRecord(1, "Socio 1", "Plan", DateTime.Today, huella) };
            BiometricCache.SeamComparador = (a, b) => new CompareResult(Constants.ResultCode.DP_SUCCESS, int.MaxValue);

            Reader pendiente = null;
            lector.SeamDetectarLector = () => new Reader { Description = (Reader.ReaderDescription)System.Runtime.Serialization.FormatterServices.GetUninitializedObject(typeof(Reader.ReaderDescription)) };
            lector.SeamAbrirLector = l => Constants.ResultCode.DP_SUCCESS;
            lector.SeamCerrarLector = l => { };
            lector.SeamCancelarMuestra = () => { };
            lector.SeamPedirMuestra = l => { pendiente = l; return Constants.ResultCode.DP_SUCCESS; };
            lector.SeamExtraerCaracteristicas = f => huella;

            using (UCVerifyFingerprint uc = new UCVerifyFingerprint())
            {
                DespachadorLecturasAcceso despachador = new DespachadorLecturasAcceso(
                    coord,
                    () => dispatcher,
                    () => true,
                    (solicitud, idMiembro, turno) => verificaciones++,
                    (solicitud, resultado) => publicado = resultado);
                uc.HuellaVerificada += despachador.Verificador_HuellaVerificada;
                uc.IdentificacionNoDisponible += despachador.Verificador_IdentificacionNoDisponible;
                uc.LecturaNoIdentificada += (s, e) => ultimoAviso = e;
                uc.LecturaNoIdentificada += despachador.Verificador_LecturaNoIdentificada;

                if (uc.Handle == IntPtr.Zero) throw new Exception("Sin ventana.");
                typeof(UCVerifyFingerprint).GetMethod("UCVerifyFingerprint_Load", BindingFlags.NonPublic | BindingFlags.Instance).Invoke(uc, new object[] { uc, EventArgs.Empty });
                if (!SpinWait.SpinUntil(() => pendiente != null && BiometricCache.EstaCargada, 10000))
                    throw new Exception(caso + ": la recepción no empezó a leer.");

                Delegate callback = (Delegate)typeof(Reader).GetField("On_Captured", BindingFlags.Instance | BindingFlags.NonPublic).GetValue(pendiente);
                if (caso == "desconexion")
                {
                    CaptureResult respuesta = new CaptureResult(Constants.ResultCode.DP_DEVICE_FAILURE, Constants.CaptureQuality.DP_QUALITY_GOOD, 0, null);
                    callback.DynamicInvoke(new object[] { respuesta });
                }
                else if (caso == "error generico")
                {
                    lector.SimularErrorLector("Falla interna 0x1F");
                }
                else if (caso == "captura descartada")
                {
                    callback.DynamicInvoke(new object[] { null });
                }
                else
                {
                    CaptureResult respuesta = new CaptureResult(
                        Constants.ResultCode.DP_SUCCESS,
                        Constants.CaptureQuality.DP_QUALITY_GOOD,
                        0,
                        (Fid)System.Runtime.Serialization.FormatterServices.GetUninitializedObject(typeof(Fid)));
                    callback.DynamicInvoke(new object[] { respuesta });
                }

                dispatcher.Invoke(new Action(() => { }), DispatcherPriority.Background);
            }

            if (verificaciones != 0)
                throw new Exception(caso + ": intentó verificar/registrar entrada (" + verificaciones + ").");
            if (ultimoAviso == null || ultimoAviso.FalloLector != esperaFalloLector)
                throw new Exception(caso + ": AvisoLectorEventArgs.FalloLector=" + (ultimoAviso != null ? ultimoAviso.FalloLector.ToString() : "null") + " (esperado " + esperaFalloLector + ").");
            if (publicado == null || publicado.Decision == null)
                throw new Exception(caso + ": no se publicó ninguna decisión.");
            if (publicado.AsistenciaRegistrada || publicado.YaRegistradaEnVentana || publicado.AsistenciaId.HasValue)
                throw new Exception(caso + ": registró asistencia indebidamente.");

            DecisionAcceso d = publicado.Decision;
            if (d.PuedeAdmitir || d.Estado != EstadoDecisionAcceso.NoIdentificado)
                throw new Exception(caso + ": decisión inesperada " + d.Estado);

            string accion = d.AccionSugerida ?? string.Empty;
            if (accion.IndexOf("entrada manual", StringComparison.OrdinalIgnoreCase) < 0)
                throw new Exception(caso + ": no ofrece entrada manual: " + accion);

            if (esperaFalloLector)
            {
                if (accion.IndexOf("reconectar", StringComparison.OrdinalIgnoreCase) < 0 || accion.IndexOf("dedo", StringComparison.OrdinalIgnoreCase) >= 0)
                    throw new Exception(caso + ": siguiente paso incorrecto ante fallo del lector: " + accion);
                if (d.Motivo.IndexOf("Huella no reconocida", StringComparison.OrdinalIgnoreCase) >= 0)
                    throw new Exception(caso + ": motivo engañoso ante fallo del lector: " + d.Motivo);
            }
            else
            {
                if (accion.IndexOf("dedo", StringComparison.OrdinalIgnoreCase) < 0 || accion.IndexOf("reconectar", StringComparison.OrdinalIgnoreCase) >= 0)
                    throw new Exception(caso + ": siguiente paso incorrecto ante lectura no reconocida: " + accion);
            }
        }
    }
}
'@
            [System.IO.File]::WriteAllText($dispHarnessPath, $dispHarnessCode, (New-Object System.Text.UTF8Encoding($false)))
            $coreDirBio = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core"
            $segFilesBio = Get-ChildItem -LiteralPath (Join-Path $coreDirBio "Seguridad") -Filter "*.cs" -File | ForEach-Object { $_.FullName }
            $bioUiArgs = @("/nologo", "/target:library", "/langversion:7.3", "/out:$bioUiDll", "/reference:$dpurunetDllPath", "/r:$windowsBaseDll",
                "/r:System.dll", "/r:System.Core.dll", "/r:System.Data.dll", "/r:System.Configuration.dll", "/r:System.Xml.dll", "/r:System.Drawing.dll", "/r:System.Windows.Forms.dll",
                (Join-Path $bioDir "BiometricCache.cs"), (Join-Path $bioDir "FingerprintManager.cs"), (Join-Path $bioDir "UCVerifyFingerprint.cs"), (Join-Path $bioDir "UCVerifyFingerprint.Designer.cs"),
                (Join-Path $bioDir "frmDBEnrollment.cs"), (Join-Path $bioDir "frmDBEnrollment.Designer.cs"),
                (Join-Path $coreDirBio "VigenciaCalculador.cs"), $coreAsisPath, $despachadorAccesoPath, $dispHarnessPath) + $segFilesBio
            $bioUiOut = & $cscExe @bioUiArgs 2>&1
            if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $bioUiDll)) {
                Assert-Check "UI (#39 R1): captura descartada con Dispatcher real y manejador real de producción" $false "Error compilando BiometricApp + DespachadorLecturasAcceso + DispatcherRaceHarness: $($bioUiOut -join '; ')"
            } else {
                [void][System.Reflection.Assembly]::LoadFrom($dpurunetDllPath)
                $bioUiAsm = [System.Reflection.Assembly]::Load([System.IO.File]::ReadAllBytes($bioUiDll))
                $raceType = $bioUiAsm.GetType("Gym_System.Tests.CapturaDescartadaDispatcherTest")
                $raceDetail = [string]$raceType.GetMethod("Ejecutar").Invoke($null, $null)
                Assert-Check "UI (#39 R1 + #47 menor): con Dispatcher real y manejador de producción (DespachadorLecturasAcceso), el resultado de Ana encolado antes que la captura descartada se descarta porque la secuencia incrementa atómicamente en el hilo de captura antes de encolar" $true $raceDetail
                $tardiaDetail = try { [string]$bioUiAsm.GetType("Gym_System.Tests.LecturaTardiaTest").GetMethod("Ejecutar").Invoke($null, $null) } catch { "FALLO: " + $_.Exception.GetBaseException().Message }
                Assert-Check "UI (#88, #90): una huella, un descarte o un fallo que termina tarde invalida la decisión anterior, pero nunca una entrada manual posterior a un alta; un descarte o un fallo, tampoco la del mismo turno" (-not $tardiaDetail.StartsWith("FALLO")) $tardiaDetail
                $falloLectorDetail = try { [string]$bioUiAsm.GetType("Gym_System.Tests.FalloLectorAccesoTest").GetMethod("Ejecutar").Invoke($null, $null) } catch { "FALLO: " + $_.Exception.GetBaseException().Message }
                Assert-Check "UI (#136): desconexión o fallo del lector distingue estructuralmente el hardware de una huella no reconocida, indica reconectar y ofrece entrada manual sin registrar entrada" (-not $falloLectorDetail.StartsWith("FALLO")) $falloLectorDetail
            }
        } finally {
            Remove-Item -LiteralPath $bioUiTemp -Recurse -Force -ErrorAction SilentlyContinue
        }
    } else {
        Assert-Check "UI (#39 R1): captura descartada con Dispatcher real y manejador real de producción" $false "Falta csc.exe, libs/DPUruNet.dll, DespachadorLecturasAcceso.cs o el ensamblado de Core"
    }

    # Fin de sesión por el servidor o por el tope de 12 h (#39 R2 #4): el MonitorInactividad de producción dispara el mismo
    # bloqueo que la inactividad (#31) en cuanto la renovación devuelve false o se alcanza el tope; un fallo transitorio no bloquea.
    $monitorPath = Join-Path $RepoRoot "Sistema_Gimnasio\Seguridad\MonitorInactividad.cs"
    if ($cscExe -and (Test-Path -LiteralPath $monitorPath)) {
        $finTemp = Join-Path ([System.IO.Path]::GetTempPath()) ("AsistenciaFinSesion_" + [System.Guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path $finTemp -Force | Out-Null
        try {
            Add-Type -AssemblyName WindowsBase
            Add-Type -AssemblyName PresentationCore
            Add-Type -AssemblyName System.Xaml
            $wbDll = [System.Windows.Threading.Dispatcher].Assembly.Location
            $pcDll = [System.Windows.Input.InputManager].Assembly.Location
            $xamlDll = [System.Xaml.XamlType].Assembly.Location
            $finHarness = Join-Path $finTemp "FinSesionHarness.cs"
            $finDll = Join-Path $finTemp "FinSesion.dll"
            [System.IO.File]::WriteAllText($finHarness, @'
using System;
using System.Reflection;
using Gym_System.Core;
using Sistema_Gimnasio.Seguridad;

namespace Gym_System.Tests
{
    public static class FinSesionAppTest
    {
        private static DateTime _reloj;

        private static bool Disparar(MonitorInactividad monitor)
        {
            bool disparado = false;
            EventHandler h = (s, e) => disparado = true;
            monitor.InactividadDetectada += h;
            typeof(MonitorInactividad).GetField("_activo", BindingFlags.NonPublic | BindingFlags.Instance).SetValue(monitor, true);
            typeof(MonitorInactividad).GetField("_bloqueoEnCurso", BindingFlags.NonPublic | BindingFlags.Instance).SetValue(monitor, false);
            typeof(MonitorInactividad).GetMethod("Timer_Tick", BindingFlags.NonPublic | BindingFlags.Instance).Invoke(monitor, new object[] { null, EventArgs.Empty });
            monitor.InactividadDetectada -= h;
            return disparado;
        }

        public static string Ejecutar()
        {
            DateTime t0 = new DateTime(2026, 12, 1, 12, 0, 0, DateTimeKind.Utc);
            _reloj = t0;
            SesionOperador.ConfigurarRelojUtc(() => _reloj);
            TimeSpan intervaloPrevio = SesionOperador.IntervaloRenovacionServidor;
            Func<byte[], bool> renovadorPrevio = SesionOperador.RenovadorSesionServidor;
            MonitorInactividad monitor = new MonitorInactividad(intervaloRevision: TimeSpan.FromHours(1));
            try
            {
                SesionOperador.IntervaloRenovacionServidor = TimeSpan.Zero;
                OperadorAutenticado op = new OperadorAutenticado(7, "admin.app", "Admin App", RolOperador.Admin, t0, false, new byte[32]);

                // a) Fallo transitorio de la renovación (excepción): la sesión sigue vigente y el monitor no bloquea.
                SesionOperador.RenovadorSesionServidor = t => { throw new InvalidOperationException("SQL caído"); };
                SesionOperador.Iniciar(op, t0);
                _reloj = t0.AddSeconds(30);
                if (!SesionOperador.RegistrarActividad(_reloj)) throw new Exception("Un fallo transitorio de la renovación cerró la sesión.");
                if (Disparar(monitor)) throw new Exception("El monitor bloqueó por un fallo transitorio de la renovación.");

                // b) El servidor rechaza la renovación (false): RegistrarActividad false, motivo del servidor y el monitor bloquea.
                SesionOperador.RenovadorSesionServidor = t => false;
                _reloj = t0.AddSeconds(60);
                if (SesionOperador.RegistrarActividad(_reloj)) throw new Exception("RegistrarActividad ignoró el false de la renovación.");
                if (SesionOperador.MotivoFinSesion != SesionOperador.MotivoFinServidor) throw new Exception("Motivo inesperado: " + SesionOperador.MotivoFinSesion);
                if (!Disparar(monitor)) throw new Exception("El MonitorInactividad no disparó el bloqueo tras el rechazo del servidor.");
                string msg = null;
                try { Autorizacion.ExigirAutenticado("Prueba fin de sesión"); } catch (AutorizacionException ex) { msg = ex.Message; }
                if (msg != SesionOperador.MotivoFinServidor || SesionOperador.Actual != null) throw new Exception("Autorizacion no cerró la sesión con el motivo del servidor: " + (msg ?? "(sin excepción)"));

                // c) Tope absoluto de 12 h con actividad continua y renovaciones aceptadas: bloqueo inmediato con su motivo.
                SesionOperador.RenovadorSesionServidor = t => true;
                SesionOperador.Iniciar(op, t0);
                TimeSpan paso = TimeSpan.FromMinutes(9);
                for (DateTime t = t0.Add(paso); t < t0.AddHours(12); t = t.Add(paso))
                {
                    _reloj = t;
                    if (!SesionOperador.RegistrarActividad(t)) throw new Exception("Se cerró antes del tope con actividad a las " + (t - t0));
                }
                if (Disparar(monitor)) throw new Exception("El monitor bloqueó antes del tope de 12 h.");
                _reloj = t0.AddHours(12).AddSeconds(1);
                if (SesionOperador.RegistrarActividad(_reloj)) throw new Exception("RegistrarActividad renovó pasado el tope de 12 h.");
                if (SesionOperador.MotivoFinSesion != SesionOperador.MotivoFinTopeAbsoluto) throw new Exception("Motivo de tope inesperado: " + SesionOperador.MotivoFinSesion);
                if (!Disparar(monitor)) throw new Exception("El MonitorInactividad no disparó el bloqueo al alcanzar el tope de 12 h.");

                return "transitorio sin bloqueo; false del servidor -> monitor bloquea y Autorizacion cierra; tope 12 h -> monitor bloquea";
            }
            finally
            {
                SesionOperador.Cerrar();
                monitor.Dispose();
                SesionOperador.RenovadorSesionServidor = renovadorPrevio;
                SesionOperador.IntervaloRenovacionServidor = intervaloPrevio;
                SesionOperador.RestablecerRelojPorDefecto();
            }
        }
    }
}
'@, (New-Object System.Text.UTF8Encoding($false)))
            $coreDirFin = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core"
            $segFilesFin = Get-ChildItem -LiteralPath (Join-Path $coreDirFin "Seguridad") -Filter "*.cs" -File | ForEach-Object { $_.FullName }
            $finArgs = @("/nologo", "/target:library", "/langversion:7.3", "/out:$finDll", "/r:$wbDll", "/r:$pcDll", "/r:$xamlDll",
                "/r:System.dll", "/r:System.Core.dll", "/r:System.Data.dll", "/r:System.Configuration.dll", "/r:System.Xml.dll",
                (Join-Path $coreDirFin "VigenciaCalculador.cs"), (Join-Path $coreDirFin "Asistencia.cs"), $monitorPath, $finHarness) + $segFilesFin
            $finOut = & $cscExe @finArgs 2>&1
            if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $finDll)) {
                Assert-Check "Sesión (#39 R2): rechazo de la renovación o tope de 12 h bloquean la app con el MonitorInactividad de producción" $false "Error compilando: $($finOut -join '; ')"
            } else {
                $finAsm = [System.Reflection.Assembly]::Load([System.IO.File]::ReadAllBytes($finDll))
                $finDet = $null; $finOk = $false
                try { $finDet = [string]$finAsm.GetType("Gym_System.Tests.FinSesionAppTest").GetMethod("Ejecutar").Invoke($null, $null); $finOk = $true }
                catch { $e = $_.Exception; while ($null -ne $e.InnerException) { $e = $e.InnerException }; $finDet = $e.GetType().Name + ": " + $e.Message }
                Assert-Check "Sesión (#39 R2): rechazo de la renovación o tope de 12 h bloquean la app con el MonitorInactividad de producción (mismo flujo que la inactividad); un fallo transitorio no" $finOk $finDet
            }
        } finally {
            Remove-Item -LiteralPath $finTemp -Recurse -Force -ErrorAction SilentlyContinue
        }
    } else {
        Assert-Check "Sesión (#39 R2): rechazo de la renovación o tope de 12 h bloquean la app con el MonitorInactividad de producción" $false "Falta csc.exe o MonitorInactividad.cs"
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

                # Tabla de una versión previa de 004 (Origen NVARCHAR(10), sin CONTINGENCIA ni FechaRegistroUtc): la 004 actual la amplía.
                [void](Invoke-SqlScalar -Connection $cleanConn -Sql @"
DROP TABLE dbo.Asistencias;
CREATE TABLE dbo.Asistencias (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, IdMiembro BIGINT NULL, FechaHora DATETIME2(3) NOT NULL DEFAULT SYSDATETIME(), FechaUtc DATETIME2(3) NOT NULL DEFAULT SYSUTCDATETIME(),
    Origen NVARCHAR(10) NOT NULL, OperadorId BIGINT NULL, OperadorUsuario NVARCHAR(50) NULL, Motivo NVARCHAR(300) NULL, NombreSocioHistorico NVARCHAR(100) NOT NULL,
    CONSTRAINT CK_Asistencias_Origen CHECK (Origen IN (N'HUELLA', N'MANUAL')),
    CONSTRAINT CK_Asistencias_ManualConOperador CHECK (Origen <> N'MANUAL' OR (OperadorId IS NOT NULL AND Motivo IS NOT NULL)),
    CONSTRAINT FK_Asistencias_Miembro FOREIGN KEY (IdMiembro) REFERENCES dbo.Miembros(id) ON DELETE SET NULL);
INSERT INTO dbo.Asistencias (FechaHora, FechaUtc, Origen, NombreSocioHistorico) VALUES ('2026-11-01T04:00:00', '2026-11-01T10:00:00', N'HUELLA', N'Entrada previa');
"@)
                Invoke-SqlBatches -Connection $cleanConn -SqlScript $mig004Text
                $upgradeOk = ([int](Invoke-SqlScalar -Connection $cleanConn -Sql @"
SET NOCOUNT ON;
DECLARE @ok INT = 0;
IF COL_LENGTH(N'dbo.Asistencias', N'Origen') = 40 AND COL_LENGTH(N'dbo.Asistencias', N'FechaRegistroUtc') IS NOT NULL AND COL_LENGTH(N'dbo.Asistencias', N'RequiereRevision') IS NOT NULL AND (SELECT COUNT(*) FROM dbo.Asistencias) = 1
    AND EXISTS (SELECT 1 FROM dbo.Asistencias WHERE NombreSocioHistorico = N'Entrada previa' AND FechaRegistroUtc = '2026-11-01T10:00:00' AND FechaUtc = '2026-11-01T10:00:00' AND RequiereRevision = 0) SET @ok += 1;
DECLARE @op BIGINT = (SELECT TOP 1 id FROM dbo.Operadores);
IF @op IS NULL BEGIN INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) VALUES (N'admin.upg', N'Admin Upgrade', N'admin', N'H', N'S'); SET @op = SCOPE_IDENTITY(); END;
BEGIN TRY INSERT INTO dbo.Asistencias (Origen, OperadorId, OperadorUsuario, Motivo, NombreSocioHistorico) VALUES (N'CONTINGENCIA', @op, N'admin.upg', N'Hoja de contingencia 1', N'Socio Upg'); SET @ok += 1; END TRY BEGIN CATCH END CATCH;
BEGIN TRY INSERT INTO dbo.Asistencias (Origen, NombreSocioHistorico) VALUES (N'CONTINGENCIA', N'Sin operador'); END TRY BEGIN CATCH IF ERROR_NUMBER() = 547 SET @ok += 1; END CATCH;
SELECT @ok;
"@) -eq 3)
                Assert-Check "SQL: 004 sobre una versión previa de la tabla amplía Origen, deriva FechaRegistroUtc de la fecha existente (no la de migración) y añade CHECKs con CONTINGENCIA" $upgradeOk "La fila previa conserva FechaUtc=FechaRegistroUtc=2026-11-01 10:00; CONTINGENCIA con operador y motivo se acepta, sin operador se rechaza"

                # Doble ejecución sobre la tabla YA actualizada (sin borrarla), ahora con el rol existente.
                [void](Invoke-SqlScalar -Connection $cleanConn -Sql "CREATE ROLE [rl_GymAppRuntime];")
                Invoke-SqlBatches -Connection $cleanConn -SqlScript $mig004Text
                Invoke-SqlBatches -Connection $cleanConn -SqlScript $mig004Text
                $rerunOk = ([int](Invoke-SqlScalar -Connection $cleanConn -Sql "SELECT CASE WHEN (SELECT COUNT(*) FROM dbo.Asistencias) = 2 AND EXISTS (SELECT 1 FROM dbo.Asistencias WHERE NombreSocioHistorico = N'Entrada previa' AND FechaRegistroUtc = '2026-11-01T10:00:00') AND OBJECT_ID(N'dbo.usp_Asistencia_RegistrarContingencia', N'P') IS NOT NULL AND OBJECT_ID(N'dbo.TR_Asistencias_ContingenciaSoloPorProcedimiento', N'TR') IS NOT NULL AND EXISTS (SELECT 1 FROM sys.database_permissions WHERE major_id = OBJECT_ID(N'dbo.usp_Asistencia_RegistrarContingencia') AND grantee_principal_id = DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime') AND permission_name = N'EXECUTE' AND state = 'G') THEN 1 ELSE 0 END;") -eq 1)
                Assert-Check "SQL: 004 dos veces más sobre la tabla actualizada es idempotente (filas y fechas intactas, procedimiento, trigger y EXECUTE)" $rerunOk "Comprobado sin borrar la tabla"
                $permOk = ([int](Invoke-SqlScalar -Connection $cleanConn -Sql @"
SELECT CASE WHEN OBJECT_ID(N'dbo.Asistencias', N'U') IS NOT NULL AND (
    SELECT COUNT(*) FROM sys.database_permissions p
    WHERE p.major_id = OBJECT_ID(N'dbo.Asistencias') AND p.grantee_principal_id = DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime')
      AND ((p.permission_name IN (N'SELECT', N'INSERT') AND p.state = 'G') OR (p.permission_name IN (N'UPDATE', N'DELETE') AND p.state = 'D'))
) = 4 THEN 1 ELSE 0 END;
"@) -eq 1)
                Assert-Check "SQL: migración 004 (2 ejecuciones) sobre esquema completo concede SELECT/INSERT y DENY UPDATE/DELETE al rol existente" $permOk "Idempotente y con permisos append-only"

                # Reparación exacta (#39 R1): reproducir el DDL de la 004 anterior (ALTER TABLE ADD FechaRegistroUtc DEFAULT SYSUTCDATETIME())
                # con una fila antigua, una fila < 60 s (15 s antes del DDL) y una CONTINGENCIA correcta con espera larga de bloqueo (95 s tras auditoría).
                [void](Invoke-SqlScalar -Connection $cleanConn -Sql @"
SET NOCOUNT ON;
DELETE FROM dbo.Asistencias;
ALTER TABLE dbo.Asistencias DROP CONSTRAINT DF_Asistencias_FechaRegistroUtc;
ALTER TABLE dbo.Asistencias DROP COLUMN FechaRegistroUtc;
DECLARE @RecienteUtc DATETIME2(3) = DATEADD(SECOND, -15, SYSUTCDATETIME());
INSERT INTO dbo.Asistencias (FechaHora, FechaUtc, Origen, NombreSocioHistorico) VALUES
    ('2026-11-01T04:00:00', '2026-11-01T10:00:00', N'HUELLA', N'Entrada previa antigua'),
    (DATEADD(SECOND, -15, SYSDATETIME()), @RecienteUtc, N'HUELLA', N'Entrada previa <60s');
-- DDL exacto de la 004 anterior defectuosa: estampa la misma marca de migración en ambas filas (incluida la de <60 s).
ALTER TABLE dbo.Asistencias
    ADD FechaRegistroUtc DATETIME2(3) NOT NULL
        CONSTRAINT DF_Asistencias_FechaRegistroUtc DEFAULT (SYSUTCDATETIME());
DECLARE @op BIGINT = (SELECT TOP 1 id FROM dbo.Operadores);
-- Fila de contingencia posterior que esperó 95 s por un bloqueo (auditoría 10:00:00, FechaRegistroUtc 10:01:35): hora correcta, NO debe tocarse.
INSERT INTO dbo.Asistencias (FechaHora, FechaUtc, Origen, OperadorId, OperadorUsuario, Motivo, NombreSocioHistorico, FechaRegistroUtc)
VALUES ('2026-11-05T03:00:00', '2026-11-05T09:00:00', N'CONTINGENCIA', @op, N'admin.upg', N'Hoja espera larga bloqueo', N'Contingencia Espera Larga', '2026-11-05T10:01:35');
DECLARE @idEspera BIGINT = SCOPE_IDENTITY();
INSERT INTO dbo.AuditoriaOperaciones (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
VALUES ('2026-11-05T10:00:00', @op, N'admin.upg', N'admin', N'ACCESO', N'ASISTENCIA_CONTINGENCIA', N'Asistencia', @idEspera, N'Hoja espera larga bloqueo', N'SocioId=1; Decision=Admitir; Resultado=REGISTRADA; Revision=NO', N'EXITOSO', '2026-Q4');
-- También dos filas estampadas con una marca conocida de 004 (2026-12-01 12:00) para probar el procedimiento DBA explícito.
INSERT INTO dbo.Asistencias (FechaHora, FechaUtc, Origen, OperadorId, OperadorUsuario, Motivo, NombreSocioHistorico, FechaRegistroUtc)
VALUES ('2026-11-01T03:00:00', '2026-11-01T09:00:00', N'CONTINGENCIA', @op, N'admin.upg', N'Hoja de contingencia 7', N'Contingencia Auditada', '2026-12-01T12:00:00');
DECLARE @idAud BIGINT = SCOPE_IDENTITY();
INSERT INTO dbo.AuditoriaOperaciones (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre)
VALUES ('2026-11-02T08:00:05', @op, N'admin.upg', N'admin', N'ACCESO', N'ASISTENCIA_CONTINGENCIA', N'Asistencia', @idAud, N'Hoja de contingencia 7', N'SocioId=1; Decision=Admitir; Resultado=REGISTRADA; Revision=NO', N'EXITOSO', '2026-Q4');
INSERT INTO dbo.Asistencias (FechaHora, FechaUtc, Origen, OperadorId, OperadorUsuario, Motivo, NombreSocioHistorico, FechaRegistroUtc)
VALUES ('2026-11-01T04:00:00', '2026-11-01T10:00:00', N'CONTINGENCIA', @op, N'admin.upg', N'Hoja de contingencia 8', N'Contingencia Sin Auditoria', '2026-12-01T12:00:00');
-- Entrada MANUAL legítima registrada en los primeros instantes tras el DDL, con la MISMA marca (FechaUtc = FechaRegistroUtc = marca): nunca debe tocarse.
DECLARE @Marca DATETIME2(3) = (SELECT TOP 1 FechaRegistroUtc FROM dbo.Asistencias WHERE NombreSocioHistorico = N'Entrada previa antigua');
INSERT INTO dbo.Asistencias (FechaHora, FechaUtc, Origen, OperadorId, OperadorUsuario, Motivo, NombreSocioHistorico, FechaRegistroUtc)
VALUES (SYSDATETIME(), @Marca, N'MANUAL', @op, N'admin.upg', N'Entrada manual legítima', N'Manual Primeros Segundos', @Marca);
SELECT 1;
"@)
                $marca004 = [string](Invoke-SqlScalar -Connection $cleanConn -Sql "SELECT CONVERT(NVARCHAR(30), FechaRegistroUtc, 126) FROM dbo.Asistencias WHERE NombreSocioHistorico = N'Entrada previa antigua';")
                # a) Sin marca fijada por el DBA: la 006 (dos veces) NO repara ni adivina, y no graba estado que bloquee una reparación posterior.
                [void](Invoke-SqlScalar -Connection $cleanConn -Sql "INSERT INTO dbo.ConfiguracionGimnasio (Clave, Valor) VALUES (N'Migracion006_ReparacionFechaRegistroUtc', N'SIN_MARCA_004'); SELECT 1;")
                Invoke-SqlBatches -Connection $cleanConn -SqlScript $mig006Text
                Invoke-SqlBatches -Connection $cleanConn -SqlScript $mig006Text
                $sinMarcaOk = ([int](Invoke-SqlScalar -Connection $cleanConn -Sql @"
SELECT CASE WHEN
    (SELECT COUNT(*) FROM dbo.Asistencias WHERE NombreSocioHistorico IN (N'Entrada previa antigua', N'Entrada previa <60s', N'Manual Primeros Segundos') AND CONVERT(NVARCHAR(30), FechaRegistroUtc, 126) = N'$marca004') = 3
    AND NOT EXISTS (SELECT 1 FROM dbo.ConfiguracionGimnasio WHERE Clave = N'Migracion006_ReparacionFechaRegistroUtc')
    AND NOT EXISTS (SELECT 1 FROM dbo.ConfiguracionGimnasio WHERE Valor = N'SIN_MARCA_004')
THEN 1 ELSE 0 END;
"@) -eq 1)
                Assert-Check "SQL (#39 R2): sin marca de la 004 fijada por el DBA, la 006 no repara ni adivina (filas estampadas y manual legítima intactas) y no deja SIN_MARCA_004 ni otro estado que bloquee" $sinMarcaOk "Marca real $marca004 sin aplicar tras 2 ejecuciones"

                # b) Con la marca explícita: repara solo coincidencias exactas; c) reejecutar es idempotente.
                [void](Invoke-SqlScalar -Connection $cleanConn -Sql "INSERT INTO dbo.ConfiguracionGimnasio (Clave, Valor) VALUES (N'Migracion004_MarcaFechaRegistroUtc', N'$marca004'); SELECT 1;")
                Invoke-SqlBatches -Connection $cleanConn -SqlScript $mig006Text
                $estadoSql = @"
SELECT CASE WHEN
    EXISTS (SELECT 1 FROM dbo.Asistencias WHERE NombreSocioHistorico = N'Entrada previa antigua' AND FechaRegistroUtc = '2026-11-01T10:00:00')
    AND EXISTS (SELECT 1 FROM dbo.Asistencias WHERE NombreSocioHistorico = N'Entrada previa <60s' AND FechaRegistroUtc = FechaUtc AND CONVERT(NVARCHAR(30), FechaRegistroUtc, 126) <> N'$marca004')
    AND EXISTS (SELECT 1 FROM dbo.Asistencias WHERE NombreSocioHistorico = N'Manual Primeros Segundos' AND CONVERT(NVARCHAR(30), FechaRegistroUtc, 126) = N'$marca004' AND CONVERT(NVARCHAR(30), FechaUtc, 126) = N'$marca004')
    AND EXISTS (SELECT 1 FROM dbo.Asistencias WHERE NombreSocioHistorico = N'Contingencia Espera Larga' AND FechaRegistroUtc = '2026-11-05T10:01:35')
    AND (SELECT COUNT(*) FROM dbo.Asistencias) = 6
THEN 1 ELSE 0 END;
"@
                $conMarcaOk = ([int](Invoke-SqlScalar -Connection $cleanConn -Sql $estadoSql) -eq 1)
                Invoke-SqlBatches -Connection $cleanConn -SqlScript $mig006Text
                $idemOk = ([int](Invoke-SqlScalar -Connection $cleanConn -Sql $estadoSql) -eq 1)
                Assert-Check "SQL (#39 R2): con la marca explícita del DBA, la 006 repara solo coincidencias exactas (antigua y < 60 s), deja intactas la manual legítima de los primeros segundos y la contingencia con espera larga, y reejecutar es idempotente" ($conMarcaOk -and $idemOk) "con marca=$conMarcaOk; reejecución=$idemOk"

                [void](Invoke-SqlScalar -Connection $cleanConn -Sql "DECLARE @rep INT; EXEC dbo.usp_Asistencia_RepararFechaRegistroUtc @MarcaMigracion004Utc = '2026-12-01T12:00:00', @FilasReparadas = @rep OUTPUT; SELECT @rep;")
                Invoke-SqlBatches -Connection $cleanConn -SqlScript $mig006Text
                $repOk = ([int](Invoke-SqlScalar -Connection $cleanConn -Sql @"
SELECT CASE WHEN
    EXISTS (SELECT 1 FROM dbo.Asistencias WHERE NombreSocioHistorico = N'Contingencia Auditada' AND FechaRegistroUtc = '2026-11-02T08:00:05')
    AND EXISTS (SELECT 1 FROM dbo.Asistencias WHERE NombreSocioHistorico = N'Contingencia Sin Auditoria' AND FechaRegistroUtc = '2026-12-01T12:00:00')
    AND EXISTS (SELECT 1 FROM dbo.Asistencias WHERE NombreSocioHistorico = N'Manual Primeros Segundos' AND CONVERT(NVARCHAR(30), FechaRegistroUtc, 126) = N'$marca004')
    AND EXISTS (SELECT 1 FROM dbo.Asistencias WHERE NombreSocioHistorico = N'Contingencia Espera Larga' AND FechaRegistroUtc = '2026-11-05T10:01:35')
THEN 1 ELSE 0 END;
"@) -eq 1)
                Assert-Check "SQL (#39 R1): el procedimiento DBA con marca explícita recupera la contingencia auditada, deja la que no tiene auditoría y no toca filas correctas al reejecutar la 006" $repOk "Auditada recuperada; sin auditoría y espera larga intactas"

                # 008 (#47): autorización dentro de la transacción y login sin enumeración (dos veces, idempotente); las pruebas
                # R2 siguientes deben seguir pasando con sus procedimientos.
                Invoke-SqlBatches -Connection $cleanConn -SqlScript $mig008Text
                Invoke-SqlBatches -Connection $cleanConn -SqlScript $mig008Text

                # R2 #2: usp_SesionOperador_Abrir compara e inserta el token en la MISMA transacción con la fila del operador bloqueada.
                # Con READ_COMMITTED_SNAPSHOT (lectura sin bloqueo), un restablecimiento en curso y confirmado mientras se abre la sesión
                # con la clave anterior no debe dejar una sesión válida: Abrir espera al reset y falla con 50080.
                $cleanConn.Close()
                Invoke-SqlNonQuery -ConnectionString $masterBuilder.ConnectionString -Sql "ALTER DATABASE [$cleanDbName] SET READ_COMMITTED_SNAPSHOT ON WITH ROLLBACK IMMEDIATE;"
                $cleanConn.Open()
                $tokConcAdmin = [byte[]](Invoke-SqlScalar -Connection $cleanConn -Sql @"
SET NOCOUNT ON;
INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) VALUES
    (N'conc.admin', N'Conc Admin', N'admin', N'H_CONC_ADMIN', N'S1'),
    (N'conc.obj', N'Conc Objetivo', N'recepcion', N'H_CONC_VIEJO', N'S2'),
    (N'conc.obj2', N'Conc Admin Reset', N'admin', N'H_OBJ2_VIEJO', N'S3');
DECLARE @t VARBINARY(32), @o BIGINT, @r NVARCHAR(20);
EXEC dbo.usp_SesionOperador_Abrir @Usuario = N'conc.admin', @ClaveHash = N'H_CONC_ADMIN', @TokenSesion = @t OUTPUT, @OperadorId = @o OUTPUT, @Rol = @r OUTPUT;
SELECT @t;
"@)
                $objId = [long](Invoke-SqlScalar -Connection $cleanConn -Sql "SELECT id FROM dbo.Operadores WHERE usuario = N'conc.obj';")
                $connB = New-Object System.Data.SqlClient.SqlConnection($cleanDbBuilder.ConnectionString)
                $connA = New-Object System.Data.SqlClient.SqlConnection($cleanDbBuilder.ConnectionString)
                $concDetalle = ""; $concOk = $false
                try {
                    $connB.Open(); $connA.Open()
                    $rcsi = [int](Invoke-SqlScalar -Connection $cleanConn -Sql "SELECT CAST(is_read_committed_snapshot_on AS INT) FROM sys.databases WHERE name = DB_NAME();")
                    $txB = $connB.BeginTransaction()
                    $cmdB = $connB.CreateCommand(); $cmdB.Transaction = $txB; $cmdB.CommandType = [System.Data.CommandType]::StoredProcedure
                    $cmdB.CommandText = "dbo.usp_Operador_RestablecerClave"
                    [void]$cmdB.Parameters.Add("@TokenSesion", [System.Data.SqlDbType]::VarBinary, 32); $cmdB.Parameters["@TokenSesion"].Value = $tokConcAdmin
                    [void]$cmdB.Parameters.AddWithValue("@OperadorId", $objId)
                    [void]$cmdB.Parameters.AddWithValue("@ClaveHash", "H_CONC_NUEVO")
                    [void]$cmdB.Parameters.AddWithValue("@ClaveSal", "S2N")
                    [void]$cmdB.Parameters.AddWithValue("@ClaveIteraciones", 600000)
                    [void]$cmdB.Parameters.AddWithValue("@ClaveAlgoritmo", "PBKDF2-SHA256")
                    [void]$cmdB.Parameters.AddWithValue("@RequiereCambioClave", $false)
                    $pActB = $cmdB.Parameters.Add("@Actualizado", [System.Data.SqlDbType]::Bit); $pActB.Direction = [System.Data.ParameterDirection]::Output
                    [void]$cmdB.ExecuteNonQuery()

                    $cmdA = $connA.CreateCommand(); $cmdA.CommandType = [System.Data.CommandType]::StoredProcedure; $cmdA.CommandTimeout = 60
                    $cmdA.CommandText = "dbo.usp_SesionOperador_Abrir"
                    [void]$cmdA.Parameters.AddWithValue("@Usuario", "conc.obj")
                    [void]$cmdA.Parameters.AddWithValue("@ClaveHash", "H_CONC_VIEJO")
                    $pTokA = $cmdA.Parameters.Add("@TokenSesion", [System.Data.SqlDbType]::VarBinary, 32); $pTokA.Direction = [System.Data.ParameterDirection]::Output
                    $pOidA = $cmdA.Parameters.Add("@OperadorId", [System.Data.SqlDbType]::BigInt); $pOidA.Direction = [System.Data.ParameterDirection]::Output
                    $pRolA = $cmdA.Parameters.Add("@Rol", [System.Data.SqlDbType]::NVarChar, 20); $pRolA.Direction = [System.Data.ParameterDirection]::Output
                    $taskA = $cmdA.ExecuteNonQueryAsync()
                    $esperoAlReset = -not $taskA.Wait(1500)
                    $txB.Commit()
                    $errA = $null
                    try { [void]$taskA.Wait(60000) } catch { $e = $_.Exception; while ($null -ne $e.InnerException) { $e = $e.InnerException }; $errA = $e }
                    $abiertas = [int](Invoke-SqlScalar -Connection $cleanConn -Sql "SELECT COUNT(*) FROM dbo.SesionesOperador WHERE OperadorId = $objId AND CerradaUtc IS NULL;")
                    $concOk = ($rcsi -eq 1) -and ($errA -is [System.Data.SqlClient.SqlException]) -and ($errA.Number -eq 50080) -and ($abiertas -eq 0)
                    $concDetalle = "RCSI=$rcsi; Abrir esperó al reset=$esperoAlReset; error=$(if ($errA) { $errA.GetType().Name + ' ' + $errA.Number } else { 'ninguno (sesión emitida con la clave anterior)' }); sesiones abiertas del operador=$abiertas"
                } finally {
                    $connA.Close(); $connA.Dispose(); $connB.Close(); $connB.Dispose()
                }
                Assert-Check "SQL (#39 R2): un restablecimiento confirmado mientras se abre sesión con la clave anterior (RCSI) no deja sesión válida: Abrir compara e inserta bajo UPDLOCK/HOLDLOCK y falla con 50080" $concOk $concDetalle

                # R2 #3: tras un restablecimiento con cambio obligatorio, la sesión del admin afectado no puede ejecutar operaciones
                # privilegiadas en el servidor (50078) hasta cambiar su clave; sí puede renovar, leer su cuenta y cambiar la clave propia.
                $reqRes = [int](Invoke-SqlScalar -Connection $cleanConn -Sql @"
SET NOCOUNT ON;
DECLARE @ok INT = 0, @act BIT, @newId BIGINT, @vig BIT, @exp DATETIME2(3);
DECLARE @tAdm VARBINARY(32), @tObj VARBINARY(32), @o BIGINT, @r NVARCHAR(20), @req BIT;
DECLARE @obj2 BIGINT = (SELECT id FROM dbo.Operadores WHERE usuario = N'conc.obj2');
DECLARE @aid BIGINT, @ya BIT, @fhe DATETIME2(3), @fhr DATETIME2(3);
DECLARE @ahora DATETIME2(3) = SYSUTCDATETIME();
DECLARE @fUtc DATETIME2(3) = DATEADD(MINUTE, -60, @ahora), @iUtc DATETIME2(3) = DATEADD(MINUTE, -120, @ahora), @finUtc DATETIME2(3) = DATEADD(MINUTE, -30, @ahora);
EXEC dbo.usp_SesionOperador_Abrir @Usuario = N'conc.admin', @ClaveHash = N'H_CONC_ADMIN', @TokenSesion = @tAdm OUTPUT, @OperadorId = @o OUTPUT, @Rol = @r OUTPUT;
EXEC dbo.usp_Operador_RestablecerClave @TokenSesion = @tAdm, @OperadorId = @obj2, @ClaveHash = N'H_OBJ2_TEMP', @ClaveSal = N'S3T', @ClaveIteraciones = 600000, @ClaveAlgoritmo = N'PBKDF2-SHA256', @RequiereCambioClave = 1, @Actualizado = @act OUTPUT;
EXEC dbo.usp_SesionOperador_Abrir @Usuario = N'conc.obj2', @ClaveHash = N'H_OBJ2_TEMP', @TokenSesion = @tObj OUTPUT, @OperadorId = @o OUTPUT, @Rol = @r OUTPUT, @RequiereCambioClave = @req OUTPUT;
IF @tObj IS NOT NULL AND @req = 1 SET @ok += 1;
BEGIN TRY EXEC dbo.usp_Operador_Crear @TokenSesion = @tObj, @Usuario = N'req.nuevo', @NombreCompleto = N'Req Nuevo', @Rol = N'admin', @ClaveHash = N'H', @ClaveSal = N'S', @ClaveIteraciones = 600000, @ClaveAlgoritmo = N'PBKDF2-SHA256', @RequiereCambioClave = 0, @NuevoOperadorId = @newId OUTPUT; END TRY BEGIN CATCH IF ERROR_NUMBER() = 50078 SET @ok += 1; END CATCH;
BEGIN TRY EXEC dbo.usp_Operador_ActualizarPerfil @TokenSesion = @tObj, @OperadorId = $objId, @NombreCompleto = N'Escalado', @Rol = N'admin', @Activo = 1, @Actualizado = @act OUTPUT; END TRY BEGIN CATCH IF ERROR_NUMBER() = 50078 SET @ok += 1; END CATCH;
BEGIN TRY EXEC dbo.usp_Operador_RestablecerClave @TokenSesion = @tObj, @OperadorId = $objId, @ClaveHash = N'H', @ClaveSal = N'S', @ClaveIteraciones = 600000, @ClaveAlgoritmo = N'PBKDF2-SHA256', @RequiereCambioClave = 0, @Actualizado = @act OUTPUT; END TRY BEGIN CATCH IF ERROR_NUMBER() = 50078 SET @ok += 1; END CATCH;
BEGIN TRY EXEC dbo.usp_Operador_Listar @TokenSesion = @tObj; END TRY BEGIN CATCH IF ERROR_NUMBER() = 50078 SET @ok += 1; END CATCH;
BEGIN TRY EXEC dbo.usp_Operador_ObtenerPorId @TokenSesion = @tObj, @OperadorId = $objId; END TRY BEGIN CATCH IF ERROR_NUMBER() = 50078 SET @ok += 1; END CATCH;
BEGIN TRY
    EXEC dbo.usp_Asistencia_RegistrarContingencia @TokenSesion = @tObj, @IdMiembro = 1, @FechaUtc = @fUtc, @InicioUtc = @iUtc, @FinUtc = @finUtc,
        @ZonaHorariaPuesto = N'UTC', @VentanaSegundos = 300, @Motivo = N'Hoja de prueba R2', @NombreSocio = N'Socio', @Decision = N'Admitir', @RequiereRevision = 0,
        @AsistenciaId = @aid OUTPUT, @YaRegistrada = @ya OUTPUT, @FechaHoraExistente = @fhe OUTPUT, @FechaHoraRegistrada = @fhr OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50078 SET @ok += 1; END CATCH;
CREATE TABLE #propia (id BIGINT, usuario NVARCHAR(50), nombreCompleto NVARCHAR(120), rol NVARCHAR(20), activo BIT, req BIT, fc DATETIME2(0), fa DATETIME2(0) NULL, ua DATETIME2(0) NULL);
INSERT INTO #propia EXEC dbo.usp_Operador_ObtenerPorId @TokenSesion = @tObj, @OperadorId = @obj2;
IF EXISTS (SELECT 1 FROM #propia WHERE id = @obj2 AND req = 1) SET @ok += 1;
EXEC dbo.usp_SesionOperador_Renovar @TokenSesion = @tObj, @Vigente = @vig OUTPUT, @ExpiraUtc = @exp OUTPUT;
IF @vig = 1 AND DATEDIFF(SECOND, SYSUTCDATETIME(), @exp) BETWEEN 700 AND 721 SET @ok += 1;
EXEC dbo.usp_Operador_CambiarClavePropia @TokenSesion = @tObj, @ClaveHashActual = N'H_OBJ2_TEMP', @ClaveHashNueva = N'H_OBJ2_DEFINITIVA', @ClaveSalNueva = N'S3D', @ClaveIteracionesNueva = 600000, @ClaveAlgoritmoNueva = N'PBKDF2-SHA256', @Actualizado = @act OUTPUT;
BEGIN TRY
    EXEC dbo.usp_Operador_Crear @TokenSesion = @tObj, @Usuario = N'req.nuevo', @NombreCompleto = N'Req Nuevo', @Rol = N'recepcion', @ClaveHash = N'H', @ClaveSal = N'S', @ClaveIteraciones = 600000, @ClaveAlgoritmo = N'PBKDF2-SHA256', @RequiereCambioClave = 1, @NuevoOperadorId = @newId OUTPUT;
    IF @act = 1 AND @newId IS NOT NULL SET @ok += 1;
END TRY BEGIN CATCH END CATCH;
SELECT @ok;
"@)
                Assert-Check "SQL (#39 R2): tras restablecer a un admin con cambio obligatorio, su sesión es rechazada (50078) en Crear, ActualizarPerfil, RestablecerClave, Listar, ObtenerPorId ajeno y contingencia; puede leer su cuenta, renovar (12 min) y cambiar su clave, y después opera" ($reqRes -eq 10) "$reqRes/10 condiciones"

                # #47: la contingencia, el cambio propio de clave y la gestión de operadores validan la sesión DENTRO de su
                # transacción, con la fila del operador y la de la sesión bloqueadas (008). Con RCSI, un restablecimiento hecho en
                # otro puesto y confirmado mientras la operación espera la rechaza; nunca se confirma con la sesión ya revocada.
                [void](Invoke-SqlScalar -Connection $cleanConn -Sql @"
SET NOCOUNT ON;
IF NOT EXISTS (SELECT 1 FROM dbo.ConfiguracionGimnasio WHERE Clave = N'ZonaHorariaGimnasio') EXEC dbo.usp_Configuracion_FijarZonaHoraria @Zona = N'UTC';
INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro) VALUES (N'Socio Carrera 47', N'Activo', GETDATE());
INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) VALUES
    (N'c47.admin', N'Admin 47', N'admin', N'H_C47_ADMIN', N'S47A'),
    (N'c47.obj', N'Admin Objetivo 47', N'admin', N'H_C47_OBJ', N'S47O'),
    (N'c47.rec', N'Recepcion 47', N'recepcion', N'H_C47_REC', N'S47R');
SELECT 1;
"@)
                $abrir47 = {
                    param([string]$u, [string]$h)
                    ,([byte[]](Invoke-SqlScalar -Connection $cleanConn -Sql "SET NOCOUNT ON; DECLARE @t VARBINARY(32), @o BIGINT, @r NVARCHAR(20); EXEC dbo.usp_SesionOperador_Abrir @Usuario = N'$u', @ClaveHash = N'$h', @TokenSesion = @t OUTPUT, @OperadorId = @o OUTPUT, @Rol = @r OUTPUT; SELECT @t;"))
                }
                $carrera47 = {
                    # B restablece la clave de $objetivo en una transacción abierta; A ejecuta $sqlA con el token de $objetivo,
                    # debe esperar al COMMIT de B y fallar con $errorEsperado.
                    param([byte[]]$tokAdmin, [string]$objetivo, [byte[]]$tokObjetivo, [string]$sqlA, [int]$errorEsperado)
                    $idObj = [long](Invoke-SqlScalar -Connection $cleanConn -Sql "SELECT id FROM dbo.Operadores WHERE usuario = N'$objetivo';")
                    $cB = New-Object System.Data.SqlClient.SqlConnection($cleanDbBuilder.ConnectionString)
                    $cA = New-Object System.Data.SqlClient.SqlConnection($cleanDbBuilder.ConnectionString)
                    try {
                        $cB.Open(); $cA.Open()
                        $tB = $cB.BeginTransaction()
                        $kB = $cB.CreateCommand(); $kB.Transaction = $tB
                        $kB.CommandText = "DECLARE @act BIT; EXEC dbo.usp_Operador_RestablecerClave @TokenSesion = @tok, @OperadorId = $idObj, @ClaveHash = N'H_RESET_47', @ClaveSal = N'SR47', @ClaveIteraciones = 600000, @ClaveAlgoritmo = N'PBKDF2-SHA256', @RequiereCambioClave = 1, @Actualizado = @act OUTPUT;"
                        [void]$kB.Parameters.Add("@tok", [System.Data.SqlDbType]::VarBinary, 32); $kB.Parameters["@tok"].Value = $tokAdmin
                        [void]$kB.ExecuteNonQuery()
                        $kA = $cA.CreateCommand(); $kA.CommandTimeout = 60; $kA.CommandText = $sqlA
                        [void]$kA.Parameters.Add("@tok", [System.Data.SqlDbType]::VarBinary, 32); $kA.Parameters["@tok"].Value = $tokObjetivo
                        $task = $kA.ExecuteNonQueryAsync()
                        $espero = -not $task.Wait(1500)
                        $tB.Commit()
                        $err = $null
                        try { [void]$task.Wait(60000) } catch { $e = $_.Exception; while ($null -ne $e.InnerException) { $e = $e.InnerException }; $err = $e }
                        $num = if ($err -is [System.Data.SqlClient.SqlException]) { $err.Number } else { 0 }
                        return [pscustomobject]@{ Ok = ($espero -and $num -eq $errorEsperado); Detalle = "esperó al restablecimiento=$espero; error=$(if ($err) { $err.GetType().Name + ' ' + $num } else { 'ninguno (la operación se confirmó con la sesión revocada)' })" }
                    } finally {
                        $cA.Close(); $cA.Dispose(); $cB.Close(); $cB.Dispose()
                    }
                }
                $tok47Admin = & $abrir47 'c47.admin' 'H_C47_ADMIN'
                $tok47Obj = & $abrir47 'c47.obj' 'H_C47_OBJ'
                $tok47Rec = & $abrir47 'c47.rec' 'H_C47_REC'
                $idSocio47 = [long](Invoke-SqlScalar -Connection $cleanConn -Sql "SELECT MAX(id) FROM dbo.Miembros WHERE nombre = N'Socio Carrera 47';")
                $zona47 = [string](Invoke-SqlScalar -Connection $cleanConn -Sql "SELECT Valor FROM dbo.ConfiguracionGimnasio WHERE Clave = N'ZonaHorariaGimnasio';")
                $sqlCont47 = @"
DECLARE @aid BIGINT, @ya BIT, @fhe DATETIME2(3), @fhr DATETIME2(3), @ahora DATETIME2(3) = SYSUTCDATETIME();
DECLARE @fU DATETIME2(3) = DATEADD(MINUTE, -60, @ahora), @iU DATETIME2(3) = DATEADD(MINUTE, -120, @ahora), @fin DATETIME2(3) = DATEADD(MINUTE, -30, @ahora);
EXEC dbo.usp_Asistencia_RegistrarContingencia @TokenSesion = @tok, @IdMiembro = $idSocio47, @FechaUtc = @fU, @InicioUtc = @iU, @FinUtc = @fin,
    @ZonaHorariaPuesto = N'$($zona47.Replace("'", "''"))', @VentanaSegundos = 300, @Motivo = N'Hoja carrera 47', @NombreSocio = N'Socio Carrera 47', @Decision = N'Admitir', @RequiereRevision = 0,
    @AsistenciaId = @aid OUTPUT, @YaRegistrada = @ya OUTPUT, @FechaHoraExistente = @fhe OUTPUT, @FechaHoraRegistrada = @fhr OUTPUT;
"@
                $r47Cont = & $carrera47 $tok47Admin 'c47.obj' $tok47Obj $sqlCont47 50097
                $sinFila47 = ([int](Invoke-SqlScalar -Connection $cleanConn -Sql "SELECT COUNT(*) FROM dbo.Asistencias WHERE Motivo = N'Hoja carrera 47';") -eq 0) -and
                    ([int](Invoke-SqlScalar -Connection $cleanConn -Sql "SELECT COUNT(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ASISTENCIA_CONTINGENCIA' AND motivo = N'Hoja carrera 47';") -eq 0)
                Assert-Check "SQL (#47): con RCSI, la contingencia de un admin cuya clave se restablece en otro puesto espera al COMMIT del restablecimiento y se rechaza (50097) sin fila ni auditoría" ($r47Cont.Ok -and $sinFila47) "$($r47Cont.Detalle); sin fila ni auditoría=$sinFila47"

                $sqlCambio47 = "DECLARE @act BIT; EXEC dbo.usp_Operador_CambiarClavePropia @TokenSesion = @tok, @ClaveHashActual = N'H_C47_REC', @ClaveHashNueva = N'H_C47_PROPIA', @ClaveSalNueva = N'SP47', @ClaveIteracionesNueva = 600000, @ClaveAlgoritmoNueva = N'PBKDF2-SHA256', @Actualizado = @act OUTPUT;"
                $r47Cambio = & $carrera47 $tok47Admin 'c47.rec' $tok47Rec $sqlCambio47 50084
                $prevalece47 = ([int](Invoke-SqlScalar -Connection $cleanConn -Sql "SELECT COUNT(*) FROM dbo.Operadores WHERE usuario = N'c47.rec' AND claveHash = N'H_RESET_47' AND requiereCambioClave = 1;") -eq 1)
                Assert-Check "SQL (#47): con RCSI, el cambio propio con la clave anterior mientras un admin la restablece espera y se rechaza (50084); prevalece el restablecimiento" ($r47Cambio.Ok -and $prevalece47) "$($r47Cambio.Detalle); prevalece el restablecimiento=$prevalece47"

                # #47 Bloqueante 1: los parámetros de derivación no deben distinguir cuentas existentes (p. ej. 600000)
                # de inexistentes/inactivas (distribución determinista por usuario igual a la de las cuentas activas).
                $iterFalsas = [int](Invoke-SqlScalar -Connection $cleanConn -Sql @"
SET NOCOUNT ON;
-- Caso A: mezcla de cuentas activas (3 con 600000: c47.admin/obj/rec, y 3 con 900000: c47.iter1..3; c47.iter4 inactiva).
UPDATE dbo.Operadores SET activo = 0 WHERE activo = 1 AND usuario NOT LIKE N'c47.%';
INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal, claveIteraciones, activo) VALUES
    (N'c47.iter1', N'Iteraciones Uno', N'recepcion', N'H_IT1', N'SI1', 900000, 1),
    (N'c47.iter2', N'Iteraciones Dos', N'recepcion', N'H_IT2', N'SI2', 900000, 1),
    (N'c47.iter3', N'Iteraciones Tres', N'recepcion', N'H_IT3', N'SI3', 900000, 1),
    (N'c47.iter4', N'Iteraciones Cuatro', N'recepcion', N'H_IT4', N'SI4', 900000, 0);
DECLARE @ok INT = 0;
DECLARE @n INT = 1, @cnt600 INT = 0, @cnt900 INT = 0, @cntOtros INT = 0;
DECLARE @s NVARCHAR(128), @i INT, @a NVARCHAR(40), @e BIT;
DECLARE @sRep1 NVARCHAR(128), @iRep1 INT, @sRep2 NVARCHAR(128), @iRep2 INT;
WHILE @n <= 64
BEGIN
    DECLARE @u NVARCHAR(50) = N'no.existe.47.' + CAST(@n AS NVARCHAR(10));
    EXEC dbo.usp_Operador_ObtenerParametrosClave @Usuario = @u, @ClaveSal = @s OUTPUT, @ClaveIteraciones = @i OUTPUT, @ClaveAlgoritmo = @a OUTPUT, @Encontrado = @e OUTPUT;
    IF @e <> 1 OR @a <> N'PBKDF2-SHA256' OR LEN(@s) <> 44 SET @cntOtros += 1;
    ELSE IF @i = 600000 SET @cnt600 += 1;
    ELSE IF @i = 900000 SET @cnt900 += 1;
    ELSE SET @cntOtros += 1;
    SET @n += 1;
END;
-- Con 3 cuentas a 600k y 3 a 900k, las inexistentes deben devolver AMBOS valores (falla si siempre devuelve la moda 900k) y ningún otro.
IF @cnt600 > 0 AND @cnt900 > 0 AND @cntOtros = 0 SET @ok += 1;
-- Determinista por usuario (insensible a mayúsculas/espacios).
EXEC dbo.usp_Operador_ObtenerParametrosClave @Usuario = N'no.existe.47.1', @ClaveSal = @sRep1 OUTPUT, @ClaveIteraciones = @iRep1 OUTPUT, @ClaveAlgoritmo = @a OUTPUT, @Encontrado = @e OUTPUT;
EXEC dbo.usp_Operador_ObtenerParametrosClave @Usuario = N'  NO.EXISTE.47.1 ', @ClaveSal = @sRep2 OUTPUT, @ClaveIteraciones = @iRep2 OUTPUT, @ClaveAlgoritmo = @a OUTPUT, @Encontrado = @e OUTPUT;
IF @sRep1 = @sRep2 AND @iRep1 = @iRep2 AND @e = 1 SET @ok += 1;
-- Cuenta inactiva: sal falsa distinta de su sal real, e iteraciones dentro de la distribución activa.
EXEC dbo.usp_Operador_ObtenerParametrosClave @Usuario = N'c47.iter4', @ClaveSal = @s OUTPUT, @ClaveIteraciones = @i OUTPUT, @ClaveAlgoritmo = @a OUTPUT, @Encontrado = @e OUTPUT;
IF @e = 1 AND @s <> N'SI4' AND LEN(@s) = 44 AND @i IN (600000, 900000) SET @ok += 1;
-- Caso B: si TODAS las cuentas activas tienen 900000, inexistentes e inactivas devuelven 900000.
UPDATE dbo.Operadores SET activo = 0 WHERE usuario IN (N'c47.admin', N'c47.obj', N'c47.rec');
DECLARE @iSolo900a INT, @iSolo900b INT;
EXEC dbo.usp_Operador_ObtenerParametrosClave @Usuario = N'no.existe.47.solo900', @ClaveSal = @s OUTPUT, @ClaveIteraciones = @iSolo900a OUTPUT, @ClaveAlgoritmo = @a OUTPUT, @Encontrado = @e OUTPUT;
EXEC dbo.usp_Operador_ObtenerParametrosClave @Usuario = N'c47.iter4', @ClaveSal = @s OUTPUT, @ClaveIteraciones = @iSolo900b OUTPUT, @ClaveAlgoritmo = @a OUTPUT, @Encontrado = @e OUTPUT;
IF @iSolo900a = 900000 AND @iSolo900b = 900000 AND @e = 1 SET @ok += 1;
SELECT @ok;
"@)
                Assert-Check "SQL (#47 Bloqueante 1): con cuentas activas mixtas (600000 y 900000), las inexistentes/inactivas producen determinísticamente la misma distribución (ambos valores, no solo la moda) y 900000 cuando todas las activas son 900000" ($iterFalsas -eq 4) "$iterFalsas/4 condiciones"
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
                $rbSqlError = $null
                try {
                    Invoke-SqlBatches -Connection $rbConn -SqlScript $mig004Text
                } catch {
                    $e = $_.Exception
                    while ($null -ne $e -and -not ($e -is [System.Data.SqlClient.SqlException])) { $e = $e.InnerException }
                    $rbSqlError = $e
                }
                # El fallo esperado es el 547 (conflicto de FOREIGN KEY) al recrear FK_Asistencias_Miembro por la fila huérfana.
                $rbFkFailure = ($null -ne $rbSqlError) -and
                    (@($rbSqlError.Errors | Where-Object { $_.Number -eq 547 -and $_.Message -match 'FK_Asistencias_Miembro' }).Count -ge 1)
                $rbClean = ([int](Invoke-SqlScalar -Connection $rbConn -Sql "SELECT CASE WHEN EXISTS (SELECT 1 FROM sys.foreign_keys WHERE name = N'FK_Asistencias_Miembro' AND delete_referential_action = 0) AND NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_Asistencias_IdMiembro_FechaUtc') AND COL_LENGTH(N'dbo.Asistencias', N'FechaRegistroUtc') IS NULL AND @@TRANCOUNT = 0 THEN 1 ELSE 0 END;") -eq 1)
                $rbDetalle = if ($null -eq $rbSqlError) { "sin SqlException" } else { "SqlException $($rbSqlError.Number): $($rbSqlError.Message)" }
                Assert-Check "SQL: migración 004 falla por la FK huérfana (547 en FK_Asistencias_Miembro) y se revierte completa" ($rbFkFailure -and $rbClean) "Fallo: $rbDetalle; FK original, sin índice ni FechaRegistroUtc añadidos"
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
                Invoke-SqlBatches -Connection $adminConn -SqlScript $mig005Text
                Invoke-SqlBatches -Connection $adminConn -SqlScript $mig006Text
                Invoke-SqlBatches -Connection $adminConn -SqlScript $mig006Text
                # 007: titularidad y anulación de referencias; las pruebas de sesión de #47 cubren también emisión y anulación.
                Invoke-SqlBatches -Connection $adminConn -SqlScript $mig007Text
                # 009 (#59): índice filtrado de rechazos por huella; idempotente. Las pruebas SQL de #59 corren con él aplicado.
                Invoke-SqlBatches -Connection $adminConn -SqlScript $mig009Text
                Invoke-SqlBatches -Connection $adminConn -SqlScript $mig009Text
                $mig009Ok = ([int](Invoke-SqlScalar -Connection $adminConn -Sql "SELECT COUNT(*) FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.AuditoriaOperaciones') AND name = N'IX_AuditoriaOperaciones_RechazoHuella' AND has_filter = 1;") -eq 1)
                Assert-Check "SQL (#59): la 009 aplicada dos veces deja un único índice filtrado IX_AuditoriaOperaciones_RechazoHuella" $mig009Ok "sys.indexes: una fila con has_filter = 1"
                # Preservación de datos (la 009 ya no cuenta filas globalmente): se quita el índice filtrado (como administrador), se insertan
                # filas marcadas SIN índice, se aplica la 009 y se comprueba que las filas siguen intactas y que el índice vuelve a existir.
                [void](Invoke-SqlScalar -Connection $adminConn -Sql "IF EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.AuditoriaOperaciones') AND name = N'IX_AuditoriaOperaciones_RechazoHuella') DROP INDEX IX_AuditoriaOperaciones_RechazoHuella ON dbo.AuditoriaOperaciones; SELECT 1;")
                $mig009SinIndice = ([int](Invoke-SqlScalar -Connection $adminConn -Sql "SELECT COUNT(*) FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.AuditoriaOperaciones') AND name = N'IX_AuditoriaOperaciones_RechazoHuella';") -eq 0)
                Assert-Check "SQL (#59): antes de reaplicar la 009 el índice filtrado no existe (la prueba parte de una base sin índice)" $mig009SinIndice "sys.indexes sin IX_AuditoriaOperaciones_RechazoHuella"
                [void](Invoke-SqlScalar -Connection $adminConn -Sql "INSERT INTO dbo.AuditoriaOperaciones (fechaUtc, operadorUsuario, operadorRol, categoria, operacion, entidad, entidadId, motivo, detalle, resultado, trimestre) VALUES (SYSUTCDATETIME(), N'sistema', N'sistema', N'ACCESO', N'ACCESO_RECHAZO_HUELLA', N'Socio', -59, N'Marcador009', N'SocioId=-59; Decision=Marcador009', N'DENEGADO', N'2026-Q1'), (SYSUTCDATETIME(), N'sistema', N'sistema', N'ACCESO', N'ACCESO_RECHAZO_HUELLA', N'Socio', -58, N'Marcador009b', N'SocioId=-58; Decision=Marcador009b', N'DENEGADO', N'2026-Q1'); SELECT 1;")
                Invoke-SqlBatches -Connection $adminConn -SqlScript $mig009Text
                $mig009Datos = ([int](Invoke-SqlScalar -Connection $adminConn -Sql "SELECT COUNT(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ACCESO_RECHAZO_HUELLA' AND ((entidadId = -59 AND motivo = N'Marcador009' AND detalle = N'SocioId=-59; Decision=Marcador009') OR (entidadId = -58 AND motivo = N'Marcador009b' AND detalle = N'SocioId=-58; Decision=Marcador009b'));") -eq 2)
                $mig009IndiceVuelve = ([int](Invoke-SqlScalar -Connection $adminConn -Sql "SELECT COUNT(*) FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.AuditoriaOperaciones') AND name = N'IX_AuditoriaOperaciones_RechazoHuella' AND has_filter = 1;") -eq 1)
                Assert-Check "SQL (#59): aplicar la 009 sobre una tabla con filas y sin índice conserva las filas marcadas y crea el índice filtrado" ($mig009Datos -and $mig009IndiceVuelve) "dos filas marcadas intactas (entidadId -59 y -58) e índice con has_filter = 1"
                # Reejecutar la 004 después de la 006 no debe devolver el procedimiento a la versión vulnerable.
                Invoke-SqlBatches -Connection $adminConn -SqlScript $mig004Text
                # 008 (#47) dos veces; reejecutar la 006 después tampoco degrada sus procedimientos.
                Invoke-SqlBatches -Connection $adminConn -SqlScript $mig008Text
                Invoke-SqlBatches -Connection $adminConn -SqlScript $mig008Text
                Invoke-SqlBatches -Connection $adminConn -SqlScript $mig006Text
                # 010 (#69): emisión y anulación de referencias con el token de la sesión; sin ella Core no cobra ni anula.
                Invoke-SqlBatches -Connection $adminConn -SqlScript $mig010Text
                $mig006Ok = ([int](Invoke-SqlScalar -Connection $adminConn -Sql @"
SELECT CASE WHEN OBJECT_ID(N'dbo.SesionesOperador', N'U') IS NOT NULL AND OBJECT_ID(N'dbo.ConfiguracionGimnasio', N'U') IS NOT NULL
    AND EXISTS (SELECT 1 FROM sys.parameters WHERE object_id = OBJECT_ID(N'dbo.usp_Asistencia_RegistrarContingencia') AND name = N'@TokenSesion')
    AND NOT EXISTS (SELECT 1 FROM sys.parameters WHERE object_id = OBJECT_ID(N'dbo.usp_Asistencia_RegistrarContingencia') AND name IN (N'@OperadorId', N'@FechaHora', N'@InicioLocal', N'@FinLocal'))
    AND OBJECT_ID(N'dbo.usp_SesionOperador_Abrir', N'P') IS NOT NULL AND OBJECT_ID(N'dbo.usp_SesionOperador_Cerrar', N'P') IS NOT NULL
THEN 1 ELSE 0 END;
"@) -eq 1)
                Assert-Check "SQL (#39): 006 dos veces y la 004 reejecutada después dejan el procedimiento sin parámetros de operador ni de hora local" $mig006Ok "@TokenSesion presente; @OperadorId/@FechaHora/@InicioLocal/@FinLocal ausentes"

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
    (N'Socio Cascada', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan),
    (N'Socio Sin Plan Con Fecha', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), NULL),
    (N'Socio Contingencia', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan),
    (N'Socio Vencio Ayer', N'Activo', '2026-01-01', DATEADD(DAY, -31, @Hoy), DATEADD(DAY, -1, @Hoy), @Plan),
    (N'Socio Historial', N'Sin Membresía', '2026-01-01', NULL, NULL, NULL),
    (N'Socio Sin Historial', N'Activo', '2026-01-01', DATEADD(DAY, -40, @Hoy), DATEADD(DAY, -10, @Hoy), @Plan),
    (N'Socio Identidad', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan),
    (N'Socio Orden Pagos', N'Sin Membresía', '2026-01-01', NULL, NULL, NULL),
    (N'Socio Pago Historial', N'Sin Membresía', '2026-01-01', NULL, NULL, NULL),
    (N'Socio Autocommit', N'Activo', '2026-01-01', DATEADD(DAY, -10, @Hoy), DATEADD(DAY, 20, @Hoy), @Plan),
    (N'Socio Rechazo Dedup', N'Activo', '2026-01-01', DATEADD(DAY, -40, @Hoy), DATEADD(DAY, -10, @Hoy), @Plan),
    (N'Socio Rechazo Motivos', N'Activo', '2026-01-01', DATEADD(DAY, -40, @Hoy), DATEADD(DAY, -10, @Hoy), @Plan),
    (N'Socio Rechazo Futuro', N'Activo', '2026-01-01', DATEADD(DAY, 2, @Hoy), DATEADD(DAY, 32, @Hoy), @Plan),
    (N'Socio Rechazo Auditoria', N'Activo', '2026-01-01', DATEADD(DAY, -40, @Hoy), DATEADD(DAY, -10, @Hoy), @Plan),
    (N'Socio Rechazo Concurrente', N'Activo', '2026-01-01', DATEADD(DAY, -40, @Hoy), DATEADD(DAY, -10, @Hoy), @Plan),
    (N'Socio Rechazo Retenido', N'Activo', '2026-01-01', DATEADD(DAY, -40, @Hoy), DATEADD(DAY, -10, @Hoy), @Plan),
    (N'Socio Rechazo Orden', N'Activo', '2026-01-01', DATEADD(DAY, -40, @Hoy), DATEADD(DAY, -10, @Hoy), @Plan),
    (N'Socio Rechazo Timeout', N'Activo', '2026-01-01', DATEADD(DAY, -40, @Hoy), DATEADD(DAY, -10, @Hoy), @Plan),
    (N'Socio Rechazo Planificador', N'Activo', '2026-01-01', DATEADD(DAY, -40, @Hoy), DATEADD(DAY, -10, @Hoy), @Plan),
    (N'Socio Rechazo Planificador Falla', N'Activo', '2026-01-01', DATEADD(DAY, -40, @Hoy), DATEADD(DAY, -10, @Hoy), @Plan);
SELECT 1;
"@)

                $lpRendered = $leastPrivText.Replace('$(AppSqlUser)', $runtimeLogin)
                Invoke-SqlBatches -Connection $adminConn -SqlScript $lpRendered

                # Zona del gimnasio fijada por el DBA: la que coincide con la hora local del servidor (misma regla que el arnés C#).
                $offsetSrv = [int](Invoke-SqlScalar -Connection $adminConn -Sql "SELECT DATEDIFF(SECOND, SYSUTCDATETIME(), SYSDATETIME());")
                $zonaSrv = $null
                foreach ($z in @([TimeZoneInfo]::Local, [TimeZoneInfo]::Utc)) {
                    if ([Math]::Abs($z.GetUtcOffset([DateTime]::UtcNow).TotalSeconds - $offsetSrv) -lt 90) { $zonaSrv = $z.Id; break }
                }
                if (-not $zonaSrv) { throw "No se encontró una zona que coincida con la hora local del servidor SQL (desfase $offsetSrv s)." }
                [void](Invoke-SqlScalar -Connection $adminConn -Sql ("EXEC dbo.usp_Configuracion_FijarZonaHoraria @Zona = N'" + $zonaSrv.Replace("'", "''") + "'; SELECT 1;"))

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

                # Función auxiliar: ejecuta un lote con el login restringido (o EXECUTE AS USER en LocalDB) y devuelve el escalar.
                $invokeRuntime = {
                    param([string]$sqlRt)
                    if (-not $isIntegratedOnly) {
                        $c = New-Object System.Data.SqlClient.SqlConnection($runtimeDbBuilder.ConnectionString)
                        $c.Open()
                        try { return (Invoke-SqlScalar -Connection $c -Sql $sqlRt) } finally { $c.Close(); $c.Dispose() }
                    } else {
                        return (Invoke-SqlScalar -Connection $adminConn -Sql "EXECUTE AS USER = N'$runtimeLogin';`n$sqlRt`nREVERT;")
                    }
                }

                # Hueco cerrado en servidor: el rol de la app no puede crear filas CONTINGENCIA sin el procedimiento que valida y audita,
                # el operador sale de la sesión del servidor (no de un Id) y la hora local la deriva el servidor de la UTC.
                $contRawSql = @"
SET NOCOUNT ON;
DECLARE @ok INT = 0;
DECLARE @m BIGINT = (SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = N'Socio Autocommit');
DECLARE @AuditAntes BIGINT = (SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ASISTENCIA_CONTINGENCIA');
BEGIN TRY
    INSERT INTO dbo.Asistencias (IdMiembro, FechaHora, FechaUtc, Origen, OperadorId, OperadorUsuario, Motivo, NombreSocioHistorico)
    VALUES (@m, DATEADD(HOUR, -2, SYSDATETIME()), DATEADD(HOUR, -2, SYSUTCDATETIME()), N'CONTINGENCIA', $adminOpId, N'admin.sql.asis', N'Insert directo sin auditoria', N'Socio Autocommit');
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50099 SET @ok += 1; END CATCH;
DECLARE @tA VARBINARY(32), @tR VARBINARY(32), @tX VARBINARY(32), @oid BIGINT, @rol NVARCHAR(20);
EXEC dbo.usp_SesionOperador_Abrir @Usuario = N'admin.sql.asis', @ClaveHash = N'HASH_ASIS_TEST', @TokenSesion = @tA OUTPUT, @OperadorId = @oid OUTPUT, @Rol = @rol OUTPUT;
IF DATALENGTH(@tA) = 32 AND @oid = $adminOpId AND @rol = N'admin' SET @ok += 1;
EXEC dbo.usp_SesionOperador_Abrir @Usuario = N'recep.sql.asis', @ClaveHash = N'HASH_RECEP_ASIS', @TokenSesion = @tR OUTPUT, @OperadorId = @oid OUTPUT, @Rol = @rol OUTPUT;
BEGIN TRY
    EXEC dbo.usp_SesionOperador_Abrir @Usuario = N'admin.sql.asis', @ClaveHash = N'hash_asis_test', @TokenSesion = @tX OUTPUT, @OperadorId = @oid OUTPUT, @Rol = @rol OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50080 AND @tX IS NULL SET @ok += 1; END CATCH;
DECLARE @Zona NVARCHAR(128) = (SELECT Valor FROM dbo.ConfiguracionGimnasio WHERE Clave = N'ZonaHorariaGimnasio');
DECLARE @OtraZona NVARCHAR(128) = CASE WHEN @Zona = N'Pacific Standard Time' THEN N'UTC' ELSE N'Pacific Standard Time' END;
DECLARE @id BIGINT, @ya BIT, @fe DATETIME2(3), @fr DATETIME2(3);
DECLARE @f DATETIME2(3) = DATEADD(HOUR, -2, SYSUTCDATETIME());
DECLARE @i DATETIME2(3) = DATEADD(HOUR, -3, SYSUTCDATETIME());
DECLARE @x DATETIME2(3) = DATEADD(HOUR, -1, SYSUTCDATETIME());
DECLARE @fut DATETIME2(3) = DATEADD(MINUTE, 1, SYSUTCDATETIME());
-- Sesión de recepción: rechazo aunque el puesto diga ser el admin (no hay parámetro de operador que falsear).
BEGIN TRY
    EXEC dbo.usp_Asistencia_RegistrarContingencia @TokenSesion = @tR, @IdMiembro = @m, @FechaUtc = @f, @InicioUtc = @i, @FinUtc = @x, @ZonaHorariaPuesto = @Zona,
        @VentanaSegundos = 300, @Motivo = N'Hoja de contingencia R', @NombreSocio = N'Socio Autocommit', @Decision = N'Admitir', @RequiereRevision = 0,
        @AsistenciaId = @id OUTPUT, @YaRegistrada = @ya OUTPUT, @FechaHoraExistente = @fe OUTPUT, @FechaHoraRegistrada = @fr OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50097 SET @ok += 1; END CATCH;
-- Sin token: rechazo.
BEGIN TRY
    EXEC dbo.usp_Asistencia_RegistrarContingencia @TokenSesion = NULL, @IdMiembro = @m, @FechaUtc = @f, @InicioUtc = @i, @FinUtc = @x, @ZonaHorariaPuesto = @Zona,
        @VentanaSegundos = 300, @Motivo = N'Hoja de contingencia N', @NombreSocio = N'Socio Autocommit', @Decision = N'Admitir', @RequiereRevision = 0,
        @AsistenciaId = @id OUTPUT, @YaRegistrada = @ya OUTPUT, @FechaHoraExistente = @fe OUTPUT, @FechaHoraRegistrada = @fr OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50097 SET @ok += 1; END CATCH;
-- Hora futura.
BEGIN TRY
    EXEC dbo.usp_Asistencia_RegistrarContingencia @TokenSesion = @tA, @IdMiembro = @m, @FechaUtc = @fut, @InicioUtc = @i, @FinUtc = @fut, @ZonaHorariaPuesto = @Zona,
        @VentanaSegundos = 300, @Motivo = N'Hoja de contingencia F', @NombreSocio = N'Socio Autocommit', @Decision = N'Admitir', @RequiereRevision = 0,
        @AsistenciaId = @id OUTPUT, @YaRegistrada = @ya OUTPUT, @FechaHoraExistente = @fe OUTPUT, @FechaHoraRegistrada = @fr OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50094 SET @ok += 1; END CATCH;
-- Entrada en el pasado con fin de caída futuro (caso separado de la hora futura).
BEGIN TRY
    EXEC dbo.usp_Asistencia_RegistrarContingencia @TokenSesion = @tA, @IdMiembro = @m, @FechaUtc = @f, @InicioUtc = @i, @FinUtc = @fut, @ZonaHorariaPuesto = @Zona,
        @VentanaSegundos = 300, @Motivo = N'Hoja de contingencia P', @NombreSocio = N'Socio Autocommit', @Decision = N'Admitir', @RequiereRevision = 0,
        @AsistenciaId = @id OUTPUT, @YaRegistrada = @ya OUTPUT, @FechaHoraExistente = @fe OUTPUT, @FechaHoraRegistrada = @fr OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50094 SET @ok += 1; END CATCH;
-- Zona del puesto distinta de la del servidor.
BEGIN TRY
    EXEC dbo.usp_Asistencia_RegistrarContingencia @TokenSesion = @tA, @IdMiembro = @m, @FechaUtc = @f, @InicioUtc = @i, @FinUtc = @x, @ZonaHorariaPuesto = @OtraZona,
        @VentanaSegundos = 300, @Motivo = N'Hoja de contingencia Z', @NombreSocio = N'Socio Autocommit', @Decision = N'Admitir', @RequiereRevision = 0,
        @AsistenciaId = @id OUTPUT, @YaRegistrada = @ya OUTPUT, @FechaHoraExistente = @fe OUTPUT, @FechaHoraRegistrada = @fr OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50089 SET @ok += 1; END CATCH;
IF NOT EXISTS (SELECT 1 FROM dbo.Asistencias WHERE Origen = N'CONTINGENCIA')
    AND (SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ASISTENCIA_CONTINGENCIA') = @AuditAntes SET @ok += 1;
-- Admin con sesión del servidor y UTC pasada: la hora local registrada la deriva el servidor (nunca futura).
EXEC dbo.usp_Asistencia_RegistrarContingencia @TokenSesion = @tA, @IdMiembro = @m, @FechaUtc = @f, @InicioUtc = @i, @FinUtc = @x, @ZonaHorariaPuesto = @Zona,
    @VentanaSegundos = 300, @Motivo = N'Hoja de contingencia A', @NombreSocio = N'Socio Autocommit', @Decision = N'Admitir', @RequiereRevision = 0,
    @AsistenciaId = @id OUTPUT, @YaRegistrada = @ya OUTPUT, @FechaHoraExistente = @fe OUTPUT, @FechaHoraRegistrada = @fr OUTPUT;
DECLARE @LocalEsperada DATETIME2(3) = CONVERT(DATETIME2(3), (CAST(@f AS DATETIMEOFFSET(3)) AT TIME ZONE @Zona));
DECLARE @LocalAhora DATETIME2(3) = CONVERT(DATETIME2(3), (SYSDATETIMEOFFSET() AT TIME ZONE @Zona));
IF @ya = 0 AND @fr = @LocalEsperada
    AND EXISTS (SELECT 1 FROM dbo.Asistencias WHERE id = @id AND Origen = N'CONTINGENCIA' AND FechaUtc = @f AND FechaHora = @LocalEsperada AND FechaHora < @LocalAhora
                AND OperadorId = $adminOpId AND OperadorUsuario = N'admin.sql.asis')
    AND (SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'ASISTENCIA_CONTINGENCIA' AND entidadId = @id AND operadorId = $adminOpId) = 1
    SET @ok += 1;
EXEC dbo.usp_SesionOperador_Cerrar @TokenSesion = @tA;
EXEC dbo.usp_SesionOperador_Cerrar @TokenSesion = @tR;
BEGIN TRY
    EXEC dbo.usp_Asistencia_RegistrarContingencia @TokenSesion = @tA, @IdMiembro = @m, @FechaUtc = @x, @InicioUtc = @i, @FinUtc = @x, @ZonaHorariaPuesto = @Zona,
        @VentanaSegundos = 300, @Motivo = N'Hoja de contingencia C', @NombreSocio = N'Socio Autocommit', @Decision = N'Admitir', @RequiereRevision = 0,
        @AsistenciaId = @id OUTPUT, @YaRegistrada = @ya OUTPUT, @FechaHoraExistente = @fe OUTPUT, @FechaHoraRegistrada = @fr OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50097 SET @ok += 1; END CATCH;
SELECT @ok;
"@
                $contEsperado = 11
                $contRes = [int](& $invokeRuntime $contRawSql)
                Assert-Check "SQL (#39): con el login restringido, INSERT directo CONTINGENCIA falla (50099); la sesión del servidor decide el operador (recepción, sin token y sesión cerrada -> 50097; clave errónea -> 50080); hora futura, fin de caída futuro (50094) y zona distinta (50089) se rechazan; la hora local la deriva el servidor" ($contRes -eq $contEsperado) "Verificado con $modoAuth; $contRes/$contEsperado condiciones"

                # Bloqueante 1: llamada directa en AUTOCOMMIT con la auditoría fallando -> no queda la asistencia.
                [void](Invoke-SqlScalar -Connection $adminConn -Sql "ALTER TABLE dbo.AuditoriaOperaciones WITH NOCHECK ADD CONSTRAINT CK_Test39_FalloAuditoria CHECK (operacion <> N'ASISTENCIA_CONTINGENCIA'); SELECT 1;")
                try {
                    $autoRawSql = @"
SET NOCOUNT ON;
DECLARE @ok INT = 0;
DECLARE @m BIGINT = (SELECT TOP 1 id FROM dbo.Miembros WHERE nombre = N'Socio Autocommit');
DECLARE @antes BIGINT = (SELECT COUNT_BIG(*) FROM dbo.Asistencias WHERE IdMiembro = @m);
DECLARE @tA VARBINARY(32), @oid BIGINT, @rol NVARCHAR(20);
EXEC dbo.usp_SesionOperador_Abrir @Usuario = N'admin.sql.asis', @ClaveHash = N'HASH_ASIS_TEST', @TokenSesion = @tA OUTPUT, @OperadorId = @oid OUTPUT, @Rol = @rol OUTPUT;
DECLARE @Zona NVARCHAR(128) = (SELECT Valor FROM dbo.ConfiguracionGimnasio WHERE Clave = N'ZonaHorariaGimnasio');
DECLARE @id BIGINT, @ya BIT, @fe DATETIME2(3), @fr DATETIME2(3);
DECLARE @f DATETIME2(3) = DATEADD(HOUR, -6, SYSUTCDATETIME());
DECLARE @i DATETIME2(3) = DATEADD(HOUR, -8, SYSUTCDATETIME());
DECLARE @x DATETIME2(3) = DATEADD(HOUR, -4, SYSUTCDATETIME());
IF @@TRANCOUNT = 0 SET @ok += 1;
BEGIN TRY
    EXEC dbo.usp_Asistencia_RegistrarContingencia @TokenSesion = @tA, @IdMiembro = @m, @FechaUtc = @f, @InicioUtc = @i, @FinUtc = @x, @ZonaHorariaPuesto = @Zona,
        @VentanaSegundos = 300, @Motivo = N'Hoja de contingencia autocommit', @NombreSocio = N'Socio Autocommit', @Decision = N'Admitir', @RequiereRevision = 0,
        @AsistenciaId = @id OUTPUT, @YaRegistrada = @ya OUTPUT, @FechaHoraExistente = @fe OUTPUT, @FechaHoraRegistrada = @fr OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 547 SET @ok += 1; END CATCH;
IF @@TRANCOUNT = 0 SET @ok += 1;
IF (SELECT COUNT_BIG(*) FROM dbo.Asistencias WHERE IdMiembro = @m) = @antes SET @ok += 1;
-- Dentro de una transacción del llamador (punto de guardado) tampoco queda nada tras revertir.
BEGIN TRANSACTION;
BEGIN TRY
    EXEC dbo.usp_Asistencia_RegistrarContingencia @TokenSesion = @tA, @IdMiembro = @m, @FechaUtc = @x, @InicioUtc = @i, @FinUtc = @x, @ZonaHorariaPuesto = @Zona,
        @VentanaSegundos = 300, @Motivo = N'Hoja de contingencia externa', @NombreSocio = N'Socio Autocommit', @Decision = N'Admitir', @RequiereRevision = 0,
        @AsistenciaId = @id OUTPUT, @YaRegistrada = @ya OUTPUT, @FechaHoraExistente = @fe OUTPUT, @FechaHoraRegistrada = @fr OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 547 SET @ok += 1; END CATCH;
IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
IF (SELECT COUNT_BIG(*) FROM dbo.Asistencias WHERE IdMiembro = @m) = @antes SET @ok += 1;
EXEC dbo.usp_SesionOperador_Cerrar @TokenSesion = @tA;
SELECT @ok;
"@
                    $autoRes = [int](& $invokeRuntime $autoRawSql)
                } finally {
                    [void](Invoke-SqlScalar -Connection $adminConn -Sql "ALTER TABLE dbo.AuditoriaOperaciones DROP CONSTRAINT CK_Test39_FalloAuditoria; SELECT 1;")
                }
                Assert-Check "SQL (#39): llamada directa en autocommit con el login restringido y la auditoría fallando (547) no deja la asistencia; con transacción del llamador tampoco" ($autoRes -eq 6) "Verificado con $modoAuth; $autoRes/6 condiciones"

                $permRawSql = @"
SET NOCOUNT ON;
DECLARE @ok INT = 0;
BEGIN TRY DECLARE @n INT = (SELECT COUNT(*) FROM dbo.SesionesOperador); END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @ok += 1; END CATCH;
BEGIN TRY INSERT INTO dbo.SesionesOperador (OperadorId, TokenHash, ExpiraUtc, ExpiracionAbsolutaUtc) VALUES ($adminOpId, HASHBYTES('SHA2_256', N'falso'), DATEADD(MINUTE, 10, SYSUTCDATETIME()), DATEADD(HOUR, 12, SYSUTCDATETIME())); END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @ok += 1; END CATCH;
BEGIN TRY UPDATE dbo.ConfiguracionGimnasio SET Valor = N'UTC'; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @ok += 1; END CATCH;
BEGIN TRY EXEC dbo.usp_Configuracion_FijarZonaHoraria @Zona = N'UTC'; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @ok += 1; END CATCH;
BEGIN TRY EXEC dbo.usp_Asistencia_RepararFechaRegistroUtc @MarcaMigracion004Utc = '2026-12-01T12:00:00'; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @ok += 1; END CATCH;
IF EXISTS (SELECT 1 FROM dbo.ConfiguracionGimnasio WHERE Clave = N'ZonaHorariaGimnasio') SET @ok += 1;
SELECT @ok;
"@
                $permRes = [int](& $invokeRuntime $permRawSql)
                Assert-Check "SQL (#39): el login restringido no lee ni escribe dbo.SesionesOperador, no cambia la zona ni llama al SP DBA de reparación (229) y solo lee ConfiguracionGimnasio" ($permRes -eq 6) "Verificado con $modoAuth; $permRes/6 condiciones"

                # R1 #1: Con el login restringido, SELECT claveHash/claveSal/* falla (230), INSERT/UPDATE/DELETE directos en dbo.Operadores fallan (229),
                # obtener sal por SP no expone claveHash y no se puede abrir sesión de admin leyendo el hash ni gestionar operadores con token de recepción.
                $opsHardSql = @"
SET NOCOUNT ON;
DECLARE @ok INT = 0;
-- 1) SELECT directo sobre columnas de credenciales falla con 230.
BEGIN TRY DECLARE @h NVARCHAR(256) = (SELECT TOP 1 claveHash FROM dbo.Operadores WHERE usuario = N'admin.sql.asis'); END TRY BEGIN CATCH IF ERROR_NUMBER() IN (229, 230) SET @ok += 1; END CATCH;
BEGIN TRY DECLARE @s NVARCHAR(128) = (SELECT TOP 1 claveSal FROM dbo.Operadores WHERE usuario = N'admin.sql.asis'); END TRY BEGIN CATCH IF ERROR_NUMBER() IN (229, 230) SET @ok += 1; END CATCH;
BEGIN TRY DECLARE @x INT = (SELECT COUNT(*) FROM (SELECT TOP 1 * FROM dbo.Operadores) AS q); END TRY BEGIN CATCH IF ERROR_NUMBER() IN (229, 230) SET @ok += 1; END CATCH;
-- 2) (#39 R2) Sin token admin tampoco se leen usuarios, roles ni estados: DENY SELECT sobre toda la tabla (229).
BEGIN TRY DECLARE @u NVARCHAR(50) = (SELECT TOP 1 usuario FROM dbo.Operadores WHERE rol = N'admin' AND activo = 1); END TRY BEGIN CATCH IF ERROR_NUMBER() IN (229, 230) SET @ok += 1; END CATCH;
BEGIN TRY DECLARE @n INT = (SELECT COUNT(*) FROM dbo.Operadores); END TRY BEGIN CATCH IF ERROR_NUMBER() IN (229, 230) SET @ok += 1; END CATCH;
-- 3) INSERT, UPDATE y DELETE directos sobre dbo.Operadores fallan con 229.
BEGIN TRY UPDATE dbo.Operadores SET rol = N'admin' WHERE id = $recepOpId; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @ok += 1; END CATCH;
BEGIN TRY UPDATE dbo.Operadores SET claveHash = N'HACKED' WHERE id = $adminOpId; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @ok += 1; END CATCH;
BEGIN TRY INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) VALUES (N'hack.admin', N'Hack Admin', N'admin', N'H', N'S'); END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @ok += 1; END CATCH;
BEGIN TRY DELETE FROM dbo.Operadores WHERE id = $recepOpId; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @ok += 1; END CATCH;
-- 4) Obtener parámetros por SP devuelve sal/iteraciones/algoritmo (nunca claveHash).
DECLARE @sal NVARCHAR(128), @iter INT, @alg NVARCHAR(40), @enc BIT;
EXEC dbo.usp_Operador_ObtenerParametrosClave @Usuario = N'admin.sql.asis', @ClaveSal = @sal OUTPUT, @ClaveIteraciones = @iter OUTPUT, @ClaveAlgoritmo = @alg OUTPUT, @Encontrado = @enc OUTPUT;
IF @enc = 1 AND @sal = N'SAL_ASIS_TEST' AND @iter >= 600000 AND @alg = N'PBKDF2-SHA256' SET @ok += 1;
-- 4b) (#39 R2) Usuario inexistente: misma forma de respuesta (Encontrado=1, sal base64 de 32 bytes, 600000, PBKDF2-SHA256),
--     determinista para el mismo usuario y distinta entre usuarios: no permite enumerar cuentas.
DECLARE @sal1 NVARCHAR(128), @sal2 NVARCHAR(128), @sal3 NVARCHAR(128), @it1 INT, @al1 NVARCHAR(40), @en1 BIT, @it3 INT, @al3 NVARCHAR(40), @en3 BIT;
EXEC dbo.usp_Operador_ObtenerParametrosClave @Usuario = N'no.existe.asis', @ClaveSal = @sal1 OUTPUT, @ClaveIteraciones = @it1 OUTPUT, @ClaveAlgoritmo = @al1 OUTPUT, @Encontrado = @en1 OUTPUT;
EXEC dbo.usp_Operador_ObtenerParametrosClave @Usuario = N'NO.EXISTE.ASIS ', @ClaveSal = @sal2 OUTPUT, @ClaveIteraciones = @it3 OUTPUT, @ClaveAlgoritmo = @al3 OUTPUT, @Encontrado = @en3 OUTPUT;
EXEC dbo.usp_Operador_ObtenerParametrosClave @Usuario = N'otro.inexistente', @ClaveSal = @sal3 OUTPUT, @ClaveIteraciones = @it3 OUTPUT, @ClaveAlgoritmo = @al3 OUTPUT, @Encontrado = @en3 OUTPUT;
IF @en1 = 1 AND @en3 = 1 AND LEN(@sal1) = 44 AND DATALENGTH(CAST(N'' AS XML).value('xs:base64Binary(sql:variable("@sal1"))', 'VARBINARY(64)')) = 32
   AND @it1 = 600000 AND @al1 = N'PBKDF2-SHA256' AND @sal1 = @sal2 AND @sal1 <> @sal3 SET @ok += 1;
-- 4c) (#39 R2) Listado y lectura de otras cuentas solo con token admin; sin token no hay filas; secreto, intentos y HMAC inaccesibles.
DECLARE @tR2 VARBINARY(32), @oidR2 BIGINT, @rolR2 NVARCHAR(20);
EXEC dbo.usp_SesionOperador_Abrir @Usuario = N'recep.sql.asis', @ClaveHash = N'HASH_RECEP_ASIS', @TokenSesion = @tR2 OUTPUT, @OperadorId = @oidR2 OUTPUT, @Rol = @rolR2 OUTPUT;
BEGIN TRY EXEC dbo.usp_Operador_Listar @TokenSesion = @tR2; END TRY BEGIN CATCH IF ERROR_NUMBER() = 50081 SET @ok += 1; END CATCH;
BEGIN TRY EXEC dbo.usp_Operador_Listar @TokenSesion = NULL; END TRY BEGIN CATCH IF ERROR_NUMBER() = 50081 SET @ok += 1; END CATCH;
BEGIN TRY EXEC dbo.usp_Operador_ObtenerPorId @TokenSesion = @tR2, @OperadorId = $adminOpId; END TRY BEGIN CATCH IF ERROR_NUMBER() = 50081 SET @ok += 1; END CATCH;
CREATE TABLE #propia (id BIGINT, usuario NVARCHAR(50), nombreCompleto NVARCHAR(120), rol NVARCHAR(20), activo BIT, req BIT, fc DATETIME2(0), fa DATETIME2(0) NULL, ua DATETIME2(0) NULL);
INSERT INTO #propia EXEC dbo.usp_Operador_ObtenerPorId @TokenSesion = @tR2, @OperadorId = $recepOpId;
INSERT INTO #propia EXEC dbo.usp_Operador_ObtenerPorId @TokenSesion = NULL, @OperadorId = $adminOpId;
IF (SELECT COUNT(*) FROM #propia) = 1 AND EXISTS (SELECT 1 FROM #propia WHERE id = $recepOpId AND rol = N'recepcion') SET @ok += 1;
EXEC dbo.usp_SesionOperador_Cerrar @TokenSesion = @tR2;
BEGIN TRY DECLARE @sv VARBINARY(64) = (SELECT TOP 1 Valor FROM dbo.SecretosServidor); END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @ok += 1; END CATCH;
BEGIN TRY DECLARE @ni INT = (SELECT COUNT(*) FROM dbo.IntentosLoginFallidos); END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @ok += 1; END CATCH;
BEGIN TRY DECLARE @hm VARBINARY(32) = dbo.fn_Operador_HmacUsuario(N'sal', N'no.existe.asis'); END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @ok += 1; END CATCH;
-- 5) Intentar abrir sesión de admin con la sal obtenida (sin conocer la contraseña / sin poder leer claveHash) falla con 50080.
DECLARE @tFake VARBINARY(32), @oidF BIGINT, @rolF NVARCHAR(20);
BEGIN TRY
    EXEC dbo.usp_SesionOperador_Abrir @Usuario = N'admin.sql.asis', @ClaveHash = @sal, @TokenSesion = @tFake OUTPUT, @OperadorId = @oidF OUTPUT, @Rol = @rolF OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50080 AND @tFake IS NULL SET @ok += 1; END CATCH;
-- 6) Token de recepción rechazado (50081) en todos los SPs administrativos de operadores.
DECLARE @tR VARBINARY(32), @oidR BIGINT, @rolR NVARCHAR(20), @newId BIGINT, @act BIT;
EXEC dbo.usp_SesionOperador_Abrir @Usuario = N'recep.sql.asis', @ClaveHash = N'HASH_RECEP_ASIS', @TokenSesion = @tR OUTPUT, @OperadorId = @oidR OUTPUT, @Rol = @rolR OUTPUT;
BEGIN TRY
    EXEC dbo.usp_Operador_Crear @TokenSesion = @tR, @Usuario = N'hack2', @NombreCompleto = N'Hack Dos', @Rol = N'admin', @ClaveHash = N'H', @ClaveSal = N'S', @ClaveIteraciones = 600000, @ClaveAlgoritmo = N'PBKDF2-SHA256', @RequiereCambioClave = 0, @NuevoOperadorId = @newId OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50081 SET @ok += 1; END CATCH;
BEGIN TRY
    EXEC dbo.usp_Operador_ActualizarPerfil @TokenSesion = @tR, @OperadorId = $recepOpId, @NombreCompleto = N'Escalado', @Rol = N'admin', @Activo = 1, @Actualizado = @act OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50081 SET @ok += 1; END CATCH;
BEGIN TRY
    EXEC dbo.usp_Operador_RestablecerClave @TokenSesion = @tR, @OperadorId = $adminOpId, @ClaveHash = N'H', @ClaveSal = N'S', @ClaveIteraciones = 600000, @ClaveAlgoritmo = N'PBKDF2-SHA256', @RequiereCambioClave = 0, @Actualizado = @act OUTPUT;
END TRY BEGIN CATCH IF ERROR_NUMBER() = 50081 SET @ok += 1; END CATCH;
EXEC dbo.usp_SesionOperador_Cerrar @TokenSesion = @tR;
SELECT @ok;
"@
                $opsHardRes = [int](& $invokeRuntime $opsHardSql)
                Assert-Check "SQL (#39 R1+R2): login restringido no lee dbo.Operadores (ni credenciales ni usuarios/roles/estados), no escribe (229); sal falsa determinista para inexistentes (sin enumeración); listado/lectura solo con token admin; secreto, intentos y HMAC inaccesibles; SPs admin rechazan token de recepción (50081)" ($opsHardRes -eq 22) "Verificado con $modoAuth; $opsHardRes/22 condiciones"

                # R2 #1: limitación de intentos en el servidor por HMAC del usuario (no revela existencia): 10 fallos en 15 min
                # pausan el usuario (50079) incluso con la clave correcta; los fallos quedan auditados como DENEGADO.
                [void](Invoke-SqlScalar -Connection $adminConn -Sql "INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) VALUES (N'limite.asis', N'Limite Intentos', N'recepcion', N'HASH_LIMITE_ASIS', N'SAL_LIMITE_ASIS'); SELECT 1;")
                $limiteSql = @"
SET NOCOUNT ON;
DECLARE @ok INT = 0, @i INT = 0, @fallos50080 INT = 0, @t VARBINARY(32), @oid BIGINT, @rol NVARCHAR(20);
WHILE @i < 10
BEGIN
    BEGIN TRY EXEC dbo.usp_SesionOperador_Abrir @Usuario = N'limite.asis', @ClaveHash = N'MAL', @TokenSesion = @t OUTPUT, @OperadorId = @oid OUTPUT, @Rol = @rol OUTPUT; END TRY
    BEGIN CATCH IF ERROR_NUMBER() = 50080 SET @fallos50080 += 1; END CATCH;
    BEGIN TRY EXEC dbo.usp_SesionOperador_Abrir @Usuario = N'fantasma.asis', @ClaveHash = N'MAL', @TokenSesion = @t OUTPUT, @OperadorId = @oid OUTPUT, @Rol = @rol OUTPUT; END TRY
    BEGIN CATCH IF ERROR_NUMBER() = 50080 SET @fallos50080 += 1; END CATCH;
    SET @i += 1;
END;
IF @fallos50080 = 20 SET @ok += 1;
SET @t = NULL;
BEGIN TRY EXEC dbo.usp_SesionOperador_Abrir @Usuario = N'limite.asis', @ClaveHash = N'HASH_LIMITE_ASIS', @TokenSesion = @t OUTPUT, @OperadorId = @oid OUTPUT, @Rol = @rol OUTPUT; END TRY
BEGIN CATCH IF ERROR_NUMBER() = 50079 AND @t IS NULL SET @ok += 1; END CATCH;
BEGIN TRY EXEC dbo.usp_SesionOperador_Abrir @Usuario = N'fantasma.asis', @ClaveHash = N'MAL', @TokenSesion = @t OUTPUT, @OperadorId = @oid OUTPUT, @Rol = @rol OUTPUT; END TRY
BEGIN CATCH IF ERROR_NUMBER() = 50079 SET @ok += 1; END CATCH;
-- Otro usuario no queda afectado.
DECLARE @tOk VARBINARY(32);
EXEC dbo.usp_SesionOperador_Abrir @Usuario = N'recep.sql.asis', @ClaveHash = N'HASH_RECEP_ASIS', @TokenSesion = @tOk OUTPUT, @OperadorId = @oid OUTPUT, @Rol = @rol OUTPUT;
IF @tOk IS NOT NULL SET @ok += 1;
EXEC dbo.usp_SesionOperador_Cerrar @TokenSesion = @tOk;
SELECT @ok;
"@
                $limiteRes = [int](& $invokeRuntime $limiteSql)
                # #47: el rechazo se audita igual exista o no la cuenta (el login de runtime lee la auditoría); la cuenta real y el
                # motivo quedan en dbo.AuditoriaLoginRechazado, que el rol de la app no puede leer.
                $limiteAud = [int](Invoke-SqlScalar -Connection $adminConn -Sql @"
SELECT CASE WHEN
    (SELECT COUNT(*) FROM dbo.AuditoriaLoginRechazado r JOIN dbo.Operadores o ON o.id = r.OperadorId JOIN dbo.AuditoriaOperaciones a ON a.id = r.AuditoriaId
     WHERE o.usuario = N'limite.asis' AND r.Motivo = N'CLAVE_INCORRECTA' AND a.operacion = N'SESION_LOGIN' AND a.resultado = N'DENEGADO') = 10
    AND (SELECT COUNT(*) FROM dbo.AuditoriaLoginRechazado r JOIN dbo.AuditoriaOperaciones a ON a.id = r.AuditoriaId
         WHERE r.OperadorId IS NULL AND r.Motivo = N'CUENTA_INEXISTENTE' AND a.operacion = N'SESION_LOGIN' AND a.resultado = N'DENEGADO') >= 10
    AND NOT EXISTS (SELECT 1 FROM dbo.AuditoriaOperaciones WHERE operacion = N'SESION_LOGIN' AND resultado = N'DENEGADO'
                    AND (operadorId IS NOT NULL OR entidadId IS NOT NULL OR operadorUsuario <> N'desconocido' OR operadorRol <> N'sistema' OR detalle <> N'Intento de inicio de sesión rechazado.'))
    AND NOT EXISTS (SELECT 1 FROM dbo.AuditoriaOperaciones WHERE operadorUsuario IN (N'fantasma.asis', N'limite.asis') OR detalle LIKE N'%fantasma%' OR detalle LIKE N'%inexistente%')
    AND NOT EXISTS (SELECT 1 FROM dbo.SesionesOperador s JOIN dbo.Operadores o ON o.id = s.OperadorId WHERE o.usuario = N'limite.asis')
THEN 1 ELSE 0 END;
"@)
                # #47: el login de runtime no puede leer ni escribir el detalle forense ni invocar la validación interna.
                $forenseRt = [int](& $invokeRuntime @"
SET NOCOUNT ON;
DECLARE @n INT = 0, @s BIGINT, @o BIGINT, @u NVARCHAR(50), @r NVARCHAR(20), @h NVARCHAR(256);
BEGIN TRY SELECT TOP (1) @s = AuditoriaId FROM dbo.AuditoriaLoginRechazado; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @n += 1; END CATCH;
BEGIN TRY INSERT INTO dbo.AuditoriaLoginRechazado (AuditoriaId, Motivo, FechaUtc) VALUES (1, N'CLAVE_INCORRECTA', SYSUTCDATETIME()); END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @n += 1; END CATCH;
BEGIN TRAN;
BEGIN TRY EXEC dbo.usp_SesionOperador_ValidarEnTransaccion @TokenSesion = 0x01, @ExigirAdmin = 0, @PermitirCambioClavePendiente = 1, @NumeroErrorSesion = 50081, @MensajeErrorSesion = N'x', @SesionId = @s OUTPUT, @OperadorId = @o OUTPUT, @Usuario = @u OUTPUT, @Rol = @r OUTPUT, @ClaveHash = @h OUTPUT; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @n += 1; END CATCH;
IF @@TRANCOUNT > 0 ROLLBACK;
SELECT @n;
"@)
                Assert-Check "SQL (#47): el login de runtime no lee ni escribe dbo.AuditoriaLoginRechazado ni ejecuta dbo.usp_SesionOperador_ValidarEnTransaccion (229)" ($forenseRt -eq 3) "Verificado con $modoAuth; $forenseRt/3 denegaciones"
                Assert-Check "SQL (#39 R2): limitación de intentos en el servidor: 10 fallos en 15 min pausan el usuario (50079) aunque la clave sea correcta, igual para cuentas inexistentes; otro usuario no se ve afectado; fallos auditados de forma idéntica exista o no la cuenta (#47), sin guardar el texto tecleado y con la cuenta real solo en dbo.AuditoriaLoginRechazado" (($limiteRes -eq 4) -and ($limiteAud -eq 1)) "Verificado con $modoAuth; $limiteRes/4 condiciones; auditoría=$limiteAud"

                $execOk = ([int](Invoke-SqlScalar -Connection $adminConn -Sql @"
SELECT CASE WHEN
    EXISTS (SELECT 1 FROM sys.database_permissions WHERE major_id = OBJECT_ID(N'dbo.usp_Asistencia_RegistrarContingencia') AND grantee_principal_id = DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime') AND permission_name = N'EXECUTE' AND state = 'G')
    AND EXISTS (SELECT 1 FROM sys.database_permissions WHERE major_id = OBJECT_ID(N'dbo.usp_SesionOperador_VerificarVigente') AND grantee_principal_id = DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime') AND permission_name = N'EXECUTE' AND state = 'G')
    AND EXISTS (SELECT 1 FROM sys.database_permissions WHERE major_id = OBJECT_ID(N'dbo.usp_SesionOperador_ConsultarVigencia') AND grantee_principal_id = DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime') AND permission_name = N'EXECUTE' AND state = 'G')
    AND EXISTS (SELECT 1 FROM sys.database_permissions WHERE major_id = OBJECT_ID(N'dbo.usp_Pago_ObtenerNombreOperador') AND grantee_principal_id = DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime') AND permission_name = N'EXECUTE' AND state = 'G')
THEN 1 ELSE 0 END;
"@) -eq 1)
                Assert-Check "SQL: Configure-SqlLeastPrivilege.sql concede EXECUTE de contingencia, verificación en transacción, consulta de vigencia sin renovar y nombre de operador para comprobante a rl_GymAppRuntime" $execOk "GRANT EXECUTE presente en los 4 procedimientos"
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

                # 3d-bis. SQL conecta y responde la versión, pero la recarga de plantillas se queda esperando (#85): dbo.Miembros bloqueada
                if ($null -ne $bioCacheType) {
                    $bfLento = [System.Reflection.BindingFlags]'Public,Static'
                    $pCadenaLento = $bioCacheType.GetProperty('SeamCadenaConexion', $bfLento)
                    $connBloqueo = New-Object System.Data.SqlClient.SqlConnection($adminDbBuilder.ConnectionString)
                    $connBloqueo.Open()
                    $txBloqueo = $connBloqueo.BeginTransaction()
                    try {
                        $cmdBloqueo = $connBloqueo.CreateCommand()
                        $cmdBloqueo.Transaction = $txBloqueo
                        $cmdBloqueo.CommandText = "SELECT COUNT_BIG(*) FROM dbo.Miembros WITH (TABLOCKX, HOLDLOCK);"
                        [void]$cmdBloqueo.ExecuteScalar()

                        $bioCacheType.GetMethod('Limpiar', $bfLento).Invoke($null, @())
                        $pCadenaLento.SetValue($null, $adminDbBuilder.ConnectionString)
                        $pFmdLento = [object[]]::new(1); $pFmdLento[0] = [byte[]]@(10, 99)
                        $fmdLento = $bioCacheType.GetMethod('CrearFmdMock', $bfLento).Invoke($null, $pFmdLento)
                        $swLento = [System.Diagnostics.Stopwatch]::StartNew()
                        $mLento = $bioCacheType.GetMethod('Identificar', $bfLento).Invoke($null, @($fmdLento, [int](0x7fffffff / 100000)))
                        $swLento.Stop()
                        # Mínimo de 5 s: demuestra que esperó por la consulta bloqueada y no falló antes por otra causa.
                        Assert-Check "SQL lento (recarga de plantillas bloqueada): señala DatosNoDisponibles sin esperar los 30 s habituales" ((-not $mLento.Exitoso) -and $mLento.DatosNoDisponibles -and ($swLento.ElapsedMilliseconds -ge 5000) -and ($swLento.ElapsedMilliseconds -lt 20000)) "DatosNoDisponibles=$($mLento.DatosNoDisponibles), $($swLento.ElapsedMilliseconds) ms; $($mLento.MensajeError)"
                    } finally {
                        $txBloqueo.Rollback()
                        $connBloqueo.Dispose()
                        $pCadenaLento.SetValue($null, $null)
                        $bioCacheType.GetMethod('Limpiar', $bfLento).Invoke($null, @())
                    }
                } else {
                    Assert-Check "SQL lento (recarga de plantillas bloqueada)" $false "No se pudo compilar BiometricCache.cs"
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

                    if ($null -ne $bioCacheType) {
                        $bf = [System.Reflection.BindingFlags]'Public,Static'
                        $mLimpiar = $bioCacheType.GetMethod('Limpiar', $bf)
                        $mReset = $bioCacheType.GetMethod('ResetearCooldown', $bf)
                        $mIdent = $bioCacheType.GetMethod('Identificar', $bf)
                        $mInval = $bioCacheType.GetMethod('Invalidar', $bf)
                        $mFmd = $bioCacheType.GetMethod('CrearFmdMock', $bf)
                        $mReg = $bioCacheType.GetMethod('CrearRegistroMock', $bf)
                        $mSeamCmp = $bioCacheType.GetMethod('ConfigurarSeamSimulado', $bf)
                        $mCargador = $bioCacheType.GetMethod('ConfigurarCargadorSeam', $bf)
                        $pCadena = $bioCacheType.GetProperty('SeamCadenaConexion', $bf)
                        $pCargador = $bioCacheType.GetProperty('SeamCargadorDatos', $bf)
                        $pComparador = $bioCacheType.GetProperty('SeamComparador', $bf)
                        $threshold = [int](0x7fffffff / 100000)
                        try {
                            $pFmd = [object[]]::new(1); $pFmd[0] = [byte[]]@(10, 99)
                            $fmd = $mFmd.Invoke($null, $pFmd)

                            # a) Caché vacía (arranque del puesto con SQL caído)
                            $mLimpiar.Invoke($null, @())
                            $pCargador.SetValue($null, $null)
                            $pCadena.SetValue($null, $runtimeCsEff)
                            $m1 = $mIdent.Invoke($null, @($fmd, $threshold))
                            Assert-Check "SQL caído (base OFFLINE, caché biométrica vacía): Identificar señala DatosNoDisponibles, no un error genérico del lector" (($null -ne $m1) -and (-not $m1.Exitoso) -and $m1.DatosNoDisponibles -and -not [string]::IsNullOrWhiteSpace($m1.MensajeError)) "Exitoso=$($m1.Exitoso); DatosNoDisponibles=$($m1.DatosNoDisponibles); $($m1.MensajeError)"

                            # b) Caché cargada y luego invalidada (alta/pago en otro puesto) con SQL caído
                            $mLimpiar.Invoke($null, @())
                            $mReset.Invoke($null, @())
                            [void]$mSeamCmp.Invoke($null, @(50))
                            $rec = $mReg.Invoke($null, @([long]$idVigente, 'Socio Atomicidad', 'Plan Mensual Base', [DateTime]::Today.AddDays(20), [byte[]]@(10, 20, 30)))
                            $arr = [Array]::CreateInstance($rec.GetType(), 1); $arr.SetValue($rec, 0)
                            $pc = [object[]]::new(1); $pc[0] = $arr
                            [void]$mCargador.Invoke($null, $pc)
                            $m2a = $mIdent.Invoke($null, @($fmd, $threshold))
                            $mInval.Invoke($null, @())
                            $pCargador.SetValue($null, $null)
                            $m2b = $mIdent.Invoke($null, @($fmd, $threshold))
                            Assert-Check "SQL caído (base OFFLINE, caché biométrica invalidada): tras identificar con caché, la recarga fallida señala DatosNoDisponibles" ($m2a.Exitoso -and (-not $m2b.Exitoso) -and $m2b.DatosNoDisponibles) "Antes: Exitoso=$($m2a.Exitoso); después de invalidar: Exitoso=$($m2b.Exitoso), DatosNoDisponibles=$($m2b.DatosNoDisponibles)"

                            # c) Caché cargada y SIN invalidar cuando cae SQL: no se puede saber si otro puesto retiró la huella.
                            $mLimpiar.Invoke($null, @())
                            $mReset.Invoke($null, @())
                            [void]$mCargador.Invoke($null, $pc)
                            $m3a = $mIdent.Invoke($null, @($fmd, $threshold))
                            $pCargador.SetValue($null, $null)
                            $swCaido = [System.Diagnostics.Stopwatch]::StartNew()
                            $m3b = $mIdent.Invoke($null, @($fmd, $threshold))
                            $swCaido.Stop()
                            Assert-Check "SQL caído (base OFFLINE, caché biométrica cargada): sin poder comprobar la versión señala DatosNoDisponibles y no identifica a ciegas" ($m3a.Exitoso -and (-not $m3b.Exitoso) -and $m3b.DatosNoDisponibles -and ($swCaido.ElapsedMilliseconds -lt 10000)) "Antes: Exitoso=$($m3a.Exitoso); con SQL caído: Exitoso=$($m3b.Exitoso), DatosNoDisponibles=$($m3b.DatosNoDisponibles), $($swCaido.ElapsedMilliseconds) ms"
                        } finally {
                            $pCadena.SetValue($null, $null)
                            $pCargador.SetValue($null, $null)
                            $pComparador.SetValue($null, $null)
                            $mLimpiar.Invoke($null, @())
                        }
                    } else {
                        Assert-Check "SQL caído con caché biométrica vacía/invalidada" $false "No se pudo compilar BiometricCache.cs"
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

    # Pantalla de recepción (#58): rechazos del día (manual + huella #61), día del gimnasio y sesión.
    $actividadPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\ActividadAcceso.cs"
    $panelAccesoPath = Join-Path $RepoRoot "Sistema_Gimnasio\SistemaAcceso.Panel.cs"
    $vigilanteLectorText = Get-Content -LiteralPath (Join-Path $RepoRoot "BiometricApp\BiometricApp\BiometricApp\VigilanteLector.cs") -Raw -Encoding UTF8
    $actividadText = Get-Content -LiteralPath $actividadPath -Raw -Encoding UTF8
    $panelAccesoText = Get-Content -LiteralPath $panelAccesoPath -Raw -Encoding UTF8
    Assert-Check "Actividad: rechazos manual y por huella" ($actividadText -match 'operacion IN \(@Operacion, @OperacionHuella\)' -and $actividadText -match 'OperacionRechazoHuella\s*=\s*"ACCESO_RECHAZO_HUELLA"' -and $actividadText -notmatch 'OperacionAuditoria\.AccesoRechazoHuella') "ObtenerIntentosDenegados lee ASISTENCIA_MANUAL y ACCESO_RECHAZO_HUELLA con constante local"
    Assert-Check "Actividad: día del gimnasio y tope de filas" ($actividadText -match 'ResolverZonaHoraria' -and $actividadText -match 'Math\.Min\(maximo, MaximoFilas\)') "Usa ZonaHorariaGimnasio y acota el máximo"
    $cuerpoValidarSinRenovar = [regex]::Match($autorizacionText, 'public\s+static\s+OperadorAutenticado\s+ValidarSinRenovar\s*\([\s\S]*?\n        \}\r?\n').Value
    Assert-Check "Sesión: ValidarSinRenovar verifica la vigencia en el servidor y no cuenta como actividad" (($cuerpoValidarSinRenovar.Length -gt 0) -and ($cuerpoValidarSinRenovar -match 'SesionOperador\.VerificarVigenciaServidor\s*\(\s*null\s*,\s*generacion\s*\)') -and (-not ($cuerpoValidarSinRenovar -match 'RegistrarActividad'))) "Huella y refrescos detectan la revocación del servidor sin renovar el reloj de inactividad"
    Assert-Check "Sesión: la revocación detectada sin renovar se audita con el motivo real, no como inactividad de 10 minutos" ($autorizacionText -match 'RegistrarBloqueoInactividadSeguro\s*\(\s*actual\s*,\s*motivo\s*\)' -and $autorizacionText -match 'RegistrarBloqueoInactividadSeguro\s*\(\s*actual\s*,\s*motivoFin\s*\)' -and $autorizacionText -notmatch 'RegistrarBloqueoInactividadSeguro\s*\(\s*actual\s*\)') "CerrarSesionRevocadaEnServidor pasa SesionOperador.MotivoFinSesion a la auditoría"
    Assert-Check "Panel: tras el alta de socio (finally) se reanuda la verificación y el indicador distingue lector en pausa" ($panelAccesoText -match 'finally\s*\{[\s\S]{0,300}ReanudarVerificacionRecepcion\s*\(\s*\)' -and $panelAccesoText -match 'FingerprintManager\.Instance\.IniciarVerificacion\s*\(\s*\)' -and $panelAccesoText -match 'Lector en pausa') "El enrolamiento deja el lector detenido: la recepción lo reanuda aunque el alta se cancele o falle"
    $cuerpoCatalogo = [regex]::Match($panelAccesoText, 'private\s+void\s+CargarCatalogoSocios\s*\(\s*\)[\s\S]*?\n        \}\r?\n').Value
    Assert-Check "Panel: un fallo de la carga del catálogo se avisa en la búsqueda y no invalida ninguna lectura de acceso" (($cuerpoCatalogo.Length -gt 0) -and ($cuerpoCatalogo -match 'MostrarErrorBusqueda\s*\(') -and (-not ($cuerpoCatalogo -match 'MostrarErrorEntrada')) -and (-not ($cuerpoCatalogo -match '_coordinadorSolicitudes\.Iniciar'))) "El error vive en el popup de búsqueda; la tarjeta de última lectura y el token de solicitud no se tocan"
    Assert-Check "Panel: el indicador exige captura activa (EstaCapturando) y el reloj reintenta IniciarVerificacion con retroceso" ($panelAccesoText -match 'FingerprintManager\.Instance\.EstaCapturando' -and $panelAccesoText -match 'VigilarLector\s*\(\s*\)' -and $vigilanteLectorText -match '_espera\s*=\s*Math\.Min\(_espera\s*\*\s*2,\s*EsperaMaxima\)' -and $vigilanteLectorText -match 'lector\.IniciarVerificacion\(\)' -and $panelAccesoText -match '_vigilante\.Tic\(verificador\s*!=\s*null\)' -and $vigilanteLectorText -match '!lector\.Reservado' -and $panelAccesoText -match '_vigilante\.Detener\(\)') "Un CaptureAsync fallido tras cancelar el alta deja «Lector en pausa» y se recupera solo"
    Assert-Check "Política: RegistrarPorHuella valida sin renovar la actividad del operador (TryExigir con renovarSesion = false)" ($asistenciaText -match 'TryExigir\s*\([^;]*OrigenAsistencia\.Huella[^;]*,\s*false\s*\)' -and $asistenciaText -match 'Autorizacion\.ValidarSinRenovar\s*\(\s*permiso\s*,\s*contexto\s*,\s*sesionEsperada\s*\)') "La lectura automática no reinicia los 10 minutos de inactividad"
    Assert-Check "Panel: sin consulta sin sesión y sin pérdida de refrescos" ($panelAccesoText -match '!SesionOperador\.EstaAutenticado' -and $panelAccesoText -match '_refrescoPendiente') "RefrescarActividad exige sesión y repite el refresco pendiente"
    Assert-Check "Panel: rechazos de sesión solo de socios identificados" ($panelAccesoText -match 'decision\.IdMiembro\.HasValue && resultado\.Origen == OrigenAsistencia\.Huella') "No se registran lecturas «No identificado» como entradas del día"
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
