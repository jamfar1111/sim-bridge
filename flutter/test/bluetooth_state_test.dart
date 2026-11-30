// Tests for the Bluetooth-state query behind link loss (finding U3):
// the Dart `BleLink.bluetoothState` contract, its MissingPluginException
// fallback when the Swift side is not there yet, and the client's
// delegation through a BLE transport (null for anything else).
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sim_bridge/src/link/link.dart';
import 'package:sim_bridge/src/protocol/protocol.dart';

import 'client_test.dart' show ClientHarness, FakeClientAudioSink;

const _bleChannel = MethodChannel('com.simbridge/ble');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('BleLink.bluetoothState returns the native state', () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_bleChannel, (call) async {
      if (call.method == 'bluetoothState') return 'poweredOff';
      return null;
    });
    try {
      expect(await BleLink().bluetoothState(), 'poweredOff');
    } finally {
      messenger.setMockMethodCallHandler(_bleChannel, null);
    }
  });

  test('BleLink.bluetoothState throws when the native side is missing',
      () async {
    // No handler installed: the Swift method is not there yet.
    expect(
      () => BleLink().bluetoothState(),
      throwsA(isA<MissingPluginException>()),
    );
  });

  test('LinkClient.bluetoothState is null for a non-BLE transport',
      () async {
    final h = ClientHarness.open();
    await h.pair();
    expect(await h.client.bluetoothState(), isNull);
    h.close();
  });

  test('LinkClient.bluetoothState reads the radio over BLE', () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_bleChannel, (call) async {
      return switch (call.method) {
        'bluetoothState' => 'unauthorized',
        _ => null,
      };
    });
    try {
      final ble = BleLink();
      final client = LinkClient(
        transportFactory: () async => BleTransport(
          ble,
          // No live events: the HELLO goes nowhere, the connection
          // just sits in handshake — enough for the state query.
          events: const Stream.empty(),
        ),
        ownKey: P256.generate(),
        audioSink: FakeClientAudioSink(),
      );
      client.loadPaired(P256.generate().publicEncoded);
      client.start();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(await client.bluetoothState(), 'unauthorized');
      client.dispose();
    } finally {
      messenger.setMockMethodCallHandler(_bleChannel, null);
    }
  });
}
