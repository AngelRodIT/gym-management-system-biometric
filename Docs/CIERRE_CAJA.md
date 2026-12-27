# Cierre de Caja por Usuario, Cancelaciones y Conciliación

**Estado:** diseño aprobado en lo esencial por el dueño el 27-dic-2026 (issue #16). Nada de lo descrito aquí está implementado todavía.

## Resumen para el dueño

- **No hay turnos.** Cada quien cobra con su cuenta, como hoy, y el sistema lleva la caja de cada usuario. No hay que abrir nada y nada impide cobrar.
- **Hacer el corte.** Cuando el usuario quiera, entra en **Caja** y ve cuánto debería tener en efectivo, tarjeta y transferencia desde su corte anterior. Escribe lo que contó y, si tenía fondo, de cuánto era. El sistema guarda el corte con la diferencia, si la hay. Entran membresías, visitas y ventas de productos.
- **Siempre se puede cerrar.** Una diferencia no bloquea ni obliga a explicar nada; hay un espacio para una nota.
- **Un corte guardado ya no cambia.** Todos los usuarios pueden consultar los cortes.
- **Solo el administrador** cancela un cobro, corrige un medio de pago, registra entradas y retiros de efectivo o cobra con otra fecha.
- **Cancelar un cobro** devuelve siempre el total, por el mismo medio y hasta 7 días después. La membresía vuelve a la vigencia que tenía antes. El cobro original se conserva, marcado como cancelado.
- **Lo cancelado se resta** de la caja del usuario que entrega el dinero.

### Por confirmar

1. **Los 7 días valen también para las ventas de productos** (D9). Hoy una venta se puede cancelar sin límite de tiempo.
2. **«De la caja de quien cobró»** (D15): una segunda opción al cancelar, para cuando el dinero salió del cajón de recepción o nunca se recibió ([4.1](#41-de-qué-caja-se-resta)).
3. **Exportar y revisar cortes, solo el administrador** (D14). Los demás los ven dentro del sistema.
4. **Efectivo, tarjeta y transferencia, y un solo medio por cobro** (D1, D2). No hubo respuesta expresa; es como se cobra hoy.

---

## 1. Decisiones

| # | Regla |
| :-- | :--- |
| **D1, D2** | Efectivo, Tarjeta y Transferencia. Un cobro, un medio. *Por confirmar.* |
| **D3, D4** | Sin turnos: caja por cuenta de usuario; cada cobro cuenta para quien lo hizo. Un corte abarca todo lo suyo desde su corte anterior. No es por inicio de sesión: la sesión se cierra sola por inactividad y al bloquear. Cada persona necesita su cuenta. |
| **D5–D7** | Fondo opcional, 0 por defecto. Quien cierra ve el total esperado. Siempre se puede cerrar: la diferencia se guarda y se muestra; la nota es opcional. |
| **D9, D10** | Hasta 7 días naturales desde el día en que se registró, siempre el total y por el mismo medio. *Por confirmar para las ventas.* |
| **D11** | La membresía vuelve a la vigencia que tenía antes ([4.2](#42-la-vigencia-vuelve-a-la-anterior)). |
| **D8, D12, D13** | Solo el administrador cancela un cobro, corrige su medio, registra entradas y retiros de efectivo (con motivo) o cobra con fecha distinta a hoy. |
| **D14** | Todos ven los cortes. Exportar y revisar, solo el administrador. *Por confirmar.* |
| **D15** | Cancelar una venta también resta por usuario: de quien entrega el dinero. *Por confirmar la segunda opción de [4.1](#41-de-qué-caja-se-resta).* |

---

## 2. Situación actual

Revisado en `main` (`8930517`).

| Hecho | Consecuencia |
| :--- | :--- |
| `dbo.Visitas` solo guarda nombre, fecha y precio. Su cobro no es idempotente ([Visitas_conexion.cs](../Gym_System.Core/Gym_System.Core/Visitas_conexion.cs)). | No se sabe quién cobró una visita ni con qué medio. **Es el primer cambio.** |
| `dbo.Pagos` guarda la vigencia que dio el cobro, pero no la anterior. | Hoy no se puede deshacer un cobro con exactitud. |
| La fecha de un cobro la elige el operador y puede no ser la de hoy (parte abierta de #78). | Lo cierra D13. La fecha no sirve para decidir a qué corte pertenece un cobro. |
| Cobros, visitas, ventas y cancelaciones bloquean hasta el `COMMIT` la fila del operador **que actúa** (`UPDLOCK, HOLDLOCK`, también con RCSI). | Protege su propia caja, pero no la de otro. Dos cortes de la misma caja necesitan su propio bloqueo ([3.3](#33-concurrencia)). |
| La aplicación solo cambia la vigencia de un socio al cobrarle; editar la ficha no la toca. Existen pagos con `AplicaVigencia = 0`, que no la cambian. | Para deshacer un cobro hay que saber si fue el último que la cambió. |
| Las ventas (#128, migración 016) guardan medio, operador, hora y referencia. Cancelarlas es solo del administrador y siempre por el total. | Ya tienen los datos que necesita el corte. |
| `dbo.vw_Ingresos` es la fuente de los totales de Inicio y Pagos, y resta una venta cancelada el día en que se cancela. Algunos desgloses aún leen `Pagos` y `Visitas` directamente ([Pagos_conexion.cs](../Gym_System.Core/Gym_System.Core/Pagos_conexion.cs)). | Al llegar las cancelaciones hay que cambiarlos todos a la vez ([6.3](#63-informes)). |
| `Pagos` y `Visitas` son de solo inserción para la aplicación. | Se mantiene: cancelar o corregir añade filas, nunca modifica el cobro. |

Ya resuelto en `main`: importes no negativos, con 0 como cortesía (#84, migración 012); emisión y anulación de referencias y cada paso del cobro atados a la sesión de quien confirma (#79, #121). Un cobro de varios periodos (#105) es un solo pago y se cancela completo. La limpieza de socios (#97) conserva sus pagos, así que el corte no depende del socio. «Anular cobro pendiente» ya existe y es otra cosa: invalida un intento que **nunca se cobró** ([COMPROBANTES.md](COMPROBANTES.md)). Para un cobro confirmado se usa aquí **cancelar**, igual que en las ventas.

---

## 3. El corte

### 3.1. Uso

1. **Caja** muestra al usuario su pendiente: los movimientos desde su último corte y el esperado por medio.
2. Escribe el efectivo contado y, si quiere, el fondo, una nota y lo comprobado en tarjeta y transferencia. Dejar en blanco tarjeta o transferencia significa «sin comprobar», no cero.
3. Ve la diferencia y confirma. El corte recibe folio (`CORTE-000012`) y se puede imprimir.

```text
Esperado(medio)   = movimientos pendientes del medio + fondo (solo efectivo)
Diferencia(medio) = Contado − Esperado          (negativa: falta; positiva: sobra)
Ingreso neto      = cobros − cancelaciones      (sin fondo, entradas, retiros ni correcciones de medio)
```

Cada usuario corta su caja. El administrador puede cortar la de cualquiera; el corte guarda de quién es la caja y quién lo hizo.

### 3.2. Un libro de movimientos

Cada cobro, cancelación, corrección, entrada o retiro escribe **en su misma transacción** una fila en `MovimientosCaja`, con la caja a la que cuenta, el medio y el importe con signo. Cortar es ponerle el número de corte a las filas de esa caja que aún no lo tienen:

```sql
UPDATE dbo.MovimientosCaja SET CorteId = @CorteId
WHERE CajaOperadorId = @Caja AND CorteId IS NULL;
```

Sustituye a la idea anterior de deducir los movimientos con vistas y horas, y es más simple: una fila tiene un solo `CorteId`, así que no puede contarse dos veces, y lo que no entró sigue pendiente. La pertenencia a la caja queda guardada al registrar; la hora es solo para auditoría, y un cambio de reloj no altera nada.

Las filas de pagos, visitas, ventas y ventas canceladas las escriben **triggers**, para que ninguna vía pueda cobrar sin anotarlo: ni una aplicación antigua, ni un `INSERT` directo. Es el mismo recurso que ya usa la versión de huellas (011). La alternativa y los motivos están en [10.2](#102-por-resolver-antes-del-pr-4-y-del-pr-6).

### 3.3. Concurrencia

- **Cobrar, cancelar o mover efectivo solo añade una fila pendiente.** No bloquea la caja ni espera a nadie más que hoy.
- **Cortar** bloquea esa caja para otros cortes (`sp_getapplock` sobre `Caja:<id de usuario>`, hasta el `COMMIT`, 10 s como máximo), pone el número a las filas pendientes y comprueba que sean las que el usuario vio.
- **Esa comprobación** usa el último corte y el **número de movimientos** mostrados. Desde un mismo corte las filas pendientes solo aumentan, así que el mismo número es el mismo conjunto, aunque haya importes de $0 o que se compensen.

| Situación | Resultado |
| :--- | :--- |
| Un cobro coincide con un corte, sea quien sea el que corta | Si se confirmó antes, está en la cuenta; si no, queda pendiente para el siguiente. |
| Entra un movimiento entre ver el esperado y confirmar | El número no coincide: no se guarda nada y se muestra lo nuevo. |
| Se confirma dos veces la misma pantalla | La segunda ve un corte nuevo y no guarda otro. |
| Se corta la conexión al confirmar | Lo primero que se busca, con la caja bloqueada, es la referencia: si ya tiene corte con el mismo contenido, se devuelve ese. Con otro contenido se rechaza. |

### 3.4. Primer corte y cortes guardados

La migración crea la tabla y los triggers en una sola transacción, que espera a los cobros en curso. Los cobros confirmados antes no aparecen en ningún corte; los posteriores, sí. Un cobro anterior se puede cancelar igual ([4](#4-cancelaciones-correcciones-y-efectivo)): la devolución entra en la caja del día en que se hace, aunque el cobro no esté en el libro. El efectivo que ya hubiera en el cajón se escribe como fondo del primer corte.

Un corte guardado no cambia. La aplicación solo puede leer estas tablas. Un procedimiento pone el `CorteId` una única vez y ninguno modifica ni borra nada más. Lo que pase después se ve **junto** al corte, sin alterarlo: «VTA-000014, cancelada después por `admin1`».

---

## 4. Cancelaciones, correcciones y efectivo

| Operación | Cuándo | Efecto en caja | Membresía |
| :--- | :--- | :--- | :--- |
| **Cancelar cobro** (membresía, visita o venta) | Cobro equivocado, duplicado o dinero que se devuelve | − total, mismo medio, hoy | Vuelve a la anterior |
| **Corregir medio** | El cobro es correcto, pero se eligió mal el medio | − total en el medio equivocado, + total en el correcto, en la caja de quien cobró | Sin cambios |
| **Entrada / Retiro** | Mover efectivo que no es un cobro, por ejemplo pagar a un proveedor | ± efectivo en la caja del usuario que se elija | — |

El administrador entra con su propia cuenta; no hay autorizaciones dentro de la sesión de otra persona. Cada cobro se cancela una sola vez y su medio se corrige una sola vez. Tras corregirlo todavía se puede cancelar, por el medio ya corregido. Un cobro cancelado ya no se corrige. Ambas operaciones bloquean antes la fila del cobro, de modo que no pueden cruzarse, y la cancelación guarda el importe y el medio con que se devolvió.

El plazo es hasta el séptimo día natural, incluido, contado desde el día del gimnasio en que se registró el cobro. Vale para ambas.

Para cancelar hacen falta el día de registro, el operador y el medio: las ventas ya los guardan, y membresías y visitas, desde el PR 1. No hace falta que el cobro esté en el libro de caja. Un cobro sin esos datos no se puede cancelar. Corregir el medio sí exige que esté en el libro: antes de él no hay caja que ajustar.

### 4.1. De qué caja se resta

Al cancelar, si el cobro es de otra persona, el administrador elige:

- **«De la mía: yo entregué el dinero».** Es la regla general y lo que ya hacen las ventas, que guardan a quien cancela.
- **«De la de `recepcion1`: salió de su cajón o nunca se recibió».** *Por confirmar.*

**Por qué.** La caja de un usuario debe coincidir con el dinero que tiene en la mano. Si el administrador devuelve de su bolsillo, restarlo de quien cobró le inventaría un sobrante. Pero si lo toma del cajón de recepción, o el cobro fue un duplicado que nadie pagó, restarlo del administrador dejaría un faltante en una caja y un sobrante en la otra. Una pregunta cubre los tres casos, sin traspasos entre cajas.

Siempre entra en el corte **pendiente** de esa caja, nunca en uno cerrado. El corte de quien cobró muestra el aviso aunque la resta vaya a otra caja.

Si el cobro ya estaba cortado y se corrige después, el efecto cae en el corte siguiente de quien cobró y compensa la diferencia del anterior: 450 que faltaron en uno sobran en el otro. La suma de sus diferencias queda en lo que de verdad faltó o sobró. Por eso conviene corregir **antes** de confirmar el corte, cuando la pantalla ya muestra la diferencia.

### 4.2. La vigencia vuelve a la anterior

Cada cobro guarda la vigencia que encontró: inicio, fin, plan y **qué pago la había dado**. La ficha del socio guarda qué pago dio la actual (`VigenciaPagoId`). Si es el que se cancela, se copian de vuelta los cuatro valores. Así también se puede cancelar después el cobro anterior.

| Caso | Al cancelar |
| :--- | :--- |
| Es el pago que dio la vigencia actual, de uno o varios periodos | Se restaura entera y se recalcula Activo o Inactivo. Si no tenía vigencia, vuelve a quedar sin ella. |
| Hay una renovación posterior sin cancelar | Se rechaza e indica cuál. Se cancela primero esa y, si procede, se vuelve a cobrar. |
| Alguien cambió la vigencia por fuera de la aplicación, o no consta la anterior | Se avisa. Con una confirmación expresa se devuelve el dinero y la vigencia **no se toca**. |
| Pago que no aplicó vigencia, visita, venta o socio eliminado | Solo se devuelve el dinero. |

---

## 5. Corte de ejemplo

Datos ficticios. Es el caso de referencia de las pruebas y de la validación con recepción.

**CORTE-000012 · caja de `recepcion1` · 15/01/2026 14:00 · desde CORTE-000009 (14/01/2026 14:05) · fondo $500.00**

| Hora | Folio | Tipo | Medio | Importe | Hecho por |
| :-- | :-- | :-- | :-- | --: | :-- |
| 07:15 | COMP-000101 | MEMBRESIA | Efectivo | 1,200.00 | recepcion1 |
| 07:40 | VIS-000031 | VISITA | Efectivo | 60.00 | recepcion1 |
| 08:05 | COMP-000102 | MEMBRESIA | Tarjeta | 450.00 | recepcion1 |
| 08:30 | COMP-000103 | MEMBRESIA | Transferencia | 1,200.00 | recepcion1 |
| 09:10 | VTA-000012 | PRODUCTO | Efectivo | 85.00 | recepcion1 |
| 09:40 | VTA-000013 | PRODUCTO | Tarjeta | 120.00 | recepcion1 |
| 10:00 | COMP-000104 | MEMBRESIA | Efectivo | 450.00 | recepcion1 |
| 10:12 | COMP-000104 | MEMBRESIA_CANCELADA | Efectivo | −450.00 | admin1 |
| 10:30 | COMP-000105 | MEMBRESIA | Efectivo | 450.00 | recepcion1 |
| 10:33 | COMP-000105 | MEDIO_SALE | Efectivo | −450.00 | admin1 |
| 10:33 | COMP-000105 | MEDIO_ENTRA | Tarjeta | 450.00 | admin1 |
| 11:30 | VTA-000014 | PRODUCTO | Efectivo | 40.00 | recepcion1 |
| 12:00 | MOV-000001 | RETIRO | Efectivo | −200.00 | admin1 |

COMP-000104 era un duplicado que nadie pagó: se restó de la caja de `recepcion1`. COMP-000105 se pagó con tarjeta.

> VTA-000014, cancelada a las 11:50 por `admin1` desde su propia caja. No cambia este corte.

| Concepto | Efectivo | Tarjeta | Transferencia | Total |
| :-- | --: | --: | --: | --: |
| Fondo | 500.00 | — | — | 500.00 |
| Membresías | 2,100.00 | 450.00 | 1,200.00 | 3,750.00 |
| Visitas | 60.00 | 0.00 | 0.00 | 60.00 |
| Productos | 125.00 | 120.00 | 0.00 | 245.00 |
| Cancelaciones | −450.00 | 0.00 | 0.00 | −450.00 |
| Correcciones de medio | −450.00 | 450.00 | 0.00 | 0.00 |
| Entradas y retiros | −200.00 | — | — | −200.00 |
| **Esperado** | **1,685.00** | **1,020.00** | **1,200.00** | **3,905.00** |
| Contado | 1,675.00 | 1,020.00 | 1,200.00 | 3,895.00 |
| **Diferencia** | **−10.00** | **0.00** | **0.00** | **−10.00** |

**CORTE-000013 · caja de `admin1`:** devolvió los $40.00 de VTA-000014 de los $100.00 que llevaba, que anota como fondo. Esperado 100.00 − 40.00 = **60.00**; contó 60.00; diferencia 0.00.

**Cuadre con Inicio y Pagos:** ingreso neto de `recepcion1` 3,605.00 + `admin1` −40.00 = **$3,565.00**, el total del 15 de enero si nadie más cobró ese día y todos los cobros llevan esa fecha.

**Por partes:** el PR 4 ya reproduce membresías, visitas, ventas y la venta cancelada. Sin el retiro, la cancelación ni la corrección, `recepcion1` espera 2,785.00 en efectivo, 570.00 en tarjeta y 1,200.00 en transferencia; `admin1`, 60.00. El ejemplo completo se comprueba al integrar los PR 5, 6 y 7.

### 5.1. Exportable

Dos CSV por corte (UTF-8 con BOM, punto decimal, sin separador de miles), generados de lo guardado.

`CORTE-000012_resumen.csv`

```csv
corte,usuario,hecho_por,desde,hasta,medio,fondo,esperado,contado,diferencia
CORTE-000012,recepcion1,recepcion1,2026-01-14T14:05:00,2026-01-15T14:00:00,Efectivo,500.00,1685.00,1675.00,-10.00
CORTE-000012,recepcion1,recepcion1,2026-01-14T14:05:00,2026-01-15T14:00:00,Tarjeta,0.00,1020.00,1020.00,0.00
CORTE-000012,recepcion1,recepcion1,2026-01-14T14:05:00,2026-01-15T14:00:00,Transferencia,0.00,1200.00,1200.00,0.00
```

`CORTE-000012_detalle.csv`, con todas las filas de la primera tabla:

```csv
corte,registrado,fecha,folio,tipo,medio,importe,hecho_por
CORTE-000012,2026-01-15T10:00:00,2026-01-15,COMP-000104,MEMBRESIA,Efectivo,450.00,recepcion1
CORTE-000012,2026-01-15T10:12:00,2026-01-15,COMP-000104,MEMBRESIA_CANCELADA,Efectivo,-450.00,admin1
```

- Por medio, la suma del detalle más el fondo es igual al esperado. «Sin comprobar» deja vacíos `contado` y `diferencia`.
- **No incluye** nombres ni identificadores de socios o visitantes, notas ni motivos. El folio basta para buscar el caso en el sistema.
- Los textos pasan por la misma protección contra fórmulas de Excel que la exportación trimestral.

---

## 6. Datos

### 6.1. Tablas

Los números son orientativos y se reservan al empezar cada PR; la 017 es de #129.

| Migración | Contenido |
| :-- | :--- |
| **018** Datos de cobro (PR 1) | Ver [10.1](#101-detalle-del-pr-1). |
| **019** Caja y cortes (PR 4) | `MovimientosCaja`, `CortesCaja`, `CortesCajaMedios`, los cuatro triggers y `usp_Caja_Cortar`. Columna `VentasCanceladas.CajaOperadorId`; vacía equivale a quien canceló. El trigger de cancelación usa el medio original hasta el PR 7, y después el corregido. |
| **020** Efectivo (PR 5) | `usp_Caja_MoverEfectivo`. |
| **021** Cancelar (PR 6) | `usp_Cobro_Cancelar`; en `usp_Venta_Cancelar`, plazo y de qué caja se resta; `vw_Ingresos` con lo cancelado. |
| **022** Corregir medio (PR 7) | `usp_Cobro_CorregirMedio`. |
| **023** Revisión (PR 8) | `CortesCajaRevisiones` (corte único, administrador, hora, nota) y `usp_Caja_RevisarCorte`. |

**`MovimientosCaja`**

| Columna | Notas |
| :--- | :--- |
| `id`, `CorteId` | `CorteId` vacío = pendiente. Índice por (`CajaOperadorId`, `CorteId`). |
| `CajaOperadorId`, `CajaUsuario` | A quién le cuenta. |
| `Tipo` | `COBRO`, `CANCELACION`, `MEDIO_SALE`, `MEDIO_ENTRA`, `ENTRADA`, `RETIRO`. Todos se admiten desde la 019, así que ninguna migración posterior cambia la tabla. La pantalla y el CSV lo combinan con el origen: `MEMBRESIA_CANCELADA`. |
| `PagoId`, `VisitaId`, `VentaId` | Exactamente uno, salvo en entradas y retiros. Índice único por (`Tipo`, origen): un cobro se anota, se cancela y se corrige una sola vez. |
| `Folio`, `MedioPago`, `Importe` | Copia del momento, con signo según el tipo. 0 es válido en un cobro y su cancelación. |
| `Fecha`, `RegistradoUtc` | Fecha con que cuenta en Inicio y Pagos, y hora UTC. |
| `HechoPorId`, `HechoPorUsuario`, `Motivo`, `ReferenciaOperacion` | El motivo es obligatorio en entradas y retiros, y opcional al cancelar. La referencia, única, evita repetir una entrada o un retiro. |

**`CortesCaja`:** folio, caja, quién lo hizo, hora local y UTC, fondo, nota y referencia única. **`CortesCajaMedios`:** esperado, contado (admite vacío) y diferencia calculada. El detalle son las propias filas de `MovimientosCaja` con ese `CorteId`.

### 6.2. Procedimientos

Consultar no los necesita: la aplicación lee las tablas. Los de escritura siguen las reglas de siempre: `WITH EXECUTE AS OWNER`, token de sesión validado dentro de la transacción, auditoría en ella y espera máxima de 10 s por bloqueo (`50160`, como la 017). Errores propuestos para caja: `50180–50189`.

### 6.3. Informes

- **Fecha:** un cobro cuenta en su `Fecha` y su cancelación el día en que se hace. Un cobro capturado el 15 con fecha del 10 y cancelado el 17 suma el 10 y resta el 17. En caja entra lo registrado el 15 y lo cancelado el 17.
- **`vw_Ingresos`** añade en el PR 6 las cancelaciones de membresías y visitas, leídas del libro. Es la única migración que la reemplaza: la 016 y la 017 comprobarán si la 021 está aplicada para no devolver la vista ni `usp_Venta_Cancelar` a su versión anterior.
- **Lecturas directas de `Pagos` y `Visitas`** que cambian en el PR 6: `ReportePagosConNombreMembresia`, `ObtenerTotalesVisitasPorFecha`, `ObtenerPagosRecientes`, `ObtenerPagosDelPeriodo`, `ObtenerActividadReciente`, la exportación trimestral, la lista de visitas, el aviso de cobro previo y el historial que usa la contingencia de asistencia.
- **Medio corregido:** no cambia ningún ingreso, solo el medio. Caja muestra los dos movimientos el día de la corrección. Desde el PR 7, el comprobante, el historial de ventas, el aviso de cobro previo y la exportación trimestral muestran el medio corregido y el original. Inicio y Pagos no desglosan por medio.
- **Cuadre** (PR 8), en una sola consulta: cada fila de `vw_Ingresos` se busca en el libro. Los ingresos de Pagos son la suma de tres importes: ya en cortes, por cortar y anteriores a la caja. Un día y un corte no tienen por qué dar lo mismo: Pagos agrupa por `Fecha`, y el corte por lo registrado desde el anterior.

---

## 7. Permisos y auditoría

| Permiso en Core | Qué permite | `recepcion` | `admin` |
| :--- | :--- | :---: | :---: |
| `OperarCaja` | Ver su pendiente, hacer su corte, ver e imprimir todos los cortes | Sí | Sí |
| `CobrarFechaDistinta` | Cobrar con una fecha que no es hoy | No | Sí |
| `AdministrarCaja` | Ver el pendiente de todos y cortar la caja de otro, cancelar, corregir medio, mover efectivo, exportar y revisar | No | Sí |

- `CancelarVenta` se mantiene. Los procedimientos de administración vuelven a exigir el rol en el servidor.
- **SQL (`rl_GymAppRuntime`):** `SELECT` y `DENY INSERT, UPDATE, DELETE` en las tablas nuevas; `EXECUTE` en los procedimientos.
- **Auditoría:** `CAJA_CORTE`, `CAJA_ENTRADA`, `CAJA_RETIRO`, `CAJA_REVISAR`, `CAJA_EXPORTAR`, `COBRO_CANCELAR` y `COBRO_CORREGIR_MEDIO`, con folio, importe, medio y usuario de la caja. Sin nombres de socios ni visitantes.
- **Límite conocido:** la aplicación conserva el `INSERT` directo en `Pagos` y `Visitas`, una deuda ya documentada en [OPERADORES_SEGURIDAD.md](OPERADORES_SEGURIDAD.md). Quien tenga el login SQL podría insertar un cobro falso; aparecería como pendiente de ese usuario.

---

## 8. Casos límite

| Caso | Comportamiento |
| :--- | :--- |
| Cobro de resultado incierto al cortar | Se avisa, no se bloquea. Si se guardó, ya está en el pendiente. Si se registra después, entra en el corte siguiente: sobra en este y falta en el otro. |
| El cobro incierto lo resuelve otra persona | Si ya estaba guardado, conserva su operador. Si se registra entonces, una visita cuenta para quien la empezó; una membresía o venta, para quien la registra, como hoy. Si el dinero quedó en otro cajón, el administrador anota un retiro y una entrada. |
| Usuario desactivado con dinero sin cortar | Su pendiente sigue ahí. El administrador lo ve en la lista y hace el corte. |
| Cobro capturado con otra fecha | Entra en el corte pendiente y en Pagos en el día indicado. El corte lo señala. |
| Esperado de efectivo negativo | Posible si alguien devolvió dinero que no cobró. Debe anotar como fondo el efectivo del que salió; si no, verá un sobrante. |
| La terminal da un solo total para todos, o una transferencia aún no se refleja | Se anota lo comprobado o se deja «sin comprobar». |
| Cancelación hecha por error | No se deshace. Se vuelve a cobrar. |

---

## 9. Criterios de aceptación

- [ ] Reglas acordadas con el dueño (hecho) y puntos «por confirmar» respondidos.
- [ ] Los dos cortes de la [sección 5](#5-corte-de-ejemplo) se reproducen en SQL Server con los mismos totales. Detalle más fondo = esperado, y los CSV no contienen datos de socios ni visitantes.
- [ ] Toda visita cobrada con la aplicación nueva tiene medio y operador. Repetirla, también tras reiniciar la aplicación, no la cobra dos veces ni cambia su operador.
- [ ] Con RCSI activado y desactivado, dos conexiones a la vez dejan cada movimiento en un solo corte o pendiente, sin interbloqueos: corte propio y ajeno contra cobro, cancelación, corrección y efectivo, y dos administradores cruzados.
- [ ] Un movimiento de $0, dos que se compensan o una segunda confirmación de la misma pantalla no se cuelan en un corte. Repetir un corte, una cancelación o un movimiento de efectivo no duplica nada.
- [ ] Se corta, **después** se cancela un cobro de ese corte, y ni el corte ni sus filas cambian. La aplicación tampoco puede modificarlos. Ninguna diferencia ni cobro incierto impide cortar.
- [ ] Recepción no puede cancelar, corregir, mover efectivo, exportar ni cobrar con otra fecha, aunque llame directamente a Core. Los procedimientos rechazan también una sesión vencida o sin rol.
- [ ] Cancelar cumple cada fila de [4.2](#42-la-vigencia-vuelve-a-la-anterior), también dos cancelaciones seguidas, y el acceso lo refleja de inmediato. Si coincide con una corrección del mismo cobro, nunca devuelve por el medio equivocado.
- [ ] Para el mismo periodo, los totales y desgloses de Inicio y Pagos coinciden, y son iguales a lo cortado más lo pendiente más lo anterior a la caja. Incluye un cobro con otra fecha cancelado otro día.
- [ ] El primer corte no incluye cobros anteriores a la instalación. Reejecutar cualquier migración conserva los datos y no devuelve nada a una versión anterior.
- [ ] Recepción completa en el puesto un corte con venta, una cancelación y una impresión.

---

## 10. Plan por PR

Cada PR se puede integrar y usar sin los siguientes. No hay interruptor de activación: la caja empieza al instalar los cortes.

| PR | Contenido | Qué aporta por sí solo |
| :-- | :--- | :--- |
| **1. Datos de cobro** | Migración 018 ([detalle](#101-detalle-del-pr-1)). | Se sabe quién cobró cada visita y cómo, sin duplicados. Empieza a guardar lo que permitirá deshacer un cobro. **Urge:** esos datos no se recuperan después. |
| **2. Fecha de cobro** | D13. **Ya en curso** en #78. Manda el día del gimnasio, que da el servidor. La fecha autorizada queda ligada a la referencia original: reintentarla otro día la conserva. | Recepción solo cobra con fecha de hoy. |
| **3. Caja de hoy** | Sin migración. Pantalla **Caja** de solo lectura con lo registrado hoy por medio. Cada quien ve lo suyo; el administrador, lo de todos. Prepara al cliente para la 019 ([10.2](#102-por-resolver-antes-del-pr-4-y-del-pr-6)). | Ya se puede comparar el cajón con el sistema. |
| **4. Corte** | Migración 019: libro de movimientos, cortar, historial, aviso de lo cancelado después e impresión. | Cierre de caja completo, con las ventas canceladas. |
| **5. Entradas y retiros** | Migración 020. | Pagar a un proveedor deja de aparecer como faltante. |
| **6. Cancelar cobros** | Migración 021: membresías y visitas, vigencia, de qué caja se resta, plazo también en ventas, sello en el comprobante y los informes de [6.3](#63-informes). | Un cobro equivocado ya tiene arreglo. |
| **7. Corregir medio** | Migración 022. | Tarjeta y efectivo cuadran sin cancelar el cobro. |
| **8. Revisión y exportación** | Migración 023, CSV y cuadre en Pagos. | El administrador concilia y archiva. |

- **Orden:** 2 → 1 → 3 → 4, porque el 1 y #78 tocan el cobro de visitas. Después, 5 a 8 en orden de migración; ninguno depende de otro y solo el 6 reemplaza objetos anteriores.
- **Cada PR con migración** actualiza también `SistemaGimnasio.sql`, `Configure-SqlLeastPrivilege.sql`, `ComprobacionMigraciones.cs`, `GymPackage.Common.psm1`, `ci.yml`, `DEPLOYMENT.md` y [GUIA_DE_USO.md](GUIA_DE_USO.md). El 4, además, la sección «Pendiente» de [VENTAS.md](VENTAS.md) y un `test-caja.ps1` nuevo.
- **Instalación:** la 018 no exige actualizar los puestos a la vez. La 019 exige que todos tengan ya el PR 3. #16 se cierra tras un ensayo en recepción.

### 10.1. Detalle del PR 1

Parte de `main` con #78 y #129 integrados. No cambia importes, folios ni los pasos para cobrar una membresía.

**Compatibilidad.** Todo lo que se añade a `Pagos`, `Visitas` y `Miembros` admite `NULL` o tiene valor por defecto, y ningún `CHECK` lo exige. El rol conserva el `INSERT` en `Visitas`.

| | Base sin la 018 | Base con la 018 |
| :--- | :--- | :--- |
| **Aplicación anterior** | Como hoy | Cobra como hoy. Sus visitas se muestran «Sin medio registrado» y sus membresías quedan sin vigencia previa. |
| **Aplicación nueva** | Cobra como hoy, sin pedir medio en visitas. `ComprobacionMigraciones` avisa de que falta. | Todo lo de este PR. |

**Migración 018, tablas.** Idempotente y atómica; no completa ninguna fila histórica.

- `dbo.fn_DiaGimnasio()` devuelve el día (`DATE`) con `ZonaHorariaGimnasio` o, sin ella, el del servidor: la misma regla que `FechaCobro` y las ventas. `GRANT EXECUTE` al rol. Se crea solo si no existe, porque SQL Server no deja alterar una función usada en un `DEFAULT`.
- `Pagos` y `Visitas`: `RegistradoUtc DATETIME2(3) NULL DEFAULT SYSUTCDATETIME()` y `DiaRegistro DATE NULL DEFAULT dbo.fn_DiaGimnasio()`. Las filas existentes quedan en `NULL`. La aplicación no los envía nunca.
- `Pagos`: `VigenciaInicioPrevia` y `VigenciaFinPrevia DATETIME NULL`, `IdMembresiaPrevia` y `VigenciaPagoIdPrevio BIGINT NULL`, y `VigenciaPreviaGuardada BIT NOT NULL DEFAULT 0`, que distingue «no tenía vigencia» (1 y vacías) de «no se sabe» (0). Sin FK: son una copia y sobreviven a la limpieza del socio, que solo vacía `IdMiembro`.
- `Miembros.VigenciaPagoId BIGINT NULL`, sin FK: el pago que dio la vigencia actual. Los socios existentes quedan en `NULL`.
- `Visitas`: `MedioPago NVARCHAR(40)`, `OperadorId BIGINT` (FK), `OperadorUsuario NVARCHAR(50)` y `ReferenciaOperacion NVARCHAR(64)` (FK a `VisitasReferencias`, índice único filtrado), todas `NULL`.
- `VisitasReferencias`: `id`, `ReferenciaOperacion` única, `Nombre NVARCHAR(100)`, `Fecha DATETIME`, `Precio DECIMAL(10,2)` ≥ 0, `MedioPago`, `OperadorId` (FK), `OperadorUsuario`, `InstalacionId`, `Equipo NVARCHAR(128)` (solo para mostrarlo), `EmitidaUtc DATETIME2(3)`, `AnuladaUtc` y `AnuladaPorId` (FK). Índice por (`InstalacionId`, `EmitidaUtc`). El rol solo la lee (`DENY INSERT, UPDATE, DELETE`).

**Migración 018, trigger `TR_Miembros_VigenciaPago`** (`AFTER UPDATE`, por fila, comparando `deleted` e `inserted` con `NULL` explícito):

1. Si no cambian inicio, fin, plan ni `VigenciaPagoId`, no hace nada. Editar la ficha o el estado conserva el vínculo.
2. Si algo cambia, el vínculo vale solo si **también cambió** y señala un pago de ese socio con `AplicaVigencia = 1` y el mismo inicio, fin y plan que quedan en la ficha. Si no, lo pone en `NULL`.

Lo asignan dos vías: el `UPDATE` del socio dentro de `RegistrarPago` y, en el PR 6, la restauración. El rol conserva `UPDATE` en `Miembros`, pero no puede dejar un vínculo falso: ni `VigenciaPagoId = VigenciaPagoId` ni un cambio de ida y vuelta lo mantienen.

**Migración 018, visitas.** Mismo modelo que las ventas de #129. Los tres procedimientos usan `WITH EXECUTE AS OWNER`, validan el token en la transacción, exigen rol `admin` o `recepcion`, fijan `LOCK_TIMEOUT` de 10 s (`50160`) y reciben `@InstalacionId`. `GRANT EXECUTE` al rol; errores `50170–50179`.

| Procedimiento | Qué hace |
| :--- | :--- |
| `usp_Visita_EmitirReferencia` (referencia, nombre, precio, fecha, medio, `@UltimaIgualVista`) | Guarda el intento antes de cobrar. Una fecha distinta a `fn_DiaGimnasio()` exige `admin`. Repetirla igual no hace nada; con otro contenido se rechaza. También se rechaza si esta instalación tiene otro intento sin resolver de menos de 12 h, o si hay una visita con el mismo nombre y precio de las últimas 12 h con id mayor que el último mostrado. |
| `usp_Visita_Registrar` (referencia) | Bloquea la referencia y copia de ella nombre, precio, **fecha autorizada**, medio y **operador que la emitió**. Audita `COBRO_VISITA` con quien ejecuta. Si la visita ya existe devuelve `YA_REGISTRADA`, sin límite de tiempo. Si no existe, rechaza una referencia sin emitir, anulada o emitida hace más de 12 h. |
| `usp_Visita_AnularReferencia` (referencia) | Con el mismo bloqueo: `YA_REGISTRADA`, sin anular, o `ANULADA`. Audita. |

Registrar o anular un intento de **otra instalación** se rechaza durante sus primeros 5 minutos: puede estar cobrándose. `InstalacionId` es el que deje #129; su punta actual (`bd94baf`) aún usa `HOST_NAME()`. Si al integrarse no hubiera otro, es un GUID creado una vez en `%LOCALAPPDATA%\SistemaGimnasio`, donde ya se guardan las sesiones por revocar.

**Core y pantallas.**

- `RegistrarPago`: la lectura del socio con `UPDLOCK` añade `idMembresia` y `VigenciaPagoId`; el `INSERT` guarda los cuatro valores previos con `VigenciaPreviaGuardada = 1`; el `UPDATE` del socio asigna `VigenciaPagoId`. `RegistrarPagoHistorial` no aplica vigencia y no guarda nada.
- **Visitas, al cobrar:** medio obligatorio y sin preselección (`MedioPagoCatalogo`). Avisa si hay una visita igual reciente, emite, registra y confirma. Ante un fallo queda en **Resultado incierto** con Verificar, Reintentar y Anular, siempre con la misma referencia, y no admite otra captura. La lista muestra medio y operador.
- **Visitas, al abrir la pantalla:** consulta los intentos de esta instalación. Uno sin resolver de menos de 12 h abre en **Resultado incierto**. Si el último ya es una visita, lo dice con nombre, importe, hora y operador, para no repetirla. Uno de más de 12 h ya no puede registrarse: se avisa y se puede capturar de nuevo.

**Pruebas,** con RCSI activado y desactivado en las que tienen carrera:

- `test-visitas.ps1`: las cuatro combinaciones de compatibilidad, con el rol real; respuesta perdida tras el `COMMIT` y reinicio; reintento, doble envío y anulación en carrera; 5 minutos y 12 horas en SQL; dos ventanas en la misma instalación; otro operador la completa y conserva el original; reintento tras medianoche; fecha distinta sin ser administrador.
- `test-cobro-idempotente.ps1` y `test-comprobantes.ps1`: vigencia previa en alta, renovación, vencida, cambio de plan y varios periodos; `AplicaVigencia = 0`; cobro revertido; cada regla del trigger, varias filas y el cambio de estado masivo; la copia sobrevive a la limpieza.
- `test-migraciones.ps1` y `test-paquete.ps1`: aplicarla dos veces, mismo esquema que una instalación nueva, y actualización y reversión del instalador sin cambios.

### 10.2. Por resolver antes del PR 4 y del PR 6

**Asiento con triggers o con un procedimiento al final (PR 4).** Se recomiendan **triggers**. Un procedimiento llamado al final daría un orden de bloqueos más limpio, pero una aplicación antigua o un `INSERT` directo cobrarían sin asiento y sin aviso. El problema de orden desaparece porque el trigger solo inserta y no bloquea la caja ([3.3](#33-concurrencia)).

| Antes del | Punto | Propuesta que hay que probar |
| :-- | :--- | :--- |
| PR 4 | Orden de bloqueos en la transacción completa de `Pagos`, `Ventas` y `VentasCanceladas`: el trigger actúa antes del `UPDATE` del socio, del detalle y de la auditoría. Varias cajas en una transacción de escritura directa | Insertar no bloquea ninguna caja, sean una o varias. Ni el trigger ni el corte esperan por algo que tenga el otro. El corte solo lee el libro, nunca las tablas de origen. |
| PR 4 | Ocho `INSERT` de `Pagos` con `OUTPUT` sin `INTO`, que fallan si hay triggers (error 334) | Cambiarlos en el PR 3, para que todos los puestos los tengan antes de la 019. |
| PR 4 | Permisos del trigger con el rol real, y fallo al anotar | El rol no puede escribir el libro, pero su cobro sí queda anotado. Si anotar falla, se revierte el cobro. |
| PR 4 | Cliente anterior al PR 3 con la 019 | No cobra: la membresía falla por el `OUTPUT` y el trigger rechaza una visita sin medio u operador. El instalador debe avisarlo. |
| PR 4 | Venta anterior a la caja que se cancela después | Se anota en la caja de quien cancela. En el cuadre, la venta es «anterior a la caja» y su cancelación cuenta en el corte. |
| PR 6 | Restauración encadenada de dos pagos, también tras la limpieza | Cancelar el segundo devuelve el vínculo al primero, que ya se puede cancelar. Sin socio, solo dinero. |
| PR 6 | Distinguir renovación posterior de procedencia perdida | Hay renovación si existe un pago posterior del socio con vigencia y sin cancelar. Si no, y el vínculo no es este pago, se perdió. |

**Fuera de alcance:** turnos, conteo a ciegas, tolerancias, devoluciones parciales, pagos mixtos, facturación fiscal, integración con la terminal o el banco, y sustituir el `INSERT` directo en `Pagos` y `Visitas`.
