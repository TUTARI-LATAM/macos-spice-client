# Plan de equipo multi-agente y protocolos pendientes

**Fecha:** 2026-11-28  
**Base:** `11c6d1a` (merge de `67be9b1` + `ea732b6`)  
**Objetivo:** cerrar las brechas de protocolo de forma paralela, sin que dos agentes pisen el
mismo código y sin relajar las reglas de seguridad/licencias de `AGENTS.md`.

---

## 1. Punto de partida

- El bug de la CA de Proxmox está corregido y probado:
  - [`ProxmoxClient.connectionFileText`](../Packages/SpiceKit/Sources/Proxmox/ProxmoxClient.swift#L163)
  - test de regresión `spiceproxyCAIsNotDoubleEscaped` en
    [`ProxmoxTests`](../Packages/SpiceKit/Tests/ProxmoxTests/ProxmoxTests.swift#L23)
  - `swift test`: 124 tests pasan.
- `main` ya integra el stack completo de rrosson (`67be9b1`), incluido Ravada, per-head,
  drawing, timing A/V y fixes de ciclos de vida, más el fix de CA.
- La comparación de capacidades está en
  [`docs/COMPARACION-SPICE.md`](COMPARACION-SPICE.md).
- La build de DMG está en [`docs/DMG.md`](DMG.md) y
  [`scripts/make-dmg.sh`](../scripts/make-dmg.sh).

Este plan asume que se autoriza ampliar los no-objetivos de `AGENTS.md` §1 para incluir WebDAV y
folder sharing. Sin esa decisión, el workstream **W** no arranca.

---

## 2. Reglas de coordinación

### 2.1 Una tarea, un dueño, un scope

Cada tarea del tablero compartido lleva:

- `subject`: verbo + objeto (`Implement WebDAV channel`,
  `Add DISPLAY_CONFIG agent message`).
- `description`: contrato, archivos permitidos, criterios de aceptación, fuentes del protocolo.
- `write_scopes`: prefijos de archivos/directorios que el agente puede tocar.
- `blocked_by`: tareas que deben terminar antes.

Reglas:

1. **Un solo agente escribe un archivo a la vez.** Si dos tareas necesitan el mismo archivo, se
   parte el archivo, se secuencia, o el `lead` hace la integración.
2. **Nadie toca fuera de su scope.** Si hace falta un cambio en `Package.swift`,
   `project.pbxproj`, `Info.plist` o workflows, lo hace el rol `build` o el `lead`.
3. **Cambios de protocolo requieren revisión de `wire`.** Cualquier cambio en `SpiceWire`,
   `SpiceAgent` (tipos de mensaje/capacidades), `ChannelType`, `CapabilitySet` o framing pasa por
   el dueño de protocolo antes de mergear.
4. **Cambios de seguridad requieren revisión de `qa` + `lead`.** Nuevos entitlements, file
   access, WebDAV, clipboard y USB son sensibles.
5. **Nada de secretos.** Ni `.vv` reales, ni tickets, ni tokens, ni CA privadas en tests,
   fixtures, logs o capturas.
6. **Licencias.** `spice-protocol` (BSD) se puede transcribir; `spice-gtk`, `spice-common`,
   `vdagent` y `usbredir` son LGPL/GPL: se leen como referencia, **no se copia código**.
7. **Tests primero para el wire.** Cada mensaje/codec nuevo necesita fixture y test de límites.

### 2.2 Flujo de trabajo

```
lead crea tarea (write scopes + blocked_by)
        ↓
agente reclama tarea, crea rama feat/<slug>
        ↓
implementa + tests + docs en su scope
        ↓
abre commit/PR; wire/qa revisan si aplica
        ↓
lead integra en main y ejecuta el build completo
        ↓
build: swift test + xcodebuild + DMG
```

Ramas sugeridas:

- `feat/webdav-channel`
- `feat/webdav-server`
- `feat/clipboard-file-list`
- `feat/agent-display-config`
- `feat/display-per-head`
- `feat/proxmox-proxy-host`
- `feat/proxmox-node-refresh`
- `feat/sasl-auth`
- `feat/migration`
- `feat/usb-isochronous`
- `chore/fork-identity`
- `chore/release-dmg`

### 2.3 Límite de concurrencia

Máximo **4 implementadores activos** + **1 QA** + **lead**:

- 4 ramas abiertas reducen conflictos y hacen revisable cada cambio.
- `wire` no implementa una feature completa en paralelo: revisa y mantiene el contrato.
- `build` se activa al final de cada fase. no en cada PR.

### 2.4 Definición de “terminado”

Una tarea no está terminada hasta que:

- [ ] `swift test` pasa (incluidos los tests nuevos).
- [ ] No hay warnings de Swift en la build de la app.
- [ ] La app compila y (si aplica) conecta contra el entorno de prueba.
- [ ] Hay tests de límites/errores para datos hostiles.
- [ ] Se actualizó la documentación de protocolo/comparación.
- [ ] No se añadieron dependencias sin aprobación.
- [ ] `qa` revisó seguridad y `wire` revisó el contrato de wire.
- [ ] El DMG de la fase se generó y verificó.

---

## 3. Roles

| Rol | Nombre | Misión | Write scope principal | Revisa |
|---|---|---|---|---|
| **Lead / Architect** | `lead` | Prioriza, crea tareas, integra, decide conflictos y no-objetivos | `docs/PLAN-EQUIPO.md`, `AGENTS.md`, merges | Todo |
| **Protocol Core** | `wire` | Dueño de `SpiceWire` + `SpiceAgent`: constantes, framing, caps, codecs | `Packages/SpiceKit/Sources/SpiceWire`, `SpiceAgent`, tests de wire | Cambios de protocolo |
| **Transport & Auth** | `transport` | Link/TLS/proxy/auth, SASL, migración a nivel de conexión | `SpiceTransport`, `SpiceChannels/ChannelConnection.swift`, `ChannelLinker` | `wire` |
| **Display & Video** | `display` | Display channel, códecs, monitors, per-head, renderer | `SpiceChannels/DisplayChannel.swift`, `SpiceCodecs`, `App/Display` | `wire`, `qa` |
| **Agent & Clipboard** | `agent` | vdagent: clipboard, file transfer, display config, file list | `SpiceAgent`, `SpiceChannels/MainChannel.swift` (parte agente), `App/Session/ClipboardController`, `FileTransferController` | `wire`, `qa` |
| **WebDAV / Folder Sharing** | `webdav` | Canal WebDAV + servidor WebDAV local + UI de carpeta | `SpiceChannels/WebDAVChannel.swift` (nuevo), `SpiceWire/PortMessages.swift` (nuevo), `App/Session/FolderShareController.swift` (nuevo) | `wire`, `qa`, `lead` |
| **Devices** | `devices` | USB redirection, ISO, smartcard, isochronous | `USBRedirWire`, `USBHost`, `USBEmulation`, `SpiceChannels/USBRedirChannel.swift`, `SmartcardHost` | `wire`, `qa` |
| **Proxmox** | `proxmox` | API REST, tickets, proxy, nodos, power actions | `Packages/SpiceKit/Sources/Proxmox`, `App/Proxmox`, `SessionController` (parte Proxmox) | `qa` |
| **Build & Release** | `build` | Xcode project, manifests, workflows, DMG, cask | `scripts/`, `.github/workflows/`, `Casks/`, `SpiceClient.xcodeproj`, `Info.plist`, `Package.swift` | `lead` |
| **QA / Security** | `qa` | Tests, fixtures, fuzz, auditoría de seguridad, revisión | `Packages/SpiceKit/Tests`, `App/Tests`, `docs/security` | Todos |

### 3.1 Prompts base

Cada subagente recibe un prompt autocontenido con este esqueleto:

```text
Eres <rol> en el proyecto macos-spice-client.
Lee AGENTS.md, docs/PLAN-EQUIPO.md y docs/COMPARACION-SPICE.md antes de tocar nada.
Tarea: <subject>. Descripción y criterios: <task description>.
Sólo puedes escribir en: <write scopes>. No edites Package.swift, project.pbxproj,
Info.plist ni workflows: pídelo a build/lead.
Respeta Swift 6 strict concurrency, sandbox, TLS estricto y las reglas de licencias.
Entrega: código + tests + actualización de docs. Ejecuta `swift test` y reporta el resultado.
No copies código LGPL/GPL; escribe desde el spec y verifica con fixtures.
```

Reglas específicas:

- `wire`: “no inventes constantes; cita `spice-protocol` en el comentario”.
- `transport`: “nunca añadas un skip de TLS; si el servidor solo ofrece SASL, error tipado”.
- `display`: “los mensajes GL se ignoran; no añadas OpenGL”.
- `agent`: “clipboard solo con ventana activa; límites de tamaño antes de decodificar”.
- `webdav`: “empezar read-only; path traversal y symlinks prohibidos; sandbox bookmarks”.
- `devices`: “isochronous: si no hay hardware, tests simulados y TODO explícito”.
- `proxmox`: “nunca loguear token; timeout/QMP; sin skip TLS”.
- `build`: “no cambies la identidad del fork sin decisión del lead”.
- `qa`: “solo tests y docs de auditoría; no arregles producción sin tarea aparte”.

---

## 4. Protocolos pendientes

Prioridad:

- **P0**: ya resuelto (CA Proxmox).
- **P1**: WebDAV/folder sharing, file list, proxy host, node refresh, identidad del fork.
- **P2**: display config, SASL, migración, opciones `.vv`.
- **P3**: isochronous, CELT, sesiones compartidas.
- **No hacer**: `FILE_XFER` inverso, VP8/VP9, VNC/RDP.

### 4.1 Inventario

| ID | Protocolo / capacidad | Qué falta | Complejidad | Prioridad | Dueño |
|---|---|---|---|---|---|
| W1 | WebDAV channel | Canal `SPICE_CHANNEL_WEBDAV` + mux + eventos de puerto | Alta | P1 | `webdav` |
| W2 | Servidor WebDAV local | Exportar carpeta; PROPFIND/GET/PUT/MKCOL/MOVE/DELETE | Alta | P1 | `webdav` |
| W3 | Folder sharing UI | Elegir carpeta, permisos, bookmarks, estado | Media | P1 | `webdav` + `build` |
| C1 | `CLIPBOARD_FILE_LIST` | Ofrecer archivos del Mac al huésped | Media | P1 | `agent` (bloqueada por W2) |
| P1 | Proxmox proxy host | `proxy=` distinto del host de API | Baja | P1 | `proxmox` |
| P2 | Proxmox node refresh | Resolver nodo tras migración | Baja | P1 | `proxmox` |
| A1 | `DISPLAY_CONFIG` | `color-depth` / `disable-effects` al agente | Baja | P2 | `agent` |
| D1 | ~~Per-head windows~~ | Incluido en el merge (C4) | Media | Hecho | `display` |
| T1 | SASL | `SPICE_COMMON_CAP_AUTH_SASL` | Media/Alta | P2 | `transport` |
| M1 | Migración en vivo | `MIGRATE_BEGIN/SWITCH_HOST/DATA` y reconexión de canales | Alta | P2 | `transport` + `display` |
| V1 | Opciones `.vv` | `disable-channels`, `tls-ciphers`, `unix-path`, `version` | Baja/Media | P2 | `wire`/`transport` |
| U1 | USB isochronous | Webcams/audio USB | Alta | P3 | `devices` |
| A2 | CELT 0.5.1 | Audio legacy | Baja | P3 | `agent` |
| S1 | Sesión compartida | `--shared` / multi-cliente | Baja | P3 | `wire` |

### 4.2 W1/W2 — WebDAV / folder sharing (P1, el más importante)

**Por qué:** es la única forma soportada de que el huésped escriba archivos en el Mac dentro de
SPICE. Sin esto no hay flujo bidireccional de archivos.

**Contrato de wire (verificar en `spice-protocol` y `spice.proto` antes de codificar):**

- `SPICE_CHANNEL_WEBDAV = 10`; el cliente lo enlaza como un canal más al inicio de la sesión.
- Es un canal de puerto: `SPICE_MSG_PORT_INIT` (201) trae el nombre FQDN y el estado
  (`opened`); `SPICE_MSG_PORT_EVENT` (202) informa `OPENED/CLOSED/BREAK`.
- El payload de datos va en `SPICE_MSG_SPICEVMC_DATA` (101).
- El “inner protocol” de `spice-gtk` multiplexa clientes:
  `int64 client_id` (LE) + `uint16 size` (LE) + `size` bytes de WebDAV.
- El servidor WebDAV corre en el cliente; el huésped monta la carpeta con `spice-webdavd`
  (puerto local 9843 en el guest).
- En Proxmox debe estar activo **Foldersharing**; el huésped necesita `spice-webdavd`.

**Plan de implementación:**

1. `wire` + `webdav`: codec `PortMessages` (`PORT_INIT/EVENT`, caps) y tests de framing.
2. `webdav`: `WebDAVChannel` actor, enlazado desde `SpiceSession.openChannels`.
3. `webdav`: mux/demux + límites (clientes concurrentes, tamaño máximo, timeout).
4. `webdav`: servidor WebDAV mínimo (empezar **read-only**: OPTIONS, PROPFIND, GET).
5. `webdav`: escritura (PUT, MKCOL, MOVE, DELETE, COPY) con política de cuotas y conflictos.
6. `webdav` + `build`: `NSOpenPanel` + security-scoped bookmark; sin entitlement nuevo.
7. `qa`: path traversal, symlinks, cliente malicioso, archivos gigantes, cierres abruptos.
8. Prueba real: Proxmox con Foldersharing + Linux `spice-webdavd`; luego Windows.

**Aceptación:**

- El huésped ve la carpeta compartida y puede leer un archivo creado en el Mac.
- El huésped puede crear un archivo y el Mac lo ve (modo lectura/escritura).
- Apagar la sesión cierra clientes y libera la carpeta.
- Sin carpeta elegida, la feature está apagada y no se anuncia el canal.
- `swift test` + build de app sin warnings; DMG de prueba.

**Riesgos:** implementar WebDAV completo es grande; el MVP read-only reduce riesgo. No usar
dependencias sin aprobación; un servidor HTTP/WebDAV mínimo en Swift es viable.

### 4.3 C1 — `CLIPBOARD_FILE_LIST` (P1, después de W2)

- `vd_agent.h` define `VD_AGENT_CLIPBOARD_FILE_LIST` como lista de rutas absolutas dentro del
  servidor phodav, separadas por NUL, con `copy`/`cut` al inicio.
- `spice-gtk` la usa para copiar/pegar archivos **Mac → huésped**: el agente monta el WebDAV y
  traduce a `text/uri-list` u otros targets.
- Requiere W2 (servidor WebDAV + archivos servidos) y soporte en el agente del huésped.
- No existe la dirección inversa; documentarlo, no intentar inventar mensajes.
- Tests: lista vacía, NUL final, rutas con `..`, archivos inexistentes, límite de tamaño.

### 4.4 P1/P2 — Proxmox proxy host y node refresh

- `proxy=` de `spiceproxy` debe poder diferir de `server.host` (reverse proxy/NAT).
- Resolver `vmid` en `cluster/resources` antes de power/reconnect para tolerar migración.
- Añadir tests de servidor simulado; no tocar TLS.
- Write scope: `Sources/Proxmox`, `App/Proxmox`, `SessionController` (solo bloques Proxmox).

### 4.5 A1 — `DISPLAY_CONFIG` (P2)

- `VDAgentDisplayConfig { flags, depth }`:
  `DISABLE_WALLPAPER=1<<0`, `DISABLE_FONT_SMOOTH=1<<1`, `DISABLE_ANIMATION=1<<2`,
  `SET_COLOR_DEPTH=1<<3`.
- Anunciar `VD_AGENT_CAP_DISPLAY_CONFIG`; enviar tras `AGENT_CONNECTED`.
- Mapear `ConnectionProfile.colorDepth`/`disableEffects` y un ajuste de app.
- Tests de flags y depth; sin efectos si el agente no lo soporta.

### 4.6 D1 — Per-head windows (hecho en el merge)

- El stack de rrosson implementa per-head con textura compartida; queda como base para futuras mejoras.
- Antes se abría una ventana por **canal** de display, no por **head** dentro de una superficie.
- Referencia: PR #10 de upstream (no mergeado) y `SPICE_MSG_DISPLAY_MONITORS_CONFIG`.
- Requiere: geometría por monitor, mapeo de puntero por head, resize completo, límites.
- Empezar por el caso Linux (una superficie, varios heads) y dejar Windows (varios canales)
  como está.

### 4.7 T1/M1 — SASL y migración (P2)

- SASL: `SPICE_COMMON_CAP_AUTH_SASL`; el servidor puede ofrecer solo SASL. Sin dependencia
  externa, hay que decidir mecanismo (DIGEST-MD5/SCRAM) y dónde vive el secreto. Bajo valor
  para Proxmox (token/ticket); alto para QEMU/libvirt genéricos. **No empezar sin decisión.**
- Migración: `MIGRATE_BEGIN`, `MIGRATE_SWITCH_HOST`, `MIGRATE_END`, datos por canal; hoy se
  desconecta limpio. Es un workstream grande; posponer hasta que WebDAV/display estén estables.

### 4.8 U1 — USB isochronous (P3)

- `USBRedirWire` responde `usb_redir_inval` a isochronous; `USBHost` no implementa transferencias
  isochronous.
- Necesita hardware real (webcam/audio USB) y pruebas de latencia; no bloquea teclados,
  almacenamiento, lectores ni dongles.
- No prometer soporte hasta tener un dispositivo de prueba.

### 4.9 Lo que no se implementa

- **`FILE_XFER` huésped → Mac:** no existe en el protocolo; el agente no lo soporta. La solución
  es WebDAV/folder sharing.
- **VP8/VP9:** decisión del mantenedor; VideoToolbox no decodifica VP9 4:4:4 y no se añade libvpx.
- **VNC/RDP:** no-objetivos.

---

## 5. Fases y primer sprint

### Fase 0 — Base (hecha)

- [x] Fix CA Proxmox + test.
- [x] Documento de comparación.
- [x] Script DMG + workflow.
- [x] Merge del stack `67be9b1` en `main`.
- [ ] Decidir identidad del fork (bundle ID/cask/URLs).
- [ ] Validar DMG y sesión real de Proxmox sobre el merge.

### Fase 1 — Archivos bidireccionales (P1)

| Tarea | Dueño | blocked_by | Entregable |
|---|---|---|---|
| W1 Port/WebDAV wire codec | `wire` | — | `PortMessages` + tests |
| W2 WebDAV channel + mux | `webdav` | W1 | canal actor + tests |
| W3 WebDAV server read-only | `webdav` | W2 | PROPFIND/GET + tests |
| W4 Folder UI + sandbox | `webdav`+`build` | W3 | carpeta elegible + estado |
| W5 Escritura WebDAV | `webdav` | W3 | PUT/MKCOL/MOVE/DELETE |
| W6 Seguridad WebDAV | `qa` | W3/W5 | path traversal, límites, fuzz |
| C1 Clipboard file list | `agent` | W2/W3 | copiar archivos Mac→guest |
| P1 Proxy host | `proxmox` | — | campo + test |
| P2 Node refresh | `proxmox` | — | resolver vmid + test |
| B1 Identidad fork | `build`+`lead` | — | cask/README/bundle ID |
| B2 Release DMG | `build` | B1 | tag + DMG + checksum |

### Fase 2 — Paridad de protocolo (P2)

- A1 display config.
- V1 opciones `.vv`.
- T1 SASL (solo si se decide).
- M1 migración (solo tras fase 1).

### Fase 3 — Dispositivos y pulido (P3)

- U1 isochronous.
- A2 CELT.
- S1 shared sessions.
- Performance/fuzz continuo.

---

## 6. Tablero compartido propuesto

El `lead` crea estas tareas con `team_task_create`, usando `write_scopes` y `blocked_by`:

| Subject | write_scopes | blocked_by |
|---|---|---|
| Implement WebDAV port codec | `Packages/SpiceKit/Sources/SpiceWire`, `Packages/SpiceKit/Tests/SpiceWireTests` | — |
| Implement WebDAV channel/mux | `Packages/SpiceKit/Sources/SpiceChannels`, `.../Tests/SpiceChannelsTests` | W1 |
| Implement read-only WebDAV server | `Packages/SpiceKit/Sources/WebDAV` (nuevo), tests | W2 |
| Add folder sharing UI | `App/Session`, `App/SpiceClientApp.swift` | W3 |
| Add WebDAV write support | mismo que W2/W3 | W3 |
| Security review WebDAV | `Packages/SpiceKit/Tests`, `docs/security` | W3/W5 |
| Add CLIPBOARD_FILE_LIST | `SpiceAgent`, `App/Session/ClipboardController.swift` | W2/W3 |
| Add Proxmox proxy host | `Packages/SpiceKit/Sources/Proxmox`, `App/Proxmox` | — |
| Refresh Proxmox node | `Packages/SpiceKit/Sources/Proxmox`, `App/Session/SessionController.swift` | — |
| Decide fork identity | `Casks/`, `README.md`, `App/Resources`, project | — |
| Add DISPLAY_CONFIG | `SpiceAgent`, `SpiceChannels/MainChannel.swift`, `App/Session` | — |
| Per-head display windows | `SpiceChannels/DisplayChannel.swift`, `App/Session` | — |

Ejemplo de descripción de tarea:

```text
Subject: Implement WebDAV port codec
Description:
- Añadir SPICE_MSG_PORT_INIT (201), SPICE_MSG_PORT_EVENT (202), SPICE_MSGC_PORT_EVENT (201)
  y el framing del mux WebDAV (int64 client_id LE + uint16 size LE + data).
- Fuente: spice-protocol/enums.h, spice-common/spice.proto, spice-gtk channel-port.c
  (sólo lectura; no copiar código LGPL).
- Tests: init con nombre/opened, evento opened/closed, límites de tamaño, basura.
- No tocar Package.swift ni project.pbxproj: pedirlo a build.
Acceptance: swift test pasa; wire review de lead/wire; sin warnings.
Write scopes: Packages/SpiceKit/Sources/SpiceWire, Packages/SpiceKit/Tests/SpiceWireTests
```

---

## 7. Riesgos y decisiones abiertas

| Riesgo | Impacto | Mitigación |
|---|---|---|
| WebDAV es grande | Puede retrasar todo | MVP read-only, luego escritura |
| Servidor WebDAV casero con bugs | Seguridad | `qa` + fuzz + path traversal tests |
| SASL requiere dependencia | Rompe “SPM only” | Decidir si se implementa o se documenta como no soportado |
| Migración en vivo | Muy alta complejidad | Posponer; hoy se desconecta limpio |
| Isochronous sin hardware | No verificable | No prometer; tests simulados + TODO |
| Fork sin identidad | Cask/release roto | Decidir antes del primer tag |
| Divergencia de upstream | Merges dolorosos | Ramas pequeñas, docs, no tocar wire sin revisión |
| Agentes pisando archivos | Conflictos | write scopes + un dueño + integración lead |

**Decisiones que necesito del mantenedor:**

1. ¿Se autoriza WebDAV/folder sharing (cambio de no-objetivo de `AGENTS.md`)?
2. ¿El fork se publica como app independiente (`com.tutari...`) o se instala encima del original?
3. ¿SASL es prioritario para QEMU/libvirt, o solo Proxmox?
4. ¿La migración en vivo es requisito o “nice to have”?
5. ¿Se acepta un servidor WebDAV nativo en Swift o se permite una dependencia?

---

## 8. Primer arranque recomendado

Si se aprueba WebDAV, arrancar así:

1. `lead` crea W1–W6, C1, P1–P2 en el tablero.
2. `wire` implementa W1 (1–2 días).
3. `webdav` implementa W2/W3 read-only en paralelo con `proxmox` P1/P2.
4. `qa` prepara fixtures y tests de seguridad de W1/W2.
5. `build` resuelve B1 (identidad) y B2 (DMG) mientras tanto.
6. Al cerrar W3: demo con Proxmox + `spice-webdavd`; luego W5 escritura y C1.
7. Fase 2 solo cuando Fase 1 esté integrada y con DMG verificado.

Con eso, el equipo puede trabajar en paralelo sin bloquearse y el usuario obtiene primero lo que
más falta: **archivos en ambos sentidos**.
