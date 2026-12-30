Set objShell = CreateObject("WScript.Shell")
objShell.Run "powershell.exe -WindowStyle Hidden -ExecutionPolicy Bypass -File ""%USERPROFILE%\Downloads\BatteryTray.ps1""", 0, False
