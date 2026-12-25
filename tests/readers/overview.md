FP-RISC in one page (the context given under condition C1).

- A program is a list of definitions. Every definition and every type
  signature ends with a period: `double x = x * 2.` and `double : Int -> Int .`
- `main` is where a program starts. `print v` writes a value and a newline.
- Inside a definition, `name = value;` binds a name for the rest of it; the
  last expression is the result and takes the period.
- A function is applied by writing its arguments after it: `add 1 2`.
  A function value is written `fn x -> x + 1`.
- `"text {expr}"` puts the value of `expr` into a string. There is no `+` on
  strings.
- `case v of A -> x | B -> y` chooses by shape; arms are separated by `|` and
  must cover every shape. `if c then a else b` needs both branches.
- A new type is `Name = Type (A Int | B).` Lists are `[1, 2, 3]`, `x :: rest`
  and `[]`; `xs ! i` reads element i, counted from 0.
- A signature may state what an argument must satisfy:
  `small : (n : Int | n < 10) -> Int .` A call the compiler can see breaking
  it is refused. Division needs a divisor that is not zero, and an index must
  be inside the list.
- A linear value, such as a `Vector.Lin` vector, must be used exactly once;
  `Vector.Lin.free v` is the use that ends it.
