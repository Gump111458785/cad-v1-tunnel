#requires -Version 5.1
<#
    CAD-V1 隧道 —— 桌面应用（WPF）
    - 所有与守护进程的通信都在后台线程完成，界面不会卡住
    - 列表按 id 增量更新，不再每次整体重建（按钮点击不会丢失）
    - 守护进程没运行时自动拉起
#>
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml

$AppTitle = 'CAD-V1 隧道'
$AppDir = if ($env:CADV1_TUNNEL_DIR) { $env:CADV1_TUNNEL_DIR } else { Join-Path $env:LOCALAPPDATA 'CadV1Tunnel' }
if (-not (Test-Path -LiteralPath $AppDir)) { New-Item -ItemType Directory -Path $AppDir -Force | Out-Null }
$PortFile = Join-Path $AppDir 'panel.port'
$TokenFile = Join-Path $AppDir 'panel.token'
$LogFile = Join-Path $AppDir 'app.log'
$SettingsFile = Join-Path $AppDir 'app-settings.json'
$IconFile = Join-Path $AppDir 'app.ico'
$ScriptDir = $PSScriptRoot

function Write-AppLog([string] $Message) {
    try { [System.IO.File]::AppendAllText($LogFile, (('{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $Message) + "`r`n"), (New-Object System.Text.UTF8Encoding($false))) } catch { }
}

try {
    if (-not ('CadV1.Native' -as [type])) {
        Add-Type -Namespace CadV1 -Name Native -MemberDefinition @'
[DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindow(string cls, string title);
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hwnd);
[DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr hwnd, int cmd);
[DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hwnd);
'@
    }
} catch { Write-AppLog "native interop unavailable: $($_.Exception.Message)" }

# ---------------------------------------------------------------- 单实例：已打开则激活已有窗口
$script:AppMutex = New-Object System.Threading.Mutex($false, 'Local\CadV1TunnelApp')
$script:MutexOwned = $false
try { $script:MutexOwned = $script:AppMutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $script:MutexOwned = $true }
if (-not $script:MutexOwned) {
    try {
        $h = [CadV1.Native]::FindWindow($null, $AppTitle)
        if ($h -ne [IntPtr]::Zero) {
            if ([CadV1.Native]::IsIconic($h)) { [void][CadV1.Native]::ShowWindowAsync($h, 9) }
            [void][CadV1.Native]::SetForegroundWindow($h)
        }
    } catch { }
    exit
}

# ---------------------------------------------------------------- 状态
$script:Ep = $null
$script:Pending = New-Object System.Collections.ArrayList
$script:StatusInFlight = $false
$script:StatusAgain = $false
$script:Online = $false
$script:OfflineCount = 0
$script:EverOnline = $false
$script:AutoStartTried = $false
$script:EngineStartedAt = $null
$script:AliasesLoaded = $false
$script:AliasesInFlight = $false
$script:Cards = @{}
$script:CardOrder = $null
$script:EditId = ''
$script:LastEventsText = $null
$script:DeleteArm = $null
$script:CopyReset = @{}
$script:LogInFlight = @{}
$script:HintResetAt = $null
$script:EventsOpen = $true
$script:DefaultHint = '同一台服务器上的服务器端口不能重复；本机端口可以多条隧道共用。'

$script:Pool = [runspacefactory]::CreateRunspacePool(1, 4)
$script:Pool.Open()

# 后台线程执行的 HTTP 请求（不走系统代理）
$script:HttpScript = @'
param([int] $Port, [string] $Token, [string] $Path, [string] $Method, [int] $TimeoutMs)
$result = [pscustomobject]@{ Ok = $false; Code = 0; Body = ''; Error = '' }
try {
    $req = [System.Net.HttpWebRequest]::Create(('http://127.0.0.1:{0}{1}' -f $Port, $Path))
    $req.Method = $Method
    $req.Proxy = $null
    $req.Timeout = $TimeoutMs
    $req.ReadWriteTimeout = $TimeoutMs
    $req.KeepAlive = $false
    $req.Headers.Add('X-Tunnel-Token', $Token)
    if ($Method -eq 'POST') { $req.ContentLength = 0 }
    $resp = $req.GetResponse()
    try {
        $reader = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $result.Body = $reader.ReadToEnd()
        $reader.Dispose()
        $result.Code = [int] $resp.StatusCode
        $result.Ok = $true
    } finally { $resp.Close() }
} catch {
    $ex = $_.Exception
    while ($ex.InnerException -and -not ($ex -is [System.Net.WebException])) { $ex = $ex.InnerException }
    $result.Error = $ex.Message
    if ($ex -is [System.Net.WebException] -and $ex.Response) {
        try {
            $result.Code = [int] $ex.Response.StatusCode
            $reader = New-Object System.IO.StreamReader($ex.Response.GetResponseStream(), [System.Text.Encoding]::UTF8)
            $result.Body = $reader.ReadToEnd()
            $reader.Dispose()
        } catch { }
        try { $ex.Response.Close() } catch { }
    }
}
$result
'@

# 后台线程：拉起守护进程（计划任务 → 启动器 → 直接运行脚本）
$script:EngineScript = @'
param([string] $AppDir, [string] $ScriptDir)
$ok = $false
$how = ''
try {
    $p = Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\schtasks.exe') -ArgumentList '/Run /TN "CadV1-Tunnel-Panel"' -WindowStyle Hidden -PassThru -Wait
    if ($p.ExitCode -eq 0) { $ok = $true; $how = 'task' }
} catch { }
if (-not $ok) {
    $vbs = Join-Path $AppDir 'run-hidden.vbs'
    if (Test-Path -LiteralPath $vbs) {
        Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\wscript.exe') -ArgumentList ('//nologo "{0}"' -f $vbs) -WindowStyle Hidden
        $ok = $true; $how = 'launcher'
    }
}
if (-not $ok) {
    foreach ($d in @($AppDir, $ScriptDir)) {
        if (-not $d) { continue }
        $ctl = Join-Path $d 'tunnel-control.ps1'
        if (Test-Path -LiteralPath $ctl) {
            Start-Process -FilePath 'powershell.exe' -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Action Run' -f $ctl) -WindowStyle Hidden
            $ok = $true; $how = 'script'
            break
        }
    }
}
[pscustomobject]@{ Ok = $ok; Code = 0; Body = ''; Error = $(if ($ok) { '' } else { '找不到守护进程，请先运行安装。' }); How = $how }
'@

# ---------------------------------------------------------------- 界面
$script:Xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="CAD-V1 隧道" Width="680" Height="800" MinWidth="600" MinHeight="600"
        WindowStartupLocation="CenterScreen" Background="#0B0B0C" Foreground="#F2F2F3"
        FontFamily="Segoe UI Variable Text, Segoe UI, Microsoft YaHei UI" FontSize="13"
        UseLayoutRounding="True" SnapsToDevicePixels="True" TextOptions.TextFormattingMode="Display">
  <Window.Resources>
    <SolidColorBrush x:Key="BgBrush" Color="#0B0B0C"/>
    <SolidColorBrush x:Key="SurfaceBrush" Color="#141416"/>
    <SolidColorBrush x:Key="Surface2Brush" Color="#1C1C1F"/>
    <SolidColorBrush x:Key="LineBrush" Color="#26262A"/>
    <SolidColorBrush x:Key="LineStrongBrush" Color="#3A3A40"/>
    <SolidColorBrush x:Key="TextBrush" Color="#F2F2F3"/>
    <SolidColorBrush x:Key="MutedBrush" Color="#9A9AA3"/>
    <SolidColorBrush x:Key="DimBrush" Color="#66666E"/>

    <ControlTemplate x:Key="BtnTpl" TargetType="Button">
      <Border x:Name="bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
              BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="6" SnapsToDevicePixels="True">
        <ContentPresenter Margin="{TemplateBinding Padding}" HorizontalAlignment="Center" VerticalAlignment="Center" RecognizesAccessKey="False"/>
      </Border>
      <ControlTemplate.Triggers>
        <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.4"/></Trigger>
      </ControlTemplate.Triggers>
    </ControlTemplate>

    <Style x:Key="Btn" TargetType="Button">
      <Setter Property="Template" Value="{StaticResource BtnTpl}"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Foreground" Value="#E6E6E8"/>
      <Setter Property="BorderBrush" Value="#3A3A40"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="14,6"/>
      <Setter Property="FontSize" Value="12.5"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Style.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter Property="Background" Value="#202024"/>
          <Setter Property="BorderBrush" Value="#55555C"/>
        </Trigger>
        <Trigger Property="IsPressed" Value="True"><Setter Property="Background" Value="#2A2A2F"/></Trigger>
        <Trigger Property="IsKeyboardFocused" Value="True"><Setter Property="BorderBrush" Value="#BDBDC2"/></Trigger>
      </Style.Triggers>
    </Style>
    <Style x:Key="BtnPrimary" TargetType="Button" BasedOn="{StaticResource Btn}">
      <Setter Property="Background" Value="#F2F2F3"/>
      <Setter Property="Foreground" Value="#0B0B0C"/>
      <Setter Property="BorderBrush" Value="#F2F2F3"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Style.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter Property="Background" Value="#FFFFFF"/>
          <Setter Property="BorderBrush" Value="#FFFFFF"/>
        </Trigger>
        <Trigger Property="IsPressed" Value="True"><Setter Property="Background" Value="#D4D4D8"/></Trigger>
      </Style.Triggers>
    </Style>
    <Style x:Key="BtnSm" TargetType="Button" BasedOn="{StaticResource Btn}">
      <Setter Property="Padding" Value="11,4"/>
      <Setter Property="FontSize" Value="12"/>
    </Style>
    <Style x:Key="BtnSmPrimary" TargetType="Button" BasedOn="{StaticResource BtnPrimary}">
      <Setter Property="Padding" Value="11,4"/>
      <Setter Property="FontSize" Value="12"/>
    </Style>
    <Style x:Key="BtnText" TargetType="Button" BasedOn="{StaticResource Btn}">
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Foreground" Value="#9A9AA3"/>
      <Setter Property="Padding" Value="8,4"/>
      <Setter Property="FontSize" Value="12"/>
      <Style.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter Property="Foreground" Value="#F2F2F3"/>
          <Setter Property="Background" Value="#1C1C1F"/>
        </Trigger>
      </Style.Triggers>
    </Style>
    <Style x:Key="BtnDanger" TargetType="Button" BasedOn="{StaticResource BtnText}">
      <Style.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter Property="Foreground" Value="#FF8A8A"/>
          <Setter Property="Background" Value="#241517"/>
        </Trigger>
      </Style.Triggers>
    </Style>

    <Style x:Key="Caption" TargetType="TextBlock">
      <Setter Property="FontSize" Value="11.5"/>
      <Setter Property="Foreground" Value="#66666E"/>
      <Setter Property="Margin" Value="1,0,0,6"/>
    </Style>

    <Style x:Key="Field" TargetType="TextBox">
      <Setter Property="Background" Value="#0F0F11"/>
      <Setter Property="Foreground" Value="#F2F2F3"/>
      <Setter Property="BorderBrush" Value="#2E2E33"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="CaretBrush" Value="#F2F2F3"/>
      <Setter Property="SelectionBrush" Value="#6A6A78"/>
      <Setter Property="FontFamily" Value="Cascadia Mono, Consolas"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="Height" Value="34"/>
      <Setter Property="Padding" Value="6,0"/>
      <Setter Property="TextAlignment" Value="Center"/>
      <Setter Property="VerticalContentAlignment" Value="Center"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="TextBox">
            <Border x:Name="bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                    BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="6">
              <ScrollViewer x:Name="PART_ContentHost" Margin="{TemplateBinding Padding}" VerticalAlignment="Center" Focusable="False"
                            HorizontalScrollBarVisibility="Hidden" VerticalScrollBarVisibility="Hidden"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="bd" Property="BorderBrush" Value="#45454C"/></Trigger>
              <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="bd" Property="BorderBrush" Value="#CFCFD4"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.45"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="LogBox" TargetType="TextBox">
      <Setter Property="IsReadOnly" Value="True"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Foreground" Value="#B8B8BF"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="FontFamily" Value="Cascadia Mono, Consolas, Microsoft YaHei UI"/>
      <Setter Property="FontSize" Value="11.5"/>
      <Setter Property="TextWrapping" Value="Wrap"/>
      <Setter Property="SelectionBrush" Value="#6A6A78"/>
      <Setter Property="Padding" Value="10,8"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="TextBox">
            <ScrollViewer x:Name="PART_ContentHost" Margin="{TemplateBinding Padding}" Focusable="False"
                          VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled"/>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="Combo" TargetType="ComboBox">
      <Setter Property="Foreground" Value="#F2F2F3"/>
      <Setter Property="Height" Value="34"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="MaxDropDownHeight" Value="320"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ComboBox">
            <Grid>
              <ToggleButton x:Name="Toggle" Focusable="False" ClickMode="Press"
                            IsChecked="{Binding IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}">
                <ToggleButton.Template>
                  <ControlTemplate TargetType="ToggleButton">
                    <Border x:Name="bd" Background="#0F0F11" BorderBrush="#2E2E33" BorderThickness="1" CornerRadius="6">
                      <Path HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0,0,12,0" Data="M0,0 L4.5,4.5 L9,0"
                            Stroke="#9A9AA3" StrokeThickness="1.5" StrokeStartLineCap="Round" StrokeEndLineCap="Round"/>
                    </Border>
                    <ControlTemplate.Triggers>
                      <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="bd" Property="BorderBrush" Value="#45454C"/></Trigger>
                      <Trigger Property="IsChecked" Value="True"><Setter TargetName="bd" Property="BorderBrush" Value="#CFCFD4"/></Trigger>
                    </ControlTemplate.Triggers>
                  </ControlTemplate>
                </ToggleButton.Template>
              </ToggleButton>
              <ContentPresenter IsHitTestVisible="False" Margin="12,0,32,0" VerticalAlignment="Center" HorizontalAlignment="Left"
                                Content="{TemplateBinding SelectionBoxItem}" ContentTemplate="{TemplateBinding SelectionBoxItemTemplate}"/>
              <TextBlock x:Name="Placeholder" Text="{TemplateBinding Tag}" Foreground="#66666E" IsHitTestVisible="False"
                         Margin="12,0,32,0" VerticalAlignment="Center" Visibility="Collapsed"/>
              <Popup x:Name="PART_Popup" IsOpen="{Binding IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}" Placement="Bottom" VerticalOffset="4"
                     AllowsTransparency="True" Focusable="False" PopupAnimation="Fade">
                <Border Background="#1C1C1F" BorderBrush="#3A3A40" BorderThickness="1" CornerRadius="8" Padding="4"
                        MinWidth="{Binding ActualWidth, RelativeSource={RelativeSource TemplatedParent}}"
                        MaxHeight="{TemplateBinding MaxDropDownHeight}">
                  <ScrollViewer SnapsToDevicePixels="True" VerticalScrollBarVisibility="Auto">
                    <ItemsPresenter KeyboardNavigation.DirectionalNavigation="Contained"/>
                  </ScrollViewer>
                </Border>
              </Popup>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="SelectedItem" Value="{x:Null}"><Setter TargetName="Placeholder" Property="Visibility" Value="Visible"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.45"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="ComboBoxItem">
      <Setter Property="Foreground" Value="#E6E6E8"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ComboBoxItem">
            <Border x:Name="bd" Background="Transparent" CornerRadius="5" Padding="10,7">
              <ContentPresenter/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsHighlighted" Value="True"><Setter TargetName="bd" Property="Background" Value="#2A2A2F"/></Trigger>
              <Trigger Property="IsSelected" Value="True"><Setter Property="FontWeight" Value="SemiBold"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="ThumbStyle" TargetType="Thumb">
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Thumb">
            <Border x:Name="t" Background="#34343A" CornerRadius="3"/>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="t" Property="Background" Value="#55555C"/></Trigger>
              <Trigger Property="IsDragging" Value="True"><Setter TargetName="t" Property="Background" Value="#77777F"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="ScrollBar">
      <Setter Property="Width" Value="8"/>
      <Setter Property="MinWidth" Value="8"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ScrollBar">
            <Grid Background="Transparent">
              <Track x:Name="PART_Track" IsDirectionReversed="True">
                <Track.Thumb><Thumb Style="{StaticResource ThumbStyle}" Margin="2,2,1,2"/></Track.Thumb>
              </Track>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
      <Style.Triggers>
        <Trigger Property="Orientation" Value="Horizontal">
          <Setter Property="Width" Value="Auto"/>
          <Setter Property="MinWidth" Value="0"/>
          <Setter Property="Height" Value="8"/>
          <Setter Property="MinHeight" Value="8"/>
          <Setter Property="Template">
            <Setter.Value>
              <ControlTemplate TargetType="ScrollBar">
                <Grid Background="Transparent">
                  <Track x:Name="PART_Track" IsDirectionReversed="False">
                    <Track.Thumb><Thumb Style="{StaticResource ThumbStyle}" Margin="2,2,2,1"/></Track.Thumb>
                  </Track>
                </Grid>
              </ControlTemplate>
            </Setter.Value>
          </Setter>
        </Trigger>
      </Style.Triggers>
    </Style>

    <Style TargetType="ToolTip">
      <Setter Property="Background" Value="#1C1C1F"/>
      <Setter Property="Foreground" Value="#E6E6E8"/>
      <Setter Property="BorderBrush" Value="#3A3A40"/>
      <Setter Property="Padding" Value="9,5"/>
      <Setter Property="FontSize" Value="12"/>
    </Style>
  </Window.Resources>

  <Grid Margin="22,18,22,14">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
    </Grid.RowDefinitions>

    <!-- 顶栏 -->
    <Grid Grid.Row="0">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="Auto"/>
        <ColumnDefinition Width="*"/>
        <ColumnDefinition Width="Auto"/>
      </Grid.ColumnDefinitions>
      <Border Width="36" Height="36" CornerRadius="10" Background="#F2F2F3" VerticalAlignment="Center">
        <Canvas Width="36" Height="36">
          <Path Data="M11.5,25.5 L11.5,17 A6.5,6.5 0 0 1 24.5,17 L24.5,25.5" Stroke="#0B0B0C" StrokeThickness="2.6"
                StrokeStartLineCap="Round" StrokeEndLineCap="Round" StrokeLineJoin="Round"/>
          <Ellipse Canvas.Left="16.2" Canvas.Top="19.6" Width="3.6" Height="3.6" Fill="#0B0B0C"/>
        </Canvas>
      </Border>
      <StackPanel Grid.Column="1" Margin="12,0,0,0" VerticalAlignment="Center">
        <TextBlock Text="CAD-V1 隧道" FontSize="17" FontWeight="SemiBold"/>
        <TextBlock x:Name="SummaryText" Text="正在连接守护进程…" FontSize="12" Foreground="#9A9AA3" Margin="0,2,0,0"/>
      </StackPanel>
      <StackPanel Grid.Column="2" Orientation="Horizontal" VerticalAlignment="Center">
        <Button x:Name="BtnStartAll" Content="全部启动" Style="{StaticResource BtnSm}" ToolTip="启动所有已停止的隧道"/>
        <Button x:Name="BtnStopAll" Content="全部停止" Style="{StaticResource BtnSm}" Margin="8,0,0,0" ToolTip="停止所有隧道（守护进程继续运行）"/>
      </StackPanel>
    </Grid>

    <!-- 横幅：守护进程离线 / 全局警告 -->
    <Border x:Name="Banner" Grid.Row="1" Visibility="Collapsed" Margin="0,14,0,0" CornerRadius="8" Padding="14,10" BorderThickness="1">
      <Grid>
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>
        <TextBlock x:Name="BannerText" TextWrapping="Wrap" FontSize="12.5" VerticalAlignment="Center"/>
        <Button x:Name="BannerButton" Grid.Column="1" Style="{StaticResource BtnSmPrimary}" Margin="12,0,0,0" Visibility="Collapsed"/>
      </Grid>
    </Border>

    <!-- 新建 / 编辑 -->
    <Border x:Name="FormCard" Grid.Row="2" Margin="0,16,0,0" Background="#141416" BorderBrush="#26262A" BorderThickness="1" CornerRadius="10" Padding="16,12,16,12">
      <StackPanel>
        <Grid>
          <TextBlock x:Name="FormTitle" Text="新建隧道" FontSize="13" FontWeight="SemiBold" VerticalAlignment="Center"/>
          <Button x:Name="BtnReloadAliases" Content="刷新主机列表" Style="{StaticResource BtnText}" HorizontalAlignment="Right"
                  Margin="0,-2,-8,-2" ToolTip="重新读取 ~/.ssh/config"/>
        </Grid>
        <Grid Margin="0,8,0,0">
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="*" MinWidth="150"/>
            <ColumnDefinition Width="12"/>
            <ColumnDefinition Width="86"/>
            <ColumnDefinition Width="30"/>
            <ColumnDefinition Width="86"/>
            <ColumnDefinition Width="12"/>
            <ColumnDefinition Width="Auto"/>
          </Grid.ColumnDefinitions>
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
          </Grid.RowDefinitions>
          <TextBlock Text="SSH 主机" Style="{StaticResource Caption}"/>
          <TextBlock Grid.Column="2" Text="本机端口" Style="{StaticResource Caption}"/>
          <TextBlock Grid.Column="4" Text="服务器端口" Style="{StaticResource Caption}"/>
          <ComboBox x:Name="AliasBox" Grid.Row="1" Style="{StaticResource Combo}" Tag="选择 SSH 主机"/>
          <TextBox x:Name="LocalBox" Grid.Row="1" Grid.Column="2" Style="{StaticResource Field}" Text="7890" MaxLength="5"
                   ToolTip="本机要转发的端口，例如 Clash 的 7890"/>
          <TextBlock Grid.Row="1" Grid.Column="3" Text="→" HorizontalAlignment="Center" VerticalAlignment="Center" Foreground="#66666E" FontSize="15"/>
          <TextBox x:Name="RemoteBox" Grid.Row="1" Grid.Column="4" Style="{StaticResource Field}" Text="10099" MaxLength="5"
                   ToolTip="服务器上监听的端口（只绑定服务器的 127.0.0.1）"/>
          <StackPanel Grid.Row="1" Grid.Column="6" Orientation="Horizontal">
            <Button x:Name="BtnSave" Content="添加" Style="{StaticResource BtnPrimary}" MinWidth="76" Height="34"/>
            <Button x:Name="BtnCancel" Content="取消" Style="{StaticResource Btn}" Height="34" Margin="8,0,0,0" Visibility="Collapsed"/>
          </StackPanel>
        </Grid>
        <TextBlock x:Name="FormHint" Margin="1,10,0,0" FontSize="12" TextWrapping="Wrap" Foreground="#66666E"/>
      </StackPanel>
    </Border>

    <!-- 隧道列表 -->
    <Grid Grid.Row="3" Margin="0,16,0,0">
      <ScrollViewer x:Name="ListScroll" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled" Focusable="False">
        <StackPanel x:Name="ListPanel" Margin="0,0,6,0"/>
      </ScrollViewer>
      <StackPanel x:Name="EmptyState" VerticalAlignment="Center" HorizontalAlignment="Center" Visibility="Collapsed" Margin="0,0,0,24">
        <TextBlock Text="还没有隧道" FontSize="15" FontWeight="SemiBold" HorizontalAlignment="Center"/>
        <TextBlock Text="在上方选择 SSH 主机、填好端口，然后点「添加」。" FontSize="12.5" Foreground="#9A9AA3" Margin="0,8,0,0" HorizontalAlignment="Center"/>
        <TextBlock Text="服务器上执行「复制代理命令」得到的 export 即可走本机代理。" FontSize="12" Foreground="#66666E" Margin="0,4,0,0" HorizontalAlignment="Center"/>
      </StackPanel>
    </Grid>

    <!-- 事件 -->
    <Grid Grid.Row="4" Margin="0,12,0,0">
      <Grid.RowDefinitions>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
      </Grid.RowDefinitions>
      <DockPanel>
        <Button x:Name="BtnToggleEvents" DockPanel.Dock="Right" Content="收起" Style="{StaticResource BtnText}" Margin="0,0,-8,0"/>
        <TextBlock Text="事件" FontSize="12" Foreground="#9A9AA3" VerticalAlignment="Center"/>
      </DockPanel>
      <Border x:Name="EventsBorder" Grid.Row="1" Margin="0,6,0,0" Background="#141416" BorderBrush="#26262A" BorderThickness="1" CornerRadius="8">
        <TextBox x:Name="EventBox" Style="{StaticResource LogBox}" Height="116"/>
      </Border>
    </Grid>

    <!-- 底栏 -->
    <DockPanel Grid.Row="5" Margin="0,10,0,0">
      <Button x:Name="BtnOpenDir" DockPanel.Dock="Right" Content="打开数据目录" Style="{StaticResource BtnText}" Margin="0,0,-8,0"
              ToolTip="配置、日志所在目录"/>
      <Ellipse x:Name="DaemonDot" Width="7" Height="7" Fill="#55555C" VerticalAlignment="Center"/>
      <TextBlock x:Name="FooterText" Margin="8,0,0,0" FontSize="11.5" Foreground="#66666E" VerticalAlignment="Center" TextTrimming="CharacterEllipsis"/>
    </DockPanel>
  </Grid>
</Window>
'@

# 每条隧道的卡片模板（样式用 DynamicResource，加入窗口后再解析）
$script:CardXaml = @'
<Border xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Background="{DynamicResource SurfaceBrush}" BorderThickness="1" CornerRadius="10" Padding="16,14,16,12" Margin="0,0,0,10">
  <Border.Style>
    <Style TargetType="Border">
      <Setter Property="BorderBrush" Value="{DynamicResource LineBrush}"/>
      <Style.Triggers>
        <Trigger Property="IsMouseOver" Value="True"><Setter Property="BorderBrush" Value="{DynamicResource LineStrongBrush}"/></Trigger>
      </Style.Triggers>
    </Style>
  </Border.Style>
  <StackPanel>
    <Grid>
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="Auto"/>
        <ColumnDefinition Width="*"/>
        <ColumnDefinition Width="Auto"/>
      </Grid.ColumnDefinitions>
      <Ellipse x:Name="Dot" Width="9" Height="9" VerticalAlignment="Center" Margin="1,0,11,0"/>
      <DockPanel Grid.Column="1">
        <TextBlock x:Name="AliasText" FontSize="15" FontWeight="SemiBold" VerticalAlignment="Center"/>
        <TextBlock x:Name="HostText" FontSize="12" Foreground="{DynamicResource DimBrush}" Margin="10,2,10,0" VerticalAlignment="Center" TextTrimming="CharacterEllipsis"/>
      </DockPanel>
      <Border x:Name="Pill" Grid.Column="2" CornerRadius="11" Padding="10,3" VerticalAlignment="Center">
        <TextBlock x:Name="StateText" FontSize="11.5" FontWeight="SemiBold"/>
      </Border>
    </Grid>
    <StackPanel Orientation="Horizontal" Margin="21,10,0,0">
      <TextBlock Text="本机" FontSize="11.5" Foreground="{DynamicResource DimBrush}" VerticalAlignment="Center"/>
      <TextBlock x:Name="LocalText" FontFamily="Cascadia Mono, Consolas" FontSize="13" Margin="6,0,0,0" VerticalAlignment="Center"/>
      <TextBlock Text="→" FontSize="13" Foreground="{DynamicResource DimBrush}" Margin="12,0,12,0" VerticalAlignment="Center"/>
      <TextBlock Text="服务器" FontSize="11.5" Foreground="{DynamicResource DimBrush}" VerticalAlignment="Center"/>
      <TextBlock x:Name="RemoteText" FontFamily="Cascadia Mono, Consolas" FontSize="13" Margin="6,0,0,0" VerticalAlignment="Center"/>
    </StackPanel>
    <TextBlock x:Name="DetailText" Margin="21,8,0,0" FontSize="12" Foreground="{DynamicResource MutedBrush}" TextWrapping="Wrap"/>
    <TextBlock x:Name="TestText" Margin="21,4,0,0" FontSize="12" TextWrapping="Wrap" Visibility="Collapsed"/>
    <StackPanel x:Name="WarnPanel" Margin="21,2,0,0"/>
    <DockPanel Margin="21,12,0,0" LastChildFill="False">
      <Button x:Name="BtnToggle" Style="{DynamicResource BtnSm}" MinWidth="58"/>
      <Button x:Name="BtnRestart" Content="重启" Style="{DynamicResource BtnSm}" Margin="6,0,0,0" ToolTip="断开并立即重新建立隧道"/>
      <Button x:Name="BtnTest" Content="自检" Style="{DynamicResource BtnSm}" Margin="6,0,0,0" ToolTip="登录服务器，检查端口监听并通过隧道测试联网"/>
      <Button x:Name="BtnCopy" Content="复制代理命令" Style="{DynamicResource BtnSm}" Margin="6,0,0,0" ToolTip="复制 export http_proxy=… 命令，粘贴到服务器终端即可让当前 shell 走代理"/>
      <Button x:Name="BtnDelete" DockPanel.Dock="Right" Content="删除" Style="{DynamicResource BtnDanger}"/>
      <Button x:Name="BtnEdit" DockPanel.Dock="Right" Content="编辑" Style="{DynamicResource BtnText}" Margin="0,0,2,0"/>
      <Button x:Name="BtnLog" DockPanel.Dock="Right" Content="日志" Style="{DynamicResource BtnText}" Margin="0,0,2,0"/>
    </DockPanel>
    <Border x:Name="LogBorder" Margin="21,10,0,0" Visibility="Collapsed" Background="{DynamicResource BgBrush}"
            BorderBrush="{DynamicResource LineBrush}" BorderThickness="1" CornerRadius="6">
      <TextBox x:Name="LogBox" Style="{DynamicResource LogBox}" Height="140"/>
    </Border>
  </StackPanel>
</Border>
'@

try { $window = [Windows.Markup.XamlReader]::Parse($script:Xaml) } catch { Write-AppLog "xaml: $($_.Exception.Message)"; throw }

$ui = @{}
foreach ($n in @('SummaryText', 'BtnStartAll', 'BtnStopAll', 'Banner', 'BannerText', 'BannerButton', 'FormCard', 'FormTitle', 'BtnReloadAliases',
        'AliasBox', 'LocalBox', 'RemoteBox', 'BtnSave', 'BtnCancel', 'FormHint', 'ListScroll', 'ListPanel', 'EmptyState',
        'BtnToggleEvents', 'EventsBorder', 'EventBox', 'BtnOpenDir', 'DaemonDot', 'FooterText')) {
    $ui[$n] = $window.FindName($n)
}

function New-Brush([string] $Hex) {
    $b = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.ColorConverter]::ConvertFromString($Hex))
    $b.Freeze()
    return $b
}

$script:Levels = @{
    ok    = @{ Dot = (New-Brush '#3DD68C'); Bg = (New-Brush '#0F2A1D'); Fg = (New-Brush '#7BE3AE') }
    warn  = @{ Dot = (New-Brush '#F2B84B'); Bg = (New-Brush '#2B2210'); Fg = (New-Brush '#F5CD7A') }
    error = @{ Dot = (New-Brush '#FF6B6B'); Bg = (New-Brush '#2E1416'); Fg = (New-Brush '#FF9A9A') }
    idle  = @{ Dot = (New-Brush '#55555C'); Bg = (New-Brush '#1E1E22'); Fg = (New-Brush '#9A9AA3') }
}
$script:HintBrushes = @{
    info  = (New-Brush '#66666E')
    ok    = (New-Brush '#7BE3AE')
    warn  = (New-Brush '#F5CD7A')
    error = (New-Brush '#FF9A9A')
}
$BrushWhite = New-Brush '#F2F2F3'
$BrushMuted = New-Brush '#9A9AA3'

# =============================================================================================
# 后台请求
# =============================================================================================

function Get-Endpoint {
    if (-not $script:Ep) {
        $port = 17890
        $token = ''
        try { $port = [int] (([System.IO.File]::ReadAllText($PortFile)).Trim()) } catch { }
        try { $token = ([System.IO.File]::ReadAllText($TokenFile)).Trim() } catch { }
        $script:Ep = @{ Port = $port; Token = $token }
    }
    return $script:Ep
}

function Reset-Endpoint { $script:Ep = $null }

function Start-Background([string] $ScriptText, [object[]] $Arguments, [scriptblock] $OnDone, $Context, [hashtable] $Retry) {
    $ps = [powershell]::Create()
    $ps.RunspacePool = $script:Pool
    [void]$ps.AddScript($ScriptText)
    foreach ($a in $Arguments) { [void]$ps.AddArgument($a) }
    $handle = $ps.BeginInvoke()
    [void]$script:Pending.Add(@{ Ps = $ps; Handle = $handle; OnDone = $OnDone; Context = $Context; Retry = $Retry })
}

function Send-Request([string] $Path, [string] $Method = 'GET', [int] $TimeoutMs = 5000, [scriptblock] $OnDone = $null, $Context = $null, [int] $Attempt = 0) {
    $ep = Get-Endpoint
    $retry = @{ Path = $Path; Method = $Method; TimeoutMs = $TimeoutMs; Attempt = $Attempt }
    Start-Background $script:HttpScript @($ep.Port, $ep.Token, $Path, $Method, $TimeoutMs) $OnDone $Context $retry
}

function Process-Pending {
    foreach ($r in @($script:Pending)) {
        if (-not $r.Handle.IsCompleted) { continue }
        $script:Pending.Remove($r)
        $res = $null
        try {
            $out = $r.Ps.EndInvoke($r.Handle)
            if ($out -and $out.Count -gt 0) { $res = $out[$out.Count - 1] }
        } catch {
            $res = [pscustomobject]@{ Ok = $false; Code = 0; Body = ''; Error = $_.Exception.Message }
        } finally {
            try { $r.Ps.Dispose() } catch { }
        }
        if (-not $res) { $res = [pscustomobject]@{ Ok = $false; Code = 0; Body = ''; Error = '没有返回结果' } }

        # 令牌失效（守护进程重启过）：重新读取令牌并重试一次。服务器在校验令牌前不会执行任何操作，重试是安全的
        if ($r.Retry -and -not $res.Ok -and $res.Code -eq 403 -and $r.Retry.Attempt -eq 0) {
            Reset-Endpoint
            Send-Request $r.Retry.Path $r.Retry.Method $r.Retry.TimeoutMs $r.OnDone $r.Context 1
            continue
        }
        if ($r.Retry -and -not $res.Ok -and $res.Code -eq 0) { Reset-Endpoint }

        $data = $null
        if ($res.Ok -and $res.Body) {
            try { $data = $res.Body | ConvertFrom-Json } catch { $res.Ok = $false; $res.Error = '返回数据无法解析' }
        }
        if ($r.OnDone) {
            try { & $r.OnDone $res $data $r.Context } catch { Write-AppLog "callback error: $($_.Exception.Message)" }
        }
    }
}

function Format-NetError($Res) {
    if ($Res.Code -eq 0) { return '无法连接守护进程' }
    if ($Res.Code -eq 403) { return '守护进程拒绝访问（令牌失效）' }
    return ('HTTP {0} {1}' -f $Res.Code, $Res.Error)
}

# =============================================================================================
# 提示 / 横幅
# =============================================================================================

function Set-Hint([string] $Text, [string] $Kind = 'info') {
    if (-not $Text) { $Text = $script:DefaultHint; $Kind = 'info' }
    $ui.FormHint.Text = $Text
    $brush = $script:HintBrushes[$Kind]
    if (-not $brush) { $brush = $script:HintBrushes['info'] }
    $ui.FormHint.Foreground = $brush
    $script:HintResetAt = $(if ($Kind -eq 'ok') { (Get-Date).AddSeconds(6) } else { $null })
}

function Show-Banner([string] $Text, [string] $Kind, [string] $ButtonText = '', [string] $ButtonAction = '') {
    $colors = @{
        warn  = @('#2B2210', '#4A3A18', '#F5CD7A')
        error = @('#2E1416', '#5A2A2E', '#FF9A9A')
        info  = @('#18181B', '#3A3A40', '#C8C8CE')
    }
    $c = $colors[$Kind]
    if (-not $c) { $c = $colors['info'] }
    $ui.Banner.Background = New-Brush $c[0]
    $ui.Banner.BorderBrush = New-Brush $c[1]
    $ui.BannerText.Foreground = New-Brush $c[2]
    $ui.BannerText.Text = $Text
    if ($ButtonText) {
        $ui.BannerButton.Content = $ButtonText
        $ui.BannerButton.Tag = $ButtonAction
        $ui.BannerButton.Visibility = 'Visible'
    } else {
        $ui.BannerButton.Visibility = 'Collapsed'
    }
    $ui.Banner.Visibility = 'Visible'
}

function Hide-Banner { $ui.Banner.Visibility = 'Collapsed' }

# =============================================================================================
# 守护进程连接
# =============================================================================================

function Start-Engine {
    $script:EngineStartedAt = Get-Date
    Show-Banner '正在启动后台守护进程…' 'info'
    Write-AppLog 'starting daemon'
    Start-Background $script:EngineScript @($AppDir, $ScriptDir) {
        param($res, $data, $ctx)
        if (-not $res.Ok) {
            $script:EngineStartedAt = $null
            Show-Banner ('无法启动守护进程：' + $res.Error) 'error' '重试' 'engine'
        } else {
            Write-AppLog ("daemon start requested via {0}" -f $res.How)
            Reset-Endpoint
        }
    } $null $null
}

function Request-Status([switch] $Force) {
    if ($script:StatusInFlight) { if ($Force) { $script:StatusAgain = $true }; return }
    $script:StatusInFlight = $true
    Send-Request '/api/status' 'GET' 4000 {
        param($res, $data, $ctx)
        $script:StatusInFlight = $false
        if ($res.Ok -and $data -and $data.ok) { On-StatusOk $data } else { On-StatusFail $res }
        if ($script:StatusAgain) { $script:StatusAgain = $false; Request-Status }
    }
}

function On-StatusOk($data) {
    $first = -not $script:Online
    $script:Online = $true
    $script:EverOnline = $true
    $script:OfflineCount = 0
    $script:EngineStartedAt = $null
    $ui.ListPanel.IsEnabled = $true
    $ui.ListPanel.Opacity = 1
    $ui.BtnStartAll.IsEnabled = $true
    $ui.BtnStopAll.IsEnabled = $true
    $ui.BtnSave.IsEnabled = $true
    if ($first -or -not $script:AliasesLoaded) { Load-Aliases }

    $profiles = @($data.profiles)
    Render-Profiles $profiles

    $running = @($profiles | Where-Object { $_.state -eq 'running' }).Count
    $bad = @($profiles | Where-Object { $_.level -eq 'error' }).Count
    $summary = if ($profiles.Count -eq 0) { '还没有隧道' } else { ('{0} 条隧道 · {1} 条运行中' -f $profiles.Count, $running) }
    if ($bad -gt 0) { $summary += (' · {0} 条异常' -f $bad) }
    $ui.SummaryText.Text = $summary

    $gw = (@($data.globalWarnings) | Where-Object { $_ }) -join "`n"
    if ($gw) { Show-Banner $gw 'warn' } else { Hide-Banner }

    $text = (@($data.events) -join "`r`n")
    if ($text -ne $script:LastEventsText) {
        $tb = $ui.EventBox
        $atBottom = ($tb.VerticalOffset + $tb.ViewportHeight) -ge ($tb.ExtentHeight - 4)
        $tb.Text = $text
        if ($atBottom -or $null -eq $script:LastEventsText) { $tb.ScrollToEnd() }
        $script:LastEventsText = $text
    }

    $ui.DaemonDot.Fill = $script:Levels['ok'].Dot
    $ui.FooterText.Text = ("守护进程运行中 · PID {0} · 127.0.0.1:{1} · v{2}" -f $data.panelPid, $data.panelPort, $data.version)

    foreach ($c in $script:Cards.Values) { if ($c.LogOpen) { Fetch-Log $c.Id } }
}

function On-StatusFail($res) {
    $script:OfflineCount++
    # 曾经连上过：容忍一次偶发失败；从未连上过（刚打开应用）：立即处理
    if ($script:EverOnline -and $script:OfflineCount -lt 2) { return }
    $script:Online = $false
    $ui.ListPanel.IsEnabled = $false
    $ui.ListPanel.Opacity = 0.45
    $ui.BtnStartAll.IsEnabled = $false
    $ui.BtnStopAll.IsEnabled = $false
    $ui.DaemonDot.Fill = $script:Levels['error'].Dot
    $ui.SummaryText.Text = '守护进程未连接'
    $ui.FooterText.Text = ('守护进程未连接（{0}）' -f (Format-NetError $res))

    if ($script:EngineStartedAt -and ((Get-Date) - $script:EngineStartedAt).TotalSeconds -lt 15) { return }
    if (-not $script:AutoStartTried) {
        $script:AutoStartTried = $true
        Start-Engine
        return
    }
    $msg = if ($script:EverOnline) { '与后台守护进程的连接中断了。隧道由守护进程维持，它不运行时隧道不会自动重连。' } else { '后台守护进程没有运行，隧道当前不会建立。' }
    Show-Banner $msg 'error' '启动守护进程' 'engine'
}

function Load-Aliases {
    if ($script:AliasesInFlight) { return }
    $script:AliasesInFlight = $true
    Send-Request '/api/aliases' 'GET' 6000 {
        param($res, $data, $ctx)
        $script:AliasesInFlight = $false
        if ($res.Ok -and $data -and $data.ok) {
            Set-Aliases @($data.aliases | Where-Object { $_ })
        } else {
            Set-Hint ('读取 SSH 主机列表失败：' + (Format-NetError $res)) 'error'
        }
    }
}

function Set-Aliases($Items) {
    $items = [string[]] @($Items)
    $cur = [string] $ui.AliasBox.SelectedItem
    $ui.AliasBox.ItemsSource = $items
    if ($cur -and ($items -contains $cur)) { $ui.AliasBox.SelectedItem = $cur }
    elseif ($items.Count -gt 0 -and -not $script:EditId) { $ui.AliasBox.SelectedIndex = 0 }
    $script:AliasesLoaded = $true
    if ($items.Count -eq 0) {
        $ui.AliasBox.Tag = '~/.ssh/config 中没有主机'
        Set-Hint '没有在 ~/.ssh/config 中找到主机别名（Host xxx）。请先配置好 SSH 别名，再点「刷新主机列表」。' 'warn'
    } else {
        $ui.AliasBox.Tag = '选择 SSH 主机'
    }
}

# =============================================================================================
# 卡片
# =============================================================================================

function Format-Duration([int] $Seconds) {
    if ($Seconds -lt 60) { return '不到 1 分钟' }
    if ($Seconds -lt 3600) { return ('{0} 分钟' -f [int][math]::Floor($Seconds / 60)) }
    if ($Seconds -lt 86400) { return ('{0} 小时 {1} 分' -f [int][math]::Floor($Seconds / 3600), [int][math]::Floor(($Seconds % 3600) / 60)) }
    return ('{0} 天 {1} 小时' -f [int][math]::Floor($Seconds / 86400), [int][math]::Floor(($Seconds % 86400) / 3600))
}

function Format-State($p) {
    switch ([string] $p.state) {
        'running'    { return ('运行中 · ' + (Format-Duration ([int] $p.uptime))) }
        'connecting' { return '连接中…' }
        'stopped'    { return '已停止' }
        'retrying' {
            if ($p.checking) { return '检查端口占用…' }
            if ([int] $p.retryIn -gt 0) { return ('等待重试 · {0}s' -f $p.retryIn) }
            return '重试中…'
        }
    }
    return [string] $p.state
}

function New-Card([string] $Id) {
    $root = [Windows.Markup.XamlReader]::Parse($script:CardXaml)
    $c = @{ Id = $Id; Root = $root; LogOpen = $false; WarnSig = $null; ToggleMode = ''; Data = $null }
    foreach ($n in @('Dot', 'AliasText', 'HostText', 'Pill', 'StateText', 'LocalText', 'RemoteText', 'DetailText', 'TestText',
            'WarnPanel', 'BtnToggle', 'BtnRestart', 'BtnTest', 'BtnCopy', 'BtnEdit', 'BtnLog', 'BtnDelete', 'LogBorder', 'LogBox')) {
        $c[$n] = $root.FindName($n)
    }
    foreach ($b in @('BtnToggle', 'BtnRestart', 'BtnTest', 'BtnCopy', 'BtnEdit', 'BtnLog', 'BtnDelete')) { $c[$b].Tag = $Id }
    $c.BtnToggle.Add_Click({ Invoke-CardToggle ([string] $this.Tag) })
    $c.BtnRestart.Add_Click({ $id = [string] $this.Tag; Invoke-Action ("/api/profile/restart?id={0}" -f $id) '正在重启…' '已重启，正在重新连接' })
    $c.BtnTest.Add_Click({ Invoke-CardTest ([string] $this.Tag) })
    $c.BtnCopy.Add_Click({ Copy-ProxyEnv ([string] $this.Tag) })
    $c.BtnEdit.Add_Click({ Start-Edit ([string] $this.Tag) })
    $c.BtnLog.Add_Click({ Toggle-Log ([string] $this.Tag) })
    $c.BtnDelete.Add_Click({ Invoke-CardDelete ([string] $this.Tag) })
    return $c
}

function Update-Card($c, $p) {
    $c.Data = $p
    $c.AliasText.Text = [string] $p.alias
    $c.HostText.Text = [string] $p.host
    $c.LocalText.Text = [string] $p.localPort
    $c.RemoteText.Text = [string] $p.remotePort

    $lv = $script:Levels[[string] $p.level]
    if (-not $lv) { $lv = $script:Levels['idle'] }
    $c.Dot.Fill = $lv.Dot
    $c.Pill.Background = $lv.Bg
    $c.StateText.Foreground = $lv.Fg
    $c.StateText.Text = Format-State $p

    $detail = [string] $p.lastEvent
    if ([int] $p.connects -gt 1) { $detail += ('　·　累计重连 {0} 次' -f ([int] $p.connects - 1)) }
    $c.DetailText.Text = $detail
    $c.DetailText.Visibility = $(if ($detail) { 'Visible' } else { 'Collapsed' })

    if ($p.testing) {
        $c.TestText.Text = '自检中：正在登录服务器检查…'
        $c.TestText.Foreground = $BrushMuted
        $c.TestText.Visibility = 'Visible'
    } elseif ($p.lastTest) {
        $mark = $(if ($p.lastTest.ok) { '✓' } else { '✗' })
        $c.TestText.Text = ('{0} 自检 {1}　{2}' -f $mark, $p.lastTest.time, $p.lastTest.text)
        $c.TestText.Foreground = $(if ($p.lastTest.ok) { $script:Levels['ok'].Fg } else { $script:Levels['error'].Fg })
        $c.TestText.Visibility = 'Visible'
    } else {
        $c.TestText.Visibility = 'Collapsed'
    }

    $warns = @($p.warnings | Where-Object { $_ })
    $sig = $warns -join "`n"
    if ($sig -ne $c.WarnSig) {
        $c.WarnPanel.Children.Clear()
        foreach ($w in $warns) {
            $t = New-Object System.Windows.Controls.TextBlock
            $t.Text = '⚠ ' + $w
            $t.FontSize = 12
            $t.TextWrapping = 'Wrap'
            $t.Margin = New-Object System.Windows.Thickness(0, 4, 0, 0)
            $t.Foreground = $script:Levels['warn'].Fg
            [void]$c.WarnPanel.Children.Add($t)
        }
        $c.WarnSig = $sig
    }

    $mode = $(if ($p.desired -eq 'running') { 'stop' } else { 'start' })
    if ($mode -ne $c.ToggleMode) {
        if ($mode -eq 'stop') {
            $c.BtnToggle.Content = '停止'
            $c.BtnToggle.Style = $window.FindResource('BtnSm')
        } else {
            $c.BtnToggle.Content = '启动'
            $c.BtnToggle.Style = $window.FindResource('BtnSmPrimary')
        }
        $c.ToggleMode = $mode
    }
    $c.BtnRestart.IsEnabled = ($p.desired -eq 'running')
    $c.BtnTest.IsEnabled = -not [bool] $p.testing
    $c.BtnTest.Content = $(if ($p.testing) { '自检中…' } else { '自检' })

    if ($script:EditId -eq $c.Id) { $c.Root.BorderBrush = $BrushWhite }
    else { $c.Root.ClearValue([System.Windows.Controls.Border]::BorderBrushProperty) }
}

function Render-Profiles($profiles) {
    $ids = @($profiles | ForEach-Object { [string] $_.id })
    foreach ($p in $profiles) {
        $id = [string] $p.id
        if (-not $script:Cards.ContainsKey($id)) { $script:Cards[$id] = New-Card $id }
        Update-Card $script:Cards[$id] $p
    }
    foreach ($k in @($script:Cards.Keys)) {
        if ($ids -notcontains $k) {
            $script:Cards.Remove($k)
            if ($script:EditId -eq $k) { Reset-Form }
        }
    }
    $order = $ids -join ','
    if ($order -ne $script:CardOrder) {
        $ui.ListPanel.Children.Clear()
        foreach ($id in $ids) { [void]$ui.ListPanel.Children.Add($script:Cards[$id].Root) }
        $script:CardOrder = $order
    }
    $ui.EmptyState.Visibility = $(if ($ids.Count -eq 0) { 'Visible' } else { 'Collapsed' })
}

# =============================================================================================
# 操作
# =============================================================================================

function Invoke-Action([string] $Path, [string] $BusyText, [string] $OkText, [scriptblock] $After = $null, $AfterContext = $null) {
    if ($BusyText) { Set-Hint $BusyText 'info' }
    Send-Request $Path 'POST' 10000 {
        param($res, $data, $ctx)
        if (-not $res.Ok) {
            $msg = Format-NetError $res
            if ($data -and $data.error) { $msg = [string] $data.error }
            Set-Hint ('操作失败：' + $msg) 'error'
        } elseif ($data -and $data.ok -eq $false) {
            Set-Hint ([string] $data.error) 'error'
        } else {
            if ($ctx.OkText) { Set-Hint $ctx.OkText 'ok' }
            if ($ctx.After) { & $ctx.After $data $ctx.AfterContext }
        }
        Request-Status -Force
    } @{ OkText = $OkText; After = $After; AfterContext = $AfterContext }
}

function Invoke-CardToggle([string] $Id) {
    $c = $script:Cards[$Id]
    if (-not $c -or -not $c.Data) { return }
    if ($c.Data.desired -eq 'running') {
        Invoke-Action ("/api/profile/stop?id={0}" -f $Id) '正在停止…' ('已停止 ' + $c.Data.alias)
    } else {
        Invoke-Action ("/api/profile/start?id={0}" -f $Id) '正在启动…' ('已启动 ' + $c.Data.alias + '，正在连接')
    }
}

function Invoke-CardTest([string] $Id) {
    $c = $script:Cards[$Id]
    if (-not $c) { return }
    $c.BtnTest.IsEnabled = $false
    $c.BtnTest.Content = '自检中…'
    Invoke-Action ("/api/profile/test?id={0}" -f $Id) '' '自检已开始：正在登录服务器检查端口和联网（约 5-15 秒）'
}

function Invoke-CardDelete([string] $Id) {
    $c = $script:Cards[$Id]
    if (-not $c) { return }
    $now = Get-Date
    if ($script:DeleteArm -and $script:DeleteArm.Id -eq $Id -and $now -lt $script:DeleteArm.Until) {
        $script:DeleteArm = $null
        $c.BtnDelete.Content = '删除'
        $c.BtnDelete.ClearValue([System.Windows.Controls.Control]::ForegroundProperty)
        Invoke-Action ("/api/profile/delete?id={0}" -f $Id) '正在删除…' ('已删除 ' + $c.Data.alias)
        return
    }
    Reset-DeleteArm
    $script:DeleteArm = @{ Id = $Id; Until = $now.AddSeconds(3) }
    $c.BtnDelete.Content = '确认删除？'
    $c.BtnDelete.Foreground = $script:Levels['error'].Fg
}

function Reset-DeleteArm {
    if (-not $script:DeleteArm) { return }
    $c = $script:Cards[$script:DeleteArm.Id]
    if ($c) {
        $c.BtnDelete.Content = '删除'
        $c.BtnDelete.ClearValue([System.Windows.Controls.Control]::ForegroundProperty)
    }
    $script:DeleteArm = $null
}

function Copy-ProxyEnv([string] $Id) {
    $c = $script:Cards[$Id]
    if (-not $c -or -not $c.Data) { return }
    $port = [int] $c.Data.remotePort
    $u = "http://127.0.0.1:$port"
    $np = 'localhost,127.0.0.1,::1'
    $text = "export http_proxy=$u https_proxy=$u HTTP_PROXY=$u HTTPS_PROXY=$u no_proxy=$np NO_PROXY=$np"
    $ok = $false
    for ($i = 0; $i -lt 3 -and -not $ok; $i++) {
        try { [System.Windows.Clipboard]::SetText($text); $ok = $true } catch { Start-Sleep -Milliseconds 60 }
    }
    if (-not $ok) { Set-Hint '复制失败：剪贴板正被其他程序占用，请稍后重试。' 'error'; return }
    $c.BtnCopy.Content = '已复制 ✓'
    $script:CopyReset[$Id] = (Get-Date).AddSeconds(1.6)
    Set-Hint ("已复制。在服务器终端粘贴执行后，当前 shell 的 curl / pip / git 等会通过 127.0.0.1:{0} 使用本机代理。" -f $port) 'ok'
}

function Toggle-Log([string] $Id) {
    $c = $script:Cards[$Id]
    if (-not $c) { return }
    $c.LogOpen = -not $c.LogOpen
    $c.LogBorder.Visibility = $(if ($c.LogOpen) { 'Visible' } else { 'Collapsed' })
    $c.BtnLog.Content = $(if ($c.LogOpen) { '收起日志' } else { '日志' })
    if ($c.LogOpen) {
        if (-not $c.LogBox.Text) { $c.LogBox.Text = '正在读取…' }
        Fetch-Log $Id
    }
}

function Fetch-Log([string] $Id) {
    if ($script:LogInFlight[$Id]) { return }
    $script:LogInFlight[$Id] = $true
    Send-Request ("/api/logs?id={0}" -f $Id) 'GET' 5000 {
        param($res, $data, $ctx)
        $script:LogInFlight.Remove($ctx.Id)
        $c = $script:Cards[$ctx.Id]
        if (-not $c -or -not $c.LogOpen) { return }
        if ($res.Ok -and $data -and $data.ok) {
            $parts = @()
            $ssh = @($data.ssh | Where-Object { $_ })
            $panel = @($data.panel | Where-Object { $_ })
            $parts += '── ssh 输出 ──'
            $parts += $(if ($ssh.Count) { $ssh } else { '（无错误输出）' })
            $parts += ''
            $parts += '── 守护进程记录 ──'
            $parts += $(if ($panel.Count) { $panel } else { '（暂无）' })
            $text = $parts -join "`r`n"
        } else {
            $text = '读取日志失败：' + (Format-NetError $res)
        }
        if ($c.LogBox.Text -ne $text) {
            $atBottom = ($c.LogBox.VerticalOffset + $c.LogBox.ViewportHeight) -ge ($c.LogBox.ExtentHeight - 4)
            $c.LogBox.Text = $text
            if ($atBottom) { $c.LogBox.ScrollToEnd() }
        }
    } @{ Id = $Id }
}

# =============================================================================================
# 表单
# =============================================================================================

function Update-CardHighlights {
    foreach ($c in $script:Cards.Values) {
        if ($script:EditId -eq $c.Id) { $c.Root.BorderBrush = $BrushWhite }
        else { $c.Root.ClearValue([System.Windows.Controls.Border]::BorderBrushProperty) }
    }
}

function Reset-Form {
    $script:EditId = ''
    $ui.FormTitle.Text = '新建隧道'
    $ui.BtnSave.Content = '添加'
    $ui.BtnCancel.Visibility = 'Collapsed'
    $ui.FormCard.BorderBrush = New-Brush '#26262A'
    Update-CardHighlights
    Set-Hint ''
}

function Start-Edit([string] $Id) {
    $c = $script:Cards[$Id]
    if (-not $c -or -not $c.Data) { return }
    $p = $c.Data
    $script:EditId = $Id
    $ui.FormTitle.Text = ('编辑 · ' + $p.alias)
    $ui.BtnSave.Content = '保存'
    $ui.BtnCancel.Visibility = 'Visible'
    $ui.FormCard.BorderBrush = New-Brush '#6A6A72'
    $items = @($ui.AliasBox.ItemsSource)
    if ($items -contains [string] $p.alias) {
        $ui.AliasBox.SelectedItem = [string] $p.alias
        Set-Hint '修改后点「保存」（Esc 取消）。正在运行的隧道会自动重启。' 'info'
    } else {
        $ui.AliasBox.SelectedIndex = -1
        Set-Hint ("主机 {0} 已不在 ~/.ssh/config 中，请重新选择主机。" -f $p.alias) 'warn'
    }
    $ui.LocalBox.Text = [string] $p.localPort
    $ui.RemoteBox.Text = [string] $p.remotePort
    Update-CardHighlights
    [void]$ui.RemoteBox.Focus()
    $ui.RemoteBox.SelectAll()
}

function Get-PortValue($Box) {
    $v = 0
    if (-not [int]::TryParse(([string] $Box.Text).Trim(), [ref] $v)) { return 0 }
    if ($v -lt 1 -or $v -gt 65535) { return 0 }
    return $v
}

function Submit-Form {
    if (-not $script:Online) { Set-Hint '守护进程未连接，暂时无法保存。' 'error'; return }
    $alias = [string] $ui.AliasBox.SelectedItem
    if (-not $alias) { Set-Hint '请先选择 SSH 主机（来自 ~/.ssh/config）。' 'error'; return }
    $lp = Get-PortValue $ui.LocalBox
    if (-not $lp) { Set-Hint '本机端口需要是 1-65535 之间的数字。' 'error'; [void]$ui.LocalBox.Focus(); return }
    $rp = Get-PortValue $ui.RemoteBox
    if (-not $rp) { Set-Hint '服务器端口需要是 1-65535 之间的数字。' 'error'; [void]$ui.RemoteBox.Focus(); return }
    if ($rp -lt 1024) { Set-Hint '提示：服务器端口小于 1024 需要 root 登录才能监听。' 'warn' }
    $q = 'alias={0}&localPort={1}&remotePort={2}' -f [uri]::EscapeDataString($alias), $lp, $rp
    if ($script:EditId) {
        Invoke-Action ("/api/profile/update?id={0}&{1}" -f $script:EditId, $q) '正在保存…' ('已保存 ' + $alias) { Reset-Form }
    } else {
        Invoke-Action ("/api/profile/add?{0}" -f $q) '正在添加…' ("已添加 {0}：本机 {1} → 服务器 {2}，正在连接" -f $alias, $lp, $rp) {
            param($data, $actx)
            if ($actx.Next -le 65535) { $ui.RemoteBox.Text = [string] $actx.Next }
        } @{ Next = ($rp + 1) }
    }
}

# =============================================================================================
# 窗口设置
# =============================================================================================

function Load-Settings {
    if (-not (Test-Path -LiteralPath $SettingsFile)) { return }
    try {
        $s = [System.IO.File]::ReadAllText($SettingsFile) | ConvertFrom-Json
        if ($s.Width -ge $window.MinWidth -and $s.Height -ge $window.MinHeight) { $window.Width = [double] $s.Width; $window.Height = [double] $s.Height }
        $vl = [System.Windows.SystemParameters]::VirtualScreenLeft
        $vt = [System.Windows.SystemParameters]::VirtualScreenTop
        $vw = [System.Windows.SystemParameters]::VirtualScreenWidth
        $vh = [System.Windows.SystemParameters]::VirtualScreenHeight
        if ($null -ne $s.Left -and $null -ne $s.Top) {
            $l = [double] $s.Left; $t = [double] $s.Top
            if ($l -ge $vl - 40 -and $t -ge $vt -and ($l + 200) -le ($vl + $vw) -and ($t + 100) -le ($vt + $vh)) {
                $window.WindowStartupLocation = 'Manual'
                $window.Left = $l
                $window.Top = $t
            }
        }
        if ($s.EventsOpen -eq $false) { Set-EventsOpen $false }
    } catch { }
}

function Save-Settings {
    try {
        $b = $(if ($window.WindowState -eq 'Normal') { New-Object System.Windows.Rect($window.Left, $window.Top, $window.Width, $window.Height) } else { $window.RestoreBounds })
        $obj = [ordered]@{ Left = $b.Left; Top = $b.Top; Width = $b.Width; Height = $b.Height; EventsOpen = $script:EventsOpen }
        [System.IO.File]::WriteAllText($SettingsFile, ($obj | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

function Set-EventsOpen([bool] $Open) {
    $script:EventsOpen = $Open
    $ui.EventsBorder.Visibility = $(if ($Open) { 'Visible' } else { 'Collapsed' })
    $ui.BtnToggleEvents.Content = $(if ($Open) { '收起' } else { '展开' })
}

# =============================================================================================
# 事件绑定
# =============================================================================================

$ui.BtnSave.Add_Click({ Submit-Form })
$ui.BtnCancel.Add_Click({ Reset-Form })
$ui.BtnReloadAliases.Add_Click({ Load-Aliases; Set-Hint '已重新读取 ~/.ssh/config' 'ok' })
$ui.BtnStartAll.Add_Click({ Invoke-Action '/api/startall' '正在启动全部隧道…' '已启动全部隧道' })
$ui.BtnStopAll.Add_Click({ Invoke-Action '/api/stopall' '正在停止全部隧道…' '已停止全部隧道（守护进程仍在后台运行）' })
$ui.BtnToggleEvents.Add_Click({ Set-EventsOpen (-not $script:EventsOpen) })
$ui.BtnOpenDir.Add_Click({ try { Start-Process -FilePath 'explorer.exe' -ArgumentList ('"{0}"' -f $AppDir) } catch { } })
$ui.BannerButton.Add_Click({
    if ([string] $this.Tag -eq 'engine') { $script:AutoStartTried = $true; Start-Engine }
})

foreach ($tb in @($ui.LocalBox, $ui.RemoteBox)) {
    $tb.Add_PreviewTextInput({ param($s, $e) if ($e.Text -notmatch '^[0-9]+$') { $e.Handled = $true } })
    $tb.Add_GotKeyboardFocus({ param($s, $e) $s.SelectAll() })
}

$window.Add_PreviewKeyDown({
    param($s, $e)
    if ($e.Key -eq 'Escape' -and $script:EditId) {
        Reset-Form
        $e.Handled = $true
    } elseif ($e.Key -eq 'Return' -and ($ui.LocalBox.IsKeyboardFocused -or $ui.RemoteBox.IsKeyboardFocused)) {
        Submit-Form
        $e.Handled = $true
    }
})

$window.Add_SourceInitialized({
    try {
        $hwnd = (New-Object System.Windows.Interop.WindowInteropHelper($window)).Handle
        $on = 1
        # Windows 10 20H1+ / 11：深色标题栏（旧版本使用属性 19）
        if ([CadV1.Native]::DwmSetWindowAttribute($hwnd, 20, [ref] $on, 4) -ne 0) { [void][CadV1.Native]::DwmSetWindowAttribute($hwnd, 19, [ref] $on, 4) }
        # Windows 11：标题栏颜色与窗口背景一致（COLORREF 0x00BBGGRR）
        $caption = 0x000C0B0B
        [void][CadV1.Native]::DwmSetWindowAttribute($hwnd, 35, [ref] $caption, 4)
    } catch { }
})

try {
    if (Test-Path -LiteralPath $IconFile) { $window.Icon = [System.Windows.Media.Imaging.BitmapFrame]::Create((New-Object System.Uri($IconFile))) }
} catch { }

$window.Dispatcher.Add_UnhandledException({
    param($s, $e)
    Write-AppLog ("ui error: " + $e.Exception.ToString())
    $e.Handled = $true
})

$uiTimer = New-Object System.Windows.Threading.DispatcherTimer
$uiTimer.Interval = [TimeSpan]::FromMilliseconds(100)
$uiTimer.Add_Tick({
    Process-Pending
    $now = Get-Date
    if ($script:DeleteArm -and $now -ge $script:DeleteArm.Until) { Reset-DeleteArm }
    foreach ($k in @($script:CopyReset.Keys)) {
        if ($now -ge $script:CopyReset[$k]) {
            $c = $script:Cards[$k]
            if ($c) { $c.BtnCopy.Content = '复制代理命令' }
            $script:CopyReset.Remove($k)
        }
    }
    if ($script:HintResetAt -and $now -ge $script:HintResetAt) {
        if ($script:EditId) { $script:HintResetAt = $null } else { Set-Hint '' }
    }
})

$pollTimer = New-Object System.Windows.Threading.DispatcherTimer
$pollTimer.Interval = [TimeSpan]::FromMilliseconds(1500)
$pollTimer.Add_Tick({ Request-Status })

$window.Add_Loaded({
    Set-Hint ''
    $ui.BtnSave.IsEnabled = $false
    Request-Status
    $uiTimer.Start()
    $pollTimer.Start()
})

$window.Add_Closing({
    Save-Settings
    $uiTimer.Stop()
    $pollTimer.Stop()
})

Load-Settings
Write-AppLog "app start (pid=$PID)"
try {
    [void]$window.ShowDialog()
} finally {
    try { $script:AppMutex.ReleaseMutex() } catch { }
    Write-AppLog 'app exit'
}
# 不等待后台请求线程，直接退出进程
[System.Environment]::Exit(0)
