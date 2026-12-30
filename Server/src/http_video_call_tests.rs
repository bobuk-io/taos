// Video calls over HTTP: docs/protocol.md "Calls", "Video". Included into `http::tests`, so it shares
// that module's helpers (and those of http_security_tests.rs and http_groups_tests.rs).

/// What LiveKit was asked to change, `(bearer token, body)`, and how it answers.
struct FakeRooms {
    url: String,
    updates: tokio::sync::mpsc::UnboundedReceiver<(String, Value)>,
    answer: std::sync::Arc<std::sync::Mutex<StatusCode>>,
}

async fn fake_rooms() -> FakeRooms {
    let (sent, updates) = tokio::sync::mpsc::unbounded_channel();
    let answer = std::sync::Arc::new(std::sync::Mutex::new(StatusCode::OK));
    let answers = answer.clone();
    let app = Router::new()
        .route(
            "/twirp/livekit.RoomService/UpdateParticipant",
            axum::routing::post(move |headers: axum::http::HeaderMap, axum::Json(body): axum::Json<Value>| {
                let token = headers["authorization"].to_str().unwrap().trim_start_matches("Bearer ").to_string();
                sent.send((token, body)).unwrap();
                let status = *answers.lock().unwrap();
                async move { (status, axum::Json(json!({}))) }
            }),
        )
        .route("/twirp/livekit.RoomService/DeleteRoom", axum::routing::post(|| async { axum::Json(json!({})) }));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("ws://{}", listener.local_addr().unwrap());
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    FakeRooms { url, updates, answer }
}

async fn start_with(router: &Router, caller: &HttpIdentity, callee: &HttpIdentity, extra: Value) -> (StatusCode, Value) {
    let mut body = json!({ "call_id": crate::calls::new_call_id(), "invite": call_invite(caller, &callee.account_id) });
    body.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
    call(router, caller.request("POST", "/v1/calls", &body.to_string())).await
}

fn call_id_of(started: &Value) -> String {
    started["call"]["call_id"].as_str().unwrap_or_else(|| panic!("{started}")).to_string()
}

/// What the room token lets its device publish.
fn sources(joined: &Value) -> Value {
    jsonwebtoken::decode::<Value>(
        joined["livekit"]["token"].as_str().unwrap_or_else(|| panic!("{joined}")),
        &jsonwebtoken::DecodingKey::from_secret(LIVEKIT_SECRET.as_bytes()).unwrap(),
        &jsonwebtoken::Validation::new(jsonwebtoken::Algorithm::HS256),
    )
    .unwrap()
    .claims["video"]["canPublishSources"]
        .clone()
}

const VOICE_ONLY: [&str; 1] = ["microphone"];
const WITH_CAMERA: [&str; 2] = ["microphone", "camera"];

#[tokio::test]
async fn a_video_call_gives_the_camera_only_to_devices_that_can() {
    let router = calls_router(std::sync::Arc::new(Broker::new()));
    assert!(server_info_capabilities(&router).await.contains(&json!("calls-video")));
    assert!(!server_info_capabilities(&super::router()).await.contains(&json!("calls-video")));
    let (alice, bob, _) = call_pair(&router).await;

    let (status, started) = start_with(&router, &alice, &bob, json!({ "media": "video" })).await;
    assert_eq!(status, StatusCode::OK, "{started}");
    assert_eq!(started["call"]["media"], "video");
    assert_eq!(started["call"]["caller_video"], true);
    assert!(started["call"].get("callee_video").is_none());
    assert_eq!(sources(&started), json!(WITH_CAMERA));
    let call_id = call_id_of(&started);
    let (status, answered) = call_action(&router, &bob, &call_id, "answer", json!({ "video": true })).await;
    assert_eq!(status, StatusCode::OK, "{answered}");
    assert_eq!(answered["call"]["callee_video"], true);
    assert_eq!(sources(&answered), json!(WITH_CAMERA));
    // The same device asks again and keeps its camera.
    let (_, again) = call_action(&router, &bob, &call_id, "answer", json!({})).await;
    assert_eq!(sources(&again), json!(WITH_CAMERA));
    call_action(&router, &alice, &call_id, "end", json!({ "reason": "hangup" })).await;

    // An older app answers a video call: it talks, and the caller sees there is nobody to look at.
    let (_, started) = start_with(&router, &alice, &bob, json!({ "media": "video" })).await;
    let call_id = call_id_of(&started);
    let request = bob.request("POST", &format!("/v1/calls/{call_id}/answer"), "");
    let (status, answered) = call(&router, request).await;
    assert_eq!(status, StatusCode::OK, "{answered}");
    assert_eq!(sources(&answered), json!(VOICE_ONLY));
    assert!(answered["call"].get("callee_video").is_none());
    for party in [&alice, &bob] {
        let refused = call_action(&router, party, &call_id, "video", json!({})).await;
        assert_eq!(refused, (StatusCode::CONFLICT, error("video_unsupported")));
    }
}

#[tokio::test]
async fn a_call_of_older_apps_is_as_it_was() {
    let router = calls_router(std::sync::Arc::new(Broker::new()));
    let (alice, bob, _) = call_pair(&router).await;
    let (_, started) = start_with(&router, &alice, &bob, json!({})).await;
    assert_eq!(started["call"]["media"], "audio");
    assert_eq!(sources(&started), json!(VOICE_ONLY));
    for field in ["caller_video", "callee_video"] {
        assert!(started["call"].get(field).is_none(), "{field}");
    }
    assert!(started.get("camera_granted").is_none());
    let call_id = call_id_of(&started);
    // A new app answers: the caller's still cannot, so there is no video.
    let (_, answered) = call_action(&router, &bob, &call_id, "answer", json!({ "video": true })).await;
    assert_eq!(sources(&answered), json!(VOICE_ONLY));
    let refused = call_action(&router, &bob, &call_id, "video", json!({})).await;
    assert_eq!(refused, (StatusCode::CONFLICT, error("video_unsupported")));
}

#[tokio::test]
async fn a_voice_call_turns_into_video_one_camera_at_a_time() {
    let mut rooms = fake_rooms().await;
    let router = livekit_router(std::sync::Arc::new(Broker::new()), &rooms.url);
    let (alice, bob, bob_mac) = call_pair(&router).await;
    let stranger = HttpIdentity::new("eve-phone");
    register_named(&router, &stranger, "Eve").await;
    let (_, started) = start_with(&router, &alice, &bob, json!({ "video": true })).await;
    assert_eq!(started["call"]["media"], "audio");
    assert_eq!(sources(&started), json!(VOICE_ONLY), "able is not on");
    let call_id = call_id_of(&started);
    let video = |party: &HttpIdentity| party.request("POST", &format!("/v1/calls/{call_id}/video"), "{}");
    assert_eq!(call(&router, video(&alice)).await, (StatusCode::CONFLICT, error("call_not_active")));
    let (_, answered) = call_action(&router, &bob, &call_id, "answer", json!({ "video": true })).await;
    assert_eq!(sources(&answered), json!(VOICE_ONLY));

    // Not an outsider, not the callee's other device, not unsigned.
    assert_eq!(call(&router, video(&stranger)).await.0, StatusCode::NOT_FOUND);
    assert_eq!(call(&router, video(&bob_mac)).await, (StatusCode::CONFLICT, error("call_answered")));
    let unsigned = Request::post(format!("/v1/calls/{call_id}/video")).body(Body::from("{}")).unwrap();
    assert_eq!(call(&router, unsigned).await.0, StatusCode::UNAUTHORIZED);
    assert!(rooms.updates.try_recv().is_err(), "LiveKit was asked nothing");

    let (status, on) = call(&router, video(&alice)).await;
    assert_eq!(status, StatusCode::OK, "{on}");
    assert_eq!(on["camera_granted"], true);
    assert_eq!(on["call"]["media"], "video");
    assert!(on["call"]["revision"].as_u64() > answered["call"]["revision"].as_u64());
    assert_eq!(sources(&on), json!(WITH_CAMERA));
    let (token, body) = rooms.updates.recv().await.unwrap();
    assert_eq!(
        body,
        json!({
            "room": format!("call-{call_id}"),
            "identity": format!("{}:alice-phone", alice.account_id),
            "permission": {
                "canSubscribe": true, "canPublish": true, "canPublishData": true,
                "canPublishSources": ["MICROPHONE", "CAMERA"],
            }
        })
    );
    let claims = jsonwebtoken::decode::<Value>(
        &token,
        &jsonwebtoken::DecodingKey::from_secret(LIVEKIT_SECRET.as_bytes()).unwrap(),
        &jsonwebtoken::Validation::new(jsonwebtoken::Algorithm::HS256),
    )
    .unwrap()
    .claims;
    assert_eq!(claims["video"], json!({ "room": format!("call-{call_id}"), "roomCreate": true, "roomAdmin": true }));

    // Bob sees a video call, and his own camera is still his to turn on.
    let (_, seen) = call_action(&router, &bob, &call_id, "answer", json!({})).await;
    assert_eq!(seen["call"]["media"], "video");
    assert_eq!(sources(&seen), json!(VOICE_ONLY));
    // LiveKit does not know him, then does not answer well: he gets a token to join again with.
    for status in [StatusCode::NOT_FOUND, StatusCode::INTERNAL_SERVER_ERROR] {
        *rooms.answer.lock().unwrap() = status;
        let (code, on) = call(&router, video(&bob)).await;
        assert_eq!(code, StatusCode::OK, "{on}");
        assert_eq!(on["camera_granted"], false);
        assert_eq!(sources(&on), json!(WITH_CAMERA));
    }

    call_action(&router, &alice, &call_id, "end", json!({ "reason": "hangup" })).await;
    assert_eq!(call(&router, video(&alice)).await, (StatusCode::CONFLICT, error("call_ended")));
}

#[tokio::test]
async fn a_call_with_a_bot_has_no_video() {
    unsafe { std::env::set_var("TAO_BOT_MASTER_KEY", encode_b64(&[7u8; 32])) };
    let broker = std::sync::Arc::new(Broker::new());
    let served = broker.create_bot(Some("Bot".to_string())).unwrap();
    let router = calls_router(broker);
    let (alice, robo, _) = call_pair(&router).await;
    // An end-to-end bot, whatever it says of itself, on either side.
    declare_bot(&router, &robo).await;
    let refusal = (StatusCode::BAD_REQUEST, error("a call with a bot is audio only"));
    assert_eq!(start_with(&router, &alice, &robo, json!({ "media": "video" })).await, refusal);
    assert_eq!(start_with(&router, &robo, &alice, json!({ "media": "video" })).await, refusal);
    let (status, started) = start_with(&router, &alice, &robo, json!({ "video": true })).await;
    assert_eq!(status, StatusCode::OK, "{started}");
    assert!(started["call"].get("caller_video").is_none());
    let call_id = call_id_of(&started);
    let (_, answered) = call_action(&router, &robo, &call_id, "answer", json!({ "video": true })).await;
    assert!(answered["call"].get("callee_video").is_none());
    let refused = call_action(&router, &robo, &call_id, "video", json!({})).await;
    assert_eq!(refused, (StatusCode::CONFLICT, error("video_unsupported")));

    // A server-trusted bot asks for one.
    let request = json!({ "target_account_id": served.account_id }).to_string();
    assert_eq!(call(&router, alice.request("POST", "/v1/subscriptions/request", &request)).await.0, StatusCode::OK);
    let place = Request::post("/v1/bot-api/calls")
        .header("authorization", format!("Bearer {}", served.token))
        .header("content-type", "application/json")
        .body(Body::from(json!({ "recipient_account_id": alice.account_id, "media": "video" }).to_string()))
        .unwrap();
    let (status, body) = call(&router, place).await;
    assert_eq!(status, StatusCode::BAD_REQUEST, "{body}");
}
