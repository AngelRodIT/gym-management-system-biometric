using System;
using System.Configuration;
using System.Data;
using System.Data.SqlClient;

namespace Gym_System.Core
{
    public class Visitas_conexion : IRepositorioVisitas
    {
        private readonly string connectionString;

        public Visitas_conexion()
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
        public Visitas_conexion(string customConnectionString)
        {
            if (string.IsNullOrWhiteSpace(customConnectionString))
            {
                throw new ArgumentException("La cadena de conexión no puede estar vacía.", nameof(customConnectionString));
            }

            connectionString = customConnectionString;
        }

        public void InsertarVisita(Visitas_agregar visita)
        {
            VisitasValidacionResultado validacion = VisitasValidador.ValidarVisita(visita);
            if (!validacion.EsValido)
            {
                throw new ArgumentException(validacion.ResumenErrores, nameof(visita));
            }

            Visitas_agregar visitaValidada = validacion.VisitaValidada;

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                const string query = "INSERT INTO dbo.Visitas (nombre, fecha, precio) VALUES (@Nombre, @Fecha, @Precio)";

                using (SqlCommand cmd = new SqlCommand(query, conn))
                {
                    cmd.Parameters.Add("@Nombre", SqlDbType.NVarChar, VisitasValidador.NombreLongitudMaxima).Value = visitaValidada.Nombre;
                    cmd.Parameters.Add("@Fecha", SqlDbType.DateTime).Value = visitaValidada.Fecha.Value;

                    SqlParameter precioParam = cmd.Parameters.Add("@Precio", SqlDbType.Decimal);
                    precioParam.Precision = 10;
                    precioParam.Scale = 2;
                    precioParam.Value = visitaValidada.Precio;

                    int filasAfectadas = cmd.ExecuteNonQuery();
                    if (filasAfectadas <= 0)
                    {
                        throw new InvalidOperationException("No se pudo persistir el registro de la visita en SQL Server.");
                    }
                }
            }
        }

        public DataTable ObtenerVisitas()
        {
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
            DataTable dt = new DataTable();

            using (SqlConnection connection = new SqlConnection(connectionString))
            {
                connection.Open();

                // Rango semiabierto [inicioMes, inicioMesSiguiente) para incluir todo el último día del mes.
                DateTime ahora = DateTime.Now;
                DateTime inicioMes = new DateTime(ahora.Year, ahora.Month, 1);
                DateTime finMesExclusivo = inicioMes.AddMonths(1);

                const string query = @"
                SELECT
                    id,
                    nombre,
                    fecha,
                    precio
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
