-- NGLA Map and Tracking Overhaul: how the map gets on the screen. See edition.lua.
--
-- This edition takes the place of the built-in Map window everywhere.

local I = require('openmw.interfaces')

local lands = require('scripts.NGLA.lands')

local host = {}

-- show(solo) and hide() are map.lua's; solo = the full-size map on its own
function host.attach(show, hide)
    I.UI.registerWindow('Map', function() show() end, hide)
end

-- open the full-size map on its own; attach()'s show follows
function host.open()
    I.UI.setMode('Interface', { windows = { 'Map' } })
end

-- whether the map key and the compass work where the player is now
function host.enabled()
    return true
end

local otherMapOff = false

function host.onFrame()
    -- "Cyrodiil: Starry Heart of Nirn" has a map of its own; ours takes its place
    if not otherMapOff and lands.cyrodiil and I.CyrodiilMap then
        otherMapOff = true
        I.CyrodiilMap.enable(false)
    end
end

-- last word on what map.lua returns to the engine
function host.finish(script)
    return script
end

return host
