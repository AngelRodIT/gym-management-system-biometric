<#
.SYNOPSIS
    Registra la tarea programada de Windows que ejecuta el respaldo verificado diario y alerta al responsable si falla.
.DESCRIPTION
    La tarea se ejecuta con privilegios (SYSTEM o una gMSA), por lo que NUNCA ejecuta los scripts del checkout:
      0. Si se indica -AlertConfigPath, verifica ANTES de leerlo que el JSON de origen no sea un enlace y que ni el archivo,
         ni su carpeta, ni sus carpetas superiores sean modificables o propiedad de cuentas no administradoras
         (CONFIG_NO_CONFIABLE). Lo lee una sola vez (detectando BOM/codificacion, incluido UTF-16LE con o sin BOM y
         Out-File en PS 5.1) e instala el contenido verificado en UTF-8 con BOM para garantizar lectura identica con
         Get-Content en PowerShell 5.1. OutboxDirectory debe ser una ruta absoluta valida (RUTA_INVALIDA).
      1. Valida que -InstallDirectory no se solape (ni coincida ni sea padre/subcarpeta) con -BackupDirectory,
         -LogDirectory ni con ninguna bandeja de alertas (configurada o de reserva), y que ninguna bandeja se solape con
         -BackupDirectory ni -LogDirectory. Rechaza componentes inexistentes con forma de nombre corto 8.3 (p. ej. GYMBAC~1),
         compara ruta escrita, ruta final resuelta (junctions, enlaces simbolicos, puntos de montaje) e identidad de archivo
         (volumen + indice), y vuelve a comprobar tras crear las carpetas y ANTES de aplicar cualquier ACL (RUTA_SOLAPADA).
      2. Instala (copia) Backup-Database.ps1, backup-database.sql, el notificador y su configuracion en un directorio
         protegido (-InstallDirectory, por defecto %ProgramFiles%\GymSystem\Backup) cuya DACL queda en
         SYSTEM y Administradores (control total) mas la cuenta de ejecucion (lectura/ejecucion), sin herencia
         y con propietario Administradores.
      3. Verifica que ni el codigo instalado, ni su directorio, ni powershell.exe, ni sqlcmd.exe (ni ninguna de sus
         carpetas superiores) sean modificables por cuentas distintas de SYSTEM, Administradores o TrustedInstaller,
         y que el propietario de cada ruta y de TODAS sus carpetas superiores sea SYSTEM, Administradores o
         TrustedInstaller. Si alguna ruta o propietario no es confiable, el registro FALLA con RUTA_NO_PROTEGIDA
         (codigo 1) y no se crea la tarea.
      4. Registra el origen de eventos GymSystemBackup (Event ID 1000 = exito, 1001 = fallo).
      5. Crea el directorio de respaldos y le aplica la ACL de lista blanca (scripts/Set-BackupDirectoryAcl.ps1),
         incluidos propietario, archivos y subcarpetas.
      6. Crea y protege la bandeja de alertas de reserva (%ProgramData%\GymSystem\BackupAlerts) y, si aplica, la
         bandeja definida en -AlertConfigPath: propietario Administradores, sin herencia, solo SYSTEM/Administradores
         (control total) y la cuenta de la tarea (Modificar/escritura).
      7. Vuelve a verificar la proteccion del codigo instalado justo antes de crear la tarea programada y la registra
         con -RequireRestrictedAcl, -AllowedAclPrincipals SIEMPRE activo, -StatusPath, -LogPath, -AlertScriptPath,
         -SqlcmdPath con la ruta verificada y, si la cuenta no es SYSTEM, -TaskAccount con el SID de -RunAsAccount
         (el notificador acepta asi la bandeja concedida a una cuenta S4U sin '$').
    Con -WhatIf no modifica nada (ni archivos, ni ACL, ni bandejas, ni tarea, ni Visor de eventos): imprime la
    definicion completa (TASK_PLAN_*) y ejecuta igualmente las verificaciones de solo lectura sobre rutas, solapamiento,
    powershell.exe y sqlcmd.exe.
    Requiere PowerShell como Administrador para el registro real.
.PARAMETER InstallDirectory
    Directorio protegido donde se instala el codigo que ejecuta la tarea (por defecto %ProgramFiles%\GymSystem\Backup).
.PARAMETER RunAsAccount
    Cuenta que ejecuta la tarea (por defecto 'NT AUTHORITY\SYSTEM'). Para una cuenta dedicada sin contrasena guardada
    use una gMSA ('DOMINIO\cuenta$'); este script no acepta ni almacena contrasenas.
.PARAMETER SqlServiceAccount
    Cuenta del servicio SQL Server que escribe el .bak (por defecto 'NT SERVICE\MSSQL$SQLEXPRESS01').
.PARAMETER NoSqlServiceAccount
    No agrega la cuenta del servicio SQL a la lista blanca (p. ej. LocalDB). La lista blanca sigue activa.
.PARAMETER SqlcmdPath
    Ruta explicita a sqlcmd.exe. Si se omite, se busca en PATH y rutas estandar; la ruta encontrada se verifica y se
    fija en la tarea.
.PARAMETER AlertFallbackOutboxDirectory
    Ruta absoluta opcional para la bandeja de alertas de reserva (sustituye a %ProgramData%\GymSystem\BackupAlerts).
    Si se indica, se valida y protege en lugar de la bandeja por defecto y se fija en la tarea programada como
    -AlertFallbackOutboxDirectory (garantizando aislamiento incluso bajo NT AUTHORITY\SYSTEM).
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts/Register-BackupTask.ps1 -BackupDirectory D:\Backups\Gym -WhatIf
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts/Register-BackupTask.ps1 -BackupDirectory D:\Backups\Gym -LogDirectory D:\Backups\Logs
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(Mandatory = $true)]
    [string]$BackupDirectory,
    [string]$LogDirectory = "",
    [string]$InstallDirectory = "",
    [string]$ServerInstance = ".\SQLEXPRESS01",
    [int]$RetentionDays = 14,
    [string]$TaskName = "GymSystem-RespaldoDiario",
    [string]$TaskPath = "\GymSystem\",
    [string]$DailyAt = "23:15",
    [string]$RunAsAccount = "NT AUTHORITY\SYSTEM",
    [string]$SqlServiceAccount = 'NT SERVICE\MSSQL$SQLEXPRESS01',
    [string]$SqlcmdPath = "",
    [string]$AlertScriptPath = "",
    [string]$AlertConfigPath = "",
    [string]$AlertFallbackOutboxDirectory = "",
    [int]$ExecutionTimeLimitMinutes = 60,
    [switch]$NoSqlServiceAccount,
    [switch]$SkipAcl
)

$ErrorActionPreference = "Stop"

$SidSystem = "S-1-5-18"
$SidAdmins = "S-1-5-32-544"
$SidTrustedInstaller = "S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464"
$TrustedWriterSids = @($SidSystem, $SidAdmins, $SidTrustedInstaller)

$sourceDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$aclScript = Join-Path $sourceDir "Set-BackupDirectoryAcl.ps1"
if ([string]::IsNullOrWhiteSpace($AlertScriptPath)) { $AlertScriptPath = Join-Path $sourceDir "Send-BackupAlert.ps1" }
$AlertScriptPath = [System.IO.Path]::GetFullPath($AlertScriptPath)

$sourceFiles = @(
    (Join-Path $sourceDir "Backup-Database.ps1"),
    (Join-Path $sourceDir "backup-database.sql"),
    $AlertScriptPath
)
foreach ($required in @($sourceFiles + $aclScript)) {
    if (-not (Test-Path -LiteralPath $required -PathType Leaf)) {
        throw "No se encontro el script requerido '$required'."
    }
}

if ($RetentionDays -lt 1) { throw "-RetentionDays debe ser >= 1." }
if ($BackupDirectory -match '[''"]') { throw "-BackupDirectory no debe contener comillas." }
$atTime = [datetime]::MinValue
if (-not [datetime]::TryParseExact($DailyAt, "HH:mm", [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$atTime)) {
    throw "-DailyAt debe tener formato HH:mm (recibido '$DailyAt')."
}
if (-not $TaskPath.StartsWith("\")) { $TaskPath = "\" + $TaskPath }
if (-not $TaskPath.EndsWith("\")) { $TaskPath = $TaskPath + "\" }

$BackupDirectory = [System.IO.Path]::GetFullPath($BackupDirectory).TrimEnd('\')
if ([string]::IsNullOrWhiteSpace($LogDirectory)) { $LogDirectory = Join-Path $BackupDirectory "_estado" }
$LogDirectory = [System.IO.Path]::GetFullPath($LogDirectory).TrimEnd('\')
if ([string]::IsNullOrWhiteSpace($InstallDirectory)) { $InstallDirectory = Join-Path $env:ProgramFiles "GymSystem\Backup" }
$InstallDirectory = [System.IO.Path]::GetFullPath($InstallDirectory).TrimEnd('\')
$logPath = Join-Path $LogDirectory "gym-backup.log"
$statusPath = Join-Path $LogDirectory "gym-backup-status.json"
$powershellExe = Join-Path $env:SystemRoot "System32\WindowsPowerShell\v1.0\powershell.exe"

$runAsIsBuiltin = $RunAsAccount -match '^(NT AUTHORITY\\SYSTEM|SYSTEM|S-1-5-18)$'
$serviceAccounts = @()
if (-not $NoSqlServiceAccount -and -not [string]::IsNullOrWhiteSpace($SqlServiceAccount)) { $serviceAccounts += $SqlServiceAccount }
if (-not $runAsIsBuiltin) { $serviceAccounts += $RunAsAccount }
# Lista blanca SIEMPRE activa: sin cuentas de servicio queda en SYSTEM (+ Administradores, implicitos en Backup-Database.ps1)
$allowedArg = if ($serviceAccounts.Count -gt 0) { ($serviceAccounts -join ';') } else { $SidSystem }

# ---------------- Verificacion de rutas protegidas ----------------
$WriteMask = 0x2 -bor 0x4 -bor 0x10 -bor 0x40 -bor 0x100 -bor 0x10000 -bor 0x40000 -bor 0x80000 -bor 0x10000000 -bor 0x40000000
$ReplaceMask = 0x40 -bor 0x10000 -bor 0x40000 -bor 0x80000 -bor 0x10000000
$CreateFileMask = 0x2 -bor 0x10000000 -bor 0x40000000

function Get-UntrustedAccess {
    param(
        [string]$Path,
        [int]$Mask,
        [string[]]$AllowedWriters = $TrustedWriterSids
    )
    $found = @()
    $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
    $ownerSid = $null
    try {
        $ownerSid = $acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
    } catch {
        try { $ownerSid = (New-Object System.Security.Principal.NTAccount($acl.Owner)).Translate([System.Security.Principal.SecurityIdentifier]).Value } catch { $ownerSid = $null }
    }
    if ($null -eq $ownerSid -or ($TrustedWriterSids -notcontains $ownerSid)) { $found += "propietario no confiable $($acl.Owner)" }
    foreach ($rule in $acl.Access) {
        if ($rule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) { continue }
        if (($rule.PropagationFlags -band [System.Security.AccessControl.PropagationFlags]::InheritOnly) -ne 0) { continue }
        if (([int]$rule.FileSystemRights -band $Mask) -eq 0) { continue }
        $sid = $null
        try {
            $sid = $rule.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value
        } catch {
            $found += "$($rule.IdentityReference.Value) [SID no resoluble]"
            continue
        }
        if ($AllowedWriters -notcontains $sid) { $found += "$($rule.IdentityReference.Value) [$($rule.FileSystemRights)]" }
    }
    return $found
}

function Assert-ProtectedPath {
    param([string]$Label, [string]$Path)
    $problems = @()
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    foreach ($p in (Get-UntrustedAccess -Path $item.FullName -Mask $WriteMask)) { $problems += "$($item.FullName): $p" }
    $parent = if ($item.PSIsContainer) { $item.Parent } else { $item.Directory }
    if (-not $item.PSIsContainer -and $null -ne $parent) {
        foreach ($p in (Get-UntrustedAccess -Path $parent.FullName -Mask $WriteMask)) { $problems += "$($parent.FullName): $p" }
        $parent = $parent.Parent
    }
    while ($null -ne $parent) {
        foreach ($p in (Get-UntrustedAccess -Path $parent.FullName -Mask $ReplaceMask)) {
            $problems += "$($parent.FullName): $p"
        }
        $parent = $parent.Parent
    }
    if ($problems.Count -gt 0) {
        throw "RUTA_NO_PROTEGIDA ($Label): modificable o propiedad de cuentas no administradoras -> $($problems -join '; ')"
    }
    Write-Host "PATH_PROTECTED=OK ($Label) $($item.FullName)" -ForegroundColor Green
}

function Assert-ProtectedAncestors {
    param([string]$Label, [string]$TargetPath)
    $ancestor = [System.IO.Directory]::GetParent([System.IO.Path]::GetFullPath($TargetPath).TrimEnd('\'))
    $ancestorProblems = @()
    while ($null -ne $ancestor) {
        if ($ancestor.Exists) {
            foreach ($p in (Get-UntrustedAccess -Path $ancestor.FullName -Mask $ReplaceMask)) {
                $ancestorProblems += "$($ancestor.FullName): $p"
            }
        }
        $ancestor = $ancestor.Parent
    }
    if ($ancestorProblems.Count -gt 0) {
        throw "RUTA_NO_PROTEGIDA ($Label): sus carpetas superiores permiten reemplazar el contenido o tienen propietario no confiable -> $($ancestorProblems -join '; ')"
    }
}

function Assert-ProtectedAlertOutbox {
    param([string]$Path, [string]$TaskSid)
    $problems = @()
    $allowedOutboxWriters = @($TrustedWriterSids)
    if ($TrustedWriterSids -notcontains $TaskSid) { $allowedOutboxWriters += $TaskSid }
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    foreach ($p in (Get-UntrustedAccess -Path $item.FullName -Mask $WriteMask -AllowedWriters $allowedOutboxWriters)) {
        $problems += "$($item.FullName): $p"
    }
    $parent = $item.Parent
    while ($null -ne $parent) {
        foreach ($p in (Get-UntrustedAccess -Path $parent.FullName -Mask $ReplaceMask -AllowedWriters $TrustedWriterSids)) {
            $problems += "$($parent.FullName): $p"
        }
        $parent = $parent.Parent
    }
    $acl = Get-Acl -LiteralPath $item.FullName -ErrorAction Stop
    $hasWrite = $false
    $writeDenied = $false
    foreach ($rule in $acl.Access) {
        if (($rule.PropagationFlags -band [System.Security.AccessControl.PropagationFlags]::InheritOnly) -ne 0) { continue }
        if (([int]$rule.FileSystemRights -band $CreateFileMask) -eq 0) { continue }
        try { $ruleSid = $rule.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value } catch { continue }
        if ($ruleSid -eq $TaskSid) {
            if ($rule.AccessControlType -eq [System.Security.AccessControl.AccessControlType]::Deny) { $writeDenied = $true }
            if ($rule.AccessControlType -eq [System.Security.AccessControl.AccessControlType]::Allow) { $hasWrite = $true }
        }
    }
    if ($writeDenied -or -not $hasWrite) {
        $problems += "$($item.FullName): la cuenta de la tarea ($TaskSid) no tiene permiso de escritura"
    }
    if ($problems.Count -gt 0) {
        throw "RUTA_NO_PROTEGIDA (bandeja de alertas): $($problems -join '; ')"
    }
}

# ---------------- Rutas absolutas y ruta final (junctions, enlaces simbolicos, puntos de montaje) ----------------
function ConvertTo-AbsoluteDirectoryPath {
    param([Parameter(Mandatory = $true)][string]$Value, [Parameter(Mandatory = $true)][string]$Label)
    $raw = $Value.Trim()
    # Solo rutas completas con unidad (C:\...) o UNC (\\servidor\recurso\...); nada relativo ni dependiente del directorio actual
    if ($raw -notmatch '^(?:[A-Za-z]:\\|\\\\[^\\/?*:]+\\[^\\/]+)') {
        throw "RUTA_INVALIDA: $Label ('$raw') debe ser una ruta absoluta con unidad (C:\...) o UNC (\\servidor\recurso\...)."
    }
    try {
        $full = [System.IO.Path]::GetFullPath($raw)
    } catch {
        throw "RUTA_INVALIDA: $Label ('$raw') no es una ruta valida: $($_.Exception.Message)"
    }
    $root = [System.IO.Path]::GetPathRoot($full)
    if ($full.TrimEnd('\').Equals($root.TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "RUTA_INVALIDA: $Label ('$raw') no puede ser la raiz de una unidad o recurso compartido."
    }
    return $full.TrimEnd('\')
}

if (-not ('GymBackup.FinalPath' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;
namespace GymBackup {
    public static class FinalPath {
        [StructLayout(LayoutKind.Sequential)]
        private struct BY_HANDLE_FILE_INFORMATION {
            public uint FileAttributes;
            public uint CreationTimeLow;
            public uint CreationTimeHigh;
            public uint LastAccessTimeLow;
            public uint LastAccessTimeHigh;
            public uint LastWriteTimeLow;
            public uint LastWriteTimeHigh;
            public uint VolumeSerialNumber;
            public uint FileSizeHigh;
            public uint FileSizeLow;
            public uint NumberOfLinks;
            public uint FileIndexHigh;
            public uint FileIndexLow;
        }
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr sa, uint disposition, uint flags, IntPtr template);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern uint GetFinalPathNameByHandleW(SafeFileHandle handle, StringBuilder buffer, uint length, uint flags);
        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool GetFileInformationByHandle(SafeFileHandle handle, out BY_HANDLE_FILE_INFORMATION info);
        // flags: 0 = VOLUME_NAME_DOS, 1 = VOLUME_NAME_GUID. Sigue junctions, enlaces simbolicos y puntos de montaje.
        public static string Get(string path, uint flags) {
            // acceso 0 (solo atributos), compartir lectura/escritura/borrado, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS
            using (SafeFileHandle h = CreateFileW(path, 0, 7, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero)) {
                if (h.IsInvalid) { throw new Win32Exception(Marshal.GetLastWin32Error()); }
                StringBuilder sb = new StringBuilder(1024);
                uint n = GetFinalPathNameByHandleW(h, sb, (uint)sb.Capacity, flags);
                if (n == 0) { throw new Win32Exception(Marshal.GetLastWin32Error()); }
                if (n >= sb.Capacity) {
                    sb = new StringBuilder((int)n + 1);
                    n = GetFinalPathNameByHandleW(h, sb, (uint)sb.Capacity, flags);
                    if (n == 0) { throw new Win32Exception(Marshal.GetLastWin32Error()); }
                }
                return sb.ToString(0, (int)n);
            }
        }
        public static string GetIdentity(string path) {
            using (SafeFileHandle h = CreateFileW(path, 0, 7, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero)) {
                if (h.IsInvalid) { throw new Win32Exception(Marshal.GetLastWin32Error()); }
                BY_HANDLE_FILE_INFORMATION info;
                if (!GetFileInformationByHandle(h, out info)) { throw new Win32Exception(Marshal.GetLastWin32Error()); }
                return info.VolumeSerialNumber.ToString("X8") + ":" + info.FileIndexHigh.ToString("X8") + ":" + info.FileIndexLow.ToString("X8");
            }
        }
    }
}
'@
}

function Assert-NoShortNameTail {
    # Rechaza componentes inexistentes con forma de nombre corto NTFS 8.3 (p. ej. GYMBAC~1):
    # si ni el destino ni la bandeja existen aun, NTFS podria asignar ese alias 8.3 al crear el destino
    # y hacer que ambas rutas resuelvan al mismo directorio al aplicar las ACL.
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][string]$Label)
    $full = [System.IO.Path]::GetFullPath($Path).TrimEnd('\')
    $probe = $full
    while (-not [string]::IsNullOrEmpty($probe) -and -not (Test-Path -LiteralPath $probe)) {
        $seg = [System.IO.Path]::GetFileName($probe)
        if (-not [string]::IsNullOrEmpty($seg)) {
            $cleanSeg = $seg.TrimEnd('.')
            $dotIdx = $cleanSeg.IndexOf('.')
            $base = if ($dotIdx -ge 0) { $cleanSeg.Substring(0, $dotIdx) } else { $cleanSeg }
            $ext = if ($dotIdx -ge 0) { $cleanSeg.Substring($dotIdx + 1) } else { "" }
            if (($base -match '~\d+$') -and ($base.Length -le 8) -and ($ext.Length -le 3) -and ($ext.IndexOf('.') -lt 0)) {
                throw "RUTA_INVALIDA: $Label ('$Path') contiene un componente inexistente con forma de nombre corto 8.3 ('$seg'); use el nombre completo del directorio para evitar colisiones con alias NTFS."
            }
        }
        $parentDir = [System.IO.Path]::GetDirectoryName($probe)
        if ([string]::IsNullOrEmpty($parentDir) -or $parentDir -eq $probe) { break }
        $probe = $parentDir.TrimEnd('\')
    }
}

function Get-FinalPathForms {
    # Devuelve la ruta final (resolviendo junctions/enlaces/puntos de montaje del tramo existente) en forma de volumen GUID y DOS.
    # El tramo que aun no existe se anexa literal: lo crea este mismo script.
    param([Parameter(Mandatory = $true)][string]$Path)
    $full = [System.IO.Path]::GetFullPath($Path).TrimEnd('\')
    $existing = $full
    $tail = New-Object System.Collections.Generic.List[string]
    while (-not [string]::IsNullOrEmpty($existing) -and -not (Test-Path -LiteralPath $existing)) {
        $tail.Insert(0, [System.IO.Path]::GetFileName($existing))
        $parentDir = [System.IO.Path]::GetDirectoryName($existing)
        if ([string]::IsNullOrEmpty($parentDir) -or $parentDir -eq $existing) { $existing = $null; break }
        $existing = $parentDir.TrimEnd('\')
    }
    $forms = [ordered]@{ Guid = $null; Dos = $null }
    if ([string]::IsNullOrEmpty($existing)) { return [PSCustomObject]$forms }
    $probe = if ($existing.EndsWith(':')) { $existing + '\' } else { $existing }
    foreach ($kind in @(@{ Name = 'Guid'; Flag = [uint32]1 }, @{ Name = 'Dos'; Flag = [uint32]0 })) {
        try {
            $final = [GymBackup.FinalPath]::Get($probe, $kind.Flag)
            if ($final.StartsWith('\\?\UNC\')) { $final = '\\' + $final.Substring(8) }
            elseif ($final.StartsWith('\\?\') -and $kind.Name -eq 'Dos') { $final = $final.Substring(4) }
            $final = $final.TrimEnd('\')
            foreach ($seg in $tail) { $final = $final + '\' + $seg }
            $forms[$kind.Name] = $final
        } catch {
            $forms[$kind.Name] = $null
        }
    }
    if ($null -eq $forms.Guid -and $null -eq $forms.Dos) {
        throw "RUTA_NO_VERIFICABLE: no se pudo resolver la ruta final de '$existing' para comparar solapamientos."
    }
    return [PSCustomObject]$forms
}

function Test-NormalizedOverlap {
    param([string]$A, [string]$B)
    $a1 = $A.TrimEnd('\', '/')
    $b1 = $B.TrimEnd('\', '/')
    if ($a1.Equals($b1, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    if ($a1.StartsWith(($b1 + '\'), [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    if ($b1.StartsWith(($a1 + '\'), [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    return $false
}

# ---------------- Validacion de solapamiento de rutas ----------------
function Get-ExistingPathIdentities {
    param([Parameter(Mandatory = $true)][string]$Path)
    $ids = New-Object System.Collections.Generic.List[string]
    $probe = [System.IO.Path]::GetFullPath($Path).TrimEnd('\')
    while (-not [string]::IsNullOrEmpty($probe)) {
        $openPath = if ($probe.EndsWith(':')) { $probe + '\' } else { $probe }
        if (Test-Path -LiteralPath $openPath) {
            try {
                $id = [GymBackup.FinalPath]::GetIdentity($openPath)
                if (-not [string]::IsNullOrWhiteSpace($id)) { $ids.Add($id) }
            } catch {
                # Si el volumen o raiz no expone identidad de archivo, continuar con el resto
            }
        }
        $parentDir = [System.IO.Path]::GetDirectoryName($probe)
        if ([string]::IsNullOrEmpty($parentDir) -or $parentDir -eq $probe) { break }
        $probe = $parentDir.TrimEnd('\')
    }
    return @($ids)
}

function Test-PathOverlap {
    # Compara la ruta escrita, la ruta final resuelta (volumen GUID y DOS) y, si ambas rutas existen,
    # la identidad de volumen + indice de archivo (GetFileInformationByHandle) propia y de sus ancestros:
    # dos rutas distintas que llegan al mismo directorio o a una subcarpeta por junction, enlace simbolico,
    # punto de montaje, recurso compartido loopback, subst o nombre corto 8.3 cuentan como solapadas.
    param([string]$PathA, [string]$PathB)
    if (Test-NormalizedOverlap -A ([System.IO.Path]::GetFullPath($PathA)) -B ([System.IO.Path]::GetFullPath($PathB))) { return $true }
    $fa = Get-FinalPathForms -Path $PathA
    $fb = Get-FinalPathForms -Path $PathB
    if ($null -ne $fa.Guid -and $null -ne $fb.Guid -and (Test-NormalizedOverlap -A $fa.Guid -B $fb.Guid)) { return $true }
    if ($null -ne $fa.Dos -and $null -ne $fb.Dos -and (Test-NormalizedOverlap -A $fa.Dos -B $fb.Dos)) { return $true }
    if ((Test-Path -LiteralPath $PathA) -and (Test-Path -LiteralPath $PathB)) {
        try {
            $idA = [GymBackup.FinalPath]::GetIdentity($PathA)
            $idB = [GymBackup.FinalPath]::GetIdentity($PathB)
            if (-not [string]::IsNullOrWhiteSpace($idA) -and -not [string]::IsNullOrWhiteSpace($idB)) {
                if ($idA -eq $idB) { return $true }
                if ((Get-ExistingPathIdentities -Path $PathB) -contains $idA) { return $true }
                if ((Get-ExistingPathIdentities -Path $PathA) -contains $idB) { return $true }
            }
        } catch {
            # Si algun volumen no expone identidad de archivo, prevalece la comparacion por ruta final anterior
        }
    }
    return $false
}

function ConvertFrom-AlertConfigBytes {
    # Detecta BOM (UTF-32LE/BE, UTF-8, UTF-16LE/BE - p. ej. Out-File en PowerShell 5.1) y UTF-16 sin BOM;
    # sin BOM decodifica como UTF-8 estricto y, si falla (p. ej. ANSI/Windows-1252), usa la codificacion por defecto.
    param([Parameter(Mandatory = $true)][AllowEmptyCollection()][byte[]]$Bytes)
    if ($Bytes.Length -eq 0) { return "" }
    if ($Bytes.Length -ge 4 -and $Bytes[0] -eq 0xFF -and $Bytes[1] -eq 0xFE -and $Bytes[2] -eq 0x00 -and $Bytes[3] -eq 0x00) {
        return (New-Object System.Text.UTF32Encoding($false, $true, $true)).GetString($Bytes, 4, $Bytes.Length - 4)
    }
    if ($Bytes.Length -ge 4 -and $Bytes[0] -eq 0x00 -and $Bytes[1] -eq 0x00 -and $Bytes[2] -eq 0xFE -and $Bytes[3] -eq 0xFF) {
        return (New-Object System.Text.UTF32Encoding($true, $true, $true)).GetString($Bytes, 4, $Bytes.Length - 4)
    }
    if ($Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF) {
        return (New-Object System.Text.UTF8Encoding($false, $true)).GetString($Bytes, 3, $Bytes.Length - 3)
    }
    if ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0xFF -and $Bytes[1] -eq 0xFE) {
        return (New-Object System.Text.UnicodeEncoding($false, $true, $true)).GetString($Bytes, 2, $Bytes.Length - 2)
    }
    if ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0xFE -and $Bytes[1] -eq 0xFF) {
        return (New-Object System.Text.UnicodeEncoding($true, $true, $true)).GetString($Bytes, 2, $Bytes.Length - 2)
    }
    if ($Bytes.Length -ge 2 -and ($Bytes.Length % 2 -eq 0)) {
        if ($Bytes[0] -ne 0x00 -and $Bytes[1] -eq 0x00) {
            return (New-Object System.Text.UnicodeEncoding($false, $false, $true)).GetString($Bytes)
        }
        if ($Bytes[0] -eq 0x00 -and $Bytes[1] -ne 0x00) {
            return (New-Object System.Text.UnicodeEncoding($true, $false, $true)).GetString($Bytes)
        }
    }
    try {
        return (New-Object System.Text.UTF8Encoding($false, $true)).GetString($Bytes)
    } catch [System.Text.DecoderFallbackException] {
        return [System.Text.Encoding]::Default.GetString($Bytes)
    }
}

# ---------------- Configuracion de alertas: origen confiable antes de leerla ----------------
# El JSON de origen se instala como configuracion protegida de la tarea (SYSTEM/gMSA): si otro usuario pudiera
# modificarlo, podria redirigir la bandeja o el destinatario. Se verifica ACL, propietario y ausencia de enlaces
# ANTES de leerlo, se lee una sola vez y se instala exactamente el contenido verificado.
$configuredAlertOutbox = $null
$alertConfigBytes = $null
if (-not [string]::IsNullOrWhiteSpace($AlertConfigPath)) {
    try {
        $AlertConfigPath = [System.IO.Path]::GetFullPath($AlertConfigPath)
    } catch {
        throw "RUTA_INVALIDA: -AlertConfigPath ('$AlertConfigPath') no es una ruta valida: $($_.Exception.Message)"
    }
    if (-not (Test-Path -LiteralPath $AlertConfigPath -PathType Leaf)) { throw "No se encontro -AlertConfigPath '$AlertConfigPath'." }
    $cfgItem = Get-Item -LiteralPath $AlertConfigPath -Force -ErrorAction Stop
    if (($cfgItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "CONFIG_NO_CONFIABLE: -AlertConfigPath ('$AlertConfigPath') es un enlace simbolico o punto de analisis; use el archivo real."
    }
    try {
        Assert-ProtectedPath -Label "configuracion de alertas" -Path $AlertConfigPath
        # Si alguna carpeta del camino es una junction o enlace, verificar tambien la ruta real y sus carpetas superiores
        $cfgFinal = (Get-FinalPathForms -Path $AlertConfigPath).Dos
        if ([string]::IsNullOrWhiteSpace($cfgFinal)) { throw "no se pudo resolver la ruta final de '$AlertConfigPath'" }
        if (-not $cfgFinal.Equals($AlertConfigPath, [System.StringComparison]::OrdinalIgnoreCase)) {
            Assert-ProtectedPath -Label "configuracion de alertas (ruta final $cfgFinal)" -Path $cfgFinal
        }
    } catch {
        throw "CONFIG_NO_CONFIABLE: -AlertConfigPath debe estar en una carpeta que solo SYSTEM/Administradores puedan modificar (p. ej. %ProgramData%\GymSystem tras endurecerla). $($_.Exception.Message)"
    }
    $alertConfigBytes = [System.IO.File]::ReadAllBytes($AlertConfigPath)
    try {
        $cfgText = (ConvertFrom-AlertConfigBytes -Bytes $alertConfigBytes).TrimStart([char]0xFEFF)
        $parsedAlertCfg = $cfgText | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $parsedAlertCfg) { throw "el archivo esta vacio" }
    } catch {
        throw "El archivo -AlertConfigPath '$AlertConfigPath' no es un JSON valido: $($_.Exception.Message)"
    }
    # Normalizar la copia instalada a UTF-8 con BOM: si el origen era UTF-16LE/BE sin BOM o UTF-8 sin BOM,
    # Get-Content en PowerShell 5.1 lo leeria como ANSI al ejecutarse la alerta; con BOM la lectura es determinista.
    $utf8Bom = New-Object System.Text.UTF8Encoding($true)
    $utf8Preamble = $utf8Bom.GetPreamble()
    $utf8Body = $utf8Bom.GetBytes($cfgText)
    $installedAlertConfigBytes = New-Object byte[] ($utf8Preamble.Length + $utf8Body.Length)
    [System.Buffer]::BlockCopy($utf8Preamble, 0, $installedAlertConfigBytes, 0, $utf8Preamble.Length)
    [System.Buffer]::BlockCopy($utf8Body, 0, $installedAlertConfigBytes, $utf8Preamble.Length, $utf8Body.Length)
    $alertConfigBytes = $installedAlertConfigBytes
    if (-not [string]::IsNullOrWhiteSpace([string]$parsedAlertCfg.OutboxDirectory)) {
        $configuredAlertOutbox = ConvertTo-AbsoluteDirectoryPath -Value ([string]$parsedAlertCfg.OutboxDirectory) -Label "OutboxDirectory de -AlertConfigPath"
    }
}

$useCustomFallbackOutbox = -not [string]::IsNullOrWhiteSpace($AlertFallbackOutboxDirectory)
if ($useCustomFallbackOutbox) {
    if ($AlertFallbackOutboxDirectory -match '[''"]') {
        throw "RUTA_INVALIDA: -AlertFallbackOutboxDirectory ('$AlertFallbackOutboxDirectory') no debe contener comillas."
    }
    $alertCmdMeta = Get-Command -Name $AlertScriptPath -ErrorAction SilentlyContinue
    if ($null -eq $alertCmdMeta -or $null -eq $alertCmdMeta.Parameters -or -not $alertCmdMeta.Parameters.ContainsKey('FallbackOutboxDirectory')) {
        throw "ALERT_SCRIPT_NO_SOPORTA_FALLBACK: el script de alerta '$AlertScriptPath' no admite -FallbackOutboxDirectory."
    }
    $defaultAlertOutbox = ConvertTo-AbsoluteDirectoryPath -Value $AlertFallbackOutboxDirectory -Label "-AlertFallbackOutboxDirectory"
    $defaultAlertParent = ""
} else {
    $programData = if ([string]::IsNullOrWhiteSpace($env:ProgramData)) { "C:\ProgramData" } else { $env:ProgramData }
    $defaultAlertParent = [System.IO.Path]::GetFullPath((Join-Path $programData "GymSystem")).TrimEnd('\')
    $defaultAlertOutbox = [System.IO.Path]::GetFullPath((Join-Path $defaultAlertParent "BackupAlerts")).TrimEnd('\')
}

$outboxesToProtect = New-Object System.Collections.Generic.List[string]
$outboxesToProtect.Add($defaultAlertOutbox)
if (-not [string]::IsNullOrWhiteSpace($configuredAlertOutbox) -and (@($outboxesToProtect | Where-Object { $_.Equals($configuredAlertOutbox, [System.StringComparison]::OrdinalIgnoreCase) }).Count -eq 0)) {
    $outboxesToProtect.Add($configuredAlertOutbox)
}

# SID de la cuenta de la tarea: se fija en la tarea (-TaskAccount) para que el notificador acepte la bandeja que se le
# concede aunque la cuenta no termine en '$' (S4U con cuenta de usuario).
$runAsSid = $SidSystem
if (-not $runAsIsBuiltin) {
    try {
        $runAsSid = (New-Object System.Security.Principal.NTAccount($RunAsAccount)).Translate([System.Security.Principal.SecurityIdentifier]).Value
    } catch {
        throw "No se pudo resolver -RunAsAccount '$RunAsAccount' a un SID: $($_.Exception.Message)"
    }
}

function Assert-DirectorySeparation {
    param([string]$Stage = "")
    $stageNote = if ([string]::IsNullOrWhiteSpace($Stage)) { "" } else { " ($Stage)" }
    if (Test-Path -LiteralPath $InstallDirectory) {
        $instItem = Get-Item -LiteralPath $InstallDirectory -Force -ErrorAction Stop
        if (($instItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "RUTA_NO_PROTEGIDA (directorio de instalacion): '$InstallDirectory' es una junction o enlace; use un directorio real.$stageNote"
        }
    }
    if (Test-PathOverlap -PathA $InstallDirectory -PathB $BackupDirectory) {
        throw "RUTA_SOLAPADA: -InstallDirectory ('$InstallDirectory') y -BackupDirectory ('$BackupDirectory') no pueden coincidir ni estar una dentro de la otra (tambien a traves de junctions, enlaces o nombres cortos 8.3).$stageNote"
    }
    if (Test-PathOverlap -PathA $InstallDirectory -PathB $LogDirectory) {
        throw "RUTA_SOLAPADA: -InstallDirectory ('$InstallDirectory') y -LogDirectory ('$LogDirectory') no pueden coincidir ni estar una dentro de la otra (tambien a traves de junctions, enlaces o nombres cortos 8.3).$stageNote"
    }
    foreach ($ob in $outboxesToProtect) {
        if (Test-Path -LiteralPath $ob) {
            $obItem = Get-Item -LiteralPath $ob -Force -ErrorAction Stop
            if (($obItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "RUTA_NO_PROTEGIDA (bandeja de alertas): '$ob' es una junction o enlace; el notificador la rechazaria. Use un directorio real.$stageNote"
            }
        }
        if (Test-PathOverlap -PathA $InstallDirectory -PathB $ob) {
            throw "RUTA_SOLAPADA: -InstallDirectory ('$InstallDirectory') y la bandeja de alertas ('$ob') no pueden coincidir ni estar una dentro de la otra (tambien a traves de junctions, enlaces o nombres cortos 8.3).$stageNote"
        }
        # La ACL de la bandeja reemplaza la del destino (y viceversa): si coinciden, el servicio SQL perderia la escritura del .bak
        if (Test-PathOverlap -PathA $BackupDirectory -PathB $ob) {
            throw "RUTA_SOLAPADA: -BackupDirectory ('$BackupDirectory') y la bandeja de alertas ('$ob') no pueden coincidir ni estar una dentro de la otra (tambien a traves de junctions, enlaces o nombres cortos 8.3).$stageNote"
        }
        if (Test-PathOverlap -PathA $LogDirectory -PathB $ob) {
            throw "RUTA_SOLAPADA: -LogDirectory ('$LogDirectory') y la bandeja de alertas ('$ob') no pueden coincidir ni estar una dentro de la otra (tambien a traves de junctions, enlaces o nombres cortos 8.3).$stageNote"
        }
    }
}

Assert-NoShortNameTail -Path $InstallDirectory -Label "-InstallDirectory"
Assert-NoShortNameTail -Path $BackupDirectory -Label "-BackupDirectory"
Assert-NoShortNameTail -Path $LogDirectory -Label "-LogDirectory"
foreach ($ob in $outboxesToProtect) {
    Assert-NoShortNameTail -Path $ob -Label "bandeja de alertas"
}
Assert-DirectorySeparation

function Find-SqlcmdForTask {
    $cmd = Get-Command sqlcmd.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    foreach ($c in @(
        "${env:ProgramFiles}\Microsoft SQL Server\Client SDK\ODBC\180\Tools\Binn\sqlcmd.exe",
        "${env:ProgramFiles}\Microsoft SQL Server\Client SDK\ODBC\170\Tools\Binn\sqlcmd.exe",
        "${env:ProgramFiles}\Microsoft SQL Server\Client SDK\ODBC\130\Tools\Binn\sqlcmd.exe",
        "${env:ProgramFiles(x86)}\Microsoft SQL Server\Client SDK\ODBC\130\Tools\Binn\sqlcmd.exe",
        "${env:ProgramFiles}\Microsoft SQL Server\110\Tools\Binn\sqlcmd.exe")) {
        if (Test-Path -LiteralPath $c -PathType Leaf) { return $c }
    }
    return $null
}

if ([string]::IsNullOrWhiteSpace($SqlcmdPath)) {
    $SqlcmdPath = Find-SqlcmdForTask
} else {
    $SqlcmdPath = [System.IO.Path]::GetFullPath($SqlcmdPath)
    if (-not (Test-Path -LiteralPath $SqlcmdPath -PathType Leaf)) { throw "No se encontro -SqlcmdPath '$SqlcmdPath'." }
}

Assert-ProtectedPath -Label "powershell.exe" -Path $powershellExe
if ($SqlcmdPath) {
    Assert-ProtectedPath -Label "sqlcmd.exe" -Path $SqlcmdPath
} elseif ($WhatIfPreference) {
    Write-Warning "No se encontro sqlcmd.exe; el registro real fallara hasta instalarlo."
} else {
    throw "No se encontro sqlcmd.exe; instale las herramientas de linea de comandos de SQL Server o indique -SqlcmdPath."
}

# Las carpetas superiores del directorio de instalacion y de las bandejas deben ser confiables (ACL y propietario)
Assert-ProtectedAncestors -Label "directorio de instalacion" -TargetPath $InstallDirectory
foreach ($ob in $outboxesToProtect) {
    Assert-ProtectedAncestors -Label "bandeja de alertas" -TargetPath $ob
}

$installedBackup = Join-Path $InstallDirectory "Backup-Database.ps1"
$installedAlert = Join-Path $InstallDirectory ([System.IO.Path]::GetFileName($AlertScriptPath))
$installedConfig = if ([string]::IsNullOrWhiteSpace($AlertConfigPath)) { "" } else { Join-Path $InstallDirectory "backup-alert.json" }

function Format-TaskArg {
    param([string]$Value)
    return '"' + $Value + '"'
}

$argParts = @(
    "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
    "-File", (Format-TaskArg $installedBackup),
    "-ServerInstance", (Format-TaskArg $ServerInstance),
    "-BackupDirectory", (Format-TaskArg $BackupDirectory),
    "-RetentionDays", "$RetentionDays",
    "-RequireRestrictedAcl",
    "-AllowedAclPrincipals", (Format-TaskArg $allowedArg),
    "-LogPath", (Format-TaskArg $logPath),
    "-StatusPath", (Format-TaskArg $statusPath),
    "-AlertScriptPath", (Format-TaskArg $installedAlert)
)
if ($installedConfig) { $argParts += @("-AlertConfigPath", (Format-TaskArg $installedConfig)) }
if ($useCustomFallbackOutbox) { $argParts += @("-AlertFallbackOutboxDirectory", (Format-TaskArg $defaultAlertOutbox)) }
# Cuenta efectiva de la tarea para el notificador: sin ella, una cuenta S4U sin '$' no podria usar la bandeja que se le concede
if (-not $runAsIsBuiltin) { $argParts += @("-TaskAccount", (Format-TaskArg $runAsSid)) }
if ($SqlcmdPath) { $argParts += @("-SqlcmdPath", (Format-TaskArg $SqlcmdPath)) }
$taskArguments = $argParts -join " "

Write-Host "====================================================" -ForegroundColor Cyan
Write-Host " Gym System - Registro de tarea programada de respaldo" -ForegroundColor Cyan
Write-Host "====================================================" -ForegroundColor Cyan
Write-Host "TASK_PLAN_NAME=$TaskPath$TaskName"
Write-Host "TASK_PLAN_TRIGGER=Daily $DailyAt"
Write-Host "TASK_PLAN_RUNAS=$RunAsAccount ($runAsSid)"
Write-Host "TASK_PLAN_INSTALL=$InstallDirectory"
Write-Host "TASK_PLAN_EXECUTE=$powershellExe"
Write-Host "TASK_PLAN_ARGUMENTS=$taskArguments"
Write-Host "TASK_PLAN_TIMELIMIT_MIN=$ExecutionTimeLimitMinutes"
Write-Host "TASK_PLAN_EVENTLOG=Application/GymSystemBackup (1000 OK, 1001 FALLO)"
Write-Host "TASK_PLAN_ACL=$(if ($SkipAcl) { 'omitida (-SkipAcl)' } else { 'SYSTEM; Administradores; ' + $allowedArg })"
Write-Host "TASK_PLAN_ALERT_OUTBOX=$($outboxesToProtect -join '; ')"

$action = New-ScheduledTaskAction -Execute $powershellExe -Argument $taskArguments -WorkingDirectory $InstallDirectory
$trigger = New-ScheduledTaskTrigger -Daily -At $atTime
if ($runAsIsBuiltin) {
    $principal = New-ScheduledTaskPrincipal -UserId "NT AUTHORITY\SYSTEM" -LogonType ServiceAccount -RunLevel Highest
} elseif ($RunAsAccount.EndsWith('$')) {
    $principal = New-ScheduledTaskPrincipal -UserId $RunAsAccount -LogonType Password -RunLevel Highest
} else {
    $principal = New-ScheduledTaskPrincipal -UserId $RunAsAccount -LogonType S4U -RunLevel Highest
}
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes $ExecutionTimeLimitMinutes) -MultipleInstances IgnoreNew

$icacls = Join-Path $env:SystemRoot "System32\icacls.exe"
$adminsSid = New-Object System.Security.Principal.SecurityIdentifier($SidAdmins)
$inherit = [System.Security.AccessControl.InheritanceFlags]"ContainerInherit, ObjectInherit"
$noInherit = [System.Security.AccessControl.InheritanceFlags]::None
$prop = [System.Security.AccessControl.PropagationFlags]::None
$allow = [System.Security.AccessControl.AccessControlType]::Allow

$installedCopies = @()

# ---------------- Creacion de directorios y re-verificacion por ruta final e identidad ANTES de aplicar cualquier ACL ----------------
if (-not $WhatIfPreference) {
    $createdBeforeAcl = New-Object System.Collections.Generic.List[string]
    $dirsToEnsure = New-Object System.Collections.Generic.List[string]
    $dirsToEnsure.Add($InstallDirectory)
    if (-not $SkipAcl) { $dirsToEnsure.Add($BackupDirectory) }
    $dirsToEnsure.Add($LogDirectory)
    foreach ($ob in $outboxesToProtect) {
        if ((-not $useCustomFallbackOutbox) -and (-not [string]::IsNullOrWhiteSpace($defaultAlertParent)) -and $ob.Equals($defaultAlertOutbox, [System.StringComparison]::OrdinalIgnoreCase)) {
            $dirsToEnsure.Add($defaultAlertParent)
        }
        $dirsToEnsure.Add($ob)
    }
    try {
        foreach ($dir in $dirsToEnsure) {
            if (Test-Path -LiteralPath $dir -PathType Container) { continue }
            $missingLevels = New-Object System.Collections.Generic.List[string]
            $probeDir = [System.IO.Path]::GetFullPath($dir).TrimEnd('\')
            while (-not [string]::IsNullOrEmpty($probeDir) -and -not (Test-Path -LiteralPath $probeDir)) {
                $missingLevels.Insert(0, $probeDir)
                $parentDir = [System.IO.Path]::GetDirectoryName($probeDir)
                if ([string]::IsNullOrEmpty($parentDir) -or $parentDir -eq $probeDir) { break }
                $probeDir = $parentDir.TrimEnd('\')
            }
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            foreach ($lvl in $missingLevels) {
                if (-not $createdBeforeAcl.Contains($lvl)) { $createdBeforeAcl.Add($lvl) }
            }
        }
        Assert-DirectorySeparation -Stage "verificacion post-creacion previa a ACL"
    } catch {
        for ($i = $createdBeforeAcl.Count - 1; $i -ge 0; $i--) {
            $d = $createdBeforeAcl[$i]
            if ((Test-Path -LiteralPath $d -PathType Container) -and (@(Get-ChildItem -LiteralPath $d -Force -ErrorAction SilentlyContinue).Count -eq 0)) {
                Remove-Item -LiteralPath $d -Force -ErrorAction SilentlyContinue
            }
        }
        throw
    }
}

# ---------------- Instalacion protegida del codigo ----------------
if ($PSCmdlet.ShouldProcess($InstallDirectory, "Instalar codigo de respaldo en directorio protegido (SYSTEM/Administradores)")) {
    if (-not (Test-Path -LiteralPath $InstallDirectory -PathType Container)) {
        New-Item -ItemType Directory -Path $InstallDirectory -Force | Out-Null
    }
    $ownInstOut = & $icacls $InstallDirectory "/setowner" "*$SidAdmins" "/C" "/Q" 2>&1
    if ($LASTEXITCODE -ne 0) { throw "icacls /setowner fallo en '$InstallDirectory': $($ownInstOut -join ' ')" }

    $sec = New-Object System.Security.AccessControl.DirectorySecurity
    $sec.SetAccessRuleProtection($true, $false)
    $sec.SetOwner($adminsSid)
    foreach ($sid in @($SidSystem, $SidAdmins)) {
        $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
            (New-Object System.Security.Principal.SecurityIdentifier($sid)),
            [System.Security.AccessControl.FileSystemRights]::FullControl, $inherit, $prop, $allow)))
    }
    if (-not $runAsIsBuiltin) {
        $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
            (New-Object System.Security.Principal.NTAccount($RunAsAccount)),
            [System.Security.AccessControl.FileSystemRights]::ReadAndExecute, $inherit, $prop, $allow)))
    }
    [System.IO.Directory]::SetAccessControl($InstallDirectory, $sec)

    $copies = @($sourceFiles | ForEach-Object { @{ From = $_; To = (Join-Path $InstallDirectory ([System.IO.Path]::GetFileName($_))) } })
    if ($installedConfig) { $copies += @{ From = $AlertConfigPath; To = $installedConfig } }
    foreach ($c in $copies) {
        if ($installedConfig -and $c.To -eq $installedConfig) {
            # Se instala el contenido verificado y leido una sola vez, normalizado a UTF-8 con BOM (no se vuelve a leer el origen)
            [System.IO.File]::WriteAllBytes($c.To, $alertConfigBytes)
        } elseif (-not [System.IO.Path]::GetFullPath($c.From).Equals([System.IO.Path]::GetFullPath($c.To), [System.StringComparison]::OrdinalIgnoreCase)) {
            Copy-Item -LiteralPath $c.From -Destination $c.To -Force
        }
        $ownFileOut = & $icacls $c.To "/setowner" "*$SidAdmins" "/C" "/Q" 2>&1
        if ($LASTEXITCODE -ne 0) { throw "icacls /setowner fallo en '$($c.To)': $($ownFileOut -join ' ')" }
        $fileSec = New-Object System.Security.AccessControl.FileSecurity
        $fileSec.SetOwner($adminsSid)
        $fileSec.SetAccessRuleProtection($false, $false)
        [System.IO.File]::SetAccessControl($c.To, $fileSec)
        $icaclsOut = & $icacls $c.To "/reset" "/C" "/Q" 2>&1
        if ($LASTEXITCODE -ne 0) { throw "icacls /reset fallo en '$($c.To)': $($icaclsOut -join ' ')" }
    }
    $installedCopies = $copies
    foreach ($c in $installedCopies) {
        Assert-ProtectedPath -Label ([System.IO.Path]::GetFileName($c.To)) -Path $c.To
    }
    Assert-ProtectedPath -Label "directorio de instalacion" -Path $InstallDirectory
    Write-Host "TASK_INSTALLED=$InstallDirectory ($($installedCopies.Count) archivos)" -ForegroundColor Green
}

$applied = $false
if ($PSCmdlet.ShouldProcess("Application/GymSystemBackup", "Registrar origen de eventos")) {
    if (-not [System.Diagnostics.EventLog]::SourceExists("GymSystemBackup")) {
        [System.Diagnostics.EventLog]::CreateEventSource("GymSystemBackup", "Application")
    }
}

if (-not $SkipAcl) {
    if ($PSCmdlet.ShouldProcess($BackupDirectory, "Crear directorio y aplicar ACL restringida (propietario, carpeta, archivos y subcarpetas)")) {
        $aclAccounts = @($serviceAccounts)
        $null = & $aclScript -Path $BackupDirectory -ServiceAccount $aclAccounts -CreateIfMissing
    }
}

if ($PSCmdlet.ShouldProcess($LogDirectory, "Crear directorio de bitacora y estado")) {
    if (-not (Test-Path -LiteralPath $LogDirectory)) {
        New-Item -ItemType Directory -Path $LogDirectory -Force | Out-Null
    }
}

# ---------------- Proteccion de bandejas de alertas (reserva + configurada) ----------------
foreach ($ob in $outboxesToProtect) {
    if ($PSCmdlet.ShouldProcess($ob, "Crear y proteger bandeja de alertas (SYSTEM/Administradores + escritura para cuenta de tarea)")) {
        if ((-not $useCustomFallbackOutbox) -and (-not [string]::IsNullOrWhiteSpace($defaultAlertParent)) -and $ob.Equals($defaultAlertOutbox, [System.StringComparison]::OrdinalIgnoreCase)) {
            if (-not (Test-Path -LiteralPath $defaultAlertParent -PathType Container)) {
                New-Item -ItemType Directory -Path $defaultAlertParent -Force | Out-Null
            }
            $ownParentOut = & $icacls $defaultAlertParent "/setowner" "*$SidAdmins" "/C" "/Q" 2>&1
            if ($LASTEXITCODE -ne 0) { throw "icacls /setowner fallo en '$defaultAlertParent': $($ownParentOut -join ' ')" }
            $pSec = New-Object System.Security.AccessControl.DirectorySecurity
            $pSec.SetOwner($adminsSid)
            $pSec.SetAccessRuleProtection($true, $false)
            foreach ($sid in @($SidSystem, $SidAdmins)) {
                $pSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                    (New-Object System.Security.Principal.SecurityIdentifier($sid)),
                    [System.Security.AccessControl.FileSystemRights]::FullControl, $inherit, $prop, $allow)))
            }
            if (-not $runAsIsBuiltin) {
                $pSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                    (New-Object System.Security.Principal.SecurityIdentifier($runAsSid)),
                    [System.Security.AccessControl.FileSystemRights]::ReadAndExecute, $noInherit, $prop, $allow)))
            }
            [System.IO.Directory]::SetAccessControl($defaultAlertParent, $pSec)
        }

        if (-not (Test-Path -LiteralPath $ob -PathType Container)) {
            New-Item -ItemType Directory -Path $ob -Force | Out-Null
        }
        $ownObOut = & $icacls $ob "/setowner" "*$SidAdmins" "/T" "/C" "/Q" 2>&1
        if ($LASTEXITCODE -ne 0) { throw "icacls /setowner fallo en '$ob': $($ownObOut -join ' ')" }

        $obSec = New-Object System.Security.AccessControl.DirectorySecurity
        $obSec.SetOwner($adminsSid)
        $obSec.SetAccessRuleProtection($true, $false)
        foreach ($sid in @($SidSystem, $SidAdmins)) {
            $obSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                (New-Object System.Security.Principal.SecurityIdentifier($sid)),
                [System.Security.AccessControl.FileSystemRights]::FullControl, $inherit, $prop, $allow)))
        }
        if (-not $runAsIsBuiltin) {
            $obSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                (New-Object System.Security.Principal.SecurityIdentifier($runAsSid)),
                [System.Security.AccessControl.FileSystemRights]::Modify, $inherit, $prop, $allow)))
        }
        [System.IO.Directory]::SetAccessControl($ob, $obSec)

        foreach ($child in @(Get-ChildItem -LiteralPath $ob -Force -ErrorAction Stop)) {
            $resetArgs = @($child.FullName, "/reset", "/C", "/Q")
            if ($child.PSIsContainer) { $resetArgs += "/T" }
            $resetOut = & $icacls @resetArgs 2>&1
            if ($LASTEXITCODE -ne 0) { throw "icacls /reset fallo en '$($child.FullName)': $($resetOut -join ' ')" }
        }

        Assert-ProtectedAlertOutbox -Path $ob -TaskSid $runAsSid
        Write-Host "TASK_ALERT_OUTBOX_PROTECTED=$ob" -ForegroundColor Green
    }
}

if ($PSCmdlet.ShouldProcess("$TaskPath$TaskName", "Registrar tarea programada diaria $DailyAt")) {
    # Re-verificacion final de la proteccion del codigo instalado justo antes de crear la tarea
    Assert-ProtectedPath -Label "directorio de instalacion (verificacion final)" -Path $InstallDirectory
    foreach ($c in $installedCopies) {
        Assert-ProtectedPath -Label ("$([System.IO.Path]::GetFileName($c.To)) (verificacion final)") -Path $c.To
    }
    Assert-ProtectedPath -Label "powershell.exe (verificacion final)" -Path $powershellExe
    if ($SqlcmdPath) {
        Assert-ProtectedPath -Label "sqlcmd.exe (verificacion final)" -Path $SqlcmdPath
    }

    $task = Register-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description "Respaldo verificado diario de SistemaGimnasio con alerta al responsable ante fallo (Docs/OPERATIONS.md)." -Force
    $applied = $true
    Write-Host "TASK_REGISTERED=$($task.TaskPath)$($task.TaskName)" -ForegroundColor Green
} else {
    Write-Host "TASK_WHATIF=NO_CHANGES (no se instalo codigo ni se registro la tarea, ni se modifico ACL, directorio o Visor de eventos)" -ForegroundColor Gray
}

return [PSCustomObject]@{
    TaskName         = $TaskName
    TaskPath         = $TaskPath
    InstallDirectory = $InstallDirectory
    Arguments        = $taskArguments
    StatusPath       = $statusPath
    LogPath          = $logPath
    Registered       = $applied
    AllowedAcl       = $allowedArg
    AlertOutboxes    = @($outboxesToProtect)
}
