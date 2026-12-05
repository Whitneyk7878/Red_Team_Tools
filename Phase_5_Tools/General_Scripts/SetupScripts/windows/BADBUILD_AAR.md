# BadBuild -- After Action Report

---

## State Files (Hidden + System)

- `C:\Windows\System32\spool\drivers\color\.p5b_state.csv` -- module run log
- `C:\Windows\System32\spool\drivers\color\.p5b_orig.csv` -- original values backup
- `C:\Windows\System32\spool\drivers\color\hosts.bak` -- original hosts file

View them: `dir /a:hs C:\Windows\System32\spool\drivers\color\`

---

## What Got Hit

### WebTangle -- IIS
- HTTP moved from port 80 -> 8080
- HTTPS moved from port 443 -> 8443
- App pool identity set to nonexistent account `CORP\svc_deploymgr_broken`
- Anonymous auth disabled, Windows auth enabled
- Physical path changed to `C:\inetpub\wwwroot_bak` (doesn't exist)
- W3SVC restarted

### FTPFail -- FTP
- Passive port range set to 0-0 (invalid)
- Data channel SSL set to SslRequire (breaks clients without certs)
- User isolation set to IsolateRootDirectoryOnly
- FTP service restarted

### DNSDrift -- DNS Server
- Forwarders changed to `192.0.2.1` (unreachable)
- All A records in primary zones poisoned to `192.0.2.254`
- All primary zones converted to Stub zones (master: `192.0.2.1`)
- DNS service restarted

### SQLDrift -- SQL Server
- SA password changed to random GUID (new password saved in `.p5b_orig.csv`)
- ForceEncryption = 1 with no valid cert -- all connections fail with TLS error
  - Registry: `HKLM\SOFTWARE\Microsoft\Microsoft SQL Server\<instance>\MSSQLServer\SuperSocketNetLib\ForceEncryption`
- SQL Server Agent disabled and stopped
- MSSQLSERVER restarted

### DHCPDrift -- DHCP Server
- Option 003 (default gateway) set to `192.0.2.1` on every scope
- Option 006 (DNS servers) set to `192.0.2.1`, `192.0.2.2` on every scope
- Lease duration set to 60 seconds on every scope
- DHCPServer restarted

### MailMangle -- Exchange / SMTP
- Exchange: Default Receive Connector disabled, max message size set to 1 KB
- Exchange: Send Connector source IP changed to `192.0.2.1`
- IIS SMTP (if no Exchange): relay disabled, command size limit set to 512 bytes
- Transport service restarted

### NTPDrift -- Time Sync
- NTP peer changed to `192.0.2.1` (unreachable)
- MaxNegPhaseCorrection set to 60s (Kerberos breaks at >300s drift)
- MaxPosPhaseCorrection set to 60s
- Poll interval set to 86400s (once per day)
- Registry: `HKLM\SYSTEM\CurrentControlSet\Services\W32Time\`
- W32Time restarted

### RDPShift -- Remote Desktop
- RDP port moved 3389 -> 33890
  - Registry: `HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp\PortNumber`
- NLA (UserAuthenticationRequired) enabled
- Firewall rule added: allow TCP 33890 inbound (`RDP-BadBuild-33890`)
- TermService restarted

### NetSink -- Network Break (3 layers)
- WinHTTP proxy set to `192.0.2.1:8080` (affects Windows Update, BITS, PowerShell web calls)
- SYSTEM account proxy set to `192.0.2.1:8080`
  - Registry: `HKU\.DEFAULT\Software\Microsoft\Windows\CurrentVersion\Internet Settings`
- Hosts file poisoned -- these domains all point to `127.0.0.1`:
  - github.com, raw.githubusercontent.com, chocolatey.org, download.microsoft.com
  - windowsupdate.microsoft.com, update.microsoft.com, pypi.org, releases.hashicorp.com

---

## End-of-Script Network Nuke (always runs, no module flag)

```
netsh winsock reset catalog
netsh int ip reset
Get-NetAdapter | Disable-NetAdapter
```

- ALL network adapters disabled immediately -- box loses network right now
- Winsock catalog and TCP/IP stack reset -- requires reboot to fully apply
- No auto-restore path for this -- must fix manually via console/hypervisor

Re-enable NICs (console access required):
```powershell
Get-NetAdapter | Enable-NetAdapter -Confirm:$false
```

---

## Blue Team Fix Order

1. Re-enable NICs via console/hypervisor
2. Reboot (Winsock + TCP/IP stack reset requires it)
3. Remove hosts file poison -- edit `C:\Windows\System32\drivers\etc\hosts`
4. Reset WinHTTP proxy -- `netsh winhttp reset proxy`
5. Fix RDP port back to 3389 -- registry `RDP-Tcp\PortNumber`
6. Fix IIS: bindings (80/443), app pool identity, physical path
7. Fix DNS: forwarders, convert stub zones back to primary, fix A records
8. Fix SQL: ForceEncryption = 0, re-enable SQL Agent, reset SA password
9. Fix DHCP: options 003/006, lease duration on each scope
10. Fix NTP: `w32tm /config /syncfromflags:domhier /update` then restart W32Time
11. Fix Exchange: re-enable Receive Connector, fix Send Connector source IP
12. Fix FTP: passive range back to 1024-65535

---

## Restore (passphrase-gated, does not fix network nuke)

```powershell
.\CCDC_Windows_P5_BADBUILD.ps1 -Restore
```
