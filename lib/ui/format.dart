import 'package:intl/intl.dart';

/// Единый формат даты-времени без секунд и миллисекунд: 11.11.2026 14:00.
final _fmt = DateFormat('dd.MM.yyyy HH:mm');

String fmtDt(DateTime? dt) => dt == null ? '' : _fmt.format(dt);

final _fmtDate = DateFormat('dd.MM.yyyy');

String fmtDate(DateTime? dt) => dt == null ? '' : _fmtDate.format(dt);
