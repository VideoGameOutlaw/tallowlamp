-- Binary trees (Computer Language Benchmarks Game): allocation and garbage collection.
local function bottomUp(d)
  if d == 0 then return {} end
  d = d - 1
  return {bottomUp(d), bottomUp(d)}
end
local function check(t)
  if t[1] then return 1 + check(t[1]) + check(t[2]) end
  return 1
end
local N = tonumber(arg and arg[1]) or 14
local maxDepth = math.max(6, N)
local stretch = maxDepth + 1
print("stretch tree of depth " .. stretch .. "\t check: " .. check(bottomUp(stretch)))
local long = bottomUp(maxDepth)
for d = 4, maxDepth, 2 do
  local iters = 1 << (maxDepth - d + 4)
  local c = 0
  for _ = 1, iters do c = c + check(bottomUp(d)) end
  print(iters .. "\t trees of depth " .. d .. "\t check: " .. c)
end
print("long lived tree of depth " .. maxDepth .. "\t check: " .. check(long))
