[CmdletBinding()]
param([string]$RepoRoot)

$ErrorActionPreference = "Stop"
$script:totalChecks = 0
$script:failedChecks = 0

function Assert-Check {
    param([string]$Name, [bool]$Success, [string]$Message)
    $script:totalChecks++
    if ($Success) {
        Write-Host "[PASS] $($Name): $Message" -ForegroundColor Green
    } else {
        $script:failedChecks++
        Write-Host "[FAIL] $($Name): $Message" -ForegroundColor Red
    }
}

if ([string]::IsNullOrWhiteSpace($RepoRoot)) { $RepoRoot = Split-Path -Parent $PSScriptRoot }
$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path
$simulador = Join-Path $RepoRoot "scripts/Simular-CargaInicial.ps1"
$fixtures = Join-Path $RepoRoot "scripts/fixtures/carga-inicial"
$padron = Join-Path $fixtures "padron-ficticio.csv"
$planes = Join-Path $fixtures "planes-ficticios.csv"
$encabezadoExistentes = "IdOrigen,Nombre,Telefono,Plan,FechaInicio,FechaFin"
$encabezado = "IdOrigen,Nombre,Telefono,Direccion,Edad,Plan,FechaInicio,FechaFin"
$temporal = Join-Path ([System.IO.Path]::GetTempPath()) ("carga-inicial-" + [guid]::NewGuid().ToString("N"))
[void](New-Item -ItemType Directory -Path $temporal)
$script:contador = 0

function Invoke-Simulador {
    # Ejecuta el simulador y devuelve código, texto en pantalla, totales y detalle.csv.
    param([string]$Padron, [hashtable]$Extra = @{}, [switch]$SinSalida)
    $argumentos = @{ Padron = $Padron; Planes = $planes; FechaCorte = "2026-01-15"; PassThru = $true }
    foreach ($k in $Extra.Keys) { $argumentos[$k] = $Extra[$k] }
    $salida = $null
    if (-not $SinSalida) {
        $script:contador++
        $salida = Join-Path $temporal ("salida-" + $script:contador)
        [void](New-Item -ItemType Directory -Path $salida)
        $argumentos["DirectorioSalida"] = $salida
    }
    $todo = @(& $simulador @argumentos 6>&1)
    $codigo = $LASTEXITCODE
    $detalle = @()
    if ($salida -and (Test-Path -LiteralPath (Join-Path $salida "detalle.csv"))) {
        $detalle = @(Import-Csv -LiteralPath (Join-Path $salida "detalle.csv") -Encoding UTF8)
    }
    [pscustomobject]@{
        Codigo = $codigo
        Texto = (@($todo | Where-Object { $_ -is [System.Management.Automation.InformationRecord] }) -join "`n")
        Totales = ($todo | Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] } | Select-Object -First 1)
        Detalle = $detalle
        Salida = $salida
    }
}

function New-Archivo {
    param([string[]]$Lineas, [System.Text.Encoding]$Codificacion = (New-Object System.Text.UTF8Encoding($true)))
    $script:contador++
    $ruta = Join-Path $temporal ("entrada-" + $script:contador + ".csv")
    [System.IO.File]::WriteAllText($ruta, ($Lineas -join "`r`n") + "`r`n", $Codificacion)
    return $ruta
}

function Get-Fila { param($Resultado, [int]$Linea) $Resultado.Detalle | Where-Object { [int]$_.Linea -eq $Linea } }

try {
    Write-Host "--- Plantilla y reglas compartidas con la aplicación ---" -ForegroundColor Yellow
    $plantilla = (Get-Content -LiteralPath (Join-Path $fixtures "plantilla.csv") -Raw -Encoding UTF8).Trim()
    Assert-Check "Plantilla" ($plantilla -ceq $encabezado) "Solo el encabezado acordado, sin columnas biométricas"

    $core = Get-Content -LiteralPath (Join-Path $RepoRoot "Gym_System.Core/Gym_System.Core/Miembros_agregar.cs") -Raw -Encoding UTF8
    $codigo = Get-Content -LiteralPath $simulador -Raw -Encoding UTF8
    foreach ($limite in @("NombreLongitudMaxima", "TelefonoLongitudMaxima", "DireccionLongitudMaxima", "EdadMinima", "EdadMaxima")) {
        $enCore = [regex]::Match($core, "const int $limite = (\d+);").Groups[1].Value
        $enScript = [regex]::Match($codigo, "\`$$limite = (\d+)").Groups[1].Value
        Assert-Check "Límite $limite" ($enCore -ne "" -and $enCore -eq $enScript) "Core=$enCore, simulador=$enScript"
    }
    Assert-Check "Sin acceso a SQL" ($codigo -notmatch "(?i)SqlClient|SqlConnection|sqlcmd|Invoke-Sql|connectionString") "El simulador no contiene acceso a base de datos"

    Write-Host "`n--- Primera simulación con el padrón ficticio ---" -ForegroundColor Yellow
    $r1 = Invoke-Simulador $padron
    $t = $r1.Totales
    Assert-Check "Totales" ($t.Leidas -eq 17 -and $t.Aceptadas -eq 7 -and $t.ConErrores -eq 5 -and $t.Duplicadas -eq 5 -and $t.YaCargadas -eq 0) "17 leídas = 7 aceptadas + 5 con errores + 5 duplicadas"
    Assert-Check "Código de salida con filas por revisar" ($r1.Codigo -eq 1) "Código $($r1.Codigo)"
    $vigencias = @{ 3 = "Vigente"; 4 = "Vencido"; 5 = "Pendiente de inicio"; 6 = "Sin plan"; 7 = "Vigente" }
    foreach ($linea in ($vigencias.Keys | Sort-Object)) {
        $fila = Get-Fila $r1 $linea
        Assert-Check "Vigencia en línea $linea" ($fila.Estado -eq "Aceptada" -and $fila.Vigencia -eq $vigencias[$linea]) "$($fila.Vigencia)"
    }
    Assert-Check "Vence el día de corte" ((Get-Fila $r1 3).DiasRestantes -eq "0") "Cuenta como vigente con 0 días restantes, igual que en acceso"
    Assert-Check "Días restantes" ($t.Vigentes -eq 3 -and $t.DiasRestantes -eq 136) "0 + 115 + 21 = 136"
    Assert-Check "Más de un periodo" ((Get-Fila $r1 7).Avisos -match "mayor que un periodo") "Avisa sin rechazar"
    $motivos = @{ 8 = "Falta Nombre"; 9 = "Edad fuera"; 10 = "Plan no encontrado"; 11 = "FechaFin anterior"; 12 = "FechaInicio no cumple" }
    foreach ($linea in ($motivos.Keys | Sort-Object)) {
        $fila = Get-Fila $r1 $linea
        Assert-Check "Error en línea $linea" ($fila.Estado -eq "Error" -and $fila.Motivos -match $motivos[$linea]) "$($fila.Motivos)"
    }
    Assert-Check "Copia exacta" ((Get-Fila $r1 13).Estado -eq "Aceptada" -and (Get-Fila $r1 14).Estado -eq "Duplicada") "Se acepta una sola vez"
    Assert-Check "Mismo IdOrigen, datos distintos" ((Get-Fila $r1 15).Estado -eq "Duplicada" -and (Get-Fila $r1 16).Estado -eq "Duplicada") "No se elige una versión"
    Assert-Check "Misma persona con otro IdOrigen" ((Get-Fila $r1 2).Estado -eq "Duplicada" -and (Get-Fila $r1 17).Estado -eq "Duplicada") "Detecta acentos, mayúsculas, espacios y prefijo telefónico"
    Assert-Check "Homónimos" ((Get-Fila $r1 18).Estado -eq "Aceptada" -and (Get-Fila $r1 18).Avisos -match "Mismo nombre") "Distinto teléfono: aviso"

    $detalleTexto = Get-Content -LiteralPath (Join-Path $r1.Salida "detalle.csv") -Raw -Encoding UTF8
    Assert-Check "Sin datos personales" (($r1.Texto + $detalleTexto) -notmatch "(?i)Soci[oa] +Ficticio?a?|555-000|Inventada") "Ni la pantalla ni detalle.csv muestran nombre, teléfono o dirección"

    Write-Host "`n--- Segunda importación y socios existentes ---" -ForegroundColor Yellow
    $simulado = Join-Path $r1.Salida "padron-simulado.csv"
    $r2 = Invoke-Simulador $padron @{ Existentes = $simulado }
    $t = $r2.Totales
    Assert-Check "Segunda importación" ($t.Aceptadas -eq 0 -and $t.YaCargadas -eq 7 -and $t.ConErrores -eq 5 -and $t.Duplicadas -eq 5) "0 altas; los 7 socios figuran como ya cargados"
    Assert-Check "Mismas vigencias" ($t.Vigentes -eq $r1.Totales.Vigentes -and $t.DiasRestantes -eq $r1.Totales.DiasRestantes) "Vigentes y días restantes no cambian"
    Assert-Check "Padrón simulado estable" ((Get-Content -LiteralPath $simulado -Raw -Encoding UTF8) -ceq (Get-Content -LiteralPath (Join-Path $r2.Salida "padron-simulado.csv") -Raw -Encoding UTF8)) "La segunda pasada no añade a nadie"

    $previo = New-Archivo @($encabezadoExistentes, ",Socio Ficticio Cinco,5550000005,,,", ",Socio Ficticio Seis,555-999-9999,,,")
    $r3 = Invoke-Simulador $padron @{ Existentes = $previo }
    Assert-Check "Socio ya dado de alta a mano" ((Get-Fila $r3 6).Estado -eq "Duplicada" -and (Get-Fila $r3 7).Avisos -match "Mismo nombre") "Mismo nombre y teléfono: duplicada; solo el nombre: aviso"
    $r3b = Invoke-Simulador $padron
    Assert-Check "Resultado repetible" (($r3b.Totales | Out-String) -eq ($r1.Totales | Out-String)) "Sin socios existentes, el archivo vuelve a dar los mismos totales"

    $previo = New-Archivo @($encabezadoExistentes, "F-005,Otra Persona Ficticia,5550000099,,,")
    $r4 = Invoke-Simulador $padron @{ Existentes = $previo }
    Assert-Check "IdOrigen de otra persona" ((Get-Fila $r4 6).Motivos -match "ya cargado con otro nombre") "No se da por cargada"

    Write-Host "`n--- Ya cargadas con otra vigencia ---" -ForegroundColor Yellow
    $uno = New-Archivo @($encabezado, "A1,Socio Ficticio Uno,5550000001,Calle Inventada 1,30,Plan Mensual Ficticio,2026-01-01,2026-02-01")
    $casos = @(
        @("Igual", "plan mensual ficticio,2026-01-01,2026-02-01", $true),
        @("Otra FechaFin", "Plan Mensual Ficticio,2026-01-01,2026-03-01", $false),
        @("Otra FechaInicio", "Plan Mensual Ficticio,2026-01-02,2026-02-01", $false),
        @("Otro plan", "Plan Semanal Ficticio,2026-01-01,2026-02-01", $false),
        @("Existente sin plan", ",,", $false)
    )
    foreach ($caso in $casos) {
        $previo = New-Archivo @($encabezadoExistentes, "A1,Socio Ficticio Uno,5550000001,$($caso[1])")
        $x = Invoke-Simulador $uno @{ Existentes = $previo; TotalEsperado = 1; VigentesEsperados = 1 }
        if ($caso[2]) { $bien = $x.Codigo -eq 0 -and $x.Totales.YaCargadas -eq 1 -and $x.Totales.Cuadra }
        else { $bien = $x.Codigo -eq 1 -and $x.Totales.YaCargadas -eq 0 -and $x.Totales.ConDiferencias -eq 1 -and $x.Totales.Vigentes -eq 0 -and -not $x.Totales.Cuadra -and $x.Texto -match "otro plan o vigencia" }
        Assert-Check $caso[0] $bien "Ya cargadas=$($x.Totales.YaCargadas), con diferencias=$($x.Totales.ConDiferencias), cuadra=$($x.Totales.Cuadra)"
    }
    $previo = New-Archivo @($encabezadoExistentes, "A1,Socio Ficticio Uno,5550000099,Plan Mensual Ficticio,2026-01-01,2026-02-01")
    $x = Invoke-Simulador $uno @{ Existentes = $previo }
    Assert-Check "Otro teléfono" ((Get-Fila $x 2).Estado -eq "Ya cargada" -and (Get-Fila $x 2).Avisos -match "otro teléfono") "Se avisa"

    Write-Host "`n--- Fórmulas y valores libres en la salida ---" -ForegroundColor Yellow
    $formulas = New-Archivo @($encabezado,
        "A1,=1+1,+525550000001,Calle Inventada 1,30,=PLAN(),2026-01-01,2026-02-01",
        "A2,@SUM(1),-5550000002,Calle Inventada 2,30,,,",
        "A3,'=2+2,5550000003,Calle Inventada 3,30,,,",
        "A4,+3,5550000004,Calle Inventada 4,30,Plan de Juan Inventado 5557654321,2026-01-01,2026-02-01",
        "Pepa.Inventada,$([char]0xFF1D)4,5550000005,Calle Inventada 5,30,,,")
    $planesRaros = New-Archivo @("Nombre,Duracion,UnidadDuracion", "=PLAN(),1,Meses", "Plan de Juan Inventado 5557654321,1,Meses")
    $x = Invoke-Simulador $formulas @{ Planes = $planesRaros }
    $celdas = @(Import-Csv -LiteralPath (Join-Path $x.Salida "padron-simulado.csv") -Encoding UTF8) + $x.Detalle | ForEach-Object { $_.PSObject.Properties } | ForEach-Object { [string]$_.Value }
    $peligrosas = @($celdas | Where-Object { $_ -match "^[=+\-@\t\r\n\uFF1D\uFF0B\uFF0D\uFF20]" })
    Assert-Check "Fórmulas neutralizadas" ($x.Totales.Aceptadas -eq 5 -and $peligrosas.Count -eq 0 -and $celdas -contains "'=1+1" -and $celdas -contains "'+525550000001") "Ninguna celda de los dos archivos empieza por un carácter de fórmula"
    $y = Invoke-Simulador $formulas @{ Planes = $planesRaros; Existentes = (Join-Path $x.Salida "padron-simulado.csv") }
    Assert-Check "Ida y vuelta de celdas neutralizadas" ($y.Codigo -eq 0 -and $y.Totales.YaCargadas -eq 5) "La segunda importación reconoce a los 5"
    Assert-Check "Celdas protegidas estables" ((Get-Content -LiteralPath (Join-Path $x.Salida "padron-simulado.csv") -Raw -Encoding UTF8) -ceq (Get-Content -LiteralPath (Join-Path $y.Salida "padron-simulado.csv") -Raw -Encoding UTF8)) "Releer y volver a escribir no añade apóstrofos"

    # Existentes de otro origen: el apóstrofo es parte del dato.
    $planesMas = New-Archivo @("Nombre,Duracion,UnidadDuracion", "+Plus Mensual,1,Meses")
    $padronMas = New-Archivo @($encabezado, "A1,Socio Ficticio Uno,5550000001,Calle Inventada 1,30,+Plus Mensual,2026-01-01,2026-02-01")
    $casos = @(
        @("Apóstrofo externo", @($encabezadoExistentes, "A1,Socio Ficticio Uno,5550000001,'+Plus Mensual,2026-01-01,2026-02-01"), 1, "Con diferencias"),
        @("Apóstrofo externo, marca vacía", @("$encabezadoExistentes,CeldasProtegidas", "A1,Socio Ficticio Uno,5550000001,'+Plus Mensual,2026-01-01,2026-02-01,"), 1, "Con diferencias"),
        @("Apóstrofo del simulador", @("$encabezadoExistentes,CeldasProtegidas", "A1,Socio Ficticio Uno,5550000001,'+Plus Mensual,2026-01-01,2026-02-01,1"), 0, "Ya cargada"),
        @("Externo sin apóstrofo", @($encabezadoExistentes, "A1,Socio Ficticio Uno,5550000001,+Plus Mensual,2026-01-01,2026-02-01"), 0, "Ya cargada")
    )
    foreach ($caso in $casos) {
        $z = Invoke-Simulador $padronMas @{ Planes = $planesMas; Existentes = (New-Archivo $caso[1]) }
        Assert-Check $caso[0] ($z.Codigo -eq $caso[2] -and (Get-Fila $z 2).Estado -eq $caso[3]) "Código $($z.Codigo), $((Get-Fila $z 2).Estado)"
    }
    $z = Invoke-Simulador $padronMas @{ Planes = $planesMas; Existentes = (New-Archivo @("$encabezadoExistentes,CeldasProtegidas", "A1,Socio Ficticio Uno,5550000001,,,,x")) }
    Assert-Check "Marca no válida" ($z.Codigo -eq 2 -and $z.Texto -match "CeldasProtegidas de la línea 2") "Se rechaza"

    $texto = $x.Texto + (Get-Content -LiteralPath (Join-Path $x.Salida "detalle.csv") -Raw -Encoding UTF8)
    Assert-Check "Sin valores libres" ($texto -notmatch "Juan|Inventad|555|PLAN\(") "Ni el nombre del plan ni el IdOrigen llegan a la pantalla o a detalle.csv"
    Assert-Check "Plan por línea" ((Get-Fila $x 5).LineaPlan -eq "3" -and $x.Texto -match "Plan de la línea 3") "Se identifica por su línea en el catálogo"

    Write-Host "`n--- Conciliación ---" -ForegroundColor Yellow
    $limpio = New-Archivo @($encabezado, "A1,Socio Ficticio Uno,5550000001,Calle Inventada 1,30,Plan Mensual Ficticio,2026-01-01,2026-02-01", "A2,Socio Ficticio Dos,5550000002,Calle Inventada 2,30,,,")
    $ok = Invoke-Simulador $limpio @{ TotalEsperado = 2; VigentesEsperados = 1 }
    Assert-Check "Totales que cuadran" ($ok.Codigo -eq 0 -and $ok.Totales.Cuadra) "Código 0"
    $mal = Invoke-Simulador $limpio @{ TotalEsperado = 2; VigentesEsperados = 0 }
    Assert-Check "Totales que no cuadran" ($mal.Codigo -eq 1 -and -not $mal.Totales.Cuadra -and $mal.Texto -match "NO cuadra") "Un esperado de 0 también se comprueba"

    Write-Host "`n--- Formatos de archivo ---" -ForegroundColor Yellow
    $excel = New-Archivo @(($encabezado -replace ",", ";"), "A1;Socio Ficticio Uno;5550000001;Calle Inventada 1, Int. 2;30;Plan Mensual Ficticio;01/02/2026;01/03/2026", ";;;;;;;")
    $x = Invoke-Simulador $excel @{ FormatoFecha = "dd/MM/yyyy" }
    Assert-Check "Excel con punto y coma y dd/MM/yyyy" ($x.Codigo -eq 0 -and $x.Totales.Leidas -eq 1 -and $x.Detalle[0].Vigencia -eq "Pendiente de inicio") "01/02 es 1 de febrero; la fila vacía se ignora"

    $raras = New-Archivo @($encabezado,
        "A1,Socio Ficticio Uno,5550000001,Calle Inventada 1, Interior 2,30,,,",
        "A2,Socio Ficticio Dos,5550000002,Calle Inventada 2",
        "=A3,Socio Ficticio Tres,5550000003,Calle Inventada 3,30,,,",
        "A4,Socio Ficticio Cuatro,5.55E+09,Calle Inventada 4,30,,,",
        "A5,Socio Ficticio Cinco,5550000005,Calle Inventada 5,30,,2026-01-01,2026-02-01",
        "A6,Socio Ficticio Seis,5550000006,Calle Inventada 6,30,Plan Mensual Ficticio,2026-01-01,2206-02-01",
        "A7,Socio Ficticio Siete,,,,Plan Mensual Ficticio,,2026-02-01",
        "A8,$('N' * 101),5550000008,Calle Inventada 8,30,,,")
    $x = Invoke-Simulador $raras
    $esperado = @{ 2 = "Número de columnas"; 3 = "Número de columnas"; 4 = "IdOrigen con formato"; 5 = "notación científica"; 6 = "fechas pero no plan"; 7 = "más de 10 años"; 8 = "Falta Telefono; Falta Direccion; Falta Edad; Falta FechaInicio"; 9 = "supera 100" }
    foreach ($linea in ($esperado.Keys | Sort-Object)) {
        $fila = Get-Fila $x $linea
        Assert-Check "Fila irregular en línea $linea" ($fila.Estado -eq "Error" -and $fila.Motivos -match $esperado[$linea]) "$($fila.Motivos)"
    }

    Write-Host "`n--- Archivos rechazados por completo ---" -ForegroundColor Yellow
    $fila = "A1,Socio Ficticio Uno,5550000001,Calle Inventada 1,30,,,"
    $rechazos = @(
        @("Celda multilínea", (New-Archivo @($encabezado, 'A1,Socio Ficticio Uno,5550000001,"Calle Inventada 1', 'B1,Socio Ficticio Fantasma,5550000002,Calle Inventada 2,30,,,', 'fin",30,,,')), "línea 2 tiene comillas mal cerradas"),
        @("Comillas sin cerrar", (New-Archivo @($encabezado, 'A1,"Socio Ficticio Uno,5550000001,Calle Inventada 1,30,,,')), "línea 2 tiene comillas mal cerradas"),
        @("Columna de huella", (New-Archivo @("$encabezado,Huella", "$fila,<Fmd>FICTICIO</Fmd>")), "no está en la plantilla"),
        @("Archivo sin encabezado", (New-Archivo @($fila)), "no está en la plantilla"),
        @("Falta una columna", (New-Archivo @(($encabezado -replace ",Edad", ""))), "faltan columnas: Edad"),
        @("Texto que no es UTF-8", (New-Archivo @($encabezado, "A1,Socio Ficticio Peña,5550000001,Calle Inventada 1,30,,,") ([System.Text.Encoding]::GetEncoding(28591))), "UTF-8")
    )
    foreach ($caso in $rechazos) {
        $x = Invoke-Simulador $caso[1]
        Assert-Check $caso[0] ($x.Codigo -eq 2 -and $x.Texto -match $caso[2] -and $x.Texto -notmatch "Ficticio|FICTICIO|555" -and @(Get-ChildItem -LiteralPath $x.Salida).Count -eq 0) "Código 2, sin salida y sin repetir el contenido"
    }

    foreach ($fecha in @("0001-01-01", "9999-12-31")) {
        $x = Invoke-Simulador $padron @{ FechaCorte = $fecha }
        Assert-Check "FechaCorte $fecha" ($x.Codigo -eq 2 -and $x.Texto -match "entre 2000 y 2100") "Mensaje claro, sin desbordar"
    }
    $x = Invoke-Simulador (Join-Path $fixtures "plantilla.csv")
    $cabeceras = foreach ($n in @("detalle.csv", "padron-simulado.csv")) { @(Get-Content -LiteralPath (Join-Path $x.Salida $n) -Encoding UTF8)[0] -replace '"', "" }
    Assert-Check "Plantilla vacía" ($x.Codigo -eq 0 -and $x.Totales.Leidas -eq 0 -and $cabeceras[0] -ceq "Linea,Estado,Vigencia,LineaPlan,DiasRestantes,Motivos,Avisos" -and $cabeceras[1] -ceq "$encabezadoExistentes,CeldasProtegidas") "Los dos archivos conservan el encabezado"

    # Carpeta que simula un repositorio, sin tocar el real.
    $repoFalso = Join-Path $temporal "repo"
    [void](New-Item -ItemType Directory -Path (Join-Path $repoFalso ".git") -Force)
    [void](New-Item -ItemType Directory -Path (Join-Path $repoFalso "datos"))
    $x = Invoke-Simulador $limpio @{ DirectorioSalida = (Join-Path $repoFalso "datos") } -SinSalida
    Assert-Check "Salida dentro de Git" ($x.Codigo -eq 2 -and $x.Texto -match "repositorio Git") "Se rechaza"
    $tipoEnlace = if ([System.IO.Path]::DirectorySeparatorChar -eq '\') { "Junction" } else { "SymbolicLink" }
    [void](New-Item -ItemType Directory -Path (Join-Path $repoFalso "datos/interior"))
    $enlace = Join-Path $temporal "enlace-externo"
    [void](New-Item -ItemType $tipoEnlace -Path $enlace -Target (Join-Path $repoFalso "datos"))
    foreach ($destino in @($enlace, (Join-Path $enlace "interior"))) {
        $x = Invoke-Simulador $limpio @{ DirectorioSalida = $destino } -SinSalida
        $escritos = @(Get-ChildItem -LiteralPath $repoFalso -Recurse -File)
        Assert-Check "Enlace externo hacia Git" ($x.Codigo -eq 2 -and $x.Texto -match "repositorio Git" -and $escritos.Count -eq 0) "$tipoEnlace resuelto; no se escribió nada"
    }
    $real = Join-Path $temporal "destino-real"
    $enlaceValido = Join-Path $temporal "enlace-valido"
    [void](New-Item -ItemType Directory -Path $real)
    [void](New-Item -ItemType $tipoEnlace -Path $enlaceValido -Target $real)
    $x = Invoke-Simulador $limpio @{ DirectorioSalida = $enlaceValido } -SinSalida
    Assert-Check "Enlace fuera de Git" ($x.Codigo -eq 0 -and @(Get-ChildItem -LiteralPath $real).Count -eq 2) "Se admite y escribe en la carpeta real"
    $x = Invoke-Simulador $limpio @{ DirectorioSalida = $r1.Salida } -SinSalida
    Assert-Check "Salida ya usada" ($x.Codigo -eq 2 -and (Get-Content -LiteralPath (Join-Path $r1.Salida "detalle.csv") -Raw -Encoding UTF8) -ceq $detalleTexto) "No sobrescribe resultados"
} catch {
    Assert-Check "Ejecución" $false "$($_.Exception.Message) $($_.ScriptStackTrace)"
} finally {
    Remove-Item -LiteralPath $temporal -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "`nComprobaciones: $script:totalChecks; fallos: $script:failedChecks"
if ($script:failedChecks -gt 0) { exit 1 }
exit 0
