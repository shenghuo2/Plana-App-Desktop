import '../../../l10n/l10n.dart';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/store/app_stores.dart';
import '../../../core/theme/app_theme.dart';
import '../../desktop/desktop_library_state.dart';
import '../../generate/generation_controller.dart';
import '../albums/album_state.dart';
import '../albums/album_models.dart';
import '../desktop_image_save.dart';
import '../gallery_export.dart';
import '../gallery_state.dart';
import '../models.dart';
import '../save_settings.dart';

Future<GalleryExportReport?> showGalleryExportDialog(
  BuildContext context, {
  required List<ResultImage> selected,
  required String? albumId,
  required String albumName,
}) => showDialog<GalleryExportReport>(
  context: context,
  barrierDismissible: false,
  builder: (_) => _GalleryExportDialog(
    selected: List.unmodifiable(selected),
    albumId: albumId,
    albumName: albumName,
  ),
);

class _GalleryExportDialog extends ConsumerStatefulWidget {
  const _GalleryExportDialog({
    required this.selected,
    required this.albumId,
    required this.albumName,
  });

  final List<ResultImage> selected;
  final String? albumId;
  final String albumName;

  @override
  ConsumerState<_GalleryExportDialog> createState() =>
      _GalleryExportDialogState();
}

sealed class _ExportPhase {
  const _ExportPhase();

  bool get isBusy => this is! _ExportIdle;

  bool get showProgress => switch (this) {
    _ExportPreparing() ||
    _ExportConfirming() ||
    _ExportRunning() ||
    _ExportCommitting() => true,
    _ExportIdle() || _ExportBrowsing() => false,
  };

  bool get cancelRequested => switch (this) {
    _ExportPreparing(:final cancelRequested) ||
    _ExportRunning(:final cancelRequested) => cancelRequested,
    _ => false,
  };

  bool get canStop => switch (this) {
    _ExportPreparing(:final cancelRequested) ||
    _ExportRunning(:final cancelRequested) => !cancelRequested,
    _ => false,
  };

  int get done => switch (this) {
    _ExportRunning(:final done) => done,
    _ => 0,
  };

  int get total => switch (this) {
    _ExportRunning(:final total) => total,
    _ => 0,
  };

  String get label => switch (this) {
    _ExportPreparing(:final label) ||
    _ExportConfirming(:final label) ||
    _ExportRunning(:final label) ||
    _ExportCommitting(:final label) => label,
    _ExportIdle() || _ExportBrowsing() => '',
  };

  String? get error => switch (this) {
    _ExportIdle(:final error) => error,
    _ => null,
  };
}

final class _ExportIdle extends _ExportPhase {
  const _ExportIdle({this.error});

  @override
  final String? error;
}

final class _ExportBrowsing extends _ExportPhase {
  const _ExportBrowsing();
}

final class _ExportPreparing extends _ExportPhase {
  const _ExportPreparing(this.label, {this.cancelRequested = false});

  @override
  final String label;
  @override
  final bool cancelRequested;
}

final class _ExportConfirming extends _ExportPhase {
  const _ExportConfirming(this.label);

  @override
  final String label;
}

final class _ExportRunning extends _ExportPhase {
  const _ExportRunning({
    required this.done,
    required this.total,
    required this.label,
    this.cancelRequested = false,
  });

  @override
  final int done;
  @override
  final int total;
  @override
  final String label;
  @override
  final bool cancelRequested;
}

final class _ExportCommitting extends _ExportPhase {
  const _ExportCommitting(this.label);

  @override
  final String label;
}

class _GalleryExportDialogState extends ConsumerState<_GalleryExportDialog> {
  late final _directory = TextEditingController(
    text: ref.read(desktopSaveDirectoryProvider) ?? '',
  );
  var _folder = GalleryExportFolder.date;
  var _createFolder = false;
  var _cleanup = GalleryExportCleanup.none;
  _ExportPhase _phase = const _ExportIdle();

  @override
  void dispose() {
    _directory.dispose();
    super.dispose();
  }

  List<ResultImage> _scopeImages() {
    final albums = ref.read(albumsProvider);
    final id = widget.albumId;
    if (!isFixedGallery(id) && !albums.exists(id)) {
      throw StateError(context.l10n.albumDeleted);
    }
    return albums.imagesIn(id, ref.read(galleryProvider).results);
  }

  String _operation(AppLocalizations l, GalleryExportCleanup mode) =>
      switch (mode) {
        GalleryExportCleanup.none => l.galleryExportKeep,
        GalleryExportCleanup.selected => l.galleryExportDeleteSelected,
        GalleryExportCleanup.keepSamples => l.galleryExportRemoveOthers,
        GalleryExportCleanup.deleteAlbum =>
          widget.albumId == null
              ? l.galleryExportClearDefault
              : l.galleryExportDeleteAlbum,
      };

  Future<void> _browse() async {
    if (_phase.isBusy) return;
    final l = context.l10n;
    setState(() => _phase = const _ExportBrowsing());
    String? nextError;
    try {
      final chosen = await FilePicker.platform.getDirectoryPath(
        dialogTitle: l.galleryExportDirectoryPicker,
        initialDirectory: _directory.text.isEmpty ? null : _directory.text,
        lockParentWindow: true,
      );
      if (chosen != null && mounted) {
        _directory.text = chosen;
      }
    } catch (error) {
      if (mounted) nextError = l.metaFolderError(error.toString());
    } finally {
      if (mounted) {
        setState(() => _phase = _ExportIdle(error: nextError));
      }
    }
  }

  bool _hasTargetedGeneration(String? id) => ref
      .read(generationProvider)
      .jobs
      .any((job) => id == null || job.galleryTarget.albumId == id);

  Future<bool> _confirm(GalleryExportPlan plan) async {
    final l = context.l10n;
    final operation = _operation(l, plan.options.cleanup);
    final question = l.galleryExportConfirmQuestion(operation);
    final start = question.indexOf(operation);
    final selectedIds = plan.items.map((image) => image.id).toSet();
    final unexported = plan.deleteIds.difference(selectedIds).length;
    final memberships = ref.read(albumsProvider);
    final shared = widget.albumId == null
        ? 0
        : plan.deleteIds
              .where((id) => memberships.ofImage(id).length > 1)
              .length;
    return await showDialog<bool>(
          context: context,
          builder: (confirmationContext) => AlertDialog(
            key: const ValueKey('gallery-export-confirm-dialog'),
            title: Text(l.desktopConfirmExport),
            content: SizedBox(
              width: 470,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text.rich(
                      TextSpan(
                        children: [
                          TextSpan(text: question.substring(0, start)),
                          TextSpan(
                            text: operation,
                            style: TextStyle(
                              color: context.scheme.error,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          TextSpan(
                            text: question.substring(start + operation.length),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 14),
                    Text(
                      l.galleryExportCounts(
                        plan.items.length,
                        widget.albumName,
                        plan.deleteIds.length,
                      ),
                    ),
                    if (unexported > 0)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Text(l.galleryExportUnselected(unexported)),
                      ),
                    if (shared > 0)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Text(l.galleryExportShared(shared)),
                      ),
                    if (plan.options.cleanup ==
                        GalleryExportCleanup.keepSamples) ...[
                      const SizedBox(height: 8),
                      Text(
                        '${l.galleryExportSamplesRetained(plan.retainedCount)} ${l.galleryExportSampleRule}',
                      ),
                      if (plan.unknownCount > 0)
                        Text(l.galleryExportMissingMetadata(plan.unknownCount)),
                    ],
                    const SizedBox(height: 12),
                    Text(
                      plan.options.cleanup == GalleryExportCleanup.selected
                          ? l.galleryExportDeleteSuccessful
                          : l.galleryExportWaitForSuccess,
                      style: TextStyle(
                        fontSize: 12,
                        color: context.scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(confirmationContext, false),
                child: Text(l.cancel),
              ),
              FilledButton(
                key: const ValueKey('gallery-export-confirm'),
                onPressed: () => Navigator.pop(confirmationContext, true),
                child: Text(l.desktopConfirmAndExport),
              ),
            ],
          ),
        ) ==
        true;
  }

  Future<String> _applyCleanup(
    GalleryExportPlan plan,
    GalleryExportReport report,
  ) async {
    final l = context.l10n;
    if (plan.options.cleanup == GalleryExportCleanup.none) return '';
    if (isFixedGallery(plan.albumId) &&
        plan.options.cleanup != GalleryExportCleanup.selected) {
      throw StateError(l.galleryExportFixedScope);
    }
    if (report.canceled || _phase.cancelRequested) {
      return l.galleryExportStoppedClean;
    }
    final wholeLibrary = plan.options.cleanup != GalleryExportCleanup.selected;
    if (wholeLibrary && report.failedIds.isNotEmpty) {
      return l.galleryExportIncomplete;
    }
    final scopeIds = _scopeImages().map((image) => image.id).toSet();
    if (wholeLibrary && !setEquals(scopeIds, plan.scopeIds)) {
      return l.galleryExportGalleryChanged;
    }
    if (plan.options.cleanup == GalleryExportCleanup.deleteAlbum &&
        _hasTargetedGeneration(plan.albumId)) {
      return l.galleryExportGenerationActive;
    }
    final toDelete = report.cleanupIds.intersection(scopeIds).toList();
    final stores = ref.read(appStoresProvider);
    final deleted = await ref
        .read(galleryProvider.notifier)
        .deleteResultsVerified(toDelete);
    await stores.gallery.flushIndex();
    await stores.gallery.idle;
    await stores.albums.idle;
    if (!mounted) return '';
    if (deleted.length != toDelete.length) {
      return l.galleryExportPartialDelete(
        deleted.length,
        toDelete.length - deleted.length,
      );
    }
    if (plan.options.cleanup == GalleryExportCleanup.deleteAlbum) {
      // Late results belong to the live library, not to the confirmed snapshot.
      if (_scopeImages().isNotEmpty || _hasTargetedGeneration(plan.albumId)) {
        return l.galleryExportKeptChanged(toDelete.length);
      }
      final albumId = plan.albumId;
      if (albumId == null) return l.galleryExportClearedDefault;
      await ref.read(albumsProvider.notifier).delete(albumId);
      if (mounted && ref.read(desktopLibraryProvider).albumId == plan.albumId) {
        ref.read(desktopLibraryProvider.notifier).choose(null);
      }
      return l.galleryExportDeletedNamed(plan.title);
    }
    return plan.options.cleanup == GalleryExportCleanup.keepSamples
        ? l.galleryExportDeletedKept(toDelete.length, plan.retainedCount)
        : l.galleryExportDeletedExported(toDelete.length);
  }

  Future<void> _submit() async {
    if (_phase.isBusy) return;
    final l = context.l10n;
    final directory = _directory.text.trim();
    if (directory.isEmpty) {
      setState(
        () => _phase = _ExportIdle(error: l.galleryExportChooseDirectory),
      );
      return;
    }
    setState(() {
      _phase = _ExportPreparing(l.galleryExportPreparing);
    });
    GalleryExportReport? report;
    String? nextError;
    try {
      if (!await Directory(directory).exists()) {
        throw StateError(l.galleryExportMissingDirectory);
      }
      if (!mounted || _phase.cancelRequested) return;
      final stores = ref.read(appStoresProvider);
      await stores.gallery.idle;
      if (!mounted || _phase.cancelRequested) return;
      final scope = _scopeImages();
      final selectedIds = widget.selected.map((image) => image.id).toSet();
      final selected = scope
          .where((image) => selectedIds.contains(image.id))
          .toList();
      if (selected.length != selectedIds.length) {
        throw StateError(l.galleryExportChangedSelection);
      }
      final options = GalleryExportOptions(
        directory: directory,
        folder: _createFolder ? _folder : GalleryExportFolder.none,
        cleanup: _cleanup,
      );
      final plan = await prepareGalleryExport(
        selected: selected,
        albumImages: scope,
        albumId: widget.albumId,
        albumName: widget.albumName,
        options: options,
        store: stores.gallery,
        canceled: () => !mounted || _phase.cancelRequested,
      );
      if (!mounted || _phase.cancelRequested) return;
      if (_cleanup == GalleryExportCleanup.deleteAlbum &&
          _hasTargetedGeneration(widget.albumId)) {
        throw StateError(
          widget.albumId == null
              ? l.galleryExportWaitBeforeClear
              : l.galleryExportWaitBeforeDelete,
        );
      }
      if (_cleanup != GalleryExportCleanup.none) {
        setState(() => _phase = _ExportConfirming(l.galleryExportPreparing));
        if (!await _confirm(plan)) return;
      }
      if (!mounted || _phase.cancelRequested) return;
      final settings = await ref.read(saveSettingsProvider.future);
      if (!mounted || _phase.cancelRequested) return;
      setState(() {
        _phase = _ExportRunning(
          done: 0,
          total: plan.items.length,
          label: l.galleryExportRunning,
        );
      });
      final gallery = ref.read(galleryProvider.notifier);
      await stores.temporaryGallery.checkExportDirectory(directory);
      report = await exportGalleryImages(
        plan,
        store: stores.gallery,
        settings: settings,
        canceled: () => !mounted || _phase.cancelRequested,
        onProgress: (done, total) {
          if (mounted) {
            setState(() {
              _phase = _ExportRunning(
                done: done,
                total: total,
                label: l.galleryExportRunning,
                cancelRequested: _phase.cancelRequested,
              );
            });
          }
        },
      );
      final String cleanupMessage;
      try {
        if (!mounted) return;
        setState(() {
          _phase = _ExportCommitting(l.galleryExportFinishing);
        });
        cleanupMessage = await _applyCleanup(plan, report);
      } finally {
        await gallery.markSaved(report.savedIds);
      }
      if (!mounted) return;
      if (report.savedIds.isNotEmpty) {
        await ref.read(desktopSaveDirectoryProvider.notifier).select(directory);
      }
      if (!mounted) return;
      final summary = [
        l.metaExportCount(report.savedIds.length),
        if (report.failedIds.isNotEmpty)
          l.metaFailures(report.failedIds.length),
        if (report.canceled && cleanupMessage.isEmpty) l.galleryExportStopped,
        if (cleanupMessage.isNotEmpty) cleanupMessage,
      ].join(' · ');
      final messenger = ScaffoldMessenger.of(context);
      Navigator.pop(context, report);
      messenger.showSnackBar(SnackBar(content: Text(summary)));
    } on GalleryExportCanceled {
      // A stopped preparation has not written files or changed the gallery.
    } catch (error) {
      if (mounted) {
        nextError = report == null
            ? l.metaExportFailed(error.toString())
            : l.galleryExportCleanupError(
                report.savedIds.length,
                error.toString(),
              );
      }
    } finally {
      if (mounted) {
        setState(() => _phase = _ExportIdle(error: nextError));
      }
    }
  }

  void _requestCancel() {
    setState(() {
      _phase = switch (_phase) {
        _ExportPreparing(:final label) => _ExportPreparing(
          label,
          cancelRequested: true,
        ),
        _ExportRunning(:final done, :final total, :final label) =>
          _ExportRunning(
            done: done,
            total: total,
            label: label,
            cancelRequested: true,
          ),
        final other => other,
      };
    });
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final l = context.l10n;
    final dimensions = MediaQuery.sizeOf(context);
    final busy = _phase.isBusy;
    final total = _phase.total;
    final done = _phase.done;
    final error = _phase.error;
    return PopScope(
      canPop: !busy,
      child: Dialog(
        key: const ValueKey('gallery-export-dialog'),
        insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: 780,
            maxHeight: dimensions.height - 48,
          ),
          child: Padding(
            padding: const EdgeInsets.all(22),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(l.desktopExportImages, style: context.texts.headlineSmall),
                const SizedBox(height: 8),
                Text(
                  l.galleryExportSelection(
                    widget.albumName,
                    widget.selected.length,
                  ),
                ),
                const SizedBox(height: 18),
                Flexible(
                  child: SingleChildScrollView(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: TextField(
                                key: const ValueKey('gallery-export-directory'),
                                controller: _directory,
                                enabled: !busy,
                                decoration: InputDecoration(
                                  labelText: l.desktopExportFolder,
                                  hintText: l.desktopChooseASaveLocation,
                                  isDense: true,
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            FilledButton.tonalIcon(
                              key: const ValueKey('gallery-export-browse'),
                              onPressed: busy ? null : _browse,
                              icon: const Icon(
                                Icons.folder_open_outlined,
                                size: 18,
                              ),
                              label: Text(l.desktopBrowse),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        CheckboxListTile(
                          key: const ValueKey('gallery-export-create-folder'),
                          value: _createFolder,
                          onChanged: busy
                              ? null
                              : (value) =>
                                    setState(() => _createFolder = value!),
                          contentPadding: EdgeInsets.zero,
                          controlAffinity: ListTileControlAffinity.leading,
                          title: Text(l.desktopCreateSubfolder),
                          dense: true,
                        ),
                        if (_createFolder)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 12),
                            child: Wrap(
                              spacing: 10,
                              runSpacing: 8,
                              children: [
                                for (final option in [
                                  GalleryExportFolder.date,
                                  GalleryExportFolder.album,
                                ])
                                  ChoiceChip(
                                    key: ValueKey(
                                      'gallery-export-folder-${option.name}',
                                    ),
                                    label: Text(
                                      option == GalleryExportFolder.date
                                          ? l.galleryExportFolderDate
                                          : l.galleryExportFolderGallery,
                                    ),
                                    selected: _folder == option,
                                    onSelected: busy
                                        ? null
                                        : (_) =>
                                              setState(() => _folder = option),
                                  ),
                              ],
                            ),
                          ),
                        const SizedBox(height: 10),
                        Text(
                          l.desktopAfterExport,
                          style: TextStyle(fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(height: 8),
                        LayoutBuilder(
                          builder: (context, constraints) => Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              for (final (mode, label) in [
                                (
                                  GalleryExportCleanup.selected,
                                  l.galleryExportDeleteSelected,
                                ),
                                if (!isFixedGallery(widget.albumId))
                                  (
                                    GalleryExportCleanup.keepSamples,
                                    l.galleryExportKeepSamples,
                                  ),
                                if (!isFixedGallery(widget.albumId))
                                  (
                                    GalleryExportCleanup.deleteAlbum,
                                    widget.albumId == null
                                        ? l.galleryExportClearAll
                                        : l.galleryExportDeleteAlbum,
                                  ),
                              ])
                                SizedBox(
                                  width: constraints.maxWidth >= 630
                                      ? (constraints.maxWidth - 16) / 3
                                      : null,
                                  child: FilterChip(
                                    key: ValueKey(
                                      'gallery-export-cleanup-${mode.name}',
                                    ),
                                    label: Text(label),
                                    selected: _cleanup == mode,
                                    onSelected: busy
                                        ? null
                                        : (selected) => setState(
                                            () => _cleanup = selected
                                                ? mode
                                                : GalleryExportCleanup.none,
                                          ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          switch (_cleanup) {
                            GalleryExportCleanup.none =>
                              l.galleryExportOnlyHint,
                            GalleryExportCleanup.selected =>
                              l.galleryExportSelectedHint,
                            GalleryExportCleanup.keepSamples =>
                              '${l.galleryExportGroupHint} ${l.galleryExportSampleRule}',
                            GalleryExportCleanup.deleteAlbum =>
                              widget.albumId == null
                                  ? l.galleryExportClearDefaultHint
                                  : l.galleryExportClearGalleryHint,
                          },
                          style: TextStyle(
                            fontSize: 12,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                        if (widget.albumId == null)
                          Padding(
                            padding: const EdgeInsets.only(top: 6),
                            child: Text(
                              l.desktopAllImagesIsTheDefaultGalleryThisAction,
                              style: TextStyle(
                                fontSize: 12,
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        if (_phase.showProgress) ...[
                          const SizedBox(height: 16),
                          LinearProgressIndicator(
                            value: total == 0 ? null : done / total,
                          ),
                          const SizedBox(height: 6),
                          Text(
                            _phase.cancelRequested
                                ? l.galleryExportStopping
                                : '${_phase.label}${total == 0 ? '' : ' $done/$total'}',
                            style: const TextStyle(
                              fontFeatures: [FontFeature.tabularFigures()],
                            ),
                          ),
                        ],
                        if (error != null) ...[
                          const SizedBox(height: 12),
                          Text(error, style: TextStyle(color: scheme.error)),
                        ],
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 20),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(
                      key: const ValueKey('gallery-export-cancel'),
                      onPressed: _phase.showProgress
                          ? (_phase.canStop ? _requestCancel : null)
                          : (busy ? null : () => Navigator.pop(context)),
                      child: Text(
                        _phase.showProgress ? l.galleryExportStop : l.cancel,
                      ),
                    ),
                    const SizedBox(width: 10),
                    FilledButton(
                      key: const ValueKey('gallery-export-submit'),
                      onPressed: busy ? null : _submit,
                      child: Text(
                        l.galleryExportSubmit(widget.selected.length),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
