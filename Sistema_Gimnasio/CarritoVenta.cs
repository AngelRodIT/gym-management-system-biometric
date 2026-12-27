using System;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Globalization;
using System.Linq;
using Gym_System.Core;

namespace Sistema_Gimnasio
{
    /// <summary>Un producto de la venta en curso, con el precio que ve el operador.</summary>
    public sealed class RenglonCarrito : INotifyPropertyChanged
    {
        private static readonly CultureInfo Mexico = CultureInfo.GetCultureInfo("es-MX");
        private int _cantidad;
        private decimal _precio;
        private string _nombre;

        public long ProductoId { get; set; }
        public string Categoria { get; set; }

        public string Nombre
        {
            get { return _nombre; }
            set { _nombre = value; Avisar(nameof(Nombre)); }
        }

        public decimal Precio
        {
            get { return _precio; }
            set { _precio = value; Avisar(nameof(Precio)); Avisar(nameof(Importe)); Avisar(nameof(DetalleTexto)); }
        }

        public int Cantidad
        {
            get { return _cantidad; }
            set { _cantidad = value; Avisar(nameof(Cantidad)); Avisar(nameof(Importe)); Avisar(nameof(DetalleTexto)); }
        }

        public decimal Importe { get { return Precio * Cantidad; } }

        internal RenglonCarrito Copiar()
        {
            return new RenglonCarrito { ProductoId = ProductoId, Nombre = Nombre, Categoria = Categoria, Precio = Precio, Cantidad = Cantidad };
        }

        public string DetalleTexto { get { return Cantidad.ToString(CultureInfo.InvariantCulture) + " × " + Precio.ToString("C2", Mexico); } }

        public event PropertyChangedEventHandler PropertyChanged;

        private void Avisar(string propiedad)
        {
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(propiedad));
        }
    }

    /// <summary>
    /// Venta enviada a SQL Server cuyo resultado aún no conoce el operador. Es de la aplicación y no de la vista: sobrevive a cambiar de
    /// sección, al bloqueo y al cambio de operador, y mientras exista no se puede cobrar otra (mismo criterio que
    /// <see cref="RegistroReferenciasCobroPendientes"/>). Solo se usa desde el hilo de la interfaz.
    /// </summary>
    internal sealed class VentaPendiente
    {
        public static VentaPendiente Actual { get; set; }

        /// <summary>
        /// Ventas cuyo resultado ya vio un operador, o que reconoció como distintas: repetirlas no necesita aviso. Al cerrar la
        /// aplicación se olvida, y entonces manda lo que diga el servidor.
        /// </summary>
        public static HashSet<long> Conocidas { get; } = new HashSet<long>();

        /// <summary>
        /// Referencias que esta ejecución anunció y que ya no pueden ser una venta: su cobro no llegó a enviarse o el servidor lo rechazó. No
        /// son ventas sin terminar, aunque no se hayan podido anular.
        /// </summary>
        public static HashSet<string> Descartadas { get; } = new HashSet<string>();

        public SolicitudVenta Solicitud { get; }

        /// <summary>Lo dejó otra ejecución de la aplicación y se reconoció por el servidor. Null: se envió desde esta.</summary>
        public IntentoVenta Intento { get; }

        /// <summary>Copia de los renglones como los vio el operador, para mostrarlos otra vez.</summary>
        public List<RenglonCarrito> Renglones { get; }

        /// <summary>SQL Server ya confirmó la venta y solo falta mostrar su comprobante. Null: no se sabe si se registró.</summary>
        public long? VentaId { get; set; }

        public VentaPendiente(CarritoVenta carrito, SolicitudVenta solicitud)
        {
            Solicitud = solicitud;
            Renglones = carrito.Renglones.Select(r => r.Copiar()).ToList();
        }

        public VentaPendiente(IntentoVenta intento)
        {
            Intento = intento;
            Solicitud = intento.CrearSolicitud();
            Renglones = intento.Renglones.Select(r => new RenglonCarrito { ProductoId = r.ProductoId, Nombre = r.Nombre, Categoria = r.Categoria, Precio = r.PrecioUnitario, Cantidad = r.Cantidad }).ToList();
        }
    }

    /// <summary>
    /// Venta en curso. Conserva la misma referencia de operación hasta que la venta se registra o se vacía: si se pierde la
    /// respuesta del servidor, confirmar otra vez devuelve la venta ya registrada en vez de cobrarla dos veces.
    /// </summary>
    public sealed class CarritoVenta
    {
        private static readonly CultureInfo Mexico = CultureInfo.GetCultureInfo("es-MX");

        public ObservableCollection<RenglonCarrito> Renglones { get; } = new ObservableCollection<RenglonCarrito>();

        public string ReferenciaOperacion { get; private set; } = CobroReferencia.GenerarNueva();

        public decimal Total { get { return Renglones.Sum(r => r.Importe); } }

        public int Piezas { get { return Renglones.Sum(r => r.Cantidad); } }

        public bool EstaVacio { get { return Renglones.Count == 0; } }

        /// <summary>Añade una pieza del producto (o suma una si ya estaba). Devuelve false si se llegó a un límite.</summary>
        public bool Agregar(Producto producto)
        {
            if (producto == null) throw new ArgumentNullException(nameof(producto));
            RenglonCarrito existente = Renglones.FirstOrDefault(r => r.ProductoId == producto.Id);
            if (existente != null)
            {
                if (existente.Cantidad >= Ventas_conexion.CantidadMaxima) return false;
                existente.Cantidad++;
                return true;
            }

            if (Renglones.Count >= Ventas_conexion.MaximoRenglones) return false;
            Renglones.Add(new RenglonCarrito
            {
                ProductoId = producto.Id,
                Nombre = producto.Nombre,
                Categoria = producto.Categoria,
                Precio = producto.Precio,
                Cantidad = 1
            });
            return true;
        }

        /// <summary>Cambia la cantidad de un renglón; con 0 o menos lo quita.</summary>
        public void CambiarCantidad(RenglonCarrito renglon, int cantidad)
        {
            if (renglon == null || !Renglones.Contains(renglon)) return;
            if (cantidad <= 0)
            {
                Renglones.Remove(renglon);
                return;
            }

            renglon.Cantidad = Math.Min(cantidad, Ventas_conexion.CantidadMaxima);
        }

        public void Quitar(RenglonCarrito renglon)
        {
            Renglones.Remove(renglon);
        }

        /// <summary>Vacía la venta y empieza otra con una referencia nueva.</summary>
        public void Vaciar()
        {
            Renglones.Clear();
            ReferenciaOperacion = CobroReferencia.GenerarNueva();
        }

        /// <summary>Conserva los productos con otra referencia. Solo si el servidor rechazó o anuló la anterior.</summary>
        internal void RenovarReferencia()
        {
            ReferenciaOperacion = CobroReferencia.GenerarNueva();
        }

        /// <summary>Vuelve a mostrar una venta pendiente, con su misma referencia.</summary>
        internal void Restaurar(VentaPendiente pendiente)
        {
            Renglones.Clear();
            foreach (RenglonCarrito r in pendiente.Renglones) Renglones.Add(r.Copiar());
            ReferenciaOperacion = pendiente.Solicitud.ReferenciaOperacion;
        }

        /// <summary>
        /// Pone los precios vigentes y quita lo que ya no se vende. Devuelve, para avisar al operador, qué cambió. Si algo cambió
        /// empieza una referencia nueva: la venta ya no es la que se intentó registrar.
        /// </summary>
        public List<string> ActualizarConCatalogo(IEnumerable<Producto> disponibles)
        {
            Dictionary<long, Producto> porId = (disponibles ?? Enumerable.Empty<Producto>()).Where(p => p.Disponible).ToDictionary(p => p.Id);
            List<string> cambios = new List<string>();
            foreach (RenglonCarrito r in Renglones.ToList())
            {
                Producto p;
                if (!porId.TryGetValue(r.ProductoId, out p))
                {
                    cambios.Add(r.Nombre + " ya no está a la venta y se quitó.");
                    Renglones.Remove(r);
                    continue;
                }

                if (p.Precio != r.Precio)
                {
                    cambios.Add(p.Nombre + ": antes " + r.Precio.ToString("C2", Mexico) + ", ahora " + p.Precio.ToString("C2", Mexico) + ".");
                    r.Precio = p.Precio;
                }

                r.Nombre = p.Nombre;
            }

            if (cambios.Count > 0)
            {
                ReferenciaOperacion = CobroReferencia.GenerarNueva();
            }

            return cambios;
        }

        public SolicitudVenta CrearSolicitud(string medioPago)
        {
            return new SolicitudVenta
            {
                ReferenciaOperacion = ReferenciaOperacion,
                MedioPago = medioPago,
                Renglones = Renglones.Select(r => new RenglonSolicitud { ProductoId = r.ProductoId, Cantidad = r.Cantidad, PrecioVisto = r.Precio }).ToList()
            };
        }

        /// <summary>Texto de la revisión antes de cobrar.</summary>
        public string Resumen(string medioPago)
        {
            IEnumerable<string> lineas = Renglones.Select(r => "• " + r.Nombre + "  " + r.DetalleTexto + " = " + r.Importe.ToString("C2", Mexico));
            return string.Join("\n", lineas) + "\n\nTotal: " + Total.ToString("C2", Mexico) + "\nMedio de pago: " + medioPago;
        }
    }
}
