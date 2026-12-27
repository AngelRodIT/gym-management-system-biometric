using System;
using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Media;
using Gym_System.Core;

namespace Sistema_Gimnasio
{
    /// <summary>
    /// Comprobante interno (no fiscal) de una venta de productos, con el mismo formato que el de los cobros de membresía.
    /// </summary>
    public static class ComprobanteVentaDocumento
    {
        private static readonly CultureInfo Mexico = CultureInfo.GetCultureInfo("es-MX");

        public static FlowDocument Construir(Venta venta, bool esReimpresion = false, double? anchoPagina = null)
        {
            if (venta == null) throw new ArgumentNullException(nameof(venta));

            FlowDocument doc = new FlowDocument
            {
                Background = Brushes.White,
                Foreground = Brushes.Black,
                FontFamily = new FontFamily("Segoe UI"),
                FontSize = 12,
                PagePadding = new Thickness(24)
            };

            if (anchoPagina.HasValue)
            {
                doc.PageWidth = anchoPagina.Value > 180 ? anchoPagina.Value : 420;
                doc.ColumnWidth = doc.PageWidth;
            }

            doc.Blocks.Add(new Paragraph(new Run("ZONA FITNESS"))
            {
                FontSize = 18,
                FontWeight = FontWeights.Bold,
                TextAlignment = TextAlignment.Center,
                Margin = new Thickness(0, 0, 0, 2)
            });
            doc.Blocks.Add(new Paragraph(new Run("COMPROBANTE INTERNO DE VENTA"))
            {
                FontSize = 13,
                FontWeight = FontWeights.SemiBold,
                TextAlignment = TextAlignment.Center,
                Margin = new Thickness(0, 0, 0, 8)
            });
            doc.Blocks.Add(Banda("DOCUMENTO INTERNO — NO VÁLIDO COMO COMPROBANTE FISCAL", Color.FromRgb(120, 53, 15), Color.FromRgb(254, 243, 199)));

            if (venta.Cancelada)
            {
                string cuando = venta.CanceladaEl.HasValue ? " EL " + venta.CanceladaEl.Value.ToString("dd/MM/yyyy HH:mm", Mexico) : string.Empty;
                doc.Blocks.Add(Banda("VENTA CANCELADA" + cuando, Color.FromRgb(153, 27, 27), Color.FromRgb(254, 226, 226)));
            }
            else if (esReimpresion)
            {
                doc.Blocks.Add(Banda("REIMPRESIÓN / CONSULTA DE COMPROBANTE (SIN CARGO ADICIONAL)", Color.FromRgb(30, 64, 175), Color.FromRgb(219, 234, 254)));
            }

            Section campos = new Section { Margin = new Thickness(0, 4, 0, 6) };
            AgregarCampo(campos, "Folio:", venta.Folio, resaltar: true);
            AgregarCampo(campos, "Fecha:", venta.FechaHora.ToString("dd/MM/yyyy HH:mm", Mexico));
            doc.Blocks.Add(campos);

            Table tabla = new Table { CellSpacing = 0, Margin = new Thickness(0, 2, 0, 6) };
            tabla.Columns.Add(new TableColumn { Width = new GridLength(3, GridUnitType.Star) });
            tabla.Columns.Add(new TableColumn { Width = new GridLength(1.4, GridUnitType.Star) });
            tabla.Columns.Add(new TableColumn { Width = new GridLength(1.4, GridUnitType.Star) });
            TableRowGroup grupo = new TableRowGroup();
            grupo.Rows.Add(Fila(true, "Producto", "Cant. × precio", "Importe"));
            foreach (RenglonVenta r in venta.Renglones)
            {
                grupo.Rows.Add(Fila(false,
                    r.Nombre,
                    r.Cantidad.ToString(CultureInfo.InvariantCulture) + " × " + r.PrecioUnitario.ToString("C2", Mexico),
                    r.Importe.ToString("C2", Mexico)));
            }

            tabla.RowGroups.Add(grupo);
            doc.Blocks.Add(tabla);

            Section pie = new Section { Margin = new Thickness(0, 0, 0, 10) };
            AgregarCampo(pie, "Total:", venta.Total.ToString("C2", Mexico), resaltar: true);
            AgregarCampo(pie, "Medio de pago:", venta.MedioPago, resaltar: true);
            AgregarCampo(pie, "Operador:", venta.OperadorVisible);
            if (venta.Cancelada)
            {
                AgregarCampo(pie, "Cancelada por:", venta.CanceladaPor ?? "N/D");
                AgregarCampo(pie, "Motivo:", string.IsNullOrWhiteSpace(venta.MotivoCancelacion) ? "Sin motivo" : venta.MotivoCancelacion);
            }

            AgregarCampo(pie, "Referencia:", venta.ReferenciaOperacion, chico: true);
            doc.Blocks.Add(pie);

            Paragraph leyenda = new Paragraph
            {
                FontSize = 10,
                Foreground = new SolidColorBrush(Color.FromRgb(75, 85, 99)),
                TextAlignment = TextAlignment.Center,
                Margin = new Thickness(0, 8, 0, 0)
            };
            leyenda.Inlines.Add(new Run(Venta.LeyendaNoFiscal));
            leyenda.Inlines.Add(new LineBreak());
            leyenda.Inlines.Add(new Run("Conserve este comprobante interno para aclaraciones en recepción."));
            doc.Blocks.Add(leyenda);
            return doc;
        }

        /// <summary>Muestra el diálogo de impresión y devuelve si se aceptó (seam de pruebas).</summary>
        internal static Func<PrintDialog, bool> ElegirImpresora { get; set; } = dialogo => dialogo.ShowDialog() == true;

        /// <summary>Envía el comprobante a la impresora elegida (seam de pruebas).</summary>
        internal static Action<PrintDialog, Venta, bool> Enviar { get; set; } = EnviarAImpresora;

        public static bool Imprimir(Venta venta, bool esReimpresion = false)
        {
            if (venta == null) throw new ArgumentNullException(nameof(venta));

            long sesion = SesionOperador.Generacion;
            PrintDialog dialogo = new PrintDialog();
            if (!ElegirImpresora(dialogo)) return false;

            // El diálogo es del sistema y sigue abierto tras un bloqueo: aceptarlo solo vale en la sesión que pidió imprimir (#125).
            if (!SesionOperador.EstaAutenticado || SesionOperador.Generacion != sesion)
            {
                if (SesionOperador.EstaAutenticado)
                {
                    MessageBox.Show("No se imprimió: la sesión cambió después de pedirlo. Vuelve a abrir el comprobante desde el historial de ventas.",
                        "Imprimir comprobante", MessageBoxButton.OK, MessageBoxImage.Warning);
                }

                return false;
            }

            Enviar(dialogo, venta, esReimpresion);
            return true;
        }

        private static void EnviarAImpresora(PrintDialog dialogo, Venta venta, bool esReimpresion)
        {
            IDocumentPaginatorSource paginador = Construir(venta, esReimpresion, dialogo.PrintableAreaWidth);
            dialogo.PrintDocument(paginador.DocumentPaginator, "Comprobante " + venta.Folio);
        }

        private static Paragraph Banda(string texto, Color tinta, Color fondo)
        {
            return new Paragraph(new Run(texto))
            {
                FontSize = 10,
                FontWeight = FontWeights.Bold,
                Foreground = new SolidColorBrush(tinta),
                Background = new SolidColorBrush(fondo),
                TextAlignment = TextAlignment.Center,
                Padding = new Thickness(6, 4, 6, 4),
                Margin = new Thickness(0, 0, 0, 8)
            };
        }

        private static TableRow Fila(bool encabezado, string producto, string detalle, string importe)
        {
            TableRow fila = new TableRow();
            fila.Cells.Add(Celda(producto, encabezado, TextAlignment.Left));
            fila.Cells.Add(Celda(detalle, encabezado, TextAlignment.Right));
            fila.Cells.Add(Celda(importe, encabezado, TextAlignment.Right));
            return fila;
        }

        private static TableCell Celda(string texto, bool encabezado, TextAlignment alineacion)
        {
            return new TableCell(new Paragraph(new Run(texto ?? string.Empty))
            {
                FontSize = encabezado ? 10.5 : 11.5,
                FontWeight = encabezado ? FontWeights.SemiBold : FontWeights.Normal,
                Foreground = encabezado ? new SolidColorBrush(Color.FromRgb(55, 65, 81)) : Brushes.Black,
                TextAlignment = alineacion,
                Margin = new Thickness(0)
            })
            {
                Padding = new Thickness(0, 4, 4, 5),
                BorderBrush = new SolidColorBrush(Color.FromRgb(229, 231, 235)),
                BorderThickness = new Thickness(0, 0, 0, 1)
            };
        }

        private static void AgregarCampo(Section seccion, string etiqueta, string valor, bool resaltar = false, bool chico = false)
        {
            Paragraph campo = new Paragraph
            {
                Margin = new Thickness(0),
                Padding = new Thickness(0, 4, 0, 5),
                BorderBrush = new SolidColorBrush(Color.FromRgb(229, 231, 235)),
                BorderThickness = new Thickness(0, 0, 0, 1),
                KeepTogether = true
            };
            campo.Inlines.Add(new Run(etiqueta) { FontSize = 10.5, FontWeight = FontWeights.SemiBold, Foreground = new SolidColorBrush(Color.FromRgb(55, 65, 81)) });
            campo.Inlines.Add(new LineBreak());
            campo.Inlines.Add(new Run(valor ?? string.Empty)
            {
                FontWeight = resaltar ? FontWeights.Bold : FontWeights.Normal,
                FontSize = chico ? 10 : (resaltar ? 13 : 12),
                Foreground = Brushes.Black
            });
            seccion.Blocks.Add(campo);
        }
    }
}
