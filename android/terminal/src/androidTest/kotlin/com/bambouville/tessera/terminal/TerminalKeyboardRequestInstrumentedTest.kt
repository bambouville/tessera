package com.bambouville.tessera.terminal

import android.content.ComponentName
import android.content.Intent
import android.widget.FrameLayout
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class TerminalKeyboardRequestInstrumentedTest {
    @Test fun withdrawnDetachedRequestDoesNotShowOnAttach() = requestWhileDetached(withdraw = true)

    @Test fun retainedDetachedRequestShowsOnAttach() = requestWhileDetached(withdraw = false)

    private fun requestWhileDetached(withdraw: Boolean) {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val activity = instrumentation.startActivitySync(
            Intent.makeMainActivity(ComponentName(instrumentation.context, TerminalTestActivity::class.java))
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
        ) as TerminalTestActivity
        var surface: TermuxTerminalSurface? = null
        val drained = CountDownLatch(1)
        try {
            instrumentation.runOnMainSync {
                activity.setContentView(FrameLayout(activity))
                val terminal = TermuxTerminalSurface(activity).also { surface = it }
                assertFalse(terminal.view.isAttachedToWindow)
                terminal.requestSoftwareKeyboard()
                if (withdraw) terminal.withdrawSoftwareKeyboardRequest()
                terminal.view.post { drained.countDown() }
            }
            instrumentation.waitForIdleSync()
            assertEquals("detached requests wait for attachment", 1L, drained.count)
            instrumentation.runOnMainSync {
                val terminal = requireNotNull(surface)
                assertEquals(0, terminal.softwareKeyboardShowCount)
                activity.setContentView(terminal.view)
            }
            assertTrue("attachment must drain the detached view queue", drained.await(5, TimeUnit.SECONDS))
            instrumentation.waitForIdleSync()
            instrumentation.runOnMainSync {
                assertEquals(if (withdraw) 0 else 1, requireNotNull(surface).softwareKeyboardShowCount)
            }
        } finally {
            instrumentation.runOnMainSync {
                surface?.close()
                activity.window.decorView.hideSoftwareKeyboard()
                activity.finish()
            }
        }
    }
}
