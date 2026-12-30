package team.oranges.tao;

import io.livekit.android.room.RTCEngine;
import io.livekit.android.room.Room;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Proxy;
import java.util.Collections;
import java.util.Map;
import java.util.WeakHashMap;
import livekit.org.webrtc.AudioTrack;

/**
 * No sound of a room before it was allowed. WebRTC starts a remote track enabled, and LiveKit says nothing of one
 * whose id the server never announced: it looks for its publication for three seconds, and the track plays meanwhile.
 * So the gate stands between LiveKit's engine and its room, where every incoming track passes first.
 * <p>
 * In Java because the two accessors are {@code internal} in Kotlin. They are checked against the pinned SDK when this is
 * compiled, so an update that moves them fails the build and not the gate.
 */
final class TaoCallTrackGate {
    private final Map<AudioTrack, Boolean> allowed = Collections.synchronizedMap(new WeakHashMap<>());
    /** How many tracks came through, for the tests. */
    volatile int seen = 0;

    /** Before the room connects. */
    TaoCallTrackGate(Room room) {
        RTCEngine engine = room.getEngine$livekit_android_sdk_release();
        RTCEngine.Listener next = engine.getListener$livekit_android_sdk_release();
        if (next == null) throw new IllegalStateException("LiveKit's room does not listen to its engine");
        engine.setListener$livekit_android_sdk_release((RTCEngine.Listener) Proxy.newProxyInstance(
            RTCEngine.Listener.class.getClassLoader(), new Class<?>[]{RTCEngine.Listener.class}, (proxy, method, arguments) -> {
                AudioTrack track = incoming(arguments);
                if (track != null) { seen++; settle(track); }
                try {
                    return method.invoke(next, arguments);
                } catch (InvocationTargetException error) {
                    throw error.getCause();
                } finally {
                    // A track that was announced has been started by LiveKit just now.
                    if (track != null) settle(track);
                }
            }));
    }

    private static AudioTrack incoming(Object[] arguments) {
        if (arguments != null) for (Object argument : arguments) if (argument instanceof AudioTrack) return (AudioTrack) argument;
        return null;
    }

    /** The call's engine took the track. */
    void allow(AudioTrack track) {
        synchronized (allowed) { allowed.put(track, true); track.setEnabled(true); }
    }

    private void settle(AudioTrack track) {
        synchronized (allowed) { if (!allowed.containsKey(track)) track.setEnabled(false); }
    }
}
