import std;
import kboot_ddd;
import kboot_orm;
import ktrade_core;
import kense_plugin_protocol;
import ktrade_plugin_service from "..";

fn test_idempotent_alerts_and_analysis() {
    assert(ktp_alerts::alert_should_fire_idempotent(0, 1700000000000, true));
    assert(!ktp_alerts::alert_should_fire_idempotent(1700000000000, 1700000000000, true));
    assert(!ktp_alerts::alert_should_fire_idempotent(1700000000000, 1699999999000, true));
    assert(!ktp_alerts::alert_should_fire_idempotent(0, 1700000000000, false));
    assert(ktp_alerts::evaluate_alert_condition(ktp_alerts::COND_CROSS_ABOVE, 100.0, 99.0, 101.0, 55.0));
    assert(!ktp_alerts::evaluate_alert_condition(ktp_alerts::COND_CROSS_ABOVE, 100.0, 101.0, 102.0, 55.0));

    var hub = ktp_market::MarketHub { .. };
    var bars: kt_model::OHLCV[>..] = [];
    var src: u8[>..] = [];
    assert(ktp_market::hub_fetch_bars(hub, "btc", "1h", 120, 0, bars, src));
    assert(hub.cache_misses == 1 && hub.cache_hits == 0);
    assert(ktp_market::hub_fetch_bars(hub, "BTCUSDT", "1h", 120, 0, bars, src));
    assert(hub.cache_hits == 1);

    var pack = ktp_analysis::AnalysisFactPack { .. };
    assert(ktp_analysis::compute_fact_pack("BTCUSDT", "1h", src[..], bars[..], pack));
    assert(pack.valid && pack.last_close > 0.0 && pack.vpvr_poc > 0.0);

    var card = kplugin::PluginCardEnvelope { .. };
    ktp_analysis::build_ta_card(pack, "trade.ta", 1700000000000, card);
    var wire: u8[>..] = [];
    assert(kplugin::encode_card_envelope(card, wire));
    assert(wire.len <= kplugin::MAX_CARD_WIRE_BYTES);

    // SQLite WAL alert firing idempotency & recipe roundtrip
    let db, err = ktp_store::open_db("/tmp/ktrade_plugin_unit_test.db");
    assert(err.is_ok());
    defer kboot_orm::db_close(db);

    var rule = ktp_alerts::AlertRule { cond_kind: ktp_alerts::COND_CROSS_ABOVE, threshold: 90000.0, .. };
    kplugin::copy_trunc_str48(rule.alert_id, "al_test_1");
    assert(ktp_store::upsert_alert(db, rule));
    let bar_ms = kboot_ddd::now_ms();
    assert(ktp_store::record_alert_firing(db, "al_test_1", bar_ms, 91000.0, bar_ms));
    // Second firing on identical bar_ms MUST be rejected!
    assert(!ktp_store::record_alert_firing(db, "al_test_1", bar_ms, 91000.0, bar_ms + 10));

    var rjson: u8[>..] = [];
    kplugin::encode_trade_recipe_json(card.recipe, rjson);
    assert(ktp_store::save_recipe(db, "rec_test_1", "BTCUSDT", "1h", rjson[..], "plot(close)", bar_ms));
    var rjson2: u8[>..] = [];
    var pine2: u8[>..] = [];
    assert(ktp_store::load_recipe(db, "rec_test_1", rjson2, pine2));
    assert(pine2[..] == "plot(close)" && rjson2.len > 10);

    // P2 Institutional Risk & Backtest API smoke verification via verified kernels
    let plan = kt_risk::compute_fixed_risk_size(10000.0, 100, 100.0, 98.0, 104.0, 2.0, 0.005, true);
    assert(plan.allowed && abs(plan.risk_amount - 100.0) < 0.01 && abs(plan.rr_ratio - 2.0) < 0.01);
    assert(kt_risk::circuit_breaker_allow(100, 300, 400, 1000, 200, 500));
    assert(!kt_risk::circuit_breaker_allow(300, 300, 400, 1000, 200, 500));

    // P3 Multi-factor alerts, Screener, Formula spread & Paper OMS verification
    assert(ktp_alerts::alert_cond_valid(ktp_alerts::COND_FUNDING_ABOVE));
    assert(ktp_alerts::alert_cond_valid(ktp_alerts::COND_EMA_CROSS_UP));
    assert(ktp_alerts::evaluate_multifactor_alert(ktp_alerts::COND_FUNDING_ABOVE, 5.0, 0.0, 0.0, 50.0, 8.5, 0.0, false));
    assert(ktp_alerts::evaluate_multifactor_alert(ktp_alerts::COND_OBI_ABOVE, 0.4, 0.0, 0.0, 50.0, 0.0, 0.65, false));
    assert(ktp_alerts::evaluate_multifactor_alert(ktp_alerts::COND_EMA_CROSS_UP, 0.0, 0.0, 0.0, 50.0, 0.0, 0.0, true));

    // P5 Weighted Basket Hub + Portfolio Rebalance + Regime + Cross-Venue Carry + DeFiLlama + Read-Only Import
    var b_bars: kt_model::OHLCV[>..] = []; var b_src: u8[>..] = [];
    assert(ktp_market::hub_fetch_bars(hub, "0.5*NVDA + 0.5*AMD - SPY", "1D", 120, 0, b_bars, b_src));
    assert(b_bars.len == 120 && b_src[..] == "BASKET DEMO");
    let reg = kt_analytics::analyze_market_regime(bars[..], 8760.0);
    assert(reg.hurst >= 0.05 && reg.hurst <= 0.95);
    var carry = kt_analytics::VenueCarryReport { .. };
    kt_data::load_cross_venue_carry("BTCUSDT", false, carry);
    assert(carry.binance_px > 0.0);
    var m2 = kt_data::OnChainLiquiditySnapshot { .. };
    kt_data::load_defillama_liquidity(false, m2);
    assert(m2.valid && m2.total_stable_b > 100.0);
    var imp: kt_data::ImportedHolding[>..] = [];
    assert(kt_data::parse_holdings_csv("symbol,qty,avg_entry,market_px\nBTCUSDT,0.2,80000,85000\nNVDA,10,120,140\n", imp));
    assert(imp.len == 2);
}
