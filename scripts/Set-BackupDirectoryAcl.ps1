<#
.SYNOPSIS
    Aplica o verifica la ACL NTFS restringida del directorio de respaldos (solo SYSTEM, Administradores y cuentas de servicio).
.DESCRIPTION
    Modelo de lista blanca (allowlist): el directorio de respaldos solo debe conceder permisos Allow a
      - NT AUTHORITY\SYSTEM (S-1-5-18)            -> Control total
      - BUILTIN\Administrators (S-1-5-32-544)     -> Control total
      - Las cuentas de servicio indicadas en -ServiceAccount (p. ej. 'NT SERVICE\MSSQL$SQLEXPRESS01'
        y la cuenta que ejecuta la tarea programada) -> Modificar
    Con -VerifyOnly no modifica nada: inspecciona la ACL y el propietario de la carpeta Y de todos sus archivos y subcarpetas,
    y falla (throw / exit 1) si existe cualquier ACE Allow (heredada o explicita) para un principal fuera de la lista blanca,
    si la herencia de la carpeta sigue habilitada, si algun elemento interior tiene ACE explicitas ajenas
    (p. ej. un .bak con lectura concedida a recepcion) o si el propietario de la carpeta o de cualquier elemento interior
    no es SYSTEM ni Administradores.
    Sin -VerifyOnly fija el propietario a Administradores en la carpeta, archivos y subcarpetas (icacls /setowner /T),
    reemplaza la DACL de la carpeta (deshabilita herencia, elimina ACE previas), restablece los elementos
    interiores para que solo hereden de ella (icacls /reset /T) y vuelve a verificar.
    Soporta -WhatIf: describe la ACL que aplicaria sin tocar el sistema de archivos.
    Las cuentas se aceptan como nombre (DOMINIO\usuario, 'NT SERVICE\...') o como SID ('S-1-5-...' o '*S-1-5-...').
.PARAMETER Path
    Directorio de respaldos (debe existir salvo con -CreateIfMissing).
.PARAMETER ServiceAccount
    Cuentas de servicio adicionales autorizadas con permiso Modificar. Se admiten varias separadas por ';'.
.PARAMETER VerifyOnly
    Solo verifica; no modifica la ACL.
.PARAMETER CreateIfMissing
    Crea el directorio si no existe (respeta -WhatIf).
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts/Set-BackupDirectoryAcl.ps1 -Path D:\Backups\Gym -ServiceAccount 'NT SERVICE\MSSQL$SQLEXPRESS01' -WhatIf
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts/Set-BackupDirectoryAcl.ps1 -Path D:\Backups\Gym -ServiceAccount 'NT SERVICE\MSSQL$SQLEXPRESS01' -VerifyOnly
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(Mandatory = $true)]
    [string]$Path,
    [string[]]$ServiceAccount = @(),
    [switch]$VerifyOnly,
    [switch]$CreateIfMissing
)

$ErrorActionPreference = "Stop"

$SidSystem = "S-1-5-18"
$SidAdmins = "S-1-5-32-544"
$TrustedOwnerSids = @($SidSystem, $SidAdmins)

function ConvertTo-BackupSid {
    param([Parameter(Mandatory = $true)][string]$Account)
    $a = $Account.Trim()
    if ($a.StartsWith("*")) { $a = $a.Substring(1) }
    if ($a -match '^S-1-[0-9\-]+$') {
        return (New-Object System.Security.Principal.SecurityIdentifier($a)).Value
    }
    try {
        return (New-Object System.Security.Principal.NTAccount($a)).Translate([System.Security.Principal.SecurityIdentifier]).Value
    } catch {
        throw "No se pudo resolver la cuenta '$Account' a un SID de Windows: $($_.Exception.Message)"
    }
}

function Get-SidLabel {
    param([string]$Sid)
    try {
        return (New-Object System.Security.Principal.SecurityIdentifier($Sid)).Translate([System.Security.Principal.NTAccount]).Value + " ($Sid)"
    } catch {
        return $Sid
    }
}

$accounts = New-Object System.Collections.Generic.List[string]
foreach ($entry in $ServiceAccount) {
    if ([string]::IsNullOrWhiteSpace($entry)) { continue }
    foreach ($part in ($entry -split ';')) {
        if (-not [string]::IsNullOrWhiteSpace($part)) { $accounts.Add($part.Trim()) }
    }
}

$serviceSids = New-Object System.Collections.Generic.List[string]
foreach ($acct in $accounts) {
    $sid = ConvertTo-BackupSid -Account $acct
    if ($sid -ne $SidSystem -and $sid -ne $SidAdmins -and -not $serviceSids.Contains($sid)) {
        $serviceSids.Add($sid)
    }
}

$allowedSids = @($SidSystem, $SidAdmins) + @($serviceSids)
$fullPath = [System.IO.Path]::GetFullPath($Path)

function Test-RestrictedAcl {
    param([string]$Dir, [string[]]$Allowed)
    $violations = New-Object System.Collections.Generic.List[string]
    $acl = Get-Acl -LiteralPath $Dir -ErrorAction Stop
    if ($null -eq $acl -or $null -eq $acl.Access) {
        throw "Get-Acl no devolvio reglas NTFS validas para '$Dir'."
    }
    try {
        $dirOwnerSid = $acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
        if ($TrustedOwnerSids -notcontains $dirOwnerSid) {
            $violations.Add("Propietario no permitido en '$Dir': $(Get-SidLabel -Sid $dirOwnerSid) (solo SYSTEM o Administradores)")
        }
    } catch {
        $violations.Add("Propietario no traducible a SID en '$Dir' ($($acl.Owner))")
    }
    $principals = New-Object System.Collections.Generic.List[string]
    foreach ($rule in $acl.Access) {
        if ($rule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) { continue }
        $sidValue = $null
        try {
            $sidValue = $rule.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value
        } catch {
            $violations.Add("$($rule.IdentityReference.Value) [no traducible a SID]")
            continue
        }
        $label = Get-SidLabel -Sid $sidValue
        if (-not $principals.Contains($label)) { $principals.Add($label) }
        if ($Allowed -notcontains $sidValue) {
            $v = "$label [$($rule.FileSystemRights)]"
            if (-not $violations.Contains($v)) { $violations.Add($v) }
        }
    }
    $inheritanceProtected = [bool]$acl.AreAccessRulesProtected
    if (-not $inheritanceProtected) {
        $violations.Add("Herencia de permisos habilitada (se esperan reglas explicitas, sin herencia del directorio padre)")
    }

    # Elementos interiores: ninguna ACE Allow (explicita o heredada) puede salir de la lista blanca
    $children = @(Get-ChildItem -LiteralPath $Dir -Recurse -Force -ErrorAction Stop)
    foreach ($child in $children) {
        $childAcl = Get-Acl -LiteralPath $child.FullName -ErrorAction Stop
        if ($null -eq $childAcl -or $null -eq $childAcl.Access) {
            $violations.Add("$($child.FullName) [ACL ilegible]")
            continue
        }
        try {
            $childOwnerSid = $childAcl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
            if ($TrustedOwnerSids -notcontains $childOwnerSid) {
                $vOwner = "$($child.FullName): propietario no permitido $(Get-SidLabel -Sid $childOwnerSid) (solo SYSTEM o Administradores)"
                if (-not $violations.Contains($vOwner)) { $violations.Add($vOwner) }
            }
        } catch {
            $vOwner = "$($child.FullName): propietario no traducible a SID ($($childAcl.Owner))"
            if (-not $violations.Contains($vOwner)) { $violations.Add($vOwner) }
        }
        foreach ($rule in $childAcl.Access) {
            if ($rule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) { continue }
            $childSid = $null
            try {
                $childSid = $rule.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value
            } catch {
                $violations.Add("$($child.FullName): $($rule.IdentityReference.Value) [no traducible a SID]")
                continue
            }
            if ($Allowed -notcontains $childSid) {
                $kind = if ($rule.IsInherited) { "heredada" } else { "explicita" }
                $v = "$($child.FullName): $(Get-SidLabel -Sid $childSid) [$($rule.FileSystemRights), $kind]"
                if (-not $violations.Contains($v)) { $violations.Add($v) }
            }
        }
    }

    return [PSCustomObject]@{
        Path                 = $Dir
        Compliant            = ($violations.Count -eq 0)
        InheritanceProtected = $inheritanceProtected
        Principals           = @($principals)
        Violations           = @($violations)
        AllowedSids          = @($Allowed)
        ItemsChecked         = 1 + $children.Count
    }
}

$allowedLabels = @($allowedSids | ForEach-Object { Get-SidLabel -Sid $_ })
Write-Host "[ACL] Directorio: $fullPath" -ForegroundColor Cyan
Write-Host "[ACL] Lista blanca: $($allowedLabels -join ', ')" -ForegroundColor Cyan

if (-not (Test-Path -LiteralPath $fullPath -PathType Container)) {
    if ($CreateIfMissing -and -not $VerifyOnly) {
        if ($PSCmdlet.ShouldProcess($fullPath, "Crear directorio de respaldo")) {
            New-Item -ItemType Directory -Path $fullPath -Force | Out-Null
        } else {
            Write-Host "[WhatIf] Se crearia el directorio '$fullPath' y se aplicaria la ACL restringida." -ForegroundColor Gray
            return [PSCustomObject]@{ Path = $fullPath; Compliant = $null; Applied = $false; WhatIf = $true; AllowedSids = $allowedSids; Violations = @(); Principals = @() }
        }
    } else {
        throw "El directorio de respaldo '$fullPath' no existe."
    }
}

if (-not $VerifyOnly) {
    if ($PSCmdlet.ShouldProcess($fullPath, "Fijar propietario Administradores y reemplazar DACL: sin herencia; SYSTEM y Administradores (Control total); $($serviceSids.Count) cuenta(s) de servicio (Modificar)")) {
        $icacls = Join-Path $env:SystemRoot "System32\icacls.exe"
        # Fijar propietario a Administradores en carpeta, archivos y subcarpetas antes de reemplazar la DACL
        $ownerOut = & $icacls $fullPath "/setowner" "*$SidAdmins" "/T" "/C" "/Q" 2>&1
        if ($LASTEXITCODE -ne 0) {
            throw "icacls /setowner fallo en '$fullPath' (codigo $LASTEXITCODE): $($ownerOut -join ' ')"
        }

        $inherit = [System.Security.AccessControl.InheritanceFlags]"ContainerInherit, ObjectInherit"
        $prop = [System.Security.AccessControl.PropagationFlags]::None
        $allow = [System.Security.AccessControl.AccessControlType]::Allow
        $adminsSidObj = New-Object System.Security.Principal.SecurityIdentifier($SidAdmins)
        $security = New-Object System.Security.AccessControl.DirectorySecurity
        $security.SetOwner($adminsSidObj)
        $security.SetAccessRuleProtection($true, $false)
        foreach ($sid in @($SidSystem, $SidAdmins)) {
            $security.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                (New-Object System.Security.Principal.SecurityIdentifier($sid)),
                [System.Security.AccessControl.FileSystemRights]::FullControl, $inherit, $prop, $allow)))
        }
        foreach ($sid in $serviceSids) {
            $security.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                (New-Object System.Security.Principal.SecurityIdentifier($sid)),
                [System.Security.AccessControl.FileSystemRights]::Modify, $inherit, $prop, $allow)))
        }
        [System.IO.Directory]::SetAccessControl($fullPath, $security)
        Write-Host "[ACL] Propietario Administradores y DACL restringida aplicados en '$fullPath'." -ForegroundColor Green

        # Restablecer archivos y subcarpetas: eliminar ACE explicitas y heredar solo de la carpeta restringida
        foreach ($item in @(Get-ChildItem -LiteralPath $fullPath -Force -ErrorAction Stop)) {
            $resetArgs = @($item.FullName, "/reset", "/C", "/Q")
            if ($item.PSIsContainer) { $resetArgs += "/T" }
            $resetOut = & $icacls @resetArgs 2>&1
            if ($LASTEXITCODE -ne 0) {
                throw "icacls /reset fallo en '$($item.FullName)' (codigo $LASTEXITCODE): $($resetOut -join ' ')"
            }
        }
    } else {
        $pre = Test-RestrictedAcl -Dir $fullPath -Allowed $allowedSids
        Write-Host "[WhatIf] Estado actual: $(if ($pre.Compliant) { 'conforme' } else { 'NO conforme: ' + ($pre.Violations -join '; ') })" -ForegroundColor Gray
        $pre | Add-Member -NotePropertyName Applied -NotePropertyValue $false
        $pre | Add-Member -NotePropertyName WhatIf -NotePropertyValue $true
        return $pre
    }
}

$result = Test-RestrictedAcl -Dir $fullPath -Allowed $allowedSids
$result | Add-Member -NotePropertyName Applied -NotePropertyValue (-not $VerifyOnly)
$result | Add-Member -NotePropertyName WhatIf -NotePropertyValue $false
if (-not $result.Compliant) {
    throw "ACL_RESTRICTED=FAIL en '$fullPath': $($result.Violations -join '; ')"
}
Write-Host "ACL_RESTRICTED=OK ($($result.Principals -join ', '); elementos verificados: $($result.ItemsChecked))" -ForegroundColor Green
return $result
