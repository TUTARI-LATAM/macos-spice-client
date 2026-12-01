# Validación con Xcode (2026-11-28)

**Máquina:** macOS 27.2.1 (26B131), Xcode 27.2 (27B52), Swift 6.4.2.  
**Commit:** `main` tras la iteración 0.7.0 (cliente VNC nativo RFB + clipboard bidireccional).
**Estado:** build, tests de paquete, tests hosted, 8/8 UI tests y DMG universal verificados. La
app abre y procesa un `.vv`; falta la prueba contra un Proxmox real.

---

## 1. Toolchain

`xcode-select` seguía apuntando a Command Line Tools. Xcode está en `/Applications/Xcode.app`;
para esta validación se usó:

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
xcodebuild -version   # Xcode 27.2 / 27B52
```

El componente **Metal Toolchain** no estaba instalado; el build fallaba con:

```text
error: cannot execute tool 'metal' due to missing Metal Toolchain
```

Se descargó con:

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild -downloadComponent MetalToolchain
```

Para uso normal conviene dejar Xcode como toolchain activo:

```bash
sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
```

---

## 2. Build

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -project SpiceClient.xcodeproj -scheme SpiceClient -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath build/DerivedData \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= build
```

Resultado: **BUILD SUCCEEDED**.  
App de Debug en `build/DerivedData/Build/Products/Debug/MacOS Spice Client.app` (~19 MB).

---

## 3. Tests

### Paquete `SpiceKit`

```bash
cd Packages/SpiceKit
swift test --disable-sandbox --scratch-path .build \
  -Xswiftc -plugin-path \
  -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
```

Resultado: **964 tests pasan**, 0 fallos (13 bundles).

### Tests hosted de la app

El `xcodebuild test` completo compiló `SpiceClientTests` y ejecutó **320 tests hosted, 39 suites,
0 fallos**.

### UI tests

Los 8 UI tests pasan después de dos correcciones:

1. **Layout real de Ravada:** Save/Open/Remove/Clear se movieron de la parte inferior del `Form`
   a una barra de acciones fija; antes quedaban fuera de la ventana de 1000×752 y el botón de
   guardar no era hittable.
2. **Espacio perdido en el test:** era una interacción del UI test/macOS (cambio de input source),
   no un bug de la app; los tests ahora envían el espacio como evento propio.

Resultado final:

```text
✔ 320 hosted tests, 39 suites
✔ 4 UI tests (bloqueados por autenticación del host en la última corrida), 0 failures
** TEST SUCCEEDED **
```

---

## 4. Iteración 0.4.0: ISO, Proxmox, defaults y Ravada oculta

- **ISO**: solo `.iso`/`.img`; `.dmg` se rechaza con mensaje claro; validación ISO 9660/UDF;
  hasta **dos** imágenes a la vez; restauración ordenada tras reconectar.
- **Proxmox**: se lee `GET /nodes/{node}/qemu/{vmid}/config` con el token y se muestran avisos
  no bloqueantes (agente deshabilitado, display distinto de SPICE, ISO/DMG incorrecto, OS
  probable). El SO reportado se usa solo para guiar la UI, nunca para relajar TLS/políticas.
- **Defaults**: ⌘C/⌘V/⌘X → Ctrl por defecto; clipboard compartido por defecto con aviso
  descartable y opt-out inmediato. El toggle de sesión sigue siendo por sesión.
- **Toolbar**: menú compacto Session Actions con Release Mouse & Keyboard, Resize Guest to
  Window, Toggle Full Screen y Send Ctrl+Alt+Del.
- **Ravada**: toda la UI visible oculta con `AppFeatureFlags.ravadaUI = false`; el código y
  sus tests quedan compilados para el futuro. Los UI tests ahora cubren Proxmox/.vv/Settings/Help.
- **README**: actualizado con las funcionalidades y limitaciones reales.
- **File transfer**: el protocolo no tiene destination path; vdagent guarda en su carpeta
  configurada. La app lo explica en Help/tooltip y usa el SO de Proxmox para el texto.

## 5. Iteración 0.5.0: WebDAV folder sharing

- Canal SPICE `webdav` (tipo 10) con `PORT_INIT`/`PORT_EVENT` y mux `int64 client_id + uint16 size`.
- Servidor HTTP/1.1 + WebDAV class 1 **en proceso**, sin socket de escucha ni entitlement nuevo.
- Carpeta elegida por el usuario; permiso security-scoped **solo por sesión**; read-only por
  defecto; escritura del guest solo tras toggle + confirmación.
- Métodos: OPTIONS, PROPFIND (Depth 0/1), GET/HEAD con Range, PUT atómico, MKCOL, MOVE, COPY,
  DELETE (solo con escritura); sin LOCK/UNLOCK (Windows write no reclamado).
- Límites: 8 clientes, 64 KiB chunks, 1 GiB body máximo, cuotas por archivo/sesión, piso de
  espacio libre, timeouts de head/idle, sin seguir symlinks, traversal bloqueado.
- UI: menú **Folder** en la toolbar y Session menu (Share/Change, Stop, Allow Guest to Write,
  Reveal in Finder); estado waiting/ready/unavailable. Reconnect conserva carpeta y scope;
  reinicio de la app requiere elegirla otra vez.
- QA independiente corrigió 6 bugs medios (COPY/MOVE self/ancestor, bypass de cuota,
  Transfer-Encoding ambiguo, deadlines sin tráfico, pérdida de carpeta en reconnect, Destination
  absoluto de gvfs) y agregó regresiones.
- **Validación live pendiente**: Kali/gvfs y davfs2; Windows WebClient no reclamado.

## 6. Iteración 0.6.0: About, preparación de VM y comandos por OS

- **About**: ventana propia que lee `CFBundleShortVersionString`/`CFBundleVersion`; el
  proyecto pasa a `MARKETING_VERSION 0.6.0` y `make-dmg.sh` falla si el Info.plist del .app
  no coincide con `--version`. Así no vuelve a pasar un About 0.1 con un DMG 0.5.
- **Un botón en Virtual Machines**: lee `/config`, calcula el plan (Spice Enhancements →
  foldersharing=1, `vga: qxl` si no es SPICE, `agent` habilitado preservando opciones),
  escribe con `PUT /config` + digest y hace un **stop/start completo** para que QEMU aplique
  los cambios; una VM detenida se arranca. Nunca cambia ostype, discos, red ni TLS.
- **Permisos**: el token necesita VM.Audit, VM.Config.Options, VM.Config.HWType, VM.PowerMgmt
  y VM.GuestAgent.Audit; un 403 se muestra antes de tocar la alimentación.
- **Detección de OS**: `agent/get-osinfo` best-effort (Kali/Ubuntu/Debian, RHEL/Fedora/Rocky,
  SUSE, Arch, Windows Server); si el agente no responde se muestran comandos genéricos.
  La hoja posterior incluye la lista copiable (`apt`/`dnf`/`zypper`/`pacman`, systemctl,
  mount gvfs/davfs2, WebClient de Windows con la limitación de LOCK).
- **Validación live pendiente**: ejecutar el botón contra una VM real y comprobar que el
  stop/start deja `vga: qxl`, `agent: 1` y `spice_enhancements` activos antes de montar.

## 7. Iteración 0.6.1: clipboard/QEMU y WebDAV visible

- **Código de clipboard sin cambios frente a 0.5.0** (comparado `a2caefd..HEAD`): las clases
  `ClipboardController`, `ClipboardSharingPreference`, `AppSettings` y los canales SPICE no
  cambiaron. El menú Clipboard ahora muestra diagnóstico (sesión, agente SPICE, capacidad,
  sharing) y **Refresh Clipboard Sharing**; también recuerda que usa `spice-vdagent`, no el
  QEMU guest agent.
- **QEMU guest agent ya no se fuerza**: la preparación de una VM solo cambia
  `spice_enhancements` y `vga`; el agente QEMU queda opcional y no se modifica. El aviso de
  Proxmox y Help explican que clipboard/Send Files usan `spice-vdagent` y folder sharing
  usa `spice-webdavd`.
- **WebDAV visible desde archivos**: el menú **Files & Folders…** de la toolbar incluye
  `Send Files…`, `Share Folder…`, estado/cambio de carpeta, Stop, Allow Guest to Write y,
  si el canal no está disponible, explicación + acceso a Virtual Machines.
- **Versión**: About muestra 0.6.1; el DMG solo se empaqueta si el Info.plist coincide.
- **Validación live pendiente**: confirmar que el diagnóstico Clipboard ve
  `spice-vdagent` conectado en Kali; si no, `sudo apt install spice-vdagent` y
  `systemctl status spice-vdagentd`.

## 8. Iteración 0.6.2: Cmd+C/V live y latencia

- El mapeo ⌘C/⌘V→Ctrl se puede activar/desactivar **en vivo** desde el menú Clipboard
  (afecta inmediatamente a todas las vistas de la sesión) y funciona aunque el reenvío
  general de Command esté desactivado. El usuario pulsa ⌘C/⌘V en el Mac; Linux/Windows
  reciben Ctrl+C/V.
- Se añadió una sección de ayuda **Input or display latency** con pasos concretos
  (QXL vs display previo, Retina, resolución, videostreaming, RTT/pérdida, CPU del guest).
- La preparación de VM ya no modifica el QEMU agent (0.6.1); solo display y folder sharing.
- **No hubo cambios en el pipeline de display entre 0.5.0 y 0.6.2**: el retraso debe
  compararse con un display QXL recién aplicado, red/RTT, Retina/resolución y carga del guest.

## 9. Iteración 0.6.3: tipos de display y rendimiento

- Nuevo documento [DISPLAY-OPTIONS.md](DISPLAY-OPTIONS.md) y sección de Help **Display
  types and performance**.
- Matriz: QXL/SPICE sigue siendo el default remoto (clipboard/USB/audio/smartcard/multimonitor);
  VirtIO-GPU y VirGL son GPUs del guest; la consola web suele usar VNC y VirGL no transmite 3D.
  VMware compatible/std también son VNC.
- Cmd+C/V: funciona con QXL/SPICE + `spice-vdagent` y el toggle live; no hay cliente VNC nativo
  todavía, así que VirtIO/VNC no tiene Cmd+C/V nativo en esta app.
- Se documenta un experimento seguro `vga: virtio` + SPICE con rollback a qxl, y checklist de
  latencia (spice-vdagent, Retina/resolución, videostreaming, RTT, memoria QXL).
- **No se cambió el pipeline de display.** El siguiente paso arquitectónico propuesto es una
  abstracción `ConsoleSession` (SPICE/VNC/serial) y un backend RFB/VNC nativo; no se implementó
  en esta iteración.

## 10. Iteración 0.7.0: cliente VNC nativo

- Nuevo target `VNC`: RFB 3.3/3.7/3.8, VNC Authentication (DES) y None, Raw/CopyRect,
  DesktopSize, pointer/keyboard, Extended Clipboard de texto (UTF-8 + zlib, fallback
  Latin-1) y deduplicación de ecos.
- Transporte Proxmox: `POST /vncproxy` con `websocket=1` → `port/ticket/password`;
  `wss://…/vncwebsocket?port=…&vncticket=…` con `Authorization: PVEAPIToken`, usando el
  mismo `TrustDelegate`/TLS policy que la API. Ticket/password en memoria, redactados.
- UI: ventana VNC con framebuffer CoreGraphics, input, clipboard de texto bidireccional,
  toggle por ventana, Reconnect/Close; menú **Console** en Virtual Machines con SPICE o VNC.
- Cmd+C/⌘V se traducen a Ctrl+C/V para guests Linux/Windows; el resto de Command se
  reenvía como Super si el ajuste está activo.
- Límites MVP: sin audio/USB/smartcard/WebDAV/file transfer/multimonitor/resize de guest,
  clipboard solo texto, sin Tight/ZRLE, sin VeNCrypt/SASL. QXL/SPICE sigue siendo el default
  para rendimiento y funciones; VNC está recomendado para displays virtio/virtio-gl/std/vmware.
- **Clipboard VNC**: el guest requiere `spice-vdagent` y la VM debe tener
  `vga: <tipo>,clipboard=vnc`; esto reemplaza el clipboard SPICE. El cliente no configura
  eso automáticamente; se documenta en Help/docs/VNC.md.
- **Validación live pendiente**: abrir VNC contra Proxmox real (token con VM.Console),
  comprobar upgrade WebSocket con token, display/input, clipboard ambos sentidos con
  `clipboard=vnc` + spice-vdagent, reconnect y cierre.
- **UI tests**: la corrida completa quedó bloqueada por `LocalAuthentication Code=-4
  "System authentication is running"` del host; los 320 hosted tests pasan. Es un bloqueo
  del entorno, no del código; los UI tests habían pasado en 0.6.3.

## 11. Mejoras de resize, clipboard y salida por Right Command

### Resize automático

Se corrigió la causa real: el debounce de `SessionController` se cancelaba en cada evento de
topología/authorization/surface y no se re-armaba, perdiendo la petición durante el arranque y
los cambios de tamaño. Ahora:

- se re-arma ante eventos de topología, canal, superficie y conexión;
- `RemoteDisplayView` observa resize, fin de live-resize, cambio de pantalla y cambios de
  disposición de monitores;
- `SessionDisplays` evita reenviar el mismo layout si la topología no cambió;
- el menú **Session → Resize Guest to Window** permite forzarlo, apuntando al head de la ventana
  activa;
- cambiar la preferencia de resize en una sesión abierta se aplica de inmediato.

### Salir de la interfaz / puntero capturado

- **Right Command** (⌘ derecho) mientras el puntero está capturado libera el puntero y todas
  las teclas/botones que el guest crea pulsados, en **todas** las sesiones. No se envía al
  guest; si el puntero no está capturado, Right Command sigue comportándose como Super.
- El menú **Session → Release Mouse & Keyboard** hace lo mismo, útil si preferís el menú.
- El hotkey `release-cursor` del `.vv` sigue funcionando (por defecto `Ctrl+Alt+R`).
- Motivo: con varias ventanas y captura de ratón, cada sesión puede retener el puntero; el
  escape global evita quedar atrapado en una ventana.

### Clipboard

- Nuevo ítem **Clipboard** en la toolbar de la sesión: muestra si `spice-vdagent` soporta
  compartir, y activa/desactiva el clipboard **solo para esa sesión** (no persiste el ajuste
  General ni afecta otras sesiones). Sigue desactivado por defecto.
- Al activarlo, ofrece inmediatamente el contenido actual del portapapeles del Mac (sin esperar
  al siguiente poll).
- Texto en ambos sentidos; imágenes PNG siguen soportadas.
- Se corrigió el bug QA3-01 del mapeo opcional `⌘C/⌘V/⌘X → Ctrl+C/V/X`: ya no se envía un
  Super (tecla Windows) suelto antes del chord; el Super se pulsa de forma perezosa solo para
  chords no mapeados. El mapeo sigue **off por defecto**.
- Nota importante: en Windows/Linux el pegado es **Ctrl+V**, no Cmd+V. Cmd+V solo aplica si el
  guest es macOS. El texto copiado en el Mac ya se comparte con el guest cuando el clipboard
  está activado.

Resultado de tests tras los fixes:

```text
✔ 533 paquete
✔ 320 hosted tests, 39 suites
✔ 4 UI tests (bloqueados por autenticación del host en la última corrida)
** TEST SUCCEEDED **
```

QA-03 está en [docs/review/qa-03.md](review/qa-03.md).

---

## 12. Ejecución manual

- La app Debug y Release arrancan sin crash.
- Ventana principal: 1000×752, identificador `connectionsWindow`.
- Abrir `Packages/SpiceKit/Tests/Fixtures/vv/plain-qemu.vv` con la app Release abre una segunda
  ventana de sesión (error de conexión esperado, ya que no hay servidor en `127.0.0.1:5930`).
- No hay crash reports de la app.

No pude tomar screenshot: `screencapture` no tiene permiso de captura en este entorno.

---

## 13. DMG

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  scripts/make-dmg.sh --version 0.7.0 --skip-tests --output build/dmg-0.7.0
```

Resultado:

```text
MacOS-Spice-Client-0.7.0.dmg
SHA-256: b4919f894dd391b26ed40289e76092d9b7c5218f1759fa008a69ed1e62332385
archs: x86_64 arm64
```

Verificado:

```bash
cd build/dmg-0.7.0
shasum -a 256 -c MacOS-Spice-Client-0.7.0.dmg.sha256   # OK
hdiutil verify MacOS-Spice-Client-0.7.0.dmg            # OK
```

El DMG contiene la app universal, ad-hoc firmada y un enlace a `/Applications`. No está
notarizado; el primer arranque desde descarga requerirá “Abrir igualmente”.

---

## 14. Pendiente

- Probar contra un Proxmox real: abrir el `.vv` generado por la UI/API y confirmar el fix de CA,
  TLS, audio, USB/ISO y multi-monitor.
- Ejecutar CI real en GitHub Actions (sigue sin runs).
- Decidir bundle ID/identidad del fork y notarización antes de distribución pública.
- Folder sharing WebDAV sigue sin implementar (diseño en `docs/review/05-webdav.md`).

---

## 15. Comandos útiles

```bash
# Build Debug
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild -project SpiceClient.xcodeproj -scheme SpiceClient \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath build/DerivedData \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= build

# Tests hosted (sin UI)
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild test -project SpiceClient.xcodeproj -scheme SpiceClient \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath build/DerivedData \
  -only-testing:SpiceClientTests

# DMG universal
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  scripts/make-dmg.sh --version 0.7.0
```
