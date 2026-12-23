using DPUruNet;
using System;
using System.Collections.Generic;
using System.Threading;
using System.Threading.Tasks;

namespace BiometricApp
{
    /// <summary>
    /// Administrador singleton del lector biométrico.
    /// Es la ÚNICA clase que habla directamente con el hardware.
    /// Los formularios solo se suscriben a sus eventos.
    /// </summary>
    public class FingerprintManager : IDisposable
    {
        #region SINGLETON

        private static FingerprintManager _instance;
        private static readonly object _lockInstance = new object();

        public static FingerprintManager Instance
        {
            get
            {
                lock (_lockInstance)
                {
                    if (_instance == null)
                        _instance = new FingerprintManager();
                    return _instance;
                }
            }
        }

        private FingerprintManager() { }

        #endregion

        #region ESTADO INTERNO

        private Reader _reader;
        private volatile bool _isOpen = false;
        private volatile bool _seHabiaAbierto = false;
        private readonly object _abriendo = new object();

        // Bandera para evitar llamadas simultáneas a CaptureAsync
        private int _capturandoFlag = 0; // 0 = libre, 1 = capturando (Interlocked)

        // Protege la petición pendiente y el lector abierto. CancelCapture no dice qué petición cancela, así que mientras se cancela o se
        // reabre el lector no se pide otra: se aplaza. Nunca se llama al SDK con el candado tomado (su callback también lo usa).
        // Orden de candados: _peticion y después _enrollFmds.
        private readonly object _peticion = new object();
        private int _numeroPeticion = 0;
        private int _numeroPidiendo = 0; // Petición cuya llamada a CaptureAsync aún no ha vuelto (0 = ninguna)
        private int _operacionesEnCurso = 0; // Cancelaciones y reaperturas
        private bool _capturaAplazada = false;
        private volatile bool _cerrado = false;
        // El callback del SDK no dice a qué petición responde, pero sí llega al lector que la aceptó. Cada apertura usa su propio objeto
        // Reader y admite una petición pendiente; si no contesta, se abre otra y lo que llegue de la anterior ya no cuenta.
        private int _apertura = 0;
        // El SDK nativo guarda un puntero al callback de cada lector al que se le pidió una muestra: no deben recogerse aunque ya estén
        // cerrados. Los que no se pudieron abrir no se guardan.
        private static readonly List<Reader> _lectoresAbiertos = new List<Reader>();

        private const int MaxReintentosOcupado = 5;
        private int _reintentosOcupado = 0;
        private int _intentoOcupado = 0;

        public enum Modo { Ninguno, Verificacion, Enrolamiento }
        private volatile Modo _modoActual = Modo.Ninguno;

        // Estado de enrolamiento
        private readonly List<Fmd> _enrollFmds = new List<Fmd>();
        private int _enrollCount = 0;
        // Intento de enrolamiento vigente (protegido por _enrollFmds). Cambia al empezar, repetir o detener: lo que quede en
        // curso de un intento anterior se descarta en vez de publicarse como si fuera del nuevo.
        private int _intentoEnrolamiento = 0;
        // Intento y modo para los que se pidió la muestra que el SDK tiene pendiente (protegidos por _peticion). Solo hay una a la vez
        // (_capturandoFlag) y no se pide otra hasta que esa termina o se reabre el lector.
        private int _intentoSolicitado = 0;
        private Modo _modoSolicitado = Modo.Ninguno;
        private const int EsperaCancelacionMs = 1000;
        public const int CAPTURAS_REQUERIDAS = 4;

        public bool IsOpen => _isOpen;
        /// <summary>El lector llegó a abrirse: si IsOpen es false, se desconectó o no se pudo reabrir.</summary>
        public bool SeHabiaAbierto => _seHabiaAbierto;
        public Modo ModoActual => _modoActual;
        public bool EstaCapturando => _capturandoFlag == 1;

        /// <summary>Número del intento de enrolamiento vigente.</summary>
        public int IntentoEnrolamiento
        {
            get { lock (_enrollFmds) { return _intentoEnrolamiento; } }
        }

        /// <summary>Seam para combinar las capturas en la plantilla final sin el SDK nativo.</summary>
        public Func<System.Collections.Generic.IEnumerable<Fmd>, Fmd> SeamCrearPlantilla { get; set; }

        /// <summary>Seams para sustituir las llamadas nativas del lector y probar el recorrido del callback del SDK.</summary>
        internal Func<Reader, Constants.ResultCode> SeamPedirMuestra { get; set; }
        internal Action SeamCancelarMuestra { get; set; }
        /// <summary>Lector conectado, o null si no hay ninguno.</summary>
        internal Func<Reader> SeamDetectarLector { get; set; }
        internal Func<Reader, Constants.ResultCode> SeamAbrirLector { get; set; }
        internal Action<Reader> SeamCerrarLector { get; set; }
        internal Func<Fid, Fmd> SeamExtraerCaracteristicas { get; set; }

        #endregion

        #region EVENTOS

        /// <summary>Progreso de enrolamiento: cuántas capturas van (1–4).</summary>
        public event EventHandler<int> EnrolamientoProgreso;

        /// <summary>Enrolamiento completado con éxito. Contiene la plantilla FMD final.</summary>
        public event EventHandler<Fmd> EnrolamientoCompleto;

        /// <summary>Error recuperable durante el enrolamiento (se reinicia automáticamente).</summary>
        public event EventHandler<string> EnrolamientoError;

        /// <summary>
        /// Una huella fue capturada en modo Verificacion.
        /// El suscriptor (UCVerifyFingerprint) hace la comparación contra la caché.
        /// </summary>
        public event EventHandler<Fmd> HuellaParaVerificar;

        /// <summary>Error general del hardware o del SDK.</summary>
        public event EventHandler<string> ErrorLector;

        /// <summary>
        /// Modo Verificacion: alguien puso el dedo pero la captura se descartó (vacía, incompleta o sin características
        /// extraíbles) y el lector reintenta. Aunque no identifica a nadie, es una lectura nueva: la vista de acceso debe
        /// invalidar la decisión pendiente de la persona anterior y limpiar el panel. El argumento es el motivo legible.
        /// </summary>
        public event EventHandler<string> CapturaDescartada;

        /// <summary>
        /// Imagen cruda capturada (bytes, ancho, alto).
        /// Se dispara en ambos modos para que el formulario muestre la vista previa.
        /// </summary>
        public event EventHandler<ImagenCapturaEventArgs> ImagenCapturada;

        public class ImagenCapturaEventArgs : EventArgs
        {
            public byte[] RawImage { get; }
            public int Width { get; }
            public int Height { get; }

            public ImagenCapturaEventArgs(byte[] raw, int width, int height)
            {
                RawImage = raw;
                Width = width;
                Height = height;
            }
        }

        #endregion

        #region INICIALIZAR / CERRAR

        /// <summary>
        /// Abre el lector físico. Llamar una sola vez al inicio de la app o al reintentar conexión.
        /// Devuelve true si el lector quedó listo, false si no hay lector o falló la apertura.
        /// Con avisar = false no notifica el fallo (reintentos automáticos).
        /// </summary>
        public bool Inicializar(bool avisar = true)
        {
            if (_isOpen) return true;

            string error;
            lock (_abriendo)
            {
                // Lo pudo abrir otro hilo mientras se esperaba.
                if (_isOpen) return true;
                error = AbrirLector();
            }

            if (error == null) return true;

            if (avisar) NotificarErrorLector(error);
            return false;
        }

        // Devuelve null, o el motivo por el que no se pudo abrir.
        private string AbrirLector()
        {
            Reader reader = null;
            try
            {
                Reader detectado = SeamDetectarLector != null ? SeamDetectarLector() : DetectarLector();
                if (detectado == null)
                {
                    return "No se encontró lector de huellas conectado.";
                }

                // ReaderCollection devuelve siempre el mismo objeto para el mismo lector: al reabrirlo, un callback de la apertura
                // anterior llegaría a los suscriptores de la nueva. Con un objeto por apertura cada uno llega a los suyos.
                reader = new Reader { Description = detectado.Description };
                var result = SeamAbrirLector != null ? SeamAbrirLector(reader) : reader.Open(Constants.CapturePriority.DP_PRIORITY_COOPERATIVE);
                if (result != Constants.ResultCode.DP_SUCCESS)
                {
                    CerrarLector(reader);
                    return "Error al abrir lector: " + result;
                }

                lock (_peticion)
                {
                    if (!_cerrado)
                    {
                        lock (_lectoresAbiertos) { _lectoresAbiertos.Add(reader); }
                        int apertura = ++_apertura;
                        reader.On_Captured += resultado => OnCaptured(apertura, resultado);
                        _reader = reader;
                        _seHabiaAbierto = true;
                        _isOpen = true;
                        return null;
                    }
                }

                CerrarLector(reader);
                return "El lector se cerró mientras se abría.";
            }
            catch (Exception ex)
            {
                CerrarLector(reader);
                return "Excepción al inicializar lector: " + ex.Message;
            }
        }

        private static Reader DetectarLector()
        {
            var readers = ReaderCollection.GetReaders();
            return readers == null || readers.Count == 0 ? null : readers[0];
        }

        private void CerrarLector(Reader reader)
        {
            if (reader == null) return;

            try
            {
                if (SeamCerrarLector != null) SeamCerrarLector(reader);
                else reader.Dispose();
            }
            catch { }
        }

        // El lector dejó de responder o se desconectó. No hace nada si esa apertura ya no es la vigente.
        private void CerrarPorFalla(int apertura, string mensaje)
        {
            Reader reader;
            lock (_peticion)
            {
                if (_cerrado || apertura != _apertura) return;
                _apertura++;
                _isOpen = false;
                _numeroPidiendo = 0;
                Interlocked.Exchange(ref _capturandoFlag, 0);
                reader = _reader;
                _reader = null;
                lock (_enrollFmds) { _modoActual = Modo.Ninguno; }
            }

            CerrarLector(reader);
            NotificarErrorLector(mensaje);
        }

        /// <summary>
        /// Libera el lector físico completamente, cancela capturas activas y desuscribe eventos.
        /// </summary>
        public void Dispose()
        {
            Reader reader;
            lock (_peticion)
            {
                // Desde aquí no se reserva ninguna petición más ni se atiende a ningún callback.
                _cerrado = true;
                _isOpen = false;
                _apertura++;
                _numeroPidiendo = 0;
                _capturaAplazada = false;
                Interlocked.Exchange(ref _capturandoFlag, 0);
                reader = _reader;
                _reader = null;
                lock (_enrollFmds) { _modoActual = Modo.Ninguno; }
            }

            if (reader != null)
            {
                try { reader.CancelCapture(); } catch { }

                // Espera mínima para permitir que termine cualquier callback en vuelo
                Thread.Sleep(150);
                CerrarLector(reader);
            }

            // Desuscribir todos los manejadores para prevenir fugas de memoria
            HuellaParaVerificar = null;
            ErrorLector = null;
            ImagenCapturada = null;
            EnrolamientoProgreso = null;
            EnrolamientoCompleto = null;
            EnrolamientoError = null;

            lock (_lockInstance)
            {
                _instance = null;
            }
        }

        #endregion

        #region MODOS

        /// <summary>
        /// Cambia a modo Verificación y arranca la captura continua.
        /// </summary>
        public void IniciarVerificacion()
        {
            if (!_isOpen) return;
            if (_modoActual != Modo.Verificacion)
            {
                CambiarModo(Modo.Verificacion);
            }

            IniciarCaptura();
        }

        // Todo cambio de modo (y repetir el enrolamiento) empieza un intento nuevo: descarta el enrolamiento en curso y cancela la
        // muestra que el SDK tenga pendiente del anterior, para que el primer toque ya cuente en el nuevo.
        // permitido se consulta con el candado tomado; si devuelve false no cambia nada.
        private bool CambiarModo(Modo modo, Func<bool> permitido = null)
        {
            lock (_enrollFmds)
            {
                if (permitido != null && !permitido()) return false;
                _enrollFmds.Clear();
                _enrollCount = 0;
                _intentoEnrolamiento++;
                _modoActual = modo;
            }

            CancelarMuestraAnterior();
            return true;
        }

        /// <summary>
        /// Vuelve a verificar tras reabrir el lector, solo si entretanto nadie lo está usando (p. ej. un alta) y sigue permitido.
        /// </summary>
        internal bool ReanudarVerificacion(Func<bool> permitido)
        {
            if (!_isOpen || !CambiarModo(Modo.Verificacion, () => _modoActual == Modo.Ninguno && permitido())) return false;

            IniciarCaptura();
            return true;
        }

        // La petición sigue ocupada hasta que llega su callback (cancelado o con una muestra ya tomada): OnCaptured la descarta por
        // ser de otro intento y pide la del vigente. Si el SDK no contesta pasada la espera, se abre de nuevo el lector.
        private void CancelarMuestraAnterior()
        {
            int numero;
            lock (_peticion)
            {
                // Si la pendiente ya es del intento vigente no hay nada que cancelar.
                if (!EstaCapturando || _intentoSolicitado == IntentoEnrolamiento) return;
                // El SDK aún no la ha aceptado: la cancela quien la está pidiendo, al volver de CaptureAsync.
                if (_numeroPidiendo == _numeroPeticion) return;
                numero = _numeroPeticion;
                _operacionesEnCurso++;
            }

            CancelarEnLector();
            TerminarOperacion();

            Task.Delay(EsperaCancelacionMs).ContinueWith(t => ReabrirSiSiguePendiente(numero));
        }

        // Pide la muestra que se aplazó mientras se cancelaba o se reabría el lector, si la hay.
        private void TerminarOperacion()
        {
            bool pedir;
            lock (_peticion)
            {
                _operacionesEnCurso--;
                pedir = _operacionesEnCurso == 0 && _capturaAplazada;
                if (pedir) _capturaAplazada = false;
            }

            if (pedir) IniciarCaptura();
        }

        // Pedir otra muestra en el mismo lector no es seguro: si el callback de la cancelada llegara después, consumiría la nueva.
        private void ReabrirSiSiguePendiente(int numero)
        {
            Reader anterior;
            Modo modoAbandonado;
            lock (_peticion)
            {
                if (_cerrado || !_isOpen || !EstaCapturando || _numeroPeticion != numero) return;
                modoAbandonado = _modoSolicitado;
                _apertura++;
                _numeroPidiendo = 0;
                Interlocked.Exchange(ref _capturandoFlag, 0);
                _operacionesEnCurso++;
                _capturaAplazada = true;
                anterior = _reader;
                _reader = null;
            }

            // Al cerrar el lector se pierde su respuesta (Reader.Dispose quita los suscriptores): no se sabrá si alguien puso el dedo.
            // Si nadie tocó, el SDK lo dice al cancelar y no se llega hasta aquí.
            NotificarCapturaDescartada("La lectura se interrumpió. Vuelva a colocar el dedo.", modoAbandonado);

            string error = ReabrirLector(anterior);
            if (error != null)
            {
                bool avisar;
                lock (_peticion)
                {
                    avisar = !_cerrado;
                    _isOpen = false;
                    lock (_enrollFmds) { _modoActual = Modo.Ninguno; }
                }

                if (avisar) NotificarErrorLector(error);
            }

            TerminarOperacion();
        }

        private string ReabrirLector(Reader anterior)
        {
            CerrarLector(anterior);

            string error = null;
            for (int intento = 0; intento < 3 && !_cerrado; intento++)
            {
                // El dispositivo puede tardar un momento en quedar libre tras cerrarlo.
                Thread.Sleep(intento == 0 ? 150 : 500);
                error = AbrirLector();
                if (error == null) return null;
            }

            return error ?? "El lector se cerró mientras se abría.";
        }

        private void CancelarEnLector()
        {
            try
            {
                if (SeamCancelarMuestra != null) SeamCancelarMuestra();
                else _reader?.CancelCapture();
            }
            catch (Exception ex)
            {
                System.Diagnostics.Debug.WriteLine("No se pudo cancelar la captura pendiente: " + ex.Message);
            }
        }

        /// <summary>
        /// Cambia a modo Enrolamiento y reinicia el conteo.
        /// Requiere 4 capturas para generar la plantilla final.
        /// </summary>
        public void IniciarEnrolamiento()
        {
            if (!_isOpen) return;

            CambiarModo(Modo.Enrolamiento);
            IniciarCaptura();
        }

        /// <summary>
        /// Detiene la captura sin destruir el lector.
        /// El lector queda listo para reanudar operaciones.
        /// </summary>
        public void Detener()
        {
            CambiarModo(Modo.Ninguno);
        }

        #endregion

        #region CAPTURA INTERNA

        public static Action SeamAlIniciarCaptura { get; set; }
        private static long _totalIniciosCaptura = 0;
        public static long TotalIniciosCaptura => Interlocked.Read(ref _totalIniciosCaptura);

        // soloIntento: el reintento programado para un intento no vale si entretanto se repitió, se detuvo o se cerró.
        private void IniciarCaptura(int? soloIntento = null)
        {
            Interlocked.Increment(ref _totalIniciosCaptura);
            try
            {
                SeamAlIniciarCaptura?.Invoke();
            }
            catch { }

            Reader reader;
            Modo modo;
            int intento, numero, apertura;
            lock (_peticion)
            {
                // El modo, el cierre y la reserva se comprueban juntos: después de detener o cerrar ya no se reserva ninguna petición.
                if (_cerrado || !_isOpen) return;
                lock (_enrollFmds)
                {
                    modo = _modoActual;
                    intento = _intentoEnrolamiento;
                }

                if (modo == Modo.Ninguno || (soloIntento.HasValue && soloIntento.Value != intento)) return;
                if (_operacionesEnCurso > 0)
                {
                    // La cancelación podría caer sobre esta muestra: se pide al terminar (TerminarOperacion).
                    _capturaAplazada = true;
                    return;
                }

                if (_reader == null) return;

                // Evitar doble llamada simultánea con Interlocked (seguro entre hilos)
                if (Interlocked.CompareExchange(ref _capturandoFlag, 1, 0) != 0) return;
                _modoSolicitado = modo;
                _intentoSolicitado = intento;
                numero = ++_numeroPeticion;
                _numeroPidiendo = numero;
                apertura = _apertura;
                reader = _reader;
            }

            Constants.ResultCode result;
            try
            {
                if (SeamPedirMuestra == null &&
                    (reader.Capabilities == null ||
                    reader.Capabilities.Resolutions == null ||
                    reader.Capabilities.Resolutions.Length == 0))
                {
                    CerrarPorFalla(apertura, "El lector biométrico no responde o fue desconectado.");
                    return;
                }

                result = SeamPedirMuestra != null
                    ? SeamPedirMuestra(reader)
                    : reader.CaptureAsync(
                        Constants.Formats.Fid.ANSI,
                        Constants.CaptureProcessing.DP_IMG_PROC_DEFAULT,
                        reader.Capabilities.Resolutions[0]);
            }
            catch (Exception ex)
            {
                if (TerminarPeticion(apertura, numero, false) && !PedirSiCambioIntento(intento))
                {
                    NotificarErrorLector("Excepción en captura: " + ex.Message);
                }
                return;
            }

            // Si entretanto se cerró o se reabrió el lector, la respuesta ya no importa.
            if (!TerminarPeticion(apertura, numero, result == Constants.ResultCode.DP_SUCCESS)) return;

            if (result == Constants.ResultCode.DP_SUCCESS)
            {
                // Se repitió, se detuvo o cambió de modo mientras el SDK aceptaba la petición.
                CancelarMuestraAnterior();
            }
            else if (result == Constants.ResultCode.DP_DEVICE_FAILURE ||
                     result == Constants.ResultCode.DP_INVALID_DEVICE)
            {
                CerrarPorFalla(apertura, "El dispositivo biométrico fue desconectado.");
            }
            else if (PedirSiCambioIntento(intento))
            {
                // El rechazo era para el intento anterior.
            }
            else if (result != Constants.ResultCode.DP_DEVICE_BUSY)
            {
                NotificarErrorLector("Error al iniciar captura: " + result);
            }
            else if (modo == Modo.Enrolamiento)
            {
                ReintentarEnrolamientoOcupado(intento);
            }
        }

        // Si se repitió o cambió de modo mientras el SDK tramitaba una petición que luego rechazó, la del intento vigente encontró la
        // bandera ocupada y nadie más va a pedirla. Se llama con la bandera ya libre.
        private bool PedirSiCambioIntento(int intento)
        {
            if (intento == IntentoEnrolamiento) return false;

            IniciarCaptura();
            return true;
        }

        // CaptureAsync ya volvió. Devuelve false si esa apertura del lector ya no es la vigente.
        private bool TerminarPeticion(int apertura, int numero, bool aceptada)
        {
            lock (_peticion)
            {
                if (_cerrado || apertura != _apertura) return false;
                if (_numeroPidiendo == numero) _numeroPidiendo = 0;
                if (aceptada) _reintentosOcupado = 0;
                else if (_numeroPeticion == numero) Interlocked.Exchange(ref _capturandoFlag, 0);
                return true;
            }
        }

        // El lector puede seguir ocupado al volver de una cancelación. La recepción ya reintenta sola (VigilanteLector); el
        // enrolamiento no tiene quien lo haga: reintenta unos segundos y, si no se libera, lo dice.
        private void ReintentarEnrolamientoOcupado(int intento)
        {
            bool agotado;
            lock (_peticion)
            {
                if (_intentoOcupado != intento)
                {
                    _intentoOcupado = intento;
                    _reintentosOcupado = 0;
                }

                agotado = ++_reintentosOcupado > MaxReintentosOcupado;
            }

            if (!agotado)
            {
                Task.Delay(EsperaCancelacionMs).ContinueWith(t => IniciarCaptura(intento));
                return;
            }

            // Solo interesa a quien está capturando: no es un error que deba borrar la decisión de la vista de acceso.
            lock (_enrollFmds)
            {
                if (_modoActual == Modo.Enrolamiento && intento == _intentoEnrolamiento)
                {
                    EnrolamientoError?.Invoke(this, "El lector sigue ocupado. Cierre otros programas que lo usen o vuelva a conectarlo y repita la captura.");
                }
            }
        }

        // false solo cuando consta que nadie puso el dedo: petición cancelada, lector ocupado o cerrado. Ante la duda, true.
        private static bool PuedeSerToque(CaptureResult captureResult)
        {
            if (captureResult == null || captureResult.Data != null) return true;

            return captureResult.Quality != Constants.CaptureQuality.DP_QUALITY_CANCELED &&
                captureResult.ResultCode != Constants.ResultCode.DP_DEVICE_BUSY &&
                captureResult.ResultCode != Constants.ResultCode.DP_DEVICE_FAILURE &&
                captureResult.ResultCode != Constants.ResultCode.DP_INVALID_DEVICE;
        }

        private void OnCaptured(int apertura, CaptureResult captureResult)
        {
            try
            {
                int intento;
                Modo modoSolicitado;
                bool pendiente;
                lock (_peticion)
                {
                    if (_cerrado) return;

                    // La muestra es del intento que la pidió, no del que esté vigente al llegar.
                    // Si es de un lector ya cerrado, al cerrarlo se invalidó la decisión: no consume la petición vigente ni pide otra.
                    if (apertura != _apertura) return;
                    pendiente = EstaCapturando;
                    intento = _intentoSolicitado;
                    modoSolicitado = _modoSolicitado;

                    // Liberar la bandera — ya concluyó el intento de captura
                    if (pendiente) Interlocked.Exchange(ref _capturandoFlag, 0);
                }

                if (!pendiente)
                {
                    // El SDK contestó sin petición pendiente: no pide otra. Si pudo ser un toque, invalida la decisión.
                    if (PuedeSerToque(captureResult))
                    {
                        NotificarCapturaDescartada("La lectura se interrumpió. Vuelva a colocar el dedo.", modoSolicitado);
                    }
                    return;
                }

                bool lectorPerdido = captureResult != null &&
                    (captureResult.ResultCode == Constants.ResultCode.DP_DEVICE_FAILURE ||
                     captureResult.ResultCode == Constants.ResultCode.DP_INVALID_DEVICE);
                if (intento != IntentoEnrolamiento && !lectorPerdido)
                {
                    DescartarMuestraAnterior(modoSolicitado, PuedeSerToque(captureResult));
                    return;
                }

                // Si se detuvo el modo mientras esperábamos, ignorar
                if (_modoActual == Modo.Ninguno) return;

                if (captureResult == null)
                {
                    NotificarCapturaDescartada("El lector no devolvió la captura.", modoSolicitado);
                    IniciarCaptura();
                    return;
                }

                // Manejo seguro ante desconexión física del hardware en caliente
                if (lectorPerdido)
                {
                    CerrarPorFalla(apertura, "El lector biométrico fue desconectado o presentó una falla de hardware.");
                    return;
                }

                // Captura vacía o incompleta: se reintenta, pero la lectura se notifica para invalidar la decisión pendiente.
                if (captureResult.Data == null ||
                    captureResult.ResultCode != Constants.ResultCode.DP_SUCCESS)
                {
                    if (captureResult.ResultCode != Constants.ResultCode.DP_DEVICE_BUSY)
                    {
                        NotificarCapturaDescartada("Captura incompleta (" + captureResult.ResultCode + "). Vuelva a colocar el dedo.", modoSolicitado);
                    }
                    IniciarCaptura();
                    return;
                }

                // Notificar imagen capturada si existen vistas válidas
                if (captureResult.Data.Views != null)
                {
                    foreach (Fid.Fiv fiv in captureResult.Data.Views)
                    {
                        if (fiv != null && fiv.RawImage != null)
                        {
                            ImagenCapturada?.Invoke(this,
                                new ImagenCapturaEventArgs(fiv.RawImage, fiv.Width, fiv.Height));
                            break;
                        }
                    }
                }

                // Extraer características minucias (FMD)
                Fmd fmd = ExtraerCaracteristicas(captureResult.Data);

                if (fmd == null)
                {
                    NotificarCapturaDescartada("No se pudieron extraer las características de la huella. Vuelva a colocar el dedo.", modoSolicitado);
                    IniciarCaptura();
                    return;
                }

                if (intento != IntentoEnrolamiento)
                {
                    // Se repitió o cambió de modo mientras se extraían las características.
                    DescartarMuestraAnterior(modoSolicitado, true);
                }
                else if (modoSolicitado == Modo.Verificacion)
                {
                    ProcesarVerificacion(fmd);
                }
                else if (modoSolicitado == Modo.Enrolamiento)
                {
                    ProcesarEnrolamiento(fmd, intento);
                }
            }
            catch (Exception ex)
            {
                NotificarErrorLector("Excepción al procesar captura biométrica: " + ex.Message);
            }
        }

        // Muestra pedida antes de repetir o cambiar de modo: se descarta (también si trae una huella) y se pide la vigente.
        // En la vista de acceso, como toda captura descartada, invalida la decisión pendiente. Si se pidió allí y llega con otro modo
        // (se abrió un alta), solo avisa si alguien pudo poner el dedo: abrir el alta sin que nadie toque el lector no debe borrar la
        // decisión de la persona anterior.
        private void DescartarMuestraAnterior(Modo modoSolicitado, bool pudoTocar)
        {
            if (_modoActual == Modo.Verificacion || (modoSolicitado == Modo.Verificacion && pudoTocar))
            {
                EmitirCapturaDescartada("La lectura se interrumpió. Vuelva a colocar el dedo.");
            }

            IniciarCaptura();
        }

        // null si la imagen no permite extraer características.
        private Fmd ExtraerCaracteristicas(Fid imagen)
        {
            if (SeamExtraerCaracteristicas != null)
            {
                return SeamExtraerCaracteristicas(imagen);
            }

            DataResult<Fmd> resultado = FeatureExtraction.CreateFmdFromFid(imagen, Constants.Formats.Fmd.ANSI);
            return resultado.ResultCode == Constants.ResultCode.DP_SUCCESS ? resultado.Data : null;
        }

        /// <summary>
        /// Invoca defensivamente a cada suscriptor de HuellaParaVerificar de forma aislada.
        /// Si un suscriptor lanza una excepción, se notifica ErrorLector y se continúa con los demás.
        /// </summary>
        private void NotificarHuellaParaVerificar(Fmd fmd)
        {
            var handlers = HuellaParaVerificar;
            if (handlers == null) return;

            foreach (EventHandler<Fmd> handler in handlers.GetInvocationList())
            {
                try
                {
                    handler?.Invoke(this, fmd);
                }
                catch (Exception ex)
                {
                    NotificarErrorLector("Excepción en suscriptor de verificación: " + ex.Message);
                }
            }
        }

        /// <summary>
        /// Notifica una captura descartada a cada suscriptor de forma aislada, si se pidió para verificar o ya se está verificando.
        /// El modo actual no basta: puede haber cambiado (se abrió un alta) mientras se procesaba la huella de la vista de acceso.
        /// </summary>
        internal void NotificarCapturaDescartada(string motivo, Modo modoSolicitado)
        {
            if (modoSolicitado != Modo.Verificacion && _modoActual != Modo.Verificacion) return;

            EmitirCapturaDescartada(motivo);
        }

        private void EmitirCapturaDescartada(string motivo)
        {
            var handlers = CapturaDescartada;
            if (handlers == null) return;

            foreach (EventHandler<string> handler in handlers.GetInvocationList())
            {
                try
                {
                    handler?.Invoke(this, motivo);
                }
                catch (Exception ex)
                {
                    System.Diagnostics.Debug.WriteLine("Excepción en suscriptor de CapturaDescartada: " + ex.Message);
                }
            }
        }

        /// <summary>
        /// Invoca defensivamente a cada suscriptor de ErrorLector de forma aislada.
        /// Si un suscriptor lanza una excepción, se aísla y se continúa con los demás.
        /// </summary>
        public void NotificarErrorLector(string mensaje)
        {
            var handlers = ErrorLector;
            if (handlers == null) return;

            foreach (EventHandler<string> handler in handlers.GetInvocationList())
            {
                try
                {
                    handler?.Invoke(this, mensaje);
                }
                catch (Exception ex)
                {
                    System.Diagnostics.Debug.WriteLine("Excepción en suscriptor de ErrorLector: " + ex.Message);
                }
            }
        }

        internal void ProcesarVerificacion(Fmd fmd)
        {
            try
            {
                NotificarHuellaParaVerificar(fmd);
            }
            catch (Exception ex)
            {
                try
                {
                    NotificarErrorLector("Excepción en verificación: " + ex.Message);
                }
                catch { }
            }
            finally
            {
                // Garantizar la reanudación de captura para la siguiente verificación
                IniciarCaptura();
            }
        }

        // Los eventos se publican dentro del candado: «Repetir captura» (IniciarEnrolamiento) espera a que terminen y todo lo
        // posterior ya ve el intento nuevo. Los suscriptores solo encolan en la interfaz; no esperan por ella.
        private void ProcesarEnrolamiento(Fmd fmd, int intento)
        {
            List<Fmd> capturas = null;

            lock (_enrollFmds)
            {
                if (intento == _intentoEnrolamiento)
                {
                    _enrollFmds.Add(fmd);
                    _enrollCount++;
                    EnrolamientoProgreso?.Invoke(this, _enrollCount);
                    if (_enrollCount >= CAPTURAS_REQUERIDAS)
                    {
                        capturas = new List<Fmd>(_enrollFmds);
                    }
                }
            }

            if (capturas != null)
            {
                // Fuera del candado: combinar las capturas tarda y la interfaz debe poder repetir o cancelar mientras tanto.
                Fmd plantilla = CrearPlantilla(capturas);

                lock (_enrollFmds)
                {
                    if (intento == _intentoEnrolamiento)
                    {
                        if (plantilla != null)
                        {
                            _modoActual = Modo.Ninguno;
                            EnrolamientoCompleto?.Invoke(this, plantilla);
                            return;
                        }

                        _enrollFmds.Clear();
                        _enrollCount = 0;
                        EnrolamientoError?.Invoke(this, "No se pudo procesar la huella. Intente de nuevo.");
                    }
                }
            }

            // Siguiente captura; tras descartar un intento anterior, deja el lector esperando para el vigente.
            IniciarCaptura();
        }

        // null si las capturas no bastan para una plantilla.
        private Fmd CrearPlantilla(List<Fmd> capturas)
        {
            if (SeamCrearPlantilla != null)
            {
                return SeamCrearPlantilla(capturas);
            }

            DataResult<Fmd> resultado = Enrollment.CreateEnrollmentFmd(Constants.Formats.Fmd.ANSI, capturas);
            return resultado.ResultCode == Constants.ResultCode.DP_SUCCESS ? resultado.Data : null;
        }

        #endregion

        #region SEAMS Y PRUEBAS SIN HARDWARE

        /// <summary>
        /// Permite simular una captura biométrica para pruebas sin lector físico conectado.
        /// </summary>
        public void SimularHuellaCapturada(Fmd fmd)
        {
            if (_modoActual == Modo.Enrolamiento)
            {
                ProcesarEnrolamiento(fmd, IntentoEnrolamiento);
            }
            else
            {
                ProcesarVerificacion(fmd);
            }
        }

        /// <summary>
        /// Simula una captura descartada (incompleta o sin características) en modo verificación, por el mismo
        /// camino que OnCaptured: notifica la lectura y vuelve a armar la captura.
        /// </summary>
        public void SimularCapturaDescartada(string motivo)
        {
            Modo previo = _modoActual;
            if (_modoActual == Modo.Ninguno)
            {
                _modoActual = Modo.Verificacion;
            }

            try
            {
                NotificarCapturaDescartada(motivo, _modoActual);
                IniciarCaptura();
            }
            finally
            {
                _modoActual = previo;
            }
        }

        /// <summary>
        /// Permite simular un error o desconexión del lector en pruebas automatizadas.
        /// </summary>
        public void SimularErrorLector(string mensaje)
        {
            NotificarErrorLector(mensaje);
        }

        /// <summary>
        /// Reinicia el singleton para pruebas aisladas.
        /// </summary>
        public static void ResetearParaPruebas()
        {
            lock (_lockInstance)
            {
                if (_instance != null)
                {
                    _instance.Dispose();
                    _instance = null;
                }
                SeamAlIniciarCaptura = null;
                Interlocked.Exchange(ref _totalIniciosCaptura, 0);
            }
        }

        #endregion
    }
}