using System.Data;
using System.Text;

namespace Sistema_Gimnasio
{
    internal static class FiltroTabla
    {
        public static void Aplicar(DataView vista, string texto)
        {
            if (vista == null) return;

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

            if (literal.Length == 0)
            {
                vista.RowFilter = "";
                return;
            }

            string nombre = vista.Table.Columns["nombre"].ColumnName;
            string filtro = $"[{nombre}] LIKE '%{literal}%' OR Convert(id, 'System.String') LIKE '%{literal}%'";
            if (vista.Table.Columns.Contains("NombreMembresia"))
                filtro += $" OR NombreMembresia LIKE '%{literal}%'";
            vista.RowFilter = filtro;
        }
    }
}
