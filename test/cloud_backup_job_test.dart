import 'package:flutter_test/flutter_test.dart';
import 'package:plana_app/features/profile/cloud_backup_job.dart';

void main() {
  test('CloudJobState 密封变体保持不变量', () {
    const idle = CloudJobIdle(result: (text: '备份完成', ok: true));
    expect(idle.busy, isFalse);
    expect(idle.kind, isNull);
    expect(idle.progress, isEmpty);
    expect(idle.result?.ok, isTrue);

    const running = CloudJobRunning(CloudJobKind.backup, progress: '42%');
    expect(running.busy, isTrue);
    expect(running.kind, CloudJobKind.backup);
    expect(running.progress, '42%');
    expect(running.result, isNull);
    expect(CloudJobKind.driveBackup.isDrive, isTrue);
    expect(CloudJobKind.driveRestore.isDrive, isTrue);
    expect(CloudJobKind.backup.isDrive, isFalse);
  });
}
