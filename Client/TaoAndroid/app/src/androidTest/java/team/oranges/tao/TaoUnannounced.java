package team.oranges.tao;

import io.livekit.android.room.RTCEngine;
import io.livekit.android.room.Room;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Proxy;
import java.util.List;
import livekit.org.webrtc.AudioTrack;
import livekit.org.webrtc.MediaStream;
import livekit.org.webrtc.PeerConnectionFactory;

/** A server that sends sound without having announced it: every audio track reaches LiveKit under an id nobody published. */
final class TaoUnannounced {
    private TaoUnannounced() {}

    /** With `gated` false LiveKit's room gets the track as it would without the app's gate. */
    static void rename(Room room, boolean gated, List<AudioTrack> tracks) {
        PeerConnectionFactory streams = PeerConnectionFactory.builder().createPeerConnectionFactory();
        RTCEngine engine = room.getEngine$livekit_android_sdk_release();
        RTCEngine.Listener next = gated ? engine.getListener$livekit_android_sdk_release() : room;
        engine.setListener$livekit_android_sdk_release((RTCEngine.Listener) Proxy.newProxyInstance(
            RTCEngine.Listener.class.getClassLoader(), new Class<?>[]{RTCEngine.Listener.class}, (proxy, method, arguments) -> {
                Object[] passed = arguments;
                if (arguments != null && arguments.length == 3 && arguments[1] instanceof AudioTrack) {
                    String participant = ((MediaStream[]) arguments[2])[0].getId().split("\\|")[0];
                    passed = new Object[]{arguments[0], arguments[1], new MediaStream[]{streams.createLocalMediaStream(participant + "|TR_unannounced")}};
                }
                try {
                    Object result = method.invoke(next, passed);
                    if (passed != arguments) tracks.add((AudioTrack) arguments[1]);
                    return result;
                } catch (InvocationTargetException error) {
                    throw error.getCause();
                }
            }));
    }
}
