<#
.SYNOPSIS
    Suite de pruebas del paquete versionado, instalación, actualización y reversión (Issue #14).
.DESCRIPTION
    Sección 1 (estática): sintaxis y codificación de los scripts, plantillas de entorno sin secretos (incluida ruta UNC
                         en entorno-red.psd1), documentación unificada (RTE x86 para AnyCPU-32BitPreferred), CI y
                         funciones del módulo común (arquitectura PE, fusión y preservación cifrada de configuración,
                         integridad con -Force sobre archivos ocultos, SDK exacto, ACL restringida).
    Sección 2 (paquete):  construye (o recibe) el .zip con scripts/Build-Package.ps1 y valida nombre versionado,
                         SHA-256, manifiesto, arquitectura, dependencias, exclusión del SDK y rechazo de .exe.config
                         con credenciales.
    Sección 3 (SQL):      ensayo completamente aislado en una instancia SQL Server LocalDB efímera de nombre único
                         creada y eliminada por esta corrida (rechaza MSSQLLocalDB y cualquier instancia preexistente;
                         nunca borra bases ajenas):
                           - migraciones 001..003 desde la base inicial histórica (v1, con datos) y desde
                             database/SistemaGimnasio.sql, re-ejecución idempotente y convergencia de esquema;
                           - instalación en carpeta personalizada con endurecimiento/verificación de ACL, casos de falla
                             cerrada (falta/alteración de .sha256, ocultos en modo directorio, SDK alterado antes de tocar
                             SQL, modo red sin UNC, BackupDirectory con ACL insegura), arranque de humo verificando ventana
                             principal esperada y ausencia de diálogos de error;
                           - actualización conservando connectionStrings cifrada (configProtectionProvider), validación de
                             alineación instancia/base, fallo inyectado al renombrar (archivo bloqueado) con compensación,
                             migración fallida con restauración automática;
                           - reversión: falla cerrada sin registro/otra versión/bak alterado antes de respaldar, rechazo en
                             otra instancia/base (RESTORE HEADERONLY), preservación de .bak >14 días (-SkipRetention), fallo
                             inyectado al renombrar en -Rollback con compensación, recuperación automática (-RecoverOnly) tras
                             interrupción en SINGLE_USER y RESTORING, y reversión completa v2 -> v1.
    Cualquier excepción no controlada cuenta como fallo (exit 1). Con -RequireSql la fase SQL nunca se omite.
.PARAMETER PackagePath
    Paquete .zip ya generado (p. ej. por el paso de CI). Si se omite se construye desde -BinDirectory.
.PARAMETER BinDirectory
    Salida Release (por defecto Sistema_Gimnasio\bin\Release).
.PARAMETER SqlServerInstance
    Nombre de instancia LocalDB efímera y NO preexistente opcional (p. ej. "(localdb)\GymPkgCustom_1").
    Si se omite, el script crea y elimina automáticamente una instancia LocalDB única por corrida.
    Se rechazan MSSQLLocalDB, instancias no LocalDB y cualquier instancia preexistente.
.PARAMETER RequireSql
    Falla si no hay SqlLocalDB, paquete o sqlcmd en lugar de omitir las secciones 2 y 3.
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts/test-paquete.ps1 -RequireSql
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = "",
    [string]$PackagePath = "",
    [string]$BinDirectory = "",
    [string]$SqlServerInstance = "",
    [string]$SqlcmdPath = "",
    [switch]$RequireSql,
    [switch]$KeepWorkDirectory
)

$ErrorActionPreference = "Stop"
$script:totalChecks = 0
$script:passedChecks = 0
$script:failedChecks = 0
$script:skipped = New-Object System.Collections.Generic.List[string]

function Assert-Check {
    param([string]$Name, [bool]$Success, [string]$Message = "")
    $script:totalChecks++
    if ($Success) {
        $script:passedChecks++
        Write-Host "[PASS] $($Name): $Message" -ForegroundColor Green
    } else {
        $script:failedChecks++
        Write-Host "[FAIL] $($Name): $Message" -ForegroundColor Red
    }
}

function Write-Section([string]$Title) { Write-Host "`n--- $Title ---" -ForegroundColor Yellow }

function Find-SqlLocalDbExe {
    $cmd = Get-Command "sqllocaldb.exe" -ErrorAction SilentlyContinue
    if ($null -ne $cmd) { return $cmd.Source }
    $found = Get-ChildItem -Path "C:\Program Files\Microsoft SQL Server\*\Tools\Binn\SqlLocalDB.exe" -ErrorAction SilentlyContinue |
        Sort-Object FullName -Descending | Select-Object -First 1
    if ($null -ne $found) { return $found.FullName }
    return $null
}

function Get-LocalDbInstances([string]$SqlLocalDbExe) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $raw = & $SqlLocalDbExe info 2>&1
    } finally { $ErrorActionPreference = $prev }
    return @($raw | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { $_.Trim() })
}

function Assert-SafeEphemeralInstanceRequest([string]$RequestedInstance, [string]$SqlLocalDbExe) {
    if ([string]::IsNullOrWhiteSpace($RequestedInstance)) { return "" }
    if ($RequestedInstance -notmatch '^(?i)\(localdb\)\\([A-Za-z0-9_\-]+)$') {
        throw "Guardrail: -SqlServerInstance '$RequestedInstance' rechazada. Solo se permite una instancia LocalDB efímera nueva (sin usar instancias compartidas ni SQL Server real)."
    }
    $instName = $Matches[1]
    $reserved = @("MSSQLLocalDB", "ProjectsV13", "ProjectsV12", "v11.0", "v12.0")
    foreach ($r in $reserved) {
        if ($instName.Equals($r, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "Guardrail: la instancia compartida '(localdb)\$instName' está prohibida para proteger bases preexistentes del usuario. Omita -SqlServerInstance para usar una instancia LocalDB efímera única."
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($SqlLocalDbExe)) {
        $existing = Get-LocalDbInstances -SqlLocalDbExe $SqlLocalDbExe
        foreach ($e in $existing) {
            if ($e.Equals($instName, [System.StringComparison]::OrdinalIgnoreCase)) {
                throw "Guardrail: la instancia LocalDB '$instName' ya existe; el ensayo nunca reutiliza ni borra instancias preexistentes."
            }
        }
    }
    return $instName
}

# Guardrail inmediato antes de hacer nada si el llamador pidió una instancia prohibida o preexistente
if (-not [string]::IsNullOrWhiteSpace($SqlServerInstance)) {
    try {
        $preLocalDb = Find-SqlLocalDbExe
        [void](Assert-SafeEphemeralInstanceRequest -RequestedInstance $SqlServerInstance -SqlLocalDbExe $preLocalDb)
    } catch {
        Write-Host "[FAIL] Guardrail instancia LocalDB: $($_.Exception.Message)" -ForegroundColor Red
        exit 1
    }
}

function Invoke-ChildScript {
    <# Ejecuta un script en un proceso powershell.exe independiente y devuelve código de salida y salida. #>
    param([string]$ScriptPath, [string[]]$Arguments)
    $psArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $ScriptPath) + $Arguments
    $previous = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $out = & powershell.exe @psArgs 2>&1
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $previous }
    $text = (@($out) | ForEach-Object { if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } else { [string]$_ } }) -join [Environment]::NewLine
    return [PSCustomObject]@{ ExitCode = $code; Output = $text }
}

function Show-ChildOutput($Result, [string]$Label) {
    Write-Host "      ---- salida de $Label (código $($Result.ExitCode)) ----" -ForegroundColor DarkGray
    foreach ($l in ($Result.Output -split "`r?`n")) { Write-Host "      | $l" -ForegroundColor DarkGray }
}

function New-SqlConnection([string]$Instance, [string]$Database) {
    $b = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
    $b["Data Source"] = $Instance
    $b["Initial Catalog"] = $Database
    $b["Integrated Security"] = $true
    $b["Pooling"] = $false
    $b["Connect Timeout"] = 30
    $c = New-Object System.Data.SqlClient.SqlConnection($b.ConnectionString)
    $c.Open()
    return $c
}

function Invoke-SqlNonQuery([string]$Instance, [string]$Database, [string]$Sql) {
    $c = New-SqlConnection $Instance $Database
    try {
        $cmd = $c.CreateCommand(); $cmd.CommandTimeout = 120; $cmd.CommandText = $Sql
        [void]$cmd.ExecuteNonQuery()
    } finally { $c.Dispose() }
}

function Invoke-SqlScalar([string]$Instance, [string]$Database, [string]$Sql) {
    $c = New-SqlConnection $Instance $Database
    try {
        $cmd = $c.CreateCommand(); $cmd.CommandTimeout = 120; $cmd.CommandText = $Sql
        return $cmd.ExecuteScalar()
    } finally { $c.Dispose() }
}

function Get-SqlRows([string]$Instance, [string]$Database, [string]$Sql) {
    $c = New-SqlConnection $Instance $Database
    try {
        $cmd = $c.CreateCommand(); $cmd.CommandTimeout = 120; $cmd.CommandText = $Sql
        $r = $cmd.ExecuteReader()
        $rows = New-Object System.Collections.Generic.List[string]
        try {
            while ($r.Read()) {
                $vals = @()
                for ($i = 0; $i -lt $r.FieldCount; $i++) { $vals += [string]$r.GetValue($i) }
                $rows.Add(($vals -join "|"))
            }
        } finally { $r.Close() }
        return ,$rows
    } finally { $c.Dispose() }
}

function Get-SchemaLines([string]$Instance, [string]$Database) {
    $queries = @(
        "SELECT 'COL', t.name, c.name, ty.name, c.max_length, c.precision, c.scale, c.is_nullable, c.is_identity FROM sys.tables t JOIN sys.columns c ON c.object_id = t.object_id JOIN sys.types ty ON ty.user_type_id = c.user_type_id WHERE t.is_ms_shipped = 0;",
        "SELECT 'FK', fk.name, OBJECT_NAME(fk.parent_object_id), OBJECT_NAME(fk.referenced_object_id), fk.delete_referential_action_desc FROM sys.foreign_keys fk;",
        "SELECT 'IX', OBJECT_NAME(i.object_id), i.name, i.is_unique, ISNULL(i.filter_definition, N'') FROM sys.indexes i JOIN sys.tables t ON t.object_id = i.object_id WHERE i.name IS NOT NULL AND i.is_primary_key = 0 AND t.is_ms_shipped = 0;",
        "SELECT 'CK', OBJECT_NAME(ck.parent_object_id), ck.name FROM sys.check_constraints ck;",
        "SELECT 'DF', OBJECT_NAME(dc.parent_object_id), COL_NAME(dc.parent_object_id, dc.parent_column_id), dc.definition FROM sys.default_constraints dc;",
        "SELECT 'OBJ', o.type, SCHEMA_NAME(o.schema_id), o.name FROM sys.objects o WHERE o.is_ms_shipped = 0 AND o.type IN ('U', 'V', 'P', 'FN', 'IF', 'TF', 'TR');"
    )
    $all = New-Object System.Collections.Generic.List[string]
    foreach ($q in $queries) { foreach ($row in (Get-SqlRows $Instance $Database $q)) { $all.Add($row) } }
    return ,(@($all) | Sort-Object)
}

function Get-DataLines([string]$Instance, [string]$Database) {
    $tables = Get-SqlRows $Instance $Database "SELECT QUOTENAME(SCHEMA_NAME(schema_id)) + '.' + QUOTENAME(name) FROM sys.tables WHERE is_ms_shipped = 0 ORDER BY 1;"
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($t in $tables) {
        $v = Get-SqlRows $Instance $Database "SELECT COUNT_BIG(*), ISNULL(CAST(CHECKSUM_AGG(BINARY_CHECKSUM(*)) AS VARCHAR(20)), 'null') FROM $t;"
        $lines.Add("$t|$($v[0])")
    }
    return ,$lines
}

function Get-DbFingerprint([string]$Instance, [string]$Database) {
    $all = New-Object System.Collections.Generic.List[string]
    foreach ($l in (Get-SchemaLines $Instance $Database)) { $all.Add([string]$l) }
    foreach ($l in (Get-DataLines $Instance $Database)) { $all.Add([string]$l) }
    $text = ($all.ToArray() -join "`n")
    Write-Host ("      huella [{0}]: {1} líneas, {2}" -f $Database, $all.Count, (Get-TextSha256 $text)) -ForegroundColor DarkGray
    return $text
}

function Get-TextSha256([string]$Text) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text))) -replace '-', '').Substring(0, 16) } finally { $sha.Dispose() }
}

function Compare-Lines($Expected, $Actual) {
    $diff = @(Compare-Object -ReferenceObject @($Expected) -DifferenceObject @($Actual))
    return ($diff | ForEach-Object { "$($_.SideIndicator) $($_.InputObject)" }) -join "; "
}

function Get-DirFingerprint([string]$Dir) {
    $leaf = Split-Path -Leaf $Dir
    $rootItem = Get-ChildItem -LiteralPath (Split-Path -Parent $Dir) -Directory | Where-Object { $_.Name -eq $leaf } | Select-Object -First 1
    if ($null -eq $rootItem) { return "" }
    $root = $rootItem.FullName.TrimEnd('\')
    $lines = foreach ($f in (Get-ChildItem -LiteralPath $root -Recurse -File | Sort-Object FullName)) {
        $rel = $f.FullName.Substring($root.Length).TrimStart('\')
        if ($rel -match '\.config$') { continue }
        "$rel=" + (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash
    }
    return (@($lines) -join "`n")
}

function Get-IsolatedSchemaScript([string]$SchemaText, [string]$DbName) {
    $s = [regex]::Replace($SchemaText, '(?im)^\s*USE\s+master\s*;.*$', '')
    $s = [regex]::Replace($s, '(?is)IF\s+DB_ID\s*\(\s*''SistemaGimnasio''\s*\)\s*IS\s*NULL\s*BEGIN\s*CREATE\s+DATABASE\s+SistemaGimnasio;\s*END', '')
    $s = [regex]::Replace($s, '(?im)^\s*USE\s+SistemaGimnasio\s*;', "USE [$DbName];")
    return $s
}

function Write-Utf8File([string]$Path, [string]$Content, [bool]$Bom = $false) {
    [System.IO.File]::WriteAllText($Path, $Content, (New-Object System.Text.UTF8Encoding($Bom)))
}

function Protect-TestConfigConnectionStrings([string]$ConfigPath) {
    Add-Type -AssemblyName System.Configuration
    $map = New-Object System.Configuration.ExeConfigurationFileMap
    $map.ExeConfigFilename = (Resolve-Path -LiteralPath $ConfigPath).Path
    $cfg = [System.Configuration.ConfigurationManager]::OpenMappedExeConfiguration($map, [System.Configuration.ConfigurationUserLevel]::None)
    $sec = $cfg.GetSection("connectionStrings")
    if (-not $sec.SectionInformation.IsProtected) {
        $sec.SectionInformation.ProtectSection("DataProtectionConfigurationProvider")
        $sec.SectionInformation.ForceSave = $true
        $cfg.Save([System.Configuration.ConfigurationSaveMode]::Modified)
    }
}

$smokeProbeCode = @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public static class GymSmokeWindowProbe {
    private delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
    [DllImport("user32.dll")] private static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassName(IntPtr hWnd, StringBuilder lpClassName, int nMaxCount);

    public sealed class WindowInfo {
        public long Handle { get; set; }
        public string Title { get; set; }
        public string ClassName { get; set; }
    }

    public static WindowInfo[] GetVisibleWindows(int pid) {
        var list = new List<WindowInfo>();
        EnumWindows(delegate(IntPtr hWnd, IntPtr lParam) {
            uint winPid;
            GetWindowThreadProcessId(hWnd, out winPid);
            if ((int)winPid == pid && IsWindowVisible(hWnd)) {
                var sbTitle = new StringBuilder(512);
                GetWindowText(hWnd, sbTitle, sbTitle.Capacity);
                var sbClass = new StringBuilder(256);
                GetClassName(hWnd, sbClass, sbClass.Capacity);
                list.Add(new WindowInfo { Handle = hWnd.ToInt64(), Title = sbTitle.ToString(), ClassName = sbClass.ToString() });
            }
            return true;
        }, IntPtr.Zero);
        return list.ToArray();
    }
}
"@
if (-not ("GymSmokeWindowProbe" -as [type])) {
    Add-Type -TypeDefinition $smokeProbeCode -Language CSharp
}

$workRoot = $null
$sqllocaldbExe = $null
$createdLocalDbInstances = New-Object System.Collections.Generic.List[string]

try {
    if ([string]::IsNullOrWhiteSpace($RepoRoot)) { $RepoRoot = Split-Path -Parent $PSScriptRoot }
    $RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path
    Import-Module (Join-Path $RepoRoot "scripts\GymPackage.Common.psm1") -Force
    if ([string]::IsNullOrWhiteSpace($BinDirectory)) { $BinDirectory = Join-Path $RepoRoot "Sistema_Gimnasio\bin\Release" }

    Write-Host "=================================================================" -ForegroundColor Cyan
    Write-Host " Pruebas: paquete versionado, instalación y reversión (Issue #14)" -ForegroundColor Cyan
    Write-Host " Repository Root: $RepoRoot" -ForegroundColor Cyan
    Write-Host "=================================================================" -ForegroundColor Cyan

    $buildScript = Join-Path $RepoRoot "scripts\Build-Package.ps1"
    $installScript = Join-Path $RepoRoot "scripts\Install-Gym.ps1"
    $modulePath = Join-Path $RepoRoot "scripts\GymPackage.Common.psm1"
    $selfScript = Join-Path $RepoRoot "scripts\test-paquete.ps1"

    # =================================================================
    Write-Section "Sección 1: Scripts, plantillas, documentación, CI y módulo común"
    # =================================================================
    foreach ($s in @($buildScript, $installScript, $modulePath, $selfScript, (Join-Path $RepoRoot "scripts\Backup-Database.ps1"))) {
        $name = Split-Path -Leaf $s
        $exists = Test-Path -LiteralPath $s -PathType Leaf
        Assert-Check "Existe scripts/$name" $exists
        if (-not $exists) { continue }
        $tokens = $null; $parseErrors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($s, [ref]$tokens, [ref]$parseErrors)
        Assert-Check "Sintaxis PowerShell 5.1 válida (scripts/$name)" (@($parseErrors).Count -eq 0) ((@($parseErrors) | ForEach-Object { $_.Message }) -join "; ")
        $bytes = [System.IO.File]::ReadAllBytes($s)
        $hasBom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
        Assert-Check "UTF-8 con BOM para PowerShell 5.1 (scripts/$name)" $hasBom "Evita que Windows PowerShell 5.1 lea los acentos como ANSI"
    }

    $installText = Get-Content -LiteralPath $installScript -Raw -Encoding UTF8
    Assert-Check "Install-Gym invoca Backup-Database.ps1 con -RequireRestrictedAcl, -AllowedAclPrincipals y -SkipRetention" (
        ($installText -match 'Backup-Database\.ps1') -and ($installText -match 'BACKUP_VERIFIED=OK') -and
        ($installText -match '-RequireRestrictedAcl') -and ($installText -match '-AllowedAclPrincipals') -and ($installText -match '-SkipRetention') -and
        -not ($installText -match '(Set-Content|Out-File|WriteAllText)[^\r\n]*Backup-Database')
    ) "El respaldo usa el script oficial con ACL lista blanca y sin borrar copias previas por retención"
    Assert-Check "Install-Gym soporta -Rollback, -RecoverOnly, -DiagnoseOnly, -InitializeDatabase, -AppSqlUser y -VendorSdkPath" (
        ($installText -match '\[switch\]\$Rollback') -and ($installText -match '\[switch\]\$RecoverOnly') -and ($installText -match '\[switch\]\$DiagnoseOnly') -and
        ($installText -match '\[switch\]\$InitializeDatabase') -and ($installText -match '\$AppSqlUser') -and ($installText -match '\$VendorSdkPath')
    )
    Assert-Check "Install-Gym aplica Configure-SqlLeastPrivilege.sql (rl_GymAppRuntime)" ($installText -match 'Configure-SqlLeastPrivilege\.sql')

    $templates = @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot "deploy\entornos") -Filter "*.psd1" -File)
    Assert-Check "Plantillas de configuración por entorno" ($templates.Count -ge 3) (($templates | ForEach-Object { $_.Name }) -join ", ")
    foreach ($t in $templates) {
        $data = Import-PowerShellDataFile -LiteralPath $t.FullName
        $secretKeys = @($data.Keys | Where-Object { $_ -match '(?i)pass|pwd|secret|token' })
        $rawText = Get-Content -LiteralPath $t.FullName -Raw
        $secretValues = [regex]::IsMatch($rawText, '(?i)(password|pwd)\s*=\s*[^;''"\s<]')
        Assert-Check "Plantilla sin secretos ($($t.Name))" (($secretKeys.Count -eq 0) -and -not $secretValues) "Claves: $(@($data.Keys) -join ', ')"
        Assert-Check "Plantilla con claves de despliegue ($($t.Name))" (($data.ContainsKey("ServerInstance")) -and ($data.ContainsKey("InstallRoot")) -and ($data.ContainsKey("BackupDirectory")))
    }
    $redData = Import-PowerShellDataFile -LiteralPath (Join-Path $RepoRoot "deploy\entornos\entorno-red.psd1")
    Assert-Check "entorno-red.psd1 usa ruta UNC compartida en BackupDirectory" (Test-GymUncPath -Path ([string]$redData.BackupDirectory)) ([string]$redData.BackupDirectory)

    $leeme = Join-Path $RepoRoot "deploy\vendor-sdk-LEEME.txt"
    $leemeText = if (Test-Path -LiteralPath $leeme) { Get-Content -LiteralPath $leeme -Raw -Encoding UTF8 } else { "" }
    Assert-Check "LEEME del SDK: procedencia, derechos y cómo obtenerlo" (
        ($leemeText -match 'HID Global') -and ($leemeText -match '(?i)redistribu') -and ($leemeText -match 'VendorSdkPath') -and ($leemeText -match 'DPUruNet\.dll')
    )

    $fixture = Join-Path $RepoRoot "scripts\fixtures\SistemaGimnasio_v1_inicial.sql"
    Assert-Check "Fixture de base inicial histórica (v1) presente" (Test-Path -LiteralPath $fixture) "scripts/fixtures/SistemaGimnasio_v1_inicial.sql"

    $deployText = Get-Content -LiteralPath (Join-Path $RepoRoot "Docs\DEPLOYMENT.md") -Raw -Encoding UTF8
    $troubleText = Get-Content -LiteralPath (Join-Path $RepoRoot "Docs\TROUBLESHOOTING.md") -Raw -Encoding UTF8
    Assert-Check "DEPLOYMENT.md documenta paquete, instalación, actualización, reversión y recuperación" (
        ($deployText -match 'Build-Package\.ps1') -and ($deployText -match 'Install-Gym\.ps1') -and ($deployText -match '-Rollback') -and ($deployText -match '-RecoverOnly') -and ($deployText -match 'manifest\.json')
    )
    Assert-Check "DEPLOYMENT.md documenta configuración por entorno, UNC en red, permisos SQL y verificación inicial" (
        ($deployText -match 'entorno-monopuesto\.psd1') -and ($deployText -match 'UNC') -and ($deployText -match 'rl_GymAppRuntime') -and ($deployText -match '(?i)verificaci[oó]n inicial') -and ($deployText -match '-DiagnoseOnly')
    )
    Assert-Check "DEPLOYMENT.md unifica §6.2 y §10.1 en RTE x86 para AnyCPU-32BitPreferred" (
        ($deployText -match 'RTE x86') -and ($deployText -match 'AnyCPU-32BitPreferred') -and
        -not ($deployText -match 'Para Windows de 64 bits \(x64\), instale el paquete RTE x64')
    ) "Sin contradicción entre §6.2 y §10.1"
    Assert-Check "DEPLOYMENT.md documenta procedencia y derechos de redistribución del SDK" (
        ($deployText -match '(?i)derechos de redistribuci[oó]n') -and ($deployText -match 'vendor-sdk')
    )
    Assert-Check "DEPLOYMENT.md deja pendiente y plantilla de evidencia del puesto Windows limpio" (
        ($deployText -match '(?i)pendiente') -and ($deployText -match '(?i)puesto Windows limpio') -and ($deployText -match '(?i)plantilla de registro')
    )
    Assert-Check "TROUBLESHOOTING.md cubre diagnóstico, reversión y recuperación (-RecoverOnly)" (
        ($troubleText -match 'Install-Gym\.ps1') -and ($troubleText -match '-DiagnoseOnly') -and ($troubleText -match '-Rollback') -and ($troubleText -match '-RecoverOnly') -and ($troubleText -match 'registro-puesto')
    )

    $ciText = Get-Content -LiteralPath (Join-Path $RepoRoot ".github\workflows\ci.yml") -Raw -Encoding UTF8
    Assert-Check "CI genera el paquete, lo publica como artefacto y ejecuta test-paquete.ps1 sin MSSQLLocalDB" (
        ($ciText -match 'Build-Package\.ps1') -and ($ciText -match 'actions/upload-artifact') -and
        ($ciText -match 'test-paquete\.ps1[^\r\n]*-RequireSql') -and -not ($ciText -match 'test-paquete\.ps1[^\r\n]*MSSQLLocalDB')
    )

    # --- Funciones del módulo común ---
    $xmlAsm = [System.Xml.XmlDocument].Assembly.Location
    $archXml = Get-GymPeArchitecture -Path $xmlAsm
    Assert-Check "Arquitectura PE: ensamblado MSIL del framework = AnyCPU" ($archXml -eq "AnyCPU") "System.Xml.dll -> $archXml"
    $psExe = (Get-Process -Id $PID).Path
    $archPs = Get-GymPeArchitecture -Path $psExe
    $expectedPs = if ([Environment]::Is64BitProcess) { "Nativo-x64" } else { "Nativo-x86" }
    Assert-Check "Arquitectura PE: ejecutable nativo detectado" ($archPs -eq $expectedPs) "powershell.exe -> $archPs"
    Assert-Check "Bitness: AnyCPU-32BitPreferred = proceso de 32 bits" ((Get-GymProcessBitnessForArchitecture -Architecture "AnyCPU-32BitPreferred" -Is64BitOs $true) -eq 32)
    Assert-Check "Bitness: AnyCPU en SO x64 = proceso de 64 bits" ((Get-GymProcessBitnessForArchitecture -Architecture "AnyCPU" -Is64BitOs $true) -eq 64)
    $redacted = Get-GymRedactedConnectionString ("Data Source=x;User ID=u;" + "Pass" + "word=abc123;Encrypt=False")
    Assert-Check "Diagnóstico oculta contraseñas de la cadena de conexión" (($redacted -notmatch 'abc123') -and ($redacted -match '\*\*\*'))
    Assert-Check "Detección de instancia remota vs local" (
        (Test-GymIsRemoteSqlInstance -ServerInstance "SERVIDOR-GYM\SQLEXPRESS01") -and
        (Test-GymIsRemoteSqlInstance -ServerInstance "192.168.1.50,1433") -and
        -not (Test-GymIsRemoteSqlInstance -ServerInstance ".\SQLEXPRESS01") -and
        -not (Test-GymIsRemoteSqlInstance -ServerInstance "(localdb)\GymPkgTest_1") -and
        -not (Test-GymIsRemoteSqlInstance -ServerInstance "localhost\SQLEXPRESS01")
    )

    $unitDir = Join-Path $env:TEMP ("GymPkgUnit_" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
    New-Item -ItemType Directory -Path $unitDir -Force | Out-Null
    try {
        $cfg = Join-Path $unitDir "App.exe.config"
        Write-Utf8File $cfg "<?xml version=`"1.0`" encoding=`"utf-8`"?>`r`n<configuration>`r`n  <connectionStrings>`r`n    <add name=`"GymDbConnection`" connectionString=`"Data Source=.\SQLEXPRESS01;Initial Catalog=SistemaGimnasio;Integrated Security=True`" providerName=`"System.Data.SqlClient`" />`r`n  </connectionStrings>`r`n  <startup><supportedRuntime version=`"v4.0`" sku=`".NETFramework,Version=v4.8`"/></startup>`r`n</configuration>"
        Set-GymConnectionStrings -ConfigPath $cfg -ConnectionStrings @{ GymDbConnection = @{ connectionString = "Data Source=SRV;Initial Catalog=SistemaGimnasio;Integrated Security=True;Application Name=Recepcion"; providerName = "System.Data.SqlClient" } }
        $after = Get-GymConnectionStrings -ConfigPath $cfg
        $cfgText = Get-Content -LiteralPath $cfg -Raw
        Assert-Check "Fusión de configuración conserva el resto del archivo" (
            ($after["GymDbConnection"].connectionString -match 'Application Name=Recepcion') -and ($cfgText -match 'supportedRuntime') -and (@($after.Keys).Count -eq 1)
        )

        # Cifrado de connectionStrings (Item 7)
        $credCfg = Join-Path $unitDir "Cred.exe.config"
        Write-Utf8File $credCfg ("<?xml version=`"1.0`" encoding=`"utf-8`"?><configuration><connectionStrings><add name=`"GymDbConnection`" connectionString=`"Data Source=SRV;Initial Catalog=SistemaGimnasio;User ID=u;" + "Pass" + "word=Sec123`" /></connectionStrings></configuration>")
        $credRes = Test-GymConfigHasCredentials -ConfigPath $credCfg
        Assert-Check "Detector de credenciales identifica Password/User ID en .config" ($credRes.HasCredentials) ($credRes.Reasons -join "; ")

        Protect-TestConfigConnectionStrings -ConfigPath $cfg
        $secEnc = Get-GymConnectionStringsSection -ConfigPath $cfg
        $cfgTarget = Join-Path $unitDir "Target.exe.config"
        Write-Utf8File $cfgTarget "<?xml version=`"1.0`" encoding=`"utf-8`"?>`r`n<configuration>`r`n  <connectionStrings>`r`n    <add name=`"GymDbConnection`" connectionString=`"Data Source=.\SQLEXPRESS01;Initial Catalog=SistemaGimnasio;Integrated Security=True`" providerName=`"System.Data.SqlClient`" />`r`n  </connectionStrings>`r`n  <startup><supportedRuntime version=`"v4.0`" sku=`".NETFramework,Version=v4.8`"/></startup>`r`n</configuration>"
        Set-GymConnectionStringsSection -ConfigPath $cfgTarget -SectionInfo $secEnc
        $targetSec = Get-GymConnectionStringsSection -ConfigPath $cfgTarget
        $targetEff = Get-GymEffectiveConnectionString -ConfigPath $cfgTarget
        Assert-Check "Sección connectionStrings cifrada (configProtectionProvider) se conserva intacta y descifrable" (
            $secEnc.IsEncrypted -and $targetSec.IsEncrypted -and ($targetSec.RawOuterXml -eq $secEnc.RawOuterXml) -and
            $targetEff.DecryptionSucceeded -and ($targetEff.ConnectionString -match 'Application Name=Recepcion')
        ) "Proveedor=$($targetSec.ProtectionProvider)"

        # Integridad con archivos ocultos (-Force, Item 5)
        $pkg = Join-Path $unitDir "pkg"
        New-Item -ItemType Directory -Path (Join-Path $pkg "app") -Force | Out-Null
        Write-Utf8File (Join-Path $pkg "app\a.txt") "uno"
        $fakeManifest = [PSCustomObject]@{ formatoManifiesto = 1; archivos = @([PSCustomObject]@{ ruta = "app/a.txt"; sha256 = (Get-GymFileSha256 -Path (Join-Path $pkg "app\a.txt")); bytes = 3 }) }
        Assert-Check "Integridad: paquete íntegro sin problemas" ((Test-GymPackageIntegrity -PackageRoot $pkg -Manifest $fakeManifest).Count -eq 0)
        Write-Utf8File (Join-Path $pkg "app\a.txt") "dos"
        $p1 = Test-GymPackageIntegrity -PackageRoot $pkg -Manifest $fakeManifest
        Assert-Check "Integridad: detecta archivo alterado" (@($p1 | Where-Object { $_ -match 'SHA-256' }).Count -eq 1) ($p1 -join "; ")
        Write-Utf8File (Join-Path $pkg "app\a.txt") "uno"
        $hiddenFile = Join-Path $pkg "app\.oculto.dll"
        Write-Utf8File $hiddenFile "x"
        [System.IO.File]::SetAttributes($hiddenFile, [System.IO.FileAttributes]::Hidden)
        $p2 = Test-GymPackageIntegrity -PackageRoot $pkg -Manifest $fakeManifest
        Assert-Check "Integridad (-Force): detecta archivo oculto no declarado" (@($p2 | Where-Object { $_ -match 'no declarado.*\.oculto\.dll' }).Count -eq 1) ($p2 -join "; ")
        $traversal = [PSCustomObject]@{ formatoManifiesto = 1; archivos = @([PSCustomObject]@{ ruta = "../fuera.txt"; sha256 = "00"; bytes = 0 }) }
        $p3 = Test-GymPackageIntegrity -PackageRoot $pkg -Manifest $traversal
        Assert-Check "Integridad: rechaza rutas con '..'" (@($p3 | Where-Object { $_ -match 'no permitida' }).Count -eq 1)

        # ACL restringida en InstallRoot personalizado (Item 8)
        $aclRoot = Join-Path $unitDir "custom-root"
        New-Item -ItemType Directory -Path (Join-Path $aclRoot "app"), (Join-Path $aclRoot "staging"), (Join-Path $aclRoot "estado") -Force | Out-Null
        $badAcl = Get-Acl -LiteralPath $aclRoot
        $badAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule((New-Object System.Security.Principal.SecurityIdentifier("S-1-1-0")), [System.Security.AccessControl.FileSystemRights]::FullControl, "ContainerInherit, ObjectInherit", "None", "Allow")))
        Set-Acl -LiteralPath $aclRoot -AclObject $badAcl
        $preCheck = Test-GymInstallRootAcl -InstallRoot $aclRoot
        $applied = Set-GymInstallRootAcl -InstallRoot $aclRoot
        Assert-Check "ACL de InstallRoot detecta Everyone, endurece y verifica (staging solo SYSTEM/Admins)" ((-not $preCheck.Compliant) -and $applied.Compliant) "elementos=$($applied.ItemsChecked)"
    } finally {
        Remove-Item -LiteralPath $unitDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    # Guardrail instancia compartida MSSQLLocalDB (Item 10)
    $rGuard = Invoke-ChildScript -ScriptPath $selfScript -Arguments @("-SqlServerInstance", "(localdb)\MSSQLLocalDB")
    Assert-Check "Guardrail test-paquete.ps1 rechaza (localdb)\MSSQLLocalDB inmediatamente" (($rGuard.ExitCode -eq 1) -and ($rGuard.Output -match 'MSSQLLocalDB')) "código $($rGuard.ExitCode)"

    # =================================================================
    Write-Section "Sección 2: Paquete versionado (Build-Package.ps1)"
    # =================================================================
    $workRoot = Join-Path $env:TEMP ("GymPkgEnsayo_" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
    New-Item -ItemType Directory -Path $workRoot -Force | Out-Null
    $zipV1 = $null
    if (-not [string]::IsNullOrWhiteSpace($PackagePath)) {
        $zipV1 = (Resolve-Path -LiteralPath $PackagePath).Path
        Write-Host "  Usando paquete existente: $zipV1"
    } elseif (Test-Path -LiteralPath (Join-Path $BinDirectory "Sistema_Gimnasio.exe")) {
        $r = Invoke-ChildScript -ScriptPath $buildScript -Arguments @("-RepoRoot", $RepoRoot, "-BinDirectory", $BinDirectory, "-OutputDirectory", (Join-Path $workRoot "artefactos"))
        Assert-Check "Build-Package.ps1 termina con código 0" ($r.ExitCode -eq 0)
        if ($r.ExitCode -ne 0) { Show-ChildOutput $r "Build-Package.ps1" }
        $zipV1 = @(Get-ChildItem -LiteralPath (Join-Path $workRoot "artefactos") -Filter "*.zip" -File) | Select-Object -First 1 -ExpandProperty FullName
    }

    if (-not $zipV1) {
        if ($RequireSql) {
            Assert-Check "Paquete disponible para el ensayo" $false "No se indicó -PackagePath y no existe $BinDirectory\Sistema_Gimnasio.exe (compile Release primero)."
        } else {
            $script:skipped.Add("Secciones 2 y 3: sin paquete ni build Release (use -PackagePath o compile Release).")
            Write-Host "[SKIP] Secciones 2 y 3 omitidas: no hay paquete ni build Release." -ForegroundColor DarkYellow
        }
    } else {
        $zipName = [System.IO.Path]::GetFileName($zipV1)
        Assert-Check "Nombre versionado del paquete" ($zipName -match '^SistemaGimnasio-\d+(\.\d+){1,3}[0-9A-Za-z.\-]*-[0-9a-f]{7}-(AnyCPU|AnyCPU-32BitPreferred|x86|x64)\.zip$') $zipName
        $shaFile = "$zipV1.sha256"
        $shaOk = (Test-Path -LiteralPath $shaFile) -and ((Get-Content -LiteralPath $shaFile -Raw).Split(' ')[0].Trim() -eq (Get-GymFileSha256 -Path $zipV1))
        Assert-Check "Hash SHA-256 publicado junto al paquete" $shaOk

        $extractV1 = Expand-GymPackage -PackagePath $zipV1 -StagingRoot (Join-Path $workRoot "extraido")
        $manifestV1 = Read-GymManifest -PackageRoot $extractV1
        $integrity = Test-GymPackageIntegrity -PackageRoot $extractV1 -Manifest $manifestV1
        Assert-Check "Manifiesto: SHA-256 y tamaño de cada archivo coinciden (-Force)" ($integrity.Count -eq 0) ("$(@($manifestV1.archivos).Count) archivos; " + ($integrity -join "; "))
        Assert-Check "Manifiesto: versión y commit" (([string]$manifestV1.version -match '^\d+(\.\d+){1,3}[0-9A-Za-z.\-]*\+[0-9a-f]{7}$') -and ([string]$manifestV1.commit -match '^[0-9a-f]{7,40}$')) "version=$($manifestV1.version) origen=$($manifestV1.origenVersion)"
        $archMain = [string]$manifestV1.arquitectura.ensambladoPrincipal
        $archActual = Get-GymPeArchitecture -Path (Join-Path $extractV1 "app\Sistema_Gimnasio.exe")
        Assert-Check "Manifiesto: arquitectura coincide con la cabecera PE del ejecutable" (($archMain -eq $archActual) -and ($archMain -match '^(AnyCPU|AnyCPU-32BitPreferred|x86|x64)$')) "$archMain"
        Assert-Check "Manifiesto: dependencias (.NET 4.8, SQL Server, NuGet, runtime del fabricante)" (
            ([string]$manifestV1.dependencias.netFramework -match '4\.8') -and ([string]$manifestV1.dependencias.sqlServer -match 'SQL Server') -and
            (@($manifestV1.dependencias.paquetesNuGet).Count -ge 1) -and ([string]$manifestV1.dependencias.runtimeFabricante -match 'DigitalPersona')
        ) "$(@($manifestV1.dependencias.paquetesNuGet).Count) paquetes NuGet"
        $vendorInApp = @(Get-GymVendorSdkFileNames | Where-Object { Test-Path -LiteralPath (Join-Path $extractV1 "app\$_") })
        $required = @($manifestV1.sdkFabricante.archivosRequeridos)
        Assert-Check "SDK del fabricante excluido del paquete y registrado en el manifiesto" (
            ($vendorInApp.Count -eq 0) -and ($manifestV1.sdkFabricante.incluido -eq $false) -and ($required.Count -eq 4) -and
            (@($required | Where-Object { $_.sha256 -match '^[0-9a-f]{64}$' -and $_.versionEnsamblado }).Count -eq 4)
        ) (($required | ForEach-Object { "$($_.nombre) $($_.versionEnsamblado)" }) -join ", ")
        $libsMatch = $true
        foreach ($rq in $required) {
            $lib = Join-Path $RepoRoot ("libs\" + $rq.nombre)
            if (-not (Test-Path -LiteralPath $lib) -or (Get-GymFileSha256 -Path $lib) -ne $rq.sha256) { $libsMatch = $false }
        }
        Assert-Check "SHA-256 del SDK requerido coincide con libs/ usado al compilar" $libsMatch
        Assert-Check "Paquete incluye LEEME del SDK, plantillas, docs y scripts de instalación" (
            (Test-Path -LiteralPath (Join-Path $extractV1 "vendor-sdk\LEEME.txt")) -and
            (@(Get-ChildItem -LiteralPath (Join-Path $extractV1 "config") -Filter "*.psd1").Count -ge 3) -and
            (Test-Path -LiteralPath (Join-Path $extractV1 "docs\DEPLOYMENT.md")) -and (Test-Path -LiteralPath (Join-Path $extractV1 "docs\TROUBLESHOOTING.md")) -and
            (Test-Path -LiteralPath (Join-Path $extractV1 "scripts\Install-Gym.ps1")) -and (Test-Path -LiteralPath (Join-Path $extractV1 "scripts\Backup-Database.ps1"))
        )
        $repoMigrations = @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot "database\migrations") -Filter "*.sql" | Sort-Object Name | ForEach-Object { $_.Name })
        Assert-Check "Paquete incluye esquema inicial y migraciones 001..004 en orden" (
            (Test-Path -LiteralPath (Join-Path $extractV1 "database\SistemaGimnasio.sql")) -and
            ($repoMigrations -contains "004_asistencia.sql") -and
            ((@($manifestV1.migraciones) -join ",") -eq ($repoMigrations -join ","))
        ) (@($manifestV1.migraciones) -join ", ")
        $forbidden = @(Get-ChildItem -LiteralPath $extractV1 -Recurse -File -Force | Where-Object { $_.Extension -in @(".pdb", ".bak", ".mdf", ".ldf", ".user") })
        Assert-Check "Paquete sin símbolos de depuración, respaldos ni bases" ($forbidden.Count -eq 0) (($forbidden | ForEach-Object { $_.Name }) -join ", ")
        $pkgCredCheck = Test-GymConfigHasCredentials -ConfigPath (Join-Path $extractV1 "app\Sistema_Gimnasio.exe.config")
        Assert-Check "Configuración empaquetada sin credenciales" (-not $pkgCredCheck.HasCredentials)

        # Item 7: Build-Package falla si .exe.config contiene Password/pwd
        $badBin = Join-Path $workRoot "bin-con-credenciales"
        Copy-Item -LiteralPath (Join-Path $extractV1 "app") -Destination $badBin -Recurse
        $badCfgPath = Join-Path $badBin "Sistema_Gimnasio.exe.config"
        Write-Utf8File $badCfgPath ("<?xml version=`"1.0`" encoding=`"utf-8`"?><configuration><connectionStrings><add name=`"GymDbConnection`" connectionString=`"Data Source=SRV;Initial Catalog=SistemaGimnasio;User ID=sa;" + "Pass" + "word=SecretoNoEmpaquetar`" providerName=`"System.Data.SqlClient`" /></connectionStrings></configuration>")
        $badOut = Join-Path $workRoot "artefactos-cred"
        $rBadBuild = Invoke-ChildScript $buildScript @("-RepoRoot", $RepoRoot, "-BinDirectory", $badBin, "-OutputDirectory", $badOut, "-Version", ([string]$manifestV1.versionBase), "-Commit", ([string]$manifestV1.commit))
        $badZips = @(Get-ChildItem -LiteralPath $badOut -Filter "*.zip" -ErrorAction SilentlyContinue)
        Assert-Check "Build-Package.ps1 falla cerrada si .exe.config contiene Password/User ID" (($rBadBuild.ExitCode -eq 1) -and ($badZips.Count -eq 0)) "código $($rBadBuild.ExitCode); zips=$($badZips.Count)"

        # Item 6 unit: Invoke-GymDiagnostics reporta ERROR si el SHA-256 del SDK no coincide
        $diagAppBadSdk = Join-Path $workRoot "diag-bad-sdk"
        Copy-Item -LiteralPath (Join-Path $extractV1 "app") -Destination $diagAppBadSdk -Recurse
        foreach ($n in (Get-GymVendorSdkFileNames)) { Copy-Item -LiteralPath (Join-Path $RepoRoot "libs\$n") -Destination $diagAppBadSdk }
        $tamperedSdkDll = Join-Path $diagAppBadSdk "DPUruNet.dll"
        $dllBytes = [System.IO.File]::ReadAllBytes($tamperedSdkDll)
        $dllBytes[$dllBytes.Length - 1] = ($dllBytes[$dllBytes.Length - 1] -bxor 0xFF)
        [System.IO.File]::WriteAllBytes($tamperedSdkDll, $dllBytes)
        $diagBadSdk = Invoke-GymDiagnostics -AppDirectory $diagAppBadSdk -Manifest $manifestV1 -SkipDatabase
        $sdkErrChecks = @($diagBadSdk.comprobaciones | Where-Object { $_.comprobacion -match 'SDK' -and $_.estado -eq 'ERROR' })
        Assert-Check "Diagnóstico marca ERROR (no AVISO) si el SHA-256 del SDK difiere del manifiesto" ($sdkErrChecks.Count -ge 1) (($sdkErrChecks | ForEach-Object { $_.detalle }) -join "; ")

        # =================================================================
        Write-Section "Sección 3: Ensayo aislado en instancia LocalDB efímera dedicada"
        # =================================================================
        $sqllocaldbExe = Find-SqlLocalDbExe
        $sqlcmdExe = Find-GymSqlcmd -SqlcmdPath $SqlcmdPath
        if (-not $sqllocaldbExe) {
            if ($RequireSql) { Assert-Check "SqlLocalDB.exe disponible para crear instancia efímera" $false "No se encontró SqlLocalDB.exe." }
            else {
                $script:skipped.Add("Sección 3: sin SqlLocalDB.exe.")
                Write-Host "[SKIP] Sección 3 omitida (sin SqlLocalDB.exe)." -ForegroundColor DarkYellow
            }
        } elseif (-not $sqlcmdExe) {
            Assert-Check "sqlcmd disponible para Install-Gym y Backup-Database" $false "No se encontró sqlcmd.exe."
        } else {
            Assert-Check "sqlcmd disponible para Install-Gym y Backup-Database" $true $sqlcmdExe
            $sfx = [Guid]::NewGuid().ToString("N").Substring(0, 8)
            $ephemeralName = if (-not [string]::IsNullOrWhiteSpace($SqlServerInstance)) {
                Assert-SafeEphemeralInstanceRequest -RequestedInstance $SqlServerInstance -SqlLocalDbExe $sqllocaldbExe
            } else {
                "GymPkgTest_$sfx"
            }
            $otherName = "GymPkgOther_$sfx"
            $existingInstances = Get-LocalDbInstances -SqlLocalDbExe $sqllocaldbExe
            Assert-Check "Instancia LocalDB efímera no existía previamente" (($existingInstances -notcontains $ephemeralName) -and ($existingInstances -notcontains $otherName)) "$ephemeralName / $otherName"

            & $sqllocaldbExe create $ephemeralName -s | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "No se pudo crear la instancia LocalDB efímera '$ephemeralName' (código $LASTEXITCODE)." }
            $createdLocalDbInstances.Add($ephemeralName)
            $testInstance = "(localdb)\$ephemeralName"

            & $sqllocaldbExe create $otherName -s | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "No se pudo crear la segunda instancia LocalDB efímera '$otherName' (código $LASTEXITCODE)." }
            $createdLocalDbInstances.Add($otherName)
            $otherInstance = "(localdb)\$otherName"

            Write-Host "  Instancia LocalDB efímera principal: $testInstance (secundaria: $otherInstance)" -ForegroundColor Cyan

            $dbName = Get-GymDatabaseName
            $preDbExists = [int](Invoke-SqlScalar $testInstance "master" "SELECT CASE WHEN DB_ID(N'$dbName') IS NULL THEN 0 ELSE 1 END;")
            Assert-Check "Instancia efímera arranca limpia (sin [$dbName] preexistente)" ($preDbExists -eq 0)

            $dbFilesMain = Join-Path $workRoot "dbfiles\principal"
            $dbFilesOther = Join-Path $workRoot "dbfiles\secundaria"
            New-Item -ItemType Directory -Path $dbFilesMain, $dbFilesOther -Force | Out-Null

            # ---------- 3a. Migraciones desde la base inicial ----------
            $histDb = "GymPkg_Historica_$sfx"
            $curDb = "GymPkg_Actual_$sfx"
            foreach ($db in @($histDb, $curDb)) {
                $mdf = Join-Path $dbFilesMain "$db.mdf"
                $ldf = Join-Path $dbFilesMain "${db}_log.ldf"
                Invoke-SqlNonQuery $testInstance "master" "CREATE DATABASE [$db] ON (NAME = N'$db', FILENAME = N'$mdf') LOG ON (NAME = N'${db}_log', FILENAME = N'$ldf');"
            }
            $sqlDir = Join-Path $workRoot "sql"
            New-Item -ItemType Directory -Path $sqlDir -Force | Out-Null
            $histScript = Join-Path $sqlDir "historica.sql"
            Write-Utf8File $histScript (Get-IsolatedSchemaScript (Get-Content -LiteralPath $fixture -Raw -Encoding UTF8) $histDb) $true
            $curScript = Join-Path $sqlDir "actual.sql"
            Write-Utf8File $curScript (Get-IsolatedSchemaScript (Get-Content -LiteralPath (Join-Path $RepoRoot "database\SistemaGimnasio.sql") -Raw -Encoding UTF8) $curDb) $true
            [void](Invoke-GymSqlcmd -SqlcmdExe $sqlcmdExe -ServerInstance $testInstance -Database $histDb -InputFile $histScript -Description "Base inicial histórica v1")
            [void](Invoke-GymSqlcmd -SqlcmdExe $sqlcmdExe -ServerInstance $testInstance -Database $curDb -InputFile $curScript -Description "database/SistemaGimnasio.sql")
            Assert-Check "Base inicial histórica v1 creada (sin objetos/columnas de 001..004)" (
                [int](Invoke-SqlScalar $testInstance $histDb "SELECT CASE WHEN COL_LENGTH(N'dbo.Membresias', N'activa') IS NULL AND OBJECT_ID(N'dbo.Operadores') IS NULL AND COL_LENGTH(N'dbo.Pagos', N'ReferenciaOperacion') IS NULL AND OBJECT_ID(N'dbo.Asistencias') IS NULL THEN 1 ELSE 0 END;") -eq 1
            )
            Invoke-SqlNonQuery $testInstance $histDb @"
INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES (N'Mensual Ensayo', 1, 350.00, N'Meses'), (N'Anual Ensayo', 12, 3200.00, N'Meses');
INSERT INTO dbo.Miembros (nombre, telefono, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia) VALUES (N'Socio Sintético', N'0000000000', N'Activo', '2026-01-01', '2026-01-01', '2026-02-01', 1);
INSERT INTO dbo.Pagos (IdMembresia, Fecha, Monto) VALUES (1, '2026-01-01', 350.00), (2, '2026-01-02', 3200.00);
INSERT INTO dbo.Visitas (nombre, fecha, precio) VALUES (N'Visita Sintética', '2026-01-03', 50.00);
"@
            $migrationFiles = @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot "database\migrations") -Filter "*.sql" | Sort-Object Name)
            $histFirst = $null; $curFirst = $null
            foreach ($pass in 1..2) {
                foreach ($db in @($histDb, $curDb)) {
                    $okAll = $true; $err = ""
                    foreach ($mf in $migrationFiles) {
                        try { [void](Invoke-GymSqlcmd -SqlcmdExe $sqlcmdExe -ServerInstance $testInstance -Database $db -InputFile $mf.FullName -Description $mf.Name) }
                        catch { $okAll = $false; $err = $_.Exception.Message; break }
                    }
                    $label = if ($db -eq $histDb) { "base inicial histórica v1" } else { "database/SistemaGimnasio.sql" }
                    $passLabel = if ($pass -eq 1) { "primera aplicación" } else { "re-ejecución idempotente" }
                    Assert-Check "Migraciones $(($migrationFiles | ForEach-Object { $_.Name.Substring(0,3) }) -join ',') sobre $label ($passLabel)" $okAll $err
                    $fp = Get-DbFingerprint $testInstance $db
                    if ($pass -eq 1) { if ($db -eq $histDb) { $histFirst = $fp } else { $curFirst = $fp } }
                    else {
                        $first = if ($db -eq $histDb) { $histFirst } else { $curFirst }
                        Assert-Check "Re-ejecución sin cambios de esquema ni datos ($label)" ($fp -eq $first) $(if ($fp -ne $first) { Compare-Lines ($first -split "`n") ($fp -split "`n") } else { "huella idéntica" })
                    }
                }
            }
            $histSchema = Get-SchemaLines $testInstance $histDb
            $curSchema = Get-SchemaLines $testInstance $curDb
            $schemaDiff = Compare-Lines $curSchema $histSchema
            Assert-Check "Convergencia: base inicial v1 + migraciones = SistemaGimnasio.sql + migraciones" ([string]::IsNullOrEmpty($schemaDiff)) $(if ($schemaDiff) { "Diferencias: $schemaDiff" } else { "$($curSchema.Count) elementos de esquema idénticos" })
            $dataKept = Get-SqlRows $testInstance $histDb "SELECT CAST((SELECT COUNT(*) FROM dbo.Membresias) AS VARCHAR(10)) + '|' + CAST((SELECT COUNT(*) FROM dbo.Miembros) AS VARCHAR(10)) + '|' + CAST((SELECT COUNT(*) FROM dbo.Pagos) AS VARCHAR(10)) + '|' + CAST((SELECT COUNT(*) FROM dbo.Visitas) AS VARCHAR(10)) + '|' + CAST((SELECT SUM(Monto) FROM dbo.Pagos) AS VARCHAR(20));"
            Assert-Check "Migraciones conservan los datos de la base inicial" ($dataKept[0] -eq "2|1|2|1|3550.00") "Membresias|Miembros|Pagos|Visitas|SumaPagos = $($dataKept[0])"

            # ---------- 3b. Instalación del paquete y guardrails ----------
            $installRoot = Join-Path $workRoot "instalacion"
            $backupDir = Join-Path $workRoot "respaldos" # Install-Gym lo crea con ACL restringida
            $sdkDir = Join-Path $workRoot "sdk-fabricante"
            New-Item -ItemType Directory -Path $installRoot, $sdkDir -Force | Out-Null
            # Pre-contaminar InstallRoot con Everyone:FullControl para comprobar que Install-Gym lo endurece (Item 8)
            $dirtyRootAcl = Get-Acl -LiteralPath $installRoot
            $dirtyRootAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule((New-Object System.Security.Principal.SecurityIdentifier("S-1-1-0")), [System.Security.AccessControl.FileSystemRights]::FullControl, "ContainerInherit, ObjectInherit", "None", "Allow")))
            Set-Acl -LiteralPath $installRoot -AclObject $dirtyRootAcl

            foreach ($n in (Get-GymVendorSdkFileNames)) { Copy-Item -LiteralPath (Join-Path $RepoRoot "libs\$n") -Destination $sdkDir }
            $appDir = Join-Path $installRoot "app"
            $stateFile = Join-Path $installRoot "estado\instalacion.json"
            $baseArgs = @("-InstallRoot", $installRoot, "-ServerInstance", $testInstance, "-SqlcmdPath", $sqlcmdExe)

            $runtimeLogin = "GymPkgRt_$sfx"
            $pwKey = "PASS" + "WORD"
            Invoke-SqlNonQuery $testInstance "master" ("CREATE LOGIN [$runtimeLogin] WITH $pwKey = N'Ens#" + [Guid]::NewGuid().ToString("N") + "', CHECK_POLICY = OFF;")

            # Item 5: ZIP sin .sha256 y con .sha256 alterado
            $zipNoShaDir = Join-Path $workRoot "zip-sin-sha"
            New-Item -ItemType Directory -Path $zipNoShaDir -Force | Out-Null
            $zipNoSha = Join-Path $zipNoShaDir $zipName
            Copy-Item -LiteralPath $zipV1 -Destination $zipNoSha
            $r = Invoke-ChildScript $installScript ($baseArgs + @("-PackagePath", $zipNoSha, "-BackupDirectory", $backupDir, "-VendorSdkPath", $sdkDir, "-InitializeDatabase"))
            Assert-Check "Falla cerrada: paquete .zip sin archivo .sha256 publicado" (($r.ExitCode -eq 1) -and ($r.Output -match '\.sha256') -and -not (Test-Path -LiteralPath $appDir)) "código $($r.ExitCode)"

            Write-Utf8File "$zipNoSha.sha256" ("0" * 64 + "  $zipName`n")
            $r = Invoke-ChildScript $installScript ($baseArgs + @("-PackagePath", $zipNoSha, "-BackupDirectory", $backupDir, "-VendorSdkPath", $sdkDir, "-InitializeDatabase"))
            Assert-Check "Falla cerrada: paquete .zip con .sha256 que no coincide" (($r.ExitCode -eq 1) -and ($r.Output -match 'SHA-256.*no coincide') -and -not (Test-Path -LiteralPath $appDir)) "código $($r.ExitCode)"

            # Item 5: Modo directorio con archivo oculto no declarado (-Force)
            $hiddenPkg = Join-Path $workRoot "paquete-oculto"
            Copy-Item -LiteralPath $extractV1 -Destination $hiddenPkg -Recurse
            $hiddenExtra = Join-Path $hiddenPkg "app\.inyectado.dll"
            Write-Utf8File $hiddenExtra "malicioso"
            [System.IO.File]::SetAttributes($hiddenExtra, [System.IO.FileAttributes]::Hidden)
            $r = Invoke-ChildScript $installScript ($baseArgs + @("-PackagePath", $hiddenPkg, "-BackupDirectory", $backupDir, "-VendorSdkPath", $sdkDir, "-InitializeDatabase"))
            Assert-Check "Falla cerrada: modo directorio rechaza archivo oculto no declarado (-Force)" (($r.ExitCode -eq 1) -and ($r.Output -match 'no declarado') -and -not (Test-Path -LiteralPath $appDir)) "código $($r.ExitCode)"

            # Item 6: SDK con SHA-256 alterado falla antes de crear/tocar la base
            $badSdkDir = Join-Path $workRoot "sdk-alterado"
            Copy-Item -LiteralPath $sdkDir -Destination $badSdkDir -Recurse
            $bDll = Join-Path $badSdkDir "DPUruNet.dll"
            $bBytes = [System.IO.File]::ReadAllBytes($bDll)
            $bBytes[$bBytes.Length - 1] = ($bBytes[$bBytes.Length - 1] -bxor 0x55)
            [System.IO.File]::WriteAllBytes($bDll, $bBytes)
            $r = Invoke-ChildScript $installScript ($baseArgs + @("-PackagePath", $zipV1, "-BackupDirectory", $backupDir, "-VendorSdkPath", $badSdkDir, "-InitializeDatabase"))
            $dbAfterBadSdk = [int](Invoke-SqlScalar $testInstance "master" "SELECT CASE WHEN DB_ID(N'$dbName') IS NULL THEN 0 ELSE 1 END;")
            Assert-Check "Falla cerrada: SDK con SHA-256 alterado falla ANTES de tocar SQL o activar app" (($r.ExitCode -eq 1) -and ($r.Output -match 'SHA-256.*DPUruNet') -and -not (Test-Path -LiteralPath $appDir) -and ($dbAfterBadSdk -eq 0)) "código $($r.ExitCode); db=$dbAfterBadSdk"

            # Item 9: Modo red rechaza BackupDirectory local (exige UNC)
            $r = Invoke-ChildScript $installScript @("-InstallRoot", $installRoot, "-ServerInstance", "SERVIDOR-REMOTO\SQLEXPRESS01", "-SqlcmdPath", $sqlcmdExe, "-PackagePath", $zipV1, "-BackupDirectory", "C:\RespaldosLocalesProhibidos", "-VendorSdkPath", $sdkDir)
            Assert-Check "Falla cerrada: modo red rechaza BackupDirectory local (exige ruta UNC)" (($r.ExitCode -eq 1) -and ($r.Output -match 'UNC') -and -not (Test-Path -LiteralPath $appDir)) "código $($r.ExitCode)"

            $r = Invoke-ChildScript $installScript ($baseArgs + @("-PackagePath", $zipV1, "-BackupDirectory", $backupDir, "-VendorSdkPath", $sdkDir))
            $dbExistsAfter = [int](Invoke-SqlScalar $testInstance "master" "SELECT CASE WHEN DB_ID(N'$dbName') IS NULL THEN 0 ELSE 1 END;")
            Assert-Check "Falla cerrada: base inexistente sin -InitializeDatabase" (($r.ExitCode -eq 1) -and -not (Test-Path -LiteralPath $appDir) -and ($dbExistsAfter -eq 0)) "código $($r.ExitCode)"

            $tampered = Join-Path $workRoot "paquete-alterado"
            Copy-Item -LiteralPath $extractV1 -Destination $tampered -Recurse
            Add-Content -LiteralPath (Join-Path $tampered "app\Sistema_Gimnasio.exe.config") -Value "<!-- alterado -->"
            $r = Invoke-ChildScript $installScript ($baseArgs + @("-PackagePath", $tampered, "-BackupDirectory", $backupDir, "-VendorSdkPath", $sdkDir, "-InitializeDatabase"))
            Assert-Check "Falla cerrada: paquete alterado (SHA-256)" (($r.ExitCode -eq 1) -and ($r.Output -match 'SHA-256 no coincide') -and -not (Test-Path -LiteralPath $appDir)) "código $($r.ExitCode)"

            $r = Invoke-ChildScript $installScript ($baseArgs + @("-PackagePath", $zipV1, "-BackupDirectory", $backupDir, "-InitializeDatabase"))
            Assert-Check "Falla cerrada: falta el SDK del fabricante sin -AllowMissingVendorSdk" (($r.ExitCode -eq 1) -and ($r.Output -match 'DPUruNet\.dll') -and -not (Test-Path -LiteralPath $appDir)) "código $($r.ExitCode)"

            # Instalación nueva v1 (con -DataDirectory propio del ensayo para no crear ni chocar con .mdf en %USERPROFILE%)
            $r = Invoke-ChildScript $installScript ($baseArgs + @("-PackagePath", $zipV1, "-BackupDirectory", $backupDir, "-VendorSdkPath", $sdkDir, "-InitializeDatabase", "-DataDirectory", $dbFilesMain, "-AppSqlUser", $runtimeLogin))
            Assert-Check "Instalación nueva del paquete v1 (código 0)" ($r.ExitCode -eq 0) "código $($r.ExitCode)"
            if ($r.ExitCode -ne 0) { Show-ChildOutput $r "Install-Gym (instalación)" }
            $mainPhysicalFiles = (Get-SqlRows $testInstance "master" "SELECT physical_name FROM sys.master_files WHERE database_id = DB_ID(N'$dbName');").ToArray()
            $allInIsolatedDir = ($mainPhysicalFiles.Count -ge 2) -and (@($mainPhysicalFiles | Where-Object {
                $leafFile = Split-Path -Leaf $_
                $parentLeaf = Split-Path -Leaf (Split-Path -Parent $_)
                ($parentLeaf -ine "principal") -or -not (Test-Path -LiteralPath (Join-Path $dbFilesMain $leafFile) -PathType Leaf)
            }).Count -eq 0)
            Assert-Check "Archivos físicos .mdf/.ldf de [$dbName] aislados en carpeta temporal del ensayo" $allInIsolatedDir ($mainPhysicalFiles -join "; ")

            # Item 8: verificar ACL restringida en InstallRoot tras instalación
            $rootAclRes = Test-GymInstallRootAcl -InstallRoot $installRoot
            Assert-Check "ACL restringida verificada en InstallRoot (Everyone eliminado; Users solo RX; staging solo SYSTEM/Admins)" $rootAclRes.Compliant ($rootAclRes.Violations -join "; ")

            $state = if (Test-Path -LiteralPath $stateFile) { Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json } else { $null }
            Assert-Check "Estado registra versión, commit y arquitectura instaladas" (
                ($null -ne $state) -and ([string]$state.actual.version -eq [string]$manifestV1.version) -and ([string]$state.actual.arquitectura -eq $archMain) -and ([string]$state.actual.commit -eq [string]$manifestV1.commit) -and ([bool]$state.actual.baseCreada)
            ) $(if ($state) { "$($state.actual.version) $($state.actual.arquitectura)" } else { "sin estado" })
            $sdkOk = $true
            foreach ($n in (Get-GymVendorSdkFileNames)) {
                $p = Join-Path $appDir $n
                if (-not (Test-Path -LiteralPath $p) -or (Get-GymFileSha256 -Path $p) -ne (Get-GymFileSha256 -Path (Join-Path $sdkDir $n))) { $sdkOk = $false }
            }
            Assert-Check "SDK del fabricante incorporado desde -VendorSdkPath" $sdkOk
            $conn = Get-GymConnectionStrings -ConfigPath (Join-Path $appDir "Sistema_Gimnasio.exe.config")
            $expectedConn = "Data Source=$testInstance;Initial Catalog=$dbName;Integrated Security=True"
            Assert-Check "Configuración GymDbConnection escrita para el entorno" ($conn.ContainsKey("GymDbConnection") -and $conn["GymDbConnection"].connectionString -eq $expectedConn) $(if ($conn.ContainsKey("GymDbConnection")) { $conn["GymDbConnection"].connectionString } else { "sin cadena" })
            $bioCfg = Join-Path $appDir "BiometricApp.exe.config"
            if (Test-Path -LiteralPath $bioCfg) {
                $bioConn = Get-GymConnectionStrings -ConfigPath $bioCfg
                Assert-Check "Paridad de configuración en BiometricApp.exe.config" ($bioConn["GymDbConnection"].connectionString -eq $expectedConn)
            }
            $records = @(Get-ChildItem -LiteralPath (Join-Path $installRoot "estado") -Filter "registro-puesto-*.json" -ErrorAction SilentlyContinue)
            $record = if ($records.Count -gt 0) { Get-Content -LiteralPath ($records | Sort-Object Name | Select-Object -Last 1).FullName -Raw -Encoding UTF8 | ConvertFrom-Json } else { $null }
            Assert-Check "Registro del puesto: versión, arquitectura, lector/driver y compatibilidad" (
                ($null -ne $record) -and ([string]$record.versionPaquete -eq [string]$manifestV1.version) -and ([string]$record.arquitecturaEnsamblado -eq $archMain) -and
                ($record.PSObject.Properties.Name -contains "lector") -and ($record.PSObject.Properties.Name -contains "compatibilidadLector") -and ([int]$record.bitsProcesoAplicacion -in @(32, 64)) -and ([int]$record.errores -eq 0)
            ) $(if ($record) { "errores=$($record.errores) avisos=$($record.avisos) bits=$($record.bitsProcesoAplicacion)" } else { "sin registro" })
            $dbChecks = [int](Invoke-SqlScalar $testInstance $dbName @"
SELECT CASE WHEN COL_LENGTH(N'dbo.Membresias', N'activa') IS NOT NULL AND OBJECT_ID(N'dbo.Operadores') IS NOT NULL AND COL_LENGTH(N'dbo.Pagos', N'ReferenciaOperacion') IS NOT NULL
 AND OBJECT_ID(N'dbo.Asistencias', N'U') IS NOT NULL AND OBJECT_ID(N'dbo.usp_Asistencia_RegistrarContingencia', N'P') IS NOT NULL AND OBJECT_ID(N'dbo.TR_Asistencias_ContingenciaSoloPorProcedimiento', N'TR') IS NOT NULL
 AND DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime') IS NOT NULL AND IS_ROLEMEMBER(N'rl_GymAppRuntime', N'$runtimeLogin') = 1
 AND ISNULL(IS_ROLEMEMBER(N'db_datawriter', N'$runtimeLogin'), 0) = 0 AND ISNULL(IS_ROLEMEMBER(N'db_owner', N'$runtimeLogin'), 0) = 0 THEN 1 ELSE 0 END;
"@)
            Assert-Check "Base creada, migrada (001..004) y con rl_GymAppRuntime para la cuenta de operación" ($dbChecks -eq 1) "Login $runtimeLogin solo en rl_GymAppRuntime"

            $r = Invoke-ChildScript $installScript ($baseArgs + @("-PackagePath", $zipV1, "-BackupDirectory", $backupDir))
            Assert-Check "Misma versión sin -Force: no hace cambios" (($r.ExitCode -eq 0) -and ($r.Output -match 'ya est. activa')) "código $($r.ExitCode)"

            # Item 8: BackupDirectory con ACL insegura (Everyone / herencia) falla cerrada vía Backup-Database.ps1 -AllowedAclPrincipals
            $insecureBackupDir = Join-Path $workRoot "respaldos-inseguros"
            New-Item -ItemType Directory -Path $insecureBackupDir -Force | Out-Null
            $insecAcl = Get-Acl -LiteralPath $insecureBackupDir
            $insecAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule((New-Object System.Security.Principal.SecurityIdentifier("S-1-1-0")), [System.Security.AccessControl.FileSystemRights]::FullControl, "ContainerInherit, ObjectInherit", "None", "Allow")))
            Set-Acl -LiteralPath $insecureBackupDir -AclObject $insecAcl
            $r = Invoke-ChildScript $installScript ($baseArgs + @("-PackagePath", $zipV1, "-BackupDirectory", $insecureBackupDir, "-Force"))
            Assert-Check "Falla cerrada: BackupDirectory con ACL insegura rechazada (-AllowedAclPrincipals)" (($r.ExitCode -eq 1) -and ($r.Output -match 'ERROR DE SEGURIDAD DE DESTINO')) "código $($r.ExitCode)"

            $r = Invoke-ChildScript $installScript ($baseArgs + @("-PackagePath", $zipV1, "-BackupDirectory", $backupDir, "-Force"))
            Assert-Check "Reinstalación sobre base existente: respaldo con ACL lista blanca y -SkipRetention" (($r.ExitCode -eq 0) -and ($r.Output -match 'BACKUP_VERIFIED=OK') -and ($r.Output -match 'ACL OK')) "código $($r.ExitCode)"
            if ($r.ExitCode -ne 0) { Show-ChildOutput $r "Install-Gym (reinstalación)" }

            # Item 9: verificación de archivo compartido por hash sobre el .bak real
            $reinstState = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $sharedOk = $true; $sharedErr = ""
            try {
                Confirm-GymSharedBackupDirectory -ServerInstance $testInstance -BackupDirectory $backupDir
                Confirm-GymSharedBackupFile -ServerInstance $testInstance -BackupFile ([string]$reinstState.respaldoPrevioMigracion.archivo)
            } catch { $sharedOk = $false; $sharedErr = $_.Exception.Message }
            Assert-Check "Validación de directorio y archivo compartido por hash (SQL y puesto ven el mismo .bak)" $sharedOk $sharedErr

            # Menor 1: Arranque de humo verificando ventana principal esperada (título y handle visible) y sin diálogo de error
            $exe = Join-Path $appDir "Sistema_Gimnasio.exe"
            $proc = $null
            try {
                $proc = Start-Process -FilePath $exe -WorkingDirectory $appDir -PassThru
                $expectedWindowFound = $false
                $errorDialogFound = $false
                $seenWindows = @()
                $deadline = (Get-Date).AddSeconds(20)
                while ((Get-Date) -lt $deadline) {
                    Start-Sleep -Milliseconds 500
                    $proc.Refresh()
                    if ($proc.HasExited) { break }
                    $wins = @([GymSmokeWindowProbe]::GetVisibleWindows($proc.Id))
                    if ($wins.Count -gt 0) {
                        $seenWindows = @($wins | ForEach-Object { "hwnd=$($_.Handle) class=$($_.ClassName) title='$($_.Title)'" })
                        foreach ($w in $wins) {
                            if ($w.Handle -ne 0 -and $w.Title -match 'Inicio de sesi.n.*Gimnasio Zona Fitness') {
                                $expectedWindowFound = $true
                            }
                            if ($w.ClassName -eq '#32770' -or $w.Title -match '(?i)\b(error|excepci[oó]n|crash|werfault)\b') {
                                $errorDialogFound = $true
                            }
                        }
                        if ($expectedWindowFound) {
                            Start-Sleep -Seconds 2
                            $proc.Refresh()
                            $winsAfter = @([GymSmokeWindowProbe]::GetVisibleWindows($proc.Id))
                            foreach ($w2 in $winsAfter) {
                                if ($w2.ClassName -eq '#32770' -or $w2.Title -match '(?i)\b(error|excepci[oó]n|crash|werfault)\b') { $errorDialogFound = $true }
                            }
                            break
                        }
                    }
                }
                $alive = (-not $proc.HasExited) -and $proc.Responding
                Assert-Check "Arranque de humo: proceso vivo, ventana esperada visible (título/handle) y sin diálogo de error" (
                    $alive -and $expectedWindowFound -and (-not $errorDialogFound)
                ) ("alive=$alive expectedWin=$expectedWindowFound errDlg=$errorDialogFound ventanas=[$($seenWindows -join '; ')]")
            } finally {
                if ($null -ne $proc -and -not $proc.HasExited) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue; Start-Sleep -Seconds 2 }
            }

            # ---------- 3c. Actualización simulada, config cifrada, alineación de instancia y compensación ----------
            Invoke-SqlNonQuery $testInstance $dbName "INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES (N'Plan Ensayo Reversion', 1, 100.00, N'Meses');"
            $custom = @{ GymDbConnection = @{ connectionString = "$expectedConn;Application Name=EnsayoGym"; providerName = "System.Data.SqlClient" } }
            foreach ($cfgName in @("Sistema_Gimnasio.exe.config", "BiometricApp.exe.config")) {
                $p = Join-Path $appDir $cfgName
                if (Test-Path -LiteralPath $p) {
                    Set-GymConnectionStrings -ConfigPath $p -ConnectionStrings $custom
                    Protect-TestConfigConnectionStrings -ConfigPath $p
                }
            }
            $encMainBefore = Get-GymConnectionStringsSection -ConfigPath (Join-Path $appDir "Sistema_Gimnasio.exe.config")
            $encBioBefore = if (Test-Path -LiteralPath $bioCfg) { Get-GymConnectionStringsSection -ConfigPath $bioCfg } else { $null }
            Assert-Check "Preparación: connectionStrings cifrada con DataProtectionConfigurationProvider" ($encMainBefore.IsEncrypted -and ($encMainBefore.RawOuterXml -match 'EncryptedData')) $encMainBefore.ProtectionProvider

            $appFingerprintV1 = Get-DirFingerprint $appDir
            $dbFingerprintV1 = Get-DbFingerprint $testInstance $dbName

            $bin2 = Join-Path $workRoot "bin-v2"
            Copy-Item -LiteralPath (Join-Path $extractV1 "app") -Destination $bin2 -Recurse
            foreach ($n in (Get-GymVendorSdkFileNames)) { Copy-Item -LiteralPath (Join-Path $sdkDir $n) -Destination $bin2 }
            Write-Utf8File (Join-Path $bin2 "ENSAYO_V2.txt") "Binario nuevo del ensayo de actualización"
            $mig2 = Join-Path $workRoot "migraciones-v2"
            Copy-Item -LiteralPath (Join-Path $RepoRoot "database\migrations") -Destination $mig2 -Recurse
            Write-Utf8File (Join-Path $mig2 "900_ensayo_actualizacion.sql") @"
SET NOCOUNT ON;
IF OBJECT_ID(N'dbo.EnsayoActualizacion') IS NULL
    CREATE TABLE dbo.EnsayoActualizacion (id INT IDENTITY(1,1) PRIMARY KEY, nota NVARCHAR(100) NOT NULL);
GO
IF COL_LENGTH(N'dbo.Membresias', N'notaEnsayo') IS NULL
    ALTER TABLE dbo.Membresias ADD notaEnsayo NVARCHAR(50) NULL;
GO
IF NOT EXISTS (SELECT 1 FROM dbo.EnsayoActualizacion)
BEGIN
    INSERT INTO dbo.EnsayoActualizacion (nota) VALUES (N'v2');
    UPDATE dbo.Membresias SET precio = precio + 1 WHERE nombre = N'Plan Ensayo Reversion';
END;
GO
"@ $true
            $v2Version = ([string]$manifestV1.versionBase) + "-ensayo2"
            $r = Invoke-ChildScript $buildScript @("-RepoRoot", $RepoRoot, "-BinDirectory", $bin2, "-MigrationsDirectory", $mig2, "-OutputDirectory", (Join-Path $workRoot "artefactos-v2"), "-Version", $v2Version, "-Commit", [string]$manifestV1.commit)
            $zipV2 = @(Get-ChildItem -LiteralPath (Join-Path $workRoot "artefactos-v2") -Filter "*.zip" -File -ErrorAction SilentlyContinue) | Select-Object -First 1 -ExpandProperty FullName
            Assert-Check "Paquete v2 de ensayo generado (binario y migración nuevos)" (($r.ExitCode -eq 0) -and $zipV2) $(if ($zipV2) { [System.IO.Path]::GetFileName($zipV2) } else { "sin paquete" })
            if ($r.ExitCode -ne 0) { Show-ChildOutput $r "Build-Package.ps1 v2" }

            # Item 4: Crear una base SistemaGimnasio distinta en la segunda instancia LocalDB efímera (en su propia carpeta de archivos)
            $otherMdf = Join-Path $dbFilesOther "$dbName.mdf"
            $otherLdf = Join-Path $dbFilesOther "${dbName}_log.ldf"
            Invoke-SqlNonQuery $otherInstance "master" "CREATE DATABASE [$dbName] ON (NAME = N'$dbName', FILENAME = N'$otherMdf') LOG ON (NAME = N'${dbName}_log', FILENAME = N'$otherLdf');"
            $savedMainCfgText = Get-Content -LiteralPath (Join-Path $appDir "Sistema_Gimnasio.exe.config") -Raw -Encoding UTF8
            $savedBioCfgText = if (Test-Path -LiteralPath $bioCfg) { Get-Content -LiteralPath $bioCfg -Raw -Encoding UTF8 } else { "" }
            try {
                # Desalineación de base (Initial Catalog=master)
                Set-GymConnectionStringsSection -ConfigPath (Join-Path $appDir "Sistema_Gimnasio.exe.config") -SectionInfo ([PSCustomObject]@{ IsEncrypted = $false; ConnectionStrings = @{ GymDbConnection = @{ connectionString = "Data Source=$testInstance;Initial Catalog=master;Integrated Security=True"; providerName = "System.Data.SqlClient" } } })
                $rMisDb = Invoke-ChildScript $installScript ($baseArgs + @("-PackagePath", $zipV2, "-BackupDirectory", $backupDir))
                Assert-Check "Falla cerrada: actualización rechaza GymDbConnection apuntando a otra base" (($rMisDb.ExitCode -eq 1) -and ($rMisDb.Output -match 'distinta de') -and ((Get-DbFingerprint $testInstance $dbName) -eq $dbFingerprintV1)) "código $($rMisDb.ExitCode)"

                # Desalineación de instancia (apunta a $otherInstance)
                Set-GymConnectionStringsSection -ConfigPath (Join-Path $appDir "Sistema_Gimnasio.exe.config") -SectionInfo ([PSCustomObject]@{ IsEncrypted = $false; ConnectionStrings = @{ GymDbConnection = @{ connectionString = "Data Source=$otherInstance;Initial Catalog=$dbName;Integrated Security=True"; providerName = "System.Data.SqlClient" } } })
                $rMisInst = Invoke-ChildScript $installScript ($baseArgs + @("-PackagePath", $zipV2, "-BackupDirectory", $backupDir))
                Assert-Check "Falla cerrada: actualización rechaza GymDbConnection apuntando a otra instancia SQL" (($rMisInst.ExitCode -eq 1) -and ($rMisInst.Output -match 'instancia') -and ((Get-DbFingerprint $testInstance $dbName) -eq $dbFingerprintV1)) "código $($rMisInst.ExitCode)"
            } finally {
                Write-Utf8File (Join-Path $appDir "Sistema_Gimnasio.exe.config") $savedMainCfgText $false
                if ($savedBioCfgText) { Write-Utf8File $bioCfg $savedBioCfgText $false }
            }

            # Item 1 (actualización): inyectar fallo al renombrar app mediante archivo bloqueado -> compensación completa
            $lockHandle = $null
            try {
                $lockHandle = [System.IO.File]::Open((Join-Path $appDir "Sistema_Gimnasio.exe"), [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
                $rLockUpd = Invoke-ChildScript $installScript ($baseArgs + @("-PackagePath", $zipV2, "-BackupDirectory", $backupDir))
            } finally {
                if ($null -ne $lockHandle) { $lockHandle.Dispose() }
            }
            $stateAfterLockUpd = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $dbAfterLockUpd = Get-DbFingerprint $testInstance $dbName
            $appAfterLockUpd = Get-DirFingerprint $appDir
            Assert-Check "Compensación en actualización: fallo al renombrar (archivo bloqueado) restaura base y mantiene app v1 coherente" (
                ($rLockUpd.ExitCode -eq 1) -and ($rLockUpd.Output -match 'Activaci.n fallida.*compensad') -and
                ($dbAfterLockUpd -eq $dbFingerprintV1) -and ($appAfterLockUpd -eq $appFingerprintV1) -and
                ([string]$stateAfterLockUpd.actual.version -eq [string]$manifestV1.version) -and
                ($null -eq $stateAfterLockUpd.operacionEnCurso) -and -not (Test-Path -LiteralPath (Join-Path $installRoot "app.nueva"))
            ) "código $($rLockUpd.ExitCode); version=$($stateAfterLockUpd.actual.version)"
            if ($rLockUpd.ExitCode -ne 1 -or $dbAfterLockUpd -ne $dbFingerprintV1) { Show-ChildOutput $rLockUpd "Install-Gym (bloqueo actualización)" }

            # Actualización v1 -> v2 exitosa (conservando connectionStrings cifrada!)
            $r = Invoke-ChildScript $installScript ($baseArgs + @("-PackagePath", $zipV2, "-BackupDirectory", $backupDir))
            Assert-Check "Actualización v1 -> v2 (código 0)" ($r.ExitCode -eq 0) "código $($r.ExitCode)"
            if ($r.ExitCode -ne 0) { Show-ChildOutput $r "Install-Gym (actualización)" }
            $state = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $v2Full = "$v2Version+" + ([string]$manifestV1.commit).Substring(0, 7)
            Assert-Check "Estado tras actualizar: activa v2, previa v1 conservada, operacionEnCurso limpia" (
                ([string]$state.actual.version -eq $v2Full) -and ([string]$state.anterior.version -eq [string]$manifestV1.version) -and
                (Test-Path -LiteralPath (Join-Path $installRoot "app.anterior\Sistema_Gimnasio.exe")) -and ($null -eq $state.operacionEnCurso)
            ) "actual=$($state.actual.version) anterior=$($state.anterior.version)"
            $prevFp = Get-DirFingerprint (Join-Path $installRoot "app.anterior")
            Assert-Check "Versión previa conservada intacta en app.anterior" ($prevFp -eq $appFingerprintV1) $(if ($prevFp -ne $appFingerprintV1) { Compare-Lines ($appFingerprintV1 -split "`n") ($prevFp -split "`n") } else { "huella idéntica a la v1" })
            Assert-Check "Binarios nuevos activos y SDK del fabricante reutilizado" ((Test-Path -LiteralPath (Join-Path $appDir "ENSAYO_V2.txt")) -and (Test-Path -LiteralPath (Join-Path $appDir "DPUruNet.dll")))

            # Item 7: verificar que connectionStrings cifrada se conservó verbatim tras actualizar
            $encMainV2 = Get-GymConnectionStringsSection -ConfigPath (Join-Path $appDir "Sistema_Gimnasio.exe.config")
            $effMainV2 = Get-GymEffectiveConnectionString -ConfigPath (Join-Path $appDir "Sistema_Gimnasio.exe.config")
            Assert-Check "Actualización conserva connectionStrings cifrada tal cual (nunca la reemplaza por integrada)" (
                $encMainV2.IsEncrypted -and ($encMainV2.RawOuterXml -eq $encMainBefore.RawOuterXml) -and
                $effMainV2.DecryptionSucceeded -and ($effMainV2.ConnectionString -match 'Application Name=EnsayoGym')
            ) "Proveedor=$($encMainV2.ProtectionProvider)"
            if ($null -ne $encBioBefore) {
                $encBioV2 = Get-GymConnectionStringsSection -ConfigPath $bioCfg
                Assert-Check "Actualización conserva connectionStrings cifrada en BiometricApp.exe.config" ($encBioV2.IsEncrypted -and ($encBioV2.RawOuterXml -eq $encBioBefore.RawOuterXml))
            }

            # Item 4: verificar identidad RESTORE HEADERONLY registrada en respaldoPrevioMigracion
            $backupRec = $state.respaldoPrevioMigracion
            $liveInfoV2 = Get-GymSqlInstanceInfo -ServerInstance $testInstance -Database $dbName
            $bakHeaderV2 = Get-GymBackupHeader -ServerInstance $testInstance -BackupFile ([string]$backupRec.archivo)
            Assert-Check "Respaldo previo registra instancia (@@SERVERNAME), base e identidad RESTORE HEADERONLY (BindingID/FamilyGUID)" (
                ($null -ne $backupRec) -and ([string]$backupRec.paraVersion -eq $v2Full) -and
                (Test-Path -LiteralPath ([string]$backupRec.archivo)) -and ((Get-GymFileSha256 -Path ([string]$backupRec.archivo)) -eq [string]$backupRec.sha256) -and
                ([string]$backupRec.serverName -eq $liveInfoV2.ServerName) -and ([string]$backupRec.databaseName -eq $dbName) -and
                ([string]$backupRec.familyGuid -eq $bakHeaderV2.FamilyGUID) -and ([string]$backupRec.bindingId -eq $bakHeaderV2.BindingID) -and
                (-not [string]::IsNullOrWhiteSpace([string]$backupRec.familyGuid))
            ) "server=$($backupRec.serverName) family=$($backupRec.familyGuid)"

            $v2Db = [int](Invoke-SqlScalar $testInstance $dbName "SELECT CASE WHEN OBJECT_ID(N'dbo.EnsayoActualizacion') IS NOT NULL AND COL_LENGTH(N'dbo.Membresias', N'notaEnsayo') IS NOT NULL AND (SELECT precio FROM dbo.Membresias WHERE nombre = N'Plan Ensayo Reversion') = 101.00 THEN 1 ELSE 0 END;")
            Assert-Check "Migración de la v2 aplicada (esquema y datos cambiados)" ($v2Db -eq 1)

            # ---------- 3d. Actualización fallida: restauración automática ----------
            $appFingerprintV2 = Get-DirFingerprint $appDir
            $dbFingerprintV2 = Get-DbFingerprint $testInstance $dbName
            $mig3 = Join-Path $workRoot "migraciones-v3"
            Copy-Item -LiteralPath $mig2 -Destination $mig3 -Recurse
            Write-Utf8File (Join-Path $mig3 "901_ensayo_falla.sql") @"
SET NOCOUNT ON;
CREATE TABLE dbo.EnsayoFallaParcial (id INT NOT NULL);
GO
RAISERROR(N'Falla simulada de migración (ensayo de restauración automática).', 16, 1);
GO
"@ $true
            $bin3 = Join-Path $workRoot "bin-v3"
            Copy-Item -LiteralPath $bin2 -Destination $bin3 -Recurse
            Write-Utf8File (Join-Path $bin3 "ENSAYO_V3.txt") "v3"
            $r = Invoke-ChildScript $buildScript @("-RepoRoot", $RepoRoot, "-BinDirectory", $bin3, "-MigrationsDirectory", $mig3, "-OutputDirectory", (Join-Path $workRoot "artefactos-v3"), "-Version", (([string]$manifestV1.versionBase) + "-ensayo3"), "-Commit", [string]$manifestV1.commit)
            $zipV3 = @(Get-ChildItem -LiteralPath (Join-Path $workRoot "artefactos-v3") -Filter "*.zip" -File -ErrorAction SilentlyContinue) | Select-Object -First 1 -ExpandProperty FullName
            Assert-Check "Paquete v3 de ensayo generado (migración que falla)" (($r.ExitCode -eq 0) -and $zipV3) $(if ($zipV3) { [System.IO.Path]::GetFileName($zipV3) } else { "sin paquete" })
            $r = Invoke-ChildScript $installScript ($baseArgs + @("-PackagePath", $zipV3, "-BackupDirectory", $backupDir))
            $state = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $dbAfterFail = Get-DbFingerprint $testInstance $dbName
            Assert-Check "Actualización con migración fallida termina con error" (($r.ExitCode -eq 1) -and ($r.Output -match 'Migraci.n fallida')) "código $($r.ExitCode)"
            Assert-Check "Tras la falla: sin restos de la migración fallida" ([int](Invoke-SqlScalar $testInstance $dbName "SELECT CASE WHEN OBJECT_ID(N'dbo.EnsayoFallaParcial') IS NULL AND OBJECT_ID(N'dbo.EnsayoActualizacion') IS NOT NULL THEN 1 ELSE 0 END;") -eq 1)
            Assert-Check "Tras la falla: base restaurada al estado previo" ($dbAfterFail -eq $dbFingerprintV2) $(if ($dbAfterFail -ne $dbFingerprintV2) { Compare-Lines ($dbFingerprintV2 -split "`n") ($dbAfterFail -split "`n") } else { "huella idéntica a la v2" })
            $appAfterFail = Get-DirFingerprint $appDir
            Assert-Check "Tras la falla: aplicación activa y respaldo de reversión intactos" (
                ($appAfterFail -eq $appFingerprintV2) -and ([string]$state.actual.version -eq $v2Full) -and ([string]$state.respaldoPrevioMigracion.paraVersion -eq $v2Full) -and -not (Test-Path -LiteralPath (Join-Path $installRoot "app.nueva")) -and ($null -eq $state.operacionEnCurso)
            )

            # ---------- 3e. Guardrails de -Rollback, compensación en reversión y recuperación de interrupción ----------
            $savedStateRaw = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8

            # Item 3: -Rollback sin registro de respaldo falla cerrada sin tocar app ni base
            $stateNoBak = $savedStateRaw | ConvertFrom-Json
            $stateNoBak.respaldoPrevioMigracion = $null
            Write-Utf8File $stateFile ($stateNoBak | ConvertTo-Json -Depth 14) $false
            $rRbNoBak = Invoke-ChildScript $installScript ($baseArgs + @("-Rollback", "-BackupDirectory", $backupDir))
            Assert-Check "Falla cerrada: -Rollback sin respaldoPrevioMigracion no rota solo la app" (
                ($rRbNoBak.ExitCode -eq 1) -and ((Get-DirFingerprint $appDir) -eq $appFingerprintV2) -and ((Get-DbFingerprint $testInstance $dbName) -eq $dbFingerprintV2)
            ) "código $($rRbNoBak.ExitCode)"

            # Item 3: -Rollback con registro de otra versión falla cerrada
            $stateWrongVer = $savedStateRaw | ConvertFrom-Json
            $stateWrongVer.respaldoPrevioMigracion.paraVersion = "9.9.9.9+0000000"
            Write-Utf8File $stateFile ($stateWrongVer | ConvertTo-Json -Depth 14) $false
            $rRbWrongVer = Invoke-ChildScript $installScript ($baseArgs + @("-Rollback", "-BackupDirectory", $backupDir))
            Assert-Check "Falla cerrada: -Rollback con respaldo de otra versión falla sin cambios" (
                ($rRbWrongVer.ExitCode -eq 1) -and ((Get-DirFingerprint $appDir) -eq $appFingerprintV2) -and ((Get-DbFingerprint $testInstance $dbName) -eq $dbFingerprintV2)
            ) "código $($rRbWrongVer.ExitCode)"

            # Item 3: -Rollback con .bak requerido alterado falla ANTES de tomar respaldo de seguridad
            $tamperedBak = Join-Path $backupDir "SistemaGimnasio_Full_tampered.bak"
            Copy-Item -LiteralPath ([string]$backupRec.archivo) -Destination $tamperedBak
            $tb = [System.IO.File]::ReadAllBytes($tamperedBak)
            $tb[0] = ($tb[0] -bxor 0xFF)
            [System.IO.File]::WriteAllBytes($tamperedBak, $tb)
            $stateTamperedBak = $savedStateRaw | ConvertFrom-Json
            $stateTamperedBak.respaldoPrevioMigracion.archivo = $tamperedBak
            Write-Utf8File $stateFile ($stateTamperedBak | ConvertTo-Json -Depth 14) $false
            $bakCountBefore = @(Get-ChildItem -LiteralPath $backupDir -Filter "*.bak" -File).Count
            $rRbBadHash = Invoke-ChildScript $installScript ($baseArgs + @("-Rollback", "-BackupDirectory", $backupDir))
            $bakCountAfter = @(Get-ChildItem -LiteralPath $backupDir -Filter "*.bak" -File).Count
            Remove-Item -LiteralPath $tamperedBak -Force -ErrorAction SilentlyContinue
            Assert-Check "Falla cerrada: -Rollback con .bak alterado falla ANTES de tomar respaldo de seguridad" (
                ($rRbBadHash.ExitCode -eq 1) -and ($rRbBadHash.Output -match 'SHA-256.*no coincide') -and ($bakCountAfter -eq $bakCountBefore)
            ) "código $($rRbBadHash.ExitCode); baks antes=$bakCountBefore después=$bakCountAfter"

            # Restaurar instalacion.json válido
            Write-Utf8File $stateFile $savedStateRaw $false

            # Item 4: -Rollback contra otra instancia SQL (o base con otro FamilyGUID) rechaza restaurar
            $otherDbFpBefore = Get-DbFingerprint $otherInstance $dbName
            $rRbOtherInst = Invoke-ChildScript $installScript @("-InstallRoot", $installRoot, "-ServerInstance", $otherInstance, "-SqlcmdPath", $sqlcmdExe, "-Rollback", "-BackupDirectory", $backupDir)
            Assert-Check "Falla cerrada: -Rollback rechaza restaurar respaldo en otra instancia SQL" (
                ($rRbOtherInst.ExitCode -eq 1) -and ($rRbOtherInst.Output -match 'instancia destino.*no coincide|rechazada') -and
                ((Get-DbFingerprint $otherInstance $dbName) -eq $otherDbFpBefore) -and ((Get-DirFingerprint $appDir) -eq $appFingerprintV2)
            ) "código $($rRbOtherInst.ExitCode)"

            # Item 1 (reversión): inyectar fallo al renombrar app mediante archivo bloqueado -> compensación restaura v2
            $lockHandleRb = $null
            try {
                $lockHandleRb = [System.IO.File]::Open((Join-Path $appDir "ENSAYO_V2.txt"), [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
                $rLockRb = Invoke-ChildScript $installScript ($baseArgs + @("-Rollback", "-BackupDirectory", $backupDir))
            } finally {
                if ($null -ne $lockHandleRb) { $lockHandleRb.Dispose() }
            }
            $stateAfterLockRb = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $dbAfterLockRb = Get-DbFingerprint $testInstance $dbName
            $appAfterLockRb = Get-DirFingerprint $appDir
            Assert-Check "Compensación en -Rollback: fallo al renombrar (archivo bloqueado) compensa base y mantiene v2 coherente" (
                ($rLockRb.ExitCode -eq 1) -and ($rLockRb.Output -match 'Reversi.n fallida al activar.*compens') -and
                ($dbAfterLockRb -eq $dbFingerprintV2) -and ($appAfterLockRb -eq $appFingerprintV2) -and
                ([string]$stateAfterLockRb.actual.version -eq $v2Full) -and ([string]$stateAfterLockRb.anterior.version -eq [string]$manifestV1.version) -and
                ($null -ne $stateAfterLockRb.ultimoRespaldoSeguridadReversion) -and ($null -eq $stateAfterLockRb.operacionEnCurso)
            ) "código $($rLockRb.ExitCode); version=$($stateAfterLockRb.actual.version)"
            if ($rLockRb.ExitCode -ne 1 -or $dbAfterLockRb -ne $dbFingerprintV2) { Show-ChildOutput $rLockRb "Install-Gym (bloqueo reversión)" }

            # Item 2: Recuperación ante restauración interrumpida (SINGLE_USER y RESTORING)
            $safetyForRecovery = $stateAfterLockRb.ultimoRespaldoSeguridadReversion
            # Caso 2A: DB quedó en SINGLE_USER con mutación sucia + operacionEnCurso persistida
            Invoke-SqlNonQuery $testInstance $dbName "UPDATE dbo.Membresias SET precio = 999.00 WHERE nombre = N'Plan Ensayo Reversion';"
            Invoke-SqlNonQuery $testInstance "master" "ALTER DATABASE [$dbName] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;"
            $stPending1 = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $opSim1 = [ordered]@{}
            $opSim1["tipo"] = "reversion"
            $opSim1["fase"] = "restaurando_base"
            $opSim1["iniciadaUtc"] = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
            $opSim1["desdeVersion"] = $v2Full
            $opSim1["haciaVersion"] = [string]$manifestV1.version
            $opSim1["servidorSql"] = $testInstance
            $opSim1["serverName"] = [string]$safetyForRecovery.serverName
            $opSim1["databaseName"] = $dbName
            $opSim1["respaldoRecuperacion"] = $safetyForRecovery
            $stPending1 | Add-Member -MemberType NoteProperty -Name "operacionEnCurso" -Value $opSim1 -Force
            Write-Utf8File $stateFile ($stPending1 | ConvertTo-Json -Depth 14) $false

            $rDiagPending = Invoke-ChildScript $installScript @("-InstallRoot", $installRoot, "-DiagnoseOnly")
            Assert-Check "Diagnóstico detecta operación interrumpida pendiente (código 2)" (($rDiagPending.ExitCode -eq 2) -and ($rDiagPending.Output -match 'Operaci.n pendiente de recuperaci.n')) "código $($rDiagPending.ExitCode)"

            $rRec1 = Invoke-ChildScript $installScript ($baseArgs + @("-RecoverOnly"))
            $infoAfterRec1 = Get-GymSqlInstanceInfo -ServerInstance $testInstance -Database $dbName
            $stateAfterRec1 = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $dbAfterRec1 = Get-DbFingerprint $testInstance $dbName
            Assert-Check "Recuperación (-RecoverOnly) tras corte en SINGLE_USER: re-restaura respaldo, vuelve a MULTI_USER y limpia estado" (
                ($rRec1.ExitCode -eq 0) -and ($infoAfterRec1.DatabaseStatus -eq "ONLINE") -and ($infoAfterRec1.UserAccess -eq "MULTI_USER") -and
                ($dbAfterRec1 -eq $dbFingerprintV2) -and ($null -eq $stateAfterRec1.operacionEnCurso)
            ) "código=$($rRec1.ExitCode) status=$($infoAfterRec1.DatabaseStatus) access=$($infoAfterRec1.UserAccess)"
            if ($rRec1.ExitCode -ne 0) { Show-ChildOutput $rRec1 "Install-Gym (-RecoverOnly SINGLE_USER)" }

            # Caso 2B: DB quedó en RESTORING (interrupción en medio de RESTORE) + operacionEnCurso persistida
            $escapedSafetyBak = ([string]$safetyForRecovery.archivo).Replace("'", "''")
            Invoke-SqlNonQuery $testInstance "master" "ALTER DATABASE [$dbName] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; RESTORE DATABASE [$dbName] FROM DISK = N'$escapedSafetyBak' WITH REPLACE, NORECOVERY;"
            $infoDuringRestoring = Get-GymSqlInstanceInfo -ServerInstance $testInstance -Database $dbName
            Assert-Check "Simulación de corte en medio de RESTORE deja la base en estado RESTORING" ($infoDuringRestoring.DatabaseStatus -eq "RESTORING") "status=$($infoDuringRestoring.DatabaseStatus)"
            $stPending2 = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $stPending2 | Add-Member -MemberType NoteProperty -Name "operacionEnCurso" -Value $opSim1 -Force
            Write-Utf8File $stateFile ($stPending2 | ConvertTo-Json -Depth 14) $false

            $rRec2 = Invoke-ChildScript $installScript ($baseArgs + @("-RecoverOnly"))
            $infoAfterRec2 = Get-GymSqlInstanceInfo -ServerInstance $testInstance -Database $dbName
            $stateAfterRec2 = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $dbAfterRec2 = Get-DbFingerprint $testInstance $dbName
            Assert-Check "Recuperación (-RecoverOnly) tras corte durante RESTORE (estado RESTORING): re-restaura y devuelve ONLINE/MULTI_USER" (
                ($rRec2.ExitCode -eq 0) -and ($infoAfterRec2.DatabaseStatus -eq "ONLINE") -and ($infoAfterRec2.UserAccess -eq "MULTI_USER") -and
                ($dbAfterRec2 -eq $dbFingerprintV2) -and ($null -eq $stateAfterRec2.operacionEnCurso)
            ) "código=$($rRec2.ExitCode) status=$($infoAfterRec2.DatabaseStatus) access=$($infoAfterRec2.UserAccess)"
            if ($rRec2.ExitCode -ne 0) { Show-ChildOutput $rRec2 "Install-Gym (-RecoverOnly RESTORING)" }

            # Item 3: Envejecer el .bak requerido a >14 días (30 días) y comprobar que el respaldo de seguridad (-SkipRetention) NO lo borra
            $requiredBakPath = [string]$backupRec.archivo
            (Get-Item -LiteralPath $requiredBakPath).LastWriteTime = (Get-Date).AddDays(-30)

            # Reversión final v2 -> v1
            $r = Invoke-ChildScript $installScript ($baseArgs + @("-Rollback", "-BackupDirectory", $backupDir))
            Assert-Check "Reversión v2 -> v1 con .bak >14 días conservado (-SkipRetention) (código 0)" (($r.ExitCode -eq 0) -and (Test-Path -LiteralPath $requiredBakPath -PathType Leaf)) "código $($r.ExitCode)"
            if ($r.ExitCode -ne 0) { Show-ChildOutput $r "Install-Gym -Rollback" }
            $state = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json
            Assert-Check "Estado tras revertir: activa v1, sin previa, operacionEnCurso limpia" (
                ([string]$state.actual.version -eq [string]$manifestV1.version) -and ($null -eq $state.anterior) -and ($null -eq $state.operacionEnCurso)
            ) "actual=$($state.actual.version)"
            $appAfter = Get-DirFingerprint $appDir
            Assert-Check "Aplicación vuelve exactamente a los binarios de la v1" (($appAfter -eq $appFingerprintV1) -and -not (Test-Path -LiteralPath (Join-Path $appDir "ENSAYO_V2.txt")))
            $encMainRb = Get-GymConnectionStringsSection -ConfigPath (Join-Path $appDir "Sistema_Gimnasio.exe.config")
            $effMainRb = Get-GymEffectiveConnectionString -ConfigPath (Join-Path $appDir "Sistema_Gimnasio.exe.config")
            Assert-Check "Reversión conserva connectionStrings cifrada intacta" (
                $encMainRb.IsEncrypted -and ($encMainRb.RawOuterXml -eq $encMainBefore.RawOuterXml) -and
                $effMainRb.DecryptionSucceeded -and ($effMainRb.ConnectionString -match 'Application Name=EnsayoGym')
            )
            $dbAfter = Get-DbFingerprint $testInstance $dbName
            Assert-Check "Base vuelve exactamente al estado previo a la actualización (esquema y datos)" ($dbAfter -eq $dbFingerprintV1) $(if ($dbAfter -ne $dbFingerprintV1) { Compare-Lines ($dbFingerprintV1 -split "`n") ($dbAfter -split "`n") } else { "huella idéntica a la previa" })
            Assert-Check "Tras revertir: sin objetos ni datos de la v2" ([int](Invoke-SqlScalar $testInstance $dbName "SELECT CASE WHEN OBJECT_ID(N'dbo.EnsayoActualizacion') IS NULL AND COL_LENGTH(N'dbo.Membresias', N'notaEnsayo') IS NULL AND (SELECT precio FROM dbo.Membresias WHERE nombre = N'Plan Ensayo Reversion') = 100.00 THEN 1 ELSE 0 END;") -eq 1)
            $safety = $state.ultimoRespaldoSeguridadReversion
            Assert-Check "Respaldo de seguridad del estado v2 tomado y registrado" (($null -ne $safety) -and (Test-Path -LiteralPath ([string]$safety.archivo)))
            Assert-Check "Rol rl_GymAppRuntime sigue asignado tras restaurar" ([int](Invoke-SqlScalar $testInstance $dbName "SELECT ISNULL(IS_ROLEMEMBER(N'rl_GymAppRuntime', N'$runtimeLogin'), 0);") -eq 1)

            $r = Invoke-ChildScript $installScript ($baseArgs + @("-Rollback", "-BackupDirectory", $backupDir))
            Assert-Check "Falla cerrada: segunda reversión sin versión previa" (($r.ExitCode -eq 1) -and ($r.Output -match 'No hay versi.n previa')) "código $($r.ExitCode)"

            $r = Invoke-ChildScript $installScript @("-InstallRoot", $installRoot, "-DiagnoseOnly")
            Assert-Check "Diagnóstico (-DiagnoseOnly) del puesto revertido sin errores (incluso con config cifrada)" ($r.ExitCode -eq 0) "código $($r.ExitCode)"
            if ($r.ExitCode -ne 0) { Show-ChildOutput $r "Install-Gym -DiagnoseOnly" }
            $history = @($state.historial | ForEach-Object { "$($_.accion):$($_.resultado)" })
            Assert-Check "Historial registra instalación, actualización, fallos, recuperación y reversión" (
                ($history -contains "instalacion:OK") -and ($history -contains "actualizacion:OK") -and
                ($history -contains "actualizacion:FALLO") -and ($history -contains "recuperacion:OK") -and
                ($history -contains "reversion:FALLO") -and ($history -contains "reversion:OK")
            ) ($history -join ", ")
        }
    }
} catch {
    $script:failedChecks++
    $script:totalChecks++
    Write-Host "[FAIL] Excepción no controlada: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host $_.ScriptStackTrace -ForegroundColor DarkRed
} finally {
    if ($sqllocaldbExe -and $createdLocalDbInstances.Count -gt 0) {
        foreach ($inst in $createdLocalDbInstances) {
            try {
                & $sqllocaldbExe stop $inst -k 2>&1 | Out-Null
                & $sqllocaldbExe delete $inst 2>&1 | Out-Null
                Write-Host "  [CLEANUP] Instancia LocalDB efímera eliminada: $inst" -ForegroundColor DarkGray
            } catch {
                Write-Warning "No se pudo eliminar la instancia LocalDB efímera '$inst': $($_.Exception.Message)"
            }
        }
    }
    if ($workRoot -and (Test-Path -LiteralPath $workRoot) -and -not $KeepWorkDirectory) {
        Remove-Item -LiteralPath $workRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host "`n=================================================================" -ForegroundColor Cyan
Write-Host " Checks: $($script:totalChecks) | PASS: $($script:passedChecks) | FAIL: $($script:failedChecks) | SKIP: $($script:skipped.Count)" -ForegroundColor Cyan
foreach ($s in $script:skipped) { Write-Host "   SKIP: $s" -ForegroundColor DarkYellow }
if ($RequireSql -and $script:skipped.Count -gt 0) {
    Write-Host " -RequireSql: no se permiten secciones omitidas." -ForegroundColor Red
    exit 1
}
if ($script:failedChecks -gt 0) {
    Write-Host " Resultado: $($script:failedChecks) CHECK(S) FALLIDOS" -ForegroundColor Red
    Write-Host "=================================================================" -ForegroundColor Cyan
    exit 1
}
Write-Host " Resultado: TODOS LOS CHECKS PASARON" -ForegroundColor Green
Write-Host "=================================================================" -ForegroundColor Cyan
exit 0
