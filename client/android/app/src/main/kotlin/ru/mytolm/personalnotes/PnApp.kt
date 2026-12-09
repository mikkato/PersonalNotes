package ru.mytolm.personalnotes

import io.flutter.app.FlutterApplication

/**
 * v1.9.14: точка установки полевого журнала ДО Flutter-инициализации —
 * native-краш на самом старте тоже должен оставить файл в Downloads.
 * База — FlutterApplication (обычный Flutter-хост), не plain Application.
 */
class PnApp : FlutterApplication() {
    override fun onCreate() {
        super.onCreate()
        PnLog.init(this)
    }
}
