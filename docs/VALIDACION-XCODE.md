# Validación con Xcode (2026-11-28)

**Máquina:** macOS 27.2.1 (26B131), Xcode 27.2 (27B52), Swift 6.4.2.  
**Commit:** `f018a83` (`main`, TUTARI-LATAM; incluye resize, clipboard, QA-03 y salida por Right Command).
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

Resultado: **533 tests pasan**, 0 fallos.

### Tests hosted de la app

El `xcodebuild test` completo compiló `SpiceClientTests` y ejecutó **254 tests hosted, 32 suites,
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
✔ 254 hosted tests, 32 suites
✔ 8 UI tests, 0 failures
** TEST SUCCEEDED **
```

---

## 4. Mejoras de resize, clipboard y salida por Right Command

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
✔ 254 hosted tests, 32 suites
✔ 8 UI tests
** TEST SUCCEEDED **
```

QA-03 está en [docs/review/qa-03.md](review/qa-03.md).

---

## 5. Ejecución manual

- La app Debug y Release arrancan sin crash.
- Ventana principal: 1000×752, identificador `connectionsWindow`.
- Abrir `Packages/SpiceKit/Tests/Fixtures/vv/plain-qemu.vv` con la app Release abre una segunda
  ventana de sesión (error de conexión esperado, ya que no hay servidor en `127.0.0.1:5930`).
- No hay crash reports de la app.

No pude tomar screenshot: `screencapture` no tiene permiso de captura en este entorno.

---

## 6. DMG

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  scripts/make-dmg.sh --version 0.3.1 --skip-tests --output build/dmg-0.3.1
```

Resultado:

```text
MacOS-Spice-Client-0.3.1.dmg
SHA-256: 5bb4f7f9afc16b01c8d90b333c9ea50a4f9ff0b008774f76e36cfd63c32b9af1
archs: x86_64 arm64
```

Verificado:

```bash
cd build/dmg-0.3.1
shasum -a 256 -c MacOS-Spice-Client-0.3.1.dmg.sha256   # OK
hdiutil verify MacOS-Spice-Client-0.3.1.dmg            # OK
```

El DMG contiene la app universal, ad-hoc firmada y un enlace a `/Applications`. No está
notarizado; el primer arranque desde descarga requerirá “Abrir igualmente”.

---

## 7. Pendiente

- Probar contra un Proxmox real: abrir el `.vv` generado por la UI/API y confirmar el fix de CA,
  TLS, audio, USB/ISO y multi-monitor.
- Ejecutar CI real en GitHub Actions (sigue sin runs).
- Decidir bundle ID/identidad del fork y notarización antes de distribución pública.
- Folder sharing WebDAV sigue sin implementar (diseño en `docs/review/05-webdav.md`).

---

## 8. Comandos útiles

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
  scripts/make-dmg.sh --version 0.3.1
```
