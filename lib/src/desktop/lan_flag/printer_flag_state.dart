import 'dart:async';

/// Trạng thái cướp cờ cục bộ của 1 máy in LAN.
class PrinterFlagState {
  bool holding = false;
  DateTime? holdUntil;
  int? wantTs;
  bool contested = false;
  int? hintedLeftMs;
  Completer<void>? releaseWaiter;

  void notifyReleased() {
    final Completer<void>? waiter = releaseWaiter;
    if (waiter != null && !waiter.isCompleted) {
      waiter.complete();
    }
  }
}
