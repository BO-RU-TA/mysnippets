#requires -Version 5.1
<#
.SYNOPSIS
  Exports Dataverse Project/Planner Premium plans, downloads referenced SharePoint files,
  and builds a read-only offline HTML catalogue.
.DESCRIPTION
  Read-only API calls. Uses Microsoft's ProjectExport module for per-plan snapshots.
  Uses Microsoft.Graph.Authentication for file retrieval. Never alters live projects.
  IMPORTANT: requires an Entra public-client app permitted for Dataverse user_impersonation
  to enumerate projects, OR a UTF-8 CSV with a ProjectId column.
.EXAMPLE
  .\Export-PlannerArchive.ps1 -DataverseClientId 'YOUR-APP-GUID' -TenantId 'YOUR-TENANT-GUID'
.EXAMPLE
  .\Export-PlannerArchive.ps1 -ProjectIdsCsv '.\projects.csv' -SkipAttachments
#>
[CmdletBinding()]
param(
  [string]$InstanceId = '',
  [string]$ProjectExportModule = (Join-Path $PSScriptRoot 'ProjectExport.psm1'),
  [string]$OutputDirectory = (Join-Path $PSScriptRoot 'PLANER-ARCHIWUM'),
  [string]$DataverseClientId,
  [string]$TenantId,
  [string]$ProjectIdsCsv,
  [switch]$SkipAttachments,
  [switch]$SkipExport,
  [switch]$DeviceCode
)
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
if ([string]::IsNullOrWhiteSpace($ProjectIdsCsv) -and [string]::IsNullOrWhiteSpace($DataverseClientId)) {
  throw 'Podaj -DataverseClientId (aplikacja Entra z dostepem do Dataverse) lub -ProjectIdsCsv (kolumna ProjectId).'
}
$InstanceId=$InstanceId.TrimEnd('/')
if ($InstanceId -notmatch '^https://[a-zA-Z0-9.-]+\.dynamics\.com$') { throw 'Podaj poprawny -InstanceId, np. https://twojaorganizacja.crm4.dynamics.com.' }
$utf8=New-Object System.Text.UTF8Encoding($false)
function Write-Text([string]$Path,[string]$Text) {
  $parent=Split-Path -Parent $Path; if(-not(Test-Path -LiteralPath $parent)){New-Item -ItemType Directory -Path $parent -Force|Out-Null}
  [System.IO.File]::WriteAllText($Path,$Text,$script:utf8)
}
function Save-Json([string]$Path,$Object) { Write-Text $Path (ConvertTo-Json -InputObject $Object -Depth 100) }
function Get-Value($Obj,[string]$Name){ if($null -eq $Obj){return $null}; if($Obj -is [System.Collections.IDictionary]){return $Obj[$Name]}; return $Obj.$Name }
function All($Array){ return ,@($Array | Where-Object { $null -ne $_ }) }
function Safe-Name([string]$Name){$n=[regex]::Replace($Name,'[<>:"/\\|?*\x00-\x1F]','_').Trim(' ','.');if(!$n){$n='document'};if($n.Length -gt 125){$n=$n.Substring(0,125)};return $n}
function Encode-UrlPart([string]$S){return [Uri]::EscapeDataString($S)}
function Get-Graph([string]$Uri){return Invoke-MgGraphRequest -Method GET -Uri $Uri -ErrorAction Stop}
function Get-GraphPages([string]$Uri){$all=@();while($Uri){$r=Get-Graph $Uri;$all+=@(Get-Value $r 'value');$Uri=Get-Value $r '@odata.nextLink'};return @($all | Where-Object {$_})}
function Encode-ShareUrl([string]$Url){$b=[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Url)).TrimEnd('=').Replace('+','-').Replace('/','_');return 'u!'+$b}
$siteCache=@{}
function Find-GraphFile([string]$Url,[string]$Name){
  # First try Graph's sharing-URL resolver. Some normal SharePoint file URLs also resolve here.
  try { $s=Encode-ShareUrl $Url; $item=Get-Graph ('https://graph.microsoft.com/v1.0/shares/{0}/driveItem' -f $s);if((Get-Value $item 'file') -and (Get-Value (Get-Value $item 'parentReference') 'driveId')){return @{driveId=(Get-Value (Get-Value $item 'parentReference') 'driveId');itemId=(Get-Value $item 'id');name=(Get-Value $item 'name')}} }catch{}
  $u=[Uri]$Url;$parts=$u.AbsolutePath -split '/';if($parts.Length -lt 3){throw 'Nie rozpoznano adresu witryny SharePoint.'}
  if($parts[1] -notin @('sites','teams')){throw 'Nietypowa sciezka witryny SharePoint.'}
  $sitePath='/{0}/{1}' -f $parts[1],$parts[2];$cacheKey=$u.Host+$sitePath
  if(!$script:siteCache.ContainsKey($cacheKey)){
    $site=Get-Graph ('https://graph.microsoft.com/v1.0/sites/{0}:{1}' -f $u.Host,$sitePath)
    $drives=Get-GraphPages ('https://graph.microsoft.com/v1.0/sites/{0}/drives?$select=id,name,webUrl' -f (Get-Value $site 'id'))
    $script:siteCache[$cacheKey]=@{drives=$drives}
  }
  $drives=$script:siteCache[$cacheKey].drives
  # Normal server-relative URL: match library's root URL and use driveItem path.
  $decoded=[Uri]::UnescapeDataString($u.AbsolutePath)
  foreach($d in $drives){
    $root=(Get-Value $d 'webUrl')
    if(!$root){continue}
    $rp=[Uri]::UnescapeDataString(([Uri]$root).AbsolutePath).TrimEnd('/')
    if($decoded.StartsWith($rp+'/',[StringComparison]::OrdinalIgnoreCase)){
      $rel=$decoded.Substring($rp.Length+1)
      $enc=($rel -split '/'|ForEach-Object{Encode-UrlPart $_}) -join '/'
      try{$item=Get-Graph ('https://graph.microsoft.com/v1.0/drives/{0}/root:/{1}' -f (Get-Value $d 'id'),$enc);if(Get-Value $item 'file'){return @{driveId=(Get-Value $d 'id');itemId=(Get-Value $item 'id');name=(Get-Value $item 'name')}}}catch{}
    }
  }
  # Doc.aspx?sourcedoc={GUID}: use the filename search, require exact unique match.
  # Search can be unavailable to a user; failure is recorded, never silently ignored.
  if(!$Name){throw 'Brak nazwy pliku do wyszukania.'}
  $matches=@()
  foreach($d in $drives){
    try{
      $q=Encode-UrlPart $Name
      $hits=Get-GraphPages ('https://graph.microsoft.com/v1.0/drives/{0}/root/search(q=''{1}'')?$select=id,name,file' -f (Get-Value $d 'id'),$q)
      foreach($h in $hits){if((Get-Value $h 'file') -and ((Get-Value $h 'name') -eq $Name)){$matches+=@{driveId=(Get-Value $d 'id');itemId=(Get-Value $h 'id');name=(Get-Value $h 'name')}}}
    }catch{}
  }
  if($matches.Count -eq 1){return $matches[0]}
  if($matches.Count -gt 1){throw ('Niejednoznaczna nazwa pliku: {0} trafien. Nie pobieram przypadkowego pliku.' -f $matches.Count)}
  throw ('Nie znaleziono pliku SharePoint w witrynie {0}.' -f $sitePath)
}
function Download-Attachment([string]$Url,[string]$Name,[string]$Destination){
  $file=Find-GraphFile $Url $Name
  $uri='https://graph.microsoft.com/v1.0/drives/{0}/items/{1}/content' -f $file.driveId,$file.itemId
  $tmp=$Destination+'.partial'
  if(Test-Path -LiteralPath $tmp){Remove-Item -LiteralPath $tmp -Force}
  try{
    Invoke-MgGraphRequest -Method GET -Uri $uri -OutputFilePath $tmp -ErrorAction Stop | Out-Null
    if(!(Test-Path -LiteralPath $tmp) -or (Get-Item -LiteralPath $tmp).Length -eq 0){throw 'Plik pusty lub brak pliku po pobraniu.'}
    Move-Item -LiteralPath $tmp -Destination $Destination -Force
  }finally{if(Test-Path -LiteralPath $tmp){Remove-Item -LiteralPath $tmp -Force}}
}
function New-Page([string]$Path,$Data){
  $json=ConvertTo-Json -InputObject $Data -Depth 100 -Compress
  $b64=[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
  $page=$script:template.Replace('__DATA_B64__',$b64)
  Write-Text $Path $page
}

New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null
$OutputDirectory=(Resolve-Path -LiteralPath $OutputDirectory).Path
$templatePath=Join-Path $PSScriptRoot 'viewer-template.html'
if(!(Test-Path -LiteralPath $templatePath)){throw "Brak szablonu HTML: $templatePath"}
$template=[IO.File]::ReadAllText($templatePath,[Text.Encoding]::UTF8)
if($template.IndexOf('__DATA_B64__') -lt 0){throw 'Szablon HTML nie zawiera znacznika danych.'}
if(!(Test-Path -LiteralPath $ProjectExportModule)){throw "Brak modulu ProjectExport: $ProjectExportModule"}
Import-Module $ProjectExportModule -Force -ErrorAction Stop
if(-not(Get-Command ExportProjectContent -ErrorAction SilentlyContinue)){throw 'Nie ma polecenia ExportProjectContent.'}
# Dataverse: delegated public-client token, acquired only if project enumeration is requested.
$projectList=@();$dataverseList=@()
if($ProjectIdsCsv){
  if(!(Test-Path -LiteralPath $ProjectIdsCsv)){throw "Brak pliku CSV: $ProjectIdsCsv"}
  $csv=Import-Csv -LiteralPath $ProjectIdsCsv
  foreach($row in $csv){$id=Get-Value $row 'ProjectId';if(!$id){$id=Get-Value $row 'msdyn_projectid'}
    $guid=[Guid]::Empty;if(![Guid]::TryParse([string]$id,[ref]$guid)){throw "Nieprawidlowy GUID w CSV: $id"}
    $projectList+=@{id=$guid.ToString();name=[string](Get-Value $row 'Name')}
  }
}else{
  if(!(Get-Command Get-MsalToken -ErrorAction SilentlyContinue)){throw 'Brak Get-MsalToken. Zainstaluj/importuj MSAL.PS w czystej sesji PowerShell.'}
  $params=@{ClientId=$DataverseClientId;Scopes=@($InstanceId+'/user_impersonation');ErrorAction='Stop'}
  if($TenantId){$params.TenantId=$TenantId}
  if($DeviceCode){$params.DeviceCode=$true}else{$params.Interactive=$true}
  $auth=Get-MsalToken @params
  $token=$auth.AccessToken
  if(!$token){throw 'Nie uzyskano tokenu Dataverse.'}
  $headers=@{Authorization='Bearer '+$token;Accept='application/json';'OData-MaxVersion'='4.0';'OData-Version'='4.0';Prefer='odata.maxpagesize=5000'}
  # EntitySetName comes from metadata, not an assumed plural.
  $metaUrl=$InstanceId+"/api/data/v9.2/EntityDefinitions(LogicalName='msdyn_project')?`$select=EntitySetName"
  $metadata=Invoke-RestMethod -Uri $metaUrl -Headers $headers -Method Get
  $setName=$metadata.EntitySetName
  if(!$setName){throw 'Dataverse nie zwrocil EntitySetName dla msdyn_project.'}
  $url=$InstanceId+"/api/data/v9.2/$setName"+'?$select=msdyn_projectid,msdyn_subject'
  while($url){
    $page=Invoke-RestMethod -Uri $url -Headers $headers -Method Get
    foreach($row in $page.value){
      if($row.msdyn_projectid){$projectList+=@{id=([Guid]$row.msdyn_projectid).ToString();name=[string]$row.msdyn_subject}}
    }
    $url=$page.'@odata.nextLink'
  }
  Remove-Variable token,auth,headers -ErrorAction SilentlyContinue
}
$projectList=@($projectList | Sort-Object { $_.id } -Unique)
if(!$projectList.Count){throw 'Nie znaleziono projektow; nie tworzę pustego archiwum.'}
Save-Json (Join-Path $OutputDirectory 'projekty-identyfikatory.json') $projectList
Write-Host ('Zidentyfikowano projektow: '+$projectList.Count) -ForegroundColor Cyan
if(!$SkipAttachments){
  if(!(Get-Command Connect-MgGraph -ErrorAction SilentlyContinue)){throw 'Brak Microsoft.Graph.Authentication. Install-Module Microsoft.Graph.Authentication -Scope CurrentUser'}
  Connect-MgGraph -Scopes @('Files.Read.All','Sites.Read.All') -NoWelcome -ErrorAction Stop | Out-Null
  $context=Get-MgContext
  if(!$context){throw 'Brak sesji Microsoft Graph.'}
}
$report=[System.Collections.ArrayList]::new()
$i=0
foreach($p in $projectList){
  $i++;$id=$p.id;Write-Host ('[{0}/{1}] {2} {3}' -f $i,$projectList.Count,$id,$p.name) -ForegroundColor Cyan
  $folder=Join-Path (Join-Path $OutputDirectory 'projects') $id
  $snap=Join-Path $folder 'snapshots';$files=Join-Path $folder 'attachments'
  New-Item -ItemType Directory -Path $snap,$files -Force | Out-Null
  $row=[ordered]@{id=$id;name=$p.name;exportOk=$false;tasks=0;filesTotal=0;filesOk=0;filesFailed=0;page=('projects/'+$id+'/index.html');error=''}
  try{
    if(!$SkipExport){ExportProjectContent -ProjectId $id -OutputDirectory $snap -InstanceId $InstanceId -ErrorAction Stop | Out-Null}
    $jsonFiles=@(Get-ChildItem -LiteralPath $snap -Filter '*.json' -File)
    if(!$jsonFiles.Count){throw 'Brak eksportu JSON w folderze snapshots.'}
    # The TIP JSON is a current export; timestamped JSONs are preserved as snapshots.
    $tip=@($jsonFiles | Where-Object {$_.BaseName -match '_TIP$'} | Select-Object -First 1)
    if($tip.Count){$chosen=$tip[0]}else{$chosen=$jsonFiles | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1}
    $doc=[IO.File]::ReadAllText($chosen.FullName)
    if($doc.Length -ge 1 -and $doc[0] -eq [char]0xfeff){$doc=$doc.Substring(1)}
    # Default StreamReader/ReadAllText detects BOM for UTF-16 as used by ProjectExport.
    $obj=$doc | ConvertFrom-Json
    $project=Get-Value $obj '/project';$tasks=All (Get-Value $obj '/project/tasks')
    if(!$project -or $null -eq (Get-Value $obj '/project/tasks')){throw 'Nieznany format JSON (brak /project lub /project/tasks).'}
    $row.exportOk=$true;$row.name=[string](Get-Value $project 'name');$row.tasks=$tasks.Count
    $atts=[System.Collections.ArrayList]::new()
    foreach($t in $tasks){foreach($a in (All (Get-Value $t 'attachments'))){
      $uri=[string](Get-Value $a 'uri');$name=[string](Get-Value $a 'name');$aid=[string](Get-Value $a 'id')
      if(!$aid){$aid=[Guid]::NewGuid().ToString()};$filename=(Safe-Name $aid)+'_'+(Safe-Name $name)
      $dest=Join-Path $files $filename
      $item=[ordered]@{id=$aid;taskId=[string](Get-Value $t 'id');name=$name;uri=$uri;type=(Get-Value $a 'type');localPath=('attachments/'+$filename);status='missing';bytes=0;sha256='';error=''}
      $row.filesTotal++
      if($SkipAttachments){$item.error='Pobieranie wylaczone parametrem -SkipAttachments';$row.filesFailed++}
      elseif(!$uri -or ([Uri]$uri).Scheme -ne 'https' -or ([Uri]$uri).Host -notlike '*.sharepoint.com'){$item.error='Zewnetrzny lub nieprawidlowy link; brak offline copy';$row.filesFailed++}
      else{
        try{
          if(!(Test-Path -LiteralPath $dest)){Download-Attachment $uri $name $dest}
          $f=Get-Item -LiteralPath $dest
          if($f.Length -eq 0){throw 'Plik ma rozmiar zero.'}
          $item.status='ok';$item.bytes=$f.Length;$item.sha256=(Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash.ToLowerInvariant();$row.filesOk++
        }catch{$item.error=$_.Exception.Message;$row.filesFailed++;Write-Warning ('Zalacznik '+$name+': '+$item.error)}
      }
      [void]$atts.Add($item)
    }}
    $manifest=[ordered]@{projectId=$id;projectName=$row.name;archiveDate=(Get-Date).ToUniversalTime().ToString('o');source=$chosen.Name;attachments=@($atts)}
    Save-Json (Join-Path $folder 'manifest.json') $manifest
    $payload=[ordered]@{type='project';id=$id;project=$project;tasks=$tasks;resources=(All (Get-Value $obj '/project/resources'));buckets=(All (Get-Value $obj '/project/buckets'));labels=(All (Get-Value $obj '/project/labels'));links=(All (Get-Value $obj '/project/links'));customFields=@((All (Get-Value $obj '/project/tasks/fields')) | Where-Object {$_.custom});attachments=@($atts);sourceFile=$chosen.Name;exportedAt=(Get-Date).ToString('yyyy-MM-dd HH:mm:ss zzz')}
    New-Page (Join-Path $folder 'index.html') $payload
  }catch{
    $row.exportOk=$false;$row.page='#';$row.error=$_.Exception.Message;Write-Warning ('Eksport '+$id+': '+$row.error)
  }
  [void]$report.Add([pscustomobject]$row)
  Save-Json (Join-Path $OutputDirectory 'raport.json') @($report.ToArray())
}
New-Page (Join-Path $OutputDirectory 'index.html') ([ordered]@{type='index';createdAt=(Get-Date).ToString('yyyy-MM-dd HH:mm:ss zzz');projects=@($report.ToArray())})
$bad=@($report | Where-Object {!$_.exportOk -or $_.filesFailed -gt 0})
Write-Host ("Archiwum: {0}" -f (Join-Path $OutputDirectory 'index.html')) -ForegroundColor Green
Write-Host ('Projekty: {0}; z problemami: {1}' -f $report.Count,$bad.Count)
if($bad.Count){Write-Warning 'Niekompletne archiwum. Nie usuwaj planow ani licencji bez wyjasnienia brakow w raport.json.'}
