# m90q-lab

Disposable red-team lab on a Lenovo ThinkCentre M90q (Windows 11), streamed to an MSI Claw with Sunshine + Moonlight over Tailscale. No tools on the Windows host, everything in containers, nothing open on the LAN or internet.

## Build / rebuild order

Run everything in **PowerShell as administrator** (Start → right-click → Terminal (Admin)), not CMD.

```powershell
winget install Git.Git
# close and reopen the admin terminal so git is on PATH
git clone https://github.com/shahedr-12344/m90q-lab C:\Lab
cd C:\Lab
Get-ChildItem -Recurse | Unblock-File
Set-ExecutionPolicy -Scope Process Bypass
.\01-harden-host.ps1      # then reboot
.\02-remote-access.ps1    # Tailscale + Sunshine, Tailscale-only firewall
.\04-hyperv-lab.ps1       # Kali Hyper-V VM, host integration off, removes Docker Desktop
```

Then in the VM (Hyper-V Manager → redlab → Connect, login kali/kali):

```bash
git clone https://github.com/shahedr-12344/m90q-lab ~/m90q-lab
sudo bash ~/m90q-lab/vm/vm-setup.sh
```

Reboot the VM, check it, shut it down, then on Windows:

```powershell
Checkpoint-VM -Name redlab -SnapshotName '01-clean'
```

> `03-install-docker.ps1` and `toolbox/` are the older Docker-Desktop-on-Windows setup. With the VM you can skip 03 - script 04 removes Docker Desktop anyway.

Run `02` while sitting at the machine or already streaming **via the Tailscale IP** - it removes Sunshine's LAN firewall rules.

## Files

| File | Purpose |
| --- | --- |
| `01-harden-host.ps1` | Default-deny inbound firewall, disable RDP/WinRM/SMB server/LLMNR/NetBIOS, Defender hardening, enable WSL2/Hyper-V, cap WSL RAM |
| `02-remote-access.ps1` | Install Tailscale + Sunshine, allow Sunshine ports only from 100.64.0.0/10 on the Tailscale adapter, UPnP off, web UI localhost-only |
| `03-install-docker.ps1` | Docker Desktop + docker-users group |
| `tailscale-acl.hujson` | Paste into Tailscale admin → Access Controls (tag M90q `tag:lab`, Claw `tag:claw`) |
| `04-hyperv-lab.ps1` | Downloads + verifies Kali Hyper-V image, creates locked-down VM `redlab`, checkpoint `00-fresh-image` |
| `vm/vm-setup.sh` | Inside the VM: new password, ufw deny-in, SSH off, Docker (loopback-only ports), Atomic Red Team defs |
| `vm/targets-compose.yml` | Juice Shop + DVWA practice targets, VM-loopback only |
| `toolbox/` | (legacy) Kali container for Docker Desktop on Windows |
| `reset-lab.ps1` | Wipe containers (`-Level Toolbox`) or all of Docker (`-Level Docker`) |

## Reset levels

1. **Targets** - in the VM: `docker-compose -f vm/targets-compose.yml down -v` then `up -d`
2. **VM** - on Windows: `Restore-VMCheckpoint -VMName redlab -Name '01-clean' -Confirm:$false` (seconds)
3. **Fresh Kali** - restore `00-fresh-image` and rerun `vm-setup.sh`, or delete the VM and rerun `04`
4. **Host** - unplug network, remove machine in Tailscale admin, Settings → System → Recovery → Reset this PC → Remove everything → Cloud download, then follow the build order above (03 can be skipped). Re-pair Moonlight, rotate Sunshine password.

## Rules

- This repo holds **setup only**. Never commit scan output, hashes, VPN configs, passwords or anything about real targets. `.gitignore` is a backstop, not a guarantee.
- The M90q clones with a **read-only, repo-scoped** token. Edit and push from another machine.
- Run Atomic Red Team tests only inside a throwaway VM / Windows Sandbox, never on the M90q host.
- Only test systems you own or have written permission to test.

## labbot - Telegram control for the VMs

Controls **every** Hyper-V VM on the host (redlab, a Windows 11 VM, anything you add later) from Telegram. Runs on the Windows host as a locked-down `labbot` account that's only in *Hyper-V Administrators*, uses outbound long polling (no open ports), answers only your Telegram ID, and can only run the fixed actions in `bot/hv.ps1`.

Install (admin Windows PowerShell): `cd C:\Lab; git pull; .\05-install-labbot.ps1`
You'll need a new token from **@BotFather**, your numeric ID from **@userinfobot**, and an authenticator app.

| Command / button | What it does |
| --- | --- |
| `/vms` | List VMs, tap one for its buttons |
| ▶️ ⏹ 🔁 | Start / graceful shutdown / reboot |
| 🔌 Isolate | Disconnect the VM's network, keep it running |
| 🌐 Reconnect 🔐 | Plug it back into its previous switch |
| 📸 Checkpoint | Take a checkpoint (`/checkpoint <vm> [name]`) |
| 💀 Power off 🔐 | Hard power-off |
| ⏪ Revert 🔐 | Restore the VM's clean checkpoint (default `01-clean`) |
| 🚨 Lockdown 🔐 | Cut network + power off that VM |
| `/lockdown` 🔐 | Lockdown **every** VM |
| `/host` | Host RAM, disk, Tailscale / Sunshine / Hyper-V service status |

🔐 = asks for your 6-digit authenticator code. 5 wrong codes = 15-minute lockout; codes can't be reused.

Per-VM settings live in `C:\ProgramData\labbot\config.json`:

```json
"vms": {
  "redlab": { "clean": "01-clean", "switch": "Default Switch" },
  "win11":  { "clean": "base",     "switch": "Default Switch" }
},
"hidden_vms": ["something-the-bot-must-never-touch"]
```

Then `Stop-ScheduledTask labbot; Start-ScheduledTask labbot`.

## Encrypted vaults & true wipes (06 / 07)

"Revert" only rolls a VM back; the old data is still on the SSD. **Wipe** here means *cryptographic erase*:

* Every managed VM lives **entirely** inside its own **VeraCrypt AES-256 container** (`C:\LabVaults\<vm>.hc`): disks, config, checkpoints, saved RAM, paging. Nothing of the VM is written to C: in the clear.
* Each vault has its **own random key**, DPAPI-encrypted in a SYSTEM-only folder. **Ephemeral** VMs keep the key **only in RAM**: reboot = gone.
* **Wipe** = cut network → power off → unregister → **destroy the key** → dismount → overwrite both VeraCrypt header areas with random data → delete. With no key and no headers the data is AES-256 noise. That holds on SSDs, where overwriting files doesn't.
* **Rebuild** = wipe + brand-new vault + brand-new key + fresh clone of a **SHA-256-verified golden image**. A complete fresh start every time.
* Privilege split: the Telegram bot (low-privilege `labbot`) can only drop whitelisted jobs in a queue. The **SYSTEM worker** (`labworker` task) validates every job (known action, strict regex on every value, must be <5 min old) before running it.

### Install / migrate

```powershell
cd C:\Lab; git pull
Set-ExecutionPolicy -Scope Process Bypass
.\05-install-labbot.ps1        # if not done yet (creates the labbot account)
.\06-install-vault.ps1         # VeraCrypt + engine + SYSTEM worker
.\07-migrate-to-vault.ps1 -WipeFreeSpace   # redlab -> template 'kali' -> new encrypted redlab, old files destroyed
```

### Telegram

| Command | |
| --- | --- |
| `/vaults` | Vault VMs, locked/unlocked, template, ephemeral |
| `/templates` | Golden images and when they were sealed |
| `/new <name> <template> [ephemeral]` 🔐 | New VM in a fresh vault |
| `/rebuild <vm>` or 🧨 button 🔐 | Crypto-wipe + fresh copy of its template |
| `/wipe <vm>` or 🗑 button 🔐 | Crypto-wipe, gone forever |
| `/seal <vm> <template>` 🔐 | Save a shut-down VM as a golden template (also how you update one) |

Every job reports live progress and ends with **✅ Success** or **❌ Failed + reason**. Boot-time events (vaults remounted, ephemeral VMs auto-wiped, errors) are pushed to you too.

### Admin CLI (elevated)

```powershell
C:\ProgramData\labctl\app\labctl.ps1 templates | vaults
... seal -VM win11 -Template win11
... create -Name burner -Template kali
... rebuild -Name redlab | wipe -Name redlab
... wipe-legacy -Name oldvm     # non-vault VM: unregister + overwrite + delete its own files
```

### Adding the Windows 11 VM

1. Build it normally in Hyper-V (Gen 2, Secure Boot, vTPM), install and configure, shut down.
2. `/seal win11vm win11` (or the CLI). Settings including vTPM are captured into the template.
3. `labctl.ps1 wipe-legacy -Name win11vm`, then `/new win11 win11`.
4. Add `"win11": { "clean": "01-clean" }` under `vms` in `C:\ProgramData\labbot\config.json` (Revert button), restart labbot.

### Extending it

* New capability: write a function in `labctl/LabCtl.psm1`, add **one** entry to `$Actions` in `labctl/labworker.ps1` (with a regex per parameter), then a command or button in `bot/labbot.py` that calls `job("<action>", {...})`. Rerun `06` and `05` to deploy.
* Worker → you notifications: call `Send-LabEvent "text"` anywhere in the engine.

### The host disk still matters

Golden images and Windows itself sit on C:. Encrypt the host system drive with **VeraCrypt system encryption** (pre-boot password, AES, Secure Boot stays on with VeraCrypt's Microsoft-signed loader). Do it from the VeraCrypt GUI: *System → Encrypt System Partition/Drive*, keep the rescue disk somewhere other than the M90q. Shut down (not sleep) when away: keys live in RAM while running.

### Troubleshooting

* `labworker` log: `C:\ProgramData\labctl\logs\labctl.log`. labbot log: `C:\ProgramData\labbot\data\labbot.log`.
* If vault create/mount fails on the very first run, open VeraCrypt once as admin (accept the licence), close it, retry.
* VeraCrypt passwords are passed on the worker's command line for a moment; only SYSTEM/admins can see process command lines.
