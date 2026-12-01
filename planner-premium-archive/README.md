# planner-premium-archive

Bulk export of Microsoft Planner Premium (Project for the web) plans into a static, read-only HTML archive that opens in a browser without Microsoft 365.

It was used to archive 392 projects before giving up the service.

## What it does

1. Lists all `msdyn_project` records (ID and name) through the Dataverse Web API, with paging. A CSV with a `ProjectId` column can be used instead.
2. Runs `ExportProjectContent` from Microsoft's `ProjectExport.psm1` for every project and keeps all JSON snapshots. The `TIP` snapshot is used for the HTML view, otherwise the newest file.
3. Downloads task attachments stored in SharePoint through Microsoft Graph and records name, task, source URL, local path, size, SHA-256 and status in `manifest.json`.
4. Builds `index.html` (searchable project catalogue) and one `index.html` per project (tasks, schedule, attachments, archive data). The data is embedded in the pages, so no web server is needed.

All calls are read-only. Nothing is changed in Planner, Dataverse or SharePoint.

## Requirements

- Windows PowerShell 5.1
- Microsoft `ProjectExport.psm1` (not included, get it from Microsoft)
- `MSAL.PS` and `Microsoft.Graph.Authentication`
- An Entra ID app registration (public client) with delegated permissions: Dynamics CRM `user_impersonation`, Microsoft Graph `Files.Read.All` and `Sites.Read.All`
- The Dataverse environment URL from the Power Platform admin center, e.g. `https://yourorg.crm4.dynamics.com`

Some `ProjectExport.psm1` versions build snapshot file names from dates containing `/`, which fails on Windows. In a backed-up local copy of the module replace

```powershell
$fileName = $fileName.replace(":", "-")
```

with

```powershell
$fileName = $fileName -replace '[\\/:*?"<>|]', '-'
```

## Usage

Keep `Export-PlannerArchive.ps1`, `viewer-template.html` and `ProjectExport.psm1` in one folder.

```powershell
.\Export-PlannerArchive.ps1 `
  -DataverseClientId "APPLICATION-CLIENT-ID" `
  -TenantId "TENANT-ID" `
  -InstanceId "https://yourorg.crm4.dynamics.com" `
  -OutputDirectory "D:\Planner-Archive"
```

| Parameter | Meaning |
|---|---|
| `-InstanceId` | Dataverse environment URL (required) |
| `-DataverseClientId`, `-TenantId` | Entra app used to list projects |
| `-ProjectIdsCsv` | CSV with `ProjectId` (and optional `Name`) instead of listing from Dataverse |
| `-ProjectExportModule` | path to `ProjectExport.psm1` if it is not next to the script |
| `-OutputDirectory` | output folder, default `PLANER-ARCHIWUM` next to the script |
| `-SkipAttachments` | export plans without downloading files |
| `-DeviceCode` | device code login to Dataverse instead of the interactive window |

## Output

```text
PLANER-ARCHIWUM/
├── index.html                    project catalogue
├── raport.json                   status of every project
├── projekty-identyfikatory.json  list of projects
└── projects/<GUID>/
    ├── index.html                project view
    ├── manifest.json             attachments with SHA-256
    ├── snapshots/                raw JSON from ProjectExport
    └── attachments/              downloaded files
```

Check `raport.json` (`exportOk`, `tasks`, `filesTotal`, `filesOk`, `filesFailed`, `error`) before removing any plan or licence.

## Limitations

- This is a reference archive, not a backup that can be restored to Planner.
- Files in personal OneDrive libraries and some sharing links may not download; they are listed in the report with the original URL.
- Running again into the same folder can overwrite local files.
- Not tested with every tenant configuration, permission set and attachment type.

## License

MIT - see [LICENSE](../LICENSE). `ProjectExport.psm1` is Microsoft's and is not covered.
