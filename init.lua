--- === FocusMode ===
--- A Hammerspoon Spoon that dims everything except your focused app
--- (and optionally the app under your mouse cursor).

local obj                         = {}
obj.__index                       = obj

obj.name                          = "FocusMode"
obj.version                       = "0.4.1"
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

--- If true, the app under the mouse pointer is also undimmed (even if it isn't focused). After a focus change the
--- pointer counts again once it has moved.
--- (Renamed from `mouseUndim` → `mouseDim`; old key is still honored.)
obj.mouseDim                      = true

--- Throttle for mouse move updates, in seconds (prevents excessive redraws).
obj.mouseUpdateThrottle           = 0.05

--- Debounce for focus/move/resize event bursts (helps tilers like PaperWM settle frames)
obj.eventSettleDelay              = 0.03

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
obj._trailingTimer                = nil -- one more redraw after a focus change
obj._menubar                      = nil -- hs.menubar indicator
obj._running                      = false

-- Suspend internals
obj._suspendCounts                = {}    -- reason -> holds not yet resumed; a reason with none has no entry
obj._suspended                    = false -- true while any count stands; written by _syncSuspended alone
obj._suspendTimer                 = nil   -- ends the timed hold

-- Screenshot-awareness internals
obj._ssKeyTap                     = nil -- keyDown tap for ⌘⇧3/4/5/6
obj._ssAppWatcher                 = nil -- watches Screenshot app activation/termination
obj._spaceWatcher                 = nil -- hs.spaces.watcher for space changes

-- Fade transition internals
obj._prevHoles                    = {}  -- screenUUID -> {winId -> hole} from last redraw
obj._retiringHoles                = {}  -- array of {uuid, winId, win, rect, alpha, createdAt, graceUntil}
obj._fadeTimer                    = nil -- 30fps timer for animating retiring holes

-- Mouse-window cache (avoids repeated hs.window.orderedWindows calls)
obj._lastMouseWinId               = nil
obj._lastMouseWinFrame            = nil

-- Where the pointer stood at the last focus change, nil once it has stood elsewhere since. While it is set the pointer
-- lights no window, so a focus change by keyboard leaves one app lit and not two. What counts is where the pointer
-- stands, not that an event moved it: a tiler may post a move and put the pointer back, and a drag posts none. Under a
-- hold nobody asks, so a pointer put back before the hold ends has not moved either. A start, a Space change and the
-- end of a hold are no focus change
obj._pointerRest                  = nil

-- What the spoon's own timed hold counts under (screenshots, _suspendFor): a table, so no caller's reason equals it
local TIMED_HOLD                  = {}

-- PaperWM tries a window that had no Space once more after its 0.2 s animation, so a new window can land twice
local TRAILING_REDRAW_DELAY       = 0.25

-- Utility: shallow copy
local function copy(t)
    local r = {}
    for k, v in pairs(t) do r[k] = v end
    return r
end

-- Utility: is window standard & visible (compat: avoid isOnScreen on older HS)
local function isValidWindow(w)
    if not w then return false end
    if not w:isStandard() then return false end
    if w:isMinimized() then return false end
    local app = w:application()
    if not app or app:isHidden() then return false end
    if not w:screen() then return false end
    local f = w:frame()
    return f and f.w > 0 and f.h > 0
end

-- A window's frame in its screen's canvas coordinates
local function holeRect(f, s)
    local sFrame = s:frame()
    return { x = f.x - sFrame.x, y = f.y - sFrame.y, w = f.w, h = f.h }
end

-- followWindow's reads, any of which may raise: a closed window may answer with an empty frame or not at all, and a
-- screen may go between two of them
local function readWindow(hole)
    local f = hole.win:frame()
    if not f or f.w <= 0 or f.h <= 0 then return false end
    local s = hs.screen.find(f) -- as hs.window:screen() does, without its second read of the frame
    if not s then return false end
    local uuid, was, now = s:getUUID(), hole.rect, holeRect(f, s)
    local moved = uuid ~= hole.uuid or now.x ~= was.x or now.y ~= was.y or now.w ~= was.w or now.h ~= was.h
    hole.uuid, hole.rect = uuid, now
    return moved
end

-- Move a retiring hole to where its window is now and tell whether it moved; a window that is gone leaves the hole
-- where it last stood. A raise is told once a hole, since a fade asks thirty times a second
local function followWindow(hole)
    local ok, moved = pcall(readWindow, hole)
    if ok then return moved end
    if not hole.told then
        hole.told = true
        obj._log.w("a departing window cannot be followed: " .. tostring(moved))
    end
    return false
end

local function pointerPlace()
    return (type(hs.mouse.absolutePosition) == "function" and hs.mouse.absolutePosition())
        or hs.mouse.getAbsolutePosition()
end

-- Get window under mouse (topmost visible window containing point)
local function windowUnderMouse()
    local pt = pointerPlace()

    -- Prefer strict z-order; filter for on-screen/visible via isValidWindow
    local wins = hs.window.orderedWindows()
    for _, w in ipairs(wins) do
        if isValidWindow(w) then
            local f = w:frame()
            -- Robust point-in-rect check without relying on geometry helpers
            if pt.x >= f.x and pt.x <= f.x + f.w and pt.y >= f.y and pt.y <= f.y + f.h then
                return w
            end
        end
    end
    return nil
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

-- Derive _suspended from the counts and act on a change
function obj:_syncSuspended()
    local held = next(self._suspendCounts) ~= nil
    if self._suspended == held then return end
    self._suspended = held
    if held then
        -- Entering suspend: stop any ongoing fades
        self._retiringHoles = {}
        self._prevHoles = {}
        if self._fadeTimer then self._fadeTimer:stop(); self._fadeTimer = nil end
        self:_applySuspendState()
    end
    self:_updateMenubarTooltip()
    if not held and self._running then
        -- Windows moved under the hold, so the dim comes back through a redraw, which shows it once its holes are cut.
        -- The debounced one stands behind it, for a window that lands just past the resume (Hammerspoon tells a move
        -- 0.5 s late) and for a raise in the first, which would leave the dim hidden
        self:_scheduleRedraw()
        self:_redraw()
    end
end

function obj:_stopSuspendTimer()
    if self._suspendTimer then
        self._suspendTimer:stop(); self._suspendTimer = nil
    end
end

-- The timed hold is one count however often it is asked for, so one end takes it whole. The Screenshot app's activation
-- takes it without a timer: the deactivation's _suspendFor or a key's running timer ends it then
function obj:_holdTimed()
    if not self._suspendCounts[TIMED_HOLD] then self:suspend(TIMED_HOLD) end
end

function obj:_suspendFor(seconds)
    self:_holdTimed()
    self:_stopSuspendTimer()
    self._suspendTimer = hs.timer.doAfter(seconds or self.screenshotSuspendSecondsShort, function()
        self._suspendTimer = nil
        self:resume(TIMED_HOLD)
    end)
end

-- A hold left by a caller that never resumed must not outlive a stop
function obj:_dropSuspends()
    self:_stopSuspendTimer()
    self._suspendCounts = {}
    self:_syncSuspended()
end

-- --------------------------------------------------------

-- Rebuild overlays for all screens if needed; a new one stays hidden until _redraw has cut its holes
function obj:_ensureOverlays()
    local screens = hs.screen.allScreens()
    local known = {}

    for _, s in ipairs(screens) do
        local uuid = s:getUUID()
        known[uuid] = true
        if not self._overlays[uuid] then
            local frame = s:frame() -- workspace frame (not fullFrame) so menubar/dock stay undimmed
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

            self._overlays[uuid] = cv
        else
            -- Keep the canvas positioned to the current screen frame (if resolution changed)
            self._overlays[uuid]:frame(s:frame())
        end
    end

    -- Remove overlays for disconnected screens
    for uuid, cv in pairs(self._overlays) do
        if not known[uuid] then
            cv:delete()
            self._overlays[uuid] = nil
        end
    end
end

-- Compute per-screen hole rectangles for windows to undim
-- Returns: screenUUID -> array of {rect={x,y,w,h}, winId=number, win=hs.window}
function obj:_computeHolesPerScreen()
    local holes = {} -- screenUUID -> array of {rect, winId, win}
    local frontApp = hs.application.frontmostApplication()
    local seen = {} -- winId -> true, prevents duplicate holes

    -- Validates the window itself, so no caller does, and asks nothing again of a window that has its hole: each test
    -- is a handful of Accessibility calls
    local function addHoleForWindow(w)
        local wid = w:id()
        if not wid or seen[wid] then return end
        if not isValidWindow(w) then return end
        seen[wid] = true
        local s = w:screen()
        if not s then return end
        local uuid = s:getUUID()
        holes[uuid] = holes[uuid] or {}
        table.insert(holes[uuid], { rect = holeRect(w:frame(), s), winId = wid, win = w })
    end

    -- If suspended (e.g., screenshot in progress), leave everything to macOS
    if self._suspended then
        return holes -- no holes -> overlay hidden anyway
    end

    -- 1) Undim focused window(s)
    if self.perWindowFocus then
        local fw = hs.window.focusedWindow()
        if fw then addHoleForWindow(fw) end
    else
        if frontApp then
            for _, w in ipairs(frontApp:allWindows()) do
                addHoleForWindow(w)
            end
        end
    end

    -- 2) Mouse-aware: undim window/app under the cursor
    if self.mouseDim then
        local mw = self:_pointerHasMoved() and windowUnderMouse()
        if mw then
            -- Cache the mouse window frame to avoid hs.window.orderedWindows on next move
            self._lastMouseWinId = mw:id()
            self._lastMouseWinFrame = mw:frame()

            if self.perWindowFocus then
                addHoleForWindow(mw)
            else
                local app = mw:application()
                if app then
                    for _, w in ipairs(app:allWindows()) do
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

    return holes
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

-- One redraw after the last focus change, for a window that lands a second time once the debounced redraw ran
function obj:_scheduleTrailingRedraw()
    if self._trailingTimer then self._trailingTimer:stop() end
    self._trailingTimer = hs.timer.doAfter(TRAILING_REDRAW_DELAY, function()
        self._trailingTimer = nil
        if self._suspended then return end
        self:_redraw()
    end)
end

-- Update canvas holes according to current focus & mouse state
function obj:_redraw()
    if not self._running then return end
    self:_ensureOverlays()

    local holesPerScreen = self:_computeHolesPerScreen()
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
            for winId, hole in pairs(prevMap) do
                if not activeIds[winId] then
                    local alreadyRetiring = false
                    for _, rh in ipairs(self._retiringHoles) do
                        if rh.winId == winId then alreadyRetiring = true; break end
                    end
                    if not alreadyRetiring then
                        table.insert(self._retiringHoles, {
                            uuid       = uuid,
                            winId      = winId,
                            win        = hole.win,
                            rect       = hole.rect,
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

        -- A tiler may move these windows while their holes fade: keep each hole on its window
        for _, rh in ipairs(self._retiringHoles) do followWindow(rh) end

        -- Save current holes for next diff
        self._prevHoles = {}
        for uuid, holeList in pairs(holesPerScreen) do
            self._prevHoles[uuid] = {}
            for _, h in ipairs(holeList) do
                self._prevHoles[uuid][h.winId] = h
            end
        end

        -- Start fade timer if needed, also in the place of one that died
        if #self._retiringHoles > 0 and not (self._fadeTimer and self._fadeTimer:running()) then
            local told = false
            self._fadeTimer = hs.timer.doEvery(1 / 30, function()
                -- Hammerspoon stops a timer whose callback raises, which would leave the fading holes up. The redraw
                -- paints what the tick could not, after the last tick too
                local ok, err = pcall(self._tickFade, self)
                if ok then return end
                if not told then
                    told = true
                    self._log.w("a fade step failed: " .. tostring(err))
                end
                self:_scheduleRedraw()
            end)
        end
    else
        self._prevHoles = {}
        self._retiringHoles = {}
    end

    self:_drawHoles(holesPerScreen)
    self:_applySuspendState()
end

-- Draw these holes and the retiring ones onto each canvas; asks nothing of any window
function obj:_drawHoles(holesPerScreen)
    for uuid, cv in pairs(self._overlays) do
        local s = hs.screen.find(uuid)
        if s then
            local sFrame = s:frame()
            cv[1].frame = { x = 0, y = 0, w = sFrame.w, h = sFrame.h }
            cv[1].fillColor = { red = 0, green = 0, blue = 0, alpha = self.dimAlpha }
        end

        -- Collect active holes (alpha=1) + retiring holes (fading alpha) for this screen
        local allHoles = {}
        for _, h in pairs(holesPerScreen[uuid] or {}) do
            table.insert(allHoles, { rect = h.rect, alpha = 1.0 })
        end
        for _, rh in ipairs(self._retiringHoles) do
            if rh.uuid == uuid then
                table.insert(allHoles, { rect = rh.rect, alpha = rh.alpha })
            end
        end

        local numHoles = #allHoles
        local existingHoles = #cv - 1

        -- Update existing hole elements in-place
        for i = 1, math.min(numHoles, existingHoles) do
            cv[i + 1].frame = allHoles[i].rect
            cv[i + 1].fillColor = { red = 1, green = 1, blue = 1, alpha = allHoles[i].alpha }
            cv[i + 1].roundedRectRadii = {
                xRadius = self.windowCornerRadius,
                yRadius = self.windowCornerRadius,
            }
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
    end
end

-- Fade timer callback: animate retiring holes alpha, keep each on its window and clean up finished ones.
-- It draws the other holes as the last redraw found them: a full redraw asks every visible app for its windows, too
-- much to do thirty times a second. Whatever moves them schedules one of its own, but Hammerspoon tells a move about
-- half a second late: a focused or hovered window that moves during a fade keeps its hole at the old place until the
-- trailing redraw or that late event
function obj:_tickFade()
    if #self._retiringHoles == 0 then
        if self._fadeTimer then self._fadeTimer:stop(); self._fadeTimer = nil end
        return
    end

    local now = hs.timer.secondsSinceEpoch()
    local changed = false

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
                changed = true
            end
        end
        if h.alpha <= 0 then
            table.remove(self._retiringHoles, i)
            changed = true
        elseif followWindow(h) then -- in the grace period too, where no alpha changes
            changed = true
        end
    end

    if changed then
        self:_drawHoles(self._prevHoles)
    end

    if #self._retiringHoles == 0 and self._fadeTimer then
        self._fadeTimer:stop()
        self._fadeTimer = nil
    end
end

-- Has the pointer stood elsewhere than where it stood at the last focus change? Once it has, that place is forgotten,
-- so a pointer that comes back to it still counts. Less than a point is no move: a program that puts the pointer back
-- may lose the fraction of its place
function obj:_pointerHasMoved()
    local rest = self._pointerRest
    if not rest then return true end
    local pt = pointerPlace()
    if math.abs(pt.x - rest.x) < 1 and math.abs(pt.y - rest.y) < 1 then return false end
    self._pointerRest = nil
    return true
end

-- Mouse move handling (throttled); schedule redraw to follow cursor without clicks
function obj:_handleMouseMoved()
    if not self.mouseDim then return end
    if self._suspended then return end -- no-op while screenshots

    -- The first move after a focus change redraws wherever it ends: a frame cached before says nothing of what is lit
    if self._pointerRest then
        if self:_pointerHasMoved() then self:_scheduleRedraw() end
        return
    end

    -- Fast path: if mouse is still within the cached window frame, skip redraw
    if self._lastMouseWinFrame then
        local pt = pointerPlace()
        local f = self._lastMouseWinFrame
        if pt.x >= f.x and pt.x <= f.x + f.w and pt.y >= f.y and pt.y <= f.y + f.h then
            return
        end
    end

    self:_scheduleRedraw()
end

function obj:_startWatchers()
    if self._wf then return end

    -- An event source alone, so not limited to the current Space: a filter that is makes Hammerspoon walk all windows
    -- of an app each time one of them appears
    self._wf = hs.window.filter.new(nil)

    local wf = hs.window.filter
    local function safeSubscribe(ev, cb)
        if not ev then return end
        local ok, err = pcall(function() self._wf:subscribe(ev, cb) end)
        if not ok then self._log.w("window.filter event not supported: " .. tostring(ev) .. " -> " .. tostring(err)) end
    end

    local function onEvent()
        if self._suspended then return end
        self._lastMouseWinFrame = nil -- invalidate mouse cache on window changes
        self:_scheduleRedraw()
    end

    local function onFocusChange()
        -- Under a hold too: its end must not light the window the pointer was left on
        self._pointerRest = pointerPlace()
        onEvent()
        self:_scheduleTrailingRedraw()
    end

    -- Subscribe (omit wf.windowsChanged — it's noisy and redundant here)
    safeSubscribe(wf.windowFocused, onFocusChange)
    -- A focus change too: of an app activated before it unhides, the filter tells the focus lost and not the one gained
    safeSubscribe(wf.windowUnfocused, onFocusChange)
    safeSubscribe(wf.windowMoved, onEvent)
    safeSubscribe(wf.windowMinimized, onEvent)
    safeSubscribe(wf.windowUnminimized, onEvent)
    safeSubscribe(wf.windowDestroyed, onEvent)
    safeSubscribe(wf.windowCreated, onEvent)
    -- A hidden app has no hole, so its windows' coming and going redraws. The default filter allows visible windows
    -- alone and drops windowUnhidden and windowUnminimized, told while the window still counts as not visible:
    -- windowVisible, told right after them, is the one that arrives
    safeSubscribe(wf.windowHidden, onEvent)
    safeSubscribe(wf.windowUnhidden, onEvent)
    safeSubscribe(wf.windowVisible, onEvent)

    -- Screen watcher (resolution/display changes)
    self._screenWatcher = hs.screen.watcher.new(function()
        if self._suspended then return end
        self:_scheduleRedraw()
    end)
    self._screenWatcher:start()

    -- Space change watcher: immediate redraw when switching Spaces
    -- Clear fade state to avoid ghost holes from previous space
    self._spaceWatcher = hs.spaces.watcher.new(function()
        if self._suspended then return end
        self._retiringHoles = {}
        self._prevHoles = {}
        if self._fadeTimer then self._fadeTimer:stop(); self._fadeTimer = nil end
        self:_redraw()
    end)
    self._spaceWatcher:start()

    -- Mouse tracking (throttled)
    self._mouseTap = hs.eventtap.new({ hs.eventtap.event.types.mouseMoved }, function(_, _)
        if not self._mouseTimer then
            self._mouseTimer = hs.timer.doAfter(self.mouseUpdateThrottle, function()
                self._mouseTimer = nil
                self:_handleMouseMoved()
            end)
        end
        return false -- pass through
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
                    self:_holdTimed()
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
    if self._trailingTimer then
        self._trailingTimer:stop()
        self._trailingTimer = nil
    end
    if self._fadeTimer then
        self._fadeTimer:stop()
        self._fadeTimer = nil
    end
    self._prevHoles = {}
    self._retiringHoles = {}
    self._lastMouseWinId = nil
    self._lastMouseWinFrame = nil
    self._pointerRest = nil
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
        self._menubar:setTooltip("FocusMode paused")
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
    self:_scheduleRedraw() -- ahead of the first paint, whose raise would otherwise leave the dim hidden for good
    self:_redraw()         -- immediate first paint
    self._log.i("FocusMode started")
    return self
end

--- FocusMode:stop()
--- Stops the dimming and removes overlays/watchers/menubar. Drops every suspend count, also when already stopped.
function obj:stop()
    if not self._running then
        self:_dropSuspends()
        return self
    end
    self._running = false
    self:_stopWatchers()
    self._prevHoles = {}
    self._retiringHoles = {}
    for uuid, cv in pairs(self._overlays) do
        cv:delete()
        self._overlays[uuid] = nil
    end
    self:_hideMenubar()
    self:_dropSuspends()
    self._log.i("FocusMode stopped")
    return self
end

--- FocusMode:toggle()
function obj:toggle()
    if self._running then return self:stop() else return self:start() end
end

-- The reason a call counts under; the error points at the caller of suspend or resume
local function suspendKey(reason)
    if reason == nil then return "default" end
    -- rawequal, since ~= would hand the key to a caller's table that brings its own __eq
    if not rawequal(reason, TIMED_HOLD) and type(reason) ~= "string" then
        error("FocusMode: the reason must be a string, got " .. type(reason), 3)
    end
    return reason
end

--- FocusMode:suspend([reason])
--- Hides the dim until the matching :resume(). Holds are counted by reason: each call adds one to its reason's count,
--- and the dim stays hidden while any count stands.
---
--- Parameters:
---  * reason - a string naming who holds the dim, such as "move"; without one the call counts under "default"
---
--- Returns:
---  * The FocusMode object
---
--- Notes:
---  * A hold taken while FocusMode is stopped counts: a :start() under it comes up with the dim hidden
---  * :stop() drops every count
function obj:suspend(reason)
    local key = suspendKey(reason)
    self._suspendCounts[key] = (self._suspendCounts[key] or 0) + 1
    self:_syncSuspended()
    return self
end

--- FocusMode:resume([reason])
--- Takes one from the reason's count; the dim comes back when no count of any reason is left.
---
--- Parameters:
---  * reason - the string given to :suspend(); without one the call acts on "default"
---
--- Returns:
---  * The FocusMode object
---
--- Notes:
---  * A resume of a reason with no count does nothing, so a count never goes under zero
function obj:resume(reason)
    local key = suspendKey(reason)
    local left = (self._suspendCounts[key] or 0) - 1
    self._suspendCounts[key] = left > 0 and left or nil
    self:_syncSuspended()
    return self
end

--- FocusMode:refresh()
--- Redraws at once, for code that has just moved windows: Hammerspoon tells a move about half a second late.
---
--- Parameters:
---  * None
---
--- Returns:
---  * The FocusMode object
---
--- Notes:
---  * Does nothing while FocusMode is stopped or a hold stands; the end of the last hold redraws by itself
---  * Each call may look at every visible window, so call it once, after the last move
function obj:refresh()
    if self._running and not self._suspended then self:_redraw() end
    return self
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
