# ProxyApp — iOS SOCKS5 proxy (Part 1)

A loopback-only SOCKS5 proxy (RFC 1928, `CONNECT` only) that listens on
`127.0.0.1:1080` inside the app's sandbox. Pairs with the Windows
`usbmux-tunnel.exe` in Part 2, which forwards your PC's traffic to this
port over the USB `usbmuxd` connection — no carrier Personal Hotspot
entitlement involved, because nothing here touches the cellular APN/NAT
hotspot feature at all; it's just an ordinary app-sandboxed TCP proxy that
happens to go out over whatever interface (cellular or Wi-Fi) the phone's
normal internet connection is currently using.

## What's implemented vs. not

- ✅ SOCKS5 greeting/auth (NOAUTH only), `CONNECT` command, IPv4 / IPv6 /
  domain-name address types, full bidirectional relay, live byte counters.
- ❌ `UDP ASSOCIATE` — replies with "command not supported" (0x07) rather
  than hanging. In practice this matters little: SOCKS5 `CONNECT` already
  lets the proxy do the DNS resolution itself (ATYP 0x03, domain name), so
  ordinary web browsing, downloads, and most desktop apps work fine over
  TCP. Things that specifically want raw UDP end-to-end (HTTP/3 QUIC,
  some games/VoIP, UDP-based VPNs) won't work until a UDP relay is added —
  that's a separate, meaningfully bigger project (needs a SOCKS5 UDP
  relay on the phone *and* a way to carry UDP datagrams across the
  usbmuxd TCP-only tunnel, e.g. framed-over-TCP).
- ❌ `BIND` — essentially unused by modern clients; not implemented.

## Background keep-alive — how it works and its real limits

Stock iOS suspends background apps within seconds. There's no public API
to "run a background service forever" without a jailbreak. What this app
uses instead (`BackgroundKeepAlive.swift`) is the same legitimate
mechanism real apps use: `UIBackgroundModes: [audio]` plus a continuously
playing, near-silent `AVAudioPlayer` loop in the `.playback` audio
category. As long as that audio session stays active, iOS keeps the
process running with the screen locked.

Honest caveats:
- If you force-quit the app (swipe up in the app switcher) or reboot the
  phone, the proxy stops, full stop — reopen the app to restart it.
- Under real memory pressure iOS can still kill background apps; it's
  uncommon but not impossible for a single lightweight proxy app.
- If you ever wanted to ship this through the App Store, Apple Review may
  flag the audio background mode as not being "real" audio content —
  that restriction simply doesn't apply to sideloading, which has no
  review step.

## Building the unsigned `.ipa` (no Mac required)

1. Push this folder to a **private** GitHub repo (private because an
   unsigned app binary with no code protections is fine for personal use
   but not something to publish).
2. In the repo on GitHub.com: **Actions → Build unsigned IPA → Run
   workflow** (or just push to `main` — it triggers automatically).
3. Wait for the macOS runner to finish (~5–10 min first run).
4. Open the finished run → **Artifacts** → download
   `ProxyApp-unsigned-ipa.zip` → unzip → you have `ProxyApp-unsigned.ipa`.

All building happens on GitHub's macOS cloud runners (`macos-14`), which is
why this works even though your development machine is Windows — GitHub,
not you, supplies the Mac.

## Sideloading with Sideloadly (Windows) or AltStore

Both free-Apple-ID sideloading routes code-sign the already-built
`.ipa` at install time with a personal certificate tied to your Apple ID,
which is why the CI output above is deliberately **unsigned**
(`CODE_SIGNING_ALLOWED=NO`) — the signing step belongs to the sideloading
tool, not CI.

**Sideloadly (Windows):**
1. Install Sideloadly and iTunes/Apple Mobile Device Support (Sideloadly's
   installer offers this) so Windows can see your phone over USB.
2. Plug in your iPhone, trust the computer if prompted.
3. Open Sideloadly, drag `ProxyApp-unsigned.ipa` onto it.
4. Enter your Apple ID (an ordinary free one is fine — no paid Developer
   Program needed) and sign in when prompted.
5. Click Start. It installs over USB.
6. On the phone: **Settings → General → VPN & Device Management** → trust
   the developer profile for your Apple ID.

**AltStore (Windows):**
1. Install AltServer on Windows, run it, let it install AltStore on the
   phone over USB (same Apple-ID-based signing under the hood).
2. On the phone, open AltStore → My Apps → **+** → pick
   `ProxyApp-unsigned.ipa`.
3. Trust the developer profile as above.

### The 7-day re-sign limit

Apps signed with a **free** Apple ID expire after **7 days** — iOS just
refuses to launch them after that, it isn't a data-destructive event. To
keep using it:
- **AltStore** can auto-refresh over Wi-Fi if your phone and PC (running
  AltServer) are on the same network periodically — set it and mostly
  forget it.
- **Sideloadly** has no background auto-refresh; re-run the same install
  steps with the same `.ipa` every ~7 days (a couple of minutes).
- A **paid** Apple Developer Program membership ($99/yr) removes the
  7-day limit entirely (signed apps last ~1 year) — not required for any
  of this to work, just more convenient if you end up using it long-term.

## Opening the app / using it

1. Plug the iPhone into the Windows PC via USB (Lightning/USB-C cable).
2. Open the ProxyApp on the phone; you'll see **Running** on
   `127.0.0.1:1080` with live connection/byte counters.
3. Leave the phone unlocked/open at first to confirm it works, then you
   can lock the screen — the audio keep-alive holds it open.
4. On Windows, run `usbmux-tunnel.exe` (Part 2) to forward your PC's
   SOCKS5 traffic to the phone's port 1080 over USB.
