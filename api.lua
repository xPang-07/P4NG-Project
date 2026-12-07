--[[
  P4NG api.lua — ตัวรายงานสถานะของ P4NG Launcher (รันในเกมผ่าน executor)

  ทำอะไร
    • WebSocket heartbeat ส่งสถานะเกมและ captcha ไปยัง launcher
    • WebSocket disconnect/desc รายงานหลุดและข้อความสถานะ
    • WebSocket script ขอ Auto-Exec script จาก launcher มารัน (ถ้าเปิดไว้)

  ตัวเลือก (ตั้งก่อนรันไฟล์นี้ ผ่าน getgenv())
    P4NG_LOWGFX = false   ปิดโหมดลดภาระเครื่อง (ค่าเริ่มต้นเปิด: กราฟิกต่ำสุด + ปิดเสียง)
    P4NG_FPS    = 15      จำกัด FPS (ต้องมี setfpscap) — ไม่ตั้ง = ไม่ยุ่ง
    P4NG_TOKEN  = "…"     วาง token ที่คัดลอกจาก ตั้งค่า → เชื่อมต่อ api.lua

  ต้องการ executor ที่มี WebSocket และ loadstring
  คุยกับ 127.0.0.1 เท่านั้น (พอร์ต 3030–3032 ตาม core/heartbeat.py) — ไม่ส่งข้อมูลออกเน็ต
  วางไฟล์นี้ในโฟลเดอร์ autoexec ของ executor ตัวเดียวใช้ได้ทุกบัญชี
]]

if getgenv and getgenv().__P4NG_API then return end

local PORTS         = { 3030, 3031, 3032 }
local BEAT_INTERVAL = 10      -- วินาทีระหว่าง heartbeat
local BEAT_RETRIES  = 5       -- ลองซ้ำต่อรอบ heartbeat
local BEAT_RETRY_WAIT = 0.25
local POLL_INTERVAL = 3       -- เช็ก GetErrorCode สำรอง (วิ)
local WS_TIMEOUT = 5
local TOKEN = getgenv and getgenv().P4NG_TOKEN
if type(TOKEN) ~= "string" or #TOKEN < 32 then
    warn('[P4NG] ตั้ง getgenv().P4NG_TOKEN ใน api.lua ก่อนใช้งาน')
    return
end

local WSConnect = (syn and syn.websocket and syn.websocket.connect)
    or (Krnl and Krnl.WebSocket and Krnl.WebSocket.connect)
    or (WebSocket and WebSocket.connect)
if not WSConnect then
    warn("[P4NG] executor นี้ไม่มี WebSocket API ที่รองรับ — api.lua ทำงานไม่ได้")
    return
end
if getgenv then getgenv().__P4NG_API = true end

-- error code ที่ไม่ใช่การหลุดจริง (กัน false positive)
local IGNORED_CODES = {
    [285] = true,
    [768] = true, [769] = true, [770] = true, [771] = true,
    [772] = true, [773] = true, [774] = true, [775] = true,
}
-- ข้อความที่ไม่ใช่การหลุดจริง
local IGNORED_MESSAGES = {
    DisconnectClientInitiated = true,
}
-- ข้อความปุ่ม/ขยะใน prompt ที่ไม่เอามาเป็น reason
local PROMPT_SKIP = { ["OK"] = true, ["Leave"] = true, ["Rejoin"] = true, ["Reconnect"] = true }

if not game:IsLoaded() then game.Loaded:Wait() end

local Players     = game:GetService("Players")
local GuiService  = game:GetService("GuiService")
local HttpService = game:GetService("HttpService")

local player = Players.LocalPlayer
while not player do task.wait(0.2); player = Players.LocalPlayer end

local dropped = false
local pending = false
local dropCode = nil
local socket, ready
local requestId = 0
local pendingDrop, scriptRequestId, scriptResponse
local descRequestId, descData
local authWarned = false
local lastDropSend, lastDescSend = 0, 0

local function identity()
    return {
        username = player.Name,
        userId   = player.UserId,
        placeId  = game.PlaceId,
        jobId    = game.JobId,
        gameId   = game.GameId,
    }
end

local function nextRequestId()
    requestId = requestId + 1
    return requestId
end

local function closeSocket(ws)
    if socket == ws then
        socket, ready = nil, false
    end
    pcall(function() ws:Close() end)
end

local function sendRaw(ws, message)
    local ok = pcall(function() ws:Send(HttpService:JSONEncode(message)) end)
    return ok
end

local function sendMessage(kind, data, id)
    if not ready or not socket then return nil end
    id = id or nextRequestId()
    requestId = math.max(requestId, id)
    local message = { id = id, type = kind }
    if kind == "script" then
        message.uid = data.uid
    elseif data then
        message.data = data
    end
    local active = socket
    if not sendRaw(active, message) then
        closeSocket(active)
        return nil
    end
    return id
end

local function connectPort(port)
    local ok, ws = pcall(WSConnect, "ws://127.0.0.1:" .. port .. "/p4ng")
    if not ok or not ws then return false end
    socket, ready = ws, false
    local setup = pcall(function()
        ws.OnMessage:Connect(function(raw)
            local decoded, message = pcall(HttpService.JSONDecode, HttpService, raw)
            if not decoded or type(message) ~= "table" or socket ~= ws then return end
            if message.type == "ready" and message.service == "P4NG" then
                ready = true
            elseif message.type == "ack" and pendingDrop and message.id == pendingDrop.id then
                dropped, pending, pendingDrop = true, false, nil
            elseif message.type == "ack" and descRequestId and message.id == descRequestId then
                descRequestId, descData = nil, nil
            elseif message.type == "script" and message.id == scriptRequestId then
                scriptResponse = message
            elseif message.type == "error" and message.error == "unauthorized" and not authWarned then
                authWarned = true
                warn("[P4NG] token ไม่ถูกต้อง — คัดลอก token ใหม่จาก Launcher")
            end
        end)
        ws.OnClose:Connect(function()
            if socket == ws then socket, ready = nil, false end
        end)
    end)
    if not setup or not sendRaw(ws, { type = "auth", token = TOKEN }) then
        closeSocket(ws)
        return false
    end
    local deadline = os.clock() + WS_TIMEOUT
    while socket == ws and not ready and os.clock() < deadline do task.wait(0.1) end
    if socket == ws and ready then return true end
    closeSocket(ws)
    return false
end

task.spawn(function()
    while not dropped do
        if not ready then
            local connected = false
            for _, port in ipairs(PORTS) do
                if connectPort(port) then
                    connected = true
                    break
                end
            end
            if not connected then task.wait(3) end
        else
            if pendingDrop and os.clock() - lastDropSend >= 1 then
                if sendMessage("disconnect", pendingDrop.data, pendingDrop.id) then
                    lastDropSend = os.clock()
                end
            end
            if descData and os.clock() - lastDescSend >= 1 then
                descRequestId = descRequestId or nextRequestId()
                if sendMessage("desc", descData, descRequestId) then
                    lastDescSend = os.clock()
                end
            end
            task.wait(0.1)
        end
    end
    if socket then closeSocket(socket) end
end)

local function sendBeat(extra)
    local data = identity()
    for k, v in pairs(extra or {}) do data[k] = v end
    return sendMessage("beat", data)
end

-- ── ลดภาระเครื่อง (เปิดเป็นค่าเริ่มต้น ปิดด้วย P4NG_LOWGFX = false) ──
if not (getgenv and getgenv().P4NG_LOWGFX == false) then
    pcall(function()
        local gs = UserSettings():GetService("UserGameSettings")
        settings().Rendering.QualityLevel = Enum.QualityLevel.Level01
        gs.GraphicsQualityLevel = 1
        gs.MasterVolume = 0
    end)
end
pcall(function()
    local fps = getgenv and getgenv().P4NG_FPS
    if type(fps) == "number" and setfpscap then setfpscap(fps) end
end)

-- ── disconnect / kick ───────────────────────────────────────────
local kickMsg   = nil     -- ข้อความจาก ErrorMessageChanged
local promptMsg = nil     -- ข้อความจาก ErrorPrompt (แม่นกว่า)

local function getCode()
    local ok, v = pcall(function() return GuiService:GetErrorCode().Value end)
    return ok and v or nil
end

-- ขีดเส้น "หลุดจริง": code >= DisconnectErrors และไม่อยู่ใน ignore list
local disconnectBase
pcall(function() disconnectBase = Enum.ConnectionError.DisconnectErrors.Value end)

local function shouldIgnore(code, msg)
    if code and IGNORED_CODES[code] then return true end
    if msg and IGNORED_MESSAGES[msg] then return true end
    return false
end

local function isDisconnectCode(code)
    return code ~= nil and disconnectBase ~= nil
        and code >= disconnectBase and not IGNORED_CODES[code]
end

local function buildReason()
    if promptMsg and promptMsg ~= "" then return promptMsg end
    if kickMsg and kickMsg ~= "" then return kickMsg end
    return "Unknown"
end

-- รอสั้น ๆ ให้ prompt โผล่มา แล้วลองส่งซ้ำจนแอปรับรายงาน
local function reportDrop(code)
    if dropped or pending then return end
    pending = true
    dropCode = code or dropCode
    task.spawn(function()
        task.wait(0.4)
        local data = identity()
        data.reason = buildReason()
        data.error_code = dropCode
        pendingDrop = { id = nextRequestId(), data = data }
    end)
end

local function trim(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end

local function extractPromptText(root)
    local seen, out = {}, {}
    for _, d in ipairs(root:GetDescendants()) do
        if d:IsA("TextLabel") and d.Visible then
            local t = d.Text
            if t and t ~= "" and not PROMPT_SKIP[t] then
                t = trim(t)
                if t ~= "" and not seen[t] then
                    seen[t] = true
                    table.insert(out, t)
                end
            end
        end
    end
    return table.concat(out, " - ")
end

-- ทาง 1: ErrorMessageChanged
pcall(function()
    GuiService.ErrorMessageChanged:Connect(function()
        local msg = GuiService:GetErrorMessage()
        if not msg or msg == "" then return end
        local code = getCode()
        if shouldIgnore(code, msg) then return end
        kickMsg = msg
        reportDrop(code)
    end)
end)

-- ทาง 2: ดัก ErrorPrompt ใน CoreGui (ดึงข้อความจริงที่ผู้เล่นเห็น)
pcall(function()
    local CoreGui = game:GetService("CoreGui")
    CoreGui.DescendantAdded:Connect(function(obj)
        if dropped or not obj.Name:find("ErrorPrompt") then return end
        task.wait(0.25)
        local code = getCode()
        if shouldIgnore(code, nil) then return end
        local ok, text = pcall(extractPromptText, obj)
        if not ok or not text or text == "" then return end
        promptMsg = text
        reportDrop(code)
    end)
end)

-- ทาง 3: poll GetErrorCode เป็นตัวสำรอง (เผื่อสองทางบนพลาด)
task.spawn(function()
    while not dropped do
        task.wait(POLL_INTERVAL)
        local code = getCode()
        if isDisconnectCode(code) then
            reportDrop(code)
        end
    end
end)

-- ── auto-exec (ดึง script จาก launcher ครั้งเดียวต่อการเข้าเกม) ──
task.spawn(function()
    scriptRequestId = nextRequestId()
    while not dropped and not scriptResponse do
        if ready then
            sendMessage("script", { uid = player.UserId }, scriptRequestId)
        end
        task.wait(1)
    end
    local r = scriptResponse
    local src = r and r.script
    if type(src) ~= "string" or src:match("^%s*$") then return end

    task.wait(tonumber(r.delay) or 2)
    local fn, err = loadstring(src)
    if not fn then
        warn("[P4NG] script คอมไพล์ไม่ผ่าน: " .. tostring(err))
        return
    end
    local ok, e = pcall(fn)
    if not ok then warn("[P4NG] script error: " .. tostring(e)) end
end)

-- ── desc (ตั้งใน script ของคุณ: getgenv().P4NG_DESC = "ข้อความ") ──
local lastDesc
task.spawn(function()
    while not dropped do
        task.wait(5)
        local d = getgenv and getgenv().P4NG_DESC
        if type(d) == "string" and d ~= lastDesc then
            lastDesc = d
            descData = identity()
            descData.desc = d
            descRequestId, lastDescSend = nil, 0
        end
    end
end)

-- ── captcha "verify you are not a bot" → ส่ง captcha=true ไปกับ heartbeat (launcher จะพักการเข้าเกมซ้ำ) ──
-- shortcut: จับจากข้อความที่มองเห็นบนหน้าจอ ยังไม่ได้ทดสอบกับ captcha ของ Roblox จริง; ถ้าไม่ติด ให้ปรับคำ/ที่ค้นหาตาม GUI จริง
local CAPTCHA_WORDS = { "not a bot", "captcha", "ไม่ใช่บอท" }
local function captchaOn()
    local ok, found = pcall(function()
        for _, root in ipairs({ game:GetService("CoreGui"), player:FindFirstChildOfClass("PlayerGui") }) do
            if root then
                for _, d in ipairs(root:GetDescendants()) do
                    if (d:IsA("TextLabel") or d:IsA("TextButton")) and d.Visible and d.Text ~= "" then
                        local t = d.Text:lower()
                        for _, w in ipairs(CAPTCHA_WORDS) do
                            if t:find(w, 1, true) then return true end
                        end
                    end
                end
            end
        end
        return false
    end)
    return ok and found == true
end

-- ── heartbeat ผ่าน WebSocket ──
task.spawn(function()
    task.wait(math.random() * 3)              -- กระจายจังหวะ ไม่ให้หลายบัญชียิงพร้อมกัน
    while not dropped do
        local extra = { captcha = captchaOn() }
        for i = 1, BEAT_RETRIES do
            if sendBeat(extra) then break end
            if i < BEAT_RETRIES then task.wait(BEAT_RETRY_WAIT) end
        end
        task.wait(BEAT_INTERVAL + math.random())
    end
end)
