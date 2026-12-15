<#
.SYNOPSIS
    Notificador de fallo de respaldo para el responsable del gimnasio (invocado por Backup-Database.ps1 -AlertScriptPath).
.DESCRIPTION
    Recibe los parametros que Backup-Database.ps1 entrega ante un fallo real (-Subject, -Message, -ServerInstance,
    -DatabaseName, -TimestampUtc y, opcionalmente, -ConfigPath) y:
      1. Escribe SIEMPRE un archivo de alerta en la bandeja local (OutboxDirectory), que el responsable revisa o que un
         agente de monitoreo puede recoger. Por defecto: %ProgramData%\GymSystem\BackupAlerts.
      2. Si la configuracion define un bloque Smtp, envia ademas un correo al responsable.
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
    Nunca se guardan contrasenas en el repositorio ni en el JSON.
    Si el envio de correo falla, la alerta en bandeja y el evento 1001 del Visor de eventos ya quedaron registrados,
    y el script termina con codigo 2 para que el fallo de notificacion tambien quede visible.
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
if ([string]::IsNullOrWhiteSpace($ConfigPath)) { $ConfigPath = $env:GYM_BACKUP_ALERT_CONFIG }
if ([string]::IsNullOrWhiteSpace($ConfigPath)) { $ConfigPath = Join-Path $programData "GymSystem\backup-alert.json" }

$config = $null
if (Test-Path -LiteralPath $ConfigPath -PathType Leaf) {
    $config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
}

$outbox = if ($null -ne $config -and -not [string]::IsNullOrWhiteSpace($config.OutboxDirectory)) {
    [string]$config.OutboxDirectory
} else {
    Join-Path $programData "GymSystem\BackupAlerts"
}

if (-not (Test-Path -LiteralPath $outbox -PathType Container)) {
    New-Item -ItemType Directory -Path $outbox -Force | Out-Null
}

$stamp = (Get-Date).ToUniversalTime().ToString("yyyyMMddTHHmmssZ")
$alertFile = Join-Path $outbox ("backup-alert_" + $stamp + "_" + [Guid]::NewGuid().ToString("N").Substring(0, 8) + ".txt")
$body = @(
    "ASUNTO: $Subject",
    "FECHA_UTC: $TimestampUtc",
    "INSTANCIA: $ServerInstance",
    "BASE: $DatabaseName",
    "EQUIPO: $env:COMPUTERNAME",
    "",
    $Message
) -join "`r`n"
Set-Content -LiteralPath $alertFile -Value $body -Encoding UTF8
Write-Host "BACKUP_ALERT_FILE=$alertFile"

$smtp = if ($null -ne $config) { $config.Smtp } else { $null }
if ($null -ne $smtp -and -not [string]::IsNullOrWhiteSpace($smtp.Server) -and $null -ne $smtp.To) {
    try {
        $mailArgs = @{
            SmtpServer = [string]$smtp.Server
            From       = [string]$smtp.From
            To         = @($smtp.To | ForEach-Object { [string]$_ })
            Subject    = $Subject
            Body       = $body
            Encoding   = [System.Text.Encoding]::UTF8
        }
        if ($smtp.Port) { $mailArgs.Port = [int]$smtp.Port }
        if ($smtp.UseSsl) { $mailArgs.UseSsl = $true }
        if (-not [string]::IsNullOrWhiteSpace($smtp.SmtpAuthFile)) {
            $mailArgs['Credential'] = Import-Clixml -LiteralPath ([string]$smtp.SmtpAuthFile)
        }
        Send-MailMessage @mailArgs
        Write-Host "BACKUP_ALERT_MAIL=SENT ($(@($smtp.To) -join ', '))"
    } catch {
        Add-Content -LiteralPath $alertFile -Value "`r`nENVIO_CORREO=FALLO: $($_.Exception.Message)" -Encoding UTF8
        Write-Warning "No se pudo enviar el correo de alerta: $($_.Exception.Message)"
        exit 2
    }
} else {
    Write-Host "BACKUP_ALERT_MAIL=NOT_CONFIGURED (solo bandeja local y Visor de eventos)"
}
