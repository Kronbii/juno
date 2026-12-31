# Juno on the iPhone

There is no Mac and no paid Apple developer account. GitHub builds the app, and the Linux laptop signs it with a free Apple ID and installs it over USB with [xtool](https://github.com/xtool-org/xtool).

## How a build reaches the phone

1. **CI** (`.github/workflows/ci.yml`) runs on every push to any branch and on pull requests.
2. **iOS build** (`.github/workflows/ios.yml`) starts when CI passes on a push to `main`. It builds an unsigned IPA from the commit CI tested and keeps it as the `Juno-ipa` artifact for 90 days. The build number is the run number, and the app is labelled with the commit. It stops straight away if the `SUPABASE_URL` or `SUPABASE_ANON_KEY` repository secret is empty.
3. **The laptop service** `juno-ios-refresh` (`scripts/juno-ios-refresh`, a systemd user service) looks for the phone every 20 seconds. When the iPhone is plugged in, it downloads the newest successful iOS build for the branch it follows (`main` unless changed), and installs it with `xtool install` if it isn't the build already on the phone.
4. **Signing lasts 7 days.** A free Apple ID signs apps for a week; after that Juno stops opening until it's installed again. Plugging the phone in renews it: the service reinstalls any install that is 3 or more days old, so plugging in every few days is enough.

What the service tells you, as desktop notifications:
- when it installs, and "Done. Juno is good for another 7 days." when it's finished;
- if an install fails, once, quoting xtool's error. It keeps retrying while the phone stays plugged in, after 1, 2, 5 and 10 minutes, then every 15 minutes. Unplugging and plugging in again retries at once. The phone is usually locked, or hasn't trusted the laptop yet. "The signing server is overloaded" is `ani.sidestore.io`, the free public server xtool needs to sign: `scripts/xtool-patient` already asks it again for up to 45 seconds per request, so there is nothing to do but wait;
- from 5 days after the last install, once a day while no iPhone is connected: how many days are left before Juno stops opening, "today" on the last day, and "Juno no longer opens until you plug in the phone" once it has run out.

## One-time setup on the laptop

1. Install xtool and sign it in to your Apple ID with `xtool auth login` (`xtool auth status` shows whether it is).
2. Install libimobiledevice and usbmuxd (they provide `idevice_id` and `ideviceinfo`), and sign in to GitHub with `gh auth login` so the service can download builds.
3. Install the service:
   ```sh
   install -m755 scripts/juno-ios-refresh scripts/xtool-patient scripts/juno-ios-use ~/.local/bin/
   install -Dm644 scripts/juno-ios-refresh.service ~/.config/systemd/user/juno-ios-refresh.service
   systemctl --user daemon-reload
   systemctl --user enable --now juno-ios-refresh
   ```
4. Plug the phone in and tap **Trust** on it.

## One-time setup on the phone

After the first install, iOS won't open an app signed with a free account until you allow it:
1. **Settings → Privacy & Security → Developer Mode**: turn it on and restart when asked.
2. **Settings → General → VPN & Device Management**: tap your Apple ID under Developer App and trust it.

## Day to day

- Plug the phone in every few days, unlocked. The service does the rest.
- Check that it's running with `systemctl --user status juno-ios-refresh`. xtool's output from the last install attempt is in `~/.local/share/juno-ios/last.log` (the attempt before is `last.log.1`).
- After changing `scripts/juno-ios-refresh`, reinstall it:
  ```sh
  install -m755 scripts/juno-ios-refresh scripts/xtool-patient ~/.local/bin/ && systemctl --user restart juno-ios-refresh
  ```

## Trying another branch

1. Start the iOS build for that branch by hand: **Actions → iOS build → Run workflow** (the branch needs the current `ios.yml`).
2. On the laptop, `juno-ios-use <branch>` makes the service follow it; `juno-ios-use main` goes back. The phone gets that branch's newest build the next time it's plugged in. Juno's data on the phone is kept either way.

## Rolling back a bad build

The service keeps the two builds before the newest, in `~/.local/share/juno-ios`:

```sh
cd ~/.local/share/juno-ios
cp Juno.ipa.1 Juno.ipa        # or Juno.ipa.2 for the one before that
rm -f installed-run-id        # makes the service install Juno.ipa
```

Then unplug the phone and plug it in again. It stays on that build until GitHub has a newer successful one. Leave `run-id` alone: it's what stops the service downloading the bad build again.

## Logging without opening Juno

Juno's App Intents (`ios/Shared/JunoIntents.swift`) are built into the app, so every build has them:
- **Shortcuts app:** **Log purchase** (asks how much, what it was and who it was for), **Log expense** and **Log by sentence**, under Juno.
- **Siri:** "Log a purchase in Juno", "Tell Juno what I spent".
- **Action Button:** Settings → Action Button → Shortcut → choose Juno's **Log purchase**.
- **Back Tap:** see [back-tap-shortcut.md](back-tap-shortcut.md).

Each one saves the entry to a small inbox on the phone without opening Juno. Juno imports it the next time it opens or resumes, using the same matching as `juno://add`. Each entry keeps the intent's id, so nothing is imported twice, and sync then sends it to your other devices.

## Not built yet: widgets

The shipped app has **no home-screen widget, Lock Screen widget or Control Center control**. Their Swift is in `ios/JunoWidget/JunoWidget.swift`, but it is in no Xcode target, so no build includes it. Shipping it needs a widget extension target in `ios/Runner.xcodeproj` that the CI build compiles, and a way for the extension to share data with the app under xtool signing, which renames App Groups.
