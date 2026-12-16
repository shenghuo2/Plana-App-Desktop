import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../../core/app_info.dart';
import '../../../core/auth/extended_access.dart';
import '../../../core/platform/desktop_directory.dart';
import '../../../l10n/l10n.dart';
import '../widgets/settings_ui.dart';
import 'manual_library.dart';

sealed class _ManualSession {
  const _ManualSession();
}

final class _ManualClosed extends _ManualSession {
  const _ManualClosed();
}

final class _ManualOpening extends _ManualSession {
  const _ManualOpening(this.epoch);

  final int epoch;
}

final class _ManualOpen extends _ManualSession {
  const _ManualOpen(this.library, {this.pendingSave});

  final ManualLibrary library;
  final Future<void>? pendingSave;
}

final class _ManualClosing extends _ManualSession {
  const _ManualClosing();
}

class UserManualEntry extends StatefulWidget {
  const UserManualEntry({
    super.key,
    this.asButton = false,
    this.changelog = false,
  });

  final bool asButton;
  final bool changelog;

  @override
  State<UserManualEntry> createState() => _UserManualEntryState();
}

class _UserManualEntryState extends State<UserManualEntry> {
  static const _host = MethodChannel('plana/user_manual');
  _ManualSession _session = const _ManualClosed();
  int _sessionEpoch = 0;

  Future<void> _open() async {
    if (_session is! _ManualClosed || !mounted) return;
    final epoch = ++_sessionEpoch;
    _session = _ManualOpening(epoch);
    _host.setMethodCallHandler(_handle);
    final dark = Theme.of(context).brightness == Brightness.dark;
    final extendedAccess = ProviderScope.containerOf(
      context,
      listen: false,
    ).read(extendedAccessProvider);
    ManualLibrary? preparedLibrary;
    try {
      final support = await getApplicationSupportDirectory();
      final cache = await getApplicationCacheDirectory();
      final library = ManualLibrary(
        Directory(p.join(support.path, 'user-manual')),
      );
      preparedLibrary = library;
      await library.prepare();
      if (!mounted ||
          _session is! _ManualOpening ||
          (_session as _ManualOpening).epoch != epoch) {
        await library.close();
        return;
      }
      _session = _ManualOpen(library);
      await _host.invokeMethod<void>('open', [
        p.join(cache.path, 'manual-webview'),
        library.media.path,
        dark,
        extendedAccess,
      ]);
    } catch (e) {
      if (_session is _ManualOpening &&
          (_session as _ManualOpening).epoch == epoch) {
        try {
          await preparedLibrary?.close();
        } on Exception {
          // Ignore partial library teardown errors during open failure.
        }
      }
      if (mounted &&
          _session is! _ManualClosed &&
          _session is! _ManualClosing) {
        await _failed(e.toString());
      } else {
        await _close();
      }
    }
  }

  Future<void> _close() async {
    final prev = _session;
    if (prev is _ManualClosed || prev is _ManualClosing) return;
    _sessionEpoch++;
    _session = const _ManualClosing();
    _host.setMethodCallHandler(null);
    ManualLibrary? library;
    Future<void>? pendingSave;
    if (prev is _ManualOpen) {
      library = prev.library;
      pendingSave = prev.pendingSave;
    }
    try {
      if (pendingSave != null) {
        try {
          await pendingSave;
        } on Exception {
          // Allow teardown to finish even if the in-flight save rejected.
        }
      }
      await _host.invokeMethod<void>('close');
    } on PlatformException {
      // Ignore host channel teardown failures when the window/plugin is already gone.
    } on MissingPluginException {
      // Non-Windows tests or headless environments may not register this channel.
    } finally {
      try {
        await library?.close();
      } on Exception {
        // Ignore cleanup failures during widget disposal.
      }
      if (_session is _ManualClosing) {
        _session = const _ManualClosed();
      }
    }
  }

  Future<void> _failed(String detail) async {
    await _close();
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(context.l10n.userManual),
        content: SelectableText(
          '无法打开使用手册。请检查 Microsoft Edge WebView2 运行时及手册文件。\n\n$detail',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(MaterialLocalizations.of(context).closeButtonLabel),
          ),
        ],
      ),
    );
  }

  Future<Object?> _handle(MethodCall call) async {
    if (call.method == 'failed') {
      if (mounted &&
          _session is! _ManualClosed &&
          _session is! _ManualClosing) {
        unawaited(_failed(call.arguments.toString()));
      }
      return null;
    }
    if (call.method != 'request') throw MissingPluginException();
    Object? id;
    Object? value;
    try {
      final raw = call.arguments;
      if (raw is! String) throw const FormatException('无法识别手册请求。');
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('无法识别手册请求。');
      }
      id = decoded['id'];
      final current = _session;
      if (current is! _ManualOpen) throw const FormatException('手册已关闭。');
      final library = current.library;
      switch (decoded['method']) {
        case 'load':
          value = {
            ...await library.load(),
            'version': kAppVersion,
            if (widget.changelog) 'initialPage': 'release-notes',
            'returnToGuide': widget.asButton,
          };
        case 'save':
          if (current.pendingSave != null) {
            throw const FormatException('正在保存上一份修改。');
          }
          final page = decoded['page'] as Map<String, dynamic>;
          final saveFuture = library.save(page);
          _session = _ManualOpen(library, pendingSave: saveFuture);
          try {
            value = await saveFuture;
          } finally {
            if (_session
                case _ManualOpen(library: final activeLib, :final pendingSave)
                when identical(activeLib, library) &&
                    identical(pendingSave, saveFuture)) {
              _session = _ManualOpen(library);
            }
          }
        case 'media':
          final result = await FilePicker.platform.pickFiles(
            dialogTitle: '插入手册素材',
            type: FileType.custom,
            allowedExtensions: [...manualImageTypes, ...manualVideoTypes],
          );
          final path = result?.files.firstOrNull?.path;
          if (mounted && path != null && _session is _ManualOpen) {
            value = await library.stage(File(path));
          }
        case 'discard':
          await library.discardStaged();
        case 'folder':
          await DesktopDirectoryLauncher().open(
            library.root,
            isCurrent: () => mounted,
          );
        case 'back':
          await _close();
        default:
          throw const FormatException('无法识别手册操作。');
      }
      return jsonEncode({'id': id, 'value': value});
    } catch (e) {
      return jsonEncode({
        'id': id,
        'error': e is FormatException ? e.message : e.toString(),
      });
    }
  }

  @override
  void dispose() {
    unawaited(_close());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.asButton
      ? OutlinedButton.icon(
          onPressed: _open,
          icon: const Icon(Icons.auto_stories_outlined, size: 18),
          label: Text(context.l10n.guideBrowseManual),
        )
      : SettingsRow(
          icon: widget.changelog
              ? Icons.history_outlined
              : Icons.auto_stories_outlined,
          title: widget.changelog
              ? context.l10n.windowsChangelog
              : context.l10n.userManual,
          value: widget.changelog ? kAppVersion : null,
          onTap: _open,
        );
}
