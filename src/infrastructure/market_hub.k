// KTrade Plugin Service Infrastructure — Coalesced TTL Market Bar Cache (Singleflight Hub)
namespace ktp_market;

import std;
import kboot_ddd;
import ktrade_core;
import ktrade_data;
import kense_plugin_protocol;

const MAX_CACHE_ENTRIES: i64 = 32;
const LIVE_TTL_MS:       i64 = 5000;
const DEMO_TTL_MS:       i64 = 30000;

struct CacheEntry {
    in_use:       bool = false,
    live:         bool = false,
    symbol:       u8[..48] = "",
    timeframe:    u8[..16] = "",
    source_badge: u8[..32] = "",
    fetched_ms:   i64 = 0,
    start_idx:    i64 = 0,
    bar_len:      i64 = 0,
}

root struct MarketHub {
    default_live:        bool = false,
    allow_demo_fallback: bool = true,
    entries:             CacheEntry[32] = [CacheEntry { .. }; 32],
    bar_pool:            kt_model::OHLCV[>..] = [],
    cache_hits:          i64 = 0,
    cache_misses:        i64 = 0,
}

fn hub_find_entry(hub: const MarketHub&, sym: const u8[:], tf: const u8[:], live: bool) -> i64 {
    for i in 0..MAX_CACHE_ENTRIES {
        if hub.entries[i].in_use
            && hub.entries[i].live == live
            && hub.entries[i].symbol[..] == sym
            && hub.entries[i].timeframe[..] == tf
        {
            return i;
        }
    }
    -1
}

fn hub_evict_if_needed(hub: MarketHub&) {
    if hub.bar_pool.len > 32000 {
        hub.bar_pool.clear();
        for i in 0..MAX_CACHE_ENTRIES {
            hub.entries[i].in_use = false;
        }
    }
}

fn hub_fetch_bars(
    hub: MarketHub&,
    raw_symbol: const u8[:],
    raw_tf: const u8[:],
    limit: i64,
    live_override: i32, // -1 = default, 0 = demo, 1 = live
    out_bars: kt_model::OHLCV[>..]&,
    source_out: u8[>..]&,
) -> bool {
    var sym: u8[..48] = "";
    if kt_model::is_basket_symbol(raw_symbol) || kt_model::is_formula_symbol(raw_symbol) {
        sym.append(raw_symbol[0..min(raw_symbol.len, 48)]);
    } else {
        var norm32: u8[..32] = "";
        if !kplugin::normalize_symbol(raw_symbol, norm32) {
            kplugin::copy_trunc_str32(norm32, "BTCUSDT");
        }
        sym.append(norm32[..]);
    }
    var tf: u8[..16] = "";
    kplugin::normalize_timeframe(if raw_tf.len > 0 { raw_tf } else { "1h" }, tf);

    let live = if live_override < 0 { hub.default_live } else { live_override > 0 };
    let count = clamp(limit, 32, 500);
    let now = kboot_ddd::now_ms();
    let ttl = if live { LIVE_TTL_MS } else { DEMO_TTL_MS };

    let slot = hub_find_entry(hub, sym[..], tf[..], live);
    if slot >= 0 {
        let e = hub.entries[slot];
        if now - e.fetched_ms <= ttl && e.bar_len >= count && e.start_idx + e.bar_len <= hub.bar_pool.len {
            hub.cache_hits += 1;
            out_bars.clear();
            let s0 = e.start_idx + (e.bar_len - count);
            for i in s0..(e.start_idx + e.bar_len) {
                out_bars.push(hub.bar_pool[i]);
            }
            source_out.clear();
            source_out.append(e.source_badge[..]);
            return true;
        }
    }

    hub.cache_misses += 1;
    out_bars.clear();
    source_out.clear();
    let fetch_n = max(count, 240);
    let ok = kt_data::fetch_bars_unified(sym[..], tf[..], fetch_n, live, hub.allow_demo_fallback, out_bars, source_out);
    if !ok || out_bars.len == 0 { return false; }

    hub_evict_if_needed(hub);
    var dst = hub_find_entry(hub, sym[..], tf[..], live);
    if dst < 0 {
        var oldest_ms = now + 1;
        dst = 0;
        for i in 0..MAX_CACHE_ENTRIES {
            if !hub.entries[i].in_use { dst = i; break; }
            if hub.entries[i].fetched_ms < oldest_ms {
                oldest_ms = hub.entries[i].fetched_ms;
                dst = i;
            }
        }
    }

    let start_idx = hub.bar_pool.len;
    for b in out_bars { hub.bar_pool.push(b); }
    var ent = CacheEntry {
        in_use: true,
        live: live,
        fetched_ms: now,
        start_idx: start_idx,
        bar_len: out_bars.len,
        ..
    };
    ent.symbol.append(sym[0..min(sym.len, 48)]);
    kplugin::copy_trunc_str16(ent.timeframe, tf[..]);
    kplugin::copy_trunc_str32(ent.source_badge, source_out[..]);
    hub.entries[dst] = ent;

    if out_bars.len > count {
        let trim_n = out_bars.len - count;
        var sliced: kt_model::OHLCV[>..] = [];
        for i in trim_n..out_bars.len { sliced.push(out_bars[i]); }
        out_bars.clear();
        for b in sliced { out_bars.push(b); }
    }
    true
}
