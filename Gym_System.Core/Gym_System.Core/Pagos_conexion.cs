using System;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.Configuration;
using System.Data;
using System.Data.SqlClient;
using System.Globalization;

namespace Gym_System.Core
{
    /// <summary>
    /// Reglas únicas de calendario y ventanas semiabiertas [Inicio, FinExclusivo)
    /// para cuadrar tarjetas del tablero, gráficos y reportes de detalle.
    /// Convenciones vigentes (confirmación operativa con el gimnasio):
    /// - Inicio de semana: Lunes (semana Lunes-Domingo de 7 días completos).
    /// - Zona horaria: hora local del puesto/servidor del gimnasio (DATETIME local sin offset).
    /// - Fin de día: día calendario inclusivo representado como rango semiabierto
    ///   [00:00:00.000 del día inicial, 00:00:00.000 del día siguiente).
    /// </summary>
    public static class ReportesPeriodoCalculador
    {
        public const DayOfWeek PrimerDiaSemana = DayOfWeek.Monday;

        public static readonly string[] NombresDiasSemana = new[]
        {
            "Lunes",
            "Martes",
            "Miércoles",
            "Jueves",
            "Viernes",
            "Sábado",
            "Domingo"
        };

        private static readonly CultureInfo CulturaEsMx = CultureInfo.GetCultureInfo("es-MX");

        public static (DateTime Inicio, DateTime FinExclusivo) CalcularRangoDia(DateTime fechaReferencia)
        {
            DateTime inicio = fechaReferencia.Date;
            return (inicio, inicio.AddDays(1));
        }

        public static (DateTime Inicio, DateTime FinInclusivo, DateTime FinExclusivo) CalcularRangoFechaInclusivo(DateTime fechaInicio, DateTime fechaFin)
        {
            DateTime inicio = fechaInicio.Date;
            DateTime finInclusivo = fechaFin.Date;
            DateTime finExclusivo = finInclusivo.AddDays(1);
            return (inicio, finInclusivo, finExclusivo);
        }

        public static (DateTime Lunes, DateTime Domingo, DateTime FinExclusivo) CalcularSemanaLunesADomingo(DateTime fechaReferencia)
        {
            DateTime fecha = fechaReferencia.Date;
            int delta = ((int)fecha.DayOfWeek == 0) ? -6 : (1 - (int)fecha.DayOfWeek);
            DateTime lunes = fecha.AddDays(delta);
            DateTime domingo = lunes.AddDays(6);
            DateTime finExclusivo = lunes.AddDays(7);
            return (lunes, domingo, finExclusivo);
        }

        public static (DateTime InicioMes, DateTime UltimoDiaMes, DateTime FinExclusivo) CalcularRangoMes(DateTime fechaReferencia)
        {
            DateTime inicioMes = new DateTime(fechaReferencia.Year, fechaReferencia.Month, 1);
            DateTime finExclusivo = inicioMes.AddMonths(1);
            DateTime ultimoDiaMes = finExclusivo.AddDays(-1);
            return (inicioMes, ultimoDiaMes, finExclusivo);
        }

        public static List<(DateTime LunesSemana, DateTime InicioVisible, DateTime FinVisible, string Etiqueta)> CalcularSemanasDelMes(DateTime fechaReferencia)
        {
            var resultado = new List<(DateTime, DateTime, DateTime, string)>();
            var rangoMes = CalcularRangoMes(fechaReferencia);
            DateTime lunesActual = CalcularSemanaLunesADomingo(rangoMes.InicioMes).Lunes;
            int numeroSemana = 1;

            while (lunesActual < rangoMes.FinExclusivo)
            {
                DateTime inicioVisible = lunesActual < rangoMes.InicioMes ? rangoMes.InicioMes : lunesActual;
                DateTime domingoActual = lunesActual.AddDays(6);
                DateTime finVisible = domingoActual > rangoMes.UltimoDiaMes ? rangoMes.UltimoDiaMes : domingoActual;

                string inicioTexto = inicioVisible.ToString("dd MMM", CulturaEsMx);
                string finTexto = finVisible.ToString("dd MMM", CulturaEsMx);
                string etiqueta = $"Semana {numeroSemana} ({inicioTexto} - {finTexto})";

                resultado.Add((lunesActual, inicioVisible, finVisible, etiqueta));
                lunesActual = lunesActual.AddDays(7);
                numeroSemana++;
            }

            return resultado;
        }

        public static string ObtenerNombreDiaSemana(DateTime fecha)
        {
            int indice = ((int)fecha.DayOfWeek == 0) ? 6 : ((int)fecha.DayOfWeek - 1);
            return NombresDiasSemana[indice];
        }

        public static decimal[] ProyectarMontosSemanaActual(IEnumerable<(string Dia, decimal Total)> datos)
        {
            var totales = new Dictionary<string, decimal>(StringComparer.OrdinalIgnoreCase);

            if (datos != null)
            {
                foreach (var item in datos)
                {
                    if (string.IsNullOrWhiteSpace(item.Dia))
                    {
                        continue;
                    }

                    string clave = item.Dia.Trim();
                    if (totales.ContainsKey(clave))
                    {
                        totales[clave] += item.Total;
                    }
                    else
                    {
                        totales[clave] = item.Total;
                    }
                }
            }

            var montos = new decimal[NombresDiasSemana.Length];
            for (int i = 0; i < NombresDiasSemana.Length; i++)
            {
                string dia = NombresDiasSemana[i];
                montos[i] = totales.ContainsKey(dia) ? totales[dia] : 0m;
            }

            return montos;
        }
    }

    public class Pagos_conexion
    {
        private readonly string connectionString;

        public Pagos_conexion()
        {
            ConnectionStringSettings settings = ConfigurationManager.ConnectionStrings["GymDbConnection"];
            if (settings == null || string.IsNullOrWhiteSpace(settings.ConnectionString))
            {
                throw new InvalidOperationException("No se encontró la cadena de conexión 'GymDbConnection' en la configuración.");
            }

            ValidadorConexionSql.ExigirCifradoSiEsRed(settings.ConnectionString);
            connectionString = settings.ConnectionString;
        }

        /// <summary>
        /// Constructor con cadena de conexión explícita (seam para pruebas contra SQL Server aislado).
        /// </summary>
        public Pagos_conexion(string customConnectionString)
        {
            if (string.IsNullOrWhiteSpace(customConnectionString))
            {
                throw new ArgumentException("La cadena de conexión no puede estar vacía.", nameof(customConnectionString));
            }

            ValidadorConexionSql.ExigirCifradoSiEsRed(customConnectionString);
            connectionString = customConnectionString;
        }

        /// <summary>
        /// En false, las consultas validan sesión y permiso sin contar como actividad del operador: para cargas en segundo
        /// plano y refrescos automáticos, que no deben alargar la sesión.
        /// </summary>
        public bool RenovarSesion { get; set; } = true;

        /// <summary>Con <see cref="RenovarSesion"/> en false, sesión que pidió las consultas: en otra, se rechazan.</summary>
        public long? SesionEsperada { get; set; }

        private void ExigirReportes(string contexto)
        {
            if (RenovarSesion)
            {
                Autorizacion.Exigir(PermisoOperacion.VerReportesIngresos, contexto);
            }
            else
            {
                Autorizacion.ValidarSinRenovar(PermisoOperacion.VerReportesIngresos, contexto, SesionEsperada);
            }
        }

        // Ingresos de Inicio y Pagos: dbo.vw_Ingresos (migración 016: membresías, visitas, productos y ventas canceladas, que
        // restan el día en que se cancelan). En una base sin la 016, pagos y visitas como hasta ahora. Se decide en el servidor
        // en cada consulta: actualizar la base no exige reiniciar los puestos.
        private const string IngresosSinVentas =
            "(SELECT N'MEMBRESIA' AS Origen, p.id AS OrigenId, p.Fecha AS Fecha, p.Monto AS Importe FROM dbo.Pagos AS p " +
            "UNION ALL SELECT N'VISITA', v.id, v.fecha, v.precio FROM dbo.Visitas AS v)";

        internal static string ConIngresos(string consulta)
        {
            return "IF OBJECT_ID(N'dbo.vw_Ingresos', N'V') IS NOT NULL\nBEGIN\n" + consulta.Replace("{Ingresos}", "dbo.vw_Ingresos") +
                "\nEND\nELSE\nBEGIN\n" + consulta.Replace("{Ingresos}", IngresosSinVentas) + "\nEND";
        }

        /// <summary>
        /// Con la 016, <paramref name="marca"/> se sustituye por <paramref name="conVentas"/>; sin ella, por nada. Para consultas
        /// que no pasan por dbo.vw_Ingresos porque necesitan los nombres (movimientos recientes).
        /// </summary>
        internal static string ConVentas(string consulta, string marca, string conVentas)
        {
            return "IF OBJECT_ID(N'dbo.vw_Ingresos', N'V') IS NOT NULL\nBEGIN\n" + consulta.Replace(marca, conVentas) +
                "\nEND\nELSE\nBEGIN\n" + consulta.Replace(marca, string.Empty) + "\nEND";
        }

        /// <summary>
        /// Con la 020 (dbo.PagosDevoluciones), <paramref name="marca"/> se sustituye por <paramref name="conDevoluciones"/>; sin ella, por nada.
        /// </summary>
        internal static string ConDevoluciones(string consulta, string marca, string conDevoluciones)
        {
            return "IF OBJECT_ID(N'dbo.PagosDevoluciones', N'U') IS NOT NULL\nBEGIN\n" + consulta.Replace(marca, conDevoluciones) +
                "\nEND\nELSE\nBEGIN\n" + consulta.Replace(marca, string.Empty) + "\nEND";
        }

        private const string MovimientosDevolucionesMembresia = @"
                        UNION ALL
                        SELECT
                            CAST(0 AS BIT),
                            CAST(0 AS BIT),
                            N'Membresía devuelta',
                            COALESCE(NULLIF(LTRIM(RTRIM(p.NombreSocioHistorico)), N''), NULLIF(LTRIM(RTRIM(mi.nombre)), N''), N'Socio desconocido')
                                + N' · ' + COALESCE(p.NombrePlanHistorico, me.nombre, N'Sin Membresía'),
                            -d.Importe,
                            d.FechaHora,
                            d.id
                        FROM dbo.PagosDevoluciones d
                        INNER JOIN dbo.Pagos p ON p.id = d.PagoId
                        LEFT JOIN dbo.Miembros mi ON p.IdMiembro = mi.id
                        LEFT JOIN dbo.Membresias me ON p.IdMembresia = me.id";

        // Ventas de productos y cancelaciones para los movimientos recientes: la cancelación aparece aparte, en negativo, cuando se hace.
        private const string MovimientosProductos = @"
                        UNION ALL
                        SELECT
                            CAST(0 AS BIT),
                            CAST(1 AS BIT),
                            (SELECT TOP (1) d.NombreHistorico + CASE WHEN d.Cantidad > 1 THEN N' ×' + CAST(d.Cantidad AS NVARCHAR(10)) ELSE N'' END
                             FROM dbo.VentasDetalle d WHERE d.VentaId = s.id ORDER BY d.Renglon)
                              + CASE WHEN (SELECT COUNT(*) FROM dbo.VentasDetalle d WHERE d.VentaId = s.id) > 1
                                     THEN N' y ' + CAST((SELECT COUNT(*) FROM dbo.VentasDetalle d WHERE d.VentaId = s.id) - 1 AS NVARCHAR(10)) + N' más'
                                     ELSE N'' END,
                            N'Productos · ' + s.Folio,
                            s.Total,
                            s.FechaHora,
                            s.id
                        FROM dbo.Ventas s
                        UNION ALL
                        SELECT
                            CAST(0 AS BIT),
                            CAST(1 AS BIT),
                            N'Venta cancelada',
                            N'Productos · ' + s.Folio,
                            -s.Total,
                            c.FechaHora,
                            c.VentaId
                        FROM dbo.VentasCanceladas c
                        INNER JOIN dbo.Ventas s ON s.id = c.VentaId";

        private const string SumaIngresos = @"
                    SELECT CAST(ISNULL(SUM(CAST(i.Importe AS DECIMAL(18, 2))), 0) AS DECIMAL(18, 2)) AS Total
                    FROM {Ingresos} AS i";

        // 1. Reporte de membresías con socios activos.
        // Criterio contable: los planes activos siempre aparecen (incluso con 0 usuarios);
        // los planes retirados (activa = 0) solo aparecen si aún conservan socios activos
        // para no perder ingreso esperado vigente ni ensuciar el reporte con filas 0 / 0.00.
        public ObservableCollection<Pagos_agregar> ObtenerReporteMembresiasActivos()
        {
            ExigirReportes("Consultar reporte de membresías activas");

            var lista = new ObservableCollection<Pagos_agregar>();

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlCommand cmd = new SqlCommand(@"
                    SELECT
                        m.Id AS IdMembresia,
                        m.Nombre AS NombreMembresia,
                        m.Precio,
                        COUNT(DISTINCT u.Id) AS TotalUsuarios,
                        (m.Precio * COUNT(DISTINCT u.Id)) AS TotalEsperado
                    FROM Membresias m
                    LEFT JOIN Miembros u ON m.Id = u.IdMembresia AND u.Estado = 'Activo'
                    GROUP BY m.Id, m.Nombre, m.Precio, m.activa
                    HAVING m.activa = 1 OR COUNT(DISTINCT u.Id) > 0
                    ORDER BY m.activa DESC, m.Nombre ASC, m.Id ASC
                ", conn))
                using (SqlDataReader reader = cmd.ExecuteReader())
                {
                    while (reader.Read())
                    {
                        lista.Add(new Pagos_agregar
                        {
                            IdMembresia = Convert.ToInt64(reader["IdMembresia"]),
                            NombreMembresia = reader["NombreMembresia"].ToString(),
                            Precio = Convert.ToDecimal(reader["Precio"]),
                            TotalUsuarios = Convert.ToInt32(reader["TotalUsuarios"]),
                            TotalEsperado = Convert.ToDecimal(reader["TotalEsperado"]),
                        });
                    }
                }
            }

            return lista;
        }

        // 2. Total esperado de membresías activas (cuadra exactamente con ObtenerReporteMembresiasActivos)
        public decimal ObtenerTotalEsperadoPagado()
        {
            ExigirReportes("Consultar total esperado de membresías");

            decimal total = 0m;

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlCommand cmd = new SqlCommand(@"
                    SELECT CAST(ISNULL(SUM(TotalEsperado), 0) AS DECIMAL(18, 2)) AS Total
                    FROM (
                        SELECT
                            m.Precio * COUNT(DISTINCT u.Id) AS TotalEsperado
                        FROM Membresias m
                        LEFT JOIN Miembros u ON m.Id = u.IdMembresia AND u.Estado = 'Activo'
                        GROUP BY m.Id, m.Precio, m.activa
                        HAVING m.activa = 1 OR COUNT(DISTINCT u.Id) > 0
                    ) AS Totales
                ", conn))
                {
                    object result = cmd.ExecuteScalar();
                    if (result != null && result != DBNull.Value)
                    {
                        total = Convert.ToDecimal(result);
                    }
                }
            }

            return total;
        }

        // 3. Reporte histórico de pagos por membresía en rango de fechas inclusivo (incluye planes retirados y descuenta devoluciones de la 020)
        public ObservableCollection<Pagos_agregar> ReportePagosConNombreMembresia(DateTime fechaInicio, DateTime fechaFin)
        {
            ExigirReportes("Consultar reporte histórico de pagos");

            var lista = new ObservableCollection<Pagos_agregar>();
            var rango = ReportesPeriodoCalculador.CalcularRangoFechaInclusivo(fechaInicio, fechaFin);

            const string devolucionesReporte = @"
                        UNION ALL
                        SELECT p.IdMembresia, -d.Importe AS Monto, d.FechaHora AS Fecha, p.id, p.NombrePlanHistorico
                        FROM dbo.PagosDevoluciones d
                        INNER JOIN dbo.Pagos p ON p.id = d.PagoId
                        WHERE d.FechaHora >= @FechaInicio AND d.FechaHora < @FinExclusivo";

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlCommand cmd = new SqlCommand(ConDevoluciones(@"
                    WITH MovimientosPlan AS (
                        SELECT p.IdMembresia, p.Monto, p.Fecha, p.id, p.NombrePlanHistorico
                        FROM Pagos p
                        WHERE p.Fecha >= @FechaInicio AND p.Fecha < @FinExclusivo
                        {Devoluciones}
                    ),
                    UltimoNombreHistorico AS (
                        SELECT
                            p2.IdMembresia,
                            p2.NombrePlanHistorico,
                            ROW_NUMBER() OVER (PARTITION BY p2.IdMembresia ORDER BY p2.Fecha DESC, p2.id DESC) AS rn
                        FROM MovimientosPlan p2
                        WHERE p2.NombrePlanHistorico IS NOT NULL
                    )
                    SELECT
                        p.IdMembresia,
                        COALESCE(m.Nombre, u.NombrePlanHistorico, N'Sin Membresía') AS NombreMembresia,
                        ISNULL(SUM(p.Monto), 0) AS TotalMonto
                    FROM MovimientosPlan p
                    LEFT JOIN Membresias m ON p.IdMembresia = m.Id
                    LEFT JOIN UltimoNombreHistorico u ON u.IdMembresia = p.IdMembresia AND u.rn = 1
                    GROUP BY p.IdMembresia, m.Nombre, u.NombrePlanHistorico
                    ORDER BY COALESCE(m.Nombre, u.NombrePlanHistorico, N'Sin Membresía') ASC, p.IdMembresia ASC
                ", "{Devoluciones}", devolucionesReporte), conn))
                {
                    cmd.Parameters.Add("@FechaInicio", SqlDbType.DateTime).Value = rango.Inicio;
                    cmd.Parameters.Add("@FinExclusivo", SqlDbType.DateTime).Value = rango.FinExclusivo;

                    using (SqlDataReader reader = cmd.ExecuteReader())
                    {
                        while (reader.Read())
                        {
                            string nombre = reader["NombreMembresia"] != DBNull.Value ? reader["NombreMembresia"].ToString() : "Sin Membresía";
                            decimal monto = reader["TotalMonto"] != DBNull.Value ? Convert.ToDecimal(reader["TotalMonto"]) : 0m;

                            lista.Add(new Pagos_agregar
                            {
                                IdMembresia = reader.IsDBNull(0) ? (long?)null : Convert.ToInt64(reader["IdMembresia"]),
                                NombreMembresia = nombre,
                                NombreMembresia2 = nombre,
                                Monto = monto,
                                FechaInicio = rango.Inicio,
                                FechaFin = rango.FinInclusivo
                            });
                        }
                    }
                }
            }

            return lista;
        }

        // 4. Reporte de visitas en rango de fechas inclusivo
        public (decimal TotalVisitas, int TotalIds) ObtenerTotalesVisitasPorFecha(DateTime fechaInicio, DateTime fechaFin)
        {
            ExigirReportes("Consultar totales de visitas por fecha");

            decimal totalVisitas = 0m;
            int totalIds = 0;
            var rango = ReportesPeriodoCalculador.CalcularRangoFechaInclusivo(fechaInicio, fechaFin);

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlCommand cmd = new SqlCommand(@"
                    SELECT
                        ISNULL(SUM(v.Precio), 0) AS Total,
                        COUNT(*) AS TotalIds
                    FROM Visitas v
                    WHERE v.Fecha >= @FechaInicio AND v.Fecha < @FinExclusivo
                ", conn))
                {
                    cmd.Parameters.Add("@FechaInicio", SqlDbType.DateTime).Value = rango.Inicio;
                    cmd.Parameters.Add("@FinExclusivo", SqlDbType.DateTime).Value = rango.FinExclusivo;

                    using (SqlDataReader reader = cmd.ExecuteReader())
                    {
                        if (reader.Read())
                        {
                            totalVisitas = reader["Total"] != DBNull.Value ? Convert.ToDecimal(reader["Total"]) : 0m;
                            totalIds = reader["TotalIds"] != DBNull.Value ? Convert.ToInt32(reader["TotalIds"]) : 0;
                        }
                    }
                }
            }

            return (totalVisitas, totalIds);
        }

        // 4b. Ventas de productos en rango de fechas inclusivo: total neto (ventas menos las canceladas en el periodo), número de
        //     ventas y de cancelaciones. Sin la migración 016, todo en cero.
        public (decimal TotalProductos, int Ventas, int Canceladas) ObtenerTotalesProductosPorFecha(DateTime fechaInicio, DateTime fechaFin)
        {
            ExigirReportes("Consultar ventas de productos por fecha");

            var rango = ReportesPeriodoCalculador.CalcularRangoFechaInclusivo(fechaInicio, fechaFin);

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlCommand cmd = new SqlCommand(ConIngresos(@"
                    SELECT
                        CAST(ISNULL(SUM(CAST(i.Importe AS DECIMAL(18, 2))), 0) AS DECIMAL(18, 2)) AS Total,
                        COUNT(CASE WHEN i.Origen = N'PRODUCTO' THEN 1 END) AS Ventas,
                        COUNT(CASE WHEN i.Origen = N'PRODUCTO_CANCELADO' THEN 1 END) AS Canceladas
                    FROM {Ingresos} AS i
                    WHERE i.Origen IN (N'PRODUCTO', N'PRODUCTO_CANCELADO')
                      AND i.Fecha >= @FechaInicio AND i.Fecha < @FinExclusivo;"), conn))
                {
                    cmd.Parameters.Add("@FechaInicio", SqlDbType.DateTime).Value = rango.Inicio;
                    cmd.Parameters.Add("@FinExclusivo", SqlDbType.DateTime).Value = rango.FinExclusivo;

                    using (SqlDataReader reader = cmd.ExecuteReader())
                    {
                        if (reader.Read())
                        {
                            return (reader.GetDecimal(0), reader.GetInt32(1), reader.GetInt32(2));
                        }
                    }
                }
            }

            return (0m, 0, 0);
        }

        // 5. Reporte de ingresos por semana del mes actual (dbo.vw_Ingresos, anclado a Lunes, cuadra con ObtenerTotalMes)
        public ObservableCollection<(string Semana, decimal Total)> ObtenerPagosPorSemanaDelMesActual()
        {
            return ObtenerPagosPorSemanaDelMesActual(DateTime.Today);
        }

        public ObservableCollection<(string Semana, decimal Total)> ObtenerPagosPorSemanaDelMesActual(DateTime fechaReferencia)
        {
            ExigirReportes("Consultar ingresos semanales del mes");

            var lista = new ObservableCollection<(string, decimal)>();
            var rangoMes = ReportesPeriodoCalculador.CalcularRangoMes(fechaReferencia);
            var semanasDelMes = ReportesPeriodoCalculador.CalcularSemanasDelMes(fechaReferencia);
            var totalesPorLunes = new Dictionary<DateTime, decimal>();

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlCommand cmd = new SqlCommand(ConIngresos(@"
                    SELECT
                        LunesSemana,
                        ISNULL(SUM(Importe), 0) AS TotalMonto
                    FROM (
                        SELECT
                            DATEADD(DAY, -((DATEDIFF(DAY, '19000101', CONVERT(date, i.Fecha)) % 7 + 7) % 7), CONVERT(date, i.Fecha)) AS LunesSemana,
                            i.Importe
                        FROM {Ingresos} AS i
                        WHERE i.Fecha >= @FechaInicio AND i.Fecha < @FechaFinExclusivo
                    ) AS Movimientos
                    GROUP BY LunesSemana
                    ORDER BY LunesSemana;
                "), conn))
                {
                    cmd.Parameters.Add("@FechaInicio", SqlDbType.DateTime).Value = rangoMes.InicioMes;
                    cmd.Parameters.Add("@FechaFinExclusivo", SqlDbType.DateTime).Value = rangoMes.FinExclusivo;

                    using (SqlDataReader reader = cmd.ExecuteReader())
                    {
                        while (reader.Read())
                        {
                            DateTime lunesSemana = Convert.ToDateTime(reader["LunesSemana"]).Date;
                            decimal monto = reader["TotalMonto"] != DBNull.Value ? Convert.ToDecimal(reader["TotalMonto"]) : 0m;
                            totalesPorLunes[lunesSemana] = monto;
                        }
                    }
                }
            }

            foreach (var semana in semanasDelMes)
            {
                decimal totalSemana = totalesPorLunes.ContainsKey(semana.LunesSemana) ? totalesPorLunes[semana.LunesSemana] : 0m;
                lista.Add((semana.Etiqueta, totalSemana));
            }

            return lista;
        }

        // 6. Reporte diario de la semana actual (Lunes-Domingo, dbo.vw_Ingresos, cuadra con ObtenerTotalSemana)
        public ObservableCollection<(string Dia, decimal Total)> ObtenerPagosSemanaActual()
        {
            return ObtenerPagosSemanaActual(DateTime.Today);
        }

        public ObservableCollection<(string Dia, decimal Total)> ObtenerPagosSemanaActual(DateTime fechaReferencia)
        {
            ExigirReportes("Consultar ingresos diarios de la semana");

            var lista = new ObservableCollection<(string, decimal)>();
            var rangoSemana = ReportesPeriodoCalculador.CalcularSemanaLunesADomingo(fechaReferencia);
            var totalesPorDia = new Dictionary<DateTime, decimal>();

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlCommand cmd = new SqlCommand(ConIngresos(@"
                    SELECT
                        CONVERT(date, i.Fecha) AS FechaDia,
                        ISNULL(SUM(i.Importe), 0) AS TotalMonto
                    FROM {Ingresos} AS i
                    WHERE i.Fecha >= @Lunes AND i.Fecha < @FinExclusivo
                    GROUP BY CONVERT(date, i.Fecha)
                    ORDER BY FechaDia;
                "), conn))
                {
                    cmd.Parameters.Add("@Lunes", SqlDbType.DateTime).Value = rangoSemana.Lunes;
                    cmd.Parameters.Add("@FinExclusivo", SqlDbType.DateTime).Value = rangoSemana.FinExclusivo;

                    using (SqlDataReader reader = cmd.ExecuteReader())
                    {
                        while (reader.Read())
                        {
                            DateTime fechaDia = Convert.ToDateTime(reader["FechaDia"]).Date;
                            decimal monto = reader["TotalMonto"] != DBNull.Value ? Convert.ToDecimal(reader["TotalMonto"]) : 0m;
                            totalesPorDia[fechaDia] = monto;
                        }
                    }
                }
            }

            for (int i = 0; i < ReportesPeriodoCalculador.NombresDiasSemana.Length; i++)
            {
                DateTime diaFecha = rangoSemana.Lunes.AddDays(i);
                string nombreDia = ReportesPeriodoCalculador.NombresDiasSemana[i];
                decimal totalDia = totalesPorDia.ContainsKey(diaFecha) ? totalesPorDia[diaFecha] : 0m;
                lista.Add((nombreDia, totalDia));
            }

            return lista;
        }

        // 7. Obtener ingresos mensuales acumulados por año (dbo.vw_Ingresos, cuadra con ObtenerTotal)
        public ObservableCollection<(int Anio, int Mes, decimal Total)> ObtenerPagosPorMesDeCadaAnio()
        {
            ExigirReportes("Consultar ingresos mensuales por año");

            var lista = new ObservableCollection<(int, int, decimal)>();

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlCommand cmd = new SqlCommand(ConIngresos(@"
                    SELECT
                        YEAR(i.Fecha) AS Anio,
                        MONTH(i.Fecha) AS Mes,
                        ISNULL(SUM(i.Importe), 0) AS TotalGeneral
                    FROM {Ingresos} AS i
                    GROUP BY YEAR(i.Fecha), MONTH(i.Fecha)
                    ORDER BY Anio, Mes;
                "), conn))
                using (SqlDataReader reader = cmd.ExecuteReader())
                {
                    while (reader.Read())
                    {
                        int anio = Convert.ToInt32(reader["Anio"]);
                        int mes = Convert.ToInt32(reader["Mes"]);
                        decimal total = reader["TotalGeneral"] != DBNull.Value ? Convert.ToDecimal(reader["TotalGeneral"]) : 0m;
                        lista.Add((anio, mes, total));
                    }
                }
            }

            return lista;
        }

        // 8. Total histórico acumulado (dbo.vw_Ingresos, seguro ante tablas vacías y preserva escala DECIMAL(18, 2))
        public decimal ObtenerTotal()
        {
            ExigirReportes("Consultar total histórico de ingresos");

            decimal total = 0m;

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlCommand cmd = new SqlCommand(ConIngresos(SumaIngresos + ";"), conn))
                {
                    object result = cmd.ExecuteScalar();
                    if (result != null && result != DBNull.Value)
                    {
                        total = Convert.ToDecimal(result);
                    }
                }
            }

            return total;
        }

        // 9. Total de ingresos del día (dbo.vw_Ingresos, rango semiabierto [Inicio, FinExclusivo), preserva escala DECIMAL(18, 2))
        public decimal ObtenerTotalDias()
        {
            return ObtenerTotalDias(DateTime.Today);
        }

        public decimal ObtenerTotalDias(DateTime fechaReferencia)
        {
            ExigirReportes("Consultar ingresos del día");

            decimal total = 0m;
            var rangoDia = ReportesPeriodoCalculador.CalcularRangoDia(fechaReferencia);

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlCommand cmd = new SqlCommand(ConIngresos(SumaIngresos + " WHERE i.Fecha >= @FechaInicio AND i.Fecha < @FinExclusivo;"), conn))
                {
                    cmd.Parameters.Add("@FechaInicio", SqlDbType.DateTime).Value = rangoDia.Inicio;
                    cmd.Parameters.Add("@FinExclusivo", SqlDbType.DateTime).Value = rangoDia.FinExclusivo;

                    object result = cmd.ExecuteScalar();
                    if (result != null && result != DBNull.Value)
                    {
                        total = Convert.ToDecimal(result);
                    }
                }
            }

            return total;
        }

        // 10. Total de ingresos de la semana actual (Lunes-Domingo, mismo rango que ObtenerPagosSemanaActual, preserva escala DECIMAL(18, 2))
        public decimal ObtenerTotalSemana()
        {
            return ObtenerTotalSemana(DateTime.Today);
        }

        public decimal ObtenerTotalSemana(DateTime fechaReferencia)
        {
            ExigirReportes("Consultar ingresos de la semana");

            decimal total = 0m;
            var rangoSemana = ReportesPeriodoCalculador.CalcularSemanaLunesADomingo(fechaReferencia);

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlCommand cmd = new SqlCommand(ConIngresos(SumaIngresos + " WHERE i.Fecha >= @Lunes AND i.Fecha < @FinExclusivo;"), conn))
                {
                    cmd.Parameters.Add("@Lunes", SqlDbType.DateTime).Value = rangoSemana.Lunes;
                    cmd.Parameters.Add("@FinExclusivo", SqlDbType.DateTime).Value = rangoSemana.FinExclusivo;

                    object result = cmd.ExecuteScalar();
                    if (result != null && result != DBNull.Value)
                    {
                        total = Convert.ToDecimal(result);
                    }
                }
            }

            return total;
        }

        // 11. Total de ingresos del mes actual (dbo.vw_Ingresos, mismo rango que ObtenerPagosPorSemanaDelMesActual, preserva escala DECIMAL(18, 2))
        public decimal ObtenerTotalMes()
        {
            return ObtenerTotalMes(DateTime.Today);
        }

        public decimal ObtenerTotalMes(DateTime fechaReferencia)
        {
            ExigirReportes("Consultar ingresos del mes");

            decimal total = 0m;
            var rangoMes = ReportesPeriodoCalculador.CalcularRangoMes(fechaReferencia);

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlCommand cmd = new SqlCommand(ConIngresos(SumaIngresos + " WHERE i.Fecha >= @FechaInicio AND i.Fecha < @FechaFinExclusivo;"), conn))
                {
                    cmd.Parameters.Add("@FechaInicio", SqlDbType.DateTime).Value = rangoMes.InicioMes;
                    cmd.Parameters.Add("@FechaFinExclusivo", SqlDbType.DateTime).Value = rangoMes.FinExclusivo;

                    object result = cmd.ExecuteScalar();
                    if (result != null && result != DBNull.Value)
                    {
                        total = Convert.ToDecimal(result);
                    }
                }
            }

            return total;
        }

        // 12. Pagos Recientes (Top 10, conserva pagos de planes retirados e identifica vinculación conocida o desconocida)
        public List<PagoReciente> ObtenerPagosRecientes()
        {
            ExigirReportes("Consultar pagos recientes");

            List<PagoReciente> lista = new List<PagoReciente>();

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                string query = @"
                    SELECT TOP 10
                        p.id AS IdPago,
                        p.IdMiembro,
                        p.IdMembresia,
                        p.ReferenciaOperacion,
                        p.NombreSocioHistorico,
                        COALESCE(mi.nombre, p.NombreSocioHistorico, N'Socio desconocido') AS NombreMiembro,
                        COALESCE(p.NombrePlanHistorico, me.nombre, N'Sin Membresía') AS NombreMembresia,
                        p.Monto,
                        p.Fecha
                    FROM Pagos p
                    LEFT JOIN Miembros mi ON p.IdMiembro = mi.id
                    LEFT JOIN Membresias me ON p.IdMembresia = me.id
                    ORDER BY p.Fecha DESC, p.id DESC";

                using (SqlCommand cmd = new SqlCommand(query, conn))
                {
                    conn.Open();

                    using (SqlDataReader reader = cmd.ExecuteReader())
                    {
                        while (reader.Read())
                        {
                            lista.Add(new PagoReciente
                            {
                                IdPago = Convert.ToInt64(reader["IdPago"]),
                                IdMiembro = reader["IdMiembro"] != DBNull.Value ? (long?)Convert.ToInt64(reader["IdMiembro"]) : null,
                                IdMembresia = Convert.ToInt64(reader["IdMembresia"]),
                                ReferenciaOperacion = reader["ReferenciaOperacion"] != DBNull.Value ? reader["ReferenciaOperacion"].ToString() : null,
                                NombreSocioHistorico = reader["NombreSocioHistorico"] != DBNull.Value ? reader["NombreSocioHistorico"].ToString() : null,
                                NombreMiembro = reader["NombreMiembro"] != DBNull.Value ? reader["NombreMiembro"].ToString() : PagoReciente.NombreMiembroDesconocido,
                                NombreMembresia = reader["NombreMembresia"].ToString(),
                                Monto = Convert.ToDecimal(reader["Monto"]),
                                Fecha = Convert.ToDateTime(reader["Fecha"])
                            });
                        }
                    }
                }
            }

            return lista;
        }

        // 13. Total de ingresos (dbo.vw_Ingresos) en el rango de fechas inclusivo; sirve para comparar periodos.
        public decimal ObtenerTotalIngresosRango(DateTime fechaInicio, DateTime fechaFin)
        {
            ExigirReportes("Consultar ingresos de un rango de fechas");

            decimal total = 0m;
            var rango = ReportesPeriodoCalculador.CalcularRangoFechaInclusivo(fechaInicio, fechaFin);

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlCommand cmd = new SqlCommand(ConIngresos(SumaIngresos + " WHERE i.Fecha >= @FechaInicio AND i.Fecha < @FinExclusivo;"), conn))
                {
                    cmd.Parameters.Add("@FechaInicio", SqlDbType.DateTime).Value = rango.Inicio;
                    cmd.Parameters.Add("@FinExclusivo", SqlDbType.DateTime).Value = rango.FinExclusivo;

                    object result = cmd.ExecuteScalar();
                    if (result != null && result != DBNull.Value)
                    {
                        total = Convert.ToDecimal(result);
                    }
                }
            }

            return total;
        }

        // 14. Pagos de membresía del periodo con el nombre del socio (conserva planes retirados, socios eliminados y muestra devoluciones en negativo)
        public List<PagoPeriodo> ObtenerPagosDelPeriodo(DateTime fechaInicio, DateTime fechaFin)
        {
            ExigirReportes("Consultar pagos del periodo");

            List<PagoPeriodo> lista = new List<PagoPeriodo>();
            var rango = ReportesPeriodoCalculador.CalcularRangoFechaInclusivo(fechaInicio, fechaFin);

            const string devolucionesPeriodo = @"
                    UNION ALL
                    SELECT
                        p.id AS IdPago,
                        p.IdMembresia,
                        COALESCE(NULLIF(LTRIM(RTRIM(p.NombreSocioHistorico)), N''), NULLIF(LTRIM(RTRIM(mi.nombre)), N''), N'Socio desconocido') AS NombreSocio,
                        N'Devolución · ' + COALESCE(p.NombrePlanHistorico, me.nombre, N'Sin Membresía') AS NombreMembresia,
                        -d.Importe AS Monto,
                        d.FechaHora AS Fecha
                    FROM dbo.PagosDevoluciones d
                    INNER JOIN Pagos p ON p.id = d.PagoId
                    LEFT JOIN Miembros mi ON p.IdMiembro = mi.id
                    LEFT JOIN Membresias me ON p.IdMembresia = me.id
                    WHERE d.FechaHora >= @FechaInicio AND d.FechaHora < @FinExclusivo";

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlCommand cmd = new SqlCommand(ConDevoluciones(@"
                    SELECT IdPago, IdMembresia, NombreSocio, NombreMembresia, Monto, Fecha
                    FROM (
                        SELECT
                            p.id AS IdPago,
                            p.IdMembresia,
                            COALESCE(NULLIF(LTRIM(RTRIM(p.NombreSocioHistorico)), N''), NULLIF(LTRIM(RTRIM(mi.nombre)), N''), N'Socio desconocido') AS NombreSocio,
                            COALESCE(p.NombrePlanHistorico, me.nombre, N'Sin Membresía') AS NombreMembresia,
                            p.Monto,
                            p.Fecha
                        FROM Pagos p
                        LEFT JOIN Miembros mi ON p.IdMiembro = mi.id
                        LEFT JOIN Membresias me ON p.IdMembresia = me.id
                        WHERE p.Fecha >= @FechaInicio AND p.Fecha < @FinExclusivo
                        {Devoluciones}
                    ) AS Periodo
                    ORDER BY Fecha DESC, IdPago DESC
                ", "{Devoluciones}", devolucionesPeriodo), conn))
                {
                    cmd.Parameters.Add("@FechaInicio", SqlDbType.DateTime).Value = rango.Inicio;
                    cmd.Parameters.Add("@FinExclusivo", SqlDbType.DateTime).Value = rango.FinExclusivo;

                    using (SqlDataReader reader = cmd.ExecuteReader())
                    {
                        while (reader.Read())
                        {
                            lista.Add(new PagoPeriodo
                            {
                                IdPago = Convert.ToInt64(reader["IdPago"]),
                                IdMembresia = Convert.ToInt64(reader["IdMembresia"]),
                                NombreSocio = reader["NombreSocio"].ToString(),
                                NombreMembresia = reader["NombreMembresia"].ToString(),
                                Monto = Convert.ToDecimal(reader["Monto"]),
                                Fecha = Convert.ToDateTime(reader["Fecha"])
                            });
                        }
                    }
                }
            }

            return lista;
        }

        // 15. Movimientos recientes: pagos de membresía, visitas, ventas de productos y cancelaciones, del más reciente al más antiguo
        public List<ActividadReciente> ObtenerActividadReciente(int maximo)
        {
            ExigirReportes("Consultar movimientos recientes");

            List<ActividadReciente> lista = new List<ActividadReciente>();

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlCommand cmd = new SqlCommand(ConDevoluciones(ConVentas(@"
                    SELECT TOP (@Maximo) EsVisita, EsProducto, Titulo, Detalle, Monto, Fecha
                    FROM (
                        SELECT
                            CAST(0 AS BIT) AS EsVisita,
                            CAST(0 AS BIT) AS EsProducto,
                            COALESCE(NULLIF(LTRIM(RTRIM(p.NombreSocioHistorico)), N''), NULLIF(LTRIM(RTRIM(mi.nombre)), N''), N'Socio desconocido') AS Titulo,
                            COALESCE(p.NombrePlanHistorico, me.nombre, N'Sin Membresía') AS Detalle,
                            p.Monto AS Monto,
                            p.Fecha AS Fecha,
                            p.id AS Orden
                        FROM Pagos p
                        LEFT JOIN Miembros mi ON p.IdMiembro = mi.id
                        LEFT JOIN Membresias me ON p.IdMembresia = me.id
                        {Devoluciones}
                        UNION ALL
                        SELECT
                            CAST(1 AS BIT),
                            CAST(0 AS BIT),
                            v.nombre,
                            N'Pase de día',
                            v.precio,
                            v.fecha,
                            v.id
                        FROM Visitas v
                        {Productos}
                    ) AS Movimientos
                    ORDER BY Fecha DESC, Orden DESC
                ", "{Productos}", MovimientosProductos), "{Devoluciones}", MovimientosDevolucionesMembresia), conn))
                {
                    cmd.Parameters.Add("@Maximo", SqlDbType.Int).Value = Math.Max(1, maximo);

                    using (SqlDataReader reader = cmd.ExecuteReader())
                    {
                        while (reader.Read())
                        {
                            lista.Add(new ActividadReciente
                            {
                                EsVisita = Convert.ToBoolean(reader["EsVisita"]),
                                EsProducto = Convert.ToBoolean(reader["EsProducto"]),
                                Titulo = reader["Titulo"].ToString(),
                                Detalle = reader["Detalle"].ToString(),
                                Monto = Convert.ToDecimal(reader["Monto"]),
                                Fecha = Convert.ToDateTime(reader["Fecha"])
                            });
                        }
                    }
                }
            }

            return lista;
        }
    }
}
