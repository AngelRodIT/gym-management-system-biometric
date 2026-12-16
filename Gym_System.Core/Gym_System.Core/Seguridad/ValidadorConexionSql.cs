using System;
using System.Data.SqlClient;

namespace Gym_System.Core
{
    /// <summary>
    /// Política de cifrado en tránsito para conexiones ADO.NET a SQL Server.
    /// Las conexiones locales (LocalDB, instancia local, loopback o el propio equipo) pueden operar sin TLS;
    /// cualquier conexión por red exige cifrado TLS con validación del certificado del servidor
    /// (<c>Encrypt=True</c> y <c>TrustServerCertificate=False</c>) para proteger credenciales y tokens de sesión.
    /// </summary>
    public static class ValidadorConexionSql
    {
        public static bool EsOrigenLocal(string dataSource)
        {
            if (string.IsNullOrWhiteSpace(dataSource))
            {
                return true;
            }

            string valor = dataSource.Trim();

            // Memoria compartida (lpc:) siempre es local.
            if (valor.StartsWith("lpc:", StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }

            if (valor.StartsWith("tcp:", StringComparison.OrdinalIgnoreCase))
            {
                valor = valor.Substring(4).Trim();
            }
            else if (valor.StartsWith("admin:", StringComparison.OrdinalIgnoreCase))
            {
                valor = valor.Substring(6).Trim();
            }
            else if (valor.StartsWith("np:", StringComparison.OrdinalIgnoreCase))
            {
                valor = valor.Substring(3).Trim();
                if (valor.StartsWith(@"\\", StringComparison.Ordinal))
                {
                    valor = valor.Substring(2);
                }
            }

            if (valor.StartsWith("(localdb)", StringComparison.OrdinalIgnoreCase))
            {
                return valor.Length == 9 || valor[9] == '\\';
            }

            // Separar host de instancia (\...) o puerto (,...) respetando IPv6 entre corchetes [::1],1433.
            string host = valor;
            if (host.StartsWith("[", StringComparison.Ordinal))
            {
                int cierre = host.IndexOf(']');
                if (cierre > 1)
                {
                    host = host.Substring(1, cierre - 1);
                }
            }
            else
            {
                int idxBarra = host.IndexOf('\\');
                if (idxBarra >= 0)
                {
                    host = host.Substring(0, idxBarra);
                }

                int idxComa = host.IndexOf(',');
                if (idxComa >= 0)
                {
                    host = host.Substring(0, idxComa);
                }
            }

            host = host.Trim();
            if (host.Length == 0)
            {
                return true;
            }

            if (string.Equals(host, ".", StringComparison.Ordinal) ||
                string.Equals(host, "(local)", StringComparison.OrdinalIgnoreCase) ||
                string.Equals(host, "localhost", StringComparison.OrdinalIgnoreCase) ||
                string.Equals(host, "127.0.0.1", StringComparison.Ordinal) ||
                string.Equals(host, "::1", StringComparison.Ordinal))
            {
                return true;
            }

            string nombreEquipo = Environment.MachineName;
            if (!string.IsNullOrWhiteSpace(nombreEquipo) &&
                string.Equals(host, nombreEquipo, StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }

            return false;
        }

        /// <summary>
        /// Rechaza (fail-closed) cualquier cadena de conexión SQL de red que no tenga
        /// <c>Encrypt=True</c> y <c>TrustServerCertificate=False</c>.
        /// </summary>
        public static void ExigirCifradoSiEsRed(string connectionString)
        {
            if (string.IsNullOrWhiteSpace(connectionString))
            {
                return;
            }

            SqlConnectionStringBuilder builder;
            try
            {
                builder = new SqlConnectionStringBuilder(connectionString);
            }
            catch (ArgumentException)
            {
                // Dejar que SqlConnection informe el error de sintaxis de cadena.
                return;
            }

            if (EsOrigenLocal(builder.DataSource))
            {
                return;
            }

            if (!builder.Encrypt || builder.TrustServerCertificate)
            {
                throw new InvalidOperationException(
                    "La conexión SQL de red ('" + builder.DataSource + "') fue rechazada porque no exige cifrado TLS " +
                    "con validación del certificado del servidor. Configura Encrypt=True y TrustServerCertificate=False " +
                    "en GymDbConnection (ver Docs/DEPLOYMENT.md §5).");
            }
        }
    }
}
