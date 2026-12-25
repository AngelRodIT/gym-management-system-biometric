using System;
using System.Collections.Generic;
using System.Configuration;
using System.Data;
using System.Data.SqlClient;
using System.Globalization;
using System.Linq;

namespace Gym_System.Core
{
    /// <summary>Socio con la membresía vencida desde hace más del plazo configurado.</summary>
    public sealed class SocioParaLimpieza
    {
        public long Id { get; set; }
        public string Nombre { get; set; }
        public string Plan { get; set; }
        public DateTime VencioEl { get; set; }
        public int MesesVencido { get; set; }
        public DateTime? UltimoPago { get; set; }
        /// <summary>Tiene pagos antiguos que no guardaron su nombre: al borrarlo quedarían sin titular.</summary>
        public bool PagosSinNombre { get; set; }
    }

    public sealed class ResultadoLimpieza
    {
        public int Borrados { get; set; }
        /// <summary>Elegidos que ya no cumplían la regla al borrar (renovaron, se dieron de baja en otro puesto o cambió el plazo).</summary>
        public int Omitidos { get; set; }
        public string ArchivoRespaldo { get; set; }
    }

    /// <summary>
    /// Limpieza de socios vencidos: propone, respalda y borra solo a los que el administrador confirma. Nunca se ejecuta sola.
    /// Sus pagos, entradas y excepciones se conservan sin vínculo (ON DELETE SET NULL) y con el nombre que guardaron.
    /// </summary>
    public sealed class LimpiezaSocios
    {
        public const int MesesMinimo = 3;
        public const int MesesMaximo = 12;
        public const int MesesPorDefecto = 12;

        private const string Migracion = "013_configuracion_limpieza.sql";

        // El plazo y la fecha salen siempre del servidor: la lista mostrada y el borrado aplican la misma regla.
        // Quien nunca tuvo membresía (fechaFin NULL) no está vencido y no entra.
        private const string Corte = @"
            DECLARE @Meses INT = (SELECT TRY_CONVERT(INT, Valor) FROM dbo.ConfiguracionGimnasio WHERE Clave = N'LimpiezaMesesVencido');
            IF @Meses IS NULL OR @Meses NOT BETWEEN 3 AND 12 SET @Meses = 12;
            DECLARE @Hoy DATETIME = CONVERT(DATE, SYSDATETIME());
            DECLARE @Corte DATETIME = DATEADD(MONTH, -@Meses, @Hoy);";

        private const string PagosSinNombre =
            "EXISTS (SELECT 1 FROM dbo.Pagos p WHERE p.IdMiembro = m.id AND NULLIF(LTRIM(RTRIM(p.NombreSocioHistorico)), N'') IS NULL)";

        private readonly string connectionString;
        private readonly Action<SqlConnection> alAbrirConexion;

        public LimpiezaSocios()
        {
            ConnectionStringSettings settings = ConfigurationManager.ConnectionStrings["GymDbConnection"];
            if (settings == null || string.IsNullOrWhiteSpace(settings.ConnectionString))
            {
                throw new InvalidOperationException("No se encontró la cadena de conexión 'GymDbConnection' en la configuración.");
            }

            ValidadorConexionSql.ExigirCifradoSiEsRed(settings.ConnectionString);
            connectionString = settings.ConnectionString;
        }

        /// <summary>Seam de pruebas: <paramref name="alAbrir"/> se ejecuta tras abrir la conexión (p. ej. EXECUTE AS USER).</summary>
        internal LimpiezaSocios(string customConnectionString, Action<SqlConnection> alAbrir = null)
        {
            ValidadorConexionSql.ExigirCifradoSiEsRed(customConnectionString);
            connectionString = customConnectionString;
            alAbrirConexion = alAbrir;
        }

        private SqlConnection Abrir()
        {
            SqlConnection conn = new SqlConnection(connectionString);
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

        public int ObtenerMeses()
        {
            Autorizacion.Exigir(PermisoOperacion.ConfigurarSistema, "Consultar la configuración");
            using (SqlConnection conn = Abrir())
            using (SqlCommand cmd = new SqlCommand(Corte + " SELECT @Meses;", conn))
            {
                return Convert.ToInt32(cmd.ExecuteScalar(), CultureInfo.InvariantCulture);
            }
        }

        public void FijarMeses(int meses)
        {
            const PermisoOperacion permiso = PermisoOperacion.ConfigurarSistema;
            OperadorAutenticado operador = Autorizacion.Exigir(permiso, "Cambiar el plazo de limpieza de socios");
            if (meses < MesesMinimo || meses > MesesMaximo)
            {
                throw new ArgumentOutOfRangeException(nameof(meses), "El plazo de limpieza debe estar entre 3 y 12 meses.");
            }

            using (SqlConnection conn = Abrir())
            using (SqlCommand cmd = new SqlCommand("dbo.usp_Configuracion_FijarMesesLimpieza", conn))
            {
                cmd.CommandType = CommandType.StoredProcedure;
                cmd.Parameters.Add("@Meses", SqlDbType.Int).Value = meses;
                EjecutarProcedimiento(cmd, operador, permiso);
            }
        }

        /// <summary>Cuántos socios cumplen la regla. No cuenta como actividad del operador: alimenta el aviso del menú.</summary>
        public int ContarPropuestos()
        {
            Autorizacion.ValidarSinRenovar(PermisoOperacion.EliminarSocio, "Contar socios para limpieza");
            using (SqlConnection conn = Abrir())
            using (SqlCommand cmd = new SqlCommand(
                Corte + " SELECT COUNT(*) FROM dbo.Miembros m WHERE m.fechaFin < @Corte AND NOT " + PagosSinNombre + ";", conn))
            {
                return Convert.ToInt32(cmd.ExecuteScalar(), CultureInfo.InvariantCulture);
            }
        }

        public List<SocioParaLimpieza> ObtenerPropuestos()
        {
            Autorizacion.Exigir(PermisoOperacion.EliminarSocio, "Consultar socios para limpieza");

            const string query = Corte + @"
                SELECT m.id, m.nombre, me.nombre AS plan_, m.fechaFin,
                       DATEDIFF(MONTH, m.fechaFin, @Hoy) - CASE WHEN DATEADD(MONTH, DATEDIFF(MONTH, m.fechaFin, @Hoy), m.fechaFin) > @Hoy THEN 1 ELSE 0 END AS meses,
                       (SELECT MAX(p.Fecha) FROM dbo.Pagos p WHERE p.IdMiembro = m.id) AS ultimoPago,
                       CASE WHEN " + PagosSinNombre + @" THEN 1 ELSE 0 END AS sinNombre
                FROM dbo.Miembros m
                LEFT JOIN dbo.Membresias me ON me.id = m.idMembresia
                WHERE m.fechaFin < @Corte
                ORDER BY m.fechaFin, m.id;";

            List<SocioParaLimpieza> lista = new List<SocioParaLimpieza>();
            using (SqlConnection conn = Abrir())
            using (SqlCommand cmd = new SqlCommand(query, conn))
            using (SqlDataReader reader = cmd.ExecuteReader())
            {
                while (reader.Read())
                {
                    lista.Add(new SocioParaLimpieza
                    {
                        Id = reader.GetInt64(0),
                        Nombre = reader.GetString(1),
                        Plan = reader.IsDBNull(2) ? "Sin plan" : reader.GetString(2),
                        VencioEl = reader.GetDateTime(3),
                        MesesVencido = reader.GetInt32(4),
                        UltimoPago = reader.IsDBNull(5) ? (DateTime?)null : reader.GetDateTime(5),
                        PagosSinNombre = reader.GetInt32(6) == 1
                    });
                }
            }

            return lista;
        }

        /// <summary>
        /// Respalda la base y después borra a los elegidos que sigan cumpliendo la regla. Si el respaldo falla no se borra a nadie; si
        /// falla el borrado o su auditoría, se revierte completo.
        /// </summary>
        public ResultadoLimpieza Ejecutar(IEnumerable<long> elegidos)
        {
            const PermisoOperacion permiso = PermisoOperacion.EliminarSocio;
            OperadorAutenticado operador = Autorizacion.Exigir(permiso, "Limpieza de socios vencidos");
            long generacionSesion = SesionOperador.ObtenerGeneracionSiCoincide(operador);

            long[] ids = (elegidos ?? Enumerable.Empty<long>()).Where(id => id > 0).Distinct().ToArray();
            if (ids.Length == 0)
            {
                throw new ArgumentException("Elige al menos un socio.", nameof(elegidos));
            }

            ResultadoLimpieza resultado = new ResultadoLimpieza { ArchivoRespaldo = Respaldar(operador, permiso) };
            List<long> borrados = new List<long>();

            using (SqlConnection conn = Abrir())
            using (SqlTransaction transaccion = conn.BeginTransaction())
            {
                Action revertirSeguro = () => { try { transaccion.Rollback(); } catch { } };
                try
                {
                    Autorizacion.ExigirSesionContinuaVigente(operador, generacionSesion, permiso, revertirSeguro);
                    Autorizacion.VerificarSesionServidorEnTransaccion(
                        conn, transaccion, operador, permiso, generacionSesion, renovarEnServidor: true, alRevertirAntesDeCerrar: revertirSeguro);

                    // La regla se vuelve a comprobar aquí: quien haya renovado desde que se mostró la lista no se borra.
                    const string borrar = Corte + @"
                        DECLARE @Borrados TABLE (id BIGINT NOT NULL PRIMARY KEY);
                        DELETE m
                        OUTPUT deleted.id INTO @Borrados (id)
                        FROM dbo.Miembros m
                        WHERE m.id IN (SELECT TRY_CONVERT(BIGINT, value) FROM STRING_SPLIT(@Ids, N','))
                          AND m.fechaFin < @Corte
                          AND NOT " + PagosSinNombre + @";
                        SELECT id FROM @Borrados ORDER BY id;";
                    using (SqlCommand cmd = new SqlCommand(borrar, conn, transaccion))
                    {
                        cmd.Parameters.Add("@Ids", SqlDbType.NVarChar, -1).Value =
                            string.Join(",", ids.Select(id => id.ToString(CultureInfo.InvariantCulture)));
                        using (SqlDataReader reader = cmd.ExecuteReader())
                        {
                            while (reader.Read())
                            {
                                borrados.Add(reader.GetInt64(0));
                            }
                        }
                    }

                    foreach (long id in borrados)
                    {
                        Auditoria.RegistrarEnTransaccion(conn, transaccion, Auditoria.ConstruirEvento(
                            CategoriaAuditoria.Socio,
                            OperacionAuditoria.SocioEliminar,
                            entidad: "Miembro",
                            entidadId: id,
                            motivo: "Limpieza de socios vencidos",
                            detalle: "SocioId=" + id.ToString(CultureInfo.InvariantCulture) + "; Operacion=Limpieza",
                            operadorExplicito: operador));
                    }

                    Auditoria.RegistrarEnTransaccion(conn, transaccion, Auditoria.ConstruirEvento(
                        CategoriaAuditoria.Socio,
                        OperacionAuditoria.SocioLimpieza,
                        entidad: "Miembro",
                        detalle: string.Format(
                            CultureInfo.InvariantCulture,
                            "Elegidos={0}; Borrados={1}; Respaldo={2}",
                            ids.Length,
                            borrados.Count,
                            System.IO.Path.GetFileName(resultado.ArchivoRespaldo)),
                        operadorExplicito: operador));

                    Autorizacion.ConfirmarConSesionContinuaVigente(
                        operador, generacionSesion, permiso, () => transaccion.Commit(), revertirSeguro);
                }
                catch
                {
                    revertirSeguro();
                    throw;
                }
            }

            resultado.Borrados = borrados.Count;
            resultado.Omitidos = ids.Length - borrados.Count;
            if (borrados.Count > 0)
            {
                NotificadorCambioMiembro.Notificar();
            }

            return resultado;
        }

        private string Respaldar(OperadorAutenticado operador, PermisoOperacion permiso)
        {
            using (SqlConnection conn = Abrir())
            using (SqlCommand cmd = new SqlCommand("dbo.usp_Limpieza_Respaldar", conn))
            {
                cmd.CommandType = CommandType.StoredProcedure;
                cmd.CommandTimeout = 600;
                SqlParameter archivo = cmd.Parameters.Add("@Archivo", SqlDbType.NVarChar, 400);
                archivo.Direction = ParameterDirection.Output;
                EjecutarProcedimiento(cmd, operador, permiso);

                string ruta = archivo.Value as string;
                if (string.IsNullOrWhiteSpace(ruta))
                {
                    throw new InvalidOperationException("No se pudo confirmar el respaldo previo. No se borró a nadie.");
                }

                return ruta;
            }
        }

        private static void EjecutarProcedimiento(SqlCommand cmd, OperadorAutenticado operador, PermisoOperacion permiso)
        {
            try
            {
                Autorizacion.EjecutarConTokenSesion(cmd, operador, permiso, SesionOperador.ObtenerGeneracionSiCoincide(operador));
            }
            catch (SqlException ex) when (ex.Number == 2812)
            {
                throw new EsquemaIncompletoException(
                    Migracion,
                    "Falta la migración " + Migracion + " en la base de datos. No se cambió nada.");
            }
        }
    }
}
