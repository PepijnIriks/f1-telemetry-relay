# =====================================================================================================
#  F1 telemetry collector - set up the game PC (F1 rig) in one go.  Start it with setup-rig.bat.
#
#  Safe to run again: every step checks first and only changes what is missing.
#    1. Windows settings for the Educloud VPN (L2TP/IPsec behind a router + the stronger encryption)
#       -> needs ONE restart the first time; after the restart double-click setup-rig.bat again
#    2. removes the old Azure firewall task of the relay (Azure is no longer used)
#    3. the VPN connection F1-EduCloud-LAN for all users of this PC (asks the pre-shared key once)
#    4. connects the VPN (asks you to log in once with the VPN user of the rig, f1rig)
#    5. tests that the database pg-01 (10.1.1.20:5432) can be reached through the VPN
#    6. offers to start the collector (a test run without the game, or the real thing); setup-rig.bat
#       starts it after this window closes, as the normal Windows user
#  Nothing secret is stored in this folder: the pre-shared key lives in Windows, the database login in the
#  Windows Credential Manager (start.bat asks for it the first time).
# =====================================================================================================
$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $PSScriptRoot

$VpnServer = '145.220.72.237'          # public IP of the LAN network in Educloud (Network > Public IP addresses)
$VpnRoute  = '10.1.1.0/24'             # LAN: pg-01 is 10.1.1.20 there
$DbHost    = '10.1.1.20'
$DbPort    = 5432
$OldTask   = 'F1 relay - Azure firewall'

function Say($text)  { Write-Host ''; Write-Host "== $text" -ForegroundColor Green }
function Ok($text)   { Write-Host "   [OK] $text" -ForegroundColor Green }
function Warn($text) { Write-Host "   [!]  $text" -ForegroundColor Yellow }
function Bad($text)  { Write-Host "   [X]  $text" -ForegroundColor Red }
function Ask($text)  { (Read-Host "   $text (y/n)").Trim().ToLower() -eq 'y' }
function Done($code) { Write-Host ''; Read-Host 'Press Enter to close'; exit $code }
trap { Bad "Unexpected error: $($_.Exception.Message)"; Write-Host '        Send a photo of this window to the infra team.'; Done 1 }

# Setting from config\config.env (same name start.bat uses)
$VpnName = 'F1-EduCloud-LAN'
$cfg = Join-Path $PSScriptRoot 'config\config.env'
if (Test-Path $cfg) {
    foreach ($line in Get-Content $cfg) { if ($line -match '^VPN_NAME=(.+)$') { $VpnName = $Matches[1].Trim() } }
}

Write-Host ''
Write-Host 'F1 rig setup - Educloud VPN + collector' -ForegroundColor Cyan
Write-Host "Folder: $PSScriptRoot"

# ------------------------------------------------------------------------------------------------- 0. admin
$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $admin) {
    Bad 'This needs administrator rights (Windows settings and a VPN for all users).'
    Write-Host '   Start it with setup-rig.bat: Windows then asks for them.'
    Done 1
}

# ------------------------------------------------------------------------------------------------- 1. registry
Say '1/6  Windows settings for the VPN'
$needRestart = $false
$keys = @(
    @{ Path = 'HKLM:\SYSTEM\CurrentControlSet\Services\PolicyAgent'; Name = 'AssumeUDPEncapsulationContextOnSendRule'; Value = 2;
       Why = 'L2TP/IPsec behind a router (otherwise error 809)' },
    @{ Path = 'HKLM:\SYSTEM\CurrentControlSet\Services\RasMan\Parameters'; Name = 'NegotiateDH2048_AES256'; Value = 1;
       Why = 'the encryption the Educloud VPN asks for (otherwise error 789)' }
)
foreach ($k in $keys) {
    $now = (Get-ItemProperty -Path $k.Path -Name $k.Name -ErrorAction SilentlyContinue).($k.Name)
    if ($now -eq $k.Value) { Ok "$($k.Name) = $($k.Value)" }
    else {
        if (-not (Test-Path $k.Path)) { New-Item -Path $k.Path -Force | Out-Null }
        New-ItemProperty -Path $k.Path -Name $k.Name -Value $k.Value -PropertyType DWord -Force | Out-Null
        Warn "$($k.Name) set to $($k.Value): $($k.Why)"
        $needRestart = $true
    }
}
if ($needRestart) {
    Write-Host ''
    Warn 'Windows only uses these settings after a restart.'
    Write-Host '   After the restart: double-click setup-rig.bat again, it continues from here.'
    if (Ask 'Restart now?') { Restart-Computer -Force }
    Done 0
}

# ------------------------------------------------------------------------------------------------- 2. old Azure task
Say '2/6  Old Azure parts of the relay'
$task = Get-ScheduledTask -TaskName $OldTask -ErrorAction SilentlyContinue
if ($task) { Unregister-ScheduledTask -TaskName $OldTask -Confirm:$false; Ok "Removed the scheduled task '$OldTask'" }
else { Ok 'No old Azure task' }

# ------------------------------------------------------------------------------------------------- 3. VPN connection
Say "3/6  VPN connection '$VpnName' ($VpnServer)"
function Read-Psk {
    Write-Host '   Pre-shared key: Educloud > Network > Public IP addresses > 145.220.72.237 > VPN.'
    Write-Host '   (Paste it with a right-click; it is not shown.)'
    $sec = Read-Host '   Pre-shared key' -AsSecureString
    $ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr).Trim() }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr) }
}
$vpn = Get-VpnConnection -AllUserConnection -Name $VpnName -ErrorAction SilentlyContinue
$mine = Get-VpnConnection -Name $VpnName -ErrorAction SilentlyContinue
if ($mine -and -not $vpn) {
    Warn "There is a '$VpnName' for this Windows user only; a new one for all users replaces it."
    if ($mine.ConnectionStatus -eq 'Connected') { rasdial $VpnName /disconnect | Out-Null }
    Remove-VpnConnection -Name $VpnName -Force
}
if ($vpn -and $vpn.ServerAddress -ne $VpnServer) {
    Warn "'$VpnName' points to $($vpn.ServerAddress); made again for $VpnServer."
    if ($vpn.ConnectionStatus -eq 'Connected') { rasdial $VpnName /disconnect | Out-Null }
    Remove-VpnConnection -AllUserConnection -Name $VpnName -Force
    $vpn = $null
}
if (-not $vpn) {
    $psk = Read-Psk
    if (-not $psk) { Bad 'No pre-shared key given.'; Done 1 }
    Add-VpnConnection -AllUserConnection -Name $VpnName -ServerAddress $VpnServer -TunnelType L2tp -L2tpPsk $psk `
        -AuthenticationMethod MSChapv2 -EncryptionLevel Required -SplitTunneling -RememberCredential -Force
    Remove-Variable psk
    Ok "Made '$VpnName' (L2TP/IPsec, split tunneling: only Educloud goes through the VPN)"
} else {
    Ok "'$VpnName' exists"
    if (-not $vpn.SplitTunneling) {
        Set-VpnConnection -AllUserConnection -Name $VpnName -SplitTunneling $true
        Ok 'Split tunneling switched on (normal internet keeps working)'
    }
    if ($vpn.ConnectionStatus -ne 'Connected' -and (Ask 'Enter the pre-shared key again (only when it changed or error 789)?')) {
        $psk = Read-Psk
        Set-VpnConnection -AllUserConnection -Name $VpnName -L2tpPsk $psk -Force
        Remove-Variable psk
        Ok 'Pre-shared key changed'
    }
}
$vpn = Get-VpnConnection -AllUserConnection -Name $VpnName
if (-not ($vpn.Routes.DestinationPrefix -contains $VpnRoute)) {
    Add-VpnConnectionRoute -AllUserConnection -ConnectionName $VpnName -DestinationPrefix $VpnRoute
}
Ok "Route $VpnRoute goes through the VPN"

# ------------------------------------------------------------------------------------------------- 4. connect
Say '4/6  Connect the VPN'
function Test-Vpn { (Get-VpnConnection -AllUserConnection -Name $VpnName).ConnectionStatus -eq 'Connected' }
if (-not (Test-Vpn)) {
    rasdial $VpnName | Out-Null                   # works when Windows already knows the VPN user
    Start-Sleep -Seconds 2
}
if (-not (Test-Vpn)) {
    Write-Host '   Log in once by hand, then Windows remembers it and start.bat connects by itself:'
    Write-Host "     Settings opens > VPN > $VpnName > Connect"
    Write-Host '     User name: f1rig   Password: the VPN password of the rig (Educloud > Network > VPN Users)'
    Start-Process 'ms-settings:network-vpn'
    Write-Host '   Waiting for the connection (max. 3 minutes)' -NoNewline
    $until = (Get-Date).AddMinutes(3)
    while (-not (Test-Vpn) -and (Get-Date) -lt $until) { Start-Sleep -Seconds 3; Write-Host '.' -NoNewline }
    Write-Host ''
}
if (Test-Vpn) { Ok "'$VpnName' is connected" }
else {
    Bad 'The VPN is not connected. Error numbers: 809 = network blocks the VPN (try a phone hotspot),'
    Write-Host '        789 = pre-shared key wrong, 691 = VPN user or password wrong. Then run setup-rig.bat again.'
    Write-Host '        Plan B: race anyway; start.bat keeps the data in data\spool and sends it later.'
    Done 1
}

# ------------------------------------------------------------------------------------------------- 5. database
Say "5/6  Database pg-01 ($DbHost`:$DbPort)"
$t = Test-NetConnection $DbHost -Port $DbPort -WarningAction SilentlyContinue
if ($t.TcpTestSucceeded) { Ok 'The database can be reached through the VPN' }
else {
    Bad "No answer from $DbHost`:$DbPort. Disconnect and connect the VPN once and run setup-rig.bat again;"
    Write-Host '        still nothing: the infra team checks pg-01 (docs\EDUCLOUD.md).'
    Done 1
}

# ------------------------------------------------------------------------------------------------- 6. start
Say '6/6  Ready'
Write-Host '   In F1 22: Settings > Telemetry Settings: UDP Telemetry On, UDP Broadcast Mode Off,'
Write-Host '   UDP IP Address 127.0.0.1, UDP Port 20777, UDP Send Rate 20 Hz or higher, UDP Format 2022.'
Write-Host ''
Write-Host '   The first start asks the database login: the line that starts with postgresql://'
Write-Host '   (on pg-01: sudo bash install-educloud.sh --show). It goes into the Windows Credential Manager.'
Write-Host ''
Write-Host '   1 = test run without the game (fake laps, driver TEST, stored in the database)'
Write-Host '   2 = start the collector for real'
Write-Host '   Enter = stop here'
$choice = (Read-Host '   Choice').Trim()
# setup-rig.bat starts the collector after this window closes: as the normal Windows user, not as administrator
# (the database login in the Credential Manager belongs to the user that runs the collector)
New-Item -ItemType Directory -Force -Path (Join-Path $PSScriptRoot 'data') | Out-Null
Set-Content -Path (Join-Path $PSScriptRoot 'data\setup-choice.txt') -Value $choice -Encoding Ascii
Write-Host ''
Write-Host '   Check on the admin panel (laptop with the VPN): https://10.1.1.10/admin/ - the status turns green.'
Done 0
