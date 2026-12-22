using System;
using System.Configuration;
using System.Globalization;

namespace Sistema_Gimnasio
{
    /// <summary>
    /// Estado visual de la vigencia de un socio (Activo, Vence pronto, Inactivo, Sin membresía).
    /// Solo presentación: calcula a partir de fechaInicio/fechaFin y no escribe nada en la base de datos.
    /// </summary>
    internal sealed class EstadoVigencia
    {
        /// <summary>"ok", "warn", "bad" o "gray"; coincide con las claves de color del tema (Ok, Warn, Bad).</summary>
        public string Clave { get; set; }
        public string Etiqueta { get; set; }
        public string Texto { get; set; }
        public int? Dias { get; set; }
        /// <summary>Fracción de la vigencia que aún queda, de 0 a 1.</summary>
        public double Progreso { get; set; }
    }

    internal static class VigenciaVista
    {
        /// <summary>Clave de appSettings con el intervalo acordado con el gimnasio. Ver Docs/VENCIMIENTOS.md.</summary>
        public const string ClaveConfigDiasVencePronto = "DiasVencePronto";
        public const int DiasVenceProntoPorDefecto = 5;
        public const int DiasVenceProntoMinimo = 1;
        public const int DiasVenceProntoMaximo = 60;

        /// <summary>
        /// Ventana de «Vence pronto» (hoy más este número de días). Es la ventana única de Inicio («Vencen pronto» y «Ver todos»)
        /// y del filtro «Vencen pronto» de Miembros.
        /// </summary>
        public static int DiasVencePronto
        {
            get { return LeerDiasVencePronto(ConfigurationManager.AppSettings[ClaveConfigDiasVencePronto]); }
        }

        /// <summary>Entero de 1 a 60; un valor ausente o inválido usa 5.</summary>
        internal static int LeerDiasVencePronto(string valorConfigurado)
        {
            int dias;
            return int.TryParse(valorConfigurado, NumberStyles.Integer, CultureInfo.InvariantCulture, out dias)
                && dias >= DiasVenceProntoMinimo && dias <= DiasVenceProntoMaximo
                ? dias
                : DiasVenceProntoPorDefecto;
        }

        /// <summary>
        /// Misma regla que Asistencia.Evaluar: sin plan o sin fin = sin membresía; inicio futuro = pendiente de inicio
        /// (clave "pend", no cuenta como activo ni como vence pronto); después se clasifica por la fecha de fin.
        /// </summary>
        public static EstadoVigencia Evaluar(DateTime? inicio, DateTime? fin, DateTime hoy, bool tienePlan = true)
        {
            if (!tienePlan || !fin.HasValue)
            {
                return new EstadoVigencia { Clave = "gray", Etiqueta = "Sin membresía", Texto = "Sin vigencia", Dias = null, Progreso = 0 };
            }

            if (inicio.HasValue && inicio.Value.Date > hoy.Date)
            {
                return new EstadoVigencia
                {
                    Clave = "pend",
                    Etiqueta = "Inicia pronto",
                    Texto = "Inicia el " + inicio.Value.ToString("dd/MM/yyyy", CultureInfo.InvariantCulture),
                    Dias = null,
                    Progreso = 0
                };
            }

            int dias = (int)(fin.Value.Date - hoy.Date).TotalDays;
            double progreso = 0;
            if (dias > 0)
            {
                double total = inicio.HasValue ? (fin.Value.Date - inicio.Value.Date).TotalDays : 0;
                progreso = total > 0 ? Math.Max(0, Math.Min(1, dias / total)) : 1;
            }

            if (dias < 0)
            {
                return new EstadoVigencia { Clave = "bad", Etiqueta = "Inactivo", Texto = "Venció hace " + Plural(-dias), Dias = dias, Progreso = 0 };
            }

            if (dias <= DiasVencePronto)
            {
                string texto = dias == 0 ? "Vence hoy" : "Quedan " + Plural(dias);
                return new EstadoVigencia { Clave = "warn", Etiqueta = "Vence pronto", Texto = texto, Dias = dias, Progreso = progreso };
            }

            return new EstadoVigencia { Clave = "ok", Etiqueta = "Activo", Texto = "Quedan " + Plural(dias), Dias = dias, Progreso = progreso };
        }

        public static string Plural(int dias)
        {
            return dias == 1 ? "1 día" : dias.ToString(CultureInfo.InvariantCulture) + " días";
        }
    }
}
