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
    # RANDYS styleguide: status text uses the status colours (error 700 / success 700, light mode),
    # and the window carries the official RANDYS favicon (favicon-32x32.png, unchanged, base64).
    $ColorError   = [System.Drawing.ColorTranslator]::FromHtml('#B91C1C')
    $ColorSuccess = [System.Drawing.ColorTranslator]::FromHtml('#15803D')
    try {
        $png = New-Object System.IO.MemoryStream (, [Convert]::FromBase64String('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'))
        $form.Icon = [System.Drawing.Icon]::FromHandle(([System.Drawing.Bitmap]::FromStream($png)).GetHicon())
    } catch { }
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
    $age.ForeColor = $ColorError
    try {
        $rec = Get-Content (Join-Path (Split-Path $usbConfig) 'RWW-USB.json') -Raw -ErrorAction Stop | ConvertFrom-Json
        $days = [int][math]::Floor(((Get-Date) - [datetime]$rec.Built).TotalDays)
        $limit = $(if ($rec.UpdateAfterDays) { [int]$rec.UpdateAfterDays } else { 30 })
        $age.Text = "USB v$($rec.Version), last updated $(([datetime]$rec.Built).ToString('yyyy-MM-dd')) ($(if ($days -le 0) { 'today' } else { "$days day(s) ago" }))"
        if ($days -gt $limit) { $age.Text += " - older than $limit days, update it soon." } else { $age.ForeColor = $ColorSuccess }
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
