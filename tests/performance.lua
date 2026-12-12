-- Run from the repository root: lua tests/performance.lua
local clock, clockReads, screenReads, renders = 0, 0, 0, 0
local scheduled
local frame = { x = 0, y = 25, w = 1000, h = 775 }
local screen = {
    getUUID = function() return "screen" end,
    frame = function() screenReads = screenReads + 1; return frame end,
    fullFrame = function() screenReads = screenReads + 1; return { x = 0, y = 0, w = 1000, h = 800 } end,
}
local screens = { screen }
local fakeHS = {
    logger = { new = function() return {} end },
    spoons = { bindHotkeysToSpec = function() end },
    screen = { allScreens = function() screenReads = screenReads + 1; return screens end },
    timer = {
        absoluteTime = function() clockReads = clockReads + 1; return clock end,
        secondsSinceEpoch = function() return clock / 1e9 end,
        doAfter = function(delay, callback)
            scheduled = { delay = delay, callback = callback, stop = function() end }
            return scheduled
        end,
    },
    canvas = { windowLevels = { floating = 3 }, windowBehaviors = { canJoinAllSpaces = 1 },
        new = function(rect)
            local cv = { rect = rect, moves = 0 }
            function cv:level() end
            function cv:behavior() end
            function cv:show() end
            function cv:hide() end
            function cv:frame(f) self.rect = f; self.moves = self.moves + 1 end
            function cv:delete() self.deleted = true end
            function cv:insertElement(e) self[#self + 1] = e end
            function cv:removeElement(i) table.remove(self, i) end
            return cv
        end },
}
local env = setmetatable({ hs = fakeHS }, { __index = _G })
local obj = assert(loadfile("init.lua", "t", env))()
obj:_ensureOverlays()
local cv, initialReads = obj._overlays.screen, screenReads
for _ = 1, 100 do obj:_ensureOverlays(); obj:_renderHoles() end
assert(screenReads == initialReads and cv.moves == 0, "steady redraws must not query or reposition displays")
assert(clockReads == 0, "disabled profiling must not read the clock")
frame = { x = 0, y = 25, w = 800, h = 575 }
obj._screensDirty = true
obj:_ensureOverlays()
obj:_renderHoles()
assert(cv.moves == 1 and cv[1].frame.w == 800, "screen changes must refresh canvas and background")
obj._screensDirty = true
obj:_ensureOverlays()
assert(cv.moves == 1, "unchanged screen notifications must not reposition canvases")
-- Dirty rendering must not even access an unrelated display's canvas.
obj._overlays.unrelated = setmetatable({}, { __index = function() error("unrelated display visited") end })
obj:_renderHoles({ screen = true })
obj._overlays.unrelated = nil
-- A pending drag frame advances fades and draws the union exactly once.
obj._running = true
obj.fadeOutDuration = 0.3
obj._retiringHoles = { { uuid = "screen", winId = 9, alpha = 1, graceUntil = 0 } }
local draw = obj._renderHoles
local lastDirty
function obj:_renderHoles(dirty) renders = renders + 1; lastDirty = dirty end
function obj:_redrawGeometry(deferRender)
    assert(deferRender, "combined frame must defer geometry rendering")
    return { other = true }
end
obj:_scheduleGeometryRedraw()
clock = 100000000
obj:_tickFade()
assert(renders == 0, "fade timer must defer to pending drag frame")
scheduled.callback()
assert(renders == 1 and lastDirty.screen and lastDirty.other, "one render must cover both fade and geometry changes")
assert(obj._retiringHoles[1].alpha < 1, "combined frame must advance fade")
clock = 400000000
obj:_tickFade()
assert(renders == 2 and #obj._retiringHoles == 0, "fade must finish after dragging ends")
-- Profiling results are aggregates and snapshots; reset preserves returned data.
obj.profilePerformance = true
local started = obj:_profileStart()
clock = clock + 2000000
obj:_profileFinish("example", started)
started = obj:_profileStart()
clock = clock + 4000000
obj:_profileFinish("example", started)
local stats = obj:performanceStats(true)
assert(stats.example.calls == 2 and stats.example.averageMs == 3 and stats.example.maxMs == 4)
assert(next(obj:performanceStats()) == nil)
stats.example.calls = 0
assert(next(obj:performanceStats()) == nil, "stats must not expose mutable internals")
local membershipQueries = 0
local firstWindow = { id = function() return 1 end, isStandard = function() return true end }
local secondWindow = { id = function() return 2 end, isStandard = function() return true end }
local appWindows = { firstWindow }
local app = {
    pid = function() return 5 end,
    allWindows = function() membershipQueries = membershipQueries + 1; return appWindows end,
}
assert(obj:_windowsForApp(app)[1] == firstWindow)
obj:_windowsForApp(app)
assert(membershipQueries == 1, "hover revisits must reuse app membership")
appWindows = { secondWindow }
obj:_setSuspended(true)
assert(obj:_windowsForApp(app)[1] == secondWindow and membershipQueries == 2, "snapshot invalidation must clear app membership too")
obj._renderHoles = draw
screens = {}
obj._screensDirty = true
obj:_ensureOverlays()
assert(cv.deleted and not obj._overlays.screen and not obj._screenGeometry.screen, "disconnected screen must be removed")
print("render/profiling tests passed")
