-- Closures, upvalues (open and closed), varargs, multiple returns, tail calls.
local fns = {}
for i = 1, 3 do fns[i] = function() return i end end
print(fns[1](), fns[2](), fns[3]())
local acc = {}
local j = 1
while j <= 3 do local k = j acc[j] = function() k = k + 10 return k end j = j + 1 end
print(acc[1](), acc[1](), acc[2](), acc[3]())
local function counter()
  local n = 0
  return function() n = n + 1 return n end, function() return n end
end
local inc, get = counter()
inc() inc() print(get(), inc(), get())
local shared = {}
do local x = 0 shared.inc = function() x = x + 1 end shared.get = function() return x end end
shared.inc() shared.inc() print(shared.get())
local function va(...) return select("#", ...), ... end
print(va(), va(nil), va(1, nil, nil), (va(1, 2, 3)))
local function mr() return 1, 2, 3 end
print(mr(), (mr()), ({mr()})[3], #{mr(), mr()}, #{mr(), (mr())})
local t = {mr(), mr()} print(#t)
local function pack2(...) return {...}, select("#", ...) end
local p, n = pack2(1, nil, 3, nil) print(#p >= 1, n)
local function tail(n) if n == 0 then return "done" end return tail(n - 1) end
print(tail(100000))
local function sum(...) local s = 0 for _, v in ipairs({...}) do s = s + v end return s end
print(sum(1, 2, 3, 4), sum())
local function outer() local a = 1 local function mid() local b = 2 return function() a = a + b return a end end return mid() end
local f = outer() print(f(), f())
local function rec(n) if n <= 1 then return 1 end return n * rec(n - 1) end
print(rec(20), rec(21))
local loops = {}
for _, v in ipairs({"a", "b"}) do loops[#loops + 1] = function() return v end end
print(loops[1](), loops[2]())
local r = {}
repeat local z = #r + 1 r[z] = function() return z end until #r == 3
print(r[1](), r[3]())
local function selfref() return selfref end
print(selfref() == selfref)
local x = 10
local function shadow() local x = x + 1 return x end
print(shadow(), x)
print((function(...) local a, b = ... return a, b end)(5, 6, 7))
print(select(-1, 1, 2, 3), select(2, mr()))
print(pcall(select, 0, 1))
local up = 0
local function bump() up = up + 1 return up end
print(bump() + bump() * 10)
local function deep(n) if n == 0 then return 0 end return 1 + deep(n - 1) end
print(deep(5000))
print(pcall(function() local function inf() return 1 + inf() end return inf() end) == false)
