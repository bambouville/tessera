package com.bambouville.tessera.feature.session

import android.view.KeyEvent

/** The same Command-Shift-A chord as iOS; never consumes plain terminal input. */
fun isPaneThreadShortcut(keyCode: Int, action: Int, meta: Boolean, shift: Boolean,
    control: Boolean, alt: Boolean, repeatCount: Int): Boolean =
    keyCode == KeyEvent.KEYCODE_A && action == KeyEvent.ACTION_DOWN &&
        meta && shift && !control && !alt && repeatCount == 0

/** A return route exists only for this direct session → Agent Center visit. */
fun paneThreadReturnHostForNavigation(originHostId: String?, agentCenterSelected: Boolean,
    presentedHostId: String?, liveHostIds: Set<String>): String? =
    originHostId?.takeIf { agentCenterSelected && presentedHostId == null && it in liveHostIds }
