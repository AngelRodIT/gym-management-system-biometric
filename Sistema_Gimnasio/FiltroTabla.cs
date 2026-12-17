using System.Data;
using System.Text;

namespace Sistema_Gimnasio
{
    internal static class FiltroTabla
    {
        public static void Aplicar(DataView vista, string texto)
        {
            Aplicar(vista, texto, null);
        }

        /// <summary>
        /// Igual que la sobrecarga de dos parámetros, pero combina el texto con una condición adicional
        /// de RowFilter (por ejemplo el chip de estado de Miembros). La condición es una expresión interna, no texto del usuario.
        /// </summary>
        public static void Aplicar(DataView vista, string texto, string filtroAdicional)
        {
            if (vista == null) return;
            if (texto == null) texto = "";

            // RowFilter interpreta estos caracteres como patrones incluso entre comillas.
            var literal = new StringBuilder();
            foreach (char c in texto.Trim())
            {
                switch (c)
                {
                    case '\'': literal.Append("''"); break;
                    case '[':
                    case ']':
                    case '*':
                    case '%': literal.Append('[').Append(c).Append(']'); break;
                    default: literal.Append(c); break;
                }
            }

            bool hayAdicional = !string.IsNullOrWhiteSpace(filtroAdicional);

            if (literal.Length == 0)
            {
                vista.RowFilter = hayAdicional ? filtroAdicional : "";
                return;
            }

            string nombre = vista.Table.Columns["nombre"].ColumnName;
            string filtro = $"[{nombre}] LIKE '%{literal}%' OR Convert(id, 'System.String') LIKE '%{literal}%'";
            if (vista.Table.Columns.Contains("NombreMembresia"))
                filtro += $" OR NombreMembresia LIKE '%{literal}%'";
            vista.RowFilter = hayAdicional ? $"({filtro}) AND ({filtroAdicional})" : filtro;
        }
    }
}
