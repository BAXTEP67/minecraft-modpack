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
    $url = "https://api.github.com/repos/BAXTEP67/minecraft-modpack/contents/manifest.json?ref=main"

    $headers = @{
        Accept = "application/vnd.github.raw+json"
        "User-Agent" = "ModSync"
        "Cache-Control" = "no-cache"
    }

    $manifest = Invoke-RestMethod -Uri $url -Headers $headers -ErrorAction Stop

    return $manifest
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
function Get-Exclusions {
    $path = Join-Path $settings.minecraftPath 'ModSync\exclude.txt'
    if (Test-Path -LiteralPath $path -PathType Leaf) {
        Get-Content -LiteralPath $path -Encoding UTF8 | ForEach-Object { $_.Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    }
}
function Save-InstalledVersion($version) {
    $dir = Join-Path $settings.minecraftPath 'ModSync'
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $path = Join-Path $dir 'installed-version.txt'
    $temp = Join-Path $dir ([guid]::NewGuid().ToString('N') + '.tmp')
    try {
        Set-Content -LiteralPath $temp -Value $version -Encoding UTF8
        Move-Item -LiteralPath $temp -Destination $path -Force
    } finally { Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue }
    Write-UpdateLog "Версия сборки: $version"
}
function Download-Mod($mod, $journal) {
    $tempFile = $null
    try {
        Assert-Mod $mod
        $modsPath = Join-Path $settings.minecraftPath 'mods'
        $backupDir = Join-Path $settings.minecraftPath 'ModSync\backups'
        New-Item -ItemType Directory -Path $modsPath -Force | Out-Null
        $destination = Join-Path $modsPath $mod.fileName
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
        $backup = $null
        if (Test-Path -LiteralPath $destination -PathType Leaf) {
            New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
            $backup = Join-Path $backupDir "$($mod.fileName).$(Get-Date -Format 'yyyyMMdd-HHmmss-fff').bak"
            Copy-Item -LiteralPath $destination -Destination $backup -ErrorAction Stop
            Write-Host 'Резервная копия создана.' -ForegroundColor Yellow
        }
        # Записываем состояние до изменения файла, чтобы откатить и текущий мод.
        $journal.Add([pscustomobject]@{ Destination = $destination; Backup = $backup; FileName = $mod.fileName })
        Move-Item -LiteralPath $tempFile -Destination $destination -Force -ErrorAction Stop
        if ((Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash -ne $mod.sha256) { throw 'Проверка установленного файла не пройдена.' }
        Write-Host "Мод установлен: $($mod.fileName)" -ForegroundColor Green
        Write-UpdateLog "Установлен: $($mod.fileName)"
        return $true
    } catch {
        Write-Host "Ошибка установки $($mod.fileName): $_" -ForegroundColor Red
        Write-UpdateLog "Ошибка: $($mod.fileName) | $_"
        return $false
    } finally {
        if ($tempFile) { Remove-Item -LiteralPath $tempFile -Force -ErrorAction SilentlyContinue }
    }
}
function Undo-Build($journal) {
    $ok = $true
    for ($i = $journal.Count - 1; $i -ge 0; $i--) {
        $entry = $journal[$i]
        try {
            if ($entry.Backup) { Copy-Item -LiteralPath $entry.Backup -Destination $entry.Destination -Force -ErrorAction Stop }
            elseif (Test-Path -LiteralPath $entry.Destination -PathType Leaf) { Remove-Item -LiteralPath $entry.Destination -Force -ErrorAction Stop }
            Write-Host "Восстановлено: $($entry.FileName)" -ForegroundColor Yellow
            Write-UpdateLog "Откат: $($entry.FileName)"
        } catch {
            $ok = $false
            Write-Host "Ошибка отката: $($_). Бэкап: $($entry.Backup)" -ForegroundColor Red
            Write-UpdateLog "Ошибка отката: $($entry.FileName) | $_"
        }
    }
    return $ok
}
function Test-InstalledMods($manifest) {
    if ($null -eq $manifest) { $manifest = Get-RemoteManifest }
    if ($null -eq $manifest) { return }
    $modsPath = Join-Path $settings.minecraftPath 'mods'
    $excluded = @(Get-Exclusions)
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
function Remove-ObsoleteMods($manifest) {
    $modsPath = Join-Path $settings.minecraftPath 'mods'
    $syncDir = Join-Path $settings.minecraftPath 'ModSync'
    $backupDir = Join-Path $syncDir 'backups'
    $listFile = Join-Path $syncDir 'installed-mods.json'
    $excluded = @(Get-Exclusions)

    if ($null -eq $manifest -or $null -eq $manifest.mods) {
        throw 'Некорректный манифест.'
    }

    $current = @($manifest.mods | ForEach-Object {
        $_.fileName
    })

    if ($current.Count -eq 0) {
        throw 'Список модов пуст.'
    }

    # Старые моды, которые уже были удалены из сборки
    $previous = @(
        'radio-1.0.jar'
        'visceral-1.20.1-1.1.2-simple.jar'
        'radio-1.1.jar'
    )

    # Загружаем список предыдущей сборки
    if (Test-Path -LiteralPath $listFile) {
        $saved = Get-Content -LiteralPath $listFile -Raw -Encoding UTF8 |
            ConvertFrom-Json

        $previous += @($saved)
    }

    foreach ($name in ($previous | Select-Object -Unique)) {
        if (-not $name -or
            $name -match '[\\/:*?"<>|]' -or
            -not $name.EndsWith('.jar')) {
            continue
        }

        if ($current -contains $name -or
            $excluded -contains $name) {
            continue
        }

        $file = Join-Path $modsPath $name

        if (Test-Path -LiteralPath $file -PathType Leaf) {
            New-Item -ItemType Directory -Path $backupDir -Force |
                Out-Null

            $backup = Join-Path $backupDir "$name.$(Get-Date -Format 'yyyyMMdd-HHmmss-fff').bak"

            Move-Item -LiteralPath $file -Destination $backup -ErrorAction Stop

            Write-Host "[УДАЛЁН] $name -> backups" -ForegroundColor Yellow
            Write-UpdateLog "Удалён из сборки: $name"

            Remove-OldBackups $backupDir $name
        }
    }

    # Сохраняем состав текущей сборки
    New-Item -ItemType Directory -Path $syncDir -Force |
        Out-Null

    ConvertTo-Json -InputObject $current |
        Set-Content -LiteralPath $listFile -Encoding UTF8
}
function Install-Build($manifest, $todo) {
    $journal = New-Object 'System.Collections.Generic.List[object]'
    try {
        foreach ($mod in $todo) {
            if (-not (Download-Mod $mod $journal)) { throw "Не удалось установить $($mod.fileName)" }
        }
        # Версия относится к модам манифеста с учётом исключений.
        $remaining = @(Test-InstalledMods $manifest)
        if ($remaining.Count -gt 0) { throw 'Итоговая проверка сборки не пройдена.' }
        Remove-ObsoleteMods $manifest
        Save-InstalledVersion $manifest.version
    } catch {
        Write-Host "Обновление не завершено: $_" -ForegroundColor Red
        if (Undo-Build $journal) { Write-Host 'Изменения отменены.' -ForegroundColor Yellow }
        else { Write-Host 'Откат выполнен не полностью. Проверь папку ModSync\backups.' -ForegroundColor Red }
        return
    }
    foreach ($entry in $journal) {
        if ($entry.Backup) { Remove-OldBackups (Split-Path -Parent $entry.Backup) $entry.FileName }
    }
    Write-Host "Сборка $($manifest.version) установлена." -ForegroundColor Green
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
                    if ($todo.Count -eq 0) {
    Remove-ObsoleteMods $manifest
    Save-InstalledVersion $manifest.version
                        Write-Host 'Сборка актуальна (с учётом исключений)!' -ForegroundColor Green
                    } else {
                        $confirm = Read-Host "Установить обновления ($($todo.Count))? (Д/Н)"
                        if ($confirm -match '^(д|да|y|yes)$') { Install-Build $manifest $todo }
                        else { Write-Host 'Установка отменена.' -ForegroundColor Yellow }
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
                $excluded = @(Get-Exclusions)
                Write-Host 'Исключения:' -ForegroundColor Cyan
                if ($excluded.Count) { $excluded } else { Write-Host 'Список пуст.' }
                $action = Read-Host '1 - Добавить, 2 - Удалить, Enter - Назад'
                if ($action -eq '1') {
                    $name = (Read-Host 'Точное имя файла мода').Trim()
                    if ($name -and $excluded -notcontains $name) {
                        @($excluded) + @($name) | Set-Content -LiteralPath $path -Encoding UTF8
                        Write-Host 'Добавлено.'
                    }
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
            '5' {
                $versionFile = Join-Path $settings.minecraftPath 'ModSync\installed-version.txt'
                $installedVersion = 'Не определена'
                if (Test-Path -LiteralPath $versionFile -PathType Leaf) { $installedVersion = (Get-Content -LiteralPath $versionFile -Raw -Encoding UTF8).Trim() }
                Write-Host "ModSync Player`nВерсия апдейтера: $($settings.updaterVersion)`nВерсия сборки: $installedVersion`nMinecraft: $($settings.minecraftPath)"
                Pause-Menu
            }
            '0' { exit 0 }
            default { Write-Host 'Неизвестный пункт.' -ForegroundColor Yellow; Pause-Menu }
        }
    } catch { Write-Host "Ошибка: $_" -ForegroundColor Red; Pause-Menu }
}
