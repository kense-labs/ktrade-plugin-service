// KTrade Plugin Service Infrastructure — Signed KChat Bridge (Publishes kchat:card to KChat API)
namespace ktp_kchat;

import std;
import os;
import json;
import hex;
import kboot_ddd;
import kboot_http;
import kboot_realtime;
import kense_plugin_protocol;

struct KChatBridgeConfig {
    api_host:   u8[..128] = "127.0.0.1",
    api_port:   i32 = 9001,
    app_key:    u8[..64] = "",
    app_secret: u8[..128] = "",
    bot_id:     u8[..64] = "ktrade-bot",
}

fn load_bridge_config(cfg: KChatBridgeConfig&) {
    cfg = KChatBridgeConfig { .. };
    var v: u8[>..] = [];
    if env("KCHAT_API_HOST", v) && v.len > 0 { kplugin::copy_trunc_str128(cfg.api_host, v[..]); }
    v.clear();
    if env("KCHAT_API_PORT", v) && v.len > 0 {
        let p = parse_i64_simple(v[..], 9001);
        if p > 0 && p <= 65535 { cfg.api_port = p as! i32; }
    }
    v.clear();
    if env("KCHAT_APP_KEY", v) && v.len > 0 { kplugin::copy_trunc_str64(cfg.app_key, v[..]); }
    v.clear();
    if env("KCHAT_APP_SECRET", v) && v.len > 0 { kplugin::copy_trunc_str128(cfg.app_secret, v[..]); }
    v.clear();
    if env("KTRADE_BOT_ID", v) && v.len > 0 { kplugin::copy_trunc_str64(cfg.bot_id, v[..]); }
}

fn parse_i64_simple(s: const u8[:], fallback: i64) -> i64 {
    if s.len == 0 { return fallback; }
    var neg = false;
    var i: i64 = 0;
    if s[0] == '-' { neg = true; i = 1; }
    if i >= s.len { return fallback; }
    var acc: i64 = 0;
    while i < s.len {
        let ch = s[i];
        if ch < '0' || ch > '9' { return fallback; }
        acc = acc * 10 + (ch - '0');
        i += 1;
    }
    if neg { -acc } else { acc }
}

fn sha1_hex(data: const u8[:], out: u8[>..]&) {
    out.clear();
    let dig = kboot_realtime::sha1(data);
    hex::encode(out, dig[..]);
}

fn sign_kchat_headers(app_key: const u8[:], app_secret: const u8[:], now_ms: i64, out: u8[>..]&) {
    out.clear();
    var nonce: u8[>..] = [];
    format(nonce, "ktp", now_ms);
    var ts: u8[>..] = [];
    format(ts, now_ms / 1000);
    var raw: u8[>..] = [];
    format(raw, app_secret, nonce[..], ts[..]);
    var sig: u8[>..] = [];
    sha1_hex(raw[..], sig);
    format(out,
        "x-kchat-app: ", app_key, "\r\n",
        "x-kchat-nonce: ", nonce[..], "\r\n",
        "x-kchat-timestamp: ", ts[..], "\r\n",
        "x-kchat-signature: ", sig[..], "\r\n");
}

// Publish a kchat:card (or kchat:text) message to a KChat channel via signed S2S API.
fn send_card_to_kchat(
    cfg: const KChatBridgeConfig&,
    target_id: const u8[:],
    channel_type: i32,
    card_wire_json: const u8[:],
    resp_out: u8[>..]&,
) -> bool {
    resp_out.clear();
    if cfg.app_key.len == 0 || cfg.app_secret.len == 0 || target_id.len == 0 {
        resp_out.append("{\"error\":\"kchat_bridge_unconfigured\"}");
        return false;
    }
    if !kplugin::card_wire_len_valid(card_wire_json.len) {
        resp_out.append("{\"error\":\"card_envelope_invalid_size\"}");
        return false;
    }
    let path = if channel_type == 1 { "/kchat/api/messages/private/send" } else { "/kchat/api/messages/group/send" };
    var body: u8[>..] = [];
    body.append("{\"sender_id\":");
    json::format_string(body, cfg.bot_id[..]);
    body.append(",\"target_id\":");
    json::format_string(body, target_id);
    body.append(",\"msg_type\":\"kchat:card\",\"msg_content\":");
    json::format_string(body, card_wire_json);
    body.push('}');

    var hdrs: u8[>..] = [];
    sign_kchat_headers(cfg.app_key[..], cfg.app_secret[..], kboot_ddd::now_ms(), hdrs);
    var rh: u8[>..] = [];
    let st = kboot_http::client_request(cfg.api_host[..], cfg.api_port, "POST", path,
        "application/json", hdrs[..], body[..], 3000, rh, resp_out);
    st >= 200 && st < 300
}
