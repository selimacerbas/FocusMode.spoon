-- Run from the repository root: lua tests/console.lua
-- Reproduce the console's expression-first, statement-fallback evaluation from
-- Hammerspoon's _coresetup.lua, including a multiline pasted command.
local clock, printed = 0, {}
local fakeHS = {
    logger = { new = function() return {} end },
    spoons = { bindHotkeysToSpec = function() end },
    timer = { absoluteTime = function() clock = clock + 1000000; return clock end },
    inspect = function(t) return t.sample and "sample calls: " .. t.sample.calls or "{}" end,
}
local env = setmetatable({ hs = fakeHS,
    print = function(value) printed[#printed + 1] = value end,
}, { __index = _G })
local obj = assert(loadfile("init.lua", "t", env))()
env.spoon = { FocusMode = obj }
local function console(input)
    local fn = load("return " .. input, "console", "t", env)
    if not fn then fn = assert(load(input, "console", "t", env)) end
    return fn()
end
console("spoon.FocusMode.profilePerformance = true")
obj:_profileFinish("sample", obj:_profileStart())
local result = console([[spoon.FocusMode.profilePerformance = false
hs.inspect(spoon.FocusMode:performanceStats(true))]])
assert(result == nil and #printed == 0, "old example discards inspected output")
assert(next(obj:performanceStats()) == nil, "old example also clears samples")
console("spoon.FocusMode.profilePerformance = true")
obj:_profileFinish("sample", obj:_profileStart())
console([[spoon.FocusMode.profilePerformance = false
print(hs.inspect(spoon.FocusMode:performanceStats()))]])
assert(printed[1] == "sample calls: 1", "fixed example must print collected timings")
assert(obj:performanceStats().sample.calls == 1, "inspection must preserve samples")
print("console profiling regression test passed")
