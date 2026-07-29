# Source for the Windows bootstrap Gist.
[CmdletBinding()]
param(
    [Alias("h")]
    [switch] $Help,
    [switch] $Heavy,
    [switch] $Full
)

$ErrorActionPreference = "Stop"
[Console]::InputEncoding = New-Object Text.UTF8Encoding $false
[Console]::OutputEncoding = New-Object Text.UTF8Encoding $false
$OutputEncoding = [Console]::OutputEncoding

if ($Help) {
    @'
Windows development environment bootstrap

Usage:
  .\win.ps1
      Install Core + Standard components.

  .\win.ps1 -Heavy
      Install only the deferred Heavy components.
      The dotfiles repository must already be initialized.

  .\win.ps1 -Full
      Install Core + Standard + Heavy components.

  .\win.ps1 --help
      Show this help without detecting or installing anything.

Layers:
  Core      Git for Windows, GitHub CLI, chezmoi, GitHub authentication.
  Standard  VS Code, Windows Terminal, Scoop, CLI tools, fonts and dotfiles.
  Heavy     WSL2, MSYS2/Zsh and Docker Desktop.

Examples:
  powershell.exe -ExecutionPolicy Bypass -File .\win.ps1
  powershell.exe -ExecutionPolicy Bypass -File .\win.ps1 -Heavy
  powershell.exe -ExecutionPolicy Bypass -File .\win.ps1 -Full
'@ | Write-Host
    exit 0
}

if ($Heavy -and $Full) {
    throw "Use either -Heavy or -Full, not both."
}

$programsRoot = if (Test-Path -LiteralPath "D:\" -PathType Container) {
    "D:\programs"
} else {
    "C:\programs"
}

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal $identity
    return $principal.IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator
    )
}

function Enable-Wsl2 {
    & $env:ComSpec /d /c "wsl.exe --status >nul 2>&1"
    if ($LASTEXITCODE -eq 0) {
        Write-Host "WSL is already available"
        return $false
    }

    if (Test-IsAdministrator) {
        Write-Host "Enabling WSL2 Windows features"
        Write-Host "Installing WSL in the current administrator terminal"
        $previousErrorActionPreference = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        & wsl.exe --install --no-distribution
        $installExitCode = $LASTEXITCODE
        $ErrorActionPreference = $previousErrorActionPreference
    } else {
        Write-Host "Enabling WSL2 Windows features (UAC confirmation required)"
        $command = @'
[Console]::InputEncoding = New-Object Text.UTF8Encoding $false
[Console]::OutputEncoding = New-Object Text.UTF8Encoding $false
$OutputEncoding = [Console]::OutputEncoding
& wsl.exe --install --no-distribution
exit $LASTEXITCODE
'@
        $encodedCommand = [Convert]::ToBase64String(
            [Text.Encoding]::Unicode.GetBytes($command)
        )
        $process = Start-Process `
            -FilePath "powershell.exe" `
            -Verb RunAs `
            -Wait `
            -PassThru `
            -ArgumentList @(
                "-NoProfile",
                "-ExecutionPolicy", "Bypass",
                "-EncodedCommand", $encodedCommand
            )
        $installExitCode = $process.ExitCode
    }

    if ($installExitCode -ne 0) {
        throw @"
WSL installation failed (exit code: $installExitCode).
Run 'wsl.exe --install --no-distribution' in an administrator PowerShell to inspect the full error.
"@
    }

    & $env:ComSpec /d /c "wsl.exe --status >nul 2>&1"
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "Windows must be restarted before WSL2 can be used."
        Write-Warning "Restart Windows, then run this same bootstrap command again."
        exit 3010
    }
    return $true
}

function Test-WingetPackage {
    param([Parameter(Mandatory = $true)][string] $Id)

    & winget.exe list `
        --id $Id `
        --exact `
        --source winget `
        --accept-source-agreements `
        --disable-interactivity | Out-Null
    return $LASTEXITCODE -eq 0
}

function Install-WingetPackage {
    param(
        [Parameter(Mandatory = $true)][string] $Id,
        [string] $Location,
        [string] $Command,
        [string[]] $Paths,
        [string] $Custom
    )

    $commandFound = $Command -and
        (Get-Command $Command -ErrorAction SilentlyContinue)
    $pathFound = @($Paths | Where-Object {
        $_ -and (Test-Path -LiteralPath $_ -PathType Leaf)
    }).Count -gt 0
    if ($commandFound -or $pathFound -or (Test-WingetPackage $Id)) {
        Write-Host "$Id is already installed"
        return
    }

    Write-Host "Installing $Id"
    if ($Location) {
        New-Item -ItemType Directory -Path $Location -Force | Out-Null
    }
    $arguments = @(
        "install",
        "--id", $Id,
        "--exact",
        "--source", "winget",
        "--silent",
        "--accept-package-agreements",
        "--accept-source-agreements",
        "--disable-interactivity"
    )
    if ($Location) {
        $arguments += @("--location", $Location)
    }
    if ($Custom) {
        $arguments += @("--custom", $Custom)
    }
    & winget.exe @arguments
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to install $Id (exit code: $LASTEXITCODE)"
    }
}

function Find-Executable {
    param(
        [Parameter(Mandatory = $true)][string] $Name,
        [string[]] $Candidates
    )

    $command = Get-Command $Name -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($command -and $command.Source) {
        return $command.Source
    }
    foreach ($candidate in $Candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate -PathType Leaf)) {
            return $candidate
        }
    }
    throw "Installed command was not found: $Name"
}

function Reset-ChezmoiScriptState {
    param(
        [Parameter(Mandatory = $true)][string] $Chezmoi,
        [Parameter(Mandatory = $true)][string[]] $Names
    )

    $stateJson = & $Chezmoi state get-bucket --bucket=scriptState 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $stateJson) {
        return
    }
    $state = $stateJson | ConvertFrom-Json
    foreach ($property in $state.PSObject.Properties) {
        if ($Names -contains $property.Value.name) {
            & $Chezmoi state delete `
                --bucket=scriptState `
                --key=$property.Name
            if ($LASTEXITCODE -ne 0) {
                throw "Failed to reset chezmoi script state: $($property.Value.name)"
            }
        }
    }
}

function Install-HeavyComponents {
    param([Parameter(Mandatory = $true)][string] $Chezmoi)

    Write-Host "Installing Heavy components: WSL2, MSYS2/Zsh and Docker Desktop"

    $wslWasInstalled = Enable-Wsl2
    if ($wslWasInstalled) {
        Write-Host "Updating WSL"
        & $env:ComSpec /d /c "wsl.exe --update >nul 2>&1"
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to update WSL (exit code: $LASTEXITCODE)"
        }
        & $env:ComSpec /d /c "wsl.exe --set-default-version 2 >nul 2>&1"
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to set WSL default version to 2 (exit code: $LASTEXITCODE)"
        }
    }

    $msys2Root = Join-Path $programsRoot "msys2"
    Install-WingetPackage `
        -Id "MSYS2.MSYS2" `
        -Location $msys2Root `
        -Paths @(
            (Join-Path $msys2Root "msys2_shell.cmd"),
            "C:\msys64\msys2_shell.cmd"
        )

    $dockerRoot = Join-Path $programsRoot "docker"
    $dockerDataRoot = if (Test-Path -LiteralPath "D:\" -PathType Container) {
        "D:\docker_data"
    } else {
        "C:\docker_data"
    }
    $dockerCustom = @(
        "--backend=wsl-2",
        "--installation-dir=`"$dockerRoot`"",
        "--wsl-default-data-root=`"$dockerDataRoot`""
    ) -join " "
    Install-WingetPackage `
        -Id "Docker.DockerDesktop" `
        -Location $dockerRoot `
        -Paths @(
            (Join-Path $dockerRoot "Docker Desktop.exe"),
            "C:\Program Files\Docker\Docker\Docker Desktop.exe",
            (Join-Path $HOME "AppData\Local\Programs\DockerDesktop\Docker Desktop.exe")
        ) `
        -Custom $dockerCustom

    Reset-ChezmoiScriptState `
        -Chezmoi $Chezmoi `
        -Names @(
            "30-configure-msys2-zsh.ps1",
            "update-windows-terminal.ps1"
        )
    & $Chezmoi apply --include=scripts
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to configure Heavy components (exit code: $LASTEXITCODE)"
    }
}

$winget = Get-Command winget.exe -ErrorAction SilentlyContinue
if (-not $winget) {
    throw "winget is required. Install or update Microsoft App Installer first."
}

$gitRoot = Join-Path $programsRoot "git"
$ghRoot = Join-Path $programsRoot "github-cli"
$chezmoiRoot = Join-Path $programsRoot "chezmoi"

Install-WingetPackage "Git.Git" $gitRoot "git.exe" @(
    (Join-Path $gitRoot "cmd\git.exe"),
    "C:\Program Files\Git\cmd\git.exe"
)
Install-WingetPackage "GitHub.cli" $ghRoot "gh.exe" @(
    (Join-Path $ghRoot "gh.exe"),
    (Join-Path $ghRoot "bin\gh.exe"),
    "C:\Program Files\GitHub CLI\gh.exe"
)
Install-WingetPackage "twpayne.chezmoi" $chezmoiRoot "chezmoi.exe" @(
    (Join-Path $chezmoiRoot "chezmoi.exe"),
    (Join-Path $HOME "AppData\Local\Microsoft\WinGet\Links\chezmoi.exe")
)

$git = Find-Executable "git.exe" @(
    (Join-Path $gitRoot "cmd\git.exe"),
    "C:\Program Files\Git\cmd\git.exe"
)
$gh = Find-Executable "gh.exe" @(
    (Join-Path $ghRoot "gh.exe"),
    (Join-Path $ghRoot "bin\gh.exe"),
    "C:\Program Files\GitHub CLI\gh.exe"
)
$chezmoi = Find-Executable "chezmoi.exe" @(
    (Join-Path $chezmoiRoot "chezmoi.exe"),
    (Join-Path $HOME "AppData\Local\Microsoft\WinGet\Links\chezmoi.exe")
)

& $git --version

$sourcePathOutput = & $chezmoi source-path 2>$null
$sourcePathExitCode = $LASTEXITCODE
$sourcePath = if ($sourcePathOutput) {
    ([string] $sourcePathOutput).Trim()
}
$initialized = $sourcePathExitCode -eq 0 -and
    $sourcePath -and
    (Test-Path -LiteralPath $sourcePath -PathType Container)

if ($initialized) {
    $gitDirectory = Join-Path $sourcePath ".git"
    if (Test-Path -LiteralPath $gitDirectory -PathType Container) {
        $changes = @(& $git -C $sourcePath status --porcelain)
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to inspect the existing chezmoi source repository"
        }
        if ($changes.Count -gt 0) {
            throw "The existing chezmoi source repository has uncommitted changes: $sourcePath"
        }

        $remote = (& $git -C $sourcePath remote get-url origin 2>$null).Trim()
        if (
            $LASTEXITCODE -eq 0 -and
            $remote -and
            $remote -notmatch "(^|[:/])feistiny/dotfiles(?:\.git)?$"
        ) {
            throw "The existing chezmoi source uses a different repository: $remote"
        }
    }

    if (-not $Heavy) {
        Write-Host "Existing chezmoi initialization found; applying without reinitializing"
        & $chezmoi apply
        if ($LASTEXITCODE -ne 0) {
            throw "chezmoi apply failed (exit code: $LASTEXITCODE)"
        }
    }
} else {
    if ($Heavy) {
        throw "The -Heavy mode requires an existing chezmoi initialization. Run the script without -Heavy first."
    }

    & $gh auth status --hostname github.com 2>$null
    if ($LASTEXITCODE -ne 0) {
        Write-Host "GitHub authentication is required for the private dotfiles repository."
        & $gh auth login --hostname github.com --git-protocol https --web
        if ($LASTEXITCODE -ne 0) {
            throw "GitHub authentication failed"
        }
    }

    & $gh auth setup-git
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to configure Git credential authentication"
    }

    Write-Host "Initializing and applying chezmoi dotfiles"
    & $chezmoi init --apply "https://github.com/feistiny/dotfiles.git"
    if ($LASTEXITCODE -ne 0) {
        throw "chezmoi initialization failed (exit code: $LASTEXITCODE)"
    }
}

if ($Heavy -or $Full) {
    Install-HeavyComponents -Chezmoi $chezmoi
}

Write-Host "Windows bootstrap completed" -ForegroundColor Green
