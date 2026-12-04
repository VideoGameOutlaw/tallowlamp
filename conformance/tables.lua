-- Tables: constructors, length, next/pairs, table library, sort.
local t = {10, 20, 30, nil}
print(#t, #{}, #{1, 2, 3}, #{n = 1}, #{1, 2, nil, 4})
local u = {}
for i = 1, 10 do u[i] = i * i end
print(#u, u[10], u[11])
u[#u + 1] = "x" print(#u)
u[#u] = nil print(#u)
local keys = {}
for k in pairs({a = 1, b = 2, c = 3, 1, 2}) do keys[#keys + 1] = tostring(k) end
table.sort(keys) print(table.concat(keys, " "))
local m = {x = 1, y = 2, z = 3}
for k, v in pairs(m) do m[k] = v * 10 end
print(m.x, m.y, m.z)
for k in pairs(m) do m[k] = nil end
print(next(m))
local cnt = 0
local big = {}
for i = 1, 100 do big["k" .. i] = i end
for k, v in pairs(big) do if v % 2 == 0 then big[k] = nil end cnt = cnt + 1 end
local left = 0 for _ in pairs(big) do left = left + 1 end
print(cnt, left)
local a = {5, 2, 8, 1, 9, 3}
table.sort(a) print(table.concat(a, ","))
table.sort(a, function(x, y) return x > y end) print(table.concat(a, ","))
local words = {"banana", "apple", "Cherry", "date"}
table.sort(words) print(table.concat(words, " "))
local recs = {}
for i = 1, 30 do recs[i] = {k = (i * 7) % 5, id = i} end
table.sort(recs, function(p, q) return p.k < q.k end)
local ids = {} for i, r in ipairs(recs) do ids[i] = r.id end print(table.concat(ids, " "))
print(pcall(table.sort, {3, 1, "x"}))
local ins = {1, 2, 3}
table.insert(ins, 4) table.insert(ins, 1, 0) table.insert(ins, 3, 1.5)
print(table.concat(ins, " "), table.remove(ins), table.remove(ins, 1), table.concat(ins, " "))
print(pcall(table.insert, {1}, 5, 2))
print(table.remove({}), #ins, table.unpack({1, 2, 3}), table.unpack({1, 2, 3}, 2), table.unpack({1, 2}, 1, 4))
local p = table.pack(1, nil, 3) print(p.n, p[1], p[2], p[3])
print(table.concat(table.move({1, 2, 3, 4, 5}, 2, 4, 1), ","), table.concat(table.move({1, 2, 3}, 1, 3, 3, {}), ",", 3, 5))
local nested = {a = {b = {c = "deep"}}}
print(nested.a.b.c, nested["a"]["b"].c, rawlen({1, 2}), rawequal(t, t), rawget({5}, 1))
local fk = {}
fk[1.0] = "one" fk[2] = "two" fk[2^53] = "big"
print(fk[1], fk[2.0], fk[2^53 | 0], math.type(next({[3.0] = true})))
print(pcall(function() local x = {} x[nil] = 1 end))
print(pcall(function() local x = {} x[0/0] = 1 end))
print(({})[nil], ({})[0/0])
local s = {}
for i = 1, 5 do s[i] = i end
for i = 1, 5 do s[i] = nil end
print(#s, next(s))
local holes = {} holes[1] = 1 holes[2] = 2 holes[4] = 4
print(#holes == 2 or #holes == 4)
local vals = {n = 0}
for i = 1, 300 do vals[#vals + 1] = i end
print(#vals, vals[300], select("#", table.unpack(vals)))
print(pcall(table.concat, {1, {}, 3}))
print(pcall(table.concat, {1, 2, 3}, ",", 2, 5))
print(pcall(table.concat, {1, true}))
