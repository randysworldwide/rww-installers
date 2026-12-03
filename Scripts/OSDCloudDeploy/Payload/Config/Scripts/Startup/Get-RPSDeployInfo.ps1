<#
STAGE 1 of 4 - runs in WinPE, right after the tech clicks Start in the OSDCloud window.

Asks the tech for the computer name, the local Administrator password and the site,
and keeps the answers in memory ($Global:RPSDeploy) for stage 2 (Set-RPSUnattend.ps1).
Nothing is written to the USB, so one USB can deploy several machines at once.

OSDCloud runs EVERY .ps1 it finds under OSDCloud\Config\Scripts\Startup (subfolders
included), so keep exactly one script in this folder.

Skip = plain Windows: no name, no Administrator setup, normal first-run screens.
#>

# ---- Settings a tech may need to change ------------------------------------
# Sites shown in the drop-down, and the Windows time zone each one sets.
$Sites = [ordered]@{
    'Pacific  (CA1 Fresno, WA1 Everett)' = 'Pacific Standard Time'
    'Mountain'                           = 'Mountain Standard Time'
    'Central  (TX1 Carrollton)'          = 'Central Standard Time'
    'Eastern  (KY1 Florence)'            = 'Eastern Standard Time'
}
# -----------------------------------------------------------------------------

# 1-15 letters, numbers or hyphens; not all numbers; no leading or trailing hyphen.
$valid = '^(?!\d+$)(?!-)[A-Za-z0-9-]{1,15}(?<!-)$'

$usbConfig  = Split-Path (Split-Path $PSScriptRoot)          # <USB>:\OSDCloud\Config

$Global:RPSDeploy = @{
    ComputerName  = $null
    AdminPassword = $null
    TimeZone      = 'Pacific Standard Time'
}

try {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing

    # Start with the service tag as the suggested name.
    $tag = ((Get-CimInstance Win32_BIOS -ErrorAction SilentlyContinue).SerialNumber -replace '[^A-Za-z0-9-]', '')
    if ($tag -and $tag.Length -gt 15) { $tag = $tag.Substring(0, 15) }

    function New-Ctl {
        param($Type, [int]$X, [int]$Y, [int]$W, [int]$H, [string]$Text = '')
        $c = New-Object $Type
        $c.Location = New-Object System.Drawing.Point($X, $Y)
        $c.Size = New-Object System.Drawing.Size($W, $H)
        if ($Text) { $c.Text = $Text }
        return $c
    }

    $form = New-Object System.Windows.Forms.Form
    $form.Text = 'RANDYS deployment'
    $form.ClientSize = New-Object System.Drawing.Size(420, 318)
    $form.StartPosition = 'CenterScreen'
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false; $form.MinimizeBox = $false
    $form.TopMost = $true

    $l1 = New-Ctl 'System.Windows.Forms.Label' 15 12 390 18 'Computer name (up to 15 letters, numbers or hyphens):'
    $box = New-Ctl 'System.Windows.Forms.TextBox' 15 32 390 24
    $box.MaxLength = 15; $box.Text = $tag
    $l2 = New-Ctl 'System.Windows.Forms.Label' 15 66 390 18 'Local Administrator password:'
    $pw1 = New-Ctl 'System.Windows.Forms.TextBox' 15 86 390 24
    $pw1.UseSystemPasswordChar = $true
    $l3 = New-Ctl 'System.Windows.Forms.Label' 15 120 390 18 'Confirm password:'
    $pw2 = New-Ctl 'System.Windows.Forms.TextBox' 15 140 390 24
    $pw2.UseSystemPasswordChar = $true
    $l4 = New-Ctl 'System.Windows.Forms.Label' 15 174 390 18 'Site / time zone:'
    $combo = New-Ctl 'System.Windows.Forms.ComboBox' 15 194 390 24
    $combo.DropDownStyle = 'DropDownList'
    foreach ($k in $Sites.Keys) { [void]$combo.Items.Add($k) }
    $combo.SelectedIndex = 0
    # How old this USB is (from the build record the USB builder writes). Red once it is due an update.
    $age = New-Ctl 'System.Windows.Forms.Label' 15 230 390 34 'This USB has no build record - update it with the USB builder.'
    $age.ForeColor = [System.Drawing.Color]::Firebrick
    try {
        $rec = Get-Content (Join-Path (Split-Path $usbConfig) 'RWW-USB.json') -Raw -ErrorAction Stop | ConvertFrom-Json
        $days = [int][math]::Floor(((Get-Date) - [datetime]$rec.Built).TotalDays)
        $limit = $(if ($rec.UpdateAfterDays) { [int]$rec.UpdateAfterDays } else { 30 })
        $age.Text = "USB v$($rec.Version), last updated $(([datetime]$rec.Built).ToString('yyyy-MM-dd')) ($(if ($days -le 0) { 'today' } else { "$days day(s) ago" }))"
        if ($days -gt $limit) { $age.Text += " - older than $limit days, update it soon." } else { $age.ForeColor = [System.Drawing.Color]::DarkGreen }
        Write-Host $age.Text
    } catch { }
    $ok = New-Ctl 'System.Windows.Forms.Button' 235 276 80 28 'OK'
    $skip = New-Ctl 'System.Windows.Forms.Button' 325 276 80 28 'Skip'
    $skip.DialogResult = [System.Windows.Forms.DialogResult]::Cancel

    $ok.Add_Click({
        $n = $box.Text.Trim()
        if ($n -notmatch $valid) { [void][System.Windows.Forms.MessageBox]::Show('Name: 1-15 letters, numbers or hyphens (not all numbers, no leading or trailing hyphen).', 'Invalid name'); return }
        if (-not $pw1.Text) { [void][System.Windows.Forms.MessageBox]::Show('Enter the Administrator password.', 'Password'); return }
        if ($pw1.Text -cne $pw2.Text) { [void][System.Windows.Forms.MessageBox]::Show('The passwords do not match.', 'Password'); return }
        $Global:RPSDeploy.ComputerName  = $n
        $Global:RPSDeploy.AdminPassword = $pw1.Text
        $Global:RPSDeploy.TimeZone      = $Sites[[string]$combo.SelectedItem]
        $form.DialogResult = [System.Windows.Forms.DialogResult]::OK
        $form.Close()
    })
    $form.AcceptButton = $ok
    $form.CancelButton = $skip
    $form.Controls.AddRange(@($l1, $box, $l2, $pw1, $l3, $pw2, $l4, $combo, $age, $ok, $skip))
    [void]$form.ShowDialog()
}
catch {
    # If the window cannot be drawn, ask in the console instead.
    Write-Warning "Dialog failed: $_"
    $n = Read-Host 'Computer name (blank to skip)'
    if ($n -match $valid) {
        $s = Read-Host 'Local Administrator password' -AsSecureString
        $Global:RPSDeploy.ComputerName  = $n
        $Global:RPSDeploy.AdminPassword = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($s))
    }
}

if ($Global:RPSDeploy.ComputerName) {
    Write-Host "Computer name: $($Global:RPSDeploy.ComputerName) | time zone: $($Global:RPSDeploy.TimeZone)"
}
else {
    Write-Host 'Skipped: Windows picks a name and shows its normal first-run screens'
}
