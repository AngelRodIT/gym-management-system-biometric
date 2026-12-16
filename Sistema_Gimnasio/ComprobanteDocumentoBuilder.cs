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
    /// Construye e imprime el comprobante interno (no fiscal) usando WPF FlowDocument y PrintDialog
    /// sin dependencias externas adicionales.
    /// </summary>
    public static class ComprobanteDocumentoBuilder
    {
        public static FlowDocument ConstruirFlowDocument(
            ComprobanteInterno comprobante,
            bool esReimpresion = false,
            double? anchoPagina = null)
        {
            if (comprobante == null)
            {
                throw new ArgumentNullException(nameof(comprobante));
            }

            double pageWidth = anchoPagina.HasValue && anchoPagina.Value > 180 ? anchoPagina.Value : 420;
            FlowDocument doc = new FlowDocument
            {
                Background = Brushes.White,
                Foreground = Brushes.Black,
                FontFamily = new FontFamily("Segoe UI"),
                FontSize = 12,
                PageWidth = pageWidth,
                ColumnWidth = pageWidth,
                PagePadding = new Thickness(24)
            };

            Paragraph titulo = new Paragraph(new Run("ZONA FITNESS"))
            {
                FontSize = 18,
                FontWeight = FontWeights.Bold,
                TextAlignment = TextAlignment.Center,
                Margin = new Thickness(0, 0, 0, 2)
            };
            doc.Blocks.Add(titulo);

            Paragraph subtitulo = new Paragraph(new Run("COMPROBANTE INTERNO DE PAGO"))
            {
                FontSize = 13,
                FontWeight = FontWeights.SemiBold,
                TextAlignment = TextAlignment.Center,
                Margin = new Thickness(0, 0, 0, 8)
            };
            doc.Blocks.Add(subtitulo);

            Paragraph avisoNoFiscal = new Paragraph(new Run("DOCUMENTO INTERNO — NO VÁLIDO COMO COMPROBANTE FISCAL"))
            {
                FontSize = 10,
                FontWeight = FontWeights.Bold,
                Foreground = new SolidColorBrush(Color.FromRgb(120, 53, 15)),
                Background = new SolidColorBrush(Color.FromRgb(254, 243, 199)),
                TextAlignment = TextAlignment.Center,
                Padding = new Thickness(6, 4, 6, 4),
                Margin = new Thickness(0, 0, 0, 8)
            };
            doc.Blocks.Add(avisoNoFiscal);

            if (esReimpresion)
            {
                Paragraph bannerReimpresion = new Paragraph(new Run("REIMPRESIÓN / CONSULTA DE COMPROBANTE (SIN CARGO ADICIONAL)"))
                {
                    FontSize = 10,
                    FontWeight = FontWeights.Bold,
                    Foreground = new SolidColorBrush(Color.FromRgb(30, 64, 175)),
                    Background = new SolidColorBrush(Color.FromRgb(219, 234, 254)),
                    TextAlignment = TextAlignment.Center,
                    Padding = new Thickness(6, 4, 6, 4),
                    Margin = new Thickness(0, 0, 0, 10)
                };
                doc.Blocks.Add(bannerReimpresion);
            }

            Table tabla = new Table
            {
                CellSpacing = 0,
                Margin = new Thickness(0, 4, 0, 10)
            };
            tabla.Columns.Add(new TableColumn { Width = new GridLength(130) });
            tabla.Columns.Add(new TableColumn { Width = new GridLength(1, GridUnitType.Star) });

            TableRowGroup grupo = new TableRowGroup();
            tabla.RowGroups.Add(grupo);

            string socioTexto = comprobante.IdMiembro.HasValue
                ? string.Format(CultureInfo.CurrentCulture, "{0} (ID #{1})", comprobante.NombreSocio, comprobante.IdMiembro.Value)
                : comprobante.NombreSocio;

            AgregarFila(grupo, "Folio:", comprobante.Folio, resaltarValor: true);
            AgregarFila(grupo, "Fecha:", comprobante.Fecha.ToString("dd/MM/yyyy HH:mm", CultureInfo.CurrentCulture));
            AgregarFila(grupo, "Socio:", socioTexto);
            AgregarFila(grupo, "Concepto:", comprobante.Concepto);
            AgregarFila(grupo, "Vigencia:", comprobante.VigenciaVisible);
            AgregarFila(grupo, "Medio de pago:", comprobante.MedioPagoVisible, resaltarValor: true);
            AgregarFila(grupo, "Monto:", comprobante.Monto.ToString("C", CultureInfo.CurrentCulture), resaltarValor: true);
            AgregarFila(grupo, "Operador:", comprobante.OperadorVisible);
            AgregarFila(
                grupo,
                "Referencia:",
                string.IsNullOrWhiteSpace(comprobante.ReferenciaOperacion) ? "N/D" : comprobante.ReferenciaOperacion,
                valorChico: true);

            doc.Blocks.Add(tabla);

            Paragraph pie = new Paragraph
            {
                FontSize = 10,
                Foreground = new SolidColorBrush(Color.FromRgb(75, 85, 99)),
                TextAlignment = TextAlignment.Center,
                Margin = new Thickness(0, 8, 0, 0)
            };
            pie.Inlines.Add(new Run(ComprobanteInterno.LeyendaNoFiscal));
            pie.Inlines.Add(new LineBreak());
            pie.Inlines.Add(new Run("Conserve este comprobante interno para aclaraciones en recepción."));
            doc.Blocks.Add(pie);

            return doc;
        }

        public static bool Imprimir(ComprobanteInterno comprobante, bool esReimpresion = false)
        {
            if (comprobante == null)
            {
                throw new ArgumentNullException(nameof(comprobante));
            }

            PrintDialog printDialog = new PrintDialog();
            if (printDialog.ShowDialog() != true)
            {
                return false;
            }

            FlowDocument docImpresion = ConstruirFlowDocument(
                comprobante,
                esReimpresion,
                printDialog.PrintableAreaWidth);

            IDocumentPaginatorSource paginador = docImpresion;
            printDialog.PrintDocument(
                paginador.DocumentPaginator,
                "Comprobante " + comprobante.Folio);

            return true;
        }

        private static void AgregarFila(
            TableRowGroup grupo,
            string etiqueta,
            string valor,
            bool resaltarValor = false,
            bool valorChico = false)
        {
            TableRow fila = new TableRow();

            TableCell celdaEtiqueta = new TableCell(new Paragraph(new Run(etiqueta))
            {
                FontWeight = FontWeights.SemiBold,
                Foreground = new SolidColorBrush(Color.FromRgb(55, 65, 81)),
                Margin = new Thickness(0, 4, 8, 4)
            })
            {
                BorderBrush = new SolidColorBrush(Color.FromRgb(229, 231, 235)),
                BorderThickness = new Thickness(0, 0, 0, 1)
            };

            Paragraph pValor = new Paragraph(new Run(valor ?? string.Empty))
            {
                FontWeight = resaltarValor ? FontWeights.Bold : FontWeights.Normal,
                FontSize = valorChico ? 10 : (resaltarValor ? 13 : 12),
                Margin = new Thickness(0, 4, 0, 4)
            };

            TableCell celdaValor = new TableCell(pValor)
            {
                BorderBrush = new SolidColorBrush(Color.FromRgb(229, 231, 235)),
                BorderThickness = new Thickness(0, 0, 0, 1)
            };

            fila.Cells.Add(celdaEtiqueta);
            fila.Cells.Add(celdaValor);
            grupo.Rows.Add(fila);
        }
    }
}
