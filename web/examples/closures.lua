-- Each loop iteration gets a fresh 'i'; the closure keeps it after the loop.
local fns = {}
for i = 1, 3 do
  fns[i] = function() return i * 10 end
end
for _, f in ipairs(fns) do print(f()) end
