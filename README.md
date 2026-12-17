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
