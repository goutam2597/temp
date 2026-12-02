/// Server-aware clock. The server reports its time on login/heartbeat and we
/// keep the offset so queued events carry timestamps the backend agrees with.
class Clock {
  Duration _skew = Duration.zero;

  DateTime now() => DateTime.now().toUtc().add(_skew);

  int get skewSeconds => _skew.inSeconds;

  void syncWith(DateTime serverTime) {
    _skew = serverTime.toUtc().difference(DateTime.now().toUtc());
  }

  String nowIso() => now().toIso8601String();
}
