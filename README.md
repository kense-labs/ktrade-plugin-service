# ktrade-plugin-service

100% Pure-K KTrade Analytics microservice (`:9010`) and `ktrade-cli` (`kcli`) shared by **KChat** and **KStudio**:
- Market Hub (Singleflight TTL bar cache over `ktrade-data`)
- 78-indicator + VPVR deterministic `AnalysisFactPack` & zero-hallucination AI narrative (`ktrade-core`)
- Sandboxed Pine strategy backtester (`kt_script::run_pine_script_sandboxed`)
- Idempotent `(alert_id, bar_open_time_ms)` condition alert engine (SQLite WAL + formally verified guard)
- Cross-host KStudio ↔ KChat recipe store & signed KChat card publisher
