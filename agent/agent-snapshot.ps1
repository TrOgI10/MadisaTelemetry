# ==============================================================================
# MADISA TELEMETRY - AGENTE TPV GENÉRICO
# ==============================================================================
param (
    [string]$OutputDir = "C:\Madisa\Telemetry"
)

$ErrorActionPreference = "SilentlyContinue"

# Garantizar existencia de directorio
if (-not (Test-Path $OutputDir)) {
    New-Item -ItemType Directory -Path $OutputDir -Force | Out-Null
}

$logFile    = Join-Path -Path $OutputDir -ChildPath "agent.log"
$configFile = Join-Path -Path $OutputDir -ChildPath "config.json"

function Write-AgentLog ([string]$msg) {
    $timestamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    "[$timestamp] $msg" | Out-File -FilePath $logFile -Append -Encoding UTF8
}

function ConvertTo-EscapedJsonString ([string]$val) {
    if ($null -eq $val) { return "" }
    return $val.Replace('\', '\\').Replace('"', '\"').Replace("`r", " ").Replace("`n", " ")
}

function Get-LastShutdownInfo {
    $result = [ordered]@{
        event_id    = $null
        category    = "unknown"
        label       = "Sin registro reciente"
        detail      = ""
        occurred_at = $null
    }

    try {
        # IDs en log System (PS 5.1+):
        # 41: Kernel-Power (pérdida de energía / apagón brusco)
        # 6008: Apagado inesperado previo (corte de luz / cuelgue)
        # 1074: Apagado/reinicio iniciado por usuario, app o actualización
        # 1076: Motivo tras apagado inesperado
        # 6006: Apagado limpio del servicio de eventos
        $events = Get-WinEvent -FilterHashtable @{
            LogName = 'System'
            Id      = @(41, 6008, 1074, 1076, 6006)
        } -MaxEvents 15 -ErrorAction SilentlyContinue

        if (-not $events -or @($events).Count -eq 0) {
            return $result
        }

        $targetEvent = @($events) | Where-Object { $_.Id -in @(41, 6008, 1074, 1076) } | Select-Object -First 1
        if (-not $targetEvent) {
            $targetEvent = @($events) | Select-Object -First 1
        }

        $eventId = [int]$targetEvent.Id
        $result.event_id    = $eventId
        $result.occurred_at = $targetEvent.TimeCreated.ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")

        switch ($eventId) {
            41 {
                $result.category = "power_loss"
                $result.label    = "Corte de luz / Apagón brusco"
                $result.detail   = "Kernel-Power (ID 41): pérdida repentina de alimentación o reinicio brusco."
            }
            6008 {
                $result.category = "power_loss"
                $result.label    = "Corte de luz / Apagado inesperado"
                $result.detail   = "Evento 6008: el equipo se apagó de forma inesperada sin cierre limpio."
            }
            1074 {
                # En evento 1074 (User32): [0]=Proceso, [2]=Código motivo, [4]=Acción, [6]=Usuario
                $procName   = if ($targetEvent.Properties.Count -gt 0) { [string]$targetEvent.Properties[0].Value } else { "" }
                $reasonCode = if ($targetEvent.Properties.Count -gt 2) { [string]$targetEvent.Properties[2].Value } else { "" }
                $actionType = if ($targetEvent.Properties.Count -gt 4) { [string]$targetEvent.Properties[4].Value } else { "" }
                $userName   = if ($targetEvent.Properties.Count -gt 6) { [string]$targetEvent.Properties[6].Value } else { "" }

                $isRestart = ($actionType -match "restart|reinici")

                if ($reasonCode -match "0x80020002|0x80020003|0x80020010" -or $procName -match "TrustedInstaller|TiWorker|wuauclt|UsoClient|MoUsoCoreWorker") {
                    $result.category = "system_update"
                    $result.label    = if ($isRestart) { "Reinicio por actualizaciones" } else { "Apagado por actualizaciones" }
                    $result.detail   = "Mantenimiento o actualizaciones de Windows ($procName)."
                }
                elseif ($procName -match "wininit\.exe|explorer\.exe|shutdown\.exe|RuntimeBroker\.exe") {
                    $result.category = "manual_user"
                    $result.label    = if ($isRestart) { "Reinicio manual / Boton" } else { "Apagado manual / Boton" }
                    $result.detail   = if ($userName) { "Iniciado manualmente ($userName)." } else { "Iniciado manualmente desde Windows o Boton de encendido." }
                }
                else {
                    $result.category = "software_planned"
                    $result.label    = if ($isRestart) { "Reinicio programado / App" } else { "Apagado programado / App" }
                    $result.detail   = "Iniciado por proceso del sistema o aplicación ($procName)."
                }
            }
            1076 {
                $result.category = "power_loss"
                $result.label    = "Apagado inesperado confirmado"
                $result.detail   = "Evento 1076: motivo de apagado inesperado registrado tras el arranque."
            }
            6006 {
                $result.category = "clean_shutdown"
                $result.label    = "Apagado limpio del sistema"
                $result.detail   = "Evento 6006: cierre ordenado de servicios."
            }
        }
    }
    catch {
        $result.category = "unknown"
        $result.label    = "No disponible"
        $result.detail   = "No se pudo consultar el visor de eventos."
    }

    return $result
}

# ------------------------------------------------------------------------------
# 0. Cargar Configuración del Cliente desde config.json
# ------------------------------------------------------------------------------
$ProjectId   = "loho-3ca05"
$ClientId    = "#" # NOMBRE CLIENTE
$ClientName  = "#" # DISPOSITIVO
$Delegation  = "PALMA" # DELEGACIÓN
$Zone        = 1

if (Test-Path $configFile) {
    try {
        $cfg = Get-Content -Path $configFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($cfg.project_id)     { $ProjectId  = [string]$cfg.project_id }
        if ($cfg.client_id)      { $ClientId   = [string]$cfg.client_id }
        if ($cfg.client_name)    { $ClientName = [string]$cfg.client_name }
        if ($cfg.delegation)     { $Delegation = [string]$cfg.delegation }
        if ($null -ne $cfg.zone) { $Zone       = [int]$cfg.zone }
    } catch {
        Write-AgentLog "AVISO: Error leyendo config.json, usando parametros por defecto."
    }
} else {
    $template = [ordered]@{
        project_id  = $ProjectId
        client_id   = $ClientId
        client_name = $ClientName
        delegation  = $Delegation
        zone        = $Zone
    }
    $template | ConvertTo-Json -Depth 2 | Set-Content -Path $configFile -Encoding UTF8
    Write-AgentLog "CONFIG: config.json no existía. Se ha generado la plantilla inicial."
}

# ------------------------------------------------------------------------------
# 1. Rutina de Auto-Actualización Silenciosa e Inmune a Caché
# ------------------------------------------------------------------------------
$CurrentVersion  = "1.3.0"
$TargetScript    = Join-Path -Path $OutputDir -ChildPath "agent-snapshot.ps1"
$BaseUrl         = "https://raw.githubusercontent.com/TrOgI10/MadisaTelemetry/main/agent/agent-snapshot.ps1"
$UpdateScriptUrl = "$BaseUrl`?nocache=$([DateTime]::UtcNow.Ticks)"
$tempScriptPath  = Join-Path -Path $OutputDir -ChildPath "agent-snapshot.tmp"
$wc              = $null

try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $wc = New-Object System.Net.WebClient
    $wc.Headers.Add("User-Agent", "MadisaTelemetryAgent")
    $wc.Headers.Add("Cache-Control", "no-cache")
    $wc.Headers.Add("Pragma", "no-cache")

    $wc.DownloadFile($UpdateScriptUrl, $tempScriptPath)

    if (Test-Path $tempScriptPath) {
        $tempContent = Get-Content -Path $tempScriptPath -Raw -Encoding UTF8
        if ($tempContent -match '\$CurrentVersion\s*=\s*"([^"]+)"') {
            $remoteVersion = $matches[1]
            if ($remoteVersion -ne $CurrentVersion) {
                Write-AgentLog "UPDATE: Nueva version detectada ($remoteVersion vs local $CurrentVersion). Aplicando..."
                [System.IO.File]::WriteAllText($TargetScript, $tempContent, [System.Text.Encoding]::UTF8)
                Write-AgentLog "OK: Script local actualizado exitosamente a la version $remoteVersion."
            } else {
                Write-AgentLog "CHECK: Version al dia ($CurrentVersion). No requiere actualizacion."
            }
        } else {
            Write-AgentLog "UPDATE_ALERTA: El contenido descargado no contiene CurrentVersion (posible 404 o repo privado)."
        }
    }
} catch {
    Write-AgentLog "UPDATE_ERROR: $($_.Exception.Message)"
} finally {
    if ($wc) { $wc.Dispose() }
    if (Test-Path $tempScriptPath) {
        Remove-Item -Path $tempScriptPath -Force -ErrorAction SilentlyContinue
    }
}

# ------------------------------------------------------------------------------
# 2. Recolección de Métricas de Telemetría
# ------------------------------------------------------------------------------
try {
    $computerName = if ($env:COMPUTERNAME) { $env:COMPUTERNAME } else { "UNKNOWN-PC" }
    $docId = ("{0}_{1}" -f $ClientId, $computerName).ToUpper()

    $os = Get-CimInstance -ClassName Win32_OperatingSystem -OperationTimeoutSec 10
    $cpuLoad = (Get-CimInstance -ClassName Win32_Processor -OperationTimeoutSec 10 | Measure-Object -Property LoadPercentage -Average).Average
    if ($null -eq $cpuLoad) { $cpuLoad = 0 }

    $totalRamGb = if ($os -and $os.TotalVisibleMemorySize) { [math]::Round($os.TotalVisibleMemorySize / 1MB, 2) } else { 0 }
    $freeRamGb  = if ($os -and $null -ne $os.FreePhysicalMemory) { [math]::Round($os.FreePhysicalMemory / 1MB, 2) } else { 0 }
    $usedRamGb  = [math]::Round([math]::Max(0, $totalRamGb - $freeRamGb), 2)
    $ramPercent = if ($totalRamGb -gt 0) { [math]::Round(($usedRamGb / $totalRamGb) * 100, 2) } else { 0 }

    $driveC          = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='C:'" -OperationTimeoutSec 10
    $diskTotalGb     = if ($driveC -and $driveC.Size -gt 0) { [math]::Round($driveC.Size / 1GB, 2) } else { 0 }
    $diskFreeGb      = if ($driveC -and $null -ne $driveC.FreeSpace) { [math]::Round($driveC.FreeSpace / 1GB, 2) } else { 0 }
    $diskUsedGb      = if ($driveC -and $driveC.Size -gt 0) { [math]::Round(($driveC.Size - $driveC.FreeSpace) / 1GB, 2) } else { 0 }
    $diskPercentFree = if ($driveC -and $driveC.Size -gt 0) { [math]::Round(($driveC.FreeSpace / $driveC.Size) * 100, 2) } else { 0 }

    if ($os -and $os.LastBootUpTime) {
        $uptime      = (Get-Date) - $os.LastBootUpTime
        $uptimeHours = [math]::Round($uptime.TotalHours, 1)

        if ($uptime.Days -gt 0) {
            $uptimeHuman = "{0} d {1} h" -f $uptime.Days, $uptime.Hours
        } elseif ($uptime.Hours -gt 0) {
            $uptimeHuman = "{0} h {1} min" -f $uptime.Hours, $uptime.Minutes
        } else {
            $uptimeHuman = "{0} min" -f $uptime.Minutes
        }

        $uptimeFormatted = "{0}:{1:D2}:{2:D2}:{3:D2}" -f [int]$uptime.Days, $uptime.Hours, $uptime.Minutes, $uptime.Seconds
    } else {
        $uptimeHours     = 0
        $uptimeHuman     = "Desconocido"
        $uptimeFormatted = "0:00:00:00"
    }

    $sqlService = Get-Service -Name "MSSQLSERVER" -ErrorAction SilentlyContinue
    $sqlStatus  = if ($sqlService) { $sqlService.Status.ToString() } else { "NotInstalled" }
    $spoolJobs  = (Get-CimInstance -ClassName Win32_PrintJob -OperationTimeoutSec 10 -ErrorAction SilentlyContinue | Measure-Object).Count

    $lastShutdown = Get-LastShutdownInfo

    # Red: IP Privada Local Real e IP Pública
    $localIp = (Get-NetRoute -DestinationPrefix "0.0.0.0/0" -ErrorAction SilentlyContinue |
        Sort-Object -Property RouteMetric |
        Select-Object -First 1 |
        ForEach-Object {
            (Get-NetIPAddress -InterfaceIndex $_.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue).IPAddress
        })

    if ([string]::IsNullOrWhiteSpace($localIp)) {
        $localIp = (Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { 
                $_.IPAddress -notlike "127.*" -and 
                $_.IPAddress -notlike "169.254.*" -and
                $_.IPAddress -notlike "192.168.56.*" -and
                $_.InterfaceAlias -notmatch "VirtualBox|VMware|vEthernet|Loopback|WSL|Docker"
            } |
            Select-Object -First 1).IPAddress
    }
    if ([string]::IsNullOrWhiteSpace($localIp)) { $localIp = "No disponible" }

    $publicIp = "No disponible"
    $ipEndpoints = @(
        "https://api.ipify.org",
        "https://icanhazip.com",
        "https://ident.me"
    )

    foreach ($endpoint in $ipEndpoints) {
        $wcIp = $null
        try {
            $wcIp = New-Object System.Net.WebClient
            $wcIp.Headers.Add("User-Agent", "Mozilla/5.0 (Windows NT 10.0; Win64; x64)")
            $wcIp.Headers.Add("Cache-Control", "no-cache")

            $res = ($wcIp.DownloadString($endpoint)).Trim()
            if ($res -match '^\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}$') {
                $publicIp = $res
                break
            }
        } catch {
        } finally {
            if ($wcIp) { $wcIp.Dispose() }
        }
    }

    # Procesos Principales (Top 3 por RAM y Top 3 por CPU)
    $ci = [System.Globalization.CultureInfo]::InvariantCulture
    $allProcesses = Get-Process -ErrorAction SilentlyContinue

    $rawTopRam = $allProcesses | Where-Object { $_.WorkingSet64 -gt 0 } | Sort-Object -Property WorkingSet64 -Descending | Select-Object -First 3
    $topRamLocal = @()
    $topRamJsonItems = @()

    foreach ($p in $rawTopRam) {
        $ramMb = [math]::Round($p.WorkingSet64 / 1MB, 1)
        $pName = [string]$p.ProcessName

        $topRamLocal += [ordered]@{
            name   = $pName
            ram_mb = $ramMb
        }

        $topRamJsonItems += '{"mapValue":{"fields":{"name":{"stringValue":"' + (ConvertTo-EscapedJsonString $pName) + '"},"ram_mb":{"doubleValue":' + $ramMb.ToString($ci) + '}}}}'
    }

    $rawTopCpu = $allProcesses | Where-Object { $null -ne $_.CPU -and $_.CPU -gt 0 } | Sort-Object -Property CPU -Descending | Select-Object -First 3
    $topCpuLocal = @()
    $topCpuJsonItems = @()

    foreach ($p in $rawTopCpu) {
        $cpuSec = [math]::Round([double]$p.CPU, 1)
        $pName = [string]$p.ProcessName

        $topCpuLocal += [ordered]@{
            name        = $pName
            cpu_seconds = $cpuSec
        }

        $topCpuJsonItems += '{"mapValue":{"fields":{"name":{"stringValue":"' + (ConvertTo-EscapedJsonString $pName) + '"},"cpu_seconds":{"doubleValue":' + $cpuSec.ToString($ci) + '}}}}'
    }

    $localData = [ordered]@{
        id          = $docId
        client_id   = $ClientId
        client_name = $ClientName
        delegation  = $Delegation
        zone        = $Zone
        terminal_id = $computerName
        timestamp   = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        system      = [ordered]@{
            ip_private          = $localIp
            ip_public           = $publicIp
            cpu_usage_percent   = [int]$cpuLoad
            ram_used_gb         = $usedRamGb
            ram_total_gb        = $totalRamGb
            ram_usage_percent   = $ramPercent
            disk_c_total_gb     = $diskTotalGb
            disk_c_free_gb      = $diskFreeGb
            disk_c_used_gb      = $diskUsedGb
            disk_c_percent_free = $diskPercentFree
            sql_service_status  = $sqlStatus
            print_spooler_jobs  = $spoolJobs
            uptime_hours        = $uptimeHours
            uptime_human        = $uptimeHuman
            uptime_formatted    = $uptimeFormatted
            last_shutdown       = $lastShutdown
            top_ram_processes   = $topRamLocal
            top_cpu_processes   = $topCpuLocal
        }
    }

    $jsonPath = Join-Path -Path $OutputDir -ChildPath "snapshot.json"
    $localData | ConvertTo-Json -Depth 6 | Set-Content -Path $jsonPath -Encoding UTF8

    # --------------------------------------------------------------------------
    # 3. Enviar Telemetría a Firestore REST API
    # --------------------------------------------------------------------------
    $topRamArrayJson = if ($topRamJsonItems.Count -gt 0) { ($topRamJsonItems -join ",") } else { "" }
    $topCpuArrayJson = if ($topCpuJsonItems.Count -gt 0) { ($topCpuJsonItems -join ",") } else { "" }

    $eventIdField = if ($null -ne $lastShutdown.event_id) {
        '"event_id": { "integerValue": ' + [int]$lastShutdown.event_id + ' },'
    } else {
        '"event_id": { "nullValue": null },'
    }

    $occurredAtField = if ($lastShutdown.occurred_at) {
        '"occurred_at": { "stringValue": "' + (ConvertTo-EscapedJsonString $lastShutdown.occurred_at) + '" }'
    } else {
        '"occurred_at": { "nullValue": null }'
    }

    $lastShutdownFirestoreJson = @"
{
  "mapValue": {
    "fields": {
      $eventIdField
      "category": { "stringValue": "$(ConvertTo-EscapedJsonString $lastShutdown.category)" },
      "label": { "stringValue": "$(ConvertTo-EscapedJsonString $lastShutdown.label)" },
      "detail": { "stringValue": "$(ConvertTo-EscapedJsonString $lastShutdown.detail)" },
      $occurredAtField
    }
  }
}
"@

    $firestorePayload = @"
{
  "fields": {
    "client_id": { "stringValue": "$(ConvertTo-EscapedJsonString $ClientId)" },
    "client_name": { "stringValue": "$(ConvertTo-EscapedJsonString $ClientName)" },
    "delegation": { "stringValue": "$(ConvertTo-EscapedJsonString $Delegation)" },
    "zone": { "integerValue": $Zone },
    "terminal_id": { "stringValue": "$(ConvertTo-EscapedJsonString $computerName)" },
    "timestamp": { "stringValue": "$($localData.timestamp)" },
    "system": {
      "mapValue": {
        "fields": {
          "ip_private": { "stringValue": "$(ConvertTo-EscapedJsonString $localIp)" },
          "ip_public": { "stringValue": "$(ConvertTo-EscapedJsonString $publicIp)" },
          "cpu_usage_percent": { "integerValue": $([int]$cpuLoad) },
          "ram_used_gb": { "doubleValue": $($usedRamGb.ToString($ci)) },
          "ram_total_gb": { "doubleValue": $($totalRamGb.ToString($ci)) },
          "ram_usage_percent": { "doubleValue": $($ramPercent.ToString($ci)) },
          "disk_c_total_gb": { "doubleValue": $($diskTotalGb.ToString($ci)) },
          "disk_c_free_gb": { "doubleValue": $($diskFreeGb.ToString($ci)) },
          "disk_c_used_gb": { "doubleValue": $($diskUsedGb.ToString($ci)) },
          "disk_c_percent_free": { "doubleValue": $($diskPercentFree.ToString($ci)) },
          "sql_service_status": { "stringValue": "$(ConvertTo-EscapedJsonString $sqlStatus)" },
          "print_spooler_jobs": { "integerValue": $spoolJobs },
          "uptime_hours": { "doubleValue": $($uptimeHours.ToString($ci)) },
          "uptime_human": { "stringValue": "$(ConvertTo-EscapedJsonString $uptimeHuman)" },
          "uptime_formatted": { "stringValue": "$(ConvertTo-EscapedJsonString $uptimeFormatted)" },
          "last_shutdown": $lastShutdownFirestoreJson,
          "top_ram_processes": {
            "arrayValue": {
              "values": [ $topRamArrayJson ]
            }
          },
          "top_cpu_processes": {
            "arrayValue": {
              "values": [ $topCpuArrayJson ]
            }
          }
        }
      }
    }
  }
}
"@

    $apiUrl = "https://firestore.googleapis.com/v1/projects/$ProjectId/databases/(default)/documents/terminals/$docId"
    Invoke-RestMethod -Uri $apiUrl -Method Patch -Body ([System.Text.Encoding]::UTF8.GetBytes($firestorePayload)) -ContentType "application/json; charset=utf-8" -TimeoutSec 15 | Out-Null

    Write-AgentLog "OK: Snapshot enviado correctamente a Firestore (Doc: $docId)"

} catch {
    $errDetail = $_.Exception.Message
    if ($_.Exception.Response) {
        $reader = $null
        try {
            $stream = $_.Exception.Response.GetResponseStream()
            $reader = New-Object System.IO.StreamReader($stream)
            $errDetail = $reader.ReadToEnd()
        } catch {
        } finally {
            if ($reader) { $reader.Dispose() }
        }
    }
    Write-AgentLog "ERROR: $errDetail (Linea $($_.InvocationInfo.ScriptLineNumber))"
}