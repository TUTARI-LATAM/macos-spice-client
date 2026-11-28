# Revisión completa del código y plan de mejoras

**Commit revisado:** `3914318`  
**Fecha:** 2026-11-28  
**Alcance:** todo el árbol: `Packages/SpiceKit`, `App`, `AppIntegrationTests`, proyecto
Xcode, workflows, scripts, cask y documentación.  
**Método:** cinco revisiones independientes (core, app, seguridad, build/tests, WebDAV)
más verificación de tests y build del paquete.

Los reportes completos, con `file:line`, impacto, fix y esfuerzo, están en
[`docs/review/`](review/):

- [Core SPICE](review/01-core.md) — 15 hallazgos
- [App/Sesión](review/02-app.md) — 14 hallazgos
- [Seguridad](review/03-security.md) — 17 hallazgos
- [Build/tests/release](review/04-build-tests.md) — 13 hallazgos
- [Diseño WebDAV/folder sharing](review/05-webdav.md) — diseño completo
- [QA-01: fixes P0 app/core](review/qa-01.md) — veredicto y hallazgos Q1–Q10
- [QA-02: build/CI/identidad](review/qa-02.md) — veredicto y hallazgos QA2-01–10

### Estado de la iteración P0 (post-QA)

La primera iteración P0 ya está implementada y revisada:

- **A01** atajos de menú: fix + política pura + tests; QA1 encontró que rompía
  `ClientHelpTests` y se corrigió (Q1). **GO condicionado a ejecutar los tests hosted en Xcode.**
- **A02** reconnect: regla neutral `TransportSecurity`, aplicada en todas las ramas; QA1 pidió
  proteger también `caPEM`/`host-subject`, ya corregido (Q3). **GO.**
- **Memoria**: caps por canal + presupuesto de 256 MiB + bounds de decoders; QA1 encontró que
  el bound de ZLIB-GLZ rechazaba RGBA legal, ya corregido con tests positivos (Q2/Q8). **GO.**
- **CI/identidad**: cask/README a TUTARI-LATAM, guard de cask, dry-run sin tag, scheme
  completo, tests hosted en CI y smoke DMG. QA2 dio **GO**; quedan QA2-01..04 corregidos y
  QA2-05/08 como riesgos de primera ejecución.
- **Tests**: 529 tests de paquete pasan en el merge final; se añadieron tests de HTTP CONNECT,
  VVFile, budget de memoria y endpoint security.

Siguen abiertos: Q4 (exposición de `port`/`webdav`), Q5/Q6 (modificadores/atajos extra),
Q10 (presupuesto de decode), CORE-01/02, y la primera ejecución real de CI/Release.

---

## 1. Veredicto

El código está **mejor de lo que sugiere el número de hallazgos**. La implementación del
protocolo es seria: decodificación campo a campo, `WireError` tipados, límites de memoria en
códecs, serials/barreras de canal, tests de canales y códecs con servidores en memoria, y una
política de seguridad TLS/entitlements coherente. La suite de `SpiceKit` pasa: **449 tests**.

Pero hay cuatro bloques que impiden llamarlo “base estable lista”:

1. **CI y distribución están inertes en el fork.** GitHub Actions no ha ejecutado nada, y el
   cask/README siguen apuntando a `pawelwiecaszek`. Un `brew install` desde este repo instala
   el binario upstream 0.1.1, no este fork.
2. **Dos bugs altos de transporte/app.** El proxy Proxmox serializa todos los canales en un
   slot global, y cancelar una tarea de escritura puede cerrar el socket compartido. En la app,
   los atajos propios (⌘,, ⌘O, ⌘0, pantalla completa, Ctrl+Alt+Del) no llegan a los menús
   mientras el display tiene foco; y la reconexión Proxmox puede aceptar un transporte más
   débil que el original sin avisar.
3. **Riesgo de memoria con servidor hostil.** El límite de 128 MiB por mensaje se aplica a ~26
   canales, y varios decodificadores reservan 64–256 MiB a partir de cabeceras pequeñas.
4. **Falta la función que más valor tiene para archivos:** folder sharing WebDAV. Sin ella no
   hay forma de que el huésped escriba en el Mac por SPICE; `FILE_XFER` y el portapapeles solo
   cubren Mac → huésped.

No se encontró ningún **Critical/High de seguridad** que sobreviviera a la verificación. El
riesgo residual de seguridad es **Medio**, concentrado en consentimiento/atribución al abrir
conexiones y en los límites de memoria.

---

## 2. Hallazgos prioritarios

### P0 — hacer primero (días)

| ID | Severidad | Área | Problema | Fix | Esf. |
|---|---|---|---|---|---|
| BT-01 | Crítica | CI | Actions no ejecuta CI/Release; 0 runs; no hay `workflow_dispatch` | Activar Actions, añadir dispatch, conseguir un run verde | S |
| BT-02 | Crítica | Distribución | Cask/README apuntan a upstream; el cask instala 0.1.1 de `pawelwiecaszek` | Cambiar URL/homepage/README al fork; validar checksum antes de commitear el cask | S |
| A01 | Alta | App | El display se traga ⌘,, ⌘O, ⌘0, ⌃⌘F y ⌃⌥⌘⌫; el guest recibe una tecla equivocada | Reservar los chords propios o consultar `NSApp.mainMenu` antes de reenviar | S |
| A02 | Alta | App | La reconexión Proxmox puede aceptar plaintext/`secure-channels` reducido sin aviso | Mover `preservesEncryption` a helper neutral y aplicarlo en todas las ramas de reconnect | S |
| CORE-01 | Alta | Transporte | El target CONNECT se guarda en un slot global; los canales proxied se abren en serie | Target por conexión (`NWProtocolFramer.Options`) o lock solo para el handoff | M |
| CORE-02 | Alta | Transporte | Cancelar una tarea de escritura cancela el `NWConnection` compartido | Escrituras en cola propia del canal; no cancelar el socket desde el caller | M |
| CORE-03 / SEC-02 | Media | Memoria | 128 MiB × ~26 canales; un servidor hostil puede reservar >1 GiB | Límite por tipo de canal + presupuesto agregado por sesión | S |
| SEC-03 | Media | Memoria | LZ4/ZLIB-GLZ/QUIC/JPEG amplifican 64–256 MiB desde cabeceras pequeñas | Validar tamaño declarado contra píxeles/bytes antes de reservar | S |

**Resultado esperado del P0:** CI que realmente corre, un cask que instala este fork, atajos que
funcionan, reconexión sin downgrade y un servidor hostil que no puede agotar la RAM con una
cabecera.

### P1 — estabilidad y limpieza (1–3 semanas)

| ID | Severidad | Área | Problema | Fix | Esf. |
|---|---|---|---|---|---|
| CORE-04 | Media | Ciclo de vida | `SpiceSession` no se teardowna al liberarse | `deinit`/teardown idempotente; cerrar canales y tareas | S |
| CORE-05 | Media | Timeout | Servidor que se cuelga tras el link deja la ventana “connecting” para siempre | Deadline end-to-end de conexión + estado `disconnected` | S |
| CORE-06 | Media | Input | Cola de entrada sin límite pese al comentario que dice que se descarta | Cola acotada + descarte explícito | S |
| CORE-07 | Media | Display | `DRAW_OPAQUE` ignora el brush que envía el servidor | Aplicar brush/ROP como el canvas de referencia + fixture | M |
| CORE-08 | Media | Display | Caché de cursores limitada por entradas: hasta 256 MiB | Presupuesto en bytes + evicción | S |
| A03 | Media | Multi-monitor | Cursor de modo servidor no se dibuja en displays 1–3 | Enviar cursor por display/canal o overlay por head | M |
| A04 | Media | Multi-monitor | Ventana de head cerrada por el usuario se retiene y puede reaparecer | Modelo explícito de ventanas cerradas | M |
| A05 | Media | Sesión | Controlador parado sigue consumiendo eventos y puede armar reconexión | `isStopped` + cancelar tareas en `stop()` | S |
| A06 | Media | Files | Archivos ilegibles se descartan sin mensaje | Error visible y cola con motivo | S |
| A07 | Media | Audio | Fallo de salida de audio solo se loguea | Mostrar error al usuario y estado del playback | S |
| A08 | Media | Render | Renderers/superficies por canal nunca se liberan | Cierre y liberación por canal | S |
| SEC-01 | Media | Seguridad | Watcher de descargas abre `.vv` de atacante sin consentimiento ni atribución | Confirmación/atribución, no robar foco, validar origen | S |
| SEC-04 | Media | Proxmox | Cliente API no cancela redirects mientras lleva el token | Política de no-redirect + aserción de host efectivo | S |
| BT-03/04/05 | Alta | CI | Tests de app/UI no se compilan; scheme solo registra 5/11 suites; Release/DMG nunca se ejecutan | `build-for-testing`/`xcodebuild test`, regenerar scheme, job Release+DMG | M |
| A09 + Ravada | Media | Arquitectura | `MainWindowController` es un god object con Ravada cableado en 11 archivos | Remover Ravada o aislarla; dividir navegación | M |

### P2 — mejoras de producto y protocolo

| Tema | Estado | Recomendación |
|---|---|---|
| **Folder sharing WebDAV** | No implementado | **M9**: M9a read-only + M9b escritura (ver §4) |
| `CLIPBOARD_FILE_LIST` | No implementado | Después de WebDAV; Mac→huésped solamente |
| `DISPLAY_CONFIG` | No implementado | Enviar `color-depth`/`disable-effects` al agente |
| SASL | No implementado | Solo si se necesita QEMU/libvirt sin ticket |
| Migración en vivo | No implementado | Posponer; hoy desconecta limpio |
| USB isochronous | No implementado | Posponer; requiere hardware de prueba |
| Ravada | Incluido por el merge | Remover o aislar; no aporta al flujo Proxmox |

---

## 3. Lo que está bien

- **Protocolo**: constantes y layouts verificados contra `spice-protocol`/`spice.proto`;
  framing mini-header, ACK, PING/PONG, serials y barreras de canal implementados.
- **Seguridad de transporte**: CA del `.vv` como ancla única, `host-subject`, sin skip de TLS,
  `secure-channels` sin downgrade, ticket en memoria y wipe, CONNECT con allow-list.
- **Códecs**: QUIC/LZ/GLZ/ZLIB-GLZ/LZ4/JPEG con tests y límites de superficie/paleta.
- **Tests**: 449 `@Test` en el paquete; tests de canales con servidor en memoria y fixtures
  reales de display.
- **App**: sin force unwraps/`try!`; uso disciplinado de generaciones/tokens contra resultados
  obsoletos en clipboard, file transfer, USB, smartcard y reconnect.
- **Sin dependencias externas ni código LGPL copiado**; entitlements mínimos.

---

## 4. Sincronización de archivos / folder virtual

### 4.1 Recomendación

Sí es viable, y es la función que más falta. La recomendación es implementar **folder sharing
WebDAV en vivo**, no un “sync” de bloque:

1. **M9a — read-only**: montar en el huésped una carpeta elegida por el usuario, en modo lectura.
   Sirve para probar el canal, el mux y el motor HTTP/WebDAV contra Proxmox real.
2. **M9b — escritura**: `PUT`/`MKCOL`/`MOVE`/`COPY` con cuotas, escritura atómica, borrado solo
   de archivos creados por el huésped y consentimiento por sesión. **Este es el MVP real**,
   porque solo lectura no cierra la dirección huésped → Mac.

Un “folder virtual” con espejo/import/export explícito (opción C del diseño) es un producto
distinto: más seguro para datos, pero más complejo y con peor UX. Se puede construir después
sobre el mismo motor WebDAV. Para el usuario que quiere “archivos en ambos sentidos”, el mount
en vivo es lo que ya hace `remote-viewer`.

### 4.2 Cómo funciona

Cadena real:

```text
app del guest / gestor de archivos
  → spice-webdavd (guest, localhost:9843)
  → puerto virtio org.spice-space.webdav.0
  → spice-server anuncia SPICE_CHANNEL_WEBDAV (10)
  → canal SPICE + MINI_HEADER
  → WebDAVChannel (Mac): PORT_INIT/EVENT + mux
  → motor HTTP/WebDAV in-process
  → carpeta elegida con NSOpenPanel (sandbox)
```

Datos verificados:

- `SPICE_CHANNEL_WEBDAV = 10`.
- `SPICE_MSG_PORT_INIT = 201` (`uint32 name_size` + nombre NUL-terminado + `uint8 opened`).
- `SPICE_MSG_PORT_EVENT = 202` (`uint8`; OPENED/CLOSED/BREAK).
- Datos por `SPICE_MSG_SPICEVMC_DATA = 101`.
- Mux WebDAV: `int64 client_id` + `uint16 size` + bytes; `size == 0` cierra ese cliente;
  máximo 65535 por frame.
- Proxmox: opción **Spice Enhancements → Folder Sharing**
  (`spice_enhancements: foldersharing=1`); el huésped necesita `spice-webdavd`.
- Sin Foldersharing no aparece el canal; sin daemon el canal queda `opened=0` y la UI debe decir
  “esperando a `spice-webdavd`”, no fallar la sesión.

### 4.3 Arquitectura propuesta

- Servidor WebDAV **sin socket TCP**: los bytes HTTP llegan por el mux y se pasan a un motor
  in-process por `client_id`. No hace falta `com.apple.security.network.server`.
- Sin entitlement nuevo: se usa la carpeta elegida con
  `com.apple.security.files.user-selected.read-write`.
- Permiso de carpeta **por sesión**; no persistir bookmarks en el MVP. Persistir requiere
  `files.bookmarks.app-scope`, decisión aparte.
- Enlazar el canal `webdav` al inicio de la sesión, aunque todavía no haya carpeta: el ticket
  Proxmox caduca en ~30 s y no se puede enlazar después.
- Fallo del canal WebDAV **nunca** termina la sesión; se degrada a “folder sharing no disponible”.

### 4.4 Límites y seguridad del MVP

- Read-only por defecto; escritura opt-in por sesión.
- Sin `DELETE` de archivos preexistentes; los creados por el huésped pueden ir a la Papelera.
- Sin seguir symlinks; `O_NOFOLLOW`; validación léxica del path; root canónico.
- Máximo 8 clientes HTTP, 32 KiB de headers, 512 MiB por archivo, 4 GiB por sesión, 2.000
  entradas creadas, 5.000 resultados de `PROPFIND`.
- Escritura atómica (temp + rename), cuotas, `507` si no hay espacio.
- Sin autenticación HTTP: el canal SPICE es la frontera de confianza.
- Logs de paths/nombres `.private`; sin rutas reales en logs info.

### 4.5 Esfuerzo y fases

Diseño completo en [review/05-webdav.md](review/05-webdav.md).

| Fase | Contenido | Estimación |
|---|---|---|
| W1 | Codecs `PORT_INIT`/`PORT_EVENT` + mux WebDAV | 2–3 días |
| W2 | Parser HTTP/1.1 + máquina de estados | 3–4 días |
| W3 | `WebDAVChannel` actor, demux, límites, backpressure | 4–5 días |
| W4 | WebDAV read-only + filesystem provider + path policy | 5–6 días |
| W5 | Integración sesión/app/toolbar/Help | 3–4 días |
| W6 | Escritura: PUT/MKCOL/MOVE/COPY, cuotas, atomicidad, Trash | 6–8 días |
| W7 | Seguridad, fuzz, límites, docs | 3–4 días |
| W8 | Aceptación real Proxmox + Linux/Windows | 3–5 días |

**Total: ~30–40 días de ingeniería** para el MVP completo; **20–26** para el bring-up
read-only. Es paralelizable: W1 y W2 son independientes; W4 puede empezar con W2.

### 4.6 Decisiones que necesito

1. **Autorizar el cambio de no-objetivo** de `AGENTS.md` §1 (“WebDAV: design, don't build”) y
   abrir el milestone M9.
2. ¿Read-only primero como milestone interno, o esperar a tener escritura para anunciarlo?
3. ¿Escritura opt-in por sesión (recomendado) o solo lectura en el MVP?
4. ¿Persistir la carpeta entre sesiones? Requiere entitlement de bookmarks; recomendación:
   no en el MVP.
5. ¿Windows write requiere `LOCK`/class 2? Si sí, entra en M9b; si no, documentar Windows
   read-only hasta probarlo.

---

## 5. Plan de mejora

### Fase 0 — “que sea confiable” (2–4 días)

- Activar Actions y añadir `workflow_dispatch`; un run verde de CI.
- Corregir cask/README/identidad del fork (BT-02, BT-09).
- Arreglar atajos (A01) y downgrade de reconnect (A02).
- Límites de memoria por canal + amplificación de decoders (CORE-03/SEC-02/03).
- Tests de regresión para cada fix.

### Fase 1 — “transporte y sesión” (1–2 semanas)

- CORE-01 (proxy por conexión) y CORE-02 (escrituras no cancelables por el caller).
- CORE-04/05/06 (teardown, deadline, cola de input).
- A05/A06/A07/A08 (ciclo de vida, errores visibles, liberación de renderers).
- CI: `build-for-testing`, `xcodebuild test -only-testing:SpiceClientTests`, scheme completo,
  job Release+DMG.

### Fase 2 — “limpieza de producto” (1–2 semanas)

- Decidir Ravada: **remover** (recomendado) o aislar a portal+download. Es ~2.300 líneas de app
  y 2.400 de tests; el flujo Proxmox no la necesita.
- Dividir `MainWindowController` en navegación + settings/help/proxmox.
- A03/A04 multi-monitor, SEC-01 watcher, SEC-04 redirects Proxmox, SEC-05 CA vacía.
- Tests del flujo principal: abrir `.vv`, sesión, toolbar, ended overlay, reconexión;
  Keymap/HotkeyMatcher; head windows; DownloadWatcher; ProxmoxStore.

### Fase 3 — “folder sharing” (6–8 semanas)

- W0 aprobación y W1–W8 de §4.
- M9a read-only → M9b write; aceptación real con Proxmox + `spice-webdavd`.
- Después: `CLIPBOARD_FILE_LIST` (Mac→guest) y `DISPLAY_CONFIG`.

### Fase 4 — paridad opcional

- SASL, migración, USB isochronous, sesiones compartidas. Solo con caso de uso y hardware.

---

## 6. Tests y CI: lo que falta

- **CI actual**: solo `swift test` + Debug build. No compila `AppIntegrationTests` (28 archivos,
  207 tests) ni los 8 UI tests; el scheme solo registra 5 de 11 suites del paquete (~112 tests
  omitidos).
- **Release**: build universal, firma, `lipo` y DMG solo se ejecutan en un tag; nunca se han
  ejecutado en el fork.
- **Tests que faltan** (prioridad): flujo `.vv`→sesión, keymap/hotkeys, lifecycle de
  stop/reconnect, head windows, DownloadWatcher, ProxmoxStore, transporte real
  (CONNECT/TLS), fuzz de límites de memoria.
- **No hay coverage gate ni perf gate**; el benchmark es print-only.

Recomendación inmediata: añadir a CI `xcodebuild build-for-testing` + `xcodebuild test
-only-testing:SpiceClientTests`, regenerar el scheme, y un job Release/DMG con
`make-dmg.sh --skip-tests --archs arm64`.

---

## 7. Conclusión

La base es sólida y el merge del stack de rrosson aporta mejoras reales (per-head, drawing,
timing A/V, ciclos de vida). Lo que falta para un cliente “estable y completo” no es reescribir
el protocolo: es **cerrar los agujeros de CI/distribución, corregir 4 bugs altos, acotar memoria,
limpiar Ravada y añadir folder sharing WebDAV**.

La sincronización de archivos que buscas es viable y encaja en la arquitectura actual. El
camino recomendado es M9a read-only + M9b escritura, con servidor WebDAV in-process y sin
entitlements nuevos. Es un trabajo de 6–8 semanas, pero es la única forma soportada por SPICE
de que el huésped escriba en el Mac.

Los detalles completos de cada hallazgo están en [`docs/review/`](review/).
