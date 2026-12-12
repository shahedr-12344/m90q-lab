<#
  reset-lab.ps1  -  burn it down.
  -Level Toolbox : remove containers, images, volumes, networks (default)
  -Level Docker  : also wipe Docker Desktop's WSL VMs (every container/image/volume gone)
  For a suspected HOST compromise, do neither: back up nothing executable,
  Reset this PC (remove everything, cloud download), then rerun scripts 01 and 02.
#>
param([ValidateSet('Toolbox','Docker')][string]$Level = 'Toolbox')

Write-Host "Export anything you need from the work volume FIRST, e.g.:" -ForegroundColor Yellow
Write-Host "  docker cp kali:/work/report.md `$env:USERPROFILE\Desktop\" -ForegroundColor Yellow
if ((Read-Host "Type WIPE to continue") -ne 'WIPE') { return }

Push-Location $PSScriptRoot\toolbox
docker compose --profile desktop down -v --rmi all --remove-orphans
Pop-Location
docker system prune -a --volumes -f

if ($Level -eq 'Docker') {
    Get-Process 'Docker Desktop' -ErrorAction SilentlyContinue | Stop-Process -Force
    wsl --shutdown
    wsl --unregister docker-desktop       2>$null
    wsl --unregister docker-desktop-data  2>$null
    Write-Host "Docker Desktop VMs removed. Start Docker Desktop to recreate them clean." -ForegroundColor Green
}
Write-Host "Reset complete. Rebuild: cd toolbox; docker compose up -d --build" -ForegroundColor Green
