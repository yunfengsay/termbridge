package com.termbridge.android.brain

import com.termbridge.android.protocol.BrainMessageInfo
import com.termbridge.android.protocol.BrainTaskInfo
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class BrainRequestStateTest {
    @Test
    fun `a direct cloud reply completes a pending request without a worker task`() {
        val messages = listOf(
            BrainMessageInfo("request-1", "user", "最新的一张照片", 100L),
            BrainMessageInfo("request-1-brain", "brain", "照片选择窗口已打开", 200L),
        )

        assertTrue(snapshotCompletesPendingRequest("request-1", messages, emptyList()))
    }

    @Test
    fun `an unrelated reply does not complete the pending request`() {
        val messages = listOf(BrainMessageInfo("other-brain", "brain", "旧回复", 100L))
        assertFalse(snapshotCompletesPendingRequest("request-1", messages, emptyList()))
    }

    @Test
    fun `a dispatched worker task still completes the composer wait`() {
        val tasks = listOf(
            BrainTaskInfo("task-1", "request-1", "修改代码", "codex", "dispatched", 100L, 100L),
        )
        assertTrue(snapshotCompletesPendingRequest("request-1", emptyList(), tasks))
    }

    @Test
    fun `persisted user message in snapshot accepts pending request before brain replies`() {
        val messages = listOf(BrainMessageInfo("request-1", "user", "出视频那个跑完了吗", 100L))
        assertTrue(snapshotAcceptsPendingRequest("request-1", messages, emptyList()))
        assertFalse(snapshotCompletesPendingRequest("request-1", messages, emptyList()))
        assertFalse(snapshotAcceptsPendingRequest("other-request", messages, emptyList()))
    }

    @Test
    fun `composer draft clears on exact or trimmed match and never clobbers edited or recommitted drafts`() {
        assertTrue(shouldClearComposerDraft("出视频那个跑完了吗", "出视频那个跑完了吗", alreadyCommitted = false))
        assertTrue(shouldClearComposerDraft("  出视频那个跑完了吗 \n", "出视频那个跑完了吗", alreadyCommitted = false))
        assertFalse(shouldClearComposerDraft("用户已经开始输入下一条", "出视频那个跑完了吗", alreadyCommitted = false))
        assertFalse(shouldClearComposerDraft("出视频那个跑完了吗", "出视频那个跑完了吗", alreadyCommitted = true))
        assertFalse(shouldClearComposerDraft("", "出视频那个跑完了吗", alreadyCommitted = false))
        assertFalse(shouldClearComposerDraft("出视频那个跑完了吗", null, alreadyCommitted = false))
    }
}
