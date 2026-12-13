# Copy this project to the Ansible Controller EC2 instance.
#
#   .\scripts\copy-to-controller.ps1 -ControllerIp <ip> -KeyPath "$env:USERPROFILE\.ssh\glikerez-eu-north-1" -CopyKey
#
# -CopyKey also installs the SSH private key on the controller as
# ~/.ssh/<key file name> (chmod 600). Ansible on the controller needs it to SSH
# into frontend/backend/worker over their private IPs - the generated
# inventory points at ~/.ssh/<key_name> (same file name as -KeyPath). The key travels only over SSH (scp)
# and is never written into the project archive or Git.
# Without -CopyKey, connect with agent forwarding instead (ssh -A) and load the
# key into your local ssh-agent first (ssh-add).
param(
    [Parameter(Mandatory=$true)][string]$ControllerIp,
    [Parameter(Mandatory=$true)][string]$KeyPath,
    [string]$RemoteUser = "ubuntu",
    [switch]$CopyKey
)

$ErrorActionPreference = "Stop"
$sshOpts = @("-i", $KeyPath, "-o", "StrictHostKeyChecking=accept-new")

# Run from the repository root no matter where the script is called from.
Set-Location (Join-Path $PSScriptRoot "..")

# Build the archive OUTSIDE the folder being archived (otherwise tar can try
# to include the half-written archive itself). Local Terraform state, plans,
# real tfvars and the .git folder are excluded - they never leave this machine.
$tar = Join-Path $env:TEMP "aws-devops-cv-platform.tar.gz"
if (Test-Path $tar) { Remove-Item $tar -Force }
Write-Host "Creating project archive..."
tar -czf $tar `
    --exclude ".git" `
    --exclude "terraform/.terraform" `
    --exclude "terraform/*.tfstate" `
    --exclude "terraform/*.tfstate.*" `
    --exclude "terraform/tfplan" `
    --exclude "terraform/terraform.tfvars" `
    .
if ($LASTEXITCODE -ne 0) { throw "tar failed" }

Write-Host "Uploading to controller $ControllerIp..."
scp @sshOpts $tar "$RemoteUser@${ControllerIp}:~/aws-devops-cv-platform.tar.gz"
if ($LASTEXITCODE -ne 0) { throw "scp failed" }

Write-Host "Extracting on controller..."
ssh @sshOpts "$RemoteUser@$ControllerIp" "rm -rf ~/aws-devops-cv-platform && mkdir -p ~/aws-devops-cv-platform && tar -xzf ~/aws-devops-cv-platform.tar.gz -C ~/aws-devops-cv-platform && rm ~/aws-devops-cv-platform.tar.gz"
if ($LASTEXITCODE -ne 0) { throw "extract failed" }

if ($CopyKey) {
    $keyName = Split-Path $KeyPath -Leaf
    Write-Host "Installing SSH key on controller as ~/.ssh/$keyName (mode 600)..."
    scp @sshOpts $KeyPath "$RemoteUser@${ControllerIp}:~/.ssh/$keyName"
    if ($LASTEXITCODE -ne 0) { throw "key upload failed" }
    ssh @sshOpts "$RemoteUser@$ControllerIp" "chmod 600 ~/.ssh/$keyName"
}

Remove-Item $tar -Force
Write-Host "Done. Connect with:"
Write-Host "ssh -i `"$KeyPath`" $RemoteUser@$ControllerIp"
