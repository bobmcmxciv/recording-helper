package com.bob.recordinghelper.llm

import java.util.ArrayDeque
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference

/** One process-wide HTTP limit. Lowering it drains existing work before admitting more. */
internal class OnlineRequestGate(initialLimit: Int = 256) {
    private val lock = Object()
    private var limit = initialLimit.coerceIn(1, 256)
    private var active = 0
    private val waiting = ArrayDeque<Any>()

    fun configure(value: Int) = synchronized(lock) {
        limit = value.coerceIn(1, 256)
        lock.notifyAll()
    }
    fun limit(): Int = synchronized(lock) { limit }
    fun wakeWaiters() = synchronized(lock) { lock.notifyAll() }
    internal fun counts(): Pair<Int, Int> = synchronized(lock) { active to waiting.size }

    fun <T> withPermit(requestLimit: Int, cancelled: () -> Boolean = { false }, block: () -> T): T {
        val ticket = Any()
        synchronized(lock) {
            waiting.addLast(ticket)
            try {
                while (true) {
                    if (cancelled() || Thread.currentThread().isInterrupted) throw InterruptedException("已取消")
                    if (waiting.peekFirst() === ticket && active < minOf(limit, requestLimit.coerceIn(1, 256))) break
                    lock.wait()
                }
                waiting.removeFirst()
                active++
                lock.notifyAll()
            } catch (e: Throwable) {
                waiting.remove(ticket)
                lock.notifyAll()
                throw e
            }
        }
        try {
            if (cancelled() || Thread.currentThread().isInterrupted) throw InterruptedException("已取消")
            return block()
        } finally {
            synchronized(lock) {
                check(active > 0)
                active--
                lock.notifyAll()
            }
        }
    }
}

/** Coordinators never use this pool: only leaf chunk work does, avoiding nested-pool deadlock. */
internal object OnlineExecution {
    val gate = OnlineRequestGate()
    private val threadNumber = AtomicInteger()
    private val workers = (Executors.newFixedThreadPool(256) { work ->
        Thread(work, "rh-online-chunk-${threadNumber.incrementAndGet()}").apply { isDaemon = true }
    } as ThreadPoolExecutor).apply {
        setKeepAliveTime(30, TimeUnit.SECONDS)
        allowCoreThreadTimeOut(true)
    }

    fun <T, R> mapOrdered(items: List<T>, concurrency: Int, cancel: () -> Unit, operation: (Int, T) -> R): List<R> {
        if (items.isEmpty()) return emptyList()
        val width = minOf(items.size, concurrency.coerceIn(1, 256))
        if (width == 1) return items.mapIndexed(operation)
        val next = AtomicInteger()
        val failure = AtomicReference<Throwable?>()
        val stopped = AtomicBoolean(false)
        val done = CountDownLatch(width)
        val results = arrayOfNulls<Any?>(items.size)
        var cancelQueued: () -> Unit = {}
        class Worker : Runnable {
            private val claimed = AtomicBoolean(false)
            override fun run() {
                if (!claimed.compareAndSet(false, true)) return
                try {
                    while (!stopped.get()) {
                        val index = next.getAndIncrement()
                        if (index >= items.size) break
                        results[index] = operation(index, items[index])
                    }
                } catch (e: Throwable) {
                    if (failure.compareAndSet(null, e)) {
                        stopped.set(true)
                        cancelQueued()
                        cancel()
                    }
                } finally { done.countDown() }
            }
            fun cancelIfQueued() {
                if (claimed.compareAndSet(false, true)) {
                    workers.remove(this)
                    done.countDown()
                }
            }
        }
        val tasks = List(width) { Worker() }
        cancelQueued = { tasks.forEach { it.cancelIfQueued() } }
        var interrupted = false
        try {
            tasks.forEach { workers.execute(it) }
            done.await()
        } catch (e: Throwable) {
            failure.compareAndSet(null, e)
            stopped.set(true)
            cancel()
            tasks.forEach { it.cancelIfQueued() }
            if (e is InterruptedException) interrupted = true
        } finally {
            while (done.count > 0) {
                try { done.await() } catch (_: InterruptedException) {
                    interrupted = true
                    stopped.set(true)
                    cancel()
                    tasks.forEach { it.cancelIfQueued() }
                }
            }
            if (interrupted) Thread.currentThread().interrupt()
        }
        failure.get()?.let { throw it }
        @Suppress("UNCHECKED_CAST")
        return results.map { it as R }
    }
}
