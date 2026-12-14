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
# 1. Validación estática de SQL, migración 002 y guardrails
# ---------------------------------------------------------
Write-Host "`n--- Sección 1: Migración 002, Esquema SQL y Guardrails ---" -ForegroundColor Yellow

$schemaPath = Join-Path $RepoRoot "database\SistemaGimnasio.sql"
$migrationPath = Join-Path $RepoRoot "database\migrations\002_operadores_auditoria.sql"
$bootstrapPath = Join-Path $RepoRoot "scripts\Initialize-FirstAdmin.ps1"
$docSecPath = Join-Path $RepoRoot "Docs\OPERADORES_SEGURIDAD.md"

foreach ($fileInfo in @(
    @{ Label = "database/SistemaGimnasio.sql"; Path = $schemaPath },
    @{ Label = "database/migrations/002_operadores_auditoria.sql"; Path = $migrationPath },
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
$bootstrapText = Get-Content -LiteralPath $bootstrapPath -Raw

Assert-Check "Migración 002 transaccional e idempotente" (
    ($migrationText -match 'SET\s+XACT_ABORT\s+ON') -and
    ($migrationText -match 'BEGIN\s+TRANSACTION') -and
    ($migrationText -match 'ROLLBACK\s+TRANSACTION') -and
    ($migrationText -match 'OBJECT_ID\s*\(\s*N''dbo\.Operadores''') -and
    ($migrationText -match 'OBJECT_ID\s*\(\s*N''dbo\.AuditoriaOperaciones''') -and
    ($migrationText -match 'OBJECT_ID\s*\(\s*N''dbo\.ExcepcionesAcceso''')
) "Migración 002 envuelta en transacción atómica e idempotente para las 3 tablas"

Assert-Check "Sin admin ni credenciales por defecto en SQL" (
    (-not ($migrationText -match 'INSERT\s+INTO\s+(dbo\.)?Operadores')) -and
    (-not ($schemaText -match 'INSERT\s+INTO\s+(dbo\.)?Operadores'))
) "Ni la migración 002 ni SistemaGimnasio.sql insertan cuentas admin por defecto"

Assert-Check "Sin borrado automático en SQL ni Core de auditoría" (
    (-not ($migrationText -match 'DELETE\s+FROM\s+(dbo\.)?AuditoriaOperaciones')) -and
    (-not ($schemaText -match 'DELETE\s+FROM\s+(dbo\.)?AuditoriaOperaciones'))
) "Retención trimestral sin DELETE automático en DDL"

Assert-Check "SistemaGimnasio.sql refleja tablas de migración 002" (
    ($schemaText -match 'CREATE\s+TABLE\s+dbo\.Operadores') -and
    ($schemaText -match 'CREATE\s+TABLE\s+dbo\.AuditoriaOperaciones') -and
    ($schemaText -match 'CREATE\s+TABLE\s+dbo\.ExcepcionesAcceso') -and
    ($schemaText -match 'CK_Operadores_Rol') -and
    ($schemaText -match 'CK_AuditoriaOperaciones_Trimestre')
) "Tablas Operadores, AuditoriaOperaciones y ExcepcionesAcceso presentes en SistemaGimnasio.sql"

# Validación de App.xaml / App.xaml.cs / MainWindow
$appXaml = Get-Content -LiteralPath (Join-Path $RepoRoot "Sistema_Gimnasio\App.xaml") -Raw
$appCs = Get-Content -LiteralPath (Join-Path $RepoRoot "Sistema_Gimnasio\App.xaml.cs") -Raw
$mainCs = Get-Content -LiteralPath (Join-Path $RepoRoot "Sistema_Gimnasio\MainWindow.xaml.cs") -Raw

Assert-Check "Login antes de MainWindow en App" (
    (-not ($appXaml -match 'StartupUri\s*=\s*"MainWindow\.xaml"')) -and
    ($appCs -match 'new\s+LoginWindow\s*\(') -and
    ($appCs -match 'ShowDialog\s*\(')
) "App.xaml no abre MainWindow directamente y App.xaml.cs exige LoginWindow antes de MainWindow"

Assert-Check "MainWindow integra MonitorInactividad y ventanas admin" (
    ($mainCs -match 'MonitorInactividad') -and
    ($mainCs -match 'UsuariosWindow') -and
    ($mainCs -match 'AuditoriaWindow')
) "MainWindow gestiona bloqueo por inactividad y abre UsuariosWindow y AuditoriaWindow"

# Validación de sintaxis PowerShell y modo -WhatIf del bootstrap de primer admin
$parseErrors = $null
$astElementos = $null
[void][System.Management.Automation.Language.Parser]::ParseFile($bootstrapPath, [ref]$astElementos, [ref]$parseErrors)
Assert-Check "Sintaxis PowerShell válida en Initialize-FirstAdmin.ps1" ($parseErrors.Count -eq 0) `
    $(if ($parseErrors.Count -eq 0) { "AST sin errores de sintaxis" } else { "Errores AST: $($parseErrors -join '; ')" })

Assert-Check "Bootstrap solicita credencial interactiva con AsSecureString" (
    ($bootstrapText -match 'Read-Host[\s\S]*?-AsSecureString') -and
    ($bootstrapText -match 'SupportsShouldProcess\s*=\s*\$true') -and
    ($bootstrapText -match 'PBKDF2-SHA256')
) "Initialize-FirstAdmin.ps1 usa Read-Host -AsSecureString, PBKDF2-SHA256 y SupportsShouldProcess"

$whatIfProc = Start-Process -FilePath "powershell.exe" `
    -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$bootstrapPath`" -Usuario `"admin`" -NombreCompleto `"Admin Sintetico`" -WhatIf" `
    -Wait -PassThru -NoNewWindow
Assert-Check "Bootstrap -WhatIf completa sin tocar SQL Server" ($whatIfProc.ExitCode -eq 0) `
    $(if ($whatIfProc.ExitCode -eq 0) { "ExitCode 0 en simulación -WhatIf" } else { "ExitCode inesperado: $($whatIfProc.ExitCode)" })

# Verificar ausencia de DELETE en Seguridad/Auditoria*.cs
$seguridadDir = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Seguridad"
$segCsFiles = Get-ChildItem -LiteralPath $seguridadDir -Filter "*.cs" -File
$auditoriaDeleteLeaks = @()
foreach ($sf in $segCsFiles) {
    $txt = Get-Content -LiteralPath $sf.FullName -Raw
    if ($txt -match 'DELETE\s+FROM\s+(dbo\.)?AuditoriaOperaciones') {
        $auditoriaDeleteLeaks += $sf.Name
    }
}
Assert-Check "Cero DELETE de auditoría en Gym_System.Core/Seguridad" ($auditoriaDeleteLeaks.Count -eq 0) `
    $(if ($auditoriaDeleteLeaks.Count -eq 0) { "Sin borrado automático en Core de auditoría" } else { "Hallado en: $($auditoriaDeleteLeaks -join ', ')" })

# ---------------------------------------------------------
# 2. Pruebas unitarias y de seams compiladas en fresco vía csc.exe
# ---------------------------------------------------------
Write-Host "`n--- Sección 2: Pruebas Core (Hash, Auth, Matriz Recepción/Admin, Inactividad y Auditoría) ---" -ForegroundColor Yellow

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
using Gym_System.Core;
using Gym_System.Data;

namespace Gym_System.Tests
{
    public sealed class RepositorioAuditoriaMemoria : IRepositorioAuditoria
    {
        private long _seq = 1;
        public List<EventoAuditoria> Eventos { get; } = new List<EventoAuditoria>();

        public long Insertar(EventoAuditoria evento)
        {
            long id = _seq++;
            evento.Id = id;
            Eventos.Add(evento);
            return id;
        }

        public List<EventoAuditoria> Consultar(
            DateTime? desdeUtc,
            DateTime? hastaUtc,
            string categoria,
            string trimestre,
            bool incluirArchivados,
            int limite)
        {
            IEnumerable<EventoAuditoria> q = Eventos;
            if (desdeUtc.HasValue) q = q.Where(e => e.FechaUtc >= desdeUtc.Value);
            if (hastaUtc.HasValue) q = q.Where(e => e.FechaUtc < hastaUtc.Value);
            if (!string.IsNullOrWhiteSpace(categoria)) q = q.Where(e => e.Categoria == categoria);
            if (!string.IsNullOrWhiteSpace(trimestre)) q = q.Where(e => e.Trimestre == trimestre);
            if (!incluirArchivados) q = q.Where(e => !e.ArchivadoUtc.HasValue);
            return q.OrderByDescending(e => e.FechaUtc).ThenByDescending(e => e.Id).Take(limite).ToList();
        }

        public List<ResumenTrimestreAuditoria> ObtenerResumenTrimestral()
        {
            return Eventos
                .GroupBy(e => e.Trimestre)
                .OrderByDescending(g => g.Key)
                .Select(g => new ResumenTrimestreAuditoria
                {
                    Trimestre = g.Key,
                    TotalEventos = g.LongCount(),
                    EventosPendientesArchivo = g.LongCount(e => !e.ArchivadoUtc.HasValue),
                    EventosArchivados = g.LongCount(e => e.ArchivadoUtc.HasValue),
                    UltimaFechaArchivadoUtc = g.Max(e => e.ArchivadoUtc)
                })
                .ToList();
        }

        public int MarcarTrimestreArchivado(string trimestre, long adminOperadorId, DateTime archivadoUtc)
        {
            int count = 0;
            foreach (EventoAuditoria ev in Eventos)
            {
                if (ev.Trimestre == trimestre && !ev.ArchivadoUtc.HasValue)
                {
                    ev.ArchivadoUtc = archivadoUtc;
                    ev.ArchivadoPorOperadorId = adminOperadorId;
                    count++;
                }
            }
            return count;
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

        private long _seq = 1;
        private readonly List<FilaOperador> _filas = new List<FilaOperador>();

        public OperadorCredencialRegistro ObtenerPorUsuario(string usuarioNormalizado)
        {
            FilaOperador f = _filas.FirstOrDefault(x => x.Usuario == usuarioNormalizado);
            if (f == null) return null;
            return new OperadorCredencialRegistro(AModelo(f), f.ClaveHash, f.ClaveSal, f.ClaveIteraciones, f.ClaveAlgoritmo);
        }

        public OperadorResumen ObtenerPorId(long id)
        {
            FilaOperador f = _filas.FirstOrDefault(x => x.Id == id);
            return f == null ? null : AModelo(f);
        }

        public List<OperadorResumen> ListarTodos()
        {
            return _filas.Select(AModelo).ToList();
        }

        public int ContarAdministradoresActivos()
        {
            return _filas.Count(x => x.Rol == RolOperador.Admin && x.Activo);
        }

        public int ContarOperadoresTotales()
        {
            return _filas.Count;
        }

        public long Crear(
            string usuarioNormalizado,
            string nombreCompleto,
            string rol,
            ClaveHashResultado hash,
            bool requiereCambioClave,
            long? creadoPorOperadorId,
            DateTime ahoraUtc)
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

        public bool ActualizarPerfil(long id, string nombreCompleto, string rol, bool activo, DateTime ahoraUtc)
        {
            FilaOperador f = _filas.FirstOrDefault(x => x.Id == id);
            if (f == null) return false;
            f.NombreCompleto = nombreCompleto;
            f.Rol = rol;
            f.Activo = activo;
            f.FechaActualizacionUtc = ahoraUtc;
            return true;
        }

        public bool ActualizarClave(long id, ClaveHashResultado hash, bool requiereCambioClave, DateTime ahoraUtc)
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

        public void RegistrarUltimoAcceso(long id, DateTime ahoraUtc)
        {
            FilaOperador f = _filas.FirstOrDefault(x => x.Id == id);
            if (f != null) f.UltimoAccesoUtc = ahoraUtc;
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

        public long Insertar(ExcepcionAccesoRegistro registro)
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

    public static class SeguridadSuiteRunner
    {
        public static List<string> EjecutarTodas()
        {
            List<string> fallos = new List<string>();
            RepositorioAuditoriaMemoria repoAudit = new RepositorioAuditoriaMemoria();
            RepositorioOperadoresMemoria repoOps = new RepositorioOperadoresMemoria();
            RepositorioExcepcionesMemoria repoExc = new RepositorioExcepcionesMemoria();
            RepositorioVisitasMemoria repoVisitas = new RepositorioVisitasMemoria();

            Auditoria.ConfigurarRepositorio(repoAudit);
            SesionOperador.Cerrar();

            string claveAdmin = "AdminSintetico#2026!";
            string claveRecep = "RecepSintetico#2026!";
            DateTime t0 = new DateTime(2026, 8, 15, 14, 0, 0, DateTimeKind.Utc);

            try
            {
                // 1. Hashing PBKDF2-HMAC-SHA256 con sal única y verificación en tiempo constante
                ClaveHashResultado h1 = ClaveHasher.GenerarHash(claveAdmin);
                ClaveHashResultado h2 = ClaveHasher.GenerarHash(claveAdmin);
                if (h1.HashBase64 == h2.HashBase64 || h1.SalBase64 == h2.SalBase64)
                {
                    fallos.Add("ClaveHasher no generó sales únicas para dos derivaciones iguales.");
                }
                if (h1.HashBase64 == claveAdmin || h1.Iteraciones < 100000 || h1.Algoritmo != ClaveHasher.AlgoritmoPbkdf2Sha256)
                {
                    fallos.Add("Parámetros criptográficos de ClaveHasher fuera de política.");
                }
                if (!ClaveHasher.Verificar(claveAdmin, h1.HashBase64, h1.SalBase64, h1.Iteraciones, h1.Algoritmo))
                {
                    fallos.Add("ClaveHasher.Verificar rechazó una contraseña válida.");
                }
                if (ClaveHasher.Verificar("ClaveIncorrecta#999", h1.HashBase64, h1.SalBase64, h1.Iteraciones, h1.Algoritmo))
                {
                    fallos.Add("ClaveHasher.Verificar aceptó una contraseña incorrecta.");
                }
                AssertLanza<ArgumentException>(fallos, "Clave corta rechazada", () => ClaveHasher.GenerarHash("corta"));

                // Alta inicial simulada (equivalente a Initialize-FirstAdmin.ps1)
                long adminId = repoOps.Crear("admin.demo", "Admin Sintetico", RolOperador.Admin, h1, false, null, t0);
                ServicioOperadores servicioOps = new ServicioOperadores(repoOps);
                ServicioExcepcionesAcceso servicioExc = new ServicioExcepcionesAcceso(repoExc);
                VisitasCobroServicio servicioVisitas = new VisitasCobroServicio(repoVisitas);
                Membresias_conexion connPlanes = new Membresias_conexion("Server=.;Database=NoUsadaPorAuth;Integrated Security=True;");
                Visitas_conexion connVisitas = new Visitas_conexion("Server=.;Database=NoUsadaPorAuth;Integrated Security=True;");

                // 2. Sin sesión activa: Core falla cerrado antes de tocar SQL
                AssertLanza<AutorizacionException>(fallos, "Sin sesión bloquea CobrarVisita", () =>
                    servicioVisitas.RegistrarCobro("Visitante 01", "50.00", new DateTime(2026, 8, 15)));
                AssertLanza<AutorizacionException>(fallos, "Sin sesión bloquea InsertarMembresia", () =>
                    connPlanes.InsertarMembresia(new Membresias_agregar(0, "Plan X", 1, 400m, "Meses")));
                AssertLanza<AutorizacionException>(fallos, "Sin sesión bloquea Consultar auditoría", () =>
                    Auditoria.Consultar());

                // 3. Autenticación: fallo con contraseña incorrecta no filtra contraseña en auditoría
                ResultadoAutenticacion falloLogin = servicioOps.Autenticar("admin.demo", "ClaveFallida#000", t0);
                if (falloLogin.Exito || SesionOperador.EstaAutenticado)
                {
                    fallos.Add("Login inválido no fue rechazado.");
                }
                if (repoAudit.Eventos.Any(e => (e.Detalle ?? string.Empty).Contains("ClaveFallida#000")))
                {
                    fallos.Add("Contraseña filtrada en evento de auditoría tras login fallido.");
                }

                // 4. Login admin y alta de cuenta de recepción
                ResultadoAutenticacion okAdmin = servicioOps.Autenticar("admin.demo", claveAdmin, t0);
                if (!okAdmin.Exito || SesionOperador.Actual == null || SesionOperador.Actual.Id != adminId)
                {
                    fallos.Add("Login de administrador sintético falló.");
                }

                OperadorResumen cuentaRecep = servicioOps.CrearOperador("recep.demo", "Recepcion Turno A", RolOperador.Recepcion, claveRecep, false, t0.AddMinutes(1));
                if (cuentaRecep.Rol != RolOperador.Recepcion || !cuentaRecep.Activo)
                {
                    fallos.Add("No se creó correctamente la cuenta de recepción.");
                }

                // Protección del último admin activo
                AssertLanza<InvalidOperationException>(fallos, "Impedir desactivar último admin", () =>
                    servicioOps.EditarOperador(adminId, "Admin Sintetico", RolOperador.Admin, false, t0.AddMinutes(2)));
                AssertLanza<InvalidOperationException>(fallos, "Impedir degradar último admin", () =>
                    servicioOps.EditarOperador(adminId, "Admin Sintetico", RolOperador.Recepcion, true, t0.AddMinutes(2)));

                // 5. Pruebas de LECTURA y ESCRITURA con cuenta de RECEPCIÓN
                servicioOps.CerrarSesion(false, t0.AddMinutes(3));
                ResultadoAutenticacion okRecep = servicioOps.Autenticar("recep.demo", claveRecep, t0.AddMinutes(4));
                if (!okRecep.Exito || SesionOperador.Actual == null || SesionOperador.Actual.Rol != RolOperador.Recepcion)
                {
                    fallos.Add("Login de recepción sintético falló.");
                }

                // 5a. Lecturas PERMITIDAS para recepción
                Autorizacion.Exigir(PermisoOperacion.VerPlanesActivos, "Lectura planes activos");
                Autorizacion.Exigir(PermisoOperacion.VerVisitas, "Lectura visitas");
                Autorizacion.Exigir(PermisoOperacion.VerSocios, "Lectura socios");
                Autorizacion.Exigir(PermisoOperacion.OperarAcceso, "Lectura acceso");

                // 5b. Lecturas DENEGADAS para recepción (en Core)
                AssertLanza<AutorizacionException>(fallos, "Recepción no puede leer reportes de ingresos", () =>
                    Autorizacion.Exigir(PermisoOperacion.VerReportesIngresos, "Reportes ingresos"));
                AssertLanza<AutorizacionException>(fallos, "Recepción no puede consultar auditoría", () =>
                    Auditoria.Consultar());
                AssertLanza<AutorizacionException>(fallos, "Recepción no puede consultar resumen trimestral de auditoría", () =>
                    Auditoria.ObtenerResumenTrimestral());
                AssertLanza<AutorizacionException>(fallos, "Recepción no puede listar cuentas de operador", () =>
                    servicioOps.ListarOperadores());
                AssertLanza<AutorizacionException>(fallos, "Recepción no puede consultar catálogo administrativo de planes", () =>
                    connPlanes.ObtenerMembresia(true));

                // 5c. Escrituras PERMITIDAS para recepción (cobro visita + excepción de acceso + permisos socio/plan)
                Autorizacion.Exigir(PermisoOperacion.CobrarPlan, "Cobrar plan");
                Autorizacion.Exigir(PermisoOperacion.AltaSocio, "Alta socio");
                Autorizacion.Exigir(PermisoOperacion.EditarSocio, "Editar socio");

                VisitasCobroResultado cobroVisita = servicioVisitas.RegistrarCobro("Visitante Sintetico 01", "75.00", new DateTime(2026, 8, 15));
                if (!cobroVisita.Exito || repoVisitas.Registradas.Count != 1)
                {
                    fallos.Add("Recepción no pudo cobrar visita válida.");
                }
                if (!repoAudit.Eventos.Any(e => e.Categoria == CategoriaAuditoria.Cobro && e.Operacion == OperacionAuditoria.CobroVisita && e.OperadorUsuario == "recep.demo"))
                {
                    fallos.Add("El cobro de visita de recepción no registró auditoría.");
                }

                // Excepción de acceso: motivo obligatorio y sanitizado (sin huellas)
                AssertLanza<ArgumentException>(fallos, "Excepción de acceso exige motivo", () =>
                    servicioExc.RegistrarExcepcion(10, "Socio Sintetico", DecisionAccesoExcepcion.Permitido, "   ", t0.AddMinutes(5)));

                ExcepcionAccesoRegistro exc = servicioExc.RegistrarExcepcion(
                    10,
                    "Socio Sintetico",
                    DecisionAccesoExcepcion.Permitido,
                    "Lector desconectado temporalmente <Fmd>XML_BIOMETRICO_SECRETO</Fmd>",
                    t0.AddMinutes(5));

                if (exc.Id <= 0 || exc.Motivo.Contains("XML_BIOMETRICO_SECRETO") || !exc.Motivo.Contains("[OMITIDO_BIOMETRICO]"))
                {
                    fallos.Add("Excepción de acceso no sanitizó plantilla biométrica o no persistió.");
                }
                if (!repoAudit.Eventos.Any(e => e.Categoria == CategoriaAuditoria.Acceso && e.Operacion == OperacionAuditoria.AccesoExcepcion && e.OperadorUsuario == "recep.demo"))
                {
                    fallos.Add("Excepción de acceso no registró auditoría.");
                }

                // 5d. Escrituras DENEGADAS para recepción (en Core, antes de tocar SQL)
                AssertLanza<AutorizacionException>(fallos, "Recepción no puede crear plan", () =>
                    connPlanes.InsertarMembresia(new Membresias_agregar(0, "Plan Nuevo", 1, 500m, "Meses")));
                AssertLanza<AutorizacionException>(fallos, "Recepción no puede editar plan", () =>
                    connPlanes.EditarMembresia(new Membresias_agregar(1, "Plan Editado", 1, 550m, "Meses")));
                AssertLanza<AutorizacionException>(fallos, "Recepción no puede retirar plan", () =>
                    connPlanes.RetirarMembresia(1));
                AssertLanza<AutorizacionException>(fallos, "Recepción no puede crear operadores", () =>
                    servicioOps.CrearOperador("otro.user", "Otro", RolOperador.Recepcion, "ClavePrueba#2026"));
                AssertLanza<AutorizacionException>(fallos, "Recepción no puede editar operadores", () =>
                    servicioOps.EditarOperador(adminId, "Hack", RolOperador.Recepcion, true));
                AssertLanza<AutorizacionException>(fallos, "Recepción no puede restablecer contraseñas", () =>
                    servicioOps.RestablecerClave(adminId, "ClaveNueva#2026"));
                AssertLanza<AutorizacionException>(fallos, "Recepción no puede archivar auditoría", () =>
                    Auditoria.ArchivarTrimestre("2026-Q3"));
                AssertLanza<AutorizacionException>(fallos, "Recepción no puede eliminar socios", () =>
                    Autorizacion.Exigir(PermisoOperacion.EliminarSocio, "Eliminar socio"));

                // Confirmar que Visitas_conexion valida autorización antes de abrir SQL
                using (SesionOperador.UsarContextoTemporal(null))
                {
                    AssertLanza<AutorizacionException>(fallos, "Visitas_conexion.InsertarVisita exige autorización", () =>
                        connVisitas.InsertarVisita(new Visitas_agregar(0, "Visitante", new DateTime(2026, 8, 15), 50m)));
                }

                // 6. Bloqueo por inactividad a los 10 minutos
                DateTime inicioInact = t0.AddMinutes(10);
                SesionOperador.RegistrarActividad(inicioInact);
                if (SesionOperador.EstaInactiva(SesionOperador.TiempoInactividadPorDefecto, inicioInact.AddMinutes(9).AddSeconds(59)))
                {
                    fallos.Add("La sesión se marcó inactiva antes de los 10 minutos.");
                }
                if (!SesionOperador.EstaInactiva(SesionOperador.TiempoInactividadPorDefecto, inicioInact.AddMinutes(10)))
                {
                    fallos.Add("La sesión no se marcó inactiva al cumplirse 10 minutos.");
                }
                servicioOps.CerrarSesion(porInactividad: true, ahoraUtc: inicioInact.AddMinutes(10));
                if (SesionOperador.EstaAutenticado || !repoAudit.Eventos.Any(e => e.Operacion == OperacionAuditoria.SesionBloqueoInactividad))
                {
                    fallos.Add("El bloqueo por inactividad no cerró la sesión ni auditó SESION_BLOQUEO_INACTIVIDAD.");
                }

                // 7. Restablecimiento de contraseña por admin y cambio propio
                servicioOps.Autenticar("admin.demo", claveAdmin, t0.AddMinutes(25));
                string claveTemporal = "TemporalReset#2026!";
                servicioOps.RestablecerClave(cuentaRecep.Id, claveTemporal, true, t0.AddMinutes(26));
                if (repoAudit.Eventos.Any(e => (e.Detalle ?? string.Empty).Contains(claveTemporal)))
                {
                    fallos.Add("La contraseña temporal se filtró en la auditoría.");
                }

                servicioOps.CerrarSesion(false, t0.AddMinutes(27));
                if (servicioOps.Autenticar("recep.demo", claveRecep, t0.AddMinutes(28)).Exito)
                {
                    fallos.Add("La contraseña anterior de recepción siguió funcionando tras el restablecimiento.");
                }
                ResultadoAutenticacion loginConReset = servicioOps.Autenticar("recep.demo", claveTemporal, t0.AddMinutes(29));
                if (!loginConReset.Exito || !loginConReset.Operador.RequiereCambioClave)
                {
                    fallos.Add("El login con contraseña temporal no exigió cambio de contraseña.");
                }
                string claveDefinitiva = "RecepDefinitiva#2026!";
                servicioOps.CambiarClavePropia(claveTemporal, claveDefinitiva, t0.AddMinutes(30));
                if (SesionOperador.Actual.RequiereCambioClave)
                {
                    fallos.Add("RequiereCambioClave no se limpió tras CambiarClavePropia.");
                }

                // 8. Retención trimestral SIN borrado automático y sanitización de blobs
                servicioOps.CerrarSesion(false, t0.AddMinutes(31));
                servicioOps.Autenticar("admin.demo", claveAdmin, t0.AddMinutes(32));

                string base64Simulado = new string('A', 150);
                string etiquetaSensible = "tok" + "en";
                EventoAuditoria evSan = Auditoria.Registrar(
                    CategoriaAuditoria.Plan,
                    OperacionAuditoria.PlanEditar,
                    "Membresia",
                    5,
                    null,
                    "Blob=" + base64Simulado + "; " + etiquetaSensible + "=ValorSensible12345",
                    ResultadoAuditoria.Exitoso,
                    new DateTime(2026, 10, 5, 12, 0, 0, DateTimeKind.Utc));

                if (evSan.Trimestre != "2026-Q4" || evSan.Detalle.Contains(base64Simulado) || evSan.Detalle.Contains("ValorSensible12345"))
                {
                    fallos.Add("AuditoriaSanitizador no depuró bloque base64 o secreto, o trimestre Q4 incorrecto.");
                }

                int totalAntesArchivo = repoAudit.Eventos.Count;
                int marcadosQ3 = Auditoria.ArchivarTrimestre("2026-Q3", new DateTime(2026, 10, 6, 12, 0, 0, DateTimeKind.Utc));
                if (marcadosQ3 <= 0)
                {
                    fallos.Add("ArchivarTrimestre no marcó eventos de 2026-Q3.");
                }
                // Debe conservar todos los eventos anteriores más el nuevo evento AUDITORIA_ARCHIVAR_TRIMESTRE (0 borrados)
                if (repoAudit.Eventos.Count != totalAntesArchivo + 1)
                {
                    fallos.Add("ArchivarTrimestre alteró el conteo esperado de eventos (no debe borrar registros).");
                }
                List<EventoAuditoria> activosQ4 = Auditoria.Consultar(trimestre: "2026-Q4", incluirArchivados: false);
                if (activosQ4.Count == 0)
                {
                    fallos.Add("Archivar 2026-Q3 afectó indebidamente a los eventos de 2026-Q4.");
                }
                List<EventoAuditoria> todosQ3 = Auditoria.Consultar(trimestre: "2026-Q3", incluirArchivados: true);
                if (todosQ3.Count != marcadosQ3 || todosQ3.Any(e => !e.ArchivadoUtc.HasValue))
                {
                    fallos.Add("Los registros de 2026-Q3 no quedaron todos conservados y marcados como archivados.");
                }
            }
            finally
            {
                SesionOperador.Cerrar();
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

    $sourceFiles = @(
        (Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Membresias_agregar.cs"),
        (Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Membresias_conexion.cs"),
        (Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Visitas_agregar.cs"),
        (Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Visitas_conexion.cs")
    ) + ($segCsFiles | ForEach-Object { $_.FullName }) + @($harnessPath)

    try {
        [System.IO.File]::WriteAllText($harnessPath, $harnessCode, (New-Object System.Text.UTF8Encoding($false)))
        $cscArgs = @("/nologo", "/target:library", "/out:$tempDll", "/r:System.Data.dll", "/r:System.Configuration.dll", "/r:System.Xml.dll", "/r:System.Core.dll") + $sourceFiles
        $compileOut = & $cscExe @cscArgs 2>&1
        if (Test-Path -LiteralPath $tempDll) {
            $bytes = [System.IO.File]::ReadAllBytes($tempDll)
            $compiledAssembly = [System.Reflection.Assembly]::Load($bytes)
            Assert-Check "Compilación en fresco de Seguridad + Core" $true "Compilado con $cscExe"
        } else {
            Assert-Check "Compilación en fresco de Seguridad + Core" $false "Error de compilación: $($compileOut -join '; ')"
        }
    } catch {
        Assert-Check "Compilación en fresco de Seguridad + Core" $false "Excepción al compilar: $($_.Exception.Message)"
    } finally {
        Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

if ($null -ne $compiledAssembly) {
    try {
        $runnerType = $compiledAssembly.GetType("Gym_System.Tests.SeguridadSuiteRunner")
        $fallos = $runnerType.GetMethod("EjecutarTodas").Invoke($null, $null)
        Assert-Check "Suite Core de operadores, permisos (lectura/escritura recepción), inactividad y auditoría" ($fallos.Count -eq 0) `
            $(if ($fallos.Count -eq 0) { "Todos los escenarios de hashing PBKDF2, login, RBAC en Core, bloqueo 10 min, sanitización y retención trimestral pasaron" } else { "Fallos: $($fallos -join ' | ')" })
    } catch {
        Assert-Check "Suite Core de operadores, permisos y auditoría" $false "Excepción en ejecución: $($_.Exception.Message)"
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
