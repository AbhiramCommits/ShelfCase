# ShelfCase

An iPhone app for a collection of cards, figures and vinyl: photograph an item, grade it, follow its price, and trade
with other collectors. It works without a connection and syncs later with a TypeScript and PostgreSQL API.

Runs on iOS 17 or later, with Node 22 and PostgreSQL 16. Tested in the simulator and on an iPhone 15 with iOS 27.2.

| Collection | Add an item | Item | Offline, two changes queued |
|---|---|---|---|
| ![Collection](docs/screenshots/collection.png) | ![Add an item](docs/screenshots/add-item.png) | ![Item with price history](docs/screenshots/item.png) | ![Offline](docs/screenshots/offline.png) |

| Portfolio | Propose a swap | Trades |
|---|---|---|
| ![Portfolio](docs/screenshots/portfolio.png) | ![Propose a swap](docs/screenshots/propose-trade.png) | ![Trades](docs/screenshots/trades.png) |

The pictures were taken by the UI tests in CI, with demo data.

## How sync works

Every change is saved on the phone first and put in a queue. A sync sends the queue, then asks the server for
everything that changed since the last time.

- **Nothing twice:** the phone picks each item's id and keeps one idempotency key per queued change, so a repeated
  request finds the existing row.
- **Nothing lost:** when an answer arrives, the item only counts as synced if it still matches what was sent. An edit
  made in the meantime stays in the queue.
- **Nothing skipped:** the server's change feed has its own sequence number and stops before changes that are still
  being written.
- **Conflicts:** when two phones changed the same item, the newer edit wins for notes and condition. For everything else
  the server's copy stays. Both versions are kept and listed on the Diagnostics screen.

The app syncs when it opens, after each change, and when the network returns. If the server does not answer, it tries
again after 1 second, then waits longer each time, up to a minute.

## Results

**Bad networks.** Two simulated phones of the same person create, edit and delete items for a minute while macOS slows,
delays and drops the packets to the real API. The values are those of Apple's Network Link Conditioner. At the end, a
third phone downloads everything, and all three are compared with what was last typed.
([files](results/networks), `scripts/bad-networks.sh`)

| Network | Down / up | Extra delay, down / up | Packets dropped | Syncs | Sync time, median / p95 | Lost or wrong items |
|---|---:|---:|---:|---:|---:|---:|
| 3G | 780 / 330 kbit/s | 100 / 100 ms | 0 | 230 | 0.2 / 0.5 s | 0 of 25 |
| Edge | 240 / 200 kbit/s | 400 / 440 ms | 0 | 52 | 1.8 / 3.7 s | 0 of 25 |
| Very bad | 1 / 1 Mbit/s | 500 / 500 ms | 10% | 29 | 4.1 / 10.0 s | 0 of 25 |
| Very bad, and gone for 8 of every 16 s | 1 / 1 Mbit/s | 500 / 500 ms | 10 to 100% | 11 | 30.4 / 79.1 s | 0 of 22 |

One run each. In the last one the app had to resend 10 times, and a single sync could take more than a minute.

**Defects found and fixed.** Same seeded scenarios before and after the fix, 100 runs each (`scripts/repro.sh`):

| | Before | After |
|---|---:|---:|
| Runs where a lost reply created a duplicate | 39 | 0 |
| Deletes that never reached the phone (of 200) | 200 | 0 |

Using the app and testing sync turned up more: five cases where an edit disappeared, changes the feed skipped, and an
API that let any user edit anyone's items. [docs/DEBUGGING.md](docs/DEBUGGING.md) explains each one.

**On a real iPhone.** I used the app on an iPhone 15, with the API on my Mac over Wi-Fi: took photos with the camera, added, edited
and deleted items, and accepted a trade. Then I added one item and edited another in airplane mode, closed the app and opened it again.
Both changes were still queued. When Wi-Fi came back, each arrived once, and phone and server both had 50 items.

It showed two problems the simulator had hidden, because the simulator has no camera. Both are fixed:

| | Before | After |
|---|---|---|
| Photo of a deleted item | Stayed on the phone for good | Removed the next time the app opens |
| Size of a photo | 1.9 and 2.4 MB, 12 megapixels, loaded whole for every tile | 0.7 MB, 3 megapixels, with small copies for the tiles |

## What is tested

| | |
|---|---|
| Sync engine | 58 tests, and 200 random offline and online cycles that must end with both sides equal |
| Server | 87 tests against PostgreSQL |
| App | 15 unit tests, also run on the iPhone, and 7 UI tests in the simulator against the real API: add an item with a photo, edit offline and restart, lose a reply, delete, price history, propose a trade, accept a trade |

CI runs all of it on every pull request.

**Not tested:** push notifications and TestFlight, which need a paid Apple Developer account, and any iPhone other than that one.

## Run it

```bash
docker compose up -d                       # PostgreSQL on port 55432
cd server && cp .env.example .env && npm ci
npm run migrate && npm run seed && npm run dev

cd apps/ios && xcodegen generate && open ShelfCase.xcodeproj      # needs Xcode 16
```

The app signs in as `dev-alice` on `http://localhost:4000`.

On a real iPhone, with a free Apple account signed in to Xcode, Developer Mode on, and the phone on the Mac's Wi-Fi:

```bash
xcrun devicectl list devices               # shows the phone's UDID
DEVELOPMENT_TEAM=<team id> BUNDLE_ID=<an id of your own> ./scripts/iphone.sh <udid>
```

The first time, trust yourself under Settings > General > VPN & Device Management, then allow local network access. While the API
runs, anyone on the same Wi-Fi can use it with the development tokens.

```bash
./scripts/swift-test.sh                    # sync engine, works without Xcode
cd server && npm test                      # server
DATABASE_URL=postgres://shelfcase:shelfcase@localhost:55432/shelfcase ./scripts/ui-tests.sh "iPhone 16"
```

`scripts/bad-networks.sh` changes the Mac's firewall rules while it runs, so use a spare Mac or CI.

## Limitations

- Photos stay on the phone that took them. Only the item's data syncs.
- Sign-in is three fixed development tokens. Real use needs accounts.
- If you delete an item that another phone has just changed, the item comes back.
- If two phones change the title at the same time, the one that syncs first wins, even if the other edit is newer.
- The server does not send push notifications yet ([planned format](docs/APNS.md)).

## What I learned

- My sync looked finished because its tests only covered one change at a time. The bugs were in the overlaps: an edit
  during an upload, a delete before the first upload, a reply that never came.
- A growing number is not a safe cursor. Change 11 can be committed before change 10, and a phone that has seen 11
  never asks for 10 again.
- An "it synced" flag should mean "what I sent is still what I have", not "the server answered".
- The simulator has no camera, so my tests only ever saw small pictures. The first real photo was 12 megapixels, and deleting its
  item left it on the phone. The function to delete a photo existed, but nothing called it.
- My tests had passed on an app nobody had used. Going through it the way a person would showed that wishlists were never
  sent to the server, prices had to be typed in cents, and the trade screen asked for a raw user id.
