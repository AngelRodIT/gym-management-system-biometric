# Cierre de Turno, Anulaciones y Conciliación de Caja

**Estado:** propuesta de diseño (issue #16). Nada de lo descrito aquí está implementado. Las reglas marcadas **D1–D14** dependen de decisiones del dueño del gimnasio ([sección 1](#1-decisiones-del-dueño)); el resto del documento supone la opción recomendada.

**En pocas palabras:** cada recepcionista abre un turno contando el fondo, cobra dentro de ese turno y al terminar cuenta la caja sin ver antes cuánto debería haber. El sistema compara lo contado con lo cobrado, por medio de pago, y guarda un corte que ya no se puede modificar. Un cobro equivocado nunca se borra: se registra un ajuste que lo compensa, autorizado por un administrador.

---

## 1. Decisiones del dueño

| # | Pregunta | Recomendación | Alternativa y qué implica | Necesaria para |
| :-- | :--- | :--- | :--- | :-- |
| **D1** | ¿Qué medios de pago se aceptan? | Efectivo, Tarjeta y Transferencia, los que ya usa el cobro de planes. También serán obligatorios en las visitas. | Agregar otro (p. ej. depósito) es configuración, pero hay que definir contra qué se concilia. | PR 1 |
| **D2** | ¿Se permite pagar una parte en efectivo y otra con tarjeta? | No en la primera versión: un cobro, un medio. | Permitirlo obliga a separar el pago en partes y cambia el comprobante y la anulación. Conviene decidirlo junto con #60. | PR 1 |
| **D3** | ¿Cuántas cajas de efectivo hay y quién responde por cada una? | Una caja y un solo responsable por turno. Si cambia la persona, se cierra y se abre otro turno. | Varias personas en un turno evita cortes intermedios, pero un faltante ya no se puede atribuir a nadie. | PR 2 |
| **D4** | ¿Puede un administrador cobrar en el turno de otra persona? | Sí. El corte muestra sus cobros por separado. | Prohibirlo obliga a hacer relevo hasta para cubrir unos minutos. | PR 2 |
| **D5** | ¿Con cuánto fondo empieza la caja? | Monto fijo de **$500**, que se cuenta al abrir. El resto se entrega al cerrar. | Fondo variable: funciona igual, pero es más difícil notar faltantes entre turnos. | PR 3 |
| **D6** | ¿Quien cierra ve el total esperado antes de contar? | No. Primero captura lo contado, luego ve la diferencia y puede recontar **una** vez. Ambos conteos quedan guardados. | Mostrarlo es más rápido, pero permite «cuadrar» el conteo con lo esperado. | PR 3 |
| **D7** | ¿Qué diferencia requiere explicación? | Más de **$20** exige motivo y revisión del administrador. Cualquier diferencia se registra. Ninguna impide cerrar. | Impedir el cierre deja la recepción sin poder cobrar por un error de conteo. | PR 3 |
| **D8** | ¿Quién autoriza anulaciones, devoluciones y correcciones de medio? | Solo un administrador, escribiendo su usuario y contraseña en el puesto o desde su propia sesión. Recepción solo las solicita. | Permitir a recepción anular cobros de su propio turno es más ágil, pero deja abierta la vía de cobrar, anular y quedarse el efectivo. | PR 4 |
| **D9** | ¿Hasta cuándo se devuelve un pago y por cuánto? | Hasta **7 días**, siempre por el total. Si el socio ya asistió, el sistema avisa y decide el administrador, que también puede pasar del plazo con motivo. | Las devoluciones parciales exigen una regla de cálculo por días usados. | PR 4 |
| **D10** | ¿Por qué medio se devuelve? | Por el mismo con el que se pagó. En tarjeta, primero se cancela en la terminal y luego se registra. | Devolver en efectivo un pago con tarjeta descuadra ambos medios y es una vía conocida de fraude. | PR 4 |
| **D11** | ¿Qué pasa con la membresía al anular o devolver? | Vuelve a la vigencia que el socio tenía antes de ese pago. | Conservarla como cortesía queda disponible, solo con elección explícita del administrador y motivo. | PR 4 |
| **D12** | ¿Quién puede sacar o meter efectivo durante el turno (retiros, gastos, cambio)? | Solo con autorización de un administrador y motivo. | Permitir gastos menores a recepción hasta un tope, p. ej. $200. | PR 4 |
| **D13** | ¿Puede recepción registrar un cobro con fecha distinta a hoy? | No. Solo un administrador, y el corte lo señala. Hoy cualquier operador puede cambiar la fecha. | Mantenerlo libre: caja y reportes diarios no coincidirán cuando se use. | PR 2 |
| **D14** | ¿Quién revisa y exporta los cortes? | El administrador revisa y exporta todos. Recepción solo ve e imprime los suyos. El archivo lleva el usuario del operador y ningún dato de socios ni visitantes. | Quitar también el usuario del operador, si el archivo va a salir del gimnasio. | PR 3 |

**Por confirmar con recepción** (no cambia el diseño): horarios de relevo, si la terminal emite un total por turno, cómo se comprueba hoy una transferencia y si la impresora servirá para el corte.

---

## 2. Situación actual

Revisado en `main` (`62c1880`). Lo que condiciona el diseño:

| Hecho | Dónde | Consecuencia |
| :--- | :--- | :--- |
| `dbo.Visitas` solo guarda nombre, fecha y precio. | [SistemaGimnasio.sql](../database/SistemaGimnasio.sql), [Visitas_conexion.cs](../Gym_System.Core/Gym_System.Core/Visitas_conexion.cs) | Una visita no se puede conciliar por medio ni por operador. Su reintento tampoco es idempotente. **Es el primer cambio necesario.** |
| `Pagos.Fecha` es la fecha que elige el operador; no hay hora de registro en la tabla. | [Miembros_Conexion.cs](../Gym_System.Core/Gym_System.Core/Miembros_Conexion.cs) (`RegistrarPagoIdempotenteInterno`) | El turno no puede deducirse de la fecha. El movimiento de caja necesita su propia hora del servidor. |
| El cobro modifica la vigencia del socio, pero solo guarda la nueva, no la anterior. | `Pagos.VigenciaInicioHistorico` / `VigenciaFinHistorico` | Hoy no se puede deshacer un cobro con exactitud. |
| «Anular cobro pendiente» cancela una **referencia que nunca se cobró**. | `usp_ReferenciaCobro_Anular`, [COMPROBANTES.md](COMPROBANTES.md) | No sirve para anular un cobro confirmado. Conserva su nombre y su función. |
| `Pagos` y `Visitas` son append-only para la aplicación (`DENY UPDATE, DELETE`). | [Configure-SqlLeastPrivilege.sql](../scripts/Configure-SqlLeastPrivilege.sql) | Se mantiene: los ajustes son filas nuevas. |
| La aplicación aún puede hacer `INSERT` directo en `Pagos` y `Visitas`, y los procedimientos de la 007 confían en el operador que reciben (#69). | [OPERADORES_SEGURIDAD.md](OPERADORES_SEGURIDAD.md) §4.2 | Los procedimientos nuevos exigen el token de sesión. Un cobro sin movimiento de caja se detecta y se muestra en el corte. |
| `CobroReferencia.ValidarMonto` admite importes negativos. | `Miembros_Conexion.cs` | Se cierra: un cobro es ≥ 0 y toda salida de dinero va por un ajuste. |
| Los reportes suman `Pagos` + `Visitas` directamente en cada consulta. | [Pagos_conexion.cs](../Gym_System.Core/Gym_System.Core/Pagos_conexion.cs) | Deben restar los ajustes; de lo contrario, Inicio y Pagos mostrarán ingresos ya devueltos. |

---

## 3. Flujo

### 3.1. Estados del turno

```text
            abrir (cuenta el fondo)          iniciar cierre               confirmar corte
 sin turno ─────────────────────────▶ ABIERTO ─────────────▶ EN_CIERRE ─────────────────▶ CERRADO
                                         ▲                       │
                                         └───── cancelar ────────┘
```

- Hay como máximo un turno sin cerrar por caja.
- `EN_CIERRE` detiene cobros y ajustes para que el total esperado no cambie mientras se cuenta el dinero.
- `CERRADO` es definitivo. Un error descubierto después se corrige con un ajuste en el turno que esté abierto.

### 3.2. Abrir

1. Tras iniciar sesión, si no hay turno abierto, la pantalla ofrece **Abrir turno**. Se puede usar el resto del sistema, incluido el acceso por huella; solo quedan bloqueados los cobros.
2. El operador cuenta el efectivo y captura el fondo. Si no coincide con lo que dejó el corte anterior, el sistema lo avisa y guarda la diferencia en el turno nuevo.

### 3.3. Cobrar

La pantalla de cobro de planes no cambia. Visitas añade el selector de medio, obligatorio y sin valor preseleccionado. En la misma transacción que ya valida la sesión, el servidor:

1. comprueba que el turno esté `ABIERTO` y que el operador pueda cobrar en él;
2. guarda el pago o la visita;
3. guarda el movimiento de caja, tomando el importe y el medio de la fila recién creada, no de los parámetros;
4. guarda la auditoría.

Si algo falla, no queda nada guardado. Un reintento con la misma referencia devuelve el cobro original y no crea otro movimiento, aunque su turno ya esté cerrado.

### 3.4. Corregir un cobro

| Situación | Operación | Efecto en caja | Membresía |
| :--- | :--- | :--- | :--- |
| Se cobró por error (duplicado, socio o plan equivocado) y **su turno sigue abierto** | **Anulación** | − total, mismo medio | Se restaura |
| Hay que regresar el dinero y **su turno ya cerró** | **Devolución** | − total en el turno abierto **hoy** | Se restaura |
| Se eligió mal el medio de pago | **Corrección de medio** | − total en el medio equivocado, + total en el correcto | Sin cambios |
| El cobro quedó sin confirmar por una falla | *Anular cobro pendiente* (ya existe) | Ninguno: nunca hubo cobro | Sin cambios |

El sistema elige entre anulación y devolución según el turno del cobro. Pasos comunes:

1. Recepción abre el comprobante, pulsa **Solicitar ajuste**, elige una categoría y escribe el motivo.
2. La pantalla muestra el cobro original, cuánto dinero sale y de qué medio, y la vigencia antes y después.
3. El administrador se autentica **en ese diálogo**. La sesión del recepcionista sigue activa y la autorización sirve para esa única operación.
4. El ajuste recibe folio (`AJU-000001`). El comprobante original se conserva y, al reimprimirlo, muestra `ANULADO`, `DEVUELTO` o `MEDIO CORREGIDO` con ese folio.

**Un cobro se anula o devuelve una sola vez.** Después de corregir el medio todavía se puede anular; entonces la salida se hace en el medio ya corregido. Se admite una corrección de medio por cobro.

### 3.5. Cerrar

1. **Iniciar cierre.** Si el puesto tiene un cobro sin resolver, primero hay que verificarlo.
2. **Contar sin ver el esperado.** Se captura el efectivo contado, el total de la terminal y las transferencias comprobadas. Una ayuda en pantalla suma billetes y monedas; solo se guarda el total.
3. **Ver la diferencia.** Se puede recontar una vez. Si supera la tolerancia, se pide un motivo.
4. **Confirmar.** Se indica cuánto queda como fondo; lo demás es la entrega. El sistema guarda el corte, asigna folio (`CORTE-000001`) y ofrece imprimirlo.
5. **Revisar.** El administrador ve los cortes pendientes y añade su revisión, sin alterar el corte.

### 3.6. Fórmulas

Para cada medio de pago:

```text
Esperado(medio)    = Fondo inicial (solo efectivo)
                   + cobros
                   − anulaciones y devoluciones
                   ± correcciones de medio
                   + entradas − retiros (solo efectivo)

Diferencia(medio)  = Declarado − Esperado        (negativa: falta; positiva: sobra)
Entrega            = Efectivo contado − Fondo que queda
Ingreso neto       = Cobros − anulaciones − devoluciones
```

Los retiros, las entradas y el fondo no son ingresos ni gastos del reporte: solo mueven efectivo.

---

## 4. Corte de ejemplo

Datos ficticios. Es el caso de referencia para las pruebas automatizadas y para la validación con recepción.

**Turno 12 · caja RECEPCION · operador `recepcion1` · fondo $500.00**

| Hora | Folio | Tipo | Concepto | Medio | Importe |
| :-- | :-- | :-- | :-- | :-- | --: |
| 07:00 | TURNO-000012 | FONDO_INICIAL | Fondo contado | Efectivo | 500.00 |
| 07:15 | COMP-000101 | COBRO_PLAN | Trimestral | Efectivo | 1,200.00 |
| 07:40 | VIS-000031 | COBRO_VISITA | Visita | Efectivo | 60.00 |
| 08:05 | COMP-000102 | COBRO_PLAN | Mensual | Tarjeta | 450.00 |
| 08:30 | COMP-000103 | COBRO_PLAN | Trimestral | Transferencia | 1,200.00 |
| 09:10 | VIS-000032 | COBRO_VISITA | Visita | Efectivo | 60.00 |
| 09:20 | COMP-000104 | COBRO_PLAN | Mensual | Efectivo | 450.00 |
| 09:24 | AJU-000001 | ANULACION | Anula COMP-000104 (duplicado) | Efectivo | −450.00 |
| 10:00 | COMP-000105 | COBRO_PLAN | Mensual | Efectivo | 450.00 |
| 10:03 | AJU-000002 | CORRECCION_MEDIO | Corrige COMP-000105 | Efectivo | −450.00 |
| 10:03 | AJU-000002 | CORRECCION_MEDIO | Corrige COMP-000105 | Tarjeta | 450.00 |
| 11:30 | AJU-000003 | DEVOLUCION | Devuelve COMP-000090 (turno 10) | Efectivo | −450.00 |
| 12:00 | MOV-000001 | RETIRO | Pago a proveedor | Efectivo | −200.00 |

**Conciliación**

| Concepto | Efectivo | Tarjeta | Transferencia | Total |
| :-- | --: | --: | --: | --: |
| Fondo inicial | 500.00 | — | — | 500.00 |
| Cobros de planes | 2,100.00 | 450.00 | 1,200.00 | 3,750.00 |
| Cobros de visitas | 120.00 | 0.00 | 0.00 | 120.00 |
| Anulaciones | −450.00 | 0.00 | 0.00 | −450.00 |
| Devoluciones | −450.00 | 0.00 | 0.00 | −450.00 |
| Correcciones de medio | −450.00 | 450.00 | 0.00 | 0.00 |
| Retiros y entradas | −200.00 | — | — | −200.00 |
| **Esperado** | **1,170.00** | **900.00** | **1,200.00** | **3,270.00** |
| Declarado | 1,160.00 | 900.00 | 1,200.00 | 3,260.00 |
| **Diferencia** | **−10.00** | **0.00** | **0.00** | **−10.00** |

- Ingreso neto: 3,870.00 cobrados − 900.00 ajustados = **$2,970.00**.
- Quedan $500.00 de fondo y se entregan **$660.00**.
- Faltan $10.00, dentro de la tolerancia de $20.00: se registran sin exigir motivo.

### 4.1. Exportable

Dos archivos CSV (UTF-8 con BOM, punto decimal e importes sin separador de miles), generados desde el corte guardado:

`CORTE-000012_resumen.csv`

```csv
corte,caja,operador,apertura,cierre,medio,esperado,declarado,diferencia
CORTE-000012,RECEPCION,recepcion1,2026-01-15T07:00:00,2026-01-15T14:00:00,Efectivo,1170.00,1160.00,-10.00
CORTE-000012,RECEPCION,recepcion1,2026-01-15T07:00:00,2026-01-15T14:00:00,Tarjeta,900.00,900.00,0.00
CORTE-000012,RECEPCION,recepcion1,2026-01-15T07:00:00,2026-01-15T14:00:00,Transferencia,1200.00,1200.00,0.00
```

`CORTE-000012_detalle.csv` contiene las filas de la primera tabla:

```csv
corte,fecha_hora,folio,tipo,concepto,folio_original,medio,importe,categoria_ajuste
CORTE-000012,2026-01-15T09:20:00,COMP-000104,COBRO_PLAN,Mensual,,Efectivo,450.00,
CORTE-000012,2026-01-15T09:24:00,AJU-000001,ANULACION,Anulación,COMP-000104,Efectivo,-450.00,DUPLICADO
```

La suma de `importe` por `medio` del detalle es igual a `esperado` del resumen.

- **Nunca se incluye:** nombre, teléfono o identificador del socio, nombre del visitante, huella, referencia GUID ni el motivo en texto libre, donde alguien podría escribir un nombre. El folio basta para consultar el caso dentro del sistema.
- Los textos que empiecen por `=`, `+`, `-` o `@` se neutralizan para que Excel no los ejecute como fórmula; un plan podría llamarse así. Las columnas numéricas no se alteran.

---

## 5. Datos y migraciones

### 5.1. Enfoque

Se añade un **libro de movimientos** (`MovimientosCaja`), append-only y con importes con signo, que solo escriben procedimientos del servidor. `Pagos` y `Visitas` siguen siendo el registro original del cobro. Se prefiere a poner un `TurnoId` en cada tabla porque todo lo que toca la caja queda en un solo lugar, y el corte es una suma.

No se usan triggers sobre `Pagos`: el cobro usa `OUTPUT INSERTED` sin `INTO`, que SQL Server rechaza (error 334) si la tabla tiene triggers habilitados.

### 5.2. Migración 010 — datos que hoy se pierden

Conviene integrarla pronto: solo los cobros posteriores a ella podrán deshacerse con exactitud.

| Tabla | Cambio |
| :--- | :--- |
| `Visitas` | `MedioPago NVARCHAR(40)`, `OperadorId BIGINT` (FK), `OperadorUsuario NVARCHAR(50)`, `ReferenciaOperacion NVARCHAR(64)` con índice único filtrado. Admiten `NULL` en filas históricas y un `CHECK ... WITH NOCHECK` los exige en las nuevas, como hizo la 005 con `Pagos`. |
| `Pagos` | `VigenciaInicioPrevia DATETIME`, `VigenciaFinPrevia DATETIME`, `IdMembresiaPrevia BIGINT` (FK) y `VigenciaPreviaCapturada BIT`. Este último distingue «no tenía vigencia» de «no se guardó». |
| `Pagos`, `Visitas` | `CHECK (Monto >= 0)` / `CHECK (precio >= 0)`, `WITH NOCHECK` para no rechazar filas históricas. |

Las visitas históricas **no** se completan con un medio supuesto: aparecen como «Sin medio registrado» y no pertenecen a ningún corte.

### 5.3. Migración 011 — turnos y cortes

**`TurnosCaja`** — única tabla nueva que se actualiza, y solo mediante procedimientos.

| Columna | Notas |
| :--- | :--- |
| `id`, `Caja NVARCHAR(40)` | `Caja` vale `RECEPCION`. Admite más cajas sin otra migración. |
| `ResponsableId`, `ResponsableUsuario` | FK a `Operadores`. |
| `Estado` | `ABIERTO`, `EN_CIERRE` o `CERRADO`. Índice único filtrado sobre `Caja` donde `Estado <> 'CERRADO'`. |
| `FondoInicial`, `FondoAnterior` | Contado al abrir, y lo que dejó el corte previo (`NULL` en el primero). |
| `AbiertoUtc`, `CierreIniciadoUtc`, `CerradoUtc` | Hora del servidor. |

**`MovimientosCaja`** — append-only.

| Columna | Notas |
| :--- | :--- |
| `id`, `TurnoId` | FK. Índice `(TurnoId, MedioPago) INCLUDE (Tipo, Importe)`. |
| `Tipo` | `COBRO_PLAN`, `COBRO_VISITA`, `ANULACION`, `DEVOLUCION`, `CORRECCION_MEDIO`, `ENTRADA`, `RETIRO`. |
| `PagoId`, `VisitaId`, `AjusteId`, `ManualId` | FK; un `CHECK` exige el origen que corresponde al `Tipo`. Índices únicos filtrados: un solo `COBRO_PLAN` por pago y un solo `COBRO_VISITA` por visita. `AjusteId`, `ManualId` y los tipos que dependen de ellos se añaden en la 012, junto con sus tablas. |
| `MedioPago`, `Importe DECIMAL(10,2)` | El `CHECK` de signo admite cero en cobros y en sus reversos (hoy una visita puede costar $0). `ENTRADA` > 0; `RETIRO` < 0. Ambos solo en `Efectivo`. |
| `OperadorId`, `OperadorUsuario` | Quien ejecutó la operación. |
| `FechaHora`, `RegistradoUtc` | Hora local y UTC del servidor, con la misma convención que `Asistencias`. |

**`ConteosCaja`** (append-only): `TurnoId`, `Numero` (1 o 2), `MedioPago`, `Declarado`, operador y hora. Conserva el primer conteo aunque se repita.

**`CortesCaja`** (append-only): `TurnoId` único, `Folio` calculado, `UltimoMovimientoId`, `FondoSiguiente`, `Entrega`, `MotivoDiferencia`, `TipoCierre` (`NORMAL`, `RELEVO`, `ADMINISTRATIVO`), operador que cierra, hora y `RequiereRevision`.

**`CortesCajaMedios`** (append-only): `CorteId`, `MedioPago`, `Esperado`, `Declarado` y `Diferencia` calculada. Incluye todo medio con movimientos o declarado, aunque ya no esté en la configuración.

**`CortesCajaRevisiones`** (append-only): `CorteId`, administrador, hora y nota.

Claves nuevas en `ConfiguracionGimnasio`: `CajaActiva`, `CajaFondoSugerido`, `CajaTolerancia`, `CajaDiasDevolucion`, `CajaPagoIdBase` y `CajaVisitaIdBase`. Las dos últimas guardan el último `id` anterior a la activación, para no señalar como anomalías los cobros previos.

### 5.4. Migración 012 — ajustes

**`AjustesCobro`** (append-only): `Folio` calculado (`AJU-`), `Tipo`, `PagoId` o `VisitaId` (exactamente uno), `Importe`, `MedioOriginal`, `MedioNuevo`, `Categoria` (`DUPLICADO`, `SOCIO_EQUIVOCADO`, `PLAN_EQUIVOCADO`, `MEDIO_EQUIVOCADO`, `CANCELACION_CLIENTE`, `OTRO`), `Motivo`, solicitante, autorizador, hora, `ReferenciaOperacion` única y el resultado sobre la vigencia (`RESTAURADA`, `FIJADA`, `CONSERVADA`, `NO_APLICA`) con sus fechas antes y después.

Dos índices únicos filtrados por cobro: uno para `ANULACION`/`DEVOLUCION` y otro para `CORRECCION_MEDIO`.

**`MovimientosManualesCaja`** (append-only): `Folio` calculado (`MOV-`), `Tipo` (`ENTRADA`/`RETIRO`), `Importe`, `Motivo`, solicitante, autorizador, hora y `ReferenciaOperacion` única.

**`vw_Ingresos`**: une planes, visitas, anulaciones y devoluciones con fecha, importe con signo y tipo. Todos los totales de `Pagos_conexion` pasan a leer de ella. Un ajuste resta en **el día en que se hizo**, por lo que un día ya reportado no cambia. Retiros, entradas y correcciones de medio no aparecen.

### 5.5. Procedimientos

Todos usan `WITH EXECUTE AS OWNER`, reciben el **token** de sesión (nunca un identificador de operador) y lo validan dentro de la transacción con `usp_SesionOperador_ValidarEnTransaccion`. Errores en el rango `50100–50129`, libre hoy.

| Procedimiento | Función |
| :--- | :--- |
| `usp_Caja_AbrirTurno` | Abre el turno; el índice único resuelve dos aperturas simultáneas. |
| `usp_Caja_ObtenerEstado` | Estado del turno. No devuelve el esperado a recepción. |
| `usp_Caja_ExigirTurnoAbierto` | Inicio del cobro: valida el turno y lo mantiene bloqueado hasta el `COMMIT`. |
| `usp_Caja_RegistrarCobro` | Crea el movimiento leyendo la fila de `Pagos` o `Visitas`; comprueba que la registró el operador del token. |
| `usp_Caja_IniciarCierre`, `usp_Caja_CancelarCierre` | Cambian entre `ABIERTO` y `EN_CIERRE`. |
| `usp_Caja_RegistrarConteo` | Guarda el conteo y solo entonces devuelve las diferencias. |
| `usp_Caja_ConfirmarCorte` | Calcula y guarda el corte. Repetirlo devuelve el mismo corte. |
| `usp_Caja_RevisarCorte`, `usp_Caja_ObtenerCorte` | Revisión y lectura para pantalla, impresión y CSV. |
| `usp_Caja_AjustarCobro` | Anula, devuelve o corrige el medio, con token de solicitante y de autorizador. |
| `usp_Caja_MovimientoManual` | Entrada o retiro, también con dos tokens. |
| `usp_Caja_Activar` | Solo DBA: guarda las bases y enciende el control de turnos. |

### 5.6. Concurrencia

- **Orden de bloqueo:** `Operadores → SesionesOperador → TurnosCaja → Miembros → Pagos/Visitas → MovimientosCaja`. Extiende el orden actual. Con dos tokens se valida **primero el del administrador**, igual que al editar cuentas, para evitar interbloqueos. Si ambos son la misma persona, se valida un solo token.
- **Cobro contra cierre:** el cobro toma un bloqueo compartido sobre la fila del turno (`REPEATABLEREAD, ROWLOCK`, efectivo también con RCSI) y lo mantiene hasta el `COMMIT`. El cierre actualiza esa fila, así que espera a los cobros en curso y rechaza los siguientes. Ningún cobro queda fuera del corte.
- **Salidas de efectivo:** toman `UPDLOCK` sobre el turno, por lo que dos salidas simultáneas no pueden gastar el mismo saldo.

### 5.7. Restaurar la vigencia

El ajuste bloquea al socio y compara su vigencia actual con la que otorgó el cobro:

| Caso | Resultado |
| :--- | :--- |
| Es el último cobro que aplicó vigencia, coincide y se guardó la vigencia previa | `RESTAURADA`: vuelven inicio, fin y plan anteriores. Si no había, quedan en `NULL` y el socio, `Inactivo`. |
| Hay una renovación posterior, o el cobro es anterior a la migración 010 | El administrador elige: `FIJADA`, con una nueva fecha de fin propuesta y no posterior a la actual, o `CONSERVADA`. También puede ajustar primero la renovación. |
| El socio fue dado de baja, es una visita o un asiento sin vigencia | `NO_APLICA`. |

La vigencia **solo se toca aquí y en el cobro**. La carga de asistencia por contingencia reconstruye la vigencia desde `Pagos` (`VigenciaHistorica`, [Asistencia.cs](../Gym_System.Core/Gym_System.Core/Asistencia.cs)). Si algún cobro del socio fue anulado o devuelto, debe responder `Inconsistente` y dejar la entrada «a revisar», no darla por válida.

---

## 6. Permisos y auditoría

### 6.1. Permisos en Core

| Operación | Permiso nuevo | `recepcion` | `admin` |
| :--- | :--- | :---: | :---: |
| Abrir, contar y cerrar el turno propio; ver e imprimir sus cortes | `OperarTurnoCaja` | Sí | Sí |
| Cerrar un turno ajeno por relevo ([6.3](#63-turno-sin-cerrar)) | `OperarTurnoCaja` | Sí, señalado | Sí |
| Cobrar en un turno ajeno | `CobrarEnTurnoAjeno` | No | Sí |
| Cobrar con fecha distinta a hoy | `CobrarFechaDistinta` | No | Sí |
| Autorizar anulación, devolución o corrección de medio | `AutorizarAjusteCobro` | No (solicita) | Sí |
| Autorizar entradas y retiros | `AutorizarMovimientoCaja` | No (solicita) | Sí |
| Ver, revisar y exportar todos los cortes | `RevisarCortes` | No | Sí |

No se crea un rol nuevo de encargado. Si el dueño quiere delegar autorizaciones sin entregar una cuenta de administrador, será un cambio aparte de roles.

### 6.2. Autorización en el puesto

- El diálogo abre una sesión del administrador con `usp_SesionOperador_Abrir`, con la misma protección contra intentos repetidos que el inicio de sesión. La usa para una operación y la cierra, también si falla.
- **No** reemplaza a `SesionOperador.Actual`. Hoy `ServicioOperadores` inicia siempre la sesión local, por lo que hace falta separar la apertura en el servidor de ese paso.
- Se guardan solicitante y autorizador. Si el dueño trabaja solo y es ambos, se permite y el corte lo marca como «autorizado por quien lo solicitó».

### 6.3. Turno sin cerrar

Si quien abrió se fue sin cerrar, la siguiente persona no puede cobrar en ese turno, pero sí hacer un **cierre por relevo**: cuenta la caja, el corte queda a nombre del responsable original, registra a quien contó y siempre requiere revisión. Así, una ausencia no deja la recepción detenida.

### 6.4. Permisos SQL

Para `rl_GymAppRuntime`, en todas las tablas nuevas: `SELECT` y `DENY INSERT, UPDATE, DELETE`. Excepción: también `DENY SELECT` en `TurnosCaja`, `MovimientosCaja`, `ConteosCaja`, `CortesCaja`, `CortesCajaMedios` y `CortesCajaRevisiones`, para que el esperado se obtenga solo por procedimiento. `GRANT EXECUTE` en los procedimientos de caja, salvo `usp_Caja_Activar`.

**Límite conocido:** el conteo a ciegas evita ajustes por comodidad, no a alguien decidido. Recepción puede sumar sus propios comprobantes, y el login SQL de la aplicación conserva la lectura de `Pagos` y `Visitas`.

### 6.5. Auditoría

Categoría nueva `CAJA`, escrita por el procedimiento en la misma transacción:

`CAJA_TURNO_ABRIR`, `CAJA_CIERRE_INICIAR`, `CAJA_CIERRE_CANCELAR`, `CAJA_CONTEO`, `CAJA_CORTE_CONFIRMAR`, `CAJA_CORTE_REVISAR`, `CAJA_CORTE_EXPORTAR`, `CAJA_COBRO_ANULAR`, `CAJA_COBRO_DEVOLVER`, `CAJA_MEDIO_CORREGIR`, `CAJA_ENTRADA`, `CAJA_RETIRO`.

- En los ajustes, el operador del evento es quien autoriza; el detalle incluye `SolicitanteId`, folios, importe y medio. No se escriben nombres de socios ni visitantes.
- Un intento sin permiso se registra como `PERMISO_DENEGADO`, igual que hoy.

---

## 7. Casos límite

| Caso | Comportamiento |
| :--- | :--- |
| Dos puestos abren turno a la vez | Uno lo abre; el otro recibe el turno existente. |
| Se pierde la conexión al confirmar el corte | Al reintentar se devuelve el corte ya guardado. |
| Se pierde la conexión en un ajuste | Se reintenta con la misma referencia; no sale dinero dos veces. |
| Cobro de resultado incierto al cerrar | El puesto exige verificarlo antes. Las referencias emitidas durante el turno que no se pagaron ni anularon, incluidas las de otros puestos o las perdidas al reiniciar, aparecen como aviso en el corte. |
| La sesión se bloquea por inactividad | El turno sigue abierto. En `EN_CIERRE`, el cierre continúa al volver a entrar. |
| El turno cruza la medianoche | Es un solo turno. Los reportes diarios separan por fecha y el corte no. |
| Turno abierto más de 16 horas | Aviso al iniciar sesión; no se cierra solo, porque nadie contó el dinero. |
| Falta efectivo para devolver o retirar | Se rechaza. Primero se registra una entrada autorizada. |
| Tarjeta: la terminal cancela, pero falla el registro | Se reintenta el registro. Si se cierra antes, el corte muestra la diferencia. |
| La terminal no da un total por turno | Se suman los vouchers. «No declarado» no equivale a cero: exige motivo y revisión. |
| Transferencia aún sin reflejarse en el banco | Se declara solo lo comprobado; la diferencia queda para revisión. |
| Caída de SQL Server | No se puede cobrar ni cerrar en el sistema. Se anota en papel y se captura **antes** de cerrar el turno. |
| Cobro capturado con otra fecha | Entra a la caja del turno en que se captura, y al reporte del día indicado. El corte lo señala. |
| El plan se retira después del cobro | El ajuste usa los datos históricos del pago. |
| Se da de baja al socio y luego se devuelve | Se devuelve el dinero; la vigencia es `NO_APLICA`. |
| Cobro sin movimiento de caja (versión anterior o SQL directo) | Aparece como «cobro sin turno» en el siguiente corte, obliga a revisarlo y no se suma en silencio. |
| Se cobran varios periodos en una operación (#60) | Compatible: es un solo pago y se restaura la vigencia previa completa. |
| Se desactiva la cuenta del responsable con turno abierto | Cierre por relevo o administrativo. |
| Se restaura un respaldo | Los turnos vuelven al momento del respaldo. Hay que contar la caja y contrastarla con los cortes impresos posteriores. |

---

## 8. Criterios de aceptación

**Del issue #16**

- [ ] El dueño respondió D1–D14 y las respuestas quedaron registradas en este documento.
- [ ] El corte de la [sección 4](#4-corte-de-ejemplo) se reproduce en SQL Server con los mismos totales por medio.
- [ ] La suma del detalle exportado coincide con el esperado del resumen, y ninguno de los dos archivos contiene datos de socios o visitantes.

**De la implementación**

- [ ] Todo cobro nuevo, de plan o visita, tiene medio, operador y exactamente un movimiento en un turno.
- [ ] Un cobro que compite con el cierre queda en el corte o es rechazado; nunca se guarda fuera de él.
- [ ] Ninguna fila de `Pagos` o `Visitas` cambia al ajustar un cobro, y la aplicación no puede modificar ni borrar movimientos o cortes.
- [ ] Repetir una apertura, un cobro, un ajuste o un cierre no duplica nada.
- [ ] Recepción no puede ajustar un cobro ni mover efectivo sin autorización, aunque llame directamente a Core o al procedimiento. Una sesión vencida o revocada tampoco.
- [ ] La vigencia vuelve exactamente a la anterior y el acceso del socio lo refleja de inmediato.
- [ ] Inicio, Pagos y sus gráficos muestran el mismo ingreso neto para el mismo periodo.
- [ ] Las migraciones 010–012 se pueden repetir, conservan los datos y dan el mismo esquema que una instalación nueva.
- [ ] Con `CajaActiva` apagada, los cobros funcionan sin turno.
- [ ] Recepción completa en el puesto un turno, un relevo, una anulación y un corte impreso.

---

## 9. Plan por PRs

Cada PR deja `main` utilizable. El control de turnos permanece apagado hasta el último.

| PR | Contenido | Depende de | Pruebas principales |
| :-- | :--- | :--- | :--- |
| **1. Datos de cobro** | Migración 010. Medio, operador y referencia idempotente en visitas, con su selector. Vigencia previa en cada cobro. Importes no negativos. | D1, D2 | Ampliar `test-visitas.ps1`, `test-cobro-idempotente.ps1` y `test-comprobantes.ps1`. |
| **2. Turnos en el servidor** | Migración 011, procedimientos, permisos, integración con ambos cobros y con `RegistrarPagoHistorial`, y regla de fechas. Sin pantallas y apagado. | PR 1, D3, D4, D13 | `test-caja.ps1` nuevo: concurrencia, permisos con el rol restringido y reintentos. |
| **3. Turno y corte en pantalla** | Abrir, contar, cerrar, relevo, revisión, impresión y CSV. | PR 2, D5–D7, D14 | Corte sin ajustes, contenido del CSV y conteo sin mostrar el esperado. |
| **4. Ajustes en el servidor** | Migración 012, autorización con dos tokens, vigencia, contingencia de asistencia, entradas y retiros, y `vw_Ingresos` en todos los reportes. | PR 2, D8–D12 | Corte de ejemplo completo. Ampliar `test-asistencia.ps1` y `test-ingresos-reportes.ps1`. |
| **5. Ajustes en pantalla** | Solicitud y autorización en el puesto, sello en comprobantes e ingreso neto en Inicio y Pagos. | PR 3, PR 4 | Estados de la interfaz y reimpresión. |
| **6. Puesta en marcha** | Guías de operación y de usuario, procedimiento en papel, ensayo en recepción y activación. Cierra #16. | PR 5 | Lista de validación firmada con recepción. |

Los PR 3 y 4 pueden avanzar en paralelo. Los ajustes deben estar listos antes de activar los turnos: sin ellos, un cobro equivocado no tendría corrección.

**En cada PR con migración** hay que actualizar también `SistemaGimnasio.sql`, `Configure-SqlLeastPrivilege.sql`, `DEPLOYMENT.md`, `ci.yml` y el diagnóstico de `GymPackage.Common.psm1`, que hoy solo reconoce las migraciones 001–005.

**Activación:** actualizar todos los puestos, respaldar, contar la caja con el negocio cerrado, ejecutar `usp_Caja_Activar` y abrir el primer turno. Los números de migración se reservan al empezar cada PR, por si otro trabajo toma antes el 010.

### Fuera de alcance

Facturación fiscal, contabilidad, integración con la terminal o el banco, pagos mixtos, devoluciones parciales, varias monedas y nómina. Retirar el `INSERT` directo de la aplicación sobre `Pagos` y `Visitas` sigue como deuda aparte (#69); este diseño lo detecta, pero no lo sustituye.
