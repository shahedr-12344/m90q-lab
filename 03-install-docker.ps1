<#
  03-install-docker.ps1  -  Docker Desktop (WSL2 backend), run elevated after 02.
#>
#Requires -RunAsAdministrator
$ErrorActionPreference = 'Stop'

Write-Host "== Updating WSL" -ForegroundColor Cyan
wsl --update

Write-Host "== Installing Docker Desktop" -ForegroundColor Cyan
winget install --id Docker.DockerDesktop -e --accept-source-agreements --accept-package-agreements

Write-Host "== Adding your standard (day-to-day) account to docker-users" -ForegroundColor Cyan
$user = Read-Host "Windows username you use day to day (blank = current user $env:USERNAME)"
if (-not $user) { $user = $env:USERNAME }
Add-LocalGroupMember -Group 'docker-users' -Member $user -ErrorAction SilentlyContinue

Write-Host @"

Done. Sign out and back in (group change), start Docker Desktop, then in Settings:
  - General: 'Expose daemon on tcp://localhost:2375' OFF
  - Resources > File sharing: remove every path
  - Resources > WSL integration: all distros OFF
Then:
  cd $PSScriptRoot\toolbox
  copy .env.example .env   (edit KASM_PW if you'll use the desktop)
  docker compose up -d --build
  docker exec -it kali zsh
"@ -ForegroundColor Green
