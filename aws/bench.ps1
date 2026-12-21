<#
.SYNOPSIS
  Runs the benchmark matrix on throwaway AWS EC2 instances, downloads the results and deletes everything.

.DESCRIPTION
  Each "pair" is two instances in one subnet and cluster placement group:
    sut   the app under test (one variant at a time, Docker)
    load  Postgres + stub + k6 (load/run.sh runs here, in two-host mode)
  Several pairs split the repetitions between them (pair 1 runs reps 1, 3, 5, ...), so the same matrix
  finishes in about 1/Pairs of the time for the same cost.

  Actions
    run      (default) start, wait until the matrix is done, fetch the results, delete everything
    start    create and set up the instances, launch the matrix, then return; the run continues on AWS
    status   progress of a started run
    fetch    download results (restarting a stopped load host if needed), then delete everything
    cleanup  terminate and delete every resource tagged Project=vt-bench in the region; safe to repeat
    plan     print the matrix and the time and cost estimate, create nothing

  Safety nets, so nothing keeps billing:
    - any error while creating or setting up the instances deletes everything before the script exits;
    - every instance has a shutdown timer (1.3 x the estimated duration + 1 h); the app host terminates
      itself, the load host stops (its disk keeps the results; a stopped instance costs only its disk);
    - when the matrix ends the app host terminates itself at once, and the load host stops after
      -GraceMinutes unless this script has already fetched the results and terminated it.

.EXAMPLE
  .\aws\bench.ps1 -Action plan -Preset paper -Pairs 2
.EXAMPLE
  .\aws\bench.ps1 -Preset pilot
.EXAMPLE
  .\aws\bench.ps1 -Preset paper -Pairs 2 -Matrix @{ RATES = '500 1000 2000 3000' }
#>
[CmdletBinding()]
param(
  [ValidateSet('run', 'start', 'status', 'fetch', 'cleanup', 'plan')]
  [string]$Action = 'run',
  [ValidateSet('pilot', 'calibrate', 'paper', 'full')]
  [string]$Preset = 'pilot',
  # Overrides on top of the preset, e.g. @{ JDKS = '25'; REPS = 3 }. Keys are load/run.sh variables.
  [hashtable]$Matrix = @{},
  [ValidateRange(1, 10)]
  [int]$Pairs = 1,
  [string]$Region,
  [string]$InstanceType = 'c7i.xlarge',      # app host
  [string]$LoadInstanceType,                 # Postgres + stub + k6 host; default c7i.xlarge for pilot, else c7i.2xlarge
  [double]$PricePerHour = 0.21,              # USD per hour of a c7i.xlarge, for the estimate only (~0.18 us-east-1, ~0.21 eu-central-1)
  [int]$GraceMinutes = 60,
  [int]$PollMinutes = 5,
  [switch]$Yes                               # do not ask for confirmation before creating instances
)

$ErrorActionPreference = 'Stop'
$env:AWS_PAGER = ''

# k6 needs several cores to offer W2's 10,000+ req/s, so the full ladders use an 8-vCPU load host.
if (-not $LoadInstanceType) { $LoadInstanceType = if ($Preset -eq 'pilot') { 'c7i.xlarge' } else { 'c7i.2xlarge' } }

$Repo = Split-Path -Parent $PSScriptRoot
$StateDir = Join-Path $Repo '.aws-bench'
$StateFile = Join-Path $StateDir 'state.json'
$KeyFile = Join-Path $StateDir 'key.pem'
$KnownHosts = Join-Path $StateDir 'known_hosts'
$Tag = 'vt-bench'
$User = 'ubuntu'
$OnWindows = ($PSVersionTable.PSEdition -eq 'Desktop') -or ((Get-Variable IsWindows -ErrorAction SilentlyContinue) -and $IsWindows)

# --- Matrix ------------------------------------------------------------------------------------------
# Rate ladders per workload and CPU limit (load/run.sh RATES_<W>_CPU<C>), set from the calibrate run
# (eu-central-1, JDK 25, 60 s warm-up). Where each variant started to drop requests:
#   W1, 1 CPU:   platform 600-900, WebFlux 900-1200, virtual above 1500 (p99 rising)
#   W1, 2 CPUs:  none up to 3000 (p99 rising at 3000; the app used ~1.5 cores, so the knee is near 4000)
#   W2, 1 CPU:   platform and WebFlux 1500-3000, virtual 3000-4500
#   W2, 2 CPUs:  platform 5000-7500, virtual and WebFlux 7500-10000
# k6 peaked at 1.84 of its 5 vCPUs; the stub and Postgres stayed at or below 0.56 of a core.
$Ladders = [ordered]@{
  RATES_W1_CPU1 = '300 600 900 1200 1500'
  RATES_W1_CPU2 = '1200 2400 3600 4800 6000'
  RATES_W2_CPU1 = '1000 2000 3000 4000 5000'
  RATES_W2_CPU2 = '2500 5000 7500 10000 12500'
  RATES_W3_CPU1 = '500 1000 1500 2000 2500'
  RATES_W3_CPU2 = '1000 2000 3000 4000 5000'
}
$Variants = 'mvc-platform mvc-virtual webflux'
$Presets = @{
  # ~40 min of runs: does everything work end to end?
  pilot     = [ordered]@{ WORKLOADS = 'w1 w2'; VARIANTS = $Variants; JDKS = '25'; CPUS = '2'
                          RATES = '500 1000 2000'; REPS = 1; WARMUP = 30; DURATION = 60; COOLDOWN = 5 }
  # ~2.6 h: one repetition of the paper's ladders on JDK 25, to confirm each ladder brackets its knee.
  calibrate = [ordered]@{ WORKLOADS = 'w1 w2'; VARIANTS = $Variants; JDKS = '25'; CPUS = '1 2'
                          REPS = 1; WARMUP = 60; DURATION = 60; COOLDOWN = 10 }
  # The paper's matrix: mixed I/O (W1) and DB-bound (W2), JDK 21/25/27, 1 and 2 CPUs, 5 rates each, 5 repetitions.
  # 60 s measured windows hold 18,000+ requests at the lowest rate, enough for a stable p99 per run.
  paper     = [ordered]@{ WORKLOADS = 'w1 w2'; VARIANTS = $Variants; JDKS = '21 25 27'; CPUS = '1 2'
                          REPS = 5; WARMUP = 60; DURATION = 60; COOLDOWN = 10 }
  # paper + the mixed-traffic workload W3.
  full      = [ordered]@{ WORKLOADS = 'w1 w2 w3'; VARIANTS = $Variants; JDKS = '21 25 27'; CPUS = '1 2'
                          REPS = 5; WARMUP = 60; DURATION = 60; COOLDOWN = 10 }
}
foreach ($p in 'calibrate', 'paper', 'full') { foreach ($k in $Ladders.Keys) { $Presets[$p][$k] = $Ladders[$k] } }
$AllowedVars = 'WORKLOADS', 'VARIANTS', 'JDKS', 'CPUS', 'RATES', 'REPS', 'WARMUP', 'DURATION', 'COOLDOWN',
               'SHUFFLE', 'K6_RAW', 'STUB_DELAY_MS', 'APP_MEM', 'JVM_HEAP', 'DB_MEM'

function Get-MatrixVars {
  $m = [ordered]@{}
  foreach ($k in $Presets[$Preset].Keys) { $m[$k] = [string]$Presets[$Preset][$k] }
  foreach ($k in $Matrix.Keys) {
    if ($AllowedVars -notcontains $k -and $k -notmatch '^RATES_W\d+(_CPU\d+)?$') { throw "Unknown matrix variable '$k'. Allowed: $($AllowedVars -join ', ')" }
    if ([string]$Matrix[$k] -notmatch '^[A-Za-z0-9 ._-]+$') { throw "Bad value for ${k}: '$($Matrix[$k])'" }
    $m[$k] = [string]$Matrix[$k]
  }
  $m
}

function Get-Words([string]$s) { @($s -split '\s+' | Where-Object { $_ }) }

function Get-RepsForPair($m, [int]$pair) {
  @(1..[int]$m.REPS | Where-Object { ($_ - 1) % $Pairs -eq ($pair - 1) })
}

# Same lookup as load/run.sh: RATES_<W>_CPU<C>, then RATES_<W>, then RATES.
function Get-Rates($m, [string]$w, [string]$c) {
  foreach ($k in "RATES_$($w.ToUpper())_CPU$c", "RATES_$($w.ToUpper())", 'RATES') {
    if ($m.Contains($k) -and $m[$k]) { return $m[$k] }
  }
  '500 1000 2000'
}

# Price relative to an xlarge (4 vCPUs) of the same family.
function Get-SizeFactor([string]$type) {
  $size = $type.Split('.')[1]
  if ($size -eq 'large') { 0.5 } elseif ($size -eq 'xlarge') { 1 } elseif ($size -match '^(\d+)xlarge$') { [int]$Matches[1] } else { 1 }
}

function Get-Estimate($m) {
  $configs = 0
  foreach ($w in Get-Words $m.WORKLOADS) { foreach ($c in Get-Words $m.CPUS) { $configs += (Get-Words (Get-Rates $m $w $c)).Count } }
  $configs *= (Get-Words $m.VARIANTS).Count * (Get-Words $m.JDKS).Count
  $perRun = [int]$m.WARMUP + [int]$m.DURATION + [int]$m.COOLDOWN + 25   # same formula as load/run.sh
  $setupH = 0.15 + 0.08 * (Get-Words $m.JDKS).Count                    # boot, Docker, image builds
  $pairHours = @(foreach ($p in 1..$Pairs) { $setupH + $configs * (Get-RepsForPair $m $p).Count * $perRun / 3600 })
  $pairPrice = $PricePerHour * ((Get-SizeFactor $InstanceType) + (Get-SizeFactor $LoadInstanceType))
  $pairHoursSum = ($pairHours | Measure-Object -Sum).Sum
  [pscustomobject]@{
    Configs   = $configs
    Runs      = $configs * [int]$m.REPS
    WallHours = ($pairHours | Measure-Object -Maximum).Maximum
    Cost      = $pairHoursSum * ($pairPrice + 2 * 30 * 0.08 / 730) + 0.5  # + 30 GB gp3 disk each, + ~5 GB download
    VCpus     = $Pairs * 4 * ((Get-SizeFactor $InstanceType) + (Get-SizeFactor $LoadInstanceType))
  }
}

function Write-MatrixEnv($m, [int]$pair, [string]$path) {
  $lines = @(foreach ($k in $m.Keys) { "export $k='$($m[$k])'" })
  $lines += "export REP_LIST='$((Get-RepsForPair $m $pair) -join ' ')'"
  $lines += "export GRACE_MIN=$GraceMinutes"
  # LF line endings and no BOM: this file is sourced by bash.
  [IO.File]::WriteAllText($path, (($lines -join "`n") + "`n"), (New-Object Text.UTF8Encoding $false))
}

# --- Small helpers -----------------------------------------------------------------------------------
function Say([string]$msg) { Write-Host "$(Get-Date -Format HH:mm:ss) $msg" }

# Runs a native command; throws on a non-zero exit code. Stderr goes to the console untouched
# (redirecting it would turn warnings into errors in Windows PowerShell 5.1).
function Invoke-Native([string]$exe, [string[]]$argv, [switch]$AllowFail) {
  $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
  $app = Get-Command -Name $exe -CommandType Application | Select-Object -First 1
  try { $out = & $app @argv } finally { $ErrorActionPreference = $prev }
  if ($LASTEXITCODE -ne 0 -and -not $AllowFail) { throw "$exe failed (exit $LASTEXITCODE): $exe $($argv -join ' ')" }
  $out
}

function Invoke-Aws([string[]]$argv, [switch]$AllowFail) {
  $out = Invoke-Native 'aws' (@('--region', $script:Region, '--output', 'json') + $argv) -AllowFail:$AllowFail
  $text = ($out | Out-String).Trim()
  if ($text) { $text | ConvertFrom-Json } else { $null }
}

function SshArgs([string]$ip) {
  @('-i', $KeyFile, '-o', 'StrictHostKeyChecking=accept-new', '-o', "UserKnownHostsFile=$KnownHosts",
    '-o', 'LogLevel=ERROR', '-o', 'ServerAliveInterval=30', '-o', 'ConnectTimeout=15', '-o', 'BatchMode=yes', "$User@$ip")
}
# Some ISPs rotate a home connection's public IP every few minutes. SSH is only open to the IPs this script
# has added to the security group, so before retrying a failed SSH/SCP, add the current one.
$script:SgId = $null
function Grant-MyIp {
  if (-not $script:SgId) { return }
  try { $ip = Get-MyIp } catch { return }
  $sg = (Invoke-Aws @('ec2', 'describe-security-groups', '--group-ids', $script:SgId) -AllowFail)
  if (-not $sg) { return }
  $cidrs = @($sg.SecurityGroups[0].IpPermissions | ForEach-Object { $_.IpRanges } | ForEach-Object { $_.CidrIp })
  if ($cidrs -notcontains "$ip/32") {
    Say "  allowing SSH from your current IP $ip"
    Invoke-Aws @('ec2', 'authorize-security-group-ingress', '--group-id', $script:SgId, '--protocol', 'tcp',
                 '--port', '22', '--cidr', "$ip/32") -AllowFail | Out-Null
  }
}
function Invoke-Retry([scriptblock]$action, [string]$what) {
  for ($i = 1; ; $i++) {
    try { return & $action } catch {
      if ($i -ge 4 -or "$_" -notmatch 'exit 255') { throw }  # 255 = ssh/scp could not connect
      Say "  $what failed (attempt $i), retrying: $_"
      Grant-MyIp
      Start-Sleep -Seconds (5 * $i)
    }
  }
}
function Invoke-Ssh([string]$ip, [string]$cmd, [switch]$AllowFail) {
  if ($AllowFail) { return Invoke-Native 'ssh' ((SshArgs $ip) + $cmd) -AllowFail }
  Invoke-Retry { Invoke-Native 'ssh' ((SshArgs $ip) + $cmd) } "ssh to $ip"
}
function ScpTo([string]$ip, [string]$local, [string]$remote) {
  Invoke-Retry { Invoke-Native 'scp' @('-q', '-i', $KeyFile, '-o', 'StrictHostKeyChecking=accept-new', '-o', "UserKnownHostsFile=$KnownHosts",
                         '-o', 'LogLevel=ERROR', $local, "${User}@${ip}:$remote") | Out-Null } "upload to $ip"
}
function ScpFrom([string]$ip, [string]$remote, [string]$local) {
  Invoke-Retry { Invoke-Native 'scp' @('-q', '-i', $KeyFile, '-o', 'StrictHostKeyChecking=accept-new', '-o', "UserKnownHostsFile=$KnownHosts",
                         '-o', 'LogLevel=ERROR', "${User}@${ip}:$remote", $local) | Out-Null } "download from $ip"
}

# Starts ssh in the background with output to a log file; returns the process.
function Start-Ssh([string]$ip, [string]$cmd, [string]$log) {
  $quoted = (SshArgs $ip) + $cmd | ForEach-Object { if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }
  $p = Start-Process -FilePath 'ssh' -ArgumentList ($quoted -join ' ') -NoNewWindow -PassThru `
         -RedirectStandardOutput $log -RedirectStandardError "$log.err"
  $null = $p.Handle  # makes ExitCode available after exit in Windows PowerShell
  $p
}

function Protect-KeyFile {
  if ($OnWindows) {
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    # Only you, with full control: OpenSSH accepts it, and the file can still be deleted afterwards.
    Invoke-Native 'icacls' @($KeyFile, '/inheritance:r', '/grant:r', "${me}:(F)") | Out-Null
  } else { chmod 600 $KeyFile }
}

# Deletes the local key, also one left read-only by an older version of this script.
function Remove-KeyFile {
  if (-not (Test-Path $KeyFile)) { return }
  if ($OnWindows) {
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    Invoke-Native 'icacls' @($KeyFile, '/grant:r', "${me}:(F)") -AllowFail | Out-Null
  }
  Remove-Item -Force $KeyFile
}

function Save-State($s) { $s | ConvertTo-Json -Depth 6 | Set-Content -Path $StateFile -Encoding ASCII }
function Get-State {
  if (-not (Test-Path $StateFile)) { throw "No run in progress ($StateFile not found). Use -Action start or run." }
  Get-Content $StateFile -Raw | ConvertFrom-Json
}

function Get-MyIp { (Invoke-RestMethod -Uri 'https://checkip.amazonaws.com' -TimeoutSec 15).ToString().Trim() }

function Get-Instance([string]$id) {
  (Invoke-Aws @('ec2', 'describe-instances', '--instance-ids', $id)).Reservations[0].Instances[0]
}

function Wait-Ssh([string]$ip) {
  for ($i = 0; $i -lt 40; $i++) {
    Invoke-Ssh $ip 'true' -AllowFail | Out-Null
    if ($LASTEXITCODE -eq 0) { return }
    if ($i % 3 -eq 2) { Grant-MyIp }
    Start-Sleep -Seconds 10
  }
  throw "SSH to $ip did not come up within ~7 minutes"
}

# --- Cleanup: everything tagged Project=vt-bench in the region ------------------------------------
function Invoke-Cleanup {
  Say "Cleaning up all '$Tag' resources in $script:Region ..."
  $left = @()
  $res = Invoke-Aws @('ec2', 'describe-instances', '--filters', "Name=tag:Project,Values=$Tag",
               'Name=instance-state-name,Values=pending,running,stopping,stopped,shutting-down')
  $ids = @($res.Reservations | ForEach-Object { $_.Instances } | ForEach-Object { $_.InstanceId })
  if ($ids.Count) {
    Say "  terminating $($ids -join ', ')"
    Invoke-Aws (@('ec2', 'terminate-instances', '--instance-ids') + $ids) | Out-Null
    Invoke-Native 'aws' (@('--region', $script:Region, 'ec2', 'wait', 'instance-terminated', '--instance-ids') + $ids) | Out-Null
  }
  $sgs = Invoke-Aws @('ec2', 'describe-security-groups', '--filters', "Name=tag:Project,Values=$Tag")
  foreach ($g in @($sgs.SecurityGroups | Where-Object { $_ })) {
    Say "  deleting security group $($g.GroupId)"
    for ($i = 0; $i -lt 12; $i++) {  # network interfaces can take a minute to detach after termination
      Invoke-Aws @('ec2', 'delete-security-group', '--group-id', $g.GroupId) -AllowFail | Out-Null
      if ($LASTEXITCODE -eq 0) { break }
      Start-Sleep -Seconds 10
    }
    if ($LASTEXITCODE -ne 0) { $left += "security group $($g.GroupId)" }
  }
  $pgs = Invoke-Aws @('ec2', 'describe-placement-groups', '--filters', "Name=tag:Project,Values=$Tag")
  foreach ($g in @($pgs.PlacementGroups | Where-Object { $_ })) {
    Say "  deleting placement group $($g.GroupName)"
    Invoke-Aws @('ec2', 'delete-placement-group', '--group-name', $g.GroupName) -AllowFail | Out-Null
    if ($LASTEXITCODE -ne 0) { $left += "placement group $($g.GroupName)" }
  }
  $keys = Invoke-Aws @('ec2', 'describe-key-pairs', '--filters', "Name=tag:Project,Values=$Tag")
  foreach ($k in @($keys.KeyPairs | Where-Object { $_ })) {
    Say "  deleting key pair $($k.KeyName)"
    Invoke-Aws @('ec2', 'delete-key-pair', '--key-pair-id', $k.KeyPairId) -AllowFail | Out-Null
    if ($LASTEXITCODE -ne 0) { $left += "key pair $($k.KeyName)" }
  }
  Remove-KeyFile
  Remove-Item -Force -ErrorAction SilentlyContinue $StateFile, $KnownHosts, (Join-Path $StateDir 'repo.tgz')
  if ($left.Count) {
    Write-Host "Cleanup could not delete: $($left -join ', '). Instances are gone; delete these in the EC2 console (they cost nothing)." -ForegroundColor Yellow
  } else {
    Say 'Cleanup done: no vt-bench instances, disks, security groups, placement groups or keys are left.'
  }
}

# --- Start -------------------------------------------------------------------------------------------
function New-Instance([string]$role, [int]$pair, [string]$type, $ctx) {
  $behavior = if ($role -eq 'sut') { 'terminate' } else { 'stop' }  # the load host's disk holds the results
  $name = "$Tag-$($ctx.RunId)-$role-$pair"
  $base = @('ec2', 'run-instances', '--image-id', $ctx.Ami, '--instance-type', $type, '--count', '1',
    '--key-name', $ctx.KeyName, '--security-group-ids', $ctx.SgId, '--subnet-id', $ctx.SubnetId,
    '--instance-initiated-shutdown-behavior', $behavior,
    '--user-data', "file://$($ctx.UserData)",
    '--block-device-mappings', "DeviceName=$($ctx.RootDevice),Ebs={VolumeSize=30,VolumeType=gp3,DeleteOnTermination=true}",
    '--tag-specifications',
    "ResourceType=instance,Tags=[{Key=Project,Value=$Tag},{Key=Name,Value=$name},{Key=Role,Value=$role}]",
    "ResourceType=volume,Tags=[{Key=Project,Value=$Tag}]")
  $withPg = $base + @('--placement', "GroupName=$($ctx.PlacementGroup)")
  $r = Invoke-Aws $withPg -AllowFail
  if (-not $r) {
    Say "  no capacity in the placement group, retrying without it"
    $r = Invoke-Aws $base
  }
  $r.Instances[0].InstanceId
}

function Invoke-Start {
  if (Test-Path $StateFile) { throw "A run is already recorded in $StateFile. Use -Action status / fetch, or -Action cleanup." }
  foreach ($exe in 'aws', 'ssh', 'scp', 'tar') {
    if (-not (Get-Command $exe -ErrorAction SilentlyContinue)) { throw "'$exe' not found on PATH" }
  }
  $m = Get-MatrixVars
  if ($Pairs -gt [int]$m.REPS) { throw "-Pairs ($Pairs) cannot exceed REPS ($($m.REPS)): pairs split the repetitions." }
  $est = Get-Estimate $m
  Show-Plan $m $est
  if (-not $Yes) {
    $answer = Read-Host "Create $(2 * $Pairs) x EC2 instances in $script:Region now? [y/N]"
    if ($answer -notmatch '^(y|yes)$') { Say 'Nothing created.'; return $false }
  }

  New-Item -ItemType Directory -Force -Path $StateDir | Out-Null
  $runId = Get-Date -Format 'yyyyMMdd-HHmmss'
  $state = [ordered]@{ RunId = $runId; Region = $script:Region; Pairs = @() ; Started = (Get-Date).ToString('s') }
  try {
    Say 'Creating key pair, security group and placement group ...'
    $keyName = "$Tag-$runId"
    $kp = Invoke-Aws @('ec2', 'create-key-pair', '--key-name', $keyName, '--key-type', 'ed25519',
                '--tag-specifications', "ResourceType=key-pair,Tags=[{Key=Project,Value=$Tag}]")
    Remove-KeyFile
    [IO.File]::WriteAllText($KeyFile, ($kp.KeyMaterial -replace "`r", '') + "`n", (New-Object Text.UTF8Encoding $false))
    Protect-KeyFile
    Remove-Item -Force -ErrorAction SilentlyContinue $KnownHosts

    $vpc = (Invoke-Aws @('ec2', 'describe-vpcs', '--filters', 'Name=is-default,Values=true')).Vpcs
    if (-not $vpc) { throw "No default VPC in $script:Region. Create one: aws ec2 create-default-vpc --region $script:Region" }
    $vpcId = $vpc[0].VpcId
    $sg = Invoke-Aws @('ec2', 'create-security-group', '--group-name', "$Tag-$runId", '--description', 'vt-bench temporary',
                '--vpc-id', $vpcId, '--tag-specifications', "ResourceType=security-group,Tags=[{Key=Project,Value=$Tag}]")
    $sgId = $sg.GroupId
    $script:SgId = $sgId
    $myIp = Get-MyIp
    Invoke-Aws @('ec2', 'authorize-security-group-ingress', '--group-id', $sgId, '--protocol', 'tcp', '--port', '22',
          '--cidr', "$myIp/32") | Out-Null
    Invoke-Aws @('ec2', 'authorize-security-group-ingress', '--group-id', $sgId,
          '--ip-permissions', "IpProtocol=-1,UserIdGroupPairs=[{GroupId=$sgId}]") | Out-Null

    $pgName = "$Tag-$runId"
    Invoke-Aws @('ec2', 'create-placement-group', '--group-name', $pgName, '--strategy', 'cluster',
          '--tag-specifications', "ResourceType=placement-group,Tags=[{Key=Project,Value=$Tag}]") | Out-Null

    # An AZ that offers both instance types, and the default subnet there.
    $azs = @((Invoke-Aws @('ec2', 'describe-instance-type-offerings', '--location-type', 'availability-zone',
                    '--filters', "Name=instance-type,Values=$InstanceType")).InstanceTypeOfferings | ForEach-Object { $_.Location })
    $azs2 = @((Invoke-Aws @('ec2', 'describe-instance-type-offerings', '--location-type', 'availability-zone',
                     '--filters', "Name=instance-type,Values=$LoadInstanceType")).InstanceTypeOfferings | ForEach-Object { $_.Location })
    $az = $azs | Where-Object { $azs2 -contains $_ } | Sort-Object | Select-Object -First 1
    if (-not $az) { throw "No availability zone in $script:Region offers $InstanceType and $LoadInstanceType" }
    $subnet = (Invoke-Aws @('ec2', 'describe-subnets', '--filters', "Name=vpc-id,Values=$vpcId", "Name=availability-zone,Values=$az",
                     'Name=default-for-az,Values=true')).Subnets
    if (-not $subnet) { throw "No default subnet in $az" }

    # Latest Canonical Ubuntu 24.04 LTS x86_64 image.
    $imgs = Invoke-Aws @('ec2', 'describe-images', '--owners', '099720109477', '--filters',
                  'Name=name,Values=ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*', 'Name=state,Values=available')
    $img = $imgs.Images | Sort-Object CreationDate -Descending | Select-Object -First 1
    if (-not $img) { throw 'Ubuntu 24.04 image not found' }

    # First-boot safety net: power off after 4 h unless the script sets the real timer later.
    $userData = Join-Path $StateDir 'user-data.sh'
    [IO.File]::WriteAllText($userData, "#!/bin/sh`nshutdown -h +240`n", (New-Object Text.UTF8Encoding $false))

    $ctx = [pscustomobject]@{ RunId = $runId; Ami = $img.ImageId; RootDevice = $img.RootDeviceName; KeyName = $keyName
                              SgId = $sgId; SubnetId = $subnet[0].SubnetId; PlacementGroup = $pgName; UserData = $userData }
    Say "Launching $(2 * $Pairs) instances in $az ($($img.Name)) ..."
    for ($p = 1; $p -le $Pairs; $p++) {
      $entry = [ordered]@{ Pair = $p; SutId = $null; LoadId = $null }
      $state.Pairs += $entry
      $entry.SutId = New-Instance 'sut' $p $InstanceType $ctx; Save-State $state
      $entry.LoadId = New-Instance 'load' $p $LoadInstanceType $ctx; Save-State $state
    }
    $all = @($state.Pairs | ForEach-Object { $_.SutId; $_.LoadId })
    Invoke-Native 'aws' (@('--region', $script:Region, 'ec2', 'wait', 'instance-running', '--instance-ids') + $all) | Out-Null
    foreach ($e in $state.Pairs) {
      $s = Get-Instance $e.SutId; $l = Get-Instance $e.LoadId
      $e.SutPublic = $s.PublicIpAddress; $e.SutPrivate = $s.PrivateIpAddress
      $e.LoadPublic = $l.PublicIpAddress; $e.LoadPrivate = $l.PrivateIpAddress
    }
    Save-State $state

    Say 'Packing the repository ...'
    $tgz = Join-Path $StateDir 'repo.tgz'
    Invoke-Native 'tar' @('-czf', $tgz, '-C', $Repo, '--exclude=./results', '--exclude=./.aws-bench', '--exclude=*/target',
                          '--exclude=*/.venv', '--exclude=./.idea', '.') | Out-Null

    Say 'Waiting for SSH, uploading the repository and setting up the hosts (about 5-10 min) ...'
    $procs = @()
    foreach ($e in $state.Pairs) {
      $envFile = Join-Path $StateDir "matrix-$($e.Pair).env"
      Write-MatrixEnv $m $e.Pair $envFile
      foreach ($h in @(@{ Role = 'sut'; Ip = $e.SutPublic }, @{ Role = 'load'; Ip = $e.LoadPublic })) {
        Wait-Ssh $h.Ip
        ScpTo $h.Ip $tgz 'repo.tgz'
        ScpTo $h.Ip $envFile 'matrix.env'
        # Unpack, and strip CRLF from text files in case the Windows checkout converted them.
        Invoke-Ssh $h.Ip ("rm -rf ~/bench && mkdir ~/bench && tar -xzf repo.tgz -C ~/bench --warning=no-unknown-keyword && rm repo.tgz && " +
                   "grep -rlIZ --exclude-dir=.git `$'\r' ~/bench ~/matrix.env | xargs -0 -r sed -i 's/\r`$//'") | Out-Null
        $log = Join-Path $StateDir "setup-$($h.Role)-$($e.Pair).log"
        $procs += [pscustomobject]@{ Name = "$($h.Role) $($e.Pair)"; Log = $log
                                     Proc = (Start-Ssh $h.Ip "bash ~/bench/aws/remote/setup.sh $($h.Role)" $log) }
      }
      ScpTo $e.LoadPublic $KeyFile '.ssh/bench_key'
    }
    foreach ($x in $procs) {
      $x.Proc.WaitForExit()
      if ($x.Proc.ExitCode -ne 0) {
        Get-Content "$($x.Log).err", $x.Log -ErrorAction SilentlyContinue | Select-Object -Last 20 | Write-Host
        throw "Setup of host '$($x.Name)' failed (exit $($x.Proc.ExitCode)); see $($x.Log)"
      }
      Say "  $(Get-Content $x.Log | Select-Object -Last 1)"
    }

    foreach ($e in $state.Pairs) {
      $plan = Invoke-Ssh $e.LoadPublic 'bash ~/bench/aws/remote/campaign.sh plan'
      $sec = [int](($plan | Select-String 'est_seconds=(\d+)').Matches[0].Groups[1].Value)
      $deadline = [int][Math]::Ceiling($sec * 1.3 / 60) + 60 + $GraceMinutes
      $e.DeadlineMinutes = $deadline
      Say "  pair $($e.Pair): $(($plan | Select-String '^plan') -replace '^plan: ', ''); hard shutdown timer $([Math]::Round($deadline / 60, 1)) h"
      Invoke-Ssh $e.SutPublic "sudo shutdown -h +$deadline 2>/dev/null; true" | Out-Null
      Invoke-Ssh $e.LoadPublic "sudo shutdown -h +$deadline 2>/dev/null; true" | Out-Null
      Invoke-Ssh $e.LoadPublic "bash ~/bench/aws/remote/campaign.sh start $($e.SutPrivate)" | ForEach-Object { Say "  pair $($e.Pair): $_" }
    }
    $state.Launched = (Get-Date).ToString('s')
    $state.EstimatedWallHours = [Math]::Round($est.WallHours, 2)
    Save-State $state
  } catch {
    Write-Host "ERROR: $_" -ForegroundColor Red
    Say 'Deleting everything that was created ...'
    Invoke-Cleanup
    throw
  }
  Say "Benchmark launched. Estimated finish: $((Get-Date).AddHours($est.WallHours).ToString('ddd HH:mm')) (local time)."
  $true
}

# --- Status / fetch ----------------------------------------------------------------------------------
function Update-PublicIps($state) {
  foreach ($e in $state.Pairs) {
    $l = Get-Instance $e.LoadId
    $e | Add-Member -Force NoteProperty LoadState $l.State.Name
    if ($l.PSObject.Properties['PublicIpAddress'] -and $l.PublicIpAddress) { $e.LoadPublic = $l.PublicIpAddress }
    if ($l.SecurityGroups) { $script:SgId = $l.SecurityGroups[0].GroupId }
  }
  Grant-MyIp
}

function Get-PairStatus($e) {
  if ($e.LoadState -ne 'running') { return "load host is $($e.LoadState)" }
  (Invoke-Ssh $e.LoadPublic 'bash ~/bench/aws/remote/campaign.sh status' -AllowFail | Out-String).Trim()
}

function Invoke-Status {
  $state = Get-State
  Update-PublicIps $state
  foreach ($e in $state.Pairs) { Say "pair $($e.Pair): $(Get-PairStatus $e)" }
  $state
}

function Test-AllDone($state) {
  foreach ($e in $state.Pairs) {
    if ($e.LoadState -eq 'running') {
      if ((Get-PairStatus $e) -notmatch '^done') { return $false }
    } elseif ($e.LoadState -notin 'stopped', 'stopping') { return $false }
  }
  $true
}

function Invoke-Fetch([switch]$Force) {
  $state = Get-State
  Update-PublicIps $state
  if (-not $Force -and -not (Test-AllDone $state)) {
    throw 'The matrix is still running. Wait, or pass -Action fetch again later. (Use -Action cleanup to abort and delete everything.)'
  }
  # A load host that already stopped itself: start it again to read its disk.
  $stopped = @($state.Pairs | Where-Object { $_.LoadState -in 'stopped', 'stopping' } | ForEach-Object { $_.LoadId })
  if ($stopped.Count) {
    Say "Starting stopped load host(s) $($stopped -join ', ') to read the results ..."
    Invoke-Native 'aws' (@('--region', $script:Region, 'ec2', 'wait', 'instance-stopped', '--instance-ids') + $stopped) | Out-Null
    Invoke-Aws (@('ec2', 'start-instances', '--instance-ids') + $stopped) | Out-Null
    Invoke-Native 'aws' (@('--region', $script:Region, 'ec2', 'wait', 'instance-running', '--instance-ids') + $stopped) | Out-Null
    Update-PublicIps $state
  }
  $results = Join-Path $Repo 'results'
  New-Item -ItemType Directory -Force -Path (Join-Path $results '_aws') | Out-Null
  foreach ($e in $state.Pairs) {
    Wait-Ssh $e.LoadPublic
    Invoke-Ssh $e.LoadPublic 'sudo shutdown -c 2>/dev/null; true' | Out-Null  # no shutdown mid-download
    Invoke-Ssh $e.LoadPublic 'cp ~/campaign.log ~/bench/results/_aws/campaign-$(hostname).log 2>/dev/null; true' | Out-Null
  }
  # Each pair analysed only its own repetitions. Gather every pair's runs on pair 1's load host (private network),
  # analyse them all together there, and download one archive.
  $first = $state.Pairs[0]
  if ($state.Pairs.Count -gt 1) {
    foreach ($e in @($state.Pairs | Select-Object -Skip 1)) {
      Say "Copying the runs of pair $($e.Pair) to pair 1 ..."
      $pull = 'ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR -i ~/.ssh/bench_key ' +
              "$User@$($e.LoadPrivate) " + "'tar -C ~/bench -cf - --exclude=results/_analysis results'" +
              ' | tar -C ~/bench -xf -'
      Invoke-Ssh $first.LoadPublic $pull | Out-Null
    }
    Say 'Analysing all repetitions together ...'
    Invoke-Ssh $first.LoadPublic ('rm -rf ~/bench/results/_analysis && ( [ -x ~/venv/bin/python ] || ' +
      '( python3 -m venv ~/venv && ~/venv/bin/pip install -q -r ~/bench/analysis/requirements.txt ) ) && ' +
      '~/venv/bin/python ~/bench/analysis/analyze.py || echo analysis failed, the runs are complete') |
      ForEach-Object { Say "  $_" }
  }
  Say 'Downloading the results ...'
  Invoke-Ssh $first.LoadPublic 'tar -czf ~/results.tgz -C ~/bench results' | Out-Null
  $local = Join-Path $StateDir 'results.tgz'
  ScpFrom $first.LoadPublic 'results.tgz' $local
  Invoke-Native 'tar' @('-xzf', $local, '-C', $Repo) | Out-Null
  Remove-Item $local
  $state | ConvertTo-Json -Depth 6 | Set-Content (Join-Path $results "_aws/run-$($state.RunId).json") -Encoding ASCII
  $n = @(Get-ChildItem -Path $results -Recurse -Filter k6-summary.json).Count
  Say "Results are in $results ($n finished runs in total)."
  Invoke-Cleanup
}

function Show-Plan($m, $est) {
  Write-Host "Preset '$Preset' in $script:Region, $Pairs pair(s) of $InstanceType (app) + $LoadInstanceType (load):"
  foreach ($k in $m.Keys) { Write-Host ("  {0,-13} {1}" -f $k, $m[$k]) }
  for ($p = 1; $p -le $Pairs; $p++) { Write-Host "  pair $p runs repetitions $((Get-RepsForPair $m $p) -join ', ')" }
  Write-Host ("  {0} configs, {1} runs; about {2:N1} h wall time; estimated cost about `${3:N2} (c7i.xlarge at `${4}/h)" -f `
    $est.Configs, $est.Runs, $est.WallHours, $est.Cost, $PricePerHour)
  Write-Host "  needs $($est.VCpus) vCPUs of on-demand standard-instance quota"
  if ($est.VCpus -gt 16) { Write-Host '  (more than the default quota of 16: request an increase in Service Quotas first)' -ForegroundColor Yellow }
}

# --- Main --------------------------------------------------------------------------------------------
if (-not $Region) {
  if (Test-Path $StateFile) { $Region = (Get-Content $StateFile -Raw | ConvertFrom-Json).Region }
  else { $Region = (Invoke-Native 'aws' @('configure', 'get', 'region') -AllowFail | Out-String).Trim() }
}
if (-not $Region) { throw 'No AWS region: pass -Region or run aws configure.' }
$script:Region = $Region

switch ($Action) {
  'plan'    { $m = Get-MatrixVars; Show-Plan $m (Get-Estimate $m) }
  'cleanup' { Invoke-Cleanup }
  'status'  { Invoke-Status | Out-Null }
  'fetch'   { Invoke-Fetch }
  'start'   { if (Invoke-Start) { Say 'Check progress with:  .\aws\bench.ps1 -Action status' } }
  'run' {
    if (-not (Invoke-Start)) { return }
    $finished = $false
    try {
      while ($true) {
        Start-Sleep -Seconds (60 * $PollMinutes)
        try {
          $state = Invoke-Status
          if (Test-AllDone $state) { $finished = $true; break }
        } catch { Say "status check failed, will retry: $_" }
      }
    } finally {
      if (-not $finished) {
        Write-Host ''
        Write-Host 'Stopped waiting. The benchmark keeps running on AWS and the hosts shut themselves down when it ends.' -ForegroundColor Yellow
        Write-Host 'Later run:  .\aws\bench.ps1 -Action fetch    (downloads results, deletes everything)' -ForegroundColor Yellow
        Write-Host 'To abort:   .\aws\bench.ps1 -Action cleanup  (deletes everything, results are lost)' -ForegroundColor Yellow
      }
    }
    Invoke-Fetch
  }
}
