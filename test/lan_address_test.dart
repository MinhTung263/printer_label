import 'package:flutter_test/flutter_test.dart';
import 'package:printer_label/printer_label.dart';

void main() {
  group('LanAddress', () {
    test('tryParse nhận IPv4 trần và IPv4:port hợp lệ', () {
      expect(
        LanAddress.tryParse('192.168.1.50'),
        const LanAddress(host: '192.168.1.50', port: 9100),
      );
      expect(
        LanAddress.tryParse('192.168.1.50:9101'),
        const LanAddress(host: '192.168.1.50', port: 9101),
      );
      expect(
        LanAddress.tryParse('LAN:192.168.1.50:9100'),
        const LanAddress(host: '192.168.1.50', port: 9100),
      );
      expect(
        LanAddress.tryParse(' LAN:10.0.0.8:4000 '),
        const LanAddress(host: '10.0.0.8', port: 4000),
      );
    });

    test('tryParse loại địa chỉ sai định dạng hoặc port ngoài 1..65535', () {
      expect(LanAddress.tryParse(''), isNull);
      expect(LanAddress.tryParse('192.168.1.50:0'), isNull);
      expect(LanAddress.tryParse('192.168.1.50:65536'), isNull);
      expect(LanAddress.tryParse('192.168.1.50:abc'), isNull);
      expect(LanAddress.tryParse('192.168.1.50:'), isNull);
      expect(LanAddress.tryParse('AA:BB:CC:DD:EE:FF'), isNull);
      expect(LanAddress.tryParse('999.1.1.1:9100'), isNull);
    });

    test('normalized giữ IP trần với 9100 và ip:port với cổng khác', () {
      expect(
        LanAddress.tryParse('192.168.1.50:9100')!.normalized,
        '192.168.1.50',
      );
      expect(
        LanAddress.tryParse('192.168.1.50:9101')!.normalized,
        '192.168.1.50:9101',
      );
      expect(LanAddress.format('192.168.1.50', port: 9100), '192.168.1.50');
      expect(
        LanAddress.format('192.168.1.50', port: 9105),
        '192.168.1.50:9105',
      );
    });
  });
}
