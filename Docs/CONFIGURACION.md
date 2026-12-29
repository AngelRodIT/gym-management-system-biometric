# Configuración: limpieza de socios, exportación, usuarios y auditoría

El botón **Configuración**, al pie del menú lateral, solo aparece para administración. Reúne la limpieza de socios vencidos, la exportación por trimestre, los usuarios y la auditoría.

Requiere la migración [013_configuracion_limpieza.sql](../database/migrations/013_configuracion_limpieza.sql), que se aplica después de la 012. Es idempotente y no modifica socios, pagos ni visitas:

```powershell
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -C -i "database/migrations/013_configuracion_limpieza.sql"
```

*(Use `-C` solo en instancia local con ODBC Driver 18 y certificado autofirmado; ver [OPERATIONS.md](OPERATIONS.md), sección 2.1).*

## 1. Limpieza de socios vencidos

**Nunca borra sola.** Propone a quienes vencieron hace más del plazo elegido, de 3 a 12 meses (12 si nunca se cambió). Si hay alguien por revisar, el menú muestra cuántos: «Configuración (3)».

1. **Revisar lista** muestra a cada socio, cuándo venció y su último pago. Se quita la marca a quien se quiera conservar.
2. Al confirmar, el sistema hace un respaldo completo. **Si el respaldo falla, no se borra a nadie.**
3. Borra a los marcados que sigan cumpliendo la regla y **no hayan cambiado desde antes del respaldo**. El resultado indica a cuántos se conservó y por qué.

**Solo se hace una limpieza a la vez en la base.** Se reserva antes del respaldo: si otro puesto ya tiene una en curso, el segundo recibe enseguida el aviso «Otro puesto está haciendo una limpieza de socios», sin respaldar ni borrar. «Eliminar» en Miembros no espera a esa reserva y sigue disponible durante el respaldo.

La reserva es un bloqueo de aplicación de SQL Server (`sp_getapplock`) en la misma conexión que borra. No necesita migración ni permisos nuevos y se libera al terminar, también si hay un error. Si el programa se cierra o se cae la conexión, SQL Server la libera y revierte el borrado que no se haya confirmado; tras un corte de luz o de red puede tardar alrededor de un minuto en detectarlo. Si se pierde antes de borrar, esa limpieza se cancela y no borra a nadie.

Si la limpieza o «Eliminar» se interbloquea con otra operación, algo posible al limpiar a miles de socios, SQL Server cancela una de las dos. Si le toca a la limpieza o a «Eliminar», se revierte completa y avisa: «Hay otra operación en curso… Inténtalo de nuevo en un momento». No se reintenta sola.

Al borrar se comprueba todo otra vez, con los socios y el plazo bloqueados:

- **Renovó en otro puesto:** se conserva. Si hay un cobro en curso, la limpieza espera a que termine.
- **Cambiaron sus datos, su huella, sus pagos o sus entradas durante el respaldo:** se conserva, porque el respaldo podría tener otra versión. También si un dato cambió y volvió a su valor: se detecta por la auditoría de la aplicación. No se detecta si se hizo directamente en SQL Server.
- **Tiene un cobro sin resolver:** se conserva (ver la tabla).
- **Otro administrador cambió el plazo** después de mostrarse la lista: no se borra a nadie. Hay que abrir la lista otra vez.

| Qué | Resultado |
| :--- | :--- |
| Datos del socio y su huella | Se borran. Para volver, hay que darlo de alta otra vez |
| Pagos y entradas | Se conservan con el nombre, sin número de miembro |
| Socio sin membresía | No entra: nunca venció |
| Socio con pagos o excepciones de acceso antiguos sin nombre guardado | Aparece, pero no se puede marcar: esos registros quedarían sin titular |
| Socio con un cobro iniciado y sin resolver | Aparece como «Cobro sin resolver» y no se puede marcar: si se borrara, ese cobro ya no podría completarse |

Un cobro cuenta como **sin resolver** si se inició hace 30 días o menos y no terminó en pago ni en anulación. Se resuelve en la ventana de cobro del puesto que lo inició, con «Verificar estado del cobro» o «Anular cobro pendiente». Ese puesto solo lo recuerda mientras el programa sigue abierto, así que esos botones pueden no aparecer o estar deshabilitados; en ese caso, entre los 5 minutos y las 12 horas se puede anular desde cualquier puesto, porque al abrir el cobro del socio sale un aviso con el intento; después hay que esperar. (Mientras se verifica un cobro también se deshabilitan: basta con que termine.) Pasados 30 días se considera abandonado y deja de impedir el borrado.

**«Eliminar» en Miembros** aplica las dos últimas filas de la tabla a cualquier socio, vencido o no: si tiene un cobro sin resolver o registros sin nombre guardado, no lo borra y explica el motivo. Lo comprueba con el socio bloqueado, así que si hay un cobro en curso espera a que termine. En el último paso del borrado, aquí o en la limpieza, las excepciones de acceso nuevas de cualquier socio esperan un momento. No hace un respaldo previo: eso es propio de la limpieza.

Las excepciones de acceso registradas solo con el ID del socio guardan ahora también su nombre.

El respaldo queda en la carpeta de respaldos de la instancia SQL como `<base>_antes_limpieza_<fecha>.bak`. **Contiene los datos y las huellas borradas**: aplíquele la misma custodia y retención que a los demás ([OPERATIONS.md](OPERATIONS.md), sección 1.5). La aplicación no borra estos archivos.

Cada socio borrado deja un evento `SOCIO_ELIMINAR` y cada limpieza un resumen `SOCIO_LIMPIEZA`. El cambio de plazo queda como `CONFIGURACION_EDITAR`.

## 2. Exportar por trimestre

Guarda tres archivos CSV en la carpeta elegida:

| Archivo | Contenido |
| :--- | :--- |
| `Pagos_por_miembro_AAAA-Tn.csv` | Número, miembro, plan, fecha, monto, medio de pago y folio |
| `Resumen_por_miembro_AAAA-Tn.csv` | Número, miembro, cantidad de pagos, total y último pago |
| `Visitas_AAAA-Tn.csv` | Fecha, nombre y precio |

- No incluyen teléfono, dirección, edad ni huella. Sí llevan nombres: guárdelos en un lugar seguro.
- Un socio borrado aparece sin número. En el resumen, dos socios borrados con el mismo nombre se suman en una fila; el detalle los distingue por fecha.
- Usan UTF-8, coma como separador y punto decimal.
- Si ya existen los archivos de ese trimestre, se reemplazan los tres o ninguno. Si uno está abierto en Excel, los tres anteriores quedan como estaban.
- Si falla la publicación, se devuelven los anteriores y se comprueba la carpeta. Si alguno no volvió, el aviso dice qué quedó y cómo se llama la versión previa, que termina en `.anterior`. Si la red está cortada y no se puede comprobar, lo dice y enumera los archivos que hay que revisar.
- Dos puestos no pueden exportar a la vez en la misma carpeta: el segundo recibe un aviso y debe esperar.

Cada exportación deja dos eventos en la auditoría, a nombre de quien la inició. El detalle de ambos lleva el mismo `Exportacion=…`:

| Evento | Cuándo se registra |
| :--- | :--- |
| `EXPORTAR_CSV_AUTORIZAR` | Antes de publicar. Si no se puede confirmar, no se guarda ningún archivo definitivo. `EXITOSO` se refiere a la autorización, no a los archivos |
| `EXPORTAR_CSV` | Al terminar. `EXITOSO`: se publicaron los tres. `ERROR`: el detalle dice si la carpeta quedó como estaba (solo si se comprobó) o qué archivos revisar |

- **Una autorización sin resultado** significa que el programa se cerró o perdió la conexión con SQL Server antes de anotarlo; no indica si se publicó. Revise la carpeta: si quedó algún archivo `.anterior`, es la versión previa, y los `.tmp` se pueden borrar. Repetir la exportación genera los tres de nuevo. Si al terminar se pierde la conexión, el aviso solo dice que no se pudo confirmar el registro: el resultado puede constar o no.
- **Si la sesión se cierra, cambia o se revoca antes de la autorización**, no se publica nada. Después ya no detiene la publicación autorizada: dura lo que tarda en renombrar los archivos, y evitarlo obligaría a bloquear la sesión en SQL Server mientras responde la carpeta.

## 3. Miembros abre en «Activos»

Los demás filtros siguen a un clic. Si la búsqueda coincide con alguien fuera del filtro, la vista lo avisa y ofrece «Ver todos», para no dar de alta dos veces a un socio vencido.

## 4. Permisos y pruebas

`ConfigurarSistema`, `ExportarDatos` y `EliminarSocio`: solo administración. Los dos procedimientos de la 013 comprueban además en el servidor el token de la sesión y el rol.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/test-configuracion.ps1 -SqlServerInstance "(localdb)\MSSQLLocalDB" -RequireSql
```

Necesita la solución compilada en Release. Usa bases y un login temporales, y los elimina al terminar. Si la instancia no tiene carpeta de respaldos (LocalDB), usa una temporal solo en la base de prueba; el respaldo y su restauración son reales.
