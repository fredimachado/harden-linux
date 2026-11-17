# Thin launcher: builds the runner image and runs runner/entrypoint.sh in it. All logic lives there.
#   .\harden.ps1 <host> [-Password | -Key PATH] [-AdminKey PATH] [-TailnetAddress IP] [-AnsibleArgs '<ansible-playbook args>']
# Works in PowerShell 7 and Windows PowerShell 5.1, typed at a prompt or run as `pwsh -File harden.ps1 ...`.
#
# -AnsibleArgs is ONE string of shell-style words (whitespace separates them, single or double quotes
# group one), handed to ansible-playbook:  -AnsibleArgs '-e x=1 --tags stage1'
# A literal "--" is not supported: PowerShell rejects it under -File ("parameter name '' is
# ambiguous"), and short options such as -e are ambiguous with -ErrorAction. One string behaves the
# same in every invocation.
param(
    [Parameter(Position = 0)][string]$HostName,
    [switch]$Password,
    [string]$Key,
    [string]$AdminKey,
    [string]$TailnetAddress,
    [string]$AnsibleArgs
)

function Stop-Harden($Message) { [Console]::Error.WriteLine("harden.ps1: $Message"); exit 1 }

# Shell-style words: split on whitespace, a quoted stretch ('...' or "...") is part of one word.
function Split-Words([string]$Text) {
    foreach ($match in [regex]::Matches($Text, '(?:"[^"]*"|''[^'']*''|\S)+')) {
        $match.Value -replace '"([^"]*)"|''([^'']*)''', '$1$2'
    }
}

if (-not $HostName) { Stop-Harden "usage: .\harden.ps1 <host> [-Password | -Key PATH] [-AdminKey PATH] [-TailnetAddress IP] [-AnsibleArgs '<ansible-playbook args>']" }

$entry = @($HostName)
if ($Password) { $entry += '--password' }
if ($TailnetAddress) { $entry += @('--tailnet-address', $TailnetAddress) }
if ($AnsibleArgs) { $entry += '--'; $entry += @(Split-Words $AnsibleArgs) }

$mounts = @('-v', "${PSScriptRoot}:/work")
if ($Key) {
    if (-not (Test-Path -LiteralPath $Key -PathType Leaf)) { Stop-Harden "key file not found: $Key" }
    $mounts += @('-v', ((Resolve-Path -LiteralPath $Key).ProviderPath + ':/keys/bootstrap:ro'))
    if (-not $AdminKey) { $AdminKey = $Key }
}
if ($AdminKey) {
    if (-not (Test-Path -LiteralPath $AdminKey -PathType Leaf)) { Stop-Harden "admin key file not found: $AdminKey" }
} else {
    $AdminKey = Join-Path $HOME '.ssh\id_ed25519'
}
if (Test-Path -LiteralPath $AdminKey -PathType Leaf) {
    $mounts += @('-v', ((Resolve-Path -LiteralPath $AdminKey).ProviderPath + ':/keys/admin:ro'))
}

docker info *> $null
if ($LASTEXITCODE -ne 0) { Stop-Harden 'Docker is not running (or not installed). Start Docker and try again.' }
docker build -q -f "$PSScriptRoot\runner\Dockerfile" -t harden-linux-runner $PSScriptRoot | Out-Null
if ($LASTEXITCODE -ne 0) { Stop-Harden 'building the runner image failed' }

$tty = if ([Console]::IsInputRedirected) { '-i' } else { '-it' }
$envArgs = foreach ($name in 'TS_AUTHKEY', 'HARDEN_SSH_PASSWORD', 'HARDEN_ADMIN_PASSWORD', 'HARDEN_VAULT_PASSWORD', 'HARDEN_INVENTORY', 'HARDEN_STATE_DIR', 'HARDEN_SECRETS') { '-e'; $name }
$dockerArgs = @()
if ($env:HARDEN_DOCKER_ARGS) { $dockerArgs = @($env:HARDEN_DOCKER_ARGS -split '\s+' | Where-Object { $_ }) }

docker run --rm $tty @mounts @envArgs @dockerArgs harden-linux-runner harden-entrypoint @entry
exit $LASTEXITCODE
