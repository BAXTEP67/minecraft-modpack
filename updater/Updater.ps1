$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$settingsFile = Join-Path $root 'settings.json'
try {
    $settings = Get-Content -LiteralPath $settingsFile -Raw -Encoding UTF8 | ConvertFrom-Json
} catch {
    Write-Host "Ошибка чтения settings.json: $_" -ForegroundColor Red
    Read-Host 'Enter для выхода' | Out-Null
    exit 1
}
function Save-Settings {
    $settings | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $settingsFile -Encoding UTF8
}
function Get-SettingNumber($name, $fallback) {
    $value = $settings.$name
    if ($null -eq $value) { return $fallback }
    try { return [Math]::Max(1, [int]$value) } catch { return $fallback }
}
function Find-Minecraft {
    if ($settings.minecraftPath -and (Test-Path -LiteralPath $settings.minecraftPath -PathType Container)) { return }
    $defaultPath = Join-Path $env:APPDATA '.minecraft'
    if (Test-Path -LiteralPath $defaultPath -PathType Container) {
        $answer = Read-Host "Использовать $defaultPath ? (Д/н)"
        if ($answer -match '^(д|да|y|yes)?$') {
            $settings.minecraftPath = $defaultPath; Save-Settings; return
        }
    }
    while ($true) {
        $path = (Read-Host 'Введи полный путь к папке .minecraft').Trim('"')
        if (Test-Path -LiteralPath $path -PathType Container) {
            $settings.minecraftPath = $path; Save-Settings; return
        }
        Write-Host 'Папка не найдена.' -ForegroundColor Yellow
    }
}
function Pause-Menu { Read-Host 'Нажми Enter для продолжения' | Out-Null }
function Get-BaseUrl {
    return "https://raw.githubusercontent.com/$($settings.owner)/$($settings.repo)/$($settings.branch)"
}
function Assert-Mod($mod) {
    if (-not $mod.fileName -or $mod.fileName -match '[\\/:*?"<>|]' -or $mod.fileName -in @('.','..') -or -not $mod.fileName.EndsWith('.jar', [StringComparison]::OrdinalIgnoreCase)) { throw 'Недопустимое имя файла мода.' }
    if ($mod.sha256 -notmatch '^[a-fA-F0-9]{64}$' -or $null -eq $mod.size -or [long]$mod.size -le 0) { throw "Некорректный размер или SHA256: $($mod.fileName)" }
    if (-not $mod.url -or $mod.url -match '(^/|\.\.|\\|:|\?|#)') { throw 'Недопустимый путь к моду.' }
}
function Get-RemoteManifest {
    try {
        $manifest = Invoke-RestMethod -Uri "$(Get-BaseUrl)/$($settings.manifestPath)" -TimeoutSec 30
        if ($manifest.minimumUpdaterVersion -and [version]$settings.updaterVersion -lt [version]$manifest.minimumUpdaterVersion) {
            throw "Требуется апдейтер версии $($manifest.minimumUpdaterVersion) или новее."
        }
        if ($null -eq $manifest.mods) { throw 'В манифесте нет списка модов.' }
        foreach ($mod in $manifest.mods) { Assert-Mod $mod }
        Write-Host 'Связь с GitHub установлена!' -ForegroundColor Green
        return $manifest
    } catch { Write-Host "Ошибка манифеста: $_" -ForegroundColor Red; return $null }
}
function Get-ModUrl($mod) { return "$(Get-BaseUrl)/$($mod.url)" }
function Write-UpdateLog($message) {
    try {
        $dir = Join-Path $settings.minecraftPath 'ModSync'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $log = Join-Path $dir 'updates.log'
        if ((Test-Path -LiteralPath $log) -and (Get-Item -LiteralPath $log).Length -ge 1MB) {
            $archive = Join-Path $dir ("updates-$(Get-Date -Format 'yyyyMMdd-HHmmss-fff').log")
            Move-Item -LiteralPath $log -Destination $archive
        }
        Add-Content -LiteralPath $log -Encoding UTF8 -Value "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') | $message"
        $keep = Get-SettingNumber 'keepLogs' 10
        Get-ChildItem -LiteralPath $dir -Filter 'updates-*.log' -File | Sort-Object LastWriteTimeUtc -Descending | Select-Object -Skip $keep | Remove-Item -Force
    } catch { Write-Host "Предупреждение: ошибка журнала: $_" -ForegroundColor Yellow }
}
function Remove-OldBackups($backupDir, $fileName) {
    try {
        $keep = Get-SettingNumber 'keepBackups' 5
        $prefix = "$fileName."
        Get-ChildItem -LiteralPath $backupDir -File | Where-Object { $_.Name.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) -and $_.Name.EndsWith('.bak') -and $_.Name.Substring($prefix.Length) -match '^\d{8}-\d{6}-\d{3}\.bak$' } | Sort-Object Name -Descending | Select-Object -Skip $keep | Remove-Item -Force
    } catch { Write-Host "Предупреждение: очистка бэкапов: $_" -ForegroundColor Yellow }
}
function Download-Mod($mod) {
    $tempFile = $null; $backup = $null; $destination = $null; $installStarted = $false
    try {
        Assert-Mod $mod
        $modsPath = Join-Path $settings.minecraftPath 'mods'
        $backupDir = Join-Path $settings.minecraftPath 'ModSync\backups'
        New-Item -ItemType Directory -Path $modsPath -Force | Out-Null
        $destination = Join-Path $modsPath $mod.fileName
        # Временный файл на том же диске, что и mods.
        $tempFile = Join-Path $modsPath ('.modsync-' + [guid]::NewGuid().ToString('N') + '.tmp')
        $retries = Get-SettingNumber 'downloadRetries' 3
        $downloaded = $false
        for ($i = 1; $i -le $retries; $i++) {
            try {
                Write-Host "Скачивание: $($mod.fileName) ($i/$retries)" -ForegroundColor Cyan
                Invoke-WebRequest -Uri (Get-ModUrl $mod) -OutFile $tempFile -UseBasicParsing -TimeoutSec 120 -ErrorAction Stop
                if ((Get-Item -LiteralPath $tempFile).Length -ne [long]$mod.size) { throw 'Размер не совпадает.' }
                if ((Get-FileHash -LiteralPath $tempFile -Algorithm SHA256).Hash -ne $mod.sha256) { throw 'SHA256 не совпадает.' }
                $downloaded = $true; break
            } catch {
                Write-Host "Ошибка скачивания: $_" -ForegroundColor Yellow
                Remove-Item -LiteralPath $tempFile -Force -ErrorAction SilentlyContinue
            }
        }
        if (-not $downloaded) { throw 'Не удалось скачать и проверить файл.' }
        if (Test-Path -LiteralPath $destination -PathType Leaf) {
            New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
            $backup = Join-Path $backupDir "$($mod.fileName).$(Get-Date -Format 'yyyyMMdd-HHmmss-fff').bak"
            Copy-Item -LiteralPath $destination -Destination $backup -ErrorAction Stop
            Write-Host 'Резервная копия создана.' -ForegroundColor Yellow
        }
        $installStarted = $true
        Move-Item -LiteralPath $tempFile -Destination $destination -Force -ErrorAction Stop
        if ((Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash -ne $mod.sha256) { throw 'Проверка установленного файла не пройдена.' }
        Write-Host "Мод установлен: $($mod.fileName)" -ForegroundColor Green
        Write-UpdateLog "Установлен: $($mod.fileName)"
        if ($backup) { Remove-OldBackups $backupDir $mod.fileName }
        return $true
    } catch {
        $reason = $_.Exception.Message
        if ($installStarted) {
            try {
                if ($backup) { Copy-Item -LiteralPath $backup -Destination $destination -Force; Write-Host 'Исходный файл восстановлен.' -ForegroundColor Yellow }
                elseif (Test-Path -LiteralPath $destination -PathType Leaf) { Remove-Item -LiteralPath $destination -Force }
            } catch { Write-Host "Ошибка отката: $_. Бэкап: $backup" -ForegroundColor Red }
        }
        Write-Host "Ошибка установки: $reason" -ForegroundColor Red
        Write-UpdateLog "Ошибка: $($mod.fileName) | $reason"
        return $false
    } finally {
        if ($tempFile) { Remove-Item -LiteralPath $tempFile -Force -ErrorAction SilentlyContinue }
    }
}
function Test-InstalledMods($manifest) {
    if ($null -eq $manifest) { $manifest = Get-RemoteManifest }
    if ($null -eq $manifest) { return }
    $modsPath = Join-Path $settings.minecraftPath 'mods'
    $excludePath = Join-Path $settings.minecraftPath 'ModSync\exclude.txt'
    $excluded = @()
    if (Test-Path -LiteralPath $excludePath) { $excluded = @(Get-Content -LiteralPath $excludePath -Encoding UTF8 | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) }
    $todo = @()
    foreach ($mod in $manifest.mods) {
        if ($excluded -contains $mod.fileName) { Write-Host "[ИСКЛЮЧЁН] $($mod.fileName)" -ForegroundColor DarkGray; continue }
        $file = Join-Path $modsPath $mod.fileName
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
            Write-Host "[НЕТ] $($mod.fileName)" -ForegroundColor Yellow; $todo += $mod
        } elseif ((Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -eq $mod.sha256 -and (Get-Item -LiteralPath $file).Length -eq [long]$mod.size) {
            Write-Host "[OK] $($mod.fileName)" -ForegroundColor Green
        } else { Write-Host "[ИЗМЕНЁН] $($mod.fileName)" -ForegroundColor Red; $todo += $mod }
    }
    Write-Host "Требуют обновления: $($todo.Count)" -ForegroundColor Cyan
    return $todo
}
function Get-UpdaterManifest {
    try { return Invoke-RestMethod -Uri "$(Get-BaseUrl)/updater-manifest.json" -TimeoutSec 30 }
    catch { Write-Host 'Не удалось проверить версию апдейтера.' -ForegroundColor Yellow; return $null }
}
function Update-Launcher {
    $m = Get-UpdaterManifest
    if ($null -eq $m) { return }
    try {
        if ([version]$m.version -le [version]$settings.updaterVersion) { Write-Host 'Апдейтер актуален.' -ForegroundColor Green; return }
        Write-Host "Доступна версия апдейтера $($m.version)" -ForegroundColor Yellow
        if ((Read-Host 'Установить обновление? (Д/Н или Y/N)') -notmatch '^(д|да|y|yes)$') { return }
        if (-not $m.url -or $m.url -match '(^/|\.\.|\\|:|\?|#)') { throw 'Недопустимый путь обновления.' }
        $tempFile = Join-Path $root 'Updater_new.ps1'
        $helperPath = Join-Path $root 'ApplyUpdate.ps1'
        Invoke-WebRequest -Uri "$(Get-BaseUrl)/$($m.url)" -OutFile $tempFile -UseBasicParsing -TimeoutSec 120
        if ($m.sha256 -and (Get-FileHash -LiteralPath $tempFile -Algorithm SHA256).Hash -ne $m.sha256) { throw 'SHA256 апдейтера не совпадает.' }
@'
param ([string]$root, [int]$oldPid, [string]$version)
$ErrorActionPreference = 'Stop'
try {
    Wait-Process -Id $oldPid -ErrorAction SilentlyContinue
    $settingsFile = Join-Path $root 'settings.json'
    $settings = Get-Content -LiteralPath $settingsFile -Raw -Encoding UTF8 | ConvertFrom-Json
    $new = Join-Path $root 'Updater_new.ps1'
    $target = Join-Path $root 'Updater.ps1'
    $old = Join-Path $root 'Updater_previous.ps1'
    Copy-Item -LiteralPath $target -Destination $old -Force
    try {
        $content = Get-Content -LiteralPath $new -Raw -Encoding UTF8
        Set-Content -LiteralPath $target -Value $content -Encoding UTF8
        $settings.updaterVersion = $version
        $settings | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $settingsFile -Encoding UTF8
    } catch { Copy-Item -LiteralPath $old -Destination $target -Force; throw }
    Remove-Item -LiteralPath $new -Force -ErrorAction SilentlyContinue
    Start-Process powershell.exe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$target`""
    Remove-Item -LiteralPath $PSCommandPath -Force -ErrorAction SilentlyContinue
} catch {
    Write-Host "Ошибка применения обновления: $_" -ForegroundColor Red
    Read-Host 'Enter для выхода' | Out-Null
}
'@ | Set-Content -LiteralPath $helperPath -Encoding UTF8
        Start-Process powershell.exe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$helperPath`" -root `"$root`" -oldPid $PID -version $($m.version)"
        exit 0
    } catch { Write-Host "Ошибка обновления апдейтера: $_" -ForegroundColor Red }
}
function Show-Menu {
    Write-Host "`n====== ModSync Player ======" -ForegroundColor Cyan
    Write-Host '1. Проверить обновления'
    Write-Host '2. Проверить установку'
    Write-Host '3. История обновлений'
    Write-Host '4. Исключения'
    Write-Host '5. О программе'
    Write-Host '0. Выход'
}
Find-Minecraft
Update-Launcher
while ($true) {
    Show-Menu
    $choice = Read-Host 'Выбери пункт'
    try {
        switch ($choice) {
            '1' {
                $manifest = Get-RemoteManifest
                if ($null -ne $manifest) {
                    Write-Host "Версия сборки: $($manifest.version); модов: $($manifest.mods.Count)" -ForegroundColor Cyan
                    $todo = @(Test-InstalledMods $manifest)
                    if ($todo.Count -eq 0) { Write-Host 'Сборка актуальна!' -ForegroundColor Green }
                    else {
                        $confirm = Read-Host "Установить обновления ($($todo.Count))? (Д/Н)"
                        if ($confirm -match '^(д|да|y|yes)$') {
                            $success = 0; $failed = 0
                            foreach ($mod in $todo) { if (Download-Mod $mod) { $success++ } else { $failed++ } }
                            Write-Host "Итог: установлено $success, ошибок $failed" -ForegroundColor Cyan
                        } else { Write-Host 'Установка отменена.' -ForegroundColor Yellow }
                    }
                }
                Pause-Menu
            }
            '2' { $null = @(Test-InstalledMods); Pause-Menu }
            '3' {
                $log = Join-Path $settings.minecraftPath 'ModSync\updates.log'
                if (Test-Path -LiteralPath $log -PathType Leaf) { Get-Content -LiteralPath $log -Encoding UTF8 } else { Write-Host 'История пока пуста.' }
                Pause-Menu
            }
            '4' {
                $path = Join-Path $settings.minecraftPath 'ModSync\exclude.txt'
                New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force | Out-Null
                $excluded = @()
                if (Test-Path -LiteralPath $path) { $excluded = @(Get-Content -LiteralPath $path -Encoding UTF8 | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) }
                Write-Host 'Исключения:' -ForegroundColor Cyan
                if ($excluded.Count) { $excluded } else { Write-Host 'Список пуст.' }
                $action = Read-Host '1 - Добавить, 2 - Удалить, Enter - Назад'
                if ($action -eq '1') {
                    $name = (Read-Host 'Точное имя файла мода').Trim()
                    if ($name -and $excluded -notcontains $name) { Add-Content -LiteralPath $path -Value $name -Encoding UTF8; Write-Host 'Добавлено.' }
                } elseif ($action -eq '2') {
                    $name = (Read-Host 'Имя файла для удаления').Trim()
                    if ($excluded -contains $name) {
                        $remaining = @($excluded | Where-Object { $_ -ne $name })
                        Set-Content -LiteralPath $path -Value $remaining -Encoding UTF8
                        Write-Host 'Удалено.'
                    }
                }
                Pause-Menu
            }
            '5' { Write-Host "ModSync Player`nВерсия: $($settings.updaterVersion)`nMinecraft: $($settings.minecraftPath)"; Pause-Menu }
            '0' { exit 0 }
            default { Write-Host 'Неизвестный пункт.' -ForegroundColor Yellow; Pause-Menu }
        }
    } catch { Write-Host "Ошибка: $_" -ForegroundColor Red; Pause-Menu }
}
