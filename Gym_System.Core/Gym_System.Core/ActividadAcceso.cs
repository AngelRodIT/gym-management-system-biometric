using System;
using System.Collections.Generic;
using System.Configuration;
using System.Data;
using System.Data.SqlClient;
using System.Globalization;

namespace Gym_System.Core
{
    /// <summary>Intento de entrada rechazado, leído de dbo.AuditoriaOperaciones (resultado DENEGADO).</summary>
    public sealed class IntentoAccesoDenegado
    {
        /// <summary>Socio al que se refiere el intento; null si el detalle de la auditoría no lo identifica.</summary>
        public long? IdMiembro { get; set; }

        /// <summary>Hora (del gimnasio, o local de este equipo si no hay zona configurada) en la que se auditó el rechazo.</summary>
        public DateTime Fecha { get; set; }

        /// <summary>Decisión de acceso registrada (p. ej. Vencido, SinPlan), tal como la guarda la auditoría.</summary>
        public string Decision { get; set; }
    }

    /// <summary>Entrada del día leída de dbo.Asistencias.</summary>
    public sealed class EntradaAsistenciaDia
    {
        public long Id { get; set; }
        public long? IdMiembro { get; set; }
        public string Nombre { get; set; }
        public DateTime FechaHora { get; set; }
        public string Origen { get; set; }
        public bool RequiereRevision { get; set; }
    }

    /// <summary>
    /// Consultas de solo lectura para la pantalla de recepción: rechazos del día (auditoría) y entradas del día.
    /// Exige el mismo permiso que el resto del acceso (<see cref="PermisoOperacion.OperarAcceso"/>).
    /// Los rechazos por huella solo existen en la auditoría si el despliegue incluye #61 (ACCESO_RECHAZO_HUELLA).
    /// </summary>
    public sealed class ConsultaActividadAcceso
    {
        private const string PrefijoSocio = "SocioId=";
        private const string PrefijoDecision = "Decision=";
        private const int MaximoFilas = 200;

        // Operación que audita el rechazo por huella (#61, issue #59). Se declara aquí a propósito y no se depende de
        // la constante de #61 en la clase de auditoría: así esta pantalla funciona igual antes y después de que #61 se integre
        // (sin esa auditoría la consulta simplemente no encuentra filas de esa operación).
        private const string OperacionRechazoHuella = "ACCESO_RECHAZO_HUELLA";

        private readonly string connectionString;

        public ConsultaActividadAcceso()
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
        /// Zona horaria del gimnasio (<c>ZonaHorariaGimnasio</c>, la misma que usa ServicioAsistencia para decidir el día);
        /// null si no está configurada o es inválida: entonces se usa la hora local de este equipo.
        /// </summary>
        private static TimeZoneInfo ZonaDelGimnasio()
        {
            try
            {
                return ServicioAsistencia.ResolverZonaHoraria(ConfigurationManager.AppSettings[ServicioAsistencia.ClaveConfigZonaHoraria]);
            }
            catch (InvalidOperationException)
            {
                return null;
            }
        }

        /// <summary>Hora actual en el calendario del gimnasio (la zona configurada o, si no hay, la hora local de este equipo).</summary>
        public static DateTime AhoraDelGimnasio()
        {
            TimeZoneInfo zona = ZonaDelGimnasio();
            return zona != null ? TimeZoneInfo.ConvertTimeFromUtc(DateTime.UtcNow, zona) : DateTime.UtcNow.ToLocalTime();
        }

        /// <summary>Día calendario actual del gimnasio, con la misma definición de día que usa el control de acceso.</summary>
        public static DateTime HoyDelGimnasio()
        {
            return AhoraDelGimnasio().Date;
        }

        private static int AcotarMaximo(int maximo)
        {
            return Math.Max(1, Math.Min(maximo, MaximoFilas));
        }

        /// <summary>
        /// Rechazos del día de <paramref name="dia"/> (día del gimnasio), más recientes primero: entrada manual
        /// (ASISTENCIA_MANUAL) y rechazos por huella (ACCESO_RECHAZO_HUELLA, #61).
        /// </summary>
        public List<IntentoAccesoDenegado> ObtenerIntentosDenegados(DateTime dia, int maximo)
        {
            Autorizacion.ValidarSinRenovar(PermisoOperacion.OperarAcceso, "Consultar intentos de entrada rechazados del día");

            maximo = AcotarMaximo(maximo);
            TimeZoneInfo zona = ZonaDelGimnasio();
            DateTime inicioLocal = DateTime.SpecifyKind(dia.Date, DateTimeKind.Unspecified);
            DateTime desdeUtc;
            DateTime hastaUtc;
            if (zona != null)
            {
                desdeUtc = TimeZoneInfo.ConvertTimeToUtc(inicioLocal, zona);
                hastaUtc = TimeZoneInfo.ConvertTimeToUtc(inicioLocal.AddDays(1), zona);
            }
            else
            {
                desdeUtc = DateTime.SpecifyKind(inicioLocal, DateTimeKind.Local).ToUniversalTime();
                hastaUtc = DateTime.SpecifyKind(inicioLocal.AddDays(1), DateTimeKind.Local).ToUniversalTime();
            }
            List<IntentoAccesoDenegado> lista = new List<IntentoAccesoDenegado>();

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                const string query = @"
                    SELECT TOP (@Maximo) fechaUtc, detalle
                    FROM dbo.AuditoriaOperaciones
                    WHERE categoria = @Categoria
                      AND operacion IN (@Operacion, @OperacionHuella)
                      AND resultado = @Resultado
                      AND fechaUtc >= @Desde AND fechaUtc < @Hasta
                    ORDER BY fechaUtc DESC, id DESC";

                using (SqlCommand cmd = new SqlCommand(query, conn))
                {
                    cmd.Parameters.Add("@Maximo", SqlDbType.Int).Value = maximo;
                    cmd.Parameters.Add("@Categoria", SqlDbType.NVarChar, 30).Value = CategoriaAuditoria.Acceso;
                    cmd.Parameters.Add("@Operacion", SqlDbType.NVarChar, 60).Value = OperacionAuditoria.AsistenciaManual;
                    cmd.Parameters.Add("@OperacionHuella", SqlDbType.NVarChar, 60).Value = OperacionRechazoHuella;
                    cmd.Parameters.Add("@Resultado", SqlDbType.NVarChar, 20).Value = ResultadoAuditoria.Denegado;
                    cmd.Parameters.Add("@Desde", SqlDbType.DateTime2).Value = desdeUtc;
                    cmd.Parameters.Add("@Hasta", SqlDbType.DateTime2).Value = hastaUtc;

                    using (SqlDataReader reader = cmd.ExecuteReader())
                    {
                        while (reader.Read())
                        {
                            string detalle = reader.IsDBNull(1) ? null : reader.GetString(1);
                            lista.Add(new IntentoAccesoDenegado
                            {
                                Fecha = zona != null
                                    ? TimeZoneInfo.ConvertTimeFromUtc(DateTime.SpecifyKind(reader.GetDateTime(0), DateTimeKind.Utc), zona)
                                    : DateTime.SpecifyKind(reader.GetDateTime(0), DateTimeKind.Utc).ToLocalTime(),
                                IdMiembro = LeerValorNumerico(detalle, PrefijoSocio),
                                Decision = LeerValorTexto(detalle, PrefijoDecision)
                            });
                        }
                    }
                }
            }

            return lista;
        }

        /// <summary>Entradas registradas el día de <paramref name="dia"/> (FechaHora del gimnasio), más recientes primero.</summary>
        public List<EntradaAsistenciaDia> ObtenerEntradasDelDia(DateTime dia, int maximo)
        {
            Autorizacion.ValidarSinRenovar(PermisoOperacion.OperarAcceso, "Consultar entradas del día");

            maximo = AcotarMaximo(maximo);

            DateTime desde = dia.Date;
            DateTime hastaExclusivo = desde.AddDays(1);
            List<EntradaAsistenciaDia> lista = new List<EntradaAsistenciaDia>();

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                const string query = @"
                    SELECT TOP (@Maximo) id, IdMiembro, FechaHora, Origen, NombreSocioHistorico, RequiereRevision
                    FROM dbo.Asistencias
                    WHERE FechaHora >= @Desde AND FechaHora < @HastaExclusivo
                    ORDER BY FechaHora DESC, id DESC";

                using (SqlCommand cmd = new SqlCommand(query, conn))
                {
                    cmd.Parameters.Add("@Maximo", SqlDbType.Int).Value = maximo;
                    cmd.Parameters.Add("@Desde", SqlDbType.DateTime2).Value = desde;
                    cmd.Parameters.Add("@HastaExclusivo", SqlDbType.DateTime2).Value = hastaExclusivo;

                    using (SqlDataReader reader = cmd.ExecuteReader())
                    {
                        while (reader.Read())
                        {
                            lista.Add(new EntradaAsistenciaDia
                            {
                                Id = reader.GetInt64(0),
                                IdMiembro = reader.IsDBNull(1) ? (long?)null : reader.GetInt64(1),
                                FechaHora = reader.GetDateTime(2),
                                Origen = reader.GetString(3),
                                Nombre = reader.GetString(4),
                                RequiereRevision = reader.GetBoolean(5)
                            });
                        }
                    }
                }
            }

            return lista;
        }

        // El detalle de la auditoría tiene la forma "SocioId=12; Decision=Vencido; Resultado=NO_ADMITIDO".
        internal static long? LeerValorNumerico(string detalle, string prefijo)
        {
            string texto = LeerValorTexto(detalle, prefijo);
            long valor;
            return long.TryParse(texto, NumberStyles.Integer, CultureInfo.InvariantCulture, out valor) ? valor : (long?)null;
        }

        internal static string LeerValorTexto(string detalle, string prefijo)
        {
            if (string.IsNullOrEmpty(detalle))
            {
                return null;
            }

            foreach (string parte in detalle.Split(';'))
            {
                string limpio = parte.Trim();
                if (limpio.StartsWith(prefijo, StringComparison.Ordinal))
                {
                    return limpio.Substring(prefijo.Length).Trim();
                }
            }

            return null;
        }
    }
}
