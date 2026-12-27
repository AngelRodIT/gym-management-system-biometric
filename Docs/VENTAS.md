# Ventas de productos

Productos del propio gimnasio (bebidas, suplementos, accesorios…), aparte de las membresías y las visitas. Requiere la migración [016_ventas_productos.sql](../database/migrations/016_ventas_productos.sql).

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

Si la aplicación se cierra antes de verificarla, la venta pendiente se olvida. Por eso, antes de cobrar se consulta al servidor si hay una venta con **los mismos productos y cantidades** en las últimas 12 horas, sin contar las canceladas:

- Si la hay y esta aplicación no la conocía, se muestra con su folio, hora y operador. **No** no cobra nada; **Sí** cobra la nueva.
- Las ventas que se cobraron o reconocieron desde que se abrió la aplicación no vuelven a avisar: dos ventas iguales seguidas se cobran con normalidad.
- También avisa de las ventas iguales hechas en otro puesto.
- Si no se puede consultar, no se cobra.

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

El rol `rl_GymAppRuntime` tiene `DENY INSERT, UPDATE, DELETE` en las seis tablas: las ventas, cancelaciones y anulaciones solo se añaden y nadie las modifica. Toda escritura pasa por un procedimiento `WITH EXECUTE AS OWNER` que recibe el token de la sesión y lo valida con `dbo.usp_SesionOperador_ValidarEnTransaccion`.

| Procedimiento | Quién | Qué hace |
| :--- | :--- | :--- |
| `usp_CategoriaProducto_Guardar`, `usp_CategoriaProducto_CambiarEstado` | Administración | Alta, nombre, retiro y reactivación de categorías |
| `usp_Producto_Guardar`, `usp_Producto_CambiarEstado` | Administración | Alta, edición (nombre, categoría, precio), retiro y reactivación de productos |
| `usp_Venta_Registrar` | Recepción y administración | Registra la venta (ver abajo) |
| `usp_Venta_AnularReferencia` | Recepción y administración | Anula un intento de venta de resultado desconocido (ver abajo) |
| `usp_Venta_Cancelar` | Administración | Cancela la venta completa; repetirla no hace nada más |

`usp_Venta_Registrar` hace todo en una sola transacción:

- Calcula el total con los precios vigentes y pone la hora. Usa la zona `ZonaHorariaGimnasio` si está configurada en el servidor y, si no, la hora del servidor SQL.
- Rechaza con `50152` si un precio no coincide con el que vio el operador o un producto ya no se vende.
- Guarda la cabecera, los renglones y la auditoría.
- Si la venta se guarda pero falla la lectura del comprobante, Core lanza `VentaSinComprobanteException` con el id de la venta: nunca se trata como no confirmada.
- Con una referencia ya usada devuelve la venta original (`YA_REGISTRADA`). Si el contenido, el medio de pago o el operador son distintos, rechaza con `50153`.

`usp_Venta_AnularReferencia` y `usp_Venta_Registrar` toman el mismo bloqueo, el del índice de la referencia, y cada uno comprueba al otro dentro de su transacción:

- Si la venta ya está registrada, devuelve `YA_REGISTRADA` con su id y no anula nada.
- Si no, guarda la anulación y su auditoría (`ANULADA`, o `YA_ANULADA` si se repite). Un registro posterior con esa referencia se rechaza con `50156`.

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
| `50156` | Intento de venta anulado |
| `50157` | Rol sin permiso para vender |

## 4. Instalación

```powershell
sqlcmd -S .\SQLEXPRESS01 -E -d SistemaGimnasio -b -i "database/migrations/016_ventas_productos.sql"
```

- Se puede ejecutar varias veces y conserva el catálogo y las ventas.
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
