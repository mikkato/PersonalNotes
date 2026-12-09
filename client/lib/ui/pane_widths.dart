import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// v1.9.24: пользовательские ширины панелей оболочки (планшетный режим).
/// Значения в логических px; null — ширина по умолчанию.
class PaneWidths {
  const PaneWidths({this.rail, this.mid});
  final double? rail; // левый столбец-меню
  final double? mid; // средний столбец (список/настройки)

  static const kRailDefault = 260.0;
  static const kMidDefault = 300.0;
  static const kRailRange = RangeValues(140, 360);
  static const kMidRange = RangeValues(220, 560);

  static const _kRail = 'layout.railW';
  static const _kMid = 'layout.midW';

  static Future<PaneWidths> load() async {
    final sp = await SharedPreferences.getInstance();
    return PaneWidths(
        rail: (sp.getDouble(_kRail) ?? 0) > 0 ? sp.getDouble(_kRail) : null,
        mid: (sp.getDouble(_kMid) ?? 0) > 0 ? sp.getDouble(_kMid) : null);
  }

  static Future<void> saveRail(double w) async {
    final sp = await SharedPreferences.getInstance();
    await sp.setDouble(_kRail, w);
  }

  static Future<void> saveMid(double w) async {
    final sp = await SharedPreferences.getInstance();
    await sp.setDouble(_kMid, w);
  }
}

/// v1.9.24: вертикальный разделитель-ручка — тянется мышью/пальцем,
/// меняя ширину соседней панели. Широкая невидимая зона захвата (12 px),
/// видимая линия 1 px; при перетаскивании подсвечивается.
class DragDividerV extends StatefulWidget {
  const DragDividerV({
    super.key,
    required this.onDrag,
    required this.onEnd,
  });

  final ValueChanged<double> onDrag; // дельта dx за кадр
  final VoidCallback onEnd;

  @override
  State<DragDividerV> createState() => _DragDividerVState();
}

class _DragDividerVState extends State<DragDividerV> {
  bool _active = false;

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme;
    return GestureDetector(
      key: const Key('drag-divider'),
      behavior: HitTestBehavior.translucent,
      onHorizontalDragStart: (d) => setState(() => _active = true),
      onHorizontalDragUpdate: (d) => widget.onDrag(d.delta.dx),
      onHorizontalDragEnd: (_) {
        setState(() => _active = false);
        widget.onEnd();
      },
      onHorizontalDragCancel: () => setState(() => _active = false),
      child: MouseRegion(
        cursor: SystemMouseCursors.resizeColumn,
        child: SizedBox(
          width: 12,
          child: Center(
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 120),
              width: _active ? 3 : 1,
              color: _active
                  ? color.primary
                  : color.outlineVariant.withValues(alpha: 0.7),
            ),
          ),
        ),
      ),
    );
  }
}
