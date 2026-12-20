package com.taskflow.app

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.os.Bundle
import android.view.View
import android.widget.RemoteViews
import es.antonborri.home_widget.HomeWidgetPlugin
import es.antonborri.home_widget.HomeWidgetProvider

/// Виджет рабочего стола: текущая фокус-задача. Тап открывает приложение.
/// Данные приходят из Dart через HomeWidget.saveWidgetData(...).
class TaskflowWidgetProvider : HomeWidgetProvider() {

    override fun onUpdate(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetIds: IntArray,
        widgetData: SharedPreferences,
    ) {
        for (id in appWidgetIds) {
            render(context, appWidgetManager, id, widgetData)
        }
    }

    override fun onAppWidgetOptionsChanged(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetId: Int,
        newOptions: Bundle,
    ) {
        super.onAppWidgetOptionsChanged(context, appWidgetManager, appWidgetId, newOptions)
        render(
            context,
            appWidgetManager,
            appWidgetId,
            HomeWidgetPlugin.getData(context),
            newOptions,
        )
    }

    private fun render(
        context: Context,
        manager: AppWidgetManager,
        id: Int,
        data: SharedPreferences,
        suppliedOptions: Bundle? = null,
    ) {
        val options = suppliedOptions ?: manager.getAppWidgetOptions(id)
        val height = options.getInt(AppWidgetManager.OPTION_APPWIDGET_MIN_HEIGHT, 80)
        val compact = height < 140
        val views = RemoteViews(
            context.packageName,
            if (compact) R.layout.widget_focus_compact else R.layout.widget_focus,
        )

        val hasTask = data.getBoolean("focus_has_task", false)
        val title = data.getString("focus_title", null).orEmpty().ifBlank {
            "Нет фокус-задачи"
        }
        val project = data.getString("focus_project", null).orEmpty()
        val time = if (hasTask) {
            data.getString("focus_time", null).orEmpty()
        } else {
            "Откройте TaskFlow, чтобы добавить задачу"
        }
        val opacity = data.getInt("widget_background_opacity", 85).coerceIn(40, 100)

        views.setTextViewText(R.id.focus_title, title)
        views.setInt(R.id.widget_background, "setImageAlpha", opacity * 255 / 100)
        views.setOnClickPendingIntent(R.id.widget_root, openAppIntent(context, id))
        views.setOnClickPendingIntent(
            R.id.widget_create_task,
            openAppIntent(context, id, "create"),
        )
        views.setOnClickPendingIntent(
            R.id.widget_complete_focus,
            openAppIntent(context, id, "complete"),
        )
        views.setOnClickPendingIntent(
            R.id.widget_open_settings,
            openAppIntent(context, id, "settings"),
        )

        if (compact) {
            views.setInt(R.id.focus_title, "setMaxLines", if (height < 100) 1 else 2)
            val meta = listOf(project, time).filter { it.isNotBlank() }.joinToString(" · ")
            views.setTextViewText(R.id.focus_compact_meta, meta)
            views.setViewVisibility(
                R.id.focus_compact_meta,
                if (meta.isNotBlank() && height >= 70) View.VISIBLE else View.GONE,
            )
        } else {
            views.setInt(
                R.id.focus_title,
                "setMaxLines",
                when {
                    height < 190 -> 2
                    height < 260 -> 3
                    else -> 4
                },
            )
            views.setTextViewText(R.id.focus_project, project)
            views.setViewVisibility(
                R.id.focus_project,
                if (project.isNotBlank() && height >= 210) View.VISIBLE else View.GONE,
            )
            views.setTextViewText(R.id.focus_time, time)
            views.setViewVisibility(
                R.id.focus_time,
                if (time.isNotBlank()) View.VISIBLE else View.GONE,
            )
            views.setTextViewText(
                R.id.focus_priority,
                data.getString("focus_priority", null).orEmpty(),
            )
            views.setTextViewText(
                R.id.focus_effort,
                data.getString("focus_effort", null).orEmpty(),
            )
            val showMetrics = hasTask &&
                !data.getBoolean("focus_is_event", false) &&
                height >= 170
            views.setViewVisibility(
                R.id.focus_metrics,
                if (showMetrics) View.VISIBLE else View.GONE,
            )
        }
        manager.updateAppWidget(id, views)
    }

    private fun openAppIntent(
        context: Context,
        widgetId: Int,
        action: String? = null,
    ): PendingIntent {
        val actionCode = when (action) {
            "create" -> 1
            "complete" -> 2
            "settings" -> 3
            else -> 0
        }
        val intent = Intent(context, MainActivity::class.java)
        if (action != null) {
            // action участвует в сравнении Intent, extras — нет. Вместе с
            // отдельным requestCode это исключает переиспользование чужого
            // PendingIntent у кнопок одного и того же виджета.
            intent.action = "com.taskflow.app.widget.$action"
            intent.putExtra(MainActivity.WIDGET_ACTION_EXTRA, action)
        }
        return PendingIntent.getActivity(
            context,
            widgetId * 10 + actionCode,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }
}
