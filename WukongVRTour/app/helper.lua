local TAG = "[WukongVRTour]"
local DATA = assert(os.getenv("APPDATA")) .. "/UnrealVRMod/b1-Win64-Shipping/data/WVT/"
local POS_FILE = DATA .. "live_player_pos.txt"
local CMD_FILE = DATA .. "cmd.txt"
local UEVR_STATUS = DATA .. "uevr_fp_status.txt"
local MARKER = DATA .. "fp_viewguard.enabled"
local HELPER_STATE = DATA .. "fp_helper_state.txt"
local VIEWPOINTS = {
    {map="LYS_PersistentLevel",x=-232291.89,y=-104851.27,z=-14490.73},
    {map="LYS_PersistentLevel",x=-232395.78,y=-104685.24,z=-14490.73},
    {map="LYS_PersistentLevel",x=-232131.89,y=-105061.27,z=-14490.73},
}
local freeFlyOn = false
local hudHidden = false
local hideWukongOn = false
local clearSceneLoopOn = false
local lastClearedCount = 0
local clearedTotal = 0
local clearedIds = {}
local hiddenParts = 0
local camArmVal = 1
local flySpeedBase = 100.0
local flySpeedFast = 3.0
local savedGravity, savedMovement
local uevrFlyOwner = false
local lastOwnerCheck, lastFlyTime
local viewGuard, markerOK, sessionMode = false, false, "-"
local inputLock, muted, lastSafePos = {}, {}, nil
local boundPawn, boundMap, generation, floorZ = nil, "", 0, nil
local safeCandidate, safeTicks = nil, 0
local function mapFloor(map)
    local lowest
    for _, v in pairs(VIEWPOINTS) do
        if v.map:lower() == map:lower() then lowest = math.min(lowest or v.z, v.z) end
    end
    return lowest and lowest - 200
end
local tpHoldTicks = 0
local pendingTp = nil
local lastCmd = "READY"
local clearFollowUps = {}

local function log(msg)
    print(TAG .. " " .. tostring(msg) .. "\n")
end

local function readText(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

local function writeText(path, text)
    local f = io.open(path, "w")
    if not f then return false end
    local okW = f:write(text)
    local okC = f:close()
    return okW and okC
end

-- Never truncate a live heartbeat between open and write. The marker is
-- deliberately truncated only when disarming.
local function heartbeat(path, text)
    local f = io.open(path, "r+b") or io.open(path, "wb")
    if not f then return false end
    local ok = f:write(text)
    return f:close() and ok
end
local function pureCamera()
    return sessionMode == "1" and not viewGuard
end
local function publish()
    local busy = pendingTp or tpHoldTicks > 0 or not boundPawn
    local state = string.format("%d %d %d %d %s %s\n", os.time(), generation,
        freeFlyOn and 1 or 0, busy and 1 or 0, tostring(floorZ or "-"), sessionMode)
    local ok = heartbeat(HELPER_STATE, state .. string.rep(" ", 128-#state))
    local armed
    if viewGuard then armed = heartbeat(MARKER, "1") else armed = writeText(MARKER, "") end
    markerOK = armed and ok and true or false
end

local function isValid(obj)
    if not obj then return false end
    local ok, v = pcall(function() return obj:IsValid() end)
    return ok and v == true
end

local function getWukong()
    local ok, pawn, pc = pcall(function()
        local controller = FindFirstOf("PlayerController")
        if not isValid(controller) then return end
        local p = controller.Pawn
        if not isValid(p) then return end
        local class = p:GetClass()
        if isValid(class) and class:GetFName():ToString():lower():find("unit_player_", 1, true) then
            return p, controller
        end
    end)
    if ok then return pawn, pc end
end

local function currentMap(pawn)
    if not isValid(pawn) then return "" end
    local ok, name = pcall(function()
        local gs = StaticFindObject("/Script/Engine.Default__GameplayStatics")
        if isValid(gs) then return gs:GetCurrentLevelName(pawn, true):ToString() end
    end)
    return ok and name or ""
end

local function runGM(pawn, cmd)
    if not isValid(pawn) then return false end
    local ok, sent = pcall(function()
        local lib = StaticFindObject("/Script/b1-Managed.Default__BGUFunctionLibraryCS")
        if not isValid(lib) then return false end
        return lib:RunGMCommand(pawn, cmd, false) ~= false
    end)
    if not ok then log("GM failed (" .. cmd .. "): " .. tostring(sent)) end
    return ok and sent
end

local function objFullLower(obj)
    if not isValid(obj) then return "" end
    local ok, s = pcall(function() return obj:GetFullName():lower() end)
    return ok and s or ""
end

local function objAddr(obj)
    if not isValid(obj) then return nil end
    local ok, a = pcall(function() return obj:GetAddress() end)
    return ok and a and a ~= 0 and tostring(a) or nil
end

-- Match the installed GME actionToggle and stateToggle implementations.
-- The menu may already have ignore/enemyai enabled independently of purefp.
local gmBefore, guardedPawn = nil, nil
local ownedStates, playerAudio = {}, {}
local function gmeDefaults()
    local path = "Mods/GiveMeEverythingBlackMythWukong/settings.txt"
    local s = readText("ue4ss/" .. path) or readText(path)
        or ""
    local settings = {}
    for k, v in s:gmatch("([%w_]+)=([%w_]+)") do settings[k] = v == "true" end
    return {
        ignore = settings.enabled and settings.ignoredByEnemies and 1 or 0,
        enemyai = settings.enabled and settings.freezeEnemies and 1 or 0
    }
end

-- A delayed stop belongs to one landing and one purefp session.
local audioLanding
local function restoreAudio(old)
    local c = old.component
    if not isValid(c) or objAddr(c:GetOwner()) ~= old.owner then return end
    if old.ak then
        pcall(function() c:SetOutputBusVolume(1.0) end)
        if old.scale then pcall(function() c:SetAttenuationScalingFactor(old.scale) end) end
    else
        c:SetVolumeMultiplier(old.volume)
    end
end

local function releasePlayer()
    audioLanding = nil
    local addr = objAddr(guardedPawn)
    if addr then
        for id in pairs(ownedStates) do
            pcall(function()
                local lib = StaticFindObject("/Script/b1-Managed.Default__BGUFunctionLibraryCS")
                lib:BGUSetUnitSimpleState(guardedPawn, id, true)
            end)
        end
    end
    -- Equipment can outlive the pawn during level travel.
    for _, old in pairs(playerAudio) do pcall(restoreAudio, old) end
    guardedPawn, ownedStates, playerAudio = nil, {}, {}
end

-- Walk up from component owners without GetAttachedActors out-parameters.
-- Only weapons may qualify by ownership alone. Never follow arbitrary owners
-- (a world sound can be owned by the player without being attached to it).
local function audioOwners(addr)
    local known = {[addr] = true}
    local ok, weapons = pcall(FindAllOf, "BGUWeaponBase")
    if ok and type(weapons) == "table" then
        for _, weapon in ipairs(weapons) do
            pcall(function()
                local id = objAddr(weapon)
                if id and objAddr(weapon:GetOwner()) == addr then known[id] = true end
            end)
        end
    end
    local function belongs(actor, depth)
        local id = objAddr(actor)
        if not id then return false end
        if known[id] ~= nil then return known[id] end
        if depth >= 12 then return false end
        known[id] = false -- break attachment cycles
        local attached, parent = pcall(function() return actor:GetAttachParentActor() end)
        if attached and belongs(parent, depth+1) then
            known[id] = true
        else
            local child, host = pcall(function() return actor:GetParentActor() end)
            known[id] = child and belongs(host, depth+1)
        end
        return known[id]
    end
    return belongs
end

local function mutePlayerAudio(pawn, akOnly)
    local addr = objAddr(pawn)
    if not viewGuard or not addr or addr ~= objAddr(guardedPawn) then return end
    local belongs = audioOwners(addr)
    local function mute(c, ak)
        local id = objAddr(c)
        if not id then return end
        local owner = c:GetOwner()
        local old = playerAudio[id]
        if old and (not isValid(old.component) or old.owner ~= objAddr(owner) or old.ak ~= ak) then
            playerAudio[id], old = nil, nil
        end
        if not belongs(owner, 0) then
            if old then
                pcall(restoreAudio, old)
                playerAudio[id] = nil
            end
            return
        end
        if not old then
            old = {component=c, owner=objAddr(owner), ak=ak}
            if not ak then
                local saved, volume = pcall(function() return c.VolumeMultiplier end)
                old.volume = saved and tonumber(volume) or 1.0
            end
            playerAudio[id] = old
        end
        if ak then
            local ok, result = pcall(function() return c:SetOutputBusVolume(0.0) end)
            if not ok or result == false then
                -- Only use the component-local fallback when the bus is unavailable.
                if not old.scale then
                    local read, scale = pcall(function() return c.AttenuationScalingFactor end)
                    old.scale = read and tonumber(scale) or 1.0
                end
                pcall(function() c:SetAttenuationScalingFactor(0.0) end)
            end
        else
            pcall(function() c:SetVolumeMultiplier(0.0) end)
        end
        pcall(function() c:Stop() end)
    end
    local function scan(class, ak)
        local ok, list = pcall(FindAllOf, class)
        if ok and type(list) == "table" then
            for _, c in ipairs(list) do pcall(mute, c, ak) end
        end
    end
    scan("AkComponent", true)
    if not akOnly then scan("AudioComponent", false) end
    for id, old in pairs(playerAudio) do
        if not isValid(old.component) then playerAudio[id] = nil end
    end
end

local function scheduleAudioStops(pawn)
    local ticket, addr = {}, objAddr(pawn)
    audioLanding = ticket
    local function stopLateEvents()
        if not viewGuard or audioLanding ~= ticket then return end
        local current = getWukong()
        if addr and objAddr(current) == addr then mutePlayerAudio(current, false) end
    end
    for _, ms in ipairs({500, 1500}) do
        local ok, result = pcall(ExecuteInGameThreadWithDelay, ms, stopLateEvents)
        if not ok or result == false then log("Cannot schedule player audio stop at " .. ms .. " ms") end
    end
end

local function protectPlayer(pawn, mapChanged)
    if not viewGuard or not objAddr(pawn) then return end
    local changed = objAddr(guardedPawn) ~= objAddr(pawn)
    local rebound = changed and guardedPawn ~= nil
    if changed then releasePlayer() end
    guardedPawn = pawn
    gmBefore = gmBefore or gmeDefaults()
    local ignore = runGM(pawn, "gme.do ignore 1")
    local frozen = runGM(pawn, "gme.do enemyai 1")
    local invisible = true
    for _, id in ipairs({66, 38}) do
        local ok, applied = pcall(function()
            local lib = StaticFindObject("/Script/b1-Managed.Default__BGUFunctionLibraryCS")
            if lib:BGUHasUnitSimpleState(pawn, id) then return true end
            if lib:BGUSetUnitSimpleState(pawn, id, false) == false then return false end
            ownedStates[id] = true
            return true
        end)
        if not ok or not applied then invisible = false end
    end
    mutePlayerAudio(pawn)
    -- Direct shrine travel may finish long after the command was sent.
    -- Smart travel schedules its own stops after the final coordinate placement.
    if (rebound or mapChanged) and not pendingTp then scheduleAudioStops(pawn) end
    return ignore and frozen and invisible
end

local function releaseProtection(pawn)
    releasePlayer()
    if not gmBefore then return true end
    if not isValid(pawn) then return false end -- retry after a loading screen
    local ignore = runGM(pawn, "gme.do ignore " .. gmBefore.ignore)
    local frozen = runGM(pawn, "gme.do enemyai " .. gmBefore.enemyai)
    if ignore and frozen then gmBefore = nil; return true end
    return false
end

local function playerPart(item, cls, pAddr)
    return pAddr and (objAddr(item:GetOwner()) == pAddr or
        (cls == "BGUWeaponBase" and objAddr(item:GetAttachParentActor()) == pAddr))
end

local function applyWukongHidden(pawn, hide)
    if not isValid(pawn) then return false end
    local count = 0
    local pAddr = objAddr(pawn)
    pcall(function()
        pawn:SetActorHiddenInGame(hide)
        count = count + 1
    end)
    pcall(function()
        local mesh = pawn.Mesh
        if isValid(mesh) then
            mesh:SetHiddenInGame(hide, true)
            mesh:SetVisibility(not hide, true)
            pcall(function() mesh:SetCastShadow(not hide) end)
            count = count + 1
        end
    end)
    -- Safely hide Wukong's weapons / gear / VFX owned by or attached to player pawn (no GetAttachedActors out-param!)
    for _, cls in ipairs({ "BGUWeaponBase", "SkeletalMeshComponent", "StaticMeshComponent", "NiagaraComponent", "ParticleSystemComponent" }) do
        local okF, list = pcall(FindAllOf, cls)
        if okF and type(list) == "table" then
            for _, item in ipairs(list) do
                if isValid(item) then
                    local ok, belongs = pcall(playerPart, item, cls, pAddr)
                    if ok and belongs then
                        pcall(function()
                            if cls == "BGUWeaponBase" then
                                item:SetActorHiddenInGame(hide)
                            else
                                item:SetHiddenInGame(hide, true)
                                item:SetVisibility(not hide, true)
                                pcall(function() item:SetCastShadow(not hide) end)
                            end
                            count = count + 1
                        end)
                    end
                end
            end
        end
    end
    hiddenParts = hide and count or 0
    return count > 0
end

local function setWukongHidden(hide)
    local pawn = getWukong()
    if not pawn then return false end
    hideWukongOn = hide and true or false
    local ok = applyWukongHidden(pawn, hideWukongOn)
    log("WukongHidden=" .. tostring(hideWukongOn) .. " parts=" .. tostring(hiddenParts))
    return ok
end

local protectedTokens = { "default__", "unit_player", "shrine", "rebirthpoint", "rebirth_point", "staticmeshactor", "statue", "buddha", "guanyin", "bodhisattva", "trigger", "ambient", "lightactor" }
local function isProtected(fullLower)
    if fullLower == "" then return true end
    for _, tok in ipairs(protectedTokens) do
        if fullLower:find(tok, 1, true) then return true end
    end
    return false
end

-- The scene sweep only suppresses characters and their weapons.
-- Audio is handled separately and only on the player's own components.
local function suppress(actor)
    local addr = objAddr(actor)
    if not addr then return end
    local old = muted[addr]
    if not old or not isValid(old.actor) then
        old = {actor=actor}
        muted[addr] = old
        pcall(function() old.hidden = actor.bHidden end)
        pcall(function() old.collision = actor:GetActorEnableCollision() end)
        pcall(function() old.tick = actor:IsActorTickEnabled() end)
    end
    pcall(function() actor:SetActorHiddenInGame(true) end)
    pcall(function() actor:SetActorEnableCollision(false) end)
    pcall(function() actor:SetActorTickEnabled(false) end)
    pcall(function() actor.CharacterMovement:StopMovementImmediately() end)
    pcall(function()
        local ctrl = actor:GetController()
        if not isValid(ctrl) then return end
        pcall(function() ctrl:StopMovement() end)
        pcall(function()
            if ctrl:IsActorTickEnabled() then
                ctrl:SetActorTickEnabled(false)
                old.controller = ctrl
            end
        end)
        local brain = ctrl.BrainComponent
        if not isValid(brain) then return end
        pcall(function()
            if brain:IsRunning() and not brain:IsPaused() then
                brain:PauseLogic("BuddhaView")
                old.brain = brain
            end
        end)
        if not old.brain and brain:IsComponentTickEnabled() then
            brain:SetComponentTickEnabled(false)
            old.tickingBrain = brain
        end
    end)
end

local function restoreActors()
    for _, old in pairs(muted) do
        local a = old.actor
        if isValid(a) then
            pcall(function() a:SetActorHiddenInGame(old.hidden == true) end)
            pcall(function() a:SetActorEnableCollision(old.collision ~= false) end)
            pcall(function() a:SetActorTickEnabled(old.tick ~= false) end)
            if isValid(old.controller) then pcall(function() old.controller:SetActorTickEnabled(true) end) end
            if isValid(old.tickingBrain) then pcall(function() old.tickingBrain:SetComponentTickEnabled(true) end) end
            if isValid(old.brain) then pcall(function() old.brain:ResumeLogic("BuddhaView") end) end
        end
    end
    muted, lastClearedCount = {}, 0
end

local function clearAllOtherActors(pawn)
    if not isValid(pawn) then return 0 end
    local pAddr, seen, cleared = objAddr(pawn), {}, 0
    if not pAddr then return 0 end
    for _, cls in ipairs({"BGUCharacterCS","Character","BGUWeaponBase"}) do
        local ok, list = pcall(FindAllOf, cls)
        if ok and type(list) == "table" then
            for _, actor in ipairs(list) do
                pcall(function()
                    local addr = objAddr(actor)
                    if not addr or addr == pAddr or seen[addr] then return end
                    if cls == "BGUWeaponBase" then
                        -- Catch late equipment in this existing weapon pass. A player
                        -- weapon must never enter the enemy suppression list.
                        if playerPart(actor, cls, pAddr) then
                            if hideWukongOn and not actor.bHidden then actor:SetActorHiddenInGame(true) end
                            return
                        end
                        if not seen[objAddr(actor:GetOwner())] then return end
                    end
                    if isProtected(objFullLower(actor)) then return end
                    seen[addr] = true
                    suppress(actor)
                    cleared = cleared + 1
                    if not clearedIds[addr] then
                        clearedIds[addr], clearedTotal = true, clearedTotal + 1
                    end
                end)
            end
        end
    end
    for id,old in pairs(muted) do
        if not isValid(old.actor) then muted[id] = nil end
    end
    lastClearedCount = cleared
    return cleared
end

local function refreshFlyOwner()
    local now = os.time()
    if now == lastOwnerCheck then return end
    lastOwnerCheck = now
    -- A partial/stale heartbeat never hands flight to a second writer.
    local raw = readText(UEVR_STATUS)
    if not raw then return end
    local fields = {}
    for line in raw:gmatch("[^\r\n]+") do
        local key, value = line:match("^%s*([%w_]+)%s*=%s*(%S+)%s*$")
        if key then fields[key] = value end
    end
    local stamp = tonumber(fields.timestamp)
    if stamp and math.abs(now - stamp) <= 4 then
        if fields.flight_owner then
            uevrFlyOwner = fields.flight_owner == "true"
        elseif fields.active and fields.fly_enabled then
            uevrFlyOwner = fields.active == "true" and fields.fly_enabled == "true"
        end
    end
end

local function restoreGravity()
    if savedGravity ~= nil and isValid(savedMovement) then
        pcall(function() savedMovement.GravityScale = savedGravity end)
    end
    savedMovement, savedGravity = nil, nil
end
local function captureGravity(cm)
    if savedMovement and objAddr(cm) ~= objAddr(savedMovement) then restoreGravity() end
    if savedGravity == nil then savedMovement, savedGravity = cm, cm.GravityScale end
end

local limits = {MaxWalkSpeed=0, MaxFlySpeed=0, MaxAcceleration=0, BrakingDecelerationWalking=100000}
local function restoreMovement(l)
    local cm, old = l.cm, l.original
    if old and isValid(cm) then
        if old.mode ~= nil then
            pcall(function() cm:SetMovementMode(old.mode, old.custom or 0) end)
        end
        for field in pairs(limits) do
            if old[field] ~= nil then pcall(function() cm[field] = old[field] end) end
        end
        if old.velocity then pcall(function() cm.Velocity = old.velocity end) end
    end
    l.cm, l.original, l.frozen = nil, nil, false
end
local function freezeMovement(l, cm)
    if not isValid(cm) then return end
    if not l.original or objAddr(l.cm) ~= objAddr(cm) then
        restoreMovement(l)
        local old = {}
        l.cm, l.original = cm, old
        pcall(function() old.mode = cm.MovementMode end)
        pcall(function() old.custom = cm.CustomMovementMode end)
        pcall(function()
            local v = cm.Velocity
            old.velocity = {X=v.X, Y=v.Y, Z=v.Z} -- never retain a live struct reference
        end)
        for field in pairs(limits) do pcall(function() old[field] = cm[field] end) end
    end
    pcall(captureGravity, cm)
    local ok, result = pcall(function()
        if l.original.mode == nil then return false end
        return cm:DisableMovement()
    end)
    l.frozen = ok and result ~= false
    for field, value in pairs(limits) do
        if l.original[field] == nil or not pcall(function() cm[field] = value end) then l.frozen=false end
    end
    if not pcall(function() cm.GravityScale = 0 end) then l.frozen=false end
    pcall(function() cm:StopMovementImmediately() end)
    if not pcall(function() cm.Velocity = {X=0,Y=0,Z=0} end) then l.frozen=false end
end

local function blockActor(l, actor, flag, reassert)
    if not l[flag] or reassert then
        local known, enabled = pcall(function() return actor:InputEnabled() end)
        if known and enabled == false then return end
        local readable, original = pcall(function() return actor.bInputEnabled end)
        if readable and original == false then return end
        local ok, result = pcall(function() return actor:DisableInput(l.pc) end)
        if ok and result ~= false then l[flag] = true end
    end
end
local function blockComponent(l, actor)
    pcall(function()
        local component = actor.InputComponent
        local id = objAddr(component)
        if id and component:IsActive() then
            component:Deactivate()
            l.components[id] = component
        end
    end)
end

-- UE ignore flags stack. Release only the layers acquired by this helper.
local function unlock()
    local l = inputLock
    restoreMovement(l)
    if isValid(l.pc) then
        if l.move then pcall(function() l.pc:SetIgnoreMoveInput(false) end) end
        if l.look then pcall(function() l.pc:SetIgnoreLookInput(false) end) end
        if l.controllerDisabled then pcall(function() l.pc:EnableInput(l.pc) end) end
        if l.disabled and isValid(l.pawn) then pcall(function() l.pawn:EnableInput(l.pc) end) end
    end
    for _, component in pairs(l.components or {}) do
        if isValid(component) then pcall(function() component:Activate(false) end) end
    end
    inputLock = {}
end
local function syncFlyInput(pc, pawn, reassert)
    if not isValid(pc) or not isValid(pawn) then return end
    if inputLock.id ~= objAddr(pc) or inputLock.player ~= objAddr(pawn) then unlock() end
    if not (freeFlyOn or viewGuard) then
        if inputLock.pc then unlock() end
        return
    end
    local l = inputLock
    l.pc, l.pawn, l.id, l.player = pc, pawn, objAddr(pc), objAddr(pawn)
    pcall(function()
        if not pc:IsMoveInputIgnored() then pc:SetIgnoreMoveInput(true); l.move = true end
    end)
    pcall(function()
        if not pc:IsLookInputIgnored() then pc:SetIgnoreLookInput(true); l.look = true end
    end)
    if viewGuard then
        l.components = l.components or {}
        pcall(function() freezeMovement(l, pawn.CharacterMovement) end)
        blockActor(l, pawn, "disabled", reassert)
        blockActor(l, pc, "controllerDisabled", reassert)
        blockComponent(l, pawn)
        blockComponent(l, pc)
        -- Keep PlayerInput attached. Flush queued actions without clearing mappings,
        -- removing tick callbacks, or affecting the panel's file command channel.
        pcall(function() pc.PlayerInput:FlushPressedKeys() end)
        pcall(function() pc:FlushPressedKeys() end)
    end
end

-- Require consecutive stationary, grounded capsule samples. Never promote a
-- requested teleport coordinate or a suspended flight position to lastSafePos.
local function rememberSafe(pawn, map)
    if freeFlyOn or pendingTp or tpHoldTicks > 0 or map == "" then safeTicks = 0; return end
    local ok, pos = pcall(function()
        local cm = pawn.CharacterMovement
        if not pawn:GetActorEnableCollision() or not cm:IsMovingOnGround() then return end
        local floor = cm.CurrentFloor
        if not floor.bWalkableFloor or not floor.bBlockingHit or floor.HitResult.bStartPenetrating then return end
        local v = pawn:K2_GetActorLocation()
        if not (math.abs(v.X)<1e8 and math.abs(v.Y)<1e8 and math.abs(v.Z)<1e8) then return end
        return {x=v.X,y=v.Y,z=v.Z,map=map,yaw=pawn:K2_GetActorRotation().Yaw}
    end)
    if not ok or not pos then safeTicks = 0; return end
    local a = safeCandidate
    if not a or a.map ~= map or (a.x-pos.x)^2+(a.y-pos.y)^2+(a.z-pos.z)^2>4 then safeTicks=0 end
    safeCandidate, safeTicks = pos, safeTicks+1
    if safeTicks >= 3 then
        lastSafePos = pos
        floorZ = math.min(mapFloor(map) or pos.z-200, pos.z-200)
    end
end

local function setFreeFly(on)
    local pawn, pc = getWukong()
    if not pawn then return false end
    if on == freeFlyOn then
        syncFlyInput(pc, pawn)
        return true
    end
    local cm = pawn.CharacterMovement
    if not isValid(cm) then return false end
    if on then
        captureGravity(cm)
        if viewGuard then syncFlyInput(pc, pawn) end
        runGM(pawn, "gme.do fly 0")
    end
    local ok = pcall(function()
        cm:StopMovementImmediately()
        cm.Velocity = { X = 0, Y = 0, Z = 0 }
        cm.GravityScale = (on or viewGuard or tpHoldTicks > 0) and 0 or (savedGravity or 1.0)
        -- Keep capsule collision for swept flight and verified return.
    end)
    if ok then
        if not on and not viewGuard and tpHoldTicks == 0 then restoreGravity() end
        freeFlyOn = on
        syncFlyInput(pc, pawn)
        publish()
        log("CleanFreeFly=" .. tostring(freeFlyOn))
    end
    return ok
end

local function stopFall(cm)
    cm.GravityScale = 0
    cm:StopMovementImmediately()
    cm.Velocity = { X = 0, Y = 0, Z = 0 }
end

local function endHold(pawn)
    tpHoldTicks = 0
    if not freeFlyOn and not viewGuard then restoreGravity() end
end

local function freeFlyTick()
    refreshFlyOwner()
    local now = os.clock()
    local dt = now - (lastFlyTime or now)
    lastFlyTime = now
    local pawn, pc = getWukong()
    if not pawn then
        if boundPawn or inputLock.pc then
            restoreGravity()
            boundPawn, tpHoldTicks, safeTicks = nil, 0, 0
            generation = generation+1
            unlock()
            publish()
        end
        return
    end
    local id = objAddr(pawn)
    if id ~= boundPawn then
        boundPawn, boundMap, generation = id, currentMap(pawn), generation+1
        restoreGravity()
        tpHoldTicks, safeTicks = 0, 0
        floorZ = mapFloor(boundMap)
        if viewGuard then protectPlayer(pawn) end
        if hideWukongOn then applyWukongHidden(pawn,true) end
        if viewGuard then hudHidden=runGM(pawn,"gme.do hidehud 1") end
        publish()
    end
    syncFlyInput(pc, pawn)
    if not freeFlyOn and tpHoldTicks == 0 then
        if not viewGuard then rememberSafe(pawn, boundMap) end
        return
    end
    local cm = pawn.CharacterMovement
    if not isValid(cm) then return end
    if not viewGuard then
        captureGravity(cm)
        stopFall(cm)
    end

    -- Count game-thread callbacks only, even after a long injection stall.
    if tpHoldTicks > 0 then
        tpHoldTicks = tpHoldTicks - 1
        if tpHoldTicks == 0 then endHold(pawn); publish() end
        return
    end
    -- Only the UEVR camera moves the player.
end

local function place(pawn, target)
    if not isValid(pawn) then return false end
    audioLanding = nil
    if viewGuard then protectPlayer(pawn) end -- before entering an encounter volume
    generation = generation + 1
    tpHoldTicks = 120
    publish()
    local ok, placed = pcall(function()
        local cm = pawn.CharacterMovement
        if not isValid(cm) then return false end
        captureGravity(cm)
        stopFall(cm)
        local rot = pawn:K2_GetActorRotation()
        local yaw = target.yaw or rot.Yaw
        -- TeleportTo checks encroachment and can refuse a blocked destination.
        return pawn:K2_TeleportTo({X=target.x,Y=target.y,Z=target.z},{Pitch=0,Yaw=yaw,Roll=0})
    end)
    if not ok or not placed then endHold(pawn); publish(); return false end
    local _, pc = getWukong()
    syncFlyInput(pc, pawn, true)
    if hideWukongOn then applyWukongHidden(pawn, true) end
    if viewGuard then
        hudHidden=runGM(pawn, "gme.do hidehud 1")
        mutePlayerAudio(pawn)
        scheduleAudioStops(pawn)
        clearAllOtherActors(pawn)
    end
    if clearSceneLoopOn then
        local nowT = os.clock()
        clearFollowUps = { nowT + 0.5, nowT + 2.0, nowT + 4.0, nowT + 8.0 }
    end
    return true
end

-- This code runs inside the game helper, after the shared flight functions.
-- Bind every request to the current Lua instance and expire it after 4 seconds.
local tourId = ("%d_%d"):format(os.time(), math.floor(os.clock()*1000000))
local function atPoint(pawn, target, radius)
    if not pawn or not target or currentMap(pawn) ~= target.map then return false end
    local v = pawn:K2_GetActorLocation()
    return (v.X-target.x)^2+(v.Y-target.y)^2+(v.Z-target.z)^2 <= radius^2
end
local function canStart(pawn)
    return not viewGuard and safeTicks >= 3 and boundPawn == objAddr(pawn)
        and atPoint(pawn, VIEWPOINTS[1], 1500) and atPoint(pawn,lastSafePos,5)
end

local function dispatch(line)
    local pawn = getWukong()
    if not pawn then return "NO_PLAYER" end
    if line == "purefp 1" then
        if not canStart(pawn) then return "NOT_GROUNDED_IN_HALL" end
    elseif line == "purefp 0" then
        if (not viewGuard and sessionMode~="0") or not atPoint(pawn,lastSafePos,10) then return "RETURN_FIRST" end
    elseif line == "safeback" then
        if not viewGuard or not lastSafePos or currentMap(pawn) ~= lastSafePos.map then return "NO_SAFE_POINT" end
        return place(pawn,lastSafePos) and "OK:safeback" or "SAFE_POINT_BLOCKED"
    else
        local id = tonumber(line:match("^tpview ([123])$"))
        local target = VIEWPOINTS[id]
        if not target or not viewGuard or currentMap(pawn) ~= target.map then return "DENIED" end
        if not place(pawn,target) then return "TP_FAILED" end
        return hudHidden and ("OK_SAME_MAP:"..id) or "PARTIAL:hidehud"
    end
    local op,arg = "purefp",line:sub(-1)
        local want = arg == "1" or (arg == "toggle" and not viewGuard)
        local guard = want and op ~= "purecam"
        viewGuard, clearSceneLoopOn, sessionMode = guard, want, want and "1" or "0"
        local protectionOK
        if guard then protectionOK = protectPlayer(pawn) else protectionOK = releaseProtection(pawn) end
        if not want then
            pendingTp, clearFollowUps = nil, {}
            if tpHoldTicks > 0 then endHold(pawn) end
        end
        generation = generation+1
        local called, flyOK = pcall(setFreeFly, guard)
        flyOK = called and flyOK
        if not guard then
            freeFlyOn = false
            unlock()
            if tpHoldTicks == 0 then restoreGravity() end
            if not want then restoreActors() end
        end
        publish()
        local hudOK = runGM(pawn, "gme.do hidehud " .. (want and 1 or 0))
        if hudOK then hudHidden = want end
        local modelOK = setWukongHidden(want)
        if want then clearAllOtherActors(pawn) end
        local status = (hudOK and modelOK and protectionOK and flyOK and markerOK and (not guard or
            (inputLock.disabled and inputLock.controllerDisabled and inputLock.frozen))) and "OK:" or "PARTIAL:"
        return status .. op .. "=" .. tostring(want) .. ":parts=" .. tostring(hiddenParts) .. ":cleared=" .. tostring(lastClearedCount) .. ":fly=" .. tostring(freeFlyOn)

end

local function execute(request)
    local id,stamp,nonce,line = request:match("^([%d_]+) (%d+) (%x+) ([^\r\n]+)$")
    if id ~= tourId or math.abs(os.time()-tonumber(stamp)) > 4 then return end
    local ok,result = pcall(dispatch,line)
    lastCmd = nonce .. ":" .. (ok and result or "ERROR")
end

local function poll()
    local player = getWukong()
    if player then
        if not viewGuard and gmBefore then releaseProtection(player) end
        local map = currentMap(player)
        if map ~= boundMap then
            boundMap, floorZ, generation, safeTicks = map, mapFloor(map), generation+1, 0
            if tpHoldTicks > 0 then endHold(player) end
            local _, controller = getWukong()
            syncFlyInput(controller,player,true)
            if viewGuard then protectPlayer(player, true) end
            if hideWukongOn then applyWukongHidden(player,true) end
        end
    end
    publish()
    if #clearFollowUps > 0 and clearSceneLoopOn then
        local nowT = os.clock()
        local rem = {}
        local ran = false
        for _, ts in ipairs(clearFollowUps) do
            if nowT >= ts then ran = true else rem[#rem + 1] = ts end
        end
        clearFollowUps = rem
        if ran then
            local pawn = getWukong()
            if pawn then
                if viewGuard then protectPlayer(pawn) end
                clearAllOtherActors(pawn)
            end
        end
    end
    local raw = readText(CMD_FILE)
    if not raw or not raw:find("%S") then return end
    if not writeText(CMD_FILE, "") then return end
    execute(raw)
end

local function record()
    -- Full visibility refresh belongs to explicit toggles, pawn/map changes and
    -- landings. Re-scanning every mesh on the game thread stalls both eyes.
    local pawn, pc = getWukong()
    -- Unreal counts game frames before any display-side frame generation.
    local engineFrame = ""
    if pawn then
        pcall(function()
            local system = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
            if isValid(system) and system.GetFrameCount then
                engineFrame = tostring(system:GetFrameCount())
            end
        end)
    end
    local coords = "x=\ny=\nz=\nyaw="
    local camDelta = "unavailable"
    local camera = "cam_yaw=\ncam_pitch=\ncam_x=\ncam_y=\ncam_z="
    if pawn then
        pcall(function()
            local loc = pawn:K2_GetActorLocation()
            local rot = pawn:K2_GetActorRotation()
            coords = string.format("x=%.2f\ny=%.2f\nz=%.2f\nyaw=%.2f", loc.X, loc.Y, loc.Z, rot.Yaw)
            if isValid(pc) and isValid(pc.PlayerCameraManager) then
                local cl = pc.PlayerCameraManager:GetCameraLocation()
                local cr = pc.PlayerCameraManager:GetCameraRotation()
                if cl and cr then
                    camera = string.format("cam_yaw=%.3f\ncam_pitch=%.3f\ncam_x=%.3f\ncam_y=%.3f\ncam_z=%.3f", cr.Yaw, cr.Pitch, cl.X, cl.Y, cl.Z)
                    camDelta = string.format("%.1f,%.1f,%.1f", cl.X - loc.X, cl.Y - loc.Y, cl.Z - loc.Z)
                end
            end
        end)
    end
    local queue = pendingTp and (pendingTp.id .. "@" .. pendingTp.map .. " " .. pendingTp.arrivedTicks .. "/6") or "none"
    writeText(POS_FILE, "tour_id="..tourId.."\ngrounded="..tostring(canStart(pawn)).."\n"..string.format(
        "version=3.12\nmovement_locked=%s\ncontroller_disabled=%s\n%s\nviewguard=%s\nguard_marker=%s\ninput_disabled=%s\nsafe_map=%s\nfp_boom=camarm:%d\nwukong_hidden_parts=%d\ncleared_total=%d\ntp_hold=%s\ntp_hold_ticks=%d\nuevr_fly_owner=%s\ncamera_delta=%s\ncamdist=%d\nflyspeed=%g\ntime=%s\nmap=%s\n%s\nfreefly=%s\nhidehud=%s\nhidewukong=%s\nautoclear=%s\ncleared_actors=%d\nhideenemies=%s\ncleared=%d\npending_tp=%s\nlast_cmd=%s\n",
        tostring(inputLock.frozen == true), tostring(inputLock.controllerDisabled == true),
        camera .. "\npurecam=" .. tostring(pureCamera()) .. "\nsession_mode=" .. sessionMode .. "\nengine_frame=" .. engineFrame, tostring(viewGuard), tostring(markerOK), tostring(inputLock.disabled == true), lastSafePos and lastSafePos.map or "",
        hideWukongOn and not pureCamera() and camArmVal or 0, hiddenParts, clearedTotal, tostring(tpHoldTicks > 0), tpHoldTicks, tostring(uevrFlyOwner), camDelta, camArmVal, flySpeedBase,
        os.date("%Y-%m-%d %H:%M:%S"), currentMap(pawn), coords,
        tostring(freeFlyOn), tostring(hudHidden), tostring(hideWukongOn), tostring(clearSceneLoopOn),
        lastClearedCount, tostring(clearSceneLoopOn), lastClearedCount, queue, lastCmd
    ))
end

LoopInGameThreadWithDelay(25, function() pcall(freeFlyTick) end)
LoopInGameThreadWithDelay(250, function() pcall(poll) end)
LoopInGameThreadWithDelay(1000, function() pcall(record) end)
LoopInGameThreadWithDelay(1500, function()
    pcall(function()
        local pawn = getWukong()
        if not pawn then return end
        if clearSceneLoopOn then clearAllOtherActors(pawn) end
        if viewGuard then
            protectPlayer(pawn)
            local _, pc = getWukong()
            syncFlyInput(pc, pawn, true)
        end
    end)
end)
log("loaded v3.12 - player Wwise audio and GME encounter protection")
