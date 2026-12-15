# Plantilla de entorno: terminal cliente contra un servidor SQL en la red local.
# La cadena con autenticacion SQL (usuario y contrasena) se edita a mano en app\Sistema_Gimnasio.exe.config
# y app\BiometricApp.exe.config tras la primera instalacion; Install-Gym.ps1 la conserva en cada actualizacion
# y reversion. NUNCA guarde la contrasena en esta plantilla.
@{
    InstallRoot     = 'C:\Program Files\SistemaGimnasio'
    # Servidor SQL central (nombre o IP y puerto).
    ServerInstance  = 'SERVIDOR-GYM\SQLEXPRESS01'
    # Ruta en el SERVIDOR SQL (la ejecuta el motor, no el cliente) para el respaldo previo a migracion.
    BackupDirectory = 'D:\Respaldos\SistemaGimnasio'
    # Login SQL dedicado ya creado en master por el DBA (sin contrasena aqui).
    AppSqlUser      = 'GymAppRuntimeUser'
    VendorSdkPath   = ''
}
