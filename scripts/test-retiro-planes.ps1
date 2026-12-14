[CmdletBinding()]
param(
    [string]$RepoRoot,
    [string]$SqlServerInstance,
    [string]$SqlUser,
    [string]$SqlPassword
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

Write-Host "====================================================" -ForegroundColor Cyan
Write-Host " Running Issue #2 Checks: Retiro de Planes sin Perdida" -ForegroundColor Cyan
Write-Host " Repository Root: $RepoRoot" -ForegroundColor Cyan
Write-Host "====================================================" -ForegroundColor Cyan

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
# Test 1: SQL Schema & Migration Integrity (UTF-8, NO ACTION, soft-retire)
# ---------------------------------------------------------
Write-Host "`n--- Test 1: Esquema SQL y Migracion 001 ---" -ForegroundColor Yellow

$schemaPath = Join-Path $RepoRoot "database\SistemaGimnasio.sql"
$migrationPath = Join-Path $RepoRoot "database\migrations\001_retiro_planes.sql"

foreach ($fileInfo in @(
    @{ Label = "database/SistemaGimnasio.sql"; Path = $schemaPath },
    @{ Label = "database/migrations/001_retiro_planes.sql"; Path = $migrationPath }
)) {
    $exists = Test-Path -LiteralPath $fileInfo.Path
    Assert-Check "Exists ($($fileInfo.Label))" $exists $(if ($exists) { "Archivo encontrado" } else { "Archivo faltante" })
    if ($exists) {
        $bytes = [System.IO.File]::ReadAllBytes($fileInfo.Path)
        $hasNul = $bytes -contains 0
        Assert-Check "No NUL bytes ($($fileInfo.Label))" (-not $hasNul) $(if (-not $hasNul) { "Sin bytes NUL" } else { "Contiene bytes NUL" })
        $utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
        $utf8Ok = $true
        try { [void]$utf8Strict.GetString($bytes) } catch { $utf8Ok = $false }
        Assert-Check "Strict UTF-8 ($($fileInfo.Label))" $utf8Ok $(if ($utf8Ok) { "UTF-8 valido" } else { "Secuencias UTF-8 invalidas" })
    }
}

$schemaText = Get-Content -LiteralPath $schemaPath -Raw
$migrationText = Get-Content -LiteralPath $migrationPath -Raw

Assert-Check "No ON DELETE CASCADE in SistemaGimnasio.sql" (-not ($schemaText -match 'ON\s+DELETE\s+CASCADE')) `
    "FK_Pago_Membresia no usa ON DELETE CASCADE"

Assert-Check "FK_Pago_Membresia uses ON DELETE NO ACTION" ($schemaText -match 'FK_Pago_Membresia[\s\S]*?ON\s+DELETE\s+NO\s+ACTION') `
    "FK_Pago_Membresia declara ON DELETE NO ACTION"

Assert-Check "Membresias defines activa & fechaRetiro" (($schemaText -match '\bactiva\s+BIT\s+NOT\s+NULL') -and ($schemaText -match '\bfechaRetiro\s+DATETIME\s+NULL')) `
    "Columnas activa y fechaRetiro definidas en dbo.Membresias"

Assert-Check "Migration 001 is transactional with XACT_ABORT and ROLLBACK" (($migrationText -match 'SET\s+XACT_ABORT\s+ON') -and ($migrationText -match 'BEGIN\s+TRANSACTION') -and ($migrationText -match 'ROLLBACK\s+TRANSACTION')) `
    "Migracion 001 envuelta en transaccion atomica con XACT_ABORT y ROLLBACK"

# ---------------------------------------------------------
# Test 2: Core Data Layer (No physical delete, active filtering)
# ---------------------------------------------------------
Write-Host "`n--- Test 2: Capa Gym_System.Core ---" -ForegroundColor Yellow

$membresiasConexionPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Membresias_conexion.cs"
$membresiasAgregarPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Membresias_agregar.cs"
$miembrosConexionPath = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Miembros_Conexion.cs"

$membresiasConexionText = Get-Content -LiteralPath $membresiasConexionPath -Raw
$miembrosConexionText = Get-Content -LiteralPath $miembrosConexionPath -Raw

Assert-Check "No DELETE FROM Membresias in Membresias_conexion" (-not ($membresiasConexionText -match 'DELETE\s+FROM\s+(dbo\.)?Membresias')) `
    "Sin borrado fisico de membresias en Membresias_conexion.cs"

Assert-Check "No member disassociation in Membresias_conexion" (-not ($membresiasConexionText -match 'UPDATE\s+(dbo\.)?Miembros\s+SET\s+idMembresia\s*=\s*NULL')) `
    "Membresias_conexion.cs ya no desasocia socios al retirar un plan"

Assert-Check "RetirarMembresia is transactional with UPDLOCK" (($membresiasConexionText -match 'public\s+bool\s+RetirarMembresia\s*\(\s*long') -and ($membresiasConexionText -match 'BeginTransaction') -and ($membresiasConexionText -match 'UPDLOCK,\s*ROWLOCK') -and ($membresiasConexionText -match 'SET\s+activa\s*=\s*0')) `
    "RetirarMembresia actualiza activa=0 dentro de transaccion con UPDLOCK, ROWLOCK"

Assert-Check "ObtenerMembresiasActivas filters activa = 1" ($membresiasConexionText -match 'ObtenerMembresiasActivas[\s\S]*?WHERE\s+activa\s*=\s*1') `
    "ObtenerMembresiasActivas filtra exclusivamente planes activos"

Assert-Check "RegistrarPago rejects retired plans" ($miembrosConexionText -match 'FROM\s+Membresias[\s\S]*?WHERE\s+Id\s*=\s*@IdMembresia\s+AND\s+activa\s*=\s*1') `
    "RegistrarPago valida activa = 1 en la membresia dentro de la transaccion"

Assert-Check "No MessageBox or WinForms in Membresias_conexion" ((-not ($membresiasConexionText -match '\bMessageBox\b')) -and (-not ($membresiasConexionText -match 'System\.Windows\.Forms'))) `
    "Membresias_conexion permanece desacoplado de UI"

# ---------------------------------------------------------
# Test 3: UI Views (Explicit retire action + active billing filter)
# ---------------------------------------------------------
Write-Host "`n--- Test 3: Vistas MembresiasWindow y PagoButWindow ---" -ForegroundColor Yellow

$membresiasXamlPath = Join-Path $RepoRoot "Sistema_Gimnasio\MembresiasWindow.xaml"
$membresiasCsPath = Join-Path $RepoRoot "Sistema_Gimnasio\MembresiasWindow.xaml.cs"
$pagoButCsPath = Join-Path $RepoRoot "Sistema_Gimnasio\PagoButWindow.xaml.cs"

$membresiasXaml = Get-Content -LiteralPath $membresiasXamlPath -Raw
$membresiasCs = Get-Content -LiteralPath $membresiasCsPath -Raw
$pagoButCs = Get-Content -LiteralPath $pagoButCsPath -Raw

Assert-Check "MembresiasWindow replaces TrashCan with explicit Retirar action" ((-not ($membresiasXaml -match 'TrashCanOutline')) -and ($membresiasXaml -match 'Text="Retirar"') -and ($membresiasXaml -match 'Header="Estado"')) `
    "MembresiasWindow presenta accion explicita Retirar y columna Estado"

Assert-Check "MembresiasWindow informs about active members before retiring" (($membresiasCs -match 'ContarSociosVigentesPorMembresia') -and ($membresiasCs -match 'ConstruirMensajeConfirmacionRetiro') -and ($membresiasCs -match 'RetirarMembresia')) `
    "MembresiasWindow consulta socios vigentes e informa antes de retirar"

Assert-Check "PagoButWindow loads active plans only" ($pagoButCs -match 'ObtenerMembresiasActivas\s*\(') `
    "PagoButWindow usa ObtenerMembresiasActivas() para nuevos cobros"

# ---------------------------------------------------------
# Test 4: Seam Unit Tests via Roslyn csc.exe (when available on Windows)
# ---------------------------------------------------------
Write-Host "`n--- Test 4: Seam de pruebas unitarias (Mensaje de retiro y DTO) ---" -ForegroundColor Yellow

$cscCandidates = @(
    "${env:ProgramFiles}\Microsoft Visual Studio\18\Community\MSBuild\Current\Bin\Roslyn\csc.exe",
    "${env:ProgramFiles(x86)}\Microsoft Visual Studio\18\BuildTools\MSBuild\Current\Bin\Roslyn\csc.exe",
    "${env:ProgramFiles}\Microsoft Visual Studio\2022\Community\MSBuild\Current\Bin\Roslyn\csc.exe",
    "${env:ProgramFiles(x86)}\Microsoft Visual Studio\2022\BuildTools\MSBuild\Current\Bin\Roslyn\csc.exe"
)
$cscExe = $cscCandidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1

if ($cscExe) {
    $tempDll = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), "Membresias_SeamTest_$([System.Guid]::NewGuid().ToString('N')).dll")
    try {
        $seguridadDir = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core\Seguridad"
        $segFiles = @()
        if (Test-Path -LiteralPath $seguridadDir) {
            $segFiles = Get-ChildItem -LiteralPath $seguridadDir -Filter "*.cs" -File | ForEach-Object { $_.FullName }
        }
        $cscArgs = @("/nologo", "/target:library", "/r:System.Data.dll", "/r:System.Configuration.dll", "/r:System.Xml.dll", "/r:System.Core.dll", "/out:$tempDll", "$membresiasAgregarPath", "$membresiasConexionPath") + $segFiles
        $compileOut = & $cscExe @cscArgs 2>&1
        if (Test-Path -LiteralPath $tempDll) {
            $bytes = [System.IO.File]::ReadAllBytes($tempDll)
            Remove-Item -LiteralPath $tempDll -Force -ErrorAction SilentlyContinue
            $asm = [System.Reflection.Assembly]::Load($bytes)

            $dtoType = $asm.GetType("Gym_System.Core.Membresias_agregar")
            $dtoActivo = [Activator]::CreateInstance($dtoType, @([long]1, "Mensual", 1, [decimal]500, "Meses"))
            $dtoRetirado = [Activator]::CreateInstance($dtoType, @([long]2, "Promo", 1, [decimal]300, "Meses", $false, [Nullable[DateTime]]::new([DateTime]::new(2026, 6, 1))))
            $dtoOk = ($dtoActivo.Activa -eq $true -and $dtoActivo.Estado -eq "Activa" -and $dtoRetirado.Activa -eq $false -and $dtoRetirado.Estado -eq "Retirada")
            Assert-Check "Membresias_agregar DTO Activa/Retirada state" $dtoOk "Estado DTO calculado correctamente"

            $connType = $asm.GetType("Gym_System.Data.Membresias_conexion")
            $msgMethod = $connType.GetMethod("ConstruirMensajeConfirmacionRetiro")
            $msgConSocios = $msgMethod.Invoke($null, @("Plan Mensual", 5))
            $msgSinSocios = $msgMethod.Invoke($null, @("Plan Basico", 0))

            $msgOk = ($msgConSocios -match 'Plan Mensual') -and ($msgConSocios -match '5') -and ($msgConSocios -match 'cobros nuevos') -and ($msgConSocios -match 'pagos') -and
                     ($msgSinSocios -match 'Plan Basico') -and ($msgSinSocios -match 'No hay socios vigentes')
            Assert-Check "ConstruirMensajeConfirmacionRetiro seam test" $msgOk "Mensaje de confirmacion informa cobros nuevos, pagos y socios vigentes"
        } else {
            Assert-Check "Roslyn compilation of Membresias seam" $false "Error compilando: $($compileOut -join '; ')"
        }
    } catch {
        Assert-Check "Roslyn seam test execution" $false $_.Exception.Message
    }
} else {
    Write-Host "[SKIP] Roslyn csc.exe no encontrado en esta maquina; omitiendo compilacion de seam C#." -ForegroundColor Yellow
}

# ---------------------------------------------------------
# Test 5: Optional live SQL Server verification via sqlcmd
# ---------------------------------------------------------
if (-not [string]::IsNullOrWhiteSpace($SqlServerInstance)) {
    Write-Host "`n--- Test 5: Ejecucion SQL Server aislada via sqlcmd ---" -ForegroundColor Yellow
    $sqlcmd = Get-Command sqlcmd -ErrorAction SilentlyContinue
    if ($null -eq $sqlcmd) {
        Assert-Check "sqlcmd available for SQL Server verification" $false "sqlcmd no encontrado en PATH"
    } else {
        $verifySql = Join-Path $RepoRoot "scripts\verify-retiro-planes.sql"
        Push-Location $RepoRoot
        try {
            $argsList = @("-S", $SqlServerInstance, "-b", "-i", $verifySql)
            if (-not [string]::IsNullOrWhiteSpace($SqlUser)) {
                $argsList += @("-U", $SqlUser, "-P", $SqlPassword, "-C")
            } else {
                $argsList += @("-E")
            }
            $sqlOutput = & $sqlcmd.Source @argsList 2>&1
            $sqlExit = $LASTEXITCODE
            $sqlOutput | ForEach-Object { Write-Host $_ }
            Assert-Check "SQL Server live verification (verify-retiro-planes.sql)" ($sqlExit -eq 0) $(if ($sqlExit -eq 0) { "Todos los escenarios SQL Server pasaron" } else { "sqlcmd salio con codigo $sqlExit" })
        } finally {
            Pop-Location
        }
    }
}

Write-Host "`n====================================================" -ForegroundColor Cyan
if ($failedChecks -eq 0) {
    Write-Host " Issue #2 Validation: ALL CHECKS PASSED (0 failures)" -ForegroundColor Green
    Write-Host "====================================================" -ForegroundColor Cyan
    exit 0
} else {
    Write-Host " Issue #2 Validation: $failedChecks CHECK(S) FAILED" -ForegroundColor Red
    Write-Host "====================================================" -ForegroundColor Cyan
    exit 1
}
