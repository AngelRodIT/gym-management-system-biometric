using System.Drawing;
using System.Windows.Forms;

namespace BiometricApp
{
    partial class frmDBEnrollment
    {
        private System.ComponentModel.IContainer components = null;
        internal Label lblPlaceFinger;
        internal PictureBox pbFingerprint;

        private void InitializeComponent()
        {
            SuspendLayout();
            FormBorderStyle = FormBorderStyle.None;
            AutoScaleMode = AutoScaleMode.Inherit;
            ClientSize = new Size(325, 340);
            Font = new Font("Segoe UI", 10);
            BackColor = Color.White;
            Text = "Registro de huella";
            var lector = new TableLayoutPanel
            {
                Dock = DockStyle.Fill, ColumnCount = 1, RowCount = 3,
                Padding = new Padding(8), AutoScroll = true
            };
            lector.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
            lector.RowStyles.Add(new RowStyle(SizeType.AutoSize));
            lector.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
            lector.RowStyles.Add(new RowStyle(SizeType.AutoSize));
            lector.Controls.Add(new Label
            {
                Text = "Vista previa del lector", AutoSize = true,
                ForeColor = Color.FromArgb(32, 41, 31), Font = new Font(Font, FontStyle.Bold),
                Margin = new Padding(0, 0, 0, 10)
            }, 0, 0);
            pbFingerprint = new PictureBox
            {
                Dock = DockStyle.Fill, SizeMode = PictureBoxSizeMode.Zoom,
                BackColor = Color.FromArgb(243, 246, 240), Margin = Padding.Empty,
                AccessibleName = "Huella capturada", MinimumSize = new Size(80, 90)
            };
            lector.Controls.Add(pbFingerprint, 0, 1);
            lblPlaceFinger = new Label
            {
                Dock = DockStyle.Fill, AutoSize = true, UseMnemonic = false,
                TextAlign = ContentAlignment.MiddleCenter, Font = new Font(Font, FontStyle.Bold),
                Margin = new Padding(0, 10, 0, 0), Text = "Iniciando lector…"
            };
            lector.Controls.Add(lblPlaceFinger, 0, 2);
            Controls.Add(lector);
            FormClosing += frmDBEnrollment_FormClosing;
            Load += frmDBEnrollment_Load;
            ResumeLayout(true);
        }
    }
}
