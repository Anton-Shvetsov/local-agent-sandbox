#!/usr/bin/env pwsh
param(
    [ValidateSet('up','check','start','stop','logs','reset','app','validate','build')][string]$Action='up',
    [ValidateSet('low','medium','high','xhigh','max')][string]$Effort='xhigh',
    [ValidateNotNullOrEmpty()][string]$Task='Tasks/task_web',
    [ValidateRange(1,2147483647)][int]$Timer,
    [switch]$Git,
    [ValidatePattern('^(run_[1-9][0-9]*|last|none)$')][string]$Continue
)
$ErrorActionPreference = 'Stop'
$invocationDirectory = (Get-Location).Path
Set-Location -LiteralPath $PSScriptRoot
$project = 'agent-sandbox'
if ($Action -eq 'check') { $project += '-smoke' }
$taskPath = '/TASK.md'
$utf8 = [Text.UTF8Encoding]::new($false)
$onWindows = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT
if (!$onWindows) {
    # Docker Desktop compares shared paths case-sensitively, and Compose takes the directory spelling
    # from $PWD. Use the on-disk spelling so "cd ~/projects" works the same as "cd ~/Projects".
    $canonicalRoot = & /bin/pwd -P
    Set-Location -LiteralPath $canonicalRoot
    $env:PWD = $canonicalRoot
}
# Every host path below (bind mounts included) derives from this correctly spelled root.
$projectRoot = (Get-Location).Path
$runsRoot = Join-Path $projectRoot 'runs'
function Read-Settings([string]$path) {
    # Same KEY=VALUE file Docker Compose reads. Process environment wins, as in Compose.
    if (!(Test-Path -LiteralPath $path -PathType Leaf)) { throw "Missing settings file: $path. Copy .env.example to .env and fill in MODEL_AUTH_TOKEN." }
    $settings = @{}
    foreach ($line in [IO.File]::ReadAllLines($path)) {
        $line = $line.Trim()
        if (!$line -or $line.StartsWith('#')) { continue }
        if ($line -notmatch '^([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$') { throw "Bad line in ${path}: $line" }
        $key = $Matches[1]
        $value = $Matches[2]
        if ($value -match '^"(.*)"$' -or $value -match "^'(.*)'$") { $value = $Matches[1] }
        $settings[$key] = $value
    }
    foreach ($key in @($settings.Keys)) {
        $override = [Environment]::GetEnvironmentVariable($key)
        if ($override) { $settings[$key] = $override }
    }
    return $settings
}
function Get-Setting([string]$name) {
    $value = $settings[$name]
    if (!$value) { throw "Set $name in .env" }
    return $value
}
function Resolve-HomePath([string]$path) {
    if ($path -eq '~') { return $HOME }
    if ($path -match '^~[\\/](.*)$') { return Join-Path $HOME $Matches[1] }
    return $path
}
function Get-FileOwner([string]$path) {
    if ($onWindows) { return (Get-Acl -LiteralPath $path).Owner }
    if ($IsMacOS) { return (& stat -f '%Su' $path) }
    return (& stat -c '%U' $path)
}
$settings = Read-Settings (Join-Path $projectRoot '.env')
$modelRoute = Get-Setting 'MODEL_ROUTE'
if ($modelRoute -notin 'direct','tailscale') { throw 'MODEL_ROUTE in .env must be direct or tailscale' }
$appHostPort = 0
if (![int]::TryParse((Get-Setting 'APP_HOST_PORT'), [ref]$appHostPort) -or $appHostPort -lt 1024 -or $appHostPort -gt 65535) { throw 'APP_HOST_PORT in .env must be a port number 1024-65535' }
$appHostname = Get-Setting 'APP_HOSTNAME'
if ($appHostname -notmatch '^[A-Za-z0-9.-]+$') { throw 'APP_HOSTNAME in .env must be a plain host name, e.g. sandbox.localhost' }
$appUrl = "http://${appHostname}:$appHostPort/"
$composeFiles = @('-f','compose.yaml')
if ($modelRoute -eq 'tailscale') { $composeFiles += @('-f','compose.tailscale.yaml') }
# Matches the external volume name in compose.tailscale.yaml; survives reset so login happens once.
$tailscaleVolume = 'agent-sandbox-tailscale-state'
function Resolve-TaskDirectory([string]$path, [bool]$explicit) {
    if ([IO.Path]::IsPathRooted($path)) { $candidate = $path }
    elseif ($explicit) { $candidate = Join-Path $invocationDirectory $path }
    else { $candidate = Join-Path $projectRoot $path }
    $item = Get-Item -LiteralPath $candidate -Force
    if (!$item.PSIsContainer) { throw "Expected a task directory: $candidate" }
    return $item.FullName
}
function Get-PathKind([string]$path) {
    # Never follows a symlink: a link (even a dangling one) is reported as 'link'.
    if ($null -ne [IO.FileInfo]::new($path).LinkTarget) { return 'link' }
    if ([IO.Directory]::Exists($path)) { return 'directory' }
    if ([IO.File]::Exists($path)) { return 'file' }
    return 'none'
}
function Assert-TaskDirectory([string]$directory) {
    # Exact, case-sensitive names: a typo such as Data/ or requirements.md is an error, not silently ignored.
    $expected = [ordered]@{ 'Task.md' = 'file'; 'task.json' = 'file'; 'requirements.txt' = 'file'; 'starter' = 'directory'; 'data' = 'directory' }
    $found = @()
    foreach ($item in Get-ChildItem -LiteralPath $directory -Force) {
        if ($item.Name -ceq '.DS_Store') { continue }   # macOS Finder clutter
        $kind = $null
        foreach ($name in $expected.Keys) { if ($item.Name -ceq $name) { $kind = $expected[$name] } }
        if (!$kind) { throw "Unexpected entry in task folder: $($item.FullName). Allowed: Task.md, task.json, requirements.txt, starter/, data/" }
        if ((Get-PathKind $item.FullName) -ne $kind) { throw "$($item.FullName) must be a $kind (not a symlink)" }
        $found += $item.Name
    }
    foreach ($name in 'Task.md','task.json','requirements.txt') {
        if ($found -cnotcontains $name) { throw "Missing task input: $(Join-Path $directory $name)" }
    }
    if ($found -ccontains 'starter' -and (Get-PathKind (Join-Path $directory 'starter/data')) -ne 'none') {
        throw "starter/ must not contain data: work/data is reserved for the task's data/ folder and is not committed"
    }
}
function Read-TaskConfig([string]$path) {
    $text = [IO.File]::ReadAllText($path)
    try { $config = ConvertFrom-Json -InputObject $text -AsHashtable -ErrorAction Stop } catch { throw "Invalid JSON in ${path}: $($_.Exception.Message)" }
    if ($config -isnot [Collections.IDictionary]) { throw "$path must contain a JSON object, e.g. {}" }
    $names = 'chromium','apt','git','effort','timer','memory','cpus','shm','continue'
    foreach ($key in $config.Keys) {
        if ($key -cnotin $names) { throw "Unknown key '$key' in $path. Allowed: $($names -join ', ')" }
    }
    $value = @{}
    foreach ($key in $names) { $value[$key] = $config[$key] }
    $isInteger = { param($v) $v -is [int] -or $v -is [long] }
    $sizePattern = '^[1-9][0-9]*[kmg]$'
    foreach ($key in 'chromium','git') {
        if ($null -ne $value[$key] -and $value[$key] -isnot [bool]) { throw "$key in $path must be true or false" }
    }
    $apt = @()
    if ($null -ne $value.apt) {
        if ($value.apt -isnot [Collections.IList]) { throw "apt in $path must be a list of package names" }
        foreach ($package in $value.apt) {
            if ($package -isnot [string] -or $package -cnotmatch '^[a-z0-9][a-z0-9.+-]*$') { throw "Bad apt package name in ${path}: $package" }
            $apt += $package
        }
    }
    if ($null -ne $value.effort -and $value.effort -cnotin 'low','medium','high','xhigh','max') { throw "effort in $path must be one of low, medium, high, xhigh, max" }
    if ($null -ne $value.timer -and (!(& $isInteger $value.timer) -or $value.timer -lt 1 -or $value.timer -gt [int]::MaxValue)) { throw "timer in $path must be a whole number of minutes" }
    foreach ($key in 'memory','shm') {
        if ($null -ne $value[$key] -and ($value[$key] -isnot [string] -or $value[$key] -cnotmatch $sizePattern)) { throw "$key in $path must be a size like `"8g`", `"512m`"" }
    }
    if ($null -ne $value.cpus -and (!(& $isInteger $value.cpus) -and $value.cpus -isnot [double] -and $value.cpus -isnot [decimal] -or $value.cpus -le 0)) { throw "cpus in $path must be a positive number" }
    if ($null -ne $value['continue'] -and ($value['continue'] -isnot [string] -or $value['continue'] -cnotmatch '^(run_[1-9][0-9]*|last)$')) { throw "continue in $path must be null, `"last`" or a run name like `"run_5`"" }
    $value.apt = $apt
    return $value
}
if ($Action -in 'up','start','build','check') {
    $taskDirectory = Resolve-TaskDirectory $Task ($PSBoundParameters.ContainsKey('Task'))
    Assert-TaskDirectory $taskDirectory
    $taskSource = Join-Path $taskDirectory 'Task.md'
    $taskConfigSource = Join-Path $taskDirectory 'task.json'
    $requirementsSource = Join-Path $taskDirectory 'requirements.txt'
    $taskConfig = Read-TaskConfig $taskConfigSource
    # A flag given on the command line wins over task.json, which wins over the built-in defaults.
    $continueFrom = if ($PSBoundParameters.ContainsKey('Continue')) { if ($Continue -eq 'none') { $null } else { $Continue } } else { $taskConfig['continue'] }
    $taskSettings = [pscustomobject]@{
        effort = if ($PSBoundParameters.ContainsKey('Effort')) { $Effort } elseif ($taskConfig.effort) { $taskConfig.effort } else { 'xhigh' }
        timer = if ($PSBoundParameters.ContainsKey('Timer')) { $Timer } elseif ($taskConfig.timer) { [int]$taskConfig.timer } else { $null }
        git = if ($PSBoundParameters.ContainsKey('Git')) { [bool]$Git } else { [bool]$taskConfig.git }
        chromium = [bool]$taskConfig.chromium
        apt = [string[]]$taskConfig.apt
        memory = $taskConfig.memory
        cpus = $taskConfig.cpus
        shm = if ($taskConfig.shm) { $taskConfig.shm } else { '1g' }
        continueFrom = $continueFrom
    }
}
$gitGiven = $PSBoundParameters.ContainsKey('Git')
$continueGiven = $PSBoundParameters.ContainsKey('Continue')
function Set-SandboxEnvironment($settings) {
    # Build arguments and container limits for compose. $settings is $taskSettings or a run.json;
    # a run.json from before task.json has no chromium entry, and those images always had Chromium.
    $env:SANDBOX_GIT = if ($settings.git) { '1' } else { '0' }
    $env:SANDBOX_CHROMIUM = if ($null -eq $settings.chromium -or $settings.chromium) { '1' } else { '0' }
    $env:SANDBOX_APT = @($settings.apt | Where-Object { $_ }) -join ' '
    $env:SANDBOX_MEMORY = if ($settings.memory) { $settings.memory } else { '0' }
    $env:SANDBOX_CPUS = if ($settings.cpus) { [string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0}', $settings.cpus) } else { '0' }
    $env:SANDBOX_SHM = if ($settings.shm) { $settings.shm } else { '1g' }
}
function Invoke-ProjectCompose {
    & docker compose -p $project @composeFiles @args
    if ($LASTEXITCODE) { throw "Compose failed ($LASTEXITCODE)" }
}
function Start-ProjectStack {
    $token = Get-Setting 'MODEL_AUTH_TOKEN'
    if ($token -match '\s') { throw 'MODEL_AUTH_TOKEN in .env must not contain spaces' }
    if (!$token) { throw "Missing env.ANTHROPIC_AUTH_TOKEN in $profileFile" }
    if ($modelRoute -eq 'tailscale') { Initialize-TailscaleNode }
    Invoke-ProjectCompose up -d --build --wait
    $token | docker compose -p $project @composeFiles exec -T sbx-model-relay sh -c 'umask 077 && cat > /tmp/strata'
    if ($LASTEXITCODE) { throw 'Relay setup failed' }
    if ($modelRoute -eq 'tailscale') {
        Connect-Tailscale
        Test-ModelRoute
    }
}
function Initialize-TailscaleNode {
    # Login happens once, before the stack starts, in a throwaway container on the same state volume.
    # The sidecar's own startup gives up on login after about a minute, which is too short for a browser login.
    if (Invoke-ProjectCompose ps -q sbx-ts-egress) { return }   # already running: never run two nodes on one state
    & docker volume create $tailscaleVolume | Out-Null
    if ($LASTEXITCODE) { throw 'Tailscale state volume setup failed' }
    $image = @(Invoke-ProjectCompose config --images | Where-Object { $_ -like 'tailscale/*' })[0]
    if (!$image) { throw 'Tailscale image not found in compose.tailscale.yaml' }
    $script = @'
set -u
tailscaled --tun=userspace-networking --statedir=/var/lib/tailscale --socket=/tmp/ts.sock --no-logs-no-support >/tmp/tailscaled.log 2>&1 &
ts() { tailscale --socket=/tmp/ts.sock "$@"; }
state=
for i in $(seq 100); do
  state=$(ts status --json 2>/dev/null | sed -n 's/^  "BackendState": "\(.*\)",$/\1/p')
  case "$state" in Running|NeedsLogin|NeedsMachineAuth|Stopped) break;; esac
  sleep 0.3
done
case "$state" in
  Running) echo "Tailscale: node already logged in"; exit 0 ;;
  NeedsMachineAuth) echo "Tailscale: approve the device in the Tailscale admin console, then run the command again." >&2; exit 3 ;;
  NeedsLogin|Stopped) ;;
  *) echo "Tailscale: unexpected state '$state'" >&2; cat /tmp/tailscaled.log >&2; exit 4 ;;
esac
set -- --hostname="$TS_HOSTNAME" --shields-up --accept-routes=false --accept-dns=false
if [ "$AUTH_MODE" = key ]; then
  ts up --auth-key=file:/dev/stdin --timeout=60s "$@" && echo "Tailscale: logged in with the auth key (the key file can now be deleted)"
else
  echo "Tailscale needs a one-time login for this sandbox node. Open the link below in a browser (waiting up to 5 minutes)."
  echo "Or save an auth key to the TAILSCALE_AUTHKEY_FILE path from .env and run the command again."
  ts up --timeout=300s "$@" && echo "Tailscale: logged in"
fi
'@
    $keyFile = Resolve-HomePath (Get-Setting 'TAILSCALE_AUTHKEY_FILE')
    $useKey = Test-Path -LiteralPath $keyFile -PathType Leaf
    $dockerArgs = @('run','--rm','--name',"$project-tailscale-login",'--cap-drop','ALL','--security-opt','no-new-privileges:true','--read-only',
        '--tmpfs','/tmp','--tmpfs','/run','--mount',"type=volume,source=$tailscaleVolume,target=/var/lib/tailscale",
        '-e',"TS_HOSTNAME=$(Get-Setting 'TAILSCALE_HOSTNAME')",'-e',"AUTH_MODE=$(if ($useKey) {'key'} else {'link'})",
        '-e','HTTP_PROXY=','-e','HTTPS_PROXY=','-e','ALL_PROXY=','-e','http_proxy=','-e','https_proxy=','-e','all_proxy=')
    if ($useKey) {
        $key = (Get-Content -LiteralPath $keyFile -Raw).Trim()
        if (!$key) { throw "Empty auth key file: $keyFile" }
        # The key goes over stdin: it is never mounted or stored in a container config.
        $key | & docker @dockerArgs -i --entrypoint sh $image -c $script | Out-Host
    } else {
        & docker @dockerArgs --entrypoint sh $image -c $script | Out-Host
    }
    if ($LASTEXITCODE) { throw "Tailscale login did not complete (exit $LASTEXITCODE)." }
}
function Connect-Tailscale {
    $deadline = [DateTime]::UtcNow.AddSeconds(60)
    while ($true) {
        $json = & docker compose -p $project @composeFiles exec -T sbx-ts-egress tailscale status --json 2>$null
        $state = try { (($json -join "`n") | ConvertFrom-Json).BackendState } catch { $null }
        if ($state -eq 'Running') { Write-Host 'Tailscale: connected'; return }
        if ([DateTime]::UtcNow -gt $deadline) { throw "Tailscale sidecar did not connect (state: $state). See: docker compose -p $project logs sbx-ts-egress" }
        Start-Sleep -Seconds 2
    }
}
function Test-ModelRoute {
    # Any HTTP answer from the model server proves the path; the sidecar proxy answers 502 when it cannot dial.
    $probe = @'
const u = new URL(process.env.MODEL_PROXY)
const authority = process.env.MODEL_HOST + ':' + process.env.MODEL_PORT
const req = require('http').request({host: u.hostname, port: u.port, path: 'http://' + authority + '/', headers: {host: authority}}, r => {
  console.log('Model server via Tailscale: HTTP ' + r.statusCode)
  process.exit(r.statusCode === 502 || r.statusCode === 504 ? 1 : 0)
})
req.on('error', e => { console.log('Model server via Tailscale: ' + e.code); process.exit(1) })
req.setTimeout(15000, () => req.destroy(Object.assign(Error('timeout'), {code: 'TIMEOUT'})))
req.end()
'@
    $probe | docker compose -p $project @composeFiles exec -T sbx-model-relay node - | Out-Host
    if ($LASTEXITCODE) { throw "Relay cannot reach the model server through Tailscale. Check the tailnet ACL for $(Get-Setting 'TAILSCALE_HOSTNAME') -> $(Get-Setting 'MODEL_HOST'):$(Get-Setting 'MODEL_PORT')." }
}
function Get-ProjectAgent {
    $id = Invoke-ProjectCompose ps -aq sbx-agent
    if (!$id) { return }
    $inspection = & docker inspect --format '{{json .}}' $id | ConvertFrom-Json
    if ($LASTEXITCODE) { throw 'Agent inspection failed' }
    $name = $inspection.Config.Labels.'org.agent-sandbox.run'
    if (!$name) { $name = 'legacy' }
    $model = ($inspection.Config.Env | Where-Object { $_ -like 'ANTHROPIC_MODEL=*' } | Select-Object -First 1) -replace '^ANTHROPIC_MODEL=', ''
    [pscustomobject]@{ Id = $id; RunName = $name; Running = $inspection.State.Running; Image = $inspection.Image; Model = $model }
}
function Assert-IdleAgent($agent) {
    if (!$agent -or !$agent.Running) { return }
    $processes = & docker top $agent.Id -eo pid,comm
    if ($LASTEXITCODE) { throw 'Agent process inspection failed' }
    if ($processes -match '^\s*[0-9]+\s+claude\s*$') { throw 'A Claude session is already running. Wait for it to finish or stop it first.' }
}
function Assert-RealDirectory([string]$path) {
    $item = Get-Item -LiteralPath $path -Force
    if (!$item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "$path must be a real directory"
    }
}
function Select-Run([string]$name) {
    if ($name -eq 'legacy') {
        $legacyArchive = Join-Path $runsRoot 'run_1'
        $legacyMetadataPath = Join-Path $legacyArchive 'run.json'
        if ((Test-Path -LiteralPath $legacyMetadataPath -PathType Leaf) -and (Test-Path -LiteralPath (Join-Path $legacyArchive 'work') -PathType Container)) {
            $legacyMetadata = Get-Content -LiteralPath $legacyMetadataPath -Raw | ConvertFrom-Json
            if ($legacyMetadata.legacyRunFolder) { $name = 'run_1' }
        }
    }
    if ($name -eq 'legacy') {
        $env:SANDBOX_RUN_NAME = 'legacy'
        $env:SANDBOX_WORK_DIR = './work'
        $env:SANDBOX_RUN_CONTEXT = '.'
        return
    }
    if ($name -notmatch '^run_[1-9][0-9]*$') { throw "Invalid run name: $name" }
    $run = Join-Path $runsRoot $name
    Assert-RealDirectory $runsRoot
    Assert-RealDirectory $run
    Assert-RealDirectory (Join-Path $run 'work')
    $env:SANDBOX_RUN_NAME = $name
    $env:SANDBOX_WORK_DIR = "./runs/$name/work"
    $env:SANDBOX_RUN_CONTEXT = "./runs/$name"
    # A rebuild of an existing run keeps the git, Chromium, apt and limit settings it was created with.
    $metadataPath = Join-Path $run 'run.json'
    if (Test-Path -LiteralPath $metadataPath -PathType Leaf) {
        Set-SandboxEnvironment (Get-Content -LiteralPath $metadataPath -Raw | ConvertFrom-Json)
    }
    return $run
}
function New-Run {
    if (!(Test-Path -LiteralPath $runsRoot)) { New-Item -ItemType Directory -Path $runsRoot | Out-Null }
    Assert-RealDirectory $runsRoot
    $last = 0
    foreach ($directory in Get-ChildItem -LiteralPath $runsRoot -Directory) {
        if ($directory.Name -match '^run_([1-9][0-9]*)$') { $last = [Math]::Max([long]$last, [long]$Matches[1]) }
    }
    $name = 'run_' + ($last + 1)
    $run = Join-Path $runsRoot $name
    New-Item -ItemType Directory -Path $run | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $run 'work') | Out-Null
    Select-Run $name
}
function Copy-BuildInputs([string]$run) {
    foreach ($file in 'Dockerfile','compose.yaml','compose.tailscale.yaml','.dockerignore','agent.cjs','relay.cjs','agents.json','timer.py') {
        Copy-Item -LiteralPath (Join-Path $projectRoot $file) -Destination (Join-Path $run $file) -Force
    }
    # Settings snapshot for the record, without the token.
    $snapshot = [IO.File]::ReadAllLines((Join-Path $projectRoot '.env')) | ForEach-Object {
        if ($_ -match '^\s*MODEL_AUTH_TOKEN\s*=') { 'MODEL_AUTH_TOKEN=<redacted>' } else { $_ }
    }
    [IO.File]::WriteAllLines((Join-Path $run 'run.env'), [string[]]$snapshot, $utf8)
    foreach ($pair in @(@($taskSource,'TASK.md'), @($requirementsSource,'requirements.txt'), @($taskConfigSource,'task.json'))) {
        $snapshot = Join-Path $run $pair[1]
        if ($pair[0] -ne $snapshot) { Copy-Item -LiteralPath $pair[0] -Destination $snapshot -Force }
    }
}
function Remove-Tree([string]$path) {
    # Deletes a file, symlink or directory tree. A symlink is deleted itself and never followed.
    switch (Get-PathKind $path) {
        'link' { if ($onWindows -and [IO.Directory]::Exists($path)) { [IO.Directory]::Delete($path) } else { [IO.File]::Delete($path) } }
        'directory' {
            foreach ($entry in [IO.Directory]::GetFileSystemEntries($path)) { Remove-Tree $entry }
            [IO.Directory]::Delete($path)
        }
        'file' {
            if ($onWindows) { [IO.File]::SetAttributes($path, [IO.FileAttributes]::Normal) }
            [IO.File]::Delete($path)
        }
    }
}
function Get-SpecialFiles([string]$root) {
    # FIFOs, sockets and devices. PowerShell reports them as plain files, and reading a FIFO would hang the copy.
    $set = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    if ($onWindows) { return ,$set }
    $output = & find $root '(' -type p -o -type s -o -type b -o -type c ')' -print0
    if ($LASTEXITCODE) { throw "Could not scan $root for special files" }
    foreach ($path in (($output -join "`n") -split "`0")) {
        if ($path) { [void]$set.Add([IO.Path]::GetFullPath($path)) }
    }
    return ,$set
}
function Copy-Tree([string]$source, [string]$destination, [switch]$FromRun, $stats) {
    # Copies the contents of $source into $destination, replacing entries with the same name. Never follows symlinks,
    # in the source or in the destination (writing through a link left by the agent could overwrite a host file).
    # -FromRun: the source is an agent-written work/; its symlinks are recreated as links, special files are skipped.
    # Otherwise (a task's starter/ or data/): symlinks and special files are an error, .DS_Store is skipped.
    if (!$stats) { $stats = [pscustomobject]@{ Files = 0; Bytes = [long]0; Special = (Get-SpecialFiles $source) } }
    $kind = Get-PathKind $destination
    if ($kind -ne 'directory') {
        if ($kind -ne 'none') { Remove-Tree $destination }
        [void][IO.Directory]::CreateDirectory($destination)
    }
    foreach ($child in [IO.DirectoryInfo]::new($source).GetFileSystemInfos()) {
        if (!$FromRun -and $child.Name -ceq '.DS_Store') { continue }
        $target = Join-Path $destination $child.Name
        if ($null -ne $child.LinkTarget) {
            if (!$FromRun) { throw "Symlinks are not allowed in task folders: $($child.FullName)" }
            if ((Get-PathKind $target) -ne 'none') { Remove-Tree $target }
            try {
                if ($onWindows -and $child -is [IO.DirectoryInfo]) { [void][IO.Directory]::CreateSymbolicLink($target, $child.LinkTarget) }
                else { [void][IO.File]::CreateSymbolicLink($target, $child.LinkTarget) }
                $stats.Files += 1
            } catch { Write-Warning "Symlink not copied: $($child.FullName) -> $($child.LinkTarget): $($_.Exception.Message)" }
        } elseif ($child -is [IO.DirectoryInfo]) {
            $null = Copy-Tree $child.FullName $target -FromRun:$FromRun -stats $stats
        } elseif ($stats.Special.Contains([IO.Path]::GetFullPath($child.FullName))) {
            if (!$FromRun) { throw "Special files (FIFO, socket, device) are not allowed in task folders: $($child.FullName)" }
            Write-Warning "Special file not copied: $($child.FullName)"
        } else {
            if ((Get-PathKind $target) -notin 'none','file') { Remove-Tree $target }
            [IO.File]::Copy($child.FullName, $target, $true)
            $stats.Files += 1
            $stats.Bytes += $child.Length
        }
    }
    return $stats
}
function Resolve-ContinueRun([string]$run) {
    # Turns task.json "continue" (or -Continue) into the run folder whose work/ the new run starts from.
    $name = $taskSettings.continueFrom
    if (!$name) { return $null }
    $current = if ($run) { Split-Path -Leaf $run } else { '' }
    if ($name -eq 'last') {
        # The newest run that got as far as a session: prepared and build_failed runs have an untouched work/.
        $name = $null
        $best = 0
        foreach ($directory in Get-ChildItem -LiteralPath $runsRoot -Directory) {
            if ($directory.Name -notmatch '^run_([1-9][0-9]*)$' -or $directory.Name -eq $current -or [long]$Matches[1] -le $best) { continue }
            $number = [long]$Matches[1]
            $metadataPath = Join-Path $directory.FullName 'run.json'
            if (!(Test-Path -LiteralPath $metadataPath -PathType Leaf)) { continue }
            if ((Get-Content -LiteralPath $metadataPath -Raw | ConvertFrom-Json).status -in 'prepared','build_failed') { continue }
            $name = $directory.Name
            $best = $number
        }
        if (!$name) { throw 'continue is "last", but there is no earlier run with a session to continue from' }
    }
    if ($name -eq $current) { throw "$current cannot continue from itself" }
    $source = Join-Path $runsRoot $name
    if ((Get-PathKind $source) -eq 'none') { throw "continue: $name does not exist in $runsRoot" }
    Assert-RealDirectory $source
    Assert-RealDirectory (Join-Path $source 'work')
    return $source
}
function Copy-TaskFiles([string]$run, [string]$continueSource) {
    # Fills work/: the continued run's work/, then starter/ on top, then data/ into work/data.
    $work = Join-Path $run 'work'
    $counts = [ordered]@{ starterFiles = 0; dataFiles = 0; dataBytes = [long]0 }
    if ($continueSource) {
        $copied = Copy-Tree (Join-Path $continueSource 'work') $work -FromRun
        Write-Host "Continued from $(Split-Path -Leaf $continueSource): $($copied.Files) files and links"
    }
    $starter = Join-Path $taskDirectory 'starter'
    if ((Get-PathKind $starter) -eq 'directory') { $counts.starterFiles = (Copy-Tree $starter $work).Files }
    $data = Join-Path $taskDirectory 'data'
    if ((Get-PathKind $data) -eq 'directory') {
        $copied = Copy-Tree $data (Join-Path $work 'data')
        $counts.dataFiles = $copied.Files
        $counts.dataBytes = $copied.Bytes
    }
    return $counts
}
function Prepare-Run([string]$run) {
    # Checks first, before anything in the run folder changes.
    $continueSource = Resolve-ContinueRun $run
    $work = Join-Path $run 'work'
    # A run is prepared again by each up/start until its session starts; refill work/ from the current task each time.
    # Only a run that run.json marks as prepared is cleared: no session has written to its work/ yet.
    $entries = [IO.Directory]::GetFileSystemEntries($work)
    if ($entries) {
        $metadataPath = Join-Path $run 'run.json'
        $isPrepared = (Test-Path -LiteralPath $metadataPath -PathType Leaf) -and ((Get-Content -LiteralPath $metadataPath -Raw | ConvertFrom-Json).status -eq 'prepared')
        if (!$isPrepared) { throw "$work is not empty and run.json does not mark the run as prepared; not overwriting it. Use reset, then start for a new run." }
    }
    Copy-BuildInputs $run
    foreach ($entry in $entries) { Remove-Tree $entry }
    $continuedTaskSource = $null
    if ($continueSource) {
        $sourceMetadataPath = Join-Path $continueSource 'run.json'
        if (Test-Path -LiteralPath $sourceMetadataPath -PathType Leaf) { $continuedTaskSource = (Get-Content -LiteralPath $sourceMetadataPath -Raw | ConvertFrom-Json).taskSource }
    }
    $counts = Copy-TaskFiles $run $continueSource
    Set-SandboxEnvironment $taskSettings
    $metadata = [ordered]@{
        run = Split-Path -Leaf $run
        taskDirectory = $taskDirectory
        task = 'TASK.md'
        taskSource = $taskSource
        taskSHA256 = (Get-FileHash -LiteralPath (Join-Path $run 'TASK.md')).Hash.ToLowerInvariant()
        taskConfig = 'task.json'
        taskConfigSource = $taskConfigSource
        taskConfigSHA256 = (Get-FileHash -LiteralPath (Join-Path $run 'task.json')).Hash.ToLowerInvariant()
        requirements = 'requirements.txt'
        requirementsSource = $requirementsSource
        requirementsSHA256 = (Get-FileHash -LiteralPath (Join-Path $run 'requirements.txt')).Hash.ToLowerInvariant()
        effort = $taskSettings.effort
        timerMinutes = $taskSettings.timer
        git = $taskSettings.git
        chromium = $taskSettings.chromium
        apt = @($taskSettings.apt)
        memory = $taskSettings.memory
        cpus = $taskSettings.cpus
        shm = $taskSettings.shm
        continuedFrom = if ($continueSource) { Split-Path -Leaf $continueSource } else { $null }
        continuedTaskSource = $continuedTaskSource
        starterFiles = $counts.starterFiles
        dataFiles = $counts.dataFiles
        dataBytes = $counts.dataBytes
        createdAt = [DateTimeOffset]::UtcNow.ToString('o')
        startedAt = $null
        deadlineUnix = $null
        model = $null
        image = $null
        status = 'prepared'
        exitCode = $null
        finishedAt = $null
    }
    Save-RunMetadata (Join-Path $run 'run.json') $metadata
}
function Start-PreparedRun([string]$run) {
    Prepare-Run $run
    try { Start-ProjectStack | Out-Host }
    catch {
        $metadataPath = Join-Path $run 'run.json'
        $metadata = Get-Content -LiteralPath $metadataPath -Raw | ConvertFrom-Json
        $metadata.status = 'build_failed'
        $metadata.finishedAt = [DateTimeOffset]::UtcNow.ToString('o')
        Save-RunMetadata $metadataPath $metadata
        throw
    }
}
function Save-ProjectLogs([string]$dest, [string]$expectedAgentId) {
    if (!$dest) {
        $dest = 'logs-' + (Get-Date -Format yyyyMMdd-HHmmss-fff)
        New-Item -ItemType Directory -Path $dest | Out-Null
    }
    Assert-RealDirectory $dest
    $dest = (Get-Item -LiteralPath $dest -Force).FullName   # -Force: dot-folders are hidden on macOS/Linux
    $report = Join-Path $dest 'responses.html'
    $temporary = Join-Path $dest ('.responses-' + [guid]::NewGuid().ToString('N') + '.tmp')
    $reportLock = [Threading.Mutex]::new($false, "Local\$project-report")
    $reportLockTaken = $false
    try {
        try { $reportLockTaken = $reportLock.WaitOne() }
        catch [Threading.AbandonedMutexException] { $reportLockTaken = $true }
        $agent = Get-ProjectAgent
        if (!$agent -or ($expectedAgentId -and $agent.Id -ne $expectedAgentId)) {
            throw 'The agent container changed before report generation.'
        }
        $responsesVolume = "${project}_responses"
        $claudeVolume = "${project}_claude-home"
        & docker volume inspect $responsesVolume $claudeVolume | Out-Null
        if ($LASTEXITCODE) { throw 'Log volumes are unavailable.' }

        # Use the agent image's system Python in an isolated helper container.
        # The helper reads the existing volumes and writes HTML to stdout.
        $containerRun = '/report/' + (Split-Path -Leaf $dest)
        $scriptPath = Join-Path $projectRoot 'responses_html.py'
        $dockerArgs = @(
            'run','--rm','--network','none','--read-only','--cap-drop','ALL',
            '--security-opt','no-new-privileges:true','--user','1000:1000','--workdir','/',
            '--mount',"type=volume,source=$responsesVolume,target=$containerRun/responses,readonly,volume-nocopy",
            '--mount',"type=volume,source=$claudeVolume,target=$containerRun/home,readonly,volume-nocopy",
            '--mount',"type=bind,source=$scriptPath,target=/report-script.py,readonly"
        )
        $eventLog = Join-Path $dest 'events.jsonl'
        if (Test-Path -LiteralPath $eventLog -PathType Leaf) {
            $dockerArgs += @('--mount',"type=bind,source=$eventLog,target=$containerRun/events.jsonl,readonly")
        }
        $dockerArgs += @('--entrypoint','/usr/bin/python3',$agent.Image,'-I','-B','/report-script.py',
            $containerRun,'--claude-dir',"$containerRun/home/.claude",'-o','-')
        $oldEncoding = [Console]::OutputEncoding
        $writer = [IO.StreamWriter]::new($temporary,$false,$utf8)
        try {
            [Console]::OutputEncoding = $utf8
            & docker @dockerArgs | ForEach-Object { $writer.WriteLine($_) }
            if ($LASTEXITCODE) { throw "HTML report generation failed ($LASTEXITCODE)" }
        } finally {
            [Console]::OutputEncoding = $oldEncoding
            $writer.Dispose()
        }
        if ((Get-Item -LiteralPath $temporary -Force).Length -eq 0) { throw 'HTML report generation produced no output.' }
        if (Test-Path -LiteralPath $report -PathType Leaf) {
            [IO.File]::Replace($temporary,$report,[NullString]::Value)
        } else {
            [IO.File]::Move($temporary,$report)
        }
        Write-Host "Report: $report"
    } finally {
        if (Test-Path -LiteralPath $temporary -PathType Leaf) { Remove-Item -LiteralPath $temporary -Force }
        if ($reportLockTaken) { $reportLock.ReleaseMutex() }
        $reportLock.Dispose()
    }
}
function Remove-ProjectStack($agent) {
    $reportLock = [Threading.Mutex]::new($false, "Local\$project-report")
    $reportLockTaken = $false
    try {
        try { $reportLockTaken = $reportLock.WaitOne() }
        catch [Threading.AbandonedMutexException] { $reportLockTaken = $true }
        if ($agent) {
            Assert-IdleAgent $agent
            $dest = Select-Run $agent.RunName
            Save-ProjectLogs $dest $agent.Id
        }
        Invoke-ProjectCompose down -v
    } finally {
        if ($reportLockTaken) { $reportLock.ReleaseMutex() }
        $reportLock.Dispose()
    }
}
function Initialize-Run([switch]$NewSession) {
    $agent = Get-ProjectAgent
    if ($agent) {
        Assert-IdleAgent $agent
        $run = Select-Run $agent.RunName
        if ($run) {
            $metadataPath = Join-Path $run 'run.json'
            $prepared = !(Test-Path -LiteralPath $metadataPath) -or ((Get-Content -LiteralPath $metadataPath -Raw | ConvertFrom-Json).status -eq 'prepared')
            if ($prepared) {
                Start-PreparedRun $run
                return $run
            }
            if (!$NewSession) {
                # up on a run whose session has started keeps that run's settings (restored by Select-Run).
                if ($gitGiven -and $env:SANDBOX_GIT -ne $(if ($Git) { '1' } else { '0' })) {
                    throw "$(Split-Path -Leaf $run) was created $(if ($Git) { 'without' } else { 'with' }) git. Use start for a new run with a different git setting."
                }
                if ($continueGiven) { throw "-Continue applies only when a new run is created; $(Split-Path -Leaf $run) already exists. Use start." }
                Start-ProjectStack | Out-Host
                return $run
            }
        }
        $null = Resolve-ContinueRun ''   # fail on a bad "continue" before the current stack is removed
        Remove-ProjectStack $agent | Out-Host
    } elseif (Invoke-ProjectCompose ps -aq) {
        Invoke-ProjectCompose down -v | Out-Host
    }
    $null = Resolve-ContinueRun ''   # and before a new run folder is created
    $run = New-Run
    Start-PreparedRun $run
    return $run
}
function Save-RunMetadata([string]$path, $metadata) {
    [IO.File]::WriteAllText($path, ($metadata | ConvertTo-Json -Depth 5), $utf8)
}
function Remove-BuildInputs([string]$directory) {
    foreach ($file in 'Dockerfile','compose.yaml','compose.tailscale.yaml','.dockerignore','run.env','agent.cjs','relay.cjs','agents.json','timer.py','TASK.md','requirements.txt','task.json') {
        $path = Join-Path $directory $file
        if (Test-Path -LiteralPath $path -PathType Leaf) { Remove-Item -LiteralPath $path -Force }
    }
}
$sandboxVariables = 'SANDBOX_WORK_DIR','SANDBOX_RUN_NAME','SANDBOX_RUN_CONTEXT','SANDBOX_GIT','SANDBOX_CHROMIUM','SANDBOX_APT','SANDBOX_MEMORY','SANDBOX_CPUS','SANDBOX_SHM'
$previousEnvironment = @{}
foreach ($name in $sandboxVariables) { $previousEnvironment[$name] = [Environment]::GetEnvironmentVariable($name) }
# Actions without a task (stop, logs, app, reset, validate) use the compose defaults; Select-Run restores a run's own settings.
Set-SandboxEnvironment $(if ($taskSettings) { $taskSettings } else { [pscustomobject]@{ git = [bool]$Git } })
$env:SANDBOX_WORK_DIR = './work'
$env:SANDBOX_RUN_NAME = 'legacy'
$env:SANDBOX_RUN_CONTEXT = '.'
$lockTaken = $false
$launchLock = $null
try {
    if ($Action -eq 'validate') { Invoke-ProjectCompose config --quiet; return }
    if ($Action -eq 'build') {
        if (!(Test-Path -LiteralPath $runsRoot)) { New-Item -ItemType Directory -Path $runsRoot | Out-Null }
        Assert-RealDirectory $runsRoot
        $buildName = '.build-' + [guid]::NewGuid().ToString('N')
        $buildDirectory = Join-Path $runsRoot $buildName
        New-Item -ItemType Directory -Path $buildDirectory | Out-Null
        try {
            Copy-BuildInputs $buildDirectory
            $env:SANDBOX_RUN_CONTEXT = "./runs/$buildName"
            Invoke-ProjectCompose build sbx-agent
        } finally {
            Remove-BuildInputs $buildDirectory
            Remove-Item -LiteralPath $buildDirectory -Force   # dot-folders count as hidden on macOS/Linux
        }
        return
    }
    if ($Action -in 'up','start','reset','check') {
        $launchLock = [Threading.Mutex]::new($false, 'Local\agent-sandbox-launch')
        try { $lockTaken = $launchLock.WaitOne(0) } catch [Threading.AbandonedMutexException] { $lockTaken = $true }
        if (!$lockTaken) { throw 'Another launch or reset is in progress.' }
    }
    switch ($Action) {
        'up' {
            $run = Initialize-Run
            Write-Host "Run directory: $run"
            Write-Host "App (when running): $appUrl"
        }
        'start' {
            $run = Initialize-Run -NewSession
            Write-Host "Run directory: $run"
            Write-Host "App (when running): $appUrl"
            $metadataPath = Join-Path $run 'run.json'
            $metadata = Get-Content -LiteralPath $metadataPath -Raw | ConvertFrom-Json
            # start always runs a freshly prepared run, so run.json holds the settings resolved from task.json and the flags.
            $timerMinutes = $metadata.timerMinutes
            $effortLevel = $metadata.effort
            if ($timerMinutes) {
                & docker compose -p $project @composeFiles exec -T sbx-agent test -r /opt/timer.py
                if ($LASTEXITCODE) { throw 'Timer is unavailable in the running agent. Run up after the current session finishes.' }
            }
            $inputHashes = Invoke-ProjectCompose exec -T sbx-agent sha256sum /TASK.md /opt/requirements.txt /opt/task.json
            if ($inputHashes[0] -notlike "$($metadata.taskSHA256) *" -or $inputHashes[1] -notlike "$($metadata.requirementsSHA256) *" -or $inputHashes[2] -notlike "$($metadata.taskConfigSHA256) *") {
                throw 'Built task, requirements or task.json differ from the run snapshot'
            }
            Invoke-ProjectCompose cp 'sbx-agent:/opt/installed.txt' (Join-Path $run 'installed.txt')
            & docker compose -p $project @composeFiles exec -T sbx-agent sh -c 'command -v git' | Out-Null
            if ([bool]$metadata.git -ne ($LASTEXITCODE -eq 0)) { throw "git in the agent image does not match the run setting (git: $($metadata.git))" }
            if ($metadata.git) {
                Invoke-ProjectCompose exec -T sbx-agent git -C /work init -q | Out-Host
                # Task data stays out of the agent's commits too (this repository ignores runs/*/work/data/).
                Invoke-ProjectCompose exec -T sbx-agent sh -c 'if [ -d /work/data ]; then grep -qx /data/ /work/.git/info/exclude 2>/dev/null || echo /data/ >> /work/.git/info/exclude; fi'
            }
            $agent = Get-ProjectAgent
            $startedAt = [DateTimeOffset]::UtcNow
            $metadata.startedAt = $startedAt.ToString('o')
            $metadata.model = $agent.Model
            $metadata.image = $agent.Image
            $metadata.status = 'running'
            if ($metadata.timerMinutes) { $metadata.deadlineUnix = $startedAt.ToUnixTimeSeconds() + ([long]$timerMinutes * 60) }
            Save-RunMetadata $metadataPath $metadata
            $log = [IO.StreamWriter]::new((Join-Path $run 'events.jsonl'),$false,$utf8)
            $log.AutoFlush = $true
            $oldEncoding = [Console]::OutputEncoding
            $timedOut = $false
            try {
                [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
                $prompt = "Read $taskPath. Coordinate the worker subagents through all stages. Work in /work."
                if ($metadata.git) {
                    $prompt += ' /work is a git repository and git is available to workers (local only: there is no remote and no network). Have workers commit their changes with descriptive messages after each completed stage, and make a final commit before the report. Keep generated dependencies and caches out of commits with a .gitignore.'
                }
                $command = @('claude')
                if ($timerMinutes) {
                    $deadline = $metadata.deadlineUnix
                    $remainingCommand = 'echo $(( {0} - $(date +%s) ))' -f $deadline
                    $prompt += " You have $timerMinutes minutes of wall-clock time for the entire task, including design, implementation, testing and the final report. Your session and its subprocesses will be forcibly terminated at the deadline, Unix timestamp $deadline. To check remaining time in seconds, ask a worker to run this Bash command: ``$remainingCommand``. A zero or negative result means the time budget has expired. Pass the same deadline and command to all workers. Check the remaining time before each stage and during long work. Budget time for verification and complete the final report before the deadline, honestly documenting any unfinished work."
                    $command = @('python','/opt/timer.py',[string]$deadline,'claude')
                }
                $command += @('-p','--effort',$effortLevel,'--agents','/opt/agents.json','--agent','coordinator','--dangerously-skip-permissions','--verbose','--output-format','stream-json',$prompt)
                & docker compose -p $project @composeFiles exec -T -e "ANTHROPIC_CUSTOM_HEADERS=X-Model-Effort: $effortLevel" sbx-agent @command | ForEach-Object {
                    $line = $_
                    $event = $null
                    if ($line.Contains('"thinking_tokens"')) {
                        try { $event = ConvertFrom-Json -InputObject $line -ErrorAction Stop } catch { $event = $null }
                    }
                    if ($event.type -ne 'system' -or $event.subtype -ne 'thinking_tokens') {
                        $log.WriteLine($line)
                    }
                    Write-Output $line
                }
                $metadata.exitCode = $LASTEXITCODE
                if ($timerMinutes -and $LASTEXITCODE -eq 124) {
                    $timedOut = $true
                    $metadata.status = 'timed_out'
                } elseif ($LASTEXITCODE) {
                    $metadata.status = 'failed'
                    throw "Compose failed ($LASTEXITCODE)"
                } else {
                    $metadata.status = 'completed'
                }
            } finally {
                [Console]::OutputEncoding = $oldEncoding
                $log.Dispose()
                if ($metadata.status -eq 'running') { $metadata.status = 'interrupted' }
                $metadata.finishedAt = [DateTimeOffset]::UtcNow.ToString('o')
                Save-RunMetadata $metadataPath $metadata
                Save-ProjectLogs $run $agent.Id
            }
            if ($timedOut) {
                Write-Warning "Timer expired after $timerMinutes minutes. Agent terminated. Logs saved in $run."
                exit 124
            }
        }
        'app' {
            $agent = Get-ProjectAgent
            if (!$agent) { throw 'No agent container. Run up first.' }
            $null = Select-Run $agent.RunName
            Invoke-ProjectCompose exec sbx-agent bash start.sh
        }
        'stop' { Invoke-ProjectCompose stop }
        'logs' {
            $agent = Get-ProjectAgent
            if (!$agent) { throw 'No agent container.' }
            $dest = Select-Run $agent.RunName
            Save-ProjectLogs $dest $agent.Id
        }
        'reset' {
            Remove-ProjectStack (Get-ProjectAgent)
        }
        'check' {
            if (Invoke-ProjectCompose ps -aq) { throw 'Existing smoke project found' }
            # The main stack must be fully down: it owns the app port and, with Tailscale, the same node state.
            if (& docker compose -p agent-sandbox @composeFiles ps -q) { throw 'Stop the main environment before check (stop or reset)' }
            if ($LASTEXITCODE) { throw 'Docker unavailable' }
            if (!(Test-Path -LiteralPath $runsRoot)) { New-Item -ItemType Directory -Path $runsRoot | Out-Null }
            Assert-RealDirectory $runsRoot
            $smokeRoot = Join-Path $runsRoot 'smoke'
            if (!(Test-Path -LiteralPath $smokeRoot)) { New-Item -ItemType Directory -Path $smokeRoot | Out-Null }
            Assert-RealDirectory $smokeRoot
            $smokeWork = Join-Path $smokeRoot 'work'
            if (!(Test-Path -LiteralPath $smokeWork)) { New-Item -ItemType Directory -Path $smokeWork | Out-Null }
            Assert-RealDirectory $smokeWork
            if (Get-ChildItem -LiteralPath $smokeWork -Force) { throw 'Check requires empty smoke work directory' }
            $env:SANDBOX_RUN_NAME = 'smoke'
            $env:SANDBOX_WORK_DIR = './runs/smoke/work'
            $env:SANDBOX_RUN_CONTEXT = './runs/smoke'
            try {
                Copy-BuildInputs $smokeRoot
                Start-ProjectStack
                Invoke-ProjectCompose exec -T sbx-agent claude --version
                Invoke-ProjectCompose exec -T sbx-agent python3 --version
                Invoke-ProjectCompose exec -T sbx-agent node --version
                Invoke-ProjectCompose exec -T sbx-agent mkdir -p /tmp/site
                'require("fs").writeFileSync("/tmp/site/index.html","SANDBOX-SMOKE")' | docker compose -p $project @composeFiles exec -T sbx-agent node -
                if ($LASTEXITCODE) { throw 'Page setup failed' }
                Invoke-ProjectCompose exec -T -d sbx-agent python3 -m http.server 3000 --directory /tmp/site
                $checkTargets = @((Get-Setting 'CHECK_BLOCKED_TARGETS') -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
                $checkTargets += '{0}:{1}' -f (Get-Setting 'MODEL_HOST'),(Get-Setting 'MODEL_PORT')
                if ($modelRoute -eq 'tailscale') { $checkTargets += 'sbx-ts-egress:1055' }
                Get-Content -Raw check.cjs | docker compose -p $project @composeFiles exec -T -e "CHECK_BLOCKED_TARGETS=$($checkTargets -join ',')" -e "CHECK_CHROMIUM=$env:SANDBOX_CHROMIUM" sbx-agent node -
                if ($LASTEXITCODE) { throw 'Container checks failed' }
                $curl = if ($onWindows) { 'curl.exe' } else { 'curl' }
                $page = & $curl -fsS --noproxy '*' --max-time 10 $appUrl
                if ($LASTEXITCODE -or $page -ne 'SANDBOX-SMOKE') { throw 'Host localhost failed' }
                Write-Output "Host OK: $appUrl"
                $events = Invoke-ProjectCompose exec -T -e "ANTHROPIC_CUSTOM_HEADERS=X-Model-Effort: $($taskSettings.effort)" sbx-agent claude -p --effort $taskSettings.effort --agents /opt/agents.json --agent coordinator --dangerously-skip-permissions --verbose --output-format stream-json --max-turns 12 'Delegate to a worker using the Agent tool. Ask it to write only OK to /work/probe.txt using Write. Then reply DONE.'
                $calls = foreach ($line in $events) {
                    $event = $line | ConvertFrom-Json
                    if ($event.type -eq 'assistant') {
                        foreach ($part in $event.message.content) {
                            if ($part.type -eq 'tool_use') { $part.name }
                        }
                    }
                    if ($event.type -eq 'result') { Write-Host $event.result }
                }
                Write-Host "Tools: $calls"
                Invoke-ProjectCompose exec -T sbx-model-relay sh -c 'ls /home/node | cut -d- -f2-2 | sort | uniq -c; find /home/node -name "*.thinking.txt" | wc -l'
                if ($calls -notcontains 'Agent') { throw 'No Agent call detected' }
                if ((Get-Content -Raw (Join-Path $smokeWork 'probe.txt')).Trim() -ne 'OK') { throw 'Write failed' }
                if ($taskSettings.chromium -and (Get-Item (Join-Path $smokeWork 'probe.png')).Length -lt 100) { throw 'Screenshot missing' }
                Get-Item (Join-Path $smokeWork 'probe.*') | Select-Object Name,Length,@{Name='Owner';Expression={Get-FileOwner $_.FullName}}
                Save-ProjectLogs $smokeRoot
                $smokeReport = Get-Content -LiteralPath (Join-Path $smokeRoot 'responses.html') -Raw -Encoding UTF8
                if (!$smokeReport.Contains('"name":"Agent"')) { throw 'Agent call missing from HTML report' }
            } finally {
                Invoke-ProjectCompose down -v
                $smokeReportPath = Join-Path $smokeRoot 'responses.html'
                if (Test-Path -LiteralPath $smokeReportPath -PathType Leaf) { Remove-Item -LiteralPath $smokeReportPath -Force }
                foreach ($file in 'probe.png','probe.txt') {
                    $path = Join-Path $smokeWork $file
                    if (Test-Path -LiteralPath $path -PathType Leaf) { Remove-Item -LiteralPath $path }
                }
                if (Get-ChildItem -LiteralPath $smokeWork -Force) { throw 'Unexpected files left in smoke work' }
                Remove-Item -LiteralPath $smokeWork
                Remove-BuildInputs $smokeRoot
                Remove-Item -LiteralPath $smokeRoot -Force   # dot-folders count as hidden on macOS/Linux
            }
        }
    }
} finally {
    if ($lockTaken) { $launchLock.ReleaseMutex() }
    if ($launchLock) { $launchLock.Dispose() }
    foreach ($name in $sandboxVariables) { [Environment]::SetEnvironmentVariable($name, $previousEnvironment[$name]) }
}
