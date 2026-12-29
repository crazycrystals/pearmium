# Install, configure machine policies, -RegisterBrowser, or -Uninstall Pearmium for Windows (keep pure ASCII for PowerShell 5.1).
# Installs updater + scheduled tasks (\Pearmium\Pearmium Updater & Notifier), registers Windows Default Apps
# shell integration, enforces HKLM policy locks by default, and supports admin helpers (-AllowExtensions,
# -RemoveAllowedExtensions, -LockExtensions, -UnlockExtensions, -AllowUnsafeFlags, -DenyUnsafeFlags,
# -EnableProcessIsolation, -DisableProcessIsolation, -LockProxy, -AllowSystemProxy, -ShowPolicy).
# Profiles stay untouched on -Uninstall.
param(
  [switch]$Uninstall,
  [switch]$RegisterBrowser,
  [switch]$EnsurePolicies,
  [ValidateSet('', 'x64', 'arm64')][string]$Cpu = '',
  [string]$BaseUrl = '',
  [string[]]$AllowExtensions = @(),
  [string[]]$RemoveAllowedExtensions = @(),
  [switch]$LockExtensions,
  [switch]$UnlockExtensions,
  [switch]$ResetExtensions,
  [switch]$AllowUnsafeFlags,
  [switch]$DenyUnsafeFlags,
  [switch]$EnableProcessIsolation,
  [switch]$DisableProcessIsolation,
  [switch]$LockProxy,
  [switch]$AllowSystemProxy,
  [switch]$EnableDedicatedIdentity,
  [switch]$DisableDedicatedIdentity,
  [switch]$RemoveDedicatedAccount,
  [switch]$ShowPolicy,
  [switch]$NoPause
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$PEAR_INSTALL = Join-Path $env:ProgramFiles 'Pearmium'
$PEAR_APP = Join-Path $PEAR_INSTALL 'Application'
$PEAR_UPD = Join-Path $PEAR_INSTALL 'Updater'
$PEAR_DATA = Join-Path $env:ProgramData 'Pearmium'
$PEAR_PROFILES = Join-Path $PEAR_DATA 'Profiles'
$PEAR_DROPBOX = Join-Path $PEAR_DATA 'Dropbox'
$PEAR_TIER2_USER = 'PearmiumBrowser'
$PEAR_TIER2_LSA_SECRET = 'L$PearmiumBrowserCred'
$PEAR_REG = 'HKLM:\SOFTWARE\Pearmium'
$PEAR_POLICY = 'HKLM:\SOFTWARE\Policies\Chromium'
$PEAR_UNINST = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\Pearmium'
$PEAR_PS = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$PEAR_LNK = @((Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\Pearmium.lnk'),
              (Join-Path $env:PUBLIC 'Desktop\Pearmium.lnk'))
$PEAR_MANAGER_LNK = Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\Pearmium Manager.lnk'
# SYSTEM and Administrators full; Authenticated Users read + execute, which lets
# the notifier START the updater for Restart & Update. What it runs is fixed.
$PEAR_TASK_SDDL = 'D:(A;;FA;;;SY)(A;;FA;;;BA)(A;;GRGX;;;AU)'
$PEAR_ELEV_SVC = 'ChromiumElevationService'
$PEAR_ELEV_CLSID = '{D133B120-6DB4-4D6B-8BFE-83BF8CA1B1B0}'
$PEAR_ELEV_IID = '{BB19A0E5-00C6-4966-94B2-5AFEC6FED93A}'
$PEAR_HTML_PROGID = 'ChromiumHTM'
$PEAR_PDF_PROGID = 'ChromiumPDF'
$PEAR_DIRECT_SCHEME = 'chromium'
$PEAR_BASE_APP_NAME = 'Chromium'
$PEAR_BROWSER_AUMID = 'Pearmium.Browser'
$PEAR_SHELL_REG_VERSION = 1
$PEAR_FILE_EXTS = @('.htm', '.html', '.mhtml', '.shtml', '.svg', '.xht', '.xhtml', '.webp')
$PEAR_URL_SCHEMES = @('http', 'https', 'irc', 'mailto', 'mms', 'news', 'nntp', 'sms', 'smsto', 'snews', 'tel', 'urn', 'webcal', 'chromium')
$PEAR_POLICY_SUBKEYS = @(
  'ExtensionInstallBlocklist', 'ExtensionInstallAllowlist',
  'ExtensionInstallForcelist', 'ExtensionInstallSources',
  'PolicyListMultipleSourceMergeList', 'PolicyDictionaryMultipleSourceMergeList',
  'URLBlocklist'
)
$pearProgDataUrl = ($env:ProgramData -replace '\\', '/').TrimEnd('/')
$pearProgDrive = if ($pearProgDataUrl -match '^([A-Za-z]:)') { $Matches[1] } else { 'C:' }
$PEAR_URL_BLOCKLIST = @(
  "file:///$pearProgDataUrl/Pearmium/Profiles",
  "file:///$pearProgDrive/PROGRA~3/Pearmium/Profiles",
  "file:///$pearProgDataUrl/Pearmium/BrokerState",
  "file:///$pearProgDrive/PROGRA~3/Pearmium/BrokerState"
)
$PEAR_POLICY_VALUES = @(
  'ApplicationBoundEncryptionEnabled', 'BlockExternalExtensions',
  'BrowserLegacyExtensionPointsBlocked', 'DynamicCodeSettings',
  'ExtensionSettings', 'NativeMessagingUserLevelHosts',
  'ProcessIsolationEnabled', 'ProxyMode', 'ProxySettings',
  'RemoteDebuggingAllowed'
)

function Pear-Done([int]$rc) {
  if (-not $NoPause) { Write-Host ''; Read-Host 'Press Enter to close' | Out-Null }
  exit $rc
}

function Pear-NormalizeExtensionIds([string[]]$raw) {
  $out = New-Object System.Collections.Generic.List[string]
  $seen = @{}
  foreach ($item in @($raw)) {
    if ($null -eq $item) { continue }
    foreach ($part in ($item -split ',')) {
      $id = $part.Trim().ToLowerInvariant()
      if (-not $id) { continue }
      if ($id -notmatch '^[a-p]{32}$') {
        throw "invalid extension ID '$id' (expected 32 characters a-p)"
      }
      if (-not $seen.ContainsKey($id)) {
        $seen[$id] = $true
        [void]$out.Add($id)
      }
    }
  }
  return @($out.ToArray())
}

function Pear-GetRegStr([string]$path, [string]$name, [string]$default = '') {
  try {
    $v = (Get-ItemProperty -LiteralPath $path -Name $name -ErrorAction Stop).$name
    if ($null -ne $v) { return [string]$v }
  } catch { }
  return $default
}

function Pear-ReadAllowedExtensions {
  $raw = Pear-GetRegStr $PEAR_REG 'AllowedExtensions' ''
  if (-not $raw) { return @() }
  return @(Pear-NormalizeExtensionIds @($raw))
}

function Pear-WriteStringListKey([string]$parent, [string]$name, [string[]]$values) {
  $k = Join-Path $parent $name
  if (Test-Path -LiteralPath $k) { Remove-Item -LiteralPath $k -Recurse -Force }
  New-Item -Path $k -Force | Out-Null
  $idx = 1
  foreach ($v in @($values)) {
    if ($null -ne $v -and "$v" -ne '') {
      Set-ItemProperty -LiteralPath $k -Name ([string]$idx) -Value ([string]$v)
      $idx++
    }
  }
}

function Pear-BuildExtensionSettingsJson([string]$mode, [string[]]$allowedIds) {
  $parts = New-Object System.Collections.Generic.List[string]
  if ($mode -eq 'unlocked') {
    [void]$parts.Add('"*":{"installation_mode":"allowed"}')
  } else {
    [void]$parts.Add('"*":{"installation_mode":"blocked"}')
    foreach ($id in @($allowedIds)) {
      [void]$parts.Add(('"{0}":{{"installation_mode":"allowed"}}' -f $id))
    }
  }
  return '{' + ($parts -join ',') + '}'
}

function Pear-ApplyPolicies([string]$mode, [string[]]$allowedIds, [object]$unsafeFlags = $null, [object]$isoEnabled = $null, [string]$proxyMode = '') {
  if (-not (Test-Path -LiteralPath $PEAR_REG)) { New-Item -Path $PEAR_REG -Force | Out-Null }
  if (-not (Test-Path -LiteralPath $PEAR_POLICY)) { New-Item -Path $PEAR_POLICY -Force | Out-Null }

  Set-ItemProperty -LiteralPath $PEAR_REG -Name 'ExtensionPolicyMode' -Value $mode
  Set-ItemProperty -LiteralPath $PEAR_REG -Name 'AllowedExtensions' -Value (@($allowedIds) -join ',')
  if ($null -ne $unsafeFlags) {
    Set-ItemProperty -LiteralPath $PEAR_REG -Name 'AllowUnsafeFlags' -Value ([int]$unsafeFlags) -Type DWord
  }
  if ($null -ne $isoEnabled) {
    Set-ItemProperty -LiteralPath $PEAR_REG -Name 'ProcessIsolationEnabled' -Value ([int]$isoEnabled) -Type DWord
  }
  if ($proxyMode) {
    Set-ItemProperty -LiteralPath $PEAR_REG -Name 'ProxyMode' -Value $proxyMode
  }
  $isoVal = Pear-GetRegStr $PEAR_REG 'ProcessIsolationEnabled' '1'
  $proxyVal = Pear-GetRegStr $PEAR_REG 'ProxyMode' 'direct'

  # Block HKCU list/dict/policy overrides, sideloaded extensions, legacy hooks, ABE downgrade,
  # browser dynamic code, unisolated fallback, and HKCU proxy hijacking (system reads HKCU).
  foreach ($emptyList in 'ExtensionInstallForcelist', 'ExtensionInstallSources',
                         'PolicyListMultipleSourceMergeList', 'PolicyDictionaryMultipleSourceMergeList') {
    Pear-WriteStringListKey $PEAR_POLICY $emptyList @()
  }
  Set-ItemProperty -LiteralPath $PEAR_POLICY -Name 'ApplicationBoundEncryptionEnabled' -Value 1 -Type DWord
  Set-ItemProperty -LiteralPath $PEAR_POLICY -Name 'BlockExternalExtensions' -Value 1 -Type DWord
  Set-ItemProperty -LiteralPath $PEAR_POLICY -Name 'BrowserLegacyExtensionPointsBlocked' -Value 1 -Type DWord
  Set-ItemProperty -LiteralPath $PEAR_POLICY -Name 'DynamicCodeSettings' -Value 1 -Type DWord
  Set-ItemProperty -LiteralPath $PEAR_POLICY -Name 'ProcessIsolationEnabled' -Value ([int]$isoVal) -Type DWord
  Set-ItemProperty -LiteralPath $PEAR_POLICY -Name 'RemoteDebuggingAllowed' -Value 0 -Type DWord
  Set-ItemProperty -LiteralPath $PEAR_POLICY -Name 'NativeMessagingUserLevelHosts' -Value 0 -Type DWord
  Set-ItemProperty -LiteralPath $PEAR_POLICY -Name 'ProxyMode' -Value ([string]$proxyVal)
  $proxySettingsJson = (@{ ProxyMode = [string]$proxyVal } | ConvertTo-Json -Compress)
  Set-ItemProperty -LiteralPath $PEAR_POLICY -Name 'ProxySettings' -Value $proxySettingsJson

  if ($mode -eq 'unlocked') {
    Pear-WriteStringListKey $PEAR_POLICY 'ExtensionInstallBlocklist' @()
  } else {
    Pear-WriteStringListKey $PEAR_POLICY 'ExtensionInstallBlocklist' @('*')
  }
  Pear-WriteStringListKey $PEAR_POLICY 'ExtensionInstallAllowlist' $allowedIds
  Pear-WriteStringListKey $PEAR_POLICY 'URLBlocklist' $PEAR_URL_BLOCKLIST
  $json = Pear-BuildExtensionSettingsJson $mode $allowedIds
  Set-ItemProperty -LiteralPath $PEAR_POLICY -Name 'ExtensionSettings' -Value $json
}

function Pear-ShowPolicy {
  $mode = Pear-GetRegStr $PEAR_REG 'ExtensionPolicyMode' '(unconfigured)'
  $allowed = @(Pear-ReadAllowedExtensions)
  $unsafe = Pear-GetRegStr $PEAR_REG 'AllowUnsafeFlags' '0'
  $svcState = 'not installed'
  if (Get-Command Get-Service -ErrorAction SilentlyContinue) {
    $svc = Get-Service -Name $PEAR_ELEV_SVC -ErrorAction SilentlyContinue
    if ($svc) { $svcState = "$($svc.Status)" }
  }
  $abe = Pear-GetRegStr $PEAR_POLICY 'ApplicationBoundEncryptionEnabled' '(unset)'
  $dyn = Pear-GetRegStr $PEAR_POLICY 'DynamicCodeSettings' '(unset)'
  $iso = Pear-GetRegStr $PEAR_POLICY 'ProcessIsolationEnabled' '(unset)'
  $pm = Pear-GetRegStr $PEAR_POLICY 'ProxyMode' '(unset)'
  Write-Host "Extension lock (HKLM) : $mode"
  Write-Host ("Allowed extension IDs : " + $(if (@($allowed).Count -gt 0) { $allowed -join ', ' } else { '(none)' }))
  Write-Host "AllowUnsafeFlags      : $unsafe"
  Write-Host "AppBound / DynCode    : $abe / $dyn (HKLM)"
  $t2 = Pear-GetRegStr $PEAR_REG 'DedicatedIdentityEnabled' '0'
  $t2Sid = Pear-GetRegStr $PEAR_REG 'DedicatedIdentitySid' '(unprovisioned)'
  Write-Host "ProcessIsolation      : $iso (HKLM)"
  Write-Host "DedicatedIdentity(T2) : $t2 (account=$PEAR_TIER2_USER, sid=$t2Sid)"
  Write-Host "ProxyMode             : $pm (HKLM)"
  Write-Host "Elevation service     : $svcState"
}

function Pear-EnsureLsaHelperType {
  if ('PearmiumLsaHelper' -as [type]) { return }
  Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class PearmiumLsaHelper {
  [StructLayout(LayoutKind.Sequential)]
  struct LSA_UNICODE_STRING {
    public ushort Length;
    public ushort MaximumLength;
    public IntPtr Buffer;
  }

  [StructLayout(LayoutKind.Sequential)]
  struct LSA_OBJECT_ATTRIBUTES {
    public uint Length;
    public IntPtr RootDirectory;
    public IntPtr ObjectName;
    public uint Attributes;
    public IntPtr SecurityDescriptor;
    public IntPtr SecurityQualityOfService;
  }

  [DllImport("advapi32.dll", SetLastError = true)]
  static extern uint LsaOpenPolicy(IntPtr SystemName, ref LSA_OBJECT_ATTRIBUTES ObjectAttributes, uint DesiredAccess, out IntPtr PolicyHandle);

  [DllImport("advapi32.dll", SetLastError = true)]
  static extern uint LsaStorePrivateData(IntPtr PolicyHandle, ref LSA_UNICODE_STRING KeyName, ref LSA_UNICODE_STRING PrivateData);

  [DllImport("advapi32.dll", SetLastError = true, EntryPoint = "LsaStorePrivateData")]
  static extern uint LsaDeletePrivateData(IntPtr PolicyHandle, ref LSA_UNICODE_STRING KeyName, IntPtr PrivateData);

  [DllImport("advapi32.dll", SetLastError = true)]
  static extern uint LsaAddAccountRights(IntPtr PolicyHandle, byte[] AccountSid, LSA_UNICODE_STRING[] UserRights, uint CountOfRights);

  [DllImport("advapi32.dll", SetLastError = true)]
  static extern uint LsaClose(IntPtr ObjectHandle);

  [DllImport("advapi32.dll")]
  static extern uint LsaNtStatusToWinError(uint status);

  static LSA_UNICODE_STRING MakeLsaStr(string s) {
    var u = new LSA_UNICODE_STRING();
    u.Buffer = Marshal.StringToHGlobalUni(s);
    u.Length = (ushort)(s.Length * 2);
    u.MaximumLength = (ushort)((s.Length + 1) * 2);
    return u;
  }

  public static void StoreSecret(string keyName, string secretValue) {
    var oa = new LSA_OBJECT_ATTRIBUTES();
    oa.Length = (uint)Marshal.SizeOf(oa);
    IntPtr policy;
    uint st = LsaOpenPolicy(IntPtr.Zero, ref oa, 0x00000004u, out policy); // POLICY_CREATE_SECRET
    if (st != 0) throw new InvalidOperationException("LsaOpenPolicy failed: " + LsaNtStatusToWinError(st));
    LSA_UNICODE_STRING k = MakeLsaStr(keyName);
    LSA_UNICODE_STRING v = MakeLsaStr(secretValue);
    try {
      st = LsaStorePrivateData(policy, ref k, ref v);
      if (st != 0) throw new InvalidOperationException("LsaStorePrivateData failed: " + LsaNtStatusToWinError(st));
    } finally {
      Marshal.ZeroFreeGlobalAllocUnicode(v.Buffer);
      Marshal.FreeHGlobal(k.Buffer);
      LsaClose(policy);
    }
  }

  public static void DeleteSecret(string keyName) {
    var oa = new LSA_OBJECT_ATTRIBUTES();
    oa.Length = (uint)Marshal.SizeOf(oa);
    IntPtr policy;
    uint st = LsaOpenPolicy(IntPtr.Zero, ref oa, 0x00000004u, out policy);
    if (st != 0) throw new InvalidOperationException("LsaOpenPolicy failed: " + LsaNtStatusToWinError(st));
    LSA_UNICODE_STRING k = MakeLsaStr(keyName);
    try {
      st = LsaDeletePrivateData(policy, ref k, IntPtr.Zero);
      if (st != 0 && st != 0xC0000034u) throw new InvalidOperationException("LsaDeletePrivateData failed: " + LsaNtStatusToWinError(st));
    } finally {
      Marshal.FreeHGlobal(k.Buffer);
      LsaClose(policy);
    }
  }

  public static void AddAccountRights(byte[] sidBytes, string[] rights) {
    var oa = new LSA_OBJECT_ATTRIBUTES();
    oa.Length = (uint)Marshal.SizeOf(oa);
    IntPtr policy;
    // POLICY_CREATE_ACCOUNT | POLICY_LOOKUP_NAMES
    uint st = LsaOpenPolicy(IntPtr.Zero, ref oa, 0x00000010u | 0x00000800u, out policy);
    if (st != 0) throw new InvalidOperationException("LsaOpenPolicy(rights) failed: " + LsaNtStatusToWinError(st));
    var arr = new LSA_UNICODE_STRING[rights.Length];
    try {
      for (int i = 0; i < rights.Length; i++) arr[i] = MakeLsaStr(rights[i]);
      st = LsaAddAccountRights(policy, sidBytes, arr, (uint)arr.Length);
      if (st != 0) throw new InvalidOperationException("LsaAddAccountRights failed: " + LsaNtStatusToWinError(st));
    } finally {
      for (int i = 0; i < arr.Length; i++) if (arr[i].Buffer != IntPtr.Zero) Marshal.FreeHGlobal(arr[i].Buffer);
      LsaClose(policy);
    }
  }
}
'@
}

function Pear-NewTier2Password {
  $chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789!@#%^*_-+='
  $limit = [int](256 - (256 % $chars.Length))
  $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
  $buf = New-Object byte[] 1
  $out = New-Object 'System.Collections.Generic.List[char]'
  try {
    # Guarantee complexity classes (upper, lower, digit, symbol) plus 36 unbiased random chars.
    $out.Add([char]'P'); $out.Add([char]'m'); $out.Add([char]'7'); $out.Add([char]'!')
    while ($out.Count -lt 40) {
      $rng.GetBytes($buf)
      if ($buf[0] -lt $limit) { $out.Add($chars[$buf[0] % $chars.Length]) }
    }
    # Fisher-Yates shuffle using rejection sampling so complexity chars are not fixed at index 0..3.
    for ($i = $out.Count - 1; $i -gt 0; $i--) {
      $mod = $i + 1
      $sLimit = [int](256 - (256 % $mod))
      do { $rng.GetBytes($buf) } while ($buf[0] -ge $sLimit)
      $j = $buf[0] % $mod
      $tmp = $out[$i]; $out[$i] = $out[$j]; $out[$j] = $tmp
    }
  } finally {
    $rng.Dispose()
  }
  return (-join $out)
}

function Pear-EnableDedicatedIdentity {
  Pear-EnsureLsaHelperType
  $pwPlain = Pear-NewTier2Password
  $pwSec = ConvertTo-SecureString $pwPlain -AsPlainText -Force

  $existing = Get-LocalUser -Name $PEAR_TIER2_USER -ErrorAction SilentlyContinue
  if ($existing) {
    Set-LocalUser -Name $PEAR_TIER2_USER -Password $pwSec -PasswordNeverExpires $true -UserMayChangePassword $false -AccountNeverExpires
    Enable-LocalUser -Name $PEAR_TIER2_USER
  } else {
    New-LocalUser -Name $PEAR_TIER2_USER -Password $pwSec -FullName 'Pearmium Isolated Browser' `
      -Description 'Dedicated non-admin identity for Pearmium.' `
      -PasswordNeverExpires -UserMayNotChangePassword -AccountNeverExpires | Out-Null
  }
  # Ensure member of Users (needed for Program Files RX, audio, GPU) and NEVER Administrators.
  $inUsers = @(Get-LocalGroupMember -SID 'S-1-5-32-545' -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "*\$PEAR_TIER2_USER" }).Count -gt 0
  if (-not $inUsers) { Add-LocalGroupMember -SID 'S-1-5-32-545' -Member $PEAR_TIER2_USER }
  try { Remove-LocalGroupMember -SID 'S-1-5-32-544' -Member $PEAR_TIER2_USER -ErrorAction SilentlyContinue } catch { }

  $acct = Get-LocalUser -Name $PEAR_TIER2_USER
  $sidObj = $acct.SID
  $sidStr = $sidObj.Value
  $sidBytes = New-Object byte[] $sidObj.BinaryLength
  $sidObj.GetBinaryForm($sidBytes, 0)

  # Store password in LocalSystem-only LSA Private Data and restrict logon rights.
  [PearmiumLsaHelper]::StoreSecret($PEAR_TIER2_LSA_SECRET, $pwPlain)
  [PearmiumLsaHelper]::AddAccountRights($sidBytes, @(
    'SeBatchLogonRight',
    'SeDenyInteractiveLogonRight',
    'SeDenyRemoteInteractiveLogonRight',
    'SeDenyNetworkLogonRight'
  ))

  # Hide account from the Windows logon screen.
  $specialKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon\SpecialAccounts\UserList'
  if (-not (Test-Path -LiteralPath $specialKey)) { New-Item -Path $specialKey -Force | Out-Null }
  Set-ItemProperty -LiteralPath $specialKey -Name $PEAR_TIER2_USER -Value 0 -Type DWord

  # Pre-create and lock Profiles (zero BU/AU/WD access) and Dropbox root atomically.
  # Assigning O:SY (SYSTEM) from an elevated Administrator token fails with
  # ERROR_INVALID_OWNER (1307) unless SeRestorePrivilege is enabled. Use O:BA
  # when not running as SYSTEM; both S-1-5-18 and S-1-5-32-544 are accepted
  # everywhere and the SYSTEM updater normalizes ownership later.
  $curId = [Security.Principal.WindowsIdentity]::GetCurrent()
  $isSystem = ($null -ne $curId.User -and $curId.User.Value -eq 'S-1-5-18')
  $ownerTag = if ($isSystem) { 'O:SYG:SY' } else { 'O:BAG:BA' }
  $dataSddl = "${ownerTag}D:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1200a9;;;BU)"
  if (-not (Test-Path -LiteralPath $PEAR_DATA)) {
    $dataSec = New-Object System.Security.AccessControl.DirectorySecurity
    $dataSec.SetSecurityDescriptorSddlForm($dataSddl)
    [void][System.IO.Directory]::CreateDirectory($PEAR_DATA, $dataSec)
  }
  if (((Get-Item -LiteralPath $PEAR_DATA -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
    throw "refusing reparse point: $PEAR_DATA"
  }
  $assertAdminOwner = {
    param([string]$path)
    $ownerSid = (Get-Acl -LiteralPath $path).GetOwner([System.Security.Principal.SecurityIdentifier]).Value
    if ($ownerSid -ne 'S-1-5-18' -and $ownerSid -ne 'S-1-5-32-544') {
      throw "refusing pre-existing directory not owned by SYSTEM/Administrators: $path (owner=$ownerSid)"
    }
  }
  & $assertAdminOwner $PEAR_DATA
  $dataAcl = New-Object System.Security.AccessControl.DirectorySecurity
  $dataAcl.SetSecurityDescriptorSddlForm($dataSddl)
  Set-Acl -LiteralPath $PEAR_DATA -AclObject $dataAcl
  $profSddl = "${ownerTag}D:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;;0x1200a9;;;$sidStr)"
  $profAcl = New-Object System.Security.AccessControl.DirectorySecurity
  $profAcl.SetSecurityDescriptorSddlForm($profSddl)
  if (-not (Test-Path -LiteralPath $PEAR_PROFILES)) {
    [void][System.IO.Directory]::CreateDirectory($PEAR_PROFILES, $profAcl)
  } else {
    if (((Get-Item -LiteralPath $PEAR_PROFILES -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
      throw "refusing reparse point: $PEAR_PROFILES"
    }
    foreach ($sub in @(Get-ChildItem -LiteralPath $PEAR_PROFILES -Force -Recurse -ErrorAction SilentlyContinue)) {
      if (($sub.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "refusing nested reparse point: $($sub.FullName)"
      }
    }
    & $assertAdminOwner $PEAR_PROFILES
    Set-Acl -LiteralPath $PEAR_PROFILES -AclObject $profAcl
  }

  $boxSddl = "${ownerTag}D:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;;0x1200a9;;;BU)"
  $boxAcl = New-Object System.Security.AccessControl.DirectorySecurity
  $boxAcl.SetSecurityDescriptorSddlForm($boxSddl)
  if (-not (Test-Path -LiteralPath $PEAR_DROPBOX)) {
    [void][System.IO.Directory]::CreateDirectory($PEAR_DROPBOX, $boxAcl)
  } else {
    if (((Get-Item -LiteralPath $PEAR_DROPBOX -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
      throw "refusing reparse point: $PEAR_DROPBOX"
    }
    foreach ($sub in @(Get-ChildItem -LiteralPath $PEAR_DROPBOX -Force -Recurse -ErrorAction SilentlyContinue)) {
      if (($sub.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "refusing nested reparse point: $($sub.FullName)"
      }
    }
    & $assertAdminOwner $PEAR_DROPBOX
    Set-Acl -LiteralPath $PEAR_DROPBOX -AclObject $boxAcl
  }

  if (-not (Test-Path -LiteralPath $PEAR_REG)) { New-Item -Path $PEAR_REG -Force | Out-Null }
  Set-ItemProperty -LiteralPath $PEAR_REG -Name 'DedicatedIdentityEnabled' -Value 1 -Type DWord
  Set-ItemProperty -LiteralPath $PEAR_REG -Name 'DedicatedIdentitySid' -Value $sidStr

  # Grant DCOM local Launch/Activation and Access on ChromiumElevationService
  # AppID for the dedicated batch-logon account (lacks S-1-5-4 INTERACTIVE).
  $appidKey = "HKLM:\SOFTWARE\Classes\AppID\$PEAR_ELEV_CLSID"
  if (-not (Test-Path -LiteralPath $appidKey)) { New-Item -Path $appidKey -Force | Out-Null }
  $launchSd = New-Object System.Security.AccessControl.RawSecurityDescriptor("O:BAG:BAD:(A;;CCDCLCSWRP;;;BA)(A;;CCDCLCSWRP;;;IU)(A;;CCDCLCSWRP;;;SY)(A;;CCDCLCSWRP;;;$sidStr)")
  $launchBytes = New-Object byte[] $launchSd.BinaryLength
  $launchSd.GetBinaryForm($launchBytes, 0)
  Set-ItemProperty -LiteralPath $appidKey -Name 'LaunchPermission' -Value $launchBytes -Type Binary
  $accessSd = New-Object System.Security.AccessControl.RawSecurityDescriptor("O:BAG:BAD:(A;;CCDCLC;;;BA)(A;;CCDCLC;;;IU)(A;;CCDCLC;;;SY)(A;;CCDCLC;;;$sidStr)")
  $accessBytes = New-Object byte[] $accessSd.BinaryLength
  $accessSd.GetBinaryForm($accessBytes, 0)
  Set-ItemProperty -LiteralPath $appidKey -Name 'AccessPermission' -Value $accessBytes -Type Binary
}

function Pear-DisableDedicatedIdentity {
  if (-not (Test-Path -LiteralPath $PEAR_REG)) { New-Item -Path $PEAR_REG -Force | Out-Null }
  Set-ItemProperty -LiteralPath $PEAR_REG -Name 'DedicatedIdentityEnabled' -Value 0 -Type DWord
  $appidKey = "HKLM:\SOFTWARE\Classes\AppID\$PEAR_ELEV_CLSID"
  if (Test-Path -LiteralPath $appidKey) {
    Remove-ItemProperty -LiteralPath $appidKey -Name 'LaunchPermission' -ErrorAction SilentlyContinue
    Remove-ItemProperty -LiteralPath $appidKey -Name 'AccessPermission' -ErrorAction SilentlyContinue
  }
  if (Get-Command Disable-LocalUser -ErrorAction SilentlyContinue) {
    Disable-LocalUser -Name $PEAR_TIER2_USER -ErrorAction SilentlyContinue
  }
}

function Pear-RemoveElevationServiceAndCom {
  if (Get-Command Get-Service -ErrorAction SilentlyContinue) {
    $svc = Get-Service -Name $PEAR_ELEV_SVC -ErrorAction SilentlyContinue
    if ($svc) {
      if ($svc.Status -ne [System.ServiceProcess.ServiceControllerStatus]::Stopped) {
        try {
          $svc.Stop()
          $svc.WaitForStatus([System.ServiceProcess.ServiceControllerStatus]::Stopped, [TimeSpan]::FromSeconds(15))
        } catch { }
      }
      & (Join-Path $env:SystemRoot 'System32\sc.exe') delete $PEAR_ELEV_SVC | Out-Null
    }
  }
  foreach ($k in "HKLM:\SOFTWARE\Classes\CLSID\$PEAR_ELEV_CLSID",
                 "HKLM:\SOFTWARE\Classes\AppID\$PEAR_ELEV_CLSID",
                 "HKLM:\SOFTWARE\Classes\Interface\$PEAR_ELEV_IID",
                 "HKLM:\SOFTWARE\Classes\WOW6432Node\Interface\$PEAR_ELEV_IID",
                 "HKLM:\SOFTWARE\Classes\TypeLib\$PEAR_ELEV_IID") {
    Remove-Item -LiteralPath $k -Recurse -Force -ErrorAction SilentlyContinue
  }
}

function Pear-RemoveManagedPolicies {
  if (-not (Pear-GetRegStr $PEAR_REG 'ExtensionPolicyMode' '')) { return }
  foreach ($sub in $PEAR_POLICY_SUBKEYS) {
    Remove-Item -LiteralPath (Join-Path $PEAR_POLICY $sub) -Recurse -Force -ErrorAction SilentlyContinue
  }
  foreach ($val in $PEAR_POLICY_VALUES) {
    Remove-ItemProperty -LiteralPath $PEAR_POLICY -Name $val -ErrorAction SilentlyContinue
  }
  if (Test-Path -LiteralPath $PEAR_POLICY) {
    $item = Get-Item -LiteralPath $PEAR_POLICY -ErrorAction SilentlyContinue
    if ($item -and $item.SubKeyCount -eq 0 -and $item.ValueCount -eq 0) {
      Remove-Item -LiteralPath $PEAR_POLICY -Force -ErrorAction SilentlyContinue
    }
  }
}

function Pear-NotifyShellAssocChanged {
  try {
    if (-not ('PearmiumShellNotify' -as [type])) {
      Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class PearmiumShellNotify {
  [DllImport("shell32.dll")]
  public static extern void SHChangeNotify(int wEventId, uint uFlags, IntPtr dwItem1, IntPtr dwItem2);
}
'@
    }
    [PearmiumShellNotify]::SHChangeNotify(0x08000000, 0, [IntPtr]::Zero, [IntPtr]::Zero)
  } catch { }
}

function Pear-SetShortcutAppId([string]$lnkPath, [string]$appId) {
  if (-not ('PearmiumShortcutAumid' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class PearmiumShortcutAumid {
  [StructLayout(LayoutKind.Sequential, Pack = 4)]
  struct PROPERTYKEY {
    public Guid fmtid;
    public uint pid;
  }

  [StructLayout(LayoutKind.Explicit, Size = 24)]
  struct PROPVARIANT {
    [FieldOffset(0)] public ushort vt;
    [FieldOffset(8)] public IntPtr ptr;
  }

  [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99")]
  interface IPropertyStore {
    [PreserveSig] int GetCount(out uint cProps);
    [PreserveSig] int GetAt(uint iProp, out PROPERTYKEY pkey);
    [PreserveSig] int GetValue(ref PROPERTYKEY key, out PROPVARIANT pv);
    [PreserveSig] int SetValue(ref PROPERTYKEY key, ref PROPVARIANT propvar);
    [PreserveSig] int Commit();
  }

  [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
  static extern int SHGetPropertyStoreFromParsingName(string path, IntPtr pbc, int flags, ref Guid riid, out IPropertyStore store);

  [DllImport("ole32.dll")]
  static extern int PropVariantClear(ref PROPVARIANT pvar);

  static Guid IID_IPropertyStore = new Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99");
  static PROPERTYKEY PKEY_AppUserModel_ID = new PROPERTYKEY { fmtid = new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3"), pid = 5 };

  public static void Set(string lnkPath, string appId) {
    IPropertyStore ps;
    int hr = SHGetPropertyStoreFromParsingName(lnkPath, IntPtr.Zero, 2, ref IID_IPropertyStore, out ps); // GPS_READWRITE
    if (hr != 0 || ps == null) Marshal.ThrowExceptionForHR(hr != 0 ? hr : -2147467259);
    try {
      var pv = new PROPVARIANT { vt = 31, ptr = Marshal.StringToCoTaskMemUni(appId) }; // VT_LPWSTR
      try {
        Marshal.ThrowExceptionForHR(ps.SetValue(ref PKEY_AppUserModel_ID, ref pv));
        Marshal.ThrowExceptionForHR(ps.Commit());
      } finally {
        PropVariantClear(ref pv);
      }
    } finally {
      Marshal.ReleaseComObject(ps);
    }
  }
}
'@
  }
  [PearmiumShortcutAumid]::Set($lnkPath, $appId)
}

function Pear-GetDefaultBrowserSpec([string]$chromeExe) {
  $appDir = Split-Path -Parent $chromeExe
  $openCmd = '"{0}" --single-argument %1' -f $chromeExe
  $quotedExe = '"{0}"' -f $chromeExe
  $appIcon = '{0},0' -f $chromeExe
  $htmlIcon = '{0},3' -f $chromeExe
  $pdfIcon = '{0},4' -f $chromeExe
  $capRel = "Software\Clients\StartMenuInternet\$PEAR_BASE_APP_NAME\Capabilities"
  $clientSubkey = "SOFTWARE\Clients\StartMenuInternet\$PEAR_BASE_APP_NAME"
  $capSubkey = "$clientSubkey\Capabilities"

  $keys = New-Object System.Collections.Generic.List[object]
  foreach ($p in @(
      @{ id = $PEAR_HTML_PROGID; desc = 'Chromium HTML Document'; icon = $htmlIcon },
      @{ id = $PEAR_PDF_PROGID;  desc = 'Chromium PDF Document';  icon = $pdfIcon })) {
    $base = "SOFTWARE\Classes\$($p.id)"
    [void]$keys.Add([pscustomobject][ordered]@{ Subkey = $base; Values = [ordered]@{ '(default)' = $p.desc; 'AppUserModelId' = $PEAR_BASE_APP_NAME } })
    [void]$keys.Add([pscustomobject][ordered]@{ Subkey = "$base\DefaultIcon"; Values = [ordered]@{ '(default)' = $p.icon } })
    [void]$keys.Add([pscustomobject][ordered]@{ Subkey = "$base\shell\open\command"; Values = [ordered]@{ '(default)' = $openCmd } })
    [void]$keys.Add([pscustomobject][ordered]@{ Subkey = "$base\Application"; Values = [ordered]@{
      'AppUserModelId' = $PEAR_BASE_APP_NAME
      'ApplicationIcon' = $appIcon
      'ApplicationName' = 'Pearmium'
      'ApplicationDescription' = 'Access the Internet'
      'ApplicationCompany' = 'The Chromium Authors'
    } })
  }

  [void]$keys.Add([pscustomobject][ordered]@{ Subkey = $clientSubkey; Values = [ordered]@{ '(default)' = 'Pearmium' } })
  [void]$keys.Add([pscustomobject][ordered]@{ Subkey = "$clientSubkey\shell\open\command"; Values = [ordered]@{ '(default)' = $quotedExe } })
  [void]$keys.Add([pscustomobject][ordered]@{ Subkey = "$clientSubkey\DefaultIcon"; Values = [ordered]@{ '(default)' = $appIcon } })
  [void]$keys.Add([pscustomobject][ordered]@{ Subkey = "$clientSubkey\InstallInfo"; Values = [ordered]@{
    'ReinstallCommand' = ('{0} --make-default-browser' -f $quotedExe)
    'HideIconsCommand' = ('{0} --hide-icons' -f $quotedExe)
    'ShowIconsCommand' = ('{0} --show-icons' -f $quotedExe)
    'IconsVisible' = 1
  } })
  [void]$keys.Add([pscustomobject][ordered]@{ Subkey = $capSubkey; Values = [ordered]@{
    'ApplicationDescription' = "Pearmium is a web browser that runs webpages and applications with lightning speed. It's fast, stable, and easy to use. Browse the web more safely with malware and phishing protection built into Pearmium."
    'ApplicationIcon' = $appIcon
    'ApplicationName' = 'Pearmium'
  } })
  [void]$keys.Add([pscustomobject][ordered]@{ Subkey = "$capSubkey\Startmenu"; Values = [ordered]@{ 'StartMenuInternet' = $PEAR_BASE_APP_NAME } })

  $fileAssoc = [ordered]@{}
  foreach ($ext in $PEAR_FILE_EXTS) { $fileAssoc[$ext] = $PEAR_HTML_PROGID }
  $fileAssoc['.pdf'] = $PEAR_PDF_PROGID
  [void]$keys.Add([pscustomobject][ordered]@{ Subkey = "$capSubkey\FileAssociations"; Values = $fileAssoc })

  $urlAssoc = [ordered]@{}
  foreach ($scheme in $PEAR_URL_SCHEMES) { $urlAssoc[$scheme] = $PEAR_HTML_PROGID }
  [void]$keys.Add([pscustomobject][ordered]@{ Subkey = "$capSubkey\URLAssociations"; Values = $urlAssoc })

  [void]$keys.Add([pscustomobject][ordered]@{ Subkey = 'SOFTWARE\RegisteredApplications'; Values = [ordered]@{ $PEAR_BASE_APP_NAME = $capRel } })
  [void]$keys.Add([pscustomobject][ordered]@{ Subkey = 'SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\chrome.exe'; Values = [ordered]@{ '(default)' = $chromeExe; 'Path' = $appDir } })

  $directBase = "SOFTWARE\Classes\$PEAR_DIRECT_SCHEME"
  [void]$keys.Add([pscustomobject][ordered]@{ Subkey = $directBase; Values = [ordered]@{ '(default)' = "URL:$PEAR_DIRECT_SCHEME"; 'URL Protocol' = '' } })
  [void]$keys.Add([pscustomobject][ordered]@{ Subkey = "$directBase\shell\open\command"; Values = [ordered]@{ '(default)' = $openCmd } })

  foreach ($ext in $PEAR_FILE_EXTS) {
    [void]$keys.Add([pscustomobject][ordered]@{ Subkey = "SOFTWARE\Classes\$ext\OpenWithProgids"; Values = [ordered]@{ $PEAR_HTML_PROGID = '' } })
  }
  [void]$keys.Add([pscustomobject][ordered]@{ Subkey = 'SOFTWARE\Classes\.pdf\OpenWithProgids'; Values = [ordered]@{ $PEAR_PDF_PROGID = '' } })

  return [pscustomobject][ordered]@{
    ChromeExe = $chromeExe
    OpenCmd = $openCmd
    QuotedExe = $quotedExe
    CapRel = $capRel
    Keys = @($keys.ToArray())
  }
}

function Pear-SetHklmValues([Microsoft.Win32.RegistryKey]$hklm, [string]$subkey, [System.Collections.IDictionary]$values) {
  $k = $hklm.CreateSubKey($subkey)
  try {
    foreach ($name in $values.Keys) {
      $v = $values[$name]
      $regName = if ($name -eq '(default)') { '' } else { [string]$name }
      if ($v -is [int] -or $v -is [uint32]) {
        $k.SetValue($regName, [int]$v, [Microsoft.Win32.RegistryValueKind]::DWord)
      } else {
        $k.SetValue($regName, [string]$v, [Microsoft.Win32.RegistryValueKind]::String)
      }
    }
  } finally {
    $k.Close()
  }
}

function Pear-GetHklmDefault([Microsoft.Win32.RegistryKey]$hklm, [string]$subkey) {
  $k = $hklm.OpenSubKey($subkey, $false)
  if (-not $k) { return $null }
  try { return $k.GetValue('') } finally { $k.Close() }
}

function Pear-DeleteHklmTree([Microsoft.Win32.RegistryKey]$hklm, [string]$subkey) {
  $k = $hklm.OpenSubKey($subkey, $false)
  if ($k) {
    $k.Close()
    $hklm.DeleteSubKeyTree($subkey)
  }
}

function Pear-CleanupStrayDoubleSoftwareKey([Microsoft.Win32.RegistryKey]$hklm) {
  $bad = "SOFTWARE\Software\Clients\StartMenuInternet\$PEAR_BASE_APP_NAME"
  Pear-DeleteHklmTree $hklm $bad
  foreach ($parent in 'SOFTWARE\Software\Clients\StartMenuInternet', 'SOFTWARE\Software\Clients', 'SOFTWARE\Software') {
    $k = $hklm.OpenSubKey($parent, $false)
    if ($k) {
      $empty = ($k.SubKeyCount -eq 0 -and $k.ValueCount -eq 0)
      $k.Close()
      if ($empty) { $hklm.DeleteSubKey($parent, $false) }
    }
  }
}

function Pear-RegisterBrowser {
  $chromeExe = Join-Path $PEAR_APP 'chrome.exe'
  if (-not (Test-Path -LiteralPath $chromeExe)) { return }
  $spec = Pear-GetDefaultBrowserSpec $chromeExe
  $hklm = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
  try {
    foreach ($entry in $spec.Keys) {
      Pear-SetHklmValues $hklm $entry.Subkey $entry.Values
    }
    Pear-CleanupStrayDoubleSoftwareKey $hklm
    $pdfOw = $hklm.OpenSubKey('SOFTWARE\Classes\.pdf\OpenWithProgids', $true)
    if ($pdfOw) {
      try { $pdfOw.DeleteValue($PEAR_HTML_PROGID, $false) } finally { $pdfOw.Close() }
    }
  } finally {
    $hklm.Close()
  }
  if (-not (Test-Path -LiteralPath $PEAR_REG)) { New-Item -Path $PEAR_REG -Force | Out-Null }
  Set-ItemProperty -LiteralPath $PEAR_REG -Name 'ShellRegVersion' -Value $PEAR_SHELL_REG_VERSION -Type DWord
  if (Test-Path -LiteralPath $PEAR_UNINST) {
    $v = (Get-Item -LiteralPath $chromeExe).VersionInfo.FileVersion
    if ($v) { Set-ItemProperty -LiteralPath $PEAR_UNINST -Name DisplayVersion -Value $v }
  }
  Pear-NotifyShellAssocChanged
}

function Pear-UnregisterBrowser {
  $chromeExe = Join-Path $PEAR_APP 'chrome.exe'
  $spec = Pear-GetDefaultBrowserSpec $chromeExe
  $hklm = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
  try {
    $regAppKey = $hklm.OpenSubKey('SOFTWARE\RegisteredApplications', $true)
    if ($regAppKey) {
      try {
        if ([string]($regAppKey.GetValue($PEAR_BASE_APP_NAME)) -ieq $spec.CapRel) {
          $regAppKey.DeleteValue($PEAR_BASE_APP_NAME, $false)
        }
      } finally { $regAppKey.Close() }
    }
    $clientSub = "SOFTWARE\Clients\StartMenuInternet\$PEAR_BASE_APP_NAME"
    $clientCmd = Pear-GetHklmDefault $hklm "$clientSub\shell\open\command"
    if ($null -eq $clientCmd -or [string]$clientCmd -ieq $spec.QuotedExe -or [string]$clientCmd -ieq $spec.OpenCmd) {
      Pear-DeleteHklmTree $hklm $clientSub
    }
    $htmCmd = Pear-GetHklmDefault $hklm "SOFTWARE\Classes\$PEAR_HTML_PROGID\shell\open\command"
    $htmOurs = ($null -eq $htmCmd -or [string]$htmCmd -ieq $spec.OpenCmd)
    $pdfCmd = Pear-GetHklmDefault $hklm "SOFTWARE\Classes\$PEAR_PDF_PROGID\shell\open\command"
    $pdfOurs = ($null -eq $pdfCmd -or [string]$pdfCmd -ieq $spec.OpenCmd)
    if ($htmOurs) { Pear-DeleteHklmTree $hklm "SOFTWARE\Classes\$PEAR_HTML_PROGID" }
    if ($pdfOurs) { Pear-DeleteHklmTree $hklm "SOFTWARE\Classes\$PEAR_PDF_PROGID" }
    $directCmd = Pear-GetHklmDefault $hklm "SOFTWARE\Classes\$PEAR_DIRECT_SCHEME\shell\open\command"
    if ($null -eq $directCmd -or [string]$directCmd -ieq $spec.OpenCmd) {
      Pear-DeleteHklmTree $hklm "SOFTWARE\Classes\$PEAR_DIRECT_SCHEME"
    }
    $appPathSub = 'SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\chrome.exe'
    $appPathVal = Pear-GetHklmDefault $hklm $appPathSub
    if ($null -ne $appPathVal -and [string]$appPathVal -ieq $chromeExe) {
      Pear-DeleteHklmTree $hklm $appPathSub
    }
      if ($htmOurs) {
        foreach ($ext in $PEAR_FILE_EXTS) {
          $ow = $hklm.OpenSubKey("SOFTWARE\Classes\$ext\OpenWithProgids", $true)
          if ($ow) { try { $ow.DeleteValue($PEAR_HTML_PROGID, $false) } finally { $ow.Close() } }
        }
      }
      $owPdf = $hklm.OpenSubKey('SOFTWARE\Classes\.pdf\OpenWithProgids', $true)
      if ($owPdf) {
        try {
          if ($pdfOurs) { $owPdf.DeleteValue($PEAR_PDF_PROGID, $false) }
          if ($htmOurs) { $owPdf.DeleteValue($PEAR_HTML_PROGID, $false) }
        } finally { $owPdf.Close() }
      }
      Pear-CleanupStrayDoubleSoftwareKey $hklm
    } finally {
    $hklm.Close()
  }
  Pear-NotifyShellAssocChanged
}

$hasPolicyMutation = $LockExtensions -or $UnlockExtensions -or $ResetExtensions -or
                     $AllowUnsafeFlags -or $DenyUnsafeFlags -or
                     $EnableProcessIsolation -or $DisableProcessIsolation -or
                     $EnableDedicatedIdentity -or $DisableDedicatedIdentity -or
                     $LockProxy -or $AllowSystemProxy -or
                     (@($AllowExtensions).Count -gt 0) -or (@($RemoveAllowedExtensions).Count -gt 0)

# Read-only status works without elevation.
if ($ShowPolicy -and -not $Uninstall -and -not $RegisterBrowser -and -not $EnsurePolicies -and -not $hasPolicyMutation) {
  Pear-ShowPolicy
  exit 0
}

# ------------------------------------------------------------- elevation
$id = [Security.Principal.WindowsIdentity]::GetCurrent()
$me = New-Object Security.Principal.WindowsPrincipal $id
$isElevated = ($id.User -and $id.User.Value -eq 'S-1-5-18') -or $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isElevated) {
  $quoteArg = {
    param([string]$v)
    if ($v -match '[\r\n\0]') { throw 'invalid control character in argument' }
    # Escape backslashes before quotes and trailing backslashes per Win32 CommandLineToArgvW.
    $esc = [regex]::Replace($v, '(\\+)"', '$1$1\"')
    $esc = [regex]::Replace($esc, '(?<!\\)"', '\"')
    $esc = [regex]::Replace($esc, '(\\+)$', '$1$1')
    return ('"{0}"' -f $esc)
  }
  $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (& $quoteArg $PSCommandPath))
  if ($Uninstall) { $a += '-Uninstall' }
  if ($RegisterBrowser) { $a += '-RegisterBrowser' }
  if ($EnsurePolicies) { $a += '-EnsurePolicies' }
  if ($Cpu) { $a += @('-Cpu', $Cpu) }
  if ($BaseUrl) { $a += @('-BaseUrl', (& $quoteArg $BaseUrl)) }
  if (@($AllowExtensions).Count -gt 0) { $a += @('-AllowExtensions', (& $quoteArg ($AllowExtensions -join ','))) }
  if (@($RemoveAllowedExtensions).Count -gt 0) { $a += @('-RemoveAllowedExtensions', (& $quoteArg ($RemoveAllowedExtensions -join ','))) }
  if ($LockExtensions) { $a += '-LockExtensions' }
  if ($UnlockExtensions) { $a += '-UnlockExtensions' }
  if ($ResetExtensions) { $a += '-ResetExtensions' }
  if ($AllowUnsafeFlags) { $a += '-AllowUnsafeFlags' }
  if ($DenyUnsafeFlags) { $a += '-DenyUnsafeFlags' }
  if ($EnableProcessIsolation) { $a += '-EnableProcessIsolation' }
  if ($DisableProcessIsolation) { $a += '-DisableProcessIsolation' }
  if ($EnableDedicatedIdentity) { $a += '-EnableDedicatedIdentity' }
  if ($DisableDedicatedIdentity) { $a += '-DisableDedicatedIdentity' }
  if ($RemoveDedicatedAccount) { $a += '-RemoveDedicatedAccount' }
  if ($LockProxy) { $a += '-LockProxy' }
  if ($AllowSystemProxy) { $a += '-AllowSystemProxy' }
  if ($ShowPolicy) { $a += '-ShowPolicy' }
  if ($NoPause) { $a += '-NoPause' }
  try { Start-Process -FilePath $PEAR_PS -Verb RunAs -ArgumentList $a } catch {
    Write-Host 'Pearmium needs administrator rights for this action, and they were not granted.'
    Pear-Done 1
  }
  exit 0
}

function Pear-BrowserRunning {
  $prefix = $PEAR_APP + '\'
  @(Get-Process -Name chrome -ErrorAction SilentlyContinue | Where-Object {
      $pp = $null; try { $pp = $_.Path } catch { }
      $pp -and $pp.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)
    }).Count -gt 0
}

function Pear-X([string]$s) { [Security.SecurityElement]::Escape($s) }

function Pear-TaskXml([string]$desc, [string]$principal, [string]$triggers, [string]$command, [string]$arguments, [string]$limit) {
@"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Author>Pearmium</Author>
    <Description>$(Pear-X $desc)</Description>
    <SecurityDescriptor>$PEAR_TASK_SDDL</SecurityDescriptor>
  </RegistrationInfo>
  <Triggers>$triggers</Triggers>
  <Principals><Principal id="Author">$principal</Principal></Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <StartWhenAvailable>true</StartWhenAvailable>
    <ExecutionTimeLimit>$limit</ExecutionTimeLimit>
    <Enabled>true</Enabled>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>$(Pear-X $command)</Command>
      <Arguments>$(Pear-X $arguments)</Arguments>
    </Exec>
  </Actions>
</Task>
"@
}

function Pear-RemoveTasks {
  foreach ($t in 'Pearmium Updater', 'Pearmium Notifier') {
    Unregister-ScheduledTask -TaskPath '\Pearmium\' -TaskName $t -Confirm:$false -ErrorAction SilentlyContinue
  }
}

# ------------------------------------------------------- policy-only action
if ($hasPolicyMutation -and -not $Uninstall -and -not $RegisterBrowser -and -not $EnsurePolicies -and -not $Cpu -and -not $BaseUrl -and (Test-Path -LiteralPath $PEAR_APP)) {
  try {
    if ($LockExtensions -and $UnlockExtensions) { throw 'cannot combine -LockExtensions and -UnlockExtensions' }
    if ($AllowUnsafeFlags -and $DenyUnsafeFlags) { throw 'cannot combine -AllowUnsafeFlags and -DenyUnsafeFlags' }
    if ($EnableProcessIsolation -and $DisableProcessIsolation) { throw 'cannot combine -EnableProcessIsolation and -DisableProcessIsolation' }
    if ($EnableDedicatedIdentity -and $DisableDedicatedIdentity) { throw 'cannot combine -EnableDedicatedIdentity and -DisableDedicatedIdentity' }
    if ($LockProxy -and $AllowSystemProxy) { throw 'cannot combine -LockProxy and -AllowSystemProxy' }

    $currentMode = Pear-GetRegStr $PEAR_REG 'ExtensionPolicyMode' 'locked'
    if ($UnlockExtensions) { $currentMode = 'unlocked' }
    elseif ($LockExtensions) { $currentMode = 'locked' }

    $ids = New-Object System.Collections.Generic.List[string]
    if (-not $ResetExtensions) {
      foreach ($existing in @(Pear-ReadAllowedExtensions)) { [void]$ids.Add($existing) }
    }
    foreach ($addId in @(Pear-NormalizeExtensionIds $AllowExtensions)) {
      if (-not $ids.Contains($addId)) { [void]$ids.Add($addId) }
    }
    foreach ($rmId in @(Pear-NormalizeExtensionIds $RemoveAllowedExtensions)) {
      [void]$ids.Remove($rmId)
    }

    $unsafe = $null
    if ($AllowUnsafeFlags) { $unsafe = 1 }
    elseif ($DenyUnsafeFlags) { $unsafe = 0 }

    $iso = $null
    if ($EnableProcessIsolation) { $iso = 1 }
    elseif ($DisableProcessIsolation) { $iso = 0 }

    $pm = ''
    if ($LockProxy) { $pm = 'direct' }
    elseif ($AllowSystemProxy) { $pm = 'system' }

    Pear-ApplyPolicies $currentMode @($ids.ToArray()) $unsafe $iso $pm
    if ($EnableDedicatedIdentity) { Pear-EnableDedicatedIdentity }
    elseif ($DisableDedicatedIdentity) { Pear-DisableDedicatedIdentity }
    Pear-ShowPolicy
    Write-Host 'Restart Pearmium (or open chrome://policy and click Reload policies) for changes to take effect.'
    Pear-Done 0
  } catch {
    Write-Host "POLICY UPDATE FAILED: $($_.Exception.Message)"
    Pear-Done 1
  }
}

# -------------------------------------------------------------- uninstall
if ($Uninstall) {
  if (Pear-BrowserRunning) { Write-Host 'Close Pearmium first, then run this again.'; Pear-Done 1 }
  Set-Location $env:SystemRoot
  Pear-RemoveTasks
  Pear-RemoveElevationServiceAndCom
  Pear-UnregisterBrowser
  Pear-RemoveManagedPolicies
  $t2User = Get-LocalUser -Name $PEAR_TIER2_USER -ErrorAction SilentlyContinue
  if ($t2User) {
    try { Disable-LocalUser -Name $PEAR_TIER2_USER -ErrorAction SilentlyContinue } catch { }
    if ($RemoveDedicatedAccount) {
      try {
        Pear-EnsureLsaHelperType
        [PearmiumLsaHelper]::DeleteSecret($PEAR_TIER2_LSA_SECRET)
      } catch { }
      try { Remove-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon\SpecialAccounts\UserList' -Name $PEAR_TIER2_USER -ErrorAction SilentlyContinue } catch { }
      try { Remove-LocalUser -Name $PEAR_TIER2_USER -ErrorAction SilentlyContinue } catch { }
      Write-Host "Removed dedicated account $PEAR_TIER2_USER."
    } else {
      Write-Host "Disabled dedicated account $PEAR_TIER2_USER (pass -RemoveDedicatedAccount to delete it and its LSA secret)."
    }
  }
  if (Get-Command -Name 'Get-MpPreference' -ErrorAction SilentlyContinue) {
    try {
      $mp = Get-MpPreference -ErrorAction Stop
      $rootNorm = $PEAR_DATA.TrimEnd('\')
      $rootPrefix = $rootNorm + '\'
      if ($mp.ControlledFolderAccessProtectedFolders) {
        foreach ($f in @($mp.ControlledFolderAccessProtectedFolders)) {
          $fn = ([string]$f).TrimEnd('\')
          if ($fn -ieq $rootNorm -or $fn.StartsWith($rootPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
            try { Remove-MpPreference -ControlledFolderAccessProtectedFolders $f -ErrorAction Stop } catch { }
          }
        }
      }
      if ($mp.ControlledFolderAccessAllowedApplications) {
        $pearPrefix = $PEAR_INSTALL.TrimEnd('\') + '\'
        foreach ($a in @($mp.ControlledFolderAccessAllowedApplications)) {
          if (([string]$a).StartsWith($pearPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
            try { Remove-MpPreference -ControlledFolderAccessAllowedApplications $a -ErrorAction Stop } catch { }
          }
        }
      }
    } catch { }
  }
  foreach ($l in $PEAR_LNK) { Remove-Item -LiteralPath $l -Force -ErrorAction SilentlyContinue }
  Remove-Item -LiteralPath $PEAR_MANAGER_LNK -Force -ErrorAction SilentlyContinue
  foreach ($k in $PEAR_UNINST, $PEAR_REG, 'HKLM:\SOFTWARE\Classes\pearmium-update') { Remove-Item -LiteralPath $k -Recurse -Force -ErrorAction SilentlyContinue }
  foreach ($d in $PEAR_INSTALL, (Join-Path $env:SystemRoot 'Temp\Pearmium')) {
    if (-not (Test-Path -LiteralPath $d)) { continue }
    $item = Get-Item -LiteralPath $d -Force -ErrorAction SilentlyContinue
    if ($item -and (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
      Write-Host "WARN: refusing to recursively delete reparse point: $d"
      continue
    }
    $hasReparse = $false
    foreach ($sub in @(Get-ChildItem -LiteralPath $d -Force -Recurse -ErrorAction SilentlyContinue)) {
      if (($sub.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { $hasReparse = $true; break }
    }
    if ($hasReparse) {
      Write-Host "WARN: refusing to recursively delete directory containing reparse point: $d"
      continue
    }
    Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue
  }
  if (Test-Path -LiteralPath $PEAR_DATA) {
    # Preserve Tier 2 Profiles\ and Dropbox\ directories on uninstall.
    foreach ($child in @(Get-ChildItem -LiteralPath $PEAR_DATA -Force -ErrorAction SilentlyContinue)) {
      if ($child.Name -in @('Profiles', 'Dropbox')) { continue }
      if (($child.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
      $childHasReparse = $false
      if ($child.PSIsContainer) {
        foreach ($sub in @(Get-ChildItem -LiteralPath $child.FullName -Force -Recurse -ErrorAction SilentlyContinue)) {
          if (($sub.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { $childHasReparse = $true; break }
        }
      }
      if ($childHasReparse) {
        Write-Host "WARN: refusing to recursively delete data child containing reparse point: $($child.FullName)"
        continue
      }
      Remove-Item -LiteralPath $child.FullName -Recurse -Force -ErrorAction SilentlyContinue
    }
  }
  Write-Host 'Pearmium is uninstalled. Profiles in %LOCALAPPDATA%\Chromium\User Data and C:\ProgramData\Pearmium\{Profiles,Dropbox} were left alone.'
  Pear-Done 0
}

# ------------------------------------------------------- register-browser
if ($RegisterBrowser) {
  try {
    $exe = Join-Path $PEAR_APP 'chrome.exe'
    if (-not (Test-Path -LiteralPath $exe)) { throw "chrome.exe not found under $PEAR_APP" }
    Pear-RegisterBrowser
    Pear-Done 0
  } catch {
    Write-Host "REGISTER FAILED: $($_.Exception.Message)"
    Pear-Done 1
  }
}

# -------------------------------------------------------- ensure-policies
if ($EnsurePolicies) {
  try {
    $mode = Pear-GetRegStr $PEAR_REG 'ExtensionPolicyMode' 'locked'
    $ids = @(Pear-ReadAllowedExtensions)
    $unsafe = if ((Pear-GetRegStr $PEAR_REG 'AllowUnsafeFlags' '') -eq '') { 0 } else { $null }
    $iso = if ((Pear-GetRegStr $PEAR_REG 'ProcessIsolationEnabled' '') -eq '') { 1 } else { $null }
    $pm = if ((Pear-GetRegStr $PEAR_REG 'ProxyMode' '') -eq '') { 'direct' } else { '' }
    Pear-ApplyPolicies $mode $ids $unsafe $iso $pm
    Pear-Done 0
  } catch {
    Write-Host "POLICY INIT FAILED: $($_.Exception.Message)"
    Pear-Done 1
  }
}

# ---------------------------------------------------------------- install
try {
  if ($LockExtensions -and $UnlockExtensions) { throw 'cannot combine -LockExtensions and -UnlockExtensions' }
  if ($AllowUnsafeFlags -and $DenyUnsafeFlags) { throw 'cannot combine -AllowUnsafeFlags and -DenyUnsafeFlags' }
  if ($EnableProcessIsolation -and $DisableProcessIsolation) { throw 'cannot combine -EnableProcessIsolation and -DisableProcessIsolation' }
  if ($EnableDedicatedIdentity -and $DisableDedicatedIdentity) { throw 'cannot combine -EnableDedicatedIdentity and -DisableDedicatedIdentity' }
  if ($LockProxy -and $AllowSystemProxy) { throw 'cannot combine -LockProxy and -AllowSystemProxy' }

  if (-not $Cpu) {
    $top = Split-Path -Leaf (Split-Path -Parent $PSScriptRoot)
    if ($top -match '-win-(x64|arm64)$') { $Cpu = $Matches[1] } else { $Cpu = 'x64' }
  }
  Write-Host "Installing the Pearmium updater ($Cpu)..."

  foreach ($checkDir in @($PEAR_INSTALL, $PEAR_UPD)) {
    if (-not (Test-Path -LiteralPath $checkDir)) {
      New-Item -ItemType Directory -Path $checkDir -Force | Out-Null
    }
    if (((Get-Item -LiteralPath $checkDir -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
      throw "refusing to use reparse point/junction: $checkDir"
    }
    $dirOwner = (Get-Acl -LiteralPath $checkDir).GetOwner([System.Security.Principal.SecurityIdentifier]).Value
    if ($dirOwner -ne 'S-1-5-18' -and $dirOwner -ne 'S-1-5-32-544') {
      throw "refusing install directory not owned by SYSTEM/Administrators: $checkDir (owner=$dirOwner)"
    }
  }
  foreach ($f in 'pear-updater.ps1', 'pear-notify.ps1', 'pear-manager.ps1', 'install.ps1', 'pear-launch.exe') {
    $src = Join-Path $PSScriptRoot $f
    $dst = Join-Path $PEAR_UPD $f
    if (-not (Test-Path -LiteralPath $src)) {
      if (Test-Path -LiteralPath $dst) { continue }
      throw "missing required updater file: $src"
    }
    if ($src -ne $dst) {
      try {
        Copy-Item -LiteralPath $src -Destination $dst -Force
      } catch {
        # A running Pearmium task keeps pear-launch.exe's image mapped. Windows
        # allows renaming a running image, so move it aside and copy in the new
        # one; the sidecar is swept by the updater on its next run.
        if (-not (Test-Path -LiteralPath $dst)) { throw }
        $aside = '{0}.pear-old-{1}-{2}' -f $dst, [DateTime]::UtcNow.ToString('yyyyMMddHHmmssfff'), ([guid]::NewGuid().ToString('N').Substring(0, 8))
        Move-Item -LiteralPath $dst -Destination $aside -Force
        try { Copy-Item -LiteralPath $src -Destination $dst -Force }
        catch { Move-Item -LiteralPath $aside -Destination $dst -Force; throw }
        try { Remove-Item -LiteralPath $aside -Force } catch { }
      }
    }
    Unblock-File -LiteralPath $dst
  }

  if (-not (Test-Path -LiteralPath $PEAR_REG)) { New-Item -Path $PEAR_REG -Force | Out-Null }
  Set-ItemProperty -LiteralPath $PEAR_REG -Name Cpu -Value $Cpu
  if ($BaseUrl) {
    $normBase = $BaseUrl.TrimEnd('/')
    if ($normBase -notmatch '^https://[A-Za-z0-9.-]+(:[0-9]+)?$') {
      throw "invalid BaseUrl '$BaseUrl' (must be https://host[:port])"
    }
    Set-ItemProperty -LiteralPath $PEAR_REG -Name BaseUrl -Value $normBase
  }

  # Preserve admin's existing HKLM policy choices on reinstall, or initialize locked-down defaults.
  $mode = Pear-GetRegStr $PEAR_REG 'ExtensionPolicyMode' ''
  if ($UnlockExtensions) { $mode = 'unlocked' }
  elseif ($LockExtensions -or -not $mode) { $mode = 'locked' }

  $ids = New-Object System.Collections.Generic.List[string]
  if (-not $ResetExtensions) {
    foreach ($existing in @(Pear-ReadAllowedExtensions)) { [void]$ids.Add($existing) }
  }
  foreach ($addId in @(Pear-NormalizeExtensionIds $AllowExtensions)) {
    if (-not $ids.Contains($addId)) { [void]$ids.Add($addId) }
  }
  foreach ($rmId in @(Pear-NormalizeExtensionIds $RemoveAllowedExtensions)) {
    [void]$ids.Remove($rmId)
  }
  $unsafe = $null
  if ($AllowUnsafeFlags) { $unsafe = 1 }
  elseif ($DenyUnsafeFlags) { $unsafe = 0 }
  elseif ((Pear-GetRegStr $PEAR_REG 'AllowUnsafeFlags' '') -eq '') { $unsafe = 0 }

  $iso = $null
  if ($EnableProcessIsolation) { $iso = 1 }
  elseif ($DisableProcessIsolation) { $iso = 0 }
  elseif ((Pear-GetRegStr $PEAR_REG 'ProcessIsolationEnabled' '') -eq '') { $iso = 1 }

  $pm = ''
  if ($LockProxy) { $pm = 'direct' }
  elseif ($AllowSystemProxy) { $pm = 'system' }
  elseif ((Pear-GetRegStr $PEAR_REG 'ProxyMode' '') -eq '') { $pm = 'direct' }

  Pear-ApplyPolicies $mode @($ids.ToArray()) $unsafe $iso $pm
  if ($EnableDedicatedIdentity) { Pear-EnableDedicatedIdentity }
  elseif ($DisableDedicatedIdentity) { Pear-DisableDedicatedIdentity }

  $upd = Join-Path $PEAR_UPD 'pear-updater.ps1'
  $ntf = Join-Path $PEAR_UPD 'pear-notify.ps1'
  $launch = Join-Path $PEAR_UPD 'pear-launch.exe'
  # Register pearmium-update: in HKLM (admin-only) so user malware cannot
  # silently swap the notification activation handler via HKCU creation.
  if (Test-Path -LiteralPath $launch) {
    $protoKey = 'HKLM:\SOFTWARE\Classes\pearmium-update'
    if (-not (Test-Path -LiteralPath "$protoKey\shell\open\command")) {
      New-Item -Path "$protoKey\shell\open\command" -Force | Out-Null
    }
    Set-ItemProperty -LiteralPath $protoKey -Name '(default)' -Value 'URL:Pearmium Updater'
    Set-ItemProperty -LiteralPath $protoKey -Name 'URL Protocol' -Value ''
    Set-ItemProperty -LiteralPath "$protoKey\shell\open\command" -Name '(default)' -Value ('"{0}" "%1"' -f $launch)
  }
  # No <Duration> under <Repetition>: repeat indefinitely.
  # Scheduled tasks use GUI-subsystem pear-launch.exe so background checks never flash a PowerShell console.
  $xu = Pear-TaskXml 'Keeps Pearmium up to date. Every update is verified against the Pearmium signing key before it is installed.' `
    '<UserId>S-1-5-18</UserId><RunLevel>HighestAvailable</RunLevel>' `
    ('<BootTrigger><Delay>PT2M</Delay><Enabled>true</Enabled></BootTrigger>' +
     '<TimeTrigger><StartBoundary>2026-01-01T00:00:00</StartBoundary><Repetition><Interval>PT15M</Interval>' +
     '<StopAtDurationEnd>false</StopAtDurationEnd></Repetition><Enabled>true</Enabled></TimeTrigger>') `
    $launch 'updater' 'PT2H'
  $xn = Pear-TaskXml 'Tells you when a Pearmium update is ready, and restarts Pearmium to install it when you ask.' `
    '<GroupId>S-1-5-32-545</GroupId><RunLevel>LeastPrivilege</RunLevel>' `
    ('<LogonTrigger><Enabled>true</Enabled></LogonTrigger>' +
     '<TimeTrigger><StartBoundary>2026-01-01T00:00:00</StartBoundary><Repetition><Interval>PT1H</Interval>' +
     '<StopAtDurationEnd>false</StopAtDurationEnd></Repetition><Enabled>true</Enabled></TimeTrigger>') `
    $launch 'check' 'PT30M'
  Pear-RemoveTasks
  Register-ScheduledTask -TaskPath '\Pearmium\' -TaskName 'Pearmium Updater' -Xml $xu | Out-Null
  Register-ScheduledTask -TaskPath '\Pearmium\' -TaskName 'Pearmium Notifier' -Xml $xn | Out-Null
  # Applied again explicitly: whether RegisterTask honours the XML element is not
  # something to depend on.
  $svc = New-Object -ComObject Schedule.Service
  $svc.Connect()
  $folder = $svc.GetFolder('\Pearmium')
  try { $folder.SetSecurityDescriptor($PEAR_TASK_SDDL, 0) } catch { }
  $folder.GetTask('Pearmium Updater').SetSecurityDescriptor($PEAR_TASK_SDDL, 0)
  $folder.GetTask('Pearmium Notifier').SetSecurityDescriptor($PEAR_TASK_SDDL, 0)

  Write-Host 'Downloading and verifying Pearmium (about 200 MB)...'
  & $PEAR_PS -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $upd -Force -Trigger install | Out-Host
  $rc = $LASTEXITCODE
  $state = $null
  try { $state = Get-Content -LiteralPath (Join-Path $PEAR_DATA 'state.json') -Raw | ConvertFrom-Json } catch { }

  if (Test-Path -LiteralPath (Join-Path $PEAR_APP 'chrome.exe')) {
    $chromeExe = Join-Path $PEAR_APP 'chrome.exe'
    $sh = New-Object -ComObject WScript.Shell
    foreach ($l in $PEAR_LNK) {
      $s = $sh.CreateShortcut($l)
      $s.TargetPath = $chromeExe
      $s.WorkingDirectory = $PEAR_APP
      $s.IconLocation = "$chromeExe,0"
      $s.Description = 'Pearmium'
      $s.Save()
      try { Pear-SetShortcutAppId $l $PEAR_BROWSER_AUMID } catch { }
    }
    $mgrScript = Join-Path $PEAR_UPD 'pear-manager.ps1'
    if (Test-Path -LiteralPath $mgrScript) {
      $ms = $sh.CreateShortcut($PEAR_MANAGER_LNK)
      $ms.TargetPath = $PEAR_PS
      $ms.Arguments = ('-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $mgrScript)
      $ms.WorkingDirectory = $PEAR_UPD
      $ms.IconLocation = "$chromeExe,0"
      $ms.Description = 'Pearmium Manager'
      $ms.Save()
    }
    if (-not (Test-Path -LiteralPath $PEAR_UNINST)) { New-Item -Path $PEAR_UNINST -Force | Out-Null }
    $v = (Get-Item -LiteralPath (Join-Path $PEAR_APP 'chrome.exe')).VersionInfo.FileVersion
    $props = @{
      DisplayName = 'Pearmium'; DisplayVersion = $v; Publisher = 'Pearmium'
      DisplayIcon = (Join-Path $PEAR_APP 'chrome.exe'); InstallLocation = $PEAR_INSTALL
      UninstallString = ('"{0}" -NoProfile -ExecutionPolicy Bypass -File "{1}" -Uninstall' -f $PEAR_PS, (Join-Path $PEAR_UPD 'install.ps1'))
    }
    foreach ($k in $props.Keys) { Set-ItemProperty -LiteralPath $PEAR_UNINST -Name $k -Value $props[$k] }
    foreach ($k in 'NoModify', 'NoRepair') { Set-ItemProperty -LiteralPath $PEAR_UNINST -Name $k -Value 1 -Type DWord }
    Pear-RegisterBrowser
  }
  Start-ScheduledTask -TaskPath '\Pearmium\' -TaskName 'Pearmium Notifier' -ErrorAction SilentlyContinue

  Write-Host ''
  $stName = if ($state -and $state.PSObject.Properties['state']) { $state.state } else { $null }
  if ($stName -in @('installed', 'current')) {
    Write-Host "Pearmium $($state.installed) is installed, and keeps itself up to date."
    Pear-Done 0
  } elseif ($stName -eq 'update-ready') {
    Write-Host "Pearmium $($state.staged) is downloaded and verified. Close Pearmium and it installs within 15 minutes."
    Pear-Done 0
  }
  $why = 'see C:\ProgramData\Pearmium\updater.log'
  if ($state -and $state.PSObject.Properties['failure'] -and $state.failure) { $why = $state.failure.reason }
  elseif ($state -and $state.PSObject.Properties['last_error'] -and $state.last_error) { $why = "$($state.last_error) - it retries every hour" }
  Write-Host "The updater is installed, but Pearmium itself is not yet: $why (exit $rc)"
  Pear-Done 1
} catch {
  Write-Host "INSTALL FAILED: $($_.Exception.Message)"
  Pear-Done 1
}
