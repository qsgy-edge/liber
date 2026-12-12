import 'dart:async';

import 'package:flutter/material.dart';

import '../l10n/app_localizations.dart';
import '../shelf_books.dart';
import '../settings/auto_change_source.dart';
import '../store/shelf.dart';
import '../store/space_store.dart' show LinuxWebViewSourceLease;
import 'auto_change_source.dart';
import 'book_source_pipeline.dart';
import 'book_source_service.dart';
import 'html_source_browser.dart';
import 'http_source_transport.dart';
import 'java_regex.dart';
import 'js_source_runtime.dart' show SourceHostMessage;
import 'precise_search_page.dart';
import 'shelf_filter.dart';
import 'source_notice.dart';
import 'source_tls_confirmation.dart';

/// Inline online section of the existing bookshelf; the parent owns scrolling.
///
/// Its rows are a sliver rather than one box `Column`, and the parent must place
/// it in a `CustomScrollView`'s `slivers`. A shelf holds thousands of rows: one
/// child of them all is what made the enclosing scroll view estimate its extent
/// from a child the size of the whole shelf and correct that estimate while the
/// reader scrolled (#86), on top of building every row it showed.
///
/// The list comes from the space's store: a book is on the shelf because
/// `books.shelved` says so, and removing one keeps its chapters and its
/// position. A book whose source was deleted (#53) stays in the list marked as
/// unopenable — its row, its chapters and its position are what the shelf has to
/// keep — and opening it runs the frozen reader's automatic switch instead of
/// refusing it (#69), with its removal still offered beside that.
class OnlineBookshelf extends StatefulWidget {
  const OnlineBookshelf({
    super.key,
    required this.service,
    this.revision = 0,
    this.transport,
    this.filter = '',
    this.onLoaded,
    this.grid = false,
    this.showLink = true,
    this.empty,
  });
  final bool grid;
  final bool showLink;
  final Widget? empty;
  final ShelfService service;
  final BookSourceTransport? transport;

  /// Bumped by the parent when something outside this widget changed the shelf.
  final int revision;

  /// The shelf page's filter query (#88), narrowing which rows this section
  /// shows; empty shows every row. The loaded list stays whole — reloads, the
  /// empty-shelf hint and the row actions keep reading it — and only the row
  /// builder is handed the matching entries, so narrowing builds the rows the
  /// viewport reaches instead of the whole shelf.
  final String filter;

  /// Reports the rows a load read, so the page that placed this section can
  /// count what it shows across all of its sections (#88). Called once per
  /// completed read, never during a build.
  final ValueChanged<List<ShelfEntry>>? onLoaded;

  @override
  State<OnlineBookshelf> createState() => _OnlineBookshelfState();
}

class _OnlineBookshelfState extends State<OnlineBookshelf> {
  List<ShelfEntry> books = const <ShelfEntry>[];
  bool loading = true;
  String? busyId, error;

  /// The row whose automatic switch (#69) is running, until the switched book
  /// is open. Its own field rather than [busyId], so the row can show the frozen
  /// `source_auto_changing` line while the switch searches, and so the other
  /// actions keep their own words.
  String? switchingId;
  final _bookUrl = TextEditingController();
  bool matchingUrl = false;
  String? urlResult;

  @override
  void dispose() {
    _bookUrl.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    unawaited(reload());
  }

  @override
  void didUpdateWidget(OnlineBookshelf oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.revision != widget.revision) unawaited(reload());
  }

  Future<void> reload() async {
    try {
      final saved = await widget.service.onlineShelf();
      if (mounted) {
        setState(() {
          books = saved;
          loading = false;
          error = null;
        });
        widget.onLoaded?.call(saved);
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          loading = false;
          error = AppLocalizations.of(context).readOnlineShelfFailed('$e');
        });
      }
    }
  }

  /// A pipeline for one analysis of [source], built the way the source's rules
  /// need: a JSON source gets the JSON adapter (ticket #29).
  BookSourcePipeline _openPipeline(
    Map<String, dynamic> source,
    BookSourceTransport transport, {
    LinuxWebViewSourceLease? linuxWebViewLease,
    bool deferEntityVariables = false,
  }) => openBookSourcePipeline(
    source,
    transport,
    hostState: widget.service.hostState,
    androidId: widget.service.androidId,
    linuxWebViewLease: linuxWebViewLease,
    deferEntityVariables: deferEntityVariables,
    onHostMessage: _showHostNotice,
  );

  Future<void> open(
    ShelfEntry entry, {
    ImportedBookSource? observedSource,
  }) async {
    // The frozen reader's trigger (`ReadBookViewModel.kt:139-142`): a book whose
    // source is gone is switched rather than refused. Nothing can open this row
    // as it stands — it has no source object to run — so the automatic switch is
    // what its opening means.
    if (entry.sourceMissing) {
      await autoSwitch(entry);
      return;
    }
    final source = observedSource?.data ?? entry.sourceJson;
    final lease = observedSource == null
        ? entry.linuxWebViewLease
        : observedSource.linuxWebViewLease;
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => HtmlSourceBrowser(
          source: source,
          keyword: '',
          resume: entry,
          linuxWebViewLease: lease,
          service: widget.service,
          pipeline: widget.transport == null
              ? null
              : _openPipeline(
                  source,
                  widget.transport!,
                  linuxWebViewLease: lease,
                ),
        ),
      ),
    );
    if (mounted) await reload();
  }

  /// The frozen `autoChangeSource` entered from the shelf: find the same book in
  /// the space's other sources, move this row onto the first source that proves
  /// it carries it (`autoChangeSource`), and open the switched book the way
  /// tapping an ordinary row does.
  ///
  /// A run that found nothing leaves the row exactly as it was and shows the
  /// frozen `自动换源失败\n…`; 移出书架 stays the row's other action. A switch
  /// that is turned off (`source.auto_change`) is not a failure and reports
  /// nothing — and does not even paint the running line, because the setting is
  /// read before the row says anything (the frozen's guard is its first
  /// statement).
  Future<void> autoSwitch(ShelfEntry entry) async {
    if (switchingId != null || busyId != null) return;
    final l10n = AppLocalizations.of(context);
    // The frozen `if (!AppConfig.autoChangeSource) return`, read before the row
    // shows `source_auto_changing`; the flow reads it again as its own guard.
    if (!await AutoChangeSourceSetting.resolve(widget.service.store)) return;
    if (!mounted) return;
    setState(() {
      switchingId = entry.id;
      error = null;
    });
    try {
      final result = await autoChangeSource(
        service: widget.service,
        book: entry,
        openPipeline: (source) => _openPipeline(
          source.data,
          widget.transport ?? HttpSourceTransport(store: widget.service.store),
          linuxWebViewLease: source.linuxWebViewLease,
        ),
        // The candidate's details/TOC/content stages are deferred (#132): a
        // failed, cancelled or colliding candidate cannot mutate a stored
        // destination row before the switch publishes the final carriers.
        openDeferredPipeline: (source) => _openPipeline(
          source.data,
          widget.transport ?? HttpSourceTransport(store: widget.service.store),
          linuxWebViewLease: source.linuxWebViewLease,
          deferEntityVariables: true,
        ),
        // ADR 0011 §5: one certificate confirmation per source, around that
        // source's own stages — the manual search and switch wrap theirs the
        // same way.
        confirm: <T>(source, run) => withTlsExceptionConfirmation<T>(
          context: context,
          hostState: widget.service.hostState,
          sourceRef: '${source['bookSourceUrl'] ?? ''}',
          sourceName: '${source['bookSourceName'] ?? ''}',
          run: run,
        ),
        // A disposed shelf stops the run at its next check (the manual search
        // page's own hook): the sources after it are not asked, and nothing is
        // written under a State that no longer exists.
        isCancelled: () => !mounted,
      );
      if (!mounted) return;
      final switched = result.switched;
      if (switched != null) {
        await reload();
        if (mounted) {
          await open(switched, observedSource: result.sourceForReader);
        }
      } else if (result.ran) {
        _showAutoSwitchFailure(l10n.noSuitableSource);
      }
    } on Object catch (failure) {
      if (mounted) _showAutoSwitchFailure('$failure');
    } finally {
      if (mounted) setState(() => switchingId = null);
    }
  }

  /// The frozen failure toast (`自动换源失败\n<message>`): the switch's own
  /// failure and `没有合适书源` say which, and the row stays where it is.
  void _showAutoSwitchFailure(String reason) =>
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            AppLocalizations.of(context).autoChangeSourceFailed(reason),
          ),
        ),
      );

  Future<void> openUrl() async {
    if (matchingUrl) return;
    final text = _bookUrl.text.trim();
    final url = Uri.tryParse(text);
    if (url == null ||
        !url.hasAuthority ||
        url.host.isEmpty ||
        url.userInfo.isNotEmpty ||
        (url.scheme != 'http' && url.scheme != 'https')) {
      setState(() => urlResult = AppLocalizations.of(context).invalidBookUrl);
      return;
    }
    setState(() {
      matchingUrl = true;
      urlResult = null;
    });
    try {
      final l10n = AppLocalizations.of(context);
      final matches = <ImportedBookSource>[];
      final failures = <String>[];
      for (final source in await widget.service.sources()) {
        final pattern = '${source.data['bookUrlPattern'] ?? ''}';
        if (pattern.isEmpty) continue;
        try {
          if (javaMatchesWhole(pattern, text, label: 'bookUrlPattern')) {
            matches.add(source);
          }
        } on UnsupportedError catch (e) {
          // The page's own words, with the thrown refusal as the diagnostic: the
          // pattern that cannot run here is the source's, and its own text (a
          // Chinese engine refusal, #72's classification) is what the reader
          // needs to take back to the source.
          failures.add(
            l10n.sourceErrorLine(
              '${source.data['bookSourceName'] ?? source.id}',
              '$e',
            ),
          );
        }
      }
      if (!mounted) return;
      setState(() {
        matchingUrl = false;
        urlResult = [
          if (matches.isEmpty) l10n.noSourceMatchesUrl,
          ...failures,
        ].join('\n');
      });
      if (matches.isEmpty) return;
      final ImportedBookSource? chosen;
      if (matches.length == 1) {
        chosen = matches.single;
      } else {
        chosen = await showDialog<ImportedBookSource>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: Text(AppLocalizations.of(dialogContext).chooseSource),
            content: SizedBox(
              width: (MediaQuery.sizeOf(dialogContext).width - 80).clamp(
                0.0,
                360.0,
              ),
              height: (80.0 * matches.length + (failures.isEmpty ? 0.0 : 120.0))
                  .clamp(0.0, MediaQuery.sizeOf(dialogContext).height * 0.6),
              child: ListView(
                children: [
                  for (final source in matches)
                    ListTile(
                      title: Text(
                        '${source.data['bookSourceName'] ?? source.id}',
                      ),
                      subtitle: Text(source.id),
                      onTap: () => Navigator.pop(dialogContext, source),
                    ),
                  if (failures.isNotEmpty)
                    Text(
                      failures.join('\n'),
                      key: const ValueKey('choose-source-failures'),
                    ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: Text(AppLocalizations.of(dialogContext).cancel),
              ),
            ],
          ),
        );
      }
      final snapshot = chosen;
      if (!mounted || snapshot == null) return;
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => HtmlSourceBrowser(
            source: snapshot.data,
            linuxWebViewLease: snapshot.linuxWebViewLease,
            keyword: '',
            // The pasted text is the address: the frozen keeps a book URL as the
            // string it was given and splits its options per request (#97).
            directBook: HtmlBook(url: url, title: '', rawAddress: text),
            service: widget.service,
            transport: widget.transport,
          ),
        ),
      );
      if (mounted) await reload();
    } catch (e) {
      if (mounted) {
        setState(
          () =>
              urlResult = AppLocalizations.of(context).openBookUrlFailed('$e'),
        );
      }
    } finally {
      if (mounted) setState(() => matchingUrl = false);
    }
  }

  /// Shows a source's rate-limited `toast`/`longToast` notice on this widget's
  /// messenger; a disposed widget drops it silently.
  void _showHostNotice(SourceHostMessage message) {
    if (!mounted) return;
    showSourceNotice(context, message);
  }

  Future<void> action(String action, ShelfEntry entry) async {
    // 换源 is not a write on its own: the page it opens searches, and
    // `ShelfService.switchSource` writes when a candidate is picked.
    if (action == 'switch') {
      final switched = await Navigator.of(context).push<bool>(
        MaterialPageRoute(
          builder: (_) => PreciseSearchPage(
            service: widget.service,
            switchBook: entry,
            transport: widget.transport,
          ),
        ),
      );
      if (mounted && switched == true) await reload();
      return;
    }
    setState(() {
      busyId = entry.id;
      error = null;
    });
    try {
      if (action == 'remove') {
        await widget.service.remove(entry.id);
      } else {
        final source = entry.sourceJson;
        final pipeline = _openPipeline(
          source,
          widget.transport ?? HttpSourceTransport(store: widget.service.store),
          linuxWebViewLease: entry.linuxWebViewLease,
        );
        try {
          final (book, chapters) = await withTlsExceptionConfirmation(
            context: context,
            hostState: widget.service.hostState,
            sourceRef: entry.sourceRef,
            sourceName: '${source['bookSourceName'] ?? ''}',
            run: () => pipeline.details(entry.htmlBook),
          );
          if (!mounted) return;
          await widget.service.updateCatalog(
            entry.sourceRef,
            book,
            chapters,
            expectedBookId: entry.id,
            expectedRevision: entry.chapterCatalogRevision,
          );
        } finally {
          pipeline.cancel();
        }
      }
      if (mounted) await reload();
    } catch (e) {
      if (mounted) {
        setState(
          () => error = AppLocalizations.of(
            context,
          ).operationFailedShelfKept('$e'),
        );
      }
    } finally {
      if (mounted) setState(() => busyId = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    // The rows the page's filter shows. Filtering the entries is a list
    // operation over words already in memory; the rows themselves are still
    // built by the builder below, which is what keeps a 1424-row shelf cheap.
    final visible = [
      for (final entry in books)
        if (shelfRowMatches(
          widget.filter,
          title: entry.title,
          author: entry.book.author,
        ))
          entry,
    ];
    return SliverMainAxisGroup(
      slivers: [
        SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (widget.showLink || matchingUrl)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _bookUrl,
                          decoration: InputDecoration(
                            labelText: l10n.bookUrl,
                            prefixIcon: Icon(Icons.link),
                            border: OutlineInputBorder(),
                          ),
                          keyboardType: TextInputType.url,
                          onSubmitted: (_) => openUrl(),
                        ),
                      ),
                      const SizedBox(width: 8),
                      IconButton.filled(
                        tooltip: l10n.openBookUrl,
                        onPressed: matchingUrl ? null : openUrl,
                        icon: matchingUrl
                            ? const SizedBox(
                                width: 20,
                                height: 20,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.arrow_forward),
                      ),
                    ],
                  ),
                ),
              if (widget.showLink && urlResult != null && urlResult!.isNotEmpty)
                Text(
                  urlResult!,
                  key: const ValueKey('shelf-url-result'),
                  style: theme.textTheme.bodySmall,
                ),
              if (loading) const LinearProgressIndicator(),
              if (error != null)
                Row(
                  children: [
                    Expanded(child: Text(error!)),
                    TextButton(onPressed: reload, child: Text(l10n.retry)),
                  ],
                ),
              if (!loading &&
                  error == null &&
                  books.isEmpty &&
                  widget.filter.isEmpty)
                widget.empty ??
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      child: Text(l10n.shelfFromSourceHint),
                    ),
            ],
          ),
        ),
        ShelfBooks(
          heading: l10n.onlineShelfTitle,
          grid: widget.grid,
          count: visible.length,
          itemBuilder: (context, index) => _bookRow(visible[index]),
        ),
      ],
    );
  }

  Widget _bookRow(ShelfEntry entry) {
    final l10n = AppLocalizations.of(context);
    return ShelfBookTile(
      grid: widget.grid,
      title: entry.title,
      author: entry.book.author,
      progress: switchingId == entry.id
          ? l10n.autoChangingSource
          : entry.sourceMissing
          ? l10n.sourceDeletedKept
          : entry.chapterKey.isEmpty
          ? l10n.notReadYet
          : entry.chapterName ?? l10n.continueLastChapter,
      enabled: busyId == null && switchingId == null,
      // A book whose source is gone opens by switching (#69); taking it
      // off the shelf stays its other action.
      onTap: entry.sourceMissing
          ? (busyId == null && switchingId == null
                ? () => autoSwitch(entry)
                : null)
          : () => open(entry),
      trailing: busyId == entry.id || switchingId == entry.id
          ? const SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(),
            )
          : PopupMenuButton<String>(
              icon: const Icon(Icons.more_horiz),
              enabled: busyId == null && switchingId == null,
              tooltip: l10n.bookActions,
              onSelected: (value) => action(value, entry),
              itemBuilder: (_) => [
                if (!entry.sourceMissing)
                  PopupMenuItem(
                    value: 'refresh',
                    child: Text(l10n.updateTableOfContents),
                  ),
                if (!entry.sourceMissing)
                  PopupMenuItem(
                    value: 'switch',
                    child: Text(l10n.switchSource),
                  ),
                PopupMenuItem(
                  value: 'remove',
                  child: Text(l10n.removeFromShelf),
                ),
              ],
            ),
    );
  }
}
