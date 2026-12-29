# Build Windows images with Packer on OpenShift Virtualization

Build a Windows Server 2022 golden image with Packer. An answer file installs the OS, scripts add drivers and settings, and sysprep seals the image.

This is part 2 of 2. [Part 1](04-packer-image-builds.md) builds a Linux image and shows how to import a qcow2. By the end of this tutorial you will have:

- a Packer template for Windows Server 2022 with the VirtIO drivers mounted;
- an answer file and five PowerShell scripts that run the install and the sysprep;
- a sealed `win2022-golden.qcow2` file, ready to import with the steps from part 1.

Windows golden images need an ISO install, because Microsoft publishes no cloud image. Packer handles the whole cycle: it mounts the ISO, injects drivers, runs the unattended installer, runs the post-install scripts and runs sysprep.

![Packer on a Linux build machine boots a temporary QEMU VM with the Windows Server 2022 ISO, the VirtIO driver ISO and an Autounattend.xml floppy, connects over WinRM to run four PowerShell scripts, and writes a sysprepped win2022-golden.qcow2.](images/04-packer-image-builds-2-windows.drawio.svg)

The diagram shows the build. Callout 1 is the build machine with Packer and QEMU. Callout 2 is the Windows ISO and VirtIO ISO and the autounattend.xml floppy that are attached to the temporary QEMU VM (steps 1 to 3). Callout 3 is the Windows Server 2022 VM, which Packer reaches over WinRM to run four PowerShell scripts (step 4). Callout 4 is the sealed qcow2 that the build writes (step 5). Bold labels are created on this page. Download the editable diagram from [images/04-packer-image-builds-2-windows.drawio.svg](images/04-packer-image-builds-2-windows.drawio.svg).

**Not proven:** these files have not been run as printed here. Reading them shows at least three likely faults that are not yet fixed: the answer file creates an EFI partition while the temporary QEMU VM is not set to boot with EFI firmware; it does not accept the licence terms or name the Windows edition to install; and the `-drive` entries in `qemuargs` replace the drives that Packer adds itself, including the target disk and the Windows ISO. Expect to correct the files before a build completes. The [Tekton pipeline pages](../tutorials/windows/windows-image-pipeline.md) are another way to build the same image.

## Before you begin

- Complete the build-machine preparation in [Build a Linux image with Packer for OpenShift Virtualization](04-packer-image-builds.md). The machine has Packer, QEMU and `/dev/kvm`.
- You have a Windows Server 2022 ISO at `./isos/windows-server-2022.iso`.
- The build machine has 60 to 80 GB of free disk for Windows.
- The build machine has outbound access for Windows updates.

## Terms used in this tutorial

- **Autounattend.xml:** the Windows answer file that Windows Setup reads from attached media to install without prompts.
- **VirtIO drivers:** the drivers Windows needs for KVM virtual disks and network cards. They come on the `virtio-win` ISO.
- **WinRM:** Windows Remote Management, the protocol Packer uses to run commands in a Windows VM. It replaces SSH.
- **Sysprep:** the Windows tool that generalises an installation, so that clones get a new identity.
- **QEMU guest agent:** the in-guest service that reports to KubeVirt. The `virtio-win-gt-x64.msi` installer includes it.
- **PowerShell provisioner:** a Packer step that runs a PowerShell script in the VM.

## Step 1: Download the VirtIO driver ISO

The Windows installer cannot see a VirtIO disk until it loads the VirtIO storage driver. The driver ISO supplies it.

```bash
mkdir -p drivers
curl -L -o drivers/virtio-win.iso \
  https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso
```

## Step 2: Get the template, answer file and scripts

Every file of the template is printed in [Files used in this page](#files-used-in-this-page). Create a folder `windows-2022` on the build machine, save each file at the path shown in this layout, and put the VirtIO ISO from step 1 in `drivers`:

```text
windows-2022/
  windows-2022.pkr.hcl
  drivers/virtio-win.iso
  scripts/
    install-virtio-ga.ps1
    enable-winrm.ps1
    configure-base.ps1
    install-updates.ps1
    seal.ps1
  answer_files/autounattend.xml
```

The template [windows-2022.pkr.hcl](#f-manifests-guides-packer-windows-2022-windows-2022-pkr-hcl) has these settings:

- `windows_iso_path` and `virtio_iso_path` are variables for the two ISO files. `iso_checksum = "none"` skips the checksum.
- `disk_size = "60G"`, `memory = 8192` and `cpus = 4` size the temporary VM and its disk. `format = "qcow2"` sets the output.
- `communicator = "winrm"` with `winrm_username`, `winrm_timeout = "60m"` and `winrm_use_ssl = false` make Packer wait up to 60 minutes for WinRM to come up on plain HTTP.
- `qemuargs` mounts the VirtIO ISO as a second CD-ROM. `floppy_files` puts `autounattend.xml` and `enable-winrm.ps1` on a floppy, drive `A:`, where Windows Setup reads the answer file and the first logon runs the script.
- `shutdown_command` runs `shutdown /s`, with a 30 minute `shutdown_timeout`.
- The `build` block runs four PowerShell scripts in order: `install-virtio-ga.ps1`, `configure-base.ps1`, `install-updates.ps1`, `seal.ps1`.

## Step 3: Review the answer file

The answer file [autounattend.xml](#f-manifests-guides-packer-windows-2022-answer-files-autounattend-xml) has three passes. The fields that matter are:

- `windowsPE`, `DiskConfiguration`: creates a 500 MB EFI partition and a primary NTFS partition labelled `Windows` on disk 0, and wipes the disk (`WillWipeDisk` is `true`).
- `windowsPE`, `DriverPaths`: points Setup at `viostor` (storage) and `NetKVM` (network) on the driver CD, so the disk is visible. The paths use the `2k22` folder.
- `specialize`: sets the time zone to `UTC` and lets Windows choose the computer name (`*`).
- `oobeSystem`, `OOBE`: hides the EULA, local account, OEM and online account pages.
- `oobeSystem`, `UserAccounts` and `AutoLogon`: set the administrator password and log on automatically three times (`LogonCount` is `3`). The file holds the build-time password in clear text. **Before you build, replace `REPLACE-WITH-A-STRONG-PASSWORD` in both `<Value>` elements of the answer file, and set the same password as `winrm_password` in `windows-2022.pkr.hcl`.** The seal script turns off WinRM and clears the auto-logon entries, but sysprep does not change the Administrator account's password, so the finished image keeps it. Keep the file out of version control once it holds a real password.
- `oobeSystem`, `FirstLogonCommands`: runs `enable-winrm.ps1` so that Packer can connect.

## Step 4: Review the PowerShell scripts

| Script | What it does |
|---|---|
| [enable-winrm.ps1](#f-manifests-guides-packer-windows-2022-scripts-enable-winrm-ps1) | Sets the execution policy, runs `winrm quickconfig`, allows unencrypted and basic authentication, opens TCP 5985, and sets WinRM to start automatically |
| [install-virtio-ga.ps1](#f-manifests-guides-packer-windows-2022-scripts-install-virtio-ga-ps1) | Finds `virtio-win-gt-x64.msi` on D:, E: or F: and installs the VirtIO guest tools and the QEMU guest agent, then lists the `QEMU-GA` service |
| [configure-base.ps1](#f-manifests-guides-packer-windows-2022-scripts-configure-base-ps1) | Turns on RDP and its firewall rule, disables Server Manager at logon, and sets the High Performance power plan. Add your base configuration here |
| [install-updates.ps1](#f-manifests-guides-packer-windows-2022-scripts-install-updates-ps1) | Installs the `PSWindowsUpdate` module and installs all Windows updates without an automatic reboot. This needs the PowerShell Gallery or WSUS |
| [seal.ps1](#f-manifests-guides-packer-windows-2022-scripts-seal-ps1) | Stops and disables WinRM, removes its firewall rule, clears the auto-logon credentials and temporary files, then runs `sysprep.exe /generalize /oobe /shutdown /quiet` |

WinRM is only for Packer. The seal script turns it off so that the image does not ship with an open management port.

## Step 5: Build the image

```bash
cd windows-2022/
packer init .
packer build .
```

The build writes `output-windows-2022/win2022-golden.qcow2`. The build takes about 30 to 60 minutes, depending on the volume of Windows updates.

## Next steps

- Import the qcow2 with the registry, HTTP or `virtctl image-upload` routes in step 5 of [Build a Linux image with Packer for OpenShift Virtualization](04-packer-image-builds.md), then register a data source as in step 6.
- Run the build from a cluster pipeline with [Automate golden image builds with OpenShift Pipelines](05-pipeline-image-builds.md), which includes a Windows build task.
- For a build that runs entirely inside the cluster with no external build machine, see [Build a UEFI Windows golden image with Tekton pipelines](../tutorials/windows/windows-image-pipeline-uefi.md).

## Where these come from

- [virtio-win driver ISO download](https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso)
- [HashiCorp Packer install page](https://developer.hashicorp.com/packer/install)

## Files used in this page

The files are in the public repository `commsology/rove-images`. `git clone https://github.com/commsology/rove-images.git` gives you the same files at the paths shown. Each file is printed in full below, so you can also create it by hand. The commands in this page name each file by the path under its heading; create the file at that path in your working folder.

<a id="f-manifests-guides-packer-windows-2022-windows-2022-pkr-hcl"></a>
### `windows-2022/windows-2022.pkr.hcl`

Save as `windows-2022/windows-2022.pkr.hcl`. In the repository it is `manifests/guides/packer/windows-2022/windows-2022.pkr.hcl`.

```hcl
packer {
  required_plugins {
    qemu = {
      version = ">= 1.1.0"
      source  = "github.com/hashicorp/qemu"
    }
  }
}

variable "windows_iso_path" {
  type    = string
  default = "./isos/windows-server-2022.iso"
}

variable "virtio_iso_path" {
  type    = string
  default = "./drivers/virtio-win.iso"
}

source "qemu" "windows-2022" {
  iso_url          = var.windows_iso_path
  iso_checksum     = "none"
  disk_size        = "60G"
  format           = "qcow2"
  accelerator      = "kvm"
  vm_name          = "win2022-golden.qcow2"
  net_device       = "virtio-net"
  disk_interface   = "virtio"
  headless         = true
  memory           = 8192
  cpus             = 4

  # Communicate via WinRM, not SSH
  communicator     = "winrm"
  winrm_username   = "Administrator"
  winrm_password   = "REPLACE-WITH-A-STRONG-PASSWORD"
  winrm_timeout    = "60m"
  winrm_use_ssl    = false

  # Mount the VirtIO driver ISO as a second CD-ROM
  cd_files = []
  qemuargs = [
    ["-drive", "file=${var.virtio_iso_path},media=cdrom,index=1"],
    ["-drive", "file=answer_files/autounattend.xml,format=raw,media=cdrom,index=2"],
  ]

  # Use a floppy for the answer file (more reliable for Windows)
  floppy_files = [
    "answer_files/autounattend.xml",
    "scripts/enable-winrm.ps1"
  ]

  shutdown_command  = "shutdown /s /t 10 /f /d p:4:1 /c \"Packer build complete\""
  shutdown_timeout  = "30m"
}

build {
  sources = ["source.qemu.windows-2022"]

  provisioner "powershell" {
    script = "scripts/install-virtio-ga.ps1"
  }

  provisioner "powershell" {
    script = "scripts/configure-base.ps1"
  }

  provisioner "powershell" {
    script = "scripts/install-updates.ps1"
  }

  provisioner "powershell" {
    script = "scripts/seal.ps1"
  }
}
```

<a id="f-manifests-guides-packer-windows-2022-answer-files-autounattend-xml"></a>
### `windows-2022/answer_files/autounattend.xml`

Save as `windows-2022/answer_files/autounattend.xml`. In the repository it is `manifests/guides/packer/windows-2022/answer_files/autounattend.xml`.

```xml
<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
  <settings pass="windowsPE">
    <component name="Microsoft-Windows-International-Core-WinPE" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <SetupUILanguage>
        <UILanguage>en-US</UILanguage>
      </SetupUILanguage>
      <InputLocale>en-US</InputLocale>
      <SystemLocale>en-US</SystemLocale>
      <UILanguage>en-US</UILanguage>
      <UserLocale>en-US</UserLocale>
    </component>
    <component name="Microsoft-Windows-PnpCustomizationsWinPE" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <!-- Load VirtIO storage driver from the driver CD -->
      <DriverPaths>
        <PathAndCredentials wcm:action="add" wcm:keyValue="1">
          <Path>E:\viostor\2k22\amd64</Path>
        </PathAndCredentials>
        <PathAndCredentials wcm:action="add" wcm:keyValue="2">
          <Path>E:\NetKVM\2k22\amd64</Path>
        </PathAndCredentials>
      </DriverPaths>
    </component>
    <component name="Microsoft-Windows-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <DiskConfiguration>
        <Disk wcm:action="add">
          <CreatePartitions>
            <CreatePartition wcm:action="add">
              <Order>1</Order>
              <Size>500</Size>
              <Type>EFI</Type>
            </CreatePartition>
            <CreatePartition wcm:action="add">
              <Order>2</Order>
              <Extend>true</Extend>
              <Type>Primary</Type>
            </CreatePartition>
          </CreatePartitions>
          <ModifyPartitions>
            <ModifyPartition wcm:action="add">
              <Order>1</Order>
              <PartitionID>1</PartitionID>
              <Format>FAT32</Format>
              <Label>EFI</Label>
            </ModifyPartition>
            <ModifyPartition wcm:action="add">
              <Order>2</Order>
              <PartitionID>2</PartitionID>
              <Format>NTFS</Format>
              <Label>Windows</Label>
              <Letter>C</Letter>
            </ModifyPartition>
          </ModifyPartitions>
          <DiskID>0</DiskID>
          <WillWipeDisk>true</WillWipeDisk>
        </Disk>
      </DiskConfiguration>
      <ImageInstall>
        <OSImage>
          <InstallTo>
            <DiskID>0</DiskID>
            <PartitionID>2</PartitionID>
          </InstallTo>
        </OSImage>
      </ImageInstall>
    </component>
  </settings>
  <settings pass="specialize">
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <ComputerName>*</ComputerName>
      <TimeZone>UTC</TimeZone>
    </component>
  </settings>
  <settings pass="oobeSystem">
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <OOBE>
        <HideEULAPage>true</HideEULAPage>
        <HideLocalAccountScreen>true</HideLocalAccountScreen>
        <HideOEMRegistrationScreen>true</HideOEMRegistrationScreen>
        <HideOnlineAccountScreens>true</HideOnlineAccountScreens>
        <HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>
        <ProtectYourPC>3</ProtectYourPC>
      </OOBE>
      <UserAccounts>
        <AdministratorPassword>
          <Value>REPLACE-WITH-A-STRONG-PASSWORD</Value>
          <PlainText>true</PlainText>
        </AdministratorPassword>
      </UserAccounts>
      <AutoLogon>
        <Enabled>true</Enabled>
        <Username>Administrator</Username>
        <Password>
          <Value>REPLACE-WITH-A-STRONG-PASSWORD</Value>
          <PlainText>true</PlainText>
        </Password>
        <LogonCount>3</LogonCount>
      </AutoLogon>
      <FirstLogonCommands>
        <SynchronousCommand wcm:action="add">
          <Order>1</Order>
          <CommandLine>powershell -ExecutionPolicy Bypass -File A:\enable-winrm.ps1</CommandLine>
          <Description>Enable WinRM</Description>
        </SynchronousCommand>
      </FirstLogonCommands>
    </component>
  </settings>
</unattend>
```

<a id="f-manifests-guides-packer-windows-2022-scripts-enable-winrm-ps1"></a>
### `windows-2022/scripts/enable-winrm.ps1`

Save as `windows-2022/scripts/enable-winrm.ps1`. In the repository it is `manifests/guides/packer/windows-2022/scripts/enable-winrm.ps1`.

```powershell
# Enable WinRM for Packer communication
Set-ExecutionPolicy Bypass -Scope LocalMachine -Force

winrm quickconfig -force
winrm set winrm/config/service '@{AllowUnencrypted="true"}'
winrm set winrm/config/service/auth '@{Basic="true"}'

# Open firewall
netsh advfirewall firewall add rule name="WinRM-HTTP" dir=in localport=5985 protocol=TCP action=allow

# Ensure the service starts automatically
Set-Service -Name WinRM -StartupType Automatic
Restart-Service WinRM
```

<a id="f-manifests-guides-packer-windows-2022-scripts-install-virtio-ga-ps1"></a>
### `windows-2022/scripts/install-virtio-ga.ps1`

Save as `windows-2022/scripts/install-virtio-ga.ps1`. In the repository it is `manifests/guides/packer/windows-2022/scripts/install-virtio-ga.ps1`.

```powershell
# Install VirtIO guest tools + QEMU Guest Agent from the driver CD
$virtioMsi = Get-ChildItem -Path D:\,E:\,F:\ -Filter "virtio-win-gt-x64.msi" -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1

if ($virtioMsi) {
    Start-Process msiexec.exe -ArgumentList "/i `"$($virtioMsi.FullName)`" /quiet /norestart" -Wait -NoNewWindow
    Write-Host "VirtIO guest tools installed from $($virtioMsi.FullName)"
} else {
    Write-Warning "VirtIO guest tools MSI not found — install manually"
}

# Verify QEMU GA service exists
Get-Service "QEMU-GA" -ErrorAction SilentlyContinue
```

<a id="f-manifests-guides-packer-windows-2022-scripts-configure-base-ps1"></a>
### `windows-2022/scripts/configure-base.ps1`

Save as `windows-2022/scripts/configure-base.ps1`. In the repository it is `manifests/guides/packer/windows-2022/scripts/configure-base.ps1`.

```powershell
# Enable RDP
Set-ItemProperty -Path 'HKLM:\System\CurrentControlSet\Control\Terminal Server' -Name fDenyTSConnections -Value 0
Enable-NetFirewallRule -DisplayGroup "Remote Desktop"

# Disable Server Manager at logon
Get-ScheduledTask -TaskName ServerManager | Disable-ScheduledTask

# Set power plan to High Performance
powercfg /setactive 8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c

# Add your organisation's base configuration here
```

<a id="f-manifests-guides-packer-windows-2022-scripts-install-updates-ps1"></a>
### `windows-2022/scripts/install-updates.ps1`

Save as `windows-2022/scripts/install-updates.ps1`. In the repository it is `manifests/guides/packer/windows-2022/scripts/install-updates.ps1`.

```powershell
# Install Windows updates (requires PSWindowsUpdate module or WSUS)
Install-PackageProvider -Name NuGet -Force
Install-Module -Name PSWindowsUpdate -Force -Confirm:$false
Import-Module PSWindowsUpdate

Get-WindowsUpdate -Install -AcceptAll -AutoReboot:$false

Write-Host "Windows updates installed"
```

<a id="f-manifests-guides-packer-windows-2022-scripts-seal-ps1"></a>
### `windows-2022/scripts/seal.ps1`

Save as `windows-2022/scripts/seal.ps1`. In the repository it is `manifests/guides/packer/windows-2022/scripts/seal.ps1`.

```powershell
# Disable WinRM (it was only needed for Packer communication)
Stop-Service WinRM
Set-Service -Name WinRM -StartupType Disabled
netsh advfirewall firewall delete rule name="WinRM-HTTP"

# Clear auto-logon credentials
Remove-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" -Name AutoAdminLogon -ErrorAction SilentlyContinue
Remove-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" -Name DefaultPassword -ErrorAction SilentlyContinue

# Clean up temp files
Remove-Item -Recurse -Force $env:TEMP\* -ErrorAction SilentlyContinue
Remove-Item -Recurse -Force C:\Windows\Temp\* -ErrorAction SilentlyContinue

# Run sysprep
& "$env:SystemRoot\System32\Sysprep\sysprep.exe" /generalize /oobe /shutdown /quiet
```
