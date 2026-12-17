import 'package:file_selector/file_selector.dart';

class WebRtcHost {
  WebRtcHost(void Function() onChanged);
  bool get active => false;
  bool get connected => false;
  bool get uploads => false;
  set uploads(bool v) {}
  ({String title, double? ratio, String speed})? get transfer => null;
  String? get offerCode => null;
  String? get roomId => null;
  List<XFile> get files => const [];
  List<({String name, int size, List<int> bytes})> get received => const [];
  List<String> get events => const [];
  void clearEvents() {}
  Future<void> start() async {}
  Future<void> acceptAnswer(String code) async {}
  void addFiles(Iterable<XFile> items) {}
  void removeFile(XFile item) {}
  void clearFiles() {}
  void downloadReceived(({String name, int size, List<int> bytes}) item) {}
  Future<void> stop() async {}
}

class WebRtcGuest {
  WebRtcGuest(void Function() onChanged);
  bool get connected => false;
  bool get uploads => false;
  ({String title, double? ratio, String speed})? get transfer => null;
  String? get answerCode => null;
  List<Map<String, dynamic>> get files => const [];
  Future<void> joinOffer(String code) async {}
  Future<void> joinRoom(String roomId) async {}
  void requestFile(String id) {}
  Future<void> sendFile(XFile file) async {}
  Future<void> close() async {}
}
