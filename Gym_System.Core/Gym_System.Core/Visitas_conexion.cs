using System;
using System.Configuration;
using System.Data;
using System.Data.SqlClient;
using System.Globalization;

namespace Gym_System.Core
{
    public partial class Visitas_conexion : IRepositorioVisitas
    {
        private readonly string connectionString;
        private readonly Action<SqlConnection> configurarConexion;

        public Visitas_conexion()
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
        /// Constructor con cadena de conexión explícita (seam para pruebas con SQL aislado).
        /// </summary>
        public Visitas_conexion(string customConnectionString)
            : this(customConnectionString, null)
        {
        }

        /// <summary>
        /// Constructor interno con configuración opcional de sesión SQL (p. ej. SET NOCOUNT ON en pruebas aisladas).
        /// </summary>
        internal Visitas_conexion(string customConnectionString, Action<SqlConnection> configurarConexion)
        {
            if (string.IsNullOrWhiteSpace(customConnectionString))
            {
                throw new ArgumentException("La cadena de conexión no puede estar vacía.", nameof(customConnectionString));
            }

            ValidadorConexionSql.ExigirCifradoSiEsRed(customConnectionString);
            connectionString = customConnectionString;
            this.configurarConexion = configurarConexion;
        }

        private SqlConnection Abrir()
        {
            SqlConnection conn = new SqlConnection(connectionString);
            try
            {
                conn.Open();
                configurarConexion?.Invoke(conn);
                return conn;
            }
            catch
            {
                conn.Dispose();
                throw;
            }
        }

        /// <summary>
        /// La base tiene la migración 018: las visitas se cobran con medio de pago y referencia (Visitas_intentos.cs). Sin ella, solo con
        /// <see cref="InsertarVisita"/>.
        /// </summary>
        public bool AdmiteMedioPago()
        {
            using (SqlConnection conn = Abrir())
            {
                return AdmiteMedioPago(conn);
            }
        }

        private static bool AdmiteMedioPago(SqlConnection conn)
        {
            using (SqlCommand cmd = new SqlCommand("SELECT CASE WHEN COL_LENGTH(N'dbo.Visitas', N'MedioPago') IS NOT NULL THEN 1 ELSE 0 END;", conn))
            {
                return (int)cmd.ExecuteScalar() == 1;
            }
        }

        /// <summary>Cobro en una base sin la migración 018: sin medio de pago ni protección contra un doble envío.</summary>
        public void InsertarVisita(Visitas_agregar visita)
        {
            long generacionSesion;
            OperadorAutenticado operador = Autorizacion.Exigir(
                PermisoOperacion.CobrarVisita,
                "Cobrar visita",
                null,
                out generacionSesion);

            VisitasValidacionResultado validacion = VisitasValidador.ValidarVisita(visita);
            if (!validacion.EsValido)
            {
                throw new ArgumentException(validacion.ResumenErrores, nameof(visita));
            }

            Visitas_agregar visitaValidada = validacion.VisitaValidada;

            using (SqlConnection conn = Abrir())
            {
                using (SqlTransaction transaccion = conn.BeginTransaction())
                {
                    Action revertirSeguro = () => { try { transaccion.Rollback(); } catch { } };
                    try
                    {
                        Autorizacion.ExigirSesionContinuaVigente(operador, generacionSesion, PermisoOperacion.CobrarVisita, revertirSeguro);
                        Autorizacion.VerificarSesionServidorEnTransaccion(
                            conn,
                            transaccion,
                            operador,
                            PermisoOperacion.CobrarVisita,
                            generacionSesion,
                            renovarEnServidor: true,
                            alRevertirAntesDeCerrar: revertirSeguro);

                        FechaCobroNoPermitidaException fechaRechazada = FechaCobro.Evaluar(conn, transaccion, operador, visitaValidada.Fecha.Value);
                        if (fechaRechazada != null)
                        {
                            transaccion.Rollback();
                            throw FechaCobro.Denegar(fechaRechazada, "Cobrar visita", operador);
                        }

                        DateTime fechaGuardar = FechaCobro.CompletarHoraSiEsHoy(conn, transaccion, visitaValidada.Fecha.Value);

                        // OUTPUT INSERTED.id INTO @Insertado devuelve el identificador tanto con SET NOCOUNT ON
                        // como con triggers AFTER INSERT habilitados (evitando SQL Error 334 y duplicados al reintentar).
                        const string query =
                            "DECLARE @Insertado TABLE (id BIGINT NOT NULL); " +
                            "INSERT INTO dbo.Visitas (nombre, fecha, precio) " +
                            "OUTPUT INSERTED.id INTO @Insertado (id) " +
                            "VALUES (@Nombre, @Fecha, @Precio); " +
                            "SELECT id FROM @Insertado;";

                        long idInsertado;
                        using (SqlCommand cmd = new SqlCommand(query, conn, transaccion))
                        {
                            cmd.Parameters.Add("@Nombre", SqlDbType.NVarChar, VisitasValidador.NombreLongitudMaxima).Value = visitaValidada.Nombre;
                            cmd.Parameters.Add("@Fecha", SqlDbType.DateTime).Value = fechaGuardar;

                            SqlParameter precioParam = cmd.Parameters.Add("@Precio", SqlDbType.Decimal);
                            precioParam.Precision = 10;
                            precioParam.Scale = 2;
                            precioParam.Value = visitaValidada.Precio;

                            object inserted = cmd.ExecuteScalar();
                            idInsertado = inserted != null && inserted != DBNull.Value ? Convert.ToInt64(inserted) : 0L;
                        }

                        if (idInsertado <= 0)
                        {
                            transaccion.Rollback();
                            throw new InvalidOperationException("No se pudo persistir el registro de la visita en SQL Server.");
                        }

                        string detalle = string.Format(
                            CultureInfo.InvariantCulture,
                            "Monto={0:0.00} MXN; Fecha={1:yyyy-MM-dd}",
                            visitaValidada.Precio,
                            fechaGuardar);

                        EventoAuditoria evento = Auditoria.ConstruirEvento(
                            CategoriaAuditoria.Cobro,
                            OperacionAuditoria.CobroVisita,
                            entidad: "Visita",
                            entidadId: idInsertado,
                            motivo: null,
                            detalle: detalle,
                            resultado: ResultadoAuditoria.Exitoso,
                            operadorExplicito: operador);

                        Auditoria.RegistrarEnTransaccion(conn, transaccion, evento);
                        Autorizacion.ConfirmarConSesionContinuaVigente(
                            operador,
                            generacionSesion,
                            PermisoOperacion.CobrarVisita,
                            () => transaccion.Commit(),
                            revertirSeguro);

                        visita.id = idInsertado;
                        visita.Fecha = fechaGuardar;
                    }
                    catch
                    {
                        try { transaccion.Rollback(); } catch { }
                        throw;
                    }
                }
            }
        }

        internal static void EjecutarInsercion(IDbCommand cmd)
        {
            if (cmd == null)
            {
                throw new ArgumentNullException(nameof(cmd));
            }

            // Con SET NOCOUNT ON, ExecuteNonQuery() devuelve -1 aunque el INSERT haya persistido;
            // el éxito no debe depender del conteo de filas afectadas para evitar falsos fallos y duplicados al reintentar.
            cmd.ExecuteNonQuery();
        }

        public DataTable ObtenerVisitas()
        {
            Autorizacion.Exigir(PermisoOperacion.VerVisitas, "Consultar visitas");

            DataTable dt = new DataTable();

            using (SqlConnection connection = new SqlConnection(connectionString))
            {
                connection.Open();

                const string query = @"
                SELECT
                    id,
                    nombre,
                    fecha,
                    precio
                FROM dbo.Visitas
                ORDER BY fecha DESC, id DESC";

                using (SqlCommand cmd = new SqlCommand(query, connection))
                using (SqlDataAdapter adapter = new SqlDataAdapter(cmd))
                {
                    adapter.Fill(dt);
                }
            }

            return dt;
        }

        public DataTable ObtenerVisitasDelMesActual()
        {
            Autorizacion.Exigir(PermisoOperacion.VerVisitas, "Consultar visitas del mes actual");

            DataTable dt = new DataTable();

            using (SqlConnection connection = Abrir())
            {
                // Rango semiabierto [inicioMes, inicioMesSiguiente) para incluir todo el último día del mes.
                DateTime ahora = DateTime.Now;
                DateTime inicioMes = new DateTime(ahora.Year, ahora.Month, 1);
                DateTime finMesExclusivo = inicioMes.AddMonths(1);

                string query = @"
                SELECT
                    id,
                    nombre,
                    fecha,
                    precio" + (AdmiteMedioPago(connection) ? ", ISNULL(MedioPago, N'Sin medio registrado') AS medioPago, ISNULL(OperadorUsuario, N'') AS operador" : string.Empty) + @"
                FROM dbo.Visitas
                WHERE fecha >= @InicioMes AND fecha < @FinMesExclusivo
                ORDER BY fecha DESC, id DESC";

                using (SqlCommand cmd = new SqlCommand(query, connection))
                {
                    cmd.Parameters.Add("@InicioMes", SqlDbType.DateTime).Value = inicioMes;
                    cmd.Parameters.Add("@FinMesExclusivo", SqlDbType.DateTime).Value = finMesExclusivo;

                    using (SqlDataAdapter adapter = new SqlDataAdapter(cmd))
                    {
                        adapter.Fill(dt);
                    }
                }
            }

            return dt;
        }
    }
}
