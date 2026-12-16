<#
.SYNOPSIS
    Creates a service account that can read items in the vaults you pick.

.DESCRIPTION
    Run it with -Name and a CSV of vaults, and it creates a service account with read_items
    access to each one. The CSV only needs a vaultName or vaultUUID column (name, vault, id and
    uuid work too, in any case). If it has an include column, only rows set to yes are used. The
    vault_access_report.csv from shared_vaults_permissions_mapping.ps1 works as is.

    If you don't have a CSV yet, -ListVaults writes every vault you can see to
    service_account_vaults.csv next to this script, with include set to yes. Delete the rows you
    don't want, or set include to no, then run it with -Name.

    A service account can have up to 200 vaults. Its vault access can't be changed once it's
    created, so the script stops if any row in the CSV doesn't match a vault, and asks before
    creating anything. Only regular vaults can be used, so Private, Personal and Employee vaults,
    the default Shared vault, and vaults transferred from people who were removed (type TRANSFER)
    are left out.

    The token is shown once on screen and never written to disk or the logs, so save it in
    1Password straight away. Every run writes audit.log and errors.log to
    logs\service_account_<timestamp>\.

.PARAMETER ListVaults
    Write the CSV of vaults and stop.

.PARAMETER Name
    The name for the new service account.

.PARAMETER File
    The CSV of vaults to read, or to write with -ListVaults. Defaults to
    service_account_vaults.csv next to this script.

.PARAMETER ExpiresIn
    How long the token lasts, like 90d, 12h or 2w. Leave it out and the token doesn't expire.

.PARAMETER Account
    The 1Password account to use (sign-in address or shorthand), if you're signed in to more
    than one.

.PARAMETER Yes
    Create it without asking. Needed when not running in a terminal.

.PARAMETER DryRun
    Check the CSV and show what would be created, without creating.

.PARAMETER OpDebug
    For tracking down a failed create. Logs each vault's type, item count and dates to
    audit.log, and runs the create with op's --debug flag. That output goes in op_debug.log, but
    only if the create fails, so the token never ends up in it.

.EXAMPLE
    ./create_read_service_account.ps1 -Name "Migration reader" -File my-vaults.csv -DryRun

    Checks my-vaults.csv and shows what would be created.

.EXAMPLE
    ./create_read_service_account.ps1 -ListVaults

    Writes every vault you can see to service_account_vaults.csv, ready to edit.

.EXAMPLE
    ./create_read_service_account.ps1 -Name "Migration reader" -ExpiresIn 30d

    Creates the service account with read access to the vaults set to yes, with a token that
    expires in 30 days.

.NOTES
    Requires PowerShell 7 or later and the 1Password CLI v2.25 or later, signed in as an Owner.
#>
#Requires -Version 7.0
[CmdletBinding(DefaultParameterSetName = "Create")]
param(
    [Parameter(Mandatory, ParameterSetName = "List")]
    [switch]$ListVaults,

    [Parameter(Mandatory, ParameterSetName = "Create")]
    [string]$Name,

    [string]$File = (Join-Path $PSScriptRoot "service_account_vaults.csv"),

    [Parameter(ParameterSetName = "Create")]
    [string]$ExpiresIn,

    [string]$Account,

    [Parameter(ParameterSetName = "Create")]
    [switch]$Yes,

    [Parameter(ParameterSetName = "Create")]
    [switch]$DryRun,

    [Parameter(ParameterSetName = "Create")]
    [switch]$OpDebug
)

$ErrorActionPreference = "Stop"
$CsvColumns = @("include", "vaultName", "vaultUUID")
$MaxVaults = 200
$Permission = "read_items"
$CreateTimeoutSeconds = 120
$Threads = 10
$YesValues = @("yes", "y", "true", "1", "x")
$ColumnNames = [ordered]@{
    include   = @("include")
    vaultName = @("vaultname", "name", "vault")
    vaultUUID = @("vaultuuid", "vaultid", "uuid", "id")
}

$OpConfig = @{
    Account         = $Account
    MaxRetries      = 3
    TimeoutSeconds  = 30
    PermanentErrors = @("does not have access", "not found", "isn't a vault", "not authorized",
                        "no accounts for filter")
}

$IsTty = -not [Console]::IsOutputRedirected
$UseColor = $IsTty -and -not $env:NO_COLOR
$Bold, $Dim, $Red, $Green, $Yellow, $Cyan, $Reset = if ($UseColor) {
    "`e[1m", "`e[2m", "`e[91m", "`e[92m", "`e[93m", "`e[96m", "`e[0m"
} else { "", "", "", "", "", "", "" }

$RunStarted = Get-Date
$LogsDir = Join-Path $PSScriptRoot "logs" "service_account_$($RunStarted.ToString('yyyy-MM-dd_HH-mm-ss'))"
$AuditPath = Join-Path $LogsDir "audit.log"
$ErrorsPath = Join-Path $LogsDir "errors.log"
$DebugPath = Join-Path $LogsDir "op_debug.log"
$script:ErrorCount = 0


# Runs an op command, retrying up to MaxRetries times unless the error won't go away
function Invoke-Op {
    param([string[]]$Arguments, [string]$What, [hashtable]$Config)
    $err = ""
    $retries = [System.Collections.Generic.List[object]]::new()
    for ($attempt = 0; $attempt -le $Config.MaxRetries; $attempt++) {
        try {
            $psi = [System.Diagnostics.ProcessStartInfo]::new("op")
            foreach ($arg in $Arguments) { $psi.ArgumentList.Add($arg) }
            # op --version doesn't take --account, and fails with "unknown command" if it's given one
            if ($Config.Account -and $Arguments[0] -ne "--version") { $psi.ArgumentList.Add("--account"); $psi.ArgumentList.Add($Config.Account) }
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.UseShellExecute = $false
            $process = [System.Diagnostics.Process]::Start($psi)
            $stdout = $process.StandardOutput.ReadToEndAsync()
            $stderr = $process.StandardError.ReadToEndAsync()
            if (-not $process.WaitForExit($Config.TimeoutSeconds * 1000)) {
                $process.Kill($true)
                $err = "timed out after $($Config.TimeoutSeconds)s"
            } elseif ($process.ExitCode -eq 0) {
                return [pscustomobject]@{ Ok = $true; Out = $stdout.Result; Err = ""; Retries = $retries }
            } else {
                $err = $stderr.Result.Trim() -replace '^\[ERROR\]\s*(\d{4}/\d\d/\d\d \d\d:\d\d:\d\d\s*)?', ''
            }
        } catch {
            $err = $_.Exception.Message
        }
        $permanent = $Config.PermanentErrors | Where-Object { $err.ToLower().Contains($_) }
        if ($attempt -eq $Config.MaxRetries -or $permanent) { break }
        $retries.Add([pscustomobject]@{ Status = "RETRY $($attempt + 1)/$($Config.MaxRetries)"; What = $What; Err = $err })
        Start-Sleep -Seconds ([math]::Pow(2, $attempt))
    }
    return [pscustomobject]@{ Ok = $false; Out = ""; Err = $err; Retries = $retries }
}


# Turns op's JSON output into a list, treating empty output as an empty list
function ConvertFrom-OpJson {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return @() }
    return @($Text | ConvertFrom-Json | Where-Object { $null -ne $_ })   # op prints null for an empty list
}


# Prints a section heading
function Write-Heading {
    param([string]$Title)
    Write-Host "`n$Bold$Title$Reset"
}


# Prints a label and value lined up with the rest of the section
function Write-Field {
    param([string]$Label, $Value)
    Write-Host ("  {0,-22} {1}" -f $Label, $Value)
}


# Writes a timestamped line to the audit log
function Write-Audit {
    param([string]$Message)
    if (Test-Path $AuditPath) {
        Add-Content -Path $AuditPath -Value ("{0}  {1}" -f (Get-Date -Format "HH:mm:ss"), $Message) -Encoding utf8
    }
}


# Writes a timestamped entry to the error log
function Write-ErrorLog {
    param([string]$Status, [string]$Subject, [string]$Detail = "")
    if ($Status -in @("FAILED", "STOPPED")) { $script:ErrorCount++ }
    if (-not (Test-Path $ErrorsPath)) { return }
    $lines = @("{0}  {1,-12} {2}" -f (Get-Date -Format "HH:mm:ss"), $Status, $Subject)
    if ($Detail) { $lines += (" " * 24) + $Detail }
    Add-Content -Path $ErrorsPath -Value $lines -Encoding utf8
}


# Records the retries an op command needed
function Write-Retries {
    param($Retries)
    foreach ($r in $Retries) { Write-ErrorLog $r.Status $r.What $r.Err }
}


# Prints an error, notes it in the error log if there is one, and stops the script
function Stop-Script {
    param([string]$Message)
    $lines = $Message -split "`n"
    Write-ErrorLog "STOPPED" $lines[0] (($lines | Select-Object -Skip 1) -join " ")
    [Console]::Error.WriteLine("$Red$Message$Reset")
    exit 1
}


# Looks up each vault and logs its type, item count and dates, to help spot an odd one
function Write-VaultDetails {
    param($Vaults)
    Write-Host "  ${Dim}Looking up $($Vaults.Count) vaults for the log...$Reset"
    Write-Audit "Vault details (name, ID, type, items, created, updated):"
    foreach ($v in $Vaults) {
        $r = Invoke-Op -Arguments @("vault", "get", $v.id, "--format=json") -What "get vault $($v.name)" -Config $OpConfig
        Write-Retries $r.Retries
        if (-not $r.Ok) { Write-Audit "  $($v.name) ($($v.id))  couldn't look up: $($r.Err)"; continue }
        $d = $r.Out | ConvertFrom-Json
        $created, $updated = $d.created_at, $d.updated_at | ForEach-Object {
            if ($_ -is [datetime]) { $_.ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ") } else { $_ }
        }
        Write-Audit "  $($v.name) ($($v.id))  type=$($d.type)  items=$($d.items)  created=$created  updated=$updated"
    }
}


# Runs the create once, with op's --debug output when asked, and only keeps that output if it failed
function Invoke-CreateServiceAccount {
    param([string[]]$Arguments, [bool]$WithDebug)
    $all = if ($WithDebug) { @("--debug") + $Arguments } else { $Arguments }
    try {
        $psi = [System.Diagnostics.ProcessStartInfo]::new("op")
        foreach ($arg in $all) { $psi.ArgumentList.Add($arg) }
        if ($OpConfig.Account) { $psi.ArgumentList.Add("--account"); $psi.ArgumentList.Add($OpConfig.Account) }
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.UseShellExecute = $false
        $process = [System.Diagnostics.Process]::Start($psi)
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($CreateTimeoutSeconds * 1000)) {
            $process.Kill($true)
            return [pscustomobject]@{ Ok = $false; Out = ""; Err = "timed out after ${CreateTimeoutSeconds}s" }
        }
    } catch {
        return [pscustomobject]@{ Ok = $false; Out = ""; Err = $_.Exception.Message }
    }
    if ($process.ExitCode -eq 0) { return [pscustomobject]@{ Ok = $true; Out = $stdout.Result; Err = "" } }
    $text = $stderr.Result
    if ($WithDebug) { Set-Content -Path $DebugPath -Value $text -Encoding utf8 -NoNewline }
    $lines = @($text -split "`r?`n" | Where-Object { $_.Trim() })
    $errors = @($lines | Where-Object { $_.StartsWith("[ERROR]") })
    $last = if ($errors) { $errors[-1] } elseif ($lines) { $lines[-1] } else { "" }
    $reason = $last.Trim() -replace '^\[ERROR\]\s*(\d{4}/\d\d/\d\d \d\d:\d\d:\d\d\s*)?', ''
    return [pscustomobject]@{ Ok = $false; Out = ""; Err = $reason }
}


# Lists the chosen vaults whose ID shows up in op's error or warning lines. Names aren't used since
# a vault called something like "Service Account" would match the error text itself
function Find-VaultsInError {
    param($Vaults, [string]$Text)
    $lowered = $Text.ToLower()
    return @($Vaults | Where-Object { $lowered.Contains($_.id.ToLower()) })
}


# Shows a path relative to here when it's under here, otherwise in full
function Format-NicePath {
    param([string]$Path)
    $rel = [System.IO.Path]::GetRelativePath((Get-Location).Path, $Path)
    if ($rel.StartsWith("..")) { return $Path } else { return $rel }
}


# Stops early unless the CLI is at least version 2.25
function Assert-CliVersion {
    $r = Invoke-Op -Arguments @("--version") -What "check the CLI version" -Config $OpConfig
    if (-not $r.Ok) { Stop-Script "Couldn't check the 1Password CLI version: $($r.Err)" }
    try {
        $major, $minor = $r.Out.Trim().Split(".")[0..1] | ForEach-Object { [int]$_ }
    } catch {
        Stop-Script "Couldn't read the 1Password CLI version: $($r.Out.Trim())"
    }
    if ($major -ne 2 -or $minor -lt 25) {
        Stop-Script "Requires 1Password CLI v2.25 or higher. See https://developer.1password.com/docs/cli/get-started."
    }
    return $r.Out.Trim()
}


# Shows who we're running as, and stops if the CLI isn't signed in as a person
function Show-Header {
    param([string]$CliVersion, [string]$Mode)
    $r = Invoke-Op -Arguments @("whoami", "--format=json") -What "whoami" -Config $OpConfig
    if (-not $r.Ok) { Stop-Script "Not signed in to 1Password ($($r.Err)). Run op signin first." }
    $me = $r.Out | ConvertFrom-Json
    if ("$($me.user_type)".ToUpper() -eq "SERVICE_ACCOUNT") {
        Stop-Script "The CLI is using a service account token (OP_SERVICE_ACCOUNT_TOKEN).`nUnset it and sign in as an Owner to create service accounts."
    }
    $title = "Read only service account"
    $line = "─" * ($title.Length + 4)
    Write-Host "`n$Cyan╭$line╮$Reset`n$Cyan│$Reset  $Bold$title$Reset  $Cyan│$Reset`n$Cyan╰$line╯$Reset"
    Write-Host ("  $Dim{0,-11}$Reset{1}" -f "Account", ($me.url -replace '^https://', '').TrimEnd("/"))
    Write-Host ("  $Dim{0,-11}$Reset{1}" -f "Signed in", $me.email)
    Write-Host ("  $Dim{0,-11}$Reset{1}" -f "CLI", $CliVersion)
    Write-Host ("  $Dim{0,-11}$Reset$(if ($Mode -eq 'Create') { $Green } else { $Yellow }){1}$Reset" -f "Mode", $Mode)
    return $me
}


# Starts both logs so they exist even if the run stops early
function Start-Logs {
    param($Me, [string]$Mode)
    New-Item -ItemType Directory -Path $LogsDir -Force | Out-Null
    $header = @("Read only service account ($Mode)", "Started    $($RunStarted.ToString('yyyy-MM-dd HH:mm:ss'))",
                "Signed in  $($Me.email)", "Account    $($Me.url)", "")
    Set-Content -Path $AuditPath -Value $header -Encoding utf8
    Set-Content -Path $ErrorsPath -Value $header -Encoding utf8
}


# Lists every vault we can see, with and without the manage_vault filter so none are missed
function Get-AllVaults {
    $vaults = [ordered]@{}
    foreach ($extra in @(@(), @("--permission=manage_vault"))) {
        $r = Invoke-Op -Arguments (@("vault", "list", "--format=json") + $extra) -What "list vaults" -Config $OpConfig
        Write-Retries $r.Retries
        if (-not $r.Ok) { Stop-Script "Couldn't list vaults: $($r.Err)" }
        foreach ($v in ConvertFrom-OpJson $r.Out) { $vaults[$v.id] = $v }
    }
    return @($vaults.Values | Sort-Object { $_.name.ToLower() })
}


# Looks up each vault's type 10 at a time and splits out the ones a service account can't use
function Split-ByType {
    param($Vaults)
    $ordered = @($Vaults)
    Write-Host "  ${Dim}Checking the type of $($ordered.Count) vaults...$Reset" -NoNewline:$IsTty

    $opDef = ${function:Invoke-Op}.ToString()
    $config = $OpConfig
    $results = @($ordered | Where-Object { -not $_.type } | ForEach-Object -ThrottleLimit $Threads -Parallel {
        ${function:Invoke-Op} = $using:opDef
        $r = Invoke-Op -Arguments @("vault", "get", $_.id, "--format=json") -What "get vault $($_.name)" -Config $using:config
        $kind = if ($r.Ok) { "$(($r.Out | ConvertFrom-Json).type)".ToUpper() } else { "" }
        [pscustomobject]@{ Id = $_.id; Name = $_.name; Type = $kind; Result = $r }
    })
    if ($IsTty) { Write-Host "`r`e[K" -NoNewline }

    $types = @{}
    foreach ($v in $ordered) { if ($v.type) { $types[$v.id] = "$($v.type)".ToUpper() } }
    foreach ($res in $results) {
        Write-Retries $res.Result.Retries
        if (-not $res.Result.Ok) { Write-ErrorLog "FAILED" "get vault $($res.Name)" $res.Result.Err }
        $types[$res.Id] = $res.Type
    }

    $usable = [System.Collections.Generic.List[object]]::new()
    $builtIn = [System.Collections.Generic.List[object]]::new()
    foreach ($v in $ordered) {
        $kind = $types[$v.id]
        $entry = [pscustomobject]@{ id = $v.id; name = $v.name; type = $kind }
        if ($kind -in @("USER_CREATED", "")) { $usable.Add($entry) } else { $builtIn.Add($entry) }
    }
    return [pscustomobject]@{ Usable = $usable; BuiltIn = $builtIn }
}


# Writes the vaults to the CSV with include set to yes, ready to edit
function Write-VaultCsv {
    param([string]$Path, $Vaults)
    $Vaults | ForEach-Object { [pscustomobject]@{ include = "yes"; vaultName = $_.name; vaultUUID = $_.id } } |
        Export-Csv -Path $Path -NoTypeInformation -Encoding utf8BOM -UseQuotes AsNeeded
    if (-not $Vaults) { Set-Content -Path $Path -Value ($CsvColumns -join ",") -Encoding utf8BOM }
}


# Lowercases a header and drops spaces, underscores and dashes
function ConvertTo-HeaderKey {
    param([string]$Header)
    return ($Header.ToLower() -replace '[\s_-]', '')
}


# Works out which CSV column is which, ignoring case, spaces and underscores
function Find-Columns {
    param([string[]]$Headers)
    $found = @{}
    foreach ($header in $Headers) {
        $key = ConvertTo-HeaderKey $header
        foreach ($column in $ColumnNames.Keys) {
            if ($key -in $ColumnNames[$column] -and -not $found.ContainsKey($column)) { $found[$column] = $header }
        }
    }
    return $found
}


# Reads the CSV and returns the rows to use, which is every row unless there's an include column
function Read-VaultCsv {
    param([string]$Path)
    if (-not (Test-Path $Path)) { Stop-Script "Can't find $Path. Point -File at your CSV, or run with -ListVaults to make one." }
    $data = @(Import-Csv -Path $Path -Encoding utf8)
    $headerLine = (Get-Content -Path $Path -TotalCount 1 -Encoding utf8) -replace "^\uFEFF", ""
    $headers = if ($headerLine) { @(($headerLine | ConvertFrom-Csv -Header (1..200)).PSObject.Properties.Value | Where-Object { $_ }) } else { @() }
    $columns = Find-Columns -Headers $headers
    if (-not $columns.ContainsKey("vaultName") -and -not $columns.ContainsKey("vaultUUID")) {
        $foundText = if ($headers) { $headers -join ", " } else { "no header row" }
        Stop-Script "$(Split-Path $Path -Leaf) needs a vaultName or vaultUUID column (name, vault, id or uuid work too).`nFound: $foundText"
    }
    $rows = @($data | ForEach-Object {
        $row = $_
        $entry = [ordered]@{}
        foreach ($c in $ColumnNames.Keys) { $entry[$c] = if ($columns.ContainsKey($c)) { "$($row.($columns[$c]))".Trim() } else { "" } }
        [pscustomobject]$entry
    })
    $hasInclude = $columns.ContainsKey("include")
    $picked = @($rows | Where-Object {
        ($_.vaultUUID -or $_.vaultName) -and (-not $hasInclude -or $_.include.ToLower() -in $YesValues)
    })
    return [pscustomobject]@{ Picked = $picked; Total = $rows.Count; HasInclude = $hasInclude }
}


# Matches each picked row to a live vault by ID, or by name when the ID is blank
function Find-Vaults {
    param($Rows, $Vaults)
    $byId = @{}
    foreach ($v in $Vaults) { $byId[$v.id] = $v }
    $byName = @{}
    foreach ($v in $Vaults) {
        $key = $v.name.ToLower()
        if (-not $byName.ContainsKey($key)) { $byName[$key] = [System.Collections.Generic.List[object]]::new() }
        $byName[$key].Add($v)
    }
    $matched = [ordered]@{}
    $issues = [System.Collections.Generic.List[object]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($r in $Rows) {
        if (-not $seen.Add("$($r.vaultUUID)|$($r.vaultName.ToLower())")) { continue }
        $label = if ($r.vaultName) { $r.vaultName } else { $r.vaultUUID }
        if ($r.vaultUUID) {
            if ($byId.ContainsKey($r.vaultUUID)) { $matched[$r.vaultUUID] = $byId[$r.vaultUUID] }
            else { $issues.Add([pscustomobject]@{ Label = $label; Reason = "no vault with ID $($r.vaultUUID)" }) }
            continue
        }
        $found = if ($byName.ContainsKey($r.vaultName.ToLower())) { @($byName[$r.vaultName.ToLower()]) } else { @() }
        if ($found.Count -eq 1) { $matched[$found[0].id] = $found[0] }
        elseif ($found.Count -gt 1) { $issues.Add([pscustomobject]@{ Label = $label; Reason = "$($found.Count) vaults have this name, add the vaultUUID" }) }
        else { $issues.Add([pscustomobject]@{ Label = $label; Reason = "no vault with this name" }) }
    }
    $vaults = @($matched.Values | Sort-Object { $_.name.ToLower() })
    return [pscustomobject]@{ Vaults = $vaults; Issues = $issues }
}


# Lists vault names, cutting the list short after a few
function Show-VaultNames {
    param($Vaults, [int]$Limit = 15)
    foreach ($v in ($Vaults | Select-Object -First $Limit)) { Write-Host "    $Dim•$Reset $($v.name)" }
    if ($Vaults.Count -gt $Limit) {
        Write-Host "    $Dim+$($Vaults.Count - $Limit) more, all listed in $(Format-NicePath $AuditPath)$Reset"
    }
}


# Writes the CSV of vaults for the user to edit
function Invoke-ListVaults {
    if (Test-Path $File) {
        if ([Console]::IsInputRedirected) { Stop-Script "$File already exists. Move it, or pass -File with a new name." }
        $answer = (Read-Host "`n  $Bold$(Format-NicePath $File)$Reset already exists. Replace it? [y/N]").Trim().ToLower()
        if ($answer -notin @("y", "yes")) {
            Write-Host "  ${Dim}Left it as it is.$Reset`n"
            exit 0
        }
    }
    Write-Heading "Reading"
    $all = Split-ByType (Get-AllVaults)
    Write-Field "Vaults found" $all.Usable.Count
    if ($all.BuiltIn.Count) {
        Write-Field "Left out" "$($all.BuiltIn.Count) $Dim($(($all.BuiltIn | ForEach-Object { $_.name }) -join ', '))$Reset"
    }
    Write-VaultCsv -Path $File -Vaults $all.Usable
    Write-Audit "Wrote $($all.Usable.Count) vaults to $File"
    foreach ($v in $all.BuiltIn) { Write-Audit "Left out $($v.name) ($($v.id)), type $($v.type), service accounts can't use it" }

    Write-Heading "Next"
    Write-Host "  1. Open $Bold$(Format-NicePath $File)$Reset"
    Write-Host "  2. Delete the vaults you don't want, or set include to no"
    Write-Host "  3. Run this again with -Name `"Your service account name`""
    if ($all.Usable.Count -gt $MaxVaults) {
        Write-Host "`n  ${Yellow}There are $($all.Usable.Count) vaults but a service account can have $MaxVaults at most, so you'll need to drop at least $($all.Usable.Count - $MaxVaults).$Reset"
    }
    Write-Host "`n  ${Dim}Logs in $(Format-NicePath $LogsDir)$Reset"
}


# Asks before creating, since a service account's vaults can't be changed afterwards
function Confirm-Create {
    param([string]$AccountName, [int]$Count)
    if ([Console]::IsInputRedirected) {
        Stop-Script "Not running in a terminal, so there's no way to ask. Add -Yes to create it anyway."
    }
    $answer = (Read-Host "`n  Create $Bold$AccountName$Reset with read access to $Count vaults? [y/N]").Trim().ToLower()
    return $answer -in @("y", "yes")
}


# Prints the token once, in a box that's easy to spot
function Show-Token {
    param([string]$Token)
    $line = "─" * ($Token.Length + 4)
    Write-Host "`n  $Green╭$line╮$Reset`n  $Green│$Reset  $Bold$Token$Reset  $Green│$Reset`n  $Green╰$line╯$Reset"
    Write-Host "  ${Yellow}This is the only time the token is shown. Save it in 1Password now.$Reset"
    Write-Host "  ${Dim}It isn't saved anywhere else, including the logs.$Reset"
}


# Checks the CSV, shows the plan and creates the service account
function Invoke-Create {
    param([string]$AccountName)
    Write-Heading "Reading"
    $csv = Read-VaultCsv -Path $File
    Write-Field "Rows in CSV" $csv.Total
    Write-Field $(if ($csv.HasInclude) { "Set to include" } else { "Rows with a vault" }) $csv.Picked.Count
    $found = Find-Vaults -Rows $csv.Picked -Vaults (Get-AllVaults)
    $typed = Split-ByType $found.Vaults
    $vaults = @($typed.Usable)
    foreach ($v in $typed.BuiltIn) {
        $found.Issues.Add([pscustomobject]@{ Label = $v.name; Reason = "service accounts can't use this vault (type $($v.type))" })
    }
    Write-Field "Matched to vaults" $vaults.Count

    Write-Audit "Read $($csv.Total) rows from $File, $($csv.Picked.Count) set to include, $($vaults.Count) matched"
    foreach ($i in $found.Issues) { Write-ErrorLog "NOT MATCHED" $i.Label $i.Reason }

    if ($found.Issues.Count) {
        Write-Heading "${Red}Couldn't match $($found.Issues.Count) row(s)$Reset"
        foreach ($i in ($found.Issues | Select-Object -First 10)) { Write-Host "  $Red✗$Reset $($i.Label)  $Dim$($i.Reason)$Reset" }
        if ($found.Issues.Count -gt 10) {
            Write-Host "  $Dim+$($found.Issues.Count - 10) more in $(Format-NicePath $ErrorsPath)$Reset"
        }
        Write-Host "`n  ${Yellow}Fix these in the CSV or set include to no, then run it again.$Reset"
        Write-Host "  ${Dim}Nothing was created, since a service account's vaults can't be changed later.$Reset"
        return 1
    }
    if (-not $vaults.Count) { Stop-Script "No vaults to add. Check the CSV has vault names or IDs, and that some rows are set to include." }
    if ($vaults.Count -gt $MaxVaults) {
        Stop-Script "$($vaults.Count) vaults are set to include, but a service account can have $MaxVaults at most.`nSet include to no on at least $($vaults.Count - $MaxVaults) of them."
    }

    $expires = if ($ExpiresIn) { "in $ExpiresIn" } else { "never" }
    Write-Heading $(if ($DryRun) { "Would create" } else { "Creating" })
    Write-Field "Name" $AccountName
    Write-Field "Permission" $Permission
    Write-Field "Expires" $expires
    Write-Field "Vaults" $vaults.Count
    Show-VaultNames -Vaults $vaults
    Write-Audit "Service account '$AccountName', $Permission, expires $expires"
    foreach ($v in $vaults) { Write-Audit "  $($v.name) ($($v.id))" }

    if ($OpDebug) { Write-VaultDetails -Vaults $vaults }

    if ($DryRun) {
        Write-Audit "Dry run, nothing created"
        Write-Host "`n  ${Yellow}Dry run, nothing was created.$Reset"
        return 0
    }
    if (-not $Yes -and -not (Confirm-Create -AccountName $AccountName -Count $vaults.Count)) {
        Write-Audit "Cancelled at the prompt"
        Write-Host "  ${Dim}Cancelled, nothing was created.$Reset"
        return 0
    }

    $arguments = @("service-account", "create", $AccountName, "--raw")
    foreach ($v in $vaults) { $arguments += @("--vault", "$($v.id):$Permission") }
    if ($ExpiresIn) { $arguments += @("--expires-in", $ExpiresIn) }
    Write-Audit "Running op $(if ($OpDebug) { '--debug ' })service-account create with $($vaults.Count) --vault options"
    $r = Invoke-CreateServiceAccount -Arguments $arguments -WithDebug $OpDebug.IsPresent
    $token = "$($r.Out)".Trim()
    if (-not $r.Ok -or -not $token) {
        $reason = if ($r.Err) { $r.Err } else { "op didn't return a token" }
        Write-ErrorLog "FAILED" "create service account $AccountName" $reason
        Write-Audit "FAILED to create '$AccountName': $reason"
        Write-Host "`n  $Red✗ Couldn't create the service account:$Reset $reason"
        $debugText = if (Test-Path $DebugPath) { Get-Content -Path $DebugPath -Raw -Encoding utf8 } else { "" }
        $problemLines = @($debugText -split "`r?`n" | Where-Object { $_ -match '\[ERROR\]|\|\s*(ERROR|WARN)\s*\|' })
        $named = Find-VaultsInError -Vaults $vaults -Text ((@($reason) + $problemLines) -join "`n")
        if ($named) {
            Write-Host "  ${Yellow}The error output mentions:$Reset $(($named | ForEach-Object { $_.name }) -join ', ')"
            Write-ErrorLog "MENTIONED" "vaults named in the error output" (($named | ForEach-Object { "$($_.name) ($($_.id))" }) -join ", ")
        }
        if ($OpDebug -and $debugText) {
            Write-Host "  ${Dim}Full op debug output in $(Format-NicePath $DebugPath). It can include account details, so look through it before sharing.$Reset"
        } elseif (-not $OpDebug) {
            Write-Host "  ${Dim}Run it again with -OpDebug to log op's debug output and each vault's details.$Reset"
        }
        if ($reason -like "*timed out*") {
            Write-Host "  ${Yellow}It may still have been made. Check Developer > Directory in 1Password before trying again, so you don't end up with two.$Reset"
        }
        return 1
    }

    Write-Audit "Created '$AccountName' with $Permission on $($vaults.Count) vaults (token not logged)"
    Write-Host "`n  $Green✓$Reset Created $Bold$AccountName$Reset with read access to $($vaults.Count) vaults"
    Show-Token -Token $token
    return 0
}


if ($PSCmdlet.ParameterSetName -eq "Create") {
    if (-not $Name.Trim()) { Stop-Script "-Name can't be blank." }
    if ($ExpiresIn -and $ExpiresIn -notmatch '^(\d+[smhdw])+$') {
        Stop-Script "-ExpiresIn should look like 90d, 12h, 2w or 1w2d."
    }
}

try {
    $mode = if ($ListVaults) { "List vaults" } elseif ($DryRun) { "Dry run" } else { "Create" }
    $version = Assert-CliVersion
    $me = Show-Header -CliVersion $version -Mode $mode
    Start-Logs -Me $me -Mode $mode

    if ($ListVaults) {
        Invoke-ListVaults
        $code = 0
    } else {
        $code = Invoke-Create -AccountName $Name.Trim()
        Write-Host "`n  ${Dim}Logs in $(Format-NicePath $LogsDir)$Reset"
    }
    $finished = if ($script:ErrorCount) { "Finished   $($script:ErrorCount) problem(s)" } else { "No errors." }
    Add-Content -Path $ErrorsPath -Value @("", $finished) -Encoding utf8
    Write-Host ""
    exit $code
} catch [System.Management.Automation.PipelineStoppedException] {
    Write-Host "`n${Yellow}Stopped.$Reset"
    exit 130
}
