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

            /// <summary>Turno del lector en que se puso el dedo: si ya no es el de la recepción, no se registra la entrada.</summary>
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
        /// (caché vacía o invalidada). El argumento es el detalle técnico. La vista de acceso lo muestra
        /// como DatosNoDisponibles con la contingencia.
        /// </summary>
        public event EventHandler<string> IdentificacionNoDisponible;

        /// <summary>
        /// Lectura que no identificó a nadie: huella sin coincidencia o error del lector. Toda lectura debe avisar
        /// a la vista de acceso para que invalide resultados pendientes de una persona anterior y muestre
        /// «no identificado». El argumento es el motivo legible.
        /// </summary>
        public event EventHandler<string> LecturaNoIdentificada;

        private void NotificarLecturaNoIdentificada(string motivo)
        {
            if (IsDisposed) return;
            try
            {
                LecturaNoIdentificada?.Invoke(this, motivo);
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
            FingerprintManager.Instance.AvisoLector += OnErrorLector;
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
                if (apertura.Result != null) ActualizarTexto("Lector no disponible.", Color.Red);
                else if (!lector.IniciarVerificacion(turno) && lector.Reservado) ActualizarTexto("Lector en pausa.", lblPlaceFinger.ForeColor);
            });
        }

        // Quita el último aviso: el lector lee. Pedir el dedo solo es cierto mientras se verifica.
        private void OnVerificacionIniciada(object sender, EventArgs e)
        {
            ActualizarTexto("Coloque su dedo en el lector.", Color.Green);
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

        private void OnHuellaParaVerificar(object sender, Fmd fmd)
        {
            if (!IsHandleCreated || IsDisposed) return;
            VerificarEnBaseDeDatos(fmd);
        }

        private void OnCapturaDescartada(object sender, string motivo)
        {
            // Captura incompleta o sin características: no identifica a nadie, pero alguien está delante del lector.
            // Se avisa SIEMPRE a la vista de acceso para que invalide la decisión pendiente y limpie el panel.
            if (IsDisposed) return;
            if (IsHandleCreated)
            {
                OnErrorLector(sender, motivo);
            }
            NotificarLecturaNoIdentificada(motivo ?? "Captura incompleta. Vuelva a colocar el dedo.");
        }

        private void OnErrorLectorDispositivo(object sender, string mensaje)
        {
            // Error del lector (FingerprintManager): también es una lectura que no identificó a nadie.
            OnErrorLector(sender, mensaje);
            if (IsHandleCreated && !IsDisposed)
            {
                NotificarLecturaNoIdentificada("Error del lector: " + mensaje);
            }
        }

        private void OnErrorLector(object sender, string mensaje)
        {
            ActualizarTexto("Error: " + mensaje, Color.Red);
        }

        private void ActualizarTexto(string texto, Color color)
        {
            if (!IsHandleCreated || IsDisposed) return;

            Action actualizarTexto = () =>
            {
                if (!IsDisposed && lblPlaceFinger != null)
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

        private void VerificarEnBaseDeDatos(Fmd fingerFmd)
        {
            if (IsDisposed || fingerFmd == null) return;

            try
            {
                // Identificación 1:N optimizada utilizando la caché en memoria
                FingerprintManager lector = FingerprintManager.Instance;
                int turno = lector.Turno;
                var match = BiometricCache.Identificar(fingerFmd);

                if (!lector.SigueEnRecepcion(turno))
                {
                    // Mientras se identificaba (puede esperar a SQL) empezó un alta o se detuvo la recepción: no se registra la entrada.
                    // Si el alta ya se cerró, la recepción puede haber decidido otra entrada desde entonces: no se borra.
                    const string motivo = "La lectura se interrumpió. Vuelva a colocar el dedo.";
                    if (lector.Reservado) NotificarLecturaNoIdentificada(motivo);
                    else OnErrorLector(this, motivo);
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
                    OnErrorLector(this, match.MensajeError ?? "Base de datos no disponible");
                    if (!IsDisposed)
                    {
                        IdentificacionNoDisponible?.Invoke(this, match.MensajeError ?? "Base de datos no disponible");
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
                        OnErrorLector(this, match.MensajeError);
                    }
                    NotificarLecturaNoIdentificada(motivo);
                }
            }
            catch (Exception ex)
            {
                System.Diagnostics.Debug.WriteLine("Error durante la verificación biométrica: " + ex.Message);
                NotificarLecturaNoIdentificada("Error durante la identificación: " + ex.Message);
            }
        }

        #endregion

        #region DISPOSE

        public void DetenerLector()
        {
            _inicializado = false;
            FingerprintManager.Instance.HuellaParaVerificar -= OnHuellaParaVerificar;
            FingerprintManager.Instance.ErrorLector -= OnErrorLectorDispositivo;
            FingerprintManager.Instance.AvisoLector -= OnErrorLector;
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