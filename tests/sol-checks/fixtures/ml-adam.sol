M = use "../../../sol/lib/ml".
x = M.fromList [3,2] [1f,2f,3f,-1f,-1f,1f].
y = M.fromList [3,1] [1f,0f,0.5f].
w = M.fromList [2,4] [0.1f,-0.3f,0.2f,0.7f,0.4f,0.1f,-0.6f,0.3f].
b = M.vector [0.05f,-0.15f,0.25f,0.35f].
v = M.fromList [4,1] [-0.2f,0.4f,0.5f,0.2f].
c = M.vector [0.1f].
# Frozen reference values for all four parameter groups, rounded to 7
# decimal places. Repeat training from the same immutable inputs to check
# that no optimizer state leaks from one fit to the next.
near pair =
  (got,want) = pair;
  got - want < 0.00001f and want - got < 0.00001f.
trial op steps expected =
  (a,d,e,f) = M.trainAdam op steps 0.01f x y w b v c;
  values = M.toList a + M.toList d + M.toList e + M.toList f;
  if List.len values == 17 and List.all near (List.zip values expected)
  then Unit else error "Adam mismatch {op} {steps}".
>! _ = trial 1 1 [0.09f,-0.3099999f,0.19f,0.69f,
       0.39f,0.1099999f,-0.59f,0.3099999f,
       0.04f,-0.14f,0.24f,0.34f,
       -0.19f,0.4099999f,0.49f,0.19f,
       0.09f];
   _ = trial 1 10 [0.0004456f,-0.3981973f,0.1036544f,0.6060172f,
       0.3028634f,0.1981973f,-0.5036544f,0.3972456f,
       -0.0467343f,-0.0518026f,0.1536544f,0.2846195f,
       -0.1021074f,0.5002494f,0.404617f,0.1141926f,
       0.1147827f];
   _ = trial 2 10 [0.1973732f,-0.2330522f,0.2995996f,0.6003429f,
       0.3039814f,0.1990233f,-0.5019357f,0.3984313f,
       -0.0425858f,-0.0521489f,0.3477681f,0.4478367f,
       -0.104969f,0.501352f,0.4027038f,0.2965312f,
       0.1956344f];
   print "Adam PASS".
