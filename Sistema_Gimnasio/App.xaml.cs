using BiometricApp;
using Gym_System.Core;
using System;
using System.Windows;

namespace Sistema_Gimnasio
{
    /// <summary>
    /// Interaction logic for App.xaml
    /// </summary>
    public partial class App : Application
    {
        /// <summary>Temas visuales disponibles (diccionarios en Temas/).</summary>
        public enum TemaVisual
        {
            Clasico,
            Oscuro,
            Claro
        }

        /// <summary>Tema aplicado actualmente. El valor por defecto (Clasico) coincide con App.xaml.</summary>
        public static TemaVisual TemaActual { get; private set; }

        /// <summary>
        /// Cambia el tema en caliente reemplazando el diccionario de colores (Clasico.xaml / Oscuro.xaml / Claro.xaml).
        /// Los estilos usan DynamicResource, así que toda la interfaz se recolorea sin reabrir ventanas.
        /// </summary>
        public static void AplicarTema(TemaVisual tema)
        {
            if (Current == null)
            {
                return;
            }

            ResourceDictionary nuevo = new ResourceDictionary
            {
                Source = new Uri("Temas/" + tema.ToString() + ".xaml", UriKind.Relative)
            };

            var fusionados = Current.Resources.MergedDictionaries;
            for (int i = 0; i < fusionados.Count; i++)
            {
                string origen = fusionados[i].Source == null ? string.Empty : fusionados[i].Source.OriginalString;
                if (origen.EndsWith("Temas/Clasico.xaml", StringComparison.OrdinalIgnoreCase)
                    || origen.EndsWith("Temas/Oscuro.xaml", StringComparison.OrdinalIgnoreCase)
                    || origen.EndsWith("Temas/Claro.xaml", StringComparison.OrdinalIgnoreCase))
                {
                    fusionados[i] = nuevo;
                    TemaActual = tema;
                    return;
                }
            }

            fusionados.Insert(0, nuevo);
            TemaActual = tema;
        }

        protected override void OnStartup(StartupEventArgs e)
        {
            base.OnStartup(e);
            NotificadorCambioMiembro.OnMiembroModificado = BiometricCache.Invalidar;
            BiometricCache.ValidadorCadenaConexion = ValidadorConexionSql.ExigirCifradoSiEsRed;
            ServicioOperadores.ReintentarRevocacionesPendientesSeguro();

            LoginWindow login = new LoginWindow();
            bool? autenticado = login.ShowDialog();

            if (autenticado != true || !SesionOperador.EstaAutenticado)
            {
                Shutdown(0);
                return;
            }

            MainWindow mainWindow = new MainWindow();
            MainWindow = mainWindow;
            ShutdownMode = ShutdownMode.OnMainWindowClose;
            mainWindow.Show();
        }

        protected override void OnExit(ExitEventArgs e)
        {
            try
            {
                if (SesionOperador.EstaAutenticado)
                {
                    new ServicioOperadores().CerrarSesionSinEsperar(porInactividad: false);
                }
            }
            catch
            {
                SesionOperador.Cerrar();
            }

            // También los de un bloqueo anterior, si se sale desde el inicio de sesión. Con SQL caído no se espera más (#125).
            ServicioOperadores.EsperarCierresEnCurso(TimeSpan.FromSeconds(5));

            FingerprintManager.Instance.Dispose();
            base.OnExit(e);
        }
    }
}
