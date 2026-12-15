<#
.SYNOPSIS
    Notificador de fallo de respaldo para el responsable del gimnasio (invocado por Backup-Database.ps1 -AlertScriptPath).
.DESCRIPTION
    Recibe los parametros que Backup-Database.ps1 entrega ante un fallo real (-Subject, -Message, -ServerInstance,
    -DatabaseName, -TimestampUtc y, opcionalmente, -ConfigPath) y:
      1. Escribe SIEMPRE, antes que nada, un archivo de alerta con el detalle completo en la bandeja local
         (OutboxDirectory de la configuracion o, si la configuracion falta o esta danada, %ProgramData%\GymSystem\BackupAlerts).
         Un error al leer la configuracion se anota en esa misma alerta como fallo adicional (codigo de salida 3),
         sin impedir la entrega local.
      2. Si la configuracion define un bloque Smtp, envia ademas un correo RESUMIDO: sin el detalle tecnico, sin nombres
         de cuentas o identidades y sin rutas. El detalle completo queda solo en la bandeja local y en el evento 1001.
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
    Si hay SmtpAuthFile, UseSsl debe ser true: la configuracion se rechaza y no se envia nada sin TLS.
    PickupDirectory (opcional) deposita el correo como .eml en una carpeta de recogida en lugar de enviarlo por red
    (relay local o pruebas).
    Codigos de salida: 0 = entregado; 2 = fallo o rechazo del envio de correo; 3 = configuracion ilegible.
    En todos los casos la alerta local ya quedo escrita.
#>
[CmdletBinding()]
param(
    [string]$Subject = "[ALERTA RESPALDO] Fallo en respaldo",
    [string]$Message = "",
    [string]$ServerInstance = "",
    [string]$DatabaseName = "",
    [string]$TimestampUtc = "",
    [string]$ConfigPath = ""
)

$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($TimestampUtc)) {
    $TimestampUtc = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
}

$programData = if ([string]::IsNullOrWhiteSpace($env:ProgramData)) { "C:\ProgramData" } else { $env:ProgramData }
$defaultOutbox = Join-Path $programData "GymSystem\BackupAlerts"
if ([string]::IsNullOrWhiteSpace($ConfigPath)) { $ConfigPath = $env:GYM_BACKUP_ALERT_CONFIG }
if ([string]::IsNullOrWhiteSpace($ConfigPath)) { $ConfigPath = Join-Path $programData "GymSystem\backup-alert.json" }

# 1. Leer configuracion sin permitir que un error impida la entrega local
$config = $null
$configError = $null
try {
    if (Test-Path -LiteralPath $ConfigPath -PathType Leaf) {
        $config = Get-Content -LiteralPath $ConfigPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $config) { throw "el archivo esta vacio" }
    }
} catch {
    $config = $null
    $configError = "No se pudo leer la configuracion de alertas '$ConfigPath': $($_.Exception.Message)"
}

$outbox = $defaultOutbox
if ($null -ne $config -and -not [string]::IsNullOrWhiteSpace([string]$config.OutboxDirectory)) {
    $outbox = [string]$config.OutboxDirectory
}

# 2. Entrega local SIEMPRE primero (detalle completo)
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
foreach ($candidate in @($outbox, $defaultOutbox) | Select-Object -Unique) {
    try {
        if (-not (Test-Path -LiteralPath $candidate -PathType Container)) {
            New-Item -ItemType Directory -Path $candidate -Force | Out-Null
        }
        $path = Join-Path $candidate $alertName
        Set-Content -LiteralPath $path -Value $body -Encoding UTF8
        $alertFile = $path
        break
    } catch {
        Write-Warning "No se pudo escribir la alerta en '$candidate': $($_.Exception.Message)"
    }
}
if ($null -eq $alertFile) {
    Write-Error "No se pudo entregar la alerta en ninguna bandeja local."
    exit 4
}
Write-Host "BACKUP_ALERT_FILE=$alertFile"

if ($null -ne $configError) {
    Add-Content -LiteralPath $alertFile -Value "`r`nCONFIG_ALERTA=ERROR: $configError" -Encoding UTF8
    Write-Warning $configError
    Write-Host "BACKUP_ALERT_CONFIG=INVALID"
    exit 3
}

# 3. Correo opcional, resumido y solo con TLS si hay autenticacion
$smtp = if ($null -ne $config) { $config.Smtp } else { $null }
if (($null -eq $smtp) -or ([string]::IsNullOrWhiteSpace([string]$smtp.Server) -and [string]::IsNullOrWhiteSpace([string]$smtp.PickupDirectory))) {
    Write-Host "BACKUP_ALERT_MAIL=NOT_CONFIGURED (solo bandeja local y Visor de eventos)"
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

# Resumen sin detalle tecnico, cuentas, identidades ni rutas
$summarySubject = "[ALERTA RESPALDO] Fallo en el respaldo programado del gimnasio"
$summaryBody = @(
    "Se produjo un fallo en el respaldo programado de la base de datos del gimnasio.",
    "Fecha (UTC): $TimestampUtc",
    "Referencia de la alerta local: $alertName",
    "",
    "Las copias anteriores no se eliminaron. Revise en el equipo de respaldo la bandeja local de alertas",
    "y el Visor de eventos (Application, origen GymSystemBackup, evento 1001) para ver el detalle completo."
) -join "`r`n"

try {
    $mail = New-Object System.Net.Mail.MailMessage
    $mail.From = New-Object System.Net.Mail.MailAddress([string]$smtp.From)
    foreach ($to in @($smtp.To)) { $mail.To.Add([string]$to) }
    $mail.Subject = $summarySubject
    $mail.SubjectEncoding = [System.Text.Encoding]::ASCII
    $mail.Body = $summaryBody
    $mail.BodyEncoding = [System.Text.Encoding]::ASCII
    $mail.BodyTransferEncoding = [System.Net.Mime.TransferEncoding]::SevenBit

    $client = New-Object System.Net.Mail.SmtpClient
    if (-not [string]::IsNullOrWhiteSpace([string]$smtp.PickupDirectory)) {
        if (-not (Test-Path -LiteralPath ([string]$smtp.PickupDirectory) -PathType Container)) {
            New-Item -ItemType Directory -Path ([string]$smtp.PickupDirectory) -Force | Out-Null
        }
        $client.DeliveryMethod = [System.Net.Mail.SmtpDeliveryMethod]::SpecifiedPickupDirectory
        $client.PickupDirectoryLocation = [string]$smtp.PickupDirectory
    } else {
        $client.Host = [string]$smtp.Server
        if ($smtp.Port) { $client.Port = [int]$smtp.Port }
        $client.EnableSsl = $useSsl
        $client.Timeout = 30000
        if ($hasAuth) {
            $imported = Import-Clixml -LiteralPath ([string]$smtp.SmtpAuthFile)
            $client.set_Credentials($imported.GetNetworkCredential())
        }
    }
    $client.Send($mail)
    $mail.Dispose()
    Write-Host "BACKUP_ALERT_MAIL=SENT ($(@($smtp.To).Count) destinatario(s))"
    exit 0
} catch {
    Add-Content -LiteralPath $alertFile -Value "`r`nENVIO_CORREO=FALLO: $($_.Exception.Message)" -Encoding UTF8
    Write-Warning "No se pudo enviar el correo de alerta: $($_.Exception.Message)"
    Write-Host "BACKUP_ALERT_MAIL=FAILED"
    exit 2
}
