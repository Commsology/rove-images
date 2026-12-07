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
