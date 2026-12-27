using System;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.Configuration;
using System.Data;
using System.Data.SqlClient;

namespace Gym_System.Core
{
    /// <summary>
    /// Excepción lanzada en la capa Core cuando el operador actual carece del permiso requerido,
    /// su sesión venció por inactividad o su cuenta/rol fue revocado.
    /// </summary>
    public sealed class AutorizacionException : UnauthorizedAccessException
    {
        public PermisoOperacion PermisoRequerido { get; }
        public string RolActual { get; }
        public string UsuarioActual { get; }

        public AutorizacionException(
            string mensaje,
            PermisoOperacion permisoRequerido,
            string rolActual,
            string usuarioActual)
            : base(mensaje)
        {
            PermisoRequerido = permisoRequerido;
            RolActual = rolActual ?? string.Empty;
            UsuarioActual = usuarioActual ?? string.Empty;
        }
    }

    /// <summary>
    /// La base de datos no tiene completo el esquema que exige la operación (por ejemplo, una actualización
    /// parcial con la migración 005 aplicada pero sin la 007 de titularidad de referencias). La operación se
    /// rechaza sin escribir nada en lugar de continuar sin la validación de titularidad.
    /// </summary>
    public sealed class EsquemaIncompletoException : InvalidOperationException
    {
        public string MigracionRequerida { get; }

        public EsquemaIncompletoException(string migracionRequerida, string message)
            : base(message)
        {
            MigracionRequerida = migracionRequerida;
        }
    }

    /// <summary>
    /// Punto central de autorización en Core. Todas las operaciones restringidas deben invocar
    /// <see cref="Exigir(PermisoOperacion, string)"/> independientemente de la visibilidad de botones en UI.
    /// Verifica sesión activa, caducidad por inactividad (10 min) y estado/rol vigente en dbo.Operadores.
    /// </summary>
    public static class Autorizacion
    {
        private const string MensajeInactividad = "La sesión expiró tras 10 minutos de inactividad. Inicia sesión nuevamente.";

        private static readonly object _syncValidador = new object();
        private static Func<long, OperadorResumen> _validadorOperador;

        private static readonly HashSet<PermisoOperacion> PermisosRecepcion = new HashSet<PermisoOperacion>
        {
            PermisoOperacion.CobrarPlan,
            PermisoOperacion.CobrarVisita,
            PermisoOperacion.VerVisitas,
            PermisoOperacion.VerSocios,
            PermisoOperacion.AltaSocio,
            PermisoOperacion.EditarSocio,
            PermisoOperacion.OperarAcceso,
            PermisoOperacion.RegistrarExcepcionAcceso,
            PermisoOperacion.RegistrarAsistenciaManual,
            PermisoOperacion.VerPlanesActivos,
            PermisoOperacion.VenderProductos,
            PermisoOperacion.VerVentas
        };

        private static readonly HashSet<PermisoOperacion> PermisosAdmin = ConstruirPermisosAdmin();

        private static HashSet<PermisoOperacion> ConstruirPermisosAdmin()
        {
            HashSet<PermisoOperacion> todos = new HashSet<PermisoOperacion>();
            foreach (PermisoOperacion permiso in Enum.GetValues(typeof(PermisoOperacion)))
            {
                todos.Add(permiso);
            }

            return todos;
        }

        internal static void ConfigurarValidadorOperador(Func<long, OperadorResumen> validador)
        {
            lock (_syncValidador)
            {
                _validadorOperador = validador;
            }
        }

        internal static void RestablecerValidadorPorDefecto()
        {
            lock (_syncValidador)
            {
                _validadorOperador = null;
            }
        }

        public static bool TienePermiso(string rol, PermisoOperacion permiso)
        {
            string normalizado = RolOperador.Normalizar(rol);
            if (string.Equals(normalizado, RolOperador.Admin, StringComparison.Ordinal))
            {
                return PermisosAdmin.Contains(permiso);
            }

            if (string.Equals(normalizado, RolOperador.Recepcion, StringComparison.Ordinal))
            {
                return PermisosRecepcion.Contains(permiso);
            }

            return false;
        }

        public static bool TienePermisoActual(PermisoOperacion permiso)
        {
            OperadorAutenticado actual = SesionOperador.Actual;
            if (actual == null || SesionOperador.EstaInactiva())
            {
                return false;
            }

            return TienePermiso(actual.Rol, permiso);
        }

        public static IReadOnlyCollection<PermisoOperacion> ObtenerPermisosDeRol(string rol)
        {
            string normalizado = RolOperador.Normalizar(rol);
            if (string.Equals(normalizado, RolOperador.Admin, StringComparison.Ordinal))
            {
                return new ReadOnlyCollection<PermisoOperacion>(new List<PermisoOperacion>(PermisosAdmin));
            }

            if (string.Equals(normalizado, RolOperador.Recepcion, StringComparison.Ordinal))
            {
                return new ReadOnlyCollection<PermisoOperacion>(new List<PermisoOperacion>(PermisosRecepcion));
            }

            return new ReadOnlyCollection<PermisoOperacion>(new List<PermisoOperacion>());
        }

        public static OperadorAutenticado ExigirAutenticado(string contextoOperacion = null)
        {
            long generacion;
            return ValidarSesionVigenteYActiva(PermisoOperacion.OperarAcceso, contextoOperacion, out generacion);
        }

        /// <summary>
        /// Igual que <see cref="Exigir"/> en cuanto a sesión, caducidad, revocación y permiso, pero NO cuenta como actividad
        /// del operador (no llama a SesionOperador.RegistrarActividad). Para consultas automáticas (refrescos, lecturas del lector)
        /// que no deben alargar la sesión: solo la interacción del operador renueva el temporizador de inactividad de 10 minutos.
        /// <para>
        /// Revocación: además de la caducidad local y el estado vivo del operador (baja o cambio de rol), comprueba en el servidor
        /// que el token de sesión sigue vigente mediante <see cref="SesionOperador.VerificarVigenciaServidor"/> (solo lectura,
        /// sin deslizar ExpiraUtc ni UltimaActividadUtc en SQL Server y sin tocar el reloj local de inactividad). Si el servidor ya
        /// no la reconoce (restablecimiento de clave o cierre en otro puesto), se cierra la sesión y se lanza AutorizacionException
        /// con el motivo. Así la huella y los refrescos detectan la revocación dentro del intervalo de verificación sin renovar jamás.
        /// </para>
        /// <para>
        /// <paramref name="sesionEsperada"/> (<see cref="SesionOperador.Generacion"/> al pedir la consulta) la liga a esa sesión: si
        /// al ejecutarse ya hay otra o ninguna, se rechaza sin validar a la actual ni auditar un intento denegado.
        /// </para>
        /// </summary>
        public static OperadorAutenticado ValidarSinRenovar(PermisoOperacion permiso, string contextoOperacion = null, long? sesionEsperada = null)
        {
            long generacion;
            OperadorAutenticado actual = ValidarSesionVigenteYActiva(permiso, contextoOperacion, out generacion, sesionEsperada);

            if (!TienePermiso(actual.Rol, permiso))
            {
                Auditoria.RegistrarIntentoDenegadoSeguro(permiso, contextoOperacion, actual);

                string descripcion = string.IsNullOrWhiteSpace(contextoOperacion)
                    ? permiso.ToString()
                    : contextoOperacion.Trim();
                throw new AutorizacionException(
                    "Permiso denegado para el rol \"" + actual.RolEtiqueta + "\" en la operación: " + descripcion + ".",
                    permiso,
                    actual.Rol,
                    actual.Usuario);
            }

            if (!SesionOperador.VerificarVigenciaServidor(null, generacion))
            {
                CerrarSesionRevocadaEnServidor(actual, permiso, generacion);
            }

            // También si el servidor respondió que sí (o no respondió): esa respuesta era para la sesión que preguntó.
            ExigirMismaSesion(actual, generacion, permiso);
            return actual;
        }

        // Sesión que el servidor ya no reconoce (o que alcanzó el tope absoluto) detectada sin renovar: se audita, se cierra
        // y se informa con el motivo; la app muestra el inicio de sesión (SesionCambiada).
        private static void CerrarSesionRevocadaEnServidor(OperadorAutenticado actual, PermisoOperacion permiso, long generacion)
        {
            ExigirMismaSesion(actual, generacion, permiso);
            string motivo = SesionOperador.MotivoFinSesion;
            Auditoria.RegistrarBloqueoInactividadSeguro(actual, motivo);
            SesionOperador.CerrarSiCoincideGeneracion(actual, generacion, null);

            throw new AutorizacionException(
                motivo ?? "La sesión expiró tras 10 minutos de inactividad. Inicia sesión nuevamente.",
                permiso,
                actual.Rol,
                actual.Usuario);
        }

        /// <param name="sesionEsperada">
        /// <see cref="SesionOperador.Generacion"/> cuando el operador confirmó la operación, si se ejecuta en segundo plano: con otra
        /// sesión o ninguna se rechaza, igual que en <see cref="ValidarSinRenovar"/> (#120).
        /// </param>
        public static OperadorAutenticado Exigir(PermisoOperacion permiso, string contextoOperacion = null, long? sesionEsperada = null)
        {
            long generacion;
            return Exigir(permiso, contextoOperacion, sesionEsperada, out generacion);
        }

        /// <summary>
        /// Igual, y devuelve la generación de la sesión autorizada, leída junto con el operador. No sirve leer después
        /// <see cref="SesionOperador.Generacion"/>: si la misma cuenta abre otra sesión entretanto, se tomaría la nueva por la que se autorizó (#111).
        /// </summary>
        internal static OperadorAutenticado Exigir(PermisoOperacion permiso, string contextoOperacion, long? sesionEsperada, out long generacion)
        {
            OperadorAutenticado actual = ValidarSesionVigenteYActiva(permiso, contextoOperacion, out generacion, sesionEsperada);

            if (!TienePermiso(actual.Rol, permiso))
            {
                Auditoria.RegistrarIntentoDenegadoSeguro(permiso, contextoOperacion, actual);

                string descripcion = string.IsNullOrWhiteSpace(contextoOperacion)
                    ? permiso.ToString()
                    : contextoOperacion.Trim();
                throw new AutorizacionException(
                    "Permiso denegado para el rol \"" + actual.RolEtiqueta + "\" en la operación: " + descripcion + ".",
                    permiso,
                    actual.Rol,
                    actual.Usuario);
            }

            // La renovación puede descubrir que el servidor ya no reconoce la sesión (p. ej. restablecimiento de clave o
            // desactivación hechos en otro puesto). En ese caso la operación que la detecta NO se ejecuta: se bloquea la
            // sesión con el mismo flujo que la inactividad y se lanza la excepción antes de devolver el operador.
            if (!SesionOperador.RegistrarActividad(null, null, generacion))
            {
                BloquearSesionYLanzar(actual, permiso, generacion);
            }

            // También si el servidor respondió que sí (o no respondió): esa respuesta era para la sesión que preguntó.
            ExigirMismaSesion(actual, generacion, permiso);
            return actual;
        }

        // La revalidación consulta SQL: mientras responde, el operador puede salir y entrar otro. Lo que diga de la sesión que la
        // inició no se aplica a la nueva, y la operación pedida por la anterior no continúa.
        private static void ExigirMismaSesion(OperadorAutenticado actual, long generacion, PermisoOperacion permiso)
        {
            if (SesionOperador.ObtenerGeneracionSiCoincide(actual) != generacion)
            {
                throw SesionYaNoVigente(actual, permiso);
            }
        }

        private static AutorizacionException SesionYaNoVigente(OperadorAutenticado operador, PermisoOperacion permiso)
        {
            return new AutorizacionException(
                SesionOperador.UltimoMotivoCierre ?? "La sesión se cerró antes de completar la operación. Inicia sesión nuevamente.",
                permiso,
                operador != null ? operador.Rol : string.Empty,
                operador != null ? operador.Usuario : string.Empty);
        }

        private static void BloquearSesionYLanzar(OperadorAutenticado actual, PermisoOperacion permiso, long generacion)
        {
            ExigirMismaSesion(actual, generacion, permiso);
            string motivoFin = SesionOperador.MotivoFinSesion;
            Auditoria.RegistrarBloqueoInactividadSeguro(actual, motivoFin);
            SesionOperador.CerrarSiCoincideGeneracion(actual, generacion, null);

            throw new AutorizacionException(
                motivoFin ?? MensajeInactividad,
                permiso,
                actual.Rol,
                actual.Usuario);
        }

        /// <summary>
        /// Comprueba en memoria (sin reiniciar la inactividad ni abrir otra conexión SQL) que la misma sesión
        /// que autorizó una operación en curso sigue abierta, vigente y con el permiso requerido (#68).
        /// Si la sesión ya venció por inactividad o tope absoluto, la cierra de forma atómica y lanza AutorizacionException.
        /// </summary>
        internal static void ExigirSesionContinuaVigente(
            OperadorAutenticado operadorEsperado,
            long generacionEsperada,
            PermisoOperacion permiso,
            Action alRevertirAntesDeCerrar = null)
        {
            OperadorAutenticado actual;
            bool estaInactiva;
            string motivoCierre;
            bool mismaSesion = SesionOperador.EsSesionActual(
                operadorEsperado,
                generacionEsperada,
                out actual,
                out estaInactiva,
                out motivoCierre);

            if (!mismaSesion)
            {
                if (alRevertirAntesDeCerrar != null)
                {
                    alRevertirAntesDeCerrar();
                }

                string rol = operadorEsperado != null ? operadorEsperado.Rol : string.Empty;
                string usuario = operadorEsperado != null ? operadorEsperado.Usuario : string.Empty;
                throw new AutorizacionException(
                    !string.IsNullOrWhiteSpace(motivoCierre)
                        ? motivoCierre
                        : "La sesión se cerró antes de completar la operación. Inicia sesión nuevamente.",
                    permiso,
                    rol,
                    usuario);
            }

            if (estaInactiva)
            {
                if (alRevertirAntesDeCerrar != null)
                {
                    alRevertirAntesDeCerrar();
                }

                CerrarSiSigueMismaSesion(actual, generacionEsperada, motivoCierre);
                throw new AutorizacionException(
                    motivoCierre ?? MensajeInactividad,
                    permiso,
                    actual.Rol,
                    actual.Usuario);
            }

            if (!TienePermiso(actual.Rol, permiso))
            {
                if (alRevertirAntesDeCerrar != null)
                {
                    alRevertirAntesDeCerrar();
                }

                throw new AutorizacionException(
                    "Permiso denegado para el rol \"" + actual.RolEtiqueta + "\" al confirmar la operación.",
                    permiso,
                    actual.Rol,
                    actual.Usuario);
            }
        }

        /// <summary>
        /// Ejecuta la comprobación final y la confirmación (<paramref name="confirmar"/>, típicamente <c>tx.Commit()</c>) sin que
        /// <see cref="SesionOperador.Cerrar"/>, un inicio de sesión o un cambio de rol puedan colarse en medio (#47/#68): esos
        /// cambios esperan al COMMIT, mientras que leer la sesión y registrar actividad no se bloquean.
        /// Si la sesión dejó de ser válida, ejecuta <paramref name="alRevertirAntesDeCerrar"/> antes de revocar en servidor para
        /// liberar los bloqueos SQL de la transacción y evitar bloqueos propios o interbloqueos.
        /// </summary>
        internal static void ConfirmarConSesionContinuaVigente(
            OperadorAutenticado operadorEsperado,
            long generacionEsperada,
            PermisoOperacion permiso,
            Action confirmar,
            Action alRevertirAntesDeCerrar = null)
        {
            OperadorAutenticado actual;
            string motivoCierre;
            SesionOperador.EstadoConfirmacionSesion estado = SesionOperador.EjecutarConfirmacionSiSesionVigente(
                operadorEsperado,
                generacionEsperada,
                op => TienePermiso(op.Rol, permiso),
                confirmar,
                out actual,
                out motivoCierre);

            if (estado == SesionOperador.EstadoConfirmacionSesion.Confirmada)
            {
                return;
            }

            if (alRevertirAntesDeCerrar != null)
            {
                alRevertirAntesDeCerrar();
            }

            if (estado == SesionOperador.EstadoConfirmacionSesion.SesionCerradaOCambiada)
            {
                string rol = operadorEsperado != null ? operadorEsperado.Rol : string.Empty;
                string usuario = operadorEsperado != null ? operadorEsperado.Usuario : string.Empty;
                throw new AutorizacionException(
                    !string.IsNullOrWhiteSpace(motivoCierre)
                        ? motivoCierre
                        : "La sesión se cerró antes de completar la operación. Inicia sesión nuevamente.",
                    permiso,
                    rol,
                    usuario);
            }

            if (estado == SesionOperador.EstadoConfirmacionSesion.SesionInactiva)
            {
                CerrarSiSigueMismaSesion(actual, generacionEsperada, motivoCierre);
                throw new AutorizacionException(
                    motivoCierre ?? MensajeInactividad,
                    permiso,
                    actual.Rol,
                    actual.Usuario);
            }

            throw new AutorizacionException(
                "Permiso denegado para el rol \"" + actual.RolEtiqueta + "\" al confirmar la operación.",
                permiso,
                actual.Rol,
                actual.Usuario);
        }

        /// <summary>
        /// Revalida el token de sesión dentro de una transacción SQL abierta mediante dbo.usp_SesionOperador_VerificarVigente
        /// (bloqueando dbo.Operadores -> dbo.SesionesOperador con UPDLOCK, HOLDLOCK en el orden canónico).
        /// Debe invocarse al inicio de la transacción, ANTES de bloquear dbo.Miembros u otras tablas de negocio.
        /// Ante rechazo del servidor (50097/50078), revierte primero la transacción antes de cerrar la sesión local.
        /// <para>
        /// Falla cerrado (#69): si falta el procedimiento lanza <see cref="EsquemaIncompletoException"/>, y un operador sin sesión
        /// de servidor se rechaza. Solo una base anterior a la migración 006, que no emite sesiones y por tanto no tiene nada que
        /// revocar en el servidor, continúa con la comprobación local.
        /// </para>
        /// </summary>
        internal static void VerificarSesionServidorEnTransaccion(
            SqlConnection conn,
            SqlTransaction tx,
            OperadorAutenticado operador,
            PermisoOperacion permiso,
            long generacionSesion,
            bool renovarEnServidor,
            Action alRevertirAntesDeCerrar = null,
            bool cerrarSesionSiRechazada = true,
            bool mensajeContingencia = false)
        {
            if (operador == null)
            {
                throw new ArgumentNullException(nameof(operador));
            }

            if (!operador.TieneSesionServidor && !BaseEmiteSesiones(conn, tx))
            {
                return;
            }

            try
            {
                using (SqlCommand cmd = new SqlCommand("dbo.usp_SesionOperador_VerificarVigente", conn, tx))
                {
                    cmd.CommandType = CommandType.StoredProcedure;
                    cmd.Parameters.Add("@Renovar", SqlDbType.Bit).Value = renovarEnServidor;
                    EjecutarConTokenSesion(cmd, operador, permiso, generacionSesion, alRevertirAntesDeCerrar, cerrarSesionSiRechazada, mensajeContingencia);
                }
            }
            catch (SqlException ex) when (ex.Number == 2812)
            {
                if (alRevertirAntesDeCerrar != null)
                {
                    alRevertirAntesDeCerrar();
                }

                throw new EsquemaIncompletoException(
                    "008_sesiones_autorizacion_transaccional.sql",
                    "Esquema incompleto: la base de datos no puede comprobar si la sesión del operador sigue vigente " +
                    "(falta dbo.usp_SesionOperador_VerificarVigente). Aplica las migraciones de database/migrations en orden, " +
                    "desde la 008; no se guardó nada.");
            }
        }

        private static bool BaseEmiteSesiones(SqlConnection conn, SqlTransaction tx)
        {
            using (SqlCommand cmd = new SqlCommand(
                "SELECT CASE WHEN OBJECT_ID(N'dbo.usp_SesionOperador_Abrir', N'P') IS NOT NULL " +
                "OR OBJECT_ID(N'dbo.usp_SesionOperador_VerificarVigente', N'P') IS NOT NULL THEN 1 ELSE 0 END;",
                conn,
                tx))
            {
                return Convert.ToInt32(cmd.ExecuteScalar()) == 1;
            }
        }

        /// <summary>
        /// Ejecuta un procedimiento que valida por sí mismo la sesión del operador (parámetro @TokenSesion) dentro de la
        /// transacción de <paramref name="cmd"/>. Sin sesión de servidor envía NULL y el procedimiento la rechaza: la identidad
        /// nunca se declara. Ante rechazo (50097/50078), revierte primero la transacción antes de cerrar la sesión local.
        /// </summary>
        internal static void EjecutarConTokenSesion(
            SqlCommand cmd,
            OperadorAutenticado operador,
            PermisoOperacion permiso,
            long generacionSesion,
            Action alRevertirAntesDeCerrar = null,
            bool cerrarSesionSiRechazada = true,
            bool mensajeContingencia = false)
        {
            byte[] token = operador.TokenSesionServidor;
            try
            {
                cmd.Parameters.Add("@TokenSesion", SqlDbType.VarBinary, 32).Value = (object)token ?? DBNull.Value;
                cmd.ExecuteNonQuery();
            }
            catch (SqlException ex) when (ex.Number == 50097 || ex.Number == 50078)
            {
                if (alRevertirAntesDeCerrar != null)
                {
                    alRevertirAntesDeCerrar();
                }

                if (cerrarSesionSiRechazada && ex.Number == 50097 && generacionSesion > 0)
                {
                    CerrarSiSigueMismaSesion(operador, generacionSesion, SesionOperador.MotivoFinServidor);
                }

                throw new AutorizacionException(
                    mensajeContingencia
                        ? ex.Message + " Cierra sesión y vuelve a entrar con una cuenta de administración."
                        : (ex.Number == 50097 ? SesionOperador.MotivoFinServidor : ex.Message),
                    permiso,
                    operador.Rol,
                    operador.Usuario);
            }
            finally
            {
                if (token != null)
                {
                    Array.Clear(token, 0, token.Length);
                }
            }
        }

        /// <summary>
        /// Ejecuta un procedimiento que valida la sesión y confirma por sí mismo, pero dentro de una transacción de la aplicación: así
        /// solo se confirma si sigue abierta la sesión que lo autorizó, como en los cobros. El token no basta: el de una sesión cerrada
        /// puede seguir vigente en el servidor si no se pudo revocar (#132).
        /// </summary>
        internal static void EjecutarYConfirmarConTokenSesion(SqlCommand cmd, OperadorAutenticado operador, PermisoOperacion permiso)
        {
            long generacion = SesionOperador.ObtenerGeneracionSiCoincide(operador);
            using (SqlTransaction tx = cmd.Connection.BeginTransaction())
            {
                Action revertirSeguro = () => { try { tx.Rollback(); } catch { } };
                cmd.Transaction = tx;
                try
                {
                    ExigirSesionContinuaVigente(operador, generacion, permiso, revertirSeguro);
                    EjecutarConTokenSesion(cmd, operador, permiso, generacion, revertirSeguro);
                    ConfirmarConSesionContinuaVigente(operador, generacion, permiso, tx.Commit, revertirSeguro);
                }
                catch
                {
                    revertirSeguro();
                    throw;
                }
            }
        }

        internal static void CerrarSiSigueMismaSesion(
            OperadorAutenticado operadorEsperado,
            long generacionEsperada,
            string motivoFin)
        {
            if (SesionOperador.CerrarSiCoincideGeneracion(operadorEsperado, generacionEsperada, motivoFin))
            {
                Auditoria.RegistrarBloqueoInactividadSeguro(operadorEsperado, motivoFin);
            }
        }

        private static OperadorAutenticado ValidarSesionVigenteYActiva(PermisoOperacion permiso, string contextoOperacion, out long generacion, long? sesionEsperada = null)
        {
            OperadorAutenticado actual = SesionOperador.ObtenerActual(out generacion);
            if (sesionEsperada.HasValue && (actual == null || generacion != sesionEsperada.Value))
            {
                throw SesionYaNoVigente(null, permiso);
            }

            if (actual == null)
            {
                Auditoria.RegistrarIntentoDenegadoSeguro(permiso, contextoOperacion, null);

                string sufijo = string.IsNullOrWhiteSpace(contextoOperacion)
                    ? string.Empty
                    : " (" + contextoOperacion.Trim() + ")";
                throw new AutorizacionException(
                    "Se requiere iniciar sesión para ejecutar esta operación" + sufijo + ".",
                    permiso,
                    string.Empty,
                    string.Empty);
            }

            // 1. Verificar caducidad por inactividad (10 min) directamente en Core
            //    (también si el servidor rechazó la renovación o se alcanzó el tope de 12 h: SesionOperador.MotivoFinSesion)
            if (SesionOperador.EstaInactiva())
            {
                string motivoFin = SesionOperador.MotivoFinSesion;
                Auditoria.RegistrarBloqueoInactividadSeguro(actual, motivoFin);
                SesionOperador.CerrarSiCoincideGeneracion(actual, generacion, null);

                throw new AutorizacionException(
                    motivoFin ?? MensajeInactividad,
                    permiso,
                    actual.Rol,
                    actual.Usuario);
            }

            // 2. Revalidar estado activo y rol vigente en el repositorio de operadores (revocación inmediata)
            OperadorResumen estadoVivo = ConsultarEstadoOperadorVivo(actual.Id);
            if (estadoVivo != null)
            {
                if (!estadoVivo.Activo)
                {
                    Auditoria.RegistrarIntentoDenegadoSeguro(permiso, "Cuenta desactivada", actual);
                    SesionOperador.CerrarSiCoincideGeneracion(actual, generacion, SesionOperador.MotivoFinCuentaDesactivada);

                    throw new AutorizacionException(
                        SesionOperador.MotivoFinCuentaDesactivada,
                        permiso,
                        actual.Rol,
                        actual.Usuario);
                }

                if (!string.Equals(estadoVivo.Rol, actual.Rol, StringComparison.Ordinal))
                {
                    // null si la sesión ya no es la misma: lo rechaza la comprobación de abajo.
                    actual = SesionOperador.ActualizarRolEnSesion(estadoVivo.Rol, generacion) ?? actual;
                }
            }

            ExigirMismaSesion(actual, generacion, permiso);
            return actual.AutorizadoEn(generacion);
        }

        private static OperadorResumen ConsultarEstadoOperadorVivo(long operadorId)
        {
            Func<long, OperadorResumen> validador;
            lock (_syncValidador)
            {
                validador = _validadorOperador;
            }

            if (validador != null)
            {
                OperadorResumen cuenta = validador(operadorId);
                if (cuenta == null)
                {
                    return new OperadorResumen(operadorId, "eliminado", "Eliminado", RolOperador.Recepcion, false, false, DateTime.MinValue);
                }

                return cuenta;
            }

            ConnectionStringSettings settings = ConfigurationManager.ConnectionStrings["GymDbConnection"];
            if (settings != null && !string.IsNullOrWhiteSpace(settings.ConnectionString))
            {
                Operadores_conexion repo = new Operadores_conexion(settings.ConnectionString);
                OperadorResumen cuenta = repo.ObtenerPorId(operadorId);
                if (cuenta == null)
                {
                    // La cuenta fue eliminada fuera de banda: tratar como inactiva (fail-closed)
                    return new OperadorResumen(operadorId, "eliminado", "Eliminado", RolOperador.Recepcion, false, false, DateTime.MinValue);
                }

                return cuenta;
            }

            return null;
        }
    }
}
