-- String building: concatenation, table.concat, string.format, gsub and patterns.
local N = tonumber(arg and arg[1]) or 200000
local parts = {}
for i = 1, N do parts[#parts + 1] = string.format("%d:%x", i, i * 7) end
local s = table.concat(parts, ",")
local count = 0
for a, b in s:gmatch("(%d+):(%x+)") do count = count + 1 end
local r = s:sub(1, 100000):gsub("%d", "#")
local acc = ""
for i = 1, 2000 do acc = acc .. (i % 10) end
print(#s, count, #r, #acc)
