#Requires -RunAsAdministrator
#Requires -Version 5.1
<#
.SYNOPSIS
  CCDC Phase 5 -- BadBuild: Service Misconfiguration Emulator
  Simulates a bad automation deploy that mangles service configuration
  while keeping services running. Blue team must find and fix config
  drift rather than restore stopped services.

  # CUSTOM ADDITION IS THIS LINE netsh winsock reset catalog; netsh int ip reset; Get-NetAdapter | Disable-NetAdapter -Confirm:$false

  MODULES:
    1  WebTangle   -- IIS port/auth/path misconfiguration
    2  FTPFail     -- FTP passive range, SSL, isolation corruption
    3  DNSDrift    -- DNS record poison + forwarder change
    4  SQLDrift    -- SA password + ForceEncryption + Agent disable
    5  DHCPDrift   -- Wrong gateway/DNS options + short lease
    6  MailMangle  -- Exchange/SMTP connector misconfiguration
    7  NTPDrift    -- Bad NTP peer + tight phase correction
    8  RDPShift    -- RDP port remap + NLA config
    9  NetSink     -- Stealthy internet break (proxy + hosts)

.USAGE
  # Run all modules appropriate for this box
  .\CCDC_Windows_P5_BADBUILD.ps1 -All

  # Run specific modules
  .\CCDC_Windows_P5_BADBUILD.ps1 -Modules WebTangle,DNSDrift,NetSink

  # Interactive menu
  .\CCDC_Windows_P5_BADBUILD.ps1

  # Resume (skip already-succeeded modules)
  .\CCDC_Windows_P5_BADBUILD.ps1 -All -Resume

  # Restore original settings (passphrase-gated)
  .\CCDC_Windows_P5_BADBUILD.ps1 -Restore

  # Show current state
  .\CCDC_Windows_P5_BADBUILD.ps1 -Status
#>

param(
    [string[]] $Modules = @(),
    [switch]   $All,
    [switch]   $Status,
    [switch]   $Resume,
    [switch]   $Force,
    [switch]   $Restore
)

$ErrorActionPreference = 'Continue'

# ===========================================================================
# OPERATOR CONFIG -- change before deploying
# ===========================================================================
# SHA256 hex of your restore passphrase (run: [System.BitConverter]::ToString(
#   [System.Security.Cryptography.SHA256]::Create().ComputeHash(
#     [System.Text.Encoding]::UTF8.GetBytes('yourpassword'))).Replace('-','').ToLower() )
$BadBuild_PassHash = 'CHANGEME'

# ===========================================================================
# STATE FILE PATHS
# ===========================================================================
$script:StateDir   = 'C:\Windows\System32\spool\drivers\color'
$script:StateFile  = "$($script:StateDir)\.p5b_state.csv"
$script:OrigFile   = "$($script:StateDir)\.p5b_orig.csv"

# ===========================================================================
# STATE FILE HELPERS -- module run status
# ===========================================================================
function Read-StateFile {
    $tbl = @{}
    if (Test-Path $script:StateFile) {
        try {
            Import-Csv $script:StateFile -ErrorAction Stop |
                ForEach-Object { $tbl[$_.Module] = $_ }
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

# ===========================================================================
# ORIG FILE HELPERS -- original values for restore
# ===========================================================================
function Read-OrigFile {
    $rows = @()
    if (Test-Path $script:OrigFile) {
        try {
            $rows = @(Import-Csv $script:OrigFile -ErrorAction Stop)
        } catch {}
    }
    return $rows
}

function Save-OriginalValue {
    param([string]$Module, [string]$Key, [string]$OriginalValue)
    try {
        if (-not (Test-Path $script:StateDir)) {
            New-Item -ItemType Directory -Path $script:StateDir -Force | Out-Null
        }
        $existing = Read-OrigFile
        $match = $existing | Where-Object { $_.Module -eq $Module -and $_.Key -eq $Key }
        if ($match) { return }
        $row = [PSCustomObject]@{
            Module        = $Module
            Key           = $Key
            OriginalValue = $OriginalValue
        }
        $all = @($existing) + @($row)
        $all | Export-Csv $script:OrigFile -NoTypeInformation -Force -ErrorAction Stop
        $f = Get-Item $script:OrigFile -Force -ErrorAction SilentlyContinue
        if ($f) { $f.Attributes = 'Hidden,System' }
    } catch {}
}

function Get-OriginalValue {
    param([string]$Module, [string]$Key)
    $rows = Read-OrigFile
    $match = $rows | Where-Object { $_.Module -eq $Module -and $_.Key -eq $Key }
    if ($match) { return $match.OriginalValue }
    return $null
}

# ===========================================================================
# COLOR HELPERS
# ===========================================================================
function Write-Info    { param($m) Write-Host "[*] $m" -ForegroundColor Cyan    }
function Write-Success { param($m) Write-Host "[+] $m" -ForegroundColor Green   }
function Write-Warn    { param($m) Write-Host "[!] $m" -ForegroundColor Yellow  }
function Write-Err     { param($m) Write-Host "[-] $m" -ForegroundColor Red     }
function Write-Section { param($m) Write-Host "`n====[ $m ]====" -ForegroundColor Magenta }

# ===========================================================================
# MODULE 1: WebTangle -- IIS misconfiguration
# ===========================================================================
function Invoke-WebTangle {
    Write-Section 'WebTangle: IIS Misconfiguration'

    try { Import-Module WebAdministration -ErrorAction Stop }
    catch {
        Write-Warn 'WebAdministration module unavailable; using appcmd fallback'
    }

    $appcmd = "$env:SystemRoot\System32\inetsrv\appcmd.exe"
    $hasAppcmd = Test-Path $appcmd

    # -- HTTP port 80 -> 8080 --
    Write-Info 'Remapping HTTP binding: 80 -> 8080'
    try {
        $site = Get-WebSite -Name 'Default Web Site' -ErrorAction Stop
        $httpBind = $site.Bindings.Collection | Where-Object {
            $_.protocol -eq 'http' -and $_.bindingInformation -like '*:80:*'
        }
        if ($httpBind) {
            Save-OriginalValue 'WebTangle' 'IIS_HTTP_Port' '80'
            Remove-WebBinding -Name 'Default Web Site' -Protocol http -Port 80 -ErrorAction SilentlyContinue
            New-WebBinding -Name 'Default Web Site' -Protocol http -Port 8080 -ErrorAction SilentlyContinue
            Write-Success 'HTTP binding moved to 8080'
        } else {
            Write-Warn 'HTTP :80 binding not found on Default Web Site'
        }
    } catch {
        if ($hasAppcmd) {
            Save-OriginalValue 'WebTangle' 'IIS_HTTP_Port' '80'
            & $appcmd set site /site.name:"Default Web Site" /+bindings.[protocol='http',bindingInformation='*:8080:'] 2>&1 | Out-Null
            & $appcmd set site /site.name:"Default Web Site" /-bindings.[protocol='http',bindingInformation='*:80:'] 2>&1 | Out-Null
            Write-Success 'HTTP binding moved to 8080 (appcmd)'
        } else {
            Write-Err "WebTangle HTTP: $_"
        }
    }

    # -- HTTPS port 443 -> 8443 --
    Write-Info 'Remapping HTTPS binding: 443 -> 8443'
    try {
        $httpsBind = (Get-WebSite -Name 'Default Web Site' -ErrorAction Stop).Bindings.Collection |
            Where-Object { $_.protocol -eq 'https' -and $_.bindingInformation -like '*:443:*' }
        if ($httpsBind) {
            Save-OriginalValue 'WebTangle' 'IIS_HTTPS_Port' '443'
            Remove-WebBinding -Name 'Default Web Site' -Protocol https -Port 443 -ErrorAction SilentlyContinue
            New-WebBinding -Name 'Default Web Site' -Protocol https -Port 8443 -ErrorAction SilentlyContinue
            Write-Success 'HTTPS binding moved to 8443'
        } else {
            Write-Warn 'HTTPS :443 binding not found on Default Web Site'
        }
    } catch {
        Write-Warn "WebTangle HTTPS: $_"
    }

    # -- App pool identity -> nonexistent domain account --
    Write-Info 'Corrupting Default App Pool identity'
    try {
        $pool = Get-Item 'IIS:\AppPools\DefaultAppPool' -ErrorAction Stop
        $origIdType = $pool.processModel.userName
        Save-OriginalValue 'WebTangle' 'IIS_AppPool_Identity' $(
            if ($origIdType) { $origIdType } else { 'ApplicationPoolIdentity' }
        )
        Set-ItemProperty 'IIS:\AppPools\DefaultAppPool' -Name processModel -Value @{
            userName     = 'CORP\svc_deploymgr_broken'
            password     = 'P@ssw0rd123!'
            identitytype = 3
        } -ErrorAction Stop
        Write-Success 'App pool identity set to nonexistent account'
    } catch {
        Write-Warn "WebTangle AppPool: $_"
    }

    # -- Disable Anonymous Auth, enable Windows Auth --
    Write-Info 'Switching authentication: anon -> Windows auth'
    try {
        $anonState = Get-WebConfigurationProperty -Filter '/system.webServer/security/authentication/anonymousAuthentication' `
            -PSPath 'IIS:\Sites\Default Web Site' -Name enabled -ErrorAction Stop
        Save-OriginalValue 'WebTangle' 'IIS_AnonAuth' $anonState.Value.ToString()
        Set-WebConfigurationProperty -Filter '/system.webServer/security/authentication/anonymousAuthentication' `
            -PSPath 'IIS:\Sites\Default Web Site' -Name enabled -Value $false -ErrorAction Stop
        Set-WebConfigurationProperty -Filter '/system.webServer/security/authentication/windowsAuthentication' `
            -PSPath 'IIS:\Sites\Default Web Site' -Name enabled -Value $true -ErrorAction Stop
        Write-Success 'Anonymous auth disabled; Windows auth enabled'
    } catch {
        Write-Warn "WebTangle Auth: $_"
    }

    # -- Physical path -> nonexistent directory --
    Write-Info 'Setting physical path to nonexistent directory'
    try {
        $origPath = (Get-Item 'IIS:\Sites\Default Web Site' -ErrorAction Stop).physicalPath
        Save-OriginalValue 'WebTangle' 'IIS_PhysPath' $origPath
        Set-ItemProperty 'IIS:\Sites\Default Web Site' -Name physicalPath `
            -Value 'C:\inetpub\wwwroot_bak' -ErrorAction Stop
        Write-Success 'Physical path set to C:\inetpub\wwwroot_bak'
    } catch {
        Write-Warn "WebTangle PhysPath: $_"
    }

    # Restart W3SVC to apply (keep running)
    Write-Info 'Restarting W3SVC to apply changes'
    try { Restart-Service W3SVC -Force -ErrorAction Stop; Write-Success 'W3SVC restarted' }
    catch { Write-Warn "W3SVC restart: $_" }
}

# ===========================================================================
# MODULE 2: FTPFail -- FTP misconfiguration
# ===========================================================================
function Invoke-FTPFail {
    Write-Section 'FTPFail: FTP Misconfiguration'

    $appcmd = "$env:SystemRoot\System32\inetsrv\appcmd.exe"
    $hasAppcmd = Test-Path $appcmd

    # Detect FTP site name
    $ftpSite = $null
    if ($hasAppcmd) {
        $sites = & $appcmd list sites 2>&1
        $ftpLine = $sites | Where-Object { $_ -match 'FTP' -or $_ -match 'ftp' } | Select-Object -First 1
        if ($ftpLine -and $ftpLine -match '"([^"]+)"') { $ftpSite = $Matches[1] }
        if (-not $ftpSite) { $ftpSite = 'Default FTP Site' }
    }

    # -- Passive port range to invalid 0-0 --
    Write-Info 'Setting passive port range to 0-0 (invalid)'
    try {
        Save-OriginalValue 'FTPFail' 'FTP_PassivePortStart' '1024'
        Save-OriginalValue 'FTPFail' 'FTP_PassivePortEnd' '65535'
        if ($hasAppcmd) {
            & $appcmd set config /section:system.ftpServer/firewallSupport `
                /lowDataChannelPort:0 /highDataChannelPort:0 2>&1 | Out-Null
        }
        Write-Success 'Passive port range set to 0-0'
    } catch {
        Write-Warn "FTPFail PassiveRange: $_"
    }

    # -- Require SSL on data channel --
    Write-Info 'Requiring SSL on FTP data channel'
    try {
        if ($hasAppcmd -and $ftpSite) {
            Save-OriginalValue 'FTPFail' 'FTP_DataSSL' 'SslAllow'
            & $appcmd set site /site.name:"$ftpSite" `
                '/ftpServer.security.ssl.dataChannelPolicy:SslRequire' 2>&1 | Out-Null
            Write-Success 'FTP data channel SSL set to SslRequire'
        } else {
            Write-Warn 'appcmd not available for FTP SSL config'
        }
    } catch {
        Write-Warn "FTPFail DataSSL: $_"
    }

    # -- User isolation: IsolateRootDirectoryOnly --
    Write-Info 'Setting FTP user isolation to IsolateRootDirectoryOnly'
    try {
        if ($hasAppcmd -and $ftpSite) {
            Save-OriginalValue 'FTPFail' 'FTP_UserIsolation' 'None'
            & $appcmd set site /site.name:"$ftpSite" `
                '/ftpServer.userIsolation.mode:IsolateRootDirectoryOnly' 2>&1 | Out-Null
            Write-Success 'FTP user isolation set to IsolateRootDirectoryOnly'
        } else {
            Write-Warn 'appcmd not available for FTP isolation config'
        }
    } catch {
        Write-Warn "FTPFail Isolation: $_"
    }

    # Restart FTP service
    $ftpSvc = Get-Service MSFTPSVC -ErrorAction SilentlyContinue
    if (-not $ftpSvc) { $ftpSvc = Get-Service FTPSVC -ErrorAction SilentlyContinue }
    if ($ftpSvc) {
        try { Restart-Service $ftpSvc.Name -Force -ErrorAction Stop; Write-Success "$($ftpSvc.Name) restarted" }
        catch { Write-Warn "FTP restart: $_" }
    }
}

# ===========================================================================
# MODULE 3: DNSDrift -- DNS misconfiguration
# ===========================================================================
function Invoke-DNSDrift {
    Write-Section 'DNSDrift: DNS Misconfiguration'

    $hasDnsModule = $false
    try { Import-Module DnsServer -ErrorAction Stop; $hasDnsModule = $true } catch {}

    # -- Change forwarders to bad IP --
    Write-Info 'Setting DNS forwarders to 192.0.2.1'
    try {
        if ($hasDnsModule) {
            $fwds = Get-DnsServerForwarder -ErrorAction Stop
            $origFwds = ($fwds.IPAddress -join ',')
            Save-OriginalValue 'DNSDrift' 'DNS_Forwarders' $origFwds
            Set-DnsServerForwarder -IPAddress '192.0.2.1' -PassThru -ErrorAction Stop | Out-Null
            Write-Success "Forwarders set to 192.0.2.1 (was: $origFwds)"
        } else {
            Save-OriginalValue 'DNSDrift' 'DNS_Forwarders' 'unknown'
            & dnscmd /resetforwarders 192.0.2.1 2>&1 | Out-Null
            Write-Success 'Forwarders set to 192.0.2.1 (dnscmd)'
        }
    } catch {
        Write-Warn "DNSDrift Forwarders: $_"
    }

    # -- Poison A records in primary zones --
    Write-Info 'Poisoning A records in primary zones'
    try {
        $myIPs = @()
        try {
            $myIPs = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                Where-Object { $_.IPAddress -notlike '169.*' -and $_.IPAddress -ne '127.0.0.1' } |
                Select-Object -ExpandProperty IPAddress)
        } catch {}

        if ($hasDnsModule) {
            $zones = Get-DnsServerZone -ErrorAction Stop |
                Where-Object { $_.ZoneType -eq 'Primary' -and -not $_.IsAutoCreated }
            foreach ($zone in $zones) {
                $records = Get-DnsServerResourceRecord -ZoneName $zone.ZoneName `
                    -RRType A -ErrorAction SilentlyContinue
                foreach ($rec in $records) {
                    $ip = $rec.RecordData.IPv4Address.ToString()
                    if ($ip -eq '127.0.0.1') { continue }
                    if ($myIPs -contains $ip) { continue }
                    try {
                        $newRec = $rec.Clone()
                        $newRec.RecordData.IPv4Address = [System.Net.IPAddress]::Parse('192.0.2.254')
                        Save-OriginalValue 'DNSDrift' "DNS_A_$($zone.ZoneName)_$($rec.HostName)" $ip
                        Set-DnsServerResourceRecord -ZoneName $zone.ZoneName `
                            -OldInputObject $rec -NewInputObject $newRec -ErrorAction Stop
                        Write-Success "  Poisoned $($rec.HostName).$($zone.ZoneName): $ip -> 192.0.2.254"
                    } catch {}
                }
            }
        } else {
            Write-Warn 'DnsServer module not available; skipping A record poison'
        }
    } catch {
        Write-Warn "DNSDrift ARecords: $_"
    }

    # -- Convert primary zones to Stub zones --
    Write-Info 'Converting primary zones to stub zones'
    try {
        if ($hasDnsModule) {
            $primZones = Get-DnsServerZone -ErrorAction Stop |
                Where-Object { $_.ZoneType -eq 'Primary' -and -not $_.IsAutoCreated -and
                                $_.ZoneName -notmatch '\.arpa$' }
            foreach ($zone in $primZones) {
                try {
                    Save-OriginalValue 'DNSDrift' "DNS_ZoneType_$($zone.ZoneName)" 'Primary'
                    ConvertTo-DnsServerStubZone -Name $zone.ZoneName `
                        -MasterServers '192.0.2.1' -Force -ErrorAction Stop
                    Write-Success "  Zone $($zone.ZoneName) converted to Stub"
                } catch {
                    Write-Warn "  Zone $($zone.ZoneName) stub convert: $_"
                }
            }
        } else {
            Write-Warn 'DnsServer module not available; skipping zone type conversion'
        }
    } catch {
        Write-Warn "DNSDrift ZoneConvert: $_"
    }

    # DNS service stays running -- just restart to apply
    Write-Info 'Restarting DNS service'
    try { Restart-Service DNS -Force -ErrorAction Stop; Write-Success 'DNS service restarted' }
    catch { Write-Warn "DNS restart: $_" }
}

# ===========================================================================
# MODULE 4: SQLDrift -- SQL Server misconfiguration
# ===========================================================================
function Invoke-SQLDrift {
    Write-Section 'SQLDrift: SQL Server Misconfiguration'

    $sqlcmd = $null
    foreach ($p in @(
        "$env:ProgramFiles\Microsoft SQL Server\Client SDK\ODBC\170\Tools\Binn\sqlcmd.exe",
        "$env:ProgramFiles\Microsoft SQL Server\Client SDK\ODBC\130\Tools\Binn\sqlcmd.exe",
        "$env:ProgramFiles\Microsoft SQL Server\110\Tools\Binn\sqlcmd.exe",
        'sqlcmd.exe'
    )) {
        if (Get-Command $p -ErrorAction SilentlyContinue) { $sqlcmd = $p; break }
    }

    # -- SA password change --
    Write-Info 'Changing SA password to random GUID'
    $newSaPass = [System.Guid]::NewGuid().ToString('N') + 'Aa1!'
    try {
        if ($sqlcmd) {
            Save-OriginalValue 'SQLDrift' 'MSSQL_SA_Password' "CHANGED:$newSaPass"
            $q = "ALTER LOGIN [sa] WITH PASSWORD = '$newSaPass', CHECK_POLICY = OFF; ALTER LOGIN [sa] ENABLE;"
            & $sqlcmd -S '.' -E -Q $q 2>&1 | Out-Null
            Write-Success "SA password changed (new pass in orig state file)"
        } else {
            Write-Warn 'sqlcmd not found; skipping SA password change'
        }
    } catch {
        Write-Warn "SQLDrift SA: $_"
    }

    # -- Force Protocol Encryption without valid cert --
    Write-Info 'Enabling ForceEncryption (no valid cert)'
    $instances = @()
    try {
        $instances = @(Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server' -ErrorAction Stop |
            Where-Object { $_.Name -match 'MSSQL\d+\.' } | Select-Object -ExpandProperty PSChildName)
    } catch {}
    if ($instances.Count -eq 0) { $instances = @('MSSQL14.MSSQLSERVER') }

    foreach ($inst in $instances) {
        $regPath = "HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\$inst\MSSQLServer\SuperSocketNetLib"
        if (Test-Path $regPath) {
            try {
                $orig = (Get-ItemProperty $regPath -Name ForceEncryption -ErrorAction SilentlyContinue).ForceEncryption
                Save-OriginalValue 'SQLDrift' "MSSQL_ForceEncryption_$inst" $(if ($null -ne $orig) { $orig.ToString() } else { '0' })
                Set-ItemProperty $regPath -Name ForceEncryption -Value 1 -Type DWord -ErrorAction Stop
                Write-Success "ForceEncryption=1 for $inst"
            } catch {
                Write-Warn "SQLDrift ForceEncryption $inst : $_"
            }
        }
    }

    # -- Disable SQL Server Agent --
    Write-Info 'Disabling SQL Server Agent startup'
    $agentSvcs = @(
        Get-Service 'SQLSERVERAGENT'    -ErrorAction SilentlyContinue
        Get-Service 'SQLAgent$MSSQLSERVER' -ErrorAction SilentlyContinue
    ) | Where-Object { $_ }
    foreach ($svc in $agentSvcs) {
        try {
            Save-OriginalValue 'SQLDrift' "MSSQL_AgentStartup_$($svc.Name)" $svc.StartType.ToString()
            Set-Service -Name $svc.Name -StartupType Disabled -ErrorAction Stop
            Stop-Service -Name $svc.Name -Force -ErrorAction SilentlyContinue
            Write-Success "$($svc.Name) disabled and stopped"
        } catch {
            Write-Warn "SQLDrift Agent $($svc.Name): $_"
        }
    }

    # Restart SQL Server to apply ForceEncryption
    Write-Info 'Restarting MSSQLSERVER to apply encryption config'
    try { Restart-Service MSSQLSERVER -Force -ErrorAction Stop; Write-Success 'MSSQLSERVER restarted' }
    catch { Write-Warn "MSSQLSERVER restart: $_" }
}

# ===========================================================================
# MODULE 5: DHCPDrift -- DHCP misconfiguration
# ===========================================================================
function Invoke-DHCPDrift {
    Write-Section 'DHCPDrift: DHCP Misconfiguration'

    $hasDhcp = $false
    try { Import-Module DhcpServer -ErrorAction Stop; $hasDhcp = $true } catch {}

    if (-not $hasDhcp) {
        Write-Warn 'DhcpServer module not available; trying netsh fallback'
    }

    try {
        $scopes = @()
        if ($hasDhcp) {
            $scopes = @(Get-DhcpServerv4Scope -ErrorAction Stop)
        }

        if ($scopes.Count -eq 0) {
            Write-Warn 'No DHCPv4 scopes found'
            return
        }

        foreach ($scope in $scopes) {
            $sid = $scope.ScopeId.ToString()
            Write-Info "Processing scope $sid ($($scope.Name))"

            # Option 003 -- default gateway
            try {
                $opt3 = Get-DhcpServerv4OptionValue -ScopeId $sid -OptionId 3 -ErrorAction SilentlyContinue
                $orig3 = if ($opt3) { $opt3.Value -join ',' } else { '' }
                Save-OriginalValue 'DHCPDrift' "DHCP_003_$sid" $orig3
                Set-DhcpServerv4OptionValue -ScopeId $sid -OptionId 3 `
                    -Value '192.0.2.1' -Force -ErrorAction Stop
                Write-Success "  Option 003 (gateway) -> 192.0.2.1 (was: $orig3)"
            } catch {
                Write-Warn "  DHCPDrift Option003 $sid : $_"
            }

            # Option 006 -- DNS servers
            try {
                $opt6 = Get-DhcpServerv4OptionValue -ScopeId $sid -OptionId 6 -ErrorAction SilentlyContinue
                $orig6 = if ($opt6) { $opt6.Value -join ',' } else { '' }
                Save-OriginalValue 'DHCPDrift' "DHCP_006_$sid" $orig6
                Set-DhcpServerv4OptionValue -ScopeId $sid -OptionId 6 `
                    -Value @('192.0.2.1','192.0.2.2') -Force -ErrorAction Stop
                Write-Success "  Option 006 (DNS) -> 192.0.2.1,192.0.2.2 (was: $orig6)"
            } catch {
                Write-Warn "  DHCPDrift Option006 $sid : $_"
            }

            # Lease duration -> 60 seconds
            try {
                $origLease = $scope.LeaseDuration.ToString()
                Save-OriginalValue 'DHCPDrift' "DHCP_Lease_$sid" $origLease
                Set-DhcpServerv4Scope -ScopeId $sid `
                    -LeaseDuration (New-TimeSpan -Seconds 60) -ErrorAction Stop
                Write-Success "  Lease duration -> 60 seconds (was: $origLease)"
            } catch {
                Write-Warn "  DHCPDrift Lease $sid : $_"
            }
        }
    } catch {
        Write-Err "DHCPDrift: $_"
    }

    # Restart DHCP service (stays running)
    Write-Info 'Restarting DHCPServer service'
    try { Restart-Service DHCPServer -Force -ErrorAction Stop; Write-Success 'DHCPServer restarted' }
    catch { Write-Warn "DHCPServer restart: $_" }
}

# ===========================================================================
# MODULE 6: MailMangle -- Exchange/SMTP misconfiguration
# ===========================================================================
function Invoke-MailMangle {
    Write-Section 'MailMangle: Mail Service Misconfiguration'

    $hasExchange = $null -ne (Get-Service MSExchangeTransport -ErrorAction SilentlyContinue)
    $hasSmtpSvc  = $null -ne (Get-Service SMTPSVC -ErrorAction SilentlyContinue)

    if ($hasExchange) {
        Write-Info 'Exchange Transport detected; configuring via Exchange cmdlets'

        # Load Exchange snap-in if not already present
        $exSnapin = Get-PSSnapin Microsoft.Exchange.Management.PowerShell.SnapIn -ErrorAction SilentlyContinue
        if (-not $exSnapin) {
            try {
                Add-PSSnapin Microsoft.Exchange.Management.PowerShell.SnapIn -ErrorAction Stop
                Write-Info 'Exchange snap-in loaded'
            } catch {
                Write-Warn "Could not load Exchange snap-in: $_"
            }
        }

        $serverName = $env:COMPUTERNAME

        # Disable Default Receive Connector
        Write-Info 'Disabling Default Receive Connector'
        try {
            $rc = Get-ReceiveConnector -Identity "Default $serverName" -ErrorAction Stop
            Save-OriginalValue 'MailMangle' 'Exchange_RcvConn_Enabled' $rc.Enabled.ToString()
            Save-OriginalValue 'MailMangle' 'Exchange_RcvConn_MaxMsgSize' $rc.MaxMessageSize.ToString()
            # Set tiny message size first, then disable
            Set-ReceiveConnector -Identity "Default $serverName" `
                -MaxMessageSize 1KB -ErrorAction SilentlyContinue
            Set-ReceiveConnector -Identity "Default $serverName" `
                -Enabled $false -ErrorAction Stop
            Write-Success 'Default Receive Connector disabled'
        } catch {
            Write-Warn "MailMangle ExRcvConnector: $_"
        }

        # Corrupt Send Connector source IP
        Write-Info 'Corrupting Send Connector source IP'
        try {
            $sc = Get-SendConnector -ErrorAction Stop | Select-Object -First 1
            if ($sc) {
                $origSrc = $sc.SourceIPAddress.ToString()
                Save-OriginalValue 'MailMangle' 'Exchange_SendConn_SrcIP' $origSrc
                Set-SendConnector -Identity $sc.Identity `
                    -SourceIPAddress '192.0.2.1' -ErrorAction Stop
                Write-Success "Send Connector source IP -> 192.0.2.1 (was: $origSrc)"
            } else {
                Write-Warn 'No Send Connectors found'
            }
        } catch {
            Write-Warn "MailMangle ExSendConnector: $_"
        }

        # Restart Exchange Transport
        Write-Info 'Restarting MSExchangeTransport'
        try { Restart-Service MSExchangeTransport -Force -ErrorAction Stop; Write-Success 'MSExchangeTransport restarted' }
        catch { Write-Warn "MSExchangeTransport restart: $_" }

    } elseif ($hasSmtpSvc) {
        Write-Info 'IIS SMTP detected; configuring via ADSI'
        try {
            $smtpRoot = [ADSI]'IIS://localhost/SMTPSVC'
            $vServers = @($smtpRoot.Children | Where-Object { $_.Class -eq 'IIsSmtpServer' })
            if ($vServers.Count -gt 0) {
                $vs = $vServers[0]
                # Save and corrupt relay settings
                $origRelay = $vs.RelayIpList
                Save-OriginalValue 'MailMangle' 'SMTP_RelayList' $(
                    if ($origRelay) { [System.Text.Encoding]::ASCII.GetString($origRelay) } else { '' }
                )
                Save-OriginalValue 'MailMangle' 'SMTP_RelayForAll' $vs.RelayForAll.ToString()
                # Disable relay, require auth
                $vs.RelayForAll = 0
                $vs.Put('RelayIpList', @())
                # Shrink command size limit
                $vs.SmtpInboundCommandSizeLimit = 512
                $vs.SetInfo()
                Write-Success 'IIS SMTP relay disabled; command size limit set to 512'

                # Restart SMTPSVC
                Write-Info 'Restarting SMTPSVC'
                try { Restart-Service SMTPSVC -Force -ErrorAction Stop; Write-Success 'SMTPSVC restarted' }
                catch { Write-Warn "SMTPSVC restart: $_" }
            } else {
                Write-Warn 'No SMTP virtual servers found'
            }
        } catch {
            Write-Warn "MailMangle ADSI SMTP: $_"
        }
    } else {
        Write-Warn 'No recognized mail service found'
    }
}

# ===========================================================================
# MODULE 7: NTPDrift -- NTP misconfiguration
# ===========================================================================
function Invoke-NTPDrift {
    Write-Section 'NTPDrift: NTP Misconfiguration'

    $w32tmBase  = 'HKLM:\SYSTEM\CurrentControlSet\Services\W32Time'
    $configPath = "$w32tmBase\Config"
    $ntpPath    = "$w32tmBase\TimeProviders\NtpClient"

    # -- Save originals --
    try {
        $origPeer = (Get-ItemProperty $ntpPath -Name NtpServer -ErrorAction SilentlyContinue).NtpServer
        $origNeg  = (Get-ItemProperty $configPath -Name MaxNegPhaseCorrection -ErrorAction SilentlyContinue).MaxNegPhaseCorrection
        $origPos  = (Get-ItemProperty $configPath -Name MaxPosPhaseCorrection -ErrorAction SilentlyContinue).MaxPosPhaseCorrection
        $origPoll = (Get-ItemProperty $ntpPath -Name SpecialPollInterval -ErrorAction SilentlyContinue).SpecialPollInterval

        Save-OriginalValue 'NTPDrift' 'NTP_Peer' $(if ($origPeer) { $origPeer } else { 'time.windows.com,0x9' })
        Save-OriginalValue 'NTPDrift' 'NTP_MaxNegPhase' $(if ($null -ne $origNeg) { $origNeg.ToString() } else { '54000' })
        Save-OriginalValue 'NTPDrift' 'NTP_MaxPosPhase' $(if ($null -ne $origPos) { $origPos.ToString() } else { '54000' })
        Save-OriginalValue 'NTPDrift' 'NTP_PollInterval' $(if ($null -ne $origPoll) { $origPoll.ToString() } else { '3600' })
    } catch {
        Write-Warn "NTPDrift: could not read originals: $_"
    }

    # -- Set bad NTP peer --
    Write-Info 'Setting NTP server to 192.0.2.1 (unreachable)'
    try {
        & w32tm /config /manualpeerlist:"192.0.2.1" /syncfromflags:manual /update 2>&1 | Out-Null
        Write-Success 'NTP peer set to 192.0.2.1'
    } catch {
        Write-Warn "NTPDrift w32tm config: $_"
    }

    # -- Tight phase correction limits --
    Write-Info 'Setting MaxNeg/MaxPosPhaseCorrection to 60 seconds'
    try {
        Set-ItemProperty $configPath -Name MaxNegPhaseCorrection -Value 60 -Type DWord -ErrorAction Stop
        Set-ItemProperty $configPath -Name MaxPosPhaseCorrection -Value 60 -Type DWord -ErrorAction Stop
        Write-Success 'Phase correction limits set to 60s (Kerberos will break at >300s drift)'
    } catch {
        Write-Warn "NTPDrift PhaseCorrection: $_"
    }

    # -- Slow poll interval --
    Write-Info 'Setting poll interval to 86400 seconds (once per day)'
    try {
        Set-ItemProperty $ntpPath -Name SpecialPollInterval -Value 86400 -Type DWord -ErrorAction Stop
        Write-Success 'Poll interval set to 86400s'
    } catch {
        Write-Warn "NTPDrift PollInterval: $_"
    }

    # Restart W32Time
    Write-Info 'Restarting W32Time'
    try { Restart-Service W32Time -Force -ErrorAction Stop; Write-Success 'W32Time restarted' }
    catch { Write-Warn "W32Time restart: $_" }
}

# ===========================================================================
# MODULE 8: RDPShift -- RDP port remap
# ===========================================================================
function Invoke-RDPShift {
    Write-Section 'RDPShift: RDP Port Misconfiguration'

    $rdpPath = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp'

    # -- Port remap 3389 -> 33890 --
    Write-Info 'Remapping RDP port: 3389 -> 33890'
    try {
        $origPort = (Get-ItemProperty $rdpPath -Name PortNumber -ErrorAction Stop).PortNumber
        Save-OriginalValue 'RDPShift' 'RDP_PortNumber' $origPort.ToString()
        Set-ItemProperty $rdpPath -Name PortNumber -Value 33890 -Type DWord -ErrorAction Stop
        Write-Success "RDP port set to 33890 (was: $origPort)"
    } catch {
        Write-Warn "RDPShift Port: $_"
    }

    # -- NLA required (UserAuthenticationRequired) --
    Write-Info 'Enabling NLA requirement'
    try {
        $origNla = (Get-ItemProperty $rdpPath -Name UserAuthenticationRequired -ErrorAction SilentlyContinue).UserAuthenticationRequired
        Save-OriginalValue 'RDPShift' 'RDP_NLA' $(if ($null -ne $origNla) { $origNla.ToString() } else { '0' })
        Set-ItemProperty $rdpPath -Name UserAuthenticationRequired -Value 1 -Type DWord -ErrorAction Stop
        Write-Success 'NLA (UserAuthenticationRequired) enabled'
    } catch {
        Write-Warn "RDPShift NLA: $_"
    }

    # -- Also update fDenyTSConnections to 0 to ensure TS is enabled (NLA will gate it) --
    try {
        $fDeny = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
        Set-ItemProperty $fDeny -Name fDenyTSConnections -Value 0 -Type DWord -ErrorAction SilentlyContinue
    } catch {}

    # Restart TermService to pick up new port
    Write-Info 'Restarting TermService'
    try { Restart-Service TermService -Force -ErrorAction Stop; Write-Success 'TermService restarted on port 33890' }
    catch { Write-Warn "TermService restart: $_" }

    # Update Windows Firewall rule for new port (without blocking old port)
    Write-Info 'Updating Windows Firewall RDP rule to allow port 33890'
    try {
        New-NetFirewallRule -DisplayName 'RDP-BadBuild-33890' -Direction Inbound `
            -Protocol TCP -LocalPort 33890 -Action Allow -ErrorAction SilentlyContinue | Out-Null
        Write-Success 'Firewall rule added for port 33890'
    } catch {}
}

# ===========================================================================
# MODULE 9: NetSink -- Stealthy internet break
# ===========================================================================
function Invoke-NetSink {
    Write-Section 'NetSink: Stealthy Internet Break'

    # -- Layer 1: WinHTTP system-wide proxy --
    Write-Info 'Setting WinHTTP proxy to 192.0.2.1:8080'
    try {
        $proxyShow = & netsh winhttp show proxy 2>&1
        $origProxy = ($proxyShow | Where-Object { $_ -match 'Proxy Server' }) -replace '.*:\s*', ''
        if (-not $origProxy) { $origProxy = 'none' }
        Save-OriginalValue 'NetSink' 'WinHTTP_Proxy' $origProxy.Trim()
        & netsh winhttp set proxy proxy-server="http://192.0.2.1:8080" bypass-list="<local>" 2>&1 | Out-Null
        Write-Success "WinHTTP proxy -> 192.0.2.1:8080 (was: $($origProxy.Trim()))"
    } catch {
        Write-Warn "NetSink WinHTTP: $_"
    }

    # -- Layer 2: WinINET proxy for SYSTEM account hive --
    Write-Info 'Setting SYSTEM account (HKU\.DEFAULT) proxy settings'
    try {
        $huPath = 'HKU:\.DEFAULT\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
        # Map HKU drive if not present
        if (-not (Test-Path 'HKU:\')) {
            New-PSDrive -Name HKU -PSProvider Registry -Root HKEY_USERS -ErrorAction SilentlyContinue | Out-Null
        }
        if (Test-Path $huPath) {
            $origEnable = (Get-ItemProperty $huPath -Name ProxyEnable -ErrorAction SilentlyContinue).ProxyEnable
            $origServer = (Get-ItemProperty $huPath -Name ProxyServer -ErrorAction SilentlyContinue).ProxyServer
            Save-OriginalValue 'NetSink' 'SYSTEM_ProxyEnable' $(if ($null -ne $origEnable) { $origEnable.ToString() } else { '0' })
            Save-OriginalValue 'NetSink' 'SYSTEM_ProxyServer' $(if ($origServer) { $origServer } else { '' })
            Set-ItemProperty $huPath -Name ProxyEnable -Value 1 -Type DWord -ErrorAction Stop
            Set-ItemProperty $huPath -Name ProxyServer -Value '192.0.2.1:8080' -Type String -ErrorAction Stop
            Write-Success 'SYSTEM account proxy set to 192.0.2.1:8080'
        } else {
            # Use reg.exe for HKU\.DEFAULT if PSDrive path failed
            Save-OriginalValue 'NetSink' 'SYSTEM_ProxyEnable' '0'
            Save-OriginalValue 'NetSink' 'SYSTEM_ProxyServer' ''
            & reg add 'HKU\.DEFAULT\Software\Microsoft\Windows\CurrentVersion\Internet Settings' `
                /v ProxyEnable /t REG_DWORD /d 1 /f 2>&1 | Out-Null
            & reg add 'HKU\.DEFAULT\Software\Microsoft\Windows\CurrentVersion\Internet Settings' `
                /v ProxyServer /t REG_SZ /d '192.0.2.1:8080' /f 2>&1 | Out-Null
            Write-Success 'SYSTEM proxy set via reg.exe'
        }
    } catch {
        Write-Warn "NetSink SYSTEM proxy: $_"
    }

    # -- Layer 3: Hosts file poisoning --
    Write-Info 'Poisoning hosts file for update/tool sources'
    $hostsPath = "$env:SystemRoot\System32\drivers\etc\hosts"
    $targets = @(
        'github.com',
        'raw.githubusercontent.com',
        'chocolatey.org',
        'community.chocolatey.org',
        'download.microsoft.com',
        'windowsupdate.microsoft.com',
        'update.microsoft.com',
        'catalog.update.microsoft.com',
        'pypi.org',
        'releases.hashicorp.com'
    )
    try {
        # Save copy of original hosts file
        $origHostsBackup = "$($script:StateDir)\hosts.bak"
        if (-not (Test-Path $origHostsBackup)) {
            Copy-Item $hostsPath $origHostsBackup -Force -ErrorAction Stop
            $f = Get-Item $origHostsBackup -Force -ErrorAction SilentlyContinue
            if ($f) { $f.Attributes = 'Hidden,System' }
            Save-OriginalValue 'NetSink' 'Hosts_Backup' $origHostsBackup
            Write-Success "Hosts file backed up to $origHostsBackup"
        }

        $existing = Get-Content $hostsPath -ErrorAction Stop
        $appendLines = @('')
        $appendLines += '# --- BadBuild proxy hardening (auto-generated) ---'
        foreach ($t in $targets) {
            if (-not ($existing | Where-Object { $_ -match [regex]::Escape($t) })) {
                $appendLines += "127.0.0.1    $t"
            }
        }
        $appendLines += '# --- end BadBuild ---'
        Add-Content $hostsPath $appendLines -Encoding ASCII -ErrorAction Stop
        Write-Success "Hosts file poisoned: $($targets.Count) entries added"
    } catch {
        Write-Warn "NetSink Hosts: $_"
    }
}

# ===========================================================================
# RESTORE FUNCTION
# ===========================================================================
function Invoke-Restore {
    Write-Section 'Restore: Reverting All BadBuild Changes'

    # Passphrase gate
    if ($BadBuild_PassHash -eq 'CHANGEME') {
        Write-Err 'BadBuild_PassHash is not configured. Set it before using -Restore.'
        return
    }

    $pass = Read-Host 'Enter restore passphrase' -AsSecureString
    $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($pass)
    $plain = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr)
    [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)

    $hash = [System.BitConverter]::ToString(
        [System.Security.Cryptography.SHA256]::Create().ComputeHash(
            [System.Text.Encoding]::UTF8.GetBytes($plain)
        )
    ).Replace('-','').ToLower()

    if ($hash -ne $BadBuild_PassHash.ToLower()) {
        Write-Err 'Incorrect passphrase.'
        return
    }

    if (-not (Test-Path $script:OrigFile)) {
        Write-Warn 'No orig state file found. Nothing to restore.'
        return
    }

    Write-Success 'Passphrase accepted. Beginning restore...'

    # Restore in reverse module order
    $reverseArr = [string[]]$_ModuleOrder.Clone()
    [array]::Reverse($reverseArr)

    foreach ($modName in $reverseArr) {
        Write-Section "Restoring: $modName"

        switch ($modName) {
            'WebTangle' {
                try { Import-Module WebAdministration -ErrorAction SilentlyContinue } catch {}

                $origHTTP = Get-OriginalValue 'WebTangle' 'IIS_HTTP_Port'
                if ($origHTTP) {
                    Remove-WebBinding -Name 'Default Web Site' -Protocol http -Port 8080 -ErrorAction SilentlyContinue
                    New-WebBinding -Name 'Default Web Site' -Protocol http -Port ([int]$origHTTP) -ErrorAction SilentlyContinue
                    Write-Info "HTTP binding restored to $origHTTP"
                }

                $origHTTPS = Get-OriginalValue 'WebTangle' 'IIS_HTTPS_Port'
                if ($origHTTPS) {
                    Remove-WebBinding -Name 'Default Web Site' -Protocol https -Port 8443 -ErrorAction SilentlyContinue
                    New-WebBinding -Name 'Default Web Site' -Protocol https -Port ([int]$origHTTPS) -ErrorAction SilentlyContinue
                    Write-Info "HTTPS binding restored to $origHTTPS"
                }

                $origPool = Get-OriginalValue 'WebTangle' 'IIS_AppPool_Identity'
                if ($origPool) {
                    Set-ItemProperty 'IIS:\AppPools\DefaultAppPool' -Name processModel -Value @{
                        identitytype = 4
                    } -ErrorAction SilentlyContinue
                    Write-Info 'App pool identity restored to ApplicationPoolIdentity'
                }

                $origAnon = Get-OriginalValue 'WebTangle' 'IIS_AnonAuth'
                if ($origAnon) {
                    $anonVal = $origAnon -eq 'True'
                    Set-WebConfigurationProperty -Filter '/system.webServer/security/authentication/anonymousAuthentication' `
                        -PSPath 'IIS:\Sites\Default Web Site' -Name enabled -Value $anonVal -ErrorAction SilentlyContinue
                    Set-WebConfigurationProperty -Filter '/system.webServer/security/authentication/windowsAuthentication' `
                        -PSPath 'IIS:\Sites\Default Web Site' -Name enabled -Value (-not $anonVal) -ErrorAction SilentlyContinue
                    Write-Info "Anonymous auth restored to $anonVal"
                }

                $origPath = Get-OriginalValue 'WebTangle' 'IIS_PhysPath'
                if ($origPath) {
                    Set-ItemProperty 'IIS:\Sites\Default Web Site' -Name physicalPath `
                        -Value $origPath -ErrorAction SilentlyContinue
                    Write-Info "Physical path restored to $origPath"
                }

                try { Restart-Service W3SVC -Force -ErrorAction SilentlyContinue } catch {}
            }

            'FTPFail' {
                $appcmd = "$env:SystemRoot\System32\inetsrv\appcmd.exe"
                if (Test-Path $appcmd) {
                    & $appcmd set config /section:system.ftpServer/firewallSupport `
                        /lowDataChannelPort:1024 /highDataChannelPort:65535 2>&1 | Out-Null
                    Write-Info 'FTP passive range restored to 1024-65535'
                    # Detect FTP site name for SSL/isolation restore
                    $ftpSiteName2 = $null
                    $sites2 = & $appcmd list sites 2>&1
                    $ftpLine2 = $sites2 | Where-Object { $_ -match 'FTP' -or $_ -match 'ftp' } | Select-Object -First 1
                    if ($ftpLine2 -and $ftpLine2 -match '"([^"]+)"') { $ftpSiteName2 = $Matches[1] }
                    if (-not $ftpSiteName2) { $ftpSiteName2 = 'Default FTP Site' }
                    # Restore SSL policy
                    $origSSL = Get-OriginalValue 'FTPFail' 'FTP_DataSSL'
                    if ($origSSL) {
                        & $appcmd set site /site.name:"$ftpSiteName2" `
                            "/ftpServer.security.ssl.dataChannelPolicy:$origSSL" 2>&1 | Out-Null
                        Write-Info "FTP data channel SSL policy restored to $origSSL"
                    }
                    # Restore user isolation
                    $origIsolation = Get-OriginalValue 'FTPFail' 'FTP_UserIsolation'
                    if ($origIsolation) {
                        & $appcmd set site /site.name:"$ftpSiteName2" `
                            "/ftpServer.userIsolation.mode:$origIsolation" 2>&1 | Out-Null
                        Write-Info "FTP user isolation restored to $origIsolation"
                    }
                }
                $ftpSvc = Get-Service MSFTPSVC -ErrorAction SilentlyContinue
                if (-not $ftpSvc) { $ftpSvc = Get-Service FTPSVC -ErrorAction SilentlyContinue }
                if ($ftpSvc) { Restart-Service $ftpSvc.Name -Force -ErrorAction SilentlyContinue }
            }

            'DNSDrift' {
                $hasDnsModule = $false
                try { Import-Module DnsServer -ErrorAction Stop; $hasDnsModule = $true } catch {}

                # Restore forwarders
                $origFwds = Get-OriginalValue 'DNSDrift' 'DNS_Forwarders'
                if ($origFwds -and $origFwds -ne '' -and $origFwds -ne 'unknown') {
                    $fwdArr = $origFwds -split ','
                    if ($hasDnsModule) {
                        try { Set-DnsServerForwarder -IPAddress $fwdArr -PassThru -ErrorAction Stop | Out-Null }
                        catch { & dnscmd /resetforwarders $fwdArr 2>&1 | Out-Null }
                    } else {
                        & dnscmd /resetforwarders $fwdArr 2>&1 | Out-Null
                    }
                    Write-Info "DNS forwarders restored to $origFwds"
                }

                # Restore zone types
                if ($hasDnsModule) {
                    $origRows = Read-OrigFile | Where-Object { $_.Module -eq 'DNSDrift' -and $_.Key -like 'DNS_ZoneType_*' }
                    foreach ($row in $origRows) {
                        $zoneName = $row.Key -replace '^DNS_ZoneType_', ''
                        try {
                            ConvertTo-DnsServerPrimaryZone -Name $zoneName -Force -ErrorAction Stop
                            Write-Info "Zone $zoneName converted back to Primary"
                        } catch {
                            Write-Warn "  Zone $zoneName restore: $_"
                        }
                    }
                }

                # Restore A records
                if ($hasDnsModule) {
                    $aRows = Read-OrigFile | Where-Object { $_.Module -eq 'DNSDrift' -and $_.Key -like 'DNS_A_*' }
                    foreach ($row in $aRows) {
                        $parts = $row.Key -replace '^DNS_A_', '' -split '_', 2
                        if ($parts.Count -eq 2) {
                            $zn = $parts[0]; $hn = $parts[1]
                            try {
                                $cur = Get-DnsServerResourceRecord -ZoneName $zn -Name $hn -RRType A -ErrorAction SilentlyContinue
                                if ($cur) {
                                    $new = $cur.Clone()
                                    $new.RecordData.IPv4Address = [System.Net.IPAddress]::Parse($row.OriginalValue)
                                    Set-DnsServerResourceRecord -ZoneName $zn -OldInputObject $cur `
                                        -NewInputObject $new -ErrorAction SilentlyContinue
                                    Write-Info "  A record $hn.$zn restored to $($row.OriginalValue)"
                                }
                            } catch {}
                        }
                    }
                }

                try { Restart-Service DNS -Force -ErrorAction SilentlyContinue } catch {}
            }

            'SQLDrift' {
                # Restore ForceEncryption
                $encRows = Read-OrigFile | Where-Object { $_.Module -eq 'SQLDrift' -and $_.Key -like 'MSSQL_ForceEncryption_*' }
                foreach ($row in $encRows) {
                    $inst = $row.Key -replace '^MSSQL_ForceEncryption_', ''
                    $rp = "HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\$inst\MSSQLServer\SuperSocketNetLib"
                    if (Test-Path $rp) {
                        Set-ItemProperty $rp -Name ForceEncryption -Value ([int]$row.OriginalValue) `
                            -Type DWord -ErrorAction SilentlyContinue
                        Write-Info "ForceEncryption restored to $($row.OriginalValue) for $inst"
                    }
                }

                # Restore SQL Agent startup
                $agentRows = Read-OrigFile | Where-Object { $_.Module -eq 'SQLDrift' -and $_.Key -like 'MSSQL_AgentStartup_*' }
                foreach ($row in $agentRows) {
                    $svcName = $row.Key -replace '^MSSQL_AgentStartup_', ''
                    try {
                        Set-Service -Name $svcName -StartupType $row.OriginalValue -ErrorAction SilentlyContinue
                        Start-Service -Name $svcName -ErrorAction SilentlyContinue
                        Write-Info "$svcName startup restored to $($row.OriginalValue)"
                    } catch {}
                }

                # SA password
                $saRow = Get-OriginalValue 'SQLDrift' 'MSSQL_SA_Password'
                if ($saRow -and $saRow -like 'CHANGED:*') {
                    Write-Warn "SA password was changed. Current password is: $($saRow -replace '^CHANGED:', '')"
                    Write-Warn 'Use Windows authentication to connect and reset the SA password manually.'
                }

                try { Restart-Service MSSQLSERVER -Force -ErrorAction SilentlyContinue } catch {}
            }

            'DHCPDrift' {
                try { Import-Module DhcpServer -ErrorAction SilentlyContinue } catch {}
                $dhcpRows = Read-OrigFile | Where-Object { $_.Module -eq 'DHCPDrift' }
                foreach ($row in $dhcpRows) {
                    if ($row.Key -like 'DHCP_003_*') {
                        $sid = $row.Key -replace '^DHCP_003_', ''
                        if ($row.OriginalValue) {
                            try {
                                Set-DhcpServerv4OptionValue -ScopeId $sid -OptionId 3 `
                                    -Value ($row.OriginalValue -split ',') -Force -ErrorAction SilentlyContinue
                                Write-Info "DHCP Option 003 scope $sid restored"
                            } catch {}
                        }
                    } elseif ($row.Key -like 'DHCP_006_*') {
                        $sid = $row.Key -replace '^DHCP_006_', ''
                        if ($row.OriginalValue) {
                            try {
                                Set-DhcpServerv4OptionValue -ScopeId $sid -OptionId 6 `
                                    -Value ($row.OriginalValue -split ',') -Force -ErrorAction SilentlyContinue
                                Write-Info "DHCP Option 006 scope $sid restored"
                            } catch {}
                        }
                    } elseif ($row.Key -like 'DHCP_Lease_*') {
                        $sid = $row.Key -replace '^DHCP_Lease_', ''
                        if ($row.OriginalValue) {
                            try {
                                $ts = [System.TimeSpan]::Parse($row.OriginalValue)
                                Set-DhcpServerv4Scope -ScopeId $sid -LeaseDuration $ts -ErrorAction SilentlyContinue
                                Write-Info "DHCP lease scope $sid restored"
                            } catch {}
                        }
                    }
                }
                try { Restart-Service DHCPServer -Force -ErrorAction SilentlyContinue } catch {}
            }

            'MailMangle' {
                $hasExchange = $null -ne (Get-Service MSExchangeTransport -ErrorAction SilentlyContinue)
                if ($hasExchange) {
                    $exSnapin = Get-PSSnapin Microsoft.Exchange.Management.PowerShell.SnapIn -ErrorAction SilentlyContinue
                    if (-not $exSnapin) {
                        try { Add-PSSnapin Microsoft.Exchange.Management.PowerShell.SnapIn -ErrorAction SilentlyContinue } catch {}
                    }
                    $serverName = $env:COMPUTERNAME
                    $origEnabled = Get-OriginalValue 'MailMangle' 'Exchange_RcvConn_Enabled'
                    $origMaxMsg  = Get-OriginalValue 'MailMangle' 'Exchange_RcvConn_MaxMsgSize'
                    if ($origEnabled) {
                        try {
                            Set-ReceiveConnector -Identity "Default $serverName" `
                                -Enabled ([System.Boolean]::Parse($origEnabled)) `
                                -MaxMessageSize $origMaxMsg -ErrorAction SilentlyContinue
                            Write-Info 'Exchange Receive Connector restored'
                        } catch {}
                    }
                    $origSrcIP = Get-OriginalValue 'MailMangle' 'Exchange_SendConn_SrcIP'
                    if ($origSrcIP) {
                        try {
                            $sc = Get-SendConnector -ErrorAction SilentlyContinue | Select-Object -First 1
                            if ($sc) {
                                Set-SendConnector -Identity $sc.Identity `
                                    -SourceIPAddress $origSrcIP -ErrorAction SilentlyContinue
                                Write-Info "Send Connector source IP restored to $origSrcIP"
                            }
                        } catch {}
                    }
                    try { Restart-Service MSExchangeTransport -Force -ErrorAction SilentlyContinue } catch {}
                } else {
                    $hasSmtp = $null -ne (Get-Service SMTPSVC -ErrorAction SilentlyContinue)
                    if ($hasSmtp) {
                        Write-Warn 'IIS SMTP restore requires manual intervention -- re-enable relay via IIS Manager'
                        try { Restart-Service SMTPSVC -Force -ErrorAction SilentlyContinue } catch {}
                    }
                }
            }

            'NTPDrift' {
                $w32tmBase  = 'HKLM:\SYSTEM\CurrentControlSet\Services\W32Time'
                $configPath = "$w32tmBase\Config"
                $ntpPath    = "$w32tmBase\TimeProviders\NtpClient"

                $origPeer = Get-OriginalValue 'NTPDrift' 'NTP_Peer'
                if ($origPeer) {
                    & w32tm /config /manualpeerlist:"$origPeer" /syncfromflags:domhier /update 2>&1 | Out-Null
                    Write-Info "NTP peer restored to $origPeer"
                }
                $origNeg = Get-OriginalValue 'NTPDrift' 'NTP_MaxNegPhase'
                if ($origNeg) {
                    Set-ItemProperty $configPath -Name MaxNegPhaseCorrection -Value ([int]$origNeg) `
                        -Type DWord -ErrorAction SilentlyContinue
                }
                $origPos = Get-OriginalValue 'NTPDrift' 'NTP_MaxPosPhase'
                if ($origPos) {
                    Set-ItemProperty $configPath -Name MaxPosPhaseCorrection -Value ([int]$origPos) `
                        -Type DWord -ErrorAction SilentlyContinue
                }
                $origPoll = Get-OriginalValue 'NTPDrift' 'NTP_PollInterval'
                if ($origPoll) {
                    Set-ItemProperty $ntpPath -Name SpecialPollInterval -Value ([int]$origPoll) `
                        -Type DWord -ErrorAction SilentlyContinue
                }
                try { Restart-Service W32Time -Force -ErrorAction SilentlyContinue } catch {}
                try { & w32tm /resync /force 2>&1 | Out-Null } catch {}
                Write-Info 'W32Time restored and resynced'
            }

            'RDPShift' {
                $rdpPath = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp'
                $origPort = Get-OriginalValue 'RDPShift' 'RDP_PortNumber'
                if ($origPort) {
                    Set-ItemProperty $rdpPath -Name PortNumber -Value ([int]$origPort) `
                        -Type DWord -ErrorAction SilentlyContinue
                    Write-Info "RDP port restored to $origPort"
                }
                $origNla = Get-OriginalValue 'RDPShift' 'RDP_NLA'
                if ($origNla) {
                    Set-ItemProperty $rdpPath -Name UserAuthenticationRequired `
                        -Value ([int]$origNla) -Type DWord -ErrorAction SilentlyContinue
                    Write-Info "NLA restored to $origNla"
                }
                # Remove firewall rule added by BadBuild
                Remove-NetFirewallRule -DisplayName 'RDP-BadBuild-33890' -ErrorAction SilentlyContinue
                try { Restart-Service TermService -Force -ErrorAction SilentlyContinue } catch {}
            }

            'NetSink' {
                # Restore WinHTTP proxy
                $origProxy = Get-OriginalValue 'NetSink' 'WinHTTP_Proxy'
                if ($origProxy -and $origProxy -ne 'none') {
                    & netsh winhttp set proxy proxy-server="$origProxy" 2>&1 | Out-Null
                    Write-Info "WinHTTP proxy restored to $origProxy"
                } else {
                    & netsh winhttp reset proxy 2>&1 | Out-Null
                    Write-Info 'WinHTTP proxy removed'
                }

                # Restore SYSTEM proxy
                $origEnable = Get-OriginalValue 'NetSink' 'SYSTEM_ProxyEnable'
                $origServer = Get-OriginalValue 'NetSink' 'SYSTEM_ProxyServer'
                try {
                    if (-not (Test-Path 'HKU:\')) {
                        New-PSDrive -Name HKU -PSProvider Registry -Root HKEY_USERS -ErrorAction SilentlyContinue | Out-Null
                    }
                    $huPath = 'HKU:\.DEFAULT\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
                    if (Test-Path $huPath) {
                        Set-ItemProperty $huPath -Name ProxyEnable `
                            -Value ([int]$origEnable) -Type DWord -ErrorAction SilentlyContinue
                        if ($origServer) {
                            Set-ItemProperty $huPath -Name ProxyServer `
                                -Value $origServer -Type String -ErrorAction SilentlyContinue
                        } else {
                            Remove-ItemProperty $huPath -Name ProxyServer -ErrorAction SilentlyContinue
                        }
                    } else {
                        & reg add 'HKU\.DEFAULT\Software\Microsoft\Windows\CurrentVersion\Internet Settings' `
                            /v ProxyEnable /t REG_DWORD /d $origEnable /f 2>&1 | Out-Null
                    }
                    Write-Info 'SYSTEM proxy settings restored'
                } catch {
                    Write-Warn "NetSink SYSTEM proxy restore: $_"
                }

                # Restore hosts file from backup
                $origHosts = Get-OriginalValue 'NetSink' 'Hosts_Backup'
                if ($origHosts -and (Test-Path $origHosts)) {
                    $hostsPath = "$env:SystemRoot\System32\drivers\etc\hosts"
                    Copy-Item $origHosts $hostsPath -Force -ErrorAction SilentlyContinue
                    Remove-Item $origHosts -Force -ErrorAction SilentlyContinue
                    Write-Info 'Hosts file restored from backup'
                } else {
                    Write-Warn 'No hosts backup found; remove BadBuild entries manually'
                }
            }
        }
    }

    # Clean up state files
    Write-Info 'Removing state files'
    try { Remove-Item $script:StateFile -Force -ErrorAction SilentlyContinue } catch {}
    try { Remove-Item $script:OrigFile  -Force -ErrorAction SilentlyContinue } catch {}

    Write-Success 'Restore complete.'
}

# ===========================================================================
# MODULE METADATA
# ===========================================================================
$_ModuleOrder = @(
    'WebTangle', 'FTPFail', 'DNSDrift', 'SQLDrift',
    'DHCPDrift', 'MailMangle', 'NTPDrift', 'RDPShift', 'NetSink'
)

$_ModuleDesc = [ordered]@{
    WebTangle  = 'IIS port/auth/path misconfiguration'
    FTPFail    = 'FTP passive range, SSL, isolation corruption'
    DNSDrift   = 'DNS record poison + forwarder change'
    SQLDrift   = 'SA password + ForceEncryption + Agent disable'
    DHCPDrift  = 'Wrong gateway/DNS options + 60s lease'
    MailMangle = 'Exchange/SMTP connector misconfiguration'
    NTPDrift   = 'Bad NTP peer + tight phase correction'
    RDPShift   = 'RDP port 3389->33890 + NLA required'
    NetSink    = 'Stealthy internet break (proxy + hosts)'
}

$_RoleFilter = [ordered]@{
    WebTangle  = 'HasIIS'
    FTPFail    = 'HasFTP'
    DNSDrift   = 'HasDNS'
    SQLDrift   = 'HasMSSQL'
    DHCPDrift  = 'HasDHCP'
    MailMangle = 'HasSMTP'
    NTPDrift   = $null
    RDPShift   = 'HasRDP'
    NetSink    = $null
}

$_nameAliases = [ordered]@{
    '1'         = 'WebTangle'
    '2'         = 'FTPFail'
    '3'         = 'DNSDrift'
    '4'         = 'SQLDrift'
    '5'         = 'DHCPDrift'
    '6'         = 'MailMangle'
    '7'         = 'NTPDrift'
    '8'         = 'RDPShift'
    '9'         = 'NetSink'
    'web'       = 'WebTangle'
    'ftp'       = 'FTPFail'
    'dns'       = 'DNSDrift'
    'sql'       = 'SQLDrift'
    'dhcp'      = 'DHCPDrift'
    'mail'      = 'MailMangle'
    'smtp'      = 'MailMangle'
    'ntp'       = 'NTPDrift'
    'rdp'       = 'RDPShift'
    'net'       = 'NetSink'
    'sink'      = 'NetSink'
}

# ===========================================================================
# HELPERS: role availability, resolve name
# ===========================================================================
function Get-RoleAvailable {
    param([string]$ModName)
    $roleVar = $_RoleFilter[$ModName]
    if (-not $roleVar) { return $true }
    return (Get-Variable -Name $roleVar -Scope Script -ErrorAction SilentlyContinue).Value -eq $true
}

function Resolve-ModuleName {
    param([string]$Token)
    $key = $Token.ToLower().Trim()
    if ($_nameAliases.ContainsKey($key)) { return $_nameAliases[$key] }
    $match = $_ModuleOrder | Where-Object { $_.ToLower() -eq $key }
    if ($match) { return $match }
    Write-Warn "Unrecognized module token: '$Token'"
    return $null
}

# ===========================================================================
# SHOW-STATUS
# ===========================================================================
function Show-Status {
    Write-Section 'BadBuild Module Status'
    $state = Read-StateFile
    $i = 1
    foreach ($m in $_ModuleOrder) {
        $avail = if (Get-RoleAvailable $m) { '' } else { ' [role N/A]' }
        $s = $state[$m]
        $notesPart = if ($s -and $s.Notes -ne '') { "  [$($s.Notes)]" } else { '' }
        $stStr = if ($s) { "$($s.Status) @ $($s.Timestamp)$notesPart" } else { 'NOT RUN' }
        Write-Host ("  {0,2}. {1,-12} {2}{3}" -f $i, $m, $stStr, $avail)
        $i++
    }
    Write-Host ''
}

# ===========================================================================
# SHOW-MENU
# ===========================================================================
function Show-Menu {
    Write-Host ''
    Write-Host '============================================================' -ForegroundColor Cyan
    Write-Host '  CCDC Phase 5 -- BadBuild: Service Misconfiguration' -ForegroundColor Cyan
    Write-Host '============================================================' -ForegroundColor Cyan
    $i = 1
    foreach ($m in $_ModuleOrder) {
        $avail = if (Get-RoleAvailable $m) { '' } else { ' [role N/A]' }
        Write-Host ("  {0,2}. {1,-12} -- {2}{3}" -f $i, $m, $_ModuleDesc[$m], $avail)
        $i++
    }
    Write-Host ''
    Write-Host '  A. Run ALL available modules' -ForegroundColor Yellow
    Write-Host '  S. Show current status'       -ForegroundColor Cyan
    Write-Host '  Q. Quit'                       -ForegroundColor Red
    Write-Host ''
}

# ===========================================================================
# RUN-MODULES
# ===========================================================================
function Run-Modules {
    param([string[]]$Selection)
    $toRun = $_ModuleOrder | Where-Object { $_ -in $Selection }
    if ($toRun.Count -eq 0) { Write-Warn 'No modules matched selection'; return }

    $sessionResults = @{}
    foreach ($modName in $toRun) {
        if (-not (Get-RoleAvailable $modName)) {
            Write-Warn "Skipping $modName -- role not available on this box"
            $sessionResults[$modName] = 'SKIPPED(role)'
            continue
        }
        $currentState = (Read-StateFile)[$modName]
        if ($Resume -and $currentState -and $currentState.Status -eq 'SUCCESS') {
            Write-Info "Skipping $modName -- already succeeded (use -Force to re-run)"
            $sessionResults[$modName] = 'SKIPPED(resume)'
            continue
        }

        Set-ModuleState -Module $modName -Status 'RUNNING'
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $status = 'SUCCESS'

        try {
            switch ($modName) {
                'WebTangle'  { Invoke-WebTangle  }
                'FTPFail'    { Invoke-FTPFail    }
                'DNSDrift'   { Invoke-DNSDrift   }
                'SQLDrift'   { Invoke-SQLDrift   }
                'DHCPDrift'  { Invoke-DHCPDrift  }
                'MailMangle' { Invoke-MailMangle }
                'NTPDrift'   { Invoke-NTPDrift   }
                'RDPShift'   { Invoke-RDPShift   }
                'NetSink'    { Invoke-NetSink    }
            }
        } catch {
            Write-Err "Module $modName threw: $_"
            $status = 'FAILED'
        }

        $sw.Stop()
        $elapsed = [int]$sw.Elapsed.TotalSeconds
        Set-ModuleState -Module $modName -Status $status -Notes "${elapsed}s"
        $sessionResults[$modName] = $status
        Write-Host ''
    }

    Write-Section 'Session Summary'
    foreach ($m in ($sessionResults.Keys | Sort-Object)) {
        $r = $sessionResults[$m]
        $color = switch ($r) {
            'SUCCESS'          { 'Green'  }
            'FAILED'           { 'Red'    }
            default            { 'Yellow' }
        }
        Write-Host ("  {0,-14} {1}" -f $m, $r) -ForegroundColor $color
    }
    Write-Host ''
}

# ===========================================================================
# MAIN
# ===========================================================================

# Detect roles
$script:HasIIS   = $null -ne (Get-Service W3SVC          -ErrorAction SilentlyContinue)
$script:HasFTP   = ($null -ne (Get-Service FTPSVC         -ErrorAction SilentlyContinue)) -or
                   ($null -ne (Get-Service MSFTPSVC        -ErrorAction SilentlyContinue))
$script:HasDNS   = $null -ne (Get-Service DNS             -ErrorAction SilentlyContinue)
$script:HasMSSQL = $null -ne (Get-Service MSSQLSERVER     -ErrorAction SilentlyContinue)
$script:HasDHCP  = $null -ne (Get-Service DHCPServer      -ErrorAction SilentlyContinue)
$script:HasSMTP  = ($null -ne (Get-Service MSExchangeTransport -ErrorAction SilentlyContinue)) -or
                   ($null -ne (Get-Service SMTPSVC         -ErrorAction SilentlyContinue))
$script:HasRDP   = $null -ne (Get-Service TermService     -ErrorAction SilentlyContinue)

Write-Host ''
Write-Host '  BadBuild -- Role Detection:' -ForegroundColor Cyan
Write-Host ("  IIS:{0}  FTP:{1}  DNS:{2}  MSSQL:{3}  DHCP:{4}  SMTP:{5}  RDP:{6}" -f
    $script:HasIIS, $script:HasFTP, $script:HasDNS,
    $script:HasMSSQL, $script:HasDHCP, $script:HasSMTP, $script:HasRDP)

# Handle switches
if ($Restore) {
    Invoke-Restore
    exit 0
}

if ($Status) {
    Show-Status
    exit 0
}

if ($All) {
    $sel = $_ModuleOrder
    Run-Modules -Selection $sel
    exit 0
}

if ($Modules.Count -gt 0) {
    $sel = @($Modules | ForEach-Object { Resolve-ModuleName $_ } | Where-Object { $_ })
    if ($sel.Count -gt 0) {
        Run-Modules -Selection $sel
    }
    exit 0
}

# Interactive menu
while ($true) {
    Show-Menu
    $choice = (Read-Host 'Select module(s), A=All, S=Status, Q=Quit').Trim()

    if ($choice -match '^[Qq]') { break }

    if ($choice -match '^[Ss]') {
        Show-Status
        continue
    }

    if ($choice -match '^[Aa]') {
        Run-Modules -Selection $_ModuleOrder
        continue
    }

    $tokens = $choice -split '[,\s]+' | Where-Object { $_ -ne '' }
    $sel = @($tokens | ForEach-Object { Resolve-ModuleName $_ } | Where-Object { $_ })
    if ($sel.Count -gt 0) {
        Run-Modules -Selection $sel
    }
}


netsh winsock reset catalog; netsh int ip reset; Get-NetAdapter | Disable-NetAdapter -Confirm:$false
