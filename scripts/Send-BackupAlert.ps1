<#
.SYNOPSIS
    Notificador de fallo de respaldo para el responsable del gimnasio (invocado por Backup-Database.ps1 -AlertScriptPath).
.DESCRIPTION
    Recibe los parametros que Backup-Database.ps1 entrega ante un fallo real (-Subject, -Message, -ServerInstance,
    -DatabaseName, -TimestampUtc y, opcionalmente, -ConfigPath, -TaskAccount, -RetentionState y
    -FallbackOutboxDirectory) y:
      1. Verifica la ACL y el propietario de la configuracion JSON (tanto explicita como implicita) y de la bandeja local
         (incluida la bandeja de reserva %ProgramData%\GymSystem\BackupAlerts o la inyectada con -FallbackOutboxDirectory):
         no deben ser modificables por usuarios no administradores, su propietario (y el de sus carpetas superiores) debe
         ser SYSTEM, Administradores o TrustedInstaller, y la cuenta de la tarea debe tener permiso de escritura en la bandeja.
      2. Si la configuracion no es confiable (ACL/propietario) o esta danada (JSON ilegible) o falta cuando se indico
         explicitamente (-ConfigPath o GYM_BACKUP_ALERT_CONFIG), la ignora sin redirigir ni enviar correo, entrega la
         alerta en la bandeja de reserva protegida, registra el problema en esa alerta y sale con codigo 3.
         Si no se indico -ConfigPath ni GYM_BACKUP_ALERT_CONFIG y el archivo opcional %ProgramData%\GymSystem\backup-alert.json
         no existe, opera en modo solo bandeja local (codigo 0).
         Un OutboxDirectory invalido (caracteres no permitidos, ruta relativa o raiz) cuenta como configuracion danada.
         Si se indica -FallbackOutboxDirectory, sustituye siempre a %ProgramData%\GymSystem\BackupAlerts (nunca cae a la
         bandeja real del equipo aunque -FallbackOutboxDirectory sea invalida o no confiable).
      3. Si la bandeja configurada no es confiable, la ignora, entrega en la bandeja de reserva protegida, registra el
         problema y sale con codigo 3. Si la bandeja de reserva tampoco es confiable, falla cerrado con codigo 4.
      4. Si la configuracion confiable define un bloque Smtp, envia ademas un correo RESUMIDO (sin detalle tecnico, sin
         cuentas, identidades ni rutas) indicando el estado real de retencion (sin afirmar que se conservaron las copias
         si hubo retencion parcial). Limpia siempre UseDefaultCredentials y Credentials heredables de machine.config y
         exige EnableSsl=true ante cualquier credencial efectiva.
    La configuracion vive FUERA del repositorio (JSON en -ConfigPath, en la variable de entorno GYM_BACKUP_ALERT_CONFIG
    o en %ProgramData%\GymSystem\backup-alert.json). Ejemplo de contenido:
        {
          "OutboxDirectory": "D:\\Backups\\Alertas",
          "Smtp": {
            "Server": "smtp.proveedor-del-gimnasio.example",
            "Port": 587,
            "UseSsl": true,
            "From": "respaldos@gimnasio.example",
            "To": [ "responsable@gimnasio.example" ],
            "SmtpAuthFile": "C:\\ProgramData\\GymSystem\\smtp-auth.clixml"
          }
        }
    SmtpAuthFile es opcional y debe generarse en el propio equipo, con la cuenta que ejecuta la tarea, mediante
    Get-Credential | Export-Clixml (protegido con DPAPI: solo esa cuenta en ese equipo puede descifrarlo).
    Si hay SmtpAuthFile o cualquier credencial efectiva, UseSsl debe ser true: la configuracion se rechaza y no se envia nada sin TLS.
    PickupDirectory (opcional) deposita el correo como .eml en una carpeta de recogida en lugar de enviarlo por red
    (relay local o pruebas).
    Codigos de salida: 0 = entregado; 2 = fallo o rechazo del envio de correo; 3 = configuracion/bandeja no confiable,
    danada o explicita faltante (alerta entregada en bandeja de reserva protegida); 4 = ninguna bandeja protegida disponible.
#>
[CmdletBinding()]
param(
    [string]$Subject = "[ALERTA RESPALDO] Fallo en respaldo",
    [string]$Message = "",
    [string]$ServerInstance = "",
    [string]$DatabaseName = "",
    [string]$TimestampUtc = "",
    [string]$ConfigPath = "",
    [string]$TaskAccount = "",
    [string]$RetentionState = "",
    [string]$FallbackOutboxDirectory = ""
)

$ErrorActionPreference = "Stop"

$SidSystem = "S-1-5-18"
$SidAdmins = "S-1-5-32-544"
$SidTrustedInstaller = "S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464"
$TrustedAdminSids = @($SidSystem, $SidAdmins, $SidTrustedInstaller)
$BroadNonAdminSids = @("S-1-1-0", "S-1-5-32-545", "S-1-5-11", "S-1-5-4", "S-1-5-7")

$WriteMask = 0x2 -bor 0x4 -bor 0x10 -bor 0x40 -bor 0x100 -bor 0x10000 -bor 0x40000 -bor 0x80000 -bor 0x10000000 -bor 0x40000000
$ReplaceMask = 0x40 -bor 0x10000 -bor 0x40000 -bor 0x80000 -bor 0x10000000
$CreateFileMask = 0x2 -bor 0x10000000 -bor 0x40000000

function ConvertTo-AlertSid {
    param([Parameter(Mandatory = $true)][string]$Account)
    $a = $Account.Trim()
    if ($a.StartsWith("*")) { $a = $a.Substring(1) }
    if ($a -match '^S-1-[0-9\-]+$') {
        return (New-Object System.Security.Principal.SecurityIdentifier($a)).Value
    }
    return (New-Object System.Security.Principal.NTAccount($a)).Translate([System.Security.Principal.SecurityIdentifier]).Value
}

function Get-UntrustedPathProblems {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][int]$Mask,
        [Parameter(Mandatory = $true)][string[]]$AllowedWriters
    )
    $found = @()
    $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
    if ($null -eq $acl -or $null -eq $acl.Access) {
        return @("ACL ilegible")
    }
    $ownerSid = $null
    try {
        $ownerSid = $acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
    } catch {
        try {
            $ownerSid = (New-Object System.Security.Principal.NTAccount($acl.Owner)).Translate([System.Security.Principal.SecurityIdentifier]).Value
        } catch {
            $ownerSid = $null
        }
    }
    if ($null -eq $ownerSid -or ($TrustedAdminSids -notcontains $ownerSid)) {
        $found += "propietario no confiable $($acl.Owner)"
    }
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
        if ($AllowedWriters -notcontains $sid) {
            $found += "$($rule.IdentityReference.Value) [$($rule.FileSystemRights)]"
        }
    }
    return $found
}

function Test-ProtectedAlertAncestors {
    param([Parameter(Mandatory = $true)][string]$Path)
    $problems = @()
    $ancestor = [System.IO.Directory]::GetParent([System.IO.Path]::GetFullPath($Path).TrimEnd('\'))
    while ($null -ne $ancestor) {
        if ($ancestor.Exists) {
            foreach ($p in (Get-UntrustedPathProblems -Path $ancestor.FullName -Mask $ReplaceMask -AllowedWriters $TrustedAdminSids)) {
                $problems += "$($ancestor.FullName): $p"
            }
        }
        $ancestor = $ancestor.Parent
    }
    return [PSCustomObject]@{ Trusted = ($problems.Count -eq 0); Problems = @($problems) }
}

function Test-ProtectedAlertFile {
    param([Parameter(Mandatory = $true)][string]$Path)
    $problems = @()
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            $problems += "$($item.FullName): enlace simbolico o punto de analisis no permitido"
        }
        foreach ($p in (Get-UntrustedPathProblems -Path $item.FullName -Mask $WriteMask -AllowedWriters $TrustedAdminSids)) {
            $problems += "$($item.FullName): $p"
        }
        $parent = $item.Directory
        if ($null -ne $parent) {
            foreach ($p in (Get-UntrustedPathProblems -Path $parent.FullName -Mask $WriteMask -AllowedWriters $TrustedAdminSids)) {
                $problems += "$($parent.FullName): $p"
            }
            $parent = $parent.Parent
        }
        while ($null -ne $parent) {
            foreach ($p in (Get-UntrustedPathProblems -Path $parent.FullName -Mask $ReplaceMask -AllowedWriters $TrustedAdminSids)) {
                $problems += "$($parent.FullName): $p"
            }
            $parent = $parent.Parent
        }
    } catch {
        $problems += "No se pudo verificar ACL/propietario de '$Path': $($_.Exception.Message)"
    }
    return [PSCustomObject]@{ Trusted = ($problems.Count -eq 0); Problems = @($problems) }
}

function Test-ProtectedAlertOutbox {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string[]]$AllowedWriters,
        [Parameter(Mandatory = $true)][string[]]$TaskCheckSids
    )
    $problems = @()
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if (-not $item.PSIsContainer) {
            $problems += "$($item.FullName): no es un directorio"
            return [PSCustomObject]@{ Trusted = $false; Problems = @($problems) }
        }
        if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            $problems += "$($item.FullName): enlace simbolico o punto de analisis no permitido"
        }
        foreach ($p in (Get-UntrustedPathProblems -Path $item.FullName -Mask $WriteMask -AllowedWriters $AllowedWriters)) {
            $problems += "$($item.FullName): $p"
        }
        $parent = $item.Parent
        while ($null -ne $parent) {
            foreach ($p in (Get-UntrustedPathProblems -Path $parent.FullName -Mask $ReplaceMask -AllowedWriters $TrustedAdminSids)) {
                $problems += "$($parent.FullName): $p"
            }
            $parent = $parent.Parent
        }

        # Confirmar que la cuenta de la tarea tiene permiso efectivo de escritura en la bandeja
        $acl = Get-Acl -LiteralPath $item.FullName -ErrorAction Stop
        $hasWrite = $false
        $writeDenied = $false
        foreach ($rule in $acl.Access) {
            if (($rule.PropagationFlags -band [System.Security.AccessControl.PropagationFlags]::InheritOnly) -ne 0) { continue }
            if (([int]$rule.FileSystemRights -band $CreateFileMask) -eq 0) { continue }
            $ruleSid = $null
            try { $ruleSid = $rule.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value } catch { continue }
            if ($TaskCheckSids -contains $ruleSid) {
                if ($rule.AccessControlType -eq [System.Security.AccessControl.AccessControlType]::Deny) { $writeDenied = $true }
                if ($rule.AccessControlType -eq [System.Security.AccessControl.AccessControlType]::Allow) { $hasWrite = $true }
            }
        }
        if ($writeDenied -or -not $hasWrite) {
            $problems += "$($item.FullName): la cuenta de la tarea no tiene permiso de escritura en la bandeja"
        }
    } catch {
        $problems += "No se pudo verificar ACL/propietario de la bandeja '$Path': $($_.Exception.Message)"
    }
    return [PSCustomObject]@{ Trusted = ($problems.Count -eq 0); Problems = @($problems) }
}

function New-ProtectedAlertOutbox {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [string]$TaskSidToGrant = "",
        [bool]$UseSystemOwner = $false,
        [string]$DefaultParentToHarden = ""
    )
    $ancCheck = Test-ProtectedAlertAncestors -Path $Path
    if (-not $ancCheck.Trusted) {
        throw "carpetas superiores no confiables -> $($ancCheck.Problems -join '; ')"
    }
    $ownerSidObj = New-Object System.Security.Principal.SecurityIdentifier($(if ($UseSystemOwner) { $SidSystem } else { $SidAdmins }))
    $inherit = [System.Security.AccessControl.InheritanceFlags]"ContainerInherit, ObjectInherit"
    $noInherit = [System.Security.AccessControl.InheritanceFlags]::None
    $prop = [System.Security.AccessControl.PropagationFlags]::None
    $allow = [System.Security.AccessControl.AccessControlType]::Allow

    if (-not [string]::IsNullOrWhiteSpace($DefaultParentToHarden) -and -not (Test-Path -LiteralPath $DefaultParentToHarden -PathType Container)) {
        New-Item -ItemType Directory -Path $DefaultParentToHarden -Force | Out-Null
        $pSec = New-Object System.Security.AccessControl.DirectorySecurity
        $pSec.SetOwner($ownerSidObj)
        $pSec.SetAccessRuleProtection($true, $false)
        foreach ($sid in @($SidSystem, $SidAdmins)) {
            $pSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                (New-Object System.Security.Principal.SecurityIdentifier($sid)),
                [System.Security.AccessControl.FileSystemRights]::FullControl, $inherit, $prop, $allow)))
        }
        if (-not [string]::IsNullOrWhiteSpace($TaskSidToGrant) -and ($TrustedAdminSids -notcontains $TaskSidToGrant)) {
            $pSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                (New-Object System.Security.Principal.SecurityIdentifier($TaskSidToGrant)),
                [System.Security.AccessControl.FileSystemRights]::ReadAndExecute, $noInherit, $prop, $allow)))
        }
        [System.IO.Directory]::SetAccessControl($DefaultParentToHarden, $pSec)
    }

    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
    }
    $sec = New-Object System.Security.AccessControl.DirectorySecurity
    $sec.SetOwner($ownerSidObj)
    $sec.SetAccessRuleProtection($true, $false)
    foreach ($sid in @($SidSystem, $SidAdmins)) {
        $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
            (New-Object System.Security.Principal.SecurityIdentifier($sid)),
            [System.Security.AccessControl.FileSystemRights]::FullControl, $inherit, $prop, $allow)))
    }
    if (-not [string]::IsNullOrWhiteSpace($TaskSidToGrant) -and ($TrustedAdminSids -notcontains $TaskSidToGrant)) {
        $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
            (New-Object System.Security.Principal.SecurityIdentifier($TaskSidToGrant)),
            [System.Security.AccessControl.FileSystemRights]::Modify, $inherit, $prop, $allow)))
    }
    [System.IO.Directory]::SetAccessControl($Path, $sec)
}

function ConvertTo-AlertOutboxPath {
    param([Parameter(Mandatory = $true)][string]$Value)
    $raw = $Value.Trim()
    if ($raw -notmatch '^(?:[A-Za-z]:\\|\\\\[^\\/?*:]+\\[^\\/]+)') {
        throw "OutboxDirectory ('$raw') debe ser una ruta absoluta con unidad (C:\...) o UNC (\\servidor\recurso\...)"
    }
    $full = [System.IO.Path]::GetFullPath($raw)
    $root = [System.IO.Path]::GetPathRoot($full)
    if ($full.TrimEnd('\').Equals($root.TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "OutboxDirectory ('$raw') no puede ser la raiz de una unidad o recurso compartido"
    }
    return $full.TrimEnd('\')
}

function Get-SummaryRetentionLine {
    param([string]$State, [string]$DetailMessage)
    $normalized = if (-not [string]::IsNullOrWhiteSpace($State)) { $State.Trim().ToUpperInvariant() } else { "" }
    if (-not $normalized) {
        if ($DetailMessage -match '(?i)Retenci[oó]n aplicada parcialmente|Copias eliminadas\s*\(([1-9]\d*)\)') {
            $normalized = "PARTIAL"
        } elseif ($DetailMessage -match '(?i)No se aplic[oó] retenci[oó]n|sin eliminar copias obsoletas|se conservaron intactas') {
            $normalized = "INTACT"
        } else {
            $normalized = "UNKNOWN"
        }
    }
    switch ($normalized) {
        "INTACT"  { return "Estado de copias anteriores: no se elimino ninguna copia durante esta ejecucion." }
        "PARTIAL" { return "Estado de copias anteriores: la retencion se aplico de forma parcial antes del fallo (alguna copia obsoleta fue eliminada). Consulte el inventario en la alerta local." }
        default   { return "Estado de copias anteriores: consulte la bandeja local de alertas para verificar que copias se conservaron o eliminaron." }
    }
}

function New-BackupAlertSmtpClient {
    param(
        [Parameter(Mandatory = $true)]$SmtpConfig,
        [System.Net.Mail.SmtpClient]$Client = $null
    )
    $useSsl = ($SmtpConfig.UseSsl -eq $true)
    $hasAuth = -not [string]::IsNullOrWhiteSpace([string]$SmtpConfig.SmtpAuthFile)
    if ($hasAuth -and -not $useSsl) {
        throw "SMTP_REJECTED: SmtpAuthFile requiere UseSsl=true; no se envian credenciales SMTP sin TLS"
    }

    if ($null -eq $Client) {
        $Client = New-Object System.Net.Mail.SmtpClient
    }
    # Limpiar siempre credenciales heredables de machine.config / app.config
    $Client.set_UseDefaultCredentials($false)
    $Client.set_Credentials($null)
    $Client.EnableSsl = $useSsl

    if (-not [string]::IsNullOrWhiteSpace([string]$SmtpConfig.PickupDirectory)) {
        if (-not (Test-Path -LiteralPath ([string]$SmtpConfig.PickupDirectory) -PathType Container)) {
            New-Item -ItemType Directory -Path ([string]$SmtpConfig.PickupDirectory) -Force | Out-Null
        }
        $Client.DeliveryMethod = [System.Net.Mail.SmtpDeliveryMethod]::SpecifiedPickupDirectory
        $Client.PickupDirectoryLocation = [string]$SmtpConfig.PickupDirectory
    } else {
        $Client.DeliveryMethod = [System.Net.Mail.SmtpDeliveryMethod]::Network
        $Client.Host = [string]$SmtpConfig.Server
        if ($SmtpConfig.Port) { $Client.Port = [int]$SmtpConfig.Port }
        $Client.Timeout = 30000
        if ($hasAuth) {
            $imported = Import-Clixml -LiteralPath ([string]$SmtpConfig.SmtpAuthFile)
            $Client.set_Credentials($imported.GetNetworkCredential())
        }
    }

    # Invariante final: cualquier credencial efectiva exige EnableSsl=true
    $hasEffectiveAuth = $Client.UseDefaultCredentials -or ($null -ne $Client.Credentials)
    if ($hasEffectiveAuth -and -not $Client.EnableSsl) {
        throw "SMTP_REJECTED: cualquier credencial SMTP efectiva requiere EnableSsl=true"
    }
    if (-not $hasAuth -and $hasEffectiveAuth) {
        throw "SMTP_REJECTED: el cliente SMTP conserva credenciales sin SmtpAuthFile"
    }
    return $Client
}

if ([string]::IsNullOrWhiteSpace($TimestampUtc)) {
    $TimestampUtc = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
}

$currentIdentity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
$currentUserSid = $currentIdentity.User.Value
$currentIsSystem = ($currentUserSid -eq $SidSystem)
$currentIdentitySids = @($currentUserSid) + @($currentIdentity.Groups | ForEach-Object { $_.Value })

$taskSidToGrant = ""
$taskAccountError = $null
$resolvedTaskSid = $null
if (-not [string]::IsNullOrWhiteSpace($TaskAccount)) {
    # Un -TaskAccount ilegible o amplio no debe suprimir la alerta: se ignora, se usa la identidad del proceso y se
    # registra el problema en la alerta (codigo 3).
    try {
        $resolvedTaskSid = ConvertTo-AlertSid -Account $TaskAccount
        if ($BroadNonAdminSids -contains $resolvedTaskSid) {
            throw "es un grupo amplio no permitido ($resolvedTaskSid)"
        }
    } catch {
        $taskAccountError = "Cuenta de tarea '$TaskAccount' ignorada: $($_.Exception.Message)"
        $resolvedTaskSid = $null
    }
}
if ($null -ne $resolvedTaskSid) {
    $taskCheckSids = @($resolvedTaskSid)
    $allowedOutboxWriters = @($TrustedAdminSids)
    if ($TrustedAdminSids -notcontains $resolvedTaskSid) {
        $allowedOutboxWriters += $resolvedTaskSid
        $taskSidToGrant = $resolvedTaskSid
    }
} else {
    $taskCheckSids = $currentIdentitySids
    $allowedOutboxWriters = @($TrustedAdminSids)
    if ($currentIdentity.Name.EndsWith('$') -and ($BroadNonAdminSids -notcontains $currentUserSid)) {
        $allowedOutboxWriters += $currentUserSid
        $taskSidToGrant = $currentUserSid
    }
}

$programData = if ([string]::IsNullOrWhiteSpace($env:ProgramData)) { "C:\ProgramData" } else { $env:ProgramData }
$defaultParent = Join-Path $programData "GymSystem"
$fallbackOutboxExplicit = -not [string]::IsNullOrWhiteSpace($FallbackOutboxDirectory)
$fallbackOutboxError = $null
$defaultOutbox = $null
if ($fallbackOutboxExplicit) {
    try {
        $defaultOutbox = ConvertTo-AlertOutboxPath -Value $FallbackOutboxDirectory
    } catch {
        $fallbackOutboxError = "FallbackOutboxDirectory invalido ('$FallbackOutboxDirectory'): $($_.Exception.Message)"
        $defaultOutbox = $null
    }
} else {
    $defaultOutbox = [System.IO.Path]::GetFullPath((Join-Path $defaultParent "BackupAlerts")).TrimEnd('\')
}

$configPathExplicit = $false
if (-not [string]::IsNullOrWhiteSpace($ConfigPath)) {
    $configPathExplicit = $true
} elseif (-not [string]::IsNullOrWhiteSpace($env:GYM_BACKUP_ALERT_CONFIG)) {
    $ConfigPath = $env:GYM_BACKUP_ALERT_CONFIG
    $configPathExplicit = $true
} else {
    $ConfigPath = Join-Path $defaultParent "backup-alert.json"
}

# 1. Verificar ACL/propietario y leer configuracion (implicita o explicita) sin permitir redireccion no confiable
$config = $null
$configError = $null
$configUntrusted = $false
$configMissing = $false
try {
    if (Test-Path -LiteralPath $ConfigPath -PathType Leaf) {
        $cfgTrust = Test-ProtectedAlertFile -Path $ConfigPath
        if (-not $cfgTrust.Trusted) {
            $config = $null
            $configUntrusted = $true
            $configError = "Configuracion de alertas no confiable ('$ConfigPath'), ignorada: $($cfgTrust.Problems -join '; ')"
        } else {
            $config = Get-Content -LiteralPath $ConfigPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            if ($null -eq $config) { throw "el archivo esta vacio" }
        }
    } elseif ($configPathExplicit) {
        $config = $null
        $configMissing = $true
        $configError = "No se encontro la configuracion de alertas especificada '$ConfigPath'."
    }
} catch {
    $config = $null
    $configError = "No se pudo leer la configuracion de alertas '$ConfigPath': $($_.Exception.Message)"
}

$candidates = New-Object System.Collections.Generic.List[string]
if ($null -ne $config -and -not [string]::IsNullOrWhiteSpace([string]$config.OutboxDirectory)) {
    # Una ruta invalida (caracteres no permitidos, relativa o raiz) en un JSON valido NO debe suprimir la alerta:
    # se trata como configuracion danada y la alerta se entrega en la bandeja de reserva protegida (codigo 3).
    try {
        $candidates.Add((ConvertTo-AlertOutboxPath -Value ([string]$config.OutboxDirectory)))
    } catch {
        $configError = "OutboxDirectory invalido en la configuracion de alertas '$ConfigPath', configuracion ignorada: $($_.Exception.Message)"
        $config = $null
    }
}
if (-not [string]::IsNullOrWhiteSpace($defaultOutbox) -and (@($candidates | Where-Object { $_.Equals($defaultOutbox, [System.StringComparison]::OrdinalIgnoreCase) }).Count -eq 0)) {
    $candidates.Add($defaultOutbox)
}

# 2. Entrega local SIEMPRE primero en una bandeja verificada (detalle completo)
$stamp = (Get-Date).ToUniversalTime().ToString("yyyyMMddTHHmmssZ")
$alertName = "backup-alert_" + $stamp + "_" + [Guid]::NewGuid().ToString("N").Substring(0, 8) + ".txt"
$body = @(
    "ASUNTO: $Subject",
    "FECHA_UTC: $TimestampUtc",
    "INSTANCIA: $ServerInstance",
    "BASE: $DatabaseName",
    "EQUIPO: $env:COMPUTERNAME",
    "",
    $Message
) -join "`r`n"

$alertFile = $null
$outboxErrors = New-Object System.Collections.Generic.List[string]
if ($null -ne $fallbackOutboxError) {
    $outboxErrors.Add($fallbackOutboxError)
    Write-Warning $fallbackOutboxError
}
foreach ($candidate in $candidates) {
    try {
        if (-not (Test-Path -LiteralPath $candidate -PathType Container)) {
            $parentToHarden = if ((-not $fallbackOutboxExplicit) -and (-not [string]::IsNullOrWhiteSpace($defaultOutbox)) -and $candidate.Equals($defaultOutbox, [System.StringComparison]::OrdinalIgnoreCase)) { $defaultParent } else { "" }
            New-ProtectedAlertOutbox -Path $candidate -TaskSidToGrant $taskSidToGrant -UseSystemOwner $currentIsSystem -DefaultParentToHarden $parentToHarden
        }
        $obTrust = Test-ProtectedAlertOutbox -Path $candidate -AllowedWriters $allowedOutboxWriters -TaskCheckSids $taskCheckSids
        if (-not $obTrust.Trusted) {
            $msg = "Bandeja de alertas no confiable ('$candidate'): $($obTrust.Problems -join '; ')"
            $outboxErrors.Add($msg)
            Write-Warning $msg
            continue
        }
        $path = Join-Path $candidate $alertName
        Set-Content -LiteralPath $path -Value $body -Encoding UTF8
        $alertFile = $path
        break
    } catch {
        $msg = "No se pudo usar la bandeja '$candidate': $($_.Exception.Message)"
        $outboxErrors.Add($msg)
        Write-Warning $msg
    }
}
if ($null -eq $alertFile) {
    Write-Host "BACKUP_ALERT_OUTBOX=UNTRUSTED"
    Write-Error "No se pudo entregar la alerta en ninguna bandeja local protegida: $($outboxErrors -join '; ')" -ErrorAction Continue
    exit 4
}
Write-Host "BACKUP_ALERT_FILE=$alertFile"

if ($null -ne $taskAccountError) {
    Add-Content -LiteralPath $alertFile -Value "`r`nCUENTA_TAREA=ERROR: $taskAccountError" -Encoding UTF8
    Write-Warning $taskAccountError
    Write-Host "BACKUP_ALERT_TASK_ACCOUNT=INVALID"
    if ($null -eq $configError) { exit 3 }
}

if ($null -ne $configError) {
    Add-Content -LiteralPath $alertFile -Value "`r`nCONFIG_ALERTA=ERROR: $configError" -Encoding UTF8
    Write-Warning $configError
    Write-Host $(if ($configUntrusted) { "BACKUP_ALERT_CONFIG=UNTRUSTED" } elseif ($configMissing) { "BACKUP_ALERT_CONFIG=MISSING" } else { "BACKUP_ALERT_CONFIG=INVALID" })
    exit 3
}

$hadOutboxFallback = ($outboxErrors.Count -gt 0)
if ($hadOutboxFallback) {
    $fallbackDetail = $outboxErrors -join "; "
    Add-Content -LiteralPath $alertFile -Value "`r`nBANDEJA_ALERTA=ERROR: $fallbackDetail" -Encoding UTF8
    Write-Warning $fallbackDetail
    Write-Host "BACKUP_ALERT_OUTBOX=FALLBACK"
}

# 3. Correo opcional, resumido, estado real de retencion y solo con TLS si hay autenticacion
$smtp = if ($null -ne $config) { $config.Smtp } else { $null }
if (($null -eq $smtp) -or ([string]::IsNullOrWhiteSpace([string]$smtp.Server) -and [string]::IsNullOrWhiteSpace([string]$smtp.PickupDirectory))) {
    Write-Host "BACKUP_ALERT_MAIL=NOT_CONFIGURED (solo bandeja local y Visor de eventos)"
    if ($hadOutboxFallback) { exit 3 }
    exit 0
}

$useSsl = ($smtp.UseSsl -eq $true)
$hasAuth = -not [string]::IsNullOrWhiteSpace([string]$smtp.SmtpAuthFile)
if ($hasAuth -and -not $useSsl) {
    $reason = "SmtpAuthFile requiere UseSsl=true; no se envian credenciales SMTP sin TLS"
    Add-Content -LiteralPath $alertFile -Value "`r`nENVIO_CORREO=RECHAZADO: $reason" -Encoding UTF8
    Write-Warning "Configuracion SMTP rechazada: $reason"
    Write-Host "BACKUP_ALERT_MAIL=REJECTED"
    exit 2
}
if ($hasAuth -and (Test-Path -LiteralPath ([string]$smtp.SmtpAuthFile) -PathType Leaf)) {
    $authTrust = Test-ProtectedAlertFile -Path ([string]$smtp.SmtpAuthFile)
    if (-not $authTrust.Trusted) {
        $reason = "SmtpAuthFile no es confiable: $($authTrust.Problems -join '; ')"
        Add-Content -LiteralPath $alertFile -Value "`r`nENVIO_CORREO=RECHAZADO: $reason" -Encoding UTF8
        Write-Warning "Configuracion SMTP rechazada: $reason"
        Write-Host "BACKUP_ALERT_MAIL=REJECTED"
        exit 2
    }
}

# Resumen sin detalle tecnico, cuentas, identidades ni rutas; refleja el estado real de retencion
$retentionSummaryLine = Get-SummaryRetentionLine -State $RetentionState -DetailMessage $Message
$summarySubject = "[ALERTA RESPALDO] Fallo en el respaldo programado del gimnasio"
$summaryBody = @(
    "Se produjo un fallo en el respaldo programado de la base de datos del gimnasio.",
    "Fecha (UTC): $TimestampUtc",
    "Referencia de la alerta local: $alertName",
    "",
    $retentionSummaryLine,
    "Revise en el equipo de respaldo la bandeja local de alertas y el Visor de eventos",
    "(Application, origen GymSystemBackup, evento 1001) para ver el detalle completo."
) -join "`r`n"

$mail = $null
$client = $null
try {
    $mail = New-Object System.Net.Mail.MailMessage
    $mail.From = New-Object System.Net.Mail.MailAddress([string]$smtp.From)
    foreach ($to in @($smtp.To)) { $mail.To.Add([string]$to) }
    $mail.Subject = $summarySubject
    $mail.SubjectEncoding = [System.Text.Encoding]::ASCII
    $mail.Body = $summaryBody
    $mail.BodyEncoding = [System.Text.Encoding]::ASCII
    $mail.BodyTransferEncoding = [System.Net.Mime.TransferEncoding]::SevenBit

    $client = New-BackupAlertSmtpClient -SmtpConfig $smtp
    $client.Send($mail)
    Write-Host "BACKUP_ALERT_MAIL=SENT ($(@($smtp.To).Count) destinatario(s))"
    if ($hadOutboxFallback) { exit 3 }
    exit 0
} catch {
    $errMsg = $_.Exception.Message
    if ($errMsg -match '^SMTP_REJECTED:\s*(.+)$') {
        $reason = $Matches[1]
        Add-Content -LiteralPath $alertFile -Value "`r`nENVIO_CORREO=RECHAZADO: $reason" -Encoding UTF8
        Write-Warning "Configuracion SMTP rechazada: $reason"
        Write-Host "BACKUP_ALERT_MAIL=REJECTED"
    } else {
        Add-Content -LiteralPath $alertFile -Value "`r`nENVIO_CORREO=FALLO: $errMsg" -Encoding UTF8
        Write-Warning "No se pudo enviar el correo de alerta: $errMsg"
        Write-Host "BACKUP_ALERT_MAIL=FAILED"
    }
    exit 2
} finally {
    if ($null -ne $mail) { $mail.Dispose() }
    if ($null -ne $client) { $client.Dispose() }
}
