using System;
using System.Configuration;
using System.Data;
using System.Data.SqlClient;

namespace Gym_System.Core
{
    /// <summary>
    /// La huella del socio ya no es la que el operador confirmó reemplazar (otro puesto la registró, la reemplazó o la quitó
    /// mientras se capturaba). No se escribe nada: la interfaz debe volver a preguntar y guardar con <see cref="MarcaActual"/>.
    /// </summary>
    public sealed class HuellaCambioException : InvalidOperationException
    {
        /// <summary>Marca de la huella que tiene ahora el socio; null si no tiene.</summary>
        public string MarcaActual { get; }

        public HuellaCambioException(string marcaActual)
            : base("La huella de este socio cambió mientras capturabas. Confirma de nuevo antes de guardar.")
        {
            MarcaActual = marcaActual;
        }
    }

    /// <summary>La huella capturada ya pertenece a otro socio. No dice a quién: quien captura no necesita saberlo.</summary>
    public sealed class HuellaDuplicadaException : InvalidOperationException
    {
        public HuellaDuplicadaException()
            : base("Esta huella ya está registrada con otro socio y no se guardó. Usa otro dedo o pide que revisen el registro.")
        {
        }
    }

    /// <summary>
    /// Registra o reemplaza la huella de un socio existente (#81). La plantilla solo se escribe en dbo.Miembros.huella:
    /// nunca se copia a la auditoría ni a los mensajes de error.
    /// </summary>
    public sealed class HuellaMiembro_conexion
    {
        private readonly string connectionString;
        private readonly Action<SqlConnection> alAbrirConexion;

        public HuellaMiembro_conexion()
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
        /// Seam de pruebas: <paramref name="alAbrir"/> se ejecuta tras abrir la conexión
        /// (p. ej. EXECUTE AS USER para validar el rol de mínimos privilegios en LocalDB).
        /// </summary>
        internal HuellaMiembro_conexion(string customConnectionString, Action<SqlConnection> alAbrir = null)
        {
            if (string.IsNullOrWhiteSpace(customConnectionString))
            {
                throw new ArgumentException("La cadena de conexión no puede estar vacía.", nameof(customConnectionString));
            }

            ValidadorConexionSql.ExigirCifradoSiEsRed(customConnectionString);
            connectionString = customConnectionString;
            alAbrirConexion = alAbrir;
        }

        /// <summary>Seam de pruebas: se ejecuta tras leer y bloquear la huella actual, antes de escribir la nueva.</summary>
        internal Action TrasLeerHuellaActual { get; set; }

        /// <summary>
        /// Marca (SHA-256) de la huella que el socio tiene ahora, o null si no tiene. Identifica qué huella se confirma reemplazar
        /// sin sacar la plantilla del servidor.
        /// </summary>
        public string ObtenerMarca(long idMiembro)
        {
            Autorizacion.Exigir(PermisoOperacion.EditarSocio, "Consultar si el socio tiene huella");

            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                alAbrirConexion?.Invoke(conn);
                return LeerMarca(conn, null, idMiembro);
            }
        }

        /// <summary>
        /// Guarda la plantilla y su auditoría en la misma transacción. Devuelve true si reemplazó una huella anterior.
        /// Solo escribe si la huella del socio sigue siendo la de <paramref name="marcaConfirmada"/> (null = confirmó que no tenía;
        /// si no, <see cref="HuellaCambioException"/>) y si ninguna otra cambió desde <paramref name="versionComparada"/>, la versión
        /// contra la que se comprobó que no está repetida (si no, <see cref="HuellasCambiaronException"/>).
        /// </summary>
        public bool Guardar(long idMiembro, string plantillaXml, string marcaConfirmada, long versionComparada)
        {
            const PermisoOperacion permiso = PermisoOperacion.EditarSocio;

            OperadorAutenticado operador = Autorizacion.Exigir(permiso, "Registrar huella de socio");
            long generacionSesion = SesionOperador.ObtenerGeneracionSiCoincide(operador);

            if (idMiembro <= 0)
            {
                throw new ArgumentException("El identificador del socio no es válido.", nameof(idMiembro));
            }

            if (string.IsNullOrWhiteSpace(plantillaXml))
            {
                throw new ArgumentException("Falta la huella capturada.", nameof(plantillaXml));
            }

            bool reemplaza;
            using (SqlConnection conn = new SqlConnection(connectionString))
            {
                conn.Open();
                alAbrirConexion?.Invoke(conn);

                using (SqlTransaction transaccion = conn.BeginTransaction())
                {
                    Action revertirSeguro = () => { try { transaccion.Rollback(); } catch { } };
                    try
                    {
                        // La sesión se revalida antes de bloquear dbo.Miembros (orden canónico de bloqueos).
                        Autorizacion.ExigirSesionContinuaVigente(operador, generacionSesion, permiso, revertirSeguro);
                        Autorizacion.VerificarSesionServidorEnTransaccion(
                            conn,
                            transaccion,
                            operador,
                            permiso,
                            generacionSesion,
                            renovarEnServidor: true,
                            alRevertirAntesDeCerrar: revertirSeguro);

                        string marcaActual = LeerMarca(conn, transaccion, idMiembro);
                        if (!string.Equals(marcaActual, marcaConfirmada, StringComparison.Ordinal))
                        {
                            throw new HuellaCambioException(marcaActual);
                        }

                        reemplaza = marcaActual != null;
                        TrasLeerHuellaActual?.Invoke();

                        using (SqlCommand cmd = new SqlCommand("UPDATE dbo.Miembros SET huella = @huella WHERE id = @id;", conn, transaccion))
                        {
                            cmd.Parameters.Add("@id", SqlDbType.BigInt).Value = idMiembro;
                            cmd.Parameters.Add("@huella", SqlDbType.NVarChar, -1).Value = plantillaXml;
                            cmd.ExecuteNonQuery();
                        }

                        Miembro_Conexion.ExigirVersionHuellas(conn, transaccion, versionComparada);

                        EventoAuditoria evento = Auditoria.ConstruirEvento(
                            CategoriaAuditoria.Socio,
                            reemplaza ? OperacionAuditoria.SocioReemplazarHuella : OperacionAuditoria.SocioRegistrarHuella,
                            entidad: "Miembro",
                            entidadId: idMiembro,
                            motivo: null,
                            detalle: "SocioId=" + idMiembro,
                            resultado: ResultadoAuditoria.Exitoso,
                            operadorExplicito: operador);

                        Auditoria.RegistrarEnTransaccion(conn, transaccion, evento);
                        Autorizacion.ConfirmarConSesionContinuaVigente(
                            operador,
                            generacionSesion,
                            permiso,
                            () => transaccion.Commit(),
                            revertirSeguro);
                    }
                    catch
                    {
                        revertirSeguro();
                        throw;
                    }
                }
            }

            NotificadorCambioMiembro.Notificar();
            return reemplaza;
        }

        // UPDLOCK al guardar: dos puestos no pueden dar por buena a la vez la misma huella anterior.
        private static string LeerMarca(SqlConnection conn, SqlTransaction transaccion, long idMiembro)
        {
            string query = @"
                SELECT CASE WHEN huella IS NULL OR LEN(huella) = 0 THEN '' ELSE CONVERT(CHAR(64), HASHBYTES('SHA2_256', huella), 2) END
                FROM dbo.Miembros" + (transaccion != null ? " WITH (UPDLOCK, ROWLOCK)" : string.Empty) + @"
                WHERE id = @id;";

            using (SqlCommand cmd = new SqlCommand(query, conn, transaccion))
            {
                cmd.Parameters.Add("@id", SqlDbType.BigInt).Value = idMiembro;
                object valor = cmd.ExecuteScalar();
                if (valor == null || valor == DBNull.Value)
                {
                    throw new InvalidOperationException("El socio ya no existe. Actualiza la lista de miembros.");
                }

                string marca = ((string)valor).Trim();
                return marca.Length == 0 ? null : marca;
            }
        }
    }
}
