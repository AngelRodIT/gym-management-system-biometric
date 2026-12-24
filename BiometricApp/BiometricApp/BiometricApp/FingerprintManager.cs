using DPUruNet;
using System;
using System.Collections.Generic;
using System.Threading;
using System.Threading.Tasks;

namespace BiometricApp
{
    /// <summary>Huella leída para verificar, con el turno del lector en que se pidió la muestra.</summary>
    public class HuellaLeidaEventArgs : EventArgs
    {
        public Fmd Huella { get; }
        public int Turno { get; }

        public HuellaLeidaEventArgs(Fmd huella, int turno)
        {
            Huella = huella;
            Turno = turno;
        }
    }

    /// <summary>
    /// Error del lector o lectura que no sirvió, con el turno en que se pidió la muestra: solo puede invalidar decisiones de la recepción
    /// tomadas hasta ese turno, nunca una posterior.
    /// </summary>
    public class AvisoLectorEventArgs : EventArgs
    {
        public string Mensaje { get; }
        public int Turno { get; }

        public AvisoLectorEventArgs(string mensaje, int turno)
        {
            Mensaje = mensaje;
            Turno = turno;
        }
    }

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
        private Task<string> _aperturaEnCurso; // Protegida por _peticion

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
        // cerrados. Los que no llegaron a pedir ninguna no se guardan.
        private static readonly HashSet<Reader> _lectoresConCallback = new HashSet<Reader>();

        // El SDK captura de forma continua: con un solo CaptureAsync avisa en cada toque hasta que se cancela o se cierra el lector. Tras
        // entregar una lectura sigue activo, y volver a pedirla devuelve DP_DEVICE_BUSY sin que haya ningún otro programa usándolo.
        // Apertura cuyo lector ya entregó una lectura y no se ha cancelado; 0 = ninguna (protegido por _peticion).
        private int _aperturaContinua = 0;
        // Se canceló y el SDK aún no ha contestado a otra petición: un toque en vuelo que llegue ahora no prueba que siga capturando, así que
        // un DP_DEVICE_BUSY posterior no se da por bueno. Uno que llegue después sí: la cancelación no surtió efecto (protegido por _peticion).
        private bool _capturaCancelada = false;

        private const int MaxReintentosOcupado = 5;
        private int _reintentosOcupado = 0;
        private int _turnoOcupado = 0;

        public enum Modo { Ninguno, Verificacion, Enrolamiento }
        private volatile Modo _modoActual = Modo.Ninguno;

        // Estado de enrolamiento
        private readonly List<Fmd> _enrollFmds = new List<Fmd>();
        private int _enrollCount = 0;
        // El lector tiene un solo dueño a la vez: la ventana que lo reservó (alta o huella de un socio) o, si no hay ninguna, la recepción.
        // El turno cambia cada vez que se reserva, se libera, se empieza, se repite o se detiene. Todo lo que termina más tarde (abrir el
        // lector, una muestra, un reintento, una identificación) recuerda su turno y no actúa si ya no es el vigente.
        // Dueño, turno y modo se comprueban y cambian juntos, protegidos por _enrollFmds.
        private object _reservadoPor;
        private int _turno = 0;
        // Turno y modo para los que se pidió la muestra que el SDK tiene pendiente (protegidos por _peticion). Solo hay una a la vez
        // (_capturandoFlag) y no se pide otra hasta que esa termina o se reabre el lector.
        private int _turnoSolicitado = 0;
        private Modo _modoSolicitado = Modo.Ninguno;
        private const int EsperaCancelacionMs = 1000;
        public const int CAPTURAS_REQUERIDAS = 4;

        public bool IsOpen => _isOpen;
        /// <summary>El lector llegó a abrirse: si IsOpen es false, se desconectó o no se pudo reabrir.</summary>
        public bool SeHabiaAbierto => _seHabiaAbierto;
        public Modo ModoActual => _modoActual;
        public bool EstaCapturando => _capturandoFlag == 1;

        /// <summary>Turno vigente del lector.</summary>
        public int Turno
        {
            get { lock (_enrollFmds) { return _turno; } }
        }

        /// <summary>Lo tiene una ventana de alta o de huella: la recepción no puede verificar.</summary>
        public bool Reservado
        {
            get { lock (_enrollFmds) { return _reservadoPor != null; } }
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
        public event EventHandler<HuellaLeidaEventArgs> HuellaParaVerificar;

        /// <summary>Error general del hardware o del SDK. En la recepción invalida la decisión pendiente, como toda lectura fallida.</summary>
        public event EventHandler<AvisoLectorEventArgs> ErrorLector;

        /// <summary>
        /// Error que no es una lectura de la recepción: de un alta, o de una petición anterior sin que nadie tocara el lector. Quien lo usa
        /// ahora debe mostrarlo, pero no invalida ninguna decisión.
        /// </summary>
        public event EventHandler<AvisoLectorEventArgs> AvisoLector;

        /// <summary>La recepción empieza a verificar: mientras dure ese turno (el argumento) se puede poner el dedo.</summary>
        public event EventHandler<int> VerificacionIniciada;

        /// <summary>
        /// Modo Verificacion: alguien puso el dedo pero la captura se descartó (vacía, incompleta o sin características
        /// extraíbles) y el lector reintenta. Aunque no identifica a nadie, es una lectura nueva: la vista de acceso debe
        /// invalidar la decisión pendiente de la persona anterior y limpiar el panel.
        /// </summary>
        public event EventHandler<AvisoLectorEventArgs> CapturaDescartada;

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
        /// Abre el lector físico fuera del hilo que llama, porque puede tardar. Si ya se está abriendo, devuelve esa misma apertura.
        /// El resultado es null si quedó abierto, o el motivo del fallo. No lo notifica: lo muestra quien lo pidió, si sigue siendo su turno.
        /// </summary>
        public Task<string> AbrirAsync()
        {
            lock (_peticion)
            {
                if (_isOpen) return Task.FromResult<string>(null);
                if (_aperturaEnCurso == null || _aperturaEnCurso.IsCompleted) _aperturaEnCurso = Task.Run(() => AbrirLector());
                return _aperturaEnCurso;
            }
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
        private void CerrarPorFalla(int apertura, int turno, Modo modoSolicitado, string mensaje)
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
            NotificarFallo(mensaje, turno, modoSolicitado, false);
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
            AvisoLector = null;
            VerificacionIniciada = null;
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
        /// Una ventana de alta o de huella se queda el lector mientras esté abierta: detiene la verificación y nada la reanuda hasta Liberar.
        /// </summary>
        public void Reservar(object ventana)
        {
            CambiarModo(Modo.Ninguno, () => { _reservadoPor = ventana; return true; });
        }

        /// <summary>Devuelve el lector, detenido, a la recepción. No hace nada si esa ventana no lo tenía.</summary>
        public void Liberar(object ventana)
        {
            CambiarModo(Modo.Ninguno, () =>
            {
                if (_reservadoPor == null || !ReferenceEquals(_reservadoPor, ventana)) return false;
                _reservadoPor = null;
                return true;
            });
        }

        /// <summary>
        /// Cambia a modo Verificación y arranca la captura continua. Devuelve false, sin tocar nada, si el lector no está abierto, lo tiene
        /// una ventana de alta o de huella, o soloTurno ya no es el turno vigente.
        /// </summary>
        public bool IniciarVerificacion(int? soloTurno = null)
        {
            if (!_isOpen) return false;

            // Si ya se está verificando no empieza otro turno: solo vuelve a pedir la muestra.
            bool verificando = false;
            Func<bool> cambiar = () =>
            {
                if (_reservadoPor != null || !EsVigente(soloTurno)) return false;
                verificando = _modoActual == Modo.Verificacion;
                return !verificando;
            };
            int? turno = CambiarModo(Modo.Verificacion, cambiar);
            if (turno.HasValue) VerificacionIniciada?.Invoke(this, turno.Value);
            else if (!verificando) return false;

            IniciarCaptura();
            return true;
        }

        /// <summary>Lo leído en ese turno sigue siendo de la recepción: desde entonces nadie detuvo ni reservó el lector.</summary>
        public bool SigueEnRecepcion(int turno)
        {
            lock (_enrollFmds) { return _reservadoPor == null && turno == _turno; }
        }

        // Con _enrollFmds tomado.
        private bool EsVigente(int? soloTurno)
        {
            return !soloTurno.HasValue || soloTurno.Value == _turno;
        }

        // Todo cambio de modo o de dueño (y repetir el enrolamiento) empieza un turno nuevo: descarta el enrolamiento en curso y cancela la
        // muestra que el SDK tenga pendiente del anterior, para que el primer toque ya cuente en el nuevo.
        // permitido se consulta con el candado tomado; si devuelve false no cambia nada. Devuelve el turno nuevo, o null si no cambió.
        private int? CambiarModo(Modo modo, Func<bool> permitido = null)
        {
            int turno;
            lock (_enrollFmds)
            {
                if (permitido != null && !permitido()) return null;
                _enrollFmds.Clear();
                _enrollCount = 0;
                turno = ++_turno;
                _modoActual = modo;
            }

            CancelarMuestraAnterior();
            return turno;
        }

        // La petición sigue ocupada hasta que llega su callback (cancelado o con una muestra ya tomada): OnCaptured la descarta por
        // ser de otro intento y pide la del vigente. Si el SDK no contesta pasada la espera, se abre de nuevo el lector.
        // Sin petición pendiente, el lector puede seguir activo por la captura continua (al terminar un alta o mientras se procesa un
        // toque). También se cancela, y se ocupa la petición hasta que conteste o se reabra: así un toque en vuelo no cuenta en el turno nuevo.
        private void CancelarMuestraAnterior()
        {
            int numero;
            bool sinPeticion;
            lock (_peticion)
            {
                sinPeticion = !EstaCapturando;
                // Si la pendiente ya es del intento vigente no hay nada que cancelar.
                if ((sinPeticion && !SigueActivo) || _turnoSolicitado == Turno) return;
                // El SDK aún no la ha aceptado: la cancela quien la está pidiendo, al volver de CaptureAsync.
                if (_numeroPidiendo == _numeroPeticion) return;
                if (sinPeticion)
                {
                    Interlocked.Exchange(ref _capturandoFlag, 1);
                    // La lectura que pidió la recepción ya se entregó: reabrir el lector no pierde ninguna que haya que avisar.
                    _modoSolicitado = Modo.Ninguno;
                }
                numero = _numeroPeticion;
                _operacionesEnCurso++;
            }

            // Sin petición pendiente puede haber un callback procesándose, incluso en este hilo. No consta que CancelCapture no lo espere,
            // y quien llama puede ser la interfaz: no se espera por él.
            if (sinPeticion) Task.Run(() => CancelarYReabrir(numero));
            else CancelarYReabrir(numero);
        }

        private void CancelarYReabrir(int numero)
        {
            CancelarEnLector();
            TerminarOperacion();

            Task.Delay(EsperaCancelacionMs).ContinueWith(t => ReabrirSiSiguePendiente(numero));
        }

        // El lector abierto ya entregó una lectura y su captura continua no se ha cancelado. Con _peticion tomado.
        private bool SigueActivo => _aperturaContinua != 0 && _aperturaContinua == _apertura;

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
            int turnoAbandonado;
            lock (_peticion)
            {
                if (_cerrado || !_isOpen || !EstaCapturando || _numeroPeticion != numero) return;
                modoAbandonado = _modoSolicitado;
                turnoAbandonado = _turnoSolicitado;
                _apertura++;
                _numeroPidiendo = 0;
                Interlocked.Exchange(ref _capturandoFlag, 0);
                _operacionesEnCurso++;
                _capturaAplazada = true;
                anterior = _reader;
                _reader = null;
            }

            // Al cerrar el lector se pierde su respuesta (Reader.Dispose quita los suscriptores): no se sabrá si alguien puso el dedo.
            // Si nadie tocó, el SDK lo dice al cancelar y no se llega hasta aquí. Si la muestra era de un alta ya cerrada no se avisa: la
            // recepción puede haber decidido otra entrada (p. ej. manual) desde entonces.
            if (modoAbandonado == Modo.Verificacion) EmitirCapturaDescartada("La lectura se interrumpió. Vuelva a colocar el dedo.", turnoAbandonado);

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

                if (avisar) NotificarFallo(error, turnoAbandonado, modoAbandonado, false);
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
            lock (_peticion)
            {
                _aperturaContinua = 0;
                _capturaCancelada = true;
            }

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
        /// Devuelve false, sin tocar nada, si el lector no está abierto o soloTurno ya no es el turno vigente.
        /// </summary>
        public bool IniciarEnrolamiento(int? soloTurno = null)
        {
            if (!_isOpen || !CambiarModo(Modo.Enrolamiento, () => EsVigente(soloTurno)).HasValue) return false;

            IniciarCaptura();
            return true;
        }

        /// <summary>
        /// Detiene la captura sin destruir el lector, que queda listo para reanudar operaciones. Devuelve el turno nuevo: lo que estuviera en
        /// curso, incluida la apertura del lector, ya no tiene efecto.
        /// </summary>
        public int Detener()
        {
            return CambiarModo(Modo.Ninguno).Value;
        }

        /// <summary>La recepción se cierra: deja de verificar, salvo que el lector lo tenga una ventana de alta o de huella.</summary>
        public void DetenerVerificacion()
        {
            CambiarModo(Modo.Ninguno, () => _reservadoPor == null);
        }

        #endregion

        #region CAPTURA INTERNA

        public static Action SeamAlIniciarCaptura { get; set; }
        private static long _totalIniciosCaptura = 0;
        public static long TotalIniciosCaptura => Interlocked.Read(ref _totalIniciosCaptura);

        // soloTurno: el reintento programado para un intento no vale si entretanto se repitió, se detuvo o se cerró.
        private void IniciarCaptura(int? soloTurno = null)
        {
            Interlocked.Increment(ref _totalIniciosCaptura);
            try
            {
                SeamAlIniciarCaptura?.Invoke();
            }
            catch { }

            Reader reader;
            Modo modo;
            int turno, numero = 0, apertura = 0;
            bool activoDeOtroTurno;
            lock (_peticion)
            {
                // El modo, el cierre y la reserva se comprueban juntos: después de detener o cerrar ya no se reserva ninguna petición.
                if (_cerrado || !_isOpen) return;
                lock (_enrollFmds)
                {
                    modo = _modoActual;
                    turno = _turno;
                }

                if (modo == Modo.Ninguno || (soloTurno.HasValue && soloTurno.Value != turno)) return;
                if (_operacionesEnCurso > 0)
                {
                    // La cancelación podría caer sobre esta muestra: se pide al terminar (TerminarOperacion).
                    _capturaAplazada = true;
                    return;
                }

                if (_reader == null) return;

                // Una petición nueva no puede aprovechar la captura continua de otro turno: se cancela y se pide al terminar.
                activoDeOtroTurno = !EstaCapturando && SigueActivo && _turnoSolicitado != turno;
                reader = _reader;
                if (!activoDeOtroTurno)
                {
                    // Evitar doble llamada simultánea con Interlocked (seguro entre hilos)
                    if (Interlocked.CompareExchange(ref _capturandoFlag, 1, 0) != 0) return;
                    _modoSolicitado = modo;
                    _turnoSolicitado = turno;
                    numero = ++_numeroPeticion;
                    _numeroPidiendo = numero;
                    apertura = _apertura;
                }
            }

            if (activoDeOtroTurno)
            {
                CancelarMuestraAnterior();
                return;
            }

            Constants.ResultCode result;
            try
            {
                if (SeamPedirMuestra == null &&
                    (reader.Capabilities == null ||
                    reader.Capabilities.Resolutions == null ||
                    reader.Capabilities.Resolutions.Length == 0))
                {
                    CerrarPorFalla(apertura, turno, modo, "El lector biométrico no responde o fue desconectado.");
                    return;
                }

                lock (_lectoresConCallback) { _lectoresConCallback.Add(reader); }
                result = SeamPedirMuestra != null
                    ? SeamPedirMuestra(reader)
                    : reader.CaptureAsync(
                        Constants.Formats.Fid.ANSI,
                        Constants.CaptureProcessing.DP_IMG_PROC_DEFAULT,
                        reader.Capabilities.Resolutions[0]);
            }
            catch (Exception ex)
            {
                if (TerminarPeticion(apertura, numero, false) && !PedirSiCambioTurno(turno))
                {
                    NotificarFallo("Excepción en captura: " + ex.Message, turno, modo, false);
                }
                return;
            }

            lock (_peticion)
            {
                // Es la captura continua de este mismo lector: el siguiente toque llegará a esta petición. En cualquier otro caso
                // (nunca leyó, se canceló o su última respuesta fue un error) se trata como ocupado: se reintenta y se avisa.
                if (result == Constants.ResultCode.DP_DEVICE_BUSY && _aperturaContinua == apertura) result = Constants.ResultCode.DP_SUCCESS;
                if (apertura == _apertura) _capturaCancelada = false;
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
                CerrarPorFalla(apertura, turno, modo, "El dispositivo biométrico fue desconectado.");
            }
            else if (PedirSiCambioTurno(turno))
            {
                // El rechazo era para el intento anterior.
            }
            else if (result != Constants.ResultCode.DP_DEVICE_BUSY)
            {
                NotificarFallo("Error al iniciar captura: " + result, turno, modo, false);
            }
            else if (modo == Modo.Enrolamiento)
            {
                ReintentarEnrolamientoOcupado(turno);
            }
        }

        // Si se repitió o cambió de modo mientras el SDK tramitaba una petición que luego rechazó, la del intento vigente encontró la
        // bandera ocupada y nadie más va a pedirla. Se llama con la bandera ya libre.
        private bool PedirSiCambioTurno(int turno)
        {
            if (turno == Turno) return false;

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
        private void ReintentarEnrolamientoOcupado(int turno)
        {
            bool agotado;
            lock (_peticion)
            {
                if (_turnoOcupado != turno)
                {
                    _turnoOcupado = turno;
                    _reintentosOcupado = 0;
                }

                agotado = ++_reintentosOcupado > MaxReintentosOcupado;
            }

            if (!agotado)
            {
                Task.Delay(EsperaCancelacionMs).ContinueWith(t => IniciarCaptura(turno));
                return;
            }

            // Solo interesa a quien está capturando: no es un error que deba borrar la decisión de la vista de acceso.
            lock (_enrollFmds)
            {
                if (_modoActual == Modo.Enrolamiento && turno == _turno)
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
            int turno = 0;
            Modo modoSolicitado = Modo.Ninguno;
            try
            {
                bool pendiente;
                bool lectorPerdido = captureResult != null &&
                    (captureResult.ResultCode == Constants.ResultCode.DP_DEVICE_FAILURE ||
                     captureResult.ResultCode == Constants.ResultCode.DP_INVALID_DEVICE);
                lock (_peticion)
                {
                    if (_cerrado) return;

                    // La muestra es del intento que la pidió, no del que esté vigente al llegar.
                    // Si es de un lector ya cerrado, al cerrarlo se invalidó la decisión: no consume la petición vigente ni pide otra.
                    if (apertura != _apertura) return;
                    if (captureResult != null)
                    {
                        _aperturaContinua = !_capturaCancelada && captureResult.ResultCode == Constants.ResultCode.DP_SUCCESS &&
                            captureResult.Quality != Constants.CaptureQuality.DP_QUALITY_CANCELED ? apertura : 0;
                    }

                    pendiente = EstaCapturando;
                    turno = _turnoSolicitado;
                    modoSolicitado = _modoSolicitado;

                    // Liberar la bandera — ya concluyó el intento de captura
                    if (pendiente) Interlocked.Exchange(ref _capturandoFlag, 0);
                }

                // Desconexión física en caliente. La captura continua puede avisar también entre dos peticiones o con el lector detenido:
                // si se ignorara, seguiría dándose por abierto.
                if (lectorPerdido)
                {
                    CerrarPorFalla(apertura, turno, modoSolicitado, "El lector biométrico fue desconectado o presentó una falla de hardware.");
                    return;
                }

                if (!pendiente)
                {
                    // El SDK contestó sin petición pendiente: no pide otra. Si pudo ser un toque, invalida la decisión.
                    if (PuedeSerToque(captureResult))
                    {
                        NotificarCapturaDescartada("La lectura se interrumpió. Vuelva a colocar el dedo.", turno, modoSolicitado);
                    }
                    return;
                }

                if (turno != Turno)
                {
                    DescartarMuestraAnterior(turno, modoSolicitado, PuedeSerToque(captureResult));
                    return;
                }

                // Si se detuvo el modo mientras esperábamos, ignorar
                if (_modoActual == Modo.Ninguno) return;

                if (captureResult == null)
                {
                    NotificarCapturaDescartada("El lector no devolvió la captura.", turno, modoSolicitado);
                    IniciarCaptura();
                    return;
                }

                // Captura vacía o incompleta: se reintenta, pero la lectura se notifica para invalidar la decisión pendiente.
                if (captureResult.Data == null ||
                    captureResult.ResultCode != Constants.ResultCode.DP_SUCCESS)
                {
                    if (captureResult.ResultCode != Constants.ResultCode.DP_DEVICE_BUSY)
                    {
                        NotificarCapturaDescartada("Captura incompleta (" + captureResult.ResultCode + "). Vuelva a colocar el dedo.", turno, modoSolicitado);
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

                if (turno != Turno)
                {
                    // Se repitió o cambió de modo mientras se extraían las características, se hayan podido extraer o no.
                    DescartarMuestraAnterior(turno, modoSolicitado, true);
                }
                else if (fmd == null)
                {
                    NotificarCapturaDescartada("No se pudieron extraer las características de la huella. Vuelva a colocar el dedo.", turno, modoSolicitado);
                    IniciarCaptura();
                }
                else if (modoSolicitado == Modo.Verificacion)
                {
                    ProcesarVerificacion(fmd, turno);
                }
                else if (modoSolicitado == Modo.Enrolamiento)
                {
                    ProcesarEnrolamiento(fmd, turno);
                }
            }
            catch (Exception ex)
            {
                NotificarFallo("Excepción al procesar captura biométrica: " + ex.Message, turno, modoSolicitado, true);
            }
        }

        // Muestra pedida antes de repetir o cambiar de modo: se descarta (también si trae una huella) y se pide la vigente.
        // En la vista de acceso, como toda captura descartada, invalida la decisión pendiente. Si se pidió allí y llega con un alta abierta,
        // o se pidió en el alta y llega cuando ya se cerró, solo avisa si alguien pudo poner el dedo: abrir o cancelar un alta sin que nadie
        // toque el lector no debe borrar la decisión de la persona anterior. Una decisión posterior no se borra nunca: lo impide el turno.
        private void DescartarMuestraAnterior(int turno, Modo modoSolicitado, bool pudoTocar)
        {
            if (_modoActual == Modo.Verificacion && modoSolicitado == Modo.Verificacion ||
                pudoTocar && (_modoActual == Modo.Verificacion || modoSolicitado == Modo.Verificacion))
            {
                EmitirCapturaDescartada("La lectura se interrumpió. Vuelva a colocar el dedo.", turno);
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
        private void NotificarHuellaParaVerificar(Fmd fmd, int turno)
        {
            var handlers = HuellaParaVerificar;
            if (handlers == null) return;

            HuellaLeidaEventArgs lectura = new HuellaLeidaEventArgs(fmd, turno);
            foreach (EventHandler<HuellaLeidaEventArgs> handler in handlers.GetInvocationList())
            {
                try
                {
                    handler?.Invoke(this, lectura);
                }
                catch (Exception ex)
                {
                    NotificarFallo("Excepción en suscriptor de verificación: " + ex.Message, turno, Modo.Verificacion, true);
                }
            }
        }

        /// <summary>
        /// Notifica una captura descartada a cada suscriptor de forma aislada, si se pidió para verificar o ya se está verificando.
        /// El modo actual no basta: puede haber cambiado (se abrió un alta) mientras se procesaba la huella de la vista de acceso.
        /// </summary>
        internal void NotificarCapturaDescartada(string motivo, int turno, Modo modoSolicitado)
        {
            if (modoSolicitado != Modo.Verificacion && _modoActual != Modo.Verificacion) return;

            EmitirCapturaDescartada(motivo, turno);
        }

        private void EmitirCapturaDescartada(string motivo, int turno)
        {
            Emitir(CapturaDescartada, motivo, turno);
        }

        private void Emitir(EventHandler<AvisoLectorEventArgs> handlers, string mensaje, int turno)
        {
            if (handlers == null) return;

            AvisoLectorEventArgs aviso = new AvisoLectorEventArgs(mensaje, turno);
            foreach (EventHandler<AvisoLectorEventArgs> handler in handlers.GetInvocationList())
            {
                try
                {
                    handler?.Invoke(this, aviso);
                }
                catch (Exception ex)
                {
                    System.Diagnostics.Debug.WriteLine("Excepción en suscriptor del lector: " + ex.Message);
                }
            }
        }

        // Todo error de una petición se publica por aquí, con el turno y el modo que la pidieron. Solo cuenta como lectura de la recepción
        // si lo pidió ella y seguía leyendo o alguien pudo poner el dedo. Si no, basta con mostrarlo a quien use ahora el lector.
        private void NotificarFallo(string mensaje, int turno, Modo modoSolicitado, bool pudoTocar)
        {
            if (modoSolicitado == Modo.Verificacion && (pudoTocar || turno == Turno)) NotificarErrorLector(mensaje, turno);
            else Emitir(AvisoLector, mensaje, turno);
        }

        /// <summary>
        /// Invoca defensivamente a cada suscriptor de ErrorLector de forma aislada.
        /// Si un suscriptor lanza una excepción, se aísla y se continúa con los demás.
        /// </summary>
        public void NotificarErrorLector(string mensaje, int turno)
        {
            Emitir(ErrorLector, mensaje, turno);
        }

        internal void ProcesarVerificacion(Fmd fmd, int turno)
        {
            try
            {
                NotificarHuellaParaVerificar(fmd, turno);
            }
            catch (Exception ex)
            {
                try
                {
                    NotificarFallo("Excepción en verificación: " + ex.Message, turno, Modo.Verificacion, true);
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
        private void ProcesarEnrolamiento(Fmd fmd, int turno)
        {
            List<Fmd> capturas = null;

            lock (_enrollFmds)
            {
                if (turno == _turno)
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
                    if (turno == _turno)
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
                ProcesarEnrolamiento(fmd, Turno);
            }
            else
            {
                ProcesarVerificacion(fmd, Turno);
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
                NotificarCapturaDescartada(motivo, Turno, _modoActual);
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
            NotificarErrorLector(mensaje, Turno);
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