-- fnf autoplay with somw timings
local env = (getgenv and getgenv()) or _G
if env.FNFAutoUnload then pcall(env.FNFAutoUnload) end

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local RESCAN_SEC = 2

local wasGameplay = false
local enabled, delayMs = false, -10   -- negative presses earlier, positive later
local presetName, strength, extraMiss = "Pro", 100, 0

-- spread: random error, drift or slow wandering, limit worst error miss: or prob skipped
local PRESETS = {
    Perfect = { spread = 0,  drift = 0,   limit = 0,  miss = 0 },
    Pro     = { spread = 9,  drift = 2,   limit = 35, miss = 0 },
    Human   = { spread = 18, drift = 4,   limit = 65, miss = 0.4 },
    Sloppy  = { spread = 34, drift = 7,   limit = 110, miss = 2 },
}
local state, prefs, registry = nil, nil, nil
local lastScan, lastPos = -10, nil
local held = {}            -- [dir] = { action, note, releaseAt (song ms) }
local pressed = setmetatable({}, { __mode = "k" })
local connections = {}

-- the game stamps lastFrameClock every frame, countdown included,
-- so like a fresh stamp means this is the song running right now
local function usable(candidate, maxAge)
    local stamp = rawget(candidate, "lastFrameClock")
    return type(stamp) == "number" and stamp > 0
        and os.clock() - stamp < (maxAge or 0.5)
        and not rawget(candidate, "isFinished")
        and not rawget(candidate, "isGameOver")
end

-- the game switches its Gameplay input context on if song load
local function inGameplay()
    local folder = ReplicatedStorage:FindFirstChild("FNFInputContexts")
    local context = folder and folder:FindFirstChild("Gameplay")
    return context ~= nil and context.Enabled == true
end

-- one heapp pass finds the song playing so the preference table and the note registry
local function scan()
    local best = nil
    for _, object in ipairs(getgc(true)) do
        if type(object) == "table" then
            if type(rawget(object, "activeNotes")) == "table"
                and type(rawget(object, "songPosMs")) == "number"
                and type(rawget(object, "mpSide")) == "string" then
                if usable(object) then
                    -- song that sctually has notes on the screen
                    if not best or #object.activeNotes > #best.activeNotes then best = object end
                end
            end
            if not prefs and type(rawget(object, "hitWindowOffsetMs")) == "number" then
                prefs = object
            end
            if not registry and type(rawget(object, "IsHurtNoteKind")) == "function" then
                registry = object
            end
        end
    end
    state = best
end

local function isHurt(note)
    if note.isHurtNote then return true end
    local kind = note.kind
    if not kind then return false end
    if registry then
        local ok, result = pcall(registry.IsHurtNoteKind, kind)
        if ok then return result and true or false end
    end
    return tostring(kind):lower():find("hurt") ~= nil
end

local function actionFor(dir)
    local folder = ReplicatedStorage:FindFirstChild("FNFInputContexts")
    local context = folder and folder:FindFirstChild("Gameplay")
    local action = context and context:FindFirstChild("Note" .. dir .. "_Slot1")
    if action and not action.Enabled then action.Enabled = true end
    return action
end

local function release(dir)
    local entry = held[dir]
    if entry then
        held[dir] = nil
        pcall(function() entry.action:Fire(false) end)
    end
end

local function releaseAll()
    local dirs = {}
    for dir in pairs(held) do dirs[#dirs + 1] = dir end
    for _, dir in ipairs(dirs) do release(dir) end
end

-- same clock math the game uses to jodge a press
local function pressPosition()
    local position = state.songPosMs
    local frameClock = state.lastFrameClock
    if state.songStarted and frameClock and frameClock > 0 then
        local age = os.clock() - frameClock
        if age < 0 then age = 0 elseif age > 0.1 then age = 0.1 end
        position = position + age * 500
    end
    return position - ((prefs and prefs.hitWindowOffsetMs) or 0)
end


---------------------------------------------------------------- humanizer
local plan = setmetatable({}, { __mode = "k" })  -- [note] = { at = song ms, skip = bool }
local drift, played, errorSum, errorCount = 0, 0, 0, 0
local lastNoteTime, chordError, lastAt = nil, 0, {}

local function gauss()
    local a = 1 - math.random()
    return math.sqrt(-2 * math.log(a)) * math.cos(2 * math.pi * math.random())
end

local function clamp(value, low, high)
    if value < low then return low elseif value > high then return high end
    return value
end

local function resetHumanizer()
    plan = setmetatable({}, { __mode = "k" })
    pressed = setmetatable({}, { __mode = "k" })
    drift, played, errorSum, errorCount = 0, 0, 0, 0
    lastNoteTime, chordError, lastAt = nil, 0, {}
end

-- decides once per note when this "player" will hit it
local function planNote(note)
    local preset = PRESETS[presetName]
    local scale = strength / 100
    local gap = lastNoteTime and math.abs(note.timeMs - lastNoteTime) or 1000
    local chord = gap <= 2
    local err
    if chord then
        err = chordError + gauss() * 2 * math.min(preset.spread, 4) / 4 * scale
    else
        drift = drift * 0.92 + gauss() * preset.drift * 0.4
        local density = 1 + clamp((160 - gap) / 160, 0, 1) * 0.7   -- streams are harder
        local fatigue = 1 + math.min(played / 2000, 0.25)          -- long songs wear you down
        err = (drift + gauss() * preset.spread * density * fatigue) * scale
        chordError = err
    end
    err = clamp(err, -preset.limit * scale, preset.limit * scale)
    lastNoteTime = note.timeMs
    played = played + 1

    local at = note.timeMs + err + delayMs
    local previous = lastAt[note.dir]
    if previous and at < previous + 30 then at = previous + 30 end  -- one finger per lane
    lastAt[note.dir] = at

    local sustain = note.sustainMs or 0
    local skip = sustain <= 0 and math.random() * 100 < preset.miss + extraMiss
    return { at = at, err = err, skip = skip }
end

---------------------------------------------------------------- autoplay
local statusText, statusBox, lastStatusAt = "off", nil, 0

local function setStatus(text)
    statusText = text
end

local function refreshStatus(now)
    if not statusBox or now - lastStatusAt < 0.5 then return end
    lastStatusAt = now
    local average = errorCount > 0 and string.format("%.1f ms", errorSum / errorCount) or "-"
    pcall(function()
        statusBox:SetDesc(statusText .. " | notes " .. errorCount .. " | avg error " .. average)
    end)
end

local function step(deltaTime)
    local now = os.clock()
    refreshStatus(now)
    if not enabled then return end

    -- look  insta when song load then keep looking quickly until it is found
    local gameplay = inGameplay()
    if gameplay and not wasGameplay then lastScan = -10 end
    wasGameplay = gameplay

    local alive = state and (state.isPaused or usable(state, 1))
    local interval = gameplay and 0.25 or RESCAN_SEC
    if not alive and now - lastScan >= interval then
        lastScan = now
        releaseAll()
        local old = state
        scan()
        if state ~= old then resetHumanizer(); lastPos = nil end
    end

    if not state or not (state.isPaused or usable(state, 1)) then
        releaseAll()
        setStatus("waiting for a song")
        return
    end
    if state.isPaused then
        releaseAll()
        setStatus("paused")
        return
    end

    if lastPos and state.songPosMs < lastPos - 1000 then
        releaseAll()
        resetHumanizer()
    end
    lastPos = state.songPosMs

    local position = pressPosition()
    for dir, entry in pairs(held) do
        if position >= entry.releaseAt then release(dir) end
    end

    -- plan notes  before they arrive in chart order
    local fresh = {}
    for _, note in ipairs(state.activeNotes) do
        if note.side == state.mpSide and not plan[note] and not pressed[note]
            and not note.hit and not note.missed and not note.destroyed
            and note.timeMs - position <= 400 and note.timeMs - position > -120
            and not isHurt(note) then
            fresh[#fresh + 1] = note
        end
    end
    table.sort(fresh, function(a, b) return a.timeMs < b.timeMs end)
    for _, note in ipairs(fresh) do plan[note] = planNote(note) end

    local lead = math.min(deltaTime * 500, 25)
    local due = {}
    for _, note in ipairs(state.activeNotes) do
        local entry = plan[note]
        if entry and not pressed[note] and not note.hit and not note.missed
            and not note.destroyed and entry.at - position <= lead then
            due[#due + 1] = note
        end
    end
    table.sort(due, function(a, b) return plan[a].at < plan[b].at end)

    local usedThisFrame = {}
    for _, note in ipairs(due) do
        local dir, entry = note.dir, plan[note]
        if entry.skip then
            pressed[note] = true
        elseif not usedThisFrame[dir] then
            local action = actionFor(dir)
            if not action then setStatus("note buttons not found") return end
            usedThisFrame[dir] = true
            release(dir)
            pressed[note] = true
            errorSum, errorCount = errorSum + math.abs(entry.err), errorCount + 1
            local sustain = note.sustainMs or 0
            local releaseAt = position + 40 + math.random() * 60
            if sustain > 0 then releaseAt = note.timeMs + sustain + 15 + math.random() * 55 end
            held[dir] = { action = action, releaseAt = releaseAt }
            action:Fire(true)
        end
    end
    setStatus("playing (" .. state.mpSide .. " side)")
end

---------------------------------------------------------------- wind
local WindUI, window
for _, url in ipairs({
    "https://github.com/Footagesus/WindUI/releases/latest/download/main.lua",
    "https://raw.githubusercontent.com/Footagesus/WindUI/main/dist/main.lua",
}) do
    local ok, library = pcall(function() return loadstring(game:HttpGet(url))() end)
    if ok and type(library) == "table" and library.CreateWindow then WindUI = library break end
end
if not WindUI then warn("FNFAuto: WindUI did not load") return end

local unloaded = false
env.FNFAutoUnload = function()
    if unloaded then return end
    unloaded, enabled = true, false
    releaseAll()
    for _, connection in ipairs(connections) do connection:Disconnect() end
    pcall(function() window:Destroy() end)
    env.FNFAutoUnload = nil
end

window = WindUI:CreateWindow({
    Title = "Fnf Auto",
    Icon = "music",
    Folder = "FNFAuto",
    Size = UDim2.fromOffset(460, 340),
})
pcall(function() window:OnDestroy(function() env.FNFAutoUnload() end) end)

local main = window:Tab({ Title = "Play", Icon = "play" })
statusBox = main:Paragraph({ Title = "Status", Desc = "off" })
main:Toggle({ Title = "Autoplay", Value = false, Callback = function(value)
    enabled = value
    lastScan = -10
    if not value then releaseAll() setStatus("off") end
end })
main:Dropdown({
    Title = "Play Style",
    Values = { "Perfect", "Pro", "Human", "Sloppy" },
    Value = presetName,
    Callback = function(value)
        if type(value) == "table" then value = value.Title or value[1] end
        if PRESETS[value] then presetName = value end
    end,
})

local tune = window:Tab({ Title = "Tune", Icon = "sliders-horizontal" })
tune:Slider({ Title = "Hit Delay (ms)", Desc = "Hits early: raise. Hits late: lower.", Step = 1,
    Value = { Min = -80, Max = 80, Default = delayMs },
    Callback = function(value) delayMs = tonumber(value) or delayMs end })
tune:Slider({ Title = "Human Strength (%)", Step = 5,
    Value = { Min = 25, Max = 200, Default = strength },
    Callback = function(value) strength = tonumber(value) or strength end })
tune:Slider({ Title = "Extra Misses (%)", Step = 1,
    Value = { Min = 0, Max = 15, Default = extraMiss },
    Callback = function(value) extraMiss = tonumber(value) or extraMiss end })
tune:Button({ Title = "Unload", Callback = function() env.FNFAutoUnload() end })

connections[#connections + 1] = RunService.Heartbeat:Connect(step)
if not getgc then setStatus("executor has no getgc lol") end
