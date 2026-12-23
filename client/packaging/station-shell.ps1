# Called under the deployment mutex by the elevated CLI or uninstall.
function Initialize-StationHiveAccess {
    if ('GManagerStationHive' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Win32;
using Microsoft.Win32.SafeHandles;

public static class GManagerStationHive {
    [DllImport("advapi32.dll", CharSet=CharSet.Unicode)]
    static extern int RegOpenKeyEx(SafeRegistryHandle parent, string name, int options, int access, out SafeRegistryHandle key);

    // The offline hive belongs to a standard user. Never follow a registry link
    // into another hive while opening it with the recovery administrator's token.
    public static RegistryKey Open(string path, bool create) {
        RegistryKey current = RegistryKey.OpenBaseKey(RegistryHive.Users, RegistryView.Default);
        try {
            foreach (string part in path.Split('\\')) {
                SafeRegistryHandle handle;
                int status = RegOpenKeyEx(current.Handle, part, 8, 0x2001f, out handle);
                RegistryKey next;
                if (status == 2) {
                    handle.Dispose();
                    if (!create) return null;
                    if (current.Name == "HKEY_USERS") throw new IOException("Station hive was unmounted.");
                    next = current.CreateSubKey(part);
                } else {
                    if (status != 0) { handle.Dispose(); throw new System.ComponentModel.Win32Exception(status); }
                    next = RegistryKey.FromHandle(handle);
                }
                current.Dispose();
                current = next;
                if (Array.Exists(current.GetValueNames(), n => n.Equals("SymbolicLinkValue", StringComparison.OrdinalIgnoreCase)))
                    throw new IOException("Registry link in station profile.");
            }
            RegistryKey result = current; current = null; return result;
        } finally { if (current != null) current.Dispose(); }
    }
}
'@
}

function Get-StationShellValue($Mount,$Entry) {
    $key=[GManagerStationHive]::Open("$Mount\$($Entry.key)",$false)
    try {
        if (!$key -or $key.GetValueNames() -notcontains $Entry.name) { return $null }
        $kind=$key.GetValueKind($Entry.name).ToString()
        if ($kind -notin @('String','DWord','ExpandString')) { throw "Unsupported original value type for $($Entry.name)." }
        return [pscustomobject]@{kind=$kind;value=$key.GetValue($Entry.name,$null,[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)}
    } finally { if($key){$key.Dispose()} }
}

function Test-StationShellValue($Left,$Right) {
    if ($null -eq $Left -or $null -eq $Right) { return $null -eq $Left -and $null -eq $Right }
    return $Left.kind -ceq $Right.kind -and $Left.value -ceq $Right.value
}

function Set-StationShell($Config,[bool]$Enable,[bool]$Validated,[string[]]$Features) {
    $journal=Join-Path $script:ClientState 'station-shell.json'
    $sid=([Security.Principal.SecurityIdentifier]::new([string]$Config.Client.PlayerSid)).Value
    $prior=if(Test-Path -LiteralPath $journal){Get-Content -Raw -Encoding UTF8 -LiteralPath $journal|ConvertFrom-Json}
    if (!$Enable -and !$prior) { return }
    if ($prior -and $prior.sid -ne $sid) { throw 'Station shell journal belongs to a different account.' }
    if ($Enable) {
        if (!$Validated) { throw 'Confirm the physical prototype with -PrototypeValidated.' }
        $caller=[Security.Principal.WindowsIdentity]::GetCurrent().User
        $player=Get-LocalUser -SID $sid
        $admin=Get-LocalUser -SID $caller
        $admins=@(Get-LocalGroupMember -SID 'S-1-5-32-544'|ForEach-Object {$_.SID.Value})
        if (!$player.Enabled -or !$admin.Enabled -or $sid -in $admins -or $caller.Value -notin $admins -or $caller.Value -eq $sid) {
            throw 'Use a separate enabled local recovery administrator and a standard player account.'
        }
        if ($prior) { throw 'A shell transaction already exists. Disable it before changing features.' }
        foreach ($name in @('gmanagerctl.ps1','client-management.ps1','station-shell.ps1')) {
            Assert-Signature (Join-Path $script:ClientState "recovery\$name") $Config.Package.SigningSubject $Config.Package.SigningThumbprint
        }
        Assert-Signature (Join-Path $script:ClientRoot 'shell\GManager.Client.Shell.exe') $Config.Package.SigningSubject $Config.Package.SigningThumbprint
    }
    $reg=Join-Path $env:SystemRoot 'System32\reg.exe'
    if($prior){
        $mount='GManagerStation_'+[guid]::ParseExact($prior.id,'N').ToString('N')
        if(Test-Path "Registry::HKEY_USERS\$mount"){Invoke-Native $reg @('unload',"HKU\$mount")}
    }
    $profile=Get-CimInstance Win32_UserProfile -Filter "SID='$sid'"
    if (!$profile -or $profile.Special -or $profile.Loaded -or (Test-Path "Registry::HKEY_USERS\$sid")) {
        throw 'The player needs an existing profile and must be signed out. Use the separate recovery account.'
    }
    $hive=Join-Path $profile.LocalPath 'NTUSER.DAT'
    if ($hive -notmatch '^[A-Za-z]:\\' -or !(Test-Path -LiteralPath $hive -PathType Leaf)) {throw 'Local player hive unavailable.'}
    Assert-NoReparse $hive
    foreach($file in (Get-ChildItem -Force -LiteralPath $profile.LocalPath -Filter 'NTUSER.DAT*')){
        Assert-NoReparse $file.FullName
        if ($file.PSIsContainer -or @( & "$env:SystemRoot\System32\fsutil.exe" hardlink list $file.FullName ).Count -ne 1 -or $LASTEXITCODE -ne 0) {
            throw 'Player hive files must be regular local files with one link.'
        }
    }
    Initialize-StationHiveAccess
    if (!$prior) {
        $prior=[pscustomobject]@{sid=$sid;id=[guid]::NewGuid().ToString('N');phase='Preparing';entries=@();missing=@()}
        Write-AtomicJson $journal $prior
    }
    $mount='GManagerStation_'+[guid]::ParseExact($prior.id,'N').ToString('N')
    Invoke-Native $reg @('load',"HKU\$mount",$hive)
    try {
        if ($Enable) {
            $system='Software\Microsoft\Windows\CurrentVersion\Policies\System'
            $spec=@(
                @{feature='Shell';key='Software\Microsoft\Windows NT\CurrentVersion\Winlogon';name='Shell';desired=@{kind='String';value=('"'+(Join-Path $script:ClientRoot 'shell\GManager.Client.Shell.exe')+'" --station-shell '+$sid)}}
                @{feature='TaskManager';key=$system;name='DisableTaskMgr';desired=@{kind='DWord';value=1}}
                @{feature='RegistryTools';key=$system;name='DisableRegistryTools';desired=@{kind='DWord';value=1}}
                @{feature='CommandPrompt';key='Software\Policies\Microsoft\Windows\System';name='DisableCMD';desired=@{kind='DWord';value=1}}
            )
            $missing=@()
            $prior.entries=@(foreach($entry in $spec){
                if($entry.feature -notin $Features){continue}
                $entry.original=Get-StationShellValue $mount $entry
                $path=''
                foreach($part in $entry.key.Split('\')){
                    $path=if($path){"$path\$part"}else{$part}
                    $key=[GManagerStationHive]::Open("$mount\$path",$false)
                    if($key){$key.Dispose()}elseif($path -notin $missing){$missing+=$path}
                }
                [pscustomobject]$entry
            })
            $prior.missing=$missing
        }
        $prior.phase=if($Enable){'Applying'}else{'Restoring'}
        Write-AtomicJson $journal $prior
        foreach($entry in $prior.entries){
            $actual=Get-StationShellValue $mount $entry
            $target=if($Enable){$entry.desired}else{$entry.original}
            if(Test-StationShellValue $actual $target){continue}
            $expected=if($Enable){$entry.original}else{$entry.desired}
            if(!(Test-StationShellValue $actual $expected)){throw "External change to $($entry.name); recovery journal retained."}
            $key=[GManagerStationHive]::Open("$mount\$($entry.key)",$null -ne $target)
            try{
                if($null -eq $target){$key.DeleteValue($entry.name)}
                else{$key.SetValue($entry.name,$target.value,[Microsoft.Win32.RegistryValueKind]$target.kind)}
                $key.Flush()
            }finally{$key.Dispose()}
            if(!(Test-StationShellValue (Get-StationShellValue $mount $entry) $target)){throw "Readback failed: $($entry.name)"}
        }
        if(!$Enable){
            foreach($path in @($prior.missing | Sort-Object Length -Descending)){
                $key=[GManagerStationHive]::Open("$mount\$path",$false)
                if(!$key){continue}
                try{$empty=$key.SubKeyCount -eq 0 -and $key.ValueCount -eq 0}finally{$key.Dispose()}
                if($empty){
                    $full="$mount\$path";$index=$full.LastIndexOf('\');$parent=[GManagerStationHive]::Open($full.Substring(0,$index),$false)
                    try{$parent.DeleteSubKey($full.Substring($index+1),$false)}finally{$parent.Dispose()}
                }
            }
        }
    }finally{Invoke-Native $reg @('unload',"HKU\$mount")}
    if($Enable){$prior.phase='Active';Write-AtomicJson $journal $prior}else{Remove-Item -LiteralPath $journal}
}
