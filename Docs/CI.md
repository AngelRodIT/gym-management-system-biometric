# Integración Continua (CI) en Windows — Sistema Gimnasio

> [!NOTE]
> Este documento describe cómo funciona la verificación automatizada en GitHub Actions para cada Pull Request y cada push a `main`, cómo reproducirla localmente en Windows y qué comprobaciones permanecen fuera del runner.

---

## 1. Workflow de GitHub Actions

El workflow está definido en [.github/workflows/ci.yml](../.github/workflows/ci.yml) y se ejecuta en `windows-latest` ante:

- Cada `pull_request` hacia `main`.
- Cada `push` sobre `main`.
- Invocación manual mediante `workflow_dispatch`.

Consta de dos trabajos independientes que devuelven estado visible en cada PR:

| Check en GitHub | Alcance |
| :--- | :--- |
| **`Build Release (Windows)`** | Checkout limpio, restauración de paquetes NuGet (`packages.config`) con MSBuild, compilación de [Sistema_Gimnasio.sln](../Sistema_Gimnasio.sln) en `Release` (`Any CPU`), verificación de los binarios generados (`Gym_System.Core.dll`, `BiometricApp.exe`, `Sistema_Gimnasio.exe`), generación del paquete versionado con [scripts/Build-Package.ps1](../scripts/Build-Package.ps1) (publicado como artefacto de la ejecución) y ensayo de instalación, actualización y reversión con [scripts/test-paquete.ps1](../scripts/test-paquete.ps1) en una instancia LocalDB efímera de nombre único (`-RequireSql`, ver [DEPLOYMENT.md](DEPLOYMENT.md), sección 10). También abre la aplicación compilada con [scripts/test-miembros-ficha.ps1](../scripts/test-miembros-ficha.ps1) para probar la ficha superpuesta de Miembros y el registro de huella con captura sintética; publica las imágenes en el artefacto `ficha-miembros-capturas`. Con [scripts/test-configuracion.ps1](../scripts/test-configuracion.ps1) prueba en `(localdb)\MSSQLLocalDB` la limpieza de socios y la exportación trimestral: actualización de una base en la 012, respaldo real restaurado en otra base, cambios y cobros concurrentes, y reemplazo completo de los tres CSV ([CONFIGURACION.md](CONFIGURACION.md)). Con [scripts/test-ventas.ps1](../scripts/test-ventas.ps1) prueba las ventas de productos ([VENTAS.md](VENTAS.md)) sobre una base que llega a la 015 real: permisos (también saltándose Core), total y folio, precios históricos, precio cambiado durante la venta, reintento sin duplicar, productos retirados, cancelación (resta el día en que se hace), que Inicio y Pagos cuadren con la suma directa en SQL y que membresías y visitas den lo mismo que antes. Con [scripts/test-devoluciones.ps1](../scripts/test-devoluciones.ps1) prueba las devoluciones de membresías y ventas (migración 020) con `rl_GymAppRuntime`: permisos, plazo de 7 días, restauración de la vigencia, reintento sin duplicar, doble devolución simultánea, cuadre de ingresos y exportación trimestral, y la ventana de Devoluciones. Con [scripts/test-migraciones.ps1](../scripts/test-migraciones.ps1) comprueba el aviso de migraciones pendientes al iniciar sesión: aplica las migraciones de una en una y exige que la aplicación nombre exactamente las que faltan, como administrador y con `rl_GymAppRuntime`; falla si una migración de `database/migrations` no está en `ComprobacionMigraciones.cs`. También comprueba [scripts/Reparar-ProcedimientosSesion.sql](../scripts/Reparar-ProcedimientosSesion.sql) (y que su copia coincida con la de las migraciones) y que dos revocaciones de sesiones simultáneas no se interbloqueen. LocalDB no define carpeta de respaldos: ambas pruebas le dan una temporal solo en su base. Al final recorre las demás vistas (Inicio, Pagos, Membresías, Visitas, acceso, cobro y ventanas auxiliares) con datos ficticios, prueba la carga lenta y los fallos de Inicio, el recorrido con teclado y el espacio de un puesto de 1366×768 a escala 100 % y 125 %, y publica sus capturas en `diseno-clasico-capturas`. |
| **`Verificación y Pruebas (Windows)`** | Ejecución en Windows PowerShell 5.1 (.NET Framework 4.8) de [scripts/verify-reproducibility.ps1](../scripts/verify-reproducibility.ps1), [scripts/test-phase2.ps1](../scripts/test-phase2.ps1), [scripts/test-phase3.ps1](../scripts/test-phase3.ps1), [scripts/test-phase4.ps1](../scripts/test-phase4.ps1), [scripts/test-socios.ps1](../scripts/test-socios.ps1), [scripts/test-carga-inicial.ps1](../scripts/test-carga-inicial.ps1), [scripts/test-retiro-planes.ps1](../scripts/test-retiro-planes.ps1), [scripts/test-visitas.ps1](../scripts/test-visitas.ps1), [scripts/test-ingresos-reportes.ps1](../scripts/test-ingresos-reportes.ps1), [scripts/test-operadores-auditoria.ps1](../scripts/test-operadores-auditoria.ps1), [scripts/test-backup.ps1](../scripts/test-backup.ps1), [scripts/test-cobro-idempotente.ps1](../scripts/test-cobro-idempotente.ps1), [scripts/test-vencimientos.ps1](../scripts/test-vencimientos.ps1), [scripts/test-asistencia.ps1](../scripts/test-asistencia.ps1), [scripts/test-comprobantes.ps1](../scripts/test-comprobantes.ps1) (los cuatro últimos, `test-socios.ps1`, `test-visitas.ps1` y `test-operadores-auditoria.ps1` incluyen fase SQL Server en vivo obligatoria contra `(localdb)\MSSQLLocalDB`), [scripts/test-backup-drill-guard.ps1](../scripts/test-backup-drill-guard.ps1) (el simulacro aborta sin tocar nada si el equipo ya tiene respaldo configurado) y [scripts/test-backup-drill.ps1](../scripts/test-backup-drill.ps1) (simulacro medido con `-RequireLive`: respaldo real, restauración en otra instancia LocalDB, RTO/RPO, tarea programada con fallo forzado y ACL restringida; evidencia publicada como artefacto `backup-drill-results` y en el *Job Summary*), más el registro explícito en el *Job Summary* de las pruebas excluidas del runner. |

Ambos trabajos corren en paralelo; el trabajo de scripts se ejecuta sobre un checkout limpio (sin directorio `packages/`) para mantener determinista la auditoría dinámica de enlaces Markdown de Fase 4.

---

## 2. Reproducción local en Windows

Desde la raíz del repositorio en una terminal de Windows con Visual Studio / Build Tools instalado (con carga de trabajo de escritorio .NET y .NET Framework 4.8):

```powershell
# 1. Scripts de reproducibilidad y pruebas automatizadas (Windows PowerShell 5.1)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/verify-reproducibility.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/test-phase2.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/test-phase3.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/test-phase4.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/test-socios.ps1 -SqlServerInstance "(localdb)\MSSQLLocalDB" -RequireSql
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/test-carga-inicial.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/test-retiro-planes.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/test-visitas.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/test-ingresos-reportes.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/test-operadores-auditoria.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/test-backup.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/test-cobro-idempotente.ps1
# (Con SQL Server LocalDB o instancia SQL aislada:)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/test-visitas.ps1 -SqlServerInstance "(localdb)\MSSQLLocalDB" -RequireSql
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/test-cobro-idempotente.ps1 -SqlServerInstance "(localdb)\MSSQLLocalDB" -RequireSql
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/test-vencimientos.ps1 -SqlServerInstance "(localdb)\MSSQLLocalDB" -RequireSql
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/test-asistencia.ps1 -SqlServerInstance "(localdb)\MSSQLLocalDB" -RequireSql
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/test-comprobantes.ps1 -SqlServerInstance "(localdb)\MSSQLLocalDB" -RequireSql
# (Simulacro de respaldo/restauración: ambos exigen PowerShell como Administrador; el simulacro aborta con código 3 si el equipo ya tiene respaldo configurado. Con -RequireLive exige además sqlcmd y SqlLocalDB:)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/test-backup-drill-guard.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/test-backup-drill.ps1 -RequireLive
# (Tras compilar Release: paquete versionado y ensayo de instalación/actualización/reversión en instancia LocalDB efímera)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/Build-Package.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/test-paquete.ps1 -RequireSql
# (Tras compilar Release: limpieza de socios y exportación trimestral)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/test-configuracion.ps1 -SqlServerInstance "(localdb)\MSSQLLocalDB" -RequireSql
# (Tras compilar Release: ventas de productos, migraciones 016 y 017; sin -SqlServerInstance solo comprueba la paridad y los permisos)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/test-ventas.ps1 -SqlServerInstance "(localdb)\MSSQLLocalDB" -RequireSql
# (Tras compilar Release: devoluciones de membresías y ventas, migración 020; sin -SqlServerInstance solo comprueba la paridad y los permisos)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/test-devoluciones.ps1 -SqlServerInstance "(localdb)\MSSQLLocalDB" -RequireSql
# (Tras compilar Release: aviso de migraciones pendientes; sin -SqlServerInstance solo comprueba que no falte ninguna en la aplicación)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/test-migraciones.ps1 -SqlServerInstance "(localdb)\MSSQLLocalDB" -RequireSql

# 2. Restauración de NuGet y compilación Release (desde Developer PowerShell)
msbuild Sistema_Gimnasio.sln /t:restore /p:RestorePackagesConfig=true /nologo
msbuild Sistema_Gimnasio.sln /t:Build /p:Configuration=Release '/p:Platform=Any CPU' /m /nologo
```

Los scripts que compilan seams en memoria con Roslyn (`verify-reproducibility.ps1`, `test-phase2.ps1`, `test-phase3.ps1`, `test-socios.ps1`, `test-retiro-planes.ps1`, `test-visitas.ps1`, `test-ingresos-reportes.ps1`, `test-operadores-auditoria.ps1`, `test-cobro-idempotente.ps1`, `test-vencimientos.ps1`, `test-asistencia.ps1` y `test-comprobantes.ps1`) localizan `csc.exe` automáticamente vía `vswhere.exe` y rutas estándar de Visual Studio (Enterprise, Professional, Community y BuildTools). Si en un entorno personalizado se requiere fijar otra ruta, puede definirse la variable de entorno `ROSLYN_CSC_PATH`.

---

## 3. Comprobaciones fuera del runner de CI

El runner de GitHub Actions **no** sustituye la validación en una estación con SQL Server ni con hardware biométrico físico. Las siguientes pruebas quedan explícitamente marcadas como no ejecutables en CI y deben realizarse fuera del runner con datos sintéticos:

| Área | Qué NO ejecuta CI | Guía de validación manual |
| :--- | :--- | :--- |
| **SQL Server en vivo** | Aplicación de [database/SistemaGimnasio.sql](../database/SistemaGimnasio.sql) en una instancia real (`.\SQLEXPRESS01` o SQL aislado) y pruebas en vivo de transacciones (`RegistrarPago`, `ActualizarEstadosMasivo`, reportes). | [DEPLOYMENT.md](DEPLOYMENT.md) |
| **Respaldos y Restore Drill en el equipo del gimnasio** | Respaldo y restauración contra `.\SQLEXPRESS01` con su volumen de datos y disco reales, permisos de `NT SERVICE\MSSQL$SQLEXPRESS01`, envío SMTP real y aprobación formal de RTO/RPO por el responsable. En CI sí se ejecutan con datos sintéticos el respaldo real, la restauración en otra instancia LocalDB, la medición RTO/RPO, la tarea programada con fallo forzado y la ACL restringida ([scripts/test-backup-drill.ps1](../scripts/test-backup-drill.ps1)), además de los guardrails con `sqlcmd` simulado ([scripts/test-backup.ps1](../scripts/test-backup.ps1)). | [OPERATIONS.md](OPERATIONS.md) |
| **Lector biométrico físico y RTE** | Captura óptica real con DigitalPersona U.are.U 4500 (`VID_05BA&PID_000A`), drivers propietarios DigitalPersona RTE, enrolamiento de 4 tomas y desconexión física USB (`DP_DEVICE_FAILURE`, `DP_INVALID_DEVICE`). En CI, Fase 3 valida únicamente seams y mocks en memoria. | [DEPLOYMENT.md](DEPLOYMENT.md), [TROUBLESHOOTING.md](TROUBLESHOOTING.md), [PHASE_CONTEXT.md](PHASE_CONTEXT.md) |

> [!IMPORTANT]
> Nunca incluya datos reales de socios, credenciales ni plantillas biométricas reales en el repositorio, en los logs de CI ni en issues o PRs públicos.

---

## 4. Protección de rama `main` (checks requeridos)

Una vez que ambos checks pasen en la rama de trabajo y en un PR de prueba, activar la regla de protección en GitHub (**Settings > Branches > Branch protection rules** para `main` o **Rulesets**) exigiendo los siguientes *Required status checks*:

- `Build Release (Windows)`
- `Verificación y Pruebas (Windows)`
