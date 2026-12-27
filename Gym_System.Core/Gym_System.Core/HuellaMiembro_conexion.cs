using System;
using System.Configuration;
using System.Data;
using System.Data.SqlClient;

namespace Gym_System.Core
{
    /// <summary>
    /// La huella del socio ya no es la que el operador confirmó reemplazar o quitar (otro puesto la registró, la reemplazó o la
    /// quitó entretanto). No se escribe nada: la interfaz debe volver a preguntar y repetir con <see cref="MarcaActual"/>.
    /// </summary>
    public sealed class HuellaCambioException : InvalidOperationException
    {
        /// <summary>Marca de la huella que tiene ahora el socio; null si no tiene.</summary>
        public string MarcaActual { get; }

        public HuellaCambioException(string marcaActual)
            : base("La huella de este socio cambió en otro puesto. Confirma de nuevo antes de continuar.")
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
    /// Registra, reemplaza o quita la huella de un socio existente (#81, #11). La plantilla solo se escribe en dbo.Miembros.huella:
    /// nunca se copia a la auditoría ni a los mensajes de error.
    /// </summary>
    public sealed class HuellaMiembro_conexion
    {
        private const PermisoOperacion Permiso = PermisoOperacion.EditarSocio;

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

        /// <summary>Seam de pruebas: se ejecuta tras leer y bloquear la huella actual, antes de escribir.</summary>
        internal Action TrasLeerHuellaActual { get; set; }

        /// <summary>
        /// Marca (SHA-256) de la huella que el socio tiene ahora, o null si no tiene. Identifica qué huella se confirma reemplazar o quitar
        /// sin sacar la plantilla del servidor.
        /// </summary>
        public string ObtenerMarca(long idMiembro)
        {
            Autorizacion.Exigir(Permiso, "Consultar si el socio tiene huella");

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
        /// <param name="sesionEsperada">Sesión en la que el operador pidió guardarla: si ya es otra, no se guarda (#132).</param>
        public bool Guardar(long idMiembro, string plantillaXml, string marcaConfirmada, long versionComparada, long? sesionEsperada = null)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(Permiso, "Registrar huella de socio", sesionEsperada);

            if (string.IsNullOrWhiteSpace(plantillaXml))
            {
                throw new ArgumentException("Falta la huella capturada.", nameof(plantillaXml));
            }

            return Escribir(operador, idMiembro, plantillaXml, marcaConfirmada, versionComparada);
        }

        /// <summary>
        /// Quita solo la huella: el socio, sus pagos, su vigencia y sus entradas no cambian. Igual que al guardar, solo escribe si la
        /// huella sigue siendo la de <paramref name="marcaConfirmada"/> (si no, <see cref="HuellaCambioException"/>) y la audita en la
        /// misma transacción. Exige además que cambie dbo.VersionHuellas: es lo que hace que los demás puestos dejen de admitirla.
        /// </summary>
        /// <param name="sesionEsperada">Sesión en la que el operador confirmó quitarla: si ya es otra, no se quita (#132).</param>
        public void Quitar(long idMiembro, string marcaConfirmada, long? sesionEsperada = null)
        {
            OperadorAutenticado operador = Autorizacion.Exigir(Permiso, "Quitar huella de socio", sesionEsperada);

            if (string.IsNullOrWhiteSpace(marcaConfirmada))
            {
                throw new ArgumentException("Falta indicar qué huella se confirmó quitar.", nameof(marcaConfirmada));
            }

            Escribir(operador, idMiembro, null, marcaConfirmada, null);
        }

        // plantillaXml null = quitar. Devuelve true si el socio ya tenía huella.
        private bool Escribir(OperadorAutenticado operador, long idMiembro, string plantillaXml, string marcaConfirmada, long? versionComparada)
        {
            long generacionSesion = SesionOperador.ObtenerGeneracionSiCoincide(operador);

            if (idMiembro <= 0)
            {
                throw new ArgumentException("El identificador del socio no es válido.", nameof(idMiembro));
            }

            bool tenia;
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
                        Autorizacion.ExigirSesionContinuaVigente(operador, generacionSesion, Permiso, revertirSeguro);
                        Autorizacion.VerificarSesionServidorEnTransaccion(
                            conn,
                            transaccion,
                            operador,
                            Permiso,
                            generacionSesion,
                            renovarEnServidor: true,
                            alRevertirAntesDeCerrar: revertirSeguro);

                        string marcaActual = LeerMarca(conn, transaccion, idMiembro);
                        if (!string.Equals(marcaActual, marcaConfirmada, StringComparison.Ordinal))
                        {
                            throw new HuellaCambioException(marcaActual);
                        }

                        tenia = marcaActual != null;
                        // Al quitar, la versión queda reservada hasta el final: si cambia, la cambió este borrado y no otro puesto.
                        // Mismo orden que al guardar (socio y después versión). La reserva no detiene a los lectores; el UPDATE sí, igual
                        // que al guardar: desde que el trigger cambia la versión esperan hasta el COMMIT, así que ahí solo va la auditoría.
                        long? versionAntes = plantillaXml == null ? LeerVersionHuellas(conn, transaccion) : null;
                        TrasLeerHuellaActual?.Invoke();

                        using (SqlCommand cmd = new SqlCommand("UPDATE dbo.Miembros SET huella = @huella WHERE id = @id;", conn, transaccion))
                        {
                            cmd.Parameters.Add("@id", SqlDbType.BigInt).Value = idMiembro;
                            cmd.Parameters.Add("@huella", SqlDbType.NVarChar, -1).Value = (object)plantillaXml ?? DBNull.Value;
                            cmd.ExecuteNonQuery();
                        }

                        if (versionComparada.HasValue)
                        {
                            Miembro_Conexion.ExigirVersionHuellas(conn, transaccion, versionComparada.Value);
                        }
                        else
                        {
                            long? versionDespues = LeerVersionHuellas(conn, transaccion);
                            if (!versionDespues.HasValue || versionDespues == versionAntes)
                            {
                                throw new EsquemaIncompletoException(
                                    "011_version_huellas.sql",
                                    "No se quitó la huella: la migración 011_version_huellas.sql falta o está incompleta y los demás puestos podrían seguir admitiéndola. Vuelve a aplicarla.");
                            }
                        }

                        EventoAuditoria evento = Auditoria.ConstruirEvento(
                            CategoriaAuditoria.Socio,
                            plantillaXml == null
                                ? OperacionAuditoria.SocioQuitarHuella
                                : tenia ? OperacionAuditoria.SocioReemplazarHuella : OperacionAuditoria.SocioRegistrarHuella,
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
                            Permiso,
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
            return tenia;
        }

        // null si falta la tabla o su fila.
        private static long? LeerVersionHuellas(SqlConnection conn, SqlTransaction transaccion)
        {
            const string query = "IF OBJECT_ID(N'dbo.VersionHuellas', N'U') IS NOT NULL SELECT Version FROM dbo.VersionHuellas WITH (UPDLOCK, ROWLOCK) WHERE id = 1;";
            using (SqlCommand cmd = new SqlCommand(query, conn, transaccion))
            {
                object valor = cmd.ExecuteScalar();
                return valor == null || valor == DBNull.Value ? (long?)null : Convert.ToInt64(valor);
            }
        }

        // UPDLOCK al escribir: dos puestos no pueden dar por buena a la vez la misma huella anterior.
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
