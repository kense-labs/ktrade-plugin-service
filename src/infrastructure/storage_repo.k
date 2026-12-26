// KTrade Plugin Service Infrastructure — SQLite WAL Storage (Alerts, Idempotent Firings, Cross-Host Recipes)
namespace ktp_store;

import std;
import os;
import json;
import kboot_ddd;
import kboot_orm;
import ktrade_core;
import kense_plugin_protocol;
import src.domain.alert_rules;

fn parse_f64_col(s: const u8[:]) -> f64 {
    if s.len == 0 { return 0.0; }
    var i: i64 = 0;
    var neg = false;
    if s[0] == '-' { neg = true; i = 1; }
    var ip: f64 = 0.0;
    var fp: f64 = 0.0;
    var fd: f64 = 1.0;
    var inf = false;
    while i < s.len {
        let ch = s[i];
        if ch == '.' && !inf { inf = true; i += 1; continue; }
        if ch < '0' || ch > '9' { break; }
        let d = (ch - '0') as f64;
        if inf { fd *= 10.0; fp += d / fd; } else { ip = ip * 10.0 + d; }
        i += 1;
    }
    let v = ip + fp;
    if neg { -v } else { v }
}

fn open_db(path: const u8[:]) -> kboot_orm::Db, kboot_ddd::DomainError {
    let sl = rfind(path, "/");
    if sl > 0 { let _ = make_dir_all(path[..sl]); }
    let db, err = kboot_orm::db_open_url(path);
    if !err.is_ok() { return db, err; }
    let _ = kboot_orm::db_exec(db, "PRAGMA journal_mode = WAL; PRAGMA busy_timeout = 5000; PRAGMA synchronous = NORMAL;");
    let _ = kboot_orm::db_exec(db,
        "CREATE TABLE IF NOT EXISTS alerts (alert_id TEXT PRIMARY KEY, symbol TEXT NOT NULL, timeframe TEXT NOT NULL, cond_kind INTEGER NOT NULL, threshold TEXT NOT NULL, channel_id TEXT NOT NULL, channel_type INTEGER NOT NULL DEFAULT 2, active INTEGER NOT NULL DEFAULT 1, last_fired_bar_ms INTEGER NOT NULL DEFAULT 0, created_at_ms INTEGER NOT NULL DEFAULT 0)");
    let _ = kboot_orm::db_exec(db,
        "CREATE TABLE IF NOT EXISTS alert_firings (alert_id TEXT NOT NULL, bar_open_time_ms INTEGER NOT NULL, fired_at_ms INTEGER NOT NULL, price TEXT NOT NULL, PRIMARY KEY(alert_id, bar_open_time_ms))");
    let _ = kboot_orm::db_exec(db,
        "CREATE TABLE IF NOT EXISTS recipes (recipe_id TEXT PRIMARY KEY, symbol TEXT NOT NULL, timeframe TEXT NOT NULL, recipe_json TEXT NOT NULL, pine_source TEXT NOT NULL DEFAULT '', created_at_ms INTEGER NOT NULL DEFAULT 0)");
    return db, err;
}

fn col_str(st: u64, col: i32, out: u8[>..]&) {
    out.clear();
    let _ = kboot_orm::sqlite_col_text(st, col, out);
}

fn upsert_alert(db: const kboot_orm::Db&, r: const ktp_alerts::AlertRule&) -> bool {
    let st, err = kboot_orm::db_prepare(db,
        "INSERT INTO alerts(alert_id, symbol, timeframe, cond_kind, threshold, channel_id, channel_type, active, last_fired_bar_ms, created_at_ms) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(alert_id) DO UPDATE SET symbol=excluded.symbol, timeframe=excluded.timeframe, cond_kind=excluded.cond_kind, threshold=excluded.threshold, channel_id=excluded.channel_id, channel_type=excluded.channel_type, active=excluded.active");
    if !err.is_ok() { return false; }
    defer kboot_orm::sqlite_finalize(st);
    var thr_s: u8[>..] = [];
    kt_format::format_fixed(thr_s, r.threshold, 6);
    let _ = kboot_orm::sqlite_bind_text(st, 1, r.alert_id[..]);
    let _ = kboot_orm::sqlite_bind_text(st, 2, r.symbol[..]);
    let _ = kboot_orm::sqlite_bind_text(st, 3, r.timeframe[..]);
    let _ = kboot_orm::sqlite_bind_int(st, 4, r.cond_kind);
    let _ = kboot_orm::sqlite_bind_text(st, 5, thr_s[..]);
    let _ = kboot_orm::sqlite_bind_text(st, 6, r.channel_id[..]);
    let _ = kboot_orm::sqlite_bind_int(st, 7, r.channel_type);
    let _ = kboot_orm::sqlite_bind_int(st, 8, if r.active { 1 } else { 0 });
    let _ = kboot_orm::sqlite_bind_int(st, 9, r.last_fired_bar_ms);
    let _ = kboot_orm::sqlite_bind_int(st, 10, r.created_at_ms);
    let _ = kboot_orm::sqlite_step(st);
    true
}

fn delete_alert(db: const kboot_orm::Db&, alert_id: const u8[:]) -> bool {
    let st, err = kboot_orm::db_prepare(db, "DELETE FROM alerts WHERE alert_id = ?");
    if !err.is_ok() { return false; }
    defer kboot_orm::sqlite_finalize(st);
    let _ = kboot_orm::sqlite_bind_text(st, 1, alert_id);
    let _ = kboot_orm::sqlite_step(st);
    true
}

fn list_alerts(db: const kboot_orm::Db&, only_active: bool, out: ktp_alerts::AlertRule[>..]&) {
    out.clear();
    let sql = if only_active {
        "SELECT alert_id, symbol, timeframe, cond_kind, threshold, channel_id, channel_type, active, last_fired_bar_ms, created_at_ms FROM alerts WHERE active = 1 ORDER BY created_at_ms DESC LIMIT 200"
    } else {
        "SELECT alert_id, symbol, timeframe, cond_kind, threshold, channel_id, channel_type, active, last_fired_bar_ms, created_at_ms FROM alerts ORDER BY created_at_ms DESC LIMIT 200"
    };
    let st, err = kboot_orm::db_prepare(db, sql);
    if !err.is_ok() { return; }
    defer kboot_orm::sqlite_finalize(st);
    var tmp: u8[>..] = [];
    while kboot_orm::sqlite_step(st) == kboot_orm::SQLITE_ROW {
        var r = ktp_alerts::AlertRule { .. };
        col_str(st, 0, tmp); kplugin::copy_trunc_str48(r.alert_id, tmp[..]);
        col_str(st, 1, tmp); kplugin::copy_trunc_str32(r.symbol, tmp[..]);
        col_str(st, 2, tmp); kplugin::copy_trunc_str16(r.timeframe, tmp[..]);
        r.cond_kind = kboot_orm::sqlite_col_int(st, 3) as! i32;
        col_str(st, 4, tmp); r.threshold = parse_f64_col(tmp[..]);
        col_str(st, 5, tmp); kplugin::copy_trunc_str64(r.channel_id, tmp[..]);
        r.channel_type = kboot_orm::sqlite_col_int(st, 6) as! i32;
        r.active = kboot_orm::sqlite_col_int(st, 7) != 0;
        r.last_fired_bar_ms = kboot_orm::sqlite_col_int(st, 8);
        r.created_at_ms = kboot_orm::sqlite_col_int(st, 9);
        out.push(r);
    }
}

// Atomically records an alert firing for `(alert_id, bar_open_time_ms)` with PRIMARY KEY dedup.
// Returns true ONLY on the first insert for that bar (idempotent across retries & restarts).
fn record_alert_firing(db: const kboot_orm::Db&, alert_id: const u8[:], bar_ms: i64, price: f64, now_ms: i64) -> bool {
    let chk, ce = kboot_orm::db_prepare(db, "SELECT 1 FROM alert_firings WHERE alert_id = ? AND bar_open_time_ms = ?");
    if !ce.is_ok() { return false; }
    let _ = kboot_orm::sqlite_bind_text(chk, 1, alert_id);
    let _ = kboot_orm::sqlite_bind_int(chk, 2, bar_ms);
    let exists = kboot_orm::sqlite_step(chk) == kboot_orm::SQLITE_ROW;
    kboot_orm::sqlite_finalize(chk);
    if exists { return false; }

    let ins, ie = kboot_orm::db_prepare(db,
        "INSERT OR IGNORE INTO alert_firings(alert_id, bar_open_time_ms, fired_at_ms, price) VALUES(?, ?, ?, ?)");
    if !ie.is_ok() { return false; }
    defer kboot_orm::sqlite_finalize(ins);
    var px_s: u8[>..] = [];
    kt_format::format_fixed(px_s, price, 6);
    let _ = kboot_orm::sqlite_bind_text(ins, 1, alert_id);
    let _ = kboot_orm::sqlite_bind_int(ins, 2, bar_ms);
    let _ = kboot_orm::sqlite_bind_int(ins, 3, now_ms);
    let _ = kboot_orm::sqlite_bind_text(ins, 4, px_s[..]);
    let _ = kboot_orm::sqlite_step(ins);

    let upd, ue = kboot_orm::db_prepare(db,
        "UPDATE alerts SET last_fired_bar_ms = ? WHERE alert_id = ? AND last_fired_bar_ms < ?");
    if ue.is_ok() {
        let _ = kboot_orm::sqlite_bind_int(upd, 1, bar_ms);
        let _ = kboot_orm::sqlite_bind_text(upd, 2, alert_id);
        let _ = kboot_orm::sqlite_bind_int(upd, 3, bar_ms);
        let _ = kboot_orm::sqlite_step(upd);
        kboot_orm::sqlite_finalize(upd);
    }
    true
}

fn save_recipe(
    db: const kboot_orm::Db&,
    recipe_id: const u8[:],
    symbol: const u8[:],
    tf: const u8[:],
    recipe_json: const u8[:],
    pine_source: const u8[:],
    now_ms: i64,
) -> bool {
    let st, err = kboot_orm::db_prepare(db,
        "INSERT INTO recipes(recipe_id, symbol, timeframe, recipe_json, pine_source, created_at_ms) VALUES(?, ?, ?, ?, ?, ?) ON CONFLICT(recipe_id) DO UPDATE SET symbol=excluded.symbol, timeframe=excluded.timeframe, recipe_json=excluded.recipe_json, pine_source=excluded.pine_source");
    if !err.is_ok() { return false; }
    defer kboot_orm::sqlite_finalize(st);
    let _ = kboot_orm::sqlite_bind_text(st, 1, recipe_id);
    let _ = kboot_orm::sqlite_bind_text(st, 2, symbol);
    let _ = kboot_orm::sqlite_bind_text(st, 3, tf);
    let _ = kboot_orm::sqlite_bind_text(st, 4, recipe_json);
    let _ = kboot_orm::sqlite_bind_text(st, 5, pine_source);
    let _ = kboot_orm::sqlite_bind_int(st, 6, now_ms);
    let _ = kboot_orm::sqlite_step(st);
    true
}

fn load_recipe(
    db: const kboot_orm::Db&,
    recipe_id: const u8[:],
    recipe_json_out: u8[>..]&,
    pine_out: u8[>..]&,
) -> bool {
    recipe_json_out.clear();
    pine_out.clear();
    let st, err = kboot_orm::db_prepare(db, "SELECT recipe_json, pine_source FROM recipes WHERE recipe_id = ?");
    if !err.is_ok() { return false; }
    defer kboot_orm::sqlite_finalize(st);
    let _ = kboot_orm::sqlite_bind_text(st, 1, recipe_id);
    if kboot_orm::sqlite_step(st) != kboot_orm::SQLITE_ROW { return false; }
    col_str(st, 0, recipe_json_out);
    col_str(st, 1, pine_out);
    true
}
