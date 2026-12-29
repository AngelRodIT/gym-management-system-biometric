using DPUruNet;
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.Threading.Tasks;
using System.Windows.Forms;

namespace BiometricApp
{
    public partial class UCVerifyFingerprint : UserControl
    {
        private bool _inicializado = false;

        public UCVerifyFingerprint()
        {
            InitializeComponent();
        }

        #region EVENTO HACIA WPF

        public class HuellaVerificadaEventArgs : EventArgs
        {
            public long IdMiembro { get; set; }
            public string Nombre { get; set; }
            public string Membresia { get; set; }
            public DateTime FechaFin { get; set; }

            /// <summary>Turno del lector en que se pidió la muestra: si ya no es el de la recepción, no se registra la entrada.</summary>
            public int Turno { get; }

            public HuellaVerificadaEventArgs(long id, string nombre, string membresia, DateTime fechaFin, int turno)
            {
                IdMiembro = id;
                Nombre = nombre;
                Membresia = membresia;
                FechaFin = fechaFin;
                Turno = turno;
            }
        }

        public event EventHandler<HuellaVerificadaEventArgs> HuellaVerificada;

        /// <summary>
        /// La huella no pudo identificarse porque SQL Server no respondió al cargar las plantillas
        /// (caché vacía o invalidada). El mensaje es el detalle técnico. La vista de acceso lo muestra
        /// como DatosNoDisponibles con la contingencia.
        /// </summary>
        public event EventHandler<AvisoLectorEventArgs> IdentificacionNoDisponible;

        /// <summary>
        /// Lectura que no identificó a nadie: huella sin coincidencia, captura descartada o fallo del lector
        /// (<see cref="AvisoLectorEventArgs.FalloLector"/>). Toda lectura debe avisar a la vista de acceso para
        /// que invalide resultados pendientes de una persona anterior y muestre «no identificado».
        /// </summary>
        public event EventHandler<AvisoLectorEventArgs> LecturaNoIdentificada;

        private void NotificarLecturaNoIdentificada(string motivo, int turno, long recibida, bool falloLector = false)
        {
            if (IsDisposed) return;
            try
            {
                LecturaNoIdentificada?.Invoke(this, new AvisoLectorEventArgs(motivo, turno, recibida, falloLector));
            }
            catch (Exception ex)
            {
                System.Diagnostics.Debug.WriteLine("Error notificando lectura no identificada: " + ex.Message);
            }
        }

        #endregion

        #region LOAD / UNLOAD

        private void UCVerifyFingerprint_Load(object sender, EventArgs e)
        {
            if (_inicializado) return;
            _inicializado = true;

            // Suscribirse al manager — nunca al SDK directamente
            FingerprintManager.Instance.HuellaParaVerificar += OnHuellaParaVerificar;
            FingerprintManager.Instance.ErrorLector += OnErrorLectorDispositivo;
            FingerprintManager.Instance.AvisoLector += OnAvisoLector;
            FingerprintManager.Instance.VerificacionIniciada += OnVerificacionIniciada;
            FingerprintManager.Instance.ImagenCapturada += OnImagenCapturada;
            FingerprintManager.Instance.CapturaDescartada += OnCapturaDescartada;

            // Precargar la caché biométrica en segundo plano para respuesta instantánea al escanear
            Task.Run(() =>
            {
                try
                {
                    BiometricCache.CargarPlantillas();
                }
                catch (Exception ex)
                {
                    System.Diagnostics.Debug.WriteLine("Error al precargar caché biométrica: " + ex.Message);
                }
            });

            // Abrir el dispositivo puede tardar y la interfaz no lo espera. Si entretanto se cierra la recepción o empieza un alta, el turno
            // cambia y no se verifica. Un fallo solo se muestra aquí: nadie ha tocado el lector, así que no invalida ninguna decisión.
            FingerprintManager lector = FingerprintManager.Instance;
            int turno = lector.Turno;
            ActualizarTexto("Conectando con el lector…", lblPlaceFinger.ForeColor);
            lector.AbrirAsync().ContinueWith(apertura =>
            {
                if (apertura.Result != null)
                {
                    UltimoFallo = apertura.Result;
                    ActualizarTexto("Lector no disponible.", Color.Red);
                }
                else if (!lector.IniciarVerificacion(turno) && lector.Reservado) ActualizarTexto("Lector en pausa.", lblPlaceFinger.ForeColor);
            });
        }

        /// <summary>Motivo del último fallo del lector desde que empezó a verificar, o null. Se puede leer desde cualquier hilo.</summary>
        public string UltimoFallo { get; private set; }

        // Turno en que la recepción empezó a leer por última vez.
        private volatile int _turnoIniciado;
        // Un aviso y el principio de una lectura llegan por hilos distintos: el motivo no debe guardarse después de haberse quitado.
        private readonly object _falloLock = new object();

        // Quita el último aviso: el lector lee. Pedir el dedo solo es cierto durante ese turno, así que se comprueba al pintarlo.
        private void OnVerificacionIniciada(object sender, int turno)
        {
            lock (_falloLock)
            {
                _turnoIniciado = turno;
                UltimoFallo = null;
            }
            ActualizarTexto("Coloque su dedo en el lector.", Color.Green, () => FingerprintManager.Instance.SigueEnRecepcion(turno));
        }

        #endregion

        #region VERIFICACION

        private readonly object _bitmapsPendientesLock = new object();
        private readonly System.Collections.Generic.HashSet<Bitmap> _bitmapsPendientes = new System.Collections.Generic.HashSet<Bitmap>();

        /// <summary>
        /// Seam para interceptar el encolado de delegados UI en pruebas unitarias deterministas.
        /// </summary>
        public Action<Action> SeamEncolarDelegado { get; set; }

        /// <summary>
        /// Seam para simular/verificar intercalación de concurrencia antes de asignar el bitmap en UI.
        /// </summary>
        public Action SeamAntesDeAsignar { get; set; }

        /// <summary>
        /// Objeto de sincronización para bitmaps pendientes y transición de ownership hacia la UI.
        /// </summary>
        public object BitmapsPendientesLock => _bitmapsPendientesLock;

        /// <summary>
        /// Método de verificación de regresión para asegurar que otro hilo no puede intercalar
        /// DrenarBitmapsPendientes ni adquirir el lock mientras la sección crítica está activa.
        /// </summary>
        public bool ProbarExclusionConcurrenteDrenar()
        {
            lock (_bitmapsPendientesLock)
            {
                bool lockAdquiridoPorOtroHilo = false;
                var t = new System.Threading.Thread(() =>
                {
                    if (System.Threading.Monitor.TryEnter(_bitmapsPendientesLock, 0))
                    {
                        try
                        {
                            lockAdquiridoPorOtroHilo = true;
                        }
                        finally
                        {
                            System.Threading.Monitor.Exit(_bitmapsPendientesLock);
                        }
                    }
                });
                t.Start();
                t.Join(200);
                return !lockAdquiridoPorOtroHilo;
            }
        }

        /// <summary>
        /// Cantidad de bitmaps encolados actualmente pendientes de renderizado por la UI.
        /// </summary>
        public int CantidadBitmapsPendientes
        {
            get
            {
                lock (_bitmapsPendientesLock)
                {
                    return _bitmapsPendientes.Count;
                }
            }
        }

        /// <summary>
        /// Drena y dispone todos los bitmaps pendientes de renderizado de forma thread-safe e idempotente.
        /// Evita fugas de memoria nativa si el control se cierra o dispone antes de ejecutar delegados BeginInvoke.
        /// </summary>
        public void DrenarBitmapsPendientes()
        {
            lock (_bitmapsPendientesLock)
            {
                if (_bitmapsPendientes.Count == 0) return;
                var pendientes = new System.Collections.Generic.List<Bitmap>(_bitmapsPendientes);
                _bitmapsPendientes.Clear();

                foreach (var b in pendientes)
                {
                    try { b?.Dispose(); } catch { }
                }
            }
        }

        public void MostrarImagen(Bitmap bmp)
        {
            if (bmp == null) return;
            if ((!IsHandleCreated && SeamEncolarDelegado == null) || IsDisposed)
            {
                try { bmp?.Dispose(); } catch { }
                return;
            }

            lock (_bitmapsPendientesLock)
            {
                if (IsDisposed)
                {
                    try { bmp?.Dispose(); } catch { }
                    return;
                }
                _bitmapsPendientes.Add(bmp);
            }

            bool delegadoEncolado = false;
            try
            {
                Action asignarBmp = () =>
                {
                    bool eliminadoDelConjunto = false;
                    Image imagenPreviaADisponer = null;
                    bool debeDisponerBmp = false;

                    try
                    {
                        lock (_bitmapsPendientesLock)
                        {
                            eliminadoDelConjunto = _bitmapsPendientes.Remove(bmp);

                            // Si ya no estaba en el conjunto, fue drenado y dispuesto por Dispose() / DrenarBitmapsPendientes()
                            if (!eliminadoDelConjunto)
                            {
                                return;
                            }

                            SeamAntesDeAsignar?.Invoke();

                            if (IsDisposed || pbFingerprint == null || pbFingerprint.IsDisposed)
                            {
                                // Si el control está disposed, el delegado debe disponer el bitmap dentro de la sección crítica y no asignarlo.
                                try { bmp.Dispose(); } catch { }
                                return;
                            }

                            try
                            {
                                imagenPreviaADisponer = pbFingerprint.Image;
                                pbFingerprint.Image = bmp;
                                if (imagenPreviaADisponer != null)
                                {
                                    try { imagenPreviaADisponer.Dispose(); } catch { }
                                    imagenPreviaADisponer = null;
                                }
                            }
                            catch
                            {
                                debeDisponerBmp = true;
                            }
                        }
                    }
                    catch
                    {
                        debeDisponerBmp = true;
                    }
                    finally
                    {
                        // Asegura remoción del conjunto de pendientes
                        lock (_bitmapsPendientesLock)
                        {
                            _bitmapsPendientes.Remove(bmp);
                        }

                        if (imagenPreviaADisponer != null)
                        {
                            try { imagenPreviaADisponer.Dispose(); } catch { }
                        }

                        if (debeDisponerBmp && eliminadoDelConjunto)
                        {
                            try { bmp?.Dispose(); } catch { }
                        }
                    }
                };

                if (SeamEncolarDelegado != null)
                {
                    SeamEncolarDelegado(asignarBmp);
                    delegadoEncolado = true;
                }
                else if (pbFingerprint != null && pbFingerprint.InvokeRequired)
                {
                    pbFingerprint.BeginInvoke(asignarBmp);
                    delegadoEncolado = true;
                }
                else
                {
                    asignarBmp();
                    delegadoEncolado = true;
                }
            }
            catch (Exception ex)
            {
                if (!delegadoEncolado)
                {
                    lock (_bitmapsPendientesLock)
                    {
                        _bitmapsPendientes.Remove(bmp);
                    }
                    try { bmp?.Dispose(); } catch { }
                }
                System.Diagnostics.Debug.WriteLine("Error al mostrar imagen en UCVerifyFingerprint: " + ex.Message);
            }
        }

        private void OnImagenCapturada(object sender, FingerprintManager.ImagenCapturaEventArgs e)
        {
            if (!IsHandleCreated || IsDisposed || e == null || e.RawImage == null) return;

            Bitmap bmp = null;
            BitmapData data = null;
            bool entregadoAMostrar = false;

            try
            {
                byte[] rgb = new byte[e.RawImage.Length * 3];
                for (int i = 0; i < e.RawImage.Length; i++)
                {
                    rgb[i * 3] = e.RawImage[i];
                    rgb[i * 3 + 1] = e.RawImage[i];
                    rgb[i * 3 + 2] = e.RawImage[i];
                }

                bmp = new Bitmap(e.Width, e.Height, PixelFormat.Format24bppRgb);

                data = bmp.LockBits(
                    new Rectangle(0, 0, bmp.Width, bmp.Height),
                    ImageLockMode.WriteOnly,
                    PixelFormat.Format24bppRgb);

                try
                {
                    for (int y = 0; y < bmp.Height; y++)
                    {
                        IntPtr ptr = data.Scan0 + data.Stride * y;
                        System.Runtime.InteropServices.Marshal.Copy(
                            rgb, y * bmp.Width * 3, ptr, bmp.Width * 3);
                    }
                }
                finally
                {
                    bmp.UnlockBits(data);
                    data = null;
                }

                if (IsDisposed || !IsHandleCreated)
                {
                    bmp.Dispose();
                    bmp = null;
                    return;
                }

                entregadoAMostrar = true;
                MostrarImagen(bmp);
            }
            catch (Exception ex)
            {
                if (!entregadoAMostrar && bmp != null)
                {
                    try { bmp.Dispose(); } catch { }
                    bmp = null;
                }
                System.Diagnostics.Debug.WriteLine("Error al renderizar imagen de huella: " + ex.Message);
            }
        }

        private void OnHuellaParaVerificar(object sender, HuellaLeidaEventArgs e)
        {
            if (!IsHandleCreated || IsDisposed) return;
            VerificarEnBaseDeDatos(e.Huella, e.Turno, e.Recibida);
        }

        private void OnCapturaDescartada(object sender, AvisoLectorEventArgs e)
        {
            // Captura incompleta o sin características: no identifica a nadie, pero alguien está delante del lector.
            // Se avisa SIEMPRE a la vista de acceso para que invalide la decisión pendiente y limpie el panel.
            if (IsDisposed) return;
            if (IsHandleCreated)
            {
                MostrarDescarte(e.Mensaje, e.Turno);
            }
            NotificarLecturaNoIdentificada(e.Mensaje ?? "Captura incompleta. Vuelva a colocar el dedo.", e.Turno, e.Recibida);
        }

        private void OnErrorLectorDispositivo(object sender, AvisoLectorEventArgs e)
        {
            // Error del lector (FingerprintManager): también es una lectura que no identificó a nadie, marcada como fallo del lector.
            MostrarError(e.Mensaje);
            if (IsHandleCreated && !IsDisposed)
            {
                NotificarLecturaNoIdentificada(e.Mensaje, e.Turno, e.Recibida, falloLector: true);
            }
        }

        // Puede llegar, o pintarse, cuando la recepción ya volvió a leer: entonces el lector pide el dedo y el aviso no vale. No basta el
        // turno del aviso: el fallo de un alta anterior sí se muestra si dejó a la recepción sin lector (#88).
        private void OnAvisoLector(object sender, AvisoLectorEventArgs e)
        {
            FingerprintManager lector = FingerprintManager.Instance;
            Func<bool> vigente = () => !lector.IsOpen || lector.ModoActual != FingerprintManager.Modo.Verificacion;
            lock (_falloLock)
            {
                if (!vigente()) return;
                UltimoFallo = e.Mensaje;
            }
            ActualizarTexto("Error: " + e.Mensaje, Color.Red, vigente);
        }

        // Si desde entonces la recepción empezó otro turno, el lector ya pide el dedo: el descarte de antes no lo tapa (#90).
        private void MostrarDescarte(string mensaje, int turno)
        {
            if (turno >= _turnoIniciado) MostrarError(mensaje, () => turno >= _turnoIniciado);
        }

        private void MostrarError(string mensaje, Func<bool> vigente = null)
        {
            UltimoFallo = mensaje;
            ActualizarTexto("Error: " + mensaje, Color.Red, vigente);
        }

        private void ActualizarTexto(string texto, Color color, Func<bool> vigente = null)
        {
            if (!IsHandleCreated || IsDisposed) return;

            Action actualizarTexto = () =>
            {
                if (!IsDisposed && lblPlaceFinger != null && (vigente == null || vigente()))
                {
                    lblPlaceFinger.Text = texto;
                    lblPlaceFinger.ForeColor = color;
                }
            };

            try
            {
                if (lblPlaceFinger.InvokeRequired)
                    lblPlaceFinger.BeginInvoke(actualizarTexto);
                else
                    actualizarTexto();
            }
            catch (InvalidOperationException)
            {
                // La recepción se está cerrando.
            }
        }

        private void VerificarEnBaseDeDatos(Fmd fingerFmd, int turno, long recibida)
        {
            if (IsDisposed || fingerFmd == null) return;

            try
            {
                // Identificación 1:N optimizada utilizando la caché en memoria
                FingerprintManager lector = FingerprintManager.Instance;
                var match = BiometricCache.Identificar(fingerFmd);

                if (!lector.SigueEnRecepcion(turno))
                {
                    // Mientras se identificaba (puede esperar a SQL) empezó un alta o se detuvo la recepción: no se registra la entrada.
                    const string motivo = "La lectura se interrumpió. Vuelva a colocar el dedo.";
                    MostrarDescarte(motivo, turno);
                    NotificarLecturaNoIdentificada(motivo, turno, recibida);
                }
                else if (match != null && match.Exitoso)
                {
                    if (!IsDisposed)
                    {
                        HuellaVerificada?.Invoke(this,
                            new HuellaVerificadaEventArgs(match.IdMiembro, match.Nombre, match.Membresia, match.FechaFin, turno));
                    }
                }
                else if (match != null && match.DatosNoDisponibles)
                {
                    MostrarError(match.MensajeError ?? "Base de datos no disponible");
                    if (!IsDisposed)
                    {
                        IdentificacionNoDisponible?.Invoke(this, new AvisoLectorEventArgs(match.MensajeError ?? "Base de datos no disponible", turno, recibida));
                    }
                }
                else
                {
                    // Huella sin coincidencia (o resultado nulo): avisar SIEMPRE a la vista de acceso.
                    string motivo = match != null && !string.IsNullOrEmpty(match.MensajeError)
                        ? match.MensajeError
                        : "La huella no coincide con ningún socio registrado.";
                    if (match != null && !string.IsNullOrEmpty(match.MensajeError))
                    {
                        MostrarError(match.MensajeError);
                    }
                    NotificarLecturaNoIdentificada(motivo, turno, recibida);
                }
            }
            catch (Exception ex)
            {
                System.Diagnostics.Debug.WriteLine("Error durante la verificación biométrica: " + ex.Message);
                NotificarLecturaNoIdentificada("Error durante la identificación: " + ex.Message, turno, recibida);
            }
        }

        #endregion

        #region DISPOSE

        public void DetenerLector()
        {
            _inicializado = false;
            FingerprintManager.Instance.HuellaParaVerificar -= OnHuellaParaVerificar;
            FingerprintManager.Instance.ErrorLector -= OnErrorLectorDispositivo;
            FingerprintManager.Instance.AvisoLector -= OnAvisoLector;
            FingerprintManager.Instance.VerificacionIniciada -= OnVerificacionIniciada;
            FingerprintManager.Instance.ImagenCapturada -= OnImagenCapturada;
            FingerprintManager.Instance.CapturaDescartada -= OnCapturaDescartada;
            FingerprintManager.Instance.DetenerVerificacion();
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                DetenerLector();
                lock (_bitmapsPendientesLock)
                {
                    DrenarBitmapsPendientes();

                    if (pbFingerprint != null && pbFingerprint.Image != null)
                    {
                        var img = pbFingerprint.Image;
                        pbFingerprint.Image = null;
                        try { img.Dispose(); } catch { }
                    }
                }

                if (components != null)
                    components.Dispose();
            }
            base.Dispose(disposing);
        }

        #endregion
    }
}