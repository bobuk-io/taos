using System.Text;
using System.Text.Json;
using Microsoft.Data.Sqlite;
using TaoWindows;

/**
 * docs/client.md "Calls" and "Video calls": the engine against a room, a broker and a clock that are only pretended. Nothing
 * here shows that a real room, microphone or camera works.
 */
internal static class TaoCallTests
{
    private const string Me = "me";
    private const string Anna = "anna";
    private const string AnnaDevice = Anna + ":phone";

    internal static async Task RunAsync()
    {
        Wire();
        Packets();
        Policy();
        Fit();
        await StoreAsync();
        await OutgoingAsync();
        await IncomingAsync();
        LateKey();
        await EncryptionAsync();
        await RefusedAsync();
        await VideoAsync();
        await SwitchToVideoAsync();
        await AccountLeavesAsync();
        Check(TaoCallMedia.Current is null, "This build has no media layer, so it offers no calls");
        Console.WriteLine("Calls: wire, packets, room policy, engine and video rules passed.");
    }

    private static void Wire()
    {
        using var json = JsonDocument.Parse("""[{"call_id":"c1","media":"audio","state":"ringing","caller_account_id":"anna","callee_account_id":"me","revision":1},{"call_id":7},"x"]""");
        var calls = TaoCallInfo.List(json.RootElement);
        Check(calls.Count == 1 && calls[0] is { CallId: "c1", IsRinging: true, CallerVideo: null }, "A call that cannot be read costs only itself");
        Check(TaoCallInfo.List(null).Count == 0, "No calls");
        Check(!TaoCalls.OffersCall(true, null) && TaoCalls.OffersCall(true, true) && TaoCalls.OffersCall(false, null), "A bot is called only when it takes calls");

        var call = Info("c1", "ringing", Anna, Me, 1);
        var words = JsonSerializer.Serialize(TaoCallInvite.Make("c1", "video", "secret"));
        Check(TaoCallInvite.Read(words, call) is { Media: "video", Key: "secret" }, "The invite is read");
        Check(TaoCallInvite.Read(words, call with { CallId = "c2" }) is null && TaoCallInvite.Read("{", call) is null, "An invite to another call is not one");
        Check(!TaoCallInvite.Make("c1", "audio", "secret").ToString().Contains("secret", StringComparison.Ordinal), "A key is never printed");

        Check(TaoCallRecord.DurationText(204_000) == "3:24" && TaoCallRecord.DurationText(3_723_000) == "1:02:03" && TaoCallRecord.DurationText(-5) == "0:00", "The length of a call");
        var missed = new TaoCallRecord("c1", "audio", "cancelled");
        Check(missed.IsMissedByCallee && missed.Label(outgoing: true) != missed.Label(outgoing: false), "Each side has its own line");
        Check(new TaoCallRecord("c1", "video", "busy").Label(false) == new TaoCallRecord("c1", "video", "missed").Label(false), "Busy is missed to the one who was called");
        Check(!missed.ToElement().TryGetProperty("duration_ms", out _), "A call nobody answered has no length");
        Check(TaoCallRecord.Read(new TaoCallRecord("c1", "audio", "answered", 5).ToElement()) == new TaoCallRecord("c1", "audio", "answered", 5), "A record comes back");
        Check(TaoCallRecord.OutcomeOf("hangup") == "cancelled" && TaoCallRecord.OutcomeOf("missed") == "missed" && TaoCallRecord.OutcomeOf("odd") == "failed", "Outcomes");
    }

    private static void Packets()
    {
        // The vector of docs/protocol.md "Call data packets".
        const string key = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8";
        const string id = "0b9a6f2e-4f7c-4d1a-9a57-2f1d3c4b5a69";
        const string sender = "BotAccountId:bot-device";
        var plaintext = """{"seq":1,"type":"state","state":"listening","turn":0}"""u8.ToArray();
        var packet = TaoCallData.Seal(plaintext, key, id, sender, Convert.FromHexString("101112131415161718191a1b"));
        Check(TaoCore.EncodeBase64Url(packet) == "ARAREhMUFRYXGBkaG9tn37JclpTFBf_XEUfE15JIqq0vm4GbGi2NHhP2EfYkdYtEJB6I95lZSYDC_HaYcFHnrxzEZGryXWUvJGRxWwx9cl9WXA", "The protocol's vector");
        Check(TaoCallData.Open(packet, key, id, sender) is { } opened && opened.SequenceEqual(plaintext), "It opens");
        Check(TaoCallData.Open(packet, key, id, "BotAccountId:other") is null && TaoCallData.Open(packet, key, "x", sender) is null, "Another sender or call");
        Check(TaoCallData.Open(new byte[TaoCallData.MaxPacketBytes + 1], key, id, sender) is null && TaoCallData.Open([1, 2], key, id, sender) is null, "Sizes");

        var receiver = new TaoCallDataReceiver(key, id, "BotAccountId");
        Check(receiver.Open(packet, "Other:device") is null && receiver.Open(packet, sender) is { Type: "state" } && receiver.Open(packet, sender) is null, "Once, and from the peer only");

        Check(TaoCallAgent.Applying(new(1, "caption", Role: "agent", Text: "hi"), null) is null, "A caption alone makes no agent");
        var agent = TaoCallAgent.Applying(new(1, "state", State: "speaking", Turn: 2), null);
        Check(agent is { State: TaoCallAgentState.Speaking, Turn: 2, CanInterrupt: true }, "It speaks");
        agent = TaoCallAgent.Applying(new(2, "caption", Role: "agent", Text: new string('a', 900), Interrupted: true), agent);
        Check(agent is { WasInterrupted: true, Saying.Length: TaoCallAgent.CaptionLimit }, "A caption is cut");
        agent = TaoCallAgent.Applying(new(3, "caption", Role: "user", Text: " next "), agent);
        Check(agent is { Heard: "next", Saying: null, WasInterrupted: false }, "A new utterance");
    }

    private static void Policy()
    {
        Check(TaoCallRoomPolicy.IsPeer(AnnaDevice, Anna, null) && TaoCallRoomPolicy.IsPeer(AnnaDevice, Anna, "phone"), "The peer");
        Check(!TaoCallRoomPolicy.IsPeer("anna2:phone", Anna, null) && !TaoCallRoomPolicy.IsPeer(Anna + ":", Anna, null) && !TaoCallRoomPolicy.IsPeer(AnnaDevice, Anna, "tablet"), "Not the peer");
        var camera = new TaoCallTrack("s1", AnnaDevice, TaoCallSource.Camera, true, false, false);
        var held = new Dictionary<TaoCallSource, string>();
        Check(TaoCallRoomPolicy.Judge(camera, true, held, canVideo: true) == TaoCallVerdict.Take, "A camera");
        Check(TaoCallRoomPolicy.Judge(camera, true, held, canVideo: false) == TaoCallVerdict.NotYet, "Before both can do video");
        Check(TaoCallRoomPolicy.Judge(camera, false, held, true) == TaoCallVerdict.NotPeer, "A stranger's");
        Check(TaoCallRoomPolicy.Judge(camera with { IsEncrypted = false }, true, held, true) == TaoCallVerdict.NotEncrypted, "An open one");
        Check(TaoCallRoomPolicy.Judge(camera with { Source = TaoCallSource.Other }, true, held, true) == TaoCallVerdict.OtherSource, "A screen");
        held[TaoCallSource.Camera] = "s0";
        Check(TaoCallRoomPolicy.Judge(camera, true, held, true) == TaoCallVerdict.Second, "A second one");
    }

    private static void Fit()
    {
        Check(TaoCallPictureFit.Of(1600, 900, (1280, 720), false) is (1600, 900), "The same shape fills");
        Check(TaoCallPictureFit.Of(1600, 900, (720, 1280), false) is { } tall && tall.Height == 900 && tall.Width < 510, "A tall picture in a wide place has bars");
        Check(TaoCallPictureFit.Of(1600, 900, (720, 1280), true) is { } turned && turned.Width == 1600 && turned.Height > 900, "Turned over, it fills");
        Check(TaoCallPictureFit.Of(100, 50, null, false) is (100, 50) && TaoCallPictureFit.Of(0, 50, null, false) is null, "Without a frame, without a place");
    }

    private static async Task StoreAsync()
    {
        var path = Path.Combine(Path.GetTempPath(), "taos-calls-" + Guid.NewGuid().ToString("N") + ".db");
        try
        {
            var store = new TaoLocalStore(path);
            await store.InitializeAsync();
            var record = new TaoCallRecord("c1", "video", "answered", 204_000);
            await store.SaveCallAsync("m1", record);
            await store.SaveCallAsync("m1", record with { Outcome = "missed" });
            await store.SaveCallAsync("m2", null);
            Check(await store.GetCallAsync("m1") == record && await store.GetCallAsync("m2") is null, "A call line stays what it was");
        }
        finally
        {
            SqliteConnection.ClearAllPools();
            foreach (var file in new[] { path, path + "-wal", path + "-shm" }) if (File.Exists(file)) File.Delete(file);
        }
    }

    // ---- the engine ----

    private static async Task OutgoingAsync()
    {
        var pc = new Pc();
        pc.Media.MicrophoneAllowed = false;
        await pc.Engine.CallAsync(Anna);
        Check(pc.Engine is { MicrophoneAlert: true, Session: null } && pc.Host.Started.Count == 0, "Without the microphone nothing is placed");

        pc.Media.MicrophoneAllowed = true;
        await pc.Engine.CallAsync(Me);
        Check(pc.Engine.Session is null, "Nobody calls themselves");
        await pc.Engine.CallAsync(Anna);
        var id = pc.Engine.Session!.Id;
        Check(pc.Engine.Session is { Phase: TaoCallPhase.Calling, IsOutgoing: true, IsVideoInvite: false } && pc.Host.Started.Single() == ("audio", id), "It rings there");
        Check(pc.Room.Options is { PublishMicrophone: true, SharedKey: var key } && key == pc.Engine.Session.Key && pc.Media.Cameras.Count == 0, "The room has the call's key, and no camera opened");
        Check(!pc.Engine.TakesArtifact(id, Anna), "Nobody picked up yet");
        await pc.Engine.CallAsync(Anna);
        Check(pc.Host.Started.Count == 1, "One call at a time");

        pc.Room.Join("stranger:phone");
        Check(pc.Engine.Session.Phase == TaoCallPhase.Calling && pc.Host.Notes.Count == 1, "A stranger in the room answers nothing");
        pc.Engine.Apply([Info(id, "active", Me, Anna, 2) with { AnsweredDeviceId = "phone" }]);
        Check(pc.Engine.Session is { Phase: TaoCallPhase.Connecting, PeerDeviceId: "phone" }, "Answered");
        pc.Room.Join(AnnaDevice);
        Check(pc.Engine.Session is { Phase: TaoCallPhase.Talking, PeerMicrophone: TaoCallMicrophone.Unknown }, "They talk");
        pc.Time.Advance(TaoCallEngine.PeerMicrophoneGrace);
        Check(pc.Engine.Session.PeerMicrophone == TaoCallMicrophone.Off, "No microphone came");
        pc.Room.Publish(new("mic", AnnaDevice, TaoCallSource.Microphone, true, false, false));
        pc.Room.Publish(new("open", AnnaDevice, TaoCallSource.Camera, false, false, false));
        pc.Room.Publish(new("other", "stranger:phone", TaoCallSource.Microphone, true, false, false));
        Check(pc.Engine.Session.PeerMicrophone == TaoCallMicrophone.On && pc.Room.Wanted("mic") && !pc.Room.Wanted("open") && !pc.Room.Wanted("other"), "Only the peer's own microphone is heard");

        Check(pc.Engine.TakesArtifact(id, Anna) && !pc.Engine.TakesArtifact("other", Anna) && !pc.Engine.TakesArtifact(id, "stranger") && !pc.Engine.TakesArtifact(null, Anna), "Only the peer shows things, in this call");
        pc.Engine.AddArtifact(TaoCallTiles.Artifact("m1", Anna, "One", null));
        pc.Engine.AddArtifact(TaoCallTiles.Artifact("m2", Anna, "Two", null));
        pc.Engine.AddArtifact(TaoCallTiles.Artifact("m1", Anna, "One again", null));
        var shown = pc.Engine.Session.Artifacts;
        Check(shown.Count == 2 && shown[0].MessageId == "m1" && shown[0].Tiles[0].Label == "One again" && shown[1].MessageId == "m2", "A second copy changes its own place");

        pc.Engine.SetMuted(true);
        Check(!pc.Room.MicrophoneOn, "Muted");
        pc.Time.Advance(TimeSpan.FromSeconds(1));
        var room = pc.Room;
        pc.Engine.HangUp();
        Check(room.Disposed && pc.Host.Ended.Single() == (id, "hangup") && pc.Engine.Session is { Phase: TaoCallPhase.Ended, Outcome: "answered" }, "Hung up");
        Check(pc.Host.Records.Single() is { Outcome: "answered", DurationMs: 4000 }, "The caller writes the line");
        pc.Time.Advance(TaoCallEngine.EndedLinger);
        Check(pc.Engine.Session is null, "The ended call leaves the screen");

        // Declined: the room closes first, the broker says why.
        await pc.Engine.CallAsync(Anna);
        id = pc.Engine.Session!.Id;
        pc.Host.Listed = [Info(id, "ended", Me, Anna, 3) with { EndReason = "declined" }];
        pc.Room.Close();
        Check(pc.Engine.Session is { Phase: TaoCallPhase.Ended, Outcome: "declined" } && pc.Host.Records[^1] is { Outcome: "declined", DurationMs: null } && pc.Host.Ended.Count == 1, "Declined there");
    }

    /** The caller's signing key could not be fetched when the call began to ring. */
    private static void LateKey()
    {
        var pc = new Pc();
        var rang = 0;
        pc.Engine.Rang += _ => rang++;
        pc.Host.KeyIsMissing = true;
        pc.Host.Invite = TaoCallInvite.Make("k1", "audio", "key");
        var ringing = Info("k1", "ringing", Anna, Me, 1);
        pc.Host.Listed = [ringing];
        pc.Engine.Apply([ringing]);
        pc.Engine.Apply([ringing]);
        Check(rang == 0 && pc.Engine.Session is null && pc.Host.Opened == 1, "Nothing rings unverified, and one look is under way");
        pc.Time.Advance(TaoCallEngine.KeyLook);
        Check(rang == 0 && pc.Host.Opened == 2, "Looked again, still without the key");
        pc.Host.Listed = null;
        pc.Time.Advance(TaoCallEngine.KeyLook);
        pc.Host.Listed = [ringing];
        pc.Host.KeyIsMissing = false;
        pc.Time.Advance(TaoCallEngine.KeyLook);
        Check(rang == 1 && pc.Engine.Session is { Id: "k1", Phase: TaoCallPhase.Ringing }, "The key came: it rings");
        pc.Time.Advance(TaoCallEngine.KeyLook);
        Check(rang == 1, "Once");

        // Over, blocked, or nobody's any more before the key came: silence.
        foreach (var end in new Action<Pc>[]
        {
            other => other.Host.Listed = [Info("k1", "ended", Anna, Me, 2)],
            other => other.Host.Listed = [],
            other => other.Host.Blocked = true,
            other => other.Host.AccountId = null,
        })
        {
            pc = new Pc();
            var late = 0;
            pc.Engine.Rang += _ => late++;
            pc.Host.KeyIsMissing = true;
            pc.Host.Invite = TaoCallInvite.Make("k1", "audio", "key");
            pc.Host.Listed = [ringing];
            pc.Engine.Apply([ringing]);
            end(pc);
            pc.Host.KeyIsMissing = false;
            pc.Time.Advance(TaoCallEngine.KeyWindow + TaoCallEngine.KeyWindow);
            Check(late == 0 && pc.Engine.Session is null && pc.Host.Ended.Count == 0, "A late key wakes no call that is over");
        }

        // The key never comes: the looks end.
        pc = new Pc();
        pc.Host.KeyIsMissing = true;
        pc.Host.Listed = [ringing];
        pc.Engine.Apply([ringing]);
        pc.Time.Advance(TaoCallEngine.KeyWindow + TaoCallEngine.KeyLook);
        var looks = pc.Host.Opened;
        pc.Time.Advance(TaoCallEngine.KeyWindow);
        Check(pc.Host.Opened == looks, "It is not looked for for ever");
    }

    private static async Task EncryptionAsync()
    {
        var pc = new Pc();
        await pc.Engine.CallAsync(Anna);
        var id = pc.Engine.Session!.Id;
        pc.Engine.Apply([Info(id, "active", Me, Anna, 2) with { AnsweredDeviceId = "phone" }]);
        pc.Room.Join(AnnaDevice);
        var room = pc.Room;
        room.FailEncryption();
        Check(room.Disposed && pc.Engine.Session is { Phase: TaoCallPhase.Ended } && pc.Engine.LastError is not null && pc.Host.Ended.Single() == (id, "failed"),
            "A call that cannot be encrypted ends, and says so");
    }

    private static async Task IncomingAsync()
    {
        var pc = new Pc();
        var rang = 0;
        pc.Engine.Rang += _ => rang++;
        pc.Host.Blocked = true;
        pc.Engine.Apply([Info("c1", "ringing", Anna, Me, 1)]);
        Check(rang == 0 && pc.Engine.Session is null && pc.Host.Ended.Count == 0, "A blocked caller neither rings nor learns of it");
        pc.Host.Blocked = false;
        pc.Host.Invite = null;
        pc.Engine.Apply([Info("c2", "ringing", Anna, Me, 1)]);
        Check(rang == 0 && pc.Engine.Session is null, "Nothing rings without the caller's own invite");

        pc.Host.Invite = TaoCallInvite.Make("c3", "audio", "key");
        pc.Engine.Apply([Info("c3", "ringing", Anna, Me, 1) with { Media = "video" }]);
        pc.Engine.Apply([Info("c3", "ringing", Anna, Me, 1)]);
        Check(rang == 1 && pc.Engine.Session is { Phase: TaoCallPhase.Ringing, IsVideoInvite: false } && pc.Media.Rooms.Count == 0 && pc.Media.MicrophoneAsked == 0,
            "The sealed word says what rings; until the answer nothing opens");
        pc.Engine.Apply([Info("c3", "ringing", Anna, Me, 1), Info("c4", "ringing", "bob", Me, 1)]);
        Check(pc.Host.Ended.Single() == ("c4", "busy"), "A second call hears busy");
        await pc.Engine.AnswerAsync();
        Check(pc.Engine.Session is { Phase: TaoCallPhase.Connecting } && pc.Host.Answered.Single() == "c3", "Answered here");
        pc.Room.Join(AnnaDevice);
        pc.Room.Leave(AnnaDevice);
        Check(pc.Engine.Session is { Phase: TaoCallPhase.Ended, Outcome: "answered" } && pc.Host.Records.Count == 0, "They left; the callee writes nothing");

        pc.Host.Invite = TaoCallInvite.Make("c5", "audio", "key");
        pc.Engine.Apply([Info("c5", "ringing", Anna, Me, 1)]);
        pc.Engine.Apply([Info("c5", "active", Anna, Me, 2) with { AnsweredDeviceId = "another" }]);
        Check(pc.Engine.Session is { Phase: TaoCallPhase.Ended, Outcome: "answered_elsewhere" } && pc.Host.Ended.Count == 2, "Answered on another device");
        pc.Host.Invite = TaoCallInvite.Make("c6", "audio", "key");
        pc.Engine.Apply([Info("c6", "ringing", Anna, Me, 1)]);
        pc.Engine.Decline();
        Check(pc.Host.Ended[^1] == ("c6", "declined"), "Declined");
    }

    private static async Task RefusedAsync()
    {
        var pc = new Pc();
        pc.Host.Refusal = "call_already_ringing";
        await pc.Engine.CallAsync(Anna);
        Check(pc.Engine.Session is { Phase: TaoCallPhase.Ended, Outcome: "failed" } && pc.Engine.LastError == TaoText.Get("call_already_ringing", "Anna") && pc.Media.Rooms.Count == 0, "Refused in words");
        pc.Host.Refusal = null;
        await pc.Engine.CallAsync(Anna);
        var id = pc.Engine.Session!.Id;
        pc.Host.Listed = [];
        pc.Time.Advance(TimeSpan.FromSeconds(6));
        Check(pc.Engine.Session is { Phase: TaoCallPhase.Calling }, "A call has time to appear in the list");
        pc.Time.Advance(TimeSpan.FromSeconds(6));
        Check(pc.Engine.Session is null or { Phase: TaoCallPhase.Ended } && pc.Host.Records[^1] is { Outcome: "missed" } missed && missed.CallId == id, "A broker that forgot it");
    }

    private static async Task VideoAsync()
    {
        var pc = new Pc();
        pc.Media.CameraAllowed = false;
        await pc.Engine.CallAsync(Anna, video: true);
        Check(pc.Engine.CameraAlert is { PlacingTo: Anna } && pc.Host.Started.Count == 0, "No camera access: a voice call is offered, nothing is placed");
        pc.Engine.ClearCameraAlert();
        pc.Media.CameraAllowed = true;
        await pc.Engine.CallAsync(Anna, video: true);
        var id = pc.Engine.Session!.Id;
        var camera = pc.Media.Cameras.Single();
        Check(pc.Host.Started.Single().Media == "video" && camera.IsCapturing && pc.Room.Published is null && pc.Engine.Session.ShowsVideo, "The own preview; nothing is sent while it rings");
        pc.Engine.Apply([Info(id, "active", Me, Anna, 2) with { Media = "video", AnsweredDeviceId = "phone", CallerVideo = true, CalleeVideo = true }]);
        pc.Room.Join(AnnaDevice);
        Check(ReferenceEquals(pc.Room.Published, camera), "It is sent once they are there");
        pc.Room.Picture = new Picture();
        pc.Room.Publish(new("cam", AnnaDevice, TaoCallSource.Camera, true, false, false));
        Check(pc.Engine.Session is { PeerCamera: TaoCallPeerCamera.On } && pc.Engine.PeerPicture is not null, "Their picture");

        pc.Engine.PauseCamera(true, TaoCallPause.Locked);
        Check(!camera.IsCapturing && pc.Room.CameraMuted && pc.Engine.Session.IsCameraPaused, "A locked PC films nobody");
        pc.Engine.PauseCamera(false, TaoCallPause.Locked);
        Check(camera.IsCapturing && !pc.Room.CameraMuted && !pc.Engine.Session.IsCameraPaused, "It comes back with the person");
        await pc.Engine.SetCameraOnAsync(false);
        pc.Engine.PauseCamera(true, TaoCallPause.Locked);
        pc.Engine.PauseCamera(false, TaoCallPause.Locked);
        Check(!camera.IsCapturing && pc.Engine.Session.Camera == TaoCallCameraState.Off, "A camera that was off stays off");
        await pc.Engine.SetCameraOnAsync(true);
        Check(camera.IsCapturing && pc.Host.VideoAsked == 0, "On again, without asking the broker");

        pc.Room.Leave(AnnaDevice);
        Check(pc.Engine.Session is { Phase: TaoCallPhase.Talking, IsPeerAway: true }, "They may only be joining again");
        pc.Host.Listed = [Info(id, "active", Me, Anna, 2)];
        pc.Time.Advance(TaoCallEngine.PeerReturnWindow + TimeSpan.FromSeconds(1));
        Check(pc.Engine.Session is null or { Phase: TaoCallPhase.Ended } && !camera.IsCapturing && pc.Host.Records.Single() is { Media: "video" }, "They did not: the camera is released");

        // A callee whose app has no video.
        pc = new Pc();
        await pc.Engine.CallAsync(Anna, video: true);
        pc.Engine.Apply([Info(pc.Engine.Session!.Id, "active", Me, Anna, 2) with { Media = "video", AnsweredDeviceId = "phone", CallerVideo = true }]);
        Check(pc.Engine.Session is { Notice: TaoCallNotice.PeerUnsupported, Camera: TaoCallCameraState.Off, IsLive: true } && !pc.Media.Cameras.Single().IsCapturing, "It goes on with voice");
        pc.Time.Advance(TaoCallEngine.NoticeTime);
        Check(pc.Engine.Session is { Notice: TaoCallNotice.None }, "Said for a moment");
    }

    /** A voice call answered here; the peer's video must open nothing, the person's tap must. */
    private static async Task SwitchToVideoAsync()
    {
        foreach (var permissionComes in new[] { true, false })
        {
            var pc = new Pc();
            pc.Host.Invite = TaoCallInvite.Make("c1", "audio", "key");
            pc.Engine.Apply([Info("c1", "ringing", Anna, Me, 1) with { CallerVideo = true, CallerDeviceId = "phone" }]);
            await pc.Engine.AnswerAsync(withCamera: true);
            Check(pc.Media.Cameras.Count == 0, "A voice invite is never answered with the camera");
            pc.Room.Join(AnnaDevice);
            pc.Room.Picture = new Picture();
            pc.Room.Publish(new("cam", AnnaDevice, TaoCallSource.Camera, true, false, false));
            Check(!pc.Room.Wanted("cam") && pc.Engine.Session is { PeerCamera: TaoCallPeerCamera.None }, "Not before both can do video");
            pc.Engine.Apply([Info("c1", "active", Anna, Me, 5) with { Media = "video", AnsweredDeviceId = "pc", CallerVideo = true, CalleeVideo = true }]);
            Check(pc.Room.Wanted("cam") && pc.Media.Cameras.Count == 0 && pc.Engine.Session is { Notice: TaoCallNotice.PeerStarted, Camera: TaoCallCameraState.Off },
                "Their camera is shown; ours does not start by itself");

            pc.Room.MayPublishCamera = permissionComes;
            var turning = pc.Engine.SetCameraOnAsync(true);
            if (!permissionComes) pc.Time.Advance(TaoCallEngine.CameraPermissionWait + TimeSpan.FromSeconds(1));
            await turning;
            if (!permissionComes) pc.Room.Join(AnnaDevice);
            Check(pc.Host.VideoAsked == 1 && pc.Media.Rooms.Count == (permissionComes ? 1 : 2) && pc.Media.Rooms.Count(room => !room.Disposed) == 1, "Asked once; joined again only without LiveKit's word");
            Check(pc.Media.Cameras[^1].IsCapturing && ReferenceEquals(pc.Room.Published, pc.Media.Cameras[^1]) && pc.Media.Cameras.Count(camera => camera.IsCapturing) == 1, "One camera, published");
        }
    }

    private static async Task AccountLeavesAsync()
    {
        var pc = new Pc();
        await pc.Engine.CallAsync(Anna, video: true);
        pc.Host.AccountId = null;
        var room = pc.Room;
        pc.Engine.AccountMayHaveChanged();
        Check(pc.Engine.Session is { Phase: TaoCallPhase.Ended } && room.Disposed && !pc.Media.Cameras.Single().IsCapturing && pc.Host.Records.Count == 0 && pc.Host.Ended.Count == 0,
            "The account left: everything is released and nothing is written for it");

        // Two accounts, one line.
        var line = new TaoCallLine();
        var one = new Pc(line);
        var two = new Pc(line);
        await one.Engine.CallAsync(Anna);
        await two.Engine.CallAsync(Anna);
        Check(two.Engine.Session is null, "One call on this PC, whichever account has it");
        two.Host.Invite = TaoCallInvite.Make("c9", "audio", "key");
        two.Engine.Apply([Info("c9", "ringing", Anna, Me, 1)]);
        Check(two.Host.Ended.Single() == ("c9", "busy"), "The other account is busy too");
        one.Engine.Retire();
        Check(!line.IsOnCall, "A retired account holds no line");
    }

    // ---- what is pretended ----

    private static TaoCallInfo Info(string id, string state, string caller, string callee, long revision) =>
        new(id, "audio", state, caller, null, callee, Revision: revision,
            Invite: JsonSerializer.Deserialize<MessageEnvelope>($$"""{"message_id":"i","sender_account_id":"{{caller}}","sender_device_id":"d","recipient_account_id":"{{callee}}","sent_at":1,"nonce":"","ciphertext":"","signature":""}"""));

    private sealed class Pc
    {
        internal readonly Clock Time = new();
        internal readonly Media Media = new();
        internal readonly Broker Host = new();
        internal readonly TaoCallEngine Engine;
        internal Room Room => Media.Rooms[^1];

        internal Pc(TaoCallLine? line = null) => Engine = new TaoCallEngine(Host, Media, line ?? new TaoCallLine(), Time) { ServerSupportsVideo = true };
    }

    /** Time goes only when a test says so; what waited runs at once, on the same thread. */
    private sealed class Clock : ITaoCallTime
    {
        private readonly List<(DateTimeOffset At, TaskCompletionSource Done)> _waits = [];
        public DateTimeOffset Now { get; private set; } = DateTimeOffset.UnixEpoch.AddYears(56);

        public Task DelayAsync(TimeSpan time, CancellationToken cancellationToken)
        {
            var done = new TaskCompletionSource();
            cancellationToken.Register(() => done.TrySetCanceled(cancellationToken));
            _waits.Add((Now + time, done));
            return done.Task;
        }

        internal void Advance(TimeSpan time)
        {
            var end = Now + time;
            while (true)
            {
                _waits.RemoveAll(wait => wait.Done.Task.IsCompleted);
                var next = _waits.Where(wait => wait.At <= end).OrderBy(wait => wait.At).FirstOrDefault();
                if (next.Done is null) break;
                _waits.Remove(next);
                if (next.At > Now) Now = next.At;
                next.Done.TrySetResult();
            }
            Now = end;
        }
    }

    private sealed class Broker : ITaoCallHost
    {
        internal readonly List<(string Media, string Id)> Started = [];
        internal readonly List<(string Id, string Reason)> Ended = [];
        internal readonly List<string> Answered = [];
        internal readonly List<TaoCallRecord> Records = [];
        internal readonly List<string> Notes = [];
        internal bool Blocked;
        internal string? Refusal;
        internal int VideoAsked;
        internal TaoCallInvite? Invite;
        internal bool KeyIsMissing;
        internal int Opened;
        /** Null: the broker does not answer. */
        internal IReadOnlyList<TaoCallInfo>? Listed;

        public string? AccountId { get; set; } = Me;
        public string DeviceId => "pc";
        public TaoCallPeer? PeerOf(string accountId) => accountId == Anna ? new(Anna, "Anna", "key") : null;
        public bool IsBlocked(string accountId) => Blocked;

        public Task<TaoCallJoin> StartAsync(TaoCallPeer peer, TaoCallInvite invite)
        {
            if (Refusal is { } code)
            {
                var error = new HttpRequestException(code);
                error.Data["tao-error"] = code;
                throw error;
            }
            Started.Add((invite.Media, invite.CallId));
            return Task.FromResult(new TaoCallJoin(Info(invite.CallId, "ringing", Me, peer.AccountId, 1) with { Media = invite.Media, CallerVideo = true }, Pass));
        }

        public Task<TaoCallJoin> AnswerAsync(string callId)
        {
            Answered.Add(callId);
            return Task.FromResult(new TaoCallJoin(Info(callId, "active", Anna, Me, 2) with { AnsweredDeviceId = "pc" }, Pass));
        }

        public Task<TaoCallJoin> RequestVideoAsync(string callId)
        {
            VideoAsked++;
            return Task.FromResult(new TaoCallJoin(Info(callId, "active", Anna, Me, 9) with { Media = "video", AnsweredDeviceId = "pc", CallerVideo = true, CalleeVideo = true }, Pass, CameraGranted: true));
        }

        public Task EndAsync(string callId, string reason) { Ended.Add((callId, reason)); return Task.CompletedTask; }
        public Task<IReadOnlyList<TaoCallInfo>> ListAsync() => Listed is { } calls ? Task.FromResult(calls) : throw new HttpRequestException("offline");
        public Task<TaoCallOpened> OpenInviteAsync(TaoCallInfo call)
        {
            Opened++;
            if (KeyIsMissing) return Task.FromResult(new TaoCallOpened(null, IsKeyMissing: true));
            return Task.FromResult(new TaoCallOpened(Invite is { } invite && invite.CallId == call.CallId || call.CallId == "c4" ? Invite : null));
        }
        public Task RecordAsync(TaoCallRecord record, string peerAccountId) { Records.Add(record); return Task.CompletedTask; }
        public void Note(string line) => Notes.Add(line);

        private static TaoCallRoomPass Pass => new("wss://room.example", "room", "me:pc", "token");
    }

    private sealed class Media : ITaoCallMedia
    {
        internal readonly List<Room> Rooms = [];
        internal readonly List<Camera> Cameras = [];
        internal bool MicrophoneAllowed = true;
        internal bool CameraAllowed = true;
        internal int MicrophoneAsked;

        public bool IsMicrophoneAllowed => MicrophoneAllowed;
        public bool HasCamera => true;
        public Task<bool> RequestMicrophoneAsync() { MicrophoneAsked++; return Task.FromResult(MicrophoneAllowed); }
        public Task<bool> RequestCameraAsync() => Task.FromResult(CameraAllowed);
        public ITaoCallRoom CreateRoom(ITaoCallRoomListener listener) { var room = new Room(listener); Rooms.Add(room); return room; }
        public ITaoCallCamera CreateCamera(string deviceId) { var camera = new Camera(); Cameras.Add(camera); return camera; }
        public Task<IReadOnlyList<(string Id, string Name)>> ListCamerasAsync() => Task.FromResult<IReadOnlyList<(string Id, string Name)>>([]);
    }

    private sealed class Picture : ITaoCallPicture
    {
        public object CreateView() => new();
        public (int Width, int Height)? Size => (1280, 720);
    }

    private sealed class Camera : ITaoCallCamera
    {
        public bool IsCapturing { get; private set; }
        public ITaoCallPicture? Picture { get; } = new Picture();
        public Task StartAsync() { IsCapturing = true; return Task.CompletedTask; }
        public Task StopAsync() { IsCapturing = false; return Task.CompletedTask; }
        public Task UseAsync(string deviceId) => Task.CompletedTask;
    }

    private sealed class Room(ITaoCallRoomListener listener) : ITaoCallRoom
    {
        private readonly List<string> _others = [];
        private readonly List<TaoCallTrack> _tracks = [];
        private readonly HashSet<string> _wanted = [];
        internal TaoCallRoomOptions? Options { get; private set; }
        internal bool Disposed { get; private set; }
        internal bool MicrophoneOn { get; private set; }
        internal bool CameraMuted { get; private set; }
        internal ITaoCallCamera? Published { get; private set; }
        internal ITaoCallPicture? Picture { get; set; }

        public bool IsConnected => Options is not null && !Disposed;
        public string? OwnIdentity => "me:pc";
        public IReadOnlyList<string> Others => _others;
        public IReadOnlyList<TaoCallTrack> Tracks => _tracks;
        public bool MayPublishCamera { get; set; }
        public bool HasOwnMicrophone => MicrophoneOn;

        public Task ConnectAsync(TaoCallRoomOptions options) { Options = options; MicrophoneOn = options.PublishMicrophone; return Task.CompletedTask; }
        public Task SetMicrophoneAsync(bool on) { MicrophoneOn = on; return Task.CompletedTask; }
        public Task SetSubscribedAsync(string sid, bool subscribed)
        {
            if (subscribed ? _wanted.Add(sid) : _wanted.Remove(sid)) listener.TracksChanged();
            return Task.CompletedTask;
        }
        public Task PublishCameraAsync(ITaoCallCamera camera) { Published = camera; CameraMuted = false; return Task.CompletedTask; }
        public Task MuteCameraAsync() { CameraMuted = true; return Task.CompletedTask; }
        public Task UseMicrophoneAsync(string deviceId) => Task.CompletedTask;
        public Task UseSpeakerAsync(string deviceId) => Task.CompletedTask;
        public Task SendAsync(byte[] packet, string topic, string toIdentity) => Task.CompletedTask;
        public ITaoCallPicture? PictureOf(string sid) => _wanted.Contains(sid) ? Picture : null;
        public void Dispose() => Disposed = true;

        internal bool Wanted(string sid) => _wanted.Contains(sid);
        internal void Join(string identity) { _others.Add(identity); listener.Joined(identity); }
        internal void Leave(string identity) { _others.Remove(identity); _tracks.RemoveAll(track => track.Identity == identity); listener.Left(identity); }
        internal void Publish(TaoCallTrack track) { _tracks.Add(track); listener.TracksChanged(); }
        internal void Close() => listener.Disconnected("closed", closed: true);
        internal void FailEncryption() => listener.EncryptionFailed("decryption failed");
    }

    private static void Check(bool condition, string what)
    {
        if (!condition) throw new InvalidOperationException("Calls: " + what);
    }
}
