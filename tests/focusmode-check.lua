-- The check of FocusMode: init.lua, loaded under a stand-in hs whose clock, windows, apps, screens and pointer this file
-- moves by hand. It needs no Hammerspoon and starts none. From the root of the repository, either of:
--   nvim --headless --clean -l tests/focusmode-check.lua
--   lua tests/focusmode-check.lua        (Lua 5.4, as in Hammerspoon)
-- Each case prints "ok <name>" or "RED <name>: <why>", and the run exits 1 where any reds. Where it finds no spoon
-- it runs no case, says so and exits 2. Two variables may point it elsewhere:
--   FM_SPOON   the init.lua to hold; without it, the one of this repository
--   FM_FILTER  Hammerspoon's window_filter.lua, read for its event names (as text, never run); without it, the one of the
--              installed app, and on a machine without the app the list below
-- What the spoon may not reach: of hs, a name the stand-in does not fake, such as hs.execute, hs.pasteboard or hs.http; of
-- Lua's own library, the calls of OFF_LIMITS below. Each raises while a case runs, the loading of the spoon among it, and
-- reds the case even where the spoon catches the raise. Not held so: the rest of Lua's library; hs.window.filter, the canvas
-- behaviours and the key codes, which answer nil for a name they lack; and the methods of what hs hands out, such as a
-- window, a canvas or a timer.
local SELF = debug.getinfo(1, "S").source:gsub("^@", "")
local HERE = debug.getinfo(1, "S").short_src .. ":" -- how an error raised at a line of this file begins
local SPOON = os.getenv("FM_SPOON") or ((SELF:match("^(.*[/\\])tests[/\\][^/\\]*$") or "") .. "init.lua")
do
  local f = io.open(SPOON, "rb")
  if not f then
    io.stderr:write("focusmode-check: " .. (os.getenv("FM_SPOON") and "FM_SPOON names a file that cannot be read: " .. SPOON
      or "no spoon at " .. SPOON .. ". Run tests/focusmode-check.lua from the root of the repository.") .. "\n")
    os.exit(2)
  end
  f:close()
end

local function slurp(path)
  local f = assert(io.open(path, "rb"))
  local text = f:read("*a")
  f:close()
  return text
end

-- The names hs.window.filter knows as events. They come from the app's own "local events={...}" block where there is one
-- to read, so that a newer Hammerspoon is held against its own list; the copy here is that of Hammerspoon 1.1.1.
local EVENTS, EVENTS_FROM = {}, nil
do
  local named = os.getenv("FM_FILTER")
  local path = named or "/Applications/Hammerspoon.app/Contents/Resources/extensions/hs/window_filter.lua"
  local f = io.open(path, "rb")
  if f then
    f:close()
    local block = assert(slurp(path):match("\nlocal events=(%b{})"), "no events block in " .. path)
    local n = 0
    for name in block:gmatch("(%w+)=true") do EVENTS[name] = name; n = n + 1 end
    assert(n >= 20 and EVENTS.windowFocused and EVENTS.windowMoved, "the events block was misread")
    EVENTS_FROM = "read from " .. path
  elseif named then
    error("FM_FILTER names a file that cannot be read: " .. named)
  else
    for name in ([[windowCreated windowDestroyed windowMoved windowMinimized windowUnminimized windowHidden windowUnhidden
      windowVisible windowNotVisible windowInCurrentSpace windowNotInCurrentSpace windowOnScreen windowNotOnScreen
      windowFullscreened windowUnfullscreened windowFocused windowUnfocused windowTitleChanged windowAllowed
      windowRejected hasWindow hasNoWindows windowsChanged]]):gmatch("%w+") do EVENTS[name] = name end
    EVENTS_FROM = "this file's list (Hammerspoon 1.1.1), no installed app found"
  end
end

-- The calls of Lua's own that run a program, touch a file or load a module. This file's own are over before the first case.
local OFF_LIMITS = { _G = { "require" }, os = { "execute", "remove", "rename" },
  io = { "popen", "open", "lines", "input", "output", "tmpfile" } }

-- What the running case reached and may not, each name once: a raise alone would be lost where the spoon catches it.
local reached = {}
local function refuse(name, why)
  if not reached[name] then reached[name] = true; reached[#reached + 1] = name end
  error(why, 3)
end

-- Runs fn with those calls refused and puts them back; returns as pcall does. What fn reached is in reached.
local function held(fn)
  local was = {}
  reached = {}
  for lib, names in pairs(OFF_LIMITS) do
    for _, name in ipairs(names) do
      was[#was + 1] = { _G[lib], name, _G[lib][name] }
      local full = (lib == "_G" and "" or lib .. ".") .. name
      _G[lib][name] = function() refuse(full, "the spoon may not call " .. full) end
    end
  end
  local ok, why = pcall(fn)
  for _, w in ipairs(was) do w[1][w[2]] = w[3] end
  return ok, why
end

local function strict(label, t)
  return setmetatable(t, { __index = function(_, k)
    local full = label .. "." .. tostring(k)
    refuse(full, "the stand-in fakes no " .. full)
  end })
end

-- ---- the world of one case ----
local W

local function timer(after, every, fn)
  local t = { at = W.now + after, every = every, fn = fn, live = true, after = after }
  function t:stop() self.live = false; return self end
  function t:running() return self.live end
  table.insert(W.timers, t)
  return t
end

local function pending(after)
  local n = 0
  for _, t in ipairs(W.timers) do
    if t.live and (after == nil or math.abs(t.after - after) < 1e-9) then n = n + 1 end
  end
  return n
end

-- Moves the clock, firing each due timer at its own time, in order. A raise stops the timer it came from for good, a
-- repeating one too, as in Hammerspoon; the clock stands at the raise, and the next call goes on from there.
local function advance(seconds)
  local goal = W.now + seconds
  while true do
    local due
    for _, t in ipairs(W.timers) do
      if t.live and t.at <= goal + 1e-9 and (not due or t.at < due.at) then due = t end
    end
    if not due then break end
    W.now = math.max(W.now, due.at)
    if due.every then due.at = due.at + due.every else due.live = false end
    local ok, why = pcall(due.fn)
    if not ok then due.live = false; error(why, 0) end
  end
  W.now = goal
  for i = #W.timers, 1, -1 do if not W.timers[i].live then table.remove(W.timers, i) end end
end

local function rect(x, y, w, h) return { x = x, y = y, w = w, h = h } end

local function read(name)
  W.reads = W.reads + 1
  W.by[name] = (W.by[name] or 0) + 1
end

local function new_screen(uuid, f)
  local s = { uuid = uuid, f = f }
  function s:getUUID() return self.uuid end
  function s:frame() return rect(self.f.x, self.f.y, self.f.w, self.f.h) end
  table.insert(W.screens, s)
  return s
end

-- As hs.screen.find answers: a UUID's screen, or the screen a rect overlaps most.
local function find_screen(hint)
  if type(hint) == "string" then
    for _, s in ipairs(W.screens) do if s.uuid == hint then return s end end
    return nil
  end
  local best, most = nil, 0
  for _, s in ipairs(W.screens) do
    local w = math.min(hint.x + hint.w, s.f.x + s.f.w) - math.max(hint.x, s.f.x)
    local h = math.min(hint.y + hint.h, s.f.y + s.f.h) - math.max(hint.y, s.f.y)
    local area = (w > 0 and h > 0) and w * h or 0
    if area > most then best, most = s, area end
  end
  return best or W.screens[1]
end

local function new_app(name, bundle)
  local a = { n = name, b = bundle or ("test." .. name), wins = {}, hiddenState = false }
  function a:name() return self.n end
  function a:bundleID() return self.b end
  function a:isHidden() read("app:isHidden"); return self.hiddenState end
  function a:allWindows()
    read("app:allWindows")
    local r = {}
    for _, w in ipairs(self.wins) do if not w.gone then r[#r + 1] = w end end
    return r
  end
  return a
end

local function new_win(app, id, f)
  local w = { app = app, n = id, f = f, min = false }
  function w:id() read("id"); return self.n end
  function w:isStandard() read("isStandard"); return not self.gone and not self.odd end
  function w:isMinimized() read("isMinimized"); return self.min end
  function w:application() read("application"); return not self.gone and self.app or nil end
  function w:frame()
    read("frame")
    if self.gone == "raises" then error("the window is gone") end
    if self.gone then return rect(0, 0, 0, 0) end
    return rect(self.f.x, self.f.y, self.f.w, self.f.h)
  end
  function w:screen() read("screen"); if self.nowhere then return nil end; return find_screen(self:frame()) end
  -- As the app's window.lua:255-260.
  function w:isVisible()
    read("isVisible")
    local a = self:application()
    if not a then return false end
    return not a:isHidden() and not self:isMinimized()
  end
  table.insert(app.wins, w)
  table.insert(W.order, w)
  return w
end

-- Is this element the dim: a black rectangle over the whole canvas, at the spoon's opacity, painted and not cut?
local function is_dim(e, whole)
  local c, f = e.fillColor, e.frame or rect(0, 0, whole.w, whole.h)
  return e.type == "rectangle" and e.action == "fill" and (e.compositeRule or "sourceOver") == "sourceOver"
    and c.red == 0 and c.green == 0 and c.blue == 0 and c.alpha == W.fm.dimAlpha
    and f.x == 0 and f.y == 0 and f.w == whole.w and f.h == whole.h
end

-- The holes of a canvas, as "x,y,w,h", sorted. A hole takes the dim away by its compositing rule, destinationOut, as far as
-- its alpha goes: "~" stands after one that is fading (between 0 and 1) and "~0" after one that takes nothing away. Whatever
-- else is drawn reads as what it is, so that it equals no holes a case asks for.
local function cut(cv)
  local r = {}
  for k = 2, #cv do
    local e = cv[k]
    local f, alpha = e.frame, e.fillColor.alpha
    local is_hole = e.type == "rectangle" and e.action == "fill" and e.compositeRule == "destinationOut"
    r[#r + 1] = (is_hole and "" or "painted:") .. string.format("%d,%d,%d,%d", f.x, f.y, f.w, f.h)
      .. (alpha >= 1 and "" or alpha > 0 and "~" or "~0")
  end
  table.sort(r)
  return (cv[1] and is_dim(cv[1], cv._frame) and "" or "no dim; ") .. table.concat(r, " ")
end

-- The one alpha of a canvas's fading holes.
local function fading(cv)
  local alpha
  for k = 2, #cv do
    local a = cv[k].fillColor.alpha
    if a < 1 then
      if alpha and alpha ~= a then error("the holes fade apart, at " .. alpha .. " and " .. a, 0) end
      alpha = a
    end
  end
  return alpha or error("no hole fades", 0)
end

local canvas_methods = {}
function canvas_methods:level(v) self._level = v; return self end
function canvas_methods:behavior(v) self._behavior = v; return self end
function canvas_methods:clickActivating(v) self._click = v; return self end
function canvas_methods:frame(f) self._frame = f; return self end
-- A canvas keeps the holes it had at the moment it came up, so a picture put right a line later still reads wrong.
function canvas_methods:show()
  if not self._shown then self._came_up = cut(self) end
  self._shown = true
  return self
end
function canvas_methods:hide() self._shown = false; return self end
function canvas_methods:delete() self._deleted = true; self._shown = false end
function canvas_methods:insertElement(e) table.insert(self, e); return self end
function canvas_methods:removeElement(i) table.remove(self, i); return self end

local function watcher(list)
  return function(fn)
    local w = { fn = fn, on = false }
    function w:start() self.on = true; return self end
    function w:stop() self.on = false; return self end
    table.insert(list, w)
    return w
  end
end

local function build_hs(opts)
  local filter = { new = function(arg)
    local f = { arg = arg, subs = {}, names = {} }
    function f:setCurrentSpace(v) table.insert(W.currentSpace, tostring(v)); return self end
    function f:subscribe(ev, fn)
      assert(EVENTS[ev], "invalid event: " .. tostring(ev))
      assert(type(fn) == "function", "fn must be a function")
      self.subs[ev] = self.subs[ev] or {}
      table.insert(self.subs[ev], fn)
      table.insert(self.names, ev)
      return self
    end
    function f:unsubscribeAll() self.subs = {}; return self end
    table.insert(W.filters, f)
    return f
  end }
  for k in pairs(EVENTS) do filter[k] = k end
  setmetatable(filter, { __index = function(_, k)
    table.insert(W.unknown, tostring(k))
    if opts.strict_filter then error("the app's window filter has no event or name " .. tostring(k), 2) end
    return nil
  end })
  local quiet = function() end
  return strict("hs", {
    logger = strict("hs.logger", { new = function()
      return { i = quiet, d = quiet, w = function(m) table.insert(W.warned, tostring(m)) end, e = quiet }
    end }),
    canvas = strict("hs.canvas", {
      windowLevels = strict("hs.canvas.windowLevels", { overlay = "level:overlay", floating = "level:floating" }),
      windowBehaviors = { canJoinAllSpaces = "joins", ignoresMouseEvents = nil },
      new = function(f)
        local cv = setmetatable({ _frame = f, _shown = false }, { __index = canvas_methods })
        table.insert(W.canvases, cv)
        return cv
      end,
    }),
    window = strict("hs.window", {
      filter = filter,
      focusedWindow = function() read("focusedWindow"); return W.focused end,
      -- As the app's window.lua:194-199 over visibleWindows: no window of a hidden app, no minimized one.
      orderedWindows = function()
        read("orderedWindows")
        local r = {}
        for _, w in ipairs(W.order) do
          if not w.gone and not w.app.hiddenState and not w.min then r[#r + 1] = w end
        end
        return r
      end,
    }),
    application = strict("hs.application", {
      frontmostApplication = function() read("frontmostApplication"); return W.front end,
      watcher = strict("hs.application.watcher", { new = watcher(W.appWatchers), launching = 0, launched = 1,
        terminated = 2, hidden = 3, unhidden = 4, activated = 5, deactivated = 6 }),
    }),
    screen = strict("hs.screen", {
      allScreens = function() W.paints = W.paints + 1; return W.screens end,
      find = find_screen,
      watcher = strict("hs.screen.watcher", { new = watcher(W.screenWatchers) }),
    }),
    spaces = strict("hs.spaces", { watcher = strict("hs.spaces.watcher", { new = watcher(W.spaceWatchers) }) }),
    timer = strict("hs.timer", {
      doAfter = function(s, fn) return timer(s, nil, fn) end,
      doEvery = function(s, fn) return timer(s, s, fn) end,
      secondsSinceEpoch = function() return W.now end,
    }),
    mouse = strict("hs.mouse", { absolutePosition = function()
      W.places = W.places + 1
      return { x = W.mouse.x, y = W.mouse.y }
    end }),
    eventtap = strict("hs.eventtap", {
      event = strict("hs.eventtap.event", {
        types = strict("hs.eventtap.event.types", { mouseMoved = "mouseMoved", keyDown = "keyDown" }) }),
      new = function(types, fn)
        local t = { types = types, fn = fn, on = false }
        function t:start() self.on = true; return self end
        function t:stop() self.on = false; return self end
        table.insert(W.taps, t)
        return t
      end,
    }),
    keycodes = strict("hs.keycodes", { map = { ["3"] = 20, ["4"] = 21, ["5"] = 23, ["6"] = 22, a = 0 } }),
    menubar = strict("hs.menubar", { new = function()
      local m = {}
      function m:setTitle(t) self.title = t end
      function m:setTooltip(t) self.tip = t end
      function m:setMenu(fn) self.menu = fn end
      function m:delete() self.deleted = true end
      W.menubar = m
      return m
    end }),
    spoons = strict("hs.spoons", { bindHotkeysToSpec = function(def, map) table.insert(W.bound, { def = def, map = map }) end }),
  })
end

-- A fresh world: one screen, app A (windows 1 and 2) in front, app B (window 3), the mouse over nothing. The spoon runs
-- and has nothing pending, or is stopped where a case asks for that.
local function world(opts)
  opts = opts or {}
  W = { now = 1000, timers = {}, screens = {}, order = {}, canvases = {}, filters = {}, currentSpace = {}, unknown = {},
    warned = {}, appWatchers = {}, screenWatchers = {}, spaceWatchers = {}, taps = {}, bound = {}, reads = 0, by = {},
    paints = 0, places = 0, mouse = { x = -5000, y = -5000 } }
  new_screen("S1", rect(0, 25, 1400, 875))
  W.a, W.b = new_app("A"), new_app("B")
  W.w1 = new_win(W.a, 1, rect(10, 35, 600, 800))
  W.w2 = new_win(W.a, 2, rect(620, 35, 300, 800))
  W.w3 = new_win(W.b, 3, rect(930, 35, 400, 800))
  W.front, W.focused = W.a, W.w1
  _G.hs = build_hs(opts)
  local FM = assert(loadfile(SPOON))()
  W.fm = FM
  for k, v in pairs(opts.set or {}) do FM[k] = v end
  -- A start leaves a debounced redraw behind its first paint. It runs here: left pending it would paint what a case tells
  -- next, whether the spoon listens to that or not.
  if not opts.stopped then FM:start(); advance(0.1) end
  return FM
end

local function emit(ev)
  local f = W.filters[#W.filters]
  for _, fn in ipairs(f.subs[ev] or {}) do fn(nil, "app", ev) end
end

local function focus(app, win)
  W.front, W.focused = app, win
  emit("windowUnfocused")
  emit("windowFocused")
end

-- Does this tap listen to that type of event?
local function hears(tap, kind)
  for _, t in ipairs(tap.types) do if t == kind then return true end end
  return false
end

-- The pointer goes somewhere, and the spoon's tap hears it. Writing W.mouse alone moves it unheard, as a program does.
local function point(x, y)
  W.mouse = { x = x, y = y }
  for _, t in ipairs(W.taps) do if t.on and hears(t, "mouseMoved") then t.fn() end end
end

-- What a filter of visible windows, as the spoon's is, tells when an app hides and comes back. windowUnhidden and
-- windowUnminimized never reach it: Hammerspoon tells them while the window still counts as not visible.
local function hide(app)
  app.hiddenState = true
  if W.focused and W.focused.app == app then W.focused = nil; emit("windowUnfocused") end
  emit("windowHidden")
end
local function unhide(app)
  app.hiddenState = false
  emit("windowVisible")
end

-- The dim is on while a live canvas shows.
local function dim()
  local live, shown = 0, 0
  for _, cv in ipairs(W.canvases) do
    if not cv._deleted then live = live + 1; if cv._shown then shown = shown + 1 end end
  end
  assert(live == 0 or shown == 0 or shown == live, "some overlays show and some do not")
  return shown > 0
end

local function canvas(i) return W.canvases[i or 1] end

local function holes(i) return cut(canvas(i)) end

-- A key goes down. Returns true where any started tap consumed it, whichever was asked last, and nil where none listens.
local function key(code, flags)
  local consumed
  for _, t in ipairs(W.taps) do
    if t.on and hears(t, "keyDown") then
      local answer = t.fn({ getFlags = function() return flags or { cmd = true, shift = true } end,
        getKeyCode = function() return code end })
      consumed = consumed or answer
    end
  end
  return consumed
end

local function app_event(kind, app)
  local ev = hs.application.watcher[kind]
  for _, w in ipairs(W.appWatchers) do if w.on then w.fn(app:name(), ev, app) end end
end

-- A change of the screens or of the Space, as a started watcher hears it; a spoon that starts none hears nothing.
local function tell(list) for _, w in ipairs(list) do if w.on then w.fn() end end end
local function screen_event() tell(W.screenWatchers) end
local function space_event() tell(W.spaceWatchers) end

-- Makes one call of t[name] raise, the first whose first argument is of this type; returns a way to ask whether it came.
local function raise_once(t, name, argument)
  local real, came = t[name], false
  t[name] = function(...)
    if not came and type((...)) == argument then came = true; error("the screens changed mid-read") end
    return real(...)
  end
  return function() return came end
end

-- ---- the cases ----
local failed, count = 0, 0
local function case(name, fn)
  count = count + 1
  local ok, why = held(fn)
  if ok and reached[1] then ok, why = false, "the spoon reached " .. table.concat(reached, ", ") end
  if ok then print("ok " .. name)
  else
    failed = failed + 1
    print("RED " .. name .. ": " .. (tostring(why):gsub("^.-:%d+: ", "", 1):gsub("\n.*", "")))
  end
end
local function eq(got, want, what)
  if got ~= want then error(what .. ": got " .. tostring(got) .. ", want " .. tostring(want), 0) end
end

local A_HOLES = "10,10,600,800 620,10,300,800"
local B_HOLE = "930,10,400,800"
local shot = function() return new_app("Screenshot", "com.apple.screencaptureui") end

-- The look, the settings and the screenshots.
case("first-paint", function()
  world({ stopped = true, set = { fadeOutDuration = 0 } }):start() -- read before a timer fires
  eq(dim(), true, "the dim at start")
  eq(holes(), A_HOLES, "the front app's holes")
  eq(canvas()._level, "level:floating", "the overlay's level")
  eq(table.concat(canvas()._behavior, ","), "joins", "the overlay's behaviours")
  eq(canvas()._click, false, "the overlay's click activation")
  eq(W.menubar.title, "FM", "the menubar title")
  eq(W.menubar.tip, "FocusMode active", "the tooltip")
  W.mouse = { x = 1000, y = 400 }
  for _, t in ipairs(W.taps) do if hears(t, "mouseMoved") then eq(t.fn(), false, "the mouse tap passes") end end
  advance(0.2)
  eq(holes(), A_HOLES .. " " .. B_HOLE, "the holes with the mouse over B")
end)
case("settings", function()
  local FM = world({ stopped = true })
  local want = { dimAlpha = 0.45, windowCornerRadius = 6, mouseDim = true, mouseUpdateThrottle = 0.05,
    eventSettleDelay = 0.03, perWindowFocus = false, fadeOutDuration = 0.3, dimDelay = 0, screenshotAware = true,
    screenshotSuspendSecondsShort = 3, screenshotSuspendSecondsUI = 12, autoBindDefaultHotkeys = true }
  for k, v in pairs(want) do eq(FM[k], v, k) end
  for k, v in pairs(FM) do
    if k:sub(1, 1) ~= "_" and type(v) ~= "function" and type(v) ~= "table" and want[k] == nil
      and not ({ name = 1, version = 1, author = 1, homepage = 1, license = 1 })[k] then error("a new setting " .. k, 0) end
  end
  eq(#W.bound, 1, "default hotkey binds")
  eq(W.bound[1].map.start[2] .. W.bound[1].map.stop[2], "IO", "the default hotkeys")
end)
case("fade-look", function()
  world()
  focus(W.b, W.w3)
  advance(0.03)
  eq(holes(), A_HOLES .. " " .. B_HOLE, "the departing holes at full light")
  advance(0.1)
  eq(holes(), "10,10,600,800~ 620,10,300,800~ " .. B_HOLE, "the departing holes fading")
  local early = fading(canvas())
  advance(0.1)
  eq(holes(), "10,10,600,800~ 620,10,300,800~ " .. B_HOLE, "the departing holes still fading")
  eq(fading(canvas()) < early, true, "the light of the departing holes falls")
  advance(0.3)
  eq(holes(), B_HOLE, "the holes after the fade")
end)
case("shot-short-keys", function()
  local tips = {}
  for _, code in ipairs({ 20, 21 }) do
    world()
    eq(key(code), false, "the key passes")
    eq(dim(), false, "the dim at the key")
    tips[#tips + 1] = W.menubar.tip
    eq(W.menubar.menu()[1].title, "FocusMode is PAUSED", "the menu's state")
    advance(2.99)
    eq(dim(), false, "the dim at 2.99 s")
    advance(0.02)
    eq(dim(), true, "the dim at 3.01 s")
    eq(W.menubar.tip, "FocusMode active", "the tooltip after")
    advance(0.05)
    eq(holes(), A_HOLES, "the holes after")
  end
  eq(table.concat(tips, ", "), "FocusMode paused, FocusMode paused", "the tooltips under the hold")
end)
case("shot-ui-keys", function()
  for _, code in ipairs({ 23, 22 }) do
    world()
    eq(key(code), false, "the key passes")
    eq(dim(), false, "the dim at the key")
    advance(11.99)
    eq(dim(), false, "the dim at 11.99 s")
    advance(0.02)
    eq(dim(), true, "the dim at 12.01 s")
  end
end)
case("shot-other-keys", function()
  world()
  eq(key(0), false, "another key passes")
  eq(key(20, { cmd = true }), false, "a key without shift passes")
  eq(dim(), true, "the dim")
end)
case("shot-key-restarts", function()
  world()
  key(20); advance(2); key(20); advance(2.9)
  eq(dim(), false, "the dim 2.9 s past the second key")
  advance(0.2)
  eq(dim(), true, "the dim 3.1 s past the second key")
  key(23); advance(1); key(20); advance(3.1)
  eq(dim(), true, "the dim once a short key replaced a long hold")
end)
case("shot-app-holds", function()
  for _, pair in ipairs({ { "activated", "deactivated" }, { "launched", "terminated" } }) do
    world()
    local s = shot()
    app_event(pair[1], s)
    eq(dim(), false, "the dim at " .. pair[1])
    advance(600)
    eq(dim(), false, "the dim ten minutes on")
    app_event(pair[2], s)
    advance(0.49)
    eq(dim(), false, "the dim 0.49 s past " .. pair[2])
    advance(0.02)
    eq(dim(), true, "the dim 0.51 s past " .. pair[2])
  end
end)
case("shot-app-beside-key", function()
  world()
  local s = shot()
  key(23); advance(1); app_event("activated", s); advance(10.9)
  eq(dim(), false, "the dim at 11.9 s")
  advance(0.2)
  eq(dim(), true, "the dim once the key's own timer ran out")
  key(23); advance(1); app_event("activated", s); app_event("deactivated", s); advance(0.51)
  eq(dim(), true, "the dim once the deactivation replaced the key's timer")
end)
case("shot-app-told", function()
  world()
  app_event("activated", new_app("Mail"))
  eq(dim(), true, "the dim under another app")
  app_event("activated", new_app("Grab", "old.grab"))
  eq(dim(), false, "the dim under the app told by name")
end)
case("taps-and-what-they-hear", function()
  for _, aware in ipairs({ true, false }) do
    world({ set = { screenshotAware = aware } })
    local taps = {}
    for _, t in ipairs(W.taps) do
      local types = {}
      for _, kind in ipairs(t.types) do types[#types + 1] = tostring(kind) end
      if t.on then taps[#taps + 1] = table.concat(types, "+") end
    end
    table.sort(taps)
    eq(table.concat(taps, ", "), aware and "keyDown, mouseMoved" or "mouseMoved",
      "the event types of each tap started, screenshotAware " .. tostring(aware))
  end
end)
case("shot-unaware", function()
  world({ set = { screenshotAware = false } })
  eq(key(20), nil, "no key tap")
  eq(#W.appWatchers, 0, "application watchers")
end)
case("suspendFor", function()
  local FM = world()
  FM:_suspendFor(3.0); FM:_suspendFor(3.0)
  advance(2.99)
  eq(dim(), false, "the dim at 2.99 s")
  advance(0.02)
  eq(dim(), true, "the dim at 3.01 s, two calls made")
  FM:_suspendFor()
  advance(2.99)
  eq(dim(), false, "the dim at 2.99 s of a call without seconds")
  advance(0.02)
  eq(dim(), true, "the dim at 3.01 s of it")
end)
case("suspended-is-quiet", function()
  world()
  focus(W.b, W.w3); advance(0.1)
  eq(pending(1 / 30), 1, "fade timers pending at the key")
  -- Counted at the key: a second later a fade that went on would be over and unseen.
  local paints = W.paints
  key(23)
  eq(pending(1 / 30), 0, "fade timers pending under the hold")
  advance(1)
  eq(W.paints, paints, "redraws in the first second of the hold")
  focus(W.a, W.w1); emit("windowMoved"); screen_event(); space_event()
  advance(5)
  eq(W.paints, paints, "redraws while suspended")
  advance(7)
  eq(holes(), A_HOLES, "the holes after, no fade left over")
end)
case("gone-window-stays", function()
  for _, how in ipairs({ "zero", "raises" }) do
    world()
    W.w2.f = rect(700, 35, 300, 800)
    emit("windowMoved"); advance(0.1)
    W.w2.gone = how
    emit("windowDestroyed"); advance(0.03)
    eq(holes(), "10,10,600,800 700,10,300,800", "the hole of a window gone (" .. how .. ")")
    advance(0.5)
    eq(holes(), "10,10,600,800", "the holes after its fade")
  end
end)

-- suspend and resume, and the subscriptions.
case("count-one-reason", function()
  local FM = world()
  FM:suspend("move"); FM:suspend("move")
  eq(dim(), false, "the dim under two counts")
  FM:resume("move"); advance(1)
  eq(dim(), false, "the dim under the count left")
  FM:resume("move")
  eq(dim(), true, "the dim after the second resume")
  advance(0.1)
  eq(holes(), A_HOLES, "the holes after")
end)
case("count-two-reasons", function()
  local FM = world()
  FM:suspend("move"); FM:suspend("switch"); FM:resume("move"); advance(1)
  eq(dim(), false, "the dim under the other reason")
  FM:resume("move"); advance(1)
  eq(dim(), false, "the dim after a resume of a reason with no count")
  FM:resume("switch")
  eq(dim(), true, "the dim after the second reason's resume")
end)
case("no-windowResized", function()
  world({ strict_filter = true })
  eq(table.concat(W.unknown, ","), "", "names read that the app's filter lacks")
  eq(table.concat(W.warned, ","), "", "subscriptions refused")
  table.sort(W.filters[1].names)
  eq(table.concat(W.filters[1].names, " "), "windowCreated windowDestroyed windowFocused windowHidden windowMinimized "
    .. "windowMoved windowUnfocused windowUnhidden windowUnminimized windowVisible", "the subscriptions")
end)

case("resume-never-under-zero", function()
  local FM = world()
  FM:resume("move"); FM:resume("move"); FM:suspend("move")
  eq(dim(), false, "the dim under one count after two stray resumes")
  FM:resume("move")
  eq(dim(), true, "the dim after its resume")
end)
case("no-reason", function()
  local FM = world()
  eq(FM:suspend(), FM, "what suspend returns")
  eq(dim(), false, "the dim under a hold with no reason")
  FM:resume("move")
  eq(dim(), false, "the dim after a named resume")
  eq(FM:resume(), FM, "what resume returns")
  eq(dim(), true, "the dim after the resume with no reason")
  for _, bad in ipairs({ 3, {}, true }) do
    for _, m in ipairs({ "suspend", "resume" }) do
      local ok, why = pcall(function() FM[m](FM, bad) end)
      eq(ok, false, m .. " of a " .. type(bad))
      if not why:find("reason must be a string", 1, true) then error("the refusal reads " .. why, 0) end
      if why:sub(1, #HERE) ~= HERE then
        error("the refusal points past its caller: " .. why, 0)
      end
    end
  end
  eq(dim(), true, "the dim after the refusals")
end)
case("stop-drops-the-counts", function()
  local FM = world()
  FM:suspend("move"); FM:suspend("move"); FM:suspend("switch"); FM:stop()
  eq(pending(), 0, "timers left by stop")
  FM:start()
  eq(dim(), true, "the dim of a start after a stop under three counts")
  FM:resume("move")
  eq(dim(), true, "the dim after a late resume")
  FM:_suspendFor(3.0); FM:stop(); FM:start()
  eq(dim(), true, "the dim of a start after a stop under a timed hold")
  eq(W.menubar.tip, "FocusMode active", "the tooltip")
  FM:_suspendFor(12.0); FM:stop(); FM:start(); app_event("activated", shot()); advance(20)
  eq(dim(), false, "the dim under the Screenshot app, no old timer left to end it")
end)
case("count-before-start-holds", function()
  local FM = world({ stopped = true })
  FM:suspend("display"); FM:start()
  eq(dim(), false, "the dim of a start under a count")
  eq(W.menubar.tip, "FocusMode paused", "the tooltip")
  FM:resume("display")
  eq(dim(), true, "the dim after the resume")
  FM:stop(); FM:suspend("display"); FM:_suspendFor(3.0); FM:stop()
  eq(pending(), 0, "timers left by a stop while stopped")
  FM:start()
  eq(dim(), true, "the dim once a stop while stopped dropped the count")
end)
case("timed-hold-beside-a-reason", function()
  local FM = world()
  FM:suspend("move"); key(20); advance(3.1)
  eq(dim(), false, "the dim under move, the screenshot timer run out")
  FM:resume("move")
  eq(dim(), true, "the dim after move's resume")
  key(20); FM:suspend("move"); FM:resume("move"); FM:resume("switch"); FM:resume()
  eq(dim(), false, "the dim under a screenshot, other reasons resumed")
  app_event("activated", shot()); advance(3.1)
  eq(dim(), true, "the dim once the key's timer ran out")
  app_event("activated", shot()); FM:suspend("move"); advance(1); FM:resume("move"); advance(60)
  eq(dim(), false, "the dim under the Screenshot app, a move begun and ended")
end)
-- The next cases fire no timer between the end of the hold and their reading: the dim must come up right.
local function came_up_as(want, what, i)
  eq(dim(), true, "the dim " .. what)
  eq(canvas(i)._came_up, want, "the holes the dim came up with " .. what)
  eq(holes(i), want, "the holes " .. what)
end
case("resume-after-a-move-comes-up-right", function()
  local FM = world()
  FM:suspend("move"); advance(1)
  W.w1.f = rect(700, 35, 600, 800)
  FM:resume("move")
  came_up_as("620,10,300,800 700,10,600,800", "after the move")
  advance(0.1)
  eq(holes(), "620,10,300,800 700,10,600,800", "the holes once settled")
end)
case("resume-after-a-pending-redraw-comes-up-right", function()
  local FM = world()
  focus(W.b, W.w3); advance(0.01)
  eq(pending(0.03), 1, "redraws pending when the hold begins")
  FM:suspend("switch"); advance(1)
  eq(holes(), "", "the holes the pending redraw left under the hold")
  FM:resume("switch")
  came_up_as(B_HOLE, "after the switch")
end)
case("resume-after-a-start-comes-up-right", function()
  local FM = world()
  FM:stop():suspend("move"):start(); advance(1)
  eq(dim(), false, "the dim of the start")
  FM:resume("move")
  came_up_as(A_HOLES, "after the start's hold", #W.canvases)
end)
case("resume-inside-the-debounce", function()
  local FM = world()
  focus(W.b, W.w3); advance(0.1)
  eq(holes(), "10,10,600,800~ 620,10,300,800~ " .. B_HOLE, "the holes fading when the hold begins")
  emit("windowMoved"); advance(0.01)
  FM:suspend("move"); FM:resume("move")
  came_up_as(B_HOLE, "after a hold shorter than the debounce")
  eq(pending(1 / 30), 0, "fade timers pending after the hold")
  eq(pending(0.03), 1, "redraws pending after the hold")
  W.w3.f = rect(300, 35, 400, 800)
  advance(0.04)
  eq(holes(), "300,10,400,800", "the hole of a window that landed just after the hold")
end)
case("resume-on-a-new-screen-comes-up-right", function()
  local FM = world()
  FM:suspend("display")
  new_screen("S2", rect(1400, 0, 1000, 700))
  W.w2.f = rect(1500, 50, 300, 600)
  FM:resume("display")
  eq(#W.canvases, 2, "canvases after the resume")
  came_up_as("10,10,600,800", "on the first screen", 1)
  came_up_as("100,50,300,600", "on the screen that came under the hold", 2)
end)
case("resume-whose-redraw-raises-heals", function()
  local FM = world()
  FM:suspend("move")
  local frame, once = W.w1.frame, true
  W.w1.frame = function(w)
    if once then once = false; error("the window went away mid-read") end
    return frame(w)
  end
  pcall(FM.resume, FM, "move")
  eq(once, false, "the raise reached at the resume")
  advance(0.04)
  eq(dim(), true, "the dim one debounce past a redraw that raised")
  eq(holes(), A_HOLES, "the holes one debounce past it")
end)
case("resume-while-stopped-draws-nothing", function()
  local FM = world()
  FM:stop(); FM:suspend("move")
  local paints, reads, canvases = W.paints, W.reads, #W.canvases
  FM:resume("move")
  eq(W.paints, paints, "redraws while stopped")
  eq(W.reads, reads, "windows read while stopped")
  eq(#W.canvases, canvases, "canvases made while stopped")
  eq(dim(), false, "the dim while stopped")
  eq(pending(), 0, "timers pending while stopped")
end)
case("only-the-last-resume-draws", function()
  local FM = world()
  FM:suspend("move"); FM:suspend("switch")
  local paints = W.paints
  FM:resume("move"); advance(1)
  eq(W.paints, paints, "redraws after a resume that leaves a count")
  FM:resume("switch")
  eq(W.paints, paints + 1, "redraws the last resume makes at once")
end)
case("timed-hold-comes-up-right", function()
  for _, how in ipairs({ "key", "app", "_suspendFor" }) do
    local FM = world()
    local hold
    if how == "key" then key(20); hold = 3
    elseif how == "app" then app_event("activated", shot()); app_event("deactivated", shot()); hold = 0.5
    else FM:_suspendFor(1); hold = 1 end
    W.w1.f = rect(700, 35, 600, 800)
    advance(hold)
    came_up_as("620,10,300,800 700,10,600,800", "after a timed hold (" .. how .. ")")
  end
end)
case("outside-name-is-not-the-timed-hold", function()
  local FM = world()
  FM:suspend("_timed"); key(20); advance(3.1)
  eq(dim(), false, "the dim under an outside _timed, the key's timer run out")
  FM:resume("_timed")
  eq(dim(), true, "the dim after its own resume")
end)
case("outside-resume-leaves-the-timed-hold", function()
  local FM = world()
  key(20); FM:resume("_timed")
  eq(dim(), false, "the dim inside a screenshot after an outside resume of _timed")
  advance(2.99)
  eq(dim(), false, "the dim at 2.99 s")
  advance(0.02)
  eq(dim(), true, "the dim at 3.01 s")
end)
case("suspended-follows-the-counts", function()
  local FM = world()
  eq(FM._suspended, false, "_suspended at start")
  FM:suspend("move"); FM:suspend("switch")
  eq(FM._suspended, true, "_suspended under two reasons")
  FM:resume("switch")
  eq(FM._suspended, true, "_suspended under one")
  FM:resume("move")
  eq(FM._suspended, false, "_suspended under none")
end)
case("hidden-app-no-hole", function()
  world({ set = { fadeOutDuration = 0 } })
  W.a.hiddenState = true
  emit("windowUnfocused"); advance(0.1)
  eq(holes(), "", "the holes of a hidden front app")
  W.a.hiddenState = false
  emit("windowFocused"); advance(0.1)
  eq(holes(), A_HOLES, "the holes once it is shown again")
end)
case("hidden-app-no-hole-per-window", function()
  world({ set = { fadeOutDuration = 0, perWindowFocus = true } })
  eq(holes(), "10,10,600,800", "the focused window's hole")
  W.a.hiddenState = true
  emit("windowUnfocused"); advance(0.1)
  eq(holes(), "", "the holes with the focused window's app hidden")
end)
case("minimized-or-odd-window-no-hole", function()
  for _, per in ipairs({ false, true }) do
    for _, flag in ipairs({ "min", "odd" }) do
      world({ set = { fadeOutDuration = 0, perWindowFocus = per } })
      W.w1[flag] = true
      emit("windowUnfocused"); advance(0.1)
      eq(holes(), per and "" or "620,10,300,800", "the holes, window 1 " .. flag .. ", perWindowFocus " .. tostring(per))
    end
  end
end)
case("window-on-no-screen-is-not-under-the-mouse", function()
  world({ set = { fadeOutDuration = 0 } })
  local lost = new_win(W.b, 4, rect(1340, 35, 50, 800))
  W.mouse = { x = 1360, y = 400 }
  emit("windowMoved"); advance(0.1)
  eq(holes(), "10,10,600,800 1340,10,50,800 620,10,300,800 " .. B_HOLE, "the holes with the mouse over window 4")
  lost.nowhere = true
  emit("windowMoved"); advance(0.1)
  eq(holes(), A_HOLES, "the holes with window 4 on no screen")
end)
case("one-validation-a-window", function()
  world({ set = { fadeOutDuration = 0, mouseDim = false } })
  W.reads, W.by = 0, {}
  W.fm:_redraw()
  eq(W.by["app:isHidden"], 2, "hidden reads for two windows, the mouse left out")
  W.fm.mouseDim = true
  W.mouse = { x = 100, y = 400 }
  W.reads, W.by = 0, {}
  W.fm:_redraw()
  eq(holes(), A_HOLES, "the holes with the mouse over the front app")
  eq(W.by["app:isHidden"], 3, "hidden reads for two windows, and one more to find the window under the mouse")
  W.fm.perWindowFocus = true
  W.reads, W.by = 0, {}
  W.fm:_redraw()
  eq(holes(), "10,10,600,800", "the hole of the focused window, the mouse over it")
  eq(W.by["app:isHidden"], 2, "hidden reads for the focused window, and one more to find the window under the mouse")
end)
case("filter-not-current-space", function()
  world()
  eq(table.concat(W.currentSpace, ","), "", "setCurrentSpace calls")
end)
case("retires-at-current-frame", function()
  world()
  W.w1.f = rect(-580, 35, 600, 800)
  focus(W.b, W.w3); advance(0.03)
  eq(holes(), "-580,10,600,800 620,10,300,800 " .. B_HOLE, "the departing holes")
  advance(0.1)
  eq(holes(), "-580,10,600,800~ 620,10,300,800~ " .. B_HOLE, "the departing holes fading")
end)
case("follows-while-it-retires", function()
  world({ set = { dimDelay = 1.0 } })
  focus(W.b, W.w3); advance(0.3)
  W.w2.f = rect(300, 35, 300, 800)
  emit("windowMoved"); advance(0.1)
  eq(holes(), "10,10,600,800 300,10,300,800 " .. B_HOLE, "the holes in the grace period, window 2 moved")
  W.w2.gone = "zero"
  emit("windowDestroyed"); advance(0.1)
  eq(holes(), "10,10,600,800 300,10,300,800 " .. B_HOLE, "the holes once window 2 is gone")
end)
case("retires-on-its-new-screen", function()
  world()
  new_screen("S2", rect(1400, 0, 1000, 700))
  emit("windowMoved"); advance(0.1)
  W.w2.f = rect(1500, 50, 300, 600)
  focus(W.b, W.w3); advance(0.03)
  eq(holes(1), "10,10,600,800 " .. B_HOLE, "the first screen's holes")
  eq(holes(2), "100,50,300,600", "the second screen's holes")
end)
case("trailing-redraw", function()
  world({ set = { fadeOutDuration = 0 } })
  focus(W.b, W.w3); advance(0.2)
  W.w3.f = rect(300, 35, 700, 800)
  eq(holes(), B_HOLE, "the hole at the first landing")
  advance(0.04)
  eq(holes(), B_HOLE, "the hole at 0.24 s")
  advance(0.02)
  eq(holes(), "300,10,700,800", "the hole at 0.26 s")
  local paints = W.paints
  advance(5)
  eq(W.paints, paints, "redraws after the trailing one")
  emit("windowMoved"); advance(5)
  eq(W.paints, paints + 1, "redraws a move alone makes")
end)
case("one-pending-under-a-burst", function()
  world({ set = { fadeOutDuration = 0 } })
  for _ = 1, 5 do emit("windowFocused"); advance(0.1) end
  eq(pending(0.25), 1, "trailing timers pending")
  local paints = W.paints
  advance(0.14)
  eq(W.paints, paints, "redraws 0.24 s past the last focus")
  advance(1)
  eq(W.paints, paints + 1, "redraws after the burst")
end)
case("trailing-redraw-from-a-lost-focus-alone", function()
  world({ set = { fadeOutDuration = 0 } })
  emit("windowUnfocused")
  eq(pending(0.25), 1, "trailing timers pending after windowUnfocused alone")
  eq(pending(0.03), 1, "debounced redraws pending")
  advance(0.2)
  W.w1.f = rect(300, 35, 600, 800)
  eq(holes(), A_HOLES, "the holes at the first landing")
  advance(0.06)
  eq(holes(), "300,10,600,800 620,10,300,800", "the holes at 0.26 s")
  focus(W.b, W.w3)
  eq(pending(0.25), 1, "trailing timers pending after windowUnfocused and windowFocused")
end)
case("not-while-suspended", function()
  local FM = world({ set = { fadeOutDuration = 0 } })
  emit("windowFocused"); advance(0.1)
  FM:suspend("switch")
  local paints, reads = W.paints, W.reads
  advance(1)
  eq(W.paints, paints, "redraws while suspended")
  eq(W.reads, reads, "windows read while suspended")
  FM:resume("switch"); advance(1)
  W.w1.f = rect(50, 35, 600, 800)
  emit("windowFocused"); advance(0.05); FM:suspend("switch"); FM:resume("switch"); advance(0.1)
  W.w1.f = rect(90, 35, 600, 800)
  advance(0.2)
  eq(holes(), "620,10,300,800 90,10,600,800", "the holes, a short hold over before the trailing redraw")
end)
case("stop-ends-it", function()
  local FM = world({ set = { fadeOutDuration = 0 } })
  emit("windowFocused"); advance(0.1)
  eq(pending(0.25), 1, "trailing timers pending before the stop")
  FM:stop()
  eq(pending(), 0, "timers pending after the stop")
end)
-- After a focus change the pointer lights a window only once it has moved.
case("pointer-at-rest-lights-nothing-after-a-focus-change", function()
  for _, per in ipairs({ false, true }) do
    world({ set = { perWindowFocus = per } })
    point(100, 400); advance(1)
    focus(W.b, W.w3); advance(1)
    eq(holes(), B_HOLE, "the holes, perWindowFocus " .. tostring(per))
    emit("windowMoved"); advance(5)
    eq(holes(), B_HOLE, "the holes after a later redraw")
  end
end)
case("pointer-lights-from-its-first-move", function()
  for _, per in ipairs({ false, true }) do
    for _, to in ipairs({ { 101, 400, "across" }, { 100, 401, "down" } }) do
      world({ set = { perWindowFocus = per } })
      point(100, 400); advance(1)
      focus(W.b, W.w3); advance(1)
      point(to[1], to[2]); advance(0.09)
      eq(holes(), (per and "10,10,600,800 " or A_HOLES .. " ") .. B_HOLE,
        "the holes after a move " .. to[3] .. " inside one window")
      point(1000, 400); advance(1)
      eq(holes(), B_HOLE, "the holes with the pointer over the focused app")
    end
  end
end)
case("pointer-moved-just-before-the-focus-change", function()
  world({ set = { fadeOutDuration = 0 } })
  point(1000, 400); advance(1)
  point(100, 400); advance(0.01)
  focus(W.b, W.w3); advance(1)
  eq(holes(), B_HOLE, "the holes once the throttle of the earlier move ran out")
end)
case("pointer-over-the-clicked-window", function()
  world()
  point(1000, 400); advance(1)
  eq(holes(), A_HOLES .. " " .. B_HOLE, "the holes before the click")
  focus(W.b, W.w3); advance(1)
  eq(holes(), B_HOLE, "the holes after the click")
  point(1010, 400); advance(1)
  eq(holes(), B_HOLE, "the holes with the pointer still over it")
  point(100, 400); advance(1)
  eq(holes(), A_HOLES .. " " .. B_HOLE, "the holes with the pointer over the app it left")
end)
case("pointer-at-rest-through-a-hold", function()
  local FM = world({ set = { fadeOutDuration = 0 } })
  point(100, 400); advance(1)
  FM:suspend("switch"); focus(W.b, W.w3); advance(1); FM:resume("switch")
  came_up_as(B_HOLE, "after a focus change under the hold")
  advance(1); point(101, 400); advance(1)
  eq(holes(), A_HOLES .. " " .. B_HOLE, "the holes after a move inside the window the pointer was over before the hold")
  focus(W.b, W.w3); advance(1)
  eq(holes(), B_HOLE, "the holes after one more focus change")
  FM:suspend("switch"); point(102, 400); advance(1); FM:resume("switch")
  came_up_as(A_HOLES .. " " .. B_HOLE, "after a move of the pointer under the hold")
end)
case("pointer-at-rest-while-the-app-unhides", function()
  world({ set = { fadeOutDuration = 0 } })
  point(100, 400); advance(0.1)
  hide(W.b); advance(1)
  -- Activated before it unhides, so the filter tells the focus it lost and not the one it gained.
  W.front, W.focused = W.b, W.w3
  emit("windowUnfocused"); advance(0.01)
  unhide(W.b); advance(1)
  eq(holes(), B_HOLE, "the holes")
end)
case("pointer-through-a-space-change-alone", function()
  world()
  point(1000, 400); advance(1)
  space_event(); advance(1)
  eq(holes(), A_HOLES .. " " .. B_HOLE, "the holes of a Space change that moved no focus")
  focus(W.a, W.w2); advance(1)
  eq(holes(), A_HOLES, "the holes once a window took the focus")
  space_event(); advance(1)
  eq(holes(), A_HOLES, "the holes of a Space change after it, the pointer still at rest")
end)
case("focus-gained-alone-is-a-focus-change", function()
  -- What the filter tells when an app comes forward after the one in front was hidden.
  world({ set = { fadeOutDuration = 0 } })
  point(100, 400); advance(1)
  W.front, W.focused = W.b, W.w3
  emit("windowFocused"); advance(1)
  eq(holes(), B_HOLE, "the holes")
end)
case("no-other-event-is-a-focus-change", function()
  for _, ev in ipairs({ "windowCreated", "windowDestroyed", "windowHidden", "windowVisible", "windowUnhidden", "windowMoved",
    "windowMinimized", "windowUnminimized" }) do
    world({ set = { fadeOutDuration = 0 } })
    point(1000, 400); advance(1)
    emit(ev); advance(1)
    eq(holes(), A_HOLES .. " " .. B_HOLE, "the holes after " .. ev .. ", the pointer moved before it")
    focus(W.a, W.w2); advance(1)
    emit(ev); advance(1)
    eq(holes(), A_HOLES, "the holes after " .. ev .. ", the pointer at rest since a focus change")
  end
end)
-- What counts is where the pointer stands, and not that something moved it.
case("pointer-put-back-is-no-move", function()
  for _, per in ipairs({ false, true }) do
    world({ set = { perWindowFocus = per } })
    point(100.6, 400.6); advance(1)
    focus(W.b, W.w3); advance(1)
    point(100.6, 400.6); advance(1) -- heard once it was back
    eq(holes(), B_HOLE, "the holes, perWindowFocus " .. tostring(per))
    point(700, 30); W.mouse = { x = 100, y = 400 }; advance(1) -- heard on its way, and put back to a whole point
    eq(holes(), B_HOLE, "the holes, the move heard before it was undone")
    emit("windowMoved"); advance(1)
    eq(holes(), B_HOLE, "the holes after a later redraw")
  end
end)
case("pointer-put-back-under-a-hold-is-no-move", function()
  local FM = world({ set = { fadeOutDuration = 0 } })
  point(100, 400); advance(1)
  focus(W.b, W.w3); advance(0.01)
  FM:suspend("move"); point(700, 30); advance(1); point(100, 400); advance(1); FM:resume("move")
  came_up_as(B_HOLE, "after a hold over the whole way there and back")
end)
case("pointer-carried-by-a-drag-counts-at-the-next-redraw", function()
  world({ set = { fadeOutDuration = 0 } })
  point(1000, 400); advance(1)
  focus(W.b, W.w3); advance(1)
  W.mouse = { x = 100, y = 400 }; advance(1)
  eq(holes(), B_HOLE, "the holes with nothing told")
  emit("windowMoved"); advance(0.1)
  eq(holes(), A_HOLES .. " " .. B_HOLE, "the holes after an event's redraw")
end)
case("pointer-that-moved-and-came-back-has-moved", function()
  world({ set = { fadeOutDuration = 0 } })
  point(100, 400); advance(1)
  focus(W.b, W.w3); advance(1)
  point(1000, 400); advance(0.1)
  eq(holes(), B_HOLE, "the holes with the pointer over the focused app")
  point(100, 400); advance(0.1)
  eq(holes(), A_HOLES .. " " .. B_HOLE, "the holes with the pointer where it stood at the focus change")
end)
case("pointer-place-is-not-read-at-each-move", function()
  world()
  focus(W.b, W.w3); advance(1)
  W.places = 0
  for _ = 1, 20 do point(-5000, -5000) end
  eq(W.places, 0, "reads of the pointer's place by twenty moves, the throttle still running")
  local paints = W.paints
  advance(1)
  eq(W.places, 1, "reads once it ran out")
  eq(W.paints, paints, "redraws for a pointer that stands where it stood")
end)
case("pointer-at-rest-at-a-start", function()
  local FM = world({ stopped = true })
  W.mouse = { x = 1000, y = 400 }
  FM:start()
  eq(holes(), A_HOLES .. " " .. B_HOLE, "the holes of the first paint")
  focus(W.a, W.w2); advance(1)
  eq(holes(), A_HOLES, "the holes after a focus change")
  FM:stop(); FM:start()
  eq(holes(#W.canvases), A_HOLES .. " " .. B_HOLE, "the holes of the next start")
end)

-- A public call, and what a fade does between redraws.
case("refresh-draws-at-once", function()
  local FM = world({ set = { fadeOutDuration = 0 } })
  W.w1.f = rect(700, 35, 600, 800)
  eq(FM:refresh(), FM, "what refresh returns")
  eq(dim(), true, "the dim right after refresh")
  eq(holes(), "620,10,300,800 700,10,600,800", "the holes, no timer fired")
  point(650, 400); advance(1); focus(W.b, W.w3); advance(1)
  FM:refresh()
  eq(holes(), B_HOLE, "the holes, the pointer at rest over a window of the other app")
end)
case("refresh-under-a-fade-draws-at-once", function()
  local FM = world()
  focus(W.b, W.w3); advance(0.1)
  W.w3.f = rect(300, 35, 400, 800)
  FM:refresh()
  eq(dim(), true, "the dim right after refresh")
  eq(holes(), "10,10,600,800~ 300,10,400,800 620,10,300,800~", "the holes, the focused window moved and nothing told")
  eq(pending(1 / 30), 1, "fade timers pending")
  advance(0.5)
  eq(holes(), "300,10,400,800", "the holes after the fade")
end)
case("space-change-redraws-at-once", function()
  world()
  focus(W.b, W.w3); advance(0.1)
  W.w3.f = rect(300, 35, 400, 800)
  space_event()
  eq(holes(), "300,10,400,800", "the holes, none of the last Space fading")
  eq(pending(1 / 30), 0, "fade timers pending")
end)
case("refresh-under-a-hold-or-stopped-does-nothing", function()
  local FM = world()
  FM:suspend("move"); advance(1)
  local paints, reads = W.paints, W.reads
  eq(FM:refresh(), FM, "what refresh returns under a hold")
  eq(dim(), false, "the dim under the hold")
  eq(W.paints + W.reads, paints + reads, "redraws and reads under the hold")
  FM:stop()
  paints, reads = W.paints, W.reads
  eq(FM:refresh(), FM, "what refresh returns when stopped")
  eq(dim(), false, "the dim when stopped")
  eq(W.paints + W.reads, paints + reads, "redraws and reads when stopped")
  eq(pending(), 0, "timers pending when stopped")
end)
case("fade-ticks-look-for-no-window", function()
  world()
  point(100, 400); advance(1)
  focus(W.b, W.w3); advance(0.01); point(1000, 400); advance(0.09)
  eq(pending(1 / 30), 1, "fade timers pending")
  W.reads, W.by = 0, {}
  advance(0.1)
  eq(holes(), "10,10,600,800~ 620,10,300,800~ " .. B_HOLE, "the holes, two of them fading")
  eq(W.by["orderedWindows"] or 0, 0, "lists of every window read by the ticks")
  eq(W.by["app:allWindows"] or 0, 0, "lists of an app's windows read by the ticks")
  eq(W.reads, W.by.frame or 0, "reads of the ticks, all of them frames")
  W.w2.f = rect(300, 35, 300, 800)
  advance(0.04)
  eq(holes(), "10,10,600,800~ 300,10,300,800~ " .. B_HOLE, "the holes, window 2 moved and nothing told")
  advance(1)
  eq(holes(), B_HOLE, "the holes after the fade")
end)
case("grace-period-follows-between-redraws", function()
  world({ set = { dimDelay = 1.0 } })
  focus(W.b, W.w3); advance(0.3)
  W.w2.f = rect(300, 35, 300, 800)
  advance(0.05)
  eq(holes(), "10,10,600,800 300,10,300,800 " .. B_HOLE, "the holes in the grace period, window 2 moved and nothing told")
  advance(0.8)
  eq(holes(), "10,10,600,800~ 300,10,300,800~ " .. B_HOLE, "the holes fading after it")
  advance(0.3)
  eq(holes(), B_HOLE, "the holes after the fade")
end)
case("grace-period-with-no-fade-after-it", function()
  world({ set = { dimDelay = 1.0, fadeOutDuration = 0 } })
  focus(W.b, W.w3); advance(1.0)
  eq(holes(), A_HOLES .. " " .. B_HOLE, "the holes to the end of the grace period")
  advance(0.1)
  eq(holes(), B_HOLE, "the holes right after it")
  eq(pending(), 0, "timers pending")
end)

-- A raise while a fade runs: the departing holes still go, at their time, and no error leaves the timer's callback.
local function advance_unhurt(seconds)
  local ok, why = pcall(advance, seconds)
  if not ok then error("an error left a timer's callback: " .. tostring(why):gsub("^.-:%d+: ", "", 1), 0) end
end
case("raise-in-a-tick-of-the-grace-period", function()
  world({ set = { dimDelay = 1.0 } })
  focus(W.b, W.w3); advance(0.3)
  local came = raise_once(hs.screen, "find", "table")
  advance_unhurt(0.05)
  eq(came(), true, "the raise reached in a tick")
  emit("windowMoved"); advance(0.1)
  eq(holes(), A_HOLES .. " " .. B_HOLE, "the holes in the grace period, after an ordinary redraw")
  advance(0.8)
  eq(holes(), "10,10,600,800~ 620,10,300,800~ " .. B_HOLE, "the holes fading after it")
  advance(0.2)
  eq(holes(), B_HOLE, "the holes after the fade")
  eq(#W.warned, 1, "lines in the log")
end)
case("raise-in-a-tick-of-the-fade", function()
  world()
  focus(W.b, W.w3); advance(0.1)
  local came = raise_once(hs.screen, "find", "table")
  advance_unhurt(0.05)
  eq(came(), true, "the raise reached in a tick")
  emit("windowMoved"); advance(0.05)
  eq(holes(), "10,10,600,800~ 620,10,300,800~ " .. B_HOLE, "the holes fading, after an ordinary redraw")
  advance(0.3)
  eq(holes(), B_HOLE, "the holes after the fade")
  eq(#W.warned, 1, "lines in the log")
end)
case("raise-in-a-tick-that-draws", function()
  for _, at in ipairs({ 0.1, 0.35 }) do -- mid-fade, and at the tick that takes the last departing hole away
    world()
    focus(W.b, W.w3); advance(at)
    local came = raise_once(hs.screen, "find", "string")
    advance_unhurt(0.04)
    eq(came(), true, "the raise reached in a tick " .. at .. " s past the focus change")
    advance(1) -- and no event
    eq(holes(), B_HOLE, "the holes after the fade, the raise " .. at .. " s past the focus change")
    eq(pending(1 / 30), 0, "fade timers pending")
    eq(#W.warned, 1, "lines in the log")
  end
end)
case("raise-that-lasts-is-told-once-a-window", function()
  world()
  focus(W.b, W.w3); advance(0.1)
  local find = hs.screen.find
  hs.screen.find = function(hint)
    if type(hint) == "table" then error("no screen can be read") end
    return find(hint)
  end
  advance_unhurt(1)
  eq(holes(), B_HOLE, "the holes after the fade")
  eq(#W.warned, 2, "lines in the log for two departing windows")
end)
case("fade-timer-that-died-is-replaced", function()
  world()
  focus(W.b, W.w3); advance(0.1)
  for _, t in ipairs(W.timers) do if t.every then t:stop() end end
  emit("windowMoved"); advance(0.05)
  eq(pending(1 / 30), 1, "fade timers pending after an ordinary redraw")
  eq(holes(), "10,10,600,800~ 620,10,300,800~ " .. B_HOLE, "the holes, two of them still fading")
  advance(0.45)
  eq(holes(), B_HOLE, "the holes after the fade")
  eq(pending(), 0, "timers pending")
end)

case("reason-with-an-equality-of-its-own", function()
  local FM = world()
  key(20)
  local handed
  local reason = setmetatable({}, { __eq = function(_, other) handed = other; return true end })
  for _, m in ipairs({ "suspend", "resume" }) do eq(pcall(FM[m], FM, reason), false, m .. " of such a table") end
  eq(handed, nil, "what its equality was handed")
  eq(dim(), false, "the dim inside the screenshot")
end)
case("start-whose-first-redraw-raises-heals", function()
  local FM = world({ stopped = true })
  local frame, once = W.w1.frame, true
  W.w1.frame = function(w)
    if once then once = false; error("the window went away mid-read") end
    return frame(w)
  end
  pcall(FM.start, FM)
  eq(once, false, "the raise reached at the start")
  advance(0.04)
  eq(dim(), true, "the dim one debounce past a first redraw that raised")
  eq(holes(), A_HOLES, "the holes one debounce past it")
end)
case("unhide-brings-the-hole-back", function()
  world({ set = { fadeOutDuration = 0 } })
  hide(W.b)
  W.front, W.focused = W.b, W.w3
  emit("windowUnfocused"); advance(1)
  eq(holes(), "", "the holes with the app activated and still hidden")
  unhide(W.b); advance(0.04)
  eq(holes(), B_HOLE, "the holes once it is shown")
  W.w3.min = true; emit("windowMinimized"); advance(1)
  eq(holes(), "", "the holes with its window minimized")
  W.w3.min = false; emit("windowVisible"); advance(0.04)
  eq(holes(), B_HOLE, "the holes with its window back")
end)
case("hide-takes-the-hole", function()
  world({ set = { fadeOutDuration = 0 } })
  point(1000, 400); advance(1)
  eq(holes(), A_HOLES .. " " .. B_HOLE, "the holes with the pointer over the other app")
  hide(W.b); advance(0.04)
  eq(holes(), A_HOLES, "the holes once that app is hidden")
end)
case("screen-plugged-in-under-no-hold", function()
  world()
  new_screen("S2", rect(1400, 0, 1000, 700))
  screen_event(); advance(0.1)
  eq(#W.canvases, 2, "canvases")
  eq(canvas(2)._shown, true, "the dim on the new screen")
  key(20)
  eq(canvas(1)._shown or canvas(2)._shown, false, "the dim on either screen at a screenshot key")
  advance(3.1)
  eq(canvas(1)._shown and canvas(2)._shown, true, "the dim on both after it")
end)
case("hold-ends-with-the-pointer-over-another-app", function()
  local FM = world()
  point(1000, 400); advance(1)
  FM:suspend("move"); advance(1); FM:resume("move")
  came_up_as(A_HOLES .. " " .. B_HOLE, "after the hold")
end)
case("retires-at-current-frame-per-window", function()
  world({ set = { perWindowFocus = true } })
  W.w1.f = rect(-580, 35, 600, 800)
  focus(W.b, W.w3); advance(0.03)
  eq(holes(), "-580,10,600,800 " .. B_HOLE, "the departing hole")
  W.w1.f = rect(-500, 35, 600, 800)
  advance(0.1)
  eq(holes(), "-500,10,600,800~ " .. B_HOLE, "the departing hole fading, its window moved on")
end)
case("version", function() eq(world({ stopped = true }).version, "0.4.1", "the version") end)

-- Four apps by three windows, the first app in front.
local function crowd(opts)
  world(opts)
  local apps = {}
  for a = 1, 4 do
    apps[a] = new_app("N" .. a)
    for w = 1, 3 do new_win(apps[a], a * 10 + w, rect(100 * a, 35 + 250 * (w - 1), 90, 240)) end
  end
  W.a.hiddenState, W.b.hiddenState = true, true
  W.front, W.focused = apps[1], apps[1].wins[1]
  return apps
end
local function crowd_holes(a)
  return string.format("%d,10,90,240 %d,260,90,240 %d,510,90,240", 100 * a, 100 * a, 100 * a)
end
local function reads_most(what, most)
  local names = {}
  for k, v in pairs(W.by) do names[#names + 1] = k .. " " .. v end
  table.sort(names)
  print("note reads " .. what .. ": " .. W.reads .. " (" .. table.concat(names, ", ") .. ")")
  if W.reads > most then error("reads " .. what .. ": got " .. W.reads .. ", want at most " .. most, 0) end
end

-- Each read is a question to another app (orderedWindows is one here and a question to every app in Hammerspoon), so
-- each bound is the figure the spoon reaches today.
case("reads-a-redraw", function()
  crowd({ set = { fadeOutDuration = 0 } })
  W.mouse = { x = 410, y = 600 }
  W.reads, W.by = 0, {}
  W.fm:_redraw()
  eq(holes(), crowd_holes(1) .. " " .. crowd_holes(4), "the scene's holes")
  reads_most("in one redraw", 169)
end)
case("reads-a-focus-change", function()
  for _, moves in ipairs({ false, true }) do
    local apps = crowd()
    point(410, 600); emit("windowMoved"); advance(1)
    W.reads, W.by = 0, {}
    focus(apps[2], apps[2].wins[1])
    advance(0.05)
    if moves then point(411, 600) end
    advance(1)
    eq(holes(), crowd_holes(2) .. (moves and " " .. crowd_holes(4) or ""), "the holes after the fade")
    reads_most("in a focus change and its fade, the pointer " .. (moves and "moved after it" or "at rest"), moves and 421 or 136)
  end
end)

print("note event names " .. EVENTS_FROM)
print(string.format("focusmode-check: %d cases, %d red (%s)", count, failed, _VERSION .. (rawget(_G, "jit") and " " .. jit.version or "")))
io.stdout:flush()
os.exit(failed > 0 and 1 or 0)
