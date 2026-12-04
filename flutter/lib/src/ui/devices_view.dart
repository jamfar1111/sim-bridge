/// Paired-devices screen (EasyCall parity, review 2026-12-04 §2-5):
/// the list of paired devices with per-device forget.
///
/// The list comes from the KeyStore list API ([KeyStore.pairedCentrals]
/// + [KeyStore.removePairedCentral]); this screen only renders what
/// it is given, so it is testable without secure storage. The model
/// exposes the list through [AppModel.pairedCentrals] (Android hub
/// side) with a single-peer fallback on the iPhone side, and forgets
/// through [AppModel.forgetPairedCentral].
///
/// Pairing date / last seen come from the KeyStore record when it has
/// them ([PairedDeviceDisplay.pairedAt] / [lastSeenAt]) — records
/// written before the store recorded dates still carry `null`.
library;

import 'package:material_ui/material_ui.dart';

import '../protocol/crypto.dart';
import 'empty_state.dart';
import 'widgets.dart';

/// One paired device, as shown on the screen.
class PairedDeviceDisplay {
  const PairedDeviceDisplay({
    required this.name,
    required this.kind,
    this.keyFingerprint,
    this.staticKey,
    this.pairedAt,
    this.lastSeenAt,
  });

  /// From a KeyStore entry: the name + kind it stores, plus a short
  /// key fingerprint so two same-named devices stay distinguishable.
  factory PairedDeviceDisplay.fromCentral(PairedCentral central) {
    final fingerprint = central.staticKey.isEmpty
        ? null
        : central.staticKey
            .take(4)
            .map((b) => b.toRadixString(16).padLeft(2, '0'))
            .join();
    return PairedDeviceDisplay(
      name: central.name,
      kind: central.kind,
      keyFingerprint: fingerprint,
      staticKey: List<int>.of(central.staticKey),
      pairedAt: central.pairedAt,
      lastSeenAt: central.lastSeen,
    );
  }

  final String name;

  /// 'iphone' | 'mac' | 'android' | … (as stored by the KeyStore).
  final String kind;

  /// First 4 bytes of the central's static key, hex — or `null`
  /// when the key is unknown (single-peer fallback).
  final String? keyFingerprint;

  /// The central's full static key, for exact matching when
  /// forgetting the device. `null` for the single-peer fallback
  /// (which has no stored key) and for displays built by hand.
  final List<int>? staticKey;

  /// When this device paired, as recorded by the KeyStore — or
  /// `null` when it was paired before the store recorded dates.
  final DateTime? pairedAt;

  /// When this device last had a session, as recorded by the
  /// KeyStore — or `null` when it never had one since the store
  /// started recording.
  final DateTime? lastSeenAt;

  String get kindLabelFa => switch (kind) {
        'iphone' => 'آیفون',
        'mac' => 'مک',
        'android' => 'اندروید',
        _ => 'دستگاه',
      };
}

/// Short date for device rows (`2026/12/4`), Latin digits like the
/// rest of the app (times, versions).
String _dateFa(DateTime d) => '${d.year}/${d.month}/${d.day}';

/// The paired-devices screen: one row per device (name, kind,
/// key id) with a per-device forget button. [onForget] is called
/// after the user confirms; the caller owns the actual removal
/// (KeyStore.removePairedCentral) and rebuilds with the new list.
class DevicesView extends StatelessWidget {
  const DevicesView({
    super.key,
    required this.devices,
    required this.onForget,
  });

  final List<PairedDeviceDisplay> devices;
  final ValueChanged<PairedDeviceDisplay> onForget;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('دستگاه‌های جفت‌شده')),
      body: devices.isEmpty
          ? const Center(
              child: EmptyState(
                icon: Icons.phonelink_off,
                title: 'دستگاهی جفت نشده است',
                subtitle:
                    'پس از جفت‌سازی، دستگاه‌های متصل به این گوشی اینجا نمایش داده می‌شوند.',
              ),
            )
          : ListView.separated(
              padding: const EdgeInsets.symmetric(vertical: 8),
              itemCount: devices.length,
              separatorBuilder: (_, _) => const Divider(height: 1),
              itemBuilder: (context, i) {
                final device = devices[i];
                return _DeviceRow(
                  device: device,
                  onForget: () => _confirmForget(context, device),
                );
              },
            ),
    );
  }

  Future<void> _confirmForget(
      BuildContext context, PairedDeviceDisplay device) async {
    final forget = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('فراموش کردن دستگاه؟'),
        content: Text(
          '«${device.name}» دیگر نمی‌تواند به این گوشی وصل شود. برای وصل شدن دوباره باید از اول جفت شود.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('لغو'),
          ),
          FilledButton(
            key: const ValueKey('device-forget-confirm'),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('فراموش کردن'),
          ),
        ],
      ),
    );
    if (forget == true) onForget(device);
  }
}

class _DeviceRow extends StatelessWidget {
  const _DeviceRow({required this.device, required this.onForget});

  final PairedDeviceDisplay device;
  final VoidCallback onForget;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      key: ValueKey('device-${device.keyFingerprint ?? device.name}'),
      leading: Avatar(name: device.name),
      title: Text(device.name),
      subtitle: Text(
        [
          device.kindLabelFa,
          if (device.keyFingerprint != null)
            'کلید: ${device.keyFingerprint}',
          if (device.pairedAt != null)
            'جفت‌شده: ${_dateFa(device.pairedAt!)}',
          if (device.lastSeenAt != null)
            'آخرین اتصال: ${_dateFa(device.lastSeenAt!)}',
        ].join(' · '),
      ),
      trailing: IconButton(
        key: ValueKey(
            'device-forget-${device.keyFingerprint ?? device.name}'),
        icon: const Icon(Icons.delete_outline),
        tooltip: 'فراموش کردن',
        onPressed: onForget,
      ),
    );
  }
}
