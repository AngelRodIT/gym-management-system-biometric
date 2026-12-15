using System;
using System.Collections.Generic;
using System.Configuration;
using System.Data;
using System.Data.SqlClient;
using System.Globalization;
using System.Text;

namespace Gym_System.Core
{
    /// <summary>
    /// Reglas deterministas para generar, normalizar y validar referencias únicas de cobro
    /// e importes compatibles con DECIMAL(10,2).
    /// </summary>
    public static class CobroReferencia
    {
        public const int LongitudMaxima = 64;
        public const decimal MontoMinimo = -99999999.99m;
        public const decimal MontoMaximo = 99999999.99m;

        public static string GenerarNueva()
        {
            return Guid.NewGuid().ToString("D").ToLowerInvariant();
        }

        public static string Normalizar(string referenciaOperacion)
        {
            if (string.IsNullOrWhiteSpace(referenciaOperacion))
            {
                throw new ArgumentException(
                    "La referencia única de operación es obligatoria y no puede estar vacía.",
                    nameof(referenciaOperacion));
            }

            string limpia = referenciaOperacion.Trim();

            for (int i = 0; i < limpia.Length; i++)
            {
                if (char.IsControl(limpia[i]))
                {
                    throw new ArgumentException(
                        "La referencia única de operación no puede contener caracteres de control.",
                        nameof(referenciaOperacion));
                }
            }

            Guid guid;
            if (Guid.TryParse(limpia, out guid))
            {
                return guid.ToString("D").ToLowerInvariant();
            }

            if (limpia.Length > LongitudMaxima)
            {
                throw new ArgumentException(
                    string.Format(
                        CultureInfo.InvariantCulture,
                        "La referencia única de operación no puede superar {0} caracteres (recibidos: {1}).",
                        LongitudMaxima,
                        limpia.Length),
                    nameof(referenciaOperacion));
            }

            return limpia;
        }

        public static void ValidarMonto(decimal monto)
        {
            if (monto < MontoMinimo || monto > MontoMaximo)
            {
                throw new ArgumentException(
                    "El importe del cobro está fuera del rango permitido para DECIMAL(10,2) (-99999999.99 a 99999999.99).",
                    nameof(monto));
            }

            if (decimal.Round(monto, 2) != monto)
            {
                throw new ArgumentException(
                    "El importe del cobro debe tener como máximo 2 decimales (DECIMAL(10,2)).",
                    nameof(monto));
            }
        }
    }

    /// <summary>
    /// Excepción lanzada cuando se intenta reutilizar una ReferenciaOperacion existente
    /// con un socio, plan o importe distinto al pago ya persistido.
    /// </summary>
    public sealed class ConflictoReferenciaOperacionException : InvalidOperationException
    {
        public string ReferenciaOperacion { get; }

        public ConflictoReferenciaOperacionException(string referenciaOperacion, string message)
            : base(message)
        {
            ReferenciaOperacion = referenciaOperacion;
        }
    }

    /// <summary>
    /// Solicitud inmutable y validada de cobro de membresía con socio y referencia única de operación.
    /// </summary>
    public sealed class SolicitudCobro
    {
        public long IdMiembro { get; }
        public long IdMembresia { get; }
        public DateTime FechaPago { get; }
        public decimal? Monto { get; }
        public string ReferenciaOperacion { get; }

        public SolicitudCobro(
            long idMiembro,
            long idMembresia,
            string referenciaOperacion,
            DateTime? fechaPago = null,
            decimal? monto = null)
        {
            if (idMiembro <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(idMiembro), "El socio del cobro debe ser un identificador válido mayor a cero.");
            }

            if (idMembresia <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(idMembresia), "El plan de membresía debe ser un identificador válido mayor a cero.");
            }

            string referenciaNormalizada = CobroReferencia.Normalizar(referenciaOperacion);

            if (monto.HasValue)
            {
                CobroReferencia.ValidarMonto(monto.Value);
            }

            IdMiembro = idMiembro;
            IdMembresia = idMembresia;
            FechaPago = fechaPago ?? DateTime.Now;
            Monto = monto;
            ReferenciaOperacion = referenciaNormalizada;
        }
    }

    /// <summary>
    /// Registro persistido en dbo.Pagos, incluyendo vinculación a socio, referencia única
    /// e instantánea histórica del plan e importe cobrado.
    /// </summary>
    public sealed class PagoRegistrado
    {
        public long Id { get; set; }
        public long? IdMiembro { get; set; }
        public long IdMembresia { get; set; }
        public DateTime Fecha { get; set; }
        public decimal Monto { get; set; }
        public string ReferenciaOperacion { get; set; }
        public string NombreSocioHistorico { get; set; }
        public string NombrePlanHistorico { get; set; }
        public decimal? PrecioPlanHistorico { get; set; }
        public int? DuracionPlanHistorico { get; set; }
        public string UnidadDuracionHistorico { get; set; }

        public bool VinculacionDesconocida
        {
            get { return !IdMiembro.HasValue; }
        }
    }

    /// <summary>
    /// Resultado de RegistrarPagoIdempotente distinguiendo un cobro nuevo de la recuperación
    /// idempotente de un pago ya confirmado.
    /// </summary>
    public sealed class ResultadoRegistroPago
    {
        public bool Exitoso { get; private set; }
        public bool FueReintentoIdempotente { get; private set; }
        public PagoRegistrado Pago { get; private set; }
        public DateTime? VigenciaInicio { get; private set; }
        public DateTime? VigenciaFin { get; private set; }
        public string MotivoFallo { get; private set; }

        public long IdPago
        {
            get { return Pago != null ? Pago.Id : 0L; }
        }

        public string ReferenciaOperacion
        {
            get { return Pago != null ? Pago.ReferenciaOperacion : null; }
        }

        private ResultadoRegistroPago()
        {
        }

        public static ResultadoRegistroPago CrearNuevo(PagoRegistrado pago, DateTime? vigenciaInicio, DateTime? vigenciaFin)
        {
            return new ResultadoRegistroPago
            {
                Exitoso = true,
                FueReintentoIdempotente = false,
                Pago = pago,
                VigenciaInicio = vigenciaInicio,
                VigenciaFin = vigenciaFin,
                MotivoFallo = null
            };
        }

        public static ResultadoRegistroPago CrearReintento(PagoRegistrado pago, DateTime? vigenciaInicio, DateTime? vigenciaFin)
        {
            return new ResultadoRegistroPago
            {
                Exitoso = true,
                FueReintentoIdempotente = true,
                Pago = pago,
                VigenciaInicio = vigenciaInicio,
                VigenciaFin = vigenciaFin,
                MotivoFallo = null
            };
        }

        public static ResultadoRegistroPago CrearRechazado(string motivo)
        {
            return new ResultadoRegistroPago
            {
                Exitoso = false,
                FueReintentoIdempotente = false,
                Pago = null,
                VigenciaInicio = null,
                VigenciaFin = null,
                MotivoFallo = motivo
            };
        }
    }

    /// <summary>
    /// Clave determinista de un intento de cobro pendiente (socio + plan + importe + fecha)
    /// para conservar la ReferenciaOperacion entre cierres/reaperturas de PagoButWindow.
    /// </summary>
    public sealed class ClaveOperacionCobro : IEquatable<ClaveOperacionCobro>
    {
        public long IdMiembro { get; }
        public long IdMembresia { get; }
        public decimal Monto { get; }
        public DateTime FechaPago { get; }

        public ClaveOperacionCobro(long idMiembro, long idMembresia, decimal monto, DateTime fechaPago)
        {
            IdMiembro = idMiembro;
            IdMembresia = idMembresia;
            Monto = decimal.Round(monto, 2);
            FechaPago = fechaPago;
        }

        public bool Equals(ClaveOperacionCobro other)
        {
            if (ReferenceEquals(other, null))
            {
                return false;
            }

            if (ReferenceEquals(this, other))
            {
                return true;
            }

            return IdMiembro == other.IdMiembro
                && IdMembresia == other.IdMembresia
                && Monto == other.Monto
                && FechaPago == other.FechaPago;
        }

        public override bool Equals(object obj)
        {
            return Equals(obj as ClaveOperacionCobro);
        }

        public override int GetHashCode()
        {
            unchecked
            {
                int hash = 17;
                hash = (hash * 31) + IdMiembro.GetHashCode();
                hash = (hash * 31) + IdMembresia.GetHashCode();
                hash = (hash * 31) + Monto.GetHashCode();
                hash = (hash * 31) + FechaPago.GetHashCode();
                return hash;
            }
        }
    }

    /// <summary>
    /// Registro thread-safe a nivel de aplicación para referencias GUID de cobros pendientes.
    /// Sobrevive al cierre y reapertura de PagoButWindow (por ejemplo tras bloqueo por inactividad).
    /// Riesgo residual documentado: vive en la memoria del proceso local; reiniciar la aplicación
    /// limpia las referencias pendientes no confirmadas.
    /// </summary>
    public sealed class RegistroReferenciasCobroPendientes
    {
        private static readonly RegistroReferenciasCobroPendientes _aplicacion = new RegistroReferenciasCobroPendientes();

        private readonly object _sync = new object();
        private readonly Func<string> _generadorReferencia;
        private readonly Dictionary<ClaveOperacionCobro, string> _pendientes = new Dictionary<ClaveOperacionCobro, string>();

        public static RegistroReferenciasCobroPendientes Aplicacion
        {
            get { return _aplicacion; }
        }

        public RegistroReferenciasCobroPendientes()
            : this(CobroReferencia.GenerarNueva)
        {
        }

        public RegistroReferenciasCobroPendientes(Func<string> generadorReferencia)
        {
            if (generadorReferencia == null)
            {
                throw new ArgumentNullException(nameof(generadorReferencia));
            }

            _generadorReferencia = generadorReferencia;
        }

        public int CantidadPendientes
        {
            get
            {
                lock (_sync)
                {
                    return _pendientes.Count;
                }
            }
        }

        public bool TryObtenerPendiente(ClaveOperacionCobro clave, out string referencia)
        {
            if (clave == null)
            {
                throw new ArgumentNullException(nameof(clave));
            }

            lock (_sync)
            {
                return _pendientes.TryGetValue(clave, out referencia);
            }
        }

        public string ObtenerOCrear(ClaveOperacionCobro clave, out bool eraPendiente)
        {
            if (clave == null)
            {
                throw new ArgumentNullException(nameof(clave));
            }

            lock (_sync)
            {
                string existente;
                if (_pendientes.TryGetValue(clave, out existente) && !string.IsNullOrWhiteSpace(existente))
                {
                    eraPendiente = true;
                    return existente;
                }

                string nueva = CobroReferencia.Normalizar(_generadorReferencia());
                _pendientes[clave] = nueva;
                eraPendiente = false;
                return nueva;
            }
        }

        /// <summary>
        /// Busca cualquier referencia pendiente del socio sin importar plan, importe ni fecha, para que
        /// PagoButWindow consulte siempre el servidor antes de generar un GUID nuevo aunque al reabrir
        /// el diálogo el selector de fecha o el plan hayan cambiado (p. ej. vuelva a DateTime.Today).
        /// </summary>
        public bool TryObtenerPendientePorSocio(long idMiembro, out ClaveOperacionCobro clave, out string referencia)
        {
            lock (_sync)
            {
                foreach (KeyValuePair<ClaveOperacionCobro, string> par in _pendientes)
                {
                    if (par.Key.IdMiembro == idMiembro && !string.IsNullOrWhiteSpace(par.Value))
                    {
                        clave = par.Key;
                        referencia = par.Value;
                        return true;
                    }
                }
            }

            clave = null;
            referencia = null;
            return false;
        }

        public bool Confirmar(ClaveOperacionCobro clave)
        {
            if (clave == null)
            {
                return false;
            }

            lock (_sync)
            {
                return _pendientes.Remove(clave);
            }
        }

        public bool Descartar(ClaveOperacionCobro clave)
        {
            if (clave == null)
            {
                return false;
            }

            lock (_sync)
            {
                return _pendientes.Remove(clave);
            }
        }

        public void LimpiarTodo()
        {
            lock (_sync)
            {
                _pendientes.Clear();
            }
        }
    }

    /// <summary>
    /// Controla el ciclo de vida de la referencia única generada en la UI por intento de cobro,
    /// respaldado por un registro a nivel de aplicación (clave socio+plan+importe+fecha) para
    /// reutilizar la referencia pendiente al reabrir el diálogo tras un cierre o bloqueo por inactividad.
    /// </summary>
    public sealed class ControlReintentoCobro
    {
        private readonly RegistroReferenciasCobroPendientes _registro;
        private ClaveOperacionCobro _claveActiva;
        private string _referenciaActiva;

        public ControlReintentoCobro()
            : this(RegistroReferenciasCobroPendientes.Aplicacion)
        {
        }

        public ControlReintentoCobro(RegistroReferenciasCobroPendientes registro)
        {
            if (registro == null)
            {
                throw new ArgumentNullException(nameof(registro));
            }

            _registro = registro;
        }

        public ControlReintentoCobro(Func<string> generadorReferencia)
            : this(new RegistroReferenciasCobroPendientes(generadorReferencia))
        {
        }

        public string ReferenciaActiva
        {
            get { return _referenciaActiva; }
        }

        public bool TryObtenerReferenciaPendiente(long idMiembro, long idMembresia, DateTime fechaPago, decimal monto, out string referencia)
        {
            ClaveOperacionCobro clave = new ClaveOperacionCobro(idMiembro, idMembresia, monto, fechaPago);
            return _registro.TryObtenerPendiente(clave, out referencia);
        }

        public bool TryObtenerPendientePorSocio(long idMiembro, out ClaveOperacionCobro clave, out string referencia)
        {
            return _registro.TryObtenerPendientePorSocio(idMiembro, out clave, out referencia);
        }

        public string ObtenerOReutilizarReferencia(long idMiembro, long idMembresia, DateTime fechaPago, decimal monto)
        {
            bool eraPendiente;
            return ObtenerOReutilizarReferencia(idMiembro, idMembresia, fechaPago, monto, out eraPendiente);
        }

        public string ObtenerOReutilizarReferencia(long idMiembro, long idMembresia, DateTime fechaPago, decimal monto, out bool eraPendiente)
        {
            ClaveOperacionCobro clave = new ClaveOperacionCobro(idMiembro, idMembresia, monto, fechaPago);
            string referencia = _registro.ObtenerOCrear(clave, out eraPendiente);
            _claveActiva = clave;
            _referenciaActiva = referencia;
            return referencia;
        }

        public void ConfirmarCompletado()
        {
            if (_claveActiva != null)
            {
                _registro.Confirmar(_claveActiva);
            }

            _claveActiva = null;
            _referenciaActiva = null;
        }

        public void ConfirmarCompletado(long idMiembro, long idMembresia, DateTime fechaPago, decimal monto)
        {
            ClaveOperacionCobro clave = new ClaveOperacionCobro(idMiembro, idMembresia, monto, fechaPago);
            _registro.Confirmar(clave);
            if (_claveActiva != null && _claveActiva.Equals(clave))
            {
                _claveActiva = null;
                _referenciaActiva = null;
            }
        }

        public void DescartarPendiente()
        {
            if (_claveActiva != null)
            {
                _registro.Descartar(_claveActiva);
            }

            _claveActiva = null;
            _referenciaActiva = null;
        }

        public void DescartarPendiente(long idMiembro, long idMembresia, DateTime fechaPago, decimal monto)
        {
            ClaveOperacionCobro clave = new ClaveOperacionCobro(idMiembro, idMembresia, monto, fechaPago);
            _registro.Descartar(clave);
            if (_claveActiva != null && _claveActiva.Equals(clave))
            {
                _claveActiva = null;
                _referenciaActiva = null;
            }
        }

        public void Reiniciar()
        {
            DescartarPendiente();
        }
    }

    public class Miembro_Conexion : IRepositorioMiembros
    {
        private readonly string connectionString;

        public ResultadoRegistroPago UltimoResultadoPago { get; private set; }

        public Miembro_Conexion()
        {
            ConnectionStringSettings settings = ConfigurationManager.ConnectionStrings["GymDbConnection"];
            if (settings == null || string.IsNullOrWhiteSpace(settings.ConnectionString))
            {
                throw new InvalidOperationException("No se encontró la cadena de conexión 'GymDbConnection' en la configuración.");
            }

            connectionString = settings.ConnectionString;
        }

        /// <summary>
        /// Constructor con cadena de conexión explícita (seam para pruebas con SQL aislado).
        /// </summary>
        public Miembro_Conexion(string customConnectionString)
        {
            if (string.IsNullOrWhiteSpace(customConnectionString))
            {
                throw new ArgumentException("La cadena de conexión no puede estar vacía.", nameof(customConnectionString));
            }

            connectionString = customConnectionString;
        }

        public void InsertarMiembro(Miembros_agregar miembro)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.AltaSocio,
                "Registrar nuevo socio");

            MiembrosValidacionResultado validacion = MiembrosValidador.ValidarEntidadParaAlta(miembro);
            if (!validacion.EsValido)
            {
                throw new ArgumentException(validacion.ResumenErrores, nameof(miembro));
            }

            string estadoNormalizado = !string.IsNullOrWhiteSpace(miembro.Estado)
                ? miembro.Estado.Trim()
                : "Activo";

            using (SqlConnection connection = new SqlConnection(connectionString))
            {
                try
                {
                    connection.Open();
                    using (SqlTransaction transaccion = connection.BeginTransaction())
                    {
                        try
                        {
                            const string query = @"
                        INSERT INTO dbo.Miembros
                          (nombre, telefono, direccion, edad,
                           estado, fechaRegistro, fechaInicio,
                           fechaFin, idMembresia, huella)
                        VALUES
                          (@nombre, @telefono, @direccion, @edad,
                           @estado, @fechaRegistro, @fechaInicio,
                           @fechaFin, @idMembresia, @huella);
                        SELECT CAST(SCOPE_IDENTITY() AS BIGINT);";

                            long nuevoId;
                            using (SqlCommand command = new SqlCommand(query, connection, transaccion))
                            {
                                command.Parameters.Add("@nombre", SqlDbType.NVarChar, MiembrosValidador.NombreLongitudMaxima).Value = validacion.NombreNormalizado;
                                command.Parameters.Add("@telefono", SqlDbType.NVarChar, MiembrosValidador.TelefonoLongitudMaxima).Value = validacion.TelefonoNormalizado;
                                command.Parameters.Add("@direccion", SqlDbType.NVarChar, MiembrosValidador.DireccionLongitudMaxima).Value = validacion.DireccionNormalizada;
                                command.Parameters.Add("@edad", SqlDbType.Int).Value = validacion.EdadValidada.Value;
                                command.Parameters.Add("@estado", SqlDbType.NVarChar, MiembrosValidador.EstadoLongitudMaxima).Value = estadoNormalizado;
                                command.Parameters.Add("@fechaRegistro", SqlDbType.DateTime).Value = miembro.FechaRegistro;
                                command.Parameters.Add("@fechaInicio", SqlDbType.DateTime).Value = miembro.FechaInicio.HasValue ? (object)miembro.FechaInicio.Value : DBNull.Value;
                                command.Parameters.Add("@fechaFin", SqlDbType.DateTime).Value = miembro.FechaFin.HasValue ? (object)miembro.FechaFin.Value : DBNull.Value;
                                command.Parameters.Add("@idMembresia", SqlDbType.BigInt).Value = miembro.IdMembresia.HasValue ? (object)miembro.IdMembresia.Value : DBNull.Value;
                                command.Parameters.Add("@huella", SqlDbType.NVarChar, -1).Value =
                                    !string.IsNullOrEmpty(miembro.TemplateHuella)
                                        ? (object)miembro.TemplateHuella
                                        : DBNull.Value;

                                object scalarResult = command.ExecuteScalar();
                                if (scalarResult == null || scalarResult == DBNull.Value)
                                {
                                    throw new InvalidOperationException("No se insertó ninguna fila.");
                                }

                                nuevoId = Convert.ToInt64(scalarResult);
                                if (nuevoId <= 0)
                                {
                                    throw new InvalidOperationException("No se obtuvo un identificador válido para el socio insertado.");
                                }
                            }

                            // Auditoría atómica sin plantilla biométrica ni datos innecesarios
                            EventoAuditoria evento = Auditoria.ConstruirEvento(
                                CategoriaAuditoria.Socio,
                                OperacionAuditoria.SocioCrear,
                                entidad: "Miembro",
                                entidadId: nuevoId,
                                motivo: null,
                                detalle: "SocioId=" + nuevoId + "; Estado=" + estadoNormalizado,
                                resultado: ResultadoAuditoria.Exitoso,
                                operadorExplicito: operador);

                            Auditoria.RegistrarEnTransaccion(connection, transaccion, evento);
                            transaccion.Commit();

                            miembro.id = nuevoId;
                            miembro.Nombre = validacion.NombreNormalizado;
                            miembro.Telefono = validacion.TelefonoNormalizado;
                            miembro.Direccion = validacion.DireccionNormalizada;
                            miembro.Edad = validacion.EdadValidada.Value;
                            miembro.Estado = estadoNormalizado;

                            NotificadorCambioMiembro.Notificar();
                        }
                        catch
                        {
                            try { transaccion.Rollback(); } catch { }
                            throw;
                        }
                    }
                }
                catch (AutorizacionException)
                {
                    throw;
                }
                catch (Exception ex)
                {
                    throw new Exception("Error al insertar miembro: " + ex.Message, ex);
                }
            }
        }

        public void ActualizarMiembro(Miembros_agregar miembro)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.EditarSocio,
                "Editar datos de socio");

            MiembrosValidacionResultado validacion = MiembrosValidador.ValidarEntidadParaEdicion(miembro);
            if (!validacion.EsValido)
            {
                throw new ArgumentException(validacion.ResumenErrores, nameof(miembro));
            }

            using (SqlConnection connection = new SqlConnection(connectionString))
            {
                try
                {
                    connection.Open();
                    using (SqlTransaction transaccion = connection.BeginTransaction())
                    {
                        try
                        {
                            const string query = @"
                        UPDATE dbo.Miembros
                        SET
                            nombre = @nombre,
                            edad = @edad,
                            direccion = @direccion,
                            telefono = @telefono
                        WHERE id = @id";

                            using (SqlCommand command = new SqlCommand(query, connection, transaccion))
                            {
                                command.Parameters.Add("@id", SqlDbType.BigInt).Value = miembro.id;
                                command.Parameters.Add("@nombre", SqlDbType.NVarChar, MiembrosValidador.NombreLongitudMaxima).Value = validacion.NombreNormalizado;
                                command.Parameters.Add("@edad", SqlDbType.Int).Value = validacion.EdadValidada.Value;
                                command.Parameters.Add("@direccion", SqlDbType.NVarChar, MiembrosValidador.DireccionLongitudMaxima).Value = validacion.DireccionNormalizada;
                                command.Parameters.Add("@telefono", SqlDbType.NVarChar, MiembrosValidador.TelefonoLongitudMaxima).Value = validacion.TelefonoNormalizado;

                                int rowsAffected = command.ExecuteNonQuery();
                                if (rowsAffected <= 0)
                                {
                                    throw new InvalidOperationException("No se actualizó el miembro.");
                                }
                            }

                            EventoAuditoria evento = Auditoria.ConstruirEvento(
                                CategoriaAuditoria.Socio,
                                OperacionAuditoria.SocioEditar,
                                entidad: "Miembro",
                                entidadId: miembro.id,
                                motivo: null,
                                detalle: "SocioId=" + miembro.id + "; Campos=nombre,telefono,direccion,edad",
                                resultado: ResultadoAuditoria.Exitoso,
                                operadorExplicito: operador);

                            Auditoria.RegistrarEnTransaccion(connection, transaccion, evento);
                            transaccion.Commit();

                            miembro.Nombre = validacion.NombreNormalizado;
                            miembro.Telefono = validacion.TelefonoNormalizado;
                            miembro.Direccion = validacion.DireccionNormalizada;
                            miembro.Edad = validacion.EdadValidada.Value;

                            NotificadorCambioMiembro.Notificar();
                        }
                        catch
                        {
                            try { transaccion.Rollback(); } catch { }
                            throw;
                        }
                    }
                }
                catch (AutorizacionException)
                {
                    throw;
                }
                catch (Exception ex)
                {
                    throw new Exception("Error al actualizar el miembro: " + ex.Message, ex);
                }
            }
        }

        public void ActualizarMiembroCampos(MiembroEdicionSolicitud solicitud)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.EditarSocio,
                "Editar campos de socio");

            MiembrosValidacionResultado validacion = MiembrosValidador.ValidarSolicitudEdicionParcial(solicitud);
            if (!validacion.EsValido)
            {
                throw new ArgumentException(validacion.ResumenErrores, nameof(solicitud));
            }

            if (!solicitud.TieneCambios)
            {
                return;
            }

            List<string> asignaciones = new List<string>();
            List<string> camposAudit = new List<string>();
            if (solicitud.ActualizarNombre)
            {
                asignaciones.Add("nombre = @nombre");
                camposAudit.Add("nombre");
            }
            if (solicitud.ActualizarTelefono)
            {
                asignaciones.Add("telefono = @telefono");
                camposAudit.Add("telefono");
            }
            if (solicitud.ActualizarDireccion)
            {
                asignaciones.Add("direccion = @direccion");
                camposAudit.Add("direccion");
            }
            if (solicitud.ActualizarEdad)
            {
                asignaciones.Add("edad = @edad");
                camposAudit.Add("edad");
            }

            string query = "UPDATE dbo.Miembros SET " + string.Join(", ", asignaciones) + " WHERE id = @id";

            using (SqlConnection connection = new SqlConnection(connectionString))
            {
                try
                {
                    connection.Open();
                    using (SqlTransaction transaccion = connection.BeginTransaction())
                    {
                        try
                        {
                            using (SqlCommand command = new SqlCommand(query, connection, transaccion))
                            {
                                command.Parameters.Add("@id", SqlDbType.BigInt).Value = solicitud.IdUsuario;

                                if (solicitud.ActualizarNombre)
                                {
                                    command.Parameters.Add("@nombre", SqlDbType.NVarChar, MiembrosValidador.NombreLongitudMaxima).Value =
                                        validacion.NombreNormalizado ?? string.Empty;
                                }
                                if (solicitud.ActualizarTelefono)
                                {
                                    command.Parameters.Add("@telefono", SqlDbType.NVarChar, MiembrosValidador.TelefonoLongitudMaxima).Value =
                                        validacion.TelefonoNormalizado != null ? (object)validacion.TelefonoNormalizado : DBNull.Value;
                                }
                                if (solicitud.ActualizarDireccion)
                                {
                                    command.Parameters.Add("@direccion", SqlDbType.NVarChar, MiembrosValidador.DireccionLongitudMaxima).Value =
                                        validacion.DireccionNormalizada != null ? (object)validacion.DireccionNormalizada : DBNull.Value;
                                }
                                if (solicitud.ActualizarEdad)
                                {
                                    command.Parameters.Add("@edad", SqlDbType.Int).Value =
                                        validacion.EdadValidada.HasValue ? (object)validacion.EdadValidada.Value : DBNull.Value;
                                }

                                int rowsAffected = command.ExecuteNonQuery();
                                if (rowsAffected <= 0)
                                {
                                    throw new InvalidOperationException("No se actualizó el miembro.");
                                }
                            }

                            EventoAuditoria evento = Auditoria.ConstruirEvento(
                                CategoriaAuditoria.Socio,
                                OperacionAuditoria.SocioEditar,
                                entidad: "Miembro",
                                entidadId: solicitud.IdUsuario,
                                motivo: null,
                                detalle: "SocioId=" + solicitud.IdUsuario + "; Campos=" + string.Join(",", camposAudit),
                                resultado: ResultadoAuditoria.Exitoso,
                                operadorExplicito: operador);

                            Auditoria.RegistrarEnTransaccion(connection, transaccion, evento);
                            transaccion.Commit();

                            NotificadorCambioMiembro.Notificar();
                        }
                        catch
                        {
                            try { transaccion.Rollback(); } catch { }
                            throw;
                        }
                    }
                }
                catch (AutorizacionException)
                {
                    throw;
                }
                catch (Exception ex)
                {
                    throw new Exception("Error al actualizar el miembro: " + ex.Message, ex);
                }
            }
        }

        public DataTable ObtenerMiembros()
        {
            Autorizacion.Exigir(PermisoOperacion.VerSocios, "Consultar lista de socios");

            DataTable dt = new DataTable();

            using (SqlConnection connection = new SqlConnection(connectionString))
            {
                connection.Open();

                string query = @"
            SELECT 
                m.id, 
                m.nombre, 
                m.telefono, 
                m.direccion, 
                m.edad, 
                m.estado, 
                m.fechaRegistro, 
                m.fechaInicio, 
                m.fechaFin, 
                m.idMembresia,
                me.nombre AS NombreMembresia
            FROM Miembros m
            LEFT JOIN Membresias me ON m.idMembresia = me.id";

                using (SqlCommand cmd = new SqlCommand(query, connection))
                using (SqlDataAdapter adapter = new SqlDataAdapter(cmd))
                {
                    adapter.Fill(dt);
                }
            }

            return dt;
        }

        public DataTable ObtenerUsuarioPorId(long idUsuario)
        {
            Autorizacion.Exigir(PermisoOperacion.VerSocios, "Consultar detalle de socio");

            using (SqlConnection connection = new SqlConnection(connectionString))
            {
                string query = "SELECT * FROM Miembros WHERE id = @Id";
                SqlCommand cmd = new SqlCommand(query, connection);
                cmd.Parameters.AddWithValue("@Id", idUsuario);

                SqlDataAdapter da = new SqlDataAdapter(cmd);
                DataTable dt = new DataTable();
                da.Fill(dt);

                return dt;
            }
        }

        public bool EliminarUsuario(long idUsuario)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.EliminarSocio,
                "Eliminar socio");

            using (SqlConnection connection = new SqlConnection(connectionString))
            {
                connection.Open();
                using (SqlTransaction transaccion = connection.BeginTransaction())
                {
                    try
                    {
                        string query = "DELETE FROM Miembros WHERE id = @id";
                        int rowsAffected;
                        using (SqlCommand cmd = new SqlCommand(query, connection, transaccion))
                        {
                            cmd.Parameters.Add("@id", SqlDbType.BigInt).Value = idUsuario;
                            rowsAffected = cmd.ExecuteNonQuery();
                        }

                        if (rowsAffected <= 0)
                        {
                            transaccion.Rollback();
                            return false;
                        }

                        EventoAuditoria evento = Auditoria.ConstruirEvento(
                            CategoriaAuditoria.Socio,
                            OperacionAuditoria.SocioEliminar,
                            entidad: "Miembro",
                            entidadId: idUsuario,
                            motivo: null,
                            detalle: "SocioId=" + idUsuario + "; Operacion=Baja",
                            resultado: ResultadoAuditoria.Exitoso,
                            operadorExplicito: operador);

                        Auditoria.RegistrarEnTransaccion(connection, transaccion, evento);
                        transaccion.Commit();

                        NotificadorCambioMiembro.Notificar();
                        return true;
                    }
                    catch
                    {
                        try { transaccion.Rollback(); } catch { }
                        throw;
                    }
                }
            }
        }

        /// <summary>
        /// Registra un pago y actualiza la membresía del miembro de forma atómica, thread-safe e idempotente,
        /// vinculando el pago al socio con referencia única de operación e instantánea histórica del plan,
        /// incluyendo el registro de auditoría COBRO_PLAN dentro de la misma transacción SQL.
        /// Consulta la vigencia actual del miembro bajo la misma transacción (con bloqueo UPDLOCK/ROWLOCK)
        /// y calcula la nueva vigencia preservando días activos restantes mediante VigenciaCalculador.
        /// Ante reintento con la misma referencia de operación (o violación del índice UNIQUE SQL),
        /// devuelve el pago existente sin duplicar el cobro ni volver a extender la vigencia.
        /// </summary>
        public bool RegistrarPago(
            long idMiembro,
            long idMembresia,
            DateTime? fechaPago = null,
            decimal? monto = null,
            string referenciaOperacion = null)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.CobrarPlan,
                "Cobrar plan de membresía");

            string referenciaEfectiva = referenciaOperacion == null
                ? CobroReferencia.GenerarNueva()
                : referenciaOperacion;

            SolicitudCobro solicitud = new SolicitudCobro(
                idMiembro,
                idMembresia,
                referenciaEfectiva,
                fechaPago,
                monto);

            ResultadoRegistroPago resultado = RegistrarPagoIdempotenteInterno(solicitud, operador);
            UltimoResultadoPago = resultado;
            return resultado.Exitoso;
        }

        /// <summary>
        /// Ejecuta el cobro idempotente completo devolviendo el detalle del pago nuevo o recuperado.
        /// </summary>
        public ResultadoRegistroPago RegistrarPagoIdempotente(SolicitudCobro solicitud)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.CobrarPlan,
                "Cobrar plan de membresía");

            if (solicitud == null)
            {
                throw new ArgumentNullException(nameof(solicitud));
            }

            return RegistrarPagoIdempotenteInterno(solicitud, operador);
        }

        private ResultadoRegistroPago RegistrarPagoIdempotenteInterno(SolicitudCobro solicitud, OperadorAutenticado operador)
        {

            bool violacionUnicidad = false;
            SqlException excepcionUnicidad = null;

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlTransaction transaccion = conn.BeginTransaction())
                {
                    try
                    {
                        DateTime fechaOperacion = solicitud.FechaPago;

                        // 1. Consultar miembro bajo bloqueo transaccional (UPDLOCK) para serializar cobros sobre el mismo socio
                        DateTime? fechaInicioActual = null;
                        DateTime? fechaFinActual = null;
                        string nombreSocio = string.Empty;
                        bool miembroExiste = false;

                        const string queryMiembro = "SELECT FechaInicio, FechaFin, nombre FROM Miembros WITH (UPDLOCK, ROWLOCK) WHERE Id = @IdMiembro";
                        using (SqlCommand cmdMiembro = new SqlCommand(queryMiembro, conn, transaccion))
                        {
                            cmdMiembro.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = solicitud.IdMiembro;
                            using (SqlDataReader reader = cmdMiembro.ExecuteReader())
                            {
                                if (reader.Read())
                                {
                                    miembroExiste = true;
                                    if (!reader.IsDBNull(0))
                                        fechaInicioActual = reader.GetDateTime(0);
                                    if (!reader.IsDBNull(1))
                                        fechaFinActual = reader.GetDateTime(1);
                                    if (!reader.IsDBNull(2))
                                        nombreSocio = reader.GetString(2);
                                }
                            }
                        }

                        // 2. Comprobar si esta ReferenciaOperacion ya fue confirmada previamente (reintento idempotente,
                        //    incluso si el socio fue dado de baja posteriormente y FK ON DELETE SET NULL dejó IdMiembro = NULL)
                        PagoRegistrado pagoExistente = LeerPagoPorReferenciaInterno(conn, transaccion, solicitud.ReferenciaOperacion);
                        if (pagoExistente != null)
                        {
                            ValidarConsistenciaReintento(conn, transaccion, solicitud, pagoExistente, miembroExiste);
                            transaccion.Rollback();
                            return ResultadoRegistroPago.CrearReintento(pagoExistente, fechaInicioActual, fechaFinActual);
                        }

                        if (!miembroExiste)
                        {
                            transaccion.Rollback();
                            return ResultadoRegistroPago.CrearRechazado("No se encontró el socio indicado.");
                        }

                        // 3. Consultar duración, unidad, precio y nombre de la membresía activa bajo la transacción
                        int duracion = 0;
                        string unidadDuracion = "Meses";
                        decimal precioMembresia = 0m;
                        string nombreMembresia = string.Empty;
                        bool membresiaExiste = false;

                        const string queryMembresia = "SELECT Duracion, UnidadDuracion, Precio, Nombre FROM Membresias WITH (UPDLOCK, ROWLOCK) WHERE Id = @IdMembresia AND activa = 1";
                        using (SqlCommand cmdMembresia = new SqlCommand(queryMembresia, conn, transaccion))
                        {
                            cmdMembresia.Parameters.Add("@IdMembresia", SqlDbType.BigInt).Value = solicitud.IdMembresia;
                            using (SqlDataReader reader = cmdMembresia.ExecuteReader())
                            {
                                if (reader.Read())
                                {
                                    membresiaExiste = true;
                                    duracion = reader.GetInt32(0);
                                    unidadDuracion = reader.IsDBNull(1) ? "Meses" : reader.GetString(1);
                                    if (!reader.IsDBNull(2))
                                        precioMembresia = reader.GetDecimal(2);
                                    if (!reader.IsDBNull(3))
                                        nombreMembresia = reader.GetString(3);
                                }
                            }
                        }

                        if (!membresiaExiste)
                        {
                            transaccion.Rollback();
                            return ResultadoRegistroPago.CrearRechazado("El plan de membresía no existe o fue retirado.");
                        }

                        if (duracion <= 0)
                        {
                            transaccion.Rollback();
                            throw new InvalidOperationException("La duración del plan de membresía debe ser mayor a cero.");
                        }

                        string nombreSocioHistorico = string.IsNullOrWhiteSpace(nombreSocio) ? "Socio #" + solicitud.IdMiembro : nombreSocio.Trim();
                        string nombrePlanHistorico = string.IsNullOrWhiteSpace(nombreMembresia) ? "Plan #" + solicitud.IdMembresia : nombreMembresia.Trim();
                        string unidadDuracionHistorico = string.IsNullOrWhiteSpace(unidadDuracion) ? "Meses" : unidadDuracion.Trim();
                        decimal montoFinal = solicitud.Monto ?? precioMembresia;
                        CobroReferencia.ValidarMonto(montoFinal);
                        CobroReferencia.ValidarMonto(precioMembresia);

                        // 4. Calcular vigencia atómicamente dentro de la transacción
                        var (nuevaFechaInicio, nuevaFechaFin) = VigenciaCalculador.CalcularVigencia(
                            fechaInicioActual,
                            fechaFinActual,
                            fechaOperacion,
                            duracion,
                            unidadDuracionHistorico
                        );

                        // 5. Insertar registro en dbo.Pagos con socio, referencia única y snapshots históricos (socio y plan)
                        //    El índice UNIQUE UX_Pagos_ReferenciaOperacion en SQL Server es la garantía final contra duplicados.
                        long idPagoInsertado;
                        const string insertPago = @"
                            INSERT INTO dbo.Pagos
                                (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico,
                                 NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico)
                            OUTPUT INSERTED.id
                            VALUES
                                (@IdMembresia, @IdMiembro, @Fecha, @Monto, @ReferenciaOperacion, @NombreSocioHistorico,
                                 @NombrePlanHistorico, @PrecioPlanHistorico, @DuracionPlanHistorico, @UnidadDuracionHistorico)";

                        using (SqlCommand cmdPago = new SqlCommand(insertPago, conn, transaccion))
                        {
                            cmdPago.Parameters.Add("@IdMembresia", SqlDbType.BigInt).Value = solicitud.IdMembresia;
                            cmdPago.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = solicitud.IdMiembro;
                            cmdPago.Parameters.Add("@Fecha", SqlDbType.DateTime).Value = fechaOperacion;

                            SqlParameter pMonto = cmdPago.Parameters.Add("@Monto", SqlDbType.Decimal);
                            pMonto.Precision = 10;
                            pMonto.Scale = 2;
                            pMonto.Value = montoFinal;

                            cmdPago.Parameters.Add("@ReferenciaOperacion", SqlDbType.NVarChar, CobroReferencia.LongitudMaxima).Value = solicitud.ReferenciaOperacion;
                            cmdPago.Parameters.Add("@NombreSocioHistorico", SqlDbType.NVarChar, 100).Value = nombreSocioHistorico;
                            cmdPago.Parameters.Add("@NombrePlanHistorico", SqlDbType.NVarChar, 100).Value = nombrePlanHistorico;

                            SqlParameter pPrecioHist = cmdPago.Parameters.Add("@PrecioPlanHistorico", SqlDbType.Decimal);
                            pPrecioHist.Precision = 10;
                            pPrecioHist.Scale = 2;
                            pPrecioHist.Value = precioMembresia;

                            cmdPago.Parameters.Add("@DuracionPlanHistorico", SqlDbType.Int).Value = duracion;
                            cmdPago.Parameters.Add("@UnidadDuracionHistorico", SqlDbType.NVarChar, 20).Value = unidadDuracionHistorico;

                            object insertedPago = cmdPago.ExecuteScalar();
                            idPagoInsertado = insertedPago != null && insertedPago != DBNull.Value ? Convert.ToInt64(insertedPago) : 0L;
                            if (idPagoInsertado <= 0)
                            {
                                transaccion.Rollback();
                                return ResultadoRegistroPago.CrearRechazado("No se obtuvo un identificador válido para el pago insertado.");
                            }
                        }

                        // 6. Actualizar fechas, membresía y estado 'Activo' del miembro
                        const string updateMiembro = @"
                            UPDATE Miembros
                            SET FechaInicio = @Inicio,
                                FechaFin = @Fin,
                                IdMembresia = @IdMembresia,
                                Estado = 'Activo'
                            WHERE Id = @IdMiembro";

                        using (SqlCommand cmdUpdate = new SqlCommand(updateMiembro, conn, transaccion))
                        {
                            cmdUpdate.Parameters.Add("@Inicio", SqlDbType.DateTime).Value = nuevaFechaInicio;
                            cmdUpdate.Parameters.Add("@Fin", SqlDbType.DateTime).Value = nuevaFechaFin;
                            cmdUpdate.Parameters.Add("@IdMembresia", SqlDbType.BigInt).Value = solicitud.IdMembresia;
                            cmdUpdate.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = solicitud.IdMiembro;

                            int rowsUpdated = cmdUpdate.ExecuteNonQuery();
                            if (rowsUpdated <= 0)
                            {
                                transaccion.Rollback();
                                return ResultadoRegistroPago.CrearRechazado("No se actualizó la vigencia del socio.");
                            }
                        }

                        // 7. Registrar auditoría COBRO_PLAN dentro de la misma transacción atómica
                        string detalleCobro = string.Format(
                            CultureInfo.InvariantCulture,
                            "SocioId={0}; PlanId={1}; Plan={2}; Monto={3:0.00} MXN; Fecha={4:yyyy-MM-dd}; Ref={5}",
                            solicitud.IdMiembro,
                            solicitud.IdMembresia,
                            nombrePlanHistorico,
                            montoFinal,
                            fechaOperacion,
                            solicitud.ReferenciaOperacion);

                        EventoAuditoria evento = Auditoria.ConstruirEvento(
                            CategoriaAuditoria.Cobro,
                            OperacionAuditoria.CobroPlan,
                            entidad: "Pago",
                            entidadId: idPagoInsertado,
                            motivo: null,
                            detalle: detalleCobro,
                            resultado: ResultadoAuditoria.Exitoso,
                            operadorExplicito: operador);

                        Auditoria.RegistrarEnTransaccion(conn, transaccion, evento);

                        transaccion.Commit();

                        PagoRegistrado pagoRegistrado = new PagoRegistrado
                        {
                            Id = idPagoInsertado,
                            IdMiembro = solicitud.IdMiembro,
                            IdMembresia = solicitud.IdMembresia,
                            Fecha = fechaOperacion,
                            Monto = montoFinal,
                            ReferenciaOperacion = solicitud.ReferenciaOperacion,
                            NombreSocioHistorico = nombreSocioHistorico,
                            NombrePlanHistorico = nombrePlanHistorico,
                            PrecioPlanHistorico = precioMembresia,
                            DuracionPlanHistorico = duracion,
                            UnidadDuracionHistorico = unidadDuracionHistorico
                        };

                        NotificadorCambioMiembro.Notificar();
                        return ResultadoRegistroPago.CrearNuevo(pagoRegistrado, nuevaFechaInicio, nuevaFechaFin);
                    }
                    catch (SqlException ex) when (EsErrorClaveDuplicada(ex))
                    {
                        try { transaccion.Rollback(); } catch { }
                        violacionUnicidad = true;
                        excepcionUnicidad = ex;
                    }
                    catch (Exception)
                    {
                        try { transaccion.Rollback(); } catch { }
                        throw;
                    }
                }
            }

            if (violacionUnicidad)
            {
                return RecuperarPagoTrasViolacionUnicidad(solicitud, excepcionUnicidad);
            }

            return ResultadoRegistroPago.CrearRechazado("No se pudo completar el registro del cobro.");
        }

        /// <summary>
        /// Consulta un pago persistido por su ReferenciaOperacion única.
        /// </summary>
        public PagoRegistrado ObtenerPagoPorReferencia(string referenciaOperacion)
        {
            Autorizacion.Exigir(
                PermisoOperacion.CobrarPlan,
                "Consultar cobro por referencia de operación");

            string referenciaNormalizada = CobroReferencia.Normalizar(referenciaOperacion);

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                return LeerPagoPorReferenciaInterno(conn, null, referenciaNormalizada);
            }
        }

        /// <summary>
        /// Consulta el historial de pagos vinculados a un socio ordenados del más reciente al más antiguo.
        /// Reservado a administración (PermisoOperacion.VerReportesIngresos, igual que los reportes de #24).
        /// </summary>
        public List<PagoRegistrado> ObtenerPagosPorMiembro(long idMiembro)
        {
            Autorizacion.Exigir(
                PermisoOperacion.VerReportesIngresos,
                "Consultar historial de pagos del socio");

            if (idMiembro <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(idMiembro), "El identificador del socio debe ser mayor a cero.");
            }

            List<PagoRegistrado> lista = new List<PagoRegistrado>();

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                const string query = @"
                    SELECT
                        p.id,
                        p.IdMiembro,
                        p.IdMembresia,
                        p.Fecha,
                        p.Monto,
                        p.ReferenciaOperacion,
                        p.NombreSocioHistorico,
                        COALESCE(p.NombrePlanHistorico, m.nombre) AS NombrePlanHistorico,
                        p.PrecioPlanHistorico,
                        p.DuracionPlanHistorico,
                        p.UnidadDuracionHistorico
                    FROM dbo.Pagos AS p
                    LEFT JOIN dbo.Membresias AS m ON p.IdMembresia = m.id
                    WHERE p.IdMiembro = @IdMiembro
                    ORDER BY p.Fecha DESC, p.id DESC";

                using (SqlCommand cmd = new SqlCommand(query, conn))
                {
                    cmd.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = idMiembro;
                    using (SqlDataReader reader = cmd.ExecuteReader())
                    {
                        while (reader.Read())
                        {
                            lista.Add(MapearPagoRegistrado(reader));
                        }
                    }
                }
            }

            return lista;
        }

        private ResultadoRegistroPago RecuperarPagoTrasViolacionUnicidad(SolicitudCobro solicitud, SqlException excepcionOriginal)
        {
            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                PagoRegistrado pagoExistente = LeerPagoPorReferenciaInterno(conn, null, solicitud.ReferenciaOperacion);
                if (pagoExistente == null)
                {
                    throw excepcionOriginal;
                }

                DateTime? fechaInicioActual = null;
                DateTime? fechaFinActual = null;
                bool miembroExiste = false;
                const string queryVigencia = "SELECT FechaInicio, FechaFin FROM dbo.Miembros WHERE Id = @IdMiembro";
                using (SqlCommand cmdVig = new SqlCommand(queryVigencia, conn))
                {
                    cmdVig.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = solicitud.IdMiembro;
                    using (SqlDataReader reader = cmdVig.ExecuteReader())
                    {
                        if (reader.Read())
                        {
                            miembroExiste = true;
                            if (!reader.IsDBNull(0))
                                fechaInicioActual = reader.GetDateTime(0);
                            if (!reader.IsDBNull(1))
                                fechaFinActual = reader.GetDateTime(1);
                        }
                    }
                }

                ValidarConsistenciaReintento(conn, null, solicitud, pagoExistente, miembroExiste);
                return ResultadoRegistroPago.CrearReintento(pagoExistente, fechaInicioActual, fechaFinActual);
            }
        }

        private static PagoRegistrado LeerPagoPorReferenciaInterno(
            SqlConnection conn,
            SqlTransaction transaccion,
            string referenciaNormalizada)
        {
            const string query = @"
                SELECT
                    p.id,
                    p.IdMiembro,
                    p.IdMembresia,
                    p.Fecha,
                    p.Monto,
                    p.ReferenciaOperacion,
                    p.NombreSocioHistorico,
                    p.NombrePlanHistorico,
                    p.PrecioPlanHistorico,
                    p.DuracionPlanHistorico,
                    p.UnidadDuracionHistorico
                FROM dbo.Pagos AS p
                WHERE p.ReferenciaOperacion = @ReferenciaOperacion";

            using (SqlCommand cmd = new SqlCommand(query, conn, transaccion))
            {
                cmd.Parameters.Add("@ReferenciaOperacion", SqlDbType.NVarChar, CobroReferencia.LongitudMaxima).Value = referenciaNormalizada;
                using (SqlDataReader reader = cmd.ExecuteReader())
                {
                    if (reader.Read())
                    {
                        return MapearPagoRegistrado(reader);
                    }
                }
            }

            return null;
        }

        private static PagoRegistrado MapearPagoRegistrado(SqlDataReader reader)
        {
            return new PagoRegistrado
            {
                Id = reader.GetInt64(0),
                IdMiembro = reader.IsDBNull(1) ? (long?)null : reader.GetInt64(1),
                IdMembresia = reader.GetInt64(2),
                Fecha = reader.GetDateTime(3),
                Monto = reader.GetDecimal(4),
                ReferenciaOperacion = reader.IsDBNull(5) ? null : reader.GetString(5),
                NombreSocioHistorico = reader.IsDBNull(6) ? null : reader.GetString(6),
                NombrePlanHistorico = reader.IsDBNull(7) ? null : reader.GetString(7),
                PrecioPlanHistorico = reader.IsDBNull(8) ? (decimal?)null : reader.GetDecimal(8),
                DuracionPlanHistorico = reader.IsDBNull(9) ? (int?)null : reader.GetInt32(9),
                UnidadDuracionHistorico = reader.IsDBNull(10) ? null : reader.GetString(10)
            };
        }

        private static void ValidarConsistenciaReintento(
            SqlConnection conn,
            SqlTransaction transaccion,
            SolicitudCobro solicitud,
            PagoRegistrado pagoExistente,
            bool miembroExiste)
        {
            // Si el pago perdió su vínculo (IdMiembro NULL por ON DELETE SET NULL tras la baja del socio),
            // no basta con que el socio solicitado tampoco exista: se exige demostrar con la auditoría
            // inmutable COBRO_PLAN que el pago se registró para ese mismo socio. Así nunca se devuelve
            // como propio el pago de otro socio dado de baja.
            bool socioCoincide = pagoExistente.IdMiembro.HasValue
                ? pagoExistente.IdMiembro.Value == solicitud.IdMiembro
                : !miembroExiste && SocioOriginalVerificadoPorAuditoria(conn, transaccion, pagoExistente.Id, solicitud.IdMiembro);
            bool planCoincide = pagoExistente.IdMembresia == solicitud.IdMembresia;
            bool montoCoincide = !solicitud.Monto.HasValue || pagoExistente.Monto == solicitud.Monto.Value;

            if (!socioCoincide || !planCoincide || !montoCoincide)
            {
                throw new ConflictoReferenciaOperacionException(
                    solicitud.ReferenciaOperacion,
                    string.Format(
                        CultureInfo.InvariantCulture,
                        "La referencia de operación '{0}' ya pertenece a otro cobro registrado (PagoId={1}, SocioId={2}, PlanId={3}, Monto={4:0.00}).",
                        solicitud.ReferenciaOperacion,
                        pagoExistente.Id,
                        pagoExistente.IdMiembro.HasValue ? pagoExistente.IdMiembro.Value.ToString(CultureInfo.InvariantCulture) : "Desconocido",
                        pagoExistente.IdMembresia,
                        pagoExistente.Monto));
            }
        }

        private static bool SocioOriginalVerificadoPorAuditoria(
            SqlConnection conn,
            SqlTransaction transaccion,
            long idPago,
            long idMiembroSolicitado)
        {
            const string query = @"
                SELECT COUNT_BIG(*)
                FROM dbo.AuditoriaOperaciones
                WHERE operacion = N'COBRO_PLAN'
                  AND entidad = N'Pago'
                  AND entidadId = @IdPago
                  AND detalle LIKE @PatronSocio";

            using (SqlCommand cmd = new SqlCommand(query, conn, transaccion))
            {
                cmd.Parameters.Add("@IdPago", SqlDbType.BigInt).Value = idPago;
                cmd.Parameters.Add("@PatronSocio", SqlDbType.NVarChar, 60).Value = string.Format(
                    CultureInfo.InvariantCulture,
                    "SocioId={0};%",
                    idMiembroSolicitado);
                object resultado = cmd.ExecuteScalar();
                return resultado != null && resultado != DBNull.Value && Convert.ToInt64(resultado, CultureInfo.InvariantCulture) > 0;
            }
        }

        private static bool EsErrorClaveDuplicada(SqlException ex)
        {
            if (ex == null)
            {
                return false;
            }

            if (ex.Number == 2601 || ex.Number == 2627)
            {
                return true;
            }

            foreach (SqlError error in ex.Errors)
            {
                if (error.Number == 2601 || error.Number == 2627)
                {
                    return true;
                }
            }

            return false;
        }

        public int ActualizarEstadosMasivo(DateTime? fechaReferencia = null)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.EditarSocio,
                "Actualizar estados de vigencia masivo");

            DateTime fecha = fechaReferencia ?? DateTime.Now;

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlTransaction transaccion = conn.BeginTransaction())
                {
                    try
                    {
                        const string query = @"
                            UPDATE Miembros
                            SET estado = CASE
                                WHEN fechaInicio <= @fecha AND fechaFin >= @fecha THEN 'Activo'
                                ELSE 'Inactivo'
                            END
                            WHERE fechaInicio IS NOT NULL AND fechaFin IS NOT NULL";

                        int affected;
                        using (SqlCommand command = new SqlCommand(query, conn, transaccion))
                        {
                            command.Parameters.Add("@fecha", SqlDbType.DateTime).Value = fecha;
                            affected = command.ExecuteNonQuery();
                        }

                        EventoAuditoria evento = Auditoria.ConstruirEvento(
                            CategoriaAuditoria.Socio,
                            OperacionAuditoria.SocioActualizarEstadosMasivo,
                            entidad: "Miembro",
                            entidadId: null,
                            motivo: null,
                            detalle: string.Format(
                                CultureInfo.InvariantCulture,
                                "FilasActualizadas={0}; FechaReferencia={1:yyyy-MM-dd}; Operador={2}",
                                affected,
                                fecha,
                                operador.Usuario),
                            resultado: ResultadoAuditoria.Exitoso,
                            operadorExplicito: operador);

                        Auditoria.RegistrarEnTransaccion(conn, transaccion, evento);
                        transaccion.Commit();

                        NotificadorCambioMiembro.Notificar();
                        return affected;
                    }
                    catch
                    {
                        try { transaccion.Rollback(); } catch { }
                        throw;
                    }
                }
            }
        }

        public List<Miembros_agregar> ObtenerTodosLosMiembros()
        {
            Autorizacion.Exigir(PermisoOperacion.VerSocios, "Consultar vigencias de socios");

            List<Miembros_agregar> lista = new List<Miembros_agregar>();

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                string query = "SELECT id, fechaInicio, fechaFin FROM miembros";
                SqlCommand command = new SqlCommand(query, conn);
                SqlDataReader reader = command.ExecuteReader();

                while (reader.Read())
                {
                    lista.Add(new Miembros_agregar
                    {
                        id = Convert.ToInt64(reader["id"]),
                        FechaInicio = reader["fechaInicio"] != DBNull.Value ? (DateTime?)Convert.ToDateTime(reader["fechaInicio"]) : null,
                        FechaFin = reader["fechaFin"] != DBNull.Value ? (DateTime?)Convert.ToDateTime(reader["fechaFin"]) : null
                    });
                }
            }

            return lista;
        }

        public void ActualizarEstadoMiembro(long id, string nuevoEstado)
        {
            Autorizacion.Exigir(PermisoOperacion.EditarSocio, "Actualizar estado de socio");

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                string query = "UPDATE miembros SET estado = @estado WHERE id = @id";
                SqlCommand command = new SqlCommand(query, conn);
                command.Parameters.AddWithValue("@estado", nuevoEstado);
                command.Parameters.AddWithValue("@id", id);
                command.ExecuteNonQuery();
                NotificadorCambioMiembro.Notificar();
            }
        }

        /// <summary>
        /// Registra únicamente el asiento histórico de pago en dbo.Pagos (sin extender vigencia),
        /// exigiendo socio válido, referencia única de operación e instantánea histórica del plan,
        /// con idempotencia por ReferenciaOperacion y auditoría atómica COBRO_PLAN.
        /// </summary>
        public bool RegistrarPagoHistorial(
            long idMembresia,
            DateTime fechaPago,
            decimal monto,
            long? idMiembro = null,
            string referenciaOperacion = null)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.CobrarPlan,
                "Registrar historial de cobro de plan");

            if (!idMiembro.HasValue || idMiembro.Value <= 0)
            {
                throw new ArgumentException(
                    "Cada cobro nuevo requiere un socio válido (idMiembro > 0).",
                    nameof(idMiembro));
            }

            string referenciaEfectiva = referenciaOperacion == null
                ? CobroReferencia.GenerarNueva()
                : referenciaOperacion;

            SolicitudCobro solicitud = new SolicitudCobro(
                idMiembro.Value,
                idMembresia,
                referenciaEfectiva,
                fechaPago,
                monto);

            bool violacionUnicidad = false;
            SqlException excepcionUnicidad = null;

            using (SqlConnection connection = new SqlConnection(connectionString))
            {
                connection.Open();
                using (SqlTransaction transaccion = connection.BeginTransaction())
                {
                    try
                    {
                        bool miembroExiste = false;
                        string nombreSocio = string.Empty;
                        const string queryMiembro = "SELECT nombre FROM dbo.Miembros WITH (UPDLOCK, ROWLOCK) WHERE id = @IdMiembro";
                        using (SqlCommand cmdMiembro = new SqlCommand(queryMiembro, connection, transaccion))
                        {
                            cmdMiembro.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = solicitud.IdMiembro;
                            using (SqlDataReader reader = cmdMiembro.ExecuteReader())
                            {
                                if (reader.Read())
                                {
                                    miembroExiste = true;
                                    if (!reader.IsDBNull(0))
                                        nombreSocio = reader.GetString(0);
                                }
                            }
                        }

                        PagoRegistrado pagoExistente = LeerPagoPorReferenciaInterno(connection, transaccion, solicitud.ReferenciaOperacion);
                        if (pagoExistente != null)
                        {
                            ValidarConsistenciaReintento(connection, transaccion, solicitud, pagoExistente, miembroExiste);
                            transaccion.Rollback();
                            UltimoResultadoPago = ResultadoRegistroPago.CrearReintento(pagoExistente, null, null);
                            return true;
                        }

                        if (!miembroExiste)
                        {
                            transaccion.Rollback();
                            UltimoResultadoPago = ResultadoRegistroPago.CrearRechazado("No se encontró el socio indicado.");
                            return false;
                        }

                        int duracion = 0;
                        string unidadDuracion = "Meses";
                        decimal precioMembresia = 0m;
                        string nombreMembresia = string.Empty;
                        bool membresiaExiste = false;

                        const string queryMembresia = "SELECT Duracion, UnidadDuracion, Precio, Nombre FROM dbo.Membresias WITH (UPDLOCK, ROWLOCK) WHERE id = @IdMembresia AND activa = 1";
                        using (SqlCommand cmdMembresia = new SqlCommand(queryMembresia, connection, transaccion))
                        {
                            cmdMembresia.Parameters.Add("@IdMembresia", SqlDbType.BigInt).Value = solicitud.IdMembresia;
                            using (SqlDataReader reader = cmdMembresia.ExecuteReader())
                            {
                                if (reader.Read())
                                {
                                    membresiaExiste = true;
                                    duracion = reader.GetInt32(0);
                                    unidadDuracion = reader.IsDBNull(1) ? "Meses" : reader.GetString(1);
                                    if (!reader.IsDBNull(2))
                                        precioMembresia = reader.GetDecimal(2);
                                    if (!reader.IsDBNull(3))
                                        nombreMembresia = reader.GetString(3);
                                }
                            }
                        }

                        if (!membresiaExiste)
                        {
                            transaccion.Rollback();
                            UltimoResultadoPago = ResultadoRegistroPago.CrearRechazado("El plan de membresía no existe o fue retirado.");
                            return false;
                        }

                        if (duracion <= 0)
                        {
                            transaccion.Rollback();
                            throw new InvalidOperationException("La duración del plan de membresía debe ser mayor a cero.");
                        }

                        string nombreSocioHistorico = string.IsNullOrWhiteSpace(nombreSocio) ? "Socio #" + solicitud.IdMiembro : nombreSocio.Trim();
                        string nombrePlanHistorico = string.IsNullOrWhiteSpace(nombreMembresia) ? "Plan #" + solicitud.IdMembresia : nombreMembresia.Trim();
                        string unidadDuracionHistorico = string.IsNullOrWhiteSpace(unidadDuracion) ? "Meses" : unidadDuracion.Trim();
                        decimal montoFinal = solicitud.Monto.Value;

                        const string query = @"
                            INSERT INTO dbo.Pagos
                                (IdMembresia, IdMiembro, Fecha, Monto, ReferenciaOperacion, NombreSocioHistorico,
                                 NombrePlanHistorico, PrecioPlanHistorico, DuracionPlanHistorico, UnidadDuracionHistorico)
                            OUTPUT INSERTED.id
                            VALUES
                                (@IdMembresia, @IdMiembro, @Fecha, @Monto, @ReferenciaOperacion, @NombreSocioHistorico,
                                 @NombrePlanHistorico, @PrecioPlanHistorico, @DuracionPlanHistorico, @UnidadDuracionHistorico)";

                        long idPago;
                        using (SqlCommand cmd = new SqlCommand(query, connection, transaccion))
                        {
                            cmd.Parameters.Add("@IdMembresia", SqlDbType.BigInt).Value = solicitud.IdMembresia;
                            cmd.Parameters.Add("@IdMiembro", SqlDbType.BigInt).Value = solicitud.IdMiembro;
                            cmd.Parameters.Add("@Fecha", SqlDbType.DateTime).Value = solicitud.FechaPago;

                            SqlParameter pMonto = cmd.Parameters.Add("@Monto", SqlDbType.Decimal);
                            pMonto.Precision = 10;
                            pMonto.Scale = 2;
                            pMonto.Value = montoFinal;

                            cmd.Parameters.Add("@ReferenciaOperacion", SqlDbType.NVarChar, CobroReferencia.LongitudMaxima).Value = solicitud.ReferenciaOperacion;
                            cmd.Parameters.Add("@NombreSocioHistorico", SqlDbType.NVarChar, 100).Value = nombreSocioHistorico;
                            cmd.Parameters.Add("@NombrePlanHistorico", SqlDbType.NVarChar, 100).Value = nombrePlanHistorico;

                            SqlParameter pPrecioHist = cmd.Parameters.Add("@PrecioPlanHistorico", SqlDbType.Decimal);
                            pPrecioHist.Precision = 10;
                            pPrecioHist.Scale = 2;
                            pPrecioHist.Value = precioMembresia;

                            cmd.Parameters.Add("@DuracionPlanHistorico", SqlDbType.Int).Value = duracion;
                            cmd.Parameters.Add("@UnidadDuracionHistorico", SqlDbType.NVarChar, 20).Value = unidadDuracionHistorico;

                            object inserted = cmd.ExecuteScalar();
                            idPago = inserted != null && inserted != DBNull.Value ? Convert.ToInt64(inserted) : 0L;
                        }

                        if (idPago <= 0)
                        {
                            transaccion.Rollback();
                            UltimoResultadoPago = ResultadoRegistroPago.CrearRechazado("No se obtuvo un identificador válido para el pago insertado.");
                            return false;
                        }

                        string detalle = string.Format(
                            CultureInfo.InvariantCulture,
                            "SocioId={0}; PlanId={1}; Plan={2}; Monto={3:0.00} MXN; Fecha={4:yyyy-MM-dd}; Ref={5}",
                            solicitud.IdMiembro,
                            solicitud.IdMembresia,
                            nombrePlanHistorico,
                            montoFinal,
                            solicitud.FechaPago,
                            solicitud.ReferenciaOperacion);

                        EventoAuditoria evento = Auditoria.ConstruirEvento(
                            CategoriaAuditoria.Cobro,
                            OperacionAuditoria.CobroPlan,
                            entidad: "Pago",
                            entidadId: idPago,
                            motivo: null,
                            detalle: detalle,
                            resultado: ResultadoAuditoria.Exitoso,
                            operadorExplicito: operador);

                        Auditoria.RegistrarEnTransaccion(connection, transaccion, evento);
                        transaccion.Commit();

                        UltimoResultadoPago = ResultadoRegistroPago.CrearNuevo(
                            new PagoRegistrado
                            {
                                Id = idPago,
                                IdMiembro = solicitud.IdMiembro,
                                IdMembresia = solicitud.IdMembresia,
                                Fecha = solicitud.FechaPago,
                                Monto = montoFinal,
                                ReferenciaOperacion = solicitud.ReferenciaOperacion,
                                NombreSocioHistorico = nombreSocioHistorico,
                                NombrePlanHistorico = nombrePlanHistorico,
                                PrecioPlanHistorico = precioMembresia,
                                DuracionPlanHistorico = duracion,
                                UnidadDuracionHistorico = unidadDuracionHistorico
                            },
                            null,
                            null);

                        return true;
                    }
                    catch (SqlException ex) when (EsErrorClaveDuplicada(ex))
                    {
                        try { transaccion.Rollback(); } catch { }
                        violacionUnicidad = true;
                        excepcionUnicidad = ex;
                    }
                    catch
                    {
                        try { transaccion.Rollback(); } catch { }
                        throw;
                    }
                }
            }

            if (violacionUnicidad)
            {
                UltimoResultadoPago = RecuperarPagoTrasViolacionUnicidad(solicitud, excepcionUnicidad);
                return UltimoResultadoPago.Exitoso;
            }

            return false;
        }

        /// <summary>
        /// Obtiene la plantilla biométrica (XML) asociada a un miembro desde la base de datos.
        /// La huella se almacena como NVARCHAR(MAX) en formato XML serializado por el SDK DigitalPersona.
        /// </summary>
        /// <param name="idMiembro">Identificador único del miembro (columna id en tabla Miembros).</param>
        /// <returns>Cadena XML de la huella, o null si no se encuentra o es nula.</returns>
        public string ObtenerHuella(long idMiembro)
        {
            Autorizacion.Exigir(PermisoOperacion.OperarAcceso, "Consultar plantilla biométrica de socio");

            string plantillaHuella = null;
            string query = "SELECT huella FROM Miembros WHERE id = @id";

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                SqlCommand cmd = new SqlCommand(query, conn);
                cmd.Parameters.AddWithValue("@id", idMiembro);

                conn.Open();

                var result = cmd.ExecuteScalar();
                if (result != null && result != DBNull.Value)
                {
                    plantillaHuella = result.ToString();
                }
            }

            return plantillaHuella;
        }
    }
}
