using System;
using System.Globalization;
using System.Windows.Data;

namespace Sistema_Gimnasio
{
    /// <summary>
    /// Muestra un texto en mayúsculas (WPF no tiene TextTransform). Se usa en los encabezados de tabla
    /// y en las etiquetas pequeñas del tema; no modifica el dato original.
    /// </summary>
    public sealed class ConvertidorMayusculas : IValueConverter
    {
        public object Convert(object value, Type targetType, object parameter, CultureInfo culture)
        {
            string texto = value as string;
            return texto == null ? value : texto.ToUpper(culture ?? CultureInfo.CurrentCulture);
        }

        public object ConvertBack(object value, Type targetType, object parameter, CultureInfo culture)
        {
            throw new NotSupportedException();
        }
    }
}
