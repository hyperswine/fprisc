# Sol: a layered module importing above its own layer is refused, as natively.
L = use "lib/low".
>! print (L.low 1).
