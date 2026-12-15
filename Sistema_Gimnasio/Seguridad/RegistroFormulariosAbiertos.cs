using System;
using System.Collections.Generic;
using System.Windows.Forms;

namespace Sistema_Gimnasio.Seguridad
{
    /// <summary>
    /// Lleva el registro de formularios WinForms abiertos (como FormAgregar y FormEditar)
    /// para garantizar que se cierren al bloquear la sesión por inactividad o cambio de operador,
    /// ya que Application.Current.Windows de WPF no enumera diálogos de System.Windows.Forms.
    /// </summary>
    public static class RegistroFormulariosAbiertos
    {
        private static readonly object _sync = new object();
        private static readonly List<Form> _formularios = new List<Form>();

        public static int CantidadRegistrados
        {
            get
            {
                lock (_sync)
                {
                    PurgarCerradosSinBloqueo();
                    return _formularios.Count;
                }
            }
        }

        public static void Registrar(Form formulario)
        {
            if (formulario == null || formulario.IsDisposed)
            {
                return;
            }

            bool agregado = false;
            lock (_sync)
            {
                PurgarCerradosSinBloqueo();
                if (!_formularios.Contains(formulario))
                {
                    _formularios.Add(formulario);
                    agregado = true;
                }
            }

            if (agregado)
            {
                formulario.FormClosed += Formulario_FormClosed;
                formulario.Disposed += Formulario_Disposed;
            }
        }

        public static void Desregistrar(Form formulario)
        {
            if (formulario == null)
            {
                return;
            }

            lock (_sync)
            {
                _formularios.Remove(formulario);
            }

            try
            {
                formulario.FormClosed -= Formulario_FormClosed;
                formulario.Disposed -= Formulario_Disposed;
            }
            catch
            {
                // Ignorar si el formulario ya fue liberado.
            }
        }

        /// <summary>
        /// Cierra todos los formularios WinForms registrados y cualquier formulario abierto en Application.OpenForms.
        /// </summary>
        public static int CerrarTodos()
        {
            List<Form> snapshot = new List<Form>();

            lock (_sync)
            {
                for (int i = 0; i < _formularios.Count; i++)
                {
                    Form f = _formularios[i];
                    if (f != null && !f.IsDisposed && !snapshot.Contains(f))
                    {
                        snapshot.Add(f);
                    }
                }

                _formularios.Clear();
            }

            try
            {
                FormCollection openForms = Application.OpenForms;
                if (openForms != null)
                {
                    for (int i = 0; i < openForms.Count; i++)
                    {
                        Form abierto = openForms[i];
                        if (abierto != null && !abierto.IsDisposed && !snapshot.Contains(abierto))
                        {
                            snapshot.Add(abierto);
                        }
                    }
                }
            }
            catch
            {
                // Ignorar si Application.OpenForms no está disponible en el contexto actual.
            }

            int cerrados = 0;
            for (int i = snapshot.Count - 1; i >= 0; i--)
            {
                Form f = snapshot[i];
                if (CerrarFormularioSeguro(f))
                {
                    cerrados++;
                }
            }

            return cerrados;
        }

        private static bool CerrarFormularioSeguro(Form formulario)
        {
            if (formulario == null || formulario.IsDisposed)
            {
                return false;
            }

            try
            {
                formulario.FormClosed -= Formulario_FormClosed;
                formulario.Disposed -= Formulario_Disposed;

                Action cerrar = () =>
                {
                    if (formulario.IsDisposed)
                    {
                        return;
                    }

                    if (formulario.Modal)
                    {
                        formulario.DialogResult = DialogResult.Cancel;
                    }

                    // Ocultar de inmediato antes de cerrar para que los diálogos abiertos con ShowDialog()
                    // (FormAgregar/FormEditar) dejen de ser visibles mientras concluye el bucle modal.
                    formulario.Visible = false;
                    formulario.Hide();

                    if (!formulario.IsDisposed)
                    {
                        formulario.Close();
                    }

                    if (!formulario.IsDisposed && formulario.Visible)
                    {
                        formulario.Visible = false;
                        formulario.Hide();
                    }
                };

                if (formulario.IsHandleCreated && formulario.InvokeRequired)
                {
                    formulario.Invoke(cerrar);
                }
                else
                {
                    cerrar();
                }

                return true;
            }
            catch
            {
                return false;
            }
        }

        private static void Formulario_FormClosed(object sender, FormClosedEventArgs e)
        {
            Desregistrar(sender as Form);
        }

        private static void Formulario_Disposed(object sender, EventArgs e)
        {
            Desregistrar(sender as Form);
        }

        private static void PurgarCerradosSinBloqueo()
        {
            for (int i = _formularios.Count - 1; i >= 0; i--)
            {
                Form f = _formularios[i];
                if (f == null || f.IsDisposed)
                {
                    _formularios.RemoveAt(i);
                }
            }
        }
    }
}
