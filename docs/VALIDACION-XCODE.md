# Validación con Xcode (2026-11-28)

**Máquina:** macOS 27.2.1 (26B131), Xcode 27.2 (27B52), Swift 6.4.2.  
**Commit:** `ffbec31` (`main`, TUTARI-LATAM).  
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

Resultado: **529 tests pasan**, 0 fallos.

### Tests hosted de la app

El `xcodebuild test` completo compiló `SpiceClientTests` y ejecutó **221 tests hosted, 29 suites,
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
✔ 221 hosted tests, 29 suites
✔ 8 UI tests, 0 failures
** TEST SUCCEEDED **
```

---

## 4. Ejecución manual

- La app Debug y Release arrancan sin crash.
- Ventana principal: 1000×752, identificador `connectionsWindow`.
- Abrir `Packages/SpiceKit/Tests/Fixtures/vv/plain-qemu.vv` con la app Release abre una segunda
  ventana de sesión (error de conexión esperado, ya que no hay servidor en `127.0.0.1:5930`).
- No hay crash reports de la app.

No pude tomar screenshot: `screencapture` no tiene permiso de captura en este entorno.

---

## 5. DMG

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  scripts/make-dmg.sh --version 0.2.0 --skip-tests --output build/dmg-final
```

Resultado:

```text
MacOS-Spice-Client-0.2.0.dmg
SHA-256: effb82ef45ccdc8ed54596e2abb9c536feb1222d79bada75d316154e3e3ad212
archs: x86_64 arm64
```

Verificado:

```bash
cd build/dmg-final
shasum -a 256 -c MacOS-Spice-Client-0.2.0.dmg.sha256   # OK
hdiutil verify MacOS-Spice-Client-0.2.0.dmg            # OK
```

El DMG contiene la app universal, ad-hoc firmada y un enlace a `/Applications`. No está
notarizado; el primer arranque desde descarga requerirá “Abrir igualmente”.

---

## 6. Pendiente

- Probar contra un Proxmox real: abrir el `.vv` generado por la UI/API y confirmar el fix de CA,
  TLS, audio, USB/ISO y multi-monitor.
- Ejecutar CI real en GitHub Actions (sigue sin runs).
- Decidir bundle ID/identidad del fork y notarización antes de distribución pública.
- Folder sharing WebDAV sigue sin implementar (diseño en `docs/review/05-webdav.md`).

---

## 7. Comandos útiles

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
  scripts/make-dmg.sh --version 0.2.0
```
