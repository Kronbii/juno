# Juno.

A personal and household finance tracker for the Linux desktop and iPhone. It's local-first, and Supabase sync is optional.

- **Track** expenses, income and transfers across accounts. Every entry is marked **Personal** or **Household**, so you can see how much goes to each.
- **Insights:** where your money went this month, what changed compared with the same point last month, six-month trends, top places, and recurring costs.
- **Plan:** monthly budgets per category or per scope, savings goals with contributions, and recurring entries that log themselves on their due date.
- **Import** a bank CSV. Juno guesses the columns, learns your categories, skips rows it has already seen, and lets you undo an import. **Export** writes everything to CSV.
- **Log without opening the app** (iPhone): Juno's App Intents (**Log purchase**, **Log expense**, **Log by sentence**) work from Siri ("Log a purchase in Juno"), the Shortcuts app, Back Tap and the Action Button. Entries wait in a small inbox on the phone that Juno imports the next time it opens or resumes. See [docs/ios-setup.md](docs/ios-setup.md) and [docs/back-tap-shortcut.md](docs/back-tap-shortcut.md).
- **Currencies:** accounts can hold LBP (or EUR and others) at rates you set. Totals stay in USD, and each entry keeps the USD value it was logged at.
- **Tags** cut across categories, for things like `#trip-istanbul` or `#gift`. You can filter Activity by tag, and Insights totals spending per tag.
- **Receipts:** attach a photo to any entry (camera or library on iPhone, a file on desktop). Receipts sync through Supabase Storage.
- **Net worth over time:** a 12-month history rebuilt from your accounts and entries.
- **Reminders:** a notification on the day a recurring bill is due, plus budget alerts at 80% and 100%.
- **Face ID lock** (iPhone): Juno asks on open and after a minute in the background.
- **Excel and Notion imports:** `.xlsx` workbooks (with a sheet picker) and Notion CSV exports. If the file has a Category column, its values are matched to your categories.

## Run

Requires Flutter ≥ 3.38.

```sh
flutter pub get
dart run build_runner build          # drift codegen, after any table change
flutter run -d linux                 # desktop
```

There is no Mac in this setup: the iPhone app is built by GitHub Actions and installed from the Linux laptop (see [iPhone](#iphone) below).

Keyboard shortcuts on desktop:
- `N` opens a new entry.
- `Ctrl+1`…`5` switch tabs.
- In the entry sheet, type digits directly and press `Enter` to save.

Debug builds have **Settings → Data → Load sample data**, which adds four months of demo entries so you can explore the app.

## Sync (optional)

Without configuration Juno runs local-only. To sync your desktop and phone:

1. Create a Supabase project.
2. Run the migrations in [`supabase/migrations/`](supabase/migrations/) in order, either in the SQL editor or with `npx supabase db push` (timestamped files, linked project). They create the tables, row-level security, the cursor triggers and the private `receipts` storage bucket.
3. Copy `supabase.example.json` to `supabase.json` (it's gitignored) and fill in the project URL and the anon/publishable key.
4. Run with `flutter run --dart-define-from-file=supabase.json`, and pass the same flag to `flutter build` (`scripts/install-linux.sh` does). For the iPhone build, set the same two values as the GitHub repository secrets `SUPABASE_URL` and `SUPABASE_ANON_KEY`; the build stops with an error if either is empty.
5. Go to **Settings → Cloud sync**, create an account and sign in on each device.

How sync works:
- Every row carries `updated_at` and a soft-delete `deleted_at`.
- Each round pushes local dirty rows, then pulls server changes since a per-table cursor (`server_updated_at`, stamped by the server).
- Conflicts resolve last-write-wins.
- Seeded categories and recurring occurrences have deterministic ids, so two devices converge instead of creating duplicates.

## Linux desktop (install)

From a clean checkout with `supabase.json` filled in:

```sh
scripts/install-linux.sh
```

It builds the release bundle (labelled with the current commit), installs it to `~/.local/share/juno`, keeps the bundle it replaced in `~/.local/share/juno.previous`, and writes the launcher entry `~/.local/share/applications/juno.desktop`. It refuses to run without `supabase.json`, while Juno is running, or with uncommitted changes. To go back to the previous bundle:

```sh
rm -rf ~/.local/share/juno && mv ~/.local/share/juno.previous ~/.local/share/juno
```

## iPhone

There's no Mac and no paid Apple account. The app reaches the phone like this:

1. **CI** (`.github/workflows/ci.yml`) runs on every push to any branch and on pull requests.
2. When CI passes on `main`, **`.github/workflows/ios.yml`** builds an unsigned IPA from the tested commit and keeps it as the `Juno-ipa` artifact for 90 days. It can also be started by hand for another branch.
3. On the laptop, the **`juno-ios-refresh`** user service (`scripts/juno-ios-refresh`) downloads the newest successful build. When the iPhone is plugged in over USB, it signs and installs it with **xtool**, using a free Apple ID.
4. A free Apple ID signature lasts **7 days**; after that Juno stops opening until it's reinstalled. Plugging the phone in renews it: the service reinstalls any install 3 or more days old. From day 5 it sends a desktop notification once a day while the phone isn't plugged in.

`scripts/juno-ios-use <branch>` picks which branch's builds it installs. Setup, rollback and troubleshooting are in [docs/ios-setup.md](docs/ios-setup.md). After changing the script, reinstall it:

```sh
install -m755 scripts/juno-ios-refresh ~/.local/bin/ && systemctl --user restart juno-ios-refresh
```

The `juno://` URL scheme is registered in `ios/Runner/Info.plist`.

**Not built yet:** a home-screen widget, Lock Screen widgets and a Control Center control. Their Swift is in `ios/JunoWidget/`, but no Xcode target builds it, so the app on the phone has none of them.

## Layout

```
lib/
  app/            router, adaptive shell (pill nav on phones, rail on desktop)
  core/ui/        design system: tokens, type, J* components
  core/db/        drift tables, Ledger (all reads and writes), seed, demo
  core/sync/      Supabase sync engine (SyncCore is testable with a fake remote)
  core/deeplink/  juno://add parsing and handling
  features/       home, activity, add, insights, plan, import, settings
ios/Shared/       App Intents (built into the app)
ios/JunoWidget/   widget Swift, not built yet (in no Xcode target)
scripts/          check.sh (CI's checks), install-linux.sh, juno-ios-refresh (+ .service), juno-ios-use
supabase/         server schema
test/             logic + sync tests; screenshots_test renders every screen
```

Before pushing, run `scripts/check.sh`. It runs exactly what CI runs: generated code, formatting, analysis with infos counted as failures, and every test. To have it run automatically on each push, enable the hook once per clone with `git config core.hooksPath .githooks` (it works from git worktrees too).

Visual check: `flutter test test/screenshots_test.dart --update-goldens --run-skipped` writes PNGs of every screen at phone and desktop sizes, light and dark, to `test/goldens/`.

## Design

The look combines three earlier projects:
- **Bikey:** an instrument-style frame. Structure comes from 1px hairlines rather than fills, a short accent tick sits above caps labels, the floating pill nav shows a label only on the active tab, and every figure is set in mono.
- **Lazpress:** the type system. Manrope for words, one Instrument Serif italic word per heading, and JetBrains Mono for data. Anything you can press is a pill.
- **Tayseer:** the warm dark palette, burgundy on near-black with cream ink.

Chart colours are a categorical palette validated for colour-blind separation against both surfaces.

Built by Rami Kronbi, engineer in Beirut — [ramikronbi.com](https://ramikronbi.com)
