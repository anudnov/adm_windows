$LocalUncPath = "\\livedns-dc01\Public\Install\User workstation\Install\Splashtop_Business_Win_INSTALLER_v3.8.6.6.exe"
$TargetVersion = "3.8.606.0"
$ExeFileName = Split-Path $LocalUncPath -Leaf

if (-not (Test-Path $LocalUncPath)) {
    Write-Error "Source installer not found: $LocalUncPath"
    return
}

# Prompt for target computer name(s)
$InputHosts = Read-Host "Enter computer name(s) (comma-separated, e.g. support105 or support105.livedns.local)"
if ([string]::IsNullOrWhiteSpace($InputHosts)) {
    Write-Warning "No computer name entered. Exiting."
    return
}

# Normalize computer names (append .livedns.local if short hostname is entered)
$Targets = $InputHosts -split "," | ForEach-Object {
    $Name = $_.Trim()
    if ($Name) {
        if ($Name -notmatch "\.") { "$Name.livedns.local" } else { $Name }
    }
}

foreach ($Computer in $Targets) {
    Write-Output "`n--- Processing $Computer ---"

    # Check network reachability
    if (-not (Test-Connection -ComputerName $Computer -Count 1 -Quiet)) {
        Write-Warning "[$Computer] Computer is unreachable (offline). Skipping."
        continue
    }

    try {
        # STEP 1: Check currently installed version first (before copying or installing)
        Write-Output "[$Computer] Step 1: Checking currently installed version..."
        $InstalledInfo = Invoke-Command -ComputerName $Computer -ScriptBlock {
            $RegPaths = @(
                "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*",
                "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*"
            )
            $App = Get-ItemProperty $RegPaths -ErrorAction SilentlyContinue |
                   Where-Object { $_.DisplayName -like "*Splashtop Business*" } |
                   Select-Object -First 1

            if ($App) {
                return [PSCustomObject]@{
                    Name    = $App.DisplayName
                    Version = $App.DisplayVersion
                }
            }
            return $null
        } -ErrorAction Stop

        if (-not $InstalledInfo) {
            Write-Output "[$Computer] Splashtop Business is not installed on this machine. Skipping."
            continue
        }

        if ([version]$InstalledInfo.Version -ge [version]$TargetVersion) {
            Write-Output "[$Computer] ALREADY UP TO DATE: '$($InstalledInfo.Name)' version $($InstalledInfo.Version) is already installed. Skipping installation."
            continue
        }

        Write-Output "[$Computer] Found '$($InstalledInfo.Name)' version $($InstalledInfo.Version). Update to $TargetVersion required."

        # STEP 2: Copy the installer to C:\install via SMB (avoids WinRM stream locking)
        $RemoteInstallDir = "\\$Computer\C$\install"
        $RemoteUncExe = "$RemoteInstallDir\$ExeFileName"
        $LocalPathOnRemote = "C:\install\$ExeFileName"

        if (-not (Test-Path $RemoteInstallDir)) {
            New-Item -Path $RemoteInstallDir -ItemType Directory -Force -ErrorAction Stop | Out-Null
        }

        Write-Output "[$Computer] Step 2: Copying installer to C:\install..."
        Copy-Item -Path $LocalUncPath -Destination $RemoteUncExe -Force -ErrorAction Stop

        # STEP 3: Check via tasklist if the application is currently running
        Write-Output "[$Computer] Step 3: Checking running processes (tasklist)..."
        $TaskCheck = Invoke-Command -ComputerName $Computer -ScriptBlock {
            tasklist /FI "IMAGENAME eq strwin.exe" /NH
        } -ErrorAction Stop

        if ($TaskCheck -match "strwin\.exe") {
            Write-Warning "[$Computer] WARNING: Splashtop Business client (strwin.exe) is currently running!"
            $Answer = Read-Host "[$Computer] Terminate strwin.exe and proceed with update? (Y - terminate & update / N - skip)"

            if ($Answer -match "^[Yy]") {
                Write-Output "[$Computer] Terminating strwin.exe..."
                Invoke-Command -ComputerName $Computer -ScriptBlock {
                    taskkill /F /IM strwin.exe /T | Out-Null
                } -ErrorAction Stop
                Start-Sleep -Seconds 2
            } else {
                Write-Output "[$Computer] Update postponed by admin. Installer kept in C:\install."
                continue
            }
        } else {
            Write-Output "[$Computer] Application is not running. Safe to update."
        }

        # STEP 4 & 5: Run silent installation and verify the updated version
        Write-Output "[$Computer] Step 4: Running silent installation..."
        Invoke-Command -ComputerName $Computer -ScriptBlock {
            param($ExePath, $ExpectedVer)

            $Proc = Start-Process -FilePath $ExePath -ArgumentList "prevercheck /s /i hidewindow=1" -Wait -PassThru
            Start-Sleep -Seconds 2

            # Step 5: Verify the installed version in the registry
            Write-Output "[$env:COMPUTERNAME] Step 5: Verifying installed version..."
            $RegPaths = @(
                "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*",
                "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*"
            )
            $App = Get-ItemProperty $RegPaths -ErrorAction SilentlyContinue |
                   Where-Object { $_.DisplayName -like "*Splashtop Business*" } |
                   Select-Object -First 1

            $CurrentVer = $App.DisplayVersion

            if ($CurrentVer -and ([version]$CurrentVer -ge [version]$ExpectedVer)) {
                Remove-Item -Path $ExePath -Force -ErrorAction SilentlyContinue
                Write-Output "[$env:COMPUTERNAME] SUCCESS: Verified '$($App.DisplayName)' version $CurrentVer is installed. No further action needed."
            } else {
                Write-Error "[$env:COMPUTERNAME] FAILED: Expected version $ExpectedVer, but found '$CurrentVer' (ExitCode: $($Proc.ExitCode)). Manual check or retry required."
            }
        } -ArgumentList $LocalPathOnRemote, $TargetVersion
    }
    catch {
        Write-Warning "[$Computer] Execution error: $($_.Exception.Message)"
    }
}