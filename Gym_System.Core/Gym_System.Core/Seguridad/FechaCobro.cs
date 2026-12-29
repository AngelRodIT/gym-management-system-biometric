using System;
using System.Collections.Concurrent;
using System.Data.SqlClient;
using System.Data.SqlTypes;
using System.Globalization;

namespace Gym_System.Core
{
    /// <summary>
    /// Regla de la fecha de un cobro de plan o de visita (#78): solo quien tiene <see cref="PermisoOperacion.CobrarFechaDistinta"/>
    /// puede registrarlo con una fecha distinta a la del día.
    /// </summary>
    public static class FechaCobro
    {
        /// <summary>Aviso, también para lectores de pantalla, de que el operador ve la fecha pero no puede cambiarla.</summary>
        public const string AvisoSoloAdministrador = "Se cobra con la fecha de hoy. Solo un administrador puede cambiarla.";

        // El día manda en el servidor: con la zona del gimnasio si está fijada y, si no, con su hora local. Es la regla de las ventas (016).
        private const string ConsultaHoy = @"
            DECLARE @Zona NVARCHAR(128);
            IF OBJECT_ID(N'dbo.ConfiguracionGimnasio', N'U') IS NOT NULL
                SELECT @Zona = Valor FROM dbo.ConfiguracionGimnasio WHERE Clave = N'ZonaHorariaGimnasio';
            IF @Zona IS NOT NULL AND EXISTS (SELECT 1 FROM sys.time_zone_info WHERE name = @Zona)
                SELECT CONVERT(DATE, CAST(SYSUTCDATETIME() AS DATETIMEOFFSET) AT TIME ZONE @Zona);
            ELSE
                SELECT CONVERT(DATE, SYSDATETIME());";

        // Hora local del gimnasio en el servidor (DATETIME redondeado igual que dbo.Pagos.Fecha y dbo.Visitas.fecha; regla de Ventas 016).
        private const string ConsultaAhoraLocal = @"
            DECLARE @Zona NVARCHAR(128);
            IF OBJECT_ID(N'dbo.ConfiguracionGimnasio', N'U') IS NOT NULL
                SELECT @Zona = Valor FROM dbo.ConfiguracionGimnasio WHERE Clave = N'ZonaHorariaGimnasio';
            IF @Zona IS NOT NULL AND EXISTS (SELECT 1 FROM sys.time_zone_info WHERE name = @Zona)
                SELECT CONVERT(DATETIME, CONVERT(DATETIME2(3), (CAST(SYSUTCDATETIME() AS DATETIMEOFFSET(3)) AT TIME ZONE @Zona)));
            ELSE
                SELECT CONVERT(DATETIME, SYSDATETIME());";

        // Socio y fecha con los que se aceptó cada referencia. Reintentarla es terminar el mismo cobro: conserva su fecha aunque ya sea otro
        // día o lo resuelva otro operador, pero no admite una fecha diferente. Vive en memoria, igual que las referencias pendientes.
        private static readonly ConcurrentDictionary<string, Tuple<long, DateTime>> _aceptadas =
            new ConcurrentDictionary<string, Tuple<long, DateTime>>(StringComparer.Ordinal);

        internal static DateTime LeerHoy(SqlConnection conn, SqlTransaction transaccion)
        {
            using (SqlCommand cmd = new SqlCommand(ConsultaHoy, conn, transaccion))
            {
                return (DateTime)cmd.ExecuteScalar();
            }
        }

        internal static DateTime LeerAhoraLocal(SqlConnection conn, SqlTransaction transaccion)
        {
            using (SqlCommand cmd = new SqlCommand(ConsultaAhoraLocal, conn, transaccion))
            {
                return (DateTime)cmd.ExecuteScalar();
            }
        }

        /// <summary>
        /// Indica si la fecha de un cobro tiene hora real registrada (#135). La hora exacta 00:00:00.000 representa un registro sin hora
        /// (registros anteriores a #135 o cobros con una fecha distinta a la de hoy).
        /// </summary>
        public static bool TieneHora(DateTime fecha)
        {
            return fecha.TimeOfDay != TimeSpan.Zero;
        }

        /// <summary>
        /// Si <paramref name="fechaSolicitada"/> viene sin hora (00:00:00) y corresponde al mismo día calendario que
        /// <paramref name="ahoraGimnasio"/>, devuelve la hora real del gimnasio (adelantando 1 s si coincide con las 00:00:00 exactas
        /// para distinguir medianoche real de un registro sin hora). En cualquier otro caso (otra fecha o fecha que ya trae hora) la conserva.
        /// </summary>
        public static DateTime CombinarHoraSiEsHoy(DateTime fechaSolicitada, DateTime ahoraGimnasio)
        {
            if (TieneHora(fechaSolicitada) || fechaSolicitada.Date != ahoraGimnasio.Date)
            {
                return fechaSolicitada;
            }

            return TieneHora(ahoraGimnasio) ? ahoraGimnasio : ahoraGimnasio.AddSeconds(1);
        }

        /// <summary>
        /// Resuelve en el servidor la fecha/hora que se guardará para un cobro nuevo (#135): hora real del gimnasio si la fecha es hoy
        /// y no trae hora; la misma fecha sin inventar hora en cualquier otro caso.
        /// </summary>
        internal static DateTime CompletarHoraSiEsHoy(SqlConnection conn, SqlTransaction transaccion, DateTime fechaSolicitada)
        {
            if (TieneHora(fechaSolicitada))
            {
                return fechaSolicitada;
            }

            return CombinarHoraSiEsHoy(fechaSolicitada, LeerAhoraLocal(conn, transaccion));
        }

        /// <summary>Formatea «dd/MM/yyyy HH:mm» si tiene hora real, o «dd/MM/yyyy» si no la tiene (sin inventar 00:00).</summary>
        public static string FormatearFechaOHora(DateTime fecha, CultureInfo cultura = null)
        {
            CultureInfo efectiva = cultura ?? CultureInfo.CurrentCulture;
            return fecha.ToString(TieneHora(fecha) ? "dd/MM/yyyy HH:mm" : "dd/MM/yyyy", efectiva);
        }

        // El día que quedará guardado: la columna DATETIME redondea a 1/300 s y las 23:59:59.999 de hoy pasan a ser las 00:00 de mañana.
        private static DateTime DiaGuardado(DateTime fecha)
        {
            return new SqlDateTime(fecha).Value.Date;
        }

        /// <summary>Devuelve null si el operador puede cobrar con esa fecha; si no, el rechazo que debe lanzar quien llama.</summary>
        internal static FechaCobroNoPermitidaException Evaluar(SqlConnection conn, SqlTransaction transaccion, OperadorAutenticado operador, DateTime fecha)
        {
            if (Autorizacion.TienePermiso(operador.Rol, PermisoOperacion.CobrarFechaDistinta))
            {
                return null;
            }

            DateTime dia = DiaGuardado(fecha);
            DateTime hoy = LeerHoy(conn, transaccion);
            return dia == hoy ? null : new FechaCobroNoPermitidaException(dia, hoy);
        }

        /// <summary>Igual, para un cobro con referencia: la fecha con la que ya se aceptó sigue valiendo.</summary>
        internal static FechaCobroNoPermitidaException EvaluarReferencia(string connectionString, OperadorAutenticado operador, long idMiembro, string referencia, DateTime fecha)
        {
            Tuple<long, DateTime> propuesta = Tuple.Create(idMiembro, DiaGuardado(fecha));
            Tuple<long, DateTime> aceptada;
            if (_aceptadas.TryGetValue(referencia, out aceptada) && aceptada.Equals(propuesta))
            {
                return null;
            }

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                FechaCobroNoPermitidaException rechazo = Evaluar(conn, null, operador, fecha);
                if (rechazo == null)
                {
                    // La primera no cambia: aceptar hoy otra fecha con la misma referencia no quita la original.
                    _aceptadas.TryAdd(referencia, propuesta);
                }

                return rechazo;
            }
        }

        internal static void Olvidar(string referencia)
        {
            Tuple<long, DateTime> aceptada;
            _aceptadas.TryRemove(referencia, out aceptada);
        }

        /// <summary>Audita el intento como cualquier otro permiso denegado. Se llama con la transacción del cobro ya revertida.</summary>
        internal static FechaCobroNoPermitidaException Denegar(FechaCobroNoPermitidaException rechazo, string contexto, OperadorAutenticado operador)
        {
            Auditoria.RegistrarIntentoDenegadoSeguro(
                PermisoOperacion.CobrarFechaDistinta,
                string.Format(CultureInfo.InvariantCulture, "{0}; Fecha={1:yyyy-MM-dd}; Hoy={2:yyyy-MM-dd}", contexto, rechazo.FechaSolicitada, rechazo.FechaDelDia),
                operador);
            return rechazo;
        }
    }

    /// <summary>
    /// El operador no puede cobrar con esa fecha (#78). No se registró ningún cargo. También ocurre al confirmar pasada la medianoche un
    /// cobro preparado el día anterior: hay que volver a confirmarlo con <see cref="FechaDelDia"/>.
    /// </summary>
    public sealed class FechaCobroNoPermitidaException : InvalidOperationException
    {
        public DateTime FechaSolicitada { get; }
        public DateTime FechaDelDia { get; }

        public FechaCobroNoPermitidaException(DateTime fechaSolicitada, DateTime fechaDelDia)
            : base(string.Format(
                CultureInfo.InvariantCulture,
                "No se hizo ningún cargo: la fecha del cobro era {0:dd/MM/yyyy} y hoy es {1:dd/MM/yyyy}. Solo un administrador puede cobrar con otra fecha. Revisa el cobro y confírmalo con la fecha de hoy.",
                fechaSolicitada,
                fechaDelDia))
        {
            FechaSolicitada = fechaSolicitada;
            FechaDelDia = fechaDelDia;
        }
    }
}
