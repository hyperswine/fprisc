# Compile-only caller model for sol/lib/auth's record updates.
Audit = use "sol/lib/auth".
probe model = Audit.doLogin "test" model.
> probe {user = Persistent "", pendu = "", pendp = "", note = ""}.
