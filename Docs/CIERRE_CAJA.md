# Cierre de Caja por Usuario, Cancelaciones y Conciliación

**Estado:** diseño aprobado en lo esencial por el dueño el 27-dic-2026 (issue #16). Nada de lo descrito aquí está implementado todavía.

## Resumen para el dueño

- **No hay turnos.** Cada quien cobra con su cuenta, como hoy, y el sistema lleva la caja de cada usuario. No hay que abrir nada y nada impide cobrar.
- **Hacer el corte.** Cuando el usuario quiera, entra en **Caja** y ve cuánto debería tener en efectivo, tarjeta y transferencia desde su corte anterior. Escribe lo que contó y, si tenía fondo, de cuánto era. El sistema guarda el corte con la diferencia, si la hay.
- **Siempre se puede cerrar.** Una diferencia no bloquea ni obliga a explicar nada; hay un espacio para una nota.
- **Un corte guardado ya no cambia.** Todos los usuarios pueden consultar los cortes.
- **Solo el administrador** cancela un cobro, corrige un medio de pago, registra entradas y retiros de efectivo o cobra con otra fecha.
- **Cancelar un cobro** devuelve siempre el total, por el mismo medio y hasta 7 días después. La membresía vuelve a la vigencia que tenía antes. El cobro original se conserva, marcado como cancelado.
- **Lo cancelado se resta** de la caja de quien entrega el dinero. Si el dinero salió del cajón de quien cobró, o nunca se recibió, el administrador lo indica y se resta de esa persona.
- **Ventas de productos, membresías y visitas** entran en el mismo corte.

### Por confirmar

1. **Caja por cuenta de usuario** (D3), no por cada inicio de sesión: la sesión se cierra sola por inactividad y al bloquear la pantalla, y habría un corte cada vez. Cada persona necesita su propia cuenta.
2. **Exportar y revisar cortes, solo el administrador** (D14). Los demás los ven dentro del sistema.
3. **De quién se resta una cancelación** (D15): de quien entrega el dinero, con la opción «de la caja de quien cobró».
4. **Los 7 días valen también para las ventas de productos** (D9). Hoy una venta se puede cancelar sin límite de tiempo.
5. **Efectivo, tarjeta y transferencia, y un solo medio por cobro** (D1, D2). No hubo respuesta expresa; se aplica lo recomendado, que es como se cobra hoy.

---

## 1. Decisiones

| # | Regla |
| :-- | :--- |
| **D1, D2** | Efectivo, Tarjeta y Transferencia. Un cobro, un medio. *Por confirmar.* |
| **D3** | Sin turnos: caja por cuenta de usuario. Un corte abarca todo lo suyo desde su corte anterior. *Por confirmar.* |
| **D4** | No aplica: cada cobro cuenta para quien lo hizo. |
| **D5** | Sin fondo fijo. Dato opcional del corte, 0 por defecto. |
| **D6** | Quien cierra ve el total esperado. |
| **D7** | Siempre se puede cerrar. La diferencia se guarda y se muestra; la nota es opcional. |
| **D8** | Cancelar un cobro o corregir su medio: solo el administrador. |
| **D9, D10** | Hasta 7 días naturales desde el día en que se registró, siempre el total y por el mismo medio. *Por confirmar para las ventas.* |
| **D11** | La membresía vuelve a la vigencia que tenía antes ([4.2](#42-la-vigencia-vuelve-a-la-anterior)). |
| **D12** | Entradas y retiros de efectivo: solo el administrador, con motivo. |
| **D13** | Solo el administrador cobra con fecha distinta a hoy. |
| **D14** | Todos ven los cortes. Exportar y revisar, solo el administrador. *Por confirmar.* |
| **D15** | Cancelar una venta también resta por usuario ([4.1](#41-de-qué-caja-se-resta)). *Por confirmar.* |

---

## 2. Situación actual

Revisado en `main` (`8930517`).

| Hecho | Consecuencia |
| :--- | :--- |
| `dbo.Visitas` solo guarda nombre, fecha y precio. Su cobro no es idempotente ([Visitas_conexion.cs](../Gym_System.Core/Gym_System.Core/Visitas_conexion.cs)). | No se sabe quién cobró una visita ni con qué medio. **Es el primer cambio.** |
| `dbo.Pagos` guarda la vigencia que dio el cobro, pero no la anterior. | Hoy no se puede deshacer un cobro con exactitud. |
| `Pagos.Fecha` y `Visitas.fecha` las elige el operador. Ninguna de las dos tablas guarda la hora de registro; `Ventas` y `VentasCanceladas` sí (`RegistradoUtc`). | Hace falta esa hora para saber desde cuándo cuenta la caja. |
| Cualquier operador puede cambiar la fecha del cobro (parte abierta de #78). | Lo cierra D13. |
| Los importes negativos ya se rechazan en Core y en SQL (#84, migración 012). 0 es una cortesía válida. | Resuelto. Un cobro de 0 entra en el corte con importe 0. |
| Emitir y anular una referencia exige el token de sesión (#79, migración 010), y cada paso del cobro exige la sesión de quien lo confirmó (#121). | Un cobro hecho desde la aplicación queda a nombre de quien lo confirmó. |
| **Todo cobro bloquea la fila de su operador hasta el `COMMIT`** (`usp_SesionOperador_VerificarVigente` y `usp_SesionOperador_ValidarEnTransaccion`, `UPDLOCK, HOLDLOCK`). | Cobrar y cortar con la misma cuenta ya se hacen de uno en uno, también en dos puestos. No hacen falta bloqueos nuevos. |
| Un pago puede cubrir varios periodos (#105, migración 014). | Es un solo pago: se cancela completo. |
| La limpieza de socios (#97) borra al socio, pero conserva sus pagos sin vínculo. | El corte no depende del socio. |
| Las ventas (#128, migración 016) guardan medio, operador, hora y referencia. Cancelarlas es solo del administrador y siempre por el total. | Ya sirven para el corte tal como están. |
| `dbo.vw_Ingresos` es la fuente de los totales de Inicio y Pagos, y resta una venta cancelada el día en que se cancela. Algunos desgloses aún leen `Pagos` y `Visitas` directamente ([Pagos_conexion.cs](../Gym_System.Core/Gym_System.Core/Pagos_conexion.cs)). | El corte debe salir de las mismas filas, y esos desgloses también deben restar lo cancelado. |
| `Pagos` y `Visitas` son de solo inserción para la aplicación. | Se mantiene: cancelar o corregir añade filas, nunca modifica el cobro. |

«Anular cobro pendiente» ya existe y es otra cosa: invalida un intento que **nunca se cobró** ([COMPROBANTES.md](COMPROBANTES.md)). Para un cobro confirmado se usa aquí **cancelar**, igual que en las ventas.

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

### 3.2. Qué entra: todo lo que aún no está en un corte

Es la regla central. El sistema **no decide por horas ni por rangos de números**:

- Al cortar se guarda una fila por movimiento en `CortesCajaDetalle`. Un movimiento está **pendiente** si no tiene fila ahí.
- **No se pierde:** lo que no entró en este corte sigue pendiente y entra en el siguiente.
- **No se cuenta dos veces:** un índice único por movimiento impide que esté en dos cortes.
- **No se descuadra:** los totales se suman de las filas recién guardadas, no de una segunda lectura.

```sql
-- Dentro de la transacción, después de validar la sesión (la fila del operador queda bloqueada)
INSERT INTO dbo.CortesCajaDetalle (CorteId, Tipo, OrigenId, MedioPago, Importe /* … */)
SELECT @CorteId, m.Tipo, m.OrigenId, m.MedioPago, m.Importe /* … */
FROM dbo.vw_MovimientosCaja AS m
WHERE m.CajaOperadorId = @OperadorId
  AND m.CorteId IS NULL
  AND m.RegistradoUtc >= @CajaDesdeUtc;   -- instalación de los cortes (3.4)
```

### 3.3. Concurrencia

| Situación | Resultado |
| :--- | :--- |
| Un puesto cobra y otro corta con la misma cuenta | El segundo espera al primero, por el bloqueo del operador que ya existe. El cobro queda completo en este corte o en el siguiente. |
| Entra un movimiento entre ver el esperado y confirmar | La aplicación envía el esperado que mostró. Si ya no coincide, no se guarda nada y se muestra el nuevo para volver a confirmar, igual que cuando cambia un precio en Ventas. |
| Dos cortes de la misma caja a la vez | Uno se guarda. El otro ve que el esperado cambió o choca con el índice único; no guarda nada y vuelve a mostrar el pendiente. |
| Se corta la conexión al confirmar | Se reintenta con la misma referencia y se devuelve el corte ya guardado. |
| El administrador corta la caja de alguien que está cobrando, o resta algo de una caja mientras su dueño la corta | El movimiento entra en este corte o en el siguiente. |

### 3.4. Primer corte

La migración de los cortes guarda su hora en `ConfiguracionGimnasio` (`CajaDesdeUtc`); reejecutarla no la cambia. Solo cuenta lo registrado desde entonces: los cobros anteriores no aparecen en ningún corte. El efectivo que hubiera en el cajón se escribe como fondo del primer corte.

### 3.5. Inmutable

La aplicación solo puede leer las tablas de cortes. Se escriben por procedimiento y ninguno modifica ni borra. Cada corte guarda una copia de los importes, medios y totales. Lo que pase después se ve **junto** al corte, sin alterarlo: «VTA-000014, cancelada después por `admin1`».

---

## 4. Cancelaciones, correcciones y efectivo

| Operación | Cuándo | Efecto en caja | Membresía |
| :--- | :--- | :--- | :--- |
| **Cancelar cobro** (membresía, visita o venta) | Cobro equivocado, duplicado o dinero que se devuelve | − total, mismo medio, hoy | Vuelve a la anterior |
| **Corregir medio** | El cobro es correcto, pero se eligió mal el medio | − total en el medio equivocado, + total en el correcto, en la caja de quien cobró | Sin cambios |
| **Entrada / Retiro** | Mover efectivo que no es un cobro, por ejemplo pagar a un proveedor | ± efectivo en la caja del usuario que se elija | — |

El administrador entra con su propia cuenta; no hay autorizaciones dentro de la sesión de otra persona. Cada cobro se cancela una sola vez y su medio se corrige una sola vez. Tras corregirlo todavía se puede cancelar, por el medio ya corregido. El límite de 7 días vale para ambas operaciones.

### 4.1. De qué caja se resta

Al cancelar, si el cobro es de otra persona, el administrador elige:

- **«De la mía: yo entregué el dinero».** Es la regla general y lo que ya hacen las ventas, que guardan a quien cancela.
- **«De la de `recepcion1`: salió de su cajón o nunca se recibió».**

**Por qué.** La caja de un usuario debe coincidir con el dinero que tiene en la mano. Si el administrador devuelve de su bolsillo, restarlo de quien cobró le inventaría un sobrante. Pero si lo toma del cajón de recepción, o el cobro fue un duplicado que nadie pagó, restarlo del administrador dejaría un faltante en una caja y un sobrante en la otra. Una pregunta cubre los tres casos, sin traspasos entre cajas.

Siempre entra en el corte **pendiente** de esa caja, nunca en uno cerrado. El corte de quien cobró muestra el aviso aunque la resta vaya a otra caja.

Si el cobro ya estaba cortado y se corrige después, el efecto cae en el corte siguiente de quien cobró y compensa la diferencia del anterior: 450 que faltaron en uno sobran en el otro. La suma de sus diferencias queda en lo que de verdad faltó o sobró. Por eso conviene corregir **antes** de confirmar el corte, cuando la pantalla ya muestra la diferencia.

### 4.2. La vigencia vuelve a la anterior

Solo se puede cancelar **el último cobro vigente del socio**. Si después hubo una renovación, se cancela primero esa. Así, restaurar es copiar los valores guardados con el cobro (inicio, fin y plan) y no hay que calcular ni decidir nada.

- Con el socio bloqueado, se comprueba que su vigencia sea la que dio ese cobro. Si no lo es, se rechaza sin cambiar nada.
- El estado Activo o Inactivo se recalcula con la regla de siempre. Quien no tenía vigencia vuelve a quedar sin ella.
- Si el socio ya se eliminó, o es una visita, solo se devuelve el dinero.
- Un cobro sin vigencia anterior guardada no se puede cancelar. Solo afecta a los anteriores al PR 1: si pasan 7 días entre instalar el PR 1 y el PR 6, no queda ninguno dentro del plazo.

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

**Cuadre con Inicio y Pagos:** ingreso neto de `recepcion1` 3,605.00 + `admin1` −40.00 = **$3,565.00**, el total del 15 de enero si nadie más cobró ese día.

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

### 6.1. Una sola fuente

`dbo.vw_MovimientosCaja` reúne pagos, visitas, ventas, cancelaciones, correcciones, entradas y retiros. Cada fila tiene `Tipo`, `OrigenId`, folio, `CajaOperadorId` (a quién le cuenta), quién lo hizo, `RegistradoUtc`, `Fecha`, `MedioPago`, `Importe` con signo y, desde la 020, `CorteId` (vacío si está pendiente).

`dbo.vw_Ingresos` conserva su nombre y sus columnas, pero pasa a ser esa misma vista sin entradas, retiros ni correcciones de medio. Por eso Inicio, Pagos y los cortes **cuadran por construcción**: leen las mismas filas. Para cualquier periodo:

```text
Ingresos en Pagos = ingresos ya en cortes + ingresos por cortar + ingresos anteriores a la caja
```

Un día y un corte no tienen por qué dar lo mismo: Pagos agrupa por `Fecha`, y el corte por lo registrado desde el anterior. Pagos mostrará esos tres importes para comprobarlo.

No hace falta un libro de movimientos aparte ni cambiar cómo se guarda una venta.

### 6.2. Tablas

Todas de solo inserción. Los números de migración son orientativos y se reservan al empezar cada PR; la 017 es de #129.

| Migración | Contenido |
| :-- | :--- |
| **018** Datos de cobro | `Visitas`: `MedioPago`, `OperadorId` (FK), `OperadorUsuario`, `ReferenciaOperacion` con índice único filtrado y `RegistradoUtc`. Obligatorios en las filas nuevas; las históricas quedan vacías, como hizo la 005 con `Pagos`. `Pagos`: `RegistradoUtc`, `VigenciaInicioPrevia`, `VigenciaFinPrevia`, `IdMembresiaPrevia` y `VigenciaPreviaGuardada`, que distingue «no tenía» de «no se guardó». `RegistradoUtc` lo pone SQL Server por defecto. |
| **019** Vista de caja | `vw_MovimientosCaja`, y `vw_Ingresos` sobre ella. |
| **020** Cortes | `CortesCaja`: folio, usuario de la caja, quién lo hizo, hora local y UTC, fondo, nota y referencia única. `CortesCajaMedios`: esperado, contado (admite vacío) y diferencia calculada. `CortesCajaDetalle`: copia de cada movimiento, única por (`Tipo`, `OrigenId`). `CajaDesdeUtc` en la configuración. |
| **021** Efectivo | `MovimientosEfectivo`: folio `MOV-`, usuario de la caja, `ENTRADA` o `RETIRO`, importe > 0, motivo obligatorio, quién, hora y referencia única. |
| **022** Cancelaciones | `CobrosCancelados`: un pago o una visita (único), importe, medio, usuario de la caja, motivo opcional, quién y hora. `VentasCanceladas.CajaOperadorId`: vacío equivale a quien canceló, como hoy. |
| **023** Medio corregido | `CobrosMedioCorregido`: un pago, visita o venta (único), medio anterior y nuevo, importe, usuario de la caja, quién y hora. |
| **024** Revisión | `CortesCajaRevisiones`: corte (único), administrador, hora y nota. |

Las visitas históricas **no** se completan con un medio supuesto.

### 6.3. Procedimientos

Consultar no necesita procedimientos: la aplicación lee la vista y las tablas. Escribir pasa por seis, con las reglas de siempre (`WITH EXECUTE AS OWNER`, token de sesión validado dentro de la transacción, auditoría en la misma transacción). Errores propuestos: `50170–50179`, libres hoy.

| Procedimiento | Función |
| :--- | :--- |
| `usp_Caja_Cortar` | Guarda detalle, totales y corte. Recibe lo contado, el esperado que vio el usuario y la referencia. |
| `usp_Caja_MoverEfectivo` | Entrada o retiro. |
| `usp_Cobro_Cancelar` | Cancela una membresía o visita y restaura la vigencia. Repetirlo no hace nada más. |
| `usp_Venta_Cancelar` (ya existe) | Añade el límite de 7 días y de qué caja se resta. |
| `usp_Cobro_CorregirMedio` | Corrige el medio de cualquier cobro. |
| `usp_Caja_RevisarCorte` | Registra la revisión del administrador. |

Orden de bloqueo: el actual, `Operadores → SesionesOperador → Miembros → Pagos`, y al final las tablas nuevas.

---

## 7. Permisos y auditoría

| Permiso en Core | Qué permite | `recepcion` | `admin` |
| :--- | :--- | :---: | :---: |
| `OperarCaja` | Ver su pendiente, hacer su corte, ver e imprimir todos los cortes | Sí | Sí |
| `CobrarFechaDistinta` | Cobrar con una fecha que no es hoy | No | Sí |
| `AdministrarCaja` | Ver el pendiente de todos y cortar la caja de otro, cancelar, corregir medio, mover efectivo, exportar y revisar | No | Sí |

`CancelarVenta` se mantiene. Los procedimientos de administración vuelven a exigir el rol en el servidor.

- **SQL (`rl_GymAppRuntime`):** `SELECT` en las vistas y tablas nuevas, `DENY INSERT, UPDATE, DELETE` en las tablas y `EXECUTE` en los procedimientos.
- **Auditoría:** `CAJA_CORTE`, `CAJA_ENTRADA`, `CAJA_RETIRO`, `CAJA_REVISAR`, `CAJA_EXPORTAR`, `COBRO_CANCELAR` y `COBRO_CORREGIR_MEDIO`, con folio, importe, medio y usuario de la caja. Sin nombres de socios ni visitantes.
- **Límite conocido:** la aplicación conserva el `INSERT` directo en `Pagos` y `Visitas`, una deuda ya documentada en [OPERADORES_SEGURIDAD.md](OPERADORES_SEGURIDAD.md). Quien tenga el login SQL podría insertar un cobro falso; aparecería como pendiente de ese usuario.

---

## 8. Casos límite

| Caso | Comportamiento |
| :--- | :--- |
| Cobro de resultado incierto al cortar | Se avisa, no se bloquea. Si se guardó, ya está en el pendiente. Si se registra después, entra en el corte siguiente: sobra en este y falta en el otro. |
| El cobro incierto lo termina otra persona | Cuenta para quien lo registra, como hoy. Si el dinero quedó en otro cajón, el administrador registra un retiro y una entrada. |
| Reintentar tras medianoche un cobro de membresía | Vale la fecha del día en que se emitió su referencia, sin permiso de administrador. |
| Usuario desactivado con dinero sin cortar | Su pendiente sigue ahí. El administrador lo ve en la lista y hace el corte. |
| Dos personas usan la misma cuenta | Sus cobros se mezclan en una sola caja. Hay que dar una cuenta a cada persona. |
| Corte sin movimientos | Se permite tras un aviso. |
| Semanas sin cortar | Un solo corte con todo. No hay cierre automático, porque nadie contó el dinero. |
| Cobro capturado con otra fecha | Entra en el corte pendiente y en Pagos en el día indicado. El corte lo señala. |
| Esperado de efectivo negativo | Posible si alguien devolvió dinero que no cobró. Debe anotar como fondo el efectivo del que salió; si no, verá un sobrante. |
| La terminal da un solo total para varios usuarios | Cada quien suma sus vouchers o deja la tarjeta «sin comprobar». |
| Transferencia aún sin reflejarse | Se deja «sin comprobar» o se anota lo que llegó. |
| Cancelación hecha por error | No se deshace. Se vuelve a cobrar. |
| Falta un número de folio | Un corte que no llegó a guardarse puede saltarse un número. No es un corte borrado. |
| Entradas en papel cargadas después (contingencia) | Los cobros cancelados no cuentan como vigencia: la entrada queda «a revisar». |
| Aviso de cobro previo (12 horas) | Muestra el cobro cancelado como tal, para que no impida cobrarlo bien. |
| Cambia el reloj del servidor | No afecta a qué entra en cada corte. |
| Se restaura un respaldo | Los cortes vuelven a ese momento. Se contrastan con los impresos. |

---

## 9. Criterios de aceptación

**Del issue #16**

- [x] Reglas acordadas con el dueño: medios, corte, quién autoriza y conservación del cobro original.
- [ ] Puntos «por confirmar» respondidos.
- [ ] Los dos cortes de la [sección 5](#5-corte-de-ejemplo) se reproducen en SQL Server con los mismos totales. Detalle más fondo = esperado, y los CSV no contienen datos de socios ni visitantes.

**De la implementación**

- [ ] Toda visita nueva tiene medio, operador y hora. Repetir su referencia no la cobra dos veces.
- [ ] Con dos puestos cobrando y cortando a la vez con la misma cuenta, cada movimiento termina en exactamente un corte o pendiente.
- [ ] Repetir un corte, una cancelación o un movimiento de efectivo no duplica nada.
- [ ] Una cancelación posterior no cambia ni una columna de un corte guardado, y la aplicación no puede modificarlo.
- [ ] Ninguna diferencia ni cobro incierto impide cortar. Sin cortar, se puede seguir cobrando.
- [ ] Recepción no puede cancelar, corregir, mover efectivo, exportar ni cobrar con otra fecha, aunque llame directamente a Core. Los procedimientos rechazan también una sesión vencida o sin rol.
- [ ] Cancelar deja inicio, fin y plan del socio exactamente como estaban, y el acceso lo refleja de inmediato.
- [ ] Para el mismo periodo, los totales y desgloses de Inicio y Pagos coinciden, y son iguales a lo cortado más lo pendiente más lo anterior a la caja.
- [ ] El primer corte no incluye cobros anteriores a la instalación.
- [ ] Reejecutar cualquier migración conserva los datos y no devuelve una vista o un procedimiento a una versión anterior.
- [ ] Recepción completa en el puesto un corte con venta, una cancelación y una impresión.

---

## 10. Plan por PR

Cada PR se puede integrar y usar sin los siguientes. No hay interruptor de activación: la caja empieza al instalar los cortes.

| PR | Contenido | Qué aporta por sí solo |
| :-- | :--- | :--- |
| **1. Datos de cobro** | Migración 018. Medio (sin preselección), operador y referencia idempotente en visitas; vigencia previa y hora de registro en cada cobro. | Se sabe quién cobró cada visita y cómo, y no se duplica al reintentar. Empieza a guardar lo que permitirá deshacer un cobro. **Urge:** esos datos no se recuperan después. |
| **2. Fecha de cobro** | D13, sin migración. | Recepción solo cobra con fecha de hoy. Termina #78. |
| **3. Mi caja de hoy** | Migración 019 y pantalla **Caja** de solo lectura: lo de hoy por medio. Cada quien ve lo suyo; el administrador, lo de todos. | Ya se puede comparar el cajón con el sistema. |
| **4. Corte** | Migración 020: cortar, historial, aviso de lo cancelado después e impresión. La pantalla pasa de «hoy» a «desde tu último corte». | Cierre de caja completo, con ventas canceladas incluidas. |
| **5. Entradas y retiros** | Migración 021. | El efectivo que sale a un proveedor deja de aparecer como faltante. |
| **6. Cancelar cobros** | Migración 022: membresías y visitas, vigencia anterior, de qué caja se resta y 7 días también en ventas. Sello en el comprobante y resta en todos los reportes, la exportación trimestral, la contingencia y el aviso de cobro previo. | Un cobro equivocado ya tiene arreglo. |
| **7. Corregir medio** | Migración 023. | Tarjeta y efectivo cuadran sin cancelar el cobro. |
| **8. Revisión y exportación** | Migración 024, CSV y cuadre con los cortes en Pagos. | El administrador concilia y archiva. |

- **Orden:** 1 → 3 → 4 y, después, 5, 6 y 8 en cualquier orden; 7 va tras el 6. El 2 es independiente.
- **Pruebas:** `test-visitas.ps1` y `test-cobro-idempotente.ps1` en el 1 y el 2; un `test-caja.ps1` nuevo desde el 3, con el corte de ejemplo y las pruebas con dos puestos en el 4; `test-ventas.ps1`, `test-ingresos-reportes.ps1` y `test-asistencia.ps1` en el 6.
- **Cada PR con migración** actualiza también `SistemaGimnasio.sql`, `Configure-SqlLeastPrivilege.sql`, `ComprobacionMigraciones.cs`, `GymPackage.Common.psm1`, `ci.yml` y `DEPLOYMENT.md`, y protege las migraciones anteriores para que reejecutarlas no degrade lo nuevo, como ya hacen la 006 y la 008. En el 3, eso incluye `vw_Ingresos` en la 016.
- **Instalación:** respaldar y actualizar la base y todos los puestos a la vez. Desde el PR 1, una aplicación anterior no podrá registrar visitas.
- **Documentación:** cada PR actualiza [GUIA_DE_USO.md](GUIA_DE_USO.md), y el 4, la sección «Pendiente» de [VENTAS.md](VENTAS.md).
- **Cierre de #16:** ensayo en recepción tras el PR 8.

**Fuera de alcance:** turnos, conteo a ciegas, tolerancias, devoluciones parciales, pagos mixtos, facturación fiscal, integración con la terminal o el banco, y sustituir el `INSERT` directo en `Pagos` y `Visitas`.
