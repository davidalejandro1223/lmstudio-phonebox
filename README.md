# lmstudio-phonebox

Recolector que muestra en un panel de [PhoneBox](https://github.com/ersinkoc/phonebox) el estado de un servidor
[LM Studio](https://lmstudio.ai) que corre **en otra máquina** (por ejemplo, un Mac Studio sin pantalla) o en la
misma. Funciona con LM Studio en **macOS, Linux y Windows**.
Es el equivalente al widget *llama-swap* de PhoneBox, pero para LM Studio, y **sin cambiar tus apps**: no hay proxy,
las apps siguen hablando con LM Studio en `:1234` como siempre.

| En el panel | De dónde sale |
|---|---|
| Modelos cargados, estado (en espera / generando), cola, contexto, tamaño | `lms ps --json` cada 5 s |
| Tokens y respuestas de hoy, por modelo | `lms log stream --source model --filter output --stats --json` |
| Velocidad (tok/s) y TTFT de la última respuesta | igual |
| Servidor encendido / apagado | `GET :1234/v1/models` |
| Aviso en el teléfono al cargar o descargar un modelo | `POST /api/notify` de PhoneBox |

Cada respuesta que genera LM Studio cuenta, venga de la app que venga, porque se lee del propio LM Studio.
**Los prompts y las respuestas nunca salen de la máquina de LM Studio**: con `--filter output` el texto llega al recolector, que lo
descarta sin leerlo; solo se envían recuentos de tokens, tiempos y nombres de modelos.

```
Máquina de LM Studio                              PC (PhoneBox)                 Teléfono
lms log stream / lms ps ──► lmstudio_phonebox.py ──HTTPS:8766──► agente ──USB/Wi-Fi──► widget
                     (launchd / systemd / tarea)  (clave webhook +
                                                   certificado fijado)
```

## Requisitos

- **LM Studio** (la app o su daemon `llmster`) con su CLI `lms`, que LM Studio instala en `~/.lmstudio/bin`
  (`%USERPROFILE%\.lmstudio\bin\lms.exe` en Windows). Si no está ahí, el recolector busca `lms` en el `PATH`.
- **Python 3.9+**, sin dependencias. En macOS sirve el de las herramientas de línea de comandos de Xcode
  (`/usr/bin/python3`); en Linux, el de tu distribución; en Windows, el de [python.org](https://www.python.org/downloads/).
- **PC con PhoneBox 0.11+** y el Wi-Fi activado: *Settings › General › Wi-Fi & Tailscale › Let the phone connect
  without the USB cable*, luego **Save** y **Restart to apply**. En esa misma sección está la **webhook key**.
  Si el PC tiene firewall, abre el puerto TCP 8766 para la red local.
  Si LM Studio y PhoneBox están en el **mismo equipo**, no hace falta nada de esto: usa `http://127.0.0.1:8765`.

## Instalación

Los instaladores preguntan la dirección de PhoneBox (`https://IP-DEL-PC:8766`) y la webhook key, muestran la huella
SHA-256 del certificado de PhoneBox y piden confirmarla. Compárala en el PC de PhoneBox con:

```sh
echo | openssl s_client -connect 127.0.0.1:8766 2>/dev/null | openssl x509 -noout -fingerprint -sha256
```

La configuración queda en `~/.config/lmstudio-phonebox/config.json` (solo legible por tu usuario: contiene la clave);
ver [`config.example.json`](config.example.json) para todas las opciones.

### macOS

```sh
git clone https://github.com/davidalejandro1223/lmstudio-phonebox.git
cd lmstudio-phonebox
./install.sh
```

Instala un servicio de launchd:

- **`--daemon`** (por defecto si nadie tiene la sesión gráfica abierta, el caso de un servidor sin pantalla):
  un *LaunchDaemon* que se ejecuta como tu usuario y arranca con el Mac, sin iniciar sesión. Pide `sudo` una vez.
- **`--agent`** (por defecto si tienes la sesión abierta): un *LaunchAgent*, sin `sudo`, que solo corre con la
  sesión iniciada.

Registro: `~/Library/Logs/lmstudio-phonebox.log`. Quitarlo: `./uninstall.sh [--purge]`.

### Linux

```sh
git clone https://github.com/davidalejandro1223/lmstudio-phonebox.git
cd lmstudio-phonebox
./install.sh
```

Instala un servicio de usuario de systemd (`lmstudio-phonebox.service`, sin `sudo`) y activa *linger* para que
arranque con el equipo aunque no inicies sesión (puede pedir tu contraseña; si no se puede, arranca al iniciar sesión).

```sh
systemctl --user status lmstudio-phonebox      # estado
journalctl --user -u lmstudio-phonebox -f      # registro
./uninstall.sh [--purge]                       # quitarlo
```

### Windows

En PowerShell:

```powershell
git clone https://github.com/davidalejandro1223/lmstudio-phonebox.git
cd lmstudio-phonebox
powershell -ExecutionPolicy Bypass -File .\install.ps1
```

Crea una tarea programada (`lmstudio-phonebox`) que corre sin ventana con `pythonw`:

- **por defecto**, al iniciar sesión, sin permisos de administrador;
- **`-AtStartup`**, al arrancar Windows aunque nadie inicie sesión (PowerShell como administrador).

Registro: `%LOCALAPPDATA%\lmstudio-phonebox\lmstudio-phonebox.log`. Quitarlo: `.\uninstall.ps1 [-Purge]`.

### Sin preguntas y pruebas

```sh
PHONEBOX_URL=https://192.168.1.10:8766 WEBHOOK_KEY=... PHONEBOX_CERT_SHA256=... ./install.sh   # macOS / Linux
PHONEBOX_URL=http://127.0.0.1:8765 ./install.sh     # PhoneBox en el mismo equipo
```

```powershell
.\install.ps1 -PhoneBoxUrl https://192.168.1.10:8766 -CertSha256 <huella>   # solo pide la clave
```

```sh
python3 lmstudio_phonebox.py --once --dry-run   # muestra lo que enviaría, sin enviar
python3 lmstudio_phonebox.py --once             # envía una vez
```

## El widget (en el PC)

Abre <http://127.0.0.1:8765> › **Pages**, añade un widget **Custom HTML** y pega el contenido de
[`widget.html`](widget.html). Muestra tokens y respuestas de hoy, tok/s de la última respuesta, peticiones activas y
en cola, y la lista de modelos cargados con su estado. Un tamaño de 6 × 3 celdas o más le va bien.

Para algo más simple, un widget **Pushed value** con la clave `lmstudio` (estilo lista) también funciona: el valor
incluye `value`, `sub`, `level` e `items`.

Si el recolector se para, el valor caduca solo (4 × `heartbeat_seconds`) y el widget avisa de que no hay datos.

## Datos enviados

Clave `lmstudio` en `POST /api/push/lmstudio`:

```jsonc
{
  "title": "LM Studio", "value": "12k", "unit": "tok hoy", "sub": "1 cargado · 59 tok/s", "level": "ok",
  "items": [{ "label": "ornith-1.5-35b-a3b", "value": "en espera", "level": "ok" }],
  "lmstudio": {
    "host": "Mac-Studio", "server_up": true, "active": 0, "queued": 0,
    "loaded": [{ "id": "...", "status": "idle", "queued": 0, "context": 131072, "size_bytes": 22616285280, "quant": "Q4_K_M" }],
    "today": { "requests": 42, "prompt_tokens": 9000, "predicted_tokens": 3000, "total_tokens": 12000, "by_model": {} },
    "last": { "model": "...", "tokens_per_second": 59.3, "ttft_seconds": 0.64, "prompt_tokens": 16, "predicted_tokens": 40 }
  }
}
```

Los contadores del día se guardan en `~/.cache/lmstudio-phonebox/state.json` y se reinician a medianoche (hora local
de la máquina de LM Studio).

## Límites

- `lms log stream` entrega las estadísticas **al terminar** cada respuesta; "activas" sale del estado de `lms ps`
  (`generating`, cola), consultado cada `poll_seconds`.
- Las respuestas cortadas por el cliente antes de terminar pueden no contarse.
- Probado con LM Studio (`llmster`) en macOS 26 y con el instalador de Linux (systemd) en Manjaro, con PhoneBox 0.11.0.
  El instalador de Windows no se ha probado todavía en un equipo Windows. No es un proyecto oficial de PhoneBox ni de
  LM Studio.

## Licencia

MIT
