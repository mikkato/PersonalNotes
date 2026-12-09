import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:personalnotes/ui/snack.dart';

void main() {
  testWidgets('showPnSnack: любой баннер усекается до 5 с и floating',
      (tester) async {
    final key = GlobalKey<ScaffoldMessengerState>();
    await tester.pumpWidget(MaterialApp(
      scaffoldMessengerKey: key,
      home: const Scaffold(body: SizedBox.shrink()),
    ));
    key.currentState!.showPnSnack(const SnackBar(
      duration: Duration(minutes: 5),
      behavior: SnackBarBehavior.fixed,
      content: Text('висеть вечно'),
    ));
    await tester.pump();
    final bar = tester.widget<SnackBar>(find.byType(SnackBar));
    expect(bar.duration, const Duration(seconds: 5));
    expect(bar.behavior, SnackBarBehavior.floating);
  });

  testWidgets('showPnSnack: короткий баннер сохраняет свой срок',
      (tester) async {
    final key = GlobalKey<ScaffoldMessengerState>();
    await tester.pumpWidget(MaterialApp(
      scaffoldMessengerKey: key,
      home: const Scaffold(body: SizedBox.shrink()),
    ));
    key.currentState!.showPnSnack(const SnackBar(
      duration: Duration(seconds: 2),
      content: Text('короткий'),
    ));
    await tester.pump();
    final bar = tester.widget<SnackBar>(find.byType(SnackBar));
    expect(bar.duration, const Duration(seconds: 2));
  });
}
