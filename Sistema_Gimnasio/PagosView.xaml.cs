using System;
using System.Globalization;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using Gym_System.Core;

namespace Sistema_Gimnasio
{
    public partial class PagosView : UserControl
    {
        // Reparto del total entre membresías, visitas y productos. Un neto negativo (más devuelto/cancelado que cobrado en el
        // periodo) no ocupa barra: se muestra en su leyenda y ya está restado del total cobrado.
        private void MostrarDistribucion(decimal planes, decimal visitas, decimal productos)
        {
            decimal p = Math.Max(0m, planes), v = Math.Max(0m, visitas), r = Math.Max(0m, productos);
            decimal suma = p + v + r;
            bool hay = suma > 0;
            Distribucion.Visibility = hay ? Visibility.Visible : Visibility.Collapsed;
            PuntoPlanes.Visibility = hay || planes != 0 ? Visibility.Visible : Visibility.Collapsed;
            PuntoVisitas.Visibility = hay ? Visibility.Visible : Visibility.Collapsed;
            PuntoProductos.Visibility = hay || productos != 0 ? Visibility.Visible : Visibility.Collapsed;
            ParteMembresias.Width = new GridLength(hay ? (double)p : 1, GridUnitType.Star);
            ParteVisitas.Width = new GridLength(hay ? (double)v : 0, GridUnitType.Star);
            ParteProductos.Width = new GridLength(hay ? (double)r : 0, GridUnitType.Star);
            LeyendaPlanes.Text = planes < 0
                ? "Membresías: " + planes.ToString("C2", Mexico) + " (devoluciones de cobros anteriores)"
                : hay ? "Membresías " + (p / suma).ToString("P1", Mexico) : (productos != 0 ? string.Empty : "Sin cobros en el periodo seleccionado.");
            LeyendaVisitas.Text = hay ? "Visitas " + (v / suma).ToString("P1", Mexico) : string.Empty;
            LeyendaProductos.Text = productos < 0
                ? "Productos: " + productos.ToString("C2", Mexico) + " (cancelaciones de ventas anteriores)"
                : hay ? "Productos " + (r / suma).ToString("P1", Mexico) : string.Empty;
        }

        private static readonly CultureInfo Mexico = CultureInfo.GetCultureInfo("es-MX");
        private readonly Pagos_conexion conexion = new Pagos_conexion();
        private bool cambiandoPeriodo;
        private List<PagoPeriodo> pagosPeriodo = new List<PagoPeriodo>();

        public PagosView()
        {
            Autorizacion.Exigir(PermisoOperacion.VerReportesIngresos, "Abrir reportes de ingresos");
            InitializeComponent();
            AplicarPeriodo(Mes);
        }

        private void Periodo_Click(object sender, RoutedEventArgs e)
        {
            AplicarPeriodo((RadioButton)sender);
        }

        private void AplicarPeriodo(RadioButton periodo)
        {
            DateTime hoy = DateTime.Today;
            var semana = ReportesPeriodoCalculador.CalcularSemanaLunesADomingo(hoy);
            var mes = ReportesPeriodoCalculador.CalcularRangoMes(hoy);
            cambiandoPeriodo = true;
            Desde.SelectedDate = periodo == Mes ? mes.InicioMes : periodo == Semana ? semana.Lunes : hoy;
            Hasta.SelectedDate = periodo == Mes ? mes.UltimoDiaMes : periodo == Semana ? semana.Domingo : hoy;
            periodo.IsChecked = true;
            cambiandoPeriodo = false;
            CargarDatos();
        }

        private void Fechas_Changed(object sender, SelectionChangedEventArgs e)
        {
            if (cambiandoPeriodo) return;
            Hoy.IsChecked = Semana.IsChecked = Mes.IsChecked = false;
            ErrorPeriodo.Visibility = Visibility.Collapsed;
        }

        private void Fecha_Error(object sender, DatePickerDateValidationErrorEventArgs e)
        {
            e.ThrowException = false;
            ((DatePicker)sender).SelectedDate = null;
            MostrarError("Escribe una fecha válida en formato día/mes/año.");
        }

        private void Cargar_Click(object sender, RoutedEventArgs e)
        {
            CargarDatos();
        }

        private void MostrarError(string mensaje)
        {
            ErrorPeriodo.Text = mensaje;
            ErrorPeriodo.Visibility = Visibility.Visible;
        }

        private void Desglose_SelectionChanged(object sender, SelectionChangedEventArgs e)
        {
            MostrarPagos(Desglose.SelectedItem as DesglosePlan);
        }

        private void QuitarFiltroPlan_Click(object sender, RoutedEventArgs e)
        {
            Desglose.SelectedItem = null;
        }

        // Los pagos ocupan el lugar del desglose hasta volver con «Ver desglose»; el plan seleccionado se conserva.
        private void VerPagos_Click(object sender, RoutedEventArgs e)
        {
            PanelDesglose.Visibility = Visibility.Collapsed;
            PanelPagos.Visibility = Visibility.Visible;
        }

        private void VerDesglose_Click(object sender, RoutedEventArgs e)
        {
            PanelPagos.Visibility = Visibility.Collapsed;
            PanelDesglose.Visibility = Visibility.Visible;
        }

        // Lista los pagos del periodo; si hay un plan elegido en el desglose, solo los de ese plan.
        private void MostrarPagos(DesglosePlan plan)
        {
            IEnumerable<PagoPeriodo> lista = pagosPeriodo;
            if (plan != null)
            {
                lista = lista.Where(p => (long?)p.IdMembresia == plan.IdMembresia);
            }

            List<PagoPeriodo> visibles = lista.ToList();
            ListaPagos.ItemsSource = visibles;
            SinPagos.Visibility = visibles.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
            TituloPagos.Text = plan == null ? "Pagos del periodo" : "Pagos · " + plan.Nombre;
            QuitarFiltroPlan.Visibility = plan == null ? Visibility.Collapsed : Visibility.Visible;
            VerPagos.Content = plan == null ? "Ver pagos del periodo →" : "Ver pagos de este plan →";
        }

        private void CargarDatos()
        {
            if (!Desde.SelectedDate.HasValue || !Hasta.SelectedDate.HasValue)
            {
                MostrarError("Selecciona las dos fechas del periodo.");
                return;
            }

            DateTime inicio = Desde.SelectedDate.Value;
            DateTime fin = Hasta.SelectedDate.Value;
            if (inicio > fin || inicio.Year < 1753 || fin == DateTime.MaxValue.Date)
            {
                MostrarError("Revisa el periodo. La fecha inicial debe ser anterior o igual a la final y estar dentro del rango admitido.");
                return;
            }

            try
            {
                var activos = conexion.ObtenerReporteMembresiasActivos();
                var pagos = conexion.ReportePagosConNombreMembresia(inicio, fin);
                var visitas = conexion.ObtenerTotalesVisitasPorFecha(inicio, fin);
                var productos = conexion.ObtenerTotalesProductosPorFecha(inicio, fin);
                decimal planes = pagos.Sum(p => p.Monto);
                decimal total = planes + visitas.TotalVisitas + productos.TotalProductos;
                var filas = DesglosePlan.Combinar(activos, pagos, planes);

                pagosPeriodo = conexion.ObtenerPagosDelPeriodo(inicio, fin);
                Desglose.ItemsSource = filas;
                MostrarPagos(null);
                SinPlanes.Visibility = filas.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
                TotalCobrado.Content = total.ToString("C2", Mexico);
                TotalPlanes.Content = planes.ToString("C2", Mexico);
                TotalVisitas.Content = visitas.TotalVisitas.ToString("C2", Mexico);
                TotalProductos.Content = productos.TotalProductos.ToString("C2", Mexico);
                CantidadVisitas.Content = visitas.TotalIds.ToString("N0", Mexico);
                Resumen.Text = string.Format(Mexico, "{0:N0} socios activos     ·     Esperado actual {1:C2}     ·     Cobrado en planes {2:C2}",
                    activos.Sum(p => p.TotalUsuarios), activos.Sum(p => p.TotalEsperado), planes);
                PeriodoAplicado.Text = $"Periodo aplicado · {inicio:dd/MM/yyyy} – {fin:dd/MM/yyyy}";
                MostrarDistribucion(planes, visitas.TotalVisitas, productos.TotalProductos);
                ErrorPeriodo.Visibility = Visibility.Collapsed;
            }
            catch (Exception)
            {
                MostrarError("No se pudo actualizar el reporte. Verifica la conexión y tus permisos antes de volver a cargar los datos.");
            }
        }
    }
}
