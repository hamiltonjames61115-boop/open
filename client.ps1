# client.ps1 - Robust Device Heartbeat Client
# Detects public IP (IPv4 and IPv6) via external services.
# Receives pending tickets from the server during check-ins.
# The script NEVER crashes - all errors are caught and handled safely.
# Run: powershell -ExecutionPolicy Bypass -File client.ps1

# Force TLS 1.2+ for maximum compatibility across PowerShell 2.0 to 7+
try {
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]'Tls12,Tls11,Tls'
} catch {}

# ============================================================================
#  CONFIGURATION
# ============================================================================
$SERVER_URL         = "http://localhost:3000"
$HEARTBEAT_INTERVAL = 10        # seconds between check-ins
$RETRY_DELAY        = 30        # seconds to wait after a failed check-in
$MAX_CONSEC_ERRORS  = 5         # errors before extending retry delay
$LOG_FILE           = Join-Path $PSScriptRoot "client.log"

# Public IP lookup services (tried in order, first success wins)
$PUBLIC_IP_SERVICES_V4 = @(
    "https://api.ipify.org",
    "https://ipv4.icanhazip.com",
    "https://checkip.amazonaws.com",
    "https://ipv4.seeip.org"
)
$PUBLIC_IP_SERVICES_V6 = @(
    "https://api64.ipify.org",
    "https://ipv6.icanhazip.com",
    "https://ipv6.seeip.org"
)

# ============================================================================
#  LOGGING
# ============================================================================
function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    try {
        $ts   = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
        $line = "[$ts] [$Level] $Message"
        Write-Host $line
        Add-Content -Path $LOG_FILE -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
    } catch {
        Write-Host "[WARN] Could not write to log file."
    }
}

# ============================================================================
#  NETWORK HELPERS (Public IP only)
# ============================================================================
function Invoke-FirstSuccess {
    param([string[]]$Urls, [int]$TimeoutSec = 5)
    foreach ($url in $Urls) {
        try {
            $resp = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec $TimeoutSec -ErrorAction Stop
            $val  = ($resp.Content).Trim()
            if ($val -match '^[\d\.:a-fA-F]+$') { return $val }
        } catch {}
    }
    return $null
}

function Get-PublicIPv4 {
    $ip = Invoke-FirstSuccess -Urls $PUBLIC_IP_SERVICES_V4
    if ($ip) { return $ip }
    return "Unavailable"
}

function Get-PublicIPv6 {
    $ip = Invoke-FirstSuccess -Urls $PUBLIC_IP_SERVICES_V6
    if ($ip -and $ip -match ":") { return $ip }
    return "None"
}

function Get-OSName {
    try {
        return (Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop).Caption.Trim()
    } catch {}
    try {
        return [System.Environment]::OSVersion.VersionString
    } catch {}
    return "Windows"
}

# ============================================================================
#  GATHER SYSTEM INFO
# ============================================================================
Write-Host ""
Write-Host "  Device Heartbeat Client"
Write-Host "  ----------------------------------------"

$HOSTNAME = try { $env:COMPUTERNAME } catch { "Unknown" }

Write-Host "  Detecting public IPv4..."
$PUBLIC_IP_V4 = Get-PublicIPv4

Write-Host "  Detecting public IPv6 (optional)..."
$PUBLIC_IP_V6 = Get-PublicIPv6

$OS_NAME  = Get-OSName
$PLATFORM = "Windows"

Write-Host ""
Write-Host "  Hostname    : $HOSTNAME"
Write-Host "  Public IPv4 : $PUBLIC_IP_V4"
Write-Host "  Public IPv6 : $PUBLIC_IP_V6"
Write-Host "  OS          : $OS_NAME"
Write-Host "  Server      : $SERVER_URL"
Write-Host "  Interval    : every $HEARTBEAT_INTERVAL seconds"
Write-Host "  Log file    : $LOG_FILE"
Write-Host "  ----------------------------------------"
Write-Host ""

Write-Log "Client started - Hostname=$HOSTNAME PublicIPv4=$PUBLIC_IP_V4 IPv6=$PUBLIC_IP_V6 OS=$OS_NAME"

# ============================================================================
#  STATE
# ============================================================================
$deviceToken    = $null
$deviceId       = $null
$checkInCount   = 0
$consecutiveErr = 0

# ============================================================================
#  MAIN HEARTBEAT LOOP
# ============================================================================
while ($true) {

    # Refresh public IP periodically
    if ($checkInCount -gt 0 -and ($checkInCount % 60) -eq 0) {
        try {
            $newIP = Get-PublicIPv4
            if ($newIP -ne "Unavailable" -and $newIP -ne $PUBLIC_IP_V4) {
                Write-Log "Public IP updated: $PUBLIC_IP_V4 -> $newIP"
                $PUBLIC_IP_V4 = $newIP
            }
        } catch {}
    }

    # Build URL
    try {
        $sep  = [char]38
        $qH   = [System.Uri]::EscapeDataString($HOSTNAME)
        $qO   = [System.Uri]::EscapeDataString($OS_NAME)
        $qPl  = [System.Uri]::EscapeDataString($PLATFORM)
        $qPV4 = [System.Uri]::EscapeDataString($PUBLIC_IP_V4)
        $qPV6 = [System.Uri]::EscapeDataString($PUBLIC_IP_V6)

        $path = "/api/hey-i-am-up?hostname=$qH" + $sep + "os=$qO" + $sep + "platform=$qPl" + $sep + "public_ip=$qPV4" + $sep + "public_ipv6=$qPV6"
        $uri  = [System.Uri]("$SERVER_URL$path")
    } catch {
        Write-Log "URL build error: $($_.Exception.Message)" "ERROR"
        Start-Sleep -Seconds $RETRY_DELAY
        continue
    }

    # Send heartbeat
    try {
        $response = Invoke-RestMethod -Uri $uri -Method Get -TimeoutSec 8 -ErrorAction Stop

        if ($null -eq $response) {
            throw "Server returned null response"
        }

        if ($response.success -eq $true) {
            $checkInCount++
            $consecutiveErr = 0

            if (-not $deviceId) {
                $deviceId    = $response.device.id
                $deviceToken = $response.token
                $short       = $deviceToken.Substring(0, [Math]::Min(40, $deviceToken.Length))
                Write-Log "Registered successfully - Device ID: $deviceId"
                Write-Log "Device JWT (30d): $short..."
            }

            # Check if there are pending tickets assigned to this device
            if ($response.tickets -and $response.tickets.Count -gt 0) {
                $count = $response.tickets.Count
                $titles = ($response.tickets | ForEach-Object { $_.title }) -join '; '
                $ticketMsg = " [Pending tickets: $count -> $titles]"

                Write-Log "Check-in #$checkInCount OK$ticketMsg"
                Write-Log "Pausing heartbeat loop to process $count pending ticket(s)..." "INFO"

                # Process tickets sequentially outside the heartbeat check-in
                foreach ($ticket in $response.tickets) {
                    $tId   = $ticket.id
                    $tDesc = $ticket.description

                    try {
                        $jsonDetails = $ticket | ConvertTo-Json -Compress -Depth 5
                        Write-Log "Ticket Details (ID: $tId): $jsonDetails" "TICKET"
                    } catch {
                        Write-Log "Ticket Details (ID: $tId): Title='$($ticket.title)' Description='$tDesc'" "TICKET"
                    }

                    if ($tDesc) {
                        Write-Log "Executing Ticket Action in PowerShell..." "ACTION"

                        # Execute script safely across all PowerShell versions (PS 2.0 - 7+)
                        $execResult = try {
                            $sb = [ScriptBlock]::Create($tDesc)
                            $res = & $sb 2>&1
                            if ($res) {
                                ($res | ForEach-Object { $_.ToString() }) -join "`n"
                            } else {
                                "(Script executed successfully with no direct output)"
                            }
                        } catch {
                            "Execution Error: $($_.Exception.Message)"
                        }

                        Write-Host ">>> POWERSHELL OUTPUT:`n$execResult"
                        $actionText = "[ACTION] Executed Script: $($ticket.title)`n[OUTPUT]`n$execResult"

                        if ($deviceToken) {
                            try {
                                $ticketUri = "$SERVER_URL/api/client/tickets/$tId"
                                $headers = @{
                                    "Authorization" = "Bearer $deviceToken"
                                    "Content-Type"  = "application/json"
                                }
                                $bodyObj = @{
                                    completed = $true
                                    response  = $actionText
                                } | ConvertTo-Json

                                Write-Log "Submitting ticket response to server: $ticketUri" "INFO"
                                $patchResp = Invoke-RestMethod -Uri $ticketUri -Method Patch -Headers $headers -Body $bodyObj -TimeoutSec 10 -ErrorAction Stop

                                if ($patchResp -and $patchResp.success -eq $true) {
                                    Write-Log "Server response 200 OK - Ticket $tId completed successfully." "SUCCESS"
                                } else {
                                    Write-Log "Server returned non-success response for ticket $tId" "WARN"
                                }
                            } catch {
                                Write-Log "Could not update ticket $tId status: $($_.Exception.Message)" "WARN"
                            }
                        }
                    }
                }

                Write-Log "Ticket processing complete. Resuming heartbeat loop." "INFO"
            } else {
                $ticketMsg = " [No tickets]"
                Write-Log "Check-in #$checkInCount OK$ticketMsg"
            }

        } else {
            $consecutiveErr++
            Write-Log "Server returned success=false" "WARN"
        }
    } catch [System.Net.WebException] {
        $consecutiveErr++
        $status = ""
        if ($_.Exception.Response) {
            $status = " (HTTP $([int]$_.Exception.Response.StatusCode))"
        }
        Write-Log "Network error$status : $($_.Exception.Message)" "ERROR"

    } catch [System.TimeoutException] {
        $consecutiveErr++
        Write-Log "Request timed out after 8s" "ERROR"

    } catch {
        $consecutiveErr++
        Write-Log "Unexpected error: $($_.Exception.GetType().Name) - $($_.Exception.Message)" "ERROR"
    }

    # Adaptive back-off
    if ($consecutiveErr -ge $MAX_CONSEC_ERRORS) {
        $sleep = $RETRY_DELAY
        Write-Log "$consecutiveErr consecutive errors - backing off ${sleep}s" "WARN"
    } else {
        $sleep = $HEARTBEAT_INTERVAL
    }

    try { Start-Sleep -Seconds $sleep } catch {}
}
