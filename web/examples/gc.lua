-- Cycles that reference counting alone could not free.
local weak = setmetatable({}, {__mode = "k"})
for i = 1, 3 do
  local a, b = {}, {}
  a.other, b.other = b, a
  weak[a] = i
end
collectgarbage()
local n = 0
for _ in pairs(weak) do n = n + 1 end
print("weak entries left:", n)
