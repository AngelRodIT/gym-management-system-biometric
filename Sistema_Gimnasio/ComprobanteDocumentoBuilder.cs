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

            if (comprobante.Devuelto)
            {
                string cuando = comprobante.DevueltoEl.HasValue
                    ? " EL " + comprobante.DevueltoEl.Value.ToString("dd/MM/yyyy HH:mm", CultureInfo.CurrentCulture)
                    : string.Empty;
                string folioDev = !string.IsNullOrWhiteSpace(comprobante.FolioDevolucion) ? " (" + comprobante.FolioDevolucion + ")" : string.Empty;
                Paragraph bannerDevuelto = new Paragraph(new Run("COBRO DEVUELTO" + folioDev + cuando))
                {
                    FontSize = 10,
                    FontWeight = FontWeights.Bold,
                    Foreground = new SolidColorBrush(Color.FromRgb(153, 27, 27)),
                    Background = new SolidColorBrush(Color.FromRgb(254, 226, 226)),
                    TextAlignment = TextAlignment.Center,
                    Padding = new Thickness(6, 4, 6, 4),
                    Margin = new Thickness(0, 0, 0, 10)
                };
                doc.Blocks.Add(bannerDevuelto);
            }
            else if (esReimpresion)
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

            // Bloques apilados etiqueta/valor en lugar de una tabla de dos columnas: en
            // FlowDocumentScrollViewer la tabla con columna fija + 1* llegó a repartir casi
            // todo el ancho a la etiqueta y dejar el valor en una franja de un carácter por
            // línea. Cada campo ocupa ahora el ancho completo de la columna, así que folio,
            // fecha y referencias largas usan el ancho disponible en la vista o en la impresión.
            Section campos = new Section
            {
                Margin = new Thickness(0, 4, 0, 10)
            };

            string socioTexto = comprobante.IdMiembro.HasValue
                ? string.Format(CultureInfo.CurrentCulture, "{0} (ID #{1})", comprobante.NombreSocio, comprobante.IdMiembro.Value)
                : comprobante.NombreSocio;

            AgregarCampo(campos, "Folio:", comprobante.Folio, resaltarValor: true);
            AgregarCampo(campos, "Fecha:", comprobante.Fecha.ToString("dd/MM/yyyy HH:mm", CultureInfo.CurrentCulture));
            AgregarCampo(campos, "Socio:", socioTexto);
            AgregarCampo(campos, "Concepto:", comprobante.Concepto);
            AgregarCampo(campos, "Vigencia:", comprobante.VigenciaVisible);
            AgregarCampo(campos, "Medio de pago:", comprobante.MedioPagoVisible, resaltarValor: true);
            if (comprobante.Periodos > 1)
            {
                AgregarCampo(campos, "Periodos pagados:", comprobante.Periodos.ToString(CultureInfo.CurrentCulture));
                if (comprobante.PrecioPorPeriodo.HasValue)
                {
                    AgregarCampo(campos, "Precio por periodo:", comprobante.PrecioPorPeriodo.Value.ToString("C", CultureInfo.CurrentCulture));
                }
            }

            AgregarCampo(campos, comprobante.Periodos > 1 ? "Total:" : "Monto:", comprobante.Monto.ToString("C", CultureInfo.CurrentCulture), resaltarValor: true);
            AgregarCampo(campos, "Operador:", comprobante.OperadorVisible);
            if (comprobante.Devuelto)
            {
                AgregarCampo(campos, "Devuelto por:", comprobante.DevueltoPor ?? "N/D");
                AgregarCampo(campos, "Motivo devolución:", string.IsNullOrWhiteSpace(comprobante.MotivoDevolucion) ? "Sin motivo" : comprobante.MotivoDevolucion);
            }
            AgregarCampo(
                campos,
                "Referencia:",
                string.IsNullOrWhiteSpace(comprobante.ReferenciaOperacion) ? "N/D" : comprobante.ReferenciaOperacion,
                valorChico: true);

            doc.Blocks.Add(campos);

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

        /// <summary>Muestra el diálogo de impresión y devuelve si se aceptó (seam de pruebas).</summary>
        internal static Func<PrintDialog, bool> ElegirImpresora { get; set; } = dialogo => dialogo.ShowDialog() == true;

        /// <summary>Envía el comprobante a la impresora elegida (seam de pruebas).</summary>
        internal static Action<PrintDialog, ComprobanteInterno, bool> Enviar { get; set; } = EnviarAImpresora;

        /// <summary>Única vía de impresión de comprobantes: la usan el cobro, la ventana del comprobante y la reimpresión del historial.</summary>
        public static bool Imprimir(ComprobanteInterno comprobante, bool esReimpresion = false)
        {
            if (comprobante == null)
            {
                throw new ArgumentNullException(nameof(comprobante));
            }

            long sesion = SesionOperador.Generacion;
            PrintDialog printDialog = new PrintDialog();
            if (!ElegirImpresora(printDialog))
            {
                return false;
            }

            // El diálogo es del sistema y sigue abierto tras un bloqueo: aceptarlo solo vale en la sesión que pidió imprimir (#125). A quien
            // entró después no se le dice nada: no es su operación.
            if (!SesionOperador.EstaAutenticado || SesionOperador.Generacion != sesion)
            {
                return false;
            }

            Enviar(printDialog, comprobante, esReimpresion);
            return true;
        }

        private static void EnviarAImpresora(PrintDialog printDialog, ComprobanteInterno comprobante, bool esReimpresion)
        {
            FlowDocument docImpresion = ConstruirFlowDocument(
                comprobante,
                esReimpresion,
                printDialog.PrintableAreaWidth);

            IDocumentPaginatorSource paginador = docImpresion;
            printDialog.PrintDocument(
                paginador.DocumentPaginator,
                "Comprobante " + comprobante.Folio);
        }

        private static void AgregarCampo(
            Section campos,
            string etiqueta,
            string valor,
            bool resaltarValor = false,
            bool valorChico = false)
        {
            Paragraph campo = new Paragraph
            {
                Margin = new Thickness(0),
                Padding = new Thickness(0, 4, 0, 5),
                BorderBrush = new SolidColorBrush(Color.FromRgb(229, 231, 235)),
                BorderThickness = new Thickness(0, 0, 0, 1),
                KeepTogether = true
            };

            campo.Inlines.Add(new Run(etiqueta)
            {
                FontSize = 10.5,
                FontWeight = FontWeights.SemiBold,
                Foreground = new SolidColorBrush(Color.FromRgb(55, 65, 81))
            });
            campo.Inlines.Add(new LineBreak());
            // Un Run dentro de un Paragraph usa el ancho completo de la columna y, si un
            // token no cabe (p. ej. una referencia sin espacios), WPF lo parte por carácter.
            campo.Inlines.Add(new Run(valor ?? string.Empty)
            {
                FontWeight = resaltarValor ? FontWeights.Bold : FontWeights.Normal,
                FontSize = valorChico ? 10 : (resaltarValor ? 13 : 12),
                Foreground = Brushes.Black
            });

            campos.Blocks.Add(campo);
        }
    }
}
