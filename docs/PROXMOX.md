# Integración con Proxmox VE

**Estado:** auditoría del 2026-11-28, commit `11c6d1a` (merge del stack de rrosson + fix de CA).  
**Objetivo:** que abrir la consola de una VM desde el Mac sea tan fiable como desde la UI web,
sin depender de descargar y abrir un `.vv` a mano.

---

## 1. Qué hace hoy la app

La app ya tiene una integración bastante completa, no solo “abrir el `.vv`”:

| Función | Implementación |
|---|---|
| Listar VMs del clúster | `GET /api2/json/cluster/resources?type=vm` |
| Estado detallado (incl. pausada) | `GET /nodes/{node}/qemu/{vmid}/status/current` |
| Encender/apagar/reiniciar/pausar | `POST /nodes/{node}/qemu/{vmid}/status/{action}` |
| Ticket SPICE nuevo | `POST /nodes/{node}/qemu/{vmid}/spiceproxy` con `proxy=<host>` |
| Configuración de la VM | `GET /nodes/{node}/qemu/{vmid}/config` (`ostype`, `agent`, `vga`, volúmenes CD/DVD) |
| Parseo del `.vv` generado | `VVFileParser` (mismas validaciones que un archivo descargado) |
| Auth | API token `PVEAPIToken=user@realm!name=secret` |
| Token | Keychain (`com.pawelwiecaszek.spiceclient.proxmox-token`) |
| TLS | CA del clúster + trust de macOS, o pin SHA-256 explícito; sin “skip” |
| CA del clúster | Se aprende del `.vv` generado por la API (no de un archivo descargado) |
| Reconexión | Pide un ticket nuevo a la API y reabre la sesión en la misma ventana |
| Consola manual | Sigue aceptando un `.vv` descargado desde la UI web |
| Consola VNC nativa | `POST /nodes/{node}/qemu/{vmid}/vncproxy` (`websocket=1`) + `wss://…/vncwebsocket?port=…&vncticket=…`, con el mismo token y la misma confianza TLS que la API |

Archivos principales:

- [`ProxmoxClient.swift`](../Packages/SpiceKit/Sources/Proxmox/ProxmoxClient.swift)
- [`ProxmoxModels.swift`](../Packages/SpiceKit/Sources/Proxmox/ProxmoxModels.swift)
- [`ProxmoxStore.swift`](../App/Proxmox/ProxmoxStore.swift)
- [`ProxmoxSettingsView.swift`](../App/Proxmox/ProxmoxSettingsView.swift)

Esto ya es una integración “limpia” en el sentido importante: **no scrapea la UI web**, usa la
API oficial, pide tickets frescos y valida el `.vv` con el mismo parser que un archivo local.

---

## 2. Bug corregido: la CA se escapaba dos veces

Proxmox devuelve el valor `ca` de `…/spiceproxy` ya escapado para el formato `.vv`:

```perl
# pve-access-control, PVE::AccessControl::remote_viewer_config
$cacert =~ s/\n/\\n/g;
```

El código anterior volvía a escapar `\` y `\n` al construir el `.vv`, produciendo
`ca=-----BEGIN...\\nMII...`. El parser devolvía un PEM de una sola línea, `PEM.certificates`
encontraba 0 certificados y la app rechazaba la conexión con “the CA certificate can't be
read”. El `.vv` descargado desde la web funcionaba porque ya venía escapado una sola vez.

Corrección aplicada en `ProxmoxClient.connectionFileText(from:)`: para `ca`, se convierten los
`\n` literales en saltos reales **antes** del escaping de GKeyFile. El PEM no contiene `\`, así
que no se pierde nada, y sigue pasando por las mismas validaciones (ancla única, `host-subject`,
`secure-channels`). Hay un test de regresión en `ProxmoxTests`.

Referencias: [issue #5](https://github.com/pawelwiecaszek/macos-spice-client/issues/5),
[PR #6](https://github.com/pawelwiecaszek/macos-spice-client/pull/6).

---

## 3. Cómo funciona el flujo SPICE de Proxmox

Para que la integración sea predecible, conviene tener claro el contrato:

1. La VM debe tener **Display = SPICE** y estar encendida.
2. La app pide un `.vv` a `POST /nodes/{node}/qemu/{vmid}/spiceproxy`.
3. Proxmox devuelve, entre otras claves:
   - `host=pvespiceproxy:<ticket>:<vmid>:<node>::<token>` — destino opaco del CONNECT;
   - `proxy=http://<proxy-host>:3128` — proxy HTTP de la sesión;
   - `tls-port=61000` — puerto TLS del proxy;
   - `ca=...` — CA del clúster, ya escapada;
   - `host-subject=...`, `secure-channels=...`, `delete-this-file=1`.
4. La app abre un `CONNECT pvespiceproxy:...` al proxy y, dentro del túnel, TLS contra el
   puerto 61000. El ticket caduca en decenas de segundos y es de un solo uso.
5. Para reconectar, **no** se reutiliza el ticket: se pide otro `.vv` a la API.

El parámetro `proxy` de la API es elegido por el cliente: todos los nodos del clúster ejecutan
`spiceproxy`, así que se puede usar el mismo host de la API (lo que hace la app hoy) o uno
distinto si hay NAT/reverse proxy. Ver
[API `spiceproxy`](https://pve.proxmox.com/pve-docs/api-viewer/#/nodes/%7Bnode%7D/qemu/%7Bvmid%7D/spiceproxy)
y el ejemplo oficial [`spice-example-sh`](https://git.proxmox.com/?p=pve-manager.git;a=blob_plain;f=spice-example-sh;hb=HEAD).

---

## 3.1 Avisos de configuración de la VM (2026-11-28)

Al conectar desde **Virtual Machines**, la app lee antes el endpoint
`GET /nodes/{node}/qemu/{vmid}/config` (mejor esfuerzo: si falla, la consola se abre sin
avisos) y lo modela con `ProxmoxVMConfig`:

- `ostype` se normaliza a `ProxmoxGuestOS` (Linux, Windows, otro, desconocido).
- `agent` indica si el QEMU Guest Agent está activado (`1` o `1,...`).
- **Proxmox no tiene una clave `display`**: el tipo de pantalla está en `vga`, y el valor
  `qxl` (`qxl2`…`qxl4` para varios monitores) es la opción "SPICE" de la UI web. La app
  expone `ProxmoxDisplay` a partir de `vga` y trata `virtio` como VirtIO-GPU.
- Los volúmenes `ide*/sata*/scsi*/virtio*/cdrom` con `media=cdrom` se decodifican como
  `ProxmoxConfigDiscImage`; los discos cloud-init y los discos normales se excluyen.

`ProxmoxConfigWarning` genera avisos **no bloqueantes** que se muestran en una tarjeta
descartable de la ventana Virtual Machines:

| Aviso | Motivo |
|---|---|
| Guest agent desactivado | Clipboard, envío de archivos y resize automático necesitan `spice-vdagent`; además hay que activar el agente en la VM. |
| Display distinto de SPICE | La opción SPICE de Proxmox usa QXL; el aviso recomienda cambiarla, pero la conexión se intenta igualmente. |
| Imagen DMG | Un DMG nunca es una imagen ISO/UDF válida como CD-ROM, ni aquí ni en Proxmox. |
| Formato de imagen no soportado | Solo `.iso`/`.img` (ISO 9660 o UDF) sirven como CD-ROM. |
| ISO que no coincide con el SO | Heurística por nombre (p. ej. ISO de Debian en una VM `win11`); solo avisa, nunca bloquea. |

Ningún aviso impide la conexión ni relaja TLS, `host-subject`, filtros USB o políticas del
`.vv`. El `ostype` solo se usa como guía: el mensaje del selector de ISO y la nota de
destino de envío de archivos se adaptan al SO, pero no cambian ninguna decisión de
seguridad. Si el token no puede leer `/config`, se continúa sin avisos.

La nota de destino de archivos es necesaria porque el protocolo FILE_XFER de SPICE no
transporta una ruta de destino: `spice-vdagent` guarda el archivo en su carpeta
configurada (en Windows el Escritorio del usuario; en Linux el Escritorio o Descargas
según el entorno y `--file-xfer-save-dir`). La app lo explica en la ayuda y en el tooltip
de la barra de envío; no inventa mensajes de protocolo.

---

## 3.2 Preparación de la VM para compartir carpetas (un botón)

La ventana **Virtual Machines** muestra un botón de llave inglesa en cada VM (y una
entrada equivalente en su menú contextual). Abre una hoja que:

1. Lee `GET …/config?current=1` (con `digest`) y muestra los valores actuales de
   display (`vga`), agente invitado (`agent`) y Spice Enhancements → Folder Sharing
   (`spice_enhancements`), sin cambiar nada.
2. Calcula un plan puro (`ProxmoxVMConfigurationPlan`) que solo propone:
   - `spice_enhancements` con `foldersharing=1`, conservando las demás claves
     (`videostreaming=all`, …);
   - `vga: qxl` solo si el display actual no es SPICE (se respetan `qxl2`…`qxl4`);
   - `agent: 1` solo si está desactivado, conservando `fstrim_cloned_disks`,
     `freeze-fs`, etc. Un `agent` ya activo no se reescribe.
   No toca `ostype`, discos, red, TLS ni ninguna otra opción.
3. Muestra la lista exacta de cambios y advierte del reinicio antes de escribir.
4. Aplica con `PUT …/config` (form-encoded, con `digest`) y después:
   - VM encendida → `reboot` suave y espera a que vuelva a `running`;
   - VM apagada → `start` y espera;
   - VM pausada → `resume` y espera (los ajustes de hardware pueden necesitar un
     reinicio posterior; la hoja lo explica).
5. Pregunta al agente por `guest-get-osinfo` (mejor esfuerzo) y muestra comandos
   copiables para el SO detectado. Si el agente no responde, no inventa la
   distribución: muestra pasos genéricos de Linux y cómo instalar/arrancar el
   agente; Windows queda como guía de solo lectura (la app no implementa
   LOCK/UNLOCK).

El token de API necesita `VM.Config.Options` (Spice Enhancements y agente),
`VM.Config.HWType` (display), `VM.PowerMgmt` (encender, reiniciar, reanudar) y
`VM.GuestAgent.Audit` (detección del SO), asignados al token y no solo a su
usuario. Un 403 de escritura se traduce a un error tipado que enumera esos
permisos. Si no se puede leer `/config`, la app distingue "no se puede verificar"
de "ya está configurada" y no escribe nada.

---

## 4. Mejoras recomendadas

### 4.1 Separar “host de API” de “host del proxy SPICE”

Hoy `ProxmoxClient.spiceConnectionFile` envía `proxy=server.host`. Funciona en el caso normal
(la UI web y la API están en el mismo host), pero falla en despliegues donde:

- la API se publica como `https://pve.example.com:443` detrás de un reverse proxy, y
- el proxy SPICE está en `pve1.example.com:3128` o en otra IP.

Propuesta:

- Añadir `spiceProxyHost: String?` a `ProxmoxServer` (y un campo en Ajustes › Proxmox).
- Enviar `proxy=spiceProxyHost ?? server.host`.
- Si el `.vv` devuelto trae un `proxy` distinto, respetarlo y validarlo con
  `HTTPConnect.isSafeTarget`.
- Test: servidor con API `pve.example.com` y proxy `10.0.0.10`; comprobar que el CONNECT va a
  `pvespiceproxy:...` y el proxy a `10.0.0.10:3128`.

### 4.2 Refrescar el nodo después de una migración

`ProxmoxVMRef` guarda `node` a partir del `.vv`. Si la VM migra en vivo, el nodo cambia y las
llamadas de estado/power/reconnect pueden ir al nodo equivocado.

Propuesta:

- Antes de una acción o reconexión, resolver `vmid` con `cluster/resources?type=vm` y usar el
  `node` actual.
- Si no aparece, devolver un error claro (“la VM ya no está en el clúster o no tienes
  permisos”).
- No cachear el nodo más allá de una sesión.

### 4.3 Permisos del token

Mantener el mínimo:

- `VM.Audit` para listar/estado.
- `VM.PowerMgmt` para start/stop/reboot.
- `VM.Console` para `spiceproxy`.

En Proxmox con *privilege separation*, el rol debe estar asignado **al token**, no solo al
usuario. La UI ya lo explica; conviene añadir un test/documento de permisos insuficientes
(401/403) y un mensaje que diga exactamente qué falta.

### 4.4 TLS y confianza

El comportamiento actual es correcto y estricto:

- CA del `.vv` como ancla adicional (no se desactiva el trust del sistema);
- `host-subject` cuando está presente;
- pin de hoja solo tras mostrar la huella al usuario;
- sin ruta de “skip verification”.

Recomendaciones:

- No aprender la CA de un `.vv` descargado (ya está bien resuelto: solo del `.vv` obtenido por
  la API ya verificada).
- Documentar que un certificado ACME sigue funcionando aunque haya CA de clúster.
- Añadir un test de regresión para “CA inválida → no conectar” y “fingerprint pinneado → solo
  esa hoja”.

### 4.5 Ticket y reconexión

Ya está bien: ticket nuevo al reconectar, ticket en memoria, `.vv` descargado con
`delete-this-file`. Recomendaciones:

- No reintentar la autenticación con el mismo ticket.
- Si la API dice que la VM está apagada/pausada, parar la reconexión y ofrecer “Start”.
- No pedir el `.vv` hasta justo antes de abrir la sesión (el ticket caduca).

### 4.6 Folder sharing (WebDAV)

Proxmox tiene una opción **Foldersharing** que añade el puerto `org.spice-space.webdav.0`.
El huésped necesita `spice-webdavd`. El wiki de Proxmox avisa de que el cliente oficial solo lo
soporta en Linux; eso es una limitación del cliente, no de PVE ni del protocolo.

Para que esta app lo aproveche:

1. Implementar el canal `SPICE_CHANNEL_PORT`/`webdav` (hoy solo está el enum `ChannelName`).
2. Exponer una carpeta local por WebDAV.
3. Probar con una VM Proxmox con “Foldersharing” activo y `spice-webdavd` instalado.

Sin eso, no hay forma de que el huésped escriba archivos en el Mac por SPICE. Ver
[`docs/COMPARACION-SPICE.md`](COMPARACION-SPICE.md) §6.

---

## 5. Identidad del fork y distribución

La distribución ya apunta al fork `TUTARI-LATAM`, pero la identidad *interna* de la app sigue
siendo la de `pawelwiecaszek`:

| Sitio | Valor actual | Riesgo |
|---|---|---|
| `Casks/macos-spice-client.rb` `url`/`homepage` | `github.com/TUTARI-LATAM/...` (corregido) | Ninguno de distribución; TUTARI aún no tiene ningún tag/release, así que `brew install` da 404 hasta el primero |
| `README.md` instalación/clon | `TUTARI-LATAM` (corregido) | Ninguno; avisa de que todavía no hay release |
| Workflow de release | Exige tag en `main`, cask apuntando a `$GITHUB_REPOSITORY` antes de publicar, y `force` para reemplazar un release ya publicado | Evita publicar código/tags antiguos o un cask que instale el DMG de otro repo |
| `PRODUCT_BUNDLE_IDENTIFIER` | `com.pawelwiecaszek.spiceclient` | Colisión de contenedor/Keychain si se instala junto al original |
| UTI `.vv` (`Info.plist`) | `com.pawelwiecaszek.spiceclient.vv` | Registro duplicado |
| Logger subsystem | `com.pawelwiecaszek.spiceclient` | Confusión en logs |
| Keychain service | `com.pawelwiecaszek.spiceclient.proxmox-token` | El token no se comparte con la app original (puede ser deseado) |

**Decisión pendiente (follow-up, fuera del cambio de distribución):** la identidad interna. El
cask/README/release ya no apuntan al upstream, pero el bundle ID, la UTI, el subsystem y el
Keychain siguen iguales para no migrar el contenedor ni el token en el mismo cambio. Antes del
primer release propio, decidir:

- **Opción A (rápida):** mantener bundle ID y solo cambiar cask/README. La app se instala
  “encima” del original; actualizaciones y contenedor se comparten.
- **Opción B (limpia):** cambiar bundle ID, UTI, subsystem y Keychain a `com.tutari...`,
  migrando el token si hace falta. Requiere probar el registro de `.vv` y el sandbox.

El script de DMG no decide esto; solo empaqueta. Ver [`docs/DMG.md`](DMG.md).

---

## 6. Checklist de integración “limpia”

- [x] API oficial, no scraping de la UI web.
- [x] Token en Keychain, nunca en logs/UserDefaults.
- [x] `.vv` generado por la API parseado con el mismo validador que uno descargado.
- [x] CA del clúster como ancla, `host-subject`, sin skip de TLS.
- [x] Ticket nuevo al reconectar.
- [x] Reintento acotado para `qmp command … timeout`.
- [x] Fix del doble escape de `ca`.
- [x] Lectura de `/config` + avisos de guest agent, display y discos (sin bloquear).
- [ ] Host de proxy SPICE configurable.
- [ ] Refresco de nodo tras migración.
- [x] Folder sharing WebDAV.
- [x] Preparación de la VM en un botón (spice_enhancements, vga, agent, reinicio) + detección del SO invitado.
- [x] Cask, README y workflow de release apuntan a TUTARI-LATAM (con guarda de URL).
- [ ] Identidad interna del fork (bundle ID, UTI, subsystem, Keychain) decidida y aplicada.
- [ ] Test de integración contra un PVE real (token con permisos mínimos, TLS, reconexión).

---

## 7. Pruebas sugeridas contra un PVE real

1. Token con solo `VM.Audit` → la lista funciona; power/console falla con 403 claro.
2. Token con `VM.Audit` + `VM.PowerMgmt` + `VM.Console` → todo funciona.
3. VM apagada → “Start” y espera; VM pausada → “Resume”.
4. Ticket caducado: descargar `.vv`, esperar > 30 s y abrirlo → error de ticket, no crash.
5. Reconexión: cortar red/vpn, restaurar y comprobar que pide ticket nuevo y vuelve.
6. VM migrada a otro nodo → el estado/power sigue funcionando (tras implementar 4.2).
7. Certificado autofirmado → pin tras comparar huella; certificado cambiado → rechazo.
8. VM con agente desactivado o display `std` → aviso visible y descartable; la consola
   se abre. VM con `ide2` apuntando a un `.dmg` → aviso de DMG inválido.
8. “Foldersharing” activo + `spice-webdavd` → carpeta visible en el huésped (tras implementar
   WebDAV).
9. Token con solo `VM.Audit` → el botón de preparación falla antes de escribir y el mensaje
   enumera VM.Config.Options, VM.Config.HWType, VM.PowerMgmt y VM.GuestAgent.Audit.
10. Token completo → preparar una VM encendida (reinicio), apagada (arranque) y pausada
    (reanudación); después, el mismo botón debe decir "ya configurada" sin reiniciar.
11. VM con agente invitado → la hoja detecta la distribución y muestra los comandos de su
    familia (apt/dnf/zypper/pacman). Sin agente → pasos genéricos y cómo instalarlo; una VM
    Windows debe mostrar solo la guía de solo lectura.
