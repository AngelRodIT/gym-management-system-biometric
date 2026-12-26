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

        // 3. Reporte histórico de pagos por membresía en rango de fechas inclusivo (incluye planes retirados)
        public ObservableCollection<Pagos_agregar> ReportePagosConNombreMembresia(DateTime fechaInicio, DateTime fechaFin)
        {
            ExigirReportes("Consultar reporte histórico de pagos");

            var lista = new ObservableCollection<Pagos_agregar>();
            var rango = ReportesPeriodoCalculador.CalcularRangoFechaInclusivo(fechaInicio, fechaFin);

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlCommand cmd = new SqlCommand(@"
                    WITH UltimoNombreHistorico AS (
                        SELECT
                            p2.IdMembresia,
                            p2.NombrePlanHistorico,
                            ROW_NUMBER() OVER (PARTITION BY p2.IdMembresia ORDER BY p2.Fecha DESC, p2.id DESC) AS rn
                        FROM Pagos p2
                        WHERE p2.Fecha >= @FechaInicio AND p2.Fecha < @FinExclusivo
                          AND p2.NombrePlanHistorico IS NOT NULL
                    )
                    SELECT
                        p.IdMembresia,
                        COALESCE(m.Nombre, u.NombrePlanHistorico, N'Sin Membresía') AS NombreMembresia,
                        ISNULL(SUM(p.Monto), 0) AS TotalMonto
                    FROM Pagos p
                    LEFT JOIN Membresias m ON p.IdMembresia = m.Id
                    LEFT JOIN UltimoNombreHistorico u ON u.IdMembresia = p.IdMembresia AND u.rn = 1
                    WHERE p.Fecha >= @FechaInicio AND p.Fecha < @FinExclusivo
                    GROUP BY p.IdMembresia, m.Nombre, u.NombrePlanHistorico
                    ORDER BY COALESCE(m.Nombre, u.NombrePlanHistorico, N'Sin Membresía') ASC, p.IdMembresia ASC
                ", conn))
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

        // 5. Reporte de ingresos por semana del mes actual (Pagos + Visitas, anclado a Lunes, cuadra con ObtenerTotalMes)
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
                using (SqlCommand cmd = new SqlCommand(@"
                    WITH Movimientos AS (
                        SELECT
                            DATEADD(DAY, -((DATEDIFF(DAY, '19000101', CONVERT(date, p.Fecha)) % 7 + 7) % 7), CONVERT(date, p.Fecha)) AS LunesSemana,
                            p.Monto AS Importe
                        FROM Pagos p
                        WHERE p.Fecha >= @FechaInicio AND p.Fecha < @FechaFinExclusivo

                        UNION ALL

                        SELECT
                            DATEADD(DAY, -((DATEDIFF(DAY, '19000101', CONVERT(date, v.Fecha)) % 7 + 7) % 7), CONVERT(date, v.Fecha)) AS LunesSemana,
                            v.Precio AS Importe
                        FROM Visitas v
                        WHERE v.Fecha >= @FechaInicio AND v.Fecha < @FechaFinExclusivo
                    )
                    SELECT
                        LunesSemana,
                        ISNULL(SUM(Importe), 0) AS TotalMonto
                    FROM Movimientos
                    GROUP BY LunesSemana
                    ORDER BY LunesSemana;
                ", conn))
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

        // 6. Reporte diario de la semana actual (Lunes-Domingo, Pagos + Visitas, cuadra con ObtenerTotalSemana)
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
                using (SqlCommand cmd = new SqlCommand(@"
                    WITH Movimientos AS (
                        SELECT
                            CONVERT(date, Fecha) AS FechaDia,
                            Monto AS Importe
                        FROM Pagos
                        WHERE Fecha >= @Lunes AND Fecha < @FinExclusivo

                        UNION ALL

                        SELECT
                            CONVERT(date, Fecha) AS FechaDia,
                            Precio AS Importe
                        FROM Visitas
                        WHERE Fecha >= @Lunes AND Fecha < @FinExclusivo
                    )
                    SELECT
                        FechaDia,
                        ISNULL(SUM(Importe), 0) AS TotalMonto
                    FROM Movimientos
                    GROUP BY FechaDia
                    ORDER BY FechaDia;
                ", conn))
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

        // 7. Obtener ingresos mensuales acumulados por año (Pagos + Visitas, cuadra con ObtenerTotal)
        public ObservableCollection<(int Anio, int Mes, decimal Total)> ObtenerPagosPorMesDeCadaAnio()
        {
            ExigirReportes("Consultar ingresos mensuales por año");

            var lista = new ObservableCollection<(int, int, decimal)>();

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlCommand cmd = new SqlCommand(@"
                    WITH Movimientos AS (
                        SELECT
                            YEAR(Fecha) AS Anio,
                            MONTH(Fecha) AS Mes,
                            Monto AS Importe
                        FROM Pagos

                        UNION ALL

                        SELECT
                            YEAR(Fecha) AS Anio,
                            MONTH(Fecha) AS Mes,
                            Precio AS Importe
                        FROM Visitas
                    )
                    SELECT
                        Anio,
                        Mes,
                        ISNULL(SUM(Importe), 0) AS TotalGeneral
                    FROM Movimientos
                    GROUP BY Anio, Mes
                    ORDER BY Anio, Mes;
                ", conn))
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

        // 8. Total histórico acumulado (Pagos + Visitas, seguro ante tablas vacías y preserva escala DECIMAL(18, 2))
        public decimal ObtenerTotal()
        {
            ExigirReportes("Consultar total histórico de ingresos");

            decimal total = 0m;

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlCommand cmd = new SqlCommand(@"
                    SELECT
                        CAST(
                            CAST(ISNULL((SELECT SUM(Monto) FROM Pagos), 0) AS DECIMAL(18, 2)) +
                            CAST(ISNULL((SELECT SUM(Precio) FROM Visitas), 0) AS DECIMAL(18, 2))
                        AS DECIMAL(18, 2)) AS Total;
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

        // 9. Total de ingresos del día (Pagos + Visitas, rango semiabierto [Inicio, FinExclusivo), preserva escala DECIMAL(18, 2))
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
                using (SqlCommand cmd = new SqlCommand(@"
                    SELECT
                        CAST(
                            CAST(ISNULL((SELECT SUM(Monto) FROM Pagos WHERE Fecha >= @FechaInicio AND Fecha < @FinExclusivo), 0) AS DECIMAL(18, 2)) +
                            CAST(ISNULL((SELECT SUM(Precio) FROM Visitas WHERE Fecha >= @FechaInicio AND Fecha < @FinExclusivo), 0) AS DECIMAL(18, 2))
                        AS DECIMAL(18, 2)) AS Total;
                ", conn))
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
                using (SqlCommand cmd = new SqlCommand(@"
                    SELECT
                        CAST(
                            CAST(ISNULL((SELECT SUM(Monto) FROM Pagos WHERE Fecha >= @Lunes AND Fecha < @FinExclusivo), 0) AS DECIMAL(18, 2)) +
                            CAST(ISNULL((SELECT SUM(Precio) FROM Visitas WHERE Fecha >= @Lunes AND Fecha < @FinExclusivo), 0) AS DECIMAL(18, 2))
                        AS DECIMAL(18, 2)) AS Total;
                ", conn))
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

        // 11. Total de ingresos del mes actual (Pagos + Visitas, mismo rango que ObtenerPagosPorSemanaDelMesActual, preserva escala DECIMAL(18, 2))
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
                using (SqlCommand cmd = new SqlCommand(@"
                    SELECT
                        CAST(
                            CAST(ISNULL((SELECT SUM(Monto) FROM Pagos WHERE Fecha >= @FechaInicio AND Fecha < @FechaFinExclusivo), 0) AS DECIMAL(18, 2)) +
                            CAST(ISNULL((SELECT SUM(Precio) FROM Visitas WHERE Fecha >= @FechaInicio AND Fecha < @FechaFinExclusivo), 0) AS DECIMAL(18, 2))
                        AS DECIMAL(18, 2)) AS Total;
                ", conn))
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

        // 13. Total de ingresos (pagos + visitas) en el rango de fechas inclusivo; sirve para comparar periodos.
        public decimal ObtenerTotalIngresosRango(DateTime fechaInicio, DateTime fechaFin)
        {
            ExigirReportes("Consultar ingresos de un rango de fechas");

            decimal total = 0m;
            var rango = ReportesPeriodoCalculador.CalcularRangoFechaInclusivo(fechaInicio, fechaFin);

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlCommand cmd = new SqlCommand(@"
                    SELECT
                        CAST(
                            CAST(ISNULL((SELECT SUM(Monto) FROM Pagos WHERE Fecha >= @FechaInicio AND Fecha < @FinExclusivo), 0) AS DECIMAL(18, 2)) +
                            CAST(ISNULL((SELECT SUM(Precio) FROM Visitas WHERE Fecha >= @FechaInicio AND Fecha < @FinExclusivo), 0) AS DECIMAL(18, 2))
                        AS DECIMAL(18, 2)) AS Total;
                ", conn))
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

        // 14. Pagos de membresía del periodo con el nombre del socio (conserva planes retirados y socios eliminados)
        public List<PagoPeriodo> ObtenerPagosDelPeriodo(DateTime fechaInicio, DateTime fechaFin)
        {
            ExigirReportes("Consultar pagos del periodo");

            List<PagoPeriodo> lista = new List<PagoPeriodo>();
            var rango = ReportesPeriodoCalculador.CalcularRangoFechaInclusivo(fechaInicio, fechaFin);

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlCommand cmd = new SqlCommand(@"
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
                    ORDER BY p.Fecha DESC, p.id DESC
                ", conn))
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

        // 15. Movimientos recientes: pagos de membresía y visitas mezclados, del más reciente al más antiguo
        public List<ActividadReciente> ObtenerActividadReciente(int maximo)
        {
            ExigirReportes("Consultar movimientos recientes");

            List<ActividadReciente> lista = new List<ActividadReciente>();

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlCommand cmd = new SqlCommand(@"
                    SELECT TOP (@Maximo) EsVisita, Titulo, Detalle, Monto, Fecha
                    FROM (
                        SELECT
                            CAST(0 AS BIT) AS EsVisita,
                            COALESCE(NULLIF(LTRIM(RTRIM(p.NombreSocioHistorico)), N''), NULLIF(LTRIM(RTRIM(mi.nombre)), N''), N'Socio desconocido') AS Titulo,
                            COALESCE(p.NombrePlanHistorico, me.nombre, N'Sin Membresía') AS Detalle,
                            p.Monto AS Monto,
                            p.Fecha AS Fecha,
                            p.id AS Orden
                        FROM Pagos p
                        LEFT JOIN Miembros mi ON p.IdMiembro = mi.id
                        LEFT JOIN Membresias me ON p.IdMembresia = me.id
                        UNION ALL
                        SELECT
                            CAST(1 AS BIT),
                            v.nombre,
                            N'Pase de día',
                            v.precio,
                            v.fecha,
                            v.id
                        FROM Visitas v
                    ) AS Movimientos
                    ORDER BY Fecha DESC, Orden DESC
                ", conn))
                {
                    cmd.Parameters.Add("@Maximo", SqlDbType.Int).Value = Math.Max(1, maximo);

                    using (SqlDataReader reader = cmd.ExecuteReader())
                    {
                        while (reader.Read())
                        {
                            lista.Add(new ActividadReciente
                            {
                                EsVisita = Convert.ToBoolean(reader["EsVisita"]),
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
