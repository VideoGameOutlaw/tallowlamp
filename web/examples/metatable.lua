-- Vectors with __add, __index and __tostring.
local V = {}
V.__index = V
V.__add = function(a, b) return V.new(a.x + b.x, a.y + b.y) end
V.__tostring = function(v) return "(" .. v.x .. ", " .. v.y .. ")" end
function V.new(x, y) return setmetatable({x = x, y = y}, V) end
function V:len2() return self.x * self.x + self.y * self.y end
local s = V.new(1, 2) + V.new(3, 4)
print(tostring(s), s:len2())
