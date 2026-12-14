using System;

namespace Gym_System.Core
{
    /// <summary>
    /// Roles operativos aprobados para el sistema del gimnasio.
    /// </summary>
    public static class RolOperador
    {
        public const string Admin = "admin";
        public const string Recepcion = "recepcion";
        public const string Sistema = "sistema";

        public static string Normalizar(string rol)
        {
            if (string.IsNullOrWhiteSpace(rol))
            {
                return string.Empty;
            }

            return rol.Trim().ToLowerInvariant();
        }

        public static bool EsRolCuentaValido(string rol)
        {
            string normalizado = Normalizar(rol);
            return string.Equals(normalizado, Admin, StringComparison.Ordinal)
                || string.Equals(normalizado, Recepcion, StringComparison.Ordinal);
        }

        public static string ObtenerEtiqueta(string rol)
        {
            string normalizado = Normalizar(rol);
            if (string.Equals(normalizado, Admin, StringComparison.Ordinal))
            {
                return "Administrador";
            }

            if (string.Equals(normalizado, Recepcion, StringComparison.Ordinal))
            {
                return "Recepción";
            }

            if (string.Equals(normalizado, Sistema, StringComparison.Ordinal))
            {
                return "Sistema";
            }

            return "Desconocido";
        }
    }
}
