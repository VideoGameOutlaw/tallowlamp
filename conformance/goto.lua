-- goto, labels, break, nested loops, scoping with closures.
for i = 1, 3 do
  for j = 1, 3 do
    if j == 2 then goto continue end
    io.write(i, j, " ")
    ::continue::
  end
end
print()
local i = 1
::top::
if i <= 3 then io.write("i", i, " ") i = i + 1 goto top end
print()
local fs = {}
do
  local k = 1
  ::again::
  local captured = k
  fs[#fs + 1] = function() return captured end
  k = k + 1
  if k <= 3 then goto again end
end
print(fs[1](), fs[2](), fs[3]())
for a = 1, 3 do
  while true do
    if a == 2 then break end
    io.write("w", a, " ")
    break
  end
end
print()
local n = 0
repeat n = n + 1 if n == 2 then goto skip end io.write(n, " ") ::skip:: until n >= 4
print()
print(load("goto nowhere"))
print(load("do local x ::l1:: end goto l1"))
print(load("goto f; local x; ::f:: print(x)"))
print(load("::a:: ::a::"))
print(load("break"))
do goto finish; local z = 1; ::finish:: end
print("after finish")
local out = {}
for x = 1, 2 do
  for y = 1, 2 do
    if y == 2 then goto next_x end
    out[#out + 1] = x .. y
  end
  ::next_x::
end
print(table.concat(out, ","))
local closures = {}
for idx = 1, 4 do
  if idx % 2 == 0 then goto cont end
  closures[#closures + 1] = function() return idx end
  ::cont::
end
print(closures[1](), closures[2]())
