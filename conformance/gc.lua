-- Garbage collection: cycles, weak tables, finalizers, collectgarbage API.
print(collectgarbage("isrunning"), type(collectgarbage("count")), collectgarbage())
local weak = setmetatable({}, {__mode = "k"})
do local key = {} weak[key] = "value" end
collectgarbage() collectgarbage()
local count = 0 for _ in pairs(weak) do count = count + 1 end
print("weak keys left", count)
local wv = setmetatable({}, {__mode = "v"})
wv[1] = {} wv[2] = "str" wv.keep = wv
collectgarbage()
print("weak values", wv[1], wv[2], wv.keep == wv)
local strong = {}
local kept = setmetatable({}, {__mode = "k"})
kept[strong] = 1
collectgarbage()
local c2 = 0 for _ in pairs(kept) do c2 = c2 + 1 end
print("kept", c2)
local eph = setmetatable({}, {__mode = "k"})
do local k = {} eph[k] = {ref = k} end
collectgarbage() collectgarbage()
local c3 = 0 for _ in pairs(eph) do c3 = c3 + 1 end
print("ephemeron cleared", c3)
local finalized = {}
do
  local obj = setmetatable({name = "A"}, {__gc = function(o) finalized[#finalized + 1] = o.name end})
  local obj2 = setmetatable({name = "B"}, {__gc = function(o) finalized[#finalized + 1] = o.name end})
end
collectgarbage()
print("finalized", table.concat(finalized, ","))
for i = 1, 200 do local a = {} local b = {a = a} a.b = b end
collectgarbage()
local before = collectgarbage("count")
do local cyc = {} for i = 1, 5000 do local t = {} t.self = t cyc[i] = t end end
collectgarbage() collectgarbage()
print("cycles reclaimed", collectgarbage("count") < before + 100)
collectgarbage("stop") print(collectgarbage("isrunning")) collectgarbage("restart") print(collectgarbage("isrunning"))
local resurrect
do setmetatable({}, {__gc = function(o) resurrect = o end}) end
collectgarbage()
print("resurrected", type(resurrect))
local list = nil
for i = 1, 1000 do list = {next = list, v = i} end
local s = 0 local p = list while p do s = s + p.v p = p.next end
print(s)
local function make() local t = {v = 42} return function() return t.v end end
local get = make()
collectgarbage() collectgarbage()
print("closed upvalue survives", get())
-- A weak-valued table reached only through a resurrected object must lose its dead values before
-- the finalizer can see them (Lua's second clearbyvalues pass).
local wk = setmetatable({}, {__mode = "v"})
do local x = 5 wk[1] = function() return x end wk.k = {x} end
setmetatable({w = wk}, {__gc = function(o) RESURRECTED = o end})
wk = nil
collectgarbage()
print("resurrected weak table", RESURRECTED ~= nil, RESURRECTED.w[1], RESURRECTED.w.k)
RESURRECTED = nil
