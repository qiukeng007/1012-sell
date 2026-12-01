import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:pospal_stock_app/services/license_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('com.example.pospal_stock_app/license');
  const boundMachine = 'ABCD-EF01-2345-6789-ABCD';
  const registrationCode =
      'PSS1.eyJ2IjoxLCJwa2ciOiJjb20ucWl1a2VuZy5wb3NwYWxzdG9jay5zZWxsIiwibWFjaGluZSI6IkFCQ0QtRUYwMS0yMzQ1LTY3ODktQUJDRCJ9.BM8huB1h49jnvSoT3Szi5rKJ76suK8UPr1rWTGrozPRIrjLTnO6T-5nXtVerZ1z7jzQB-QGLXoXx9T-jb-G_Ag';

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('accepts a signed code bound to this machine', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async => boundMachine);

    await LicenseService.instance.verifyRegistrationCode(registrationCode);
  });

  test('rejects the same signed code on another machine', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      channel,
      (_) async => '1111-2222-3333-4444-5555',
    );

    await LicenseService.instance.getMachineCode(forceRefresh: true);
    await expectLater(
      LicenseService.instance.verifyRegistrationCode(registrationCode),
      throwsA(isA<LicenseException>()),
    );
  });
}
