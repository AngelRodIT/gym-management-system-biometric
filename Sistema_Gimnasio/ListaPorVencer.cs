using System;
using System.Collections.Generic;
using System.Data;
using System.Globalization;
using System.Linq;

namespace Sistema_Gimnasio
{
    /// <summary>Fila de «Vencen en los próximos N días» en el tablero de inicio.</summary>
    internal sealed class SocioPorVencer
    {
        public long Id { get; set; }
        public string Nombre { get; set; }
        public string Iniciales { get; set; }
        public string PlanTexto { get; set; }
        public string EstadoClave { get; set; }
        public string EstadoTexto { get; set; }
    }

    /// <summary>Convierte el resultado de Miembro_Conexion.ObtenerSociosPorVencer en las filas que muestra Inicio.</summary>
    internal static class ListaPorVencer
    {
        private static readonly CultureInfo Mexico = CultureInfo.GetCultureInfo("es-MX");

        public static List<SocioPorVencer> Construir(DataTable tabla, DateTime referencia)
        {
            List<SocioPorVencer> lista = new List<SocioPorVencer>();
            foreach (DataRow fila in tabla.Rows)
            {
                DateTime fin = Convert.ToDateTime(fila["fechaFin"]);
                DateTime? inicio = fila["fechaInicio"] == DBNull.Value ? (DateTime?)null : Convert.ToDateTime(fila["fechaInicio"]);
                // Misma regla que acceso y Miembros (inicio, fin y plan): sin plan o con inicio futuro no "vence".
                EstadoVigencia estado = VigenciaVista.Evaluar(inicio, fin, referencia, fila["idMembresia"] != DBNull.Value);
                if (estado.Clave == "gray" || estado.Clave == "pend")
                {
                    continue;
                }

                string nombre = fila["nombre"].ToString();
                string plan = fila["NombreMembresia"] == DBNull.Value ? "Sin plan" : fila["NombreMembresia"].ToString();
                if (fila["PrecioMembresia"] != DBNull.Value)
                {
                    decimal precio = Convert.ToDecimal(fila["PrecioMembresia"]);
                    plan += " · " + precio.ToString(precio % 1 == 0 ? "C0" : "C2", Mexico);
                }

                var palabras = nombre.Split(new[] { ' ' }, StringSplitOptions.RemoveEmptyEntries);
                lista.Add(new SocioPorVencer
                {
                    Id = Convert.ToInt64(fila["id"]),
                    Nombre = nombre,
                    Iniciales = string.Concat(palabras.Take(2).Select(p => StringInfo.GetNextTextElement(p))).ToUpperInvariant(),
                    PlanTexto = plan,
                    EstadoClave = estado.Clave,
                    EstadoTexto = estado.Texto
                });
            }

            return lista;
        }

        /// <summary>Mismas filas, en el mismo orden y con el mismo texto visible.</summary>
        public static bool SonIguales(List<SocioPorVencer> a, List<SocioPorVencer> b)
        {
            return a != null && b != null && a.Count == b.Count
                && a.Zip(b, (x, y) => x.Id == y.Id && x.Nombre == y.Nombre && x.PlanTexto == y.PlanTexto
                    && x.EstadoClave == y.EstadoClave && x.EstadoTexto == y.EstadoTexto).All(igual => igual);
        }
    }
}
