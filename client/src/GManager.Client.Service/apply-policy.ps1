param(
    [ValidateSet('Apply','Suspend','Remove','Desktop','Reconcile','EnableStrict')][string]$Action='Apply',
    [Parameter(Mandatory=$true)][string]$StateDirectory,
    [switch]$VerifyEnforcement,
    [guid]$ProbeRunId=[guid]::Empty,
    [long]$DeadlineUtcTicks
)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'windows-enforcement.ps1')
if(![Security.Principal.WindowsIdentity]::GetCurrent().IsSystem){throw 'Windows politika zahteva LocalSystem.'}
$expected=Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'GManager\Client'
$probe=Join-Path (Split-Path $expected -Parent) 'CspProbe'
if([IO.Path]::GetFullPath($StateDirectory).TrimEnd('\') -notin @($expected,$probe)){throw 'Nedozvoljen direktorijum Windows politike.'}
Invoke-GManagerPolicyTransaction -Action $Action -StateDirectory $StateDirectory -VerifyEnforcement:$VerifyEnforcement -ProbeRunId $ProbeRunId -DeadlineUtcTicks $DeadlineUtcTicks
