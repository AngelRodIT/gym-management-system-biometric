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
                    new ServicioOperadores().CerrarSesion(porInactividad: false);
                }
            }
            catch
            {
                SesionOperador.Cerrar();
            }

            FingerprintManager.Instance.Dispose();
            base.OnExit(e);
        }
    }
}
