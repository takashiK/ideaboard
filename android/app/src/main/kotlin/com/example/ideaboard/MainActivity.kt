package com.example.ideaboard

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        SecretsChannel.register(flutterEngine.dartExecutor.binaryMessenger)
        WordChecker.register(this, flutterEngine.dartExecutor.binaryMessenger)
        BackgroundSync.attach(this, flutterEngine)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        BackgroundSync.detach(flutterEngine)
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
