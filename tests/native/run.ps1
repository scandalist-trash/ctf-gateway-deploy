$ErrorActionPreference = 'Stop'
$project = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..\..')).Path
$originNetwork = 'ctf-gateway-demo_origin_net'
$originContainer = 'ctf-gateway-demo-origin-1'
$nonce = "$PID-$(Get-Random -Maximum 999999)"
$container = "ctf-native-qa-$nonce"
$uplink = "ctf-native-qa-uplink-$nonce"

if (-not (Test-Path -LiteralPath (Join-Path $project 'infra\setup-native.sh') -PathType Leaf)) {
    throw 'The native installer is not available yet.'
}

function Invoke-DockerCommand {
    param([Parameter(Mandatory)][string[]]$DockerArgs)
    & docker @DockerArgs
    if ($LASTEXITCODE -ne 0) {
        throw "Docker $($DockerArgs[0]) returned exit code $LASTEXITCODE."
    }
}

$sourceIpFormat = '{{(index .NetworkSettings.Networks "ctf-gateway-demo_origin_net").IPAddress}}'
$originIp = Invoke-DockerCommand @('inspect', '--format', $sourceIpFormat, $originContainer)
$cidr = Invoke-DockerCommand @('network', 'inspect', '--format', '{{(index .IPAM.Config 0).Subnet}}', $originNetwork)
if ($originIp -notmatch '^\d+\.\d+\.\d+\.\d+$' -or $cidr -notmatch '^\d+\.\d+\.\d+\.\d+/\d+$') {
    throw 'The demo HTTPS origin network did not provide IPv4 settings.'
}

Invoke-DockerCommand @('network', 'create', $uplink) | Out-Null
try {
    Invoke-DockerCommand @(
        'create', '--name', $container, '--init', '--network', $uplink,
        '--mount', "type=bind,source=$project,target=/source,readonly",
        '--mount', "type=bind,source=$PSScriptRoot,target=/qa,readonly",
        '--mount', 'type=volume,source=ctf-gateway-demo_proxy-pki,target=/fixtures/proxy,readonly',
        '--mount', 'type=volume,source=ctf-gateway-demo_viewer-pki,target=/fixtures/viewer,readonly',
        'debian:13.8-slim', 'sleep', 'infinity'
    ) | Out-Null
    try {
        Invoke-DockerCommand @('start', $container) | Out-Null
        Invoke-DockerCommand @('network', 'connect', $originNetwork, $container)
        $playerIp = Invoke-DockerCommand @('inspect', '--format', $sourceIpFormat, $container)
        if ($playerIp -notmatch '^\d+\.\d+\.\d+\.\d+$') {
            throw 'The test container did not acquire an IPv4 address.'
        }
        Invoke-DockerCommand @('exec', $container, 'bash', '/qa/configure.sh', $playerIp, $cidr, $originIp)
        Invoke-DockerCommand @('network', 'disconnect', $uplink, $container)
        Invoke-DockerCommand @('exec', $container, 'bash', '/qa/probe.sh', $playerIp)
    } finally {
        Invoke-DockerCommand @('rm', '--force', $container) | Out-Null
    }
} finally {
    Invoke-DockerCommand @('network', 'rm', $uplink) | Out-Null
}
