using System;
using System.Collections.Generic;
using System.Configuration;
using System.Data;
using System.Data.SqlClient;
using System.Globalization;
using System.Linq;

namespace Gym_System.Core
{
    /// <summary>Motivo por el que un socio no se puede borrar, ni en la limpieza ni con «Eliminar» en Miembros.</summary>
    public enum ImpedimentoLimpieza
    {
        Ninguno = 0,
        /// <summary>Tiene pagos o excepciones de acceso que no guardaron su nombre: al borrarlo quedarían sin titular.</summary>
        SinNombreGuardado = 1,
        /// <summary>Tiene un cobro reciente iniciado y sin resolver: al borrarlo ya no podría completarse.</summary>
        CobroPendiente = 2
    }

    /// <summary>«Eliminar» no borró al socio porque se perdería el rastro de un cobro o de un acceso. El mensaje explica el motivo.</summary>
    public sealed class SocioNoEliminableException : InvalidOperationException
    {
        public ImpedimentoLimpieza Impedimento { get; }

        public SocioNoEliminableException(ImpedimentoLimpieza impedimento)
            : base(Explicar(impedimento))
        {
            Impedimento = impedimento;
        }

        private static string Explicar(ImpedimentoLimpieza impedimento)
        {
            if (impedimento == ImpedimentoLimpieza.CobroPendiente)
            {
                return "No se eliminó al socio: tiene un cobro iniciado y sin resolver, que ya no podría completarse.\n\n" +
                    "En el puesto donde se inició, abre la ventana de cobro del socio y usa «Verificar estado del cobro» o «Anular cobro pendiente». " +
                    "Si el puesto está verificando el cobro, espera a que termine. Si los botones no aparecen o siguen deshabilitados, ya no lo recuerda: deja de impedirlo " + LimpiezaSocios.DiasCobroPendiente.ToString(CultureInfo.InvariantCulture) +
                    " días después de iniciarse.";
            }

            return "No se eliminó al socio: tiene pagos o excepciones de acceso antiguos que no guardaron su nombre y quedarían sin titular.";
        }
    }

    /// <summary>Socio con la membresía vencida desde hace más del plazo configurado.</summary>
    public sealed class SocioParaLimpieza
    {
        public long Id { get; set; }
        public string Nombre { get; set; }
        public string Plan { get; set; }
        public DateTime VencioEl { get; set; }
        public int MesesVencido { get; set; }
        public DateTime? UltimoPago { get; set; }
        public ImpedimentoLimpieza Impedimento { get; set; }
    }

    public sealed class ResultadoLimpieza
    {
        public int Borrados { get; set; }
        /// <summary>Todos los elegidos que no se borraron: los dos grupos siguientes y los que ya no cumplían la regla (p. ej. renovaron).</summary>
        public int Omitidos { get; set; }
        /// <summary>Sus datos, su huella o su historial cambiaron después de empezar el respaldo, que podría no tener la última versión.</summary>
        public int Cambiados { get; set; }
        public int ConCobroPendiente { get; set; }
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

        /// <summary>
        /// Días que un cobro iniciado y sin resolver impide borrar al socio. La referencia pendiente solo vive en la memoria del programa
        /// que la inició: pasado este plazo se considera abandonada y deja de bloquear.
        /// </summary>
        public const int DiasCobroPendiente = 30;

        private const string Migracion = "013_configuracion_limpieza.sql";

        // El plazo y la fecha salen siempre del servidor: la lista mostrada y el borrado aplican la misma regla.
        // Quien nunca tuvo membresía (fechaFin NULL) no está vencido y no entra.
        // HOLDLOCK: dentro de la transacción de borrado nadie puede cambiar el plazo hasta que termine.
        private const string Corte = @"
            DECLARE @Meses INT = (SELECT TRY_CONVERT(INT, Valor) FROM dbo.ConfiguracionGimnasio WITH (HOLDLOCK) WHERE Clave = N'LimpiezaMesesVencido');
            IF @Meses IS NULL OR @Meses NOT BETWEEN 3 AND 12 SET @Meses = 12;
            DECLARE @Hoy DATETIME = CONVERT(DATE, SYSDATETIME());
            DECLARE @Corte DATETIME = DATEADD(MONTH, -@Meses, @Hoy);";

        private const string SinNombreGuardado = @"
            (EXISTS (SELECT 1 FROM dbo.Pagos p WHERE p.IdMiembro = m.id AND NULLIF(LTRIM(RTRIM(p.NombreSocioHistorico)), N'') IS NULL)
             OR EXISTS (SELECT 1 FROM dbo.ExcepcionesAcceso x WHERE x.miembroId = m.id AND NULLIF(LTRIM(RTRIM(x.socioReferencia)), N'') IS NULL))";

        // Se ejecuta con los socios ya bloqueados y lo más tarde posible: detiene a recepción hasta el COMMIT.
        // El UPDLOCK del socio no detiene la clave foránea de una excepción nueva, y una versión anterior de la aplicación puede registrarla
        // sin nombre entre la comprobación y el borrado. Se bloquea la tabla y no la fila del socio con XLOCK: la excepción ya insertada
        // esperaría al socio y el borrado, que recorre la tabla para quitar el vínculo, esperaría a la excepción (interbloqueo). Así quien
        // registra espera antes de escribir nada.
        private const string BloquearExcepciones = @"
                DECLARE @Excepcion BIGINT;
                SELECT TOP (1) @Excepcion = id FROM dbo.ExcepcionesAcceso WITH (TABLOCKX, HOLDLOCK);";

        // Referencia emitida (migración 007) que no terminó en pago ni en anulación.
        private static readonly string CobroPendiente = @"
            EXISTS (SELECT 1 FROM dbo.ReferenciasCobroEmitidas r
                    WHERE r.IdMiembro = m.id
                      AND r.FechaEmisionUtc >= DATEADD(DAY, -" + DiasCobroPendiente.ToString(CultureInfo.InvariantCulture) + @", SYSUTCDATETIME())
                      AND NOT EXISTS (SELECT 1 FROM dbo.Pagos p WHERE p.ReferenciaOperacion = r.ReferenciaOperacion)
                      AND NOT EXISTS (SELECT 1 FROM dbo.ReferenciasCobroAnuladas a WHERE a.ReferenciaOperacion = r.ReferenciaOperacion))";

        // Valores de ImpedimentoLimpieza.
        private static readonly string Impedimento = "CASE WHEN " + SinNombreGuardado + " THEN 1 WHEN " + CobroPendiente + " THEN 2 ELSE 0 END";

        // Elegidos como tabla. XML y no STRING_SPLIT, que exige nivel de compatibilidad 130 y una base restaurada puede tener menos.
        private const string Elegidos = @"
            DECLARE @Elegidos TABLE (id BIGINT NOT NULL PRIMARY KEY);
            INSERT INTO @Elegidos (id) SELECT x.n.value('.', 'BIGINT') FROM @Ids.nodes('/i') AS x(n);";

        // Bloqueo de aplicación: SQL Server lo guarda por base y basta con pertenecer a public. Es de la sesión y no de una transacción: no
        // bloquea ninguna tabla durante el respaldo, y «Eliminar», que no lo pide, sigue disponible.
        private const string RecursoLimpieza = "SistemaGimnasio.LimpiezaSocios";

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
            return Abrir(connectionString);
        }

        private SqlConnection Abrir(string cadena)
        {
            SqlConnection conn = new SqlConnection(cadena);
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
                EjecutarProcedimiento(cmd, operador, permiso, SesionOperador.ObtenerGeneracionSiCoincide(operador));
            }
        }

        /// <summary>Cuántos socios cumplen la regla. No cuenta como actividad del operador: alimenta el aviso del menú.</summary>
        public int ContarPropuestos(long? sesionEsperada = null)
        {
            Autorizacion.ValidarSinRenovar(PermisoOperacion.EliminarSocio, "Contar socios para limpieza", sesionEsperada);
            using (SqlConnection conn = Abrir())
            using (SqlCommand cmd = new SqlCommand(
                Corte + " SELECT COUNT(*) FROM dbo.Miembros m WHERE m.fechaFin < @Corte AND NOT " + SinNombreGuardado + " AND NOT " + CobroPendiente + ";", conn))
            {
                return Convert.ToInt32(cmd.ExecuteScalar(), CultureInfo.InvariantCulture);
            }
        }

        /// <param name="meses">Plazo con el que se hizo la lista; <see cref="Ejecutar"/> exige que siga siendo el mismo.</param>
        public List<SocioParaLimpieza> ObtenerPropuestos(out int meses)
        {
            Autorizacion.Exigir(PermisoOperacion.EliminarSocio, "Consultar socios para limpieza");

            string query = Corte + @"
                SELECT @Meses;
                SELECT m.id, m.nombre, me.nombre AS plan_, m.fechaFin,
                       DATEDIFF(MONTH, m.fechaFin, @Hoy) - CASE WHEN DATEADD(MONTH, DATEDIFF(MONTH, m.fechaFin, @Hoy), m.fechaFin) > @Hoy THEN 1 ELSE 0 END AS meses,
                       (SELECT MAX(p.Fecha) FROM dbo.Pagos p WHERE p.IdMiembro = m.id) AS ultimoPago,
                       " + Impedimento + @" AS impedimento
                FROM dbo.Miembros m
                LEFT JOIN dbo.Membresias me ON me.id = m.idMembresia
                WHERE m.fechaFin < @Corte
                ORDER BY m.fechaFin, m.id;";

            List<SocioParaLimpieza> lista = new List<SocioParaLimpieza>();
            using (SqlConnection conn = Abrir())
            using (SqlCommand cmd = new SqlCommand(query, conn))
            using (SqlDataReader reader = cmd.ExecuteReader())
            {
                reader.Read();
                meses = reader.GetInt32(0);
                reader.NextResult();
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
                        Impedimento = (ImpedimentoLimpieza)reader.GetInt32(6)
                    });
                }
            }

            return lista;
        }

        /// <summary>
        /// Respalda la base y después borra a los elegidos que sigan cumpliendo la regla y no hayan cambiado desde antes del respaldo. Si
        /// el respaldo falla o el plazo ya no es el de la lista confirmada, no se borra a nadie; si falla el borrado o su auditoría, se
        /// revierte completo. Solo se permite una limpieza a la vez en la base: la segunda se rechaza antes de respaldar.
        /// Con <paramref name="sesionEsperada"/> solo la ejecuta la sesión que la confirmó (#120).
        /// </summary>
        public ResultadoLimpieza Ejecutar(IEnumerable<long> elegidos, int mesesConfirmados, long? sesionEsperada = null)
        {
            const PermisoOperacion permiso = PermisoOperacion.EliminarSocio;
            OperadorAutenticado operador = Autorizacion.Exigir(permiso, "Limpieza de socios vencidos", sesionEsperada);
            long generacionSesion = sesionEsperada ?? SesionOperador.ObtenerGeneracionSiCoincide(operador);

            long[] ids = (elegidos ?? Enumerable.Empty<long>()).Where(id => id > 0).Distinct().ToArray();
            if (ids.Length == 0)
            {
                throw new ArgumentException("Elige al menos un socio.", nameof(elegidos));
            }

            ResultadoLimpieza resultado = new ResultadoLimpieza();
            List<long> borrados;

            // La conexión que reserva la limpieza es la misma que borra: si se cae, SQL Server libera la reserva y revierte el borrado.
            // Sin pool, cerrarla termina la sesión; una conexión devuelta al pool conservaría la reserva.
            using (SqlConnection conn = Abrir(new SqlConnectionStringBuilder(connectionString) { Pooling = false }.ConnectionString))
            {
                Reservar(conn);
                try
                {
                    ExigirPlazoConfirmado(conn, null, mesesConfirmados);
                    long ultimoEvento;
                    using (SqlCommand cmd = new SqlCommand("SELECT ISNULL(MAX(id), 0) FROM dbo.AuditoriaOperaciones;", conn))
                    {
                        ultimoEvento = Convert.ToInt64(cmd.ExecuteScalar(), CultureInfo.InvariantCulture);
                    }

                    // La versión de cada socio se toma ANTES de respaldar: si al borrar es la misma, el respaldo la contiene.
                    Dictionary<long, string> antes = LeerVersiones(conn, null, ids, ultimoEvento);
                    resultado.ArchivoRespaldo = Respaldar(operador, permiso, generacionSesion);

                    // Primero sin detener a recepción. Si entretanto llega una excepción de alguno de los elegidos, se revierte y se repite
                    // una vez con el registro de excepciones bloqueado desde el principio.
                    borrados = Borrar(conn, ids, antes, ultimoEvento, mesesConfirmados, operador, generacionSesion, resultado, excepcionesBloqueadas: false)
                        ?? Borrar(conn, ids, antes, ultimoEvento, mesesConfirmados, operador, generacionSesion, resultado, excepcionesBloqueadas: true);
                }
                catch (Exception ex) when (EsInterbloqueo(ex))
                {
                    throw ErrorOtraOperacion(ex);
                }
                finally
                {
                    Liberar(conn);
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

        // En una limpieza de miles de socios SQL Server puede bloquear la auditoría entera, y «Eliminar» o un cobro interbloquearse con ella.
        // Adelantar el bloqueo de excepciones lo evitaría con «Eliminar», pero detendría a recepción mientras se audita cada baja.
        /// <summary>También si el error de SQL Server llega envuelto en otra excepción.</summary>
        internal static bool EsInterbloqueo(Exception ex)
        {
            for (; ex != null; ex = ex.InnerException)
            {
                if (ex is SqlException sql && sql.Number == 1205) return true;
            }

            return false;
        }

        /// <summary>SQL Server canceló y revirtió la operación. No se reintenta sola: decide quien la pidió.</summary>
        internal static InvalidOperationException ErrorOtraOperacion(Exception ex)
        {
            return new InvalidOperationException("Hay otra operación en curso con los mismos datos. No se borró a nadie. Inténtalo de nuevo en un momento.", ex);
        }

        /// <summary>Reserva la limpieza en esta base para la sesión de <paramref name="conn"/>, sin esperar si ya la tiene otra.</summary>
        private static void Reservar(SqlConnection conn)
        {
            using (SqlCommand cmd = new SqlCommand(
                "DECLARE @r INT; EXEC @r = sys.sp_getapplock @Resource = @Recurso, @LockMode = 'Exclusive', @LockOwner = 'Session', @LockTimeout = 0; SELECT @r;", conn))
            {
                cmd.Parameters.Add("@Recurso", SqlDbType.NVarChar, 255).Value = RecursoLimpieza;
                if (Convert.ToInt32(cmd.ExecuteScalar(), CultureInfo.InvariantCulture) < 0)
                {
                    throw new InvalidOperationException(
                        "Otro puesto está haciendo una limpieza de socios. Espera a que termine. Desde aquí no se hizo ningún respaldo ni se borró a nadie.");
                }
            }
        }

        /// <summary>
        /// Dentro de la transacción de borrado: la reserva sigue siendo de esta sesión. Desde aquí solo puede perderse si se cae la
        /// conexión, y entonces la transacción también se revierte.
        /// </summary>
        private static void ExigirReserva(SqlConnection conn, SqlTransaction transaccion)
        {
            using (SqlCommand cmd = new SqlCommand("SELECT APPLOCK_MODE(N'public', @Recurso, N'Session');", conn, transaccion))
            {
                cmd.Parameters.Add("@Recurso", SqlDbType.NVarChar, 255).Value = RecursoLimpieza;
                if (!string.Equals(cmd.ExecuteScalar() as string, "Exclusive", StringComparison.OrdinalIgnoreCase))
                {
                    throw new InvalidOperationException("Se interrumpió la conexión que reservaba la limpieza. No se borró a nadie.");
                }
            }
        }

        /// <summary>Libera sin esperar al cierre. Si falla, no oculta el resultado: al cerrar la conexión, sin pool, SQL Server la libera.</summary>
        private static void Liberar(SqlConnection conn)
        {
            try
            {
                using (SqlCommand cmd = new SqlCommand("EXEC sys.sp_releaseapplock @Resource = @Recurso, @LockOwner = 'Session';", conn))
                {
                    cmd.CommandTimeout = 5;
                    cmd.Parameters.Add("@Recurso", SqlDbType.NVarChar, 255).Value = RecursoLimpieza;
                    cmd.ExecuteNonQuery();
                }
            }
            catch
            {
            }
        }

        /// <summary>
        /// Comprueba, audita y borra en una transacción. Lo lento (versiones y auditoría de cada socio) va antes de bloquear el registro de
        /// excepciones, que detiene a recepción: solo quedan dentro del bloqueo el recuento final, el DELETE y el COMMIT.
        /// </summary>
        /// <returns>Los borrados; null, sin haber cambiado nada, si llegó una excepción de algún elegido antes de bloquear el registro.</returns>
        private static List<long> Borrar(
            SqlConnection conn,
            long[] ids,
            Dictionary<long, string> antes,
            long ultimoEvento,
            int mesesConfirmados,
            OperadorAutenticado operador,
            long generacionSesion,
            ResultadoLimpieza resultado,
            bool excepcionesBloqueadas)
        {
            const PermisoOperacion permiso = PermisoOperacion.EliminarSocio;
            List<long> porBorrar = new List<long>();
            using (SqlTransaction transaccion = conn.BeginTransaction())
            {
                Action revertirSeguro = () => { try { transaccion.Rollback(); } catch { } };
                try
                {
                    ExigirReserva(conn, transaccion);

                    // Orden de bloqueo: sesión -> plazo -> socios -> excepciones, el mismo que siguen el cambio de plazo, los cobros y «Eliminar».
                    Autorizacion.ExigirSesionContinuaVigente(operador, generacionSesion, permiso, revertirSeguro);
                    Autorizacion.VerificarSesionServidorEnTransaccion(
                        conn, transaccion, operador, permiso, generacionSesion, renovarEnServidor: true, alRevertirAntesDeCerrar: revertirSeguro);
                    ExigirPlazoConfirmado(conn, transaccion, mesesConfirmados);

                    // Las excepciones solo se añaden: si al final hay las mismas que antes de leer las versiones, no llegó ninguna.
                    // En el reintento no hace falta contarlas: el registro queda bloqueado al leer las versiones.
                    int excepciones = excepcionesBloqueadas ? 0 : ContarExcepciones(conn, transaccion, ids, bloquear: false);

                    // Espera a cualquier cobro o edición en curso y deja bloqueados a los elegidos hasta el final.
                    Dictionary<long, string> ahora = LeerVersiones(conn, transaccion, ids, ultimoEvento, excepcionesBloqueadas);
                    long[] iguales = ids.Where(id => ahora.ContainsKey(id) && antes.ContainsKey(id) && ahora[id] == antes[id]).ToArray();
                    resultado.Cambiados = ahora.Count - iguales.Length;

                    // La regla se vuelve a comprobar aquí, ya con los socios bloqueados: quien haya renovado no se borra.
                    string elegir = Corte + Elegidos + @"
                        SELECT m.id, " + Impedimento + @" FROM dbo.Miembros m JOIN @Elegidos e ON e.id = m.id
                        WHERE m.fechaFin < @Corte
                        ORDER BY m.id;";
                    resultado.ConCobroPendiente = 0;
                    using (SqlCommand cmd = new SqlCommand(elegir, conn, transaccion))
                    {
                        AgregarIds(cmd, iguales);
                        using (SqlDataReader reader = cmd.ExecuteReader())
                        {
                            while (reader.Read())
                            {
                                ImpedimentoLimpieza impedimento = (ImpedimentoLimpieza)reader.GetInt32(1);
                                if (impedimento == ImpedimentoLimpieza.Ninguno) porBorrar.Add(reader.GetInt64(0));
                                else if (impedimento == ImpedimentoLimpieza.CobroPendiente) resultado.ConCobroPendiente++;
                            }
                        }
                    }

                    foreach (long id in porBorrar)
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
                            "Elegidos={0}; Borrados={1}; Cambiados={2}; CobroPendiente={3}; Respaldo={4}",
                            ids.Length,
                            porBorrar.Count,
                            resultado.Cambiados,
                            resultado.ConCobroPendiente,
                            System.IO.Path.GetFileName(resultado.ArchivoRespaldo)),
                        operadorExplicito: operador));

                    if (porBorrar.Count > 0)
                    {
                        if (!excepcionesBloqueadas && ContarExcepciones(conn, transaccion, ids, bloquear: true) != excepciones)
                        {
                            transaccion.Rollback();
                            return null;
                        }

                        using (SqlCommand cmd = new SqlCommand(
                            Elegidos + " DELETE m FROM dbo.Miembros m JOIN @Elegidos e ON e.id = m.id; SELECT @@ROWCOUNT;", conn, transaccion))
                        {
                            AgregarIds(cmd, porBorrar);
                            if (Convert.ToInt32(cmd.ExecuteScalar(), CultureInfo.InvariantCulture) != porBorrar.Count)
                            {
                                throw new InvalidOperationException("No se pudo borrar a todos los socios comprobados. No se borró a nadie.");
                            }
                        }
                    }

                    Autorizacion.ConfirmarConSesionContinuaVigente(
                        operador, generacionSesion, permiso, () => transaccion.Commit(), revertirSeguro);
                }
                catch
                {
                    revertirSeguro();
                    throw;
                }
            }

            return porBorrar;
        }

        private static int ContarExcepciones(SqlConnection conn, SqlTransaction transaccion, long[] ids, bool bloquear)
        {
            using (SqlCommand cmd = new SqlCommand(
                (bloquear ? BloquearExcepciones : string.Empty) + Elegidos + " SELECT COUNT(*) FROM dbo.ExcepcionesAcceso x JOIN @Elegidos e ON e.id = x.miembroId;", conn, transaccion))
            {
                AgregarIds(cmd, ids);
                return Convert.ToInt32(cmd.ExecuteScalar(), CultureInfo.InvariantCulture);
            }
        }

        /// <summary>
        /// Deja bloqueado al socio hasta el final de la transacción, con el mismo UPDLOCK que toman los cobros, y también el registro
        /// de excepciones. Dice qué impide borrar al socio. Null si ya no existe.
        /// </summary>
        internal static ImpedimentoLimpieza? BloquearYObtenerImpedimento(SqlConnection conn, SqlTransaction transaccion, long idMiembro)
        {
            // Dos consultas: con READ_COMMITTED_SNAPSHOT, la segunda ya ve lo que confirmó quien tenía bloqueado al socio.
            // Una base anterior a la migración 007 no registra las referencias emitidas y no puede tener cobros pendientes.
            string query = @"
                DECLARE @Bloqueado BIGINT;
                SELECT @Bloqueado = m.id FROM dbo.Miembros m WITH (UPDLOCK, ROWLOCK) WHERE m.id = @Id;" + BloquearExcepciones + @"
                IF OBJECT_ID(N'dbo.ReferenciasCobroEmitidas', N'U') IS NULL
                    SELECT CASE WHEN " + SinNombreGuardado + @" THEN 1 ELSE 0 END FROM dbo.Miembros m WHERE m.id = @Bloqueado;
                ELSE
                    SELECT " + Impedimento + @" FROM dbo.Miembros m WHERE m.id = @Bloqueado;";
            using (SqlCommand cmd = new SqlCommand(query, conn, transaccion))
            {
                cmd.Parameters.Add("@Id", SqlDbType.BigInt).Value = idMiembro;
                object valor = cmd.ExecuteScalar();
                return valor == null ? (ImpedimentoLimpieza?)null : (ImpedimentoLimpieza)Convert.ToInt32(valor, CultureInfo.InvariantCulture);
            }
        }

        private static void ExigirPlazoConfirmado(SqlConnection conn, SqlTransaction transaccion, int mesesConfirmados)
        {
            using (SqlCommand cmd = new SqlCommand(Corte + " SELECT @Meses;", conn, transaccion))
            {
                int actual = Convert.ToInt32(cmd.ExecuteScalar(), CultureInfo.InvariantCulture);
                if (actual != mesesConfirmados)
                {
                    throw new InvalidOperationException(string.Format(
                        CultureInfo.InvariantCulture,
                        "El plazo cambió de {0} a {1} meses después de mostrar la lista. No se borró a nadie.",
                        mesesConfirmados,
                        actual));
                }
            }
        }

        /// <summary>
        /// Versión de cada socio: resumen SHA-256 de su fila (huella incluida) y de sus pagos, entradas y excepciones, y último evento de
        /// auditoría suyo posterior a <paramref name="desdeEvento"/>. La aplicación audita cada edición y cada huella en la misma
        /// transacción: un dato que cambió y volvió a su valor original se detecta por el evento.
        /// En una transacción los deja además bloqueados con el mismo UPDLOCK que toman los cobros.
        /// </summary>
        private static Dictionary<long, string> LeerVersiones(
            SqlConnection conn, SqlTransaction transaccion, long[] ids, long desdeEvento, bool bloquearExcepciones = false)
        {
            // Dos consultas: con READ_COMMITTED_SNAPSHOT, la segunda ya ve lo que confirmó quien tenía bloqueado al socio.
            string query = Elegidos + @"
                SELECT m.id, HASHBYTES('SHA2_256', (SELECT m.* FOR XML RAW))
                FROM @Elegidos e JOIN dbo.Miembros m" + (transaccion == null ? string.Empty : " WITH (UPDLOCK, ROWLOCK)") + @" ON m.id = e.id
                ORDER BY m.id;" + (bloquearExcepciones ? BloquearExcepciones : string.Empty) + @"
                SELECT e.id, CONCAT(
                    CONVERT(VARCHAR(64), HASHBYTES('SHA2_256', (SELECT p.* FROM dbo.Pagos p WHERE p.IdMiembro = e.id ORDER BY p.id FOR XML RAW)), 2), N'|',
                    CONVERT(VARCHAR(64), HASHBYTES('SHA2_256', (SELECT a.* FROM dbo.Asistencias a WHERE a.IdMiembro = e.id ORDER BY a.id FOR XML RAW)), 2), N'|',
                    CONVERT(VARCHAR(64), HASHBYTES('SHA2_256', (SELECT x.* FROM dbo.ExcepcionesAcceso x WHERE x.miembroId = e.id ORDER BY x.id FOR XML RAW)), 2), N'|',
                    (SELECT MAX(o.id) FROM dbo.AuditoriaOperaciones o WHERE o.id > @DesdeEvento AND o.entidad = N'Miembro' AND o.entidadId = e.id))
                FROM @Elegidos e;";
            Dictionary<long, string> versiones = new Dictionary<long, string>();
            using (SqlCommand cmd = new SqlCommand(query, conn, transaccion))
            {
                AgregarIds(cmd, ids);
                cmd.Parameters.Add("@DesdeEvento", SqlDbType.BigInt).Value = desdeEvento;
                using (SqlDataReader reader = cmd.ExecuteReader())
                {
                    while (reader.Read())
                    {
                        versiones[reader.GetInt64(0)] = Convert.ToBase64String((byte[])reader.GetValue(1));
                    }

                    reader.NextResult();
                    while (reader.Read())
                    {
                        long id = reader.GetInt64(0);
                        if (versiones.ContainsKey(id)) versiones[id] += "|" + reader.GetString(1);
                    }
                }
            }

            return versiones;
        }

        private static void AgregarIds(SqlCommand cmd, IEnumerable<long> ids)
        {
            cmd.Parameters.Add("@Ids", SqlDbType.Xml).Value =
                string.Concat(ids.Select(id => "<i>" + id.ToString(CultureInfo.InvariantCulture) + "</i>"));
        }

        private string Respaldar(OperadorAutenticado operador, PermisoOperacion permiso, long generacionSesion)
        {
            using (SqlConnection conn = Abrir())
            using (SqlCommand cmd = new SqlCommand("dbo.usp_Limpieza_Respaldar", conn))
            {
                cmd.CommandType = CommandType.StoredProcedure;
                cmd.CommandTimeout = 600;
                SqlParameter archivo = cmd.Parameters.Add("@Archivo", SqlDbType.NVarChar, 400);
                archivo.Direction = ParameterDirection.Output;
                EjecutarProcedimiento(cmd, operador, permiso, generacionSesion);

                string ruta = archivo.Value as string;
                if (string.IsNullOrWhiteSpace(ruta))
                {
                    throw new InvalidOperationException("No se pudo confirmar el respaldo previo. No se borró a nadie.");
                }

                return ruta;
            }
        }

        private static void EjecutarProcedimiento(SqlCommand cmd, OperadorAutenticado operador, PermisoOperacion permiso, long generacionSesion)
        {
            try
            {
                // El procedimiento confirma por sí mismo: la sesión se comprueba justo antes (#132).
                Autorizacion.ExigirSesionContinuaVigente(operador, generacionSesion, permiso);
                Autorizacion.EjecutarConTokenSesion(cmd, operador, permiso, generacionSesion);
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
