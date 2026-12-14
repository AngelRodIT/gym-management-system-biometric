using System;
using System.Collections.Generic;
using System.Collections.ObjectModel;

namespace Gym_System.Core
{
    /// <summary>
    /// Excepción lanzada en la capa Core cuando el operador actual carece del permiso requerido
    /// o no existe una sesión autenticada activa.
    /// </summary>
    public sealed class AutorizacionException : UnauthorizedAccessException
    {
        public PermisoOperacion PermisoRequerido { get; }
        public string RolActual { get; }
        public string UsuarioActual { get; }

        public AutorizacionException(
            string mensaje,
            PermisoOperacion permisoRequerido,
            string rolActual,
            string usuarioActual)
            : base(mensaje)
        {
            PermisoRequerido = permisoRequerido;
            RolActual = rolActual ?? string.Empty;
            UsuarioActual = usuarioActual ?? string.Empty;
        }
    }

    /// <summary>
    /// Punto central de autorización en Core. Todas las operaciones restringidas deben invocar
    /// <see cref="Exigir(PermisoOperacion, string)"/> independientemente de la visibilidad de botones en UI.
    /// </summary>
    public static class Autorizacion
    {
        private static readonly HashSet<PermisoOperacion> PermisosRecepcion = new HashSet<PermisoOperacion>
        {
            PermisoOperacion.CobrarPlan,
            PermisoOperacion.CobrarVisita,
            PermisoOperacion.VerVisitas,
            PermisoOperacion.VerSocios,
            PermisoOperacion.AltaSocio,
            PermisoOperacion.EditarSocio,
            PermisoOperacion.OperarAcceso,
            PermisoOperacion.RegistrarExcepcionAcceso,
            PermisoOperacion.VerPlanesActivos
        };

        private static readonly HashSet<PermisoOperacion> PermisosAdmin = ConstruirPermisosAdmin();

        private static HashSet<PermisoOperacion> ConstruirPermisosAdmin()
        {
            HashSet<PermisoOperacion> todos = new HashSet<PermisoOperacion>();
            foreach (PermisoOperacion permiso in Enum.GetValues(typeof(PermisoOperacion)))
            {
                todos.Add(permiso);
            }

            return todos;
        }

        public static bool TienePermiso(string rol, PermisoOperacion permiso)
        {
            string normalizado = RolOperador.Normalizar(rol);
            if (string.Equals(normalizado, RolOperador.Admin, StringComparison.Ordinal))
            {
                return PermisosAdmin.Contains(permiso);
            }

            if (string.Equals(normalizado, RolOperador.Recepcion, StringComparison.Ordinal))
            {
                return PermisosRecepcion.Contains(permiso);
            }

            return false;
        }

        public static bool TienePermisoActual(PermisoOperacion permiso)
        {
            OperadorAutenticado actual = SesionOperador.Actual;
            if (actual == null)
            {
                return false;
            }

            return TienePermiso(actual.Rol, permiso);
        }

        public static IReadOnlyCollection<PermisoOperacion> ObtenerPermisosDeRol(string rol)
        {
            string normalizado = RolOperador.Normalizar(rol);
            if (string.Equals(normalizado, RolOperador.Admin, StringComparison.Ordinal))
            {
                return new ReadOnlyCollection<PermisoOperacion>(new List<PermisoOperacion>(PermisosAdmin));
            }

            if (string.Equals(normalizado, RolOperador.Recepcion, StringComparison.Ordinal))
            {
                return new ReadOnlyCollection<PermisoOperacion>(new List<PermisoOperacion>(PermisosRecepcion));
            }

            return new ReadOnlyCollection<PermisoOperacion>(new List<PermisoOperacion>());
        }

        public static OperadorAutenticado ExigirAutenticado(string contextoOperacion = null)
        {
            OperadorAutenticado actual = SesionOperador.Actual;
            if (actual == null)
            {
                string sufijo = string.IsNullOrWhiteSpace(contextoOperacion)
                    ? string.Empty
                    : " (" + contextoOperacion.Trim() + ")";
                throw new AutorizacionException(
                    "Se requiere iniciar sesión para ejecutar esta operación" + sufijo + ".",
                    PermisoOperacion.OperarAcceso,
                    string.Empty,
                    string.Empty);
            }

            return actual;
        }

        public static OperadorAutenticado Exigir(PermisoOperacion permiso, string contextoOperacion = null)
        {
            OperadorAutenticado actual = SesionOperador.Actual;
            if (actual == null)
            {
                Auditoria.RegistrarIntentoDenegadoSeguro(permiso, contextoOperacion, null);

                string sufijo = string.IsNullOrWhiteSpace(contextoOperacion)
                    ? string.Empty
                    : " (" + contextoOperacion.Trim() + ")";
                throw new AutorizacionException(
                    "Se requiere iniciar sesión para ejecutar esta operación" + sufijo + ".",
                    permiso,
                    string.Empty,
                    string.Empty);
            }

            if (!TienePermiso(actual.Rol, permiso))
            {
                Auditoria.RegistrarIntentoDenegadoSeguro(permiso, contextoOperacion, actual);

                string descripcion = string.IsNullOrWhiteSpace(contextoOperacion)
                    ? permiso.ToString()
                    : contextoOperacion.Trim();
                throw new AutorizacionException(
                    "Permiso denegado para el rol \"" + actual.RolEtiqueta + "\" en la operación: " + descripcion + ".",
                    permiso,
                    actual.Rol,
                    actual.Usuario);
            }

            return actual;
        }
    }
}
