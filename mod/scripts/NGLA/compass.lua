-- NGLA Map and Tracking Overhaul: Skyrim-style compass with tracked destinations.
--
-- Compass strip method and textures from "Horizontal Compass" by Valcule,
-- used and modified with credit as its permissions allow.
--
-- Additions: markers for the destinations tracked on the map and the
-- marks of other scripts (I.NGLA.getTracked), camera yaw instead of player yaw, NorthMarker
-- data generated per load order, inside interiors the marker points at
-- the way out towards the destination, and size/position settings.

local ui = require('openmw.ui')
local util = require('openmw.util')
local self = require('openmw.self')
local camera = require('openmw.camera')
local storage = require('openmw.storage')
local async = require('openmw.async')
local types = require('openmw.types')
local I = require('openmw.interfaces')

local lands = require('scripts.NGLA.lands')
local host = require('scripts.NGLA.host')

local v2 = util.vector2
local rgb = util.color.rgb
local TAU = 2 * math.pi

local settings = storage.playerSection('SettingsNGLACompass')

-- ------------------------------------------------------------------ constants

local ANCHOR_Y = 0.4                              -- share of the frame's height above its position
local TEX = 'textures/NGLA/compass/'
local LETTER_COLOR = rgb(1, 1, 1)
local FRAME_COLOR = rgb(1, 0.8, 0.4)
local LABEL_COLOR = rgb(0.95, 0.88, 0.7)
local UNITS_TO_M = 0.01428                        -- Morrowind: roughly 70 units per metre

-- Sign applied to NorthMarker rotation when turning the strip inside interiors.
-- Only affects the N/E/S/W letters indoors; the markers don't use it.
local NORTH_SIGN = 1

-- Indoors: how much farther (game units) a door on the wrong side of a city wall counts
local WRONG_SIDE = 6000

local function tex(name) return ui.texture { path = TEX .. name } end
local stripTile = tex('compass.png')
local backgroundTex = tex('compass_background.png')
local overlayTex = tex('compass_overlay.png')
local pinTex = ui.texture { path = 'textures/NGLA/icons/pin.png' }
local markTex = ui.texture { path = 'textures/NGLA/icons/mark_compass.png' }

-- ------------------------------------------------------------------ UI (rebuilt when settings change)

-- geometry, set by build()
local COMPASS_W, COMPASS_H, STRIP_W, MARKER_W, MARKER_H
local root, strip, markers, label
local showLabel = true
local lastVisible = false
local dirty = true

local function num(key, default, lo, hi)
    local v = tonumber(settings:get(key)) or default
    return math.max(lo, math.min(hi, v))
end

local function build()
    if root then root:destroy() end
    local scale = num('scale', 1.5, 0.5, 2.0)
    local position = v2(num('posX', 0.5, 0, 1), num('posY', 0.05, 0, 1))
    showLabel = settings:get('showLabel') ~= false

    COMPASS_W, COMPASS_H = math.floor(420 * scale), math.floor(28 * scale)
    STRIP_W = math.floor(2048 * scale)            -- the strip texture covers 360 degrees, N at x = 0
    local FRAME_W, FRAME_H = math.floor(520 * scale), math.floor(68 * scale)
    local LABEL_H = math.max(16, math.floor(22 * scale))
    MARKER_W, MARKER_H = math.floor(14 * scale), math.floor(21 * scale)

    strip = ui.create {
        type = ui.TYPE.Widget,
        props = { size = v2(STRIP_W * 3, COMPASS_H) },
        content = ui.content {
            { type = ui.TYPE.Image, props = { resource = stripTile, color = LETTER_COLOR,
                size = v2(STRIP_W + 2, COMPASS_H), position = v2(0, 0) } },
            { type = ui.TYPE.Image, props = { resource = stripTile, color = LETTER_COLOR,
                size = v2(STRIP_W + 2, COMPASS_H), position = v2(STRIP_W - 1, 0) } },
            { type = ui.TYPE.Image, props = { resource = stripTile, color = LETTER_COLOR,
                size = v2(STRIP_W + 2, COMPASS_H), position = v2(STRIP_W * 2 - 2, 0) } },
        },
    }

    markers = ui.create {
        type = ui.TYPE.Widget,
        props = { size = v2(COMPASS_W, COMPASS_H) },
        content = ui.content {},
    }

    label = ui.create {
        type = ui.TYPE.Text,
        props = {
            text = '', textSize = math.max(10, math.floor(16 * scale)), textColor = LABEL_COLOR,
            textShadow = true,
            relativePosition = v2(0.5, 0), anchor = v2(0.5, 0), position = v2(0, FRAME_H - math.floor(8 * scale)),
        },
    }

    root = ui.create {
        layer = 'HUD',
        type = ui.TYPE.Widget,
        props = {
            relativePosition = position, visible = false,
            -- tall enough for the label: whatever sticks out of its parent isn't drawn
            size = v2(FRAME_W, FRAME_H + LABEL_H), anchor = v2(0.5, ANCHOR_Y * FRAME_H / (FRAME_H + LABEL_H)),
        },
        content = ui.content {
            { type = ui.TYPE.Image, props = { resource = backgroundTex, size = v2(FRAME_W, FRAME_H) } },
            {
                -- clipped viewport: children outside its bounds aren't drawn
                type = ui.TYPE.Widget,
                props = {
                    size = v2(COMPASS_W, COMPASS_H),
                    position = v2(math.floor((FRAME_W - COMPASS_W) / 2), math.floor((FRAME_H - COMPASS_H) / 2)),
                },
                content = ui.content { strip, markers },
            },
            { type = ui.TYPE.Image, props = { resource = overlayTex, color = FRAME_COLOR,
                size = v2(FRAME_W, FRAME_H) } },
            label,
        },
    }
    lastVisible = false
    dirty = false
end

settings:subscribe(async:callback(function() dirty = true end))

-- ------------------------------------------------------------------ helpers

local function wrap(a)   -- -> (-pi, pi]
    a = a % TAU
    if a > math.pi then a = a - TAU end
    return a
end

local function cellKey(cell)
    return (cell.name or ''):lower()
end

-- Where to point for a tracked destination, from the current cell. Returns x, y in
-- the current cell's coordinates, and what that is if not the place itself:
-- 'exit' = a door on the way out, 'gate' = a gate between a land and its walled cities.
local function aimPoint(cell, land, world, dest)
    local tx, ty = dest.x, dest.y
    if cell.isExterior then
        if not world then return nil end       -- outdoors, but not on this map
        if land.worlds and not dest.pin and dest.world ~= world then
            local p = self.position
            local gx, gy = lands.gateTowards(land, world, dest.world, p.x, p.y, tx, ty)
            if gx then return gx, gy, 'gate' end
        end
        return tx, ty
    end
    if not land.worlds and cell:hasTag('QuasiExterior') then return nil end
    local interiors = land.interiors
    local key = cellKey(cell)
    local outs = interiors.exits[key]
    if outs then
        local best, bestD
        for _, o in ipairs(outs) do
            local dx, dy = o[3] - tx, o[4] - ty
            local d = math.sqrt(dx * dx + dy * dy)
            if o[5] and not dest.pin and o[5] ~= dest.world then d = d + WRONG_SIDE end
            if not bestD or d < bestD then best, bestD = o, d end
        end
        return best[1], best[2], 'exit'
    end
    local r = interiors.route[key]
    if r then return r[1], r[2], 'exit' end
    return nil
end

local function setVisible(v)
    if v ~= lastVisible then
        lastVisible = v
        root.layout.props.visible = v
        root:update()
    end
end

-- ------------------------------------------------------------------ per frame

local function onFrame()
    if dirty then build() end
    -- like the vanilla minimap, only once character creation is finished
    local show = settings:get('enabled') ~= false and I.UI.isHudVisible() and I.UI.getMode() == nil
        and types.Player.isCharGenFinished(self.object) and host.enabled()
    setVisible(show)
    if not show then return end

    local cell = self.cell
    if not cell then return end
    local land, world = lands.of(cell)
    local yaw = camera.getYaw()

    -- strip
    local stripYaw = yaw
    if land and not cell.isExterior then
        stripYaw = yaw - NORTH_SIGN * (land.interiors.north[cellKey(cell)] or 0)
    end
    local t = (stripYaw / TAU) % 1
    strip.layout.props.position = v2(math.floor(-(t * STRIP_W) - STRIP_W + COMPASS_W / 2), 0)
    strip:update()

    -- markers
    local content = {}
    local labelText, labelRel = '', nil
    local tracked = I.NGLA and I.NGLA.getTracked() or {}
    local pos = self.position
    for _, dest in ipairs(tracked) do
        local ax, ay, via
        if land then ax, ay, via = aimPoint(cell, land, world, dest) end
        if ax then
            local dx, dy = ax - pos.x, ay - pos.y
            local rel = wrap(math.atan2(dx, dy) - yaw)
            local x = COMPASS_W / 2 + rel / TAU * STRIP_W
            local alpha = 1
            local half = MARKER_W / 2
            if x < half then x, alpha = half, 0.45
            elseif x > COMPASS_W - half then x, alpha = COMPASS_W - half, 0.45 end
            content[#content + 1] = {
                type = ui.TYPE.Image,
                props = {
                    resource = dest.mark and markTex or pinTex,
                    color = dest.color, alpha = alpha,
                    size = v2(MARKER_W, MARKER_H),
                    position = v2(math.floor(x - half), math.floor((COMPASS_H - MARKER_H) / 2)),
                },
            }
            -- label: the destination nearest the middle of the compass
            if showLabel and (not labelRel or math.abs(rel) < labelRel) then
                labelRel = math.abs(rel)
                if via then
                    labelText = dest.name .. (via == 'gate' and '  (gate this way)' or '  (exit this way)')
                else
                    local d = math.sqrt(dx * dx + dy * dy) * UNITS_TO_M
                    labelText = string.format('%s  %d m', dest.name, math.floor(d + 0.5))
                end
            end
        end
    end
    markers.layout.content = ui.content(content)
    markers:update()

    if label.layout.props.text ~= labelText then
        label.layout.props.text = labelText
        label:update()
    end
end

return {
    engineHandlers = { onFrame = onFrame },
}
