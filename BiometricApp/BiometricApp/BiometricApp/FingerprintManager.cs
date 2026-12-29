using DPUruNet;
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Threading;
using System.Threading.Tasks;

namespace BiometricApp
{
    /// <summary>Huella leída para verificar, con el turno del lector en que se pidió la muestra y el instante en que llegó.</summary>
    public class HuellaLeidaEventArgs : EventArgs
    {
        public Fmd Huella { get; }
        public int Turno { get; }
        /// <summary>Ver <see cref="AvisoLectorEventArgs.Recibida"/>.</summary>
        public long Recibida { get; }

        public HuellaLeidaEventArgs(Fmd huella, int turno, long recibida)
        {
            Huella = huella;
            Turno = turno;
            Recibida = recibida;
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
        /// <summary>
        /// Instante (Stopwatch.GetTimestamp) en que el lector entregó la muestra o, si el aviso no viene de una, en que se le pidió o se
        /// abandonó. Se anota antes de procesar nada: una entrada manual registrada desde entonces es posterior, aunque sea del mismo turno.
        /// </summary>
        public long Recibida { get; }
        /// <summary>
        /// True cuando el aviso proviene de una desconexión o fallo del lector (no de una huella sin coincidencia ni de una captura incompleta).
        /// </summary>
        public bool FalloLector { get; }

        public AvisoLectorEventArgs(string mensaje, int turno, long recibida)
            : this(mensaje, turno, recibida, false)
        {
        }

        public AvisoLectorEventArgs(string mensaje, int turno, long recibida, bool falloLector)
        {
            Mensaje = mensaje;
            Turno = turno;
            Recibida = recibida;
            FalloLector = falloLector;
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

        // Protege la petición pendiente y el lector abierto. Nunca se llama al SDK con el candado tomado (su callback también lo usa).
        // Orden de candados: _peticion y después _enrollFmds.
        private readonly object _peticion = new object();
        private int _numeroPeticion = 0;
        // Llamadas de captura que aún no han vuelto, por lector. Pueden ser varias: un toque entregado antes de que vuelva la primera ya pide
        // la siguiente. Mientras quede alguna no se cancela ni se cierra ese lector.
        private readonly Dictionary<Reader, int> _dentroDelSdk = new Dictionary<Reader, int>();
        private volatile bool _cerrado = false;
        // El callback del SDK no dice a qué petición responde, pero sí llega al lector que la aceptó. Cada apertura usa su propio objeto
        // Reader y sirve a un solo turno: el SDK captura de forma continua y cancelar no garantiza que pare, así que para otro turno se cierra
        // y se abre otra. Lo que llegue de la anterior nunca cuenta en el turno nuevo.
        private int _apertura = 0;
        private Abandono _abandono; // Apertura de otro turno que se está cerrando; null = ninguna
        // Cierre del último lector, siempre en segundo plano: el SDK puede esperar a que termine su callback, que quizá sea quien lo cierra.
        // No se abre otro hasta que acaba.
        private Task _cierre;
        // Llamada nativa que abre el lector. Si no vuelve a tiempo se deja de esperar, pero no se lanza otra hasta que acaba.
        private Task<string> _aperturaNativa;
        // El SDK nativo guarda un puntero al callback de cada lector al que se le pidió una muestra: no deben recogerse aunque ya estén
        // cerrados. Los que no llegaron a pedir ninguna no se guardan. Crece en uno por cada apertura usada hasta que se cierra la aplicación:
        // el SDK no dice cuándo deja de usar ese puntero, y llamarlo tras recogerlo cierra el proceso. Cada uno, ya cerrado, solo conserva
        // objetos pequeños (descripción, capacidades y el callback), sin imágenes.
        private static readonly HashSet<Reader> _lectoresConCallback = new HashSet<Reader>();

        // El SDK captura de forma continua: con un solo CaptureAsync avisa en cada toque hasta que se cancela o se cierra el lector. Tras
        // entregar una lectura sigue activo, y volver a pedirla devuelve DP_DEVICE_BUSY sin que haya ningún otro programa usándolo.
        // Apertura cuyo lector ya entregó una lectura y sigue abierto; 0 = ninguna (protegido por _peticion).
        private int _aperturaContinua = 0;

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
        // Turno y modo para los que se pidió la última muestra en el lector abierto (protegidos por _peticion); turno 0 = aún ninguna. Solo
        // hay una pendiente a la vez (_capturandoFlag).
        private int _turnoSolicitado = 0;
        private Modo _modoSolicitado = Modo.Ninguno;
        private const int EsperaReintentoMs = 1000;
        private const int EsperaSdkMs = 5000; // Para cerrar y para abrir el lector
        private const int MargenCierreMs = 150;
        // Los reintentos de la recepción se espacian hasta 30 s: un minuto basta para saber si reconectar lo resolvió. Una llamada que nunca
        // vuelve del SDK no se puede cancelar, y abrir otra vez con ella dentro no es seguro: solo queda reiniciar.
        private const string QueHacer = " Si no responde, desconéctelo y vuelva a conectarlo; si en un minuto sigue igual, cierre la aplicación y vuelva a abrirla.";
        /// <summary>El alta sigue pendiente de una apertura que superó el plazo (ver <see cref="EsperarApertura"/>).</summary>
        internal const string AperturaLenta = "El lector está tardando en abrirse; la captura empezará sola cuando responda." + QueHacer;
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

        private sealed class Abandono
        {
            public int Apertura;
            public int Turno;
            public Modo Modo;
            // La recepción esperaba una muestra y el SDK no ha dicho si alguien puso el dedo.
            public bool SinRespuesta;
            public long Instante;
        }

        #endregion

        #region EVENTOS

        /// <summary>Progreso de enrolamiento: cuántas capturas van (1–4), o 0 si el lector tardó en abrirse y ya se puede poner el dedo.</summary>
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
            string cierre = EsperarCierre();
            if (cierre != null) return cierre;

            Task<string> apertura;
            lock (_peticion)
            {
                // Una apertura que había dejado de esperarse terminó entretanto.
                if (_isOpen && _reader != null) return null;
                if (_aperturaNativa == null || _aperturaNativa.IsCompleted) _aperturaNativa = Task.Run(() => AbrirDispositivo());
                apertura = _aperturaNativa;
            }

            return apertura.Wait(EsperaSdkMs) ? apertura.Result : "El lector no terminó de abrirse." + QueHacer;
        }

        private bool Abriendo
        {
            get { lock (_peticion) { return _aperturaNativa != null && !_aperturaNativa.IsCompleted; } }
        }

        /// <summary>
        /// El alta no obtuvo el lector, por el motivo dado. Si la apertura superó el plazo y sigue dentro del SDK (o acaba de terminar bien), el
        /// alta queda pendiente y empieza a capturar sola al abrirse, siempre que ese turno siga siendo el vigente. Devuelve lo que hay que
        /// mostrar: que está esperando; el error del SDK, si la apertura falló después del plazo; o el mismo motivo.
        /// </summary>
        internal string EsperarApertura(int turno, string motivo)
        {
            Task<string> apertura;
            lock (_peticion)
            {
                apertura = _aperturaNativa;
                if (_cerrado || apertura == null) return motivo;
                if (apertura.IsCompleted && !_isOpen) return apertura.Result ?? motivo;
                lock (_enrollFmds)
                {
                    if (turno != _turno) return motivo;
                    _modoActual = Modo.Enrolamiento;
                }
            }

            ContinuarAlAbrir(apertura, turno);
            return AperturaLenta;
        }

        private void ContinuarAlAbrir(Task<string> apertura, int turno)
        {
            apertura.ContinueWith(a =>
            {
                lock (_enrollFmds)
                {
                    // Se canceló, se repitió o el lector pasó a otra ventana o a la recepción.
                    if (turno != _turno || _modoActual != Modo.Enrolamiento) return;

                    if (a.Result == null) EnrolamientoProgreso?.Invoke(this, 0);
                    else
                    {
                        _modoActual = Modo.Ninguno;
                        Emitir(AvisoLector, a.Result, turno, Stopwatch.GetTimestamp());
                    }
                }

                if (a.Result == null) IniciarCaptura(turno);
            });
        }

        /// <summary>
        /// La recepción no pudo reabrir el lector. Si es porque el SDK sigue sin responder, muestra qué hacer; no invalida ninguna decisión,
        /// porque nadie ha tocado el lector.
        /// </summary>
        internal void AvisarSiAtascado(string motivo, int turno)
        {
            bool atascado;
            lock (_peticion) { atascado = !_cerrado && !_isOpen && (Abriendo || (_cierre != null && !_cierre.IsCompleted)); }
            if (!atascado) return;

            // Con el candado del turno: nadie puede empezar un alta ni volver a leer entre la comprobación y el aviso.
            lock (_enrollFmds)
            {
                if (SigueEnRecepcion(turno)) Emitir(AvisoLector, motivo, turno, Stopwatch.GetTimestamp());
            }
        }

        // Si termina cuando ya nadie espera, el lector queda abierto y detenido: la recepción lo retoma (VigilanteLector) y el alta que siga
        // pendiente empieza a capturar (ContinuarAlAbrir).
        private string AbrirDispositivo()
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
                        _turnoSolicitado = 0;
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

        // Con _peticion tomado. Si el cierre se atasca no bloquea a nadie: quien vaya a abrir otro lector lo ve en EsperarCierre.
        private void CerrarEnSegundoPlano(Reader reader)
        {
            _cierre = Task.Run(() =>
            {
                lock (_peticion)
                {
                    while (_dentroDelSdk.ContainsKey(reader)) Monitor.Wait(_peticion);
                }

                try
                {
                    if (SeamCancelarMuestra != null) SeamCancelarMuestra();
                    else reader.CancelCapture();
                }
                catch (Exception ex)
                {
                    System.Diagnostics.Debug.WriteLine("No se pudo cancelar la captura: " + ex.Message);
                }

                // Margen para el callback en vuelo y, después, para que el dispositivo quede libre.
                Thread.Sleep(MargenCierreMs);
                CerrarLector(reader);
                Thread.Sleep(MargenCierreMs);
            });
        }

        // Devuelve null cuando el lector anterior terminó de cerrarse, o el motivo si no lo hace a tiempo.
        private string EsperarCierre()
        {
            Task cierre;
            lock (_peticion) { cierre = _cierre; }
            return cierre == null || cierre.Wait(EsperaSdkMs) ? null : "El lector no terminó de cerrarse." + QueHacer;
        }

        // El lector dejó de responder o se desconectó. No hace nada si esa apertura ya no es la vigente.
        private void CerrarPorFalla(int apertura, int turno, Modo modoSolicitado, string mensaje, long recibida)
        {
            lock (_peticion)
            {
                if (_cerrado || apertura != _apertura) return;
                _apertura++;
                _isOpen = false;
                Interlocked.Exchange(ref _capturandoFlag, 0);
                if (_reader != null) CerrarEnSegundoPlano(_reader);
                _reader = null;
                lock (_enrollFmds) { _modoActual = Modo.Ninguno; }
            }

            NotificarFallo(mensaje, turno, modoSolicitado, false, recibida);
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

        // Todo cambio de modo o de dueño (y repetir el enrolamiento) empieza un turno nuevo: descarta el enrolamiento en curso y, si el
        // lector se usó en otro, lo cierra y lo abre de nuevo.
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

            CambiarLectorDeTurno();
            return turno;
        }

        // Si el lector abierto ya capturó para otro turno, lo abandona y abre otro en segundo plano; al terminar pide la muestra vigente, si la
        // hay. Vale igual con una petición pendiente que con la captura continua activa sin ella (al terminar un alta o al procesar un toque).
        private void CambiarLectorDeTurno()
        {
            Abandono anterior;
            lock (_peticion)
            {
                // Sin lector: ya está cerrado, o abriéndose y quien lo abre pedirá la muestra vigente.
                if (_cerrado || _reader == null || _turnoSolicitado == 0 || _turnoSolicitado == Turno) return;

                anterior = new Abandono
                {
                    Apertura = _apertura,
                    Turno = _turnoSolicitado,
                    Modo = _modoSolicitado,
                    SinRespuesta = EstaCapturando && _modoSolicitado == Modo.Verificacion,
                    Instante = Stopwatch.GetTimestamp()
                };
                _abandono = anterior;
                _apertura++;
                Interlocked.Exchange(ref _capturandoFlag, 0);
                CerrarEnSegundoPlano(_reader);
                _reader = null;
            }

            Task.Run(() => ReabrirLector(anterior));
        }

        private void ReabrirLector(Abandono anterior)
        {
            string error = EsperarCierre();

            bool avisar;
            lock (_peticion)
            {
                if (_cerrado) return;
                avisar = anterior.SinRespuesta;
                _abandono = null;
            }

            // Al cerrar el lector se pierde su respuesta (Reader.Dispose quita los suscriptores): no se sabrá si alguien puso el dedo.
            // Si la muestra era de un alta ya cerrada no se avisa: la recepción puede haber decidido otra entrada (p. ej. manual) desde entonces.
            if (avisar) EmitirCapturaDescartada("La lectura se interrumpió. Vuelva a colocar el dedo.", anterior.Turno, anterior.Instante);

            if (error == null)
            {
                error = AbrirLector();
                for (int intento = 1; error != null && intento < 3 && !_cerrado && !Abriendo; intento++)
                {
                    Thread.Sleep(500);
                    error = AbrirLector();
                }
            }

            if (error == null)
            {
                IniciarCaptura();
                return;
            }

            // Deja de darse por abierto: la recepción lo reintenta (VigilanteLector) y el alta, al repetir la captura. Si el SDK aún lo está
            // abriendo, el alta sigue pendiente y continúa sola.
            bool abierto;
            int turno = 0;
            Task<string> pendiente = null;
            lock (_peticion)
            {
                if (_cerrado) return;
                // Terminó de abrirse justo al dejar de esperarlo.
                abierto = _reader != null;
                if (!abierto)
                {
                    _isOpen = false;
                    lock (_enrollFmds)
                    {
                        turno = _turno;
                        if (_modoActual == Modo.Enrolamiento && Abriendo) pendiente = _aperturaNativa;
                        else _modoActual = Modo.Ninguno;
                    }
                }
            }

            if (abierto)
            {
                IniciarCaptura();
                return;
            }

            if (pendiente == null)
            {
                NotificarFallo(error, anterior.Turno, anterior.Modo, false, anterior.Instante);
                return;
            }

            lock (_enrollFmds)
            {
                if (turno != _turno) return;
                Emitir(AvisoLector, AperturaLenta, turno, Stopwatch.GetTimestamp());
            }

            // Después del aviso, para que no tape el de que ya se puede poner el dedo.
            ContinuarAlAbrir(pendiente, turno);
        }

        /// <summary>
        /// Cambia a modo Enrolamiento y reinicia el conteo.
        /// Requiere 4 capturas para generar la plantilla final.
        /// Devuelve false, sin tocar nada, si el lector no está abierto o soloTurno ya no es el turno vigente.
        /// </summary>
        public bool IniciarEnrolamiento(int? soloTurno = null)
        {
            return EmpezarEnrolamiento(soloTurno).HasValue;
        }

        // Como IniciarEnrolamiento, pero devuelve el turno nuevo, o null si no empezó.
        internal int? EmpezarEnrolamiento(int? soloTurno)
        {
            int? turno = _isOpen ? CambiarModo(Modo.Enrolamiento, () => EsVigente(soloTurno)) : null;
            if (turno.HasValue) IniciarCaptura();
            return turno;
        }

        /// <summary>
        /// Detiene la captura sin destruir el lector, que queda listo para reanudar operaciones. Devuelve el turno nuevo: lo que estuviera en
        /// curso, incluida la apertura del lector, ya no tiene efecto.
        /// </summary>
        public int Detener()
        {
            return CambiarModo(Modo.Ninguno).Value;
        }

        /// <summary>Como Detener, pero no hace nada si ese turno ya no es el vigente: el lector lo usa otro.</summary>
        internal void DetenerTurno(int turno)
        {
            CambiarModo(Modo.Ninguno, () => EsVigente(turno));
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
            long pedida = Stopwatch.GetTimestamp();
            Interlocked.Increment(ref _totalIniciosCaptura);
            try
            {
                SeamAlIniciarCaptura?.Invoke();
            }
            catch { }

            Reader reader;
            Modo modo;
            int turno, numero = 0, apertura = 0;
            bool deOtroTurno;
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
                // Se está reabriendo: la pide ReabrirLector al terminar.
                if (_reader == null) return;

                reader = _reader;
                deOtroTurno = _turnoSolicitado != 0 && _turnoSolicitado != turno;
                if (!deOtroTurno)
                {
                    // Evitar doble llamada simultánea con Interlocked (seguro entre hilos)
                    if (Interlocked.CompareExchange(ref _capturandoFlag, 1, 0) != 0) return;
                    _modoSolicitado = modo;
                    _turnoSolicitado = turno;
                    numero = ++_numeroPeticion;
                    apertura = _apertura;
                    int dentro;
                    _dentroDelSdk.TryGetValue(reader, out dentro);
                    _dentroDelSdk[reader] = dentro + 1;
                }
            }

            if (deOtroTurno)
            {
                CambiarLectorDeTurno();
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
                    CerrarPorFalla(apertura, turno, modo, "El lector biométrico no responde o fue desconectado.", pedida);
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
                    NotificarFallo("Excepción en captura: " + ex.Message, turno, modo, false, pedida);
                }
                return;
            }
            finally
            {
                lock (_peticion)
                {
                    if (--_dentroDelSdk[reader] == 0) _dentroDelSdk.Remove(reader);
                    Monitor.PulseAll(_peticion);
                }
            }

            if (result == Constants.ResultCode.DP_DEVICE_BUSY)
            {
                // Es la captura continua de este mismo lector: el siguiente toque llegará a esta petición.
                lock (_peticion) { if (_aperturaContinua == apertura) result = Constants.ResultCode.DP_SUCCESS; }
            }

            // Si entretanto se cerró o se reabrió el lector, la respuesta ya no importa.
            if (!TerminarPeticion(apertura, numero, result == Constants.ResultCode.DP_SUCCESS)) return;

            if (result == Constants.ResultCode.DP_SUCCESS) return;

            if (result == Constants.ResultCode.DP_DEVICE_FAILURE ||
                result == Constants.ResultCode.DP_INVALID_DEVICE)
            {
                CerrarPorFalla(apertura, turno, modo, "El dispositivo biométrico fue desconectado.", pedida);
            }
            else if (PedirSiCambioTurno(turno))
            {
                // El rechazo era para el intento anterior.
            }
            else if (result != Constants.ResultCode.DP_DEVICE_BUSY)
            {
                NotificarFallo("Error al iniciar captura: " + result, turno, modo, false, pedida);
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
                if (aceptada) _reintentosOcupado = 0;
                else if (_numeroPeticion == numero) Interlocked.Exchange(ref _capturandoFlag, 0);
                return true;
            }
        }

        // El lector puede tardar en quedar libre. La recepción ya reintenta sola (VigilanteLector); el enrolamiento no tiene quien lo haga:
        // reintenta unos segundos y, si no se libera, lo dice.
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
                Task.Delay(EsperaReintentoMs).ContinueWith(t => IniciarCaptura(turno));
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
            long recibida = 0;
            Modo modoSolicitado = Modo.Ninguno;
            try
            {
                recibida = Stopwatch.GetTimestamp();
                bool pendiente;
                bool lectorPerdido = captureResult != null &&
                    (captureResult.ResultCode == Constants.ResultCode.DP_DEVICE_FAILURE ||
                     captureResult.ResultCode == Constants.ResultCode.DP_INVALID_DEVICE);
                Abandono anterior = null;
                lock (_peticion)
                {
                    if (_cerrado) return;

                    // La muestra es del intento que la pidió, no del que esté vigente al llegar. Si es de un lector ya abandonado no consume
                    // la petición vigente ni pide otra; una vez cerrado, ya se invalidó la decisión.
                    if (apertura != _apertura)
                    {
                        if (_abandono == null || apertura != _abandono.Apertura) return;
                        anterior = _abandono;
                        anterior.SinRespuesta = false;
                    }
                    else if (captureResult != null)
                    {
                        _aperturaContinua = captureResult.ResultCode == Constants.ResultCode.DP_SUCCESS &&
                            captureResult.Quality != Constants.CaptureQuality.DP_QUALITY_CANCELED ? apertura : 0;
                    }

                    pendiente = anterior == null && EstaCapturando;
                    turno = anterior != null ? anterior.Turno : _turnoSolicitado;
                    modoSolicitado = anterior != null ? anterior.Modo : _modoSolicitado;

                    // Liberar la bandera — ya concluyó el intento de captura
                    if (pendiente) Interlocked.Exchange(ref _capturandoFlag, 0);
                }

                // Desconexión física en caliente. La captura continua puede avisar también entre dos peticiones o con el lector detenido:
                // si se ignorara, seguiría dándose por abierto. Si el lector ya se abandonó no hace nada: lo dirá la reapertura.
                if (lectorPerdido)
                {
                    CerrarPorFalla(apertura, turno, modoSolicitado, "El lector biométrico fue desconectado o presentó una falla de hardware.", recibida);
                    return;
                }

                if (!pendiente)
                {
                    // El SDK contestó sin petición pendiente: no pide otra. Si pudo ser un toque, invalida la decisión.
                    if (PuedeSerToque(captureResult))
                    {
                        NotificarCapturaDescartada("La lectura se interrumpió. Vuelva a colocar el dedo.", turno, modoSolicitado, recibida);
                    }
                    return;
                }

                if (turno != Turno)
                {
                    DescartarMuestraAnterior(turno, modoSolicitado, PuedeSerToque(captureResult), recibida);
                    return;
                }

                // Si se detuvo el modo mientras esperábamos, ignorar
                if (_modoActual == Modo.Ninguno) return;

                if (captureResult == null)
                {
                    NotificarCapturaDescartada("El lector no devolvió la captura.", turno, modoSolicitado, recibida);
                    IniciarCaptura();
                    return;
                }

                // Captura vacía o incompleta: se reintenta, pero la lectura se notifica para invalidar la decisión pendiente.
                if (captureResult.Data == null ||
                    captureResult.ResultCode != Constants.ResultCode.DP_SUCCESS)
                {
                    if (captureResult.ResultCode != Constants.ResultCode.DP_DEVICE_BUSY)
                    {
                        NotificarCapturaDescartada("Captura incompleta (" + captureResult.ResultCode + "). Vuelva a colocar el dedo.", turno, modoSolicitado, recibida);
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
                    DescartarMuestraAnterior(turno, modoSolicitado, true, recibida);
                }
                else if (fmd == null)
                {
                    NotificarCapturaDescartada("No se pudieron extraer las características de la huella. Vuelva a colocar el dedo.", turno, modoSolicitado, recibida);
                    IniciarCaptura();
                }
                else if (modoSolicitado == Modo.Verificacion)
                {
                    ProcesarVerificacion(fmd, turno, recibida);
                }
                else if (modoSolicitado == Modo.Enrolamiento)
                {
                    ProcesarEnrolamiento(fmd, turno);
                }
            }
            catch (Exception ex)
            {
                NotificarFallo("Excepción al procesar captura biométrica: " + ex.Message, turno, modoSolicitado, true, recibida);
            }
        }

        // Muestra pedida antes de repetir o cambiar de modo: se descarta (también si trae una huella) y se pide la vigente.
        // En la vista de acceso, como toda captura descartada, invalida la decisión pendiente. Si se pidió allí y llega con un alta abierta,
        // o se pidió en el alta y llega cuando ya se cerró, solo avisa si alguien pudo poner el dedo: abrir o cancelar un alta sin que nadie
        // toque el lector no debe borrar la decisión de la persona anterior. Una decisión posterior no se borra nunca: lo impiden el turno y,
        // si es del mismo, el instante en que llegó la muestra.
        private void DescartarMuestraAnterior(int turno, Modo modoSolicitado, bool pudoTocar, long recibida)
        {
            if (_modoActual == Modo.Verificacion && modoSolicitado == Modo.Verificacion ||
                pudoTocar && (_modoActual == Modo.Verificacion || modoSolicitado == Modo.Verificacion))
            {
                EmitirCapturaDescartada("La lectura se interrumpió. Vuelva a colocar el dedo.", turno, recibida);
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
        private void NotificarHuellaParaVerificar(Fmd fmd, int turno, long recibida)
        {
            var handlers = HuellaParaVerificar;
            if (handlers == null) return;

            HuellaLeidaEventArgs lectura = new HuellaLeidaEventArgs(fmd, turno, recibida);
            foreach (EventHandler<HuellaLeidaEventArgs> handler in handlers.GetInvocationList())
            {
                try
                {
                    handler?.Invoke(this, lectura);
                }
                catch (Exception ex)
                {
                    NotificarFallo("Excepción en suscriptor de verificación: " + ex.Message, turno, Modo.Verificacion, true, lectura.Recibida);
                }
            }
        }

        /// <summary>
        /// Notifica una captura descartada a cada suscriptor de forma aislada, si se pidió para verificar o ya se está verificando.
        /// El modo actual no basta: puede haber cambiado (se abrió un alta) mientras se procesaba la huella de la vista de acceso.
        /// </summary>
        internal void NotificarCapturaDescartada(string motivo, int turno, Modo modoSolicitado, long recibida)
        {
            if (modoSolicitado != Modo.Verificacion && _modoActual != Modo.Verificacion) return;

            EmitirCapturaDescartada(motivo, turno, recibida);
        }

        private void EmitirCapturaDescartada(string motivo, int turno, long recibida)
        {
            Emitir(CapturaDescartada, motivo, turno, recibida);
        }

        private void Emitir(EventHandler<AvisoLectorEventArgs> handlers, string mensaje, int turno, long recibida, bool falloLector = false)
        {
            if (handlers == null) return;

            AvisoLectorEventArgs aviso = new AvisoLectorEventArgs(mensaje, turno, recibida, falloLector);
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
        private void NotificarFallo(string mensaje, int turno, Modo modoSolicitado, bool pudoTocar, long recibida)
        {
            if (modoSolicitado == Modo.Verificacion && (pudoTocar || turno == Turno)) NotificarErrorLector(mensaje, turno, recibida);
            else Emitir(AvisoLector, mensaje, turno, recibida);
        }

        /// <summary>
        /// Invoca defensivamente a cada suscriptor de ErrorLector de forma aislada.
        /// Si un suscriptor lanza una excepción, se aísla y se continúa con los demás.
        /// </summary>
        public void NotificarErrorLector(string mensaje, int turno, long recibida)
        {
            Emitir(ErrorLector, mensaje, turno, recibida, falloLector: true);
        }

        internal void ProcesarVerificacion(Fmd fmd, int turno, long recibida)
        {
            try
            {
                NotificarHuellaParaVerificar(fmd, turno, recibida);
            }
            catch (Exception ex)
            {
                try
                {
                    NotificarFallo("Excepción en verificación: " + ex.Message, turno, Modo.Verificacion, true, recibida);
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
                ProcesarVerificacion(fmd, Turno, Stopwatch.GetTimestamp());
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
                NotificarCapturaDescartada(motivo, Turno, _modoActual, Stopwatch.GetTimestamp());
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
            NotificarErrorLector(mensaje, Turno, Stopwatch.GetTimestamp());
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