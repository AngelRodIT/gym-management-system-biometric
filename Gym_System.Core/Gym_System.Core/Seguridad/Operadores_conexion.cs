using System;
using System.Collections.Generic;
using System.Configuration;
using System.Data;
using System.Data.SqlClient;

namespace Gym_System.Core
{
    internal interface IRepositorioOperadores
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
            DateTime ahoraUtc,
            EventoAuditoria eventoAuditoria = null);
        bool ActualizarPerfilConProteccionUltimoAdmin(
            long id,
            string nombreCompleto,
            string rol,
            bool activo,
            DateTime ahoraUtc,
            EventoAuditoria eventoAuditoria = null);
        bool ActualizarClave(
            long id,
            ClaveHashResultado hash,
            bool requiereCambioClave,
            DateTime ahoraUtc,
            EventoAuditoria eventoAuditoria = null);
        void RegistrarUltimoAcceso(
            long id,
            DateTime ahoraUtc,
            EventoAuditoria eventoAuditoria = null);
    }

    /// <summary>
    /// Persistencia SQL Server de cuentas de operador (dbo.Operadores).
    /// Es internal para impedir que código externo eluda ServicioOperadores, autorización o auditoría atómica.
    /// Ejecuta escrituras junto con su evento de auditoría dentro de una misma transacción y serializa
    /// la protección del último administrador activo con UPDLOCK/HOLDLOCK.
    /// </summary>
    internal sealed class Operadores_conexion : IRepositorioOperadores
    {
        private const string MensajeEsquemaNoMigrado =
            "La base de datos no tiene aplicada la migración de operadores y auditoría (002). " +
            "Ejecuta database/migrations/002_operadores_auditoria.sql y luego scripts/Initialize-FirstAdmin.ps1 antes de iniciar sesión.";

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

        public static bool EsErrorObjetoInexistente(SqlException ex)
        {
            if (ex == null)
            {
                return false;
            }

            for (int i = 0; i < ex.Errors.Count; i++)
            {
                if (ex.Errors[i].Number == 208)
                {
                    return true;
                }
            }

            return ex.Number == 208;
        }

        public OperadorCredencialRegistro ObtenerPorUsuario(string usuarioNormalizado)
        {
            if (string.IsNullOrWhiteSpace(usuarioNormalizado))
            {
                return null;
            }

            try
            {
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
            catch (SqlException ex) when (EsErrorObjetoInexistente(ex))
            {
                throw new EsquemaNoMigradoException(MensajeEsquemaNoMigrado, ex);
            }
        }

        public OperadorResumen ObtenerPorId(long id)
        {
            if (id <= 0)
            {
                return null;
            }

            try
            {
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
            catch (SqlException ex) when (EsErrorObjetoInexistente(ex))
            {
                throw new EsquemaNoMigradoException(MensajeEsquemaNoMigrado, ex);
            }
        }

        public List<OperadorResumen> ListarTodos()
        {
            Autorizacion.Exigir(PermisoOperacion.GestionarOperadores, "Listar cuentas de operador");

            List<OperadorResumen> lista = new List<OperadorResumen>();

            try
            {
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
            }
            catch (SqlException ex) when (EsErrorObjetoInexistente(ex))
            {
                throw new EsquemaNoMigradoException(MensajeEsquemaNoMigrado, ex);
            }

            return lista;
        }

        public int ContarAdministradoresActivos()
        {
            try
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
            catch (SqlException ex) when (EsErrorObjetoInexistente(ex))
            {
                throw new EsquemaNoMigradoException(MensajeEsquemaNoMigrado, ex);
            }
        }

        public int ContarOperadoresTotales()
        {
            try
            {
                using (SqlConnection conn = new SqlConnection(connectionString))
                {
                    conn.Open();
                    const string queryEsquema = @"
                        SELECT CASE
                            WHEN OBJECT_ID(N'dbo.Operadores', N'U') IS NOT NULL
                             AND OBJECT_ID(N'dbo.AuditoriaOperaciones', N'U') IS NOT NULL
                             AND OBJECT_ID(N'dbo.AuditoriaArchivoTrimestral', N'U') IS NOT NULL
                            THEN 1 ELSE 0
                        END";

                    using (SqlCommand cmdEsquema = new SqlCommand(queryEsquema, conn))
                    {
                        int migrada = Convert.ToInt32(cmdEsquema.ExecuteScalar());
                        if (migrada != 1)
                        {
                            throw new EsquemaNoMigradoException(MensajeEsquemaNoMigrado);
                        }
                    }

                    const string query = "SELECT COUNT(*) FROM dbo.Operadores";
                    using (SqlCommand cmd = new SqlCommand(query, conn))
                    {
                        object result = cmd.ExecuteScalar();
                        return result != null && result != DBNull.Value ? Convert.ToInt32(result) : 0;
                    }
                }
            }
            catch (SqlException ex) when (EsErrorObjetoInexistente(ex))
            {
                throw new EsquemaNoMigradoException(MensajeEsquemaNoMigrado, ex);
            }
        }

        public long Crear(
            string usuarioNormalizado,
            string nombreCompleto,
            string rol,
            ClaveHashResultado hash,
            bool requiereCambioClave,
            long? creadoPorOperadorId,
            DateTime ahoraUtc,
            EventoAuditoria eventoAuditoria = null)
        {
            Autorizacion.Exigir(PermisoOperacion.GestionarOperadores, "Crear cuenta de operador");
            if (eventoAuditoria == null)
            {
                throw new ArgumentNullException(nameof(eventoAuditoria), "Crear operador exige evento de auditoría atómico.");
            }

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlTransaction tx = conn.BeginTransaction())
                {
                    try
                    {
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

                        long nuevoId;
                        using (SqlCommand cmd = new SqlCommand(query, conn, tx))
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
                            nuevoId = inserted != null && inserted != DBNull.Value ? Convert.ToInt64(inserted) : 0L;
                        }

                        if (nuevoId <= 0)
                        {
                            tx.Rollback();
                            throw new InvalidOperationException("No se pudo crear la cuenta del operador.");
                        }

                        if (eventoAuditoria != null)
                        {
                            eventoAuditoria.EntidadId = nuevoId;
                            Auditoria.RegistrarEnTransaccion(conn, tx, eventoAuditoria);
                        }

                        tx.Commit();
                        return nuevoId;
                    }
                    catch
                    {
                        try { tx.Rollback(); } catch { }
                        throw;
                    }
                }
            }
        }

        /// <summary>
        /// Actualiza perfil, rol y estado de un operador bajo bloqueo serializable de administradores activos
        /// (UPDLOCK, HOLDLOCK) para impedir que dos admins se degraden/desactiven concurrentemente dejando la BD sin admin.
        /// Persiste la auditoría en la misma transacción.
        /// </summary>
        public bool ActualizarPerfilConProteccionUltimoAdmin(
            long id,
            string nombreCompleto,
            string rol,
            bool activo,
            DateTime ahoraUtc,
            EventoAuditoria eventoAuditoria = null)
        {
            Autorizacion.Exigir(PermisoOperacion.GestionarOperadores, "Editar cuenta de operador");
            if (eventoAuditoria == null)
            {
                throw new ArgumentNullException(nameof(eventoAuditoria), "Editar operador exige evento de auditoría atómico.");
            }

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlTransaction tx = conn.BeginTransaction(IsolationLevel.Serializable))
                {
                    try
                    {
                        // Bloquear fila objetivo y evaluar si actualmente es admin activo
                        const string queryObjetivo = @"
                            SELECT rol, activo
                            FROM dbo.Operadores WITH (UPDLOCK, HOLDLOCK)
                            WHERE id = @Id";

                        string rolActual = null;
                        bool activoActual = false;
                        using (SqlCommand cmdObj = new SqlCommand(queryObjetivo, conn, tx))
                        {
                            cmdObj.Parameters.Add("@Id", SqlDbType.BigInt).Value = id;
                            using (SqlDataReader reader = cmdObj.ExecuteReader())
                            {
                                if (reader.Read())
                                {
                                    rolActual = reader.GetString(0);
                                    activoActual = reader.GetBoolean(1);
                                }
                            }
                        }

                        if (rolActual == null)
                        {
                            tx.Rollback();
                            return false;
                        }

                        bool eraAdminActivo = activoActual && string.Equals(RolOperador.Normalizar(rolActual), RolOperador.Admin, StringComparison.Ordinal);
                        bool seguiraAdminActivo = activo && string.Equals(RolOperador.Normalizar(rol), RolOperador.Admin, StringComparison.Ordinal);

                        if (eraAdminActivo && !seguiraAdminActivo)
                        {
                            const string queryOtrosAdmins = @"
                                SELECT COUNT(*)
                                FROM dbo.Operadores WITH (UPDLOCK, HOLDLOCK)
                                WHERE rol = N'admin'
                                  AND activo = 1
                                  AND id <> @Id";

                            int otrosAdmins;
                            using (SqlCommand cmdOtros = new SqlCommand(queryOtrosAdmins, conn, tx))
                            {
                                cmdOtros.Parameters.Add("@Id", SqlDbType.BigInt).Value = id;
                                otrosAdmins = Convert.ToInt32(cmdOtros.ExecuteScalar());
                            }

                            if (otrosAdmins < 1)
                            {
                                tx.Rollback();
                                throw new InvalidOperationException(
                                    "No se puede desactivar ni cambiar de rol al último administrador activo del sistema.");
                            }
                        }

                        const string queryUpdate = @"
                            UPDATE dbo.Operadores
                            SET nombreCompleto = @NombreCompleto,
                                rol = @Rol,
                                activo = @Activo,
                                fechaActualizacionUtc = @FechaActualizacionUtc
                            WHERE id = @Id";

                        int rows;
                        using (SqlCommand cmd = new SqlCommand(queryUpdate, conn, tx))
                        {
                            cmd.Parameters.Add("@Id", SqlDbType.BigInt).Value = id;
                            cmd.Parameters.Add("@NombreCompleto", SqlDbType.NVarChar, 120).Value = nombreCompleto;
                            cmd.Parameters.Add("@Rol", SqlDbType.NVarChar, 20).Value = rol;
                            cmd.Parameters.Add("@Activo", SqlDbType.Bit).Value = activo;
                            cmd.Parameters.Add("@FechaActualizacionUtc", SqlDbType.DateTime2).Value = ahoraUtc;
                            rows = cmd.ExecuteNonQuery();
                        }

                        if (rows != 1)
                        {
                            tx.Rollback();
                            return false;
                        }

                        if (eventoAuditoria != null)
                        {
                            Auditoria.RegistrarEnTransaccion(conn, tx, eventoAuditoria);
                        }

                        tx.Commit();
                        return true;
                    }
                    catch
                    {
                        try { tx.Rollback(); } catch { }
                        throw;
                    }
                }
            }
        }

        public bool ActualizarClave(
            long id,
            ClaveHashResultado hash,
            bool requiereCambioClave,
            DateTime ahoraUtc,
            EventoAuditoria eventoAuditoria = null)
        {
            OperadorAutenticado actual = Autorizacion.ExigirAutenticado("Actualizar contraseña de operador");
            if (actual.Id != id || requiereCambioClave)
            {
                Autorizacion.Exigir(PermisoOperacion.GestionarOperadores, "Restablecer contraseña de operador");
            }

            if (eventoAuditoria == null)
            {
                throw new ArgumentNullException(nameof(eventoAuditoria), "Actualizar contraseña exige evento de auditoría atómico.");
            }

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlTransaction tx = conn.BeginTransaction())
                {
                    try
                    {
                        const string query = @"
                            UPDATE dbo.Operadores
                            SET claveHash = @ClaveHash,
                                claveSal = @ClaveSal,
                                claveIteraciones = @ClaveIteraciones,
                                claveAlgoritmo = @ClaveAlgoritmo,
                                requiereCambioClave = @RequiereCambioClave,
                                fechaActualizacionUtc = @FechaActualizacionUtc
                            WHERE id = @Id";

                        int rows;
                        using (SqlCommand cmd = new SqlCommand(query, conn, tx))
                        {
                            cmd.Parameters.Add("@Id", SqlDbType.BigInt).Value = id;
                            cmd.Parameters.Add("@ClaveHash", SqlDbType.NVarChar, 256).Value = hash.HashBase64;
                            cmd.Parameters.Add("@ClaveSal", SqlDbType.NVarChar, 128).Value = hash.SalBase64;
                            cmd.Parameters.Add("@ClaveIteraciones", SqlDbType.Int).Value = hash.Iteraciones;
                            cmd.Parameters.Add("@ClaveAlgoritmo", SqlDbType.NVarChar, 40).Value = hash.Algoritmo;
                            cmd.Parameters.Add("@RequiereCambioClave", SqlDbType.Bit).Value = requiereCambioClave;
                            cmd.Parameters.Add("@FechaActualizacionUtc", SqlDbType.DateTime2).Value = ahoraUtc;
                            rows = cmd.ExecuteNonQuery();
                        }

                        if (rows != 1)
                        {
                            tx.Rollback();
                            return false;
                        }

                        if (eventoAuditoria != null)
                        {
                            Auditoria.RegistrarEnTransaccion(conn, tx, eventoAuditoria);
                        }

                        tx.Commit();
                        return true;
                    }
                    catch
                    {
                        try { tx.Rollback(); } catch { }
                        throw;
                    }
                }
            }
        }

        /// <summary>
        /// Abre la sesión de operador en el servidor (dbo.usp_SesionOperador_Abrir, migración 006) con la prueba de la
        /// contraseña (hash PBKDF2 ya verificado). Devuelve el token de 32 bytes, o null si la base aún no tiene la 006.
        /// </summary>
        internal byte[] AbrirSesionServidor(string usuarioNormalizado, string claveHash)
        {
            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlCommand cmd = new SqlCommand("dbo.usp_SesionOperador_Abrir", conn))
                {
                    cmd.CommandType = CommandType.StoredProcedure;
                    cmd.Parameters.Add("@Usuario", SqlDbType.NVarChar, 50).Value = usuarioNormalizado ?? string.Empty;
                    cmd.Parameters.Add("@ClaveHash", SqlDbType.NVarChar, 256).Value = (object)claveHash ?? DBNull.Value;
                    SqlParameter pToken = cmd.Parameters.Add("@TokenSesion", SqlDbType.VarBinary, 32);
                    pToken.Direction = ParameterDirection.Output;
                    SqlParameter pId = cmd.Parameters.Add("@OperadorId", SqlDbType.BigInt);
                    pId.Direction = ParameterDirection.Output;
                    SqlParameter pRol = cmd.Parameters.Add("@Rol", SqlDbType.NVarChar, 20);
                    pRol.Direction = ParameterDirection.Output;

                    try
                    {
                        cmd.ExecuteNonQuery();
                    }
                    catch (SqlException ex) when (ex.Number == 2812)
                    {
                        // Procedimiento inexistente: la base no tiene la migración 006.
                        return null;
                    }

                    return pToken.Value as byte[];
                }
            }
        }

        /// <summary>Cierra en el servidor la sesión del token (dbo.usp_SesionOperador_Cerrar).</summary>
        internal void CerrarSesionServidor(byte[] token)
        {
            if (token == null)
            {
                return;
            }

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlCommand cmd = new SqlCommand("dbo.usp_SesionOperador_Cerrar", conn))
                {
                    cmd.CommandType = CommandType.StoredProcedure;
                    cmd.Parameters.Add("@TokenSesion", SqlDbType.VarBinary, 32).Value = token;
                    cmd.ExecuteNonQuery();
                }
            }
        }

        public void RegistrarUltimoAcceso(
            long id,
            DateTime ahoraUtc,
            EventoAuditoria eventoAuditoria = null)
        {
            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                using (SqlTransaction tx = conn.BeginTransaction())
                {
                    try
                    {
                        const string query = @"
                            UPDATE dbo.Operadores
                            SET ultimoAccesoUtc = @UltimoAccesoUtc
                            WHERE id = @Id";

                        using (SqlCommand cmd = new SqlCommand(query, conn, tx))
                        {
                            cmd.Parameters.Add("@Id", SqlDbType.BigInt).Value = id;
                            cmd.Parameters.Add("@UltimoAccesoUtc", SqlDbType.DateTime2).Value = ahoraUtc;
                            cmd.ExecuteNonQuery();
                        }

                        if (eventoAuditoria != null)
                        {
                            Auditoria.RegistrarEnTransaccion(conn, tx, eventoAuditoria);
                        }

                        tx.Commit();
                    }
                    catch
                    {
                        try { tx.Rollback(); } catch { }
                        throw;
                    }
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
