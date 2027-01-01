-- NGLA Map and Tracking Overhaul: which land the player is in, and its map.
--
-- Morrowind's own outdoor world is there if this edition has a map of it. Other lands are worldspaces of
-- their own with their own coordinates (Cyrodiil for OpenMW); NGLA shows one when
-- its map data is installed under scripts/NGLA/lands/<name>/ and its master is
-- loaded. A land's walled cities may be further worldspaces that share its
-- coordinates: data.worlds lists them all, the land itself first.

local core = require('openmw.core')
local vfs = require('openmw.vfs')

local edition = require('scripts.NGLA.edition')

local OPTIONAL = { 'cyrodiil' }

local M = { list = {} }
if edition.morrowind then
    M.morrowind = {
        key = 'morrowind', title = 'World Map', tileDir = 'textures/NGLA/map/',
        data = require('scripts.NGLA.generated.data'),
        interiors = require('scripts.NGLA.generated.interiors'),
    }
    M.list[1] = M.morrowind
end

local worldOf = {}      -- worldspace id -> { land, number }
local masterOf = {}     -- load order number of a master -> land

local function formNumber(id)
    return tonumber(tostring(id):match('0x(%x+)') or '', 16)
end

-- For every pair of worlds, the world to walk into next: hop[from][to]
local function findWays(gates, count)
    local hop = {}
    for from = 1, count do hop[from] = {} end
    for to = 1, count do
        local reached, queue, i = { [to] = true }, { to }, 1
        while queue[i] do
            for _, g in ipairs(gates) do
                if g[4] == queue[i] and not reached[g[1]] then
                    reached[g[1]] = true
                    hop[g[1]][to] = g[4]
                    queue[#queue + 1] = g[1]
                end
            end
            i = i + 1
        end
    end
    return hop
end

for _, key in ipairs(OPTIONAL) do
    local dir = 'scripts/NGLA/lands/' .. key .. '/'
    if vfs.fileExists(dir .. 'data.lua') and vfs.fileExists(dir .. 'interiors.lua') then
        local data = require('scripts.NGLA.lands.' .. key .. '.data')
        if core.contentFiles.has(data.master) then
            local land = {
                key = key, title = data.title, tileDir = data.tileDir, master = data.master,
                data = data, worlds = data.worlds, gates = data.gates,
                interiors = require('scripts.NGLA.lands.' .. key .. '.interiors'),
                hop = findWays(data.gates, #data.worlds),
            }
            M[key] = land
            M.list[#M.list + 1] = land
            for i, w in ipairs(data.worlds) do
                worldOf[tostring(core.getFormId(data.master, w.id)):lower()] = { land, i }
            end
            local n = formNumber(core.getFormId(data.master, data.worlds[1].id))
            if n then masterOf[math.floor(n / 0x1000000)] = land end
        end
    end
end

-- The land a cell belongs to, and the number of its world on that land's map
-- (nil indoors, and in places the map doesn't cover, like Pale Pass).
-- An outdoor world NGLA has no map for gives nil, nil; so does Morrowind without a map.
function M.of(cell)
    local id = cell.isExterior and cell.worldSpaceId or cell.id
    local s = tostring(id):lower()
    if not s:find('formid', 1, true) then return M.morrowind, M.morrowind and cell.isExterior and 1 or nil end
    if cell.isExterior and worldOf[s] then return worldOf[s][1], worldOf[s][2] end
    local n = formNumber(s)
    return n and masterOf[math.floor(n / 0x1000000)] or nil, nil
end

-- The gate to take from world `from` towards a place at (tx, ty) in world `to`:
-- x, y, or nil if there's no way through.
function M.gateTowards(land, from, to, px, py, tx, ty)
    local nextWorld = land.hop and land.hop[from] and land.hop[from][to]
    if not nextWorld then return nil end
    local best, bestD
    for _, g in ipairs(land.gates) do
        if g[1] == from and g[4] == nextWorld then
            local d = math.sqrt((g[2] - px) ^ 2 + (g[3] - py) ^ 2) + math.sqrt((g[5] - tx) ^ 2 + (g[6] - ty) ^ 2)
            if not bestD or d < bestD then best, bestD = g, d end
        end
    end
    if best then return best[2], best[3] end
    return nil
end

-- Where an interior opens to the outdoors: its own exits, or those of the
-- rooms on the way out where the data says which room comes next.
function M.exitsOf(land, cellName)
    local key = (cellName or ''):lower()
    for _ = 1, 40 do
        local outs = land.interiors.exits[key]
        if outs then return outs end
        local r = land.interiors.route[key]
        if not r or not r[3] then return nil end
        key = r[3]
    end
    return nil
end

return M
