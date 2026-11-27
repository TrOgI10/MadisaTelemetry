# Madisa Telemetry Suite — v2.0.0

Plataforma empresarial de supervisión en tiempo real para terminales TPV y servidores Windows.

## Arquitectura General

```text
MadisaTelemetry/
├── agent/                          # Agente Windows (PowerShell 5.1+ y compilador .exe)
│   ├── agent-snapshot.ps1          # Recolector v2 con device_id persistente y autoinstalación
│   ├── build-exe.ps1               # Generador de ejecutable autónomo (.exe)
│   ├── config.json                 # Plantilla de configuración local
│   ├── install-agent.bat           # Instalador auxiliar con privilegios de Administrador
│   └── MadisaTelemetryAgent.xml    # Plantilla de tarea programada (intervalo PT5M)
├── frontend/                       # Dashboard web (Vue 3 + Vite + Tailwind CSS + Firebase)
│   ├── src/
│   │   ├── components/             # LoginView, TerminalCard, RecentActivitySection, AdminPanel, modales
│   │   ├── composables/            # useTheme, useUserRole (ADMIN / USER)
│   │   ├── utils/                  # Normalización de delegaciones, evaluación, actividad y duplicados
│   │   ├── types/telemetry.ts      # Tipos TypeScript v2
│   │   ├── App.vue                 # Vista principal de monitorización y control
│   │   └── firebase.ts             # Inicialización SDK Firebase (soporte env VITE_FIREBASE_*)
│   ├── firebase.json               # Configuración de Firebase Hosting
│   └── package.json
├── functions/                      # Cloud Functions v2 (ingesta segura vía Firebase Admin SDK)
│   └── src/index.ts                # Endpoint reportTelemetry (x-madisa-key desde Secret Manager)
├── firestore.rules                 # Reglas de seguridad Firestore (roles ADMIN / USER)
├── firebase.json                   # Configuración unificada raíz (Firestore, Functions, Hosting)
└── README.md                       # Documentación v2
```

---

## Novedades de la Versión v2.0.0

### 1. Delegaciones Estandarizadas + Menorca (`MAH`)
Todas las vistas del dashboard, la Cloud Function y el agente utilizan códigos cortos estándar:
- `BCN` — Barcelona
- `PMI` — Palma
- `IBZ` — Ibiza
- `MAD` — Madrid
- `MAH` — Menorca *(nueva en v2)*

**Retrocompatibilidad automática:** Los registros antiguos con valores completos (`BARCELONA`, `PALMA`, `IBIZA`, `MADRID`, `MENORCA`, `MAHÓN`, etc.) se normalizan automáticamente en lectura, filtrado y nuevos envíos sin romper documentos existentes en Firestore.

### 2. Prevención de Duplicados (`device_id` persistente)
- En v1, el identificador de documento en Firestore era `CLIENT_ID_HOSTNAME`, lo que generaba equipos duplicados cuando cambiaba el `COMPUTERNAME` o `client_name`.
- En v2, el agente asigna y persiste un **`device_id`** único en `C:\Madisa\Telemetry\config.json` (derivado del `MachineGuid` de Windows o UUID generado si no existiera) como clave del documento en Firestore (`terminals/{device_id}`).
- Los campos `terminal_id` (hostname) y `client_name` pasan a actualizarse dentro del **mismo documento**.
- En ingesta (`reportTelemetry`), si el agente envía `legacy_doc_id` y no pertenece a otro equipo distinto, el documento heredado se consolida automáticamente. Adicionalmente, el **Panel de Control** detecta posibles duplicados heredados para revisarlos y eliminarlos con seguridad.

### 3. Pantalla Principal: Últimos `10` / `25` / `50` Registros y Cambios
En la vista general de monitorización (respetando el filtro de delegación activo), se muestran los reportes ordenados por fecha más reciente:
- Selector interactivo para mostrar **`10`** (por defecto), **`25`** o **`50`** entradas.
- Cada entrada resume el estado/semáforo (`Óptimo`, `Revisión`, `Crítico`, `Offline`), métricas clave (`CPU`, `RAM`, `Disco C:`, `SQL Server`), hora relativa y exacta, y los **cambios detectados respecto al estado anterior** (cambio de hostname, nombre interno, delegación, estado/Offline, desfase horario, SQL Server o último apagado).
- Al hacer clic en cualquier registro se abre el modal con el detalle completo del terminal.

### 4. Roles (`ADMIN` / `USER`) y Panel de Control
- Los roles se gestionan en Firestore en la colección `users/{uid}` (campo `role`: `"ADMIN"` o `"USER"`), con soporte opcional para Custom Claims de Firebase Auth.
- **Fallback seguro:** Si un usuario autenticado no tiene documento en `users/{uid}` o tiene un valor distinto a `ADMIN`, opera automáticamente como **`USER`**.
- **`USER`:** Acceso de solo consulta y supervisión. No tiene acceso al Panel de Control ni a acciones destructivas.
- **`ADMIN`:** Acceso al **Panel de Control** con:
  - Listado completo de equipos y **eliminación segura en Firestore** mediante modal de confirmación explícita.
  - Pestaña de **Duplicados Detectados** para limpiar documentos heredados de v1 sin pérdida de datos.
  - Pestaña de **Roles de Usuario** para asignar o cambiar permisos `ADMIN` / `USER`.

---

## Agente Autónomo Windows (`.exe`)

### Compilación reproducible en Windows
Desde PowerShell en la carpeta `agent/`:

```powershell
# Compilación automática (usa ps2exe si está instalado, o csc.exe .NET 4.x sin dependencias externas)
powershell -NoProfile -ExecutionPolicy Bypass -File .\build-exe.ps1
```

Esto verifica la sintaxis PowerShell 5.1+ de `agent-snapshot.ps1` y genera `agent/dist/MadisaTelemetryAgent.exe`.
Si deseas usar explícitamente `ps2exe`:
```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\build-exe.ps1 -InstallPs2Exe -UsePs2Exe
```

### Instalación y uso en equipos TPV / Servidores
Al ejecutar `MadisaTelemetryAgent.exe` (como Administrador o aceptando la elevación UAC):
1. Abre un **asistente guiado** en consola que solicita y valida `client_id`, `client_name` (sugiere el `COMPUTERNAME` actual) y `delegation` (`PMI`, `IBZ`, `MAD`, `BCN`, `MAH` por número o código) con resumen de confirmación antes de guardar.
2. Crea automáticamente `C:\Madisa\Telemetry` y copia el ejecutable a `C:\Madisa\Telemetry\MadisaTelemetryAgent.exe`.
3. Guarda `C:\Madisa\Telemetry\config.json` preservando el `device_id` persistente del equipo (si ya existe, lo conserva junto a `project_id` y `zone`).
4. Registra la tarea programada `MadisaTelemetryAgent` en Windows (`schtasks`, cada 5 minutos como `NT AUTHORITY\SYSTEM`, usando `-Run -Silent` sin pedir entrada por teclado).
5. Ejecuta inmediatamente el primer ciclo de telemetría.

También admite parámetros para despliegue desatendido:
```cmd
MadisaTelemetryAgent.exe -Install -Silent -ClientId "CLI-001" -ClientName "TPV BARRA" -Delegation "MAH"
```

> **Modo Spark vs Blaze:** En el **plan Spark (gratuito)** el agente envía automáticamente por Firestore REST API con validación de esquema en `firestore.rules` (sin necesidad de `ingest_url` ni Cloud Functions). Si en el futuro actualizas a **Blaze**, puedes desplegar `functions/` (`reportTelemetry`), configurar `-IngestUrl` / `-ApiKey` y restringir `create, update` en `firestore.rules` exclusivamente a `isAdmin()`.

---

## Seguridad y Despliegue

### Auditoría aplicada en v2
- **Reglas de Firestore (`firestore.rules`):** Lectura restringida a usuarios autenticados; eliminación de equipos y gestión de usuarios/roles restringida estrictamente a `ADMIN` (previene auto-escalada de privilegios en `users/{uid}`); validación de esquema y whitelist de campos para reportes del agente en modo Spark.
- **Secreto de ingesta (opcional en plan Blaze):** Eliminada la API key hardcodeada en `functions/src/index.ts`; ahora se lee desde Firebase Secret Manager (`MADISA_API_KEY`) con comparación en tiempo constante (`crypto.timingSafeEqual`).
- **Auto-actualización del agente:** Deshabilitada por defecto en modo `.exe` y validada mediante parser AST de PowerShell (`PSParser::Tokenize`) antes de reemplazar el script en modo `.ps1`.
- **Sanitización JSON y logs:** Escape completo de caracteres de control en payloads JSON y rotación automática de `agent.log` (> 2 MB).

### Comandos de despliegue

1. **Validar tests y compilar el Frontend:**
   ```bash
   cd frontend
   npm ci
   npm test
   npm run build
   ```

2. **Desplegar reglas de Firestore y Hosting en plan Spark (desde la raíz):**
   ```bash
   firebase deploy --only firestore:rules,hosting
   ```

3. *(Opcional — solo si el proyecto pasa al plan Blaze)* **Configurar secreto y desplegar Cloud Functions:**
   ```bash
   firebase functions:secrets:set MADISA_API_KEY
   firebase deploy --only functions
   ```

4. **Asignar el primer `ADMIN` en Firestore:**
   Crear en Firebase Console el documento `users/{UID_DEL_ADMIN}` con:
   ```json
   {
     "email": "admin@madisa.com",
     "role": "ADMIN"
   }
   ```
