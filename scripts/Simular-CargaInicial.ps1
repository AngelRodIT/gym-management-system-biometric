<#
.SYNOPSIS
    Simula la carga inicial de socios (Issue #18): valida un padrón CSV y muestra qué filas se aceptarían.
.DESCRIPTION
    No abre conexiones y no escribe en ninguna base de datos. Solo lee CSV y, si se pide -DirectorioSalida,
    escribe dos CSV nuevos en esa carpeta. La pantalla y detalle.csv identifican las filas y los planes por su línea:
    no copian ningún valor de los archivos de entrada.
    El formato, las reglas y lo que falta decidir están en Docs/CARGA_INICIAL.md.
.PARAMETER Padron
    CSV UTF-8 con las columnas IdOrigen, Nombre, Telefono, Direccion, Edad, Plan, FechaInicio y FechaFin.
.PARAMETER Planes
    CSV con el catálogo de planes activos: Nombre, Duracion, UnidadDuracion.
.PARAMETER Existentes
    CSV opcional con los socios que ya están en el sistema: IdOrigen (puede ir vacío), Nombre, Telefono, Plan,
    FechaInicio y FechaFin (yyyy-MM-dd; vacías si no tiene plan). La columna CeldasProtegidas solo la escribe el simulador.
    Para simular una segunda importación, usar el padron-simulado.csv de la primera.
.PARAMETER FechaCorte
    Día al que corresponde el padrón, en formato yyyy-MM-dd. Por defecto, hoy.
.PARAMETER FormatoFecha
    Formato de las fechas del padrón. Se declara; no se adivina.
.PARAMETER TotalEsperado
    Número de socios contado por recepción en el padrón original.
.PARAMETER VigentesEsperados
    Número de socios vigentes contado por recepción en el padrón original.
.PARAMETER DirectorioSalida
    Carpeta vacía para detalle.csv (sin datos personales) y padron-simulado.csv (con nombre y teléfono).
    Debe estar fuera de Git, también si se llega a ella por un enlace.
.PARAMETER PassThru
    Devuelve además un objeto con los totales.
.OUTPUTS
    Código 0: todas las filas quedan cargadas y los totales cuadran. 1: hay filas por revisar o totales que no cuadran.
    2: no se pudo procesar algún archivo o parámetro.
.EXAMPLE
    .\scripts\Simular-CargaInicial.ps1 -Padron .\scripts\fixtures\carga-inicial\padron-ficticio.csv -Planes .\scripts\fixtures\carga-inicial\planes-ficticios.csv -FechaCorte 2026-01-15
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Padron,
    [Parameter(Mandatory = $true)][string]$Planes,
    [string]$Existentes,
    [string]$FechaCorte,
    [ValidateSet("yyyy-MM-dd", "dd/MM/yyyy")][string]$FormatoFecha = "yyyy-MM-dd",
    [Nullable[int]]$TotalEsperado,
    [Nullable[int]]$VigentesEsperados,
    [string]$DirectorioSalida,
    [switch]$PassThru
)

$ErrorActionPreference = "Stop"
Add-Type -AssemblyName Microsoft.VisualBasic

# Mismos límites que MiembrosValidador (Gym_System.Core); test-carga-inicial.ps1 comprueba que coinciden.
$NombreLongitudMaxima = 100
$TelefonoLongitudMaxima = 20
$DireccionLongitudMaxima = 200
$EdadMinima = 10
$EdadMaxima = 110

$TamanoMaximoBytes = 5MB
$AniosMaximosVigencia = 10
$Invariante = [System.Globalization.CultureInfo]::InvariantCulture

function Read-Fecha {
    param([string]$Texto, [string]$Formato)
    $fecha = [datetime]::MinValue
    if ([datetime]::TryParseExact($Texto, $Formato, $Invariante, [System.Globalization.DateTimeStyles]::None, [ref]$fecha)) {
        return $fecha
    }
    return $null
}

function Get-RutaFinal {
    # Ruta real de una carpeta existente, con enlaces simbólicos y junctions resueltos en todos sus tramos.
    param([string]$Ruta)
    if ([System.IO.Path]::DirectorySeparatorChar -eq '\') {
        if (-not ("CargaInicial.RutaFinal" -as [type])) {
            Add-Type -TypeDefinition @"
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;
namespace CargaInicial
{
    public static class RutaFinal
    {
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern SafeFileHandle CreateFileW(string nombre, uint acceso, uint compartir, IntPtr seguridad, uint creacion, uint atributos, IntPtr plantilla);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern uint GetFinalPathNameByHandleW(SafeFileHandle archivo, StringBuilder ruta, uint longitud, uint opciones);

        public static string Obtener(string carpeta)
        {
            // Sin permisos de lectura (0), compartido (7), OPEN_EXISTING (3), FILE_FLAG_BACKUP_SEMANTICS para abrir carpetas.
            using (SafeFileHandle h = CreateFileW(carpeta, 0, 7, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero))
            {
                if (h.IsInvalid) { throw new Win32Exception(); }
                StringBuilder ruta = new StringBuilder(32768);
                uint n = GetFinalPathNameByHandleW(h, ruta, (uint)ruta.Capacity, 0);
                if (n == 0 || n >= ruta.Capacity) { throw new Win32Exception(); }
                string final = ruta.ToString();
                if (final.StartsWith(@"\\?\UNC\", StringComparison.OrdinalIgnoreCase)) { return @"\\" + final.Substring(8); }
                return final.StartsWith(@"\\?\", StringComparison.Ordinal) ? final.Substring(4) : final;
            }
        }
    }
}
"@
        }
        return [CargaInicial.RutaFinal]::Obtener($Ruta)
    }

    $carpeta = New-Object System.IO.DirectoryInfo($Ruta)
    if ($null -eq $carpeta.Parent) { return $carpeta.FullName }
    $carpeta = New-Object System.IO.DirectoryInfo((Join-Path (Get-RutaFinal $carpeta.Parent.FullName) $carpeta.Name))
    if ($null -ne $carpeta.LinkTarget) { return Get-RutaFinal $carpeta.ResolveLinkTarget($false).FullName }
    return $carpeta.FullName
}

# Excel ejecuta como fórmula una celda que empieza por estos caracteres. Se antepone un apóstrofo al escribir
# y se quita al releer solo en las filas que el simulador marcó con CeldasProtegidas = 1: en cualquier otro archivo
# el apóstrofo es parte del dato.
$InicioFormula = "[=+\-@\t\r\n\uFF1D\uFF0B\uFF0D\uFF20]"

function Protect-Celda {
    param([string]$Texto)
    if ($Texto -match "^'*$InicioFormula") { return "'" + $Texto }
    return $Texto
}

function Unprotect-Celda {
    param([string]$Texto)
    if ($Texto -match "^'+$InicioFormula") { return $Texto.Substring(1) }
    return $Texto
}

function Write-ArchivoCsv {
    param([string]$Ruta, [string[]]$Columnas, [object[]]$Objetos)
    $lineas = New-Object System.Collections.Generic.List[string]
    $lineas.Add('"' + ($Columnas -join '","') + '"')
    foreach ($o in $Objetos) {
        $celdas = foreach ($c in $Columnas) { '"' + (Protect-Celda ([string]$o.$c)).Replace('"', '""') + '"' }
        $lineas.Add($celdas -join ",")
    }
    [System.IO.File]::WriteAllLines($Ruta, $lineas.ToArray(), (New-Object System.Text.UTF8Encoding($true)))
}

function Split-LineaCsv {
    # Devuelve $null si las comillas de la línea no cierran.
    param([string]$Linea, [string]$Separador)
    $lector = New-Object Microsoft.VisualBasic.FileIO.TextFieldParser((New-Object System.IO.StringReader($Linea)))
    try {
        $lector.TextFieldType = [Microsoft.VisualBasic.FileIO.FieldType]::Delimited
        $lector.SetDelimiters($Separador)
        $lector.HasFieldsEnclosedInQuotes = $true
        $lector.TrimWhiteSpace = $true
        return , @($lector.ReadFields())
    } catch [Microsoft.VisualBasic.FileIO.MalformedLineException] {
        return $null
    } finally {
        $lector.Close()
    }
}

function Read-ArchivoCsv {
    # Los mensajes no repiten el contenido: si falta el encabezado, la primera línea son datos personales.
    param([string]$Ruta, [string]$Descripcion, [string[]]$Columnas, [string[]]$Opcionales = @())

    if (-not (Test-Path -LiteralPath $Ruta -PathType Leaf)) { throw "${Descripcion}: no se encontró el archivo." }
    $archivo = Get-Item -LiteralPath $Ruta
    if ($archivo.Length -gt $TamanoMaximoBytes) { throw "${Descripcion}: el archivo supera 5 MB." }

    try {
        $utf8 = New-Object System.Text.UTF8Encoding($false, $true)
        $texto = $utf8.GetString([System.IO.File]::ReadAllBytes($archivo.FullName)).TrimStart([char]0xFEFF)
    } catch [System.Text.DecoderFallbackException] {
        throw "${Descripcion}: el archivo no está en UTF-8. En Excel, guardar como «CSV UTF-8»."
    }

    $lineas = [regex]::Split($texto, "\r\n|\n|\r")
    $separador = if ($lineas[0].Contains(";")) { ";" } else { "," }
    $encabezado = Split-LineaCsv $lineas[0] $separador
    if ($null -eq $encabezado) { throw "${Descripcion}: el encabezado no es válido." }

    $posicion = @{}
    for ($i = 0; $i -lt $encabezado.Count; $i++) {
        $columna = @($Columnas) + $Opcionales | Where-Object { $_ -eq $encabezado[$i] }
        if (-not $columna) {
            throw "${Descripcion}: la columna $($i + 1) no está en la plantilla. Solo se admiten: $($Columnas -join ', ')."
        }
        if ($posicion.ContainsKey($columna)) { throw "${Descripcion}: la columna $columna está repetida." }
        $posicion[$columna] = $i
    }
    $faltan = @($Columnas | Where-Object { -not $posicion.ContainsKey($_) })
    if ($faltan.Count -gt 0) { throw "${Descripcion}: faltan columnas: $($faltan -join ', ')." }

    $filas = New-Object System.Collections.Generic.List[object]
    for ($n = 1; $n -lt $lineas.Count; $n++) {
        if ([string]::IsNullOrWhiteSpace($lineas[$n])) { continue }
        $campos = Split-LineaCsv $lineas[$n] $separador
        $fila = [ordered]@{ Linea = $n + 1; ErrorFormato = $null }
        foreach ($c in @($Columnas) + $Opcionales) { $fila[$c] = "" }
        if ($null -eq $campos) {
            # Las líneas siguientes podrían ser parte de esta celda: evaluarlas crearía socios que no existen.
            throw "${Descripcion}: la línea $($n + 1) tiene comillas mal cerradas o un salto de línea dentro de una celda. Corregirla antes de simular."
        } elseif (($campos -join "").Length -eq 0) {
            continue
        } elseif ($campos.Count -ne $encabezado.Count) {
            $fila.ErrorFormato = "Número de columnas distinto al del encabezado"
        } else {
            foreach ($c in $posicion.Keys) { $fila[$c] = $campos[$posicion[$c]] }
        }
        $filas.Add([pscustomobject]$fila)
    }
    return , $filas.ToArray()
}

function Get-ClaveNombre {
    param([string]$Nombre)
    $sinAcentos = [regex]::Replace($Nombre.Normalize([System.Text.NormalizationForm]::FormD), "\p{Mn}", "")
    return [regex]::Replace($sinAcentos, "\s+", " ").Trim().ToUpperInvariant()
}

function Get-ClaveTelefono {
    param([string]$Telefono)
    $digitos = [regex]::Replace($Telefono, "[^0-9]", "")
    if ($digitos.Length -gt 10) { return $digitos.Substring($digitos.Length - 10) }
    return $digitos
}

function Add-AIndice {
    param([hashtable]$Indice, [string]$Clave, $Valor)
    if (-not $Indice.ContainsKey($Clave)) { $Indice[$Clave] = New-Object System.Collections.Generic.List[object] }
    $Indice[$Clave].Add($Valor)
}

function Test-TextoObligatorio {
    param([string]$Texto, [string]$Campo, [int]$Maximo, $Errores)
    if ([string]::IsNullOrWhiteSpace($Texto)) { $Errores.Add("Falta $Campo") }
    elseif ($Texto -match "[\x00-\x1F\x7F-\x9F]") { $Errores.Add("$Campo con caracteres de control") }
    elseif ($Texto.Length -gt $Maximo) { $Errores.Add("$Campo supera $Maximo caracteres") }
}

function Invoke-Simulacion {
    $corte = (Get-Date).Date
    if (-not [string]::IsNullOrWhiteSpace($FechaCorte)) {
        $corte = Read-Fecha $FechaCorte "yyyy-MM-dd"
        if ($null -eq $corte) { throw "FechaCorte: usar el formato yyyy-MM-dd." }
        if ($corte.Year -lt 2000 -or $corte.Year -gt 2100) { throw "FechaCorte: el año debe estar entre 2000 y 2100." }
    }

    # Comprobar la salida antes de trabajar.
    $rutaDetalle = $null
    $rutaSimulado = $null
    if (-not [string]::IsNullOrWhiteSpace($DirectorioSalida)) {
        if (-not (Test-Path -LiteralPath $DirectorioSalida -PathType Container)) { throw "DirectorioSalida: la carpeta no existe." }
        $carpeta = New-Object System.IO.DirectoryInfo((Get-RutaFinal (Get-Item -LiteralPath $DirectorioSalida).FullName))
        for ($d = $carpeta; $null -ne $d; $d = $d.Parent) {
            if (Test-Path -LiteralPath (Join-Path $d.FullName ".git")) {
                throw "DirectorioSalida: la carpeta está dentro de un repositorio Git y la salida contiene datos personales."
            }
        }
        $rutaDetalle = Join-Path $carpeta.FullName "detalle.csv"
        $rutaSimulado = Join-Path $carpeta.FullName "padron-simulado.csv"
        if ([System.IO.Directory]::GetFileSystemEntries($carpeta.FullName).Length -gt 0) { throw "DirectorioSalida: la carpeta no está vacía." }
    }

    $filas = Read-ArchivoCsv $Padron "Padrón" @("IdOrigen", "Nombre", "Telefono", "Direccion", "Edad", "Plan", "FechaInicio", "FechaFin")
    $filasPlanes = Read-ArchivoCsv $Planes "Planes" @("Nombre", "Duracion", "UnidadDuracion")
    $previos = @()
    if (-not [string]::IsNullOrWhiteSpace($Existentes)) {
        $previos = Read-ArchivoCsv $Existentes "Existentes" @("IdOrigen", "Nombre", "Telefono", "Plan", "FechaInicio", "FechaFin") @("CeldasProtegidas")
    }

    $catalogo = @{}
    foreach ($p in $filasPlanes) {
        $duracion = 0
        if ($p.ErrorFormato -or [string]::IsNullOrWhiteSpace($p.Nombre) -or
            -not [int]::TryParse($p.Duracion, [System.Globalization.NumberStyles]::None, $Invariante, [ref]$duracion) -or
            $duracion -le 0 -or $duracion -gt 3650 -or @("Días", "Meses") -notcontains $p.UnidadDuracion) {
            throw "Planes: la línea $($p.Linea) no es válida. Duracion es un entero de 1 a 3650 y UnidadDuracion es Días o Meses."
        }
        Add-AIndice $catalogo $p.Nombre.ToUpperInvariant() ([pscustomobject]@{ Linea = $p.Linea; Duracion = $duracion; Unidad = $p.UnidadDuracion })
    }

    $previosPorId = @{}
    $previosPorPersona = @{}
    $previosPorNombre = @{}
    foreach ($p in $previos) {
        if ($p.CeldasProtegidas -eq "1") {
            foreach ($c in @("IdOrigen", "Nombre", "Telefono", "Plan")) { $p.$c = Unprotect-Celda $p.$c }
        } elseif ($p.CeldasProtegidas) {
            throw "Existentes: la columna CeldasProtegidas de la línea $($p.Linea) solo admite 1 o vacío."
        }
        if ($p.ErrorFormato -or [string]::IsNullOrWhiteSpace($p.Nombre)) { throw "Existentes: la línea $($p.Linea) no es válida." }
        foreach ($c in @("FechaInicio", "FechaFin")) {
            if ($p.$c -and $null -eq (Read-Fecha $p.$c "yyyy-MM-dd")) { throw "Existentes: la columna $c de la línea $($p.Linea) no cumple el formato yyyy-MM-dd." }
        }
        $claveNombre = Get-ClaveNombre $p.Nombre
        if ($p.IdOrigen) {
            $claveId = $p.IdOrigen.ToUpperInvariant()
            if ($previosPorId.ContainsKey($claveId)) { throw "Existentes: el IdOrigen de la línea $($p.Linea) está repetido." }
            $previosPorId[$claveId] = [pscustomobject]@{
                ClaveNombre = $claveNombre
                ClaveTelefono = Get-ClaveTelefono $p.Telefono
                Vigencia = @($p.Plan.ToUpperInvariant(), $p.FechaInicio, $p.FechaFin) -join "|"
            }
        }
        $previosPorPersona["$claveNombre|$(Get-ClaveTelefono $p.Telefono)"] = $true
        $previosPorNombre[$claveNombre] = $true
    }

    # Índices del propio archivo, con todas las filas: una fila con error también delata un duplicado.
    $porId = @{}
    $porPersona = @{}
    $porNombre = @{}
    foreach ($f in $filas) {
        $id = $f.IdOrigen.ToUpperInvariant()
        $nombre = Get-ClaveNombre $f.Nombre
        $persona = "$nombre|$(Get-ClaveTelefono $f.Telefono)"
        $contenido = @($id, $f.Nombre, $f.Telefono, $f.Direccion, $f.Edad, $f.Plan, $f.FechaInicio, $f.FechaFin) -join [string][char]31
        $f | Add-Member -NotePropertyMembers @{ ClaveId = $id; ClaveNombre = $nombre; ClavePersona = $persona; Contenido = $contenido }
        if ($id) { Add-AIndice $porId $id $f }
        if ($nombre) {
            Add-AIndice $porPersona $persona $f
            Add-AIndice $porNombre $nombre $f
        }
    }

    $resultados = foreach ($f in $filas) {
        $errores = New-Object System.Collections.Generic.List[string]
        $duplicados = New-Object System.Collections.Generic.List[string]
        $avisos = New-Object System.Collections.Generic.List[string]
        $vigencia = ""
        $lineaPlan = ""
        $diferencias = New-Object System.Collections.Generic.List[string]
        $diasRestantes = 0
        $yaCargada = $false

        if ($f.ErrorFormato) {
            $errores.Add($f.ErrorFormato)
        } else {
            if (-not $f.IdOrigen) { $errores.Add("Falta IdOrigen") }
            elseif ($f.IdOrigen -notmatch "^[A-Za-z0-9][A-Za-z0-9._-]{0,39}$") { $errores.Add("IdOrigen con formato no válido") }

            Test-TextoObligatorio $f.Nombre "Nombre" $NombreLongitudMaxima $errores
            Test-TextoObligatorio $f.Telefono "Telefono" $TelefonoLongitudMaxima $errores
            Test-TextoObligatorio $f.Direccion "Direccion" $DireccionLongitudMaxima $errores
            if ($f.Telefono -match "^[0-9]+([.,][0-9]+)?E\+?[0-9]+$") { $errores.Add("Telefono en notación científica: Excel perdió dígitos") }

            if (-not $f.Edad) { $errores.Add("Falta Edad") }
            elseif ($f.Edad -notmatch "^[0-9]{1,3}$" -or [int]$f.Edad -lt $EdadMinima -or [int]$f.Edad -gt $EdadMaxima) {
                $errores.Add("Edad fuera de $EdadMinima a $EdadMaxima o no entera")
            }

            if (-not $f.Plan) {
                if ($f.FechaInicio -or $f.FechaFin) { $errores.Add("Tiene fechas pero no plan") } else { $vigencia = "Sin plan" }
            } else {
                $coincidencias = $catalogo[$f.Plan.ToUpperInvariant()]
                if ($null -eq $coincidencias) { $errores.Add("Plan no encontrado en el catálogo activo") }
                elseif ($coincidencias.Count -gt 1) { $errores.Add("Plan con nombre repetido en el catálogo") }
                else { $lineaPlan = $coincidencias[0].Linea }

                $inicio = Read-Fecha $f.FechaInicio $FormatoFecha
                $fin = Read-Fecha $f.FechaFin $FormatoFecha
                # En adelante, las fechas válidas van en un solo formato para compararlas y guardarlas.
                if ($null -ne $inicio) { $f.FechaInicio = $inicio.ToString("yyyy-MM-dd", $Invariante) }
                if ($null -ne $fin) { $f.FechaFin = $fin.ToString("yyyy-MM-dd", $Invariante) }
                foreach ($par in @(@("FechaInicio", $f.FechaInicio, $inicio), @("FechaFin", $f.FechaFin, $fin))) {
                    if (-not $par[1]) { $errores.Add("Falta $($par[0]) de un socio con plan") }
                    elseif ($null -eq $par[2]) { $errores.Add("$($par[0]) no cumple el formato $FormatoFecha") }
                    elseif ($par[2] -lt $corte.AddYears(-$AniosMaximosVigencia) -or $par[2] -gt $corte.AddYears($AniosMaximosVigencia)) {
                        $errores.Add("$($par[0]) a más de $AniosMaximosVigencia años de la fecha de corte")
                    }
                }
                if ($null -ne $inicio -and $null -ne $fin) {
                    if ($fin -lt $inicio) { $errores.Add("FechaFin anterior a FechaInicio") }
                    elseif ($errores.Count -eq 0) {
                        # Misma regla por día calendario que DecisionAcceso.Evaluar.
                        if ($inicio -gt $corte) { $vigencia = "Pendiente de inicio" }
                        elseif ($fin -lt $corte) { $vigencia = "Vencido" }
                        else {
                            $vigencia = "Vigente"
                            $diasRestantes = ($fin - $corte).Days
                        }
                        $base = if ($inicio -gt $corte) { $inicio } else { $corte }
                        $limite = if ($coincidencias[0].Unidad -eq "Meses") { $base.AddMonths($coincidencias[0].Duracion) } else { $base.AddDays($coincidencias[0].Duracion) }
                        if ($fin -gt $limite) { $avisos.Add("Vigencia restante mayor que un periodo del plan") }
                    }
                }
            }

            if ($f.ClaveId) {
                $grupo = $porId[$f.ClaveId]
                if ($grupo.Count -gt 1) {
                    $distintas = @($grupo | Where-Object { $_.Contenido -cne $f.Contenido })
                    if ($distintas.Count -gt 0) { $duplicados.Add("IdOrigen repetido con datos distintos") }
                    elseif ($grupo[0].Linea -ne $f.Linea) { $duplicados.Add("Copia exacta de otra fila") }
                }
                if ($previosPorId.ContainsKey($f.ClaveId)) {
                    $previo = $previosPorId[$f.ClaveId]
                    if ($previo.ClaveNombre -ceq $f.ClaveNombre) {
                        $yaCargada = $true
                        if ($previo.Vigencia -cne (@($f.Plan.ToUpperInvariant(), $f.FechaInicio, $f.FechaFin) -join "|")) {
                            $diferencias.Add("Ya cargada con otro plan o vigencia: no se modifica ni se concilia")
                        }
                        if ($previo.ClaveTelefono -cne (Get-ClaveTelefono $f.Telefono)) { $avisos.Add("Ya cargada con otro teléfono") }
                    }
                    else { $errores.Add("IdOrigen ya cargado con otro nombre") }
                }
            }
            if ($f.ClaveNombre) {
                $mismaPersona = @($porPersona[$f.ClavePersona] | Where-Object { $_.ClaveId -cne $f.ClaveId })
                if ($mismaPersona.Count -gt 0) { $duplicados.Add("Mismo nombre y teléfono con otro IdOrigen") }
                if (-not $yaCargada -and $previosPorPersona.ContainsKey($f.ClavePersona)) { $duplicados.Add("Mismo nombre y teléfono que un socio existente") }

                if ($duplicados.Count -eq 0 -and -not $yaCargada) {
                    $homonimos = @($porNombre[$f.ClaveNombre] | Where-Object { $_.ClaveId -cne $f.ClaveId })
                    if ($homonimos.Count -gt 0 -or $previosPorNombre.ContainsKey($f.ClaveNombre)) { $avisos.Add("Mismo nombre que otro socio, con distinto teléfono") }
                }
            }
        }

        $estado = if ($errores.Count -gt 0) { "Error" }
            elseif ($duplicados.Count -gt 0) { "Duplicada" }
            elseif ($diferencias.Count -gt 0) { "Con diferencias" }
            elseif ($yaCargada) { "Ya cargada" }
            else { "Aceptada" }

        [pscustomobject]@{
            Linea = $f.Linea
            Estado = $estado
            Vigencia = $vigencia
            LineaPlan = $lineaPlan
            DiasRestantes = $diasRestantes
            Motivos = (@($errores) + @($duplicados) + @($diferencias)) -join "; "
            Avisos = $avisos -join "; "
            Fila = $f
        }
    }
    $resultados = @($resultados)

    $porEstado = @{}
    foreach ($e in @("Aceptada", "Error", "Duplicada", "Con diferencias", "Ya cargada")) { $porEstado[$e] = @($resultados | Where-Object { $_.Estado -eq $e }) }
    $cargadas = @($porEstado["Aceptada"]) + @($porEstado["Ya cargada"])
    $vigentes = @($cargadas | Where-Object { $_.Vigencia -eq "Vigente" })
    $dias = 0
    foreach ($v in $vigentes) { $dias += $v.DiasRestantes }

    Write-Host "Simulación de carga inicial. No se escribió en ninguna base de datos." -ForegroundColor Cyan
    Write-Host ("Fecha de corte: {0}" -f $corte.ToString("yyyy-MM-dd", $Invariante))
    Write-Host ""
    Write-Host ("Filas leídas : {0}" -f $resultados.Count)
    Write-Host ("  Aceptadas  : {0}" -f $porEstado["Aceptada"].Count)
    Write-Host ("  Con errores: {0}" -f $porEstado["Error"].Count)
    Write-Host ("  Duplicadas : {0}" -f $porEstado["Duplicada"].Count)
    Write-Host ("  Ya cargadas: {0}" -f $porEstado["Ya cargada"].Count)
    Write-Host ("  Ya cargadas con otro plan o vigencia: {0}" -f $porEstado["Con diferencias"].Count)

    Write-Host "`nVigencias de las filas aceptadas y ya cargadas, con sus fechas del archivo:"
    foreach ($g in ($cargadas | Group-Object LineaPlan, Vigencia | Sort-Object Name)) {
        $nombrePlan = if ($g.Group[0].LineaPlan) { "Plan de la línea $($g.Group[0].LineaPlan) de Planes - " } else { "" }
        Write-Host ("  {0}{1}: {2}" -f $nombrePlan, $g.Group[0].Vigencia, $g.Count)
    }
    Write-Host ("  Días restantes de los vigentes: {0}" -f $dias)

    $revisar = @($resultados | Where-Object { $_.Motivos })
    if ($revisar.Count -gt 0) {
        Write-Host "`nFilas que no se cargarían:" -ForegroundColor Yellow
        foreach ($r in $revisar) { Write-Host ("  Línea {0} [{1}] {2}" -f $r.Linea, $r.Estado, $r.Motivos) }
    }
    $conAviso = @($resultados | Where-Object { $_.Avisos })
    if ($conAviso.Count -gt 0) {
        Write-Host "`nAvisos (no impiden la carga):" -ForegroundColor Yellow
        foreach ($r in $conAviso) { Write-Host ("  Línea {0} {1}" -f $r.Linea, $r.Avisos) }
    }

    $cuadra = $true
    if ($null -ne $TotalEsperado -or $null -ne $VigentesEsperados) {
        Write-Host "`nConciliación con el padrón previo:"
        $controles = @()
        if ($null -ne $TotalEsperado) { $controles += , @("Socios", $TotalEsperado, $cargadas.Count) }
        if ($null -ne $VigentesEsperados) { $controles += , @("Vigentes", $VigentesEsperados, $vigentes.Count) }
        foreach ($c in $controles) {
            $igual = $c[1] -eq $c[2]
            if (-not $igual) { $cuadra = $false }
            Write-Host ("  {0}: esperados {1}, quedarían {2} ({3})" -f $c[0], $c[1], $c[2], $(if ($igual) { "cuadra" } else { "NO cuadra" }))
        }
    }

    if ($rutaDetalle) {
        Write-ArchivoCsv $rutaDetalle @("Linea", "Estado", "Vigencia", "LineaPlan", "DiasRestantes", "Motivos", "Avisos") $resultados
        $simulado = @($previos) + @($porEstado["Aceptada"] | ForEach-Object { $_.Fila })
        foreach ($s in $simulado) { $s | Add-Member -NotePropertyName CeldasProtegidas -NotePropertyValue "1" -Force }
        Write-ArchivoCsv $rutaSimulado @("IdOrigen", "Nombre", "Telefono", "Plan", "FechaInicio", "FechaFin", "CeldasProtegidas") $simulado
        Write-Host "`nResultados guardados. padron-simulado.csv contiene datos personales: borrarlo al terminar."
    }

    return [pscustomobject]@{
        Leidas = $resultados.Count
        Aceptadas = $porEstado["Aceptada"].Count
        ConErrores = $porEstado["Error"].Count
        Duplicadas = $porEstado["Duplicada"].Count
        YaCargadas = $porEstado["Ya cargada"].Count
        ConDiferencias = $porEstado["Con diferencias"].Count
        Vigentes = $vigentes.Count
        DiasRestantes = $dias
        Cuadra = $cuadra
    }
}

try {
    $resumen = Invoke-Simulacion
} catch {
    # Un error no previsto puede citar valores de la entrada: solo se muestra su tipo y dónde ocurrió.
    $mensaje = if ($_.Exception.GetType() -eq [System.Management.Automation.RuntimeException]) { $_.Exception.Message }
        else { "Error no previsto ($($_.Exception.GetType().Name)) en la línea $($_.InvocationInfo.ScriptLineNumber) del simulador." }
    Write-Host "[ERROR] $mensaje" -ForegroundColor Red
    exit 2
}

if ($PassThru) { $resumen }
if ($resumen.ConErrores -gt 0 -or $resumen.Duplicadas -gt 0 -or $resumen.ConDiferencias -gt 0 -or -not $resumen.Cuadra) { exit 1 }
exit 0
