//! t_8e77fb0a regression guard (frigate→blindbit switch leaks electrum TCP
//! connections): wallet-side teardown must CLOSE the frigate endpoint's TCP
//! session, not leave it ESTABLISHED.
//!
//! Boundary status on the pinned spdk (6a2af84): EXONERATED — this test is
//! green on the base. Dropping the wallet-side `FrigateClient` (the teardown
//! every switch/re-subscribe path performs: scanner handle drop / supervisor
//! task abort) ends the session, and `FrigateClient::connect` itself aborts
//! its worker on a failed `server.version` handshake (client.rs:119-125).
//! The device-observed leak (2 ESTAB sockets >5 min post-switch, build
//! 3ddbefd7) was therefore NOT here: its root cause is dart-side —
//! `ElectrumClient.connect` leaked the socket on a failed handshake and the
//! confirmation monitor's reconnect loop leaked one per attempt (fixed in
//! lib/services/electrum_client.dart; tested in
//! test/services/electrum_client_socket_teardown_test.dart).
//!
//! This test pins the esc/dana boundary so a future spdk bump that leaves
//! the worker (and its socket halves) alive after the client drops cannot
//! silently reintroduce a socket leak on the rust side. The mock server
//! plays the frigate electrum endpoint (handshake `server.version` FIRST,
//! the wire contract) and asserts the client half closes the session after
//! the wallet drops the client.

use std::time::Duration;

use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::time::timeout;

/// Accept one connection, enforce the wire contract (server.version is the
/// FIRST message), answer the handshake, and return the accepted socket so
/// the test can watch for the client-side close.
async fn serve_handshake(listener: &TcpListener) -> TcpStream {
    let (mut sock, _) = listener.accept().await.expect("client connected");
    let mut buf = vec![0u8; 4096];
    let n = sock.read(&mut buf).await.expect("handshake readable");
    let line = String::from_utf8_lossy(&buf[..n]).to_string();
    assert!(
        line.contains("\"server.version\""),
        "wire contract: server.version must be the FIRST message, got: {line}"
    );
    let request: serde_json::Value =
        serde_json::from_str(line.trim()).expect("handshake is newline-delimited JSON-RPC");
    let reply = serde_json::json!({
        "jsonrpc": "2.0",
        "id": request["id"],
        "result": ["frigate-mock", "1.4.1"],
    });
    sock.write_all(format!("{reply}\n").as_bytes())
        .await
        .expect("handshake reply written");
    sock
}

/// Dropping the wallet-side frigate client — exactly what the switch path
/// (`stop_frigate_subscription` → supervisor abort → scanner handle drop →
/// `FrigateClient` drop) performs — must close the underlying TCP session.
#[tokio::test]
async fn dropping_frigate_client_closes_the_tcp_session() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();

    let server = tokio::spawn(async move { serve_handshake(&listener).await });

    let client =
        backend_frigate::FrigateClient::connect(&format!("127.0.0.1:{}", addr.port()), None)
            .await
            .expect("connect + server.version handshake");
    let mut server_sock = server.await.unwrap();

    // Wallet-side teardown: drop the client (directly, or transitively via
    // the scanner handle drop / supervisor task abort).
    drop(client);

    // The server must observe the session ending within a bounded window.
    // A leak shape here (worker task outliving the client holding the
    // socket) makes this read time out instead of returning EOF.
    let mut buf = [0u8; 64];
    match timeout(Duration::from_secs(5), server_sock.read(&mut buf)).await {
        Ok(Ok(0)) => {} // EOF: clean client-side close.
        Ok(Err(e))
            if e.kind() == std::io::ErrorKind::ConnectionReset
                || e.kind() == std::io::ErrorKind::ConnectionAborted => {}
        Ok(Ok(n)) => {
            panic!("expected the session to close after FrigateClient drop, got {n} more bytes")
        }
        Ok(Err(e)) => panic!("unexpected socket error instead of close: {e}"),
        Err(_) => panic!(
            "TCP session still ESTABLISHED 5s after FrigateClient drop — \
             the esc worker outlived the client holding the socket \
             (t_8e77fb0a leak class)"
        ),
    }
}
