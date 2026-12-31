param([Parameter(Mandatory=$true)][string]$Setup,[Parameter(Mandatory=$true)][string]$Receipts,[Parameter(Mandatory=$true)][string]$Patched,[Parameter(Mandatory=$true)][string]$Scratch)
$ErrorActionPreference='Stop'
if (-not (Test-Path $Setup -PathType Leaf)) {throw 'Missing setup'}
New-Item -ItemType Directory -Path $Receipts -Force | Out-Null
# Load as data only. Never execute the executable to extract its payload.
Add-Type @'
using System;
using System.IO;
using System.Runtime.InteropServices;
public static class EmbeddedInstaller {
 [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)] static extern IntPtr LoadLibraryExW(string f,IntPtr h,uint flags);
 [DllImport("kernel32.dll", SetLastError=true)] static extern IntPtr FindResourceW(IntPtr h,IntPtr n,IntPtr t);
 [DllImport("kernel32.dll", SetLastError=true)] static extern uint SizeofResource(IntPtr h,IntPtr r);
 [DllImport("kernel32.dll", SetLastError=true)] static extern IntPtr LoadResource(IntPtr h,IntPtr r);
 [DllImport("kernel32.dll")] static extern IntPtr LockResource(IntPtr h);
 [DllImport("kernel32.dll")] static extern bool FreeLibrary(IntPtr h);
 public static void Extract(string src,string dest) {
  var h=LoadLibraryExW(src,IntPtr.Zero,2);
  if(h==IntPtr.Zero)throw new Exception("LoadLibraryEx(data) failed");
  try {
   var r=FindResourceW(h,(IntPtr)201,(IntPtr)10);
   if(r==IntPtr.Zero)throw new Exception("Missing RCDATA 201");
   var len=SizeofResource(h,r); var l=LoadResource(h,r);
   if(len==0||len>int.MaxValue||l==IntPtr.Zero)throw new Exception("Invalid MSI resource");
   var p=LockResource(l); if(p==IntPtr.Zero)throw new Exception("Cannot lock resource");
   using(var file=File.Create(dest)){
    byte[] buffer=new byte[1048576];
    for(int offset=0;offset<(int)len;){
     int n=Math.Min(buffer.Length,(int)len-offset);
     Marshal.Copy(IntPtr.Add(p,offset),buffer,0,n);file.Write(buffer,0,n);offset+=n;
    }
   }
  } finally {FreeLibrary(h);}
 }
}
'@
$setup=(Resolve-Path $Setup).Path
$receipts=(Resolve-Path $Receipts).Path
$scratchRoot=(New-Item -ItemType Directory -Path $Scratch -Force).FullName
$msi=Join-Path $scratchRoot 'embedded.msi'
[EmbeddedInstaller]::Extract($setup,$msi)
$hash=(Get-FileHash $msi -Algorithm SHA256).Hash
if($hash -ne (Get-FileHash $Patched -Algorithm SHA256).Hash){throw 'Embedded MSI differs from Gradle patched MSI'}
@(('setup_sha256='+ (Get-FileHash $Setup -Algorithm SHA256).Hash),('embedded_equals_patched_sha256='+$hash)) | Set-Content (Join-Path $receipts 'hashes.txt')
$installer=New-Object -ComObject WindowsInstaller.Installer
$db=$installer.OpenDatabase($msi,0)
function Export-MsiTable([string]$table) {
 $list=$db.OpenView('SELECT `Name` FROM `_Tables`')
 $list.Execute()
 $present=$false
 while($rec=$list.Fetch()){if($rec.StringData(1) -eq $table){$present=$true;break}}
 $list.Close()
 if(-not $present){'ABSENT' | Set-Content (Join-Path $scratchRoot ($table+'.absent'));return}
 $db.Export($table,$scratchRoot,($table+'.idt'))
}
# MSI Product values reside in Property; Product is a WiX source element.
@('Property','Upgrade','CustomAction','InstallExecuteSequence','File','Component','RemoveFile','WixRemoveFolderEx','Directory','Feature','FeatureComponents')|ForEach-Object { Export-MsiTable $_ }
$prop=Get-Content (Join-Path $scratchRoot 'Property.idt') | Select-Object -Skip 3 | ConvertFrom-Csv -Delimiter "`t" -Header Property,Value
$seq=Get-Content (Join-Path $scratchRoot 'InstallExecuteSequence.idt') | Select-Object -Skip 3 | ConvertFrom-Csv -Delimiter "`t" -Header Action,Condition,Sequence
$act=Get-Content (Join-Path $scratchRoot 'CustomAction.idt') | Select-Object -Skip 3 | ConvertFrom-Csv -Delimiter "`t" -Header Action,Type,Source,Target
function Seq([string]$name){ $row=@($seq | Where-Object Action -CEQ $name);if($row.Count -ne 1){throw "Missing/duplicate sequence: $name"};return [int]$row[0].Sequence }
if (($prop | Where-Object Property -EQ 'UpgradeCode').Value -ne '{6F0B8A52-3C1E-4D7A-9B25-8E4C2F1D7A93}') {throw 'wrong upgrade code'}
if ((Seq FindRelatedProducts) -ge (Seq JpFindRelatedProducts) -or (Seq JpFindRelatedProducts) -ge (Seq SetREINSTALLMODE) -or (Seq SetREINSTALLMODE) -ge (Seq CostInitialize)) {throw 'Invalid detection/overwrite sequence'}
$force=@($act | Where-Object Action -CEQ 'SetREINSTALLMODE')
if ($force.Count -ne 1 -or [int]$force[0].Type -ne 51 -or $force[0].Source -ne 'REINSTALLMODE' -or $force[0].Target -ne 'amus') {throw 'Wrong overwrite custom action'}
if (($seq | Where-Object Action -CEQ 'SetREINSTALLMODE').Condition -ne 'JP_UPGRADABLE_FOUND AND NOT Installed'){throw 'Wrong overwrite condition'}
if ((Seq InstallInitialize) -ge (Seq RemoveExistingProducts) -or (Seq RemoveExistingProducts) -ge (Seq ProcessComponents)) {throw 'Invalid early transactional removal'}
if(Test-Path (Join-Path $scratchRoot 'WixRemoveFolderEx.idt')){ if(@(Get-Content (Join-Path $scratchRoot 'WixRemoveFolderEx.idt')|Select-Object -Skip 3).Count -ne 0){throw 'Unexpected recursive folder removal rows'} }

$code=($prop|Where-Object Property -CEQ 'ProductCode').Value
$version=($prop|Where-Object Property -CEQ 'ProductVersion').Value
if($version -ne '2.8.1' -or $code -notmatch '^\{[0-9A-Fa-f-]{36}\}$'){throw 'Wrong product/version metadata'}
$upgrade=Get-Content (Join-Path $scratchRoot 'Upgrade.idt')|Select-Object -Skip 3|ConvertFrom-Csv -Delimiter "`t" -Header UpgradeCode,VersionMin,VersionMax,Language,Attributes,Remove,ActionProperty
foreach($old in @([version]'2.7.2',[version]'2.8.0')){
 $rows=@($upgrade|Where-Object {$_.ActionProperty -eq 'JP_UPGRADABLE_FOUND' -and $_.UpgradeCode -eq '{6F0B8A52-3C1E-4D7A-9B25-8E4C2F1D7A93}' -and ((-not $_.VersionMin) -or $old -gt [version]$_.VersionMin -or (($old -eq [version]$_.VersionMin) -and ([int]$_.Attributes -band 256))) -and ((-not $_.VersionMax) -or $old -lt [version]$_.VersionMax -or (($old -eq [version]$_.VersionMax) -and ([int]$_.Attributes -band 512))) -and -not ([int]$_.Attributes -band 2) -and ((-not $_.Remove) -or $_.Remove -eq 'ALL') })
 if($rows.Count -eq 0){throw "No active upgrade range for $old"}
}
$dirs=@(Get-Content (Join-Path $scratchRoot 'Directory.idt')|Select-Object -Skip 3|ConvertFrom-Csv -Delimiter "`t" -Header Directory,Directory_Parent,DefaultDir)
$remove=@()
if(Test-Path (Join-Path $scratchRoot 'RemoveFile.idt')){
 $remove=Get-Content (Join-Path $scratchRoot 'RemoveFile.idt')|Select-Object -Skip 3|ConvertFrom-Csv -Delimiter "`t" -Header FileKey,Component_,FileName,DirProperty,InstallMode
 if(@($remove|Where-Object {$_.FileName -match '[*?]' -or $_.DirProperty -notin $dirs.Directory}).Count){throw 'Unexpected wildcard or dynamic-path RemoveFile'}
}
$fileRows=@(Get-Content (Join-Path $scratchRoot 'File.idt')|Select-Object -Skip 3|ConvertFrom-Csv -Delimiter "`t" -Header File,Component_,FileName,FileSize,Version,Language,Attributes,Sequence)
$componentRows=@(Get-Content (Join-Path $scratchRoot 'Component.idt')|Select-Object -Skip 3|ConvertFrom-Csv -Delimiter "`t" -Header Component,ComponentId,Directory_,Attributes,Condition,KeyPath)
$cids=@{};foreach($row in $componentRows){$cids[$row.Component]=$row.Directory_}
foreach($row in $fileRows){if(-not $cids.ContainsKey($row.Component_) -or $cids[$row.Component_] -notin $dirs.Directory){throw 'File lacks known component/directory'}}
foreach($row in $remove){
 if(-not $cids.ContainsKey($row.Component_)){throw 'RemoveFile lacks known component'}
 if($row.FileName){
  # Only accept declared, exact installer-owned target files. Empty FileName is empty-folder removal only.
  $name=($row.FileName -split '\|')[-1]
  if(-not ($fileRows|Where-Object {($cids[$_.Component_] -eq $row.DirProperty) -and (($_.FileName -split '\|')[-1] -eq $name)})){throw 'RemoveFile exact file not declared in package; inspect manually'}
 }
}

$jarRows=@($fileRows|Where-Object {$_.FileName -match '\.jar$'})
if($jarRows.Count -eq 0 -or -not ($jarRows|Where-Object {$_.FileName -match '(^|\|)desktopApp\.jar$'})){throw 'Missing packaged desktopApp.jar'}
@("ProductCode=$code","ProductVersion=$version","FileRows=$($fileRows.Count)","JarRows=$($jarRows.Count)","ComponentRows=$($componentRows.Count)","JP_UPGRADABLE_FOUND covers fixture versions","sequence validated","no wildcard RemoveFile/recursive WixRemoveFolderEx") | Set-Content (Join-Path $receipts 'metadata.txt')
