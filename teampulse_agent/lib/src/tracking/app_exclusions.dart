/// Apps the agent never reports and never shows in screenshots.
///
/// This list lives in the app, not on the server. Each entry is matched
/// against the lowercased executable name as a prefix, so `potplayer` covers
/// PotPlayerMini64.exe, PotPlayerMini.exe and PotPlayer64.exe; `brave` covers
/// brave.exe and `firefox` covers firefox.exe.
const List<String> localExcludedAppPrefixes = ['potplayer', 'brave', 'firefox'];

bool isLocallyExcludedApp(String? identifier) {
  if (identifier == null || identifier.isEmpty) return false;
  final id = identifier.toLowerCase();
  return localExcludedAppPrefixes.any(id.startsWith);
}
