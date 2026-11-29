package com.example.ideaboard

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.work.BackoffPolicy
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkInfo
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resume
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/**
 * Uploads boards with WorkManager so edits reach the cloud even when Android
 * kills the app process right after it goes to the background. The job
 * waits for a network connection and retries with backoff.
 *
 * While the app is running the job asks its engine to sync ("run");
 * otherwise it starts a headless engine running `backgroundSyncMain`.
 * All state below is only touched on the main thread.
 */
object BackgroundSync {
    private const val TAG = "IdeaBoardSync"
    private const val CHANNEL = "ideaboard/background"
    private const val WORK = "ideaboard-cloud-upload"
    // WorkManager stops a job after 10 minutes; leave room for cleanup.
    private const val TIMEOUT_MS = 9 * 60 * 1000L
    const val DONE = "done"
    const val RETRY = "retry"

    private val scheduler = Executors.newSingleThreadExecutor()
    private var foregroundEngine: FlutterEngine? = null
    private var foreground: MethodChannel? = null
    private var headless = false
    private var headlessResult: CompletableDeferred<String>? = null
    private val idleWaiters = mutableListOf<MethodChannel.Result>()

    fun attach(context: Context, engine: FlutterEngine) {
        // The app takes over: stop the headless sync now (like a process
        // kill, which the sync tolerates) instead of both engines writing the
        // same files. The job retries through the app.
        headlessResult?.complete(RETRY)
        val app = context.applicationContext
        val channel = MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL)
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "schedule" -> {
                    schedule(app)
                    result.success(null)
                }
                // The app waits for a running headless job before touching
                // the board files.
                "waitIdle" -> if (headless) idleWaiters.add(result) else result.success(null)
                else -> result.notImplemented()
            }
        }
        foregroundEngine = engine
        foreground = channel
    }

    fun detach(engine: FlutterEngine) {
        if (foregroundEngine !== engine) return
        foregroundEngine = null
        foreground = null
    }

    fun schedule(context: Context) {
        val app = context.applicationContext
        scheduler.execute {
            try {
                val manager = WorkManager.getInstance(app)
                // A job that has not started yet uploads the latest files
                // anyway; only queue a follow-up behind a running one.
                val waiting = manager.getWorkInfosForUniqueWork(WORK).get().any {
                    it.state == WorkInfo.State.ENQUEUED || it.state == WorkInfo.State.BLOCKED
                }
                if (waiting) return@execute
                val request = OneTimeWorkRequestBuilder<CloudSyncWorker>()
                    .setConstraints(
                        Constraints.Builder()
                            .setRequiredNetworkType(NetworkType.CONNECTED)
                            .build(),
                    )
                    .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 30, TimeUnit.SECONDS)
                    .build()
                manager.enqueueUniqueWork(WORK, ExistingWorkPolicy.APPEND_OR_REPLACE, request)
                    .result.get()
            } catch (e: Exception) {
                Log.w(TAG, "Could not schedule the cloud upload", e)
            }
        }
    }

    /** Runs one sync on the main thread and returns [DONE] or [RETRY]. */
    suspend fun run(context: Context): String {
        foreground?.let { channel ->
            return withTimeoutOrNull(TIMEOUT_MS) { invoke(channel) } ?: RETRY
        }
        if (headless) return RETRY
        headless = true
        val finished = CompletableDeferred<String>()
        headlessResult = finished
        var engine: FlutterEngine? = null
        try {
            return withTimeoutOrNull(TIMEOUT_MS) {
                val loader = FlutterInjector.instance().flutterLoader()
                loader.startInitialization(context)
                suspendCancellableCoroutine { cont ->
                    loader.ensureInitializationCompleteAsync(
                        context,
                        null,
                        Handler(Looper.getMainLooper()),
                    ) { if (cont.isActive) cont.resume(Unit) }
                }
                if (finished.isCompleted) return@withTimeoutOrNull finished.await()
                val started = FlutterEngine(context)
                engine = started
                val messenger = started.dartExecutor.binaryMessenger
                SecretsChannel.register(messenger)
                MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
                    when (call.method) {
                        "finished" -> {
                            finished.complete(call.arguments as? String ?: RETRY)
                            result.success(null)
                        }
                        "schedule", "waitIdle" -> result.success(null)
                        else -> result.notImplemented()
                    }
                }
                started.dartExecutor.executeDartEntrypoint(
                    DartExecutor.DartEntrypoint(loader.findAppBundlePath(), "backgroundSyncMain"),
                )
                finished.await()
            } ?: RETRY
        } catch (e: Exception) {
            if (e is kotlinx.coroutines.CancellationException) throw e
            Log.w(TAG, "Background sync failed", e)
            return RETRY
        } finally {
            engine?.destroy()
            headless = false
            headlessResult = null
            idleWaiters.forEach { it.success(null) }
            idleWaiters.clear()
        }
    }

    private suspend fun invoke(channel: MethodChannel): String =
        suspendCancellableCoroutine { cont ->
            channel.invokeMethod(
                "run",
                null,
                object : MethodChannel.Result {
                    override fun success(result: Any?) {
                        if (cont.isActive) cont.resume(result as? String ?: RETRY)
                    }

                    override fun error(code: String, message: String?, details: Any?) {
                        if (cont.isActive) cont.resume(RETRY)
                    }

                    override fun notImplemented() {
                        if (cont.isActive) cont.resume(RETRY)
                    }
                },
            )
        }
}

class CloudSyncWorker(context: Context, params: WorkerParameters) :
    CoroutineWorker(context, params) {
    override suspend fun doWork(): Result {
        val outcome = withContext(Dispatchers.Main) { BackgroundSync.run(applicationContext) }
        return when {
            outcome == BackgroundSync.DONE -> Result.success()
            // Give up eventually; the app uploads again on its next start.
            runAttemptCount >= MAX_ATTEMPTS -> Result.success()
            else -> Result.retry()
        }
    }

    private companion object {
        const val MAX_ATTEMPTS = 20
    }
}
