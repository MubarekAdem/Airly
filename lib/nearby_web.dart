class Nearby {
  final void Function() changed;
  Nearby(this.changed);
  final hosts = <String, String>{};
  String? issue;

  Future<void> advertise(int port) async {}

  Future<void> browse() async {
    issue = 'Nearby discovery is unavailable in browsers. Paste the session link.';
    changed();
  }

  Future<void> close() async {
    hosts.clear();
    issue = null;
  }
}
