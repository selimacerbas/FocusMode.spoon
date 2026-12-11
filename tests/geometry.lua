-- Run from the repository root: lua tests/geometry.lua
local timers, watchers = {}, {}
local events = { windowMoved = "moved", windowResized = "resized", elementDestroyed = "destroyed" }
local fakeHS = {
    logger = { new = function() return { w = function() end } end },
    spoons = { bindHotkeysToSpec = function() end },
    uielement = { watcher = events },
    timer = { absoluteTime = function() return 1000000000 end, doAfter = function(delay, callback)
        local timer = { delay = delay, callback = callback }
        function timer:stop() self.stopped = true end
        timers[#timers + 1] = timer
        return timer
    end },
}
local env = setmetatable({ hs = fakeHS }, { __index = _G })
local obj = assert(loadfile("init.lua", "t", env))()
local screen = {
    getUUID = function() return "screen" end,
    frame = function() return { x = 0, y = 0, w = 1000, h = 800 } end,
}
screen.fullFrame = screen.frame
local app = { pid = function() return 1 end }
local function window(id)
    local win = { rect = { x = 10, y = 20, w = 200, h = 100 } }
    function win:id() return id end
    function win:isStandard() return true end
    function win:isMinimized() return false end
    function win:application() return app end
    function win:screen() return screen end
    function win:frame() return self.rect end
    function win:newWatcher(callback)
        local watcher = { callback = callback }
        function watcher:start(subscriptions) self.subscriptions = subscriptions end
        function watcher:stop() self.stopped = true end
        function watcher:emit(event) self.callback(win, event, self) end
        watchers[#watchers + 1] = watcher
        return watcher
    end
    return win
end
local first, second = window(1), window(2)
local focused = first
fakeHS.application = { frontmostApplication = function() return app end }
fakeHS.window = { focusedWindow = function() return focused end }
fakeHS.screen = { find = function() return screen end, allScreens = function() return { screen } end }
local listCalls = 0
fakeHS.window.list = function(all)
    assert(all)
    listCalls = listCalls + 1
    local result = {}
    for _, win in ipairs({ first, second }) do
        local f = win.rect
        result[#result + 1] = { kCGWindowNumber = win:id(),
            kCGWindowBounds = { X = f.x, Y = f.y, Width = f.w, Height = f.h } }
    end
    return result
end
local appScans = 0
function app:allWindows() appScans = appScans + 1; return { first, second } end
local canvasWrites = 0
local function trackedElement(values)
    return setmetatable({}, {
        __index = values,
        __newindex = function(_, key, value)
            canvasWrites = canvasWrites + 1
            values[key] = value
        end,
    })
end
local canvas = { trackedElement({}) }
function canvas:insertElement(element) self[#self + 1] = trackedElement(element) end
function canvas:removeElement(index) table.remove(self, index) end
obj._overlays = { screen = canvas }
obj._ensureOverlays = function(self)
    if not self._screensDirty then return end
    self._screenGeometry = {}
    for _, scr in ipairs(fakeHS.screen.allScreens()) do
        self._screenGeometry[scr:getUUID()] = { uuid = scr:getUUID(), frame = scr:frame(), full = scr:fullFrame() }
    end
    self._screensDirty = false
end
obj._running = true
obj.mouseDim = false
obj.fadeOutDuration = 0
obj:_redraw()
assert(#watchers == 2, "all focused-app cutouts must be watched")
local writesBefore = canvasWrites
obj:_redraw()
assert(#watchers == 2, "redraw must reuse watchers")
assert(appScans == 1, "unchanged app membership must be reused across redraws")
assert(canvasWrites == writesBefore, "identical redraw must not rewrite canvas attributes")
local firstWatcher = obj._geometryWatchers[1]
first.rect = { x = 80, y = 90, w = 300, h = 150 }
firstWatcher:emit(events.windowMoved)
local pending = obj._geometryTimer
for _ = 1, 100 do firstWatcher:emit(events.windowResized) end
assert(#timers == 1 and obj._geometryTimer == pending, "movement must not postpone pending redraw")
assert(pending.delay == 0, "first geometry update should run on next event-loop turn")
local scansBeforeMove = appScans
local listCallsBeforeMove = listCalls
local oldFrame, oldScreen = first.frame, first.screen
first.frame = function() error("drag update must not query Accessibility frame") end
first.screen = function() error("drag update must not query Accessibility screen") end
pending.callback()
first.frame, first.screen = oldFrame, oldScreen
assert(listCalls == listCallsBeforeMove + 1, "one WindowServer query per update")
assert(appScans == scansBeforeMove, "geometry updates must not enumerate app windows")
assert(canvasWrites == writesBefore + 1, "moving one window should only write that cutout's frame")
assert(canvas[2].frame.x == 80 and canvas[2].frame.w == 300, "redraw must use latest geometry")
assert(obj._geometryTimer == nil and #timers == 1, "must not poll while idle")
-- An app that sends no AX move notification must still follow title-bar dragging.
fakeHS.eventtap = { event = { types = { mouseMoved = 1, leftMouseDragged = 2, leftMouseUp = 3 } } }
first.rect = { x = 100, y = 110, w = 300, h = 150 }
local drag = { getType = function() return 2 end }
for _ = 1, 100 do assert(obj:_handlePointerEvent(drag) == false) end
assert(#timers == 2 and obj._mouseTimer == nil, "drag must share one bounded geometry timer")
assert(obj._geometryTimer.delay == 1 / 60, "subsequent updates must remain throttled at 60 fps")
obj._geometryTimer.callback()
assert(canvas[2].frame.x == 100, "drag must update without AX notification")
local rendered = 0
local render = obj._renderHoles
function obj:_renderHoles() rendered = rendered + 1; return render(self) end
obj:_handlePointerEvent(drag)
obj._geometryTimer.callback()
assert(rendered == 0, "dragging without window geometry changes must not repaint")
local beforePointer = #timers
obj:_handlePointerEvent({ getType = function() return 1 end })
assert(#timers == beforePointer, "mouseDim=false must not schedule hover work")
local otherScreen = {
    getUUID = function() return "other" end,
    frame = function() return { x = 1000, y = 0, w = 1000, h = 800 } end,
    fullFrame = function() return { x = 1000, y = 0, w = 1000, h = 800 } end,
}
fakeHS.screen.allScreens = function() return { screen, otherScreen } end
obj._screensDirty = true
fakeHS.screen.find = function(uuid) return uuid == "other" and otherScreen or screen end
local otherCanvas = { trackedElement({}), insertElement = canvas.insertElement, removeElement = canvas.removeElement }
obj._overlays.other = otherCanvas
obj._prevHoles = { screen = { [1] = obj._activeHoles.screen[1].rect } }
first.rect = { x = 1100, y = 110, w = 300, h = 150 }
obj:_redrawGeometry()
assert(otherCanvas[2].frame.x == 100, "cross-display drag must use destination-local coordinates")
assert(obj._prevHoles.other[1] and not obj._prevHoles.screen[1], "cross-display drag must relocate fade history")
local validList = fakeHS.window.list
fakeHS.window.list = function() return false end
obj:_redrawGeometry()
assert(otherCanvas[2].frame.x == 100, "failed WindowServer read must preserve last geometry")
fakeHS.window.list = validList
first.rect = { x = 100, y = 110, w = 300, h = 150 }
obj:_redrawGeometry()
assert(#otherCanvas == 1, "moving back must remove the old display cutout")
obj.perWindowFocus = true
focused = second
obj:_redraw()
assert(firstWatcher.stopped and not obj._geometryWatchers[1], "remove inactive cutout watchers")
firstWatcher:emit(events.windowMoved)
assert(obj._geometryTimer == nil, "ignore stale callbacks")
local secondWatcher = obj._geometryWatchers[2]
obj._suspended = true
secondWatcher:emit(events.windowMoved)
assert(obj._geometryTimer == nil, "no redraw scheduled during screenshots")
obj._suspended = false
secondWatcher:emit(events.windowMoved)
pending = obj._geometryTimer
obj._suspended = true
pending.callback()
assert(obj._geometryWatchers[2] == secondWatcher, "pending callback must not redraw while suspended")
obj._suspended = false
secondWatcher:emit(events.elementDestroyed)
assert(secondWatcher.stopped and not obj._geometryWatchers[2], "destroyed windows must release watchers")
pending = obj._redrawTimer
obj._running = false
obj:_stopWatchers()
assert(pending.stopped and obj._geometryTimer == nil)
obj._running = true
obj:_redraw()
local restartedWatcher = obj._geometryWatchers[2]
assert(restartedWatcher and restartedWatcher ~= secondWatcher, "restart must rebuild watchers")
obj._running = false
obj:_stopWatchers()
assert(restartedWatcher.stopped and next(obj._geometryWatchers) == nil, "stop must release all watchers")
print("geometry tests passed")
