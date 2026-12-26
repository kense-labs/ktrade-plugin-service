// KTrade Plugin Service Domain — Deterministic Analysis Fact Pack & Card Builder (Zero-I/O)
namespace ktp_analysis;

import std;
import math;
import json;
import ktrade_core;
import kense_plugin_protocol;
import .alert_rules;

struct AnalysisFactPack {
    valid:            bool = false,
    symbol:           u8[..32] = "BTCUSDT",
    timeframe:        u8[..16] = "1h",
    source_badge:     u8[..32] = "DEMO FIXTURE",
    bar_count:        i64 = 0,
    bar_open_time_ms: i64 = 0,
    decimals:         i32 = 2,
    last_close:       f64 = 0.0,
    prev_close:       f64 = 0.0,
    change_pct:       f64 = 0.0,
    high_24:          f64 = 0.0,
    low_24:           f64 = 0.0,
    volume_last:      f64 = 0.0,
    ema20:            f64 = 0.0,
    ema50:            f64 = 0.0,
    rsi14:            f64 = 50.0,
    macd_val:         f64 = 0.0,
    macd_sig:         f64 = 0.0,
    macd_hist:        f64 = 0.0,
    bb_upper:         f64 = 0.0,
    bb_lower:         f64 = 0.0,
    atr14:            f64 = 0.0,
    vpvr_poc:         f64 = 0.0,
    trend_tone:       i32 = kplugin::TONE_NEUTRAL,
    trend_label:      u8[..24] = "NEUTRAL",
}

fn last_valid(s: const f64[:], fallback: f64) -> f64 {
    var i = s.len - 1;
    while i >= 0 {
        if kt_ind::is_valid_val(s[i]) { return s[i]; }
        i -= 1;
    }
    fallback
}

fn compute_fact_pack(
    symbol: const u8[:],
    tf: const u8[:],
    source_badge: const u8[:],
    bars: const kt_model::OHLCV[:],
    out: AnalysisFactPack&,
) -> bool {
    out = AnalysisFactPack { .. };
    if bars.len < 2 { return false; }

    kplugin::copy_trunc_str32(out.symbol, symbol);
    kplugin::copy_trunc_str16(out.timeframe, tf);
    kplugin::copy_trunc_str32(out.source_badge, source_badge);
    let info = kt_data::find_symbol_info(symbol);
    out.decimals = info.decimals;
    out.bar_count = bars.len;

    let n = bars.len;
    let last = bars[n - 1];
    let prev = bars[n - 2];
    out.bar_open_time_ms = last.time;
    out.last_close = last.close;
    out.prev_close = prev.close;
    out.volume_last = last.volume;

    let win = min(n, 24);
    let ref_c = bars[n - win].open;
    if abs(ref_c) > 1e-12 {
        out.change_pct = ((last.close - ref_c) / ref_c) * 100.0;
    }
    var hi = last.high;
    var lo = last.low;
    for i in (n - win)..n {
        if bars[i].high > hi { hi = bars[i].high; }
        if bars[i].low < lo { lo = bars[i].low; }
    }
    out.high_24 = hi;
    out.low_24 = lo;

    var closes: f64[>..] = [];
    kt_ind::extract_close(bars, closes);

    var e20: f64[>..] = [];
    var e50: f64[>..] = [];
    var e12: f64[>..] = [];
    var e26: f64[>..] = [];
    var rsi: f64[>..] = [];
    var atr: f64[>..] = [];
    var sma20: f64[>..] = [];
    var std20: f64[>..] = [];

    kt_ind::ta_ema(closes[..], 20, e20);
    kt_ind::ta_ema(closes[..], 50, e50);
    kt_ind::ta_ema(closes[..], 12, e12);
    kt_ind::ta_ema(closes[..], 26, e26);
    kt_ind::ta_rsi(closes[..], 14, rsi);
    kt_ind::ta_atr(bars, 14, atr);
    kt_ind::ta_sma(closes[..], 20, sma20);
    kt_ind::ta_stdev(closes[..], 20, std20);

    var macd: f64[>..] = [];
    for i in 0..n {
        if kt_ind::is_valid_val(e12[i]) && kt_ind::is_valid_val(e26[i]) {
            macd.push(e12[i] - e26[i]);
        } else {
            macd.push(kt_ind::TA_NAN);
        }
    }
    var msig: f64[>..] = [];
    kt_ind::ta_ema(macd[..], 9, msig);

    out.ema20 = last_valid(e20[..], last.close);
    out.ema50 = last_valid(e50[..], last.close);
    out.rsi14 = last_valid(rsi[..], 50.0);
    out.atr14 = last_valid(atr[..], 0.0);
    out.macd_val = last_valid(macd[..], 0.0);
    out.macd_sig = last_valid(msig[..], 0.0);
    out.macd_hist = out.macd_val - out.macd_sig;

    let mid = last_valid(sma20[..], last.close);
    let sd = last_valid(std20[..], 0.0);
    out.bb_upper = mid + 2.0 * sd;
    out.bb_lower = mid - 2.0 * sd;

    var vpvr = kt_ind::VpvrProfile { .. };
    let v_start = max(0, n - 120);
    kt_ind::build_vpvr_profile(bars, v_start, n - 1, 24, 0.70, vpvr);
    if vpvr.valid && vpvr.rows.len > 0 && vpvr.poc >= 0 && vpvr.poc < vpvr.rows.len {
        out.vpvr_poc = vpvr.rows[vpvr.poc].price;
    } else {
        out.vpvr_poc = last.close;
    }

    var score: i32 = 0;
    if out.last_close > out.ema20 { score += 1; } else { score -= 1; }
    if out.ema20 > out.ema50 { score += 1; } else { score -= 1; }
    if out.macd_hist > 0.0 { score += 1; } else if out.macd_hist < 0.0 { score -= 1; }
    if out.rsi14 >= 55.0 { score += 1; } else if out.rsi14 <= 45.0 { score -= 1; }

    if score >= 2 {
        out.trend_tone = kplugin::TONE_BULL;
        kplugin::copy_trunc_str24(out.trend_label, "BULLISH");
    } else if score <= -2 {
        out.trend_tone = kplugin::TONE_BEAR;
        kplugin::copy_trunc_str24(out.trend_label, "BEARISH");
    } else {
        out.trend_tone = kplugin::TONE_NEUTRAL;
        kplugin::copy_trunc_str24(out.trend_label, "NEUTRAL");
    }
    out.valid = true;
    true
}

fn format_fact_pack_json(p: const AnalysisFactPack&, out: u8[>..]&) {
    out.clear();
    out.append("{\"symbol\":");
    json::format_string(out, p.symbol[..]);
    out.append(",\"timeframe\":");
    json::format_string(out, p.timeframe[..]);
    out.append(",\"sourceBadge\":");
    json::format_string(out, p.source_badge[..]);
    out.append(",\"barCount\":");
    format(out, p.bar_count);
    out.append(",\"barOpenTimeMs\":");
    format(out, p.bar_open_time_ms);
    out.append(",\"lastClose\":");
    kt_format::format_fixed(out, p.last_close, p.decimals);
    out.append(",\"changePct\":");
    kt_format::format_fixed(out, p.change_pct, 2);
    out.append(",\"high24\":");
    kt_format::format_fixed(out, p.high_24, p.decimals);
    out.append(",\"low24\":");
    kt_format::format_fixed(out, p.low_24, p.decimals);
    out.append(",\"ema20\":");
    kt_format::format_fixed(out, p.ema20, p.decimals);
    out.append(",\"ema50\":");
    kt_format::format_fixed(out, p.ema50, p.decimals);
    out.append(",\"rsi14\":");
    kt_format::format_fixed(out, p.rsi14, 2);
    out.append(",\"macd\":");
    kt_format::format_fixed(out, p.macd_val, max(2, p.decimals));
    out.append(",\"macdSignal\":");
    kt_format::format_fixed(out, p.macd_sig, max(2, p.decimals));
    out.append(",\"macdHist\":");
    kt_format::format_fixed(out, p.macd_hist, max(2, p.decimals));
    out.append(",\"bbUpper\":");
    kt_format::format_fixed(out, p.bb_upper, p.decimals);
    out.append(",\"bbLower\":");
    kt_format::format_fixed(out, p.bb_lower, p.decimals);
    out.append(",\"atr14\":");
    kt_format::format_fixed(out, p.atr14, p.decimals);
    out.append(",\"vpvrPoc\":");
    kt_format::format_fixed(out, p.vpvr_poc, p.decimals);
    out.append(",\"trend\":");
    json::format_string(out, p.trend_label[..]);
    out.push('}');
}

fn build_ai_narrative(p: const AnalysisFactPack&, out: u8[>..]&) {
    out.clear();
    var p_str: u8[>..] = [];
    var chg_str: u8[>..] = [];
    var rsi_str: u8[>..] = [];
    var e20_str: u8[>..] = [];
    var poc_str: u8[>..] = [];
    kt_format::format_price(p_str, p.last_close, p.decimals);
    kt_format::format_pct(chg_str, p.change_pct, true);
    kt_format::format_fixed(rsi_str, p.rsi14, 1);
    kt_format::format_price(e20_str, p.ema20, p.decimals);
    kt_format::format_price(poc_str, p.vpvr_poc, p.decimals);

    format(out, p.symbol[..], " (", p.timeframe[..], ", ", p.source_badge[..], "): ",
           p.trend_label[..], " bias at ", p_str[..], " (", chg_str[..], "). ",
           "RSI(14)=", rsi_str[..], ", EMA20=", e20_str[..], ", VPVR POC=", poc_str[..], ". ",
           if p.last_close >= p.ema20 { "Price holds above EMA20." } else { "Price trades below EMA20." });
}

fn build_ta_card(
    p: const AnalysisFactPack&,
    card_type: const u8[:],
    generated_at_ms: i64,
    out: kplugin::PluginCardEnvelope&,
) {
    out = kplugin::PluginCardEnvelope {
        version: kplugin::CARD_SCHEMA_V1,
        generated_at_ms: generated_at_ms,
        ..
    };
    kplugin::copy_trunc_str64(out.plugin_id, "kense.ktrade");
    kplugin::copy_trunc_str32(out.card_type, card_type);
    kplugin::copy_trunc_str32(out.source_badge, p.source_badge[..]);

    var title: u8[>..] = [];
    format(title, p.symbol[..], " ", p.timeframe[..], " · ", p.trend_label[..]);
    kplugin::copy_trunc_str96(out.title, title[..]);

    var p_str: u8[>..] = [];
    var chg_str: u8[>..] = [];
    var rsi_str: u8[>..] = [];
    var e20_str: u8[>..] = [];
    var macd_str: u8[>..] = [];
    var poc_str: u8[>..] = [];
    kt_format::format_price(p_str, p.last_close, p.decimals);
    kt_format::format_pct(chg_str, p.change_pct, true);
    kt_format::format_fixed(rsi_str, p.rsi14, 1);
    kt_format::format_price(e20_str, p.ema20, p.decimals);
    kt_format::format_fixed(macd_str, p.macd_hist, 2, false, true);
    kt_format::format_price(poc_str, p.vpvr_poc, p.decimals);

    var sub: u8[>..] = [];
    format(sub, p_str[..], " (", chg_str[..], ") | RSI ", rsi_str[..], " | POC ", poc_str[..]);
    kplugin::copy_trunc_str128(out.subtitle, sub[..]);

    var narr: u8[>..] = [];
    build_ai_narrative(p, narr);
    kplugin::copy_trunc_str256(out.summary, narr[..]);

    let ptone = if p.change_pct >= 0.0 { kplugin::TONE_BULL } else { kplugin::TONE_BEAR };
    let rtone = if p.rsi14 >= 70.0 { kplugin::TONE_WARN } else if p.rsi14 <= 30.0 { kplugin::TONE_BULL } else { kplugin::TONE_NEUTRAL };
    let mtone = if p.macd_hist > 0.0 { kplugin::TONE_BULL } else if p.macd_hist < 0.0 { kplugin::TONE_BEAR } else { kplugin::TONE_NEUTRAL };

    let _ = kplugin::card_add_metric(out, "Price", p_str[..], ptone);
    let _ = kplugin::card_add_metric(out, "Change", chg_str[..], ptone);
    let _ = kplugin::card_add_metric(out, "RSI(14)", rsi_str[..], rtone);
    let _ = kplugin::card_add_metric(out, "EMA20", e20_str[..], p.trend_tone);
    let _ = kplugin::card_add_metric(out, "MACD Hist", macd_str[..], mtone);
    let _ = kplugin::card_add_metric(out, "VPVR POC", poc_str[..], kplugin::TONE_NEUTRAL);

    kplugin::copy_trunc_str32(out.recipe.symbol, p.symbol[..]);
    kplugin::copy_trunc_str16(out.recipe.timeframe, p.timeframe[..]);
    let _ = kplugin::recipe_add_indicator(out.recipe, "ema");
    let _ = kplugin::recipe_add_indicator(out.recipe, "rsi");
    let _ = kplugin::recipe_add_indicator(out.recipe, "macd");

    var dl: u8[>..] = [];
    kplugin::encode_trade_deeplink(out.recipe, dl);
    let _ = kplugin::card_add_action(out, "open_chart", "Open Chart", "open_chart", dl[..]);
    let _ = kplugin::card_add_action(out, "open_ide", "Open in KStudio", "open_kstudio", dl[..]);
}

fn build_backtest_card(
    symbol: const u8[:],
    tf: const u8[:],
    source_badge: const u8[:],
    strategy_title: const u8[:],
    rep: const kt_script::BacktestReport&,
    pine_ref: const u8[:],
    generated_at_ms: i64,
    out: kplugin::PluginCardEnvelope&,
) {
    out = kplugin::PluginCardEnvelope {
        version: kplugin::CARD_SCHEMA_V1,
        generated_at_ms: generated_at_ms,
        ..
    };
    kplugin::copy_trunc_str64(out.plugin_id, "kense.ktrade");
    kplugin::copy_trunc_str32(out.card_type, "trade.backtest");
    kplugin::copy_trunc_str32(out.source_badge, source_badge);

    var title: u8[>..] = [];
    format(title, "Backtest: ", strategy_title, " (", symbol, " ", tf, ")");
    kplugin::copy_trunc_str96(out.title, title[..]);

    var pnl_s: u8[>..] = [];
    var wr_s: u8[>..] = [];
    var dd_s: u8[>..] = [];
    var pf_s: u8[>..] = [];
    var tr_s: u8[>..] = [];
    kt_format::format_pct(pnl_s, rep.net_pnl_pct, true);
    kt_format::format_fixed(wr_s, rep.win_rate_pct, 1);
    wr_s.push('%');
    kt_format::format_fixed(dd_s, rep.max_drawdown_pct, 1);
    dd_s.push('%');
    kt_format::format_fixed(pf_s, rep.profit_factor, 2);
    format(tr_s, rep.total_trades);

    var sub: u8[>..] = [];
    format(sub, "Net ", pnl_s[..], " | Win ", wr_s[..], " | Trades ", tr_s[..], " | MaxDD ", dd_s[..]);
    kplugin::copy_trunc_str128(out.subtitle, sub[..]);
    kplugin::copy_trunc_str256(out.summary, "Sandboxed deterministic Pine backtest executed on KTrade core engine (read-only simulation).");

    let ptone = if rep.net_pnl_pct >= 0.0 { kplugin::TONE_BULL } else { kplugin::TONE_BEAR };
    let _ = kplugin::card_add_metric(out, "Net PnL", pnl_s[..], ptone);
    let _ = kplugin::card_add_metric(out, "Win Rate", wr_s[..], kplugin::TONE_NEUTRAL);
    let _ = kplugin::card_add_metric(out, "Profit Factor", pf_s[..], ptone);
    let _ = kplugin::card_add_metric(out, "Max DD", dd_s[..], kplugin::TONE_WARN);
    let _ = kplugin::card_add_metric(out, "Trades", tr_s[..], kplugin::TONE_NEUTRAL);

    kplugin::copy_trunc_str32(out.recipe.symbol, symbol);
    kplugin::copy_trunc_str16(out.recipe.timeframe, tf);
    kplugin::copy_trunc_str128(out.recipe.pine_script_ref, pine_ref);
    let _ = kplugin::recipe_add_indicator(out.recipe, "ema");

    var dl: u8[>..] = [];
    kplugin::encode_trade_deeplink(out.recipe, dl);
    let _ = kplugin::card_add_action(out, "open_chart", "Open Chart", "open_chart", dl[..]);
    let _ = kplugin::card_add_action(out, "open_ide", "Edit in KStudio", "open_kstudio", dl[..]);
}

fn build_alert_card(
    rule: const ktp_alerts::AlertRule&,
    cur_price: f64,
    source_badge: const u8[:],
    generated_at_ms: i64,
    out: kplugin::PluginCardEnvelope&,
) {
    out = kplugin::PluginCardEnvelope {
        version: kplugin::CARD_SCHEMA_V1,
        generated_at_ms: generated_at_ms,
        ..
    };
    kplugin::copy_trunc_str64(out.plugin_id, "kense.ktrade");
    kplugin::copy_trunc_str32(out.card_type, "trade.alert");
    kplugin::copy_trunc_str32(out.source_badge, source_badge);

    let info = kt_data::find_symbol_info(rule.symbol[..]);
    var cur_s: u8[>..] = [];
    var thr_s: u8[>..] = [];
    kt_format::format_price(cur_s, cur_price, info.decimals);
    kt_format::format_price(thr_s, rule.threshold, info.decimals);

    var title: u8[>..] = [];
    format(title, "ALERT: ", rule.symbol[..], " ", ktp_alerts::cond_kind_label(rule.cond_kind), " ", thr_s[..]);
    kplugin::copy_trunc_str96(out.title, title[..]);

    var sub: u8[>..] = [];
    format(sub, "Triggered at ", cur_s[..], " on ", rule.timeframe[..], " bar");
    kplugin::copy_trunc_str128(out.subtitle, sub[..]);
    kplugin::copy_trunc_str256(out.summary, "Idempotent bar-level alert triggered by KTrade Analytics plugin.");

    let tone = if rule.cond_kind == ktp_alerts::COND_CROSS_ABOVE { kplugin::TONE_BULL } else { kplugin::TONE_BEAR };
    let _ = kplugin::card_add_metric(out, "Price", cur_s[..], tone);
    let _ = kplugin::card_add_metric(out, "Trigger", thr_s[..], kplugin::TONE_WARN);
    let _ = kplugin::card_add_metric(out, "Condition", ktp_alerts::cond_kind_label(rule.cond_kind), tone);

    kplugin::copy_trunc_str32(out.recipe.symbol, rule.symbol[..]);
    kplugin::copy_trunc_str16(out.recipe.timeframe, rule.timeframe[..]);
    var dl: u8[>..] = [];
    kplugin::encode_trade_deeplink(out.recipe, dl);
    let _ = kplugin::card_add_action(out, "open_chart", "Open Chart", "open_chart", dl[..]);
    let _ = kplugin::card_add_action(out, "open_ide", "Open in KStudio", "open_kstudio", dl[..]);
}
