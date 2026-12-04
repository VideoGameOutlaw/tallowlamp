-- Metatables and metamethods.
local V = {}
V.__index = V
V.__name = "Vec"
function V.new(x, y) return setmetatable({x = x, y = y}, V) end
V.__add = function(a, b) return V.new(a.x + b.x, a.y + b.y) end
V.__sub = function(a, b) return V.new(a.x - b.x, a.y - b.y) end
V.__mul = function(a, b) if type(b) == "number" then return V.new(a.x * b, a.y * b) end return a.x * b.x + a.y * b.y end
V.__unm = function(a) return V.new(-a.x, -a.y) end
V.__eq = function(a, b) return a.x == b.x and a.y == b.y end
V.__lt = function(a, b) return a:len2() < b:len2() end
V.__le = function(a, b) return a:len2() <= b:len2() end
V.__len = function(a) return 2 end
V.__tostring = function(a) return "(" .. a.x .. "," .. a.y .. ")" end
V.__concat = function(a, b) return tostring(a) .. tostring(b) end
V.__call = function(self, k) return self[k] end
V.__idiv = function(a, b) return "idiv" end
V.__mod = function(a, b) return "mod" end
V.__pow = function(a, b) return "pow" end
V.__div = function(a, b) return "div" end
V.__band = function(a, b) return "band" end
V.__shl = function(a, b) return "shl" end
V.__bnot = function(a) return "bnot" end
function V:len2() return self.x * self.x + self.y * self.y end
local a, b = V.new(1, 2), V.new(3, 4)
print(tostring(a + b), tostring(a - b), a * b, tostring(a * 2), tostring(-a), a == V.new(1, 2), a ~= b, a < b, a <= b, a > b, #a)
print(a .. b, a .. "!", "!" .. a, a("x"), a // 1, a % 1, a ^ 2, a / 2, a & 1, 1 << a, ~a)
print(rawequal(a, V.new(1, 2)), getmetatable(a) == V)
local defaults = setmetatable({}, {__index = function(t, k) return k .. "?" end})
print(defaults.foo, defaults[1], rawget(defaults, "foo"))
local chain = setmetatable({}, {__index = setmetatable({mid = "m"}, {__index = {deep = "d"}})})
print(chain.mid, chain.deep, chain.none)
local log = {}
local proxy = setmetatable({}, {__newindex = function(t, k, v) log[#log + 1] = k .. "=" .. tostring(v); rawset(t, k, v) end})
proxy.a = 1 proxy.a = 2 proxy.b = 3
print(table.concat(log, " "), proxy.a)
local store = {}
local redirect = setmetatable({}, {__newindex = store})
redirect.x = 5 print(rawget(redirect, "x"), store.x)
local ro = setmetatable({}, {__metatable = "locked"})
print(getmetatable(ro), pcall(setmetatable, ro, {}))
print(getmetatable("abc").__index == string, ("x"):rep(2))
local cnt = setmetatable({}, {__len = function() return 42 end})
print(#cnt)
local named = setmetatable({}, {__name = "MyType"})
print((tostring(named):gsub("0x%x+", "ADDR")))
print(pcall(function() return named + 1 end))
print(pcall(function() return {} < {} end))
print(pcall(function() return 1 < "2" end))
print(pcall(function() return {} .. "" end))
local mt = {__eq = function() return true end}
local e1, e2 = setmetatable({}, mt), setmetatable({}, mt)
print(e1 == e2, e1 == {}, e1 ~= e2)
local cl = setmetatable({}, {__close = function(o, e) print("closing", e) end})
do local x <close> = cl print("in block") end
print(pcall(function() local y <close> = cl error("oops", 0) end))
local pairsT = setmetatable({}, {__pairs = function(t) return function(_, k) if not k then return 1, "one" end end, t, nil end})
for k, v in pairs(pairsT) do print("pairs mm", k, v) end
local callable = setmetatable({}, {__call = function(self, a, b) return a + b end})
print(callable(2, 3), pcall(callable, 4, 5))
local idx = setmetatable({}, {__index = string})
print(idx.upper("q"))
local counter = setmetatable({}, {__index = function(t, k) local v = k * 2 rawset(t, k, v) return v end})
print(counter[21], rawget(counter, 21))
