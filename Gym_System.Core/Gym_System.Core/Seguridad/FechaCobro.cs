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
