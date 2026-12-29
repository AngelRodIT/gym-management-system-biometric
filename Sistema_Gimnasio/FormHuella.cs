using System;
using System.Diagnostics;
using System.Drawing;
using System.Windows.Forms;
using BiometricApp;
using DPUruNet;
using Gym_System.Core;
using Sistema_Gimnasio.Seguridad;

namespace Sistema_Gimnasio
{
    /// <summary>
    /// Registra o reemplaza la huella de un socio que ya existe (#81), con la misma captura de 4 lecturas del alta.
    /// Devuelve DialogResult.OK solo cuando la huella quedó guardada.
    /// </summary>
    public sealed class FormHuella : Form
    {
        private readonly long _idMiembro;
        private readonly HuellaMiembro_conexion _huellas = new HuellaMiembro_conexion();
        // Huella que el operador confirmó reemplazar; null si confirmó que el socio no tenía.
        private string _marcaConfirmada;
        private bool _guardandoEnCurso;
        private frmDBEnrollment _captura;

        private readonly Panel panelContenedor = new Panel { Dock = DockStyle.Fill, Margin = Padding.Empty };
        private readonly Label lblEstadoGuardado = DisenoMiembro.Etiqueta("", 9);
        private readonly Button ReintentarBut = DisenoMiembro.Boton("Reintentar");
        private readonly Button GuardarBut = DisenoMiembro.Boton("Guardar huella", true);
        private readonly Button RecapturarBut = DisenoMiembro.Boton("Repetir captura");
        private readonly Panel panelEstadoGuardado;

        /// <summary>Vuelve a preguntar cuando la huella del socio cambió durante la captura (seam de pruebas).</summary>
        internal Func<bool> PreguntarReemplazo { get; set; }

        /// <summary>Convierte la captura en el XML que se guarda (seam de pruebas: el SDK necesita el runtime nativo del lector).</summary>
        internal Func<Fmd, string> SerializarPlantilla { get; set; } = Fmd.SerializeXml;

        /// <param name="marcaConfirmada">
        /// Marca (<see cref="HuellaMiembro_conexion.ObtenerMarca"/>) de la huella que el operador confirmó reemplazar; null si no tenía.
        /// </param>
        public FormHuella(long idMiembro, string nombreSocio, string marcaConfirmada)
        {
            _idMiembro = idMiembro;
            _marcaConfirmada = marcaConfirmada;
            PreguntarReemplazo = () => MessageBox.Show(
                this,
                "La huella de este socio cambió en otro puesto mientras capturabas. ¿Quieres guardar de todos modos la que acabas de capturar?",
                "La huella cambió",
                MessageBoxButtons.YesNo,
                MessageBoxIcon.Warning,
                MessageBoxDefaultButton.Button2) == DialogResult.Yes;

            SuspendLayout();
            var raiz = DisenoMiembro.Ventana(this, marcaConfirmada != null ? "Reemplazar huella" : "Registrar huella",
                DisenoMiembro.Etiqueta("Miembro #" + idMiembro, 10, true));
            var cancelar = DisenoMiembro.Boton("Cancelar");
            cancelar.DialogResult = DialogResult.Cancel;
            CancelButton = cancelar;
            panelEstadoGuardado = DisenoMiembro.Aviso(lblEstadoGuardado, ReintentarBut);
            var captura = DisenoMiembro.Captura(DisenoMiembro.Etiqueta(nombreSocio ?? string.Empty, 13, true), panelContenedor, GuardarBut.Text);
            raiz.Controls.Add(DisenoMiembro.Pagina(captura, panelEstadoGuardado, GuardarBut, RecapturarBut, cancelar), 0, 1);
            ResumeLayout(true);

            GuardarBut.Click += (s, e) => IntentarGuardar();
            ReintentarBut.Click += (s, e) => IntentarGuardar();
            RecapturarBut.Click += (s, e) => RepetirCaptura();
            Load += (s, e) => FingerprintManager.Instance.Reservar(this);
            Shown += (s, e) => AbrirCaptura();
            FormClosing += (s, e) => CerrarCaptura();
            Disposed += (s, e) => FingerprintManager.Instance.Liberar(this);
            RegistroFormulariosAbiertos.Registrar(this);
        }

        private void AbrirCaptura()
        {
            CerrarCaptura();
            _captura = new frmDBEnrollment { TopLevel = false, Dock = DockStyle.Fill };
            panelContenedor.Controls.Add(_captura);
            _captura.Show();
        }

        private void RepetirCaptura()
        {
            if (_guardandoEnCurso)
            {
                return;
            }

            MostrarEstado(string.Empty, false);
            if (_captura != null && !_captura.IsDisposed && FingerprintManager.Instance.IsOpen)
            {
                _captura.ReiniciarEnrolamiento();
                return;
            }

            // El lector no estaba disponible o se desconectó: al abrir de nuevo la captura se vuelve a buscar.
            AbrirCaptura();
        }

        private void IntentarGuardar()
        {
            if (_guardandoEnCurso)
            {
                return;
            }

            Fmd plantilla = _captura != null && !_captura.IsDisposed ? _captura.TemplateHuellaFinal : null;
            if (plantilla == null)
            {
                MostrarEstado("Completa las " + FingerprintManager.CAPTURAS_REQUERIDAS + " capturas antes de guardar.", false);
                return;
            }

            long sesion = SesionOperador.Generacion;
            _guardandoEnCurso = true;
            GuardarBut.Enabled = RecapturarBut.Enabled = ReintentarBut.Enabled = false;
            try
            {
                string plantillaXml = SerializarPlantilla(plantilla);
                while (true)
                {
                    try
                    {
                        GuardadoHuella.Guardar(plantilla, _idMiembro, version => _huellas.Guardar(_idMiembro, plantillaXml, _marcaConfirmada, version, sesion));
                        break;
                    }
                    catch (HuellaCambioException ex)
                    {
                        // Lo confirmado ya no es lo que hay: se pregunta otra vez, y de nuevo si vuelve a cambiar.
                        if (!PreguntarReemplazo())
                        {
                            MostrarEstado(ex.MarcaActual == null
                                ? "No se guardó: la huella se quitó en otro puesto y el socio queda sin huella."
                                : "No se guardó: el socio queda con la huella que se registró en el otro puesto.", false);
                            return;
                        }

                        // La pregunta puede seguir abierta tras un relevo, con este formulario ya oculto: solo vale en la sesión en que se hizo (#122).
                        if (!SesionOperador.EstaAutenticado || SesionOperador.Generacion != sesion)
                        {
                            const string aviso = "No se guardó la huella: la sesión cambió antes de confirmar. Vuelve a intentarlo desde la ficha del socio.";
                            MostrarEstado(aviso, false);
                            if (SesionOperador.EstaAutenticado)
                            {
                                MessageBox.Show(aviso, "Huella", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                            }

                            return;
                        }

                        _marcaConfirmada = ex.MarcaActual;
                    }
                }

                // El siguiente intento de acceso ya compara contra la huella nueva.
                BiometricCache.Invalidar();
                DialogResult = DialogResult.OK;
                Close();
            }
            catch (Exception ex) when (ex is AutorizacionException || ex is HuellaDuplicadaException || ex is EsquemaIncompletoException)
            {
                // Reintentar con la misma captura no cambiaría nada.
                MostrarEstado(ex.Message, false);
            }
            catch (HuellaSinComprobarException ex)
            {
                MostrarEstado(ex.Message, true);
            }
            catch (Exception ex)
            {
                MostrarEstado("No se pudo confirmar el guardado de la huella. La captura se conserva; pulsa Reintentar. Detalle: " + ex.Message, true);
            }
            finally
            {
                _guardandoEnCurso = false;
                GuardarBut.Enabled = RecapturarBut.Enabled = ReintentarBut.Enabled = true;
            }
        }

        private void MostrarEstado(string mensaje, bool permitirReintento)
        {
            lblEstadoGuardado.Text = mensaje;
            lblEstadoGuardado.ForeColor = Color.FromArgb(153, 27, 27);
            panelEstadoGuardado.BackColor = Color.FromArgb(254, 242, 242);
            ReintentarBut.Visible = permitirReintento;
            panelEstadoGuardado.Visible = mensaje.Length > 0;
        }

        private void CerrarCaptura()
        {
            if (_captura == null)
            {
                return;
            }

            try
            {
                if (!_captura.IsDisposed)
                {
                    _captura.Close();
                    _captura.Dispose();
                }
            }
            catch (Exception ex)
            {
                Debug.WriteLine("Error al cerrar la captura de huella: " + ex.Message);
            }

            _captura = null;
        }
    }
}
