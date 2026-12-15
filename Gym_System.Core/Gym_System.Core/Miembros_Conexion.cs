using System;
using System.Collections.Generic;
using System.Configuration;
using System.Data;
using System.Data.SqlClient;
using System.Globalization;
using System.Text;

namespace Gym_System.Core
{
    public class Miembro_Conexion : IRepositorioMiembros
    {
        private readonly string connectionString;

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
        /// Registra un pago y actualiza la membresía del miembro de forma atómica y thread-safe,
        /// incluyendo el registro de auditoría COBRO_PLAN dentro de la misma transacción SQL.
        /// Consulta la vigencia actual del miembro bajo la misma transacción (con bloqueo UPDLOCK/ROWLOCK)
        /// y calcula la nueva vigencia preservando días activos restantes mediante VigenciaCalculador.
        /// Valida filas afectadas para garantizar que el miembro exista antes de registrar el pago.
        /// </summary>
        public bool RegistrarPago(long idMiembro, long idMembresia, DateTime? fechaPago = null, decimal? monto = null)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.CobrarPlan,
                "Cobrar plan de membresía");

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlTransaction transaccion = conn.BeginTransaction())
                {
                    try
                    {
                        DateTime fechaOperacion = fechaPago ?? DateTime.Now;

                        // 1. Consultar miembro bajo bloqueo transaccional (UPDLOCK) para evitar condiciones de carrera
                        DateTime? fechaInicioActual = null;
                        DateTime? fechaFinActual = null;
                        bool miembroExiste = false;

                        string queryMiembro = "SELECT FechaInicio, FechaFin FROM Miembros WITH (UPDLOCK, ROWLOCK) WHERE Id = @IdMiembro";
                        using (SqlCommand cmdMiembro = new SqlCommand(queryMiembro, conn, transaccion))
                        {
                            cmdMiembro.Parameters.AddWithValue("@IdMiembro", idMiembro);
                            using (SqlDataReader reader = cmdMiembro.ExecuteReader())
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

                        if (!miembroExiste)
                        {
                            transaccion.Rollback();
                            return false;
                        }

                        // 2. Consultar duración, unidad, precio y nombre de la membresía activa bajo la transacción
                        int duracion = 0;
                        string unidadDuracion = "Meses";
                        decimal precioMembresia = 0;
                        string nombreMembresia = string.Empty;
                        bool membresiaExiste = false;

                        string queryMembresia = "SELECT Duracion, UnidadDuracion, Precio, Nombre FROM Membresias WITH (UPDLOCK, ROWLOCK) WHERE Id = @IdMembresia AND activa = 1";
                        using (SqlCommand cmdMembresia = new SqlCommand(queryMembresia, conn, transaccion))
                        {
                            cmdMembresia.Parameters.AddWithValue("@IdMembresia", idMembresia);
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
                            return false;
                        }

                        // 3. Calcular vigencia atómicamente dentro de la transacción
                        var (nuevaFechaInicio, nuevaFechaFin) = VigenciaCalculador.CalcularVigencia(
                            fechaInicioActual,
                            fechaFinActual,
                            fechaOperacion,
                            duracion,
                            unidadDuracion
                        );

                        decimal montoFinal = monto ?? precioMembresia;

                        // 4. Actualizar fechas, membresía y estado 'Activo' del miembro
                        string updateMiembro = @"
                            UPDATE Miembros
                            SET FechaInicio = @Inicio,
                                FechaFin = @Fin,
                                IdMembresia = @IdMembresia,
                                Estado = 'Activo'
                            WHERE Id = @IdMiembro";

                        using (SqlCommand cmdUpdate = new SqlCommand(updateMiembro, conn, transaccion))
                        {
                            cmdUpdate.Parameters.AddWithValue("@Inicio", nuevaFechaInicio);
                            cmdUpdate.Parameters.AddWithValue("@Fin", nuevaFechaFin);
                            cmdUpdate.Parameters.AddWithValue("@IdMembresia", idMembresia);
                            cmdUpdate.Parameters.AddWithValue("@IdMiembro", idMiembro);

                            int rowsUpdated = cmdUpdate.ExecuteNonQuery();
                            if (rowsUpdated <= 0)
                            {
                                transaccion.Rollback();
                                return false;
                            }
                        }

                        // 5. Insertar registro en la tabla Pagos y obtener su ID
                        long idPagoInsertado;
                        string insertPago = "INSERT INTO Pagos (IdMembresia, Fecha, Monto) OUTPUT INSERTED.id VALUES (@IdMembresia, @Fecha, @Monto)";
                        using (SqlCommand cmdPago = new SqlCommand(insertPago, conn, transaccion))
                        {
                            cmdPago.Parameters.AddWithValue("@IdMembresia", idMembresia);
                            cmdPago.Parameters.AddWithValue("@Fecha", fechaOperacion);
                            cmdPago.Parameters.AddWithValue("@Monto", montoFinal);

                            object insertedPago = cmdPago.ExecuteScalar();
                            idPagoInsertado = insertedPago != null && insertedPago != DBNull.Value ? Convert.ToInt64(insertedPago) : 0L;
                            if (idPagoInsertado <= 0)
                            {
                                transaccion.Rollback();
                                return false;
                            }
                        }

                        // 6. Registrar auditoría COBRO_PLAN dentro de la misma transacción atómica
                        string detalleCobro = string.Format(
                            CultureInfo.InvariantCulture,
                            "SocioId={0}; PlanId={1}; Plan={2}; Monto={3:0.00} MXN; Fecha={4:yyyy-MM-dd}",
                            idMiembro,
                            idMembresia,
                            nombreMembresia,
                            montoFinal,
                            fechaOperacion);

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
                        NotificadorCambioMiembro.Notificar();
                        return true;
                    }
                    catch (Exception)
                    {
                        try { transaccion.Rollback(); } catch { }
                        throw;
                    }
                }
            }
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

        public bool RegistrarPagoHistorial(long idMembresia, DateTime fechaPago, decimal monto)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.CobrarPlan,
                "Registrar historial de cobro de plan");

            try
            {
                using (SqlConnection connection = new SqlConnection(connectionString))
                {
                    connection.Open();
                    using (SqlTransaction transaccion = connection.BeginTransaction())
                    {
                        try
                        {
                            string query = "INSERT INTO Pagos (IdMembresia, Fecha, Monto) OUTPUT INSERTED.id VALUES (@IdMembresia, @Fecha, @Monto)";

                            long idPago;
                            using (SqlCommand cmd = new SqlCommand(query, connection, transaccion))
                            {
                                cmd.Parameters.AddWithValue("@IdMembresia", idMembresia);
                                cmd.Parameters.AddWithValue("@Fecha", fechaPago);
                                cmd.Parameters.AddWithValue("@Monto", monto);

                                object inserted = cmd.ExecuteScalar();
                                idPago = inserted != null && inserted != DBNull.Value ? Convert.ToInt64(inserted) : 0L;
                            }

                            if (idPago <= 0)
                            {
                                transaccion.Rollback();
                                return false;
                            }

                            string detalle = string.Format(
                                CultureInfo.InvariantCulture,
                                "PlanId={0}; Monto={1:0.00} MXN; Fecha={2:yyyy-MM-dd}",
                                idMembresia,
                                monto,
                                fechaPago);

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
            catch (AutorizacionException)
            {
                throw;
            }
            catch (Exception)
            {
                return false;
            }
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
