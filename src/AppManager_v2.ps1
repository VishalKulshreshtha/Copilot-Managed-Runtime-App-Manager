param(
    [string]$CmrCliCommand = "ms",
    [string]$WorkspaceRoot = (Join-Path $PWD "cmr-app-manager-work"),
    [switch]$SkipCliCheck,
    [switch]$NoUi,
    [switch]$SelfTest,
    # Entra app registration "App Manager Dashboard" (public client, delegated Power Platform API
    # ManagedApps.ReadWrite.All + ResourceQuery.Resources.Read, Graph User.ReadBasic.All). Used for Block/Unblock.
    # Both are discovered at runtime when empty: tenant from the active 'ms' CLI account, client ID from
    # $env:APPMANAGER_CLIENT_ID, appmanager.settings.json, or the app registration's name in that tenant.
    [string]$AdminClientId = "",
    [string]$AdminTenantId = "",
    [string]$AdminAppName = "App Manager Dashboard",
    # Creates the admin app registration in the signed-in tenant (needs Azure CLI 'az login' as an admin).
    [switch]$SetupAdminApp,
    # Checks Node.js/npm, ms CLI, Git and Azure CLI and installs the missing ones (winget + npm), then exits.
    [switch]$InstallPrerequisites,

    # ---- Headless / bulk mode (no window). Example:
    #   .\AppManager_v2.ps1 -Action Block -AppIdsFile .\apps.csv
    #   .\AppManager_v2.ps1 -AppIdsFile .\bulk-actions.csv -Preview      (per-row Action column)
    #   .\AppManager_v2.ps1 -Action RiskReport
    [ValidateSet("", "Block", "Unblock", "Delete", "Share", "Unshare", "Reshare", "AddOwner", "RemoveOwner", "Copy", "Move",
        "CreateLink", "RevokeLinks", "InventoryReport", "SharingReport", "OrphanReport", "RiskReport", "StaleReport")]
    [string]$Action = "",
    [string]$AppIdsFile = "",
    [string[]]$AppIds = @(),
    [string]$Principals = "",
    [ValidateSet("play", "edit", "test")]
    [string]$Access = "play",
    [string]$TargetEnvironmentId = "",
    # Preview = dry run (nothing is changed). Force is required for Delete/Move in headless mode.
    [switch]$Preview,
    [switch]$Force,
    [switch]$NoPreserveAccess,
    [int]$StaleDays = 90,
    [string]$OutputFolder = "",
    [string]$AuditLogPath = "",

    # ---- Risk rules (connector IDs as reported by the inventory, npm package names).
    [string[]]$SensitiveConnectors = @("shared_sql", "shared_azureblob", "shared_office365", "shared_sharepointonline", "shared_onedriveforbusiness", "shared_webcontents", "shared_http"),
    [string[]]$FlaggedNpmPackages = @()
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$script:DryRun = $false
$script:Inventory = @()
$script:AllInventory = @()
$script:EnvFilteredInventory = @()
$script:EnvLabelToId = @{}
$script:TargetEnvLabelToId = @{}
$script:EnvOwnerById = @{}
$script:OwnerEnrichmentLoaded = $false
$script:CmrCliPath = ""
$script:AdminTokens = @{}
$script:BulkProgressUi = $null
$script:Headless = $false
$script:BulkSelecting = $false
$script:AdminTenant = ""
$script:AdminClient = ""
$script:ActiveAccount = ""
$script:CurrentUserObjectId = ""
$script:RunFailures = 0
$script:OutputFolderPath = ""
$script:SupportedActions = @("Block", "Unblock", "Delete", "Share", "Unshare", "Reshare", "AddOwner", "RemoveOwner", "Copy", "Move",
    "CreateLink", "RevokeLinks", "InventoryReport", "SharingReport", "OrphanReport", "RiskReport", "StaleReport")

function Test-CommandExists {
    param([string]$CommandName)
    return [bool](Get-Command $CommandName -ErrorAction SilentlyContinue)
}

function Update-SessionPath {
    # Picks up PATH changes made by installers without restarting PowerShell.
    $machine = [Environment]::GetEnvironmentVariable("Path", "Machine")
    $user = [Environment]::GetEnvironmentVariable("Path", "User")
    $npmGlobal = Join-Path $env:APPDATA "npm"
    $env:Path = (@($machine, $user, $npmGlobal) | Where-Object { $_ }) -join ";"
}

function Get-PrerequisiteStatus {
    $items = @(
        [pscustomobject]@{ Name = "Node.js + npm"; Command = "npm"; Required = $true; Purpose = "Installs the ms CLI"; WingetId = "OpenJS.NodeJS.LTS"; Npm = "" }
        [pscustomobject]@{ Name = "Copilot Managed Runtime CLI (ms)"; Command = $CmrCliCommand; Required = $true; Purpose = "Apps, sharing, owners, copy/move"; WingetId = ""; Npm = "@microsoft/cmr-cli" }
        [pscustomobject]@{ Name = "Git for Windows"; Command = "git"; Required = $false; Purpose = "Copy/Move (push to the new app repo)"; WingetId = "Git.Git"; Npm = "" }
        [pscustomobject]@{ Name = "Azure CLI (az)"; Command = "az"; Required = $false; Purpose = "Environment/user names, -SetupAdminApp"; WingetId = "Microsoft.AzureCLI"; Npm = "" }
    )
    foreach ($i in $items) {
        $cmd = Get-Command $i.Command -ErrorAction SilentlyContinue
        $i | Add-Member -NotePropertyName Installed -NotePropertyValue ([bool]$cmd)
    }
    return $items
}

function Install-Prerequisites {
    # Installs missing tools: winget for Node.js/Git/Azure CLI, npm for the ms CLI. Returns $true if all required tools exist afterwards.
    param([switch]$RequiredOnly, [System.Windows.Forms.TextBox]$LogBox)
    $status = @(Get-PrerequisiteStatus)
    foreach ($item in $status) {
        if ($item.Installed -or ($RequiredOnly -and -not $item.Required)) { continue }
        try {
            if ($item.Npm) {
                Update-SessionPath
                if (-not (Get-Command npm -ErrorAction SilentlyContinue)) { throw "npm is not available; install Node.js first." }
                Add-Log -Box $LogBox -Text "Installing $($item.Name): npm i -g $($item.Npm) ..."
                $r = Invoke-NativeCapture -FilePath (Get-Command npm).Source -Arguments @("i", "-g", $item.Npm)
            } else {
                if (-not (Get-Command winget -ErrorAction SilentlyContinue)) { throw "winget is not available; install $($item.Name) manually." }
                Add-Log -Box $LogBox -Text "Installing $($item.Name): winget install $($item.WingetId) ..."
                $r = Invoke-NativeCapture -FilePath "winget" -Arguments @("install", "--id", $item.WingetId, "-e", "--silent", "--accept-package-agreements", "--accept-source-agreements")
            }
            Update-SessionPath
            $ok = [bool](Get-Command $item.Command -ErrorAction SilentlyContinue)
            Add-Log -Box $LogBox -Text ("  {0}: {1}" -f $item.Name, $(if ($ok) { "installed" } else { "not found after install (exit $($r.ExitCode)); restart PowerShell or install manually" }))
        } catch {
            Add-Log -Box $LogBox -Text "  $($item.Name): install failed - $($_.Exception.Message)"
        }
    }
    $missing = @(Get-PrerequisiteStatus | Where-Object { $_.Required -and -not $_.Installed })
    return ($missing.Count -eq 0)
}

function Show-PrerequisiteReport {
    param([System.Windows.Forms.TextBox]$LogBox)
    foreach ($i in (Get-PrerequisiteStatus)) {
        $state = if ($i.Installed) { "OK" } elseif ($i.Required) { "MISSING (required)" } else { "missing (optional: $($i.Purpose))" }
        Add-Log -Box $LogBox -Text ("  {0,-34} {1}" -f $i.Name, $state)
    }
}
function Ensure-CliAvailable {
    if ($SkipCliCheck) { return }
    if (-not (Test-CommandExists -CommandName $CmrCliCommand)) {
        Update-SessionPath
        if (-not (Test-CommandExists -CommandName $CmrCliCommand) -and -not $script:Headless) {
            $missing = @(Get-PrerequisiteStatus | Where-Object { -not $_.Installed } | ForEach-Object { " - $($_.Name): $($_.Purpose)" }) -join "`n"
            $answer = [System.Windows.Forms.MessageBox]::Show(
                "The Copilot Managed Runtime CLI (ms) is required but was not found.`n`nMissing:`n$missing`n`nInstall the missing tools now (winget + npm)?",
                "App Manager - prerequisites", [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
            if ($answer -eq [System.Windows.Forms.DialogResult]::Yes) { [void](Install-Prerequisites) }
        }
    }
    if (Test-CommandExists -CommandName $CmrCliCommand) {
        $resolved = (Get-Command $CmrCliCommand -ErrorAction SilentlyContinue).Source
        $candidateCmd = ""
        if ($resolved) {
            $resolvedDir = Split-Path -Parent $resolved
            $baseName = [System.IO.Path]::GetFileNameWithoutExtension($resolved)
            if ($baseName) {
                $candidateCmd = Join-Path $resolvedDir ($baseName + ".cmd")
            }
        }

        if ($candidateCmd -and (Test-Path $candidateCmd)) {
            $script:CmrCliPath = $candidateCmd
        } else {
            $script:CmrCliPath = $resolved
        }
        Ensure-CmrCliCachePath
        return
    }
    throw "Managed Runtime CLI '$CmrCliCommand' not found. Install with: npm i -g @microsoft/cmr-cli"
}

function Invoke-NativeCapture {
    # Runs a native command without letting stderr warnings (e.g. "npm warn ...") become
    # terminating errors under $ErrorActionPreference = "Stop".
    param(
        [string]$FilePath,
        [string[]]$Arguments
    )
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $global:LASTEXITCODE = 0
    try {
        $lines = @(& $FilePath @Arguments 2>&1 | ForEach-Object {
            if ($_ -is [System.Management.Automation.ErrorRecord]) { [string]$_.Exception.Message } else { [string]$_ }
        })
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevEap
    }
    return [pscustomobject]@{
        Output   = Remove-AnsiEscapes -Text ($lines -join [Environment]::NewLine)
        ExitCode = $exitCode
    }
}

function Ensure-CmrCliCachePath {
    $base = Join-Path $HOME ".ms-cli"
    $cache = Join-Path $base "cache"
    $auth = Join-Path $cache "auth"
    if (-not (Test-Path $base)) { New-Item -ItemType Directory -Path $base -Force | Out-Null }
    if (-not (Test-Path $cache)) { New-Item -ItemType Directory -Path $cache -Force | Out-Null }
    if (-not (Test-Path $auth)) { New-Item -ItemType Directory -Path $auth -Force | Out-Null }
}

function Get-PropValue {
    param(
        [object]$Object,
        [string[]]$Candidates
    )
    foreach ($name in $Candidates) {
        if ($Object.PSObject.Properties.Name -contains $name -and $null -ne $Object.$name) {
            return $Object.$name
        }
    }
    return $null
}

function Get-IdentityDisplay {
    param([object]$Identity)
    if ($null -eq $Identity) { return "" }
    if ($Identity -is [string]) { return [string]$Identity }
    return [string](Get-PropValue -Object $Identity -Candidates @("displayName", "userPrincipalName", "email", "mail", "name", "id"))
}

function Get-IdentityId {
    param([object]$Identity)
    if ($null -eq $Identity) { return "" }
    if ($Identity -is [string]) { return "" }
    return [string](Get-PropValue -Object $Identity -Candidates @("id", "objectId", "principalId", "userId"))
}

function Remove-AnsiEscapes {
    param([string]$Text)
    if (-not $Text) { return "" }
    return ($Text -replace "`e\[[0-9;]*[A-Za-z]", "")
}

function Get-JsonObjectFromText {
    param([string]$Text)
    if (-not $Text) { return $null }

    $clean = Remove-AnsiEscapes -Text $Text
    $first = $clean.IndexOf("{")
    $last = $clean.LastIndexOf("}")
    if ($first -lt 0 -or $last -le $first) { return $null }

    $candidate = $clean.Substring($first, ($last - $first + 1))
    try {
        return $candidate | ConvertFrom-Json
    } catch {
        return $null
    }
}

function Invoke-CmrJson {
    param(
        [string[]]$CommandArgs,
        [string]$WorkingDirectory
    )

    $finalArgs = @($CommandArgs + @("--json", "--non-interactive"))
    try {
        Ensure-CmrCliCachePath
        if ($WorkingDirectory) { Push-Location $WorkingDirectory }
        $runner = if ($script:CmrCliPath) { $script:CmrCliPath } else { $CmrCliCommand }

        for ($attempt = 0; $attempt -lt 2; $attempt++) {
            $stderrPath = [System.IO.Path]::GetTempFileName()
            $prevEap = $ErrorActionPreference
            $ErrorActionPreference = "Continue"
            try {
                $output = & $runner @finalArgs 2> $stderrPath
            } finally {
                $ErrorActionPreference = $prevEap
            }
            $stderr = ""
            if (Test-Path $stderrPath) {
                $stderr = Remove-AnsiEscapes -Text ([string](Get-Content -Raw -Path $stderrPath -ErrorAction SilentlyContinue))
                Remove-Item -Path $stderrPath -Force -ErrorAction SilentlyContinue
            }

            $stdoutText = Remove-AnsiEscapes -Text (($output -join [Environment]::NewLine).Trim())
            $combined = $stdoutText
            if ($stderr) {
                if ($combined) {
                    $combined = $combined + [Environment]::NewLine + $stderr
                } else {
                    $combined = $stderr
                }
            }

            $parsed = Get-JsonObjectFromText -Text $combined
            if ($null -ne $parsed) {
                $success = Get-PropValue -Object $parsed -Candidates @("success")
                if ($LASTEXITCODE -ne 0 -and $attempt -eq 0 -and [string](Get-PropValue -Object $parsed -Candidates @("errorMessage", "message", "error")) -match "CachePersistenceError|test\.cache") {
                    Ensure-CmrCliCachePath
                    continue
                }
                return $parsed
            }

            if ($LASTEXITCODE -ne 0) {
                if ($attempt -eq 0 -and $combined -match "CachePersistenceError|test\.cache") {
                    Ensure-CmrCliCachePath
                    continue
                }
                throw "Command failed: $CmrCliCommand $($finalArgs -join ' ')`n$combined"
            }

            return $null
        }
        return $null
    } finally {
        if ($WorkingDirectory) { Pop-Location }
    }
}

function Get-EnvironmentIdFromUrl {
    param([string]$Url)
    if (-not $Url) { return "" }
    try {
        $uri = [Uri]$Url
        $hostName = [string]$uri.Host
        if (-not $hostName) { return "" }
        # Example: <envId>.<region>.environment.api.powerplatform.com
        if ($hostName -match "^([a-z0-9-]+)\.([a-z0-9-]+)\.environment\.api\.powerplatform\.com$") {
            return ($Matches[1] + $Matches[2])
        }
    } catch {
    }
    return ""
}

function Invoke-CmrText {
    param([string[]]$CommandArgs)
    Ensure-CmrCliCachePath
    $runner = if ($script:CmrCliPath) { $script:CmrCliPath } else { $CmrCliCommand }
    & $runner @CommandArgs
}

function Assert-CmrSuccess {
    param(
        [object]$Response,
        [string]$Operation
    )
    if ($null -eq $Response) { return }
    $hasSuccess = $Response.PSObject.Properties.Name -contains "success"
    if (-not $hasSuccess) { return }
    if (-not [bool]$Response.success) {
        $err = [string](Get-PropValue -Object $Response -Candidates @("errorMessage", "message", "error", "reason"))
        $errorData = Get-PropValue -Object $Response -Candidates @("errorData")
        if ($errorData -and $errorData.PSObject) {
            $stderrTail = [string](Get-PropValue -Object $errorData -Candidates @("stderrTail"))
            $stdoutTail = [string](Get-PropValue -Object $errorData -Candidates @("stdoutTail"))
            if ($stderrTail -and ($stderrTail -match '(?i)npm error|missing script|not recognized|failed|exception|error:')) {
                $err = ($err + " | stderr: " + $stderrTail).Trim()
            }
            if ($stdoutTail) { $err = ($err + " | stdout: " + $stdoutTail).Trim() }
        }
        if (-not $err) { $err = "$Operation failed." }
        throw "$Operation failed: $err"
    }
}

function Get-FriendlyErrorMessage {
    param([string]$Message)
    if (-not $Message) { return "Unknown error." }
    $msg = [string]$Message
    if ($msg -match '"errorMessage"\s*:\s*"([^"]+)"') {
        return ($Matches[1] -replace '\\\\"','"' -replace '\\\\n', ' ' -replace '\\\\r', ' ').Trim()
    }
    if ($msg -match 'git authentication to the target environment failed\.[^.]*\.') {
        return $Matches[0].Trim()
    }
    if ($msg -match 'git \w+ failed \(exit[^\r\n]*') {
        return $Matches[0].Trim()
    }
    if ($msg -match '(?i)502[^\r\n]*uploadBuild|External artifact deployment is not enabled') {
        return "External-artifact upload is not enabled in the target environment (AllowExternalArtifactDeployment). App Manager now uses platform-managed git; retry the copy/move."
    }
    if ($msg -match 'HTTP error status:[^\r\n]+') {
        return $Matches[0].Trim()
    }
    if ($msg -match 'Invalid environment ID[^\r\n]*') {
        return $Matches[0].Trim()
    }
    if ($msg -match 'Source project is not deployable:[^\r\n]*') {
        return $Matches[0].Trim()
    }
    if ($msg -match 'allowScripts policy[^\r\n]*') {
        return "Dependency install was blocked by npm allowScripts policy."
    }
    if ($msg -match '\|\s*stderr:\s*([^|]+)') {
        $stderrText = [string]$Matches[1]
        if ($stderrText -match '^\s*npm warn') {
            # npm warnings are noisy; keep looking for a real root cause.
        } else {
            return ("Build failed: " + $stderrText).Trim()
        }
    }
    if ($msg -match 'BuildCommandFailed') {
        return "Build failed during deploy. Usually this means project dependencies are missing or build command failed."
    }
    if ($msg -match 'GitCredentialManagerNotConfigured') {
        return "Git Credential Manager is not configured. Install/configure Git Credential Manager, then retry."
    }
    if ($msg -match 'Session ID:\s*([a-f0-9-]+)') {
        $sid = $Matches[1]
        $sessionHint = Get-SessionErrorHint -SessionId $sid
        if ($sessionHint) { return $sessionHint }
        return "Operation failed. CLI session: $sid. Open log and copy the line above for details."
    }
    return ($msg -replace '\r?\n', ' ').Trim()
}

function Get-SessionErrorHint {
    param([string]$SessionId)
    if (-not $SessionId) { return "" }
    $telemetryDir = Join-Path $HOME ".ms-cli\\telemetry"
    if (-not (Test-Path $telemetryDir)) { return "" }

    $files = Get-ChildItem -Path $telemetryDir -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 80
    foreach ($f in $files) {
        $raw = ""
        try { $raw = Get-Content -Raw -Path $f.FullName -ErrorAction Stop } catch { continue }
        if (-not $raw.Contains($SessionId)) { continue }
        try {
            $doc = $raw | ConvertFrom-Json
            $events = @($doc.events)
            for ($i = $events.Count - 1; $i -ge 0; $i--) {
                $evt = $events[$i]
                if ($evt.method -ne "trackErrorEvent") { continue }
                $args = @($evt.args)
                if ($args.Count -lt 2) { continue }
                if ([string]$args[0] -ne "CLI.UnhandledError") { continue }
                $payload = $args[1]
                $code = [string](Get-PropValue -Object $payload -Candidates @("errorCode"))
                $message = [string](Get-PropValue -Object $payload -Candidates @("message"))
                if ($code -eq "GitCredentialManagerNotConfigured") {
                    return "Git Credential Manager is not configured. Install/configure Git Credential Manager, then retry."
                }
                if ($code -eq "BuildCommandFailed") {
                    return "Build failed during deploy. Check dependency install/build output in log."
                }
                if ($code -or $message) {
                    return "CLI failed: $code $message".Trim()
                }
            }
        } catch {
            continue
        }
    }
    return ""
}

function Enable-GitLongPathsForChildProcesses {
    # Applies core.longpaths to git processes started by this script and by the ms CLI (e.g. 'ms app clone').
    $entry = "'core.longpaths'='true'"
    $current = [string]$env:GIT_CONFIG_PARAMETERS
    if ($current -notmatch "core\.longpaths") {
        $env:GIT_CONFIG_PARAMETERS = ($current + " " + $entry).Trim()
    }
}

function Get-GitCommandPath {
    $cmd = Get-Command "git.exe" -ErrorAction SilentlyContinue
    if (-not $cmd) { $cmd = Get-Command "git" -ErrorAction SilentlyContinue }
    if (-not $cmd) { throw "git is required for copy/move but was not found on PATH. Install Git for Windows (includes Git Credential Manager)." }
    return $cmd.Source
}

function Invoke-Git {
    param(
        [string]$WorkingDirectory,
        [string[]]$Arguments,
        [switch]$AllowFailure
    )
    $git = Get-GitCommandPath
    $fullArgs = @("-C", $WorkingDirectory, "-c", "user.name=App Manager", "-c", "user.email=app-manager@localhost", "-c", "core.autocrlf=false") + $Arguments
    $result = Invoke-NativeCapture -FilePath $git -Arguments $fullArgs
    if ($result.ExitCode -ne 0 -and -not $AllowFailure) {
        $detail = (($result.Output -split "\r?\n") | Where-Object { $_ -match '(?i)fatal|error|denied|rejected|403|401' } | Select-Object -Last 3) -join " "
        if (-not $detail) { $detail = (($result.Output -split "\r?\n") | Select-Object -Last 3) -join " " }
        throw "git $($Arguments[0]) failed (exit $($result.ExitCode)): $detail"
    }
    return $result
}

function Publish-SourceToTargetRepo {
    # Commits the copied source on top of the new platform repo's initial commit and pushes it,
    # so 'ms app deploy' can deploy HEAD (native apps are built server-side from the pushed commit).
    param(
        [string]$WorkingDirectory,
        [string]$CommitMessage
    )
    $fetch = Invoke-Git -WorkingDirectory $WorkingDirectory -Arguments @("fetch", "-q", "origin") -AllowFailure
    if ($fetch.ExitCode -ne 0 -and $fetch.Output -match '(?i)403|401|Authentication|could not read|credential|interactivity') {
        throw "git authentication to the target environment failed. Complete the Git Credential Manager sign-in (or run 'git fetch' once in a terminal) and retry. $($fetch.Output)"
    }
    $remoteMain = Invoke-Git -WorkingDirectory $WorkingDirectory -Arguments @("rev-parse", "--verify", "-q", "refs/remotes/origin/main") -AllowFailure
    if ($remoteMain.ExitCode -eq 0) {
        Invoke-Git -WorkingDirectory $WorkingDirectory -Arguments @("reset", "-q", "--soft", "origin/main") | Out-Null
    }
    Invoke-Git -WorkingDirectory $WorkingDirectory -Arguments @("add", "-A") | Out-Null
    Invoke-Git -WorkingDirectory $WorkingDirectory -Arguments @("commit", "-q", "--allow-empty", "-m", $CommitMessage) | Out-Null
    Invoke-Git -WorkingDirectory $WorkingDirectory -Arguments @("push", "-q", "-u", "origin", "HEAD:main") | Out-Null
}

function Assert-DeployableProject {
    param([string]$WorkingDirectory)
    $pkgJson = Join-Path $WorkingDirectory "package.json"
    if (-not (Test-Path $pkgJson)) {
        throw "Source project is not deployable: package.json is missing. This app clone does not contain buildable source files."
    }

    $raw = Get-Content -Raw -Path $pkgJson -ErrorAction Stop
    $pkg = $raw | ConvertFrom-Json
    $scripts = Get-PropValue -Object $pkg -Candidates @("scripts")
    $buildScript = ""
    if ($scripts -and $scripts.PSObject -and ($scripts.PSObject.Properties.Name -contains "build")) {
        $buildScript = [string]$scripts.build
    }
    if (-not $buildScript) {
        throw "Source project is not deployable: package.json has no build script."
    }
}

function Get-AppPublishState {
    param(
        [string]$AppId,
        [string]$EnvironmentId
    )
    $lastStatus = ""
    for ($i = 0; $i -lt 8; $i++) {
        $info = Invoke-CmrJson -CommandArgs @("app", "info", "--app", $AppId, "--environment-id", $EnvironmentId)
        $status = [string](Get-PropValue -Object $info -Candidates @("status", "appStatus", "deploymentStatus"))
        $commit = [string](Get-PropValue -Object $info -Candidates @("commit", "commitHash"))
        if ($status) { $lastStatus = $status }
        # 'ms app info' has no status field; a deployed commit means the app is live.
        if ($commit -or $status -match "^(?i:published)$") {
            return [pscustomobject]@{ Published = $true; Status = $status }
        }
        Start-Sleep -Seconds 3
    }
    return [pscustomobject]@{ Published = $false; Status = $lastStatus }
}

function Get-AuthStatus {
    Ensure-CmrCliCachePath
    $runner = if ($script:CmrCliPath) { $script:CmrCliPath } else { $CmrCliCommand }
    for ($attempt = 0; $attempt -lt 2; $attempt++) {
        $stderrPath = [System.IO.Path]::GetTempFileName()
        try {
            $prevEap = $ErrorActionPreference
            $ErrorActionPreference = "Continue"
            try {
                $stdout = & $runner auth status --json --non-interactive 2> $stderrPath
            } finally {
                $ErrorActionPreference = $prevEap
            }
            $stdoutText = Remove-AnsiEscapes -Text (($stdout -join [Environment]::NewLine).Trim())
            $stderrText = ""
            if (Test-Path $stderrPath) {
                $stderrText = Remove-AnsiEscapes -Text ([string](Get-Content -Raw -Path $stderrPath -ErrorAction SilentlyContinue))
                $stderrText = $stderrText.Trim()
            }

            $combined = $stdoutText
            if ($stderrText) {
                if ($combined) {
                    $combined = $combined + [Environment]::NewLine + $stderrText
                } else {
                    $combined = $stderrText
                }
            }

            $raw = Get-JsonObjectFromText -Text $combined
            if ($null -eq $raw) {
                return [pscustomobject]@{
                    SignedIn      = $false
                    ActiveAccount = ""
                    Accounts      = @()
                    Error         = $combined
                }
            }

            $success = Get-PropValue -Object $raw -Candidates @("success")
            $rawErr = [string](Get-PropValue -Object $raw -Candidates @("errorMessage", "message", "error"))
            if ($null -ne $success -and -not [bool]$success -and $attempt -eq 0 -and $rawErr -match "CachePersistenceError|test\.cache") {
                Ensure-CmrCliCachePath
                continue
            }

            $signedIn = [bool](Get-PropValue -Object $raw -Candidates @("signedIn"))
            $active = Get-PropValue -Object $raw -Candidates @("activeAccount")
            $accounts = Get-PropValue -Object $raw -Candidates @("accounts")
            $activeUser = ""
            if ($active -and $active.PSObject -and ($active.PSObject.Properties.Name -contains "username")) {
                $activeUser = [string]$active.username
            } elseif ($active -is [string]) {
                $activeUser = [string]$active
            }
            if (-not $accounts) { $accounts = @() }

            return [pscustomobject]@{
                SignedIn      = $signedIn
                ActiveAccount = $activeUser
                Accounts      = @($accounts)
                Error         = ""
            }
        } finally {
            if (Test-Path $stderrPath) {
                Remove-Item -Path $stderrPath -Force -ErrorAction SilentlyContinue
            }
        }
    }

    return [pscustomobject]@{
        SignedIn      = $false
        ActiveAccount = ""
        Accounts      = @()
        Error         = "Unable to evaluate auth status."
    }
}

function Get-BapAccessTokenFromAz {
    $az = Get-Command az -ErrorAction SilentlyContinue
    if (-not $az) { return "" }
    try {
        $token = az account get-access-token --resource https://api.bap.microsoft.com --query accessToken -o tsv 2>$null
        if ($LASTEXITCODE -ne 0) { return "" }
        return [string]($token | Select-Object -First 1)
    } catch {
        return ""
    }
}

function Normalize-EnvironmentId {
    param([string]$Value)
    if (-not $Value) { return "" }
    $v = [string]$Value
    if ($v -match "/environments/([^/]+)$") {
        return $Matches[1]
    }
    return $v
}

function Get-EnvironmentMatchKey {
    param([string]$EnvironmentId)
    if (-not $EnvironmentId) { return "" }
    $v = ([string]$EnvironmentId).ToLowerInvariant()
    $v = $v -replace "[^a-z0-9]", ""
    if ($v.StartsWith("default")) {
        return $v.Substring(7)
    }
    return $v
}

function Test-IsDefaultEnvironmentId {
    param([string]$EnvironmentId)
    if (-not $EnvironmentId) { return $false }
    return ($EnvironmentId -match '^(?i:default-)')
}

function Get-TenantEnvironmentsFromApi {
    $token = Get-BapAccessTokenFromAz
    if (-not $token) { return @() }

    $headers = @{ Authorization = "Bearer $token" }
    $uri = "https://api.bap.microsoft.com/providers/Microsoft.BusinessAppPlatform/scopes/admin/environments?api-version=2020-10-01"
    $resp = Invoke-RestMethod -Method Get -Uri $uri -Headers $headers -ErrorAction Stop
    $items = @()
    if ($resp -and $resp.value -is [array]) {
        $items = $resp.value
    } elseif ($resp -is [array]) {
        $items = $resp
    }

    $envs = foreach ($e in $items) {
        $envId = [string](Get-PropValue -Object $e -Candidates @("environmentId", "id"))
        $envId = Normalize-EnvironmentId -Value $envId
        if (-not $envId) {
            $namePath = [string](Get-PropValue -Object $e -Candidates @("name"))
            $namePath = Normalize-EnvironmentId -Value $namePath
            if ($namePath -match "/environments/([^/]+)$") {
                $envId = $Matches[1]
            } elseif ($namePath) {
                $envId = $namePath
            }
        }
        if ($envId) {
            $displayName = [string](Get-PropValue -Object $e -Candidates @("displayName"))
            $envOwnerDisplay = ""
            $envOwnerId = ""
            if (-not $displayName -and $e.PSObject.Properties.Name -contains "properties" -and $e.properties) {
                if ($e.properties.PSObject.Properties.Name -contains "displayName") {
                    $displayName = [string]$e.properties.displayName
                }
                if ($e.properties.PSObject.Properties.Name -contains "createdBy" -and $e.properties.createdBy) {
                    $envOwnerDisplay = [string](Get-IdentityDisplay -Identity $e.properties.createdBy)
                    $envOwnerId = [string](Get-IdentityId -Identity $e.properties.createdBy)
                }
                if (-not $displayName -and $e.properties.PSObject.Properties.Name -contains "linkedEnvironmentMetadata" -and $e.properties.linkedEnvironmentMetadata) {
                    if ($e.properties.linkedEnvironmentMetadata.PSObject.Properties.Name -contains "friendlyName") {
                        $displayName = [string]$e.properties.linkedEnvironmentMetadata.friendlyName
                    }
                }
            }
            if (-not $displayName) { $displayName = $envId }
            [pscustomobject]@{
                EnvironmentId = $envId
                DisplayName   = $displayName
                OwnerDisplay  = $envOwnerDisplay
                OwnerId       = $envOwnerId
            }
        }
    }

    return @($envs | Group-Object EnvironmentId | ForEach-Object { $_.Group[0] } | Sort-Object EnvironmentId)
}

function Ensure-SignedInInteractive {
    param(
        [System.Windows.Forms.TextBox]$LogBox,
        [System.Windows.Forms.Label]$AccountLabel
    )

    $auth = $null
    $auth = Get-AuthStatus
    if ($auth.Error) {
        Add-Log -Box $LogBox -Text "Auth status check warning: $($auth.Error)"
    }

    if ($auth -and $auth.SignedIn) {
        $AccountLabel.Text = "Account: $($auth.ActiveAccount)"
        $script:ActiveAccount = $auth.ActiveAccount
        return $true
    }

    $AccountLabel.Text = "Account: Not signed in"
    Add-Log -Box $LogBox -Text "No active account found. Starting sign-in..."

    try {
        # Launch login in a visible console so the browser/device flow is always reachable.
        $runner = if ($script:CmrCliPath) { $script:CmrCliPath } else { $CmrCliCommand }
        $loginCmd = "& '$runner' auth login"
        Start-Process -FilePath "powershell.exe" -ArgumentList @("-NoExit", "-Command", $loginCmd) | Out-Null
        [void][System.Windows.Forms.MessageBox]::Show(
            "Complete sign-in in the opened PowerShell window/browser, then click OK.",
            "Complete sign-in",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Information
        )
        $auth = $null
        for ($i = 0; $i -lt 30; $i++) {
            Start-Sleep -Seconds 2
            $auth = Get-AuthStatus
            if ($auth.SignedIn) { break }
        }
        if (-not $auth.SignedIn) {
            Add-Log -Box $LogBox -Text "Sign-in did not complete yet. Finish login in the opened window, then click Refresh Inventory."
            return $false
        }
        $AccountLabel.Text = "Account: $($auth.ActiveAccount)"
        $script:ActiveAccount = $auth.ActiveAccount
        Add-Log -Box $LogBox -Text "Signed in as $($auth.ActiveAccount)"
        return $true
    } catch {
        Add-Log -Box $LogBox -Text "Sign-in failed. $($_.Exception.Message)"
        return $false
    }
}

function Get-AppInventory {
    param(
        [string]$EnvironmentId,
        # Optional: "edit" or "play". Empty returns every app you can edit or play (CLI default).
        [string]$Permission = ""
    )

    $cliArgs = @("app", "list")
    if ($Permission) { $cliArgs += @("--permission", $Permission) }
    if ($EnvironmentId) { $cliArgs += @("--environment-id", $EnvironmentId) }
    $raw = Invoke-CmrJson -CommandArgs $cliArgs

    if ($null -eq $raw) {
        throw "Empty response from CLI for app list."
    }
    $success = Get-PropValue -Object $raw -Candidates @("success")
    if ($null -ne $success -and -not [bool]$success) {
        $errorMessage = [string](Get-PropValue -Object $raw -Candidates @("errorMessage", "message", "error", "reason"))
        if (-not $errorMessage) { $errorMessage = "CLI returned success=false for app list." }
        throw $errorMessage
    }

    $list = @()
    if ($raw -is [array]) {
        $list = $raw
    } else {
        $candidate = Get-PropValue -Object $raw -Candidates @("items", "value", "apps", "results")
        if ($null -ne $candidate) { $list = @($candidate) }
    }

    $normalized = foreach ($app in $list) {
        $id = [string](Get-PropValue -Object $app -Candidates @("appId", "id", "app_id"))
        $name = [string](Get-PropValue -Object $app -Candidates @("displayName", "name", "appName"))
        $envId = [string](Get-PropValue -Object $app -Candidates @("environmentId", "environment_id"))
        $cloneUrl = [string](Get-PropValue -Object $app -Candidates @("cloneUrl", "cloneUri"))
        $playUrl = [string](Get-PropValue -Object $app -Candidates @("appPlayUri", "playUri", "url"))
        $hasEdit = Get-PropValue -Object $app -Candidates @("hasEditAccess")
        $deployed = [string](Get-PropValue -Object $app -Candidates @("lastDeployedTime"))

        if (-not $envId) { $envId = Get-EnvironmentIdFromUrl -Url $cloneUrl }
        if (-not $envId) { $envId = Get-EnvironmentIdFromUrl -Url $playUrl }
        if (-not $envId) { $envId = "unknown" }

        New-AppRecord -AppId $id -Name $name -EnvironmentId $envId -Permission $(if ($hasEdit -eq $true) { "edit" } else { "play" }) -LastModifiedOn $deployed -Raw $app
    }

    return @($normalized | Where-Object { $_.AppId -or $_.Name })
}

function Export-Inventory {
    param([object[]]$Apps, [string]$Prefix = "app-manager-inventory")
    if (-not $Apps -or @($Apps).Count -eq 0) { return $null }
    $path = Join-Path (Get-OutputFolder) ("{0}-{1}.csv" -f $Prefix, (Get-Date -Format "yyyyMMdd-HHmmss"))
    $Apps | Select-Object Name, Status, Owner, EnvironmentName, Location, Shared, RiskScore, RiskFlags, IdleDays, NeverUsed, OrphanStatus,
        CreatedOn, CreatedBy, LastModifiedOn, LastModifiedBy, LastUsed, CreatedIn, Connectors, NpmPackageCount, HasCustomBackend, AppId, OwnerId, EnvironmentId |
        Export-Csv -NoTypeInformation -Encoding UTF8 -Path $path
    return $path
}

function Invoke-OwnerOperation {
    param(
        [ValidateSet("add", "remove")]
        [string]$Mode,
        [object[]]$Apps,
        [string[]]$Principals,
        [System.Windows.Forms.TextBox]$LogBox
    )
    $failed = 0
    $bulkIndex = 0
    foreach ($app in $Apps) {
        Update-BulkProgress -Operation "$Mode owner" -Index $bulkIndex -Total @($Apps).Count -Name $app.Name
        $bulkIndex++
        $cliArgs = @("admin", $Mode, "owner") + $Principals + @("--app", $app.AppId, "--force")
        if ($script:DryRun) {
            Add-Log -Box $LogBox -Text "[DRY RUN] $CmrCliCommand $($cliArgs -join ' ')"
            continue
        }
        try {
            $resp = Invoke-CmrJson -CommandArgs $cliArgs
            Assert-CmrSuccess -Response $resp -Operation "$Mode owner"
            Add-Log -Box $LogBox -Text "$Mode owner OK: $($app.Name) [$($app.AppId)]"
            Write-AuditEntry -Action "$(if ($Mode -eq 'add') { 'AddOwner' } else { 'RemoveOwner' })" -App $app -Result Success -Details ($Principals -join ",")
        } catch {
            $failed++
            $err = Get-FriendlyErrorMessage -Message $_.Exception.Message
            Add-Log -Box $LogBox -Text "$Mode owner FAILED: $($app.Name) - $err"
            Write-AuditEntry -Action "$(if ($Mode -eq 'add') { 'AddOwner' } else { 'RemoveOwner' })" -App $app -Result Failed -Details ($Principals -join ",") -ErrorText $err
        }
    }
    Update-BulkProgress -Operation "$Mode owner" -Index @($Apps).Count -Total @($Apps).Count -Name ""
    Write-BulkSummary -LogBox $LogBox -Operation "$Mode owner" -Total @($Apps).Count -Failed $failed
}

function Update-BulkProgress {
    # Shows "operation n/total" in the dashboard's status line and keeps the window responsive during bulk runs.
    param([string]$Operation, [int]$Index, [int]$Total, [string]$Name)
    $ui = $script:BulkProgressUi
    if ($ui) {
        if ($Index -ge $Total) {
            $ui.Label.Text = "Status: $Operation completed for $Total app(s)."
            $ui.Bar.Value = 100
        } else {
            $ui.Label.Text = "Status: $Operation $($Index + 1)/$Total - $Name"
            $ui.Bar.Value = [int][Math]::Min(100, [Math]::Round(($Index * 100.0) / [Math]::Max(1, $Total)))
        }
    }
    [System.Windows.Forms.Application]::DoEvents()
}

function Write-BulkSummary {
    param(
        [System.Windows.Forms.TextBox]$LogBox,
        [string]$Operation,
        [int]$Total,
        [int]$Failed
    )
    if ($script:DryRun -or $Total -le 1) { return }
    Add-Log -Box $LogBox -Text ("{0} summary: {1} succeeded, {2} failed (of {3})." -f $Operation, ($Total - $Failed), $Failed, $Total)
}

function Remove-Apps {
    param(
        [object[]]$Apps,
        [System.Windows.Forms.TextBox]$LogBox
    )
    $deletedIds = @()
    $failed = 0
    $bulkIndex = 0
    foreach ($app in $Apps) {
        Update-BulkProgress -Operation "delete" -Index $bulkIndex -Total @($Apps).Count -Name $app.Name
        $bulkIndex++
        $cliArgs = @("app", "delete", "--app", $app.AppId, "--force")
        if ($app.EnvironmentId -and $app.EnvironmentId -ne "unknown") {
            $cliArgs += @("--environment-id", (Format-EnvironmentIdForCli -EnvironmentId $app.EnvironmentId))
        }
        if ($script:DryRun) {
            Add-Log -Box $LogBox -Text "[DRY RUN] $CmrCliCommand $($cliArgs -join ' ')"
            continue
        }
        try {
            $resp = Invoke-CmrJson -CommandArgs $cliArgs
            Assert-CmrSuccess -Response $resp -Operation "Delete app '$($app.Name)'"
            $deletedIds += $app.AppId
            Add-Log -Box $LogBox -Text "delete OK: $($app.Name) [$($app.AppId)]"
            Write-AuditEntry -Action "Delete" -App $app -Result Success
        } catch {
            $failed++
            $err = Get-FriendlyErrorMessage -Message $_.Exception.Message
            Add-Log -Box $LogBox -Text "delete FAILED: $($app.Name) - $err"
            Write-AuditEntry -Action "Delete" -App $app -Result Failed -ErrorText $err
        }
    }
    Update-BulkProgress -Operation "delete" -Index @($Apps).Count -Total @($Apps).Count -Name ""
    Write-BulkSummary -LogBox $LogBox -Operation "delete" -Total @($Apps).Count -Failed $failed
    return $deletedIds
}

function Invoke-ShareOperation {
    param(
        [ValidateSet("share", "unshare")]
        [string]$Mode,
        [object[]]$Apps,
        [string]$PrincipalCsv,
        [ValidateSet("play", "edit", "test")]
        [string]$Access,
        [System.Windows.Forms.TextBox]$LogBox
    )
    $action = if ($Mode -eq "share") { "Share" } else { "Unshare" }
    $failed = 0
    $bulkIndex = 0
    foreach ($app in $Apps) {
        Update-BulkProgress -Operation $Mode -Index $bulkIndex -Total @($Apps).Count -Name $app.Name
        $bulkIndex++
        $cliArgs = @("app", $Mode, $PrincipalCsv, "--app", $app.AppId, "--access", $Access)
        if ($script:DryRun) {
            Add-Log -Box $LogBox -Text "[DRY RUN] $CmrCliCommand $($cliArgs -join ' ')"
            continue
        }
        try {
            $resp = Invoke-CmrJson -CommandArgs $cliArgs -WorkingDirectory (Get-AppConfigDirectory -App $app)
            Assert-CmrSuccess -Response $resp -Operation $Mode
            Add-Log -Box $LogBox -Text "$Mode ($Access) OK: $($app.Name)"
            Write-AuditEntry -Action $action -App $app -Result Success -Details "$Access : $PrincipalCsv"
        } catch {
            $failed++
            $err = Get-FriendlyErrorMessage -Message $_.Exception.Message
            Add-Log -Box $LogBox -Text "$Mode FAILED: $($app.Name) - $err"
            Write-AuditEntry -Action $action -App $app -Result Failed -Details "$Access : $PrincipalCsv" -ErrorText $err
        }
    }
    Update-BulkProgress -Operation $Mode -Index @($Apps).Count -Total @($Apps).Count -Name ""
    Write-BulkSummary -LogBox $LogBox -Operation $Mode -Total @($Apps).Count -Failed $failed
}

function Invoke-ReshareOperation {
    param(
        [object[]]$Apps,
        [string]$PrincipalCsv,
        [ValidateSet("play", "edit", "test")]
        [string]$Access,
        [System.Windows.Forms.TextBox]$LogBox
    )
    $failed = 0
    $bulkIndex = 0
    foreach ($app in $Apps) {
        Update-BulkProgress -Operation "reshare" -Index $bulkIndex -Total @($Apps).Count -Name $app.Name
        $bulkIndex++
        $unshareArgs = @("app", "unshare", $PrincipalCsv, "--app", $app.AppId, "--access", $Access)
        $shareArgs = @("app", "share", $PrincipalCsv, "--app", $app.AppId, "--access", $Access)
        if ($script:DryRun) {
            Add-Log -Box $LogBox -Text "[DRY RUN] $CmrCliCommand $($unshareArgs -join ' ')"
            Add-Log -Box $LogBox -Text "[DRY RUN] $CmrCliCommand $($shareArgs -join ' ')"
            continue
        }
        try {
            $dir = Get-AppConfigDirectory -App $app
            Assert-CmrSuccess -Response (Invoke-CmrJson -CommandArgs $unshareArgs -WorkingDirectory $dir) -Operation "unshare"
            Assert-CmrSuccess -Response (Invoke-CmrJson -CommandArgs $shareArgs -WorkingDirectory $dir) -Operation "share"
            Add-Log -Box $LogBox -Text "reshare ($Access) OK: $($app.Name)"
            Write-AuditEntry -Action "Reshare" -App $app -Result Success -Details "$Access : $PrincipalCsv"
        } catch {
            $failed++
            $err = Get-FriendlyErrorMessage -Message $_.Exception.Message
            Add-Log -Box $LogBox -Text "reshare FAILED: $($app.Name) - $err"
            Write-AuditEntry -Action "Reshare" -App $app -Result Failed -Details "$Access : $PrincipalCsv" -ErrorText $err
        }
    }
    Update-BulkProgress -Operation "reshare" -Index @($Apps).Count -Total @($Apps).Count -Name ""
    Write-BulkSummary -LogBox $LogBox -Operation "reshare" -Total @($Apps).Count -Failed $failed
}

function Show-ComponentsReport {
    # One row per app component: each connector/data source (with its tables), plus npm packages and custom backend.
    param(
        [object[]]$Apps,
        [System.Windows.Forms.TextBox]$LogBox
    )
    $rows = @()
    foreach ($app in $Apps) {
        $base = [ordered]@{ App = $app.Name; Environment = $app.EnvironmentName; AppId = $app.AppId }
        $added = 0
        $connectors = @()
        try {
            $info = Invoke-CmrJson -CommandArgs @("app", "info", "--app", $app.AppId, "--environment-id", (Format-EnvironmentIdForCli -EnvironmentId $app.EnvironmentId))
            Assert-CmrSuccess -Response $info -Operation "app info"
            $connectors = @(@(Get-PropValue -Object $info -Candidates @("connectors", "dataSources")) | Where-Object { $_ })
        } catch {
            $rows += [pscustomobject]($base + [ordered]@{ ComponentType = "Error"; Component = (Get-FriendlyErrorMessage -Message $_.Exception.Message); ComponentId = ""; Details = "" })
            $added++
        }
        foreach ($cn in $connectors) {
            $tables = @(@(Get-PropValue -Object $cn -Candidates @("tables")) | Where-Object { $_ } |
                ForEach-Object { [string](Get-PropValue -Object $_ -Candidates @("table", "name", "displayName")) } | Where-Object { $_ })
            $rows += [pscustomobject]($base + [ordered]@{
                ComponentType = "Connector"
                Component     = [string](Get-PropValue -Object $cn -Candidates @("displayName", "name", "connector"))
                ComponentId   = [string](Get-PropValue -Object $cn -Candidates @("connector", "connectorId", "id"))
                Details       = $(if ($tables) { "tables: " + ($tables -join ", ") } else { "" })
            })
            $added++
        }
        # Connectors known to the inventory but not returned by 'app info' (e.g. apps without source config).
        if ($connectors.Count -eq 0) {
            foreach ($id in @($app.ConnectorIds)) {
                $rows += [pscustomobject]($base + [ordered]@{ ComponentType = "Connector"; Component = ($id -replace '^shared_', ''); ComponentId = $id; Details = "from inventory" })
                $added++
            }
        }
        if ($app.HasCustomBackend) {
            $rows += [pscustomobject]($base + [ordered]@{ ComponentType = "Custom backend"; Component = "Custom middle tier"; ComponentId = ""; Details = "" })
            $added++
        }
        foreach ($pkg in @($app.NpmPackages)) {
            if (-not $pkg) { continue }
            $rows += [pscustomobject]($base + [ordered]@{ ComponentType = "npm package"; Component = [string]$pkg; ComponentId = ""; Details = "" })
            $added++
        }
        if ($added -eq 0) {
            $rows += [pscustomobject]($base + [ordered]@{ ComponentType = "None"; Component = "(no connectors or packages reported)"; ComponentId = ""; Details = "" })
        }
    }
    $path = Join-Path (Get-OutputFolder) ("app-components-{0}.csv" -f (Get-Date -Format "yyyyMMdd-HHmmss"))
    $rows | Export-Csv -NoTypeInformation -Encoding UTF8 -Path $path
    $connCount = @($rows | Where-Object { $_.ComponentType -eq "Connector" }).Count
    Add-Log -Box $LogBox -Text "Components report: $connCount connector(s), $(@($rows | Where-Object { $_.ComponentType -eq 'npm package' }).Count) npm package(s) across $(@($Apps).Count) app(s). Saved: $path"
    return $path
}

function Get-OrphanCandidates {
    # Orphan candidate: owner no longer resolvable in the directory and no other editor on the app.
    # Only apps whose owner is missing are checked for other editors (keeps large tenants fast).
    param(
        [object[]]$Apps,
        [System.Windows.Forms.TextBox]$LogBox,
        [switch]$NoExport
    )
    $graphToken = ""
    try { $graphToken = Get-ReadToken -Api "graph" } catch { }
    if (-not $graphToken) {
        Add-Log -Box $LogBox -Text "Orphan check needs directory access: run 'az login' or sign in via Block/Load details first."
        return @()
    }
    $ownerNames = Resolve-PrincipalNames -Ids @($Apps | ForEach-Object { $_.OwnerId }) -Token $graphToken
    $rows = @()
    $bulkIndex = 0
    foreach ($app in $Apps) {
        Update-BulkProgress -Operation "orphan check" -Index $bulkIndex -Total @($Apps).Count -Name $app.Name
        $bulkIndex++
        $err = ""
        $editors = $null
        $ownerKnown = ($app.OwnerId -and $app.OwnerId -ne "-")
        $ownerFound = ($ownerKnown -and $ownerNames.ContainsKey([string]$app.OwnerId))
        if ($ownerKnown -and -not $ownerFound) {
            try {
                $editors = @(Get-AppShareEntries -App $app | Where-Object { $_.Access -eq "Edit" -and $_.PrincipalId -ne $app.OwnerId }).Count
            } catch {
                $err = Get-FriendlyErrorMessage -Message $_.Exception.Message
            }
        }
        $isOrphan = ($ownerKnown -and -not $ownerFound -and $editors -eq 0)
        $app.OrphanStatus = if (-not $ownerKnown) { "Owner unknown" } elseif ($isOrphan) { "Orphan candidate" } elseif (-not $ownerFound) { "Owner missing (has editors)" } else { "OK" }
        $rows += [pscustomobject]@{
            Name             = $app.Name
            Owner            = $app.Owner
            OwnerId          = $app.OwnerId
            OwnerInDirectory = $(if (-not $ownerKnown) { "unknown" } elseif ($ownerFound) { "yes" } else { "no" })
            OtherEditors     = $(if ($null -eq $editors) { "" } else { $editors })
            Status           = $app.OrphanStatus
            Environment      = $app.EnvironmentName
            AppId            = $app.AppId
            Error            = $err
        }
    }
    Update-BulkProgress -Operation "orphan check" -Index @($Apps).Count -Total @($Apps).Count -Name ""
    Update-AppDerivedFields -Apps $Apps
    $orphans = @($Apps | Where-Object { $_.OrphanStatus -eq "Orphan candidate" })
    if (-not $NoExport) {
        $path = Join-Path (Get-OutputFolder) ("app-orphan-candidates-{0}.csv" -f (Get-Date -Format "yyyyMMdd-HHmmss"))
        $rows | Sort-Object -Property Status, Name | Export-Csv -NoTypeInformation -Encoding UTF8 -Path $path
        Add-Log -Box $LogBox -Text "Orphan report: $($orphans.Count) candidate(s) of $(@($rows).Count) app(s). Saved: $path"
    }
    foreach ($o in $orphans) { Add-Log -Box $LogBox -Text "  orphan candidate: $($o.Name) (owner $($o.Owner))" }
    return $orphans
}

function Get-AdminTokenCachePath {
    # One cached admin sign-in per tenant (switching ms CLI accounts never reuses another tenant's token).
    $suffix = if ($script:AdminTenant) { "-" + $script:AdminTenant } else { "" }
    return (Join-Path (Join-Path $HOME ".ms-cli") "appmanager-token$suffix.dat")
}

function Save-AdminRefreshToken {
    param([string]$RefreshToken)
    if (-not $RefreshToken) { return }
    Ensure-CmrCliCachePath
    # ConvertFrom-SecureString uses Windows DPAPI (current user only).
    $protected = ConvertTo-SecureString -String $RefreshToken -AsPlainText -Force | ConvertFrom-SecureString
    Set-Content -Path (Get-AdminTokenCachePath) -Value $protected -Encoding ASCII
}

function Read-AdminRefreshToken {
    $path = Get-AdminTokenCachePath
    if (-not (Test-Path $path)) { return "" }
    try {
        $secure = (Get-Content -Raw -Path $path).Trim() | ConvertTo-SecureString
        return [System.Net.NetworkCredential]::new("", $secure).Password
    } catch {
        return ""
    }
}

function Set-AdminTokenResult {
    param([string]$Scope, [object]$Result)
    $script:AdminTokens[$Scope] = [pscustomobject]@{
        AccessToken = [string]$Result.access_token
        ExpiresOn   = (Get-Date).AddSeconds([int]$Result.expires_in)
    }
    if ($Result.PSObject.Properties.Name -contains "refresh_token") {
        Save-AdminRefreshToken -RefreshToken ([string]$Result.refresh_token)
    }
}

function Get-OAuthErrorCode {
    param([object]$ErrorRecord)
    try { return [string](($ErrorRecord.ErrorDetails.Message | ConvertFrom-Json).error) } catch { return "" }
}

function Get-ActiveTenantId {
    # Tenant of the active 'ms' CLI account: homeAccountId is "<userObjectId>.<tenantId>".
    if ($AdminTenantId) { return $AdminTenantId }
    if ($script:AdminTenant) { return $script:AdminTenant }
    try {
        $status = Invoke-CmrJson -CommandArgs @("auth", "status")
        $active = Get-PropValue -Object $status -Candidates @("activeAccount")
        $homeId = [string](Get-PropValue -Object $active -Candidates @("homeAccountId"))
        if ($homeId -match '\.([0-9a-fA-F-]{36})$') { $script:AdminTenant = $Matches[1] }
    } catch { }
    return $script:AdminTenant
}

function Get-AppSettingsPath {
    $base = if ($PSScriptRoot) { $PSScriptRoot } else { [string]$PWD }
    return (Join-Path $base "appmanager.settings.json")
}

function Get-SavedClientId {
    param([string]$TenantId)
    $path = Get-AppSettingsPath
    if (-not (Test-Path $path)) { return "" }
    try {
        $settings = Get-Content -Raw -Path $path | ConvertFrom-Json
        $entry = Get-PropValue -Object $settings -Candidates @($TenantId)
        if ($null -eq $entry) { return "" }
        return [string](Get-PropValue -Object $entry -Candidates @("AdminClientId"))
    } catch { return "" }
}

function Save-ClientId {
    param([string]$TenantId, [string]$ClientId)
    $path = Get-AppSettingsPath
    $settings = [ordered]@{}
    if (Test-Path $path) {
        try { (Get-Content -Raw -Path $path | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $settings[$_.Name] = $_.Value } } catch { }
    }
    $settings[$TenantId] = [ordered]@{ AdminClientId = $ClientId; AppName = $AdminAppName; SavedOn = (Get-Date).ToString("s") }
    $settings | ConvertTo-Json -Depth 4 | Set-Content -Path $path -Encoding UTF8
}

function Find-AdminAppRegistration {
    # Looks up the admin app registration by name in the active tenant via Microsoft Graph (Azure CLI token).
    $graph = Get-AzAccessToken -Resource "https://graph.microsoft.com"
    if (-not $graph) { return "" }
    $filter = [Uri]::EscapeDataString("displayName eq '$($AdminAppName.Replace("'", "''"))'")
    try {
        $apps = Invoke-RestMethod -Headers @{ Authorization = "Bearer $graph" } -Uri "https://graph.microsoft.com/v1.0/applications?`$filter=$filter&`$select=appId"
        $first = @($apps.value | Where-Object { $_ })
        if ($first.Count -gt 0) { return [string]$first[0].appId }
    } catch { }
    return ""
}

function New-AdminAppRegistration {
    # Creates the public-client app registration with delegated Power Platform + Graph permissions and
    # tenant-wide admin consent. Requires an Azure CLI sign-in with Application Administrator (or higher).
    param([System.Windows.Forms.TextBox]$LogBox)
    $tenant = Get-ActiveTenantId
    $graph = Get-AzAccessToken -Resource "https://graph.microsoft.com"
    if (-not $graph) { throw "Azure CLI sign-in for tenant $tenant is required: run 'az login --tenant $tenant' as an admin, then retry." }
    $h = @{ Authorization = "Bearer $graph" }
    $get = { param($u) Invoke-RestMethod -Headers $h -Uri $u }
    $post = { param($u, $b) Invoke-RestMethod -Method Post -Headers $h -ContentType "application/json" -Uri $u -Body ($b | ConvertTo-Json -Depth 8) }
    $ppSp = @((& $get "https://graph.microsoft.com/v1.0/servicePrincipals?`$filter=appId eq '8578e004-a5c6-46e7-913e-12f58912df43'&`$select=id,oauth2PermissionScopes").value)[0]
    $graphSp = @((& $get "https://graph.microsoft.com/v1.0/servicePrincipals?`$filter=appId eq '00000003-0000-0000-c000-000000000000'&`$select=id,oauth2PermissionScopes").value)[0]
    if (-not $ppSp) { throw "The Power Platform API service principal is not present in tenant $tenant." }
    $scopeId = { param($sp, $name) [string](@($sp.oauth2PermissionScopes | Where-Object { $_.value -eq $name })[0].id) }
    $ppScopes = @("ManagedApps.ReadWrite.All", "ResourceQuery.Resources.Read")
    $app = & $post "https://graph.microsoft.com/v1.0/applications" @{
        displayName            = $AdminAppName
        signInAudience         = "AzureADMyOrg"
        isFallbackPublicClient = $true
        publicClient           = @{ redirectUris = @("http://localhost") }
        requiredResourceAccess = @(
            @{ resourceAppId = "8578e004-a5c6-46e7-913e-12f58912df43"; resourceAccess = @($ppScopes | ForEach-Object { @{ id = (& $scopeId $ppSp $_); type = "Scope" } }) },
            @{ resourceAppId = "00000003-0000-0000-c000-000000000000"; resourceAccess = @(@{ id = (& $scopeId $graphSp "User.ReadBasic.All"); type = "Scope" }) }
        )
    }
    $sp = & $post "https://graph.microsoft.com/v1.0/servicePrincipals" @{ appId = $app.appId }
    [void](& $post "https://graph.microsoft.com/v1.0/oauth2PermissionGrants" @{ clientId = $sp.id; consentType = "AllPrincipals"; resourceId = $ppSp.id; scope = ($ppScopes -join " ") })
    [void](& $post "https://graph.microsoft.com/v1.0/oauth2PermissionGrants" @{ clientId = $sp.id; consentType = "AllPrincipals"; resourceId = $graphSp.id; scope = "User.ReadBasic.All" })
    Save-ClientId -TenantId $tenant -ClientId $app.appId
    Add-Log -Box $LogBox -Text "Created app registration '$AdminAppName' ($($app.appId)) with admin consent in tenant $tenant."
    return [string]$app.appId
}

function Resolve-AdminAppConfig {
    # Finds tenant + client ID for admin calls (Block/Unblock, live status). Nothing is hardcoded.
    param([System.Windows.Forms.TextBox]$LogBox, [switch]$Interactive)
    $tenant = Get-ActiveTenantId
    if (-not $tenant) { return $false }
    if ($script:AdminClient -and $script:AdminTenant -eq $tenant) { return $true }
    $client = $AdminClientId
    if (-not $client) { $client = [string]$env:APPMANAGER_CLIENT_ID }
    if (-not $client) { $client = Get-SavedClientId -TenantId $tenant }
    if (-not $client) {
        $client = Find-AdminAppRegistration
        if ($client) { Save-ClientId -TenantId $tenant -ClientId $client }
    }
    if (-not $client -and $Interactive) {
        $msg = "No '$AdminAppName' app registration was found in tenant $tenant. It is needed for Block/Unblock and live status.`n`nCreate it now? (delegated permissions only, admin consent granted, no secrets; requires 'az login' as an admin)"
        $create = $false
        if ($script:Headless) {
            Write-Host $msg
            Write-Host "Run: .\AppManager_v2.ps1 -SetupAdminApp"
        } else {
            $create = ([System.Windows.Forms.MessageBox]::Show($msg, "App Manager - setup", [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question) -eq [System.Windows.Forms.DialogResult]::Yes)
        }
        if ($create) {
            try { $client = New-AdminAppRegistration -LogBox $LogBox } catch { Add-Log -Box $LogBox -Text "Setup failed: $($_.Exception.Message)" }
        }
    }
    if (-not $client) { return $false }
    $script:AdminTenant = $tenant
    $script:AdminClient = $client
    return $true
}
function Get-AdminAccessToken {
    # Token from the "App Manager Dashboard" app registration. Silent via cached refresh token;
    # with -Interactive, falls back to device-code sign-in.
    param(
        [string]$Scope = "https://api.powerplatform.com/.default",
        [switch]$Interactive,
        [System.Windows.Forms.TextBox]$LogBox
    )
    if (-not (Resolve-AdminAppConfig -LogBox $LogBox -Interactive:$Interactive)) { return "" }
    $cached = $script:AdminTokens[$Scope]
    if ($cached -and $cached.ExpiresOn -gt (Get-Date).AddMinutes(2)) { return $cached.AccessToken }

    $tokenUri = "https://login.microsoftonline.com/$($script:AdminTenant)/oauth2/v2.0/token"
    $refreshToken = Read-AdminRefreshToken
    if ($refreshToken) {
        try {
            $result = Invoke-RestMethod -Method Post -Uri $tokenUri -Body @{
                client_id = $script:AdminClient; grant_type = "refresh_token"; refresh_token = $refreshToken; scope = "$Scope offline_access"
            }
            Set-AdminTokenResult -Scope $Scope -Result $result
            return $script:AdminTokens[$Scope].AccessToken
        } catch {
        }
    }
    if (-not $Interactive) { return "" }

    $dc = Invoke-RestMethod -Method Post -Uri "https://login.microsoftonline.com/$($script:AdminTenant)/oauth2/v2.0/devicecode" -Body @{
        client_id = $script:AdminClient; scope = "$Scope offline_access"
    }
    try { [System.Windows.Forms.Clipboard]::SetText([string]$dc.user_code) } catch { }
    if ($script:Headless) {
        # No window: print the device-code instructions and poll until the admin completes sign-in.
        Write-Host "Admin sign-in required: $($dc.message)"
    } else {
        if ($LogBox) { Add-Log -Box $LogBox -Text "Admin sign-in: $($dc.message)" }
        Start-Process ([string]$dc.verification_uri)
        $answer = [System.Windows.Forms.MessageBox]::Show(
            "Admin sign-in is required for Block/Unblock.`n`nIn the browser page that opened, enter code:`n`n    $($dc.user_code)`n`n(copied to clipboard), sign in, then click OK.",
            "App Manager - Admin sign-in",
            [System.Windows.Forms.MessageBoxButtons]::OKCancel,
            [System.Windows.Forms.MessageBoxIcon]::Information
        )
        if ($answer -ne [System.Windows.Forms.DialogResult]::OK) { return "" }
    }

    $deadline = (Get-Date).AddSeconds([int]$dc.expires_in)
    $interval = [Math]::Max(2, [int]$dc.interval)
    while ((Get-Date) -lt $deadline) {
        try {
            $result = Invoke-RestMethod -Method Post -Uri $tokenUri -Body @{
                client_id = $script:AdminClient; grant_type = "urn:ietf:params:oauth:grant-type:device_code"; device_code = [string]$dc.device_code
            }
            Set-AdminTokenResult -Scope $Scope -Result $result
            if ($LogBox) { Add-Log -Box $LogBox -Text "Admin sign-in completed." }
            return $script:AdminTokens[$Scope].AccessToken
        } catch {
            $code = Get-OAuthErrorCode -ErrorRecord $_
            if ($code -ne "authorization_pending" -and $code -ne "slow_down") {
                throw "Admin sign-in failed: $code $($_.Exception.Message)"
            }
        }
        for ($w = 0; $w -lt ($interval * 10); $w++) {
            Start-Sleep -Milliseconds 100
            [System.Windows.Forms.Application]::DoEvents()
        }
    }
    throw "Admin sign-in timed out. Click Block/Unblock again to retry."
}

function Get-AzAccessToken {
    param([string]$Resource)
    if (-not (Get-Command az -ErrorAction SilentlyContinue)) { return "" }
    $azArgs = @("account", "get-access-token", "--resource", $Resource, "--query", "accessToken", "-o", "tsv")
    # Request the token for the same tenant as the active ms CLI account (az may hold several tenants).
    $tenant = Get-ActiveTenantId
    if ($tenant) { $azArgs += @("--tenant", $tenant) }
    $result = Invoke-NativeCapture -FilePath "az" -Arguments $azArgs
    if ($result.ExitCode -ne 0) { return "" }
    return ([string]$result.Output).Trim()
}

function Get-ReadToken {
    # Read-only calls (inventory, user names) work with either the app registration or Azure CLI.
    param([ValidateSet("powerplatform", "graph")][string]$Api)
    if ($Api -eq "powerplatform") {
        $token = Get-AdminAccessToken -Scope "https://api.powerplatform.com/.default"
        if (-not $token) { $token = Get-AzAccessToken -Resource "https://api.powerplatform.com" }
    } else {
        $token = Get-AdminAccessToken -Scope "https://graph.microsoft.com/User.ReadBasic.All"
        if (-not $token) { $token = Get-AzAccessToken -Resource "https://graph.microsoft.com" }
    }
    return $token
}

function Get-EnvironmentApiHost {
    param([string]$EnvironmentId)
    $id = (([string]$EnvironmentId).ToLowerInvariant() -replace "[^a-z0-9]", "")
    if ($id.Length -lt 4) { throw "Invalid environment ID '$EnvironmentId'." }
    return "{0}.{1}.environment.api.powerplatform.com" -f $id.Substring(0, $id.Length - 2), $id.Substring($id.Length - 2)
}

function Get-ManagedAppInventoryFromApi {
    # Same Power Platform inventory query the Microsoft 365 admin center "All apps" page uses.
    param([string]$Token)
    $queryTemplate = @'
{"Options":{"Top":500,"Skip":0,"SkipToken":"__SKIP__"},"TableName":"PowerPlatformResources","Clauses":[
{"$type":"where","FieldName":"type","Operator":"in~","Values":["'microsoft.powerapps/apps'"]},
{"$type":"where","FieldName":"properties.subType","Operator":"==","Values":["'microsoftApp'"]},
{"$type":"extend","FieldName":"joinKey","Expression":"tolower(tostring(properties.environmentId))"},
{"$type":"project","FieldList":["joinKey","name","type","location","properties"]},
{"$type":"join","JoinKind":"leftouter","LeftColumnName":"joinKey","RightColumnName":"joinKey","RightTable":{"TableName":"PowerPlatformResources","Clauses":[{"$type":"where","FieldName":"type","Operator":"==","Values":["'microsoft.powerplatform/environments'"]},{"$type":"project","FieldList":["joinKey = tolower(name)","environmentGroupId = tolower(properties.environmentGroupId)"]}]}},
{"$type":"join","JoinKind":"leftouter","LeftColumnName":"environmentGroupId","RightColumnName":"environmentGroupId","RightTable":{"TableName":"PowerPlatformResources","Clauses":[{"$type":"where","FieldName":"type","Operator":"==","Values":["'microsoft.powerplatform/environmentgroups'"]},{"$type":"project","FieldList":["environmentGroupId = tolower(name)","environmentGroupName = properties.displayName"]}]}},
{"$type":"join","JoinKind":"leftouter","RightTable":{"TableName":"PowerPlatformResources","Clauses":[{"$type":"where","FieldName":"type","Operator":"in~","Values":["'microsoft.powerplatformusage/usages'"]},{"$type":"project","FieldList":["usageJoinKey = tostring(properties.resourceId)","lastUsed = properties.lastUsed"]}]},"LeftColumnName":"name","RightColumnName":"usageJoinKey"}
]}
'@
    $rows = @()
    $skipToken = ""
    for ($page = 0; $page -lt 50; $page++) {
        $body = $queryTemplate.Replace("__SKIP__", $skipToken)
        $resp = Invoke-RestMethod -Method Post -Uri "https://api.powerplatform.com/resourcequery/resources/query?api-version=2024-10-01" `
            -Headers @{ Authorization = "Bearer $Token" } -ContentType "application/json" -Body $body
        $rows += @($resp.data)
        $skipToken = [string]$resp.skipToken
        if (-not $skipToken) { break }
    }
    return $rows
}

function Resolve-PrincipalNames {
    param([string[]]$Ids, [string]$Token)
    $map = @{}
    $unique = @($Ids | Where-Object { $_ -and $_ -match '^[0-9a-fA-F-]{36}$' } | Select-Object -Unique)
    foreach ($kind in @("users", "directoryObjects")) {
        $pending = @($unique | Where-Object { -not $map.ContainsKey($_) })
        for ($i = 0; $i -lt $pending.Count; $i += 20) {
            $chunk = @($pending[$i..([Math]::Min($i + 19, $pending.Count - 1))])
            $requests = @()
            for ($j = 0; $j -lt $chunk.Count; $j++) {
                $requests += @{ id = [string]$j; method = "GET"; url = "/$kind/$($chunk[$j])?`$select=id,displayName" }
            }
            try {
                $batch = Invoke-RestMethod -Method Post -Uri "https://graph.microsoft.com/v1.0/`$batch" -Headers @{ Authorization = "Bearer $Token" } `
                    -ContentType "application/json" -Body (@{ requests = $requests } | ConvertTo-Json -Depth 5)
            } catch {
                continue
            }
            foreach ($r in @($batch.responses)) {
                if ([int]$r.status -eq 200 -and $r.body -and $r.body.displayName) {
                    $map[[string]$r.body.id] = [string]$r.body.displayName
                }
            }
        }
    }
    return $map
}

function Get-ManagedAppRecord {
    param([string]$AppId, [string]$EnvironmentId, [string]$Token)
    $apiHost = Get-EnvironmentApiHost -EnvironmentId $EnvironmentId
    return Invoke-RestMethod -Method Get -Uri "https://$apiHost/managedapps/apps/$($AppId)?api-version=1" -Headers @{ Authorization = "Bearer $Token" }
}

function Set-AppQuarantineState {
    param([string]$AppId, [string]$EnvironmentId, [bool]$Blocked, [string]$Token)
    $apiHost = Get-EnvironmentApiHost -EnvironmentId $EnvironmentId
    $body = @{ QuarantineStatus = $(if ($Blocked) { 1 } else { 0 }) } | ConvertTo-Json -Compress
    try {
        $resp = Invoke-RestMethod -Method Post -Uri "https://$apiHost/managedapps/apps/$AppId/setAppQuarantineState?api-version=1" `
            -Headers @{ Authorization = "Bearer $Token" } -ContentType "application/json" -Body $body
    } catch {
        $detail = [string]$_.ErrorDetails.Message
        throw "setAppQuarantineState failed: $($_.Exception.Message) $detail"
    }
    return [string](Get-PropValue -Object $resp -Candidates @("quarantineStatus"))
}

function Update-InventoryFromAdminApi {
    # Fills Owner/Location/Created*/LastModified*/Status/Shared from the Power Platform inventory (admin view),
    # resolves user names via Graph, and adds tenant apps the signed-in user can't see via 'ms app list'.
    param(
        [object[]]$Apps,
        [System.Windows.Forms.TextBox]$LogBox,
        [switch]$IncludeLiveStatus
    )
    $ppToken = Get-ReadToken -Api "powerplatform"
    if (-not $ppToken) {
        if ($LogBox) { Add-Log -Box $LogBox -Text "App details skipped: sign in with 'az login' or use Block/Unblock once to enable admin details." }
        return @($Apps)
    }
    $rows = @(Get-ManagedAppInventoryFromApi -Token $ppToken)
    $byId = @{}
    foreach ($app in $Apps) { if ($app.AppId) { $byId[$app.AppId.ToLowerInvariant()] = $app } }
    $result = [System.Collections.ArrayList]@($Apps)
    $principalIds = @()
    foreach ($row in $rows) {
        $p = Get-PropValue -Object $row -Candidates @("properties")
        if ($null -eq $p) { continue }
        $prop = { param($name) [string](Get-PropValue -Object $p -Candidates @($name)) }
        $id = ([string](Get-PropValue -Object $row -Candidates @("name"))).ToLowerInvariant()
        if (-not $id) { continue }
        $app = $byId[$id]
        if (-not $app) {
            $app = New-AppRecord -AppId $id -Name (& $prop "displayName") -EnvironmentId (& $prop "environmentId") -Permission "admin" -Raw $row
            [void]$result.Add($app)
            $byId[$id] = $app
        }
        $location = [string](Get-PropValue -Object $row -Candidates @("location"))
        if ($location) { $app.Location = $location }
        if (& $prop "createdAt") { $app.CreatedOn = & $prop "createdAt" }
        if (& $prop "lastModifiedAt") { $app.LastModifiedOn = & $prop "lastModifiedAt" }
        if (& $prop "createdIn") { $app.CreatedIn = & $prop "createdIn" }
        $ownerId = & $prop "ownerId"
        if ($ownerId) { $app.OwnerId = $ownerId; $app.Owner = $ownerId; $principalIds += $ownerId }
        $createdBy = & $prop "createdBy"
        if ($createdBy) { $app.CreatedBy = $createdBy; $principalIds += $createdBy }
        $modifiedBy = & $prop "lastModifiedBy"
        if ($modifiedBy) { $app.LastModifiedBy = $modifiedBy; $principalIds += $modifiedBy }
        $envId = & $prop "environmentId"
        if ($envId) { $app.EnvironmentId = $envId; $app.EnvironmentGroup = $envId }
        $lastUsed = [string](Get-PropValue -Object $row -Candidates @("lastUsed"))
        if ($lastUsed) { $app.LastUsed = $lastUsed }
        $app.Status = if ((Get-PropValue -Object $p -Candidates @("isQuarantined")) -eq $true) { "Blocked" } else { "Active" }

        $sharing = Get-PropValue -Object $p -Candidates @("sharing")
        if ($sharing) {
            $editN = Get-ShareCountFromInventory -Node (Get-PropValue -Object $sharing -Candidates @("edit"))
            $runNode = Get-PropValue -Object $sharing -Candidates @("run")
            $playN = Get-ShareCountFromInventory -Node $runNode
            $tenantWide = ($runNode -and (Get-PropValue -Object $runNode -Candidates @("entireTenant")) -eq $true)
            $app.TenantWide = [bool]$tenantWide
            $guests = 0
            foreach ($node in @((Get-PropValue -Object $sharing -Candidates @("edit")), $runNode)) {
                if ($node) { $g = Get-PropValue -Object $node -Candidates @("guestUserCount"); if ($g) { $guests += [int]$g } }
            }
            $app.GuestCount = $guests
            # Inventory edit counts include the owner; ShareCount = grants beyond the owner.
            $app.ShareCount = [Math]::Max(0, $editN - 1) + $playN
            $app.Shared = if ($tenantWide) { "Entire tenant" } else { "Edit $editN / Play $playN" }
        }

        $connectorIds = @(@(Get-PropValue -Object $p -Candidates @("powerPlatformConnectors")) | Where-Object { $_ } |
            ForEach-Object { [string](Get-PropValue -Object $_ -Candidates @("connectorId")) } | Where-Object { $_ })
        $app.ConnectorIds = $connectorIds
        $app.Connectors = ($connectorIds | ForEach-Object { $_ -replace '^shared_', '' }) -join ", "
        $app.NpmPackages = @(@(Get-PropValue -Object $p -Candidates @("npmPackages")) | Where-Object { $_ } |
            ForEach-Object { [string](Get-PropValue -Object $_ -Candidates @("name")) } | Where-Object { $_ })
        $npmCount = Get-PropValue -Object $p -Candidates @("npmPackageCount")
        $app.NpmPackageCount = if ($npmCount) { [int]$npmCount } else { @($app.NpmPackages).Count }
        $app.HasCustomBackend = ((Get-PropValue -Object $p -Candidates @("hasCustomMiddleTier")) -eq $true)
    }

    if ($IncludeLiveStatus) {
        # The inventory index can lag ~15 minutes or miss apps; the per-app endpoint is authoritative.
        $adminToken = Get-AdminAccessToken -Scope "https://api.powerplatform.com/.default"
        if ($adminToken) {
            foreach ($app in $result) {
                if (-not $app.EnvironmentId -or $app.EnvironmentId -eq "unknown") { continue }
                try {
                    $rec = Get-ManagedAppRecord -AppId $app.AppId -EnvironmentId $app.EnvironmentId -Token $adminToken
                    $state = Get-PropValue -Object $rec -Candidates @("quarantineState")
                    $q = if ($state) { [string](Get-PropValue -Object $state -Candidates @("quarantineStatus")) } else { "" }
                    $app.Status = if ($q -match '^(?i:quarantined)$') { "Blocked" } else { "Active" }
                    $fill = @{
                        OwnerId = "ownerId"; Owner = "ownerId"; CreatedBy = "createdById"; LastModifiedBy = "lastModifiedById"
                        Location = "location"; CreatedOn = "createdTime"
                    }
                    foreach ($field in $fill.Keys) {
                        $value = [string](Get-PropValue -Object $rec -Candidates @($fill[$field]))
                        if ($value -and (-not $app.$field -or $app.$field -eq "-")) {
                            $app.$field = $value
                            if ($fill[$field] -match "Id$") { $principalIds += $value }
                        }
                    }
                } catch {
                    if ($LogBox) { Add-Log -Box $LogBox -Text "Live details skipped for $($app.Name): $($_.Exception.Message)" }
                }
            }
        }
    }

    if ($principalIds.Count -gt 0) {
        try {
            $graphToken = Get-ReadToken -Api "graph"
            if ($graphToken) {
                $names = Resolve-PrincipalNames -Ids $principalIds -Token $graphToken
                foreach ($app in $result) {
                    foreach ($field in @("Owner", "CreatedBy", "LastModifiedBy")) {
                        $value = [string]$app.$field
                        if ($value -and $names.ContainsKey($value)) { $app.$field = $names[$value] }
                    }
                }
            }
        } catch {
            if ($LogBox) { Add-Log -Box $LogBox -Text "User name lookup skipped: $($_.Exception.Message)" }
        }
    }
    Update-AppDerivedFields -Apps $result
    if ($LogBox) { Add-Log -Box $LogBox -Text "App details loaded from Power Platform inventory ($($rows.Count) app record(s))." }
    return @($result)
}

function Invoke-QuarantineOperation {
    param(
        [object[]]$Apps,
        [bool]$Blocked,
        [System.Windows.Forms.TextBox]$LogBox
    )
    $verb = if ($Blocked) { "block" } else { "unblock" }
    $action = if ($Blocked) { "Block" } else { "Unblock" }
    if ($script:DryRun) {
        $bulkIndex = 0
        foreach ($app in $Apps) {
            Update-BulkProgress -Operation $verb -Index $bulkIndex -Total @($Apps).Count -Name $app.Name
            $bulkIndex++
            Add-Log -Box $LogBox -Text "[DRY RUN] POST https://<env>.environment.api.powerplatform.com/managedapps/apps/$($app.AppId)/setAppQuarantineState {`"QuarantineStatus`":$(if ($Blocked) { 1 } else { 0 })}"
        }
        Update-BulkProgress -Operation $verb -Index @($Apps).Count -Total @($Apps).Count -Name ""
        return
    }
    $token = Get-AdminAccessToken -Scope "https://api.powerplatform.com/.default" -Interactive -LogBox $LogBox
    if (-not $token) {
        Add-Log -Box $LogBox -Text "$verb cancelled: admin sign-in was not completed."
        foreach ($app in $Apps) { Write-AuditEntry -Action $action -App $app -Result Failed -ErrorText "Admin sign-in not completed" }
        return
    }
    $failed = 0
    $bulkIndex = 0
    foreach ($app in $Apps) {
        Update-BulkProgress -Operation $verb -Index $bulkIndex -Total @($Apps).Count -Name $app.Name
        $bulkIndex++
        try {
            if (-not $app.EnvironmentId -or $app.EnvironmentId -eq "unknown") { throw "Environment ID is unknown; refresh inventory first." }
            $state = Set-AppQuarantineState -AppId $app.AppId -EnvironmentId $app.EnvironmentId -Blocked $Blocked -Token $token
            $app.Status = if ($Blocked) { "Blocked" } else { "Active" }
            Add-Log -Box $LogBox -Text "$verb OK: $($app.Name) [$state]"
            Write-AuditEntry -Action $action -App $app -Result Success -Details $state
        } catch {
            $failed++
            Add-Log -Box $LogBox -Text "$verb FAILED: $($app.Name) - $($_.Exception.Message)"
            Write-AuditEntry -Action $action -App $app -Result Failed -ErrorText $_.Exception.Message
        }
    }
    Update-BulkProgress -Operation $verb -Index @($Apps).Count -Total @($Apps).Count -Name ""
    Write-BulkSummary -LogBox $LogBox -Operation $verb -Total @($Apps).Count -Failed $failed
}

function New-AppRecord {
    param(
        [string]$AppId,
        [string]$Name,
        [string]$EnvironmentId,
        [string]$Permission = "",
        [string]$LastModifiedOn = "",
        [object]$Raw = $null
    )
    return [pscustomobject]@{
        AppId            = $AppId
        Name             = $Name
        Owner            = "-"
        Status           = "Active"
        Location         = "-"
        EnvironmentId    = $EnvironmentId
        EnvironmentGroup = $EnvironmentId
        EnvironmentName  = ""
        Shared           = "-"
        ShareCount       = 0
        TenantWide       = $false
        GuestCount       = 0
        CreatedOn        = "-"
        CreatedBy        = "-"
        LastModifiedOn   = $(if ($LastModifiedOn) { $LastModifiedOn } else { "-" })
        LastModifiedBy   = "-"
        LastUsed         = "-"
        IdleDays         = -1
        NeverUsed        = $false
        CreatedIn        = ""
        OwnerId          = "-"
        OrphanStatus     = ""
        ConnectorIds     = @()
        Connectors       = ""
        NpmPackages      = @()
        NpmPackageCount  = 0
        HasCustomBackend = $false
        RiskScore        = 0
        RiskFlags        = ""
        Permission       = $Permission
        Description      = ""
        Raw              = $Raw
    }
}

function Format-EnvironmentIdForCli {
    # CLI/API calls need the canonical GUID form; some sources return dash-less IDs (from host names).
    param([string]$EnvironmentId)
    if (-not $EnvironmentId) { return "" }
    if ($EnvironmentId -match '^(?i)default-[0-9a-f-]{36}$' -or $EnvironmentId -match '^[0-9a-fA-F-]{36}$') { return $EnvironmentId }
    $k = ($EnvironmentId.ToLowerInvariant() -replace "[^a-z0-9]", "")
    $dash = { param($h) "{0}-{1}-{2}-{3}-{4}" -f $h.Substring(0, 8), $h.Substring(8, 4), $h.Substring(12, 4), $h.Substring(16, 4), $h.Substring(20, 12) }
    if ($k -match '^default([0-9a-f]{32})$') { return "Default-" + (& $dash $Matches[1]) }
    if ($k -match '^[0-9a-f]{32}$') { return (& $dash $k) }
    return $EnvironmentId
}

function Get-AppConfigDirectory {
    # 'ms app share/unshare' read the target app from ms.config.json in the working directory.
    param([object]$App)
    $envId = Format-EnvironmentIdForCli -EnvironmentId $App.EnvironmentId
    if (-not $envId -or $envId -eq "unknown") { throw "Environment ID is unknown for '$($App.Name)'; refresh inventory first." }
    $dir = Join-Path (Join-Path $WorkspaceRoot "cfg") $App.AppId
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    @{ appId = $App.AppId; environmentId = $envId; version = "0.0" } | ConvertTo-Json | Set-Content -Path (Join-Path $dir "ms.config.json") -Encoding ASCII
    return $dir
}

function Format-RoleName {
    param([string]$Role)
    switch ($Role) {
        "MicrosoftAppReader" { return "App reader" }
        "MicrosoftAppContributor" { return "App contributor" }
        "MicrosoftAppTestOperator" { return "Test operator" }
        "RepositoryContributor" { return "Source repo contributor" }
        default { return $Role }
    }
}

function Get-AppShareEntries {
    # Returns one row per (principal, access level) for an app, plus tenant share links.
    param([object]$App)
    $envId = Format-EnvironmentIdForCli -EnvironmentId $App.EnvironmentId
    if (-not $envId -or $envId -eq "unknown") { throw "Environment ID is unknown; refresh inventory first." }
    $accessLabels = [ordered]@{ edit = "Edit"; play = "Play"; test = "Test operator" }
    $entries = @()
    foreach ($access in $accessLabels.Keys) {
        $resp = Invoke-CmrJson -CommandArgs @("app", "share", "list", "--app", $App.AppId, "--environment-id", $envId, "--access", $access)
        Assert-CmrSuccess -Response $resp -Operation "share list ($access)"
        $byPrincipal = [ordered]@{}
        foreach ($group in @(Get-PropValue -Object $resp -Candidates @("results"))) {
            if ($null -eq $group) { continue }
            $scope = [string](Get-PropValue -Object $group -Candidates @("scope"))
            foreach ($v in @(Get-PropValue -Object $group -Candidates @("value"))) {
                if ($null -eq $v) { continue }
                $principalId = [string](Get-PropValue -Object $v -Candidates @("principalObjectId", "principalId"))
                if ($byPrincipal.Contains($principalId)) {
                    $byPrincipal[$principalId].Scope = ($byPrincipal[$principalId].Scope + ", " + $scope)
                    continue
                }
                $byPrincipal[$principalId] = [pscustomobject]@{
                    App           = $App.Name
                    Access        = $accessLabels[$access]
                    Role          = Format-RoleName -Role ([string](Get-PropValue -Object $v -Candidates @("roleDefinitionName")))
                    Scope         = $scope
                    PrincipalType = [string](Get-PropValue -Object $v -Candidates @("principalType"))
                    Principal     = [string](Get-PropValue -Object $v -Candidates @("principalEmail", "principalDisplayName", "displayName"))
                    PrincipalId   = $principalId
                    GrantedOn     = [string](Get-PropValue -Object $v -Candidates @("createdOn"))
                    GrantedBy     = [string](Get-PropValue -Object $v -Candidates @("createdByPrincipalObjectId"))
                    Environment   = $App.EnvironmentName
                    AppId         = $App.AppId
                }
            }
        }
        $entries += @($byPrincipal.Values)
    }

    $links = Invoke-CmrJson -CommandArgs @("app", "share", "link", "list", "--app", $App.AppId, "--environment-id", $envId)
    Assert-CmrSuccess -Response $links -Operation "share link list"
    foreach ($l in @(Get-PropValue -Object $links -Candidates @("value", "items", "links"))) {
        if ($null -eq $l) { continue }
        $redeemed = @(Get-PropValue -Object $l -Candidates @("redeemedPrincipalIds") | Where-Object { $_ }).Count
        $url = [string](Get-PropValue -Object $l -Candidates @("shareLinkUrl", "url"))
        $entries += [pscustomobject]@{
            App           = $App.Name
            Access        = "Share link"
            Role          = Format-RoleName -Role ([string](Get-PropValue -Object $l -Candidates @("managedAppRoleName", "roleDefinitionName", "role")))
            Scope         = $url
            PrincipalType = "Tenant link"
            Principal     = "Anyone in the tenant with the link ($redeemed redeemed)"
            PrincipalId   = [string](Get-PropValue -Object $l -Candidates @("appShareLinkId", "id", "linkId"))
            GrantedOn     = [string](Get-PropValue -Object $l -Candidates @("createdOn", "createdAt", "createdTime"))
            GrantedBy     = [string](Get-PropValue -Object $l -Candidates @("createdByObjectId", "createdByPrincipalObjectId", "createdBy"))
            Environment   = $App.EnvironmentName
            AppId         = $App.AppId
        }
    }
    return $entries
}

function Get-SharingReport {
    param(
        [object[]]$Apps,
        [System.Windows.Forms.TextBox]$LogBox,
        [System.Windows.Forms.Label]$ProgressLabel
    )
    $rows = @()
    $i = 0
    foreach ($app in $Apps) {
        $i++
        if ($ProgressLabel) {
            $ProgressLabel.Text = "Reading sharing for $($app.Name) ($i/$(@($Apps).Count))..."
            [System.Windows.Forms.Application]::DoEvents()
        }
        $rows += [pscustomobject]@{
            App = $app.Name; Access = "Owner"; Role = "Owner"; Scope = "app"; PrincipalType = "User"
            Principal = $app.Owner; PrincipalId = $app.OwnerId; GrantedOn = $app.CreatedOn; GrantedBy = $app.CreatedBy
            Environment = $app.EnvironmentName; AppId = $app.AppId
        }
        try {
            $rows += @(Get-AppShareEntries -App $app)
        } catch {
            $rows += [pscustomobject]@{
                App = $app.Name; Access = "Error"; Role = ""; Scope = ""; PrincipalType = ""
                Principal = (Get-FriendlyErrorMessage -Message $_.Exception.Message); PrincipalId = ""; GrantedOn = ""; GrantedBy = ""
                Environment = $app.EnvironmentName; AppId = $app.AppId
            }
            if ($LogBox) { Add-Log -Box $LogBox -Text "Sharing lookup failed for $($app.Name): $(Get-FriendlyErrorMessage -Message $_.Exception.Message)" }
        }
    }

    $ids = @($rows | ForEach-Object { $_.PrincipalId; $_.GrantedBy } | Where-Object { $_ -match '^[0-9a-fA-F-]{36}$' })
    if ($ids.Count -gt 0) {
        try {
            $graphToken = Get-ReadToken -Api "graph"
            if ($graphToken) {
                $names = Resolve-PrincipalNames -Ids $ids -Token $graphToken
                foreach ($r in $rows) {
                    if ((-not $r.Principal -or $r.Principal -eq $r.PrincipalId -or $r.Principal -eq "-") -and $names.ContainsKey([string]$r.PrincipalId)) { $r.Principal = $names[[string]$r.PrincipalId] }
                    if ($names.ContainsKey([string]$r.GrantedBy)) { $r.GrantedBy = $names[[string]$r.GrantedBy] }
                }
            }
        } catch {
            if ($LogBox) { Add-Log -Box $LogBox -Text "Name lookup skipped: $($_.Exception.Message)" }
        }
    }
    return $rows
}

function Export-SharingReport {
    param([object[]]$Rows)
    if (-not $Rows -or @($Rows).Count -eq 0) { return $null }
    $path = Join-Path (Get-OutputFolder) ("app-sharing-report-{0}.csv" -f (Get-Date -Format "yyyyMMdd-HHmmss"))
    $Rows | Select-Object App, Access, Role, PrincipalType, Principal, PrincipalId, Scope, GrantedOn, GrantedBy, Environment, AppId |
        Export-Csv -NoTypeInformation -Encoding UTF8 -Path $path
    return $path
}

function Get-ShareCountFromInventory {
    param([object]$Node)
    if ($null -eq $Node) { return 0 }
    $total = 0
    foreach ($k in @("userCount", "groupCount", "servicePrincipalCount", "guestUserCount")) {
        $v = Get-PropValue -Object $Node -Candidates @($k)
        if ($v) { $total += [int]$v }
    }
    return $total
}

function New-UiTheme {
    $rgb = { param($r, $g, $b) [System.Drawing.Color]::FromArgb($r, $g, $b) }
    return @{
        Bg           = & $rgb 243 245 248
        Surface      = [System.Drawing.Color]::White
        Border       = & $rgb 218 222 228
        Text         = & $rgb 32 31 30
        Muted        = & $rgb 96 94 92
        Brand        = & $rgb 15 108 189
        BrandHover   = & $rgb 17 94 163
        Header       = & $rgb 22 37 66
        HeaderMuted  = & $rgb 176 194 219
        Success      = & $rgb 16 124 16
        Danger       = & $rgb 196 43 28
        DangerHover  = & $rgb 164 38 44
        Warning      = & $rgb 202 80 16
        WarningHover = & $rgb 170 66 10
        Purple       = & $rgb 92 46 145
        Hover        = & $rgb 240 242 245
        Selection    = & $rgb 222 236 249
        Alt          = & $rgb 250 251 252
        GridLine     = & $rgb 235 237 240
        HeaderCell   = & $rgb 248 249 251
        LogBg        = & $rgb 30 32 36
        LogText      = & $rgb 214 218 224
    }
}

function New-UiFont {
    param(
        [float]$Size = 9.75,
        [System.Drawing.FontStyle]$Style = [System.Drawing.FontStyle]::Regular,
        [string]$Family = "Segoe UI"
    )
    return New-Object System.Drawing.Font($Family, $Size, $Style)
}

function New-UiButton {
    param(
        [string]$Text,
        [ValidateSet("primary", "secondary", "danger", "warning")]
        [string]$Kind = "secondary",
        [string]$ToolTip = ""
    )
    $t = $script:Theme
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $Text
    $b.FlatStyle = "Flat"
    $b.Font = New-UiFont 9.5
    $b.AutoSize = $true
    $b.MinimumSize = New-Object System.Drawing.Size(84, 32)
    $b.Height = 32
    $b.Padding = New-Object System.Windows.Forms.Padding(8, 0, 8, 0)
    $b.Margin = New-Object System.Windows.Forms.Padding(0, 4, 8, 4)
    $b.Cursor = [System.Windows.Forms.Cursors]::Hand
    $b.UseVisualStyleBackColor = $false
    $b.FlatAppearance.BorderSize = 1
    switch ($Kind) {
        "primary" {
            $b.BackColor = $t.Brand; $b.ForeColor = [System.Drawing.Color]::White
            $b.FlatAppearance.BorderColor = $t.Brand; $b.FlatAppearance.MouseOverBackColor = $t.BrandHover
        }
        "danger" {
            $b.BackColor = $t.Danger; $b.ForeColor = [System.Drawing.Color]::White
            $b.FlatAppearance.BorderColor = $t.Danger; $b.FlatAppearance.MouseOverBackColor = $t.DangerHover
        }
        "warning" {
            $b.BackColor = $t.Warning; $b.ForeColor = [System.Drawing.Color]::White
            $b.FlatAppearance.BorderColor = $t.Warning; $b.FlatAppearance.MouseOverBackColor = $t.WarningHover
        }
        default {
            $b.BackColor = $t.Surface; $b.ForeColor = $t.Text
            $b.FlatAppearance.BorderColor = $t.Border; $b.FlatAppearance.MouseOverBackColor = $t.Hover
        }
    }
    if ($ToolTip -and $script:ToolTip) { $script:ToolTip.SetToolTip($b, $ToolTip) }
    return $b
}

function New-UiLabel {
    param([string]$Text, [float]$Size = 9.5, [switch]$Bold, [System.Drawing.Color]$Color = [System.Drawing.Color]::Empty, [int]$TopMargin = 10)
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $Text
    $l.UseMnemonic = $false
    $l.AutoSize = $true
    $l.Font = if ($Bold) { New-UiFont $Size ([System.Drawing.FontStyle]::Bold) } else { New-UiFont $Size }
    $l.ForeColor = if ($Color -ne [System.Drawing.Color]::Empty) { $Color } else { $script:Theme.Muted }
    $l.Margin = New-Object System.Windows.Forms.Padding(0, $TopMargin, 6, 0)
    return $l
}

function New-UiCombo {
    param([int]$Width, [string[]]$Items = @())
    $c = New-Object System.Windows.Forms.ComboBox
    $c.DropDownStyle = "DropDownList"
    $c.FlatStyle = "Flat"
    $c.Width = $Width
    $c.Font = New-UiFont 9.5
    $c.Margin = New-Object System.Windows.Forms.Padding(0, 7, 14, 0)
    foreach ($i in $Items) { [void]$c.Items.Add($i) }
    if ($c.Items.Count -gt 0) { $c.SelectedIndex = 0 }
    return $c
}

function New-UiSection {
    param([string]$Title)
    $t = $script:Theme
    $panel = New-Object System.Windows.Forms.Panel
    $panel.BackColor = $t.Surface
    $panel.Dock = "Fill"
    $panel.Padding = New-Object System.Windows.Forms.Padding(12, 6, 8, 4)
    $panel.Margin = New-Object System.Windows.Forms.Padding(0, 0, 10, 0)
    $flow = New-Object System.Windows.Forms.FlowLayoutPanel
    $flow.Dock = "Fill"
    $flow.WrapContents = $true
    $caption = New-Object System.Windows.Forms.Label
    $caption.Text = $Title.ToUpperInvariant()
    $caption.UseMnemonic = $false
    $caption.Font = New-UiFont 8.25 ([System.Drawing.FontStyle]::Bold)
    $caption.ForeColor = $t.Muted
    $caption.Dock = "Top"
    $caption.Height = 20
    $panel.Controls.Add($flow)
    $panel.Controls.Add($caption)
    return [pscustomobject]@{ Panel = $panel; Flow = $flow }
}

function New-KpiCard {
    param([string]$Title, [System.Drawing.Color]$Accent)
    $t = $script:Theme
    $card = New-Object System.Windows.Forms.Panel
    $card.Size = New-Object System.Drawing.Size(180, 68)
    $card.BackColor = $t.Surface
    $card.Margin = New-Object System.Windows.Forms.Padding(0, 0, 12, 0)
    $bar = New-Object System.Windows.Forms.Panel
    $bar.Dock = "Left"
    $bar.Width = 4
    $bar.BackColor = $Accent
    $titleLabel = New-Object System.Windows.Forms.Label
    $titleLabel.Text = $Title
    $titleLabel.Font = New-UiFont 9
    $titleLabel.ForeColor = $t.Muted
    $titleLabel.Location = New-Object System.Drawing.Point(16, 8)
    $titleLabel.AutoSize = $true
    $value = New-Object System.Windows.Forms.Label
    $value.Text = "0"
    $value.Font = New-UiFont 18 ([System.Drawing.FontStyle]::Bold)
    $value.ForeColor = $t.Text
    $value.Location = New-Object System.Drawing.Point(13, 28)
    $value.AutoSize = $true
    $card.Controls.AddRange(@($titleLabel, $value, $bar))
    return [pscustomobject]@{ Panel = $card; Value = $value }
}

function Set-GridStyle {
    param([System.Windows.Forms.DataGridView]$Grid)
    $t = $script:Theme
    $Grid.Dock = "Fill"
    $Grid.BorderStyle = "None"
    $Grid.BackgroundColor = $t.Surface
    $Grid.CellBorderStyle = "SingleHorizontal"
    $Grid.GridColor = $t.GridLine
    $Grid.RowHeadersVisible = $false
    $Grid.AllowUserToAddRows = $false
    $Grid.AllowUserToDeleteRows = $false
    $Grid.AllowUserToResizeRows = $false
    $Grid.SelectionMode = "FullRowSelect"
    $Grid.MultiSelect = $true
    $Grid.AutoSizeColumnsMode = "Fill"
    $Grid.EnableHeadersVisualStyles = $false
    $Grid.ColumnHeadersBorderStyle = "None"
    $Grid.ColumnHeadersHeightSizeMode = "DisableResizing"
    $Grid.ColumnHeadersHeight = 38
    $Grid.ColumnHeadersDefaultCellStyle.BackColor = $t.HeaderCell
    $Grid.ColumnHeadersDefaultCellStyle.ForeColor = $t.Muted
    $Grid.ColumnHeadersDefaultCellStyle.SelectionBackColor = $t.HeaderCell
    $Grid.ColumnHeadersDefaultCellStyle.Font = New-UiFont 9.25 ([System.Drawing.FontStyle]::Bold)
    $Grid.ColumnHeadersDefaultCellStyle.Padding = New-Object System.Windows.Forms.Padding(6, 0, 0, 0)
    $Grid.DefaultCellStyle.Font = New-UiFont 9.75
    $Grid.DefaultCellStyle.ForeColor = $t.Text
    $Grid.DefaultCellStyle.SelectionBackColor = $t.Selection
    $Grid.DefaultCellStyle.SelectionForeColor = $t.Text
    $Grid.DefaultCellStyle.Padding = New-Object System.Windows.Forms.Padding(6, 0, 0, 0)
    $Grid.AlternatingRowsDefaultCellStyle.BackColor = $t.Alt
    $Grid.RowTemplate.Height = 34
    try {
        $prop = $Grid.GetType().GetProperty("DoubleBuffered", [System.Reflection.BindingFlags]"NonPublic,Instance")
        $prop.SetValue($Grid, $true, $null)
    } catch { }
}

function Set-CueBanner {
    param([System.Windows.Forms.TextBox]$TextBox, [string]$Text)
    try {
        if (-not ("AppManager.Native" -as [type])) {
            Add-Type -Namespace AppManager -Name Native -MemberDefinition '[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr SendMessage(IntPtr hWnd, int msg, IntPtr wParam, string lParam);'
        }
        [void][AppManager.Native]::SendMessage($TextBox.Handle, 0x1501, [IntPtr]1, $Text)
    } catch { }
}

function Format-UiDate {
    param([string]$Value)
    if (-not $Value -or $Value -eq "-") { return "-" }
    try {
        return ([DateTimeOffset]::Parse($Value, [System.Globalization.CultureInfo]::InvariantCulture)).LocalDateTime.ToString("yyyy-MM-dd HH:mm")
    } catch {
        return $Value
    }
}

function Bind-SharingGrid {
    param(
        [System.Windows.Forms.DataGridView]$Grid,
        [object[]]$Rows
    )
    $table = New-Object System.Data.DataTable
    foreach ($c in @("App", "Access", "Principal", "PrincipalType", "Role", "GrantedOn", "GrantedBy", "Scope", "Environment", "PrincipalId", "AppId")) {
        [void]$table.Columns.Add($c)
    }
    foreach ($r in $Rows) {
        [void]$table.Rows.Add($r.App, $r.Access, $r.Principal, $r.PrincipalType, $r.Role, (Format-UiDate $r.GrantedOn), $r.GrantedBy, $r.Scope, $r.Environment, $r.PrincipalId, $r.AppId)
    }
    $Grid.DataSource = $table
    $weights = @{ App = 16; Access = 9; Principal = 20; PrincipalType = 8; Role = 14; GrantedOn = 11; GrantedBy = 12; Scope = 7; Environment = 12; PrincipalId = 15; AppId = 15 }
    $headers = @{ PrincipalType = "Type"; GrantedOn = "Granted"; GrantedBy = "Granted by"; PrincipalId = "Principal ID"; AppId = "App ID" }
    foreach ($col in $Grid.Columns) {
        $col.ReadOnly = $true
        if ($weights.ContainsKey($col.Name)) { $col.FillWeight = $weights[$col.Name] }
        if ($headers.ContainsKey($col.Name)) { $col.HeaderText = $headers[$col.Name] }
    }
}

function Get-OutputFolder {
    $folder = if ($script:OutputFolderPath) { $script:OutputFolderPath } else { [string]$PWD }
    if (-not (Test-Path $folder)) { New-Item -ItemType Directory -Force -Path $folder | Out-Null }
    return $folder
}

function Get-AuditLogPath {
    if ($AuditLogPath) { return $AuditLogPath }
    $base = if ($PSScriptRoot) { $PSScriptRoot } else { [string]$PWD }
    return (Join-Path $base "app-manager-audit.csv")
}

function Write-AuditEntry {
    # Appends one row per live change to the audit CSV (dry runs are not recorded).
    param(
        [string]$Action,
        [object]$App,
        [ValidateSet("Success", "Failed")]
        [string]$Result,
        [string]$Details = "",
        [string]$ErrorText = ""
    )
    if ($Result -eq "Failed") { $script:RunFailures++ }
    if ($script:DryRun) { return }
    $row = [pscustomobject]@{
        TimestampUtc  = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        Operator      = $script:ActiveAccount
        Machine       = $env:COMPUTERNAME
        Mode          = $(if ($script:Headless) { "CLI" } else { "Dashboard" })
        Action        = $Action
        AppName       = $(if ($App) { [string]$App.Name } else { "" })
        AppId         = $(if ($App) { [string]$App.AppId } else { "" })
        EnvironmentId = $(if ($App) { [string]$App.EnvironmentId } else { "" })
        Result        = $Result
        Details       = $Details
        Error         = $ErrorText
    }
    try {
        $row | Export-Csv -Path (Get-AuditLogPath) -Append -NoTypeInformation -Encoding UTF8
    } catch {
    }
}

function Update-AppDerivedFields {
    # Computes idle days (stale detection) and risk flags from inventory data.
    param([object[]]$Apps)
    $now = Get-Date
    $sensitive = @($SensitiveConnectors | ForEach-Object { ([string]$_).ToLowerInvariant() })
    $flaggedPkgs = @($FlaggedNpmPackages | ForEach-Object { ([string]$_).ToLowerInvariant() })
    foreach ($app in $Apps) {
        $lastUsed = $null
        $created = $null
        try { if ($app.LastUsed -and $app.LastUsed -ne "-") { $lastUsed = ([DateTimeOffset]::Parse($app.LastUsed, [System.Globalization.CultureInfo]::InvariantCulture)).LocalDateTime } } catch { }
        try { if ($app.CreatedOn -and $app.CreatedOn -ne "-") { $created = ([DateTimeOffset]::Parse($app.CreatedOn, [System.Globalization.CultureInfo]::InvariantCulture)).LocalDateTime } } catch { }
        if ($lastUsed) {
            $app.IdleDays = [int][Math]::Floor(($now - $lastUsed).TotalDays)
            $app.NeverUsed = $false
        } elseif ($created) {
            $app.IdleDays = [int][Math]::Floor(($now - $created).TotalDays)
            $app.NeverUsed = $true
        } else {
            $app.IdleDays = -1
        }

        $flags = @()
        if ($app.TenantWide) { $flags += "Tenant-wide link" }
        if ($app.GuestCount -gt 0) { $flags += "Guest access ($($app.GuestCount))" }
        if ($app.HasCustomBackend) { $flags += "Custom backend" }
        foreach ($c in @($app.ConnectorIds)) {
            if ($c -and $sensitive -contains ([string]$c).ToLowerInvariant()) { $flags += "Sensitive connector: $(([string]$c) -replace '^shared_', '')" }
        }
        foreach ($pkg in @($app.NpmPackages)) {
            if ($pkg -and $flaggedPkgs -contains ([string]$pkg).ToLowerInvariant()) { $flags += "Flagged package: $pkg" }
        }
        if ($app.OrphanStatus -eq "Orphan candidate") { $flags += "Orphaned" }
        $app.RiskFlags = $flags -join "; "
        $app.RiskScore = $flags.Count
    }
}

function Get-CurrentUserObjectId {
    if ($script:CurrentUserObjectId) { return $script:CurrentUserObjectId }
    try {
        $token = Get-ReadToken -Api "powerplatform"
        $payload = $token.Split(".")[1].Replace("-", "+").Replace("_", "/")
        $payload = $payload.PadRight([int]([Math]::Ceiling($payload.Length / 4.0) * 4), "=")
        $claims = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($payload)) | ConvertFrom-Json
        $script:CurrentUserObjectId = [string]$claims.oid
    } catch {
        $script:CurrentUserObjectId = ""
    }
    return $script:CurrentUserObjectId
}

function Export-RiskReport {
    param([object[]]$Apps)
    if (-not $Apps -or @($Apps).Count -eq 0) { return $null }
    $path = Join-Path (Get-OutputFolder) ("app-risk-report-{0}.csv" -f (Get-Date -Format "yyyyMMdd-HHmmss"))
    $Apps | Sort-Object -Property @{ Expression = "RiskScore"; Descending = $true }, Name |
        Select-Object Name, RiskScore, RiskFlags, Connectors, NpmPackageCount, HasCustomBackend, GuestCount, TenantWide, Shared, Owner, Status, EnvironmentName, AppId |
        Export-Csv -NoTypeInformation -Encoding UTF8 -Path $path
    return $path
}

function New-AppShareLink {
    param([object]$App)
    $envId = Format-EnvironmentIdForCli -EnvironmentId $App.EnvironmentId
    $resp = Invoke-CmrJson -CommandArgs @("app", "share", "link", "create", "--app", $App.AppId, "--environment-id", $envId)
    Assert-CmrSuccess -Response $resp -Operation "Create share link"
    return [pscustomobject]@{
        LinkId = [string](Get-PropValue -Object $resp -Candidates @("appShareLinkId", "linkId", "id"))
        Url    = [string](Get-PropValue -Object $resp -Candidates @("shareLinkUrl", "url"))
    }
}

function Remove-AppShareLink {
    param([object]$App, [string]$LinkId)
    $envId = Format-EnvironmentIdForCli -EnvironmentId $App.EnvironmentId
    $resp = Invoke-CmrJson -CommandArgs @("app", "share", "link", "revoke", "--link-id", $LinkId, "--app", $App.AppId, "--environment-id", $envId, "--force")
    Assert-CmrSuccess -Response $resp -Operation "Revoke share link $LinkId"
}

function Invoke-LinkOperation {
    # create: one new tenant share link per app. revoke: revokes all links of each app (or only -LinkIds when given).
    param(
        [ValidateSet("create", "revoke")]
        [string]$Mode,
        [object[]]$Apps,
        [hashtable]$LinkIdsByApp = $null,
        [System.Windows.Forms.TextBox]$LogBox
    )
    $action = if ($Mode -eq "create") { "CreateLink" } else { "RevokeLinks" }
    $created = @()
    $failed = 0
    $bulkIndex = 0
    foreach ($app in $Apps) {
        Update-BulkProgress -Operation "$Mode link" -Index $bulkIndex -Total @($Apps).Count -Name $app.Name
        $bulkIndex++
        if ($script:DryRun) {
            Add-Log -Box $LogBox -Text "[DRY RUN] $CmrCliCommand app share link $Mode --app $($app.AppId)"
            continue
        }
        try {
            if ($Mode -eq "create") {
                $link = New-AppShareLink -App $app
                $created += "$($app.Name): $($link.Url)"
                Add-Log -Box $LogBox -Text "link created: $($app.Name) -> $($link.Url)"
                Write-AuditEntry -Action $action -App $app -Result Success -Details "$($link.LinkId) $($link.Url)"
            } else {
                $ids = @()
                if ($LinkIdsByApp -and $LinkIdsByApp.ContainsKey($app.AppId)) {
                    $ids = @($LinkIdsByApp[$app.AppId])
                } else {
                    $envId = Format-EnvironmentIdForCli -EnvironmentId $app.EnvironmentId
                    $list = Invoke-CmrJson -CommandArgs @("app", "share", "link", "list", "--app", $app.AppId, "--environment-id", $envId)
                    Assert-CmrSuccess -Response $list -Operation "share link list"
                    $ids = @(@(Get-PropValue -Object $list -Candidates @("value", "items")) | Where-Object { $_ } | ForEach-Object { [string](Get-PropValue -Object $_ -Candidates @("appShareLinkId", "linkId", "id")) })
                }
                foreach ($id in $ids) { Remove-AppShareLink -App $app -LinkId $id }
                Add-Log -Box $LogBox -Text "links revoked: $($app.Name) ($($ids.Count))"
                Write-AuditEntry -Action $action -App $app -Result Success -Details ("revoked " + ($ids -join ","))
            }
        } catch {
            $failed++
            $err = Get-FriendlyErrorMessage -Message $_.Exception.Message
            Add-Log -Box $LogBox -Text "$Mode link FAILED: $($app.Name) - $err"
            Write-AuditEntry -Action $action -App $app -Result Failed -ErrorText $err
        }
    }
    Update-BulkProgress -Operation "$Mode link" -Index @($Apps).Count -Total @($Apps).Count -Name ""
    Write-BulkSummary -LogBox $LogBox -Operation "$Mode link" -Total @($Apps).Count -Failed $failed
    if ($created.Count -gt 0 -and -not $script:Headless) {
        try {
            [System.Windows.Forms.Clipboard]::SetText(($created -join [Environment]::NewLine))
            Add-Log -Box $LogBox -Text "Copied $($created.Count) link URL(s) to clipboard."
        } catch { }
    }
}

function Restore-AppAccess {
    # Re-applies the source app's sharing (edit/play/test), original owner and share link to a copied app.
    param(
        [object]$TargetApp,
        [object[]]$Entries,
        [string]$SourceOwnerId,
        [System.Windows.Forms.TextBox]$LogBox
    )
    $failed = 0
    $levels = [ordered]@{ "Edit" = "edit"; "Play" = "play"; "Test operator" = "test" }
    $dir = Get-AppConfigDirectory -App $TargetApp
    $me = Get-CurrentUserObjectId
    foreach ($label in $levels.Keys) {
        $ids = @($Entries | Where-Object { $_.Access -eq $label -and $_.PrincipalId -and $_.PrincipalId -ne $SourceOwnerId -and $_.PrincipalId -ne $me } |
            ForEach-Object { $_.PrincipalId } | Select-Object -Unique)
        for ($i = 0; $i -lt $ids.Count; $i += 50) {
            $chunk = @($ids[$i..([Math]::Min($i + 49, $ids.Count - 1))]) -join ","
            try {
                $resp = Invoke-CmrJson -CommandArgs @("app", "share", $chunk, "--app", $TargetApp.AppId, "--access", $levels[$label]) -WorkingDirectory $dir
                Assert-CmrSuccess -Response $resp -Operation "share $($levels[$label])"
                Add-Log -Box $LogBox -Text "  restored $label access for $(@($chunk.Split(',')).Count) principal(s)"
            } catch {
                $failed++
                Add-Log -Box $LogBox -Text "  restore $label access FAILED: $(Get-FriendlyErrorMessage -Message $_.Exception.Message)"
            }
        }
    }
    if ($SourceOwnerId -and $SourceOwnerId -ne "-" -and $SourceOwnerId -ne $me) {
        try {
            $resp = Invoke-CmrJson -CommandArgs @("admin", "add", "owner", $SourceOwnerId, "--app", $TargetApp.AppId, "--force")
            Assert-CmrSuccess -Response $resp -Operation "add owner"
            Add-Log -Box $LogBox -Text "  restored original owner ($SourceOwnerId)"
        } catch {
            $failed++
            Add-Log -Box $LogBox -Text "  restore owner FAILED: $(Get-FriendlyErrorMessage -Message $_.Exception.Message)"
        }
    }
    if (@($Entries | Where-Object { $_.Access -eq "Share link" }).Count -gt 0) {
        try {
            $link = New-AppShareLink -App $TargetApp
            Add-Log -Box $LogBox -Text "  recreated tenant share link (new URL): $($link.Url)"
        } catch {
            $failed++
            Add-Log -Box $LogBox -Text "  recreate share link FAILED: $(Get-FriendlyErrorMessage -Message $_.Exception.Message)"
        }
    }
    return $failed
}

function Get-FullInventory {
    # Apps from the CLI + Power Platform inventory, canonical environment IDs/names and derived fields.
    param([System.Windows.Forms.TextBox]$LogBox)
    $tenantEnvs = @()
    try {
        $tenantEnvs = @(Get-TenantEnvironmentsFromApi)
    } catch {
        Add-Log -Box $LogBox -Text "Environment list unavailable ($($_.Exception.Message)); using environments from apps."
    }
    $apps = @(Get-AppInventory -EnvironmentId "")
    $apps = @($apps | Group-Object AppId | ForEach-Object { $_.Group[0] })
    try {
        $live = [bool](Get-AdminAccessToken -Scope "https://api.powerplatform.com/.default")
        $apps = @(Update-InventoryFromAdminApi -Apps $apps -LogBox $LogBox -IncludeLiveStatus:$live)
    } catch {
        Add-Log -Box $LogBox -Text "Admin details unavailable: $($_.Exception.Message)"
    }

    $envModels = @($tenantEnvs | Group-Object EnvironmentId | ForEach-Object { $_.Group[0] } | Sort-Object DisplayName)
    if ($envModels.Count -eq 0) {
        $envModels = @($apps | Where-Object { $_.EnvironmentId -and $_.EnvironmentId -ne "unknown" } |
            Select-Object -ExpandProperty EnvironmentId -Unique | Sort-Object |
            ForEach-Object { [pscustomobject]@{ EnvironmentId = [string]$_; DisplayName = [string]$_ } })
    }
    $nameByKey = @{}
    $idByKey = @{}
    foreach ($env in $envModels) {
        $k = Get-EnvironmentMatchKey -EnvironmentId $env.EnvironmentId
        $nameByKey[$k] = [string]$env.DisplayName
        $idByKey[$k] = [string]$env.EnvironmentId
    }
    foreach ($app in $apps) {
        $k = Get-EnvironmentMatchKey -EnvironmentId $app.EnvironmentId
        if ($k -and $idByKey.ContainsKey($k)) {
            $app.EnvironmentId = $idByKey[$k]
            $app.EnvironmentGroup = $idByKey[$k]
        }
        $app.EnvironmentName = if ($k -and $nameByKey.ContainsKey($k)) { $nameByKey[$k] } else { $app.EnvironmentId }
    }
    Update-AppDerivedFields -Apps $apps
    return [pscustomobject]@{ Apps = $apps; Environments = $envModels; EnvNameByKey = $nameByKey }
}

function Get-StaleApps {
    param([object[]]$Apps, [int]$Days)
    return @($Apps | Where-Object { $_.IdleDays -ge $Days })
}

function Invoke-AppAction {
    # Single entry point used by the dashboard's CSV runner and the headless CLI mode.
    param(
        [string]$Action,
        [object[]]$Apps,
        [string]$Principals = "",
        [string]$Access = "play",
        [string]$TargetEnvironmentId = "",
        [bool]$PreserveAccess = $true,
        [int]$StaleDays = 90,
        [System.Windows.Forms.TextBox]$LogBox,
        [System.Windows.Forms.ProgressBar]$ProgressBar,
        [System.Windows.Forms.Label]$ProgressLabel
    )
    $principalCsv = (($Principals -split "[,;]") | ForEach-Object { $_.Trim() } | Where-Object { $_ }) -join ","
    $needsPrincipals = @("Share", "Unshare", "Reshare", "AddOwner", "RemoveOwner")
    if ($needsPrincipals -contains $Action -and -not $principalCsv) { throw "$Action requires principals (emails or object IDs)." }
    if (@("Share", "Unshare", "Reshare") -contains $Action -and @("play", "edit", "test") -notcontains $Access) { throw "Access must be play, edit or test." }
    switch ($Action) {
        "Block" { Invoke-QuarantineOperation -Apps $Apps -Blocked $true -LogBox $LogBox }
        "Unblock" { Invoke-QuarantineOperation -Apps $Apps -Blocked $false -LogBox $LogBox }
        "Delete" { [void](Remove-Apps -Apps $Apps -LogBox $LogBox) }
        "Share" { Invoke-ShareOperation -Mode share -Apps $Apps -PrincipalCsv $principalCsv -Access $Access -LogBox $LogBox }
        "Unshare" { Invoke-ShareOperation -Mode unshare -Apps $Apps -PrincipalCsv $principalCsv -Access $Access -LogBox $LogBox }
        "Reshare" { Invoke-ReshareOperation -Apps $Apps -PrincipalCsv $principalCsv -Access $Access -LogBox $LogBox }
        "AddOwner" { Invoke-OwnerOperation -Mode add -Apps $Apps -Principals @($principalCsv.Split(",")) -LogBox $LogBox }
        "RemoveOwner" { Invoke-OwnerOperation -Mode remove -Apps $Apps -Principals @($principalCsv.Split(",")) -LogBox $LogBox }
        { $_ -eq "Copy" -or $_ -eq "Move" } {
            if (-not $TargetEnvironmentId) { throw "$Action requires a target environment ID." }
            if (Test-IsDefaultEnvironmentId -EnvironmentId $TargetEnvironmentId) { throw "Copy/Move to the default environment is blocked by platform policy." }
            Copy-Or-MoveApps -Apps $Apps -TargetEnvironmentId $TargetEnvironmentId -Mode $Action.ToLowerInvariant() -PreserveAccess $PreserveAccess -LogBox $LogBox -ProgressBar $ProgressBar -ProgressLabel $ProgressLabel
        }
        "CreateLink" { Invoke-LinkOperation -Mode create -Apps $Apps -LogBox $LogBox }
        "RevokeLinks" { Invoke-LinkOperation -Mode revoke -Apps $Apps -LogBox $LogBox }
        "InventoryReport" { Add-Log -Box $LogBox -Text "Inventory report saved: $(Export-Inventory -Apps $Apps)" }
        "StaleReport" {
            $stale = Get-StaleApps -Apps $Apps -Days $StaleDays
            $path = Export-Inventory -Apps $stale -Prefix "app-stale-$($StaleDays)d"
            Add-Log -Box $LogBox -Text "Stale report: $($stale.Count) app(s) idle $StaleDays+ days. $(if ($path) { "Saved: $path" })"
        }
        "SharingReport" { Add-Log -Box $LogBox -Text "Sharing report saved: $(Export-SharingReport -Rows @(Get-SharingReport -Apps $Apps -LogBox $LogBox))" }
        "OrphanReport" { [void](Get-OrphanCandidates -Apps $Apps -LogBox $LogBox) }
        "RiskReport" { Add-Log -Box $LogBox -Text "Risk report saved: $(Export-RiskReport -Apps $Apps)" }
        default { throw "Unknown action '$Action'. Supported: $($script:SupportedActions -join ', ')" }
    }
}

function Import-BulkPlan {
    # Accepts a CSV with an AppId column (optional Action, Principals, Access, TargetEnvironmentId columns)
    # or a plain text file with one App ID per line. "*" as AppId means all apps.
    param(
        [string]$Path,
        [string]$DefaultAction = "",
        [string]$DefaultPrincipals = "",
        [string]$DefaultAccess = "play",
        [string]$DefaultTargetEnvironmentId = ""
    )
    if (-not (Test-Path $Path)) { throw "File not found: $Path" }
    $lines = @(Get-Content -Path $Path | Where-Object { $_.Trim() -and -not $_.Trim().StartsWith("#") })
    if ($lines.Count -eq 0) { return @() }
    $records = @()
    if ($lines[0] -match '(?i)(^|,)\s*"?AppId"?\s*(,|$)') {
        $records = @($lines | ConvertFrom-Csv)
    } else {
        $records = @($lines | ForEach-Object { [pscustomobject]@{ AppId = ($_.Split(",")[0]).Trim().Trim('"') } })
    }
    $plan = foreach ($r in $records) {
        $get = { param($name, $default) $v = [string](Get-PropValue -Object $r -Candidates @($name)); if ($v.Trim()) { $v.Trim() } else { $default } }
        $appId = & $get "AppId" ""
        if (-not $appId) { continue }
        [pscustomobject]@{
            AppId               = $appId
            Action              = & $get "Action" $DefaultAction
            Principals          = & $get "Principals" $DefaultPrincipals
            Access              = (& $get "Access" $DefaultAccess).ToLowerInvariant()
            TargetEnvironmentId = & $get "TargetEnvironmentId" $DefaultTargetEnvironmentId
        }
    }
    return @($plan)
}

function Invoke-BulkPlan {
    param(
        [object[]]$Plan,
        [object[]]$Inventory,
        [bool]$PreserveAccess = $true,
        [int]$StaleDays = 90,
        [System.Windows.Forms.TextBox]$LogBox,
        [System.Windows.Forms.ProgressBar]$ProgressBar,
        [System.Windows.Forms.Label]$ProgressLabel
    )
    $byId = @{}
    foreach ($app in $Inventory) { if ($app.AppId) { $byId[$app.AppId.ToLowerInvariant()] = $app } }
    $missing = @($Plan | Where-Object { $_.AppId -ne "*" -and -not $byId.ContainsKey($_.AppId.ToLowerInvariant()) })
    foreach ($m in $missing) {
        Add-Log -Box $LogBox -Text "Skipped unknown App ID: $($m.AppId)"
        $script:RunFailures++
    }
    $groups = @($Plan | Where-Object { $_.AppId -eq "*" -or $byId.ContainsKey($_.AppId.ToLowerInvariant()) } |
        Group-Object -Property Action, Principals, Access, TargetEnvironmentId)
    foreach ($g in $groups) {
        $first = $g.Group[0]
        if (-not $first.Action) {
            Add-Log -Box $LogBox -Text "Skipped $($g.Count) row(s) with no Action."
            $script:RunFailures++
            continue
        }
        $apps = @(if (@($g.Group | Where-Object { $_.AppId -eq "*" }).Count -gt 0) { $Inventory } else {
            $g.Group | ForEach-Object { $byId[$_.AppId.ToLowerInvariant()] } | Select-Object -Unique
        })
        Add-Log -Box $LogBox -Text "== $($first.Action) on $($apps.Count) app(s)$(if ($first.Principals) { " | principals: $($first.Principals)" })$(if ($first.TargetEnvironmentId) { " | target: $($first.TargetEnvironmentId)" })"
        try {
            Invoke-AppAction -Action $first.Action -Apps $apps -Principals $first.Principals -Access $first.Access -TargetEnvironmentId $first.TargetEnvironmentId `
                -PreserveAccess $PreserveAccess -StaleDays $StaleDays -LogBox $LogBox -ProgressBar $ProgressBar -ProgressLabel $ProgressLabel
        } catch {
            $script:RunFailures++
            Add-Log -Box $LogBox -Text "$($first.Action) failed: $(Get-FriendlyErrorMessage -Message $_.Exception.Message)"
        }
    }
}

function Invoke-HeadlessRun {
    # Non-interactive mode: .\AppManager_v2.ps1 -Action Block -AppIdsFile apps.csv [-Preview] [-Force]
    $script:Headless = $true
    $script:DryRun = [bool]$Preview
    $script:RunFailures = 0
    if ($OutputFolder) { $script:OutputFolderPath = $OutputFolder }
    Ensure-CliAvailable
    $auth = Get-AuthStatus
    if (-not $auth.SignedIn) {
        Write-Host "Not signed in to the ms CLI. Run 'ms auth login' first."
        return 2
    }
    $script:ActiveAccount = $auth.ActiveAccount

    $plan = @()
    if ($AppIdsFile) {
        $plan = @(Import-BulkPlan -Path $AppIdsFile -DefaultAction $Action -DefaultPrincipals $Principals -DefaultAccess $Access -DefaultTargetEnvironmentId $TargetEnvironmentId)
    } elseif ($AppIds) {
        $plan = @($AppIds | ForEach-Object { [pscustomobject]@{ AppId = $_; Action = $Action; Principals = $Principals; Access = $Access; TargetEnvironmentId = $TargetEnvironmentId } })
    } elseif ($Action -match "Report$") {
        $plan = @([pscustomobject]@{ AppId = "*"; Action = $Action; Principals = ""; Access = $Access; TargetEnvironmentId = "" })
    } else {
        Write-Host "Specify -AppIdsFile or -AppIds (use -AppIds '*' for all apps)."
        return 2
    }
    $unknownActions = @($plan | Where-Object { $_.Action -and $script:SupportedActions -notcontains $_.Action } | Select-Object -ExpandProperty Action -Unique)
    if ($unknownActions.Count -gt 0) {
        Write-Host "Unknown action(s): $($unknownActions -join ', '). Supported: $($script:SupportedActions -join ', ')"
        return 2
    }
    $destructive = @($plan | Where-Object { @("Delete", "Move") -contains $_.Action })
    if ($destructive.Count -gt 0 -and -not $Force -and -not $Preview) {
        Write-Host "The plan contains Delete/Move for $($destructive.Count) row(s). Re-run with -Force to confirm, or -Preview to see the plan."
        return 2
    }

    Write-Host "Loading inventory (signed in as $($script:ActiveAccount))..."
    $inv = Get-FullInventory
    Write-Host "Loaded $(@($inv.Apps).Count) app(s). Running $($plan.Count) plan row(s)$(if ($Preview) { ' in PREVIEW mode (no changes)' })..."
    $null = Invoke-BulkPlan -Plan $plan -Inventory $inv.Apps -PreserveAccess (-not $NoPreserveAccess) -StaleDays $StaleDays
    Write-Host "Finished. Failures: $($script:RunFailures). Audit log: $(Get-AuditLogPath)"
    if ($script:RunFailures -gt 0) { return 1 }
    return 0
}

function Copy-Or-MoveApps {
    param(
        [object[]]$Apps,
        [string]$TargetEnvironmentId,
        [ValidateSet("copy", "move")]
        [string]$Mode,
        # Re-apply the source app's sharing, original owner and share link to the new copy.
        [bool]$PreserveAccess = $true,
        [System.Windows.Forms.TextBox]$LogBox,
        [System.Windows.Forms.ProgressBar]$ProgressBar,
        [System.Windows.Forms.Label]$ProgressLabel
    )

    New-Item -ItemType Directory -Force -Path $WorkspaceRoot | Out-Null
    Enable-GitLongPathsForChildProcesses
    $appCount = @($Apps).Count
    if ($appCount -eq 0) { return }
    $stepsPerApp = $(if ($Mode -eq "move") { 8 } else { 7 }) + $(if ($PreserveAccess) { 1 } else { 0 })
    $action = if ($Mode -eq "move") { "Move" } else { "Copy" }
    $totalSteps = [Math]::Max(1, ($appCount * $stepsPerApp))
    $doneSteps = 0
    $failures = @()

    $setProgress = {
        param(
            [int]$Done,
            [int]$AppIndex,
            [int]$AppStep,
            [string]$AppName,
            [string]$Stage
        )
        $overallPct = [int][Math]::Min(100, [Math]::Round(($Done * 100.0) / $totalSteps))
        $appPct = [int][Math]::Min(100, [Math]::Round(($AppStep * 100.0) / $stepsPerApp))
        if ($ProgressBar) {
            $ProgressBar.Value = $overallPct
        }
        if ($ProgressLabel) {
            $ProgressLabel.Text = "Copy/Move status: $Mode $AppName ($AppIndex/$appCount) - app $appPct% | overall $overallPct% | $Stage"
        }
        [System.Windows.Forms.Application]::DoEvents()
    }

    if ($ProgressBar) { $ProgressBar.Value = 0 }
    if ($ProgressLabel) { $ProgressLabel.Text = "Copy/Move status: starting $Mode for $appCount app(s)..." }
    [System.Windows.Forms.Application]::DoEvents()

    for ($i = 0; $i -lt $appCount; $i++) {
        $app = $Apps[$i]
        $appIndex = $i + 1
        $appStep = 0
        $shortId = if ($app.AppId) { $app.AppId.Substring(0, [Math]::Min(8, $app.AppId.Length)) } else { "unknown" }
        # Keep run paths short: deep git object paths otherwise exceed the Windows 260-char limit during clone.
        $runStamp = "{0}{1}" -f (Get-Date -Format "MMddHHmmss"), ([guid]::NewGuid().ToString("N").Substring(0, 4))
        $runDir = Join-Path $WorkspaceRoot ("{0}-{1}" -f $shortId, $runStamp)
        $sourceDir = Join-Path $runDir "s"
        $targetDir = Join-Path $runDir "t"
        $targetName = if ($Mode -eq "move") { [string]$app.Name } else { "$($app.Name)-copy" }

        $plan = @(
            "$CmrCliCommand app clone --app $($app.AppId) `"$sourceDir`"",
            "Copy source to `"$targetDir`" (excluding .git, node_modules, dist, ms.config.json)",
            "git init -b main",
            "$CmrCliCommand app init --display-name `"$targetName`" --environment-id $TargetEnvironmentId --repo native",
            "git fetch origin; git reset --soft origin/main; git commit; git push -u origin main",
            "$CmrCliCommand app deploy --force"
        )
        if ($PreserveAccess) {
            $plan = @("Read source sharing (edit/play/test, share links) and owner") + $plan + @("Re-apply sharing, original owner and share link on the new app")
        }
        if ($Mode -eq "move") {
            $plan += "$CmrCliCommand app delete --app `"$($app.AppId)`" --environment-id $($app.EnvironmentId) --force"
        }

        if ($script:DryRun) {
            Add-Log -Box $LogBox -Text "[DRY RUN] $($app.Name)"
            $plan | ForEach-Object { Add-Log -Box $LogBox -Text "  $_" }
            $doneSteps += $stepsPerApp
            $appStep = $stepsPerApp
            & $setProgress -Done $doneSteps -AppIndex $appIndex -AppStep $appStep -AppName $app.Name -Stage "Dry run preview"
            continue
        }

        Add-Log -Box $LogBox -Text "Starting $Mode for $($app.Name)"
        & $setProgress -Done $doneSteps -AppIndex $appIndex -AppStep $appStep -AppName $app.Name -Stage "Preparing workspace"
        $createdTargetAppId = ""
        if (Test-Path $sourceDir) {
            Remove-Item -Path $sourceDir -Recurse -Force -ErrorAction SilentlyContinue
        }
        if (Test-Path $targetDir) {
            Remove-Item -Path $targetDir -Recurse -Force -ErrorAction SilentlyContinue
        }
        New-Item -ItemType Directory -Force -Path $runDir | Out-Null
        $skipSourceDelete = $false
        $restoreNote = ""
        try {
            $sourceEntries = @()
            if ($PreserveAccess) {
                try {
                    $sourceEntries = @(Get-AppShareEntries -App $app)
                    Add-Log -Box $LogBox -Text "Captured $($sourceEntries.Count) access entr(ies) from source."
                } catch {
                    $readErr = Get-FriendlyErrorMessage -Message $_.Exception.Message
                    if ($Mode -eq "move") { throw "Could not read source sharing, move cancelled to avoid losing access: $readErr" }
                    Add-Log -Box $LogBox -Text "Warning: could not read source sharing ($readErr); the copy will not include it."
                }
            }
            $cloneResp = Invoke-CmrJson -CommandArgs @("app", "clone", "--app", $app.AppId, $sourceDir)
            Assert-CmrSuccess -Response $cloneResp -Operation "Clone app '$($app.Name)'"
            $doneSteps++; $appStep++
            & $setProgress -Done $doneSteps -AppIndex $appIndex -AppStep $appStep -AppName $app.Name -Stage "Cloned source app"
            Copy-Item -Path $sourceDir -Destination $targetDir -Recurse -Force
            foreach ($excluded in @(".git", "node_modules", "dist", "ms.config.json")) {
                $excludedPath = Join-Path $targetDir $excluded
                if (Test-Path $excludedPath) { Remove-Item -Path $excludedPath -Recurse -Force }
            }
            $doneSteps++; $appStep++
            & $setProgress -Done $doneSteps -AppIndex $appIndex -AppStep $appStep -AppName $app.Name -Stage "Prepared target package"

            Assert-DeployableProject -WorkingDirectory $targetDir
            Invoke-Git -WorkingDirectory $targetDir -Arguments @("init", "-q", "-b", "main") | Out-Null
            $doneSteps++; $appStep++
            & $setProgress -Done $doneSteps -AppIndex $appIndex -AppStep $appStep -AppName $app.Name -Stage "Validated deployable source"

            # Platform-managed git (native) is used because external-artifact (--repo none) deploys require the
            # AllowExternalArtifactDeployment environment setting and otherwise fail with 502 on uploadBuild.
            $initResp = Invoke-CmrJson -CommandArgs @("app", "init", "--display-name", $targetName, "--environment-id", $TargetEnvironmentId, "--repo", "native") -WorkingDirectory $targetDir
            Assert-CmrSuccess -Response $initResp -Operation "Init target app '$targetName' in environment '$TargetEnvironmentId'"
            $createdTargetAppId = [string](Get-PropValue -Object $initResp -Candidates @("appId", "id"))
            $doneSteps++; $appStep++
            & $setProgress -Done $doneSteps -AppIndex $appIndex -AppStep $appStep -AppName $app.Name -Stage "Initialized target app"

            Add-Log -Box $LogBox -Text "Pushing source to target repository (a one-time browser sign-in may appear per environment)..."
            Publish-SourceToTargetRepo -WorkingDirectory $targetDir -CommitMessage "Copy of '$($app.Name)' ($($app.AppId))"
            $doneSteps++; $appStep++
            & $setProgress -Done $doneSteps -AppIndex $appIndex -AppStep $appStep -AppName $app.Name -Stage "Pushed source to target repo"

            $deployResp = $null
            $deployOk = $false
            for ($deployAttempt = 1; $deployAttempt -le 3; $deployAttempt++) {
                $deployResp = Invoke-CmrJson -CommandArgs @("app", "deploy", "--force") -WorkingDirectory $targetDir
                $deploySuccess = $true
                if ($deployResp -and $deployResp.PSObject.Properties.Name -contains "success") {
                    $deploySuccess = [bool]$deployResp.success
                }
                if ($deploySuccess) {
                    $deployOk = $true
                    break
                }

                $deployErr = [string](Get-PropValue -Object $deployResp -Candidates @("errorMessage", "message", "error"))
                $isTransient = ($deployErr -match "BadGateway|uploadBuild|could not be completed")
                if ($isTransient -and $deployAttempt -lt 3) {
                    Add-Log -Box $LogBox -Text "Deploy transient failure (attempt $deployAttempt/3). Checking publish status before retry..."
                    if ($createdTargetAppId) {
                        $check = Get-AppPublishState -AppId $createdTargetAppId -EnvironmentId $TargetEnvironmentId
                        if ($check.Published) {
                            Add-Log -Box $LogBox -Text "Target became Published after transient deploy error."
                            $deployOk = $true
                            break
                        }
                    }
                    Add-Log -Box $LogBox -Text "Retrying deploy..."
                    Start-Sleep -Seconds 4
                    continue
                }
                Assert-CmrSuccess -Response $deployResp -Operation "Deploy target app '$targetName'"
            }
            if (-not $deployOk) {
                Assert-CmrSuccess -Response $deployResp -Operation "Deploy target app '$targetName'"
            }
            $doneSteps++; $appStep++
            & $setProgress -Done $doneSteps -AppIndex $appIndex -AppStep $appStep -AppName $app.Name -Stage "Deployed to target"

            $deployedCommit = [string](Get-PropValue -Object $deployResp -Candidates @("commitHash", "commit"))
            if (-not $deployedCommit -and $createdTargetAppId) {
                $publishState = Get-AppPublishState -AppId $createdTargetAppId -EnvironmentId $TargetEnvironmentId
                if (-not $publishState.Published) {
                    throw "Target app '$targetName' has no deployed commit after deploy."
                }
            }
            Add-Log -Box $LogBox -Text "Deployed '$targetName' [$createdTargetAppId] commit $deployedCommit"
            $doneSteps++; $appStep++
            & $setProgress -Done $doneSteps -AppIndex $appIndex -AppStep $appStep -AppName $app.Name -Stage "Verified target published"

            if ($PreserveAccess) {
                $targetApp = New-AppRecord -AppId $createdTargetAppId -Name $targetName -EnvironmentId $TargetEnvironmentId
                Add-Log -Box $LogBox -Text "Restoring sharing and owner on '$targetName'..."
                $restoreFailures = Restore-AppAccess -TargetApp $targetApp -Entries $sourceEntries -SourceOwnerId ([string]$app.OwnerId) -LogBox $LogBox
                if ($restoreFailures -gt 0) {
                    $restoreNote = "access restore had $restoreFailures failure(s)"
                    if ($Mode -eq "move") {
                        $skipSourceDelete = $true
                        Add-Log -Box $LogBox -Text "Source app kept because access could not be fully restored on the new app. Fix access, then delete the source."
                    }
                }
                $doneSteps++; $appStep++
                & $setProgress -Done $doneSteps -AppIndex $appIndex -AppStep $appStep -AppName $app.Name -Stage "Restored sharing and owner"
            }

            if ($Mode -eq "move" -and $skipSourceDelete) {
                $failures += "$($app.Name): copied to target but source kept ($restoreNote)"
                Write-AuditEntry -Action $action -App $app -Result Failed -Details "newAppId=$createdTargetAppId target=$TargetEnvironmentId" -ErrorText "Source kept: $restoreNote"
                continue
            }

            if ($Mode -eq "move") {
                $deleteResp = Invoke-CmrJson -CommandArgs @("app", "delete", "--app", $app.AppId, "--environment-id", $app.EnvironmentId, "--force")
                Assert-CmrSuccess -Response $deleteResp -Operation "Delete source app '$($app.Name)'"
                $doneSteps++; $appStep++
                & $setProgress -Done $doneSteps -AppIndex $appIndex -AppStep $appStep -AppName $app.Name -Stage "Deleted source app"
            }

            Add-Log -Box $LogBox -Text "$Mode completed: $($app.Name) -> $TargetEnvironmentId$(if ($restoreNote) { " ($restoreNote)" })"
            Write-AuditEntry -Action $action -App $app -Result Success -Details ("newAppId=$createdTargetAppId target=$TargetEnvironmentId $restoreNote".Trim())
        } catch {
            $rawError = $_.Exception.Message
            $friendlyError = Get-FriendlyErrorMessage -Message $rawError
            Add-Log -Box $LogBox -Text "$Mode failed for $($app.Name): $friendlyError"
            Write-AuditEntry -Action $action -App $app -Result Failed -Details "target=$TargetEnvironmentId" -ErrorText $friendlyError
            if ($createdTargetAppId) {
                try {
                    $cleanupResp = Invoke-CmrJson -CommandArgs @("app", "delete", "--app", $createdTargetAppId, "--environment-id", $TargetEnvironmentId, "--force")
                    Assert-CmrSuccess -Response $cleanupResp -Operation "Cleanup failed target app '$createdTargetAppId'"
                    Add-Log -Box $LogBox -Text "Cleaned up failed target app: $createdTargetAppId"
                } catch {
                    Add-Log -Box $LogBox -Text "Cleanup failed for target app ${createdTargetAppId}: $($_.Exception.Message)"
                }
            }
            $failures += "$($app.Name): $friendlyError"
            $doneSteps = ($i + 1) * $stepsPerApp
        }
    }

    if ($ProgressBar) { $ProgressBar.Value = 100 }
    [System.Windows.Forms.Application]::DoEvents()
    if ($failures.Count -gt 0) {
        Write-BulkSummary -LogBox $LogBox -Operation $Mode -Total $appCount -Failed $failures.Count
        if ($failures.Count -eq 1) { throw $failures[0] }
        throw ("{0} of {1} app(s) failed. First error: {2}" -f $failures.Count, $appCount, $failures[0])
    }
    if ($ProgressLabel) { $ProgressLabel.Text = "Copy/Move status: completed $Mode for $appCount app(s)." }
}

function Add-Log {
    param(
        [System.Windows.Forms.TextBox]$Box,
        [string]$Text
    )
    $line = "[{0}] {1}" -f (Get-Date -Format "HH:mm:ss"), $Text
    if ($Box) {
        $Box.AppendText($line + [Environment]::NewLine)
    } else {
        Write-Host $line
    }
}

function Get-SelectedApps {
    param(
        [System.Windows.Forms.DataGridView]$Grid,
        [object[]]$Inventory
    )
    if ($Grid.IsCurrentCellDirty) {
        [void]$Grid.CommitEdit([System.Windows.Forms.DataGridViewDataErrorContexts]::Commit)
    }

    $checkedIds = @()
    $hasSelectColumn = $Grid.Columns.Contains("Select")
    foreach ($row in $Grid.Rows) {
        $isChecked = $false
        if ($hasSelectColumn -and $null -ne $row.Cells["Select"].Value) {
            $isChecked = [bool]$row.Cells["Select"].Value
        }
        if ($isChecked) {
            $appId = [string]$row.Cells["AppId"].Value
            if ($appId) { $checkedIds += $appId }
        }
    }
    if ($checkedIds.Count -gt 0) {
        return @($Inventory | Where-Object { $checkedIds -contains $_.AppId })
    }

    if (-not $Grid.SelectedRows -or $Grid.SelectedRows.Count -eq 0) { return @() }
    $selectedIds = @()
    foreach ($row in $Grid.SelectedRows) {
        $appId = [string]$row.Cells["AppId"].Value
        if ($appId) { $selectedIds += $appId }
    }
    return @($Inventory | Where-Object { $selectedIds -contains $_.AppId })
}

function Set-GridSelectAll {
    # Checks or clears the Select box of every visible row in one step (header checkbox).
    param(
        [System.Windows.Forms.DataGridView]$Grid,
        [System.Windows.Forms.CheckBox]$HeaderCheckBox,
        [bool]$Checked
    )
    $script:BulkSelecting = $true
    try {
        [void]$Grid.CancelEdit()
        [void]$Grid.EndEdit()
        $table = $Grid.DataSource -as [System.Data.DataTable]
        if ($table) {
            foreach ($dataRow in $table.Rows) { $dataRow["Select"] = $Checked }
        } else {
            foreach ($row in $Grid.Rows) { $row.Cells["Select"].Value = $Checked }
        }
    } finally {
        $script:BulkSelecting = $false
    }
    if ($HeaderCheckBox) { $HeaderCheckBox.Checked = $Checked }
    if (-not $Checked) { $Grid.ClearSelection() }
    $Grid.Invalidate()
}

function Bind-Grid {
    param(
        [System.Windows.Forms.DataGridView]$Grid,
        [object[]]$Apps
    )
    $table = New-Object System.Data.DataTable
    [void]$table.Columns.Add("Select", [bool])
    foreach ($c in @("Name", "Status", "Owner", "Environment", "Location", "Shared", "Risk")) { [void]$table.Columns.Add($c) }
    [void]$table.Columns.Add("IdleDays", [int])
    foreach ($c in @("CreatedOn", "CreatedBy", "LastModifiedOn", "LastModifiedBy", "LastUsed", "AppId", "OwnerId", "EnvironmentId")) { [void]$table.Columns.Add($c) }
    foreach ($app in $Apps) {
        $envName = if ($app.EnvironmentName) { $app.EnvironmentName } else { $app.EnvironmentId }
        $idle = if ($app.IdleDays -ge 0) { [int]$app.IdleDays } else { [DBNull]::Value }
        [void]$table.Rows.Add(
            $false, $app.Name, $app.Status, $app.Owner, $envName, $app.Location, $app.Shared, $app.RiskFlags, $idle,
            (Format-UiDate $app.CreatedOn), $app.CreatedBy, (Format-UiDate $app.LastModifiedOn), $app.LastModifiedBy,
            (Format-UiDate $app.LastUsed), $app.AppId, $app.OwnerId, $app.EnvironmentId
        )
    }
    $Grid.DataSource = $table
    $weights = @{ Select = 4; Name = 17; Status = 7; Owner = 12; Environment = 12; Location = 8; Shared = 10; Risk = 16; IdleDays = 7; CreatedOn = 10; CreatedBy = 11; LastModifiedOn = 10; LastModifiedBy = 11; LastUsed = 10; AppId = 14; OwnerId = 14; EnvironmentId = 14 }
    $headers = @{ Select = ""; IdleDays = "Idle days"; CreatedOn = "Created"; CreatedBy = "Created by"; LastModifiedOn = "Modified"; LastModifiedBy = "Modified by"; LastUsed = "Last used"; AppId = "App ID"; OwnerId = "Owner ID"; EnvironmentId = "Environment ID" }
    foreach ($col in $Grid.Columns) {
        $col.ReadOnly = ($col.Name -ne "Select")
        if ($weights.ContainsKey($col.Name)) { $col.FillWeight = $weights[$col.Name] }
        if ($headers.ContainsKey($col.Name)) { $col.HeaderText = $headers[$col.Name] }
        $col.Visible = -not ($script:HiddenColumns -and $script:HiddenColumns.ContainsKey($col.Name))
    }
    $Grid.Columns["Select"].MinimumWidth = 36
    if ($script:ToolTip) { $Grid.Columns["IdleDays"].ToolTipText = "Days since last use (or since creation if never used)." }
}

function New-Ui {
    Ensure-CliAvailable
    New-Item -ItemType Directory -Force -Path $WorkspaceRoot | Out-Null
    [System.Windows.Forms.Application]::EnableVisualStyles()
    $script:Theme = New-UiTheme
    $t = $script:Theme
    $script:ToolTip = New-Object System.Windows.Forms.ToolTip
    $script:HiddenColumns = @{ OwnerId = $true; EnvironmentId = $true; LastUsed = $true; CreatedBy = $true }
    $script:SharingRows = @()
    $script:EnvNameByKey = @{}
    $boldCellFont = New-UiFont 9.75 ([System.Drawing.FontStyle]::Bold)

    $form = New-Object System.Windows.Forms.Form
    $form.Text = "App Manager - Copilot Managed Runtime"
    $form.StartPosition = "CenterScreen"
    $form.Size = New-Object System.Drawing.Size(1500, 960)
    $form.MinimumSize = New-Object System.Drawing.Size(1200, 760)
    $form.BackColor = $t.Bg
    $form.Font = New-UiFont 9.75

    # ---------- Header ----------
    $header = New-Object System.Windows.Forms.Panel
    $header.Dock = "Top"
    $header.Height = 62
    $header.BackColor = $t.Header
    $title = New-Object System.Windows.Forms.Label
    $title.Text = "App Manager"
    $title.Font = New-UiFont 16 ([System.Drawing.FontStyle]::Bold)
    $title.ForeColor = [System.Drawing.Color]::White
    $title.AutoSize = $true
    $title.Location = New-Object System.Drawing.Point(18, 6)
    $subtitle = New-Object System.Windows.Forms.Label
    $subtitle.Text = "Copilot Managed Runtime  |  tenant app governance"
    $subtitle.Font = New-UiFont 9
    $subtitle.ForeColor = $t.HeaderMuted
    $subtitle.AutoSize = $true
    $subtitle.Location = New-Object System.Drawing.Point(21, 37)
    $headerRight = New-Object System.Windows.Forms.FlowLayoutPanel
    $headerRight.Dock = "Right"
    $headerRight.Width = 700
    $headerRight.FlowDirection = "RightToLeft"
    $headerRight.Padding = New-Object System.Windows.Forms.Padding(0, 14, 14, 0)
    $headerRight.BackColor = $t.Header
    $chkDry = New-Object System.Windows.Forms.CheckBox
    $chkDry.Appearance = "Button"
    $chkDry.FlatStyle = "Flat"
    $chkDry.AutoSize = $true
    $chkDry.MinimumSize = New-Object System.Drawing.Size(150, 32)
    $chkDry.TextAlign = "MiddleCenter"
    $chkDry.Font = New-UiFont 9.5 ([System.Drawing.FontStyle]::Bold)
    $chkDry.Cursor = [System.Windows.Forms.Cursors]::Hand
    $chkDry.Margin = New-Object System.Windows.Forms.Padding(12, 0, 0, 0)
    $accountLabel = New-Object System.Windows.Forms.Label
    $accountLabel.Text = "Account: checking..."
    $accountLabel.Font = New-UiFont 9.5
    $accountLabel.ForeColor = [System.Drawing.Color]::White
    $accountLabel.AutoSize = $true
    $accountLabel.Margin = New-Object System.Windows.Forms.Padding(0, 7, 4, 0)
    $headerRight.Controls.AddRange(@($chkDry, $accountLabel))
    $header.Controls.AddRange(@($headerRight, $title, $subtitle))
    $script:ToolTip.SetToolTip($chkDry, "When ON, actions are only logged (no changes are made).")

    # ---------- KPI cards ----------
    $kpiHost = New-Object System.Windows.Forms.Panel
    $kpiHost.Dock = "Top"
    $kpiHost.Height = 92
    $kpiHost.Padding = New-Object System.Windows.Forms.Padding(16, 12, 16, 10)
    $kpiFlow = New-Object System.Windows.Forms.FlowLayoutPanel
    $kpiFlow.Dock = "Fill"
    $kpiFlow.WrapContents = $false
    $kpiTotal = New-KpiCard -Title "Total apps" -Accent $t.Brand
    $kpiActive = New-KpiCard -Title "Active" -Accent $t.Success
    $kpiBlocked = New-KpiCard -Title "Blocked" -Accent $t.Danger
    $kpiEnvs = New-KpiCard -Title "Environments" -Accent $t.Purple
    $kpiShared = New-KpiCard -Title "Shared beyond owner" -Accent $t.Warning
    $kpiStale = New-KpiCard -Title "Not used $($StaleDays)+ days" -Accent $t.Muted
    $kpiRisk = New-KpiCard -Title "At risk" -Accent $t.Danger
    $kpiFlow.Controls.AddRange(@($kpiTotal.Panel, $kpiActive.Panel, $kpiBlocked.Panel, $kpiEnvs.Panel, $kpiShared.Panel, $kpiStale.Panel, $kpiRisk.Panel))
    $kpiHost.Controls.Add($kpiFlow)

    # ---------- Toolbar ----------
    $toolbarHost = New-Object System.Windows.Forms.Panel
    $toolbarHost.Dock = "Top"
    $toolbarHost.Height = 58
    $toolbarHost.Padding = New-Object System.Windows.Forms.Padding(16, 0, 16, 10)
    $toolbar = New-Object System.Windows.Forms.Panel
    $toolbar.Dock = "Fill"
    $toolbar.BackColor = $t.Surface
    $toolbar.Padding = New-Object System.Windows.Forms.Padding(12, 0, 12, 0)
    $toolbarFlow = New-Object System.Windows.Forms.FlowLayoutPanel
    $toolbarFlow.Dock = "Fill"
    $toolbarFlow.WrapContents = $false
    $cmbEnvFilter = New-UiCombo -Width 230 -Items @("All environments")
    $cmbStatus = New-UiCombo -Width 180 -Items @(
        "All apps", "Active", "Blocked", "Not used 30+ days", "Not used 90+ days", "Not used 180+ days",
        "Orphan candidates", "Risky apps", "Shared beyond owner", "Shared tenant-wide"
    )
    $script:ToolTip.SetToolTip($cmbStatus, "Orphan candidates appear after running the Orphans report.")
    $txtSearch = New-Object System.Windows.Forms.TextBox
    $txtSearch.Width = 190
    $txtSearch.Font = New-UiFont 9.75
    $txtSearch.Margin = New-Object System.Windows.Forms.Padding(0, 8, 14, 0)
    $btnLoad = New-UiButton -Text "Refresh" -Kind primary -ToolTip "Reload apps, environments and admin details."
    $btnLoadOwners = New-UiButton -Text "Load details" -ToolTip "Live block status and details for apps missing from the inventory index (admin sign-in)."
    $btnExport = New-UiButton -Text "Export CSV" -ToolTip "Export the apps currently shown."
    $btnAdminCenter = New-UiButton -Text "Usage / Monitor" -ToolTip "Copy selected App IDs and open the Microsoft 365 admin center (All apps)."
    $toolbarFlow.Controls.AddRange(@(
        (New-UiLabel "Environment"), $cmbEnvFilter, (New-UiLabel "View"), $cmbStatus, $txtSearch,
        $btnLoad, $btnLoadOwners, $btnExport, $btnAdminCenter
    ))
    $lblShowing = New-Object System.Windows.Forms.Label
    $lblShowing.Dock = "Right"
    $lblShowing.Width = 190
    $lblShowing.TextAlign = "MiddleRight"
    $lblShowing.ForeColor = $t.Muted
    $lblShowing.Text = "Showing 0 of 0 apps"
    $toolbar.Controls.Add($toolbarFlow)
    $toolbar.Controls.Add($lblShowing)
    $toolbarHost.Controls.Add($toolbar)

    # ---------- Main tabs ----------
    $mainHost = New-Object System.Windows.Forms.Panel
    $mainHost.Dock = "Fill"
    $mainHost.Padding = New-Object System.Windows.Forms.Padding(16, 0, 16, 10)
    $tabs = New-Object System.Windows.Forms.TabControl
    $tabs.Dock = "Fill"
    $tabs.Font = New-UiFont 10
    $tabs.Padding = New-Object System.Drawing.Point(16, 6)
    $tabApps = New-Object System.Windows.Forms.TabPage
    $tabApps.Text = "Apps"
    $tabApps.BackColor = $t.Surface
    $tabApps.Padding = New-Object System.Windows.Forms.Padding(4)
    $tabSharing = New-Object System.Windows.Forms.TabPage
    $tabSharing.Text = "Sharing & permissions"
    $tabSharing.BackColor = $t.Surface
    $tabSharing.Padding = New-Object System.Windows.Forms.Padding(4)

    $grid = New-Object System.Windows.Forms.DataGridView
    Set-GridStyle -Grid $grid
    $chkAll = New-Object System.Windows.Forms.CheckBox
    $chkAll.Size = New-Object System.Drawing.Size(15, 15)
    $chkAll.BackColor = $t.HeaderCell
    $chkAll.Cursor = [System.Windows.Forms.Cursors]::Hand
    $grid.Controls.Add($chkAll)
    $script:ToolTip.SetToolTip($chkAll, "Select / clear all visible apps")
    $placeHeaderCheckbox = {
        if (-not $grid.Columns.Contains("Select")) { $chkAll.Visible = $false; return }
        $rect = $grid.GetCellDisplayRectangle($grid.Columns["Select"].Index, -1, $true)
        $chkAll.Visible = ($rect.Width -gt 0)
        $chkAll.Location = New-Object System.Drawing.Point(($rect.X + [int](($rect.Width - $chkAll.Width) / 2)), ($rect.Y + [int](($rect.Height - $chkAll.Height) / 2)))
        $chkAll.BringToFront()
    }
    $grid.ReadOnly = $false
    $tabApps.Controls.Add($grid)

    $sharingGrid = New-Object System.Windows.Forms.DataGridView
    Set-GridStyle -Grid $sharingGrid
    $sharingGrid.ReadOnly = $true
    $sharingBar = New-Object System.Windows.Forms.FlowLayoutPanel
    $sharingBar.Dock = "Top"
    $sharingBar.Height = 46
    $sharingBar.WrapContents = $false
    $sharingBar.Padding = New-Object System.Windows.Forms.Padding(4, 2, 0, 0)
    $btnShareReportSelected = New-UiButton -Text "Report for selected apps" -Kind primary
    $btnShareReportAll = New-UiButton -Text "Report for all shown apps"
    $cmbAccessFilter = New-UiCombo -Width 160 -Items @("All access levels", "Owner", "Edit", "Play", "Test operator", "Share link", "Error")
    $btnExportSharing = New-UiButton -Text "Export CSV"
    $btnRevokeSelectedLinks = New-UiButton -Text "Revoke selected links" -ToolTip "Revoke the share-link rows selected in this table."
    $lblSharingInfo = New-UiLabel "Run a report to see who each app is shared with and at which access level." -TopMargin 11
    $sharingBar.Controls.AddRange(@($btnShareReportSelected, $btnShareReportAll, (New-UiLabel "Access"), $cmbAccessFilter, $btnExportSharing, $btnRevokeSelectedLinks, $lblSharingInfo))
    $tabSharing.Controls.Add($sharingGrid)
    $tabSharing.Controls.Add($sharingBar)

    $tabs.TabPages.AddRange(@($tabApps, $tabSharing))
    $mainHost.Controls.Add($tabs)

    # ---------- Actions ----------
    $actionsHost = New-Object System.Windows.Forms.Panel
    $actionsHost.Dock = "Bottom"
    $actionsHost.Height = 162
    $actionsHost.Padding = New-Object System.Windows.Forms.Padding(16, 0, 6, 10)
    $actionsTable = New-Object System.Windows.Forms.TableLayoutPanel
    $actionsTable.Dock = "Fill"
    $actionsTable.ColumnCount = 4
    $actionsTable.RowCount = 1
    foreach ($pct in @(30, 14, 28, 28)) {
        [void]$actionsTable.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, $pct)))
    }
    [void]$actionsTable.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))

    $secAccess = New-UiSection -Title "Access & ownership"
    $txtPrincipals = New-Object System.Windows.Forms.TextBox
    $txtPrincipals.Width = 280
    $txtPrincipals.Font = New-UiFont 9.75
    $txtPrincipals.Margin = New-Object System.Windows.Forms.Padding(0, 6, 8, 0)
    $cmbAccess = New-UiCombo -Width 80 -Items @("play", "edit", "test")
    $cmbAccess.Margin = New-Object System.Windows.Forms.Padding(0, 5, 8, 0)
    $script:ToolTip.SetToolTip($cmbAccess, "play = use the app, edit = contribute, test = test operator")
    $btnShare = New-UiButton -Text "Share"
    $btnUnshare = New-UiButton -Text "Withdraw"
    $btnReshare = New-UiButton -Text "Reshare"
    $btnAddOwner = New-UiButton -Text "Add owner"
    $btnRemoveOwner = New-UiButton -Text "Remove owner"
    $btnCreateLink = New-UiButton -Text "Create link" -ToolTip "Create a tenant-wide share link (App reader) for each selected app; URLs are copied to the clipboard."
    $btnRevokeLinks = New-UiButton -Text "Revoke links" -ToolTip "Revoke all share links of the selected apps."
    $secAccess.Flow.Controls.AddRange(@($txtPrincipals, $cmbAccess, $btnShare, $btnUnshare, $btnReshare, $btnAddOwner, $btnRemoveOwner, $btnCreateLink, $btnRevokeLinks))
    $secAccess.Flow.SetFlowBreak($cmbAccess, $true)

    $secGov = New-UiSection -Title "Governance"
    $btnBlock = New-UiButton -Text "Block" -Kind warning -ToolTip "Immediately block end-user access (app and data preserved)."
    $btnUnblock = New-UiButton -Text "Unblock"
    $btnDelete = New-UiButton -Text "Delete" -Kind danger -ToolTip "Delete the selected apps."
    $secGov.Flow.Controls.AddRange(@($btnBlock, $btnUnblock, $btnDelete))

    $secMove = New-UiSection -Title "Move / copy to environment"
    $cmbTargetEnv = New-UiCombo -Width 330
    $cmbTargetEnv.Margin = New-Object System.Windows.Forms.Padding(0, 5, 8, 0)
    $btnCopy = New-UiButton -Text "Copy"
    $btnMove = New-UiButton -Text "Move" -Kind warning -ToolTip "Copy to target, then delete the source app."
    $progressOperation = New-Object System.Windows.Forms.ProgressBar
    $progressOperation.Width = 330
    $progressOperation.Height = 8
    $progressOperation.Minimum = 0
    $progressOperation.Maximum = 100
    $progressOperation.Margin = New-Object System.Windows.Forms.Padding(0, 6, 8, 0)
    $lblOperationStatus = New-Object System.Windows.Forms.Label
    $lblOperationStatus.Text = "Status: idle"
    $lblOperationStatus.AutoSize = $false
    $lblOperationStatus.AutoEllipsis = $true
    $lblOperationStatus.Width = 400
    $lblOperationStatus.Height = 20
    $lblOperationStatus.ForeColor = $t.Muted
    $lblOperationStatus.Margin = New-Object System.Windows.Forms.Padding(0, 4, 0, 0)
    $chkPreserve = New-Object System.Windows.Forms.CheckBox
    $chkPreserve.Text = "Keep sharing && owners"
    $chkPreserve.Checked = (-not $NoPreserveAccess)
    $chkPreserve.AutoSize = $true
    $chkPreserve.Margin = New-Object System.Windows.Forms.Padding(4, 10, 0, 0)
    $script:ToolTip.SetToolTip($chkPreserve, "Re-apply the source app's sharing, original owner and share link on the new app. On Move, the source is kept if this fails.")
    $secMove.Flow.Controls.AddRange(@($cmbTargetEnv, $btnCopy, $btnMove, $chkPreserve, $progressOperation, $lblOperationStatus))
    $secMove.Flow.SetFlowBreak($chkPreserve, $true)
    $secMove.Flow.SetFlowBreak($progressOperation, $true)
    $script:BulkProgressUi = [pscustomobject]@{ Label = $lblOperationStatus; Bar = $progressOperation }

    $secReports = New-UiSection -Title "Selection & reports"
    $btnSharingReport = New-UiButton -Text "Sharing report"
    $btnComponents = New-UiButton -Text "Components"
    $btnOrphans = New-UiButton -Text "Orphans" -ToolTip "Find apps whose owner left the directory and have no other editor, then assign a new owner."
    $btnRisk = New-UiButton -Text "Risk report" -ToolTip "Export risk flags (tenant-wide links, guests, custom backend, sensitive connectors, flagged packages)."
    $btnRunCsv = New-UiButton -Text "Run CSV..." -Kind primary -ToolTip "Run bulk actions from a CSV (AppId + optional Action, Principals, Access, TargetEnvironmentId)."
    $btnAudit = New-UiButton -Text "Audit log" -ToolTip "Open the audit log of all live changes."
    $secReports.Flow.Controls.AddRange(@($btnSharingReport, $btnComponents, $btnOrphans, $btnRisk, $btnRunCsv, $btnAudit))

    $actionsTable.Controls.Add($secAccess.Panel, 0, 0)
    $actionsTable.Controls.Add($secGov.Panel, 1, 0)
    $actionsTable.Controls.Add($secMove.Panel, 2, 0)
    $actionsTable.Controls.Add($secReports.Panel, 3, 0)
    $actionsHost.Controls.Add($actionsTable)

    # ---------- Activity log ----------
    $logHost = New-Object System.Windows.Forms.Panel
    $logHost.Dock = "Bottom"
    $logHost.Height = 140
    $logHost.Padding = New-Object System.Windows.Forms.Padding(16, 0, 16, 12)
    $logHeader = New-Object System.Windows.Forms.Panel
    $logHeader.Dock = "Top"
    $logHeader.Height = 22
    $logTitle = New-UiLabel "ACTIVITY" -Size 8.25 -Bold -TopMargin 0
    $logTitle.Location = New-Object System.Drawing.Point(0, 3)
    $lnkClearLog = New-Object System.Windows.Forms.LinkLabel
    $lnkClearLog.Text = "Clear"
    $lnkClearLog.AutoSize = $true
    $lnkClearLog.Dock = "Right"
    $lnkClearLog.LinkColor = $t.Brand
    $logHeader.Controls.AddRange(@($lnkClearLog, $logTitle))
    $logBox = New-Object System.Windows.Forms.TextBox
    $logBox.Dock = "Fill"
    $logBox.Multiline = $true
    $logBox.ScrollBars = "Vertical"
    $logBox.ReadOnly = $true
    $logBox.BorderStyle = "None"
    $logBox.Font = New-Object System.Drawing.Font("Consolas", 9.5)
    $logBox.BackColor = $t.LogBg
    $logBox.ForeColor = $t.LogText
    $logHost.Controls.Add($logBox)
    $logHost.Controls.Add($logHeader)

    # Dock order: Fill first, then Bottom (last added = outermost), then Top (last added = topmost).
    $form.Controls.Add($mainHost)
    $form.Controls.Add($actionsHost)
    $form.Controls.Add($logHost)
    $form.Controls.Add($toolbarHost)
    $form.Controls.Add($kpiHost)
    $form.Controls.Add($header)

    # ---------- Behaviour ----------
    $updateDryStatus = {
        if ($script:DryRun) {
            $chkDry.Text = "Dry run: ON"
            $chkDry.BackColor = $t.Warning
            $chkDry.ForeColor = [System.Drawing.Color]::White
            $chkDry.FlatAppearance.BorderColor = $t.Warning
        } else {
            $chkDry.Text = "Dry run: OFF (live)"
            $chkDry.BackColor = $t.Header
            $chkDry.ForeColor = [System.Drawing.Color]::White
            $chkDry.FlatAppearance.BorderColor = $t.HeaderMuted
        }
    }

    $requireSelection = {
        $selected = @(Get-SelectedApps -Grid $grid -Inventory $script:Inventory)
        if ((@($selected).Count) -eq 0) {
            [System.Windows.Forms.MessageBox]::Show("Check or select one or more apps in the Apps table first.", "App Manager", "OK", "Warning") | Out-Null
            return $null
        }
        return @($selected)
    }

    $getTargetEnv = {
        $targetEnvLabel = [string]$cmbTargetEnv.SelectedItem
        $targetEnv = ""
        if ($targetEnvLabel -and $script:TargetEnvLabelToId.ContainsKey($targetEnvLabel)) {
            $targetEnv = [string]$script:TargetEnvLabelToId[$targetEnvLabel]
        } elseif ($targetEnvLabel -match "\(([^()]+)\)\s*$") {
            $targetEnv = $Matches[1]
        }
        return $targetEnv
    }

    $updateKpis = {
        $all = @($script:AllInventory)
        $kpiTotal.Value.Text = [string]$all.Count
        $kpiBlocked.Value.Text = [string](@($all | Where-Object { $_.Status -eq "Blocked" }).Count)
        $kpiActive.Value.Text = [string](@($all | Where-Object { $_.Status -ne "Blocked" }).Count)
        $kpiEnvs.Value.Text = [string](@($all | ForEach-Object { Get-EnvironmentMatchKey -EnvironmentId $_.EnvironmentId } | Where-Object { $_ -and $_ -ne "unknown" } | Select-Object -Unique).Count)
        $kpiShared.Value.Text = [string](@($all | Where-Object { $_.ShareCount -gt 0 -or $_.Shared -eq "Entire tenant" }).Count)
        $kpiStale.Value.Text = [string](@(Get-StaleApps -Apps $all -Days $StaleDays).Count)
        $kpiRisk.Value.Text = [string](@($all | Where-Object { $_.RiskScore -gt 0 }).Count)
    }

    $applyEnvFilter = {
        $selectedEnvLabel = [string]$cmbEnvFilter.SelectedItem
        $selectedEnvKey = ""
        if ($selectedEnvLabel -and $script:EnvLabelToId.ContainsKey($selectedEnvLabel)) {
            $selectedEnvKey = Get-EnvironmentMatchKey -EnvironmentId ([string]$script:EnvLabelToId[$selectedEnvLabel])
        }
        $rows = @($script:AllInventory)
        if ($selectedEnvKey) {
            $rows = @($rows | Where-Object { (Get-EnvironmentMatchKey -EnvironmentId $_.EnvironmentId) -eq $selectedEnvKey })
        }
        $script:EnvFilteredInventory = $rows
        $view = [string]$cmbStatus.SelectedItem
        switch -Regex ($view) {
            '^(Active|Blocked)$' { $rows = @($rows | Where-Object { $_.Status -eq $view }) }
            '^Not used (\d+)\+ days$' { $rows = @(Get-StaleApps -Apps $rows -Days ([int]$Matches[1])) }
            '^Orphan candidates$' { $rows = @($rows | Where-Object { $_.OrphanStatus -eq "Orphan candidate" }) }
            '^Risky apps$' { $rows = @($rows | Where-Object { $_.RiskScore -gt 0 }) }
            '^Shared beyond owner$' { $rows = @($rows | Where-Object { $_.ShareCount -gt 0 -or $_.TenantWide }) }
            '^Shared tenant-wide$' { $rows = @($rows | Where-Object { $_.TenantWide }) }
        }
        $query = $txtSearch.Text.Trim().ToLowerInvariant()
        if ($query) {
            $rows = @($rows | Where-Object {
                ([string]$_.Name).ToLowerInvariant().Contains($query) -or
                ([string]$_.AppId).ToLowerInvariant().Contains($query) -or
                ([string]$_.Owner).ToLowerInvariant().Contains($query) -or
                ([string]$_.EnvironmentName).ToLowerInvariant().Contains($query)
            })
        }
        $script:Inventory = $rows
        Bind-Grid -Grid $grid -Apps $script:Inventory
        $grid.Columns["Select"].SortMode = "NotSortable"
        $chkAll.Checked = $false
        & $placeHeaderCheckbox
        $lblShowing.Text = "Showing $($script:Inventory.Count) of $(@($script:AllInventory).Count) apps"
        & $updateKpis
    }

    $applySharingFilter = {
        $filter = [string]$cmbAccessFilter.SelectedItem
        $rows = @($script:SharingRows)
        if ($filter -and $filter -ne "All access levels") { $rows = @($rows | Where-Object { $_.Access -eq $filter }) }
        Bind-SharingGrid -Grid $sharingGrid -Rows $rows
        $appCount = @($script:SharingRows | Select-Object -ExpandProperty AppId -Unique).Count
        $lblSharingInfo.Text = "$($rows.Count) access entr$(if ($rows.Count -eq 1) { 'y' } else { 'ies' }) across $appCount app(s)."
    }

    $runSharingReport = {
        param([object[]]$Apps)
        if (-not $Apps -or @($Apps).Count -eq 0) {
            [System.Windows.Forms.MessageBox]::Show("No apps to report on. Load inventory or select apps first.", "App Manager", "OK", "Warning") | Out-Null
            return
        }
        $tabs.SelectedTab = $tabSharing
        $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
        $btnShareReportSelected.Enabled = $false
        $btnShareReportAll.Enabled = $false
        try {
            Add-Log -Box $logBox -Text "Building sharing report for $(@($Apps).Count) app(s)..."
            $script:SharingRows = @(Get-SharingReport -Apps $Apps -LogBox $logBox -ProgressLabel $lblSharingInfo)
            & $applySharingFilter
            Add-Log -Box $logBox -Text "Sharing report ready: $($script:SharingRows.Count) entr(ies)."
        } catch {
            Add-Log -Box $logBox -Text "Sharing report failed: $($_.Exception.Message)"
        } finally {
            $form.Cursor = [System.Windows.Forms.Cursors]::Default
            $btnShareReportSelected.Enabled = $true
            $btnShareReportAll.Enabled = $true
        }
    }

    $setEnvironmentLists = {
        param([object[]]$EnvModels)
        $script:EnvLabelToId = @{}
        $script:TargetEnvLabelToId = @{}
        $cmbEnvFilter.Items.Clear()
        [void]$cmbEnvFilter.Items.Add("All environments")
        $script:EnvLabelToId["All environments"] = ""
        $cmbTargetEnv.Items.Clear()
        foreach ($env in $EnvModels) {
            $label = "{0} ({1})" -f $env.DisplayName, $env.EnvironmentId
            $script:EnvLabelToId[$label] = $env.EnvironmentId
            [void]$cmbEnvFilter.Items.Add($label)
            if (-not (Test-IsDefaultEnvironmentId -EnvironmentId $env.EnvironmentId)) {
                $script:TargetEnvLabelToId[$label] = $env.EnvironmentId
                [void]$cmbTargetEnv.Items.Add($label)
            }
            $script:EnvNameByKey[(Get-EnvironmentMatchKey -EnvironmentId $env.EnvironmentId)] = [string]$env.DisplayName
        }
        $cmbEnvFilter.SelectedIndex = 0
        if ($cmbTargetEnv.Items.Count -gt 0) { $cmbTargetEnv.SelectedIndex = 0 }
    }

    $loadInventory = {
        $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
        $btnLoad.Enabled = $false
        try {
            $signedIn = Ensure-SignedInInteractive -LogBox $logBox -AccountLabel $accountLabel
            if (-not $signedIn) { return }

            Add-Log -Box $logBox -Text "Loading environments and apps..."
            $previousOrphans = @{}
            foreach ($old in @($script:AllInventory)) { if ($old.OrphanStatus) { $previousOrphans[$old.AppId] = $old.OrphanStatus } }
            $inv = Get-FullInventory -LogBox $logBox
            $script:AllInventory = @($inv.Apps)
            foreach ($app in $script:AllInventory) {
                if ($previousOrphans.ContainsKey($app.AppId)) { $app.OrphanStatus = $previousOrphans[$app.AppId] }
            }
            Update-AppDerivedFields -Apps $script:AllInventory
            $script:OwnerEnrichmentLoaded = $true
            $envModels = @($inv.Environments)
            & $setEnvironmentLists $envModels

            & $applyEnvFilter
            Add-Log -Box $logBox -Text "Loaded $(@($script:AllInventory).Count) app(s) across $($envModels.Count) environment(s). Status can lag ~15 min; use 'Load details' for live status."
        } catch {
            $msg = $_.Exception.Message
            if (-not $msg) { $msg = ($_ | Out-String) }
            Add-Log -Box $logBox -Text "Load failed: $msg"
        } finally {
            $form.Cursor = [System.Windows.Forms.Cursors]::Default
            $btnLoad.Enabled = $true
        }
    }

    $runCopyMove = {
        param([ValidateSet("copy", "move")][string]$Mode)
        $ranLive = $false
        $btnCopy.Enabled = $false
        $btnMove.Enabled = $false
        try {
            $selected = & $requireSelection
            if ($null -eq $selected) { return }
            $targetEnv = & $getTargetEnv
            if (-not $targetEnv) {
                [System.Windows.Forms.MessageBox]::Show("Select a target environment first.", "App Manager", "OK", "Warning") | Out-Null
                return
            }
            if (Test-IsDefaultEnvironmentId -EnvironmentId $targetEnv) {
                $msg = "Copy/Move to the default environment is blocked by platform policy. Choose a non-default target environment."
                Add-Log -Box $logBox -Text $msg
                [System.Windows.Forms.MessageBox]::Show($msg, "App Manager", "OK", "Warning") | Out-Null
                return
            }
            if ($Mode -eq "move") {
                $confirm = [System.Windows.Forms.MessageBox]::Show(
                    "Move $(@($selected).Count) app(s) to $([string]$cmbTargetEnv.SelectedItem)?`n`nThe source app is deleted after the copy is deployed. Sharing and extra owners are not carried over.",
                    "Confirm Move",
                    [System.Windows.Forms.MessageBoxButtons]::YesNo,
                    [System.Windows.Forms.MessageBoxIcon]::Warning
                )
                if ($confirm -ne [System.Windows.Forms.DialogResult]::Yes) { return }
            }
            if ($script:DryRun) { Add-Log -Box $logBox -Text "Dry run is ON: showing the $Mode plan only." }
            $ranLive = -not $script:DryRun
            Copy-Or-MoveApps -Apps $selected -TargetEnvironmentId $targetEnv -Mode $Mode -PreserveAccess $chkPreserve.Checked -LogBox $logBox -ProgressBar $progressOperation -ProgressLabel $lblOperationStatus
        } catch {
            $friendly = Get-FriendlyErrorMessage -Message $_.Exception.Message
            $lblOperationStatus.Text = "Copy/Move status: failed - $friendly"
            Add-Log -Box $logBox -Text "$Mode failed: $friendly"
        } finally {
            if ($ranLive) { & $loadInventory }
            $btnCopy.Enabled = $true
            $btnMove.Enabled = $true
        }
    }

    $quarantineHandler = {
        param([bool]$Blocked)
        $verb = if ($Blocked) { "Block" } else { "Unblock" }
        $btnBlock.Enabled = $false
        $btnUnblock.Enabled = $false
        try {
            $selected = & $requireSelection
            if ($null -eq $selected) { return }
            $names = (@($selected | Select-Object -First 10 | ForEach-Object { " - $($_.Name)" })) -join [Environment]::NewLine
            $impact = if ($Blocked) { "End users immediately lose access (app and data are preserved)." } else { "End users regain access." }
            $confirm = [System.Windows.Forms.MessageBox]::Show(
                "$verb $(@($selected).Count) app(s)? $impact$([Environment]::NewLine)$([Environment]::NewLine)$names",
                "Confirm $verb",
                [System.Windows.Forms.MessageBoxButtons]::YesNo,
                [System.Windows.Forms.MessageBoxIcon]::Warning
            )
            if ($confirm -ne [System.Windows.Forms.DialogResult]::Yes) { return }
            Invoke-QuarantineOperation -Apps $selected -Blocked $Blocked -LogBox $logBox
            & $applyEnvFilter
        } catch {
            Add-Log -Box $logBox -Text "$verb failed: $($_.Exception.Message)"
        } finally {
            $btnBlock.Enabled = $true
            $btnUnblock.Enabled = $true
        }
    }

    $getPrincipals = {
        $csv = $txtPrincipals.Text.Trim()
        if (-not $csv) {
            [System.Windows.Forms.MessageBox]::Show("Enter one or more users/groups (email or object ID, comma-separated) first.", "App Manager", "OK", "Warning") | Out-Null
        }
        return $csv
    }

    $form.Add_Shown({
        Set-CueBanner -TextBox $txtSearch -Text "Search name, owner, environment, app ID"
        Set-CueBanner -TextBox $txtPrincipals -Text "Users / groups: email or object ID, comma-separated"
        & $updateDryStatus
        Add-Log -Box $logBox -Text "Dashboard ready."
        & $loadInventory
    })

    $chkDry.Add_CheckedChanged({
        $script:DryRun = $chkDry.Checked
        & $updateDryStatus
        Add-Log -Box $logBox -Text "Dry run set to: $script:DryRun"
    })

    $btnLoad.Add_Click({ & $loadInventory })
    $cmbEnvFilter.Add_SelectedIndexChanged({ & $applyEnvFilter })
    $cmbStatus.Add_SelectedIndexChanged({ & $applyEnvFilter })
    $txtSearch.Add_TextChanged({ & $applyEnvFilter })
    $cmbAccessFilter.Add_SelectedIndexChanged({ & $applySharingFilter })
    $lnkClearLog.Add_LinkClicked({ $logBox.Clear() })

    $grid.Add_CurrentCellDirtyStateChanged({
        if ($grid.IsCurrentCellDirty -and $grid.CurrentCell -and $grid.CurrentCell.OwningColumn.Name -eq "Select") {
            [void]$grid.CommitEdit([System.Windows.Forms.DataGridViewDataErrorContexts]::Commit)
        }
    })
    $grid.Add_CellFormatting({
        param($sender, $e)
        if ($e.RowIndex -lt 0 -or $e.ColumnIndex -lt 0) { return }
        if ($grid.Columns[$e.ColumnIndex].Name -eq "Risk" -and [string]$e.Value) {
            $e.CellStyle.ForeColor = $t.Danger
        }
        if ($grid.Columns[$e.ColumnIndex].Name -eq "Status") {
            if ([string]$e.Value -eq "Blocked") {
                $e.CellStyle.ForeColor = $t.Danger
                $e.CellStyle.Font = $boldCellFont
            } else {
                $e.CellStyle.ForeColor = $t.Success
            }
        }
    })
    $grid.Add_ColumnHeaderMouseClick({
        param($sender, $e)
        if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Right) { return }
        $menu = New-Object System.Windows.Forms.ContextMenuStrip
        foreach ($col in $grid.Columns) {
            if ($col.Name -eq "Select") { continue }
            $item = New-Object System.Windows.Forms.ToolStripMenuItem($col.HeaderText)
            $item.Checked = $col.Visible
            $item.CheckOnClick = $true
            $item.Tag = $col.Name
            $item.Add_Click({
                param($s)
                $name = [string]$s.Tag
                $grid.Columns[$name].Visible = $s.Checked
                if ($s.Checked) { $script:HiddenColumns.Remove($name) } else { $script:HiddenColumns[$name] = $true }
            })
            [void]$menu.Items.Add($item)
        }
        $menu.Show([System.Windows.Forms.Cursor]::Position)
    })
    $script:ToolTip.SetToolTip($grid, "Right-click a column header to show or hide columns.")

    $sharingGrid.Add_CellFormatting({
        param($sender, $e)
        if ($e.RowIndex -lt 0 -or $e.ColumnIndex -lt 0) { return }
        if ($sharingGrid.Columns[$e.ColumnIndex].Name -ne "Access") { return }
        switch ([string]$e.Value) {
            "Owner" { $e.CellStyle.ForeColor = $t.Brand; $e.CellStyle.Font = $boldCellFont }
            "Edit" { $e.CellStyle.ForeColor = $t.Warning; $e.CellStyle.Font = $boldCellFont }
            "Play" { $e.CellStyle.ForeColor = $t.Success }
            "Test operator" { $e.CellStyle.ForeColor = $t.Purple }
            "Share link" { $e.CellStyle.ForeColor = $t.Purple; $e.CellStyle.Font = $boldCellFont }
            "Error" { $e.CellStyle.ForeColor = $t.Danger }
        }
    })

    $btnExport.Add_Click({
        try {
            $path = Export-Inventory -Apps $script:Inventory
            if ($path) { Add-Log -Box $logBox -Text "Inventory CSV saved: $path" } else { Add-Log -Box $logBox -Text "Nothing to export." }
        } catch {
            Add-Log -Box $logBox -Text $_.Exception.Message
        }
    })

    $btnLoadOwners.Add_Click({
        try {
            if (@($script:AllInventory).Count -eq 0) {
                [System.Windows.Forms.MessageBox]::Show("Load inventory first.", "App Manager", "OK", "Warning") | Out-Null
                return
            }
            $btnLoadOwners.Enabled = $false
            $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
            Add-Log -Box $logBox -Text "Loading live block status and details..."
            [void](Get-AdminAccessToken -Scope "https://api.powerplatform.com/.default" -Interactive -LogBox $logBox)
            $script:AllInventory = @(Update-InventoryFromAdminApi -Apps $script:AllInventory -LogBox $logBox -IncludeLiveStatus)
            foreach ($app in $script:AllInventory) {
                $k = Get-EnvironmentMatchKey -EnvironmentId $app.EnvironmentId
                if (-not $app.EnvironmentName -and $k -and $script:EnvNameByKey.ContainsKey($k)) { $app.EnvironmentName = $script:EnvNameByKey[$k] }
            }
            & $applyEnvFilter
            Add-Log -Box $logBox -Text "Details loaded."
        } catch {
            Add-Log -Box $logBox -Text $_.Exception.Message
        } finally {
            $form.Cursor = [System.Windows.Forms.Cursors]::Default
            $btnLoadOwners.Enabled = $true
        }
    })

    $btnAddOwner.Add_Click({
        try {
            $selected = & $requireSelection
            if ($null -eq $selected) { return }
            $csv = & $getPrincipals
            if (-not $csv) { return }
            $principals = @($csv.Split(",") | ForEach-Object { $_.Trim() } | Where-Object { $_ })
            Invoke-OwnerOperation -Mode "add" -Apps $selected -Principals $principals -LogBox $logBox
        } catch {
            Add-Log -Box $logBox -Text $_.Exception.Message
        }
    })

    $btnRemoveOwner.Add_Click({
        try {
            $selected = & $requireSelection
            if ($null -eq $selected) { return }
            $csv = & $getPrincipals
            if (-not $csv) { return }
            $principals = @($csv.Split(",") | ForEach-Object { $_.Trim() } | Where-Object { $_ })
            Invoke-OwnerOperation -Mode "remove" -Apps $selected -Principals $principals -LogBox $logBox
        } catch {
            Add-Log -Box $logBox -Text $_.Exception.Message
        }
    })

    $btnShare.Add_Click({
        try {
            $selected = & $requireSelection
            if ($null -eq $selected) { return }
            $csv = & $getPrincipals
            if (-not $csv) { return }
            Invoke-ShareOperation -Mode "share" -Apps $selected -PrincipalCsv $csv -Access ([string]$cmbAccess.SelectedItem) -LogBox $logBox
        } catch {
            Add-Log -Box $logBox -Text $_.Exception.Message
        }
    })

    $btnUnshare.Add_Click({
        try {
            $selected = & $requireSelection
            if ($null -eq $selected) { return }
            $csv = & $getPrincipals
            if (-not $csv) { return }
            Invoke-ShareOperation -Mode "unshare" -Apps $selected -PrincipalCsv $csv -Access ([string]$cmbAccess.SelectedItem) -LogBox $logBox
        } catch {
            Add-Log -Box $logBox -Text $_.Exception.Message
        }
    })

    $btnReshare.Add_Click({
        try {
            $selected = & $requireSelection
            if ($null -eq $selected) { return }
            $csv = & $getPrincipals
            if (-not $csv) { return }
            Invoke-ReshareOperation -Apps $selected -PrincipalCsv $csv -Access ([string]$cmbAccess.SelectedItem) -LogBox $logBox
        } catch {
            Add-Log -Box $logBox -Text $_.Exception.Message
        }
    })

    $btnBlock.Add_Click({ & $quarantineHandler $true })
    $btnUnblock.Add_Click({ & $quarantineHandler $false })

    $btnDelete.Add_Click({
        $btnDelete.Enabled = $false
        try {
            $selected = & $requireSelection
            if ($null -eq $selected) { return }
            $names = (@($selected | Select-Object -First 10 | ForEach-Object { " - $($_.Name)" })) -join [Environment]::NewLine
            if (@($selected).Count -gt 10) { $names += [Environment]::NewLine + " ...and $(@($selected).Count - 10) more" }
            $modeText = if ($script:DryRun) { "DRY RUN (no changes)" } else { "LIVE - apps will be deleted" }
            $confirm = [System.Windows.Forms.MessageBox]::Show(
                "Delete $(@($selected).Count) app(s)? [$modeText]$([Environment]::NewLine)$([Environment]::NewLine)$names",
                "Confirm Delete",
                [System.Windows.Forms.MessageBoxButtons]::YesNo,
                [System.Windows.Forms.MessageBoxIcon]::Warning
            )
            if ($confirm -ne [System.Windows.Forms.DialogResult]::Yes) { return }
            $deletedIds = @(Remove-Apps -Apps $selected -LogBox $logBox)
            if ($deletedIds.Count -gt 0) {
                $script:AllInventory = @($script:AllInventory | Where-Object { $deletedIds -notcontains $_.AppId })
                & $applyEnvFilter
            }
        } catch {
            Add-Log -Box $logBox -Text "Delete failed: $(Get-FriendlyErrorMessage -Message $_.Exception.Message)"
        } finally {
            $btnDelete.Enabled = $true
        }
    })

    $btnCopy.Add_Click({ & $runCopyMove "copy" })
    $btnMove.Add_Click({ & $runCopyMove "move" })

    # Header checkbox: toggles every visible row.
    $script:BulkSelecting = $false
    $chkAll.Add_Click({ Set-GridSelectAll -Grid $grid -HeaderCheckBox $chkAll -Checked $chkAll.Checked })
    $grid.Add_ColumnHeaderMouseClick({
        param($sender, $e)
        if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
        if ($grid.Columns[$e.ColumnIndex].Name -ne "Select") { return }
        Set-GridSelectAll -Grid $grid -HeaderCheckBox $chkAll -Checked (-not $chkAll.Checked)
    })
    $grid.Add_CellValueChanged({
        param($sender, $e)
        if ($script:BulkSelecting) { return }
        if ($e.RowIndex -lt 0 -or $grid.Columns[$e.ColumnIndex].Name -ne "Select") { return }
        $all = ($grid.Rows.Count -gt 0)
        foreach ($row in $grid.Rows) { if (-not [bool]$row.Cells["Select"].Value) { $all = $false; break } }
        $chkAll.Checked = $all
    })
    $grid.Add_ColumnWidthChanged({ & $placeHeaderCheckbox })
    $grid.Add_Resize({ & $placeHeaderCheckbox })
    $grid.Add_Scroll({ & $placeHeaderCheckbox })

    $btnSharingReport.Add_Click({
        $selected = @(Get-SelectedApps -Grid $grid -Inventory $script:Inventory)
        if ($selected.Count -eq 0) { $selected = @($script:Inventory) }
        & $runSharingReport $selected
    })
    $btnShareReportSelected.Add_Click({
        $selected = & $requireSelection
        if ($null -eq $selected) { return }
        & $runSharingReport $selected
    })
    $btnShareReportAll.Add_Click({ & $runSharingReport @($script:Inventory) })
    $btnExportSharing.Add_Click({
        $path = Export-SharingReport -Rows $script:SharingRows
        if ($path) { Add-Log -Box $logBox -Text "Sharing report CSV saved: $path" } else { Add-Log -Box $logBox -Text "Run a sharing report first." }
    })

    $btnComponents.Add_Click({
        try {
            $selected = & $requireSelection
            if ($null -eq $selected) { return }
            [void](Show-ComponentsReport -Apps $selected -LogBox $logBox)
        } catch {
            Add-Log -Box $logBox -Text $_.Exception.Message
        }
    })

    $btnOrphans.Add_Click({
        try {
            if (@($script:AllInventory).Count -eq 0) {
                [System.Windows.Forms.MessageBox]::Show("Load inventory first.", "App Manager", "OK", "Warning") | Out-Null
                return
            }
            $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
            $orphans = @(Get-OrphanCandidates -Apps $script:AllInventory -LogBox $logBox)
            $form.Cursor = [System.Windows.Forms.Cursors]::Default
            if ($orphans.Count -eq 0) {
                Add-Log -Box $logBox -Text "No orphan candidates found."
                & $applyEnvFilter
                return
            }
            # Show only the orphans, pre-check them, then offer to assign a new owner in one step.
            $cmbEnvFilter.SelectedIndex = 0
            $txtSearch.Text = ""
            $cmbStatus.SelectedItem = "Orphan candidates"
            & $applyEnvFilter
            foreach ($row in $grid.Rows) { $row.Cells["Select"].Value = $true }
            Add-Type -AssemblyName Microsoft.VisualBasic
            $newOwner = [Microsoft.VisualBasic.Interaction]::InputBox(
                "$($orphans.Count) orphan app(s) found and selected.`n`nEnter the new owner (email or object ID; comma-separate for several), or leave empty to skip:",
                "Assign new owner", $txtPrincipals.Text)
            if ($newOwner.Trim()) {
                $principals = @($newOwner.Split(",") | ForEach-Object { $_.Trim() } | Where-Object { $_ })
                Invoke-OwnerOperation -Mode "add" -Apps $orphans -Principals $principals -LogBox $logBox
                if (-not $script:DryRun) {
                    foreach ($o in $orphans) { $o.OrphanStatus = "Owner assigned" }
                    Update-AppDerivedFields -Apps $orphans
                    Add-Log -Box $logBox -Text "Assigned $($principals -join ', ') as owner. Click Refresh later to see the updated owner."
                }
                & $applyEnvFilter
            }
        } catch {
            Add-Log -Box $logBox -Text $_.Exception.Message
        } finally {
            $form.Cursor = [System.Windows.Forms.Cursors]::Default
        }
    })

    $btnRisk.Add_Click({
        try {
            $selected = @(Get-SelectedApps -Grid $grid -Inventory $script:Inventory)
            $scope = @(if ($selected.Count -gt 0) { $selected } else { $script:Inventory })
            $path = Export-RiskReport -Apps $scope
            $risky = @($scope | Where-Object { $_.RiskScore -gt 0 })
            Add-Log -Box $logBox -Text "Risk report: $($risky.Count) of $($scope.Count) app(s) flagged. Saved: $path"
            foreach ($r in ($risky | Sort-Object RiskScore -Descending | Select-Object -First 10)) { Add-Log -Box $logBox -Text "  $($r.Name): $($r.RiskFlags)" }
        } catch {
            Add-Log -Box $logBox -Text "Risk report failed: $($_.Exception.Message)"
        }
    })

    $btnAudit.Add_Click({
        $path = Get-AuditLogPath
        if (Test-Path $path) {
            Start-Process $path
        } else {
            Add-Log -Box $logBox -Text "No audit entries yet. Live changes will be recorded in: $path"
        }
    })

    $btnCreateLink.Add_Click({
        try {
            $selected = & $requireSelection
            if ($null -eq $selected) { return }
            $confirm = [System.Windows.Forms.MessageBox]::Show(
                "Create a tenant-wide share link for $(@($selected).Count) app(s)? Anyone in the tenant with the link gets App reader (play) access.",
                "Confirm share link", [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
            if ($confirm -ne [System.Windows.Forms.DialogResult]::Yes) { return }
            Invoke-LinkOperation -Mode create -Apps $selected -LogBox $logBox
        } catch {
            Add-Log -Box $logBox -Text $_.Exception.Message
        }
    })

    $btnRevokeLinks.Add_Click({
        try {
            $selected = & $requireSelection
            if ($null -eq $selected) { return }
            $confirm = [System.Windows.Forms.MessageBox]::Show(
                "Revoke ALL share links of $(@($selected).Count) app(s)? People who redeemed a link lose that access.",
                "Confirm revoke", [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Warning)
            if ($confirm -ne [System.Windows.Forms.DialogResult]::Yes) { return }
            Invoke-LinkOperation -Mode revoke -Apps $selected -LogBox $logBox
        } catch {
            Add-Log -Box $logBox -Text $_.Exception.Message
        }
    })

    $btnRevokeSelectedLinks.Add_Click({
        try {
            $linkIdsByApp = @{}
            foreach ($row in $sharingGrid.SelectedRows) {
                if ([string]$row.Cells["Access"].Value -ne "Share link") { continue }
                $appId = [string]$row.Cells["AppId"].Value
                if (-not $linkIdsByApp.ContainsKey($appId)) { $linkIdsByApp[$appId] = @() }
                $linkIdsByApp[$appId] += [string]$row.Cells["PrincipalId"].Value
            }
            if ($linkIdsByApp.Count -eq 0) {
                [System.Windows.Forms.MessageBox]::Show("Select one or more 'Share link' rows in the sharing table first.", "App Manager", "OK", "Warning") | Out-Null
                return
            }
            $apps = @($script:AllInventory | Where-Object { $linkIdsByApp.ContainsKey($_.AppId) })
            Invoke-LinkOperation -Mode revoke -Apps $apps -LinkIdsByApp $linkIdsByApp -LogBox $logBox
            if (-not $script:DryRun) {
                $script:SharingRows = @($script:SharingRows | Where-Object { -not ($_.Access -eq "Share link" -and $linkIdsByApp.ContainsKey($_.AppId) -and @($linkIdsByApp[$_.AppId]) -contains $_.PrincipalId) })
                & $applySharingFilter
            }
        } catch {
            Add-Log -Box $logBox -Text $_.Exception.Message
        }
    })

    $btnRunCsv.Add_Click({
        try {
            if (@($script:AllInventory).Count -eq 0) {
                [System.Windows.Forms.MessageBox]::Show("Load inventory first.", "App Manager", "OK", "Warning") | Out-Null
                return
            }
            $dlg = New-Object System.Windows.Forms.OpenFileDialog
            $dlg.Filter = "CSV or text (*.csv;*.txt)|*.csv;*.txt|All files (*.*)|*.*"
            $dlg.Title = "Select bulk action file (AppId, Action, Principals, Access, TargetEnvironmentId)"
            if ($dlg.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return }
            $defaultTarget = & $getTargetEnv
            $plan = @(Import-BulkPlan -Path $dlg.FileName -DefaultPrincipals $txtPrincipals.Text.Trim() -DefaultAccess ([string]$cmbAccess.SelectedItem) -DefaultTargetEnvironmentId $defaultTarget)
            if ($plan.Count -eq 0) {
                Add-Log -Box $logBox -Text "No rows found in $($dlg.FileName)."
                return
            }
            $noAction = @($plan | Where-Object { -not $_.Action })
            if ($noAction.Count -gt 0) {
                Add-Type -AssemblyName Microsoft.VisualBasic
                $chosen = [Microsoft.VisualBasic.Interaction]::InputBox(
                    "$($noAction.Count) row(s) have no Action column value. Enter the action to apply to them:`n`n$($script:SupportedActions -join ', ')",
                    "Bulk action", "Block")
                if (-not $chosen.Trim()) { return }
                if ($script:SupportedActions -notcontains $chosen.Trim()) {
                    [System.Windows.Forms.MessageBox]::Show("Unknown action '$chosen'.", "App Manager", "OK", "Warning") | Out-Null
                    return
                }
                foreach ($r in $noAction) { $r.Action = $chosen.Trim() }
            }
            $bad = @($plan | Where-Object { $script:SupportedActions -notcontains $_.Action } | Select-Object -ExpandProperty Action -Unique)
            if ($bad.Count -gt 0) {
                [System.Windows.Forms.MessageBox]::Show("Unknown action(s) in file: $($bad -join ', ')", "App Manager", "OK", "Warning") | Out-Null
                return
            }
            $summary = ($plan | Group-Object Action | ForEach-Object { "  $($_.Name): $($_.Count) app(s)" }) -join [Environment]::NewLine
            $modeText = if ($script:DryRun) { "DRY RUN (no changes)" } else { "LIVE" }
            $confirm = [System.Windows.Forms.MessageBox]::Show(
                "Run $($plan.Count) row(s) from $([System.IO.Path]::GetFileName($dlg.FileName))? [$modeText]$([Environment]::NewLine)$([Environment]::NewLine)$summary",
                "Confirm bulk run", [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Warning)
            if ($confirm -ne [System.Windows.Forms.DialogResult]::Yes) { return }
            $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
            $script:RunFailures = 0
            Invoke-BulkPlan -Plan $plan -Inventory $script:AllInventory -PreserveAccess $chkPreserve.Checked -StaleDays $StaleDays -LogBox $logBox -ProgressBar $progressOperation -ProgressLabel $lblOperationStatus
            Add-Log -Box $logBox -Text "Bulk run finished with $($script:RunFailures) failure(s)."
            $changing = @($plan | Where-Object { @("Delete", "Copy", "Move") -contains $_.Action })
            if ($changing.Count -gt 0 -and -not $script:DryRun) { & $loadInventory } else { & $applyEnvFilter }
        } catch {
            Add-Log -Box $logBox -Text "Bulk run failed: $($_.Exception.Message)"
        } finally {
            $form.Cursor = [System.Windows.Forms.Cursors]::Default
        }
    })

    $btnAdminCenter.Add_Click({
        # Usage and Monitor charts are only exposed in the Microsoft 365 admin center.
        try {
            $selected = @(Get-SelectedApps -Grid $grid -Inventory $script:Inventory)
            if ($selected.Count -gt 0) {
                $ids = ($selected | ForEach-Object { $_.AppId }) -join [Environment]::NewLine
                try {
                    [System.Windows.Forms.Clipboard]::SetText($ids)
                    Add-Log -Box $logBox -Text "Copied $($selected.Count) App ID(s) to clipboard. Paste into the admin center search to view Usage/Monitor."
                } catch {
                    Add-Log -Box $logBox -Text "App ID(s): $($ids -replace '\r?\n', ', ')"
                }
            }
            Start-Process "https://admin.cloud.microsoft/#/apps/all"
        } catch {
            Add-Log -Box $logBox -Text "Could not open admin center: $($_.Exception.Message)"
        }
    })

    [void]$form.ShowDialog()
}

function Invoke-AppManagerSelfTest {
    Ensure-CliAvailable
    Ensure-CmrCliCachePath
    $auth = Get-AuthStatus
    $envs = @()
    try { $envs = @(Get-TenantEnvironmentsFromApi) } catch {}
    $apps = @()
    $appsError = ""
    try { $apps = @(Get-AppInventory -EnvironmentId "") } catch { $appsError = $_.Exception.Message }
    $enriched = 0
    try {
        $apps = @(Update-InventoryFromAdminApi -Apps $apps)
        $enriched = @($apps | Where-Object { $_.Owner -and $_.Owner -ne "-" }).Count
    } catch {}
    [pscustomobject]@{
        cliPath        = $script:CmrCliPath
        signedIn       = $auth.SignedIn
        activeAccount  = $auth.ActiveAccount
        authError      = $auth.Error
        envCount       = $envs.Count
        appCount       = $apps.Count
        appsWithOwner  = $enriched
        appListError   = $appsError
        prerequisites  = @(Get-PrerequisiteStatus | ForEach-Object { "{0}: {1}" -f $_.Name, $(if ($_.Installed) { "OK" } elseif ($_.Required) { "MISSING" } else { "missing (optional)" }) })
    } | ConvertTo-Json -Depth 4
}

try {
    if ($InstallPrerequisites) {
        $script:Headless = $true
        Write-Host "Prerequisites before:"; Show-PrerequisiteReport
        $allOk = Install-Prerequisites
        Write-Host "Prerequisites after:"; Show-PrerequisiteReport
        if ($allOk) { Write-Host "Next: ms auth login, then az login --tenant <tenant-id>, then .\AppManager.ps1 -SetupAdminApp" }
        exit ([int](-not $allOk))
    } elseif ($SetupAdminApp) {
        $script:Headless = $true
        Ensure-CliAvailable
        $existing = Find-AdminAppRegistration
        if ($existing) {
            Save-ClientId -TenantId (Get-ActiveTenantId) -ClientId $existing
            Write-Host "App registration '$AdminAppName' already exists in tenant $(Get-ActiveTenantId): $existing (saved to appmanager.settings.json)"
        } else {
            Write-Host "Created: $(New-AdminAppRegistration)"
        }
    } elseif ($SelfTest) {
        Invoke-AppManagerSelfTest | Write-Output
    } elseif ($Action -or $AppIdsFile -or $AppIds.Count -gt 0) {
        $exitCode = @(Invoke-HeadlessRun)[-1]
        exit ([int]$exitCode)
    } elseif (-not $NoUi) {
        New-Ui
    }
} catch {
    Write-Error $_.Exception.Message
    if ($script:Headless) { exit 1 }
}
