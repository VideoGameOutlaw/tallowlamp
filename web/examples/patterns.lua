-- Lua patterns: captures, gsub with a function, %b.
local s = "key=value; n=42"
for k, v in s:gmatch("(%w+)=(%w+)") do print(k, v) end
print(("hello world"):gsub("%w+", function(w) return w:upper() end))
print(("f(a(b)c)"):match("%b()"))
