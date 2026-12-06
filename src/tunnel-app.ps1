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
$script:AliasesAgain = $false
$script:PendingSelect = $null
$script:SshDlg = $null
$script:NewSshResult = $null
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

    <Style x:Key="Check" TargetType="CheckBox">
      <Setter Property="Foreground" Value="#C8C8CE"/>
      <Setter Property="FontSize" Value="12.5"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="CheckBox">
            <StackPanel Orientation="Horizontal" Background="Transparent">
              <Border x:Name="box" Width="16" Height="16" CornerRadius="4" BorderThickness="1" BorderBrush="#45454C" Background="#0F0F11" VerticalAlignment="Center">
                <Path x:Name="mark" Data="M3,7.5 L6,10.5 L11.5,4.5" Stroke="#0B0B0C" StrokeThickness="2" Visibility="Collapsed"
                      StrokeStartLineCap="Round" StrokeEndLineCap="Round" StrokeLineJoin="Round"/>
              </Border>
              <ContentPresenter Margin="9,0,0,0" VerticalAlignment="Center"/>
            </StackPanel>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="box" Property="BorderBrush" Value="#8A8A92"/></Trigger>
              <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="box" Property="BorderBrush" Value="#CFCFD4"/></Trigger>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="box" Property="Background" Value="#F2F2F3"/>
                <Setter TargetName="box" Property="BorderBrush" Value="#F2F2F3"/>
                <Setter TargetName="mark" Property="Visibility" Value="Visible"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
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
          <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,-2,-8,-2">
            <Button x:Name="BtnNewSshConfig" Content="新建 SSH 配置" Style="{StaticResource BtnText}"
                    ToolTip="填写服务器信息，追加一个 Host 段到 ~/.ssh/config"/>
            <Button x:Name="BtnReloadAliases" Content="刷新主机列表" Style="{StaticResource BtnText}" Margin="2,0,0,0"
                    ToolTip="重新读取 ~/.ssh/config"/>
          </StackPanel>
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
      <Border x:Name="LockBadge" CornerRadius="9" Padding="8,1" Margin="12,0,0,0" Background="#1E1E22" VerticalAlignment="Center" Visibility="Collapsed">
        <TextBlock x:Name="LockText" FontSize="11" Foreground="#C8C8CE"/>
      </Border>
    </StackPanel>
    <TextBlock x:Name="DetailText" Margin="21,8,0,0" FontSize="12" Foreground="{DynamicResource MutedBrush}" TextWrapping="Wrap"/>
    <TextBlock x:Name="TestText" Margin="21,4,0,0" FontSize="12" TextWrapping="Wrap" Visibility="Collapsed"/>
    <TextBlock x:Name="LockNoteText" Margin="21,4,0,0" FontSize="12" TextWrapping="Wrap" Visibility="Collapsed"/>
    <StackPanel x:Name="WarnPanel" Margin="21,2,0,0"/>
    <DockPanel Margin="21,12,0,0" LastChildFill="False">
      <Button x:Name="BtnToggle" Style="{DynamicResource BtnSm}" MinWidth="58"/>
      <Button x:Name="BtnRestart" Content="重启" Style="{DynamicResource BtnSm}" Margin="6,0,0,0" ToolTip="断开并立即重新建立隧道"/>
      <Button x:Name="BtnTest" Content="自检" Style="{DynamicResource BtnSm}" Margin="6,0,0,0" ToolTip="登录服务器，检查端口监听并通过隧道测试联网"/>
      <Button x:Name="BtnCopy" Content="复制代理命令" Style="{DynamicResource BtnSm}" Margin="6,0,0,0" ToolTip="复制 export http_proxy=… 命令，粘贴到服务器终端即可让当前 shell 走代理"/>
      <Button x:Name="BtnLock" Content="限本身份" Style="{DynamicResource BtnSm}" Margin="6,0,0,0" ToolTip="只允许这条隧道登录的用户使用代理端口"/>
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
foreach ($n in @('SummaryText', 'BtnStartAll', 'BtnStopAll', 'Banner', 'BannerText', 'BannerButton', 'FormCard', 'FormTitle', 'BtnNewSshConfig', 'BtnReloadAliases',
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
    # 已有请求在途：等它回来后再读一次，保证能读到刚写入的配置
    if ($script:AliasesInFlight) { $script:AliasesAgain = $true; return }
    $script:AliasesInFlight = $true
    Send-Request '/api/aliases' 'GET' 6000 {
        param($res, $data, $ctx)
        $script:AliasesInFlight = $false
        if ($script:AliasesAgain) { $script:AliasesAgain = $false; Load-Aliases; return }
        if ($res.Ok -and $data -and $data.ok) {
            Set-Aliases @($data.aliases | Where-Object { $_ })
        } elseif ($script:PendingSelect) {
            # 守护进程暂时不可用：先把新别名放进本地列表，连上后会自动重新读取
            Set-Aliases @($ui.AliasBox.ItemsSource | Where-Object { $_ }) '守护进程未连接，主机列表暂未刷新'
        } else {
            Set-Hint ('读取 SSH 主机列表失败：' + (Format-NetError $res)) 'error'
        }
    }
}

function Set-Aliases($Items, [string] $MissingNote = '') {
    $items = [string[]] @($Items)
    $cur = [string] $ui.AliasBox.SelectedItem
    $ui.AliasBox.ItemsSource = $items
    if ($cur -and ($items -contains $cur)) { $ui.AliasBox.SelectedItem = $cur }
    elseif ($items.Count -gt 0 -and -not $script:EditId) { $ui.AliasBox.SelectedIndex = 0 }
    $script:AliasesLoaded = $true
    if ($items.Count -eq 0) {
        $ui.AliasBox.Tag = '~/.ssh/config 中没有主机'
        Set-Hint '没有在 ~/.ssh/config 中找到主机别名（Host xxx）。点「新建 SSH 配置」添加一台服务器，或配置好后点「刷新主机列表」。' 'warn'
    } else {
        $ui.AliasBox.Tag = '选择 SSH 主机'
    }

    # 刚通过「新建 SSH 配置」写入的别名：自动选中
    if ($script:PendingSelect) {
        $want = $script:PendingSelect
        $script:PendingSelect = $null
        $hit = @($items | Where-Object { $_ -eq $want.Alias }) | Select-Object -First 1
        if ($hit) {
            $ui.AliasBox.SelectedItem = $hit
            $tail = $(if ($want.OpenTerminal) { '已打开终端进行首次连接，确认主机指纹后即可添加隧道。' } else { ('首次使用前请先在终端执行 ssh {0} 确认主机指纹。' -f $want.Alias) })
            Set-Hint ('已写入 {0}：Host {1}　{2}' -f $want.Label, $want.Alias, $tail) 'ok'
        } else {
            $merged = [string[]] (@($items) + @($want.Alias) | Sort-Object -Unique)
            $ui.AliasBox.ItemsSource = $merged
            $ui.AliasBox.SelectedItem = $want.Alias
            $note = $MissingNote
            if (-not $note) {
                if ($env:CADV1_SSH_CONFIG) { $note = '注意：CADV1_SSH_CONFIG 指向了其他文件，守护进程读取的仍是 ~/.ssh/config，用这个别名添加隧道会被拒绝' }
                else { $note = '但守护进程暂时没读到这个别名，请稍后点「刷新主机列表」' }
            }
            Set-Hint ('已写入 {0}：Host {1}（{2}）' -f $want.Label, $want.Alias, $note) 'warn'
        }
        # 这条提示包含后续操作建议，不自动消失
        $script:HintResetAt = $null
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
            'WarnPanel', 'BtnToggle', 'BtnRestart', 'BtnTest', 'BtnCopy', 'BtnLock', 'BtnEdit', 'BtnLog', 'BtnDelete', 'LogBorder', 'LogBox',
            'LockBadge', 'LockText', 'LockNoteText')) {
        $c[$n] = $root.FindName($n)
    }
    foreach ($b in @('BtnToggle', 'BtnRestart', 'BtnTest', 'BtnCopy', 'BtnLock', 'BtnEdit', 'BtnLog', 'BtnDelete')) { $c[$b].Tag = $Id }
    $c.BtnToggle.Add_Click({ Invoke-CardToggle ([string] $this.Tag) })
    $c.BtnRestart.Add_Click({ $id = [string] $this.Tag; Invoke-Action ("/api/profile/restart?id={0}" -f $id) '正在重启…' '已重启，正在重新连接' })
    $c.BtnTest.Add_Click({ Invoke-CardTest ([string] $this.Tag) })
    $c.BtnLock.Add_Click({ Invoke-CardLock ([string] $this.Tag) })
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
    if ($p.locking) {
        $c.BtnLock.Content = '处理中…'
        $c.BtnLock.IsEnabled = $false
    } else {
        $c.BtnLock.IsEnabled = $true
        if ($p.lock) {
            $c.BtnLock.Content = '解除限制'
            $c.BtnLock.ToolTip = ('当前仅 {0}（UID {1}）可使用服务器端口 {2}，点击解除' -f $p.lockUser, $p.lockUid, $p.remotePort)
        } else {
            $c.BtnLock.Content = '限本身份'
            $c.BtnLock.ToolTip = '只允许这条隧道登录的用户使用服务器端口（服务端按 UID 限制，需要同一台服务器的 root 别名）'
        }
    }
    if ($p.lock) {
        $c.LockText.Text = ('仅 {0} 可用' -f $p.lockUser)
        $c.LockBadge.Visibility = 'Visible'
    } else {
        $c.LockBadge.Visibility = 'Collapsed'
    }
    if ($p.lockNote -and $p.lockNote.text) {
        if ($p.locking) {
            $c.LockNoteText.Text = [string] $p.lockNote.text
            $c.LockNoteText.Foreground = $BrushMuted
        } else {
            $mark = $(if ($p.lockNote.ok) { '✓' } else { '✗' })
            $c.LockNoteText.Text = ('{0} {1}　{2}' -f $mark, $p.lockNote.time, $p.lockNote.text)
            $c.LockNoteText.Foreground = $(if ($p.lockNote.ok) { $script:Levels['ok'].Fg } else { $script:Levels['error'].Fg })
        }
        $c.LockNoteText.Visibility = 'Visible'
    } else {
        $c.LockNoteText.Visibility = 'Collapsed'
    }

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

function Invoke-CardLock([string] $Id) {
    $c = $script:Cards[$Id]
    if (-not $c -or -not $c.Data -or $c.Data.locking) { return }
    $p = $c.Data
    $enable = 0
    if (-not $p.lock) {
        $msg = ("开启后，服务器上只有 {0} 登录的用户能连接 127.0.0.1:{1}，其他用户（包括 root）会被拒绝；隧道断开期间其他用户也无法抢占这个端口冒充代理。`n`n" +
            "守护进程会：`n  1. 以 {0} 登录服务器，读取 UID 和机器标识`n  2. 用 ~/.ssh/config 中同一台服务器的 root 别名安装 systemd 单元 cadv1-lock-{1} 和 iptables 规则（每 20 秒自检，开机自动恢复）`n`n" +
            "开启后需要先「解除限制」才能修改服务器端口或删除这条隧道。继续吗？") -f $p.alias, $p.remotePort
        $ans = 'No'
        try {
            $ans = [string] [System.Windows.MessageBox]::Show($window, $msg, '限本身份', [System.Windows.MessageBoxButton]::YesNo,
                [System.Windows.MessageBoxImage]::Question, [System.Windows.MessageBoxResult]::No)
        } catch { Write-AppLog "lock confirm failed: $($_.Exception.Message)" }
        if ($ans -ne 'Yes') { return }
        $enable = 1
    }
    $c.BtnLock.IsEnabled = $false
    $c.BtnLock.Content = '处理中…'
    $okText = $(if ($enable) { '正在登录服务器设置访问限制（约 5-20 秒），结果会显示在卡片上' } else { '正在登录服务器解除限制，结果会显示在卡片上' })
    Invoke-Action ("/api/profile/lock?id={0}&enable={1}" -f $Id, $enable) '' $okText
}

function Invoke-CardDelete([string] $Id) {
    $c = $script:Cards[$Id]
    if (-not $c) { return }
    $now = Get-Date
    if ($script:DeleteArm -and $script:DeleteArm.Id -eq $Id -and $now -lt $script:DeleteArm.Until) {
        $script:DeleteArm = $null
        $c.BtnDelete.Content = '删除'
        $c.BtnDelete.ClearValue([System.Windows.Controls.Control]::ForegroundProperty)
        $path = "/api/profile/delete?id=$Id"
        if ($c.Data.lock -or $c.Data.locking) { $path += '&force=1' }
        Invoke-Action $path '正在删除…' ('已删除 ' + $c.Data.alias)
        return
    }
    Reset-DeleteArm
    $script:DeleteArm = @{ Id = $Id; Until = $now.AddSeconds(3) }
    if ($c.Data -and ($c.Data.lock -or $c.Data.locking)) {
        $script:DeleteArm.Until = $now.AddSeconds(5)
        $c.BtnDelete.Content = '仍要删除？'
        Set-Hint ("{0} 开启了「限本身份」。建议先点「解除限制」再删除；直接删除会把 cadv1-lock-{1} 规则留在服务器上，该端口仍只允许原用户使用。" -f $c.Data.alias, $c.Data.remotePort) 'warn'
    } else {
        $c.BtnDelete.Content = '确认删除？'
    }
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
# 新建 SSH 配置：把 Host 段追加到 ~/.ssh/config（守护进程不需要改动，刷新主机列表时就能读到）
# =============================================================================================

# 比守护进程的别名规则更严格（守护进程允许的字符集是它的超集）
$script:NewAliasPattern = '^[A-Za-z0-9_][A-Za-z0-9._-]{0,63}$'

$script:SshDialogXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="新建 SSH 配置" Width="520" SizeToContent="Height" ResizeMode="NoResize"
        WindowStartupLocation="CenterOwner" ShowInTaskbar="False"
        Background="#0B0B0C" Foreground="#F2F2F3"
        FontFamily="Segoe UI Variable Text, Segoe UI, Microsoft YaHei UI" FontSize="13"
        UseLayoutRounding="True" SnapsToDevicePixels="True" TextOptions.TextFormattingMode="Display">
  <!--RESOURCES-->
  <StackPanel Margin="24,20,24,20">
    <TextBlock Text="新建 SSH 配置" FontSize="17" FontWeight="SemiBold"/>
    <TextBlock x:Name="PathText" FontSize="12" Foreground="#9A9AA3" Margin="0,4,0,0" TextWrapping="Wrap"/>

    <Grid Margin="0,18,0,0">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="*"/>
        <ColumnDefinition Width="12"/>
        <ColumnDefinition Width="110"/>
      </Grid.ColumnDefinitions>
      <Grid.RowDefinitions>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
      </Grid.RowDefinitions>
      <TextBlock Grid.Row="0" Grid.ColumnSpan="3" Text="别名（Host）" Style="{StaticResource Caption}"/>
      <TextBox x:Name="AliasInput" Grid.Row="1" Grid.ColumnSpan="3" Style="{StaticResource Field}" TextAlignment="Left" MaxLength="64"
               ToolTip="字母、数字或下划线开头，可包含 . _ -，最长 64 个字符；之后在下拉框里显示的就是它"/>
      <TextBlock Grid.Row="2" Grid.ColumnSpan="3" Text="主机地址（HostName）" Style="{StaticResource Caption}" Margin="1,12,0,6"/>
      <TextBox x:Name="HostInput" Grid.Row="3" Grid.ColumnSpan="3" Style="{StaticResource Field}" TextAlignment="Left" MaxLength="255"
               ToolTip="IPv4、IPv6 或域名，例如 203.0.113.10、gpu01.example.com"/>
      <TextBlock Grid.Row="4" Text="用户名（User）" Style="{StaticResource Caption}" Margin="1,12,0,6"/>
      <TextBlock Grid.Row="4" Grid.Column="2" Text="端口（Port）" Style="{StaticResource Caption}" Margin="1,12,0,6"/>
      <TextBox x:Name="UserInput" Grid.Row="5" Style="{StaticResource Field}" TextAlignment="Left" MaxLength="64"/>
      <TextBox x:Name="PortInput" Grid.Row="5" Grid.Column="2" Style="{StaticResource Field}" MaxLength="5" Text="22"/>
      <TextBlock Grid.Row="6" Grid.ColumnSpan="3" Text="私钥路径（IdentityFile，可选）" Style="{StaticResource Caption}" Margin="1,12,0,6"/>
      <Grid Grid.Row="7" Grid.ColumnSpan="3">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>
        <TextBox x:Name="KeyInput" Style="{StaticResource Field}" TextAlignment="Left" MaxLength="260"
                 ToolTip="例如 ~/.ssh/id_ed25519；留空则使用 ssh 的默认密钥"/>
        <Button x:Name="BtnBrowse" Grid.Column="1" Content="浏览…" Style="{StaticResource Btn}" Height="34" Margin="8,0,0,0"/>
      </Grid>
    </Grid>

    <TextBlock Text="将追加以下内容" Style="{StaticResource Caption}" Margin="1,16,0,6"/>
    <Border Background="#141416" BorderBrush="#26262A" BorderThickness="1" CornerRadius="8">
      <TextBox x:Name="Preview" Style="{StaticResource LogBox}" Height="124" Focusable="False"/>
    </Border>

    <CheckBox x:Name="OpenTerminal" Style="{StaticResource Check}" Margin="1,14,0,0"
              Content="写入后打开终端连接一次（新服务器需先确认主机指纹）"/>
    <TextBlock x:Name="ErrorText" Foreground="#FF9A9A" FontSize="12.5" TextWrapping="Wrap" Margin="1,12,0,0" Visibility="Collapsed"/>

    <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,18,0,0">
      <Button x:Name="BtnDlgCancel" Content="取消" Style="{StaticResource Btn}" IsCancel="True" Height="34" MinWidth="80"/>
      <Button x:Name="BtnDlgSave" Content="写入配置" Style="{StaticResource BtnPrimary}" IsDefault="True" Height="34" MinWidth="100" Margin="8,0,0,0"/>
    </StackPanel>
  </StackPanel>
</Window>
'@

function Get-SshConfigPath {
    if ($env:CADV1_SSH_CONFIG) { return [string] $env:CADV1_SSH_CONFIG }
    return (Join-Path $env:USERPROFILE '.ssh\config')
}

function Get-SshConfigLabel([string] $Path) {
    if ($env:CADV1_SSH_CONFIG) { return $Path }
    return '~/.ssh/config'
}

function Find-SshExe {
    try {
        $cmd = Get-Command ssh.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cmd) { return [string] $cmd.Source }
    } catch { }
    $sys = Join-Path $env:SystemRoot 'System32\OpenSSH\ssh.exe'
    if (Test-Path -LiteralPath $sys) { return $sys }
    return ''
}

function Test-HasControlChar([string] $Text) {
    # 换行、回车、制表符等：写进配置会变成新的一行指令，一律拒绝
    return ($Text -match '[\x00-\x1F\x7F]')
}

function Get-SshConfigHostNames([string] $Text, [string] $BaseDir, [int] $Depth = 0) {
    # 收集配置里出现过的 Host 名（含 Include 的文件），用于重名检查
    $names = New-Object System.Collections.ArrayList
    foreach ($line in ($Text -split "`r?`n")) {
        $t = $line.Trim()
        if ($t -match '^Host(?:\s+|\s*=\s*)(.+)$') {
            foreach ($tok in ($Matches[1] -split '\s+')) {
                if ($tok.StartsWith('#')) { break }
                $tok = $tok.Trim('"')
                if ($tok -and -not $tok.StartsWith('!')) { [void]$names.Add($tok) }
            }
        } elseif ($Depth -lt 4 -and $BaseDir -and $t -match '^Include(?:\s+|\s*=\s*)(.+)$') {
            foreach ($pat in ($Matches[1] -split '\s+')) {
                try {
                    $p = $pat.Trim('"')
                    if (-not $p -or $p.StartsWith('#')) { break }
                    if ($p.StartsWith('~')) { $p = $env:USERPROFILE + '\' + $p.Substring(1).TrimStart('/', '\') }
                    elseif (-not [System.IO.Path]::IsPathRooted($p)) { $p = Join-Path $BaseDir $p }
                    foreach ($f in @(Get-ChildItem -Path $p -File -ErrorAction SilentlyContinue)) {
                        $sub = [System.IO.File]::ReadAllText($f.FullName)
                        foreach ($n in @(Get-SshConfigHostNames $sub $BaseDir ($Depth + 1))) { [void]$names.Add($n) }
                    }
                } catch { }
            }
        }
    }
    return $names.ToArray()
}

function Test-NewHostName([string] $Raw) {
    if (Test-HasControlChar $Raw) { return @{ Error = '主机地址不能包含换行、制表符等控制字符。' } }
    $v = ([string] $Raw).Trim()
    if (-not $v) { return @{ Error = '请填写主机地址（IP 或域名）。' } }
    if ($v -match '\s') { return @{ Error = '主机地址不能包含空格。' } }
    if ($v.Length -ge 2 -and $v.StartsWith('[') -and $v.EndsWith(']')) { $v = $v.Substring(1, $v.Length - 2) }
    if ($v.StartsWith('-')) { return @{ Error = '主机地址不能以 - 开头。' } }
    if ($v.Contains('%')) { return @{ Error = '主机地址不能包含 %（暂不支持带网卡后缀的 IPv6 地址）。' } }
    if ($v.Contains(':')) {
        $ip = $null
        if ([System.Net.IPAddress]::TryParse($v, [ref] $ip) -and $ip.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6) { return @{ Value = $v } }
        return @{ Error = ('{0} 不是有效的 IPv6 地址。' -f $v) }
    }
    if ($v -match '^[0-9.]+$') {
        # 不允许前导 0：系统解析时 010 会被当成八进制，实际连到别的地址
        $octet = '(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)'
        if ($v -match ('^{0}\.{0}\.{0}\.{0}$' -f $octet)) { return @{ Value = $v } }
        return @{ Error = ('{0} 不是有效的 IPv4 地址（每段 0-255，且不能有前导 0）。' -f $v) }
    }
    $label = '[A-Za-z0-9_](?:[A-Za-z0-9_-]{0,61}[A-Za-z0-9_])?'
    if ($v.Length -le 253 -and $v -match ('^{0}(?:\.{0})*\.?$' -f $label)) { return @{ Value = $v } }
    return @{ Error = '主机地址只能是 IPv4、IPv6 或域名（字母、数字、- 和 .）。' }
}

function Test-NewUser([string] $Raw) {
    if (Test-HasControlChar $Raw) { return @{ Error = '用户名不能包含换行、制表符等控制字符。' } }
    $v = ([string] $Raw).Trim()
    if (-not $v) { return @{ Error = '请填写登录用户名。' } }
    if ($v -match '\s') { return @{ Error = '用户名不能包含空格。' } }
    if ($v.StartsWith('-')) { return @{ Error = '用户名不能以 - 开头。' } }
    # 引号会改变 ssh 的参数解析，# 会被当作注释，% 会被当作变量展开
    if ($v -match '["''#%]') { return @{ Error = '用户名不能包含引号、# 或 %。' } }
    return @{ Value = $v }
}

function Test-NewPort([string] $Raw) {
    if (Test-HasControlChar $Raw) { return @{ Error = '端口不能包含换行等控制字符。' } }
    $v = ([string] $Raw).Trim()
    if (-not $v) { return @{ Value = 22 } }
    if ($v -notmatch '^\d{1,5}$') { return @{ Error = '端口必须是 1-65535 之间的数字。' } }
    $n = [int] $v
    if ($n -lt 1 -or $n -gt 65535) { return @{ Error = '端口必须是 1-65535 之间的数字。' } }
    return @{ Value = $n }
}

function Test-NewIdentity([string] $Raw) {
    # 返回 Value：写进配置的形式（~/ 开头、正斜杠、必要时加引号）；FullPath：本机实际路径（用于检查文件是否存在）
    if (Test-HasControlChar $Raw) { return @{ Error = '私钥路径不能包含换行等控制字符。' } }
    $v = ([string] $Raw).Trim()
    if ($v.Length -ge 2 -and $v.StartsWith('"') -and $v.EndsWith('"')) { $v = $v.Substring(1, $v.Length - 2).Trim() }
    if (-not $v) { return @{ Value = ''; FullPath = '' } }
    if ($v.Contains('"')) { return @{ Error = '私钥路径不能包含双引号。' } }
    $full = ''
    $cfg = ''
    if ($v.StartsWith('~')) {
        $rest = $v.Substring(1)
        if (-not ($rest.StartsWith('/') -or $rest.StartsWith('\')) -or $rest.Length -lt 2) {
            return @{ Error = '私钥路径只支持 ~/ 开头的写法（例如 ~/.ssh/id_ed25519）。' }
        }
        $full = $env:USERPROFILE + ($rest -replace '/', '\')
        $cfg = '~' + ($rest -replace '\\', '/')
    } elseif ($v -match '^[A-Za-z]:[\\/]' -or $v.StartsWith('\\')) {
        $full = $v -replace '/', '\'
        $cfg = $v -replace '\\', '/'
        # 位于用户目录下时写成 ~/ 形式：便于阅读，换电脑或改用户名也不受影响
        $profileDir = $env:USERPROFILE.TrimEnd('\') + '\'
        if ($full.StartsWith($profileDir, [System.StringComparison]::OrdinalIgnoreCase)) {
            $cfg = '~/' + ($full.Substring($profileDir.Length) -replace '\\', '/')
        }
    } else {
        return @{ Error = '私钥路径请填写绝对路径（如 C:\keys\id_ed25519），或以 ~/ 开头的路径。' }
    }
    # ssh 会把 % 当作变量展开；含空格或 # 时整体加引号
    $cfg = $cfg.Replace('%', '%%')
    if ($cfg -match '[\s#]') { $cfg = '"' + $cfg + '"' }
    return @{ Value = $cfg; FullPath = $full }
}

function New-SshHostBlock($Fields, [string] $NewLine) {
    $lines = @(
        ('# Added by CAD-V1 Tunnel {0}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm')),
        ('Host {0}' -f $Fields.Alias),
        ('    HostName {0}' -f $Fields.HostName),
        ('    User {0}' -f $Fields.User),
        ('    Port {0}' -f $Fields.Port)
    )
    if ($Fields.Identity) { $lines += ('    IdentityFile {0}' -f $Fields.Identity) }
    return (($lines -join $NewLine) + $NewLine)
}

function Get-NewSshFields($d) {
    $aliasRaw = [string] $d.AliasInput.Text
    if (Test-HasControlChar $aliasRaw) { return @{ Error = '别名不能包含换行等控制字符。'; Focus = $d.AliasInput } }
    $alias = $aliasRaw.Trim()
    if (-not $alias) { return @{ Error = '请填写别名（Host）。'; Focus = $d.AliasInput } }
    if ($alias -notmatch $script:NewAliasPattern) {
        return @{ Error = '别名只能以字母、数字或下划线开头，后面可包含字母、数字和 . _ -，最长 64 个字符。'; Focus = $d.AliasInput }
    }
    $h = Test-NewHostName ([string] $d.HostInput.Text)
    if ($h.Error) { return @{ Error = $h.Error; Focus = $d.HostInput } }
    $u = Test-NewUser ([string] $d.UserInput.Text)
    if ($u.Error) { return @{ Error = $u.Error; Focus = $d.UserInput } }
    $p = Test-NewPort ([string] $d.PortInput.Text)
    if ($p.Error) { return @{ Error = $p.Error; Focus = $d.PortInput } }
    $k = Test-NewIdentity ([string] $d.KeyInput.Text)
    if ($k.Error) { return @{ Error = $k.Error; Focus = $d.KeyInput } }
    return @{ Fields = @{ Alias = $alias; HostName = $h.Value; User = $u.Value; Port = [int] $p.Value; Identity = $k.Value; IdentityFull = $k.FullPath } }
}

function Read-SshConfigSnapshot([string] $Path) {
    $snap = @{ Path = $Path; Exists = $false; IsLink = $false; Bytes = [byte[]] @(); Text = ''; NewLine = "`r`n" }
    if (Test-Path -LiteralPath $Path -PathType Container) { throw ('{0} 是一个文件夹，不是配置文件。' -f $Path) }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $snap }
    $item = Get-Item -LiteralPath $Path -Force
    $snap.Exists = $true
    $snap.IsLink = [bool] ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)
    $snap.Bytes = [System.IO.File]::ReadAllBytes($Path)
    $b = $snap.Bytes
    # PowerShell 5.1 的 > 重定向会写出 UTF-16 文件，ssh 读不了；往里追加 UTF-8 只会让它彻底损坏
    if ($b.Length -ge 2 -and (($b[0] -eq 0xFF -and $b[1] -eq 0xFE) -or ($b[0] -eq 0xFE -and $b[1] -eq 0xFF))) {
        throw ('{0} 是 UTF-16 编码，ssh 无法读取这种文件。请先用记事本「另存为」UTF-8 编码后再试。' -f $Path)
    }
    $snap.Text = (New-Object System.Text.UTF8Encoding($false)).GetString($b)
    if ($snap.Text.Contains("`r`n")) { $snap.NewLine = "`r`n" } elseif ($snap.Text.Contains("`n")) { $snap.NewLine = "`n" }
    return $snap
}

function Get-AppendSeparator($Snap) {
    # 与已有内容之间恰好留一个空行
    $b = $Snap.Bytes
    $n = $b.Length
    if ($n -eq 0) { return '' }
    if ($b[$n - 1] -ne 10) { return ($Snap.NewLine + $Snap.NewLine) }
    if ($n -ge 2 -and $b[$n - 2] -eq 10) { return '' }
    if ($n -ge 3 -and $b[$n - 2] -eq 13 -and $b[$n - 3] -eq 10) { return '' }
    return $Snap.NewLine
}

function Invoke-SshResolve([string] $SshExe, [string] $ConfigFile, [string] $Alias) {
    # 用 ssh -G 解析配置（不会发起连接），返回最终生效的 hostname / user / port
    $r = @{ Ok = $false; Values = @{}; Error = '' }
    $p = $null
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $SshExe
        $psi.Arguments = ('-G -F "{0}" {1}' -f $ConfigFile, $Alias)
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $p = [System.Diagnostics.Process]::Start($psi)
        $outTask = $p.StandardOutput.ReadToEndAsync()
        $errTask = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit(5000)) {
            try { $p.Kill() } catch { }
            $r.Error = 'ssh -G 超时'
            return $r
        }
        $out = ''
        $err = ''
        if ($outTask.Wait(2000)) { $out = $outTask.Result }
        if ($errTask.Wait(2000)) { $err = $errTask.Result }
        foreach ($line in ($out -split "`r?`n")) {
            if ($line -match '^(hostname|user|port)\s+(.+)$') { $r.Values[$Matches[1]] = $Matches[2].Trim() }
        }
        if ($p.ExitCode -ne 0 -or -not $r.Values['hostname']) {
            $r.Error = $err.Trim()
            if (-not $r.Error) { $r.Error = ('ssh -G 退出码 {0}' -f $p.ExitCode) }
            return $r
        }
        $r.Ok = $true
    } catch {
        $r.Error = $_.Exception.Message
    } finally {
        if ($p) { $p.Dispose() }
    }
    return $r
}

function Test-SshOverride($Snap, [byte[]] $All, $Fields) {
    # ssh 对每个选项只采用「第一次出现」的值：文件靠前的 Host * / 通配符段会悄悄覆盖追加在末尾的设置。
    # 写入前用一份临时副本让 ssh -G 实际解析一遍，有偏差就提醒用户。
    if (-not $Snap.Exists) { return '' }
    $ssh = Find-SshExe
    if (-not $ssh) { return '' }
    $check = $Snap.Path + '.cadv1-check'
    $r = $null
    try {
        [System.IO.File]::WriteAllBytes($check, $All)
        $r = Invoke-SshResolve $ssh $check $Fields.Alias
    } catch {
        return ''
    } finally {
        Remove-Item -LiteralPath $check -Force -ErrorAction SilentlyContinue
    }
    if (-not $r.Ok) {
        # 临时文件权限检查失败不代表真实配置有问题，跳过
        if ($r.Error -match 'Bad owner or permissions') { return '' }
        $msg = $r.Error.Replace($check, $Snap.Path)
        return ("ssh 解析加入新段落后的配置时报错：`n{0}`n`n这通常是已有配置里的问题，用它的隧道也可能连不上。" -f $msg)
    }
    $diff = @()
    $v = $r.Values
    if ($v['hostname'] -ne $Fields.HostName) { $diff += ('HostName 实际为 {0}（填写的是 {1}）' -f $v['hostname'], $Fields.HostName) }
    if ($v['user'] -and $v['user'] -ne $Fields.User) { $diff += ('User 实际为 {0}（填写的是 {1}）' -f $v['user'], $Fields.User) }
    if ($v['port'] -and $v['port'] -ne [string] $Fields.Port) { $diff += ('Port 实际为 {0}（填写的是 {1}）' -f $v['port'], $Fields.Port) }
    if ($diff.Count -eq 0) { return '' }
    return ("配置文件中更靠前的段落会覆盖新写入的值（ssh 对每个选项只采用第一次出现的值）：`n    " + ($diff -join "`n    ") +
        "`n`n常见原因是文件开头的 Host * 或通配符段。可以写入后手动把新段落移到这些段落之前。")
}

function Add-BytesWithRollback([string] $Path, [long] $ExpectedLength, [byte[]] $Payload) {
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::Read)
    try {
        if ($fs.Length -ne $ExpectedLength) { throw '配置文件在填写期间被其他程序修改了，请关闭窗口后重试。' }
        [void]$fs.Seek(0, [System.IO.SeekOrigin]::End)
        try {
            $fs.Write($Payload, 0, $Payload.Length)
            $fs.Flush($true)
        } catch {
            try { $fs.SetLength($ExpectedLength); $fs.Flush($true) } catch { }
            throw
        }
    } finally {
        $fs.Dispose()
    }
}

function Write-SshConfigBytes($Snap, [byte[]] $All, [byte[]] $Payload) {
    # 保证要么完整写入，要么保持原样：不会留下半截配置
    $path = $Snap.Path
    $bak = $path + '.bak.cadv1'
    $tmp = $path + '.cadv1.tmp'
    $origB64 = [Convert]::ToBase64String($Snap.Bytes)
    $dir = Split-Path -Parent $path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

    if (-not $Snap.Exists) {
        if (Test-Path -LiteralPath $path) { throw '配置文件在填写期间被其他程序创建了，请关闭窗口后重试。' }
        try {
            [System.IO.File]::WriteAllBytes($tmp, $All)
            [System.IO.File]::Move($tmp, $path)
        } finally {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        }
    } else {
        if ([Convert]::ToBase64String([System.IO.File]::ReadAllBytes($path)) -ne $origB64) {
            throw '配置文件在填写期间被其他程序修改了，请关闭窗口后重试。'
        }
        Copy-Item -LiteralPath $path -Destination $bak -Force
        $done = $false
        if (-not $Snap.IsLink) {
            # 先写临时文件再整体替换：File.Replace 会保留原文件的权限（OpenSSH 会检查配置文件权限）
            try {
                [System.IO.File]::WriteAllBytes($tmp, $All)
                [System.IO.File]::Replace($tmp, $path, $null)
                $done = $true
            } catch {
                Write-AppLog "ssh config replace failed, fallback to append: $($_.Exception.Message)"
                if (-not (Test-Path -LiteralPath $path)) { Copy-Item -LiteralPath $bak -Destination $path -Force }
            } finally {
                Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
            }
        }
        if (-not $done) {
            # 符号链接（dotfiles 仓库）或替换失败：直接追加，失败时截断回原长度
            if ([Convert]::ToBase64String([System.IO.File]::ReadAllBytes($path)) -ne $origB64) {
                throw ('无法安全写入，原配置已备份为 {0}。' -f $bak)
            }
            Add-BytesWithRollback $path $Snap.Bytes.Length $Payload
        }
    }

    # 回读校验：内容不一致就恢复原样
    $final = ''
    try { $final = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($path)) } catch { }
    if ($final -ne [Convert]::ToBase64String($All)) {
        if ($Snap.Exists) { Copy-Item -LiteralPath $bak -Destination $path -Force }
        else { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
        throw '写入后校验内容不一致，已恢复为原来的配置。'
    }
}

function Show-DialogError($d, [string] $Message, $Focus) {
    $d.ErrorText.Text = $Message
    $d.ErrorText.Visibility = 'Visible'
    if ($Focus) {
        [void]$Focus.Focus()
        $Focus.SelectAll()
    }
}

function Show-DialogMessage([System.Windows.Window] $Owner, [string] $Text, [string] $Button = 'OK', [string] $Icon = 'Warning', [string] $Default = 'None') {
    try {
        $b = [System.Windows.MessageBoxButton] $Button
        $i = [System.Windows.MessageBoxImage] $Icon
        $r = [System.Windows.MessageBoxResult] $Default
        if ($Owner) { return [string] [System.Windows.MessageBox]::Show($Owner, $Text, '新建 SSH 配置', $b, $i, $r) }
        return [string] [System.Windows.MessageBox]::Show($Text, '新建 SSH 配置', $b, $i, $r)
    } catch {
        Write-AppLog "messagebox failed: $($_.Exception.Message)"
        return 'No'
    }
}

function Update-NewSshPreview {
    $d = $script:SshDlg
    if (-not $d) { return }
    try {
        $d.ErrorText.Visibility = 'Collapsed'
        # 预览中把控制字符显示成 ⏎，让粘贴进来的换行一眼可见
        $show = { param($t, $placeholder) $x = (([string] $t) -replace '[\x00-\x1F\x7F]', '⏎').Trim(); if ($x) { $x } else { $placeholder } }
        $port = Test-NewPort ([string] $d.PortInput.Text)
        $key = Test-NewIdentity ([string] $d.KeyInput.Text)
        $f = @{
            Alias    = (& $show $d.AliasInput.Text '<别名>')
            HostName = (& $show $d.HostInput.Text '<主机地址>')
            User     = (& $show $d.UserInput.Text '<用户名>')
            Port     = $(if ($port.Error) { & $show $d.PortInput.Text '22' } else { $port.Value })
            Identity = $(if ($key.Error) { & $show $d.KeyInput.Text '' } else { $key.Value })
        }
        $d.Preview.Text = (New-SshHostBlock $f "`r`n").TrimEnd()
    } catch { }
}

function Invoke-NewSshSave($d, $Dialog) {
    $d.ErrorText.Visibility = 'Collapsed'
    $r = Get-NewSshFields $d
    if ($r.Error) { Show-DialogError $d $r.Error $r.Focus; return }
    $f = $r.Fields
    $path = Get-SshConfigPath

    try {
        $snap = Read-SshConfigSnapshot $path
    } catch {
        [void](Show-DialogMessage $Dialog ("无法读取 {0}：`n{1}`n`n配置文件没有被修改。" -f $path, $_.Exception.Message) 'OK' 'Error')
        return
    }

    # 重名：守护进程读到的列表（含 Include、系统级配置）+ 目标文件本身（含 Include），一律不覆盖
    $known = @($ui.AliasBox.ItemsSource | Where-Object { $_ })
    $inFile = @(Get-SshConfigHostNames $snap.Text (Split-Path -Parent $path))
    if (($known -contains $f.Alias) -or ($inFile -contains $f.Alias)) {
        Show-DialogError $d ('别名 {0} 已经存在，请换一个名字（不会覆盖已有配置）。' -f $f.Alias) $d.AliasInput
        return
    }

    if ($f.Identity) {
        if (-not (Test-Path -LiteralPath $f.IdentityFull -PathType Leaf)) {
            $a = Show-DialogMessage $Dialog ("私钥文件不存在：`n{0}`n`n仍然写入配置吗？（之后再把私钥放到这个位置也可以）" -f $f.IdentityFull) 'YesNo' 'Warning' 'No'
            if ($a -ne 'Yes') { [void]$d.KeyInput.Focus(); return }
        } elseif ($f.IdentityFull -match '\.pub$') {
            $a = Show-DialogMessage $Dialog ("这看起来是公钥文件（.pub）：`n{0}`n`nIdentityFile 应该填写私钥（通常是同名但不带 .pub 的文件）。仍然写入吗？" -f $f.IdentityFull) 'YesNo' 'Warning' 'No'
            if ($a -ne 'Yes') { [void]$d.KeyInput.Focus(); return }
        }
    }

    $block = New-SshHostBlock $f $snap.NewLine
    # 防御性检查：块内行数必须与字段数一致，任何意外的换行都说明有注入，直接中止
    $expectLines = $(if ($f.Identity) { 6 } else { 5 })
    if (@($block.TrimEnd() -split "`r?`n").Count -ne $expectLines -or $block -match '[\x00-\x09\x0B\x0C\x0E-\x1F\x7F]') {
        [void](Show-DialogMessage $Dialog '生成的配置内容异常（包含意外的换行或控制字符），已中止，配置文件没有被修改。' 'OK' 'Error')
        return
    }
    $payload = (New-Object System.Text.UTF8Encoding($false)).GetBytes((Get-AppendSeparator $snap) + $block)
    $all = New-Object byte[] ($snap.Bytes.Length + $payload.Length)
    [Array]::Copy($snap.Bytes, 0, $all, 0, $snap.Bytes.Length)
    [Array]::Copy($payload, 0, $all, $snap.Bytes.Length, $payload.Length)

    $Dialog.Cursor = [System.Windows.Input.Cursors]::Wait
    $warn = ''
    try { $warn = Test-SshOverride $snap $all $f } catch { $warn = '' } finally { $Dialog.Cursor = $null }
    if ($warn) {
        $a = Show-DialogMessage $Dialog ($warn + "`n`n仍要写入吗？") 'YesNo' 'Warning' 'No'
        if ($a -ne 'Yes') { return }
    }

    try {
        Write-SshConfigBytes $snap $all $payload
    } catch {
        Write-AppLog "write ssh config failed: $($_.Exception.Message)"
        [void](Show-DialogMessage $Dialog ("写入 {0} 失败：`n{1}" -f $path, $_.Exception.Message) 'OK' 'Error')
        return
    }

    Write-AppLog ("ssh config: appended Host {0} to {1}" -f $f.Alias, $path)
    $script:NewSshResult = @{ Alias = $f.Alias; Path = $path; OpenTerminal = [bool] $d.OpenTerminal.IsChecked }
    $Dialog.DialogResult = $true
}

function Open-SshTerminal([string] $Alias, [string] $ConfigPath) {
    if ($Alias -notmatch $script:NewAliasPattern) { return }
    $ssh = Find-SshExe
    if (-not $ssh) { Set-Hint '找不到 ssh.exe，无法打开终端进行首次连接。' 'error'; return }
    $cmd = ("Write-Host '首次连接 {0}：如提示确认主机指纹，请核对后输入 yes。登录成功后输入 exit 关闭窗口。'; & '{1}'" -f $Alias, $ssh.Replace("'", "''"))
    if ($env:CADV1_SSH_CONFIG) { $cmd += (" -F '{0}'" -f $ConfigPath.Replace("'", "''")) }
    $cmd += (' ' + $Alias)
    try {
        Start-Process -FilePath 'powershell.exe' -ArgumentList ('-NoExit -NoProfile -Command ' + $cmd)
    } catch {
        Set-Hint ('无法打开终端：' + $_.Exception.Message) 'error'
    }
}

function Show-NewSshConfigDialog {
    $dlg = $null
    try {
        # 复用主窗口的样式资源，保证深色风格一致
        $start = $script:Xaml.IndexOf('<Window.Resources>')
        $endTag = '</Window.Resources>'
        $end = $script:Xaml.IndexOf($endTag)
        $resources = $script:Xaml.Substring($start, $end - $start + $endTag.Length)
        $dlg = [Windows.Markup.XamlReader]::Parse($script:SshDialogXaml.Replace('<!--RESOURCES-->', $resources))
    } catch {
        Write-AppLog "ssh dialog xaml: $($_.Exception.Message)"
        [void](Show-DialogMessage $window ('无法打开「新建 SSH 配置」窗口：' + $_.Exception.Message) 'OK' 'Error')
        return
    }

    $d = @{}
    foreach ($n in @('PathText', 'AliasInput', 'HostInput', 'UserInput', 'PortInput', 'KeyInput', 'BtnBrowse', 'Preview',
            'OpenTerminal', 'ErrorText', 'BtnDlgCancel', 'BtnDlgSave')) {
        $d[$n] = $dlg.FindName($n)
    }
    $script:SshDlg = $d
    $script:NewSshResult = $null

    try {
        $dlg.Owner = $window
        if ($window.Icon) { $dlg.Icon = $window.Icon }
        $path = Get-SshConfigPath
        $d.PathText.Text = $(if (Test-Path -LiteralPath $path) { '将追加到 ' + $path } else { '将新建 ' + $path })

        foreach ($tb in @($d.AliasInput, $d.HostInput, $d.UserInput, $d.PortInput, $d.KeyInput)) {
            $tb.Add_TextChanged({ Update-NewSshPreview })
        }
        $d.PortInput.Add_PreviewTextInput({ param($s, $e) if ($e.Text -notmatch '^[0-9]+$') { $e.Handled = $true } })
        $d.BtnBrowse.Add_Click({
            try {
                $ofd = New-Object Microsoft.Win32.OpenFileDialog
                $ofd.Title = '选择私钥文件'
                $ofd.Filter = '所有文件 (*.*)|*.*'
                $sshDir = Join-Path $env:USERPROFILE '.ssh'
                if (Test-Path -LiteralPath $sshDir) { $ofd.InitialDirectory = $sshDir }
                if ($ofd.ShowDialog([System.Windows.Window]::GetWindow($this))) { $script:SshDlg.KeyInput.Text = $ofd.FileName }
            } catch { Write-AppLog "browse key failed: $($_.Exception.Message)" }
        })
        $d.BtnDlgSave.Add_Click({
            try { Invoke-NewSshSave $script:SshDlg ([System.Windows.Window]::GetWindow($this)) }
            catch {
                Write-AppLog "ssh dialog save error: $($_.Exception.ToString())"
                [void](Show-DialogMessage ([System.Windows.Window]::GetWindow($this)) ('保存失败：' + $_.Exception.Message) 'OK' 'Error')
            }
        })
        $dlg.Add_SourceInitialized({ Set-DarkTitleBar $this })
        $dlg.Add_Loaded({ [void]$script:SshDlg.AliasInput.Focus() })

        Update-NewSshPreview
        $ok = $dlg.ShowDialog()
    } catch {
        Write-AppLog "ssh dialog error: $($_.Exception.ToString())"
        $ok = $false
    } finally {
        $script:SshDlg = $null
    }

    # 取消或关闭窗口：什么都不做
    if ($ok -and $script:NewSshResult) {
        $res = $script:NewSshResult
        $script:NewSshResult = $null
        Complete-NewSshConfig $res
    }
}

function Complete-NewSshConfig($Result) {
    $label = Get-SshConfigLabel $Result.Path
    $script:PendingSelect = @{ Alias = $Result.Alias; Label = $label; OpenTerminal = $Result.OpenTerminal }
    Set-Hint ('已写入 {0}：Host {1}' -f $label, $Result.Alias) 'ok'
    $script:HintResetAt = $null
    Load-Aliases
    if ($Result.OpenTerminal) { Open-SshTerminal $Result.Alias $Result.Path }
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
$ui.BtnNewSshConfig.Add_Click({ Show-NewSshConfigDialog })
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

function Set-DarkTitleBar($Win) {
    try {
        $hwnd = (New-Object System.Windows.Interop.WindowInteropHelper($Win)).Handle
        $on = 1
        # Windows 10 20H1+ / 11：深色标题栏（旧版本使用属性 19）
        if ([CadV1.Native]::DwmSetWindowAttribute($hwnd, 20, [ref] $on, 4) -ne 0) { [void][CadV1.Native]::DwmSetWindowAttribute($hwnd, 19, [ref] $on, 4) }
        # Windows 11：标题栏颜色与窗口背景一致（COLORREF 0x00BBGGRR）
        $caption = 0x000C0B0B
        [void][CadV1.Native]::DwmSetWindowAttribute($hwnd, 35, [ref] $caption, 4)
    } catch { }
}

$window.Add_SourceInitialized({ Set-DarkTitleBar $window })

# 安装程序会写入带版本号的 app-<版本>.ico（避免图标缓存）；取最新的一个，兼容旧版的 app.ico
function Find-AppIcon {
    try {
        $versioned = @(Get-ChildItem -LiteralPath $AppDir -Filter 'app-*.ico' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc -Descending)
        if ($versioned.Count -gt 0) { return $versioned[0].FullName }
    } catch { }
    $legacy = Join-Path $AppDir 'app.ico'
    if (Test-Path -LiteralPath $legacy) { return $legacy }
    return ''
}

$IconFile = Find-AppIcon
try {
    if ($IconFile -and (Test-Path -LiteralPath $IconFile)) { $window.Icon = [System.Windows.Media.Imaging.BitmapFrame]::Create((New-Object System.Uri($IconFile))) }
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
