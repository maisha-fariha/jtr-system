import 'package:flutter_test/flutter_test.dart';
import 'package:jtr_system/data/mappers/order_mapper.dart';

void main() {
  test('leading zeros are kept: "015" is not "15"', () {
    expect(OrderMapper.normalizeTableKey('T015'), '015');
    expect(OrderMapper.normalizeTableKey('15'), '15');
    expect(OrderMapper.normalizeTableKey('015') ==
        OrderMapper.normalizeTableKey('15'), isFalse);
  });

  test('open-by-number sends the number as a string, zeros kept', () {
    final key = OrderMapper.tableKeyForOpenByNumber('015');
    expect(key, '015');
    final payload = OrderMapper.buildOpenTableByNumberPayload(
      tableNumber: key!,
      numberOfGuests: 2,
      waiterId: 3,
    );
    expect(payload['table_number'], '015');
    expect(OrderMapper.tableKeyForOpenByNumber('0'), isNull);
    expect(OrderMapper.tableKeyForOpenByNumber('abc'), isNull);
  });

  test('display label keeps the typed zeros', () {
    final order = OrderMapper.buildSessionPlaceholderOrder(
      tableNumber: 15,
      numberOfGuests: 2,
      tableKey: '015',
    );
    expect(order.number, 'T015');
    expect(
      OrderMapper.displayNumberFromDetail({'id': 0, 'table_number': '015'}),
      'T015',
    );
  });

  test('table matching is exact on the string', () {
    final tables = [
      {'id': 1, 'table_number': '15', 'status': 'available'},
      {'id': 2, 'table_number': '015', 'status': 'available'},
    ];
    expect(OrderMapper.resolveTable(tables, '015')?.id, 2);
    expect(OrderMapper.resolveTable(tables, '15')?.id, 1);
    expect(OrderMapper.resolveTable(tables, '015')?.tableKey, '015');
  });
}
