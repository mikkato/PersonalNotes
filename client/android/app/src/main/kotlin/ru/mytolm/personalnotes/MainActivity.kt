package ru.mytolm.personalnotes

import io.flutter.embedding.android.FlutterFragmentActivity

// WorkManager plugin (be.tramckrijte.workmanager) registers automatically via
// Flutter's GeneratedPluginRegistrant; the Dart callback dispatcher is wired
// in main.dart via Workmanager().initialize(...) (design §4e).
// local_auth's BiometricPrompt requires a FragmentActivity host (biometric
// unlock opt-in), hence FlutterFragmentActivity instead of FlutterActivity.
class MainActivity : FlutterFragmentActivity()
