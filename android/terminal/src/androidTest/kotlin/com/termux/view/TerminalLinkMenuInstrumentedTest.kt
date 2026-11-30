package com.termux.view

import android.content.ComponentName
import android.content.Intent
import android.os.SystemClock
import android.view.InputDevice
import android.view.MotionEvent
import android.view.ViewConfiguration
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.bambouville.tessera.terminal.R
import com.bambouville.tessera.terminal.TerminalTestActivity
import com.bambouville.tessera.terminal.TermuxTerminalSurface
import com.termux.terminal.TerminalSession
import com.termux.terminal.TerminalSessionClient
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith

/** Real host-free long press, selection action mode and app clients. */
@RunWith(AndroidJUnit4::class)
class TerminalLinkMenuInstrumentedTest {
    private val instrumentation = InstrumentationRegistry.getInstrumentation()

    @Test fun longPressUsesCapturedTargetAndKeepsSelectionActions() {
        val (activity, surface) = launchTerminal()
        val opened = mutableListOf<String>()
        val copied = mutableListOf<String>()
        val input = mutableListOf<ByteArray>()
        try {
            instrumentation.runOnMainSync {
                surface.onOpenLink = { opened += it }
                surface.onInput = { input += it }
            }
            instrumentation.runOnMainSync {
                assertTrue(surface.view.isLaidOut && surface.view.mEmulator != null)
                // Observe the actual session clipboard client, preserving all
                // other callbacks. No host or remote session is constructed.
                val session = surface.view.mTermSession
                val field = TerminalSession::class.java.getDeclaredField("mClient").apply { isAccessible = true }
                val original = field.get(session) as TerminalSessionClient
                session.updateTerminalSessionClient(object : TerminalSessionClient by original {
                    override fun onCopyTextToClipboard(session: TerminalSession, text: String) { copied += text }
                })
            }
            var pressDown = 0L
            fun press(text: String) {
                instrumentation.runOnMainSync {
                    surface.view.stopTextSelectionMode()
                    surface.feed(("\u001b[2J\u001b[H" + text).toByteArray())
                    val renderer = surface.view.mRenderer
                    val x = renderer.mFontWidth * 5.5f
                    val y = renderer.mFontLineSpacingAndAscent + renderer.mFontLineSpacing * 0.5f
                    pressDown = SystemClock.uptimeMillis()
                    val event = MotionEvent.obtain(pressDown, pressDown, MotionEvent.ACTION_DOWN, x, y, 0)
                    event.source = InputDevice.SOURCE_TOUCHSCREEN
                    surface.view.dispatchTouchEvent(event)
                    event.recycle()
                }
                SystemClock.sleep(ViewConfiguration.getLongPressTimeout().toLong() + 350)
                instrumentation.runOnMainSync {
                    val renderer = surface.view.mRenderer
                    val now = SystemClock.uptimeMillis()
                    val up = MotionEvent.obtain(pressDown, now,
                        MotionEvent.ACTION_UP, renderer.mFontWidth * 5.5f,
                        renderer.mFontLineSpacingAndAscent + renderer.mFontLineSpacing * 0.5f, 0)
                    up.source = InputDevice.SOURCE_TOUCHSCREEN
                    surface.view.dispatchTouchEvent(up)
                    up.recycle()
                    assertTrue(surface.view.isSelectingText)
                    assertNotNull(surface.view.getTextSelectionCursorController().actionMode)
                }
                instrumentation.waitForIdleSync()
            }
            fun finishSelection() {
                SystemClock.sleep(350)
                instrumentation.runOnMainSync { surface.view.stopTextSelectionMode() }
            }
            press("ordinary text")
            var baseline = emptyList<Pair<Int, String>>()
            instrumentation.runOnMainSync {
                val menu = surface.view.getTextSelectionCursorController().actionMode.menu
                baseline = (0 until menu.size()).map { menu.getItem(it).itemId to menu.getItem(it).title.toString() }
                assertEquals(listOf(1, 2, 3), baseline.map { it.first })
                assertNull(menu.findItem(6)); assertNull(menu.findItem(7)); assertNull(menu.findItem(8))
            }
            finishSelection()
            for (action in listOf(6, 7)) {
                press("HTTPS://Example.COM/a")
                instrumentation.runOnMainSync {
                    val mode = surface.view.getTextSelectionCursorController().actionMode
                    val menu = mode.menu
                    assertEquals(listOf(6, 7, 8, 1, 2, 3), (0 until menu.size()).map { menu.getItem(it).itemId })
                    assertEquals(activity.getString(R.string.open_terminal_link, "example.com"), menu.getItem(0).title.toString())
                    assertEquals(activity.getString(R.string.open_terminal_link_browser), menu.getItem(2).title.toString())
                    assertEquals(activity.getString(R.string.copy_terminal_link), menu.getItem(1).title.toString())
                    assertEquals(baseline, (3 until menu.size()).map { menu.getItem(it).itemId to menu.getItem(it).title.toString() })
                    // Output changes after capture; the named target remains.
                    surface.feed("\u001b[2J\u001b[Hhttps://changed.example/".toByteArray())
                    assertTrue(menu.performIdentifierAction(action, 0))
                }
                finishSelection()
            }
            instrumentation.runOnMainSync {
                assertEquals(listOf("https://Example.COM/a"), opened)
                assertEquals(listOf("https://Example.COM/a"), copied)
                assertTrue("link actions must not send terminal input", input.isEmpty())
            }
            for (host in listOf("localhost", "app.localhost", "127.0.0.2", "0.0.0.0", "[::1]", "[::]", "[::ffff:127.0.0.1]")) {
                press("http://$host:3000/app")
                instrumentation.runOnMainSync {
                    val menu = surface.view.getTextSelectionCursorController().actionMode.menu
                    assertEquals(listOf(6, 7, 1, 2, 3), (0 until menu.size()).map { menu.getItem(it).itemId })
                    assertNull("loopback must hide browser: $host", menu.findItem(8))
                    assertEquals(baseline, (2 until menu.size()).map { menu.getItem(it).itemId to menu.getItem(it).title.toString() })
                }
                finishSelection()
            }
            for (text in listOf("ordinary text", "https://user@example.com/a", "https://example.com/a\u200Bb", "https://example.com/a\u200Cb")) {
                press(text)
                instrumentation.runOnMainSync {
                    // Unlike SwiftTerm's U+200B handling, Termux keeps both
                    // U+200B/U+200C in the row, so both must refuse the link.
                    assertEquals(text, surface.view.mEmulator.screen.getSelectedText(0, 0, surface.view.mEmulator.mColumns - 1, 0))
                    val menu = surface.view.getTextSelectionCursorController().actionMode.menu
                    assertNull(menu.findItem(6)); assertNull(menu.findItem(7)); assertNull(menu.findItem(8))
                    assertEquals(baseline, (0 until menu.size()).map { menu.getItem(it).itemId to menu.getItem(it).title.toString() })
                }
                finishSelection()
            }
        } finally {
            instrumentation.runOnMainSync {
                surface.close()
                activity.finish()
            }
        }
    }

    // Same bounded relaunch as TerminalPixelScrollInstrumentedTest: a fresh
    // emulator can recreate its first activity after CONFIG_ASSETS_PATHS.
    private fun launchTerminal(): Pair<TerminalTestActivity, TermuxTerminalSurface> {
        repeat(3) {
            val activity = instrumentation.startActivitySync(
                Intent.makeMainActivity(ComponentName(instrumentation.context, TerminalTestActivity::class.java))
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            ) as TerminalTestActivity
            lateinit var surface: TermuxTerminalSurface
            instrumentation.runOnMainSync {
                surface = TermuxTerminalSurface(activity, initialCursorBlink = false)
                activity.setContentView(surface.view)
            }
            val deadline = SystemClock.uptimeMillis() + 5000
            while (SystemClock.uptimeMillis() < deadline) {
                instrumentation.waitForIdleSync()
                var ready = false
                instrumentation.runOnMainSync {
                    ready = !activity.isDestroyed && surface.view.isLaidOut && surface.view.hasWindowFocus() && surface.view.mEmulator != null
                }
                if (ready) return activity to surface
                SystemClock.sleep(50)
            }
            instrumentation.runOnMainSync { surface.close(); activity.finish() }
        }
        throw AssertionError("terminal view never became drawable")
    }

}
