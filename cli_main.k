// KTrade Plugin CLI (`ktrade-cli`) — Pure-K `kcli` Interface for Agents, KChat & KStudio
import std;
import os;
import json;
import kcli;
import kboot_ddd;
import kboot_http;
import ktrade_core;
import ktrade_data;
import kense_plugin_protocol;
import src.domain.alert_rules;
import src.domain.analysis_summary;
import src.infrastructure.market_hub;

root struct CliOpts {
    @kcli::Flag("symbol", "Trading symbol, e.g. BTCUSDT, ETH-PERP, SOL")
    symbol: u8[>..] = [],
    @kcli::Flag("tf", "Candle timeframe, e.g. 15m, 1h, 4h, 1D")
    tf: u8[>..] = [],
    @kcli::Flag("script", "Pine script file path for backtest")
    script: u8[>..] = [],
    @kcli::Flag("server", "ktrade-plugin-service base URL (default http://127.0.0.1:9010)")
    @kcli::Env("KTRADE_PLUGIN_URL")
    server: u8[>..] = [],
    @kcli::Flag("target", "KChat target group/user ID for share")
    target: u8[>..] = [],
    @kcli::Flag("dry-run", "Validate inputs without side effects")
    dry_run: bool = false,
    @kcli::Flag("confirm", "Authorize mutating or externally visible action (alert/share)")
    confirm: bool = false,
    @kcli::Flag("institutional", "Run Pine v2 institutional friction backtest + WFO + Monte Carlo")
    institutional: bool = false,
    @kcli::Flag("json", "Emit machine-readable JSON")
    json_out: bool = false,
}

fn parse_host_port(url: const u8[:], host_out: u8[>..]&, port_out: i32&) {
    host_out.clear();
    port_out = 9010;
    var s = url;
    if starts_with(s, "http://") { s = s[7..]; }
    else if starts_with(s, "https://") { s = s[8..]; }
    let sl = find(s, "/");
    if sl >= 0 { s = s[..sl]; }
    let col = find(s, ":");
    if col > 0 {
        host_out.append(s[..col]);
        var acc: i64 = 0;
        var ok = true;
        for i in (col + 1)..s.len {
            if s[i] < '0' || s[i] > '9' { ok = false; break; }
            acc = acc * 10 + (s[i] - '0');
        }
        if ok && acc > 0 && acc <= 65535 { port_out = acc as! i32; }
    } else if s.len > 0 {
        host_out.append(s);
    } else {
        host_out.append("127.0.0.1");
    }
}

fn main() {
    var app = kcli::AppSpec { .. };
    kcli::app_init(app, "ktrade-cli", "0.1.0", "KTrade Analytics CLI for KChat, KStudio & Agents");
    kcli::register_fields_of<CliOpts>(app, 0, true);
    let c_schema   = kcli::ensure_command_path(app, "schema", "Print machine-readable plugin manifest and operations");
    let c_quote    = kcli::ensure_command_path(app, "quote", "Fetch deterministic quote & indicator summary");
    let c_ta       = kcli::ensure_command_path(app, "ta", "Run 78-indicator technical analysis + card envelope");
    let c_backtest = kcli::ensure_command_path(app, "backtest", "Run sandboxed Pine strategy backtest");
    let c_orderflow = kcli::ensure_command_path(app, "orderflow", "Fetch live L2 orderbook, OBI, liquidity walls & tape delta");
    let c_deriv     = kcli::ensure_command_path(app, "derivatives", "Fetch live perp Funding Rate, Open Interest & Basis");
    let c_risk      = kcli::ensure_command_path(app, "risk", "Compute formally verified position sizing, liquidation & portfolio VaR");
    let c_scan      = kcli::ensure_command_path(app, "scan", "Run cross-market multi-factor screener & 5-TF MTF confluence");
    let c_paper     = kcli::ensure_command_path(app, "paper", "Inspect or simulate local Paper OMS bracket order & journal");
    let c_options   = kcli::ensure_command_path(app, "options", "Fetch Deribit options IV smile, 25D skew, Max Pain & Dealer GEX");
    let c_fa        = kcli::ensure_command_path(app, "fa", "Fetch SEC EDGAR XBRL fundamentals & US Treasury yield curve");
    let c_portfolio = kcli::ensure_command_path(app, "portfolio", "Run multi-asset portfolio backtest & rebalancer (Risk Parity)");
    let c_brief     = kcli::ensure_command_path(app, "brief", "Emit Six-Axiom Zero-Hallucination AI Research Fact-Pack (TA+Carry+Options+FA+Regime+Risk)");
    let c_share    = kcli::ensure_command_path(app, "share", "Share chart/backtest card to KChat [--confirm]");

    var ctx = kcli::Context { .. };
    kcli::ctx_init_stdio(ctx);
    var inv = kcli::Invocation { .. };
    let argv = args();
    var out: u8[>..] = [];
    if argv.len <= 1 {
        kcli::render_help(app, 0, 100, false, out);
        write_stdout(out[..]);
        return;
    }
    var ok = kcli::parse_argv(app, argv[1..], inv);
    if ok && inv.action == kcli::ACTION_EXECUTE {
        var cfg: kcli::ConfigEntry[>..] = [];
        ok = kcli::resolve_and_check(app, ctx, cfg[..], inv);
    }
    if !ok {
        write_stderr("{\"ok\":false,\"error\":\"invalid_arguments\"}\n");
        exit(2);
    }
    if inv.action != kcli::ACTION_EXECUTE {
        let rc = kcli::handle_builtin_or_error(app, ctx, inv, true);
        exit(rc);
    }
    var opts = CliOpts { .. };
    if !kcli::bind_struct(app, inv, opts) {
        write_stderr("{\"ok\":false,\"error\":\"invalid_options\"}\n");
        exit(2);
    }

    var sym: u8[..32] = "BTCUSDT";
    if opts.symbol.len > 0 { let _ = kplugin::normalize_symbol(opts.symbol[..], sym); }
    var tf: u8[..16] = "1h";
    if opts.tf.len > 0 { kplugin::normalize_timeframe(opts.tf[..], tf); }

    if inv.command == c_schema {
        let m = kplugin::default_ktrade_manifest("http://127.0.0.1:9010");
        kplugin::encode_manifest_json(m, out);
        out.push('\n');
        write_stdout(out[..]);
        return;
    }

    if inv.command == c_orderflow {
        var ob = kt_orderflow::OrderBookL2 { .. };
        var ob_src: u8[>..] = [];
        var err: u8[>..] = [];
        if !kt_data::fetch_live_orderbook(sym[..], ob, ob_src, err) {
            write_stderr("{\"ok\":false,\"error\":\"orderflow_unavailable\"}\n");
            exit(1);
        }
        out.append("{\"ok\":true,\"symbol\":"); json::format_string(out, sym[..]);
        out.append(",\"source\":"); json::format_string(out, ob_src[..]);
        out.append(",\"bestBid\":"); kt_format::format_fixed(out, kt_orderflow::ob_best_bid(ob), 4);
        out.append(",\"bestAsk\":"); kt_format::format_fixed(out, kt_orderflow::ob_best_ask(ob), 4);
        out.append(",\"spreadBps\":"); kt_format::format_fixed(out, kt_orderflow::ob_spread_bps(ob), 3);
        out.append(",\"imbalanceTop10\":"); kt_format::format_fixed(out, kt_orderflow::ob_imbalance(ob, 10), 4);
        out.append("}\n");
        write_stdout(out[..]);
        return;
    }

    if inv.command == c_deriv {
        let qsym: const u8[:] = if opts.symbol.len > 0 { opts.symbol[..] } else { "BTC-PERP" };
        var snap = kt_model::DerivativePoint { .. };
        var hist: kt_model::DerivativePoint[>..] = [];
        var src: u8[>..] = [];
        var err: u8[>..] = [];
        if !kt_data::fetch_derivatives_snapshot(qsym, snap, hist, src, err) {
            write_stderr("{\"ok\":false,\"error\":\"derivatives_unavailable\"}\n");
            exit(1);
        }
        out.append("{\"ok\":true,\"symbol\":"); json::format_string(out, qsym);
        out.append(",\"source\":"); json::format_string(out, src[..]);
        out.append(",\"fundingRate\":"); kt_format::format_fixed(out, snap.funding_rate, 8);
        out.append(",\"openInterest\":"); kt_format::format_fixed(out, snap.open_interest, 4);
        out.append(",\"basisBps\":"); kt_format::format_fixed(out, snap.basis_bps, 3);
        out.append("}\n");
        write_stdout(out[..]);
        return;
    }

    if inv.command == c_risk {
        var bars: kt_model::OHLCV[>..] = [];
        kt_data::generate_fixture_bars(sym[..], tf[..], 240, bars);
        let entry = bars[bars.len - 1].close;
        let plan = kt_risk::compute_fixed_risk_size(10000.0, 100, entry, entry * 0.98, entry * 1.04, 2.0, 0.005, true);
        var b1: kt_model::OHLCV[>..] = [];
        var b2: kt_model::OHLCV[>..] = [];
        kt_data::generate_fixture_bars("ETHUSDT", tf[..], 240, b1);
        kt_data::generate_fixture_bars("NVDA", tf[..], 240, b2);
        var r0: f64[>..] = []; var r1: f64[>..] = []; var r2: f64[>..] = [];
        kt_risk::compute_returns_from_bars(bars[..], r0);
        kt_risk::compute_returns_from_bars(b1[..], r1);
        kt_risk::compute_returns_from_bars(b2[..], r2);
        var flat: f64[>..] = [];
        for v in r0 { flat.push(v); }
        for v in r1 { flat.push(v); }
        for v in r2 { flat.push(v); }
        var offs: i64[>..] = [0, r0.len, r0.len + r1.len];
        var lens: i64[>..] = [r0.len, r1.len, r2.len];
        var wts: f64[>..] = [0.5, 0.3, 0.2];
        var pr = kt_risk::PortfolioRiskReport { .. };
        kt_risk::compute_portfolio_risk(flat[..], offs[..], lens[..], wts[..], 0, 365.0, pr);

        out.append("{\"ok\":true,\"symbol\":"); json::format_string(out, sym[..]);
        out.append(",\"positionPlan\":{\"allowed\":"); out.append(if plan.allowed { "true" } else { "false" });
        out.append(",\"entry\":"); kt_format::format_fixed(out, entry, 4);
        out.append(",\"qty\":"); kt_format::format_fixed(out, plan.qty, 6);
        out.append(",\"notional\":"); kt_format::format_fixed(out, plan.notional, 2);
        out.append(",\"riskAmount\":"); kt_format::format_fixed(out, plan.risk_amount, 2);
        out.append(",\"rrRatio\":"); kt_format::format_fixed(out, plan.rr_ratio, 3);
        out.append(",\"liqPrice\":"); kt_format::format_fixed(out, plan.liq_price, 4);
        out.append("},\"portfolioRisk\":{\"var95Pct\":"); kt_format::format_fixed(out, pr.var_95_pct, 3);
        out.append(",\"cvar95Pct\":"); kt_format::format_fixed(out, pr.cvar_95_pct, 3);
        out.append(",\"var99Pct\":"); kt_format::format_fixed(out, pr.var_99_pct, 3);
        out.append(",\"annVolPct\":"); kt_format::format_fixed(out, pr.ann_vol_pct, 2);
        out.append("}}\n");
        write_stdout(out[..]);
        return;
    }

    if inv.command == c_scan {
        let syms: (const u8[:])[5] = ["BTCUSDT", "ETHUSDT", "SOLUSDT", "NVDA", "SPY"];
        let flt = kt_screen::ScanFilter { .. };
        var rows: kt_screen::ScanResultRow[>..] = [];
        for s in syms {
            var bars: kt_model::OHLCV[>..] = [];
            kt_data::generate_fixture_bars(s, tf[..], 240, bars);
            let r, ok = kt_screen::scan_symbol_bars(s, tf[..], bars[..], 0.0, flt);
            if ok { rows.push(r); }
        }
        kt_screen::sort_scan_rows(rows);
        out.append("{\"ok\":true,\"tf\":"); json::format_string(out, tf[..]);
        out.append(",\"results\":[");
        for i in 0..rows.len {
            if i > 0 { out.push(','); }
            out.append("{\"symbol\":"); json::format_string(out, rows[i].symbol[..]);
            out.append(",\"rsi14\":"); kt_format::format_fixed(out, rows[i].rsi_14, 2);
            out.append(",\"mtfScore\":"); format(out, rows[i].mtf_score);
            out.append(",\"signal\":"); json::format_string(out, rows[i].signal_label[..]);
            out.push('}');
        }
        out.append("]}\n");
        write_stdout(out[..]);
        return;
    }

    if inv.command == c_paper {
        var acc = kt_exec::PaperAccount { .. };
        kt_exec::oms_reset_account(acc, 10000.0);
        var bars: kt_model::OHLCV[>..] = [];
        kt_data::generate_fixture_bars(sym[..], tf[..], 60, bars);
        let px = bars[bars.len - 1].close;
        let oid = kt_exec::oms_submit_bracket_sized(acc, sym[..], tf[..], true, px, px * 0.98, px * 1.04, 0, kboot_ddd::now_ms());
        var jout: u8[>..] = [];
        kt_store::serialize_paper_account_json(acc, jout);
        out.append("{\"ok\":"); out.append(if oid > 0 { "true" } else { "false" });
        out.append(",\"orderId\":"); format(out, oid);
        out.append(",\"account\":"); out.append(jout[..]);
        out.append("}\n");
        write_stdout(out[..]);
        return;
    }

    if inv.command == c_options {
        var surf = kt_options::OptionSurfaceSummary { .. };
        var osrc: u8[>..] = [];
        kt_data::load_option_surface(sym[..], 85000.0, 0.56, false, kboot_ddd::now_ms(), surf, osrc);
        out.append("{\"ok\":true,\"underlying\":"); json::format_string(out, surf.underlying[..]);
        out.append(",\"source\":"); json::format_string(out, osrc[..]);
        out.append(",\"atmIvPct\":"); kt_format::format_fixed(out, surf.atm_iv * 100.0, 2);
        out.append(",\"skew25dPct\":"); kt_format::format_fixed(out, surf.skew_25d, 2);
        out.append(",\"maxPain\":"); kt_format::format_fixed(out, surf.max_pain, 2);
        out.append(",\"zeroGammaFlip\":"); kt_format::format_fixed(out, surf.zero_gamma_flip, 2);
        out.append(",\"totalNetGexUsd\":"); kt_format::format_fixed(out, surf.total_net_gex, 2);
        out.append("}\n");
        write_stdout(out[..]);
        return;
    }

    if inv.command == c_fa {
        let qsym: const u8[:] = if opts.symbol.len > 0 { sym[..] } else { "NVDA" };
        var fa = kt_data::FundamentalSnapshot { .. };
        kt_data::load_fundamentals_with_fallback(qsym, 140.0, false, fa);
        var yc = kt_data::YieldCurveSnapshot { .. };
        kt_data::load_treasury_yield_curve(false, yc);
        out.append("{\"ok\":true,\"valid\":"); out.append(if fa.valid { "true" } else { "false" });
        out.append(",\"symbol\":"); json::format_string(out, fa.symbol[..]);
        out.append(",\"source\":"); json::format_string(out, fa.source_label[..]);
        out.append(",\"ttmRevenueB\":"); kt_format::format_fixed(out, fa.ttm_revenue_b, 2);
        out.append(",\"peRatio\":"); kt_format::format_fixed(out, fa.pe_ratio, 2);
        out.append(",\"fcfYieldPct\":"); kt_format::format_fixed(out, fa.fcf_yield_pct, 2);
        out.append(",\"yieldRegime\":"); json::format_string(out, yc.regime[..]);
        out.append("}\n");
        write_stdout(out[..]);
        return;
    }

    if inv.command == c_portfolio {
        let psyms: (const u8[:])[4] = ["BTCUSDT", "ETHUSDT", "NVDA", "SPY"];
        var flat_bars: kt_model::OHLCV[>..] = [];
        var offs: i64[>..] = [];
        var lens: i64[>..] = [];
        for s in psyms {
            var b: kt_model::OHLCV[>..] = [];
            kt_data::generate_fixture_bars(s, tf[..], 240, b);
            offs.push(flat_bars.len);
            lens.push(b.len);
            for bar in b { flat_bars.push(bar); }
        }
        var prep = kt_portfolio::PortfolioBacktestReport { .. };
        let pcfg = kt_portfolio::PortfolioBacktestConfig { scheme: kt_portfolio::AllocScheme.RiskParityInvVol, rebal_cadence_bars: 24, .. };
        kt_portfolio::run_portfolio_rebalance(flat_bars[..], offs[..], lens[..], 0, 8760.0, pcfg, prep);
        out.append("{\"ok\":true,\"scheme\":\"Risk Parity\",\"assetCount\":"); format(out, prep.asset_count);
        out.append(",\"rebalanceCount\":"); format(out, prep.rebalance_count);
        out.append(",\"netPnlPct\":"); kt_format::format_fixed(out, prep.net_pnl_pct, 2);
        out.append(",\"cagrPct\":"); kt_format::format_fixed(out, prep.cagr_pct, 2);
        out.append(",\"sharpeRatio\":"); kt_format::format_fixed(out, prep.sharpe_ratio, 3);
        out.append(",\"alphaPct\":"); kt_format::format_fixed(out, prep.alpha_pct, 2);
        out.append(",\"maxDrawdownPct\":"); kt_format::format_fixed(out, prep.max_drawdown_pct, 2);
        out.append(",\"totalFees\":"); kt_format::format_fixed(out, prep.total_fees, 2);
        out.append("}\n");
        write_stdout(out[..]);
        return;
    }

    if inv.command == c_brief {
        var bars: kt_model::OHLCV[>..] = [];
        kt_data::generate_fixture_bars(sym[..], tf[..], 260, bars);
        var pack = ktp_analysis::AnalysisFactPack { .. };
        let _ = ktp_analysis::compute_fact_pack(sym[..], tf[..], "DEMO FIXTURE", bars[..], pack);
        let px = if pack.last_close > 0.0 { pack.last_close } else { 100.0 };
        var carry = kt_analytics::VenueCarryReport { .. };
        kt_data::load_cross_venue_carry(sym[..], false, carry);
        var m2 = kt_data::OnChainLiquiditySnapshot { .. };
        kt_data::load_defillama_liquidity(false, m2);
        var surf = kt_options::OptionSurfaceSummary { .. }; var osrc: u8[>..] = [];
        kt_data::load_option_surface(sym[..], px, 0.56, false, kboot_ddd::now_ms(), surf, osrc);
        var fa = kt_data::FundamentalSnapshot { .. };
        kt_data::load_fundamentals_with_fallback(sym[..], px, false, fa);
        var yc = kt_data::YieldCurveSnapshot { .. };
        kt_data::load_treasury_yield_curve(false, yc);
        let reg = kt_analytics::analyze_market_regime(bars[..], 8760.0);
        let plan = kt_risk::compute_fixed_risk_size(10000.0, 100, px, px * 0.98, px * 1.04, 2.0, 0.005, true);
        out.append("{\"ok\":true,\"axioms\":6,\"symbol\":"); json::format_string(out, sym[..]);
        out.append(",\"lastClose\":"); kt_format::format_fixed(out, px, 2);
        out.append(",\"rsi14\":"); kt_format::format_fixed(out, pack.rsi14, 2);
        out.append(",\"regime\":"); json::format_string(out, reg.current_label[..]);
        out.append(",\"hurst\":"); kt_format::format_fixed(out, reg.hurst, 3);
        out.append(",\"carrySignal\":"); json::format_string(out, carry.signal_label[..]);
        out.append(",\"annFundingPct\":"); kt_format::format_fixed(out, carry.ann_funding_pct, 2);
        out.append(",\"stablecoinM2B\":"); kt_format::format_fixed(out, m2.total_stable_b, 2);
        out.append(",\"atmIvPct\":"); kt_format::format_fixed(out, surf.atm_iv * 100.0, 2);
        out.append(",\"yieldRegime\":"); json::format_string(out, yc.regime[..]);
        out.append(",\"verifiedQty\":"); kt_format::format_fixed(out, plan.qty, 6);
        out.append("}\n");
        write_stdout(out[..]);
        return;
    }

    if inv.command == c_quote || inv.command == c_ta {
        if opts.dry_run {
            write_stdout(str("{\"ok\":true,\"dryRun\":true,\"symbol\":\"", sym[..], "\",\"tf\":\"", tf[..], "\"}\n"));
            return;
        }
        var hub = ktp_market::MarketHub { .. };
        var bars: kt_model::OHLCV[>..] = [];
        var src: u8[>..] = [];
        if !ktp_market::hub_fetch_bars(hub, sym[..], tf[..], 240, 0, bars, src) {
            write_stderr("{\"ok\":false,\"error\":\"market_unavailable\"}\n");
            exit(1);
        }
        var pack = ktp_analysis::AnalysisFactPack { .. };
        let _ = ktp_analysis::compute_fact_pack(sym[..], tf[..], src[..], bars[..], pack);
        var fp: u8[>..] = [];
        ktp_analysis::format_fact_pack_json(pack, fp);
        var card = kplugin::PluginCardEnvelope { .. };
        ktp_analysis::build_ta_card(pack, if inv.command == c_quote { "trade.quote" } else { "trade.ta" }, kboot_ddd::now_ms(), card);
        var wire: u8[>..] = [];
        let _ = kplugin::encode_card_envelope(card, wire);
        out.append("{\"ok\":true,\"facts\":"); out.append(fp[..]);
        out.append(",\"card\":"); out.append(wire[..]);
        out.append("}\n");
        write_stdout(out[..]);
        return;
    }

    if inv.command == c_backtest {
        var pine_src: u8[>..] = [];
        if opts.script.len > 0 {
            if !os::read_file(opts.script[..], pine_src) {
                write_stderr("{\"ok\":false,\"error\":\"script_read_failed\"}\n");
                exit(1);
            }
        } else {
            pine_src.append("strategy(\"EMA Cross\", overlay=true)\nfast = ta.ema(close, 9)\nslow = ta.ema(close, 21)\nplot(fast, color=#22C55E)\nstrategy.entry(\"L\", strategy.long, when=ta.crossover(fast, slow))\nstrategy.close(\"L\", when=ta.crossunder(fast, slow))");
        }
        if opts.dry_run {
            write_stdout(str("{\"ok\":true,\"dryRun\":true,\"symbol\":\"", sym[..], "\",\"tf\":\"", tf[..], "\",\"scriptBytes\":", pine_src.len, "}\n"));
            return;
        }
        if opts.institutional {
            var bars_i: kt_model::OHLCV[>..] = [];
            kt_data::generate_fixture_bars(sym[..], tf[..], 360, bars_i);
            let cfg_i = kt_backtest::BacktestConfig {
                initial_capital: 10000.0, taker_fee_bps: 5.0, slippage_bps: 3.0,
                stop_loss_pct: 2.5, take_profit_pct: 5.0, risk_per_trade_bps: 100, ..
            };
            var ar_i = kt_model::IndicatorArena { .. };
            var in_i = kt_model::IndicatorInstance { overlay: true, is_script: true, .. };
            var an_i = kt_backtest::BacktestAnalytics { .. };
            var is_i: kt_script::PineInputSpec[8] = [kt_script::PineInputSpec { .. }; 8];
            var ic_i: i64 = 0;
            let d_i = kt_script::run_pine_strategy_institutional(pine_src[..], bars_i[..], cfg_i, kt_script::PineLimits { .. }, in_i, ar_i, an_i, is_i, ic_i);
            if !d_i.ok {
                write_stderr(str("{\"ok\":false,\"error\":\"", d_i.message[..], "\",\"line\":", d_i.line_num, "}\n"));
                exit(1);
            }
            var fasts: i64[>..] = [5, 9, 13]; var slows: i64[>..] = [18, 25, 35];
            var wfo = kt_backtest::WalkForwardReport { .. };
            kt_backtest::run_ema_walk_forward(bars_i[..], 3, 70, fasts[..], slows[..], cfg_i, wfo);
            let mc = kt_backtest::run_monte_carlo_trades(an_i.trades[..], 10000.0, 200, 25.0, 42);
            out.append("{\"ok\":true,\"mode\":\"institutional\",\"totalTrades\":"); format(out, an_i.total_trades);
            out.append(",\"netPnlPct\":"); kt_format::format_fixed(out, an_i.net_pnl_pct, 2);
            out.append(",\"sharpeRatio\":"); kt_format::format_fixed(out, an_i.sharpe_ratio, 3);
            out.append(",\"sortinoRatio\":"); kt_format::format_fixed(out, an_i.sortino_ratio, 3);
            out.append(",\"maxDrawdownPct\":"); kt_format::format_fixed(out, an_i.max_drawdown_pct, 2);
            out.append(",\"totalFees\":"); kt_format::format_fixed(out, an_i.total_fees, 2);
            out.append(",\"wfoOosPnlPct\":"); kt_format::format_fixed(out, wfo.oos_net_pnl_pct, 2);
            out.append(",\"mcDdP95Pct\":"); kt_format::format_fixed(out, mc.dd_p95_pct, 2);
            out.append(",\"mcRuinProbPct\":"); kt_format::format_fixed(out, mc.ruin_prob_pct, 2);
            out.append("}\n");
            write_stdout(out[..]);
            return;
        }
        var bars: kt_model::OHLCV[>..] = [];
        kt_data::generate_fixture_bars(sym[..], tf[..], 260, bars);
        var arena = kt_model::IndicatorArena { .. };
        var inst = kt_model::IndicatorInstance { overlay: true, is_script: true, .. };
        var rep = kt_script::BacktestReport { .. };
        var ins: kt_script::PineInputSpec[8] = [kt_script::PineInputSpec { .. }; 8];
        var inc: i64 = 0;
        let diag = kt_script::run_pine_script_sandboxed(pine_src[..], bars[..], kt_script::PineLimits { .. }, inst, arena, rep, ins, inc);
        if !diag.ok {
            write_stderr(str("{\"ok\":false,\"error\":\"", diag.message[..], "\",\"line\":", diag.line_num, "}\n"));
            exit(1);
        }
        var card = kplugin::PluginCardEnvelope { .. };
        ktp_analysis::build_backtest_card(sym[..], tf[..], "DEMO FIXTURE", "Pine Strategy", rep, "cli_local", kboot_ddd::now_ms(), card);
        var wire: u8[>..] = [];
        let _ = kplugin::encode_card_envelope(card, wire);
        out.append("{\"ok\":true,\"totalTrades\":"); format(out, rep.total_trades);
        out.append(",\"netPnlPct\":"); kt_format::format_fixed(out, rep.net_pnl_pct, 2);
        out.append(",\"card\":"); out.append(wire[..]);
        out.append("}\n");
        write_stdout(out[..]);
        return;
    }

    if inv.command == c_share {
        if opts.target.len == 0 {
            write_stderr("{\"ok\":false,\"error\":\"missing_target\"}\n");
            exit(2);
        }
        if opts.dry_run {
            write_stdout(str("{\"ok\":true,\"dryRun\":true,\"target\":\"", opts.target[..], "\",\"symbol\":\"", sym[..], "\"}\n"));
            return;
        }
        if !opts.confirm {
            write_stderr("{\"ok\":false,\"error\":\"confirmation_required\",\"hint\":\"Pass --confirm to publish externally to KChat\"}\n");
            exit(2);
        }
        var h: u8[>..] = [];
        var p: i32 = 9010;
        parse_host_port(if opts.server.len > 0 { opts.server[..] } else { "http://127.0.0.1:9010" }, h, p);
        var body: u8[>..] = [];
        body.append("{\"targetId\":"); json::format_string(body, opts.target[..]);
        body.append(",\"symbol\":"); json::format_string(body, sym[..]);
        body.append(",\"tf\":"); json::format_string(body, tf[..]);
        body.push('}');
        var rh: u8[>..] = [];
        var rb: u8[>..] = [];
        let st = kboot_http::client_request(h[..], p, "POST", "/v1/share/to-kchat", "application/json", "", body[..], 5000, rh, rb);
        if st < 200 || st >= 300 {
            write_stderr(str("{\"ok\":false,\"status\":", st, ",\"body\":", if rb.len > 0 { rb[..] } else { "\"\"" }, "}\n"));
            exit(1);
        }
        write_stdout(rb[..]);
        write_stdout("\n");
        return;
    }
}
