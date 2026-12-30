# recapi for Swift

The recapi client for Swift 6: iOS 15+, macOS 12+, tvOS, watchOS and Linux
servers (Vapor, Hummingbird). Foundation only (URLSession, JSONEncoder): it adds
no dependency to an app. It keeps each user's decayed history, attributes
clicks to the recommendation that showed the item, restores a user's stored
history from recapi, and falls back to popular items when recapi can't answer
in time. It passes recapi's shared test vectors, like the other libraries.

Tracked events go out in the background: within 2 s (`flushInterval:`), a
full batch of 1,000 at once, retried 3 times with backoff (Retry-After
honoured) and kept through an outage (the sender then waits up to a minute;
the oldest go once 10,000 wait). Call `await recapi.close()` when a server
shuts down, and `try await recapi.flush()` when an app goes to the background
(iOS may suspend it before the next send).

On `https://api.recapi.io`, allow outbound HTTPS to `api-a.recapi.io` and
`api-b.recapi.io` as well. The first call goes through the shared gateway, and
its answer names the servers that handle your key. The client opens a
connection to them in the background. Its next recommendations, popular lists
and events then go straight to them. No call waits for this. After 15 seconds
without a call, the next one takes the gateway again. If a server is
unavailable, the client can retry through the gateway within the original
timeout. If your firewall blocks the two addresses, calls keep going through
the gateway. Custom API URLs keep their original destination.

## Install

Add the package from its public git repository (production releases push
each version there, and the Swift Package Index lists it) to your
`Package.swift`:

```swift
dependencies: [.package(url: "https://github.com/Blushedface/recapi-swift.git", from: "0.1.26")],
targets: [.target(name: "App", dependencies: [.product(name: "Recapi", package: "recapi-swift")])]
```

In Xcode: File > Add Package Dependencies, and paste the same URL.

On a Linux server, the library imports FoundationNetworking, which needs
libcurl at run time even with `--static-swift-stdlib`: in Vapor's standard
Dockerfile, uncomment `libcurl4` in the run image, or the server won't start.

Without access to GitHub, recapi's API serves the same package as a zip (the
dashboard's Set up page shows the URL with your address). Unzip it into your
project:

```sh
curl -fLo recapi-swift.zip https://api.<your-domain>/sdk/swift/recapi-swift-0.1.26.zip
unzip -o recapi-swift.zip -d Vendor/Recapi
```

then use `.package(path: "Vendor/Recapi")` and `package: "Recapi"` above (in
Xcode: Add Local). Neither copy has the tests: they run from recapi's
repository.

## Use

```swift
import Recapi

let recapi = try RecapiClient(apiKey: "rk_sec_...", baseURL: "https://api.recapi.io")

// A visitor who is not logged in keeps one id: in Vapor's session (with its sessions
// middleware), in an app its UserDefaults. userID is nil until they log in.
if req.session.data["recapi_anon"] == nil { req.session.data["recapi_anon"] = UUID().uuidString }
let anonID = req.session.data["recapi_anon"]

// An interaction: Level.view, .wishlist, .cart, .purchase, .reject, or -10...10.
try recapi.track(itemID: "trail-shoe", level: Level.view, userID: "user-7", anonID: anonID)

// Recommendations; a fallback list (recapi down, a limit reached, a refused key) has no id.
let list = try await recapi.recommend(RecommendRequest(userID: "user-7", anonID: anonID, count: 4))
for item in list.items { print(item.itemID, item.metadata?["name"] ?? .null, item.why ?? "") }

// At login: the visitor's history and shown items become the user's. The user's
// first restore from recapi then leaves that visitor's browsing out, so it doesn't count twice.
try recapi.identify(anonID: "visitor-1", userID: "user-7")

let popular = try await recapi.popular(count: 10, tagsAny: ["shoes"])
// Your products, 1,000 per request: a name and url show each in a list.
_ = try await recapi.upsertItems([CatalogItem(itemID: "trail-shoe", tags: ["shoes"], metadata: ["name": .string("Trail shoe"),
    "url": .string("https://shop.example/p/trail"), "picture": .string("https://shop.example/trail.jpg"), "price": .number(89), "currency": .string("EUR")])])
try await recapi.deleteUser("user-7")

// At exit: sends what is queued, one try.
await recapi.close()
```

On `RecommendRequest` or each `RecommendList`, set `variety` to favor items with different tags
and `discovery` to give less-seen items a chance. Each accepts 0 to 1 for this call.
Omit either to keep its saved setting. For example, 0.75 variety and 0 discovery can mix
shoes and socks without reserving space for new arrivals.

A purchase may carry `value` (what the buyer paid for the line, a `Double`) and
`currency` (ISO 4217, such as `"EUR"`), kept for the sales figure of a lift test;
a negative or non-finite value, or a currency without a value or not of three
letters, throws `invalid_argument`.

`contextItemID` names the product page a visitor without an id (no cookie consent) came from; it is sent only on such events.

`upsertItems(items, merge: true)` changes only the fields each item sets and
keeps the others' stored values (a tags-only sync keeps the title and
metadata), and merges `metadata` key by key: keys sent are set, the others
kept, and a key set to `.null` is removed (`metadata: ["old_price": .null]`;
`metadata: nil` sends no metadata, so it keeps them all). To clear another
field or all the metadata, replace the item. A bad item doesn't keep the
others out: once every request is sent, `upsertItems` throws an
`invalid_request` `RecapiError` whose `upserted` counts the stored items and
whose `rejected` lists the refused ones (`index` in your list, `error`).

### Several rows in one call

A page with several rows asks them in one call, billed as one recommendation;
an item appears on one row only unless `allowRepeats: true`. Each list fails and
falls back as `recommend` does, row by row:

```swift
let rows = try await recapi.recommendLists(userID: "user-7", lists: [
    RecommendList(placement: "product", count: 4, contextItemID: "trail-shoe"),
    RecommendList(placement: "cart", count: 6, tagsAny: ["accessories"]),
])  // one Recommendations per list, in order
```

The home page's second row, the products the visitor opened and has not bought, is the built-in
placement `Placement.recentlyViewed`: ask it after the first row, with nothing to set in the dashboard
(`Placement.boughtTogether` is the product page's second row).

```swift
let rows = try await recapi.recommendLists(userID: "user-7", lists: [
    RecommendList(placement: "home", count: 4),
    RecommendList(placement: Placement.recentlyViewed, count: 4),
])
```

Every failure is a `RecapiError` with the API's `code` (`invalid_request`,
`rate_limited`, `quota_exceeded`...) or a client one (`network`, `timeout`,
`invalid_response`, `http_error`, `invalid_argument`), `status`, `retryAfter`
and `isRetryable`. `recommend` and `popular` still throw on a bad request (400,
404, 413, other 3xx/4xx) or a reply that isn't the API's. An outage, a limit or
a refused key can start on a live site with no deploy, so they answer with a
list instead: on a network error, timeout, 5xx or 429 `recommend` returns popular
items (`fallback`, no id), or no item when those fail too; on a 401 or 403 no
item at once; `popular` returns an empty list on all of these. Hide the slot.
Each prints a `recapi: ...` line on stderr, at most one a minute for each error
code. A page often takes a product id from a visitor's URL, so an id the API would
refuse (1-256 bytes of UTF-8, no control character) doesn't throw either: such a
`contextItemID` isn't sent, and `recommend` answers with the same popular list and
line, with no recommendation request; `track` with such an `itemID` drops that
event alone, with one line a minute. `track` still throws on a bad level, user,
visitor or recommendation id, value or currency. Events lost for good (a refused batch, rejected events, a
full queue) print one `recapi: ...` line on stderr, from the background sender
as well as `flush()` and `close()`, at most one a minute for each error code and
for rejected events, so a revoked key on a busy server doesn't flood the log;
events that can still be sent print nothing. A secret key restores a user's stored history; an app on a
device uses a public key (`rk_pub_...`), sent in the URL on GETs only.

`store:` takes any `RecapiStore` (get, set, delete strings): the default keeps
10,000 users in memory; a server with several processes passes a shared one
(Redis...), which should expire entries about 30 days after their last write,
or a Redis keeps them for ever. The stored JSON is the other server libraries', so they can share it.

`own: true` marks every event and list as the shop's own, such as a staff member's test order
([what it leaves out](https://recapi.io/docs/concepts#cookie-banners)).

**In an app**, pass a `FileStore()`: iOS ends apps in the background, and an
app's public key can't restore a visitor's history from recapi, so with the
in-memory default every launch would start with popular lists and forget the
recommendations the visitor was shown. `FileStore` keeps each visitor's state
in a small file in Application Support/recapi (another folder:
`FileStore(directory:)`), written on a background queue; `flush()` and
`close()` wait for it. Plain files: no UserDefaults, nothing to declare in
the app's privacy manifest.

```swift
let recapi = try RecapiClient(apiKey: "rk_pub_...", baseURL: "https://api.recapi.io", store: FileStore())
```

### Recommendations for a newsletter

Use a secret key on your server. Keep that key out of mobile apps. Recapi
uses each user's stored history. Iteration waits for the job to complete
and fetches one page at a time.

```swift
let job = try await recapi.recommendBatch(userIDs: ["customer_1", "customer_2"], placement: "newsletter", count: 4)
for try await row in job where row.status == "ready" {
    print(row.userID, row.recommendationID ?? "", row.items.map(\.itemID))
}
```

Save `job.id` to reopen the job with `try recapi.getBatch(id)`. Iteration
starts at the first page. Use `try await job.cancel()` to cancel the job.

## Errors and troubleshooting

`recommend` and `popular` answer an outage, a limit or a refused key (401, 403)
with popular items or an empty list and a `recapi: ...` line on stderr; a bad
request or argument throws a `RecapiError` (`code`, `status`, `isRetryable`).
An API error's `docsURL` is its section of the errors page (nil from older servers).

- [Errors](https://recapi.io/docs/errors): each error code, its cause and fix.
- [Troubleshooting](https://recapi.io/docs/troubleshooting): no lists yet,
  empty lists, only popular items, key errors.

## Development

`./test.sh [filter]` builds with warnings as errors and runs the XCTest suite
(the shared vectors, wire-format tests), ~3 s once built. `scripts/swift.sh`
uses a local Swift 6, else fetches swift.org's toolchain once into
`~/.cache/recapi`. `make test` runs it.
