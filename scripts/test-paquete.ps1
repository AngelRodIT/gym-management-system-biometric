<#
.SYNOPSIS
    Suite de pruebas del paquete versionado, instalación, actualización y reversión (Issue #14).
.DESCRIPTION
    Sección 1 (estática): sintaxis y codificación de los scripts, plantillas de entorno sin secretos (incluida ruta UNC
                         en entorno-red.psd1), documentación unificada (RTE según Windows, bibliotecas de 32 bits), CI y
                         funciones del módulo común (arquitectura PE, fusión y preservación cifrada de configuración,
                         integridad con -Force sobre archivos ocultos, SDK exacto, ACL restringida).
    Sección 2 (paquete):  construye (o recibe) el .zip con scripts/Build-Package.ps1 y valida nombre versionado,
                         SHA-256, manifiesto, arquitectura, dependencias, exclusión del SDK y rechazo de .exe.config
                         con credenciales.
    Sección 3 (SQL):      ensayo completamente aislado en instancias SQL Server LocalDB efímeras de nombre único creadas,
                         marcadas como propias (token en master) y eliminadas por esta corrida; un nombre explícito se protege
                         con un mutex con nombre, nunca se adopta una instancia preexistente y solo se borra una instancia con el
                         marcador de esta corrida; si la base no está limpia, el ensayo aborta:
                           - migraciones 001..005 desde la base inicial histórica (v1, con datos) y desde
                             database/SistemaGimnasio.sql, re-ejecución idempotente, convergencia de esquema y
                             restricción de comprobante obligatorio (005) en dbo.Pagos;
                           - instalación con verificación del paquete ANTES de tocar el puesto (ZIP sin .sha256: sin carpetas,
                             sin cambios de ACL y sin RESTORE automático), ACL con propietario Administradores, casos de falla
                             cerrada, sonda de directorio compartido con BACKUP ... COPY_ONLY real y .bak comparado por SHA-256
                             completo, arranque de humo (ventana esperada visible al aparecer y al final de la espera);
                           - actualización conservando connectionStrings cifrada, coherencia app/instancia (también con
                             -InitializeDatabase en otra instancia), identidad FamilyGUID del destino ONLINE, migración fallida,
                             fallo al renombrar con compensación y -MigrarCadenaConexionTls que prueba la cadena TLS candidata
                             antes de activar (con y sin -SkipDatabase), sin mutaciones ni contraseña en la salida (#47);
                           - journal de fases: corte simulado (GYM_INSTALL_TEST_CRASH_AT) en preparado, base_migrada/base_restaurada,
                             tras el último renombrado y en app_activada, en actualización y en reversión, con recuperación hacia
                             delante o hacia atrás según la fase y la versión real de 'app'; compensación incompleta (renombrado y
                             devolución bloqueados con GYM_INSTALL_TEST_FAIL_MOVE) conservada para -RecoverOnly;
                           - dos puestos sobre la misma base (#83): bloqueo de migración perdido a mitad, compensación tardía sobre una
                             base que otro puesto actualizó o restauró, y -RecoverOnly de una instalación nueva cuya base usa otro puesto;
                           - reversión: falla cerrada sin registro/otra versión/bak alterado/conexión de la app en otra instancia,
                             -RecoverOnly -SkipDatabase sin limpiar una operación SQL, recuperación tras SINGLE_USER y RESTORING, y
                             reversión completa v2 -> v1.
    Cualquier excepción no controlada cuenta como fallo (exit 1). Con -RequireSql la fase SQL nunca se omite.
.PARAMETER PackagePath
    Paquete .zip ya generado (p. ej. por el paso de CI). Si se omite se construye desde -BinDirectory.
.PARAMETER BinDirectory
    Salida Release (por defecto Sistema_Gimnasio\bin\Release).
.PARAMETER SqlServerInstance
    Instancia LocalDB YA EXISTENTE opcional (p. ej. "(localdb)\GymPkgCustom_1") para la fase SQL principal. El ensayo NUNCA
    la crea ni la borra: solo la usa si no contiene [SistemaGimnasio] y al final elimina únicamente las bases que creó en ella.
    Si se omite, el script crea y elimina automáticamente instancias LocalDB de nombre aleatorio propio por corrida.
    Se rechazan MSSQLLocalDB, instancias no LocalDB e instancias explícitas inexistentes.
.PARAMETER SoloPlanInstancias
    Solo valida la petición de instancia y escribe el plan (qué instancia se usaría y si se crearía/borraría); no toca nada.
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
    [switch]$SoloPlanInstancias,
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

$script:instanceMutexes = @{}

function Enter-InstanceNameMutex([string]$InstName) {
    # Cada nombre de instancia solo puede usarlo una corrida a la vez: mutex con nombre tomado ANTES de comprobar si existe.
    $key = $InstName.ToLowerInvariant()
    if ($script:instanceMutexes.ContainsKey($key)) { return }
    $m = New-Object System.Threading.Mutex($false, ("Local\GymPkgLocalDb_" + $key))
    $acquired = $false
    try {
        $acquired = $m.WaitOne(0)
    } catch [System.Threading.AbandonedMutexException] {
        $acquired = $true
    }
    if (-not $acquired) {
        $m.Dispose()
        throw "Guardrail: la instancia LocalDB '$InstName' está en uso por otra corrida del ensayo (mutex con nombre ocupado); se aborta sin tocarla."
    }
    $script:instanceMutexes[$key] = $m
}

function New-OwnedInstanceMarker([string]$Name) {
    # Marca la instancia como propia de esta corrida (propiedad extendida con un token único en master).
    # sp_addextendedproperty falla si ya existe un marcador: dos corridas nunca pueden marcar la misma instancia.
    $token = [Guid]::NewGuid().ToString("N")
    Invoke-SqlNonQuery "(localdb)\$Name" "master" "EXEC sys.sp_addextendedproperty @name = N'GymPkgOwnerToken', @value = N'$token';"
    return $token
}

function Get-LocalDbInstanceDirectory([string]$Name) {
    return (Join-Path $env:LOCALAPPDATA "Microsoft\Microsoft SQL Server Local DB\Instances\$Name")
}

function New-OwnedEphemeralLocalDbInstance([string]$SqlLocalDbExe, [string]$Name, [scriptblock]$BeforeCreate = $null) {
    # Crea una instancia LocalDB efímera y SOLO la adopta si la creó esta llamada. 'sqllocaldb create' devuelve 0 aunque
    # la instancia ya exista (incluso vacía y sin marcador), así que la propiedad se demuestra con la FECHA DE CREACIÓN de
    # su carpeta y archivos: deben ser posteriores al instante inmediatamente anterior a 'create'. Además: mutex por
    # nombre, carpeta ausente y nombre no listado antes, sin bases de usuario ni marcador previo, y marcador atómico.
    Enter-InstanceNameMutex -InstName $Name
    $instDir = Get-LocalDbInstanceDirectory -Name $Name
    if (((Get-LocalDbInstances -SqlLocalDbExe $SqlLocalDbExe) -contains $Name) -or (Test-Path -LiteralPath $instDir)) {
        throw "Guardrail: la instancia LocalDB '$Name' ya existe; el ensayo nunca la adopta ni la borra."
    }
    if ($null -ne $BeforeCreate) { & $BeforeCreate $Name }
    $tCreate = [DateTime]::UtcNow
    $prev = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $createOut = & $SqlLocalDbExe create $Name -s 2>&1
        $createCode = $LASTEXITCODE
    } finally { $ErrorActionPreference = $prev }
    if ($createCode -ne 0) { throw "No se pudo crear la instancia LocalDB efímera '$Name' (código $createCode): $(@($createOut) -join ' ')" }
    if (-not (Test-Path -LiteralPath $instDir -PathType Container)) {
        throw "Guardrail: no se encontró la carpeta de la instancia LocalDB '$Name' ('$instDir') para comprobar que la creó esta corrida; no se adopta."
    }
    # La carpeta de la instancia la crea 'sqllocaldb create'; los archivos copiados de la plantilla podrían conservar fechas.
    $older = @(@(Get-Item -LiteralPath $instDir -Force) | Where-Object { $_.CreationTimeUtc -lt $tCreate.AddMilliseconds(-500) })
    if ($older.Count -gt 0) {
        throw "Guardrail: la instancia LocalDB '$Name' no es nueva tras 'create': su carpeta/archivos son anteriores a la creación ($(@($older | ForEach-Object { "$($_.Name)=$($_.CreationTimeUtc.ToString('o'))" }) -join ', ') < $($tCreate.ToString('o'))); otro proceso la creó entre la comprobación y 'create'. No se adopta ni se borra."
    }
    $probe = Get-SqlRows "(localdb)\$Name" "master" "SELECT CAST((SELECT COUNT(*) FROM sys.databases WHERE database_id > 4) AS VARCHAR(10)) + '|' + CAST((SELECT COUNT(*) FROM sys.extended_properties WHERE class = 0 AND name = N'GymPkgOwnerToken') AS VARCHAR(10));"
    if ([string]$probe[0] -ne "0|0") {
        throw "Guardrail: la instancia LocalDB '$Name' no es nueva tras 'create' (bases de usuario|marcadores = $($probe[0])); otro proceso la creó entre la comprobación y 'create'. No se adopta ni se borra."
    }
    $token = New-OwnedInstanceMarker -Name $Name
    if ((Get-InstanceOwnerToken -Name $Name) -ne $token) { throw "Guardrail: el marcador de la instancia '$Name' no es el de esta corrida; no se adopta." }
    return $token
}

function New-RandomInstanceSuffix {
    # Sufijo aleatorio no predecible (96 bits) para los nombres de instancia que genera el ensayo.
    return [Guid]::NewGuid().ToString("N").Substring(0, 24)
}

function Get-InstanceOwnerToken([string]$Name) {
    $v = Invoke-SqlScalar "(localdb)\$Name" "master" "SELECT CAST(value AS NVARCHAR(200)) FROM sys.extended_properties WHERE class = 0 AND name = N'GymPkgOwnerToken';"
    if ($null -eq $v -or $v -is [DBNull]) { return "" }
    return [string]$v
}

function Remove-OwnedLocalDbInstance([string]$SqlLocalDbExe, [string]$Name, [string]$Token) {
    # Solo borra la instancia si contiene el marcador con el token de esta corrida; nunca una instancia ajena con el mismo nombre.
    $found = ""
    try {
        $found = Get-InstanceOwnerToken -Name $Name
    } catch {
        Write-Warning "No se pudo leer el marcador de la instancia '$Name' ($($_.Exception.Message)); no se borra."
        return $false
    }
    if ([string]::IsNullOrWhiteSpace($Token) -or $found -ne $Token) {
        Write-Warning "La instancia LocalDB '$Name' no tiene el marcador de esta corrida; no se borra."
        return $false
    }
    & $SqlLocalDbExe stop $Name -k 2>&1 | Out-Null
    & $SqlLocalDbExe delete $Name 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "sqllocaldb delete '$Name' terminó con código $LASTEXITCODE."
        return $false
    }
    return $true
}

function Resolve-ExplicitInstanceRequest([string]$RequestedInstance, [string]$SqlLocalDbExe) {
    # Un nombre explícito nunca se crea ni se adopta como propio: debe existir ya, y el ensayo no lo borrará nunca.
    if ([string]::IsNullOrWhiteSpace($RequestedInstance)) { return "" }
    if ($RequestedInstance -notmatch '^(?i)\(localdb\)\\([A-Za-z0-9_\-]+)$') {
        throw "Guardrail: -SqlServerInstance '$RequestedInstance' rechazada. Solo se permite una instancia LocalDB (sin usar instancias compartidas ni SQL Server real)."
    }
    $instName = $Matches[1]
    $reserved = @("MSSQLLocalDB", "ProjectsV13", "ProjectsV12", "v11.0", "v12.0")
    foreach ($r in $reserved) {
        if ($instName.Equals($r, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "Guardrail: la instancia compartida '(localdb)\$instName' está prohibida para proteger bases preexistentes del usuario. Omita -SqlServerInstance para usar instancias LocalDB efímeras propias."
        }
    }
    Enter-InstanceNameMutex -InstName $instName
    if ([string]::IsNullOrWhiteSpace($SqlLocalDbExe)) { throw "Guardrail: sin SqlLocalDB.exe no se puede comprobar la instancia explícita '$instName'." }
    if (-not ((Get-LocalDbInstances -SqlLocalDbExe $SqlLocalDbExe) -contains $instName)) {
        throw "Guardrail: la instancia LocalDB explícita '$instName' no existe; el ensayo nunca crea (ni borra) instancias con nombre explícito. Créela usted o omita -SqlServerInstance."
    }
    return $instName
}

function Get-EnsayoInstancePlan([string]$RequestedInstance, [string]$SqlLocalDbExe) {
    # Plan de la instancia principal: explícita -> se usa tal cual (nunca se crea ni se borra);
    # sin petición -> nombre aleatorio propio que el ensayo crea, marca y borra.
    if (-not [string]::IsNullOrWhiteSpace($RequestedInstance)) {
        return [PSCustomObject]@{ MainName = (Resolve-ExplicitInstanceRequest -RequestedInstance $RequestedInstance -SqlLocalDbExe $SqlLocalDbExe); Owned = $false }
    }
    return [PSCustomObject]@{ MainName = ("GymPkgTest_" + [Guid]::NewGuid().ToString("N").Substring(0, 24)); Owned = $true }
}

# Guardrail inmediato antes de hacer nada si el llamador pidió una instancia prohibida o inexistente
$script:instancePlan = $null
if (-not [string]::IsNullOrWhiteSpace($SqlServerInstance) -or $SoloPlanInstancias) {
    try {
        $preLocalDb = Find-SqlLocalDbExe
        $script:instancePlan = Get-EnsayoInstancePlan -RequestedInstance $SqlServerInstance -SqlLocalDbExe $preLocalDb
    } catch {
        Write-Host "[FAIL] Guardrail instancia LocalDB: $($_.Exception.Message)" -ForegroundColor Red
        exit 1
    }
    if ($SoloPlanInstancias) {
        Write-Host ("PLAN_INSTANCIA_PRINCIPAL={0}|crear={1}|borrar={2}" -f $script:instancePlan.MainName, $script:instancePlan.Owned, $script:instancePlan.Owned)
        foreach ($m in @($script:instanceMutexes.Values)) { try { $m.ReleaseMutex() } catch { } ; $m.Dispose() }
        exit 0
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

function Start-HeldInstall {
    <# Lanza Install-Gym.ps1 en segundo plano pausado en GYM_INSTALL_TEST_HOLD_AT=<Point> y espera a que llegue a la pausa. #>
    param([string]$InstallScript, [string]$WorkDir, [string]$Point, [string[]]$Arguments, [string]$Tag)
    $sig = Join-Path $WorkDir "pausa-$Tag.senal"
    $rel = Join-Path $WorkDir "pausa-$Tag.liberar"
    $outF = Join-Path $WorkDir "pausa-$Tag.out.txt"
    $errF = Join-Path $WorkDir "pausa-$Tag.err.txt"
    foreach ($f in @($sig, $rel, $outF, $errF)) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
    $argList = @(@("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $InstallScript) + $Arguments | ForEach-Object { if ([string]$_ -match '\s') { '"' + [string]$_ + '"' } else { [string]$_ } })
    $env:GYM_INSTALL_TEST_HOLD_AT = $Point
    $env:GYM_INSTALL_TEST_HOLD_SIGNAL_FILE = $sig
    $env:GYM_INSTALL_TEST_HOLD_RELEASE_FILE = $rel
    $env:GYM_INSTALL_TEST_HOLD_TIMEOUT_S = "600"
    try {
        $proc = Start-Process -FilePath "powershell.exe" -ArgumentList $argList -PassThru -NoNewWindow -RedirectStandardOutput $outF -RedirectStandardError $errF
        $null = $proc.Handle
    } finally {
        foreach ($v in @("GYM_INSTALL_TEST_HOLD_AT", "GYM_INSTALL_TEST_HOLD_SIGNAL_FILE", "GYM_INSTALL_TEST_HOLD_RELEASE_FILE", "GYM_INSTALL_TEST_HOLD_TIMEOUT_S")) { Remove-Item "Env:\$v" -ErrorAction SilentlyContinue }
    }
    $deadline = (Get-Date).AddSeconds(300)
    while (-not (Test-Path -LiteralPath $sig) -and -not $proc.HasExited -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 300 }
    return [PSCustomObject]@{ Process = $proc; Signal = $sig; Release = $rel; Out = $outF; Err = $errF; Reached = (Test-Path -LiteralPath $sig) }
}

function Get-HeldInstallOutput($Held) {
    $parts = @()
    foreach ($f in @($Held.Out, $Held.Err)) { if (Test-Path -LiteralPath $f) { $parts += (Get-Content -LiteralPath $f -Raw -Encoding UTF8) } }
    return ($parts -join [Environment]::NewLine)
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
    foreach ($name in (Get-SqlRows $Instance $Database "SELECT ISNULL(OBJECT_NAME(m.object_id), t.name) FROM sys.sql_modules m LEFT JOIN sys.triggers t ON t.object_id = m.object_id;")) {
        $all.Add("MOD|$name|" + (Get-TextSha256 (Get-NormalizedModule (Get-ModuleDefinition $Instance $Database $name))))
    }
    return ,(@($all) | Sort-Object)
}

function Get-ModuleDefinition([string]$Instance, [string]$Database, [string]$Name) {
    # Un trigger de base no está en sys.objects: OBJECT_ID/OBJECT_NAME no lo resuelven. Deshabilitado no protege, así que cuenta como diferencia.
    return [string](Invoke-SqlScalar $Instance $Database "SELECT m.definition + CASE WHEN t.is_disabled = 1 THEN N' /* DESHABILITADO */' ELSE N'' END FROM sys.sql_modules m LEFT JOIN sys.triggers t ON t.object_id = m.object_id WHERE ISNULL(OBJECT_NAME(m.object_id), t.name) = N'$Name';")
}

function Get-NormalizedModule([string]$Definition) {
    # Solo se iguala lo que no forma parte del objeto: comentarios del script antes de CREATE, CRLF/LF y espacios al final de
    # línea o del texto. Sangría, espacios interiores, comentarios, mayúsculas y acentos del cuerpo sí cuentan.
    $text = $Definition.Substring([Math]::Max(0, $Definition.IndexOf("CREATE ", [System.StringComparison]::Ordinal)))
    return [regex]::Replace($text.Replace("`r`n", "`n"), '[ \t]+(?=\n|$)', '').TrimEnd()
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

$privilegeCode = @"
using System;
using System.Runtime.InteropServices;

public static class GymTestPrivilege {
    [StructLayout(LayoutKind.Sequential, Pack = 1)]
    private struct TokPriv1Luid { public int Count; public long Luid; public int Attr; }
    [DllImport("advapi32.dll", SetLastError = true)] private static extern bool AdjustTokenPrivileges(IntPtr htok, bool disall, ref TokPriv1Luid newst, int len, IntPtr prev, IntPtr relen);
    [DllImport("advapi32.dll", SetLastError = true)] private static extern bool OpenProcessToken(IntPtr h, int acc, out IntPtr phtok);
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)] private static extern bool LookupPrivilegeValue(string host, string name, ref long pluid);
    [DllImport("kernel32.dll")] private static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32.dll")] private static extern bool CloseHandle(IntPtr h);

    public static bool Enable(string privilege) {
        IntPtr htok;
        if (!OpenProcessToken(GetCurrentProcess(), 0x0020 | 0x0008, out htok)) { return false; }
        try {
            TokPriv1Luid tp;
            tp.Count = 1;
            tp.Luid = 0;
            tp.Attr = 0x00000002;
            if (!LookupPrivilegeValue(null, privilege, ref tp.Luid)) { return false; }
            if (!AdjustTokenPrivileges(htok, false, ref tp, 0, IntPtr.Zero, IntPtr.Zero)) { return false; }
            return Marshal.GetLastWin32Error() == 0;
        } finally {
            CloseHandle(htok);
        }
    }
}
"@
if (-not ("GymTestPrivilege" -as [type])) {
    Add-Type -TypeDefinition $privilegeCode -Language CSharp
}

function Enable-TestPrivilege([string]$Name) {
    if (-not [GymTestPrivilege]::Enable($Name)) { throw "No se pudo habilitar el privilegio $Name (¿consola sin elevar?)." }
}

function Get-LocalGuestSid {
    $acct = @(Get-CimInstance -ClassName Win32_UserAccount -Filter "LocalAccount = TRUE" -ErrorAction Stop | Where-Object { [string]$_.SID -match '-501$' }) | Select-Object -First 1
    if ($null -eq $acct) { throw "No se encontró la cuenta local Invitado (RID 501) para simular un propietario estándar." }
    return [string]$acct.SID
}

$workRoot = $null
$script:explicitMain = $false
$script:explicitMainFamily = ""
$sqllocaldbExe = $null
$createdLocalDbInstances = New-Object System.Collections.Generic.List[object]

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
    Assert-Check "DEPLOYMENT.md indica en §6.2 y §10.1 el RTE de Windows, con bibliotecas de 32 bits para la aplicación" (
        ($deployText -match 'rechaza instalarse en Windows de 64 bits') -and ($deployText -match 'AnyCPU-32BitPreferred') -and
        ($deployText -match 'bibliotecas nativas x86 en `SysWOW64`') -and -not ($deployText -match 'necesita el \*\*RTE DigitalPersona x86')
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
    # Item 6: enmascarado con DbConnectionStringBuilder (valores sintéticos entrecomillados con ' y " y ';' dentro)
    $pk = "Pass" + "word"
    $redactCases = @(
        @{ Cadena = "Data Source=x;User ID=u;$pk='Sint;Secreto1=a';Encrypt=False"; Fragmentos = @("Sint", "Secreto1") },
        @{ Cadena = "Data Source=x;Pwd=`"Sint;Secreto2`";Encrypt=False"; Fragmentos = @("Sint", "Secreto2") },
        @{ Cadena = "Data Source=x; pwd = 'Sint''Doble;Secreto3'"; Fragmentos = @("Sint", "Doble", "Secreto3") },
        @{ Cadena = "Data Source=x;Pwd=`"Sint`"`"Doble;Secreto5`";Encrypt=False"; Fragmentos = @("Sint", "Doble", "Secreto5") },
        @{ Cadena = "Data Source=x;$pk='SinCerrar;Secreto4"; Fragmentos = @("SinCerrar", "Secreto4") }
    )
    $redactFails = @()
    foreach ($rc in $redactCases) {
        $out = Get-GymRedactedConnectionString $rc.Cadena
        foreach ($frag in $rc.Fragmentos) { if ($out -match [regex]::Escape($frag)) { $redactFails += "'$frag' visible en: $out" } }
    }
    Assert-Check "Enmascarado (DbConnectionStringBuilder) no deja visible nada de contraseñas entrecomilladas con ';' dentro" ($redactFails.Count -eq 0) ($redactFails -join "; ")
    # Deuda #44 (menor): el diagnóstico tampoco deja visible User ID/Uid/User (SqlConnectionStringBuilder, mismos sinónimos que SqlClient)
    $userRedactFails = @()
    foreach ($uc in @(
        @{ Cadena = "Data Source=x;User ID=OperadorSintA;$pk=abc;Encrypt=False"; Frag = "OperadorSintA" },
        @{ Cadena = "Data Source=x;Uid=OperadorSintB;Pwd=abc"; Frag = "OperadorSintB" },
        @{ Cadena = "Data Source=x;user='Operador;SintC';Initial Catalog=SistemaGimnasio"; Frag = "SintC" }
    )) {
        $out = Get-GymRedactedConnectionString $uc.Cadena
        if ($out -match [regex]::Escape($uc.Frag) -or $out -notmatch 'Data Source=x') { $userRedactFails += "'$($uc.Frag)' visible o cadena perdida: $out" }
    }
    Assert-Check "Enmascarado oculta también User ID/Uid/User (SqlConnectionStringBuilder) y conserva el resto de la cadena" ($userRedactFails.Count -eq 0) ($userRedactFails -join "; ")
    $credUid = Get-GymConnectionStringCredentialKeys "Data Source=x;Uid=OperadorSintB"
    $credUserName = Get-GymConnectionStringCredentialKeys "Servidor=x;UserName=OperadorSintD"
    $credNone = Get-GymConnectionStringCredentialKeys "Data Source=x;Initial Catalog=SistemaGimnasio;Integrated Security=True"
    Assert-Check "Detección de credenciales: Uid (SqlClient) y UserName (genérica) se detectan; integrada sin credenciales" (
        $credUid.Parsed -and (@($credUid.Kinds) -contains "UserId") -and $credUserName.Parsed -and (@($credUserName.Kinds) -contains "UserId") -and
        $credNone.Parsed -and (@($credNone.Kinds).Count -eq 0)
    ) "uid=$(@($credUid.Kinds) -join ',') username=$(@($credUserName.Kinds) -join ',') integrada=$(@($credNone.Kinds).Count)"
    # Deuda #44 (menor): ningún CATCH vacío (solo comentarios) en el T-SQL del instalador
    $emptyCatches = [regex]::Matches($installText, '(?is)BEGIN\s+CATCH\s*(?:--[^\r\n]*\s*)*END\s+CATCH')
    Assert-Check "Install-Gym sin bloques CATCH vacíos en T-SQL (el fallo al volver a MULTI_USER se informa con el error original)" (
        ($emptyCatches.Count -eq 0) -and ($installText -match 'WARN_MULTI_USER_FAILED') -and ($installText -match 'Error adicional al volver a MULTI_USER')
    ) "CATCH vacíos: $($emptyCatches.Count)"
    Assert-Check "Install-Gym declara exclusión entre procesos (mutex Global\ + bloqueo exclusivo de archivo) y ZIP abierto una sola vez" (
        ($installText -match 'Global\\SistemaGimnasio_Install_') -and ($installText -match 'FileShare\]::None') -and ($installText -match 'Open-GymZipStream') -and
        ($installText -match 'Expand-GymPackage[^\r\n]*-Stream \$script:PackageStream')
    )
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
        # Item 6: atributos y valores entrecomillados con ' y ", ';' dentro y entidades XML (valores sintéticos)
        $pwk = "Pass" + "word"
        $credCases = [ordered]@{
            "atributo-comillas-simples"   = "<?xml version='1.0'?><configuration><connectionStrings><add name='GymDbConnection' connectionString='Data Source=SRV;Initial Catalog=SistemaGimnasio;User ID=u;$pwk=Sint123' /></connectionStrings></configuration>"
            "valor-simple-con-punto-coma" = "<configuration><connectionStrings><add name=`"G`" connectionString=`"Data Source=SRV;$pwk='Sint;Valor=1';`" /></connectionStrings></configuration>"
            "valor-doble-entidad"         = "<configuration><connectionStrings><add name=`"G`" connectionString=`"Data Source=SRV;Pwd=&quot;Sint;Valor&quot;`" /></connectionStrings></configuration>"
            "valor-doble-escapada"        = "<configuration><connectionStrings><add name=`"G`" connectionString=`"Data Source=SRV;Pwd=&quot;Sint&quot;&quot;Esc;Valor&quot;`" /></connectionStrings></configuration>"
            "pwd-espacios-comilla-doble"  = "<configuration><connectionStrings><add name='G' connectionString=`"Data Source=SRV; pwd = 'Sint''x;y'`" /></connectionStrings></configuration>"
            "solo-user-id-entrecomillado" = "<configuration><connectionStrings><add name='G' connectionString=`"Data Source=SRV;User ID='u;x'`" /></connectionStrings></configuration>"
            "appsettings-con-cadena"      = "<configuration><appSettings><add key='Otra' value='Server=SRV;$pwk=Sint' /></appSettings></configuration>"
            "xml-invalido"                = "<configuration><connectionStrings>"
        }
        $credMissed = @()
        foreach ($ck in $credCases.Keys) {
            $cp = Join-Path $unitDir "cred-$ck.exe.config"
            Write-Utf8File $cp $credCases[$ck]
            if (-not (Test-GymConfigHasCredentials -ConfigPath $cp).HasCredentials) { $credMissed += $ck }
        }
        $cleanCfg = Join-Path $unitDir "cred-limpio.exe.config"
        Write-Utf8File $cleanCfg "<configuration><connectionStrings><add name='GymDbConnection' connectionString='Data Source=.\SQLEXPRESS01;Initial Catalog=SistemaGimnasio;Integrated Security=True' providerName='System.Data.SqlClient' /></connectionStrings><startup><supportedRuntime version='v4.0' sku='.NETFramework,Version=v4.8'/></startup></configuration>"
        $cleanRes = Test-GymConfigHasCredentials -ConfigPath $cleanCfg
        Assert-Check "Detector de credenciales (DbConnectionStringBuilder) rechaza comillas simples/dobles, ';' en el valor y XML inválido, y acepta seguridad integrada" (
            ($credMissed.Count -eq 0) -and (-not $cleanRes.HasCredentials)
        ) "no detectados: $($credMissed -join ', '); limpio=$($cleanRes.HasCredentials) $($cleanRes.Reasons -join '; ')"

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

        # Item 7: archivo de estado propiedad de un usuario estándar (Invitado, RID 501): la verificación falla y el endurecimiento lo corrige
        Enable-TestPrivilege "SeRestorePrivilege"
        Enable-TestPrivilege "SeTakeOwnershipPrivilege"
        $guestSid = Get-LocalGuestSid
        $ownedFile = Join-Path $aclRoot "estado\instalacion.json"
        Write-Utf8File $ownedFile "{}"
        $ownSec = New-Object System.Security.AccessControl.FileSecurity
        $ownSec.SetOwner((New-Object System.Security.Principal.SecurityIdentifier($guestSid)))
        [System.IO.File]::SetAccessControl($ownedFile, $ownSec)
        $ownerSet = (Get-Acl -LiteralPath $ownedFile).GetOwner([System.Security.Principal.SecurityIdentifier]).Value
        $ownCheck = Test-GymInstallRootAcl -InstallRoot $aclRoot
        $ownViolation = @($ownCheck.Violations | Where-Object { $_ -match 'instalacion\.json' -and $_ -match 'propietario no autorizado' })
        $ownFixed = Set-GymInstallRootAcl -InstallRoot $aclRoot
        $ownerAfter = (Get-Acl -LiteralPath $ownedFile).GetOwner([System.Security.Principal.SecurityIdentifier]).Value
        $rootOwner = (Get-Acl -LiteralPath $aclRoot).GetOwner([System.Security.Principal.SecurityIdentifier]).Value
        Assert-Check "ACL: archivo de InstallRoot propiedad de un usuario estándar falla la verificación y se corrige a propietario Administradores" (
            ($ownerSet -eq $guestSid) -and (-not $ownCheck.Compliant) -and ($ownViolation.Count -ge 1) -and $ownFixed.Compliant -and ($ownerAfter -eq "S-1-5-32-544") -and ($rootOwner -eq "S-1-5-32-544")
        ) "propietario inicial=$ownerSet; violaciones=$($ownViolation.Count); propietario final=$ownerAfter; raíz=$rootOwner"
    } finally {
        Remove-Item -LiteralPath $unitDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    # Guardrail instancia compartida MSSQLLocalDB (Item 10)
    $rGuard = Invoke-ChildScript -ScriptPath $selfScript -Arguments @("-SqlServerInstance", "(localdb)\MSSQLLocalDB")
    Assert-Check "Guardrail test-paquete.ps1 rechaza (localdb)\MSSQLLocalDB inmediatamente" (($rGuard.ExitCode -eq 1) -and ($rGuard.Output -match 'MSSQLLocalDB')) "código $($rGuard.ExitCode)"

    # Item 9: un nombre explícito en uso por otra corrida (mutex con nombre ocupado) aborta sin tocar la instancia
    $mutexInstName = "GymPkgMutex_" + [Guid]::NewGuid().ToString("N").Substring(0, 8)
    $heldMutex = New-Object System.Threading.Mutex($false, ("Local\GymPkgLocalDb_" + $mutexInstName.ToLowerInvariant()))
    $heldOk = $heldMutex.WaitOne(0)
    try {
        $rMutex = Invoke-ChildScript -ScriptPath $selfScript -Arguments @("-SqlServerInstance", "(localdb)\$mutexInstName")
    } finally {
        if ($heldOk) { $heldMutex.ReleaseMutex() }
        $heldMutex.Dispose()
    }
    Assert-Check "Guardrail test-paquete.ps1: nombre explícito con mutex ocupado por otra corrida aborta (código 1)" ($heldOk -and ($rMutex.ExitCode -eq 1) -and ($rMutex.Output -match 'mutex')) "código $($rMutex.ExitCode)"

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

        # Deuda #44 (bloqueante 5): hash publicado, manifiesto y contenido se verifican sobre la MISMA apertura del .zip;
        # sustituir el archivo entre la comprobación del hash y la lectura del manifiesto no es posible.
        $toctouDir = Join-Path $workRoot "toctou-unidad"
        New-Item -ItemType Directory -Path $toctouDir -Force | Out-Null
        $toctouZip = Join-Path $toctouDir $zipName
        Copy-Item -LiteralPath $zipV1 -Destination $toctouZip
        Copy-Item -LiteralPath "$zipV1.sha256" -Destination "$toctouZip.sha256"
        $toctouImpostor = Join-Path $toctouDir "impostor.zip"
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $impostorSrc = Join-Path $toctouDir "impostor-src"
        New-Item -ItemType Directory -Path $impostorSrc -Force | Out-Null
        Write-Utf8File (Join-Path $impostorSrc "manifest.json") '{"formatoManifiesto":1,"version":"9.9.9.9+impostor","archivos":[]}'
        [System.IO.Compression.ZipFile]::CreateFromDirectory($impostorSrc, $toctouImpostor)
        $script:toctouSwap = @{ Overwrite = "no intentado"; Rename = "no intentado" }
        $toctouHook = {
            param($zipPathInHook)
            try { Copy-Item -LiteralPath $toctouImpostor -Destination $zipPathInHook -Force -ErrorAction Stop; $script:toctouSwap.Overwrite = "sustituido" } catch { $script:toctouSwap.Overwrite = "bloqueado" }
            try { Move-Item -LiteralPath $zipPathInHook -Destination "$zipPathInHook.movido" -ErrorAction Stop; $script:toctouSwap.Rename = "renombrado" } catch { $script:toctouSwap.Rename = "bloqueado" }
        }
        $toctouRes = $null; $toctouErr = ""
        try { $toctouRes = Test-GymZipPackage -ZipPath $toctouZip -OnAfterHashCheck $toctouHook } catch { $toctouErr = $_.Exception.Message }
        $toctouHashAfter = Get-GymFileSha256 -Path $toctouZip
        # Control: sin la apertura retenida, la misma sustitución sí es posible (la prueba detectaría la regresión)
        $controlSwap = $true
        try { Copy-Item -LiteralPath $toctouImpostor -Destination $toctouZip -Force -ErrorAction Stop } catch { $controlSwap = $false }
        Assert-Check "TOCTOU del ZIP: entre el hash publicado y el manifiesto el .zip no se puede sustituir ni renombrar; se verifica el contenido original" (
            ($null -ne $toctouRes) -and (@($toctouRes.Problems).Count -eq 0) -and ([string]$toctouRes.Manifest.version -eq [string]$manifestV1.version) -and
            ($script:toctouSwap.Overwrite -eq "bloqueado") -and ($script:toctouSwap.Rename -eq "bloqueado") -and
            ($toctouHashAfter -eq (Get-GymFileSha256 -Path $zipV1)) -and $controlSwap
        ) "sustitución=$($script:toctouSwap.Overwrite); renombrado=$($script:toctouSwap.Rename); versión=$(if ($toctouRes) { $toctouRes.Manifest.version }); control sin retener=$controlSwap; problemas=$(if ($toctouRes) { @($toctouRes.Problems).Count }); esperada=$($manifestV1.version); hash intacto=$($toctouHashAfter -eq (Get-GymFileSha256 -Path $zipV1)); $toctouErr"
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
        $sqlSinBom = @(@(Get-ChildItem -LiteralPath (Join-Path $extractV1 "database") -Filter "*.sql" -File -Recurse) + @(Get-Item -LiteralPath (Join-Path $extractV1 "scripts\Configure-SqlLeastPrivilege.sql"), (Join-Path $extractV1 "scripts\Reparar-ProcedimientosSesion.sql")) | Where-Object {
            $b = [System.IO.File]::ReadAllBytes($_.FullName)
            (@($b | Where-Object { $_ -gt 127 }).Count -gt 0) -and -not ($b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF)
        } | ForEach-Object { $_.Name })
        Assert-Check "Los .sql de esquema, migraciones y privilegios con acentos llevan BOM UTF-8 (sqlcmd.exe los lee bien) (#69)" ($sqlSinBom.Count -eq 0) "sin BOM: [$($sqlSinBom -join ', ')]"
        Assert-Check "Paquete incluye esquema inicial y migraciones 001..020 en orden" (
            (Test-Path -LiteralPath (Join-Path $extractV1 "database\SistemaGimnasio.sql")) -and
            ($repoMigrations -contains "004_asistencia.sql") -and
            ($repoMigrations -contains "005_comprobantes.sql") -and
            ($repoMigrations -contains "010_referencias_cobro_con_sesion.sql") -and
            ($repoMigrations -contains "011_version_huellas.sql") -and
            ($repoMigrations -contains "012_importes_no_negativos.sql") -and
            ($repoMigrations -contains "013_configuracion_limpieza.sql") -and
            ($repoMigrations -contains "014_periodos_por_pago.sql") -and
            ($repoMigrations -contains "015_indice_sesiones_operador.sql") -and
            ($repoMigrations -contains "016_ventas_productos.sql") -and
            ($repoMigrations -contains "017_ventas_referencias_emitidas.sql") -and
            ($repoMigrations -contains "018_datos_cobro_caja.sql") -and
            ($repoMigrations -contains "019_hora_cobro.sql") -and
            ($repoMigrations -contains "020_devoluciones_membresias_ventas.sql") -and
            ((@($manifestV1.migraciones) -join ",") -eq ($repoMigrations -join ","))
        ) (@($manifestV1.migraciones) -join ", ")
        $forbidden = @(Get-ChildItem -LiteralPath $extractV1 -Recurse -File -Force | Where-Object { $_.Extension -in @(".pdb", ".bak", ".mdf", ".ldf", ".user") })
        Assert-Check "Paquete sin símbolos de depuración, respaldos ni bases" ($forbidden.Count -eq 0) (($forbidden | ForEach-Object { $_.Name }) -join ", ")
        $pkgCredCheck = Test-GymConfigHasCredentials -ConfigPath (Join-Path $extractV1 "app\Sistema_Gimnasio.exe.config")
        Assert-Check "Configuración empaquetada sin credenciales" (-not $pkgCredCheck.HasCredentials)
        Assert-Check "Paquete incluye la migración 012 de importes no negativos (#78)" (@($manifestV1.migraciones) -contains "012_importes_no_negativos.sql")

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
            # En un runner cargado, LocalDB puede tardar más que los 8 s que sqlcmd espera de serie para iniciar sesión («Named Pipes Provider:
            # Timeout error [258] ... Login timeout expired»). Solo se alarga esa espera, para este proceso y sus hijos: no se reintenta nada,
            # y agotada la espera o con cualquier otro error el ensayo falla igual.
            $script:esperaSqlcmdPrevia = $env:SQLCMDLOGINTIMEOUT
            $script:esperaSqlcmdFijada = $true
            $env:SQLCMDLOGINTIMEOUT = "60"
            $sfx = [Guid]::NewGuid().ToString("N").Substring(0, 8)
            if ($null -eq $script:instancePlan) { $script:instancePlan = Get-EnsayoInstancePlan -RequestedInstance $SqlServerInstance -SqlLocalDbExe $sqllocaldbExe }
            $ephemeralName = $script:instancePlan.MainName
            $script:explicitMain = -not $script:instancePlan.Owned
            $otherName = "GymPkgOther_$(New-RandomInstanceSuffix)"
            $toCreate = @($otherName)
            if (-not $script:explicitMain) { $toCreate = @($ephemeralName, $otherName) }
            $existingInstances = Get-LocalDbInstances -SqlLocalDbExe $sqllocaldbExe
            Assert-Check "Instancias LocalDB propias (nombre aleatorio) no existían previamente; una explícita se usa sin crearla ni borrarla" (
                (@($toCreate | Where-Object { $existingInstances -contains $_ }).Count -eq 0) -and (-not $script:explicitMain -or ($existingInstances -contains $ephemeralName))
            ) "propias=$($toCreate -join ', '); explícita=$(if ($script:explicitMain) { $ephemeralName } else { 'no' })"
            foreach ($newInst in $toCreate) {
                # Nombre aleatorio propio + mutex por nombre + fecha de creación de su carpeta ANTES de escribir el token propio;
                # solo se borrará en la limpieza si conserva este token
                $ownerToken = New-OwnedEphemeralLocalDbInstance -SqlLocalDbExe $sqllocaldbExe -Name $newInst
                $createdLocalDbInstances.Add([PSCustomObject]@{ Name = $newInst; Token = $ownerToken })
            }
            $testInstance = "(localdb)\$ephemeralName"
            $otherInstance = "(localdb)\$otherName"
            Assert-Check "Instancias efímeras propias marcadas (token único en master); la explícita no se marca" (
                @($createdLocalDbInstances | Where-Object { (Get-InstanceOwnerToken -Name $_.Name) -ne $_.Token }).Count -eq 0 -and
                (-not $script:explicitMain -or -not (@($createdLocalDbInstances | ForEach-Object { $_.Name }) -contains $ephemeralName))
            )

            # Ronda 2 (bloqueante 1): un nombre explícito NUNCA se crea, adopta ni borra. Instancia ajena existente con marcador ajeno:
            # el plan la usa sin crearla ni borrarla y queda intacta; un nombre explícito inexistente se rechaza sin crearlo.
            $foreignName = "GymPkgAjena_$(New-RandomInstanceSuffix)"
            & $sqllocaldbExe create $foreignName | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "No se pudo crear la instancia ajena simulada '$foreignName' (código $LASTEXITCODE)." }
            $foreignToken = New-OwnedInstanceMarker -Name $foreignName
            try {
                $rForeign = Invoke-ChildScript -ScriptPath $selfScript -Arguments @("-SqlServerInstance", "(localdb)\$foreignName", "-SoloPlanInstancias")
                $removedForeign = Remove-OwnedLocalDbInstance -SqlLocalDbExe $sqllocaldbExe -Name $foreignName -Token ([Guid]::NewGuid().ToString("N"))
                $foreignStill = (Get-LocalDbInstances -SqlLocalDbExe $sqllocaldbExe) -contains $foreignName
                $foreignTokenNow = if ($foreignStill) { Get-InstanceOwnerToken -Name $foreignName } else { "" }
                Assert-Check "Guardrail: instancia LocalDB explícita (ajena, existente) se usaría sin crearla ni borrarla; sigue intacta con su marcador y no se borra sin él" (
                    ($rForeign.ExitCode -eq 0) -and ($rForeign.Output -match ("PLAN_INSTANCIA_PRINCIPAL=" + [regex]::Escape($foreignName) + '\|crear=False\|borrar=False')) -and
                    (-not $removedForeign) -and $foreignStill -and ($foreignTokenNow -eq $foreignToken)
                ) "código $($rForeign.ExitCode); borrada=$removedForeign; sigue=$foreignStill; marcador intacto=$($foreignTokenNow -eq $foreignToken)"
                $missingName = "GymPkgNoExiste_$(New-RandomInstanceSuffix)"
                $rMissing = Invoke-ChildScript -ScriptPath $selfScript -Arguments @("-SqlServerInstance", "(localdb)\$missingName", "-SoloPlanInstancias")
                Assert-Check "Guardrail: instancia LocalDB explícita inexistente se rechaza (código 1) y el ensayo no la crea" (
                    ($rMissing.ExitCode -eq 1) -and ($rMissing.Output -match 'no existe') -and -not ((Get-LocalDbInstances -SqlLocalDbExe $sqllocaldbExe) -contains $missingName)
                ) "código $($rMissing.ExitCode)"
                $rPlanDefault = Invoke-ChildScript -ScriptPath $selfScript -Arguments @("-SoloPlanInstancias")
                Assert-Check "Plan por defecto: instancia principal de nombre aleatorio propio (se crea y se borra)" (
                    ($rPlanDefault.ExitCode -eq 0) -and ($rPlanDefault.Output -match 'PLAN_INSTANCIA_PRINCIPAL=GymPkgTest_[0-9a-f]{24}\|crear=True\|borrar=True')
                ) "código $($rPlanDefault.ExitCode)"
            } finally {
                # Limpieza de la instancia simulada (creada por este ensayo, con el marcador que le puso al crearla)
                if (-not (Remove-OwnedLocalDbInstance -SqlLocalDbExe $sqllocaldbExe -Name $foreignName -Token $foreignToken)) {
                    throw "No se pudo borrar la instancia simulada '$foreignName' del ensayo."
                }
            }

            # Deuda #44 (bloqueante 6): otro proceso crea (y marca) la instancia entre 'info' y 'create': no se adopta ni se borra
            $raceName = "GymPkgCarrera_$(New-RandomInstanceSuffix)"
            $script:raceForeignToken = ""
            $raceRes = ""
            try {
                [void](New-OwnedEphemeralLocalDbInstance -SqlLocalDbExe $sqllocaldbExe -Name $raceName -BeforeCreate {
                    param($n)
                    & $sqllocaldbExe create $n -s | Out-Null
                    if ($LASTEXITCODE -ne 0) { throw "No se pudo simular la instancia ajena '$n' (código $LASTEXITCODE)." }
                    $script:raceForeignToken = New-OwnedInstanceMarker -Name $n
                })
                $raceRes = "adoptada"
            } catch { $raceRes = $_.Exception.Message }
            $raceStill = (Get-LocalDbInstances -SqlLocalDbExe $sqllocaldbExe) -contains $raceName
            $raceTokenNow = if ($raceStill) { Get-InstanceOwnerToken -Name $raceName } else { "" }
            $secondMarker = "aceptado"
            if ($raceStill) { try { [void](New-OwnedInstanceMarker -Name $raceName) } catch { $secondMarker = "rechazado" } }
            Assert-Check "LocalDB: instancia creada por otro proceso entre 'info' y 'create' no se adopta (sin token propio) ni se borra; un segundo marcador se rechaza" (
                ($raceRes -match 'no es nueva|No se pudo crear') -and $raceStill -and (-not [string]::IsNullOrWhiteSpace($script:raceForeignToken)) -and
                ($raceTokenNow -eq $script:raceForeignToken) -and ($secondMarker -eq "rechazado")
            ) "resultado=$raceRes; sigue=$raceStill; marcador ajeno intacto=$($raceTokenNow -eq $script:raceForeignToken); segundo marcador=$secondMarker"
            # Limpieza de la instancia "ajena" simulada por este ensayo, con su propio marcador
            $raceRemoved = $false
            if ($raceStill) { $raceRemoved = Remove-OwnedLocalDbInstance -SqlLocalDbExe $sqllocaldbExe -Name $raceName -Token $script:raceForeignToken }
            Assert-Check "LocalDB: la instancia simulada se borra solo con su propio marcador" ($raceRemoved -and -not ((Get-LocalDbInstances -SqlLocalDbExe $sqllocaldbExe) -contains $raceName))

            # Ronda 1 (bloqueante 1): caso '0|0' — otro proceso crea una instancia VACÍA y SIN marcador entre 'info' y 'create'
            # ('create' devuelve 0 y la consulta da 0|0): se detecta por la fecha de creación de su carpeta; no se marca ni se borra
            $emptyName = "GymPkgVacia_$(New-RandomInstanceSuffix)"
            $emptyRes = ""
            try {
                [void](New-OwnedEphemeralLocalDbInstance -SqlLocalDbExe $sqllocaldbExe -Name $emptyName -BeforeCreate {
                    param($n)
                    & $sqllocaldbExe create $n -s | Out-Null
                    if ($LASTEXITCODE -ne 0) { throw "No se pudo simular la instancia ajena vacía '$n' (código $LASTEXITCODE)." }
                    Start-Sleep -Seconds 2
                })
                $emptyRes = "adoptada"
            } catch { $emptyRes = $_.Exception.Message }
            $emptyStill = (Get-LocalDbInstances -SqlLocalDbExe $sqllocaldbExe) -contains $emptyName
            $emptyProbe = ""
            if ($emptyStill) {
                $emptyRows = Get-SqlRows "(localdb)\$emptyName" "master" "SELECT CAST((SELECT COUNT(*) FROM sys.databases WHERE database_id > 4) AS VARCHAR(10)) + '|' + CAST((SELECT COUNT(*) FROM sys.extended_properties WHERE class = 0 AND name = N'GymPkgOwnerToken') AS VARCHAR(10));"
                $emptyProbe = [string]$emptyRows[0]
            }
            $emptyRemovedByUs = if ($emptyStill) { Remove-OwnedLocalDbInstance -SqlLocalDbExe $sqllocaldbExe -Name $emptyName -Token ([Guid]::NewGuid().ToString("N")) } else { $true }
            Assert-Check "LocalDB: instancia ajena vacía y sin marcador (0|0) creada entre 'info' y 'create' se detecta por fecha de creación; no se marca ni se borra" (
                ($emptyRes -match 'anteriores a la creaci') -and $emptyStill -and ($emptyProbe -eq "0|0") -and (-not $emptyRemovedByUs) -and
                ((Get-LocalDbInstances -SqlLocalDbExe $sqllocaldbExe) -contains $emptyName)
            ) "resultado=$emptyRes; sigue=$emptyStill; bases|marcadores=$emptyProbe; borrada sin marcador=$emptyRemovedByUs"
            # Limpieza de la instancia simulada (la creó el propio ensayo como "ajena"): se marca y se borra por la vía segura
            if ($emptyStill) {
                $emptyToken = New-OwnedInstanceMarker -Name $emptyName
                Assert-Check "LocalDB: la instancia vacía simulada se borra solo con el marcador puesto por quien la creó" (Remove-OwnedLocalDbInstance -SqlLocalDbExe $sqllocaldbExe -Name $emptyName -Token $emptyToken)
            }

            Write-Host "  Instancia LocalDB efímera principal: $testInstance (secundaria: $otherInstance)" -ForegroundColor Cyan

            $dbName = Get-GymDatabaseName
            $preDbExists = [int](Invoke-SqlScalar $testInstance "master" "SELECT CASE WHEN DB_ID(N'$dbName') IS NULL THEN 0 ELSE 1 END;")
            Assert-Check "Instancia efímera arranca limpia (sin [$dbName] preexistente)" ($preDbExists -eq 0)
            if ($preDbExists -ne 0) { throw "La instancia efímera '$testInstance' no está limpia (ya contiene [$dbName]); el ensayo aborta sin tocarla." }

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
            Assert-Check "Base inicial histórica v1 creada (sin objetos/columnas de 001..005)" (
                [int](Invoke-SqlScalar $testInstance $histDb "SELECT CASE WHEN COL_LENGTH(N'dbo.Membresias', N'activa') IS NULL AND OBJECT_ID(N'dbo.Operadores') IS NULL AND COL_LENGTH(N'dbo.Pagos', N'ReferenciaOperacion') IS NULL AND OBJECT_ID(N'dbo.Asistencias') IS NULL AND COL_LENGTH(N'dbo.Pagos', N'MedioPago') IS NULL AND OBJECT_ID(N'dbo.ReferenciasCobroAnuladas') IS NULL THEN 1 ELSE 0 END;") -eq 1
            )
            Invoke-SqlNonQuery $testInstance $histDb @"
INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES (N'Mensual Ensayo', 1, 350.00, N'Meses'), (N'Anual Ensayo', 12, 3200.00, N'Meses');
INSERT INTO dbo.Miembros (nombre, telefono, estado, fechaRegistro, fechaInicio, fechaFin, idMembresia) VALUES (N'Socio Sintético', N'0000000000', N'Activo', '2026-01-01', '2026-01-01', '2026-02-01', 1);
INSERT INTO dbo.Pagos (IdMembresia, Fecha, Monto) VALUES (1, '2026-01-01', 350.00), (2, '2026-01-02', 3200.00);
INSERT INTO dbo.Visitas (nombre, fecha, precio) VALUES (N'Visita Sintética', '2026-01-03', 50.00);
"@
            $migrationFiles = @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot "database\migrations") -Filter "*.sql" | Sort-Object Name)
            $histFirst = $null; $curFirst = $null
            $curSinMigrar = Get-SchemaLines $testInstance $curDb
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
            $difLimpio = Compare-Lines $curSinMigrar $curSchema
            Assert-Check "Paridad: SistemaGimnasio.sql ya contiene todo lo que crean las migraciones, incluido el texto de los procedimientos (#69)" ([string]::IsNullOrEmpty($difLimpio)) $(if ($difLimpio) { "Diferencias: $difLimpio" } else { "sin cambios al migrar" })
            # Control de la comparación: ignora los finales de línea y detecta cambios mínimos del cuerpo (lógica, espacios en un literal, acentos).
            $moduloControl = "usp_SesionOperador_VerificarVigente"
            $defControl = Get-ModuleDefinition $testInstance $curDb $moduloControl
            $alterControl = { param([string]$Texto) Invoke-SqlNonQuery $testInstance $curDb ([regex]::Replace($Texto, 'CREATE\s+(OR\s+ALTER\s+)?PROCEDURE', 'CREATE OR ALTER PROCEDURE')) }
            $variantes = [ordered]@{
                "finales de línea" = @{ Texto = $(if ($defControl.Contains("`r`n")) { $defControl.Replace("`r`n", "`n") } else { $defControl.Replace("`n", "`r`n") }); Difiere = $false }
                "lógica" = @{ Texto = $defControl.Replace("@Expira <= @Ahora", "@Expira < @Ahora"); Difiere = $true }
                "espacio en un literal" = @{ Texto = $defControl.Replace("cuenta inactiva", "cuenta  inactiva"); Difiere = $true }
                "acento" = @{ Texto = $defControl.Replace("sesión", "sesion"); Difiere = $true }
            }
            $controlFallos = @()
            foreach ($v in $variantes.Keys) {
                if ($variantes[$v].Texto -ceq $defControl) { $controlFallos += "$v (la variante no cambia nada)"; continue }
                & $alterControl $variantes[$v].Texto
                $esquemaVariante = Get-SchemaLines $testInstance $curDb
                $difVariante = @(Compare-Object -ReferenceObject @($curSchema) -DifferenceObject @($esquemaVariante))
                $esperadas = if ($variantes[$v].Difiere) { 2 } else { 0 }
                if ($difVariante.Count -ne $esperadas -or @($difVariante | Where-Object { $_.InputObject -notlike "MOD|$moduloControl|*" }).Count -ne 0) { $controlFallos += "$v (diferencias=$($difVariante.Count), esperadas=$esperadas)" }
            }
            & $alterControl $defControl
            $esquemaRestaurado = Get-SchemaLines $testInstance $curDb
            $restaurado = [string]::IsNullOrEmpty((Compare-Lines $curSchema $esquemaRestaurado))
            Assert-Check "Control de paridad: los finales de línea no cuentan y un cambio real del cuerpo (lógica, espacio en literal, acento) se detecta (#69)" (($controlFallos.Count -eq 0) -and $restaurado) $(if ($controlFallos.Count) { $controlFallos -join '; ' } else { "$($variantes.Count) variantes de $moduloControl" })
            $dataKept = Get-SqlRows $testInstance $histDb "SELECT CAST((SELECT COUNT(*) FROM dbo.Membresias) AS VARCHAR(10)) + '|' + CAST((SELECT COUNT(*) FROM dbo.Miembros) AS VARCHAR(10)) + '|' + CAST((SELECT COUNT(*) FROM dbo.Pagos) AS VARCHAR(10)) + '|' + CAST((SELECT COUNT(*) FROM dbo.Visitas) AS VARCHAR(10)) + '|' + CAST((SELECT SUM(Monto) FROM dbo.Pagos) AS VARCHAR(20));"
            Assert-Check "Migraciones conservan los datos de la base inicial" ($dataKept[0] -eq "2|1|2|1|3550.00") "Membresias|Miembros|Pagos|Visitas|SumaPagos = $($dataKept[0])"

            # 005_comprobantes: pagos nuevos deben incluir MedioPago/OperadorId/OperadorUsuario; los legados previos se conservan sin folio
            $pago005Rejected = $false
            try {
                Invoke-SqlNonQuery $testInstance $histDb "INSERT INTO dbo.Pagos (IdMembresia, Fecha, Monto) VALUES (1, '2026-01-05', 350.00);"
            } catch {
                $pago005Rejected = ($_.Exception.Message -match 'CK_Pagos_Comprobante_Obligatorio')
            }
            Invoke-SqlNonQuery $testInstance $histDb "INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) VALUES (N'ensayo_op', N'Operador Sintético', N'recepcion', N'hash_sintetico', N'sal_sintetica');"
            $folio005 = [string](Invoke-SqlScalar $testInstance $histDb @"
DECLARE @OpId BIGINT = (SELECT id FROM dbo.Operadores WHERE usuario = N'ensayo_op');
INSERT INTO dbo.Pagos (IdMembresia, IdMiembro, Fecha, Monto, MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico)
VALUES (1, 1, '2026-01-05', 350.00, N'Efectivo', @OpId, N'ensayo_op', N'Operador Sintético');
SELECT FolioComprobante FROM dbo.Pagos WHERE id = SCOPE_IDENTITY();
"@)
            # 014: los pagos de la base inicial y el que se acaba de insertar sin la columna (como una aplicación anterior) son de un periodo.
            $periodos014 = [string](Invoke-SqlScalar $testInstance $histDb "SELECT CONCAT(COUNT(*), N'|', MIN(Periodos), N'|', MAX(Periodos)) FROM dbo.Pagos;")
            Assert-Check "Migración 014: los pagos anteriores y los de una aplicación que no conoce la columna quedan con un periodo (#60)" ($periodos014 -eq "3|1|1") "pagos|mín|máx = $periodos014"
            $legacyNullFolios = [int](Invoke-SqlScalar $testInstance $histDb "SELECT COUNT(*) FROM dbo.Pagos WHERE id <= 2 AND FolioComprobante IS NULL;")
            Assert-Check "Migración 005 activa: rechaza pago nuevo sin MedioPago/OperadorId y genera FolioComprobante en pago válido (legados conservados)" (
                $pago005Rejected -and ($folio005 -match '^COMP-\d{6}$') -and ($legacyNullFolios -eq 2)
            ) "rechazado=$pago005Rejected; folio=$folio005; legadosSinFolio=$legacyNullFolios"

            # #78: hueco en la numeración. Con las funciones reales de Install-Gym.ps1, un paquete con la 012 y sin la 011 se aplica y
            # registra 12; después se admite el que trae ambas y ejecuta la 011, y se rechaza el que solo llega a la 011.
            $astInstalador = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $RepoRoot "scripts\Install-Gym.ps1"), [ref]$null, [ref]$null)
            $funcionesHueco = @($astInstalador.FindAll({ param($n) ($n -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($n.Name -in @("Invoke-Migrations", "Assert-PackageMigrationsNotOlder")) }, $true) | ForEach-Object { $_.Extent.Text })
            $bloqueoHueco = Enter-GymMigrationLock -ServerInstance $testInstance -Database $histDb
            $instaladorHueco = New-Module -ArgumentList $sqlcmdExe, $testInstance, $histDb, $bloqueoHueco -ScriptBlock ([scriptblock]::Create(
                "param(`$Exe, `$Inst, `$Db, `$Lock)`n`$script:SqlcmdExe = `$Exe; `$script:ServerInstance = `$Inst; `$script:DatabaseName = `$Db; `$script:MigrationLock = `$Lock`n" + ($funcionesHueco -join "`n")))
            $paquetesHueco = @{}
            foreach ($caso in @("sin011", "con011y012", "solo011")) {
                $paquetesHueco[$caso] = Join-Path $workRoot "hueco-$caso"
                $dirHueco = Join-Path $paquetesHueco[$caso] "database\migrations"
                New-Item -ItemType Directory -Path $dirHueco -Force | Out-Null
                $migrationFiles | Where-Object { ([int]$_.Name.Substring(0, 3) -le 10) -or (($_.Name -like "012_*") -and ($caso -ne "solo011")) } | Copy-Item -Destination $dirHueco
                if ($caso -ne "sin011") { Write-Utf8File (Join-Path $dirHueco "011_ensayo_tardia.sql") "IF OBJECT_ID(N'dbo.EnsayoTardia') IS NULL CREATE TABLE dbo.EnsayoTardia (id INT NOT NULL);`nGO`n" $true }
            }
            $aplicarHueco = { param($Raiz) Assert-PackageMigrationsNotOlder -PackageRoot $Raiz; Invoke-Migrations -PackageRoot $Raiz }
            $estadoHueco = { "$(Get-GymDatabaseMigrationNumber -SqlcmdExe $sqlcmdExe -ServerInstance $testInstance -Database $histDb)|$(Invoke-SqlScalar $testInstance $histDb "SELECT CASE WHEN OBJECT_ID(N'dbo.EnsayoTardia') IS NULL THEN 0 ELSE 1 END;")" }
            $errorHueco = ""; $rechazoHueco = ""; $hueco1 = ""; $hueco2 = ""
            try {
                [void](& $instaladorHueco $aplicarHueco $paquetesHueco["sin011"]); $hueco1 = & $estadoHueco
                [void](& $instaladorHueco $aplicarHueco $paquetesHueco["con011y012"]); $hueco2 = & $estadoHueco
            } catch { $errorHueco = $_.Exception.Message }
            try { [void](& $instaladorHueco $aplicarHueco $paquetesHueco["solo011"]) } catch { $rechazoHueco = $_.Exception.Message }
            $bloqueoHueco.Dispose()
            Assert-Check "Instalador: la 012 se aplica sin la 011, un paquete posterior con ambas aplica la 011 y uno que solo llega a la 011 se rechaza (#78)" (
                ($funcionesHueco.Count -eq 2) -and ($hueco1 -eq "12|0") -and ($hueco2 -eq "12|1") -and ($rechazoHueco -match 'paquete es anterior a la base')
            ) "nivel|011 aplicada: $hueco1 -> $hueco2; error=[$errorHueco]; rechazo=[$rechazoHueco]"

            # #83: evidencia en la propia base, con el módulo real y sin instalar nada (rápido)
            $ev83 = Enter-GymMigrationLock -ServerInstance $testInstance -Database $curDb
            try {
                $marca83 = [Guid]::NewGuid().ToString("D")
                $sqlMarca83 = Get-GymDatabaseMarkSql -Marker $marca83
                $nueva83 = { (Get-GymDatabaseChanges -Connection $ev83 -Database $curDb -Marker $marca83 -Level "$nivelEv83" -NewDatabase) -join "; " }
                $previa83 = { (Get-GymDatabaseChanges -Connection $ev83 -Database $curDb -Marker $marca83 -Level "$nivelEv83") -join "; " }
                $nivelEv83 = [string](Invoke-SqlScalar $testInstance $curDb "SELECT CAST(value AS NVARCHAR(20)) FROM sys.extended_properties WHERE class = 0 AND name = N'GymMigracionAplicada';")
                [void](Invoke-GymLockedScript -Connection $ev83 -Database $curDb -Query $sqlMarca83)
                $casos83 = [ordered]@{}
                $casos83["nueva sin datos: se puede eliminar"] = ((& $nueva83) -eq "")
                $casos83["sin cambios: se puede restaurar"] = ((& $previa83) -eq "")
                Invoke-SqlNonQuery $testInstance $curDb "CREATE TABLE dbo.EnsayoTablaNueva (id INT NOT NULL); INSERT INTO dbo.EnsayoTablaNueva VALUES (1);"
                $casos83["una tabla que crea una migración no cuenta como cambio"] = ((& $previa83) -eq "")
                Invoke-SqlNonQuery $testInstance $curDb "DROP TABLE dbo.EnsayoTablaNueva; UPDATE dbo.VersionHuellas SET Version = Version + 1;"
                $casos83["VersionHuellas.Version"] = ((& $previa83) -eq "dbo.VersionHuellas tiene filas modificadas")
                Invoke-SqlNonQuery $testInstance $curDb "UPDATE dbo.VersionHuellas SET Version = Version - 1;"
                $casos83["deshacer la edición devuelve la misma huella"] = ((& $previa83) -eq "")
                foreach ($alta in @(
                        @("dbo.Operadores", "INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) VALUES (N'ev83', N'Ensayo', N'recepcion', N'h', N's');"),
                        @("dbo.Miembros", "INSERT INTO dbo.Miembros (nombre, telefono, estado, fechaRegistro, fechaInicio, fechaFin) VALUES (N'Ensayo', N'0', N'Activo', '2026-01-01', '2026-01-01', '2026-02-01');"),
                        @("dbo.ConfiguracionGimnasio", "INSERT INTO dbo.ConfiguracionGimnasio (Clave, Valor) VALUES (N'Ensayo83', N'1');"))) {
                    Invoke-SqlNonQuery $testInstance $curDb $alta[1]
                    $casos83["con filas en $($alta[0]): ni eliminar ni restaurar"] = ((& $nueva83) -match [regex]::Escape($alta[0])) -and ((& $previa83) -match [regex]::Escape($alta[0]))
                    Invoke-SqlNonQuery $testInstance $curDb "DELETE FROM $($alta[0]);"
                }
                # Ediciones: mismas filas y misma identidad. Huella larga que solo cambia al final (más allá de los 4000 caracteres).
                Invoke-SqlNonQuery $testInstance $curDb "INSERT INTO dbo.Miembros (nombre, telefono, estado, fechaRegistro, fechaInicio, fechaFin, huella) SELECT CONCAT(N'Socio ', n), N'0', N'Activo', '2026-01-01', '2026-01-01', '2026-02-01', REPLICATE(CAST(N'A' AS NVARCHAR(MAX)), 9000) FROM (VALUES (1), (2)) AS v(n);"
                [void](Invoke-GymLockedScript -Connection $ev83 -Database $curDb -Query $sqlMarca83)
                foreach ($edicion in @(
                        @("vigencia corregida", "fechaFin = '2026-03-01'", "fechaFin = '2026-02-01'"),
                        @("huella reemplazada", "huella = REPLICATE(CAST(N'A' AS NVARCHAR(MAX)), 8999) + N'B'", "huella = REPLICATE(CAST(N'A' AS NVARCHAR(MAX)), 9000)"),
                        @("dato vaciado", "telefono = NULL", "telefono = N'0'"))) {
                    Invoke-SqlNonQuery $testInstance $curDb "UPDATE dbo.Miembros SET $($edicion[1]) WHERE nombre = N'Socio 1';"
                    $casos83["edición: $($edicion[0])"] = ((& $previa83) -match 'dbo\.Miembros tiene filas modificadas')
                    if ($edicion[0] -eq "vigencia corregida") {
                        $casos83["mientras la propia operación migra, con la base cerrada, una edición no cuenta"] = ((Get-GymDatabaseChanges -Connection $ev83 -Database $curDb -Marker $marca83 -Level "$nivelEv83" -RowsOnly).Count -eq 0)
                    }
                    Invoke-SqlNonQuery $testInstance $curDb "UPDATE dbo.Miembros SET $($edicion[2]) WHERE nombre = N'Socio 1'; UPDATE dbo.VersionHuellas SET Version = 1;"
                }
                [void](Invoke-GymLockedScript -Connection $ev83 -Database $curDb -Query $sqlMarca83)
                Invoke-SqlNonQuery $testInstance $curDb "INSERT INTO dbo.Miembros (nombre, telefono, estado, fechaRegistro, fechaInicio, fechaFin) VALUES (N'Ensayo', N'0', N'Activo', '2026-01-01', '2026-01-01', '2026-02-01'); DELETE FROM dbo.Miembros WHERE nombre = N'Ensayo';"
                $casos83["alta y baja posterior: también consta"] = ((& $previa83) -match 'dbo\.Miembros tuvo altas')
                Invoke-SqlNonQuery $testInstance $curDb "DELETE FROM dbo.Miembros;"
                [void](Invoke-GymLockedScript -Connection $ev83 -Database $curDb -Query $sqlMarca83)
                Set-GymDatabaseMigrationNumber -SqlcmdExe $sqlcmdExe -ServerInstance $testInstance -Database $curDb -Number 777
                $casos83["otro nivel de migraciones"] = ((& $nueva83) -match "'777'") -and ((& $previa83) -match "'777'" -or $nivelEv83 -eq "777")
                if ($nivelEv83) { Set-GymDatabaseMigrationNumber -SqlcmdExe $sqlcmdExe -ServerInstance $testInstance -Database $curDb -Number ([int]$nivelEv83) } else { Invoke-SqlNonQuery $testInstance $curDb "EXEC sys.sp_dropextendedproperty @name = N'GymMigracionAplicada';" }
                [void](Invoke-GymLockedScript -Connection $ev83 -Database $curDb -Query (Get-GymDatabaseMarkSql -Marker ([Guid]::NewGuid())))
                $casos83["marca de otra operación"] = ((& $nueva83) -match 'ya no lleva la marca') -and ((& $previa83) -match 'ya no lleva la marca')
                [void](Invoke-GymLockedScript -Connection $ev83 -Database $curDb -Query $sqlMarca83)

                # Sin permiso sobre msdb (fallo simulado de esa consulta) y con la base intacta: «no se puede comprobar», nunca vía libre
                $fnBloqueo83 = @($astInstalador.FindAll({ param($n) ($n -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($n.Name -eq "Get-DiscardBlocker") }, $true))[0].Extent.Text
                $sinMsdb83 = New-Module -ArgumentList $testInstance, $curDb, $ev83 -ScriptBlock ([scriptblock]::Create(
                    "param(`$Inst, `$Db, `$Lock)`n`$script:ServerInstance = `$Inst; `$script:DatabaseName = `$Db; `$script:MigrationLock = `$Lock`nfunction Get-GymLaterDatabaseActivity { throw 'SELECT denegado en msdb' }`n" + $fnBloqueo83))
                $opEv83 = @{ tipo = "actualizacion"; baseNueva = $false; marcaBase = $marca83; nivelDestino = $nivelEv83; respaldoRecuperacion = @{ backupSetGuid = $marca83 } }
                $casos83["msdb sin permisos"] = ((& $sinMsdb83 { param($o) Get-DiscardBlocker -Op $o } $opEv83) -match 'no se puede comprobar.*denegado en msdb')
            } finally { $ev83.Dispose() }
            $fallos83 = @($casos83.Keys | Where-Object { -not $casos83[$_] })
            Assert-Check "Evidencia en la propia base: marca, nivel y contenido deciden si se puede restaurar o eliminar, sin depender de msdb (#83)" ($casos83.Count -eq 16 -and $fallos83.Count -eq 0) $(if ($fallos83.Count) { "fallan: " + ($fallos83 -join "; ") } else { "$($casos83.Count) casos" })

            Assert-Check "sqlcmd usa la espera de conexión ampliada del ensayo (fallo pasajero [258] de LocalDB)" (
                (Get-GymSqlScalar -SqlcmdExe $sqlcmdExe -ServerInstance $testInstance -Query "SELECT N'`$(SQLCMDLOGINTIMEOUT)';") -eq "60")

            # #111: el acceso de una base solo cambia si la instancia y la base son las de la operación, y no se da por reabierta si no lo está
            $fn111 = @($astInstalador.FindAll({ param($n) ($n -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and
                ($n.Name -in @("Get-OperationTargetMismatch", "Get-OperationFamilyGuid", "Set-DatabaseAccess", "Get-DatabaseStateAdvice", "Open-DatabaseAfterStop", "Assert-OperationDatabaseReady", "Get-RollbackScope", "Get-InstallRootLockKey", "Test-OperationTouchedSql", "Get-OperationSqlPhase", "Invoke-PendingOperationRecovery")) }, $true) | ForEach-Object { $_.Extent.Text })
            $bloqueo111 = Enter-GymMigrationLock -ServerInstance $testInstance -Database $curDb
            try {
                $base111 = "param(`$Inst, `$Db, `$Lock)`n`$script:ServerInstance = `$Inst; `$script:DatabaseName = `$Db; `$script:MigrationLock = `$Lock`nfunction Enter-MigrationLock { }`nfunction Save-JsonFile { }`n" + ($fn111 -join "`n") +
                    "`nExport-ModuleMember -Function @()" # sin esto, New-Module publicaría estas funciones en todo el ensayo
                $instalador111 = New-Module -ArgumentList $testInstance, $curDb, $bloqueo111 -ScriptBlock ([scriptblock]::Create($base111))
                $abrir111 = { param($Estado) Open-DatabaseAfterStop -State $Estado -StatePath "sin-archivo" }
                $cerrar111 = { param($Estado) try { Set-DatabaseAccess -State $Estado -StatePath "sin-archivo" -Access "RESTRICTED_USER"; "" } catch { $_.Exception.Message } }
                $info111 = Get-GymSqlInstanceInfo -ServerInstance $testInstance -Database $curDb
                $estado111 = { param([string]$Servidor, [string]$Familia, [bool]$Cerrada = $true)
                    @{ respaldoPrevioMigracion = $null; operacionEnCurso = @{ tipo = "actualizacion"; servidorSql = "original"; serverName = $Servidor; familyGuid = $Familia; respaldoRecuperacion = $null; accesoRestringido = $Cerrada; restauracionIniciada = $false } } }
                $acceso111 = { [string](Get-GymSqlInstanceInfo -ServerInstance $testInstance -Database $curDb).UserAccess }
                $casos111 = [ordered]@{}
                $e = & $estado111 "OTRO\SQL" $info111.FamilyGuid $false
                $casos111["cerrar en otra instancia: no la toca ni lo anota"] = ((& $instalador111 $cerrar111 $e) -match 'la instancia conectada es') -and ((& $acceso111) -eq "MULTI_USER") -and -not $e.operacionEnCurso.accesoRestringido
                $e = & $estado111 $info111.ServerName $info111.FamilyGuid $false
                $casos111["cerrar en la suya"] = ((& $instalador111 $cerrar111 $e) -eq "") -and ((& $acceso111) -eq "RESTRICTED_USER") -and $e.operacionEnCurso.accesoRestringido
                foreach ($ajeno in @(
                        @("otra instancia", "OTRO\SQL", $info111.FamilyGuid, 'la instancia conectada es'),
                        @("otra base", $info111.ServerName, [Guid]::NewGuid().ToString("D"), 'es otra base'),
                        @("identidad sin registrar", $info111.ServerName, "", 'no se puede comprobar que sea la base'))) {
                    $e = & $estado111 $ajeno[1] $ajeno[2]
                    $aviso = & $instalador111 $abrir111 $e
                    $casos111["reabrir con $($ajeno[0]): no la toca, lo dice y conserva la marca"] = ($aviso -match $ajeno[3]) -and ($aviso -notmatch 'sqlcmd') -and ((& $acceso111) -eq "RESTRICTED_USER") -and $e.operacionEnCurso.accesoRestringido
                }
                $e = & $estado111 $info111.ServerName ""
                $e.operacionEnCurso.respaldoRecuperacion = @{ familyGuid = $info111.FamilyGuid }
                $casos111["operación anterior a #111: vale la identidad de su respaldo"] = ((& $instalador111 $abrir111 $e) -eq "") -and ((& $acceso111) -eq "MULTI_USER") -and -not $e.operacionEnCurso.accesoRestringido

                # Sin la base (renombrada o eliminada entre medias): no cuenta como reabierta ni permite completar
                $ausente111 = New-Module -ArgumentList $testInstance, "${curDb}_ausente", $bloqueo111 -ScriptBlock ([scriptblock]::Create($base111))
                $e = & $estado111 $info111.ServerName $info111.FamilyGuid
                $casos111["reabrir una base que no se encuentra: conserva la marca y dice el siguiente paso"] = ((& $ausente111 $abrir111 $e) -match 'No se encuentra la base.*no se da por reabierta.*repita Install-Gym\.ps1 -RecoverOnly') -and $e.operacionEnCurso.accesoRestringido
                $casos111["completar con una base que no se encuentra: se conserva"] = ((& $ausente111 { param($Estado) try { Assert-OperationDatabaseReady -State $Estado -StatePath "sin-archivo"; "" } catch { $_.Exception.Message } } (& $estado111 $info111.ServerName $info111.FamilyGuid)) -match 'no se da por completada.*No se encuentra la base')
                # Qué hacer si de verdad ya no existe (-RecoverOnly -SkipDatabase): al deshacer y, con la recuperación real, al completar hacia delante
                $conservada111 = New-Module -ArgumentList $testInstance, "${curDb}_ausente", $bloqueo111 -ScriptBlock ([scriptblock]::Create($base111 +
                    "`n`$script:SkipDatabase = `$true; `$script:RecoverOnly = `$true; `$script:OperationFormat = 1`nfunction Write-Step { }`nfunction Test-AllMovesDone { `$true }`nfunction Get-AppRealVersion { 'destino' }`nfunction Complete-Operation { throw 'se dio por completada' }"))
                $adelante111 = { param($Estado) try { Invoke-PendingOperationRecovery -State $Estado -StatePath "sin-archivo" -InstallRootPath "sin-raiz" -AppDir "sin-app" } catch { $_.Exception.Message } }
                foreach ($caso in @(
                        @("al deshacer una reversión sin RESTORE", "reversion", $false, $false, $abrir111),
                        @("al deshacer una reversión con el RESTORE iniciado", "reversion", $true, $false, $abrir111),
                        @("al deshacer una actualización", "actualizacion", $false, $false, $abrir111),
                        @("al completar una reversión hacia delante", "reversion", $true, $false, $adelante111),
                        @("al completar una actualización hacia delante", "actualizacion", $false, $false, $adelante111),
                        @("al completar hacia delante con una base creada por la operación", "instalacion", $false, $true, $adelante111),
                        @("al deshacer una base creada por la operación", "instalacion", $false, $true, $abrir111))) {
                    $haciaDelante = $caso[4] -eq $adelante111
                    $e = & $estado111 $info111.ServerName $info111.FamilyGuid
                    $e.operacionEnCurso += @{ marcaBase = "m"; formatoOperacion = 1; afectaSql = $true; baseConservada = $true; baseNueva = $caso[3]
                        faseAlCompensar = "migrando"; fase = $(if ($haciaDelante) { "app_activada" } else { "compensacion_incompleta" }) }
                    $e.operacionEnCurso.tipo = $caso[1]
                    $e.operacionEnCurso.restauracionIniciada = $caso[2]
                    if (-not $caso[3]) { $e.operacionEnCurso.respaldoRecuperacion = @{ archivo = "C:\Respaldos\operacion.bak"; familyGuid = $info111.FamilyGuid } }
                    $aviso = [string](& $conservada111 $caso[4] $e)
                    $daPorEliminada = $caso[3] -and -not $haciaDelante
                    $casos111["base inexistente $($caso[0]): solo promete lo que -RecoverOnly hace"] = ($aviso -match 'No se encuentra la base') -and
                        (($aviso -match 'no se da por completada') -eq $haciaDelante) -and ($aviso -notmatch 'vuelve al respaldo') -and
                        (($aviso -match 'sin -SkipDatabase: la creó esta operación y la da por eliminada') -eq $daPorEliminada) -and
                        (($aviso -match 'restaure a mano, con ese nombre, un respaldo de esta misma base .*se rechaza.*y repita ese mismo comando') -ne $daPorEliminada) -and
                        (($aviso -match "'C:\\Respaldos\\operacion\.bak' guarda su estado anterior") -ne $caso[3])
                }

                # La base se sustituye justo después de comprobarla en otra conexión (esa consulta miente): decide el lote que hace el ALTER
                $e = & $estado111 $info111.ServerName ([Guid]::NewGuid().ToString("D")) $false
                $sustituida111 = New-Module -ArgumentList $testInstance, $curDb, $bloqueo111 -ScriptBlock ([scriptblock]::Create($base111 +
                    "`nfunction Get-GymSqlInstanceInfo { [PSCustomObject]@{ ServerName = '$($info111.ServerName)'; DatabaseExists = `$true; DatabaseStatus = 'ONLINE'; UserAccess = 'MULTI_USER'; FamilyGuid = '$($e.operacionEnCurso.familyGuid)'; IdentityError = '' } }"))
                $casos111["la identidad se comprueba en el mismo lote que el ALTER"] = ((& $sustituida111 $cerrar111 $e) -match 'es otra base') -and ((& $acceso111) -eq "MULTI_USER") -and -not $e.operacionEnCurso.accesoRestringido

                # Dar por completada una operación interrumpida exige su base ONLINE y abierta; si no, la excepción dice el siguiente paso
                $lista111 = { param($Estado) try { Assert-OperationDatabaseReady -State $Estado -StatePath "sin-archivo"; "" } catch { $_.Exception.Message } }
                $casos111["completar con la base lista"] = ((& $instalador111 $lista111 (& $estado111 $info111.ServerName $info111.FamilyGuid $false)) -eq "")
                $casos111["completar con otra base: se conserva"] = ((& $instalador111 $lista111 (& $estado111 $info111.ServerName ([Guid]::NewGuid().ToString("D")) $false)) -match 'no se da por completada.*es otra base')
                Invoke-SqlNonQuery $testInstance "master" "ALTER DATABASE [$curDb] SET RESTRICTED_USER WITH ROLLBACK IMMEDIATE;"
                $casos111["completar con la base cerrada por otro: se conserva y no la abre"] = ((& $instalador111 $lista111 (& $estado111 $info111.ServerName $info111.FamilyGuid $false)) -match 'no la cerr. esta operaci.n') -and ((& $acceso111) -eq "RESTRICTED_USER")
                $casos111["completar con la base que cerró la operación: la reabre"] = ((& $instalador111 $lista111 (& $estado111 $info111.ServerName $info111.FamilyGuid)) -eq "") -and ((& $acceso111) -eq "MULTI_USER")
                Invoke-SqlNonQuery $testInstance "master" "ALTER DATABASE [$curDb] SET OFFLINE WITH ROLLBACK IMMEDIATE;"
                try {
                    $e = & $estado111 $info111.ServerName $info111.FamilyGuid
                    $avisos111 = @((& $instalador111 $abrir111 $e), (& $instalador111 $lista111 (& $estado111 $info111.ServerName $info111.FamilyGuid $false)))
                    $casos111["OFFLINE: conserva la marca y solo propone ponerla en línea y repetir"] = $e.operacionEnCurso.accesoRestringido -and
                        (@($avisos111 | Where-Object { ($_ -match 'base correcta') -and ($_ -match '-Q "ALTER DATABASE \[\w+\] SET ONLINE;" y repita Install-Gym\.ps1 -RecoverOnly') -and ($_ -notmatch 'MULTI_USER') }).Count -eq 2)
                } finally { Invoke-SqlNonQuery $testInstance "master" "ALTER DATABASE [$curDb] SET ONLINE;" }

                # El código de -ConfirmarPerdidaDatos cambia con la operación, el respaldo o el puesto, y no con nada más
                $foto111 = "nivel=12;fork=|dbo.Pagos=1:1:00AA;"
                $codigo111 = { param([string]$Marca = "m", [string]$Set = "s", [string]$Sha = "h", [string]$Raiz = "C:\Gimnasio", [string]$Destino = "1.0")
                    $alcance = & $instalador111 { param($d, $b, $r) Get-RollbackScope -FromVersion "2.0" -ToVersion $d -Backup $b -InstallRootPath $r } $Destino @{ marca = $Marca; backupSetGuid = $Set; sha256 = $Sha } $Raiz
                    Get-GymDatabaseSnapshotCode -Photo $foto111 -Scope $alcance }
                $equipo111 = $env:COMPUTERNAME
                try { $env:COMPUTERNAME = "OTRO-PUESTO"; $codigoOtroPuesto111 = & $codigo111 } finally { $env:COMPUTERNAME = $equipo111 }
                $codigos111 = @((& $codigo111), (& $codigo111 -Marca "m2"), (& $codigo111 -Set "s2"), (& $codigo111 -Sha "h2"), (& $codigo111 -Raiz "C:\Otra"), (& $codigo111 -Destino "1.1"), $codigoOtroPuesto111)
                $casos111["código distinto por operación, respaldo y puesto"] = (@($codigos111 | Select-Object -Unique).Count -eq 7) -and (@($codigos111 | Where-Object { $_ -notmatch '^[0-9A-F]{12}$' }).Count -eq 0)
                $casos111["código estable entre mostrarlo y usarlo"] = ((& $codigo111 -Raiz "c:\gimnasio\") -eq $codigos111[0])
            } finally { $bloqueo111.Dispose() }
            $fallos111 = @($casos111.Keys | Where-Object { -not $casos111[$_] })
            Assert-Check "Acceso a la base y código de -ConfirmarPerdidaDatos atados a la operación (#111)" ($casos111.Count -eq 23 -and $fallos111.Count -eq 0) $(if ($fallos111.Count) { "fallan: " + ($fallos111 -join "; ") } else { "$($casos111.Count) casos" })

            # #83 (2): corte de la conexión DURANTE un lote de la migración: ese lote se aborta y ni el siguiente GO ni la siguiente migración corren
            $raizCorte83 = Join-Path $workRoot "corte-en-lote"
            New-Item -ItemType Directory -Path (Join-Path $raizCorte83 "database\migrations") -Force | Out-Null
            Write-Utf8File (Join-Path $raizCorte83 "database\migrations\901_larga.sql") "CREATE TABLE dbo.EnsayoCorte (paso INT NOT NULL);`nGO`nINSERT INTO dbo.EnsayoCorte VALUES (1);`nWAITFOR DELAY '00:01:00';`nINSERT INTO dbo.EnsayoCorte VALUES (2);`nGO`nINSERT INTO dbo.EnsayoCorte VALUES (3);`nGO`n" $true
            Write-Utf8File (Join-Path $raizCorte83 "database\migrations\902_siguiente.sql") "INSERT INTO dbo.EnsayoCorte VALUES (4);`nGO`n" $true
            $psCorte83 = [PowerShell]::Create()
            try {
                [void]$psCorte83.AddScript({
                    param($Modulo, $Funciones, $Exe, $Inst, $Db, $Raiz)
                    $ErrorActionPreference = "Stop"
                    Import-Module $Modulo -Force
                    . ([scriptblock]::Create($Funciones))
                    $script:SqlcmdExe = $Exe; $script:ServerInstance = $Inst; $script:DatabaseName = $Db
                    $script:MigrationLock = Enter-GymMigrationLock -ServerInstance $Inst -Database $Db
                    try { [void](Invoke-Migrations -PackageRoot $Raiz); "terminó" } catch { $_.Exception.Message } finally { $script:MigrationLock.Dispose() }
                }).AddArgument($modulePath).AddArgument($funcionesHueco -join "`n").AddArgument($sqlcmdExe).AddArgument($testInstance).AddArgument($curDb).AddArgument($raizCorte83)
                $asyncCorte83 = $psCorte83.BeginInvoke()
                $spidCorte83 = 0
                $limiteCorte83 = (Get-Date).AddSeconds(45)
                while ($spidCorte83 -eq 0 -and -not $asyncCorte83.IsCompleted -and (Get-Date) -lt $limiteCorte83) {
                    $spidCorte83 = [int](Invoke-SqlScalar $testInstance "master" "SELECT ISNULL(MAX(session_id), 0) FROM sys.dm_exec_requests WHERE wait_type = N'WAITFOR' AND database_id = DB_ID(N'$curDb');")
                    if ($spidCorte83 -eq 0) { Start-Sleep -Milliseconds 200 }
                }
                if ($spidCorte83 -ne 0) { Invoke-SqlNonQuery $testInstance "master" "KILL $spidCorte83;" }
                $salidaCorte83 = [string](@($psCorte83.EndInvoke($asyncCorte83)) | Select-Object -Last 1)
            } finally { $psCorte83.Dispose() }
            $pasosCorte83 = (Get-SqlRows $testInstance $curDb "SELECT paso FROM dbo.EnsayoCorte ORDER BY paso;") -join ","
            Invoke-SqlNonQuery $testInstance $curDb "DROP TABLE dbo.EnsayoCorte;"
            Assert-Check "Corte durante un lote de la migración: se aborta ahí y no se ejecutan ni el siguiente GO ni la siguiente migración (#83)" (
                ($spidCorte83 -ne 0) -and ($pasosCorte83 -eq "1") -and ($salidaCorte83 -match 'Se perdi. el bloqueo de migraci.n')
            ) "sesión cortada=$spidCorte83; pasos aplicados=[$pasosCorte83]; salida=[$salidaCorte83]"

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
            # Item 5: la verificación del paquete ocurre antes de cualquier cambio en el puesto
            $freshRoot = Join-Path $workRoot "instalacion-no-creada"
            $rFresh = Invoke-ChildScript $installScript @("-InstallRoot", $freshRoot, "-ServerInstance", $testInstance, "-SqlcmdPath", $sqlcmdExe, "-PackagePath", $zipNoSha, "-BackupDirectory", (Join-Path $workRoot "respaldos-no-creados"), "-VendorSdkPath", $sdkDir, "-InitializeDatabase")
            Assert-Check "Paquete .zip sin .sha256 verificado ANTES de tocar el puesto: no crea InstallRoot ni BackupDirectory" (
                ($rFresh.ExitCode -eq 1) -and ($rFresh.Output -match '\.sha256') -and -not (Test-Path -LiteralPath $freshRoot) -and -not (Test-Path -LiteralPath (Join-Path $workRoot "respaldos-no-creados"))
            ) "código $($rFresh.ExitCode)"
            $sddlBeforeNoSha = (Get-Acl -LiteralPath $installRoot).Sddl
            $r = Invoke-ChildScript $installScript ($baseArgs + @("-PackagePath", $zipNoSha, "-BackupDirectory", $backupDir, "-VendorSdkPath", $sdkDir, "-InitializeDatabase"))
            $sddlAfterNoSha = (Get-Acl -LiteralPath $installRoot).Sddl
            $childrenAfterNoSha = @(Get-ChildItem -LiteralPath $installRoot -Force)
            Assert-Check "Falla cerrada: paquete .zip sin archivo .sha256 publicado (sin carpetas nuevas ni cambios de ACL en InstallRoot)" (
                ($r.ExitCode -eq 1) -and ($r.Output -match '\.sha256') -and -not (Test-Path -LiteralPath $appDir) -and
                ($sddlAfterNoSha -eq $sddlBeforeNoSha) -and ($childrenAfterNoSha.Count -eq 0)
            ) "código $($r.ExitCode); hijos=$($childrenAfterNoSha.Count); acl igual=$($sddlAfterNoSha -eq $sddlBeforeNoSha)"

            Write-Utf8File "$zipNoSha.sha256" ("0" * 64 + "  $zipName`n")
            $r = Invoke-ChildScript $installScript ($baseArgs + @("-PackagePath", $zipNoSha, "-BackupDirectory", $backupDir, "-VendorSdkPath", $sdkDir, "-InitializeDatabase"))
            Assert-Check "Falla cerrada: paquete .zip con .sha256 que no coincide" (($r.ExitCode -eq 1) -and ($r.Output -match 'SHA-256.*no coincide') -and -not (Test-Path -LiteralPath $appDir)) "código $($r.ExitCode)"

            # Item 5: ZIP alterado por dentro CON .sha256 válido del ZIP alterado -> rechazado por manifiesto ANTES de crear carpetas o cambiar ACL
            $zipTamperedDir = Join-Path $workRoot "zip-manifiesto-alterado"
            $zipTamperedSrc = Join-Path $zipTamperedDir "src"
            Copy-Item -LiteralPath $extractV1 -Destination $zipTamperedSrc -Recurse
            Add-Content -LiteralPath (Join-Path $zipTamperedSrc "app\Sistema_Gimnasio.exe.config") -Value "<!-- alterado en zip -->"
            $zipTamperedPath = Join-Path $zipTamperedDir $zipName
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            [System.IO.Compression.ZipFile]::CreateFromDirectory($zipTamperedSrc, $zipTamperedPath, [System.IO.Compression.CompressionLevel]::Optimal, $false)
            Write-Utf8File "$zipTamperedPath.sha256" ("$(Get-GymFileSha256 -Path $zipTamperedPath)  $zipName`n")
            $sddlBeforeZipMan = (Get-Acl -LiteralPath $installRoot).Sddl
            $rZipMan = Invoke-ChildScript $installScript ($baseArgs + @("-PackagePath", $zipTamperedPath, "-BackupDirectory", $backupDir, "-VendorSdkPath", $sdkDir, "-InitializeDatabase"))
            $sddlAfterZipMan = (Get-Acl -LiteralPath $installRoot).Sddl
            $childrenAfterZipMan = @(Get-ChildItem -LiteralPath $installRoot -Force)
            Assert-Check "Falla cerrada: .zip con archivo alterado y .sha256 recalculado falla por manifiesto ANTES de tocar InstallRoot o ACL" (
                ($rZipMan.ExitCode -eq 1) -and ($rZipMan.Output -match 'SHA-256 no coincide') -and ($sddlAfterZipMan -eq $sddlBeforeZipMan) -and ($childrenAfterZipMan.Count -eq 0)
            ) "código $($rZipMan.ExitCode); hijos=$($childrenAfterZipMan.Count); acl igual=$($sddlAfterZipMan -eq $sddlBeforeZipMan)"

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
            # Con instancia explícita, la limpieza final solo eliminará esta base (identificada por su family_guid), nunca otra
            $script:explicitMainFamily = [string](Get-GymSqlInstanceInfo -ServerInstance $testInstance -Database $dbName).FamilyGuid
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
            # La 015 se muestra sin decidir si la base se acepta: una que llega a la 014 sigue siendo válida (#108).
            $diag015 = { $d = Invoke-GymDiagnostics -AppDirectory $appDir -Manifest $manifestV1; $m = @($d.comprobaciones | Where-Object { $_.comprobacion -eq "Migraciones detectadas" })[0]
                "$($m.estado)|$(($m.detalle -split 'Opcional ')[-1])|errores=$($d.errores)|avisos 015=$(@($d.comprobaciones | Where-Object { $_.comprobacion -match '015' -and $_.estado -eq 'AVISO' }).Count)" }
            $con015 = & $diag015
            Invoke-SqlNonQuery $testInstance $dbName "DROP INDEX IX_SesionesOperador_OperadorId ON dbo.SesionesOperador;"
            $sin015 = & $diag015
            Invoke-SqlNonQuery $testInstance $dbName "CREATE NONCLUSTERED INDEX IX_SesionesOperador_OperadorId ON dbo.SesionesOperador (OperadorId) INCLUDE (CerradaUtc);"
            Assert-Check "El diagnóstico muestra la 015 como opcional: su falta avisa y no rechaza la base (#108)" (
                $con015 -eq "OK|015: presente|errores=0|avisos 015=0" -and $sin015 -eq "OK|015: falta|errores=0|avisos 015=1") "con=$con015; sin=$sin015"
            $dbChecks = [int](Invoke-SqlScalar $testInstance $dbName @"
SELECT CASE WHEN COL_LENGTH(N'dbo.Membresias', N'activa') IS NOT NULL AND OBJECT_ID(N'dbo.Operadores') IS NOT NULL AND COL_LENGTH(N'dbo.Pagos', N'ReferenciaOperacion') IS NOT NULL
 AND OBJECT_ID(N'dbo.Asistencias', N'U') IS NOT NULL AND OBJECT_ID(N'dbo.usp_Asistencia_RegistrarContingencia', N'P') IS NOT NULL AND OBJECT_ID(N'dbo.TR_Asistencias_ContingenciaSoloPorProcedimiento', N'TR') IS NOT NULL
 AND COL_LENGTH(N'dbo.Pagos', N'MedioPago') IS NOT NULL AND COL_LENGTH(N'dbo.Pagos', N'FolioComprobante') IS NOT NULL AND OBJECT_ID(N'dbo.ReferenciasCobroAnuladas', N'U') IS NOT NULL
 AND (SELECT COUNT(*) FROM sys.parameters AS p INNER JOIN sys.database_permissions AS dp ON dp.major_id = p.object_id AND dp.class = 1
      AND dp.permission_name = N'EXECUTE' AND dp.state = 'G' AND dp.grantee_principal_id = DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime')
      WHERE p.name = N'@TokenSesion' AND p.object_id IN (OBJECT_ID(N'dbo.usp_ReferenciaCobro_Emitir'), OBJECT_ID(N'dbo.usp_ReferenciaCobro_Anular'))) = 2
 AND NOT EXISTS (SELECT 1 FROM sys.parameters WHERE name = N'@OperadorId' AND object_id IN (OBJECT_ID(N'dbo.usp_ReferenciaCobro_Emitir'), OBJECT_ID(N'dbo.usp_ReferenciaCobro_Anular')))
 AND OBJECT_ID(N'dbo.VersionHuellas', N'U') IS NOT NULL AND OBJECT_ID(N'dbo.TR_Miembros_VersionHuellas', N'TR') IS NOT NULL
 AND (SELECT COUNT(*) FROM sys.check_constraints WHERE is_disabled = 0 AND name IN (N'CK_Membresias_Precio_NoNegativo', N'CK_Pagos_Monto_NoNegativo', N'CK_Pagos_PrecioPlanHistorico_NoNegativo', N'CK_Visitas_Precio_NoNegativo')) = 4
 AND COL_LENGTH(N'dbo.Pagos', N'Periodos') IS NOT NULL AND (SELECT COUNT(*) FROM sys.check_constraints WHERE is_disabled = 0 AND is_not_trusted = 0 AND name IN (N'CK_Pagos_Periodos_Rango', N'CK_Pagos_Periodos_Coherente')) = 2
 AND INDEXPROPERTY(OBJECT_ID(N'dbo.SesionesOperador'), N'IX_SesionesOperador_OperadorId', 'IndexID') IS NOT NULL
 AND OBJECT_ID(N'dbo.Ventas', N'U') IS NOT NULL AND OBJECT_ID(N'dbo.vw_Ingresos', N'V') IS NOT NULL
 AND OBJECT_ID(N'dbo.FK_Ventas_ReferenciaEmitida', N'F') IS NOT NULL
 AND COL_LENGTH(N'dbo.Visitas', N'MedioPago') IS NOT NULL AND OBJECT_ID(N'dbo.TR_Miembros_VigenciaPago', N'TR') IS NOT NULL
 AND EXISTS (SELECT 1 FROM sys.parameters WHERE object_id = OBJECT_ID(N'dbo.usp_Visita_Registrar', N'P') AND name = N'@FechaGuardada')
 AND OBJECT_ID(N'dbo.PagosDevoluciones', N'U') IS NOT NULL AND COL_LENGTH(N'dbo.VentasCanceladas', N'ReferenciaOperacion') IS NOT NULL
 AND (SELECT COUNT(*) FROM sys.database_permissions WHERE class = 1 AND permission_name = N'EXECUTE' AND state = 'G' AND grantee_principal_id = DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime')
      AND major_id IN (OBJECT_ID(N'dbo.usp_Venta_Registrar'), OBJECT_ID(N'dbo.usp_Venta_Cancelar'), OBJECT_ID(N'dbo.usp_Venta_AnularReferencia'), OBJECT_ID(N'dbo.usp_Venta_EmitirReferencia'), OBJECT_ID(N'dbo.usp_Producto_Guardar'),
                       OBJECT_ID(N'dbo.fn_DiaGimnasio'), OBJECT_ID(N'dbo.usp_Visita_EmitirReferencia'), OBJECT_ID(N'dbo.usp_Visita_Registrar'), OBJECT_ID(N'dbo.usp_Visita_AnularReferencia'),
                       OBJECT_ID(N'dbo.usp_Pago_Devolver'))) = 10
 AND DATABASE_PRINCIPAL_ID(N'rl_GymAppRuntime') IS NOT NULL AND IS_ROLEMEMBER(N'rl_GymAppRuntime', N'$runtimeLogin') = 1
 AND ISNULL(IS_ROLEMEMBER(N'db_datawriter', N'$runtimeLogin'), 0) = 0 AND ISNULL(IS_ROLEMEMBER(N'db_owner', N'$runtimeLogin'), 0) = 0 THEN 1 ELSE 0 END;
"@)
            # sqlcmd.exe lee un .sql UTF-8 sin BOM con la página de códigos del sistema: «sesión» se instalaría como «sesiÃ³n» o «sesi├│n».
            $modulosMal = Get-SqlRows $testInstance $dbName "SELECT OBJECT_NAME(object_id) FROM sys.sql_modules WHERE CHARINDEX(NCHAR(195) COLLATE Latin1_General_100_BIN2, definition) > 0 OR CHARINDEX(NCHAR(9500) COLLATE Latin1_General_100_BIN2, definition) > 0 OR CHARINDEX(NCHAR(65533) COLLATE Latin1_General_100_BIN2, definition) > 0;"
            $modulosAcento = [int](Invoke-SqlScalar $testInstance $dbName "SELECT COUNT(*) FROM sys.sql_modules WHERE CHARINDEX(N'sesi' + NCHAR(243) + N'n' COLLATE Latin1_General_100_BIN2, definition) > 0;")
            Assert-Check "Los procedimientos instalados conservan los acentos de sus mensajes (#69)" (($modulosMal.Count -eq 0) -and ($modulosAcento -ge 5)) "con texto corrupto: [$($modulosMal -join ', ')]; con 'sesión' correcto: $modulosAcento"
            Assert-Check "Base creada, migrada (001..020, referencias de cobro con sesión, versión de huellas, importes no negativos, periodos por pago, índice de sesiones, ventas de productos, datos de cobro, hora real y devoluciones) y con rl_GymAppRuntime para la cuenta de operación" ($dbChecks -eq 1) "Login $runtimeLogin solo en rl_GymAppRuntime"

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
            Assert-Check "Validación de directorio y archivo compartido (SQL y puesto ven el mismo .bak)" $sharedOk $sharedErr

            # Deuda #44 (menor): solo 'archivo inexistente' (3201 + error de SO 2/3) prueba que SQL dejó de ver la sonda; un timeout no
            $probeNotFoundEx = $null; $probeTimeoutEx = $null
            try { [void](Get-GymBackupHeader -ServerInstance $testInstance -BackupFile (Join-Path $backupDir "sonda-inexistente-$sfx.bak")) } catch { $probeNotFoundEx = $_.Exception }
            # El timeout debe venir del lote que contiene el RESTORE HEADERONLY (con la conexión ya abierta), no de un fallo de conexión:
            # WAITFOR + HEADERONLY sobre la sonda inexistente con CommandTimeout=1 -> SqlException de timeout (número -2), sin 3201.
            $probeConnOpened = $false
            $tc = New-SqlConnection $testInstance "master"
            try {
                $probeConnOpened = ($tc.State -eq [System.Data.ConnectionState]::Open)
                $tcmd = $tc.CreateCommand()
                $tcmd.CommandTimeout = 1
                $tcmd.CommandText = "WAITFOR DELAY '00:00:05'; RESTORE HEADERONLY FROM DISK = @Archivo;"
                [void]$tcmd.Parameters.Add("@Archivo", [System.Data.SqlDbType]::NVarChar, 4000)
                $tcmd.Parameters["@Archivo"].Value = (Join-Path $backupDir "sonda-inexistente-$sfx.bak")
                try { [void]$tcmd.ExecuteNonQuery() } catch { $probeTimeoutEx = $_.Exception }
            } finally { $tc.Dispose() }
            $timeoutNumbers = @()
            $curEx = $probeTimeoutEx
            while ($null -ne $curEx -and -not ($curEx -is [System.Data.SqlClient.SqlException])) { $curEx = $curEx.InnerException }
            if ($null -ne $curEx) { $timeoutNumbers = @($curEx.Errors | ForEach-Object { [int]$_.Number }) }
            $isRealTimeout = $probeConnOpened -and ($timeoutNumbers -contains -2) -and -not ($timeoutNumbers -contains 3201)
            $modText = Get-Content -LiteralPath $modulePath -Raw -Encoding UTF8
            Assert-Check "Sonda compartida: un timeout de RESTORE HEADERONLY NO cuenta como sonda borrada; solo el error 3201 de archivo inexistente" (
                ($null -ne $probeNotFoundEx) -and ($null -ne $probeTimeoutEx) -and $isRealTimeout -and
                (Test-GymSqlExceptionIsBackupFileNotFound -Exception $probeNotFoundEx) -and -not (Test-GymSqlExceptionIsBackupFileNotFound -Exception $probeTimeoutEx) -and
                -not (Test-GymSqlExceptionIsBackupFileNotFound -Exception (New-Object System.IO.IOException("fallo genérico"))) -and
                ($modText -match 'Test-GymSqlExceptionIsBackupFileNotFound -Exception \$_\.Exception')
            ) "inexistente=$(if ($probeNotFoundEx) { Test-GymSqlExceptionIsBackupFileNotFound -Exception $probeNotFoundEx }); timeout=$(if ($probeTimeoutEx) { Test-GymSqlExceptionIsBackupFileNotFound -Exception $probeTimeoutEx }); conexión abierta=$probeConnOpened; números SqlException del timeout=$($timeoutNumbers -join ',')"

            # Item 8: la sonda la escribe el servicio SQL con un BACKUP real COPY_ONLY (no OPENROWSET con la identidad del login) y se borra
            $probeBackups = [int](Invoke-SqlScalar $testInstance "msdb" "SELECT COUNT(*) FROM dbo.backupset bs JOIN dbo.backupmediafamily mf ON mf.media_set_id = bs.media_set_id WHERE bs.database_name = N'model' AND bs.is_copy_only = 1 AND mf.physical_device_name LIKE N'%gym-shared-probe-%';")
            $probeLeft = @(Get-ChildItem -LiteralPath $backupDir -Filter "gym-shared-probe-*" -Force -ErrorAction SilentlyContinue)
            Assert-Check "Sonda de directorio compartido: BACKUP DATABASE [model] ... COPY_ONLY real del servicio SQL, sin restos en la carpeta" (($probeBackups -ge 1) -and ($probeLeft.Count -eq 0)) "sondas en msdb=$probeBackups; restos=$($probeLeft.Count)"

            # Item 8: un .bak alterado en la mitad (mismo tamaño y mismos 4 KiB inicial y final) se detecta con el SHA-256 completo
            $origBak = [string]$reinstState.respaldoPrevioMigracion.archivo
            $midBak = Join-Path $backupDir "SistemaGimnasio_ensayo_alterado_medio.bak"
            Copy-Item -LiteralPath $origBak -Destination $midBak
            $midBytes = [System.IO.File]::ReadAllBytes($midBak)
            $midPos = [int]($midBytes.Length / 2)
            $midBytes[$midPos] = ($midBytes[$midPos] -bxor 0xFF)
            [System.IO.File]::WriteAllBytes($midBak, $midBytes)
            $origBytes = [System.IO.File]::ReadAllBytes($origBak)
            $edgeSha = [System.Security.Cryptography.SHA256]::Create()
            try {
                $sameEdges = ($origBytes.Length -eq $midBytes.Length) -and ($origBytes.Length -gt 8192) -and
                    ([BitConverter]::ToString($edgeSha.ComputeHash($origBytes, 0, 4096)) -eq [BitConverter]::ToString($edgeSha.ComputeHash($midBytes, 0, 4096))) -and
                    ([BitConverter]::ToString($edgeSha.ComputeHash($origBytes, $origBytes.Length - 4096, 4096)) -eq [BitConverter]::ToString($edgeSha.ComputeHash($midBytes, $midBytes.Length - 4096, 4096)))
            } finally { $edgeSha.Dispose() }
            $midRes = "aceptado"
            try {
                [void](Confirm-GymSharedBackupFile -ServerInstance $testInstance -BackupFile $midBak -ExpectedSha256 ([string]$reinstState.respaldoPrevioMigracion.sha256))
            } catch { $midRes = $_.Exception.Message }
            Remove-Item -LiteralPath $midBak -Force
            Assert-Check "Archivo .bak alterado en la mitad (mismo tamaño y extremos) rechazado por SHA-256 completo" ($sameEdges -and ($midRes -match 'SHA-256')) "extremos iguales=$sameEdges; resultado=$midRes"

            # Menor 1: Arranque de humo verificando ventana principal esperada (título y handle visible) y sin diálogo de error
            $exe = Join-Path $appDir "Sistema_Gimnasio.exe"
            $proc = $null
            try {
                $proc = Start-Process -FilePath $exe -WorkingDirectory $appDir -PassThru
                $expectedWindowFound = $false
                $expectedWindowStillVisible = $false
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
                            $winsAfter = @()
                            if (-not $proc.HasExited) { $winsAfter = @([GymSmokeWindowProbe]::GetVisibleWindows($proc.Id)) }
                            foreach ($w2 in $winsAfter) {
                                if ($w2.ClassName -eq '#32770' -or $w2.Title -match '(?i)\b(error|excepci[oó]n|crash|werfault)\b') { $errorDialogFound = $true }
                                if ($w2.Handle -ne 0 -and $w2.Title -match 'Inicio de sesi.n.*Gimnasio Zona Fitness') { $expectedWindowStillVisible = $true }
                            }
                            $seenWindows = @($winsAfter | ForEach-Object { "hwnd=$($_.Handle) class=$($_.ClassName) title='$($_.Title)'" })
                            break
                        }
                    }
                }
                $alive = (-not $proc.HasExited) -and $proc.Responding
                Assert-Check "Arranque de humo: proceso vivo, ventana esperada visible al aparecer y AL FINAL de la espera, sin diálogo de error" (
                    $alive -and $expectedWindowFound -and $expectedWindowStillVisible -and (-not $errorDialogFound)
                ) ("alive=$alive expectedWin=$expectedWindowFound sigueVisible=$expectedWindowStillVisible errDlg=$errorDialogFound ventanas=[$($seenWindows -join '; ')]")
            } finally {
                if ($null -ne $proc -and -not $proc.HasExited) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue; Start-Sleep -Seconds 2 }
            }

            # #81: el diagnóstico distingue el trigger de huellas activo, deshabilitado y reparado al reaplicar la 011.
            $diagTrigger = {
                $d = Invoke-GymDiagnostics -AppDirectory $appDir -Manifest $manifestV1
                foreach ($c in $d.comprobaciones) { if ($c.comprobacion -eq "Aviso de cambios de huella entre puestos") { [string]$c.estado } }
            }
            $trgActivo = & $diagTrigger
            Invoke-SqlNonQuery $testInstance $dbName "DISABLE TRIGGER dbo.TR_Miembros_VersionHuellas ON dbo.Miembros;"
            $trgDeshabilitado = & $diagTrigger
            [void](Invoke-GymSqlcmd -SqlcmdExe $sqlcmdExe -ServerInstance $testInstance -Database $dbName -InputFile (Join-Path $RepoRoot "database\migrations\011_version_huellas.sql") -Description "011 reaplicada")
            $trgReparado = & $diagTrigger
            Assert-Check "El diagnóstico detecta el trigger de versión de huellas deshabilitado y la 011 lo reactiva (#81)" (($trgActivo -eq "OK") -and ($trgDeshabilitado -eq "ERROR") -and ($trgReparado -eq "OK")) "activo=$trgActivo; deshabilitado=$trgDeshabilitado; tras la 011=$trgReparado"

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

            # #69: un paquete anterior a la 010 no puede migrar una base que ya la tiene (su 007 reinstalaría los procedimientos que
            # aceptan un operador sin sesión). Se rechaza antes de respaldar o migrar, conste o no el registro del instalador.
            $migAnterior = Join-Path $workRoot "migraciones-anteriores"
            Copy-Item -LiteralPath (Join-Path $RepoRoot "database\migrations") -Destination $migAnterior -Recurse
            Get-ChildItem -LiteralPath $migAnterior -Filter "*.sql" | Where-Object { [int]$_.Name.Substring(0, 3) -ge 10 } | Remove-Item
            Copy-Item -LiteralPath (Join-Path $RepoRoot "scripts\fixtures\007_anulacion_titularidad_historica.sql") -Destination (Join-Path $migAnterior "007_anulacion_titularidad.sql") -Force
            $r = Invoke-ChildScript $buildScript @("-RepoRoot", $RepoRoot, "-BinDirectory", $bin2, "-MigrationsDirectory", $migAnterior, "-OutputDirectory", (Join-Path $workRoot "artefactos-anterior"), "-Version", (([string]$manifestV1.versionBase) + "-anterior"), "-Commit", [string]$manifestV1.commit)
            $zipAnterior = @(Get-ChildItem -LiteralPath (Join-Path $workRoot "artefactos-anterior") -Filter "*.zip" -File -ErrorAction SilentlyContinue) | Select-Object -First 1 -ExpandProperty FullName
            $nivelRepo = Get-GymPackageMigrationNumber -MigrationsDirectory (Join-Path $RepoRoot "database\migrations")
            $propNivelSql = "SELECT ISNULL((SELECT CAST(value AS NVARCHAR(20)) FROM sys.extended_properties WHERE class = 0 AND name = N'GymMigracionAplicada'), N'');"
            Assert-Check "El instalador registra en la base la última migración aplicada (#69)" (
                ([string](Invoke-SqlScalar $testInstance $dbName $propNivelSql) -eq [string]$nivelRepo) -and
                ((Get-GymDatabaseMigrationNumber -SqlcmdExe $sqlcmdExe -ServerInstance $testInstance -Database $dbName) -eq $nivelRepo)
            ) "GymMigracionAplicada=$(Invoke-SqlScalar $testInstance $dbName $propNivelSql); repositorio=$nivelRepo"
            foreach ($conRegistro in @($true, $false)) {
                if (-not $conRegistro) { Invoke-SqlNonQuery $testInstance $dbName "EXEC sys.sp_dropextendedproperty @name = N'GymMigracionAplicada';" }
                $dbAntes = Get-DbFingerprint $testInstance $dbName
                $appAntes = Get-DirFingerprint $appDir
                $estadoAntes = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8
                $bakAntes = @(Get-ChildItem -LiteralPath $backupDir -Filter "*.bak" -File).Count
                $r = Invoke-ChildScript $installScript ($baseArgs + @("-PackagePath", $zipAnterior, "-BackupDirectory", $backupDir))
                Assert-Check "Falla cerrada: paquete anterior a las migraciones de la base, $(if ($conRegistro) { 'con' } else { 'sin' }) registro del instalador: sin cambios en base, aplicación, estado ni respaldos (#69)" (
                    $zipAnterior -and ($r.ExitCode -eq 1) -and ($r.Output -match 'paquete es anterior a la base') -and
                    ((Get-DbFingerprint $testInstance $dbName) -eq $dbAntes) -and ((Get-DirFingerprint $appDir) -eq $appAntes) -and
                    ((Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8) -eq $estadoAntes) -and
                    (@(Get-ChildItem -LiteralPath $backupDir -Filter "*.bak" -File).Count -eq $bakAntes) -and
                    -not (Test-Path -LiteralPath (Join-Path $installRoot "app.nueva"))
                ) "código $($r.ExitCode)"
                if ($r.ExitCode -ne 1) { Show-ChildOutput $r "Install-Gym (paquete anterior)" }
            }
            Set-GymDatabaseMigrationNumber -SqlcmdExe $sqlcmdExe -ServerInstance $testInstance -Database $dbName -Number $nivelRepo

            # #69: el instalador que viaja en un paquete antiguo no tiene esa comprobación ni el bloqueo, ni mira si otro puesto cambió la
            # base antes de restaurar (#83). Se reproduce quitándoselos a una copia (la conexión se abre igual, sin sp_getapplock): su 007
            # histórica debe chocar con el trigger de la base y la operación, compensarse.
            $scriptsAntiguos = Join-Path $workRoot "instalador-antiguo"
            Copy-Item -LiteralPath (Split-Path -Parent $installScript) -Destination $scriptsAntiguos -Recurse
            $instaladorAntiguo = Join-Path $scriptsAntiguos "Install-Gym.ps1"
            $textoNuevo = Get-Content -LiteralPath $instaladorAntiguo -Raw -Encoding UTF8
            $textoAntiguo = [regex]::Replace($textoNuevo, '(?m)^(\s+)(if \(\$sqlInfo\.DatabaseExists\) \{ )?Assert-PackageMigrationsNotOlder -PackageRoot \$packageRoot( \})?\s*$', '$1# (sin comprobación)')
            $textoAntiguo = [regex]::Replace($textoAntiguo, '(?m)^(\s+)(Assert-MigrationLockHeld|Assert-DatabaseCanBeDiscarded -State \$State -StatePath \$StatePath)\s*$', '$1# (sin bloqueo)')
            $moduloAntiguo = Join-Path $scriptsAntiguos "GymPackage.Common.psm1"
            $textoModulo = Get-Content -LiteralPath $moduloAntiguo -Raw -Encoding UTF8
            $textoModuloAntiguo = [regex]::Replace($textoModulo, 'EXEC @r = sys\.sp_getapplock[^;]*;', 'SET @r = 0;')
            Assert-Check "Preparación: la copia del instalador antiguo queda sin bloqueo ni comprobaciones" (
                ($textoModuloAntiguo -ne $textoModulo) -and ($textoAntiguo -notmatch '(?m)^\s+(Assert-MigrationLockHeld|Assert-DatabaseCanBeDiscarded -State \$State -StatePath \$StatePath)\s*$')
            )
            Write-Utf8File $moduloAntiguo $textoModuloAntiguo $true
            Write-Utf8File $instaladorAntiguo $textoAntiguo $true
            $dbAntes = Get-DbFingerprint $testInstance $dbName
            $appAntes = Get-DirFingerprint $appDir
            $r = Invoke-ChildScript $instaladorAntiguo ($baseArgs + @("-PackagePath", $zipAnterior, "-BackupDirectory", $backupDir))
            $stAntiguo = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json
            Assert-Check "Protección en el servidor: un instalador antiguo con la 007 histórica falla en el trigger de la base y se compensa (base con la 010 y aplicación intactas) (#69)" (
                ($r.ExitCode -eq 1) -and ($r.Output -match 'Aplicando migraci.n 007') -and ($r.Output -match '50110') -and ($r.Output -notmatch 'Aplicando migraci.n 008') -and
                ((Get-DbFingerprint $testInstance $dbName) -eq $dbAntes) -and ((Get-DirFingerprint $appDir) -eq $appAntes) -and ($null -eq $stAntiguo.operacionEnCurso)
            ) "código $($r.ExitCode)"
            if (($r.ExitCode -ne 1) -or ($r.Output -notmatch '50110')) { Show-ChildOutput $r "Install-Gym (instalador antiguo simulado)" }

            # #69: dos puestos sobre la misma base. El primero (aquí, el ensayo) tiene el bloqueo de migración; el segundo no toca nada.
            $dbAntes = Get-DbFingerprint $testInstance $dbName
            $estadoAntes = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8
            $bloqueo = Enter-GymMigrationLock -ServerInstance $testInstance -Database $dbName
            try { $r = Invoke-ChildScript $installScript ($baseArgs + @("-PackagePath", $zipV2, "-BackupDirectory", $backupDir)) } finally { $bloqueo.Dispose() }
            Assert-Check "Exclusión entre puestos: con otra migración en curso sobre la base, el instalador espera y cancela sin cambios (#69)" (
                ($r.ExitCode -eq 1) -and ($r.Output -match 'Otro puesto est. instalando') -and ((Get-DbFingerprint $testInstance $dbName) -eq $dbAntes) -and
                ((Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8) -eq $estadoAntes) -and -not (Test-Path -LiteralPath (Join-Path $installRoot "app.nueva"))
            ) "código $($r.ExitCode)"
            if ($r.ExitCode -ne 1) { Show-ChildOutput $r "Install-Gym (bloqueo de migración ocupado)" }

            # Carrera determinista: la base está en la 009 cuando el puesto con el paquete antiguo queda esperando el bloqueo; el primero
            # confirma la 010 y lo suelta. El segundo debe volver a leer la versión DENTRO del bloqueo y rechazar su paquete.
            Invoke-SqlNonQuery $testInstance $dbName "DROP TRIGGER TR_GymReferenciasCobro_ExigirSesion ON DATABASE; DROP PROCEDURE dbo.usp_ReferenciaCobro_Emitir, dbo.usp_ReferenciaCobro_Anular; EXEC sys.sp_dropextendedproperty @name = N'GymMigracionAplicada';"
            $nivelInicial = Get-GymDatabaseMigrationNumber -SqlcmdExe $sqlcmdExe -ServerInstance $testInstance -Database $dbName
            $carreraOut = Join-Path $workRoot "carrera.out.txt"; $carreraErr = Join-Path $workRoot "carrera.err.txt"
            $carreraArgs = @(@("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $installScript) + $baseArgs + @("-PackagePath", $zipAnterior, "-BackupDirectory", $backupDir) | ForEach-Object { if ([string]$_ -match '\s') { '"' + [string]$_ + '"' } else { [string]$_ } })
            $enEspera = $false
            $bloqueo = Enter-GymMigrationLock -ServerInstance $testInstance -Database $dbName
            try {
                $carrera = Start-Process -FilePath "powershell.exe" -ArgumentList $carreraArgs -PassThru -NoNewWindow -RedirectStandardOutput $carreraOut -RedirectStandardError $carreraErr
                $null = $carrera.Handle
                $limiteCarrera = (Get-Date).AddSeconds(180)
                while (-not $enEspera -and -not $carrera.HasExited -and (Get-Date) -lt $limiteCarrera) {
                    $enEspera = ([int](Invoke-SqlScalar $testInstance "master" "SELECT COUNT(*) FROM sys.dm_tran_locks WHERE resource_type = N'APPLICATION' AND request_status = N'WAIT';") -ge 1)
                    if (-not $enEspera) { Start-Sleep -Milliseconds 200 }
                }
                [void](Invoke-GymSqlcmd -SqlcmdExe $sqlcmdExe -ServerInstance $testInstance -Database $dbName -InputFile (Join-Path $RepoRoot "database\migrations\010_referencias_cobro_con_sesion.sql") -Description "010 confirmada por el primer puesto")
                Set-GymDatabaseMigrationNumber -SqlcmdExe $sqlcmdExe -ServerInstance $testInstance -Database $dbName -Number $nivelRepo
            } finally { $bloqueo.Dispose() }
            $carreraTermino = $carrera.WaitForExit(300000)
            if (-not $carreraTermino) { $carrera.Kill() } else { $carrera.WaitForExit() }
            $carreraTexto = [string](Get-Content -LiteralPath $carreraOut -Raw)
            Assert-Check "Carrera entre dos puestos: el paquete antiguo que esperaba con la base en la 009 se rechaza al confirmarse la 010 (#69)" (
                $enEspera -and ($nivelInicial -lt 10) -and $carreraTermino -and ($carrera.ExitCode -eq 1) -and ($carreraTexto -match 'paquete es anterior a la base') -and
                ($carreraTexto -notmatch 'Aplicando migraci') -and ((Get-DbFingerprint $testInstance $dbName) -eq $dbAntes) -and ((Get-DirFingerprint $appDir) -eq $appAntes)
            ) "en espera=$enEspera; nivel inicial=$nivelInicial; código=$($carrera.ExitCode)"
            if ($carreraTexto -notmatch 'paquete es anterior a la base') { Write-Host $carreraTexto -ForegroundColor DarkGray }

            # Item 4: -ServerInstance B -InitializeDatabase con la app apuntando a A se rechaza ANTES de crear nada en B
            $otherDbBefore = [int](Invoke-SqlScalar $otherInstance "master" "SELECT CASE WHEN DB_ID(N'$dbName') IS NULL THEN 0 ELSE 1 END;")
            $rInitOther = Invoke-ChildScript $installScript @("-InstallRoot", $installRoot, "-ServerInstance", $otherInstance, "-SqlcmdPath", $sqlcmdExe, "-PackagePath", $zipV2, "-BackupDirectory", $backupDir, "-InitializeDatabase", "-DataDirectory", $dbFilesOther)
            $otherDbAfter = [int](Invoke-SqlScalar $otherInstance "master" "SELECT CASE WHEN DB_ID(N'$dbName') IS NULL THEN 0 ELSE 1 END;")
            $stInitOther = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json
            Assert-Check "Coherencia: actualización con -ServerInstance B -InitializeDatabase y app apuntando a A se rechaza sin crear la base en B" (
                ($rInitOther.ExitCode -eq 1) -and ($rInitOther.Output -match 'GymDbConnection.*instancia') -and ($otherDbBefore -eq 0) -and ($otherDbAfter -eq 0) -and
                ((Get-DirFingerprint $appDir) -eq $appFingerprintV1) -and ((Get-DbFingerprint $testInstance $dbName) -eq $dbFingerprintV1) -and
                ($null -eq $stInitOther.operacionEnCurso) -and -not (Test-Path -LiteralPath (Join-Path $installRoot "app.nueva"))
            ) "código $($rInitOther.ExitCode); base en B antes=$otherDbBefore después=$otherDbAfter"
            if ($rInitOther.ExitCode -ne 1) { Show-ChildOutput $rInitOther "Install-Gym (-ServerInstance B -InitializeDatabase)" }

            # ---------- Deuda #44 (bloqueantes 2 y 4): instalación nueva con -InitializeDatabase en la instancia B ----------
            $nbRoot = Join-Path $workRoot "instalacion-nueva-b"
            New-Item -ItemType Directory -Path $nbRoot -Force | Out-Null
            $nbStateFile = Join-Path $nbRoot "estado\instalacion.json"
            $nbApp = Join-Path $nbRoot "app"
            $nbBase = @("-InstallRoot", $nbRoot, "-ServerInstance", $otherInstance, "-SqlcmdPath", $sqlcmdExe)
            $nbArgs = $nbBase + @("-PackagePath", $zipV1, "-BackupDirectory", $backupDir, "-VendorSdkPath", $sdkDir, "-InitializeDatabase", "-DataDirectory", $dbFilesOther)
            $nbMdf = Join-Path $dbFilesOther "$dbName.mdf"
            function Test-OtherDbExists { return ([int](Invoke-SqlScalar $otherInstance "master" "SELECT CASE WHEN DB_ID(N'$dbName') IS NULL THEN 0 ELSE 1 END;") -eq 1) }
            function Read-NbState { if (Test-Path -LiteralPath $nbStateFile) { return (Get-Content -LiteralPath $nbStateFile -Raw -Encoding UTF8 | ConvertFrom-Json) } return $null }

            # N1: corte tras 'base_migrada' en una instalación nueva -> -RecoverOnly elimina la base creada (identidad registrada)
            $env:GYM_INSTALL_TEST_CRASH_AT = "base_migrada"
            try { $nbCrash = Invoke-ChildScript $installScript $nbArgs } finally { Remove-Item Env:\GYM_INSTALL_TEST_CRASH_AT -ErrorAction SilentlyContinue }
            $nbStCrash = Read-NbState
            $nbDbAfterCrash = Test-OtherDbExists
            # Diagnóstico temprano: si el corte no terminó con 99 o la base no quedó en B, mostrar la salida del hijo, la fase
            # del journal y el estado de las bases de B ANTES de consultar el marcador (si no, solo se vería «Cannot open database»).
            if (($nbCrash.ExitCode -ne 99) -or -not $nbDbAfterCrash) {
                Show-ChildOutput $nbCrash "Install-Gym (instalación nueva en B, corte base_migrada)"
                $nbDbsB = Get-SqlRows $otherInstance "master" "SELECT name, state_desc, user_access_desc, is_auto_close_on FROM sys.databases WHERE database_id > 4 ORDER BY name;"
                Write-Host "      Diagnóstico B: código=$($nbCrash.ExitCode); fase=$($nbStCrash.operacionEnCurso.fase); creacionBase=$($nbStCrash.operacionEnCurso.creacionBase); bases=[$($nbDbsB -join '; ')]" -ForegroundColor DarkGray
            }

            # Ronda 1 (bloqueante 4): la identidad registrada se leyó en el mismo lote que el CREATE y coincide con la base real
            $nbIdent = $nbStCrash.operacionEnCurso.baseCreadaIdentidad
            $nbLive = Get-SqlRows $otherInstance "master" "SELECT LOWER(CAST(rs.family_guid AS NVARCHAR(64))) + '|' + LOWER(CAST(rs.database_guid AS NVARCHAR(64))) + '|' + CONVERT(NVARCHAR(30), d.create_date, 126) FROM sys.databases d JOIN sys.database_recovery_status rs ON rs.database_id = d.database_id WHERE d.name = N'$dbName';"
            $nbMarkerLive = ""
            if ($nbDbAfterCrash) {
                try {
                    $nbMarkerLive = [string](Invoke-SqlScalar $otherInstance $dbName "SELECT CAST(value AS NVARCHAR(200)) FROM sys.extended_properties WHERE class = 0 AND name = N'GymInstalacionOperacion';")
                } catch {
                    Write-Host "      Diagnóstico B: la base [$dbName] figura en sys.databases pero no abre: $($_.Exception.Message)" -ForegroundColor DarkGray
                    $nbDbsB = Get-SqlRows $otherInstance "master" "SELECT name, state_desc, user_access_desc, is_auto_close_on, ISNULL(SUSER_SNAME(owner_sid), N'?') FROM sys.databases WHERE database_id > 4 ORDER BY name;"
                    Write-Host "      Diagnóstico B: bases=[$($nbDbsB -join '; ')]" -ForegroundColor DarkGray
                    Show-ChildOutput $nbCrash "Install-Gym (instalación nueva en B, corte base_migrada)"
                }
            }
            Assert-Check "Instalación nueva: base creada con nombre temporal único, identidad registrada antes del renombrado y marcador propio dentro de la base" (
                ([string]$nbIdent.origen -eq "nombre_temporal_unico") -and ([string]$nbIdent.nombre -eq $dbName) -and ([string]$nbStCrash.operacionEnCurso.baseNombreTemporal -match ('^' + $dbName + '_crea_[0-9a-f]{32}$')) -and
                ("$($nbIdent.familyGuid)|$($nbIdent.databaseGuid)|$($nbIdent.createDate)" -eq [string]$nbLive[0]) -and
                ($nbMarkerLive -eq [string]$nbStCrash.operacionEnCurso.baseMarcador) -and -not [string]::IsNullOrWhiteSpace($nbMarkerLive)
            ) "registrada=$($nbIdent.familyGuid)|$($nbIdent.databaseGuid)|$($nbIdent.createDate); real=$($nbLive[0]); marcador=$nbMarkerLive"

            # Ronda 1 (bloqueante 2): -RecoverOnly contra OTRA instancia (C, sin la base) no da la ausencia por buena: journal abierto, base en B intacta
            $thirdName = "GymPkgTercera_$(New-RandomInstanceSuffix)"
            $thirdToken = New-OwnedEphemeralLocalDbInstance -SqlLocalDbExe $sqllocaldbExe -Name $thirdName
            $createdLocalDbInstances.Add([PSCustomObject]@{ Name = $thirdName; Token = $thirdToken })
            $thirdInstance = "(localdb)\$thirdName"
            $nbRecOther = Invoke-ChildScript $installScript @("-InstallRoot", $nbRoot, "-ServerInstance", $thirdInstance, "-SqlcmdPath", $sqlcmdExe, "-RecoverOnly")
            $nbStOther = Read-NbState
            Assert-Check "Recuperación contra otra instancia distinta de la registrada en el journal: código 1, journal abierto sin cambios y base de B intacta" (
                ($nbRecOther.ExitCode -eq 1) -and ($nbRecOther.Output -match 'No se recupera contra otra instancia') -and
                ($null -ne $nbStOther.operacionEnCurso) -and ([string]$nbStOther.operacionEnCurso.fase -eq "base_migrada") -and (Test-OtherDbExists)
            ) "código $($nbRecOther.ExitCode); fase=$($nbStOther.operacionEnCurso.fase); base en B=$(Test-OtherDbExists)"
            if ($nbRecOther.ExitCode -ne 1) { Show-ChildOutput $nbRecOther "Install-Gym -RecoverOnly (otra instancia)" }

            # Ronda 1 (bloqueante 4, simulada): si la base de B ya no es la registrada (create_date distinto), la compensación no la elimina
            $nbTamper = Read-NbState
            $nbOrigCreate = [string]$nbTamper.operacionEnCurso.baseCreadaIdentidad.createDate
            $nbTamper.operacionEnCurso.baseCreadaIdentidad.createDate = "2001-01-01T00:00:00"
            Write-Utf8File $nbStateFile ($nbTamper | ConvertTo-Json -Depth 16) $false
            $nbRecTamper = Invoke-ChildScript $installScript ($nbBase + @("-RecoverOnly"))
            $nbStTamper = Read-NbState
            Assert-Check "Compensación de instalación nueva: base con create_date distinto del registrado (sustituida) no se elimina; journal abierto con detalle" (
                ($nbRecTamper.ExitCode -eq 1) -and ($nbRecTamper.Output -match 'identidad distinta') -and (Test-OtherDbExists) -and
                ($null -ne $nbStTamper.operacionEnCurso) -and ([string]$nbStTamper.operacionEnCurso.fase -eq "compensacion_incompleta")
            ) "código $($nbRecTamper.ExitCode); fase=$($nbStTamper.operacionEnCurso.fase); base en B=$(Test-OtherDbExists)"
            if ($nbRecTamper.ExitCode -ne 1) { Show-ChildOutput $nbRecTamper "Install-Gym -RecoverOnly (identidad alterada)" }
            $nbTamper = Read-NbState
            $nbTamper.operacionEnCurso.baseCreadaIdentidad.createDate = $nbOrigCreate
            Write-Utf8File $nbStateFile ($nbTamper | ConvertTo-Json -Depth 16) $false

            # #83 (3): mientras otro puesto migra esa misma base (tiene el bloqueo), -RecoverOnly no la elimina
            $nbBloqueo = Enter-GymMigrationLock -ServerInstance $otherInstance -Database $dbName
            try { $nbRecOcupada = Invoke-ChildScript $installScript ($nbBase + @("-RecoverOnly")) } finally { $nbBloqueo.Dispose() }
            Assert-Check "-RecoverOnly no elimina la base que creó mientras otro puesto la está migrando; espera, cancela y conserva el journal (#83)" (
                ($nbRecOcupada.ExitCode -eq 1) -and ($nbRecOcupada.Output -match 'Otro puesto est. instalando') -and (Test-OtherDbExists) -and ($null -ne (Read-NbState).operacionEnCurso)
            ) "código $($nbRecOcupada.ExitCode); base en B=$(Test-OtherDbExists)"
            if ($nbRecOcupada.ExitCode -ne 1) { Show-ChildOutput $nbRecOcupada "Install-Gym -RecoverOnly (otro puesto migrando)" }

            $nbRec = Invoke-ChildScript $installScript ($nbBase + @("-RecoverOnly"))
            $nbStRec = Read-NbState
            Assert-Check "Instalación nueva cortada en 'base_migrada': -RecoverOnly elimina SOLO la base creada por la operación y cierra el journal" (
                ($nbCrash.ExitCode -eq 99) -and ([string]$nbStCrash.operacionEnCurso.fase -eq "base_migrada") -and ([string]$nbStCrash.operacionEnCurso.creacionBase -eq "hecha") -and
                (-not [string]::IsNullOrWhiteSpace([string]$nbStCrash.operacionEnCurso.baseCreadaIdentidad.familyGuid)) -and $nbDbAfterCrash -and
                ($nbRec.ExitCode -eq 0) -and ($nbRec.Output -match 'creada por la instalaci.n eliminada') -and -not (Test-OtherDbExists) -and
                ($null -eq $nbStRec.operacionEnCurso) -and ($null -eq $nbStRec.actual) -and -not (Test-Path -LiteralPath $nbApp) -and -not (Test-Path -LiteralPath $nbMdf)
            ) "corte=$($nbCrash.ExitCode) fase=$($nbStCrash.operacionEnCurso.fase); base tras corte=$nbDbAfterCrash; recuperación=$($nbRec.ExitCode); base ahora=$(Test-OtherDbExists)"
            if ($nbRec.ExitCode -ne 0) { Show-ChildOutput $nbCrash "Install-Gym (instalación nueva, corte base_migrada)"; Show-ChildOutput $nbRec "Install-Gym -RecoverOnly (instalación nueva)" }

            # N2: fallo al activar ('activando_app') con la base ya creada y migrada -> la compensación elimina la base creada
            $env:GYM_INSTALL_TEST_FAIL_MOVE = "app.nueva>app"
            try { $nbFail = Invoke-ChildScript $installScript $nbArgs } finally { Remove-Item Env:\GYM_INSTALL_TEST_FAIL_MOVE -ErrorAction SilentlyContinue }
            $nbStFail = Read-NbState
            $nbHist = @($nbStFail.historial | ForEach-Object { "$($_.accion):$($_.resultado)" })
            Assert-Check "Instalación nueva con fallo en 'activando_app': la compensación elimina la base creada (no la deja huérfana) y el journal queda coherente" (
                ($nbFail.ExitCode -eq 1) -and ($nbFail.Output -match 'Activaci.n fallida') -and ($nbFail.Output -match 'creada por la instalaci.n eliminada') -and
                -not (Test-OtherDbExists) -and ($null -eq $nbStFail.operacionEnCurso) -and ($null -eq $nbStFail.actual) -and
                -not (Test-Path -LiteralPath $nbApp) -and -not (Test-Path -LiteralPath (Join-Path $nbRoot "app.nueva")) -and -not (Test-Path -LiteralPath $nbMdf) -and
                ($nbHist -contains "instalacion:FALLO")
            ) "código $($nbFail.ExitCode); base=$(Test-OtherDbExists); historial=$($nbHist -join ',')"
            if ($nbFail.ExitCode -ne 1 -or (Test-OtherDbExists)) { Show-ChildOutput $nbFail "Install-Gym (instalación nueva, activación fallida)" }

            # #83 (3): otro puesto (instalador antiguo, no deja marca) ya usa la base que creó la operación cortada y el historial de msdb
            # está vacío o depurado -> -RecoverOnly encuentra los datos en la propia base y no la elimina
            $env:GYM_INSTALL_TEST_CRASH_AT = "base_migrada"
            try { $nbCorte83 = Invoke-ChildScript $installScript $nbArgs } finally { Remove-Item Env:\GYM_INSTALL_TEST_CRASH_AT -ErrorAction SilentlyContinue }
            Invoke-SqlNonQuery $otherInstance $dbName "INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES (N'Plan Otro Puesto', 1, 83.00, N'Meses');"
            Invoke-SqlNonQuery $otherInstance "master" "EXEC msdb.dbo.sp_delete_database_backuphistory @database_name = N'$dbName';"
            $nbFp83 = Get-DbFingerprint $otherInstance $dbName
            $nbRec83 = Invoke-ChildScript $installScript ($nbBase + @("-RecoverOnly"))
            $nbSt83 = Read-NbState
            Assert-Check "-RecoverOnly no elimina la base que creó si ya contiene datos, aunque msdb no tenga historial; conserva el journal y dice cómo seguir (#83)" (
                ($nbCorte83.ExitCode -eq 99) -and ($nbRec83.Output -match 'dbo\.Membresias tiene 1 fila') -and ($nbRec83.ExitCode -eq 1) -and ($nbRec83.Output -match 'no se restaura ni se elimina') -and
                ($nbRec83.Output -match '-RecoverOnly -SkipDatabase') -and (Test-OtherDbExists) -and ($null -ne $nbSt83.operacionEnCurso)
            ) "corte=$($nbCorte83.ExitCode); recuperación=$($nbRec83.ExitCode); base en B=$(Test-OtherDbExists)"
            if ($nbRec83.ExitCode -ne 1) { Show-ChildOutput $nbRec83 "Install-Gym -RecoverOnly (base ya actualizada por otro puesto)" }
            $nbCierre83 = Invoke-ChildScript $installScript ($nbBase + @("-RecoverOnly", "-SkipDatabase"))
            Assert-Check "Tras esa parada, -RecoverOnly -SkipDatabase cierra la operación y deja la base del otro puesto intacta (#83)" (
                ($nbCierre83.ExitCode -eq 0) -and ($null -eq (Read-NbState).operacionEnCurso) -and (Test-OtherDbExists) -and ((Get-DbFingerprint $otherInstance $dbName) -eq $nbFp83)
            ) "código $($nbCierre83.ExitCode)"
            if ($nbCierre83.ExitCode -ne 0) { Show-ChildOutput $nbCierre83 "Install-Gym -RecoverOnly -SkipDatabase (cierre en B)" }
            if (Test-OtherDbExists) { Invoke-SqlNonQuery $otherInstance "master" "ALTER DATABASE [$dbName] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$dbName];" }

            # Ronda 2 (bloqueante 2): carrera inyectada — corte tras crear la base TEMPORAL y antes del renombrado; otra sesión crea
            # [SistemaGimnasio] (sustituta, sin marcador). -RecoverOnly elimina solo la base temporal marcada y no toca la sustituta.
            $env:GYM_INSTALL_TEST_CRASH_AT = "base_temporal"
            try { $nbTmpCrash = Invoke-ChildScript $installScript $nbArgs } finally { Remove-Item Env:\GYM_INSTALL_TEST_CRASH_AT -ErrorAction SilentlyContinue }
            $nbStTmp = Read-NbState
            $nbTmpName = [string]$nbStTmp.operacionEnCurso.baseNombreTemporal
            $subMdf = Join-Path $dbFilesOther "sustituta.mdf"
            $subLdf = Join-Path $dbFilesOther "sustituta_log.ldf"
            Invoke-SqlNonQuery $otherInstance "master" "CREATE DATABASE [$dbName] ON (NAME = N'sustituta', FILENAME = N'$subMdf') LOG ON (NAME = N'sustituta_log', FILENAME = N'$subLdf');"
            $subFamily = [string](Get-GymSqlInstanceInfo -ServerInstance $otherInstance -Database $dbName).FamilyGuid
            $tmpExistedAfterCrash = ([int](Invoke-SqlScalar $otherInstance "master" "SELECT CASE WHEN DB_ID(N'$nbTmpName') IS NULL THEN 0 ELSE 1 END;") -eq 1)
            $nbRecTmp = Invoke-ChildScript $installScript ($nbBase + @("-RecoverOnly"))
            $nbStRecTmp = Read-NbState
            $tmpExistsNow = ([int](Invoke-SqlScalar $otherInstance "master" "SELECT CASE WHEN DB_ID(N'$nbTmpName') IS NULL THEN 0 ELSE 1 END;") -eq 1)
            $subFamilyNow = if (Test-OtherDbExists) { [string](Get-GymSqlInstanceInfo -ServerInstance $otherInstance -Database $dbName).FamilyGuid } else { "" }
            Assert-Check "Carrera CREATE/renombrado: corte con la base temporal creada y base sustituta sin marcador con el nombre final -> se elimina solo la temporal marcada; la sustituta queda intacta" (
                ($nbTmpCrash.ExitCode -eq 99) -and ([string]$nbStTmp.operacionEnCurso.creacionBase -eq "creada_temporal") -and $tmpExistedAfterCrash -and
                ($nbRecTmp.ExitCode -eq 0) -and -not $tmpExistsNow -and ($subFamilyNow -eq $subFamily) -and ($null -eq $nbStRecTmp.operacionEnCurso)
            ) "corte=$($nbTmpCrash.ExitCode) estado=$($nbStTmp.operacionEnCurso.creacionBase); temporal tras corte=$tmpExistedAfterCrash ahora=$tmpExistsNow; sustituta intacta=$($subFamilyNow -eq $subFamily); recuperación=$($nbRecTmp.ExitCode)"
            if ($nbRecTmp.ExitCode -ne 0) { Show-ChildOutput $nbRecTmp "Install-Gym -RecoverOnly (carrera base temporal)" }
            Invoke-SqlNonQuery $otherInstance "master" "ALTER DATABASE [$dbName] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$dbName];"

            # Ronda 2 (bloqueante 2): base sustituida tras el renombrado (sin el marcador de la operación) -> no se borra; journal abierto
            $env:GYM_INSTALL_TEST_CRASH_AT = "base_creada"
            try { $nbSubCrash = Invoke-ChildScript $installScript $nbArgs } finally { Remove-Item Env:\GYM_INSTALL_TEST_CRASH_AT -ErrorAction SilentlyContinue }
            $nbStSub = Read-NbState
            Invoke-SqlNonQuery $otherInstance "master" "ALTER DATABASE [$dbName] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$dbName]; CREATE DATABASE [$dbName] ON (NAME = N'sustituta', FILENAME = N'$subMdf') LOG ON (NAME = N'sustituta_log', FILENAME = N'$subLdf');"
            $subFamily2 = [string](Get-GymSqlInstanceInfo -ServerInstance $otherInstance -Database $dbName).FamilyGuid
            $nbRecSub = Invoke-ChildScript $installScript ($nbBase + @("-RecoverOnly"))
            $nbStRecSub = Read-NbState
            $subFamily2Now = if (Test-OtherDbExists) { [string](Get-GymSqlInstanceInfo -ServerInstance $otherInstance -Database $dbName).FamilyGuid } else { "" }
            Assert-Check "Base sustituta sin el marcador de la operación tras el renombrado: no se elimina (código 1) y el journal queda abierto" (
                ($nbSubCrash.ExitCode -eq 99) -and ([string]$nbStSub.operacionEnCurso.creacionBase -eq "hecha") -and
                ($nbRecSub.ExitCode -eq 1) -and ($nbRecSub.Output -match 'no lleva el marcador') -and ($subFamily2Now -eq $subFamily2) -and
                ($null -ne $nbStRecSub.operacionEnCurso) -and ([string]$nbStRecSub.operacionEnCurso.fase -eq "compensacion_incompleta")
            ) "corte=$($nbSubCrash.ExitCode); recuperación=$($nbRecSub.ExitCode); sustituta intacta=$($subFamily2Now -eq $subFamily2); fase=$($nbStRecSub.operacionEnCurso.fase)"
            if ($nbRecSub.ExitCode -ne 1) { Show-ChildOutput $nbRecSub "Install-Gym -RecoverOnly (base sustituida)" }
            Invoke-SqlNonQuery $otherInstance "master" "ALTER DATABASE [$dbName] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$dbName];"
            # Con la marca de acceso cerrado puesta, como tras un corte justo después del DROP: la base ya no existe legítimamente y se cierra (#111)
            $nbTrasDrop = Read-NbState
            $nbTrasDrop.operacionEnCurso.accesoRestringido = $true
            Write-Utf8File $nbStateFile ($nbTrasDrop | ConvertTo-Json -Depth 16) $false
            $nbRecSub2 = Invoke-ChildScript $installScript ($nbBase + @("-RecoverOnly"))
            Assert-Check "Tras retirar la base sustituta, -RecoverOnly cierra el journal sin borrar nada más, aunque constara cerrada a la aplicación (código 0)" (
                ($nbRecSub2.ExitCode -eq 0) -and ($null -eq (Read-NbState).operacionEnCurso) -and -not (Test-OtherDbExists)
            ) "código $($nbRecSub2.ExitCode)"
            if ($nbRecSub2.ExitCode -ne 0) { Show-ChildOutput $nbRecSub2 "Install-Gym -RecoverOnly (tras retirar sustituta)" }

            # Ronda 2 (menor): journal que tocó SQL sin serverName registrado -> no se recupera comparando solo el texto de -ServerInstance
            $stNoSrv = Read-NbState
            $opNoSrv = [ordered]@{}
            foreach ($kv in @(
                @("formatoOperacion", 2), @("tipo", "instalacion"), @("fase", "migrando"), @("iniciadaUtc", (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")),
                @("versionOrigen", ""), @("versionDestino", [string]$manifestV1.version), @("afectaSql", $true), @("baseNueva", $true), @("creacionBase", "no_iniciada"),
                @("habiaApp", $false), @("servidorSql", $otherInstance), @("serverName", ""), @("databaseName", $dbName), @("respaldoRecuperacion", $null),
                @("manifiestoOrigen", ""), @("manifiestoDestino", ""), @("pasos", @()), @("estadoFinal", $null), @("limpiezaTrasConfirmar", @()), @("limpiezaTrasDeshacer", @()), @("historialFases", @())
            )) { $opNoSrv[$kv[0]] = $kv[1] }
            $stNoSrv | Add-Member -MemberType NoteProperty -Name "operacionEnCurso" -Value $opNoSrv -Force
            Write-Utf8File $nbStateFile ($stNoSrv | ConvertTo-Json -Depth 16) $false
            $rawNoSrvBefore = Get-Content -LiteralPath $nbStateFile -Raw -Encoding UTF8
            $rNoSrv = Invoke-ChildScript $installScript ($nbBase + @("-RecoverOnly"))
            $rawNoSrvAfter = Get-Content -LiteralPath $nbStateFile -Raw -Encoding UTF8
            Assert-Check "Journal que tocó SQL sin serverName: -RecoverOnly (mismo texto de -ServerInstance) se rechaza con instrucción y conserva el journal sin cambios" (
                ($rNoSrv.ExitCode -eq 1) -and ($rNoSrv.Output -match 'no registra el serverName') -and ($rawNoSrvAfter -eq $rawNoSrvBefore)
            ) "código $($rNoSrv.ExitCode)"
            if ($rNoSrv.ExitCode -ne 1) { Show-ChildOutput $rNoSrv "Install-Gym -RecoverOnly (sin serverName)" }
            $stNoSrv2 = Read-NbState
            $stNoSrv2.operacionEnCurso.serverName = [string](Invoke-SqlScalar $otherInstance "master" "SELECT CAST(@@SERVERNAME AS NVARCHAR(256));")
            Write-Utf8File $nbStateFile ($stNoSrv2 | ConvertTo-Json -Depth 16) $false
            $rNoSrv2 = Invoke-ChildScript $installScript ($nbBase + @("-RecoverOnly"))
            Assert-Check "Tras completar serverName con el @@SERVERNAME real, -RecoverOnly cierra el journal (código 0)" (($rNoSrv2.ExitCode -eq 0) -and ($null -eq (Read-NbState).operacionEnCurso)) "código $($rNoSrv2.ExitCode)"
            if ($rNoSrv2.ExitCode -ne 0) { Show-ChildOutput $rNoSrv2 "Install-Gym -RecoverOnly (serverName completado)" }

            # Ronda 1 (bloqueante 3): journal en formato de #38 (baseNueva sin 'creacionBase' ni identidad) en 'migrando' con la base presente:
            # se conserva el comportamiento de #38 (no se borra ni se da por ajena; journal abierto con instrucción)
            $legacyMdf = Join-Path $dbFilesOther "legado38.mdf"
            $legacyLdf = Join-Path $dbFilesOther "legado38_log.ldf"
            Invoke-SqlNonQuery $otherInstance "master" "CREATE DATABASE [$dbName] ON (NAME = N'$dbName', FILENAME = N'$legacyMdf') LOG ON (NAME = N'${dbName}_log', FILENAME = N'$legacyLdf');"
            $otherServerName = [string](Invoke-SqlScalar $otherInstance "master" "SELECT CAST(@@SERVERNAME AS NVARCHAR(256));")
            $stLegacy = Read-NbState
            $opLegacy = [ordered]@{}
            $opLegacy["formatoOperacion"] = 2
            $opLegacy["tipo"] = "instalacion"
            $opLegacy["fase"] = "migrando"
            $opLegacy["iniciadaUtc"] = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
            $opLegacy["versionOrigen"] = ""
            $opLegacy["versionDestino"] = [string]$manifestV1.version
            $opLegacy["afectaSql"] = $true
            $opLegacy["baseNueva"] = $true
            $opLegacy["habiaApp"] = $false
            $opLegacy["servidorSql"] = $otherInstance
            $opLegacy["serverName"] = $otherServerName
            $opLegacy["databaseName"] = $dbName
            $opLegacy["respaldoRecuperacion"] = $null
            $opLegacy["manifiestoOrigen"] = ""
            $opLegacy["manifiestoDestino"] = ""
            $opLegacy["pasos"] = @()
            $opLegacy["estadoFinal"] = $null
            $opLegacy["limpiezaTrasConfirmar"] = @()
            $opLegacy["limpiezaTrasDeshacer"] = @()
            $opLegacy["historialFases"] = @()
            $stLegacy | Add-Member -MemberType NoteProperty -Name "operacionEnCurso" -Value $opLegacy -Force
            Write-Utf8File $nbStateFile ($stLegacy | ConvertTo-Json -Depth 16) $false
            $rLegacy = Invoke-ChildScript $installScript ($nbBase + @("-RecoverOnly"))
            $stLegacyAfter = Read-NbState
            Assert-Check "Journal de #38 (baseNueva sin creacionBase) en 'migrando' con la base presente: no la borra ni la da por ajena; journal abierto con instrucción (código 1)" (
                ($rLegacy.ExitCode -eq 1) -and ($rLegacy.Output -match 'formato de journal anterior') -and ($rLegacy.Output -match 'RecoverOnly') -and (Test-OtherDbExists) -and
                ($null -ne $stLegacyAfter.operacionEnCurso) -and ([string]$stLegacyAfter.operacionEnCurso.fase -eq "compensacion_incompleta")
            ) "código $($rLegacy.ExitCode); fase=$($stLegacyAfter.operacionEnCurso.fase); base en B=$(Test-OtherDbExists)"
            if ($rLegacy.ExitCode -ne 1) { Show-ChildOutput $rLegacy "Install-Gym -RecoverOnly (journal #38)" }
            # Siguiendo la instrucción: se elimina la base a mano y -RecoverOnly cierra el journal
            Invoke-SqlNonQuery $otherInstance "master" "ALTER DATABASE [$dbName] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$dbName];"
            $rLegacy2 = Invoke-ChildScript $installScript ($nbBase + @("-RecoverOnly"))
            $stLegacy2 = Read-NbState
            Assert-Check "Journal de #38: tras eliminar la base a mano, -RecoverOnly cierra el journal (código 0)" (
                ($rLegacy2.ExitCode -eq 0) -and ($null -eq $stLegacy2.operacionEnCurso) -and -not (Test-OtherDbExists)
            ) "código $($rLegacy2.ExitCode)"
            if ($rLegacy2.ExitCode -ne 0) { Show-ChildOutput $rLegacy2 "Install-Gym -RecoverOnly (journal #38 tras limpiar)" }

            # N3 (bloqueante 4): actualización con -InitializeDatabase sobre la MISMA instancia de la app cuando la base aún no existe
            $nbOk = Invoke-ChildScript $installScript $nbArgs
            Assert-Check "Instalación nueva v1 en la instancia B (código 0)" (($nbOk.ExitCode -eq 0) -and (Test-OtherDbExists)) "código $($nbOk.ExitCode)"
            if ($nbOk.ExitCode -ne 0) { Show-ChildOutput $nbOk "Install-Gym (instalación nueva en B)" }
            Invoke-SqlNonQuery $otherInstance "master" "ALTER DATABASE [$dbName] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$dbName];"
            $nbUpd = Invoke-ChildScript $installScript ($nbBase + @("-PackagePath", $zipV2, "-BackupDirectory", $backupDir, "-InitializeDatabase", "-DataDirectory", $dbFilesOther))
            $nbStUpd = Read-NbState
            Assert-Check "Actualización con -InitializeDatabase y base inexistente en la MISMA instancia de la app: se acepta (instancia comparada vía master) y crea la base" (
                ($nbUpd.ExitCode -eq 0) -and ($nbUpd.Output -match 'verificada v.a master') -and (Test-OtherDbExists) -and
                ([string]$nbStUpd.actual.version -eq ("$v2Version+" + ([string]$manifestV1.commit).Substring(0, 7))) -and ($null -eq $nbStUpd.operacionEnCurso)
            ) "código $($nbUpd.ExitCode); activa=$($nbStUpd.actual.version)"
            if ($nbUpd.ExitCode -ne 0) { Show-ChildOutput $nbUpd "Install-Gym (actualización -InitializeDatabase misma instancia)" }
            # Dejar B sin base (las pruebas siguientes crean su propia base en B con los mismos archivos)
            if (Test-OtherDbExists) { Invoke-SqlNonQuery $otherInstance "master" "ALTER DATABASE [$dbName] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$dbName];" }

            # ---------- Deuda #44 (bloqueante 5): el instalador retiene el .zip verificado hasta extraerlo ----------
            $ttRoot = Join-Path $workRoot "instalacion-toctou"
            $ttPkgDir = Join-Path $workRoot "paquete-toctou"
            New-Item -ItemType Directory -Path $ttRoot, $ttPkgDir -Force | Out-Null
            $ttZip = Join-Path $ttPkgDir $zipName
            Copy-Item -LiteralPath $zipV1 -Destination $ttZip
            Copy-Item -LiteralPath "$zipV1.sha256" -Destination "$ttZip.sha256"
            $ttArgs = @("-InstallRoot", $ttRoot, "-PackagePath", $ttZip, "-VendorSdkPath", $sdkDir, "-SkipDatabase")
            $ttHeld = Start-HeldInstall -InstallScript $installScript -WorkDir $workRoot -Point "paquete_verificado" -Arguments $ttArgs -Tag "toctou"
            $ttOverwrite = "no intentado"; $ttRename = "no intentado"
            if ($ttHeld.Reached) {
                try { Copy-Item -LiteralPath $zipV2 -Destination $ttZip -Force -ErrorAction Stop; Copy-Item -LiteralPath "$zipV2.sha256" -Destination "$ttZip.sha256" -Force; $ttOverwrite = "sustituido" } catch { $ttOverwrite = "bloqueado" }
                try { Move-Item -LiteralPath $ttZip -Destination "$ttZip.movido" -ErrorAction Stop; $ttRename = "renombrado" } catch { $ttRename = "bloqueado" }
            }
            [System.IO.File]::WriteAllText($ttHeld.Release, "ok")
            if (-not $ttHeld.Process.WaitForExit(600000)) { Stop-Process -Id $ttHeld.Process.Id -Force -ErrorAction SilentlyContinue }
            $ttOut = Get-HeldInstallOutput $ttHeld
            $ttState = if (Test-Path -LiteralPath (Join-Path $ttRoot "estado\instalacion.json")) { Get-Content -LiteralPath (Join-Path $ttRoot "estado\instalacion.json") -Raw -Encoding UTF8 | ConvertFrom-Json } else { $null }
            $ttControl = $true
            try { Copy-Item -LiteralPath $zipV2 -Destination $ttZip -Force -ErrorAction Stop } catch { $ttControl = $false }
            Assert-Check "TOCTOU en el instalador: tras verificar el .zip no se puede sustituir ni renombrar hasta terminar, y se instala exactamente el paquete verificado" (
                $ttHeld.Reached -and ($ttOverwrite -eq "bloqueado") -and ($ttRename -eq "bloqueado") -and ($ttHeld.Process.ExitCode -eq 0) -and
                ($null -ne $ttState) -and ([string]$ttState.actual.version -eq [string]$manifestV1.version) -and ([string]$ttState.actual.paqueteSha256 -eq (Get-GymFileSha256 -Path $zipV1)) -and
                -not (Test-Path -LiteralPath (Join-Path $ttRoot "app\ENSAYO_V2.txt")) -and $ttControl
            ) "pausa=$($ttHeld.Reached); sustitución=$ttOverwrite; renombrado=$ttRename; código=$($ttHeld.Process.ExitCode); activa=$(if ($ttState) { $ttState.actual.version }); control tras terminar=$ttControl"
            if ($ttHeld.Process.ExitCode -ne 0) { Write-Host "      ---- salida de Install-Gym (TOCTOU) ----" -ForegroundColor DarkGray; foreach ($l in ($ttOut -split "`r?`n")) { Write-Host "      | $l" -ForegroundColor DarkGray } }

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

                # #47 (bloqueante 4): con -MigrarCadenaConexionTls se prueba la cadena CANDIDATA efectiva (la migrada que
                # usará la versión nueva, Encrypt=True;TrustServerCertificate=False) antes de activar, con y sin base, y el
                # fallo deja app, base, configuración y estado intactos sin registrar la contraseña. Data Source de red
                # (TEST-NET-1, inalcanzable) para que la nueva versión exija TLS; LocalDB no ofrece un origen "de red".
                $tlsSecret = "SintTls" + [guid]::NewGuid().ToString("N").Substring(0, 12)
                $tlsCs = "Data Source=tcp:192.0.2.10,1433;Initial Catalog=$dbName;User ID=gym_tls_sint;Password=$tlsSecret;Connect Timeout=2"
                $tlsMainCfg = Join-Path $appDir "Sistema_Gimnasio.exe.config"
                Set-GymConnectionStringsSection -ConfigPath $tlsMainCfg -SectionInfo ([PSCustomObject]@{ IsEncrypted = $false; ConnectionStrings = @{ GymDbConnection = @{ connectionString = $tlsCs; providerName = "System.Data.SqlClient" } } })
                $tlsLogsDir = Join-Path $installRoot "logs"
                foreach ($tlsCase in @(
                        @{ Label = "con base"; Extra = @("-BackupDirectory", $backupDir) },
                        @{ Label = "-SkipDatabase"; Extra = @("-SkipDatabase") })) {
                    $tlsCfgBefore = Get-TextSha256 (Get-Content -LiteralPath $tlsMainCfg -Raw -Encoding UTF8)
                    $tlsBioBefore = if (Test-Path -LiteralPath $bioCfg) { Get-TextSha256 (Get-Content -LiteralPath $bioCfg -Raw -Encoding UTF8) } else { "" }
                    $tlsStateBefore = Get-TextSha256 (Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8)
                    $tlsLogsBefore = @(Get-ChildItem -LiteralPath $tlsLogsDir -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
                    $rTls = Invoke-ChildScript $installScript ($baseArgs + @("-PackagePath", $zipV2) + $tlsCase.Extra + @("-MigrarCadenaConexionTls"))
                    $tlsNewLogsText = (@(Get-ChildItem -LiteralPath $tlsLogsDir -File -ErrorAction SilentlyContinue | Where-Object { $tlsLogsBefore -notcontains $_.FullName } | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw -ErrorAction SilentlyContinue }) -join "`n")
                    $tlsProbeLine = [string](@(($rTls.Output -split "`r?`n") | Where-Object { $_ -match 'Verificando la conexi.n con la cadena migrada de .Sistema_Gimnasio\.exe\.config.' }) | Select-Object -First 1)
                    $tlsStateAfter = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8
                    $tlsStateObj = $tlsStateAfter | ConvertFrom-Json
                    Assert-Check "#47: -MigrarCadenaConexionTls ($($tlsCase.Label)) prueba la cadena candidata migrada (Encrypt=True;TrustServerCertificate=False) antes de la conservada y antes de activar" (
                        ($rTls.ExitCode -eq 1) -and
                        ($tlsProbeLine -match 'Encrypt=True') -and ($tlsProbeLine -match 'TrustServerCertificate=False') -and ($tlsProbeLine -match '192\.0\.2\.10') -and
                        ($rTls.Output -match 'migrada a TLS por -MigrarCadenaConexionTls en .Sistema_Gimnasio\.exe\.config. no es utilizable') -and
                        ($rTls.Output -notmatch 'No se pudo conectar con la cadena GymDbConnection') -and
                        ($rTls.Output -notmatch 'Migraciones aplicadas|Activaci.n')
                    ) "código $($rTls.ExitCode); sonda=[$tlsProbeLine]"
                    Assert-Check "#47: fallo de la cadena TLS migrada ($($tlsCase.Label)) sin mutaciones: app, base, configuración y estado intactos, sin app.nueva ni journal" (
                        ((Get-DirFingerprint $appDir) -eq $appFingerprintV1) -and ((Get-DbFingerprint $testInstance $dbName) -eq $dbFingerprintV1) -and
                        ((Get-TextSha256 (Get-Content -LiteralPath $tlsMainCfg -Raw -Encoding UTF8)) -eq $tlsCfgBefore) -and
                        ((-not (Test-Path -LiteralPath $bioCfg)) -or ((Get-TextSha256 (Get-Content -LiteralPath $bioCfg -Raw -Encoding UTF8)) -eq $tlsBioBefore)) -and
                        ((Get-TextSha256 $tlsStateAfter) -eq $tlsStateBefore) -and ([string]$tlsStateObj.actual.version -eq [string]$manifestV1.version) -and ($null -eq $tlsStateObj.operacionEnCurso) -and
                        -not (Test-Path -LiteralPath (Join-Path $installRoot "app.nueva"))
                    ) "activa=$($tlsStateObj.actual.version)"
                    Assert-Check "#47: la contraseña de la cadena migrada ($($tlsCase.Label)) no aparece en la salida ni en la transcripción" (
                        ($rTls.Output.IndexOf($tlsSecret, [System.StringComparison]::Ordinal) -lt 0) -and ($tlsNewLogsText.IndexOf($tlsSecret, [System.StringComparison]::Ordinal) -lt 0)
                    ) "salida y $(@(Get-ChildItem -LiteralPath $tlsLogsDir -File -ErrorAction SilentlyContinue).Count - $tlsLogsBefore.Count) transcripción(es) nueva(s) revisadas"
                    if ($rTls.ExitCode -ne 1 -or -not $tlsProbeLine) { Show-ChildOutput $rTls "Install-Gym (-MigrarCadenaConexionTls $($tlsCase.Label))" }
                }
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

            # ---------- Item 1/2: journal de fases; corte simulado en cada fase y recuperación por fase + versión real de 'app' ----------
            $updArgs = $baseArgs + @("-PackagePath", $zipV2, "-BackupDirectory", $backupDir)
            $rbArgs = $baseArgs + @("-Rollback", "-BackupDirectory", $backupDir)
            $recArgs = $baseArgs + @("-RecoverOnly")
            $v2FullCrash = "$v2Version+" + ([string]$manifestV1.commit).Substring(0, 7)
            $v1Ver = [string]$manifestV1.version
            $previousDir = Join-Path $installRoot "app.anterior"

            function Invoke-InstallCrash([string]$Point, [string[]]$Arguments) {
                $env:GYM_INSTALL_TEST_CRASH_AT = $Point
                try { return (Invoke-ChildScript $installScript $Arguments) } finally { Remove-Item Env:\GYM_INSTALL_TEST_CRASH_AT -ErrorAction SilentlyContinue }
            }
            function Read-TestState { return (Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json) }
            function Test-NoLeftoverDirs {
                return (@(Get-ChildItem -LiteralPath $installRoot -Directory -Force | Where-Object { $_.Name -like "app.nueva" -or $_.Name -like "app.restaurando" -or $_.Name -like "app.revertida-*" -or $_.Name -like "app.anterior.prev-*" }).Count -eq 0) -and
                    -not (Test-Path -LiteralPath (Join-Path $installRoot "estado\operacion"))
            }
            function Invoke-CrashCase([string]$Label, [string]$Point, [string[]]$OpArgs, [string]$ExpectPhase, [string]$ExpectVersion, [string]$ExpectAppFp, [string]$ExpectDbFp, [string]$ExpectDecision) {
                $c = Invoke-InstallCrash $Point $OpArgs
                $stCrash = Read-TestState
                $crashOk = ($c.ExitCode -eq 99) -and ($null -ne $stCrash.operacionEnCurso) -and ([string]$stCrash.operacionEnCurso.fase -eq $ExpectPhase)
                if (-not $crashOk) { Show-ChildOutput $c "Install-Gym (corte en $Point)" }
                $rec = Invoke-ChildScript $installScript $recArgs
                $stRec = Read-TestState
                $appFp = Get-DirFingerprint $appDir
                $dbFp = Get-DbFingerprint $testInstance $dbName
                $info = Get-GymSqlInstanceInfo -ServerInstance $testInstance -Database $dbName
                $ok = $crashOk -and ($rec.ExitCode -eq 0) -and ($rec.Output -match $ExpectDecision) -and ($null -eq $stRec.operacionEnCurso) -and
                    ([string]$stRec.actual.version -eq $ExpectVersion) -and ($appFp -eq $ExpectAppFp) -and ($dbFp -eq $ExpectDbFp) -and
                    ($info.DatabaseStatus -eq "ONLINE") -and ($info.UserAccess -eq "MULTI_USER") -and (Test-NoLeftoverDirs)
                Assert-Check $Label $ok ("corte=$($c.ExitCode) fase=$($stCrash.operacionEnCurso.fase); recuperación=$($rec.ExitCode); activa=$($stRec.actual.version); app igual=$($appFp -eq $ExpectAppFp); base igual=$($dbFp -eq $ExpectDbFp); sin restos=$(Test-NoLeftoverDirs)")
                if (-not $ok) { Show-ChildOutput $rec "Install-Gym -RecoverOnly (tras corte en $Point)" }
            }

            # U1: corte tras 'preparado' (respaldo tomado, base sin migrar) -> vuelve a v1
            Invoke-CrashCase "Journal: corte en actualización tras 'preparado' -> -RecoverOnly vuelve a v1 (app y base exactas)" "preparado" $updArgs "preparado" $v1Ver $appFingerprintV1 $dbFingerprintV1 'volver al estado de origen'

            # ---------- Deuda #44 (bloqueantes 3 y 1): exclusión entre procesos y cobros posteriores al corte en 'preparado' ----------
            $held = Start-HeldInstall -InstallScript $installScript -WorkDir $workRoot -Point "preparado" -Arguments $updArgs -Tag "concurrencia"
            $stHeld = Read-TestState
            $rRecConc = Invoke-ChildScript $installScript $recArgs
            $rUpdConc = Invoke-ChildScript $installScript $updArgs
            $rRbConc = Invoke-ChildScript $installScript $rbArgs
            $stAfterConc = Read-TestState
            $heldAlive = -not $held.Process.HasExited
            Assert-Check "Exclusión entre procesos: con una actualización activa (pausada en 'preparado'), un segundo -RecoverOnly, otra actualización y un -Rollback fallan (código 1) sin tocar el journal" (
                $held.Reached -and $heldAlive -and
                ($rRecConc.ExitCode -eq 1) -and ($rRecConc.Output -match 'otra operaci.n de Install-Gym') -and -not ($rRecConc.Output -match 'Recuperaci.n de operaci.n interrumpida') -and
                ($rUpdConc.ExitCode -eq 1) -and ($rUpdConc.Output -match 'otra operaci.n de Install-Gym') -and
                ($rRbConc.ExitCode -eq 1) -and ($rRbConc.Output -match 'otra operaci.n de Install-Gym') -and
                ($null -ne $stAfterConc.operacionEnCurso) -and ([string]$stAfterConc.operacionEnCurso.fase -eq "preparado") -and
                ([string]$stAfterConc.operacionEnCurso.iniciadaUtc -eq [string]$stHeld.operacionEnCurso.iniciadaUtc) -and
                (@($stAfterConc.operacionEnCurso.historialFases).Count -eq @($stHeld.operacionEnCurso.historialFases).Count)
            ) "pausa=$($held.Reached) viva=$heldAlive; -RecoverOnly=$($rRecConc.ExitCode); actualización=$($rUpdConc.ExitCode); -Rollback=$($rRbConc.ExitCode); fase=$($stAfterConc.operacionEnCurso.fase)"
            if ($rRecConc.ExitCode -ne 1) { Show-ChildOutput $rRecConc "Install-Gym -RecoverOnly concurrente" }
            # El proceso activo se corta (equivale a un corte de luz tras persistir 'preparado')
            if (-not $held.Process.HasExited) { Stop-Process -Id $held.Process.Id -Force -ErrorAction SilentlyContinue }
            [void]$held.Process.WaitForExit(60000)
            # Otro puesto registra un cobro DESPUÉS del corte (la base nunca se migró)
            Invoke-SqlNonQuery $testInstance $dbName @"
INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) VALUES (N'ensayo_corte', N'Operador Corte Sintético', N'recepcion', N'hash_sintetico', N'sal_sintetica');
DECLARE @OpId BIGINT = SCOPE_IDENTITY();
DECLARE @PlanId BIGINT = (SELECT TOP 1 id FROM dbo.Membresias WHERE nombre = N'Plan Ensayo Reversion');
INSERT INTO dbo.Pagos (IdMembresia, Fecha, Monto, MedioPago, OperadorId, OperadorUsuario, OperadorNombreHistorico)
VALUES (@PlanId, '2026-02-01', 777.77, N'Efectivo', @OpId, N'ensayo_corte', N'Operador Corte Sintético');
"@
            $cobroAntes = [int](Invoke-SqlScalar $testInstance $dbName "SELECT COUNT(*) FROM dbo.Pagos WHERE OperadorUsuario = N'ensayo_corte' AND Monto = 777.77;")
            $rRecCobro = Invoke-ChildScript $installScript $recArgs
            $stRecCobro = Read-TestState
            $cobroDespues = [int](Invoke-SqlScalar $testInstance $dbName "SELECT COUNT(*) FROM dbo.Pagos WHERE OperadorUsuario = N'ensayo_corte' AND Monto = 777.77;")
            $infoCobro = Get-GymSqlInstanceInfo -ServerInstance $testInstance -Database $dbName
            Assert-Check "Corte en 'preparado' + cobro posterior: -RecoverOnly limpia solo la app (no restaura SQL) y el cobro se conserva" (
                ($cobroAntes -eq 1) -and ($rRecCobro.ExitCode -eq 0) -and ($rRecCobro.Output -match 'volver al estado de origen') -and ($rRecCobro.Output -match 'NO se restaura') -and
                -not ($rRecCobro.Output -match 'Compensando la base') -and ($cobroDespues -eq 1) -and ($null -eq $stRecCobro.operacionEnCurso) -and
                ([string]$stRecCobro.actual.version -eq $v1Ver) -and ((Get-DirFingerprint $appDir) -eq $appFingerprintV1) -and (Test-NoLeftoverDirs) -and
                ($infoCobro.DatabaseStatus -eq "ONLINE") -and ($infoCobro.UserAccess -eq "MULTI_USER")
            ) "cobro antes=$cobroAntes después=$cobroDespues; recuperación=$($rRecCobro.ExitCode); activa=$($stRecCobro.actual.version)"
            if ($rRecCobro.ExitCode -ne 0 -or $cobroDespues -ne 1) { Show-ChildOutput $rRecCobro "Install-Gym -RecoverOnly (corte en preparado con cobro posterior)"; Write-Host (Get-HeldInstallOutput $held) }
            # Retirar el cobro sintético para que la huella de la base vuelva a la v1 de referencia
            Invoke-SqlNonQuery $testInstance $dbName "DELETE FROM dbo.Pagos WHERE OperadorUsuario = N'ensayo_corte'; DELETE FROM dbo.Operadores WHERE usuario = N'ensayo_corte';"
            Assert-Check "Huella de la base vuelve a la v1 de referencia tras retirar el cobro sintético" ((Get-DbFingerprint $testInstance $dbName) -eq $dbFingerprintV1)

            # Bloqueo exclusivo de archivo (segunda barrera, p. ej. otra sesión/equipo): con estado\.instalador.lock ocupado, -RecoverOnly falla sin cambios
            $lockFilePath = Join-Path $installRoot "estado\.instalador.lock"
            $extLock = New-Object System.IO.FileStream($lockFilePath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
            try {
                $stLockBefore = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8
                $rLockFile = Invoke-ChildScript $installScript $recArgs
                $stLockAfter = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8
            } finally { $extLock.Dispose() }
            Remove-Item -LiteralPath $lockFilePath -Force -ErrorAction SilentlyContinue
            Assert-Check "Exclusión entre procesos: con el bloqueo exclusivo de estado\.instalador.lock ocupado, -RecoverOnly falla (código 1) sin tocar el estado" (
                ($rLockFile.ExitCode -eq 1) -and ($rLockFile.Output -match 'bloqueo exclusivo') -and ($stLockAfter -eq $stLockBefore)
            ) "código $($rLockFile.ExitCode)"
            $rFree = Invoke-ChildScript $installScript $recArgs
            Assert-Check "Exclusión entre procesos: al terminar se libera (otra ejecución entra) y no queda el archivo de bloqueo" (
                ($rFree.ExitCode -eq 0) -and -not (Test-Path -LiteralPath $lockFilePath)
            ) "código $($rFree.ExitCode)"
            # ---------- #83: dos puestos sobre la misma base (bloqueo perdido y compensación tardía) ----------
            $refBak83 = Join-Path $dbFilesMain "ensayo83-referencia.bak"
            Invoke-SqlNonQuery $testInstance $dbName "BACKUP DATABASE [$dbName] TO DISK = N'$refBak83' WITH COPY_ONLY, INIT, CHECKSUM;"
            function Restore-Referencia83 {
                Invoke-SqlNonQuery $testInstance "master" "ALTER DATABASE [$dbName] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; RESTORE DATABASE [$dbName] FROM DISK = N'$refBak83' WITH REPLACE; ALTER DATABASE [$dbName] SET MULTI_USER;"
            }
            function Stop-MigrationLockSession {
                # Simula el corte de la conexión que tiene el bloqueo; devuelve si estaba tomado y quedó libre.
                $sqlLock = "SELECT ISNULL(MAX(request_session_id), 0) FROM sys.dm_tran_locks WHERE resource_type = N'APPLICATION' AND request_status = N'GRANT';"
                $spid83 = [int](Invoke-SqlScalar $testInstance "master" $sqlLock)
                if ($spid83 -eq 0) { return $false }
                Invoke-SqlNonQuery $testInstance "master" "KILL $spid83;"
                for ($n = 0; $n -lt 50; $n++) {
                    if ([int](Invoke-SqlScalar $testInstance "master" $sqlLock) -eq 0) { return $true }
                    Start-Sleep -Milliseconds 200
                }
                return $false
            }
            function Complete-HeldInstall($Held) {
                [System.IO.File]::WriteAllText($Held.Release, "ok")
                if (-not $Held.Process.WaitForExit(600000)) { Stop-Process -Id $Held.Process.Id -Force -ErrorAction SilentlyContinue }
                $Held.Process.WaitForExit()
                return [PSCustomObject]@{ ExitCode = $Held.Process.ExitCode; Output = (Get-HeldInstallOutput $Held) }
            }

            # (2) El puesto pierde el bloqueo a mitad y nadie más toca la base: no aplica nada más, restaura su respaldo y queda en v1
            $held83 = Start-HeldInstall -InstallScript $installScript -WorkDir $workRoot -Point "migrando" -Arguments $updArgs -Tag "bloqueo-perdido"
            $cortado83 = Stop-MigrationLockSession
            $r83 = Complete-HeldInstall $held83
            $st83 = Read-TestState
            Assert-Check "Bloqueo de migración perdido a mitad: no sigue migrando sin él; sin otro puesto de por medio, compensa y vuelve a v1 (#83)" (
                $held83.Reached -and $cortado83 -and ($r83.ExitCode -eq 1) -and ($r83.Output -match 'Se perdi. el bloqueo de migraci.n') -and ($r83.Output -notmatch 'Migraciones aplicadas') -and
                ($null -eq $st83.operacionEnCurso) -and ([string]$st83.actual.version -eq $v1Ver) -and ((Get-DirFingerprint $appDir) -eq $appFingerprintV1) -and
                ((Get-DbFingerprint $testInstance $dbName) -eq $dbFingerprintV1) -and (Test-NoLeftoverDirs)
            ) "pausa=$($held83.Reached); bloqueo cortado=$cortado83; código=$($r83.ExitCode)"
            if (($r83.ExitCode -ne 1) -or ($null -ne $st83.operacionEnCurso)) { Show-ChildOutput $r83 "Install-Gym (bloqueo perdido)" }

            # (1) y (2) Lo mismo, pero otro puesto toma el bloqueo libre, actualiza la base y trabaja con ella antes de que el primero siga
            $held83 = Start-HeldInstall -InstallScript $installScript -WorkDir $workRoot -Point "migrando" -Arguments $updArgs -Tag "otro-puesto"
            $cortado83 = Stop-MigrationLockSession
            $otro83 = Invoke-ChildScript $installScript @("-InstallRoot", (Join-Path $workRoot "instalacion-otro-puesto"), "-ServerInstance", $testInstance, "-SqlcmdPath", $sqlcmdExe, "-PackagePath", $zipV2, "-BackupDirectory", $backupDir, "-VendorSdkPath", $sdkDir)
            if ($otro83.ExitCode -ne 0) { Show-ChildOutput $otro83 "Install-Gym (otro puesto)" }
            Invoke-SqlNonQuery $testInstance $dbName "INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES (N'Plan Otro Puesto', 1, 83.00, N'Meses');"
            $fpOtro83 = Get-DbFingerprint $testInstance $dbName
            $r83 = Complete-HeldInstall $held83
            $st83 = Read-TestState
            Assert-Check "Compensación tardía: si otro puesto actualizó la base, el instalador que perdió el bloqueo ni la migra ni restaura su respaldo encima (#83)" (
                $held83.Reached -and $cortado83 -and ($otro83.ExitCode -eq 0) -and ($r83.ExitCode -eq 1) -and ($r83.Output -match 'no se restaura ni se elimina') -and
                ($r83.Output -match '-RecoverOnly -SkipDatabase') -and ($r83.Output -notmatch 'restaurada \(ONLINE') -and
                ((Get-DbFingerprint $testInstance $dbName) -eq $fpOtro83) -and ([string]$st83.operacionEnCurso.fase -eq "compensacion_incompleta")
            ) "pausa=$($held83.Reached); bloqueo cortado=$cortado83; otro puesto=$($otro83.ExitCode); código=$($r83.ExitCode); fase=$($st83.operacionEnCurso.fase)"
            if ($r83.Output -notmatch 'no se restaura ni se elimina') { Show-ChildOutput $r83 "Install-Gym (compensación tardía)" }
            $rec83 = Invoke-ChildScript $installScript $recArgs
            Assert-Check "-RecoverOnly posterior tampoco restaura sobre la base que actualizó otro puesto (#83)" (
                ($rec83.ExitCode -eq 1) -and ($rec83.Output -match 'no se restaura ni se elimina') -and ((Get-DbFingerprint $testInstance $dbName) -eq $fpOtro83) -and ($null -ne (Read-TestState).operacionEnCurso)
            ) "código $($rec83.ExitCode)"
            $cierre83 = Invoke-ChildScript $installScript ($recArgs + @("-SkipDatabase"))
            $st83 = Read-TestState
            Assert-Check "-RecoverOnly -SkipDatabase cierra esa operación: aplicación en v1 y base del otro puesto intacta (#83)" (
                ($cierre83.ExitCode -eq 0) -and ($null -eq $st83.operacionEnCurso) -and ([string]$st83.actual.version -eq $v1Ver) -and ((Get-DirFingerprint $appDir) -eq $appFingerprintV1) -and
                ((Get-DbFingerprint $testInstance $dbName) -eq $fpOtro83) -and (Test-NoLeftoverDirs)
            ) "código $($cierre83.ExitCode)"
            if ($cierre83.ExitCode -ne 0) { Show-ChildOutput $cierre83 "Install-Gym -RecoverOnly -SkipDatabase" }
            Restore-Referencia83

            # (1) Un instalador antiguo, que no respeta el bloqueo, restaura su respaldo (anterior) con la operación de este puesto a medias
            $corte83 = Invoke-InstallCrash "base_migrada" $updArgs
            Restore-Referencia83
            # La depuración de msdb por antigüedad del respaldo borra esa restauración y conserva el respaldo de este puesto (más reciente).
            $setCorte83 = [string](Read-TestState).operacionEnCurso.respaldoRecuperacion.backupSetGuid
            Invoke-SqlNonQuery $testInstance "master" "DECLARE @d DATETIME = (SELECT MAX(backup_finish_date) FROM msdb.dbo.backupset WHERE backup_set_uuid = '$setCorte83'); EXEC msdb.dbo.sp_delete_backuphistory @oldest_date = @d;"
            $historial83 = [string](Invoke-SqlScalar $testInstance "master" "SELECT CAST((SELECT COUNT(*) FROM msdb.dbo.backupset WHERE backup_set_uuid = '$setCorte83') AS VARCHAR(9)) + '|' + CAST((SELECT COUNT(*) FROM msdb.dbo.restorehistory WHERE destination_database_name = N'$dbName') AS VARCHAR(9));")
            Invoke-SqlNonQuery $testInstance $dbName "INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) VALUES (N'Plan Posterior', 1, 84.00, N'Meses');"
            $fpAntiguo83 = Get-DbFingerprint $testInstance $dbName
            $rec83 = Invoke-ChildScript $installScript $recArgs
            $fpTrasRec83 = Get-DbFingerprint $testInstance $dbName

            # #111: la operación llegó a restaurar y falló después (se simula en el journal), así que cerrarla puede tener que reabrir la base.
            # Con otra instancia no toca nada; con la base OFFLINE no la da por reabierta y dice cómo ponerla en línea. Se ejecuta ese comando tal
            # cual y el cierre siguiente comprueba la base, la reabre y termina.
            $st111 = Read-TestState
            $st111.operacionEnCurso.restauracionIniciada = $true
            Write-Utf8File $stateFile ($st111 | ConvertTo-Json -Depth 16) $false
            $raw111 = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8
            Invoke-SqlNonQuery $otherInstance "master" "ALTER DATABASE [$dbName] SET RESTRICTED_USER WITH ROLLBACK IMMEDIATE;"
            $rOtra111 = Invoke-ChildScript $installScript @("-InstallRoot", $installRoot, "-ServerInstance", $otherInstance, "-RecoverOnly", "-SkipDatabase")
            $accesoOtra111 = [string](Get-GymSqlInstanceInfo -ServerInstance $otherInstance -Database $dbName).UserAccess
            Invoke-SqlNonQuery $otherInstance "master" "ALTER DATABASE [$dbName] SET MULTI_USER;"
            Assert-Check "-RecoverOnly -SkipDatabase con otra -ServerInstance: no cambia el acceso de esa base, conserva la operación sin cambios y lo dice (#111)" (
                [bool]$st111.operacionEnCurso.baseConservada -and ($rOtra111.ExitCode -eq 1) -and ($rOtra111.Output -match 'No se recupera contra otra instancia') -and ($accesoOtra111 -eq "RESTRICTED_USER") -and
                ((Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8) -eq $raw111)
            ) "código $($rOtra111.ExitCode); acceso en la otra=$accesoOtra111"
            if ($rOtra111.ExitCode -ne 1) { Show-ChildOutput $rOtra111 "Install-Gym -RecoverOnly -SkipDatabase (otra instancia)" }
            Invoke-SqlNonQuery $testInstance "master" "ALTER DATABASE [$dbName] SET RESTRICTED_USER WITH ROLLBACK IMMEDIATE; ALTER DATABASE [$dbName] SET OFFLINE WITH ROLLBACK IMMEDIATE;"
            $rOff111 = Invoke-ChildScript $installScript ($recArgs + @("-SkipDatabase"))
            $stOff111 = Read-TestState
            $comando111 = [regex]::Match($rOff111.Output, 'sqlcmd -S "([^"]+)" -E -b -Q "([^"]+)"')
            Assert-Check "Base OFFLINE al reabrirla: no se da por reabierta, conserva la marca y solo propone ponerla en línea y repetir (#111)" (
                ($rOff111.ExitCode -eq 1) -and ($null -ne $stOff111.operacionEnCurso) -and [bool]$stOff111.operacionEnCurso.restauracionIniciada -and
                $comando111.Success -and ($comando111.Groups[1].Value -eq $testInstance) -and ($comando111.Groups[2].Value -eq "ALTER DATABASE [$dbName] SET ONLINE;") -and
                ($rOff111.Output -match 'base correcta') -and ($rOff111.Output -match 'repita Install-Gym\.ps1 -RecoverOnly -SkipDatabase')
            ) "código $($rOff111.ExitCode); comando=[$($comando111.Value)]"
            if (-not $comando111.Success) { Show-ChildOutput $rOff111 "Install-Gym -RecoverOnly -SkipDatabase (base OFFLINE)" }
            Invoke-SqlNonQuery $testInstance "master" $(if ($comando111.Success) { $comando111.Groups[2].Value } else { "ALTER DATABASE [$dbName] SET ONLINE;" })
            $accesoEnLinea111 = [string](Get-GymSqlInstanceInfo -ServerInstance $testInstance -Database $dbName).UserAccess

            $cierre83 = Invoke-ChildScript $installScript ($recArgs + @("-SkipDatabase"))
            Assert-Check "Base restaurada por un instalador antiguo durante la operación, sin rastro en msdb: -RecoverOnly lo detecta y no restaura encima; se cierra con -SkipDatabase (#83)" (
                ($corte83.ExitCode -eq 99) -and ($historial83 -eq "1|0") -and ($rec83.ExitCode -eq 1) -and ($rec83.Output -match 'ya no lleva la marca') -and ($fpTrasRec83 -eq $fpAntiguo83) -and
                ($cierre83.ExitCode -eq 0) -and ((Get-DbFingerprint $testInstance $dbName) -eq $fpAntiguo83) -and ($null -eq (Read-TestState).operacionEnCurso)
            ) "corte=$($corte83.ExitCode); respaldo propio|restauraciones en msdb=$historial83; recuperación=$($rec83.ExitCode); cierre=$($cierre83.ExitCode)"
            $accesoCierre111 = [string](Get-GymSqlInstanceInfo -ServerInstance $testInstance -Database $dbName).UserAccess
            Assert-Check "Puesta en línea, la base sigue cerrada hasta que -RecoverOnly -SkipDatabase la comprueba y la reabre (#111)" (
                ($accesoEnLinea111 -eq "RESTRICTED_USER") -and ($cierre83.ExitCode -eq 0) -and ($accesoCierre111 -eq "MULTI_USER")) "$accesoEnLinea111 -> $accesoCierre111"
            if (($rec83.ExitCode -ne 1) -or ($cierre83.ExitCode -ne 0)) { Show-ChildOutput $rec83 "Install-Gym -RecoverOnly (restaurada por otro)"; Show-ChildOutput $cierre83 "Install-Gym -RecoverOnly -SkipDatabase" }
            Restore-Referencia83
            Assert-Check "Huella de la base vuelve a la v1 de referencia tras los ensayos con dos puestos (#83)" ((Get-DbFingerprint $testInstance $dbName) -eq $dbFingerprintV1)

            # U2: corte tras 'base_migrada' (base en v2, carpetas sin tocar). #83: antes de recuperar, una edición y un respaldo que desaparece.
            function Get-AccesoBase83 { return [string](Get-GymSqlInstanceInfo -ServerInstance $testInstance -Database $dbName).UserAccess }
            $cU2 = Invoke-InstallCrash "base_migrada" $updArgs
            $stU2 = Read-TestState
            $accesoU2 = Get-AccesoBase83
            Invoke-SqlNonQuery $testInstance $dbName "UPDATE dbo.Membresias SET duracion = duracion + 1 WHERE nombre = N'Plan Ensayo Reversion';"
            $fpEdit83 = Get-DbFingerprint $testInstance $dbName
            $recEdit83 = Invoke-ChildScript $installScript $recArgs
            Assert-Check "Una edición posterior a la migración (sin altas ni bajas) detiene -RecoverOnly: no se restaura encima y la base queda accesible (#83)" (
                ($cU2.ExitCode -eq 99) -and ([string]$stU2.operacionEnCurso.fase -eq "base_migrada") -and ($accesoU2 -eq "MULTI_USER") -and
                ($recEdit83.ExitCode -eq 1) -and ($recEdit83.Output -match 'dbo\.Membresias tiene filas modificadas') -and
                ((Get-DbFingerprint $testInstance $dbName) -eq $fpEdit83) -and ((Get-AccesoBase83) -eq "MULTI_USER") -and ($null -ne (Read-TestState).operacionEnCurso)
            ) "corte=$($cU2.ExitCode) acceso=$accesoU2; recuperación=$($recEdit83.ExitCode); acceso después=$(Get-AccesoBase83)"
            if ($recEdit83.Output -notmatch 'filas modificadas') { Show-ChildOutput $recEdit83 "Install-Gym -RecoverOnly (edición posterior)" }
            Invoke-SqlNonQuery $testInstance $dbName "UPDATE dbo.Membresias SET duracion = duracion - 1 WHERE nombre = N'Plan Ensayo Reversion';"

            $bakU2 = [string]$stU2.operacionEnCurso.respaldoRecuperacion.archivo
            $heldBak83 = Start-HeldInstall -InstallScript $installScript -WorkDir $workRoot -Point "base_cerrada" -Arguments $recArgs -Tag "respaldo-perdido"
            $accesoCerrada83 = Get-AccesoBase83
            if ($heldBak83.Reached) { Move-Item -LiteralPath $bakU2 -Destination "$bakU2.apartado" }
            $rBak83 = Complete-HeldInstall $heldBak83
            $stBak83 = Read-TestState
            Assert-Check "Respaldo que desaparece con la base ya cerrada: no se restaura, la base vuelve a MULTI_USER y se ofrece conservarla (#83)" (
                $heldBak83.Reached -and ($accesoCerrada83 -eq "RESTRICTED_USER") -and ($rBak83.ExitCode -eq 1) -and ($rBak83.Output -match 'Comprobaci.n final del respaldo') -and
                ($rBak83.Output -match '-RecoverOnly -SkipDatabase') -and ((Get-AccesoBase83) -eq "MULTI_USER") -and ($null -ne $stBak83.operacionEnCurso) -and -not [bool]$stBak83.operacionEnCurso.accesoRestringido
            ) "pausa=$($heldBak83.Reached); acceso cerrada=$accesoCerrada83; código=$($rBak83.ExitCode); acceso después=$(Get-AccesoBase83)"
            if ($rBak83.ExitCode -ne 1) { Show-ChildOutput $rBak83 "Install-Gym -RecoverOnly (respaldo perdido)" }
            if (Test-Path -LiteralPath "$bakU2.apartado") { Move-Item -LiteralPath "$bakU2.apartado" -Destination $bakU2 }
            $recU2 = Invoke-ChildScript $installScript $recArgs
            $stRecU2 = Read-TestState
            Assert-Check "Journal: corte en actualización tras 'base_migrada' -> -RecoverOnly restaura la base y vuelve a v1 (también tras las dos paradas anteriores)" (
                ($recU2.ExitCode -eq 0) -and ($recU2.Output -match 'volver al estado de origen') -and ($null -eq $stRecU2.operacionEnCurso) -and ([string]$stRecU2.actual.version -eq $v1Ver) -and
                ((Get-DirFingerprint $appDir) -eq $appFingerprintV1) -and ((Get-DbFingerprint $testInstance $dbName) -eq $dbFingerprintV1) -and ((Get-AccesoBase83) -eq "MULTI_USER") -and (Test-NoLeftoverDirs)
            ) "recuperación=$($recU2.ExitCode); activa=$($stRecU2.actual.version); acceso=$(Get-AccesoBase83)"
            if ($recU2.ExitCode -ne 0) { Show-ChildOutput $recU2 "Install-Gym -RecoverOnly (tras corte en base_migrada)" }
            # U2b: corte tras el renombrado intermedio 'app_a_anterior' ('app' ausente, 'app.nueva' sin mover) -> deshace renombrados, restaura base y vuelve a v1
            Invoke-CrashCase "Journal: corte en actualización tras renombrado intermedio (app ausente) -> -RecoverOnly deshace renombrados y vuelve a v1" "renombrado:app_a_anterior" $updArgs "activando_app" $v1Ver $appFingerprintV1 $dbFingerprintV1 'volver al estado de origen'

            # Item 2 (U3): falla el último renombrado Y la devolución de la carpeta original -> se conserva operacionEnCurso y se sale con error
            $env:GYM_INSTALL_TEST_FAIL_MOVE = "app.nueva>app;app.anterior>app"
            try { $rBlocked = Invoke-ChildScript $installScript $updArgs } finally { Remove-Item Env:\GYM_INSTALL_TEST_FAIL_MOVE -ErrorAction SilentlyContinue }
            $stBlocked = Read-TestState
            Assert-Check "Compensación incompleta (renombrado y devolución bloqueados): código 1, operacionEnCurso conservada con detalle y sin ocultar que falta 'app'" (
                ($rBlocked.ExitCode -eq 1) -and ($rBlocked.Output -match 'Compensaci.n incompleta') -and ($rBlocked.Output -match 'RecoverOnly') -and
                ($null -ne $stBlocked.operacionEnCurso) -and ([string]$stBlocked.operacionEnCurso.fase -eq "compensacion_incompleta") -and
                (-not [string]::IsNullOrWhiteSpace([string]$stBlocked.operacionEnCurso.detalleError)) -and -not (Test-Path -LiteralPath $appDir)
            ) "código $($rBlocked.ExitCode); fase=$($stBlocked.operacionEnCurso.fase); app existe=$(Test-Path -LiteralPath $appDir)"
            if ($rBlocked.ExitCode -ne 1) { Show-ChildOutput $rBlocked "Install-Gym (renombrados bloqueados)" }
            $rRecBlocked = Invoke-ChildScript $installScript $recArgs
            $stRecBlocked = Read-TestState
            Assert-Check "Tras compensación incompleta, -RecoverOnly devuelve carpetas y base a v1 y limpia el journal" (
                ($rRecBlocked.ExitCode -eq 0) -and ($null -eq $stRecBlocked.operacionEnCurso) -and ([string]$stRecBlocked.actual.version -eq $v1Ver) -and
                ((Get-DirFingerprint $appDir) -eq $appFingerprintV1) -and ((Get-DbFingerprint $testInstance $dbName) -eq $dbFingerprintV1) -and (Test-NoLeftoverDirs)
            ) "código $($rRecBlocked.ExitCode); activa=$($stRecBlocked.actual.version)"
            if ($rRecBlocked.ExitCode -ne 0) { Show-ChildOutput $rRecBlocked "Install-Gym -RecoverOnly (tras compensación incompleta)" }

            # U4: corte justo tras el ÚLTIMO renombrado y antes de registrarlo -> 'app' ya es v2 y la base v2: completa hacia delante (no restaura v1)
            $cU4 = Invoke-InstallCrash "renombrado:nueva_a_app" $updArgs
            $stU4 = Read-TestState
            $rRecU4 = Invoke-ChildScript $installScript $recArgs
            $stRecU4 = Read-TestState
            $v2Applied = [int](Invoke-SqlScalar $testInstance $dbName "SELECT CASE WHEN OBJECT_ID(N'dbo.EnsayoActualizacion') IS NOT NULL AND (SELECT precio FROM dbo.Membresias WHERE nombre = N'Plan Ensayo Reversion') = 101.00 THEN 1 ELSE 0 END;")
            Assert-Check "Journal: corte tras el último renombrado (sin registrar) -> -RecoverOnly completa hacia delante: app v2 + base v2, estado v2" (
                ($cU4.ExitCode -eq 99) -and ([string]$stU4.operacionEnCurso.fase -eq "activando_app") -and ($rRecU4.ExitCode -eq 0) -and ($rRecU4.Output -match 'completar hacia delante') -and
                ($null -eq $stRecU4.operacionEnCurso) -and ([string]$stRecU4.actual.version -eq $v2FullCrash) -and ([string]$stRecU4.anterior.version -eq $v1Ver) -and
                ([string]$stRecU4.respaldoPrevioMigracion.paraVersion -eq $v2FullCrash) -and (Test-Path -LiteralPath (Join-Path $appDir "ENSAYO_V2.txt")) -and
                ((Get-DirFingerprint $previousDir) -eq $appFingerprintV1) -and ($v2Applied -eq 1) -and (Test-NoLeftoverDirs)
            ) "corte=$($cU4.ExitCode) fase=$($stU4.operacionEnCurso.fase); recuperación=$($rRecU4.ExitCode); activa=$($stRecU4.actual.version); migración v2=$v2Applied"
            if ($rRecU4.ExitCode -ne 0) { Show-ChildOutput $rRecU4 "Install-Gym -RecoverOnly (corte tras renombrado)" }
            $appFpV2Crash = Get-DirFingerprint $appDir
            $dbFpV2Crash = Get-DbFingerprint $testInstance $dbName

            # R1/R2: cortes en la reversión antes de activar carpetas -> se vuelve a v2 (restaura el respaldo de seguridad)
            Invoke-CrashCase "Journal: corte en reversión tras 'preparado' -> -RecoverOnly mantiene v2 (app y base exactas)" "preparado" $rbArgs "preparado" $v2FullCrash $appFpV2Crash $dbFpV2Crash 'volver al estado de origen'
            Invoke-CrashCase "Journal: corte en reversión tras 'base_restaurada' (base ya en v1) -> -RecoverOnly restaura el respaldo de seguridad y mantiene v2" "base_restaurada" $rbArgs "base_restaurada" $v2FullCrash $appFpV2Crash $dbFpV2Crash 'volver al estado de origen'
            # #83 (2): la reversión tampoco restaura sin el bloqueo; al perderlo compensa y mantiene v2
            $held83 = Start-HeldInstall -InstallScript $installScript -WorkDir $workRoot -Point "restaurando_base" -Arguments $rbArgs -Tag "reversion-sin-bloqueo"
            $cortado83 = Stop-MigrationLockSession
            $r83 = Complete-HeldInstall $held83
            $st83 = Read-TestState
            Assert-Check "Reversión con el bloqueo de migración perdido: no restaura la versión previa sin él y mantiene v2 (#83)" (
                $held83.Reached -and $cortado83 -and ($r83.ExitCode -eq 1) -and ($r83.Output -match 'Se perdi. el bloqueo de migraci.n') -and ($null -eq $st83.operacionEnCurso) -and
                ([string]$st83.actual.version -eq $v2FullCrash) -and ((Get-DirFingerprint $appDir) -eq $appFpV2Crash) -and ((Get-DbFingerprint $testInstance $dbName) -eq $dbFpV2Crash)
            ) "pausa=$($held83.Reached); bloqueo cortado=$cortado83; código=$($r83.ExitCode); activa=$($st83.actual.version)"
            if (($r83.ExitCode -ne 1) -or ($null -ne $st83.operacionEnCurso)) { Show-ChildOutput $r83 "Install-Gym -Rollback (bloqueo perdido)" }
            # R3: corte tras el último renombrado de la reversión -> 'app' ya es v1 y la base v1: completa hacia delante
            Invoke-CrashCase "Journal: corte en reversión tras el último renombrado (sin registrar) -> -RecoverOnly completa hacia delante en v1" "renombrado:restaurando_a_app" $rbArgs "activando_app" $v1Ver $appFingerprintV1 $dbFingerprintV1 'completar hacia delante'
            $stR3 = Read-TestState
            Assert-Check "Tras completar la reversión recuperada: sin versión previa ni app.anterior (borrada solo tras confirmar)" (
                ($null -eq $stR3.anterior) -and -not (Test-Path -LiteralPath $previousDir) -and @($stR3.limpiezaPendiente).Count -eq 0
            ) "anterior=$($stR3.anterior.version)"
            # U5/R4: cortes tras 'app_activada' (antes de confirmar) -> completan hacia delante
            Invoke-CrashCase "Journal: corte en actualización tras 'app_activada' -> -RecoverOnly completa hacia delante en v2" "app_activada" $updArgs "app_activada" $v2FullCrash $appFpV2Crash $dbFpV2Crash 'completar hacia delante'
            # R4, con la base OFFLINE al recuperar (#111): no se da por completada; al volver la base, se completa.
            $cR4 = Invoke-InstallCrash "app_activada" $rbArgs
            $rawR4 = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8
            Invoke-SqlNonQuery $testInstance "master" "ALTER DATABASE [$dbName] SET OFFLINE WITH ROLLBACK IMMEDIATE;"
            $offR4 = Invoke-ChildScript $installScript $recArgs
            $rawOffR4 = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8
            Invoke-SqlNonQuery $testInstance "master" "ALTER DATABASE [$dbName] SET ONLINE;"
            Assert-Check "Corte tras 'app_activada' con la base OFFLINE: -RecoverOnly no la da por completada, conserva la operación sin cambios y dice el siguiente paso (#111)" (
                ($cR4.ExitCode -eq 99) -and ($offR4.ExitCode -eq 1) -and ($offR4.Output -match 'no se da por completada') -and ($offR4.Output -match 'SET ONLINE;" y repita Install-Gym\.ps1 -RecoverOnly') -and
                ($offR4.Output -notmatch 'Recuperaci.n completada') -and ($rawOffR4 -eq $rawR4) -and ([string]($rawOffR4 | ConvertFrom-Json).operacionEnCurso.fase -eq "app_activada")
            ) "corte=$($cR4.ExitCode); recuperación=$($offR4.ExitCode)"
            if ($offR4.ExitCode -ne 1) { Show-ChildOutput $offR4 "Install-Gym -RecoverOnly (app_activada, base OFFLINE)" }
            $recR4 = Invoke-ChildScript $installScript $recArgs
            $stR4 = Read-TestState
            Assert-Check "Journal: corte en reversión tras 'app_activada' -> -RecoverOnly completa hacia delante en v1 cuando la base vuelve a estar ONLINE" (
                ($recR4.ExitCode -eq 0) -and ($recR4.Output -match 'completar hacia delante') -and ($null -eq $stR4.operacionEnCurso) -and ([string]$stR4.actual.version -eq $v1Ver) -and
                ((Get-DirFingerprint $appDir) -eq $appFingerprintV1) -and ((Get-DbFingerprint $testInstance $dbName) -eq $dbFingerprintV1) -and ((Get-AccesoBase83) -eq "MULTI_USER") -and (Test-NoLeftoverDirs)
            ) "recuperación=$($recR4.ExitCode); activa=$($stR4.actual.version); acceso=$(Get-AccesoBase83)"
            if ($recR4.ExitCode -ne 0) { Show-ChildOutput $recR4 "Install-Gym -RecoverOnly (tras corte en app_activada)" }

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

            # Regresión (#44): una base ONLINE con AUTO_CLOSE y cerrada devuelve family_guid NULL en sys.database_recovery_status
            # leída desde master; Get-GymSqlInstanceInfo debe leer igualmente su identidad (si no, toda restauración se rechaza).
            # Que LocalDB cierre la base es asíncrono y no observable a voluntad, así que la condición NULL se aísla de forma
            # determinista: en el ámbito del módulo se sustituye SOLO el lector privado desde master por uno que devuelve NULL,
            # y la lectura de respaldo (Read-RecoveryIdentityInDatabase) corre de verdad contra SQL activo.
            $acDb = "GymAutoClose_$sfx"
            $acMdf = Join-Path $dbFilesMain "$acDb.mdf"
            $acLdf = Join-Path $dbFilesMain "$($acDb)_log.ldf"
            $gymMod = Get-Module GymPackage.Common
            Assert-Check "Lectores de identidad privados: Read-RecoveryIdentityFromMaster/InDatabase existen en el módulo y no se exportan" (
                ($null -ne $gymMod) -and
                ($null -ne (& $gymMod { Get-Command Read-RecoveryIdentityFromMaster -CommandType Function -ErrorAction SilentlyContinue })) -and
                ($null -ne (& $gymMod { Get-Command Read-RecoveryIdentityInDatabase -CommandType Function -ErrorAction SilentlyContinue })) -and
                -not $gymMod.ExportedFunctions.ContainsKey("Read-RecoveryIdentityFromMaster") -and
                -not $gymMod.ExportedFunctions.ContainsKey("Read-RecoveryIdentityInDatabase")
            ) "exportadas: $(@($gymMod.ExportedFunctions.Keys | Where-Object { $_ -like 'Read-Recovery*' }) -join ',')"
            try {
                Invoke-SqlNonQuery $testInstance "master" "CREATE DATABASE [$acDb] ON (NAME = N'$acDb', FILENAME = N'$acMdf') LOG ON (NAME = N'$($acDb)_log', FILENAME = N'$acLdf'); ALTER DATABASE [$acDb] SET AUTO_CLOSE ON;"
                $acRealRow = [string](Get-SqlRows $testInstance $acDb "SELECT LOWER(CAST(family_guid AS NVARCHAR(64))), LOWER(CAST(database_guid AS NVARCHAR(64))) FROM sys.database_recovery_status WHERE database_id = DB_ID();")[0]
                $acRealFamily, $acRealDbGuid = $acRealRow -split '\|', 2

                # Diagnóstico (no es una comprobación): ¿llegó LocalDB a cerrar la base en ~5 s? Solo informa.
                $acClosed = $false
                for ($i = 0; $i -lt 10 -and -not $acClosed; $i++) {
                    Start-Sleep -Milliseconds 500
                    $acRaw = Invoke-SqlScalar $testInstance "master" "SELECT CAST(family_guid AS NVARCHAR(64)) FROM sys.database_recovery_status WHERE database_id = DB_ID(N'$acDb');"
                    $acClosed = ($null -eq $acRaw) -or ($acRaw -is [DBNull])
                }
                if ($acClosed) {
                    $acObserved = Get-GymSqlInstanceInfo -ServerInstance $testInstance -Database $acDb
                    Write-Host "      [diagnóstico AUTO_CLOSE] [$acDb] cerrada (family_guid NULL desde master) observada; Get-GymSqlInstanceInfo=$($acObserved.FamilyGuid); real=$acRealFamily; error=$($acObserved.IdentityError)" -ForegroundColor DarkGray
                } else {
                    Write-Host "      [diagnóstico AUTO_CLOSE] [$acDb] no llegó a cerrarse en ~5 s (family_guid desde master=$acRaw); la regresión la cubre la prueba determinista siguiente." -ForegroundColor DarkGray
                }

                # Prueba determinista: master devuelve NULL (sustituto en el ámbito del módulo) -> debe actuar la lectura de respaldo.
                $origMasterReader = & $gymMod { ${function:Read-RecoveryIdentityFromMaster} }
                $acStubCalls = -1
                try {
                    & $gymMod {
                        $script:EnsayoMasterNullCalls = 0
                        ${function:script:Read-RecoveryIdentityFromMaster} = {
                            param($Connection, $Database)
                            $script:EnsayoMasterNullCalls++
                            [PSCustomObject]@{ FamilyGuid = ""; DatabaseGuid = "" }
                        }
                    }
                    $acInfo = Get-GymSqlInstanceInfo -ServerInstance $testInstance -Database $acDb
                    $acStubCalls = [int](& $gymMod { $script:EnsayoMasterNullCalls })
                } finally {
                    & $gymMod {
                        param($Original)
                        ${function:script:Read-RecoveryIdentityFromMaster} = $Original
                        Remove-Variable -Name EnsayoMasterNullCalls -Scope Script -ErrorAction SilentlyContinue
                    } $origMasterReader
                }
                Assert-Check "Identidad de base ONLINE con family_guid NULL desde master: Get-GymSqlInstanceInfo la recupera con la lectura de respaldo dentro de la base (SQL activo)" (
                    ($acStubCalls -eq 1) -and ([string]$acInfo.DatabaseStatus -eq "ONLINE") -and
                    -not [string]::IsNullOrWhiteSpace($acRealFamily) -and ([string]$acInfo.FamilyGuid -eq $acRealFamily) -and
                    ([string]$acInfo.DatabaseGuid -eq $acRealDbGuid) -and [string]::IsNullOrWhiteSpace([string]$acInfo.IdentityError)
                ) "lecturas desde master (NULL)=$acStubCalls; estado=$($acInfo.DatabaseStatus); leída=$($acInfo.FamilyGuid)/$($acInfo.DatabaseGuid); real=$acRealFamily/$acRealDbGuid; error=$($acInfo.IdentityError)"
                $restoredReader = & $gymMod { ${function:Read-RecoveryIdentityFromMaster} }
                $acAfter = Get-GymSqlInstanceInfo -ServerInstance $testInstance -Database $acDb
                Assert-Check "Lector desde master restaurado tras la prueba determinista (Get-GymSqlInstanceInfo vuelve a leer la identidad real)" (
                    ($null -ne $restoredReader) -and ($restoredReader.ToString() -eq $origMasterReader.ToString()) -and ([string]$acAfter.FamilyGuid -eq $acRealFamily)
                ) "leída=$($acAfter.FamilyGuid); real=$acRealFamily"
            } finally {
                try { Invoke-SqlNonQuery $testInstance "master" "IF DB_ID(N'$acDb') IS NOT NULL BEGIN ALTER DATABASE [$acDb] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$acDb]; END;" } catch { Assert-Check "Limpieza de la base de regresión AUTO_CLOSE [$acDb]" $false $_.Exception.Message }
            }
            # Evidencia para diagnóstico: opciones de la base y family_guid leído desde master (sin abrirla) frente al de la función
            $liveDiag = Get-SqlRows $testInstance "master" "SELECT CAST(d.is_auto_close_on AS NVARCHAR(4)), d.state_desc, ISNULL(LOWER(CAST(rs.family_guid AS NVARCHAR(64))), N'NULL') FROM sys.databases d LEFT JOIN sys.database_recovery_status rs ON rs.database_id = d.database_id WHERE d.name = N'$dbName';"
            Write-Host "      [$dbName] auto_close|estado|family_guid(master)=$(@($liveDiag) -join ';'); Get-GymSqlInstanceInfo=$($liveInfoV2.FamilyGuid); error=$($liveInfoV2.IdentityError)" -ForegroundColor DarkGray

            # Item 3: la identidad (FamilyGUID) solo se omite si la base NO está ONLINE; ONLINE con otra identidad se rechaza siempre
            $fakeOnline = $liveInfoV2 | Select-Object *
            $fakeOnline.FamilyGuid = [Guid]::NewGuid().ToString().ToLowerInvariant()
            $fakeRestoring = $liveInfoV2 | Select-Object *
            $fakeRestoring.DatabaseStatus = "RESTORING"
            $fakeRestoring.FamilyGuid = [Guid]::NewGuid().ToString().ToLowerInvariant()
            $idResults = @{}
            foreach ($case in @(
                @{ K = "onlineOtraConPermiso"; Info = $fakeOnline; Allow = $true },
                @{ K = "restoringConPermiso"; Info = $fakeRestoring; Allow = $true },
                @{ K = "restoringSinPermiso"; Info = $fakeRestoring; Allow = $false },
                @{ K = "onlineMisma"; Info = $liveInfoV2; Allow = $false }
            )) {
                try {
                    Assert-GymBackupMatchesTarget -Backup $backupRec -SqlInfo $case.Info -ServerInstance $testInstance -DatabaseName $dbName -AllowNonOnlineTarget:([bool]$case.Allow)
                    $idResults[$case.K] = "aceptado"
                } catch { $idResults[$case.K] = $_.Exception.Message }
            }
            Assert-Check "Identidad del destino: ONLINE con otro FamilyGUID se rechaza aun con -AllowNonOnlineTarget; solo se omite si no está ONLINE" (
                ($idResults["onlineOtraConPermiso"] -match 'ONLINE.*FamilyGUID') -and ($idResults["restoringConPermiso"] -eq "aceptado") -and
                ($idResults["restoringSinPermiso"] -match 'no ONLINE') -and ($idResults["onlineMisma"] -eq "aceptado")
            ) (($idResults.Keys | Sort-Object | ForEach-Object { "$_=$($idResults[$_])" }) -join " | ")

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
                ($rRbOtherInst.ExitCode -eq 1) -and ($rRbOtherInst.Output -match 'GymDbConnection.*instancia|instancia destino.*no coincide|rechazada') -and
                ((Get-DbFingerprint $otherInstance $dbName) -eq $otherDbFpBefore) -and ((Get-DirFingerprint $appDir) -eq $appFingerprintV2)
            ) "código $($rRbOtherInst.ExitCode)"

            # Item 4: -Rollback con la conexión conservada de la app apuntando a otra instancia que la que se va a restaurar se rechaza
            $mainCfgPath = Join-Path $appDir "Sistema_Gimnasio.exe.config"
            $savedMainCfgRb = Get-Content -LiteralPath $mainCfgPath -Raw -Encoding UTF8
            try {
                Set-GymConnectionStringsSection -ConfigPath $mainCfgPath -SectionInfo ([PSCustomObject]@{ IsEncrypted = $false; ConnectionStrings = @{ GymDbConnection = @{ connectionString = "Data Source=$otherInstance;Initial Catalog=$dbName;Integrated Security=True"; providerName = "System.Data.SqlClient" } } })
                $bakCountRbConn = @(Get-ChildItem -LiteralPath $backupDir -Filter "*.bak" -File).Count
                $rRbConn = Invoke-ChildScript $installScript $rbArgs
                $bakCountRbConnAfter = @(Get-ChildItem -LiteralPath $backupDir -Filter "*.bak" -File).Count
            } finally {
                Write-Utf8File $mainCfgPath $savedMainCfgRb $false
            }
            Assert-Check "Coherencia: -Rollback rechaza restaurar si la conexión conservada de la app apunta a otra instancia (sin respaldo ni RESTORE)" (
                ($rRbConn.ExitCode -eq 1) -and ($rRbConn.Output -match 'GymDbConnection.*instancia') -and ($bakCountRbConnAfter -eq $bakCountRbConn) -and
                ((Get-DbFingerprint $testInstance $dbName) -eq $dbFingerprintV2) -and ((Get-DirFingerprint $appDir) -eq $appFingerprintV2)
            ) "código $($rRbConn.ExitCode)"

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
            # Caso 2A: DB quedó en SINGLE_USER con mutación sucia + operacionEnCurso persistida, con su marca en la base (#83)
            Invoke-SqlNonQuery $testInstance $dbName "UPDATE dbo.Membresias SET precio = 999.00 WHERE nombre = N'Plan Ensayo Reversion';"
            $marcaSim = [Guid]::NewGuid().ToString("D")
            $bloqueoSim = Enter-GymMigrationLock -ServerInstance $testInstance -Database $dbName
            try { [void](Invoke-GymLockedScript -Connection $bloqueoSim -Database $dbName -Query (Get-GymDatabaseMarkSql -Marker $marcaSim)) } finally { $bloqueoSim.Dispose() }
            Invoke-SqlNonQuery $testInstance "master" "ALTER DATABASE [$dbName] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;"
            $stPending1 = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $opSim1 = [ordered]@{}
            $opSim1["formatoOperacion"] = 2
            $opSim1["tipo"] = "reversion"
            $opSim1["fase"] = "restaurando_base"
            $opSim1["iniciadaUtc"] = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
            $opSim1["versionOrigen"] = $v2Full
            $opSim1["versionDestino"] = [string]$manifestV1.version
            $opSim1["afectaSql"] = $true
            $opSim1["baseNueva"] = $false
            $opSim1["habiaApp"] = $true
            $opSim1["servidorSql"] = $testInstance
            $opSim1["serverName"] = [string]$safetyForRecovery.serverName
            $opSim1["databaseName"] = $dbName
            $opSim1["respaldoRecuperacion"] = $safetyForRecovery
            $opSim1["respaldoObjetivo"] = $stateAfterLockRb.respaldoPrevioMigracion # como en una reversión real: lo restauró la propia operación
            $opSim1["marcaBase"] = $marcaSim
            $opSim1["restauracionIniciada"] = $true
            $opSim1["manifiestoOrigen"] = ""
            $opSim1["manifiestoDestino"] = ""
            $opSim1["pasos"] = @()
            $opSim1["estadoFinal"] = $null
            $opSim1["limpiezaTrasConfirmar"] = @()
            $opSim1["limpiezaTrasDeshacer"] = @()
            $opSim1["historialFases"] = @()
            $stPending1 | Add-Member -MemberType NoteProperty -Name "operacionEnCurso" -Value $opSim1 -Force
            Write-Utf8File $stateFile ($stPending1 | ConvertTo-Json -Depth 14) $false

            $rDiagPending = Invoke-ChildScript $installScript @("-InstallRoot", $installRoot, "-DiagnoseOnly")
            Assert-Check "Diagnóstico detecta operación interrumpida pendiente (código 2)" (($rDiagPending.ExitCode -eq 2) -and ($rDiagPending.Output -match 'Operaci.n pendiente de recuperaci.n')) "código $($rDiagPending.ExitCode)"

            # Item 5: con una operación pendiente, un ZIP sin .sha256 falla ANTES de cualquier cambio: sin ACL, sin carpetas y sin RESTORE automático
            $zipNoShaDir2 = Join-Path $workRoot "zip-sin-sha-2"
            New-Item -ItemType Directory -Path $zipNoShaDir2 -Force | Out-Null
            $zipNoSha2 = Join-Path $zipNoShaDir2 $zipName
            Copy-Item -LiteralPath $zipV2 -Destination $zipNoSha2
            $sddlPending = (Get-Acl -LiteralPath $installRoot).Sddl
            $childrenPending = (@(Get-ChildItem -LiteralPath $installRoot -Force | ForEach-Object { $_.Name }) | Sort-Object) -join ","
            $rNoShaPending = Invoke-ChildScript $installScript ($baseArgs + @("-PackagePath", $zipNoSha2, "-BackupDirectory", $backupDir))
            $infoNoShaPending = Get-GymSqlInstanceInfo -ServerInstance $testInstance -Database $dbName
            $stNoShaPending = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $dirtyPrice = [string](Invoke-SqlScalar $testInstance $dbName "SELECT CAST(precio AS VARCHAR(20)) FROM dbo.Membresias WHERE nombre = N'Plan Ensayo Reversion';")
            Assert-Check "ZIP sin .sha256 con operación pendiente: falla antes de tocar el puesto (sin cambios de ACL ni carpetas, sin RESTORE automático)" (
                ($rNoShaPending.ExitCode -eq 1) -and ($rNoShaPending.Output -match '\.sha256') -and -not ($rNoShaPending.Output -match 'Recuperaci.n de operaci.n interrumpida') -and
                ($null -ne $stNoShaPending.operacionEnCurso) -and ($infoNoShaPending.UserAccess -eq "SINGLE_USER") -and ($dirtyPrice -eq "999.00") -and
                ((Get-Acl -LiteralPath $installRoot).Sddl -eq $sddlPending) -and (((@(Get-ChildItem -LiteralPath $installRoot -Force | ForEach-Object { $_.Name }) | Sort-Object) -join ",") -eq $childrenPending)
            ) "código $($rNoShaPending.ExitCode); acceso=$($infoNoShaPending.UserAccess); precio=$dirtyPrice"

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

            # Item 3: -RecoverOnly -SkipDatabase NO limpia una operación pendiente que afecta a SQL (la base sigue en RESTORING)
            $rRecSkip = Invoke-ChildScript $installScript ($baseArgs + @("-RecoverOnly", "-SkipDatabase"))
            $stRecSkip = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $infoRecSkip = Get-GymSqlInstanceInfo -ServerInstance $testInstance -Database $dbName
            Assert-Check "-RecoverOnly -SkipDatabase con operación SQL pendiente y base RESTORING: código 1 y operacionEnCurso conservada" (
                ($rRecSkip.ExitCode -eq 1) -and ($rRecSkip.Output -match 'SkipDatabase') -and ($null -ne $stRecSkip.operacionEnCurso) -and ($infoRecSkip.DatabaseStatus -eq "RESTORING")
            ) "código $($rRecSkip.ExitCode); estado base=$($infoRecSkip.DatabaseStatus)"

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

            # #83: con cambios desde la actualización (aquí, una edición), -Rollback se detiene, dice qué se perdería y da un código para confirmarlo
            Invoke-SqlNonQuery $testInstance $dbName "UPDATE dbo.Membresias SET duracion = duracion + 1 WHERE nombre = N'Plan Ensayo Reversion';"
            $fpAntesRb83 = Get-DbFingerprint $testInstance $dbName
            $bakAntesRb83 = @(Get-ChildItem -LiteralPath $backupDir -Filter "*.bak" -File).Count
            $rbArgs83 = $baseArgs + @("-Rollback", "-BackupDirectory", $backupDir)
            $rRb83 = Invoke-ChildScript $installScript $rbArgs83
            $codigo83 = [regex]::Match($rRb83.Output, '-ConfirmarPerdidaDatos ([0-9A-F]{12})').Groups[1].Value
            Assert-Check "-Rollback con una edición posterior a la actualización: se cancela sin cambios, dice qué se perdería y da el código para confirmarlo (#83)" (
                ($rRb83.ExitCode -eq 1) -and ($rRb83.Output -match 'dbo\.Membresias tiene filas modificadas') -and $codigo83 -and
                ((Get-DbFingerprint $testInstance $dbName) -eq $fpAntesRb83) -and ((Get-DirFingerprint $appDir) -eq $appFingerprintV2) -and ($null -eq (Read-TestState).operacionEnCurso) -and
                (@(Get-ChildItem -LiteralPath $backupDir -Filter "*.bak" -File).Count -eq $bakAntesRb83)
            ) "código $($rRb83.ExitCode); confirmación=$codigo83"
            if ($rRb83.ExitCode -ne 1) { Show-ChildOutput $rRb83 "Install-Gym -Rollback (edición posterior)" }

            # #111: el mismo estado de la base con otro respaldo por restaurar (como en otro puesto) no se autoriza con ese código
            $raw111 = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8
            $st111 = $raw111 | ConvertFrom-Json
            foreach ($campo in @("archivo", "sha256", "fechaUtc", "bindingId", "familyGuid", "backupSetGuid")) { $st111.respaldoPrevioMigracion.$campo = $safetyForRecovery.$campo }
            Write-Utf8File $stateFile ($st111 | ConvertTo-Json -Depth 16) $false
            $rBak111 = Invoke-ChildScript $installScript ($rbArgs83 + @("-ConfirmarPerdidaDatos", $codigo83))
            Write-Utf8File $stateFile $raw111 $false
            $codigoBak111 = [regex]::Match($rBak111.Output, '-ConfirmarPerdidaDatos ([0-9A-F]{12})').Groups[1].Value
            Assert-Check "El código de confirmación no autoriza restaurar otro respaldo, aunque la base no haya cambiado (#111)" (
                ($rBak111.ExitCode -eq 1) -and ($rBak111.Output -match 'a este respaldo o a este puesto') -and $codigoBak111 -and ($codigoBak111 -ne $codigo83) -and
                ((Get-DbFingerprint $testInstance $dbName) -eq $fpAntesRb83) -and ((Get-DirFingerprint $appDir) -eq $appFingerprintV2) -and
                (@(Get-ChildItem -LiteralPath $backupDir -Filter "*.bak" -File).Count -eq $bakAntesRb83)
            ) "código $($rBak111.ExitCode); $codigo83 -> $codigoBak111"
            if ($rBak111.ExitCode -ne 1) { Show-ChildOutput $rBak111 "Install-Gym -Rollback (código de otro respaldo)" }

            # Un cobro entre lo que se mostró y la marca de la reversión: nadie lo autorizó, así que no se descarta
            $heldRb83 = Start-HeldInstall -InstallScript $installScript -WorkDir $workRoot -Point "reversion_comprobada" -Arguments ($rbArgs83 + @("-ConfirmarPerdidaDatos", $codigo83)) -Tag "cobro-en-ventana"
            Invoke-SqlNonQuery $testInstance $dbName "INSERT INTO dbo.Visitas (nombre, fecha, precio) VALUES (N'Visita en la ventana', '2026-02-01', 50.00);"
            $fpVentana83 = Get-DbFingerprint $testInstance $dbName
            $rVentana83 = Complete-HeldInstall $heldRb83
            Assert-Check "-Rollback confirmado con una visita registrada tras la comprobación: se cancela, la conserva y deja la base accesible y sin operación pendiente (#83)" (
                $heldRb83.Reached -and ($rVentana83.ExitCode -eq 1) -and ($rVentana83.Output -match 'cambi. despu.s de comprobar qu. se perder.a: dbo\.Visitas pas.') -and
                ((Get-DbFingerprint $testInstance $dbName) -eq $fpVentana83) -and ((Get-AccesoBase83) -eq "MULTI_USER") -and ($null -eq (Read-TestState).operacionEnCurso) -and
                ((Get-DirFingerprint $appDir) -eq $appFingerprintV2) -and (Test-NoLeftoverDirs)
            ) "pausa=$($heldRb83.Reached); código=$($rVentana83.ExitCode); acceso=$(Get-AccesoBase83)"
            if ($rVentana83.Output -notmatch 'dbo\.Visitas') { Show-ChildOutput $rVentana83 "Install-Gym -Rollback (visita en la ventana)" }
            # El código anterior ya no vale; el rechazo da el nuevo, que incluye la visita
            $rViejo83 = Invoke-ChildScript $installScript ($rbArgs83 + @("-ConfirmarPerdidaDatos", $codigo83))
            $codigoNuevo83 = [regex]::Match($rViejo83.Output, '-ConfirmarPerdidaDatos ([0-9A-F]{12})').Groups[1].Value
            Assert-Check "El código de confirmación solo vale para lo que se mostró (#83)" (
                ($rViejo83.ExitCode -eq 1) -and ($rViejo83.Output -match 'no corresponde a lo que hay ahora') -and ($rViejo83.Output -match 'dbo\.Visitas pas.') -and $codigoNuevo83 -and ($codigoNuevo83 -ne $codigo83)
            ) "código $($rViejo83.ExitCode); $codigo83 -> $codigoNuevo83"

            # Reversión final v2 -> v1, aceptando perder esos cambios (quedan en el respaldo de seguridad)
            $r = Invoke-ChildScript $installScript ($rbArgs83 + @("-ConfirmarPerdidaDatos", $codigoNuevo83))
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
    if ($script:explicitMain -and (Test-Path variable:testInstance) -and -not [string]::IsNullOrWhiteSpace($testInstance)) {
        # Instancia explícita: no se borra nunca; solo se eliminan las bases y el login que creó este ensayo en ella
        $explicitDrops = @()
        foreach ($vn in @("histDb", "curDb")) { if (Test-Path "variable:$vn") { $explicitDrops += [string](Get-Variable -Name $vn -ValueOnly) } }
        foreach ($dbx in $explicitDrops) {
            if ([string]::IsNullOrWhiteSpace($dbx)) { continue }
            $dropOk = $true; $dropMsg = ""
            try { Invoke-SqlNonQuery $testInstance "master" "IF DB_ID(N'$dbx') IS NOT NULL BEGIN ALTER DATABASE [$dbx] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$dbx]; END;" } catch { $dropOk = $false; $dropMsg = $_.Exception.Message }
            Assert-Check "Limpieza final (instancia explícita): base del ensayo [$dbx] eliminada" $dropOk $dropMsg
        }
        if (-not [string]::IsNullOrWhiteSpace($script:explicitMainFamily)) {
            $sgOk = $true; $sgMsg = ""
            try {
                $sgInfo = Get-GymSqlInstanceInfo -ServerInstance $testInstance -Database (Get-GymDatabaseName)
                if ($sgInfo.DatabaseExists -and $sgInfo.FamilyGuid -eq $script:explicitMainFamily) {
                    Invoke-SqlNonQuery $testInstance "master" "ALTER DATABASE [$(Get-GymDatabaseName)] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$(Get-GymDatabaseName)];"
                } elseif ($sgInfo.DatabaseExists) { $sgOk = $false; $sgMsg = "la base existente no es la creada por el ensayo (family_guid distinto); no se borra" }
            } catch { $sgOk = $false; $sgMsg = $_.Exception.Message }
            Assert-Check "Limpieza final (instancia explícita): solo la base [SistemaGimnasio] creada por el ensayo eliminada" $sgOk $sgMsg
        }
        if ((Test-Path variable:runtimeLogin) -and -not [string]::IsNullOrWhiteSpace($runtimeLogin)) {
            try { Invoke-SqlNonQuery $testInstance "master" "IF SUSER_ID(N'$runtimeLogin') IS NOT NULL DROP LOGIN [$runtimeLogin];" } catch { Assert-Check "Limpieza final (instancia explícita): login del ensayo eliminado" $false $_.Exception.Message }
        }
    }
    if ($sqllocaldbExe -and $createdLocalDbInstances.Count -gt 0) {
        foreach ($inst in $createdLocalDbInstances) {
            # Deuda #44 (menor): una limpieza final fallida es un FALLO del ensayo (no un aviso)
            $cleanOk = $false; $cleanMsg = ""
            try {
                $cleanOk = Remove-OwnedLocalDbInstance -SqlLocalDbExe $sqllocaldbExe -Name $inst.Name -Token $inst.Token
                if ($cleanOk -and ((Get-LocalDbInstances -SqlLocalDbExe $sqllocaldbExe) -contains $inst.Name)) { $cleanOk = $false; $cleanMsg = "sigue listada tras borrarla" }
                if (-not $cleanOk -and -not $cleanMsg) { $cleanMsg = "no conserva el marcador de esta corrida o 'delete' falló" }
            } catch {
                $cleanMsg = $_.Exception.Message
            }
            Assert-Check "Limpieza final: instancia LocalDB efímera propia '$($inst.Name)' eliminada" $cleanOk $cleanMsg
        }
    }
    # Asignar $null elimina la variable: si no existía antes, tampoco queda después.
    if ($script:esperaSqlcmdFijada) { $env:SQLCMDLOGINTIMEOUT = $script:esperaSqlcmdPrevia }
    foreach ($m in @($script:instanceMutexes.Values)) {
        try {
            $m.ReleaseMutex()
        } catch {
            Write-Warning "No se pudo liberar el mutex de la instancia: $($_.Exception.Message)"
        }
        $m.Dispose()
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
