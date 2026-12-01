import 'package:flutter/foundation.dart';

import 'audio_importer.dart';
import 'mac_audio_fetcher.dart';

/// What a whole "Importar audios del Mac" run did: the network fetch and the
/// import that follows it.
class MacImportOutcome {
  final FetchResult fetch;
  final ImportResult import;

  const MacImportOutcome(this.fetch, this.import);

  bool get nothingFound => import.nothingFound && fetch.problems.isEmpty;
}

/// The one import from the Mac that may be running, owned by the app rather
/// than by the screen that started it.
///
/// It used to live in the downloads screen's state. Leaving the screen did not
/// stop it, but it lost the counter and the final summary, and coming back
/// showed the button enabled again: a second tap started a second fetch of the
/// same files alongside the first. Here a second [start] joins the run in
/// progress instead, and [progress] is there for whoever opens the screen
/// later.
///
/// It is still not a background service: Android may stop it if the app is
/// sent away for long. What was fetched stays in the inbox and the next run
/// imports it.
class MacImportJob {
  MacImportJob._();

  /// Files fetched so far and how many there are; null when nothing runs.
  /// `total` is 0 while the Mac is still being asked what it has.
  static final progress = ValueNotifier<({int done, int total})?>(null);

  static Future<MacImportOutcome>? _running;

  /// The run in progress, to wait for its outcome; null when idle.
  static Future<MacImportOutcome>? get running => _running;

  /// Starts a run, or returns the one already going.
  ///
  /// [onDone] is called once with the outcome, and only for the run this call
  /// started: a call that joins a running import gets the same future but
  /// does not register a second announcement.
  static Future<MacImportOutcome> start({
    required Future<FetchResult> Function(
      void Function(int done, int total) onProgress,
    )
    fetch,
    required Future<ImportResult> Function() import,
    void Function(MacImportOutcome outcome)? onDone,
  }) {
    final current = _running;
    if (current != null) return current;

    final run = _run(fetch, import, onDone);
    _running = run;
    return run;
  }

  static Future<MacImportOutcome> _run(
    Future<FetchResult> Function(void Function(int, int)) fetch,
    Future<ImportResult> Function() import,
    void Function(MacImportOutcome)? onDone,
  ) async {
    progress.value = (done: 0, total: 0);
    try {
      // The fetch is allowed to fail as a whole: what is already in the inbox
      // (a cable push, an earlier partial fetch) is still worth importing.
      FetchResult fetched;
      try {
        fetched = await fetch(
          (done, total) => progress.value = (done: done, total: total),
        );
      } catch (e) {
        fetched = FetchResult(0, [
          'No se pudo traer del Mac (${e.runtimeType}); se importó lo que '
              'ya había llegado.',
        ]);
      }
      final outcome = MacImportOutcome(fetched, await import());
      onDone?.call(outcome);
      return outcome;
    } finally {
      progress.value = null;
      _running = null;
    }
  }

  /// Forgets any run, for tests.
  @visibleForTesting
  static void reset() {
    _running = null;
    progress.value = null;
  }
}
