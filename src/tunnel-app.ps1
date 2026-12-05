#requires -Version 5.1
<#
    CAD-V1 隧道管理器 —— 黑白极简桌面应用（WPF）。
    支持多个 SSH 隧道并行：每条隧道有独立的 SSH 别名、本机端口、服务器端口。
#>
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase

$script:AppMutex = New-Object System.Threading.Mutex($false, 'Local\CadV1TunnelApp')
$script:MutexOwned = $false
try { $script:MutexOwned = $script:AppMutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $script:MutexOwned = $true }
if (-not $script:MutexOwned) { exit }

$script:AppDir = Join-Path $env:LOCALAPPDATA 'CadV1Tunnel'
$script:PortFile = Join-Path $script:AppDir 'panel.port'
$script:LogFile = Join-Path $script:AppDir 'app.log'
$script:PanelPort = 0
$script:PanelToken = ''
$script:EditId = ''
$script:Initialized = $false
$script:LastProfiles = @()

function Write-AppLog([string] $Message) {
    try { [System.IO.File]::AppendAllText($script:LogFile, (('{0:o} {1}' -f (Get-Date), $Message) + "`r`n"), (New-Object System.Text.UTF8Encoding($false))) } catch { }
}

function Get-PanelPort {
    if (Test-Path -LiteralPath $script:PortFile) {
        try { return [int]((Get-Content -LiteralPath $script:PortFile -Raw).Trim()) } catch { }
    }
    return 17890
}

function Get-PanelToken([int] $Port) {
    try {
        $page = Invoke-WebRequest -UseBasicParsing -Uri ("http://127.0.0.1:{0}/" -f $Port) -TimeoutSec 3
        if ($page.Content -match 'TOKEN="([0-9a-f]{32})"') { return $Matches[1] }
    } catch { }
    return ''
}

function Invoke-Api([string] $Path, [string] $Method = 'GET', [int] $Timeout = 15) {
    if (-not $script:PanelPort) { $script:PanelPort = Get-PanelPort }
    if (-not $script:PanelToken) { $script:PanelToken = Get-PanelToken $script:PanelPort }
    $uri = ("http://127.0.0.1:{0}{1}" -f $script:PanelPort, $Path)
    try {
        $resp = Invoke-WebRequest -UseBasicParsing -Uri $uri -Method $Method -Headers @{ 'X-Tunnel-Token' = $script:PanelToken } -TimeoutSec $Timeout
        return ($resp.Content | ConvertFrom-Json)
    } catch {
        $script:PanelToken = Get-PanelToken $script:PanelPort
        $resp = Invoke-WebRequest -UseBasicParsing -Uri $uri -Method $Method -Headers @{ 'X-Tunnel-Token' = $script:PanelToken } -TimeoutSec $Timeout
        return ($resp.Content | ConvertFrom-Json)
    }
}

function Start-Engine {
    $launcher = Join-Path $script:AppDir 'run-hidden.vbs'
    if (Test-Path -LiteralPath $launcher) {
        Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\wscript.exe') -ArgumentList ('//nologo "{0}"' -f $launcher) -WindowStyle Hidden
        Start-Sleep -Seconds 2
        $script:PanelPort = 0
        $script:PanelToken = ''
        return $true
    }
    return $false
}

$script:Xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="CAD-V1 隧道" Width="560" Height="740" MinWidth="500" MinHeight="640"
        WindowStartupLocation="CenterScreen" Background="#000000" Foreground="#FFFFFF"
        FontFamily="Segoe UI" ResizeMode="CanResize">
  <Window.Resources>
    <Style x:Key="Flat" TargetType="Button">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Foreground" Value="#FFFFFF"/>
      <Setter Property="BorderBrush" Value="#404040"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="Padding" Value="0,8"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="2">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bd" Property="Background" Value="#FFFFFF"/>
                <Setter Property="Foreground" Value="#000000"/>
              </Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Setter TargetName="bd" Property="Background" Value="#CCCCCC"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter Property="Opacity" Value="0.3"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="Mini" TargetType="Button" BasedOn="{StaticResource Flat}">
      <Setter Property="FontSize" Value="11"/>
      <Setter Property="Padding" Value="9,3"/>
      <Setter Property="MinWidth" Value="0"/>
    </Style>
    <Style x:Key="Label" TargetType="TextBlock">
      <Setter Property="Foreground" Value="#8A8A8A"/>
      <Setter Property="FontSize" Value="12"/>
    </Style>
    <Style x:Key="Field" TargetType="TextBox">
      <Setter Property="Background" Value="#0A0A0A"/>
      <Setter Property="Foreground" Value="#FFFFFF"/>
      <Setter Property="BorderBrush" Value="#333333"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="TextAlignment" Value="Center"/>
      <Setter Property="VerticalContentAlignment" Value="Center"/>
      <Setter Property="Height" Value="26"/>
    </Style>
  </Window.Resources>

  <Grid Margin="24">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
    </Grid.RowDefinitions>

    <StackPanel Grid.Row="0" Orientation="Horizontal">
      <TextBlock Text="CAD-V1 隧道" FontSize="13" Foreground="#8A8A8A" VerticalAlignment="Center"/>
      <TextBlock x:Name="SummaryText" Text="" FontSize="12" Foreground="#5A5A5A" Margin="14,0,0,0" VerticalAlignment="Center"/>
    </StackPanel>

    <Grid Grid.Row="1" Margin="0,16,0,0">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="*"/>
        <ColumnDefinition Width="Auto"/>
      </Grid.ColumnDefinitions>
      <ComboBox x:Name="AliasBox" Grid.Column="0" Height="26" Background="#0A0A0A" Foreground="#FFFFFF"
                BorderBrush="#333333" FontSize="12" VerticalContentAlignment="Center"/>
      <StackPanel Grid.Column="1" Orientation="Horizontal" Margin="8,0,0,0">
        <TextBox x:Name="LocalBox" Style="{StaticResource Field}" Width="52" Text="7890"/>
        <TextBlock Text="→" Foreground="#6A6A6A" VerticalAlignment="Center" Margin="5,0,5,0"/>
        <TextBox x:Name="RemoteBox" Style="{StaticResource Field}" Width="52" Text="10099"/>
        <Button x:Name="BtnSaveProfile" Content="添加" Style="{StaticResource Mini}" Width="54" Height="26" Margin="8,0,0,0"/>
        <Button x:Name="BtnCancelEdit" Content="取消" Style="{StaticResource Mini}" Width="44" Height="26" Margin="6,0,0,0" Visibility="Collapsed"/>
      </StackPanel>
    </Grid>
    <TextBlock Grid.Row="2" x:Name="FormHint" Text="SSH 别名 · 本机端口 → 服务器端口（同一台服务器的服务器端口不能重复）"
               FontSize="11" Foreground="#5A5A5A" Margin="0,6,0,0"/>

    <Border Grid.Row="3" BorderBrush="#262626" BorderThickness="1" Margin="0,12,0,0">
      <ScrollViewer VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
        <StackPanel x:Name="ListPanel" Margin="12,4,12,4"/>
      </ScrollViewer>
    </Border>

    <DockPanel Grid.Row="4" Margin="0,14,0,0">
      <TextBlock DockPanel.Dock="Top" Text="事件" Style="{StaticResource Label}" Margin="0,0,0,5"/>
      <TextBox x:Name="EventBox" IsReadOnly="True" BorderThickness="1" BorderBrush="#2A2A2A"
               Background="#0A0A0A" Foreground="#BDBDBD" FontFamily="Consolas" FontSize="11"
               Padding="6" Height="96" VerticalScrollBarVisibility="Auto" TextWrapping="NoWrap" AcceptsReturn="True"/>
    </DockPanel>

    <TextBlock Grid.Row="5" x:Name="FooterText" Text="每 2 秒自动刷新" Foreground="#5A5A5A" FontSize="11" Margin="0,10,0,0"/>
  </Grid>
</Window>
'@

try { $window = [Windows.Markup.XamlReader]::Parse($script:Xaml) } catch { Write-AppLog "xaml: $($_.Exception.Message)"; throw }

$AliasBox = $window.FindName('AliasBox')
$LocalBox = $window.FindName('LocalBox')
$RemoteBox = $window.FindName('RemoteBox')
$BtnSaveProfile = $window.FindName('BtnSaveProfile')
$BtnCancelEdit = $window.FindName('BtnCancelEdit')
$ListPanel = $window.FindName('ListPanel')
$EventBox = $window.FindName('EventBox')
$SummaryText = $window.FindName('SummaryText')
$FormHint = $window.FindName('FormHint')
$FooterText = $window.FindName('FooterText')

$BrushWhite = [System.Windows.Media.Brushes]::White
$BrushGray = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromRgb(90, 90, 90))
$BrushLine = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromRgb(38, 38, 38))
$BrushMuted = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromRgb(138, 138, 138))
$BrushDim = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromRgb(100, 100, 100))

function New-Text([string] $Text, [double] $Size, $Brush, [string] $Weight = 'Normal') {
    $t = New-Object System.Windows.Controls.TextBlock
    $t.Text = $Text
    $t.FontSize = $Size
    $t.Foreground = $Brush
    $t.TextWrapping = 'Wrap'
    $t.VerticalAlignment = 'Center'
    return $t
}

function New-MiniButton([string] $Text, [string] $Tag, $Handler) {
    $b = New-Object System.Windows.Controls.Button
    $b.Content = $Text
    $b.Style = $window.Resources['Mini']
    $b.Tag = $Tag
    $b.Margin = New-Object System.Windows.Thickness(4, 0, 0, 0)
    $b.Add_Click($Handler)
    return $b
}

function Set-Hint([string] $Text) {
    $FormHint.Text = $Text
    $FormHint.Foreground = if ($Text -match '失败|冲突|错误|无效|不能|无法') { $BrushWhite } else { $BrushDim }
}

function Reset-Form {
    $script:EditId = ''
    $BtnSaveProfile.Content = '添加'
    $BtnCancelEdit.Visibility = 'Collapsed'
    $AliasBox.IsEnabled = $true
    if (-not $script:Initialized) {
        $LocalBox.Text = '7890'
        $RemoteBox.Text = '10099'
    }
    Set-Hint 'SSH 别名 · 本机端口 → 服务器端口（同一台服务器的服务器端口不能重复）'
}

function Render-Profiles($profiles) {
    $script:LastProfiles = @($profiles)
    $ListPanel.Children.Clear()

    $running = @($profiles | Where-Object { $_.state -eq 'running' }).Count
    $SummaryText.Text = ("{0} 条隧道 · {1} 条运行中" -f @($profiles).Count, $running)

    if (@($profiles).Count -eq 0) {
        $empty = New-Text '还没有隧道。选择 SSH 别名并填写端口后点「添加」。' 12 $BrushMuted
        $empty.Margin = New-Object System.Windows.Thickness(0, 18, 0, 18)
        $ListPanel.Children.Add($empty)
        return
    }

    foreach ($p in $profiles) {
        $border = New-Object System.Windows.Controls.Border
        $border.BorderBrush = $BrushLine
        $border.BorderThickness = New-Object System.Windows.Thickness(0, 0, 0, 1)
        $border.Padding = New-Object System.Windows.Thickness(0, 9, 0, 9)

        $panel = New-Object System.Windows.Controls.StackPanel

        $grid = New-Object System.Windows.Controls.Grid
        foreach ($w in @(16, 150, 118, 64)) {
            $col = New-Object System.Windows.Controls.ColumnDefinition
            $col.Width = New-Object System.Windows.GridLength($w)
            $grid.ColumnDefinitions.Add($col)
        }
        $star = New-Object System.Windows.Controls.ColumnDefinition
        $star.Width = New-Object System.Windows.GridLength(1, [System.Windows.GridUnitType]::Star)
        $grid.ColumnDefinitions.Add($star)
        $btnCol = New-Object System.Windows.Controls.ColumnDefinition
        $btnCol.Width = [System.Windows.GridLength]::Auto
        $grid.ColumnDefinitions.Add($btnCol)

        $dot = New-Object System.Windows.Shapes.Ellipse
        $dot.Width = 8
        $dot.Height = 8
        $dot.Fill = if ($p.state -eq 'running') { $BrushWhite } else { $BrushGray }
        $dot.VerticalAlignment = 'Center'
        [System.Windows.Controls.Grid]::SetColumn($dot, 0)
        $grid.Children.Add($dot) | Out-Null

        $alias = New-Text $p.alias 13 $BrushWhite 'SemiBold'
        [System.Windows.Controls.Grid]::SetColumn($alias, 1)
        $grid.Children.Add($alias) | Out-Null

        $ports = New-Text ("{0} → {1}" -f $p.localPort, $p.remotePort) 12 $BrushMuted
        [System.Windows.Controls.Grid]::SetColumn($ports, 2)
        $grid.Children.Add($ports) | Out-Null

        $stateText = switch ($p.state) { 'running' { '运行中' } 'connecting' { '连接中' } 'stopped' { '已停止' } default { $p.state } }
        $st = New-Text $stateText 12 $(if ($p.state -eq 'running') { $BrushWhite } else { $BrushMuted })
        [System.Windows.Controls.Grid]::SetColumn($st, 3)
        $grid.Children.Add($st) | Out-Null

        $buttons = New-Object System.Windows.Controls.StackPanel
        $buttons.Orientation = 'Horizontal'
        $buttons.HorizontalAlignment = 'Right'
        [System.Windows.Controls.Grid]::SetColumn($buttons, 5)
        $id = [string] $p.id
        if ($p.state -eq 'running' -or $p.state -eq 'connecting') {
            $buttons.Children.Add((New-MiniButton '停止' $id { $t = ([string]$this.Tag); Invoke-Action ("/api/profile/stop?id={0}" -f $t) })) | Out-Null
        } else {
            $buttons.Children.Add((New-MiniButton '启动' $id { $t = ([string]$this.Tag); Invoke-Action ("/api/profile/start?id={0}" -f $t) })) | Out-Null
        }
        $buttons.Children.Add((New-MiniButton '自检' $id { $t = ([string]$this.Tag); Invoke-Action ("/api/profile/test?id={0}" -f $t) })) | Out-Null
        $buttons.Children.Add((New-MiniButton '编辑' $id { $t = ([string]$this.Tag); Start-Edit $t })) | Out-Null
        $buttons.Children.Add((New-MiniButton '删除' $id { $t = ([string]$this.Tag); Confirm-Delete $t })) | Out-Null
        $grid.Children.Add($buttons) | Out-Null

        $panel.Children.Add($grid) | Out-Null

        $detail = $p.lastEvent
        if ($p.lastTest) { $detail = ("{0} · 自检 {1} ({2})" -f $detail, $p.lastTest.text, $p.lastTest.time) }
        $line = New-Text $detail 11 $BrushMuted
        $line.Margin = New-Object System.Windows.Thickness(16, 4, 0, 0)
        $panel.Children.Add($line) | Out-Null

        foreach ($warn in @($p.warnings)) {
            $wl = New-Text ("! " + $warn) 11 $BrushWhite
            $wl.Margin = New-Object System.Windows.Thickness(16, 4, 0, 0)
            $panel.Children.Add($wl) | Out-Null
        }

        $border.Child = $panel
        $ListPanel.Children.Add($border) | Out-Null
    }
}

function Update-Ui {
    try {
        $status = Invoke-Api '/api/status' 'GET' 6
    } catch {
        $SummaryText.Text = '守护进程未运行'
        $FooterText.Text = '守护进程未运行，点「添加」或重新打开应用'
        $ListPanel.Children.Clear()
        $empty = New-Text '后台守护进程没有运行。' 12 $BrushMuted
        $empty.Margin = New-Object System.Windows.Thickness(0, 18, 0, 18)
        $ListPanel.Children.Add($empty)
        return
    }

    Render-Profiles $status.profiles
    $lines = @($status.events | Select-Object -Last 12)
    $EventBox.Text = ($lines -join "`r`n")
    $EventBox.ScrollToEnd()
    $FooterText.Text = ("守护进程 PID {0} · 端口 {1} · 每 2 秒刷新" -f $status.panelPid, $status.panelPort)

    if (-not $script:Initialized) {
        $script:Initialized = $true
    }
}

function Start-Edit([string] $Id) {
    $p = @($script:LastProfiles | Where-Object { $_.id -eq $Id }) | Select-Object -First 1
    if (-not $p) { return }
    $script:EditId = $Id
    $BtnSaveProfile.Content = '保存修改'
    $BtnCancelEdit.Visibility = 'Visible'
    $AliasBox.SelectedItem = $p.alias
    $LocalBox.Text = [string] $p.localPort
    $RemoteBox.Text = [string] $p.remotePort
    Set-Hint ("正在编辑 {0}：可改 SSH 别名和两端端口" -f $p.alias)
}

function Confirm-Delete([string] $Id) {
    $p = @($script:LastProfiles | Where-Object { $_.id -eq $Id }) | Select-Object -First 1
    if (-not $p) { return }
    $answer = [System.Windows.MessageBox]::Show(("删除隧道 {0}（{1} → {2}）？" -f $p.alias, $p.localPort, $p.remotePort), 'CAD-V1 隧道', 'YesNo', 'Question')
    if ($answer -ne 'Yes') { return }
    Invoke-Action ("/api/profile/delete?id={0}" -f $Id)
}

function Invoke-Action([string] $Path) {
    $window.Cursor = [System.Windows.Input.Cursors]::Wait
    try {
        $result = Invoke-Api $Path 'POST' 40
        if ($result -and $result.ok -eq $false) {
            Set-Hint ('失败：' + $result.error)
        } else {
            Set-Hint '已提交'
        }
    } catch {
        Write-AppLog "action $Path failed: $($_.Exception.Message)"
        Set-Hint ('失败：' + $_.Exception.Message)
    } finally {
        $window.Cursor = [System.Windows.Input.Cursors]::Arrow
        Update-Ui
    }
}

$BtnSaveProfile.Add_Click({
    $lp = 0
    $rp = 0
    if (-not [int]::TryParse($LocalBox.Text, [ref] $lp) -or -not [int]::TryParse($RemoteBox.Text, [ref] $rp)) {
        Set-Hint '端口必须是数字（1-65535）'
        return
    }
    $alias = [string] $AliasBox.SelectedItem
    if (-not $alias) {
        Set-Hint '请先选择 SSH 别名（来自 ~/.ssh/config）'
        return
    }
    $encodedAlias = [uri]::EscapeDataString($alias)
    if ($script:EditId) {
        Invoke-Action ("/api/profile/update?id={0}&alias={1}&localPort={2}&remotePort={3}" -f $script:EditId, $encodedAlias, $lp, $rp)
        Reset-Form
    } else {
        Invoke-Action ("/api/profile/add?alias={0}&localPort={1}&remotePort={2}" -f $encodedAlias, $lp, $rp)
    }
})

$BtnCancelEdit.Add_Click({
    Reset-Form
})

function Load-Aliases {
    try {
        $data = Invoke-Api '/api/aliases' 'GET' 6
        $items = @($data.aliases)
        $AliasBox.ItemsSource = $items
        if ($items.Count -gt 0) { $AliasBox.SelectedIndex = 0 }
    } catch {
        Set-Hint '读取 ~/.ssh/config 失败'
    }
}

$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromSeconds(2)
$timer.Add_Tick({ Update-Ui })
$timer.Start()

$window.Add_Loaded({ Load-Aliases; Update-Ui })
Write-AppLog "app start (pid=$PID)"
[void]$window.ShowDialog()
