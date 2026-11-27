# ==============================================================================
# MADISA TELEMETRY - AGENTE TPV / SERVIDOR v2.0.0
# Compatible con Windows PowerShell 5.1+ y compilación autónoma (.exe)
# ==============================================================================
param (
    [string]$OutputDir = "C:\Madisa\Telemetry",
    [switch]$Install,
    [switch]$Run,
    [switch]$Uninstall,
    [switch]$Silent,
    [switch]$RegenerateDeviceId,
    [string]$ClientId = "",
    [string]$ClientName = "",
    [string]$Delegation = "",
    [int]$Zone = 0,
    [string]$ProjectId = "",
    [string]$IngestUrl = "",
    [string]$ApiKey = ""
)

$ErrorActionPreference = "Continue"
$CurrentVersion = "2.0.0"
$TaskName = "MadisaTelemetryAgent"

# Detectar si se ejecuta desde un ejecutable compilado (.exe)
$CurrentProcessPath = ""
try {
    $CurrentProcessPath = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
} catch {
    $CurrentProcessPath = ""
}
if ([string]::IsNullOrWhiteSpace($CurrentProcessPath) -and $PSBoundParameters.Count -ge 0) {
    try {
        $entryAsm = [System.Reflection.Assembly]::GetEntryAssembly()
        if ($entryAsm) { $CurrentProcessPath = $entryAsm.Location }
    } catch {}
}
$CustomExeVar = Get-Variable -Name "__MadisaExePath" -Scope Global -ValueOnly -ErrorAction SilentlyContinue
if (-not [string]::IsNullOrWhiteSpace($CustomExeVar)) {
    $CurrentProcessPath = [string]$CustomExeVar
}

$IsCompiledExe = $false
if (-not [string]::IsNullOrWhiteSpace($CurrentProcessPath)) {
    $procLeaf = [System.IO.Path]::GetFileName($CurrentProcessPath).ToLowerInvariant()
    if ($procLeaf -ne "powershell.exe" -and $procLeaf -ne "pwsh.exe" -and $procLeaf -ne "powershell_ise.exe") {
        $IsCompiledExe = $true
    }
}

$logFile    = Join-Path -Path $OutputDir -ChildPath "agent.log"
$configFile = Join-Path -Path $OutputDir -ChildPath "config.json"

function Write-AgentLog ([string]$msg) {
    try {
        if (Test-Path -LiteralPath $logFile) {
            $info = Get-Item -LiteralPath $logFile -ErrorAction SilentlyContinue
            if ($info -and $info.Length -gt 2MB) {
                $backupLog = Join-Path -Path $OutputDir -ChildPath "agent.log.1"
                Move-Item -LiteralPath $logFile -Destination $backupLog -Force -ErrorAction SilentlyContinue
            }
        }
        $timestamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
        "[$timestamp] $msg" | Out-File -FilePath $logFile -Append -Encoding UTF8
    } catch {}
}

function Test-IsAdministrator {
    try {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object Security.Principal.WindowsPrincipal($identity)
        return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Resolve-DelegationCode ([string]$raw) {
    if ([string]::IsNullOrWhiteSpace($raw)) { return "PMI" }
    $normalized = $raw.Trim().ToUpperInvariant()
    switch ($normalized) {
        "BCN"               { return "BCN" }
        "BARCELONA"         { return "BCN" }
        "PMI"               { return "PMI" }
        "PALMA"             { return "PMI" }
        "PALMA DE MALLORCA" { return "PMI" }
        "MALLORCA"          { return "PMI" }
        "IBZ"               { return "IBZ" }
        "IBIZA"             { return "IBZ" }
        "EIVISSA"           { return "IBZ" }
        "MAD"               { return "MAD" }
        "MADRID"            { return "MAD" }
        "MAH"               { return "MAH" }
        "MENORCA"           { return "MAH" }
        "MAHON"             { return "MAH" }
        "MAHÓN"             { return "MAH" }
        "MAO"               { return "MAH" }
        "MAÓ"               { return "MAH" }
        default             { return $normalized }
    }
}

function Get-SafeDocId ([string]$raw) {
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    $cleaned = ($raw.Trim() -replace '[^a-zA-Z0-9._-]', '_')
    if ($cleaned -eq "." -or $cleaned -eq ".." -or [string]::IsNullOrWhiteSpace($cleaned)) {
        return $null
    }
    if ($cleaned.Length -gt 128) {
        $cleaned = $cleaned.Substring(0, 128)
    }
    return $cleaned
}

function Get-MachineGuid {
    try {
        $regPath = "HKLM:\SOFTWARE\Microsoft\Cryptography"
        $val = (Get-ItemProperty -Path $regPath -Name "MachineGuid" -ErrorAction SilentlyContinue).MachineGuid
        if (-not [string]::IsNullOrWhiteSpace($val)) {
            return ([string]$val).Trim().ToUpperInvariant()
        }
    } catch {}
    return ""
}

function ConvertTo-EscapedJsonString ([string]$val) {
    if ($null -eq $val) { return "" }
    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in $val.ToCharArray()) {
        $code = [int]$ch
        switch ($code) {
            34 { [void]$sb.Append('\"') }   # "
            92 { [void]$sb.Append('\\') }   # \
            8  { [void]$sb.Append('\b') }
            12 { [void]$sb.Append('\f') }
            10 { [void]$sb.Append('\n') }
            13 { [void]$sb.Append('\r') }
            9  { [void]$sb.Append('\t') }
            default {
                if ($code -lt 32 -or $code -eq 127) {
                    [void]$sb.Append('\u' + $code.ToString('x4'))
                } else {
                    [void]$sb.Append($ch)
                }
            }
        }
    }
    return $sb.ToString()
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

function Register-MadisaScheduledTask ([string]$commandPath, [string]$arguments) {
    $startTime = (Get-Date).AddMinutes(1).ToString("yyyy-MM-ddTHH:mm:ss")
    $escapedCmd = [System.Security.SecurityElement]::Escape($commandPath)
    $escapedArgs = [System.Security.SecurityElement]::Escape($arguments)

    $xmlContent = @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.3" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Author>Madisa Telemetry Suite</Author>
    <Description>Recolección y envío periódico de telemetría Madisa v2</Description>
    <URI>\$TaskName</URI>
  </RegistrationInfo>
  <Triggers>
    <TimeTrigger>
      <Repetition>
        <Interval>PT5M</Interval>
        <StopAtDurationEnd>false</StopAtDurationEnd>
      </Repetition>
      <StartBoundary>$startTime</StartBoundary>
      <Enabled>true</Enabled>
    </TimeTrigger>
  </Triggers>
  <Principals>
    <Principal id="Author">
      <UserId>S-1-5-18</UserId>
      <RunLevel>HighestAvailable</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate>
    <StartWhenAvailable>true</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>
    <IdleSettings>
      <StopOnIdleEnd>false</StopOnIdleEnd>
      <RestartOnIdle>false</RestartOnIdle>
    </IdleSettings>
    <AllowStartOnDemand>true</AllowStartOnDemand>
    <Enabled>true</Enabled>
    <Hidden>true</Hidden>
    <RunOnlyIfIdle>false</RunOnlyIfIdle>
    <DisallowStartOnRemoteAppSession>false</DisallowStartOnRemoteAppSession>
    <UseUnifiedSchedulingEngine>true</UseUnifiedSchedulingEngine>
    <WakeToRun>false</WakeToRun>
    <ExecutionTimeLimit>PT3M</ExecutionTimeLimit>
    <Priority>7</Priority>
    <RestartOnFailure>
      <Interval>PT1M</Interval>
      <Count>3</Count>
    </RestartOnFailure>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>$escapedCmd</Command>
      <Arguments>$escapedArgs</Arguments>
    </Exec>
  </Actions>
</Task>
"@

    $tempXml = Join-Path -Path $env:TEMP -ChildPath ("madisa_task_" + [guid]::NewGuid().ToString("N") + ".xml")
    try {
        [System.IO.File]::WriteAllText($tempXml, $xmlContent, [System.Text.Encoding]::Unicode)
        & schtasks.exe /delete /tn "$TaskName" /f 2>$null | Out-Null
        $output = & schtasks.exe /create /tn "$TaskName" /xml "$tempXml" /ru "NT AUTHORITY\SYSTEM" /f 2>&1
        if ($LASTEXITCODE -ne 0) {
            throw "schtasks fallo (codigo $LASTEXITCODE): $output"
        }
        Write-AgentLog "INSTALL: Tarea programada '$TaskName' registrada correctamente."
    } finally {
        if (Test-Path -LiteralPath $tempXml) {
            Remove-Item -LiteralPath $tempXml -Force -ErrorAction SilentlyContinue
        }
    }
}

function Test-ScheduledTaskExists {
    & schtasks.exe /query /tn "$TaskName" 2>$null | Out-Null
    return ($LASTEXITCODE -eq 0)
}

$script:AllocatedConsole = $false
$script:HasLiveConsole = $false
$script:InteractiveWizardUsed = $false

function Test-IsNonInteractiveProcess {
    if ($Silent -or $Run -or $Uninstall) { return $true }
    if (-not [Environment]::UserInteractive) { return $true }
    try {
        $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        if ($sid -eq 'S-1-5-18') { return $true } # NT AUTHORITY\SYSTEM
    } catch {}
    if ([Environment]::CommandLine -match '(?i)(^|\s)-NonI(nteractive)?(\s|$)') {
        return $true
    }
    return $false
}

function Initialize-AgentConsole {
    try {
        $win32Type = 'Madisa.AgentNativeConsole' -as [type]
        if (-not $win32Type) {
            Add-Type -TypeDefinition @"
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;
namespace Madisa {
    public static class AgentNativeConsole {
        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool AllocConsole();
        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool FreeConsole();
        [DllImport("kernel32.dll")]
        public static extern IntPtr GetConsoleWindow();
        [DllImport("kernel32.dll")]
        public static extern IntPtr GetStdHandle(int nStdHandle);
        [DllImport("kernel32.dll")]
        public static extern int GetFileType(IntPtr hFile);
        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool SetStdHandle(int nStdHandle, IntPtr hHandle);
        [DllImport("kernel32.dll", CharSet = CharSet.Auto, SetLastError = true)]
        public static extern SafeFileHandle CreateFile(
            string lpFileName,
            uint dwDesiredAccess,
            uint dwShareMode,
            IntPtr lpSecurityAttributes,
            uint dwCreationDisposition,
            uint dwFlagsAndAttributes,
            IntPtr hTemplateFile
        );

        private static StreamWriter _consoleWriter;
        private static StreamReader _consoleReader;

        public static bool EnsureConsoleAllocated() {
            if (!AllocConsole()) return false;
            var utf8NoBom = new UTF8Encoding(false);
            SafeFileHandle hOut = CreateFile("CONOUT$", 0xC0000000u, 3u, IntPtr.Zero, 3u, 0u, IntPtr.Zero);
            SafeFileHandle hIn  = CreateFile("CONIN$",  0xC0000000u, 3u, IntPtr.Zero, 3u, 0u, IntPtr.Zero);
            if (!hOut.IsInvalid) {
                SetStdHandle(-11, hOut.DangerousGetHandle());
                SetStdHandle(-12, hOut.DangerousGetHandle());
                _consoleWriter = new StreamWriter(new FileStream(hOut, FileAccess.Write), utf8NoBom) { AutoFlush = true };
                Console.SetOut(_consoleWriter);
                Console.SetError(_consoleWriter);
            }
            if (!hIn.IsInvalid) {
                SetStdHandle(-10, hIn.DangerousGetHandle());
                _consoleReader = new StreamReader(new FileStream(hIn, FileAccess.Read), utf8NoBom);
                Console.SetIn(_consoleReader);
            }
            try {
                Console.InputEncoding  = utf8NoBom;
                Console.OutputEncoding = utf8NoBom;
            } catch {}
            return true;
        }
    }
}
"@ -ErrorAction Stop
        }

        $hIn = [Madisa.AgentNativeConsole]::GetStdHandle(-10)
        $typeIn = if ($hIn -ne [IntPtr]::Zero -and $hIn -ne [IntPtr](-1)) { [Madisa.AgentNativeConsole]::GetFileType($hIn) } else { 0 }
        $isPipedInput = ($typeIn -eq 3) # FILE_TYPE_PIPE
        $hasConsoleWin = ([Madisa.AgentNativeConsole]::GetConsoleWindow() -ne [IntPtr]::Zero)

        if (-not $hasConsoleWin -and -not $isPipedInput) {
            if ([Madisa.AgentNativeConsole]::EnsureConsoleAllocated()) {
                $script:AllocatedConsole = $true
                $hasConsoleWin = ([Madisa.AgentNativeConsole]::GetConsoleWindow() -ne [IntPtr]::Zero)
            }
        } elseif ($hasConsoleWin -and -not $isPipedInput) {
            try {
                $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
                [Console]::InputEncoding  = $utf8NoBom
                [Console]::OutputEncoding = $utf8NoBom
            } catch {}
        }

        $script:HasLiveConsole = ($hasConsoleWin -and -not $isPipedInput)
        if ($script:HasLiveConsole) {
            try {
                [Console]::Title = "Madisa Telemetry Agent v$CurrentVersion - Configuración"
            } catch {}
        }
        return ($script:HasLiveConsole -or $isPipedInput)
    } catch {
        Write-AgentLog "CONSOLE_INIT_ERROR: $($_.Exception.Message)"
        return $false
    }
}

function Close-AgentConsole {
    if ($script:AllocatedConsole) {
        try {
            [Madisa.AgentNativeConsole]::FreeConsole() | Out-Null
        } catch {}
        $script:AllocatedConsole = $false
    }
    $script:HasLiveConsole = $false
}

function Write-WizardLine ([string]$text = "", [string]$color = "") {
    try {
        if ($color -and $script:HasLiveConsole) {
            $prevColor = [Console]::ForegroundColor
            [Console]::ForegroundColor = [System.Enum]::Parse([System.ConsoleColor], $color)
            [Console]::WriteLine($text)
            [Console]::ForegroundColor = $prevColor
            return
        }
    } catch {}
    [Console]::WriteLine($text)
}

function Read-WizardPrompt ([string]$prompt) {
    [Console]::Write($prompt)
    $line = [Console]::ReadLine()
    if ($null -eq $line) { return $null }
    return $line
}

function Invoke-InteractiveConfigWizard {
    param(
        [string]$CurrentClientId,
        [string]$CurrentClientName,
        [string]$CurrentDelegation,
        [string]$DeviceId
    )

    $delegationOptions = @(
        @{ Index = "1"; Code = "PMI"; Label = "Palma" },
        @{ Index = "2"; Code = "IBZ"; Label = "Ibiza" },
        @{ Index = "3"; Code = "MAD"; Label = "Madrid" },
        @{ Index = "4"; Code = "BCN"; Label = "Barcelona" },
        @{ Index = "5"; Code = "MAH"; Label = "Menorca" }
    )
    $allowedCodes = @("PMI", "IBZ", "MAD", "BCN", "MAH")

    $defaultClientId = if (-not [string]::IsNullOrWhiteSpace($CurrentClientId) -and $CurrentClientId.Trim() -ne "#") {
        $CurrentClientId.Trim()
    } else {
        ""
    }
    $fallbackPcName = if ($env:COMPUTERNAME) { $env:COMPUTERNAME.Trim() } else { "TPV-01" }
    $defaultClientName = if (-not [string]::IsNullOrWhiteSpace($CurrentClientName) -and $CurrentClientName.Trim() -ne "#") {
        $CurrentClientName.Trim()
    } else {
        $fallbackPcName
    }
    $normDel = Resolve-DelegationCode $CurrentDelegation
    $defaultDelegation = if ($normDel -in $allowedCodes) { $normDel } else { "PMI" }

    while ($true) {
        if ($script:HasLiveConsole) {
            try { [Console]::Clear() } catch {}
        }
        Write-WizardLine "==============================================================" "Cyan"
        Write-WizardLine "   MADISA TELEMETRY AGENT v$CurrentVersion - ASISTENTE DE CONFIGURACIÓN" "Cyan"
        Write-WizardLine "==============================================================" "Cyan"
        Write-WizardLine "Device ID persistente: $DeviceId" "DarkGray"
        Write-WizardLine ""

        # 1. Código / Nombre de Cliente (client_id)
        $chosenClientId = ""
        while ($true) {
            $promptId = if ($defaultClientId) {
                "1) Código / Nombre de cliente (client_id) [$defaultClientId]: "
            } else {
                "1) Código / Nombre de cliente (client_id, obligatorio): "
            }
            $rawInput = Read-WizardPrompt $promptId
            if ($null -eq $rawInput) {
                throw "Entrada cancelada por el usuario."
            }
            $candidate = $rawInput.Trim()
            if ([string]::IsNullOrWhiteSpace($candidate) -and $defaultClientId) {
                $candidate = $defaultClientId
            }
            if ([string]::IsNullOrWhiteSpace($candidate) -or $candidate -eq "#") {
                Write-WizardLine "   [!] El código de cliente (client_id) no puede quedar vacío." "Yellow"
                continue
            }
            if ($candidate.Length -gt 80) {
                Write-WizardLine "   [!] Máximo 80 caracteres permitidos." "Yellow"
                continue
            }
            $chosenClientId = $candidate
            break
        }

        Write-WizardLine ""

        # 2. Nombre de Dispositivo (client_name)
        $chosenClientName = ""
        while ($true) {
            $rawName = Read-WizardPrompt "2) Nombre de dispositivo / TPV (client_name) [$defaultClientName]: "
            if ($null -eq $rawName) {
                throw "Entrada cancelada por el usuario."
            }
            $candidateName = $rawName.Trim()
            if ([string]::IsNullOrWhiteSpace($candidateName)) {
                $candidateName = $defaultClientName
            }
            if ([string]::IsNullOrWhiteSpace($candidateName) -or $candidateName -eq "#") {
                Write-WizardLine "   [!] El nombre de dispositivo (client_name) no puede quedar vacío." "Yellow"
                continue
            }
            if ($candidateName.Length -gt 120) {
                Write-WizardLine "   [!] Máximo 120 caracteres permitidos." "Yellow"
                continue
            }
            $chosenClientName = $candidateName
            break
        }

        Write-WizardLine ""

        # 3. Delegación (PMI, IBZ, MAD, BCN, MAH)
        Write-WizardLine "3) Selecciona la delegación:"
        foreach ($opt in $delegationOptions) {
            Write-WizardLine ("   [{0}] {1} - {2}" -f $opt.Index, $opt.Code, $opt.Label)
        }

        $chosenDelegation = ""
        while ($true) {
            $rawDel = Read-WizardPrompt "   Número (1-5) o código (PMI/IBZ/MAD/BCN/MAH) [$defaultDelegation]: "
            if ($null -eq $rawDel) {
                throw "Entrada cancelada por el usuario."
            }
            $delInput = $rawDel.Trim().ToUpperInvariant()
            if ([string]::IsNullOrWhiteSpace($delInput)) {
                $chosenDelegation = $defaultDelegation
                break
            }

            $matchedOpt = $delegationOptions | Where-Object { $_.Index -eq $delInput } | Select-Object -First 1
            if ($matchedOpt) {
                $chosenDelegation = $matchedOpt.Code
                break
            }

            $resolvedDel = Resolve-DelegationCode $delInput
            if ($resolvedDel -in $allowedCodes) {
                $chosenDelegation = $resolvedDel
                break
            }

            Write-WizardLine "   [!] Delegación no válida ('$delInput'). Elige 1-5 o escribe PMI, IBZ, MAD, BCN o MAH." "Yellow"
        }

        $delLabel = ($delegationOptions | Where-Object { $_.Code -eq $chosenDelegation } | Select-Object -First 1).Label

        Write-WizardLine ""
        Write-WizardLine "--------------------------------------------------------------" "DarkGray"
        Write-WizardLine "  RESUMEN DE CONFIGURACIÓN" "White"
        Write-WizardLine "--------------------------------------------------------------" "DarkGray"
        Write-WizardLine ("  Device ID    : {0}" -f $DeviceId)
        Write-WizardLine ("  Cliente      : {0}" -f $chosenClientId)
        Write-WizardLine ("  Dispositivo  : {0}" -f $chosenClientName)
        Write-WizardLine ("  Delegación   : {0} ({1})" -f $chosenDelegation, $delLabel)
        Write-WizardLine "--------------------------------------------------------------" "DarkGray"

        while ($true) {
            $confirm = Read-WizardPrompt "¿Confirmar y guardar esta configuración? (S/N) [S]: "
            if ($null -eq $confirm) {
                throw "Entrada cancelada por el usuario."
            }
            $ans = $confirm.Trim().ToUpperInvariant()
            if ([string]::IsNullOrWhiteSpace($ans) -or $ans -eq "S" -or $ans -eq "SI" -or $ans -eq "SÍ" -or $ans -eq "Y" -or $ans -eq "YES") {
                return [ordered]@{
                    client_id   = $chosenClientId
                    client_name = $chosenClientName
                    delegation  = $chosenDelegation
                }
            }
            if ($ans -eq "N" -or $ans -eq "NO") {
                $defaultClientId = $chosenClientId
                $defaultClientName = $chosenClientName
                $defaultDelegation = $chosenDelegation
                Write-WizardLine ""
                Write-WizardLine "Volviendo a solicitar los datos..." "Yellow"
                break
            }
            Write-WizardLine "   [!] Responde S (Sí) o N (No)." "Yellow"
        }
    }
}

function Show-AgentMessage ([string]$title, [string]$text, [bool]$isError = $false) {
    if ($Silent -or $Run) { return }
    try {
        Add-Type -AssemblyName PresentationFramework -ErrorAction SilentlyContinue
        $icon = if ($isError) { [System.Windows.MessageBoxImage]::Error } else { [System.Windows.MessageBoxImage]::Information }
        [System.Windows.MessageBox]::Show($text, $title, [System.Windows.MessageBoxButton]::OK, $icon) | Out-Null
    } catch {
        Write-Host "[$title] $text"
    }
}

# ------------------------------------------------------------------------------
# Desinstalación opcional (-Uninstall)
# ------------------------------------------------------------------------------
if ($Uninstall) {
    if (-not (Test-IsAdministrator)) {
        Write-AgentLog "UNINSTALL_ERROR: Se requieren privilegios de Administrador."
        Show-AgentMessage "Madisa Telemetry Agent" "Se requieren privilegios de Administrador para desinstalar la tarea programada." $true
        exit 1
    }
    & schtasks.exe /delete /tn "$TaskName" /f 2>$null | Out-Null
    Write-AgentLog "UNINSTALL: Tarea programada '$TaskName' eliminada."
    Show-AgentMessage "Madisa Telemetry Agent" "Tarea programada '$TaskName' eliminada correctamente." $false
    exit 0
}

# ------------------------------------------------------------------------------
# 0. Elevación UAC / Comprobación previa de Auto-instalación (antes de escribir en OutputDir)
# ------------------------------------------------------------------------------
$isNonInteractive = Test-IsNonInteractiveProcess
$needsAutoInstall = $Install.IsPresent
if (-not $needsAutoInstall -and $IsCompiledExe -and -not $Run) {
    $installedExe = Join-Path -Path $OutputDir -ChildPath "MadisaTelemetryAgent.exe"
    $runningFromTarget = ($CurrentProcessPath -and ($CurrentProcessPath.TrimEnd('\').ToLowerInvariant() -eq $installedExe.ToLowerInvariant()))
    if (-not $runningFromTarget -or -not (Test-ScheduledTaskExists)) {
        $needsAutoInstall = $true
    }
}

$needsElevation = ($needsAutoInstall -or ($IsCompiledExe -and -not $isNonInteractive))
if ($needsElevation -and -not (Test-IsAdministrator)) {
    if ($IsCompiledExe -and -not $isNonInteractive -and $CurrentProcessPath) {
        try {
            $relaunchArgs = @("-Install", "-OutputDir", "`"$OutputDir`"")
            if ($ProjectId)  { $relaunchArgs += @("-ProjectId", "`"$ProjectId`"") }
            if ($ClientId)   { $relaunchArgs += @("-ClientId", "`"$ClientId`"") }
            if ($ClientName) { $relaunchArgs += @("-ClientName", "`"$ClientName`"") }
            if ($Delegation) { $relaunchArgs += @("-Delegation", "`"$Delegation`"") }
            if ($Zone -gt 0) { $relaunchArgs += @("-Zone", "$Zone") }
            if ($IngestUrl)  { $relaunchArgs += @("-IngestUrl", "`"$IngestUrl`"") }
            if ($ApiKey)     { $relaunchArgs += @("-ApiKey", "`"$ApiKey`"") }
            if ($RegenerateDeviceId) { $relaunchArgs += "-RegenerateDeviceId" }
            Start-Process -FilePath $CurrentProcessPath -ArgumentList ($relaunchArgs -join " ") -Verb RunAs
            exit 0
        } catch {
            Show-AgentMessage "Madisa Telemetry Agent" "Se requieren permisos de Administrador para instalar o configurar el agente en $OutputDir." $true
            exit 1
        }
    } elseif ($needsAutoInstall) {
        Write-AgentLog "INSTALL_ERROR: Se requieren privilegios de Administrador para registrar la tarea programada."
        exit 1
    }
}

# Garantizar existencia de directorio base
if (-not (Test-Path -LiteralPath $OutputDir)) {
    New-Item -ItemType Directory -Path $OutputDir -Force -ErrorAction Stop | Out-Null
}

# Si no existe config.json en OutputDir pero hay uno junto al ejecutable/script, copiarlo como base
if (-not (Test-Path -LiteralPath $configFile)) {
    $sourceDir = ""
    if ($IsCompiledExe -and -not [string]::IsNullOrWhiteSpace($CurrentProcessPath)) {
        $sourceDir = Split-Path -Path $CurrentProcessPath -Parent
    } elseif ($PSCommandPath) {
        $sourceDir = Split-Path -Path $PSCommandPath -Parent
    }
    if (-not [string]::IsNullOrWhiteSpace($sourceDir)) {
        $seedConfig = Join-Path -Path $sourceDir -ChildPath "config.json"
        if ((Test-Path -LiteralPath $seedConfig) -and ($seedConfig.ToLowerInvariant() -ne $configFile.ToLowerInvariant())) {
            Copy-Item -LiteralPath $seedConfig -Destination $configFile -Force -ErrorAction SilentlyContinue
        }
    }
}

# ------------------------------------------------------------------------------
# 0.5 Cargar / Inicializar Configuración del Cliente (config.json) y device_id
# ------------------------------------------------------------------------------
$cfgProjectId  = "loho-3ca05"
$cfgClientId   = "#"
$cfgClientName = "#"
$cfgDelegation = "PMI"
$cfgZone       = 1
$cfgDeviceId   = ""
$cfgAutoUpdate = $false
$cfgIngestUrl  = ""
$cfgApiKey     = ""
$configDirty   = $false

$machineGuid = Get-MachineGuid

if (Test-Path -LiteralPath $configFile) {
    try {
        $cfg = Get-Content -LiteralPath $configFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($cfg.project_id)     { $cfgProjectId  = [string]$cfg.project_id }
        if ($cfg.client_id)      { $cfgClientId   = [string]$cfg.client_id }
        if ($cfg.client_name)    { $cfgClientName = [string]$cfg.client_name }
        if ($cfg.delegation) {
            $rawDel = [string]$cfg.delegation
            $cfgDelegation = Resolve-DelegationCode $rawDel
            if ($cfgDelegation -ne $rawDel) { $configDirty = $true }
        }
        if ($null -ne $cfg.zone) { $cfgZone = [int]$cfg.zone }
        if ($cfg.device_id)      { $cfgDeviceId = Get-SafeDocId ([string]$cfg.device_id) }
        if ($null -ne $cfg.auto_update) { $cfgAutoUpdate = [bool]$cfg.auto_update }
        if ($cfg.ingest_url)     { $cfgIngestUrl = [string]$cfg.ingest_url }
        if ($cfg.api_key)        { $cfgApiKey = [string]$cfg.api_key }
    } catch {
        Write-AgentLog "AVISO: Error leyendo config.json ($($_.Exception.Message)), usando valores por defecto."
        $configDirty = $true
    }
} else {
    $configDirty = $true
}

# Aplicar parámetros explícitos de línea de comandos si se indicaron
if (-not [string]::IsNullOrWhiteSpace($ProjectId))  { $cfgProjectId = $ProjectId.Trim(); $configDirty = $true }
if (-not [string]::IsNullOrWhiteSpace($ClientId))   { $cfgClientId = $ClientId.Trim(); $configDirty = $true }
if (-not [string]::IsNullOrWhiteSpace($ClientName)) { $cfgClientName = $ClientName.Trim(); $configDirty = $true }
if (-not [string]::IsNullOrWhiteSpace($Delegation)) { $cfgDelegation = Resolve-DelegationCode $Delegation; $configDirty = $true }
if ($Zone -gt 0)                                     { $cfgZone = $Zone; $configDirty = $true }
if (-not [string]::IsNullOrWhiteSpace($IngestUrl))  { $cfgIngestUrl = $IngestUrl.Trim(); $configDirty = $true }
if (-not [string]::IsNullOrWhiteSpace($ApiKey))     { $cfgApiKey = $ApiKey.Trim(); $configDirty = $true }

# Garantizar device_id único y persistente para evitar duplicados por cambio de hostname/client_name
if ($RegenerateDeviceId -or [string]::IsNullOrWhiteSpace($cfgDeviceId)) {
    if (-not $RegenerateDeviceId -and -not [string]::IsNullOrWhiteSpace($machineGuid)) {
        $cfgDeviceId = Get-SafeDocId ("DEV-" + $machineGuid)
    }
    if ([string]::IsNullOrWhiteSpace($cfgDeviceId)) {
        $cfgDeviceId = Get-SafeDocId ("DEV-" + [guid]::NewGuid().ToString().ToUpperInvariant())
    }
    $configDirty = $true
    Write-AgentLog "CONFIG: Asignado device_id persistente '$cfgDeviceId'."
}

# ------------------------------------------------------------------------------
# 0.6 Asistente Interactivo (solo ejecución interactiva, nunca en schtasks/-Silent/-Run)
# ------------------------------------------------------------------------------
$hasAllIdentityParams = (-not [string]::IsNullOrWhiteSpace($ClientId)) -and (-not [string]::IsNullOrWhiteSpace($ClientName)) -and (-not [string]::IsNullOrWhiteSpace($Delegation))
$hasIncompleteConfig  = ([string]::IsNullOrWhiteSpace($cfgClientId) -or $cfgClientId.Trim() -eq "#" -or [string]::IsNullOrWhiteSpace($cfgClientName) -or $cfgClientName.Trim() -eq "#")
$shouldRunWizard      = (-not $isNonInteractive) -and (-not $hasAllIdentityParams) -and ($IsCompiledExe -or $Install.IsPresent -or $hasIncompleteConfig)

if ($shouldRunWizard) {
    if (Initialize-AgentConsole) {
        try {
            $wizardResult = Invoke-InteractiveConfigWizard `
                -CurrentClientId $cfgClientId `
                -CurrentClientName $cfgClientName `
                -CurrentDelegation $cfgDelegation `
                -DeviceId $cfgDeviceId
            $cfgClientId   = $wizardResult.client_id
            $cfgClientName = $wizardResult.client_name
            $cfgDelegation = $wizardResult.delegation
            $configDirty   = $true
            $script:InteractiveWizardUsed = $true
        } catch {
            Write-AgentLog "WIZARD_CANCELADO: $($_.Exception.Message)"
            Close-AgentConsole
            exit 1
        }
    }
}

if ($configDirty) {
    $configObject = [ordered]@{
        device_id   = $cfgDeviceId
        project_id  = $cfgProjectId
        client_id   = $cfgClientId
        client_name = $cfgClientName
        delegation  = $cfgDelegation
        zone        = $cfgZone
        auto_update = $cfgAutoUpdate
    }
    if (-not [string]::IsNullOrWhiteSpace($cfgIngestUrl)) {
        $configObject["ingest_url"] = $cfgIngestUrl
    }
    if (-not [string]::IsNullOrWhiteSpace($cfgApiKey)) {
        $configObject["api_key"] = $cfgApiKey
    }
    $configObject | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $configFile -Encoding UTF8 -ErrorAction Stop
    Write-AgentLog "CONFIG: config.json guardado/actualizado en '$configFile'."
    if ($script:InteractiveWizardUsed) {
        Write-WizardLine ""
        Write-WizardLine "[OK] Configuración guardada en $configFile" "Green"
    }
}

if ($needsAutoInstall) {
    if ($IsCompiledExe -and -not [string]::IsNullOrWhiteSpace($CurrentProcessPath)) {
        $targetExe = Join-Path -Path $OutputDir -ChildPath "MadisaTelemetryAgent.exe"
        if ($CurrentProcessPath.ToLowerInvariant() -ne $targetExe.ToLowerInvariant()) {
            Copy-Item -LiteralPath $CurrentProcessPath -Destination $targetExe -Force -ErrorAction Stop
            Write-AgentLog "INSTALL: Ejecutable copiado a '$targetExe'."
        }
        Register-MadisaScheduledTask -commandPath $targetExe -arguments "-Run -Silent -OutputDir `"$OutputDir`""
    } else {
        $targetPs1 = Join-Path -Path $OutputDir -ChildPath "agent-snapshot.ps1"
        if ($PSCommandPath -and ($PSCommandPath.ToLowerInvariant() -ne $targetPs1.ToLowerInvariant())) {
            Copy-Item -LiteralPath $PSCommandPath -Destination $targetPs1 -Force -ErrorAction Stop
        }
        Register-MadisaScheduledTask -commandPath "powershell.exe" -arguments "-NoProfile -ExecutionPolicy Bypass -NonInteractive -WindowStyle Hidden -File `"$targetPs1`" -Run -Silent"
    }
    if ($script:InteractiveWizardUsed) {
        Write-WizardLine "[OK] Tarea programada '$TaskName' configurada cada 5 minutos (modo silencioso)." "Green"
    }
}

# ------------------------------------------------------------------------------
# 1. Rutina de Auto-Actualización (solo modo .ps1 si auto_update = true)
# ------------------------------------------------------------------------------
if (-not $IsCompiledExe -and $cfgAutoUpdate) {
    $TargetScript    = Join-Path -Path $OutputDir -ChildPath "agent-snapshot.ps1"
    $BaseUrl         = "https://raw.githubusercontent.com/TrOgI10/MadisaTelemetry/main/agent/agent-snapshot.ps1"
    $UpdateScriptUrl = "$BaseUrl`?nocache=$([DateTime]::UtcNow.Ticks)"
    $tempScriptPath  = Join-Path -Path $OutputDir -ChildPath "agent-snapshot.tmp"
    $wc              = $null

    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $wc = New-Object System.Net.WebClient
        $wc.Headers.Add("User-Agent", "MadisaTelemetryAgent/$CurrentVersion")
        $wc.Headers.Add("Cache-Control", "no-cache")
        $wc.Headers.Add("Pragma", "no-cache")

        $wc.DownloadFile($UpdateScriptUrl, $tempScriptPath)

        if (Test-Path -LiteralPath $tempScriptPath) {
            $tempContent = Get-Content -LiteralPath $tempScriptPath -Raw -Encoding UTF8
            $parseErrors = $null
            [void][System.Management.Automation.PSParser]::Tokenize($tempContent, [ref]$parseErrors)

            if ($parseErrors -and $parseErrors.Count -gt 0) {
                Write-AgentLog "UPDATE_ALERTA: El script descargado tiene errores de sintaxis. Actualización abortada."
            } elseif ($tempContent -match '\$CurrentVersion\s*=\s*"([^"]+)"') {
                $remoteVersion = $matches[1]
                if ($remoteVersion -ne $CurrentVersion) {
                    Write-AgentLog "UPDATE: Nueva version detectada ($remoteVersion vs local $CurrentVersion). Aplicando..."
                    [System.IO.File]::WriteAllText($TargetScript, $tempContent, [System.Text.Encoding]::UTF8)
                    Write-AgentLog "OK: Script local actualizado exitosamente a la version $remoteVersion."
                }
            } else {
                Write-AgentLog "UPDATE_ALERTA: El contenido descargado no contiene CurrentVersion válido."
            }
        }
    } catch {
        Write-AgentLog "UPDATE_ERROR: $($_.Exception.Message)"
    } finally {
        if ($wc) { $wc.Dispose() }
        if (Test-Path -LiteralPath $tempScriptPath) {
            Remove-Item -LiteralPath $tempScriptPath -Force -ErrorAction SilentlyContinue
        }
    }
}

# ------------------------------------------------------------------------------
# 2. Recolección de Métricas de Telemetría y Detección de Cambios Locales
# ------------------------------------------------------------------------------
try {
    $computerName = if ($env:COMPUTERNAME) { $env:COMPUTERNAME } else { "UNKNOWN-PC" }
    $docId = $cfgDeviceId
    $legacyDocId = Get-SafeDocId ("{0}_{1}" -f $cfgClientId, $computerName).ToUpperInvariant()

    $os = $null
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -OperationTimeoutSec 10 -ErrorAction Stop
    } catch {
        try { $os = Get-WmiObject -Class Win32_OperatingSystem -ErrorAction Stop } catch {}
    }

    $cpuLoad = 0
    try {
        $cpuAvg = (Get-CimInstance -ClassName Win32_Processor -OperationTimeoutSec 10 -ErrorAction Stop | Measure-Object -Property LoadPercentage -Average).Average
        if ($null -ne $cpuAvg) { $cpuLoad = $cpuAvg }
    } catch {
        try {
            $cpuAvg = (Get-WmiObject -Class Win32_Processor -ErrorAction Stop | Measure-Object -Property LoadPercentage -Average).Average
            if ($null -ne $cpuAvg) { $cpuLoad = $cpuAvg }
        } catch {}
    }

    $totalRamGb = if ($os -and $os.TotalVisibleMemorySize) { [math]::Round($os.TotalVisibleMemorySize / 1MB, 2) } else { 0 }
    $freeRamGb  = if ($os -and $null -ne $os.FreePhysicalMemory) { [math]::Round($os.FreePhysicalMemory / 1MB, 2) } else { 0 }
    $usedRamGb  = [math]::Round([math]::Max(0, $totalRamGb - $freeRamGb), 2)
    $ramPercent = if ($totalRamGb -gt 0) { [math]::Round(($usedRamGb / $totalRamGb) * 100, 2) } else { 0 }

    $driveC = $null
    try {
        $driveC = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='C:'" -OperationTimeoutSec 10 -ErrorAction Stop
    } catch {
        try { $driveC = Get-WmiObject -Class Win32_LogicalDisk -Filter "DeviceID='C:'" -ErrorAction Stop } catch {}
    }

    if ($driveC -and $driveC.Size -gt 0) {
        $diskTotalGb     = [math]::Round($driveC.Size / 1GB, 2)
        $diskFreeGb      = [math]::Round($driveC.FreeSpace / 1GB, 2)
        $diskUsedGb      = [math]::Round(($driveC.Size - $driveC.FreeSpace) / 1GB, 2)
        $diskPercentFree = [math]::Round(($driveC.FreeSpace / $driveC.Size) * 100, 2)
    } else {
        try {
            $di = New-Object System.IO.DriveInfo("C")
            if ($di.IsReady -and $di.TotalSize -gt 0) {
                $diskTotalGb     = [math]::Round($di.TotalSize / 1GB, 2)
                $diskFreeGb      = [math]::Round($di.AvailableFreeSpace / 1GB, 2)
                $diskUsedGb      = [math]::Round(($di.TotalSize - $di.AvailableFreeSpace) / 1GB, 2)
                $diskPercentFree = [math]::Round(($di.AvailableFreeSpace / $di.TotalSize) * 100, 2)
            } else {
                $diskTotalGb = 0; $diskFreeGb = 0; $diskUsedGb = 0; $diskPercentFree = 0
            }
        } catch {
            $diskTotalGb = 0; $diskFreeGb = 0; $diskUsedGb = 0; $diskPercentFree = 0
        }
    }

    if ($os -and $os.LastBootUpTime) {
        $bootTime = $os.LastBootUpTime
        if ($bootTime -is [string]) {
            try { $bootTime = [System.Management.ManagementDateTimeConverter]::ToDateTime($bootTime) } catch {}
        }
        $uptime      = (Get-Date) - $bootTime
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
    $spoolJobs  = 0
    try {
        $spoolJobs = (Get-CimInstance -ClassName Win32_PrintJob -OperationTimeoutSec 10 -ErrorAction Stop | Measure-Object).Count
    } catch {}

    $lastShutdown = Get-LastShutdownInfo

    # Red: IP Privada Local Real e IP Pública
    $localIp = $null
    try {
        $localIp = (Get-NetRoute -DestinationPrefix "0.0.0.0/0" -ErrorAction Stop |
            Sort-Object -Property RouteMetric |
            Select-Object -First 1 |
            ForEach-Object {
                (Get-NetIPAddress -InterfaceIndex $_.InterfaceIndex -AddressFamily IPv4 -ErrorAction Stop).IPAddress
            })
    } catch {}

    if ([string]::IsNullOrWhiteSpace($localIp)) {
        try {
            $localIp = (Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop |
                Where-Object {
                    $_.IPAddress -notlike "127.*" -and
                    $_.IPAddress -notlike "169.254.*" -and
                    $_.IPAddress -notlike "192.168.56.*" -and
                    $_.InterfaceAlias -notmatch "VirtualBox|VMware|vEthernet|Loopback|WSL|Docker"
                } |
                Select-Object -First 1).IPAddress
        } catch {}
    }

    if ([string]::IsNullOrWhiteSpace($localIp)) {
        try {
            $localIp = ([System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() |
                Where-Object { $_.OperationalStatus -eq 'Up' -and $_.NetworkInterfaceType -ne 'Loopback' } |
                ForEach-Object { $_.GetIPProperties().UnicastAddresses } |
                Where-Object { $_.Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork } |
                ForEach-Object { $_.Address.IPAddressToString } |
                Where-Object { $_ -notlike "127.*" -and $_ -notlike "169.254.*" -and $_ -notlike "192.168.56.*" } |
                Select-Object -First 1)
        } catch {}
    }
    if ($localIp -is [array]) { $localIp = [string]$localIp[0] }
    if ([string]::IsNullOrWhiteSpace($localIp)) { $localIp = "No disponible" }

    $publicIp = "No disponible"
    $ipEndpoints = @(
        "https://api.ipify.org",
        "https://icanhazip.com",
        "https://ident.me"
    )

    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    foreach ($endpoint in $ipEndpoints) {
        $wcIp = $null
        try {
            $wcIp = New-Object System.Net.WebClient
            $wcIp.Headers.Add("User-Agent", "MadisaTelemetryAgent/$CurrentVersion")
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

    $reportTimestamp = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")

    # Comparar con snapshot.json anterior para detectar cambios reales
    $jsonPath = Join-Path -Path $OutputDir -ChildPath "snapshot.json"
    $detectedChanges = @()
    $previousChanges = @()

    if (Test-Path -LiteralPath $jsonPath) {
        try {
            $prevSnap = Get-Content -LiteralPath $jsonPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($prevSnap.last_changes) {
                $previousChanges = @($prevSnap.last_changes | Where-Object {
                    $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string]$_.summary)
                })
            }
            if ($prevSnap.terminal_id -and [string]$prevSnap.terminal_id -ne $computerName) {
                $detectedChanges += [ordered]@{
                    timestamp = $reportTimestamp
                    field     = "terminal_id"
                    summary   = "Hostname: $($prevSnap.terminal_id) -> $computerName"
                    from      = [string]$prevSnap.terminal_id
                    to        = $computerName
                }
            }
            if ($prevSnap.client_name -and [string]$prevSnap.client_name -ne $cfgClientName) {
                $detectedChanges += [ordered]@{
                    timestamp = $reportTimestamp
                    field     = "client_name"
                    summary   = "Nombre interno: $($prevSnap.client_name) -> $cfgClientName"
                    from      = [string]$prevSnap.client_name
                    to        = $cfgClientName
                }
            }
            if ($prevSnap.delegation) {
                $prevDelNorm = Resolve-DelegationCode ([string]$prevSnap.delegation)
                if ($prevDelNorm -ne $cfgDelegation) {
                    $detectedChanges += [ordered]@{
                        timestamp = $reportTimestamp
                        field     = "delegation"
                        summary   = "Delegación: $prevDelNorm -> $cfgDelegation"
                        from      = $prevDelNorm
                        to        = $cfgDelegation
                    }
                }
            }
            if ($prevSnap.system -and $prevSnap.system.sql_service_status -and [string]$prevSnap.system.sql_service_status -ne $sqlStatus) {
                $detectedChanges += [ordered]@{
                    timestamp = $reportTimestamp
                    field     = "sql_service_status"
                    summary   = "SQL Server: $($prevSnap.system.sql_service_status) -> $sqlStatus"
                    from      = [string]$prevSnap.system.sql_service_status
                    to        = $sqlStatus
                }
            }
            if ($lastShutdown.occurred_at -and $prevSnap.system -and $prevSnap.system.last_shutdown -and ([string]$prevSnap.system.last_shutdown.occurred_at -ne [string]$lastShutdown.occurred_at)) {
                $detectedChanges += [ordered]@{
                    timestamp = $reportTimestamp
                    field     = "last_shutdown"
                    summary   = "Último apagado: $($lastShutdown.label)"
                    to        = [string]$lastShutdown.label
                }
            }
            if ($prevSnap.system -and $prevSnap.system.ip_public -and ([string]$prevSnap.system.ip_public -ne $publicIp) -and $publicIp -ne "No disponible") {
                $detectedChanges += [ordered]@{
                    timestamp = $reportTimestamp
                    field     = "ip_public"
                    summary   = "IP pública: $($prevSnap.system.ip_public) -> $publicIp"
                    from      = [string]$prevSnap.system.ip_public
                    to        = $publicIp
                }
            }
        } catch {}
    }

    $allChanges = New-Object System.Collections.Generic.List[object]
    foreach ($chg in @($detectedChanges + $previousChanges)) {
        if ($null -eq $chg -or [string]::IsNullOrWhiteSpace([string]$chg.summary)) { continue }
        $allChanges.Add($chg)
        if ($allChanges.Count -ge 10) { break }
    }
    $mergedChanges = $allChanges.ToArray()

    $localData = [ordered]@{
        id            = $docId
        device_id     = $docId
        machine_guid  = $machineGuid
        legacy_doc_id = $legacyDocId
        agent_version = $CurrentVersion
        client_id     = $cfgClientId
        client_name   = $cfgClientName
        delegation    = $cfgDelegation
        zone          = $cfgZone
        terminal_id   = $computerName
        timestamp     = $reportTimestamp
        last_changes  = @($mergedChanges)
        system        = [ordered]@{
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
            top_ram_processes   = @($topRamLocal)
            top_cpu_processes   = @($topCpuLocal)
        }
    }

    $localData | ConvertTo-Json -Depth 7 | Set-Content -LiteralPath $jsonPath -Encoding UTF8

    # --------------------------------------------------------------------------
    # 3. Enviar Telemetría (Cloud Function segura o Firestore REST fallback)
    # --------------------------------------------------------------------------
    if (-not [string]::IsNullOrWhiteSpace($cfgIngestUrl) -and -not [string]::IsNullOrWhiteSpace($cfgApiKey)) {
        $fnBody = $localData | ConvertTo-Json -Depth 7 -Compress
        $headers = @{
            "x-madisa-key" = $cfgApiKey
        }
        Invoke-RestMethod -Uri $cfgIngestUrl -Method Post -Headers $headers -Body ([System.Text.Encoding]::UTF8.GetBytes($fnBody)) -ContentType "application/json; charset=utf-8" -TimeoutSec 20 | Out-Null
        Write-AgentLog "OK: Snapshot enviado vía Cloud Function (Doc: $docId, Delegación: $cfgDelegation)"
    } else {
        $topRamArrayJson = if ($topRamJsonItems.Count -gt 0) { ($topRamJsonItems -join ",") } else { "" }
        $topCpuArrayJson = if ($topCpuJsonItems.Count -gt 0) { ($topCpuJsonItems -join ",") } else { "" }

        $changesJsonItems = @()
        foreach ($chg in $mergedChanges) {
            if ($null -eq $chg) { continue }
            $cFields = @()
            $cFields += '"timestamp":{"stringValue":"' + (ConvertTo-EscapedJsonString ([string]$chg.timestamp)) + '"}'
            $cFields += '"field":{"stringValue":"' + (ConvertTo-EscapedJsonString ([string]$chg.field)) + '"}'
            $cFields += '"summary":{"stringValue":"' + (ConvertTo-EscapedJsonString ([string]$chg.summary)) + '"}'
            if ($chg.from) { $cFields += '"from":{"stringValue":"' + (ConvertTo-EscapedJsonString ([string]$chg.from)) + '"}' }
            if ($chg.to)   { $cFields += '"to":{"stringValue":"' + (ConvertTo-EscapedJsonString ([string]$chg.to)) + '"}' }
            $changesJsonItems += '{"mapValue":{"fields":{' + ($cFields -join ",") + '}}}'
        }
        $changesArrayJson = if ($changesJsonItems.Count -gt 0) { ($changesJsonItems -join ",") } else { "" }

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
    "device_id": { "stringValue": "$(ConvertTo-EscapedJsonString $docId)" },
    "machine_guid": { "stringValue": "$(ConvertTo-EscapedJsonString $machineGuid)" },
    "agent_version": { "stringValue": "$(ConvertTo-EscapedJsonString $CurrentVersion)" },
    "client_id": { "stringValue": "$(ConvertTo-EscapedJsonString $cfgClientId)" },
    "client_name": { "stringValue": "$(ConvertTo-EscapedJsonString $cfgClientName)" },
    "delegation": { "stringValue": "$(ConvertTo-EscapedJsonString $cfgDelegation)" },
    "zone": { "integerValue": $cfgZone },
    "terminal_id": { "stringValue": "$(ConvertTo-EscapedJsonString $computerName)" },
    "timestamp": { "stringValue": "$reportTimestamp" },
    "last_changes": {
      "arrayValue": {
        "values": [ $changesArrayJson ]
      }
    },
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

        $apiUrl = "https://firestore.googleapis.com/v1/projects/$cfgProjectId/databases/(default)/documents/terminals/$docId"
        Invoke-RestMethod -Uri $apiUrl -Method Patch -Body ([System.Text.Encoding]::UTF8.GetBytes($firestorePayload)) -ContentType "application/json; charset=utf-8" -TimeoutSec 15 | Out-Null
        Write-AgentLog "OK: Snapshot enviado vía Firestore REST (Doc: $docId, Delegación: $cfgDelegation)"
    }

    if ($script:InteractiveWizardUsed) {
        Write-WizardLine "[OK] Primer snapshot enviado correctamente (Doc: $docId, Delegación: $cfgDelegation)." "Green"
        if ($script:HasLiveConsole) {
            Write-WizardLine ""
            [void](Read-WizardPrompt "Pulsa ENTER para cerrar esta ventana...")
        }
        Close-AgentConsole
    } elseif ($needsAutoInstall) {
        Show-AgentMessage "Madisa Telemetry Agent v$CurrentVersion" "Agente instalado en $OutputDir.`nDevice ID: $docId`nDelegación: $cfgDelegation`nTarea programada cada 5 minutos activa." $false
    }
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
    if ($script:InteractiveWizardUsed) {
        Write-WizardLine "[ERROR] Configuración guardada, pero falló el envío inicial: $errDetail" "Red"
        Write-WizardLine "Revisa el log en: $logFile" "Yellow"
        if ($script:HasLiveConsole) {
            Write-WizardLine ""
            [void](Read-WizardPrompt "Pulsa ENTER para cerrar esta ventana...")
        }
        Close-AgentConsole
    } elseif ($needsAutoInstall) {
        Show-AgentMessage "Madisa Telemetry Agent" "Instalado en $OutputDir, pero ocurrió un error enviando la telemetría inicial. Revisa $logFile." $true
    }
}
