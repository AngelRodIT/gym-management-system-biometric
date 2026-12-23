using System.Drawing;
using System.Drawing.Drawing2D;
using System.Windows.Forms;

namespace Sistema_Gimnasio
{
    internal static class DisenoMiembro
    {
        internal static readonly Color Verde = Color.FromArgb(70, 92, 46);
        internal static readonly Color Suave = Color.FromArgb(243, 246, 240);
        private static readonly Color Borde = Color.FromArgb(205, 214, 198);
        private static readonly Color Texto = Color.FromArgb(32, 41, 31);
        private static readonly Color Error = Color.FromArgb(153, 27, 27);

        internal static TableLayoutPanel Grilla(params float[] anchos)
        {
            var tabla = new TableLayoutPanel
            {
                Dock = DockStyle.Fill, Margin = Padding.Empty, ColumnCount = anchos.Length,
                BackColor = Color.Transparent
            };
            foreach (float ancho in anchos)
                tabla.ColumnStyles.Add(new ColumnStyle(ancho == 0 ? SizeType.AutoSize : SizeType.Percent, ancho));
            return tabla;
        }

        internal static Label Etiqueta(string texto, float puntos = 10, bool negrita = false)
        {
            return new Label
            {
                AutoSize = true, Dock = DockStyle.Fill, Text = texto, UseMnemonic = false,
                Font = new Font("Segoe UI", puntos, negrita ? FontStyle.Bold : FontStyle.Regular),
                TextAlign = ContentAlignment.MiddleLeft, Margin = Padding.Empty
            };
        }

        internal static Button Boton(string texto, bool principal = false)
        {
            var boton = new Button
            {
                Text = texto, AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink,
                MinimumSize = new Size(105, 38), Padding = new Padding(12, 5, 12, 5),
                Margin = new Padding(8, 0, 0, 0), FlatStyle = FlatStyle.Flat,
                BackColor = principal ? Verde : Color.White, ForeColor = principal ? Color.White : Verde,
                Font = new Font("Segoe UI", 10, FontStyle.Bold), Cursor = Cursors.Hand,
                Anchor = AnchorStyles.Right
            };
            boton.FlatAppearance.BorderColor = principal ? Verde : Borde;
            boton.FlatAppearance.MouseOverBackColor = principal ? Color.FromArgb(53, 73, 34) : Suave;
            boton.FlatAppearance.MouseDownBackColor = principal ? Color.FromArgb(41, 58, 26) : Borde;
            return boton;
        }

        internal static TableLayoutPanel Ventana(Form ventana, string titulo, Label paso)
        {
            ventana.Text = "Zona Fitness";
            ventana.StartPosition = FormStartPosition.CenterScreen;
            ventana.ShowIcon = false;
            ventana.MinimizeBox = false;
            ventana.MaximizeBox = false;
            ventana.AutoScaleDimensions = new SizeF(96, 96);
            ventana.AutoScaleMode = AutoScaleMode.Dpi;
            ventana.Font = new Font("Segoe UI", 10);
            ventana.ForeColor = Texto;
            ventana.BackColor = Color.White;
            ventana.ClientSize = new Size(780, 510);
            ventana.MinimumSize = new Size(690, 510);
            ventana.Padding = new Padding(24, 18, 24, 20);

            var raiz = Grilla(100);
            raiz.RowStyles.Add(new RowStyle(SizeType.AutoSize));
            raiz.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
            var cabecera = Grilla(100, 0);
            cabecera.AutoSize = true;
            cabecera.Margin = new Padding(0, 0, 0, 16);
            cabecera.Controls.Add(Etiqueta(titulo, 19, true), 0, 0);
            paso.BackColor = Suave;
            paso.ForeColor = Verde;
            paso.Padding = new Padding(12, 6, 12, 6);
            cabecera.Controls.Add(paso, 1, 0);
            raiz.Controls.Add(cabecera, 0, 0);
            ventana.Controls.Add(raiz);
            return raiz;
        }

        internal static TableLayoutPanel Pagina(Control cuerpo, Control estado, params Button[] acciones)
        {
            var pagina = Grilla(100);
            pagina.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
            pagina.RowStyles.Add(new RowStyle(SizeType.AutoSize));
            pagina.RowStyles.Add(new RowStyle(SizeType.AutoSize));
            pagina.Controls.Add(cuerpo, 0, 0);
            pagina.Controls.Add(estado, 0, 1);
            var pie = new FlowLayoutPanel
            {
                AutoSize = true, Dock = DockStyle.Fill, FlowDirection = FlowDirection.RightToLeft,
                Margin = new Padding(0, 14, 0, 0), TabIndex = 2
            };
            foreach (Button accion in acciones)
                pie.Controls.Add(accion);
            pagina.Controls.Add(pie, 0, 2);
            return pagina;
        }

        internal static Panel Aviso(Label mensaje, Button reintentar)
        {
            var aviso = Grilla(100, 0);
            aviso.Visible = false;
            aviso.AutoSize = true;
            aviso.Padding = new Padding(10, 6, 10, 6);
            aviso.Margin = new Padding(0, 8, 0, 0);
            aviso.TabIndex = 1;
            mensaje.MaximumSize = new Size(0, 64);
            mensaje.AutoEllipsis = true;
            aviso.Controls.Add(mensaje, 0, 0);
            aviso.Controls.Add(reintentar, 1, 0);
            return aviso;
        }

        internal static TableLayoutPanel Datos()
        {
            var datos = Grilla(65, 35);
            datos.AutoScroll = true;
            datos.Padding = new Padding(16, 12, 16, 8);
            datos.Paint += (s, e) => Contorno(datos, e, Borde, 11);
            datos.Controls.Add(Etiqueta("Datos personales", 12, true), 0, 0);
            datos.RowStyles.Add(new RowStyle(SizeType.AutoSize));
            for (int i = 0; i < 3; i++)
                datos.RowStyles.Add(new RowStyle(SizeType.Percent, 100f / 3));
            datos.Resize += (s, e) => datos.Invalidate();
            return datos;
        }

        /// <summary>Guía de captura a la izquierda y vista del lector a la derecha (alta y registro de huella de un socio existente).</summary>
        internal static TableLayoutPanel Captura(Label socio, Panel lector, string accionFinal)
        {
            var captura = Grilla(55, 45);
            var guia = Grilla(100);
            guia.Padding = new Padding(18);
            guia.Margin = new Padding(0, 0, 14, 0);
            guia.BackColor = Suave;
            guia.AutoScroll = true;
            guia.RowStyles.Add(new RowStyle(SizeType.AutoSize));
            guia.RowStyles.Add(new RowStyle(SizeType.AutoSize));
            guia.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
            guia.Controls.Add(Etiqueta("Huella digital", 10, true), 0, 0);
            socio.ForeColor = Verde;
            socio.AutoSize = false;
            socio.Height = 40;
            socio.AutoEllipsis = true;
            guia.Controls.Add(socio, 0, 1);
            var instrucciones = Etiqueta(
                "1.  Apoya un dedo en el lector DigitalPersona.\r\n\r\n" +
                "2.  Levántalo entre lecturas y usa el mismo dedo en las " +
                BiometricApp.FingerprintManager.CAPTURAS_REQUERIDAS + " capturas.\r\n\r\n" +
                "3.  Cuando el lector confirme la huella, pulsa " + accionFinal + ".");
            instrucciones.TextAlign = ContentAlignment.TopLeft;
            instrucciones.Margin = new Padding(0, 12, 0, 0);
            guia.Controls.Add(instrucciones, 0, 2);
            captura.Controls.Add(guia, 0, 0);
            captura.Controls.Add(lector, 1, 0);
            return captura;
        }

        internal static void Campo(TableLayoutPanel datos, string nombre, TextBox entrada, Label error,
            int columna, int fila, int columnas = 1)
        {
            var campo = Grilla(100);
            campo.AutoSize = true;
            campo.Dock = DockStyle.None;
            campo.Anchor = AnchorStyles.Left | AnchorStyles.Right;
            campo.Margin = new Padding(columna == 1 ? 9 : 0, 10, columnas == 1 && columna == 0 ? 9 : 0, 0);
            campo.TabIndex = fila * 2 + columna;
            campo.Controls.Add(Etiqueta(nombre, 9.5f, true), 0, 0);
            var marco = new Panel
            {
                Dock = DockStyle.Top, Height = 36, Padding = new Padding(10, 8, 10, 6),
                Margin = new Padding(0, 4, 0, 0), BackColor = Color.White
            };
            entrada.AccessibleName = nombre;
            entrada.BorderStyle = BorderStyle.None;
            entrada.Dock = DockStyle.Top;
            entrada.ForeColor = Texto;
            entrada.Enter += (s, e) => marco.Invalidate();
            entrada.Leave += (s, e) => marco.Invalidate();
            entrada.BackColorChanged += (s, e) => marco.BackColor = entrada.BackColor;
            marco.Paint += (s, e) => Contorno(marco, e, error.Visible ? Error : entrada.Focused ? Verde : Borde, 6);
            marco.Resize += (s, e) => marco.Invalidate();
            marco.Click += (s, e) => entrada.Focus();
            marco.Controls.Add(entrada);
            campo.Controls.Add(marco, 0, 1);
            error.ForeColor = Error;
            error.Visible = false;
            error.Margin = new Padding(0, 2, 0, 0);
            campo.Controls.Add(error, 0, 2);
            datos.Controls.Add(campo, columna, fila);
            datos.SetColumnSpan(campo, columnas);
        }

        private static void Contorno(Control control, PaintEventArgs e, Color color, int radio)
        {
            int ancho = control.ClientSize.Width - 1;
            int alto = control.ClientSize.Height - 1;
            int d = radio * 2;
            if (ancho < d || alto < d) return;
            using (var borde = new GraphicsPath())
            using (var lapiz = new Pen(color))
            {
                borde.AddArc(0, 0, d, d, 180, 90);
                borde.AddArc(ancho - d, 0, d, d, 270, 90);
                borde.AddArc(ancho - d, alto - d, d, d, 0, 90);
                borde.AddArc(0, alto - d, d, d, 90, 90);
                borde.CloseFigure();
                e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
                e.Graphics.DrawPath(lapiz, borde);
            }
        }
    }
}
