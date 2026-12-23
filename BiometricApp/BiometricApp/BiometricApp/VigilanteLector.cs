using System;

namespace BiometricApp
{
    /// <summary>
    /// Devuelve la recepción a la verificación cuando el lector deja de leer: detenido tras un alta, sin captura activa o cerrado
    /// porque se desconectó o no se pudo reabrir. Reintenta con retroceso (2, 4, 8... hasta 30 tics de un segundo).
    /// </summary>
    public sealed class VigilanteLector
    {
        // Un hueco breve entre capturas es normal; a partir de este número de tics se considera que el lector no está capturando.
        private const int TicsSinCapturaTolerados = 2;
        private const int EsperaMaxima = 30;

        private readonly Action _alRecuperar;
        private int _ticsSinCaptura;
        private int _espera = 2;
        private int _ticsHastaReintento;
        private volatile bool _detenido = false;

        /// <param name="alRecuperar">Se invoca, fuera del hilo de la interfaz, al volver a abrir un lector que se había cerrado.</param>
        public VigilanteLector(Action alRecuperar = null)
        {
            _alRecuperar = alRecuperar;
        }

        /// <summary>El lector está verificando pero lleva varios tics sin captura activa.</summary>
        public bool SinCaptura => _ticsSinCaptura >= TicsSinCapturaTolerados;

        public void Reiniciar()
        {
            _ticsSinCaptura = 0;
            _espera = 2;
            _ticsHastaReintento = 0;
        }

        /// <summary>La recepción se cierra: no se vuelve a intentar.</summary>
        public void Detener()
        {
            _detenido = true;
        }

        /// <summary>Un tic del reloj de la recepción. No toca el lector mientras lo tenga una ventana de alta o de huella.</summary>
        public void Tic(bool permitido)
        {
            FingerprintManager lector = FingerprintManager.Instance;
            bool abierto = lector.IsOpen;
            bool verificacion = abierto && lector.ModoActual == FingerprintManager.Modo.Verificacion;
            _ticsSinCaptura = verificacion && !lector.EstaCapturando ? _ticsSinCaptura + 1 : 0;

            // Un lector que nunca se abrió en este puesto no se busca solo: puede no haberlo.
            bool parado = permitido && !_detenido && !lector.Reservado
                && (abierto
                    ? lector.ModoActual == FingerprintManager.Modo.Ninguno || SinCaptura
                    : lector.SeHabiaAbierto);
            if (!parado)
            {
                _espera = 2;
                _ticsHastaReintento = 0;
                return;
            }

            _ticsHastaReintento++;
            if (_ticsHastaReintento < _espera) return;

            _ticsHastaReintento = 0;
            _espera = Math.Min(_espera * 2, EsperaMaxima);
            if (abierto) lector.IniciarVerificacion();
            else Reabrir(lector);
        }

        // No avisa en cada fallo, porque un error del lector borra la decisión de la vista de acceso y aquí nadie lo ha tocado; el fallo
        // original ya se mostró. Si mientras se abre empieza un alta o se cierra la recepción, el turno cambia y no se verifica.
        private void Reabrir(FingerprintManager lector)
        {
            int turno = lector.Turno;
            lector.AbrirAsync().ContinueWith(apertura =>
            {
                if (apertura.Result == null && lector.IniciarVerificacion(turno)) _alRecuperar?.Invoke();
            });
        }
    }
}
