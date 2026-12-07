# Install Windows updates (requires PSWindowsUpdate module or WSUS)
Install-PackageProvider -Name NuGet -Force
Install-Module -Name PSWindowsUpdate -Force -Confirm:$false
Import-Module PSWindowsUpdate

Get-WindowsUpdate -Install -AcceptAll -AutoReboot:$false

Write-Host "Windows updates installed"
