# Frequency

A native Mac app that puts your chats, email and browser in one window: iMessage, WhatsApp, Signal, Telegram,
Messenger, WeChat, LinkedIn, Gmail and other email, Instagram, Fansly, Fanvue and YouTube. Everything runs on your Mac.
There is no Frequency server and no Frequency account.

It starts empty: you connect your own accounts, and your chats, logins and keys stay on your Mac. Free and open source (AGPL-3.0).

Frequency is made by one person and isn't affiliated with any of these services. It talks to some of them in ways they don't
officially offer, so use it with accounts you would be fine having checked or limited.

## Install

**You need**

- A Mac with an Apple chip (M1 or newer) and about 12 GB of free space for the first build
- macOS 26.6 or newer (System Settings → General → Software Update), because the App Store's current Xcode needs it
- Xcode 27 or newer from the App Store, opened once. Xcode 26 can't build it (made and tested with Xcode 27.3 on macOS 27.3)
- [Homebrew](https://brew.sh)

**Then**

```
git clone https://github.com/shredcrypt/frequency-app.git ~/Frequency
cd ~/Frequency
./setup.sh
```

`setup.sh` checks the Mac, installs the missing tools with Homebrew (Go, XcodeGen, Opus, Rust, CMake, Protobuf, mpv,
FFmpeg, yt-dlp), downloads SQLCipher and Signal's library, builds everything and puts `Frequency.app` in `/Applications`.
The first time takes 10 to 30 minutes, most of it Signal's library. If something is missing, it stops and says what to
do. Running it again is safe.

**Good to do first (free, 2 minutes):** in Xcode → Settings → Apple Accounts, add your Apple Account, then under Manage
Certificates click + → Apple Development. macOS then recognises every update as the same app. Without it Frequency works too,
but after each update macOS asks again for your Mac password (Keychain) and for Full Disk Access.

### If you are an AI doing this for someone

1. Run `./setup.sh` with a long timeout (at least 45 minutes) or in the background. It never asks a question.
2. A line starting with `STOPPED:` says exactly what is missing. Installing Xcode, installing Homebrew and `sudo` need the
   person: ask them for that one thing, then run `./setup.sh` again.
3. If something fails, everything `setup.sh` printed is in `build/setup.log`, and Xcode's own full output is in
   `build/install.log`. Read them before changing any code.
4. Success looks like this: `BUILD SUCCEEDED`, then `installed /Applications/Frequency.app`, and the app opens.
5. Read `CLAUDE.md` before you change the code.

Never ask the person to paste passwords or keys into a chat. They type them into Frequency themselves.

## First start

1. macOS may ask for your Mac password for the Keychain. That is where the key of your encrypted library is kept.
   Click **Always Allow**.
2. **Settings (⌘,) → Accounts**: connect what you use.

| App | What it takes |
|---|---|
| WhatsApp, Signal | Scan a QR code with your phone, like their desktop apps |
| iMessage | Allow Full Disk Access when Frequency asks, then restart Frequency |
| Telegram | Your own free key from my.telegram.org (Frequency shows the steps), then a QR code |
| Messenger, LinkedIn | Sign in on their own page inside Frequency |
| WeChat | Add the account, then scan the code on its page with WeChat on your phone. It is WeChat's own web page, so its chats stay there and aren't in the shared inbox. WeChat decides which accounts may use it |
| Instagram, Fansly | Add the account, then sign in on its page. Both wait for a VPN at first: Instagram for a WireGuard file of your own, Fansly for your Mac's VPN. If you don't use one, right-click the account → VPN Tunnel (Instagram) or VPN (Fansly) → No VPN (Direct) |
| Gmail | Your own free Google project, about 10 minutes once: [docs/gmail-setup.md](docs/gmail-setup.md) |
| Other email | Address and app password in Settings → Mail |
| Fanvue | Your own Fanvue app: [docs/fanvue-setup.md](docs/fanvue-setup.md) |

3. **AI reply drafts** (optional): paste a free OpenRouter key in **Settings → AI**. Drafts are never sent by themselves.

**Good to know**

- Bookmarks: **Settings → Browser** imports them from Chrome or Safari. Doing it again adds only what is new.
- Instagram: **Save Video** at the top right saves the video on screen to Downloads. Right-click on a video works too.
- Language: **Settings → Layout**, English or 繁體中文 (Traditional Chinese).
- The message box can sit at the top of a chat instead of the bottom: **Settings → Chat**, or ⌥⌘B.
- AI tools on your Mac can read pages and search mail through Frequency only after you turn that on: **Settings → AI on Websites**.

The browser has your main profile plus Profile 2, 3 and 4. Each keeps its own sign-ins, so you can use several accounts of
one site at the same time.

**The iPhone app** in `Phone/` is not part of this setup. It needs a relay server of your own, and none is included.

## Updating

When a newer version is on GitHub, Frequency shows a card with **Update & Restart**. One press downloads it, builds it (a few
minutes; you can keep working) and restarts Frequency with your tabs back. It looks at most every 15 minutes, when you
switch to Frequency.

**If you changed the code yourself, you still get updates, and your changes stay.** The update is combined with them,
whether you committed them or not, on any branch. If both changed the same lines, nothing is touched: the card names the
files and has a button that copies a message for your AI tool, which can combine the two. Before each such update your
exact state is also kept in git, under `refs/frequency/before-update/`.

By hand, and **once if your copy is from before 28 December 2026** (its button stops when you changed the code):

```
cd ~/Frequency
git fetch https://github.com/shredcrypt/frequency-app.git main
git merge --autostash FETCH_HEAD
./setup.sh
```

If Frequency is open, it shows a **Restart to Update** button when the new version is ready.

## Privacy

Everything stays on your Mac. There is no Frequency server, no account, no tracking and no crash reports, and nothing about you
is sent to the people who make it. You can check: all the code is here. These are the only times it goes online:

- **The services and websites you use**, directly from your Mac with your own sign-ins.
- **GitHub**, to see if there is a newer version.
- **AI replies, only if you add your own key:** the chat being answered goes to the AI company you chose (OpenRouter, Groq, Google or
  Mistral). Free models there may keep what they get, so leave this off for private chats.
- **Stream, GIFs and Image Studio**, only when you use them: Stremio, Tenor or GIPHY, and OpenRouter.
- **Your own VPN file for Instagram, only if you add one:** Frequency asks Cloudflare, ipify or icanhazip which address is showing, to
  be sure the VPN works.
- **Cloudflare's address lookup**, only when your network can't find a website.

Mail pictures are blocked until you load them, so senders can't see when you read. The log files never leave your Mac, and a local usage
log is off unless you turn it on. What the AI drafted is kept in your encrypted library, to learn your style.

## Where your things are

- Chats and email: `~/Library/Application Support/Frequency` (encrypted)
- Logs, if something goes wrong: `~/Library/Logs/Frequency/app.log` and `core.log`

To remove Frequency and every sign-in in it, quit it, then delete `/Applications/Frequency.app`, those two folders,
`~/Library/WebKit/local.frequency.app` and `~/Library/HTTPStorages/local.frequency.app*` (website sign-ins), and the
item "Frequency saved keys" in the Keychain Access app. On your phone, also remove Frequency from the linked devices of WhatsApp
and Signal.

## Your own changes

Change what you like in your copy: it stays on your Mac. Nothing goes to GitHub unless you push it, and only to your own fork.
To offer a change to everyone, fork the repository, push a branch and open a pull request. Use made-up names and addresses in
tests, and never include anything out of your library, logs or accounts. Bugs and ideas: open an issue, without chats,
addresses or full logs in it.

## Licence

Frequency is under the [GNU AGPL-3.0](LICENSE). It includes [mautrix-signal](https://github.com/mautrix/signal) and uses
[libsignal](https://github.com/signalapp/libsignal), both AGPL-3.0. If you pass the app on, its source code has to go with it.
