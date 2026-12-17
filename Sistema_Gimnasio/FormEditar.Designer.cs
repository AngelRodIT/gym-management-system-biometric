using System.Drawing;
using System.Windows.Forms;

namespace Sistema_Gimnasio
{
    partial class FormEditar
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

        private readonly Button ContinuarBut = DisenoMiembro.Boton("Guardar cambios", true);

        private void InitializeComponent()
        {
            SuspendLayout();
            var identificador = DisenoMiembro.Etiqueta("Miembro #" + _idUsuario, 10, true);
            var raiz = DisenoMiembro.Ventana(this, "Editar miembro", identificador);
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
            raiz.Controls.Add(DisenoMiembro.Pagina(datos, panelEstadoGuardado, ContinuarBut, cancelar), 0, 1);
            ActiveControl = NombreText;
            ResumeLayout(true);
        }
    }
}
