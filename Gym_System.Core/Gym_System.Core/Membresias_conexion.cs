using System;
using System.Collections.Generic;
using System.Configuration;
using System.Data;
using System.Data.SqlClient;
using System.Globalization;
using Gym_System.Core;

namespace Gym_System.Data
{
    public class Membresias_conexion
    {
        public const int NombreLongitudMaxima = 100;
        public const int UnidadDuracionLongitudMaxima = 20;
        /// <summary>0.00 es válido (plan de cortesía). El precio del plan es el importe que se cobra: nunca negativo (#78).</summary>
        public const decimal PrecioMinimo = 0m;
        public const decimal PrecioMaximo = 99999999.99m;

        private readonly string connectionString;
        private readonly Action<SqlConnection> alAbrirConexion;

        /// <summary>
        /// <see cref="SesionOperador.Generacion"/> de quien pidió el alta, la edición o el retiro de un plan: si al ejecutarse ya hay
        /// otra sesión o ninguna, se rechaza sin escribir nada. Con null usa la actual.
        /// </summary>
        public long? SesionEsperada { get; set; }

        public Membresias_conexion()
            : this(ConfigurationManager.ConnectionStrings["GymDbConnection"].ConnectionString)
        {
        }

        public Membresias_conexion(string connectionString)
        {
            if (string.IsNullOrWhiteSpace(connectionString))
            {
                throw new ArgumentException("La cadena de conexión no puede estar vacía.", nameof(connectionString));
            }

            ValidadorConexionSql.ExigirCifradoSiEsRed(connectionString);
            this.connectionString = connectionString;
        }

        /// <summary>
        /// Seam de pruebas: <paramref name="alAbrir"/> se ejecuta tras abrir la conexión de cada escritura de planes, ya autorizada y antes
        /// de su transacción (p. ej. EXECUTE AS USER para validar el rol de mínimos privilegios en LocalDB).
        /// </summary>
        internal Membresias_conexion(string connectionString, Action<SqlConnection> alAbrir)
            : this(connectionString)
        {
            alAbrirConexion = alAbrir;
        }

        /// <summary>
        /// Devuelve los planes activos disponibles para nuevos cobros.
        /// </summary>
        public List<Membresias_agregar> ObtenerMembresias()
        {
            return ObtenerMembresiasActivas();
        }

        /// <summary>
        /// Devuelve únicamente los planes activos (activa = 1) disponibles para cobranza.
        /// Los planes retirados quedan ocultos para nuevos cobros mientras conservan su historial.
        /// </summary>
        public List<Membresias_agregar> ObtenerMembresiasActivas()
        {
            Autorizacion.Exigir(PermisoOperacion.VerPlanesActivos, "Consultar planes activos");

            List<Membresias_agregar> lista = new List<Membresias_agregar>();

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                const string query = @"
                    SELECT id, Nombre, Duracion, Precio, UnidadDuracion, activa, fechaRetiro
                    FROM dbo.Membresias
                    WHERE activa = 1
                    ORDER BY id ASC";

                using (SqlCommand cmd = new SqlCommand(query, conn))
                using (SqlDataReader reader = cmd.ExecuteReader())
                {
                    while (reader.Read())
                    {
                        lista.Add(new Membresias_agregar
                        {
                            id = reader.GetInt64(0),
                            Nombre = reader.GetString(1),
                            Duracion = reader.GetInt32(2),
                            Precio = reader.GetDecimal(3),
                            UnidadDuracion = reader.IsDBNull(4) ? string.Empty : reader.GetString(4),
                            Activa = reader.GetBoolean(5),
                            FechaRetiro = reader.IsDBNull(6) ? (DateTime?)null : reader.GetDateTime(6)
                        });
                    }
                }
            }

            return lista;
        }

        /// <summary>
        /// Valida los datos de un plan antes de tocar SQL Server para evitar
        /// truncamiento silencioso de cadenas o pérdida de precisión en DECIMAL(10,2).
        /// </summary>
        public static void ValidarMembresiaParaAlta(Membresias_agregar membresia)
        {
            if (membresia == null)
            {
                throw new ArgumentNullException(nameof(membresia));
            }

            if (string.IsNullOrWhiteSpace(membresia.Nombre))
            {
                throw new ArgumentException("El nombre del plan es obligatorio.", nameof(membresia));
            }

            if (membresia.Nombre.Length > NombreLongitudMaxima)
            {
                throw new ArgumentException(
                    $"El nombre del plan no puede superar {NombreLongitudMaxima} caracteres (ingresados: {membresia.Nombre.Length}).",
                    nameof(membresia));
            }

            if (membresia.Precio < PrecioMinimo || membresia.Precio > PrecioMaximo)
            {
                throw new ArgumentException(
                    "El precio del plan no puede ser negativo ni superar 99999999.99 (DECIMAL(10,2)). Usa 0.00 para una cortesía.",
                    nameof(membresia));
            }

            if (decimal.Round(membresia.Precio, 2) != membresia.Precio)
            {
                throw new ArgumentException(
                    "El precio del plan debe tener como máximo 2 decimales (DECIMAL(10,2)).",
                    nameof(membresia));
            }

            if (string.IsNullOrWhiteSpace(membresia.UnidadDuracion))
            {
                throw new ArgumentException("La unidad de duración del plan es obligatoria.", nameof(membresia));
            }

            if (membresia.UnidadDuracion.Length > UnidadDuracionLongitudMaxima)
            {
                throw new ArgumentException(
                    $"La unidad de duración del plan no puede superar {UnidadDuracionLongitudMaxima} caracteres (ingresados: {membresia.UnidadDuracion.Length}).",
                    nameof(membresia));
            }
        }

        public bool InsertarMembresia(Membresias_agregar membresia)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.CrearPlan,
                "Crear plan de membresía",
                SesionEsperada,
                out long generacionSesion);

            ValidarMembresiaParaAlta(membresia);

            using (SqlConnection con = new SqlConnection(connectionString))
            {
                con.Open();
                alAbrirConexion?.Invoke(con);
                using (SqlTransaction transaccion = con.BeginTransaction())
                {
                    Action revertirSeguro = () => { try { transaccion.Rollback(); } catch { } };
                    try
                    {
                        // La sesión se revalida antes de bloquear dbo.Membresias (orden canónico de bloqueos).
                        Autorizacion.ExigirSesionContinuaVigente(operador, generacionSesion, PermisoOperacion.CrearPlan, revertirSeguro);
                        Autorizacion.VerificarSesionServidorEnTransaccion(
                            con, transaccion, operador, PermisoOperacion.CrearPlan, generacionSesion, renovarEnServidor: true, alRevertirAntesDeCerrar: revertirSeguro);

                        const string query = @"
                            INSERT INTO dbo.Membresias (Nombre, Duracion, Precio, UnidadDuracion, activa, fechaRetiro)
                            OUTPUT INSERTED.id
                            VALUES (@Nombre, @Duracion, @Precio, @UnidadDuracion, 1, NULL)";

                        long nuevoId;
                        using (SqlCommand cmd = new SqlCommand(query, con, transaccion))
                        {
                            cmd.Parameters.Add("@Nombre", SqlDbType.NVarChar, NombreLongitudMaxima).Value = membresia.Nombre;
                            cmd.Parameters.Add("@Duracion", SqlDbType.Int).Value = membresia.Duracion;
                            var precioParam = cmd.Parameters.Add("@Precio", SqlDbType.Decimal);
                            precioParam.Precision = 10;
                            precioParam.Scale = 2;
                            precioParam.Value = membresia.Precio;
                            cmd.Parameters.Add("@UnidadDuracion", SqlDbType.NVarChar, UnidadDuracionLongitudMaxima).Value = membresia.UnidadDuracion;

                            object inserted = cmd.ExecuteScalar();
                            nuevoId = inserted != null && inserted != DBNull.Value ? Convert.ToInt64(inserted) : 0L;
                        }

                        if (nuevoId <= 0)
                        {
                            transaccion.Rollback();
                            return false;
                        }

                        string detalle = string.Format(
                            CultureInfo.InvariantCulture,
                            "Plan={0}; Duracion={1} {2}; Precio={3:0.00}",
                            membresia.Nombre,
                            membresia.Duracion,
                            membresia.UnidadDuracion,
                            membresia.Precio);

                        EventoAuditoria evento = Auditoria.ConstruirEvento(
                            CategoriaAuditoria.Plan,
                            OperacionAuditoria.PlanCrear,
                            entidad: "Membresia",
                            entidadId: nuevoId,
                            motivo: null,
                            detalle: detalle,
                            resultado: ResultadoAuditoria.Exitoso,
                            operadorExplicito: operador);

                        Auditoria.RegistrarEnTransaccion(con, transaccion, evento);
                        Autorizacion.ConfirmarConSesionContinuaVigente(
                            operador, generacionSesion, PermisoOperacion.CrearPlan, () => transaccion.Commit(), revertirSeguro);

                        membresia.id = nuevoId;
                        return true;
                    }
                    catch
                    {
                        revertirSeguro();
                        throw;
                    }
                }
            }
        }

        /// <summary>
        /// Edita los atributos comerciales de un plan existente (solo administración) y registra auditoría atómica.
        /// </summary>
        public bool EditarMembresia(Membresias_agregar membresia)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.EditarPlan,
                "Editar plan de membresía",
                SesionEsperada,
                out long generacionSesion);

            ValidarMembresiaParaAlta(membresia);
            if (membresia.id <= 0)
            {
                throw new ArgumentOutOfRangeException(nameof(membresia), "El ID del plan debe ser mayor a cero.");
            }

            using (SqlConnection con = new SqlConnection(connectionString))
            {
                con.Open();
                alAbrirConexion?.Invoke(con);
                using (SqlTransaction transaccion = con.BeginTransaction())
                {
                    Action revertirSeguro = () => { try { transaccion.Rollback(); } catch { } };
                    try
                    {
                        // La sesión se revalida antes de bloquear dbo.Membresias (orden canónico de bloqueos).
                        Autorizacion.ExigirSesionContinuaVigente(operador, generacionSesion, PermisoOperacion.EditarPlan, revertirSeguro);
                        Autorizacion.VerificarSesionServidorEnTransaccion(
                            con, transaccion, operador, PermisoOperacion.EditarPlan, generacionSesion, renovarEnServidor: true, alRevertirAntesDeCerrar: revertirSeguro);

                        const string query = @"
                            UPDATE dbo.Membresias
                            SET Nombre = @Nombre,
                                Duracion = @Duracion,
                                Precio = @Precio,
                                UnidadDuracion = @UnidadDuracion
                            WHERE id = @Id";

                        int filas;
                        using (SqlCommand cmd = new SqlCommand(query, con, transaccion))
                        {
                            cmd.Parameters.Add("@Id", SqlDbType.BigInt).Value = membresia.id;
                            cmd.Parameters.Add("@Nombre", SqlDbType.NVarChar, NombreLongitudMaxima).Value = membresia.Nombre;
                            cmd.Parameters.Add("@Duracion", SqlDbType.Int).Value = membresia.Duracion;
                            var precioParam = cmd.Parameters.Add("@Precio", SqlDbType.Decimal);
                            precioParam.Precision = 10;
                            precioParam.Scale = 2;
                            precioParam.Value = membresia.Precio;
                            cmd.Parameters.Add("@UnidadDuracion", SqlDbType.NVarChar, UnidadDuracionLongitudMaxima).Value = membresia.UnidadDuracion;

                            filas = cmd.ExecuteNonQuery();
                        }

                        if (filas != 1)
                        {
                            transaccion.Rollback();
                            return false;
                        }

                        string detalle = string.Format(
                            CultureInfo.InvariantCulture,
                            "Plan={0}; Duracion={1} {2}; Precio={3:0.00}",
                            membresia.Nombre,
                            membresia.Duracion,
                            membresia.UnidadDuracion,
                            membresia.Precio);

                        EventoAuditoria evento = Auditoria.ConstruirEvento(
                            CategoriaAuditoria.Plan,
                            OperacionAuditoria.PlanEditar,
                            entidad: "Membresia",
                            entidadId: membresia.id,
                            motivo: null,
                            detalle: detalle,
                            resultado: ResultadoAuditoria.Exitoso,
                            operadorExplicito: operador);

                        Auditoria.RegistrarEnTransaccion(con, transaccion, evento);
                        Autorizacion.ConfirmarConSesionContinuaVigente(
                            operador, generacionSesion, PermisoOperacion.EditarPlan, () => transaccion.Commit(), revertirSeguro);
                        return true;
                    }
                    catch
                    {
                        revertirSeguro();
                        throw;
                    }
                }
            }
        }

        /// <summary>
        /// Obtiene el catálogo de membresías para administración, indicando su estado (Activa / Retirada).
        /// </summary>
        public DataTable ObtenerMembresia(bool incluirRetiradas = true)
        {
            Autorizacion.Exigir(PermisoOperacion.VerCatalogoPlanes, "Consultar catálogo de planes");

            using (SqlConnection connection = new SqlConnection(connectionString))
            {
                try
                {
                    connection.Open();

                    string query = incluirRetiradas
                        ? @"
                            SELECT id, Nombre, Duracion, Precio, UnidadDuracion, activa, fechaRetiro,
                                   CASE WHEN activa = 1 THEN N'Activa' ELSE N'Retirada' END AS Estado
                            FROM dbo.Membresias
                            ORDER BY activa DESC, id ASC"
                        : @"
                            SELECT id, Nombre, Duracion, Precio, UnidadDuracion, activa, fechaRetiro,
                                   N'Activa' AS Estado
                            FROM dbo.Membresias
                            WHERE activa = 1
                            ORDER BY id ASC";

                    using (SqlCommand command = new SqlCommand(query, connection))
                    using (SqlDataAdapter adapter = new SqlDataAdapter(command))
                    {
                        DataTable tablaMembresias = new DataTable();
                        adapter.Fill(tablaMembresias);
                        return tablaMembresias;
                    }
                }
                catch (Exception ex)
                {
                    throw new Exception("Error al obtener membresías: " + ex.Message, ex);
                }
            }
        }

        /// <summary>
        /// Consulta SQL única empleada por <see cref="ContarSociosVigentesPorMembresia"/>.
        /// Comparte exactamente el mismo predicado que <see cref="EsSocioVigenteEnFecha"/>:
        /// exige (fechaInicio IS NULL OR fechaInicio &lt;= @fecha) y vigencia activa en @fecha.
        /// </summary>
        public const string ConsultaContarSociosVigentesPorMembresia = @"
                    SELECT COUNT(*)
                    FROM dbo.Miembros
                    WHERE idMembresia = @id
                      AND (fechaInicio IS NULL OR fechaInicio <= @fecha)
                      AND (
                          (fechaFin IS NOT NULL AND fechaFin >= @fecha)
                          OR (fechaFin IS NULL AND estado = N'Activo')
                      )";

        /// <summary>
        /// Evalúa en memoria exactamente el mismo predicado de vigencia que
        /// <see cref="ConsultaContarSociosVigentesPorMembresia"/>, excluyendo planes
        /// cuya fechaInicio aún no ha llegado (p. ej. inician mañana).
        /// </summary>
        public static bool EsSocioVigenteEnFecha(
            DateTime? fechaInicio,
            DateTime? fechaFin,
            string estado,
            DateTime fechaReferencia)
        {
            if (fechaInicio.HasValue && fechaInicio.Value > fechaReferencia)
            {
                return false;
            }

            if (fechaFin.HasValue)
            {
                return fechaFin.Value >= fechaReferencia;
            }

            return string.Equals(estado, "Activo", StringComparison.OrdinalIgnoreCase);
        }

        /// <summary>
        /// Cuenta los socios con vigencia actual asociados al plan indicado,
        /// excluyendo vigencias futuras que aún no inician (fechaInicio > @fecha).
        /// </summary>
        public int ContarSociosVigentesPorMembresia(long idMembresia, DateTime? fechaReferencia = null)
        {
            Autorizacion.Exigir(PermisoOperacion.VerCatalogoPlanes, "Consultar socios vigentes por plan");

            if (idMembresia <= 0)
            {
                return 0;
            }

            DateTime fecha = fechaReferencia ?? DateTime.Now;

            using (SqlConnection connection = new SqlConnection(connectionString))
            {
                using (SqlCommand cmd = new SqlCommand(ConsultaContarSociosVigentesPorMembresia, connection))
                {
                    cmd.Parameters.Add("@id", SqlDbType.BigInt).Value = idMembresia;
                    cmd.Parameters.Add("@fecha", SqlDbType.DateTime).Value = fecha;

                    connection.Open();
                    object result = cmd.ExecuteScalar();
                    return result != null && result != DBNull.Value ? Convert.ToInt32(result) : 0;
                }
            }
        }

        /// <summary>
        /// Retira lógicamente un plan dentro de una transacción atómica sin borrar pagos ni modificar socios,
        /// registrando el evento de auditoría dentro de la misma transacción.
        /// </summary>
        public bool RetirarMembresia(long idMembresia)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.RetirarPlan,
                "Retirar plan de membresía",
                SesionEsperada,
                out long generacionSesion);

            if (idMembresia <= 0)
            {
                return false;
            }

            using (SqlConnection connection = new SqlConnection(connectionString))
            {
                connection.Open();
                alAbrirConexion?.Invoke(connection);
                using (SqlTransaction transaccion = connection.BeginTransaction())
                {
                    Action revertirSeguro = () => { try { transaccion.Rollback(); } catch { } };
                    try
                    {
                        // La sesión se revalida antes de bloquear dbo.Membresias (orden canónico de bloqueos).
                        Autorizacion.ExigirSesionContinuaVigente(operador, generacionSesion, PermisoOperacion.RetirarPlan, revertirSeguro);
                        Autorizacion.VerificarSesionServidorEnTransaccion(
                            connection, transaccion, operador, PermisoOperacion.RetirarPlan, generacionSesion, renovarEnServidor: true, alRevertirAntesDeCerrar: revertirSeguro);

                        const string queryVerificar = @"
                            SELECT activa, Nombre
                            FROM dbo.Membresias WITH (UPDLOCK, ROWLOCK)
                            WHERE id = @id";

                        bool existeYActiva = false;
                        string nombrePlan = string.Empty;
                        using (SqlCommand cmdVerificar = new SqlCommand(queryVerificar, connection, transaccion))
                        {
                            cmdVerificar.Parameters.Add("@id", SqlDbType.BigInt).Value = idMembresia;
                            using (SqlDataReader reader = cmdVerificar.ExecuteReader())
                            {
                                if (reader.Read())
                                {
                                    existeYActiva = !reader.IsDBNull(0) && reader.GetBoolean(0);
                                    nombrePlan = reader.IsDBNull(1) ? string.Empty : reader.GetString(1);
                                }
                            }
                        }

                        if (!existeYActiva)
                        {
                            transaccion.Rollback();
                            return false;
                        }

                        const string queryRetirar = @"
                            UPDATE dbo.Membresias
                            SET activa = 0,
                                fechaRetiro = GETDATE()
                            WHERE id = @id AND activa = 1";

                        int rowsAffected;
                        using (SqlCommand cmdRetirar = new SqlCommand(queryRetirar, connection, transaccion))
                        {
                            cmdRetirar.Parameters.Add("@id", SqlDbType.BigInt).Value = idMembresia;
                            rowsAffected = cmdRetirar.ExecuteNonQuery();
                        }

                        if (rowsAffected != 1)
                        {
                            transaccion.Rollback();
                            return false;
                        }

                        EventoAuditoria evento = Auditoria.ConstruirEvento(
                            CategoriaAuditoria.Plan,
                            OperacionAuditoria.PlanRetirar,
                            entidad: "Membresia",
                            entidadId: idMembresia,
                            motivo: null,
                            detalle: "Plan=" + nombrePlan + "; Estado=Retirada",
                            resultado: ResultadoAuditoria.Exitoso,
                            operadorExplicito: operador);

                        Auditoria.RegistrarEnTransaccion(connection, transaccion, evento);
                        Autorizacion.ConfirmarConSesionContinuaVigente(
                            operador, generacionSesion, PermisoOperacion.RetirarPlan, () => transaccion.Commit(), revertirSeguro);
                        return true;
                    }
                    catch
                    {
                        revertirSeguro();
                        throw;
                    }
                }
            }
        }

        /// <summary>
        /// Construye el mensaje explícito de confirmación para retirar un plan,
        /// informando el impacto sobre nuevos cobros, historial de pagos y socios vigentes.
        /// </summary>
        public static string ConstruirMensajeConfirmacionRetiro(string nombrePlan, int sociosVigentes)
        {
            string nombre = string.IsNullOrWhiteSpace(nombrePlan) ? "seleccionado" : $"\"{nombrePlan.Trim()}\"";
            int vigentes = sociosVigentes < 0 ? 0 : sociosVigentes;

            string lineaSocios = vigentes > 0
                ? $"- Socios vigentes con este plan: {vigentes}. Conservarán su plan asignado, estado y fecha de vencimiento hasta finalizar su vigencia."
                : "- No hay socios vigentes con este plan. Si hubiera socios asociados, conservarían su vigencia actual intacta.";

            return $"¿Deseas retirar el plan {nombre}?\n\n"
                 + "- El plan dejará de aparecer en los cobros nuevos.\n"
                 + lineaSocios + "\n"
                 + "- Se conservarán todos los pagos, montos e historial de caja ya registrados.";
        }
    }
}
