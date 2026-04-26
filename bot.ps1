param(
    [switch]$SelfTest
)

$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    $OutputEncoding = [System.Text.Encoding]::UTF8
} catch {
    # Console encoding is best-effort only.
}

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$ConfigPath = Join-Path $ScriptDir "config.local.json"
$StorePath = Join-Path $ScriptDir "requests.json"
$LogPath = Join-Path $ScriptDir "bot.log"

$EnvBotToken = [Environment]::GetEnvironmentVariable("BOT_TOKEN")
$EnvAdminChatId = [Environment]::GetEnvironmentVariable("ADMIN_CHAT_ID")

if ($EnvBotToken -and $EnvAdminChatId) {
    $Config = [pscustomobject]@{
        botToken = $EnvBotToken
        adminChatId = $EnvAdminChatId
    }
} elseif (-not (Test-Path -LiteralPath $ConfigPath)) {
    if ($SelfTest) {
        $Config = [pscustomobject]@{
            botToken = "SELF_TEST_TOKEN"
            adminChatId = "-1001234567890"
        }
    } else {
        throw "Нет настроек бота. На хосте добавь переменные BOT_TOKEN и ADMIN_CHAT_ID или создай config.local.json рядом с bot.ps1."
    }
} else {
    $Config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
}
if (-not $Config.botToken -or -not $Config.adminChatId) {
    throw "Нужны botToken/adminChatId в config.local.json или BOT_TOKEN/ADMIN_CHAT_ID в переменных окружения."
}

$script:BotToken = [string]$Config.botToken
$script:AdminChatId = [int64]$Config.adminChatId
$script:Sessions = @{}
$script:PendingRejects = @{}

function HtmlEscape {
    param([AllowNull()][object]$Text)
    if ($null -eq $Text) { return "" }
    return [System.Net.WebUtility]::HtmlEncode([string]$Text)
}

function Get-Prop {
    param(
        [AllowNull()][object]$Object,
        [Parameter(Mandatory=$true)][string]$Name
    )

    if ($null -eq $Object) { return $null }
    if ($Object.PSObject.Properties.Name -contains $Name) {
        return $Object.$Name
    }
    return $null
}

function Set-ObjectProperty {
    param(
        [Parameter(Mandatory=$true)][object]$Object,
        [Parameter(Mandatory=$true)][string]$Name,
        [AllowNull()][object]$Value
    )

    if ($Object.PSObject.Properties.Name -contains $Name) {
        $Object.$Name = $Value
    } else {
        $Object | Add-Member -MemberType NoteProperty -Name $Name -Value $Value -Force
    }
}

function ConvertTo-JsonCompact {
    param(
        [Parameter(Mandatory=$true)][object]$Value,
        [int]$Depth = 20
    )
    return ($Value | ConvertTo-Json -Depth $Depth -Compress)
}

function Write-Log {
    param([Parameter(Mandatory=$true)][string]$Message)

    $line = "{0} {1}" -f (Get-Date).ToString("s"), $Message
    Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8
}

function Invoke-Telegram {
    param(
        [Parameter(Mandatory=$true)][string]$Method,
        [hashtable]$Body = @{}
    )

    $uri = "https://api.telegram.org/bot$script:BotToken/$Method"
    try {
        $jsonBody = $Body | ConvertTo-Json -Depth 40 -Compress
        $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($jsonBody)
        return Invoke-RestMethod -Uri $uri -Method Post -Body $bodyBytes -ContentType "application/json; charset=utf-8" -TimeoutSec 80
    } catch {
        $message = "Telegram API error in {0}: {1}" -f $Method, $_.Exception.Message
        if ($_.ErrorDetails -and $_.ErrorDetails.Message) {
            $message = "{0}; details: {1}" -f $message, $_.ErrorDetails.Message
        }
        Write-Host $message
        Write-Log $message
        return $null
    }
}

function Send-Text {
    param(
        [Parameter(Mandatory=$true)][Int64]$ChatId,
        [Parameter(Mandatory=$true)][string]$Text,
        [object]$ReplyMarkup,
        [string]$ParseMode
    )

    $body = @{
        chat_id = $ChatId
        text = $Text
        disable_web_page_preview = $true
    }

    if ($ReplyMarkup) { $body.reply_markup = $ReplyMarkup }
    if ($ParseMode) { $body.parse_mode = $ParseMode }

    return Invoke-Telegram -Method "sendMessage" -Body $body
}

function Answer-Callback {
    param(
        [Parameter(Mandatory=$true)][string]$CallbackId,
        [string]$Text = ""
    )

    $body = @{ callback_query_id = $CallbackId }
    if ($Text) { $body.text = $Text }
    [void](Invoke-Telegram -Method "answerCallbackQuery" -Body $body)
}

function New-EmptyStore {
    return [ordered]@{
        nextId = 1
        requests = @()
    }
}

function Load-Store {
    if (-not (Test-Path -LiteralPath $StorePath)) {
        return New-EmptyStore
    }

    $raw = Get-Content -LiteralPath $StorePath -Raw -Encoding UTF8
    if ([string]::IsNullOrWhiteSpace($raw)) {
        return New-EmptyStore
    }

    $store = $raw | ConvertFrom-Json
    if ($null -eq (Get-Prop $store "nextId")) {
        $store | Add-Member -MemberType NoteProperty -Name nextId -Value 1 -Force
    }
    if ($null -eq (Get-Prop $store "requests")) {
        $store | Add-Member -MemberType NoteProperty -Name requests -Value @() -Force
    }

    return $store
}

function Save-Store {
    param([Parameter(Mandatory=$true)][object]$Store)
    $json = $Store | ConvertTo-Json -Depth 40
    Set-Content -LiteralPath $StorePath -Value $json -Encoding UTF8
}

function Add-Request {
    param([Parameter(Mandatory=$true)][hashtable]$Request)

    $store = Load-Store
    $requestId = [int]$store.nextId
    $store.nextId = $requestId + 1
    $Request.id = $requestId

    $requests = @($store.requests)
    $requests += $Request
    $store.requests = $requests
    Save-Store -Store $store

    return $requestId
}

function Find-Request {
    param([Parameter(Mandatory=$true)][int]$RequestId)

    $store = Load-Store
    $requests = @($store.requests)
    for ($i = 0; $i -lt $requests.Count; $i++) {
        if ([int]$requests[$i].id -eq $RequestId) {
            return @{
                Store = $store
                Requests = $requests
                Request = $requests[$i]
                Index = $i
            }
        }
    }

    return $null
}

function Set-RequestAdminMessage {
    param(
        [Parameter(Mandatory=$true)][int]$RequestId,
        [Parameter(Mandatory=$true)][int]$MessageId
    )

    $found = Find-Request -RequestId $RequestId
    if ($null -eq $found) { return $null }

    Set-ObjectProperty -Object $found.Request -Name "adminMessageId" -Value $MessageId
    Set-ObjectProperty -Object $found.Request -Name "updatedAt" -Value (Get-Date).ToString("s")
    $found.Requests[$found.Index] = $found.Request
    $found.Store.requests = $found.Requests
    Save-Store -Store $found.Store
    return $found.Request
}

function Set-RequestStatus {
    param(
        [Parameter(Mandatory=$true)][int]$RequestId,
        [Parameter(Mandatory=$true)][string]$Status,
        [Parameter(Mandatory=$true)][object]$AdminUser
    )

    $found = Find-Request -RequestId $RequestId
    if ($null -eq $found) { return $null }

    Set-ObjectProperty -Object $found.Request -Name "status" -Value $Status
    Set-ObjectProperty -Object $found.Request -Name "statusChangedAt" -Value (Get-Date).ToString("s")
    Set-ObjectProperty -Object $found.Request -Name "statusChangedBy" -Value (New-UserInfo -User $AdminUser)
    Set-ObjectProperty -Object $found.Request -Name "updatedAt" -Value (Get-Date).ToString("s")

    $found.Requests[$found.Index] = $found.Request
    $found.Store.requests = $found.Requests
    Save-Store -Store $found.Store
    return $found.Request
}

function Set-RequestRejectionReason {
    param(
        [Parameter(Mandatory=$true)][int]$RequestId,
        [Parameter(Mandatory=$true)][string]$Reason,
        [Parameter(Mandatory=$true)][object]$AdminUser
    )

    $found = Find-Request -RequestId $RequestId
    if ($null -eq $found) { return $null }

    Set-ObjectProperty -Object $found.Request -Name "status" -Value "❌ Отклонена"
    Set-ObjectProperty -Object $found.Request -Name "rejectionReason" -Value $Reason
    Set-ObjectProperty -Object $found.Request -Name "statusChangedAt" -Value (Get-Date).ToString("s")
    Set-ObjectProperty -Object $found.Request -Name "statusChangedBy" -Value (New-UserInfo -User $AdminUser)
    Set-ObjectProperty -Object $found.Request -Name "updatedAt" -Value (Get-Date).ToString("s")

    $found.Requests[$found.Index] = $found.Request
    $found.Store.requests = $found.Requests
    Save-Store -Store $found.Store
    return $found.Request
}

function New-UserInfo {
    param([Parameter(Mandatory=$true)][object]$User)

    return [ordered]@{
        id = [int64](Get-Prop $User "id")
        username = [string](Get-Prop $User "username")
        firstName = [string](Get-Prop $User "first_name")
        lastName = [string](Get-Prop $User "last_name")
    }
}

function Format-UserInfo {
    param([Parameter(Mandatory=$true)][object]$UserInfo)

    $nameParts = @()
    if ($UserInfo.firstName) { $nameParts += $UserInfo.firstName }
    if ($UserInfo.lastName) { $nameParts += $UserInfo.lastName }
    $display = ($nameParts -join " ").Trim()
    if (-not $display) { $display = "Без имени" }

    if ($UserInfo.username) {
        return ("{0} (@{1}, ID: {2})" -f $display, $UserInfo.username, $UserInfo.id)
    }

    return ("{0} (ID: {1})" -f $display, $UserInfo.id)
}

function Get-TypeLabel {
    param([Parameter(Mandatory=$true)][string]$TypeKey)

    switch ($TypeKey) {
        "ban" { return "🔨 Бан" }
        "mute" { return "🔇 Мут" }
        default { return "🔨 Бан" }
    }
}

function Get-StatusLabel {
    param([Parameter(Mandatory=$true)][string]$StatusKey)

    switch ($StatusKey) {
        "approved" { return "✅ Принята" }
        "rejected_pending" { return "✍️ Ждет причину отказа" }
        "rejected" { return "❌ Отклонена" }
        default { return "🆕 Новая" }
    }
}

function Get-MessageText {
    param([Parameter(Mandatory=$true)][object]$Message)

    $text = Get-Prop $Message "text"
    if ($text) { return [string]$text }

    $caption = Get-Prop $Message "caption"
    if ($caption) { return [string]$caption }

    return ""
}

function Get-MessageKind {
    param([Parameter(Mandatory=$true)][object]$Message)

    if (Get-Prop $Message "photo") { return "📸 Фото" }
    if (Get-Prop $Message "video") { return "🎥 Видео" }
    return "Сообщение"
}

function Test-IsEvidenceMessage {
    param([Parameter(Mandatory=$true)][object]$Message)

    if (Get-Prop $Message "photo") { return $true }
    if (Get-Prop $Message "video") { return $true }
    return $false
}

function New-TypeKeyboard {
    return @{
        inline_keyboard = @(
            ,@(
                @{ text = "🔨 Бан"; callback_data = "type:ban" },
                @{ text = "🔇 Мут"; callback_data = "type:mute" }
            )
        )
    }
}

function New-DoneKeyboard {
    return @{
        inline_keyboard = @(
            ,@(
                @{ text = "✅ Готово"; callback_data = "finish" }
            )
        )
    }
}

function New-AdminKeyboard {
    param([Parameter(Mandatory=$true)][int]$RequestId)

    return @{
        inline_keyboard = @(
            ,@(
                @{ text = "✅ Принять"; callback_data = "status:$RequestId`:approved" },
                @{ text = "❌ Отклонить"; callback_data = "status:$RequestId`:rejected" }
            )
        )
    }
}

function New-ForceReplyMarkup {
    return @{
        force_reply = $true
        selective = $true
        input_field_placeholder = "Причина отказа"
    }
}

function New-AdminText {
    param([Parameter(Mandatory=$true)][object]$Request)

    $userText = Format-UserInfo -UserInfo $Request.user
    $evidenceCount = @($Request.evidence).Count
    $changedByLine = ""
    if ($Request.statusChangedBy) {
        $changedByLine = "`n👮 Решил: " + (HtmlEscape (Format-UserInfo -UserInfo $Request.statusChangedBy))
    }
    $rejectLine = ""
    if ($Request.rejectionReason) {
        $rejectLine = "`n❗ Причина отказа: " + (HtmlEscape $Request.rejectionReason)
    }

    return @"
🎮 <b>ReallyWorld-заявка #$($Request.id)</b>
📌 Статус: <b>$(HtmlEscape $Request.status)</b>
⚖️ Тип: $(HtmlEscape $Request.type)
👤 Ник нарушителя: <code>$(HtmlEscape $Request.target)</code>
📝 Причина: $(HtmlEscape $Request.reason)

🙋 Отправитель: $(HtmlEscape $userText)
📎 Доказательств: $evidenceCount
🕒 Создано: $(HtmlEscape $Request.createdAt)$changedByLine$rejectLine
"@
}

function Begin-Request {
    param(
        [Parameter(Mandatory=$true)][Int64]$ChatId,
        [Parameter(Mandatory=$true)][object]$From
    )

    $key = [string]$ChatId
    if ($script:Sessions.ContainsKey($key)) {
        $script:Sessions.Remove($key)
    }

    [void](Send-Text -ChatId $ChatId -Text "🎮 Привет! Выбери тип заявки на сервере ReallyWorld:" -ReplyMarkup (New-TypeKeyboard))
}

function Cancel-Request {
    param([Parameter(Mandatory=$true)][Int64]$ChatId)

    $key = [string]$ChatId
    if ($script:Sessions.ContainsKey($key)) {
        $script:Sessions.Remove($key)
        [void](Send-Text -ChatId $ChatId -Text "❌ Заявка отменена. Чтобы начать новую, отправь /new.")
    } else {
        [void](Send-Text -ChatId $ChatId -Text "ℹ️ Активной заявки нет. Чтобы начать, отправь /new.")
    }
}

function Submit-Request {
    param(
        [Parameter(Mandatory=$true)][Int64]$ChatId,
        [Parameter(Mandatory=$true)][object]$From
    )

    $key = [string]$ChatId
    if (-not $script:Sessions.ContainsKey($key)) {
        [void](Send-Text -ChatId $ChatId -Text "ℹ️ Активной заявки нет. Чтобы начать, отправь /new.")
        return
    }

    $session = $script:Sessions[$key]
    if ($session.step -ne "evidence") {
        [void](Send-Text -ChatId $ChatId -Text "⚠️ Заявка еще не заполнена. Следуй подсказкам бота.")
        return
    }

    $evidence = @($session.evidence)
    if ($evidence.Count -lt 1) {
        [void](Send-Text -ChatId $ChatId -Text "📸 Отправь хотя бы одно доказательство фото или видео, а потом нажми «✅ Готово»." -ReplyMarkup (New-DoneKeyboard))
        return
    }

    $request = [ordered]@{
        id = 0
        status = "🆕 Новая"
        type = [string]$session.typeLabel
        target = [string]$session.target
        reason = [string]$session.reason
        user = (New-UserInfo -User $session.user)
        evidence = $evidence
        rejectionReason = $null
        adminMessageId = $null
        createdAt = (Get-Date).ToString("s")
        updatedAt = (Get-Date).ToString("s")
        statusChangedAt = $null
        statusChangedBy = $null
    }

    $requestId = Add-Request -Request $request
    $request.id = $requestId

    $adminMessage = Send-Text -ChatId $script:AdminChatId -Text (New-AdminText -Request $request) -ReplyMarkup (New-AdminKeyboard -RequestId $requestId) -ParseMode "HTML"
    if ($adminMessage -and $adminMessage.ok -and $adminMessage.result.message_id) {
        [void](Set-RequestAdminMessage -RequestId $requestId -MessageId ([int]$adminMessage.result.message_id))
    }

    foreach ($item in $evidence) {
        $copyBody = @{
            chat_id = $script:AdminChatId
            from_chat_id = [int64]$item.chatId
            message_id = [int]$item.messageId
        }
        $copyResult = Invoke-Telegram -Method "copyMessage" -Body $copyBody
        if (-not $copyResult -or -not $copyResult.ok) {
            [void](Send-Text -ChatId $script:AdminChatId -Text ("⚠️ Не получилось переслать доказательство из заявки #{0}: {1}" -f $requestId, $item.kind))
        }
    }

    $script:Sessions.Remove($key)
    [void](Send-Text -ChatId $ChatId -Text ("✅ Заявка #{0} отправлена в админ-чат. Ожидай решения администрации." -f $requestId))
}

function Handle-AdminMessage {
    param([Parameter(Mandatory=$true)][object]$Message)

    $from = Get-Prop $Message "from"
    if ($null -eq $from) { return }

    $adminKey = [string](Get-Prop $from "id")
    if (-not $script:PendingRejects.ContainsKey($adminKey)) { return }

    $text = Get-MessageText -Message $Message
    if ([string]::IsNullOrWhiteSpace($text)) {
        [void](Send-Text -ChatId $script:AdminChatId -Text "⚠️ Причину отказа нужно написать текстом.")
        return
    }

    $requestId = [int]$script:PendingRejects[$adminKey]
    $script:PendingRejects.Remove($adminKey)

    $request = Set-RequestRejectionReason -RequestId $requestId -Reason $text.Trim() -AdminUser $from
    if ($null -eq $request) {
        [void](Send-Text -ChatId $script:AdminChatId -Text ("⚠️ Заявка #{0} не найдена." -f $requestId))
        return
    }

    if ($request.adminMessageId) {
        $editBody = @{
            chat_id = $script:AdminChatId
            message_id = [int]$request.adminMessageId
            text = (New-AdminText -Request $request)
            parse_mode = "HTML"
            reply_markup = (New-AdminKeyboard -RequestId $requestId)
            disable_web_page_preview = $true
        }
        [void](Invoke-Telegram -Method "editMessageText" -Body $editBody)
    }

    [void](Send-Text -ChatId ([int64]$request.user.id) -Text ("❌ Твоя заявка #{0} по игроку {1} отклонена.`n📝 Причина: {2}" -f $requestId, $request.target, $text.Trim()))
    [void](Send-Text -ChatId $script:AdminChatId -Text ("✅ Отказ по заявке #{0} по игроку {1} отправлен." -f $requestId, $request.target))
}

function Handle-UserMessage {
    param([Parameter(Mandatory=$true)][object]$Message)

    $chat = Get-Prop $Message "chat"
    $from = Get-Prop $Message "from"
    if ($null -eq $chat -or $null -eq $from) { return }

    $chatId = [int64](Get-Prop $chat "id")
    if ($chatId -eq $script:AdminChatId) {
        Handle-AdminMessage -Message $Message
        return
    }

    $text = Get-MessageText -Message $Message
    $command = ""
    if ($text.StartsWith("/")) {
        $command = (($text -split "\s+")[0]).ToLower()
        $command = ($command -replace "@.*$", "")
    }

    switch ($command) {
        "/start" { Begin-Request -ChatId $chatId -From $from; return }
        "/new" { Begin-Request -ChatId $chatId -From $from; return }
        "/cancel" { Cancel-Request -ChatId $chatId; return }
    }

    $key = [string]$chatId
    if (-not $script:Sessions.ContainsKey($key)) {
        [void](Send-Text -ChatId $chatId -Text "🎮 Чтобы подать заявку на бан или мут, отправь /new.")
        return
    }

    $session = $script:Sessions[$key]
    switch ($session.step) {
        "target" {
            if ([string]::IsNullOrWhiteSpace($text)) {
                [void](Send-Text -ChatId $chatId -Text "👤 Напиши ник нарушителя на сервере ReallyWorld текстом.")
                return
            }

            $session.target = $text.Trim()
            $session.step = "reason"
            [void](Send-Text -ChatId $chatId -Text "📝 Теперь напиши причину бана или мута.")
            return
        }
        "reason" {
            if ([string]::IsNullOrWhiteSpace($text)) {
                [void](Send-Text -ChatId $chatId -Text "📝 Причину нужно отправить текстом.")
                return
            }

            $session.reason = $text.Trim()
            $session.step = "evidence"
            $session.evidence = @()
            [void](Send-Text -ChatId $chatId -Text "📸 Теперь отправь доказательства только фото или видео. Можно несколько сообщений. Когда закончишь, нажми «✅ Готово»." -ReplyMarkup (New-DoneKeyboard))
            return
        }
        "evidence" {
            if (-not (Test-IsEvidenceMessage -Message $Message)) {
                [void](Send-Text -ChatId $chatId -Text "⚠️ Доказательства принимаются только фото или видео. Это сообщение не добавлено." -ReplyMarkup (New-DoneKeyboard))
                return
            }

            $item = [ordered]@{
                chatId = $chatId
                messageId = [int](Get-Prop $Message "message_id")
                kind = Get-MessageKind -Message $Message
                addedAt = (Get-Date).ToString("s")
            }

            $evidence = @($session.evidence)
            $evidence += $item
            $session.evidence = $evidence
            [void](Send-Text -ChatId $chatId -Text ("✅ Доказательство добавлено. Всего: {0}. Когда закончишь, нажми «✅ Готово»." -f $evidence.Count) -ReplyMarkup (New-DoneKeyboard))
            return
        }
        default {
            $script:Sessions.Remove($key)
            [void](Send-Text -ChatId $chatId -Text "⚠️ Состояние заявки сброшено. Чтобы начать заново, отправь /new.")
            return
        }
    }
}

function Handle-TypeCallback {
    param([Parameter(Mandatory=$true)][object]$Callback)

    $data = [string](Get-Prop $Callback "data")
    $typeKey = $data.Substring(5)
    if ($typeKey -ne "ban" -and $typeKey -ne "mute") {
        Answer-Callback -CallbackId ([string](Get-Prop $Callback "id")) -Text "Доступны только бан или мут."
        return
    }
    $typeLabel = Get-TypeLabel -TypeKey $typeKey
    $message = Get-Prop $Callback "message"
    $chat = Get-Prop $message "chat"
    $from = Get-Prop $Callback "from"
    $chatId = [int64](Get-Prop $chat "id")

    if ($chatId -eq $script:AdminChatId) {
        Answer-Callback -CallbackId ([string](Get-Prop $Callback "id")) -Text "Эта кнопка не для админ-чата."
        return
    }

    $script:Sessions[[string]$chatId] = @{
        step = "target"
        typeKey = $typeKey
        typeLabel = $typeLabel
        target = ""
        reason = ""
        user = $from
        evidence = @()
    }

    Answer-Callback -CallbackId ([string](Get-Prop $Callback "id")) -Text ("Выбрано: {0}" -f $typeLabel)
    [void](Send-Text -ChatId $chatId -Text ("{0} выбрано. 👤 Теперь напиши ник нарушителя на сервере ReallyWorld." -f $typeLabel))
}

function Handle-FinishCallback {
    param([Parameter(Mandatory=$true)][object]$Callback)

    $message = Get-Prop $Callback "message"
    $chat = Get-Prop $message "chat"
    $from = Get-Prop $Callback "from"
    $chatId = [int64](Get-Prop $chat "id")

    Answer-Callback -CallbackId ([string](Get-Prop $Callback "id")) -Text "Проверяю заявку..."
    Submit-Request -ChatId $chatId -From $from
}

function Handle-StatusCallback {
    param([Parameter(Mandatory=$true)][object]$Callback)

    $message = Get-Prop $Callback "message"
    $chat = Get-Prop $message "chat"
    $chatId = [int64](Get-Prop $chat "id")
    if ($chatId -ne $script:AdminChatId) {
        Answer-Callback -CallbackId ([string](Get-Prop $Callback "id")) -Text "Статусы меняются только в админ-чате."
        return
    }

    $data = [string](Get-Prop $Callback "data")
    $parts = $data -split ":"
    if ($parts.Count -ne 3) {
        Answer-Callback -CallbackId ([string](Get-Prop $Callback "id")) -Text "Не понял кнопку."
        return
    }

    $requestId = [int]$parts[1]
    $statusKey = [string]$parts[2]
    $admin = Get-Prop $Callback "from"

    if ($statusKey -eq "rejected") {
        $request = Set-RequestStatus -RequestId $requestId -Status (Get-StatusLabel -StatusKey "rejected_pending") -AdminUser $admin
        if ($null -eq $request) {
            Answer-Callback -CallbackId ([string](Get-Prop $Callback "id")) -Text "Заявка не найдена."
            return
        }

        $script:PendingRejects[[string](Get-Prop $admin "id")] = $requestId
        $editBody = @{
            chat_id = $script:AdminChatId
            message_id = [int](Get-Prop $message "message_id")
            text = (New-AdminText -Request $request)
            parse_mode = "HTML"
            reply_markup = (New-AdminKeyboard -RequestId $requestId)
            disable_web_page_preview = $true
        }
        [void](Invoke-Telegram -Method "editMessageText" -Body $editBody)
        [void](Send-Text -ChatId $script:AdminChatId -Text ("❌ Ответь на это сообщение причиной отказа по заявке #{0}. Она уйдет игроку." -f $requestId) -ReplyMarkup (New-ForceReplyMarkup))
        Answer-Callback -CallbackId ([string](Get-Prop $Callback "id")) -Text "Напиши причину отказа."
        return
    }

    $status = Get-StatusLabel -StatusKey $statusKey
    $request = Set-RequestStatus -RequestId $requestId -Status $status -AdminUser $admin

    if ($null -eq $request) {
        Answer-Callback -CallbackId ([string](Get-Prop $Callback "id")) -Text "Заявка не найдена."
        return
    }

    $editBody = @{
        chat_id = $script:AdminChatId
        message_id = [int](Get-Prop $message "message_id")
        text = (New-AdminText -Request $request)
        parse_mode = "HTML"
        reply_markup = (New-AdminKeyboard -RequestId $requestId)
        disable_web_page_preview = $true
    }
    [void](Invoke-Telegram -Method "editMessageText" -Body $editBody)
    if ($statusKey -eq "approved") {
        foreach ($pendingKey in @($script:PendingRejects.Keys)) {
            if ([int]$script:PendingRejects[$pendingKey] -eq $requestId) {
                $script:PendingRejects.Remove($pendingKey)
            }
        }
        [void](Send-Text -ChatId ([int64]$request.user.id) -Text ("✅ Твоя заявка #{0} по игроку {1} принята администрацией. Спасибо за помощь серверу ReallyWorld!" -f $requestId, $request.target))
    }
    Answer-Callback -CallbackId ([string](Get-Prop $Callback "id")) -Text ("Статус: {0}" -f $status)
}

function Handle-Callback {
    param([Parameter(Mandatory=$true)][object]$Callback)

    $data = [string](Get-Prop $Callback "data")
    if ($data.StartsWith("type:")) {
        Handle-TypeCallback -Callback $Callback
        return
    }
    if ($data -eq "finish") {
        Handle-FinishCallback -Callback $Callback
        return
    }
    if ($data.StartsWith("status:")) {
        Handle-StatusCallback -Callback $Callback
        return
    }

    Answer-Callback -CallbackId ([string](Get-Prop $Callback "id")) -Text "Неизвестная кнопка."
}

function Handle-Update {
    param([Parameter(Mandatory=$true)][object]$Update)

    $callback = Get-Prop $Update "callback_query"
    if ($callback) {
        Handle-Callback -Callback $callback
        return
    }

    $message = Get-Prop $Update "message"
    if ($message) {
        Handle-UserMessage -Message $message
        return
    }
}

if (-not $SelfTest -and -not (Test-Path -LiteralPath $StorePath)) {
    Save-Store -Store (New-EmptyStore)
}

if ($SelfTest) {
    $typeJson = New-TypeKeyboard | ConvertTo-Json -Depth 20 -Compress
    $doneJson = New-DoneKeyboard | ConvertTo-Json -Depth 20 -Compress
    $adminJson = New-AdminKeyboard -RequestId 7 | ConvertTo-Json -Depth 20 -Compress
    $typeMarkup = $typeJson | ConvertFrom-Json
    $adminMarkup = $adminJson | ConvertFrom-Json
    $sample = [pscustomobject]@{
        id = 7
        status = "🆕 Новая"
        type = "🔨 Бан"
        target = "Steve123"
        reason = "test"
        user = [pscustomobject]@{
            id = 1
            username = "tester"
            firstName = "Test"
            lastName = ""
        }
        evidence = @(@{ kind = "📸 Фото" })
        rejectionReason = $null
        createdAt = "2026-04-26T20:00:00"
        statusChangedBy = $null
    }
    $adminText = New-AdminText -Request $sample

    if ($typeJson -notmatch "type:ban" -or $typeJson -match "unban|other" -or $doneJson -notmatch "finish" -or $adminJson -notmatch "status:7:approved" -or $adminJson -notmatch "status:7:rejected" -or $adminText -notmatch "ReallyWorld-заявка #7" -or -not ($typeMarkup.inline_keyboard[0] -is [array]) -or -not ($adminMarkup.inline_keyboard[0] -is [array])) {
        throw "Self-test failed"
    }

    Write-Host "Self-test OK"
    return
}

Write-Host "Bot started. Requests will be sent to the configured admin chat."
Write-Log "Bot started"
[void](Invoke-Telegram -Method "deleteWebhook" -Body @{ drop_pending_updates = $false })

$offset = 0
while ($true) {
    $result = Invoke-Telegram -Method "getUpdates" -Body @{
        offset = $offset
        timeout = 50
        allowed_updates = @("message", "callback_query")
    }

    if ($result -and $result.ok) {
        foreach ($update in @($result.result)) {
            $offset = [int64]$update.update_id + 1
            try {
                Handle-Update -Update $update
            } catch {
                Write-Host ("Update handling error: {0}" -f $_.Exception.Message)
            }
        }
    } else {
        Start-Sleep -Seconds 3
    }
}
