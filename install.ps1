# Stem Forge installer, Windows -- through WSL 2.
#
#   irm https://raw.githubusercontent.com/snepssen/stem-forge/main/install.ps1 | iex
#
# Read it before you run it:
#
#   irm https://raw.githubusercontent.com/snepssen/stem-forge/main/install.ps1
#
# There is no Windows build of Stem Forge. Its window is GTK 4 and libadwaita,
# and on Windows those would have to be bundled, which the project's licence
# rule does not allow (docs/DECISIONS.md D5, D21). So this installs the Linux
# build into WSL 2, where Windows 11 (and Windows 10 with WSL from the Store)
# shows Linux apps as ordinary windows, with sound:
#
#   1. checks for WSL 2; if it is missing, offers to install it with Ubuntu
#      24.04 (that needs an administrator prompt and a restart, then run this
#      again);
#   2. installs GTK 4, libadwaita and the libraries they use inside that
#      Ubuntu, with its own package manager (apt, as the distribution's root);
#   3. runs install.sh inside it, which downloads the release, checks it, and
#      asks before the large separation download;
#   4. adds Stem Forge to your Start menu.
#
# UNTESTED. Nobody has run this on Windows yet. If it breaks, tell me:
# https://t.me/snepssen, snepssen@proton.me, or
# https://github.com/snepssen/stem-forge/issues -- with what it printed.

& {
$ErrorActionPreference = 'Stop'
$repo    = 'snepssen/stem-forge'
$distro0 = 'Ubuntu-24.04'
$env:WSL_UTF8 = '1'      # wsl.exe otherwise prints UTF-16, which PowerShell reads as noise

function Say  { param($m) Write-Host "  $m" }
function Stop-Install { param($m) throw "$m" }
function Ask  { param($q) $a = Read-Host "  $q [Y/n]"; return -not ($a -match '^[Nn]') }

try {
  Write-Host ''; Write-Host '  Stem Forge (Windows, through WSL 2) -- untested; tell me if it breaks'; Write-Host ''

  if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { Say 'system:   Windows on ARM: the arm64 Linux build will be used' }
  else { Say 'system:   Windows x64' }

  # ------------------------------------------------------------------ WSL 2
  $wsl = Get-Command wsl.exe -ErrorAction SilentlyContinue
  $distros = @()
  if ($wsl) {
    $distros = @(& wsl.exe --list --quiet 2>$null | ForEach-Object { $_.Trim() } | Where-Object { $_ })
  }
  if (-not $wsl -or $distros.Count -eq 0) {
    Say 'WSL 2 with a Linux distribution is not installed.'
    if (Ask "Install WSL 2 with $distro0 now? (administrator prompt, then a restart)") {
      Start-Process wsl.exe -ArgumentList "--install -d $distro0" -Verb RunAs -Wait
      Write-Host ''
      Say "Restart Windows. Then open '$distro0' from the Start menu once to choose a Linux"
      Say 'user name and password, and run this installer again.'
      Write-Host ''
      return
    }
    Stop-Install "Stem Forge needs WSL 2 on Windows. Install it with: wsl --install -d $distro0"
  }

  # Prefer Ubuntu 24.04, then any Ubuntu, then the default distribution.
  $distro = ($distros | Where-Object { $_ -eq $distro0 } | Select-Object -First 1)
  if (-not $distro) { $distro = ($distros | Where-Object { $_ -like 'Ubuntu*' } | Select-Object -First 1) }
  if (-not $distro) { $distro = $distros[0] }
  Say "linux:    $distro"

  $verbose = (& wsl.exe --list --verbose) -join "`n"
  $line = ($verbose -split "`n") | Where-Object { $_ -match [regex]::Escape($distro) } | Select-Object -First 1
  if ($line -notmatch '\s2\s*$') {
    Stop-Install "$distro runs under WSL 1, which cannot show Linux windows. Convert it with: wsl --set-version $distro 2"
  }
  & wsl.exe -d $distro -e test -e /mnt/wslg
  if ($LASTEXITCODE -ne 0) {
    Stop-Install 'WSL here has no WSLg, which shows Linux windows on Windows. Update WSL with: wsl --update (Windows 10 needs WSL from the Microsoft Store).'
  }

  # The release is built on Ubuntu 24.04: it needs libadwaita 1.5 or newer.
  $os = (& wsl.exe -d $distro -e sh -c '. /etc/os-release; echo "$ID $VERSION_ID"').Trim()
  $id, $ver = $os -split ' '
  if ($id -ne 'ubuntu' -and $id -ne 'debian') {
    Stop-Install "$distro is '$os'. This installer knows Ubuntu 24.04+ and Debian 13+. Install one with: wsl --install -d $distro0"
  }
  $tooOld = ($id -eq 'ubuntu' -and [version]$ver -lt [version]'24.04') -or ($id -eq 'debian' -and [int]($ver -replace '\..*','') -lt 13)
  if ($tooOld) {
    Stop-Install "$distro is $os; Stem Forge needs Ubuntu 24.04 or Debian 13 or newer (libadwaita 1.5). Install Ubuntu beside it with: wsl --install -d $distro0"
  }

  # ------------------------------------------------------- GTK and friends
  $pkgs = 'libgtk-4-1 libadwaita-1-0 libpulse0 adwaita-icon-theme librsvg2-common fonts-cantarell curl ca-certificates'
  Say "packages: $pkgs"
  if (-not (Ask "Install these in $distro with apt (as its root)?")) { Stop-Install 'The window needs them. Nothing was installed.' }
  & wsl.exe -d $distro -u root -e sh -c "export DEBIAN_FRONTEND=noninteractive; apt-get update -qq && apt-get install -y -qq --no-install-recommends $pkgs >/dev/null"
  if ($LASTEXITCODE -ne 0) { Stop-Install "apt could not install the packages in $distro." }
  Say 'packages: installed'

  # ------------------------------------------------- Stem Forge, in Linux
  & wsl.exe -d $distro -e sh -c "curl -fsSL https://raw.githubusercontent.com/$repo/main/install.sh | sh"
  if ($LASTEXITCODE -ne 0) { Stop-Install 'The Linux installer stopped; what it printed above says why.' }

  $home_ = (& wsl.exe -d $distro -e sh -c 'printf %s "$HOME"').Trim()
  $launcher = "$home_/.local/bin/stem-forge"
  & wsl.exe -d $distro -e test -x $launcher
  if ($LASTEXITCODE -ne 0) { Stop-Install "Stem Forge is not at $launcher in $distro." }

  # ------------------------------------------------------- Start menu
  # wslg.exe starts a Linux app without a console window; wsl.exe is the fallback.
  $target = @("$env:ProgramFiles\WSL\wslg.exe", "$env:SystemRoot\System32\wslg.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
  if (-not $target) { $target = (Get-Command wsl.exe).Source }
  $lnk = Join-Path ([Environment]::GetFolderPath('Programs')) 'Stem Forge.lnk'
  $shell = New-Object -ComObject WScript.Shell
  $s = $shell.CreateShortcut($lnk)
  $s.TargetPath = $target
  $s.Arguments = "-d $distro --cd $home_ -e $launcher"
  $s.Description = 'Stem Forge (in WSL)'
  $s.Save()
  Say "start:    $lnk"

  Write-Host ''
  Say 'Installed. Open Stem Forge from the Start menu.'
  Say "Your Windows drives are under /mnt in the app's file chooser (C: is /mnt/c)."
  Say 'Separation runs on the CPU in WSL. Models are not included: open Components in the app.'
  Write-Host ''
  Say 'This path is untested. If something is wrong: https://t.me/snepssen,'
  Say "snepssen@proton.me or https://github.com/$repo/issues"
  Write-Host ''
} catch {
  Write-Host ''
  Write-Host "  $($_.Exception.Message)" -ForegroundColor Red
  Write-Host ''
  Write-Host "  If this looks like a bug: https://github.com/$repo/issues, https://t.me/snepssen or snepssen@proton.me"
  Write-Host ''
}
}
