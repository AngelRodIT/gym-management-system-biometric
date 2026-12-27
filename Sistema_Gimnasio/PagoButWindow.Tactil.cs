using System;
using System.Collections.Generic;
using System.Data;
using System.Globalization;
using System.Linq;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;
using Gym_System.Core;

namespace Sistema_Gimnasio
{
    /// <summary>
    /// Modo táctil de PagoButWindow: pantalla completa con tarjetas de plan, métodos de pago y teclado numérico.
    /// No contiene lógica de cobro. Cada botón solo fija el plan y el medio en los controles de la vista clásica y
    /// delega en los mismos manejadores (btnRevisarResumen_Click, regPagoButton_Click, btnVerificarCobro_Click,
    /// btnAnularPendiente_Click), con el mismo coordinador, la misma referencia idempotente y el mismo comprobante.
    /// </summary>
    public partial class PagoButWindow
    {
        private static readonly CultureInfo Mexico = CultureInfo.GetCultureInfo("es-MX");

        private string _digitosRecibidos = string.Empty;
        private string _nombreSocioTactil;
        private long? _planActualSocio;
        private DateTime? _vencimientoActual;
        // Verificar/reintentar parte de ResultadoIncierto: mientras guarda sigue viéndose ese panel (con su progreso).
        private bool _vieneDeIncierto;

        /// <summary>El cobro quedó confirmado en el servidor (o ya estaba registrado con la misma referencia).</summary>
        public bool CobroConfirmado
        {
            get { return _coordinador.EstadoActual == EstadoInterfazCobro.Confirmado && _coordinador.ComprobanteConfirmado != null; }
        }

        /// <summary>Se envió un cobro y aún no se sabe si quedó: está en curso o su resultado es incierto.</summary>
        public bool CobroSinConfirmar
        {
            get { return _cobroEnCurso || _coordinador.EstadoActual == EstadoInterfazCobro.ResultadoIncierto; }
        }

        /// <summary>Nombre del socio tal como lo devolvió el servidor al abrir el cobro.</summary>
        public string NombreSocio
        {
            get { return _nombreSocioTactil; }
        }

        private sealed class PlanTactil
        {
            public Membresias_agregar Plan { get; set; }
            public string Nombre { get { return Plan.Nombre; } }
            public string Detalle { get { return Plan.Duracion + " " + (Plan.UnidadDuracion ?? string.Empty).ToLowerInvariant(); } }
            public string PrecioTexto { get { return Dinero(Plan.Precio); } }
            public bool EsSuPlan { get; set; }
            public bool Seleccionado { get; set; }
            public Visibility VisibilidadSuPlan { get { return EsSuPlan ? Visibility.Visible : Visibility.Collapsed; } }
        }

        private sealed class OpcionTactil
        {
            public string Texto { get; set; }
            public bool Seleccionada { get; set; }
        }

        private static string Dinero(decimal monto)
        {
            return monto.ToString(monto % 1 == 0 ? "C0" : "C2", Mexico);
        }

        private bool EsEfectivo(string medio)
        {
            return string.Equals(medio, "Efectivo", StringComparison.OrdinalIgnoreCase);
        }

        partial void ConfigurarModoTactil()
        {
            WindowStyle = WindowStyle.None;
            ResizeMode = ResizeMode.NoResize;
            SizeToContent = SizeToContent.Manual;
            MaxHeight = double.PositiveInfinity;
            MinWidth = 0;
            WindowState = WindowState.Maximized;

            vistaClasica.Visibility = Visibility.Collapsed;
            panelTactil.Visibility = Visibility.Visible;

            if (!_puedeCambiarFecha)
            {
                AutomationProperties.SetHelpText(txtTactilResFecha, FechaCobro.AvisoSoloAdministrador);
            }

            CargarDatosSocioTactil();

            // Sin cobro pendiente: deja marcado el plan actual del socio (solo la selección en pantalla; no cobra nada).
            if (_coordinador.EstadoActual == EstadoInterfazCobro.Seleccion && _planActualSocio.HasValue)
            {
                List<Membresias_agregar> planes = cmbMembresias.ItemsSource as List<Membresias_agregar>;
                Membresias_agregar suPlan = planes == null ? null : planes.Find(m => m.id == _planActualSocio.Value);
                if (suPlan != null)
                {
                    cmbMembresias.SelectedItem = suPlan;
                }
            }
        }

        private void CargarDatosSocioTactil()
        {
            _nombreSocioTactil = "Socio #" + _idMiembro;
            string estado = string.Empty;
            try
            {
                DataTable dt = _crearMiembroConexion().ObtenerUsuarioPorId(_idMiembro);
                if (dt != null && dt.Rows.Count > 0)
                {
                    DataRow fila = dt.Rows[0];
                    if (fila["nombre"] != DBNull.Value)
                    {
                        _nombreSocioTactil = fila["nombre"].ToString();
                    }

                    DateTime? inicio = null;
                    if (dt.Columns.Contains("fechaInicio") && fila["fechaInicio"] != DBNull.Value)
                    {
                        inicio = Convert.ToDateTime(fila["fechaInicio"]);
                    }

                    if (dt.Columns.Contains("fechaFin") && fila["fechaFin"] != DBNull.Value)
                    {
                        _vencimientoActual = Convert.ToDateTime(fila["fechaFin"]);
                    }

                    if (dt.Columns.Contains("idMembresia") && fila["idMembresia"] != DBNull.Value)
                    {
                        _planActualSocio = Convert.ToInt64(fila["idMembresia"]);
                    }

                    EstadoVigencia vigencia = VigenciaVista.Evaluar(inicio, _vencimientoActual, DateTime.Today, _planActualSocio.HasValue);
                    estado = vigencia.Etiqueta + " · " + vigencia.Texto;
                }
            }
            catch (Exception)
            {
                // Sin datos del socio el cobro sigue funcionando; solo faltan el encabezado y la marca "Su plan".
            }

            txtTactilNombre.Text = _nombreSocioTactil;
            txtTactilEstadoSocio.Text = estado;
            string[] palabras = _nombreSocioTactil.Split(new[] { ' ' }, StringSplitOptions.RemoveEmptyEntries);
            txtTactilIniciales.Text = string.Concat(palabras.Take(2).Select(p => p.Substring(0, 1))).ToUpperInvariant();
            txtTactilVence.Text = _vencimientoActual.HasValue ? _vencimientoActual.Value.ToString("dd/MM/yyyy", Mexico) : "—";
            if (_vencimientoActual.HasValue && _vencimientoActual.Value.Date < DateTime.Today)
            {
                txtTactilVence.SetResourceReference(TextBlock.ForegroundProperty, "Bad");
            }
        }

        // Refresca la presentación táctil a partir del estado del coordinador. Se invoca al final de ActualizarInterfazEstado.
        partial void ActualizarVistaTactil()
        {
            if (!_modoTactil || panelTactil == null)
            {
                return;
            }

            EstadoInterfazCobro estado = _coordinador.EstadoActual;
            bool enCurso = estado == EstadoInterfazCobro.EnCurso;

            if (estado == EstadoInterfazCobro.ResultadoIncierto)
            {
                _vieneDeIncierto = true;
            }
            else if (!enCurso)
            {
                _vieneDeIncierto = false;
            }

            // Verificar, reintentar o anular desde ResultadoIncierto: sigue el panel de incierto con su progreso, aunque el
            // coordinador conserve el último resumen (si no, la pantalla saltaría al resumen mientras se verifica).
            AvisoCobroPrevio cobroPrevio = _coordinador.AvisoCobroPrevio;
            bool mostrarIncierto = cobroPrevio == null && (estado == EstadoInterfazCobro.ResultadoIncierto || (enCurso && _vieneDeIncierto));
            bool mostrarResumen = cobroPrevio == null && (estado == EstadoInterfazCobro.Resumen
                || (enCurso && !mostrarIncierto && _coordinador.UltimoResumen != null && !_coordinador.VerificadoNoExisteEnServidor));
            tactilCobroPrevio.Visibility = cobroPrevio != null ? Visibility.Visible : Visibility.Collapsed;
            if (cobroPrevio != null)
            {
                txtTactilCobroPrevioTitulo.Text = TituloCobroPrevio(cobroPrevio);
                txtTactilCobroPrevioDetalle.Text = TextoCobroPrevio(cobroPrevio);
                btnTactilPrevioContinuar.Content = TextoContinuarCobroPrevio(cobroPrevio);
                btnTactilPrevioCerrar.IsEnabled = btnTactilPrevioContinuar.IsEnabled = !_cobroEnCurso;
            }

            tactilSeleccion.Visibility = cobroPrevio == null && (estado == EstadoInterfazCobro.Seleccion || (enCurso && !mostrarResumen && !mostrarIncierto)) ? Visibility.Visible : Visibility.Collapsed;
            tactilResumen.Visibility = mostrarResumen ? Visibility.Visible : Visibility.Collapsed;
            tactilIncierto.Visibility = mostrarIncierto ? Visibility.Visible : Visibility.Collapsed;
            pbTactilIncierto.Visibility = mostrarIncierto && enCurso ? Visibility.Visible : Visibility.Collapsed;
            tactilConfirmado.Visibility = CobroConfirmado ? Visibility.Visible : Visibility.Collapsed;
            btnTactilVolver.IsEnabled = !_cobroEnCurso && !CobroConfirmado;

            // Aviso: plan modificado (mismo texto que el banner clásico) o, de vuelta en la selección, el mensaje del coordinador
            // (p. ej. la confirmación de que un cobro pendiente se anuló sin cargo).
            string aviso = _coordinador.AvisoPlanModificado;
            if (string.IsNullOrWhiteSpace(aviso) && estado == EstadoInterfazCobro.Seleccion)
            {
                aviso = _coordinador.MensajeEstado;
            }

            bool hayAviso = !string.IsNullOrWhiteSpace(aviso);
            tactilAviso.Visibility = hayAviso ? Visibility.Visible : Visibility.Collapsed;
            txtTactilAviso.Text = hayAviso ? aviso : string.Empty;

            // Tras anular (el medio de pago se limpia) el efectivo tecleado del intento cancelado no se arrastra.
            if (estado == EstadoInterfazCobro.Seleccion && cmbMedioPago.SelectedItem == null && _digitosRecibidos.Length > 0)
            {
                _digitosRecibidos = string.Empty;
            }

            ActualizarSeleccionTactil();

            ResumenCobro resumen = _coordinador.UltimoResumen;
            txtTactilNueva.Text = resumen != null ? resumen.NuevaVigenciaFin.ToString("dd/MM/yyyy", Mexico) : "—";
            if (resumen != null && resumen.VigenciaFinActual.HasValue)
            {
                txtTactilVence.Text = resumen.VigenciaFinActual.Value.ToString("dd/MM/yyyy", Mexico);
            }

            if (mostrarResumen)
            {
                ActualizarResumenTactil(resumen, enCurso);
            }

            if (mostrarIncierto)
            {
                txtTactilInciertoDetalle.Text = _coordinador.MensajeEstado;
                txtTactilInciertoReferencia.Text = "Referencia pendiente: " + (_coordinador.ReferenciaIncierta ?? string.Empty);
                btnTactilVerificar.IsEnabled = _coordinador.PuedeVerificarPendiente && !_cobroEnCurso;
                btnTactilAnular.IsEnabled = _coordinador.PuedeAnularPendiente && !_cobroEnCurso;
                btnTactilReintentar.Visibility = _coordinador.PuedeReintentarMismaReferencia ? Visibility.Visible : Visibility.Collapsed;
                btnTactilReintentar.IsEnabled = _coordinador.PuedeReintentarMismaReferencia && !_cobroEnCurso;
            }

            if (CobroConfirmado)
            {
                ActualizarConfirmadoTactil();
            }
        }

        private void ActualizarSeleccionTactil()
        {
            List<Membresias_agregar> planes = cmbMembresias.ItemsSource as List<Membresias_agregar>;
            Membresias_agregar elegido = cmbMembresias.SelectedItem as Membresias_agregar;
            if (planes != null)
            {
                icTactilPlanes.ItemsSource = planes.Select(p => new PlanTactil
                {
                    Plan = p,
                    EsSuPlan = _planActualSocio.HasValue && p.id == _planActualSocio.Value,
                    Seleccionado = elegido != null && elegido.id == p.id
                }).ToList();
            }

            IReadOnlyList<string> medios = cmbMedioPago.ItemsSource as IReadOnlyList<string>;
            string medioElegido = cmbMedioPago.SelectedItem as string;
            if (medios != null)
            {
                icTactilMedios.ItemsSource = medios.Select(m => new OpcionTactil
                {
                    Texto = m,
                    Seleccionada = string.Equals(m, medioElegido, StringComparison.OrdinalIgnoreCase)
                }).ToList();
            }

            int periodos = PeriodosSeleccionados;
            icTactilPeriodos.ItemsSource = PeriodosCobro.Opciones.Select(n => new OpcionTactil
            {
                Texto = n.ToString(CultureInfo.InvariantCulture),
                Seleccionada = n == periodos
            }).ToList();

            decimal total = TotalSeleccionado(elegido);
            bool efectivo = EsEfectivo(medioElegido);
            decimal recibido = LeerRecibido();
            txtTactilTotal.Text = Dinero(total);
            panelEfectivo.Visibility = efectivo ? Visibility.Visible : Visibility.Collapsed;
            txtTactilRecibido.Text = TextoRecibidoTecleado(recibido);

            bool cubierto = !efectivo || recibido >= total;
            decimal diferencia = Math.Abs(total - recibido);
            txtTactilDiferenciaEtiqueta.Text = recibido >= total ? "CAMBIO" : "FALTAN";
            txtTactilDiferencia.Text = Dinero(diferencia);
            string claveColor = recibido >= total && total > 0 ? "Ok" : "Bad";
            txtTactilDiferencia.SetResourceReference(TextBlock.ForegroundProperty, claveColor);
            bdTactilDiferencia.SetResourceReference(Border.BackgroundProperty, claveColor == "Ok" ? "OkBg" : "BadBg");

            string texto;
            bool habilitado = false;
            if (elegido == null)
            {
                texto = "Elige un plan";
            }
            else if (TienePrecioInvalido(elegido))
            {
                texto = "Precio del plan inválido";
            }
            else if (string.IsNullOrWhiteSpace(medioElegido))
            {
                texto = "Elige el método de pago";
            }
            else if (!cubierto)
            {
                texto = "Faltan " + Dinero(total - recibido);
            }
            else
            {
                texto = "Revisar y cobrar " + Dinero(total);
                habilitado = true;
            }

            btnTactilCobrar.Content = texto;
            btnTactilCobrar.IsEnabled = habilitado && _coordinador.EstadoActual == EstadoInterfazCobro.Seleccion && !_cobroEnCurso;
        }

        private decimal TotalSeleccionado(Membresias_agregar plan)
        {
            return plan != null ? plan.Precio * PeriodosSeleccionados : 0m;
        }

        private void ActualizarResumenTactil(ResumenCobro resumen, bool enCurso)
        {
            if (resumen != null)
            {
                txtTactilResPlan.Text = resumen.Concepto;
                txtTactilResMonto.Text = TextoImporte(resumen.Monto, resumen.Periodos, resumen.PrecioPlan);
                txtTactilResMedio.Text = _coordinador.MedioPagoSeleccionado ?? string.Empty;
                txtTactilResFecha.Text = txtResumenFecha.Text;
                txtTactilResVigencia.Text = txtResumenVigencia.Text;

                bool efectivo = EsEfectivo(_coordinador.MedioPagoSeleccionado);
                txtTactilResEfectivo.Visibility = txtTactilResEfectivoEtiqueta.Visibility = efectivo ? Visibility.Visible : Visibility.Collapsed;
                if (efectivo)
                {
                    // La cobertura se valida contra el importe del resumen (recalculado en SQL), no contra el precio de la tarjeta.
                    decimal recibido = LeerRecibido();
                    txtTactilResEfectivo.Text = recibido >= resumen.Monto
                        ? "Recibido " + Dinero(recibido) + " · Cambio " + Dinero(recibido - resumen.Monto)
                        : "Recibido " + Dinero(recibido) + " · Faltan " + Dinero(resumen.Monto - recibido) + ". Pulsa Modificar para corregir el efectivo.";
                }
            }

            pbTactil.Visibility = enCurso ? Visibility.Visible : Visibility.Collapsed;
            txtTactilResEstado.Text = _coordinador.MensajeEstado ?? string.Empty;
            btnTactilModificar.IsEnabled = _coordinador.EstadoActual == EstadoInterfazCobro.Resumen && !_cobroEnCurso;
            bool efectivoInsuficiente = EfectivoInsuficienteParaResumen(resumen);
            btnTactilConfirmar.Content = efectivoInsuficiente ? "Faltan " + Dinero(resumen.Monto - LeerRecibido()) : "Confirmar cobro";
            btnTactilConfirmar.IsEnabled = _coordinador.PuedeConfirmarResumen && !_cobroEnCurso && !efectivoInsuficiente;
        }

        // Efectivo: el dinero recibido debe cubrir el monto del resumen vigente (también al reconfirmar tras cambiar de plan).
        private bool EfectivoInsuficienteParaResumen(ResumenCobro resumen)
        {
            return resumen != null
                && EsEfectivo(_coordinador.MedioPagoSeleccionado)
                && LeerRecibido() < resumen.Monto;
        }

        private void ActualizarConfirmadoTactil()
        {
            ComprobanteInterno comprobante = _coordinador.ComprobanteConfirmado;
            string[] palabras = (_nombreSocioTactil ?? string.Empty).Split(new[] { ' ' }, StringSplitOptions.RemoveEmptyEntries);
            txtTactilPasa.Text = palabras.Length > 0 ? "Cobro confirmado, " + palabras[0] : "Cobro confirmado";
            txtTactilConfirmadoDetalle.Text = (_coordinador.EsReintentoConfirmado ? "Cobro ya registrado, sin cargo duplicado. " : string.Empty)
                + comprobante.Concepto + " · " + comprobante.VigenciaVisible;
            txtTactilFolio.Text = "Comprobante interno " + comprobante.Folio;

            bool efectivo = EsEfectivo(_coordinador.MedioPagoSeleccionado) && !_coordinador.EsReintentoConfirmado;
            decimal recibido = LeerRecibido();
            decimal cambio = recibido - comprobante.Monto;
            // Nunca se muestra «Cambio $0»: sin cambio o con faltante el texto permanece oculto.
            txtTactilCambio.Visibility = efectivo && cambio > 0 ? Visibility.Visible : Visibility.Collapsed;
            txtTactilCambio.Text = "Cambio " + Dinero(cambio);
        }

        // El efectivo recibido se teclea en pesos con punto decimal opcional y hasta 2 decimales (centavos de caja); todo en decimal.
        private decimal LeerRecibido()
        {
            decimal valor;
            return decimal.TryParse(_digitosRecibidos, NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture, out valor) ? valor : 0m;
        }

        private void GuardarRecibido(decimal valor)
        {
            _digitosRecibidos = valor <= 0 ? string.Empty : Math.Round(valor, 2, MidpointRounding.AwayFromZero).ToString("0.##", CultureInfo.InvariantCulture);
        }

        // Mientras se teclea se muestra lo escrito tal cual («$399.», «$399.0», «$399.05»); sin punto, el importe con formato.
        private string TextoRecibidoTecleado(decimal recibido)
        {
            int punto = _digitosRecibidos.IndexOf('.');
            if (punto < 0)
            {
                return Dinero(recibido);
            }

            decimal entero;
            decimal.TryParse(_digitosRecibidos.Substring(0, punto), NumberStyles.None, CultureInfo.InvariantCulture, out entero);
            return entero.ToString("C0", Mexico) + _digitosRecibidos.Substring(punto);
        }

        // Borra la última tecla; si solo queda «0» (p. ej. al borrar el punto de «0.») se vacía para no encadenar «05».
        internal static string QuitarUltimaTecla(string actual)
        {
            if (string.IsNullOrEmpty(actual))
            {
                return string.Empty;
            }

            string resultado = actual.Substring(0, actual.Length - 1);
            return resultado == "0" ? string.Empty : resultado;
        }

        // Teclea un dígito o el punto sobre el texto actual; devuelve el texto resultante (sin cambios si la tecla no cabe).
        internal static string AplicarTecla(string actual, string tecla)
        {
            actual = actual ?? string.Empty;
            int punto = actual.IndexOf('.');
            if (tecla == ".")
            {
                if (punto >= 0)
                {
                    return actual;
                }

                return actual.Length == 0 ? "0." : actual + ".";
            }

            if (punto >= 0)
            {
                // Con punto: solo 2 decimales.
                return actual.Length - punto - 1 >= 2 ? actual : actual + tecla;
            }

            // Sin punto: hasta 7 dígitos enteros y sin ceros a la izquierda.
            if (actual == "0")
            {
                return tecla == "0" ? actual : tecla;
            }

            if (actual.Length >= 7 || (tecla == "0" && actual.Length == 0))
            {
                return actual;
            }

            return actual + tecla;
        }

        private void TactilVolver_Click(object sender, RoutedEventArgs e)
        {
            Close();
        }

        private void TactilPlan_Click(object sender, RoutedEventArgs e)
        {
            Membresias_agregar plan = (sender as FrameworkElement)?.Tag as Membresias_agregar;
            if (plan == null || _cobroEnCurso || !_coordinador.ControlesEdicionHabilitados)
            {
                return;
            }

            cmbMembresias.SelectedItem = plan;
            ActualizarSeleccionTactil();
        }

        private void TactilPeriodos_Click(object sender, RoutedEventArgs e)
        {
            int periodos;
            if (!int.TryParse((sender as FrameworkElement)?.Tag as string, NumberStyles.None, CultureInfo.InvariantCulture, out periodos) ||
                _cobroEnCurso || !_coordinador.ControlesEdicionHabilitados)
            {
                return;
            }

            cmbPeriodos.SelectedItem = periodos;
            ActualizarSeleccionTactil();
        }

        private void TactilMedio_Click(object sender, RoutedEventArgs e)
        {
            string medio = (sender as FrameworkElement)?.Tag as string;
            if (string.IsNullOrWhiteSpace(medio) || _cobroEnCurso || !_coordinador.ControlesEdicionHabilitados)
            {
                return;
            }

            cmbMedioPago.SelectedItem = medio;
            ActualizarSeleccionTactil();
        }

        private void TactilTecla_Click(object sender, RoutedEventArgs e)
        {
            string tecla = (sender as FrameworkElement)?.Tag as string;
            if (string.IsNullOrEmpty(tecla))
            {
                return;
            }

            if (tecla == "C")
            {
                _digitosRecibidos = string.Empty;
            }
            else if (tecla == "B")
            {
                _digitosRecibidos = QuitarUltimaTecla(_digitosRecibidos);
            }
            else
            {
                _digitosRecibidos = AplicarTecla(_digitosRecibidos, tecla);
            }

            ActualizarSeleccionTactil();
        }

        // Billetes: "Exacto" iguala el total (importe decimal exacto, sin redondear); los demás suman al efectivo recibido.
        private void TactilBillete_Click(object sender, RoutedEventArgs e)
        {
            string valor = (sender as FrameworkElement)?.Tag as string;
            Membresias_agregar plan = cmbMembresias.SelectedItem as Membresias_agregar;
            if (string.IsNullOrEmpty(valor))
            {
                return;
            }

            if (valor == "E")
            {
                if (plan != null)
                {
                    GuardarRecibido(TotalSeleccionado(plan));
                }
            }
            else
            {
                decimal billete;
                if (decimal.TryParse(valor, NumberStyles.None, CultureInfo.InvariantCulture, out billete))
                {
                    GuardarRecibido(Math.Min(LeerRecibido() + billete, 9999999m));
                }
            }

            ActualizarSeleccionTactil();
        }

        // Equivale a «Revisar resumen de cobro» de la vista clásica.
        private void TactilCobrar_Click(object sender, RoutedEventArgs e)
        {
            btnRevisarResumen_Click(sender, e);
        }

        private void TactilModificar_Click(object sender, RoutedEventArgs e)
        {
            btnModificarResumen_Click(sender, e);
        }

        // Equivale a «Confirmar cobro»: referencia idempotente, comprobante y manejo de resultado incierto salen de regPagoButton_Click.
        private void TactilConfirmar_Click(object sender, RoutedEventArgs e)
        {
            if (EfectivoInsuficienteParaResumen(_coordinador.UltimoResumen))
            {
                ActualizarVistaTactil();
                return;
            }

            regPagoButton_Click(sender, e);
        }

        private void TactilVerificar_Click(object sender, RoutedEventArgs e)
        {
            btnVerificarCobro_Click(sender, e);
        }

        private void TactilReintentar_Click(object sender, RoutedEventArgs e)
        {
            regPagoButton_Click(sender, e);
        }

        private void TactilAnular_Click(object sender, RoutedEventArgs e)
        {
            btnAnularPendiente_Click(sender, e);
        }

        private void TactilPrevioContinuar_Click(object sender, RoutedEventArgs e)
        {
            btnCobroPrevioContinuar_Click(sender, e);
        }
    }
}
