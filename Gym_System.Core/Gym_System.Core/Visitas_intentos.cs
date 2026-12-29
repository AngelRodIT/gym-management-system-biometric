using System;
using System.Collections.Generic;
using System.Data;
using System.Data.SqlClient;

namespace Gym_System.Core
{
    public enum EstadoIntentoVisita
    {
        /// <summary>No consta como registrada ni anulada: puede seguir en curso, o la aplicación se cerró sin saber su resultado.</summary>
        SinResolver = 0,
        Registrada = 1,
        Anulada = 2,

        /// <summary>Sin resolver desde hace más de <see cref="AvisoCobroPrevio.HorasVentana"/> horas: el servidor ya no la registra.</summary>
        Caducado = 3
    }

    /// <summary>Visita anunciada en el servidor antes de cobrarla (migración 018).</summary>
    public sealed class IntentoVisita
    {
        public string ReferenciaOperacion { get; set; }
        public string Nombre { get; set; }
        public decimal Precio { get; set; }
        public DateTime Fecha { get; set; }
        public string MedioPago { get; set; }

        /// <summary>Quien la empezó. La visita queda a su nombre aunque la complete otro operador.</summary>
        public string OperadorUsuario { get; set; }

        /// <summary>Hora de este equipo en que se registró o, si no consta registrada, en que se empezó.</summary>
        public DateTime Hora { get; set; }

        public EstadoIntentoVisita Estado { get; set; }
    }

    /// <summary>Visita ya registrada con el mismo nombre y precio que la que se va a cobrar.</summary>
    public sealed class VisitaIgual
    {
        public long Id { get; set; }

        /// <summary>Hora de este equipo.</summary>
        public DateTime Hora { get; set; }

        public string MedioPago { get; set; }
        public string OperadorUsuario { get; set; }
    }

    /// <summary>El servidor rechazó la operación sobre una visita. El mensaje es para el operador y no se guardó nada.</summary>
    public sealed class VisitasException : InvalidOperationException
    {
        /// <summary>El intento se anuló o es de hace más de 12 horas: ya no puede registrarse.</summary>
        public const int YaNoRegistrable = 50173;

        /// <summary>Al emitir: en esta instalación hay otro intento sin resolver.</summary>
        public const int OtroIntento = 50174;

        /// <summary>Al emitir: se registró otra visita igual después de lo que vio el operador.</summary>
        public const int OtraIgual = 50175;

        internal const int FechaNoPermitida = 50176;

        public int Numero { get; }

        public VisitasException(int numero, string mensaje) : base(mensaje)
        {
            Numero = numero;
        }
    }

    /// <summary>
    /// Cobro de visitas con la migración 018: el mismo modelo que las ventas de productos. Se emite una referencia, se registra con ella y,
    /// si se pierde la respuesta, se verifica, se reintenta o se anula sin riesgo de cobrar dos veces. Lo pendiente lo recuerda el servidor.
    /// </summary>
    public partial class Visitas_conexion
    {
        public const string Migracion = "018_datos_cobro_caja.sql";

        private Guid? _instalacion;

        /// <summary>La misma identidad que en las ventas. Solo las pruebas la fijan.</summary>
        internal Guid Instalacion
        {
            get { return _instalacion ?? IdentificadorPuesto.Actual; }
            set { _instalacion = value; }
        }

        /// <summary>Visitas con el mismo nombre y precio registradas en las últimas <see cref="AvisoCobroPrevio.HorasVentana"/> horas, la última primero.</summary>
        public List<VisitaIgual> ListarVisitasIguales(Visitas_agregar visita, long? sesionEsperada = null)
        {
            Autorizacion.Exigir(PermisoOperacion.CobrarVisita, "Comprobar visitas recientes", sesionEsperada);
            Visitas_agregar validada = Validar(visita);

            List<VisitaIgual> lista = new List<VisitaIgual>();
            using (SqlConnection conn = Abrir())
            // READCOMMITTEDLOCK: también con READ_COMMITTED_SNAPSHOT espera a una igual que se esté registrando.
            using (SqlCommand cmd = new SqlCommand(@"
                SELECT id, RegistradoUtc, ISNULL(MedioPago, N'sin medio registrado'), ISNULL(OperadorUsuario, N'sin operador registrado')
                FROM dbo.Visitas WITH (READCOMMITTEDLOCK)
                WHERE nombre = @Nombre AND precio = @Precio AND RegistradoUtc > DATEADD(HOUR, -@Horas, SYSUTCDATETIME())
                ORDER BY id DESC;", conn))
            {
                AgregarNombreYPrecio(cmd, validada);
                cmd.Parameters.Add("@Horas", SqlDbType.Int).Value = AvisoCobroPrevio.HorasVentana;
                using (SqlDataReader r = cmd.ExecuteReader())
                {
                    while (r.Read())
                    {
                        lista.Add(new VisitaIgual { Id = r.GetInt64(0), Hora = HoraLocal(r.GetDateTime(1)), MedioPago = r.GetString(2), OperadorUsuario = r.GetString(3) });
                    }
                }
            }

            return lista;
        }

        /// <summary>
        /// Anuncia la visita en el servidor, sin cobrarla, y devuelve el intento que registra <see cref="RegistrarVisita"/>. Si falla no se
        /// ha enviado ningún cobro. Con una fecha que el operador no puede usar lanza <see cref="FechaCobroNoPermitidaException"/>.
        /// </summary>
        /// <param name="ultimaIgualVista">Id de la última de <see cref="ListarVisitasIguales"/> que vio el operador, o 0.</param>
        /// <param name="sesionEsperada">Sesión en la que el operador confirmó: si ya es otra, no se emite (#120).</param>
        /// <param name="referencia">Repetirla con el mismo contenido no hace nada más. Null: una nueva.</param>
        public IntentoVisita EmitirReferencia(Visitas_agregar visita, string medioPago, long ultimaIgualVista, long? sesionEsperada = null, string referencia = null)
        {
            const PermisoOperacion permiso = PermisoOperacion.CobrarVisita;
            long generacion;
            OperadorAutenticado operador = Autorizacion.Exigir(permiso, "Cobrar visita", sesionEsperada, out generacion);
            Visitas_agregar validada = Validar(visita);
            IntentoVisita intento = new IntentoVisita
            {
                ReferenciaOperacion = CobroReferencia.Normalizar(referencia ?? CobroReferencia.GenerarNueva()),
                Nombre = validada.Nombre,
                Precio = validada.Precio,
                Fecha = validada.Fecha.Value,
                MedioPago = MedioPagoCatalogo.NormalizarYValidar(medioPago),
                OperadorUsuario = operador.Usuario,
                Hora = DateTime.Now
            };

            using (SqlConnection conn = Abrir())
            using (SqlCommand cmd = Procedimiento("dbo.usp_Visita_EmitirReferencia", conn, intento.ReferenciaOperacion))
            {
                AgregarNombreYPrecio(cmd, validada);
                cmd.Parameters.Add("@Fecha", SqlDbType.DateTime).Value = intento.Fecha;
                cmd.Parameters.Add("@MedioPago", SqlDbType.NVarChar, MedioPagoCatalogo.LongitudMaxima).Value = intento.MedioPago;
                cmd.Parameters.Add("@UltimaIgualVista", SqlDbType.BigInt).Value = ultimaIgualVista;
                try
                {
                    Ejecutar(cmd, operador, permiso, generacion);
                }
                catch (VisitasException ex) when (ex.Numero == VisitasException.FechaNoPermitida)
                {
                    throw FechaCobro.Denegar(new FechaCobroNoPermitidaException(intento.Fecha.Date, FechaCobro.LeerHoy(conn, null)), "Cobrar visita", operador);
                }
            }

            return intento;
        }

        /// <summary>
        /// Registra la visita emitida con esa referencia y devuelve su id. Si ya estaba registrada devuelve la misma, sin cobrar otra vez.
        /// Los datos, la fecha y el operador son los de la emisión.
        /// </summary>
        public long RegistrarVisita(string referencia, long? sesionEsperada, out bool yaRegistrada)
        {
            DateTime? fechaGuardada;
            return RegistrarVisita(referencia, sesionEsperada, out yaRegistrada, out fechaGuardada);
        }

        /// <summary>
        /// Igual que <see cref="RegistrarVisita(string, long?, out bool)"/>, devolviendo también en <paramref name="fechaGuardada"/>
        /// la fecha/hora exacta guardada en dbo.Visitas (con la migración 019; null si la base aún está en la 018).
        /// </summary>
        public long RegistrarVisita(string referencia, long? sesionEsperada, out bool yaRegistrada, out DateTime? fechaGuardada)
        {
            string estado;
            long? id = EjecutarSobreIntento("dbo.usp_Visita_Registrar", "Cobrar visita", referencia, sesionEsperada, out estado, out fechaGuardada);
            yaRegistrada = estado == "YA_REGISTRADA";
            if (!id.HasValue)
            {
                throw new InvalidOperationException("SQL Server no confirmó la visita.");
            }

            return id.Value;
        }

        /// <summary>
        /// Anula un intento de resultado desconocido. Null: quedó anulado y ya no podrá registrarse aunque siga en curso. Si ya estaba
        /// registrado no anula nada y devuelve el id de la visita.
        /// </summary>
        public long? AnularReferencia(string referencia, long? sesionEsperada = null)
        {
            string estado;
            DateTime? fechaGuardada;
            long? id = EjecutarSobreIntento("dbo.usp_Visita_AnularReferencia", "Anular intento de visita", referencia, sesionEsperada, out estado, out fechaGuardada);
            if (!id.HasValue && estado != "ANULADA")
            {
                throw new InvalidOperationException("SQL Server no confirmó la anulación del intento de visita.");
            }

            return id;
        }

        /// <summary>El intento con esa referencia. Si se está registrando o anulando ahora, espera a su resultado. Null: no se emitió.</summary>
        public IntentoVisita VerificarIntento(string referencia, long? sesionEsperada = null)
        {
            Autorizacion.Exigir(PermisoOperacion.CobrarVisita, "Verificar visita", sesionEsperada);
            string normalizada = CobroReferencia.Normalizar(referencia);
            // El primer SELECT toma el mismo bloqueo que el registro y la anulación; el segundo ya ve lo que confirmaron.
            return LeerIntento("DECLARE @Id BIGINT; SELECT @Id = id FROM dbo.VisitasReferencias WITH (UPDLOCK, HOLDLOCK) WHERE ReferenciaOperacion = @Referencia;",
                "r.id = @Id", cmd => cmd.Parameters.Add("@Referencia", SqlDbType.NVarChar, CobroReferencia.LongitudMaxima).Value = normalizada);
        }

        /// <summary>
        /// Último intento de esta instalación, o null. Basta con él: el servidor no emite otro mientras quede uno sin resolver.
        /// </summary>
        public IntentoVisita ObtenerUltimoIntento(long? sesionEsperada = null)
        {
            Autorizacion.Exigir(PermisoOperacion.CobrarVisita, "Comprobar visitas sin terminar", sesionEsperada);
            return LeerIntento(string.Empty, "r.InstalacionId = @InstalacionId",
                cmd => cmd.Parameters.Add("@InstalacionId", SqlDbType.UniqueIdentifier).Value = Instalacion);
        }

        private IntentoVisita LeerIntento(string antes, string filtro, Action<SqlCommand> agregarParametros)
        {
            using (SqlConnection conn = Abrir())
            using (SqlCommand cmd = new SqlCommand(antes + @"
                SELECT TOP (1) r.ReferenciaOperacion, r.Nombre, r.Precio, ISNULL(v.fecha, r.Fecha), r.MedioPago, r.OperadorUsuario, ISNULL(v.RegistradoUtc, r.EmitidaUtc),
                       CASE WHEN v.id IS NOT NULL THEN 1 WHEN r.AnuladaUtc IS NOT NULL THEN 2
                            WHEN r.EmitidaUtc <= DATEADD(HOUR, -@Horas, SYSUTCDATETIME()) THEN 3 ELSE 0 END
                FROM dbo.VisitasReferencias r
                LEFT JOIN dbo.Visitas v ON v.ReferenciaOperacion = r.ReferenciaOperacion
                WHERE " + filtro + @"
                ORDER BY r.EmitidaUtc DESC, r.id DESC;", conn))
            {
                agregarParametros(cmd);
                cmd.Parameters.Add("@Horas", SqlDbType.Int).Value = AvisoCobroPrevio.HorasVentana;
                using (SqlDataReader r = cmd.ExecuteReader())
                {
                    if (!r.Read()) return null;
                    return new IntentoVisita
                    {
                        ReferenciaOperacion = r.GetString(0),
                        Nombre = r.GetString(1),
                        Precio = r.GetDecimal(2),
                        Fecha = r.GetDateTime(3),
                        MedioPago = r.GetString(4),
                        OperadorUsuario = r.GetString(5),
                        Hora = HoraLocal(r.GetDateTime(6)),
                        Estado = (EstadoIntentoVisita)r.GetInt32(7)
                    };
                }
            }
        }

        private static bool AdmiteFechaGuardada(SqlConnection conn)
        {
            using (SqlCommand cmd = new SqlCommand(
                "SELECT CASE WHEN EXISTS (SELECT 1 FROM sys.parameters WHERE object_id = OBJECT_ID(N'dbo.usp_Visita_Registrar', N'P') AND name = N'@FechaGuardada') THEN 1 ELSE 0 END;",
                conn))
            {
                return (int)cmd.ExecuteScalar() == 1;
            }
        }

        private long? EjecutarSobreIntento(string procedimiento, string contexto, string referencia, long? sesionEsperada, out string estado, out DateTime? fechaGuardada)
        {
            const PermisoOperacion permiso = PermisoOperacion.CobrarVisita;
            long generacion;
            OperadorAutenticado operador = Autorizacion.Exigir(permiso, contexto, sesionEsperada, out generacion);
            fechaGuardada = null;
            using (SqlConnection conn = Abrir())
            using (SqlCommand cmd = Procedimiento(procedimiento, conn, CobroReferencia.Normalizar(referencia)))
            {
                SqlParameter id = cmd.Parameters.Add("@VisitaId", SqlDbType.BigInt);
                id.Direction = ParameterDirection.Output;
                SqlParameter resultado = cmd.Parameters.Add("@Estado", SqlDbType.NVarChar, 30);
                resultado.Direction = ParameterDirection.Output;
                SqlParameter fechaOut = null;
                if (string.Equals(procedimiento, "dbo.usp_Visita_Registrar", StringComparison.Ordinal) && AdmiteFechaGuardada(conn))
                {
                    fechaOut = cmd.Parameters.Add("@FechaGuardada", SqlDbType.DateTime);
                    fechaOut.Direction = ParameterDirection.Output;
                }

                Ejecutar(cmd, operador, permiso, generacion);
                estado = resultado.Value as string;
                if (fechaOut != null && fechaOut.Value != null && fechaOut.Value != DBNull.Value)
                {
                    fechaGuardada = (DateTime)fechaOut.Value;
                }

                return id.Value as long?;
            }
        }

        private SqlCommand Procedimiento(string nombre, SqlConnection conn, string referencia)
        {
            SqlCommand cmd = new SqlCommand(nombre, conn) { CommandType = CommandType.StoredProcedure };
            cmd.Parameters.Add("@ReferenciaOperacion", SqlDbType.NVarChar, CobroReferencia.LongitudMaxima).Value = referencia;
            cmd.Parameters.Add("@InstalacionId", SqlDbType.UniqueIdentifier).Value = Instalacion;
            return cmd;
        }

        private static void Ejecutar(SqlCommand cmd, OperadorAutenticado operador, PermisoOperacion permiso, long generacion)
        {
            try
            {
                Autorizacion.EjecutarConTokenSesion(cmd, operador, permiso, generacion);
            }
            catch (SqlException ex) when (ex.Number == 2812)
            {
                throw new EsquemaIncompletoException(Migracion, "Falta la migración " + Migracion + " en la base de datos, o hay que volver a aplicarla. No se cobró nada. Avisa al responsable del sistema.");
            }
            catch (SqlException ex) when (ex.Number >= 50170 && ex.Number <= 50179)
            {
                throw new VisitasException(ex.Number, ex.Message);
            }
        }

        private static Visitas_agregar Validar(Visitas_agregar visita)
        {
            VisitasValidacionResultado validacion = VisitasValidador.ValidarVisita(visita);
            if (!validacion.EsValido)
            {
                throw new ArgumentException(validacion.ResumenErrores, nameof(visita));
            }

            return validacion.VisitaValidada;
        }

        private static void AgregarNombreYPrecio(SqlCommand cmd, Visitas_agregar visita)
        {
            cmd.Parameters.Add("@Nombre", SqlDbType.NVarChar, VisitasValidador.NombreLongitudMaxima).Value = visita.Nombre;
            SqlParameter precio = cmd.Parameters.Add("@Precio", SqlDbType.Decimal);
            precio.Precision = 10;
            precio.Scale = 2;
            precio.Value = visita.Precio;
        }

        private static DateTime HoraLocal(DateTime utc)
        {
            return DateTime.SpecifyKind(utc, DateTimeKind.Utc).ToLocalTime();
        }
    }
}
