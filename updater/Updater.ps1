$ErrorActionPreference = "Stop"
$root = $PSScriptRoot

$settingsFile = Join-Path $root "settings.json"
$exclusionsFile = Join-Path $root "exclusions.json"

try {
    $settings = Get-Content -LiteralPath $settingsFile -Raw -Encoding UTF8 |
        ConvertFrom-Json
}
catch {
    Write-Host "Ошибка чтения settings.json" -ForegroundColor Red
    Read-Host "Нажми Enter для выхода"
    exit 1
}

function Save-Settings {
    $settings | ConvertTo-Json -Depth 10 |
        Set-Content -LiteralPath $settingsFile -Encoding UTF8
}

function Find-Minecraft {
    if ($settings.minecraftPath -and
        (Test-Path -LiteralPath $settings.minecraftPath -PathType Container)) {
        return
    }

    $defaultPath = Join-Path $env:APPDATA ".minecraft"

    if (Test-Path -LiteralPath $defaultPath -PathType Container) {
        Write-Host "Найдена папка: $defaultPath" -ForegroundColor Green
        $answer = Read-Host "Использовать её? (Д/н)"

        if ($answer -match '^(д|да|y|yes)?$') {
            $settings.minecraftPath = $defaultPath
            Save-Settings
            return
        }
    }

    while ($true) {
        $path = Read-Host "Введи полный путь к папке .minecraft"

        if (Test-Path -LiteralPath $path -PathType Container) {
            $settings.minecraftPath = $path
            Save-Settings
            return
        }

        Write-Host "Папка не найдена. Попробуй ещё раз." -ForegroundColor Yellow
    }
}

function Pause-Menu {
    Read-Host "Нажми Enter для продолжения"
}

function Get-RemoteManifest {
    $url = "https://raw.githubusercontent.com/$($settings.owner)/$($settings.repo)/$($settings.branch)/$($settings.manifestPath)"

    try {
        $manifest = Invoke-RestMethod -Uri $url -TimeoutSec 30
        Write-Host "Связь с GitHub установлена!" -ForegroundColor Green
        return $manifest
    }
    catch {
        Write-Host "Не удалось загрузить manifest.json." -ForegroundColor Yellow
        Write-Host "Проверь интернет или наличие манифеста на GitHub."
        return $null
    }
}
function Get-ModUrl {
    param ($mod)

    return "https://raw.githubusercontent.com/$($settings.owner)/$($settings.repo)/$($settings.branch)/$($mod.url)"
}
function Download-Mod {
    param ($mod)

    $url = Get-ModUrl $mod
    $fileName = [System.IO.Path]::GetFileName(([uri]$url).AbsolutePath)

    $tempDir = Join-Path $env:TEMP "ModSync"
    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null

    $tempFile = Join-Path $tempDir $fileName

    try {
        Write-Host "Скачивание: $fileName" -ForegroundColor Cyan

        Invoke-WebRequest -Uri $url -OutFile $tempFile -UseBasicParsing -ErrorAction Stop
        $actualHash = (Get-FileHash -Path $tempFile -Algorithm SHA256).Hash
        if ($actualHash -ne $mod.sha256) {
    Write-Host "Ошибка: SHA256 не совпадает!" -ForegroundColor Red
    Remove-Item -LiteralPath $tempFile -Force
    return
}

Write-Host "SHA256 совпадает!" -ForegroundColor Green

Write-Host "SHA256 скачанного файла: $actualHash" -ForegroundColor Cyan

        Write-Host "Файл скачан!" -ForegroundColor Green
        $modsPath = Join-Path $settings.minecraftPath "mods"
$destination = Join-Path $modsPath $mod.fileName

if (Test-Path -LiteralPath $destination -PathType Leaf) {
    $backupDir = Join-Path $settings.minecraftPath "ModSync\backups"
    New-Item -ItemType Directory -Path $backupDir -Force | Out-Null

    $backup = Join-Path $backupDir "$($mod.fileName).bak"

    Copy-Item -LiteralPath $destination -Destination $backup -Force -ErrorAction Stop

    Write-Host "Резервная копия: $backup" -ForegroundColor Yellow
}

Move-Item -LiteralPath $tempFile -Destination $destination -Force -ErrorAction Stop

Write-Host "Мод установлен: $($mod.fileName)" -ForegroundColor Green
$logDir = Join-Path $settings.minecraftPath "ModSync"
$logPath = Join-Path $logDir "updates.log"

New-Item -ItemType Directory -Path $logDir -Force | Out-Null

$logEntry = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') | Установлен: $($mod.fileName)"
Add-Content -LiteralPath $logPath -Value $logEntry -Encoding UTF8
        Write-Host "Путь: $tempFile"
    }
    catch {
        Write-Host "Ошибка скачивания: $($_.Exception.Message)" -ForegroundColor Red
    }
}
function Test-InstalledMods {
    param ($manifest)

    if ($null -eq $manifest) {
        $manifest = Get-RemoteManifest
    }
    if ($null -eq $manifest) {
        return
    }

    $modsPath = Join-Path $settings.minecraftPath "mods"
    $modsToUpdate = @()

    $excludePath = Join-Path $settings.minecraftPath "ModSync\exclude.txt"
$excludedMods = @()

if (Test-Path -LiteralPath $excludePath) {
    $excludedMods = Get-Content -LiteralPath $excludePath |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
}

foreach ($mod in $manifest.mods) {
    if ($excludedMods -contains $mod.fileName) {
        Write-Host "[ИСКЛЮЧЁН] $($mod.fileName)" -ForegroundColor DarkGray
        continue
    }
        $file = Join-Path $modsPath $mod.fileName

        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
            Write-Host "[НЕТ] $($mod.fileName)" -ForegroundColor Yellow
            $modsToUpdate += $mod
        }
        else {
            $hash = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash

            if ($hash -eq $mod.sha256) {
                Write-Host "[OK] $($mod.fileName)" -ForegroundColor Green
            }
            else {
                Write-Host "[ИЗМЕНЁН] $($mod.fileName)" -ForegroundColor Red
                $modsToUpdate += $mod
            }
        }
    }

    Write-Host "Требуют обновления: $($modsToUpdate.Count)" -ForegroundColor Cyan
    return $modsToUpdate
}
function Show-Menu {
    Clear-Host
    Write-Host "==============================" -ForegroundColor Cyan
    Write-Host "       ModSync Player" -ForegroundColor Cyan
    Write-Host "==============================" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "1. Проверить обновления"
    Write-Host "2. Проверить установку"
    Write-Host "3. История обновлений"
    Write-Host "4. Исключения"
    Write-Host "5. О программе"
    Write-Host "0. Выход"
    Write-Host ""
}

Find-Minecraft

while ($true) {
    Show-Menu
    $choice = Read-Host "Выбери пункт"

    switch ($choice) {
        "1" {
    $remoteManifest = Get-RemoteManifest

    if ($null -ne $remoteManifest) {
        Write-Host "Манифест успешно загружен!" -ForegroundColor Green
        Write-Host "Версия сборки: $($remoteManifest.version)" -ForegroundColor Cyan
        Write-Host "Количество модов: $($remoteManifest.mods.Count)"
        Write-Host ""
        Write-Host "Проверка состояния модов..." -ForegroundColor Cyan

        $modsToUpdate = @(Test-InstalledMods $remoteManifest)

        if ($modsToUpdate.Count -eq 0) {
            Write-Host "Сборка актуальна!" -ForegroundColor Green
        }
        else {
            Write-Host ""
            Write-Host "Доступны обновления: $($modsToUpdate.Count)" -ForegroundColor Yellow
            Write-Host "Список модов для установки:" -ForegroundColor Cyan

            foreach ($mod in $modsToUpdate) {
                Write-Host "- $($mod.fileName)"
            }

            Write-Host ""
            $confirm = Read-Host "Установить обновления? (Д/Н)"

            if ($confirm -match '^[Дд]$') {
                foreach ($mod in $modsToUpdate) {
                    Download-Mod $mod
                }
            }
            else {
                Write-Host "Установка отменена." -ForegroundColor Yellow
            }
        }
    }

    Pause-Menu
}
        "2" {
            Test-InstalledMods
            Pause-Menu
        }"3" {
    $logPath = Join-Path $settings.minecraftPath "ModSync\updates.log"

    Write-Host "`nИстория обновлений" -ForegroundColor Cyan
    Write-Host "------------------------------"

    if (Test-Path -LiteralPath $logPath -PathType Leaf) {
        Get-Content -LiteralPath $logPath
    }
    else {
        Write-Host "История пока пуста." -ForegroundColor Yellow
    }

    Pause-Menu
}
                "4" {
            $excludePath = Join-Path $settings.minecraftPath "ModSync\exclude.txt"
            $excludeDir = Split-Path -Parent $excludePath

            New-Item -ItemType Directory -Path $excludeDir -Force | Out-Null

            Write-Host "`nИсключения ModSync" -ForegroundColor Cyan
            Write-Host "------------------------------"

            if (Test-Path -LiteralPath $excludePath) {
                $excludedMods = @(Get-Content -LiteralPath $excludePath)
            }
            else {
                $excludedMods = @()
            }

            if ($excludedMods.Count -gt 0) {
                $excludedMods
            }
            else {
                Write-Host "Список исключений пуст."
            }

$action = Read-Host "`n1 - Добавить исключение, 2 - Удалить исключение, Enter - Назад"

if ($action -eq "1") {
    $fileName = Read-Host "Введи точное имя файла мода"
    if (-not [string]::IsNullOrWhiteSpace($fileName)) {
        if ($excludedMods -notcontains $fileName) {
            Add-Content -LiteralPath $excludePath -Value $fileName -Encoding UTF8
            Write-Host "Мод добавлен в исключения." -ForegroundColor Green
        }
        else {
            Write-Host "Этот мод уже в исключениях." -ForegroundColor Yellow
        }
    }
}
elseif ($action -eq "2") {
    $fileName = Read-Host "Введи точное имя файла мода для удаления"
    if ($excludedMods -contains $fileName) {
        $excludedMods = @($excludedMods | Where-Object { $_ -ne $fileName })
        Set-Content -LiteralPath $excludePath -Value $excludedMods -Encoding UTF8
        Write-Host "Мод удалён из исключений." -ForegroundColor Green
    }
    else {
        Write-Host "Такого мода нет в исключениях." -ForegroundColor Yellow
    }
}

Pause-Menu
}
        "0" {
            exit 0
        }
        "5" {
    Clear-Host
    Write-Host "================================" -ForegroundColor Cyan
    Write-Host "          ModSync Player" -ForegroundColor Cyan
    Write-Host "================================" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "Версия программы: $($settings.updaterVersion)"
    Write-Host "Minecraft: $($settings.minecraftPath)"
    Write-Host ""
    Write-Host "Возможности:" -ForegroundColor Yellow
    Write-Host "- Проверка обновлений модов"
    Write-Host "- Проверка целостности файлов SHA256"
    Write-Host "- Автоматическая установка модов"
    Write-Host "- Создание резервных копий"
    Write-Host "- История обновлений"
    Write-Host "- Список исключений"
    Write-Host ""
    Write-Host "ModSync Player - обновление модов Minecraft Forge."
    Write-Host ""
    Pause-Menu
}
        default {
            Write-Host "Этот раздел пока не подключён." -ForegroundColor Yellow
            Pause-Menu
        }
    }
}



