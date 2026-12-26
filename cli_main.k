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
