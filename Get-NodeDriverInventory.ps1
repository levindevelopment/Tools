<#
.SYNOPSIS
  Inventory driver versions on Windows Server 2025 (e.g., Lenovo ThinkAgile MX455PR / Azure Local node)
  Outputs: CSV + JSON + on-screen summary. No external modules required.

.DESCRIPTION
  Collects:
   - OS/build info
   - Plug-and-play signed drivers (Win32_PnPSignedDriver) with versions, dates, provider, INF, device class
   - Loaded kernel drivers (Win32_SystemDriver) with paths + state + start mode
   - Network adapter driver versions (Get-NetAdapter + Get-NetAdapterDriver)
   - Storage / HBA related devices (SCSIAdapter, DiskDrive, HBA via PnP class match)
   - Optional: hotfix list and BIOS/firmware identifiers

  Intended for troubleshooting recurring BSODs (e.g., 0x139/hvsocket) by establishing a baseline.

.PARAMETER OutDir
  Output directory. Defaults to current directory + timestamp folder.

.PARAMETER IncludeHotfix
  Also exports installed hotfixes.

.PARAMETER IncludeLoadedDrivers
  Also exports loaded system drivers list (services/drivers).

.PARAMETER IncludeHiddenPnP
  Includes hidden/non-present PnP devices (can be noisy).

.EXAMPLE
  .\Get-NodeDriverInventory.ps1 -OutDir C:\Temp\AZLOCAL2_Drivers -IncludeHotfix -IncludeLoadedDrivers

.NOTES
  Run as Administrator for best results.
#>

[CmdletBinding()]
param(
  [string]$OutDir = (Join-Path -Path (Get-Location) -ChildPath ("DriverInventory_{0:yyyyMMdd_HHmmss}" -f (Get-Date))),
  [switch]$IncludeHotfix,
  [switch]$IncludeLoadedDrivers,
  [switch]$IncludeHiddenPnP
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function New-DirSafe([string]$Path) {
  if (-not (Test-Path -LiteralPath $Path)) {
    New-Item -ItemType Directory -Path $Path | Out-Null
  }
}

function Try-GetCimInstance {
  param(
    [Parameter(Mandatory)][string]$ClassName,
    [string]$Namespace = "root/cimv2",
    [string]$Filter
  )
  try {
    if ($Filter) { Get-CimInstance -Namespace $Namespace -ClassName $ClassName -Filter $Filter }
    else { Get-CimInstance -Namespace $Namespace -ClassName $ClassName }
  } catch {
    Write-Warning "Failed CIM query: $Namespace\$ClassName Filter='$Filter' : $($_.Exception.Message)"
    @()
  }
}

function Export-Objects {
  param(
    [Parameter(Mandatory)][object[]]$Objects,
    [Parameter(Mandatory)][string]$BaseName
  )
  $csv = Join-Path $OutDir "$BaseName.csv"
  $json = Join-Path $OutDir "$BaseName.json"
  $Objects | Export-Csv -NoTypeInformation -Encoding UTF8 -Path $csv
  $Objects | ConvertTo-Json -Depth 6 | Out-File -Encoding UTF8 -FilePath $json
  Write-Host "Wrote: $csv"
  Write-Host "Wrote: $json"
}

New-DirSafe $OutDir

# --- OS / Platform info ---
$os = Try-GetCimInstance -ClassName Win32_OperatingSystem | Select-Object `
  CSName, Caption, Version, BuildNumber, OSArchitecture, InstallDate, LastBootUpTime

$cs = Try-GetCimInstance -ClassName Win32_ComputerSystem | Select-Object `
  Manufacturer, Model, SystemFamily, SystemType, NumberOfProcessors, NumberOfLogicalProcessors, TotalPhysicalMemory

$cpu = Try-GetCimInstance -ClassName Win32_Processor | Select-Object `
  Name, Manufacturer, Description, SocketDesignation, NumberOfCores, NumberOfLogicalProcessors, MaxClockSpeed, ProcessorId

$bios = Try-GetCimInstance -ClassName Win32_BIOS | Select-Object `
  Manufacturer, SMBIOSBIOSVersion, BIOSVersion, ReleaseDate, SerialNumber

$baseboard = Try-GetCimInstance -ClassName Win32_BaseBoard | Select-Object `
  Manufacturer, Product, SerialNumber, Version

$platformSummary = [pscustomobject]@{
  Timestamp                 = (Get-Date)
  ComputerName              = $env:COMPUTERNAME
  OS_Caption                = $os.Caption
  OS_Version                = $os.Version
  OS_BuildNumber            = $os.BuildNumber
  OS_Architecture           = $os.OSArchitecture
  LastBootUpTime            = $os.LastBootUpTime
  Manufacturer              = $cs.Manufacturer
  Model                     = $cs.Model
  SystemFamily              = $cs.SystemFamily
  NumberOfProcessors        = $cs.NumberOfProcessors
  NumberOfLogicalProcessors = $cs.NumberOfLogicalProcessors
  TotalPhysicalMemoryBytes  = $cs.TotalPhysicalMemory
  BIOS_Manufacturer         = $bios.Manufacturer
  BIOS_Version              = $bios.SMBIOSBIOSVersion
  BIOS_ReleaseDate          = $bios.ReleaseDate
  BaseBoard_Product         = $baseboard.Product
  BaseBoard_Version         = $baseboard.Version
}

$platformSummary | ConvertTo-Json -Depth 4 | Out-File -Encoding UTF8 (Join-Path $OutDir "PlatformSummary.json")
$platformSummary | Format-List | Out-String | Out-File -Encoding UTF8 (Join-Path $OutDir "PlatformSummary.txt")

Write-Host "Wrote: PlatformSummary.json / PlatformSummary.txt"

# --- PnP Signed Drivers (primary driver inventory) ---
# Win32_PnPSignedDriver gives DeviceName, DriverVersion, DriverDate, ProviderName, InfName, ClassName, etc.
$pnpDrivers = Try-GetCimInstance -ClassName Win32_PnPSignedDriver

if (-not $IncludeHiddenPnP) {
  # Filter to present devices only if available (DeviceID exists for both; Present flag is inconsistent across versions)
  # Using ConfigManagerErrorCode == 0 as "working", but keep others too. We'll filter with availability of "IsPresent" if it exists.
  $pnpDrivers = $pnpDrivers | Where-Object {
    # Keep if device name exists and driver version exists; this trims a lot of noise safely
    $_.DeviceName -and $_.DriverVersion
  }
}

$pnpDriversOut = $pnpDrivers | Select-Object `
  DeviceName,
  Manufacturer,
  DriverProviderName,
  DriverVersion,
  DriverDate,
  InfName,
  ClassName,
  DeviceClass,
  FriendlyName,
  HardwareID,
  DeviceID

Export-Objects -Objects $pnpDriversOut -BaseName "PnPSignedDrivers"

# --- Network Drivers (no Get-NetAdapterDriver; works on Win11/Server 2025) ---
$netOut = @()

try {
  # Pull signed driver inventory once (NET class only) for fast joins
  $netPnP = Get-CimInstance Win32_PnPSignedDriver |
    Where-Object { $_.DeviceClass -eq 'NET' } |
    Select-Object DeviceID, DeviceName, DriverProviderName, DriverVersion, DriverDate, InfName, Manufacturer

  $adapters = Get-NetAdapter -ErrorAction Stop

  foreach ($a in $adapters) {
    # Some builds expose Driver* directly on Get-NetAdapter objects (Driver view)
    $driverProps = @{}
    foreach ($p in 'DriverName','DriverVersion','DriverFileName','DriverInformation') {
      if ($a.PSObject.Properties.Name -contains $p) {
        $driverProps[$p] = $a.$p
      } else {
        $driverProps[$p] = $null
      }
    }

    # Join to PnP signed driver by PnPDeviceID (most reliable for version/date/provider/INF)
    $pnp = $netPnP | Where-Object { $_.DeviceID -eq $a.PnPDeviceID } | Select-Object -First 1

    $netOut += [pscustomobject]@{
      Name              = $a.Name
      InterfaceDesc     = $a.InterfaceDescription
      Status            = $a.Status
      LinkSpeed         = $a.LinkSpeed
      MacAddress        = $a.MacAddress
      PnpDeviceId       = $a.PnPDeviceID

      # Best-effort from Get-NetAdapter (if present)
      Adapter_DriverName        = $driverProps['DriverName']
      Adapter_DriverVersion     = $driverProps['DriverVersion']
      Adapter_DriverFileName    = $driverProps['DriverFileName']
      Adapter_DriverInformation = $driverProps['DriverInformation']

      # Authoritative-ish from Win32_PnPSignedDriver
      PnP_DriverProvider = $pnp.DriverProviderName
      PnP_DriverVersion  = $pnp.DriverVersion
      PnP_DriverDate     = $pnp.DriverDate
      PnP_InfName        = $pnp.InfName
      PnP_Manufacturer   = $pnp.Manufacturer
      PnP_DeviceName     = $pnp.DeviceName
    }
  }

} catch {
  Write-Warning "NIC inventory failed: $($_.Exception.Message)"
}

if ($netOut.Count -gt 0) { Export-Objects -Objects $netOut -BaseName "NetworkAdapterDrivers" }

# --- Storage / HBA related devices (helpful for Azure Local nodes) ---
$scsi = Try-GetCimInstance -ClassName Win32_SCSIController | Select-Object `
  Name, Manufacturer, DeviceID, PNPDeviceID

$disk = Try-GetCimInstance -ClassName Win32_DiskDrive | Select-Object `
  Model, Manufacturer, InterfaceType, MediaType, SerialNumber, FirmwareRevision, PNPDeviceID

Export-Objects -Objects $scsi -BaseName "SCSIControllers"
Export-Objects -Objects $disk -BaseName "DiskDrives"

# Pull “storage-ish” drivers from PnP list by class/provider keywords
$storageRelated = $pnpDriversOut | Where-Object {
  $_.ClassName -match 'SCSIAdapter|HDC|DiskDrive|Storage|System|Net' -or
  $_.DeviceName -match 'NVMe|RAID|HBA|Fibre|FC|iSCSI|Storport|Mellanox|Broadcom|Intel|Marvell|QLogic|Emulex'
} | Sort-Object ClassName, DeviceName

if ($storageRelated.Count -gt 0) { Export-Objects -Objects $storageRelated -BaseName "StorageAndKeyDrivers_Filtered" }

# --- Optional: Loaded kernel drivers/services ---
if ($IncludeLoadedDrivers) {
  $sysDrivers = Try-GetCimInstance -ClassName Win32_SystemDriver | Select-Object `
    Name, DisplayName, State, Status, StartMode, PathName, ServiceType
  Export-Objects -Objects $sysDrivers -BaseName "LoadedSystemDrivers"
}

# --- Optional: Hotfix list ---
if ($IncludeHotfix) {
  $hotfix = @()
  try {
    $hotfix = Get-HotFix | Select-Object HotFixID, Description, InstalledOn, InstalledBy
  } catch {
    Write-Warning "Get-HotFix failed: $($_.Exception.Message)"
  }
  if ($hotfix.Count -gt 0) { Export-Objects -Objects $hotfix -BaseName "Hotfixes" }
}

# --- Human-readable quick summary (top providers / newest drivers) ---
$topProviders = $pnpDriversOut |
  Group-Object DriverProviderName |
  Sort-Object Count -Descending |
  Select-Object -First 20 |
  ForEach-Object {
    [pscustomobject]@{ Provider = $_.Name; Count = $_.Count }
  }

$newest = $pnpDriversOut |
  Where-Object { $_.DriverDate } |
  Sort-Object {[datetime]$_.DriverDate} -Descending |
  Select-Object -First 50

Export-Objects -Objects $topProviders -BaseName "Summary_TopDriverProviders"
Export-Objects -Objects $newest -BaseName "Summary_NewestDrivers"

Write-Host ""
Write-Host "DONE. Output folder: $OutDir"
Write-Host "Tip: Compare this folder against a healthy node to spot deltas (NIC, storage, filter drivers, etc.)."
