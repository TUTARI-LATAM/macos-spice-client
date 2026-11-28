# Builds y DMG

Esta guía cubre el build local, la generación del `.dmg` y las reglas para que los builds sigan
siendo reproducibles y verificables con el tiempo.

---

## 1. Requisitos

- macOS 26 (Tahoe) o posterior.
- Xcode 26 o posterior, seleccionado con `xcode-select`:

  ```bash
  sudo xcode-select -s /Applications/Xcode.app
  xcodebuild -version
  ```

- Componente **Metal Toolchain** de Xcode:

  ```bash
  xcodebuild -downloadComponent MetalToolchain
  ```

- `swift` y `hdiutil` disponibles (vienen con macOS/Xcode).
- Para firmar/notarizar con Developer ID (opcional): certificado en el llavero y credenciales
  de notarización. El proyecto usa firma ad-hoc por defecto.

> Si `xcodebuild` dice “requires Xcode”, estás usando Command Line Tools. El build de la app
> necesita Xcode completo; `swift test` del paquete puede funcionar con CLT, pero Swift Testing
> requiere el toolchain de Xcode.

---

## 2. Build local + DMG

```bash
# Desde la raíz del repo
scripts/make-dmg.sh --version 0.2.0
```

Salida:

```
build/MacOS-Spice-Client-0.2.0.dmg
build/MacOS-Spice-Client-0.2.0.dmg.sha256
```

El script hace, en orden:

1. `swift test` en `Packages/SpiceKit` (salvo `--skip-tests`).
2. `xcodebuild` Release, universal `arm64 x86_64`, con `MARKETING_VERSION` y
   `CURRENT_PROJECT_VERSION` inyectados.
3. Falla si el log contiene warnings de Swift (`archivo.swift:línea:columna: warning`).
4. Verifica la firma ad-hoc y que la build no tenga `get-task-allow`.
5. Copia el `.app` y un enlace a `/Applications` a un staging directory.
6. Crea un DMG `UDZO` (HFS+) con `hdiutil`, con reintentos por “Resource busy”.
7. Verifica el DMG, calcula SHA-256 y escribe el `.sha256`.

Opciones:

```bash
scripts/make-dmg.sh --help

scripts/make-dmg.sh --archs arm64              # build local más rápido
scripts/make-dmg.sh --version 0.2.0-beta.1    # pre-release
scripts/make-dmg.sh --skip-tests               # empaquetar sin correr tests
scripts/make-dmg.sh --app /path/to/App.app     # empaquetar una app ya compilada
scripts/make-dmg.sh --output /tmp/dmg          # otro directorio de salida
```

`--app` sirve para CI o para reempaquetar un build ya firmado. En ese modo se lee la versión de
`CFBundleShortVersionString` si no se pasa `--version`.

Sin `--version` el script **no** usa `git describe`: en local genera un DMG de desarrollo `0.0.0`
(con aviso) y en CI falla directamente, para que un tag heredado del upstream (`0.1.0`/`0.1.1`)
no nombre un build del fork como si fuera una release suya.

---

## 3. Verificar el DMG

```bash
cd build
shasum -a 256 -c MacOS-Spice-Client-0.2.0.dmg.sha256
hdiutil verify MacOS-Spice-Client-0.2.0.dmg
```

Para inspeccionar el contenido:

```bash
hdiutil attach -nobrowse -readonly MacOS-Spice-Client-0.2.0.dmg
ls /Volumes/"MacOS Spice Client"
hdiutil detach /Volumes/"MacOS Spice Client"
```

Comprobar la firma:

```bash
codesign --verify --deep --strict --verbose=2 "build/DerivedData/Build/Products/Release/MacOS Spice Client.app"
codesign -d --entitlements :- "build/DerivedData/Build/Products/Release/MacOS Spice Client.app"
lipo -archs "build/DerivedData/Build/Products/Release/MacOS Spice Client.app/Contents/MacOS/MacOS Spice Client"
```

Debe mostrar `arm64 x86_64` y **no** debe contener `get-task-allow`.

---

## 4. Release por tag (CI)

El workflow [`release.yml`](../.github/workflows/release.yml) se dispara con tags:

```bash
git tag 0.2.0
git push origin 0.2.0
```

Hace, con estas guardas en orden:

1. El commit del tag debe estar en `origin/main`; un tag sobre una rama o commit no fusionado se
   rechaza **antes** de construir ni publicar. (GitHub ejecuta el workflow del commit del tag: los
   tags heredados del upstream se tratan aparte, ver el aviso al final de esta sección.)
2. `scripts/check-cask.sh` exige que la `url`/`homepage` del cask apunten ya a
   `$GITHUB_REPOSITORY`; si el cask fuera de otro repo, el workflow falla **antes** de publicar.
3. Tests del paquete; build Release universal; warnings, firma, entitlements, versión embebida
   (`CFBundleShortVersionString` = tag) y `lipo -archs` con `arm64` **y** `x86_64`.
4. DMG + `.sha256`.
5. GitHub Release (pre-release si el tag tiene sufijo, p. ej. `0.2.0-beta.1`).
6. Verificación del checksum publicado y, solo en releases estables, actualización del cask
   `Casks/macos-spice-client.rb` (incluido el marcador `fork-release-status`).

`CURRENT_PROJECT_VERSION` se deriva del tag (sin el sufijo de pre-release), no del número de
ejecución. Re-ejecutar el workflow de un tag ya publicado **falla**: reemplazar sus assets exige
un dispatch explícito con `dry_run: false` y `force: true`.

También se puede lanzar a mano (**Actions › Release › Run workflow**):

- `tag`: un tag de versión que ya exista en `origin`. Con `dry_run: true` (por defecto) hace build
  + DMG + comprobaciones: no publica release ni toca el cask.
- `version`: solo para el **dry-run sin tag**. Deja `tag` vacío y pon `version: 0.2.0`: construye
  el commit desde el que lanzas el workflow (debe estar en `main`), con ese `MARKETING_VERSION`,
  y ejecuta el resto del job sin publicar nunca. Así se ensaya el release completo antes de que
  exista el primer tag.
- `dry_run`: `true` por defecto. Con un `tag` y `dry_run: false` publica ese tag (por ejemplo si
  el push ocurrió con Actions deshabilitado).
- `force`: `false` por defecto; solo aplica con `dry_run: false` y es el opt-in explícito para
  reemplazar los assets de un release ya publicado.

El workflow usa `MACOS_RUNNER` (por defecto `macos-26`) y `XCODE_PATH` (opcional) como variables
del repositorio. Para builds estables, fijar ambos en lugar de depender del runner "latest".

El workflow de CI (`.github/workflows/ci.yml`) tiene además un job manual `release-dmg` que hace
un build Release arm64 y un DMG con `scripts/make-dmg.sh --skip-tests --archs arm64 --version
0.0.0`, incluidas las comprobaciones de firma/entitlements del script. Tampoco publica nada;
sirve para probar el camino de release sin crear un tag.

> **Estado del fork (TUTARI-LATAM):** el repositorio todavía no tiene tags ni releases. El cask
> ya apunta a `github.com/TUTARI-LATAM/...`, pero sus `version`/`sha256` son marcadores de
> posición: `brew install` fallará hasta que se publique el primer tag estable. La API del
> repositorio reporta GitHub Actions ya habilitado (revisión QA2); lo que falta es la primera
> ejecución verde: el job `build` de CI, el smoke manual `release-dmg` y un dry-run de Release
> sin tag.
>
> **Tags heredados:** los tags locales `0.1.0`/`0.1.1` del upstream apuntan a commits anteriores
> al fork. Un `git push --tags` ejecutaría el workflow de release **de esos commits** (sin las
> guardas actuales) y podría publicar código pre-fork como 0.1.x. Bórralos localmente o empuja
> solo el tag nuevo (`git push origin X.Y.Z`); no uses `git push --tags`.

---

## 5. Builds estables a lo largo del tiempo

Recomendaciones prácticas:

1. **Un tag = un binario.** No reconstruyas un tag antiguo y publiques otro DMG con el mismo
   número. Si hay que corregir, sube `0.2.1`. Re-ejecutar el workflow de un tag publicado falla;
   reemplazar assets exige `dry_run: false` + `force: true` y sigue cambiando los bytes.
2. **Fija el toolchain.** Anota la versión de Xcode/macOS usada en las notas del release. Usa
   `XCODE_PATH` y un runner fijo (`macos-26`, no `macos-latest`).
3. **Fija el commit.** El DMG debe corresponder a un commit identificable; el workflow parte del
   tag.
4. **Publica siempre el SHA-256.** El script y el workflow lo generan; el cask lo verifica.
5. **Conserva los DMG.** GitHub Releases es el archivo; no dependas de rebuilds.
6. **Prueba el DMG, no solo el `.app`.** Monta la imagen, arrastra a Applications y abre desde
   ahí; así detectas problemas de firma/cuarentena.
7. **Gatekeeper.** La app es ad-hoc y no notarizada: el primer arranque requiere
   **Ajustes del Sistema › Privacidad y seguridad › Abrir igualmente**. No prometas una
   experiencia sin ese paso hasta tener Developer ID + notarización.
8. **No guardes secretos en el repo.** Tickets `.vv`, tokens de Proxmox, CA privadas y
   certificados de producción no van en fixtures ni logs.

### Reproducibilidad

Xcode no genera binarios bit-a-bit reproducibles de forma sencilla. Lo que sí se puede fijar:

- versión de Xcode,
- versión de macOS del runner,
- commit/tag,
- flags (`ARCHS`, `ONLY_ACTIVE_ARCH=NO`),
- versión de marketing y build number.

Para auditoría, guarda el log de `xcodebuild` y el SHA-256. Si más adelante se necesita
reproducibilidad estricta, hay que evaluar `ZERO_AR_DATE`, orden de archivos y el toolchain;
no es un objetivo de este cambio.

---

## 6. Firma y notarización (opcional)

Hoy el proyecto usa firma **ad-hoc** (`CODE_SIGN_IDENTITY=-`) y no está notarizado. Es válido
para uso interno, pero no para distribución pública sin fricción.

Para distribución con Developer ID:

1. Crear certificado **Developer ID Application**.
2. Compilar con `CODE_SIGN_IDENTITY="Developer ID Application: …"` y `DEVELOPMENT_TEAM=…`.
3. Firmar el `.app` con hardened runtime y entitlements.
4. Notarizar con `notarytool` y hacer `stapler staple` al DMG o al `.app`.
5. Verificar con `spctl --assess --type execute`.

Esto no está implementado en el workflow actual; si se quiere, hacerlo en un workflow separado
con secretos (`APPLE_ID`, `APPLE_TEAM_ID`, `APPLE_APP_SPECIFIC_PASSWORD` o API key) y no en el
build local.

---

## 7. Troubleshooting

| Síntoma | Causa / solución |
|---|---|
| `xcodebuild: error: requires Xcode` | `xcode-select` apunta a Command Line Tools; selecciona Xcode.app |
| `MetalToolchain` no encontrado | `xcodebuild -downloadComponent MetalToolchain` |
| `hdiutil: create failed - Resource busy` | El script reintenta 5 veces; si persiste, reinicia `diskimages-helper` o el Mac |
| `hdiutil: Operation not permitted` | Sandbox/entorno restringido; ejecuta en una terminal normal |
| `codesign --verify` falla | La app no se firmó ad-hoc; usa el build del script o firma con `codesign -s -` |
| Gatekeeper bloquea la app | Firma ad-hoc sin notarizar; usar “Abrir igualmente” tras verificar SHA-256 |
| El workflow de release falla por la URL del cask | El cask debe apuntar a `github.com/$GITHUB_REPOSITORY`; ver §4 |
| `swift test` falla por `TestingMacros` | Usa Xcode completo, no solo Command Line Tools |

---

## 8. Checklist antes de publicar

- [x] GitHub Actions está habilitado (revisión QA2; confirmar en la primera ejecución).
- [ ] CI `build` verde en `main`.
- [ ] CI `release-dmg` (workflow_dispatch) verde: build Release + firma + DMG + `hdiutil verify`.
- [ ] Release en dry-run sin tag (workflow_dispatch: `tag` vacío, `version` X.Y.Z) verde.
- [ ] El tag `X.Y.Z` apunta a un commit de `main` y no es un tag heredado del upstream.
- [ ] `scripts/make-dmg.sh --version X.Y.Z` termina sin warnings.
- [ ] `shasum -a 256 -c …dmg.sha256` pasa.
- [ ] `hdiutil verify` pasa.
- [ ] `codesign --verify --deep --strict` pasa.
- [ ] `lipo -archs` muestra `arm64 x86_64`.
- [ ] La app abre desde el DMG montado y conecta a una VM de prueba.
- [ ] El tag coincide con `MARKETING_VERSION`.
- [ ] El cask apunta al repo correcto y al DMG correcto.
- [ ] El release incluye `.dmg` y `.dmg.sha256`.
- [ ] No hay tickets, tokens ni CA privadas en el repo.
