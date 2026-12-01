import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:voicex_movil/storage/audio_importer.dart';
import 'package:voicex_movil/storage/mac_audio_fetcher.dart';
import 'package:voicex_movil/storage/mac_import_job.dart';

void main() {
  setUp(MacImportJob.reset);

  test(
    'a second start joins the run in progress instead of fetching again',
    () async {
      final gate = Completer<FetchResult>();
      var fetches = 0, announced = 0;

      final first = MacImportJob.start(
        fetch: (_) {
          fetches++;
          return gate.future;
        },
        import: () async => const ImportResult(3, 0, []),
        onDone: (_) => announced++,
      );
      final second = MacImportJob.start(
        fetch: (_) {
          fetches++;
          return gate.future;
        },
        import: () async => ImportResult.empty,
        onDone: (_) => announced++,
      );

      expect(identical(first, second), isTrue);
      gate.complete(const FetchResult(3, []));
      final outcome = await second;

      expect(fetches, 1);
      expect(announced, 1, reason: 'one summary per run, not per screen');
      expect(outcome.import.imported, 3);
      expect(MacImportJob.running, isNull);
    },
  );

  test('progress is visible while it runs and cleared at the end', () async {
    final gate = Completer<FetchResult>();
    final run = MacImportJob.start(
      fetch: (onProgress) {
        onProgress(2, 10);
        return gate.future;
      },
      import: () async => ImportResult.empty,
    );
    await Future<void>.delayed(Duration.zero);
    expect(MacImportJob.progress.value, (done: 2, total: 10));

    gate.complete(const FetchResult(0, []));
    await run;
    expect(MacImportJob.progress.value, isNull);
  });

  test('a failed fetch still imports what already reached the inbox', () async {
    var imported = false;
    final outcome = await MacImportJob.start(
      fetch: (_) async => throw StateError('sin red'),
      import: () async {
        imported = true;
        return const ImportResult(5, 0, []);
      },
    );
    expect(imported, isTrue);
    expect(outcome.import.imported, 5);
    expect(outcome.fetch.problems, isNotEmpty);
  });
}
