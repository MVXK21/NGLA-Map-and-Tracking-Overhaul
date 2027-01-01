-- NGLA Map and Tracking Overhaul: world map window.
--
-- Replaces the built-in Map window.
--   M            open the map on its own (full size); M again closes it (key and pad button are settings)
--   Tab menu     compact map in the built-in map's usual spot (size, place and on/off are settings)
--   drag         pan                 mouse wheel   zoom
--   left-click   a location: popup with Fast Travel and Mark (just Mark if fast travel is off)
--   right-click  drop a pin on empty map / remove a pin
--   search box   type a name, click a result (or press Enter) to jump to it
--   controller   A select, X pin, B close the popup, right stick zoom

local ui = require('openmw.ui')
local util = require('openmw.util')
local self = require('openmw.self')
local async = require('openmw.async')
local input = require('openmw.input')
local storage = require('openmw.storage')
local core = require('openmw.core')
local nearby = require('openmw.nearby')
local types = require('openmw.types')
local I = require('openmw.interfaces')

local trackingSettings = storage.playerSection('SettingsNGLATracking')
local travelSettings = storage.playerSection('SettingsNGLAFastTravel')
local controlSettings = storage.playerSection('SettingsNGLAControls')
local inventoryMapSettings = storage.playerSection('SettingsNGLAInventoryMap')

local lands = require('scripts.NGLA.lands')
local edition = require('scripts.NGLA.edition')
local host = require('scripts.NGLA.host')
local land = lands.list[1]         -- the land whose map is shown: the one the player is in
if not land then return {} end     -- no map of any land is installed
local data = land.data
local inputGuard = require('scripts.NGLA.input_guard')

local searchFocused = false        -- the search box has the keyboard: hotkeys are blocked

local v2 = util.vector2
local rgb = util.color.rgb
local CELL = 8192

local ICONS = 'textures/NGLA/icons/'
local HEADER_H = 28
local SEARCH_W = 240
local ROW_H = 22
local MAX_RESULTS = 8
local ZOOM_MIN, ZOOM_MAX, ZOOM_STEP = 0.06, 8.0, 1.25
local TOWN_ZOOM = 0.7          -- town houses/shops appear at this zoom and closer
local MAX_MARKERS = 900
local DRAG_THRESHOLD = 4       -- pixels the mouse must move before a press becomes a drag
local MAX_TRACKED = 5          -- hard cap (one colour each); the setting picks 1..5

local function mapKey()
    return controlSettings:get('mapKey') or input.KEY.M
end

-- the chosen controller button, or nil ('padLeftShoulder' -> CONTROLLER_BUTTON.LeftShoulder)
local function mapButton()
    local name = controlSettings:get('mapButton')
    if not name or name == 'padNone' then return nil end
    return input.CONTROLLER_BUTTON[name:sub(4)]
end

-- The vanilla map stays locked during character creation. OpenMW only asks a
-- replaced window whether the current screen includes it, so check ourselves.
local function charGenDone()
    return types.Player.isCharGenFinished(self.object)
end

local function maxTracked()
    local n = math.floor(tonumber(trackingSettings:get('maxTracked')) or MAX_TRACKED)
    return math.max(1, math.min(MAX_TRACKED, n))
end
local PIN_REACHED = 600        -- game units: a pin clears when the player gets this close
local PLACE_REACHED = 1500     -- the same for named places in lands whose outdoor cells have no names
local PLACE_SEEN = 3000        -- being this close to such a place counts as having been there
local FAR_FROM_DOOR = 12000    -- indoors, a remembered outdoor spot this far from every exit is out of date
local POPUP_ROW_H = 26
local SURVEY_FRAMES = 5        -- frames to wait for nearby actors to answer the combat/follower check
local UNITS_PER_HOUR = 18000   -- optional time cost: roughly walking pace at the default timescale
local MIN_TRAVEL_HOURS, MAX_TRAVEL_HOURS = 0.25, 72
local STICK_DEADZONE = 0.22
local STICK_ZOOM_RATE = 1.6       -- zoom speed at full stick
local STICK_ZOOM_INTERVAL = 0.05  -- seconds between map redraws while zooming

local LAYOUTS = {
    -- M: centred, large
    full = { relativePosition = v2(0.5, 0.5), anchor = v2(0.5, 0.5), w = 0.62, h = 0.72 },
    -- the Tab menu's map comes from the Inventory Map settings: see compactLayout()
}

local function setting(section, key, default, lo, hi)
    local v = tonumber(section:get(key)) or default
    return math.max(lo, math.min(hi, v))
end

-- the inventory (Tab) map's size and place, kept fully on screen
local function compactLayout()
    local w = setting(inventoryMapSettings, 'width', 0.36, 0.15, 0.9)
    local h = setting(inventoryMapSettings, 'height', 0.37, 0.15, 0.9)
    local x = math.min(setting(inventoryMapSettings, 'posX', 0.63, 0, 1), 1 - w)
    local y = math.min(setting(inventoryMapSettings, 'posY', 0.015, 0, 1), 1 - h)
    return { relativePosition = v2(x, y), anchor = v2(0, 0), w = w, h = h }
end

local function layoutFor(which)
    return which == 'compact' and compactLayout() or LAYOUTS[which]
end

-- identifies a layout, so a changed setting rebuilds the window
local function layoutKey(L)
    return string.format('%.4f,%.4f,%.4f,%.4f', L.relativePosition.x, L.relativePosition.y, L.w, L.h)
end

local COLOR_ENTRANCE = rgb(0.86, 0.22, 0.18)
local COLOR_LANDMARK = rgb(1.0, 0.85, 0.2)
local COLOR_TOWN = rgb(0.55, 0.6, 1.0)
local COLOR_TEXT = rgb(0.87, 0.78, 0.6)
local COLOR_TEXT_DIM = rgb(0.6, 0.55, 0.45)
local COLOR_HIGHLIGHT = rgb(1, 1, 1)
local TRACK_COLORS = {
    rgb(1.0, 0.75, 0.1), rgb(0.2, 0.9, 1.0), rgb(1.0, 0.35, 0.85), rgb(0.45, 1.0, 0.35), rgb(1.0, 0.5, 0.2),
}

-- ------------------------------------------------------------------ state

local zoom = 0.35                  -- screen pixels per map pixel
local center = nil                 -- map-pixel coordinates at the viewport's centre
local lastExteriors = {}           -- land key -> {x, y, yaw}: where the player last stood outdoors there
local tracked = {}                 -- list of {key, name, x, y, pin, color, kind, land, w}; land nil = Morrowind
local pinCounter = 0
local marks = {}                   -- set by other scripts: list of {id, name, land, x, y, w, color = {r, g, b}}

local visible = false
local mode = nil                   -- 'full' | 'compact'
local openSolo = false             -- set by the M key just before opening
local press = nil                  -- {pos, center, moved}
local mouseOff = nil               -- last cursor offset over the map viewport (nil when off it)
local highlight = nil              -- search result being shown: {mx, my}
local hoverText = nil
local searchText = ''
local results = {}
local visited = {}                 -- lowercase names of cells (and their towns) the player has been in
local pendingTravel = nil          -- {loc, wait, hostile, followers}: running after the map closes
local popupLoc = nil               -- location the click popup is open for
local hiddenGates = {}             -- quest gates whose doors don't exist yet (or any more)
local popupButtons, popupHover = nil, nil  -- the open popup's buttons, and the one under the cursor
local popupAnchor = nil            -- where the popup was opened
local frameCount = 0
local lastMousePressFrame = -10    -- so one press of A can't count as both a click and a pad press
local pendingPadClick = nil        -- frame A was pressed, waiting to see if the engine also clicked
local popupHiddenFrame = -10       -- frame the map closed with the popup open
local keepMap, restoreCenter = nil, nil    -- B closes the popup, not the map behind it
local stickZoomTimer, lastWheelFrame = 0, -100

local pendingClose, typedM = false, false
local clearCheckTimer = 0

local root, mapLayer, resultsEl, popupEl
local builtLayout = nil            -- layoutKey of the window as built
local header, placeholder
local viewSize
local shownMarkers = {}            -- markers drawn in the last build, for hit testing
local textures = {}

local function tex(path)
    local t = textures[path]
    if not t then
        t = ui.texture { path = path }
        textures[path] = t
    end
    return t
end

-- ------------------------------------------------------------------ coordinates

local function worldToMap(x, y)
    return (x / CELL - data.minCellX) * data.pxPerCell,
           (data.maxCellY + 1 - y / CELL) * data.pxPerCell
end

local function mapToWorld(mx, my)
    return (mx / data.pxPerCell + data.minCellX) * CELL,
           (data.maxCellY + 1 - my / data.pxPerCell) * CELL
end

-- viewport-relative pixel offset -> map pixels
local function viewToMap(off)
    return center.x + (off.x - viewSize.x / 2) / zoom,
           center.y + (off.y - viewSize.y / 2) / zoom
end

local function clampCenter()
    center = v2(math.max(0, math.min(data.mapWidth, center.x)),
                math.max(0, math.min(data.mapHeight, center.y)))
end

local function layerOffset()
    return v2(math.floor(viewSize.x / 2 - center.x * zoom), math.floor(viewSize.y / 2 - center.y * zoom))
end

-- ------------------------------------------------------------------ player

local function playerSpot()
    local cell = self.cell
    local last = lastExteriors[land.key]
    if cell then
        local here, world = lands.of(cell)
        if here == land and world then
            return self.position.x, self.position.y, self.rotation:getYaw()
        end
        -- indoors: if the player got here some other way than on foot (guild guide, spell),
        -- the remembered spot is somewhere else entirely, so show the building instead
        local outs = here == land and not cell.isExterior and lands.exitsOf(land, cell.name)
        if outs then
            local near, nearD = outs[1], nil
            for _, o in ipairs(last and outs or {}) do
                local d = (o[3] - last.x) ^ 2 + (o[4] - last.y) ^ 2
                if not nearD or d < nearD then near, nearD = o, d end
            end
            if not nearD or nearD > FAR_FROM_DOOR ^ 2 then return near[3], near[4], last and last.yaw or 0 end
        end
    end
    if last then return last.x, last.y, last.yaw end
    return nil
end

local function arrowIndex(yaw)
    local step = 2 * math.pi / 16
    return math.floor((yaw % (2 * math.pi)) / step + 0.5) % 16
end

-- ------------------------------------------------------------------ tracking

-- false for a door the current quest state has disabled (Raven Rock before it's built)
local function locExists(loc)
    return not (loc.g and hiddenGates[loc.g])
end

local function locKey(loc)
    return string.format('%s@%d,%d', loc.n, loc.x, loc.y)
end

local function inThisLand(t)
    return (t.land or 'morrowind') == land.key
end

local function countTracked()
    local n = 0
    for _, t in ipairs(tracked) do if inThisLand(t) then n = n + 1 end end
    return n
end

local function findTracked(key)
    for i, t in ipairs(tracked) do
        if t.key == key and (t.pin or inThisLand(t)) then return i, t end
    end
    return nil
end

local function freeColor()
    for i = 1, #TRACK_COLORS do
        local used = false
        for _, t in ipairs(tracked) do
            if t.color == i and inThisLand(t) then used = true break end
        end
        if not used then return i end
    end
    return 1
end

local function untrack(i, message)
    local t = table.remove(tracked, i)
    if t and message then ui.showMessage(message .. t.name) end
end

local function trackLocation(loc)
    local key = locKey(loc)
    local i = findTracked(key)
    if i then
        untrack(i, 'Stopped tracking: ')
        return
    end
    if countTracked() >= maxTracked() then
        ui.showMessage(string.format('You can track up to %d destinations. Click one to stop tracking it.', maxTracked()))
        return
    end
    tracked[#tracked + 1] = { key = key, name = loc.n, x = loc.x, y = loc.y, color = freeColor(), kind = loc.k,
                               land = land.key, w = loc.w, r = loc.r }
    ui.showMessage('Tracking: ' .. loc.n)
end

local function addPin(x, y)
    if countTracked() >= maxTracked() then
        ui.showMessage(string.format('You can track up to %d destinations. Right-click a pin to remove it.', maxTracked()))
        return
    end
    pinCounter = pinCounter + 1
    tracked[#tracked + 1] = {
        key = 'pin:' .. pinCounter, name = 'Marked spot ' .. pinCounter,
        x = math.floor(x), y = math.floor(y), pin = true, color = freeColor(), land = land.key,
    }
    ui.showMessage('Pin placed. Right-click it to remove.')
end

-- auto-clear: entering a tracked location's entrance cell, standing in a tracked
-- landmark's exterior cell, or getting close to a pin
local function checkReached()
    if #tracked == 0 or trackingSettings:get('autoClear') == false then return end
    local cell = self.cell
    if not cell then return end
    local here, world = lands.of(cell)
    if not here then return end
    local cellName = (cell.name or ''):lower()
    for i = #tracked, 1, -1 do
        local t = tracked[i]
        local dx, dy = self.position.x - t.x, self.position.y - t.y
        if (t.land or 'morrowind') ~= here.key then
            -- in another land: nothing to reach here
        elseif t.pin then
            if world and dx * dx + dy * dy < PIN_REACHED * PIN_REACHED then untrack(i, 'Reached ') end
        elseif here.worlds and world and t.kind == 'l' then
            -- outdoor cells have no names here: inside the city's own world, or close to the place
            local w, reach = t.w or 1, math.max(t.r or 0, PLACE_REACHED)
            if world == w and (w > 1 or dx * dx + dy * dy < reach * reach) then untrack(i, 'Reached ') end
        elseif cellName ~= '' then
            -- "Mournhold" is reached in "Mournhold, Plaza Brindisi Dorom" too
            local n = t.name:lower()
            if cellName == n or cellName:sub(1, #n + 2) == n .. ', ' then untrack(i, 'Reached ') end
        end
    end
end

-- ------------------------------------------------------------------ fast travel

-- other lands' places are kept apart: two lands may use the same name
local function visitKey(where, name)
    return (where.worlds and where.key .. ':' or '') .. name:lower()
end

local function recordVisit()
    local cell = self.cell
    if not cell then return end
    local here, world = lands.of(cell)
    if not here then return end
    if here.worlds and world then              -- outdoor cells have no names here: go by distance
        if world > 1 then visited[visitKey(here, here.worlds[world].name)] = true end
        local p = self.position
        for _, loc in ipairs(here.data.locations) do
            local near = math.max(loc.r or 0, PLACE_SEEN)
            if loc.k == 'l' and (loc.w or 1) == world and math.abs(loc.x - p.x) < near
               and math.abs(loc.y - p.y) < near then
                visited[visitKey(here, loc.n)] = true
            end
        end
        return
    end
    local name = (cell.name or ''):lower()
    if name == '' or visited[visitKey(here, name)] then return end
    visited[visitKey(here, name)] = true
    local town = name:match('^([^,]+),')       -- "balmora, guild of mages" also counts as Balmora
    if town then visited[visitKey(here, town)] = true end
end

-- Cyrodiil for OpenMW forbids teleporting while an Intervention spell or scroll is
-- selected, to handle those spells itself. That isn't meant for fast travel.
local function interventionSelected()
    if land.key ~= 'cyrodiil' then return false end
    local ok, found = pcall(function()
        local record = types.Actor.getSelectedSpell(self)
        if not record then
            local item = types.Actor.getSelectedEnchantedItem(self)
            local enchant = item and item.type.record(item).enchant
            record = enchant and enchant ~= '' and core.magic.enchantments.records[enchant]
        end
        local EFFECT = core.magic.EFFECT_TYPE
        for _, e in ipairs(record and record.effects or {}) do
            if e.id == EFFECT.DivineIntervention or e.id == EFFECT.AlmsiviIntervention then return true end
        end
        return false
    end)
    return ok and found
end

local function travelSetting(key, default)
    local v = travelSettings:get(key)
    if v == nil then return default end
    return v
end

local function travelEnabled()
    return travelSetting('enabled', edition.fastTravel)
end

-- why this location can't be travelled to right now (nil = it can). The combat
-- check needs an unpaused frame, so it runs after the map closes.
local function travelBlocked(loc)
    if not loc.a then return 'There is no safe place to arrive at ' .. loc.n .. '.' end
    if not types.Player.isTeleportingEnabled(self.object) and not interventionSelected() then
        return 'You cannot fast travel right now.'
    end
    if types.Actor.getEncumbrance(self.object) > types.Actor.getCapacity(self.object) then
        return 'You are carrying too much to fast travel.'
    end
    if travelSetting('visitedOnly', edition.visitedOnly) and not visited[visitKey(land, loc.n)] then
        return 'You can only fast travel to places you have been to.'
    end
    return nil
end

local function travelHours(loc)
    if travelSettings:get('passTime') ~= true then return 0 end
    local px, py = playerSpot()
    if not px then return MIN_TRAVEL_HOURS end
    local dx, dy = loc.x - px, loc.y - py
    return math.max(MIN_TRAVEL_HOURS, math.min(MAX_TRAVEL_HOURS, math.sqrt(dx * dx + dy * dy) / UNITS_PER_HOUR))
end

local function startTravel(loc)
    if not self.cell or lands.of(self.cell) ~= land then return end      -- never with another land's coordinates
    pendingTravel = { loc = loc, followers = {}, hostile = false, hours = travelHours(loc) }
    if land.worlds then                        -- a cell of the worldspace to arrive in
        pendingTravel.space = core.getFormId(land.master, land.worlds[loc.w or 1].cell)
    end
    I.UI.setMode()                             -- close the map; the rest runs once the game unpauses
end

local function finishTravel(t)
    pendingTravel = nil
    if t.hostile then
        ui.showMessage('You cannot fast travel while enemies are attacking you.')
        return
    end
    local a = t.loc.a
    core.sendGlobalEvent('NGLA_FastTravel', {
        player = self.object, followers = t.followers, cell = t.loc.ac,
        x = a[1], y = a[2], z = a[3], rot = a[4], ground = t.loc.ag or false,
        hours = t.hours, space = t.space,
    })
end

local function onUpdate()
    local t = pendingTravel
    if not t or I.UI.getMode() ~= nil then return end
    if not t.wait then
        for _, actor in ipairs(nearby.actors) do
            if actor ~= self.object then actor:sendEvent('NGLA_Survey', self.object) end
        end
        t.wait = SURVEY_FRAMES
        return
    end
    t.wait = t.wait - 1
    if t.wait <= 0 then finishTravel(t) end
end

local function onSurveyReply(reply)
    local t = pendingTravel
    if not t then return end
    if reply.hostile then t.hostile = true end
    if reply.follower then t.followers[#t.followers + 1] = reply.actor end
end

-- ------------------------------------------------------------------ search

local function trim(s) return (s:gsub('^%s+', ''):gsub('%s+$', '')) end

local function runSearch(text)
    results = {}
    local q = trim(text):lower()
    if #q < 2 then return end
    local found, seen = {}, {}
    for _, loc in ipairs(data.locations) do
        if not loc.s and locExists(loc) then
            local name = loc.n:lower()
            local p = name:find(q, 1, true)
            if p then
                local score
                if p == 1 then score = 0
                elseif name:sub(p - 1, p - 1):match('[%s,%-]') then score = 1
                else score = 2 end
                if loc.t then score = score + 3 end      -- towns' houses after real places
                local key = loc.n
                if not seen[key] or score < seen[key].score then
                    local entry = { loc = loc, score = score }
                    if seen[key] then
                        for j, f in ipairs(found) do if f == seen[key] then found[j] = entry end end
                    else
                        found[#found + 1] = entry
                    end
                    seen[key] = entry
                end
            end
        end
    end
    table.sort(found, function(a, b)
        if a.score ~= b.score then return a.score < b.score end
        return a.loc.n < b.loc.n
    end)
    for i = 1, math.min(MAX_RESULTS, #found) do results[i] = found[i].loc end
end

-- ------------------------------------------------------------------ drawing

-- header and placeholder are their own elements, so updating them never
-- re-renders (and resets) the search box
local function setHeader(text)
    if header and header.layout.props.text ~= text then
        header.layout.props.text = text
        header:update()
    end
end

local function defaultHeader()
    local cell = self.cell
    if cell and not cell.isExterior then
        local name = (cell.displayName and cell.displayName ~= '') and cell.displayName or cell.name
        return 'Inside: ' .. (name or '?')
    end
    return land.title
end

local function image(path, color, size, pos)
    return {
        type = ui.TYPE.Image,
        props = { resource = tex(ICONS .. path), color = color, size = v2(size.x, size.y), position = pos },
    }
end

-- Tile pyramid level for the current zoom: the coarsest level that still has
-- at least one texel per screen pixel (the finest when zoomed in past it).
local function pickLevel()
    local need = zoom * data.pxPerCell        -- screen pixels per cell
    local best = data.levels[1]               -- levels are listed finest first
    for _, lv in ipairs(data.levels) do
        if lv.px >= need then best = lv end
    end
    return best
end

local builtCenter = nil                       -- center at the last buildLayer, for drag refreshes

local function buildLayer()
    local content = {}
    shownMarkers = {}
    builtCenter = center

    -- the visible area plus a margin; tiles and markers outside it aren't drawn
    local half = v2(viewSize.x / zoom * 0.75, viewSize.y / zoom * 0.75)
    local x0, x1 = center.x - half.x, center.x + half.x
    local y0, y1 = center.y - half.y, center.y + half.y

    local lv = pickLevel()
    local span = data.tileSize * data.pxPerCell / lv.px   -- map pixels covered by one tile
    local ts = span * zoom
    for _, t in ipairs(lv.tiles) do
        local tx, ty = t[1] * span, t[2] * span
        if tx + span >= x0 and tx <= x1 and ty + span >= y0 and ty <= y1 then
            content[#content + 1] = {
                type = ui.TYPE.Image,
                props = {
                    resource = tex(string.format('%st%d_%d_%d.png', land.tileDir, lv.px, t[1], t[2])),
                    position = v2(math.floor(t[1] * ts), math.floor(t[2] * ts)),
                    size = v2(math.ceil(ts) + 1, math.ceil(ts) + 1),
                },
            }
        end
    end

    local trackedByKey = {}
    for _, t in ipairs(tracked) do
        if inThisLand(t) then trackedByKey[t.key] = t end
    end

    -- ordinary markers inside the visible area (plus a margin), capped
    local count = 0
    for _, loc in ipairs(data.locations) do
        if not loc.s and locExists(loc) and (not loc.t or zoom >= TOWN_ZOOM) then
            local mx, my = worldToMap(loc.x, loc.y)
            if mx >= x0 and mx <= x1 and my >= y0 and my <= y1 then
                local size, color
                if loc.t then size, color = 7, COLOR_TOWN
                elseif loc.k == 'l' then size, color = 11, COLOR_LANDMARK
                else size, color = 10, COLOR_ENTRANCE end
                content[#content + 1] = image('dot.png', color, v2(size, size),
                    v2(math.floor(mx * zoom - size / 2), math.floor(my * zoom - size / 2)))
                shownMarkers[#shownMarkers + 1] = { loc = loc, mx = mx, my = my, r = size / 2 + 3,
                                                    track = trackedByKey[locKey(loc)] }
                count = count + 1
                if count >= MAX_MARKERS then break end
            end
        end
    end

    -- search result highlight
    if highlight then
        local s = 30
        content[#content + 1] = image('ring.png', COLOR_HIGHLIGHT, v2(s, s),
            v2(math.floor(highlight.mx * zoom - s / 2), math.floor(highlight.my * zoom - s / 2)))
    end

    -- tracked destinations: always drawn, whatever the zoom
    for _, t in pairs(trackedByKey) do
        local mx, my = worldToMap(t.x, t.y)
        local color = TRACK_COLORS[t.color] or TRACK_COLORS[1]
        if t.pin then
            local w, h = 20, 30
            content[#content + 1] = image('pin.png', color, v2(w, h),
                v2(math.floor(mx * zoom - w / 2), math.floor(my * zoom - h)))
            shownMarkers[#shownMarkers + 1] = { pin = t, mx = mx, my = my - h / 2 / zoom, r = 14 }
        else
            local s = 24
            content[#content + 1] = image('ring.png', color, v2(s, s),
                v2(math.floor(mx * zoom - s / 2), math.floor(my * zoom - s / 2)))
        end
    end

    -- marks of other scripts: the same, and clickable only where no location is
    for _, m in ipairs(marks) do
        if m.land == land.key then
            local mx, my = worldToMap(m.x, m.y)
            local s = 30
            content[#content + 1] = image('mark.png', rgb(m.color[1], m.color[2], m.color[3]), v2(s, s),
                v2(math.floor(mx * zoom - s / 2), math.floor(my * zoom - s / 2)))
            shownMarkers[#shownMarkers + 1] = { mark = m, mx = mx, my = my, r = s / 2 }
        end
    end

    local px, py, yaw = playerSpot()
    if px then
        local mx, my = worldToMap(px, py)
        local s = 28
        content[#content + 1] = image(string.format('arrow_%02d.png', arrowIndex(yaw)), nil, v2(s, s),
            v2(math.floor(mx * zoom - s / 2), math.floor(my * zoom - s / 2)))
    end

    mapLayer.layout.content = ui.content(content)
    mapLayer.layout.props.position = layerOffset()
    mapLayer:update()
end

local function moveLayer()
    -- dragged far enough that the margin runs out: redraw around the new spot
    if builtCenter and math.max(math.abs(center.x - builtCenter.x) * zoom,
                                math.abs(center.y - builtCenter.y) * zoom) > math.min(viewSize.x, viewSize.y) * 0.2 then
        buildLayer()
        return
    end
    mapLayer.layout.props.position = layerOffset()
    mapLayer:update()
end

-- nearest marker under a viewport-relative point (pins win over plain markers)
local function hitTest(off)
    local mx, my = viewToMap(off)
    local best, bestD, mark
    for _, m in ipairs(shownMarkers) do
        local dx, dy = (m.mx - mx) * zoom, (m.my - my) * zoom
        local d = dx * dx + dy * dy
        if d <= m.r * m.r then
            if m.pin then return m end
            if m.mark then mark = m
            elseif not bestD or d < bestD then best, bestD = m, d end
        end
    end
    return best or mark
end

local function updateHover(off)
    local m = hitTest(off)
    local text
    if m and m.pin then
        text = m.pin.name .. '  (right-click to remove)'
    elseif m and m.mark then
        text = m.mark.name
    elseif m then
        text = m.loc.n .. (travelEnabled() and '  (click for options)'
            or (m.track and '  (tracked - click to stop)' or '  (click to track)'))
    end
    hoverText = text
    setHeader(text or defaultHeader())
end

-- ------------------------------------------------------------------ search results UI

local selectResult -- forward

-- Flat list: one background image, then one Text per row (no nesting, and the
-- element is never hidden - it is simply empty when there are no results).
local function renderResults()
    local items = {}
    if #results > 0 then
        items[1] = {
            type = ui.TYPE.Image,
            props = {
                resource = tex(ICONS .. 'white.png'), color = rgb(0.08, 0.06, 0.04), alpha = 0.92,
                size = v2(SEARCH_W, #results * ROW_H + 6),
            },
        }
        for i, loc in ipairs(results) do
            items[#items + 1] = {
                type = ui.TYPE.Text,
                props = {
                    text = loc.n, textSize = 16, position = v2(6, 4 + (i - 1) * ROW_H),
                    textColor = loc.t and COLOR_TEXT_DIM or COLOR_TEXT,
                },
                events = {
                    mousePress = async:callback(function(e)
                        if e.button == 1 then selectResult(loc) end
                    end),
                },
            }
        end
    end
    resultsEl.layout.content = ui.content(items)
    resultsEl:update()
end

selectResult = function(loc)
    local mx, my = worldToMap(loc.x, loc.y)
    center = v2(mx, my)
    clampCenter()
    zoom = math.max(zoom, loc.t and (TOWN_ZOOM + 0.15) or 0.5)
    highlight = { mx = mx, my = my }
    results = {}
    renderResults()
    setHeader(loc.n .. (travelEnabled() and '  (click it for options)' or '  (click it to track)'))
    buildLayer()
end

-- ------------------------------------------------------------------ click popup

-- Flat like the search results: background, button bars, labels, then an
-- invisible full-width image per button that takes the click.
local function closePopup()
    if not popupLoc then return end
    popupLoc = nil
    popupButtons, popupHover = nil, nil
    if visible and not mouseOff then mouseOff = popupAnchor end   -- the cursor is still about here
    if popupEl then
        popupEl.layout.content = ui.content {}
        popupEl.layout.props.size = v2(0, 0)
        popupEl:update()
    end
end

local function openPopup(loc, off)
    popupLoc = loc
    popupAnchor = off
    local blocked = travelBlocked(loc)
    local isTracked = findTracked(locKey(loc)) ~= nil
    local buttons = {
        { label = 'Fast Travel', color = blocked and COLOR_TEXT_DIM or COLOR_TEXT, action = function()
            closePopup()
            local why = travelBlocked(loc)
            if why then ui.showMessage(why) else startTravel(loc) end
        end },
        { label = isTracked and 'Unmark' or 'Mark', color = COLOR_TEXT, action = function()
            closePopup()
            trackLocation(loc)
            buildLayer()
            if mouseOff then updateHover(mouseOff) end
        end },
    }
    popupButtons = buttons
    local w = math.max(170, math.min(380, #loc.n * 8 + 16))
    local h = 28 + #buttons * POPUP_ROW_H + 4
    local x = math.max(2, math.min(off.x + 8, viewSize.x - w - 2))
    local y = math.max(2, math.min(off.y + 8, viewSize.y - h - 2))
    local white = tex(ICONS .. 'white.png')
    local items = {
        { type = ui.TYPE.Image, props = { resource = white, color = rgb(0.08, 0.06, 0.04), alpha = 0.96, size = v2(w, h) } },
        { type = ui.TYPE.Text, props = { text = loc.n, textSize = 15, textColor = COLOR_TEXT_DIM, position = v2(8, 5) } },
    }
    for i, b in ipairs(buttons) do
        local rowY = 28 + (i - 1) * POPUP_ROW_H
        items[#items + 1] = { type = ui.TYPE.Image, props = { resource = white, color = rgb(0.3, 0.24, 0.15),
            alpha = 0.55, position = v2(4, rowY), size = v2(w - 8, POPUP_ROW_H - 3) } }
        items[#items + 1] = { type = ui.TYPE.Text, props = { text = b.label, textSize = 16, textColor = b.color,
            position = v2(12, rowY + 2) } }
        items[#items + 1] = {
            type = ui.TYPE.Image,
            props = { resource = white, alpha = 0, position = v2(4, rowY), size = v2(w - 8, POPUP_ROW_H - 3) },
            events = {
                mousePress = async:callback(function(e)
                    lastMousePressFrame = frameCount
                    if e.button == 1 then b.action() end
                end),
                mouseMove = async:callback(function() popupHover = i end),
                focusGain = async:callback(function() popupHover = i end),
                focusLoss = async:callback(function()
                    if popupHover == i then popupHover = nil end
                end),
            },
        }
    end
    popupEl.layout.props.position = v2(x, y)
    popupEl.layout.props.size = v2(w, h)
    popupEl.layout.content = ui.content(items)
    popupEl:update()
end

-- what a left click on a marker does, by mouse or controller
local function activateMarker(loc, off)
    if travelEnabled() then
        openPopup(loc, off)
    else
        trackLocation(loc)
        buildLayer()
        updateHover(off)
    end
end

-- what a right click does: remove the pin under the cursor, or drop a new one
local function togglePin(off)
    local m = hitTest(off)
    if m and m.pin then
        local i = findTracked(m.pin.key)
        if i then untrack(i, 'Removed ') end
    else
        addPin(mapToWorld(viewToMap(off)))
    end
    buildLayer()
    updateHover(off)
end

-- ------------------------------------------------------------------ window

local function destroyWindow()
    -- nested elements are destroyed explicitly (orphaned elements can crash on reload)
    for _, el in ipairs({ mapLayer, popupEl, resultsEl, header, placeholder }) do
        if el then el:destroy() end
    end
    if root then root:destroy() end
    root, mapLayer, popupEl, resultsEl, header, placeholder = nil, nil, nil, nil, nil, nil
    popupLoc = nil
end

local function createWindow(which)
    local L = layoutFor(which)
    builtLayout = layoutKey(L)
    local screen = ui.screenSize()
    local W = math.floor(screen.x * L.w)
    local H = math.floor(screen.y * L.h)
    viewSize = v2(W, H - HEADER_H)

    mapLayer = ui.create {
        type = ui.TYPE.Widget,
        props = { size = v2(data.mapWidth * ZOOM_MAX, data.mapHeight * ZOOM_MAX) },
        content = ui.content {},
    }

    popupEl = ui.create {
        type = ui.TYPE.Widget,
        props = { position = v2(0, 0), size = v2(0, 0) },
        content = ui.content {},
    }

    resultsEl = ui.create {
        type = ui.TYPE.Widget,
        props = { position = v2(W - SEARCH_W - 6, HEADER_H), size = v2(SEARCH_W, MAX_RESULTS * ROW_H + 6) },
        content = ui.content {},
    }

    header = ui.create {
        type = ui.TYPE.Text,
        props = { text = 'World Map', textSize = 18, textColor = COLOR_TEXT, position = v2(8, 4) },
    }

    placeholder = ui.create {
        type = ui.TYPE.Text,
        props = { text = 'Search...', textSize = 16, textColor = COLOR_TEXT_DIM,
                  position = v2(W - SEARCH_W, 6), visible = true },
    }

    local searchBox
    searchBox = {
        type = ui.TYPE.TextEdit,
        props = {
            text = '', textSize = 16, textColor = COLOR_TEXT, multiline = false,
            position = v2(W - SEARCH_W - 2, 4), size = v2(SEARCH_W - 6, 20),
        },
        events = {
            focusGain = async:callback(function() searchFocused = true end),
            focusLoss = async:callback(function() searchFocused = false end),
            textChanged = async:callback(function(text)
                searchText = text
                searchBox.props.text = text   -- keep the layout in sync if the window re-renders
                local empty = (text == '')
                if placeholder.layout.props.visible ~= empty then
                    placeholder.layout.props.visible = empty
                    placeholder:update()
                end
                runSearch(text)
                renderResults()
                if trim(text) ~= '' then
                    setHeader(string.format('%d match%s for "%s"', #results, #results == 1 and '' or 'es', trim(text)))
                end
            end),
            keyPress = async:callback(function(e)
                if e.code == mapKey() then typedM = true end
                if (e.code == input.KEY.Enter or e.code == input.KEY.NP_Enter) and results[1] then
                    selectResult(results[1])
                end
            end),
        },
    }

    local overlay = {
        type = ui.TYPE.Image,
        props = { resource = tex(ICONS .. 'white.png'), alpha = 0, relativeSize = v2(1, 1) },
        events = {
            mousePress = async:callback(function(e)
                lastMousePressFrame = frameCount
                if popupLoc then           -- a click off the popup just closes it
                    closePopup()
                    return
                end
                if e.button == 1 then
                    press = { pos = e.position, center = center, moved = false }
                elseif e.button == 3 then
                    togglePin(e.offset)
                end
            end),
            mouseMove = async:callback(function(e)
                mouseOff = e.offset
                if press then
                    local d = e.position - press.pos
                    if press.moved or d:length() > DRAG_THRESHOLD then
                        press.moved = true
                        center = press.center - d * (1 / zoom)
                        clampCenter()
                        moveLayer()
                    end
                else
                    updateHover(e.offset)
                end
            end),
            focusLoss = async:callback(function()
                mouseOff = nil
            end),
            mouseRelease = async:callback(function(e)
                if not press or e.button ~= 1 then return end
                local wasDrag = press.moved
                press = nil
                if wasDrag then
                    buildLayer()
                else
                    local m = hitTest(e.offset)
                    if m and m.loc then activateMarker(m.loc, e.offset) end
                end
            end),
        },
    }

    local viewport = {
        type = ui.TYPE.Widget,
        props = { position = v2(0, HEADER_H), size = viewSize },
        content = ui.content {
            {
                type = ui.TYPE.Image,
                props = {
                    resource = tex(ICONS .. 'white.png'),
                    color = rgb(data.oceanColor[1], data.oceanColor[2], data.oceanColor[3]),
                    relativeSize = v2(1, 1),
                },
            },
            mapLayer,
            overlay,
            popupEl,
        },
    }

    root = ui.create {
        layer = 'Windows',
        template = I.MWUI.templates.boxSolid,
        props = { relativePosition = L.relativePosition, anchor = L.anchor, visible = false },
        content = ui.content {
            {
                type = ui.TYPE.Widget,
                props = { size = v2(W, H) },
                content = ui.content {
                    header,
                    {
                        type = ui.TYPE.Image,
                        props = {
                            resource = tex(ICONS .. 'white.png'), color = rgb(0, 0, 0), alpha = 0.45,
                            position = v2(W - SEARCH_W - 6, 3), size = v2(SEARCH_W, 22),
                        },
                    },
                    placeholder,
                    searchBox,
                    viewport,
                    resultsEl,
                },
            },
        },
    }
    mode = which
end

local function centerOnPlayer()
    local px, py = playerSpot()
    if px then
        center = v2(worldToMap(px, py))
    elseif not center then
        center = v2(data.mapWidth / 2, data.mapHeight / 2)
    end
    clampCenter()
end

local function show(solo)
    local which = (openSolo or solo) and 'full' or 'compact'
    openSolo = false
    if not charGenDone() or (which == 'compact' and inventoryMapSettings:get('enabled') == false) then
        -- no map yet (character creation), or the inventory screen without a map
        if root then
            root.layout.props.visible = false
            root:update()
        end
        visible = false
        return
    end
    local here = self.cell and lands.of(self.cell)
    if here and here ~= land then              -- crossed into another land: its map takes over
        if root then destroyWindow() end
        land, data, center, restoreCenter = here, here.data, nil, nil
    end
    if root and (mode ~= which or layoutKey(layoutFor(which)) ~= builtLayout) then destroyWindow() end
    if not root then createWindow(which) end
    visible = true
    press, highlight, hoverText = nil, nil, nil
    results = {}
    renderResults()
    if restoreCenter then                      -- reopened after B closed the popup: same view
        center = restoreCenter
        restoreCenter = nil
        clampCenter()
    else
        centerOnPlayer()
    end
    setHeader(defaultHeader())
    root.layout.props.visible = true
    root:update()
    buildLayer()
end

local function hide()
    if popupLoc then popupHiddenFrame = frameCount end
    closePopup()
    visible = false
    searchFocused = false
    press = nil
    mouseOff = nil
    if root then
        root.layout.props.visible = false
        root:update()
    end
end

host.attach(show, hide)

-- ------------------------------------------------------------------ quest-controlled doors

-- The global script reports which door rules currently hide their doors.
local function onGates(hidden)
    local nextHidden, changed = {}, false
    for _, id in ipairs(hidden) do
        nextHidden[id] = true
        if not hiddenGates[id] then changed = true end
    end
    for id in pairs(hiddenGates) do
        if not nextHidden[id] then changed = true end
    end
    if not changed then return end
    hiddenGates = nextHidden
    for _, loc in ipairs(lands.morrowind and lands.morrowind.data.locations or {}) do      -- only Morrowind's doors have gates
        if loc.g and hiddenGates[loc.g] then
            local key = locKey(loc)
            for i = #tracked, 1, -1 do
                local t = tracked[i]
                if t.key == key and (t.land or 'morrowind') == 'morrowind' then untrack(i, 'No longer there: ') end
            end
        end
    end
    if visible then
        closePopup()
        buildLayer()
    end
end

-- ------------------------------------------------------------------ engine handlers

local function zoomTo(z)
    z = math.max(ZOOM_MIN, math.min(ZOOM_MAX, z))
    if z == zoom then return end
    if mouseOff and not press then
        -- keep the map point under the cursor fixed while zooming
        local mx, my = viewToMap(mouseOff)
        zoom = z
        local nx, ny = viewToMap(mouseOff)
        center = v2(center.x + (mx - nx), center.y + (my - ny))
        clampCenter()
    else
        zoom = z
    end
    buildLayer()
    if mouseOff then updateHover(mouseOff) end
end

local function onMouseWheel(vertical)
    if not visible or not vertical or vertical == 0 then return end
    closePopup()
    lastWheelFrame = frameCount
    zoomTo(vertical > 0 and zoom * ZOOM_STEP or zoom / ZOOM_STEP)
end

-- ------------------------------------------------------------------ controller

-- A: press the popup button under the cursor, or select the marker under it
local function padClick()
    if popupLoc then
        local b = popupButtons and popupButtons[popupHover]
        if b then b.action() else closePopup() end
        return
    end
    if not mouseOff then return end
    local m = hitTest(mouseOff)
    if m and m.loc then activateMarker(m.loc, mouseOff) end
end

local function onControllerButtonPress(id)
    local BUTTON = input.CONTROLLER_BUTTON
    if id == mapButton() then
        if not charGenDone() or not host.enabled() then return end
        local current = I.UI.getMode()
        if current == nil then
            openSolo = true
            host.open()
        elseif current == 'Interface' and visible and mode == 'full' then
            I.UI.removeMode('Interface')
        end
        return
    end
    if id == BUTTON.B and (popupLoc or frameCount - popupHiddenFrame <= 2) then
        -- the engine's B also leaves the menu: bring the map straight back if it does
        closePopup()
        keepMap = { solo = mode == 'full', frames = 3, center = center }
        return
    end
    if not visible then return end
    if id == BUTTON.A then
        pendingPadClick = frameCount
    elseif id == BUTTON.X then
        if popupLoc then
            closePopup()
        elseif mouseOff then
            togglePin(mouseOff)
        end
    end
end

-- right stick forward zooms in, back zooms out; paused frames have no game time, so use real time
local function updateStickZoom()
    if press or frameCount - lastWheelFrame < 15 then return end   -- the wheel is in use
    local v = input.getAxisValue(input.CONTROLLER_AXIS.RightY)
    if math.abs(v) < STICK_DEADZONE then
        stickZoomTimer = 0
        return
    end
    stickZoomTimer = stickZoomTimer + core.getRealFrameDuration()
    if stickZoomTimer < STICK_ZOOM_INTERVAL then return end
    local amount = (math.abs(v) - STICK_DEADZONE) / (1 - STICK_DEADZONE)
    local direction = v < 0 and 1 or -1                            -- stick forward reads negative
    closePopup()
    zoomTo(zoom * math.exp(direction * amount * STICK_ZOOM_RATE * stickZoomTimer))
    stickZoomTimer = 0
end

local function updateController()
    if pendingPadClick and frameCount - pendingPadClick >= 2 then
        local pressedAt = pendingPadClick
        pendingPadClick = nil
        -- if the engine turned this press into a mouse click, that click already did the job
        if visible and lastMousePressFrame < pressedAt then padClick() end
    end
    if keepMap then
        keepMap.frames = keepMap.frames - 1
        if not visible and I.UI.getMode() == nil then
            local solo = keepMap.solo
            openSolo, restoreCenter = solo, keepMap.center
            keepMap = nil
            if solo then
                host.open()
            else
                I.UI.setMode('Interface')
            end
        elseif keepMap.frames <= 0 then
            keepMap = nil
        end
    end
    if visible then updateStickZoom() end
end

local function onKeyPress(key)
    inputGuard.onKeyPress()
    if key.code ~= mapKey() or not charGenDone() or not host.enabled() then return end
    local current = I.UI.getMode()
    if current == nil then
        openSolo = true
        host.open()
    elseif current == 'Interface' and visible and mode == 'full' then
        -- decide next frame: if the M went into the search box, don't close
        pendingClose = true
    end
end

local function onFrame(dt)
    frameCount = frameCount + 1
    -- block game and other mods' hotkeys while typing a search, or on the full map;
    -- not for the small map in the inventory screen, where other hotkeys must still work
    inputGuard.setBlocked(visible and (searchFocused or mode == 'full'))
    inputGuard.onFrame()
    updateController()
    if pendingClose then
        if not typedM and visible then I.UI.removeMode('Interface') end
        pendingClose = false
    end
    typedM = false

    local cell = self.cell
    if cell and cell.isExterior then
        local here, world = lands.of(cell)
        if world then                          -- never another land's coordinates on this one's map
            local p = self.position
            lastExteriors[here.key] = { x = p.x, y = p.y, yaw = self.rotation:getYaw() }
        end
    end

    host.onFrame()

    clearCheckTimer = clearCheckTimer + (dt or 0)
    if clearCheckTimer > 0.5 then
        clearCheckTimer = 0
        recordVisit()
        if host.enabled() then checkReached() end
    end
end

local function onSave()
    return { lastExteriors = lastExteriors, zoom = zoom, tracked = tracked, pinCounter = pinCounter,
             visited = visited, marks = marks }
end

-- A land's map may have been rebuilt since the save: its cities can have moved from worlds
-- of their own into the land itself, and places a little. Bring tracked places up to date.
local function refreshTracked()
    for _, t in ipairs(tracked) do
        local where = t.land and lands[t.land]
        if where and where.worlds and not t.pin then
            local best, bestD
            for _, loc in ipairs(where.data.locations) do
                if loc.n == t.name and loc.k == t.kind then
                    local d = (loc.x - t.x) ^ 2 + (loc.y - t.y) ^ 2
                    if not bestD or d < bestD then best, bestD = loc, d end
                end
            end
            if best then
                t.key, t.x, t.y, t.w, t.r = locKey(best), best.x, best.y, best.w, best.r
            elseif not where.worlds[t.w or 1] then
                t.w = nil
            end
        end
    end
end

local function onLoad(saved)
    if saved then
        -- up to 1.2.1 there was one spot for all lands
        lastExteriors = saved.lastExteriors or { morrowind = saved.lastExterior }
        zoom = saved.zoom or zoom
        tracked = saved.tracked or {}
        pinCounter = saved.pinCounter or 0
        visited = saved.visited or {}
        marks = saved.marks or {}
        refreshTracked()
    end
end

-- ------------------------------------------------------------------ marks set by other scripts

local MARK_COLOR = { 1.0, 0.95, 0.6 }

local function redraw()
    if visible and not press then buildLayer() end
end

local function dropMark(id)
    for i, m in ipairs(marks) do
        if m.id == id then
            table.remove(marks, i)
            return true
        end
    end
    return false
end

-- t = {id, name, x, y}, and if wanted: land ('morrowind', 'cyrodiil'; default: this edition's first),
-- world (number of a walled city's worldspace, see lands.lua), color (util.color or {r, g, b})
local function setMark(t)
    assert(type(t) == 'table' and type(t.id) == 'string', 'mark: id must be a text')
    assert(type(t.x) == 'number' and type(t.y) == 'number', 'mark: x and y must be numbers')
    local c = t.color
    if c == nil then c = MARK_COLOR
    elseif type(c) == 'table' then c = { c[1], c[2], c[3] }
    else c = { c.r, c.g, c.b } end
    dropMark(t.id)
    marks[#marks + 1] = { id = t.id, name = tostring(t.name or t.id), land = t.land or lands.list[1].key,
                          x = t.x, y = t.y, w = t.world, color = c }
    redraw()
end

local function removeMark(id)
    if dropMark(id) then redraw() end
end

return host.finish {
    interfaceName = 'NGLA',
    interface = {
        version = 3,
        -- Places other scripts show on the map and the compass, such as the target of a quest.
        -- They don't count toward the player's limit, and only a script removes them. The same
        -- id again moves a mark. Global scripts can send the events NGLA_Mark and NGLA_Unmark
        -- to the player instead, with the same argument.
        mark = setMark,
        unmark = removeMark,
        -- For the compass (and other mods): a copy of the destinations tracked in the
        -- land the player is in, and other scripts' marks there. Each entry:
        -- {name, x, y, pin, mark, color = util.color, world};
        -- world = number of the worldspace on that land's map (see lands.lua)
        getTracked = function()
            local out = {}
            local here = self.cell and lands.of(self.cell)
            for _, t in ipairs(tracked) do
                if here and (t.land or 'morrowind') == here.key then
                    out[#out + 1] = { name = t.name, x = t.x, y = t.y, pin = t.pin or false, world = t.w or 1,
                                      color = TRACK_COLORS[t.color] or TRACK_COLORS[1] }
                end
            end
            for _, m in ipairs(marks) do
                if here and m.land == here.key then
                    out[#out + 1] = { name = m.name, x = m.x, y = m.y, pin = false, mark = true, world = m.w or 1,
                                      color = rgb(m.color[1], m.color[2], m.color[3]) }
                end
            end
            return out
        end,
        -- whether the player has been to a place of that name (default: in the land shown)
        isVisited = function(name, key)
            local where = key and lands[key] or land
            return visited[visitKey(where, name)] == true
        end,
    },
    engineHandlers = {
        onMouseWheel = onMouseWheel,
        onKeyPress = onKeyPress,
        onControllerButtonPress = onControllerButtonPress,
        onFrame = onFrame,
        onUpdate = onUpdate,
        onSave = onSave,
        onLoad = onLoad,
    },
    eventHandlers = {
        NGLA_SurveyReply = onSurveyReply,
        NGLA_Gates = onGates,
        NGLA_Mark = setMark,
        NGLA_Unmark = removeMark,
    },
}
