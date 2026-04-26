$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    $OutputEncoding = [System.Text.Encoding]::UTF8
} catch {
}

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$ConfigPath = Join-Path $ScriptDir "config.local.json"

$EnvBotToken = [Environment]::GetEnvironmentVariable("BOT_TOKEN")
$EnvAdminChatId = [Environment]::GetEnvironmentVariable("ADMIN_CHAT_ID")

if ($EnvBotToken -and $EnvAdminChatId) {
    $Config = [pscustomobject]@{
        botToken = $EnvBotToken
        adminChatId = $EnvAdminChatId
    }
} elseif (Test-Path -LiteralPath $ConfigPath) {
    $Config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
} else {
    throw "Нет настроек. Добавь BOT_TOKEN и ADMIN_CHAT_ID на хосте или создай config.local.json."
}
$BaseUri = "https://api.telegram.org/bot$($Config.botToken)"

function Invoke-TelegramCheck {
    param(
        [Parameter(Mandatory=$true)][string]$Method,
        [hashtable]$Body = @{}
    )

    $jsonBody = $Body | ConvertTo-Json -Depth 20 -Compress
    $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($jsonBody)
    return Invoke-RestMethod -Uri "$BaseUri/$Method" -Method Post -Body $bodyBytes -ContentType "application/json; charset=utf-8" -TimeoutSec 30
}

Write-Host "Проверяю токен..."
$me = Invoke-TelegramCheck -Method "getMe"
if (-not $me.ok) {
    throw "Telegram не принял токен"
}
Write-Host ("OK: бот @{0}" -f $me.result.username)

Write-Host "Проверяю webhook..."
$webhook = Invoke-TelegramCheck -Method "getWebhookInfo"
if ($webhook.ok) {
    if ($webhook.result.url) {
        Write-Host ("Внимание: сейчас включен webhook: {0}" -f $webhook.result.url)
        Write-Host "bot.ps1 при запуске попробует отключить webhook и перейти на long polling."
    } else {
        Write-Host "OK: webhook не включен"
    }
    Write-Host ("Ожидающих обновлений: {0}" -f $webhook.result.pending_update_count)
    if ($webhook.result.last_error_message) {
        Write-Host ("Последняя ошибка Telegram: {0}" -f $webhook.result.last_error_message)
    }
}

Write-Host "Проверяю админ-чат..."
try {
    $chat = Invoke-TelegramCheck -Method "getChat" -Body @{ chat_id = [int64]$Config.adminChatId }
    if ($chat.ok) {
        if ($chat.result.title) {
            Write-Host ("OK: админ-чат найден: {0}" -f $chat.result.title)
        } else {
            Write-Host ("OK: админ-чат найден: {0}" -f $chat.result.id)
        }
    }
} catch {
    Write-Host "Не получилось открыть админ-чат."
    Write-Host "Проверь, что бот добавлен в этот чат и не удален из него."
    Write-Host ("Деталь: {0}" -f $_.Exception.Message)
}

Write-Host ""
Write-Host "Проверка завершена. Если все OK, запускай start-bot.cmd и держи окно открытым."
