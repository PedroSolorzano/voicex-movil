import 'dart:async';
import 'package:flutter/material.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import '../widgets/typography_sheet.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart' as ja;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';
import '../../config/settings.dart';
import '../../tts/tts_factory.dart';
import '../../epub/models.dart';
import '../../epub/search.dart';
import '../../epub/text_align.dart';
import '../../storage/offline_ahead.dart';
import '../providers/reader_provider.dart';
import '../providers/reading_stats_provider.dart';
import '../providers/settings_provider.dart';
import '../widgets/highlighted_text.dart';
import '../widgets/reader_theme.dart';
import '../widgets/reader_transport.dart';
import '../widgets/word_sheet.dart';

/// "41 min", "1 h 12 min". Used by both the download bar and its confirmation.
String _shortDuration(int seconds) {
  if (seconds < 60) return '$seconds s';
  final minutes = seconds ~/ 60;
  if (minutes < 60) return '$minutes min';
  return '${minutes ~/ 60} h ${minutes % 60} min';
}

/// Rough narration rate in characters per second at 1× for a neural voice.
/// Only used for the "time left" estimate, so approximate is fine.
const _charsPerSecond = 14.0;

/// Height of the listening bar: progress slider, the transport row with its
/// captions, and the status line. Summed from what is on screen rather than
/// measured, so it cannot oscillate between frames.
const _bottomChromeBase = 176.0;
const _shadowingRowHeight = 52.0;
const _downloadBlockHeight = 64.0;

/// How long after the last scroll event the reading position is persisted.
const _scrollSettleDelay = Duration(milliseconds: 900);

/// How much of a paragraph may hang off the top before it stops counting as
/// "where the reader is". 5 % of the viewport.
const _partiallyVisible = 0.05;

/// How much to pre-synthesize for offline listening.
/// `fromHere` es `chapter` recortado por donde va la lectura: mismo capítulo,
/// desde el párrafo actual. Se ofrece aparte y no reemplaza a `chapter` porque
/// quien leyó en silencio a veces sí quiere el capítulo entero para escucharlo
/// de nuevo desde el principio.
enum _DownloadScope { chapter, fromHere, ahead, book }

class ReaderScreen extends ConsumerStatefulWidget {
  final int bookId;

  /// Null when reached by deep link; resolved from the library on load.
  final String? filePath;

  const ReaderScreen({super.key, required this.bookId, this.filePath});

  @override
  ConsumerState<ReaderScreen> createState() => _ReaderScreenState();
}

class _ReaderScreenState extends ConsumerState<ReaderScreen> {
  final _scrollController = ItemScrollController();
  final _positionsListener = ItemPositionsListener.create();

  bool _chromeVisible = true;
  Timer? _scrollSettleTimer;

  /// True while an automatic scroll is animating.
  ///
  /// The auto-scroll fires its own scroll events, and acting on those was the
  /// bug behind "pausar y perder el sitio": the events queued a position update
  /// that landed *after* playback stopped and rewrote the position with the
  /// paragraph sitting above the one being read.
  bool _programmaticScroll = false;
  Timer? _programmaticScrollTimer;

  /// Separate from the book player: hearing one word must not move the
  /// listening position.
  final _wordPlayer = ja.AudioPlayer();
  int _lastParagraphIndex = -1;

  /// La paleta del último build, para vestir lo que se abre encima del libro.
  ReaderPalette _palette = ReaderPalette.sepia;

  /// Envuelve el contenido de una hoja con el tema del lector.
  ///
  /// `showModalBottomSheet` captura los InheritedWidget que hay entre el
  /// contexto que recibe y el Navigator, y el contexto de este State está por
  /// encima del `Theme` del lector. Envolver el contenido es más directo que
  /// andar buscando un contexto más abajo.
  ///
  /// El `Material` interno es necesario además del `Theme`: el fondo de la
  /// hoja lo pinta el `Material` que arma el propio `showModalBottomSheet`,
  /// leyendo el tema de *ese* contexto (el de la app), no el de este wrapper.
  /// Sin repintar la superficie, un texto pensado para paleta sepia (clara)
  /// caía sobre un fondo oscuro heredado del tema de la app en modo oscuro —
  /// letra casi negra sobre negro, invisible pese a que el valor sí se
  /// escribía (se veía en los resultados de la búsqueda, no en el campo).
  Widget _themed(Widget child) {
    final theme = readerThemeData(_palette);
    return Theme(
      data: theme,
      child: Material(color: theme.colorScheme.surface, child: child),
    );
  }

  @override
  void initState() {
    super.initState();
    _positionsListener.itemPositions.addListener(_onScroll);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      ref
          .read(readerProvider.notifier)
          .loadBook(widget.bookId, widget.filePath);
    });
  }

  /// Último valor aplicado, para no llamar al sistema en cada build.
  bool? _pantallaEncendida;

  /// Mantiene la pantalla despierta mientras se lee, si el ajuste lo pide.
  void _aplicarWakelock(bool activo) {
    if (_pantallaEncendida == activo) return;
    _pantallaEncendida = activo;
    unawaited(WakelockPlus.toggle(enable: activo));
  }

  @override
  void dispose() {
    // Salir del lector devuelve el teléfono a su comportamiento normal.
    unawaited(WakelockPlus.disable());
    _wordPlayer.dispose();
    _programmaticScrollTimer?.cancel();
    _scrollSettleTimer?.cancel();
    _positionsListener.itemPositions.removeListener(_onScroll);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  /// Tracks the topmost visible paragraph so silent reading advances the shared
  /// position. Without this, reading without audio saved nothing and reopening
  /// the book jumped back to wherever the audio had stopped.
  void _onScroll() {
    // Only a scroll the reader performed says anything about where they are.
    if (_programmaticScroll) return;

    final positions = _positionsListener.itemPositions.value;
    if (positions.isEmpty) return;

    // The first paragraph that is actually on screen, not merely clipping it.
    // Taking the topmost with any visible pixel picked the paragraph half
    // scrolled off the top, which is the one already read.
    final candidates =
        positions.where((p) => p.itemLeadingEdge >= -_partiallyVisible).toList()
          ..sort((a, b) => a.itemLeadingEdge.compareTo(b.itemLeadingEdge));
    if (candidates.isEmpty) return;
    final index = candidates.first.index;

    _scrollSettleTimer?.cancel();
    _scrollSettleTimer = Timer(_scrollSettleDelay, () {
      if (!mounted) return;
      ref.read(readerProvider.notifier).updateReadingPosition(index);
    });
  }

  /// Height reserved under the text for the floating controls.
  double _bottomChromeHeight(ReaderState reader) {
    var height = _bottomChromeBase;
    if (reader.highlightedSentence >= 0) height += _shadowingRowHeight;
    if (reader.isDownloading) height += _downloadBlockHeight;
    return height;
  }

  void _toggleChrome() {
    setState(() => _chromeVisible = !_chromeVisible);
    SystemChrome.setEnabledSystemUIMode(
      _chromeVisible ? SystemUiMode.edgeToEdge : SystemUiMode.immersiveSticky,
    );
  }

  void _scrollTo(int index, {double alignment = 0.15}) {
    if (!_scrollController.isAttached) return;

    // Suppress position tracking for the whole animation plus a margin: the
    // list keeps emitting settling events for a beat after it stops.
    const duration = Duration(milliseconds: 350);
    _programmaticScroll = true;
    _scrollSettleTimer?.cancel();
    _programmaticScrollTimer?.cancel();
    _programmaticScrollTimer = Timer(
      duration + const Duration(milliseconds: 250),
      () => _programmaticScroll = false,
    );

    _scrollController.scrollTo(
      index: index,
      alignment: alignment,
      duration: duration,
      curve: Curves.easeInOut,
    );
  }

  @override
  Widget build(BuildContext context) {
    final reader = ref.watch(readerProvider);
    final settings = ref.watch(settingsProvider).valueOrNull ?? AppSettings();
    final book = reader.book;

    _aplicarWakelock(settings.keepScreenOn);

    final palette = ReaderPalette.of(
      settings.readerTheme,
      MediaQuery.platformBrightnessOf(context),
    );
    _palette = palette;

    ref.listen<String?>(readingMilestoneProvider, (_, message) {
      if (message == null) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
      ref.read(readingMilestoneProvider.notifier).state = null;
    });

    ref.listen<int>(readerJumpProvider, (_, _) {
      final target = ref.read(readerProvider).paragraphIndex;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _lastParagraphIndex = target;
        _scrollTo(target);
      });
    });

    ref.listen<ReaderState>(readerProvider, (prev, next) {
      final startedPlaying =
          prev?.status != next.status && next.status == ReaderStatus.playing;

      // Playback started or stopped: drop anything the previous state queued,
      // so a pending update cannot be applied under the new one.
      if (prev?.status != next.status) {
        _scrollSettleTimer?.cancel();
      }

      final chapterChanged = prev?.chapterIndex != next.chapterIndex;
      final paragraphChanged = prev?.paragraphIndex != next.paragraphIndex;

      // Resuming brings the view back to what is being read. Without this,
      // scrolling away and pressing play left the highlight off screen: the
      // paragraph had not changed, so nothing scrolled.
      if (startedPlaying && settings.followAudioScroll) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _lastParagraphIndex = next.paragraphIndex;
          _scrollTo(next.paragraphIndex);
        });
        return;
      }

      if (!chapterChanged && !paragraphChanged) return;

      // Follow along only while audio drives the position; during silent
      // reading the user owns the scroll.
      final shouldFollow =
          chapterChanged || (settings.followAudioScroll && next.isOnAudio);
      if (shouldFollow && next.paragraphIndex != _lastParagraphIndex) {
        _lastParagraphIndex = next.paragraphIndex;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _scrollTo(next.paragraphIndex);
        });
      }
    });

    if (book == null) {
      return Scaffold(
        appBar: reader.status == ReaderStatus.error ? AppBar() : null,
        body: Center(
          child: reader.status == ReaderStatus.error
              ? Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.error_outline,
                        size: 48,
                        color: Colors.red,
                      ),
                      const SizedBox(height: 16),
                      Text(reader.statusMessage, textAlign: TextAlign.center),
                    ],
                  ),
                )
              : const CircularProgressIndicator(),
        ),
      );
    }

    if (book.chapters.isEmpty) {
      return Scaffold(
        appBar: AppBar(title: Text(book.title)),
        body: const Center(child: Text('El libro no tiene capítulos legibles')),
      );
    }

    final chapter = reader.currentChapter;
    final paragraphs = chapter?.paragraphs ?? const <Paragraph>[];

    final scaffold = Scaffold(
      backgroundColor: palette.background,
      body: Stack(
        children: [
          // ── Reading surface ─────────────────────────────────────────────
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: _toggleChrome,
              child: paragraphs.isEmpty
                  ? Center(
                      child: Text(
                        'Sin contenido',
                        style: TextStyle(color: palette.muted),
                      ),
                    )
                  : ScrollablePositionedList.builder(
                      itemScrollController: _scrollController,
                      itemPositionsListener: _positionsListener,
                      itemCount: paragraphs.length,
                      padding: EdgeInsets.only(
                        left: settings.margin,
                        right: settings.margin,
                        // The top bar is a row of 48 dp icon buttons plus its
                        // own padding; 64 left the first line grazing it.
                        top: MediaQuery.paddingOf(context).top + 80,
                        // Must clear the whole bottom bar, which grows with the
                        // practice row and the download progress. Too little and
                        // the last lines of a chapter sit under the controls.
                        bottom:
                            MediaQuery.paddingOf(context).bottom +
                            _bottomChromeHeight(reader),
                      ),
                      itemBuilder: (_, i) {
                        final para = paragraphs[i];
                        final isActive = i == reader.paragraphIndex;
                        return _ParagraphTile(
                          para: para,
                          isActive: isActive,
                          sentenceRange: isActive
                              ? _rangeForSentence(
                                  reader.sentenceRanges,
                                  reader.highlightedSentence,
                                )
                              : null,
                          wordRange: isActive ? reader.activeWord : null,
                          settings: settings,
                          palette: palette,
                          onWordLongPress: (word) => _showWordSheet(
                            context,
                            word,
                            book.language,
                            i,
                            para,
                          ),
                        );
                      },
                    ),
            ),
          ),

          // ── Chrome ──────────────────────────────────────────────────────
          AnimatedPositioned(
            duration: const Duration(milliseconds: 200),
            curve: Curves.easeOut,
            top: _chromeVisible ? 0 : -140,
            left: 0,
            right: 0,
            child: _TopBar(
              title: chapter?.title ?? book.title,
              palette: palette,
              onBack: () => context.pop(),
              onToc: () => _showToc(context),
              onTypography: () =>
                  showTypographySheet(context, theme: readerThemeData(palette)),
              isDownloading: reader.isDownloading,
              onAction: _onTopAction,
            ),
          ),

          AnimatedPositioned(
            duration: const Duration(milliseconds: 200),
            curve: Curves.easeOut,
            // Hidden by its own height: a fixed offset fell short of the bar
            // at its tallest (download + shadowing row) and left it peeking.
            // The 16 dp cover the elevation shadow.
            bottom: _chromeVisible
                ? 0
                : -(_bottomChromeHeight(reader) +
                      MediaQuery.paddingOf(context).bottom +
                      16),
            left: 0,
            right: 0,
            child: _BottomBar(
              reader: reader,
              settings: settings,
              palette: palette,
              notifier: ref.read(readerProvider.notifier),
              onSpeedChanged: (speed) async {
                final updated = settings.copyWith(playbackSpeed: speed);
                await ref.read(settingsProvider.notifier).save(updated);
                await ref.read(readerProvider.notifier).setSpeed(speed);
              },
            ),
          ),
        ],
      ),
    );

    // Viste lo que se dibuja dentro del lector -- los menús desplegables, que
    // sí capturan el tema desde su sitio en el árbol. Las hojas van aparte con
    // `_themed`: se abren con el contexto de este State, que está por encima.
    return Theme(data: readerThemeData(palette), child: scaffold);
  }

  void _onTopAction(_TopAction action) {
    switch (action) {
      case _TopAction.search:
        _showSearch(context);
      case _TopAction.addBookmark:
        unawaited(_addBookmark(context));
      case _TopAction.bookmarks:
        unawaited(_showBookmarks(context));
      case _TopAction.download:
        _showDownloadSheet(context);
      case _TopAction.cancelDownload:
        ref.read(readerProvider.notifier).cancelDownload();
      case _TopAction.settings:
        // Back from Ajustes the engine, the voice or the downloads may have
        // changed (importing the Mac's audio lives there): recount.
        unawaited(context.push('/settings').then((_) =>
            ref.read(readerProvider.notifier).refreshDownloadedCount()));
    }
  }

  /// Las opciones de descarga, en una hoja y no en un submenú: Material no
  /// anida un menú dentro de otro sin que el de fuera se cierre antes.
  void _showDownloadSheet(BuildContext context) {
    final reader = ref.read(readerProvider);
    final settings = ref.read(settingsProvider).valueOrNull ?? AppSettings();
    showModalBottomSheet(
      context: context,
      builder: (ctx) => _themed(
        SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  'Descargar para escuchar sin conexión',
                  style: Theme.of(ctx).textTheme.titleMedium,
                ),
              ),
              const Divider(height: 1),
              for (final opcion in <(_DownloadScope, String)>[
                (_DownloadScope.chapter, 'Este capítulo (completo)'),
                // En el párrafo 0, "desde aquí" y "este capítulo" son la misma
                // descarga: ofrecer las dos solo obliga a elegir entre opciones
                // idénticas.
                if (reader.paragraphIndex > 0)
                  (
                    _DownloadScope.fromHere,
                    'Desde aquí hasta el final del capítulo',
                  ),
                // Cuenta el capítulo en el que estás: `downloadChapters` arranca en
                // él. Decir "los próximos" sin número dejaba creer que eran los
                // siguientes, y en una novela con capítulos de horas son horas de más.
                (
                  _DownloadScope.ahead,
                  'Este capítulo y los siguientes (${settings.prefetchChapters} en total)',
                ),
                (_DownloadScope.book, 'Libro completo'),
              ])
                ListTile(
                  leading: const Icon(Icons.download_outlined),
                  title: Text(opcion.$2),
                  onTap: () {
                    Navigator.pop(ctx);
                    unawaited(_download(context, opcion.$1, settings));
                  },
                ),
              if (reader.book?.id != null) ...[
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.folder_open_outlined),
                  title: const Text('Ver y borrar lo descargado de este libro'),
                  onTap: () {
                    Navigator.pop(ctx);
                    context.push('/downloads/${reader.book!.id}');
                  },
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// Pre-synthesizes audio so it can be heard away from the home server.
  Future<void> _download(
    BuildContext context,
    _DownloadScope scope,
    AppSettings settings,
  ) async {
    final notifier = ref.read(readerProvider.notifier);
    final reader = ref.read(readerProvider);
    final chapters = reader.book?.chapters.length ?? 0;
    final from = reader.chapterIndex;

    final (count, label) = switch (scope) {
      _DownloadScope.chapter => (1, 'este capítulo'),
      _DownloadScope.fromHere => (1, 'desde aquí hasta el final del capítulo'),
      _DownloadScope.ahead => (
        settings.prefetchChapters,
        'este capítulo y los siguientes (${settings.prefetchChapters} en total)',
      ),
      _DownloadScope.book => (chapters - from, 'el resto del libro'),
    };
    final fromParagraph = scope == _DownloadScope.fromHere
        ? reader.paragraphIndex
        : 0;

    // Estimate before starting: chapters in this book run to ~450 paragraphs,
    // so even "the next three" is over an hour with Kokoro. Confirm whenever
    // that is more than a couple of minutes, not just for a whole book.
    final book = reader.book;
    var paragraphs = 0;
    if (book != null) {
      for (var c = from; c < (from + count).clamp(0, chapters); c++) {
        paragraphs +=
            book.chapters[c].paragraphs.length -
            (c == from ? fromParagraph : 0);
      }
    }
    // Se resuelve el motor **antes** de empezar, no en el primer párrafo: una
    // descarga larga hacia el motor equivocado no se descubría hasta ponerse a
    // escuchar, horas después. El sondeo queda cacheado, así que no cuesta una
    // ida de más a la red.
    final engine = await notifier.resolveDownloadEngine();
    final replaced = engine != settings.ttsProvider;

    // Con el motor real, no con el elegido: Edge es un orden de magnitud más
    // rápido que F5, y un estimado hecho con el que no va a correr no sirve.
    final estimate =
        (paragraphs *
                ReaderNotifier.estimatedSecondsPerParagraph(
                  settings.copyWith(ttsProvider: engine),
                ))
            .round();

    final cost =
        'Son $paragraphs párrafos: alrededor de '
        '${_shortDuration(estimate)} de síntesis con ${providerLabel(engine)}, '
        'y unos ${(paragraphs * 0.25).round()} MB.';

    // Un repliegue siempre se pregunta, dure lo que dure: el problema no es el
    // tiempo sino que el audio queda guardado bajo otro motor y no se usará
    // cuando vuelva el elegido.
    if (replaced || estimate > 120) {
      if (!context.mounted) return;
      final ok = await showDialog<bool>(
        context: context,
        builder: (_) => AlertDialog(
          title: Text('Descargar $label'),
          content: Text(
            replaced
                ? '${providerLabel(settings.ttsProvider)} no está disponible '
                      'ahora, así que esto se descargaría con '
                      '${providerLabel(engine)} — otra voz, y guardada aparte: '
                      'cuando ${providerLabel(settings.ttsProvider)} vuelva, esta '
                      'descarga no se va a usar.\n\n$cost'
                : '$cost\n\nConviene dejar la app abierta mientras tanto.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancelar'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(replaced ? 'Descargar igual' : 'Descargar'),
            ),
          ],
        ),
      );
      if (ok != true) return;
    }

    if (!context.mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.showSnackBar(SnackBar(content: Text('Descargando $label…')));
    final ran = await notifier.downloadChapters(
      from,
      count,
      fromParagraph: fromParagraph,
    );
    if (!ran) return;

    // Y al terminar, decir con qué se descargó de verdad. El aviso de repliegue
    // vivía solo dentro de la barra de progreso, así que una descarga que
    // cambió de motor terminaba idéntica a una limpia y el hallazgo llegaba
    // horas después, al escuchar la voz equivocada.
    final summary = ref.read(readerProvider).downloadSummary;
    if (summary.isEmpty) return;
    messenger.showSnackBar(
      SnackBar(
        content: Text(summary),
        duration: Duration(seconds: summary.length > 60 ? 8 : 4),
      ),
    );
  }

  /// Long-pressing a word offers to hear it, define it, or send it elsewhere.
  Future<void> _showWordSheet(
    BuildContext context,
    ({String text, int offset}) word,
    String language,
    int paragraphIndex,
    Paragraph para,
  ) {
    return showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      showDragHandle: false,
      builder: (_) => _themed(
        WordSheet(
          word: word.text,
          language: language,
          paragraph: para,
          offset: word.offset,
          onPronounce: () => _pronounceWord(word),
          onReadFromHere: () {
            Navigator.pop(context);
            unawaited(_readFromParagraph(paragraphIndex));
          },
        ),
      ),
    );
  }

  /// Lleva la lectura a un párrafo y la arranca ahí.
  ///
  /// Vive detrás de la pulsación larga, no del toque. Como toque era el gesto
  /// más fácil de hacer sin querer: un roce con el pulgar mientras sonaba el
  /// libro lo callaba y reescribía la posición guardada.
  Future<void> _readFromParagraph(int index) async {
    final notifier = ref.read(readerProvider.notifier);
    await notifier.navigateParagraph(index);
    await notifier.play();
  }

  /// Prefers the clip already on disk — instant and offline — and only asks the
  /// engine to synthesize the word when this paragraph has no audio yet.
  Future<bool> _pronounceWord(({String text, int offset}) word) async {
    final notifier = ref.read(readerProvider.notifier);

    final clip = notifier.wordClipAt(word.offset);
    if (clip != null) {
      try {
        await _wordPlayer.setAudioSource(
          ja.ClippingAudioSource(
            child: ja.AudioSource.file(clip.path),
            start: Duration(milliseconds: clip.startMs),
            end: Duration(milliseconds: clip.endMs),
          ),
        );
        await _wordPlayer.play();
        return true;
      } catch (_) {
        // Fall through to synthesis rather than leaving the button dead.
      }
    }

    final path = await notifier.synthesizeWord(word.text);
    if (path == null) return false;
    try {
      await _wordPlayer.setFilePath(path);
      await _wordPlayer.play();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _addBookmark(BuildContext context) async {
    final id = await ref.read(readerProvider.notifier).addBookmark();
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: const Text('Marcador guardado'),
        // Guardar sigue siendo una sola pulsación; la nota es opcional y llega
        // después, que es cuando alguien sabe si tiene algo que decir.
        action: id == null
            ? null
            : SnackBarAction(
                label: 'Añadir nota',
                onPressed: () {
                  // This snackbar is hosted above the route, so it survives
                  // leaving the reader: by the time it is tapped this State can
                  // be gone and showDialog throws inside Navigator.of. The note
                  // is still reachable from the bookmarks sheet.
                  if (!mounted) return;
                  unawaited(_editBookmarkNote(context, id, null));
                },
              ),
      ),
    );
  }

  /// Pide el texto de una nota y lo guarda contra [id].
  ///
  /// Devuelve si se guardó y con qué texto, para que la hoja de marcadores
  /// pueda mostrarlo sin recargar la lista entera.
  Future<(bool, String?)> _editBookmarkNote(
    BuildContext context,
    int id,
    String? actual,
  ) async {
    final controller = TextEditingController(text: actual ?? '');
    final nota = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Nota del marcador'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLength: 280,
          maxLines: 3,
          minLines: 1,
          textCapitalization: TextCapitalization.sentences,
          decoration: const InputDecoration(
            hintText: 'Por qué marcaste este pasaje',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancelar'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, controller.text),
            child: const Text('Guardar'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (nota == null) return (false, actual);
    final limpia = nota.trim();
    final guardada = limpia.isEmpty ? null : limpia;
    await ref.read(readerProvider.notifier).updateBookmarkNote(id, guardada);
    return (true, guardada);
  }

  Future<void> _showBookmarks(BuildContext context) async {
    final bookmarks = await ref.read(readerProvider.notifier).getBookmarks();
    if (!context.mounted) return;
    showModalBottomSheet(
      context: context,
      builder: (_) => _themed(
        _BookmarksSheet(
          bookmarks: bookmarks,
          chapters: ref.read(readerProvider).book?.chapters ?? const [],
          onJump: (b) {
            Navigator.pop(context);
            ref
                .read(readerProvider.notifier)
                .jumpToBookmark(
                  b['chapter_index'] as int,
                  b['paragraph_index'] as int,
                  b['sentence_index'] as int? ?? 0,
                );
          },
          onDelete: (id) =>
              ref.read(readerProvider.notifier).deleteBookmark(id),
          onEditNote: (b) =>
              _editBookmarkNote(context, b['id'] as int, b['note'] as String?),
        ),
      ),
    );
  }

  /// Buscar dentro del libro, que hasta ahora solo se podía por título y autor
  /// en la biblioteca. El libro ya está troceado en párrafos en memoria, así
  /// que recorrerlo es barato.
  void _showSearch(BuildContext context) {
    final book = ref.read(readerProvider).book;
    if (book == null) return;
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (_) => DraggableScrollableSheet(
        initialChildSize: 0.8,
        minChildSize: 0.4,
        maxChildSize: 0.95,
        expand: false,
        builder: (ctx, scrollCtrl) => _themed(
          _SearchSheet(
            book: book,
            scrollController: scrollCtrl,
            onSelect: (hit) {
              Navigator.pop(context);
              // Sin arrancar el audio, igual que un marcador: buscar algo no
              // es pedir que te lo lean.
              unawaited(
                ref
                    .read(readerProvider.notifier)
                    .navigateChapter(
                      hit.chapterIndex,
                      paragraph: hit.paragraphIndex,
                    ),
              );
            },
          ),
        ),
      ),
    );
  }

  void _showToc(BuildContext context) {
    final reader = ref.read(readerProvider);
    final book = reader.book;
    if (book == null) return;
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (_) => DraggableScrollableSheet(
        initialChildSize: 0.6,
        minChildSize: 0.3,
        maxChildSize: 0.92,
        expand: false,
        builder: (ctx, scrollCtrl) => _themed(
          _TocSheet(
            chapters: book.chapters,
            currentIndex: reader.chapterIndex,
            scrollController: scrollCtrl,
            onSelect: (idx) {
              Navigator.pop(context);
              if (idx == reader.chapterIndex) return;
              final notifier = ref.read(readerProvider.notifier);
              jumpWithUndo(
                context,
                notifier,
                from: reader.globalParagraph,
                message: 'Saltaste a ${book.chapters[idx].title}',
                jump: () => notifier.navigateChapter(idx),
              );
            },
          ),
        ),
      ),
    );
  }
}

// ─── Paragraph ───────────────────────────────────────────────────────────────

/// Character range of [sentenceIndex] within the paragraph, if known.
(int, int)? _rangeForSentence(List<SentenceRange> ranges, int sentenceIndex) {
  if (sentenceIndex < 0) return null;
  for (final r in ranges) {
    if (r.index == sentenceIndex) return (r.start, r.end);
  }
  return null;
}

class _ParagraphTile extends StatefulWidget {
  final Paragraph para;
  final bool isActive;
  final (int, int)? sentenceRange;
  final (int, int)? wordRange;
  final AppSettings settings;
  final ReaderPalette palette;
  final ValueChanged<({String text, int offset})> onWordLongPress;

  const _ParagraphTile({
    required this.para,
    required this.isActive,
    required this.sentenceRange,
    required this.wordRange,
    required this.settings,
    required this.palette,
    required this.onWordLongPress,
  });

  @override
  State<_ParagraphTile> createState() => _ParagraphTileState();
}

class _ParagraphTileState extends State<_ParagraphTile> {
  final _textKey = GlobalKey();

  /// Maps a touch to the word under it, using the laid-out paragraph rather
  /// than a tappable span per word — which would make a whole chapter far more
  /// expensive to render.
  void _handleLongPress(LongPressStartDetails details) {
    final render = _textKey.currentContext?.findRenderObject();
    if (render is! RenderParagraph) return;

    final local = render.globalToLocal(details.globalPosition);
    final position = render.getPositionForOffset(local);
    final bounds = wordBoundaryAt(widget.para.rawText, position.offset);
    if (bounds == null) return;

    widget.onWordLongPress((
      text: widget.para.rawText.substring(bounds.$1, bounds.$2),
      offset: bounds.$1,
    ));
  }

  @override
  Widget build(BuildContext context) {
    final para = widget.para;
    final settings = widget.settings;
    final palette = widget.palette;
    final isActive = widget.isActive;

    final bodyStyle = readerBodyStyle(settings, palette);
    final headingStyle = readerHeadingStyle(settings, palette);

    Widget content;
    if (para.isHeading) {
      content = Padding(
        padding: const EdgeInsets.only(top: 20, bottom: 6),
        child: Text(para.rawText, key: _textKey, style: headingStyle),
      );
    } else if (isActive) {
      content = HighlightedText(
        rawText: para.rawText,
        sentenceRange: widget.sentenceRange,
        wordRange: widget.wordRange,
        baseStyle: bodyStyle,
        palette: palette,
        textKey: _textKey,
      );
    } else {
      content = Text(para.rawText, key: _textKey, style: bodyStyle);
    }

    return Semantics(
      label: para.isHeading ? 'Título: ${para.rawText}' : null,
      child: GestureDetector(
        onLongPressStart: _handleLongPress,
        // Sin `onTap` y translúcido para que el toque llegue al detector de
        // fondo, que es el que muestra y oculta los controles. Con `opaque`
        // más un `onTap` propio, este widget ganaba la arena de gestos: tocar
        // texto no alternaba nunca la barra -sólo acertarle a los márgenes o
        // al hueco entre párrafos- y encima movía la lectura y callaba el
        // audio, que es lo contrario de lo que hace cualquier otro lector.
        behavior: HitTestBehavior.translucent,
        child: Container(
          width: double.infinity,
          margin: const EdgeInsets.only(bottom: 14),
          padding: isActive
              ? const EdgeInsets.symmetric(horizontal: 8, vertical: 6)
              : const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          decoration: isActive && !para.isHeading
              ? BoxDecoration(
                  color: palette.activeParagraph,
                  borderRadius: BorderRadius.circular(8),
                )
              : null,
          child: content,
        ),
      ),
    );
  }
}

// ─── Top bar ─────────────────────────────────────────────────────────────────

/// Lo que se puede pedir desde la barra superior sin ser uno de los tres
/// botones que se quedaron fuera del menú.
enum _TopAction {
  search,
  addBookmark,
  bookmarks,
  download,
  cancelDownload,
  settings,
}

class _TopBar extends StatelessWidget {
  final String title;
  final ReaderPalette palette;
  final VoidCallback onBack, onToc, onTypography;
  final ValueChanged<_TopAction> onAction;
  final bool isDownloading;

  const _TopBar({
    required this.title,
    required this.palette,
    required this.onBack,
    required this.onToc,
    required this.onTypography,
    required this.onAction,
    required this.isDownloading,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      color: palette.background,
      elevation: 2,
      child: SafeArea(
        bottom: false,
        child: Row(
          children: [
            IconButton(
              icon: const Icon(Icons.arrow_back),
              tooltip: 'Volver',
              color: palette.text,
              onPressed: onBack,
            ),
            // Siete botones ocupaban 336 dp fijos, así que en un teléfono de
            // 360 al título le quedaban 24: el nombre del capítulo -lo único
            // que dice dónde estás- se reducía a "Ca…". Se quedan fuera del
            // menú solo los tres que se tocan a mitad de lectura.
            Expanded(
              child: Text(
                title,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: palette.text,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            // Una descarga en curso tiene que verse sin abrir el menú.
            if (isDownloading)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: Icon(Icons.downloading, size: 20, color: palette.muted),
              ),
            IconButton(
              icon: const Icon(Icons.toc),
              tooltip: 'Índice',
              color: palette.text,
              onPressed: onToc,
            ),
            // Lo que más se toca de todo: hasta 0.9.0 obligaba a salir del
            // libro para llegar a ello.
            IconButton(
              icon: const Icon(Icons.text_fields),
              tooltip: 'Letra y márgenes',
              color: palette.text,
              onPressed: onTypography,
            ),
            PopupMenuButton<_TopAction>(
              icon: Icon(Icons.more_vert, color: palette.text),
              tooltip: 'Más opciones',
              onSelected: onAction,
              itemBuilder: (_) => [
                const PopupMenuItem(
                  value: _TopAction.search,
                  child: ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.search),
                    title: Text('Buscar en el libro'),
                  ),
                ),
                const PopupMenuDivider(),
                const PopupMenuItem(
                  value: _TopAction.addBookmark,
                  child: ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.bookmark_add_outlined),
                    title: Text('Agregar marcador'),
                  ),
                ),
                const PopupMenuItem(
                  value: _TopAction.bookmarks,
                  child: ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.bookmarks_outlined),
                    title: Text('Ver marcadores'),
                  ),
                ),
                const PopupMenuDivider(),
                if (isDownloading)
                  const PopupMenuItem(
                    value: _TopAction.cancelDownload,
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.cancel_outlined),
                      title: Text('Cancelar descarga'),
                    ),
                  )
                else
                  const PopupMenuItem(
                    value: _TopAction.download,
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.download_outlined),
                      title: Text('Descargar para escuchar…'),
                    ),
                  ),
                const PopupMenuDivider(),
                const PopupMenuItem(
                  value: _TopAction.settings,
                  child: ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.settings_outlined),
                    title: Text('Ajustes'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

// ─── Bottom bar ──────────────────────────────────────────────────────────────

class _BottomBar extends StatelessWidget {
  final ReaderState reader;
  final AppSettings settings;
  final ReaderPalette palette;
  final ReaderNotifier notifier;
  final ValueChanged<double> onSpeedChanged;

  const _BottomBar({
    required this.reader,
    required this.settings,
    required this.palette,
    required this.notifier,
    required this.onSpeedChanged,
  });

  @override
  Widget build(BuildContext context) {
    final progress = reader.progressFraction;
    final remaining = _remainingLabel(notifier.charsRemaining, settings);
    final offline = _offlineLabel(notifier.offlineAhead, settings);

    return Material(
      color: palette.background,
      elevation: 8,
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Un control, no un indicador: hasta ahora moverse por el libro
            // solo se podía por el índice de capítulos o párrafo a párrafo.
            _ProgressSlider(
              reader: reader,
              notifier: notifier,
              palette: palette,
            ),
            if (reader.isDownloading)
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 6,
                ),
                child: Column(
                  children: [
                    LinearProgressIndicator(
                      value: reader.downloadTotal > 0
                          ? reader.downloadDone / reader.downloadTotal
                          : 0,
                    ),
                    const SizedBox(height: 2),
                    Text(
                      _downloadLabel(reader),
                      style: TextStyle(fontSize: 11, color: palette.muted),
                    ),
                  ],
                ),
              ),
            ReaderTransport(
              reader: reader,
              palette: palette,
              speed: settings.playbackSpeed,
              onPreviousChapter: reader.chapterIndex > 0
                  ? notifier.previousChapter
                  : null,
              onNextChapter:
                  reader.chapterIndex < (reader.book?.chapters.length ?? 1) - 1
                  ? notifier.nextChapter
                  : null,
              onPreviousParagraph: notifier.previousParagraph,
              onNextParagraph: notifier.nextParagraph,
              onPlay: notifier.play,
              onPause: notifier.pause,
              onResume: notifier.resume,
              onSpeedChanged: onSpeedChanged,
              // The timer took the slot of "Detener", the only control of the
              // row another one already covered: pausing keeps the place
              // inside the paragraph, and a real stop is still in the
              // notification.
              onSleepChanged: (d) {
                if (d == null) {
                  notifier.setSleepAtChapterEnd(true);
                } else {
                  notifier.setSleepTimer(d == Duration.zero ? null : d);
                }
              },
            ),
            // Shadowing controls: only meaningful once there is a sentence to
            // repeat, so they stay out of the way until then.
            if (reader.highlightedSentence >= 0)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Tooltip(
                      message: 'Repetir la oración resaltada',
                      child: TextButton.icon(
                        icon: const Icon(Icons.replay, size: 18),
                        label: const Text('Repetir'),
                        style: TextButton.styleFrom(
                          foregroundColor: palette.text,
                        ),
                        onPressed: notifier.repeatSentence,
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilterChip(
                      avatar: Icon(
                        Icons.loop,
                        size: 18,
                        color: reader.sentenceLoop ? null : palette.muted,
                      ),
                      label: const Text('Bucle'),
                      tooltip: 'Repetir la oración en bucle',
                      selected: reader.sentenceLoop,
                      onSelected: (_) => notifier.toggleSentenceLoop(),
                    ),
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    [
                      '${(progress * 100).toStringAsFixed(0)}%',
                      if (remaining.isNotEmpty) remaining,
                      // How long it can keep going without the network, from
                      // here: what matters before a drive. It replaced "2 cap.
                      // en Chatterbox", which said the same thing in a unit
                      // nobody plans with, and counted chapters already read.
                      ?offline,
                    ].join('  ·  '),
                    style: TextStyle(fontSize: 11, color: palette.muted),
                  ),
                  Text(
                    [
                      if (reader.statusMessage.isNotEmpty) reader.statusMessage,
                      if (reader.engineLabel.isNotEmpty) reader.engineLabel,
                      if (reader.sessionDataKb > 0)
                        '${(reader.sessionDataKb / 1024).toStringAsFixed(1)} MB',
                    ].join('  ·  '),
                    style: TextStyle(fontSize: 11, color: palette.muted),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// "Descargando 120 / 1350 · faltan ~41 min · 3 fallidos".
  ///
  /// The bare paragraph count said nothing useful: a chapter of this book is
  /// ~450 paragraphs, so three of them are well over an hour with Kokoro.
  static String _downloadLabel(ReaderState reader) {
    final parts = <String>[
      'Descargando ${reader.downloadDone} / ${reader.downloadTotal}',
    ];

    final seconds = reader.downloadSecondsLeft;
    if (seconds > 0) parts.add('faltan ~${_shortDuration(seconds)}');
    if (reader.downloadFailed > 0) {
      parts.add('${reader.downloadFailed} fallidos');
    }
    if (reader.downloadEngineNotice.isNotEmpty) {
      parts.add(reader.downloadEngineNotice);
    }
    return parts.join('  ·  ');
  }

  /// Estimated listening time left, derived from remaining characters.
  ///
  /// [chars] llega ya calculado (`ReaderNotifier.charsRemaining`): contarlo
  /// aquí significaba recorrer todos los párrafos que faltaban del libro en
  /// cada reconstrucción, y esta barra se reconstruye con cada palabra que se
  /// resalta.
  /// "sin conexión 1 h 45 min", at the current playback speed. Only the
  /// engine selected counts: audio downloaded with another one is not played.
  static String? _offlineLabel(OfflineAhead? ahead, AppSettings settings) {
    if (ahead == null) return null;
    return 'sin conexión ${formatListening(ahead.seconds / settings.playbackSpeed)}';
  }

  static String _remainingLabel(int chars, AppSettings settings) {
    if (chars <= 0) return '';
    final seconds = chars / (_charsPerSecond * settings.playbackSpeed);
    final hours = seconds ~/ 3600;
    final minutes = (seconds % 3600) ~/ 60;
    if (hours > 0) return 'faltan ~$hours h $minutes min';
    return 'faltan ~$minutes min';
  }
}

/// Barra de progreso arrastrable.
///
/// Mientras se arrastra manda el valor local, no el del estado: sin eso el
/// pulgar da saltos, porque el estado solo cambia cuando se suelta.
/// Runs [jump] and offers, for a few seconds, a way back to [from].
///
/// A jump across the book is the one move that is hard to undo by hand: the
/// old position is a paragraph number nobody remembers. Landing back returns
/// the reader paused on that paragraph -- it was most likely a missed pause.
Future<void> jumpWithUndo(
  BuildContext context,
  ReaderNotifier notifier, {
  required int from,
  required String message,
  required Future<void> Function() jump,
}) async {
  final messenger = ScaffoldMessenger.of(context);
  await jump();
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        content: Text(message),
        duration: const Duration(seconds: 8),
        action: SnackBarAction(
          label: 'Volver',
          onPressed: () => notifier.jumpToGlobalIndex(from),
        ),
      ),
    );
}

class _ProgressSlider extends StatefulWidget {
  const _ProgressSlider({
    required this.reader,
    required this.notifier,
    required this.palette,
  });

  final ReaderState reader;
  final ReaderNotifier notifier;
  final ReaderPalette palette;

  @override
  State<_ProgressSlider> createState() => _ProgressSliderState();
}

class _ProgressSliderState extends State<_ProgressSlider> {
  double? _arrastrando;

  @override
  Widget build(BuildContext context) {
    final total = widget.reader.totalParagraphs;
    if (total <= 1) {
      return LinearProgressIndicator(
        value: widget.reader.progressFraction,
        minHeight: 2,
        backgroundColor: widget.palette.muted.withValues(alpha: 0.2),
      );
    }

    final valor = _arrastrando ?? widget.reader.globalParagraph.toDouble();
    return SliderTheme(
      data: SliderThemeData(
        trackHeight: 2,
        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
        overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
        inactiveTrackColor: widget.palette.muted.withValues(alpha: 0.25),
      ),
      child: Slider(
        value: valor.clamp(0, (total - 1).toDouble()),
        max: (total - 1).toDouble(),
        // El porcentaje, no el número de párrafo: nadie piensa en párrafos.
        label: '${((valor / (total - 1)) * 100).round()} %',
        divisions: total > 1 ? total - 1 : null,
        onChanged: (v) => setState(() => _arrastrando = v),
        // A tap on the track no longer jumps: the bar sits right above the
        // play button, and a pause that landed a few millimetres high threw
        // the reading position across the book. Only a drag moves it.
        allowedInteraction: SliderInteraction.slideOnly,
        onChangeEnd: (v) {
          setState(() => _arrastrando = null);
          final target = v.round();
          if (target == widget.reader.globalParagraph) return;
          jumpWithUndo(
            context,
            widget.notifier,
            from: widget.reader.globalParagraph,
            message: 'Saltaste al ${((target / (total - 1)) * 100).round()} %',
            jump: () => widget.notifier.jumpToGlobalIndex(target),
          );
        },
      ),
    );
  }
}

/// Una página con un "+" o un "-", para que un salto de capítulo no se
/// confunda a simple vista con `skip_previous`/`skip_next` (párrafo), que
/// leen como controles de un reproductor de audio.
// ─── Sheets ──────────────────────────────────────────────────────────────────

class _TocSheet extends StatefulWidget {
  final List<Chapter> chapters;
  final int currentIndex;
  final ScrollController scrollController;
  final ValueChanged<int> onSelect;

  const _TocSheet({
    required this.chapters,
    required this.currentIndex,
    required this.scrollController,
    required this.onSelect,
  });

  @override
  State<_TocSheet> createState() => _TocSheetState();
}

class _TocSheetState extends State<_TocSheet> {
  /// One `ListTile` with a subtitle. Fixed so the opening position is exact.
  static const _itemExtent = 72.0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _revealCurrent());
  }

  /// Opens on the chapter being read, not at the top: with sixty chapters,
  /// reaching the current one meant scrolling past a screenful every time.
  /// The controller belongs to the DraggableScrollableSheet, so it cannot be
  /// created with an initial offset; jumping after the first frame is the
  /// only way in that keeps the sheet's drag-to-expand.
  void _revealCurrent() {
    final ctrl = widget.scrollController;
    if (!ctrl.hasClients) return;
    final position = ctrl.position;
    final target =
        widget.currentIndex * _itemExtent -
        position.viewportDimension / 2 +
        _itemExtent / 2;
    ctrl.jumpTo(target.clamp(0.0, position.maxScrollExtent));
  }

  @override
  Widget build(BuildContext context) {
    final chapters = widget.chapters;
    final currentIndex = widget.currentIndex;
    return Column(
      children: [
        const SizedBox(height: 12),
        Container(
          width: 40,
          height: 4,
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.outlineVariant,
            borderRadius: BorderRadius.circular(2),
          ),
        ),
        Padding(
          padding: const EdgeInsets.all(16),
          child: Text('Índice', style: Theme.of(context).textTheme.titleMedium),
        ),
        const Divider(height: 1),
        Expanded(
          child: ListView.builder(
            controller: widget.scrollController,
            itemExtent: _itemExtent,
            itemCount: chapters.length,
            itemBuilder: (_, i) {
              final ch = chapters[i];
              final isCurrent = i == currentIndex;
              return ListTile(
                leading: Text(
                  '${i + 1}.',
                  style: TextStyle(
                    color: isCurrent
                        ? Theme.of(context).colorScheme.primary
                        : null,
                    fontWeight: isCurrent ? FontWeight.bold : FontWeight.normal,
                  ),
                ),
                title: Text(
                  ch.title,
                  style: TextStyle(
                    fontWeight: isCurrent ? FontWeight.bold : FontWeight.normal,
                    color: isCurrent
                        ? Theme.of(context).colorScheme.primary
                        : null,
                  ),
                ),
                subtitle: Text(
                  '${ch.paragraphs.length} párrafos',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                trailing: isCurrent
                    ? Icon(
                        Icons.play_arrow,
                        color: Theme.of(context).colorScheme.primary,
                      )
                    : null,
                onTap: () => widget.onSelect(i),
              );
            },
          ),
        ),
      ],
    );
  }
}

class _SearchSheet extends StatefulWidget {
  final Book book;
  final ScrollController scrollController;
  final ValueChanged<SearchHit> onSelect;

  const _SearchSheet({
    required this.book,
    required this.scrollController,
    required this.onSelect,
  });

  @override
  State<_SearchSheet> createState() => _SearchSheetState();
}

class _SearchSheetState extends State<_SearchSheet> {
  final _controller = TextEditingController();
  Timer? _debounce;
  List<SearchHit> _hits = const [];
  bool _buscado = false;

  @override
  void dispose() {
    _debounce?.cancel();
    _controller.dispose();
    super.dispose();
  }

  void _onChanged(String value) {
    _debounce?.cancel();
    // Buscar en cada tecla recorre el libro entero por pulsación; con un
    // libro grande eso se nota en el teclado.
    _debounce = Timer(const Duration(milliseconds: 300), () {
      if (!mounted) return;
      setState(() {
        _hits = searchBook(widget.book, value);
        _buscado = value.trim().length >= 2;
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      // El teclado tapa el campo si no se le hace sitio.
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: Column(
        children: [
          const SizedBox(height: 12),
          Container(
            width: 40,
            height: 4,
            decoration: BoxDecoration(
              color: theme.colorScheme.outlineVariant,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: TextField(
              controller: _controller,
              autofocus: true,
              textInputAction: TextInputAction.search,
              decoration: const InputDecoration(
                prefixIcon: Icon(Icons.search),
                hintText: 'Buscar en este libro…',
                isDense: true,
                border: OutlineInputBorder(),
              ),
              onChanged: _onChanged,
            ),
          ),
          if (_buscado)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  _hits.isEmpty
                      ? 'Sin coincidencias'
                      : '${_hits.length} coincidencia(s)',
                  style: theme.textTheme.labelSmall,
                ),
              ),
            ),
          const SizedBox(height: 4),
          Expanded(
            child: ListView.builder(
              controller: widget.scrollController,
              itemCount: _hits.length,
              itemBuilder: (_, i) {
                final hit = _hits[i];
                final capitulo = widget.book.chapters[hit.chapterIndex].title;
                return ListTile(
                  title: Text(
                    capitulo.isEmpty
                        ? 'Capítulo ${hit.chapterIndex + 1}'
                        : capitulo,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.primary,
                    ),
                  ),
                  subtitle: Text.rich(
                    TextSpan(
                      children: [
                        TextSpan(
                          text: hit.snippet.substring(0, hit.matchStart),
                        ),
                        TextSpan(
                          text: hit.snippet.substring(
                            hit.matchStart,
                            hit.matchEnd,
                          ),
                          style: const TextStyle(fontWeight: FontWeight.bold),
                        ),
                        TextSpan(text: hit.snippet.substring(hit.matchEnd)),
                      ],
                    ),
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                  ),
                  onTap: () => widget.onSelect(hit),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _BookmarksSheet extends StatefulWidget {
  final List<Map<String, dynamic>> bookmarks;

  /// Para poder decir qué marca cada marcador, y no solo dónde está.
  final List<Chapter> chapters;
  final ValueChanged<Map<String, dynamic>> onJump;
  final ValueChanged<int> onDelete;

  /// Devuelve si la nota se guardó y con qué texto.
  final Future<(bool, String?)> Function(Map<String, dynamic>) onEditNote;

  const _BookmarksSheet({
    required this.bookmarks,
    required this.chapters,
    required this.onJump,
    required this.onDelete,
    required this.onEditNote,
  });

  @override
  State<_BookmarksSheet> createState() => _BookmarksSheetState();
}

class _BookmarksSheetState extends State<_BookmarksSheet> {
  /// Copia propia: la hoja recibía la lista ya cargada y nada la volvía a
  /// construir, así que un marcador borrado seguía en pantalla hasta cerrar
  /// — y tocarlo saltaba a un marcador que ya no existía.
  late final List<Map<String, dynamic>> _bookmarks = List.of(widget.bookmarks);

  void _delete(Map<String, dynamic> bookmark) {
    setState(() => _bookmarks.remove(bookmark));
    widget.onDelete(bookmark['id'] as int);
  }

  /// Título del capítulo y las primeras palabras de lo marcado.
  ///
  /// "Cap. 3 · Pár. 12" no distingue un marcador de otro en cuanto hay más de
  /// tres. Los índices pueden haber quedado fuera de rango —el libro se
  /// reimportó, el EPUB cambió— así que ahí se vuelve a la forma antigua en
  /// lugar de reventar.
  (String, String?) _describe(Map<String, dynamic> bookmark) {
    final c = bookmark['chapter_index'] as int;
    final p = bookmark['paragraph_index'] as int;
    final posicion = 'Cap. ${c + 1} · Pár. ${p + 1}';

    if (c < 0 || c >= widget.chapters.length) return (posicion, null);
    final chapter = widget.chapters[c];
    final titulo = chapter.title.isEmpty ? posicion : chapter.title;

    if (p < 0 || p >= chapter.paragraphs.length) return (titulo, null);
    final texto = chapter.paragraphs[p].rawText;
    return (titulo, texto.length > 90 ? '${texto.substring(0, 90)}…' : texto);
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.all(16),
          child: Text(
            'Marcadores',
            style: Theme.of(context).textTheme.titleMedium,
          ),
        ),
        // Previously both the empty message and the list were rendered, giving
        // two Expanded siblings fighting for the same space.
        if (_bookmarks.isEmpty)
          const Padding(
            padding: EdgeInsets.fromLTRB(24, 0, 24, 40),
            child: Text('No hay marcadores guardados'),
          )
        else
          Flexible(
            child: ListView.builder(
              shrinkWrap: true,
              itemCount: _bookmarks.length,
              itemBuilder: (ctx, i) {
                final b = _bookmarks[i];
                final (titulo, fragmento) = _describe(b);
                final nota = b['note'] as String?;
                return ListTile(
                  leading: const Icon(Icons.bookmark),
                  title: Text(
                    titulo,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: fragmento == null && nota == null
                      ? null
                      : Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (fragmento != null)
                              Text(
                                fragmento,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                            if (nota != null && nota.isNotEmpty)
                              Text(
                                nota,
                                style: Theme.of(context).textTheme.bodySmall
                                    ?.copyWith(fontStyle: FontStyle.italic),
                              ),
                          ],
                        ),
                  isThreeLine: fragmento != null && (nota?.isNotEmpty ?? false),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        icon: const Icon(Icons.edit_note),
                        tooltip: nota == null ? 'Añadir nota' : 'Editar nota',
                        onPressed: () async {
                          final (guardada, texto) = await widget.onEditNote(b);
                          // La fila se reescribe entera en vez de tocar el mapa
                          // que devolvió sqflite, que es de solo lectura.
                          if (guardada && mounted) {
                            setState(
                              () => _bookmarks[i] = {...b, 'note': texto},
                            );
                          }
                        },
                      ),
                      IconButton(
                        icon: const Icon(Icons.delete_outline),
                        tooltip: 'Eliminar marcador',
                        onPressed: () => _delete(b),
                      ),
                    ],
                  ),
                  onTap: () => widget.onJump(b),
                );
              },
            ),
          ),
      ],
    );
  }
}
