# Plantilla de entorno: ensayo aislado (SQL Server LocalDB) para validar paquete, actualizacion y reversion
# antes de tocar el puesto real. Es la configuracion que usa scripts\test-paquete.ps1 en la CI.
@{
    InstallRoot     = 'C:\EnsayoGym\instalacion'
    ServerInstance  = '(localdb)\MSSQLLocalDB'
    BackupDirectory = 'C:\EnsayoGym\respaldos'
    AppSqlUser      = ''
    VendorSdkPath   = ''
}
