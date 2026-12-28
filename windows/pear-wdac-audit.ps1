<#
.SYNOPSIS
  Manage Pearmium's non-blocking WDAC (App Control for Business) Audit Mode policy.
.DESCRIPTION
  Builds and optionally deploys a safe, reversible WDAC policy in Audit Mode:
    - Base template: AllowMicrosoft.xml
    - Allows Pearmium's Authenticode publisher (extracted from chrome.exe)
    - Audits denying execution from C:\ProgramData\Pearmium\Dropbox\*
    - Keeps Enabled:Audit Mode, Enabled:UMCI, Enabled:Update Policy No Reboot,
      and Enabled:Unsigned System Integrity Policy (zero lockout risk).
.EXAMPLE
  .\pear-wdac-audit.ps1 -Apply
  .\pear-wdac-audit.ps1 -Report
  .\pear-wdac-audit.ps1 -Remove
#>
[CmdletBinding()]
param(
  [switch]$Apply,
  [switch]$Report,
  [switch]$Remove
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$PEAR_POLICY_ID = '{A4D2F8E1-6C3B-4E91-9A74-3F8B2C1D5E90}'
$PEAR_POLICY_NAME = 'Pearmium-WDAC-Audit'
$PEAR_CHROME = Join-Path $env:ProgramFiles 'Pearmium\Application\chrome.exe'
$PEAR_DROPBOX = Join-Path $env:ProgramData 'Pearmium\Dropbox\*'
$PEAR_TEMPLATE = Join-Path $env:SystemRoot 'schemas\CodeIntegrity\ExamplePolicies\AllowMicrosoft.xml'
$PEAR_CIP_DIR = Join-Path $env:SystemRoot 'System32\CodeIntegrity\CiPolicies\Active'
$PEAR_CIP = Join-Path $PEAR_CIP_DIR ($PEAR_POLICY_ID + '.cip')

function Pear-AssertAdmin {
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  $pr = New-Object Security.Principal.WindowsPrincipal($id)
  if (-not $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Administrator privileges are required.'
  }
}

if (-not ($Apply -or $Report -or $Remove)) {
  $Report = $true
}

if ($Remove) {
  Pear-AssertAdmin
  if (Test-Path -LiteralPath $PEAR_CIP) {
    Remove-Item -LiteralPath $PEAR_CIP -Force
    Write-Host "Removed $PEAR_CIP"
  } else {
    Write-Host "Policy not currently active: $PEAR_CIP"
  }
  $citool = Join-Path $env:SystemRoot 'System32\citool.exe'
  if (Test-Path -LiteralPath $citool) {
    try { & $citool --remove-policy $PEAR_POLICY_ID --json | Out-Null } catch { }
  }
  Write-Host 'Done. Refresh or reboot to clear any cached policy state.'
  exit 0
}

if ($Apply) {
  Pear-AssertAdmin
  if (-not (Get-Module -ListAvailable -Name ConfigCI)) {
    throw 'ConfigCI module not available on this Windows edition.'
  }
  if (-not (Test-Path -LiteralPath $PEAR_TEMPLATE)) {
    throw "Missing template: $PEAR_TEMPLATE"
  }
  if (-not (Test-Path -LiteralPath $PEAR_CHROME)) {
    throw "Missing Pearmium binary: $PEAR_CHROME"
  }
  Import-Module ConfigCI -ErrorAction Stop

  $wdacBase = Join-Path $env:ProgramData 'Pearmium\WDAC'
  $dirSec = New-Object System.Security.AccessControl.DirectorySecurity
  $dirSec.SetSecurityDescriptorSddlForm('O:BAG:BAD:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)')
  if (-not (Test-Path -LiteralPath $wdacBase)) {
    [System.IO.Directory]::CreateDirectory($wdacBase, $dirSec) | Out-Null
  } else {
    if (((Get-Item -LiteralPath $wdacBase -Force).Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
      throw "Refusing reparse point: $wdacBase"
    }
    $wdacOwnerSid = (Get-Acl -LiteralPath $wdacBase).GetOwner([System.Security.Principal.SecurityIdentifier]).Value
    if ($wdacOwnerSid -ne 'S-1-5-18' -and $wdacOwnerSid -ne 'S-1-5-32-544') {
      throw "Refusing pre-existing WDAC directory not owned by SYSTEM/Administrators: $wdacBase (owner=$wdacOwnerSid)"
    }
    Set-Acl -LiteralPath $wdacBase -AclObject $dirSec
  }
  $workDir = Join-Path $wdacBase ([guid]::NewGuid().ToString('N'))
  [System.IO.Directory]::CreateDirectory($workDir, $dirSec) | Out-Null

  try {
    $xmlPath = Join-Path $workDir 'Pearmium-WDAC-Audit.xml'
    $cipTmp = Join-Path $workDir ($PEAR_POLICY_ID + '.cip')
    Copy-Item -LiteralPath $PEAR_TEMPLATE -Destination $xmlPath -Force

    # Extract Pearmium publisher signer rule from the installed chrome.exe.
    $pubRule = New-CIPolicyRule -DriverFilePath $PEAR_CHROME -Level Publisher
    $denyRule = New-CIPolicyRule -FilePathRule $PEAR_DROPBOX -Deny

    $extraXml = Join-Path $workDir 'extra.xml'
    $rules = @($pubRule) + @($denyRule)
    New-CIPolicy -FilePath $extraXml -Rules $rules -MultiplePolicyFormat -UserPEs | Out-Null
    Merge-CIPolicy -PolicyPaths @($xmlPath, $extraXml) -OutputFilePath $xmlPath | Out-Null

    # Assign a dedicated Base PolicyId so it stays isolated from Windows policies.
    Set-CIPolicyIdInfo -FilePath $xmlPath -PolicyId $PEAR_POLICY_ID -PolicyName $PEAR_POLICY_NAME | Out-Null

    # Safe, non-blocking Audit Mode flags with no-reboot updates.
    Set-RuleOption -FilePath $xmlPath -Option 3  # Enabled:Audit Mode
    Set-RuleOption -FilePath $xmlPath -Option 0  # Enabled:UMCI
    # NOTE: Option 6 permits unsigned policies for reversible Audit Mode testing only.
    # Before promoting to Enforce (removing Option 3), remove Option 6 and sign the .cip.
    Set-RuleOption -FilePath $xmlPath -Option 6  # Enabled:Unsigned System Integrity Policy
    Set-RuleOption -FilePath $xmlPath -Option 16 # Enabled:Update Policy No Reboot

    # Compile to binary .cip and deploy into CiPolicies\Active.
    ConvertFrom-CIPolicy -XmlFilePath $xmlPath -BinaryFilePath $cipTmp | Out-Null
    if (-not (Test-Path -LiteralPath $PEAR_CIP_DIR)) {
      New-Item -ItemType Directory -Path $PEAR_CIP_DIR -Force | Out-Null
    }
    Copy-Item -LiteralPath $cipTmp -Destination $PEAR_CIP -Force
    Write-Host "Deployed WDAC Audit Mode policy: $PEAR_CIP"

    # Save reference XML inside the Admin/SYSTEM-only WDAC directory.
    $outXml = Join-Path $wdacBase 'Pearmium-WDAC-Audit.xml'
    if ((Test-Path -LiteralPath $outXml) -and (((Get-Item -LiteralPath $outXml -Force).Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)) {
      throw "Refusing reparse point: $outXml"
    }
    Copy-Item -LiteralPath $xmlPath -Destination $outXml -Force
    Write-Host "Reference XML saved: $outXml"

    $citool = Join-Path $env:SystemRoot 'System32\citool.exe'
    if (Test-Path -LiteralPath $citool) {
      & $citool --update-policy $PEAR_CIP --json
    } else {
      Write-Host 'citool.exe not found; reboot to activate Audit Mode policy.'
    }
  } finally {
    Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
  }
}

if ($Report) {
  Write-Host ("POLICY_ACTIVE=" + (Test-Path -LiteralPath $PEAR_CIP))
  $vdb = (Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\CI\Config' -Name 'VulnerableDriverBlocklistEnable' -ErrorAction SilentlyContinue).VulnerableDriverBlocklistEnable
  Write-Host ("VULNERABLE_DRIVER_BLOCKLIST=" + $vdb)
  $since = (Get-Date).AddDays(-3)
  $events = @(Get-WinEvent -FilterHashtable @{
    LogName = 'Microsoft-Windows-CodeIntegrity/Operational'
    Id = 3076, 3077
    StartTime = $since
  } -ErrorAction SilentlyContinue)
  Write-Host ("CI_EVENTS_3076_3077_3D=" + $events.Count)
  foreach ($e in ($events | Select-Object -First 15)) {
    $msg = ($e.Message -replace "`r?`n", ' ')
    Write-Host ("  [" + $e.Id + "] " + $e.TimeCreated.ToString('s') + " " + $msg)
  }
}
