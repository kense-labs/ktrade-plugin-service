// KTrade Plugin Service Domain — Idempotent Alert Condition Rules (Zero-I/O)
namespace ktp_alerts;

import std;
import math;
import kense_plugin_protocol;

const COND_CROSS_ABOVE:   i32 = 0;
const COND_CROSS_BELOW:   i32 = 1;
const COND_RSI_ABOVE:     i32 = 2;
const COND_RSI_BELOW:     i32 = 3;
const COND_FUNDING_ABOVE: i32 = 4;
const COND_FUNDING_BELOW: i32 = 5;
const COND_OBI_ABOVE:     i32 = 6;
const COND_EMA_CROSS_UP:  i32 = 7;

struct AlertRule {
    alert_id:          u8[..48] = "",
    symbol:            u8[..32] = "BTCUSDT",
    timeframe:         u8[..16] = "1h",
    cond_kind:         i32 = COND_CROSS_ABOVE,
    threshold:         f64 = 0.0,
    channel_id:        u8[..64] = "",
    channel_type:      i32 = 2, // 1=private, 2=group
    active:            bool = true,
    last_fired_bar_ms: i64 = 0,
    created_at_ms:     i64 = 0,
}

fn alert_cond_valid(cond_kind: i32) -> bool
    ensures bounded: !result || (cond_kind >= COND_CROSS_ABOVE && cond_kind <= COND_EMA_CROSS_UP)
    ensures complete: !(cond_kind >= COND_CROSS_ABOVE && cond_kind <= COND_EMA_CROSS_UP) || result
{
    cond_kind >= COND_CROSS_ABOVE && cond_kind <= COND_EMA_CROSS_UP
}

fn alert_should_fire_idempotent(last_fired_bar_ms: i64, cur_bar_ms: i64, triggered: bool) -> bool
    ensures requires_trigger: !result || triggered
    ensures positive_bar: !result || cur_bar_ms > 0
    ensures monotonic_bar: !result || cur_bar_ms > last_fired_bar_ms
    ensures complete: !(triggered && cur_bar_ms > 0 && cur_bar_ms > last_fired_bar_ms) || result
{
    triggered && cur_bar_ms > 0 && cur_bar_ms > last_fired_bar_ms
}

fn alert_channel_type_valid(ch_type: i32) -> bool
    ensures valid: !result || (ch_type == 1 || ch_type == 2)
    ensures complete: !(ch_type == 1 || ch_type == 2) || result
{
    ch_type == 1 || ch_type == 2
}

fn parse_cond_kind(raw: const u8[:]) -> i32 {
    if raw == "above" || raw == "cross_above" || raw == ">" { return COND_CROSS_ABOVE; }
    if raw == "below" || raw == "cross_below" || raw == "<" { return COND_CROSS_BELOW; }
    if raw == "rsi_above" || raw == "rsi>" { return COND_RSI_ABOVE; }
    if raw == "rsi_below" || raw == "rsi<" { return COND_RSI_BELOW; }
    if raw == "funding_above" || raw == "funding>" { return COND_FUNDING_ABOVE; }
    if raw == "funding_below" || raw == "funding<" { return COND_FUNDING_BELOW; }
    if raw == "obi_above" || raw == "obi>" { return COND_OBI_ABOVE; }
    if raw == "ema_cross_up" || raw == "ema_cross" { return COND_EMA_CROSS_UP; }
    -1
}

fn cond_kind_label(cond_kind: i32) -> const u8[:] {
    if cond_kind == COND_CROSS_ABOVE   { return "cross_above"; }
    if cond_kind == COND_CROSS_BELOW   { return "cross_below"; }
    if cond_kind == COND_RSI_ABOVE     { return "rsi_above"; }
    if cond_kind == COND_RSI_BELOW     { return "rsi_below"; }
    if cond_kind == COND_FUNDING_ABOVE { return "funding_above"; }
    if cond_kind == COND_FUNDING_BELOW { return "funding_below"; }
    if cond_kind == COND_OBI_ABOVE     { return "obi_above"; }
    if cond_kind == COND_EMA_CROSS_UP  { return "ema_cross_up"; }
    "unknown"
}

fn evaluate_alert_condition(
    cond_kind: i32,
    threshold: f64,
    prev_close: f64,
    cur_close: f64,
    cur_rsi: f64,
) -> bool {
    if !alert_cond_valid(cond_kind) || !is_finite(threshold) { return false; }
    if cond_kind == COND_CROSS_ABOVE {
        return threshold > 0.0 && prev_close < threshold && cur_close >= threshold;
    }
    if cond_kind == COND_CROSS_BELOW {
        return threshold > 0.0 && prev_close > threshold && cur_close <= threshold;
    }
    if cond_kind == COND_RSI_ABOVE {
        return is_finite(cur_rsi) && cur_rsi >= threshold;
    }
    if cond_kind == COND_RSI_BELOW {
        return is_finite(cur_rsi) && cur_rsi <= threshold;
    }
    false
}

fn evaluate_multifactor_alert(
    cond_kind: i32,
    threshold: f64,
    prev_close: f64,
    cur_close: f64,
    cur_rsi: f64,
    funding_bps: f64,
    obi: f64,
    ema_cross_up: bool,
) -> bool {
    if cond_kind <= COND_RSI_BELOW {
        return evaluate_alert_condition(cond_kind, threshold, prev_close, cur_close, cur_rsi);
    }
    if !alert_cond_valid(cond_kind) || !is_finite(threshold) { return false; }
    if cond_kind == COND_FUNDING_ABOVE { return is_finite(funding_bps) && funding_bps >= threshold; }
    if cond_kind == COND_FUNDING_BELOW { return is_finite(funding_bps) && funding_bps <= threshold; }
    if cond_kind == COND_OBI_ABOVE     { return is_finite(obi) && obi >= threshold; }
    if cond_kind == COND_EMA_CROSS_UP  { return ema_cross_up; }
    false
}
