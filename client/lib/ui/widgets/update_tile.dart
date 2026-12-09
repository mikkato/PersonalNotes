import 'package:flutter/material.dart';

import '../../update/update_controller.dart';
import '../../update/update_service.dart';

/// v1.7.5 «Обновление»: проверка → скачивание с прогрессом → системный
/// диалог установки → перезапуск.
/// v1.9.21: процесс ведёт UpdateController — скачка живёт вне экрана:
/// уход/прокрутка настроек не сбрасывают её, возврат показывает текущий
/// прогресс, повторный тап не начинает заново.
class UpdateTile extends StatefulWidget {
  const UpdateTile({super.key, this.service});

  final UpdateService? service;

  @override
  State<UpdateTile> createState() => _UpdateTileState();
}

class _UpdateTileState extends State<UpdateTile> {
  late final UpdateController _c = widget.service == null
      ? UpdateController.instance
      : UpdateController(service: widget.service);

  @override
  void initState() {
    super.initState();
    _c.addListener(_onTick);
  }

  @override
  void dispose() {
    _c.removeListener(_onTick);
    super.dispose();
  }

  void _onTick() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final c = _c;
    return ListTile(
      key: const Key('update-tile'),
      leading: const Icon(Icons.system_update_alt),
      title: const Text('Обновление'),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(c.status,
              key: const Key('update-status'),
              style: const TextStyle(fontSize: 12)),
          if (c.progress != null && c.progress! >= 0)
            LinearProgressIndicator(value: c.progress, minHeight: 3),
        ],
      ),
      trailing: c.busy
          ? const SizedBox(
              width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
          : TextButton(
              key: const Key('update-run'),
              onPressed: c.run,
              child: const Text('Проверить')),
      onTap: c.busy ? null : c.run,
    );
  }
}
