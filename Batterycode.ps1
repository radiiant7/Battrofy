Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# Win32 helper to cleanly free old tray icon handles so memory stays flat forever
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public class IconHelper {
    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool DestroyIcon(IntPtr hIcon);
}
"@

# Fixed scale steps (100 to 1000)
$script:scaleSteps = @(100, 101, 110, 160, 200, 300, 400, 500, 600, 700, 800, 900, 1000)
$script:configPath = "$env:LOCALAPPDATA\BatteryTrayScale.txt"
$script:smoothVal = $null
$script:lastIconHandle = [IntPtr]::Zero

# Load last saved scale (defaults to 1000 if first time)
$script:maxScale = 1000
if (Test-Path $script:configPath) {
    $saved = (Get-Content $script:configPath -ErrorAction SilentlyContinue) -as [int]
    if ($script:scaleSteps -contains $saved) {
        $script:maxScale = $saved
    }
}

# Read full capacity once at startup for fast updates
$full = (Get-CimInstance -Namespace root/wmi -ClassName BatteryFullChargedCapacity -ErrorAction SilentlyContinue | Select-Object -First 1).FullChargedCapacity

# Create System Tray Icon
$notifyIcon = New-Object System.Windows.Forms.NotifyIcon
$notifyIcon.Visible = $true

# Build Right-Click Context Menu with Snapping Slider (no left/right icon margins)
$contextMenu = New-Object System.Windows.Forms.ContextMenuStrip
$contextMenu.ShowImageMargin = $false
$contextMenu.ShowCheckMargin = $false
$contextMenu.Padding = New-Object System.Windows.Forms.Padding(2, 2, 2, 2)

$trackBar = New-Object System.Windows.Forms.TrackBar
$trackBar.Minimum = 0
$trackBar.Maximum = $script:scaleSteps.Count - 1
$trackBar.Value = [array]::IndexOf($script:scaleSteps, $script:maxScale)
$trackBar.TickFrequency = 1
$trackBar.SmallChange = 1
$trackBar.LargeChange = 1
$trackBar.TickStyle = [System.Windows.Forms.TickStyle]::BottomRight
$trackBar.Width = 190
$trackBar.Height = 36
$trackBar.Margin = New-Object System.Windows.Forms.Padding(0)

$sliderHost = New-Object System.Windows.Forms.ToolStripControlHost($trackBar)
$sliderHost.Margin = New-Object System.Windows.Forms.Padding(0)
$sliderHost.Padding = New-Object System.Windows.Forms.Padding(0)
$contextMenu.Items.Add($sliderHost) | Out-Null

# Scale Label directly under the slider
$scaleLabel = New-Object System.Windows.Forms.ToolStripMenuItem
$scaleLabel.Text = "Max Scale: $($script:maxScale)"
$scaleLabel.Enabled = $false
$scaleLabel.Margin = New-Object System.Windows.Forms.Padding(0)
$contextMenu.Items.Add($scaleLabel) | Out-Null

$contextMenu.Items.Add("-") | Out-Null

# Exit Option at the bottom
$exitItem = $contextMenu.Items.Add("Exit Battery Monitor")
$exitItem.Margin = New-Object System.Windows.Forms.Padding(0)
$exitItem.Add_Click({
    $notifyIcon.Visible = $false
    $notifyIcon.Dispose()
    if ($script:lastIconHandle -ne [IntPtr]::Zero) {
        [IconHelper]::DestroyIcon($script:lastIconHandle) | Out-Null
    }
    [System.Windows.Forms.Application]::Exit()
    Stop-Process -Id $PID
})

$trackBar.Add_ValueChanged({
    $oldScale = $script:maxScale
    $script:maxScale = $script:scaleSteps[$trackBar.Value]
    $scaleLabel.Text = "Max Scale: $($script:maxScale)"
    
    # Save chosen scale automatically so it persists across restarts
    Set-Content -Path $script:configPath -Value $script:maxScale -ErrorAction SilentlyContinue

    # Proportionally rescale smoothed value immediately
    if ($null -ne $script:smoothVal -and $oldScale -gt 0) {
        $script:smoothVal = ($script:smoothVal / $oldScale) * $script:maxScale
    }
    Update-BatteryDisplay
})

$notifyIcon.ContextMenuStrip = $contextMenu

# Function to draw crisp, unclipped native Windows 11 font inside a 32x32 square
function Update-TrayIcon($text, $color) {
    $bmp = New-Object System.Drawing.Bitmap(32, 32)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
    $g.Clear([System.Drawing.Color]::Transparent)

    # Drop from 20px to 15px only when 4 digits (e.g., 1000) so the last zero never clips
    $fontSize = if ($text.Length -ge 4) { 15 } else { 20 }
    $font = New-Object System.Drawing.Font("Segoe UI Semibold", $fontSize, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
    $brush = New-Object System.Drawing.SolidBrush($color)
    
    $format = New-Object System.Drawing.StringFormat([System.Drawing.StringFormatFlags]::NoWrap)
    $format.Alignment = [System.Drawing.StringAlignment]::Center
    $format.LineAlignment = [System.Drawing.StringAlignment]::Center

    $rect = New-Object System.Drawing.RectangleF(-12, 0, 56, 32)
    $g.DrawString($text, $font, $brush, $rect, $format)

    $hIcon = $bmp.GetHicon()
    $icon = [System.Drawing.Icon]::FromHandle($hIcon)
    $notifyIcon.Icon = $icon

    # Destroy the previous icon handle so GDI memory never grows
    if ($script:lastIconHandle -ne [IntPtr]::Zero) {
        [IconHelper]::DestroyIcon($script:lastIconHandle) | Out-Null
    }
    $script:lastIconHandle = $hIcon

    $g.Dispose()
    $bmp.Dispose()
}

function Update-BatteryDisplay {
    $rem = (Get-CimInstance -Namespace root/wmi -ClassName BatteryStatus -ErrorAction SilentlyContinue | Select-Object -First 1).RemainingCapacity
    $power = [System.Windows.Forms.SystemInformation]::PowerStatus

    if ($full -and $rem -and $full -gt 0) {
        $rawVal = ($rem / $full) * $script:maxScale
    } else {
        $rawVal = $power.BatteryLifePercent * $script:maxScale
    }

    if ($null -eq $script:smoothVal) {
        $script:smoothVal = $rawVal
    } else {
        $nextVal = ($script:smoothVal * 0.94) + ($rawVal * 0.06)

        if ($power.PowerLineStatus -eq 'Online') {
            # Cap when plugged in: never let it fall below where it is
            $script:smoothVal = [math]::Max($nextVal, $script:smoothVal)
        } else {
            # Cap when unplugged: never let it rise above where it is
            $script:smoothVal = [math]::Min($nextVal, $script:smoothVal)
        }
    }

    $coolVal = [math]::Round($script:smoothVal, 0)
    $lowThreshold = $script:maxScale * 0.20

    if ($power.PowerLineStatus -eq 'Online') {
        $color = [System.Drawing.Color]::LightGreen
    } elseif ($coolVal -le $lowThreshold) {
        $color = [System.Drawing.Color]::Orange
    } else {
        $color = [System.Drawing.Color]::White
    }

    $displayText = $coolVal.ToString("0")

    Update-TrayIcon $displayText $color
    $notifyIcon.Text = "Battery Level: $displayText%"
}

# Run once immediately at launch, then refresh smoothly every 1.5 seconds (1500ms)
Update-BatteryDisplay
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 1500
$timer.Add_Tick({ Update-BatteryDisplay })
$timer.Start()

[System.Windows.Forms.Application]::Run()
