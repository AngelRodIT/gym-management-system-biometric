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
    /// Con la migración 006 aplicada, toda lectura de parámetros de clave, apertura/renovación/cierre de sesiones
    /// y escritura sobre dbo.Operadores pasa por procedimientos almacenados (WITH EXECUTE AS OWNER) que validan
    /// el token de sesión en servidor, auditan en la misma transacción y nunca exponen claveHash.
    /// </summary>
    internal sealed class Operadores_conexion : IRepositorioOperadores
    {
        private const int TimeoutCortoSegundos = 3;
        private const string MensajeEsquemaNoMigrado =
            "La base de datos no tiene aplicada la migración de operadores y auditoría (002). " +
            "Ejecuta database/migrations/002_operadores_auditoria.sql y luego scripts/Initialize-FirstAdmin.ps1 antes de iniciar sesión.";

        private readonly string connectionString;
        private readonly Action<SqlConnection> alAbrirConexion;

        public Operadores_conexion()
        {
            ConnectionStringSettings settings = ConfigurationManager.ConnectionStrings["GymDbConnection"];
            if (settings == null || string.IsNullOrWhiteSpace(settings.ConnectionString))
            {
                throw new InvalidOperationException("No se encontró la cadena de conexión 'GymDbConnection' en la configuración.");
            }

            ValidadorConexionSql.ExigirCifradoSiEsRed(settings.ConnectionString);
            connectionString = settings.ConnectionString;
        }

        public Operadores_conexion(string customConnectionString)
            : this(customConnectionString, null)
        {
        }

        /// <summary>
        /// Seam de pruebas: <paramref name="alAbrir"/> se ejecuta tras abrir cada conexión
        /// (p. ej. EXECUTE AS USER para validar el rol de mínimos privilegios en LocalDB).
        /// </summary>
        internal Operadores_conexion(string customConnectionString, Action<SqlConnection> alAbrir)
        {
            if (string.IsNullOrWhiteSpace(customConnectionString))
            {
                throw new ArgumentException("La cadena de conexión no puede estar vacía.", nameof(customConnectionString));
            }

            ValidadorConexionSql.ExigirCifradoSiEsRed(customConnectionString);
            connectionString = customConnectionString;
            alAbrirConexion = alAbrir;
        }

        private SqlConnection AbrirConexion(int? connectTimeoutSegundos = null)
        {
            string cs = connectionString;
            if (connectTimeoutSegundos.HasValue && connectTimeoutSegundos.Value > 0)
            {
                try
                {
                    SqlConnectionStringBuilder builder = new SqlConnectionStringBuilder(connectionString);
                    if (builder.ConnectTimeout > connectTimeoutSegundos.Value)
                    {
                        builder.ConnectTimeout = connectTimeoutSegundos.Value;
                        cs = builder.ConnectionString;
                    }
                }
                catch
                {
                    cs = connectionString;
                }
            }

            SqlConnection conn = new SqlConnection(cs);
            try
            {
                conn.Open();
                alAbrirConexion?.Invoke(conn);
                return conn;
            }
            catch
            {
                conn.Dispose();
                throw;
            }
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

        private static byte[] TokenSesionActual()
        {
            OperadorAutenticado actual = SesionOperador.Actual;
            return actual != null && actual.TieneSesionServidor ? actual.TokenSesionServidor : null;
        }

        private static AutorizacionException AutorizacionDesdeServidor(SqlException ex)
        {
            OperadorAutenticado actual = SesionOperador.Actual;
            return new AutorizacionException(
                ex.Message,
                PermisoOperacion.GestionarOperadores,
                actual != null ? actual.Rol : string.Empty,
                actual != null ? actual.Usuario : string.Empty);
        }

        /// <summary>
        /// Con la migración 006 el rol de la app no puede leer dbo.Operadores: la lectura pasa por
        /// dbo.usp_Operador_ObtenerPorId con el token de la sesión (propia cuenta o admin). Devuelve false
        /// solo si la base aún no tiene el procedimiento (2812) para usar la ruta legada.
        /// </summary>
        private bool TryObtenerPorIdServidor(byte[] token, long id, out OperadorResumen resumen)
        {
            resumen = null;
            try
            {
                using (SqlConnection conn = AbrirConexion())
                using (SqlCommand cmd = new SqlCommand("dbo.usp_Operador_ObtenerPorId", conn))
                {
                    cmd.CommandType = CommandType.StoredProcedure;
                    cmd.Parameters.Add("@TokenSesion", SqlDbType.VarBinary, 32).Value = token;
                    cmd.Parameters.Add("@OperadorId", SqlDbType.BigInt).Value = id;
                    using (SqlDataReader reader = cmd.ExecuteReader())
                    {
                        resumen = reader.Read() ? MapearResumen(reader) : null;
                    }
                }

                return true;
            }
            catch (SqlException ex) when (ex.Number == 2812)
            {
                return false;
            }
            catch (SqlException ex) when (ex.Number == 50081 || ex.Number == 50078)
            {
                throw AutorizacionDesdeServidor(ex);
            }
        }

        internal OperadorResumen ObtenerResumenPorUsuario(string usuarioNormalizado)
        {
            if (string.IsNullOrWhiteSpace(usuarioNormalizado))
            {
                return null;
            }

            try
            {
                using (SqlConnection conn = AbrirConexion())
                {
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
                        WHERE usuario = @Usuario";

                    using (SqlCommand cmd = new SqlCommand(query, conn))
                    {
                        cmd.Parameters.Add("@Usuario", SqlDbType.NVarChar, 50).Value = usuarioNormalizado;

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

        /// <summary>
        /// Obtiene únicamente sal, iteraciones y algoritmo mediante dbo.usp_Operador_ObtenerParametrosClave
        /// (sin exponer jamás claveHash). Devuelve false únicamente si la base aún no tiene la migración 006 (error 2812).
        /// </summary>
        internal bool TryObtenerParametrosClave(string usuarioNormalizado, out OperadorParametrosClave parametros)
        {
            parametros = null;

            try
            {
                using (SqlConnection conn = AbrirConexion())
                using (SqlCommand cmd = new SqlCommand("dbo.usp_Operador_ObtenerParametrosClave", conn))
                {
                    cmd.CommandType = CommandType.StoredProcedure;
                    cmd.Parameters.Add("@Usuario", SqlDbType.NVarChar, 50).Value = usuarioNormalizado ?? string.Empty;
                    SqlParameter pSal = cmd.Parameters.Add("@ClaveSal", SqlDbType.NVarChar, 128);
                    pSal.Direction = ParameterDirection.Output;
                    SqlParameter pIter = cmd.Parameters.Add("@ClaveIteraciones", SqlDbType.Int);
                    pIter.Direction = ParameterDirection.Output;
                    SqlParameter pAlg = cmd.Parameters.Add("@ClaveAlgoritmo", SqlDbType.NVarChar, 40);
                    pAlg.Direction = ParameterDirection.Output;
                    SqlParameter pEnc = cmd.Parameters.Add("@Encontrado", SqlDbType.Bit);
                    pEnc.Direction = ParameterDirection.Output;

                    cmd.ExecuteNonQuery();

                    bool encontrado = pEnc.Value != null && pEnc.Value != DBNull.Value && Convert.ToBoolean(pEnc.Value);
                    string sal = pSal.Value != null && pSal.Value != DBNull.Value ? Convert.ToString(pSal.Value) : string.Empty;
                    int iter = pIter.Value != null && pIter.Value != DBNull.Value ? Convert.ToInt32(pIter.Value) : 0;
                    string alg = pAlg.Value != null && pAlg.Value != DBNull.Value ? Convert.ToString(pAlg.Value) : string.Empty;

                    parametros = new OperadorParametrosClave(encontrado, sal, iter, alg);
                    return true;
                }
            }
            catch (SqlException ex) when (ex.Number == 2812)
            {
                return false;
            }
            catch (SqlException ex) when (EsErrorObjetoInexistente(ex))
            {
                throw new EsquemaNoMigradoException(MensajeEsquemaNoMigrado, ex);
            }
        }

        public OperadorCredencialRegistro ObtenerPorUsuario(string usuarioNormalizado)
        {
            if (string.IsNullOrWhiteSpace(usuarioNormalizado))
            {
                return null;
            }

            try
            {
                using (SqlConnection conn = AbrirConexion())
                {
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

            byte[] tokenServidor = TokenSesionActual();
            OperadorResumen resumenServidor;
            if (tokenServidor != null && TryObtenerPorIdServidor(tokenServidor, id, out resumenServidor))
            {
                return resumenServidor;
            }

            try
            {
                using (SqlConnection conn = AbrirConexion())
                {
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

            byte[] tokenServidor = TokenSesionActual();
            if (tokenServidor != null)
            {
                try
                {
                    using (SqlConnection conn = AbrirConexion())
                    using (SqlCommand cmd = new SqlCommand("dbo.usp_Operador_Listar", conn))
                    {
                        cmd.CommandType = CommandType.StoredProcedure;
                        cmd.Parameters.Add("@TokenSesion", SqlDbType.VarBinary, 32).Value = tokenServidor;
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
                catch (SqlException ex) when (ex.Number == 2812)
                {
                    lista.Clear();
                }
                catch (SqlException ex) when (ex.Number == 50081 || ex.Number == 50078)
                {
                    throw AutorizacionDesdeServidor(ex);
                }
            }

            try
            {
                using (SqlConnection conn = AbrirConexion())
                {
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
                using (SqlConnection conn = AbrirConexion())
                {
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
            // Migración 006: el rol de la app no lee dbo.Operadores; el procedimiento solo indica si existe alguna cuenta.
            try
            {
                using (SqlConnection conn = AbrirConexion())
                using (SqlCommand cmd = new SqlCommand("dbo.usp_Operador_HayRegistrados", conn))
                {
                    cmd.CommandType = CommandType.StoredProcedure;
                    SqlParameter pHay = cmd.Parameters.Add("@Hay", SqlDbType.Bit);
                    pHay.Direction = ParameterDirection.Output;
                    cmd.ExecuteNonQuery();
                    return pHay.Value != null && pHay.Value != DBNull.Value && Convert.ToBoolean(pHay.Value) ? 1 : 0;
                }
            }
            catch (SqlException ex) when (ex.Number == 2812)
            {
                // Base sin migración 006: ruta legada.
            }

            try
            {
                using (SqlConnection conn = AbrirConexion())
                {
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
            OperadorAutenticado admin = Autorizacion.Exigir(PermisoOperacion.GestionarOperadores, "Crear cuenta de operador");
            if (eventoAuditoria == null)
            {
                throw new ArgumentNullException(nameof(eventoAuditoria), "Crear operador exige evento de auditoría atómico.");
            }

            try
            {
                using (SqlConnection conn = AbrirConexion())
                using (SqlCommand cmd = new SqlCommand("dbo.usp_Operador_Crear", conn))
                {
                    cmd.CommandType = CommandType.StoredProcedure;
                    byte[] token = admin.TokenSesionServidor;
                    cmd.Parameters.Add("@TokenSesion", SqlDbType.VarBinary, 32).Value = (object)token ?? DBNull.Value;
                    cmd.Parameters.Add("@Usuario", SqlDbType.NVarChar, 50).Value = usuarioNormalizado;
                    cmd.Parameters.Add("@NombreCompleto", SqlDbType.NVarChar, 120).Value = nombreCompleto;
                    cmd.Parameters.Add("@Rol", SqlDbType.NVarChar, 20).Value = rol;
                    cmd.Parameters.Add("@ClaveHash", SqlDbType.NVarChar, 256).Value = hash.HashBase64;
                    cmd.Parameters.Add("@ClaveSal", SqlDbType.NVarChar, 128).Value = hash.SalBase64;
                    cmd.Parameters.Add("@ClaveIteraciones", SqlDbType.Int).Value = hash.Iteraciones;
                    cmd.Parameters.Add("@ClaveAlgoritmo", SqlDbType.NVarChar, 40).Value = hash.Algoritmo;
                    cmd.Parameters.Add("@RequiereCambioClave", SqlDbType.Bit).Value = requiereCambioClave;
                    SqlParameter pNuevoId = cmd.Parameters.Add("@NuevoOperadorId", SqlDbType.BigInt);
                    pNuevoId.Direction = ParameterDirection.Output;

                    cmd.ExecuteNonQuery();
                    long nuevoId = pNuevoId.Value != null && pNuevoId.Value != DBNull.Value ? Convert.ToInt64(pNuevoId.Value) : 0L;
                    if (nuevoId <= 0)
                    {
                        throw new InvalidOperationException("No se pudo crear la cuenta del operador.");
                    }

                    return nuevoId;
                }
            }
            catch (SqlException ex) when (ex.Number == 50081 || ex.Number == 50078)
            {
                throw new AutorizacionException(ex.Message, PermisoOperacion.GestionarOperadores, admin.Rol, admin.Usuario);
            }
            catch (SqlException ex) when (ex.Number == 50082)
            {
                throw new InvalidOperationException("Ya existe un operador con el usuario '" + usuarioNormalizado + "'.", ex);
            }
            catch (SqlException ex) when (ex.Number == 50085)
            {
                throw new ArgumentException(ex.Message, ex);
            }
            catch (SqlException ex) when (ex.Number == 2812)
            {
                // Base sin migración 006: ruta legada 002 (denegada por SQL si rl_GymAppRuntime ya fue endurecido).
                return CrearLegado002(usuarioNormalizado, nombreCompleto, rol, hash, requiereCambioClave, creadoPorOperadorId, ahoraUtc, eventoAuditoria);
            }
        }

        private long CrearLegado002(
            string usuarioNormalizado,
            string nombreCompleto,
            string rol,
            ClaveHashResultado hash,
            bool requiereCambioClave,
            long? creadoPorOperadorId,
            DateTime ahoraUtc,
            EventoAuditoria eventoAuditoria)
        {
            using (SqlConnection conn = AbrirConexion())
            {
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
        /// Actualiza perfil, rol y estado de un operador bajo protección concurrente del último administrador activo
        /// (UPDLOCK, HOLDLOCK) y auditoría atómica. Con migración 006 invoca dbo.usp_Operador_ActualizarPerfil.
        /// </summary>
        public bool ActualizarPerfilConProteccionUltimoAdmin(
            long id,
            string nombreCompleto,
            string rol,
            bool activo,
            DateTime ahoraUtc,
            EventoAuditoria eventoAuditoria = null)
        {
            OperadorAutenticado admin = Autorizacion.Exigir(PermisoOperacion.GestionarOperadores, "Editar cuenta de operador");
            if (eventoAuditoria == null)
            {
                throw new ArgumentNullException(nameof(eventoAuditoria), "Editar operador exige evento de auditoría atómico.");
            }

            try
            {
                using (SqlConnection conn = AbrirConexion())
                using (SqlCommand cmd = new SqlCommand("dbo.usp_Operador_ActualizarPerfil", conn))
                {
                    cmd.CommandType = CommandType.StoredProcedure;
                    byte[] token = admin.TokenSesionServidor;
                    cmd.Parameters.Add("@TokenSesion", SqlDbType.VarBinary, 32).Value = (object)token ?? DBNull.Value;
                    cmd.Parameters.Add("@OperadorId", SqlDbType.BigInt).Value = id;
                    cmd.Parameters.Add("@NombreCompleto", SqlDbType.NVarChar, 120).Value = nombreCompleto;
                    cmd.Parameters.Add("@Rol", SqlDbType.NVarChar, 20).Value = rol;
                    cmd.Parameters.Add("@Activo", SqlDbType.Bit).Value = activo;
                    SqlParameter pAct = cmd.Parameters.Add("@Actualizado", SqlDbType.Bit);
                    pAct.Direction = ParameterDirection.Output;

                    cmd.ExecuteNonQuery();
                    return pAct.Value != null && pAct.Value != DBNull.Value && Convert.ToBoolean(pAct.Value);
                }
            }
            catch (SqlException ex) when (ex.Number == 50081 || ex.Number == 50078)
            {
                throw new AutorizacionException(ex.Message, PermisoOperacion.GestionarOperadores, admin.Rol, admin.Usuario);
            }
            catch (SqlException ex) when (ex.Number == 50083)
            {
                throw new InvalidOperationException("No se puede desactivar ni cambiar de rol al último administrador activo del sistema.", ex);
            }
            catch (SqlException ex) when (ex.Number == 50085)
            {
                throw new ArgumentException(ex.Message, ex);
            }
            catch (SqlException ex) when (ex.Number == 2812)
            {
                return ActualizarPerfilLegado002(id, nombreCompleto, rol, activo, ahoraUtc, eventoAuditoria);
            }
        }

        private bool ActualizarPerfilLegado002(
            long id,
            string nombreCompleto,
            string rol,
            bool activo,
            DateTime ahoraUtc,
            EventoAuditoria eventoAuditoria)
        {
            using (SqlConnection conn = AbrirConexion())
            {
                using (SqlTransaction tx = conn.BeginTransaction(IsolationLevel.Serializable))
                {
                    try
                    {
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
                actual = Autorizacion.Exigir(PermisoOperacion.GestionarOperadores, "Restablecer contraseña de operador");
            }

            if (eventoAuditoria == null)
            {
                throw new ArgumentNullException(nameof(eventoAuditoria), "Actualizar contraseña exige evento de auditoría atómico.");
            }

            try
            {
                using (SqlConnection conn = AbrirConexion())
                using (SqlCommand cmd = new SqlCommand("dbo.usp_Operador_RestablecerClave", conn))
                {
                    cmd.CommandType = CommandType.StoredProcedure;
                    byte[] token = actual.TokenSesionServidor;
                    cmd.Parameters.Add("@TokenSesion", SqlDbType.VarBinary, 32).Value = (object)token ?? DBNull.Value;
                    cmd.Parameters.Add("@OperadorId", SqlDbType.BigInt).Value = id;
                    cmd.Parameters.Add("@ClaveHash", SqlDbType.NVarChar, 256).Value = hash.HashBase64;
                    cmd.Parameters.Add("@ClaveSal", SqlDbType.NVarChar, 128).Value = hash.SalBase64;
                    cmd.Parameters.Add("@ClaveIteraciones", SqlDbType.Int).Value = hash.Iteraciones;
                    cmd.Parameters.Add("@ClaveAlgoritmo", SqlDbType.NVarChar, 40).Value = hash.Algoritmo;
                    cmd.Parameters.Add("@RequiereCambioClave", SqlDbType.Bit).Value = requiereCambioClave;
                    SqlParameter pAct = cmd.Parameters.Add("@Actualizado", SqlDbType.Bit);
                    pAct.Direction = ParameterDirection.Output;

                    cmd.ExecuteNonQuery();
                    return pAct.Value != null && pAct.Value != DBNull.Value && Convert.ToBoolean(pAct.Value);
                }
            }
            catch (SqlException ex) when (ex.Number == 50081 || ex.Number == 50078)
            {
                throw new AutorizacionException(ex.Message, PermisoOperacion.GestionarOperadores, actual.Rol, actual.Usuario);
            }
            catch (SqlException ex) when (ex.Number == 50085)
            {
                throw new ArgumentException(ex.Message, ex);
            }
            catch (SqlException ex) when (ex.Number == 2812)
            {
                return ActualizarClaveLegado002(id, hash, requiereCambioClave, ahoraUtc, eventoAuditoria);
            }
        }

        private bool ActualizarClaveLegado002(
            long id,
            ClaveHashResultado hash,
            bool requiereCambioClave,
            DateTime ahoraUtc,
            EventoAuditoria eventoAuditoria)
        {
            using (SqlConnection conn = AbrirConexion())
            {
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
        /// Cambia la contraseña del operador de la sesión activa verificando en servidor la prueba PBKDF2
        /// de la contraseña actual (sin exponer claveHash) y auditando en la misma transacción.
        /// </summary>
        internal bool CambiarClavePropiaServidor(
            byte[] tokenSesion,
            string claveHashActual,
            ClaveHashResultado nuevoHash,
            string rolActual,
            string usuarioActual)
        {
            try
            {
                using (SqlConnection conn = AbrirConexion())
                using (SqlCommand cmd = new SqlCommand("dbo.usp_Operador_CambiarClavePropia", conn))
                {
                    cmd.CommandType = CommandType.StoredProcedure;
                    cmd.Parameters.Add("@TokenSesion", SqlDbType.VarBinary, 32).Value = (object)tokenSesion ?? DBNull.Value;
                    cmd.Parameters.Add("@ClaveHashActual", SqlDbType.NVarChar, 256).Value = (object)claveHashActual ?? DBNull.Value;
                    cmd.Parameters.Add("@ClaveHashNueva", SqlDbType.NVarChar, 256).Value = nuevoHash.HashBase64;
                    cmd.Parameters.Add("@ClaveSalNueva", SqlDbType.NVarChar, 128).Value = nuevoHash.SalBase64;
                    cmd.Parameters.Add("@ClaveIteracionesNueva", SqlDbType.Int).Value = nuevoHash.Iteraciones;
                    cmd.Parameters.Add("@ClaveAlgoritmoNueva", SqlDbType.NVarChar, 40).Value = nuevoHash.Algoritmo;
                    SqlParameter pAct = cmd.Parameters.Add("@Actualizado", SqlDbType.Bit);
                    pAct.Direction = ParameterDirection.Output;

                    cmd.ExecuteNonQuery();
                    return pAct.Value != null && pAct.Value != DBNull.Value && Convert.ToBoolean(pAct.Value);
                }
            }
            catch (SqlException ex) when (ex.Number == 50084)
            {
                throw new AutorizacionException(ex.Message, PermisoOperacion.OperarAcceso, rolActual, usuarioActual);
            }
            catch (SqlException ex) when (ex.Number == 50080)
            {
                throw new InvalidOperationException("La contraseña actual no es correcta.", ex);
            }
            catch (SqlException ex) when (ex.Number == 50085)
            {
                throw new ArgumentException(ex.Message, ex);
            }
        }

        /// <summary>
        /// Abre la sesión de operador en el servidor (dbo.usp_SesionOperador_Abrir, migración 006) comparando
        /// el derivado PBKDF2 en servidor sin exponer claveHash. Devuelve null únicamente si falta la migración 006 (2812).
        /// </summary>
        internal ResultadoAperturaSesionServidor AbrirSesionServidorCompleta(string usuarioNormalizado, string claveHash)
        {
            using (SqlConnection conn = AbrirConexion())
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
                SqlParameter pNombre = cmd.Parameters.Add("@NombreCompleto", SqlDbType.NVarChar, 120);
                pNombre.Direction = ParameterDirection.Output;
                SqlParameter pReq = cmd.Parameters.Add("@RequiereCambioClave", SqlDbType.Bit);
                pReq.Direction = ParameterDirection.Output;

                try
                {
                    cmd.ExecuteNonQuery();
                }
                catch (SqlException ex) when (ex.Number == 2812)
                {
                    return null;
                }

                byte[] token = pToken.Value as byte[];
                if (token == null || pId.Value == null || pId.Value == DBNull.Value)
                {
                    return null;
                }

                return new ResultadoAperturaSesionServidor(
                    token,
                    Convert.ToInt64(pId.Value),
                    pRol.Value != null && pRol.Value != DBNull.Value ? Convert.ToString(pRol.Value) : string.Empty,
                    pNombre.Value != null && pNombre.Value != DBNull.Value ? Convert.ToString(pNombre.Value) : usuarioNormalizado,
                    pReq.Value != null && pReq.Value != DBNull.Value && Convert.ToBoolean(pReq.Value));
            }
        }

        internal byte[] AbrirSesionServidor(string usuarioNormalizado, string claveHash)
        {
            ResultadoAperturaSesionServidor res = AbrirSesionServidorCompleta(usuarioNormalizado, claveHash);
            return res != null ? res.TokenSesion : null;
        }

        /// <summary>Renueva en el servidor la expiración deslizante de 12 minutos (dbo.usp_SesionOperador_Renovar).</summary>
        internal bool RenovarSesionServidor(byte[] token)
        {
            if (token == null || token.Length != 32)
            {
                return false;
            }

            using (SqlConnection conn = AbrirConexion(TimeoutCortoSegundos))
            using (SqlCommand cmd = new SqlCommand("dbo.usp_SesionOperador_Renovar", conn))
            {
                cmd.CommandType = CommandType.StoredProcedure;
                cmd.CommandTimeout = TimeoutCortoSegundos;
                cmd.Parameters.Add("@TokenSesion", SqlDbType.VarBinary, 32).Value = token;
                SqlParameter pVigente = cmd.Parameters.Add("@Vigente", SqlDbType.Bit);
                pVigente.Direction = ParameterDirection.Output;
                SqlParameter pExpira = cmd.Parameters.Add("@ExpiraUtc", SqlDbType.DateTime2);
                pExpira.Direction = ParameterDirection.Output;

                try
                {
                    cmd.ExecuteNonQuery();
                    return pVigente.Value != null && pVigente.Value != DBNull.Value && Convert.ToBoolean(pVigente.Value);
                }
                catch (SqlException ex) when (ex.Number == 2812)
                {
                    return false;
                }
            }
        }

        /// <summary>
        /// Comprueba en el servidor si el token sigue vigente SIN deslizar ExpiraUtc ni UltimaActividadUtc
        /// (dbo.usp_SesionOperador_ConsultarVigencia, migración 008). Usado por ValidarSinRenovar / huella.
        /// </summary>
        internal bool ConsultarVigenciaSesionServidor(byte[] token)
        {
            if (token == null || token.Length != 32)
            {
                return false;
            }

            using (SqlConnection conn = AbrirConexion(TimeoutCortoSegundos))
            using (SqlCommand cmd = new SqlCommand("dbo.usp_SesionOperador_ConsultarVigencia", conn))
            {
                cmd.CommandType = CommandType.StoredProcedure;
                cmd.CommandTimeout = TimeoutCortoSegundos;
                cmd.Parameters.Add("@TokenSesion", SqlDbType.VarBinary, 32).Value = token;
                SqlParameter pVigente = cmd.Parameters.Add("@Vigente", SqlDbType.Bit);
                pVigente.Direction = ParameterDirection.Output;
                SqlParameter pExpira = cmd.Parameters.Add("@ExpiraUtc", SqlDbType.DateTime2);
                pExpira.Direction = ParameterDirection.Output;

                try
                {
                    cmd.ExecuteNonQuery();
                    return pVigente.Value != null && pVigente.Value != DBNull.Value && Convert.ToBoolean(pVigente.Value);
                }
                catch (SqlException ex) when (ex.Number == 2812)
                {
                    // Sin el procedimiento (falta la migración 008) no puede comprobarse la vigencia: falla cerrado (#69).
                    return false;
                }
            }
        }

        /// <summary>Cierra en el servidor la sesión del token con timeout corto (dbo.usp_SesionOperador_Cerrar).</summary>
        internal void CerrarSesionServidor(byte[] token)
        {
            if (token == null)
            {
                return;
            }

            using (SqlConnection conn = AbrirConexion(TimeoutCortoSegundos))
            using (SqlCommand cmd = new SqlCommand("dbo.usp_SesionOperador_Cerrar", conn))
            {
                cmd.CommandType = CommandType.StoredProcedure;
                cmd.CommandTimeout = TimeoutCortoSegundos;
                cmd.Parameters.Add("@TokenSesion", SqlDbType.VarBinary, 32).Value = token;
                cmd.ExecuteNonQuery();
            }
        }

        /// <summary>Cierra en el servidor una sesión pendiente mediante su SHA-256 (dbo.usp_SesionOperador_CerrarPorHash).</summary>
        internal void CerrarSesionServidorPorHash(byte[] tokenHash)
        {
            if (tokenHash == null || tokenHash.Length != 32)
            {
                return;
            }

            using (SqlConnection conn = AbrirConexion(TimeoutCortoSegundos))
            using (SqlCommand cmd = new SqlCommand("dbo.usp_SesionOperador_CerrarPorHash", conn))
            {
                cmd.CommandType = CommandType.StoredProcedure;
                cmd.CommandTimeout = TimeoutCortoSegundos;
                cmd.Parameters.Add("@TokenHash", SqlDbType.VarBinary, 32).Value = tokenHash;
                cmd.ExecuteNonQuery();
            }
        }

        public void RegistrarUltimoAcceso(
            long id,
            DateTime ahoraUtc,
            EventoAuditoria eventoAuditoria = null)
        {
            using (SqlConnection conn = AbrirConexion())
            {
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
