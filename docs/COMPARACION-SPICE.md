# Comparación con SPICE upstream y alcance de este fork

**Fecha de la auditoría:** 2026-11-28  
**Commit auditado:** `11c6d1a` (merge de `67be9b1` + `ea732b6`)  
**Alcance:** cliente nativo de macOS de este repositorio frente al cliente oficial de referencia
(`remote-viewer` / `spice-gtk`), el protocolo `spice-protocol` y la integración con Proxmox VE.

---

## 1. Resumen ejecutivo

Este proyecto **no es un fork de `spice-gtk`**: es una reimplementación nativa en Swift del
protocolo SPICE, con renderizado Metal y una app SwiftUI/AppKit. Por eso la comparación útil no
es un diff de código, sino una **matriz de capacidades** frente al cliente oficial.

Conclusión rápida:

- **Paridad alta** en lo esencial: pantalla, códecs de imagen, vídeo H.264/H.265, teclado/ratón,
  cursor, audio, portapapeles de texto/imágenes, USB redirection, ISO, smartcard, TLS, proxy
  HTTP CONNECT y archivos `.vv`.
- **Brechas reales**: no hay *folder sharing* WebDAV, no hay transferencia de archivos del
  huésped al Mac (el protocolo tampoco la define), no hay SASL, no hay migración en vivo, no hay
  sesiones compartidas y faltan algunas claves/opciones de `remote-viewer` (por ejemplo
  `disable-channels`, `tls-ciphers`, `unix-path`, zoom/kiosk/keymap).
- **Extras que el cliente oficial no tiene** (o no tiene en macOS): app nativa sandboxed,
  integración con la API REST de Proxmox (lista de VMs, encendido/apagado, ticket fresco al
  reconectar), reconexión automática, montaje de ISO como CD-ROM USB emulado, lector CCID
  emulado cuando el servidor no ofrece canal smartcard, portal Ravada y helper de descargas.

El merge del stack de rrosson añade además: per-head windows, ROP3/strokes/text, sincronización
de canales, timing de audio/vídeo y endurecimiento de ciclos de vida de clipboard, file transfer,
USB/ISO y smartcard. Sigue sin incluir WebDAV, SASL ni migración en vivo.
- **Copiar/pegar archivos**: texto e imágenes sí son bidireccionales. Los **archivos** no:
  `vdagent` solo define `FILE_XFER` del cliente al huésped. Para flujo bidireccional de archivos
  el camino oficial es **WebDAV/folder sharing**, que este cliente todavía no implementa.

El fork ya no es una copia exacta de `pawelwiecaszek` 0.1.1: `main` incluye el stack de
`rrosson/feat/ravada-machine-actions` (`67be9b1`) más el fix de CA (`ea732b6`). El código de
Proxmox apenas cambió; el resto del stack añade Ravada, mejoras de display/audio y fixes de
ciclos de vida.

---

## 2. Qué significa “SPICE original”

El cliente de referencia de SPICE es **`remote-viewer`**, construido sobre **`spice-gtk`**. En
macOS, el cliente oficial histórico es un bundle GTK de SPICE-GTK 0.5.7, con estas limitaciones
documentadas por el propio proyecto: **sin USB y sin smartcard**. Proxmox, además, lo describe
como “not yet working as expected” en su wiki.

Por tanto:

| Referencia | Qué es | Estado en macOS |
|---|---|---|
| `spice-gtk` + `remote-viewer` | Cliente oficial, GTK/GStreamer | Binario antiguo 0.5.7; sin USB/smartcard |
| `spice-html5` | Cliente web | No aplica a esta app |
| `spice-protocol` | Headers/constantes del protocolo | Fuente normativa que usa este repo |
| `pawelwiecaszek/macos-spice-client` | Proyecto nativo del que se duplicó este fork | 0.1.1, mismo commit |

Fuentes: [Spice User Manual](https://www.spice-space.org/spice-user-manual.html),
[OSX Client](https://www.spice-space.org/osx-client.html),
[Proxmox VE SPICE](https://pve.proxmox.com/wiki/SPICE).

---

## 3. Matriz de paridad

Leyenda: **Sí** = implementado; **Parcial** = existe con límites; **No** = no implementado;
**N/A** = no aplica o es un no-objetivo deliberado.

### 3.1 Sesión, pantalla y entrada

| Capacidad | Este cliente | `spice-gtk` / `remote-viewer` | Comentario |
|---|---|---|---|
| App nativa macOS (sin GTK/X11) | **Sí** (SwiftUI + AppKit + Metal) | No (GTK) | Ventaja principal del proyecto |
| Render Metal, HiDPI/Retina | **Sí** | OpenGL/GTK | — |
| Códecs de imagen QUIC, LZ, GLZ, ZLIB-GLZ, LZ4, JPEG/JPEG_ALPHA | **Sí** | Sí | Verificado con fixtures del repo |
| MJPEG | **Sí** | Sí | — |
| Vídeo H.264 / H.265 (VideoToolbox) | **Sí** | Sí (GStreamer) | El cliente solo anuncia lo que el Mac puede decodificar |
| VP8 / VP9 | **No** (deliberado) | Sí, según build | VP9 de spice-server es 4:4:4 y VideoToolbox lo rechaza; VP8 no tiene decoder nativo |
| Múltiples monitores | **Sí** (hasta 4 displays; per-head con textura compartida) | Sí (nº arbitrario) | C4 del stack de rrosson; límite de 4 |
| Redimensionado automático del huésped | **Sí** (monitors config, debounce) | Sí | — |
| Teclado PC AT set-1, modificadores, Caps Lock | **Sí** | Sí | — |
| Ratón cliente/servidor, cursor, hotkeys | **Sí** | Sí | — |
| Multi-monitor con posición física | **Parcial** | Sí | Sin `MONITORS_PHYSICAL_SIZE` |
| ROP3, strokes y raster text | **Sí** (C1) | Sí | Implementado con fixtures y pruebas de límites |
| Sincronización de canales/cachés | **Sí** (C2) | Sí | Barreras y ownership de caché |
| Timing de audio/vídeo | **Sí** (C3) | Sí | Buffering, reloj multimedia y deadlines de vídeo |
| GL/virgl | **No** (no-objetivo) | Sí | No aplica al modelo Metal actual |

### 3.2 Audio

| Capacidad | Este cliente | `spice-gtk` | Comentario |
|---|---|---|---|
| Playback PCM / Opus | **Sí** | Sí | Opus vía AudioToolbox |
| Record PCM / Opus | **Sí** (toggle por sesión) | Sí | Micrófono apagado por defecto |
| Volumen/mute del huésped | **Parcial** | Sí | Se aplica volumen de playback; no hay sync completo de volumen |
| CELT 0.5.1 | **No** | Sí | Poco habitual hoy; Opus es el camino moderno |

### 3.3 Portapapeles y archivos

| Capacidad | Este cliente | `spice-gtk` | Comentario |
|---|---|---|---|
| Portapapeles texto Mac ↔ huésped | **Sí** | Sí | Opt-in en Ajustes; solo con ventana activa |
| Portapapeles imágenes PNG Mac ↔ huésped | **Sí** | Sí | Validación de dimensiones y re-encode |
| Archivos Mac → huésped (drag & drop / “Send Files…”) | **Sí** | Sí | `FILE_XFER_*` de `vdagent` |
| Archivos huésped → Mac | **No** | **No** | El protocolo no tiene mensajes para esa dirección |
| Folder sharing WebDAV | **No** | **Sí** | Canal `webdav` / puerto `org.spice-space.webdav.0` |
| Lista de archivos en el portapapeles (`CLIPBOARD_FILE_LIST`) | **No** | **Sí** (cliente → huésped, con WebDAV) | Requiere servidor WebDAV; no es transferencia arbitraria |
| ISO como CD-ROM | **Sí** (USB Mass Storage emulado) | No integrado | Extra útil para instalar drivers |
| USB real redirection | **Sí** | Sí | — |
| USB isochronous (webcams, audio USB) | **No** | Parcial | Históricamente problemático; depende del backend y del dispositivo |
| Smartcard / CCID | **Sí** | Sí | Canal nativo + lector CCID emulado de fallback |

### 3.4 Transporte, seguridad y protocolo

| Capacidad | Este cliente | `spice-gtk` | Comentario |
|---|---|---|---|
| TLS con CA del `.vv` como única ancla | **Sí** | Sí | Nunca hay fallback a “skip verification” |
| `host-subject` | **Sí** | Sí | Comparación de RDN |
| `secure-channels` sin downgrade | **Sí** (estricto) | Sí | Nombres desconocidos/listas vacías rechazan el archivo |
| Proxy HTTP CONNECT | **Sí** | Sí | Sin autenticación de proxy |
| SASL | **No** | Sí | Fuera de alcance actual |
| Migración en vivo | **No** (desconecta limpio) | Sí | — |
| Sesión compartida (`--shared`) | **No** | Sí | El servidor SPICE suele permitir un solo cliente |
| Reconexión automática | **Sí**, con ticket nuevo en Proxmox | No equivalente | Extra del fork |
| API REST de Proxmox | **Sí** | No | Extra del fork |
| VNC | **No** (no-objetivo) | Sí | — |
| oVirt/RHV | **No** | Sí | — |
| URI `spice://` | **No** (solo `.vv`) | Sí | Se podría añadir sin tocar el protocolo |
| `unix-path` | **No** | Sí | — |
| `disable-channels` | **No** | Sí | — |
| `tls-ciphers` | **No** | Sí | Usa los defaults de Security.framework |
| Zoom / kiosk / keymap remap | **No** | Sí | — |
| `color-depth` / `disable-effects` | **Parcial** (se parsean, no se aplican) | Sí | Falta enviar `DISPLAY_CONFIG` al agente |
| App Sandbox + Hardened Runtime | **Sí** | No aplica | — |
| Firmado/notarización Apple | **No** (ad-hoc) | N/A | Ver `docs/DMG.md` |

---

## 4. Lo que falta, por prioridad

### P0 — corrección y distribución

1. **CA de Proxmox con doble escape** — corregido en este fork. Proxmox ya devuelve `ca` con
   `\n` escapado desde `spiceproxy`; volver a escaparlo producía un PEM de una sola línea y el
   error “the CA certificate can't be read” al conectar desde la lista de VMs. Ver
   [`ProxmoxClient.connectionFileText`](../Packages/SpiceKit/Sources/Proxmox/ProxmoxClient.swift)
   y el test de regresión en `ProxmoxTests`.
2. **Identidad del fork** — el cask, el README y el workflow de release ya apuntan a
   `TUTARI-LATAM` (y el release rechaza un cask que no apunte a su propio repo), pero TUTARI
   todavía no tiene ningún tag ni release: falta publicar el primero. Ver
   `docs/PROXMOX.md` §5 y la checklist de `docs/DMG.md`.
3. **Fijar el bundle ID antes de distribuir** — hoy es
   `com.pawelwiecaszek.spiceclient`; cambiarlo después migra Keychain, contenedor y permisos.
   Es una decisión pendiente: instalarse “encima” del original o como app independiente.

### P1 — flujos de archivos

4. **WebDAV / folder sharing** — es la única vía soportada para que el huésped escriba archivos
   en el Mac dentro de SPICE. Requiere implementar el canal `port`/`webdav` y un servidor
   WebDAV local (o exponer una carpeta compartida).
5. **`CLIPBOARD_FILE_LIST`** — copiar/pegar archivos del Mac al huésped usando el servidor
   WebDAV; no resuelve la dirección inversa.
6. **USB isochronous** — necesario para webcams/audio USB; no bloquea teclados, almacenamiento,
   lectores o dongles.

### P2 — paridad de protocolo/UX

7. SASL, migración en vivo, sesiones compartidas.
8. `disable-channels`, `tls-ciphers`, `unix-path`, comprobación de `version`/`versions`.
9. `DISPLAY_CONFIG` para `color-depth`/`disable-effects`.
10. Zoom, kiosk, keymap remap, `spice://` URI.
11. ~~Per-head windows~~ (incluido en el merge, C4).
12. ~~Endurecimiento de ciclos de vida~~ (incluido en el merge, C5).

---

## 5. Lo que tenemos de más

- **Nativo y sandboxed**: no arrastra GTK, GLib, GStreamer ni X11; cumple las reglas de
  `AGENTS.md`.
- **Integración Proxmox real**: lista de VMs, estado, start/shutdown/reboot/reset/stop/suspend,
  ticket nuevo para reconectar, CA del clúster, pin de huella y token en Keychain.
- **Reconexión automática** en la misma ventana, conservando geometría, USB/ISO/smartcard y
  micrófono.
- **Per-head windows, drawing correctness, sincronización de canales y timing A/V** del stack
  de rrosson.
- **Portal Ravada** y **helper de descargas** (incluidos por el merge; no aportan nada al flujo
  Proxmox puro).
- **Montaje de ISO** sin depender de un CD-ROM físico.
- **Lector CCID emulado** cuando el servidor no tiene `ccid-card-passthru`.
- **Política de seguridad estricta** en `.vv` (CA única, `host-subject`, `secure-channels` sin
  downgrade, límites de tamaño, filtros USB).
- **DMG universal reproducible** (ver `docs/DMG.md`).

---

## 6. Copiar/pegar archivos: qué permite realmente SPICE

Esta es la pregunta importante y la respuesta corta es:

> **Texto e imágenes: bidireccional. Archivos: solo Mac → huésped. Para archivos huésped → Mac
> no existe un mensaje en el protocolo; el mecanismo oficial es una carpeta compartida WebDAV.**

No hay un “whitepaper” aparte que añada capacidades: la referencia normativa son los headers de
[`spice-protocol`](https://gitlab.freedesktop.org/spice/spice-protocol) (`protocol.h`,
`enums.h`, `vd_agent.h`) y el esquema
[`spice-common/common/spice.proto`](https://gitlab.freedesktop.org/spice/spice-common/-/blob/master/common/spice.proto).
Todo lo que existe en el cable está ahí; si un mensaje no aparece, no se puede inventar sin
cambiar también el agente del huésped.

### 6.1 Portapapeles de texto e imágenes

Los mensajes `VD_AGENT_CLIPBOARD_GRAB`, `REQUEST`, `DATA` y `RELEASE` están definidos para
**ambas direcciones** en `spice-protocol/spice/vd_agent.h`. El manual de SPICE describe el
portapapeles compartido como una función del agente, y `spice-vdagent(1)` dice: “Support of copy
and paste (text and images) between the active X11 session and the client”.

Este cliente lo implementa con `NSPasteboard`, solo cuando la ventana está activa y el usuario
activó “compartir portapapeles”. Direcciones:

- Mac → huésped: se anuncia el tipo; el huésped pide los datos al pegar.
- Huésped → Mac: el huésped hace `GRAB`; el cliente pide y escribe el portapapeles.

### 6.2 Transferencia de archivos (`FILE_XFER`) — una sola dirección

`vdagent` define:

- `VD_AGENT_FILE_XFER_START` (id + nombre/tamaño),
- `VD_AGENT_FILE_XFER_STATUS` (resultado),
- `VD_AGENT_FILE_XFER_DATA` (bytes).

El agente de Linux lo documenta como **“transferring files from the client to the agent”**. En
la lista `spice-devel` (2023), Frediano Ziglio confirma: “currently drag&drop works one way only,
from host to guest”. No hay un `FILE_XFER` inverso ni un `REQUEST` de archivo del huésped al
cliente.

Este cliente implementa exactamente esa dirección: `SpiceSession.sendFile(_:)`,
`FileTransferCodec` y el controlador de drag & drop. **No se puede “arreglar” solo en el
cliente**: haría falta que el agente del huésped enviara mensajes nuevos, y el protocolo no los
tiene.

### 6.3 WebDAV / folder sharing — la vía bidireccional real

El canal `webdav` (un canal de puerto, `SPICE_CHANNEL_PORT` con nombre
`org.spice-space.webdav.0`) **exporta un directorio del cliente al huésped** para
“file manipulation (read/write/copy etc)” sobre WebDAV (RFC 4918). El cliente ejecuta un
servidor WebDAV local; el huésped monta ese directorio con `spice-webdavd` y lo ve como una
carpeta de red.

Es la función “Folder sharing” del manual de SPICE y la opción “Foldersharing” de Proxmox VE.
El wiki de Proxmox avisa de que, con el cliente oficial, solo la versión Linux de
`remote-viewer` lo soporta; eso es una limitación del cliente oficial, no del protocolo. Un
cliente nativo puede implementarlo.

En este repo:

- `ChannelName` incluye `.webdav`, pero **no hay implementación** del canal ni servidor WebDAV.
- Por tanto, hoy no hay carpeta compartida ni forma de que el huésped deposite archivos en el
  Mac por SPICE.

### 6.4 Lista de archivos en el portapapeles (`CLIPBOARD_FILE_LIST`)

`vd_agent.h` define `VD_AGENT_CLIPBOARD_FILE_LIST` como una lista de rutas absolutas
**dentro del servidor phodav** asociado al canal `org.spice-space.webdav.0`. `spice-gtk` la usa
para copiar/pegar archivos del cliente al huésped: al pegar, el agente monta el WebDAV y
convierte las rutas a `text/uri-list` para el gestor de archivos del huésped.

El commit que introdujo la función en `vdagent` lo dice explícitamente:
**“Copying files from the vdagent side to the client is not supported yet.”**

Es decir: incluso con WebDAV, el portapapeles de archivos es Mac → huésped. La dirección
huésped → Mac se resuelve **usando la carpeta compartida** (el huésped escribe en el WebDAV
montado), no con un “copy” del portapapeles.

### 6.5 Respuesta directa

| Pregunta | Respuesta |
|---|---|
| ¿SPICE permite copiar/pegar **texto** en ambos sentidos? | **Sí** |
| ¿SPICE permite copiar/pegar **imágenes** en ambos sentidos? | **Sí** |
| ¿SPICE permite copiar/pegar **archivos** Mac → huésped? | **Sí**, con `FILE_XFER` (y con `CLIPBOARD_FILE_LIST` + WebDAV) |
| ¿SPICE permite copiar/pegar **archivos** huésped → Mac? | **No** con el protocolo actual; no hay mensaje ni soporte en `vdagent` |
| ¿Hay alguna forma bidireccional “oficial”? | **Sí**: folder sharing WebDAV (lectura/escritura), no es “copy/paste” sino carpeta compartida |
| ¿Proxmox lo soporta? | **Sí**, activando “Foldersharing” y con `spice-webdavd` en el huésped; el cliente debe implementar el canal |

### 6.6 Qué haría falta para tener archivos en ambos sentidos

1. Implementar el canal `SPICE_CHANNEL_PORT`/`webdav` y enlazarlo al inicio de la sesión.
2. Exponer una carpeta local con un servidor WebDAV (Swift, sin dependencias; o un paquete
   vetado). En una app sandbox, usar `NSOpenPanel` + security-scoped bookmark.
3. Negociar el nombre `org.spice-space.webdav.0` y el flujo de control del canal.
4. Decidir política: solo lectura al principio; luego lectura/escritura con límites y validación
   de rutas.
5. Opcional: ofrecer `CLIPBOARD_FILE_LIST` para pegar archivos del Mac en el huésped.
6. Documentar que el huésped necesita `spice-webdavd` (Linux/Windows) y que Proxmox debe tener
   “Foldersharing” activo.

Mientras tanto, alternativas prácticas:

- **USB mass storage**: conectar un pendrive al Mac y redirigirlo (ya soportado). Es la forma
  más sencilla de mover archivos en ambos sentidos.
- **ISO**: solo lectura, útil para instalar software.
- **Red**: SMB/NFS/SSH/SFTP o una carpeta de nube desde el huésped.
- **Portapapeles**: texto e imágenes, no archivos.

---

## 7. Integración con Proxmox

El detalle está en [`docs/PROXMOX.md`](PROXMOX.md). Resumen:

- Lo que ya está bien: API token, lista de VMs, power actions, `spiceproxy`, ticket nuevo al
  reconectar, CA del clúster, pin de certificado y Keychain.
- Lo corregido: doble escape de `ca`.
- Lo siguiente: host de proxy SPICE separado del host de API, refresco de nodo tras migración,
  y folder sharing.

---

## 8. Builds y DMG

El repositorio ya tenía un workflow de release que genera un DMG universal, pero no había un
comando local. Se añadió [`scripts/make-dmg.sh`](../scripts/make-dmg.sh) y la guía
[`docs/DMG.md`](DMG.md).

```bash
scripts/make-dmg.sh --version 0.2.0
# build/MacOS-Spice-Client-0.2.0.dmg (+ .sha256)
```

El script:

1. ejecuta `swift test` (salvo `--skip-tests`),
2. compila Release universal (`arm64` + `x86_64`) con Xcode,
3. falla si hay warnings de Swift,
4. verifica firma ad-hoc y que no exista `get-task-allow`,
5. monta el `.app` + enlace a `/Applications` en un DMG UDZO,
6. verifica el DMG y escribe el `.sha256`.

Para builds estables a lo largo del tiempo: etiquetas `X.Y.Z`, runner/Xcode fijados, checksum
publicado y no reconstruir tags antiguos. Ver `docs/DMG.md`.

---

## 9. Plan recomendado

1. **Hecho**: base estable `main` con el merge del stack de rrosson + fix de CA + docs/DMG.
2. **Siguiente**: decidir identidad del fork (bundle ID, cask, URLs); validar DMG y sesión real
   de Proxmox sobre el merge.
3. **Después**: implementar WebDAV/folder sharing en modo lectura y probarlo con Proxmox
   “Foldersharing” + `spice-webdavd`.
4. **Más tarde**: escritura en la carpeta compartida, `CLIPBOARD_FILE_LIST`, y límites de
   seguridad.
5. **Opcional**: SASL, migración, USB isochronous.

No recomiendo perseguir “copy/paste de archivos bidireccional” como mensaje nuevo de `vdagent`:
no existe en el protocolo y obligaría a modificar el agente del huésped. La carpeta WebDAV es la
solución soportada y ya está prevista por SPICE y Proxmox.

---

## 10. Fuentes

- [Spice User Manual](https://www.spice-space.org/spice-user-manual.html) — agente,
  portapapeles, folder sharing, TLS, USB.
- [Spice Features](https://www.spice-space.org/features.html) — lista oficial de capacidades.
- [`spice-protocol/spice/vd_agent.h`](https://gitlab.freedesktop.org/spice/spice-protocol/-/blob/master/spice/vd_agent.h)
  — mensajes `CLIPBOARD_*`, `FILE_XFER_*`, `CLIPBOARD_FILE_LIST`.
- [`spice-vdagent(1)`](https://manpages.debian.org/trixie/spice-vdagent/spice-vdagent.1.en.html)
  — “transferring files from the client to the agent”.
- [Spice-devel: Drag and Drop from Guest to Host](https://lists.freedesktop.org/archives/spice-devel/2023-September/053194.html)
  — una sola dirección.
- [`vdagent`: clipboard file copy via WebDAV](https://cgit.freedesktop.org/spice/linux/vd_agent/commit/?id=09733a5c819d3e20e0a14d80bb716b37167f0930)
  — “Copying files from the vdagent side to the client is not supported yet.”
- [`SpiceWebdavChannel`](https://www.spice-space.org/api/spice-gtk/SpiceWebdavChannel.html) —
  exporta un directorio con lectura/escritura.
- [Proxmox VE SPICE wiki](https://pve.proxmox.com/wiki/SPICE) — Foldersharing,
  `spice-webdavd`, limitación del cliente oficial.
- [`remote-viewer(1)`](https://manpages.debian.org/trixie/virt-viewer/remote-viewer.1.en.html)
  — claves de `.vv` y opciones del cliente oficial.
- [Proxmox VE API: `spiceproxy`](https://pve.proxmox.com/pve-docs/api-viewer/#/nodes/%7Bnode%7D/qemu/%7Bvmid%7D/spiceproxy)
  — parámetro `proxy`.
- [Issue #5](https://github.com/pawelwiecaszek/macos-spice-client/issues/5) y
  [PR #6](https://github.com/pawelwiecaszek/macos-spice-client/pull/6) — bug del doble escape
  de la CA.
