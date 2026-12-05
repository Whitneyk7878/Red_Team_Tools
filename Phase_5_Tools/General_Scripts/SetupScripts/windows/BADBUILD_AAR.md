# CCDC Phase 5 -- BadBuild After Action Report

**Script:** `CCDC_Windows_P5_BADBUILD.ps1`  
**Purpose:** Service misconfiguration emulator -- keeps services running but breaks them so scoring checks fail. Blue team must find and fix config drift, not restore stopped services.

---

## State Files (Hidden + System attributes)

| File | Path |
|------|------|
| Module run status | `C:\Windows\System32\spool\drivers\color\.p5b_state.csv` |
| Original values backup | `C:\Windows\System32\spool\drivers\color\.p5b_orig.csv` |
| Hosts file backup | `C:\Windows\System32\spool\drivers\color\hosts.bak` |

Both CSV files are created with `Hidden` + `System` attributes. To view them:
```
dir /a:hs C:\Windows\System32\spool\drivers\color\
```

---

## Module 1 -- WebTangle (IIS)

**Role gate:** Runs only if `W3SVC` service exists.

| What Changed | From | To | Location |
|---|---|---|---|
| HTTP binding port | 80 | 8080 | IIS: Default Web Site bindings |
| HTTPS binding port | 443 | 8443 | IIS: Default Web Site bindings |
| DefaultAppPool identity | ApplicationPoolIdentity | `CORP\svc_deploymgr_broken` (nonexistent account) | IIS: AppPools\DefaultAppPool processModel |
| Anonymous authentication | Enabled | **Disabled** | IIS: Default Web Site /system.webServer/security/authentication |
| Windows authentication | Disabled | **Enabled** | IIS: Default Web Site /system.webServer/security/authentication |
| Physical path | `C:\inetpub\wwwroot` (original) | `C:\inetpub\wwwroot_bak` (nonexistent) | IIS: Default Web Site physicalPath |

**Service restarted:** `W3SVC`

**Net effect on scoring:** HTTP/HTTPS checks fail (wrong ports), app pool crashes (missing account), web content 404s (wrong path).

---

## Module 2 -- FTPFail (IIS FTP)

**Role gate:** Runs only if `FTPSVC` or `MSFTPSVC` service exists.

| What Changed | From | To | Location |
|---|---|---|---|
| Passive port range | 1024-65535 | 0-0 (invalid) | IIS: system.ftpServer/firewallSupport lowDataChannelPort/highDataChannelPort |
| Data channel SSL | SslAllow | SslRequire | IIS: FTP site ftpServer.security.ssl.dataChannelPolicy |
| User isolation | None | IsolateRootDirectoryOnly | IIS: FTP site ftpServer.userIsolation.mode |

**Service restarted:** `MSFTPSVC` or `FTPSVC`

**Net effect on scoring:** Passive FTP transfers fail (port range 0-0), clients without valid SSL certs get rejected on data channel, user home directory resolution breaks.

---

## Module 3 -- DNSDrift (DNS Server)

**Role gate:** Runs only if `DNS` service exists (domain controller / DNS server).

| What Changed | From | To | Location |
|---|---|---|---|
| DNS forwarders | Original IPs | `192.0.2.1` (unreachable, TEST-NET-1) | DNS Server forwarder config |
| A records (all primary zones) | Real IPs | `192.0.2.254` (unreachable) | DNS zones -- all non-loopback, non-local A records |
| Primary zone types | Primary | Stub (master: `192.0.2.1`) | DNS zones -- all non-arpa primary zones |

**Service restarted:** `DNS`

**Net effect on scoring:** External DNS resolution fails (bad forwarder), internal name resolution returns dead IPs, zones converted to stub so no authoritative answers -- every DNS-dependent service scoring check will fail cascading.

---

## Module 4 -- SQLDrift (SQL Server)

**Role gate:** Runs only if `MSSQLSERVER` service exists.

| What Changed | From | To | Location |
|---|---|---|---|
| SA password | (original) | Random GUID (saved to `.p5b_orig.csv`) | SQL Server: `ALTER LOGIN [sa]` |
| ForceEncryption | 0 | 1 (no valid cert installed) | Registry: `HKLM\SOFTWARE\Microsoft\Microsoft SQL Server\<instance>\MSSQLServer\SuperSocketNetLib\ForceEncryption` |
| SQL Server Agent startup | Automatic/Manual | **Disabled** | Windows Service: `SQLSERVERAGENT` / `SQLAgent$MSSQLSERVER` |

**Service restarted:** `MSSQLSERVER`

**Net effect on scoring:** SA login fails (changed password), all client connections fail with TLS errors (ForceEncryption=1 but no cert), scheduled SQL jobs stop running (Agent disabled).

> **SA password recovery:** The new random password is stored in `.p5b_orig.csv` under key `MSSQL_SA_Password`. Connect via Windows Auth to reset it manually.

---

## Module 5 -- DHCPDrift (DHCP Server)

**Role gate:** Runs only if `DHCPServer` service exists.

Applied to **every IPv4 scope** found on the server:

| What Changed | From | To | Location |
|---|---|---|---|
| Option 003 (Default Gateway) | Real gateway IP | `192.0.2.1` (unreachable) | DHCP: each scope option value |
| Option 006 (DNS Servers) | Real DNS IPs | `192.0.2.1`, `192.0.2.2` (unreachable) | DHCP: each scope option value |
| Lease duration | Original (usually 8h) | **60 seconds** | DHCP: each scope LeaseDuration |

**Service restarted:** `DHCPServer`

**Net effect on scoring:** New DHCP clients get dead gateway + dead DNS. 60-second leases cause clients to constantly renew and re-receive bad options. Any scoring check for clients obtaining valid DHCP leases will fail.

---

## Module 6 -- MailMangle (Exchange / IIS SMTP)

**Role gate:** Runs only if `MSExchangeTransport` or `SMTPSVC` service exists.

### If Exchange is present:

| What Changed | From | To | Location |
|---|---|---|---|
| Default Receive Connector | Enabled | **Disabled** | Exchange: `Default <COMPUTERNAME>` receive connector |
| Default Receive Connector max message size | Original | 1 KB | Exchange: same connector |
| Send Connector source IP | Real server IP | `192.0.2.1` (unreachable) | Exchange: first send connector SourceIPAddress |

**Service restarted:** `MSExchangeTransport`

### If IIS SMTP is present (no Exchange):

| What Changed | From | To | Location |
|---|---|---|---|
| Relay settings | (original) | Relay disabled, empty relay list | IIS SMTP virtual server via ADSI |
| Inbound command size limit | (original) | 512 bytes | IIS SMTP virtual server SmtpInboundCommandSizeLimit |

**Net effect on scoring:** Inbound mail rejected (connector disabled / relay off), outbound mail fails (wrong source IP blocks delivery), oversized commands rejected.

---

## Module 7 -- NTPDrift (Time Sync)

**Role gate:** Runs on any Windows box (no role restriction).

| What Changed | From | To | Location |
|---|---|---|---|
| NTP peer server | (original, e.g. `time.windows.com`) | `192.0.2.1` (unreachable) | Registry: `HKLM\SYSTEM\CurrentControlSet\Services\W32Time\TimeProviders\NtpClient\NtpServer` |
| MaxNegPhaseCorrection | 54000 (15 hours) | **60 seconds** | Registry: `HKLM\SYSTEM\CurrentControlSet\Services\W32Time\Config\MaxNegPhaseCorrection` |
| MaxPosPhaseCorrection | 54000 (15 hours) | **60 seconds** | Registry: `HKLM\SYSTEM\CurrentControlSet\Services\W32Time\Config\MaxPosPhaseCorrection` |
| Poll interval | 3600 seconds (1 hour) | **86400 seconds (1 day)** | Registry: `HKLM\SYSTEM\CurrentControlSet\Services\W32Time\TimeProviders\NtpClient\SpecialPollInterval` |

**Service restarted:** `W32Time`

**Net effect on scoring:** Clock drifts without correction (bad NTP peer). Once drift exceeds 5 minutes (300s), Kerberos authentication fails domain-wide. The 60s phase correction limit means W32Time refuses to correct large skew even if a good peer is briefly reachable. 1-day poll interval means the problem self-heals very slowly.

---

## Module 8 -- RDPShift (Remote Desktop)

**Role gate:** Runs only if `TermService` exists (always true on Windows Server).

| What Changed | From | To | Location |
|---|---|---|---|
| RDP port | 3389 | **33890** | Registry: `HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp\PortNumber` |
| NLA requirement | 0 (off) | **1 (required)** | Registry: `HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp\UserAuthenticationRequired` |
| fDenyTSConnections | (untouched) | 0 (TS left enabled -- NLA gates it) | Registry: `HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server\fDenyTSConnections` |
| Firewall rule added | -- | Allow TCP 33890 inbound (`RDP-BadBuild-33890`) | Windows Firewall |

**Service restarted:** `TermService`

**Net effect on scoring:** Standard RDP checks to port 3389 fail -- service is running but on a different port. NLA requirement may break older clients or checks that don't support CredSSP.

---

## Module 9 -- NetSink (Stealthy Internet Break)

**Role gate:** Runs on any Windows box (no role restriction). Three independent layers.

### Layer 1 -- WinHTTP System Proxy

| What Changed | From | To | Location |
|---|---|---|---|
| WinHTTP proxy | (direct / none) | `http://192.0.2.1:8080` | `netsh winhttp set proxy` -- system-wide WinHTTP stack |

**Affects:** Windows Update, BITS transfers, PowerShell `Invoke-WebRequest`, any app using WinHTTP natively.

### Layer 2 -- SYSTEM Account Proxy

| What Changed | From | To | Location |
|---|---|---|---|
| ProxyEnable | 0 | 1 | Registry: `HKU\.DEFAULT\Software\Microsoft\Windows\CurrentVersion\Internet Settings\ProxyEnable` |
| ProxyServer | (none) | `192.0.2.1:8080` | Registry: `HKU\.DEFAULT\Software\Microsoft\Windows\CurrentVersion\Internet Settings\ProxyServer` |

**Affects:** Services running as SYSTEM that use WinINET (many Windows services, some scoring check agents).

### Layer 3 -- Hosts File Poisoning

**File:** `C:\Windows\System32\drivers\etc\hosts`  
**Backup saved to:** `C:\Windows\System32\spool\drivers\color\hosts.bak`

Entries appended (each `127.0.0.1 <hostname>`):

```
# --- BadBuild proxy hardening (auto-generated) ---
127.0.0.1    github.com
127.0.0.1    raw.githubusercontent.com
127.0.0.1    chocolatey.org
127.0.0.1    community.chocolatey.org
127.0.0.1    download.microsoft.com
127.0.0.1    windowsupdate.microsoft.com
127.0.0.1    update.microsoft.com
127.0.0.1    catalog.update.microsoft.com
127.0.0.1    pypi.org
127.0.0.1    releases.hashicorp.com
# --- end BadBuild ---
```

**Net effect on scoring:** Breaks Windows Update, blocks common blue team tool download sources (Chocolatey, GitHub, HashiCorp, PyPI), kills automated patch checks.

---

## End-of-Script Network Nuke (Always Runs)

The last line of the script **always executes** regardless of module selection:

```powershell
netsh winsock reset catalog; netsh int ip reset; Get-NetAdapter | Disable-NetAdapter -Confirm:$false
```

| Action | Effect |
|--------|--------|
| `netsh winsock reset catalog` | Resets the Winsock catalog -- requires reboot to take full effect; breaks socket-dependent services until reboot |
| `netsh int ip reset` | Resets the TCP/IP stack to defaults -- clears IP config, routes, interface settings; requires reboot |
| `Get-NetAdapter \| Disable-NetAdapter` | **Disables ALL network adapters immediately** -- machine loses network connectivity right now |

> **This is the hardest hit.** Even if blue team fixes every module above, all NICs are disabled and the TCP/IP stack is trashed. The box needs at minimum NIC re-enabling (via console/IPMI/hypervisor) and a reboot before any service check can pass.

**Re-enable NICs (requires console access or hypervisor):**
```powershell
Get-NetAdapter | Enable-NetAdapter -Confirm:$false
```

---

## Restore Procedure

The script has a built-in `-Restore` switch that reverses all module changes using the `.p5b_orig.csv` backup. It is **passphrase-gated** (SHA256 of your passphrase must match `$BadBuild_PassHash` in the script).

```powershell
.\CCDC_Windows_P5_BADBUILD.ps1 -Restore
```

> **Note:** The network nuke at the end of the script has no restore path -- Winsock/TCP stack reset and NIC disable must be fixed manually via console access.

---

## Quick Blue Team Checklist

| Priority | Item | How to Find |
|----------|------|-------------|
| 1 | Re-enable NICs | `Get-NetAdapter \| Enable-NetAdapter` (console) |
| 2 | Reboot (Winsock/TCP stack reset) | Required for `netsh winsock reset` and `netsh int ip reset` |
| 3 | Remove hosts file poison | Edit `C:\Windows\System32\drivers\etc\hosts`, remove BadBuild block |
| 4 | Reset WinHTTP proxy | `netsh winhttp reset proxy` |
| 5 | Fix RDP port back to 3389 | Registry: `HKLM\...\WinStations\RDP-Tcp\PortNumber = 3389` |
| 6 | Fix IIS bindings (80/443) | IIS Manager: Default Web Site bindings |
| 7 | Fix IIS app pool identity | IIS Manager: DefaultAppPool -> ApplicationPoolIdentity |
| 8 | Fix IIS physical path | IIS Manager: Default Web Site -> Basic Settings |
| 9 | Fix DNS forwarders | DNS Manager: Forwarders tab |
| 10 | Restore DNS zones from Primary (were converted to Stub) | DNS Manager: zone properties |
| 11 | Fix SQL ForceEncryption = 0 | Registry: `HKLM\...\SuperSocketNetLib\ForceEncryption = 0`, restart MSSQLSERVER |
| 12 | Re-enable SQL Server Agent | `Set-Service SQLSERVERAGENT -StartupType Automatic; Start-Service SQLSERVERAGENT` |
| 13 | Fix SA password | Windows Auth to SQL, reset SA |
| 14 | Fix DHCP options (003/006) + lease duration | DHCP Manager: scope options |
| 15 | Fix NTP peer | `w32tm /config /syncfromflags:domhier /update; Restart-Service W32Time` |
| 16 | Re-enable Exchange Receive Connector | EMS: `Set-ReceiveConnector "Default <server>" -Enabled $true` |
| 17 | Fix FTP passive range | IIS: system.ftpServer/firewallSupport, restore 1024-65535 |
