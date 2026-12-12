-- Run from the repository root: lua tests/mouse.lua
local scans, frameReads, redraws, appScans = 0, 0, 0, 0
local point = { x = 50, y = 50 }
local screen, app = {}, { pid = function() return 1 end }
local function window(id, rect)
    return {
        id = function() return id end,
        isStandard = function() return true end,
        isMinimized = function() return false end,
        application = function() return app end,
        screen = function() error("hover/cutouts must not read AX screen geometry") end,
        frame = function() frameReads = frameReads + 1; return rect end,
    }
end
local front = window(1, { x = 0, y = 0, w = 100, h = 100 })
local back = window(2, { x = 0, y = 0, w = 200, h = 200 })
function app:allWindows() appScans = appScans + 1; return { front, back } end
local list = {
    { kCGWindowNumber = 1, kCGWindowOwnerPID = 1, kCGWindowBounds = { X = 0, Y = 0, Width = 100, Height = 100 } },
    { kCGWindowNumber = 2, kCGWindowOwnerPID = 1, kCGWindowBounds = { X = 0, Y = 0, Width = 200, Height = 200 } },
}
local fakeHS = {
    logger = { new = function() return {} end },
    spoons = { bindHotkeysToSpec = function() end },
    mouse = { absolutePosition = function() return point end },
    window = { list = function() scans = scans + 1; return list end,
        orderedWindows = function() error("must not enumerate all applications") end },
    application = {
        runningApplications = function() return { app } end,
        applicationForPID = function() error("must not resolve raw WindowServer PIDs") end,
    },
}
local env = setmetatable({ hs = fakeHS }, { __index = _G })
local obj = assert(loadfile("init.lua", "t", env))()
function obj:_scheduleRedraw()
    redraws = redraws + 1
    local _, id = self:_windowUnderMouse()
    self._lastMouseWinId = id
end
obj:_handleMouseMoved()
assert(frameReads == 0 and appScans == 1, "snapshot must not query AX geometry; app membership resolves once")
local reads = frameReads
for _ = 1, 1000 do obj:_handleMouseMoved() end
assert(scans == 1 and frameReads == reads and redraws == 1, "hover inside same window must not query AX or repaint")
point = { x = 150, y = 150 }
obj:_handleMouseMoved()
assert(obj._lastMouseWinId == 2 and redraws == 2)
point = { x = 50, y = 50 }
obj:_handleMouseMoved()
assert(obj._lastMouseWinId == 1, "overlapping top window must win even inside previous window's frame")
point = { x = 500, y = 500 }
obj:_handleMouseMoved()
local beforeDesktop = redraws
for _ = 1, 1000 do obj:_handleMouseMoved() end
assert(scans == 1 and frameReads == reads and redraws == beforeDesktop, "empty desktop must be cached too")
obj._mouseWindows = nil
obj._windowSnapshot = nil
obj:_handleMouseMoved()
assert(scans == 2, "invalidated snapshot must refresh")
-- Fade animation must render cached holes without running focus or hover queries.
obj._retiringHoles = { { uuid = "screen", winId = 1, alpha = 1, graceUntil = 0 } }
fakeHS.timer = { secondsSinceEpoch = function() return 0.1 end }
local renders = 0
function obj:_renderHoles() renders = renders + 1 end
function obj:_redraw() error("fade must not recompute windows") end
obj:_tickFade()
assert(renders == 1 and scans == 2)
-- Moving between windows of one app does not alter app-wide cutouts.
obj._lastMouseAppId = 1
obj._lastMouseWinId = 1
point = { x = 150, y = 150 }
local beforeSameApp = redraws
obj:_handleMouseMoved()
assert(obj._lastMouseWinId == 2 and redraws == beforeSameApp, "same-app hover must not rebuild cutouts")
obj.perWindowFocus = true
point = { x = 50, y = 50 }
obj:_handleMouseMoved()
assert(redraws == beforeSameApp + 1, "per-window hover must still redraw")
-- Full focus/hover cutouts share the same snapshot, with no AX geometry calls.
obj.perWindowFocus = false
obj._screenGeometry = { screen = { uuid = "screen", frame = { x = 0, y = 25, w = 1000, h = 775 },
    full = { x = 0, y = 0, w = 1000, h = 800 } } }
fakeHS.application.frontmostApplication = function() return app end
local beforeCompute = scans
local holes, windows = obj:_computeHolesPerScreen()
assert(scans == beforeCompute and frameReads == 0 and appScans == 1, "cutouts must reuse snapshot and membership")
assert(#holes.screen == 2 and holes.screen[1].rect.y == -25 and windows[1] == front)
-- WindowServer z-order wins; nonstandard overlays cannot become hover targets.
local third = window(3, {})
local overlay = { id = function() return 99 end, isStandard = function() return false end }
local otherApp = { pid = function() return 2 end, allWindows = function() return { overlay, third } end }
third.application = function() return otherApp end
fakeHS.application.runningApplications = function() return { app, otherApp } end
local originalList = list
list = {
    { kCGWindowNumber = 99, kCGWindowOwnerPID = 2, kCGWindowBounds = { X = 0, Y = 0, Width = 1000, Height = 800 } },
    { kCGWindowNumber = 3, kCGWindowOwnerPID = 2, kCGWindowBounds = { X = 0, Y = 0, Width = 100, Height = 100 } },
    originalList[1], originalList[2],
}
obj._windowSnapshot, obj._mouseWindows = nil, nil
local hovered = obj:_windowUnderMouse()
assert(hovered == third, "nonstandard overlay must be skipped in front-to-back hit testing")
beforeCompute = scans
holes, windows = obj:_computeHolesPerScreen()
assert(#holes.screen == 3 and windows[3] == third and scans == beforeCompute and frameReads == 0,
    "cross-app hover must reuse WindowServer bounds for both apps")
obj.perWindowFocus = true
fakeHS.window.focusedWindow = function() return front end
holes = obj:_computeHolesPerScreen()
assert(#holes.screen == 2, "per-window focus must include only focused and hovered windows")
obj.perWindowFocus = false
list = originalList
-- A window absent from WindowServer (minimized/off-Space) must not get a cutout.
list = { list[1] }
obj._windowSnapshot = nil
obj._mouseWindows = nil
holes = obj:_computeHolesPerScreen()
assert(#holes.screen == 1)
-- Failed snapshot reads preserve existing cutouts, instead of briefly dimming everything.
obj._activeHoles, obj._activeWindows = holes, windows
fakeHS.window.list = function() return false end
obj._windowSnapshot = nil
obj._mouseWindows = nil
assert(obj:_computeHolesPerScreen() == holes)
-- Non-application/stale PIDs must never be resolved, even under repeated hover.
local applicationScans = 0
fakeHS.application.runningApplications = function()
    applicationScans = applicationScans + 1
    return { app, otherApp }
end
fakeHS.window.list = function()
    return {
        { kCGWindowNumber = 4000, kCGWindowOwnerPID = 400,
            kCGWindowBounds = { X = 0, Y = 0, Width = 1000, Height = 800 } },
        originalList[1],
    }
end
obj._windowSnapshot, obj._mouseWindows = nil, nil
obj._windowObjects, obj._appWindowCache = {}, {}
point = { x = 50, y = 50 }
for _ = 1, 1000 do assert(obj:_windowUnderMouse() == front) end
assert(applicationScans == 1, "unknown PID must not cause repeated application lookups")
print("mouse performance tests passed")
