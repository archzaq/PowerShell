
###########################
### Author:  Zac Reeves ###
### Created: 12-02-26   ###
### Version: 0.5        ###
###########################

# Dear Windows,

# Pick an OU from the CSV on C:\, rename the PC to <Prefix>-<Serial>, and join the domain in that OU.

param(
    [string]$CsvPath,
    [string]$DomainName,
    [switch]$SelectOnly,
    [string]$JoinUser,
    [string]$JoinPassword
)

$separator = '-'
$maxNameLength = 15
$requiredColumns = @('Name', 'Prefix', 'OUPath')
$badSerials = @('', 'DEFAULTSTRING', 'NONE', '0')
$workDir = 'C:\ProgramData\DomainJoin'
$selectionPath = "$workDir\selection.csv"
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'

if ($SelectOnly) {
    $mode = 'Select'
    $logDir = $workDir
} else {
    $mode = 'Join'
    $logDir = "$env:windir\Temp"
}
$logPath = "$logDir\join_DomainByOU_$($mode)_$stamp.log"

# Import the OU list and make sure it has the headers we need
function Import-OUList {
    param (
        [string]$Path
    )
    if (-not (Test-Path -Path $Path -PathType Leaf)) {
        Write-Host "OU list not found at: $Path" -ForegroundColor Red
        return
    }

    try {
        $list = @(Import-Csv -Path $Path -ErrorAction Stop)
    } catch {
        Write-Host "Unable to import CSV at: $Path - $_" -ForegroundColor Red
        return
    }

    if ($list.Count -eq 0) {
        Write-Host "OU list is empty: $Path" -ForegroundColor Red
        return
    }

    $columns = $list[0].PSObject.Properties.Name
    foreach ($column in $requiredColumns) {
        if ($columns -notcontains $column) {
            Write-Host "Ensure the OU list CSV has these headers: $($requiredColumns -join ', ')" -ForegroundColor Red
            return
        }
    }

    $validRows = @($list | Where-Object { -not [string]::IsNullOrWhiteSpace($_.Prefix) -and -not [string]::IsNullOrWhiteSpace($_.OUPath) })

    return $validRows
}

# Show the numbered OU list and loop until a valid choice is made
function Select-OU {
    param (
        [array]$OUList
    )
    Write-Host ''
    Write-Host '----------- Select an OU -----------' -ForegroundColor Cyan
    for ($i = 0; $i -lt $OUList.Count; $i++) {
        Write-Host ("  [{0,2}] {1}  ({2})" -f ($i + 1), $OUList[$i].Name, $OUList[$i].Prefix)
    }

    do {
        Write-Host ''
        $choice = (Read-Host -Prompt "Enter the number of the OU, or type 'exit' to quit").Trim()

        if ($choice -eq 'exit') {
            return
        }

        $number = 0
        if ([int]::TryParse($choice, [ref]$number) -and $number -ge 1 -and $number -le $OUList.Count) {
            return $OUList[$number - 1]
        }

        Write-Host "Invalid choice: '$choice'. Enter a number from 1 to $($OUList.Count)." -ForegroundColor Yellow
    } while ($true)
}

# Grab the serial from the BIOS and strip anything not allowed
function Get-SerialNumber {
    try {
        $rawSerial = (Get-CimInstance -ClassName Win32_BIOS -ErrorAction Stop).SerialNumber
    } catch {
        $rawSerial = ''
    }
    $serial = ($rawSerial -replace '[^a-zA-Z0-9]', '').ToUpper()

    if ($badSerials -contains $serial) {
        Write-Host ''
        Write-Host "No usable serial number found in the BIOS ('$rawSerial')" -ForegroundColor Yellow
        do {
            $serial = (Read-Host -Prompt 'Enter the serial number manually') -replace '[^a-zA-Z0-9]', ''
        } while (-not $serial)
        $serial = $serial.ToUpper()
    }

    return $serial
}

# Build <Prefix><separator><Serial> trimming the front of the serial if it's over 15 characters
function Get-NewComputerName {
    param (
        [string]$Prefix,
        [string]$Serial
    )
    $Prefix = ($Prefix -replace '[^a-zA-Z0-9-]', '').ToUpper()
    $room = $maxNameLength - ($Prefix.Length + $separator.Length)

    if ($Serial.Length -gt $room) {
        $trimmed = $Serial.Substring($Serial.Length - $room)
        Write-Host ''
        Write-Host "Name would be over $maxNameLength characters, using the last $room of the serial: $Serial -> $trimmed" -ForegroundColor Yellow
        $Serial = $trimmed
    }

    return "$Prefix$separator$Serial"
}

# Save the choice for the join step which runs later as system
function Save-Selection {
    param (
        [PSCustomObject]$Selection
    )
    try {
        $Selection | Export-Csv -Path $selectionPath -NoTypeInformation -Force -ErrorAction Stop
        Write-Host "Choice saved to $selectionPath" -ForegroundColor Green
        return $true
    } catch {
        Write-Host "Unable to save choice to $selectionPath - $_" -ForegroundColor Red
        return $false
    }
}

# Load the choice saved by the select step and make sure its OU is still in the OU list
function Import-Selection {
    param (
        [array]$OUList
    )
    if (-not (Test-Path -Path $selectionPath -PathType Leaf)) {
        Write-Host "No saved choice at $selectionPath - run with -SelectOnly first" -ForegroundColor Red
        return
    }

    try {
        $selection = Import-Csv -Path $selectionPath -ErrorAction Stop | Select-Object -First 1
    } catch {
        Write-Host "Unable to read $selectionPath - $_" -ForegroundColor Red
        return
    }

    if ([string]::IsNullOrWhiteSpace($selection.NewName) -or [string]::IsNullOrWhiteSpace($selection.OUPath)) {
        Write-Host "Saved choice at $selectionPath is missing the NewName or OUPath" -ForegroundColor Red
        return
    }

    if ($OUList.OUPath -notcontains $selection.OUPath) {
        Write-Host "Saved OU is no longer in the OU list: $($selection.OUPath)" -ForegroundColor Red
        return
    }

    return $selection
}

# Build the credential from the service account BigFix passes in
function Get-JoinCredential {
    param (
        [string]$Domain
    )
    $securePassword = ConvertTo-SecureString -String $JoinPassword -AsPlainText -Force
    $userName = $JoinUser

    if ($userName -notmatch '[\\@]') {
        $userName = "$userName@$Domain"
    }

    return New-Object System.Management.Automation.PSCredential($userName, $securePassword)
}

# Make sure no computer object with this name is already in AD. The join would reuse an old one, so stop instead
function Test-NameAvailable {
    param (
        [string]$Name,
        [string]$Domain,
        [System.Management.Automation.PSCredential]$Credential
    )
    try {
        $password = $Credential.GetNetworkCredential().Password
        $root = New-Object System.DirectoryServices.DirectoryEntry -ArgumentList "LDAP://$Domain", $Credential.UserName, $password
        $searcher = New-Object System.DirectoryServices.DirectorySearcher -ArgumentList $root
        $searcher.Filter = "(&(objectClass=computer)(sAMAccountName=$Name`$))"
        $result = $searcher.FindOne()
    } catch {
        Write-Host "Unable to check AD for $Name - check the network connection and the service account: $_" -ForegroundColor Red
        return $false
    }

    if ($result) {
        $message = "$Name already exists in AD. Delete the old computer object, then run the domain join again."
        Write-Host $message -ForegroundColor Red
        Write-Host "  Old object: $($result.Properties['distinguishedname'][0])"
        # Join has no window, so pop the message up on the tech's screen too
        msg.exe * $message | Out-Null
        return $false
    }

    Write-Host "$Name is not in AD yet" -ForegroundColor Green
    return $true
}

# Rename and join in one shot, one restart covers both
function Join-DomainOU {
    param (
        [string]$Domain,
        [string]$OUPath,
        [string]$NewName,
        [System.Management.Automation.PSCredential]$Credential
    )

    $joinParams = @{
        DomainName  = $Domain
        OUPath      = $OUPath
        Credential  = $Credential
        Force       = $true
        ErrorAction = 'Stop'
    }

    if ($env:COMPUTERNAME -ne $NewName) {
        $joinParams.NewName = $NewName
    }

    try {
        Add-Computer @joinParams
        Write-Host "Joined $Domain as $NewName" -ForegroundColor Green
        return $true
    } catch {
        Write-Host "Failed to join the domain: $_" -ForegroundColor Red
        Write-Host ''
        Write-Host 'Common causes:' -ForegroundColor Yellow
        Write-Host '  - Wrong username/password, or the account is not allowed to join computers'
        Write-Host '  - The OUPath in the CSV is wrong, or the account has no rights to that OU'
        return $false
    }
}

# Close log and replace pass with stars
function Close-Log {
    try { Stop-Transcript -ErrorAction Stop | Out-Null } catch {}

    if ($JoinPassword -and (Test-Path -Path $logPath)) {
        try {
            $content = Get-Content -Path $logPath -Raw -ErrorAction Stop
            $content.Replace($JoinPassword, '********') | Set-Content -Path $logPath -Encoding UTF8 -ErrorAction Stop
        } catch {}
    }
}

# Close the log and exit with the given code. In select mode it waits for Enter on errors
function Exit-Script {
    param (
        [int]$Code = 0
    )
    if ($SelectOnly -and $Code -ne 0) {
        Write-Host ''
        Read-Host 'Press Enter to exit' | Out-Null
    }
    Close-Log
    exit $Code
}

#############
### START ###
#############

# Catch anything unexpected so the log still gets cleaned up and BigFix sees a failure
trap {
    Write-Host "Unexpected error: $_" -ForegroundColor Red
    Exit-Script -Code 1
}

try {
    New-Item -Path $logDir -ItemType Directory -Force -ErrorAction Stop | Out-Null
    Start-Transcript -Path $logPath -ErrorAction Stop | Out-Null
} catch {
    Write-Host "Unable to start log at $logPath - continuing without it" -ForegroundColor Yellow
}

Write-Host ''
Write-Host "---------- Domain Join by OU ($mode) ----------" -ForegroundColor Cyan

if (-not $CsvPath -or -not $DomainName) {
    Write-Host ''
    Write-Host 'Run with both -CsvPath and -DomainName.' -ForegroundColor Red
    Exit-Script -Code 1
}

if (-not $SelectOnly -and (-not $JoinUser -or -not $JoinPassword)) {
    Write-Host ''
    Write-Host 'Run with -SelectOnly, or with both -JoinUser and -JoinPassword.' -ForegroundColor Red
    Exit-Script -Code 1
}

$computerSystem = Get-CimInstance -ClassName Win32_ComputerSystem
if ($computerSystem.PartOfDomain) {
    Write-Host ''
    Write-Host "$env:COMPUTERNAME is already joined to $($computerSystem.Domain), nothing to do" -ForegroundColor Yellow
    Exit-Script -Code 0
}

$ouList = @(Import-OUList -Path $CsvPath)
if ($ouList.Count -eq 0) {
    Exit-Script -Code 1
}

if ($SelectOnly) {
    # Clear out any old choice so the join step can't pick up a stale one
    Remove-Item -Path $selectionPath -Force -ErrorAction SilentlyContinue

    $serialNumber = Get-SerialNumber

    # Pick an OU and review it. Answering n goes back to the menu
    do {
        $selectedOU = Select-OU -OUList $ouList
        if (-not $selectedOU) {
            Write-Host 'No OU selected, exiting' -ForegroundColor Yellow
            Exit-Script -Code 0
        }

        $newName = Get-NewComputerName -Prefix $selectedOU.Prefix -Serial $serialNumber

        Write-Host ''
        Write-Host '============== Review ==============' -ForegroundColor Cyan
        Write-Host "  Current Name: $env:COMPUTERNAME"
        Write-Host "  New Name:     $newName" -ForegroundColor Green
        Write-Host "  OU:           $($selectedOU.Name)"
        Write-Host "  OU Path:      $($selectedOU.OUPath)"
        Write-Host "  Domain:       $DomainName"
        Write-Host ''
        $confirm = Read-Host 'Continue? (Y/n)'
    } while ($confirm -imatch '^n(o)?$')

    $selection = [PSCustomObject]@{
        'Name' = $selectedOU.Name;
        'OUPath' = $selectedOU.OUPath;
        'NewName' = $newName
    }

    Write-Host ''
    if (Save-Selection -Selection $selection) {
        Write-Host 'The domain join will run next, and the machine will restart on its own when it is done.' -ForegroundColor Green
        Write-Host 'This window will close in 10 seconds.'
        Start-Sleep -Seconds 10
        Exit-Script -Code 0
    }
    Exit-Script -Code 1
}

# Everything from here on is the Join step which runs as system with no prompts
$selection = Import-Selection -OUList $ouList
if (-not $selection) {
    Exit-Script -Code 1
}
Write-Host ''
Write-Host "Using saved choice: $($selection.Name) -> $($selection.NewName)"

$credential = Get-JoinCredential -Domain $DomainName

# This also proves a domain controller can be reached and the service account works before anything changes
Write-Host ''
if (-not (Test-NameAvailable -Name $selection.NewName -Domain $DomainName -Credential $credential)) {
    Exit-Script -Code 1
}

Write-Host ''
Write-Host "Joining $DomainName as $($selection.NewName)"
$joined = Join-DomainOU -Domain $DomainName -OUPath $selection.OUPath -NewName $selection.NewName -Credential $credential
if (-not $joined) {
    Write-Host 'Process failed!' -ForegroundColor Red
    Exit-Script -Code 1
}

Remove-Item -Path $selectionPath -Force -ErrorAction SilentlyContinue

Write-Host ''
Write-Host 'Process completed successfully!' -ForegroundColor Green
Write-Host "  Log: $logPath" -ForegroundColor White
Write-Host 'Restarting in 60 seconds to finish the rename and domain join.' -ForegroundColor Yellow
shutdown.exe /r /t 60 /c "Joining the domain. This computer will restart in 1 minute."
Exit-Script -Code 0

