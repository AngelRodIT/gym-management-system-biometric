using System;
using System.Collections.Generic;
using System.Globalization;

namespace Gym_System.Core
{
    /// <summary>
    /// Provee lógica desacoplada y determinista para calcular la vigencia de membresías,
    /// preservando días activos restantes en renovaciones anticipadas.
    /// </summary>
    public static class VigenciaCalculador
    {
        /// <summary>
        /// Calcula la fecha de inicio y fin de una membresía considerando la vigencia restante del miembro.
        /// Si el miembro aún cuenta con días activos (fechaFinActual > fechaPago), la duración se suma
        /// a partir de la vigencia restante para no perder los días previos.
        /// </summary>
        /// <param name="fechaInicioActual">Fecha de inicio previa del miembro (si existe).</param>
        /// <param name="fechaFinActual">Fecha de fin previa del miembro (si existe).</param>
        /// <param name="fechaPago">Fecha en que se registra/aplica el pago (generalmente la fecha seleccionada o actual).</param>
        /// <param name="duracion">Valor numérico de la duración (ej. 1, 15, 30).</param>
        /// <param name="unidadDuracion">"Meses" o "Días".</param>
        /// <returns>Tupla con la nueva fecha de inicio y la nueva fecha de fin calculadas.</returns>
        public static (DateTime FechaInicio, DateTime FechaFin) CalcularVigencia(
            DateTime? fechaInicioActual,
            DateTime? fechaFinActual,
            DateTime fechaPago,
            int duracion,
            string unidadDuracion)
        {
            DateTime fechaInicio;
            DateTime fechaFin;

            bool tieneVigenciaRestante = fechaFinActual.HasValue && fechaFinActual.Value > fechaPago;

            if (tieneVigenciaRestante)
            {
                // Preservar la fecha de inicio original si ya era activa; en caso de inconsistencia usar fechaPago
                fechaInicio = (fechaInicioActual.HasValue && fechaInicioActual.Value <= fechaPago)
                    ? fechaInicioActual.Value
                    : (fechaInicioActual ?? fechaPago);

                // Sumar duración a partir de la vigencia restante (fechaFinActual)
                DateTime baseFin = fechaFinActual.Value;
                if (string.Equals(unidadDuracion, "Meses", StringComparison.OrdinalIgnoreCase))
                {
                    fechaFin = baseFin.AddMonths(duracion);
                }
                else
                {
                    fechaFin = baseFin.AddDays(duracion);
                }
            }
            else
            {
                // Miembro nuevo o con membresía vencida: vigencia inicia a partir de la fecha de pago
                fechaInicio = fechaPago;

                if (string.Equals(unidadDuracion, "Meses", StringComparison.OrdinalIgnoreCase))
                {
                    fechaFin = fechaInicio.AddMonths(duracion);
                }
                else
                {
                    fechaFin = fechaInicio.AddDays(duracion);
                }
            }

            return (fechaInicio, fechaFin);
        }

        /// <summary>
        /// Vigencia de un cobro de <paramref name="periodos"/> periodos: aplica <see cref="CalcularVigencia"/> una vez por periodo,
        /// con el fin de cada uno como base del siguiente. El resultado es idéntico al de cobrarlos de uno en uno en la misma fecha,
        /// también a fin de mes (31/01 + 3 meses = 28/02, 28/03, 28/04).
        /// </summary>
        public static (DateTime FechaInicio, DateTime FechaFin) CalcularVigenciaPeriodos(
            DateTime? fechaInicioActual,
            DateTime? fechaFinActual,
            DateTime fechaPago,
            int duracion,
            string unidadDuracion,
            int periodos)
        {
            PeriodosCobro.Validar(periodos);
            var vigencia = CalcularVigencia(fechaInicioActual, fechaFinActual, fechaPago, duracion, unidadDuracion);
            for (int i = 1; i < periodos; i++)
            {
                vigencia = CalcularVigencia(vigencia.FechaInicio, vigencia.FechaFin, fechaPago, duracion, unidadDuracion);
            }

            return vigencia;
        }
    }

    /// <summary>
    /// Periodos de un plan que se pueden cobrar en una sola operación (#60). El importe es precio × periodos, sin descuentos.
    /// </summary>
    public static class PeriodosCobro
    {
        public const int PorDefecto = 1;

        /// <summary>Cambiar esta lista basta para ofrecer otros valores; la base admite de 1 a 12 (migración 014).</summary>
        private static readonly int[] _opciones = { 1, 2, 3, 6 };

        public static IReadOnlyList<int> Opciones
        {
            get { return Array.AsReadOnly(_opciones); }
        }

        public static void Validar(int periodos)
        {
            if (Array.IndexOf(_opciones, periodos) < 0)
            {
                throw new ArgumentOutOfRangeException(
                    nameof(periodos),
                    "El número de periodos debe ser uno de estos: " + string.Join(", ", _opciones) + ".");
            }
        }

        /// <summary>Texto «3 periodos × $500.00»; vacío si es un solo periodo o no consta el precio.</summary>
        public static string Desglose(int periodos, decimal? precioPorPeriodo)
        {
            return periodos > 1 && precioPorPeriodo.HasValue
                ? string.Format(CultureInfo.CurrentCulture, "{0} periodos × {1:C}", periodos, precioPorPeriodo.Value)
                : string.Empty;
        }
    }
}
