# Typed read APIs, 14 December 2026

Implementation note for [the HTTP proposal](2026-12-12-TYPED-HTTP-APIS-PLAN.md).
Use this compiler and its standard library together. Writes, a client and costs came on
24 December: [Typed HTTP APIs](2026-12-24-TYPED-WRITE-APIS.md). `Api.read` with `@T.codec`
is the newer form of `Api.get`: the types describe the arguments and the answer.

1. Declare `Page = Refine (n : Int | n >= 1).` The decoder in `@Page`
   checks the base wire value first and then evaluates the predicate.
   A refusal returns Err. The same check runs inside constructor codecs.
   Numeric query strings use the existing checked decimal decoder.
2. Build a parameter with `Api.field "query" "page" "integer" "n >= 1" (Some "1") @Page`.
   Use `Api.pair` to combine parameters. An endpoint made by `Api.get`
   binds a path template, description, decoder, result name, output codec
   and pure function of arguments and the projected view. None gives 404.
3. Pass `Live.WithReads (Api.handlers routes)` to `Live.options` with the usual
   server config and app. A valid data request gets a single
   anonymous projection from the model owner with a 10 second bound.
   The connection actor executes the endpoint. Ordinary prefix handlers
   remain available. A failed snapshot returns 503.
4. GET /api/v1/ lists the routes. The same list generates scheme.json
   and openapi.json. The OpenAPI export describes parameters and statuses.
   Output names and human-readable constraints are supplied by the author.

Run tests/base/refinedcodec.fpr with both fpr run and fpr sol. For an
integration test, use the video platform's tests/readapi.fpr and
tests/serve.fpr with FPR_HOME pointing at the matching checkout.
