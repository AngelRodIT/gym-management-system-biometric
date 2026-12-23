using BiometricApp;
using Gym_System.Core;
using System;
using System.Windows.Threading;
using static BiometricApp.UCVerifyFingerprint;

namespace Sistema_Gimnasio.Seguridad
{
    /// <summary>
    /// Despachador de eventos del verificador biométrico hacia la UI de <see cref="SistemaAcceso"/>.
    /// Incrementa de forma atómica el número de solicitud en el hilo de captura ANTES de encolar en el
    /// <see cref="Dispatcher"/>, de modo que una captura descartada o una nueva lectura invalida de inmediato
    /// cualquier resultado previo ya encolado en la cola FIFO del Dispatcher.
    /// </summary>
    internal sealed class DespachadorLecturasAcceso
    {
        private readonly CoordinadorSolicitudesAcceso _coordinadorSolicitudes;
        private readonly Func<Dispatcher> _obtenerDispatcher;
        private readonly Func<bool> _estaCargada;
        private readonly Action<long, long, int> _alVerificarHuella;
        private readonly Action<long, ResultadoAcceso> _alPublicarDecision;

        public DespachadorLecturasAcceso(
            CoordinadorSolicitudesAcceso coordinadorSolicitudes,
            Func<Dispatcher> obtenerDispatcher,
            Func<bool> estaCargada,
            Action<long, long, int> alVerificarHuella,
            Action<long, ResultadoAcceso> alPublicarDecision)
        {
            if (coordinadorSolicitudes == null)
            {
                throw new ArgumentNullException(nameof(coordinadorSolicitudes));
            }

            if (obtenerDispatcher == null)
            {
                throw new ArgumentNullException(nameof(obtenerDispatcher));
            }

            if (estaCargada == null)
            {
                throw new ArgumentNullException(nameof(estaCargada));
            }

            if (alVerificarHuella == null)
            {
                throw new ArgumentNullException(nameof(alVerificarHuella));
            }

            if (alPublicarDecision == null)
            {
                throw new ArgumentNullException(nameof(alPublicarDecision));
            }

            _coordinadorSolicitudes = coordinadorSolicitudes;
            _obtenerDispatcher = obtenerDispatcher;
            _estaCargada = estaCargada;
            _alVerificarHuella = alVerificarHuella;
            _alPublicarDecision = alPublicarDecision;
        }

        public void Verificador_HuellaVerificada(object sender, HuellaVerificadaEventArgs e)
        {
            // Incremento atómico (Interlocked) en el hilo de captura ANTES de encolar en Dispatcher:
            // cualquier resultado ya encolado de una persona anterior queda invalidado de inmediato.
            long solicitud = _coordinadorSolicitudes.Iniciar();
            Dispatcher dispatcher = _obtenerDispatcher();
            if (dispatcher == null || dispatcher.HasShutdownStarted) return;

            long idMiembro = e.IdMiembro;
            int turno = e.Turno;
            dispatcher.BeginInvoke((Action)(() =>
            {
                if (!_estaCargada()) return;
                _coordinadorSolicitudes.PublicarSiVigente(solicitud, () => _alVerificarHuella(solicitud, idMiembro, turno));
            }));
        }

        public void Verificador_IdentificacionNoDisponible(object sender, string detalle)
        {
            // Incremento atómico (Interlocked) en el hilo de captura ANTES de encolar en Dispatcher.
            long solicitud = _coordinadorSolicitudes.Iniciar();
            Dispatcher dispatcher = _obtenerDispatcher();
            if (dispatcher == null || dispatcher.HasShutdownStarted) return;

            dispatcher.BeginInvoke((Action)(() =>
            {
                if (!_estaCargada()) return;
                _coordinadorSolicitudes.PublicarSiVigente(solicitud, () =>
                    _alPublicarDecision(
                        solicitud,
                        ResultadoAcceso.NoDisponible(null, OrigenAsistencia.Huella, new InvalidOperationException(detalle ?? "Base de datos no disponible"))));
            }));
        }

        public void Verificador_LecturaNoIdentificada(object sender, string motivo)
        {
            // Incremento atómico (Interlocked) en el hilo de captura ANTES de encolar nada en Dispatcher:
            // un resultado de otra persona ya encolado en la UI se descarta al ejecutarse antes que esta invalidación.
            long solicitud = _coordinadorSolicitudes.Iniciar();
            Dispatcher dispatcher = _obtenerDispatcher();
            if (dispatcher == null || dispatcher.HasShutdownStarted) return;

            dispatcher.BeginInvoke((Action)(() =>
            {
                if (!_estaCargada()) return;
                _coordinadorSolicitudes.PublicarSiVigente(solicitud, () =>
                    _alPublicarDecision(
                        solicitud,
                        new ResultadoAcceso { Decision = DecisionAcceso.CrearNoIdentificado(motivo), Origen = OrigenAsistencia.Huella }));
            }));
        }
    }
}
