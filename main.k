// KTrade Plugin Service — Pure-K HTTP Microservice Entrypoint (:9010)
import std;
import os;
import kboot_ddd;
import kboot_http;
import kboot_orm;
import src.infrastructure.market_hub;
import src.infrastructure.storage_repo;
import src.infrastructure.kchat_bridge;
import src.interfaces.http_gateway;

fn main() {
    var host: u8[>..] = [];
    if !env("KTRADE_PLUGIN_HOST", host) || host.len == 0 { host.append("127.0.0.1"); }
    var port_s: u8[>..] = [];
    var port: i32 = 9010;
    if env("KTRADE_PLUGIN_PORT", port_s) && port_s.len > 0 {
        let p = ktp_kchat::parse_i64_simple(port_s[..], 9010);
        if p > 0 && p <= 65535 { port = p as! i32; }
    }
    var db_path: u8[>..] = [];
    if !env("KTRADE_PLUGIN_DB", db_path) || db_path.len == 0 { db_path.append("build/ktrade_plugin.db"); }

    let argv = args();
    var i: i64 = 1;
    while i < argv.len {
        if argv[i] == "--port" && i + 1 < argv.len {
            let p = ktp_kchat::parse_i64_simple(argv[i + 1], port);
            if p > 0 && p <= 65535 { port = p as! i32; }
            i += 2; continue;
        }
        if argv[i] == "--host" && i + 1 < argv.len {
            host.clear(); host.append(argv[i + 1]);
            i += 2; continue;
        }
        if argv[i] == "--db" && i + 1 < argv.len {
            db_path.clear(); db_path.append(argv[i + 1]);
            i += 2; continue;
        }
        i += 1;
    }

    let db, derr = ktp_store::open_db(db_path[..]);
    if !derr.is_ok() {
        write_stderr(str("[ktrade-plugin] fatal: cannot open db ", db_path[..], "\n"));
        exit(1);
    }
    defer kboot_orm::db_close(db);

    var hub = ktp_market::MarketHub { .. };
    var live_env: u8[>..] = [];
    if env("KTRADE_LIVE", live_env) && (live_env[..] == "1" || live_env[..] == "true") {
        hub.default_live = true;
    }
    var bridge = ktp_kchat::KChatBridgeConfig { .. };
    ktp_kchat::load_bridge_config(bridge);

    var pub_ep: u8[>..] = [];
    format(pub_ep, "http://", host[..], ":", port);

    let rh = kboot_http::reactor_open_raw(host[..], port, 0);
    if rh == 0 {
        write_stderr(str("[ktrade-plugin] fatal: failed binding ", host[..], ":", port, "\n"));
        exit(1);
    }
    defer kboot_http::reactor_close(rh);

    let scfg = kboot_http::ServerConfig {
        host: kboot_ddd::clip(host[..], 63),
        port: port,
        max_body_bytes: 2097152,
        keepalive_enabled: true,
        keepalive_max_requests: 0,
        keepalive_timeout_ms: 5000,
        ..
    };
    kboot_http::reactor_set_keepalive_timeout(rh, scfg.keepalive_timeout_ms);
    kboot_http::reactor_set_read_timeout(rh, scfg.read_timeout_ms);

    write_stdout(str("[ktrade-plugin] listening on ", pub_ep[..], " (db=", db_path[..], ", live=", if hub.default_live { "true" } else { "false" }, ")\n"));

    var req = kboot_http::RequestSync { .. };
    var resp = kboot_http::ResponseSync { .. };
    var read_buf: u8[>..] = [];
    var wire_buf: u8[>..] = [];
    var ready_fds: i64[128] = [0; 128];
    var ev_fds: i64[128] = [0; 128];
    var last_alert_tick = kboot_ddd::now_ms();

    loop {
        if is_cancelled() { break; }
        let nready = kboot_http::reactor_wait_raw(rh, 200, ready_fds, 128);
        loop {
            if kboot_http::reactor_take_evicted(rh, ev_fds) <= 0 { break; }
        }
        for ri in nready {
            let fd = ready_fds[ri];
            if fd <= 0 { continue; }
            read_buf.clear();
            let nr = kboot_http::fast_recv(fd, read_buf, 1048576);
            if nr <= 0 {
                kboot_http::reactor_close_peer(rh, fd);
                continue;
            }
            var pos: i64 = 0;
            var sent100 = false;
            wire_buf.clear();
            let st = kboot_http::serve_step_pipe_ex(fd, scfg, read_buf, pos, wire_buf, req, resp, sent100) { rq, rs =>
                ktp_http::dispatch(db, hub, bridge, pub_ep[..], rq, rs);
            };
            if wire_buf.len > 0 {
                let _ = kboot_http::fast_send(fd, wire_buf[..]);
            }
            if st != 1 {
                kboot_http::reactor_close_peer(rh, fd);
            }
        }
        let now = kboot_ddd::now_ms();
        if now - last_alert_tick >= 15000 {
            last_alert_tick = now;
            var fj: u8[>..] = [];
            let _ = ktp_http::evaluate_all_alerts(db, hub, bridge, fj);
        }
    }
}
