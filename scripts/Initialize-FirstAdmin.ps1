<#
.SYNOPSIS
    Da de alta de forma interactiva la primera cuenta de administrador ('admin') en dbo.Operadores.
.DESCRIPTION
    No existe ningún administrador ni contraseña por defecto en el repositorio.
    Este script solicita la credencial de forma interactiva (Read-Host -AsSecureString),
    deriva el hash PBKDF2-HMAC-SHA256 con sal aleatoria (600,000 iteraciones, OWASP) y registra
    la cuenta en SQL Server dentro de una transacción junto con su evento de auditoría.
    Nunca imprime ni guarda contraseñas en archivos ni en Git.
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts/Initialize-FirstAdmin.ps1 -ServerInstance ".\SQLEXPRESS01" -Usuario "admin" -NombreCompleto "Responsable del Gimnasio"
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts/Initialize-FirstAdmin.ps1 -ServerInstance ".\SQLEXPRESS01" -Usuario "admin" -NombreCompleto "Responsable del Gimnasio" -WhatIf
#>

[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(Mandatory = $false)]
    [string]$ServerInstance = ".\SQLEXPRESS01",

    [Parameter(Mandatory = $false)]
    [string]$DatabaseName = "SistemaGimnasio",

    [Parameter(Mandatory = $false)]
    [string]$Usuario,

    [Parameter(Mandatory = $false)]
    [string]$NombreCompleto,

    [Parameter(Mandatory = $false)]
    [switch]$AllowAdditionalAdmin
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Convert-SecureStringToPlain {
    param([System.Security.SecureString]$Secure)
    if ($null -eq $Secure) { return "" }
    $ptr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($Secure)
    try {
        return [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr)
    } finally {
        if ($ptr -ne [IntPtr]::Zero) {
            [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr)
        }
    }
}

function New-Pbkdf2Sha256Hash {
    param(
        [string]$ValorPlano,
        [int]$Iteraciones = 600000
    )

    $salBytes = New-Object byte[] 32
    $rng = New-Object System.Security.Cryptography.RNGCryptoServiceProvider
    try {
        $rng.GetBytes($salBytes)
    } finally {
        $rng.Dispose()
    }

    $pbkdf2 = New-Object System.Security.Cryptography.Rfc2898DeriveBytes(
        $ValorPlano,
        $salBytes,
        $Iteraciones,
        [System.Security.Cryptography.HashAlgorithmName]::SHA256
    )
    try {
        $hashBytes = $pbkdf2.GetBytes(32)
    } finally {
        $pbkdf2.Dispose()
    }

    $resultado = [PSCustomObject]@{
        HashBase64  = [Convert]::ToBase64String($hashBytes)
        SalBase64   = [Convert]::ToBase64String($salBytes)
        Iteraciones = $Iteraciones
        Algoritmo   = "PBKDF2-SHA256"
    }

    [Array]::Clear($hashBytes, 0, $hashBytes.Length)
    [Array]::Clear($salBytes, 0, $salBytes.Length)

    return $resultado
}

if ([string]::IsNullOrWhiteSpace($Usuario)) {
    $Usuario = Read-Host "Usuario del administrador inicial (3-50 caracteres, ej. admin)"
}
$usuarioNorm = $Usuario.Trim().ToLowerInvariant()
if ($usuarioNorm -notmatch '^[a-z0-9._-]{3,50}$') {
    Write-Error "Usuario inválido. Usa entre 3 y 50 caracteres (letras minúsculas, números, '.', '_' o '-')."
    exit 1
}

if ([string]::IsNullOrWhiteSpace($NombreCompleto)) {
    $NombreCompleto = Read-Host "Nombre completo del administrador"
}
$nombreLimpio = $NombreCompleto.Trim()
if ($nombreLimpio.Length -lt 2 -or $nombreLimpio.Length -gt 120) {
    Write-Error "El nombre completo debe tener entre 2 y 120 caracteres."
    exit 1
}

if ($WhatIfPreference) {
    if ($PSCmdlet.ShouldProcess("$ServerInstance/$DatabaseName", "Dar de alta administrador inicial '$usuarioNorm' en dbo.Operadores")) {
        Write-Host "[WhatIf] Operación simulada."
    }
    exit 0
}

$secClave1 = Read-Host -Prompt "Ingresa la contraseña del administrador (mínimo 8 caracteres)" -AsSecureString
$secClave2 = Read-Host -Prompt "Confirma la contraseña del administrador" -AsSecureString

$clave1 = ""
$clave2 = ""
try {
    $clave1 = Convert-SecureStringToPlain -Secure $secClave1
    $clave2 = Convert-SecureStringToPlain -Secure $secClave2

    if ([string]::IsNullOrWhiteSpace($clave1) -or $clave1.Length -lt 8 -or $clave1.Length -gt 128) {
        Write-Error "La contraseña debe tener entre 8 y 128 caracteres."
        exit 1
    }

    if ($clave1 -cne $clave2) {
        Write-Error "La confirmación no coincide con la contraseña ingresada."
        exit 1
    }

    $hashInfo = New-Pbkdf2Sha256Hash -ValorPlano $clave1 -Iteraciones 600000
} finally {
    $clave1 = ""
    $clave2 = ""
    if ($null -ne $secClave1) { $secClave1.Dispose() }
    if ($null -ne $secClave2) { $secClave2.Dispose() }
}

$builder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
$builder["Data Source"] = $ServerInstance
$builder["Initial Catalog"] = $DatabaseName
$builder["Integrated Security"] = $true
$builder["Connect Timeout"] = 15

$conn = New-Object System.Data.SqlClient.SqlConnection($builder.ConnectionString)
try {
    $conn.Open()

    # Verificar que exista el esquema de migración 002
    $cmdTabla = $conn.CreateCommand()
    $cmdTabla.CommandText = "SELECT CASE WHEN OBJECT_ID(N'dbo.Operadores', N'U') IS NOT NULL AND OBJECT_ID(N'dbo.AuditoriaOperaciones', N'U') IS NOT NULL AND OBJECT_ID(N'dbo.AuditoriaArchivoTrimestral', N'U') IS NOT NULL THEN 1 ELSE 0 END"
    $tablasExisten = [int]$cmdTabla.ExecuteScalar()
    if ($tablasExisten -ne 1) {
        Write-Error "Las tablas dbo.Operadores, dbo.AuditoriaOperaciones o dbo.AuditoriaArchivoTrimestral no existen en [$DatabaseName]. Aplica primero database/migrations/002_operadores_auditoria.sql."
        exit 1
    }

    if (-not $AllowAdditionalAdmin) {
        $cmdAdmins = $conn.CreateCommand()
        $cmdAdmins.CommandText = "SELECT COUNT(*) FROM dbo.Operadores WHERE rol = N'admin' AND activo = 1"
        $adminsActivos = [int]$cmdAdmins.ExecuteScalar()
        if ($adminsActivos -gt 0) {
            Write-Error "Ya existe al menos un administrador activo en [$DatabaseName]. Gestiona nuevas cuentas desde la ventana de Usuarios o usa -AllowAdditionalAdmin si es una recuperación autorizada."
            exit 1
        }
    }

    if (-not $PSCmdlet.ShouldProcess("$ServerInstance/$DatabaseName", "Crear administrador inicial '$usuarioNorm'")) {
        exit 0
    }

    $tx = $conn.BeginTransaction()
    try {
        $ahoraUtc = [DateTime]::UtcNow
        $trimestre = "{0:0000}-Q{1}" -f $ahoraUtc.Year, ([int][Math]::Floor(($ahoraUtc.Month - 1) / 3) + 1)

        $cmdInsert = $conn.CreateCommand()
        $cmdInsert.Transaction = $tx
        $cmdInsert.CommandText = @"
INSERT INTO dbo.Operadores
(
    usuario,
    nombreCompleto,
    rol,
    claveHash,
    claveSal,
    claveIteraciones,
    claveAlgoritmo,
    activo,
    requiereCambioClave,
    fechaCreacionUtc
)
OUTPUT INSERTED.id
VALUES
(
    @Usuario,
    @NombreCompleto,
    N'admin',
    @ClaveHash,
    @ClaveSal,
    @ClaveIteraciones,
    @ClaveAlgoritmo,
    1,
    0,
    @FechaCreacionUtc
)
"@
        [void]$cmdInsert.Parameters.Add("@Usuario", [System.Data.SqlDbType]::NVarChar, 50)
        $cmdInsert.Parameters["@Usuario"].Value = $usuarioNorm
        [void]$cmdInsert.Parameters.Add("@NombreCompleto", [System.Data.SqlDbType]::NVarChar, 120)
        $cmdInsert.Parameters["@NombreCompleto"].Value = $nombreLimpio
        [void]$cmdInsert.Parameters.Add("@ClaveHash", [System.Data.SqlDbType]::NVarChar, 256)
        $cmdInsert.Parameters["@ClaveHash"].Value = $hashInfo.HashBase64
        [void]$cmdInsert.Parameters.Add("@ClaveSal", [System.Data.SqlDbType]::NVarChar, 128)
        $cmdInsert.Parameters["@ClaveSal"].Value = $hashInfo.SalBase64
        [void]$cmdInsert.Parameters.Add("@ClaveIteraciones", [System.Data.SqlDbType]::Int)
        $cmdInsert.Parameters["@ClaveIteraciones"].Value = $hashInfo.Iteraciones
        [void]$cmdInsert.Parameters.Add("@ClaveAlgoritmo", [System.Data.SqlDbType]::NVarChar, 40)
        $cmdInsert.Parameters["@ClaveAlgoritmo"].Value = $hashInfo.Algoritmo
        [void]$cmdInsert.Parameters.Add("@FechaCreacionUtc", [System.Data.SqlDbType]::DateTime2)
        $cmdInsert.Parameters["@FechaCreacionUtc"].Value = $ahoraUtc

        $nuevoId = [long]$cmdInsert.ExecuteScalar()

        $cmdAudit = $conn.CreateCommand()
        $cmdAudit.Transaction = $tx
        $cmdAudit.CommandText = @"
INSERT INTO dbo.AuditoriaOperaciones
(
    fechaUtc,
    operadorId,
    operadorUsuario,
    operadorRol,
    categoria,
    operacion,
    entidad,
    entidadId,
    motivo,
    detalle,
    resultado,
    trimestre
)
VALUES
(
    @FechaUtc,
    @OperadorId,
    N'bootstrap',
    N'sistema',
    N'OPERADOR',
    N'OPERADOR_BOOTSTRAP_ADMIN',
    N'Operador',
    @EntidadId,
    N'Alta inicial del primer administrador mediante script interactivo',
    @Detalle,
    N'EXITOSO',
    @Trimestre
)
"@
        [void]$cmdAudit.Parameters.Add("@FechaUtc", [System.Data.SqlDbType]::DateTime2)
        $cmdAudit.Parameters["@FechaUtc"].Value = $ahoraUtc
        [void]$cmdAudit.Parameters.Add("@OperadorId", [System.Data.SqlDbType]::BigInt)
        $cmdAudit.Parameters["@OperadorId"].Value = $nuevoId
        [void]$cmdAudit.Parameters.Add("@EntidadId", [System.Data.SqlDbType]::BigInt)
        $cmdAudit.Parameters["@EntidadId"].Value = $nuevoId
        [void]$cmdAudit.Parameters.Add("@Detalle", [System.Data.SqlDbType]::NVarChar, 500)
        $cmdAudit.Parameters["@Detalle"].Value = "Usuario=$usuarioNorm; Rol=admin"
        [void]$cmdAudit.Parameters.Add("@Trimestre", [System.Data.SqlDbType]::Char, 7)
        $cmdAudit.Parameters["@Trimestre"].Value = $trimestre

        [void]$cmdAudit.ExecuteNonQuery()

        $tx.Commit()
        Write-Host "[OK] Administrador inicial '$usuarioNorm' (ID=$nuevoId) creado correctamente en [$DatabaseName]." -ForegroundColor Green
    } catch {
        try { $tx.Rollback() } catch { }
        throw
    }
} finally {
    if ($conn.State -ne [System.Data.ConnectionState]::Closed) {
        $conn.Close()
    }
    $conn.Dispose()
}
