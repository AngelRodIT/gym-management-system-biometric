# Ventas de productos

Productos del propio gimnasio (bebidas, suplementos, accesorios…), aparte de las membresías y las visitas. Requiere las migraciones [016_ventas_productos.sql](../database/migrations/016_ventas_productos.sql) y [017_ventas_referencias_emitidas.sql](../database/migrations/017_ventas_referencias_emitidas.sql).

Decisiones del dueño para esta primera versión:

| # | Decisión |
| :--- | :--- |
| D1 | **No** se controlan existencias. |
| D2 | Solo un **administrador** cancela, y siempre la venta completa. El motivo es **opcional**. La venta cancelada se conserva. |
| D3 | La venta **no** se liga a un socio. |
| D4 | **Precio único**, sin descuentos. Cada tamaño o sabor con otro precio es otro producto. |
| — | Una cancelación **resta el día en que se hace**: los días ya reportados no cambian. |

## 1. Uso

**Ventas** en el menú lateral tiene tres apartados.

- **Vender** (recepción y administración):
  1. Busca o filtra por categoría.
  2. Pulsa **Agregar**, o haz doble clic o pulsa Enter sobre el producto.
  3. Ajusta las cantidades con **−** y **+**.
  4. Elige el medio de pago. Ninguno está preseleccionado.
  5. Pulsa **Revisar y cobrar**: el sistema muestra el resumen y pide confirmar.

  Al terminar se abre el comprobante interno, que se puede imprimir.
- **Historial** (recepción y administración): ventas de un periodo con su folio, productos, medio de pago, operador, total y estado.
  - **Ver / reimprimir comprobante** está disponible para recepción y administración.
  - **Cancelar venta** solo lo ve un administrador.
- **Catálogo** (solo administración): crear, renombrar, retirar y reactivar categorías y productos, y fijar su precio.
  - Una categoría con productos activos no se puede retirar.
  - Un producto retirado deja de venderse, pero sigue apareciendo en las ventas anteriores.

Si el precio de un producto cambia mientras se arma una venta, al cobrar el sistema **no cobra nada**. En ese caso:

1. Avisa qué cambió.
2. Pone los precios vigentes.
3. Pide confirmar de nuevo.

Lo mismo ocurre si alguien retira un producto que estaba en la venta.

### Si se corta la conexión al cobrar

La venta queda pendiente y no se puede capturar otra hasta resolverla. Sigue ahí al cambiar de sección, al bloquear la pantalla y cuando entra otro operador.

| Aviso | Qué hacer |
| :--- | :--- |
| **Resultado incierto: no cobres de nuevo** | Pulsa **Verificar estado de la venta**. Si ya estaba registrada, se abre su comprobante y no se cobra otra vez. |
| **La venta aún no está registrada** | El intento podría seguir en curso. Pulsa **Reintentar el cobro**, que usa la misma referencia y no cobra dos veces, o **Anular y volver a la captura** para cambiarla o descartarla. |
| **Venta registrada: no la cobres otra vez** | Está cobrada, pero no se pudo mostrar su comprobante. Pulsa **Abrir comprobante** o **Empezar otra venta**. |

**Anular y volver a la captura** invalida el intento en el servidor: aunque siguiera en curso, ya no puede registrarse. Si resulta que ya estaba registrado, no se anula nada y se muestra la venta. Si no se puede anular, por ejemplo sin conexión, la venta sigue pendiente.

### Si la aplicación se cierra al cobrar

Antes de cobrar, cada venta se **anuncia en el servidor** con su operador, hora, puesto y productos. No añade pasos ni avisos a una venta normal. Si la aplicación se cierra sin saber el resultado, el servidor conserva ese intento, aunque siga en curso, durante 12 horas.

| Intento sin resolver | Qué pasa |
| :--- | :--- |
| **De este puesto** | Al abrir **Ventas** aparece como **Resultado incierto**, con la hora y quién lo empezó. Hay que verificarlo, reintentarlo o anularlo antes de vender otra cosa, aunque lo empezara otro operador. |
| **De otro puesto, hace menos de 5 minutos** | Puede estar cobrándose ahora mismo: no impide vender aquí y el servidor no deja anularlo desde aquí. Solo si es la misma venta (mismos productos y cantidades) se avisa al confirmar: **No** no cobra nada; **Sí** cobra la de aquí como otra distinta. |
| **De otro puesto, hace 5 minutos o más** | Si se va a cobrar la misma venta, primero hay que verificarla o anularla. Otras ventas no se ven afectadas. |

- Tras anular un intento recuperado, los productos quedan en la captura, pero hay que elegir de nuevo el medio de pago.
- Si se anula una venta que el otro puesto tenía aún sin resolver, allí ya no se puede cobrar con esa referencia: nunca se registran las dos.
- A las 12 horas el intento deja de mostrarse y el servidor ya no lo registra.
- **El puesto es la instalación, no el nombre del equipo.** La aplicación guarda un identificador en `%LOCALAPPDATA%\SistemaGimnasio\puesto.txt`, así que cada cuenta de Windows es un puesto. Si se pierde, los intentos anteriores pasan a ser de otro puesto y se resuelven pasados los 5 minutos.
- Dos aplicaciones abiertas con la misma cuenta, o equipos clonados con ese archivo, cuentan como el mismo puesto. Si una anula la venta que la otra está cobrando, la otra avisa de que no se cobró: nunca se cobra dos veces.

**Con la confirmación abierta.** Si mientras se revisa la venta otra ventana u otro puesto empieza o cobra una igual, el servidor rechaza la que se confirma, sin cobrar nada, y se vuelve a preguntar con la otra a la vista. Dos ventas iguales seguidas en el mismo puesto se cobran sin aviso.

Si el intento ya se registró, el aviso es otro. Antes de cobrar también se consulta al servidor si hay una venta con **los mismos productos y cantidades** en las últimas 12 horas, sin contar las canceladas:

- Si la hay y esta aplicación no la conocía, se muestra con su folio, hora y operador. **No** no cobra nada; **Sí** cobra la nueva.
- Las ventas que se cobraron o reconocieron desde que se abrió la aplicación no vuelven a avisar: dos ventas iguales seguidas se cobran con normalidad.
- También avisa de las ventas iguales hechas en otro puesto.
- Si no se puede consultar o anunciar la venta, no se cobra.

### Si la base está ocupada

El servidor espera cada bloqueo **10 segundos** como máximo, menos que los 30 de la aplicación. Si se agotan, no deja la operación esperando y lo dice. Al cobrar, la venta queda como **resultado incierto**, nunca como no cobrada: verifícala antes de cobrar otra.

## 2. Reportes

- **Inicio** y **Pagos** suman las ventas de productos en sus totales. Leen una sola fuente, `dbo.vw_Ingresos`, que reúne lo siguiente:
  - membresías
  - visitas
  - ventas de productos
  - en negativo, las ventas canceladas, el día de la cancelación
- **Pagos** muestra **Productos** como un ingreso aparte: el neto del periodo, es decir, lo vendido menos lo cancelado en el periodo.
- El **ingreso esperado** no cambia: solo cuenta membresías.
- **Pagos recientes**, en Inicio, incluye las ventas y, en otra línea y en negativo, su cancelación.

## 3. Datos y seguridad

| Tabla | Contenido | La aplicación puede |
| :--- | :--- | :--- |
| `dbo.CategoriasProducto` | Nombre (único entre las activas) y si está activa | Leer |
| `dbo.Productos` | Categoría, nombre (único entre los activos), precio ≥ 0 y si está activo | Leer |
| `dbo.Ventas` | Folio `VTA-000001`, hora local del gimnasio y UTC, total, medio de pago, operador y referencia de operación (única) | Leer |
| `dbo.VentasDetalle` | Nombre, categoría y precio **del momento**, cantidad (1 a 999) e importe | Leer |
| `dbo.VentasCanceladas` | Venta (una sola vez), motivo opcional, hora y quién canceló | Leer |
| `dbo.VentasReferenciasAnuladas` | Referencia de un intento anulado (única), hora y quién lo anuló | Leer |
| `dbo.VentasReferenciasEmitidas` | Referencia anunciada antes de cobrar (única), hora UTC, operador, puesto (identificador y nombre del equipo), medio de pago y productos | Leer |

El rol `rl_GymAppRuntime` tiene `DENY INSERT, UPDATE, DELETE` en las siete tablas: las ventas, cancelaciones, anulaciones y emisiones solo se añaden y nadie las modifica. Toda escritura pasa por un procedimiento `WITH EXECUTE AS OWNER` que recibe el token de la sesión y lo valida con `dbo.usp_SesionOperador_ValidarEnTransaccion`.

| Procedimiento | Quién | Qué hace |
| :--- | :--- | :--- |
| `usp_CategoriaProducto_Guardar`, `usp_CategoriaProducto_CambiarEstado` | Administración | Alta, nombre, retiro y reactivación de categorías |
| `usp_Producto_Guardar`, `usp_Producto_CambiarEstado` | Administración | Alta, edición (nombre, categoría, precio), retiro y reactivación de productos |
| `usp_Venta_EmitirReferencia` | Recepción y administración | Anuncia la venta antes de cobrarla (ver abajo); repetirla con el mismo contenido no hace nada más |
| `usp_Venta_Registrar` | Recepción y administración | Registra la venta anunciada (ver abajo) |
| `usp_Venta_AnularReferencia` | Recepción y administración | Anula un intento de venta de resultado desconocido (ver abajo) |
| `usp_Venta_Cancelar` | Administración | Cancela la venta completa; repetirla no hace nada más |

`usp_Venta_EmitirReferencia` recibe la última emisión con los mismos productos y cantidades que existía cuando se consultó lo que vio el operador. Si después hay otra igual, sin anular, se rechaza con `50159`. Las ventas iguales se emiten de una en una (`sp_getapplock` por contenido); las distintas no se esperan entre sí.

`usp_Venta_Registrar` hace todo en una sola transacción:

- Exige que la referencia se haya emitido con el mismo contenido hace menos de 12 horas y que no esté anulada. `FK_Ventas_ReferenciaEmitida` lo garantiza también en la tabla para las ventas nuevas; las anteriores a la 017 quedan exentas.
- Calcula el total con los precios vigentes y pone la hora. Usa la zona `ZonaHorariaGimnasio` si está configurada en el servidor y, si no, la hora del servidor SQL.
- Rechaza con `50152` si un precio no coincide con el que vio el operador o un producto ya no se vende.
- Guarda la cabecera, los renglones y la auditoría.
- Si la venta se guarda pero falla la lectura del comprobante, Core lanza `VentaSinComprobanteException` con el id de la venta: nunca se trata como no confirmada.
- Con una referencia ya usada devuelve la venta original (`YA_REGISTRADA`). Si el contenido, el medio de pago o el operador son distintos, rechaza con `50153`.

`usp_Venta_AnularReferencia` y `usp_Venta_Registrar` toman el mismo bloqueo, el del índice de la referencia, y cada uno comprueba al otro dentro de su transacción:

- Si la venta ya está registrada, devuelve `YA_REGISTRADA` con su id y no anula nada.
- Si otro puesto la emitió hace menos de 5 minutos, no la anula (`50161`).
- Si no, guarda la anulación y su auditoría (`ANULADA`, o `YA_ANULADA` si se repite). Un registro posterior con esa referencia se rechaza con `50156`.

La pantalla busca los intentos sin resolver antes que las ventas iguales: uno que se registre entre las dos consultas aparece en la segunda. Un cobro que el servidor rechaza (por ejemplo, porque cambió un precio) se anula para que no parezca sin terminar. Si en ese momento no se puede anular, tras reiniciar la aplicación habrá que verificarlo.

Los cuatro procedimientos `usp_Venta_*` fijan `SET LOCK_TIMEOUT 10000`, que vale también para la validación de la sesión.

Permisos en Core (`PermisoOperacion`):

| Permiso | Recepción | Administración |
| :--- | :---: | :---: |
| `VenderProductos` | ✓ | ✓ |
| `VerVentas` | ✓ | ✓ |
| `GestionarProductos` | | ✓ |
| `CancelarVenta` | | ✓ |

La auditoría usa la categoría `VENTA` con las operaciones `VENTA_REGISTRAR`, `VENTA_ANULAR_REFERENCIA`, `VENTA_CANCELAR`, `CATEGORIA_*` y `PRODUCTO_*` (`CREAR`, `EDITAR`, `RETIRAR`, `REACTIVAR`).

Errores del servidor:

| Código | Significado |
| :--- | :--- |
| `50150` | Dato no válido |
| `50151` | No existe |
| `50152` | El catálogo cambió |
| `50153` | Referencia usada con otro contenido |
| `50154` | Categoría con productos activos |
| `50155` | Nombre repetido |
| `50156` | Intento de venta anulado o de hace más de 12 horas |
| `50157` | Rol sin permiso para vender |
| `50158` | Referencia sin emitir: la aplicación es anterior a la 017 |
| `50159` | Apareció otra venta igual mientras se confirmaba |
| `50160` | Se agotó la espera de un bloqueo (10 s). La aplicación no lo trata como un rechazo |
| `50161` | Otro puesto empezó la venta hace menos de 5 minutos: no se anula |

## 4. Instalación

```powershell
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -C -i "database/migrations/016_ventas_productos.sql"
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -C -i "database/migrations/017_ventas_referencias_emitidas.sql"
```

*(Use `-C` solo en instancia local con ODBC Driver 18 y certificado autofirmado; ver [OPERATIONS.md](OPERATIONS.md), sección 2.1).*

**Actualiza la base y la aplicación de todos los puestos a la vez, con la aplicación cerrada:**

| Base | Aplicación | Resultado |
| :--- | :--- | :--- |
| 016 sin 017 | Actual | Ventas avisa que falta la 017 y no cobra. Historial, Catálogo y el resto del sistema siguen igual. |
| 017 | Anterior | No puede vender: «No se cobró: la aplicación de este puesto es de una versión anterior…». Lo demás sigue igual. Se prefiere a dejarla vender sin protección. |

- Las dos se pueden ejecutar varias veces y conservan el catálogo y las ventas.
- **Las migraciones se repiten siempre en orden y completas**, como hacen el instalador y la [guía](TROUBLESHOOTING.md). Si se ejecuta la 016 sin la 017 después, vuelven los procedimientos anteriores: al iniciar sesión y en el diagnóstico se avisa de que falta la 017, y no se puede anular ningún intento. Mientras tanto se puede vender, pero el registro no compara el pedido con lo anunciado, no limita la espera ni rechaza intentos caducados. Ninguna venta sin anunciar se guarda. Aplicar la 017 lo restaura.
- Las ventas registradas antes de la 017 siguen en el historial y en los reportes, y se pueden cancelar.
- Una base de pruebas con una 016 anterior, sin la anulación de intentos, se actualiza volviendo a aplicarla.
- No modifica pagos, visitas ni socios.
- No crea categorías ni productos: se capturan desde **Ventas > Catálogo**.

Una aplicación ya actualizada sobre una base sin la 016 sigue funcionando:

- Inicio y Pagos suman solo membresías y visitas.
- Ventas avisa que falta la migración.

Prueba automatizada: `scripts/test-ventas.ps1 -SqlServerInstance <instancia> -RequireSql`.

## 5. Pendiente

- **Fase 2:** existencias, con entradas, ajustes con motivo y aviso de inventario bajo.
- **Fase 3:** cierre de caja (#16 / PR #77). Hará falta un movimiento `COBRO_VENTA` con su `VentaId` y decidir si la cancelación pasa a ser un ajuste (`AJU-`). Si el cierre se implementa antes, las ventas deben exigir turno abierto. `dbo.vw_Ingresos` ya es la vista única que propone el PR #77.
