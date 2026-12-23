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
        private readonly Func<long, string, bool, bool> _guardar;
        private bool _reemplazoConfirmado;
        private bool _guardandoEnCurso;
        private frmDBEnrollment _captura;

        private readonly Panel panelContenedor = new Panel { Dock = DockStyle.Fill, Margin = Padding.Empty };
        private readonly Label lblEstadoGuardado = DisenoMiembro.Etiqueta("", 9);
        private readonly Button ReintentarBut = DisenoMiembro.Boton("Reintentar");
        private readonly Button GuardarBut = DisenoMiembro.Boton("Guardar huella", true);
        private readonly Button RecapturarBut = DisenoMiembro.Boton("Repetir captura");
        private readonly Panel panelEstadoGuardado;

        /// <summary>Pregunta si se reemplaza la huella que otro puesto registró durante la captura (seam de pruebas).</summary>
        internal Func<bool> PreguntarReemplazo { get; set; }

        /// <summary>Convierte la captura en el XML que se guarda (seam de pruebas: el SDK necesita el runtime nativo del lector).</summary>
        internal Func<Fmd, string> SerializarPlantilla { get; set; } = Fmd.SerializeXml;

        /// <param name="reemplazoConfirmado">true si el operador ya confirmó que se reemplaza la huella anterior.</param>
        public FormHuella(long idMiembro, string nombreSocio, bool reemplazoConfirmado)
            : this(idMiembro, nombreSocio, reemplazoConfirmado,
                (id, plantilla, reemplazar) => new HuellaMiembro_conexion().Guardar(id, plantilla, reemplazar))
        {
        }

        internal FormHuella(long idMiembro, string nombreSocio, bool reemplazoConfirmado, Func<long, string, bool, bool> guardar)
        {
            _idMiembro = idMiembro;
            _reemplazoConfirmado = reemplazoConfirmado;
            _guardar = guardar ?? throw new ArgumentNullException(nameof(guardar));
            PreguntarReemplazo = () => MessageBox.Show(
                this,
                "Este socio ya tiene una huella: se registró mientras capturabas. ¿Quieres reemplazarla por la que acabas de capturar?",
                "Reemplazar huella",
                MessageBoxButtons.YesNo,
                MessageBoxIcon.Warning,
                MessageBoxDefaultButton.Button2) == DialogResult.Yes;

            SuspendLayout();
            var raiz = DisenoMiembro.Ventana(this, reemplazoConfirmado ? "Reemplazar huella" : "Registrar huella",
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
            Shown += (s, e) => AbrirCaptura();
            FormClosing += (s, e) => CerrarCaptura();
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

            _guardandoEnCurso = true;
            GuardarBut.Enabled = RecapturarBut.Enabled = ReintentarBut.Enabled = false;
            try
            {
                string plantillaXml = SerializarPlantilla(plantilla);
                try
                {
                    _guardar(_idMiembro, plantillaXml, _reemplazoConfirmado);
                }
                catch (HuellaYaRegistradaException)
                {
                    if (!PreguntarReemplazo())
                    {
                        MostrarEstado("No se guardó: el socio conserva la huella que ya tenía.", false);
                        return;
                    }

                    _reemplazoConfirmado = true;
                    _guardar(_idMiembro, plantillaXml, true);
                }

                // El siguiente intento de acceso ya compara contra la huella nueva.
                BiometricCache.Invalidar();
                DialogResult = DialogResult.OK;
                Close();
            }
            catch (AutorizacionException ex)
            {
                MostrarEstado(ex.Message, false);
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
