--- === FocusMode ===
--- A Hammerspoon Spoon that dims everything except your focused app
--- (and optionally the app under your mouse cursor).

local obj                         = {}
obj.__index                       = obj

obj.name                          = "FocusMode"
obj.version                       = "0.3.1"
obj.author                        = "Selim Acerbas"
obj.homepage                      = "https://github.com/selimacerbas/FocusMode.spoon"
obj.license                       = "MIT"

-- ==========
-- Settings (can be changed by users before :start())
-- ==========

--- Dim overlay opacity (0..1). 0.45 is a gentle shade; increase to dim more strongly.
obj.dimAlpha                      = 0.45

--- Corner radius for undimmed windows (visual nicety). Set to 0 for sharp edges.
obj.windowCornerRadius            = 6

--- If true, the app under the mouse pointer is also undimmed (even if it isn't focused).
--- (Renamed from `mouseUndim` → `mouseDim`; old key is still honored.)
obj.mouseDim                      = true

--- Throttle for mouse move updates, in seconds (prevents excessive redraws).
obj.mouseUpdateThrottle           = 0.05

--- Debounce for focus/move/resize event bursts (helps tilers like PaperWM settle frames)
obj.eventSettleDelay              = 0.03

--- Minimum interval between direct window move/resize redraws (seconds).
obj.windowUpdateThrottle          = 1 / 60

--- Collect aggregate wall-clock timings; inspect with :performanceStats().
obj.profilePerformance            = false

--- If true, only the single focused window is undimmed (not all windows of the focused app).
--- Useful when you have multiple windows of the same app (e.g. Ghostty, Firefox).
obj.perWindowFocus                = false

--- Duration in seconds for departing windows to fade back into the dim.
--- Set to 0 for instant dimming (v0.2 behavior).
obj.fadeOutDuration               = 0.3

--- Grace period in seconds before a departing hole starts fading.
--- Switching back within this time instantly restores it. Set to 0 to start fading immediately.
obj.dimDelay                      = 0.0

--- Screenshot awareness: temporarily hide overlays while taking screenshots
obj.screenshotAware               = true
obj.screenshotSuspendSecondsShort = 3.0  -- ⌘⇧3 / ⌘⇧4 quick captures
obj.screenshotSuspendSecondsUI    = 12.0 -- ⌘⇧5 toolbar (longer session)

--- If true, bind default hotkeys automatically when the Spoon is loaded.
obj.autoBindDefaultHotkeys        = true

--- Default hotkeys (users can override with :bindHotkeys).
obj.defaultHotkeys                = {
    start = { { "ctrl", "alt", "cmd" }, "I" },
    stop  = { { "ctrl", "alt", "cmd" }, "O" },
}

-- ==========
-- Internals
-- ==========

obj._log                          = hs.logger.new("FocusMode", "info")
obj._overlays                     = {}  -- screenUUID -> hs.canvas
obj._wf                           = nil -- hs.window.filter instance
obj._screenWatcher                = nil -- hs.screen.watcher
obj._mouseTap                     = nil -- hs.eventtap for mouse moved
obj._mouseTimer                   = nil -- throttle timer for mouse
obj._redrawTimer                  = nil -- debounce timer for redraw coalescing
obj._menubar                      = nil -- hs.menubar indicator
obj._running                      = false
obj._geometryWatchers             = {}  -- windowID -> hs.uielement.watcher
obj._geometryTimer                = nil -- bounded redraws during movement
obj._lastGeometryUpdate           = nil
obj._activeWindows                = {}
obj._activeHoles                  = {}
obj._renderState                  = {} -- last values written to each canvas
obj._screenGeometry               = {} -- screenUUID -> cached workspace/full frames
obj._screensDirty                 = true
obj._performance                  = {}
obj._mouseWindows                 = nil -- ordered hit-test snapshot, invalidated by window events
obj._appWindowCache               = {} -- appPID -> standard window list
obj._windowObjects                = {} -- appPID -> {windowID -> hs.window}
obj._windowSnapshot               = nil -- shared WindowServer order and geometry

-- Screenshot-awareness internals
obj._suspended                    = false
obj._suspendTimer                 = nil
obj._ssKeyTap                     = nil -- keyDown tap for ⌘⇧3/4/5/6
obj._ssAppWatcher                 = nil -- watches Screenshot app activation/termination
obj._spaceWatcher                 = nil -- hs.spaces.watcher for space changes

-- Fade transition internals
obj._prevHoles                    = {}  -- screenUUID -> {winId -> rect} from last redraw
obj._retiringHoles                = {}  -- array of {uuid, winId, rect, alpha, createdAt, graceUntil}
obj._fadeTimer                    = nil -- 30fps timer for animating retiring holes

-- Last hovered target (avoids redraws when the undimmed selection is unchanged)
obj._lastMouseAppId               = nil
obj._lastMouseWinId               = nil
obj._lastMouseWinFrame            = nil

-- Utility: shallow copy
local function copy(t)
    local r = {}
    for k, v in pairs(t) do r[k] = v end
    return r
end

-- Profiling is opt-in: no clock reads or per-event logging when disabled.
function obj:_profileStart()
    if self.profilePerformance then return hs.timer.absoluteTime() end
end

function obj:_profileFinish(name, started)
    if not started then return end
    local ms = (hs.timer.absoluteTime() - started) / 1e6
    local stat = self._performance[name] or { calls = 0, totalMs = 0, maxMs = 0 }
    stat.calls, stat.totalMs = stat.calls + 1, stat.totalMs + ms
    stat.maxMs = math.max(stat.maxMs, ms)
    self._performance[name] = stat
end

--- FocusMode:performanceStats([reset]) -> table
--- Return aggregate elapsed timings (not CPU percentages), optionally clearing them.
function obj:performanceStats(reset)
    local result = {}
    for name, stat in pairs(self._performance) do
        result[name] = { calls = stat.calls, totalMs = stat.totalMs,
            averageMs = stat.totalMs / stat.calls, maxMs = stat.maxMs }
    end
    if reset then self._performance = {} end
    return result
end

-- Share WindowServer geometry between hover detection, cutouts, and drag frames.
function obj:_getWindowSnapshot(refresh)
    if self._windowSnapshot and not refresh then return self._windowSnapshot end
    local started = self:_profileStart()
    local list = hs.window.list(true)
    self:_profileFinish("windowServer", started)
    if type(list) ~= "table" then return nil end
    local snapshot = { ordered = {}, byId = {} }
    for _, info in ipairs(list) do
        local id, b = info.kCGWindowNumber, info.kCGWindowBounds
        if type(id) == "number" and type(b) == "table"
            and type(b.X) == "number" and type(b.Y) == "number"
            and type(b.Width) == "number" and type(b.Height) == "number"
            and b.Width > 0 and b.Height > 0 and info.kCGWindowAlpha ~= 0 then
            local entry = { id = id, appId = info.kCGWindowOwnerPID,
                frame = { x = b.X, y = b.Y, w = b.Width, h = b.Height } }
            snapshot.ordered[#snapshot.ordered + 1] = entry
            snapshot.byId[id] = entry
        end
    end
    self._windowSnapshot = snapshot
    self._mouseWindows = snapshot.ordered
    return snapshot
end

-- Only resolve Accessibility objects for windows actually under the pointer.
-- Standard-window classification is cached with app membership, never geometry.
function obj:_windowUnderMouse()
    local pt = hs.mouse.absolutePosition()
    if not self._mouseWindows then
        local started = self:_profileStart()
        local snapshot = self:_getWindowSnapshot()
        self:_profileFinish("hoverSnapshot", started)
        if not snapshot then return nil end
    end
    for _, entry in ipairs(self._mouseWindows) do
        local f = entry.frame
        if pt.x >= f.x and pt.x <= f.x + f.w and pt.y >= f.y and pt.y <= f.y + f.h then
            local pid = entry.appId
            if pid then
                if not self._windowObjects[pid] then
                    -- WindowServer also lists system/non-app processes and stale PIDs.
                    -- Resolving those directly logs an NSRunningApplication error on
                    -- every hover check. Index real applications once per snapshot.
                    local snapshot = self._windowSnapshot
                    if not snapshot.applications then
                        snapshot.applications = {}
                        for _, app in ipairs(hs.application.runningApplications()) do
                            snapshot.applications[app:pid()] = app
                        end
                    end
                    local app = snapshot.applications[pid]
                    if app then self:_windowsForApp(app) end
                end
                local window = self._windowObjects[pid] and self._windowObjects[pid][entry.id]
                if window then return window, entry.id, pid end
            end
        end
    end
    return nil, nil
end

-- Match a WindowServer rect to its largest intersecting display using cached bounds.
function obj:_screenForFrame(frame)
    local target, largest = nil, 0
    for _, screen in pairs(self._screenGeometry) do
        local f = screen.full
        local area = math.max(0, math.min(frame.x + frame.w, f.x + f.w) - math.max(frame.x, f.x))
            * math.max(0, math.min(frame.y + frame.h, f.y + f.h) - math.max(frame.y, f.y))
        if area > largest then target, largest = screen, area end
    end
    return target
end

-- ------------- Screenshot awareness helpers -------------

local function _isScreenshotApp(app)
    if not app then return false end
    local bid = app:bundleID()
    -- Known Apple screenshot UI bundle; keep name fallback for safety
    if bid == "com.apple.screencaptureui" then return true end
    local name = app:name() or ""
    return (name == "Screenshot" or name == "Screen Shot" or name == "Grab")
end

function obj:_applySuspendState()
    for _, cv in pairs(self._overlays) do
        if self._suspended then cv:hide() else cv:show() end
    end
end

function obj:_setSuspended(flag)
    if self._suspended == flag then return end
    self._suspended = flag
    self._mouseWindows = nil
    self._appWindowCache = {}
    self._windowObjects = {}
    self._windowSnapshot = nil
    if flag then
        -- Entering suspend: stop any ongoing fades
        self._retiringHoles = {}
        self._prevHoles = {}
        if self._fadeTimer then self._fadeTimer:stop(); self._fadeTimer = nil end
    end
    self:_applySuspendState()
    self:_updateMenubarTooltip()
    -- Optional: nudge a redraw after resuming
    if not flag then self:_scheduleRedraw() end
end

function obj:_suspendFor(seconds)
    self:_setSuspended(true)
    if self._suspendTimer then
        self._suspendTimer:stop(); self._suspendTimer = nil
    end
    self._suspendTimer = hs.timer.doAfter(seconds or self.screenshotSuspendSecondsShort, function()
        self._suspendTimer = nil
        self:_setSuspended(false)
    end)
end

-- --------------------------------------------------------

-- Rebuild overlays for all screens if needed
function obj:_ensureOverlays()
    if not self._screensDirty then return end
    local screens = hs.screen.allScreens()
    local known = {}

    for _, s in ipairs(screens) do
        local uuid = s:getUUID()
        known[uuid] = true
        local frame, full = s:frame(), s:fullFrame()
        local previous = self._screenGeometry[uuid]
        self._screenGeometry[uuid] = { uuid = uuid, frame = frame, full = full }
        if not self._overlays[uuid] then
            -- Use the workspace frame so the menubar/dock stay undimmed.
            local cv = hs.canvas.new(frame)
            cv:level(hs.canvas.windowLevels.floating)

            -- Original behavior: join all Spaces + click-through
            local wb = hs.canvas.windowBehaviors
            local behaviors = { wb.canJoinAllSpaces }
            if wb.ignoresMouseEvents then table.insert(behaviors, wb.ignoresMouseEvents) end
            cv:behavior(behaviors)

            -- Do not activate Hammerspoon when the canvas is clicked
            if cv.clickActivating then cv:clickActivating(false) end

            -- Element #1: the dim background covering the screen frame
            cv[1] = {
                type = "rectangle",
                action = "fill",
                fillColor = { red = 0, green = 0, blue = 0, alpha = self.dimAlpha },
                roundedRectRadii = { xRadius = 0, yRadius = 0 },
            }

            if self._suspended then cv:hide() else cv:show() end
            self._overlays[uuid] = cv
            self._renderState[uuid] = nil
        else
            -- Keep the canvas positioned to the current screen frame (if resolution changed)
            if not previous or previous.frame.x ~= frame.x or previous.frame.y ~= frame.y
                or previous.frame.w ~= frame.w or previous.frame.h ~= frame.h then
                self._overlays[uuid]:frame(frame)
            end
            -- Keep visibility consistent with suspend state
            if self._suspended then self._overlays[uuid]:hide() else self._overlays[uuid]:show() end
        end
    end

    -- Remove overlays for disconnected screens
    for uuid, cv in pairs(self._overlays) do
        if not known[uuid] then
            cv:delete()
            self._overlays[uuid] = nil
            self._renderState[uuid] = nil
            self._screenGeometry[uuid] = nil
        end
    end
    self._screensDirty = false
end

-- Cache standard-window membership; geometry comes from the shared snapshot.
function obj:_windowsForApp(app)
    local pid = app:pid()
    if not self._appWindowCache[pid] then
        local started = self:_profileStart()
        local windows, byId = {}, {}
        for _, window in ipairs(app:allWindows()) do
            local id = window:id()
            if id and window:isStandard() then
                windows[#windows + 1] = window
                byId[id] = window
            end
        end
        self._appWindowCache[pid], self._windowObjects[pid] = windows, byId
        self:_profileFinish("appWindowQueries", started)
    end
    return self._appWindowCache[pid]
end

-- Compute per-screen hole rectangles for windows to undim
-- Returns: screenUUID -> array of {rect={x,y,w,h}, winId=number}
function obj:_computeHolesPerScreen()
    local holes = {} -- screenUUID -> array of {rect, winId}
    local windows = {} -- windows whose cutouts need direct geometry updates
    local frontApp = hs.application.frontmostApplication()
    local seen = {} -- winId -> true, prevents duplicate holes
    if self._suspended then return holes, windows end
    local snapshot = self:_getWindowSnapshot()
    if not snapshot then return self._activeHoles, self._activeWindows end

    local function addHoleForWindow(w)
        if not w then return end
        local wid = w:id()
        if not wid or seen[wid] then return end
        local entry = snapshot.byId[wid]
        if not entry then return end -- hidden, minimized, or off-Space
        local f = entry.frame
        local screen = self:_screenForFrame(f)
        if not screen then return end
        seen[wid] = true
        local uuid = screen.uuid
        windows[wid] = w
        local sFrame = screen.frame
        local loc = { x = f.x - sFrame.x, y = f.y - sFrame.y, w = f.w, h = f.h }
        holes[uuid] = holes[uuid] or {}
        table.insert(holes[uuid], { rect = loc, winId = wid })
    end

    -- 1) Undim focused window(s)
    if self.perWindowFocus then
        local fw = hs.window.focusedWindow()
        if fw and fw:isStandard() then addHoleForWindow(fw) end
    else
        if frontApp then
            for _, w in ipairs(self:_windowsForApp(frontApp)) do
                addHoleForWindow(w)
            end
        end
    end

    -- 2) Mouse-aware: undim window/app under the cursor
    if self.mouseDim then
        local mw, wid, appId = self:_windowUnderMouse()
        self._lastMouseAppId = appId
        if mw then
            self._lastMouseWinId = wid
            self._lastMouseWinFrame = snapshot.byId[wid].frame

            if self.perWindowFocus then
                addHoleForWindow(mw)
            else
                local app = mw:application()
                if app then
                    for _, w in ipairs(self:_windowsForApp(app)) do
                        addHoleForWindow(w)
                    end
                else
                    addHoleForWindow(mw)
                end
            end
        else
            self._lastMouseWinId = nil
            self._lastMouseWinFrame = nil
        end
    end

    return holes, windows
end

-- Unlike window.filter's delayed movement events, these arrive during dragging.
function obj:_scheduleGeometryRedraw()
    if not self._running or self._suspended or self._geometryTimer then return end
    local now = hs.timer.absoluteTime() / 1e9
    local delay = self._lastGeometryUpdate and
        math.max(0, self.windowUpdateThrottle - (now - self._lastGeometryUpdate)) or 0
    self._geometryTimer = hs.timer.doAfter(delay, function()
        self._geometryTimer = nil
        if not self._running or self._suspended then return end
        self._lastGeometryUpdate = hs.timer.absoluteTime() / 1e9
        local dirty = self:_tickFade(true)
        local geometryDirty = self:_redrawGeometry(true)
        for uuid in pairs(geometryDirty) do dirty[uuid] = true end
        if next(dirty) then self:_renderHoles(dirty) end
    end)
end

-- Read actual on-screen bounds from WindowServer in one query. AX frame/screen
-- reads can wait on the dragged app, so none belong in this latency-sensitive path.
function obj:_redrawGeometry(deferRender)
    local dirty = {}
    if not next(self._activeWindows) then return dirty end
    self:_ensureOverlays()
    local snapshot = self:_getWindowSnapshot(true)
    if not snapshot then return dirty end
    local changed, updated = false, {}
    for uuid, holes in pairs(self._activeHoles) do
        for _, hole in ipairs(holes) do
            local entry = snapshot.byId[hole.winId]
            local f = entry and entry.frame
            local target, largest = nil, 0
            if f then
                for _, screen in pairs(self._screenGeometry) do
                    local sf = screen.full
                    local area = math.max(0, math.min(f.x + f.w, sf.x + sf.w) - math.max(f.x, sf.x))
                        * math.max(0, math.min(f.y + f.h, sf.y + sf.h) - math.max(f.y, sf.y))
                    if area > largest or (area == largest and area > 0 and screen.uuid == uuid) then
                        target, largest = screen, area
                    end
                end
            end
            local destination, rect = uuid, hole.rect
            if target and self._overlays[target.uuid] then
                destination = target.uuid
                rect = { x = f.x - target.frame.x, y = f.y - target.frame.y, w = f.w, h = f.h }
            end
            local old = hole.rect
            if destination ~= uuid or old.x ~= rect.x or old.y ~= rect.y or old.w ~= rect.w or old.h ~= rect.h then
                if self._prevHoles[uuid] and self._prevHoles[uuid][hole.winId] then
                    self._prevHoles[uuid][hole.winId] = nil
                    self._prevHoles[destination] = self._prevHoles[destination] or {}
                    self._prevHoles[destination][hole.winId] = rect
                end
                changed = true
                dirty[uuid], dirty[destination] = true, true
            end
            updated[destination] = updated[destination] or {}
            table.insert(updated[destination], { winId = hole.winId, rect = rect })
        end
    end
    if changed then
        self._activeHoles = updated
        if not deferRender then self:_renderHoles(dirty) end
    end
    return dirty
end

function obj:_syncGeometryWatchers(windows)
    for wid, watcher in pairs(self._geometryWatchers) do
        if not windows[wid] then
            watcher:stop()
            self._geometryWatchers[wid] = nil
        end
    end
    local events = hs.uielement.watcher
    for wid, window in pairs(windows) do
        if not self._geometryWatchers[wid] then
            local watcher
            local ok, err = pcall(function()
                watcher = window:newWatcher(function(_, event, source)
                    if self._geometryWatchers[wid] ~= source then return end
                    if event == events.elementDestroyed then
                        source:stop()
                        self._geometryWatchers[wid] = nil
                        self._mouseWindows = nil
                        self._appWindowCache = {}
                        self._windowObjects = {}
                        self._windowSnapshot = nil
                        self:_scheduleRedraw()
                        return
                    end
                    self:_scheduleGeometryRedraw()
                end)
                if not watcher then return end
                watcher:start({ events.windowMoved, events.windowResized, events.elementDestroyed })
                self._geometryWatchers[wid] = watcher
            end)
            if not ok then
                if watcher then watcher:stop() end
                self._log.w("Could not watch window geometry: " .. tostring(err))
            end
        end
    end
end

-- Debounced redraw scheduler (coalesce bursts from tilers into one repaint)
function obj:_scheduleRedraw()
    if self._redrawTimer then
        self._redrawTimer:stop()
        self._redrawTimer = nil
    end
    self._redrawTimer = hs.timer.doAfter(self.eventSettleDelay, function()
        self._redrawTimer = nil
        self:_redraw()
    end)
end

-- Update canvas holes according to current focus & mouse state
function obj:_redraw()
    if not self._running then return end
    self:_ensureOverlays()

    local started = self:_profileStart()
    local holesPerScreen, windows = self:_computeHolesPerScreen()
    self:_profileFinish("focusHoverQueries", started)
    started = self:_profileStart()
    self:_syncGeometryWatchers(windows)
    self:_profileFinish("watcherSync", started)
    self._activeWindows = windows
    self._activeHoles = holesPerScreen
    local fadeEnabled = (self.fadeOutDuration or 0) > 0 or (self.dimDelay or 0) > 0

    -- Build lookup of currently active window IDs
    local activeIds = {}
    for _, holeList in pairs(holesPerScreen) do
        for _, h in ipairs(holeList) do
            activeIds[h.winId] = true
        end
    end

    if fadeEnabled then
        local now = hs.timer.secondsSinceEpoch()

        -- Diff: holes in _prevHoles but not in activeIds → retire them
        for uuid, prevMap in pairs(self._prevHoles) do
            for winId, rect in pairs(prevMap) do
                if not activeIds[winId] then
                    local alreadyRetiring = false
                    for _, rh in ipairs(self._retiringHoles) do
                        if rh.winId == winId then alreadyRetiring = true; break end
                    end
                    if not alreadyRetiring then
                        table.insert(self._retiringHoles, {
                            uuid       = uuid,
                            winId      = winId,
                            rect       = rect,
                            alpha      = 1.0,
                            createdAt  = now,
                            graceUntil = now + (self.dimDelay or 0),
                        })
                    end
                end
            end
        end

        -- Promote: if a retiring window is back in active set, remove from retiring
        for i = #self._retiringHoles, 1, -1 do
            if activeIds[self._retiringHoles[i].winId] then
                table.remove(self._retiringHoles, i)
            end
        end

        -- Save current holes for next diff
        self._prevHoles = {}
        for uuid, holeList in pairs(holesPerScreen) do
            self._prevHoles[uuid] = {}
            for _, h in ipairs(holeList) do
                self._prevHoles[uuid][h.winId] = h.rect
            end
        end

        -- Start fade timer if needed
        if #self._retiringHoles > 0 and not self._fadeTimer then
            self._fadeTimer = hs.timer.doEvery(1 / 30, function()
                self:_tickFade()
            end)
        end
    else
        self._prevHoles = {}
        self._retiringHoles = {}
    end

    self:_renderHoles()
end

-- Rendering and fade animation do not need to rediscover focused/hovered windows.
function obj:_renderHoles(dirty)
    local started = self:_profileStart()
    for uuid, cv in pairs(self._overlays) do
        if not dirty or dirty[uuid] then
            local state = self._renderState[uuid] or { holes = {} }
            self._renderState[uuid] = state
            local screen = self._screenGeometry[uuid]
            if screen then
                local sFrame = screen.frame
                if state.width ~= sFrame.w or state.height ~= sFrame.h then
                    cv[1].frame = { x = 0, y = 0, w = sFrame.w, h = sFrame.h }
                    state.width, state.height = sFrame.w, sFrame.h
                end
                if state.dimAlpha ~= self.dimAlpha then
                    cv[1].fillColor = { red = 0, green = 0, blue = 0, alpha = self.dimAlpha }
                    state.dimAlpha = self.dimAlpha
                end
            end

            -- Collect active holes (alpha=1) + retiring holes (fading alpha) for this screen
            local allHoles = {}
            local screenHoles = self._activeHoles[uuid] or {}
            for _, h in ipairs(screenHoles) do
                table.insert(allHoles, { rect = h.rect, alpha = 1.0 })
            end
            for _, rh in ipairs(self._retiringHoles) do
                if rh.uuid == uuid then
                    table.insert(allHoles, { rect = rh.rect, alpha = rh.alpha })
                end
            end

            local numHoles = #allHoles
            local existingHoles = #cv - 1

            -- Canvas attribute writes trigger display work; update only changed values.
            for i = 1, math.min(numHoles, existingHoles) do
                local hole, previous = allHoles[i], state.holes[i]
                local f = hole.rect
                if not previous or previous.x ~= f.x or previous.y ~= f.y
                    or previous.w ~= f.w or previous.h ~= f.h then
                    cv[i + 1].frame = f
                end
                if not previous or previous.alpha ~= hole.alpha then
                    cv[i + 1].fillColor = { red = 1, green = 1, blue = 1, alpha = hole.alpha }
                end
                if not previous or previous.radius ~= self.windowCornerRadius then
                    cv[i + 1].roundedRectRadii = {
                        xRadius = self.windowCornerRadius, yRadius = self.windowCornerRadius,
                    }
                end
            end

            -- Add new hole elements
            for i = existingHoles + 1, numHoles do
                cv:insertElement({
                    type = "rectangle",
                    action = "fill",
                    fillColor = { red = 1, green = 1, blue = 1, alpha = allHoles[i].alpha },
                    frame = allHoles[i].rect,
                    roundedRectRadii = {
                        xRadius = self.windowCornerRadius,
                        yRadius = self.windowCornerRadius,
                    },
                    compositeRule = "destinationOut",
                })
            end

            -- Remove excess hole elements (iterate backward for stable indices)
            for i = existingHoles, numHoles + 1, -1 do
                cv:removeElement(i + 1)
            end
            state.holes = {}
            for i, hole in ipairs(allHoles) do
                local f = hole.rect
                state.holes[i] = { x = f.x, y = f.y, w = f.w, h = f.h,
                    alpha = hole.alpha, radius = self.windowCornerRadius }
            end
        end
    end
    self:_profileFinish("canvasRender", started)
end

-- Fade timer callback: animate retiring holes alpha and clean up finished ones
function obj:_tickFade(deferRender)
    local dirty = {}
    -- A pending geometry frame will advance fades and draw both in one pass.
    if not deferRender and self._geometryTimer then return dirty end
    if #self._retiringHoles == 0 then
        if self._fadeTimer then self._fadeTimer:stop(); self._fadeTimer = nil end
        return dirty
    end

    local now = hs.timer.secondsSinceEpoch()

    for i = #self._retiringHoles, 1, -1 do
        local h = self._retiringHoles[i]
        if now >= h.graceUntil then
            local elapsed = now - h.graceUntil
            local duration = self.fadeOutDuration or 0.3
            local newAlpha
            if duration <= 0 then
                newAlpha = 0
            else
                newAlpha = math.max(0, 1 - elapsed / duration)
            end
            if newAlpha ~= h.alpha then
                h.alpha = newAlpha
                dirty[h.uuid] = true
            end
        end
        if h.alpha <= 0 then
            table.remove(self._retiringHoles, i)
            dirty[h.uuid] = true
        end
    end

    if next(dirty) and not deferRender then
        self:_renderHoles(dirty)
    end

    if #self._retiringHoles == 0 and self._fadeTimer then
        self._fadeTimer:stop()
        self._fadeTimer = nil
    end
    return dirty
end

-- Mouse move handling (throttled); schedule redraw to follow cursor without clicks
function obj:_handleMouseMoved()
    if not self.mouseDim then return end
    if self._suspended then return end -- no-op while screenshots

    local _, wid, appId = self:_windowUnderMouse()
    if not self.perWindowFocus and appId and appId == self._lastMouseAppId then
        self._lastMouseWinId = wid
        return
    end
    if wid ~= self._lastMouseWinId then
        self:_scheduleRedraw()
    end
end

-- Drag events provide geometry updates even for apps that defer AX notifications.
function obj:_handlePointerEvent(event)
    if not self._running or self._suspended then return false end
    local types = hs.eventtap.event.types
    local kind = event:getType()
    if kind == types.leftMouseDragged or kind == types.leftMouseUp then
        self:_scheduleGeometryRedraw()
    end
    if kind ~= types.leftMouseDragged and self.mouseDim and not self._mouseTimer then
        self._mouseTimer = hs.timer.doAfter(self.mouseUpdateThrottle, function()
            self._mouseTimer = nil
            self:_handleMouseMoved()
        end)
    end
    return false
end

function obj:_startWatchers()
    if self._wf then return end

    -- Watch only the CURRENT Space for fewer spurious events
    self._wf = hs.window.filter.new(nil):setCurrentSpace(true)

    local wf = hs.window.filter
    local function safeSubscribe(ev, cb)
        if not ev then return end
        local ok, err = pcall(function() self._wf:subscribe(ev, cb) end)
        if not ok then self._log.w("window.filter event not supported: " .. tostring(ev) .. " -> " .. tostring(err)) end
    end

    local function onEvent()
        if self._suspended then return end
        self._mouseWindows = nil
        self._appWindowCache = {}
        self._windowObjects = {}
        self._windowSnapshot = nil
        self._lastMouseWinFrame = nil -- invalidate mouse cache on window changes
        self:_scheduleRedraw()
    end

    -- Subscribe (omit wf.windowsChanged — it's noisy and redundant here)
    safeSubscribe(wf.windowFocused, onEvent)
    safeSubscribe(wf.windowUnfocused, onEvent)
    safeSubscribe(wf.windowMoved, onEvent)
    safeSubscribe(wf.windowResized, onEvent)
    safeSubscribe(wf.windowMinimized, onEvent)
    safeSubscribe(wf.windowUnminimized, onEvent)
    safeSubscribe(wf.windowDestroyed, onEvent)
    safeSubscribe(wf.windowCreated, onEvent)
    safeSubscribe(wf.windowVisible, onEvent)
    safeSubscribe(wf.windowNotVisible, onEvent)

    -- Screen watcher (resolution/display changes)
    self._screenWatcher = hs.screen.watcher.new(function()
        self._screensDirty = true
        self._mouseWindows = nil
        self._appWindowCache = {}
        self._windowObjects = {}
        self._windowSnapshot = nil
        if self._suspended then return end
        self:_scheduleRedraw()
    end)
    self._screenWatcher:start()

    -- Space change watcher: immediate redraw when switching Spaces
    -- Clear fade state to avoid ghost holes from previous space
    self._spaceWatcher = hs.spaces.watcher.new(function()
        self._screensDirty = true
        self._mouseWindows = nil
        self._appWindowCache = {}
        self._windowObjects = {}
        self._windowSnapshot = nil
        if self._suspended then return end
        self._retiringHoles = {}
        self._prevHoles = {}
        if self._fadeTimer then self._fadeTimer:stop(); self._fadeTimer = nil end
        self:_redraw()
    end)
    self._spaceWatcher:start()

    -- No timer for ordinary pointer motion when mouse dimming is disabled.
    local types = hs.eventtap.event.types
    self._mouseTap = hs.eventtap.new({ types.mouseMoved, types.leftMouseDragged, types.leftMouseUp }, function(event)
        return self:_handlePointerEvent(event)
    end)
    self._mouseTap:start()

    -- === Screenshot awareness ===
    if self.screenshotAware then
        -- 1) Key combo detector for ⌘⇧3/4/5/6 (do not consume the event)
        local keyDown = hs.eventtap.event.types.keyDown
        local kc = hs.keycodes.map
        local K3, K4, K5, K6 = kc["3"], kc["4"], kc["5"], kc["6"]

        self._ssKeyTap = hs.eventtap.new({ keyDown }, function(e)
            local f = e:getFlags()
            if f and f.cmd and f.shift then
                local code = e:getKeyCode()
                if code == K3 or code == K4 then
                    self:_suspendFor(self.screenshotSuspendSecondsShort)
                elseif code == K5 or code == K6 then
                    self:_suspendFor(self.screenshotSuspendSecondsUI)
                end
            end
            return false
        end)
        self._ssKeyTap:start()

        -- 2) Watch for the Screenshot app (toolbar mode, ⌘⇧5)
        self._ssAppWatcher = hs.application.watcher.new(function(appName, event, app)
            if _isScreenshotApp(app) then
                if event == hs.application.watcher.activated or event == hs.application.watcher.launched then
                    self:_setSuspended(true)
                elseif event == hs.application.watcher.deactivated or event == hs.application.watcher.terminated then
                    -- give the system a moment to finish writing the file(s)
                    self:_suspendFor(0.5)
                end
            end
        end)
        self._ssAppWatcher:start()
    end
end

function obj:_stopWatchers()
    if self._geometryTimer then
        self._geometryTimer:stop()
        self._geometryTimer = nil
    end
    self:_syncGeometryWatchers({})
    self._lastGeometryUpdate = nil
    self._lastMouseAppId = nil
    self._activeWindows = {}
    self._activeHoles = {}
    self._renderState = {}
    self._screenGeometry = {}
    self._screensDirty = true
    self._mouseWindows = nil
    self._appWindowCache = {}
    self._windowObjects = {}
    self._windowSnapshot = nil
    if self._wf then
        self._wf:unsubscribeAll()
        self._wf = nil
    end
    if self._screenWatcher then
        self._screenWatcher:stop()
        self._screenWatcher = nil
    end
    if self._spaceWatcher then
        self._spaceWatcher:stop()
        self._spaceWatcher = nil
    end
    if self._mouseTap then
        self._mouseTap:stop()
        self._mouseTap = nil
    end
    if self._ssKeyTap then
        self._ssKeyTap:stop()
        self._ssKeyTap = nil
    end
    if self._ssAppWatcher then
        self._ssAppWatcher:stop()
        self._ssAppWatcher = nil
    end
    if self._mouseTimer then
        self._mouseTimer:stop()
        self._mouseTimer = nil
    end
    if self._redrawTimer then
        self._redrawTimer:stop()
        self._redrawTimer = nil
    end
    if self._suspendTimer then
        self._suspendTimer:stop()
        self._suspendTimer = nil
    end
    if self._fadeTimer then
        self._fadeTimer:stop()
        self._fadeTimer = nil
    end
    self._prevHoles = {}
    self._retiringHoles = {}
    self._lastMouseWinId = nil
    self._lastMouseWinFrame = nil
end

function obj:_showMenubar()
    if self._menubar then return end
    self._menubar = hs.menubar.new()
    if not self._menubar then return end
    self._menubar:setTitle("FM")
    self:_updateMenubarTooltip()
    self._menubar:setMenu(function()
        local items = {
            { title = "FocusMode is " .. (self._suspended and "PAUSED" or "ON"), disabled = true },
            {
                title = "Mouse Dimming " .. (self.mouseDim and "✓" or "✗"),
                fn = function()
                    self.mouseDim = not self.mouseDim
                    if not self._suspended then self:_scheduleRedraw() end
                end
            },
            {
                title = "Per-Window Focus " .. (self.perWindowFocus and "✓" or "✗"),
                fn = function()
                    self.perWindowFocus = not self.perWindowFocus
                    if not self._suspended then self:_scheduleRedraw() end
                end
            },
            { title = "Dim Opacity: " .. string.format("%.2f", self.dimAlpha),   disabled = true },
            {
                title = "Brighter (+)",
                fn = function()
                    self.dimAlpha = math.max(0.00, self.dimAlpha - 0.05)
                    if not self._suspended then self:_scheduleRedraw() end
                end
            },
            {
                title = "Dimmer (−)",
                fn = function()
                    self.dimAlpha = math.min(0.95, self.dimAlpha + 0.05)
                    if not self._suspended then self:_scheduleRedraw() end
                end
            },
            { title = "—", disabled = true },
            { title = "Stop FocusMode (⌃⌥⌘ O)", fn = function() self:stop() end },
        }
        return items
    end)
end

function obj:_updateMenubarTooltip()
    if not self._menubar then return end
    if self._suspended then
        self._menubar:setTooltip("FocusMode paused (screenshot)")
    else
        self._menubar:setTooltip("FocusMode active")
    end
end

function obj:_hideMenubar()
    if self._menubar then
        self._menubar:delete()
        self._menubar = nil
    end
end

-- Public API

--- FocusMode:start()
--- Starts the dimming overlays and watchers.
function obj:start()
    if self._running then return self end
    self._running = true

    -- Backward compatibility: honor old config key if users still set it
    if self.mouseUndim ~= nil then
        self.mouseDim = self.mouseUndim
    end

    self:_ensureOverlays()
    self:_startWatchers()
    self:_showMenubar()
    self:_redraw() -- immediate first paint
    self._log.i("FocusMode started")
    return self
end

--- FocusMode:stop()
--- Stops the dimming and removes overlays/watchers/menubar.
function obj:stop()
    if not self._running then return self end
    self._running = false
    self:_stopWatchers()
    self._prevHoles = {}
    self._retiringHoles = {}
    for uuid, cv in pairs(self._overlays) do
        cv:delete()
        self._overlays[uuid] = nil
    end
    self:_hideMenubar()
    self._log.i("FocusMode stopped")
    return self
end

--- FocusMode:toggle()
function obj:toggle()
    if self._running then return self:stop() else return self:start() end
end

-- Hotkeys
function obj:bindHotkeys(mapping)
    local def = {
        start = function() self:start() end,
        stop  = function() self:stop() end,
    }
    hs.spoons.bindHotkeysToSpec(def, mapping)
    return self
end

-- Auto-bind defaults if requested
if obj.autoBindDefaultHotkeys and obj.defaultHotkeys then
    obj:bindHotkeys(copy(obj.defaultHotkeys))
end

return obj
