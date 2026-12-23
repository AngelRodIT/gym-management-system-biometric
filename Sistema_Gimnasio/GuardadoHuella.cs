using System;
using BiometricApp;
using DPUruNet;
using Gym_System.Core;

namespace Sistema_Gimnasio
{
    /// <summary>
    /// Guarda una huella nueva solo si no pertenece ya a otro socio (alta y ficha). El lector identifica al primer socio que
    /// coincide, así que el mismo dedo en dos socios dejaría entrar a uno a nombre del otro.
    /// </summary>
    internal static class GuardadoHuella
    {
        private const int MaximoIntentos = 3;

        /// <summary>
        /// Comprueba la huella y ejecuta <paramref name="guardar"/> con la versión de las huellas comparadas. Si la base rechaza el
        /// guardado porque otro puesto cambió una huella entretanto, vuelve a comprobar y repite.
        /// </summary>
        internal static T Guardar<T>(Fmd plantilla, long? idMiembroPropio, Func<long, T> guardar)
        {
            for (int intento = 1; ; intento++)
            {
                ComprobacionHuella comprobacion = BiometricCache.ComprobarHuellaNueva(plantilla, idMiembroPropio);
                if (comprobacion.DatosNoDisponibles)
                {
                    throw new InvalidOperationException("No se pudo comprobar si la huella ya está registrada. " + comprobacion.MensajeError);
                }

                if (!comprobacion.VersionHuellas.HasValue)
                {
                    throw new EsquemaIncompletoException(
                        "011_version_huellas.sql",
                        "Falta la migración 011_version_huellas.sql en la base de datos: no se pueden registrar huellas hasta aplicarla.");
                }

                if (comprobacion.Duplicada)
                {
                    throw new HuellaDuplicadaException();
                }

                try
                {
                    return guardar(comprobacion.VersionHuellas.Value);
                }
                catch (HuellasCambiaronException) when (intento < MaximoIntentos)
                {
                }
            }
        }
    }
}
