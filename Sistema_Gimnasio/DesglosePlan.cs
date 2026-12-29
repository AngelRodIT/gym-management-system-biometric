using System.Collections.Generic;
using System.Linq;
using Gym_System.Core;

namespace Sistema_Gimnasio
{
    internal sealed class DesglosePlan
    {
        public long? IdMembresia { get; private set; }
        public string Nombre { get; private set; }
        public int Socios { get; private set; }
        public decimal Esperado { get; private set; }
        public decimal Cobrado { get; private set; }
        public decimal? Participacion { get; private set; }

        public static List<DesglosePlan> Combinar(IEnumerable<Pagos_agregar> activos,
            IEnumerable<Pagos_agregar> cobros, decimal totalPlanes)
        {
            // Un plan retirado puede tener cobros históricos y ningún socio activo.
            return activos.Concat(cobros)
                .GroupBy(p => p.IdMembresia)
                .Select(grupo =>
                {
                    decimal importe = grupo.Sum(p => p.Monto);
                    return new DesglosePlan
                    {
                        IdMembresia = grupo.Key,
                        Nombre = grupo.First().NombreMembresia,
                        Socios = grupo.Sum(p => p.TotalUsuarios),
                        Esperado = grupo.Sum(p => p.TotalEsperado),
                        Cobrado = importe,
                        Participacion = totalPlanes > 0 && importe >= 0 ? importe / totalPlanes : (decimal?)null
                    };
                })
                .OrderBy(p => p.Nombre)
                .ToList();
        }
    }
}
