//! `GET /v1/admin/backup` without `TAO_ADMIN_TOKEN` (docs/protocol.md "Backup"). The variable is
//! process-wide and the unit tests set it, so this runs in a test binary of its own; the rest of the
//! route's tests are in `src/http.rs`.

use std::sync::Arc;

use axum::body::{Body, to_bytes};
use axum::http::{Request, StatusCode};
use tao_silence_server::http::router_with_broker;
use tao_silence_server::store::Broker;
use tower::ServiceExt;

#[tokio::test]
async fn without_the_operators_token_the_backup_is_off() {
    // SAFETY: the only test in this binary.
    unsafe { std::env::remove_var("TAO_ADMIN_TOKEN") };
    let folder = std::env::temp_dir().join(format!(
        "tao-backup-off-{}",
        tao_silence_server::clock::unix_nanos()
    ));
    let broker = Broker::new_persistent(folder.join("broker.sqlite3")).unwrap();
    // Production persistent brokers are always invite-only, regardless of TAO_REGISTRATION.
    assert_eq!(broker.registration_mode().name(), "invite");
    let router = router_with_broker(Arc::new(broker));
    for token in [None, Some("anything")] {
        let mut request = Request::get("/v1/admin/backup");
        if let Some(token) = token {
            request = request.header("x-tao-admin-token", token);
        }
        let response = router
            .clone()
            .oneshot(request.body(Body::empty()).unwrap())
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::SERVICE_UNAVAILABLE);
        let body = to_bytes(response.into_body(), usize::MAX).await.unwrap();
        assert_eq!(&body[..], br#"{"error":"admin API disabled"}"#);
    }
    let left: Vec<_> = std::fs::read_dir(&folder)
        .unwrap()
        .filter_map(|entry| entry.ok()?.file_name().into_string().ok())
        .filter(|name| name.contains(".backup-"))
        .collect();
    assert!(left.is_empty(), "{left:?}");
    std::fs::remove_dir_all(folder).unwrap();
}
