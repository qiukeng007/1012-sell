import 'package:flutter_test/flutter_test.dart';

import 'package:pospal_stock_app/models/store_config.dart';

void main() {
  test('new store defaults to account password login', () {
    expect(const StoreConfig().loginMethod, 'account');
  });

  test('saved employee job login remains unchanged', () {
    final config = StoreConfig.fromJson({
      'name': '门店1',
      'account': 'shop',
      'cashierJobNumber': '1001',
      'loginMethod': 'job',
    });
    expect(config.loginMethod, 'job');
  });

  test('legacy store without loginMethod falls back to account login', () {
    final config = StoreConfig.fromJson({
      'name': '门店1',
      'account': 'shop',
    });
    expect(config.loginMethod, 'account');
  });
}
