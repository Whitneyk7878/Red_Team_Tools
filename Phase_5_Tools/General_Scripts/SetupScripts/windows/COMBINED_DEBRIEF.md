# P5 COMBINED -- Debrief

---

## AD-DNS Box

### GhostThread
- Plants `msfwevt.dll` in `System32\wbem\` and sets `COR_PROFILER` / `DOTNET_STARTUP_HOOKS` env vars system-wide
- **What it does:** Every .NET process that starts loads our DLL and fires a reverse shell
- **Impact:** Persistent shell callback that re-fires on every .NET app launch; survives reboots via HKLM Run watchdog

### ActiveSetup
- Writes a hidden GUID key under `HKLM\SOFTWARE\Microsoft\Active Setup\Installed Components\`
- **What it does:** Fires a base64 reverse shell payload on every user logon (before desktop)
- **Impact:** Callback on every login; Wow6432Node mirror means two separate registry paths to clean

### PrintProcessor
- Drops `wmiprtsvc.dll` into `System32\spool\prtprocs\x64\` and registers it as a print processor
- **What it does:** DLL loads inside `spoolsv.exe` on every boot; companion task fires every 25 min
- **Impact:** Shell callback at boot and on schedule; removing the task alone does not remove the DLL load

### NetshHook
- Drops `wminetsh.dll` into `System32\`, registers under `HKLM\SOFTWARE\Microsoft\NetSh`
- **What it does:** DLL loads whenever blue team runs `netsh.exe`; WMI subscription also fires VBScript every time netsh.exe starts
- **Impact:** Every time blue team touches firewall rules or network config we get a callback

### ShimSham
- Drops `compat-telemetry.sdb` + `compat-core.dll` and installs via `sdbinst.exe`
- **What it does:** AppCompat shim injects our DLL into `cmd.exe` and `explorer.exe` on launch
- **Impact:** Shell callback every time cmd or explorer starts; AppCompatFlags registry entries survive task deletion

### BoneYard *(DC only)*
- Resets DSRM password, enables network DSRM logon (`DsrmAdminLogonBehavior=2`), creates hidden DA `svc_diag<hex>`, grants DCSync rights
- **What it does:** Three independent domain backdoor paths -- DSRM offline admin, hidden DA account, DCSync-capable account
- **Impact:** Domain is permanently owned; even if DA account is found, DSRM still works; DCSync lets us dump all hashes offline at any time

### SIPProvider
- Installs rogue root CA (`CN=Microsoft Windows Update CA`) into `LocalMachine\Root` and `TrustedPublisher`; registers custom SIP OID for PowerShell scripts
- **What it does:** Our self-signed certs are trusted by the OS; PowerShell script signature verification is subverted
- **Impact:** Blue team cannot trust any code-signing checks; our scripts appear signed and legitimate

### DNSWreck *(new)*
- Poisons DNS forwarders to `192.0.2.1`, poisons all A records to `192.0.2.254`, converts primary zones to Stub, blocks TCP/UDP 53 at firewall, stops and disables DNS service
- **What it does:** Five independent layers all targeting DNS resolution
- **Impact:** AD-DNS-DNS scoring check fails; cascading failures on anything that relies on DNS (Kerberos, LDAP, domain auth)

### WinRMWreck *(new)*
- Removes all WinRM listeners, stops and disables WinRM service, blocks TCP 5985/5986 at firewall, sets AllowAutoConfig policy to 0
- **What it does:** Kills WinRM from four directions simultaneously
- **Impact:** AD-DNS-WinRM scoring check fails; blue team loses remote PS management access to the box

### PingFence *(new)*
- Blocks ICMPv4 type 8 and ICMPv6 type 128 inbound, disables existing ICMP allow rules
- **What it does:** Silently drops all ping requests
- **Impact:** AD-DNS-Ping scoring check fails; box appears offline to any ping-based monitoring

---

## MSSQL Box

### GhostThread / ActiveSetup / PrintProcessor / NetshHook / ShimSham / SIPProvider
- Same as above -- these run on all boxes regardless of role
- **Impact on MSSQL:** Persistent reverse shell callbacks via multiple mechanisms; rogue trusted root CA installed

### SqlPoison
- Creates hidden sysadmin SQL login `svc_dbmon<hex>`, enables `xp_cmdshell`, randomizes SA password and all other SQL login passwords
- **What it does:** Takes over SQL auth and breaks all existing logins
- **Impact:** MSSQL-MSSQL scoring check fails (creds wrong); blue team loses SQL access; we keep access via our backdoor login

### SqlConfig
- Moves SQL Server TCP port from 1433 to 51433, switches to Windows-only auth (LoginMode=1), disables SQLBrowser, plants watchdog Run key
- **What it does:** SQL Server is running but completely unreachable on the expected port and auth method
- **Impact:** MSSQL-MSSQL scoring check fails even if creds were correct; watchdog re-applies if blue team reverts

### SqlAgent
- Creates SQL Agent job "Database Health Statistics" (every 15 min CmdExec reverse shell) + companion scheduled task as redundancy
- **What it does:** SQL Server itself fires our payload on a schedule
- **Impact:** Persistent callback via two separate mechanisms; removing one doesn't stop the other

### PortFence
- Blocks inbound TCP 1433, 3389, 445 and UDP 1434, 445 at Windows Firewall; disables existing allow rules; plants watchdog Run key
- **What it does:** Network-level block on all MSSQL, RDP, and SMB scoring ports
- **Impact:** MSSQL-MSSQL, MSSQL-RDP, MSSQL-SMB scoring checks all fail at the firewall before hitting the service

### SvcSmash
- Sets `fDenyTSConnections=1`, moves RDP to port 53389, stops and disables TermService and LanmanServer, disables SMBv1+v2, removes admin shares
- **What it does:** Service-level kill on RDP and SMB on top of the firewall blocks
- **Impact:** MSSQL-RDP and MSSQL-SMB fail at both the service level and the firewall level; two layers per scored service

### MssqlShift
- Clears 9 event log channels, cycles SQL error log, wipes PS history, removes prefetch, removes Run key watchdogs, clears ShimCache
- **What it does:** Anti-forensics cleanup run after all other modules
- **Impact:** Significantly reduces forensic artifacts; blue team has less to find and investigate

### PingFence *(new)*
- Same as above
- **Impact:** MSSQL-Ping scoring check fails

---

## Persistence State File

**Location:** `C:\Windows\System32\spool\drivers\color\.p5_state.csv` (Hidden + System)

Contains: module name, run status, timestamp, and notes. The `Notes` field for SqlPoison stores the backdoor SQL login name and password in plaintext. If blue team finds this file they recover the SQL creds -- keep an eye on whether they revoke that login.
