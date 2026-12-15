# Plantilla de entorno: puesto de recepcion todo en uno (SQL Server Express local).
# Uso: scripts\Install-Gym.ps1 -ConfigFile config\entorno-monopuesto.psd1
# NO agregue contrasenas ni secretos: Install-Gym.ps1 rechaza claves con pass/pwd/secret/token.
@{
    # Carpeta de instalacion (app\, app.anterior\, estado\, logs\).
    InstallRoot     = 'C:\Program Files\SistemaGimnasio'
    # Instancia SQL Server local; la cadena GymDbConnection usa autenticacion integrada de Windows.
    ServerInstance  = '.\SQLEXPRESS01'
    # Carpeta para el respaldo verificado previo a cada migracion; la cuenta del servicio SQL debe poder escribir en ella.
    BackupDirectory = 'D:\Respaldos\SistemaGimnasio'
    # Login ya existente al que se aplica el rol rl_GymAppRuntime (vacio = no se modifica).
    AppSqlUser      = ''
    # Carpeta del SDK DigitalPersona obtenido por el canal oficial (ver vendor-sdk\LEEME.txt).
    VendorSdkPath   = ''
}
