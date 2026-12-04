/// Update-check dialog for the Link tab (and the once-per-launch
/// automatic check from main.dart).
///
/// The dialog shows the new version, the Persian release notes, and
/// the SHA-256 + size of this platform's build for manual
/// verification. The download itself opens in the browser: the app
/// has no URL launcher and no install flow, so the dialog offers
/// "copy link" and "share link" instead (see update_checker.dart
/// for why in-app download + verify is not possible with Drive
/// distribution).
library;

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:share_plus/share_plus.dart';

import '../log/log.dart';
import '../update/update_checker.dart';

/// Checks the manifest and, when a newer release exists, shows the
/// update dialog. When [manual] is true (the Link tab button) the
/// user also gets feedback for "already up to date" and for a
/// failed check; the automatic launch check stays silent unless an
/// update is found.
Future<void> checkForUpdates(
  BuildContext context, {
  bool manual = false,
}) async {
  UpdateInfo? info;
  try {
    info = await UpdateChecker.check(currentVersion: kAppVersion);
  } catch (e) {
    AppLogger.w('update', 'update check failed: $e');
    if (manual && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('بررسی به‌روزرسانی ناموفق بود؛ '
              'بعداً دوباره تلاش کنید.'),
        ),
      );
    }
    return;
  }
  if (!context.mounted) return;
  final found = info;
  if (found == null) {
    if (manual) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('برنامه به‌روز است.')),
      );
    }
    return;
  }
  await showDialog<void>(
    context: context,
    builder: (context) => _UpdateDialog(info: found),
  );
}

class _UpdateDialog extends StatelessWidget {
  const _UpdateDialog({required this.info});

  final UpdateInfo info;

  @override
  Widget build(BuildContext context) {
    final download = info.downloadFor(defaultTargetPlatform);
    return AlertDialog(
      title: Text('به‌روزرسانی جدید: نسخهٔ ${info.version}'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (info.notesFa != null && info.notesFa!.isNotEmpty)
              Text(info.notesFa!),
            if (download != null) ...[
              const SizedBox(height: 12),
              Text('حجم: ${_formatSize(download.size)}',
                  style: Theme.of(context).textTheme.bodySmall),
              const SizedBox(height: 8),
              const Text('SHA-256 (برای اطمینان پس از دانلود):',
                  style: TextStyle(fontWeight: FontWeight.w600)),
              const SizedBox(height: 4),
              SelectableText(
                download.sha256,
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 11,
                ),
              ),
            ] else ...[
              const SizedBox(height: 12),
              const Text('لینک دانلود برای این گوشی هنوز منتشر '
                  'نشده است؛ کمی بعد دوباره بررسی کنید.'),
            ],
          ],
        ),
      ),
      actions: [
        if (download != null) ...[
          TextButton(
            onPressed: () async {
              await Clipboard.setData(
                  ClipboardData(text: download.url));
              if (context.mounted) {
                Navigator.of(context).pop();
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                      content: Text('لینک دانلود کپی شد.')),
                );
              }
            },
            child: const Text('کپی لینک دانلود'),
          ),
          TextButton(
            onPressed: () async {
              await SharePlus.instance.share(
                ShareParams(
                  text: download.url,
                  subject: 'سیم‌بریج ${info.version}',
                ),
              );
              if (context.mounted) Navigator.of(context).pop();
            },
            child: const Text('اشتراک‌گذاری'),
          ),
        ],
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('بستن'),
        ),
      ],
    );
  }

  static String _formatSize(int bytes) {
    if (bytes >= 1024 * 1024) {
      return '≈ ${(bytes / (1024 * 1024)).toStringAsFixed(0)} مگابایت';
    }
    return '≈ ${(bytes / 1024).toStringAsFixed(0)} کیلوبایت';
  }
}
