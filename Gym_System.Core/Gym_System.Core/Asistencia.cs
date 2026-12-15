using System;
using System.Configuration;
using System.Data;
using System.Data.SqlClient;
using System.Globalization;

namespace Gym_System.Core
{
    /// <summary>
    /// Estados posibles de la decisión de acceso que ve recepción.
    /// Solo <see cref="Admitir"/> permite el paso y registra asistencia.
    /// </summary>
    public enum EstadoDecisionAcceso
    {
        Admitir = 0,
        Vencido = 1,
        SinPlan = 2,
        PendienteInicio = 3,
        NoEncontrado = 4,
        DatosNoDisponibles = 5
    }

    /// <summary>
    /// Origen de una entrada en dbo.Asistencias.
    /// </summary>
    public static class OrigenAsistencia
    {
        public const string Huella = "HUELLA";
        public const string Manual = "MANUAL";
    }

    /// <summary>
    /// Datos vigentes del socio leídos de SQL Server en el momento del acceso (sin caché).
    /// </summary>
    public sealed class DatosSocioAcceso
    {
        public long IdMiembro { get; set; }
        public bool Existe { get; set; }
        public string Nombre { get; set; }
        public long? IdMembresia { get; set; }
        public string NombrePlan { get; set; }
        public DateTime? FechaInicio { get; set; }
        public DateTime? FechaFin { get; set; }
    }

    /// <summary>
    /// Decisión de acceso pura y determinista: dado el estado del socio y la fecha del servidor,
    /// indica si recepción puede admitir, por qué y qué hacer a continuación.
    /// No consulta SQL ni conserva estado; el repositorio la evalúa con datos leídos en la misma transacción.
    /// </summary>
    public sealed class DecisionAcceso
    {
        public EstadoDecisionAcceso Estado { get; private set; }
        public string Motivo { get; private set; }
        public string AccionSugerida { get; private set; }
        public long? IdMiembro { get; private set; }
        public string NombreSocio { get; private set; }
        public string NombrePlan { get; private set; }
        public DateTime? FechaFin { get; private set; }

        /// <summary>
        /// Detalle técnico (tipo y mensaje del error) solo para diagnóstico cuando los datos no están disponibles.
        /// </summary>
        public string DetalleTecnico { get; private set; }

        public bool PuedeAdmitir
        {
            get { return Estado == EstadoDecisionAcceso.Admitir; }
        }

        public string EtiquetaEstado
        {
            get { return ObtenerEtiqueta(Estado); }
        }

        private DecisionAcceso()
        {
        }

        public static string ObtenerEtiqueta(EstadoDecisionAcceso estado)
        {
            switch (estado)
            {
                case EstadoDecisionAcceso.Admitir: return "ADMITIR";
                case EstadoDecisionAcceso.Vencido: return "NO ADMITIR: plan vencido";
                case EstadoDecisionAcceso.SinPlan: return "NO ADMITIR: sin plan";
                case EstadoDecisionAcceso.PendienteInicio: return "NO ADMITIR: plan aún no inicia";
                case EstadoDecisionAcceso.NoEncontrado: return "NO ADMITIR: socio no encontrado";
                case EstadoDecisionAcceso.DatosNoDisponibles: return "NO ADMITIR: datos no disponibles";
                default: return "NO ADMITIR";
            }
        }

        /// <summary>
        /// Evalúa la regla de acceso. La vigencia se compara por día calendario del servidor:
        /// un plan con fechaFin = hoy admite durante todo el día; fechaInicio posterior a hoy no admite.
        /// El campo <c>estado</c> de dbo.Miembros no se usa (lo recalcula un proceso masivo y puede estar desfasado);
        /// las fechas son la fuente de verdad.
        /// </summary>
        public static DecisionAcceso Evaluar(DatosSocioAcceso datos, DateTime fechaServidor)
        {
            if (datos == null)
            {
                throw new ArgumentNullException(nameof(datos));
            }

            DateTime hoy = fechaServidor.Date;
            DecisionAcceso decision = new DecisionAcceso
            {
                IdMiembro = datos.IdMiembro > 0 ? (long?)datos.IdMiembro : null,
                NombreSocio = datos.Existe ? datos.Nombre : null,
                NombrePlan = datos.Existe ? datos.NombrePlan : null,
                FechaFin = datos.Existe ? datos.FechaFin : null
            };

            if (!datos.Existe)
            {
                decision.Estado = EstadoDecisionAcceso.NoEncontrado;
                decision.Motivo = "El socio identificado ya no existe en la base de datos (dado de baja o eliminado).";
                decision.AccionSugerida = "No admitir. Verificar identidad; si corresponde, dar de alta al socio o cobrar un pase de día en Visitas.";
                return decision;
            }

            if (!datos.FechaFin.HasValue)
            {
                decision.Estado = EstadoDecisionAcceso.SinPlan;
                decision.Motivo = datos.IdMembresia.HasValue
                    ? "El socio tiene un plan asignado pero sin vigencia registrada."
                    : "El socio no tiene un plan contratado.";
                decision.AccionSugerida = "No admitir. Ofrecer un plan en Pagos o cobrar un pase de día en Visitas.";
                return decision;
            }

            if (datos.FechaInicio.HasValue && datos.FechaInicio.Value.Date > hoy)
            {
                decision.Estado = EstadoDecisionAcceso.PendienteInicio;
                decision.Motivo = "El plan inicia el " + Fecha(datos.FechaInicio.Value) + ".";
                decision.AccionSugerida = "No admitir hasta la fecha de inicio. Si procede, cobrar un pase de día en Visitas.";
                return decision;
            }

            if (datos.FechaFin.Value.Date < hoy)
            {
                decision.Estado = EstadoDecisionAcceso.Vencido;
                decision.Motivo = "El plan venció el " + Fecha(datos.FechaFin.Value) + ".";
                decision.AccionSugerida = "No admitir. Cobrar la renovación en Pagos y volver a pasar la huella; si procede una excepción, registrarla con motivo.";
                return decision;
            }

            decision.Estado = EstadoDecisionAcceso.Admitir;
            decision.Motivo = "Plan vigente hasta el " + Fecha(datos.FechaFin.Value) + ".";
            decision.AccionSugerida = "Permitir el paso.";
            return decision;
        }

        /// <summary>
        /// Decisión de seguridad cuando SQL Server no responde o la lectura falla: nunca admite automáticamente.
        /// </summary>
        public static DecisionAcceso CrearDatosNoDisponibles(long? idMiembro, Exception error)
        {
            string detalle = error == null
                ? null
                : AuditoriaSanitizador.Sanitizar(error.GetType().Name + ": " + error.Message, AuditoriaSanitizador.MaxLongitudDetalle);

            return new DecisionAcceso
            {
                Estado = EstadoDecisionAcceso.DatosNoDisponibles,
                IdMiembro = idMiembro.HasValue && idMiembro.Value > 0 ? idMiembro : null,
                Motivo = "No se pudo consultar la base de datos para verificar la vigencia.",
                AccionSugerida = "No admitir automáticamente. Aplicar la contingencia: registro manual en papel (Docs/OPERATIONS.md) y avisar al responsable.",
                DetalleTecnico = detalle
            };
        }

        private static string Fecha(DateTime valor)
        {
            return valor.ToString("dd/MM/yyyy", CultureInfo.InvariantCulture);
        }
    }

    /// <summary>
    /// Resultado de evaluar un acceso e intentar registrar la asistencia.
    /// </summary>
    public sealed class ResultadoAcceso
    {
        public DecisionAcceso Decision { get; set; }
        public string Origen { get; set; }

        /// <summary>Se insertó una entrada nueva en dbo.Asistencias.</summary>
        public bool AsistenciaRegistrada { get; set; }

        /// <summary>Ya existía una entrada del socio dentro de la ventana anti-duplicado; no se creó otra.</summary>
        public bool YaRegistradaEnVentana { get; set; }

        /// <summary>Entrada nueva o la existente dentro de la ventana.</summary>
        public long? AsistenciaId { get; set; }

        /// <summary>Fecha y hora local del servidor SQL de la entrada (nueva o existente).</summary>
        public DateTime? FechaHoraServidor { get; set; }

        public static ResultadoAcceso NoDisponible(long? idMiembro, string origen, Exception error)
        {
            return new ResultadoAcceso
            {
                Decision = DecisionAcceso.CrearDatosNoDisponibles(idMiembro, error),
                Origen = origen
            };
        }
    }

    internal sealed class SolicitudAsistencia
    {
        public long IdMiembro { get; set; }
        public string Origen { get; set; }
        public OperadorAutenticado Operador { get; set; }
        public string Motivo { get; set; }
        public int VentanaSegundos { get; set; }
    }

    internal interface IRepositorioAsistencia
    {
        ResultadoAcceso EvaluarYRegistrar(SolicitudAsistencia solicitud);
    }

    /// <summary>
    /// Persistencia SQL Server de dbo.Asistencias. En una sola transacción:
    /// 1) lee el socio con UPDLOCK/HOLDLOCK (serializa accesos concurrentes del mismo socio) y la hora del servidor,
    /// 2) evalúa <see cref="DecisionAcceso"/>,
    /// 3) si admite, busca una entrada dentro de la ventana anti-duplicado (UPDLOCK/HOLDLOCK) y solo inserta si no hay,
    /// 4) en el flujo manual, registra la auditoría en la misma transacción.
    /// Es internal para exigir el paso por <see cref="ServicioAsistencia"/> (permiso + validación).
    /// </summary>
    internal sealed class Asistencia_conexion : IRepositorioAsistencia
    {
        private const int MaxReintentosInterbloqueo = 3;
        private const int SqlErrorInterbloqueo = 1205;

        private readonly string connectionString;
        private readonly Action<SqlConnection> alAbrirConexion;

        public Asistencia_conexion()
        {
            ConnectionStringSettings settings = ConfigurationManager.ConnectionStrings["GymDbConnection"];
            if (settings == null || string.IsNullOrWhiteSpace(settings.ConnectionString))
            {
                throw new InvalidOperationException("No se encontró la cadena de conexión 'GymDbConnection' en la configuración.");
            }

            connectionString = settings.ConnectionString;
        }

        public Asistencia_conexion(string customConnectionString)
            : this(customConnectionString, null)
        {
        }

        /// <summary>
        /// Seam de pruebas: <paramref name="alAbrir"/> se ejecuta tras abrir cada conexión
        /// (p. ej. EXECUTE AS USER para validar el rol de mínimos privilegios en LocalDB).
        /// </summary>
        internal Asistencia_conexion(string customConnectionString, Action<SqlConnection> alAbrir)
        {
            if (string.IsNullOrWhiteSpace(customConnectionString))
            {
                throw new ArgumentException("La cadena de conexión no puede estar vacía.", nameof(customConnectionString));
            }

            connectionString = customConnectionString;
            alAbrirConexion = alAbrir;
        }

        public ResultadoAcceso EvaluarYRegistrar(SolicitudAsistencia solicitud)
        {
            if (solicitud == null)
            {
                throw new ArgumentNullException(nameof(solicitud));
            }

            int intento = 0;
            while (true)
            {
                intento++;
                try
                {
                    return EvaluarYRegistrarUnaVez(solicitud);
                }
                catch (SqlException ex) when (ex.Number == SqlErrorInterbloqueo && intento < MaxReintentosInterbloqueo)
                {
                    // Víctima de interbloqueo: la transacción ya se revirtió; se reintenta completa.
                }
            }
        }

        private ResultadoAcceso EvaluarYRegistrarUnaVez(SolicitudAsistencia solicitud)
        {
            bool esManual = string.Equals(solicitud.Origen, OrigenAsistencia.Manual, StringComparison.Ordinal);

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                alAbrirConexion?.Invoke(conn);

                using (SqlTransaction tx = conn.BeginTransaction(IsolationLevel.ReadCommitted))
                {
                    try
                    {
                        DateTime ahoraLocal;
                        DateTime ahoraUtc;
                        DatosSocioAcceso datos = LeerSocioBloqueado(conn, tx, solicitud.IdMiembro, out ahoraLocal, out ahoraUtc);

                        DecisionAcceso decision = DecisionAcceso.Evaluar(datos, ahoraLocal);
                        ResultadoAcceso resultado = new ResultadoAcceso
                        {
                            Decision = decision,
                            Origen = solicitud.Origen
                        };

                        if (decision.PuedeAdmitir)
                        {
                            long existenteId;
                            DateTime existenteFecha;
                            if (BuscarEnVentana(conn, tx, solicitud.IdMiembro, ahoraUtc, solicitud.VentanaSegundos, out existenteId, out existenteFecha))
                            {
                                resultado.YaRegistradaEnVentana = true;
                                resultado.AsistenciaId = existenteId;
                                resultado.FechaHoraServidor = existenteFecha;
                            }
                            else
                            {
                                resultado.AsistenciaId = Insertar(conn, tx, solicitud, datos, ahoraLocal, ahoraUtc);
                                resultado.AsistenciaRegistrada = true;
                                resultado.FechaHoraServidor = ahoraLocal;
                            }
                        }

                        if (esManual)
                        {
                            string resultadoTexto = !decision.PuedeAdmitir
                                ? "NO_ADMITIDO"
                                : (resultado.AsistenciaRegistrada ? "REGISTRADA" : "DUPLICADA_EN_VENTANA");

                            EventoAuditoria evento = Auditoria.ConstruirEvento(
                                CategoriaAuditoria.Acceso,
                                OperacionAuditoria.AsistenciaManual,
                                entidad: "Asistencia",
                                entidadId: resultado.AsistenciaId,
                                motivo: solicitud.Motivo,
                                detalle: "SocioId=" + solicitud.IdMiembro.ToString(CultureInfo.InvariantCulture) +
                                         "; Decision=" + decision.Estado +
                                         "; Resultado=" + resultadoTexto,
                                resultado: decision.PuedeAdmitir ? ResultadoAuditoria.Exitoso : ResultadoAuditoria.Denegado,
                                operadorExplicito: solicitud.Operador);
                            Auditoria.RegistrarEnTransaccion(conn, tx, evento);
                        }

                        tx.Commit();
                        return resultado;
                    }
                    catch
                    {
                        try { tx.Rollback(); } catch { }
                        throw;
                    }
                }
            }
        }

        private static DatosSocioAcceso LeerSocioBloqueado(
            SqlConnection conn,
            SqlTransaction tx,
            long idMiembro,
            out DateTime ahoraLocal,
            out DateTime ahoraUtc)
        {
            // La fila del socio se bloquea con UPDLOCK + HOLDLOCK hasta el fin de la transacción:
            // dos lecturas simultáneas del mismo socio (dos puestos o lecturas repetidas) se serializan aquí.
            const string query = @"
                SELECT
                    SYSDATETIME() AS AhoraLocal,
                    SYSUTCDATETIME() AS AhoraUtc,
                    m.id,
                    m.nombre,
                    m.idMembresia,
                    m.fechaInicio,
                    m.fechaFin,
                    me.nombre AS NombrePlan
                FROM (SELECT 1 AS uno) AS s
                LEFT JOIN dbo.Miembros AS m WITH (UPDLOCK, HOLDLOCK, ROWLOCK)
                    ON m.id = @IdMiembro
                LEFT JOIN dbo.Membresias AS me
                    ON me.id = m.idMembresia;";

            using (SqlCommand cmd = new SqlCommand(query, conn, tx))
            {
                cmd.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = idMiembro;
                using (SqlDataReader reader = cmd.ExecuteReader())
                {
                    if (!reader.Read())
                    {
                        throw new InvalidOperationException("SQL Server no devolvió la hora del servidor.");
                    }

                    ahoraLocal = reader.GetDateTime(0);
                    ahoraUtc = DateTime.SpecifyKind(reader.GetDateTime(1), DateTimeKind.Utc);

                    DatosSocioAcceso datos = new DatosSocioAcceso { IdMiembro = idMiembro, Existe = !reader.IsDBNull(2) };
                    if (datos.Existe)
                    {
                        datos.Nombre = reader.IsDBNull(3) ? string.Empty : reader.GetString(3);
                        datos.IdMembresia = reader.IsDBNull(4) ? (long?)null : reader.GetInt64(4);
                        datos.FechaInicio = reader.IsDBNull(5) ? (DateTime?)null : reader.GetDateTime(5);
                        datos.FechaFin = reader.IsDBNull(6) ? (DateTime?)null : reader.GetDateTime(6);
                        datos.NombrePlan = reader.IsDBNull(7) ? null : reader.GetString(7);
                    }

                    return datos;
                }
            }
        }

        private static bool BuscarEnVentana(
            SqlConnection conn,
            SqlTransaction tx,
            long idMiembro,
            DateTime ahoraUtc,
            int ventanaSegundos,
            out long existenteId,
            out DateTime existenteFecha)
        {
            const string query = @"
                SELECT TOP (1) id, FechaHora
                FROM dbo.Asistencias WITH (UPDLOCK, HOLDLOCK)
                WHERE IdMiembro = @IdMiembro
                  AND FechaUtc > DATEADD(SECOND, -@VentanaSegundos, @AhoraUtc)
                ORDER BY FechaUtc DESC, id DESC;";

            using (SqlCommand cmd = new SqlCommand(query, conn, tx))
            {
                cmd.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = idMiembro;
                cmd.Parameters.Add("@VentanaSegundos", SqlDbType.Int).Value = ventanaSegundos;
                cmd.Parameters.Add("@AhoraUtc", SqlDbType.DateTime2).Value = ahoraUtc;
                using (SqlDataReader reader = cmd.ExecuteReader())
                {
                    if (reader.Read())
                    {
                        existenteId = reader.GetInt64(0);
                        existenteFecha = reader.GetDateTime(1);
                        return true;
                    }
                }
            }

            existenteId = 0;
            existenteFecha = DateTime.MinValue;
            return false;
        }

        private static long Insertar(
            SqlConnection conn,
            SqlTransaction tx,
            SolicitudAsistencia solicitud,
            DatosSocioAcceso datos,
            DateTime ahoraLocal,
            DateTime ahoraUtc)
        {
            const string query = @"
                INSERT INTO dbo.Asistencias
                (
                    IdMiembro,
                    FechaHora,
                    FechaUtc,
                    Origen,
                    OperadorId,
                    OperadorUsuario,
                    Motivo,
                    NombreSocioHistorico
                )
                OUTPUT INSERTED.id
                VALUES
                (
                    @IdMiembro,
                    @FechaHora,
                    @FechaUtc,
                    @Origen,
                    @OperadorId,
                    @OperadorUsuario,
                    @Motivo,
                    @NombreSocioHistorico
                );";

            string nombre = AuditoriaSanitizador.Sanitizar(datos.Nombre, 100);
            if (string.IsNullOrWhiteSpace(nombre))
            {
                nombre = "Socio " + solicitud.IdMiembro.ToString(CultureInfo.InvariantCulture);
            }

            using (SqlCommand cmd = new SqlCommand(query, conn, tx))
            {
                cmd.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = solicitud.IdMiembro;
                cmd.Parameters.Add("@FechaHora", SqlDbType.DateTime2).Value = ahoraLocal;
                cmd.Parameters.Add("@FechaUtc", SqlDbType.DateTime2).Value = ahoraUtc;
                cmd.Parameters.Add("@Origen", SqlDbType.NVarChar, 10).Value = solicitud.Origen;
                cmd.Parameters.Add("@OperadorId", SqlDbType.BigInt).Value =
                    solicitud.Operador != null ? (object)solicitud.Operador.Id : DBNull.Value;
                cmd.Parameters.Add("@OperadorUsuario", SqlDbType.NVarChar, 50).Value =
                    solicitud.Operador != null ? (object)solicitud.Operador.Usuario : DBNull.Value;
                cmd.Parameters.Add("@Motivo", SqlDbType.NVarChar, AuditoriaSanitizador.MaxLongitudMotivo).Value =
                    string.IsNullOrWhiteSpace(solicitud.Motivo) ? (object)DBNull.Value : solicitud.Motivo;
                cmd.Parameters.Add("@NombreSocioHistorico", SqlDbType.NVarChar, 100).Value = nombre;

                object inserted = cmd.ExecuteScalar();
                long id = inserted != null && inserted != DBNull.Value ? Convert.ToInt64(inserted, CultureInfo.InvariantCulture) : 0L;
                if (id <= 0)
                {
                    throw new InvalidOperationException("No se pudo registrar la asistencia.");
                }

                return id;
            }
        }
    }

    /// <summary>
    /// Servicio Core de acceso: separa identificación (huella o ID manual), decisión de acceso y registro de asistencia.
    /// Consulta SIEMPRE SQL Server en el momento del acceso (sin caché), de modo que una renovación o una baja hechas
    /// desde otro puesto se reflejan en la siguiente lectura. Si SQL no responde devuelve DatosNoDisponibles y no admite.
    /// </summary>
    public sealed class ServicioAsistencia
    {
        public const string ClaveConfigVentanaMinutos = "AsistenciaVentanaMinutos";
        public const int VentanaMinutosPorDefecto = 5;
        public const int VentanaMinutosMinima = 1;
        public const int VentanaMinutosMaxima = 120;
        public const int LongitudMinimaMotivoManual = 5;

        private readonly IRepositorioAsistencia _repositorio;
        private readonly TimeSpan _ventana;

        public ServicioAsistencia()
            : this(new Asistencia_conexion(), TimeSpan.FromMinutes(LeerVentanaMinutos(ConfigurationManager.AppSettings[ClaveConfigVentanaMinutos])))
        {
        }

        internal ServicioAsistencia(IRepositorioAsistencia repositorio, TimeSpan ventana)
        {
            if (repositorio == null)
            {
                throw new ArgumentNullException(nameof(repositorio));
            }

            if (ventana <= TimeSpan.Zero || ventana > TimeSpan.FromMinutes(VentanaMinutosMaxima))
            {
                throw new ArgumentOutOfRangeException(nameof(ventana), "La ventana anti-duplicado debe ser mayor a cero y como máximo " + VentanaMinutosMaxima + " minutos.");
            }

            _repositorio = repositorio;
            _ventana = ventana;
        }

        /// <summary>Ventana dentro de la cual las lecturas repetidas del mismo socio no crean otra entrada.</summary>
        public TimeSpan Ventana
        {
            get { return _ventana; }
        }

        /// <summary>
        /// Interpreta el valor configurado de la ventana (minutos enteros). Valores ausentes, no numéricos
        /// o fuera de rango [1, 120] usan el valor por defecto (5 minutos).
        /// </summary>
        public static int LeerVentanaMinutos(string valorConfigurado)
        {
            int minutos;
            if (!string.IsNullOrWhiteSpace(valorConfigurado) &&
                int.TryParse(valorConfigurado.Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out minutos) &&
                minutos >= VentanaMinutosMinima &&
                minutos <= VentanaMinutosMaxima)
            {
                return minutos;
            }

            return VentanaMinutosPorDefecto;
        }

        /// <summary>
        /// Flujo con lector: la huella solo identifica al socio; la decisión se toma con datos vigentes de SQL.
        /// Lanza <see cref="AutorizacionException"/> si no hay sesión con permiso; cualquier fallo de datos devuelve DatosNoDisponibles.
        /// </summary>
        public ResultadoAcceso RegistrarPorHuella(long idMiembro)
        {
            ValidarIdMiembro(idMiembro);

            OperadorAutenticado operador;
            try
            {
                operador = Autorizacion.Exigir(PermisoOperacion.OperarAcceso, "Registrar acceso por huella");
            }
            catch (AutorizacionException)
            {
                throw;
            }
            catch (Exception ex)
            {
                // La revalidación del operador consulta SQL; si SQL cae, fallar cerrado.
                return ResultadoAcceso.NoDisponible(idMiembro, OrigenAsistencia.Huella, ex);
            }

            return Ejecutar(new SolicitudAsistencia
            {
                IdMiembro = idMiembro,
                Origen = OrigenAsistencia.Huella,
                Operador = operador,
                Motivo = null,
                VentanaSegundos = (int)_ventana.TotalSeconds
            });
        }

        /// <summary>
        /// Flujo manual sin lector: requiere operador autenticado con permiso <see cref="PermisoOperacion.RegistrarAsistenciaManual"/>
        /// y motivo; usa la misma decisión que la huella y queda auditado en la misma transacción (también si no se admite).
        /// </summary>
        public ResultadoAcceso RegistrarManual(long idMiembro, string motivo)
        {
            ValidarIdMiembro(idMiembro);

            OperadorAutenticado operador;
            try
            {
                operador = Autorizacion.Exigir(PermisoOperacion.RegistrarAsistenciaManual, "Registrar entrada manual");
            }
            catch (AutorizacionException)
            {
                throw;
            }
            catch (Exception ex)
            {
                return ResultadoAcceso.NoDisponible(idMiembro, OrigenAsistencia.Manual, ex);
            }

            string motivoLimpio = AuditoriaSanitizador.Sanitizar(motivo, AuditoriaSanitizador.MaxLongitudMotivo);
            if (string.IsNullOrWhiteSpace(motivoLimpio) || motivoLimpio.Length < LongitudMinimaMotivoManual)
            {
                throw new ArgumentException(
                    "La entrada manual exige un motivo de al menos " + LongitudMinimaMotivoManual + " caracteres (p. ej. «lector sin respuesta»).",
                    nameof(motivo));
            }

            return Ejecutar(new SolicitudAsistencia
            {
                IdMiembro = idMiembro,
                Origen = OrigenAsistencia.Manual,
                Operador = operador,
                Motivo = motivoLimpio,
                VentanaSegundos = (int)_ventana.TotalSeconds
            });
        }

        private ResultadoAcceso Ejecutar(SolicitudAsistencia solicitud)
        {
            try
            {
                return _repositorio.EvaluarYRegistrar(solicitud);
            }
            catch (AutorizacionException)
            {
                throw;
            }
            catch (ArgumentException)
            {
                throw;
            }
            catch (Exception ex)
            {
                // SQL caído, tiempo de espera, permisos SQL o cualquier fallo de lectura/escritura: nunca admitir automáticamente.
                return ResultadoAcceso.NoDisponible(solicitud.IdMiembro, solicitud.Origen, ex);
            }
        }

        private static void ValidarIdMiembro(long idMiembro)
        {
            if (idMiembro <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(idMiembro), "El ID de socio debe ser un número entero positivo.");
            }
        }
    }
}
