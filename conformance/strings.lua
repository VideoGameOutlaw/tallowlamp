-- String library basics.
local s = "Hello, World"
print(#s, s:len(), s:sub(1, 5), s:sub(-5), s:sub(-100, 3), s:sub(5, 2), s:sub(0), s:sub(8, 100))
print(s:upper(), s:lower(), s:reverse(), s:rep(2, "|"), ("x"):rep(0), ("ab"):rep(3))
print(s:byte(1), s:byte(-1), s:byte(1, 3), string.char(72, 105), s:byte(100))
print(("%d items"):format(5), tostring(12):len(), #"\0a\0", "a\0b" == "a\0b", "\65\066\x43\u{48}\z
      I")
print("tab\tnew\\line", 'single "q"', [[long
string]], [==[with ]] inside]==])
print("abc" < "abd", "Z" < "a", "" < "a", "abc" < "ab", "a\0b" < "a\0c")
print(table.concat({1, 2, "three", 4.5}, ", "), table.concat({}, "x"), table.concat({"a", "b", "c"}, "-", 2, 3))
print(string.format("%q", "line1\nline2\t\0zero\"quote\\"), string.format("%q", 1/3), string.format("%q", 42), string.format("%q", math.mininteger))
print(string.format("[%5s][%-5s][%.2s][%5.1s]", "ab", "ab", "abcdef", "xyz"))
print(string.format("[%5d][%-5d][%05d][%+d][% d][%.3d][%x][%X][%#x][%o][%#o][%c]", 42, 42, 42, 42, 42, 7, 255, 255, 255, 8, 8, 65))
print(string.format("[%10.3f][%-10.2e][%+.3g][%#.0f][%010.2f][%G][%g][%g][%g]", 3.14159, 12345.678, 0.0001234, 3.0, -2.5, 1e-10, 100000, 1000000, 1e-5))
print(string.format("%s %s %s", nil, true, {} ~= nil), string.format("%5.1f%%", 99.44), string.format("%.20f", 0.1))
print(pcall(string.format, "%d", 1.5))
print(pcall(string.format, "%y", 1))
print(pcall(string.rep))
print(("x"):rep(3, ""), select("#", ("abc"):byte(1, -1)), string.len(123))
print(tostring(true), tostring(12.0), tostring(-0.0), 1e300 * 1e10, -1e300 * 1e10)
local parts = {}
for i = 1, 10 do parts[#parts + 1] = i .. "" end
print(table.concat(parts))
print(("abc"):upper():lower():len())
print(string.pack("i4", 100):byte(1, -1))
print(string.unpack("i4", string.pack("i4", -2)), string.packsize("i4i8"), string.unpack("<h>h", "\1\0\0\1"))
print(string.unpack("z", "hello\0rest"), string.unpack("s1", "\3abc"), #string.pack("d", 1.5), string.unpack("d", string.pack("d", 1.5)))
print(string.pack(">I2", 258):byte(1, -1))
print(string.format("%q", "cr\rlf\n\0001\127"))
for _, f in ipairs({"%+x", "%#d", "%05s", "% c", "%.3c", "%#i", "%-+5d|", "%#o", "%+.3e", "%1.2.3f", "%123d", "%5.123f", "%0-5d|", "%05.1s"}) do
  print(f, pcall(string.format, f, 10))
end
print(pcall(string.format, "%d"))
print(pcall(string.format, "%s %s", 1))
print(pcall(string.format, "%"))
print(pcall(string.format, "%", 1))
print(pcall(string.format, "%10", 1))
print(pcall(string.format, "%-099999999999999999999d", 1))
print(#string.format("%5s", ("x"):rep(150)), #string.format("%.99s", ("x"):rep(150)), #string.format("%-5s", ("x"):rep(150)))
-- escape errors show the string read so far; \u{} must not wrap around past 31 bits
for _, src in ipairs({"x = '\\q'", "x = 'ab\\n\\300'", "x = '\\u{110000000}'", "x = '\\u{7FFFFFFF}'", "x = '\\xg'", "x = '\\x4g'", "x = '\\u{}'", "x = '\\u12'", "x = '\\u{12'", "x = 'abc\\", "x = 'abc\\\n"}) do
  local f, e = load(src) print(f and "loaded" or e)
end
print(#load("return '\\u{7FFFFFFF}'")(), load("return '\\u{10FFFF}'")():byte(1, -1))
