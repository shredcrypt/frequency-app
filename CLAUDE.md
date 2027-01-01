# Frequency: rules for an AI working on this code

A native macOS messenger, mail and browser app for one person: a Swift app, a Go engine and a small iMessage helper.
An iPhone companion is in `Phone/`. To install it on a Mac, follow `README.md`; the rest of this file is for changing the code.

## Before saying something works

1. Try the change in the empty test app first: `scripts/install-test.sh`. It is a separate app (`FrequencyTest`, bundle id
   `local.frequency.testapp`) with its own folder and keys. It must never read Frequency's chats, logins or log.
2. Then `scripts/install.sh`, which builds and installs Frequency. For the engine alone: `scripts/build-core.sh`, and `go test`
   for the packages you changed, with the flags below. Swift unit tests: `scripts/gen.sh`, then
   `xcodebuild test -project Frequency.xcodeproj -scheme FrequencyTests -derivedDataPath build/DerivedDataTests`. They never open the app.
3. Look at the result and at the log: `~/Library/Logs/FrequencyTest/app.log` (test app), `~/Library/Logs/Frequency/app.log` and
   `core.log` (Frequency).
4. Third-party APIs: read the official documentation, then check the live answer. Never guess paths or fields.
5. No silent failures: every failure shows a plain-words message in the app and writes a line to the log
   (Swift `AppLog.write`, Go `slog`). Never log message text, secrets or full links.
6. Say honestly what was not checked.

Go tests need the bundled SQLCipher and Opus (run `scripts/build-core.sh` once first):

```
cd core
export CGO_ENABLED=1
export CGO_CFLAGS="-I$PWD/../third_party/sqlcipher/include -I/opt/homebrew/opt/opus/include -DSQLITE_HAS_CODEC"
export CGO_LDFLAGS="-L$PWD/../third_party/sqlcipher/lib -L$PWD/../third_party/libsignal/target/release /opt/homebrew/opt/opus/lib/libopus.a -framework Security -framework CoreFoundation"
go test -tags "libsqlite3 sqlite_fts5" ./internal/...
```

## Rules

- Never quit, kill or relaunch Frequency without asking: the person may be in the middle of something. While it is open,
  `scripts/install.sh` leaves it alone and the app shows a "Restart to Update" card.
- AI drafts are never sent by themselves. Never type or ask for the person's passwords, codes or keys.
- Keep memory low: load on open, unload on close. Say so before building anything that costs memory all the time.
- Words in the app are plain and short. Show nothing when all is well; when something is wrong, one card that says what happened
  and one button for the next step.
- Tests and examples use made-up people and addresses only. Never copy anything out of the person's library, logs or
  accounts into code, tests or commits.
- **Restart to Update.** While Frequency is open, `scripts/install.sh` parks the build (`scripts/stage-update.sh` →
  `~/Library/Application Support/Frequency/Update.noindex/`) and Frequency shows a "Restart to Update" card. The press
  checks the parked copy, closes, swaps (`apply.sh`, log `update.log` in that folder), reopens, and the new copy compares
  its own build number and program-file SHA-256 with what was parked (`update: confirmed …` or `update: FAILED …` in
  app.log, and a card either way). Quitting normally installs it too. Checks: `--check-update`, `--check-update-refuse`,
  `--check-update-quit` then `--check-update-after` (park a newer FrequencyTest first). Never copy over a running app.

- **GitHub updates.** `AppUpdate.checkGitHubIfDue` asks the `main` of `UpdateLogic.updateSource` at most every 15 minutes, when Frequency comes to the front.
  "Update & Restart" merges it with the person's own commits and edits (`UpdateGit.swift`), builds out of sight and restarts.
  The merge is tried out first; a clash changes nothing and the card copies a message for an AI tool. Building must never
  change a tracked file (version numbers come from build settings, not from edits to `Info.plist`), or it would look like
  the person's own change. Checks: `UpdateGitTests`, `--check-github-update`. Everything pushed to `main` reaches the person this way: push only what is tested.
- **Saving logins.** `BrowserSaveCapture.swift` notices a sign-in. Every one either asks "Save this login?" or logs
  `browser passwords: didn't ask to save a login (<why>)`. Check: `--check-save-login <folder>`.
- **Languages.** Words in the app go through `AppLanguageManager.shared.tr("…")`. Add every new one to both
  `App/en.lproj/Localizable.strings` and `App/zh-Hant.lproj/Localizable.strings`, with the same `%@` places.
- **Message box place.** It can be at the bottom (normal) or the top (`MessageBoxPlace`, ⌥⌘B). Try chat changes in both.
- **Checks in the test app** (off screen, made-up data): `scripts/run-check.sh "<flags>" "<log name>" <seconds>`, for example
  `scripts/run-check.sh "--check-box-top /tmp/box" "check box-top" 90`. Others: `--check-chat-open <folder>`,
  `--check-chrome-import <a folder laid out like Chrome's>`.
- **"Using Significant Energy" (battery menu).** macOS lists an app that uses over 60 joules in two minutes, its web pages included.
  `EnergyMeter` reads that number, `EnergyForecast` (every limit is there) looks two minutes ahead, and `EnergyBudget` puts web pages on the
  low-power cores in steps: pages of background reads, then new reads wait in line (60 s at most), then your own tabs, with a second of full
  speed for a click, key, load or tab switch. `FrequencyWebView.needsFullSpeed` lists what is never slowed. The app itself, drawing and
  downloads can't be slowed, so minutes of non-stop heavy browsing can still reach the line. The price while it saves: a tab switch takes 0.4 s
  instead of 0.2. Check (screen on, over two minutes): `scripts/run-check.sh "--check-browse-energy --spree --seconds=135 --energy-budget" "check browse-energy" 200`.
  Other checks run without the budget.

## Map

- `App/` Mac app (SwiftUI). `App/Phone/` is the Mac end of the iPhone link. `App/Fanvue/` vault, stats, scheduler.
- `Phone/` iPhone app. `Shared/` is compiled into both (link protocol, relay client, encryption, networks).
- `core/` Go engine (one connector per network). Calls from the app are `case "x.y":` in `core/internal/engine/*.go`.
- `project.yml` describes the Xcode project. `scripts/gen.sh` makes `Frequency.xcodeproj` from it (not in git), so run it after
  adding a Swift file. File names must be unique across `App/` and `Shared/`.
- `third_party/mautrix-signal` is a changed copy: keep it. SQLCipher and libsignal are downloaded by the build scripts.

## Background asks from an AI tool

An AI tool can read a signed-in page without touching the window in use. It never switches a tab, never brings Frequency
forward and never opens Frequency when it is closed.

- `scripts/frequency-agent.sh accounts`
- `scripts/frequency-agent.sh read --site web|profile2|profile3|profile4|fansly|instagram --url https://…`
- `scripts/frequency-agent.sh mail [--account EMAIL] [--query WORDS] [--limit 1..100] [--no-body]`: read-only search in the synced email.
- `scripts/frequency-agent-mcp.py` offers the same as an MCP server.
- A page that is only an "are you human" check is handed to the person by itself, on every site. Never try to get past one.
- Screenshots the person pastes into a note come back as `userPictures` (file paths): look at each one.
- On battery or after several quick pages, a plain read loads on the low-power cores (`QuietLoad.swift`), so macOS doesn't list
  Frequency under "Using Significant Energy". Never make background pages load flat out again.
- Profile 2, 3 and 4 are extra browser profiles, each with its own cookies and sign-ins. On 3 and 4 a login page, captcha or code
  check opens a real tab and waits for the person.
- Fansly pages stay closed while the Mac's VPN is off, unless that account's VPN setting is off.
- **Instagram: following and sending need the person's click.** Steps, clicks and every script are refused on any Instagram page,
  whatever `--site` is (checked when asked, and again on the live page right before each press). Instead:
  - `outbox-add --site instagram --account 1 --do follow|message --to USERNAME [--message "one line"]` opens no page. The toolbar's Send
    button turns blue and shows who and the whole text. One press does that one thing, checks it, and never tries again.
  - `outbox` lists every item. `sent`; `already` (was followed before); `failed` (nothing went out); `unsure` (pressed, not confirmed: look
    on Instagram before anything else); `skipped`; `expired` (a message not sent within 24 h). `outbox-remove --item ID` takes back a waiting one.
    `sent` means the page was loaded again and showed the old conversation plus exactly this message (`InstagramSight.arrival`, unit tests). After looking at an `unsure` one: `outbox-settle --item ID --as sent|failed`
    (only what you really saw there; the record says that the AI settled it, and the card says "Second try" before a repeat).
  - One follow a day per account (`AgentOutbox.followsPerDay`): queue a whole list, the button offers one a day. One waiting message per
    person. A repeat is refused; `--again` only when the person wants it, and the card then says it was done before.
  - `read --site instagram --account 1 --chat USERNAME [--shot]` opens that chat and reads it. It marks it as seen and sends nothing.
    `chat` in the answer has each line with `from`: `them`, `us` or `note` (a date, "Seen"), from which side Instagram draws it on.
  - If Instagram says "try again later", the account is paused until the person presses Done. A pause takes back an item that wasn't
    pressed yet; it needs a new press. `failed` and `unsure` items carry `shot`, a picture of the page, for finding out why.
  - A new Instagram account goes in the sidebar and defaults to its own isolated built-in WireGuard tunnel (`ProfileVPNMode.dedicated`; Fansly stays on `.system` so Mac VPN behavior is unchanged). Each WireGuard `.conf` is stored encrypted in SQLCipher (`vpn_tunnels`) and runs inside `frequency-core` using `wireguard-go` netstack + an authenticated loopback SOCKS5 proxy bound to the account's `WKWebsiteDataStore(forIdentifier:)` (`TunnelManager`, `allowFailover = false`), with WebRTC/DNS-prefetch hardening enforced fail-closed (`TunnelManager.hardenWebConfiguration`) and hostnames resolved through the tunnel. Tunnels start lazily on wake or background `AgentDesk` / Send-button runs, release 30 seconds after sleep, recover automatically with backoff when the network returns, and enforce fail-closed duplicate-IP / Mac-IP collision checks (whichever account really opened on an address first keeps it for 30 days, even while asleep or after it was removed: the `AddressUse` ledger and `RemovedAccount` list in `InstagramProfiles`; accounts on the Mac's own connection are noted there too, tabs and background runs alike, via `noteSharedUse`/`sharedRunStarted`). The Mac's own address is a separate question from "is the tunnel up?" (`MacAddressWatch`): while it is looked up again after a network change an open page stays open, nothing new opens, Send waits for the answer, and only a confirmed clash closes a page. Never fold it back into the tunnel's state. If a running tunnel's exit address changes, the core holds its traffic until the app has compared the new address and calls `vpn.approve`; never let traffic resume before that. WebKit keeps reusing a data store's open connections after it gets a proxy, so an account that was on the Mac's own connection only gets its tunnel once its old store is gone (`TunnelManager.oldConnectionsClosed`); never hold an account's `WKWebsiteDataStore` in anything that waits (`AgentDesk.Target` makes it when the run starts). When the Mac's VPN drops, every account in `.system` mode (Fansly too) sleeps, its background runs stop and Fansly downloads are cancelled; a queued run asks `AgentDesk.blocked` again before it opens a page. `AccountPageLoads` is the navigation delegate of these tabs: a failed load shows a card, a load cut off by a reconnect is loaded again. Manage configs in Settings → Accounts → VPN tunnels or any Instagram tab's menu (`VPN Tunnel`). Removing an account (tab menu → Remove Instagram Account…) erases its saved login too; WebKit refuses while a page holds it, so it is tried again, also at the next start. Never call `WKWebsiteDataStore.remove` right at launch: it crashes before WebKit is up. Checks: `--check-tab-drag`, `--check-vpn-isolation <folder> --vpn-files <private temporary copy of the two .conf files, delete it afterwards>`.
  - Never add a way to follow or send without that press, and no made-up delays or other disguise. Test-app check (a made-up page, never
    Instagram): `FrequencyTest --args --check-outbox <folder> <path to frequency-agent.sh>`.
- **Checking file sending for real**: `self-send --site signal --file /abs/f [--message "caption"]`, or `--site whatsapp --to "group name"`.
  It uses the message box's own send code and only reaches a chat with nobody in it but the person (Note to Self, or a WhatsApp group
  they are alone in): the engine asks the network who is in the chat before every step (`selfsend.go`). Never loosen that guard. Then
  `self-check --item ID --again` (downloads it back and compares), `self-stop`, `self-unsend`. Test-app check of previews, progress and
  Stop: `scripts/run-check.sh "--check-send-files <folder with an mp4, a photo and a pdf>" "check send-files" 90`.
- **AI on Websites** (Settings): the person's switches for what an AI may do (`AgentRules`, read fresh every time). A refusal says which
  switch is off: don't look for another way, ask them. An ask with steps gets 45 seconds per wait unless it says otherwise
  (`AgentJob.stepLimit`; 300 when a file is sent).
- **Pause**: the person can pause a sign-in (badge left of the pill, the task window, the bar on an Instagram/Fansly page). Every
  step, click and script passes `AgentRun.gate()` first; a new kind of step must too. Done without a note carries on. Done with a
  note ends the task: the answer has `interrupted: true`, `userNote`, `stepsDone` and `clicked`. Follow the note, and never redo
  what `clicked` lists. Test-app check: `FrequencyTest --args --check-agent-tasks <folder> <path to frequency-agent.sh>`.

## Known traps (each one bit us)

- Fanvue OAuth redirect is `http://localhost:3000/...`: the sign-in fails if a dev server holds port 3000.
- Fanvue refresh tokens rotate and are revoked on reuse: one refresh at a time, save the new token first,
  and never refresh the same token from two places (the iPhone gets its own separate sign-in).
- macOS App Nap pauses background timers: the iPhone link holds a `beginActivity` while paired, and
  reconnects on wake / network change.
- Keychain items must be created by the app itself. Simulator builds must be signed (`CODE_SIGN_IDENTITY=-`)
  or the Keychain silently doesn't save.
- Free Apple account: iPhone app expires after 7 days → `Install iPhone App.command` (checks it really
  installed). Free-team bundle ids get a random suffix.
- Switching tabs must clear a selected chat that isn't in the new tab.
- Relay link: `RelayClient.disconnect()` doesn't change `status`. For an intentional close (background) use `pause()`,
  or the phone keeps saying "connected" with no socket and never reconnects. Mac log: short `iPhones connected 1 → 0`
  blips are iOS background check-ins, not the user opening the app.
- Email "sent but never arrived": Gmail accepted it if core.log has `sent network=gmail`. Bounces are flagged on the
  email ("didn't arrive") and logged as `gmail email bounced`; `gmail sent email … domains=` lists where today's went.
  Mail to a forwarding address that vanishes without a bounce is a problem at the forwarder, or Gmail hiding your own
  email coming back to the account that sent it.
- YouTube's redirects (youtube.com, m.youtube.com, youtu.be) are labelled `application/binary`. A web view without a
  response policy treats the next page as a download ("Frame load interrupted", WebKit 102) and YouTube never shows.
  Every web view must use `BrowserSitePolicy.responseChoice` (redirects are always followed); YouTube addresses go
  through `BrowserSitePolicy.canonicalYouTube` first.
- YouTube's queue ("Add to queue") lives only in the open page: a fresh load forgets it although the address keeps its `TLPQ…`
  list id. `YouTubeQueue` (`BrowserSitePolicy.swift`) hears `yt-playlist-data-updated`, saves the video ids per tab (`yt.queues`), and
  puts them back with YouTube's own add-to-queue command. app.log: `queue put back result=ok`. Check (signed out; many runs in a row
  make YouTube ask for a robot check): `--check-youtube-defaults --queue-make [--mini]`, then `--check-youtube-defaults --queue-after`.
- Videos frozen however often you click play: WebKit's `setAllMediaPlaybackSuspended(true)` is a lock, not a pause
  (every play is refused, even a real click), and WebKit COUNTS locks: lock, lock, unlock stays locked. Every web view
  must be a `FrequencyWebView` (its base `MediaLockWebView` makes the lock a plain on/off switch); use
  `lockMediaIfOffScreen()` / `unlockPageMedia()`. Proof: `ClickToPlayTests`, test app `--check-video-play` and
  `--check-real-video <x.com post> --profile3 --rounds=8` (launch with `open -g -n`, not `-j`: a hidden app's pages never play).
  To see why a video was refused in the real app: `/usr/bin/log show --last 10m --info --debug --predicate 'subsystem ==
  "com.apple.WebKit"' | grep "rejecting promise"`.
- Sending files (`outbox.go`): an upload has no fixed time limit, only a "nothing moved" one; files and text have separate lanes per
  account; every connector calls `out.GoingOut()` right before the message itself (after it, Stop says "already sent"); database writes
  never use the send's own context (an expired one left messages on "sending" for ever). A message with a file is never kind `text`, or
  the chat hides the file. A message's network id comes from `out.TS`, the same on every try, so a retry can't arrive twice.
- Cursor jumping while typing quotes in a web page (Reddit, X): WebKit turns on smart quotes, smart dashes and autocorrect
  in WKWebViews even when the Mac's own setting is off, and swaps a typed " for “ behind the page editor's back.
  `TypingQuiet.quietWebPages()` writes `WebAutomatic{Quote,Dash}SubstitutionEnabled` / `WebAutomaticSpellingCorrectionEnabled`
  = false in `applicationWillFinishLaunching` (WebKit reads them once, app-wide) and every `FrequencyWebView` re-applies them.
  Never remove that. Check: `--check-web-typing [--web-draftjs --typing-url <editor page>]`; `--web-smart-quotes-on` shows it failing.
- FrequencyTest keeps its keys in `~/Library/Application Support/FrequencyTest/test-keys.json`, never the Keychain
  (an ad-hoc signed rebuild made macOS ask for the Mac password ~10 times per launch).
  WebKit's own entry ("Frequency Test WebCrypto Master Key") asked the same way: `AppHome.neverAskForPasswordInTestApp()` turns every
  Keychain question off in the test app. Never remove it.
- Save Instagram video (`InstagramSave.swift`): only on a person's press (Save Video in the toolbar, or right-click on the video), never
  from an AI task. One look at the page's own player gives the file's address: React's data on the `<video>` (`__reactFiber$…`, visible only
  in the `.page` world), then `hdSrc` / `sdSrc` / `manifest` a few levels up. `<video src>` alone is usually a `blob:` and can't be fetched.
  The page's own web view fetches it, so it uses that account's tunnel; never fetch it with `URLSession`. Suddenly "didn't give a file" on
  every video = Instagram renamed those fields. Check: `--check-instagram-save <folder> [public reel address]` (sample files: see the file's top).
