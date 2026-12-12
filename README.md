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
.\03-install-docker.ps1   # then sign out/in, set Docker Desktop settings
cd toolbox; docker compose up -d --build
docker exec -it kali zsh
```

Run `02` while sitting at the machine or already streaming **via the Tailscale IP** - it removes Sunshine's LAN firewall rules.

## Files

| File | Purpose |
| --- | --- |
| `01-harden-host.ps1` | Default-deny inbound firewall, disable RDP/WinRM/SMB server/LLMNR/NetBIOS, Defender hardening, enable WSL2/Hyper-V, cap WSL RAM |
| `02-remote-access.ps1` | Install Tailscale + Sunshine, allow Sunshine ports only from 100.64.0.0/10 on the Tailscale adapter, UPnP off, web UI localhost-only |
| `03-install-docker.ps1` | Docker Desktop + docker-users group |
| `tailscale-acl.hujson` | Paste into Tailscale admin → Access Controls (tag M90q `tag:lab`, Claw `tag:claw`) |
| `toolbox/` | Kali headless container + optional browser desktop on 127.0.0.1:6901 |
| `reset-lab.ps1` | Wipe containers (`-Level Toolbox`) or all of Docker (`-Level Docker`) |

## Reset levels

1. **Toolbox** - `.\reset-lab.ps1` then `docker compose up -d --build`
2. **Docker** - `.\reset-lab.ps1 -Level Docker`, restart Docker Desktop, rebuild
3. **Host** - unplug network, remove machine in Tailscale admin, Settings → System → Recovery → Reset this PC → Remove everything → Cloud download, then follow the build order above. Re-pair Moonlight, rotate Sunshine password.

## Rules

- This repo holds **setup only**. Never commit scan output, hashes, VPN configs, passwords or anything about real targets. `.gitignore` is a backstop, not a guarantee.
- The M90q clones with a **read-only, repo-scoped** token. Edit and push from another machine.
- Run Atomic Red Team tests only inside a throwaway VM / Windows Sandbox, never on the M90q host.
- Only test systems you own or have written permission to test.
