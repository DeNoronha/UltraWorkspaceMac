# Deckhand bar apps (Android)

A tiny full-screen kiosk app for the Sanytron UltraBar X CoreBar (Android 10, 1424×280 landscape). It is a single `WebView` that shows one of Deckhand's live pages, carried in the app since 2.0 (see below). The CoreBar launcher shows one card per installed package, so the project is built as thirty product flavors, one per page, each with its own package, label and icon:

| flavor | applicationId | label | page |
|---|---|---|---|
| monitor | nl.denoronha.deckhand.monitor | Monitor | /monitor |
| claude | nl.denoronha.deckhand.claude | Claude | /claude |
| crypto | nl.denoronha.deckhand.crypto | Crypto | /crypto |
| weather | nl.denoronha.deckhand.weather | Weather | /weather (on the bar: Open-Meteo, and the rain radar from KNMI, `onbar/RainFeed.kt`) |
| music | nl.denoronha.deckhand.music | Music | /music |
| audiobooks | nl.denoronha.deckhand.audiobooks | Audiobooks | /audiobooks |
| calendar | nl.denoronha.deckhand.calendar | Calendar | /calendar |
| flights | nl.denoronha.deckhand.flights | Flights | /flights |
| sky | nl.denoronha.deckhand.sky | Sun & Moon | /sky |
| news | nl.denoronha.deckhand.news | Headlines | /news |
| verse | nl.denoronha.deckhand.verse | Verse | /verse |
| tasks | nl.denoronha.deckhand.tasks | Tasks | /tasks |
| haven | nl.denoronha.deckhand.haven | Haven | /haven |
| tide | nl.denoronha.deckhand.tide | Tide | /tide (on the bar: Rijkswaterstaat water levels, `onbar/TideFeed.kt`) |
| strava | nl.denoronha.deckhand.strava | Training | /strava |
| cask | nl.denoronha.deckhand.cask | Whisky Portfolio | /cask |
| schiphol | nl.denoronha.deckhand.schiphol | Schiphol | /schiphol |
| teletekst | nl.denoronha.deckhand.teletekst | Teletekst | /teletekst (on the bar: NOS Teletekst pages, `onbar/TeletekstFeed.kt`) |
| earth | nl.denoronha.deckhand.earth | Earth | /earth (on the bar: OpenSky aircraft, USGS earthquakes, CelesTrak satellites, `onbar/EarthFeed.kt`) |
| seo | nl.denoronha.deckhand.seo | SEO | /seo (from the Mac: site check, PageSpeed Insights, Search Console, `SiteFeed.swift`) |
| portfolio | nl.denoronha.deckhand.portfolio | Portfolio | /portfolio (from the Mac: Kraken balances, prices and candles, `KrakenFeed.swift`) |
| status | nl.denoronha.deckhand.status | Cloud Status | /status (on the bar: the official status pages of Microsoft, AWS, Google, Slack and Statuspage sites, `onbar/StatusFeed.kt`) |
| actions | nl.denoronha.deckhand.actions | GitHub Actions | /actions (from the Mac: your workflow runs with a read-only token, `ActionsFeed.swift`) |
| jira | nl.denoronha.deckhand.jira | Jira Board | /jira (from the Mac: one board's columns and cards with your Atlassian API token, `JiraFeed.swift`) |
| connection | nl.denoronha.deckhand.connection | Connection | /connection (from the Mac: the path to the internet hop by hop, a verdict, and an ASUS router, `ConnectionFeed.swift`) |
| chess | nl.denoronha.deckhand.chess | Chess | /chess (on the bar: Chess.com ratings, daily and recent games with the board, the puzzle of the day, `onbar/ChessFeed.kt` and `onbar/Chess.kt`; the Mac's `ChessFeed.swift` only for Home's tile and older bar apps) |
| teams | nl.denoronha.deckhand.teams | Teams | /teams (from the Mac: the next meetings from the Mac's calendars with Join, and a speed dial; taps open Teams on the Mac, `TeamsFeed.swift`) |
| walk | nl.denoronha.deckhand.walk | Walk | /walk (from the Mac: when the dog's next walk is due, the free gaps in the Mac's calendars and the rain from Open-Meteo; Going now / Back home are logged on the Mac, `WalkFeed.swift`) |
| screensaver | nl.denoronha.deckhand.screensaver | Deckhand Screensaver | no page of its own: the bar's screensaver (2.7), shows the pages named in `apps.screensaver` of the settings in turn; its manifest additions are in `app/src/screensaver/AndroidManifest.xml` |
| traffic | nl.denoronha.deckhand.traffic | Traffic | /traffic (from the Mac: its network traffic per host, service and app from `nettop`, `TrafficFeed.swift`) |
| books | nl.denoronha.deckhand.books | Books | /books (from the Mac: e-Boekhouden balances, results and open invoices with your API token, `BooksFeed.swift`) |
| climate | nl.denoronha.deckhand.climate | Climate | /climate (from the Mac: tado heating, read and set, and the Netatmo station, `ClimateFeed.swift`) |
| kiosk | nl.denoronha.deckhand.kiosk | Kiosk Browser | saved website URL (loaded directly on the CoreBar) |

The flavors are declared in `app/build.gradle.kts` (one dimension, `page`); each sets `applicationId`, the `app_name` string and `BuildConfig.PAGE`. All thirty share one version: `versionCode 20` / `versionName 2.9` in `app/build.gradle.kts`, which must move together with `AppModel.barAppsVersion` in the Mac app (the Apps page compares the bar's copy against it) and the `version` fields in `site/marketplace/registry.json`. The shared code lives in `src/main`; everything icon-related per flavor lives in `src/<flavor>/res/` and is generated (see below).

## Deckhand Home (`home/`)

A second module, `nl.denoronha.deckhand.home`, versioned on its own (`versionCode 9` / `versionName 1.8` in `home/build.gradle.kts`, mirrored by `AppModel.homeVersion` / `homeVersionCode` in the Mac app). It is a HOME + DEFAULT (and LAUNCHER) activity for the 1424×280 strip: clock and date, a status line that turns green while Deckhand's beacon (UDP 5320) is heard, one tile per installed LAUNCHER activity (Deckhand's seventeen first in their known order, then the rest by label; tap opens, long press opens App info), with Settings and the bar's own launcher (labelled UltraBar) as the last two tiles of the scrolling row (since Home 1.4; before that they were pinned on the right). Back does nothing on the home screen. Since 1.5 the Deckhand apps' tiles are live: while the beacon is heard Home asks the beacon's sender (only an http `base` on the sender's own private address is accepted; since 1.6 only from a beacon signed with the key Deckhand pushed, see *Trusting the Mac* below, and the request carries the key) for `GET /home/glance.json` once a minute, `{"apps": {"<page>": {"line", "tone"?, "badge"?, "temp"?}}}` (built by `BarPages.glance()` from what the feeds already hold, Monitor's CPU line added in `AppModel+Monitor`), and shows `line` under the name (coloured by `tone`: up, down, warn, live), `badge` as a red count on the icon and `temp` on the Weather icon; an answer older than five minutes is dropped. The Calendar icon is drawn by Home itself with today's weekday and date. Nothing else is loaded from the network. The Mac app installs it and switches the bar's home screen from Settings → Bar home screen (`cmd package set-home-activity nl.denoronha.deckhand.home/.HomeActivity`, and `com.ultrabar.launch/.ui.activity.MainActivity` to go back); the bar's own launcher keeps running underneath either way.

## Screensaver, knob and keys, plugin (since 2.7, Home 1.8; bar launcher 1.0.10)

- **Deckhand Screensaver** is the flavor `screensaver`. Only it carries the vendor's screensaver entries (`ULTRABAR_APP_TYPE=screensaver`, protocol, activity, preview picture `drawable-nodpi/screensaver_preview.png` from `tools/make-icons.swift`): the launcher takes an app marked like that off its app cards, so the page apps cannot be screensavers themselves. `MainActivity` shows `apps.screensaver.pages` one after the other, `apps.screensaver.seconds` each (default Weather, Sun & Moon, Verse; 60 s), and finishes on the action `com.ultrabar.screensaver.action.STOP`. Try it: `adb shell am start -n nl.denoronha.deckhand.screensaver/nl.denoronha.deckhand.monitor.MainActivity`, then the same with `-a com.ultrabar.screensaver.action.STOP`.
- **Knob and keys.** `home/…/PluginService.kt` is a plugin of the bar's launcher (the vendor's `ultrabarx-integration-sdk` 1.1.1 from JitPack, with Netty and Jackson as its guide asks; this is why Home's APK grew to about 9 MB). It subscribes to DOT_KEY and KNOB_KEY and passes each event to the app in front as an ordered broadcast `nl.denoronha.deckhand.MODULE` (extras `module`, `action`, `value` for a turn, `key`/`down`/`repeat` for a key). `MainActivity` listens while it is resumed, only to a sender holding `nl.denoronha.deckhand.permission.MODULE` (signature level, defined by Home), and calls `deckhandModule(e)` in the page (`shell.html`). A page takes part by defining `onKnob(step)`, `onKnobPress()` and/or `onKey(n)`; the result (1 = used) decides whether Home consumes the event or hands it back to the bar. Try it from the shell, which may send it as root: `adb shell am broadcast -a nl.denoronha.deckhand.MODULE --es module KNOB_KEY --es action rotate --ei value 1` prints `result=1` with Teletekst in front and `result=0` with Weather.
- **Live cards.** The same service answers the launcher's request for cards with one A2UI 0.9.1 card per installed Deckhand app and refreshes the ones on a page once a minute from `/home/glance.json`. Placing a card on a page is not possible yet (see PROTOCOL.md).
- **Icons.** The bar is an mdpi screen, so `mipmap-mdpi` now holds the xxxhdpi-size files: the launcher's cards and Home's tiles draw the icon far larger than 48 dp.

## Launcher icons

`tools/make-icons.swift` renders every flavor's icons (and Deckhand Home's, into `home/src/main/res`) with AppKit and must be run on a Mac (`cd android/DeckhandMonitor && swift tools/make-icons.swift`). Every flavor except `claude` uses a 3D render from Microsoft's [Fluent Emoji](https://github.com/microsoft/fluentui-emoji) set (MIT licence; the PNGs, their source URLs and the licence text are in `tools/fluent/SOURCES.md`): monitor chart increasing, crypto coin, weather sun behind cloud, music musical note, calendar spiral calendar, flights airplane, sky crescent moon, news rolled-up newspaper, verse open book, tasks check mark button, haven ship, tide water wave, strava person running, cask tumbler glass, schiphol airplane departure, teletekst television, earth globe showing Europe-Africa, seo magnifying glass tilted right, portfolio money bag, status cloud, actions gear, jira card index dividers, climate thermometer, books ledger, traffic satellite antenna, connection globe with meridians, chess chess pawn, teams telephone receiver, walk paw prints. The glyph is trimmed to its opaque bounds, fitted into about 62 % of the icon, given a soft drop shadow and placed on a two-tone vertical gradient (top and bottom colour per flavor in the `flavors` table at the top of the script) with a soft radial highlight top-left. The Claude flavor keeps its hand-drawn 12-ray starburst in #d97757 on a dark gradient. Per flavor the script writes, under `app/src/<flavor>/res/`, `mipmap-{mdpi,hdpi,xhdpi,xxhdpi,xxxhdpi}/ic_launcher_background.png` (adaptive background, 108 dp canvas), `mipmap-*/ic_launcher_foreground.png` (adaptive foreground, the glyph inside the 72 dp safe zone), `mipmap-*/ic_launcher.png` (legacy 48 dp icon: 20 % rounded square, composed), `values/ic_launcher_background.xml` (the flavor's base colour, kept for anything that reads it), and previews of the composed icon to `dist/bar-apps/icons/<flavor>.png` (216 px) and `<flavor>-240.png` (the bar shows the icons at about 240 px on a card). The shared `src/main/res/mipmap-anydpi-v26/ic_launcher.xml` is the adaptive icon that points at those; the manifest uses it for both `icon` and `roundIcon`. To change a glyph or colour, edit the `flavors` table and run the script again; the PNGs are committed so a build does not need the script. The site's `assets/img/icons/*.png` are copies of these previews.

## Pages in the app, data on the bar or from the Mac (2.0)

Every flavor carries its page and loads it from `https://deckhand.invalid/<page>` at once. Eight fetch their own data and work with the Mac off: `flights`, `crypto`, `weather`, `sky`, `news`, `verse`, `tide`, `teletekst` (`BuildConfig.ON_BAR`). The others (`monitor`, `claude`, `music`, `calendar`, `tasks`, `haven`, `strava`, `cask`, `schiphol`) show what only the Mac knows: `LocalSite.forward` passes exactly their data requests to Deckhand at the beacon's address — `GET /monitor/stats.json`, `GET /<page>/data.json`, `GET /music/art.jpg`, `POST /music/cmd/{play,next,previous}` and `POST /tasks/done/<uuid>` with `X-Deckhand: action` — and answers 503 while no Mac is known, so the page shows "Waiting for the Mac…". The last Mac address is remembered across restarts; the `url` intent extra sets it by hand.

- **The page** is the Mac app's own: `app/build.gradle.kts` adds `Sources/UltraWorkspaceApp/Resources/pages` as the assets folder, and `onbar/LocalSite.kt` assembles `shell.html` + `<page>.js` exactly as `BarPages.wrap` does (with "Loading…" instead of "Waiting for the Mac…"). Change a page there and both the Mac and the APK get it.
- **The origin** is `https://deckhand.invalid/<page>`. `.invalid` never resolves; `MainActivity.Client.shouldInterceptRequest` answers every request to it from `LocalSite`, so nothing for that host reaches the network.
- **The data** (`onbar/Feeds.kt`) are ports of the Mac's sources and return the same JSON as `BarPages` serves as `/<page>/data.json`: adsb.lol + adsbdb (route per callsign cached), CoinGecko (calls 1.5 s apart, one retry after a 429), Open-Meteo current + 4-day, the news feeds (RSS via XmlPullParser, CNN's text-only front page), bible-api (same verse sequence as the Mac), and `onbar/SkyMath.kt`, a line-by-line port of `SkyMath.swift`. Each sits in a `Feed` cache (10 s flights, 1 min sky, 2 min crypto, 10 min news, 15 min weather, 1 h verse): the first request waits, after that the last answer comes at once and a stale one is refreshed in the background. Map tiles come from tile.openstreetmap.org with the Mac's toning (saturation 0.8, brightness −0.08), cached 30 days in the app's cache folder, four fetches at a time.
- **The settings** (`onbar/Net.kt`, `BarConfig`) come from Deckhand as one JSON document, v2: `{"v":2, "location":{lat,lon,place}, "units":{metric,clock24h}, "apps":{"flights":{"radiusKm"}, "crypto":{"coins","currency"}, "news":{"source"}, …}}`, where an app section may carry its own `location`. Deckhand pushes it over adb on every change (`am broadcast -f 32 -a nl.denoronha.deckhand.CONFIG -p <package> --es config64 <base64>`; `-f 32` includes apps that were installed but never opened; `onbar/ConfigReceiver.kt` is guarded by `android.permission.DUMP`, so only the shell user can send it); only that document is kept in preferences, and every value is clamped when read. The app also fetches `/config.json` from the Mac at most every 5 minutes, but since 2.4 uses it in memory only, until the stored document changes, and never stores it. With no document at all the defaults are Deckhand's own and the location comes from ipwho.is (cached a day).

## How it finds Deckhand

Deckhand sends a UDP beacon to port 5320 every 5 s, both as a broadcast to `255.255.255.255` and as a unicast to the bar's IP (the bar's Wi‑Fi drops broadcasts; the unicast always arrives): `{"deckhand":"monitor","v":2,"base":"http://<mac-ip>:7432","url":"http://<mac-ip>:7432/monitor"}`. Each app opens `base + "/" + BuildConfig.PAGE`, so one beacon serves all twelve cards; a v1 beacon without `base` falls back to its `url`. On start the app shows "Looking for Deckhand…", listens on UDP 5320 (with a Wi‑Fi `MulticastLock` so broadcasts get through; the listener owns its socket, so an old listener can never close a newer one's socket when onPause/onResume follow each other quickly) and loads the first page URL it computes. It keeps listening while in front; a beacon that yields a different URL switches the page. The last URL is remembered in `SharedPreferences`: if no beacon arrives within 4 s the remembered URL is loaded, and if there is none the app keeps looking. If the page fails to load — a transport error, or since 1.8 also an HTTP error status on the page itself (403 from a Mac that refuses the bar, 503 while **Serve the pages** is off) — it falls back to the "Looking for Deckhand…" page and retries every 5 s (and immediately on the next beacon). Since 1.8 a page whose beacons stop for 60 s (Deckhand quit, the Mac asleep or on another network) also gives way to the "Looking for Deckhand…" page; the URL stays remembered and the next beacon loads it again at once. The WebView is detached and destroyed when the activity goes away.

## Trusting the Mac (2.4, Home 1.6)

Deckhand makes a random 32-byte key per bar and puts it, with this Mac's address, in the `mac` section of the config broadcast above, which since 2.4 goes to every Deckhand app (on-bar and Mac apps, Monitor) and to Deckhand Home (`home/.../MacLink.kt` has its own DUMP-guarded receiver): `{"mac": {"base": "http://<mac>:7432", "key": "<64 hex>"}}`. `onbar/MacLink.kt` keeps it apart from the settings. With it:

- the beacon is `{"deckhand":"monitor","v":3,"base":…,"url":…,"ts":<unix s>,"sig":<hex>}` with `sig = HMAC-SHA256(key bytes, "deckhand-beacon|<base>|<ts>")`; an app accepts it only when the signature is right, `ts` is within 10 minutes of the bar's clock (or `base` is the pushed address) and `base` is a LAN URL of the sender. Without a pushed key no beacon is accepted (the log says so once);
- every request to the Mac (`LocalSite.forward`, the HTTP config fetch, Home's glance) carries `X-Deckhand-Key: <key>`; Deckhand answers the bar's address only with it (403 otherwise, so 2.3 apps get nothing from a current Deckhand until they are updated);
- only addresses from a signed beacon, the push or the `url` extra are remembered (`macBaseSigned`; the unsigned `macBase` of older versions is dropped on start).

## What it will and will not load (2.0)

The WebView only ever shows `https://deckhand.invalid/<page>`, answered inside the app; navigation anywhere else is blocked. Since 1.7 a beacon is only accepted when the address it carries is the address the beacon came from, and since 2.4 only when it is signed with the pushed key (above), so a spoofed beacon from another host cannot point the app at a server of its own; and whatever the source — beacon, the `url` intent extra or the remembered address — Deckhand's address is only taken when it is an `http(s)://` URL on a private IPv4 address (10/8, 172.16/12, 192.168/16, 169.254/16). The Mac-data apps forward nothing but the request shapes listed above. The 1.8 "Looking for Deckhand…" page and its 60-second beacon-loss timer are gone: a page without its Mac shows "Waiting for the Mac…" by itself, and a failed data request is retried after 2 s.

## Leaving the app

Long press (≥ 700 ms) anywhere, press the hardware back key, or let the page call `Deckhand.close()` from JavaScript (the page can also read `Deckhand.version()`). The activity just finishes; the CoreBar launcher is the HOME app and comes back on its own.

## Build

Requires JDK 21, the Android command-line tools with `platforms;android-34`, and network access the first time (the Gradle wrapper downloads Gradle 9.8.2 and AGP 9.4.1 pulls in Build-Tools 36.0.0 automatically).

```sh
cd android/DeckhandMonitor
JAVA_HOME=/opt/homebrew/opt/openjdk@21 ANDROID_HOME=/opt/homebrew/share/android-commandlinetools ./gradlew assembleDebug
for f in monitor:Monitor claude:Claude crypto:Crypto weather:Weather music:Music audiobooks:Audiobooks calendar:Calendar flights:Flights sky:Sky news:News verse:Verse tasks:Tasks haven:Haven tide:Tide strava:Training cask:Cask schiphol:Schiphol teletekst:Teletekst earth:Earth seo:SEO portfolio:Portfolio status:Status actions:Actions jira:Jira climate:Climate books:Books traffic:Traffic connection:Connection chess:Chess teams:Teams walk:Walk; do cp app/build/outputs/apk/${f%%:*}/debug/app-${f%%:*}-debug.apk ../../dist/bar-apps/Deckhand${f##*:}.apk; done
cp ../../dist/bar-apps/DeckhandMonitor.apk ../../dist/DeckhandMonitor.apk
cp app/build/outputs/apk/kiosk/debug/app-kiosk-debug.apk ../../dist/bar-apps/DeckhandKiosk.apk
```

`assembleDebug` builds all page flavors, the screensaver and Deckhand Home; `assembleClaudeDebug` etc. builds one, `:home:assembleDebug` only the home screen (`cp home/build/outputs/apk/debug/home-debug.apk ../../dist/bar-apps/DeckhandHome.apk`).

The debug-signed APK is fine for the bar (it is an eng build). Kotlin, no Compose, no AndroidX. The Mac app installs these APKs from the Apps page (switch **Installed on the bar**, over Wi-Fi ADB; Settings → Debug bridge turns Wi-Fi ADB on over USB and keeps it on after reboots); `packaging/make-app.sh` bundles whatever is in `dist/bar-apps/` into Deckhand.app, so rebuild here before a release.

## Install by hand

```sh
adb install -r dist/bar-apps/DeckhandMonitor.apk
for f in dist/bar-apps/Deckhand*.apk; do adb install -r "$f"; done
```

`-r` updates an installed card in place (same package, debug signature).

## Kiosk Browser

Install **Kiosk Browser** from **Apps** in Deckhand. Enter the start URL, optionally turn on **Restrict navigation** and add allowed URLs one per line, then choose **Save to CoreBar**. The start URL is always allowed. Extra entries match complete URLs, including the path and query, with fragments ignored. The restriction applies to pages opened in the kiosk, while a page can still load its images, scripts, and other resources.

Set page zoom from 50% to 200%, or leave it at 100%. Add CSS in the same settings panel to style pages on the bar. A site’s content security policy may restrict custom CSS. The CoreBar stores these settings and loads the website directly, including after Deckhand quits. Use the bar’s Back control to leave the kiosk.

For a local build, run `./gradlew :app:assembleKioskDebug` and copy `app/build/outputs/apk/kiosk/debug/app-kiosk-debug.apk` to `../../dist/bar-apps/DeckhandKiosk.apk` before packaging Deckhand.

## Test with an explicit URL

```sh
adb shell am start -n nl.denoronha.deckhand.monitor/nl.denoronha.deckhand.monitor.MainActivity --es url http://192.168.50.207:7432/monitor
adb shell am start -n nl.denoronha.deckhand.weather/nl.denoronha.deckhand.monitor.MainActivity --es url http://192.168.50.207:7432/weather
```

The activity class is `nl.denoronha.deckhand.monitor.MainActivity` in every flavor (only the package differs), so the component name must be written in full. The `url` extra takes precedence over discovery and is remembered like a beacon URL, under the same rule: it must be an http(s) URL on a private LAN address or it is ignored. Logs are tagged `DeckhandMonitor` (`adb logcat -s DeckhandMonitor`).

### Audiobooks on Sonos

Build with `./gradlew :app:assembleAudiobooksDebug`, then copy
`app/build/outputs/apk/audiobooks/debug/app-audiobooks-debug.apk` to
`../../dist/bar-apps/DeckhandAudiobooks.apk` before packaging Deckhand.
Use the same signing key for subsequent Android updates.
Run `node scripts/test-audiobooks.mjs` from the Mac package root for offline UI checks.

Keep the matching Mac build open with a paired CoreBar on the same trusted LAN
as Sonos. Allow local network access. The Mac discovers speakers over SSDP and
uses local Sonos control over HTTP. Cover requests go to Amazon over HTTPS.
The bar receives the title, cover, position, room names and opaque selection
IDs through the existing Deckhand data API. It does not need Amazon credentials.

Add audiobooks to **Sonos Favorites**, then tap **Refresh** and **Library**.
Choose the destination with the room button before starting playback. A group plays on all its members and the
volume controls change its coordinator. Selecting a book does not start audio.
**Play** loads the book directly to request the service bookmark before starting
playback. It can interrupt other audio in that room. Pause before switching
rooms or books. The progress bar and 30-second skips are chapter-relative.
Total time remaining requires a matching chapter list in the speaker queue.
Otherwise the display reports chapter time only. Hardware controls require
Deckhand Home's module plugin. The touchscreen works independently of Home.

#### Cover card on the vendor launcher

Enable the cover under **Apps → Audiobooks**, select a book, and publish the Deckhand page. When artwork
is available, the Audiobooks entry becomes a PC_CONTROL button. Its picture
contains the selection, playback state, rounded-up minutes left (chapter time
when the book length is unknown), and a chapter progress strip. A tap asks
the paired Mac to open only the Audiobooks activity via Wi-Fi ADB. It does not
send a play command. The cover is stored on the device and visible to anyone
who can see the bar.

The Mac checks for changes every 12 seconds. To limit firmware upload slots,
the picture changes on selection, play/pause, chapter changes and about every
10 minutes while playing. If artwork is unavailable at publication, the
launcher retains a regular app shortcut. To select that shortcut explicitly,
disable **Apps → Audiobooks → Use audiobook artwork on the CoreBar page** and publish again.
