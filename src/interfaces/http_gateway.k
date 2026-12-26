// KTrade Plugin Service Interfaces — Pure-K HTTP Gateway (:9010)
namespace ktp_http;

import std;
import json;
import kboot_ddd;
import kboot_http;
import kboot_orm;
import ktrade_core;
import ktrade_data;
import kense_plugin_protocol;
import src.domain.alert_rules;
import src.domain.analysis_summary;
import src.infrastructure.market_hub;
import src.infrastructure.storage_repo;
import src.infrastructure.kchat_bridge;

const DEFAULT_PINE_EMA_CROSS: const u8[:] =
    "strategy(\"EMA 9/21 Cross\", overlay=true)\nfast = ta.ema(close, 9)\nslow = ta.ema(close, 21)\nplot(fast, color=#22C55E)\nplot(slow, color=#F59E0B)\nstrategy.entry(\"Long\", strategy.long, when=ta.crossover(fast, slow))\nstrategy.close(\"Long\", when=ta.crossunder(fast, slow))";

const DEFAULT_PINE_V2_INSTITUTIONAL: const u8[:] =
    "strategy(\"Pine v2 Institutional EMA\", overlay=true)\nfast = ta.ema(close, 5)\nslow = ta.ema(close, 14)\nbb_l = ta.bb_lower(close, 20, 2.0)\nplot(fast, color=#22C55E)\nstrategy.exit(\"XL\", stop_pct=2.5, limit_pct=5.0, trail_pct=3.0)\nstrategy.entry(\"Long\", strategy.long, when=ta.crossover(fast, slow) and not (close < bb_l))\nstrategy.close(\"Long\", when=ta.crossunder(fast, slow) or close < close[2])";

fn cors_headers(resp: kboot_http::ResponseSync&) {
    kboot_http::resp_set_header(resp, "Access-Control-Allow-Origin", "*");
    kboot_http::resp_set_header(resp, "Access-Control-Allow-Methods", "GET, POST, DELETE, OPTIONS");
    kboot_http::resp_set_header(resp, "Access-Control-Allow-Headers", "Content-Type, Authorization, X-KChat-Plugin-Event");
}

fn json_err(resp: kboot_http::ResponseSync&, status: i32, code: const u8[:], msg: const u8[:]) {
    var out: u8[>..] = [];
    out.append("{\"ok\":false,\"code\":");
    json::format_string(out, code);
    out.append(",\"error\":");
    json::format_string(out, msg);
    out.push('}');
    kboot_http::resp_json(resp, status, out[..]);
}

fn parse_live_flag(raw: const u8[:]) -> i32 {
    if raw == "1" || raw == "true" { return 1; }
    if raw == "0" || raw == "false" { return 0; }
    -1
}

fn parse_f64_simple(s: const u8[:]) -> f64, bool {
    if s.len == 0 { return 0.0, false; }
    var i: i64 = 0;
    var neg = false;
    if s[0] == '-' { neg = true; i = 1; }
    else if s[0] == '+' { i = 1; }
    var int_p: f64 = 0.0;
    var frac_p: f64 = 0.0;
    var frac_div: f64 = 1.0;
    var in_frac = false;
    var digits: i64 = 0;
    while i < s.len {
        let ch = s[i];
        if ch == '.' && !in_frac {
            in_frac = true;
            i += 1;
            continue;
        }
        if ch < '0' || ch > '9' { return 0.0, false; }
        let d = (ch - '0') as f64;
        if in_frac {
            frac_div *= 10.0;
            frac_p += d / frac_div;
        } else {
            int_p = int_p * 10.0 + d;
        }
        digits += 1;
        i += 1;
    }
    if digits == 0 { return 0.0, false; }
    let v = int_p + frac_p;
    return if neg { -v } else { v }, true;
}

fn evaluate_all_alerts(
    db: const kboot_orm::Db&,
    hub: ktp_market::MarketHub&,
    bridge: const ktp_kchat::KChatBridgeConfig&,
    fired_json_out: u8[>..]&,
) -> i64 {
    fired_json_out.clear();
    fired_json_out.push('[');
    var rules: ktp_alerts::AlertRule[>..] = [];
    ktp_store::list_alerts(db, true, rules);

    var fired_count: i64 = 0;
    let now = kboot_ddd::now_ms();
    var bars: kt_model::OHLCV[>..] = [];
    var src: u8[>..] = [];
    for r in rules {
        if !ktp_market::hub_fetch_bars(hub, r.symbol[..], r.timeframe[..], 120, -1, bars, src) {
            continue;
        }
        var pack = ktp_analysis::AnalysisFactPack { .. };
        if !ktp_analysis::compute_fact_pack(r.symbol[..], r.timeframe[..], src[..], bars[..], pack) {
            continue;
        }
        let cond_hit = ktp_alerts::evaluate_alert_condition(
            r.cond_kind, r.threshold, pack.prev_close, pack.last_close, pack.rsi14
        );
        if !ktp_alerts::alert_should_fire_idempotent(r.last_fired_bar_ms, pack.bar_open_time_ms, cond_hit) {
            continue;
        }
        if !ktp_store::record_alert_firing(db, r.alert_id[..], pack.bar_open_time_ms, pack.last_close, now) {
            continue;
        }
        var card = kplugin::PluginCardEnvelope { .. };
        ktp_analysis::build_alert_card(r, pack.last_close, src[..], now, card);
        var wire: u8[>..] = [];
        let _ = kplugin::encode_card_envelope(card, wire);
        var kresp: u8[>..] = [];
        let pushed = if r.channel_id.len > 0 {
            ktp_kchat::send_card_to_kchat(bridge, r.channel_id[..], r.channel_type, wire[..], kresp)
        } else {
            false
        };

        if fired_count > 0 { fired_json_out.push(','); }
        fired_count += 1;
        fired_json_out.append("{\"alertId\":");
        json::format_string(fired_json_out, r.alert_id[..]);
        fired_json_out.append(",\"symbol\":");
        json::format_string(fired_json_out, r.symbol[..]);
        fired_json_out.append(",\"barOpenTimeMs\":");
        format(fired_json_out, pack.bar_open_time_ms);
        fired_json_out.append(",\"pushed\":");
        if pushed { fired_json_out.append("true"); } else { fired_json_out.append("false"); }
        fired_json_out.append(",\"card\":");
        fired_json_out.append(wire[..]);
        fired_json_out.push('}');
    }
    fired_json_out.push(']');
    fired_count
}

fn dispatch(
    db: const kboot_orm::Db&,
    hub: ktp_market::MarketHub&,
    bridge: const ktp_kchat::KChatBridgeConfig&,
    public_endpoint: const u8[:],
    req: const kboot_http::RequestSync&,
    resp: kboot_http::ResponseSync&,
) {
    cors_headers(resp);
    if req.method[..] == "OPTIONS" {
        kboot_http::resp_empty(resp, 204);
        return;
    }

    let p = req.path[..];
    let now = kboot_ddd::now_ms();

    if p == "/health" || p == "/healthz" {
        kboot_http::resp_json(resp, 200, "{\"status\":\"ok\",\"service\":\"ktrade-plugin-service\",\"pluginId\":\"kense.ktrade\"}");
        return;
    }

    if p == "/v1/manifest" && req.method[..] == "GET" {
        let m = kplugin::default_ktrade_manifest(public_endpoint);
        var out: u8[>..] = [];
        kplugin::encode_manifest_json(m, out);
        kboot_http::resp_json(resp, 200, out[..]);
        return;
    }

    // GET /v1/market/bars?symbol=BTCUSDT&tf=1h&limit=240&live=0|1
    if p == "/v1/market/bars" && req.method[..] == "GET" {
        var sym: u8[>..] = []; let _ = kboot_http::req_query(req, "symbol", sym);
        var tf: u8[>..] = []; let _ = kboot_http::req_query(req, "tf", tf);
        var lim_s: u8[>..] = []; let _ = kboot_http::req_query(req, "limit", lim_s);
        var live_s: u8[>..] = []; let _ = kboot_http::req_query(req, "live", live_s);
        let lim = ktp_kchat::parse_i64_simple(lim_s[..], 240);
        let live_ov = parse_live_flag(live_s[..]);

        var bars: kt_model::OHLCV[>..] = [];
        var src: u8[>..] = [];
        if !ktp_market::hub_fetch_bars(hub, if sym.len > 0 { sym[..] } else { "BTCUSDT" }, if tf.len > 0 { tf[..] } else { "1h" }, lim, live_ov, bars, src) {
            json_err(resp, 502, "market_unavailable", "Unable to fetch market bars");
            return;
        }
        var out: u8[>..] = [];
        out.append("{\"ok\":true,\"symbol\":");
        var norm_s: u8[..32] = "";
        let _ = kplugin::normalize_symbol(if sym.len > 0 { sym[..] } else { "BTCUSDT" }, norm_s);
        json::format_string(out, norm_s[..]);
        out.append(",\"tf\":");
        json::format_string(out, if tf.len > 0 { tf[..] } else { "1h" });
        out.append(",\"sourceBadge\":");
        json::format_string(out, src[..]);
        out.append(",\"bars\":[");
        for i in 0..bars.len {
            if i > 0 { out.push(','); }
            let b = bars[i];
            out.append("{\"t\":"); format(out, b.time);
            out.append(",\"o\":"); kt_format::format_fixed(out, b.open, 4);
            out.append(",\"h\":"); kt_format::format_fixed(out, b.high, 4);
            out.append(",\"l\":"); kt_format::format_fixed(out, b.low, 4);
            out.append(",\"c\":"); kt_format::format_fixed(out, b.close, 4);
            out.append(",\"v\":"); kt_format::format_fixed(out, b.volume, 2);
            out.append(",\"tbv\":"); kt_format::format_fixed(out, b.taker_buy_vol, 2);
            out.append(",\"n\":"); format(out, b.trade_count);
            out.push('}');
        }
        out.append("]}");
        kboot_http::resp_json(resp, 200, out[..]);
        return;
    }

    // GET /v1/market/quote?symbol=BTCUSDT&tf=1h
    if p == "/v1/market/quote" && req.method[..] == "GET" {
        var sym: u8[>..] = []; let _ = kboot_http::req_query(req, "symbol", sym);
        var tf: u8[>..] = []; let _ = kboot_http::req_query(req, "tf", tf);
        var live_s: u8[>..] = []; let _ = kboot_http::req_query(req, "live", live_s);
        let live_ov = parse_live_flag(live_s[..]);

        var norm_s: u8[..32] = "";
        if !kplugin::normalize_symbol(if sym.len > 0 { sym[..] } else { "BTCUSDT" }, norm_s) {
            kplugin::copy_trunc_str32(norm_s, "BTCUSDT");
        }
        var norm_tf: u8[..16] = "";
        kplugin::normalize_timeframe(if tf.len > 0 { tf[..] } else { "1h" }, norm_tf);

        var bars: kt_model::OHLCV[>..] = [];
        var src: u8[>..] = [];
        if !ktp_market::hub_fetch_bars(hub, norm_s[..], norm_tf[..], 120, live_ov, bars, src) {
            json_err(resp, 502, "market_unavailable", "Unable to fetch quote");
            return;
        }
        var pack = ktp_analysis::AnalysisFactPack { .. };
        if !ktp_analysis::compute_fact_pack(norm_s[..], norm_tf[..], src[..], bars[..], pack) {
            json_err(resp, 500, "analysis_failed", "Insufficient bars");
            return;
        }
        var fp: u8[>..] = [];
        ktp_analysis::format_fact_pack_json(pack, fp);
        var card = kplugin::PluginCardEnvelope { .. };
        ktp_analysis::build_ta_card(pack, "trade.quote", now, card);
        var wire: u8[>..] = [];
        let _ = kplugin::encode_card_envelope(card, wire);

        var out: u8[>..] = [];
        out.append("{\"ok\":true,\"quote\":");
        out.append(fp[..]);
        out.append(",\"card\":");
        out.append(wire[..]);
        out.push('}');
        kboot_http::resp_json(resp, 200, out[..]);
        return;
    }

    // POST /v1/analyze/ta or /v1/analyze/ai
    if (p == "/v1/analyze/ta" || p == "/v1/analyze/ai") && req.method[..] == "POST" {
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let root, _ = json::parse(req.body[..], nodes, decoded);

        var sym_in: u8[..32] = "BTCUSDT";
        var tf_in: u8[..16] = "1h";
        var live_ov: i32 = -1;
        if root {
            let s, s_ok = json::as_string(json::member(root, "symbol"));
            if s_ok && s.len > 0 { let _ = kplugin::normalize_symbol(s, sym_in); }
            let t, t_ok = json::as_string(json::member(root, "tf"));
            if t_ok && t.len > 0 { kplugin::normalize_timeframe(t, tf_in); }
            let lv, lv_ok = json::as_bool(json::member(root, "live"));
            if lv_ok { live_ov = if lv { 1 } else { 0 }; }
        }

        var bars: kt_model::OHLCV[>..] = [];
        var src: u8[>..] = [];
        if !ktp_market::hub_fetch_bars(hub, sym_in[..], tf_in[..], 240, live_ov, bars, src) {
            json_err(resp, 502, "market_unavailable", "Unable to fetch bars");
            return;
        }
        var pack = ktp_analysis::AnalysisFactPack { .. };
        if !ktp_analysis::compute_fact_pack(sym_in[..], tf_in[..], src[..], bars[..], pack) {
            json_err(resp, 500, "analysis_failed", "Insufficient bars");
            return;
        }
        var fp: u8[>..] = [];
        ktp_analysis::format_fact_pack_json(pack, fp);
        var narr: u8[>..] = [];
        ktp_analysis::build_ai_narrative(pack, narr);

        var card = kplugin::PluginCardEnvelope { .. };
        ktp_analysis::build_ta_card(pack, if p == "/v1/analyze/ai" { "trade.ai" } else { "trade.ta" }, now, card);
        var wire: u8[>..] = [];
        let _ = kplugin::encode_card_envelope(card, wire);

        var out: u8[>..] = [];
        out.append("{\"ok\":true,\"facts\":");
        out.append(fp[..]);
        out.append(",\"narrative\":");
        json::format_string(out, narr[..]);
        out.append(",\"card\":");
        out.append(wire[..]);
        out.push('}');
        kboot_http::resp_json(resp, 200, out[..]);
        return;
    }

    // POST /v1/analyze/backtest
    if p == "/v1/analyze/backtest" && req.method[..] == "POST" {
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let root, _ = json::parse(req.body[..], nodes, decoded);
        guard root else {
            json_err(resp, 400, "invalid_json", "Expected JSON body");
            return;
        }
        var sym_in: u8[..32] = "BTCUSDT";
        var tf_in: u8[..16] = "1h";
        var live_ov: i32 = -1;
        let s, s_ok = json::as_string(json::member(root, "symbol"));
        if s_ok && s.len > 0 { let _ = kplugin::normalize_symbol(s, sym_in); }
        let t, t_ok = json::as_string(json::member(root, "tf"));
        if t_ok && t.len > 0 { kplugin::normalize_timeframe(t, tf_in); }
        let lv, lv_ok = json::as_bool(json::member(root, "live"));
        if lv_ok { live_ov = if lv { 1 } else { 0 }; }

        let sc_s, sc_ok = json::as_string(json::member(root, "script"));
        let script_src = if sc_ok && sc_s.len > 0 { sc_s } else { DEFAULT_PINE_EMA_CROSS };
        let st_s, st_ok = json::as_string(json::member(root, "strategyName"));
        let strat_name = if st_ok && st_s.len > 0 { st_s } else { "EMA 9/21 Cross" };

        var bars: kt_model::OHLCV[>..] = [];
        var src: u8[>..] = [];
        if !ktp_market::hub_fetch_bars(hub, sym_in[..], tf_in[..], 260, live_ov, bars, src) {
            json_err(resp, 502, "market_unavailable", "Unable to fetch bars");
            return;
        }

        var arena = kt_model::IndicatorArena { .. };
        var inst = kt_model::IndicatorInstance { overlay: true, is_script: true, .. };
        var rep = kt_script::BacktestReport { .. };
        var ins: kt_script::PineInputSpec[8] = [kt_script::PineInputSpec { .. }; 8];
        var inc: i64 = 0;
        let diag = kt_script::run_pine_script_sandboxed(
            script_src, bars[..], kt_script::PineLimits { .. }, inst, arena, rep, ins, inc
        );
        if !diag.ok {
            var out: u8[>..] = [];
            out.append("{\"ok\":false,\"code\":\"pine_error\",\"line\":");
            format(out, diag.line_num);
            out.append(",\"error\":");
            json::format_string(out, diag.message[..]);
            out.push('}');
            kboot_http::resp_json(resp, 400, out[..]);
            return;
        }

        var recipe_id: u8[>..] = [];
        format(recipe_id, "pine_", now);
        var card = kplugin::PluginCardEnvelope { .. };
        ktp_analysis::build_backtest_card(sym_in[..], tf_in[..], src[..], strat_name, rep, recipe_id[..], now, card);
        var rjson: u8[>..] = [];
        kplugin::encode_trade_recipe_json(card.recipe, rjson);
        let _ = ktp_store::save_recipe(db, recipe_id[..], sym_in[..], tf_in[..], rjson[..], script_src, now);

        var wire: u8[>..] = [];
        let _ = kplugin::encode_card_envelope(card, wire);
        var out: u8[>..] = [];
        out.append("{\"ok\":true,\"recipeId\":");
        json::format_string(out, recipe_id[..]);
        out.append(",\"report\":{\"totalTrades\":"); format(out, rep.total_trades);
        out.append(",\"winningTrades\":"); format(out, rep.wins);
        out.append(",\"netPnlPct\":"); kt_format::format_fixed(out, rep.net_pnl_pct, 2);
        out.append(",\"winRatePct\":"); kt_format::format_fixed(out, rep.win_rate_pct, 2);
        out.append(",\"profitFactor\":"); kt_format::format_fixed(out, rep.profit_factor, 2);
        out.append(",\"maxDrawdownPct\":"); kt_format::format_fixed(out, rep.max_drawdown_pct, 2);
        out.append("},\"card\":");
        out.append(wire[..]);
        out.push('}');
        kboot_http::resp_json(resp, 200, out[..]);
        return;
    }

    // POST /v1/alerts | GET /v1/alerts | DELETE /v1/alerts/{id} | POST /v1/alerts/evaluate
    if p == "/v1/alerts" && req.method[..] == "GET" {
        var rules: ktp_alerts::AlertRule[>..] = [];
        ktp_store::list_alerts(db, false, rules);
        var out: u8[>..] = [];
        out.append("{\"ok\":true,\"alerts\":[");
        for i in 0..rules.len {
            if i > 0 { out.push(','); }
            let r = rules[i];
            out.append("{\"alertId\":"); json::format_string(out, r.alert_id[..]);
            out.append(",\"symbol\":"); json::format_string(out, r.symbol[..]);
            out.append(",\"tf\":"); json::format_string(out, r.timeframe[..]);
            out.append(",\"condition\":"); json::format_string(out, ktp_alerts::cond_kind_label(r.cond_kind));
            out.append(",\"threshold\":"); kt_format::format_fixed(out, r.threshold, 4);
            out.append(",\"channelId\":"); json::format_string(out, r.channel_id[..]);
            out.append(",\"channelType\":"); format(out, r.channel_type);
            out.append(",\"active\":"); if r.active { out.append("true"); } else { out.append("false"); }
            out.append(",\"lastFiredBarMs\":"); format(out, r.last_fired_bar_ms);
            out.push('}');
        }
        out.append("]}");
        kboot_http::resp_json(resp, 200, out[..]);
        return;
    }

    if p == "/v1/alerts" && req.method[..] == "POST" {
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let root, _ = json::parse(req.body[..], nodes, decoded);
        guard root else {
            json_err(resp, 400, "invalid_json", "Expected JSON alert spec");
            return;
        }
        let sym_s, sym_ok = json::as_string(json::member(root, "symbol"));
        let cond_s, cond_ok = json::as_string(json::member(root, "condition"));
        let thr_v, thr_ok = json::as_f64(json::member(root, "threshold"));
        let ck = if cond_ok { ktp_alerts::parse_cond_kind(cond_s) } else { -1 };
        if !sym_ok || !ktp_alerts::alert_cond_valid(ck) || !thr_ok {
            json_err(resp, 400, "invalid_alert", "Require symbol, valid condition (above|below|rsi_above|rsi_below), and threshold");
            return;
        }
        var rule = ktp_alerts::AlertRule {
            cond_kind: ck,
            threshold: thr_v,
            active: true,
            created_at_ms: now,
            ..
        };
        if !kplugin::normalize_symbol(sym_s, rule.symbol) {
            json_err(resp, 400, "invalid_symbol", "Invalid trading symbol");
            return;
        }
        let tf_s, tf_ok = json::as_string(json::member(root, "tf"));
        if tf_ok && tf_s.len > 0 { kplugin::normalize_timeframe(tf_s, rule.timeframe); }
        let ch_s, ch_ok = json::as_string(json::member(root, "channelId"));
        if ch_ok { kplugin::copy_trunc_str64(rule.channel_id, ch_s); }
        let ct_v, ct_ok = json::as_i64(json::member(root, "channelType"));
        if ct_ok && ktp_alerts::alert_channel_type_valid(ct_v as! i32) {
            rule.channel_type = ct_v as! i32;
        }
        let aid_s, aid_ok = json::as_string(json::member(root, "alertId"));
        if aid_ok && aid_s.len > 0 {
            kplugin::copy_trunc_str48(rule.alert_id, aid_s);
        } else {
            var gen: u8[>..] = [];
            format(gen, "al_", now);
            kplugin::copy_trunc_str48(rule.alert_id, gen[..]);
        }
        if !ktp_store::upsert_alert(db, rule) {
            json_err(resp, 500, "db_error", "Failed to save alert");
            return;
        }
        var out: u8[>..] = [];
        out.append("{\"ok\":true,\"alertId\":");
        json::format_string(out, rule.alert_id[..]);
        out.append(",\"symbol\":");
        json::format_string(out, rule.symbol[..]);
        out.append(",\"condition\":");
        json::format_string(out, ktp_alerts::cond_kind_label(rule.cond_kind));
        out.append(",\"threshold\":");
        kt_format::format_fixed(out, rule.threshold, 4);
        out.push('}');
        kboot_http::resp_json(resp, 201, out[..]);
        return;
    }

    if starts_with(p, "/v1/alerts/") && req.method[..] == "DELETE" {
        let aid = p[11..];
        if aid.len == 0 {
            json_err(resp, 400, "invalid_alert_id", "Missing alertId");
            return;
        }
        let _ = ktp_store::delete_alert(db, aid);
        kboot_http::resp_json(resp, 200, "{\"ok\":true}");
        return;
    }

    if p == "/v1/alerts/evaluate" && req.method[..] == "POST" {
        var fired_json: u8[>..] = [];
        let cnt = evaluate_all_alerts(db, hub, bridge, fired_json);
        var out: u8[>..] = [];
        out.append("{\"ok\":true,\"firedCount\":");
        format(out, cnt);
        out.append(",\"fired\":");
        out.append(fired_json[..]);
        out.push('}');
        kboot_http::resp_json(resp, 200, out[..]);
        return;
    }

    // POST /v1/recipes & GET /v1/recipes/{id} (Cross-host KStudio <-> KChat recipe bridge)
    if p == "/v1/recipes" && req.method[..] == "POST" {
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let root, _ = json::parse(req.body[..], nodes, decoded);
        guard root else {
            json_err(resp, 400, "invalid_json", "Expected recipe payload");
            return;
        }
        var rec = kplugin::TradeRecipe { .. };
        let rec_node = json::member(root, "recipe");
        if rec_node {
            if !kplugin::decode_recipe_node(rec_node, rec) {
                json_err(resp, 400, "invalid_recipe", "Malformed trade recipe");
                return;
            }
        } else if !kplugin::decode_recipe_node(root, rec) {
            json_err(resp, 400, "invalid_recipe", "Malformed trade recipe");
            return;
        }
        let ps, ps_ok = json::as_string(json::member(root, "pineSource"));
        let rid_s, rid_ok = json::as_string(json::member(root, "recipeId"));
        var rid: u8[>..] = [];
        if rid_ok && rid_s.len > 0 { rid.append(rid_s); } else { format(rid, "rec_", now); }
        var rjson: u8[>..] = [];
        kplugin::encode_trade_recipe_json(rec, rjson);
        if !ktp_store::save_recipe(db, rid[..], rec.symbol[..], rec.timeframe[..], rjson[..], if ps_ok { ps } else { "" }, now) {
            json_err(resp, 500, "db_error", "Failed to persist recipe");
            return;
        }
        var dl: u8[>..] = [];
        kplugin::encode_trade_deeplink(rec, dl);
        var out: u8[>..] = [];
        out.append("{\"ok\":true,\"recipeId\":");
        json::format_string(out, rid[..]);
        out.append(",\"deeplink\":");
        json::format_string(out, dl[..]);
        out.append(",\"recipe\":");
        out.append(rjson[..]);
        out.push('}');
        kboot_http::resp_json(resp, 201, out[..]);
        return;
    }

    if starts_with(p, "/v1/recipes/") && req.method[..] == "GET" {
        let rid = p[12..];
        var rjson: u8[>..] = [];
        var pine: u8[>..] = [];
        if !ktp_store::load_recipe(db, rid, rjson, pine) {
            json_err(resp, 404, "not_found", "Recipe not found");
            return;
        }
        var out: u8[>..] = [];
        out.append("{\"ok\":true,\"recipeId\":");
        json::format_string(out, rid);
        out.append(",\"recipe\":");
        out.append(rjson[..]);
        out.append(",\"pineSource\":");
        json::format_string(out, pine[..]);
        out.push('}');
        kboot_http::resp_json(resp, 200, out[..]);
        return;
    }

    // POST /v1/share/to-kchat (KStudio / ktrade-cli -> publish kchat:card to KChat group or DM)
    if p == "/v1/share/to-kchat" && req.method[..] == "POST" {
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let root, _ = json::parse(req.body[..], nodes, decoded);
        guard root else {
            json_err(resp, 400, "invalid_json", "Expected share payload");
            return;
        }
        let target, t_ok = json::as_string(json::member(root, "targetId"));
        if !t_ok || target.len == 0 {
            json_err(resp, 400, "missing_target", "targetId is required");
            return;
        }
        let ct_v, ct_ok = json::as_i64(json::member(root, "channelType"));
        let ch_type: i32 = if ct_ok && ktp_alerts::alert_channel_type_valid(ct_v as! i32) { ct_v as! i32 } else { 2 };

        var wire: u8[>..] = [];
        let card_str, cs_ok = json::as_string(json::member(root, "cardJson"));
        if cs_ok && card_str.len > 0 {
            var chk = kplugin::PluginCardEnvelope { .. };
            if !kplugin::decode_card_envelope(card_str, chk) {
                json_err(resp, 400, "invalid_card", "cardJson failed PluginCardEnvelope validation");
                return;
            }
            wire.append(card_str);
        } else {
            var sym_in: u8[..32] = "BTCUSDT";
            var tf_in: u8[..16] = "1h";
            let s, s_ok = json::as_string(json::member(root, "symbol"));
            if s_ok && s.len > 0 { let _ = kplugin::normalize_symbol(s, sym_in); }
            let tf, tf_ok = json::as_string(json::member(root, "tf"));
            if tf_ok && tf.len > 0 { kplugin::normalize_timeframe(tf, tf_in); }
            var bars: kt_model::OHLCV[>..] = [];
            var src: u8[>..] = [];
            if !ktp_market::hub_fetch_bars(hub, sym_in[..], tf_in[..], 240, -1, bars, src) {
                json_err(resp, 502, "market_unavailable", "Unable to fetch bars");
                return;
            }
            let pine_s, pine_ok = json::as_string(json::member(root, "pineSource"));
            var card = kplugin::PluginCardEnvelope { .. };
            if pine_ok && pine_s.len > 0 {
                var arena = kt_model::IndicatorArena { .. };
                var inst = kt_model::IndicatorInstance { overlay: true, is_script: true, .. };
                var rep = kt_script::BacktestReport { .. };
                var ins: kt_script::PineInputSpec[8] = [kt_script::PineInputSpec { .. }; 8];
                var inc: i64 = 0;
                let diag = kt_script::run_pine_script_sandboxed(pine_s, bars[..], kt_script::PineLimits { .. }, inst, arena, rep, ins, inc);
                if !diag.ok {
                    json_err(resp, 400, "pine_error", diag.message[..]);
                    return;
                }
                var rid: u8[>..] = [];
                format(rid, "kstudio_", now);
                let title_s, title_ok = json::as_string(json::member(root, "title"));
                ktp_analysis::build_backtest_card(sym_in[..], tf_in[..], src[..], if title_ok && title_s.len > 0 { title_s } else { "KStudio Strategy" }, rep, rid[..], now, card);
                var rjson: u8[>..] = [];
                kplugin::encode_trade_recipe_json(card.recipe, rjson);
                let _ = ktp_store::save_recipe(db, rid[..], sym_in[..], tf_in[..], rjson[..], pine_s, now);
            } else {
                var pack = ktp_analysis::AnalysisFactPack { .. };
                if !ktp_analysis::compute_fact_pack(sym_in[..], tf_in[..], src[..], bars[..], pack) {
                    json_err(resp, 500, "analysis_failed", "Insufficient bars");
                    return;
                }
                ktp_analysis::build_ta_card(pack, "trade.chart", now, card);
            }
            let _ = kplugin::encode_card_envelope(card, wire);
        }

        // Allow per-request override of appKey/appSecret/apiPort for multi-workspace & E2E
        var eff_bridge = bridge;
        let ak, ak_ok = json::as_string(json::member(root, "appKey"));
        if ak_ok && ak.len > 0 { kplugin::copy_trunc_str64(eff_bridge.app_key, ak); }
        let asec, asec_ok = json::as_string(json::member(root, "appSecret"));
        if asec_ok && asec.len > 0 { kplugin::copy_trunc_str128(eff_bridge.app_secret, asec); }
        let ap, ap_ok = json::as_i64(json::member(root, "apiPort"));
        if ap_ok && ap > 0 && ap <= 65535 { eff_bridge.api_port = ap as! i32; }

        var kresp: u8[>..] = [];
        let pushed = ktp_kchat::send_card_to_kchat(eff_bridge, target, ch_type, wire[..], kresp);
        var out: u8[>..] = [];
        out.append("{\"ok\":true,\"pushed\":");
        if pushed { out.append("true"); } else { out.append("false"); }
        out.append(",\"kchatResponse\":");
        json::format_string(out, kresp[..]);
        out.append(",\"card\":");
        out.append(wire[..]);
        out.push('}');
        kboot_http::resp_json(resp, 200, out[..]);
        return;
    }

    // POST /v1/events (Async event webhook from KChat plugin broker for slash commands & cashtags)
    if p == "/v1/events" && req.method[..] == "POST" {
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let root, _ = json::parse(req.body[..], nodes, decoded);
        guard root else {
            json_err(resp, 400, "invalid_json", "Expected event payload");
            return;
        }
        let text, t_ok = json::as_string(json::member(root, "text"));
        let target_id, tid_ok = json::as_string(json::member(root, "targetId"));
        let ct_v, ct_ok = json::as_i64(json::member(root, "channelType"));
        let ch_type: i32 = if ct_ok && ktp_alerts::alert_channel_type_valid(ct_v as! i32) { ct_v as! i32 } else { 2 };
        let auto_push, ap_ok = json::as_bool(json::member(root, "autoPush"));
        let should_push = ap_ok && auto_push && tid_ok && target_id.len > 0;

        if !t_ok || text.len == 0 {
            kboot_http::resp_json(resp, 200, "{\"ok\":true,\"handled\":false,\"cards\":[]}");
            return;
        }

        var cards_json: u8[>..] = [];
        cards_json.push('[');
        var card_count: i64 = 0;

        var cmd = kplugin::SlashTradeCmd { .. };
        if kplugin::parse_slash_trade_cmd(text, cmd) {
            if cmd.kind == kplugin::CMD_ALERT {
                let ck = ktp_alerts::parse_cond_kind(cmd.arg1[..]);
                let thr, tok = parse_f64_simple(cmd.arg2[..]);
                if ktp_alerts::alert_cond_valid(ck) && tok {
                    var rule = ktp_alerts::AlertRule {
                        cond_kind: ck,
                        threshold: thr,
                        channel_type: ch_type,
                        active: true,
                        created_at_ms: now,
                        ..
                    };
                    var aid: u8[>..] = []; format(aid, "al_", now);
                    kplugin::copy_trunc_str48(rule.alert_id, aid[..]);
                    kplugin::copy_trunc_str32(rule.symbol, cmd.symbol[..]);
                    kplugin::copy_trunc_str16(rule.timeframe, cmd.timeframe[..]);
                    if tid_ok { kplugin::copy_trunc_str64(rule.channel_id, target_id); }
                    let _ = ktp_store::upsert_alert(db, rule);

                    var card = kplugin::PluginCardEnvelope { .. };
                    ktp_analysis::build_alert_card(rule, thr, "ALERT ARMED", now, card);
                    kplugin::copy_trunc_str96(card.title, str("Alert Created: ", rule.symbol[..], " ", ktp_alerts::cond_kind_label(ck)));
                    var wire: u8[>..] = [];
                    let _ = kplugin::encode_card_envelope(card, wire);
                    cards_json.append(wire[..]);
                    card_count += 1;
                    if should_push {
                        var kr: u8[>..] = [];
                        let _ = ktp_kchat::send_card_to_kchat(bridge, target_id, ch_type, wire[..], kr);
                    }
                }
            } else if cmd.kind == kplugin::CMD_BACKTEST {
                var bars: kt_model::OHLCV[>..] = [];
                var src: u8[>..] = [];
                if ktp_market::hub_fetch_bars(hub, cmd.symbol[..], cmd.timeframe[..], 260, -1, bars, src) {
                    var arena = kt_model::IndicatorArena { .. };
                    var inst = kt_model::IndicatorInstance { overlay: true, is_script: true, .. };
                    var rep = kt_script::BacktestReport { .. };
                    var ins: kt_script::PineInputSpec[8] = [kt_script::PineInputSpec { .. }; 8];
                    var inc: i64 = 0;
                    let diag = kt_script::run_pine_script_sandboxed(DEFAULT_PINE_EMA_CROSS, bars[..], kt_script::PineLimits { .. }, inst, arena, rep, ins, inc);
                    if diag.ok {
                        var rid: u8[>..] = []; format(rid, "pine_", now);
                        var card = kplugin::PluginCardEnvelope { .. };
                        ktp_analysis::build_backtest_card(cmd.symbol[..], cmd.timeframe[..], src[..], "EMA 9/21 Cross", rep, rid[..], now, card);
                        var rjson: u8[>..] = [];
                        kplugin::encode_trade_recipe_json(card.recipe, rjson);
                        let _ = ktp_store::save_recipe(db, rid[..], cmd.symbol[..], cmd.timeframe[..], rjson[..], DEFAULT_PINE_EMA_CROSS, now);
                        var wire: u8[>..] = [];
                        let _ = kplugin::encode_card_envelope(card, wire);
                        cards_json.append(wire[..]);
                        card_count += 1;
                        if should_push {
                            var kr: u8[>..] = [];
                            let _ = ktp_kchat::send_card_to_kchat(bridge, target_id, ch_type, wire[..], kr);
                        }
                    }
                }
            } else if cmd.kind != kplugin::CMD_NONE && cmd.kind != kplugin::CMD_HELP {
                var bars: kt_model::OHLCV[>..] = [];
                var src: u8[>..] = [];
                let qsym = if cmd.kind == kplugin::CMD_SCAN { "BTCUSDT" } else { cmd.symbol[..] };
                if ktp_market::hub_fetch_bars(hub, qsym, cmd.timeframe[..], 240, -1, bars, src) {
                    var pack = ktp_analysis::AnalysisFactPack { .. };
                    if ktp_analysis::compute_fact_pack(qsym, cmd.timeframe[..], src[..], bars[..], pack) {
                        let ctype = if cmd.kind == kplugin::CMD_CHART { "trade.chart" }
                                    else if cmd.kind == kplugin::CMD_QUOTE { "trade.quote" }
                                    else if cmd.kind == kplugin::CMD_ANALYZE { "trade.ai" }
                                    else { "trade.ta" };
                        var card = kplugin::PluginCardEnvelope { .. };
                        ktp_analysis::build_ta_card(pack, ctype, now, card);
                        var wire: u8[>..] = [];
                        let _ = kplugin::encode_card_envelope(card, wire);
                        cards_json.append(wire[..]);
                        card_count += 1;
                        if should_push {
                            var kr: u8[>..] = [];
                            let _ = ktp_kchat::send_card_to_kchat(bridge, target_id, ch_type, wire[..], kr);
                        }
                    }
                }
            }
        } else {
            var tags = kplugin::CashtagList { .. };
            let tc = kplugin::extract_cashtags(text, tags);
            for i in 0..tc {
                var bars: kt_model::OHLCV[>..] = [];
                var src: u8[>..] = [];
                if ktp_market::hub_fetch_bars(hub, tags.symbols[i][..], "1h", 120, -1, bars, src) {
                    var pack = ktp_analysis::AnalysisFactPack { .. };
                    if ktp_analysis::compute_fact_pack(tags.symbols[i][..], "1h", src[..], bars[..], pack) {
                        var card = kplugin::PluginCardEnvelope { .. };
                        ktp_analysis::build_ta_card(pack, "trade.quote", now, card);
                        var wire: u8[>..] = [];
                        let _ = kplugin::encode_card_envelope(card, wire);
                        if card_count > 0 { cards_json.push(','); }
                        cards_json.append(wire[..]);
                        card_count += 1;
                        if should_push {
                            var kr: u8[>..] = [];
                            let _ = ktp_kchat::send_card_to_kchat(bridge, target_id, ch_type, wire[..], kr);
                        }
                    }
                }
            }
        }

        cards_json.push(']');
        var out: u8[>..] = [];
        out.append("{\"ok\":true,\"handled\":");
        if card_count > 0 { out.append("true"); } else { out.append("false"); }
        out.append(",\"cards\":");
        out.append(cards_json[..]);
        out.push('}');
        kboot_http::resp_json(resp, 200, out[..]);
        return;
    }

    // GET /v1/orderflow?symbol=BTCUSDT  (real L2 order book, spread, OBI, liquidity walls & tape delta)
    if p == "/v1/orderflow" && (req.method[..] == "GET" || req.method[..] == "POST") {
        var sym: u8[>..] = []; let _ = kboot_http::req_query(req, "symbol", sym);
        var norm_s: u8[..32] = "";
        if !kplugin::normalize_symbol(if sym.len > 0 { sym[..] } else { "BTCUSDT" }, norm_s) {
            kplugin::copy_trunc_str32(norm_s, "BTCUSDT");
        }
        var ob = kt_orderflow::OrderBookL2 { .. };
        var ob_src: u8[>..] = [];
        var err: u8[>..] = [];
        if !kt_data::fetch_live_orderbook(norm_s[..], ob, ob_src, err) {
            json_err(resp, 502, "orderflow_unavailable", if err.len > 0 { err[..] } else { "Unable to fetch L2 orderbook" });
            return;
        }
        var trades: kt_model::AggTrade[>..] = [];
        var tr_src: u8[>..] = [];
        var tr_err: u8[>..] = [];
        let _ = kt_data::fetch_live_trades(norm_s[..], trades, tr_src, tr_err);
        var buy_vol: f64 = 0.0;
        var sell_vol: f64 = 0.0;
        for tr in trades {
            if tr.is_buyer_maker { sell_vol += tr.qty; } else { buy_vol += tr.qty; }
        }
        var walls: kt_orderflow::LiquidityWall[>..] = [];
        let _ = kt_orderflow::ob_detect_walls(ob, 2.5, walls);

        var out: u8[>..] = [];
        out.append("{\"ok\":true,\"symbol\":");
        json::format_string(out, norm_s[..]);
        out.append(",\"source\":");
        json::format_string(out, ob_src[..]);
        out.append(",\"updateId\":"); format(out, ob.last_update_id);
        out.append(",\"bestBid\":"); kt_format::format_fixed(out, kt_orderflow::ob_best_bid(ob), 4);
        out.append(",\"bestAsk\":"); kt_format::format_fixed(out, kt_orderflow::ob_best_ask(ob), 4);
        out.append(",\"spreadBps\":"); kt_format::format_fixed(out, kt_orderflow::ob_spread_bps(ob), 3);
        out.append(",\"weightedMid\":"); kt_format::format_fixed(out, kt_orderflow::ob_weighted_mid(ob), 4);
        out.append(",\"imbalanceTop10\":"); kt_format::format_fixed(out, kt_orderflow::ob_imbalance(ob, 10), 4);
        out.append(",\"bidLevels\":"); format(out, ob.bid_count);
        out.append(",\"askLevels\":"); format(out, ob.ask_count);
        out.append(",\"tapeCount\":"); format(out, trades.len);
        out.append(",\"tapeBuyVol\":"); kt_format::format_fixed(out, buy_vol, 4);
        out.append(",\"tapeSellVol\":"); kt_format::format_fixed(out, sell_vol, 4);
        out.append(",\"tapeDelta\":"); kt_format::format_fixed(out, buy_vol - sell_vol, 4);
        out.append(",\"walls\":[");
        let wc = min(walls.len, 12);
        for i in 0..wc {
            if i > 0 { out.push(','); }
            out.append("{\"side\":");
            json::format_string(out, if walls[i].is_bid { "bid" } else { "ask" });
            out.append(",\"price\":"); kt_format::format_fixed(out, walls[i].price, 4);
            out.append(",\"qty\":"); kt_format::format_fixed(out, walls[i].qty, 4);
            out.append(",\"ratio\":"); kt_format::format_fixed(out, walls[i].ratio, 2);
            out.push('}');
        }
        out.append("]}");
        kboot_http::resp_json(resp, 200, out[..]);
        return;
    }

    // GET /v1/derivatives?symbol=BTC-PERP  (live Funding Rate, Open Interest, Mark/Oracle Basis)
    if p == "/v1/derivatives" && (req.method[..] == "GET" || req.method[..] == "POST") {
        var sym: u8[>..] = []; let _ = kboot_http::req_query(req, "symbol", sym);
        let qsym: const u8[:] = if sym.len > 0 { sym[..] } else { "BTC-PERP" };
        var snap = kt_model::DerivativePoint { .. };
        var hist: kt_model::DerivativePoint[>..] = [];
        var src: u8[>..] = [];
        var err: u8[>..] = [];
        if !kt_data::fetch_derivatives_snapshot(qsym, snap, hist, src, err) {
            json_err(resp, 502, "derivatives_unavailable", if err.len > 0 { err[..] } else { "Unable to fetch derivatives snapshot" });
            return;
        }
        var out: u8[>..] = [];
        out.append("{\"ok\":true,\"symbol\":");
        json::format_string(out, qsym);
        out.append(",\"source\":");
        json::format_string(out, src[..]);
        out.append(",\"fundingRate\":"); kt_format::format_fixed(out, snap.funding_rate, 8);
        out.append(",\"openInterest\":"); kt_format::format_fixed(out, snap.open_interest, 4);
        out.append(",\"markPrice\":"); kt_format::format_fixed(out, snap.mark_price, 4);
        out.append(",\"oraclePrice\":"); kt_format::format_fixed(out, snap.oracle_price, 4);
        out.append(",\"basisBps\":"); kt_format::format_fixed(out, snap.basis_bps, 3);
        out.append(",\"historyCount\":"); format(out, hist.len);
        out.push('}');
        kboot_http::resp_json(resp, 200, out[..]);
        return;
    }

    // GET /v1/filings?symbol=NVDA  (official SEC EDGAR 10-K / 10-Q / 8-K filings as TimelineMarks)
    if p == "/v1/filings" && req.method[..] == "GET" {
        var sym: u8[>..] = []; let _ = kboot_http::req_query(req, "symbol", sym);
        let qsym: const u8[:] = if sym.len > 0 { sym[..] } else { "NVDA" };
        var marks: kt_model::TimelineMark[>..] = [];
        var err: u8[>..] = [];
        if !kt_data::fetch_sec_edgar_filings(qsym, 16, marks, err) {
            json_err(resp, 502, "filings_unavailable", if err.len > 0 { err[..] } else { "Unable to fetch SEC filings" });
            return;
        }
        var out: u8[>..] = [];
        out.append("{\"ok\":true,\"symbol\":");
        json::format_string(out, qsym);
        out.append(",\"filings\":[");
        for i in 0..marks.len {
            if i > 0 { out.push(','); }
            out.append("{\"timeMs\":"); format(out, marks[i].time);
            out.append(",\"form\":"); json::format_string(out, marks[i].label[..]);
            out.append(",\"title\":"); json::format_string(out, marks[i].title[..]);
            out.append(",\"detail\":"); json::format_string(out, marks[i].detail[..]);
            out.push('}');
        }
        out.append("]}");
        kboot_http::resp_json(resp, 200, out[..]);
        return;
    }

    // POST /v1/backtest/institutional  (Pine v2 friction simulator + optional WFO & Monte Carlo)
    if p == "/v1/backtest/institutional" && req.method[..] == "POST" {
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let root, _ = json::parse(req.body[..], nodes, decoded);
        guard root else {
            json_err(resp, 400, "invalid_json", "Expected JSON body");
            return;
        }
        var sym_in: u8[..32] = "BTCUSDT";
        var tf_in: u8[..16] = "1h";
        var live_ov: i32 = -1;
        let s, s_ok = json::as_string(json::member(root, "symbol"));
        if s_ok && s.len > 0 { let _ = kplugin::normalize_symbol(s, sym_in); }
        let t, t_ok = json::as_string(json::member(root, "tf"));
        if t_ok && t.len > 0 { kplugin::normalize_timeframe(t, tf_in); }
        let lv, lv_ok = json::as_bool(json::member(root, "live"));
        if lv_ok { live_ov = if lv { 1 } else { 0 }; }

        let sc_s, sc_ok = json::as_string(json::member(root, "script"));
        let script_src = if sc_ok && sc_s.len > 0 { sc_s } else { DEFAULT_PINE_V2_INSTITUTIONAL };

        var cfg = kt_backtest::BacktestConfig {
            initial_capital: 10000.0,
            taker_fee_bps: 5.0,
            maker_fee_bps: 2.0,
            slippage_bps: 3.0,
            spread_bps: 1.0,
            funding_bps_8h: 1.0,
            leverage: 1.0,
            risk_per_trade_bps: 100,
            ..
        };
        let ic_v, ic_ok = json::as_f64(json::member(root, "initialCapital"));
        if ic_ok && ic_v >= 100.0 { cfg.initial_capital = ic_v; }
        let tfee_v, tfee_ok = json::as_f64(json::member(root, "feeBps"));
        if tfee_ok && tfee_v >= 0.0 { cfg.taker_fee_bps = tfee_v; }
        let slp_v, slp_ok = json::as_f64(json::member(root, "slippageBps"));
        if slp_ok && slp_v >= 0.0 { cfg.slippage_bps = slp_v; }
        let lev_v, lev_ok = json::as_f64(json::member(root, "leverage"));
        if lev_ok && lev_v >= 1.0 { cfg.leverage = lev_v; }
        let rb_v, rb_ok = json::as_i64(json::member(root, "riskBps"));
        if rb_ok && rb_v >= 0 { cfg.risk_per_trade_bps = rb_v; }

        var run_wfo = true;
        let wf_v, wf_ok = json::as_bool(json::member(root, "runWfo"));
        if wf_ok { run_wfo = wf_v; }
        var run_mc = true;
        let mc_v, mc_ok = json::as_bool(json::member(root, "runMc"));
        if mc_ok { run_mc = mc_v; }

        var bars: kt_model::OHLCV[>..] = [];
        var src: u8[>..] = [];
        if !ktp_market::hub_fetch_bars(hub, sym_in[..], tf_in[..], 360, live_ov, bars, src) {
            json_err(resp, 502, "market_unavailable", "Unable to fetch bars");
            return;
        }

        var arena = kt_model::IndicatorArena { .. };
        var inst = kt_model::IndicatorInstance { overlay: true, is_script: true, .. };
        var an = kt_backtest::BacktestAnalytics { .. };
        var ins: kt_script::PineInputSpec[8] = [kt_script::PineInputSpec { .. }; 8];
        var inc: i64 = 0;
        let diag = kt_script::run_pine_strategy_institutional(
            script_src, bars[..], cfg, kt_script::PineLimits { .. }, inst, arena, an, ins, inc
        );
        if !diag.ok {
            var eout: u8[>..] = [];
            eout.append("{\"ok\":false,\"code\":\"pine_error\",\"line\":");
            format(eout, diag.line_num);
            eout.append(",\"error\":");
            json::format_string(eout, diag.message[..]);
            eout.push('}');
            kboot_http::resp_json(resp, 400, eout[..]);
            return;
        }

        var out: u8[>..] = [];
        out.append("{\"ok\":true,\"symbol\":"); json::format_string(out, sym_in[..]);
        out.append(",\"tf\":"); json::format_string(out, tf_in[..]);
        out.append(",\"source\":"); json::format_string(out, src[..]);
        out.append(",\"analytics\":{\"totalTrades\":"); format(out, an.total_trades);
        out.append(",\"wins\":"); format(out, an.wins);
        out.append(",\"losses\":"); format(out, an.losses);
        out.append(",\"winRatePct\":"); kt_format::format_fixed(out, an.win_rate_pct, 2);
        out.append(",\"netPnlPct\":"); kt_format::format_fixed(out, an.net_pnl_pct, 2);
        out.append(",\"maxDrawdownPct\":"); kt_format::format_fixed(out, an.max_drawdown_pct, 2);
        out.append(",\"profitFactor\":"); kt_format::format_fixed(out, an.profit_factor, 3);
        out.append(",\"finalEquity\":"); kt_format::format_fixed(out, an.final_equity, 2);
        out.append(",\"sharpeRatio\":"); kt_format::format_fixed(out, an.sharpe_ratio, 3);
        out.append(",\"sortinoRatio\":"); kt_format::format_fixed(out, an.sortino_ratio, 3);
        out.append(",\"calmarRatio\":"); kt_format::format_fixed(out, an.calmar_ratio, 3);
        out.append(",\"sqn\":"); kt_format::format_fixed(out, an.sqn, 3);
        out.append(",\"expectancy\":"); kt_format::format_fixed(out, an.expectancy, 2);
        out.append(",\"payoffRatio\":"); kt_format::format_fixed(out, an.payoff_ratio, 3);
        out.append(",\"totalFees\":"); kt_format::format_fixed(out, an.total_fees, 2);
        out.append(",\"totalFunding\":"); kt_format::format_fixed(out, an.total_funding, 2);
        out.append(",\"maxConsecLoss\":"); format(out, an.max_consec_loss);
        out.append(",\"avgMaePct\":"); kt_format::format_fixed(out, an.avg_mae_pct, 3);
        out.append(",\"avgMfePct\":"); kt_format::format_fixed(out, an.avg_mfe_pct, 3);
        out.append(",\"exposurePct\":"); kt_format::format_fixed(out, an.exposure_pct, 2);
        out.append(",\"haltedByRisk\":"); out.append(if an.halted_by_risk { "true" } else { "false" });
        out.push('}');

        if run_wfo {
            var fasts: i64[>..] = [5, 9, 13];
            var slows: i64[>..] = [18, 25, 35];
            var wfo = kt_backtest::WalkForwardReport { .. };
            kt_backtest::run_ema_walk_forward(bars[..], 3, 70, fasts[..], slows[..], cfg, wfo);
            out.append(",\"walkForward\":{\"foldCount\":"); format(out, wfo.folds.len);
            out.append(",\"oosNetPnlPct\":"); kt_format::format_fixed(out, wfo.oos_net_pnl_pct, 2);
            out.append(",\"oosMaxDrawdownPct\":"); kt_format::format_fixed(out, wfo.oos_max_dd_pct, 2);
            out.append(",\"oosTrades\":"); format(out, wfo.oos_trades);
            out.append(",\"wfeRatio\":"); kt_format::format_fixed(out, wfo.wfe_ratio, 3);
            out.push('}');
        }
        if run_mc {
            let mc = kt_backtest::run_monte_carlo_trades(an.trades[..], cfg.initial_capital, 200, 25.0, 42);
            out.append(",\"monteCarlo\":{\"runs\":"); format(out, mc.runs);
            out.append(",\"tradeCount\":"); format(out, mc.trade_count);
            out.append(",\"ddP50Pct\":"); kt_format::format_fixed(out, mc.dd_p50_pct, 2);
            out.append(",\"ddP95Pct\":"); kt_format::format_fixed(out, mc.dd_p95_pct, 2);
            out.append(",\"ddP99Pct\":"); kt_format::format_fixed(out, mc.dd_p99_pct, 2);
            out.append(",\"pnlP05Pct\":"); kt_format::format_fixed(out, mc.pnl_p05_pct, 2);
            out.append(",\"pnlP50Pct\":"); kt_format::format_fixed(out, mc.pnl_p50_pct, 2);
            out.append(",\"pnlP95Pct\":"); kt_format::format_fixed(out, mc.pnl_p95_pct, 2);
            out.append(",\"ruinProbPct\":"); kt_format::format_fixed(out, mc.ruin_prob_pct, 2);
            out.push('}');
        }
        out.push('}');
        kboot_http::resp_json(resp, 200, out[..]);
        return;
    }

    // POST /v1/risk/position-size  (Formally verified fixed-risk position sizer, liquidation & circuit breaker)
    if p == "/v1/risk/position-size" && req.method[..] == "POST" {
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let root, _ = json::parse(req.body[..], nodes, decoded);
        guard root else {
            json_err(resp, 400, "invalid_json", "Expected JSON body");
            return;
        }
        var equity: f64 = 10000.0;
        let eq_v, eq_ok = json::as_f64(json::member(root, "equity"));
        if eq_ok { equity = eq_v; }
        var risk_bps: i64 = 100;
        let rb_v, rb_ok = json::as_i64(json::member(root, "riskBps"));
        if rb_ok { risk_bps = rb_v; }
        let entry_v, entry_ok = json::as_f64(json::member(root, "entry"));
        let stop_v, stop_ok = json::as_f64(json::member(root, "stop"));
        if !entry_ok || !stop_ok {
            json_err(resp, 400, "missing_params", "Required numeric fields: entry, stop");
            return;
        }
        var tp_v: f64 = 0.0;
        let t_v, t_ok = json::as_f64(json::member(root, "tp"));
        if t_ok { tp_v = t_v; }
        var lev_v: f64 = 1.0;
        let lv, lv_ok = json::as_f64(json::member(root, "leverage"));
        if lv_ok { lev_v = lv; }
        var mmr_v: f64 = 0.005;
        let mv, mv_ok = json::as_f64(json::member(root, "maintMarginRate"));
        if mv_ok { mmr_v = mv; }
        var is_long = true;
        let sd_s, sd_ok = json::as_string(json::member(root, "side"));
        if sd_ok && (sd_s == "short" || sd_s == "SHORT" || sd_s == "sell") { is_long = false; }

        var d_loss: i64 = 0;
        let dl_v, dl_ok = json::as_i64(json::member(root, "dailyLossBps"));
        if dl_ok { d_loss = dl_v; }
        var c_dd: i64 = 0;
        let cd_v, cd_ok = json::as_i64(json::member(root, "curDrawdownBps"));
        if cd_ok { c_dd = cd_v; }
        var o_risk: i64 = 0;
        let or_v, or_ok = json::as_i64(json::member(root, "openRiskBps"));
        if or_ok { o_risk = or_v; }

        let cb_ok = kt_risk::circuit_breaker_allow(d_loss, 300, c_dd, 1000, o_risk, 500);
        let plan = kt_risk::compute_fixed_risk_size(equity, risk_bps, entry_v, stop_v, tp_v, lev_v, mmr_v, is_long);
        let final_allowed = cb_ok && plan.allowed;

        var out: u8[>..] = [];
        out.append("{\"ok\":true,\"allowed\":"); out.append(if final_allowed { "true" } else { "false" });
        out.append(",\"circuitBreakerAllowed\":"); out.append(if cb_ok { "true" } else { "false" });
        out.append(",\"side\":"); json::format_string(out, if is_long { "long" } else { "short" });
        out.append(",\"qty\":"); kt_format::format_fixed(out, plan.qty, 6);
        out.append(",\"notional\":"); kt_format::format_fixed(out, plan.notional, 2);
        out.append(",\"marginRequired\":"); kt_format::format_fixed(out, plan.margin_required, 2);
        out.append(",\"riskAmount\":"); kt_format::format_fixed(out, plan.risk_amount, 2);
        out.append(",\"stopDistance\":"); kt_format::format_fixed(out, plan.stop_distance, 4);
        out.append(",\"rrRatio\":"); kt_format::format_fixed(out, plan.rr_ratio, 3);
        out.append(",\"liqPrice\":"); kt_format::format_fixed(out, plan.liq_price, 4);
        out.append(",\"effectiveLev\":"); kt_format::format_fixed(out, plan.effective_lev, 3);
        out.append(",\"rejectReason\":");
        if !cb_ok { json::format_string(out, "circuit_breaker_tripped"); }
        else { json::format_string(out, plan.reject_reason[..]); }
        out.push('}');
        kboot_http::resp_json(resp, 200, out[..]);
        return;
    }

    // POST /v1/risk/portfolio  (Multi-asset Pearson correlation matrix, Beta, Historical VaR/CVaR)
    if p == "/v1/risk/portfolio" && (req.method[..] == "POST" || req.method[..] == "GET") {
        var syms: u8[..32][>..] = [];
        var wts: f64[>..] = [];
        var tf_in: u8[..16] = "1h";
        var live_ov: i32 = -1;

        if req.method[..] == "POST" && req.body.len > 0 {
            var nodes: json::Node[>..] = [];
            var decoded: u8[>..] = [];
            let root, _ = json::parse(req.body[..], nodes, decoded);
            if root {
                let t, t_ok = json::as_string(json::member(root, "tf"));
                if t_ok && t.len > 0 { kplugin::normalize_timeframe(t, tf_in); }
                let lv, lv_ok = json::as_bool(json::member(root, "live"));
                if lv_ok { live_ov = if lv { 1 } else { 0 }; }
                let sa = json::member(root, "symbols");
                if sa {
                    var sn = sa.first;
                    while sn && syms.len < 8 {
                        let sv, sok = json::as_string(sn);
                        if sok && sv.len > 0 {
                            var ns: u8[..32] = "";
                            if !kplugin::normalize_symbol(sv, ns) { kplugin::copy_trunc_str32(ns, sv); }
                            syms.push(ns);
                        }
                        sn .= sn.next;
                    }
                }
                let wa = json::member(root, "weights");
                if wa {
                    var wn = wa.first;
                    while wn && wts.len < 8 {
                        let wv, wok = json::as_f64(wn);
                        if wok { wts.push(wv); }
                        wn .= wn.next;
                    }
                }
            }
        }
        if syms.len == 0 {
            var s0: u8[..32] = "BTCUSDT";
            var s1: u8[..32] = "ETHUSDT";
            var s2: u8[..32] = "NVDA";
            syms.push(s0); syms.push(s1); syms.push(s2);
        }
        while wts.len < syms.len {
            wts.push(1.0 / syms.len);
        }

        var flat: f64[>..] = [];
        var offs: i64[>..] = [];
        var lens: i64[>..] = [];
        for i in 0..syms.len {
            var bars: kt_model::OHLCV[>..] = [];
            var src: u8[>..] = [];
            if !ktp_market::hub_fetch_bars(hub, syms[i][..], tf_in[..], 240, live_ov, bars, src) {
                kt_data::generate_fixture_bars(syms[i][..], tf_in[..], 240, bars);
            }
            var ret: f64[>..] = [];
            kt_risk::compute_returns_from_bars(bars[..], ret);
            offs.push(flat.len);
            lens.push(ret.len);
            for v in ret { flat.push(v); }
        }

        var pr = kt_risk::PortfolioRiskReport { .. };
        kt_risk::compute_portfolio_risk(flat[..], offs[..], lens[..], wts[..], 0, 365.0, pr);

        var out: u8[>..] = [];
        out.append("{\"ok\":true,\"tf\":"); json::format_string(out, tf_in[..]);
        out.append(",\"symbols\":[");
        for i in 0..syms.len {
            if i > 0 { out.push(','); }
            json::format_string(out, syms[i][..]);
        }
        out.append("],\"assetCount\":"); format(out, pr.asset_count);
        out.append(",\"sampleLen\":"); format(out, pr.sample_len);
        out.append(",\"var95Pct\":"); kt_format::format_fixed(out, pr.var_95_pct, 3);
        out.append(",\"cvar95Pct\":"); kt_format::format_fixed(out, pr.cvar_95_pct, 3);
        out.append(",\"var99Pct\":"); kt_format::format_fixed(out, pr.var_99_pct, 3);
        out.append(",\"cvar99Pct\":"); kt_format::format_fixed(out, pr.cvar_99_pct, 3);
        out.append(",\"annVolPct\":"); kt_format::format_fixed(out, pr.ann_vol_pct, 2);
        out.append(",\"maxPairCorr\":"); kt_format::format_fixed(out, pr.max_pair_corr, 4);
        out.append(",\"avgPairCorr\":"); kt_format::format_fixed(out, pr.avg_pair_corr, 4);
        out.append(",\"betas\":[");
        for i in 0..pr.betas.len {
            if i > 0 { out.push(','); }
            kt_format::format_fixed(out, pr.betas[i], 4);
        }
        out.append("],\"corrMatrix\":[");
        for i in 0..pr.corr_matrix.len {
            if i > 0 { out.push(','); }
            kt_format::format_fixed(out, pr.corr_matrix[i], 4);
        }
        out.append("]}");
        kboot_http::resp_json(resp, 200, out[..]);
        return;
    }

    // POST /v1/screener/scan  (Cross-market multi-factor screener + 5-TF MTF confluence)
    if p == "/v1/screener/scan" && (req.method[..] == "POST" || req.method[..] == "GET") {
        var syms: u8[..32][>..] = [];
        var tf_in: u8[..16] = "1h";
        var live_ov: i32 = -1;
        var flt = kt_screen::ScanFilter { .. };

        if req.method[..] == "POST" && req.body.len > 0 {
            var nodes: json::Node[>..] = [];
            var decoded: u8[>..] = [];
            let root, _ = json::parse(req.body[..], nodes, decoded);
            if root {
                let t, tok = json::as_string(json::member(root, "tf"));
                if tok && t.len > 0 { kplugin::normalize_timeframe(t, tf_in); }
                let lv, lvok = json::as_bool(json::member(root, "live"));
                if lvok { live_ov = if lv { 1 } else { 0 }; }
                let mr, mrok = json::as_f64(json::member(root, "minRsi")); if mrok { flt.min_rsi = mr; }
                let xr, xrok = json::as_f64(json::member(root, "maxRsi")); if xrok { flt.max_rsi = xr; }
                let rv, rvok = json::as_f64(json::member(root, "minRvol")); if rvok { flt.min_rvol = rv; }
                let sq, sqok = json::as_bool(json::member(root, "onlySqueeze")); if sqok { flt.only_squeeze = sq; }
                let sa = json::member(root, "symbols");
                if sa {
                    var sn = sa.first;
                    while sn && syms.len < 16 {
                        let sv, sok = json::as_string(sn);
                        if sok && sv.len > 0 {
                            var ns: u8[..32] = "";
                            if !kplugin::normalize_symbol(sv, ns) { kplugin::copy_trunc_str32(ns, sv); }
                            syms.push(ns);
                        }
                        sn .= sn.next;
                    }
                }
            }
        }
        if syms.len == 0 {
            let defs: (const u8[:])[6] = ["BTCUSDT", "ETHUSDT", "SOLUSDT", "BNBUSDT", "NVDA", "SPY"];
            for d in defs {
                var ns: u8[..32] = "";
                ns.append(d);
                syms.push(ns);
            }
        }

        var rows: kt_screen::ScanResultRow[>..] = [];
        for i in 0..syms.len {
            var bars: kt_model::OHLCV[>..] = [];
            var src: u8[>..] = [];
            if !ktp_market::hub_fetch_bars(hub, syms[i][..], tf_in[..], 240, live_ov, bars, src) {
                kt_data::generate_fixture_bars(syms[i][..], tf_in[..], 240, bars);
            }
            let row, ok = kt_screen::scan_symbol_bars(syms[i][..], tf_in[..], bars[..], 0.0, flt);
            if ok { rows.push(row); }
        }
        kt_screen::sort_scan_rows(rows);

        var out: u8[>..] = [];
        out.append("{\"ok\":true,\"tf\":"); json::format_string(out, tf_in[..]);
        out.append(",\"count\":"); format(out, rows.len);
        out.append(",\"results\":[");
        for i in 0..rows.len {
            if i > 0 { out.push(','); }
            let r = rows[i];
            out.append("{\"symbol\":"); json::format_string(out, r.symbol[..]);
            out.append(",\"lastClose\":"); kt_format::format_fixed(out, r.last_close, 4);
            out.append(",\"change24Pct\":"); kt_format::format_fixed(out, r.change_24_pct, 2);
            out.append(",\"rsi14\":"); kt_format::format_fixed(out, r.rsi_14, 2);
            out.append(",\"rvol\":"); kt_format::format_fixed(out, r.rvol, 2);
            out.append(",\"pocDistPct\":"); kt_format::format_fixed(out, r.poc_dist_pct, 2);
            out.append(",\"bbWidthPct\":"); kt_format::format_fixed(out, r.bb_width_pct, 2);
            out.append(",\"isSqueeze\":"); out.append(if r.is_squeeze { "true" } else { "false" });
            out.append(",\"mtfScore\":"); format(out, r.mtf_score);
            out.append(",\"mtfDirs\":[");
            for k in 0..5 {
                if k > 0 { out.push(','); }
                format(out, r.mtf_dirs[k]);
            }
            out.append("],\"compositeScore\":"); kt_format::format_fixed(out, r.composite_score, 2);
            out.append(",\"signal\":"); json::format_string(out, r.signal_label[..]);
            out.push('}');
        }
        out.append("]}");
        kboot_http::resp_json(resp, 200, out[..]);
        return;
    }

    // GET /v1/market/spread?expr=ETHUSDT/BTCUSDT&tf=1h&limit=120&live=0|1
    if p == "/v1/market/spread" && req.method[..] == "GET" {
        var expr: u8[>..] = []; let _ = kboot_http::req_query(req, "expr", expr);
        var tf_q: u8[>..] = []; let _ = kboot_http::req_query(req, "tf", tf_q);
        var lim_q: u8[>..] = []; let _ = kboot_http::req_query(req, "limit", lim_q);
        var live_q: u8[>..] = []; let _ = kboot_http::req_query(req, "live", live_q);
        let q_expr: const u8[:] = if expr.len > 0 { expr[..] } else { "ETHUSDT/BTCUSDT" };
        let fspec = kt_model::parse_formula_expr(q_expr);
        if !fspec.valid {
            json_err(resp, 400, "invalid_formula", "Expected binary spread/ratio formula such as ETHUSDT/BTCUSDT or NVDA/SPY");
            return;
        }
        var tf_in: u8[..16] = "1h";
        if tf_q.len > 0 { kplugin::normalize_timeframe(tf_q[..], tf_in); }
        let lim = clamp(ktp_kchat::parse_i64_simple(lim_q[..], 120), 20, 500);
        let live_ov = parse_live_flag(live_q[..]);

        var ba: kt_model::OHLCV[>..] = [];
        var bb: kt_model::OHLCV[>..] = [];
        var sa: u8[>..] = [];
        var sb: u8[>..] = [];
        if !ktp_market::hub_fetch_bars(hub, fspec.lhs[..], tf_in[..], lim, live_ov, ba, sa) ||
           !ktp_market::hub_fetch_bars(hub, fspec.rhs[..], tf_in[..], lim, live_ov, bb, sb) {
            json_err(resp, 502, "spread_unavailable", "Unable to fetch one or both formula legs");
            return;
        }
        var synth: kt_model::OHLCV[>..] = [];
        kt_model::synthesize_formula_bars(ba[..], bb[..], fspec.op, synth);
        let last_c = if synth.len > 0 { synth[synth.len - 1].close } else { 0.0 };
        let first_c = if synth.len > 0 { synth[0].close } else { 0.0 };
        let chg_pct = if abs(first_c) > 1e-12 { ((last_c - first_c) / abs(first_c)) * 100.0 } else { 0.0 };

        var out: u8[>..] = [];
        out.append("{\"ok\":true,\"formula\":"); json::format_string(out, fspec.display[..]);
        out.append(",\"lhs\":"); json::format_string(out, fspec.lhs[..]);
        out.append(",\"rhs\":"); json::format_string(out, fspec.rhs[..]);
        out.append(",\"tf\":"); json::format_string(out, tf_in[..]);
        out.append(",\"lhsSource\":"); json::format_string(out, sa[..]);
        out.append(",\"rhsSource\":"); json::format_string(out, sb[..]);
        out.append(",\"count\":"); format(out, synth.len);
        out.append(",\"lastClose\":"); kt_format::format_fixed(out, last_c, 6);
        out.append(",\"changePct\":"); kt_format::format_fixed(out, chg_pct, 2);
        out.append(",\"bars\":[");
        let tail_start = max(0, synth.len - 60);
        for i in tail_start..synth.len {
            if i > tail_start { out.push(','); }
            out.append("{\"t\":"); format(out, synth[i].time);
            out.append(",\"o\":"); kt_format::format_fixed(out, synth[i].open, 6);
            out.append(",\"h\":"); kt_format::format_fixed(out, synth[i].high, 6);
            out.append(",\"l\":"); kt_format::format_fixed(out, synth[i].low, 6);
            out.append(",\"c\":"); kt_format::format_fixed(out, synth[i].close, 6);
            out.push('}');
        }
        out.append("]}");
        kboot_http::resp_json(resp, 200, out[..]);
        return;
    }

    // GET /v1/paper/account | GET /v1/paper/journal | POST /v1/paper/order (Atomic Paper OMS)
    if (p == "/v1/paper/account" || p == "/v1/paper/journal") && req.method[..] == "GET" {
        var ppath: u8[>..] = [];
        if !env("KTRADE_PAPER_PATH", ppath) || ppath.len == 0 {
            if !kt_store::default_journal_path(ppath) { ppath.append("/tmp/ktrade_paper_account.json"); }
        }
        var acc = kt_exec::PaperAccount { .. };
        if !kt_store::load_paper_account_file(ppath[..], acc) {
            kt_exec::oms_reset_account(acc, 10000.0);
        }
        var jout: u8[>..] = [];
        kt_store::serialize_paper_account_json(acc, jout);
        var out: u8[>..] = [];
        out.append("{\"ok\":true,\"equityUsd\":"); kt_format::format_fixed(out, kt_exec::oms_equity_usd(acc), 2);
        out.append(",\"account\":"); out.append(jout[..]);
        out.push('}');
        kboot_http::resp_json(resp, 200, out[..]);
        return;
    }

    if p == "/v1/paper/order" && req.method[..] == "POST" {
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let root, _ = json::parse(req.body[..], nodes, decoded);
        guard root else {
            json_err(resp, 400, "invalid_json", "Expected JSON body");
            return;
        }
        var ppath: u8[>..] = [];
        if !env("KTRADE_PAPER_PATH", ppath) || ppath.len == 0 {
            if !kt_store::default_journal_path(ppath) { ppath.append("/tmp/ktrade_paper_account.json"); }
        }
        var acc = kt_exec::PaperAccount { .. };
        if !kt_store::load_paper_account_file(ppath[..], acc) {
            kt_exec::oms_reset_account(acc, 10000.0);
        }

        let act_s, act_ok = json::as_string(json::member(root, "action"));
        let act: const u8[:] = if act_ok && act_s.len > 0 { act_s } else { "bracket" };
        var sym_in: u8[..32] = "BTCUSDT";
        var tf_in: u8[..16] = "1h";
        let s, sok = json::as_string(json::member(root, "symbol"));
        if sok && s.len > 0 { let _ = kplugin::normalize_symbol(s, sym_in); }
        let t, tok = json::as_string(json::member(root, "tf"));
        if tok && t.len > 0 { kplugin::normalize_timeframe(t, tf_in); }

        var ok_act = false;
        var oid: i64 = 0;
        if act == "reset" {
            let cap, cap_ok = json::as_f64(json::member(root, "initialCapital"));
            kt_exec::oms_reset_account(acc, if cap_ok && cap >= 100.0 { cap } else { 10000.0 });
            ok_act = true;
        } else if act == "cancel" {
            let id_v, id_ok = json::as_i64(json::member(root, "orderId"));
            if id_ok { ok_act = kt_exec::oms_cancel_order(acc, id_v); }
        } else if act == "modify" {
            let id_v, id_ok = json::as_i64(json::member(root, "orderId"));
            let px_v, px_ok = json::as_f64(json::member(root, "price"));
            if id_ok && px_ok { ok_act = kt_exec::oms_modify_order_price(acc, id_v, px_v); }
        } else if act == "close" {
            let px_v, px_ok = json::as_f64(json::member(root, "price"));
            var close_px = if px_ok && px_v > 0.0 { px_v } else { 0.0 };
            if close_px <= 0.0 {
                var bars: kt_model::OHLCV[>..] = []; var src: u8[>..] = [];
                if ktp_market::hub_fetch_bars(hub, sym_in[..], tf_in[..], 30, -1, bars, src) && bars.len > 0 {
                    close_px = bars[bars.len - 1].close;
                }
            }
            if close_px > 0.0 {
                ok_act = kt_exec::oms_close_position_market(acc, sym_in[..], tf_in[..], close_px, 0, now, "MANUAL");
            }
        } else {
            var is_long = true;
            let sd_s, sd_ok = json::as_string(json::member(root, "side"));
            if sd_ok && (sd_s == "sell" || sd_s == "short" || sd_s == "SELL" || sd_s == "SHORT") { is_long = false; }
            let ep_v, ep_ok = json::as_f64(json::member(root, "entry"));
            var entry_px = if ep_ok && ep_v > 0.0 { ep_v } else { 0.0 };
            if entry_px <= 0.0 {
                var bars: kt_model::OHLCV[>..] = []; var src: u8[>..] = [];
                if ktp_market::hub_fetch_bars(hub, sym_in[..], tf_in[..], 30, -1, bars, src) && bars.len > 0 {
                    entry_px = bars[bars.len - 1].close;
                }
            }
            let sl_v, sl_ok = json::as_f64(json::member(root, "sl"));
            let tp_v, tp_ok = json::as_f64(json::member(root, "tp"));
            let sl_px = if sl_ok && sl_v > 0.0 { sl_v } else if is_long { entry_px * 0.98 } else { entry_px * 1.02 };
            let tp_px = if tp_ok && tp_v > 0.0 { tp_v } else if is_long { entry_px * 1.04 } else { entry_px * 0.96 };
            if act == "limit" {
                let q_v, q_ok = json::as_f64(json::member(root, "qty"));
                let qty = if q_ok && q_v > 0.0 { q_v } else if entry_px > 0.0 { 1000.0 / entry_px } else { 0.0 };
                oid = kt_exec::oms_submit_order(acc, sym_in[..], tf_in[..], if is_long { kt_exec::OrderSide.Buy } else { kt_exec::OrderSide.Sell }, kt_exec::OrderKind.Limit, qty, entry_px, 0.0, sl_px, tp_px, false, 0, now, entry_px, "LIMIT");
                ok_act = oid > 0;
            } else {
                oid = kt_exec::oms_submit_bracket_sized(acc, sym_in[..], tf_in[..], is_long, entry_px, sl_px, tp_px, 0, now);
                ok_act = oid > 0;
            }
        }
        let _ = kt_store::save_paper_account_atomic(ppath[..], acc);
        var jout: u8[>..] = [];
        kt_store::serialize_paper_account_json(acc, jout);
        var out: u8[>..] = [];
        out.append("{\"ok\":"); out.append(if ok_act { "true" } else { "false" });
        out.append(",\"orderId\":"); format(out, oid);
        out.append(",\"equityUsd\":"); kt_format::format_fixed(out, kt_exec::oms_equity_usd(acc), 2);
        out.append(",\"account\":"); out.append(jout[..]);
        out.push('}');
        kboot_http::resp_json(resp, if ok_act { 200 } else { 400 }, out[..]);
        return;
    }

    // ── P4 Institutional Endpoints: Options GEX, SEC XBRL FA, Seasonality, Stat-Arb, Stress Test & Generalized Pine Optimizer ──

    // GET /v1/options/surface?currency=BTC&symbol=BTCUSDT&live=0|1
    if p == "/v1/options/surface" && req.method[..] == "GET" {
        var ccy_q: u8[>..] = []; let _ = kboot_http::req_query(req, "currency", ccy_q);
        var sym_q: u8[>..] = []; let _ = kboot_http::req_query(req, "symbol", sym_q);
        var live_q: u8[>..] = []; let _ = kboot_http::req_query(req, "live", live_q);
        let qsym: const u8[:] = if sym_q.len > 0 { sym_q[..] } else if ccy_q.len > 0 { ccy_q[..] } else { "BTC" };
        let live_ov = parse_live_flag(live_q[..]);
        let use_live = if live_ov == 1 { true } else if live_ov == 0 { false } else { hub.default_live };
        var spot_hint: f64 = if qsym == "ETH" || starts_with(qsym, "ETH") { 2500.0 } else { 85000.0 };
        var bars: kt_model::OHLCV[>..] = []; var bsrc: u8[>..] = [];
        let ref_sym: const u8[:] = if qsym == "BTC" { "BTCUSDT" } else if qsym == "ETH" { "ETHUSDT" } else { qsym };
        if ktp_market::hub_fetch_bars(hub, ref_sym, "1h", 30, live_ov, bars, bsrc) && bars.len > 0 {
            spot_hint = bars[bars.len - 1].close;
        }
        var surf = kt_options::OptionSurfaceSummary { .. };
        var osrc: u8[>..] = [];
        kt_data::load_option_surface(qsym, spot_hint, 0.56, use_live, now, surf, osrc);

        var out: u8[>..] = [];
        out.append("{\"ok\":true,\"underlying\":"); json::format_string(out, surf.underlying[..]);
        out.append(",\"source\":"); json::format_string(out, osrc[..]);
        out.append(",\"contractCount\":"); format(out, surf.contract_count);
        out.append(",\"spot\":"); kt_format::format_fixed(out, surf.spot, 2);
        out.append(",\"dvol\":"); kt_format::format_fixed(out, surf.dvol, 2);
        out.append(",\"atmIvPct\":"); kt_format::format_fixed(out, surf.atm_iv * 100.0, 2);
        out.append(",\"skew25dPct\":"); kt_format::format_fixed(out, surf.skew_25d, 2);
        out.append(",\"putCallOiRatio\":"); kt_format::format_fixed(out, surf.put_call_oi_rat, 3);
        out.append(",\"maxPain\":"); kt_format::format_fixed(out, surf.max_pain, 2);
        out.append(",\"zeroGammaFlip\":"); kt_format::format_fixed(out, surf.zero_gamma_flip, 2);
        out.append(",\"totalNetGexUsd\":"); kt_format::format_fixed(out, surf.total_net_gex, 2);
        out.append(",\"strikes\":[");
        let show_n = min(surf.rows.len, 32);
        for i in 0..show_n {
            if i > 0 { out.push(','); }
            let r = surf.rows[i];
            out.append("{\"strike\":"); kt_format::format_fixed(out, r.strike, 2);
            out.append(",\"callOi\":"); kt_format::format_fixed(out, r.call_oi, 2);
            out.append(",\"putOi\":"); kt_format::format_fixed(out, r.put_oi, 2);
            out.append(",\"callIvPct\":"); kt_format::format_fixed(out, r.call_iv * 100.0, 2);
            out.append(",\"putIvPct\":"); kt_format::format_fixed(out, r.put_iv * 100.0, 2);
            out.append(",\"netGexUsd\":"); kt_format::format_fixed(out, r.net_gex_usd, 2);
            out.push('}');
        }
        out.append("]}");
        kboot_http::resp_json(resp, 200, out[..]);
        return;
    }

    // GET /v1/fundamentals?symbol=NVDA&live=0|1
    if p == "/v1/fundamentals" && req.method[..] == "GET" {
        var sym_q: u8[>..] = []; let _ = kboot_http::req_query(req, "symbol", sym_q);
        var live_q: u8[>..] = []; let _ = kboot_http::req_query(req, "live", live_q);
        var sym_in: u8[..32] = "NVDA";
        if sym_q.len > 0 { let _ = kplugin::normalize_symbol(sym_q[..], sym_in); }
        let live_ov = parse_live_flag(live_q[..]);
        let use_live = if live_ov == 1 { true } else if live_ov == 0 { false } else { hub.default_live };
        var px_hint: f64 = 140.0;
        var bars: kt_model::OHLCV[>..] = []; var bsrc: u8[>..] = [];
        if ktp_market::hub_fetch_bars(hub, sym_in[..], "1D", 30, live_ov, bars, bsrc) && bars.len > 0 {
            px_hint = bars[bars.len - 1].close;
        }
        var fa = kt_data::FundamentalSnapshot { .. };
        kt_data::load_fundamentals_with_fallback(sym_in[..], px_hint, use_live, fa);
        var yc = kt_data::YieldCurveSnapshot { .. };
        kt_data::load_treasury_yield_curve(use_live, yc);

        var out: u8[>..] = [];
        out.append("{\"ok\":true,\"valid\":"); out.append(if fa.valid { "true" } else { "false" });
        out.append(",\"symbol\":"); json::format_string(out, fa.symbol[..]);
        out.append(",\"cik\":"); json::format_string(out, fa.cik[..]);
        out.append(",\"source\":"); json::format_string(out, fa.source_label[..]);
        out.append(",\"price\":"); kt_format::format_fixed(out, fa.price, 2);
        out.append(",\"ttmRevenueB\":"); kt_format::format_fixed(out, fa.ttm_revenue_b, 3);
        out.append(",\"ttmNetIncomeB\":"); kt_format::format_fixed(out, fa.ttm_net_inc_b, 3);
        out.append(",\"ttmFcfB\":"); kt_format::format_fixed(out, fa.ttm_fcf_b, 3);
        out.append(",\"revYoyPct\":"); kt_format::format_fixed(out, fa.rev_yoy_pct, 2);
        out.append(",\"netMarginPct\":"); kt_format::format_fixed(out, fa.net_margin_pct, 2);
        out.append(",\"peRatio\":"); kt_format::format_fixed(out, fa.pe_ratio, 2);
        out.append(",\"psRatio\":"); kt_format::format_fixed(out, fa.ps_ratio, 2);
        out.append(",\"fcfYieldPct\":"); kt_format::format_fixed(out, fa.fcf_yield_pct, 2);
        out.append(",\"netCashB\":"); kt_format::format_fixed(out, fa.net_cash_b, 3);
        out.append(",\"quarters\":[");
        for i in 0..fa.quarter_count {
            if i > 0 { out.push(','); }
            let q = fa.quarters[i];
            out.append("{\"end\":"); json::format_string(out, q.end_date[..]);
            out.append(",\"revM\":"); kt_format::format_fixed(out, q.revenue_m, 1);
            out.append(",\"niM\":"); kt_format::format_fixed(out, q.net_income_m, 1);
            out.append(",\"fcfM\":"); kt_format::format_fixed(out, q.fcf_m, 1);
            out.push('}');
        }
        out.append("],\"yieldCurve\":{\"source\":"); json::format_string(out, yc.source_label[..]);
        out.append(",\"asOf\":"); json::format_string(out, yc.as_of[..]);
        out.append(",\"regime\":"); json::format_string(out, yc.regime[..]);
        out.append(",\"spreadBps\":"); kt_format::format_fixed(out, yc.spread_long_short_bps, 1);
        out.append(",\"points\":[");
        for i in 0..yc.count {
            if i > 0 { out.push(','); }
            out.append("{\"label\":"); json::format_string(out, yc.points[i].label[..]);
            out.append(",\"ratePct\":"); kt_format::format_fixed(out, yc.points[i].rate_pct, 3);
            out.push('}');
        }
        out.append("]}}");
        kboot_http::resp_json(resp, 200, out[..]);
        return;
    }

    // GET /v1/analytics/seasonality?symbol=BTCUSDT&tf=1D&live=0|1
    if p == "/v1/analytics/seasonality" && req.method[..] == "GET" {
        var sym_q: u8[>..] = []; let _ = kboot_http::req_query(req, "symbol", sym_q);
        var tf_q: u8[>..] = []; let _ = kboot_http::req_query(req, "tf", tf_q);
        var live_q: u8[>..] = []; let _ = kboot_http::req_query(req, "live", live_q);
        var sym_in: u8[..32] = "BTCUSDT";
        var tf_in: u8[..16] = "1D";
        if sym_q.len > 0 { let _ = kplugin::normalize_symbol(sym_q[..], sym_in); }
        if tf_q.len > 0 { kplugin::normalize_timeframe(tf_q[..], tf_in); }
        var bars: kt_model::OHLCV[>..] = []; var src: u8[>..] = [];
        if !ktp_market::hub_fetch_bars(hub, sym_in[..], tf_in[..], 365, parse_live_flag(live_q[..]), bars, src) {
            kt_data::generate_fixture_bars(sym_in[..], tf_in[..], 365, bars);
            src.clear(); src.append("DEMO FIXTURE");
        }
        let sea = kt_analytics::compute_seasonality(bars[..]);
        var out: u8[>..] = [];
        out.append("{\"ok\":true,\"symbol\":"); json::format_string(out, sym_in[..]);
        out.append(",\"source\":"); json::format_string(out, src[..]);
        out.append(",\"samples\":"); format(out, sea.total_samples);
        out.append(",\"months\":[");
        for i in 0..12 {
            if i > 0 { out.push(','); }
            out.append("{\"month\":"); format(out, i + 1);
            out.append(",\"count\":"); format(out, sea.months[i].count);
            out.append(",\"avgRetPct\":"); kt_format::format_fixed(out, sea.months[i].avg_ret_pct, 3);
            out.append(",\"winRatePct\":"); kt_format::format_fixed(out, sea.months[i].win_rate_pct, 1);
            out.push('}');
        }
        out.append("]}");
        kboot_http::resp_json(resp, 200, out[..]);
        return;
    }

    // GET /v1/analytics/statarb?lhs=ETHUSDT&rhs=BTCUSDT&tf=1h&live=0|1
    if p == "/v1/analytics/statarb" && req.method[..] == "GET" {
        var lhs_q: u8[>..] = []; let _ = kboot_http::req_query(req, "lhs", lhs_q);
        var rhs_q: u8[>..] = []; let _ = kboot_http::req_query(req, "rhs", rhs_q);
        var tf_q: u8[>..] = []; let _ = kboot_http::req_query(req, "tf", tf_q);
        var live_q: u8[>..] = []; let _ = kboot_http::req_query(req, "live", live_q);
        var lhs_in: u8[..32] = "ETHUSDT";
        var rhs_in: u8[..32] = "BTCUSDT";
        var tf_in: u8[..16] = "1h";
        if lhs_q.len > 0 { let _ = kplugin::normalize_symbol(lhs_q[..], lhs_in); }
        if rhs_q.len > 0 { let _ = kplugin::normalize_symbol(rhs_q[..], rhs_in); }
        if tf_q.len > 0 { kplugin::normalize_timeframe(tf_q[..], tf_in); }
        let lv = parse_live_flag(live_q[..]);
        var ba: kt_model::OHLCV[>..] = []; var sa: u8[>..] = [];
        var bb: kt_model::OHLCV[>..] = []; var sb: u8[>..] = [];
        if !ktp_market::hub_fetch_bars(hub, lhs_in[..], tf_in[..], 240, lv, ba, sa) ||
           !ktp_market::hub_fetch_bars(hub, rhs_in[..], tf_in[..], 240, lv, bb, sb) {
            json_err(resp, 502, "statarb_unavailable", "Unable to fetch both pair legs");
            return;
        }
        let arb = kt_analytics::compute_stat_arb_report(ba[..], bb[..]);
        var out: u8[>..] = [];
        out.append("{\"ok\":true,\"lhs\":"); json::format_string(out, lhs_in[..]);
        out.append(",\"rhs\":"); json::format_string(out, rhs_in[..]);
        out.append(",\"lhsSource\":"); json::format_string(out, sa[..]);
        out.append(",\"rhsSource\":"); json::format_string(out, sb[..]);
        out.append(",\"sampleLen\":"); format(out, arb.sample_len);
        out.append(",\"hedgeBeta\":"); kt_format::format_fixed(out, arb.hedge_beta, 4);
        out.append(",\"currentZscore\":"); kt_format::format_fixed(out, arb.current_zscore, 3);
        out.append(",\"ar1Phi\":"); kt_format::format_fixed(out, arb.ar1_phi, 4);
        out.append(",\"halfLifeBars\":"); kt_format::format_fixed(out, arb.half_life_bars, 2);
        out.append(",\"isMeanReverting\":"); out.append(if arb.is_mean_reverting { "true" } else { "false" });
        out.push('}');
        kboot_http::resp_json(resp, 200, out[..]);
        return;
    }

    // POST /v1/risk/stress-test (4 Black-Swan shocks)
    if p == "/v1/risk/stress-test" && req.method[..] == "POST" {
        var eq: f64 = 10000.0;
        var cw: f64 = 0.70;
        var ew: f64 = 0.30;
        var lev: f64 = 2.0;
        var bvar: f64 = 4.0;
        var cb_dd: f64 = 15.0;
        if req.body.len > 0 {
            var nodes: json::Node[>..] = []; var decoded: u8[>..] = [];
            let root, _ = json::parse(req.body[..], nodes, decoded);
            if root {
                let v1, o1 = json::as_f64(json::member(root, "equityUsd")); if o1 && v1 > 0.0 { eq = v1; }
                let v2, o2 = json::as_f64(json::member(root, "cryptoWeight")); if o2 { cw = v2; }
                let v3, o3 = json::as_f64(json::member(root, "equityWeight")); if o3 { ew = v3; }
                let v4, o4 = json::as_f64(json::member(root, "leverage")); if o4 { lev = v4; }
                let v5, o5 = json::as_f64(json::member(root, "baseVar99Pct")); if o5 { bvar = v5; }
                let v6, o6 = json::as_f64(json::member(root, "cbMaxDdPct")); if o6 { cb_dd = v6; }
            }
        }
        var res: kt_risk::StressScenarioResult[4] = [kt_risk::StressScenarioResult { .. }; 4];
        kt_risk::run_stress_scenarios(eq, cw, ew, lev, bvar, cb_dd, res);
        var out: u8[>..] = [];
        out.append("{\"ok\":true,\"equityUsd\":"); kt_format::format_fixed(out, eq, 2);
        out.append(",\"scenarios\":[");
        for i in 0..4 {
            if i > 0 { out.push(','); }
            out.append("{\"name\":"); json::format_string(out, res[i].name[..]);
            out.append(",\"shockPnlPct\":"); kt_format::format_fixed(out, res[i].shock_pnl_pct, 2);
            out.append(",\"shockPnlUsd\":"); kt_format::format_fixed(out, res[i].shock_pnl_usd, 2);
            out.append(",\"stressedVar99Pct\":"); kt_format::format_fixed(out, res[i].stressed_var99_pct, 2);
            out.append(",\"breachesCb\":"); out.append(if res[i].breaches_cb { "true" } else { "false" });
            out.push('}');
        }
        out.append("]}");
        kboot_http::resp_json(resp, 200, out[..]);
        return;
    }

    // POST /v1/backtest/optimize-pine (Generalized Pine v2 2D param sensitivity plateau + rolling WFO)
    if p == "/v1/backtest/optimize-pine" && req.method[..] == "POST" {
        var nodes: json::Node[>..] = []; var decoded: u8[>..] = [];
        let root, _ = json::parse(req.body[..], nodes, decoded);
        guard root else {
            json_err(resp, 400, "invalid_json", "Expected JSON body with pineSource");
            return;
        }
        let pine_s, pok = json::as_string(json::member(root, "pineSource"));
        if !pok || pine_s.len == 0 {
            json_err(resp, 400, "missing_pine", "pineSource with >= 2 input.int/input.float declarations is required");
            return;
        }
        var sym_in: u8[..32] = "BTCUSDT";
        var tf_in: u8[..16] = "1h";
        let s, sok = json::as_string(json::member(root, "symbol")); if sok && s.len > 0 { let _ = kplugin::normalize_symbol(s, sym_in); }
        let t, tok = json::as_string(json::member(root, "tf")); if tok && t.len > 0 { kplugin::normalize_timeframe(t, tf_in); }
        var live_ov: i32 = 0;
        let lv, lvok = json::as_bool(json::member(root, "live")); if lvok { live_ov = if lv { 1 } else { 0 }; }
        var bars: kt_model::OHLCV[>..] = []; var src: u8[>..] = [];
        if !ktp_market::hub_fetch_bars(hub, sym_in[..], tf_in[..], 360, live_ov, bars, src) {
            kt_data::generate_fixture_bars(sym_in[..], tf_in[..], 360, bars);
            src.clear(); src.append("DEMO FIXTURE");
        }
        let cfg = kt_backtest::BacktestConfig { initial_capital: 10000.0, taker_fee_bps: 5.0, slippage_bps: 2.0, .. };
        var grid = kt_backtest::ParamGrid2D { .. };
        if !kt_backtest::run_pine_param_grid_2d(pine_s, bars[..], cfg, grid) {
            json_err(resp, 400, "pine_optimize_failed", "Pine script invalid or declares fewer than 2 input.int/input.float parameters");
            return;
        }
        var wfo = kt_backtest::WalkForwardReport { .. };
        let _ = kt_backtest::run_pine_walk_forward(pine_s, bars[..], 3, 70, cfg, wfo);

        var out: u8[>..] = [];
        out.append("{\"ok\":true,\"symbol\":"); json::format_string(out, sym_in[..]);
        out.append(",\"source\":"); json::format_string(out, src[..]);
        out.append(",\"rows\":"); format(out, grid.rows);
        out.append(",\"cols\":"); format(out, grid.cols);
        out.append(",\"bestP1\":"); format(out, grid.p1_vals[grid.best_r]);
        out.append(",\"bestP2\":"); format(out, grid.p2_vals[grid.best_c]);
        out.append(",\"bestSharpe\":"); kt_format::format_fixed(out, grid.best_sharpe, 3);
        out.append(",\"plateauScore\":"); kt_format::format_fixed(out, grid.plateau_score, 3);
        out.append(",\"wfoFolds\":"); format(out, wfo.folds.len);
        out.append(",\"wfoOosPnlPct\":"); kt_format::format_fixed(out, wfo.oos_net_pnl_pct, 2);
        out.append(",\"wfoEff\":"); kt_format::format_fixed(out, wfo.wfe_ratio, 3);
        out.push('}');
        kboot_http::resp_json(resp, 200, out[..]);
        return;
    }

    // ── P5 Institutional Endpoints: Multi-Asset Portfolio Rebalancer, Regime Attribution,
    //    Cross-Venue Carry + DeFiLlama M2, Read-Only Portfolio Importer & Six-Axiom AI Brief ──

    // POST /v1/portfolio/backtest
    if p == "/v1/portfolio/backtest" && req.method[..] == "POST" {
        var syms: u8[..32][8] = [""; 8];
        var sym_cnt: i64 = 0;
        var scheme_ord: i64 = 1; // RiskParityInvVol default
        var cadence: i64 = 24;
        var init_cap: f64 = 10000.0;
        var tf_in: u8[..16] = "1h";
        var live_ov: i32 = 0;
        if req.body.len > 0 {
            var nodes: json::Node[>..] = []; var decoded: u8[>..] = [];
            let root, _ = json::parse(req.body[..], nodes, decoded);
            if root {
                let sarr = json::member(root, "symbols");
                if sarr {
                    var it = sarr.first;
                    while it && sym_cnt < 8 {
                        let sv, sok = json::as_string(it);
                        if sok && sv.len > 0 {
                            var ns: u8[..32] = "";
                            if kplugin::normalize_symbol(sv, ns) { syms[sym_cnt] = ns; sym_cnt += 1; }
                        }
                        it .= it.next;
                    }
                }
                let sc, scok = json::as_string(json::member(root, "scheme"));
                if scok {
                    if sc == "equal_weight" || sc == "equal" { scheme_ord = 0; }
                    else if sc == "risk_parity" { scheme_ord = 1; }
                    else if sc == "momentum" || sc == "momentum_topk" { scheme_ord = 2; }
                    else if sc == "vol_target" || sc == "vol_target_15" { scheme_ord = 3; }
                }
                let cad, cadok = json::as_i64(json::member(root, "cadence"));
                if cadok && cad >= 1 && cad <= 1000 { cadence = cad; }
                let cap_v, capok = json::as_f64(json::member(root, "initialCapital"));
                if capok && cap_v >= 100.0 { init_cap = cap_v; }
                let tf_s, tfok = json::as_string(json::member(root, "tf"));
                if tfok && tf_s.len > 0 { kplugin::normalize_timeframe(tf_s, tf_in); }
                let lv, lvok = json::as_bool(json::member(root, "live"));
                if lvok { live_ov = if lv { 1 } else { 0 }; }
            }
        }
        if sym_cnt < 2 {
            sym_cnt = 4;
            syms[0].clear(); syms[0].append("BTCUSDT");
            syms[1].clear(); syms[1].append("ETHUSDT");
            syms[2].clear(); syms[2].append("NVDA");
            syms[3].clear(); syms[3].append("SPY");
        }
        var flat_bars: kt_model::OHLCV[>..] = [];
        var offs: i64[>..] = [];
        var lens: i64[>..] = [];
        for i in 0..sym_cnt {
            var b: kt_model::OHLCV[>..] = []; var bsrc: u8[>..] = [];
            if !ktp_market::hub_fetch_bars(hub, syms[i][..], tf_in[..], 240, live_ov, b, bsrc) || b.len < 20 {
                kt_data::generate_fixture_bars(syms[i][..], tf_in[..], 240, b);
            }
            offs.push(flat_bars.len);
            lens.push(b.len);
            for bar in b { flat_bars.push(bar); }
        }
        let ann_p: f64 = if tf_in[..] == "1D" { 252.0 } else if tf_in[..] == "4h" { 2190.0 } else { 8760.0 };
        let sc = kt_portfolio::scheme_from_ord(scheme_ord);
        let pcfg = kt_portfolio::PortfolioBacktestConfig {
            initial_capital: init_cap, rebal_cadence_bars: cadence, scheme: sc, ..
        };
        var rep = kt_portfolio::PortfolioBacktestReport { .. };
        kt_portfolio::run_portfolio_rebalance(flat_bars[..], offs[..], lens[..], 0, ann_p, pcfg, rep);

        var out: u8[>..] = [];
        out.append("{\"ok\":true,\"scheme\":"); json::format_string(out, kt_portfolio::scheme_name(sc));
        out.append(",\"tf\":"); json::format_string(out, tf_in[..]);
        out.append(",\"assetCount\":"); format(out, rep.asset_count);
        out.append(",\"sampleLen\":"); format(out, rep.sample_len);
        out.append(",\"rebalanceCount\":"); format(out, rep.rebalance_count);
        out.append(",\"netPnlPct\":"); kt_format::format_fixed(out, rep.net_pnl_pct, 2);
        out.append(",\"cagrPct\":"); kt_format::format_fixed(out, rep.cagr_pct, 2);
        out.append(",\"sharpeRatio\":"); kt_format::format_fixed(out, rep.sharpe_ratio, 3);
        out.append(",\"calmarRatio\":"); kt_format::format_fixed(out, rep.calmar_ratio, 3);
        out.append(",\"maxDrawdownPct\":"); kt_format::format_fixed(out, rep.max_drawdown_pct, 2);
        out.append(",\"benchmarkPnlPct\":"); kt_format::format_fixed(out, rep.benchmark_pnl_pct, 2);
        out.append(",\"alphaPct\":"); kt_format::format_fixed(out, rep.alpha_pct, 2);
        out.append(",\"infoRatio\":"); kt_format::format_fixed(out, rep.info_ratio, 3);
        out.append(",\"upCapturePct\":"); kt_format::format_fixed(out, rep.up_capture_pct, 1);
        out.append(",\"downCapturePct\":"); kt_format::format_fixed(out, rep.down_capture_pct, 1);
        out.append(",\"totalTurnoverPct\":"); kt_format::format_fixed(out, rep.total_turnover * 100.0, 1);
        out.append(",\"totalFees\":"); kt_format::format_fixed(out, rep.total_fees, 2);
        out.append(",\"finalEquity\":"); kt_format::format_fixed(out, rep.final_equity, 2);
        out.append(",\"finalWeights\":[");
        for i in 0..min(sym_cnt, rep.final_weights_pct.len) {
            if i > 0 { out.push(','); }
            out.append("{\"symbol\":"); json::format_string(out, syms[i][..]);
            out.append(",\"weightPct\":"); kt_format::format_fixed(out, rep.final_weights_pct[i], 2);
            out.push('}');
        }
        out.append("]}");
        kboot_http::resp_json(resp, 200, out[..]);
        return;
    }

    // GET /v1/analytics/regime?symbol=BTCUSDT&tf=1h&live=0|1
    if p == "/v1/analytics/regime" && req.method[..] == "GET" {
        var sym_q: u8[>..] = []; let _ = kboot_http::req_query(req, "symbol", sym_q);
        var tf_q: u8[>..] = []; let _ = kboot_http::req_query(req, "tf", tf_q);
        var live_q: u8[>..] = []; let _ = kboot_http::req_query(req, "live", live_q);
        var sym_in: u8[..48] = "BTCUSDT";
        var tf_in: u8[..16] = "1h";
        if sym_q.len > 0 {
            if kt_model::is_basket_symbol(sym_q[..]) || kt_model::is_formula_symbol(sym_q[..]) {
                sym_in.clear(); sym_in.append(sym_q[0..min(sym_q.len, 48)]);
            } else {
                var n32: u8[..32] = "";
                if kplugin::normalize_symbol(sym_q[..], n32) { sym_in.clear(); sym_in.append(n32[..]); }
            }
        }
        if tf_q.len > 0 { kplugin::normalize_timeframe(tf_q[..], tf_in); }
        var bars: kt_model::OHLCV[>..] = []; var src: u8[>..] = [];
        if !ktp_market::hub_fetch_bars(hub, sym_in[..], tf_in[..], 300, parse_live_flag(live_q[..]), bars, src) {
            kt_data::generate_fixture_bars(sym_in[..], tf_in[..], 300, bars);
            src.clear(); src.append("DEMO FIXTURE");
        }
        let ann_p: f64 = if tf_in[..] == "1D" { 252.0 } else if tf_in[..] == "4h" { 2190.0 } else { 8760.0 };
        let reg = kt_analytics::analyze_market_regime(bars[..], ann_p);
        var lsig: f64[>..] = []; var ssig: f64[>..] = []; var xsig: f64[>..] = [];
        kt_backtest::eval_ema_cross_signals(bars[..], 9, 21, lsig, xsig);
        var an = kt_backtest::BacktestAnalytics { .. };
        kt_backtest::run_institutional_backtest(bars[..], lsig[..], ssig[..], xsig[..], kt_backtest::BacktestConfig { .. }, an);
        var attr: kt_analytics::RegimeAttributionRow[4] = [kt_analytics::RegimeAttributionRow { .. }; 4];
        kt_analytics::compute_regime_attribution(bars[..], an.trades[..], attr);

        var out: u8[>..] = [];
        out.append("{\"ok\":true,\"symbol\":"); json::format_string(out, sym_in[..]);
        out.append(",\"tf\":"); json::format_string(out, tf_in[..]);
        out.append(",\"source\":"); json::format_string(out, src[..]);
        out.append(",\"currentRegime\":"); json::format_string(out, reg.current_label[..]);
        out.append(",\"hurst\":"); kt_format::format_fixed(out, reg.hurst, 3);
        out.append(",\"annVolPct\":"); kt_format::format_fixed(out, reg.ann_vol_pct, 2);
        out.append(",\"volPercentile\":"); kt_format::format_fixed(out, reg.vol_percentile, 1);
        out.append(",\"efficiencyRatio\":"); kt_format::format_fixed(out, reg.efficiency_ratio, 3);
        out.append(",\"pctTime\":[");
        for i in 0..4 {
            if i > 0 { out.push(','); }
            kt_format::format_fixed(out, reg.pct_time[i], 1);
        }
        out.append("],\"attribution\":[");
        for i in 0..4 {
            if i > 0 { out.push(','); }
            out.append("{\"regime\":"); json::format_string(out, attr[i].label[..]);
            out.append(",\"trades\":"); format(out, attr[i].trades);
            out.append(",\"wins\":"); format(out, attr[i].wins);
            out.append(",\"winRatePct\":"); kt_format::format_fixed(out, attr[i].win_rate_pct, 1);
            out.append(",\"netPnl\":"); kt_format::format_fixed(out, attr[i].net_pnl, 2);
            out.append(",\"avgPnl\":"); kt_format::format_fixed(out, attr[i].avg_pnl, 2);
            out.push('}');
        }
        out.append("]}");
        kboot_http::resp_json(resp, 200, out[..]);
        return;
    }

    // GET /v1/analytics/carry?symbol=BTCUSDT&live=0|1
    if p == "/v1/analytics/carry" && req.method[..] == "GET" {
        var sym_q: u8[>..] = []; let _ = kboot_http::req_query(req, "symbol", sym_q);
        var live_q: u8[>..] = []; let _ = kboot_http::req_query(req, "live", live_q);
        let qsym: const u8[:] = if sym_q.len > 0 { sym_q[..] } else { "BTCUSDT" };
        let lv = parse_live_flag(live_q[..]);
        let use_live = if lv == 1 { true } else if lv == 0 { false } else { hub.default_live };

        var carry = kt_analytics::VenueCarryReport { .. };
        kt_data::load_cross_venue_carry(qsym, use_live, carry);
        var m2 = kt_data::OnChainLiquiditySnapshot { .. };
        kt_data::load_defillama_liquidity(use_live, m2);

        var out: u8[>..] = [];
        out.append("{\"ok\":true,\"carry\":{\"symbol\":"); json::format_string(out, carry.symbol[..]);
        out.append(",\"source\":"); json::format_string(out, carry.source_label[..]);
        out.append(",\"binancePx\":"); kt_format::format_fixed(out, carry.binance_px, 2);
        out.append(",\"coinbasePx\":"); kt_format::format_fixed(out, carry.coinbase_px, 2);
        out.append(",\"perpPx\":"); kt_format::format_fixed(out, carry.perp_px, 2);
        out.append(",\"cbPremiumBps\":"); kt_format::format_fixed(out, carry.cb_premium_bps, 2);
        out.append(",\"perpBasisBps\":"); kt_format::format_fixed(out, carry.perp_basis_bps, 2);
        out.append(",\"funding8hPct\":"); kt_format::format_fixed(out, carry.funding_8h_pct, 4);
        out.append(",\"annFundingPct\":"); kt_format::format_fixed(out, carry.ann_funding_pct, 2);
        out.append(",\"signal\":"); json::format_string(out, carry.signal_label[..]);
        out.append("},\"onChainLiquidity\":{\"valid\":"); out.append(if m2.valid { "true" } else { "false" });
        out.append(",\"source\":"); json::format_string(out, m2.source_label[..]);
        out.append(",\"totalStablecoinB\":"); kt_format::format_fixed(out, m2.total_stable_b, 2);
        out.append(",\"usdtDomPct\":"); kt_format::format_fixed(out, m2.usdt_dom_pct, 2);
        out.append(",\"usdcDomPct\":"); kt_format::format_fixed(out, m2.usdc_dom_pct, 2);
        out.append(",\"totalDefiTvlB\":"); kt_format::format_fixed(out, m2.total_tvl_b, 2);
        out.append(",\"topChains\":[");
        for i in 0..m2.top_count {
            if i > 0 { out.push(','); }
            out.append("{\"name\":"); json::format_string(out, m2.top_chains[i].name[..]);
            out.append(",\"tvlB\":"); kt_format::format_fixed(out, m2.top_chains[i].tvl_b, 2);
            out.push('}');
        }
        out.append("]}}");
        kboot_http::resp_json(resp, 200, out[..]);
        return;
    }

    // POST /v1/portfolio/import-readonly (Read-only CSV/JSON holdings -> weights & black-swan stress test; zero API keys)
    if p == "/v1/portfolio/import-readonly" && req.method[..] == "POST" {
        var holdings: kt_data::ImportedHolding[>..] = [];
        var ok_imp = false;
        if req.body.len > 0 {
            var csv_buf: u8[>..] = [];
            var has_csv = false;
            var has_json = false;
            {
                var nodes: json::Node[>..] = []; var decoded: u8[>..] = [];
                let root, _ = json::parse(req.body[..], nodes, decoded);
                if root {
                    has_json = true;
                    let csv_s, cok = json::as_string(json::member(root, "csv"));
                    if cok && csv_s.len > 0 {
                        csv_buf.append(csv_s);
                        has_csv = true;
                    }
                }
            }
            if has_csv {
                ok_imp = kt_data::parse_holdings_csv(csv_buf[..], holdings);
            } else if has_json {
                ok_imp = kt_data::parse_holdings_json(req.body[..], holdings);
            } else {
                ok_imp = kt_data::parse_holdings_csv(req.body[..], holdings);
            }
        }
        if !ok_imp {
            json_err(resp, 400, "invalid_holdings", "Provide {\"csv\":\"symbol,qty,avg_entry,market_px\\n...\"} or {\"holdings\":[...]}");
            return;
        }
        let tot_v, cw, ew, upnl = kt_data::summarize_imported_holdings(holdings[..]);
        var stress: kt_risk::StressScenarioResult[4] = [kt_risk::StressScenarioResult { .. }; 4];
        kt_risk::run_stress_scenarios(max(100.0, tot_v), cw, ew, 1.0, 4.0, 15.0, stress);

        var out: u8[>..] = [];
        out.append("{\"ok\":true,\"readOnly\":true,\"holdingCount\":"); format(out, holdings.len);
        out.append(",\"totalValueUsd\":"); kt_format::format_fixed(out, tot_v, 2);
        out.append(",\"unrealizedPnlUsd\":"); kt_format::format_fixed(out, upnl, 2);
        out.append(",\"cryptoWeightPct\":"); kt_format::format_fixed(out, cw * 100.0, 2);
        out.append(",\"equityWeightPct\":"); kt_format::format_fixed(out, ew * 100.0, 2);
        out.append(",\"holdings\":[");
        for i in 0..holdings.len {
            if i > 0 { out.push(','); }
            let h = holdings[i];
            let val = h.qty * (if h.market_px > 0.0 { h.market_px } else { h.avg_entry });
            let wp = if tot_v > 1e-9 { (val / tot_v) * 100.0 } else { 0.0 };
            out.append("{\"symbol\":"); json::format_string(out, h.symbol[..]);
            out.append(",\"qty\":"); kt_format::format_fixed(out, h.qty, 4);
            out.append(",\"valueUsd\":"); kt_format::format_fixed(out, val, 2);
            out.append(",\"weightPct\":"); kt_format::format_fixed(out, wp, 2);
            out.push('}');
        }
        out.append("],\"stressScenarios\":[");
        for i in 0..4 {
            if i > 0 { out.push(','); }
            out.append("{\"name\":"); json::format_string(out, stress[i].name[..]);
            out.append(",\"shockPnlPct\":"); kt_format::format_fixed(out, stress[i].shock_pnl_pct, 2);
            out.append(",\"shockPnlUsd\":"); kt_format::format_fixed(out, stress[i].shock_pnl_usd, 2);
            out.append(",\"breachesCb\":"); out.append(if stress[i].breaches_cb { "true" } else { "false" });
            out.push('}');
        }
        out.append("]}");
        kboot_http::resp_json(resp, 200, out[..]);
        return;
    }

    // GET /v1/brief?symbol=BTCUSDT&tf=1h&live=0|1 (Six-Axiom Zero-Hallucination AI Research Fact-Pack)
    if p == "/v1/brief" && req.method[..] == "GET" {
        var sym_q: u8[>..] = []; let _ = kboot_http::req_query(req, "symbol", sym_q);
        var tf_q: u8[>..] = []; let _ = kboot_http::req_query(req, "tf", tf_q);
        var live_q: u8[>..] = []; let _ = kboot_http::req_query(req, "live", live_q);
        var sym_in: u8[..48] = "BTCUSDT";
        var tf_in: u8[..16] = "1h";
        if sym_q.len > 0 {
            if kt_model::is_basket_symbol(sym_q[..]) || kt_model::is_formula_symbol(sym_q[..]) {
                sym_in.clear(); sym_in.append(sym_q[0..min(sym_q.len, 48)]);
            } else {
                var n32: u8[..32] = "";
                if kplugin::normalize_symbol(sym_q[..], n32) { sym_in.clear(); sym_in.append(n32[..]); }
            }
        }
        if tf_q.len > 0 { kplugin::normalize_timeframe(tf_q[..], tf_in); }
        let lv = parse_live_flag(live_q[..]);
        let use_live = if lv == 1 { true } else if lv == 0 { false } else { hub.default_live };

        var bars: kt_model::OHLCV[>..] = []; var bsrc: u8[>..] = [];
        if !ktp_market::hub_fetch_bars(hub, sym_in[..], tf_in[..], 260, lv, bars, bsrc) {
            kt_data::generate_fixture_bars(sym_in[..], tf_in[..], 260, bars);
            bsrc.clear(); bsrc.append("DEMO FIXTURE");
        }
        var pack = ktp_analysis::AnalysisFactPack { .. };
        let _ = ktp_analysis::compute_fact_pack(sym_in[..], tf_in[..], bsrc[..], bars[..], pack);
        let px = if pack.last_close > 0.0 { pack.last_close } else { 100.0 };

        var carry = kt_analytics::VenueCarryReport { .. };
        kt_data::load_cross_venue_carry(sym_in[..], use_live, carry);
        var m2 = kt_data::OnChainLiquiditySnapshot { .. };
        kt_data::load_defillama_liquidity(use_live, m2);

        var surf = kt_options::OptionSurfaceSummary { .. };
        var osrc: u8[>..] = [];
        kt_data::load_option_surface(sym_in[..], px, 0.56, use_live, now, surf, osrc);

        var fa = kt_data::FundamentalSnapshot { .. };
        kt_data::load_fundamentals_with_fallback(sym_in[..], px, use_live, fa);
        var yc = kt_data::YieldCurveSnapshot { .. };
        kt_data::load_treasury_yield_curve(use_live, yc);

        let ann_p: f64 = if tf_in[..] == "1D" { 252.0 } else if tf_in[..] == "4h" { 2190.0 } else { 8760.0 };
        let reg = kt_analytics::analyze_market_regime(bars[..], ann_p);
        let plan = kt_risk::compute_fixed_risk_size(10000.0, 100, px, px * 0.98, px * 1.04, 2.0, 0.005, true);
        var stress: kt_risk::StressScenarioResult[4] = [kt_risk::StressScenarioResult { .. }; 4];
        kt_risk::run_stress_scenarios(10000.0, 0.70, 0.30, 2.0, 4.0, 15.0, stress);
        var worst_i: i64 = 0;
        for i in 1..4 { if stress[i].shock_pnl_pct < stress[worst_i].shock_pnl_pct { worst_i = i; } }

        var fp: u8[>..] = [];
        ktp_analysis::format_fact_pack_json(pack, fp);
        var out: u8[>..] = [];
        out.append("{\"ok\":true,\"axioms\":6,\"symbol\":"); json::format_string(out, sym_in[..]);
        out.append(",\"tf\":"); json::format_string(out, tf_in[..]);
        out.append(",\"ta\":"); out.append(fp[..]);
        out.append(",\"microstructure\":{\"carrySource\":"); json::format_string(out, carry.source_label[..]);
        out.append(",\"cbPremiumBps\":"); kt_format::format_fixed(out, carry.cb_premium_bps, 2);
        out.append(",\"perpBasisBps\":"); kt_format::format_fixed(out, carry.perp_basis_bps, 2);
        out.append(",\"annFundingPct\":"); kt_format::format_fixed(out, carry.ann_funding_pct, 2);
        out.append(",\"carrySignal\":"); json::format_string(out, carry.signal_label[..]);
        out.append(",\"onChainSource\":"); json::format_string(out, m2.source_label[..]);
        out.append(",\"stablecoinM2B\":"); kt_format::format_fixed(out, m2.total_stable_b, 2);
        out.append(",\"usdtDomPct\":"); kt_format::format_fixed(out, m2.usdt_dom_pct, 2);
        out.append(",\"defiTvlB\":"); kt_format::format_fixed(out, m2.total_tvl_b, 2);
        out.append("},\"options\":{\"source\":"); json::format_string(out, osrc[..]);
        out.append(",\"dvol\":"); kt_format::format_fixed(out, surf.dvol, 2);
        out.append(",\"atmIvPct\":"); kt_format::format_fixed(out, surf.atm_iv * 100.0, 2);
        out.append(",\"skew25dPct\":"); kt_format::format_fixed(out, surf.skew_25d, 2);
        out.append(",\"maxPain\":"); kt_format::format_fixed(out, surf.max_pain, 2);
        out.append(",\"zeroGammaFlip\":"); kt_format::format_fixed(out, surf.zero_gamma_flip, 2);
        out.append(",\"totalNetGexUsd\":"); kt_format::format_fixed(out, surf.total_net_gex, 2);
        out.append("},\"fundamentals\":{\"valid\":"); out.append(if fa.valid { "true" } else { "false" });
        out.append(",\"source\":"); json::format_string(out, fa.source_label[..]);
        out.append(",\"ttmRevenueB\":"); kt_format::format_fixed(out, fa.ttm_revenue_b, 2);
        out.append(",\"peRatio\":"); kt_format::format_fixed(out, fa.pe_ratio, 2);
        out.append(",\"fcfYieldPct\":"); kt_format::format_fixed(out, fa.fcf_yield_pct, 2);
        out.append("},\"macro\":{\"source\":"); json::format_string(out, yc.source_label[..]);
        out.append(",\"yieldRegime\":"); json::format_string(out, yc.regime[..]);
        out.append(",\"spreadBps\":"); kt_format::format_fixed(out, yc.spread_long_short_bps, 1);
        out.append("},\"regime\":{\"currentRegime\":"); json::format_string(out, reg.current_label[..]);
        out.append(",\"hurst\":"); kt_format::format_fixed(out, reg.hurst, 3);
        out.append(",\"annVolPct\":"); kt_format::format_fixed(out, reg.ann_vol_pct, 2);
        out.append(",\"volPercentile\":"); kt_format::format_fixed(out, reg.vol_percentile, 1);
        out.append(",\"efficiencyRatio\":"); kt_format::format_fixed(out, reg.efficiency_ratio, 3);
        out.append("},\"risk\":{\"allowed\":"); out.append(if plan.allowed { "true" } else { "false" });
        out.append(",\"verifiedQty\":"); kt_format::format_fixed(out, plan.qty, 6);
        out.append(",\"riskAmountUsd\":"); kt_format::format_fixed(out, plan.risk_amount, 2);
        out.append(",\"rrRatio\":"); kt_format::format_fixed(out, plan.rr_ratio, 2);
        out.append(",\"liqPrice\":"); kt_format::format_fixed(out, plan.liq_price, 2);
        out.append(",\"worstStressShockPct\":"); kt_format::format_fixed(out, stress[worst_i].shock_pnl_pct, 2);
        out.append(",\"worstScenario\":"); json::format_string(out, stress[worst_i].name[..]);
        out.append("}}");
        kboot_http::resp_json(resp, 200, out[..]);
        return;
    }

    json_err(resp, 404, "not_found", "Unknown endpoint");
}
