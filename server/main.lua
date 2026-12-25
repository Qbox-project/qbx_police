local serverConfig = require 'config.server'
local sharedConfig = require 'config.shared'
local loaded, clientConfig = pcall(require, 'config.client')
local playerStatus = {}
local casings = {}
local bloodDrops = {}
local fingerDrops = {}
local updatingCops = false
local skillCheckSpeeds = { easy = 1, medium = 1.5, hard = 1.75 }
local alertCooldown = 2000
local maxDepotPrice = 2147483647 -- the depotprice column is a 32-bit integer
---@type table<number, number> game time of the last police alert each client sent
local lastAlerts = {}
---@type table<number, number> game time until which a player may remove their own cuffs
local selfReleaseUntil = {}
---@type table<number, number> keeps two officers who act at once from undoing each other
local cuffLockedUntil = {}
---@type table<number, true> players whose cuffs this resource is changing right now
local cuffChanges = {}
---@type table<number, number> carriers by the player on their shoulder
local carriers = {}
---@type table<number, number> players who last escorted somebody by the player they escorted
local escorters = {}
---@type table<number, { target: number, endsAt: number }> robberies in progress by the robber
local robberies = {}
---@type table<number, true> players who respawned in this tick
local respawned = {}
Plates = {}
MaxAlertLength = 200
IsUsingXTPrison = GetResourceState('xt-prison'):find('start')

if not loaded then
    lib.print.error(('config/client.lua does not load on the server, so police vehicles stay locked and soft cuffs can\'t be broken: %s'):format(clientConfig))
    clientConfig = {}
end

---@param player Player
---@param minGrade? integer
---@return boolean?
function IsLeoAndOnDuty(player, minGrade)
    local job = player.PlayerData.job
    if job and job.type == 'leo' and job.onduty then
        return job.grade.level >= (minGrade or 0)
    end
end

local function isTargetTooFar(src, targetSrc, maxDistance)
    if type(targetSrc) ~= 'number' then return true end
    maxDistance = maxDistance or 2.5
    local playerPed = GetPlayerPed(src)
    local targetPed = GetPlayerPed(targetSrc)
    local playerCoords = GetEntityCoords(playerPed)
    local targetCoords = GetEntityCoords(targetPed)
    if #(playerCoords - targetCoords) > maxDistance then
        return true
    end
end

---@param value any
---@return boolean
local function isFiniteNumber(value)
    return type(value) == 'number' and value == value and value ~= math.huge and value ~= -math.huge
end

---@param coords any
---@return boolean
local function areValidCoords(coords)
    local valueType = type(coords)
    if valueType ~= 'vector3' and valueType ~= 'vector4' and valueType ~= 'table' then return false end
    return isFiniteNumber(coords.x) and isFiniteNumber(coords.y) and isFiniteNumber(coords.z)
end

---@param amount any
---@return boolean
local function isPositiveInteger(amount)
    return type(amount) == 'number' and math.tointeger(amount) ~= nil and amount > 0
end

-- Functions
local function updateBlips()
    local dutyPlayers = {}
    local players = exports.qbx_core:GetQBPlayers()
    for _, player in pairs(players) do
        local playerData = player.PlayerData
        local job = playerData.job
        if (job.type == 'leo' or job.type == 'ems') and job.onduty then
            local source = playerData.source
            local ped = GetPlayerPed(source)
            local coords = GetEntityCoords(ped)
            local heading = GetEntityHeading(ped)
            dutyPlayers[#dutyPlayers + 1] = {
                job = job.name,
                source = source,
                label = playerData.metadata.callsign,
                location = vec4(coords.x, coords.y, coords.z, heading)
            }
        end
    end

    TriggerClientEvent('police:client:UpdateBlips', -1, dutyPlayers)
end

local function generateId(table)
    local id = lib.string.random('11111')
    if not table then return id end
    while table[id] do
        id = lib.string.random('11111')
    end
    return id
end

---@param target Player player who wears the ankle monitor
---@param officerSrc number
function SendTrackerLocation(target, officerSrc)
    local coords = GetEntityCoords(GetPlayerPed(target.PlayerData.source))
    local msg = locale('info.target_location', target.PlayerData.charinfo.firstname, target.PlayerData.charinfo.lastname)
    local alertData = {
        title = locale('info.anklet_location'),
        coords = coords,
        description = msg
    }
    TriggerClientEvent('police:client:TrackerMessage', officerSrc, msg, coords)
    TriggerClientEvent('qb-phone:client:addPoliceAlert', officerSrc, alertData)
end

RegisterNetEvent('police:server:SendTrackerLocation', function(_, requestId)
    local target = exports.qbx_core:GetPlayer(source)
    local officer = type(requestId) == 'number' and exports.qbx_core:GetPlayer(requestId)
    if not target or not target.PlayerData.metadata.tracker or not officer or not IsLeoAndOnDuty(officer) then return end
    SendTrackerLocation(target, requestId)
end)

-- Items
exports.qbx_core:CreateUseableItem('handcuffs', function(source)
    local player = exports.qbx_core:GetPlayer(source)
    if not player.Functions.GetItemByName('handcuffs') then return end
    TriggerClientEvent('police:client:CuffPlayerSoft', source)
end)

exports.qbx_core:CreateUseableItem('moneybag', function(source, item)
    local metadata = item.metadata or item.info
    local cash = type(metadata) == 'table' and tonumber(metadata.cash)
    if not cash then return end
    local player = exports.qbx_core:GetPlayer(source)
    if not player
        or player.PlayerData.job.type == 'leo'
        or not player.Functions.GetItemByName('moneybag')
        or not player.Functions.RemoveItem('moneybag', 1, item.slot)
    then
        return
    end
    if not player.Functions.AddMoney('cash', cash, 'used-moneybag') then
        player.Functions.AddItem('moneybag', 1, item.slot, metadata)
    end
end)

-- Callbacks
lib.callback.register('police:server:isPlayerDead', function(_, playerId)
    local player = exports.qbx_core:GetPlayer(playerId)
    return player.PlayerData.metadata.isdead
end)

lib.callback.register('police:GetPlayerStatus', function(source, targetSrc)
    local officer = exports.qbx_core:GetPlayer(source)
    if not officer or not IsLeoAndOnDuty(officer) then return {} end
    local player = exports.qbx_core:GetPlayer(targetSrc)
    if not player or isTargetTooFar(source, targetSrc, 7.5) then return {} end

    local statList = {}
    local status = playerStatus[targetSrc]
    if type(status) ~= 'table' then return statList end
    for _, statusData in pairs(status) do
        if type(statusData) == 'table' and type(statusData.text) == 'string' and (tonumber(statusData.time) or 0) > 0 then
            statList[#statList + 1] = statusData.text
        end
    end

    return statList
end)

lib.callback.register('police:GetImpoundedVehicles', function(source)
    local player = exports.qbx_core:GetPlayer(source)
    if not player or not IsLeoAndOnDuty(player) then return end
    return FetchImpoundedVehicles()
end)

---@param src number
---@param coords vector3 | vector4
---@param locations? (vector3 | vector4)[]
---@return boolean
local function isAtLocation(src, coords, locations)
    local playerCoords = GetEntityCoords(GetPlayerPed(src))
    for _, location in pairs(locations or {}) do
        if #(playerCoords - location.xyz) <= 10.0 and #(coords.xyz - location.xyz) <= 10.0 then return true end
    end
    return false
end

---@param player Player
---@param model any
---@param coords vector3 | vector4
---@return boolean
local function canTakeOutVehicle(player, model, coords)
    if type(model) ~= 'string' and type(model) ~= 'number' then return false end

    local src = player.PlayerData.source
    local locations = sharedConfig.locations
    if model == clientConfig.policeHelicopter and isAtLocation(src, coords, locations.helicopter) then return true end

    local authorizedVehicles = clientConfig.authorizedVehicles?[player.PlayerData.job.grade.level]
    return (authorizedVehicles?[model] or clientConfig.whitelistedVehicles?[model]) ~= nil
        and isAtLocation(src, coords, locations.vehicle)
end

---@param plate any
---@return string? plate nil if the plate can't be given to a police vehicle
local function getFreePlate(plate)
    if type(plate) ~= 'string' or plate:find('%c') then return end
    plate = qbx.string.trim(plate):sub(1, 8)
    return not IsVehicleOwned(plate) and plate or nil
end

lib.callback.register('qbx_policejob:server:spawnVehicle', function(source, model, coords, plate, giveKeys, vehId)
    local player = exports.qbx_core:GetPlayer(source)
    if not player or not IsLeoAndOnDuty(player) then return end
    if type(coords) ~= 'vector3' and type(coords) ~= 'vector4' then return end

    if vehId then
        if type(vehId) ~= 'number' or not isAtLocation(source, coords, sharedConfig.locations.impound) then return end
        local vehicle = FetchImpoundedVehicle(vehId)
        if not vehicle or not ClaimImpoundedVehicle(vehId) then return end
        model, plate = vehicle.vehicle, vehicle.plate
    else
        if not canTakeOutVehicle(player, model, coords) then return end
        plate = getFreePlate(plate)
        if not plate then return end
    end

    local isSpawned, netId, veh = pcall(qbx.spawnVehicle, {
        model = model,
        spawnSource = coords,
        warp = GetPlayerPed(source)
    })

    if not isSpawned or not netId or netId == 0 or not veh or veh == 0 then
        if not isSpawned then lib.print.error(netId) end
        if vehId then ReturnToImpound(vehId) end
        return
    end

    SetVehicleNumberPlateText(veh, plate)
    if giveKeys == true then exports.qbx_vehiclekeys:GiveKeys(source, veh) end

    if vehId then Entity(veh).state.vehicleid = vehId end
    return netId
end)

local function isPlateFlagged(plate)
    return Plates and Plates[plate] and Plates[plate].isflagged
end


lib.callback.register('police:server:isPlateFlagged', function(_, plate)
    return isPlateFlagged(plate)
end)

local function isPoliceForcePresent()
    local players = exports.qbx_core:GetQBPlayers()
    for _, player in pairs(players) do
        local job = player.PlayerData.job
        if job.type == 'leo' and job.grade.level >= 2 then
            return true
        end
    end
end

lib.callback.register('qbx_police:server:isPoliceForcePresent', isPoliceForcePresent)

if GetConvar('qbx:enablebridge', 'true') == 'true' then
    local QBCore = exports['qb-core']:GetCoreObject()
    ---@deprecated use police:server:isPlateFlagged
    QBCore.Functions.CreateCallback('police:IsPlateFlagged', function(_, cb, plate)
        lib.print.warn(GetInvokingResource(),
            'invoked deprecated callback police:IsPlateFlagged. Use police:server:isPlateFlagged instead.')
        cb(isPlateFlagged(plate))
    end)

    ---@deprecated
    QBCore.Functions.CreateCallback('police:server:IsPoliceForcePresent', function(_, cb)
        lib.print.warn(GetInvokingResource(),
            'invoked deprecated callback police:server:IsPoliceForcePresent. Use lib callback qbx_police:server:isPoliceForcePresent instead')
        cb(isPoliceForcePresent())
    end)
end

-- Events
RegisterNetEvent('police:server:Radar', function(fine)
    local src    = source
    local price  = sharedConfig.radars.speedFines[fine].fine
    local player = exports.qbx_core:GetPlayer(src)
    if not player.Functions.RemoveMoney('bank', math.floor(price), 'Radar Fine') then return end
    exports['Renewed-Banking']:addAccountMoney('police', price)
    exports.qbx_core:Notify(src, locale('info.fine_received', price), 'inform')
end)

---@param text? string
---@param camId? number | string
---@param playerSource? number player to locate, ignored when a client sends the event
---@param coords? vector3 place to report instead of the player's, ignored when a client sends the event
RegisterNetEvent('police:server:policeAlert', function(text, camId, playerSource, coords)
    if type(source) == 'number' then
        if text ~= nil and type(text) ~= 'string' then return end
        if camId ~= nil and type(camId) ~= 'number' and type(camId) ~= 'string' then return end
        local now = GetGameTimer()
        if lastAlerts[source] and now - lastAlerts[source] < alertCooldown then return end

        lastAlerts[source] = now
        text = text and text:sub(1, MaxAlertLength)
        camId = type(camId) == 'string' and camId:sub(1, MaxAlertLength) or camId
        playerSource, coords = source, nil
    end

    text = text or locale('info.new_call')
    local ped = playerSource and GetPlayerPed(playerSource) or 0
    if not coords and ped ~= 0 then coords = GetEntityCoords(ped) end
    local players = exports.qbx_core:GetQBPlayers()
    for k, v in pairs(players) do
        if IsLeoAndOnDuty(v) then
            if not coords then
                exports.qbx_core:Notify(k, camId and text .. locale('info.camera_id') .. camId or text, 'inform')
            elseif camId then
                local alertData = {
                    title = locale('info.new_call'),
                    coords = coords,
                    description = text ..
                        locale('info.camera_id') .. camId
                }
                TriggerClientEvent('qb-phone:client:addPoliceAlert', k, alertData)
                TriggerClientEvent('police:client:policeAlert', k, coords, text, camId)
            else
                local alertData = { title = locale('info.new_call'), coords = coords, description = text }
                TriggerClientEvent('qb-phone:client:addPoliceAlert', k, alertData)
                TriggerClientEvent('police:client:policeAlert', k, coords, text)
            end
        end
    end
end)

RegisterNetEvent('police:server:TakeOutImpound', function(plate, garage)
    local src = tonumber(source)
    if not src then return end
    local player = exports.qbx_core:GetPlayer(src)
    if not player or not IsLeoAndOnDuty(player) or type(plate) ~= 'string' then return end
    local playerCoords = GetEntityCoords(GetPlayerPed(src))
    if #(playerCoords - sharedConfig.locations.impound[garage]) > 10.0 then return end

    Unimpound(plate)
    exports.qbx_core:Notify(src, locale('success.impound_vehicle_removed'), 'success')
end)

RegisterNetEvent('qbx_police:server:storeVehicle', function()
    local src = source
    local player = exports.qbx_core:GetPlayer(src)
    if not player then return end
    if not IsLeoAndOnDuty(player) then
        return exports.qbx_core:Notify(src, locale('error.on_duty_police_only'), 'error')
    end

    local vehicle = GetVehiclePedIsIn(GetPlayerPed(src), false)
    if vehicle == 0 then return end

    local coords, locations = GetEntityCoords(vehicle), sharedConfig.locations
    if not isAtLocation(src, coords, locations.vehicle)
        and not isAtLocation(src, coords, locations.impound)
        and not isAtLocation(src, coords, locations.helicopter)
    then
        return
    end

    ForgetVehiclePosition(qbx.getVehiclePlate(vehicle))
    exports.qbx_core:DeleteVehicle(vehicle)
end)

---@param carrier number
---@return number? target
local function getCarriedPlayer(carrier)
    for target, src in pairs(carriers) do
        if src == carrier then return target end
    end
end

---@param target number
local function stopCarrying(target)
    local carrier = carriers[target]
    if not carrier then return end
    carriers[target] = nil
    TriggerClientEvent('police:client:GetKidnappedTarget', target, carrier, false)
    TriggerClientEvent('police:client:GetKidnappedDragger', carrier, target, false)
end

---@param src number carrier or carried player
local function endCarry(src)
    stopCarrying(src)
    local target = getCarriedPlayer(src)
    if target then stopCarrying(target) end
end

---@param src number escorting or escorted player who leaves
local function endEscort(src)
    escorters[src] = nil
    for target, escorter in pairs(escorters) do
        if escorter == src then
            escorters[target] = nil
            TriggerClientEvent('police:client:GetEscorted', target, src, false)
        end
    end
end

RegisterNetEvent('qbx_police:server:carryEnded', function()
    stopCarrying(source)
end)

---@param player Player
---@param isCuffed boolean
local function setCuffed(player, isCuffed)
    local src = player.PlayerData.source
    if not isCuffed then
        selfReleaseUntil[src] = nil
        cuffLockedUntil[src] = nil
    end
    cuffChanges[src] = true
    player.Functions.SetMetaData('ishandcuffed', isCuffed)
    cuffChanges[src] = nil
end

---@param player? Player
local function releaseCuffs(player)
    if not player or not player.PlayerData.metadata.ishandcuffed then return end
    local src = player.PlayerData.source
    TriggerClientEvent('police:client:GetCuffed', src, src, false, false)
    setCuffed(player, false)
end

---@return number milliseconds the skill check to break out of cuffs can take, with some room for latency
local function getBreakOutTime()
    local difficulty = clientConfig.breakCuffsDifficulty
    if type(difficulty) ~= 'table' or not difficulty[1] then difficulty = { difficulty } end

    local time = 5000
    for i = 1, #difficulty do
        -- At speed 1 a round takes 2 seconds, but before ox_lib 3.32.5 around 12 on a slow client
        time += 12000 / (skillCheckSpeeds[difficulty[i]] or difficulty[i].speedMultiplier or 1)
    end
    return time
end

---Players can cuff themselves, but only remove cuffs they put on themselves or are breaking out of.
---@param src number
---@param isCuffed boolean
---@return boolean isAllowed
local function setOwnCuffs(src, isCuffed)
    local player = exports.qbx_core:GetPlayer(src)
    if not player or type(isCuffed) ~= 'boolean' then return false end
    if isCuffed == (player.PlayerData.metadata.ishandcuffed or false) then return true end

    if isCuffed then
        selfReleaseUntil[src] = math.huge
    elseif (selfReleaseUntil[src] or 0) < GetGameTimer() and not IsPlayerAceAllowed(src, 'mod') then
        return false
    end
    setCuffed(player, isCuffed)
    return true
end

lib.callback.register('qbx_police:server:setOwnCuffs', setOwnCuffs)

RegisterNetEvent('police:server:SetHandcuffStatus', function(isHandcuffed)
    setOwnCuffs(source, isHandcuffed)
end)

AddEventHandler('qbx_core:server:onSetMetaData', function(key, oldValue, value, src)
    if key == 'ishandcuffed' then
        Player(src).state.invBusy = value
        if oldValue and not value and not cuffChanges[src] then
            selfReleaseUntil[src] = nil
            cuffLockedUntil[src] = nil
            TriggerClientEvent('police:client:GetCuffed', src, src, false, false)
        end
    end
    -- MDTs jail players without police:server:JailPlayer, and unlike injail no client event changes this key
    if key == 'criminalrecord' and type(value) == 'table' and value.hasRecord and not IsUsingXTPrison then
        local player = exports.qbx_core:GetPlayer(src)
        if player and (tonumber(player.PlayerData.metadata.injail) or 0) > 0 then releaseCuffs(player) end
    end
    if not value or key ~= 'ishandcuffed' and key ~= 'isdead' and key ~= 'inlaststand' then return end
    local target = getCarriedPlayer(src)
    if target then stopCarrying(target) end
end)

AddEventHandler('QBCore:Server:PlayerLoaded', function(player)
    if player.PlayerData.metadata.ishandcuffed then setCuffed(player, false) end
end)

AddEventHandler('QBCore:Server:OnPlayerUnload', function(src)
    endCarry(src)
    endEscort(src)
    local player = exports.qbx_core:GetPlayer(src)
    if player and player.PlayerData.metadata.ishandcuffed then setCuffed(player, false) end
end)

AddEventHandler('qbx_medical:server:playerRespawned', function(src)
    respawned[src] = true
    Wait(0) -- a refusal is announced right after this event
    if not respawned[src] then return end

    respawned[src] = nil
    releaseCuffs(exports.qbx_core:GetPlayer(src))
end)

AddEventHandler('qbx_medical:server:respawnRefused', function(src)
    respawned[src] = nil
end)

AddEventHandler('playerDropped', function()
    endCarry(source)
    endEscort(source)
    robberies[source] = nil
    selfReleaseUntil[source] = nil
    cuffLockedUntil[source] = nil
    lastAlerts[source] = nil
end)

lib.callback.register('police:server:CuffPlayer', function(src, cuffedSrc, isSoftcuff)
    if isTargetTooFar(src, cuffedSrc) then return end

    local player = exports.qbx_core:GetPlayer(src)
    if not player then return end
    local metadata = player.PlayerData.metadata
    if metadata.ishandcuffed or metadata.isdead or metadata.inlaststand then return end
    local cuffedPlayer = exports.qbx_core:GetPlayer(cuffedSrc)
    if not cuffedPlayer or not player.Functions.GetItemByName('handcuffs') then return end

    local target, now = cuffedPlayer.PlayerData.source, GetGameTimer()
    if target == player.PlayerData.source or (cuffLockedUntil[target] or 0) > now then return end

    local isCuffed = not cuffedPlayer.PlayerData.metadata.ishandcuffed or selfReleaseUntil[target] == math.huge
    local canBreakOut = isCuffed and isSoftcuff and clientConfig.breakCuffs == true
    selfReleaseUntil[target] = canBreakOut and now + getBreakOutTime() or nil
    TriggerClientEvent('police:client:GetCuffed', target, player.PlayerData.source, isSoftcuff, isCuffed)
    setCuffed(cuffedPlayer, isCuffed)
    cuffLockedUntil[target] = now + 2500

    return true, isCuffed
end)

RegisterNetEvent('police:server:EscortPlayer', function(escortSrc)
    local src = source
    if isTargetTooFar(src, escortSrc) then return end

    local player = exports.qbx_core:GetPlayer(src)
    if not player then return end
    local escortPlayer = exports.qbx_core:GetPlayer(escortSrc)
    if not escortPlayer then return end

    if (player.PlayerData.job.type == 'leo' or player.PlayerData.job.type == 'ems') or (escortPlayer.PlayerData.metadata.ishandcuffed or escortPlayer.PlayerData.metadata.isdead or escortPlayer.PlayerData.metadata.inlaststand) then
        escorters[escortPlayer.PlayerData.source] = player.PlayerData.source
        TriggerClientEvent('police:client:GetEscorted', escortPlayer.PlayerData.source, player.PlayerData.source)
    else
        exports.qbx_core:Notify(src, locale('error.not_cuffed_dead'), 'error')
    end
end)

RegisterNetEvent('police:server:KidnapPlayer', function(kidnapedSrc)
    local src = source
    local carriedPlayer = getCarriedPlayer(src)
    if carriedPlayer then return stopCarrying(carriedPlayer) end

    if isTargetTooFar(src, kidnapedSrc) then return end
    local player = exports.qbx_core:GetPlayer(source)
    local escortPlayer = exports.qbx_core:GetPlayer(kidnapedSrc)
    if not player or not escortPlayer then return end

    local target = escortPlayer.PlayerData.source
    if carriers[target] then return stopCarrying(target) end

    if escortPlayer.PlayerData.metadata.ishandcuffed or escortPlayer.PlayerData.metadata.isdead or escortPlayer.PlayerData.metadata.inlaststand then
        carriers[target] = player.PlayerData.source
        TriggerClientEvent('police:client:GetKidnappedTarget', target, player.PlayerData.source, true)
        TriggerClientEvent('police:client:GetKidnappedDragger', player.PlayerData.source, target, true)
    else
        exports.qbx_core:Notify(src, locale('error.not_cuffed_dead'), 'error')
    end
end)

RegisterNetEvent('police:server:SetPlayerOutVehicle', function(targetSrc)
    local src = source
    if isTargetTooFar(src, targetSrc) then return end

    local escortPlayer = exports.qbx_core:GetPlayer(targetSrc)
    if not escortPlayer then return end
    local metadata = escortPlayer.PlayerData.metadata
    if not (metadata.ishandcuffed or metadata.isdead or metadata.inlaststand) then
        return exports.qbx_core:Notify(src, locale('error.not_cuffed_dead'), 'error')
    end

    TriggerClientEvent('police:client:SetOutVehicle', escortPlayer.PlayerData.source)
end)

RegisterNetEvent('police:server:PutPlayerInVehicle', function(targetSrc)
    local src = source
    if isTargetTooFar(src, targetSrc) then return end

    local escortPlayer = exports.qbx_core:GetPlayer(targetSrc)
    if not escortPlayer then return end
    local metadata = escortPlayer.PlayerData.metadata

    if not (metadata.ishandcuffed or metadata.isdead or metadata.inlaststand) then
        return exports.qbx_core:Notify(src, locale('error.not_cuffed_dead'), 'error')
    end

    TriggerClientEvent('police:client:PutInVehicle', escortPlayer.PlayerData.source)
end)

RegisterNetEvent('police:server:BillPlayer', function(targetSrc, price)
    local src = source
    if isTargetTooFar(src, targetSrc) then return end

    local player = exports.qbx_core:GetPlayer(src)
    if not player then return end
    if not IsLeoAndOnDuty(player) then
        return exports.qbx_core:Notify(src, locale('error.on_duty_police_only'), 'error')
    end
    if not isPositiveInteger(price) then
        return exports.qbx_core:Notify(src, locale('error.amount_higher'), 'error')
    end
    local targetPlayer = exports.qbx_core:GetPlayer(targetSrc)
    if not targetPlayer then return end

    if not targetPlayer.Functions.RemoveMoney('bank', price, 'paid-bills') then return end
    exports['Renewed-Banking']:addAccountMoney('police', price)
    exports.qbx_core:Notify(targetPlayer.PlayerData.source, locale('info.fine_received', price), 'inform')
end)

if IsUsingXTPrison then
    -- xt-prison handles this event too, but leaves the cuffs on
    RegisterNetEvent('police:server:JailPlayer', function(targetSrc)
        local src = source
        if isTargetTooFar(src, targetSrc, 5.0) then return end

        local player = exports.qbx_core:GetPlayer(src)
        if not player or player.PlayerData.job.type ~= 'leo' then return end
        releaseCuffs(exports.qbx_core:GetPlayer(targetSrc))
    end)
else
    RegisterNetEvent('police:server:JailPlayer', function(targetSrc, time)
        local src = source
        if isTargetTooFar(src, targetSrc) then return end

        local player = exports.qbx_core:GetPlayer(src)
        if not player then return end
        if not IsLeoAndOnDuty(player) then
            return exports.qbx_core:Notify(src, locale('error.on_duty_police_only'), 'error')
        end
        if not isPositiveInteger(time) then
            return exports.qbx_core:Notify(src, locale('error.time_higher'), 'error')
        end
        local targetPlayer = exports.qbx_core:GetPlayer(targetSrc)
        if not targetPlayer then return end

        local currentDate = os.date('*t')
        if currentDate.day == 31 then
            currentDate.day = 30
        end

        releaseCuffs(targetPlayer)
        targetPlayer.Functions.SetMetaData('injail', time)
        targetPlayer.Functions.SetMetaData('criminalrecord', {
            hasRecord = true,
            date = currentDate
        })
        stopCarrying(targetPlayer.PlayerData.source)
        if GetResourceState('qbx_prison') == 'started' then
            exports.qbx_prison:JailPlayer(targetPlayer.PlayerData.source, time)
        elseif GetResourceState('xt-prison') == 'started' then
            -- xt-prison handles this event too
            TriggerClientEvent('police:client:DeEscort', targetPlayer.PlayerData.source)
        else
            TriggerClientEvent('police:client:SendToJail', targetPlayer.PlayerData.source, time)
        end
        exports.qbx_core:Notify(src, locale('info.sent_jail_for', time), 'inform')
    end)
end

RegisterNetEvent('heli:spotlight', function(state)
    TriggerClientEvent('heli:spotlight', -1, source, state)
end)

RegisterNetEvent('police:server:FlaggedPlateTriggered', function(radar, plate, street)
    local src = tonumber(source)
    if not src or not isPlateFlagged(plate) then return end
    local coords = GetEntityCoords(GetPlayerPed(src))
    local players = exports.qbx_core:GetQBPlayers()
    for officerSrc, player in pairs(players) do
        if IsLeoAndOnDuty(player) then
            local alertData = {
                title = locale('info.new_call'),
                coords = coords,
                description = locale(
                    'info.plate_triggered', plate, street, radar)
            }
            TriggerClientEvent('qb-phone:client:addPoliceAlert', officerSrc, alertData)
            TriggerClientEvent('police:client:policeAlert', officerSrc, coords, locale('info.plate_triggered_blip', radar))
        end
    end
end)

RegisterNetEvent('police:server:SearchPlayer', function(targetSrc)
    local src = source
    if isTargetTooFar(src, targetSrc) then return end

    local targetPlayer = exports.qbx_core:GetPlayer(targetSrc)
    if not targetPlayer then return end

    exports.qbx_core:Notify(src, locale('info.searched_success'), 'inform')
    exports.qbx_core:Notify(targetPlayer.PlayerData.source, locale('info.being_searched'), 'inform')
end)

RegisterNetEvent('police:server:SeizeCash', function(targetSrc)
    local src = source
    if isTargetTooFar(src, targetSrc) then return end

    local player = exports.qbx_core:GetPlayer(src)
    if not player then return end
    if not IsLeoAndOnDuty(player) then
        return exports.qbx_core:Notify(src, locale('error.on_duty_police_only'), 'error')
    end
    local targetPlayer = exports.qbx_core:GetPlayer(targetSrc)
    if not targetPlayer then return end

    local moneyAmount = targetPlayer.PlayerData.money.cash
    if moneyAmount <= 0 then
        return exports.qbx_core:Notify(src, locale('info.cash_found', 0), 'inform')
    end

    local hasBag, reason = player.Functions.AddItem('moneybag', 1, false, { cash = moneyAmount })
    if not hasBag then
        if reason == 'inventory_full' then
            return exports.qbx_core:Notify(src, locale('error.no_money_bag_space'), 'error')
        end

        lib.print.error(("Could not add the item 'moneybag' (%s), does it exist in ox_inventory/data/items.lua?"):format(reason))
        return exports.qbx_core:Notify(src, locale('error.seize_cash_failed'), 'error')
    end

    if not targetPlayer.Functions.RemoveMoney('cash', moneyAmount, 'police-cash-seized') then
        exports.ox_inventory:RemoveItem(src, 'moneybag', 1, { cash = moneyAmount }, nil, nil, false)
        return exports.qbx_core:Notify(src, locale('error.seize_cash_failed'), 'error')
    end

    exports.qbx_core:Notify(targetPlayer.PlayerData.source, locale('info.cash_confiscated'), 'inform')
end)

RegisterNetEvent('police:server:SeizeDriverLicense', function(targetSrc)
    local src = source
    local player = exports.qbx_core:GetPlayer(src)
    if not player or type(targetSrc) ~= 'number' then return end
    if not IsLeoAndOnDuty(player) then
        return exports.qbx_core:Notify(src, locale('error.on_duty_police_only'), 'error')
    end
    if not IsLeoAndOnDuty(player, serverConfig.licenseRank) then
        return exports.qbx_core:Notify(src, locale('error.rank_revoke'), 'error')
    end

    local targetPlayer = exports.qbx_core:GetPlayer(targetSrc)
    if not targetPlayer or isTargetTooFar(src, targetSrc) then
        return exports.qbx_core:Notify(src, locale('error.none_nearby'), 'error')
    end

    local licenses = targetPlayer.PlayerData.metadata.licences
    if not licenses or not licenses.driver then
        return exports.qbx_core:Notify(src, locale('error.no_driver_license'), 'error')
    end

    licenses.driver = false
    targetPlayer.Functions.SetMetaData('licences', licenses)
    exports.qbx_core:Notify(targetPlayer.PlayerData.source, locale('info.driving_license_confiscated'), 'inform')
    exports.qbx_core:Notify(src, locale('success.revoke_license'), 'success')
end)

---@param src number
---@param targetSrc any
---@return boolean
local function canRobPlayer(src, targetSrc)
    if type(targetSrc) ~= 'number' or targetSrc == src or isTargetTooFar(src, targetSrc, 5.0) then return false end
    local player = exports.qbx_core:GetPlayer(src)
    local targetPlayer = exports.qbx_core:GetPlayer(targetSrc)
    if not player or not targetPlayer then return false end

    local metadata, targetMetadata = player.PlayerData.metadata, targetPlayer.PlayerData.metadata
    if metadata.ishandcuffed or metadata.isdead or metadata.inlaststand then return false end
    return targetMetadata.ishandcuffed or targetMetadata.isdead
        or lib.callback.await('qbx_police:client:areHandsUp', targetSrc) == true
end

lib.callback.register('qbx_police:server:startRobbery', function(source, targetSrc)
    local isAllowed = canRobPlayer(source, targetSrc)
    robberies[source] = isAllowed and { target = targetSrc, endsAt = GetGameTimer() + 15000 } or nil
    return isAllowed
end)

RegisterNetEvent('police:server:RobPlayer', function(targetSrc)
    local src = source
    if type(targetSrc) ~= 'number' or isTargetTooFar(src, targetSrc) then return end

    local robbery = robberies[src]
    robberies[src] = nil
    local isStarted = robbery and robbery.target == targetSrc and robbery.endsAt > GetGameTimer()
    if not isStarted and not canRobPlayer(src, targetSrc) then
        return exports.qbx_core:Notify(src, locale('error.no_rob'), 'error')
    end

    local player = exports.qbx_core:GetPlayer(src)
    if not player then return end
    local targetPlayer = exports.qbx_core:GetPlayer(targetSrc)
    if not player or not targetPlayer then return end

    local money = targetPlayer.PlayerData.money.cash
    if targetPlayer.Functions.RemoveMoney('cash', money, 'police-player-robbed') then
        player.Functions.AddMoney('cash', money, 'police-player-robbed')
    end

    exports.qbx_core:Notify(targetPlayer.PlayerData.source, locale('info.cash_robbed', money), 'inform')
    exports.qbx_core:Notify(player.PlayerData.source, locale('info.stolen_money', money), 'inform')
end)

---@param indexes any
---@param maxIndex integer
---@return integer[]?
local function sanitizeDamagedParts(indexes, maxIndex)
    if type(indexes) ~= 'table' then return end
    local parts, seen = {}, {}
    for i = 1, maxIndex + 1 do
        local index = math.tointeger(indexes[i])
        if index and index >= 0 and index <= maxIndex and not seen[index] then
            seen[index] = true
            parts[#parts + 1] = index
        end
    end
    return parts
end

---@param tyres any
---@return table<string, 1 | 2 | 3>?
local function sanitizeDamagedTyres(tyres)
    if type(tyres) ~= 'table' then return end
    local damagedTyres = {}
    for i = 0, 7 do
        local state = math.tointeger(tyres[i])
        if state and state >= 1 and state <= 3 then
            damagedTyres[tostring(i)] = state
        end
    end
    return damagedTyres
end

RegisterNetEvent('police:server:Impound', function(plate, fullImpound, price, body, engine, fuel, netId, damage)
    local src = source
    local player = exports.qbx_core:GetPlayer(src)
    if not player or not IsLeoAndOnDuty(player) then return end
    if type(plate) ~= 'string' or type(netId) ~= 'number' then return end

    local vehicle = NetworkGetEntityFromNetworkId(netId)
    if not DoesEntityExist(vehicle) or qbx.getVehiclePlate(vehicle) ~= plate then return end
    if #(GetEntityCoords(GetPlayerPed(src)) - GetEntityCoords(vehicle)) > 10.0 then return end

    price = tonumber(price) or 0
    body, engine, fuel = tonumber(body), tonumber(engine), tonumber(fuel)
    if price < 0 or not isFiniteNumber(price) or not isFiniteNumber(body) or not isFiniteNumber(engine) or not isFiniteNumber(fuel) then return end
    price = math.min(price, maxDepotPrice)

    if IsVehicleOwned(plate) then
        damage = type(damage) == 'table' and damage or {}
        local vehicleDamage = {
            bodyHealth = lib.math.clamp(body, 150, 1000),
            -- a lower engine health would make the vehicle stall or burn as soon as it is retrieved
            engineHealth = lib.math.clamp(engine, 200, 1000),
            tankHealth = lib.math.clamp(GetVehiclePetrolTankHealth(vehicle), 0, 1000),
            fuelLevel = lib.math.clamp(fuel, 0, 100),
            windows = sanitizeDamagedParts(damage.windows, 7),
            doors = sanitizeDamagedParts(damage.doors, 5),
            tyres = sanitizeDamagedTyres(damage.tyres)
        }

        if not fullImpound then
            ImpoundWithPrice(price, body, engine, fuel, plate, vehicleDamage)
            ForgetVehiclePosition(plate)
            exports.qbx_core:Notify(src, locale('info.vehicle_taken_depot', price), 'inform')
        else
            ImpoundForever(body, engine, fuel, plate, vehicleDamage)
            exports.qbx_core:Notify(src, locale('info.vehicle_seized'), 'inform')
        end
    end

    exports.qbx_core:DeleteVehicle(vehicle)
end)

RegisterNetEvent('evidence:server:UpdateStatus', function(data)
    playerStatus[source] = data
end)

RegisterNetEvent('evidence:server:CreateBloodDrop', function(citizenid, bloodtype, coords)
    if type(citizenid) ~= 'string' or type(bloodtype) ~= 'string' or not areValidCoords(coords) then return end

    local bloodId = generateId(bloodDrops)
    bloodDrops[bloodId] = {
        dna = citizenid,
        bloodtype = bloodtype
    }
    TriggerClientEvent('evidence:client:AddBlooddrop', -1, bloodId, citizenid, bloodtype, coords)
end)

RegisterNetEvent('evidence:server:CreateFingerDrop', function(coords)
    local player = exports.qbx_core:GetPlayer(source)
    if not player or not areValidCoords(coords) then return end

    local fingerId = generateId(fingerDrops)
    fingerDrops[fingerId] = player.PlayerData.metadata.fingerprint
    TriggerClientEvent('evidence:client:AddFingerPrint', -1, fingerId, player.PlayerData.metadata.fingerprint, coords)
end)

RegisterNetEvent('evidence:server:ClearBlooddrops', function(bloodDropList)
    if not bloodDropList or not next(bloodDropList) then return end
    for _, v in pairs(bloodDropList) do
        TriggerClientEvent('evidence:client:RemoveBlooddrop', -1, v)
        bloodDrops[v] = nil
    end
end)

RegisterNetEvent('evidence:server:AddBlooddropToInventory', function(bloodId, bloodInfo)
    local src = source
    local player = exports.qbx_core:GetPlayer(src)
    local playerName = player.PlayerData.charinfo.firstname .. ' ' .. player.PlayerData.charinfo.lastname
    local streetName = bloodInfo.street
    local bloodType = bloodInfo.bloodtype
    local bloodDNA = bloodInfo.dnalabel
    local metadata = {}
    metadata.type = 'Blood Evidence'
    metadata.description = 'DNA ID: ' .. bloodDNA
    metadata.description = metadata.description .. '\n\nBlood Type: ' .. bloodType
    metadata.description = metadata.description .. '\n\nCollected By: ' .. playerName
    metadata.description = metadata.description .. '\n\nCollected At: ' .. streetName
    if not exports.ox_inventory:RemoveItem(src, 'empty_evidence_bag', 1) then
        return exports.qbx_core:Notify(src, locale('error.have_evidence_bag'), 'error')
    end
    if exports.ox_inventory:AddItem(src, 'filled_evidence_bag', 1, metadata) then
        TriggerClientEvent('evidence:client:RemoveBlooddrop', -1, bloodId)
        bloodDrops[bloodId] = nil
    end
end)

RegisterNetEvent('evidence:server:AddFingerprintToInventory', function(fingerId, fingerInfo)
    local src = source
    local player = exports.qbx_core:GetPlayer(src)
    local playerName = player.PlayerData.charinfo.firstname .. ' ' .. player.PlayerData.charinfo.lastname
    local streetName = fingerInfo.street
    local fingerprint = fingerInfo.fingerprint
    local metadata = {}
    metadata.type = 'Fingerprint Evidence'
    metadata.description = 'Fingerprint ID: ' .. fingerprint
    metadata.description = metadata.description .. '\n\nCollected By: ' .. playerName
    metadata.description = metadata.description .. '\n\nCollected At: ' .. streetName
    if not exports.ox_inventory:RemoveItem(src, 'empty_evidence_bag', 1) then
        return exports.qbx_core:Notify(src, locale('error.have_evidence_bag'), 'error')
    end
    if exports.ox_inventory:AddItem(src, 'filled_evidence_bag', 1, metadata) then
        TriggerClientEvent('evidence:client:RemoveFingerprint', -1, fingerId)
        fingerDrops[fingerId] = nil
    end
end)

RegisterNetEvent('evidence:server:CreateCasing', function(weapon, serial, coords)
    local currentWeapon = exports.ox_inventory:GetCurrentWeapon(source)
    if not currentWeapon or not areValidCoords(coords) then return end

    local casingId = generateId(casings)
    local serieNumber = currentWeapon.metadata.serial
    if not serieNumber then
        serieNumber = serial
    end
    TriggerClientEvent('evidence:client:AddCasing', -1, casingId, weapon, coords, serieNumber)
end)

RegisterNetEvent('police:server:UpdateCurrentCops', function()
    local amount = 0
    local players = exports.qbx_core:GetQBPlayers()
    if updatingCops then return end
    updatingCops = true
    for _, player in pairs(players) do
        if IsLeoAndOnDuty(player) then
            amount += 1
        end
    end
    TriggerClientEvent('police:SetCopCount', -1, amount)
    updatingCops = false
end)

RegisterNetEvent('evidence:server:ClearCasings', function(casingList)
    if casingList and next(casingList) then
        for _, v in pairs(casingList) do
            TriggerClientEvent('evidence:client:RemoveCasing', -1, v)
            casings[v] = nil
        end
    end
end)

RegisterNetEvent('evidence:server:AddCasingToInventory', function(casingId, casingInfo)
    local src = source
    local player = exports.qbx_core:GetPlayer(src)
    local playerName = player.PlayerData.charinfo.firstname .. ' ' .. player.PlayerData.charinfo.lastname
    local streetName = casingInfo.street
    local ammoType = casingInfo.ammolabel
    local serialNumber = casingInfo.serie
    local metadata = {}
    metadata.type = 'Casing Evidence'
    metadata.description = ammoType and 'Ammo Type: ' .. ammoType .. '\n\n' or ''
    metadata.description = metadata.description .. 'Serial #: ' .. serialNumber
    metadata.description = metadata.description .. '\n\nCollected By: ' .. playerName
    metadata.description = metadata.description .. '\n\nCollected At: ' .. streetName
    if not exports.ox_inventory:RemoveItem(src, 'empty_evidence_bag', 1) then
        return exports.qbx_core:Notify(src, locale('error.have_evidence_bag'), 'error')
    end
    if exports.ox_inventory:AddItem(src, 'filled_evidence_bag', 1, metadata) then
        TriggerClientEvent('evidence:client:RemoveCasing', -1, casingId)
        casings[casingId] = nil
    end
end)

RegisterNetEvent('police:server:showFingerprint', function(playerId)
    local src = source
    local player = exports.qbx_core:GetPlayer(src)
    if not player then return end
    if not IsLeoAndOnDuty(player) then
        return exports.qbx_core:Notify(src, locale('error.on_duty_police_only'), 'error')
    end
    if type(playerId) ~= 'number' or not exports.qbx_core:GetPlayer(playerId) or isTargetTooFar(src, playerId, 5.0) then
        return exports.qbx_core:Notify(src, locale('error.none_nearby'), 'error')
    end

    TriggerClientEvent('police:client:showFingerprint', playerId, src)
    TriggerClientEvent('police:client:showFingerprint', src, playerId)
end)

RegisterNetEvent('police:server:showFingerprintId', function(sessionId)
    local src = source
    local player = exports.qbx_core:GetPlayer(src)
    local otherPlayer = type(sessionId) == 'number' and exports.qbx_core:GetPlayer(sessionId)
    if not player then return end
    if not otherPlayer or not IsLeoAndOnDuty(player) and not IsLeoAndOnDuty(otherPlayer) or isTargetTooFar(src, sessionId, 5.0) then
        return exports.qbx_core:Notify(src, locale('error.none_nearby'), 'error')
    end

    local fid = player.PlayerData.metadata.fingerprint
    TriggerClientEvent('police:client:showFingerprintId', sessionId, fid)
    TriggerClientEvent('police:client:showFingerprintId', src, fid)
end)

RegisterNetEvent('police:server:SetTracker', function(targetId)
    local src = source
    if isTargetTooFar(src, targetId) then return end

    local player = exports.qbx_core:GetPlayer(src)
    if not player then return end
    if not IsLeoAndOnDuty(player) then
        return exports.qbx_core:Notify(src, locale('error.on_duty_police_only'), 'error')
    end
    local target = exports.qbx_core:GetPlayer(targetId)
    if not target then return end

    local trackerMeta = target.PlayerData.metadata.tracker
    if trackerMeta then
        target.Functions.SetMetaData('tracker', false)
        exports.qbx_core:Notify(targetId, locale('success.anklet_taken_off'), 'success')
        exports.qbx_core:Notify(src,
            locale('success.took_anklet_from', target.PlayerData.charinfo.firstname, target.PlayerData.charinfo.lastname),
            'success')
        TriggerClientEvent('police:client:SetTracker', targetId, false)
    else
        target.Functions.SetMetaData('tracker', true)
        exports.qbx_core:Notify(targetId, locale('success.put_anklet'), 'success')
        exports.qbx_core:Notify(src,
            locale('success.put_anklet_on', target.PlayerData.charinfo.firstname, target.PlayerData.charinfo.lastname),
            'success')
        TriggerClientEvent('police:client:SetTracker', targetId, true)
    end
end)

RegisterNetEvent('police:server:IssueFine', function(targetSrc, lawViolated, fineAmount, notes)
    local src = source
    if type(targetSrc) ~= 'number' or not math.tointeger(targetSrc) or targetSrc <= 0 or targetSrc == src
        or type(fineAmount) ~= 'number' or not math.tointeger(fineAmount) or fineAmount < 1 or fineAmount > (sharedConfig.maxFine or 100000)
        or type(lawViolated) ~= 'string' or not lawViolated:find('%S') or #lawViolated > 200
        or (notes ~= nil and (type(notes) ~= 'string' or #notes > 1000)) then
        return exports.qbx_core:Notify(src, locale('error.invalid_fine'), 'error')
    end

    local officer = exports.qbx_core:GetPlayer(src)
    if not officer or not IsLeoAndOnDuty(officer) then
        return exports.qbx_core:Notify(src, locale('error.on_duty_police_only'), 'error')
    end

    local targetPlayer = exports.qbx_core:GetPlayer(targetSrc)
    if not targetPlayer then
        return exports.qbx_core:Notify(src, locale('error.player_not_found'), 'error')
    end
    if GetPlayerPed(src) == 0 or GetPlayerPed(targetSrc) == 0
        or GetPlayerRoutingBucket(src) ~= GetPlayerRoutingBucket(targetSrc) or isTargetTooFar(src, targetSrc, 5.0) then
        return exports.qbx_core:Notify(src, locale('error.target_too_far'), 'error')
    end

    local officerInfo = {
        id = officer.PlayerData.source,
        citizenId = officer.PlayerData.citizenid,
        name = officer.PlayerData.charinfo.firstname .. ' ' .. officer.PlayerData.charinfo.lastname,
        callsign = officer.PlayerData.metadata.callsign or 'N/A'
    }

    if not targetPlayer.Functions.RemoveMoney('bank', fineAmount, 'police-fine') then
        return exports.qbx_core:Notify(src, locale('error.insufficient_funds'), 'error')
    end

    local success, deposited = pcall(function()
        return exports['Renewed-Banking']:addAccountMoney('police', fineAmount)
    end)
    if not success or not deposited then
        targetPlayer.Functions.AddMoney('bank', fineAmount, 'police-fine-refund')
        return exports.qbx_core:Notify(src, locale('error.fine_payment_failed'), 'error')
    end

    exports.qbx_core:Notify(targetPlayer.PlayerData.source,
        locale('success.fine_issued', fineAmount, lawViolated, officerInfo.name, officerInfo.callsign),
        'inform'
    )
    exports.qbx_core:Notify(src,
        locale('success.fine_sent', targetPlayer.PlayerData.charinfo.firstname .. ' ' .. targetPlayer.PlayerData.charinfo.lastname, fineAmount),
        'success'
    )

    if sharedConfig.fineLogger then
        lib.logger(src, 'issue_fine', json.encode({
            officer = officerInfo.name,
            officerCallsign = officerInfo.callsign,
            target = targetPlayer.PlayerData.charinfo.firstname .. ' ' .. targetPlayer.PlayerData.charinfo.lastname,
            amount = fineAmount,
            reason = lawViolated,
            notes = notes
        }))
    end
end)


AddEventHandler('onServerResourceStart', function(resource)
    if resource ~= 'ox_inventory' then return end

    local jobs = {}
    for k, v in pairs(exports.qbx_core:GetJobs()) do
        if v.type == 'leo' then
            jobs[k] = 0
        end
    end

    for i = 1, #sharedConfig.locations.trash do
        exports.ox_inventory:RegisterStash(('policetrash_%s'):format(i), 'Police Trash', 300, 4000000, nil, jobs,
            sharedConfig.locations.trash[i])
    end
    exports.ox_inventory:RegisterStash('policelocker', 'Police Locker', 30, 100000, true)
end)

-- Threads
CreateThread(function()
    Wait(1000)
    for i = 1, #sharedConfig.locations.trash do
        exports.ox_inventory:ClearInventory(('policetrash_%s'):format(i))
    end
    while true do
        Wait(1000 * 60 * 10)
        local curCops = exports.qbx_core:GetDutyCountType('leo')
        TriggerClientEvent('police:SetCopCount', -1, curCops)
    end
end)

CreateThread(function()
    while true do
        Wait(5000)
        updateBlips()
    end
end)
