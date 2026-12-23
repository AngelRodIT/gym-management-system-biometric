using System;
using System.Configuration;
using System.Data;
using System.Data.SqlClient;

namespace Gym_System.Core
{
    /// <summary>
    /// El socio ya tiene una huella y quien guarda no confirmó el reemplazo (por ejemplo, la registró otro puesto
    /// mientras se capturaba). No se escribe nada: la interfaz debe pedir confirmación y volver a guardar.
    /// </summary>
    public sealed class HuellaYaRegistradaException : InvalidOperationException
    {
        public HuellaYaRegistradaException()
            : base("Este socio ya tiene una huella registrada. Confirma el reemplazo para guardar la nueva.")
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

        /// <summary>
        /// Guarda la plantilla y su auditoría en la misma transacción. Devuelve true si reemplazó una huella anterior.
        /// Si el socio ya tiene huella y <paramref name="reemplazoConfirmado"/> es false, lanza
        /// <see cref="HuellaYaRegistradaException"/> sin escribir.
        /// </summary>
        public bool Guardar(long idMiembro, string plantillaXml, bool reemplazoConfirmado)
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

                        reemplaza = TieneHuellaConBloqueo(conn, transaccion, idMiembro);
                        if (reemplaza && !reemplazoConfirmado)
                        {
                            throw new HuellaYaRegistradaException();
                        }

                        using (SqlCommand cmd = new SqlCommand("UPDATE dbo.Miembros SET huella = @huella WHERE id = @id;", conn, transaccion))
                        {
                            cmd.Parameters.Add("@id", SqlDbType.BigInt).Value = idMiembro;
                            cmd.Parameters.Add("@huella", SqlDbType.NVarChar, -1).Value = plantillaXml;
                            cmd.ExecuteNonQuery();
                        }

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

        // UPDLOCK: dos puestos que registran a la vez no pueden pasar ambos la comprobación de «sin huella».
        private static bool TieneHuellaConBloqueo(SqlConnection conn, SqlTransaction transaccion, long idMiembro)
        {
            const string query = @"
                SELECT CASE WHEN huella IS NULL OR LEN(huella) = 0 THEN 0 ELSE 1 END
                FROM dbo.Miembros WITH (UPDLOCK, ROWLOCK)
                WHERE id = @id;";

            using (SqlCommand cmd = new SqlCommand(query, conn, transaccion))
            {
                cmd.Parameters.Add("@id", SqlDbType.BigInt).Value = idMiembro;
                object valor = cmd.ExecuteScalar();
                if (valor == null || valor == DBNull.Value)
                {
                    throw new InvalidOperationException("El socio ya no existe. Actualiza la lista de miembros.");
                }

                return Convert.ToInt32(valor) == 1;
            }
        }
    }
}
