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
$passedChecks = 0
$failedChecks = 0

Write-Host "=================================================================" -ForegroundColor Cyan
Write-Host " Pruebas Automatizadas: Operadores, Permisos y Auditoría (#10)" -ForegroundColor Cyan
Write-Host " Repository Root: $RepoRoot" -ForegroundColor Cyan
Write-Host "=================================================================" -ForegroundColor Cyan

function Assert-Check {
    param(
        [string]$Name,
        [bool]$Success,
        [string]$Message
    )
    if ($Success) {
        $script:passedChecks++
        Write-Host "[PASS] $($Name): $Message" -ForegroundColor Green
    } else {
        Write-Host "[FAIL] $($Name): $Message" -ForegroundColor Red
        $script:failedChecks++
    }
}

# ---------------------------------------------------------
# 1. Validación estática de SQL, migración 002, privilegios mínimos y guardrails
# ---------------------------------------------------------
try {
Write-Host "`n--- Sección 1: Migración 002, Esquema SQL, Mínimos Privilegios y Guardrails ---" -ForegroundColor Yellow

$schemaPath = Join-Path $RepoRoot "database\SistemaGimnasio.sql"
$migrationPath = Join-Path $RepoRoot "database\migrations\002_operadores_auditoria.sql"
$leastPrivPath = Join-Path $RepoRoot "scripts\Configure-SqlLeastPrivilege.sql"
$bootstrapPath = Join-Path $RepoRoot "scripts\Initialize-FirstAdmin.ps1"
$docSecPath = Join-Path $RepoRoot "Docs\OPERADORES_SEGURIDAD.md"

foreach ($fileInfo in @(
    @{ Label = "database/SistemaGimnasio.sql"; Path = $schemaPath },
    @{ Label = "database/migrations/002_operadores_auditoria.sql"; Path = $migrationPath },
    @{ Label = "scripts/Configure-SqlLeastPrivilege.sql"; Path = $leastPrivPath },
    @{ Label = "scripts/Initialize-FirstAdmin.ps1"; Path = $bootstrapPath },
    @{ Label = "Docs/OPERADORES_SEGURIDAD.md"; Path = $docSecPath }
)) {
    $exists = Test-Path -LiteralPath $fileInfo.Path
    Assert-Check "Existe $($fileInfo.Label)" $exists $(if ($exists) { "Archivo presente" } else { "Archivo faltante" })
    if ($exists) {
        $bytes = [System.IO.File]::ReadAllBytes($fileInfo.Path)
        $hasNul = $bytes -contains 0
        Assert-Check "Sin bytes NUL ($($fileInfo.Label))" (-not $hasNul) $(if (-not $hasNul) { "Codificación portable sin NUL" } else { "Contiene bytes NUL" })
        $utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
        $utf8Ok = $true
        try { [void]$utf8Strict.GetString($bytes) } catch { $utf8Ok = $false }
        Assert-Check "UTF-8 estricto ($($fileInfo.Label))" $utf8Ok $(if ($utf8Ok) { "UTF-8 válido" } else { "Secuencia UTF-8 inválida" })
    }
}

$schemaText = Get-Content -LiteralPath $schemaPath -Raw
$migrationText = Get-Content -LiteralPath $migrationPath -Raw
$leastPrivText = Get-Content -LiteralPath $leastPrivPath -Raw
$bootstrapText = Get-Content -LiteralPath $bootstrapPath -Raw
$docSecText = Get-Content -LiteralPath $docSecPath -Raw

Assert-Check "Migración 002 transaccional, idempotente y con PBKDF2 >= 600k" (
    ($migrationText -match 'SET\s+XACT_ABORT\s+ON') -and
    ($migrationText -match 'BEGIN\s+TRANSACTION') -and
    ($migrationText -match 'ROLLBACK\s+TRANSACTION') -and
    ($migrationText -match 'OBJECT_ID\s*\(\s*N''dbo\.Operadores''') -and
    ($migrationText -match 'OBJECT_ID\s*\(\s*N''dbo\.AuditoriaOperaciones''') -and
    ($migrationText -match 'OBJECT_ID\s*\(\s*N''dbo\.AuditoriaArchivoTrimestral''') -and
    ($migrationText -match 'OBJECT_ID\s*\(\s*N''dbo\.ExcepcionesAcceso''') -and
    ($migrationText -match 'claveIteraciones\s*>=\s*600000')
) "Migración 002 atómica, idempotente, con auditoría append-only y >= 600,000 iteraciones"

Assert-Check "Issue #30 #3: Migración 002 evita Msg 207 con SQL dinámico y rellena hastaAuditoriaId sin desmarcar revisiones previas" (
    (-not ($migrationText -match 'DF_AuditoriaArchivoTrimestral_HastaId\s+DEFAULT\s*\(\s*0\s*\)')) -and
    ($migrationText -match 'ADD\s+hastaAuditoriaId\s+BIGINT\s+NULL') -and
    ($migrationText -match 'EXEC\s+sp_executesql[\s\S]*?MAX\s*\(\s*o\.id\s*\)[\s\S]*?o\.fechaUtc\s*<=\s*a\.archivadoUtc') -and
    ($migrationText -match 'EXEC\s+sp_executesql[\s\S]*?ALTER\s+COLUMN\s+hastaAuditoriaId\s+BIGINT\s+NOT\s+NULL') -and
    ($migrationText -match 'EXEC\s+sp_executesql[\s\S]*?CK_AuditoriaArchivoTrimestral_HastaIdNoNegativo[\s\S]*?CHECK\s*\(\s*hastaAuditoriaId\s*>=\s*0\s*\)') -and
    ($migrationText -match 'EXEC\s+sp_executesql[\s\S]*?CREATE\s+INDEX\s+IX_AuditoriaArchivoTrimestral_Trimestre_HastaId')
) "Migración 002 agrega hastaAuditoriaId en SQL dinámico (sin Msg 207/1911) y rellena filas existentes con MAX(o.id) donde fechaUtc <= archivadoUtc"

Assert-Check "Bloqueante #8: FK_ExcepcionesAcceso_Miembro usa ON DELETE SET NULL" (
    ($migrationText -match 'FK_ExcepcionesAcceso_Miembro[\s\S]*?ON\s+DELETE\s+SET\s+NULL') -and
    ($schemaText -match 'FK_ExcepcionesAcceso_Miembro[\s\S]*?ON\s+DELETE\s+SET\s+NULL') -and
    (-not ($schemaText -match 'FK_ExcepcionesAcceso_Miembro[\s\S]{0,160}ON\s+DELETE\s+NO\s+ACTION'))
) "FK_ExcepcionesAcceso_Miembro permite eliminar socios poniendo miembroId = NULL sin perder la excepción"

Assert-Check "Sin admin ni credenciales por defecto en SQL" (
    (-not ($migrationText -match 'INSERT\s+INTO\s+(dbo\.)?Operadores')) -and
    (-not ($schemaText -match 'INSERT\s+INTO\s+(dbo\.)?Operadores'))
) "Ni la migración 002 ni SistemaGimnasio.sql insertan cuentas admin por defecto"

Assert-Check "Auditoría append-only: sin UPDATE ni DELETE sobre dbo.AuditoriaOperaciones" (
    (-not ($migrationText -match '(UPDATE|DELETE\s+FROM)\s+(dbo\.)?AuditoriaOperaciones')) -and
    (-not ($schemaText -match '(UPDATE|DELETE\s+FROM)\s+(dbo\.)?AuditoriaOperaciones'))
) "Retención trimestral append-only en dbo.AuditoriaArchivoTrimestral"

$leastPrivNoComments = [System.Text.RegularExpressions.Regex]::Replace(
    [System.Text.RegularExpressions.Regex]::Replace($leastPrivText, '/\*[\s\S]*?\*/', ''),
    '--[^\r\n]*',
    ''
)
$denyDbMatches = [System.Text.RegularExpressions.Regex]::Matches(
    $leastPrivNoComments,
    '(?is)\bDENY\b(?<perms>[^;]+?)\bTO\b'
)
$tieneDenyPeligrosoEnBd = $false
foreach ($m in $denyDbMatches) {
    $permsPart = $m.Groups['perms'].Value
    # Solo inspeccionar DENYs a nivel de base de datos (sin cláusula ON <objeto>)
    if ($permsPart -notmatch '(?i)\bON\b') {
        if ($permsPart -match '(?i)\b(CONTROL|CONNECT|SELECT|INSERT)\b') {
            $tieneDenyPeligrosoEnBd = $true
        }
    }
}

Assert-Check "Script Configure-SqlLeastPrivilege.sql deniega UPDATE/DELETE en auditoría, usa DDL válidos y falla cerrado" (
    ($leastPrivNoComments -match '\$\(AppSqlUser\)') -and
    ($leastPrivNoComments -match 'RAISERROR') -and
    ($leastPrivNoComments -match 'DENY\s+UPDATE,\s*DELETE\s+ON\s+dbo\.AuditoriaOperaciones') -and
    ($leastPrivNoComments -match 'DENY\s+UPDATE,\s*DELETE\s+ON\s+dbo\.AuditoriaArchivoTrimestral') -and
    ($leastPrivNoComments -match 'DENY\s+DELETE\s+ON\s+dbo\.Operadores') -and
    ($leastPrivNoComments -match 'DENY\s+DELETE\s+ON\s+dbo\.Membresias') -and
    (-not ($leastPrivNoComments -match 'DENY[\s\S]{0,80}\bDROP\b')) -and
    ($leastPrivNoComments -match 'DENY\s+ALTER') -and
    ($leastPrivNoComments -match '\bCREATE\s+TABLE\b') -and
    ($leastPrivNoComments -match '\bTAKE\s+OWNERSHIP\b')
) "Login SQL dedicado sin UPDATE/DELETE en auditoría, sin DELETE en Operadores/Membresias, sin DENY DROP inválido y con revocación de roles amplios"

Assert-Check "Issue #30 #1: Configure-SqlLeastPrivilege.sql NO incluye DENY CONTROL ni DENY CONNECT a nivel de base" (
    (-not $tieneDenyPeligrosoEnBd) -and
    ($leastPrivNoComments -match 'REVOKE\s+CONTROL\s+FROM\s+\[rl_GymAppRuntime\]') -and
    ($leastPrivNoComments -match 'GRANT\s+CONNECT\s+TO')
) "El rol [rl_GymAppRuntime] no tiene DENY CONTROL/CONNECT/SELECT/INSERT a nivel de base y conserva CONNECT operativo"

$deployDocText = Get-Content -LiteralPath (Join-Path $RepoRoot "Docs\DEPLOYMENT.md") -Raw
Assert-Check "Sol r2 #2: Docs/DEPLOYMENT.md no concede db_datawriter y documenta rl_GymAppRuntime + revocación" (
    (-not ($deployDocText -match 'ALTER\s+ROLE\s+\[?db_datawriter\]?\s+ADD\s+MEMBER')) -and
    (-not ($deployDocText -match 'DENY[\s\S]{0,60}\bDROP\b')) -and
    ($deployDocText -match 'rl_GymAppRuntime') -and
    ($deployDocText -match 'ALTER\s+ROLE\s+\[?db_datawriter\]?\s+DROP\s+MEMBER') -and
    ($deployDocText -match 'Configure-SqlLeastPrivilege\.sql')
) "DEPLOYMENT.md elimina concesión de db_datawriter y documenta revocación de roles previos + rl_GymAppRuntime"

Assert-Check "Docs/OPERADORES_SEGURIDAD.md documenta mínimos privilegios y riesgo residual (incl. anti fuerza bruta por proceso)" (
    ($docSecText -match 'Configure-SqlLeastPrivilege\.sql') -and
    ($docSecText -match 'DENY UPDATE, DELETE') -and
    ($docSecText -match 'Riesgo Residual') -and
    ($docSecText -match 'ControlIntentosLogin') -and
    (-not ($docSecText -match 'DENY[\s\S]{0,60}\bDROP\b'))
) "Documentación incluye endurecimiento SQL, riesgo residual de cliente de escritorio y límite anti fuerza bruta por proceso"

# Guardrails de UI (Login, MonitorInactividad, MainWindow, LoginWindow, MiembrosView)
$appXaml = Get-Content -LiteralPath (Join-Path $RepoRoot "Sistema_Gimnasio\App.xaml") -Raw
$appCs = Get-Content -LiteralPath (Join-Path $RepoRoot "Sistema_Gimnasio\App.xaml.cs") -Raw
$mainCs = Get-Content -LiteralPath (Join-Path $RepoRoot "Sistema_Gimnasio\MainWindow.xaml.cs") -Raw
$monitorCs = Get-Content -LiteralPath (Join-Path $RepoRoot "Sistema_Gimnasio\Seguridad\MonitorInactividad.cs") -Raw
$loginCs = Get-Content -LiteralPath (Join-Path $RepoRoot "Sistema_Gimnasio\LoginWindow.xaml.cs") -Raw
$miembrosViewCs = Get-Content -LiteralPath (Join-Path $RepoRoot "Sistema_Gimnasio\MiembrosView.xaml.cs") -Raw
$pagoButCs = Get-Content -LiteralPath (Join-Path $RepoRoot "Sistema_Gimnasio\PagoButWindow.xaml.cs") -Raw

Assert-Check "Login antes de MainWindow y mensaje claro ante BD no migrada" (
    (-not ($appXaml -match 'StartupUri\s*=\s*"MainWindow\.xaml"')) -and
    ($appCs -match 'new\s+LoginWindow\s*\(') -and
    ($loginCs -match 'catch\s*\(\s*EsquemaNoMigradoException')
) "App exige LoginWindow antes de MainWindow y LoginWindow informa claramente si falta migración 002"

$registroFormsCsPath = Join-Path $RepoRoot "Sistema_Gimnasio\Seguridad\RegistroFormulariosAbiertos.cs"
$registroFormsCs = if (Test-Path -LiteralPath $registroFormsCsPath) { Get-Content -LiteralPath $registroFormsCsPath -Raw } else { "" }
$formAgregarCs = Get-Content -LiteralPath (Join-Path $RepoRoot "Sistema_Gimnasio\FormAgregar.cs") -Raw
$formEditarCs = Get-Content -LiteralPath (Join-Path $RepoRoot "Sistema_Gimnasio\FormEditar.cs") -Raw
$visitasViewCs = Get-Content -LiteralPath (Join-Path $RepoRoot "Sistema_Gimnasio\VisitasView.xaml.cs") -Raw

Assert-Check "Bloqueante #3, Sol r2 #3 e Issue #30 #2 (UI): MonitorInactividad no renueva sesión vencida, oculta/cierra ShowDialog() y difiere login" (
    ($monitorCs -match 'if\s*\(\s*!SesionOperador\.RegistrarActividad') -and
    ($mainCs -match 'CerrarVentanasSecundariasAbiertas') -and
    ($mainCs -match 'Application\.Current\.Windows') -and
    ($mainCs -match 'Dispatcher\.BeginInvoke\s*\(') -and
    (Test-Path -LiteralPath $registroFormsCsPath) -and
    ($registroFormsCs -match 'formulario\.Visible\s*=\s*false') -and
    ($registroFormsCs -match 'formulario\.Hide\s*\(') -and
    ($mainCs -match 'RegistroFormulariosAbiertos\.CerrarTodos\s*\(') -and
    ($formAgregarCs -match 'RegistroFormulariosAbiertos\.Registrar\s*\(') -and
    ($formEditarCs -match 'RegistroFormulariosAbiertos\.Registrar\s*\(')
) "MonitorInactividad dispara bloqueo si ya venció; RegistroFormulariosAbiertos oculta/cierra diálogos ShowDialog() y MainWindow difiere LoginWindow con BeginInvoke"

Assert-Check "Sol r2 #4 y #5 (UI): VisitasView conserva formulario ante fallo SQL en autorización y MiembrosView protege ActualizarEstados" (
    ($visitasViewCs -match 'catch\s*\(\s*Exception\s+ex\s*\)') -and
    ($miembrosViewCs -match 'ActualizarEstados_Click[\s\S]{0,300}Autorizacion\.Exigir\s*\(\s*PermisoOperacion\.EditarSocio')
) "VisitasView maneja errores recuperables conservando el formulario y MiembrosView exige permiso en ActualizarEstados_Click"

Assert-Check "Bloqueante #1 y #4 (UI): MiembrosView protege baja y PagoButWindow no duplica auditoría fuera de transacción" (
    ($miembrosViewCs -match 'PermisoOperacion\.EliminarSocio') -and
    (-not ($pagoButCs -match 'Auditoria\.Registrar'))
) "MiembrosView aplica EliminarSocio y PagoButWindow delega auditoría atómica a Miembro_Conexion.RegistrarPago"

# Guardrails Core: auditoría atómica (RegistrarEnTransaccion) y sin UPDATE/DELETE en Auditoria_conexion
$seguridadDir = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Seguridad"
$segCsFiles = Get-ChildItem -LiteralPath $seguridadDir -Filter "*.cs" -File
$auditoriaConnText = Get-Content -LiteralPath (Join-Path $seguridadDir "Auditoria_conexion.cs") -Raw
$opConnText = Get-Content -LiteralPath (Join-Path $seguridadDir "Operadores_conexion.cs") -Raw
$membConnText = Get-Content -LiteralPath (Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Membresias_conexion.cs") -Raw
$visConnText = Get-Content -LiteralPath (Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Visitas_conexion.cs") -Raw
$miemConnText = Get-Content -LiteralPath (Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Miembros_Conexion.cs") -Raw
$excConnText = Get-Content -LiteralPath (Join-Path $seguridadDir "ExcepcionesAcceso.cs") -Raw

Assert-Check "Auditoria_conexion append-only con corte consistente por id y exclusión de evento de archivo (Sol r2 #6 / Issue #30 #4)" (
    (-not ($auditoriaConnText -match 'UPDATE\s+dbo\.Auditoria')) -and
    (-not ($auditoriaConnText -match 'DELETE\s+FROM\s+dbo\.Auditoria')) -and
    ($auditoriaConnText -match 'INSERT\s+INTO\s+dbo\.AuditoriaArchivoTrimestral') -and
    ($auditoriaConnText -match 'o\.id\s*<=\s*a\.hastaAuditoriaId') -and
    (-not ($auditoriaConnText -match 'o\.fechaUtc\s*<=\s*a\.archivadoUtc')) -and
    (-not ($auditoriaConnText -match 'fechaUtc\s*<=\s*@ArchivadoUtc')) -and
    ($auditoriaConnText -match "WHERE\s+o\.operacion\s*<>\s*N'AUDITORIA_ARCHIVAR_TRIMESTRE'") -and
    ($auditoriaConnText -match "o\.operacion\s*<>\s*N'AUDITORIA_ARCHIVAR_TRIMESTRE'\s+AND\s+a\.archivadoUtc\s+IS\s+NULL") -and
    ($auditoriaConnText -match "AND\s+id\s*>\s*@UltimoIdArchivado[\s\S]{0,120}AND\s+operacion\s*<>\s*N'AUDITORIA_ARCHIVAR_TRIMESTRE'") -and
    ($migrationText -match 'hastaAuditoriaId\s+BIGINT\s+NOT\s+NULL') -and
    ($schemaText -match 'hastaAuditoriaId\s+BIGINT\s+NOT\s+NULL') -and
    (-not ($schemaText -match 'UQ_AuditoriaArchivoTrimestral_Trimestre'))
) "Auditoria_conexion usa corte consistente solo por id (sin filtrar fechaUtc <= archivadoUtc) y excluye AUDITORIA_ARCHIVAR_TRIMESTRE de pendientes en resumen y selección"

Assert-Check "Sol r2 #5 (SQL): ActualizarEstadosMasivo audita atómicamente operador y filas afectadas" (
    ($miemConnText -match 'ActualizarEstadosMasivo[\s\S]*?BeginTransaction\s*\([\s\S]*?SocioActualizarEstadosMasivo[\s\S]*?FilasActualizadas[\s\S]*?Auditoria\.RegistrarEnTransaccion')
) "Miembro_Conexion.ActualizarEstadosMasivo exige permiso y persiste auditoría con operador y filas en la misma SqlTransaction"

Assert-Check "Bloqueante #4: auditoría atómica en la misma transacción en todos los repositorios SQL" (
    ($membConnText -match 'Auditoria\.RegistrarEnTransaccion') -and
    ($visConnText -match 'Auditoria\.RegistrarEnTransaccion') -and
    ($miemConnText -match 'Auditoria\.RegistrarEnTransaccion') -and
    ($excConnText -match 'Auditoria\.RegistrarEnTransaccion') -and
    ($opConnText -match 'Auditoria\.RegistrarEnTransaccion')
) "Planes, visitas, socios/pagos, excepciones y operadores persisten auditoría en la misma SqlTransaction"

Assert-Check "Bloqueante #5 (SQL): protección concurrente del último admin con Serializable + UPDLOCK, HOLDLOCK" (
    ($opConnText -match 'IsolationLevel\.Serializable') -and
    ($opConnText -match 'UPDLOCK,\s*HOLDLOCK')
) "Operadores_conexion serializa la comprobación de último admin activo en SQL Server"

# Validación de sintaxis PowerShell y modo -WhatIf del bootstrap de primer admin
$parseErrors = $null
$astElementos = $null
[void][System.Management.Automation.Language.Parser]::ParseFile($bootstrapPath, [ref]$astElementos, [ref]$parseErrors)
Assert-Check "Sintaxis PowerShell válida en Initialize-FirstAdmin.ps1" ($parseErrors.Count -eq 0) `
    $(if ($parseErrors.Count -eq 0) { "AST sin errores de sintaxis" } else { "Errores AST: $($parseErrors -join '; ')" })

Assert-Check "Bootstrap solicita credencial interactiva con AsSecureString y 600,000 iteraciones" (
    ($bootstrapText -match 'Read-Host[\s\S]*?-AsSecureString') -and
    ($bootstrapText -match 'SupportsShouldProcess\s*=\s*\$true') -and
    ($bootstrapText -match 'PBKDF2-SHA256') -and
    ($bootstrapText -match '600000')
) "Initialize-FirstAdmin.ps1 usa Read-Host -AsSecureString, PBKDF2-SHA256 600k y SupportsShouldProcess"

$whatIfProc = Start-Process -FilePath "powershell.exe" `
    -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$bootstrapPath`" -Usuario `"admin`" -NombreCompleto `"Admin Sintetico`" -WhatIf" `
    -Wait -PassThru -NoNewWindow
Assert-Check "Bootstrap -WhatIf completa sin tocar SQL Server" ($whatIfProc.ExitCode -eq 0) `
    $(if ($whatIfProc.ExitCode -eq 0) { "ExitCode 0 en simulación -WhatIf" } else { "ExitCode inesperado: $($whatIfProc.ExitCode)" })

# ---------------------------------------------------------
# 2. Pruebas unitarias y de seams compiladas en fresco vía csc.exe (Core completo)
# ---------------------------------------------------------
Write-Host "`n--- Sección 2: Suite Core Completa (Todos los Bloqueantes Sol r1 + Menores) ---" -ForegroundColor Yellow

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
$compiledAssembly = $null

if (-not $cscExe) {
    Assert-Check "Compilación en fresco con Roslyn csc.exe" $false "No se encontró csc.exe en Visual Studio/BuildTools ni en PATH"
} else {
    $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("SeguridadTests_" + [System.Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
    $harnessPath = Join-Path $tempDir "SeguridadTestHarness.cs"
    $tempDll = Join-Path $tempDir "SeguridadTests.dll"

    $harnessCode = @'
using System;
using System.Collections.Generic;
using System.Data.SqlClient;
using System.Linq;
using System.Reflection;
using System.Threading;
using System.Threading.Tasks;
using Gym_System.Core;
using Gym_System.Data;

namespace Gym_System.Tests
{
    internal sealed class RepositorioAuditoriaMemoria : IRepositorioAuditoria
    {
        private sealed class CorteArchivo
        {
            public string Trimestre;
            public long HastaAuditoriaId;
            public DateTime ArchivadoUtc;
            public long AdminOperadorId;
        }

        private readonly object _sync = new object();
        private long _seq = 1;
        public List<EventoAuditoria> Eventos { get; } = new List<EventoAuditoria>();
        private readonly List<CorteArchivo> _cortes = new List<CorteArchivo>();

        public long Insertar(EventoAuditoria evento)
        {
            lock (_sync)
            {
                long id = _seq++;
                evento.Id = id;
                Eventos.Add(evento);
                return id;
            }
        }

        private CorteArchivo ResolverCorte(EventoAuditoria e)
        {
            if (e.Operacion == OperacionAuditoria.AuditoriaArchivarTrimestre)
            {
                return null;
            }

            return _cortes
                .Where(c => c.Trimestre == e.Trimestre && e.Id <= c.HastaAuditoriaId)
                .OrderBy(c => c.HastaAuditoriaId)
                .FirstOrDefault();
        }

        public List<EventoAuditoria> Consultar(
            DateTime? desdeUtc,
            DateTime? hastaUtc,
            string categoria,
            string trimestre,
            bool incluirArchivados,
            int limite)
        {
            lock (_sync)
            {
                IEnumerable<EventoAuditoria> q = Eventos.Select(e =>
                {
                    CorteArchivo corte = ResolverCorte(e);
                    return new EventoAuditoria
                    {
                        Id = e.Id,
                        FechaUtc = e.FechaUtc,
                        OperadorId = e.OperadorId,
                        OperadorUsuario = e.OperadorUsuario,
                        OperadorRol = e.OperadorRol,
                        Categoria = e.Categoria,
                        Operacion = e.Operacion,
                        Entidad = e.Entidad,
                        EntidadId = e.EntidadId,
                        Motivo = e.Motivo,
                        Detalle = e.Detalle,
                        Resultado = e.Resultado,
                        Trimestre = e.Trimestre,
                        ArchivadoUtc = corte != null ? (DateTime?)corte.ArchivadoUtc : null,
                        ArchivadoPorOperadorId = corte != null ? (long?)corte.AdminOperadorId : null
                    };
                });

                if (desdeUtc.HasValue) q = q.Where(e => e.FechaUtc >= desdeUtc.Value);
                if (hastaUtc.HasValue) q = q.Where(e => e.FechaUtc < hastaUtc.Value);
                if (!string.IsNullOrWhiteSpace(categoria)) q = q.Where(e => e.Categoria == categoria);
                if (!string.IsNullOrWhiteSpace(trimestre)) q = q.Where(e => e.Trimestre == trimestre);
                if (!incluirArchivados)
                {
                    q = q.Where(e => e.Operacion != OperacionAuditoria.AuditoriaArchivarTrimestre && !e.ArchivadoUtc.HasValue);
                }
                return q.OrderByDescending(e => e.FechaUtc).ThenByDescending(e => e.Id).Take(limite).ToList();
            }
        }

        public List<ResumenTrimestreAuditoria> ObtenerResumenTrimestral()
        {
            lock (_sync)
            {
                return Eventos
                    .Where(e => e.Operacion != OperacionAuditoria.AuditoriaArchivarTrimestre)
                    .GroupBy(e => e.Trimestre)
                    .OrderByDescending(g => g.Key)
                    .Select(g =>
                    {
                        long total = g.LongCount();
                        long archivados = g.LongCount(e => ResolverCorte(e) != null);
                        DateTime? ultima = g
                            .Select(e => ResolverCorte(e))
                            .Where(c => c != null)
                            .Select(c => (DateTime?)c.ArchivadoUtc)
                            .Max();
                        return new ResumenTrimestreAuditoria
                        {
                            Trimestre = g.Key,
                            TotalEventos = total,
                            EventosPendientesArchivo = total - archivados,
                            EventosArchivados = archivados,
                            UltimaFechaArchivadoUtc = ultima
                        };
                    })
                    .ToList();
            }
        }

        public int MarcarTrimestreArchivado(string trimestre, long adminOperadorId, DateTime archivadoUtc, EventoAuditoria eventoArchivo)
        {
            lock (_sync)
            {
                long ultimoId = _cortes
                    .Where(c => c.Trimestre == trimestre)
                    .Select(c => c.HastaAuditoriaId)
                    .DefaultIfEmpty(0L)
                    .Max();

                List<EventoAuditoria> pendientes = Eventos
                    .Where(e =>
                        e.Trimestre == trimestre &&
                        e.Id > ultimoId &&
                        e.Operacion != OperacionAuditoria.AuditoriaArchivarTrimestre)
                    .ToList();

                if (pendientes.Count <= 0)
                {
                    return 0;
                }

                long maxId = pendientes.Max(e => e.Id);
                _cortes.Add(new CorteArchivo
                {
                    Trimestre = trimestre,
                    HastaAuditoriaId = maxId,
                    ArchivadoUtc = archivadoUtc,
                    AdminOperadorId = adminOperadorId
                });

                if (eventoArchivo != null)
                {
                    eventoArchivo.Id = _seq++;
                    eventoArchivo.Detalle = "Trimestre=" + trimestre + "; EventosArchivados=" + pendientes.Count + "; HastaAuditoriaId=" + maxId;
                    Eventos.Add(eventoArchivo);
                }

                return pendientes.Count;
            }
        }
    }

    internal sealed class RepositorioOperadoresMemoria : IRepositorioOperadores
    {
        private sealed class FilaOperador
        {
            public long Id;
            public string Usuario;
            public string NombreCompleto;
            public string Rol;
            public string ClaveHash;
            public string ClaveSal;
            public int ClaveIteraciones;
            public string ClaveAlgoritmo;
            public bool Activo;
            public bool RequiereCambioClave;
            public DateTime FechaCreacionUtc;
            public DateTime? FechaActualizacionUtc;
            public DateTime? UltimoAccesoUtc;
        }

        private readonly object _sync = new object();
        private long _seq = 1;
        private readonly List<FilaOperador> _filas = new List<FilaOperador>();

        public OperadorCredencialRegistro ObtenerPorUsuario(string usuarioNormalizado)
        {
            lock (_sync)
            {
                FilaOperador f = _filas.FirstOrDefault(x => x.Usuario == usuarioNormalizado);
                if (f == null) return null;
                return new OperadorCredencialRegistro(AModelo(f), f.ClaveHash, f.ClaveSal, f.ClaveIteraciones, f.ClaveAlgoritmo);
            }
        }

        public OperadorResumen ObtenerPorId(long id)
        {
            lock (_sync)
            {
                FilaOperador f = _filas.FirstOrDefault(x => x.Id == id);
                return f == null ? null : AModelo(f);
            }
        }

        public List<OperadorResumen> ListarTodos()
        {
            lock (_sync)
            {
                return _filas.Select(AModelo).ToList();
            }
        }

        public int ContarAdministradoresActivos()
        {
            lock (_sync)
            {
                return _filas.Count(x => x.Rol == RolOperador.Admin && x.Activo);
            }
        }

        public int ContarOperadoresTotales()
        {
            lock (_sync)
            {
                return _filas.Count;
            }
        }

        public long Crear(
            string usuarioNormalizado,
            string nombreCompleto,
            string rol,
            ClaveHashResultado hash,
            bool requiereCambioClave,
            long? creadoPorOperadorId,
            DateTime ahoraUtc,
            EventoAuditoria eventoAuditoria = null)
        {
            lock (_sync)
            {
                FilaOperador fila = new FilaOperador
                {
                    Id = _seq++,
                    Usuario = usuarioNormalizado,
                    NombreCompleto = nombreCompleto,
                    Rol = rol,
                    ClaveHash = hash.HashBase64,
                    ClaveSal = hash.SalBase64,
                    ClaveIteraciones = hash.Iteraciones,
                    ClaveAlgoritmo = hash.Algoritmo,
                    Activo = true,
                    RequiereCambioClave = requiereCambioClave,
                    FechaCreacionUtc = ahoraUtc
                };
                _filas.Add(fila);
                return fila.Id;
            }
        }

        public bool ActualizarPerfilConProteccionUltimoAdmin(
            long id,
            string nombreCompleto,
            string rol,
            bool activo,
            DateTime ahoraUtc,
            EventoAuditoria eventoAuditoria = null)
        {
            lock (_sync)
            {
                FilaOperador f = _filas.FirstOrDefault(x => x.Id == id);
                if (f == null) return false;

                bool eraAdminActivo = f.Activo && f.Rol == RolOperador.Admin;
                bool seguiraAdminActivo = activo && rol == RolOperador.Admin;
                if (eraAdminActivo && !seguiraAdminActivo)
                {
                    int otrosAdmins = _filas.Count(x => x.Rol == RolOperador.Admin && x.Activo && x.Id != id);
                    if (otrosAdmins < 1)
                    {
                        throw new InvalidOperationException(
                            "No se puede desactivar ni cambiar de rol al último administrador activo del sistema.");
                    }
                }

                f.NombreCompleto = nombreCompleto;
                f.Rol = rol;
                f.Activo = activo;
                f.FechaActualizacionUtc = ahoraUtc;
                return true;
            }
        }

        public bool ActualizarClave(
            long id,
            ClaveHashResultado hash,
            bool requiereCambioClave,
            DateTime ahoraUtc,
            EventoAuditoria eventoAuditoria = null)
        {
            lock (_sync)
            {
                FilaOperador f = _filas.FirstOrDefault(x => x.Id == id);
                if (f == null) return false;
                f.ClaveHash = hash.HashBase64;
                f.ClaveSal = hash.SalBase64;
                f.ClaveIteraciones = hash.Iteraciones;
                f.ClaveAlgoritmo = hash.Algoritmo;
                f.RequiereCambioClave = requiereCambioClave;
                f.FechaActualizacionUtc = ahoraUtc;
                return true;
            }
        }

        public void RegistrarUltimoAcceso(long id, DateTime ahoraUtc, EventoAuditoria eventoAuditoria = null)
        {
            lock (_sync)
            {
                FilaOperador f = _filas.FirstOrDefault(x => x.Id == id);
                if (f != null) f.UltimoAccesoUtc = ahoraUtc;
            }
        }

        private static OperadorResumen AModelo(FilaOperador f)
        {
            return new OperadorResumen(
                f.Id,
                f.Usuario,
                f.NombreCompleto,
                f.Rol,
                f.Activo,
                f.RequiereCambioClave,
                f.FechaCreacionUtc,
                f.FechaActualizacionUtc,
                f.UltimoAccesoUtc);
        }
    }

    internal sealed class RepositorioExcepcionesMemoria : IRepositorioExcepcionesAcceso
    {
        private long _seq = 1;
        public List<ExcepcionAccesoRegistro> Registros { get; } = new List<ExcepcionAccesoRegistro>();

        public long Insertar(ExcepcionAccesoRegistro registro, EventoAuditoria eventoAuditoria = null)
        {
            registro.Id = _seq++;
            Registros.Add(registro);
            return registro.Id;
        }

        public List<ExcepcionAccesoRegistro> ObtenerRecientes(int limite)
        {
            return Registros.OrderByDescending(r => r.FechaUtc).Take(limite).ToList();
        }
    }

    public sealed class RepositorioVisitasMemoria : IRepositorioVisitas
    {
        public List<Visitas_agregar> Registradas { get; } = new List<Visitas_agregar>();

        public void InsertarVisita(Visitas_agregar visita)
        {
            visita.id = Registradas.Count + 1;
            Registradas.Add(visita);
        }
    }

    public sealed class RepositorioMiembrosMemoria : IRepositorioMiembros
    {
        private long _seq = 1;
        public List<Miembros_agregar> Insertados { get; } = new List<Miembros_agregar>();
        public List<Miembros_agregar> Actualizados { get; } = new List<Miembros_agregar>();

        public void InsertarMiembro(Miembros_agregar miembro)
        {
            miembro.id = _seq++;
            Insertados.Add(miembro);
        }

        public void ActualizarMiembro(Miembros_agregar miembro)
        {
            Actualizados.Add(miembro);
        }

        public void ActualizarMiembroCampos(MiembroEdicionSolicitud solicitud)
        {
            Actualizados.Add(new Miembros_agregar { id = solicitud.IdUsuario, Nombre = solicitud.Nombre });
        }
    }

    public static class SeguridadSuiteRunner
    {
        public static List<string> EjecutarTodas()
        {
            List<string> fallos = new List<string>();
            RepositorioAuditoriaMemoria repoAudit = new RepositorioAuditoriaMemoria();
            RepositorioOperadoresMemoria repoOps = new RepositorioOperadoresMemoria();
            RepositorioExcepcionesMemoria repoExc = new RepositorioExcepcionesMemoria();
            RepositorioVisitasMemoria repoVisitas = new RepositorioVisitasMemoria();
            RepositorioMiembrosMemoria repoMiembros = new RepositorioMiembrosMemoria();
            ControlIntentosLogin controlIntentos = new ControlIntentosLogin();

            DateTime relojActual = new DateTime(2026, 8, 15, 14, 0, 0, DateTimeKind.Utc);
            SesionOperador.ConfigurarRelojUtc(() => relojActual);
            Auditoria.ConfigurarRepositorio(repoAudit);
            Autorizacion.ConfigurarValidadorOperador(id => repoOps.ObtenerPorId(id));
            SesionOperador.Cerrar();

            string claveAdmin = "AdminSintetico#2026!";
            string claveRecep = "RecepSintetico#2026!";
            const string connNoSql = "Server=127.0.0.1,1;Database=NoDebeAbrirSql;Integrated Security=True;Connection Timeout=1;";

            try
            {
                // --- Bloqueante #2 y Sol r2 #1: Identidades, sesiones y repositorios Core no falsificables ni eludibles externamente ---
                if (typeof(OperadorAutenticado).GetConstructors(BindingFlags.Public | BindingFlags.Instance).Length != 0)
                {
                    fallos.Add("Bloqueante #2: OperadorAutenticado todavía expone un constructor público.");
                }
                if (typeof(SesionOperador).GetMethod("Iniciar", BindingFlags.Public | BindingFlags.Static) != null ||
                    typeof(SesionOperador).GetMethod("UsarContextoTemporal", BindingFlags.Public | BindingFlags.Static) != null)
                {
                    fallos.Add("Bloqueante #2: SesionOperador todavía expone Iniciar o UsarContextoTemporal como públicos.");
                }
                if (typeof(Operadores_conexion).IsPublic || typeof(IRepositorioOperadores).IsPublic ||
                    typeof(Auditoria_conexion).IsPublic || typeof(IRepositorioAuditoria).IsPublic ||
                    typeof(ExcepcionesAcceso_conexion).IsPublic || typeof(IRepositorioExcepcionesAcceso).IsPublic)
                {
                    fallos.Add("Sol r2 #1: algún repositorio SQL de seguridad sigue siendo public en lugar de internal.");
                }
                ConstructorInfo[] ctorsOps = typeof(ServicioOperadores).GetConstructors(BindingFlags.Public | BindingFlags.Instance);
                if (ctorsOps.Length != 1 || ctorsOps[0].GetParameters().Length != 0)
                {
                    fallos.Add("Sol r2 #1: ServicioOperadores todavía expone constructor público con repositorio inyectado.");
                }
                ConstructorInfo[] ctorsExc = typeof(ServicioExcepcionesAcceso).GetConstructors(BindingFlags.Public | BindingFlags.Instance);
                if (ctorsExc.Length != 1 || ctorsExc[0].GetParameters().Length != 0)
                {
                    fallos.Add("Sol r2 #1: ServicioExcepcionesAcceso todavía expone constructor público con repositorio inyectado.");
                }
                if (typeof(Auditoria).GetMethod("ConfigurarRepositorio", BindingFlags.Public | BindingFlags.Static) != null)
                {
                    fallos.Add("Sol r2 #1: Auditoria.ConfigurarRepositorio todavía es público.");
                }

                // --- Menor: PBKDF2-HMAC-SHA256 con 600,000 iteraciones (OWASP) ---
                int iterPorDefecto = ClaveHasher.IteracionesPorDefecto;
                int iterMinimas = ClaveHasher.IteracionesMinimas;
                if (iterPorDefecto < 600000 || iterMinimas < 600000)
                {
                    fallos.Add("Menor PBKDF2: las iteraciones por defecto/mínimas deben ser >= 600,000.");
                }
                AssertLanza<ArgumentOutOfRangeException>(fallos, "PBKDF2 rechaza < 600,000 iteraciones", () =>
                    ClaveHasher.GenerarHash(claveAdmin, 100000));

                ClaveHashResultado hAdmin = ClaveHasher.GenerarHash(claveAdmin);
                ClaveHashResultado hAdmin2 = ClaveHasher.GenerarHash(claveAdmin);
                if (hAdmin.HashBase64 == hAdmin2.HashBase64 || hAdmin.SalBase64 == hAdmin2.SalBase64 || hAdmin.Iteraciones != 600000)
                {
                    fallos.Add("ClaveHasher 600k no generó sales únicas o iteraciones esperadas.");
                }
                if (!ClaveHasher.Verificar(claveAdmin, hAdmin.HashBase64, hAdmin.SalBase64, hAdmin.Iteraciones, hAdmin.Algoritmo))
                {
                    fallos.Add("ClaveHasher.Verificar rechazó una contraseña válida de 600k.");
                }
                if (ClaveHasher.Verificar("ClaveIncorrecta#999", hAdmin.HashBase64, hAdmin.SalBase64, hAdmin.Iteraciones, hAdmin.Algoritmo))
                {
                    fallos.Add("ClaveHasher.Verificar aceptó una contraseña incorrecta.");
                }

                long adminId = repoOps.Crear("admin.demo", "Admin Sintetico", RolOperador.Admin, hAdmin, false, null, relojActual);
                ServicioOperadores servicioOps = new ServicioOperadores(repoOps, controlIntentos);
                ServicioExcepcionesAcceso servicioExc = new ServicioExcepcionesAcceso(repoExc);
                VisitasCobroServicio servicioVisitas = new VisitasCobroServicio(repoVisitas);
                MiembrosRegistroServicio servicioMiembros = new MiembrosRegistroServicio(repoMiembros, () => relojActual);
                Membresias_conexion connPlanes = new Membresias_conexion(connNoSql);
                Visitas_conexion connVisitas = new Visitas_conexion(connNoSql);
                Miembro_Conexion connMiembros = new Miembro_Conexion(connNoSql);
                Pagos_conexion connPagos = new Pagos_conexion(connNoSql);

                // --- Bloqueante #1 y Sol r2 #1/#5 (Sin sesión): TODAS las operaciones reales en Core fallan cerradas antes de SQL ---
                Operadores_conexion connOpsSql = new Operadores_conexion(connNoSql);
                Auditoria_conexion connAuditSql = new Auditoria_conexion(connNoSql);
                ExcepcionesAcceso_conexion connExcSql = new ExcepcionesAcceso_conexion(connNoSql);

                AssertLanza<AutorizacionException>(fallos, "Sin sesión bloquea Miembro_Conexion.ObtenerMiembros", () => connMiembros.ObtenerMiembros());
                AssertLanza<AutorizacionException>(fallos, "Sin sesión bloquea Miembro_Conexion.EliminarUsuario", () => connMiembros.EliminarUsuario(1));
                AssertLanza<AutorizacionException>(fallos, "Sin sesión bloquea HuellaMiembro_conexion.Guardar (#81)", () => new HuellaMiembro_conexion(connNoSql).Guardar(1, "PLANTILLA_SINTETICA", null, 1));
                AssertLanza<AutorizacionException>(fallos, "Sin sesión bloquea HuellaMiembro_conexion.Quitar (#11)", () => new HuellaMiembro_conexion(connNoSql).Quitar(1, "MARCA"));
                AssertLanza<AutorizacionException>(fallos, "Sin sesión bloquea HuellaMiembro_conexion.ObtenerMarca (#81)", () => new HuellaMiembro_conexion(connNoSql).ObtenerMarca(1));
                AssertLanza<AutorizacionException>(fallos, "Sin sesión bloquea Miembro_Conexion.ActualizarEstadosMasivo (Sol r2 #5)", () => connMiembros.ActualizarEstadosMasivo(relojActual));
                AssertLanza<AutorizacionException>(fallos, "Sin sesión bloquea Miembro_Conexion.RegistrarPago", () => connMiembros.RegistrarPago(1, 1));
                AssertLanza<AutorizacionException>(fallos, "Sin sesión bloquea Miembro_Conexion.RegistrarPagoHistorial", () => connMiembros.RegistrarPagoHistorial(1, relojActual, 500m));
                AssertLanza<AutorizacionException>(fallos, "Sin sesión bloquea Pagos_conexion.ObtenerTotal", () => connPagos.ObtenerTotal());
                AssertLanza<AutorizacionException>(fallos, "Sin sesión bloquea Membresias_conexion.InsertarMembresia", () => connPlanes.InsertarMembresia(new Membresias_agregar(0, "Plan", 1, 500m, "Meses")));
                AssertLanza<AutorizacionException>(fallos, "Sin sesión bloquea Visitas_conexion.InsertarVisita", () => connVisitas.InsertarVisita(new Visitas_agregar(0, "Visitante", relojActual, 50m)));
                AssertLanza<AutorizacionException>(fallos, "Sin sesión bloquea ServicioMiembros.RegistrarAlta", () => servicioMiembros.RegistrarAlta("Socio X", "5551234567", "Calle 1", "25"));
                AssertLanza<AutorizacionException>(fallos, "Sol r2 #1: Sin sesión bloquea Operadores_conexion.ActualizarClave", () => connOpsSql.ActualizarClave(adminId, hAdmin, true, relojActual, null));
                AssertLanza<AutorizacionException>(fallos, "Sol r2 #1: Sin sesión bloquea Auditoria_conexion.Consultar", () => connAuditSql.Consultar(null, null, null, null, true, 10));
                AssertLanza<AutorizacionException>(fallos, "Sol r2 #1: Sin sesión bloquea ExcepcionesAcceso_conexion.Insertar", () => connExcSql.Insertar(new ExcepcionAccesoRegistro(), null));

                // --- Bloqueante #6: Login fallido de cuenta inexistente NO guarda el usuario tecleado (ni contraseña pegada por error) ---
                string textoPegadoEnUsuario = "MiClavePegadaPorError#2026!";
                ResultadoAutenticacion falloDesconocido = servicioOps.Autenticar(textoPegadoEnUsuario, "otra-clave", relojActual);
                if (falloDesconocido.Exito)
                {
                    fallos.Add("Login inexistente no fue rechazado.");
                }
                if (repoAudit.Eventos.Any(e =>
                    (e.OperadorUsuario ?? string.Empty).IndexOf(textoPegadoEnUsuario, StringComparison.OrdinalIgnoreCase) >= 0 ||
                    (e.Detalle ?? string.Empty).IndexOf(textoPegadoEnUsuario, StringComparison.OrdinalIgnoreCase) >= 0))
                {
                    fallos.Add("Bloqueante #6: el texto tecleado en Usuario para cuenta inexistente se persistió en auditoría.");
                }
                if (!repoAudit.Eventos.Any(e => e.Operacion == OperacionAuditoria.SesionLogin && e.OperadorUsuario == "desconocido"))
                {
                    fallos.Add("Bloqueante #6: el intento fallido de cuenta inexistente no registró operadorUsuario='desconocido'.");
                }

                // --- Menor: Anti fuerza bruta con bloqueo progresivo y reinicio tras éxito ---
                for (int i = 0; i < 3; i++)
                {
                    ResultadoAutenticacion r = servicioOps.Autenticar("admin.demo", "Incorrecta#" + i, relojActual);
                    if (r.Exito)
                    {
                        fallos.Add("Login fallido de fuerza bruta devolvió éxito.");
                    }
                }
                // El 4o intento inmediato debe bloquearse por límite de intentos incluso con la contraseña correcta
                ResultadoAutenticacion bloqueado = servicioOps.Autenticar("admin.demo", claveAdmin, relojActual.AddSeconds(1));
                if (bloqueado.Exito || !bloqueado.BloqueadoPorIntentos)
                {
                    fallos.Add("Menor fuerza bruta: no bloqueó el 4o intento inmediato tras 3 fallos consecutivos.");
                }
                // Tras vencer los 5 segundos de espera, el login correcto pasa y reinicia el contador
                relojActual = relojActual.AddSeconds(6);
                ResultadoAutenticacion okAdmin = servicioOps.Autenticar("admin.demo", claveAdmin, relojActual);
                if (!okAdmin.Exito || SesionOperador.Actual == null || SesionOperador.Actual.Id != adminId)
                {
                    fallos.Add("Login admin falló tras vencer espera anti fuerza bruta.");
                }

                // --- Bloqueante #7: ValidarMembresiaParaAlta (#23) conservada junto a autorización ---
                AssertLanza<ArgumentException>(fallos, "Bloqueante #7: InsertarMembresia rechaza 499.995", () =>
                    connPlanes.InsertarMembresia(new Membresias_agregar(0, "Plan 3 dec", 1, 499.995m, "Meses")));
                AssertLanza<ArgumentException>(fallos, "Bloqueante #7: InsertarMembresia rechaza -499.995", () =>
                    connPlanes.InsertarMembresia(new Membresias_agregar(0, "Plan neg 3 dec", 1, -499.995m, "Meses")));
                AssertLanza<ArgumentException>(fallos, "Bloqueante #7: InsertarMembresia rechaza nombre de 101 chars", () =>
                    connPlanes.InsertarMembresia(new Membresias_agregar(0, new string('N', 101), 1, 500m, "Meses")));
                AssertLanza<ArgumentException>(fallos, "#78: InsertarMembresia rechaza un precio negativo", () =>
                    connPlanes.InsertarMembresia(new Membresias_agregar(0, "Ajuste Negativo", 1, -10.50m, "Meses")));
                Membresias_agregar planCortesia = new Membresias_agregar(0, "Cortesía", 1, 0m, "Meses");
                Membresias_conexion.ValidarMembresiaParaAlta(planCortesia);
                if (planCortesia.Precio != 0m || planCortesia.Nombre != "Cortesía")
                {
                    fallos.Add("Bloqueante #7: ValidarMembresiaParaAlta mutó el DTO válido de cortesía.");
                }

                // Crear segundo admin y cuenta de recepción
                OperadorResumen admin2 = servicioOps.CrearOperador("admin.dos", "Admin Dos", RolOperador.Admin, claveAdmin, false, relojActual);
                OperadorResumen cuentaRecep = servicioOps.CrearOperador("recep.demo", "Recepcion Turno A", RolOperador.Recepcion, claveRecep, false, relojActual);

                // --- Bloqueante #5 (Concurrencia): Dos admins intentando degradarse a la vez NUNCA dejan 0 admins ---
                int exitosDegradacion = 0;
                int rechazosUltimoAdmin = 0;
                Barrier barrera = new Barrier(2);
                Task t1 = Task.Run(() =>
                {
                    barrera.SignalAndWait();
                    try
                    {
                        repoOps.ActualizarPerfilConProteccionUltimoAdmin(adminId, "Admin Sintetico", RolOperador.Recepcion, true, relojActual);
                        Interlocked.Increment(ref exitosDegradacion);
                    }
                    catch (InvalidOperationException)
                    {
                        Interlocked.Increment(ref rechazosUltimoAdmin);
                    }
                });
                Task t2 = Task.Run(() =>
                {
                    barrera.SignalAndWait();
                    try
                    {
                        repoOps.ActualizarPerfilConProteccionUltimoAdmin(admin2.Id, "Admin Dos", RolOperador.Recepcion, true, relojActual);
                        Interlocked.Increment(ref exitosDegradacion);
                    }
                    catch (InvalidOperationException)
                    {
                        Interlocked.Increment(ref rechazosUltimoAdmin);
                    }
                });
                Task.WaitAll(t1, t2);
                if (exitosDegradacion != 1 || rechazosUltimoAdmin != 1 || repoOps.ContarAdministradoresActivos() != 1)
                {
                    fallos.Add("Bloqueante #5 concurrencia: degradación concurrente de 2 admins falló (exitos=" + exitosDegradacion + ", rechazos=" + rechazosUltimoAdmin + ", activos=" + repoOps.ContarAdministradoresActivos() + ").");
                }
                // Restaurar adminId como admin activo para el resto de pruebas
                long adminSupervivienteId = repoOps.ObtenerPorId(adminId).Rol == RolOperador.Admin ? adminId : admin2.Id;
                if (adminSupervivienteId != adminId)
                {
                    repoOps.ActualizarPerfilConProteccionUltimoAdmin(adminId, "Admin Sintetico", RolOperador.Admin, true, relojActual);
                    repoOps.ActualizarPerfilConProteccionUltimoAdmin(admin2.Id, "Admin Dos", RolOperador.Recepcion, true, relojActual);
                }

                // --- Bloqueante #5 (Revocación inmediata de rol sin cerrar sesión) ---
                servicioOps.CerrarSesion(false, relojActual);
                relojActual = relojActual.AddSeconds(5);
                // Re-ascender admin2 temporalmente, iniciar sesión con admin2 y degradarlo en caliente en repoOps
                repoOps.ActualizarPerfilConProteccionUltimoAdmin(admin2.Id, "Admin Dos", RolOperador.Admin, true, relojActual);
                ResultadoAutenticacion loginAdmin2 = servicioOps.Autenticar("admin.dos", claveAdmin, relojActual);
                if (!loginAdmin2.Exito)
                {
                    fallos.Add("No pudo autenticar admin.dos para prueba de revocación.");
                }
                // Simular revocación inmediata del rol admin -> recepcion en la BD mientras la sesión sigue abierta
                repoOps.ActualizarPerfilConProteccionUltimoAdmin(admin2.Id, "Admin Dos", RolOperador.Recepcion, true, relojActual);
                AssertLanza<AutorizacionException>(fallos, "Bloqueante #5: rol revocado bloquea Pagos_conexion.ObtenerTotal de inmediato", () =>
                    connPagos.ObtenerTotal());
                if (SesionOperador.Actual == null || SesionOperador.Actual.Rol != RolOperador.Recepcion)
                {
                    fallos.Add("Bloqueante #5: la sesión no refrescó inmediatamente el rol degradado a recepcion.");
                }

                // --- Bloqueante #1 (Pruebas reales de LECTURA y ESCRITURA con cuenta de RECEPCIÓN) ---
                servicioOps.CerrarSesion(false, relojActual);
                relojActual = relojActual.AddSeconds(5);
                ResultadoAutenticacion okRecep = servicioOps.Autenticar("recep.demo", claveRecep, relojActual);
                if (!okRecep.Exito || SesionOperador.Actual.Rol != RolOperador.Recepcion)
                {
                    fallos.Add("Login de recep.demo falló.");
                }

                // Lecturas DENEGADAS en métodos reales de Pagos_conexion, Membresias_conexion, Auditoria y ServicioOperadores
                AssertLanza<AutorizacionException>(fallos, "Recepción bloqueada en Pagos_conexion.ObtenerTotal", () => connPagos.ObtenerTotal());
                AssertLanza<AutorizacionException>(fallos, "Recepción bloqueada en Pagos_conexion.ObtenerTotalDias", () => connPagos.ObtenerTotalDias());
                AssertLanza<AutorizacionException>(fallos, "Recepción bloqueada en Pagos_conexion.ObtenerTotalSemana", () => connPagos.ObtenerTotalSemana());
                AssertLanza<AutorizacionException>(fallos, "Recepción bloqueada en Pagos_conexion.ObtenerTotalMes", () => connPagos.ObtenerTotalMes());
                AssertLanza<AutorizacionException>(fallos, "Recepción bloqueada en Pagos_conexion.ObtenerReporteMembresiasActivos", () => connPagos.ObtenerReporteMembresiasActivos());
                AssertLanza<AutorizacionException>(fallos, "Recepción bloqueada en Pagos_conexion.ObtenerTotalEsperadoPagado", () => connPagos.ObtenerTotalEsperadoPagado());
                AssertLanza<AutorizacionException>(fallos, "Recepción bloqueada en Pagos_conexion.ReportePagosConNombreMembresia", () => connPagos.ReportePagosConNombreMembresia(relojActual, relojActual));
                AssertLanza<AutorizacionException>(fallos, "Recepción bloqueada en Pagos_conexion.ObtenerTotalesVisitasPorFecha", () => connPagos.ObtenerTotalesVisitasPorFecha(relojActual, relojActual));
                AssertLanza<AutorizacionException>(fallos, "Recepción bloqueada en Pagos_conexion.ObtenerPagosPorSemanaDelMesActual", () => connPagos.ObtenerPagosPorSemanaDelMesActual());
                AssertLanza<AutorizacionException>(fallos, "Recepción bloqueada en Pagos_conexion.ObtenerPagosSemanaActual", () => connPagos.ObtenerPagosSemanaActual());
                AssertLanza<AutorizacionException>(fallos, "Recepción bloqueada en Pagos_conexion.ObtenerPagosPorMesDeCadaAnio", () => connPagos.ObtenerPagosPorMesDeCadaAnio());
                AssertLanza<AutorizacionException>(fallos, "Recepción bloqueada en Pagos_conexion.ObtenerPagosRecientes", () => connPagos.ObtenerPagosRecientes());
                AssertLanza<AutorizacionException>(fallos, "Recepción bloqueada en Membresias_conexion.ObtenerMembresia", () => connPlanes.ObtenerMembresia(true));
                AssertLanza<AutorizacionException>(fallos, "Recepción bloqueada en Auditoria.Consultar", () => Auditoria.Consultar());
                AssertLanza<AutorizacionException>(fallos, "Recepción bloqueada en ServicioOperadores.ListarOperadores", () => servicioOps.ListarOperadores());

                // Escrituras DENEGADAS en métodos reales de Miembro_Conexion, Membresias_conexion, ServicioOperadores, Auditoria y repos SQL (Sol r2 #1)
                AssertLanza<AutorizacionException>(fallos, "Bloqueante #1: Recepción bloqueada en Miembro_Conexion.EliminarUsuario", () => connMiembros.EliminarUsuario(1));
                AssertLanza<AutorizacionException>(fallos, "Recepción bloqueada en Membresias_conexion.InsertarMembresia", () => connPlanes.InsertarMembresia(new Membresias_agregar(0, "Plan", 1, 500m, "Meses")));
                AssertLanza<AutorizacionException>(fallos, "Recepción bloqueada en Membresias_conexion.EditarMembresia", () => connPlanes.EditarMembresia(new Membresias_agregar(1, "Plan", 1, 500m, "Meses")));
                AssertLanza<AutorizacionException>(fallos, "Recepción bloqueada en Membresias_conexion.RetirarMembresia", () => connPlanes.RetirarMembresia(1));
                AssertLanza<AutorizacionException>(fallos, "Recepción bloqueada en ServicioOperadores.CrearOperador", () => servicioOps.CrearOperador("hack.op", "Hack", RolOperador.Admin, claveAdmin));
                AssertLanza<AutorizacionException>(fallos, "Recepción bloqueada en Auditoria.ArchivarTrimestre", () => Auditoria.ArchivarTrimestre("2026-Q3"));
                AssertLanza<AutorizacionException>(fallos, "Sol r2 #1: Recepción bloqueada en Operadores_conexion.ActualizarClave (reset de admin)", () => connOpsSql.ActualizarClave(adminId, hAdmin, true, relojActual, null));
                AssertLanza<AutorizacionException>(fallos, "Sol r2 #1: Recepción bloqueada en Operadores_conexion.ListarTodos", () => connOpsSql.ListarTodos());
                AssertLanza<AutorizacionException>(fallos, "Sol r2 #1: Recepción bloqueada en Auditoria_conexion.Consultar", () => connAuditSql.Consultar(null, null, null, null, true, 10));
                AssertLanza<ArgumentNullException>(fallos, "Sol r2 #1: ExcepcionesAcceso_conexion.Insertar exige evento de auditoría atómico", () => connExcSql.Insertar(new ExcepcionAccesoRegistro(), null));

                // --- Sol r2 #4: SqlException durante verificación de autorización en Visitas conserva formulario sin perder datos ---
                SqlException sqlExReal = null;
                try
                {
                    using (SqlConnection connError = new SqlConnection(connNoSql))
                    {
                        connError.Open();
                    }
                }
                catch (SqlException exSql)
                {
                    sqlExReal = exSql;
                }

                Autorizacion.ConfigurarValidadorOperador(id =>
                {
                    if (sqlExReal != null)
                    {
                        throw sqlExReal;
                    }

                    throw new InvalidOperationException("Fallo SQL simulado en consulta de autorización.");
                });
                try
                {
                    VisitasCobroResultado resSqlCaido = servicioVisitas.RegistrarCobro("Visitante SqlCaido", "75.00", new DateTime(2026, 8, 15));
                    if (resSqlCaido.Exito || resSqlCaido.PersistenciaEjecutada || !resSqlCaido.ConservarFormulario ||
                        resSqlCaido.MensajeConfirmacion != null || string.IsNullOrWhiteSpace(resSqlCaido.ErrorPersistencia) ||
                        repoVisitas.Registradas.Count != 0)
                    {
                        fallos.Add("Sol r2 #4: SqlException en autorización de Visitas no conservó el formulario con mensaje recuperable.");
                    }
                }
                finally
                {
                    Autorizacion.ConfigurarValidadorOperador(id => repoOps.ObtenerPorId(id));
                }

                // Escrituras PERMITIDAS para recepción: cobro de visita, alta/edición de socio y excepción de acceso
                VisitasCobroResultado resVisita = servicioVisitas.RegistrarCobro("Visitante Recepcion", "60.00", new DateTime(2026, 8, 15));
                if (!resVisita.Exito || repoVisitas.Registradas.Count != 1)
                {
                    fallos.Add("Recepción no pudo registrar visita válida.");
                }

                MiembroGuardadoResultado resSocio = servicioMiembros.RegistrarAlta("Socio Recepcion", "555.010.2030", "Av. Reforma 10", "29");
                if (!resSocio.Exito || repoMiembros.Insertados.Count != 1)
                {
                    fallos.Add("Recepción no pudo dar de alta socio válido.");
                }

                MiembroGuardadoResultado resEditSocio = servicioMiembros.GuardarEdicion(resSocio.MiembroGuardado.id, "Socio Recepcion Edit", "555.010.2030", "Av. Reforma 11", "30");
                if (!resEditSocio.Exito || repoMiembros.Actualizados.Count != 1)
                {
                    fallos.Add("Recepción no pudo editar socio válido.");
                }

                ExcepcionAccesoRegistro exc = servicioExc.RegistrarExcepcion(
                    10,
                    "Nombre Libre No Debe Ir A Auditoria",
                    DecisionAccesoExcepcion.Permitido,
                    "Lector en mantenimiento <Fmd>HUELLA_XML</Fmd>",
                    relojActual);
                EventoAuditoria evExc = repoAudit.Eventos.LastOrDefault(e => e.Operacion == OperacionAuditoria.AccesoExcepcion);
                if (evExc == null ||
                    (evExc.Motivo ?? string.Empty).Contains("HUELLA_XML") ||
                    (evExc.Detalle ?? string.Empty).Contains("Nombre Libre No Debe Ir A Auditoria"))
                {
                    fallos.Add("Menor excepciones: se filtró plantilla biométrica o referencia libre de socio a dbo.AuditoriaOperaciones.");
                }

                // --- Bloqueante #3 y Sol r2 #5: Expiración de sesión en Core + RegistrarActividad NO renueva sesión vencida ---
                DateTime marcaAntesExpiracion = SesionOperador.UltimaActividadUtc;
                relojActual = relojActual.AddMinutes(10).AddSeconds(1);
                bool renovoVencida = SesionOperador.RegistrarActividad();
                if (renovoVencida || SesionOperador.UltimaActividadUtc != marcaAntesExpiracion)
                {
                    fallos.Add("Bloqueante #3: SesionOperador.RegistrarActividad renovó una sesión ya vencida.");
                }
                AssertLanza<AutorizacionException>(fallos, "Bloqueante #3: sesión vencida bloquea operación real en Core", () =>
                    servicioVisitas.RegistrarCobro("Visitante Vencido", "50.00", new DateTime(2026, 8, 15)));
                AssertLanza<AutorizacionException>(fallos, "Sol r2 #5: sesión cerrada/vencida bloquea Miembro_Conexion.ActualizarEstadosMasivo", () =>
                    connMiembros.ActualizarEstadosMasivo(relojActual));
                if (SesionOperador.EstaAutenticado)
                {
                    fallos.Add("Bloqueante #3: la sesión vencida permaneció abierta tras fallar Autorizacion.Exigir.");
                }

                // --- Sol r2 #1 (admin sin evento de auditoría) y Sol r2 #6 (archivo trimestral por corte id/fecha sin cubrir cobros posteriores) ---
                DateTime fechaCorteQ3 = new DateTime(2026, 8, 15, 16, 0, 0, DateTimeKind.Utc);
                relojActual = fechaCorteQ3;
                servicioOps.Autenticar("admin.demo", claveAdmin, relojActual);

                AssertLanza<ArgumentNullException>(fallos, "Sol r2 #1: Operadores_conexion.ActualizarClave exige evento atómico incluso para admin", () =>
                    connOpsSql.ActualizarClave(cuentaRecep.Id, hAdmin, true, relojActual, null));

                EventoAuditoria cobroAntesCorte = Auditoria.Registrar(
                    CategoriaAuditoria.Cobro,
                    OperacionAuditoria.CobroPlan,
                    "Pago",
                    101,
                    null,
                    "Cobro previo a revisión Q3",
                    ResultadoAuditoria.Exitoso,
                    fechaCorteQ3);

                int archivadosCorte1 = Auditoria.ArchivarTrimestre("2026-Q3", fechaCorteQ3.AddMinutes(1));
                if (archivadosCorte1 <= 0)
                {
                    fallos.Add("Sol r2 #6: primer corte de archivo 2026-Q3 no archivó eventos previos.");
                }

                // Issue #30 #4: inmediatamente tras archivar, el propio evento AUDITORIA_ARCHIVAR_TRIMESTRE NO debe contar como pendiente
                ResumenTrimestreAuditoria resumenTrasCorte1 = Auditoria.ObtenerResumenTrimestral().FirstOrDefault(r => r.Trimestre == "2026-Q3");
                if (resumenTrasCorte1 == null || resumenTrasCorte1.EventosPendientesArchivo != 0)
                {
                    fallos.Add("Issue #30 #4: el evento AUDITORIA_ARCHIVAR_TRIMESTRE contó como pendiente en el resumen de 2026-Q3 (pendientes=" + (resumenTrasCorte1 != null ? resumenTrasCorte1.EventosPendientesArchivo.ToString() : "null") + ").");
                }
                List<EventoAuditoria> activosTrasCorte1 = Auditoria.Consultar(trimestre: "2026-Q3", incluirArchivados: false);
                if (activosTrasCorte1.Count != 0)
                {
                    fallos.Add("Issue #30 #4: Consultar(incluirArchivados: false) devolvió " + activosTrasCorte1.Count + " evento(s) tras archivar 2026-Q3 (incluyendo el evento de archivo).");
                }

                int reArchivadoInmediatoQ3 = Auditoria.ArchivarTrimestre("2026-Q3", fechaCorteQ3.AddMinutes(2));
                if (reArchivadoInmediatoQ3 != 0)
                {
                    fallos.Add("Sol r2 #6: re-archivar 2026-Q3 sin nuevos eventos no fue idempotente (devolvió " + reArchivadoInmediatoQ3 + ").");
                }

                // --- Issue #30 #4: Prueba con ids/fechas desordenados (relojes desfasados entre estaciones) ---
                // Evento 1 tiene id menor pero fechaUtc POSTERIOR al instante de archivo (reloj adelantado +5 min).
                // Evento 2 tiene id mayor y fechaUtc ANTERIOR al instante de archivo.
                // Con el corte consistente solo por id, ambos deben archivarse sin quedar ninguno huérfano.
                DateTime baseQ1 = new DateTime(2026, 2, 15, 16, 0, 0, DateTimeKind.Utc);
                EventoAuditoria q1RelojAdelantado = Auditoria.Registrar(
                    CategoriaAuditoria.Cobro,
                    OperacionAuditoria.CobroPlan,
                    "Pago",
                    201,
                    null,
                    "Cobro con reloj adelantado (+5 min)",
                    ResultadoAuditoria.Exitoso,
                    baseQ1.AddMinutes(5));
                EventoAuditoria q1RelojNormal = Auditoria.Registrar(
                    CategoriaAuditoria.Cobro,
                    OperacionAuditoria.CobroVisita,
                    "Visita",
                    202,
                    null,
                    "Cobro con reloj normal",
                    ResultadoAuditoria.Exitoso,
                    baseQ1);

                if (q1RelojAdelantado.Id >= q1RelojNormal.Id || q1RelojAdelantado.FechaUtc <= q1RelojNormal.FechaUtc)
                {
                    fallos.Add("Issue #30 #4: no se pudo construir escenario con ids y fechas desordenados.");
                }

                int archivadosQ1Corte1 = Auditoria.ArchivarTrimestre("2026-Q1", baseQ1.AddMinutes(1));
                ResumenTrimestreAuditoria resumenQ1Corte1 = Auditoria.ObtenerResumenTrimestral().FirstOrDefault(r => r.Trimestre == "2026-Q1");
                List<EventoAuditoria> activosQ1Corte1 = Auditoria.Consultar(trimestre: "2026-Q1", incluirArchivados: false);
                if (archivadosQ1Corte1 != 2 || resumenQ1Corte1 == null || resumenQ1Corte1.EventosArchivados != 2 || resumenQ1Corte1.EventosPendientesArchivo != 0 || activosQ1Corte1.Count != 0)
                {
                    fallos.Add("Issue #30 #4: corte con ids/fechas desordenados dejó cobro huérfano o contó evento de archivo como pendiente (archivados=" + archivadosQ1Corte1 + ", resumenPend=" + (resumenQ1Corte1 != null ? resumenQ1Corte1.EventosPendientesArchivo.ToString() : "null") + ", activos=" + activosQ1Corte1.Count + ").");
                }

                // Evento 3 llega DESPUÉS del archivo (id mayor), pero con reloj atrasado (-10 min respecto al corte):
                // DEBE quedar pendiente en resumen y selección, y archivarse en el siguiente corte.
                EventoAuditoria q1PosteriorRelojAtrasado = Auditoria.Registrar(
                    CategoriaAuditoria.Cobro,
                    OperacionAuditoria.CobroPlan,
                    "Pago",
                    203,
                    null,
                    "Cobro posterior al corte con reloj atrasado (-10 min)",
                    ResultadoAuditoria.Exitoso,
                    baseQ1.AddMinutes(-10));

                ResumenTrimestreAuditoria resumenQ1Pend = Auditoria.ObtenerResumenTrimestral().FirstOrDefault(r => r.Trimestre == "2026-Q1");
                List<EventoAuditoria> activosQ1Pend = Auditoria.Consultar(trimestre: "2026-Q1", incluirArchivados: false);
                if (resumenQ1Pend == null || resumenQ1Pend.EventosPendientesArchivo != 1 || resumenQ1Pend.EventosArchivados != 2 ||
                    activosQ1Pend.Count != 1 || activosQ1Pend[0].Id != q1PosteriorRelojAtrasado.Id)
                {
                    fallos.Add("Issue #30 #4: cobro posterior con id mayor y fecha anterior al corte no apareció como único pendiente.");
                }

                int archivadosQ1Corte2 = Auditoria.ArchivarTrimestre("2026-Q1", baseQ1.AddMinutes(2));
                ResumenTrimestreAuditoria resumenQ1Final = Auditoria.ObtenerResumenTrimestral().FirstOrDefault(r => r.Trimestre == "2026-Q1");
                if (archivadosQ1Corte2 != 1 || resumenQ1Final == null || resumenQ1Final.EventosPendientesArchivo != 0 || resumenQ1Final.EventosArchivados != 3)
                {
                    fallos.Add("Issue #30 #4: el segundo corte en 2026-Q1 no archivó exactamente el evento tardío con reloj atrasado (archivados=" + archivadosQ1Corte2 + ").");
                }

                // Cobro posterior dentro del MISMO trimestre 2026-Q3 (5 min después, misma sesión vigente): NO debe quedar marcado como revisado/archivado
                DateTime fechaDespuesCorteQ3 = fechaCorteQ3.AddMinutes(5);
                relojActual = fechaDespuesCorteQ3;
                SesionOperador.RegistrarActividad();
                EventoAuditoria cobroDespuesCorte = Auditoria.Registrar(
                    CategoriaAuditoria.Cobro,
                    OperacionAuditoria.CobroPlan,
                    "Pago",
                    102,
                    null,
                    "Cobro posterior a revisión Q3",
                    ResultadoAuditoria.Exitoso,
                    fechaDespuesCorteQ3);

                List<EventoAuditoria> activosQ3 = Auditoria.Consultar(trimestre: "2026-Q3", incluirArchivados: false);
                if (!activosQ3.Any(e => e.Id == cobroDespuesCorte.Id && !e.ArchivadoUtc.HasValue))
                {
                    fallos.Add("Sol r2 #6: el cobro posterior al archivo trimestral en 2026-Q3 quedó marcado indebidamente como archivado.");
                }
                if (activosQ3.Any(e => e.Id == cobroAntesCorte.Id))
                {
                    fallos.Add("Sol r2 #6: el cobro anterior al corte de 2026-Q3 siguió apareciendo como no archivado.");
                }

                ResumenTrimestreAuditoria resumenQ3 = Auditoria.ObtenerResumenTrimestral().FirstOrDefault(r => r.Trimestre == "2026-Q3");
                if (resumenQ3 == null || resumenQ3.EventosArchivados <= 0 || resumenQ3.EventosPendientesArchivo <= 0)
                {
                    fallos.Add("Sol r2 #6: el resumen trimestral de 2026-Q3 no refleja simultáneamente eventos archivados y pendientes posteriores al corte.");
                }

                // Segundo corte posterior en 2026-Q3 debe archivar únicamente el nuevo cobro (1 evento)
                relojActual = new DateTime(2026, 10, 5, 12, 0, 0, DateTimeKind.Utc);
                servicioOps.Autenticar("admin.demo", claveAdmin, relojActual);
                int archivadosCorte2 = Auditoria.ArchivarTrimestre("2026-Q3", relojActual);
                if (archivadosCorte2 != 1)
                {
                    fallos.Add("Sol r2 #6: el segundo corte de 2026-Q3 debió archivar exactamente 1 cobro posterior y archivó " + archivadosCorte2 + ".");
                }
                if (Auditoria.ArchivarTrimestre("2026-Q3", relojActual.AddMinutes(1)) != 0)
                {
                    fallos.Add("Sol r2 #6: el tercer corte de 2026-Q3 sin nuevos eventos debió devolver 0.");
                }

                string blobBase64 = new string('B', 150);
                string etiquetaSensible = "tok" + "en";
                EventoAuditoria evQ4 = Auditoria.Registrar(
                    CategoriaAuditoria.Plan,
                    OperacionAuditoria.PlanEditar,
                    "Membresia",
                    7,
                    null,
                    "Blob=" + blobBase64 + "; " + etiquetaSensible + "=ValorSensible12345",
                    ResultadoAuditoria.Exitoso,
                    relojActual);

                if (evQ4.Trimestre != "2026-Q4" || evQ4.Detalle.Contains(blobBase64) || evQ4.Detalle.Contains("ValorSensible12345"))
                {
                    fallos.Add("AuditoriaSanitizador no sanitizó blob base64 o secreto en Q4.");
                }

                List<EventoAuditoria> activosQ4 = Auditoria.Consultar(trimestre: "2026-Q4", incluirArchivados: false);
                if (activosQ4.Count == 0)
                {
                    fallos.Add("Archivar 2026-Q3 afectó indebidamente los eventos de 2026-Q4.");
                }
            }
            finally
            {
                SesionOperador.Cerrar();
                SesionOperador.RestablecerRelojPorDefecto();
                Autorizacion.RestablecerValidadorPorDefecto();
                Auditoria.RestablecerRepositorioPorDefecto();
            }

            return fallos;
        }

        private static void AssertLanza<TException>(List<string> fallos, string etiqueta, Action accion)
            where TException : Exception
        {
            try
            {
                accion();
                fallos.Add(etiqueta + ": no lanzó " + typeof(TException).Name + ".");
            }
            catch (TException)
            {
                // Comportamiento esperado.
            }
            catch (Exception ex)
            {
                fallos.Add(etiqueta + ": lanzó " + ex.GetType().Name + " en lugar de " + typeof(TException).Name + " (" + ex.Message + ").");
            }
        }
    }
}
'@

    # Huella de un socio existente (#81): autorización, confirmación de reemplazo y auditoría atómica con el rol de mínimos privilegios.
    $huellaHarnessCode = @'
using System;
using System.Collections.Generic;
using System.Data.SqlClient;
using System.Globalization;
using System.Reflection;
using System.Threading;
using System.Threading.Tasks;
using Gym_System.Core;

namespace Gym_System.Tests
{
    public static class HuellaSocioSqlTest
    {
        private const string Usuario = "recep.huella81";
        private const string OtroUsuario = "recep2.huella81";
        private const string Hash = "HASH_HUELLA81";
        // Textos sintéticos: ninguna prueba usa datos biométricos.
        private const string PlantillaA = "PLANTILLA_SINTETICA_A";
        private const string PlantillaB = "PLANTILLA_SINTETICA_B";
        private const string PlantillaC = "PLANTILLA_SINTETICA_C";

        /// <summary>
        /// Devuelve nombre de la prueba -> null si pasó, o el motivo del fallo. <paramref name="otroPuesto"/> es GuardarComo de
        /// OTRA copia cargada de este ensamblado: sus estáticos son independientes, así que tiene su propia sesión de operador.
        /// </summary>
        public static List<KeyValuePair<string, string>> Ejecutar(string adminCs, string runtimeCs, string usuarioRuntime, MethodInfo otroPuesto)
        {
            List<KeyValuePair<string, string>> resultados = new List<KeyValuePair<string, string>>();
            Operadores_conexion operadores = new Operadores_conexion(adminCs);
            foreach (string usuario in new[] { Usuario, OtroUsuario })
            {
                NoQuery(adminCs, "INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) VALUES (N'" + usuario + "', N'Recepcion Huella 81', N'recepcion', N'" + Hash + "', N'SAL_HUELLA81');");
            }
            long idOp = IdOperador(adminCs, Usuario);
            long socio = NuevoSocio(adminCs, "Socio Importado 81");

            Action notificadorPrev = NotificadorCambioMiembro.OnMiembroModificado;
            int avisos = 0;
            NotificadorCambioMiembro.OnMiembroModificado = () => avisos++;
            ConfigurarSesion(operadores, idOp, Usuario);
            HuellaMiembro_conexion huellas = Huellas(runtimeCs, usuarioRuntime);

            try
            {
                Probar(resultados, "recepción registra la primera huella: guarda, audita SOCIO_REGISTRAR_HUELLA con el operador y avisa a la caché", () =>
                {
                    using (SesionOperador.UsarContextoTemporal(Abrir(operadores, idOp, Usuario)))
                    {
                        if (huellas.ObtenerMarca(socio) != null) throw new Exception("informó una huella que no existe.");
                        if (huellas.Guardar(socio, PlantillaA, null, Version(adminCs))) throw new Exception("informó un reemplazo.");
                    }
                    ExigirEstado(adminCs, socio, PlantillaA, 1, 0);
                    if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'SOCIO_REGISTRAR_HUELLA' AND categoria = N'SOCIO' AND resultado = N'EXITOSO' AND operadorId = " + Num(idOp) + " AND entidadId = " + Num(socio) + ";") != 1)
                        throw new Exception("la auditoría no identifica al operador o al socio.");
                    if (avisos != 1) throw new Exception("avisos a la caché: " + avisos + " (esperado 1).");
                });

                Probar(resultados, "si se confirmó «sin huella» y ya tiene una, se rechaza: la conserva, no audita ni avisa a la caché", () =>
                {
                    using (SesionOperador.UsarContextoTemporal(Abrir(operadores, idOp, Usuario)))
                    {
                        HuellaCambioException ex = Exigir<HuellaCambioException>(() => huellas.Guardar(socio, PlantillaB, null, Version(adminCs)));
                        if (ex.MarcaActual == null || ex.MarcaActual != huellas.ObtenerMarca(socio)) throw new Exception("no devolvió la marca de la huella actual.");
                    }
                    ExigirEstado(adminCs, socio, PlantillaA, 1, 0);
                    if (avisos != 1) throw new Exception("avisó a la caché sin guardar.");
                });

                Probar(resultados, "confirmación obsoleta: si otro puesto reemplazó la huella confirmada, no se pisa la nueva y hay que volver a confirmar", () =>
                {
                    using (SesionOperador.UsarContextoTemporal(Abrir(operadores, idOp, Usuario)))
                    {
                        string confirmada = huellas.ObtenerMarca(socio);
                        NoQuery(adminCs, "UPDATE dbo.Miembros SET huella = N'" + PlantillaC + "' WHERE id = " + Num(socio) + ";");
                        HuellaCambioException ex = Exigir<HuellaCambioException>(() => huellas.Guardar(socio, PlantillaB, confirmada, Version(adminCs)));
                        ExigirEstado(adminCs, socio, PlantillaC, 1, 0);
                        if (ex.MarcaActual == confirmada) throw new Exception("la marca no distingue la huella nueva de la confirmada.");
                    }
                    NoQuery(adminCs, "UPDATE dbo.Miembros SET huella = N'" + PlantillaA + "' WHERE id = " + Num(socio) + ";");
                });

                Probar(resultados, "si la auditoría falla, la huella anterior se conserva (misma transacción)", () =>
                {
                    NoQuery(adminCs, "ALTER TABLE dbo.AuditoriaOperaciones WITH NOCHECK ADD CONSTRAINT CK_Prueba81 CHECK (operacion <> N'SOCIO_REEMPLAZAR_HUELLA');");
                    try
                    {
                        using (SesionOperador.UsarContextoTemporal(Abrir(operadores, idOp, Usuario)))
                        {
                            Exigir<SqlException>(() => huellas.Guardar(socio, PlantillaB, huellas.ObtenerMarca(socio), Version(adminCs)));
                        }
                    }
                    finally
                    {
                        NoQuery(adminCs, "ALTER TABLE dbo.AuditoriaOperaciones DROP CONSTRAINT CK_Prueba81;");
                    }
                    ExigirEstado(adminCs, socio, PlantillaA, 1, 0);
                });

                Probar(resultados, "con el token revocado en el servidor se rechaza, cierra la sesión local y conserva la huella", () =>
                {
                    OperadorAutenticado op = Abrir(operadores, idOp, Usuario);
                    using (SesionOperador.UsarContextoTemporal(op))
                    {
                        string marca = huellas.ObtenerMarca(socio);
                        operadores.CerrarSesionServidor(op.TokenSesionServidor);
                        Exigir<AutorizacionException>(() => huellas.Guardar(socio, PlantillaB, marca, Version(adminCs)));
                        if (SesionOperador.Actual != null) throw new Exception("la sesión local siguió abierta.");
                    }
                    ExigirEstado(adminCs, socio, PlantillaA, 1, 0);
                });

                Probar(resultados, "con el reemplazo confirmado guarda la nueva y audita SOCIO_REEMPLAZAR_HUELLA", () =>
                {
                    using (SesionOperador.UsarContextoTemporal(Abrir(operadores, idOp, Usuario)))
                    {
                        if (!huellas.Guardar(socio, PlantillaB, huellas.ObtenerMarca(socio), Version(adminCs))) throw new Exception("no informó el reemplazo.");
                    }
                    ExigirEstado(adminCs, socio, PlantillaB, 1, 1);
                });

                Probar(resultados, "socio inexistente y captura vacía: error claro sin auditoría", () =>
                {
                    using (SesionOperador.UsarContextoTemporal(Abrir(operadores, idOp, Usuario)))
                    {
                        Exigir<InvalidOperationException>(() => huellas.Guardar(socio + 1000, PlantillaA, null, Version(adminCs)));
                        Exigir<InvalidOperationException>(() => huellas.ObtenerMarca(socio + 1000));
                        Exigir<ArgumentException>(() => huellas.Guardar(socio, "  ", null, Version(adminCs)));
                    }
                    ExigirEstado(adminCs, socio, PlantillaB, 1, 1);
                });

                Probar(resultados, "si otro puesto registra una huella tras comprobar que la nueva no está repetida, ni la ficha ni el alta la guardan", () =>
                {
                    using (SesionOperador.UsarContextoTemporal(Abrir(operadores, idOp, Usuario)))
                    {
                        long comparada = Version(adminCs);
                        NoQuery(adminCs, "UPDATE dbo.Miembros SET huella = N'" + PlantillaC + "' WHERE id = " + Num(NuevoSocio(adminCs, "Socio Otro Puesto")) + ";");
                        Exigir<HuellasCambiaronException>(() => huellas.Guardar(socio, PlantillaA, huellas.ObtenerMarca(socio), comparada));
                        ExigirEstado(adminCs, socio, PlantillaB, 1, 1);

                        MiembrosRegistroServicio alta = new MiembrosRegistroServicio(new Miembro_Conexion(adminCs));
                        Exigir<HuellasCambiaronException>(() => alta.RegistrarAlta("Socio Alta Huella 81", "5550000081", "Calle 81", "30", PlantillaA, versionHuellasComparada: comparada));
                        if (alta.AltaConfirmada || Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.Miembros WHERE nombre = N'Socio Alta Huella 81';") != 0) throw new Exception("el alta quedó registrada.");
                        // Tras volver a comprobar, el mismo formulario puede confirmar el alta.
                        MiembroGuardadoResultado res = alta.RegistrarAlta("Socio Alta Huella 81", "5550000081", "Calle 81", "30", PlantillaA, versionHuellasComparada: Version(adminCs));
                        if (!res.Exito) throw new Exception("el alta no se confirmó al repetir: " + res.ErrorPersistencia);
                    }
                });

                Probar(resultados, "la versión de huellas cambia al registrar, reemplazar o eliminar una huella y no con cobros ni ediciones; el rol de la app no puede escribirla", () =>
                {
                    long id = NuevoSocio(adminCs, "Socio Version 81");
                    ExigirSalto(adminCs, "alta sin huella", 0, "INSERT INTO dbo.Miembros (nombre, fechaRegistro) VALUES (N'Sin huella', SYSDATETIME());");
                    ExigirSalto(adminCs, "registrar", 1, "UPDATE dbo.Miembros SET huella = N'X1' WHERE id = " + Num(id) + ";");
                    ExigirSalto(adminCs, "editar y cobrar", 0, "UPDATE dbo.Miembros SET nombre = N'Otro', estado = N'Activo', fechaFin = SYSDATETIME() WHERE id = " + Num(id) + ";");
                    ExigirSalto(adminCs, "quitar", 1, "UPDATE dbo.Miembros SET huella = NULL WHERE id = " + Num(id) + ";");
                    ExigirSalto(adminCs, "eliminar sin huella", 0, "DELETE FROM dbo.Miembros WHERE id = " + Num(id) + ";");
                    ExigirSalto(adminCs, "alta con huella", 1, "INSERT INTO dbo.Miembros (nombre, fechaRegistro, huella) VALUES (N'Con huella 81', SYSDATETIME(), N'X2');");
                    ExigirSalto(adminCs, "eliminar con huella (login de la app)", 1, "EXECUTE AS USER = N'" + usuarioRuntime + "'; DELETE FROM dbo.Miembros WHERE nombre = N'Con huella 81'; REVERT;");
                    SqlException ex = Exigir<SqlException>(() => NoQuery(runtimeCs, "EXECUTE AS USER = N'" + usuarioRuntime + "'; UPDATE dbo.VersionHuellas SET Version = 1;"));
                    if (ex.Number != 229) throw new Exception("error inesperado al escribir la versión: " + ex.Number);
                });

                Probar(resultados, "dos operadores con sesiones distintas registran a la vez la primera huella: el segundo espera al primero y debe confirmar", () =>
                {
                    long nuevo = NuevoSocio(adminCs, "Socio Simultaneo 81");
                    long version = Version(adminCs);
                    using (ManualResetEventSlim primeroLeyo = new ManualResetEventSlim())
                    using (ManualResetEventSlim segundoLeyo = new ManualResetEventSlim())
                    {
                        bool leyeronAmbos = false;
                        // El primero se detiene entre leer «sin huella» y escribir, hasta que el segundo queda bloqueado (o lee también,
                        // que es lo que ocurriría sin UPDLOCK en dbo.Miembros: sus sesiones son distintas y no se esperan entre sí).
                        Task<string> primero = Task.Run(() => GuardarComo(adminCs, runtimeCs, usuarioRuntime, Usuario, nuevo, PlantillaA + "_1", null, version, () =>
                        {
                            primeroLeyo.Set();
                            DateTime limite = DateTime.UtcNow.AddSeconds(20);
                            while (!segundoLeyo.IsSet && Escalar(adminCs, "SELECT COUNT_BIG(*) FROM sys.dm_exec_requests WHERE blocking_session_id <> 0 AND database_id = DB_ID();") == 0)
                            {
                                if (DateTime.UtcNow > limite) throw new Exception("el segundo puesto ni leyó ni quedó esperando.");
                                Thread.Sleep(25);
                            }
                            leyeronAmbos = segundoLeyo.IsSet;
                        }));
                        if (!primeroLeyo.Wait(TimeSpan.FromSeconds(20))) throw new Exception("el primer puesto no llegó a leer: " + (primero.IsCompleted ? primero.Result : "sin respuesta") + ".");
                        Action alLeer = () => segundoLeyo.Set();
                        Task<string> segundo = Task.Run(() => (string)otroPuesto.Invoke(null, new object[] { adminCs, runtimeCs, usuarioRuntime, OtroUsuario, nuevo, PlantillaB + "_2", null, version, alLeer }));
                        if (!Task.WaitAll(new Task[] { primero, segundo }, TimeSpan.FromSeconds(40))) throw new Exception("los guardados no terminaron.");

                        if (leyeronAmbos || primero.Result != "GUARDADA" || segundo.Result != "HuellaCambioException")
                            throw new Exception("leyeron ambos=" + leyeronAmbos + ", primero=" + primero.Result + ", segundo=" + segundo.Result + ".");
                    }
                    ExigirEstado(adminCs, nuevo, PlantillaA + "_1", 1, 0);
                });

                // ---------- Quitar solo la huella (#11) ----------
                long baja = NuevoSocio(adminCs, "Socio Quitar 11");
                NoQuery(adminCs, "INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES (N'Plan Quitar 11', 1, 500, N'Meses'); DECLARE @p BIGINT = SCOPE_IDENTITY();" +
                    "UPDATE dbo.Miembros SET telefono = N'5550000011', edad = 30, fechaInicio = '20260101', fechaFin = '20260201', idMembresia = @p, huella = N'" + PlantillaA + "' WHERE id = " + Num(baja) + ";" +
                    "INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, NombreSocioHistorico, NombrePlanHistorico, MedioPago, OperadorId, OperadorUsuario) VALUES (@p, " + Num(baja) + ", '20260101', 500, N'Socio Quitar 11', N'Plan Quitar 11', N'Efectivo', " + Num(idOp) + ", N'" + Usuario + "');" +
                    "INSERT INTO dbo.Asistencias (IdMiembro, Origen, NombreSocioHistorico) VALUES (" + Num(baja) + ", N'HUELLA', N'Socio Quitar 11');");

                Probar(resultados, "quitar: con el operador desactivado o la sesión caducada o revocada se rechaza y la huella se conserva", () =>
                {
                    using (SesionOperador.UsarContextoTemporal(Abrir(operadores, idOp, Usuario)))
                    {
                        string marca = huellas.ObtenerMarca(baja);
                        Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, Usuario, "Recepcion Huella 81", RolOperador.Recepcion, false, false, DateTime.UtcNow));
                        try
                        {
                            if (Exigir<AutorizacionException>(() => huellas.Quitar(baja, marca)).PermisoRequerido != PermisoOperacion.EditarSocio) throw new Exception("no exige el permiso de registrar huella.");
                        }
                        finally { ConfigurarSesion(operadores, idOp, Usuario); }
                    }
                    foreach (bool caducada in new[] { true, false })
                    {
                        OperadorAutenticado op = Abrir(operadores, idOp, Usuario);
                        using (SesionOperador.UsarContextoTemporal(op))
                        {
                            string marca = huellas.ObtenerMarca(baja);
                            // La sesión deja de valer en el servidor con la operación ya autorizada en el puesto: solo la detecta la transacción.
                            SesionOperador.RenovadorSesionServidor = t => true;
                            if (caducada) NoQuery(adminCs, "UPDATE dbo.SesionesOperador SET EmitidaUtc = DATEADD(HOUR, -1, SYSUTCDATETIME()), ExpiraUtc = DATEADD(SECOND, -1, SYSUTCDATETIME()) WHERE OperadorId = " + Num(idOp) + " AND CerradaUtc IS NULL;");
                            else operadores.CerrarSesionServidor(op.TokenSesionServidor);
                            try { Exigir<AutorizacionException>(() => huellas.Quitar(baja, marca)); }
                            finally { ConfigurarSesion(operadores, idOp, Usuario); }
                            if (SesionOperador.Actual != null) throw new Exception("la sesión local siguió abierta (caducada=" + caducada + ").");
                        }
                    }
                    ExigirQuitada(adminCs, baja, PlantillaA, 0);
                });

                Probar(resultados, "quitar: si la auditoría falla, la huella se conserva (misma transacción)", () =>
                {
                    NoQuery(adminCs, "ALTER TABLE dbo.AuditoriaOperaciones WITH NOCHECK ADD CONSTRAINT CK_Prueba11 CHECK (operacion <> N'SOCIO_QUITAR_HUELLA');");
                    try
                    {
                        using (SesionOperador.UsarContextoTemporal(Abrir(operadores, idOp, Usuario))) Exigir<SqlException>(() => huellas.Quitar(baja, huellas.ObtenerMarca(baja)));
                    }
                    finally { NoQuery(adminCs, "ALTER TABLE dbo.AuditoriaOperaciones DROP CONSTRAINT CK_Prueba11;"); }
                    ExigirQuitada(adminCs, baja, PlantillaA, 0);
                });

                Probar(resultados, "quitar: si la versión de huellas no cambia (011 incompleta), se rechaza, porque los demás puestos seguirían admitiéndola", () =>
                {
                    foreach (string[] caso in new[]
                    {
                        new[] { "DISABLE TRIGGER dbo.TR_Miembros_VersionHuellas ON dbo.Miembros;", "ENABLE TRIGGER dbo.TR_Miembros_VersionHuellas ON dbo.Miembros;" },
                        new[] { "DISABLE TRIGGER dbo.TR_Miembros_VersionHuellas ON dbo.Miembros; EXEC sys.sp_rename N'dbo.VersionHuellas', N'VersionHuellasApartada';", "EXEC sys.sp_rename N'dbo.VersionHuellasApartada', N'VersionHuellas'; ENABLE TRIGGER dbo.TR_Miembros_VersionHuellas ON dbo.Miembros;" }
                    })
                    {
                        NoQuery(adminCs, caso[0]);
                        try
                        {
                            using (SesionOperador.UsarContextoTemporal(Abrir(operadores, idOp, Usuario))) Exigir<EsquemaIncompletoException>(() => huellas.Quitar(baja, huellas.ObtenerMarca(baja)));
                        }
                        finally { NoQuery(adminCs, caso[1]); }
                        ExigirQuitada(adminCs, baja, PlantillaA, 0);
                    }
                });

                Probar(resultados, "quitar mientras otro puesto registra otra huella: ese registro espera y no cuenta como el cambio de versión del retiro", () =>
                {
                    long otro = NuevoSocio(adminCs, "Socio Quitar Version");
                    string trigger = Texto(adminCs, "SELECT OBJECT_DEFINITION(OBJECT_ID(N'dbo.TR_Miembros_VersionHuellas'));");
                    // Trigger incompleto: cambia la versión al registrar, pero no al quitar.
                    string incompleto = trigger.Replace("OR EXISTS (SELECT 1 FROM deleted WHERE huella IS NOT NULL)", string.Empty);
                    if (incompleto == trigger) throw new Exception("no se pudo preparar el trigger incompleto.");
                    foreach (bool completo in new[] { false, true })
                    {
                        NoQuery(adminCs, "UPDATE dbo.Miembros SET huella = N'" + PlantillaA + "_V' WHERE id = " + Num(otro) + ";");
                        long registra = NuevoSocio(adminCs, "Socio Registra Version");
                        if (!completo) CambiarTrigger(adminCs, incompleto);
                        try
                        {
                            using (SesionOperador.UsarContextoTemporal(Abrir(operadores, idOp, Usuario)))
                            {
                                Task<string> segundo = null;
                                bool espero = false;
                                huellas.TrasLeerHuellaActual = () =>
                                {
                                    long version = Version(adminCs);
                                    segundo = Task.Run(() => (string)otroPuesto.Invoke(null, new object[] { adminCs, runtimeCs, usuarioRuntime, OtroUsuario, registra, PlantillaB + "_V" + completo, null, version, null }));
                                    EsperarBloqueo(adminCs, () => segundo.IsCompleted);
                                    espero = !segundo.IsCompleted;
                                    // Reservada y aún sin borrar, los lectores pueden consultar la versión; solo esperan desde el UPDATE hasta el COMMIT.
                                    NoQuery(adminCs, "SET LOCK_TIMEOUT 1000; DECLARE @v BIGINT = (SELECT Version FROM dbo.VersionHuellas WHERE id = 1);");
                                };
                                string marca = huellas.ObtenerMarca(otro);
                                try
                                {
                                    if (completo) huellas.Quitar(otro, marca);
                                    else Exigir<EsquemaIncompletoException>(() => huellas.Quitar(otro, marca));
                                }
                                finally { huellas.TrasLeerHuellaActual = null; }
                                // Con el trigger completo la versión sí cambió: quien registra debe volver a comprobar que no está repetida.
                                string esperado = completo ? "HuellasCambiaronException" : "GUARDADA";
                                if (!segundo.Wait(TimeSpan.FromSeconds(40)) || !espero || !segundo.Result.StartsWith(esperado, StringComparison.Ordinal))
                                    throw new Exception("completo=" + completo + ", esperó=" + espero + ", segundo=" + (segundo.IsCompleted ? segundo.Result : "sin respuesta") + ".");
                            }
                        }
                        finally { if (!completo) CambiarTrigger(adminCs, trigger); }
                        ExigirQuitada(adminCs, otro, completo ? null : PlantillaA + "_V", completo ? 1 : 0);
                    }
                });

                Probar(resultados, "quitar: si otro puesto reemplazó o quitó la huella confirmada, o borró al socio, no escribe ni audita", () =>
                {
                    using (SesionOperador.UsarContextoTemporal(Abrir(operadores, idOp, Usuario)))
                    {
                        long otro = NuevoSocio(adminCs, "Socio Quitar Obsoleto");
                        string fijar = "UPDATE dbo.Miembros SET huella = {0} WHERE id = " + Num(otro) + ";";
                        NoQuery(adminCs, string.Format(fijar, "N'" + PlantillaA + "_11'"));
                        string confirmada = huellas.ObtenerMarca(otro);
                        NoQuery(adminCs, string.Format(fijar, "N'" + PlantillaC + "_11'"));
                        if (Exigir<HuellaCambioException>(() => huellas.Quitar(otro, confirmada)).MarcaActual != huellas.ObtenerMarca(otro)) throw new Exception("no devolvió la marca de la huella nueva.");
                        ExigirQuitada(adminCs, otro, PlantillaC + "_11", 0);
                        NoQuery(adminCs, string.Format(fijar, "NULL"));
                        if (Exigir<HuellaCambioException>(() => huellas.Quitar(otro, confirmada)).MarcaActual != null) throw new Exception("no avisó de que ya no tenía huella.");
                        Exigir<ArgumentException>(() => huellas.Quitar(otro, null));

                        // El otro puesto está borrando al socio: quitar espera a que termine y entonces ya no existe.
                        NoQuery(adminCs, string.Format(fijar, "N'" + PlantillaA + "_11'"));
                        using (SqlConnection conn = new SqlConnection(adminCs))
                        {
                            conn.Open();
                            using (SqlTransaction tx = conn.BeginTransaction())
                            {
                                using (SqlCommand cmd = new SqlCommand("DELETE FROM dbo.Miembros WHERE id = " + Num(otro) + ";", conn, tx)) cmd.ExecuteNonQuery();
                                Task<string> quitar = Task.Run(() =>
                                {
                                    try { huellas.Quitar(otro, confirmada); return "QUITADA"; }
                                    catch (Exception ex) { return ex.GetType().Name; }
                                });
                                EsperarBloqueo(adminCs, () => quitar.IsCompleted);
                                tx.Commit();
                                if (!quitar.Wait(TimeSpan.FromSeconds(40)) || quitar.Result != "InvalidOperationException") throw new Exception("con el socio borrado: " + (quitar.IsCompleted ? quitar.Result : "sin respuesta") + ".");
                            }
                        }
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'SOCIO_QUITAR_HUELLA' AND entidadId = " + Num(otro) + ";") != 0) throw new Exception("auditó sin quitar nada.");
                    }
                });

                Probar(resultados, "quitar mientras otro puesto reemplaza la misma huella: el segundo espera, no la resucita y debe confirmar de nuevo", () =>
                {
                    long otro = NuevoSocio(adminCs, "Socio Quitar Simultaneo");
                    NoQuery(adminCs, "UPDATE dbo.Miembros SET huella = N'" + PlantillaA + "_S' WHERE id = " + Num(otro) + ";");
                    using (ManualResetEventSlim segundoLeyo = new ManualResetEventSlim())
                    using (SesionOperador.UsarContextoTemporal(Abrir(operadores, idOp, Usuario)))
                    {
                        string confirmada = huellas.ObtenerMarca(otro);
                        long version = Version(adminCs);
                        Task<string> segundo = null;
                        Action alLeer = () => segundoLeyo.Set();
                        bool leyeronAmbos = false;
                        huellas.TrasLeerHuellaActual = () =>
                        {
                            segundo = Task.Run(() => (string)otroPuesto.Invoke(null, new object[] { adminCs, runtimeCs, usuarioRuntime, OtroUsuario, otro, PlantillaB + "_S", confirmada, version, alLeer }));
                            EsperarBloqueo(adminCs, () => segundoLeyo.IsSet || segundo.IsCompleted);
                            leyeronAmbos = segundoLeyo.IsSet;
                        };
                        try { huellas.Quitar(otro, confirmada); }
                        finally { huellas.TrasLeerHuellaActual = null; }
                        if (!segundo.Wait(TimeSpan.FromSeconds(40)) || leyeronAmbos || segundo.Result != "HuellaCambioException") throw new Exception("leyeron ambos=" + leyeronAmbos + ", segundo=" + (segundo.IsCompleted ? segundo.Result : "sin respuesta") + ".");
                    }
                    ExigirQuitada(adminCs, otro, null, 1);
                });

                Probar(resultados, "quitar: borra solo la huella, audita SOCIO_QUITAR_HUELLA con el operador, cambia la versión y avisa a la caché; después se puede registrar otra", () =>
                {
                    string resto = "SELECT CAST(CHECKSUM((SELECT m.id, m.nombre, m.telefono, m.direccion, m.edad, m.estado, m.fechaRegistro, m.fechaInicio, m.fechaFin, m.idMembresia, " +
                        "(SELECT p.* FROM dbo.Pagos p WHERE p.IdMiembro = m.id FOR XML PATH('p')) AS pagos, (SELECT a.* FROM dbo.Asistencias a WHERE a.IdMiembro = m.id FOR XML PATH('a')) AS entradas " +
                        "FROM dbo.Miembros m WHERE m.id = " + Num(baja) + " FOR XML PATH('m'))) AS BIGINT);";
                    if (Escalar(adminCs, "SELECT (SELECT COUNT_BIG(*) FROM dbo.Pagos WHERE IdMiembro = " + Num(baja) + ") + (SELECT COUNT_BIG(*) FROM dbo.Asistencias WHERE IdMiembro = " + Num(baja) + ");") != 2) throw new Exception("faltan el pago o la entrada de la prueba.");
                    long antes = Escalar(adminCs, resto), version = Version(adminCs);
                    int avisosAntes = avisos;
                    using (SesionOperador.UsarContextoTemporal(Abrir(operadores, idOp, Usuario)))
                    {
                        huellas.Quitar(baja, huellas.ObtenerMarca(baja));
                        ExigirQuitada(adminCs, baja, null, 1);
                        if (Escalar(adminCs, resto) != antes) throw new Exception("cambió algo más que la huella.");
                        if (Version(adminCs) != version + 1 || avisos != avisosAntes + 1) throw new Exception("versión +" + (Version(adminCs) - version) + ", avisos +" + (avisos - avisosAntes) + ".");
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'SOCIO_QUITAR_HUELLA' AND categoria = N'SOCIO' AND resultado = N'EXITOSO' AND operadorId = " + Num(idOp) + " AND entidad = N'Miembro' AND entidadId = " + Num(baja) + " AND motivo IS NULL AND detalle = N'SocioId=" + Num(baja) + "';") != 1)
                            throw new Exception("la auditoría no identifica al operador y al socio, o lleva algo más.");

                        if (huellas.ObtenerMarca(baja) != null || huellas.Guardar(baja, PlantillaB + "_11", null, Version(adminCs))) throw new Exception("la huella siguiente no se registró como primera huella.");
                    }
                    ExigirQuitada(adminCs, baja, PlantillaB + "_11", 1);
                });

                // ---------- Cada operación es de la sesión exacta que la autorizó (#132) ----------
                Probar(resultados, "si la misma cuenta abre otra sesión después de autorizar, no se guarda ni se quita la huella y la sesión nueva sigue abierta", () =>
                {
                    MethodInfo escribir = typeof(HuellaMiembro_conexion).GetMethod("Escribir", BindingFlags.Instance | BindingFlags.NonPublic);
                    foreach (bool quitar in new[] { false, true })
                    foreach (bool revocada in new[] { false, true })
                    {
                        string caso = (quitar ? "quitar" : "guardar") + (revocada ? " con la anterior revocada" : " con la anterior sin revocar");
                        long otro = NuevoSocio(adminCs, "Socio Relevo 132");
                        if (quitar) NoQuery(adminCs, "UPDATE dbo.Miembros SET huella = N'" + PlantillaA + "_R" + Num(otro) + "' WHERE id = " + Num(otro) + ";");
                        using (SesionOperador.UsarContextoTemporal(Abrir(operadores, idOp, Usuario)))
                        {
                            string marca = huellas.ObtenerMarca(otro);
                            // Lo mismo que hacen Guardar y Quitar, con el relevo justo entre sus dos pasos.
                            OperadorAutenticado autorizado = Autorizacion.Exigir(PermisoOperacion.EditarSocio, "Huella");
                            OperadorAutenticado entra = Abrir(operadores, idOp, Usuario);
                            SesionOperador.Iniciar(entra);
                            if (revocada) operadores.CerrarSesionServidor(autorizado.TokenSesionServidor);
                            object[] datos = { autorizado, otro, quitar ? null : PlantillaB + "_R", marca, quitar ? (long?)null : Version(adminCs) };
                            Exception ex = null;
                            try { escribir.Invoke(huellas, datos); }
                            catch (TargetInvocationException envuelta) { ex = envuelta.InnerException; }
                            if (!(ex is AutorizacionException)) throw new Exception(caso + ": " + (ex == null ? "escribió." : ex.Message));
                            if (!ReferenceEquals(SesionOperador.Actual, entra) || !operadores.RenovarSesionServidor(entra.TokenSesionServidor)) throw new Exception(caso + ": cerró la sesión nueva.");
                        }
                        if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.Miembros WHERE id = " + Num(otro) + " AND huella " + (quitar ? "IS NOT NULL" : "IS NULL") + ";") != 1 ||
                            Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion LIKE N'SOCIO[_]%HUELLA' AND entidadId = " + Num(otro) + ";") != 0) throw new Exception(caso + ": escribió o auditó.");
                    }
                });

                Probar(resultados, "una huella pedida en una sesión no se guarda ni se quita en otra de la misma cuenta", () =>
                {
                    long otro = NuevoSocio(adminCs, "Socio Pedido 132");
                    using (SesionOperador.UsarContextoTemporal(Abrir(operadores, idOp, Usuario)))
                    {
                        long pedida = SesionOperador.Generacion;
                        if (huellas.Guardar(otro, PlantillaA + "_P", null, Version(adminCs), pedida)) throw new Exception("informó un reemplazo.");
                        string marca = huellas.ObtenerMarca(otro);
                        SesionOperador.Iniciar(Abrir(operadores, idOp, Usuario));
                        Exigir<AutorizacionException>(() => huellas.Guardar(otro, PlantillaB + "_P", marca, Version(adminCs), pedida));
                        Exigir<AutorizacionException>(() => huellas.Quitar(otro, marca, pedida));
                        if (SesionOperador.Actual == null) throw new Exception("cerró la sesión nueva.");
                    }
                    ExigirEstado(adminCs, otro, PlantillaA + "_P", 1, 0);
                    ExigirQuitada(adminCs, otro, PlantillaA + "_P", 0);
                });

                Probar(resultados, "la autorización vale solo en su sesión: ni en otra de la misma cuenta ni tras cerrarla; un cambio de rol o de clave no la invalida", () =>
                {
                    foreach (Func<OperadorAutenticado> autorizar in new Func<OperadorAutenticado>[]
                    {
                        () => Autorizacion.Exigir(PermisoOperacion.EditarSocio, "Prueba"),
                        () => Autorizacion.ValidarSinRenovar(PermisoOperacion.EditarSocio, "Prueba"),
                        () => Autorizacion.ExigirAutenticado("Prueba")
                    })
                    {
                        using (SesionOperador.UsarContextoTemporal(Abrir(operadores, idOp, Usuario)))
                        {
                            OperadorAutenticado autorizado = autorizar();
                            long generacion = SesionOperador.Generacion;
                            SesionOperador.ActualizarRolEnSesion(RolOperador.Admin);
                            SesionOperador.Iniciar(Abrir(operadores, idOp, Usuario), conservarInicioSesion: true);
                            if (SesionOperador.ObtenerGeneracionSiCoincide(autorizado) != generacion) throw new Exception("un cambio de rol o de clave la invalidó.");
                            SesionOperador.Iniciar(Abrir(operadores, idOp, Usuario));
                            if (SesionOperador.ObtenerGeneracionSiCoincide(autorizado) != 0) throw new Exception("valió en otra sesión de la misma cuenta.");
                            SesionOperador.Cerrar();
                            if (SesionOperador.ObtenerGeneracionSiCoincide(autorizado) != 0) throw new Exception("valió sin sesión.");
                        }
                    }
                });

                Probar(resultados, "la auditoría nunca contiene la plantilla ni su marca", () =>
                {
                    if (Escalar(adminCs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones a WHERE CONCAT(a.entidad, N'|', a.motivo, N'|', a.detalle) LIKE N'%PLANTILLA[_]SINTETICA%' OR EXISTS (SELECT 1 FROM dbo.Miembros m WHERE m.huella IS NOT NULL AND CHARINDEX(CONVERT(CHAR(64), HASHBYTES('SHA2_256', m.huella), 2), a.detalle) > 0);") != 0)
                        throw new Exception("la plantilla o su marca aparecieron en dbo.AuditoriaOperaciones.");
                });
            }
            finally
            {
                SesionOperador.Cerrar();
                SesionOperador.CerradorSesionServidor = null;
                SesionOperador.RenovadorSesionServidor = null;
                NotificadorCambioMiembro.OnMiembroModificado = notificadorPrev;
                Autorizacion.RestablecerValidadorPorDefecto();
            }

            return resultados;
        }

        /// <summary>Un puesto con su propia sesión de operador. Devuelve GUARDADA, REEMPLAZADA o el nombre de la excepción.</summary>
        public static string GuardarComo(string adminCs, string runtimeCs, string usuarioRuntime, string usuario, long socio, string plantilla, string marca, long version, Action trasLeer)
        {
            Operadores_conexion operadores = new Operadores_conexion(adminCs);
            long idOp = IdOperador(adminCs, usuario);
            ConfigurarSesion(operadores, idOp, usuario);
            HuellaMiembro_conexion huellas = Huellas(runtimeCs, usuarioRuntime);
            huellas.TrasLeerHuellaActual = trasLeer;
            using (SesionOperador.UsarContextoTemporal(Abrir(operadores, idOp, usuario)))
            {
                try { return huellas.Guardar(socio, plantilla, marca, version) ? "REEMPLAZADA" : "GUARDADA"; }
                catch (HuellaCambioException ex) { return ex.GetType().Name; }
                catch (Exception ex) { return ex.GetType().Name + ": " + ex.Message; }
            }
        }

        // Mismo rol de mínimos privilegios que la app (EXECUTE AS USER, sin pool).
        private static HuellaMiembro_conexion Huellas(string runtimeCs, string usuarioRuntime)
        {
            return new HuellaMiembro_conexion(runtimeCs, conn =>
            {
                using (SqlCommand cmd = new SqlCommand("EXECUTE AS USER = N'" + usuarioRuntime + "';", conn)) cmd.ExecuteNonQuery();
            });
        }

        private static void ConfigurarSesion(Operadores_conexion operadores, long idOp, string usuario)
        {
            SesionOperador.CerradorSesionServidor = t => operadores.CerrarSesionServidor(t);
            SesionOperador.RenovadorSesionServidor = t => operadores.RenovarSesionServidor(t);
            Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, usuario, "Recepcion Huella 81", RolOperador.Recepcion, true, false, DateTime.UtcNow));
        }

        private static void Probar(List<KeyValuePair<string, string>> resultados, string nombre, Action prueba)
        {
            string fallo = null;
            try { prueba(); }
            catch (Exception ex) { fallo = ex.GetBaseException().GetType().Name + ": " + ex.GetBaseException().Message; }
            resultados.Add(new KeyValuePair<string, string>(nombre, fallo));
        }

        private static OperadorAutenticado Abrir(Operadores_conexion operadores, long idOp, string usuario)
        {
            byte[] token = operadores.AbrirSesionServidor(usuario, Hash);
            if (token == null || token.Length != 32) throw new Exception("no se abrió la sesión de servidor.");
            return new OperadorAutenticado(idOp, usuario, "Recepcion Huella 81", RolOperador.Recepcion, DateTime.UtcNow, false, token);
        }

        private static T Exigir<T>(Action accion) where T : Exception
        {
            try { accion(); }
            catch (T ex) { return ex; }
            throw new Exception("se esperaba " + typeof(T).Name + ".");
        }

        private static void ExigirEstado(string cs, long socio, string plantilla, long registros, long reemplazos)
        {
            long igual = Escalar(cs, "SELECT COUNT_BIG(*) FROM dbo.Miembros WHERE id = " + Num(socio) + " AND huella = N'" + plantilla + "';");
            long reg = Escalar(cs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'SOCIO_REGISTRAR_HUELLA' AND entidadId = " + Num(socio) + ";");
            long rem = Escalar(cs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'SOCIO_REEMPLAZAR_HUELLA' AND entidadId = " + Num(socio) + ";");
            if (igual != 1 || reg != registros || rem != reemplazos)
                throw new Exception("huella esperada=" + (igual == 1) + ", registros auditados=" + reg + "/" + registros + ", reemplazos auditados=" + rem + "/" + reemplazos + ".");
        }

        // plantilla null = el socio existe y no tiene huella.
        private static void ExigirQuitada(string cs, long socio, string plantilla, long retiros)
        {
            long igual = Escalar(cs, "SELECT COUNT_BIG(*) FROM dbo.Miembros WHERE id = " + Num(socio) + " AND huella " + (plantilla == null ? "IS NULL" : "= N'" + plantilla + "'") + ";");
            long auditados = Escalar(cs, "SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'SOCIO_QUITAR_HUELLA' AND entidadId = " + Num(socio) + ";");
            if (igual != 1 || auditados != retiros) throw new Exception("huella esperada=" + (igual == 1) + ", retiros auditados=" + auditados + "/" + retiros + ".");
        }

        private static void CambiarTrigger(string cs, string definicion)
        {
            NoQuery(cs, "DROP TRIGGER dbo.TR_Miembros_VersionHuellas;");
            NoQuery(cs, definicion);
        }

        private static string Texto(string cs, string sql)
        {
            using (SqlConnection conn = new SqlConnection(cs))
            using (SqlCommand cmd = new SqlCommand(sql, conn))
            {
                conn.Open();
                return (string)cmd.ExecuteScalar();
            }
        }

        private static void EsperarBloqueo(string cs, Func<bool> terminar)
        {
            DateTime limite = DateTime.UtcNow.AddSeconds(20);
            while (!terminar() && Escalar(cs, "SELECT COUNT_BIG(*) FROM sys.dm_exec_requests WHERE blocking_session_id <> 0 AND database_id = DB_ID();") == 0)
            {
                if (DateTime.UtcNow > limite) throw new Exception("la otra operación ni terminó ni quedó esperando.");
                Thread.Sleep(25);
            }
        }

        private static void ExigirSalto(string cs, string caso, long esperado, string sql)
        {
            long antes = Version(cs);
            NoQuery(cs, sql);
            long salto = Version(cs) - antes;
            if (salto != esperado) throw new Exception(caso + ": la versión avanzó " + salto + " (esperado " + esperado + ").");
        }

        private static long Version(string cs) { return Escalar(cs, "SELECT Version FROM dbo.VersionHuellas WHERE id = 1;"); }

        private static long IdOperador(string cs, string usuario) { return Escalar(cs, "SELECT id FROM dbo.Operadores WHERE usuario = N'" + usuario + "';"); }

        private static long NuevoSocio(string cs, string nombre)
        {
            return Escalar(cs, "INSERT INTO dbo.Miembros (nombre, fechaRegistro) VALUES (N'" + nombre + "', SYSDATETIME()); SELECT CAST(SCOPE_IDENTITY() AS BIGINT);");
        }

        private static string Num(long valor) { return valor.ToString(CultureInfo.InvariantCulture); }

        private static long Escalar(string cs, string sql)
        {
            using (SqlConnection conn = new SqlConnection(cs))
            using (SqlCommand cmd = new SqlCommand(sql, conn))
            {
                conn.Open();
                return Convert.ToInt64(cmd.ExecuteScalar(), CultureInfo.InvariantCulture);
            }
        }

        private static void NoQuery(string cs, string sql)
        {
            using (SqlConnection conn = new SqlConnection(cs))
            using (SqlCommand cmd = new SqlCommand(sql, conn))
            {
                conn.Open();
                cmd.ExecuteNonQuery();
            }
        }
    }
}
'@

    # Altas, ediciones y bajas de socios y planes (#111): la sesión se revalida en la transacción que escribe y audita.
    $sesionHarnessCode = @'
using System;
using System.Collections.Generic;
using System.Data.SqlClient;
using System.Globalization;
using System.Threading;
using System.Threading.Tasks;
using Gym_System.Core;
using Gym_System.Data;

namespace Gym_System.Tests
{
    public static class SociosPlanesSesionSqlTest
    {
        private const string Usuario = "admin.sesion111";
        private const string OtroUsuario = "admin2.sesion111";
        private const string Hash = "HASH_SESION111";

        private sealed class Via
        {
            public string Nombre;
            public string Operacion; // null = la vía no audita
            public bool EsPlan;
            public Action<long> Escribir;
        }

        private static string _adminCs, _runtimeCs, _usuarioRuntime;
        private static Operadores_conexion _operadores;
        private static Action _alAbrir;
        private static long? _sesionEsperada;
        private static int _serie;

        /// <summary>Devuelve nombre de la prueba -> null si pasó, o el motivo del fallo.</summary>
        public static List<KeyValuePair<string, string>> Ejecutar(string adminCs, string runtimeCs, string usuarioRuntime)
        {
            List<KeyValuePair<string, string>> resultados = new List<KeyValuePair<string, string>>();
            _adminCs = adminCs;
            _runtimeCs = runtimeCs;
            _usuarioRuntime = usuarioRuntime;
            _operadores = new Operadores_conexion(adminCs);
            foreach (string usuario in new[] { Usuario, OtroUsuario })
            {
                NoQuery("INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) VALUES (N'" + usuario + "', N'Admin Sesion 111', N'admin', N'" + Hash + "', N'SAL_SESION111');");
            }

            Action avisoPrevio = NotificadorCambioMiembro.OnMiembroModificado;
            NotificadorCambioMiembro.OnMiembroModificado = null;
            SesionOperador.CerradorSesionServidor = t => _operadores.CerrarSesionServidor(t);
            SesionOperador.RenovadorSesionServidor = t => _operadores.RenovarSesionServidor(t);
            Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "admin", "Admin Sesion 111", RolOperador.Admin, true, false, DateTime.UtcNow));
            try
            {
                Probar(resultados, "con la sesión vigente cada vía escribe una vez, la audita con su operador y la sesión sigue abierta", via =>
                {
                    using (Sesion(Usuario))
                    {
                        long id = Preparar(via);
                        string antes = Datos();
                        long eventos = Eventos(via, id);
                        via.Escribir(id);
                        if (Datos() == antes) throw new Exception("no escribió.");
                        if (via.Operacion != null && Eventos(via, id) != eventos + 1) throw new Exception("eventos de auditoría: +" + (Eventos(via, id) - eventos) + ".");
                        if (SesionOperador.Actual == null) throw new Exception("cerró la sesión.");
                    }
                });

                foreach (bool caducada in new[] { false, true })
                {
                    Probar(resultados, "si la sesión " + (caducada ? "caduca" : "se revoca") + " en el servidor entre la comprobación y la escritura, no escribe ni audita y se cierra en el puesto", via =>
                    {
                        using (Sesion(Usuario))
                        {
                            long id = Preparar(via);
                            string antes = Todo();
                            byte[] token = SesionOperador.Actual.TokenSesionServidor;
                            _alAbrir = () =>
                            {
                                if (caducada) NoQuery("UPDATE dbo.SesionesOperador SET EmitidaUtc = DATEADD(HOUR, -1, SYSUTCDATETIME()), ExpiraUtc = DATEADD(SECOND, -1, SYSUTCDATETIME()) WHERE OperadorId = " + Num(IdOperador(Usuario)) + " AND CerradaUtc IS NULL;");
                                else _operadores.CerrarSesionServidor(token);
                            };
                            ExigirRechazo<AutorizacionException>(() => via.Escribir(id), antes);
                            if (SesionOperador.Actual != null) throw new Exception("la sesión local siguió abierta.");
                        }
                    });
                }

                // También con la misma cuenta: su sesión nueva no confirma lo que pidió la anterior.
                foreach (string quien in new[] { OtroUsuario, Usuario })
                {
                    string relevo = quien == Usuario ? "la misma cuenta abre otra sesión" : "entra otro operador";
                    Probar(resultados, "si " + relevo + " entre la comprobación y la escritura, no escribe ni audita y no le cierra la sesión", via =>
                    {
                        using (Sesion(Usuario))
                        {
                            long id = Preparar(via);
                            string antes = Todo();
                            OperadorAutenticado entra = Abrir(quien);
                            _alAbrir = () => SesionOperador.Iniciar(entra);
                            ExigirRechazo<AutorizacionException>(() => via.Escribir(id), antes);
                            ExigirVigente(entra);
                        }
                    });

                    Probar(resultados, "si " + relevo + " con la escritura ya en curso, se revierte antes del COMMIT", via =>
                    {
                        using (Sesion(Usuario))
                        using (SqlConnection conn = new SqlConnection(_adminCs))
                        {
                            long id = Preparar(via);
                            string antes = Todo();
                            OperadorAutenticado entra = Abrir(quien);
                            conn.Open();
                            using (SqlTransaction tx = conn.BeginTransaction())
                            {
                                // Detiene la escritura en su tabla, con la sesión ya revalidada en el servidor.
                                using (SqlCommand cmd = new SqlCommand("SELECT COUNT(*) FROM " + (via.EsPlan ? "dbo.Membresias" : "dbo.Miembros") + " WITH (TABLOCKX, HOLDLOCK);", conn, tx)) cmd.ExecuteScalar();
                                Task<Exception> escritura = Task.Run(() => Error(() => via.Escribir(id)));
                                EsperarBloqueo(escritura);
                                SesionOperador.Iniciar(entra);
                                tx.Rollback();
                                if (!escritura.Wait(TimeSpan.FromSeconds(40))) throw new Exception("la escritura no terminó.");
                                ExigirTipo<AutorizacionException>(escritura.Result);
                            }
                            if (Todo() != antes) throw new Exception("escribió o auditó.");
                            ExigirVigente(entra);
                        }
                    });

                    Probar(resultados, "si " + relevo + " entre pulsar y ejecutar, no escribe ni audita y no le cierra la sesión", via =>
                    {
                        using (Sesion(Usuario))
                        {
                            long id = Preparar(via);
                            string antes = Todo();
                            OperadorAutenticado entra = Abrir(quien);
                            _sesionEsperada = SesionOperador.Generacion;
                            SesionOperador.Iniciar(entra);
                            try { ExigirRechazo<AutorizacionException>(() => via.Escribir(id), antes); }
                            finally { _sesionEsperada = null; }
                            ExigirVigente(entra);
                        }
                    });
                }

                Probar(resultados, "bloquea la sesión antes que al socio o al plan, igual que cobro, huella y limpieza", via =>
                {
                    using (Sesion(Usuario))
                    using (SqlConnection conn = new SqlConnection(_adminCs))
                    {
                        long id = Preparar(via);
                        conn.Open();
                        using (SqlTransaction tx = conn.BeginTransaction())
                        {
                            using (SqlCommand cmd = new SqlCommand("SELECT COUNT(*) FROM dbo.Operadores WITH (UPDLOCK, HOLDLOCK) WHERE id = " + Num(IdOperador(Usuario)) + ";", conn, tx)) cmd.ExecuteScalar();
                            Task<Exception> escritura = Task.Run(() => Error(() => via.Escribir(id)));
                            EsperarBloqueo(escritura);
                            // Mientras espera a la sesión no retiene ninguna fila de negocio.
                            using (SqlCommand cmd = new SqlCommand("SET LOCK_TIMEOUT 2000; SELECT (SELECT COUNT(*) FROM dbo.Miembros WITH (TABLOCKX)) + (SELECT COUNT(*) FROM dbo.Membresias WITH (TABLOCKX));", conn, tx)) cmd.ExecuteScalar();
                            tx.Rollback();
                            if (!escritura.Wait(TimeSpan.FromSeconds(40))) throw new Exception("la escritura no terminó.");
                            if (escritura.Result != null) throw escritura.Result;
                        }
                    }
                });

                Probar(resultados, "si falta dbo.usp_SesionOperador_VerificarVigente falla cerrado con EsquemaIncompletoException, como los cobros", via =>
                {
                    using (Sesion(Usuario))
                    {
                        long id = Preparar(via);
                        string antes = Todo();
                        NoQuery("EXEC sys.sp_rename N'dbo.usp_SesionOperador_VerificarVigente', N'usp_SesionOperador_VerificarVigente_oculto';");
                        try { ExigirRechazo<EsquemaIncompletoException>(() => via.Escribir(id), antes); }
                        finally { NoQuery("EXEC sys.sp_rename N'dbo.usp_SesionOperador_VerificarVigente_oculto', N'usp_SesionOperador_VerificarVigente';"); }
                        if (SesionOperador.Actual == null) throw new Exception("cerró la sesión.");
                    }
                });

                Probar(resultados, "un fallo al avisar del cambio, ya confirmado, no se presenta como una operación fallida", via =>
                {
                    using (Sesion(Usuario))
                    {
                        long id = Preparar(via);
                        string antes = Datos();
                        NotificadorCambioMiembro.OnMiembroModificado = () => { throw new ApplicationException("aviso"); };
                        try { via.Escribir(id); }
                        finally { NotificadorCambioMiembro.OnMiembroModificado = null; }
                        if (Datos() == antes) throw new Exception("no escribió.");
                    }
                });

                ProbarUna(resultados, "el formulario de alta no registra al socio a nombre de quien entra después de pedirlo", () =>
                {
                    using (Sesion(Usuario))
                    {
                        string antes = Todo();
                        OperadorAutenticado entra = Abrir(OtroUsuario);
                        // El reloj se consulta entre la autorización del formulario y la del repositorio.
                        MiembrosRegistroServicio alta = new MiembrosRegistroServicio(Socios(), () => { SesionOperador.Iniciar(entra); return DateTime.Now; });
                        ExigirRechazo<AutorizacionException>(() => alta.RegistrarAlta("Socio Relevo 111", "5550000111", "Calle 111", "30"), antes);
                        if (alta.AltaConfirmada) throw new Exception("dio el alta por confirmada.");
                        ExigirVigente(entra);
                    }
                });

                ProbarUna(resultados, "un guardado pedido en una sesión no se hace en otra de la misma cuenta, y el aviso dice que no se guardó y hay que volver a capturarlo", () =>
                {
                    long id = NuevoSocio();
                    foreach (Func<long, MiembroGuardadoResultado> guardar in new Func<long, MiembroGuardadoResultado>[]
                    {
                        pedida => new MiembrosRegistroServicio(Socios()).RegistrarAlta("Socio Relevo 111", "5550000111", "Calle 111", "30", sesionEsperada: pedida),
                        pedida => new MiembrosRegistroServicio(Socios()).GuardarEdicion(id, "Socio Relevo 111", "5550000111", "Calle 111", "30", sesionEsperada: pedida)
                    })
                    {
                        using (Sesion(Usuario))
                        {
                            string antes = Todo();
                            long pedida = SesionOperador.Generacion;
                            SesionOperador.Iniciar(Abrir(Usuario));
                            Exception ex = Error(() => guardar(pedida));
                            ExigirTipo<AutorizacionException>(ex);
                            if (Todo() != antes) throw new Exception("escribió o auditó.");
                            string aviso = MiembrosRegistroServicio.MensajeNoGuardado((AutorizacionException)ex, pedida);
                            if (!aviso.StartsWith("No se guardó") || !aviso.Contains("volver a capturar")) throw new Exception("aviso: " + aviso);
                            // Con la misma sesión abierta (sin permiso) los datos siguen en la ventana.
                            if (MiembrosRegistroServicio.MensajeNoGuardado((AutorizacionException)ex, SesionOperador.Generacion).Contains("volver a capturar")) throw new Exception("pide volver a capturar sin haber cambiado de sesión.");
                        }
                    }
                });

                ProbarUna(resultados, "el formulario de alta y el de edición no dicen «no se pudo confirmar» cuando la sesión se rechazó o falta la 008", () =>
                {
                    long id = NuevoSocio();
                    MiembroDatosOriginales originales = new MiembroDatosOriginales("Otro", "5550000000", "Calle", "20", 20);
                    foreach (bool sinProcedimiento in new[] { false, true })
                    foreach (Func<MiembroGuardadoResultado> guardar in new Func<MiembroGuardadoResultado>[]
                    {
                        () => new MiembrosRegistroServicio(Socios()).RegistrarAlta("Socio Rechazo 111", "5550000111", "Calle 111", "30"),
                        () => new MiembrosRegistroServicio(Socios()).GuardarEdicion(id, "Socio Rechazo 111", "5550000111", "Calle 111", "30"),
                        () => new MiembrosRegistroServicio(Socios()).GuardarEdicion(id, "Socio Rechazo 111", "5550000111", "Calle 111", "30", originales)
                    })
                    {
                        using (Sesion(Usuario))
                        {
                            string antes = Todo();
                            byte[] token = SesionOperador.Actual.TokenSesionServidor;
                            if (sinProcedimiento) NoQuery("EXEC sys.sp_rename N'dbo.usp_SesionOperador_VerificarVigente', N'usp_SesionOperador_VerificarVigente_oculto';");
                            else _alAbrir = () => _operadores.CerrarSesionServidor(token);
                            try
                            {
                                if (sinProcedimiento) ExigirRechazo<EsquemaIncompletoException>(() => guardar(), antes);
                                else ExigirRechazo<AutorizacionException>(() => guardar(), antes);
                            }
                            finally
                            {
                                if (sinProcedimiento) NoQuery("EXEC sys.sp_rename N'dbo.usp_SesionOperador_VerificarVigente_oculto', N'usp_SesionOperador_VerificarVigente';");
                            }
                        }
                    }
                });
            }
            finally
            {
                _alAbrir = null;
                SesionOperador.Cerrar();
                SesionOperador.CerradorSesionServidor = null;
                SesionOperador.RenovadorSesionServidor = null;
                NotificadorCambioMiembro.OnMiembroModificado = avisoPrevio;
                Autorizacion.RestablecerValidadorPorDefecto();
            }

            return resultados;
        }

        private static IEnumerable<Via> Vias()
        {
            yield return new Via { Nombre = "alta de socio", Operacion = "SOCIO_CREAR", Escribir = id => Socios().InsertarMiembro(new Miembros_agregar { Nombre = "Socio Alta 111", Telefono = "5550000111", Direccion = "Calle 111", Edad = 30, FechaRegistro = DateTime.Now }) };
            yield return new Via { Nombre = "edición completa de socio", Operacion = "SOCIO_EDITAR", Escribir = id => Socios().ActualizarMiembro(new Miembros_agregar { id = id, Nombre = "Socio Editado 111", Telefono = "5550000112", Direccion = "Calle 112", Edad = 31 }) };
            yield return new Via { Nombre = "edición parcial de socio", Operacion = "SOCIO_EDITAR", Escribir = id => Socios().ActualizarMiembroCampos(new MiembroEdicionSolicitud { IdUsuario = id, ActualizarTelefono = true, Telefono = "5550000113" }) };
            yield return new Via { Nombre = "eliminar socio", Operacion = "SOCIO_ELIMINAR", Escribir = id => { if (!Socios().EliminarUsuario(id)) throw new Exception("no eliminó."); } };
            yield return new Via { Nombre = "actualización masiva de estados", Operacion = "SOCIO_ACTUALIZAR_ESTADOS_MASIVO", Escribir = id => Socios().ActualizarEstadosMasivo() };
            yield return new Via { Nombre = "estado de un socio", Escribir = id => Socios().ActualizarEstadoMiembro(id, "Suspendido") };
            yield return new Via { Nombre = "alta de plan", Operacion = "PLAN_CREAR", EsPlan = true, Escribir = id => { if (!Planes().InsertarMembresia(new Membresias_agregar(0, "Plan Alta 111", 1, 500m, "Meses"))) throw new Exception("no creó."); } };
            yield return new Via { Nombre = "edición de plan", Operacion = "PLAN_EDITAR", EsPlan = true, Escribir = id => { if (!Planes().EditarMembresia(new Membresias_agregar(id, "Plan Editado 111", 2, 600m, "Meses"))) throw new Exception("no editó."); } };
            yield return new Via { Nombre = "retiro de plan", Operacion = "PLAN_RETIRAR", EsPlan = true, Escribir = id => { if (!Planes().RetirarMembresia(id)) throw new Exception("no retiró."); } };
        }

        private static void Probar(List<KeyValuePair<string, string>> resultados, string nombre, Action<Via> prueba)
        {
            ProbarUna(resultados, nombre, () =>
            {
                List<string> fallos = new List<string>();
                foreach (Via via in Vias())
                {
                    _alAbrir = null;
                    try { prueba(via); }
                    catch (Exception ex) { fallos.Add(via.Nombre + ": " + ex.GetBaseException().Message); }
                }
                if (fallos.Count > 0) throw new Exception(string.Join(" | ", fallos));
            });
        }

        private static void ProbarUna(List<KeyValuePair<string, string>> resultados, string nombre, Action prueba)
        {
            string fallo = null;
            _alAbrir = null;
            try { prueba(); }
            catch (Exception ex) { fallo = ex.GetBaseException().Message; }
            resultados.Add(new KeyValuePair<string, string>(nombre, fallo));
        }

        // Mismo rol de mínimos privilegios que la app (EXECUTE AS USER, sin pool). _alAbrir se ejecuta con la operación ya autorizada.
        private static void AlAbrir(SqlConnection conn)
        {
            using (SqlCommand cmd = new SqlCommand("EXECUTE AS USER = N'" + _usuarioRuntime + "';", conn)) cmd.ExecuteNonQuery();
            Action accion = _alAbrir;
            _alAbrir = null;
            if (accion != null) accion();
        }

        private static Miembro_Conexion Socios() { return new Miembro_Conexion(_runtimeCs, AlAbrir) { SesionEsperada = _sesionEsperada }; }

        private static Membresias_conexion Planes() { return new Membresias_conexion(_runtimeCs, AlAbrir) { SesionEsperada = _sesionEsperada }; }

        private static IDisposable Sesion(string usuario) { return SesionOperador.UsarContextoTemporal(Abrir(usuario)); }

        private static OperadorAutenticado Abrir(string usuario)
        {
            byte[] token = _operadores.AbrirSesionServidor(usuario, Hash);
            if (token == null || token.Length != 32) throw new Exception("no se abrió la sesión de servidor.");
            return new OperadorAutenticado(IdOperador(usuario), usuario, "Admin Sesion 111", RolOperador.Admin, DateTime.UtcNow, false, token);
        }

        private static long Preparar(Via via)
        {
            return via.EsPlan
                ? Escalar("INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES (N'Plan " + (++_serie) + "', 1, 500, N'Meses'); SELECT CAST(SCOPE_IDENTITY() AS BIGINT);")
                : NuevoSocio();
        }

        // Vencido y «Activo»: la actualización masiva tiene algo que cambiar.
        private static long NuevoSocio()
        {
            return Escalar("INSERT INTO dbo.Miembros (nombre, estado, fechaRegistro, fechaInicio, fechaFin) VALUES (N'Socio " + (++_serie) + "', N'Activo', SYSDATETIME(), '20260101', '20260201'); SELECT CAST(SCOPE_IDENTITY() AS BIGINT);");
        }

        private static void ExigirRechazo<T>(Action accion, string antes) where T : Exception
        {
            ExigirTipo<T>(Error(accion));
            if (Todo() != antes) throw new Exception("escribió o auditó.");
        }

        private static void ExigirTipo<T>(Exception ex) where T : Exception
        {
            if (!(ex is T)) throw new Exception("se esperaba " + typeof(T).Name + " y " + (ex == null ? "no hubo error." : "hubo " + ex.GetType().Name + ": " + ex.Message));
        }

        private static void ExigirVigente(OperadorAutenticado entro)
        {
            if (!ReferenceEquals(SesionOperador.Actual, entro) || !_operadores.RenovarSesionServidor(entro.TokenSesionServidor)) throw new Exception("la sesión de quien entró no siguió abierta.");
        }

        private static Exception Error(Action accion)
        {
            try { accion(); return null; }
            catch (Exception ex) { return ex; }
        }

        private static void EsperarBloqueo(Task tarea)
        {
            DateTime limite = DateTime.UtcNow.AddSeconds(20);
            while (Escalar("SELECT COUNT_BIG(*) FROM sys.dm_exec_requests WHERE blocking_session_id <> 0 AND database_id = DB_ID();") == 0)
            {
                if (tarea.IsCompleted || DateTime.UtcNow > limite) throw new Exception("la escritura no quedó esperando.");
                Thread.Sleep(25);
            }
        }

        private static long Eventos(Via via, long id)
        {
            bool sinEntidad = via.Operacion == "SOCIO_CREAR" || via.Operacion == "PLAN_CREAR" || via.Operacion == "SOCIO_ACTUALIZAR_ESTADOS_MASIVO";
            return Escalar("SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion = N'" + via.Operacion + "' AND resultado = N'EXITOSO' AND operadorUsuario = N'" + Usuario + "'" + (sinEntidad ? "" : " AND entidadId = " + Num(id)) + ";");
        }

        private static string Datos()
        {
            return Texto("SELECT CONCAT((SELECT * FROM dbo.Miembros ORDER BY id FOR XML PATH('m')), (SELECT * FROM dbo.Membresias ORDER BY id FOR XML PATH('p')));");
        }

        // Los intentos rechazados sí pueden auditar el bloqueo de la sesión: solo se cuentan las escrituras de socios y planes.
        private static string Todo()
        {
            return Datos() + Num(Escalar("SELECT COUNT_BIG(*) FROM dbo.AuditoriaOperaciones WHERE operacion LIKE N'SOCIO[_]%' OR operacion LIKE N'PLAN[_]%';"));
        }

        private static long IdOperador(string usuario) { return Escalar("SELECT id FROM dbo.Operadores WHERE usuario = N'" + usuario + "';"); }

        private static string Num(long valor) { return valor.ToString(CultureInfo.InvariantCulture); }

        private static string Texto(string sql) { return Convert.ToString(Valor(sql), CultureInfo.InvariantCulture); }

        private static long Escalar(string sql) { return Convert.ToInt64(Valor(sql), CultureInfo.InvariantCulture); }

        private static void NoQuery(string sql) { Valor(sql); }

        private static object Valor(string sql)
        {
            using (SqlConnection conn = new SqlConnection(_adminCs))
            using (SqlCommand cmd = new SqlCommand(sql, conn))
            {
                conn.Open();
                return cmd.ExecuteScalar();
            }
        }
    }
}
'@

    $coreDir = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core"
    $huellaHarnessPath = Join-Path $tempDir "HuellaSocioSqlTest.cs"
    $sesionHarnessPath = Join-Path $tempDir "SociosPlanesSesionSqlTest.cs"
    $sourceFiles = @(
        (Join-Path $coreDir "Membresias_agregar.cs"),
        (Join-Path $coreDir "Membresias_conexion.cs"),
        (Join-Path $coreDir "Visitas_agregar.cs"),
        (Join-Path $coreDir "Visitas_conexion.cs"),
        (Join-Path $coreDir "Miembros_agregar.cs"),
        (Join-Path $coreDir "Miembros_Conexion.cs"),
        (Join-Path $coreDir "LimpiezaSocios.cs"),
        (Join-Path $coreDir "HuellaMiembro_conexion.cs"),
        (Join-Path $coreDir "Pagos_agregar.cs"),
        (Join-Path $coreDir "Pagos_conexion.cs"),
        (Join-Path $coreDir "VigenciaCalculador.cs"),
        (Join-Path $coreDir "NotificadorCambioMiembro.cs")
    ) + ($segCsFiles | ForEach-Object { $_.FullName }) + @($harnessPath, $huellaHarnessPath, $sesionHarnessPath)

    try {
        [System.IO.File]::WriteAllText($harnessPath, $harnessCode, (New-Object System.Text.UTF8Encoding($false)))
        [System.IO.File]::WriteAllText($huellaHarnessPath, $huellaHarnessCode, (New-Object System.Text.UTF8Encoding($false)))
        [System.IO.File]::WriteAllText($sesionHarnessPath, $sesionHarnessCode, (New-Object System.Text.UTF8Encoding($false)))
        $cscArgs = @("/nologo", "/target:library", "/out:$tempDll", "/r:System.dll", "/r:System.Data.dll", "/r:System.Configuration.dll", "/r:System.Xml.dll", "/r:System.Core.dll") + $sourceFiles
        $compileOut = & $cscExe @cscArgs 2>&1
        if (Test-Path -LiteralPath $tempDll) {
            $bytes = [System.IO.File]::ReadAllBytes($tempDll)
            $compiledAssembly = [System.Reflection.Assembly]::Load($bytes)
            # Segunda copia con sus propios estáticos (sesión de operador): hace de otro puesto en la sección 5.
            $otroPuestoAssembly = [System.Reflection.Assembly]::Load($bytes)
            Assert-Check "Compilación en fresco de Gym_System.Core completo + Seguridad" $true "Compilado con $cscExe"
        } else {
            Assert-Check "Compilación en fresco de Gym_System.Core completo + Seguridad" $false "Error de compilación: $($compileOut -join '; ')"
        }
    } catch {
        Assert-Check "Compilación en fresco de Gym_System.Core completo + Seguridad" $false "Excepción al compilar: $($_.Exception.Message)"
    } finally {
        Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

if ($null -ne $compiledAssembly) {
    try {
        $runnerType = $compiledAssembly.GetType("Gym_System.Tests.SeguridadSuiteRunner")
        $fallos = $runnerType.GetMethod("EjecutarTodas").Invoke($null, $null)
        Assert-Check "Suite Core completa (8 bloqueantes Sol r1 + 6 hallazgos Sol r2 + menores)" ($fallos.Count -eq 0) `
            $(if ($fallos.Count -eq 0) { "Todos los escenarios pasaron: PBKDF2 600k, anti fuerza bruta, repos internal, SqlException en autorización de Visitas, ActualizarEstadosMasivo, corte trimestral por id/fecha, revocación en vivo, concurrencia último admin y expiración 10 min en Core" } else { "Fallos: $($fallos -join ' | ')" })
    } catch {
        Assert-Check "Suite Core completa (8 bloqueantes Sol r1 + 6 hallazgos Sol r2 + menores)" $false "Excepción en ejecución: $($_.Exception.Message)"
    }
}

# ---------------------------------------------------------
# 3. Prueba en tiempo de ejecución de cierre de formularios WinForms modales con ShowDialog() (Sol r2 #3 / Issue #30 #2)
# ---------------------------------------------------------
Write-Host "`n--- Sección 3: Cierre de Formularios WinForms Modales (ShowDialog) al Bloquear ---" -ForegroundColor Yellow

if ($cscExe -and (Test-Path -LiteralPath $registroFormsCsPath)) {
    $wfTempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("WinFormsLockTests_" + [System.Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $wfTempDir -Force | Out-Null
    $wfHarnessPath = Join-Path $wfTempDir "WinFormsLockHarness.cs"
    $wfDll = Join-Path $wfTempDir "WinFormsLockTests.dll"
    $wfCode = @'
using System;
using System.Collections.Generic;
using System.Threading;
using System.Windows.Forms;
using System.Windows.Threading;
using Sistema_Gimnasio.Seguridad;

namespace Gym_System.Tests
{
    public static class WinFormsLockRunner
    {
        public static List<string> Ejecutar()
        {
            List<string> fallos = new List<string>();
            Exception errorSta = null;

            Thread sta = new Thread(() =>
            {
                try
                {
                    ProbarModalShowDialog("FormEditarSim", probarLoginDiferido: false, fallos: fallos);
                    ProbarModalShowDialog("FormAgregarSim", probarLoginDiferido: true, fallos: fallos);
                }
                catch (Exception ex)
                {
                    errorSta = ex;
                }
                finally
                {
                    try
                    {
                        Dispatcher current = Dispatcher.FromThread(Thread.CurrentThread);
                        if (current != null && !current.HasShutdownStarted && !current.HasShutdownFinished)
                        {
                            current.InvokeShutdown();
                        }
                    }
                    catch
                    {
                    }
                }
            });

            sta.SetApartmentState(ApartmentState.STA);
            sta.Start();
            if (!sta.Join(15000))
            {
                fallos.Add("Timeout (15s) en prueba STA WinForms con ShowDialog().");
            }

            if (errorSta != null)
            {
                fallos.Add("Excepción en prueba STA WinForms: " + errorSta.Message);
            }

            return fallos;
        }

        private static void ProbarModalShowDialog(string nombre, bool probarLoginDiferido, List<string> fallos)
        {
            using (Form formSim = new Form
            {
                Text = nombre,
                ShowInTaskbar = false,
                Opacity = 0,
                StartPosition = FormStartPosition.Manual,
                Left = -2000,
                Top = -2000,
                Width = 200,
                Height = 120
            })
            using (System.Windows.Forms.Timer timerBloqueo = new System.Windows.Forms.Timer { Interval = 50 })
            using (System.Windows.Forms.Timer timerWatchdog = new System.Windows.Forms.Timer { Interval = 5000 })
            {
                bool eraModal = false;
                bool eraVisibleAntes = false;
                int registradosAntes = 0;
                int cerrados = 0;
                bool visibleDespuesDeCerrar = true;
                bool cerradoEvento = false;
                bool showDialogTermino = false;
                bool loginEjecutado = false;
                bool showDialogYaTerminoAlAbrirLogin = false;
                bool visibleAlAbrirLogin = true;

                formSim.FormClosed += (s, e) => cerradoEvento = true;
                RegistroFormulariosAbiertos.Registrar(formSim);

                timerBloqueo.Tick += (s, e) =>
                {
                    timerBloqueo.Stop();
                    eraModal = formSim.Modal;
                    eraVisibleAntes = formSim.Visible;
                    registradosAntes = RegistroFormulariosAbiertos.CantidadRegistrados;

                    cerrados = RegistroFormulariosAbiertos.CerrarTodos();
                    visibleDespuesDeCerrar = !formSim.IsDisposed && formSim.Visible;

                    if (probarLoginDiferido)
                    {
                        Dispatcher.CurrentDispatcher.BeginInvoke(
                            DispatcherPriority.Normal,
                            new Action(() =>
                            {
                                loginEjecutado = true;
                                showDialogYaTerminoAlAbrirLogin = showDialogTermino;
                                visibleAlAbrirLogin = !formSim.IsDisposed && formSim.Visible;
                            }));
                    }
                };

                timerWatchdog.Tick += (s, e) =>
                {
                    timerWatchdog.Stop();
                    if (!formSim.IsDisposed)
                    {
                        formSim.DialogResult = DialogResult.Abort;
                        formSim.Visible = false;
                        formSim.Close();
                    }
                };

                formSim.Shown += (s, e) =>
                {
                    timerWatchdog.Start();
                    timerBloqueo.Start();
                };

                DialogResult resultado = formSim.ShowDialog();
                showDialogTermino = true;
                timerBloqueo.Stop();
                timerWatchdog.Stop();

                if (probarLoginDiferido)
                {
                    DispatcherFrame frame = new DispatcherFrame();
                    Dispatcher.CurrentDispatcher.BeginInvoke(
                        DispatcherPriority.Background,
                        new Action(() => frame.Continue = false));
                    Dispatcher.PushFrame(frame);
                }

                if (!eraModal || !eraVisibleAntes || registradosAntes != 1)
                {
                    fallos.Add(nombre + ": el diálogo no arrancó modal/visible/registrado (modal=" + eraModal + ", visibleAntes=" + eraVisibleAntes + ", registrados=" + registradosAntes + ").");
                }

                if (cerrados < 1 || visibleDespuesDeCerrar || resultado != DialogResult.Cancel || !cerradoEvento || RegistroFormulariosAbiertos.CantidadRegistrados != 0)
                {
                    fallos.Add(nombre + ": CerrarTodos no ocultó y cerró el diálogo ShowDialog() de inmediato (cerrados=" + cerrados + ", visibleDespues=" + visibleDespuesDeCerrar + ", resultado=" + resultado + ", closed=" + cerradoEvento + ", restantes=" + RegistroFormulariosAbiertos.CantidadRegistrados + ").");
                }

                if (probarLoginDiferido && (!loginEjecutado || !showDialogYaTerminoAlAbrirLogin || visibleAlAbrirLogin))
                {
                    fallos.Add(nombre + ": el login diferido con BeginInvoke no esperó a que ShowDialog() terminara con el formulario oculto (ejecutado=" + loginEjecutado + ", terminoAntes=" + showDialogYaTerminoAlAbrirLogin + ", visibleAlAbrirLogin=" + visibleAlAbrirLogin + ").");
                }
            }
        }
    }
}
'@
    try {
        Add-Type -AssemblyName WindowsBase
        $windowsBasePath = [System.Windows.Threading.Dispatcher].Assembly.Location
        [System.IO.File]::WriteAllText($wfHarnessPath, $wfCode, (New-Object System.Text.UTF8Encoding($false)))
        $wfOut = & $cscExe /nologo /target:library "/out:$wfDll" /r:System.dll /r:System.Windows.Forms.dll "/r:$windowsBasePath" "$registroFormsCsPath" "$wfHarnessPath" 2>&1
        if (Test-Path -LiteralPath $wfDll) {
            $wfAsm = [System.Reflection.Assembly]::Load([System.IO.File]::ReadAllBytes($wfDll))
            $wfFallos = $wfAsm.GetType("Gym_System.Tests.WinFormsLockRunner").GetMethod("Ejecutar").Invoke($null, $null)
            Assert-Check "Sol r2 #3 / Issue #30 #2: RegistroFormulariosAbiertos oculta y cierra diálogos WinForms ShowDialog() antes del login" ($wfFallos.Count -eq 0) `
                $(if ($wfFallos.Count -eq 0) { "FormEditar/FormAgregar simulados abiertos con ShowDialog() se ocultaron (Visible=false), devolvieron Cancel y permitieron login diferido con BeginInvoke" } else { "Fallos: $($wfFallos -join ' | ')" })
        } else {
            Assert-Check "Sol r2 #3 / Issue #30 #2: Compilación de RegistroFormulariosAbiertos" $false "Error: $($wfOut -join '; ')"
        }
    } catch {
        Assert-Check "Sol r2 #3 / Issue #30 #2: Prueba WinForms ShowDialog() RegistroFormulariosAbiertos" $false "Excepción: $($_.Exception.Message)"
    } finally {
        Remove-Item -LiteralPath $wfTempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ---------------------------------------------------------
# 4. Prueba de integración opcional con SQL Server aislado (privilegios mínimos rl_GymAppRuntime)
# ---------------------------------------------------------
Write-Host "`n--- Sección 4: Prueba SQL Opcional (Conexión y Privilegios Mínimos de rl_GymAppRuntime) ---" -ForegroundColor Yellow

if ([string]::IsNullOrWhiteSpace($SqlServerInstance)) {
    if ($RequireSql) {
        Assert-Check "Parámetro -SqlServerInstance requerido" $false "Se especificó -RequireSql pero falta -SqlServerInstance (ej. '.\SQLEXPRESS01')"
    } else {
        Write-Host "[SKIP] Prueba SQL de privilegios mínimos omitida (no se indicó -SqlServerInstance). Para ejecutarla en Windows con SQL Server:" -ForegroundColor DarkYellow
        Write-Host "       powershell -NoProfile -ExecutionPolicy Bypass -File scripts/test-operadores-auditoria.ps1 -SqlServerInstance '.\SQLEXPRESS01' -RequireSql" -ForegroundColor DarkYellow
    }
} else {
    $testDbName = if ([string]::IsNullOrWhiteSpace($DatabaseName)) {
        "SistemaGimnasio_TestSeguridad_" + [System.Guid]::NewGuid().ToString("N").Substring(0, 8)
    } else {
        $DatabaseName.Trim()
    }

    if ($testDbName -ieq "SistemaGimnasio" -or $testDbName -ieq "[SistemaGimnasio]") {
        Assert-Check "Guardrail de base aislada" $false "Prohibido ejecutar pruebas de integración sobre la base de producción 'SistemaGimnasio'."
    } else {
        $runtimeLogin = "GymAppRuntimeTest_" + [System.Guid]::NewGuid().ToString("N").Substring(0, 8)
        $runtimePassword = "GymTest#2026!" + [System.Guid]::NewGuid().ToString("N").Substring(0, 8)

        $masterConnBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
        $masterConnBuilder["Data Source"] = $SqlServerInstance
        $masterConnBuilder["Initial Catalog"] = "master"
        $masterConnBuilder["Integrated Security"] = $true
        $masterConnBuilder["Connect Timeout"] = 10
        $masterConnBuilder["TrustServerCertificate"] = $true

        $testConnBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
        $testConnBuilder["Data Source"] = $SqlServerInstance
        $testConnBuilder["Initial Catalog"] = $testDbName
        $testConnBuilder["Integrated Security"] = $true
        $testConnBuilder["Connect Timeout"] = 10
        $testConnBuilder["TrustServerCertificate"] = $true

        $impersonatedConnBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($testConnBuilder.ConnectionString)
        $impersonatedConnBuilder["Pooling"] = $false

        $runtimeConnBuilder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
        $runtimeConnBuilder["Data Source"] = $SqlServerInstance
        $runtimeConnBuilder["Initial Catalog"] = $testDbName
        $runtimeConnBuilder["Integrated Security"] = $false
        $runtimeConnBuilder["User ID"] = $runtimeLogin
        $runtimeConnBuilder["Password"] = $runtimePassword
        $runtimeConnBuilder["Connect Timeout"] = 10
        $runtimeConnBuilder["TrustServerCertificate"] = $true

        $dbCreated = $false
        $loginCreated = $false
        $isIntegratedOnly = $false
        $seededOpId = 0L

        try {
            $masterConn = New-Object System.Data.SqlClient.SqlConnection($masterConnBuilder.ConnectionString)
            $masterConn.Open()
            try {
                $cmdIntOnly = $masterConn.CreateCommand()
                $cmdIntOnly.CommandText = "SELECT CAST(SERVERPROPERTY('IsIntegratedSecurityOnly') AS INT);"
                $isIntegratedOnly = ([int]$cmdIntOnly.ExecuteScalar() -eq 1)

                $cmdCreateDb = $masterConn.CreateCommand()
                $cmdCreateDb.CommandText = "CREATE DATABASE [$testDbName];"
                [void]$cmdCreateDb.ExecuteNonQuery()
                $dbCreated = $true

                $cmdCreateLogin = $masterConn.CreateCommand()
                $cmdCreateLogin.CommandText = "CREATE LOGIN [$runtimeLogin] WITH PASSWORD = N'$runtimePassword', CHECK_POLICY = ON, CHECK_EXPIRATION = OFF;"
                [void]$cmdCreateLogin.ExecuteNonQuery()
                $loginCreated = $true
            } finally {
                $masterConn.Close()
                $masterConn.Dispose()
            }

            $setupConn = New-Object System.Data.SqlClient.SqlConnection($testConnBuilder.ConnectionString)
            $setupConn.Open()
            try {
                # Crear tablas base + aplicar migración 002 + aplicar Configure-SqlLeastPrivilege.sql
                $cmdBase = $setupConn.CreateCommand()
                $cmdBase.CommandText = @"
CREATE TABLE dbo.Membresias (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, nombre NVARCHAR(100) NOT NULL, duracion INT NOT NULL, precio DECIMAL(10,2) NOT NULL, unidadDuracion NVARCHAR(20) NOT NULL, activa BIT NOT NULL DEFAULT (1), fechaRetiro DATETIME NULL);
CREATE TABLE dbo.Miembros (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, nombre NVARCHAR(100) NOT NULL, telefono NVARCHAR(20) NULL, direccion NVARCHAR(200) NULL, edad INT NULL, estado NVARCHAR(20) NULL DEFAULT ('Activo'), fechaRegistro DATETIME NOT NULL, fechaInicio DATETIME NULL, fechaFin DATETIME NULL, idMembresia BIGINT NULL, huella NVARCHAR(MAX) NULL);
CREATE TABLE dbo.Pagos (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, IdMembresia BIGINT NOT NULL, Fecha DATETIME NOT NULL, Monto DECIMAL(10,2) NOT NULL);
CREATE TABLE dbo.Visitas (id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY, nombre NVARCHAR(100) NOT NULL, fecha DATETIME NOT NULL, precio DECIMAL(10,2) NOT NULL);
"@
                [void]$cmdBase.ExecuteNonQuery()

                # Simular esquema previo intermedio (AuditoriaArchivoTrimestral sin hastaAuditoriaId y con revisión existente)
                # para verificar que la migración 002 evita Msg 207, rellena hastaAuditoriaId y es idempotente.
                $cmdLegacy = $setupConn.CreateCommand()
                $cmdLegacy.CommandText = @"
CREATE TABLE dbo.Operadores (
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    usuario NVARCHAR(50) NOT NULL UNIQUE,
    nombreCompleto NVARCHAR(120) NOT NULL,
    rol NVARCHAR(20) NOT NULL,
    claveHash NVARCHAR(256) NOT NULL,
    claveSal NVARCHAR(128) NOT NULL,
    claveIteraciones INT NOT NULL DEFAULT (600000),
    claveAlgoritmo NVARCHAR(40) NOT NULL DEFAULT (N'PBKDF2-SHA256'),
    activo BIT NOT NULL DEFAULT (1),
    requiereCambioClave BIT NOT NULL DEFAULT (0),
    fechaCreacionUtc DATETIME2(0) NOT NULL DEFAULT (SYSUTCDATETIME()),
    fechaActualizacionUtc DATETIME2(0) NULL,
    ultimoAccesoUtc DATETIME2(0) NULL,
    creadoPorOperadorId BIGINT NULL
);
INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal)
VALUES (N'admin.mig.test', N'Admin Migracion', N'admin', N'HASH_MIG', N'SAL_MIG');

CREATE TABLE dbo.AuditoriaOperaciones (
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    fechaUtc DATETIME2(0) NOT NULL DEFAULT (SYSUTCDATETIME()),
    operadorId BIGINT NULL,
    operadorUsuario NVARCHAR(50) NOT NULL,
    operadorRol NVARCHAR(20) NOT NULL,
    categoria NVARCHAR(30) NOT NULL,
    operacion NVARCHAR(60) NOT NULL,
    entidad NVARCHAR(40) NULL,
    entidadId BIGINT NULL,
    motivo NVARCHAR(300) NULL,
    detalle NVARCHAR(500) NULL,
    resultado NVARCHAR(20) NOT NULL DEFAULT (N'EXITOSO'),
    trimestre CHAR(7) NOT NULL
);
INSERT INTO dbo.AuditoriaOperaciones (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, trimestre)
VALUES
    ('2026-06-10 10:00:00', 1, N'admin.mig.test', N'admin', N'COBRO', N'COBRO_PLAN', '2026-Q2'),
    ('2026-06-20 12:00:00', 1, N'admin.mig.test', N'admin', N'COBRO', N'COBRO_VISITA', '2026-Q2'),
    ('2026-06-30 23:30:00', 1, N'admin.mig.test', N'admin', N'COBRO', N'COBRO_PLAN', '2026-Q2');

CREATE TABLE dbo.AuditoriaArchivoTrimestral (
    id BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    trimestre CHAR(7) NOT NULL,
    archivadoUtc DATETIME2(0) NOT NULL DEFAULT (SYSUTCDATETIME()),
    archivadoPorOperadorId BIGINT NOT NULL,
    totalEventosAlArchivar BIGINT NOT NULL,
    observacion NVARCHAR(300) NULL,
    CONSTRAINT UQ_AuditoriaArchivoTrimestral_Trimestre UNIQUE (trimestre),
    CONSTRAINT FK_AuditoriaArchivoTrimestral_Operador FOREIGN KEY (archivadoPorOperadorId) REFERENCES dbo.Operadores(id)
);
INSERT INTO dbo.AuditoriaArchivoTrimestral (trimestre, archivadoUtc, archivadoPorOperadorId, totalEventosAlArchivar, observacion)
VALUES ('2026-Q2', '2026-06-30 23:00:00', 1, 2, N'Revision previa');
"@
                [void]$cmdLegacy.ExecuteNonQuery()

                $migBatches = [System.Text.RegularExpressions.Regex]::Split($migrationText, '(?im)^\s*GO\s*$')
                # Ejecutar migración 002 dos veces (upgrade desde esquema previo + re-ejecución idempotente)
                for ($run = 1; $run -le 2; $run++) {
                    foreach ($batch in $migBatches) {
                        if (-not [string]::IsNullOrWhiteSpace($batch)) {
                            $cmdMig = $setupConn.CreateCommand()
                            $cmdMig.CommandText = $batch
                            [void]$cmdMig.ExecuteNonQuery()
                        }
                    }
                }

                $cmdVerifyBackfill = $setupConn.CreateCommand()
                $cmdVerifyBackfill.CommandText = "SELECT hastaAuditoriaId FROM dbo.AuditoriaArchivoTrimestral WHERE trimestre = '2026-Q2';"
                $backfilledHastaId = [long]$cmdVerifyBackfill.ExecuteScalar()
                Assert-Check "SQL aislado (Issue #30 #3): Migración 002 sin Msg 207 e idempotente rellena hastaAuditoriaId previo" ($backfilledHastaId -eq 2) `
                    $(if ($backfilledHastaId -eq 2) { "hastaAuditoriaId rellenado correctamente a 2 (MAX id con fechaUtc <= archivadoUtc) sin desmarcar revisiones previas" } else { "Se esperaba hastaAuditoriaId=2 y se obtuvo $backfilledHastaId" })

                $cmdSeedOp = $setupConn.CreateCommand()
                $cmdSeedOp.CommandText = @"
INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal, claveIteraciones, claveAlgoritmo)
OUTPUT INSERTED.id
VALUES (N'admin.sql.test', N'Admin SQL Test', N'admin', N'HASH_TEST', N'SAL_TEST', 600000, N'PBKDF2-SHA256');
"@
                $seededOpId = [long]$cmdSeedOp.ExecuteScalar()

                $leastPrivRendered = $leastPrivText.Replace('$(AppSqlUser)', $runtimeLogin)
                $lpBatches = [System.Text.RegularExpressions.Regex]::Split($leastPrivRendered, '(?im)^\s*GO\s*$')
                foreach ($batch in $lpBatches) {
                    if (-not [string]::IsNullOrWhiteSpace($batch)) {
                        $cmdLp = $setupConn.CreateCommand()
                        $cmdLp.CommandText = $batch
                        [void]$cmdLp.ExecuteNonQuery()
                    }
                }
            } finally {
                $setupConn.Close()
                $setupConn.Dispose()
            }

            # Conectar con el login dedicado (rl_GymAppRuntime) o EXECUTE AS USER en LocalDB (Windows-only)
            $modoAuthRt = if ($isIntegratedOnly) { "EXECUTE AS USER [$runtimeLogin] (LocalDB)" } else { "login SQL [$runtimeLogin]" }
            $invokeRuntimeScalar = {
                param([string]$sqlRt)
                if (-not $isIntegratedOnly) {
                    $c = New-Object System.Data.SqlClient.SqlConnection($runtimeConnBuilder.ConnectionString)
                    $c.Open()
                    try {
                        $cmd = $c.CreateCommand()
                        $cmd.CommandText = $sqlRt
                        return $cmd.ExecuteScalar()
                    } finally {
                        $c.Close()
                        $c.Dispose()
                    }
                } else {
                    $c = New-Object System.Data.SqlClient.SqlConnection($impersonatedConnBuilder.ConnectionString)
                    $c.Open()
                    try {
                        $cmd = $c.CreateCommand()
                        $cmd.CommandText = "EXECUTE AS USER = N'$runtimeLogin';`n$sqlRt`nREVERT;"
                        return $cmd.ExecuteScalar()
                    } finally {
                        $c.Close()
                        $c.Dispose()
                    }
                }
            }

            $allowedSql = @"
SET NOCOUNT ON;
IF OBJECT_ID(N'dbo.AuditoriaOperaciones', N'U') IS NULL
    OR OBJECT_ID(N'dbo.AuditoriaArchivoTrimestral', N'U') IS NULL
    OR OBJECT_ID(N'dbo.ExcepcionesAcceso', N'U') IS NULL
    THROW 50001, N'OBJECT_ID devolvió NULL para el login de runtime.', 1;

INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion)
VALUES (N'Plan Runtime', 1, 500.00, N'Meses');
DECLARE @MemId BIGINT = SCOPE_IDENTITY();
UPDATE dbo.Membresias SET precio = 550.00 WHERE id = @MemId;

INSERT INTO dbo.Miembros (nombre, telefono, direccion, edad, fechaRegistro, idMembresia)
VALUES (N'Socio Runtime', N'5550001111', N'Calle 1', 30, GETDATE(), @MemId);
DECLARE @MiemId BIGINT = SCOPE_IDENTITY();
UPDATE dbo.Miembros SET edad = 31 WHERE id = @MiemId;

INSERT INTO dbo.Pagos (IdMembresia, Fecha, Monto) VALUES (@MemId, GETDATE(), 550.00);
INSERT INTO dbo.Visitas (nombre, fecha, precio) VALUES (N'Visita Runtime', GETDATE(), 60.00);
INSERT INTO dbo.ExcepcionesAcceso (miembroId, socioReferencia, decision, motivo, operadorId, operadorUsuario)
VALUES (@MiemId, N'Ref', N'PERMITIDO', N'Motivo valido prueba', $seededOpId, N'admin.sql.test');
INSERT INTO dbo.AuditoriaOperaciones (operadorId, operadorUsuario, operadorRol, categoria, operacion, resultado, trimestre)
VALUES ($seededOpId, N'admin.sql.test', N'admin', N'COBRO', N'COBRO_PLAN', N'EXITOSO', '2026-Q3');
DECLARE @AudId BIGINT = SCOPE_IDENTITY();
INSERT INTO dbo.AuditoriaArchivoTrimestral (trimestre, archivadoPorOperadorId, hastaAuditoriaId, totalEventosAlArchivar)
VALUES ('2026-Q3', $seededOpId, @AudId, 1);

DELETE FROM dbo.Miembros WHERE id = @MiemId;
SELECT COUNT(*) FROM dbo.AuditoriaOperaciones WHERE id = @AudId;
"@
            $audInsertedCount = [int](& $invokeRuntimeScalar $allowedSql)
            Assert-Check "SQL aislado (Issue #30 #1): login rl_GymAppRuntime conecta y ejecuta SELECT/INSERT/UPDATE permitidos" ($audInsertedCount -eq 1) `
                $(if ($audInsertedCount -eq 1) { "Verificado con $modoAuthRt; SELECT/INSERT/UPDATE/DELETE permitidos funcionan" } else { "Conteo inesperado en dbo.AuditoriaOperaciones: $audInsertedCount" })

            $deniesSql = @"
SET NOCOUNT ON;
DECLARE @Denegados INT = 0;
BEGIN TRY UPDATE dbo.AuditoriaOperaciones SET detalle = N'x'; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Denegados += 1; END CATCH;
BEGIN TRY DELETE FROM dbo.AuditoriaOperaciones; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Denegados += 1; END CATCH;
BEGIN TRY UPDATE dbo.AuditoriaArchivoTrimestral SET observacion = N'x'; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Denegados += 1; END CATCH;
BEGIN TRY DELETE FROM dbo.AuditoriaArchivoTrimestral; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Denegados += 1; END CATCH;
BEGIN TRY DECLARE @nOp INT = (SELECT COUNT(*) FROM dbo.Operadores); END TRY BEGIN CATCH IF ERROR_NUMBER() IN (229, 230) SET @Denegados += 1; END CATCH;
BEGIN TRY INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) VALUES (N'hack.op', N'Hack', N'admin', N'H', N'S'); END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Denegados += 1; END CATCH;
BEGIN TRY UPDATE dbo.Operadores SET ultimoAccesoUtc = SYSUTCDATETIME() WHERE id = $seededOpId; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Denegados += 1; END CATCH;
BEGIN TRY DELETE FROM dbo.Operadores; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Denegados += 1; END CATCH;
BEGIN TRY DELETE FROM dbo.Membresias; END TRY BEGIN CATCH IF ERROR_NUMBER() = 229 SET @Denegados += 1; END CATCH;
BEGIN TRY CREATE TABLE dbo.TablaNoPermitida (id INT); END TRY BEGIN CATCH IF ERROR_NUMBER() = 262 SET @Denegados += 1; END CATCH;
SELECT @Denegados;
"@
            $denegadosCount = [int](& $invokeRuntimeScalar $deniesSql)
            Assert-Check "SQL aislado (Issue #30 #1 + #39): rl_GymAppRuntime bloquea UPDATE/DELETE en auditoría, SELECT/INSERT/UPDATE/DELETE directos en Operadores, DELETE en Membresias y DDL" ($denegadosCount -eq 10) `
                $(if ($denegadosCount -eq 10) { "Verificado con $modoAuthRt; los 10 intentos prohibidos fueron denegados por SQL Server (Msg 229/230/262)" } else { "Solo se denegaron $denegadosCount de 10 operaciones prohibidas" })

            # SQL Test adicional (Issue #30 #4): validar corte por id con fechas desordenadas y exclusión de AUDITORIA_ARCHIVAR_TRIMESTRE
            $audCutSql = @"
SET NOCOUNT ON;
DECLARE @OpId BIGINT = $seededOpId;

INSERT INTO dbo.AuditoriaOperaciones (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, trimestre)
VALUES
    ('2026-02-15 16:05:00', @OpId, N'admin.sql.test', N'admin', N'COBRO', N'COBRO_PLAN', '2026-Q1'),
    ('2026-02-15 16:00:00', @OpId, N'admin.sql.test', N'admin', N'COBRO', N'COBRO_VISITA', '2026-Q1');

DECLARE @UltimoId BIGINT = (SELECT ISNULL(MAX(hastaAuditoriaId), 0) FROM dbo.AuditoriaArchivoTrimestral WITH (UPDLOCK, HOLDLOCK) WHERE trimestre = '2026-Q1');
DECLARE @Total BIGINT, @MaxId BIGINT;
SELECT @Total = COUNT_BIG(*), @MaxId = ISNULL(MAX(id), 0)
FROM dbo.AuditoriaOperaciones WITH (HOLDLOCK)
WHERE trimestre = '2026-Q1' AND id > @UltimoId AND operacion <> N'AUDITORIA_ARCHIVAR_TRIMESTRE';

INSERT INTO dbo.AuditoriaArchivoTrimestral (trimestre, archivadoUtc, archivadoPorOperadorId, hastaAuditoriaId, totalEventosAlArchivar, observacion)
VALUES ('2026-Q1', '2026-02-15 16:01:00', @OpId, @MaxId, @Total, N'Corte por id');

INSERT INTO dbo.AuditoriaOperaciones (fechaUtc, operadorId, operadorUsuario, operadorRol, categoria, operacion, trimestre)
VALUES ('2026-02-15 16:01:00', @OpId, N'admin.sql.test', N'admin', N'OPERADOR', N'AUDITORIA_ARCHIVAR_TRIMESTRE', '2026-Q1');

DECLARE @PendientesDespues BIGINT;
SELECT @PendientesDespues = SUM(CASE WHEN a.archivadoUtc IS NULL THEN 1 ELSE 0 END)
FROM dbo.AuditoriaOperaciones AS o
OUTER APPLY (
    SELECT TOP (1) a.archivadoUtc
    FROM dbo.AuditoriaArchivoTrimestral AS a
    WHERE a.trimestre = o.trimestre AND o.id <= a.hastaAuditoriaId
    ORDER BY a.hastaAuditoriaId ASC, a.id ASC
) AS a
WHERE o.operacion <> N'AUDITORIA_ARCHIVAR_TRIMESTRE'
  AND o.trimestre = '2026-Q1';

SELECT CASE WHEN @Total = 2 AND @PendientesDespues = 0 THEN 1 ELSE 0 END;
"@
            $audSqlOk = ([int](& $invokeRuntimeScalar $audCutSql) -eq 1)
            Assert-Check "SQL aislado (Issue #30 #4): corte trimestral por id maneja relojes desfasados y excluye evento de archivo de pendientes" $audSqlOk `
                $(if ($audSqlOk) { "Verificado con $modoAuthRt; 2 cobros con ids/fechas desordenados archivados y 0 pendientes tras insertar AUDITORIA_ARCHIVAR_TRIMESTRE" } else { "Inconsistencia en corte trimestral SQL por id" })
        } catch {
            Assert-Check "SQL aislado (Issue #30 #1): ejecución contra '$SqlServerInstance'" $false "Error: $($_.Exception.Message)"
        } finally {
            [System.Data.SqlClient.SqlConnection]::ClearAllPools()
            if ($dbCreated) {
                try {
                    $dropConn = New-Object System.Data.SqlClient.SqlConnection($masterConnBuilder.ConnectionString)
                    $dropConn.Open()
                    try {
                        $cmdDropDb = $dropConn.CreateCommand()
                        $cmdDropDb.CommandText = "ALTER DATABASE [$testDbName] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$testDbName];"
                        [void]$cmdDropDb.ExecuteNonQuery()
                    } finally {
                        $dropConn.Close()
                        $dropConn.Dispose()
                    }
                } catch {
                    Write-Host "[WARN] No se pudo eliminar la base temporal [$testDbName]: $($_.Exception.Message)" -ForegroundColor Yellow
                }
            }
            if ($loginCreated) {
                try {
                    $dropLoginConn = New-Object System.Data.SqlClient.SqlConnection($masterConnBuilder.ConnectionString)
                    $dropLoginConn.Open()
                    try {
                        $cmdDropLogin = $dropLoginConn.CreateCommand()
                        $cmdDropLogin.CommandText = "IF EXISTS (SELECT 1 FROM sys.server_principals WHERE name = N'$runtimeLogin') DROP LOGIN [$runtimeLogin];"
                        [void]$cmdDropLogin.ExecuteNonQuery()
                    } finally {
                        $dropLoginConn.Close()
                        $dropLoginConn.Dispose()
                    }
                } catch {
                    Write-Host "[WARN] No se pudo eliminar el login temporal [$runtimeLogin]: $($_.Exception.Message)" -ForegroundColor Yellow
                }
            }
        }
    }
}

# ---------------------------------------------------------
# 5. Huella de un socio existente (#81) y sesión en altas, ediciones y bajas (#111): esquema real y rol de mínimos privilegios
# ---------------------------------------------------------
if (-not [string]::IsNullOrWhiteSpace($SqlServerInstance) -and $null -ne $compiledAssembly) {
    Write-Host "`n--- Sección 5: Registro, reemplazo y retiro de huella de un socio existente (SQL real) ---" -ForegroundColor Yellow

    function Invoke-LotesSql {
        param([string]$ConnectionString, [string]$SqlScript)
        $conn = New-Object System.Data.SqlClient.SqlConnection($ConnectionString)
        $conn.Open()
        try {
            foreach ($lote in [regex]::Split($SqlScript, '(?im)^\s*GO\s*$')) {
                if ([string]::IsNullOrWhiteSpace($lote)) { continue }
                $cmd = $conn.CreateCommand()
                $cmd.CommandTimeout = 120
                $cmd.CommandText = $lote
                [void]$cmd.ExecuteNonQuery()
            }
        } finally {
            $conn.Dispose()
        }
    }

    $sufijo81 = [System.Guid]::NewGuid().ToString("N").Substring(0, 8)
    $db81 = "SistemaGimnasio_TestHuella_$sufijo81"
    $login81 = "GymAppHuellaRt_$sufijo81"
    $clave81 = "GymRt#2026!" + [System.Guid]::NewGuid().ToString("N").Substring(0, 10)
    $master81 = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
    $master81["Data Source"] = $SqlServerInstance
    $master81["Initial Catalog"] = "master"
    $master81["Integrated Security"] = $true
    $master81["Connect Timeout"] = 15
    $admin81 = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($master81.ConnectionString)
    $admin81["Initial Catalog"] = $db81
    # Sin pool: una conexión con EXECUTE AS USER no puede volver al pool.
    $runtime81 = New-Object System.Data.SqlClient.SqlConnectionStringBuilder($admin81.ConnectionString)
    $runtime81["Pooling"] = $false
    try {
        Invoke-LotesSql $master81.ConnectionString "CREATE DATABASE [$db81];"
        Invoke-LotesSql $master81.ConnectionString ("CREATE LOGIN [$login81] WITH PASS" + "WORD = N'$clave81', CHECK_POLICY = ON, CHECK_EXPIRATION = OFF;")

        $esquema81 = Get-Content -LiteralPath $schemaPath -Raw -Encoding UTF8
        $esquema81 = [regex]::Replace($esquema81, '(?im)^\s*USE\s+master\s*;.*$', '')
        $esquema81 = [regex]::Replace($esquema81, '(?is)IF\s+DB_ID\s*\(\s*''SistemaGimnasio''\s*\)\s*IS\s*NULL\s*BEGIN\s*CREATE\s+DATABASE\s+SistemaGimnasio;\s*END', '')
        $esquema81 = [regex]::Replace($esquema81, '(?im)^\s*USE\s+SistemaGimnasio\s*;', "USE [$db81];")
        Invoke-LotesSql $admin81.ConnectionString $esquema81
        # La 008 aporta dbo.usp_SesionOperador_VerificarVigente: sin ella no se revalida la sesión dentro de la transacción.
        Invoke-LotesSql $admin81.ConnectionString (Get-Content -LiteralPath (Join-Path $RepoRoot "database\migrations\008_sesiones_autorizacion_transaccional.sql") -Raw -Encoding UTF8)
        # La 011 sobre la instalación limpia, dos veces: idempotente y sin perder la versión en curso.
        Invoke-LotesSql $admin81.ConnectionString "UPDATE dbo.VersionHuellas SET Version = 41 WHERE id = 1;"
        $mig011 = Get-Content -LiteralPath (Join-Path $RepoRoot "database\migrations\011_version_huellas.sql") -Raw -Encoding UTF8
        Invoke-LotesSql $admin81.ConnectionString $mig011
        Invoke-LotesSql $admin81.ConnectionString $mig011
        $conn81 = New-Object System.Data.SqlClient.SqlConnection($admin81.ConnectionString)
        $conn81.Open()
        try {
            $cmd81 = $conn81.CreateCommand()
            $cmd81.CommandText = "SELECT CASE WHEN (SELECT COUNT(*) FROM dbo.VersionHuellas) = 1 AND (SELECT Version FROM dbo.VersionHuellas) = 41 AND EXISTS (SELECT 1 FROM sys.triggers WHERE name = N'TR_Miembros_VersionHuellas' AND parent_id = OBJECT_ID(N'dbo.Miembros') AND is_disabled = 0) THEN 1 ELSE 0 END;"
            Assert-Check "SQL huella (#81) - la migración 011 es idempotente y conserva la versión" ([int]$cmd81.ExecuteScalar() -eq 1) "Aplicada dos veces sobre SistemaGimnasio.sql"
        } finally { $conn81.Dispose() }
        Invoke-LotesSql $admin81.ConnectionString (Get-Content -LiteralPath $leastPrivPath -Raw -Encoding UTF8).Replace('$(AppSqlUser)', $login81)

        $resultados81 = $compiledAssembly.GetType("Gym_System.Tests.HuellaSocioSqlTest").GetMethod("Ejecutar").Invoke($null, @(
            $admin81.ConnectionString, $runtime81.ConnectionString, $login81,
            $otroPuestoAssembly.GetType("Gym_System.Tests.HuellaSocioSqlTest").GetMethod("GuardarComo")))
        foreach ($r in $resultados81) {
            Assert-Check "SQL huella (#81) - $($r.Key)" ($null -eq $r.Value) $(if ($null -eq $r.Value) { "OK" } else { $r.Value })
        }
        Assert-Check "SQL huella (#81) - se ejecutaron los 21 escenarios" ($resultados81.Count -eq 21) "$($resultados81.Count) escenarios"

        # Mismo esquema y mismo rol para las demás escrituras de socios y planes (#111).
        $resultados111 = $compiledAssembly.GetType("Gym_System.Tests.SociosPlanesSesionSqlTest").GetMethod("Ejecutar").Invoke($null, @(
            $admin81.ConnectionString, $runtime81.ConnectionString, $login81))
        foreach ($r in $resultados111) {
            Assert-Check "SQL sesión de socios y planes (#111) - $($r.Key)" ($null -eq $r.Value) $(if ($null -eq $r.Value) { "OK" } else { $r.Value })
        }
        Assert-Check "SQL sesión de socios y planes (#111) - se ejecutaron los 15 escenarios" ($resultados111.Count -eq 15) "$($resultados111.Count) escenarios"
    } catch {
        $inner = $_.Exception
        while ($null -ne $inner.InnerException) { $inner = $inner.InnerException }
        Assert-Check "SQL huella (#81) - preparación y ejecución" $false "$($inner.GetType().Name): $($inner.Message)"
    } finally {
        [System.Data.SqlClient.SqlConnection]::ClearAllPools()
        try {
            Invoke-LotesSql $master81.ConnectionString @"
IF DB_ID(N'$db81') IS NOT NULL BEGIN ALTER DATABASE [$db81] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$db81]; END;
IF EXISTS (SELECT 1 FROM sys.server_principals WHERE name = N'$login81') DROP LOGIN [$login81];
"@
        } catch {
            Write-Host "[WARN] No se pudo limpiar la base temporal [$db81] o su login: $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
}

} catch {
    $inner = $_.Exception
    while ($null -ne $inner.InnerException) { $inner = $inner.InnerException }
    Assert-Check "Excepción no controlada en test-operadores-auditoria.ps1" $false "$($inner.GetType().FullName): $($inner.Message)"
}

$totalChecks = $passedChecks + $failedChecks
Write-Host "`n=================================================================" -ForegroundColor Cyan
if ($failedChecks -eq 0 -and $totalChecks -gt 0) {
    Write-Host " Validación Issue #10: TODAS LAS PRUEBAS PASARON ($passedChecks/$totalChecks checks, 0 fallos)" -ForegroundColor Green
    Write-Host "=================================================================" -ForegroundColor Cyan
    exit 0
} else {
    Write-Host " Validación Issue #10: $failedChecks PRUEBA(S) FALLARON ($passedChecks/$totalChecks checks)" -ForegroundColor Red
    Write-Host "=================================================================" -ForegroundColor Cyan
    exit 1
}
