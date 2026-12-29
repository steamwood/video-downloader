# ============================================================================
# 4. Single-Instance State Sync & Theme Engine
# ============================================================================
$script:ProcessStartUtcTicks = try { (Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks } catch { 0L }

function Invoke-WithInstanceMutex([scriptblock]$action) {
    $mutex = [System.Threading.Mutex]::new($false, 'Local\SteamwoodVideoDownloaderSingleInstance')
    $locked = $false
    try {
        try { $locked = $mutex.WaitOne(2500) } catch [System.Threading.AbandonedMutexException] { $locked = $true }
        if (-not $locked) { return }
        & $action
    } finally {
        if ($locked) { try { $mutex.ReleaseMutex() } catch {} }
        $mutex.Dispose()
    }
}

function Update-InstanceRegistryFile {
    if (-not [string]::IsNullOrWhiteSpace($ScreenshotOut)) { return }
    Invoke-WithInstanceMutex {
        $tmpI = $null
        try {
            $known = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
            if ($script:App.HasPendingDraft -and $script:App.DraftJob -and $script:App.DraftJob.canonicalKey) {
                [void]$known.Add($script:App.DraftJob.canonicalKey)
            }
            $isBusy = $false
            foreach ($t in $script:App.Tasks) {
                if ($t.Status -in @('waiting','downloading','sub_pri','sub_sec','sub_src','sub_trans','burning')) {
                    $isBusy = $true
                    if ($t.CanonicalKey) { [void]$known.Add($t.CanonicalKey) }
                }
            }
            # When all tasks finished (idle/countdown), clear canonicalKey so re-clicking the same video cancels countdown & reloads!
            $primaryKey = if ($script:App.HasPendingDraft -and $script:App.DraftJob) {
                $script:App.DraftJob.canonicalKey
            } elseif ($isBusy -and $script:App.ActiveTask) {
                $script:App.ActiveTask.CanonicalKey
            } else { '' }
            $instObj = @{
                pid             = $PID
                processStartUtc = $script:ProcessStartUtcTicks
                baseDir         = $BaseDir
                hwnd            = $script:App.Hwnd
                url             = if ($script:App.HasPendingDraft -and $script:App.DraftJob) { $script:App.DraftJob.url } elseif ($isBusy -and $script:App.ActiveTask) { $script:App.ActiveTask.Url } else { '' }
                canonicalKey    = $primaryKey
                knownKeys       = @($known)
                isBusy          = $isBusy
                updatedAt       = (Get-Date).ToString('o')
            }
            $tmpI = "$InstanceFile.$PID.tmp"
            [System.IO.File]::WriteAllText($tmpI, ($instObj | ConvertTo-Json -Compress), $utf8NoBom)
            if (Test-Path -LiteralPath $InstanceFile) {
                [IO.File]::Replace($tmpI, $InstanceFile, [NullString]::Value)
            } else {
                [IO.File]::Move($tmpI, $InstanceFile)
            }
        } catch {} finally {
            if ($tmpI) { Remove-Item -LiteralPath $tmpI -Force -ErrorAction SilentlyContinue }
        }
    }
}

function Apply-AppTheme([bool]$dark) {
    $script:App.IsDark = $dark
    $bc = [System.Windows.Media.BrushConverter]::new()
    $palette = if ($dark) {
        @{
            CardBg            = '#1E1F20'; CardBorder        = '#3C4043'
            SurfaceBg         = '#28292A'; SurfaceBorder     = '#35373A'
            DividerBg         = '#3C4043'
            TextPrimary       = '#E3E3E3'; TextSecondary     = '#C4C7C5'; TextMuted = '#9AA0A6'
            IconBtnHover      = '#303134'; IconBtnPress      = '#3C4043'
            PrimaryBg         = '#8AB4F8'; PrimaryHover      = '#AECBFA'; PrimaryPress = '#669DF6'
            PrimaryFg         = '#062E6F'; PrimaryDisabledBg = '#3C4043'; PrimaryDisabledFg = '#80868B'
            TonalBg           = '#303134'; TonalHover        = '#3C4043'; TonalFg = '#E3E3E3'
            LinkFg            = '#8AB4F8'; LinkHoverBg       = '#23354D'
            ChipBlueBg        = '#1F3A5F'; ChipBlueFg        = '#A8C7FA'
            ChipNeutralBg     = '#303134'; ChipNeutralFg     = '#C4C7C5'
            ChipOkBg          = '#1A3525'; ChipOkFg          = '#81C995'
            TileBg            = '#28292A'; TileBorder        = '#3C4043'
            TileHoverBg       = '#2A3444'; TileHoverBorder   = '#669DF6'
            TileActiveBg      = '#1E3557'; TileActiveBorder  = '#8AB4F8'
            InputBg           = '#1E1F20'; InputBorder       = '#494C50'
            InputHoverBorder  = '#8AB4F8'; InputFocusBorder  = '#8AB4F8'
            InputDisabledBg   = '#242527'; InputDisabledFg   = '#75797E'
            PopupBg           = '#28292A'
            ItemHoverBg       = '#2A3950'; ItemHoverFg       = '#D2E3FC'
            ItemSelectBg      = '#1F3A5F'; ItemSelectFg      = '#A8C7FA'
            CheckBoxBg        = '#1E1F20'; CheckBoxBorder    = '#8E918F'
            DangerBg          = '#3E1F1E'; DangerHover       = '#542928'; DangerFg = '#F28B82'
            WarnBannerBg      = '#3A2E14'; WarnBannerBorder  = '#8A6719'; WarnBannerFg = '#FDD663'
            ProgCardBg        = '#252A33'; ProgTrackBg       = '#344156'; ProgFillBg = '#8AB4F8'
            ScrollThumbBg     = '#5F6368'; ScrollThumbHover  = '#80868B'
        }
    } else {
        @{
            CardBg            = '#FFFFFF'; CardBorder        = '#E0E3E7'
            SurfaceBg         = '#F8F9FA'; SurfaceBorder     = '#ECEFF1'
            DividerBg         = '#E8EAED'
            TextPrimary       = '#1F1F1F'; TextSecondary     = '#5F6368'; TextMuted = '#70757A'
            IconBtnHover      = '#F1F3F4'; IconBtnPress      = '#E2E5E9'
            PrimaryBg         = '#1A73E8'; PrimaryHover      = '#1557B0'; PrimaryPress = '#174EA6'
            PrimaryFg         = '#FFFFFF'; PrimaryDisabledBg = '#D2E3FC'; PrimaryDisabledFg = '#FFFFFF'
            TonalBg           = '#F1F3F4'; TonalHover        = '#E4E7EB'; TonalFg = '#3C4043'
            LinkFg            = '#1A73E8'; LinkHoverBg       = '#EEF3FD'
            ChipBlueBg        = '#E8F0FE'; ChipBlueFg        = '#1A73E8'
            ChipNeutralBg     = '#F1F3F4'; ChipNeutralFg     = '#444746'
            ChipOkBg          = '#E6F4EA'; ChipOkFg          = '#137333'
            TileBg            = '#F8F9FA'; TileBorder        = '#E0E3E7'
            TileHoverBg       = '#F1F5FE'; TileHoverBorder   = '#A8C7FA'
            TileActiveBg      = '#E8F0FE'; TileActiveBorder  = '#1A73E8'
            InputBg           = '#FFFFFF'; InputBorder       = '#DADCE0'
            InputHoverBorder  = '#A8C7FA'; InputFocusBorder  = '#1A73E8'
            InputDisabledBg   = '#F1F3F4'; InputDisabledFg   = '#80868B'
            PopupBg           = '#FFFFFF'
            ItemHoverBg       = '#EEF3FD'; ItemHoverFg       = '#0B57D0'
            ItemSelectBg      = '#E8F0FE'; ItemSelectFg      = '#1A73E8'
            CheckBoxBg        = '#FFFFFF'; CheckBoxBorder    = '#9AA0A6'
            DangerBg          = '#FCE8E6'; DangerHover       = '#FAD2CF'; DangerFg = '#C5221F'
            WarnBannerBg      = '#FEF7E0'; WarnBannerBorder  = '#F9AB00'; WarnBannerFg = '#B06000'
            ProgCardBg        = '#F0F4F9'; ProgTrackBg       = '#D3E3FD'; ProgFillBg = '#1A73E8'
            ScrollThumbBg     = '#BDC1C6'; ScrollThumbHover  = '#9AA0A6'
        }
    }
    foreach ($k in $palette.Keys) { $script:App.Win.Resources[$k] = $bc.ConvertFromString($palette[$k]) }
    if ($script:App.ThemeIconPath) {
        # Sun icon (when dark -> switch to light) vs Moon crescent (when light -> switch to dark)
        $geo = if ($dark) {
            'M 12,8 A 4,4 0 1 0 12,16 A 4,4 0 1 0 12,8 M 12,2 L 12,4 M 12,20 L 12,22 M 4.9,4.9 L 6.3,6.3 M 17.7,17.7 L 19.1,19.1 M 2,12 L 4,12 M 20,12 L 22,12 M 4.9,19.1 L 6.3,17.7 M 17.7,6.3 L 19.1,4.9'
        } else {
            'M 20,14.5 A 8,8 0 1 1 9.5,4 A 6.5,6.5 0 0 0 20,14.5 Z'
        }
        try { $script:App.ThemeIconPath.Data = [System.Windows.Media.Geometry]::Parse($geo) } catch {}
    }
    $script:App.ThemeBtn.ToolTip = if ($dark) { '切浅色' } else { '切深色' }
    $script:App.CardShadow.Opacity = if ($dark) { 0.48 } else { 0.16 }
    Update-CookieChipVisual
    if ($script:App.ResultCard.Visibility -eq 'Visible') {
        $ok = $script:App.LastResultOk
        $script:App.ResultCard.Background      = $script:App.Win.Resources[$(if ($ok) { 'SurfaceBg' } else { 'DangerBg' })]
        $script:App.ResultCard.BorderBrush     = $script:App.Win.Resources[$(if ($ok) { 'SurfaceBorder' } else { 'DangerBg' })]
        $script:App.ResultIconBg.Background    = $script:App.Win.Resources[$(if ($ok) { 'TonalBg' } else { 'DangerFg' })]
        if ($script:App.ResultIconPath) {
            $script:App.ResultIconPath.Stroke  = $script:App.Win.Resources[$(if ($ok) { 'TextPrimary' } else { 'PrimaryFg' })]
        }
        $script:App.ResultTitleText.Foreground = $script:App.Win.Resources[$(if ($ok) { 'TextPrimary' } else { 'DangerFg' })]
        $script:App.CountdownText.Foreground   = $script:App.Win.Resources['TextSecondary']
    }
    $script:App.QueueUiDirty = $true
}

function Update-CookieChipVisual {
    $j = $script:App.DraftJob
    if (-not $j) { $script:App.CookieChip.Visibility = 'Collapsed'; return }
    $hasLocal = [bool](Resolve-CookieFile $j.site)
    # Synced or local Cookie does NOT prove verified login: show honest plain text without green badge or dot.
    if ($j.cookieSynced) {
        $script:App.CookieChip.Visibility     = 'Visible'
        $script:App.CookieChipText.Foreground = $script:App.Win.Resources['TextSecondary']
        $script:App.CookieChipText.Text       = if ($j.syncedFile -eq 'session') { '已带当前页 Cookie' } else { '已同步 Cookie（未验活）' }
    } elseif ($hasLocal) {
        $script:App.CookieChip.Visibility     = 'Visible'
        $script:App.CookieChipText.Foreground = $script:App.Win.Resources['TextSecondary']
        $script:App.CookieChipText.Text       = '本地 Cookie（未验活）'
    } else {
        $script:App.CookieChip.Visibility     = 'Collapsed'
    }
}

# Load app icon
if (Test-Path -LiteralPath $IconFile) {
    try {
        $bmp = [System.Windows.Media.Imaging.BitmapImage]::new()
        $bmp.BeginInit(); $bmp.UriSource = [System.Uri]::new($IconFile)
        $bmp.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad; $bmp.EndInit()
        $script:App.AppIconImg.Source = $bmp; $window.Icon = $bmp
    } catch {}
}
$script:App.VerBadge.Text = $AppVersion
Apply-AppTheme $initIsDark

# ============================================================================
# 5. Track / Mode Reconciler & UI Layout Switcher
# ============================================================================
function Has-RunningOrWaitingTasks {
    foreach ($t in $script:App.Tasks) {
        if ($t.Status -in @('waiting','downloading','sub_pri','sub_sec','sub_src','sub_trans','burning')) { return $true }
    }
    return $false
}

function Sync-SelectionState([string]$trigger = 'combo') {
    if ($script:App.SyncingUi) { return }
    $script:App.SyncingUi = $true
    try {
        if ($trigger -eq 'mode') {
            if ($script:App.ModeVideoOnly.IsChecked) {
                if ($script:App.VideoCombo.SelectedIndex -eq 1) { $script:App.VideoCombo.SelectedIndex = 0 }
                $script:App.AudioCombo.SelectedIndex = 1
            } elseif ($script:App.ModeAudioMp3.IsChecked) {
                $script:App.VideoCombo.SelectedIndex = 1
                if ($script:App.AudioCombo.SelectedIndex -eq 1) { $script:App.AudioCombo.SelectedIndex = 0 }
            } else {
                if ($script:App.VideoCombo.SelectedIndex -eq 1) { $script:App.VideoCombo.SelectedIndex = 0 }
                if ($script:App.AudioCombo.SelectedIndex -eq 1) { $script:App.AudioCombo.SelectedIndex = 0 }
            }
        }

        $noVid = ($script:App.VideoCombo.SelectedIndex -eq 1)
        $noAud = ($script:App.AudioCombo.SelectedIndex -eq 1)
        $busyQ = Has-RunningOrWaitingTasks

        if ($noVid -and $noAud) {
            $script:App.TrackWarnBanner.Visibility = 'Visible'
            $script:App.StartBtn.IsEnabled = $false
            $script:App.StartBtn.Content = '请先选择'
            $script:App.SubEnableCheck.IsChecked = $false
            $script:App.SubEnableCheck.IsEnabled = $false
            $script:App.SubStatusHint.Text = '画面和声音至少选一个'
            return
        }

        $script:App.TrackWarnBanner.Visibility = 'Collapsed'
        $script:App.StartBtn.IsEnabled = $true

        if ($noVid) {
            if ($trigger -eq 'combo') { $script:App.ModeAudioMp3.IsChecked = $true }
            $script:App.StartBtn.Content = if ($busyQ) { '加入队列' } else { '下载声音' }
            $script:App.SubEnableCheck.IsChecked = $false
            $script:App.SubEnableCheck.IsEnabled = $false
            $script:App.SubStatusHint.Text = '纯音频不用字幕'
        } elseif ($noAud) {
            if ($trigger -eq 'combo') { $script:App.ModeVideoOnly.IsChecked = $true }
            $script:App.StartBtn.Content = if ($busyQ) { '加入队列' } else { '下载画面' }
            $script:App.SubEnableCheck.IsEnabled = ($script:App.SubTracks.Count -gt 0 -or $PreviewMode)
            $script:App.SubStatusHint.Text = $script:App.SubHintBase
        } else {
            if ($trigger -eq 'combo' -and ($script:App.ModeVideoOnly.IsChecked -or $script:App.ModeAudioMp3.IsChecked)) {
                $script:App.ModeBestMp4.IsChecked = $true
            }
            $script:App.StartBtn.Content = if ($busyQ) { '加入队列' } else { '开始下载' }
            $script:App.SubEnableCheck.IsEnabled = ($script:App.SubTracks.Count -gt 0 -or $PreviewMode)
            $script:App.SubStatusHint.Text = $script:App.SubHintBase
        }
    } finally {
        $script:App.SyncingUi = $false
    }
}

function Set-SingleProgressBarPercent([double]$pct) {
    if ($pct -lt 0) { $pct = 0 }
    if ($pct -gt 100) { $pct = 100 }
    $trackW = $script:App.ProgTrack.ActualWidth
    if ($trackW -le 10) { $trackW = 475.0 }
    $script:App.ProgFill.Width = [Math]::Round($trackW * ($pct / 100.0), 1)
    $script:App.ProgPctText.Text = ('{0:N1}%' -f $pct)
}

function Sync-ActiveProgressUi($task, [bool]$flushQueueNow = $false) {
    if ($null -eq $task) { return }
    if ($script:App.ProgressCard.Visibility -eq 'Visible') {
        $script:App.ProgStageText.Text  = [string]$task.Stage
        $script:App.ProgDetailText.Text = [string]$task.Detail
        Set-SingleProgressBarPercent ([double]$task.Pct)
    }
    $script:App.QueueUiDirty = $true
    if ($flushQueueNow) {
        Render-QueuePanel
        try {
            [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke(
                [Action]{},
                [System.Windows.Threading.DispatcherPriority]::Background
            )
        } catch {}
    }
}

function Parse-FfmpegProgressTail([string]$tail) {
    $res = @{ HasTime = $false; OutSec = 0.0; Frame = 0L; Fps = ''; Speed = ''; SpeedNum = 0.0; State = '' }
    if ([string]::IsNullOrWhiteSpace($tail)) { return $res }
    foreach ($rawLn in ($tail -split "`r`n|`r|`n")) {
        $ln = $rawLn.Trim()
        if ($ln -eq '') { continue }
        if ($ln -match '^out_time_us=(-?\d+)$') {
            $us = 0L
            if ([long]::TryParse($Matches[1], [ref]$us) -and $us -ge 0) {
                $res.HasTime = $true; $res.OutSec = $us / 1000000.0
            }
        } elseif ($ln -match '^out_time_ms=(-?\d+)$') {
            $ms = 0L
            if ([long]::TryParse($Matches[1], [ref]$ms) -and $ms -ge 0) {
                $res.HasTime = $true; $res.OutSec = $ms / 1000000.0
            }
        } elseif ($ln -match '^out_time=(\d+):(\d{2}):(\d{2}(?:\.\d+)?)$') {
            $secVal = 0.0
            if ([double]::TryParse($Matches[3], [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$secVal)) {
                $res.HasTime = $true
                $res.OutSec = ([int]$Matches[1] * 3600.0) + ([int]$Matches[2] * 60.0) + $secVal
            }
        } elseif ($ln -match '^frame=\s*(\d+)$') {
            $fr = 0L; if ([long]::TryParse($Matches[1], [ref]$fr)) { $res.Frame = $fr }
        } elseif ($ln -match '^fps=\s*([0-9.]+)$') {
            $res.Fps = $Matches[1]
        } elseif ($ln -match '^speed=\s*(\S+)$') {
            $sp = $Matches[1]
            if ($sp -ne 'N/A') {
                $res.Speed = $sp
                if ($sp -match '^([0-9.]+)x$') {
                    $sv = 0.0
                    if ([double]::TryParse($Matches[1], [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$sv)) {
                        $res.SpeedNum = $sv
                    }
                }
            }
        } elseif ($ln -match '^progress=(\S+)$') {
            $res.State = $Matches[1]
        }
    }
    return $res
}

function Render-QueuePanel {
    $tasks = $script:App.Tasks
    $busyQ = Has-RunningOrWaitingTasks
    $showQueue = ($tasks.Count -ge 2) -or ($script:App.HasPendingDraft -and $tasks.Count -ge 1)

    if (-not $script:App.ContainsKey('QueueRowMap') -or $null -eq $script:App.QueueRowMap) {
        $script:App.QueueRowMap = @{}
    }
    if (-not $showQueue) {
        $script:App.QueueCard.Visibility = 'Collapsed'
        return
    }
    $script:App.QueueCard.Visibility = 'Visible'

    $runCnt = 0; $waitCnt = 0; $doneCnt = 0; $errCnt = 0
    foreach ($t in $tasks) {
        if ($t.Status -in @('downloading','sub_pri','sub_sec','sub_src','sub_trans','burning')) { $runCnt++ }
        elseif ($t.Status -eq 'waiting') { $waitCnt++ }
        elseif ($t.Status -eq 'done')    { $doneCnt++ }
        else                             { $errCnt++ }
    }
    $parts = [System.Collections.Generic.List[string]]::new()
    if ($runCnt -gt 0)  { $parts.Add("处理中 $runCnt") }
    if ($waitCnt -gt 0) { $parts.Add("排队 $waitCnt") }
    if ($doneCnt -gt 0) { $parts.Add("完成 $doneCnt") }
    if ($errCnt -gt 0)  { $parts.Add("异常 $errCnt") }
    $res = $script:App.Win.Resources
    $script:App.QueueSummaryText.Text = if ($parts.Count -gt 0) { $parts -join ' · ' } else { '队列空闲' }
    $script:App.QueueSummaryText.Foreground = if ($errCnt -gt 0 -and $res.Contains('DangerFg')) { $res['DangerFg'] } else { $res['TextSecondary'] }
    $script:App.ClearDoneQueueBtn.Visibility = if ($doneCnt -gt 0 -or $errCnt -gt 0) { 'Visible' } else { 'Collapsed' }

    $sv = if ($script:App.ContainsKey('QueueScrollViewer')) { $script:App.QueueScrollViewer } else { $null }
    $savedOffset = if ($sv) { $sv.VerticalOffset } else { 0.0 }

    $hostPanel = $script:App.QueueItemsHost
    $rowMap = $script:App.QueueRowMap
    $activeIds = [System.Collections.Generic.HashSet[int]]::new()
    foreach ($t in $tasks) { [void]$activeIds.Add([int]$t.Id) }

    # Remove controls ONLY for tasks no longer in $tasks (preserves row identity, focus & scroll for remaining rows)
    foreach ($staleId in @($rowMap.Keys)) {
        if (-not $activeIds.Contains([int]$staleId)) {
            $oldEntry = $rowMap[$staleId]
            if ($oldEntry -and $oldEntry.Row) { [void]$hostPanel.Children.Remove($oldEntry.Row) }
            $rowMap.Remove($staleId)
        }
    }

    $warnBrush = if ($res.Contains('WarnBannerFg')) { $res['WarnBannerFg'] } else { $res['DangerFg'] }
    $idx = 0
    foreach ($t in $tasks) {
        $tid = [int]$t.Id
        $isActive = ($t.Status -in @('downloading','sub_pri','sub_sec','sub_src','sub_trans','burning'))
        $btnKind = if ($isActive) { 'stop' } elseif ($t.Status -eq 'waiting') { 'remove' } elseif ($t.Status -eq 'done') { 'open' } else { 'retry' }

        $entry = $rowMap[$tid]
        if ($null -eq $entry) {
            $rowBorder = [System.Windows.Controls.Border]::new()
            $rowBorder.BorderThickness = [System.Windows.Thickness]::new(1)
            $rowBorder.CornerRadius = [System.Windows.CornerRadius]::new(10)
            $rowBorder.Padding = [System.Windows.Thickness]::new(10, 8, 10, 8)
            $rowBorder.Margin = [System.Windows.Thickness]::new(0, 0, 0, 6)

            $sp = [System.Windows.Controls.StackPanel]::new()
            $topGrid = [System.Windows.Controls.Grid]::new()
            [void]$topGrid.ColumnDefinitions.Add([System.Windows.Controls.ColumnDefinition]::new())
            $cAuto = [System.Windows.Controls.ColumnDefinition]::new(); $cAuto.Width = [System.Windows.GridLength]::Auto
            [void]$topGrid.ColumnDefinitions.Add($cAuto)

            $titleTb = [System.Windows.Controls.TextBlock]::new()
            $titleTb.FontSize = 13
            $titleTb.FontWeight = 'SemiBold'
            $titleTb.TextTrimming = 'CharacterEllipsis'
            $titleTb.VerticalAlignment = 'Center'
            [System.Windows.Controls.Grid]::SetColumn($titleTb, 0)
            [void]$topGrid.Children.Add($titleTb)

            # Explicit button only (never bind destructive Stop/Remove to whole row!)
            $btn = [System.Windows.Controls.Button]::new()
            $btn.Margin = [System.Windows.Thickness]::new(8, 0, 0, 0)
            $btn.Tag = $tid
            $btn.Add_Click({
                param($s, $e)
                $idNow = [int]$s.Tag
                $rm = if ($script:App.ContainsKey('QueueRowMap')) { $script:App.QueueRowMap[$idNow] } else { $null }
                $k = if ($rm) { [string]$rm.BtnKind } else { '' }
                switch ($k) {
                    'stop'   { Stop-TaskById $idNow }
                    'remove' { Remove-WaitingTaskById $idNow }
                    'open'   { Open-TaskFolderById $idNow }
                    'retry'  { Retry-TaskById $idNow }
                }
            })
            [System.Windows.Controls.Grid]::SetColumn($btn, 1)
            [void]$topGrid.Children.Add($btn)
            [void]$sp.Children.Add($topGrid)

            $subTb = [System.Windows.Controls.TextBlock]::new()
            $subTb.FontSize = 12
            $subTb.Margin = [System.Windows.Thickness]::new(0, 3, 0, 0)
            $subTb.TextTrimming = 'CharacterEllipsis'
            [void]$sp.Children.Add($subTb)

            $barGrid = [System.Windows.Controls.Grid]::new()
            $barGrid.Height = 4
            $barGrid.Margin = [System.Windows.Thickness]::new(0, 6, 0, 0)
            $bgBar = [System.Windows.Controls.Border]::new()
            $bgBar.CornerRadius = [System.Windows.CornerRadius]::new(2)
            $fgBar = [System.Windows.Controls.Border]::new()
            $fgBar.CornerRadius = [System.Windows.CornerRadius]::new(2)
            $fgBar.HorizontalAlignment = 'Left'
            $fgBar.Width = 0
            [void]$barGrid.Children.Add($bgBar)
            [void]$barGrid.Children.Add($fgBar)
            [void]$sp.Children.Add($barGrid)

            $rowBorder.Child = $sp
            $entry = @{
                Row = $rowBorder; TitleTb = $titleTb; SubTb = $subTb
                Btn = $btn; BtnKind = ''
                BarGrid = $barGrid; BgBar = $bgBar; FgBar = $fgBar
            }
            $rowMap[$tid] = $entry
            if ($idx -lt $hostPanel.Children.Count) {
                $hostPanel.Children.Insert($idx, $rowBorder)
            } else {
                [void]$hostPanel.Children.Add($rowBorder)
            }
        } else {
            # Keep order synced without destroying control identity
            $curPos = $hostPanel.Children.IndexOf($entry.Row)
            if ($curPos -ne $idx) {
                if ($curPos -ge 0) { $hostPanel.Children.RemoveAt($curPos) }
                if ($idx -lt $hostPanel.Children.Count) { $hostPanel.Children.Insert($idx, $entry.Row) }
                else { [void]$hostPanel.Children.Add($entry.Row) }
            }
        }

        # Theme & content update in-place
        $entry.Row.Background  = $res['CardBg']
        $entry.Row.BorderBrush = $res['SurfaceBorder']
        $entry.TitleTb.Text = "[$($t.Site)] $($t.Title)"
        $entry.TitleTb.Foreground = $res['TextPrimary']

        if ($entry.BtnKind -ne $btnKind) {
            $entry.BtnKind = $btnKind
            switch ($btnKind) {
                'stop'   { $entry.Btn.Style = $res['MiniDangerBtn']; $entry.Btn.Content = '停止' }
                'remove' { $entry.Btn.Style = $res['MiniActionBtn']; $entry.Btn.Content = '移除' }
                'open'   { $entry.Btn.Style = $res['MiniActionBtn']; $entry.Btn.Content = '打开目录' }
                default  { $entry.Btn.Style = $res['MiniActionBtn']; $entry.Btn.Content = '重试' }
            }
        } else {
            # Refresh style reference in case theme toggled
            $entry.Btn.Style = if ($btnKind -eq 'stop') { $res['MiniDangerBtn'] } else { $res['MiniActionBtn'] }
        }

        $subText = switch ($t.Status) {
            'waiting'     { "排队中 · $($t.ModeSummary)" }
            'downloading' { "$($t.Stage) · $($t.Pct.ToString('N1'))% · $($t.Detail)" }
            'sub_pri'     { "$($t.Stage) · $($t.Detail)" }
            'sub_sec'     { "$($t.Stage) · $($t.Detail)" }
            'sub_src'     { "$($t.Stage) · $($t.Detail)" }
            'sub_trans'   { "$($t.Stage) · $($t.Pct.ToString('N1'))% · $($t.Detail)" }
            'burning'     { "$($t.Stage) · $($t.Pct.ToString('N1'))% · $($t.Detail)" }
            'done'        { if ($t.SubWarning) { "已完成（$($t.SubWarning)）" } else { "已完成 · $($t.ModeSummary)" } }
            'cancelled'   { '已停止' }
            default       { "失败：$($t.ErrorMsg)" }
        }
        $entry.SubTb.Text = $subText
        $entry.SubTb.Foreground = if ($t.Status -in @('error','cancelled')) {
            $res['DangerFg']
        } elseif ($t.Status -eq 'done' -and -not [string]::IsNullOrWhiteSpace($t.SubWarning)) {
            $warnBrush
        } else {
            $res['TextSecondary']
        }

        if ($isActive) {
            $entry.BarGrid.Visibility = 'Visible'
            $entry.BgBar.Background = $res['ProgTrackBg']
            $entry.FgBar.Background = $res['ProgFillBg']
            # True 0-100 progress (never fabricate a 2% minimum bar!)
            $pctClamped = [Math]::Max(0.0, [Math]::Min(100.0, [double]$t.Pct))
            $trackW = if ($entry.BarGrid.ActualWidth -gt 10) { $entry.BarGrid.ActualWidth } else { 465.0 }
            $entry.FgBar.Width = [Math]::Round($trackW * ($pctClamped / 100.0), 1)
        } else {
            $entry.BarGrid.Visibility = 'Collapsed'
        }
        $idx++
    }

    if ($sv -and $savedOffset -gt 0 -and [Math]::Abs($sv.VerticalOffset - $savedOffset) -gt 0.5) {
        $sv.ScrollToVerticalOffset($savedOffset)
    }
    $script:App.QueueUiDirty = $false
    $script:App.LastQueueRedraw = [DateTime]::UtcNow
}

function Refresh-LayoutVisibility {
    $busyQ = Has-RunningOrWaitingTasks
    $singleActive = (-not $script:App.HasPendingDraft -and $script:App.Tasks.Count -eq 1 -and $script:App.ActiveTask)
    $allDone = (-not $script:App.HasPendingDraft -and -not $busyQ -and $script:App.Tasks.Count -gt 0)

    if ($script:App.HasPendingDraft) {
        $script:App.DraftPanel.Visibility = 'Visible'
        $script:App.ModeGrid.IsEnabled = $true
        $script:App.AdvDrawer.IsEnabled = $true
        $script:App.NewJobTag.Visibility = if ($busyQ) { 'Visible' } else { 'Collapsed' }
        $script:App.CancelIdleBtn.Content = if ($busyQ) { '暂不加入' } else { '取消' }
        $script:App.ProgressCard.Visibility = 'Collapsed'
        $script:App.ResultCard.Visibility = 'Collapsed'
        $script:App.IdleActions.Visibility = 'Visible'
        $script:App.RunActions.Visibility = 'Collapsed'
        $script:App.DoneActions.Visibility = 'Collapsed'
        Sync-SelectionState 'refresh'
    } elseif ($singleActive) {
        $script:App.DraftPanel.Visibility = 'Visible'
        $script:App.ModeGrid.IsEnabled = $false
        $script:App.AdvDrawer.IsEnabled = $false
        $script:App.NewJobTag.Visibility = 'Collapsed'
        $script:App.ProgressCard.Visibility = 'Visible'
        $script:App.ResultCard.Visibility = 'Collapsed'
        $script:App.IdleActions.Visibility = 'Collapsed'
        $script:App.RunActions.Visibility = 'Visible'
        $script:App.DoneActions.Visibility = 'Collapsed'
    } elseif ($busyQ) {
        # Multiple tasks running, no pending draft
        $script:App.DraftPanel.Visibility = 'Collapsed'
        $script:App.ProgressCard.Visibility = 'Collapsed'
        $script:App.ResultCard.Visibility = 'Collapsed'
        $script:App.IdleActions.Visibility = 'Collapsed'
        $script:App.RunActions.Visibility = 'Visible'
        $script:App.DoneActions.Visibility = 'Collapsed'
    } elseif ($allDone) {
        $script:App.DraftPanel.Visibility = if ($script:App.Tasks.Count -eq 1) { 'Visible' } else { 'Collapsed' }
        $script:App.ModeGrid.IsEnabled = $false
        $script:App.AdvDrawer.IsEnabled = $false
        $script:App.ProgressCard.Visibility = 'Collapsed'
        $script:App.ResultCard.Visibility = 'Visible'
        $script:App.IdleActions.Visibility = 'Collapsed'
        $script:App.RunActions.Visibility = 'Collapsed'
        $script:App.DoneActions.Visibility = 'Visible'
    }
    Render-QueuePanel
    Update-InstanceRegistryFile
}

function Show-CompletionSummary {
    $doneList = @($script:App.Tasks | Where-Object { $_.Status -eq 'done' })
    $errList  = @($script:App.Tasks | Where-Object { $_.Status -in @('error','cancelled') })
    $ok = ($errList.Count -eq 0 -and $doneList.Count -gt 0)
    $script:App.LastResultOk = $ok

    $script:App.ResultCard.Background      = $script:App.Win.Resources[$(if ($ok) { 'SurfaceBg' } else { 'DangerBg' })]
    $script:App.ResultCard.BorderBrush     = $script:App.Win.Resources[$(if ($ok) { 'SurfaceBorder' } else { 'DangerBg' })]
    $script:App.ResultIconBg.Background    = $script:App.Win.Resources[$(if ($ok) { 'TonalBg' } else { 'DangerFg' })]
    if ($script:App.ResultIconPath) {
        $script:App.ResultIconPath.Stroke  = $script:App.Win.Resources[$(if ($ok) { 'TextPrimary' } else { 'PrimaryFg' })]
        try {
            $script:App.ResultIconPath.Data = [System.Windows.Media.Geometry]::Parse($(if ($ok) { 'M 1,5 L 4,8 L 9,2' } else { 'M 5,1 L 5,6 M 5,8.5 L 5,9' }))
        } catch {}
    }
    $script:App.ResultTitleText.Foreground = $script:App.Win.Resources[$(if ($ok) { 'TextPrimary' } else { 'DangerFg' })]
    $script:App.CountdownText.Foreground   = $script:App.Win.Resources['TextSecondary']
    $script:App.RetryBtn.Visibility        = if ($errList.Count -gt 0) { 'Visible' } else { 'Collapsed' }
    $script:App.OpenFolderBtn.Visibility   = if ($doneList.Count -gt 0) { 'Visible' } else { 'Collapsed' }

    if ($ok) {
        $warnTasks = @($doneList | Where-Object { -not [string]::IsNullOrWhiteSpace($_.SubWarning) })
        if ($doneList.Count -eq 1) {
            $t = $doneList[0]
            $leaf = if ($t.LastSavedFile) { Split-Path -Leaf $t.LastSavedFile } else { $t.EffDir }
            $burnedSub = ($t.LastSavedFile -match '\[.*字幕\]')
            $script:App.ResultTitleText.Text = if ($t.SubWarning -and $burnedSub) { '已完成（仅单语字幕）' } elseif ($t.SubWarning) { '视频已下完（未压字幕）' } else { '下载完成' }
            $script:App.ResultDetailText.Text = if ($t.SubWarning) {
                "文件：$leaf`n说明：$($t.SubWarning)"
            } elseif ($t.PriAutoTranslated) {
                "文件：$leaf`n主字幕已自动翻译"
            } else {
                "文件：$leaf"
            }
        } else {
            $script:App.ResultTitleText.Text = "全部完成（共 $($doneList.Count) 项）"
            $script:App.ResultDetailText.Text = if ($warnTasks.Count -gt 0) { "完成 $($doneList.Count) 项（$($warnTasks.Count) 项未拉到字幕）" } else { "已保存到下载目录" }
        }
    } else {
        $lastErr = $errList[$errList.Count - 1]
        $script:App.ResultTitleText.Text = if ($lastErr.Status -eq 'cancelled') { '已停止' } else { '下载失败' }
        $script:App.ResultDetailText.Text = if ($lastErr.ErrorMsg) { $lastErr.ErrorMsg } else { '可点击重试' }
    }

    if ($script:App.CloseTimer) { $script:App.CloseTimer.Stop() }
    $hasSubWarn = (@($doneList | Where-Object { -not [string]::IsNullOrWhiteSpace($_.SubWarning) }).Count -gt 0)
    if ($ok -and -not $hasSubWarn -and $script:App.AutoCloseCheck.IsChecked -and -not $script:App.HasPendingDraft -and -not $PreviewMode) {
        $script:App.CountdownSec = 3
        $script:App.CountdownText.Text = '3 秒后自动关闭'
        $script:App.AutoCloseRow.Visibility = 'Visible'
        $script:App.CloseTimer = [System.Windows.Threading.DispatcherTimer]::new()
        $script:App.CloseTimer.Interval = [TimeSpan]::FromSeconds(1)
        $script:App.CloseTimer.Add_Tick({
            $script:App.CountdownSec--
            if ($script:App.CountdownSec -le 0) {
                $script:App.CloseTimer.Stop()
                $script:App.AutoClosing = $true
                $script:App.Win.Close()
            } else {
                $script:App.CountdownText.Text = "$($script:App.CountdownSec) 秒后自动关闭"
            }
        })
        $script:App.CloseTimer.Start()
    } else {
        $script:App.AutoCloseRow.Visibility = 'Collapsed'
    }
    Refresh-LayoutVisibility
}

