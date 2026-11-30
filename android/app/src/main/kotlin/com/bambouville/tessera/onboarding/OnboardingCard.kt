package com.bambouville.tessera.onboarding

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.focusGroup
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Icon
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.key
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusProperties
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.bambouville.tessera.R
import com.bambouville.tessera.design.LocalTesseraTokens
import com.bambouville.tessera.design.TesseraButton
import com.bambouville.tessera.design.TesseraButtonStyle
import com.bambouville.tessera.design.TesseraHairline
import com.bambouville.tessera.design.TesseraIconButton
import com.bambouville.tessera.design.TesseraIcons
import com.bambouville.tessera.design.TesseraKicker
import com.bambouville.tessera.design.TesseraLogoMark
import com.bambouville.tessera.design.TesseraType

@Composable
internal fun OnboardingCard(controller: OnboardingController, centered: Boolean) {
    val tokens = LocalTesseraTokens.current
    val firstAction = remember { FocusRequester() }
    Surface(
        modifier = Modifier.fillMaxWidth().testTag(if (centered) "onboarding-centered" else "onboarding-callout")
            .focusProperties { onExit = { cancelFocusChange() } }.focusGroup(),
        shape = RoundedCornerShape(16.dp),
        color = tokens.panelBg,
        border = BorderStroke(1.dp, tokens.borderStrong),
    ) {
        key(controller.phase, controller.stepIndex) {
            LaunchedEffect(Unit) { firstAction.requestFocus() }
            Column {
                // Only the body scrolls; all actions stay above safeDrawing and the IME, even on a phone in landscape.
                Column(
                    Modifier.weight(1f, fill = false).verticalScroll(rememberScrollState()).padding(20.dp),
                    verticalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    when (controller.phase) {
                        OnboardingPhase.Welcome -> {
                            TesseraLogoMark(64.dp, Modifier.align(Alignment.CenterHorizontally))
                            CardTitle(stringResource(R.string.app_onboarding_welcome_title), centered = true)
                            Text(
                                stringResource(R.string.app_onboarding_welcome_body),
                                style = TesseraType.body, color = tokens.fgMuted, textAlign = TextAlign.Center,
                            )
                        }
                        OnboardingPhase.WhatsNew -> WhatsNewBody()
                        OnboardingPhase.Touring -> {
                            val step = controller.steps[controller.stepIndex]
                            TesseraKicker(
                                stringResource(R.string.app_onboarding_step_count, controller.stepIndex + 1, controller.steps.size),
                            )
                            CardTitle(stringResource(step.title))
                            Text(stringResource(step.body), style = TesseraType.body, color = tokens.fgMuted)
                            if (centered) step.illustration?.let { OnboardingIllustrationView(it) }
                        }
                        OnboardingPhase.Inactive -> Unit
                    }
                }
                TesseraHairline()
                Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    if (controller.phase == OnboardingPhase.Touring) {
                        Row(
                            Modifier.align(Alignment.CenterHorizontally).clearAndSetSemantics { },
                            horizontalArrangement = Arrangement.spacedBy(5.dp),
                        ) {
                            controller.steps.forEachIndexed { index, _ ->
                                Box(Modifier.size(5.dp).clip(RoundedCornerShape(3.dp))
                                    .background(if (index == controller.stepIndex) tokens.fg else tokens.fgFaint))
                            }
                        }
                    }
                    Row(
                        Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        when (controller.phase) {
                            OnboardingPhase.Welcome -> {
                                TesseraButton(stringResource(R.string.app_onboarding_start_tour), controller::replayWalkthrough, Modifier.weight(1f).focusRequester(firstAction), style = TesseraButtonStyle.Primary)
                                TesseraButton(stringResource(R.string.app_onboarding_skip), controller::finish)
                            }
                            OnboardingPhase.WhatsNew -> {
                                TesseraButton(stringResource(R.string.app_done), controller::finish, Modifier.weight(1f).focusRequester(firstAction), style = TesseraButtonStyle.Primary)
                            }
                            OnboardingPhase.Touring -> {
                                TesseraButton(stringResource(R.string.app_onboarding_skip), controller::finish, Modifier.focusRequester(firstAction))
                                Spacer(Modifier.weight(1f))
                                if (controller.stepIndex > 0) TesseraIconButton(
                                    TesseraIcons.ChevronLeft, stringResource(R.string.app_onboarding_back), controller::back, tint = tokens.fg,
                                )
                                TesseraButton(
                                    stringResource(
                                        if (controller.stepIndex == controller.steps.lastIndex) R.string.app_done else R.string.app_onboarding_next,
                                    ),
                                    controller::next,
                                    style = TesseraButtonStyle.Primary,
                                )
                            }
                            OnboardingPhase.Inactive -> Unit
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun CardTitle(title: String, centered: Boolean = false) {
    Text(
        title, Modifier.fillMaxWidth().semantics { heading() },
        style = TesseraType.sheet, color = LocalTesseraTokens.current.fg,
        textAlign = if (centered) TextAlign.Center else TextAlign.Start,
    )
}

@Composable
private fun WhatsNewBody() {
    val tokens = LocalTesseraTokens.current
    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.Center) { TesseraLogoMark(56.dp) }
    CardTitle(stringResource(R.string.app_whats_new_title))
    Text(stringResource(R.string.app_whats_new_body), style = TesseraType.body, color = tokens.fgMuted)
    whatsNewFeatures.forEach { feature ->
        MoveRow(stringResource(feature.title), stringResource(feature.body), when (feature.id) {
            "look" -> TesseraIcons.Pencil
            "changes" -> TesseraIcons.File
            "comments" -> TesseraIcons.File
            "links" -> TesseraIcons.Link
            "forwarding" -> TesseraIcons.Keys
            "threads" -> TesseraIcons.Agents
            "prompts" -> TesseraIcons.ListBullet
            else -> TesseraIcons.Sessions
        })
    }
    Text(stringResource(R.string.app_whats_new_again), style = TesseraType.bodySmall, color = tokens.fgDim)
}

@Composable
private fun MoveRow(title: String, body: String, icon: androidx.compose.ui.graphics.vector.ImageVector) {
    val tokens = LocalTesseraTokens.current
    Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
        Icon(icon, null, Modifier.size(20.dp), tint = tokens.fgMuted)
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Text(title, style = TesseraType.section, color = tokens.fg)
            Text(body, style = TesseraType.bodySmall, color = tokens.fgMuted)
        }
    }
}
