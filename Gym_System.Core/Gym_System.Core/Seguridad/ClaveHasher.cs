using System;
using System.Security.Cryptography;

namespace Gym_System.Core
{
    /// <summary>
    /// Resultado criptográfico de derivar una clave mediante PBKDF2-HMAC-SHA256 con sal aleatoria.
    /// </summary>
    public sealed class ClaveHashResultado
    {
        public string HashBase64 { get; }
        public string SalBase64 { get; }
        public int Iteraciones { get; }
        public string Algoritmo { get; }

        public ClaveHashResultado(string hashBase64, string salBase64, int iteraciones, string algoritmo)
        {
            HashBase64 = hashBase64;
            SalBase64 = salBase64;
            Iteraciones = iteraciones;
            Algoritmo = algoritmo;
        }
    }

    /// <summary>
    /// Derivación y verificación de contraseñas de operador con PBKDF2-HMAC-SHA256 (estándar en .NET Framework 4.8).
    /// Nunca almacena ni registra contraseñas en texto plano.
    /// </summary>
    public static class ClaveHasher
    {
        public const string AlgoritmoPbkdf2Sha256 = "PBKDF2-SHA256";
        public const int TamanoSalBytes = 32;
        public const int TamanoHashBytes = 32;
        public const int IteracionesPorDefecto = 100000;
        public const int IteracionesMinimas = 100000;
        public const int LongitudMinimaClave = 8;
        public const int LongitudMaximaClave = 128;

        public static void ValidarPoliticaClave(string clave)
        {
            if (string.IsNullOrWhiteSpace(clave))
            {
                throw new ArgumentException("La contraseña no puede estar vacía.", nameof(clave));
            }

            if (clave.Length < LongitudMinimaClave)
            {
                throw new ArgumentException(
                    "La contraseña debe tener al menos " + LongitudMinimaClave + " caracteres.",
                    nameof(clave));
            }

            if (clave.Length > LongitudMaximaClave)
            {
                throw new ArgumentException(
                    "La contraseña no puede exceder " + LongitudMaximaClave + " caracteres.",
                    nameof(clave));
            }
        }

        public static ClaveHashResultado GenerarHash(string clave, int iteraciones = IteracionesPorDefecto)
        {
            ValidarPoliticaClave(clave);

            if (iteraciones < IteracionesMinimas)
            {
                throw new ArgumentOutOfRangeException(
                    nameof(iteraciones),
                    "El número de iteraciones PBKDF2 debe ser al menos " + IteracionesMinimas + ".");
            }

            byte[] sal = new byte[TamanoSalBytes];
            using (RNGCryptoServiceProvider rng = new RNGCryptoServiceProvider())
            {
                rng.GetBytes(sal);
            }

            byte[] hash = DerivarClave(clave, sal, iteraciones, TamanoHashBytes);
            try
            {
                return new ClaveHashResultado(
                    Convert.ToBase64String(hash),
                    Convert.ToBase64String(sal),
                    iteraciones,
                    AlgoritmoPbkdf2Sha256);
            }
            finally
            {
                Array.Clear(hash, 0, hash.Length);
                Array.Clear(sal, 0, sal.Length);
            }
        }

        public static bool Verificar(
            string claveIngresada,
            string hashEsperadoBase64,
            string salBase64,
            int iteraciones,
            string algoritmo)
        {
            if (string.IsNullOrEmpty(claveIngresada)
                || string.IsNullOrWhiteSpace(hashEsperadoBase64)
                || string.IsNullOrWhiteSpace(salBase64)
                || iteraciones < IteracionesMinimas)
            {
                return false;
            }

            if (!string.Equals(algoritmo, AlgoritmoPbkdf2Sha256, StringComparison.Ordinal))
            {
                return false;
            }

            byte[] hashEsperado;
            byte[] sal;
            try
            {
                hashEsperado = Convert.FromBase64String(hashEsperadoBase64);
                sal = Convert.FromBase64String(salBase64);
            }
            catch (FormatException)
            {
                return false;
            }

            if (hashEsperado.Length == 0 || sal.Length < 16)
            {
                return false;
            }

            byte[] hashCalculado = DerivarClave(claveIngresada, sal, iteraciones, hashEsperado.Length);
            try
            {
                return CompararEnTiempoConstante(hashCalculado, hashEsperado);
            }
            finally
            {
                Array.Clear(hashCalculado, 0, hashCalculado.Length);
                Array.Clear(hashEsperado, 0, hashEsperado.Length);
                Array.Clear(sal, 0, sal.Length);
            }
        }

        private static byte[] DerivarClave(string clave, byte[] sal, int iteraciones, int longitudBytes)
        {
            using (Rfc2898DeriveBytes pbkdf2 = new Rfc2898DeriveBytes(clave, sal, iteraciones, HashAlgorithmName.SHA256))
            {
                return pbkdf2.GetBytes(longitudBytes);
            }
        }

        private static bool CompararEnTiempoConstante(byte[] a, byte[] b)
        {
            if (a == null || b == null || a.Length != b.Length)
            {
                return false;
            }

            int diferencia = 0;
            for (int i = 0; i < a.Length; i++)
            {
                diferencia |= a[i] ^ b[i];
            }

            return diferencia == 0;
        }
    }
}
