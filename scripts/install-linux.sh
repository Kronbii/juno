#!/usr/bin/env bash
# Builds Juno for this Linux desktop and installs it for the current user:
#   ~/.local/share/juno                        the app (~/.local/share/juno/juno)
#   ~/.local/share/juno.previous               the bundle it replaced, kept for rolling back
#   ~/.local/share/applications/juno.desktop   the launcher entry (Activities, app grid)
#
# Run it from a clean checkout with supabase.json filled in (README, "Sync"):
#   scripts/install-linux.sh
# It refuses to run if supabase.json is missing (the app would build with sync off),
# if Juno is running (its files would change under it), or if the working tree has
# uncommitted changes (the build is labelled with the commit, so it must be that commit).
#
# Roll back to the bundle it replaced:
#   rm -rf ~/.local/share/juno && mv ~/.local/share/juno.previous ~/.local/share/juno
set -euo pipefail

refuse() {
  printf 'install-linux: %s\n' "$@" >&2
  exit 1
}

# Stops before building if anything would make the install wrong. Run in the repo root.
preflight() {
  [ -f supabase.json ] || refuse "supabase.json is missing." \
    "Copy supabase.example.json to supabase.json and fill in the project URL and anon key."
  if ! grep -q '"SUPABASE_URL"' supabase.json || ! grep -q '"SUPABASE_ANON_KEY"' supabase.json; then
    refuse "supabase.json needs both SUPABASE_URL and SUPABASE_ANON_KEY (see supabase.example.json)."
  fi
  if pgrep -x juno >/dev/null; then
    refuse "Juno is running. Quit it, then run this again."
  fi
  local dirty
  dirty=$(git status --porcelain)
  [ -z "$dirty" ] || refuse "The working tree has uncommitted changes:" "$dirty" \
    "Commit or stash them first, so the build is the commit it's labelled with."
  command -v flutter >/dev/null || refuse "flutter isn't on PATH."
}

# Where flutter build linux puts the bundle on this machine.
bundle_dir() {
  case "$(uname -m)" in
    aarch64 | arm64) echo build/linux/arm64/release/bundle ;;
    *) echo build/linux/x64/release/bundle ;;
  esac
}

# The launcher entry for the app at $1.
desktop_entry() {
  local exec="$1"
  case "$exec" in *[[:space:]]*) exec="\"$exec\"" ;; esac
  cat <<EOF
[Desktop Entry]
Type=Application
Name=Juno
Comment=Personal and household finance tracker
Exec=$exec
Icon=juno
Terminal=false
Categories=Finance;Office;
StartupNotify=true
StartupWMClass=juno
EOF
}

# Copies bundle $1 to $2, moving what was at $2 to $2.previous (replacing the older one).
# The copy is made first, so the app is only missing for the two renames.
install_bundle() {
  local bundle="$1" dest="$2"
  rm -rf "$dest.new"
  mkdir -p "$(dirname "$dest")"
  cp -a "$bundle" "$dest.new"
  if [ -e "$dest" ]; then
    rm -rf "$dest.previous"
    mv "$dest" "$dest.previous"
  fi
  mv "$dest.new" "$dest"
}

# Writes the launcher entry for app $2 to $1 in one step (temp file, then rename).
write_desktop() {
  local file="$1" tmp
  mkdir -p "$(dirname "$file")"
  tmp=$(mktemp "$file.XXXXXX")
  desktop_entry "$2" >"$tmp"
  chmod 644 "$tmp"
  mv -f "$tmp" "$file"
}

# Whether the icon theme under $1 already has an icon for Icon=juno, at any size.
has_icon() { compgen -G "$1/hicolor/*/apps/juno.png" >/dev/null; }

# Installs the app icon (1024 px; the desktop scales it) for Icon=juno under $1.
install_icon() {
  mkdir -p "$1/hicolor/512x512/apps"
  cp assets/icon/icon-rounded.png "$1/hicolor/512x512/apps/juno.png"
}

main() {
  cd "$(dirname "$0")/.."
  preflight

  local sha data app apps bundle
  sha=$(git rev-parse --short HEAD)
  data="$HOME/.local/share"
  app="$data/juno"
  apps="$data/applications"

  echo "› building Juno $sha (release, sync settings from supabase.json)"
  flutter build linux --release --dart-define-from-file=supabase.json --dart-define=GIT_SHA="$sha"
  bundle=$(bundle_dir)
  [ -x "$bundle/juno" ] || refuse "The build finished but $bundle/juno isn't there."

  install_bundle "$bundle" "$app"
  write_desktop "$apps/juno.desktop" "$app/juno"
  local icon="already installed"
  if ! has_icon "$data/icons"; then
    install_icon "$data/icons"
    icon="installed in $data/icons/hicolor/512x512/apps"
  fi
  if command -v update-desktop-database >/dev/null; then update-desktop-database "$apps" 2>/dev/null || true; fi

  echo
  echo "✓ Installed Juno build $sha"
  echo "  app       $app/juno"
  if [ -e "$app.previous" ]; then
    echo "  previous  $app.previous"
    echo "            roll back: rm -rf $app && mv $app.previous $app"
  fi
  echo "  launcher  $apps/juno.desktop"
  echo "  icon      $icon"
}

# Sourced for its functions when testing; installs otherwise.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
