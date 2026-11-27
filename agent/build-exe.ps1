# ==============================================================================
# MADISA TELEMETRY - COMPILADOR DE AGENTE AUTÓNOMO (.EXE) v2.0.0
# Soporta ps2exe (si está instalado) o compilación nativa sin dependencias (csc.exe)
# ==============================================================================
param(
    [string]$SourceScript = (Join-Path $PSScriptRoot "agent-snapshot.ps1"),
    [string]$OutputExe    = (Join-Path $PSScriptRoot "dist\MadisaTelemetryAgent.exe"),
    [switch]$UsePs2Exe,
    [switch]$InstallPs2Exe
)

$ErrorActionPreference = "Stop"

if (-not (Test-Path -LiteralPath $SourceScript)) {
    throw "No se encuentra el script fuente: $SourceScript"
}

$outputParent = Split-Path -Path $OutputExe -Parent
if (-not (Test-Path -LiteralPath $outputParent)) {
    New-Item -ItemType Directory -Path $outputParent -Force | Out-Null
}

# Verificar sintaxis PowerShell 5.1 antes de empaquetar
$rawScript = Get-Content -LiteralPath $SourceScript -Raw -Encoding UTF8
$parseErrors = $null
[void][System.Management.Automation.PSParser]::Tokenize($rawScript, [ref]$parseErrors)
if ($parseErrors -and $parseErrors.Count -gt 0) {
    $errList = ($parseErrors | ForEach-Object { "Linea $($_.Token.StartLine): $($_.Message)" }) -join "`n"
    throw "Errores de sintaxis en $SourceScript`:`n$errList"
}

# Opción 1: ps2exe si está disponible o se solicita instalarlo
$ps2exeCmd = Get-Command Invoke-ps2exe -ErrorAction SilentlyContinue
if (-not $ps2exeCmd -and $InstallPs2Exe) {
    Write-Host "[*] Instalando módulo ps2exe desde PSGallery..."
    Install-Module -Name ps2exe -Scope CurrentUser -Force
    $ps2exeCmd = Get-Command Invoke-ps2exe -ErrorAction SilentlyContinue
}

if ($UsePs2Exe -and -not $ps2exeCmd) {
    throw "Se especificó -UsePs2Exe pero el módulo 'ps2exe' no está instalado. Ejecuta con -InstallPs2Exe o sin -UsePs2Exe para usar el compilador nativo .NET."
}

if ($ps2exeCmd -and ($UsePs2Exe -or (Get-Module -ListAvailable ps2exe))) {
    Write-Host "[*] Compilando con ps2exe -> $OutputExe"
    Invoke-ps2exe `
        -inputFile $SourceScript `
        -outputFile $OutputExe `
        -noConsole `
        -title "Madisa Telemetry Agent" `
        -description "Agente autónomo de telemetría Madisa v2.0.0" `
        -company "Madisa" `
        -product "Madisa Telemetry Suite" `
        -version "2.0.0.0" `
        -STA
    Write-Host "[OK] Ejecutable generado con ps2exe: $OutputExe"
    exit 0
}

# Opción 2: Compilador nativo .NET Framework 4.x (csc.exe) sin dependencias externas
$cscCandidates = @(
    "C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe",
    "C:\Windows\Microsoft.NET\Framework\v4.0.30319\csc.exe"
)
$cscPath = $cscCandidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $cscPath) {
    throw "No se encontró csc.exe (.NET Framework 4.x) ni ps2exe en este equipo."
}

$smaAssembly = [System.Reflection.Assembly]::LoadWithPartialName("System.Management.Automation")
if (-not $smaAssembly -or -not (Test-Path -LiteralPath $smaAssembly.Location)) {
    throw "No se pudo localizar System.Management.Automation.dll en el GAC."
}
$smaPath = $smaAssembly.Location

$tempDir = Join-Path -Path $env:TEMP -ChildPath ("madisa_build_" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $tempDir -Force | Out-Null

try {
    $csFile = Join-Path $tempDir "Program.cs"
    $resScript = Join-Path $tempDir "agent-snapshot.ps1"
    [System.IO.File]::WriteAllText($resScript, $rawScript, [System.Text.Encoding]::UTF8)

    $csSource = @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Management.Automation;
using System.Management.Automation.Runspaces;
using System.Reflection;
using System.Text;

[assembly: AssemblyTitle("Madisa Telemetry Agent")]
[assembly: AssemblyDescription("Agente autónomo de telemetría Madisa v2.0.0")]
[assembly: AssemblyCompany("Madisa")]
[assembly: AssemblyProduct("Madisa Telemetry Suite")]
[assembly: AssemblyVersion("2.0.0.0")]
[assembly: AssemblyFileVersion("2.0.0.0")]

namespace MadisaTelemetryAgent
{
    internal static class Program
    {
        [STAThread]
        private static int Main(string[] args)
        {
            try
            {
                string scriptText = ReadEmbeddedScript();
                if (string.IsNullOrWhiteSpace(scriptText))
                {
                    return 2;
                }

                using (Runspace runspace = RunspaceFactory.CreateRunspace())
                {
                    runspace.ApartmentState = System.Threading.ApartmentState.STA;
                    runspace.ThreadOptions = PSThreadOptions.UseCurrentThread;
                    runspace.Open();

                    string exePath = Assembly.GetExecutingAssembly().Location;
                    runspace.SessionStateProxy.SetVariable("__MadisaExePath", exePath);

                    using (PowerShell ps = PowerShell.Create())
                    {
                        ps.Runspace = runspace;
                        ps.AddScript(scriptText);
                        BindArguments(ps, args);
                        ps.Invoke();

                        if (ps.HadErrors && ps.Streams.Error.Count > 0)
                        {
                            return 1;
                        }
                    }
                }
                return 0;
            }
            catch
            {
                return 1;
            }
        }

        private static string ReadEmbeddedScript()
        {
            Assembly asm = Assembly.GetExecutingAssembly();
            using (Stream stream = asm.GetManifestResourceStream("agent-snapshot.ps1"))
            {
                if (stream == null) return null;
                using (StreamReader reader = new StreamReader(stream, Encoding.UTF8))
                {
                    return reader.ReadToEnd();
                }
            }
        }

        private static void BindArguments(PowerShell ps, string[] args)
        {
            if (args == null || args.Length == 0) return;

            var switchNames = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
            {
                "Install", "Run", "Uninstall", "Silent", "RegenerateDeviceId"
            };

            for (int i = 0; i < args.Length; i++)
            {
                string token = args[i];
                if (string.IsNullOrWhiteSpace(token)) continue;

                if (token.StartsWith("--")) token = "-" + token.Substring(2);

                if (token.StartsWith("-"))
                {
                    string name = token.Substring(1);
                    int eqIndex = name.IndexOf('=');
                    if (eqIndex > 0)
                    {
                        string key = name.Substring(0, eqIndex);
                        string val = name.Substring(eqIndex + 1);
                        ps.AddParameter(key, val);
                        continue;
                    }

                    if (switchNames.Contains(name))
                    {
                        ps.AddParameter(name, true);
                    }
                    else if (i + 1 < args.Length && !args[i + 1].StartsWith("-"))
                    {
                        ps.AddParameter(name, args[++i]);
                    }
                    else
                    {
                        ps.AddParameter(name, true);
                    }
                }
                else
                {
                    ps.AddArgument(token);
                }
            }
        }
    }
}
'@
    [System.IO.File]::WriteAllText($csFile, $csSource, [System.Text.Encoding]::UTF8)

    Write-Host "[*] Compilando ejecutable autónomo con .NET csc.exe -> $OutputExe"
    $cscArgs = @(
        "/nologo",
        "/target:winexe",
        "/optimize+",
        "/platform:anycpu",
        "/out:`"$OutputExe`"",
        "/reference:`"$smaPath`"",
        "/resource:`"$resScript`",agent-snapshot.ps1",
        "`"$csFile`""
    )

    $proc = Start-Process -FilePath $cscPath -ArgumentList $cscArgs -NoNewWindow -Wait -PassThru
    if ($proc.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $OutputExe)) {
        throw "Error compilando el ejecutable con csc.exe (exit code $($proc.ExitCode))."
    }

    $exeInfo = Get-Item -LiteralPath $OutputExe
    Write-Host "[OK] Ejecutable autónomo generado: $($exeInfo.FullName) ($([math]::Round($exeInfo.Length / 1KB, 1)) KB)"
} finally {
    if (Test-Path -LiteralPath $tempDir) {
        Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
