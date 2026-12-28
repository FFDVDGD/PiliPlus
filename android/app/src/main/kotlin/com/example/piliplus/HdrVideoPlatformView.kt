package com.example.piliplus

import android.content.Context
import android.graphics.Bitmap
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.util.Log
import android.view.PixelCopy
import android.view.Surface
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.common.StandardMethodCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import java.io.ByteArrayOutputStream
import java.lang.reflect.Method
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

class HdrVideoPlatformView(
    context: Context,
    private val viewId: Int,
    private val handle: Long,
) : PlatformView, SurfaceHolder.Callback {

    private val surfaceView = SurfaceView(context).apply {
        setZOrderOnTop(false)
        setZOrderMediaOverlay(false)
        holder.addCallback(this@HdrVideoPlatformView)
    }

    @Volatile
    private var currentWid: Long = 0L

    @Volatile
    private var disposed: Boolean = false

    init {
        activeViews[viewId] = this
        Log.i(TAG, "Created HdrVideoPlatformView viewId=$viewId handle=$handle")
    }

    override fun getView(): View = surfaceView

    override fun dispose() {
        if (disposed) return
        disposed = true
        activeViews.remove(viewId)
        surfaceView.holder.removeCallback(this)
        val wid = currentWid
        currentWid = 0L
        if (wid != 0L) {
            scheduleDeleteGlobalRef(wid)
        }
        Log.i(TAG, "Disposed HdrVideoPlatformView viewId=$viewId handle=$handle")
    }

    override fun surfaceCreated(holder: SurfaceHolder) {
        if (disposed) return
        val surface: Surface = holder.surface
        if (!surface.isValid) return

        val oldWid = currentWid
        if (oldWid != 0L) {
            currentWid = 0L
            scheduleDeleteGlobalRef(oldWid)
        }

        val wid = createGlobalRef(surface)
        if (wid == 0L) {
            Log.e(TAG, "Failed to allocate JNI GlobalRef for Surface viewId=$viewId")
            return
        }
        currentWid = wid
        val frame = holder.surfaceFrame
        val width = if (frame.width() > 0) frame.width() else surfaceView.width
        val height = if (frame.height() > 0) frame.height() else surfaceView.height
        Log.i(TAG, "surfaceCreated viewId=$viewId handle=$handle wid=$wid size=${width}x$height")
        mainChannel?.invokeMethod(
            "onSurfaceCreated",
            mapOf(
                "viewId" to viewId,
                "handle" to handle,
                "wid" to wid,
                "width" to width,
                "height" to height,
            ),
        )
    }

    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
        if (disposed || currentWid == 0L) return
        mainChannel?.invokeMethod(
            "onSurfaceChanged",
            mapOf(
                "viewId" to viewId,
                "handle" to handle,
                "width" to width,
                "height" to height,
            ),
        )
    }

    override fun surfaceDestroyed(holder: SurfaceHolder) {
        val wid = currentWid
        currentWid = 0L
        Log.i(TAG, "surfaceDestroyed viewId=$viewId handle=$handle wid=$wid")
        if (wid != 0L) {
            val latch = CountDownLatch(1)
            pendingDetachLatches[viewId] = latch
            val channel = mainChannel
            if (channel != null) {
                channel.invokeMethod(
                    "onSurfaceDestroyed",
                    mapOf(
                        "viewId" to viewId,
                        "handle" to handle,
                    ),
                )
                try {
                    val detached = latch.await(400, TimeUnit.MILLISECONDS)
                    if (!detached) {
                        Log.w(TAG, "Timed out waiting for mpv surface detach viewId=$viewId")
                    }
                } catch (_: InterruptedException) {
                    Thread.currentThread().interrupt()
                }
            }
            pendingDetachLatches.remove(viewId)
            scheduleDeleteGlobalRef(wid)
        }
    }

    fun takeScreenshot(width: Int, height: Int, result: MethodChannel.Result) {
        if (disposed || Build.VERSION.SDK_INT < Build.VERSION_CODES.N || !surfaceView.holder.surface.isValid) {
            result.success(null)
            return
        }
        val targetW = if (width > 0) width else surfaceView.width
        val targetH = if (height > 0) height else surfaceView.height
        if (targetW <= 0 || targetH <= 0) {
            result.success(null)
            return
        }

        val bitmap = try {
            Bitmap.createBitmap(targetW, targetH, Bitmap.Config.ARGB_8888)
        } catch (t: Throwable) {
            Log.e(TAG, "Failed to allocate screenshot bitmap", t)
            result.success(null)
            return
        }

        try {
            PixelCopy.request(
                surfaceView,
                bitmap,
                { copyResult ->
                    if (copyResult == PixelCopy.SUCCESS) {
                        val out = ByteArrayOutputStream()
                        bitmap.compress(Bitmap.CompressFormat.PNG, 100, out)
                        bitmap.recycle()
                        val bytes = out.toByteArray()
                        mainHandler.post { result.success(bytes) }
                    } else {
                        bitmap.recycle()
                        Log.w(TAG, "PixelCopy failed with code=$copyResult")
                        mainHandler.post { result.success(null) }
                    }
                },
                pixelCopyHandler,
            )
        } catch (t: Throwable) {
            bitmap.recycle()
            Log.e(TAG, "PixelCopy threw exception", t)
            result.success(null)
        }
    }

    private class Factory : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
        override fun create(context: Context, viewId: Int, args: Any?): PlatformView {
            val map = args as? Map<*, *>
            val handle = (map?.get("handle") as? Number)?.toLong() ?: 0L
            return HdrVideoPlatformView(context, viewId, handle)
        }
    }

    companion object {
        private const val TAG = "PiliHdrSurface"
        const val VIEW_TYPE = "com.example.piliplus/hdr_video_surface"
        private const val CHANNEL_NAME = "com.example.piliplus/hdr_video"
        private const val SYNC_CHANNEL_NAME = "com.example.piliplus/hdr_video_sync"

        private val mainHandler = Handler(Looper.getMainLooper())
        private val pixelCopyThread by lazy {
            HandlerThread("PiliHdrPixelCopy").apply { start() }
        }
        private val pixelCopyHandler by lazy {
            Handler(pixelCopyThread.looper)
        }

        private val activeViews = ConcurrentHashMap<Int, HdrVideoPlatformView>()
        private val pendingDetachLatches = ConcurrentHashMap<Int, CountDownLatch>()

        @Volatile
        private var mainChannel: MethodChannel? = null

        private val newGlobalObjectRefMethod: Method? by lazy {
            try {
                Class.forName("com.alexmercerind.mediakitandroidhelper.MediaKitAndroidHelper")
                    .getDeclaredMethod("newGlobalObjectRef", Object::class.java)
                    .apply { isAccessible = true }
            } catch (t: Throwable) {
                Log.e(TAG, "Failed to resolve MediaKitAndroidHelper.newGlobalObjectRef", t)
                null
            }
        }

        private val deleteGlobalObjectRefMethod: Method? by lazy {
            try {
                Class.forName("com.alexmercerind.mediakitandroidhelper.MediaKitAndroidHelper")
                    .getDeclaredMethod("deleteGlobalObjectRef", Long::class.javaPrimitiveType)
                    .apply { isAccessible = true }
            } catch (t: Throwable) {
                Log.e(TAG, "Failed to resolve MediaKitAndroidHelper.deleteGlobalObjectRef", t)
                null
            }
        }

        private fun createGlobalRef(surface: Surface): Long {
            return try {
                (newGlobalObjectRefMethod?.invoke(null, surface) as? Long) ?: 0L
            } catch (t: Throwable) {
                Log.e(TAG, "newGlobalObjectRef failed", t)
                0L
            }
        }

        private fun scheduleDeleteGlobalRef(wid: Long) {
            if (wid == 0L) return
            mainHandler.postDelayed({
                try {
                    deleteGlobalObjectRefMethod?.invoke(null, wid)
                } catch (t: Throwable) {
                    Log.e(TAG, "deleteGlobalObjectRef failed for wid=$wid", t)
                }
            }, 5000L)
        }

        fun register(flutterEngine: FlutterEngine) {
            flutterEngine.platformViewsController.registry.registerViewFactory(
                VIEW_TYPE,
                Factory(),
            )

            val messenger = flutterEngine.dartExecutor.binaryMessenger
            val channel = MethodChannel(messenger, CHANNEL_NAME)
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "takeScreenshot" -> {
                        val viewId = (call.argument<Number>("viewId"))?.toInt()
                        val width = (call.argument<Number>("width"))?.toInt() ?: 0
                        val height = (call.argument<Number>("height"))?.toInt() ?: 0
                        val view = if (viewId != null) activeViews[viewId] else null
                        if (view == null) {
                            result.success(null)
                        } else {
                            view.takeScreenshot(width, height, result)
                        }
                    }

                    else -> result.notImplemented()
                }
            }
            mainChannel = channel

            val bgQueue = messenger.makeBackgroundTaskQueue()
            val syncChannel = MethodChannel(
                messenger,
                SYNC_CHANNEL_NAME,
                StandardMethodCodec.INSTANCE,
                bgQueue,
            )
            syncChannel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "confirmDetached" -> {
                        val viewId = (call.argument<Number>("viewId"))?.toInt()
                        if (viewId != null) {
                            pendingDetachLatches[viewId]?.countDown()
                        }
                        result.success(null)
                    }

                    else -> result.notImplemented()
                }
            }
        }
    }
}
