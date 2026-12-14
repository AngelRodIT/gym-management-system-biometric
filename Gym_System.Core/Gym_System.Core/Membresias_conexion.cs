using System;
using System.Collections.Generic;
using System.Configuration;
using System.Data;
using System.Data.SqlClient;
using Gym_System.Core;

namespace Gym_System.Data
{
    public class Membresias_conexion
    {
        public const int NombreLongitudMaxima = 100;
        public const int UnidadDuracionLongitudMaxima = 20;
        public const decimal PrecioMinimo = 0m;
        public const decimal PrecioMaximo = 99999999.99m;

        private readonly string connectionString;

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

            this.connectionString = connectionString;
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

            if (membresia.Precio < PrecioMinimo)
            {
                throw new ArgumentException(
                    "El precio del plan no puede ser negativo (rango permitido para DECIMAL(10,2): 0.00 a 99999999.99).",
                    nameof(membresia));
            }

            if (membresia.Precio > PrecioMaximo)
            {
                throw new ArgumentException(
                    "El precio del plan excede el límite permitido para DECIMAL(10,2) (máximo 99999999.99).",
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
            ValidarMembresiaParaAlta(membresia);

            using (SqlConnection con = new SqlConnection(connectionString))
            {
                const string query = @"
                    INSERT INTO dbo.Membresias (Nombre, Duracion, Precio, UnidadDuracion, activa, fechaRetiro)
                    VALUES (@Nombre, @Duracion, @Precio, @UnidadDuracion, 1, NULL)";

                using (SqlCommand cmd = new SqlCommand(query, con))
                {
                    cmd.Parameters.Add("@Nombre", SqlDbType.NVarChar, NombreLongitudMaxima).Value = membresia.Nombre;
                    cmd.Parameters.Add("@Duracion", SqlDbType.Int).Value = membresia.Duracion;
                    var precioParam = cmd.Parameters.Add("@Precio", SqlDbType.Decimal);
                    precioParam.Precision = 10;
                    precioParam.Scale = 2;
                    precioParam.Value = decimal.Round(membresia.Precio, 2);
                    cmd.Parameters.Add("@UnidadDuracion", SqlDbType.NVarChar, UnidadDuracionLongitudMaxima).Value = membresia.UnidadDuracion;

                    con.Open();
                    return cmd.ExecuteNonQuery() > 0;
                }
            }
        }

        /// <summary>
        /// Obtiene el catálogo de membresías para administración, indicando su estado (Activa / Retirada).
        /// </summary>
        public DataTable ObtenerMembresia(bool incluirRetiradas = true)
        {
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
        /// Cuenta los socios con vigencia actual asociados al plan indicado.
        /// </summary>
        public int ContarSociosVigentesPorMembresia(long idMembresia, DateTime? fechaReferencia = null)
        {
            if (idMembresia <= 0)
            {
                return 0;
            }

            DateTime fecha = fechaReferencia ?? DateTime.Now;

            using (SqlConnection connection = new SqlConnection(connectionString))
            {
                const string query = @"
                    SELECT COUNT(*)
                    FROM dbo.Miembros
                    WHERE idMembresia = @id
                      AND (
                          (fechaFin IS NOT NULL AND fechaFin >= @fecha)
                          OR (fechaFin IS NULL AND estado = N'Activo')
                      )";

                using (SqlCommand cmd = new SqlCommand(query, connection))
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
        /// Retira lógicamente un plan dentro de una transacción atómica sin borrar pagos ni modificar socios.
        /// El plan queda oculto para nuevos cobros (activa = 0) y conserva intactos pagos, montos y vigencias.
        /// </summary>
        public bool RetirarMembresia(long idMembresia)
        {
            if (idMembresia <= 0)
            {
                return false;
            }

            using (SqlConnection connection = new SqlConnection(connectionString))
            {
                connection.Open();
                using (SqlTransaction transaccion = connection.BeginTransaction())
                {
                    try
                    {
                        const string queryVerificar = @"
                            SELECT activa
                            FROM dbo.Membresias WITH (UPDLOCK, ROWLOCK)
                            WHERE id = @id";

                        bool existeYActiva = false;
                        using (SqlCommand cmdVerificar = new SqlCommand(queryVerificar, connection, transaccion))
                        {
                            cmdVerificar.Parameters.Add("@id", SqlDbType.BigInt).Value = idMembresia;
                            object resultado = cmdVerificar.ExecuteScalar();
                            if (resultado != null && resultado != DBNull.Value)
                            {
                                existeYActiva = Convert.ToBoolean(resultado);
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
