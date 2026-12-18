/// The commit this build was made from, as a short sha. The build scripts pass
/// it with `--dart-define=GIT_SHA=...`: scripts/install-linux.sh for the
/// desktop, .github/workflows/ios.yml for the iPhone. Empty under `flutter run`
/// and in tests.
const gitSha = String.fromEnvironment('GIT_SHA');

/// How to name this build to a person, e.g. in Settings: "build 1a2b3c4", or
/// "dev build" when it wasn't made by one of the build scripts. A full sha is
/// shortened to seven characters.
String buildLabel([String sha = gitSha]) {
  final s = sha.trim();
  if (s.isEmpty) return 'dev build';
  return 'build ${s.length > 12 ? s.substring(0, 7) : s}';
}
