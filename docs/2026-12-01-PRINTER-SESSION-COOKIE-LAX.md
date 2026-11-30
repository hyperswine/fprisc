# Printer dashboard: the session cookie is SameSite=Lax

1 December 2026.

## The fault

Following a link to the dashboard from another website showed the sign-in page
to someone who was signed in. Loading the address again went straight in.

The session cookie was `SameSite=Strict`. A browser withholds a Strict cookie
on a navigation that starts on another site, so the gateway saw a request for
`/` with no cookie and served the sign-in page. The session was still valid on
the server. A direct visit (typed address, bookmark, reload) sends the cookie.

## The change

- `print_room_session` is now `SameSite=Lax`. A cross-site top-level GET
  carries it; cross-site background requests (scripts, images, fetches,
  websockets) still do not.
- `print_room_challenge`, the one-minute login binding, stays `Strict`.
- The signed-in page at `/` re-issues the session cookie, so a cookie that an
  older build set as Strict is replaced on the next direct visit without a new
  sign-in. The browser's copy may then outlive the server's 30-day session;
  the server's expiry is the one that counts.

## The cross-site gate

The gateway also refused, with 403, every request a browser labels
`Sec-Fetch-Site: cross-site`. A link followed from another website in a browser
that sends that header was therefore refused outright; the sign-in page was
what arrived when the header was absent or `none` and the Strict cookie was
withheld (links opened from other apps are the usual case).

A cross-site request is now let through when it is a page visit:
`Sec-Fetch-Mode: navigate` and `Sec-Fetch-Dest: document`. Everything else
cross-site is refused as before.

## Why this keeps the protections

- A request whose `Origin` is present and not the gateway's own is refused,
  page visit or not. Browsers name the Origin on a cross-site POST, so a
  cross-site form post is still refused; POST handlers also require the Origin.
- The only state-changing paths are the auth POSTs and the websocket. A
  websocket handshake is not a `navigate` request and carries its Origin.
- A GET changes nothing. A cross-site page visit can show the dashboard to the
  person who is signed in; the page forbids framing (`X-Frame-Options: DENY`).

## Not checked

Not checked in a browser with a real sign-in from a cross-site link.
