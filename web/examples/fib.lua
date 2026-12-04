-- Recursive Fibonacci: watch the call depth grow and shrink.
local function fib(n)
  if n < 2 then return n end
  return fib(n - 1) + fib(n - 2)
end
print(fib(7))
