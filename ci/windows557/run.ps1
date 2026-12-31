[CmdletBinding(DefaultParameterSetName='Full')]
param(
 [Parameter(Mandatory=$true,ParameterSetName='Full')][string]$Setup,
 [Parameter(Mandatory=$true,ParameterSetName='Full')][string]$Patched,
 [Parameter(Mandatory=$true,ParameterSetName='Smoke')][switch]$FixtureSmoke,
 [Parameter(Mandatory=$true)][string]$Receipts
)
$ErrorActionPreference='Stop'
if($env:GITHUB_REPOSITORY -ne 'qwe795138426/Melodia' -or $env:GITHUB_REF -ne 'refs/heads/ci/melodia-557-windows-a5d6996' -or $env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_OS -ne 'Windows'){throw 'Isolated GitHub runner only'}
$receipts=(New-Item -ItemType Directory -Path $Receipts -Force).FullName
$report=Join-Path $receipts 'scenarios.txt'
function Report($s){ $s | Add-Content $report; Write-Host $s }
if($FixtureSmoke){Report 'Prebuild neutral fixture smoke.'}else{Report 'SYNTHETIC OLD MSI FIXTURES. Not historical installer reproduction.'}
$root=Join-Path $env:RUNNER_TEMP ("melodia557-"+[guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $root | Out-Null
if(-not $FixtureSmoke){
 $setup=(Resolve-Path $Setup).Path
 $patched=(Resolve-Path $Patched).Path
 & "$PSScriptRoot/inspect.ps1" -Setup $setup -Patched $patched -Receipts $receipts -Scratch $root
 $embedded=Join-Path $root 'embedded.msi'
 $code=((Get-Content (Join-Path $receipts 'metadata.txt')|Where-Object {$_ -like 'ProductCode=*'}) -split '=',2)[1]
}
. "$PSScriptRoot/native-msi.ps1"
$upgrade='{6F0B8A52-3C1E-4D7A-9B25-8E4C2F1D7A93}'
$candle=Get-Command candle.exe -ErrorAction SilentlyContinue
$wix=if($candle){Split-Path $candle.Source}elseif($env:WIX){Join-Path $env:WIX 'bin'}else{Join-Path ${env:ProgramFiles(x86)} 'WiX Toolset v3.14\bin'}
if(-not (Test-Path (Join-Path $wix 'candle.exe')) -or -not (Test-Path (Join-Path $wix 'light.exe'))){throw 'WiX3 not available'}
if(-not (Test-Path 'D:\')){throw 'D: unavailable; cannot claim requested custom-path validation'}
$base=Join-Path 'D:\' ("Melodia557-ci-"+[guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $base | Out-Null
function ExecProcess($exe,$arguments,$allowed=@(0)){
 $p=Start-Process -FilePath $exe -ArgumentList $arguments -Wait -PassThru
 if($p.ExitCode -notin $allowed){throw "Unexpected child exit $($p.ExitCode)"}
 return $p.ExitCode
}
function Msi($arguments,$allowed=@(0)){return ExecProcess "$env:SystemRoot\System32\msiexec.exe" $arguments $allowed}
function Contexts([string]$product){[Msi557Native]::Products($product)}
function AssertProduct($product,$path,$scope,$ver){
 $rows=@(Contexts $product)
 if($rows.Count -ne 1 -or [int]$rows[0].Context -ne $(if($scope -eq 'perMachine'){4}else{2})){throw 'Unexpected product context'}
 if($rows[0].InstallProperty('State') -ne '5'){throw 'Product present but not installed'}
 if([version]$rows[0].InstallProperty('VersionString') -ne [version]$ver){throw 'Wrong version registration'}
 if($rows[0].InstallProperty('InstallLocation').TrimEnd('\') -ne $path.TrimEnd('\')){throw 'Wrong install location'}
}
function Absent($product){if(@(Contexts $product).Count -ne 0){throw 'Old product still registered'}}
function ScopeProps($scope){if($scope -eq 'perMachine'){return ' ALLUSERS=1'}else{return ' ALLUSERS=2 MSIINSTALLPERUSER=1'}}
function SetupFresh($path,$scope){
 $a='/S /nodesktop'
 if($scope -eq 'perMachine'){$a+=' /allusers'}
 $a+=" /D=$path"
 [void](ExecProcess $setup $a)
 AssertProduct $code $path $scope '2.8.1'
}
function Jars($path){
 $app=Join-Path $path 'app';$h=@{}
 foreach($f in Get-ChildItem $app -File -Recurse -Filter '*.jar'){ $h[$f.FullName.Substring($app.Length+1)]=(Get-FileHash $f.FullName).Hash}
 if(-not $h.ContainsKey('desktopApp.jar')){throw 'No desktopApp.jar'}
 return $h
}
function CompareJars($expected,$path){
 $got=Jars $path
 foreach($name in $expected.Keys){if($got[$name] -ne $expected[$name]){throw "Jar hash mismatch: $name"}}
 if($got.ContainsKey('fixture-old-only.jar')){throw 'Obsolete fixture package JAR remains'}
}
function MakeSentinels($path,$id){
 $p=@((Join-Path $path "root-user-$id.txt"),(Join-Path $path "app\app-user-$id.txt"),(Join-Path $env:APPDATA "Melodia\user-$id.txt"))
 foreach($f in $p){New-Item -ItemType Directory -Path (Split-Path $f) -Force|Out-Null; Set-Content -LiteralPath $f -Value "neutral-sentinel-$id"}
 $result=@{};foreach($f in $p){$result[$f]=(Get-FileHash $f).Hash}
 return $result
}
function CheckSentinels($h){foreach($f in $h.Keys){if(-not (Test-Path -LiteralPath $f) -or (Get-FileHash -LiteralPath $f).Hash -ne $h[$f]){throw 'User sentinel lost or changed'}}}
# Native stdout/stderr stay local and cannot contaminate Fixture's success pipeline.
function InvokeFixtureNative([string]$exe,[string[]]$arguments,[string]$logStem){
 # Capture and check the native exit ourselves; GitHub's PowerShell wrapper may set this preference.
 $PSNativeCommandUseErrorActionPreference=$false
 & $exe @arguments > ($logStem+'.stdout.log') 2> ($logStem+'.stderr.log')
 $nativeExit=$LASTEXITCODE
 if($nativeExit -ne 0){throw "Fixture native exit $nativeExit"}
}
function Fixture($version,$scope,$path,$label){
 $dir=Join-Path $root $label;New-Item -ItemType Directory -Path $dir|Out-Null
 $id='{'+[guid]::NewGuid().ToString().ToUpper()+'}'
 # Neutral payload, not historical Melodia or music. Installer owns exactly these files.
 Add-Type -AssemblyName System.IO.Compression.FileSystem
 $payload=Join-Path $dir 'payload';New-Item -ItemType Directory -Path $payload|Out-Null
 Set-Content (Join-Path $payload 'neutral.txt') "NEUTRAL $version"
 [IO.Compression.ZipFile]::CreateFromDirectory($payload,(Join-Path $dir 'desktopApp.jar'))
 Set-Content (Join-Path $payload 'neutral.txt') "NEUTRAL obsolete fixture $version"
 [IO.Compression.ZipFile]::CreateFromDirectory($payload,(Join-Path $dir 'fixture-old-only.jar'))
 $parent=if($scope -eq 'perMachine'){'ProgramFiles64Folder'}else{'LocalAppDataFolder'}
 $xml=@"
<Wix xmlns="http://schemas.microsoft.com/wix/2006/wi">
<Product Id="$id" Name="Melodia synthetic fixture" Language="1033" Version="$version" Manufacturer="Fixture only" UpgradeCode="$upgrade">
<Package InstallerVersion="500" Platform="x64" Compressed="yes" InstallScope="$scope"/>
<MediaTemplate EmbedCab="yes"/>
<Directory Id="TARGETDIR" Name="SourceDir"><Directory Id="$parent"><Directory Id="INSTALLDIR" Name="Melodia"><Directory Id="APP" Name="app">
<Component Id="FixtureMain" Win64="yes" Guid="{FA4FFB1A-9E70-4481-922A-88C02D451501}"><File Id="MainJar" Name="desktopApp.jar" Source="desktopApp.jar" KeyPath="yes"/></Component>
<Component Id="FixtureObsolete" Win64="yes" Guid="{FA4FFB1A-9E70-4481-922A-88C02D451502}"><File Id="OldJar" Name="fixture-old-only.jar" Source="fixture-old-only.jar" KeyPath="yes"/></Component>
</Directory></Directory></Directory></Directory>
<SetProperty Id="ARPINSTALLLOCATION" Value="[INSTALLDIR]" After="CostFinalize" Sequence="execute">NOT Installed</SetProperty>
<Feature Id="Fixture" Title="Synthetic only" Level="1"><ComponentRef Id="FixtureMain"/><ComponentRef Id="FixtureObsolete"/></Feature>
</Product>
</Wix>
"@
 Set-Content (Join-Path $dir 'fixture.wxs') $xml -Encoding UTF8
 Push-Location $dir
 try{
  InvokeFixtureNative (Join-Path $wix 'candle.exe') @('-nologo','-arch','x64','fixture.wxs') (Join-Path $dir 'candle')
  # Suppress ICE only for deliberately minimal, disposable fixture; real candidate built normally.
  InvokeFixtureNative (Join-Path $wix 'light.exe') @('-nologo','-sval','fixture.wixobj','-out','fixture.msi') (Join-Path $dir 'light')
 }finally{Pop-Location}
 $msi=Join-Path $dir 'fixture.msi'
 Write-Host "$label built neutral MSI; native metadata read"
 $meta=[Msi557Database]::new($msi,$false)
 try{
  $productRows=$meta.Query('SELECT `Property`,`Value` FROM `Property`',2)
  $properties=@{}
  foreach($row in $productRows){$properties[$row[0]]=$row[1]}
  if($properties['ProductCode'] -ne $id -or $properties['ProductVersion'] -ne $version -or $properties['UpgradeCode'] -ne $upgrade){throw 'Wrong neutral fixture MSI metadata'}
  $meta.Export('Property',$dir,'fixture-property.idt')
 }finally{$meta.Dispose()}
 Absent $id
 Write-Host "$label native preinstall absence PASS; invoking neutral MSI"
 $scopeArgs=if($scope -eq 'perMachine'){'ALLUSERS=1'}else{'ALLUSERS=""'}
 [void](Msi "/i `"$msi`" /qn REBOOT=ReallySuppress INSTALLDIR=`"$path`" $scopeArgs")
 AssertProduct $id $path $scope $version
 Write-Host "$label native registration PASS"
 return $id
}
function ParseFixtureCode($output){
 $items=@($output)
 $guid=[guid]::Empty
 if($items.Count -ne 1 -or $items[0] -isnot [string] -or -not [guid]::TryParseExact($items[0],'B',[ref]$guid) -or $guid -eq [guid]::Empty){throw 'Fixture must return exactly one nonempty product GUID'}
 return '{'+$guid.ToString().ToUpperInvariant()+'}'
}
function CreateFixture($version,$scope,$path,$label){
 $fixtureOutput=@(Fixture $version $scope $path $label)
 return (ParseFixtureCode $fixtureOutput)
}
function VerifyLog($old,$label){
 $log=Join-Path $env:TEMP 'Melodia-setup.log'
 $content=Get-Content $log -Raw
 if($content -notmatch 'SetREINSTALLMODE' -or $content -notmatch 'REINSTALLMODE[^\r\n]*amus' -or $content -notmatch [regex]::Escape($old) -or $content -notmatch 'RemoveExistingProducts'){throw 'Missing upgrade/force evidence in MSI log'}
 Report "$label : old product discovery/REINSTALLMODE/RemoveExistingProducts logged (raw log not uploaded)"
}
function CleanCandidate($scope){
 $path=Join-Path $base ("clean-"+$scope)
 SetupFresh $path $scope
 $h=Jars $path
 [void](Msi "/x $code /qn REBOOT=ReallySuppress")
 Absent $code
 return $h
}
if($FixtureSmoke){
 # Prove scalar GUID contract rejects empty, malformed, zero and stray native output.
 $valid='{11111111-1111-1111-1111-111111111111}'
 if((ParseFixtureCode @($valid)) -ne $valid){throw 'Valid product GUID rejected'}
 function RejectFixtureOutput($bad){
  $rejected=$false
  try{ [void](ParseFixtureCode $bad) }catch{if($_.Exception.Message -ne 'Fixture must return exactly one nonempty product GUID'){throw};$rejected=$true}
  if(-not $rejected){throw 'Bad fixture output unexpectedly accepted'}
 }
 RejectFixtureOutput @()
 RejectFixtureOutput @('candle filename',$valid)
 RejectFixtureOutput @('not-a-guid')
 RejectFixtureOutput @('{00000000-0000-0000-0000-000000000000}')
 RejectFixtureOutput @($valid,$valid)
 $failed=$false
 try{InvokeFixtureNative (Join-Path $wix 'candle.exe') @('-nologo',(Join-Path $root 'does-not-exist.wxs')) (Join-Path $root 'negative-candle')}catch{
  if($_.Exception.Message -notmatch '^Fixture native exit [1-9][0-9]*$'){throw}
  $failed=$true
 }
 if(-not $failed){throw 'Negative candle unexpectedly succeeded'}
 foreach($scope in @('perUser','perMachine')){
  $label="smoke-$scope";$path=Join-Path $base $label
  $old=CreateFixture '2.7.2' $scope $path $label
  try{
   $owned=Jars $path
   if($owned.Count -ne 2 -or -not $owned.ContainsKey('fixture-old-only.jar')){throw 'Fixture missing packaged JARs'}
   $sentinels=MakeSentinels $path $label
  }finally{
   [void](Msi "/x $old /qn REBOOT=ReallySuppress")
   Absent $old
  }
  CheckSentinels $sentinels
  if(Test-Path -LiteralPath (Join-Path $path 'app\desktopApp.jar')){throw 'Fixture uninstall left packaged JAR'}
  Report "$label native build / scalar GUID / registration / uninstall / sentinels PASS"
 }
 # Exercise native database transaction on an isolated neutral MSI copy.
 $original=Join-Path $root 'smoke-perUser/fixture.msi'
 $scratchDb=Join-Path $root 'native-db-smoke.msi'
 Copy-Item -LiteralPath $original -Destination $scratchDb
 $sql='INSERT INTO `Property` (`Property`,`Value`) VALUES (''M557DBTEST'',''neutral'')'
 $query='SELECT `Value` FROM `Property` WHERE `Property` = ''M557DBTEST'''
 $db=[Msi557Database]::new($scratchDb,$true)
 try{$db.Exec($sql)}finally{$db.Dispose()}
 $db=[Msi557Database]::new($scratchDb,$false)
 try{if($db.Query($query,1).Length -ne 0){throw 'Uncommitted neutral MSI change persisted'}}finally{$db.Dispose()}
 $db=[Msi557Database]::new($scratchDb,$true)
 try{$db.Exec($sql);$db.Commit()}finally{$db.Dispose()}
 $db=[Msi557Database]::new($scratchDb,$false)
 try{
  $rows=$db.Query($query,1)
  if($rows.Length -ne 1 -or $rows[0][0] -ne 'neutral'){throw 'Committed neutral MSI metadata differs'}
 }finally{$db.Dispose()}
 Report 'Prebuild native database query/export/execute/commit/discard PASS'
 Report 'Prebuild negative/native failure and GUID contract PASS'
 return
}
foreach($scope in @('perUser','perMachine')){
 $expected=CleanCandidate $scope
 foreach($version in @('2.7.2','2.8.0')){
  $label=$scope+'-'+$version
  $path=Join-Path $base $label
  $old=CreateFixture $version $scope $path $label
  $sentinels=MakeSentinels $path $label
  if($version -eq '2.8.0'){ $jar=Join-Path $path 'app\desktopApp.jar';$oldHash=(Get-FileHash $jar).Hash;Add-Content -LiteralPath $jar -Value 'DAMAGED neutral content';if((Get-FileHash $jar).Hash -eq $oldHash){throw 'Damage fixture failed'} }
  [void](ExecProcess $setup '/S')
  AssertProduct $code $path $scope '2.8.1'
  Absent $old
  VerifyLog $old $label
  CompareJars $expected $path
  CheckSentinels $sentinels
  # The repo's offline AOT probe (no playback or login).
  [void](ExecProcess (Join-Path $path 'Melodia.exe') '--aot-probe')
  CheckSentinels $sentinels
  [void](Msi "/x $code /qn REBOOT=ReallySuppress")
  Absent $code
  CheckSentinels $sentinels
  Report "$label synthetic upgrade/hash/sentinel/launch PASS"
 }
}
# Rollback: copied MSI only, deliberately fail after InstallExecute executes generated script.
$rollback=Join-Path $root 'rollback-only.msi'
Copy-Item $embedded $rollback
$db=[Msi557Database]::new($rollback,$true)
try{
 $rows=$db.Query('SELECT `Action`, `Sequence` FROM `InstallExecuteSequence`',2)
 $map=@{};foreach($row in $rows){$map[$row[0]]=[int]$row[1]}
 $final=$map['InstallFinalize']
 if(-not $final){throw 'Missing InstallFinalize'}
 if($map.ContainsKey('InstallExecute') -or $map.ContainsKey('InstallExecuteAgain')){throw 'Unexpected execute action; rollback injection cannot be assumed'}
 if(($map.Values|Where-Object {$_ -gt 0 -and $_ -lt $final}|Measure-Object -Maximum).Maximum -ge ($final-2)){throw 'No isolated rollback action slots'}
 $db.Exec(('INSERT INTO `InstallExecuteSequence` (`Action`,`Sequence`) VALUES (''InstallExecute'','+($final-2)+')'))
 $db.Exec('INSERT INTO `CustomAction` (`Action`,`Type`,`Target`) VALUES (''FixtureAbortAfterExecute'',19,''Intentional isolated rollback test'')')
 $db.Exec(('INSERT INTO `InstallExecuteSequence` (`Action`,`Condition`,`Sequence`) VALUES (''FixtureAbortAfterExecute'',''JP_UPGRADABLE_FOUND'','+($final-1)+')'))
 $db.Commit()
}finally{$db.Dispose()}
foreach($scope in @('perUser','perMachine')){
 $label='rollback-'+$scope
 $path=Join-Path $base $label
 $old=CreateFixture '2.7.2' $scope $path $label
 $sentinels=MakeSentinels $path $label
 $before=Jars $path
 $log=Join-Path $root ($label+'.log')
 $rc=Msi ("/i `"$rollback`" /qn REBOOT=ReallySuppress INSTALLDIR=`"$path`" /l*v `"$log`""+(ScopeProps $scope)) @(1603)
 if((Get-Content $log -Raw) -notmatch 'Intentional isolated rollback test'){throw 'Wrong failure path'}
 AssertProduct $old $path $scope '2.7.2'
 Absent $code
 $after=Jars $path
 if($after.Count -ne $before.Count){throw 'Rollback file-set mismatch'}
 foreach($name in $before.Keys){if($after[$name] -ne $before[$name]){throw 'Rollback changed owned file'}}
 CheckSentinels $sentinels
 [void](Msi "/x $old /qn REBOOT=ReallySuppress")
 Absent $old
 Report "$label synthetic rollback product/owned-hash/sentinel PASS"
}
