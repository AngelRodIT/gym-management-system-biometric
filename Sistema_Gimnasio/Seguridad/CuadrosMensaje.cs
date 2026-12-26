using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

namespace Sistema_Gimnasio.Seguridad
{
    /// <summary>
    /// Cierra los cuadros de mensaje (MessageBox de WPF y de WinForms) abiertos en el hilo de la interfaz: ni WPF ni WinForms los
    /// enumeran, así que el bloqueo los dejaba a la vista (#125).
    /// </summary>
    public static class CuadrosMensaje
    {
        private const uint WM_COMMAND = 0x0111;
        // Marca los ya respondidos: siguen existiendo, ocultos, hasta que su bucle recupera el control. No basta con mirar si se ven, porque
        // Windows no muestra un cuadro recién abierto hasta que la cola queda vacía.
        private const string Respondido = "SistemaGimnasio.Respondido";
        // Cancelar, No y Aceptar, por ese orden: nunca Sí. Aceptar solo si es lo único que hay (Windows le da entonces el id de Cancelar).
        private static readonly int[] _respuestas = { 2, 7, 1 };

        /// <summary>
        /// Responde y oculta los que haya; devuelve cuántos eran. Lo que sigue a cada MessageBox.Show se ejecuta después, cuando el
        /// llamador devuelve el control al bucle de mensajes.
        /// </summary>
        public static int Cerrar()
        {
            List<IntPtr> cuadros = new List<IntPtr>();
            EnumThreadWindows(GetCurrentThreadId(), (h, p) =>
            {
                if (GetProp(h, Respondido) == IntPtr.Zero && EsCuadroMensaje(h)) cuadros.Add(h);
                return true;
            }, IntPtr.Zero);

            foreach (IntPtr h in cuadros)
            {
                SetProp(h, Respondido, (IntPtr)1);
                foreach (int id in _respuestas)
                {
                    if (GetDlgItem(h, id) == IntPtr.Zero) continue;
                    SendMessage(h, WM_COMMAND, (IntPtr)id, IntPtr.Zero);
                    break;
                }
            }

            return cuadros.Count;
        }

        // Los diálogos del sistema (imprimir, elegir carpeta) son de la misma clase, pero llevan listas, cuadros de texto o árboles: no se tocan.
        private static bool EsCuadroMensaje(IntPtr h)
        {
            if (Clase(h) != "#32770") return false;

            bool soloTextoYBotones = true, hayBoton = false;
            EnumChildWindows(h, (hijo, p) =>
            {
                string clase = Clase(hijo);
                hayBoton |= clase == "Button";
                soloTextoYBotones &= clase == "Button" || clase == "Static";
                return soloTextoYBotones;
            }, IntPtr.Zero);
            return soloTextoYBotones && hayBoton;
        }

        private static string Clase(IntPtr h)
        {
            StringBuilder clase = new StringBuilder(64);
            GetClassName(h, clase, clase.Capacity);
            return clase.ToString();
        }

        private delegate bool EnumProc(IntPtr h, IntPtr p);
        [DllImport("kernel32.dll")] private static extern uint GetCurrentThreadId();
        [DllImport("user32.dll")] private static extern bool EnumThreadWindows(uint hilo, EnumProc proc, IntPtr p);
        [DllImport("user32.dll")] private static extern bool EnumChildWindows(IntPtr h, EnumProc proc, IntPtr p);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern IntPtr GetProp(IntPtr h, string nombre);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern bool SetProp(IntPtr h, string nombre, IntPtr valor);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassName(IntPtr h, StringBuilder s, int n);
        [DllImport("user32.dll")] private static extern IntPtr GetDlgItem(IntPtr h, int id);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern IntPtr SendMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
    }
}
