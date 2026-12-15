# Plantilla de entorno: terminal cliente contra un servidor SQL en la red local.
# La cadena con autenticacion SQL (usuario y contrasena) se edita a mano en app\Sistema_Gimnasio.exe.config
# y app\BiometricApp.exe.config tras la primera instalacion (se recomienda cifrar connectionStrings con
# aspnet_regiis -pef); Install-Gym.ps1 la conserva intacta (incluida la seccion cifrada) en cada actualizacion
# y reversion. NUNCA guarde la contrasena en esta plantilla.
# En modo red, BackupDirectory DEBE ser una ruta UNC compartida accesible (lectura/escritura) tanto por la
# cuenta del servicio SQL Server como por el administrador que ejecuta Install-Gym.ps1 desde este puesto,
# con ACL NTFS y permisos de recurso compartido restringidos (vea Docs\DEPLOYMENT.md seccion 10.3 y 10.5).
@{
    InstallRoot             = 'C:\Program Files\SistemaGimnasio'
    # Servidor SQL central (nombre o IP y puerto).
    ServerInstance          = 'SERVIDOR-GYM\SQLEXPRESS01'
    # Ruta UNC compartida visible con la misma ruta por el servicio SQL Server y por este puesto.
    BackupDirectory         = '\\SERVIDOR-GYM\RespaldosGym$'
    # Cuentas de servicio autorizadas en la ACL del recurso compartido (separadas por ';', ej. cuenta de servicio SQL de dominio o cuenta del equipo servidor).
    BackupAllowedPrincipals = ''
    # Login SQL dedicado ya creado en master por el DBA (sin contrasena aqui).
    AppSqlUser              = 'GymAppRuntimeUser'
    VendorSdkPath           = ''
}
