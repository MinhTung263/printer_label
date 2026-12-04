import 'package:flutter_test/flutter_test.dart';
import 'package:printer_label/desktop.dart';

void main() {
  test('hạn chờ nới theo dung lượng, trần 10 phút', () {
    expect(PrintTimeouts.printFor(0), const Duration(seconds: 60));
    expect(PrintTimeouts.printFor(8 * 1024 * 30), const Duration(seconds: 90));
    expect(PrintTimeouts.printFor(100 * 1024 * 1024), PrintTimeouts.max);
    expect(PrintTimeouts.printFor(8 * 1024, quantity: 10),
        const Duration(seconds: 70));
  });
}
