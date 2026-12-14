using System;
using System.Collections.Generic;
using System.Configuration;
using System.Data;
using System.Data.SqlClient;

namespace Gym_System.Core
{
    public interface IRepositorioOperadores
    {
        OperadorCredencialRegistro ObtenerPorUsuario(string usuarioNormalizado);
        OperadorResumen ObtenerPorId(long id);
        List<OperadorResumen> ListarTodos();
        int ContarAdministradoresActivos();
        int ContarOperadoresTotales();
        long Crear(
            string usuarioNormalizado,
            string nombreCompleto,
            string rol,
            ClaveHashResultado hash,
            bool requiereCambioClave,
            long? creadoPorOperadorId,
            DateTime ahoraUtc);
        bool ActualizarPerfil(long id, string nombreCompleto, string rol, bool activo, DateTime ahoraUtc);
        bool ActualizarClave(long id, ClaveHashResultado hash, bool requiereCambioClave, DateTime ahoraUtc);
        void RegistrarUltimoAcceso(long id, DateTime ahoraUtc);
    }

    /// <summary>
    /// Persistencia SQL Server de cuentas de operador (dbo.Operadores).
    /// </summary>
    public sealed class Operadores_conexion : IRepositorioOperadores
    {
        private readonly string connectionString;

        public Operadores_conexion()
        {
            ConnectionStringSettings settings = ConfigurationManager.ConnectionStrings["GymDbConnection"];
            if (settings == null || string.IsNullOrWhiteSpace(settings.ConnectionString))
            {
                throw new InvalidOperationException("No se encontró la cadena de conexión 'GymDbConnection' en la configuración.");
            }

            connectionString = settings.ConnectionString;
        }

        public Operadores_conexion(string customConnectionString)
        {
            if (string.IsNullOrWhiteSpace(customConnectionString))
            {
                throw new ArgumentException("La cadena de conexión no puede estar vacía.", nameof(customConnectionString));
            }

            connectionString = customConnectionString;
        }

        public OperadorCredencialRegistro ObtenerPorUsuario(string usuarioNormalizado)
        {
            if (string.IsNullOrWhiteSpace(usuarioNormalizado))
            {
                return null;
            }

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                const string query = @"
                    SELECT
                        id,
                        usuario,
                        nombreCompleto,
                        rol,
                        activo,
                        requiereCambioClave,
                        fechaCreacionUtc,
                        fechaActualizacionUtc,
                        ultimoAccesoUtc,
                        claveHash,
                        claveSal,
                        claveIteraciones,
                        claveAlgoritmo
                    FROM dbo.Operadores
                    WHERE usuario = @Usuario";

                using (SqlCommand cmd = new SqlCommand(query, conn))
                {
                    cmd.Parameters.Add("@Usuario", SqlDbType.NVarChar, 50).Value = usuarioNormalizado;

                    using (SqlDataReader reader = cmd.ExecuteReader())
                    {
                        if (!reader.Read())
                        {
                            return null;
                        }

                        OperadorResumen resumen = MapearResumen(reader);
                        return new OperadorCredencialRegistro(
                            resumen,
                            reader.GetString(9),
                            reader.GetString(10),
                            reader.GetInt32(11),
                            reader.GetString(12));
                    }
                }
            }
        }

        public OperadorResumen ObtenerPorId(long id)
        {
            if (id <= 0)
            {
                return null;
            }

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                const string query = @"
                    SELECT
                        id,
                        usuario,
                        nombreCompleto,
                        rol,
                        activo,
                        requiereCambioClave,
                        fechaCreacionUtc,
                        fechaActualizacionUtc,
                        ultimoAccesoUtc
                    FROM dbo.Operadores
                    WHERE id = @Id";

                using (SqlCommand cmd = new SqlCommand(query, conn))
                {
                    cmd.Parameters.Add("@Id", SqlDbType.BigInt).Value = id;
                    using (SqlDataReader reader = cmd.ExecuteReader())
                    {
                        return reader.Read() ? MapearResumen(reader) : null;
                    }
                }
            }
        }

        public List<OperadorResumen> ListarTodos()
        {
            List<OperadorResumen> lista = new List<OperadorResumen>();

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                const string query = @"
                    SELECT
                        id,
                        usuario,
                        nombreCompleto,
                        rol,
                        activo,
                        requiereCambioClave,
                        fechaCreacionUtc,
                        fechaActualizacionUtc,
                        ultimoAccesoUtc
                    FROM dbo.Operadores
                    ORDER BY activo DESC, rol ASC, usuario ASC";

                using (SqlCommand cmd = new SqlCommand(query, conn))
                using (SqlDataReader reader = cmd.ExecuteReader())
                {
                    while (reader.Read())
                    {
                        lista.Add(MapearResumen(reader));
                    }
                }
            }

            return lista;
        }

        public int ContarAdministradoresActivos()
        {
            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                const string query = @"
                    SELECT COUNT(*)
                    FROM dbo.Operadores
                    WHERE rol = N'admin' AND activo = 1";

                using (SqlCommand cmd = new SqlCommand(query, conn))
                {
                    object result = cmd.ExecuteScalar();
                    return result != null && result != DBNull.Value ? Convert.ToInt32(result) : 0;
                }
            }
        }

        public int ContarOperadoresTotales()
        {
            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                const string query = "SELECT COUNT(*) FROM dbo.Operadores";

                using (SqlCommand cmd = new SqlCommand(query, conn))
                {
                    object result = cmd.ExecuteScalar();
                    return result != null && result != DBNull.Value ? Convert.ToInt32(result) : 0;
                }
            }
        }

        public long Crear(
            string usuarioNormalizado,
            string nombreCompleto,
            string rol,
            ClaveHashResultado hash,
            bool requiereCambioClave,
            long? creadoPorOperadorId,
            DateTime ahoraUtc)
        {
            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                const string query = @"
                    INSERT INTO dbo.Operadores
                    (
                        usuario,
                        nombreCompleto,
                        rol,
                        claveHash,
                        claveSal,
                        claveIteraciones,
                        claveAlgoritmo,
                        activo,
                        requiereCambioClave,
                        fechaCreacionUtc,
                        creadoPorOperadorId
                    )
                    OUTPUT INSERTED.id
                    VALUES
                    (
                        @Usuario,
                        @NombreCompleto,
                        @Rol,
                        @ClaveHash,
                        @ClaveSal,
                        @ClaveIteraciones,
                        @ClaveAlgoritmo,
                        1,
                        @RequiereCambioClave,
                        @FechaCreacionUtc,
                        @CreadoPorOperadorId
                    )";

                using (SqlCommand cmd = new SqlCommand(query, conn))
                {
                    cmd.Parameters.Add("@Usuario", SqlDbType.NVarChar, 50).Value = usuarioNormalizado;
                    cmd.Parameters.Add("@NombreCompleto", SqlDbType.NVarChar, 120).Value = nombreCompleto;
                    cmd.Parameters.Add("@Rol", SqlDbType.NVarChar, 20).Value = rol;
                    cmd.Parameters.Add("@ClaveHash", SqlDbType.NVarChar, 256).Value = hash.HashBase64;
                    cmd.Parameters.Add("@ClaveSal", SqlDbType.NVarChar, 128).Value = hash.SalBase64;
                    cmd.Parameters.Add("@ClaveIteraciones", SqlDbType.Int).Value = hash.Iteraciones;
                    cmd.Parameters.Add("@ClaveAlgoritmo", SqlDbType.NVarChar, 40).Value = hash.Algoritmo;
                    cmd.Parameters.Add("@RequiereCambioClave", SqlDbType.Bit).Value = requiereCambioClave;
                    cmd.Parameters.Add("@FechaCreacionUtc", SqlDbType.DateTime2).Value = ahoraUtc;
                    cmd.Parameters.Add("@CreadoPorOperadorId", SqlDbType.BigInt).Value =
                        creadoPorOperadorId.HasValue ? (object)creadoPorOperadorId.Value : DBNull.Value;

                    object inserted = cmd.ExecuteScalar();
                    return inserted != null && inserted != DBNull.Value ? Convert.ToInt64(inserted) : 0L;
                }
            }
        }

        public bool ActualizarPerfil(long id, string nombreCompleto, string rol, bool activo, DateTime ahoraUtc)
        {
            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                const string query = @"
                    UPDATE dbo.Operadores
                    SET nombreCompleto = @NombreCompleto,
                        rol = @Rol,
                        activo = @Activo,
                        fechaActualizacionUtc = @FechaActualizacionUtc
                    WHERE id = @Id";

                using (SqlCommand cmd = new SqlCommand(query, conn))
                {
                    cmd.Parameters.Add("@Id", SqlDbType.BigInt).Value = id;
                    cmd.Parameters.Add("@NombreCompleto", SqlDbType.NVarChar, 120).Value = nombreCompleto;
                    cmd.Parameters.Add("@Rol", SqlDbType.NVarChar, 20).Value = rol;
                    cmd.Parameters.Add("@Activo", SqlDbType.Bit).Value = activo;
                    cmd.Parameters.Add("@FechaActualizacionUtc", SqlDbType.DateTime2).Value = ahoraUtc;

                    return cmd.ExecuteNonQuery() == 1;
                }
            }
        }

        public bool ActualizarClave(long id, ClaveHashResultado hash, bool requiereCambioClave, DateTime ahoraUtc)
        {
            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                const string query = @"
                    UPDATE dbo.Operadores
                    SET claveHash = @ClaveHash,
                        claveSal = @ClaveSal,
                        claveIteraciones = @ClaveIteraciones,
                        claveAlgoritmo = @ClaveAlgoritmo,
                        requiereCambioClave = @RequiereCambioClave,
                        fechaActualizacionUtc = @FechaActualizacionUtc
                    WHERE id = @Id";

                using (SqlCommand cmd = new SqlCommand(query, conn))
                {
                    cmd.Parameters.Add("@Id", SqlDbType.BigInt).Value = id;
                    cmd.Parameters.Add("@ClaveHash", SqlDbType.NVarChar, 256).Value = hash.HashBase64;
                    cmd.Parameters.Add("@ClaveSal", SqlDbType.NVarChar, 128).Value = hash.SalBase64;
                    cmd.Parameters.Add("@ClaveIteraciones", SqlDbType.Int).Value = hash.Iteraciones;
                    cmd.Parameters.Add("@ClaveAlgoritmo", SqlDbType.NVarChar, 40).Value = hash.Algoritmo;
                    cmd.Parameters.Add("@RequiereCambioClave", SqlDbType.Bit).Value = requiereCambioClave;
                    cmd.Parameters.Add("@FechaActualizacionUtc", SqlDbType.DateTime2).Value = ahoraUtc;

                    return cmd.ExecuteNonQuery() == 1;
                }
            }
        }

        public void RegistrarUltimoAcceso(long id, DateTime ahoraUtc)
        {
            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                const string query = @"
                    UPDATE dbo.Operadores
                    SET ultimoAccesoUtc = @UltimoAccesoUtc
                    WHERE id = @Id";

                using (SqlCommand cmd = new SqlCommand(query, conn))
                {
                    cmd.Parameters.Add("@Id", SqlDbType.BigInt).Value = id;
                    cmd.Parameters.Add("@UltimoAccesoUtc", SqlDbType.DateTime2).Value = ahoraUtc;
                    cmd.ExecuteNonQuery();
                }
            }
        }

        private static OperadorResumen MapearResumen(SqlDataReader reader)
        {
            return new OperadorResumen(
                id: reader.GetInt64(0),
                usuario: reader.GetString(1),
                nombreCompleto: reader.GetString(2),
                rol: reader.GetString(3),
                activo: reader.GetBoolean(4),
                requiereCambioClave: reader.GetBoolean(5),
                fechaCreacionUtc: DateTime.SpecifyKind(reader.GetDateTime(6), DateTimeKind.Utc),
                fechaActualizacionUtc: reader.IsDBNull(7)
                    ? (DateTime?)null
                    : DateTime.SpecifyKind(reader.GetDateTime(7), DateTimeKind.Utc),
                ultimoAccesoUtc: reader.IsDBNull(8)
                    ? (DateTime?)null
                    : DateTime.SpecifyKind(reader.GetDateTime(8), DateTimeKind.Utc));
        }
    }
}
