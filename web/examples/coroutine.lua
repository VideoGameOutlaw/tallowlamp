-- A generator built from a coroutine.
local gen = coroutine.wrap(function()
  for i = 1, 4 do coroutine.yield(i * i) end
end)
for _ = 1, 4 do print(gen()) end
