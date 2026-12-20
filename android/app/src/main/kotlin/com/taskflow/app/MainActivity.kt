package com.taskflow.app

import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    companion object {
        const val WIDGET_ACTION_EXTRA = "taskflow_widget_action"
    }

    private val channelName = "taskflow/storage"
    private val reqCodeStorage = 4201
    private var pendingResult: MethodChannel.Result? = null
    private var widgetActionsChannel: MethodChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "isStorageAccessGranted" -> result.success(isStorageGranted())
                    "requestStorageAccess" -> requestStorageAccess(result)
                    else -> result.notImplemented()
                }
            }
        // FR-8: надёжность уведомлений — обход оптимизации батареи.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "taskflow/battery")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "isIgnoringBatteryOptimizations" ->
                        result.success(isIgnoringBatteryOptimizations())
                    "requestIgnoreBatteryOptimizations" -> {
                        requestIgnoreBatteryOptimizations()
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        // Кнопки виджета открывают приложение и передают одноразовое действие.
        // Само изменение задач выполняет Dart-репозиторий, а не отдельное
        // нативное подключение к синхронизируемой БД.
        widgetActionsChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "taskflow/widget_actions",
        ).also { channel ->
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "consumePendingWidgetAction" -> {
                        val action = intent.getStringExtra(WIDGET_ACTION_EXTRA)
                        intent.removeExtra(WIDGET_ACTION_EXTRA)
                        result.success(action)
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        if (intent.getStringExtra(WIDGET_ACTION_EXTRA) != null) {
            widgetActionsChannel?.invokeMethod("widgetAction", null)
        }
    }

    private fun isIgnoringBatteryOptimizations(): Boolean {
        val pm = getSystemService(POWER_SERVICE) as android.os.PowerManager
        return pm.isIgnoringBatteryOptimizations(packageName)
    }

    /// Открывает системный диалог «Не оптимизировать работу приложения».
    /// Без этого Doze может откладывать точные alarm'ы.
    private fun requestIgnoreBatteryOptimizations() {
        try {
            startActivity(
                Intent(
                    Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                    Uri.parse("package:$packageName")
                )
            )
        } catch (e: Exception) {
            // Fallback: общий экран оптимизации батареи.
            try {
                startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
            } catch (_: Exception) {}
        }
    }

    /// FR-10: запись в произвольную папку общего хранилища.
    /// API 30+: «Доступ ко всем файлам» (MANAGE_EXTERNAL_STORAGE);
    /// API 26–29: runtime-разрешение WRITE_EXTERNAL_STORAGE.
    private fun isStorageGranted(): Boolean =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            Environment.isExternalStorageManager()
        } else {
            checkSelfPermission(android.Manifest.permission.WRITE_EXTERNAL_STORAGE) ==
                PackageManager.PERMISSION_GRANTED
        }

    private fun requestStorageAccess(result: MethodChannel.Result) {
        if (isStorageGranted()) {
            result.success(true)
            return
        }
        pendingResult = result
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            // Системный экран «Доступ ко всем файлам» именно для TaskFlow.
            // Результат отдадим в onResume при возврате пользователя.
            try {
                startActivity(
                    Intent(
                        Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                        Uri.parse("package:$packageName")
                    )
                )
            } catch (e: Exception) {
                // На части прошивок app-specific экрана нет — общий список.
                try {
                    startActivity(Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION))
                } catch (e2: Exception) {
                    pendingResult = null
                    result.success(false)
                }
            }
        } else {
            requestPermissions(
                arrayOf(android.Manifest.permission.WRITE_EXTERNAL_STORAGE),
                reqCodeStorage
            )
        }
    }

    override fun onResume() {
        super.onResume()
        // Возврат из системных настроек — отвечаем на ожидающий запрос.
        pendingResult?.let {
            it.success(isStorageGranted())
            pendingResult = null
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == reqCodeStorage) {
            pendingResult?.success(isStorageGranted())
            pendingResult = null
        }
    }
}
