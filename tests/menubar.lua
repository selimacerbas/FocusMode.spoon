-- Run from the repository root: lua tests/menubar.lua
local menus, icons, taps = {}, {}, {}
local pending
local types = { rightMouseDown = 1, rightMouseUp = 2, leftMouseDown = 3, keyDown = 4 }
local primary = { fullFrame = function() return { x = 0, y = 0, w = 1512, h = 982 } end }
local external = { fullFrame = function() return { x = -3440, y = -339, w = 3440, h = 1440 } end }
local fakeHS = {
    screen = { primaryScreen = function() return primary end, allScreens = function() return { primary, external } end },
    keycodes = { map = { escape = 53 } },
    eventtap = { event = { types = types }, new = function(events, callback)
        local tap = { callback = callback, events = events, start = function() end, stop = function(self) self.stopped = true end }
        taps[#taps + 1] = tap
        return tap
    end },
    timer = { doAfter = function(delay, callback)
        assert(delay == 0)
        pending = { callback = callback, stop = function(self) self.stopped = true end }
        return pending
    end },
    logger = { new = function() return { i = function() end } end },
    spoons = { bindHotkeysToSpec = function() end },
    canvas = { windowLevels = { popUpMenu = 101 }, new = function(frame)
        local canvas = { elements = {}, rect = frame }
        function canvas:insertElement(element) table.insert(self.elements, element) end
        function canvas:replaceElements(elements) self.elements = elements end
        function canvas:level(level) self.windowLevel = level end
        function canvas:clickActivating(flag) assert(not flag) end
        function canvas:mouseCallback(callback) self.callback = callback end
        function canvas:show() self.shown = true end
        function canvas:imageFromCanvas()
            local icon = { elements = self.elements }
            function icon:setSize(size) self.size = size; return self end
            table.insert(icons, icon)
            return icon
        end
        function canvas:delete() self.deleted = true end
        return canvas
    end },
    menubar = { new = function()
        local menu = {}
        function menu:setIcon(icon, template) self.icon = icon; assert(template) end
        function menu:setClickCallback(callback) self.click = callback end
        function menu:frame() return { x = 100, y = 0, w = 20, h = 24 } end
        function menu:delete() self.deleted = true end
        table.insert(menus, menu)
        return menu
    end },
}
local env = setmetatable({ hs = fakeHS }, { __index = _G })
local obj = assert(loadfile('init.lua', 't', env))()
local starts, stops, redraws = 0, 0, 0
function obj:_ensureOverlays() self._overlays.screen = { {}, delete = function() end } end
function obj:_startWatchers() starts = starts + 1 end
function obj:_stopWatchers() stops = stops + 1 end
function obj:_redraw() redraws = redraws + 1 end
function obj:_scheduleRedraw() redraws = redraws + 1 end
function obj:_applySuspendState() end
local function event(kind, x, y, key)
    return { getType = function() return kind end, location = function() return { x = x, y = y } end,
        getKeyCode = function() return key end }
end
obj:start()
local lamp, tap = menus[1], obj._menubarMouseTap
assert(lamp.icon == obj._lampIcons.unlit and #icons == 2)
lamp.click({})
assert(not obj._running and lamp.icon == obj._lampIcons.lit and not lamp.deleted)
assert(not tap.callback(event(types.rightMouseDown, 200, 10)))
assert(tap.callback(event(types.rightMouseDown, 110, 10)))
assert(tap.callback(event(types.rightMouseUp, 110, 10)))
assert(not obj._settingsPanel)
pending.callback()
local panel = obj._settingsPanel
assert(panel.shown and panel.rect.x == 100 and panel.rect.y == 28 and panel.windowLevel == 101)
local function click(action)
    panel.callback(panel, 'mouseDown', action)
    panel.callback(panel, 'mouseUp', action)
end
local function element(id)
    for _, e in ipairs(panel.elements) do if e.id == id then return e end end
end
click('power')
assert(obj._running and obj._settingsPanel == panel and not panel.deleted)
local beforeRedraws = redraws
click('plus_label'); click('plus'); click('plus')
assert(obj.dimAlpha == 0.60 and obj._overlays.screen[1].fillColor.alpha == 0.60)
assert(element('opacity').text == 'Dim opacity  60%' and math.abs(element('fill').frame.w - 220 * 0.60 / 0.95) < 0.001)
assert(obj._settingsPanel == panel and redraws == beforeRedraws, 'adjustments must stay open and avoid focus rebuilds')
for _ = 1, 30 do click('plus') end
assert(obj.dimAlpha == 0.95)
for _ = 1, 30 do click('minus') end
assert(obj.dimAlpha == 0 and not element('fill'))
local mouse = obj.mouseDim
click('mouse'); assert(obj.mouseDim ~= mouse and obj._settingsPanel == panel)
click('window'); assert(obj.perWindowFocus and obj._settingsPanel == panel)
obj:_setSuspended(true)
click('plus'); assert(obj.dimAlpha == 0.05 and element('heading').text == 'FocusMode · Paused')
click('power'); assert(not obj._running and not obj._suspended and obj._settingsPanel == panel)
local dismiss = obj._settingsDismissTap
assert(not dismiss.callback(event(types.leftMouseDown, panel.rect.x + 10, panel.rect.y + 10)))
assert(obj._settingsPanel == panel)
assert(not dismiss.callback(event(types.keyDown, 0, 0, 0)))
assert(dismiss.callback(event(types.keyDown, 0, 0, 53)))
assert(panel.deleted and dismiss.stopped and not obj._settingsPanel)
lamp.click({ ctrl = true })
panel = obj._settingsPanel
assert(not obj._running)
dismiss = obj._settingsDismissTap
assert(not dismiss.callback(event(types.leftMouseDown, 0, 500)))
assert(panel.deleted and dismiss.stopped)
-- Reproduce the external-display coordinate issue and keep the panel on-screen.
lamp._frame = function() return { x = -441, y = 1290, w = 36, h = 33 } end
assert(obj:_menubarFrame().y == -341)
assert(tap.callback(event(types.rightMouseDown, -425, -325)))
assert(tap.callback(event(types.rightMouseUp, -425, -325)))
pending.callback()
panel = obj._settingsPanel
assert(panel.rect.x == -441 and panel.rect.y == -304)
-- Right edge clamping on the primary display.
lamp._frame = function() return { x = 1490, y = 958, w = 20, h = 24 } end
obj:_showSettingsMenu()
assert(panel.deleted)
panel = obj._settingsPanel
assert(panel.rect.x + panel.rect.w <= 1512)
local lastDismiss = obj._settingsDismissTap
obj:_hideMenubar()
assert(panel.deleted and lastDismiss.stopped and tap.stopped and lamp.deleted)
print('persistent menubar controls tests passed')
