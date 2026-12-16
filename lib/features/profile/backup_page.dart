import 'dart:async' show unawaited;
import '../../core/auth/extended_access.dart';
import 'dart:io';
import '../inspiration/external/oc_source_page.dart';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/auth/bot_session_store.dart';
import '../../core/net/backend_client.dart';
import '../../core/net/google_drive.dart';
import '../../core/store/storage_stats.dart' show fmtBytes;
import '../../core/theme/app_theme.dart';
import '../../core/ui/import_picker.dart';
import '../../core/ui/settings_scaffold.dart';
import '../../core/platform/desktop.dart';
import '../../core/util/document_save.dart';
import '../../core/util/file_read.dart';
import '../generate/widgets/common.dart' show confirmDialog, hintSnack;
import '../inspiration/tag_cloud_backup.dart';
import '../inspiration/tag_library.dart';
import '../inspiration/tag_models.dart';
import '../migrate/web_backup.dart';
import '../migrate/web_backup_import.dart';
import '../vibe_library/vibe_cloud_sync.dart';
import '../vibe_library/vibe_library.dart';
import 'cloud_backup_job.dart';
import 'drive_backup.dart';
import 'drive_crypto.dart';
import 'drive_vault.dart';
import 'drive_vault_dialog.dart';
import 'local_backup.dart';
import 'widgets/settings_ui.dart';
import '../../l10n/l10n.dart';

/// 云端条数与更新时间(unix 秒)。
typedef _Cloud = ({int count, int updatedAt});
typedef _DriveInfo = ({DriveSection? tags, DriveSection? vibes});

enum _BackupOp {
  restoreCheck,
  driveVault,
  driveConnect,
  driveBackupCheck,
  driveBackupPick,
  driveRestoreCheck,
  driveRestorePick,
  importFile,
  exportFile,
}

sealed class _RemoteSlot<T> {
  const _RemoteSlot();
}

final class _RemoteInitial<T> extends _RemoteSlot<T> {
  const _RemoteInitial();
}

final class _RemoteLoading<T> extends _RemoteSlot<T> {
  const _RemoteLoading();
}

final class _RemoteLoaded<T> extends _RemoteSlot<T> {
  const _RemoteLoaded(this.data);

  final T data;
}

final class _RemoteFailed<T> extends _RemoteSlot<T> {
  const _RemoteFailed();
}

Future<T?> _orNull<T>(Future<T> f) async {
  try {
    return await f;
  } catch (_) {
    return null;
  }
}

/// 备份:灵感库 / Vibe 云端备份与恢复、从文件导入(web 全量备份或灵感库
/// 分类 JSON)、灵感库按分类导出 JSON(格式与 web tag-manager 一致)。
class BackupPage extends ConsumerStatefulWidget {
  const BackupPage({super.key});

  @override
  ConsumerState<BackupPage> createState() => _BackupPageState();
}

class _BackupPageState extends ConsumerState<BackupPage> {
  /// 本地 / 准备阶段操作锁;云端任务进行状态见 [cloudJobProvider]。
  _BackupOp? _busyOp;

  _RemoteSlot<_Cloud> _tagSlot = const _RemoteLoading();
  _RemoteSlot<_Cloud> _vibeSlot = const _RemoteLoading();
  _RemoteSlot<_DriveInfo> _driveSlot = const _RemoteInitial();
  int _driveReadId = 0;

  /// 进行中的进度(「Vibe 42/300」「推送 Vibe 3/48」),空 = 还没开始报数。
  String _progress = '';

  /// 本次进页最近一次导入的结果。
  WebBackupImportOutcome? _result;

  @override
  void initState() {
    super.initState();
    _loadTagCloud();
    _loadVibeCloud();
    _loadDrive();
    // 离开页面时跑完的那次:回来时补一句结果
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _showJobResult(ref.read(cloudJobProvider));
    });
  }

  void _showJobResult(CloudJobState job) {
    final r = job.result;
    if (r == null) return;
    ref.read(cloudJobProvider.notifier).takeResult();
    hintSnack(
      context,
      r.text,
      icon: r.ok ? Icons.cloud_done_outlined : Icons.warning_amber_outlined,
    );
  }

  Future<void> _loadTagCloud() async {
    final session = ref.read(botSessionProvider).value;
    _RemoteSlot<_Cloud> nextSlot = const _RemoteFailed();
    if (session != null) {
      try {
        final r = await ref
            .read(backendClientProvider)
            .getTagBackup(session.sessionId);
        nextSlot = _RemoteLoaded((
          count: r.counts.values.fold(0, (a, b) => a + b),
          updatedAt: r.updatedAt,
        ));
      } catch (_) {}
    }
    if (mounted) {
      setState(() => _tagSlot = nextSlot);
    }
  }

  Future<void> _loadVibeCloud() async {
    final session = ref.read(botSessionProvider).value;
    _RemoteSlot<_Cloud> nextSlot = const _RemoteFailed();
    if (session != null) {
      try {
        final c = await ref
            .read(backendClientProvider)
            .getUserVibesState(session.sessionId);
        nextSlot = _RemoteLoaded(c);
      } catch (_) {}
    }
    if (mounted) {
      setState(() => _vibeSlot = nextSlot);
    }
  }

  /// 已授权时返回会话 id;未授权提示一句返回 null。
  String? _sessionOrHint() {
    final session = ref.read(botSessionProvider).value;
    if (session == null) {
      hintSnack(
        context,
        context.l10n.notAvailableYet,
        icon: Icons.cloud_off_outlined,
      );
    }
    return session?.sessionId;
  }

  bool get _idle => _busyOp == null && !ref.read(cloudJobProvider).busy;

  void _tick(String label, int done, int total) {
    if (mounted) setState(() => _progress = '$label $done/$total');
  }

  /// 灵感库的进度:total 为 0 的是没有计数的阶段(「上传灵感库…」)。
  void _tickTag(String label, int done, int total) {
    if (total > 0) return _tick(label, done, total);
    if (mounted) setState(() => _progress = '$label…');
  }

  // ---- 云端 ----

  /// 选好内容交给 [cloudJobProvider] 跑:离开页面、切到后台照常进行。
  Future<void> _cloudBackup() async {
    if (!_idle) return;
    final sid = _sessionOrHint();
    if (sid == null) return;
    final tagN = ref.read(tagLibraryProvider).value?.entries.length ?? 0;
    final vibeList = ref.read(vibeLibraryProvider).value ?? const [];
    if (tagN == 0 && vibeList.isEmpty) {
      hintSnack(
        context,
        l10nNow.desktopNoLocalContentToBackUp,
        icon: Icons.info_outline,
      );
      return;
    }
    final picBytes = await ref.read(tagCloudBackupProvider).localPreviewBytes();
    if (!mounted) return;
    final vibeBytes = vibeList
        .where((e) => e.needsPush)
        .fold(0, (a, e) => a + e.sizeBytes);
    final over = picBytes > kPreviewQuotaBytes;
    final tagCloudN = switch (_tagSlot) {
      _RemoteLoaded(:final data) => data.count,
      _ => 0,
    };
    final picked = await showImportPicker(
      context,
      title: l10nNow.desktopChooseContentToBackUp,
      cloudAction: CloudPickerAction.planaBackup,
      confirmLabel: l10nNow.backup,
      mergeHint: false,
      options: [
        ImportOption(
          key: 'tag',
          label: l10nNow.inspirationLibrary,
          detail: l10nNow.itemsN(tagN),
          uploadBytes: picBytes,
          size: picBytes > 0
              ? l10nNow.backupPreviewSize(fmtBytes(picBytes))
              : null,
          enabled: tagN > 0 && !over,
          note: !over && tagCloudN > 0
              ? l10nNow.backupReplaceCloudItems(tagCloudN)
              : null,
          warning: over
              ? l10nNow.backupPreviewLimit(fmtBytes(kPreviewQuotaBytes))
              : null,
        ),
        ImportOption(
          key: 'vibe',
          label: 'Vibe',
          detail: l10nNow.itemsN(vibeList.length),
          uploadBytes: vibeBytes,
          size: vibeBytes > 0
              ? l10nNow.backupUploadSize(fmtBytes(vibeBytes))
              : l10nNow.backupUnchanged,
          enabled: vibeList.isNotEmpty,
        ),
      ],
    );
    if (picked == null || picked.isEmpty || !mounted) return;
    unawaited(
      ref
          .read(cloudJobProvider.notifier)
          .backup(
            sid,
            inspiration: picked.contains('tag'),
            vibes: picked.contains('vibe'),
          ),
    );
  }

  Future<void> _cloudRestore() async {
    if (!_idle) return;
    final sid = _sessionOrHint();
    if (sid == null) return;
    setState(() {
      _busyOp = _BackupOp.restoreCheck;
      _progress = l10nNow.backupComparing;
    });
    final client = ref.read(backendClientProvider);
    final (tag, vibe) = await (
      _orNull(client.getTagBackup(sid)),
      _orNull(ref.read(vibeCloudSyncProvider).previewRestore()),
    ).wait;
    if (!mounted) return;
    setState(() {
      _busyOp = null;
      _progress = '';
    });

    var tagN = 0;
    for (final v in [
      ...?tag?.categories.values,
      ...?(tag?.custom?['items'] as Map?)?.values,
    ]) {
      if (v is List) tagN += v.length;
    }
    final tagOver = tag == null
        ? 0
        : ref
              .read(tagLibraryProvider.notifier)
              .previewMerge(tag.categories, custom: tag.custom)
              .overwrite;
    final vibeN = vibe == null
        ? 0
        : vibe.willAdd.length + vibe.willOverwrite.length;
    if (tagN == 0 && vibeN == 0) {
      hintSnack(
        context,
        tag == null || vibe == null
            ? l10nNow.backupCloudReadFailed
            : l10nNow.backupNothingToRestore,
        icon: Icons.cloud_off_outlined,
      );
      return;
    }
    final picked = await showImportPicker(
      context,
      title: l10nNow.desktopChooseContentToRestore,
      cloudAction: CloudPickerAction.planaRestore,
      confirmLabel: l10nNow.restore,
      options: [
        ImportOption(
          key: 'tag',
          label: l10nNow.inspirationLibrary,
          detail: tag == null
              ? l10nNow.backupReadFailed
              : (tagN > 0 ? l10nNow.itemsN(tagN) : l10nNow.backupNoneYet),
          enabled: tagN > 0,
          conflict: tagOver,
        ),
        ImportOption(
          key: 'vibe',
          label: 'Vibe',
          detail: vibe == null
              ? l10nNow.backupReadFailed
              : (vibeN > 0 ? l10nNow.itemsN(vibeN) : l10nNow.backupUpToDate),
          enabled: vibeN > 0,
          conflict: vibe?.willOverwrite.length ?? 0,
        ),
      ],
    );
    if (picked == null || picked.isEmpty || !mounted) return;
    unawaited(
      ref
          .read(cloudJobProvider.notifier)
          .restore(
            sid,
            inspiration: picked.contains('tag') && tag != null
                ? (
                    categories: tag.categories,
                    custom: tag.custom,
                    pools: tag.pools,
                    codexFavorites: tag.codexFavorites,
                  )
                : null,
            inspirationCount: tagN,
            vibes: picked.contains('vibe'),
            vibeCount: vibeN,
          ),
    );
  }

  // ---- Google 云端硬盘 ----

  Future<void> _loadDrive() async {
    final readId = ++_driveReadId;
    if (ref.read(googleDriveAuthProvider) == null) return;
    setState(() => _driveSlot = const _RemoteLoading());
    _RemoteSlot<_DriveInfo> nextSlot = const _RemoteFailed();
    try {
      final st = await ref.read(driveBackupProvider).status();
      nextSlot = _RemoteLoaded(st);
    } catch (_) {}
    if (mounted &&
        readId == _driveReadId &&
        ref.read(googleDriveAuthProvider) != null) {
      setState(() => _driveSlot = nextSlot);
    }
  }

  Future<void> _driveVault() async {
    if (!_idle || !await _ensureDrive() || !mounted) return;
    final backup = ref.read(driveBackupProvider);
    final scope = backup.accountScope;
    setState(() => _busyOp = _BackupOp.driveVault);
    try {
      final changed = await DriveVaultDialog.show(
        context,
        repository: backup.vaultRepository(),
        settings: backup.vaults!,
        scope: scope,
      );
      if (changed && mounted) await _loadDrive();
    } catch (e) {
      if (mounted) hintSnack(context, vaultErrorText(e));
    } finally {
      if (mounted) setState(() => _busyOp = null);
    }
  }

  Future<bool> _importDriveClient() async {
    final picker = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['json'],
    );
    final file = picker?.files.singleOrNull;
    if (file == null || !mounted) return false;
    try {
      if (file.size > 65536 || file.path == null) throw const FormatException();
      final raw = await File(file.path!).readAsString();
      if (!mounted) return false;
      await ref.read(googleDriveAuthProvider.notifier).configure(raw);
      if (mounted) hintSnack(context, context.l10n.desktopDriveConfigSaved);
      return true;
    } catch (_) {
      if (mounted) {
        hintSnack(
          context,
          context.l10n.desktopDriveConfigInvalid,
          icon: Icons.error_outline,
        );
      }
      return false;
    }
  }

  /// 没连就先连;连上(或本来就连着)返回 true。
  Future<bool> _ensureDrive() async {
    if (ref.read(googleDriveAuthProvider) != null) return true;
    setState(() => _busyOp = _BackupOp.driveConnect);
    var ok = false;
    try {
      final auth = ref.read(googleDriveAuthProvider.notifier);
      if (!await auth.hasClient()) {
        if (mounted) {
          hintSnack(
            context,
            context.l10n.driveClientNotConfigured,
            icon: Icons.info_outline,
          );
        }
        return false;
      }
      ok = await auth.connect();
      if (!ok && mounted) {
        hintSnack(context, l10nNow.desktopCanceled, icon: Icons.info_outline);
      }
    } on DriveException catch (e) {
      if (mounted) hintSnack(context, e.message, icon: Icons.error_outline);
    } catch (e) {
      if (mounted) {
        hintSnack(
          context,
          l10nNow.backupGoogleSignInFailed('$e'),
          icon: Icons.error_outline,
        );
      }
    } finally {
      if (mounted) setState(() => _busyOp = null);
    }
    if (ok && mounted) unawaited(_loadDrive());
    return ok && mounted;
  }

  Future<void> _driveAccount() async {
    if (!_idle) return;
    if (ref.read(googleDriveAuthProvider) == null) {
      await _ensureDrive();
      return;
    }
    final ok = await confirmDialog(
      context,
      title: l10nNow.desktopDisconnectGoogleAccount,
      message: l10nNow.desktopYourDriveBackupsAreRetainedReconnectTheSame,
      confirmLabel: l10nNow.desktopDisconnect,
    );
    if (!ok || !mounted) return;
    _driveReadId++;
    await ref.read(googleDriveAuthProvider.notifier).disconnect();
    if (mounted) {
      setState(() => _driveSlot = const _RemoteInitial());
    }
  }

  /// 比对阶段的进度:整体百分比。
  void _tickDrive(String label, int done, int total) {
    if (mounted) {
      setState(
        () => _progress = total > 0
            ? l10nNow.backupComparingPercent((done * 100 / total).floor())
            : l10nNow.backupComparing,
      );
    }
  }

  Future<void> _driveBackup({bool overwrite = false}) async {
    if (!_idle) return;
    if (!await _ensureDrive()) return;
    setState(() {
      _busyOp = _BackupOp.driveBackupCheck;
      _progress = l10nNow.backupComparing;
    });
    DriveBackupPlan? plan;
    var ownershipTransferred = false;
    try {
      try {
        plan = await ref.read(driveBackupProvider).plan(onProgress: _tickDrive);
      } catch (e) {
        if (mounted) {
          hintSnack(
            context,
            e is VaultProblem || e is DriveException
                ? vaultErrorText(e)
                : l10nNow.backupDriveReadFailed('$e'),
            icon: Icons.cloud_off_outlined,
          );
        }
        return;
      }
      if (!mounted) return;
      if (!plan.hasTags && !plan.hasVibes) {
        hintSnack(
          context,
          l10nNow.desktopNoLocalContentToBackUp,
          icon: Icons.info_outline,
        );
        return;
      }
      final free = plan.free;
      final pic = plan.previewBytes, vb = plan.vibeBytes;
      bool fits(int n) => free == null || n <= free;
      final full = free == null
          ? null
          : l10nNow.backupDriveInsufficient(fmtBytes(free));
      setState(() {
        _busyOp = _BackupOp.driveBackupPick;
        _progress = '';
      });
      final picked = await showImportPicker(
        context,
        title: overwrite ? l10nNow.driveReplaceTitle : l10nNow.driveSmartBackup,
        cloudAction: overwrite
            ? CloudPickerAction.driveOverwrite
            : CloudPickerAction.driveBackup,
        availableBytes: free,
        notice: overwrite ? l10nNow.driveReplaceHint : l10nNow.driveMergeHint,
        confirmLabel: overwrite ? l10nNow.driveReplaceTitle : l10nNow.backup,
        mergeHint: false,
        options: [
          ImportOption(
            key: 'tag',
            label: l10nNow.inspirationLibrary,
            detail: l10nNow.driveCounts(plan.tagCount, plan.cloudTagCount),
            uploadBytes: pic,
            size: pic > 0 ? l10nNow.backupUploadPreviews(fmtBytes(pic)) : null,
            enabled: plan.hasTags && fits(pic),
            warning: fits(pic) ? null : full,
          ),
          ImportOption(
            key: 'vibe',
            label: 'Vibe',
            detail: l10nNow.driveCounts(
              plan.vibeState.length,
              plan.cloudVibeCount,
            ),
            uploadBytes: vb,
            size: vb > 0
                ? l10nNow.backupUploadSize(fmtBytes(vb))
                : l10nNow.backupUnchanged,
            enabled: plan.hasVibes && fits(vb),
            warning: fits(vb) ? null : full,
          ),
        ],
      );
      if (picked == null || picked.isEmpty || !mounted) return;
      final need =
          (picked.contains('tag') ? pic : 0) +
          (picked.contains('vibe') ? vb : 0);
      if (!fits(need)) {
        hintSnack(
          context,
          l10nNow.backupDriveRemaining(fmtBytes(free!), fmtBytes(need)),
          icon: Icons.cloud_off_outlined,
        );
        return;
      }
      ownershipTransferred = true;
      unawaited(
        ref
            .read(cloudJobProvider.notifier)
            .driveBackup(
              plan,
              inspiration: picked.contains('tag'),
              vibes: picked.contains('vibe'),
              overwrite: overwrite,
            ),
      );
    } finally {
      if (!ownershipTransferred) {
        plan?.drive.close();
      }
      if (mounted) {
        setState(() {
          _busyOp = null;
          _progress = '';
        });
      }
    }
  }

  Future<void> _driveRestore({bool fromCompatible = false}) async {
    if (!_idle) return;
    if (!await _ensureDrive()) return;
    setState(() {
      _busyOp = _BackupOp.driveRestoreCheck;
      _progress = l10nNow.desktopLoading;
    });
    DriveSnapshot? snap;
    var ownershipTransferred = false;
    try {
      var failed = false;
      try {
        snap = await ref
            .read(driveBackupProvider)
            .snapshot(fromCompatible: fromCompatible);
      } catch (e) {
        failed = true;
        if (mounted) {
          hintSnack(context, switch (e) {
            VaultProblem() => vaultErrorText(e),
            DriveException(:final message) ||
            FormatException(:final message) => message,
            _ => l10nNow.backupDriveReadFailed('$e'),
          }, icon: Icons.cloud_off_outlined);
        }
      }
      if (snap == null) {
        if (!failed && mounted) {
          hintSnack(
            context,
            l10nNow.desktopNoBackupsInGoogleDriveYet,
            icon: Icons.info_outline,
          );
        }
        return;
      }
      if (!mounted) return;
      final tagN = DriveBackup.entryCount(snap);
      final insp = snap.inspiration;
      final tagOver = insp == null
          ? 0
          : ref
                .read(tagLibraryProvider.notifier)
                .previewMerge(
                  insp['categories'] is Map<String, dynamic>
                      ? insp['categories'] as Map<String, dynamic>
                      : const {},
                  custom: insp['custom'] is Map<String, dynamic>
                      ? insp['custom'] as Map<String, dynamic>
                      : null,
                )
                .overwrite;
      final localIds = {
        for (final e in ref.read(vibeLibraryProvider).value ?? const []) e.id,
      };
      final vibes = snap.vibes;
      setState(() {
        _busyOp = _BackupOp.driveRestorePick;
        _progress = '';
      });
      final picked = await showImportPicker(
        context,
        title: fromCompatible
            ? l10nNow.vaultImportCompatible
            : l10nNow.desktopChooseContentToRestore,
        cloudAction: CloudPickerAction.driveRestore,
        notice: fromCompatible ? l10nNow.vaultImportHint : null,
        confirmLabel: l10nNow.restore,
        options: [
          ImportOption(
            key: 'tag',
            label: l10nNow.inspirationLibrary,
            detail: tagN > 0 ? l10nNow.itemsN(tagN) : l10nNow.backupNoneYet,
            enabled: tagN > 0,
            conflict: tagOver,
          ),
          ImportOption(
            key: 'vibe',
            label: 'Vibe',
            detail: vibes.isNotEmpty
                ? l10nNow.itemsN(vibes.length)
                : l10nNow.backupNoneYet,
            enabled: vibes.isNotEmpty,
            conflict: vibes.where((v) => localIds.contains(v['id'])).length,
          ),
        ],
      );
      if (picked == null || picked.isEmpty || !mounted) return;
      ownershipTransferred = true;
      unawaited(
        ref
            .read(cloudJobProvider.notifier)
            .driveRestore(
              snap,
              inspiration: picked.contains('tag'),
              vibes: picked.contains('vibe'),
            ),
      );
    } finally {
      if (!ownershipTransferred) {
        snap?.drive.close();
      }
      if (mounted) {
        setState(() {
          _busyOp = null;
          _progress = '';
        });
      }
    }
  }

  // ---- 文件导入 ----

  Future<void> _importFile() async {
    if (!_idle) return;
    // withData: false —— 全量备份可能上百 MB,拿路径流式解析,别整份读进内存
    final res = await FilePicker.platform.pickFiles(
      type: FileType.any, // 备份是 .json,但各家文件管理器的 mime 过滤不可靠
    );
    final file = res?.files.firstOrNull;
    if (file == null || !mounted) return;
    setState(() {
      _busyOp = _BackupOp.importFile;
      _progress = '';
      _result = null;
    });
    try {
      final path = file.path;
      final WebBackupImportOutcome? out;
      if (path != null && await LocalBackupFile.isZip(path)) {
        if (!mounted) return;
        out = await _importLocalBackup(path);
      } else {
        final j = await readPickedJson(file);
        if (!mounted) return;
        if (j is Map<String, dynamic> &&
            j['meta'] is Map &&
            (j['meta'] as Map)['identifier'] == kWebBackupIdentifier) {
          out = await _importWebBackup(WebBackup.fromDecoded(j));
        } else if (j is Map<String, dynamic> &&
            j['identifier'] == kBackupFileIdentifier) {
          final f = parseBackupFile(j);
          out = await _importTagFile(f.cat, f.items);
        } else {
          throw FormatException(context.l10n.notBackupFile);
        }
      }
      if (out == null || !mounted) return; // 自选面板里取消
      setState(() => _result = out);
      hintSnack(
        context,
        out.errors.isEmpty
            ? context.l10n.importComplete
            : context.l10n.importCompleteFailed(out.errors.length),
        icon: out.errors.isEmpty ? Icons.check : Icons.warning_amber_outlined,
      );
    } on FormatException catch (e) {
      if (mounted) {
        hintSnack(
          context,
          e.message.isEmpty ? context.l10n.notValidJson : e.message,
          icon: Icons.error_outline,
        );
      }
    } catch (e) {
      if (mounted) {
        hintSnack(
          context,
          context.l10n.importFailed('$e'),
          icon: Icons.error_outline,
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _busyOp = null;
          _progress = '';
        });
      }
    }
  }

  /// 本 App 导出的备份包:灵感库 / Vibe 自选导入,按 id 合并。
  Future<WebBackupImportOutcome?> _importLocalBackup(String path) async {
    final file = await LocalBackupFile.openAsync(path);
    try {
      if (!mounted) return null;
      final l = context.l10n;
      final tagN = file.inspirationCount, vibeN = file.vibeCount;
      if (tagN == 0 && vibeN == 0) throw FormatException(l.fileNoEntries);
      var conflict = 0;
      if (tagN > 0) {
        final j = await file.readInspiration();
        if (!mounted) return null;
        if (j != null) {
          conflict = ref
              .read(tagLibraryProvider.notifier)
              .previewMerge(
                j['categories'] is Map<String, dynamic>
                    ? j['categories'] as Map<String, dynamic>
                    : const {},
                custom: j['custom'] is Map<String, dynamic>
                    ? j['custom'] as Map<String, dynamic>
                    : null,
              )
              .overwrite;
        }
      }
      final picked = await showImportPicker(
        context,
        title: l.chooseImportContent,
        options: [
          ImportOption(
            key: 'tag',
            label: l.inspirationLibrary,
            detail: l.itemsN(tagN),
            enabled: tagN > 0,
            conflict: conflict,
          ),
          ImportOption(
            key: 'vibe',
            label: 'Vibe',
            detail: l.itemsN(vibeN),
            enabled: vibeN > 0,
          ),
        ],
      );
      if (picked == null || picked.isEmpty) return null;
      final backup = ref.read(localBackupProvider);
      final rows = <(String, String)>[];
      final errors = <String>[];
      if (picked.contains('tag')) {
        try {
          final r = await backup.importInspiration(file, onProgress: _tickTag);
          rows.add((
            l.inspirationLibrary,
            l.addedUpdated(
              r.stat.values.fold(0, (a, s) => a + s.added),
              r.stat.values.fold(0, (a, s) => a + s.updated),
            ),
          ));
          if (r.favoritesAdded > 0) {
            rows.add((
              l10nNow.backupCodexFavorites,
              l10nNow.backupFavoritesAdded(r.favoritesAdded),
            ));
          }
        } catch (e) {
          errors.add(l10nNow.inspirationImportFailed('$e'));
        }
      }
      if (picked.contains('vibe')) {
        try {
          final n = await backup.importVibes(file, onProgress: _tick);
          rows.add(('Vibe', l.itemsN(n)));
        } catch (e) {
          errors.add(l10nNow.vibeImportFailed('$e'));
        }
      }
      return (rows: rows, errors: errors);
    } finally {
      await file.close();
    }
  }

  /// web「设置 → 数据备份」的全量备份:五类自选导入。
  Future<WebBackupImportOutcome?> _importWebBackup(WebBackup b) {
    if (b.isEmpty) throw FormatException(context.l10n.webBackupEmpty);
    return runWebBackupImport(
      context,
      ref,
      b,
      onProgress: (label, done, total) {
        if (mounted) setState(() => _progress = '$label $done/$total');
      },
    );
  }

  /// 灵感库单分类 JSON(本 app / web tag-manager 导出):落进文件写明的分类。
  Future<WebBackupImportOutcome?> _importTagFile(
    TagCategory cat,
    List<Map<String, dynamic>> items,
  ) async {
    final custom = ref.read(tagLibraryProvider).value?.customDefs ?? const [];
    if (cat.isCustom && !custom.any((d) => d.key == cat)) {
      throw FormatException(context.l10n.customCatMissing);
    }
    if (items.isEmpty) throw FormatException(context.l10n.fileNoEntries);
    final lib = ref.read(tagLibraryProvider.notifier);
    final d = tagCategoryDef(cat);
    final l = context.l10n;
    final label = l.inspirationOf(d.label);
    final payload = {d.webId: items};
    final picked = await showImportPicker(
      context,
      title: context.l10n.chooseImportContent,
      options: [
        ImportOption(
          key: d.webId,
          label: label,
          detail: context.l10n.itemsN(items.length),
          conflict: lib.previewMerge(payload).overwrite,
        ),
      ],
    );
    if (picked == null || picked.isEmpty) return null;
    final s = (await ref
        .read(tagCloudBackupProvider)
        .withResolver(
          (resolve) => lib.mergeBackup(payload, resolvePreview: resolve),
        ))[cat];
    return (
      rows: [(label, l.addedUpdated(s?.added ?? 0, s?.updated ?? 0))],
      errors: const <String>[],
    );
  }

  // ---- 文件导出 ----

  /// 灵感库(含预览原图、标签池、法典收藏)与 Vibe 库(含编码)打成一个 zip。
  Future<void> _exportBackup() async {
    if (!_idle) return;
    final tagN = ref.read(tagLibraryProvider).value?.entries.length ?? 0;
    final vibeN = ref.read(vibeLibraryProvider).value?.length ?? 0;
    final l = context.l10n;
    if (tagN == 0 && vibeN == 0) {
      hintSnack(
        context,
        l10nNow.desktopNoLocalContentToExport,
        icon: Icons.info_outline,
      );
      return;
    }
    final picked = await showImportPicker(
      context,
      title: l10nNow.desktopChooseContentToExport,
      confirmLabel: l.export,
      mergeHint: false,
      options: [
        ImportOption(
          key: 'tag',
          label: l.inspirationLibrary,
          detail: l.itemsN(tagN),
          enabled: tagN > 0,
        ),
        ImportOption(
          key: 'vibe',
          label: 'Vibe',
          detail: l.itemsN(vibeN),
          enabled: vibeN > 0,
        ),
      ],
    );
    if (picked == null || picked.isEmpty || !mounted) return;
    setState(() {
      _busyOp = _BackupOp.exportFile;
      _progress = '';
    });
    File? zip;
    try {
      zip = await ref
          .read(localBackupProvider)
          .export(
            inspiration: picked.contains('tag'),
            vibes: picked.contains('vibe'),
            onProgress: _tick,
          );
      if (!mounted) return;
      setState(() => _progress = '');
      final now = DateTime.now();
      final date =
          '${now.year}${now.month.toString().padLeft(2, '0')}'
          '${now.day.toString().padLeft(2, '0')}';
      final path = await saveFileAs(
        zip,
        fileName: 'plana_backup_$date.zip',
        mime: 'application/zip',
      );
      if (path != null && mounted) {
        hintSnack(
          context,
          l10nNow.desktopExported,
          icon: Icons.check_circle_outline,
        );
      }
    } on PlatformException catch (e) {
      if (mounted) {
        hintSnack(
          context,
          l.exportFailed(e.message ?? e.code),
          icon: Icons.error_outline,
        );
      }
    } catch (e) {
      if (mounted) {
        hintSnack(context, l.exportFailed('$e'), icon: Icons.error_outline);
      }
    } finally {
      try {
        await zip?.delete();
      } catch (_) {}
      if (mounted) {
        setState(() {
          _busyOp = null;
          _progress = '';
        });
      }
    }
  }

  String _cloudStatus(bool authed, _RemoteSlot<_Cloud> slot) {
    if (!authed) return context.l10n.notAvailableYet;
    return switch (slot) {
      _RemoteInitial() || _RemoteLoading() => l10nNow.desktopLoading,
      _RemoteFailed() => l10nNow.backupReadFailed,
      _RemoteLoaded(:final data) when data.updatedAt <= 0 =>
        l10nNow.backupNoneYet,
      _RemoteLoaded(:final data) =>
        '${l10nNow.itemsN(data.count)} · ${_when(DateTime.fromMillisecondsSinceEpoch(data.updatedAt * 1000))}',
    };
  }

  /// 云端硬盘里某一块的条数与时间。
  String _driveStatus(DriveSection? Function(_DriveInfo info) pick) {
    return switch (_driveSlot) {
      _RemoteInitial() || _RemoteLoading() => l10nNow.desktopLoading,
      _RemoteFailed() => l10nNow.backupReadFailed,
      _RemoteLoaded(:final data) => switch (pick(data)) {
        final s? => '${l10nNow.itemsN(s.count)} · ${_when(s.at)}',
        null => l10nNow.backupNoneYet,
      },
    };
  }

  static String _when(DateTime t) {
    final d = DateTime.now().difference(t);
    return d.inMinutes < 1
        ? l10nNow.justNow
        : d.inHours < 1
        ? l10nNow.backupMinutesAgo(d.inMinutes)
        : d.inDays < 1
        ? l10nNow.backupHoursAgo(d.inHours)
        : d.inDays < 30
        ? l10nNow.backupDaysAgo(d.inDays)
        : '${t.year}-${t.month.toString().padLeft(2, '0')}-'
              '${t.day.toString().padLeft(2, '0')}';
  }

  /// 动作行在跑时的右侧值:进度或「处理中…」。
  String? _busyValue(_BackupOp op) => _busyOp == op
      ? (_progress.isEmpty ? context.l10n.processing : _progress)
      : null;

  /// 云端任务那两行的右侧值。
  String? _jobValue(CloudJobState job, CloudJobKind kind) {
    final checking = switch (kind) {
      CloudJobKind.backup => false,
      CloudJobKind.restore => _busyOp == _BackupOp.restoreCheck,
      CloudJobKind.driveBackup => _busyOp == _BackupOp.driveBackupCheck,
      CloudJobKind.driveRestore => _busyOp == _BackupOp.driveRestoreCheck,
    };
    if (checking) return _progress;
    return switch (job) {
      CloudJobRunning(kind: final k, :final progress) when k == kind =>
        progress.isEmpty ? context.l10n.processing : progress,
      CloudJobRunning() || CloudJobIdle() => null,
    };
  }

  @override
  Widget build(BuildContext context) {
    final authed =
        ref.watch(extendedAccessProvider) &&
        ref.watch(botSessionProvider).value != null;
    final job = ref.watch(cloudJobProvider);
    final driveEmail = ref.watch(googleDriveAuthProvider);
    ref.listen(cloudJobProvider, (prev, next) {
      if (prev case CloudJobRunning(:final kind) when !next.busy) {
        _showJobResult(next);
        if (kind.isDrive) {
          _loadDrive();
        } else {
          _loadTagCloud();
          _loadVibeCloud();
        }
      }
    });
    final idle = _busyOp == null && !job.busy;
    return SettingsScaffold(
      appBar: AppBar(
        title: Text(
          ref.watch(desktopModeProvider)
              ? context.l10n.desktopBackupAndImport
              : context.l10n.backup,
        ),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(14, 8, 14, 24),
        children: [
          const SettingsPageHeader(),
          if (authed) ...[
            SettingsLabel(context.l10n.cloudBackup),
            SettingsCard(
              children: [
                SettingsRow(
                  icon: Icons.lightbulb_outline,
                  title: context.l10n.inspirationLibrary,
                  value: _cloudStatus(authed, _tagSlot),
                ),
                SettingsRow(
                  icon: Icons.palette_outlined,
                  title: 'Vibe',
                  value: _cloudStatus(authed, _vibeSlot),
                ),
                SettingsRow(
                  icon: Icons.cloud_upload_outlined,
                  title: context.l10n.backupToCloud,
                  value: _jobValue(job, CloudJobKind.backup),
                  onTap: idle ? _cloudBackup : null,
                ),
                SettingsRow(
                  icon: Icons.cloud_download_outlined,
                  title: context.l10n.restoreFromCloud,
                  value: _jobValue(job, CloudJobKind.restore),
                  onTap: idle ? _cloudRestore : null,
                ),
              ],
            ),
            const SizedBox(height: 16),
          ],
          SettingsLabel(l10nNow.backupDriveName),
          SettingsCard(
            children: [
              if (driveEmail == null)
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      icon: const Icon(Icons.login),
                      label: Text(
                        _busyOp == _BackupOp.driveConnect
                            ? context.l10n.backupConnecting
                            : context.l10n.signInGoogleDrive,
                      ),
                      onPressed: idle ? _ensureDrive : null,
                    ),
                  ),
                )
              else
                SettingsRow(
                  icon: Icons.account_circle_outlined,
                  title: l10nNow.desktopAccount,
                  value: driveEmail,
                  onTap: idle ? _driveAccount : null,
                ),
              if (driveEmail != null) ...[
                SettingsRow(
                  icon: Icons.enhanced_encryption_outlined,
                  title: context.l10n.vaultTitle,
                  value: ref.read(driveBackupProvider).vaultId == null
                      ? context.l10n.vaultOff
                      : context.l10n.vaultOn,
                  onTap: idle ? _driveVault : null,
                ),
                SettingsRow(
                  icon: Icons.lightbulb_outline,
                  title: context.l10n.inspirationLibrary,
                  value: _driveStatus((d) => d.tags),
                ),
                SettingsRow(
                  icon: Icons.palette_outlined,
                  title: 'Vibe',
                  value: _driveStatus((d) => d.vibes),
                ),
              ],
              SettingsRow(
                icon: Icons.cloud_upload_outlined,
                title: l10nNow.desktopBackUpToGoogleDrive,
                value: _jobValue(job, CloudJobKind.driveBackup),
                onTap: idle ? _driveBackup : null,
              ),
              SettingsRow(
                icon: Icons.cloud_download_outlined,
                title: l10nNow.desktopRestoreFromGoogleDrive,
                value: _jobValue(job, CloudJobKind.driveRestore),
                onTap: idle ? _driveRestore : null,
              ),
              IconTheme.merge(
                data: const IconThemeData(size: SettingsRow.chevronSize),
                child: ExpansionTile(
                  tilePadding: const EdgeInsets.symmetric(
                    horizontal: SettingsRow.horizontalInset,
                  ),
                  shape: const Border(),
                  collapsedShape: const Border(),
                  title: Text(context.l10n.advancedSettings),
                  children: [
                    if (driveEmail != null &&
                        ref.read(driveBackupProvider).vaultId != null)
                      SettingsRow(
                        icon: Icons.cloud_download_outlined,
                        title: context.l10n.vaultImportCompatible,
                        onTap: idle
                            ? () => _driveRestore(fromCompatible: true)
                            : null,
                      ),
                    if (driveEmail != null)
                      SettingsRow(
                        icon: Icons.cloud_upload_outlined,
                        title: context.l10n.driveReplaceTitle,
                        onTap: idle
                            ? () => _driveBackup(overwrite: true)
                            : null,
                      ),
                    SettingsRow(
                      icon: Icons.file_open_outlined,
                      title: context.l10n.desktopDriveImportConfig,
                      value: driveEmail == null
                          ? null
                          : context.l10n.desktopDriveDisconnectFirst,
                      onTap: idle && driveEmail == null
                          ? _importDriveClient
                          : null,
                    ),
                    if (ref.watch(bundledDriveClientProvider) != null &&
                        driveEmail == null)
                      SettingsRow(
                        icon: Icons.restore,
                        title: context.l10n.useBundledDriveClient,
                        onTap: !idle
                            ? null
                            : () async {
                                await ref
                                    .read(googleDriveAuthProvider.notifier)
                                    .useBundledClient();
                                if (context.mounted) {
                                  hintSnack(
                                    context,
                                    context.l10n.desktopDriveConfigSaved,
                                  );
                                }
                              },
                      ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          SettingsLabel(context.l10n.importLabel),
          SettingsCard(
            children: [
              SettingsRow(
                icon: Icons.folder_open_outlined,
                title: context.l10n.selectBackupFile,
                value: _busyValue(_BackupOp.importFile),
                onTap: idle ? _importFile : null,
              ),
              if (ref.watch(desktopModeProvider))
                SettingsRowTextTheme(
                  child: ListTile(
                    key: const ValueKey('backup-external-oc'),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: SettingsRow.horizontalInset,
                    ),
                    leading: const Icon(Icons.add_link),
                    title: Text(context.l10n.externalOcLibraries),
                    subtitle: Text(context.l10n.externalOcImportHint),
                    trailing: Icon(
                      Icons.chevron_right,
                      size: SettingsRow.chevronSize,
                      color: context.scheme.outline,
                    ),
                    onTap: idle
                        ? () => Navigator.of(context, rootNavigator: true)
                              .push<void>(
                                MaterialPageRoute(
                                  builder: (_) => const OcSourcePage(),
                                ),
                              )
                        : null,
                  ),
                ),
            ],
          ),
          if (_result case final r?) ...[
            const SizedBox(height: 10),
            _ResultCard(r),
          ],
          const SizedBox(height: 16),
          SettingsLabel(context.l10n.export),
          SettingsCard(
            children: [
              SettingsRow(
                icon: Icons.save_alt_outlined,
                title: l10nNow.desktopExportToFile,
                value: _busyValue(_BackupOp.exportFile),
                onTap: idle ? _exportBackup : null,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 导入结果:逐类结果行 + 失败原因。
class _ResultCard extends StatelessWidget {
  const _ResultCard(this.result);

  final WebBackupImportOutcome result;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return SettingsCard(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 13, 16, 13),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                context.l10n.importResult,
                style: context.texts.bodyMedium!.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 4),
              for (final (k, v) in result.rows)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 5),
                  child: Row(
                    children: [
                      Expanded(child: Text(k, style: context.texts.bodyMedium)),
                      Text(
                        v,
                        style: mono(
                          context,
                          size: 12.5,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              for (final e in result.errors)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    e,
                    style: context.texts.bodySmall!.copyWith(
                      color: scheme.error,
                      height: 1.5,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}
