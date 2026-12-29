using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Text;
using System.Threading.Tasks;

namespace Gym_System.Core
{
    public class Pagos_agregar
    {

        public long? IdMembresia { get; set; }
        public string NombreMembresia { get; set; }
        public decimal Precio { get; set; }
        public int TotalUsuarios { get; set; }
        public decimal TotalEsperado { get; set; }
        public decimal Monto { get; internal set; }
        public string NombreMembresia2 { get; set; }
        public DateTime FechaInicio { get; set; }
        public DateTime FechaFin { get; set; }


    }
    public class PagoReciente
    {
        public const string NombreMiembroDesconocido = "Socio desconocido";

        public long IdPago { get; set; }
        public long? IdMiembro { get; set; }
        public long IdMembresia { get; set; }
        public string ReferenciaOperacion { get; set; }
        public string NombreSocioHistorico { get; set; }
        public string NombreMiembro { get; set; }
        public string NombreMembresia { get; set; }
        public decimal Monto { get; set; }
        public DateTime Fecha { get; set; }

        public bool VinculacionDesconocida
        {
            get { return !IdMiembro.HasValue; }
        }

        public string TiempoRelativo
        {
            get
            {
                if (!FechaCobro.TieneHora(Fecha))
                    return Fecha.ToString("dd/MM/yyyy");

                TimeSpan diferencia = DateTime.Now - Fecha;
                if (diferencia < TimeSpan.Zero)
                    return FechaCobro.FormatearFechaOHora(Fecha);

                if (diferencia.TotalMinutes < 1)
                    return "Hace unos segundos";
                if (diferencia.TotalMinutes < 60)
                    return $"Hace {(int)diferencia.TotalMinutes} minutos";
                if (diferencia.TotalHours < 24)
                    return $"Hace {(int)diferencia.TotalHours} horas";

                return Fecha.ToString("dd/MM/yyyy");
            }
        }
    }

    /// <summary>Pago del periodo con el nombre del socio, para la lista de la pantalla de Pagos.</summary>
    public class PagoPeriodo
    {
        public long IdPago { get; set; }
        public long IdMembresia { get; set; }
        public string NombreSocio { get; set; }
        public string NombreMembresia { get; set; }
        public decimal Monto { get; set; }
        public DateTime Fecha { get; set; }

        /// <summary>Fecha con hora real (dd/MM/yyyy HH:mm) o solo fecha si no tiene hora (#135).</summary>
        public string FechaVisible
        {
            get { return FechaCobro.FormatearFechaOHora(Fecha, CultureInfo.CurrentCulture); }
        }
    }

    /// <summary>Movimiento reciente de caja: un pago de membresía o una visita (pase de día).</summary>
    public class ActividadReciente
    {
        public bool EsVisita { get; set; }
        /// <summary>Venta de productos o, con importe negativo, su cancelación (migración 016).</summary>
        public bool EsProducto { get; set; }
        public string Titulo { get; set; }
        public string Detalle { get; set; }
        public decimal Monto { get; set; }
        public DateTime Fecha { get; set; }

        public string FechaTexto
        {
            get
            {
                DateTime hoy = DateTime.Today;
                string dia = Fecha.Date == hoy
                    ? "Hoy"
                    : Fecha.Date == hoy.AddDays(-1)
                        ? "Ayer"
                        : Fecha.ToString("dd/MM/yyyy");
                return (EsProducto || FechaCobro.TieneHora(Fecha)) ? dia + " " + Fecha.ToString("H:mm") : dia;
            }
        }
    }
}
