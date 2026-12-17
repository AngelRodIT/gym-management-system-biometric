using System.Drawing;
using System.Windows.Forms;

namespace Sistema_Gimnasio
{
    partial class FormAgregar
    {
        private readonly TextBox NombreText = new TextBox();
        private readonly TextBox TelefonoText = new TextBox();
        private readonly TextBox DireccionText = new TextBox();
        private readonly TextBox EdadText = new TextBox();
        private readonly Label lblErrorNombre = DisenoMiembro.Etiqueta("", 9);
        private readonly Label lblErrorTelefono = DisenoMiembro.Etiqueta("", 9);
        private readonly Label lblErrorDireccion = DisenoMiembro.Etiqueta("", 9);
        private readonly Label lblErrorEdad = DisenoMiembro.Etiqueta("", 9);
        private readonly Label lblEstadoGuardado = DisenoMiembro.Etiqueta("", 9);
        private readonly Button ReintentarBut = DisenoMiembro.Boton("Reintentar");
        private Panel panelEstadoGuardado;

        private readonly Label paso = DisenoMiembro.Etiqueta("1 de 2   ·   Datos personales", 10, true);
        private readonly Label lblEstadoDatos = DisenoMiembro.Etiqueta("", 9);
        private readonly Label socio = DisenoMiembro.Etiqueta("", 13, true);
        private readonly Button ContinuarBut = DisenoMiembro.Boton("Continuar  →", true);
        private readonly Button RegresarBut = DisenoMiembro.Boton("Regresar");
        private readonly Button AceptarBut = DisenoMiembro.Boton("Registrar miembro", true);
        private readonly Button RecapturarHuellaBut = DisenoMiembro.Boton("Recapturar huella");
        private readonly Panel panelContenedor = new Panel { Dock = DockStyle.Fill, Margin = Padding.Empty };
        private TableLayoutPanel panelDatosper;
        private TableLayoutPanel panelBiometrico;

        private void InitializeComponent()
        {
            SuspendLayout();
            var raiz = DisenoMiembro.Ventana(this, "Registrar miembro", paso);
            var cancelar = DisenoMiembro.Boton("Cancelar");
            cancelar.DialogResult = DialogResult.Cancel;
            CancelButton = cancelar;
            AcceptButton = ContinuarBut;
            ContinuarBut.Click += ContinuarBut_Click;
            ReintentarBut.Click += ReintentarBut_Click;
            panelEstadoGuardado = DisenoMiembro.Aviso(lblEstadoGuardado, ReintentarBut);

            var datos = DisenoMiembro.Datos();
            DisenoMiembro.Campo(datos, "Nombre completo", NombreText, lblErrorNombre, 0, 1, 2);
            DisenoMiembro.Campo(datos, "Teléfono", TelefonoText, lblErrorTelefono, 0, 2);
            DisenoMiembro.Campo(datos, "Edad (años)", EdadText, lblErrorEdad, 1, 2);
            DisenoMiembro.Campo(datos, "Dirección", DireccionText, lblErrorDireccion, 0, 3, 2);

            lblEstadoDatos.ForeColor = Color.FromArgb(153, 27, 27);
            lblEstadoDatos.Visible = false;
            panelDatosper = DisenoMiembro.Pagina(datos, lblEstadoDatos, ContinuarBut, cancelar);

            RegresarBut.Click += RegresarBut_Click;
            AceptarBut.Click += AceptarBut_Click;
            RecapturarHuellaBut.Click += RecapturarHuellaBut_Click;
            var captura = DisenoMiembro.Grilla(55, 45);
            var guia = DisenoMiembro.Grilla(100);
            guia.Padding = new Padding(18);
            guia.Margin = new Padding(0, 0, 14, 0);
            guia.BackColor = DisenoMiembro.Suave;
            guia.AutoScroll = true;
            guia.RowStyles.Add(new RowStyle(SizeType.AutoSize));
            guia.RowStyles.Add(new RowStyle(SizeType.AutoSize));
            guia.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
            guia.Controls.Add(DisenoMiembro.Etiqueta("Huella digital", 10, true), 0, 0);
            socio.ForeColor = DisenoMiembro.Verde;
            socio.AutoSize = false;
            socio.Height = 40;
            socio.AutoEllipsis = true;
            guia.Controls.Add(socio, 0, 1);
            var instrucciones = DisenoMiembro.Etiqueta(
                "1.  Apoya un dedo en el lector DigitalPersona.\r\n\r\n" +
                "2.  Levántalo entre lecturas y usa el mismo dedo en las " +
                BiometricApp.FingerprintManager.CAPTURAS_REQUERIDAS + " capturas.\r\n\r\n" +
                "3.  Cuando el lector confirme la huella, pulsa Registrar miembro.");
            instrucciones.TextAlign = ContentAlignment.TopLeft;
            instrucciones.Margin = new Padding(0, 12, 0, 0);
            guia.Controls.Add(instrucciones, 0, 2);
            captura.Controls.Add(guia, 0, 0);
            captura.Controls.Add(panelContenedor, 1, 0);
            panelBiometrico = DisenoMiembro.Pagina(captura, panelEstadoGuardado,
                AceptarBut, RecapturarHuellaBut, RegresarBut);
            panelBiometrico.Visible = false;
            var paginas = new Panel { Dock = DockStyle.Fill, Margin = Padding.Empty };
            paginas.Controls.Add(panelDatosper);
            paginas.Controls.Add(panelBiometrico);
            raiz.Controls.Add(paginas, 0, 1);
            ActiveControl = NombreText;
            ResumeLayout(true);
        }
    }
}
