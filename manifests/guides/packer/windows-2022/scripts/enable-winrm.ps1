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
