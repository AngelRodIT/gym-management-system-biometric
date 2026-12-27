[CmdletBinding()]
param(
    [string]$RepoRoot,
    [string]$SqlServerInstance = "",
    [switch]$RequireSql
)

$ErrorActionPreference = "Stop"
$script:totalChecks = 0
$script:passedChecks = 0
$script:failedChecks = 0

function Assert-Check {
    param(
        [string]$Name,
        [bool]$Success,
        [string]$Message
    )
    $script:totalChecks++
    if ($Success) {
        $script:passedChecks++
        Write-Host "[PASS] $($Name): $Message" -ForegroundColor Green
    } else {
        $script:failedChecks++
        Write-Host "[FAIL] $($Name): $Message" -ForegroundColor Red
    }
}

function Find-RoslynCsc {
    if (-not [string]::IsNullOrWhiteSpace($env:ROSLYN_CSC_PATH) -and (Test-Path -LiteralPath $env:ROSLYN_CSC_PATH)) {
        return $env:ROSLYN_CSC_PATH
    }

    $vsWhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
    if (Test-Path -LiteralPath $vsWhere) {
        $installPaths = & $vsWhere -all -products * -requires Microsoft.Component.MSBuild -property installationPath 2>$null
        foreach ($path in $installPaths) {
            if ([string]::IsNullOrWhiteSpace($path)) { continue }
            $candidate = Join-Path $path "MSBuild\Current\Bin\Roslyn\csc.exe"
            if (Test-Path -LiteralPath $candidate) { return $candidate }
        }
    }

    $candidates = @(
        "${env:ProgramFiles}\Microsoft Visual Studio\18\Enterprise\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles}\Microsoft Visual Studio\18\Professional\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles}\Microsoft Visual Studio\18\Community\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles(x86)}\Microsoft Visual Studio\18\BuildTools\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles}\Microsoft Visual Studio\2022\Enterprise\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles}\Microsoft Visual Studio\2022\Professional\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles}\Microsoft Visual Studio\2022\Community\MSBuild\Current\Bin\Roslyn\csc.exe",
        "${env:ProgramFiles(x86)}\Microsoft Visual Studio\2022\BuildTools\MSBuild\Current\Bin\Roslyn\csc.exe"
    )
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }

    $cmd = Get-Command "csc.exe" -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }

    return $null
}

function Invoke-SqlBatches {
    param(
        [System.Data.SqlClient.SqlConnection]$Connection,
        [string]$SqlScript
    )
    $batches = [System.Text.RegularExpressions.Regex]::Split($SqlScript, '(?im)^\s*GO\s*$')
    foreach ($batch in $batches) {
        if (-not [string]::IsNullOrWhiteSpace($batch)) {
            $cmd = $Connection.CreateCommand()
            $cmd.CommandTimeout = 60
            $cmd.CommandText = $batch
            [void]$cmd.ExecuteNonQuery()
        }
    }
}

try {
    if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
        $RepoRoot = Split-Path -Parent $PSScriptRoot
    }
    $RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path

    Write-Host "=================================================================" -ForegroundColor Cyan
    Write-Host " Pruebas Automatizadas: Próximos Vencimientos (Issue #17)" -ForegroundColor Cyan
    Write-Host " Repository Root: $RepoRoot" -ForegroundColor Cyan
    Write-Host "=================================================================" -ForegroundColor Cyan

    # ---------------------------------------------------------
    # Sección 1: configuración entregada
    # ---------------------------------------------------------
    Write-Host "`n--- Sección 1: Configuración ---" -ForegroundColor Yellow

    [xml]$appConfig = Get-Content -LiteralPath (Join-Path $RepoRoot "Sistema_Gimnasio\App.config") -Raw -Encoding UTF8
    $claveDias = $appConfig.configuration.appSettings.add | Where-Object { $_.key -eq "DiasVencePronto" }

    Assert-Check "App.config define DiasVencePronto con el valor por defecto" ($null -ne $claveDias -and $claveDias.value -eq "5") "Un solo valor para Inicio y Miembros"
    # El refresco de Inicio (sin renovar la sesión, sin pisar una lista más reciente y sin borrar datos ante un fallo) se
    # prueba sobre la aplicación compilada en test-miembros-ficha.ps1; aquí, la garantía de Core en la que se apoya.

    # ---------------------------------------------------------
    # Sección 2: Core y presentación compilados en fresco
    # ---------------------------------------------------------
    Write-Host "`n--- Sección 2: Intervalo y filas (en memoria) ---" -ForegroundColor Yellow

    $harnessCode = @'
using System;
using System.Collections.Generic;
using System.Configuration;
using System.Data;
using System.Data.SqlClient;
using System.Globalization;
using System.Linq;
using Gym_System.Core;
using Gym_System.Data;
using Sistema_Gimnasio;

namespace Gym_System.Tests
{
    public sealed class VencimientosResultado
    {
        public string Nombre { get; set; }
        public bool Exito { get; set; }
        public string Detalle { get; set; }
    }

    public static class VencimientosSuiteRunner
    {
        public static List<VencimientosResultado> EjecutarPruebasEnMemoria()
        {
            List<VencimientosResultado> resultados = new List<VencimientosResultado>();
            DateTime hoy = new DateTime(2026, 7, 5);

            Ejecutar(resultados, "Intervalo: entero de 1 a 60; ausente o inválido vuelve a 5", () =>
            {
                string[] invalidos = { null, "", "  ", "0", "61", "-3", "cinco", "5.5" };
                foreach (string v in invalidos)
                    Igual(5, VigenciaVista.LeerDiasVencePronto(v), "valor '" + v + "'");
                Igual(1, VigenciaVista.LeerDiasVencePronto(" 1 "), "mínimo");
                Igual(10, VigenciaVista.LeerDiasVencePronto("10"), "10");
                Igual(60, VigenciaVista.LeerDiasVencePronto("60"), "máximo");
            });

            Ejecutar(resultados, "Intervalo: «Vence pronto» incluye hoy y el último día configurado, y sigue a la configuración", () =>
            {
                ConDias("5", () =>
                {
                    Igual("bad", Clave(hoy, -1), "ayer");
                    Igual("warn", Clave(hoy, 0), "hoy");
                    Igual("warn", Clave(hoy, 5), "día 5");
                    Igual("ok", Clave(hoy, 6), "día 6");
                });
                ConDias("10", () =>
                {
                    Igual("warn", Clave(hoy, 10), "día 10 con 10");
                    Igual("ok", Clave(hoy, 11), "día 11 con 10");
                });
            });

            Ejecutar(resultados, "Lista: detecta cambios de socio, fecha u orden y no los inventa", () =>
            {
                Func<int, int, List<SocioPorVencer>> lista = (a, b) => ListaPorVencer.Construir(Tabla(hoy, a, b), hoy);
                if (!ListaPorVencer.SonIguales(lista(1, 2), lista(1, 2))) throw new Exception("Dos listas idénticas se dieron por distintas.");
                if (ListaPorVencer.SonIguales(lista(1, 2), lista(1, 3))) throw new Exception("No se detectó el cambio de vencimiento.");
                if (ListaPorVencer.SonIguales(lista(1, 2), lista(1, 2).Take(1).ToList())) throw new Exception("No se detectó la salida de un socio.");
                if (ListaPorVencer.SonIguales(null, lista(1, 2))) throw new Exception("Una lista fallida no equivale a una cargada.");
            });

            Ejecutar(resultados, "Permisos: sin sesión no se consultan vencimientos, ni a mano ni en el refresco", () =>
            {
                SesionOperador.Cerrar();
                Miembro_Conexion conexion = new Miembro_Conexion("Server=127.0.0.1,1;Database=NoDebeAbrirSql;Integrated Security=True;Connection Timeout=1;");
                foreach (bool renovar in new[] { true, false })
                {
                    try { conexion.ObtenerSociosPorVencer(hoy, 0, 5, renovar); }
                    catch (AutorizacionException) { continue; }
                    throw new Exception("Se permitió la consulta sin sesión (renovarSesion=" + renovar + ").");
                }
            });

            Ejecutar(resultados, "Sesión: las consultas automáticas de Inicio no retrasan el bloqueo por inactividad; las del operador, sí", () =>
            {
                const string sinServidor = "Server=127.0.0.1,1;Database=NoDebeAbrirSql;Integrated Security=True;Connection Timeout=1;";
                Miembro_Conexion socios = new Miembro_Conexion(sinServidor);
                foreach (bool renovar in new[] { false, true })
                {
                    Pagos_conexion ingresos = new Pagos_conexion(sinServidor) { RenovarSesion = renovar };
                    Dictionary<string, Action> consultas = new Dictionary<string, Action>
                    {
                        { "socios por vencer", () => socios.ObtenerSociosPorVencer(hoy, 0, 5, renovar) },
                        { "total", () => ingresos.ObtenerTotal() },
                        { "día", () => ingresos.ObtenerTotalDias(hoy) },
                        { "semana", () => ingresos.ObtenerTotalSemana(hoy) },
                        { "mes", () => ingresos.ObtenerTotalMes(hoy) },
                        { "rango", () => ingresos.ObtenerTotalIngresosRango(hoy, hoy) },
                        { "días de la semana", () => ingresos.ObtenerPagosSemanaActual(hoy) },
                        { "semanas del mes", () => ingresos.ObtenerPagosPorSemanaDelMesActual(hoy) },
                        { "esperado", () => ingresos.ObtenerTotalEsperadoPagado() },
                        { "socios activos", () => ingresos.ObtenerReporteMembresiasActivos() },
                        { "recientes", () => ingresos.ObtenerActividadReciente(8) }
                    };
                    foreach (KeyValuePair<string, Action> consulta in consultas)
                    {
                        DateTime inicio = new DateTime(2026, 7, 5, 12, 0, 0, DateTimeKind.Utc), ahora = inicio;
                        OperadorAutenticado admin = new OperadorAutenticado(1, "admin.venc", "Admin Vencimientos", RolOperador.Admin, inicio, false, null);
                        Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "admin.venc", "Admin Vencimientos", RolOperador.Admin, true, false, inicio));
                        SesionOperador.ConfigurarRelojUtc(() => ahora);
                        try
                        {
                            using (SesionOperador.UsarContextoTemporal(admin, inicio))
                            {
                                // Pasa la autorización (que es donde se renueva) y falla al conectar: no hay servidor.
                                ahora = inicio.AddMinutes(6);
                                try { consulta.Value(); throw new Exception("la consulta '" + consulta.Key + "' no llegó a SQL."); }
                                catch (SqlException) { }
                                ahora = inicio.AddMinutes(11);
                                Igual(!renovar, SesionOperador.EstaInactiva(), "sesión vencida a los 11 min tras '" + consulta.Key + "' en el 6 (renovar=" + renovar + ")");
                            }
                        }
                        finally
                        {
                            SesionOperador.RestablecerRelojPorDefecto();
                            Autorizacion.RestablecerValidadorPorDefecto();
                        }
                    }
                }
            });

            Ejecutar(resultados, "Sesión: lo que responda la revalidación pedida por A no cierra, degrada ni alarga la sesión que B abrió mientras tanto", () =>
            {
                DateTime inicio = new DateTime(2026, 7, 5, 12, 0, 0, DateTimeKind.Utc), ahora = inicio;
                Func<bool, bool> relevarA = respuesta => { SesionOperador.Cerrar(); SesionOperador.Iniciar(Admin(2, inicio, 2), ahora); return respuesta; };
                // El relevo ocurre dentro de la consulta: en la del operador o en la del token de la sesión.
                Dictionary<string, Action> relevos = new Dictionary<string, Action>
                {
                    { "A desactivado", () => Autorizacion.ConfigurarValidadorOperador(id => { if (id == 1) relevarA(true); return Cuenta(id, RolOperador.Admin, id != 1, inicio); }) },
                    { "A con otro rol", () => Autorizacion.ConfigurarValidadorOperador(id => { if (id == 1) relevarA(true); return Cuenta(id, id == 1 ? RolOperador.Recepcion : RolOperador.Admin, true, inicio); }) },
                    { "A sin cambios", () => Autorizacion.ConfigurarValidadorOperador(id => { if (id == 1) relevarA(true); return Cuenta(id, RolOperador.Admin, true, inicio); }) },
                    { "token de A rechazado", () => SesionOperador.VerificadorVigenciaSesionServidor = SesionOperador.RenovadorSesionServidor = t => relevarA(false) },
                    { "token de A aceptado", () => SesionOperador.VerificadorVigenciaSesionServidor = SesionOperador.RenovadorSesionServidor = t => relevarA(true) },
                    { "sin respuesta sobre el token de A", () => SesionOperador.VerificadorVigenciaSesionServidor = SesionOperador.RenovadorSesionServidor = t => { relevarA(true); throw new TimeoutException(); } }
                };
                foreach (KeyValuePair<string, Action> relevo in relevos)
                foreach (bool renovar in new[] { false, true })
                {
                    string caso = relevo.Key + " (renovar=" + renovar + ")";
                    ahora = inicio;
                    Autorizacion.ConfigurarValidadorOperador(id => Cuenta(id, RolOperador.Admin, true, inicio));
                    SesionOperador.ConfigurarRelojUtc(() => ahora);
                    try
                    {
                        SesionOperador.Iniciar(Admin(1, inicio, 1), inicio);
                        ahora = inicio.AddMinutes(5);
                        relevo.Value();
                        string mensaje = null;
                        try
                        {
                            if (renovar) Autorizacion.Exigir(PermisoOperacion.VerReportesIngresos, "Prueba");
                            else Autorizacion.ValidarSinRenovar(PermisoOperacion.VerReportesIngresos, "Prueba");
                        }
                        catch (AutorizacionException ex) { mensaje = ex.UsuarioActual; }
                        Igual("operador1", mensaje, caso + ": la operación de A se rechaza");
                        Igual(2L, SesionOperador.Actual == null ? 0L : SesionOperador.Actual.Id, caso + ": sigue la sesión de B");
                        Igual(RolOperador.Admin, SesionOperador.Actual.Rol, caso + ": rol de B");
                        Igual(null, SesionOperador.MotivoFinSesion, caso + ": B sin motivo de fin");
                        Igual(ahora, SesionOperador.UltimaActividadUtc, caso + ": actividad de B");
                    }
                    finally
                    {
                        SesionOperador.VerificadorVigenciaSesionServidor = null;
                        SesionOperador.RenovadorSesionServidor = null;
                        SesionOperador.Cerrar();
                        SesionOperador.RestablecerRelojPorDefecto();
                        Autorizacion.RestablecerValidadorPorDefecto();
                    }
                }
            });

            Ejecutar(resultados, "Sesión: una consulta de Inicio que pidió A y se ejecuta con B (o sin nadie) se rechaza sin validar a B", () =>
            {
                const string sinServidor = "Server=127.0.0.1,1;Database=NoDebeAbrirSql;Integrated Security=True;Connection Timeout=1;";
                DateTime inicio = new DateTime(2026, 7, 5, 12, 0, 0, DateTimeKind.Utc);
                List<long> validados = new List<long>();
                Autorizacion.ConfigurarValidadorOperador(id => { validados.Add(id); return Cuenta(id, RolOperador.Admin, true, inicio); });
                SesionOperador.ConfigurarRelojUtc(() => inicio);
                try
                {
                    foreach (bool entraB in new[] { true, false })
                    {
                        SesionOperador.Iniciar(Admin(1, inicio, 1), inicio);
                        long sesionDeA = SesionOperador.Generacion;
                        Pagos_conexion ingresos = new Pagos_conexion(sinServidor) { RenovarSesion = false, SesionEsperada = sesionDeA };
                        Action[] consultas = { () => ingresos.ObtenerTotal(), () => new Miembro_Conexion(sinServidor).ObtenerSociosPorVencer(hoy, 0, 5, false, sesionDeA) };
                        foreach (Action consulta in consultas)
                        {
                            try { consulta(); throw new Exception("la consulta de A no llegó a SQL con A dentro."); }
                            catch (SqlException) { }
                        }

                        SesionOperador.Cerrar();
                        if (entraB) SesionOperador.Iniciar(Admin(2, inicio, 2), inicio);
                        validados.Clear();
                        foreach (Action consulta in consultas)
                        {
                            try { consulta(); throw new Exception("se ejecutó la consulta de A."); }
                            catch (AutorizacionException ex) { Igual("", ex.UsuarioActual, "no se atribuye a B"); }
                        }

                        Igual(0, validados.Count, "validaciones de B");
                        Igual(entraB ? 2L : 0L, SesionOperador.Actual == null ? 0L : SesionOperador.Actual.Id, "sesión tras las consultas");
                    }
                }
                finally
                {
                    SesionOperador.Cerrar();
                    SesionOperador.RestablecerRelojPorDefecto();
                    Autorizacion.RestablecerValidadorPorDefecto();
                }
            });

            Ejecutar(resultados, "Sesión: sin relevo, la revalidación sigue cerrando a A si está desactivado o su token no vale, y le aplica el rol nuevo", () =>
            {
                DateTime inicio = new DateTime(2026, 7, 5, 12, 0, 0, DateTimeKind.Utc), ahora = inicio;
                SesionOperador.ConfigurarRelojUtc(() => ahora);
                try
                {
                    foreach (string caso in new[] { "desactivado", "token", "rol" })
                    {
                        ahora = inicio;
                        SesionOperador.Iniciar(Admin(1, inicio, 1), inicio);
                        Autorizacion.ConfigurarValidadorOperador(id => Cuenta(id, caso == "rol" ? RolOperador.Recepcion : RolOperador.Admin, caso != "desactivado", inicio));
                        SesionOperador.VerificadorVigenciaSesionServidor = t => caso != "token";
                        ahora = inicio.AddMinutes(5);
                        bool rechazada = false;
                        try { Autorizacion.ValidarSinRenovar(PermisoOperacion.VerReportesIngresos, "Prueba"); }
                        catch (AutorizacionException) { rechazada = true; }
                        Igual(true, rechazada, caso + ": rechazada");
                        Igual(caso == "rol" ? RolOperador.Recepcion : null, SesionOperador.Actual == null ? null : SesionOperador.Actual.Rol, caso + ": sesión");
                        Igual(caso == "desactivado" ? SesionOperador.MotivoFinCuentaDesactivada : caso == "token" ? SesionOperador.MotivoFinServidor : null, SesionOperador.UltimoMotivoCierre, caso + ": motivo");
                    }
                }
                finally
                {
                    SesionOperador.VerificadorVigenciaSesionServidor = null;
                    SesionOperador.Cerrar();
                    SesionOperador.RestablecerRelojPorDefecto();
                    Autorizacion.RestablecerValidadorPorDefecto();
                }
            });

            return resultados;
        }

        private static OperadorAutenticado Admin(long id, DateTime inicio, byte token)
        {
            return new OperadorAutenticado(id, "operador" + id, "Operador " + id, RolOperador.Admin, inicio, false, Enumerable.Repeat(token, 32).ToArray());
        }

        private static OperadorResumen Cuenta(long id, string rol, bool activo, DateTime inicio)
        {
            return new OperadorResumen(id, "operador" + id, "Operador " + id, rol, activo, false, inicio);
        }

        public static List<VencimientosResultado> EjecutarPruebasSqlEnVivo(string cs)
        {
            List<VencimientosResultado> resultados = new List<VencimientosResultado>();
            DateTime hoy = DateTime.Today;
            DateTime relojUtc = DateTime.UtcNow;

            long idOperador = Escalar(cs, "INSERT INTO dbo.Operadores (usuario, nombreCompleto, rol, claveHash, claveSal) OUTPUT INSERTED.id VALUES (N'recep.sql.venc', N'Recepcion Vencimientos', N'recepcion', N'HASH_VENC_TEST', N'SAL_VENC_TEST');");
            long idMensual = Escalar(cs, "INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) OUTPUT INSERTED.id VALUES (N'Plan Mensual', 1, 349.50, N'Meses');");
            long idCorto = Escalar(cs, "INSERT INTO dbo.Membresias (nombre, duracion, precio, unidadDuracion) OUTPUT INSERTED.id VALUES (N'Plan Tres Dias', 3, 90, N'Días');");
            Sembrar(cs, "Vencido Ayer", hoy.AddDays(-30), hoy.AddDays(-1), idMensual);
            Sembrar(cs, "Vence Hoy", hoy.AddDays(-30), hoy, idMensual);
            Sembrar(cs, "Vence Dia 1", hoy.AddDays(-30), hoy.AddDays(1), idMensual);
            Sembrar(cs, "Vence Dia 5", hoy.AddDays(-30), hoy.AddDays(5).AddHours(23).AddMinutes(59), idMensual);
            Sembrar(cs, "Vence Dia 6", hoy.AddDays(-30), hoy.AddDays(6), idMensual);
            Sembrar(cs, "Sin Plan", hoy.AddDays(-30), hoy.AddDays(2), null);
            Sembrar(cs, "Inicia Manana", hoy.AddDays(1), hoy.AddDays(4), idMensual);

            Autorizacion.ConfigurarValidadorOperador(id => new OperadorResumen(id, "recep.sql.venc", "Recepcion Vencimientos", RolOperador.Recepcion, true, false, relojUtc));
            SesionOperador.ConfigurarRelojUtc(() => relojUtc);
            try
            {
                byte[] token = new Operadores_conexion(cs).AbrirSesionServidor("recep.sql.venc", "HASH_VENC_TEST");
                OperadorAutenticado operador = new OperadorAutenticado(idOperador, "recep.sql.venc", "Recepcion Vencimientos", RolOperador.Recepcion, relojUtc, false, token);
                using (SesionOperador.UsarContextoTemporal(operador, relojUtc))
                {
                    // Puesto A muestra la lista; puesto B cobra con otra conexión.
                    Miembro_Conexion puestoA = new Miembro_Conexion(cs);
                    Miembro_Conexion puestoB = new Miembro_Conexion(new SqlConnectionStringBuilder(cs) { ApplicationName = "PuestoB" }.ConnectionString);

                    Ejecutar(resultados, "SQL: la lista va de hoy al día 5 inclusive, por fecha, sin vencidos, sin plan ni inicio futuro", () =>
                    {
                        ConDias("5", () => Igual("Vence Hoy=Vence hoy|Vence Dia 1=Quedan 1 día|Vence Dia 5=Quedan 5 días", Listar(puestoA, hoy, true), "carga"));
                        ConDias("5", () => Igual("Vence Hoy=Vence hoy|Vence Dia 1=Quedan 1 día|Vence Dia 5=Quedan 5 días", Listar(puestoA, hoy, false), "refresco automático"));
                    });

                    Ejecutar(resultados, "SQL: cambiar DiasVencePronto cambia la lista", () =>
                    {
                        ConDias("1", () => Igual("Vence Hoy=Vence hoy|Vence Dia 1=Quedan 1 día", Listar(puestoA, hoy, false), "1 día"));
                        ConDias("6", () => Igual("Vence Hoy=Vence hoy|Vence Dia 1=Quedan 1 día|Vence Dia 5=Quedan 5 días|Vence Dia 6=Quedan 6 días", Listar(puestoA, hoy, false), "6 días"));
                    });

                    Ejecutar(resultados, "SQL: al renovar en otro puesto el socio sale de la lista en el siguiente refresco", () =>
                    {
                        Cobrar(puestoB, cs, "Vence Hoy", idMensual);
                        ConDias("5", () => Igual("Vence Dia 1=Quedan 1 día|Vence Dia 5=Quedan 5 días", Listar(puestoA, hoy, false), "tras renovar"));
                    });

                    Ejecutar(resultados, "SQL: una renovación corta deja al socio en la lista con su nueva fecha", () =>
                    {
                        Cobrar(puestoB, cs, "Vence Dia 1", idCorto);
                        ConDias("5", () => Igual("Vence Dia 1=Quedan 4 días|Vence Dia 5=Quedan 5 días", Listar(puestoA, hoy, false), "tras renovar 3 días"));
                    });
                }
            }
            finally
            {
                SesionOperador.Cerrar();
                SesionOperador.RestablecerRelojPorDefecto();
                Autorizacion.RestablecerValidadorPorDefecto();
            }

            return resultados;
        }

        private static string Listar(Miembro_Conexion conexion, DateTime hoy, bool renovarSesion)
        {
            DataTable tabla = conexion.ObtenerSociosPorVencer(hoy, 0, VigenciaVista.DiasVencePronto, renovarSesion);
            return string.Join("|", ListaPorVencer.Construir(tabla, hoy).Select(s => s.Nombre + "=" + s.EstadoTexto));
        }

        private static void Cobrar(Miembro_Conexion caja, string cs, string nombre, long idPlan)
        {
            long id = Escalar(cs, "SELECT id FROM dbo.Miembros WHERE nombre = @P0;", nombre);
            ResumenCobro resumen = caja.PrepararResumenCobro(id, idPlan, DateTime.Now);
            ResultadoRegistroPago pago = caja.RegistrarPagoIdempotente(SolicitudCobro.CrearConfirmada(resumen, "Efectivo", CobroReferencia.GenerarNueva()));
            if (!pago.Exitoso) throw new Exception("No se pudo cobrar a " + nombre + ": " + pago.MotivoFallo);
        }

        private static void Sembrar(string cs, string nombre, DateTime inicio, DateTime fin, long? idPlan)
        {
            Escalar(cs, "INSERT INTO dbo.Miembros (nombre, fechaRegistro, fechaInicio, fechaFin, idMembresia) VALUES (@P0, @P1, @P1, @P2, @P3); SELECT CAST(SCOPE_IDENTITY() AS BIGINT);",
                nombre, inicio, fin, (object)idPlan ?? DBNull.Value);
        }

        private static long Escalar(string cs, string sql, params object[] valores)
        {
            using (SqlConnection conn = new SqlConnection(cs))
            using (SqlCommand cmd = new SqlCommand(sql, conn))
            {
                for (int i = 0; i < valores.Length; i++)
                    cmd.Parameters.AddWithValue("@P" + i.ToString(CultureInfo.InvariantCulture), valores[i]);
                conn.Open();
                return Convert.ToInt64(cmd.ExecuteScalar(), CultureInfo.InvariantCulture);
            }
        }

        private static DataTable Tabla(DateTime hoy, params int[] dias)
        {
            DataTable t = new DataTable();
            t.Columns.Add("id", typeof(long));
            t.Columns.Add("nombre", typeof(string));
            t.Columns.Add("fechaInicio", typeof(DateTime));
            t.Columns.Add("fechaFin", typeof(DateTime));
            t.Columns.Add("idMembresia", typeof(long));
            t.Columns.Add("NombreMembresia", typeof(string));
            t.Columns.Add("PrecioMembresia", typeof(decimal));
            for (int i = 0; i < dias.Length; i++)
                t.Rows.Add((long)i + 1, "Socio " + i, DBNull.Value, hoy.AddDays(dias[i]), 1L, "Mensual", 349.50m);
            return t;
        }

        private static string Clave(DateTime hoy, int dias)
        {
            return VigenciaVista.Evaluar(hoy.AddDays(-30), hoy.AddDays(dias), hoy).Clave;
        }

        private static void ConDias(string valor, Action accion)
        {
            string previo = ConfigurationManager.AppSettings[VigenciaVista.ClaveConfigDiasVencePronto];
            ConfigurationManager.AppSettings.Set(VigenciaVista.ClaveConfigDiasVencePronto, valor);
            try { accion(); }
            finally { ConfigurationManager.AppSettings.Set(VigenciaVista.ClaveConfigDiasVencePronto, previo); }
        }

        private static void Igual<T>(T esperado, T obtenido, string contexto)
        {
            if (!EqualityComparer<T>.Default.Equals(esperado, obtenido))
                throw new Exception(contexto + ": esperado '" + esperado + "', obtenido '" + obtenido + "'.");
        }

        private static void Ejecutar(List<VencimientosResultado> resultados, string nombre, Action accion)
        {
            try
            {
                accion();
                resultados.Add(new VencimientosResultado { Nombre = nombre, Exito = true, Detalle = "OK" });
            }
            catch (Exception ex)
            {
                resultados.Add(new VencimientosResultado { Nombre = nombre, Exito = false, Detalle = ex.GetType().Name + ": " + ex.Message });
            }
        }
    }
}
'@

    $runnerType = $null
    $cscExe = Find-RoslynCsc
    if (-not $cscExe) {
        Assert-Check "Compilación en fresco con Roslyn csc.exe" $false "No se encontró csc.exe en Visual Studio/BuildTools ni en PATH"
    } else {
        $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("VencimientosTests_" + [System.Guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
        try {
            $harnessPath = Join-Path $tempDir "VencimientosHarness.cs"
            $tempDll = Join-Path $tempDir "VencimientosTests.dll"
            [System.IO.File]::WriteAllText($harnessPath, $harnessCode, (New-Object System.Text.UTF8Encoding($false)))

            $coreDir = Join-Path $RepoRoot "Gym_System.Core\Gym_System.Core"
            $sourceFiles = @(Get-ChildItem -LiteralPath $coreDir -Filter "*.cs" -File | ForEach-Object { $_.FullName }) +
                @(Get-ChildItem -LiteralPath (Join-Path $coreDir "Seguridad") -Filter "*.cs" -File | ForEach-Object { $_.FullName }) +
                @(
                    (Join-Path $RepoRoot "Sistema_Gimnasio\VigenciaVista.cs"),
                    (Join-Path $RepoRoot "Sistema_Gimnasio\ListaPorVencer.cs"),
                    $harnessPath
                )
            $cscArgs = @("/nologo", "/target:library", "/langversion:7.3", "/out:$tempDll", "/r:System.dll", "/r:System.Data.dll", "/r:System.Configuration.dll", "/r:System.Xml.dll", "/r:System.Core.dll") + $sourceFiles
            $compileOut = & $cscExe @cscArgs 2>&1
            $compilado = ($LASTEXITCODE -eq 0) -and (Test-Path -LiteralPath $tempDll)
            Assert-Check "Compilación en fresco de Core + VigenciaVista + ListaPorVencer" $compilado $(if ($compilado) { "Compilado con $cscExe" } else { "Error compilando: $($compileOut -join '; ')" })
            if ($compilado) {
                $runnerType = [System.Reflection.Assembly]::Load([System.IO.File]::ReadAllBytes($tempDll)).GetType("Gym_System.Tests.VencimientosSuiteRunner")
            }
        } finally {
            Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    if ($null -ne $runnerType) {
        foreach ($r in $runnerType.GetMethod("EjecutarPruebasEnMemoria").Invoke($null, $null)) {
            Assert-Check $r.Nombre ([bool]$r.Exito) $r.Detalle
        }
    }

    # ---------------------------------------------------------
    # Sección 3: consulta y renovación reales contra una base aislada
    # ---------------------------------------------------------
    Write-Host "`n--- Sección 3: SQL Server en vivo ---" -ForegroundColor Yellow

    if ([string]::IsNullOrWhiteSpace($SqlServerInstance)) {
        if ($RequireSql) {
            Assert-Check "Parámetro -SqlServerInstance requerido" $false "Se indicó -RequireSql sin -SqlServerInstance."
        } else {
            Write-Host "[SKIP] Pruebas SQL en vivo omitidas (no se indicó -SqlServerInstance)." -ForegroundColor DarkYellow
        }
    } elseif ($null -ne $runnerType) {
        $testDbName = "SistemaGimnasio_TestVenc_" + [System.Guid]::NewGuid().ToString("N").Substring(0, 8)
        $builder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
        $builder["Data Source"] = $SqlServerInstance
        $builder["Initial Catalog"] = "master"
        $builder["Integrated Security"] = $true
        $builder["Connect Timeout"] = 15
        $builder["TrustServerCertificate"] = $true
        $masterCs = $builder.ConnectionString
        $builder["Initial Catalog"] = $testDbName
        $testCs = $builder.ConnectionString

        $masterConn = New-Object System.Data.SqlClient.SqlConnection($masterCs)
        $masterConn.Open()
        try {
            Invoke-SqlBatches -Connection $masterConn -SqlScript "CREATE DATABASE [$testDbName];"

            $schema = Get-Content -LiteralPath (Join-Path $RepoRoot "database\SistemaGimnasio.sql") -Raw -Encoding UTF8
            $schema = [regex]::Replace($schema, '(?im)^\s*USE\s+master\s*;.*$', '')
            $schema = [regex]::Replace($schema, '(?is)IF\s+DB_ID\s*\(\s*''SistemaGimnasio''\s*\)\s*IS\s*NULL\s*BEGIN\s*CREATE\s+DATABASE\s+SistemaGimnasio;\s*END', '')
            $schema = [regex]::Replace($schema, '(?im)^\s*USE\s+SistemaGimnasio\s*;', "USE [$testDbName];")
            $testConn = New-Object System.Data.SqlClient.SqlConnection($testCs)
            $testConn.Open()
            try {
                Invoke-SqlBatches -Connection $testConn -SqlScript $schema
            } finally {
                $testConn.Dispose()
            }

            $sqlResults = @($runnerType.GetMethod("EjecutarPruebasSqlEnVivo").Invoke($null, @([string]$testCs)))
            foreach ($r in $sqlResults) {
                Assert-Check $r.Nombre ([bool]$r.Exito) $r.Detalle
            }
        } finally {
            [System.Data.SqlClient.SqlConnection]::ClearAllPools()
            Invoke-SqlBatches -Connection $masterConn -SqlScript "IF DB_ID(N'$testDbName') IS NOT NULL BEGIN ALTER DATABASE [$testDbName] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$testDbName]; END;"
            $masterConn.Dispose()
        }
    }
} catch {
    Assert-Check "Excepción no controlada en test-vencimientos.ps1" $false "$($_.Exception.GetType().FullName): $($_.Exception.Message)"
}

Write-Host "`n=================================================================" -ForegroundColor Cyan
Write-Host " Comprobaciones ejecutadas: $($script:totalChecks) (Pasaron: $($script:passedChecks), Fallaron: $($script:failedChecks))" -ForegroundColor Cyan
Write-Host "=================================================================" -ForegroundColor Cyan
if ($script:totalChecks -eq 0 -or $script:failedChecks -gt 0) { exit 1 }
exit 0
