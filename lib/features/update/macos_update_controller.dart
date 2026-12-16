import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/desktop_edition.dart';
import '../../core/store/app_stores.dart';
import '../editor/editor_state.dart';
import '../inpaint/inpaint_overlay.dart';
import '../shell/desktop_work_state.dart';
import 'desktop_update.dart';
import 'macos_update_service.dart';
import 'update_service.dart';

enum MacOSUpdateStage { idle, downloading, ready, installing }

sealed class MacOSUpdateState {
  const MacOSUpdateState();

  MacOSUpdateStage get stage;
  int get received => 0;
  int get total => 0;
  DownloadedMacOSUpdate? get downloaded => null;
  String? get error => null;
  String? get message => null;

  int get percent => total > 0 ? (received * 100 ~/ total).clamp(0, 100) : 0;

  bool get busy =>
      stage == MacOSUpdateStage.downloading ||
      stage == MacOSUpdateStage.installing;
}

final class MacOSUpdateIdle extends MacOSUpdateState {
  const MacOSUpdateIdle({this.error, this.message});

  @override
  final String? error;

  @override
  final String? message;

  @override
  MacOSUpdateStage get stage => MacOSUpdateStage.idle;
}

final class MacOSUpdateDownloading extends MacOSUpdateState {
  const MacOSUpdateDownloading({this.received = 0, this.total = 0});

  @override
  final int received;

  @override
  final int total;

  @override
  MacOSUpdateStage get stage => MacOSUpdateStage.downloading;
}

final class MacOSUpdateReady extends MacOSUpdateState {
  const MacOSUpdateReady(this.downloaded, {this.error});

  @override
  final DownloadedMacOSUpdate downloaded;

  @override
  final String? error;

  @override
  MacOSUpdateStage get stage => MacOSUpdateStage.ready;
}

final class MacOSUpdateInstalling extends MacOSUpdateState {
  const MacOSUpdateInstalling(this.downloaded);

  @override
  final DownloadedMacOSUpdate downloaded;

  @override
  MacOSUpdateStage get stage => MacOSUpdateStage.installing;
}

final macOSUpdateServiceProvider = Provider(
  (ref) => MacOSUpdateService(edition: kDesktopEdition),
);
final macOSUpdateProvider =
    NotifierProvider<MacOSUpdateNotifier, MacOSUpdateState>(
      MacOSUpdateNotifier.new,
    );

class MacOSUpdateNotifier extends Notifier<MacOSUpdateState> {
  @override
  MacOSUpdateState build() {
    final service = ref.read(macOSUpdateServiceProvider);
    ref.onDispose(service.cancelDownload);
    return const MacOSUpdateIdle();
  }

  Future<void> acknowledgeStartup() async {
    if (!Platform.isMacOS || state is! MacOSUpdateIdle) return;
    try {
      final result = await ref
          .read(macOSUpdateServiceProvider)
          .acknowledgeStartup();
      if (result != null && ref.mounted && state is MacOSUpdateIdle) {
        state = MacOSUpdateIdle(
          message: result ? '上次更新已完成' : '上次更新未完成,当前版本已保留',
        );
      }
    } catch (_) {}
  }

  Future<void> download(GithubRelease release) async {
    if (state.busy) return;
    state = const MacOSUpdateDownloading();
    var lastPercent = -1;
    try {
      final downloaded = await ref
          .read(macOSUpdateServiceProvider)
          .download(
            release,
            architecture: macOSArchitecture,
            onProgress: (received, total) {
              final percent = total > 0 ? received * 100 ~/ total : 0;
              if (!ref.mounted || percent == lastPercent) return;
              lastPercent = percent;
              state = MacOSUpdateDownloading(received: received, total: total);
            },
          );
      if (ref.mounted) {
        state = MacOSUpdateReady(downloaded);
      }
    } on UpdateDownloadCancelled {
      if (ref.mounted) state = const MacOSUpdateIdle();
    } catch (e) {
      if (ref.mounted) state = MacOSUpdateIdle(error: '$e');
    }
  }

  void cancelDownload() =>
      ref.read(macOSUpdateServiceProvider).cancelDownload();

  bool get _canInstall =>
      !ref.read(desktopWorkBusyProvider) &&
      ref.read(inpaintSessionProvider) == null;

  Future<void> install() async {
    if (state case MacOSUpdateReady(:final downloaded)) {
      if (!_canInstall) {
        state = MacOSUpdateReady(downloaded, error: '请先结束生成、排队、助手任务及图片编辑');
        return;
      }
      final stores = ref.read(appStoresProvider);
      state = MacOSUpdateInstalling(downloaded);
      try {
        await ref
            .read(macOSUpdateServiceProvider)
            .install(
              downloaded,
              architecture: macOSArchitecture,
              beforeExit: () async {
                if (!ref.mounted || !_canInstall) {
                  throw const UpdateException('任务尚未结束,当前版本已保留');
                }
                ref.read(editorSessionsProvider).flushPending();
                await stores.flushForExit();
                if (!ref.mounted || !_canInstall) {
                  throw const UpdateException('任务尚未结束,当前版本已保留');
                }
              },
            );
      } catch (e) {
        if (ref.mounted) {
          state = MacOSUpdateReady(downloaded, error: '$e');
        }
      }
    }
  }
}
