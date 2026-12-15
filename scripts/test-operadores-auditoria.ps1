[CmdletBinding()]
param(
    [string]$RepoRoot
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
        Write-Host "[PASS] $($Name): $Message" -ForegroundColor Green
    } else {
        Write-Host "[FAIL] $($Name): $Message" -ForegroundColor Red
        $script:failedChecks++
    }
}

# ---------------------------------------------------------
# 1. Validación estática de SQL, migración 002, privilegios mínimos y guardrails
# ---------------------------------------------------------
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

Assert-Check "Script Configure-SqlLeastPrivilege.sql deniega UPDATE/DELETE en auditoría y falla cerrado" (
    ($leastPrivText -match '\$\(AppSqlUser\)') -and
    ($leastPrivText -match 'RAISERROR') -and
    ($leastPrivText -match 'DENY\s+UPDATE,\s*DELETE\s+ON\s+dbo\.AuditoriaOperaciones') -and
    ($leastPrivText -match 'DENY\s+UPDATE,\s*DELETE\s+ON\s+dbo\.AuditoriaArchivoTrimestral') -and
    ($leastPrivText -match 'DENY\s+DELETE\s+ON\s+dbo\.Operadores')
) "Login SQL dedicado sin UPDATE/DELETE en auditoría ni DELETE en operadores"

Assert-Check "Docs/OPERADORES_SEGURIDAD.md documenta mínimos privilegios y riesgo residual" (
    ($docSecText -match 'Configure-SqlLeastPrivilege\.sql') -and
    ($docSecText -match 'DENY UPDATE, DELETE') -and
    ($docSecText -match 'Riesgo Residual')
) "Documentación incluye endurecimiento SQL y riesgo residual de cliente de escritorio"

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

Assert-Check "Bloqueante #3 (UI): MonitorInactividad no renueva sesión vencida y MainWindow cierra todas las ventanas auxiliares" (
    ($monitorCs -match 'if\s*\(\s*!SesionOperador\.RegistrarActividad') -and
    ($mainCs -match 'CerrarVentanasSecundariasAbiertas') -and
    ($mainCs -match 'Application\.Current\.Windows')
) "MonitorInactividad dispara bloqueo si ya venció y MainWindow cierra AuditoriaWindow/UsuariosWindow/SistemaAcceso al bloquear"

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

Assert-Check "Auditoria_conexion estrictamente append-only (cero UPDATE/DELETE)" (
    (-not ($auditoriaConnText -match 'UPDATE\s+dbo\.Auditoria')) -and
    (-not ($auditoriaConnText -match 'DELETE\s+FROM\s+dbo\.Auditoria')) -and
    ($auditoriaConnText -match 'INSERT\s+INTO\s+dbo\.AuditoriaArchivoTrimestral')
) "Auditoria_conexion solo inserta/consulta en dbo.AuditoriaOperaciones y dbo.AuditoriaArchivoTrimestral"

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
using System.Linq;
using System.Reflection;
using System.Threading;
using System.Threading.Tasks;
using Gym_System.Core;
using Gym_System.Data;

namespace Gym_System.Tests
{
    public sealed class RepositorioAuditoriaMemoria : IRepositorioAuditoria
    {
        private readonly object _sync = new object();
        private long _seq = 1;
        public List<EventoAuditoria> Eventos { get; } = new List<EventoAuditoria>();
        public Dictionary<string, Tuple<DateTime, long>> TrimestresArchivados { get; } = new Dictionary<string, Tuple<DateTime, long>>(StringComparer.Ordinal);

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
                    Tuple<DateTime, long> arch;
                    bool archivado = TrimestresArchivados.TryGetValue(e.Trimestre, out arch);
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
                        ArchivadoUtc = archivado ? (DateTime?)arch.Item1 : null,
                        ArchivadoPorOperadorId = archivado ? (long?)arch.Item2 : null
                    };
                });

                if (desdeUtc.HasValue) q = q.Where(e => e.FechaUtc >= desdeUtc.Value);
                if (hastaUtc.HasValue) q = q.Where(e => e.FechaUtc < hastaUtc.Value);
                if (!string.IsNullOrWhiteSpace(categoria)) q = q.Where(e => e.Categoria == categoria);
                if (!string.IsNullOrWhiteSpace(trimestre)) q = q.Where(e => e.Trimestre == trimestre);
                if (!incluirArchivados) q = q.Where(e => !e.ArchivadoUtc.HasValue);
                return q.OrderByDescending(e => e.FechaUtc).ThenByDescending(e => e.Id).Take(limite).ToList();
            }
        }

        public List<ResumenTrimestreAuditoria> ObtenerResumenTrimestral()
        {
            lock (_sync)
            {
                return Eventos
                    .GroupBy(e => e.Trimestre)
                    .OrderByDescending(g => g.Key)
                    .Select(g =>
                    {
                        Tuple<DateTime, long> arch;
                        bool archivado = TrimestresArchivados.TryGetValue(g.Key, out arch);
                        long total = g.LongCount();
                        return new ResumenTrimestreAuditoria
                        {
                            Trimestre = g.Key,
                            TotalEventos = total,
                            EventosPendientesArchivo = archivado ? 0L : total,
                            EventosArchivados = archivado ? total : 0L,
                            UltimaFechaArchivadoUtc = archivado ? (DateTime?)arch.Item1 : null
                        };
                    })
                    .ToList();
            }
        }

        public int MarcarTrimestreArchivado(string trimestre, long adminOperadorId, DateTime archivadoUtc, EventoAuditoria eventoArchivo)
        {
            lock (_sync)
            {
                if (TrimestresArchivados.ContainsKey(trimestre))
                {
                    return 0;
                }

                int total = Eventos.Count(e => e.Trimestre == trimestre);
                if (total <= 0)
                {
                    return 0;
                }

                TrimestresArchivados[trimestre] = Tuple.Create(archivadoUtc, adminOperadorId);
                if (eventoArchivo != null)
                {
                    eventoArchivo.Id = _seq++;
                    eventoArchivo.Detalle = "Trimestre=" + trimestre + "; EventosArchivados=" + total;
                    Eventos.Add(eventoArchivo);
                }

                return total;
            }
        }
    }

    public sealed class RepositorioOperadoresMemoria : IRepositorioOperadores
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

    public sealed class RepositorioExcepcionesMemoria : IRepositorioExcepcionesAcceso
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
                // --- Bloqueante #2: Identidades/sesiones no falsificables desde ensamblados externos ---
                if (typeof(OperadorAutenticado).GetConstructors(BindingFlags.Public | BindingFlags.Instance).Length != 0)
                {
                    fallos.Add("Bloqueante #2: OperadorAutenticado todavía expone un constructor público.");
                }
                if (typeof(SesionOperador).GetMethod("Iniciar", BindingFlags.Public | BindingFlags.Static) != null ||
                    typeof(SesionOperador).GetMethod("UsarContextoTemporal", BindingFlags.Public | BindingFlags.Static) != null)
                {
                    fallos.Add("Bloqueante #2: SesionOperador todavía expone Iniciar o UsarContextoTemporal como públicos.");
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

                // --- Bloqueante #1 (Sin sesión): TODAS las operaciones reales en Core fallan cerradas antes de SQL ---
                AssertLanza<AutorizacionException>(fallos, "Sin sesión bloquea Miembro_Conexion.ObtenerMiembros", () => connMiembros.ObtenerMiembros());
                AssertLanza<AutorizacionException>(fallos, "Sin sesión bloquea Miembro_Conexion.EliminarUsuario", () => connMiembros.EliminarUsuario(1));
                AssertLanza<AutorizacionException>(fallos, "Sin sesión bloquea Miembro_Conexion.RegistrarPago", () => connMiembros.RegistrarPago(1, 1));
                AssertLanza<AutorizacionException>(fallos, "Sin sesión bloquea Miembro_Conexion.RegistrarPagoHistorial", () => connMiembros.RegistrarPagoHistorial(1, relojActual, 500m));
                AssertLanza<AutorizacionException>(fallos, "Sin sesión bloquea Pagos_conexion.ObtenerTotal", () => connPagos.ObtenerTotal());
                AssertLanza<AutorizacionException>(fallos, "Sin sesión bloquea Membresias_conexion.InsertarMembresia", () => connPlanes.InsertarMembresia(new Membresias_agregar(0, "Plan", 1, 500m, "Meses")));
                AssertLanza<AutorizacionException>(fallos, "Sin sesión bloquea Visitas_conexion.InsertarVisita", () => connVisitas.InsertarVisita(new Visitas_agregar(0, "Visitante", relojActual, 50m)));
                AssertLanza<AutorizacionException>(fallos, "Sin sesión bloquea ServicioMiembros.RegistrarAlta", () => servicioMiembros.RegistrarAlta("Socio X", "5551234567", "Calle 1", "25"));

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
                Membresias_agregar planNegValido = new Membresias_agregar(0, "Ajuste Negativo", 1, -10.50m, "Meses");
                Membresias_conexion.ValidarMembresiaParaAlta(planNegValido);
                if (planNegValido.Precio != -10.50m || planNegValido.Nombre != "Ajuste Negativo")
                {
                    fallos.Add("Bloqueante #7: ValidarMembresiaParaAlta mutó el DTO válido negativo.");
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

                // Escrituras DENEGADAS en métodos reales de Miembro_Conexion, Membresias_conexion, ServicioOperadores y Auditoria
                AssertLanza<AutorizacionException>(fallos, "Bloqueante #1: Recepción bloqueada en Miembro_Conexion.EliminarUsuario", () => connMiembros.EliminarUsuario(1));
                AssertLanza<AutorizacionException>(fallos, "Recepción bloqueada en Membresias_conexion.InsertarMembresia", () => connPlanes.InsertarMembresia(new Membresias_agregar(0, "Plan", 1, 500m, "Meses")));
                AssertLanza<AutorizacionException>(fallos, "Recepción bloqueada en Membresias_conexion.EditarMembresia", () => connPlanes.EditarMembresia(new Membresias_agregar(1, "Plan", 1, 500m, "Meses")));
                AssertLanza<AutorizacionException>(fallos, "Recepción bloqueada en Membresias_conexion.RetirarMembresia", () => connPlanes.RetirarMembresia(1));
                AssertLanza<AutorizacionException>(fallos, "Recepción bloqueada en ServicioOperadores.CrearOperador", () => servicioOps.CrearOperador("hack.op", "Hack", RolOperador.Admin, claveAdmin));
                AssertLanza<AutorizacionException>(fallos, "Recepción bloqueada en Auditoria.ArchivarTrimestre", () => Auditoria.ArchivarTrimestre("2026-Q3"));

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

                // --- Bloqueante #3: Expiración de sesión en Core + RegistrarActividad NO renueva sesión vencida ---
                DateTime marcaAntesExpiracion = SesionOperador.UltimaActividadUtc;
                relojActual = relojActual.AddMinutes(10).AddSeconds(1);
                bool renovoVencida = SesionOperador.RegistrarActividad();
                if (renovoVencida || SesionOperador.UltimaActividadUtc != marcaAntesExpiracion)
                {
                    fallos.Add("Bloqueante #3: SesionOperador.RegistrarActividad renovó una sesión ya vencida.");
                }
                AssertLanza<AutorizacionException>(fallos, "Bloqueante #3: sesión vencida bloquea operación real en Core", () =>
                    servicioVisitas.RegistrarCobro("Visitante Vencido", "50.00", new DateTime(2026, 8, 15)));
                if (SesionOperador.EstaAutenticado)
                {
                    fallos.Add("Bloqueante #3: la sesión vencida permaneció abierta tras fallar Autorizacion.Exigir.");
                }

                // --- Retención trimestral append-only (sin UPDATE ni DELETE sobre eventos) ---
                relojActual = new DateTime(2026, 10, 5, 12, 0, 0, DateTimeKind.Utc);
                servicioOps.Autenticar("admin.demo", claveAdmin, relojActual);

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

                int totalAntesArchivo = repoAudit.Eventos.Count;
                int archivadosQ3 = Auditoria.ArchivarTrimestre("2026-Q3", relojActual.AddMinutes(1));
                if (archivadosQ3 <= 0 || repoAudit.Eventos.Count != totalAntesArchivo + 1)
                {
                    fallos.Add("ArchivarTrimestre append-only no registró archivado de 2026-Q3 o alteró el conteo.");
                }
                int reArchivadoQ3 = Auditoria.ArchivarTrimestre("2026-Q3", relojActual.AddMinutes(2));
                if (reArchivadoQ3 != 0)
                {
                    fallos.Add("ArchivarTrimestre no fue idempotente al reintentar 2026-Q3.");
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

    $coreDir = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core"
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
    ) + ($segCsFiles | ForEach-Object { $_.FullName }) + @($harnessPath)

    try {
        [System.IO.File]::WriteAllText($harnessPath, $harnessCode, (New-Object System.Text.UTF8Encoding($false)))
        $cscArgs = @("/nologo", "/target:library", "/out:$tempDll", "/r:System.dll", "/r:System.Data.dll", "/r:System.Configuration.dll", "/r:System.Xml.dll", "/r:System.Core.dll") + $sourceFiles
        $compileOut = & $cscExe @cscArgs 2>&1
        if (Test-Path -LiteralPath $tempDll) {
            $bytes = [System.IO.File]::ReadAllBytes($tempDll)
            $compiledAssembly = [System.Reflection.Assembly]::Load($bytes)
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
        Assert-Check "Suite Core completa (8 bloqueantes Sol r1 + menores)" ($fallos.Count -eq 0) `
            $(if ($fallos.Count -eq 0) { "Todos los escenarios pasaron: PBKDF2 600k, anti fuerza bruta, blindaje de identidad, revocación en vivo, concurrencia último admin, expiración 10 min en Core, métodos reales de recepción/admin, #23 y retención append-only" } else { "Fallos: $($fallos -join ' | ')" })
    } catch {
        Assert-Check "Suite Core completa (8 bloqueantes Sol r1 + menores)" $false "Excepción en ejecución: $($_.Exception.Message)"
    }
}

Write-Host "`n=================================================================" -ForegroundColor Cyan
if ($failedChecks -eq 0) {
    Write-Host " Validación Issue #10: TODAS LAS PRUEBAS PASARON (0 fallos)" -ForegroundColor Green
    Write-Host "=================================================================" -ForegroundColor Cyan
    exit 0
} else {
    Write-Host " Validación Issue #10: $failedChecks PRUEBA(S) FALLARON" -ForegroundColor Red
    Write-Host "=================================================================" -ForegroundColor Cyan
    exit 1
}
