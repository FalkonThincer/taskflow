package com.taskflow.app

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.widget.RemoteViews
import es.antonborri.home_widget.HomeWidgetProvider

/// Виджет рабочего стола: текущая фокус-задача. Тап открывает приложение.
/// Данные приходят из Dart через HomeWidget.saveWidgetData('focus_title', ...).
class TaskflowWidgetProvider : HomeWidgetProvider() {

    override fun onUpdate(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetIds: IntArray,
        widgetData: SharedPreferences,
    ) {
        val title = widgetData.getString("focus_title", null) ?: "Нет фокус-задачи"
        for (id in appWidgetIds) {
            val views = RemoteViews(context.packageName, R.layout.widget_focus)
            views.setTextViewText(R.id.focus_title, title)
            val intent = Intent(context, MainActivity::class.java)
            val pending = PendingIntent.getActivity(
                context, 0, intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            views.setOnClickPendingIntent(R.id.widget_root, pending)
            appWidgetManager.updateAppWidget(id, views)
        }
    }
}
