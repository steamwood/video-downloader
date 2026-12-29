# ============================================================================
# 2. Load Initial Job Payload & Resolve Theme
# ============================================================================
$cfg = Load-LauncherConfig
$initRaw = [PSCustomObject]@{ url = $Url; title = $Title; mode = $Mode; theme = 'system' }

if (-not [string]::IsNullOrWhiteSpace($JobFile) -and (Test-Path -LiteralPath $JobFile)) {
    try { $initRaw = [System.IO.File]::ReadAllText($JobFile, $utf8NoBom) | ConvertFrom-Json } catch {}
}

if ($PreviewMode -and [string]::IsNullOrWhiteSpace([string]$initRaw.url)) {
    $initRaw = [PSCustomObject]@{
        url = 'https://www.bilibili.com/video/BV1xx411c7mD'
        title = '示例视频标题（预览模式）'
        mode = 'window'; site = 'Bilibili'; theme = 'system'; cookieSynced = $true; syncedFile = 'bilibili_cookies.txt'
    }
}

$initJob = Normalize-IncomingJob $initRaw
if ([string]::IsNullOrWhiteSpace($initJob.url)) { exit 0 }

$initIsDark = if ($ThemeOverride -eq 'dark') { $true }
              elseif ($ThemeOverride -eq 'light') { $false }
              elseif ($initJob.theme -eq 'dark') { $true }
              elseif ($initJob.theme -eq 'light') { $false }
              else { Test-WindowsDarkTheme }

$rootWorkDir = Join-Path $env:TEMP ("vd_gui_work_{0}_{1}" -f $PID, [Guid]::NewGuid().ToString('N').Substring(0, 8))
[void](New-Item -ItemType Directory -Path $rootWorkDir -Force)

# ============================================================================
# 3. Google Material Design 3 XAML UI (Dynamic Light/Dark + Integrated Queue Card)
# ============================================================================
$xamlText = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="视频下载器"
        Width="574"
        SizeToContent="Height"
        WindowStyle="None"
        AllowsTransparency="True"
        Background="Transparent"
        ResizeMode="NoResize"
        WindowStartupLocation="CenterScreen"
        SnapsToDevicePixels="True"
        UseLayoutRounding="True"
        TextOptions.TextFormattingMode="Display"
        TextOptions.TextRenderingMode="ClearType"
        FontFamily="Segoe UI, Microsoft YaHei UI, Microsoft YaHei">

  <Window.Resources>
    <SolidColorBrush x:Key="CardBg"            Color="#FFFFFF"/>
    <SolidColorBrush x:Key="CardBorder"        Color="#E0E3E7"/>
    <SolidColorBrush x:Key="SurfaceBg"         Color="#F8F9FA"/>
    <SolidColorBrush x:Key="SurfaceBorder"     Color="#ECEFF1"/>
    <SolidColorBrush x:Key="DividerBg"         Color="#E8EAED"/>
    <SolidColorBrush x:Key="TextPrimary"       Color="#1F1F1F"/>
    <SolidColorBrush x:Key="TextSecondary"     Color="#5F6368"/>
    <SolidColorBrush x:Key="TextMuted"         Color="#70757A"/>
    <SolidColorBrush x:Key="IconBtnHover"      Color="#F1F3F4"/>
    <SolidColorBrush x:Key="IconBtnPress"      Color="#E2E5E9"/>

    <SolidColorBrush x:Key="PrimaryBg"         Color="#1A73E8"/>
    <SolidColorBrush x:Key="PrimaryHover"      Color="#1557B0"/>
    <SolidColorBrush x:Key="PrimaryPress"      Color="#174EA6"/>
    <SolidColorBrush x:Key="PrimaryFg"         Color="#FFFFFF"/>
    <SolidColorBrush x:Key="PrimaryDisabledBg" Color="#D2E3FC"/>
    <SolidColorBrush x:Key="PrimaryDisabledFg" Color="#FFFFFF"/>

    <SolidColorBrush x:Key="TonalBg"           Color="#F1F3F4"/>
    <SolidColorBrush x:Key="TonalHover"        Color="#E4E7EB"/>
    <SolidColorBrush x:Key="TonalFg"           Color="#3C4043"/>

    <SolidColorBrush x:Key="LinkFg"            Color="#1A73E8"/>
    <SolidColorBrush x:Key="LinkHoverBg"       Color="#EEF3FD"/>

    <SolidColorBrush x:Key="ChipBlueBg"        Color="#E8F0FE"/>
    <SolidColorBrush x:Key="ChipBlueFg"        Color="#1A73E8"/>
    <SolidColorBrush x:Key="ChipNeutralBg"     Color="#F1F3F4"/>
    <SolidColorBrush x:Key="ChipNeutralFg"     Color="#444746"/>
    <SolidColorBrush x:Key="ChipOkBg"          Color="#E6F4EA"/>
    <SolidColorBrush x:Key="ChipOkFg"          Color="#137333"/>

    <SolidColorBrush x:Key="TileBg"            Color="#F8F9FA"/>
    <SolidColorBrush x:Key="TileBorder"        Color="#E0E3E7"/>
    <SolidColorBrush x:Key="TileHoverBg"       Color="#F1F5FE"/>
    <SolidColorBrush x:Key="TileHoverBorder"   Color="#A8C7FA"/>
    <SolidColorBrush x:Key="TileActiveBg"      Color="#E8F0FE"/>
    <SolidColorBrush x:Key="TileActiveBorder"  Color="#1A73E8"/>

    <SolidColorBrush x:Key="InputBg"           Color="#FFFFFF"/>
    <SolidColorBrush x:Key="InputBorder"       Color="#DADCE0"/>
    <SolidColorBrush x:Key="InputHoverBorder"  Color="#A8C7FA"/>
    <SolidColorBrush x:Key="InputFocusBorder"  Color="#1A73E8"/>
    <SolidColorBrush x:Key="InputDisabledBg"   Color="#F1F3F4"/>
    <SolidColorBrush x:Key="InputDisabledFg"   Color="#80868B"/>
    <SolidColorBrush x:Key="PopupBg"           Color="#FFFFFF"/>
    <SolidColorBrush x:Key="ItemHoverBg"       Color="#EEF3FD"/>
    <SolidColorBrush x:Key="ItemHoverFg"       Color="#0B57D0"/>
    <SolidColorBrush x:Key="ItemSelectBg"      Color="#E8F0FE"/>
    <SolidColorBrush x:Key="ItemSelectFg"      Color="#1A73E8"/>

    <SolidColorBrush x:Key="CheckBoxBg"        Color="#FFFFFF"/>
    <SolidColorBrush x:Key="CheckBoxBorder"    Color="#9AA0A6"/>

    <SolidColorBrush x:Key="DangerBg"          Color="#FCE8E6"/>
    <SolidColorBrush x:Key="DangerHover"       Color="#FAD2CF"/>
    <SolidColorBrush x:Key="DangerFg"          Color="#C5221F"/>

    <SolidColorBrush x:Key="WarnBannerBg"      Color="#FEF7E0"/>
    <SolidColorBrush x:Key="WarnBannerBorder"  Color="#F9AB00"/>
    <SolidColorBrush x:Key="WarnBannerFg"      Color="#B06000"/>

    <SolidColorBrush x:Key="ProgCardBg"        Color="#F0F4F9"/>
    <SolidColorBrush x:Key="ProgTrackBg"       Color="#D3E3FD"/>
    <SolidColorBrush x:Key="ProgFillBg"        Color="#1A73E8"/>
    <SolidColorBrush x:Key="ScrollThumbBg"     Color="#BDC1C6"/>
    <SolidColorBrush x:Key="ScrollThumbHover"  Color="#9AA0A6"/>

    <!-- Sleek 6px Material Design 3 ScrollBar (zero bright white Windows legacy bar!) -->
    <Style TargetType="ScrollBar">
      <Setter Property="Width" Value="7"/>
      <Setter Property="MinWidth" Value="7"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ScrollBar">
            <Grid Background="Transparent" Margin="2,2,0,2">
              <Track x:Name="PART_Track" IsDirectionReversed="True">
                <Track.Thumb>
                  <Thumb Cursor="Hand">
                    <Thumb.Template>
                      <ControlTemplate TargetType="Thumb">
                        <Border x:Name="thumbBg" Background="{DynamicResource ScrollThumbBg}" CornerRadius="3" Opacity="0.7"/>
                        <ControlTemplate.Triggers>
                          <Trigger Property="IsMouseOver" Value="True">
                            <Setter TargetName="thumbBg" Property="Background" Value="{DynamicResource ScrollThumbHover}"/>
                            <Setter TargetName="thumbBg" Property="Opacity" Value="1.0"/>
                          </Trigger>
                        </ControlTemplate.Triggers>
                      </ControlTemplate>
                    </Thumb.Template>
                  </Thumb>
                </Track.Thumb>
              </Track>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="IconBtn" TargetType="Button">
      <Setter Property="Width" Value="30"/>
      <Setter Property="Height" Value="30"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Foreground" Value="{DynamicResource TextSecondary}"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bg" Background="{TemplateBinding Background}" CornerRadius="15">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bg" Property="Background" Value="{DynamicResource IconBtnHover}"/>
                <Setter Property="Foreground" Value="{DynamicResource TextPrimary}"/>
              </Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Setter TargetName="bg" Property="Background" Value="{DynamicResource IconBtnPress}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="PrimaryPillBtn" TargetType="Button">
      <Setter Property="Height" Value="38"/>
      <Setter Property="Padding" Value="22,0"/>
      <Setter Property="Background" Value="{DynamicResource PrimaryBg}"/>
      <Setter Property="Foreground" Value="{DynamicResource PrimaryFg}"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bg" Background="{TemplateBinding Background}" CornerRadius="19" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bg" Property="Background" Value="{DynamicResource PrimaryHover}"/>
              </Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Setter TargetName="bg" Property="Background" Value="{DynamicResource PrimaryPress}"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter TargetName="bg" Property="Background" Value="{DynamicResource PrimaryDisabledBg}"/>
                <Setter Property="Foreground" Value="{DynamicResource PrimaryDisabledFg}"/>
                <Setter Property="Cursor" Value="Arrow"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="TonalPillBtn" TargetType="Button">
      <Setter Property="Height" Value="36"/>
      <Setter Property="Padding" Value="16,0"/>
      <Setter Property="Background" Value="{DynamicResource TonalBg}"/>
      <Setter Property="Foreground" Value="{DynamicResource TonalFg}"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bg" Background="{TemplateBinding Background}" CornerRadius="18" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bg" Property="Background" Value="{DynamicResource TonalHover}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="DangerPillBtn" TargetType="Button">
      <Setter Property="Height" Value="38"/>
      <Setter Property="Padding" Value="20,0"/>
      <Setter Property="Background" Value="{DynamicResource DangerBg}"/>
      <Setter Property="Foreground" Value="{DynamicResource DangerFg}"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bg" Background="{TemplateBinding Background}" CornerRadius="19" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bg" Property="Background" Value="{DynamicResource DangerHover}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="TextLinkBtn" TargetType="Button">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Foreground" Value="{DynamicResource LinkFg}"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="FontWeight" Value="Medium"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Padding" Value="6,4"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bg" Background="{TemplateBinding Background}" CornerRadius="8" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bg" Property="Background" Value="{DynamicResource LinkHoverBg}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="MiniActionBtn" TargetType="Button">
      <Setter Property="Height" Value="26"/>
      <Setter Property="Padding" Value="10,0"/>
      <Setter Property="Background" Value="{DynamicResource TonalBg}"/>
      <Setter Property="Foreground" Value="{DynamicResource TonalFg}"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bg" Background="{TemplateBinding Background}" CornerRadius="13" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bg" Property="Background" Value="{DynamicResource TonalHover}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="MiniDangerBtn" TargetType="Button">
      <Setter Property="Height" Value="26"/>
      <Setter Property="Padding" Value="10,0"/>
      <Setter Property="Background" Value="{DynamicResource DangerBg}"/>
      <Setter Property="Foreground" Value="{DynamicResource DangerFg}"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bg" Background="{TemplateBinding Background}" CornerRadius="13" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bg" Property="Background" Value="{DynamicResource DangerHover}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="ModeTile" TargetType="RadioButton">
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Margin" Value="0,0,7,0"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RadioButton">
            <Border x:Name="card" Background="{DynamicResource TileBg}" BorderBrush="{DynamicResource TileBorder}" BorderThickness="1.2" CornerRadius="12" Padding="8,9">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="card" Property="Background" Value="{DynamicResource TileHoverBg}"/>
                <Setter TargetName="card" Property="BorderBrush" Value="{DynamicResource TileHoverBorder}"/>
              </Trigger>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="card" Property="Background" Value="{DynamicResource TileActiveBg}"/>
                <Setter TargetName="card" Property="BorderBrush" Value="{DynamicResource TileActiveBorder}"/>
                <Setter TargetName="card" Property="BorderThickness" Value="1.5"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter TargetName="card" Property="Opacity" Value="0.55"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style TargetType="ComboBoxItem">
      <Setter Property="Padding" Value="10,7"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="Foreground" Value="{DynamicResource TextPrimary}"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ComboBoxItem">
            <Border x:Name="itemBg" Background="{TemplateBinding Background}" CornerRadius="6" Margin="3,1" Padding="{TemplateBinding Padding}">
              <ContentPresenter VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsHighlighted" Value="True">
                <Setter TargetName="itemBg" Property="Background" Value="{DynamicResource ItemHoverBg}"/>
                <Setter Property="Foreground" Value="{DynamicResource ItemHoverFg}"/>
              </Trigger>
              <Trigger Property="IsSelected" Value="True">
                <Setter TargetName="itemBg" Property="Background" Value="{DynamicResource ItemSelectBg}"/>
                <Setter Property="Foreground" Value="{DynamicResource ItemSelectFg}"/>
                <Setter Property="FontWeight" Value="SemiBold"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style TargetType="ComboBox">
      <Setter Property="Height" Value="34"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="Foreground" Value="{DynamicResource TextPrimary}"/>
      <Setter Property="Background" Value="{DynamicResource InputBg}"/>
      <Setter Property="BorderBrush" Value="{DynamicResource InputBorder}"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ComboBox">
            <Grid>
              <ToggleButton x:Name="ToggleButton" Focusable="False" ClickMode="Press"
                            IsChecked="{Binding IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}">
                <ToggleButton.Template>
                  <ControlTemplate TargetType="ToggleButton">
                    <Border x:Name="cbBorder" Background="{DynamicResource InputBg}" BorderBrush="{DynamicResource InputBorder}" BorderThickness="1" CornerRadius="9">
                      <Grid>
                        <Grid.ColumnDefinitions>
                          <ColumnDefinition Width="*"/>
                          <ColumnDefinition Width="26"/>
                        </Grid.ColumnDefinitions>
                        <Path Grid.Column="1" Width="9" Height="6" Data="M 1,1 L 4.5,4.5 L 8,1"
                              Stroke="{DynamicResource TextSecondary}" StrokeThickness="1.4"
                              StrokeStartLineCap="Round" StrokeEndLineCap="Round"
                              HorizontalAlignment="Center" VerticalAlignment="Center"/>
                      </Grid>
                    </Border>
                    <ControlTemplate.Triggers>
                      <Trigger Property="IsMouseOver" Value="True">
                        <Setter TargetName="cbBorder" Property="BorderBrush" Value="{DynamicResource InputHoverBorder}"/>
                      </Trigger>
                      <Trigger Property="IsChecked" Value="True">
                        <Setter TargetName="cbBorder" Property="BorderBrush" Value="{DynamicResource InputFocusBorder}"/>
                        <Setter TargetName="cbBorder" Property="BorderThickness" Value="1.4"/>
                      </Trigger>
                      <Trigger Property="IsEnabled" Value="False">
                        <Setter TargetName="cbBorder" Property="Background" Value="{DynamicResource InputDisabledBg}"/>
                      </Trigger>
                    </ControlTemplate.Triggers>
                  </ControlTemplate>
                </ToggleButton.Template>
              </ToggleButton>
              <ContentPresenter x:Name="ContentSite" IsHitTestVisible="False"
                                Content="{TemplateBinding SelectionBoxItem}"
                                ContentTemplate="{TemplateBinding SelectionBoxItemTemplate}"
                                Margin="10,0,26,0" VerticalAlignment="Center" HorizontalAlignment="Left"/>
              <Popup x:Name="Popup" Placement="Bottom" IsOpen="{TemplateBinding IsDropDownOpen}"
                     AllowsTransparency="True" Focusable="False" PopupAnimation="Slide">
                <Border Margin="0,4,0,6" MinWidth="{TemplateBinding ActualWidth}" MaxHeight="230"
                        Background="{DynamicResource PopupBg}" BorderBrush="{DynamicResource InputBorder}" BorderThickness="1" CornerRadius="10" Padding="2,4">
                  <Border.Effect>
                    <DropShadowEffect BlurRadius="14" ShadowDepth="3" Opacity="0.22" Color="#000000"/>
                  </Border.Effect>
                  <ScrollViewer VerticalScrollBarVisibility="Auto">
                    <StackPanel IsItemsHost="True"/>
                  </ScrollViewer>
                </Border>
              </Popup>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style TargetType="TextBox">
      <Setter Property="Height" Value="34"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="Foreground" Value="{DynamicResource TextPrimary}"/>
      <Setter Property="Background" Value="{DynamicResource InputBg}"/>
      <Setter Property="BorderBrush" Value="{DynamicResource InputBorder}"/>
      <Setter Property="CaretBrush" Value="{DynamicResource TextPrimary}"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="VerticalContentAlignment" Value="Center"/>
      <Setter Property="Padding" Value="10,0"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="TextBox">
            <Border x:Name="tbBorder" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                    BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="9">
              <ScrollViewer x:Name="PART_ContentHost" Margin="{TemplateBinding Padding}" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsFocused" Value="True">
                <Setter TargetName="tbBorder" Property="BorderBrush" Value="{DynamicResource InputFocusBorder}"/>
                <Setter TargetName="tbBorder" Property="BorderThickness" Value="1.4"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter TargetName="tbBorder" Property="Background" Value="{DynamicResource InputDisabledBg}"/>
                <Setter Property="Foreground" Value="{DynamicResource InputDisabledFg}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style TargetType="CheckBox">
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="Foreground" Value="{DynamicResource TextPrimary}"/>
      <Setter Property="VerticalContentAlignment" Value="Center"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="CheckBox">
            <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
              <Border x:Name="chkBox" Width="17" Height="17" CornerRadius="4.5"
                      Background="{DynamicResource CheckBoxBg}" BorderBrush="{DynamicResource CheckBoxBorder}" BorderThickness="1.5" Margin="0,0,7,0">
                <Path x:Name="chkMark" Width="10" Height="8" Data="M 1,4 L 3.8,6.8 L 9,1.2"
                      Stroke="{DynamicResource PrimaryFg}" StrokeThickness="1.8"
                      StrokeStartLineCap="Round" StrokeEndLineCap="Round"
                      HorizontalAlignment="Center" VerticalAlignment="Center" Visibility="Collapsed"/>
              </Border>
              <ContentPresenter VerticalAlignment="Center"/>
            </StackPanel>
            <ControlTemplate.Triggers>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="chkBox" Property="Background" Value="{DynamicResource PrimaryBg}"/>
                <Setter TargetName="chkBox" Property="BorderBrush" Value="{DynamicResource PrimaryBg}"/>
                <Setter TargetName="chkMark" Property="Visibility" Value="Visible"/>
              </Trigger>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="chkBox" Property="BorderBrush" Value="{DynamicResource PrimaryBg}"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter TargetName="chkBox" Property="Opacity" Value="0.4"/>
                <Setter Property="Foreground" Value="{DynamicResource TextMuted}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>

  <!-- Outer Elevated Material 3 Card -->
  <Border x:Name="OuterCard" Margin="16" Background="{DynamicResource CardBg}" CornerRadius="20" BorderBrush="{DynamicResource CardBorder}" BorderThickness="1">
    <Border.Effect>
      <DropShadowEffect x:Name="CardShadow" BlurRadius="24" ShadowDepth="5" Direction="270" Opacity="0.18" Color="#000000"/>
    </Border.Effect>

    <StackPanel>
      <!-- 1. Draggable Top App Bar -->
      <Grid x:Name="TopBar" Background="Transparent" Margin="18,14,12,8">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>

        <StackPanel Grid.Column="0" Orientation="Horizontal" VerticalAlignment="Center">
          <Image x:Name="AppIconImg" Width="20" Height="20" Margin="0,0,8,0" RenderOptions.BitmapScalingMode="HighQuality"/>
          <TextBlock Text="视频下载器" FontSize="14" FontWeight="SemiBold" Foreground="{DynamicResource TextPrimary}" VerticalAlignment="Center"/>
          <TextBlock x:Name="VerBadge" Text="v1.6.3" FontSize="12" Foreground="{DynamicResource TextMuted}" Margin="8,1,0,0" VerticalAlignment="Center"/>
        </StackPanel>

        <StackPanel Grid.Column="1" Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0,0,8,0">
          <Border x:Name="SiteChip" Background="Transparent" Padding="0">
            <TextBlock x:Name="SiteChipText" Text="Bilibili" FontSize="12" Foreground="{DynamicResource TextSecondary}" VerticalAlignment="Center"/>
          </Border>
          <Border x:Name="CookieChip" Background="Transparent" Padding="0" Margin="6,0,0,0" Visibility="Collapsed">
            <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
              <TextBlock Text="·" FontSize="12" Foreground="{DynamicResource TextMuted}" Margin="0,0,6,0" VerticalAlignment="Center"/>
              <TextBlock x:Name="CookieChipText" Text="" FontSize="12" Foreground="{DynamicResource TextSecondary}" VerticalAlignment="Center"/>
            </StackPanel>
          </Border>
        </StackPanel>

        <StackPanel Grid.Column="2" Orientation="Horizontal" VerticalAlignment="Center">
          <Button x:Name="ThemeBtn" Style="{StaticResource IconBtn}" ToolTip="切换深浅色">
            <Path x:Name="ThemeIconPath" Width="14" Height="14" Stretch="Uniform"
                  Stroke="{Binding Foreground, RelativeSource={RelativeSource AncestorType=Button}}"
                  StrokeThickness="1.5" StrokeStartLineCap="Round" StrokeEndLineCap="Round" Fill="Transparent"/>
          </Button>
          <Button x:Name="MinBtn" Style="{StaticResource IconBtn}" ToolTip="最小化">
            <Path Width="11" Height="11" Data="M 1,6 L 10,6"
                  Stroke="{Binding Foreground, RelativeSource={RelativeSource AncestorType=Button}}"
                  StrokeThickness="1.5" StrokeStartLineCap="Round" StrokeEndLineCap="Round"/>
          </Button>
          <Button x:Name="CloseBtn" Style="{StaticResource IconBtn}" ToolTip="关闭">
            <Path Width="11" Height="11" Data="M 2,2 L 9,9 M 9,2 L 2,9"
                  Stroke="{Binding Foreground, RelativeSource={RelativeSource AncestorType=Button}}"
                  StrokeThickness="1.5" StrokeStartLineCap="Round" StrokeEndLineCap="Round"/>
          </Button>
        </StackPanel>
      </Grid>

      <!-- 2. Draft Video Config Panel (shown for single video or while adding another video into running queue) -->
      <StackPanel x:Name="DraftPanel">
        <Border Background="{DynamicResource SurfaceBg}" BorderBrush="{DynamicResource SurfaceBorder}" BorderThickness="1" CornerRadius="14" Margin="18,2,18,11" Padding="14,12">
          <StackPanel>
            <Grid>
              <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="Auto"/>
              </Grid.ColumnDefinitions>
              <TextBlock x:Name="VideoTitleText" Grid.Column="0"
                         Text="读取中..."
                         FontSize="14" FontWeight="SemiBold" Foreground="{DynamicResource TextPrimary}"
                         TextWrapping="Wrap" MaxHeight="44" TextTrimming="CharacterEllipsis"/>
              <Border x:Name="NewJobTag" Grid.Column="1" Visibility="Collapsed" Background="Transparent"
                      Padding="0" Margin="8,2,0,0" VerticalAlignment="Top">
                <TextBlock Text="待加入" FontSize="12" Foreground="{DynamicResource TextSecondary}"/>
              </Border>
            </Grid>
            <TextBlock x:Name="VideoMetaText"
                       Text="解析中，可直接点开始"
                       FontSize="12" Foreground="{DynamicResource TextSecondary}" Margin="0,5,0,0" TextTrimming="CharacterEllipsis"/>
            <StackPanel Orientation="Horizontal" Margin="0,5,0,0">
              <TextBlock Text="保存到：" FontSize="12" Foreground="{DynamicResource TextMuted}"/>
              <TextBlock x:Name="DestDirText" Text="" FontSize="12" Foreground="{DynamicResource TextSecondary}" TextTrimming="CharacterEllipsis" MaxWidth="420"/>
            </StackPanel>
            <ProgressBar x:Name="ProbeBar" IsIndeterminate="True" Height="3" Margin="0,9,0,0"
                         Foreground="{DynamicResource ProgFillBg}" Background="{DynamicResource ProgTrackBg}" BorderThickness="0"/>
          </StackPanel>
        </Border>

        <!-- Mode Segmented Tiles -->
        <UniformGrid x:Name="ModeGrid" Columns="4" Margin="18,0,11,9">
          <RadioButton x:Name="ModeBestMp4" GroupName="DlMode" Style="{StaticResource ModeTile}" IsChecked="True">
            <StackPanel HorizontalAlignment="Center">
              <TextBlock Text="最高画质" FontSize="13" FontWeight="SemiBold" Foreground="{DynamicResource TextPrimary}" HorizontalAlignment="Center"/>
              <TextBlock Text="MP4" FontSize="12" Foreground="{DynamicResource TextSecondary}" HorizontalAlignment="Center" Margin="0,2,0,0"/>
            </StackPanel>
          </RadioButton>
          <RadioButton x:Name="Mode1080" GroupName="DlMode" Style="{StaticResource ModeTile}">
            <StackPanel HorizontalAlignment="Center">
              <TextBlock Text="最高 1080P" FontSize="13" FontWeight="SemiBold" Foreground="{DynamicResource TextPrimary}" HorizontalAlignment="Center"/>
              <TextBlock Text="省空间" FontSize="12" Foreground="{DynamicResource TextSecondary}" HorizontalAlignment="Center" Margin="0,2,0,0"/>
            </StackPanel>
          </RadioButton>
          <RadioButton x:Name="ModeVideoOnly" GroupName="DlMode" Style="{StaticResource ModeTile}">
            <StackPanel HorizontalAlignment="Center">
              <TextBlock Text="只要画面" FontSize="13" FontWeight="SemiBold" Foreground="{DynamicResource TextPrimary}" HorizontalAlignment="Center"/>
              <TextBlock Text="无声" FontSize="12" Foreground="{DynamicResource TextSecondary}" HorizontalAlignment="Center" Margin="0,2,0,0"/>
            </StackPanel>
          </RadioButton>
          <RadioButton x:Name="ModeAudioMp3" GroupName="DlMode" Style="{StaticResource ModeTile}">
            <StackPanel HorizontalAlignment="Center">
              <TextBlock Text="只要声音" FontSize="13" FontWeight="SemiBold" Foreground="{DynamicResource TextPrimary}" HorizontalAlignment="Center"/>
              <TextBlock Text="MP3" FontSize="12" Foreground="{DynamicResource TextSecondary}" HorizontalAlignment="Center" Margin="0,2,0,0"/>
            </StackPanel>
          </RadioButton>
        </UniformGrid>

        <!-- Expandable Advanced Drawer Toggle -->
        <Grid x:Name="AdvToggleRow" Margin="14,0,18,8">
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="*"/>
          </Grid.ColumnDefinitions>
          <Button x:Name="AdvToggleBtn" Grid.Column="0" Style="{StaticResource TextLinkBtn}"
                  Content="更多选项（画质 / 选集 / 字幕）" HorizontalAlignment="Left"/>
          <Border x:Name="MultiPChip" Grid.Column="1" Background="Transparent" Padding="4,2"
                  HorizontalAlignment="Right" VerticalAlignment="Center" Visibility="Collapsed" Cursor="Hand" ToolTip="展开选集">
            <TextBlock x:Name="MultiPChipText" Text="多P" FontSize="12" Foreground="{DynamicResource TextSecondary}"/>
          </Border>
        </Grid>

        <!-- Collapsible Advanced Drawer -->
        <Border x:Name="AdvDrawer" Visibility="Collapsed" Background="{DynamicResource SurfaceBg}" BorderBrush="{DynamicResource SurfaceBorder}" BorderThickness="1"
                CornerRadius="14" Margin="18,0,18,11" Padding="14,12">
          <StackPanel>
            <Grid>
              <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="10"/>
                <ColumnDefinition Width="*"/>
              </Grid.ColumnDefinitions>
              <StackPanel Grid.Column="0">
                <TextBlock Text="画面" FontSize="12" FontWeight="SemiBold" Foreground="{DynamicResource TextSecondary}" Margin="0,0,0,5"/>
                <ComboBox x:Name="VideoCombo"/>
              </StackPanel>
              <StackPanel Grid.Column="2">
                <TextBlock Text="声音" FontSize="12" FontWeight="SemiBold" Foreground="{DynamicResource TextSecondary}" Margin="0,0,0,5"/>
                <ComboBox x:Name="AudioCombo"/>
              </StackPanel>
            </Grid>

            <Border x:Name="TrackWarnBanner" Visibility="Collapsed" Background="{DynamicResource WarnBannerBg}"
                    BorderBrush="{DynamicResource WarnBannerBorder}" BorderThickness="1" CornerRadius="9" Padding="10,7" Margin="0,9,0,0">
              <TextBlock x:Name="TrackWarnText" Text="画面和声音至少选一个。"
                         FontSize="12" FontWeight="Medium" Foreground="{DynamicResource WarnBannerFg}" TextWrapping="Wrap"/>
            </Border>

            <StackPanel x:Name="MultiPPanel" Visibility="Collapsed" Margin="0,10,0,0">
              <Border Height="1" Background="{DynamicResource DividerBg}" Margin="0,0,0,10"/>
              <Grid>
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width="175"/>
                  <ColumnDefinition Width="10"/>
                  <ColumnDefinition Width="*"/>
                </Grid.ColumnDefinitions>
                <StackPanel Grid.Column="0">
                  <TextBlock x:Name="MultiPLabel" Text="选集" FontSize="12" FontWeight="SemiBold" Foreground="{DynamicResource TextSecondary}" Margin="0,0,0,5"/>
                  <ComboBox x:Name="MultiPModeCombo">
                    <ComboBoxItem Content="只下当前集" IsSelected="True"/>
                    <ComboBoxItem Content="全部下载"/>
                    <ComboBoxItem Content="自选集数"/>
                  </ComboBox>
                </StackPanel>
                <StackPanel Grid.Column="2">
                  <TextBlock Text="集数（如 1-5,8）" FontSize="12" FontWeight="SemiBold" Foreground="{DynamicResource TextSecondary}" Margin="0,0,0,5"/>
                  <TextBox x:Name="MultiPRangeBox" IsEnabled="False" Text="1"/>
                </StackPanel>
              </Grid>
            </StackPanel>

            <Border Height="1" Background="{DynamicResource DividerBg}" Margin="0,11,0,10"/>
            <StackPanel>
              <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                <CheckBox x:Name="SubEnableCheck" Content="加字幕"/>
                <TextBlock x:Name="SubStatusHint" Text="解析中..." FontSize="12" Foreground="{DynamicResource TextMuted}" VerticalAlignment="Center" Margin="6,0,0,0"/>
              </StackPanel>

              <StackPanel x:Name="SubOptionsPanel" Visibility="Collapsed" Margin="0,9,0,0">
                <Grid>
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="10"/>
                    <ColumnDefinition Width="*"/>
                  </Grid.ColumnDefinitions>
                  <StackPanel Grid.Column="0">
                    <TextBlock Text="主字幕" FontSize="12" Foreground="{DynamicResource TextSecondary}" Margin="0,0,0,4"/>
                    <ComboBox x:Name="SubPriCombo"/>
                  </StackPanel>
                  <StackPanel Grid.Column="2">
                    <TextBlock Text="副字幕" FontSize="12" Foreground="{DynamicResource TextSecondary}" Margin="0,0,0,4"/>
                    <ComboBox x:Name="SubSecCombo"/>
                  </StackPanel>
                </Grid>

                <Grid Margin="0,9,0,0">
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                  </Grid.ColumnDefinitions>
                  <ComboBox x:Name="SubMethodCombo" Grid.Column="0" Margin="0,0,10,0">
                    <ComboBoxItem Content="压进画面 MP4" IsSelected="True"/>
                    <ComboBoxItem Content="封装进 MKV（可开关）"/>
                  </ComboBox>
                  <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
                    <CheckBox x:Name="SubDelRawCheck" Content="删原片" IsChecked="True" Margin="0,0,10,0"/>
                    <CheckBox x:Name="SubKeepAssCheck" Content="留 .ass"/>
                  </StackPanel>
                </Grid>
              </StackPanel>
            </StackPanel>
          </StackPanel>
        </Border>
      </StackPanel>

      <!-- 3. Single-Task Live Progress Card (shown when exactly 1 task is active & no pending draft) -->
      <Border x:Name="ProgressCard" Visibility="Collapsed" Background="{DynamicResource ProgCardBg}" CornerRadius="14" Margin="18,0,18,12" Padding="14,12">
        <StackPanel>
          <Grid>
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width="*"/>
              <ColumnDefinition Width="Auto"/>
            </Grid.ColumnDefinitions>
            <TextBlock x:Name="ProgStageText" Grid.Column="0" Text="准备中..." FontSize="13" FontWeight="SemiBold" Foreground="{DynamicResource TextPrimary}" TextTrimming="CharacterEllipsis"/>
            <TextBlock x:Name="ProgPctText" Grid.Column="1" Text="0.0%" FontSize="13" FontWeight="Bold" Foreground="{DynamicResource LinkFg}" Margin="8,0,0,0"/>
          </Grid>

          <Grid x:Name="ProgTrack" Height="7" Margin="0,9,0,8">
            <Border Background="{DynamicResource ProgTrackBg}" CornerRadius="3.5"/>
            <Border x:Name="ProgFill" Background="{DynamicResource ProgFillBg}" CornerRadius="3.5" HorizontalAlignment="Left" Width="0"/>
          </Grid>

          <TextBlock x:Name="ProgDetailText" Text="连接中..." FontSize="12" Foreground="{DynamicResource TextSecondary}" TextTrimming="CharacterEllipsis"/>
        </StackPanel>
      </Border>

      <!-- 4. Independent Download & Processing Queue Card (auto-shown when multi-tasking or adding while active!) -->
      <Border x:Name="QueueCard" Visibility="Collapsed" Background="{DynamicResource ProgCardBg}" BorderBrush="{DynamicResource SurfaceBorder}" BorderThickness="1"
              CornerRadius="14" Margin="18,0,18,12" Padding="13,11">
        <StackPanel>
          <Grid Margin="0,0,0,8">
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width="Auto"/>
              <ColumnDefinition Width="*"/>
              <ColumnDefinition Width="Auto"/>
            </Grid.ColumnDefinitions>
            <TextBlock Grid.Column="0" Text="下载队列" FontSize="13" FontWeight="SemiBold" Foreground="{DynamicResource TextPrimary}" VerticalAlignment="Center"/>
            <TextBlock x:Name="QueueSummaryText" Grid.Column="1" Text="处理中 1" FontSize="12" Foreground="{DynamicResource TextSecondary}" Margin="8,0,0,0" VerticalAlignment="Center"/>
            <Button x:Name="ClearDoneQueueBtn" Grid.Column="2" Style="{StaticResource TextLinkBtn}" Content="清空已完成" FontSize="12" Padding="6,2" Visibility="Collapsed"/>
          </Grid>

          <ScrollViewer x:Name="QueueScrollViewer" MaxHeight="185" VerticalScrollBarVisibility="Auto">
            <StackPanel x:Name="QueueItemsHost"/>
          </ScrollViewer>
        </StackPanel>
      </Border>

      <!-- 5. Completion / Result Banner -->
      <Border x:Name="ResultCard" Visibility="Collapsed" Background="{DynamicResource SurfaceBg}" BorderBrush="{DynamicResource SurfaceBorder}" BorderThickness="1" CornerRadius="14" Margin="18,0,18,12" Padding="14,12">
        <StackPanel>
          <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
            <Border x:Name="ResultIconBg" Width="20" Height="20" CornerRadius="10" Background="{DynamicResource TonalBg}" Margin="0,0,9,0">
              <Path x:Name="ResultIconPath" Width="10" Height="10" Stretch="Uniform" Data="M 1,5 L 4,8 L 9,2"
                    Stroke="{DynamicResource TextPrimary}" StrokeThickness="1.8"
                    StrokeStartLineCap="Round" StrokeEndLineCap="Round"
                    HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <TextBlock x:Name="ResultTitleText" Text="下载完成" FontSize="14" FontWeight="SemiBold" Foreground="{DynamicResource TextPrimary}" VerticalAlignment="Center"/>
          </StackPanel>
          <TextBlock x:Name="ResultDetailText" Text="" FontSize="12" Foreground="{DynamicResource TextSecondary}" Margin="29,5,0,0" TextWrapping="Wrap"/>
          <StackPanel x:Name="AutoCloseRow" Orientation="Horizontal" Margin="29,7,0,0" Visibility="Collapsed">
            <TextBlock x:Name="CountdownText" Text="3 秒后自动关闭" FontSize="12" Foreground="{DynamicResource TextSecondary}" VerticalAlignment="Center"/>
            <Button x:Name="StayOpenBtn" Style="{StaticResource TextLinkBtn}" Content="不关闭" Margin="8,0,0,0" Padding="6,2"/>
          </StackPanel>
        </StackPanel>
      </Border>

      <!-- 6. Footer Action Bar -->
      <Grid Margin="18,2,18,16">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>

        <CheckBox x:Name="AutoCloseCheck" Grid.Column="0" Content="下完自动关闭" IsChecked="True" VerticalAlignment="Center"/>

        <StackPanel x:Name="IdleActions" Grid.Column="1" Orientation="Horizontal">
          <Button x:Name="CancelIdleBtn" Style="{StaticResource TonalPillBtn}" Content="取消" Margin="0,0,8,0"/>
          <Button x:Name="StartBtn" Style="{StaticResource PrimaryPillBtn}" Content="开始下载"/>
        </StackPanel>

        <StackPanel x:Name="RunActions" Grid.Column="1" Orientation="Horizontal" Visibility="Collapsed">
          <Button x:Name="StopBtn" Style="{StaticResource DangerPillBtn}" Content="停止"/>
        </StackPanel>

        <StackPanel x:Name="DoneActions" Grid.Column="1" Orientation="Horizontal" Visibility="Collapsed">
          <Button x:Name="RetryBtn" Style="{StaticResource TonalPillBtn}" Content="重试" Margin="0,0,8,0" Visibility="Collapsed"/>
          <Button x:Name="OpenFolderBtn" Style="{StaticResource TonalPillBtn}" Content="打开文件夹" Margin="0,0,8,0"/>
          <Button x:Name="FinishCloseBtn" Style="{StaticResource PrimaryPillBtn}" Content="关闭"/>
        </StackPanel>
      </Grid>
    </StackPanel>
  </Border>
</Window>
'@

$reader = [System.Xml.XmlNodeReader]::new([xml]$xamlText)
$window = [System.Windows.Markup.XamlReader]::Load($reader)

$script:App = @{
    Win             = $window
    Hwnd            = 0L
    Cfg             = $cfg
    RootWorkDir     = $rootWorkDir
    JobFile         = $JobFile
    IsDark          = $initIsDark
    UserLockedTheme = (-not [string]::IsNullOrWhiteSpace($ThemeOverride))
    ThemeSource     = if ($initJob.theme -in @('dark','light')) { $initJob.theme } else { 'system' }
    LastOsThemeTick = [DateTime]::UtcNow
    SyncingUi       = $false
    AdvExpanded     = $false

    # Draft (currently displayed in top config form) — pre-seeded with $initJob so SourceInitialized never writes an empty key!
    DraftJob        = $initJob
    DraftWorkDir    = ''
    HasPendingDraft = $true  # also reserve quick jobs until ContentRendered enqueues them
    AutoClosing     = $false
    Parsed          = $null
    SubTracks       = @()
    SubHintBase     = '解析中...'
    MultiPCount     = 1
    ProbeProc       = $null
    ProbeOut        = ''
    ProbeErr        = ''
    FlatProc        = $null
    FlatOut         = ''
    FlatErr         = ''

    # Independent Task Queue & Active Runner
    Tasks           = [System.Collections.Generic.List[object]]::new()
    ActiveTask      = $null
    ActiveProc      = $null
    TaskSeq         = 0
    LastSavedFile   = ''
    LastSavedDir    = ''
    LastResultOk    = $true
    CountdownSec    = 3
    PollTimer       = $null
    CloseTimer      = $null
    QueueUiDirty    = $false
    LastQueueRedraw = [DateTime]::MinValue
    QueueRowMap     = @{}
    CachedEncoder   = $null
}

$ctrlNames = @(
    'OuterCard','CardShadow','TopBar','AppIconImg','VerBadge','SiteChip','SiteChipText','CookieChip','CookieChipText','ThemeBtn','ThemeIconPath','MinBtn','CloseBtn',
    'DraftPanel','VideoTitleText','NewJobTag','VideoMetaText','DestDirText','ProbeBar',
    'ModeGrid','ModeBestMp4','Mode1080','ModeVideoOnly','ModeAudioMp3',
    'AdvToggleRow','AdvToggleBtn','MultiPChip','MultiPChipText','AdvDrawer',
    'VideoCombo','AudioCombo','TrackWarnBanner','TrackWarnText','MultiPPanel','MultiPLabel','MultiPModeCombo','MultiPRangeBox',
    'SubEnableCheck','SubStatusHint','SubOptionsPanel','SubPriCombo','SubSecCombo','SubMethodCombo','SubDelRawCheck','SubKeepAssCheck',
    'ProgressCard','ProgStageText','ProgPctText','ProgTrack','ProgFill','ProgDetailText',
    'QueueCard','QueueSummaryText','ClearDoneQueueBtn','QueueScrollViewer','QueueItemsHost',
    'ResultCard','ResultIconBg','ResultIconPath','ResultTitleText','ResultDetailText','AutoCloseRow','CountdownText','StayOpenBtn',
    'AutoCloseCheck','IdleActions','CancelIdleBtn','StartBtn','RunActions','StopBtn','DoneActions','RetryBtn','OpenFolderBtn','FinishCloseBtn'
)
foreach ($cn in $ctrlNames) { $script:App[$cn] = $window.FindName($cn) }

