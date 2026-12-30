package team.oranges.tao

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.IOException

/** docs/client.md "Video calls": the camera starts only from a tap, goes out only where it may, and is let go of on every way out. */
@OptIn(ExperimentalCoroutinesApi::class)
class TaoCallVideoTest {
    private fun calls(host: FakeHost = FakeHost(), work: suspend CallLab.(TestScope) -> Unit) = runTest { CallLab(this, host).work(this) }

    @Test fun `a video call shows the preview while it rings and sends it once the peer is there`() = calls { test ->
        engine.call(host, "friend", video = true)
        test.runCurrent()
        assertEquals("video", host.requests.first().second!!.getString("media"))
        assertTrue(cameraRuns)
        assertEquals(TaoCallCameraState.ON, session!!.camera)
        assertTrue("nobody is there to see it", room.sent.isEmpty())
        host.bump { put("state", "active").put("answered_device_id", "laptop").put("callee_video", true) }
        poll()
        assertTrue(room.sent.isEmpty())
        room.join("friend:laptop")
        test.runCurrent()
        assertEquals(1, room.sent.size)
        assertEquals("one room and one camera from the preview on", 1, rooms.size)
        assertEquals(1, room.cameras.size)
    }

    @Test fun `without calls-video, or with a bot, it is a voice call`() {
        calls(FakeHost(video = false)) { test ->
            engine.call(host, "friend", video = true); test.runCurrent()
            assertEquals("audio", session!!.media)
            assertFalse(cameraRuns)
            assertTrue(devices.asked.isEmpty())
        }
        calls { test ->
            engine.call(host, "bot", video = true); test.runCurrent()
            assertEquals("audio", session!!.media)
            assertFalse(cameraRuns)
        }
    }

    @Test fun `no camera permission places nothing and offers a voice call`() = calls {
        devices.cameraAnswer = false
        engine.call(host, "friend", video = true)
        assertEquals(TaoCallAlert.CameraPlacing("friend", "me"), engine.alert.value)
        assertNull(session)
        assertTrue(host.requests.isEmpty())
    }

    @Test fun `a device without a camera watches`() = calls { test ->
        devices.hasCamera = false
        engine.call(host, "friend", video = true); test.runCurrent()
        assertEquals("video", session!!.media)
        assertFalse(engine.offersCamera)
        assertTrue(devices.asked.isEmpty() && !cameraRuns)
    }

    @Test fun `a plain answer to a video call opens no camera, whatever the broker and the peer say`() = calls { test ->
        ring(incoming(media = "video"))
        assertTrue(session!!.isVideoInvite)
        peersOnJoin = listOf("friend:tablet")
        engine.answer(); test.runCurrent()
        room.publish(camera(identity = "friend:tablet"))
        room.arrive("cam")
        test.advanceTimeBy(10_000)
        assertEquals(TaoCallPeerCamera.ON, session!!.peerCamera)
        assertTrue(room.cameras.isEmpty() && devices.asked.isEmpty())
        assertTrue(engine.offersCamera)
        engine.setCameraOn(true); test.runCurrent()
        assertTrue("the token of a video call allows it at once", room.sent.size == 1 && "POST /v1/calls/ID/video" !in host.paths)
    }

    @Test fun `answer with video opens it, but only when the invite itself said video`() = calls { test ->
        ring(incoming("a", media = "video", invited = "audio"))
        assertFalse(session!!.isVideoInvite)
        engine.answer(withCamera = true); test.runCurrent()
        assertFalse(cameraRuns)
        engine.hangUp(); test.runCurrent()
        ring(incoming("b", media = "video"))
        peersOnJoin = listOf("friend:tablet")
        engine.answer(withCamera = true); test.runCurrent()
        assertTrue(cameraRuns && room.sent.size == 1)
    }

    @Test fun `a refused camera answers with voice`() = calls { test ->
        devices.cameraAnswer = false
        ring(incoming(media = "video"))
        engine.answer(withCamera = true); test.runCurrent()
        assertEquals(TaoCallAlert.CameraInCall, engine.alert.value)
        assertEquals(TaoCallPhase.CONNECTING, phase)
        assertFalse(cameraRuns)
    }

    @Test fun `voice becomes video with the first camera`() = calls { test ->
        talk()
        val waiting = test.backgroundScope.launch { engine.setCameraOn(true) }
        test.runCurrent()
        assertEquals(TaoCallCameraState.STARTING, session!!.camera)
        assertFalse("not before LiveKit allows it", cameraRuns)
        room.mayPublishCamera = true
        test.advanceTimeBy(100)
        assertTrue(waiting.isCompleted)
        assertEquals("video", session!!.media)
        assertEquals(1, room.sent.size)
        assertEquals("the same room", 1, rooms.size)
        engine.setCameraOn(false); test.runCurrent()
        assertFalse(cameraRuns)
        assertTrue(room.sent.isEmpty())
        engine.setCameraOn(true); test.runCurrent()
        assertEquals("asked once", 1, host.paths.count { it.endsWith("/video") })
        assertEquals(1, room.cameras.size)
        assertTrue(cameraRuns)
    }

    @Test fun `camera_granted false joins again with the new token, the microphone as it was`() = calls { test ->
        talk()
        engine.setMuted(true); test.runCurrent()
        host.cameraGranted = false
        peersOnJoin = listOf("friend:laptop")
        val first = room
        engine.setCameraOn(true); test.runCurrent()
        assertEquals(2, rooms.size)
        assertTrue(first.isClosed)
        assertEquals("t2-camera", room.token)
        assertEquals(first.key, room.key)
        assertEquals("a muted person is not heard for a moment", false, room.microphone)
        assertEquals(1, room.sent.size)
        first.events.disconnected("left", false)
        first.events.participantLeft("friend:laptop")
        assertEquals("the room that was left says nothing any more", TaoCallPhase.TALKING, phase)
        assertFalse(session!!.isPeerAway)
    }

    @Test fun `LiveKit that never says yes means joining again, a failed join tries once more, and then the call fails`() = calls { test ->
        talk()
        peersOnJoin = listOf("friend:laptop")
        connectFailures += IOException("blip")
        test.backgroundScope.launch { engine.setCameraOn(true) }
        test.advanceTimeBy(3_100)
        assertEquals(TaoCallPhase.TALKING, phase)
        assertEquals(2, host.paths.count { it.endsWith("/video") })
        assertTrue(cameraRuns && room.sent.size == 1)
        engine.hangUp(); test.runCurrent()
        peersOnJoin = emptyList()
        talk()
        host.cameraGranted = false
        connectFailures += listOf(IOException("one"), IOException("two"))
        engine.setCameraOn(true); test.runCurrent()
        assertEquals(TaoCallPhase.ENDED, phase)
        assertEquals(TaoCallProblem.Other("two"), engine.problem.value)
        assertFalse(cameraRuns)
    }

    @Test fun `what the broker answers to the camera`() = calls { test ->
        talk()
        host.failures["video"] = TaoServerException(409, "", "video_unsupported")
        engine.setCameraOn(true)
        assertEquals(TaoCallVideoNotice.PEER_UNSUPPORTED, session!!.videoNotice)
        assertEquals(TaoCallCameraState.OFF, session!!.camera)
        test.advanceTimeBy(5_001)
        assertNull(session!!.videoNotice)
        host.failures["video"] = IOException()
        engine.setCameraOn(true)
        assertEquals(TaoCallVideoNotice.FAILED, session!!.videoNotice)
        host.failures["video"] = TaoServerException(409, "", "call_ended")
        engine.setCameraOn(true)
        assertEquals(TaoCallPhase.ENDED, phase)
        assertTrue(rooms.all { it.cameras.isEmpty() })
    }

    @Test fun `a video call to an app without video goes on with voice, the camera off`() = calls { test ->
        engine.call(host, "friend", video = true); test.runCurrent()
        assertTrue(cameraRuns)
        host.bump { put("state", "active").put("answered_device_id", "laptop") }
        room.join("friend:laptop")
        test.runCurrent()
        assertEquals(TaoCallVideoNotice.PEER_UNSUPPORTED, session!!.videoNotice)
        assertFalse(cameraRuns)
        assertFalse(engine.offersCamera)
        assertEquals(TaoCallPhase.TALKING, phase)
        room.publish(camera())
        assertEquals("not yet: neither taken nor reported", false, room.wishes["cam"])
        assertTrue(host.notes.isEmpty())
    }

    @Test fun `turned off while the broker still answers, it stays off`() = calls { test ->
        talk()
        val slow = CompletableDeferred<Unit>().also { host.waits["video"] = it }
        test.backgroundScope.launch { engine.setCameraOn(true) }
        test.runCurrent()
        engine.setCameraOn(false)
        room.mayPublishCamera = true
        slow.complete(Unit)
        test.advanceTimeBy(5_000)
        assertFalse(cameraRuns)
        assertEquals(TaoCallCameraState.OFF, session!!.camera)
    }

    @Test fun `the background, the lock and a missing screen hold it, and only what was on comes back`() = calls { test ->
        talk(video = true)
        test.runCurrent()
        for (reason in listOf(TaoCallCameraPause.BACKGROUND, TaoCallCameraPause.APP_LOCK)) engine.pauseCamera(true, reason)
        test.runCurrent()
        assertFalse(cameraRuns)
        assertTrue(session!!.isCameraPaused && room.sent.isEmpty())
        engine.pauseCamera(false, TaoCallCameraPause.BACKGROUND); test.runCurrent()
        assertFalse("still locked", cameraRuns)
        engine.pauseCamera(false, TaoCallCameraPause.APP_LOCK); test.runCurrent()
        assertTrue(cameraRuns && room.sent.size == 1)
        engine.callScreenChanged(false)
        test.advanceTimeBy(600)
        assertTrue("one screen makes way for the next", cameraRuns)
        test.advanceTimeBy(200)
        assertFalse(cameraRuns)
        engine.callScreenChanged(true); test.runCurrent()
        assertTrue(cameraRuns)
        engine.setCameraOn(false)
        engine.pauseCamera(true, TaoCallCameraPause.BACKGROUND)
        engine.pauseCamera(false, TaoCallCameraPause.BACKGROUND); test.runCurrent()
        assertFalse(cameraRuns)
    }

    @Test fun `a call whose screen never came up holds the camera`() = calls { test ->
        engine.callScreenChanged(false)
        engine.call(host, "friend", video = true); test.runCurrent()
        test.advanceTimeBy(701)
        assertFalse(cameraRuns)
        assertTrue(session!!.isCameraPaused)
    }

    @Test fun `every end lets go of the camera, also of one that is still opening`() = calls { test ->
        val ends = listOf<suspend () -> Unit>(
            { engine.hangUp() },
            { room.events.disconnected("lost", false) },
            { host.callAccountId = null; engine.accountDidChange(); host.callAccountId = "me" },
            { engine.endForAccount(host) },
            { host.bump { put("state", "ended").put("end_reason", "hangup") }; poll() }
        )
        for (end in ends) {
            talk(video = true); test.runCurrent()
            assertTrue(cameraRuns)
            end(); test.runCurrent()
            assertEquals(TaoCallPhase.ENDED, phase)
            assertFalse(cameraRuns)
            assertNull(session!!.ownPicture)
        }
        cameraOpening = CompletableDeferred()
        engine.call(host, "friend", video = true); test.runCurrent()
        engine.hangUp(); test.runCurrent()
        cameraOpening!!.complete(Unit); test.runCurrent()
        assertFalse("opened after the end", cameraRuns)
        assertTrue(rooms.all { it.isClosed })
    }

    @Test fun `a camera that fails or is taken away leaves a voice call`() = calls { test ->
        cameraFailure = IOException("busy")
        talk(video = true); test.runCurrent()
        assertEquals(TaoCallPhase.TALKING, phase)
        assertEquals(TaoCallCameraState.OFF, session!!.camera)
        assertEquals(TaoCallVideoNotice.FAILED, session!!.videoNotice)
        cameraFailure = null
        engine.setCameraOn(true); test.runCurrent()
        assertTrue(cameraRuns)
        room.events.cameraLost(room.cameras.last(), "another app"); test.runCurrent()
        assertFalse(cameraRuns)
        assertEquals(TaoCallCameraState.OFF, session!!.camera)
        assertEquals(TaoCallPhase.TALKING, phase)
    }

    @Test fun `a reconnect with an older token asks again once`() = calls { test ->
        talk(video = true); test.runCurrent()
        peersOnJoin = listOf("friend:laptop")
        room.mayPublishCamera = false
        room.events.connectionChanged(false)
        room.events.connectionChanged(true)
        test.runCurrent()
        assertEquals(1, host.paths.count { it.endsWith("/video") })
        room.mayPublishCamera = true
        test.advanceTimeBy(100)
        assertTrue(cameraRuns && room.sent.isNotEmpty())
    }

    @Test fun `the peer's camera on, off, gone and paused`() = calls { test ->
        talk()
        room.publish(camera())
        assertEquals("published and not here yet", TaoCallPeerCamera.NONE, session!!.peerCamera)
        room.arrive("cam")
        assertEquals(TaoCallPeerCamera.ON, session!!.peerCamera)
        assertEquals(TaoCallVideoNotice.PEER_STARTED, session!!.videoNotice)
        room.publish(room.tracks.single().copy(isMuted = true))
        assertEquals(TaoCallPeerCamera.OFF, session!!.peerCamera)
        assertNull(session!!.peerPicture)
        room.publish(room.tracks.single().copy(isMuted = false))
        room.events.connectionQuality("friend:laptop", isOwn = false, isLost = true)
        test.advanceTimeBy(4_900)
        assertFalse(session!!.isPeerPicturePaused)
        test.advanceTimeBy(200)
        assertTrue(session!!.isPeerPicturePaused)
        room.events.connectionQuality("friend:laptop", isOwn = false, isLost = false)
        assertFalse(session!!.isPeerPicturePaused)
        room.tracks = emptyList(); room.events.tracksChanged()
        assertEquals(TaoCallPeerCamera.NONE, session!!.peerCamera)
        room.publish(camera("cam2"))
        assertEquals("a new camera in the place of the one that went", true, room.wishes["cam2"])
    }

    @Test fun `front and back`() = calls { test ->
        talk(video = true); test.runCurrent()
        engine.switchCamera()
        assertFalse(session!!.isFrontCamera)
        engine.switchCamera()
        assertTrue(session!!.isFrontCamera)
    }

    @Test fun `the platform hears of the camera before it opens`() = calls { test ->
        engine.call(host, "friend", video = true); test.runCurrent()
        assertTrue(platform.log.indexOfFirst { "camera" in it } >= 0)
        assertTrue("video video true" in platform.log)
        engine.hangUp(); test.runCurrent()
        assertEquals("ended cancelled", platform.log.last())
    }
}
