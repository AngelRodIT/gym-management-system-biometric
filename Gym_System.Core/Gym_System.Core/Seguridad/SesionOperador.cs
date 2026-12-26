using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Security.Cryptography;
using System.Threading;
using System.Threading.Tasks;

namespace Gym_System.Core
{
    /// <summary>
    /// Mantiene el contexto de sesión del operador autenticado y el reloj de inactividad (10 minutos por defecto).
    /// Iniciar sesión es internal para que únicamente ServicioOperadores tras verificar credenciales establezca sesión.
    /// Al cerrar sesión, bloquear o salir de la aplicación, revoca de forma síncrona (con tiempo límite corto) la sesión
    /// en SQL Server; si la revocación falla, persiste solo el SHA-256 del token pendiente y reintenta al siguiente inicio
    /// o conexión. <see cref="CerrarSinRevocar"/> cierra igual pero deja la revocación al llamador, para no esperar a SQL en la
    /// interfaz. Al registrar actividad, renueva periódicamente la expiración deslizante de 10 minutos en el servidor.
    /// </summary>
    public static class SesionOperador
    {
        public static readonly TimeSpan TiempoInactividadPorDefecto = TimeSpan.FromMinutes(10);
        public static readonly TimeSpan TimeoutRevocacionPorDefecto = TimeSpan.FromSeconds(3);
        public static readonly TimeSpan IntervaloRenovacionPorDefecto = TimeSpan.FromMinutes(2);

        /// <summary>
        /// Ventana deslizante de la sesión en SQL Server (procedimientos de la migración 006): debe ser al menos el
        /// bloqueo local por inactividad más el intervalo de renovación, para que el servidor nunca caduque antes
        /// que el bloqueo local mientras el operador está activo.
        /// </summary>
        public static readonly TimeSpan VentanaDeslizanteServidor = TimeSpan.FromMinutes(12);

        /// <summary>Tope absoluto de una sesión (igual que ExpiracionAbsolutaUtc en el servidor).</summary>
        public static readonly TimeSpan DuracionMaximaSesion = TimeSpan.FromHours(12);

        public const string MotivoFinInactividad = "La sesión se bloqueó automáticamente tras 10 minutos de inactividad.";
        public const string MotivoFinServidor = "La sesión ya no es válida en el servidor (cerrada, caducada o la cuenta cambió). Inicia sesión nuevamente.";
        public const string MotivoFinTopeAbsoluto = "La sesión alcanzó el máximo de 12 horas. Inicia sesión nuevamente.";
        public const string MotivoFinCuentaDesactivada = "Tu cuenta de operador fue desactivada. Inicia sesión con una cuenta activa.";

        private const int MaxPendientesRevocacion = 100;
        private static readonly TimeSpan AntiguedadMaximaPendiente = TimeSpan.FromHours(12);

        private static readonly object _sync = new object();
        // Se mantiene desde la comprobación final hasta que termina el COMMIT. Solo lo toman la confirmación y lo que cierra,
        // inicia o cambia el rol de la sesión; leer la sesión o registrar actividad usa únicamente _sync, que nunca espera a SQL.
        // Orden fijo: _syncConfirmacion -> _sync (nunca al revés).
        private static readonly object _syncConfirmacion = new object();
        private static readonly object _syncPendientes = new object();
        private static OperadorAutenticado _actual;
        private static long _generacionSesion;
        private static DateTime _ultimaActividadUtc = DateTime.MinValue;
        private static DateTime _ultimaRenovacionServidorUtc = DateTime.MinValue;
        private static DateTime _ultimaVerificacionServidorUtc = DateTime.MinValue;
        private static DateTime _inicioSesionUtc = DateTime.MinValue;
        private static string _motivoFinSesion;
        private static string _ultimoMotivoCierre;
        private static Func<DateTime> _proveedorRelojUtc = () => DateTime.UtcNow;

        private static TimeSpan _timeoutRevocacion = TimeoutRevocacionPorDefecto;
        private static TimeSpan _intervaloRenovacion = IntervaloRenovacionPorDefecto;
        private static string _rutaArchivoPendientesPersonalizada;
        private static readonly Dictionary<string, DateTime> _pendientesMemoria =
            new Dictionary<string, DateTime>(StringComparer.OrdinalIgnoreCase);

        public static event EventHandler<OperadorAutenticado> SesionCambiada;

        internal static DateTime ObtenerAhoraUtc()
        {
            Func<DateTime> proveedor;
            lock (_sync)
            {
                proveedor = _proveedorRelojUtc;
            }

            return proveedor != null ? proveedor() : DateTime.UtcNow;
        }

        internal static void ConfigurarRelojUtc(Func<DateTime> proveedorRelojUtc)
        {
            lock (_sync)
            {
                _proveedorRelojUtc = proveedorRelojUtc ?? (() => DateTime.UtcNow);
            }
        }

        internal static void RestablecerRelojPorDefecto()
        {
            lock (_sync)
            {
                _proveedorRelojUtc = () => DateTime.UtcNow;
            }
        }

        internal static TimeSpan TimeoutRevocacionServidor
        {
            get
            {
                lock (_sync)
                {
                    return _timeoutRevocacion;
                }
            }
            set
            {
                lock (_sync)
                {
                    _timeoutRevocacion = value > TimeSpan.Zero ? value : TimeoutRevocacionPorDefecto;
                }
            }
        }

        internal static TimeSpan IntervaloRenovacionServidor
        {
            get
            {
                lock (_sync)
                {
                    return _intervaloRenovacion;
                }
            }
            set
            {
                lock (_sync)
                {
                    _intervaloRenovacion = value >= TimeSpan.Zero ? value : IntervaloRenovacionPorDefecto;
                }
            }
        }

        /// <summary>Seam de pruebas para aislar el archivo en disco de tokens pendientes de revocación.</summary>
        internal static string RutaArchivoPendientesRevocacion
        {
            get
            {
                lock (_syncPendientes)
                {
                    return _rutaArchivoPendientesPersonalizada;
                }
            }
            set
            {
                lock (_syncPendientes)
                {
                    _rutaArchivoPendientesPersonalizada = string.IsNullOrWhiteSpace(value) ? null : value.Trim();
                }
            }
        }

        public static OperadorAutenticado Actual
        {
            get
            {
                lock (_sync)
                {
                    return _actual;
                }
            }
        }

        /// <summary>
        /// Número de la sesión actual: cambia al iniciar o cerrar sesión, aunque vuelva a entrar el mismo operador, y se conserva
        /// al cambiar su rol o su clave. Sirve para descartar el resultado de una consulta que pidió una sesión anterior.
        /// </summary>
        public static long Generacion
        {
            get
            {
                lock (_sync)
                {
                    return _generacionSesion;
                }
            }
        }

        /// <summary>Operador y número de la sesión actual, leídos a la vez.</summary>
        internal static OperadorAutenticado ObtenerActual(out long generacion)
        {
            lock (_sync)
            {
                generacion = _generacionSesion;
                return _actual;
            }
        }

        public static bool EstaAutenticado
        {
            get
            {
                lock (_sync)
                {
                    return _actual != null;
                }
            }
        }

        public static DateTime UltimaActividadUtc
        {
            get
            {
                lock (_sync)
                {
                    return _ultimaActividadUtc;
                }
            }
        }

        internal static void Iniciar(OperadorAutenticado operador, DateTime? ahoraUtc = null, bool conservarInicioSesion = false)
        {
            if (operador == null)
            {
                throw new ArgumentNullException(nameof(operador));
            }

            DateTime marca = ahoraUtc ?? ObtenerAhoraUtc();
            lock (_syncConfirmacion)
            lock (_sync)
            {
                // Solo una reemisión de la MISMA sesión (p. ej. tras cambiar la clave propia) conserva el tope absoluto;
                // un inicio de sesión nuevo siempre lo reinicia.
                bool mismaSesion = conservarInicioSesion && _actual != null && _actual.Id == operador.Id && _inicioSesionUtc != DateTime.MinValue && _motivoFinSesion == null;
                _actual = operador;
                _ultimaActividadUtc = marca;
                _ultimaRenovacionServidorUtc = marca;
                _ultimaVerificacionServidorUtc = marca;
                if (!mismaSesion)
                {
                    _inicioSesionUtc = marca;
                    _generacionSesion++;
                }

                _motivoFinSesion = null;
                _ultimoMotivoCierre = null;
            }

            NotificarCambio(operador);
        }

        /// <summary>Con <paramref name="generacionEsperada"/>, solo cambia esa sesión; devuelve null si ya no es la actual.</summary>
        internal static OperadorAutenticado ActualizarRolEnSesion(string nuevoRol, long? generacionEsperada = null)
        {
            OperadorAutenticado actualizado = null;
            lock (_syncConfirmacion)
            lock (_sync)
            {
                if (_actual == null || (generacionEsperada.HasValue && _generacionSesion != generacionEsperada.Value))
                {
                    return null;
                }

                actualizado = new OperadorAutenticado(
                    _actual.Id,
                    _actual.Usuario,
                    _actual.NombreCompleto,
                    nuevoRol,
                    _actual.InicioSesionUtc,
                    _actual.RequiereCambioClave,
                    _actual.TokenSesionServidor);
                _actual = actualizado;
            }

            NotificarCambio(actualizado);
            return actualizado;
        }

        /// <summary>
        /// Cierra en el servidor la sesión asociada al token de 32 bytes. Lo configura
        /// <see cref="ServicioOperadores"/> al abrir una sesión de servidor.
        /// </summary>
        internal static Action<byte[]> CerradorSesionServidor { get; set; }

        /// <summary>
        /// Cierra en el servidor una sesión pendiente mediante su SHA-256 (32 bytes), sin exponer el token en disco.
        /// </summary>
        internal static Action<byte[]> CerradorHashSesionServidor { get; set; }

        /// <summary>
        /// Renueva en el servidor la ventana deslizante (12 minutos) del token activo; devuelve false si el servidor ya no la reconoce.
        /// </summary>
        internal static Func<byte[], bool> RenovadorSesionServidor { get; set; }

        /// <summary>
        /// Comprueba en el servidor que el token activo sigue vigente SIN renovar ExpiraUtc ni UltimaActividadUtc;
        /// devuelve false si el servidor ya no la reconoce. Usado por ValidarSinRenovar (huella y refrescos).
        /// </summary>
        internal static Func<byte[], bool> VerificadorVigenciaSesionServidor { get; set; }

        /// <summary>
        /// Motivo por el que la sesión dejó de ser válida (inactividad, rechazo del servidor o tope de 12 h);
        /// null mientras siga vigente. La app lo muestra al bloquear con el mismo flujo que la inactividad.
        /// </summary>
        public static string MotivoFinSesion
        {
            get
            {
                lock (_sync)
                {
                    return _motivoFinSesion;
                }
            }
        }

        /// <summary>
        /// Motivo con el que terminó la última sesión cerrada (null si se cerró sin motivo, p. ej. por inactividad local o cierre manual).
        /// <see cref="Cerrar"/> borra <see cref="MotivoFinSesion"/> antes de avisar del cambio; este valor sobrevive para que los
        /// manejadores de SesionCambiada(null) puedan mostrarlo. Se limpia al iniciar una sesión nueva.
        /// </summary>
        public static string UltimoMotivoCierre
        {
            get
            {
                lock (_sync)
                {
                    return _ultimoMotivoCierre;
                }
            }
        }

        /// <summary>Registra el motivo de fin de la sesión actual (si no tiene ya uno) antes de cerrarla.</summary>
        internal static void MarcarMotivoFin(string motivo)
        {
            lock (_sync)
            {
                if (_actual != null && _motivoFinSesion == null)
                {
                    _motivoFinSesion = motivo;
                }
            }
        }

        public static void Cerrar()
        {
            CerrarInterno(null, null, null);
        }

        /// <summary>
        /// Cierra la sesión de este puesto sin esperar a SQL. Devuelve la revocación en el servidor, que nunca lanza, para ejecutarla en
        /// segundo plano. El token queda anotado como pendiente desde antes de intentarlo: si falla o la aplicación termina a medias, se
        /// reintenta como cualquier otra revocación pendiente (#125).
        /// </summary>
        internal static Action CerrarSinRevocar()
        {
            Action revocar = () => { };
            CerrarInterno(null, null, null, (cerrador, token) =>
            {
                string pendiente = RegistrarPendienteRevocacion(token);
                byte[] copia = (byte[])token.Clone();
                revocar = () =>
                {
                    try
                    {
                        cerrador(copia);
                        EliminarPendientes(new List<string> { pendiente }, ObtenerAhoraUtc());
                    }
                    catch
                    {
                        // Sigue pendiente: se reintenta en el siguiente inicio de sesión o arranque.
                    }
                    finally
                    {
                        Array.Clear(copia, 0, copia.Length);
                    }
                };
            });
            return revocar;
        }

        /// <summary>
        /// Devuelve la generación de la sesión actual si sigue correspondiendo al operador indicado; 0 si ya cerró o cambió.
        /// </summary>
        internal static long ObtenerGeneracionSiCoincide(OperadorAutenticado esperado)
        {
            if (esperado == null)
            {
                return 0;
            }

            lock (_sync)
            {
                if (_actual == null || _actual.Id != esperado.Id)
                {
                    return 0;
                }

                return _generacionSesion;
            }
        }

        /// <summary>
        /// Comprueba atómicamente en memoria si la misma sesión (operador y generación) sigue abierta y si ya venció por inactividad o tope absoluto.
        /// </summary>
        internal static bool EsSesionActual(
            OperadorAutenticado esperado,
            long generacionEsperada,
            out OperadorAutenticado actual,
            out bool estaInactiva,
            out string motivoCierre)
        {
            DateTime referencia = ObtenerAhoraUtc();
            lock (_sync)
            {
                actual = _actual;
                motivoCierre = _motivoFinSesion ?? _ultimoMotivoCierre;
                if (_actual == null || esperado == null || generacionEsperada <= 0 || _generacionSesion != generacionEsperada || _actual.Id != esperado.Id)
                {
                    estaInactiva = false;
                    return false;
                }

                estaInactiva = SesionFinalizadaEnBloqueo(referencia, TiempoInactividadPorDefecto);
                motivoCierre = _motivoFinSesion ?? _ultimoMotivoCierre;
                return true;
            }
        }

        internal enum EstadoConfirmacionSesion
        {
            Confirmada = 0,
            SesionCerradaOCambiada = 1,
            SesionInactiva = 2,
            PermisoDenegado = 3
        }

        /// <summary>
        /// Mantiene el bloqueo de confirmación (_syncConfirmacion) durante la comprobación final y la confirmación
        /// (<paramref name="confirmar"/>, p. ej. <c>tx.Commit()</c>) para eliminar la ventana de carrera
        /// entre <see cref="Cerrar"/> y el COMMIT (#47/#68). El COMMIT se ejecuta sin _sync: si SQL se corta y tarda en
        /// agotar su tiempo de espera, la UI puede seguir leyendo la sesión y registrando actividad; solo esperan
        /// <see cref="Cerrar"/>, <see cref="Iniciar"/> y el cambio de rol (como máximo el Connect Timeout de la cadena).
        /// Nunca invoca revocación SQL ni eventos UI dentro del bloqueo: si la sesión dejó de ser válida, libera
        /// el bloqueo y devuelve el motivo para que el llamador revierta la transacción SQL ANTES de cerrar/auditar.
        /// </summary>
        internal static EstadoConfirmacionSesion EjecutarConfirmacionSiSesionVigente(
            OperadorAutenticado esperado,
            long generacionEsperada,
            Func<OperadorAutenticado, bool> validarPermiso,
            Action confirmar,
            out OperadorAutenticado actual,
            out string motivoCierre)
        {
            if (confirmar == null)
            {
                throw new ArgumentNullException(nameof(confirmar));
            }

            lock (_syncConfirmacion)
            {
                // La hora se toma tras esperar a otra confirmación en curso, para no evaluar la inactividad con un valor atrasado.
                DateTime referencia = ObtenerAhoraUtc();
                lock (_sync)
                {
                    actual = _actual;
                    motivoCierre = _motivoFinSesion ?? _ultimoMotivoCierre;
                    if (_actual == null || esperado == null || generacionEsperada <= 0 || _generacionSesion != generacionEsperada || _actual.Id != esperado.Id)
                    {
                        return EstadoConfirmacionSesion.SesionCerradaOCambiada;
                    }

                    if (SesionFinalizadaEnBloqueo(referencia, TiempoInactividadPorDefecto))
                    {
                        motivoCierre = _motivoFinSesion ?? _ultimoMotivoCierre;
                        return EstadoConfirmacionSesion.SesionInactiva;
                    }

                    if (validarPermiso != null && !validarPermiso(_actual))
                    {
                        return EstadoConfirmacionSesion.PermisoDenegado;
                    }
                }

                confirmar();
                return EstadoConfirmacionSesion.Confirmada;
            }
        }

        /// <summary>
        /// Cierra la sesión actual de forma atómica únicamente si sigue siendo exactamente la misma generación y operador.
        /// </summary>
        internal static bool CerrarSiCoincideGeneracion(OperadorAutenticado esperado, long generacionEsperada, string motivoFin)
        {
            if (esperado == null || generacionEsperada <= 0)
            {
                return false;
            }

            return CerrarInterno(generacionEsperada, esperado.Id, motivoFin);
        }

        private static bool CerrarInterno(long? generacionEsperada, long? operadorIdEsperado, string motivoSiNoTiene, Action<Action<byte[]>, byte[]> diferirRevocacion = null)
        {
            byte[] tokenServidor = null;
            TimeSpan timeout;
            // Espera a un COMMIT en curso: la sesión no puede cerrarse entre la comprobación final y la confirmación.
            lock (_syncConfirmacion)
            lock (_sync)
            {
                bool habiaSesion = _actual != null;
                if (generacionEsperada.HasValue)
                {
                    if (!habiaSesion || _generacionSesion != generacionEsperada.Value || _actual.Id != operadorIdEsperado.Value)
                    {
                        return false;
                    }

                    if (_motivoFinSesion == null && !string.IsNullOrWhiteSpace(motivoSiNoTiene))
                    {
                        _motivoFinSesion = motivoSiNoTiene;
                    }
                }

                tokenServidor = habiaSesion ? _actual.TokenSesionServidor : null;
                _actual = null;
                _ultimaActividadUtc = DateTime.MinValue;
                _ultimaRenovacionServidorUtc = DateTime.MinValue;
                _ultimaVerificacionServidorUtc = DateTime.MinValue;
                _inicioSesionUtc = DateTime.MinValue;
                // Un segundo Cerrar() concurrente (sin sesión) no debe borrar el motivo que dejó el primero.
                if (habiaSesion)
                {
                    _ultimoMotivoCierre = _motivoFinSesion;
                    _generacionSesion++;
                }

                _motivoFinSesion = null;
                timeout = _timeoutRevocacion;
            }

            Action<byte[]> cerrador = CerradorSesionServidor;
            if (tokenServidor != null && cerrador != null && diferirRevocacion != null)
            {
                diferirRevocacion(cerrador, tokenServidor);
            }
            else if (tokenServidor != null && cerrador != null)
            {
                bool revocado = IntentarEjecutarConTimeout(() => cerrador(tokenServidor), timeout);
                if (!revocado)
                {
                    RegistrarPendienteRevocacion(tokenServidor);
                }
            }

            if (tokenServidor != null)
            {
                Array.Clear(tokenServidor, 0, tokenServidor.Length);
            }

            NotificarCambio(null);
            return true;
        }

        /// <summary>
        /// Reintenta revocar en el servidor cualquier sesión cuyo cierre previo falló o agotó el tiempo de espera.
        /// Devuelve el número de tokens revocados en este intento.
        /// </summary>
        internal static int ReintentarRevocacionesPendientes(Action<byte[]> cerradorHash = null)
        {
            Action<byte[]> ejecutor = cerradorHash ?? CerradorHashSesionServidor;
            if (ejecutor == null)
            {
                return 0;
            }

            TimeSpan timeout = TimeoutRevocacionServidor;
            DateTime ahoraUtc = ObtenerAhoraUtc();
            int revocados = 0;

            List<KeyValuePair<string, byte[]>> pendientes = ObtenerPendientesSnapshot(ahoraUtc);
            if (pendientes.Count == 0)
            {
                return 0;
            }

            List<string> exitosos = new List<string>();
            for (int i = 0; i < pendientes.Count; i++)
            {
                KeyValuePair<string, byte[]> entrada = pendientes[i];
                if (IntentarEjecutarConTimeout(() => ejecutor(entrada.Value), timeout))
                {
                    exitosos.Add(entrada.Key);
                    revocados++;
                }
                else
                {
                    // Si SQL sigue caído o agotó tiempo, detener esta pasada y conservar el resto para el siguiente inicio/conexión.
                    break;
                }
            }

            if (exitosos.Count > 0)
            {
                EliminarPendientes(exitosos, ahoraUtc);
            }

            return revocados;
        }

        internal static int ContarPendientesRevocacion()
        {
            return ObtenerPendientesSnapshot(ObtenerAhoraUtc()).Count;
        }

        internal static void LimpiarPendientesRevocacionEnMemoriaYDisco(bool borrarArchivo = true)
        {
            lock (_syncPendientes)
            {
                _pendientesMemoria.Clear();
                if (borrarArchivo)
                {
                    string ruta = ObtenerRutaArchivoPendientes();
                    try
                    {
                        if (!string.IsNullOrWhiteSpace(ruta) && File.Exists(ruta))
                        {
                            File.Delete(ruta);
                        }
                    }
                    catch
                    {
                        // Ignorar errores de limpieza de archivo temporal/local.
                    }
                }
            }
        }

        /// <summary>
        /// Limpia únicamente la caché en memoria (conservando el archivo en disco) para simular un reinicio de la app en pruebas.
        /// </summary>
        internal static void LimpiarSoloMemoriaPendientesParaPruebas()
        {
            lock (_syncPendientes)
            {
                _pendientesMemoria.Clear();
            }
        }

        /// <summary>
        /// Renueva la marca de última actividad ÚNICAMENTE si la sesión sigue vigente.
        /// Si la sesión ya venció por inactividad, NO renueva el reloj y devuelve false.
        /// Periódicamente extiende también la expiración deslizante de 10 minutos en SQL Server.
        /// </summary>
        public static bool RegistrarActividad(DateTime? ahoraUtc = null, TimeSpan? limite = null)
        {
            return RegistrarActividad(ahoraUtc, limite, null);
        }

        /// <summary>Con <paramref name="generacionEsperada"/>, solo cuenta para esa sesión; false si ya no es la actual.</summary>
        internal static bool RegistrarActividad(DateTime? ahoraUtc, TimeSpan? limite, long? generacionEsperada)
        {
            TimeSpan umbral = limite ?? TiempoInactividadPorDefecto;
            if (umbral <= TimeSpan.Zero)
            {
                throw new ArgumentOutOfRangeException(nameof(limite), "El tiempo de inactividad debe ser mayor a cero.");
            }

            DateTime marca = ahoraUtc ?? ObtenerAhoraUtc();
            byte[] tokenARenovar = null;
            TimeSpan timeout;
            long generacion;
            lock (_sync)
            {
                generacion = _generacionSesion;
                if (_actual == null || (generacionEsperada.HasValue && generacion != generacionEsperada.Value))
                {
                    return false;
                }

                if (SesionFinalizadaEnBloqueo(marca, umbral))
                {
                    return false;
                }

                _ultimaActividadUtc = marca;
                timeout = _timeoutRevocacion;
                tokenARenovar = TokenARenovarSegunIntervalo(marca);
            }

            return ConsultarServidorConToken(RenovadorSesionServidor, tokenARenovar, timeout, generacion);
        }

        /// <summary>
        /// Comprueba en el servidor que la sesión sigue vigente (mismo intervalo de verificación, mismo tiempo de espera y mismo
        /// motivo de fin que <see cref="RegistrarActividad"/>) pero NO cuenta como actividad del operador ni renueva la ventana
        /// deslizante en SQL Server (<c>ExpiraUtc</c> / <c>UltimaActividadUtc</c>): invoca <see cref="VerificadorVigenciaSesionServidor"/>
        /// y nunca <see cref="RenovadorSesionServidor"/>. Para lecturas automáticas (huella, refrescos) que deben detectar una revocación
        /// hecha en otro puesto sin alargar los 10 minutos locales ni los 12 minutos del servidor. Devuelve false si no hay sesión,
        /// si ya terminó en bloqueo local o si el servidor ya no la reconoce; un fallo transitorio (SQL caído o tiempo agotado) no la invalida.
        /// </summary>
        public static bool VerificarVigenciaServidor(DateTime? ahoraUtc = null)
        {
            return VerificarVigenciaServidor(ahoraUtc, null);
        }

        /// <summary>Con <paramref name="generacionEsperada"/>, solo consulta por esa sesión; false si ya no es la actual.</summary>
        internal static bool VerificarVigenciaServidor(DateTime? ahoraUtc, long? generacionEsperada)
        {
            DateTime marca = ahoraUtc ?? ObtenerAhoraUtc();
            byte[] tokenAVerificar = null;
            TimeSpan timeout;
            long generacion;
            lock (_sync)
            {
                generacion = _generacionSesion;
                if (_actual == null || (generacionEsperada.HasValue && generacion != generacionEsperada.Value))
                {
                    return false;
                }

                if (SesionFinalizadaEnBloqueo(marca, TiempoInactividadPorDefecto))
                {
                    return false;
                }

                timeout = _timeoutRevocacion;
                tokenAVerificar = TokenAVerificarSegunIntervalo(marca);
            }

            return ConsultarServidorConToken(VerificadorVigenciaSesionServidor, tokenAVerificar, timeout, generacion);
        }

        // Debe llamarse dentro de lock (_sync) con una sesión abierta: devuelve el token solo si toca renovar según el intervalo.
        private static byte[] TokenARenovarSegunIntervalo(DateTime marca)
        {
            if (_actual.TieneSesionServidor &&
                (_ultimaRenovacionServidorUtc == DateTime.MinValue || (marca - _ultimaRenovacionServidorUtc) >= _intervaloRenovacion))
            {
                _ultimaRenovacionServidorUtc = marca;
                _ultimaVerificacionServidorUtc = marca;
                return _actual.TokenSesionServidor;
            }

            return null;
        }

        // Debe llamarse dentro de lock (_sync) con una sesión abierta: devuelve el token para consulta de solo lectura
        // sin avanzar _ultimaRenovacionServidorUtc (para que una lectura de huella no retrase una renovación real posterior).
        private static byte[] TokenAVerificarSegunIntervalo(DateTime marca)
        {
            DateTime ultimaMarca = _ultimaVerificacionServidorUtc >= _ultimaRenovacionServidorUtc
                ? _ultimaVerificacionServidorUtc
                : _ultimaRenovacionServidorUtc;

            if (_actual.TieneSesionServidor &&
                (ultimaMarca == DateTime.MinValue || (marca - ultimaMarca) >= _intervaloRenovacion))
            {
                _ultimaVerificacionServidorUtc = marca;
                return _actual.TokenSesionServidor;
            }

            return null;
        }

        // generacion: la sesión a la que pertenece el token. Mientras responde el servidor puede haberse abierto otra, que no se toca.
        private static bool ConsultarServidorConToken(Func<byte[], bool> accionServidor, byte[] token, TimeSpan timeout, long generacion)
        {
            if (token != null && accionServidor != null)
            {
                bool? vigenteEnServidor;
                try
                {
                    vigenteEnServidor = IntentarRenovarConTimeout(accionServidor, token, timeout);
                }
                finally
                {
                    Array.Clear(token, 0, token.Length);
                }

                // false definitivo del servidor (sesión cerrada, caducada, cuenta inactiva o tope de 12 h): la sesión
                // termina de inmediato y la app la bloquea con el mismo flujo que la inactividad. Un fallo transitorio
                // (timeout o SQL caído) no la invalida: el servidor seguirá decidiendo en cada operación sensible.
                if (vigenteEnServidor == false)
                {
                    lock (_sync)
                    {
                        if (_actual != null && _generacionSesion == generacion && _motivoFinSesion == null)
                        {
                            _motivoFinSesion = MotivoFinServidor;
                        }
                    }

                    return false;
                }
            }
            else if (token != null)
            {
                Array.Clear(token, 0, token.Length);
            }

            return true;
        }

        public static bool EstaInactiva(TimeSpan? limite = null, DateTime? ahoraUtc = null)
        {
            TimeSpan umbral = limite ?? TiempoInactividadPorDefecto;
            if (umbral <= TimeSpan.Zero)
            {
                throw new ArgumentOutOfRangeException(nameof(limite), "El tiempo de inactividad debe ser mayor a cero.");
            }

            DateTime referencia = ahoraUtc ?? ObtenerAhoraUtc();
            lock (_sync)
            {
                if (_actual == null)
                {
                    return false;
                }

                return SesionFinalizadaEnBloqueo(referencia, umbral);
            }
        }

        /// <summary>
        /// Establece temporalmente una sesión (internal para pruebas del mismo ensamblado) y restaura el estado previo al disponer.
        /// </summary>
        internal static IDisposable UsarContextoTemporal(OperadorAutenticado operador, DateTime? ahoraUtc = null)
        {
            OperadorAutenticado previo;
            DateTime actividadPrevia;
            DateTime renovacionPrevia;
            DateTime verificacionPrevia;
            DateTime inicioPrevio;
            string motivoPrevio;
            long generacionPrevia;
            DateTime marca = ahoraUtc ?? ObtenerAhoraUtc();

            lock (_sync)
            {
                previo = _actual;
                actividadPrevia = _ultimaActividadUtc;
                renovacionPrevia = _ultimaRenovacionServidorUtc;
                verificacionPrevia = _ultimaVerificacionServidorUtc;
                inicioPrevio = _inicioSesionUtc;
                motivoPrevio = _motivoFinSesion;
                generacionPrevia = _generacionSesion;
                _actual = operador;
                _ultimaActividadUtc = operador != null ? marca : DateTime.MinValue;
                _ultimaRenovacionServidorUtc = operador != null ? marca : DateTime.MinValue;
                _ultimaVerificacionServidorUtc = operador != null ? marca : DateTime.MinValue;
                _inicioSesionUtc = operador != null ? marca : DateTime.MinValue;
                _motivoFinSesion = null;
                _generacionSesion++;
            }

            return new AlcanceSesionTemporal(previo, actividadPrevia, renovacionPrevia, verificacionPrevia, inicioPrevio, motivoPrevio, generacionPrevia);
        }

        /// <summary>
        /// Debe invocarse con <c>_sync</c> tomado. Devuelve true si la sesión ya no es válida: rechazo del servidor,
        /// tope absoluto de 12 h o inactividad, y fija el motivo correspondiente.
        /// </summary>
        private static bool SesionFinalizadaEnBloqueo(DateTime referencia, TimeSpan umbral)
        {
            if (_motivoFinSesion != null)
            {
                return true;
            }

            if (_inicioSesionUtc != DateTime.MinValue && (referencia - _inicioSesionUtc) >= DuracionMaximaSesion)
            {
                _motivoFinSesion = MotivoFinTopeAbsoluto;
                return true;
            }

            if ((referencia - _ultimaActividadUtc) >= umbral)
            {
                return true;
            }

            return false;
        }

        private static bool? IntentarRenovarConTimeout(Func<byte[], bool> renovador, byte[] token, TimeSpan timeout)
        {
            byte[] copia = (byte[])token.Clone();
            try
            {
                Task<bool> tarea = Task.Run(() => renovador(copia));
                if (!tarea.Wait(timeout))
                {
                    return null;
                }

                return tarea.Result;
            }
            catch
            {
                return null;
            }
        }

        private static bool IntentarEjecutarConTimeout(Action accion, TimeSpan timeout)
        {
            try
            {
                Task tarea = Task.Run(accion);
                if (!tarea.Wait(timeout))
                {
                    return false;
                }

                return !tarea.IsFaulted && !tarea.IsCanceled;
            }
            catch
            {
                return false;
            }
        }

        // Devuelve el SHA-256 anotado (null si el token no es válido).
        private static string RegistrarPendienteRevocacion(byte[] tokenServidor)
        {
            if (tokenServidor == null || tokenServidor.Length != 32)
            {
                return null;
            }

            string hashHex;
            using (SHA256 sha = SHA256.Create())
            {
                byte[] hash = sha.ComputeHash(tokenServidor);
                hashHex = BytesAHex(hash);
            }

            DateTime ahoraUtc = ObtenerAhoraUtc();
            ModificarPendientes(ahoraUtc, () =>
            {
                if (_pendientesMemoria.Count >= MaxPendientesRevocacion && !_pendientesMemoria.ContainsKey(hashHex))
                {
                    string masAntiguo = null;
                    DateTime minFecha = DateTime.MaxValue;
                    foreach (KeyValuePair<string, DateTime> kv in _pendientesMemoria)
                    {
                        if (kv.Value < minFecha)
                        {
                            minFecha = kv.Value;
                            masAntiguo = kv.Key;
                        }
                    }

                    if (masAntiguo != null)
                    {
                        _pendientesMemoria.Remove(masAntiguo);
                    }
                }

                _pendientesMemoria[hashHex] = ahoraUtc;
            });

            return hashHex;
        }

        /// <summary>Lo que se espera a otra instancia de la aplicación que esté escribiendo los pendientes (seam de pruebas).</summary>
        internal static TimeSpan EsperaOtraInstanciaPendientes { get; set; } = TimeSpan.FromMilliseconds(300);

        /// <summary>Pone el archivo temporal (primer argumento) en el lugar del de pendientes (seam de pruebas).</summary>
        internal static Action<string, string> PublicarPendientes { get; set; } = SustituirArchivo;

        // Leer, cambiar y guardar con las demás instancias fuera: si no, la última en escribir borraría lo que otra anotó entretanto. Si no
        // se consigue a tiempo, o no se pudo leer lo que hay, el cambio queda en memoria y se guarda con el siguiente (#125).
        private static void ModificarPendientes(DateTime ahoraUtc, Action cambio)
        {
            lock (_syncPendientes)
            {
                using (FileStream exclusion = TomarExclusionPendientes(ObtenerRutaArchivoPendientes()))
                {
                    bool leido = CargarArchivoPendientesEnBloqueo(ahoraUtc);
                    PurgarPendientesExpiradosEnBloqueo(ahoraUtc);
                    cambio();
                    if (exclusion != null && leido)
                    {
                        GuardarArchivoPendientesEnBloqueo();
                    }
                }
            }
        }

        // Un archivo vacío que solo una instancia puede tener abierto; Windows lo suelta también si el proceso termina de golpe.
        private static FileStream TomarExclusionPendientes(string ruta)
        {
            if (string.IsNullOrWhiteSpace(ruta))
            {
                return null;
            }

            Stopwatch espera = Stopwatch.StartNew();
            while (true)
            {
                try
                {
                    string dir = Path.GetDirectoryName(ruta);
                    if (!string.IsNullOrWhiteSpace(dir))
                    {
                        Directory.CreateDirectory(dir);
                    }

                    return new FileStream(ruta + ".lock", FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None);
                }
                catch (IOException) when (espera.Elapsed < EsperaOtraInstanciaPendientes)
                {
                    Thread.Sleep(20);
                }
                catch
                {
                    return null;
                }
            }
        }

        private static List<KeyValuePair<string, byte[]>> ObtenerPendientesSnapshot(DateTime ahoraUtc)
        {
            List<KeyValuePair<string, byte[]>> lista = new List<KeyValuePair<string, byte[]>>();
            lock (_syncPendientes)
            {
                CargarArchivoPendientesEnBloqueo(ahoraUtc);
                if (PurgarPendientesExpiradosEnBloqueo(ahoraUtc))
                {
                    ModificarPendientes(ahoraUtc, () => { });
                }

                foreach (KeyValuePair<string, DateTime> kv in _pendientesMemoria)
                {
                    byte[] bytes;
                    if (TryHexABytes(kv.Key, out bytes) && bytes.Length == 32)
                    {
                        lista.Add(new KeyValuePair<string, byte[]>(kv.Key, bytes));
                    }
                }
            }

            return lista;
        }

        private static void EliminarPendientes(List<string> hashesHex, DateTime ahoraUtc)
        {
            ModificarPendientes(ahoraUtc, () =>
            {
                for (int i = 0; i < hashesHex.Count; i++)
                {
                    _pendientesMemoria.Remove(hashesHex[i]);
                }
            });
        }

        private static string ObtenerRutaArchivoPendientes()
        {
            if (!string.IsNullOrWhiteSpace(_rutaArchivoPendientesPersonalizada))
            {
                return _rutaArchivoPendientesPersonalizada;
            }

            try
            {
                string localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
                if (string.IsNullOrWhiteSpace(localAppData))
                {
                    return null;
                }

                return Path.Combine(localAppData, "SistemaGimnasio", "sesiones_pendientes_revocar.txt");
            }
            catch
            {
                return null;
            }
        }

        // Temporales que dejó una instancia que terminó antes de publicarlos: se leen como el propio archivo y el siguiente guardado los borra.
        private static string[] TemporalesPendientes(string ruta)
        {
            string dir = Path.GetDirectoryName(ruta);
            return Directory.Exists(dir) ? Directory.GetFiles(dir, Path.GetFileName(ruta) + ".*.tmp") : new string[0];
        }

        // Sin impedir que otra instancia lo sustituya mientras se lee.
        private static string[] LeerLineasPendientes(string ruta)
        {
            using (StreamReader lector = new StreamReader(new FileStream(ruta, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)))
            {
                return lector.ReadToEnd().Split('\n');
            }
        }

        // Devuelve false si hay algo que no se pudo leer: guardar entonces lo borraría.
        private static bool CargarArchivoPendientesEnBloqueo(DateTime ahoraUtc)
        {
            string ruta = ObtenerRutaArchivoPendientes();
            if (string.IsNullOrWhiteSpace(ruta))
            {
                return true;
            }

            try
            {
                List<string> lineas = new List<string>();
                if (File.Exists(ruta))
                {
                    lineas.AddRange(LeerLineasPendientes(ruta));
                }

                foreach (string temporal in TemporalesPendientes(ruta))
                {
                    lineas.AddRange(LeerLineasPendientes(temporal));
                }

                for (int i = 0; i < lineas.Count; i++)
                {
                    string linea = (lineas[i] ?? string.Empty).Trim();
                    if (linea.Length == 0) continue;

                    string[] partes = linea.Split('|');
                    string hex = partes[0].Trim();
                    byte[] bytes;
                    if (!TryHexABytes(hex, out bytes) || bytes.Length != 32)
                    {
                        continue;
                    }

                    DateTime marca = ahoraUtc;
                    if (partes.Length >= 2)
                    {
                        DateTime parsed;
                        if (DateTime.TryParseExact(
                            partes[1].Trim(),
                            "O",
                            CultureInfo.InvariantCulture,
                            DateTimeStyles.AdjustToUniversal | DateTimeStyles.AssumeUniversal,
                            out parsed))
                        {
                            marca = DateTime.SpecifyKind(parsed, DateTimeKind.Utc);
                        }
                    }

                    if ((ahoraUtc - marca) <= AntiguedadMaximaPendiente && !_pendientesMemoria.ContainsKey(hex))
                    {
                        _pendientesMemoria[hex] = marca;
                    }
                }

                return true;
            }
            catch
            {
                // Nunca interrumpir operación por errores de E/S en el almacén auxiliar.
                return false;
            }
        }

        private static bool PurgarPendientesExpiradosEnBloqueo(DateTime ahoraUtc)
        {
            List<string> expirados = new List<string>();
            foreach (KeyValuePair<string, DateTime> kv in _pendientesMemoria)
            {
                if ((ahoraUtc - kv.Value) > AntiguedadMaximaPendiente)
                {
                    expirados.Add(kv.Key);
                }
            }

            for (int i = 0; i < expirados.Count; i++)
            {
                _pendientesMemoria.Remove(expirados[i]);
            }

            return expirados.Count > 0;
        }

        // File.Replace conserva los permisos del que ya existe.
        private static void SustituirArchivo(string temporal, string ruta)
        {
            if (File.Exists(ruta))
            {
                File.Replace(temporal, ruta, null);
            }
            else
            {
                File.Move(temporal, ruta);
            }
        }

        // Solo desde ModificarPendientes, con la exclusión tomada y todo lo que había ya leído.
        private static void GuardarArchivoPendientesEnBloqueo()
        {
            string ruta = ObtenerRutaArchivoPendientes();
            if (string.IsNullOrWhiteSpace(ruta))
            {
                return;
            }

            try
            {
                if (_pendientesMemoria.Count == 0)
                {
                    if (File.Exists(ruta))
                    {
                        File.Delete(ruta);
                    }

                    BorrarTemporalesPendientes(ruta);
                    return;
                }

                List<string> lineas = new List<string>(_pendientesMemoria.Count);
                foreach (KeyValuePair<string, DateTime> kv in _pendientesMemoria)
                {
                    lineas.Add(kv.Key + "|" + kv.Value.ToUniversalTime().ToString("O", CultureInfo.InvariantCulture));
                }

                // En un archivo aparte de la misma carpeta y de una vez: si el proceso termina a mitad, queda completo el anterior o el nuevo.
                // Si no se deja sustituir (antivirus, permisos), se escribe directamente (#125).
                try
                {
                    string temporal = ruta + "." + Guid.NewGuid().ToString("N") + ".tmp";
                    File.WriteAllLines(temporal, lineas.ToArray());
                    PublicarPendientes(temporal, ruta);
                }
                catch
                {
                    File.WriteAllLines(ruta, lineas.ToArray());
                }

                BorrarTemporalesPendientes(ruta);
            }
            catch
            {
                // Si el disco no permite escribir, las entradas siguen en memoria hasta el próximo intento.
            }
        }

        private static void BorrarTemporalesPendientes(string ruta)
        {
            foreach (string temporal in TemporalesPendientes(ruta))
            {
                File.Delete(temporal);
            }
        }

        private static string BytesAHex(byte[] data)
        {
            char[] c = new char[data.Length * 2];
            const string hexChars = "0123456789ABCDEF";
            for (int i = 0; i < data.Length; i++)
            {
                int b = data[i];
                c[i * 2] = hexChars[b >> 4];
                c[i * 2 + 1] = hexChars[b & 0xF];
            }

            return new string(c);
        }

        private static bool TryHexABytes(string hex, out byte[] bytes)
        {
            bytes = null;
            if (string.IsNullOrEmpty(hex) || (hex.Length % 2) != 0)
            {
                return false;
            }

            byte[] result = new byte[hex.Length / 2];
            for (int i = 0; i < result.Length; i++)
            {
                int hi = ValorHex(hex[i * 2]);
                int lo = ValorHex(hex[i * 2 + 1]);
                if (hi < 0 || lo < 0)
                {
                    return false;
                }

                result[i] = (byte)((hi << 4) | lo);
            }

            bytes = result;
            return true;
        }

        private static int ValorHex(char ch)
        {
            if (ch >= '0' && ch <= '9') return ch - '0';
            if (ch >= 'A' && ch <= 'F') return ch - 'A' + 10;
            if (ch >= 'a' && ch <= 'f') return ch - 'a' + 10;
            return -1;
        }

        private static void NotificarCambio(OperadorAutenticado operador)
        {
            EventHandler<OperadorAutenticado> manejador = SesionCambiada;
            if (manejador == null)
            {
                return;
            }

            foreach (Delegate suscriptor in manejador.GetInvocationList())
            {
                try
                {
                    ((EventHandler<OperadorAutenticado>)suscriptor)(null, operador);
                }
                catch
                {
                    // Aislar fallos de UI para no corromper el estado de sesión.
                }
            }
        }

        private sealed class AlcanceSesionTemporal : IDisposable
        {
            private readonly OperadorAutenticado _previo;
            private readonly DateTime _actividadPrevia;
            private readonly DateTime _renovacionPrevia;
            private readonly DateTime _verificacionPrevia;
            private readonly DateTime _inicioPrevio;
            private readonly string _motivoPrevio;
            private readonly long _generacionPrevia;
            private bool _dispuesto;

            public AlcanceSesionTemporal(OperadorAutenticado previo, DateTime actividadPrevia, DateTime renovacionPrevia, DateTime verificacionPrevia, DateTime inicioPrevio, string motivoPrevio, long generacionPrevia)
            {
                _previo = previo;
                _actividadPrevia = actividadPrevia;
                _renovacionPrevia = renovacionPrevia;
                _verificacionPrevia = verificacionPrevia;
                _inicioPrevio = inicioPrevio;
                _motivoPrevio = motivoPrevio;
                _generacionPrevia = generacionPrevia;
            }

            public void Dispose()
            {
                if (_dispuesto)
                {
                    return;
                }

                _dispuesto = true;
                lock (_sync)
                {
                    _actual = _previo;
                    _ultimaActividadUtc = _actividadPrevia;
                    _ultimaRenovacionServidorUtc = _renovacionPrevia;
                    _ultimaVerificacionServidorUtc = _verificacionPrevia;
                    _inicioSesionUtc = _inicioPrevio;
                    _motivoFinSesion = _motivoPrevio;
                    _generacionSesion = _generacionPrevia;
                }
            }
        }
    }
}
