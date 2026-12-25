function IsVehicleOwned(plate)
    local count = MySQL.scalar.await('SELECT count(*) FROM player_vehicles WHERE plate = ?', {plate})
    return count > 0
end

function FetchImpoundedVehicles()
    local result = MySQL.query.await('SELECT id, vehicle, plate, mods, engine, body, fuel FROM player_vehicles WHERE state = 2')
    if result[1] then
        return result
    end
end

---@param id integer
---@return { vehicle: string, plate: string }?
function FetchImpoundedVehicle(id)
    return MySQL.single.await('SELECT vehicle, plate FROM player_vehicles WHERE id = ? AND state = 2', {id})
end

---@param id integer
---@return boolean isClaimed false if somebody else took the vehicle out first
function ClaimImpoundedVehicle(id)
    return MySQL.update.await('UPDATE player_vehicles SET state = 0 WHERE id = ? AND state = 2', {id}) == 1
end

---@param id integer
function ReturnToImpound(id)
    MySQL.update('UPDATE player_vehicles SET state = 2 WHERE id = ? AND state = 0', {id})
end

function Unimpound(plate)
    MySQL.update('UPDATE player_vehicles SET state = 0 WHERE plate = ? AND state = 2', {plate})
end

---@param plate string
---@param damage table ox_lib vehicle properties describing the damage
---@return string? mods the saved properties with only the damage replaced
local function mergeDamage(plate, damage)
    local mods = MySQL.scalar.await('SELECT mods FROM player_vehicles WHERE plate = ?', {plate})
    local properties = json.decode(mods)
    if not properties then return mods end

    for key, value in pairs(damage) do
        properties[key] = value
    end

    return json.encode(properties)
end

---Full vehicle persistence spawns every vehicle that is out at its saved position when the server starts.
---@param plate string
function ForgetVehiclePosition(plate)
    if GetConvar('qbx:vehiclePersistenceType', 'semi') ~= 'full' then return end
    MySQL.update('UPDATE player_vehicles SET coords = NULL WHERE plate = ?', {plate})
end

function ImpoundWithPrice(price, body, engine, fuel, plate, damage)
    MySQL.query('UPDATE player_vehicles SET state = 0, depotprice = @price, body = @body, engine = @engine, fuel = @fuel, mods = @mods WHERE plate = @plate', {
        price = price,
        body = body,
        engine = engine,
        fuel = fuel,
        mods = mergeDamage(plate, damage),
        plate = plate
    })
end

function ImpoundForever(body, engine, fuel, plate, damage)
    MySQL.query('UPDATE player_vehicles SET state = 2, body = @body, engine = @engine, fuel = @fuel, mods = @mods WHERE plate = @plate', {
        body = body,
        engine = engine,
        fuel = fuel,
        mods = mergeDamage(plate, damage),
        plate = plate
    })
end
