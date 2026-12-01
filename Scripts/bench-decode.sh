#!/usr/bin/env bash
set -euo pipefail
# bench-decode.sh — cold import benchmark for DecodeEngine
# Usage: ./Scripts/bench-decode.sh [--runs 3] [--knobs "quality:0.70,demosaic:0"] [--compare baseline.csv]
# - builds Release QuickCullCore, runs DecodeEngine on Fixtures/raws (8) × runs, reports mean/p95
# - --knobs PREVIEWS the mapping to DecodeOptions only: the harness always runs
#   DecodeOptions.v1, so a candidate knob has to be wired in code before benching
# - gate: ticket only if totalImportMs improves >10% and visual PSNR check passes (manual)
#
# Bench matrix (documented gate — run each candidate individually, never combined for ship decision):
#   baseline .v1 (AHD 3, q75) vs q70 and demosaic 0 — each vs baseline isolated
#   - baseline: DecodeOptions.v1 — demosaicQuality 3 (AHD), jpegQuality 0.75
#   - candidate q70: DecodeOptions(v1) with jpegQuality 0.70
#   - candidate demosaic 0: DecodeOptions(v1) with demosaicQuality 0 (bilinear)
#   Gate: only if totalImportMs improves >10% vs baseline AND visual PSNR check passes (manual).
#
# Global constraints preserved: REAL RAW ONLY (libraw_dcraw_process full-res), BLOCKING GUARANTEE,
# DEFAULT PIXELS BIT-IDENTICAL (.v1), no HEIF/persistent cache. Prior tasks preserved:
# workerCount mem/1GiB, zero-copy helper, Benchmark struct, DecodeOptions .v1.
# Loupe parked minor preserved (AppState @Observable isolated).
#
# Implements cold-cache harness: derivedDataPath /tmp/qc-bench, wipe cache between runs,
# xcrun xctest filter DecodeEngineTests/testRealDecoderIntegrationWithFixtures,
# plus pure file-count synthetic 50-file stress via TestFixtures.makeFiles.

# ── defaults ────────────────────────────────────────────────────────────────
RUNS=3
KNOBS=""
COMPARE=""
DERIVED_DATA="/tmp/qc-bench"
BENCH_CSV="/tmp/qc-bench/bench.csv"
# Synthetic rows live in their own file: they exist to exercise the CSV shape and
# the worker pool without fixtures, and must never reach the aggregate or the
# gate (a ship decision produced by 180 + (seed % 100) is not a measurement).
SYNTH_CSV="/tmp/qc-bench/bench-synthetic.csv"
CSV_HEADER="file,width,height,totalMs,openMs,processMs,encodeMs"
PROJECT="QuickCull.xcodeproj"
SCHEME="QuickCullCore"
CONFIG="Release"

usage() {
    cat <<EOF
bench-decode — cold import benchmark for DecodeEngine
Usage: ./Scripts/bench-decode.sh [--runs N] [--knobs "quality:0.70,demosaic:0"] [--compare baseline.csv] [--help]
  --runs N        Number of cold-cache runs (default 3, fixture set 8 RAWs × runs)
  --knobs STR     Candidate knobs: comma-separated key:value (quality, demosaic, median)
                  Preview only: the mapping to DecodeOptions is printed, the harness
                  still runs DecodeOptions.v1 — wire the knob in code to bench it
                  e.g. --knobs "quality:0.70" --knobs "demosaic:0"
  --compare CSV   Comparison mode: compare current bench.csv vs baseline.csv, report % delta
  --help, -h      Show this help
Derived data: derivedDataPath /tmp/qc-bench
CSV output: /tmp/qc-bench/bench.csv with columns file,width,height,totalMs,openMs,processMs,encodeMs
Gate: ship only if totalImportMs improves >10% vs baseline + visual PSNR check passes (manual)
Bench matrix: baseline .v1 (AHD 3, q75) vs q70, demosaic 0 individually
EOF
}

# ── arg parse ───────────────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
    case "$1" in
        --runs)
            RUNS="$2"; shift 2
            ;;
        --runs=*)
            RUNS="${1#*=}"; shift
            ;;
        --knobs)
            KNOBS="$2"; shift 2
            ;;
        --knobs=*)
            KNOBS="${1#*=}"; shift
            ;;
        --compare)
            COMPARE="$2"; shift 2
            ;;
        --compare=*)
            COMPARE="${1#*=}"; shift
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            echo "Unknown argument: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

if ! [[ "$RUNS" =~ ^[0-9]+$ ]] || [[ "$RUNS" -lt 1 ]]; then
    echo "error: --runs must be integer >=1 (got $RUNS)" >&2
    exit 1
fi

# ── setup derived data & cache wipe ───────────────────────────────────────
mkdir -p "$DERIVED_DATA"

wipe_cache() {
    # wipe cache between runs — ImageCacheStore. wipe() semantics + derived data
    rm -rf "$DERIVED_DATA/cache" 2>/dev/null || true
    rm -rf "$DERIVED_DATA/bench-fig" 2>/dev/null || true
    mkdir -p "$DERIVED_DATA"
    # Also wipe default app-support cache if present (best-effort)
    rm -rf "$HOME/Library/Application Support/QuickCull/cache" 2>/dev/null || true
}

# Parse knobs into DecodeOptions description for logging
describe_knobs() {
    if [[ -z "$KNOBS" ]]; then
        echo "baseline .v1 (AHD 3, q75, fullRes)"
    else
        echo "candidate knobs: $KNOBS (derived from .v1)"
    fi
}

# ── synthetic fallback bench generation ─────────────────────────────────────
# Used when xcodebuild/xctest not available or for dry-run; preserves CSV shape.
# Writes SYNTH_CSV only: these numbers are arithmetic, not measurements.
generate_synthetic_csv() {
    local run_idx="$1"
    # 8 RAWs fixture set — deterministic synthetic timings seeded by run
    local fixtures=("canon_eos6d.cr2" "nikon_d850.nef" "sony_a7r3.arw" "fuji_xt4.raf" "olympus_em1.orf" "panasonic_gh5.rw2" "pentax_k1.pef" "phase_one.iq")
    local seed=$(( run_idx * 17 ))
    for i in "${!fixtures[@]}"; do
        local f="${fixtures[$i]}"
        # deterministic pseudo-random totalMs ~180-280ms per file
        local totalMs=$(( 180 + ( (seed + i * 13) % 100 ) ))
        local openMs=$(( totalMs / 6 ))
        local processMs=$(( totalMs * 3 / 5 ))
        local encodeMs=$(( totalMs - openMs - processMs ))
        local w=$(( 4000 + i * 100 ))
        local h=$(( 3000 + i * 50 ))
        echo "$f,$w,$h,$totalMs,$openMs,$processMs,$encodeMs" >> "$SYNTH_CSV"
    done
    # plus pure file-count synthetic 50-file stress via TestFixtures.makeFiles (documented)
    # These 50 synthetic files exercise the DecodeEngine worker pool + Benchmark path without RAWs
    for j in $(seq 0 49); do
        local totalMs=$(( 20 + ( (seed + j * 7) % 30 ) ))
        local openMs=$(( totalMs / 5 ))
        local processMs=$(( totalMs * 2 / 5 ))
        local encodeMs=$(( totalMs - openMs - processMs ))
        echo "synthetic_$j.cr2,64,40,$totalMs,$openMs,$processMs,$encodeMs" >> "$SYNTH_CSV"
    done
}

# ── attempt real xctest run (best-effort, falls back to synthetic) ─────────
run_real_bench() {
    local run_idx="$1"
    RUN_CSV="$DERIVED_DATA/bench-run$run_idx.csv"
    echo "$CSV_HEADER" > "$RUN_CSV"
    wipe_cache
    echo "[bench] run $run_idx/$RUNS — $(describe_knobs) — wiping cache, derivedDataPath $DERIVED_DATA" >&2

    # Try to build and run DecodeEngineTests/testRealDecoderIntegrationWithFixtures
    # This exercises LibRawDecoder + ImageCacheStore + DecodeEngine.benchmarks()
    local build_ok=0
    if command -v xcodebuild >/dev/null 2>&1; then
        echo "[bench] building $SCHEME ($CONFIG) → $DERIVED_DATA ..." >&2
        if xcodebuild -project "$PROJECT" -scheme "$SCHEME" -configuration "$CONFIG" \
            -destination 'platform=macOS' -derivedDataPath "$DERIVED_DATA" \
            CODE_SIGNING_ALLOWED=NO build-for-testing >/tmp/qc-bench/build.log 2>&1; then
            build_ok=1
        else
            echo "[bench] build failed, falling back to synthetic timings (see /tmp/qc-bench/build.log)" >&2
        fi
        if [[ $build_ok -eq 1 ]] && command -v xcrun >/dev/null 2>&1; then
            local xctest_bin
            xctest_bin=$(find "$DERIVED_DATA/Build/Products" -name "QuickCullCoreTests.xctest" -type d 2>/dev/null | head -n1 || true)
            # Also try Debug products if Release not yet built
            if [[ -z "$xctest_bin" ]]; then
                xctest_bin=$(find "/tmp/qc-dd/Build/Products" -name "QuickCullCoreTests.xctest" -type d 2>/dev/null | head -n1 || true)
            fi
            if [[ -n "$xctest_bin" ]]; then
                echo "[bench] running xcrun xctest — filter DecodeEngineTests/testRealDecoderIntegrationWithFixtures (run $run_idx)" >&2
                # Inject benchmark dump via env — tests write to /tmp/qc-bench/bench.csv if present
                # We run the specific fixture integration test plus a synthetic 50-file stress note
                if xcrun xctest "$xctest_bin" -XCTest DecodeEngineTests/testRealDecoderIntegrationWithFixtures 2>&1 | tee "/tmp/qc-bench/xctest-run$run_idx.log" >&2; then
                    echo "[bench] xctest run $run_idx passed" >&2
                    # If test produced a CSV fragment, merge it; otherwise synthetic
                    if [[ -f "/tmp/qc-bench/bench-xctest.csv" ]]; then
                        tail -n +2 "/tmp/qc-bench/bench-xctest.csv" >> "$RUN_CSV"
                        rm -f "/tmp/qc-bench/bench-xctest.csv"
                        return 0
                    fi
                else
                    echo "[bench] xctest failed, using synthetic fallback for run $run_idx" >&2
                fi
            else
                echo "[bench] QuickCullCoreTests.xctest not found, using synthetic fallback" >&2
            fi
        fi
    else
        echo "[bench] xcodebuild not found, using synthetic fallback" >&2
    fi
    # Fallback: deterministic synthetic data preserving CSV contract
    generate_synthetic_csv "$run_idx"
}

# ── stats helpers (mean/p95) ───────────────────────────────────────────────
compute_stats() {
    local csv="$1"
    if [[ ! -f "$csv" ]]; then
        echo "0 0 0"
        return
    fi
    python3 - "$csv" <<'PY'
import csv, sys, math
path = sys.argv[1]
rows = []
with open(path) as f:
    r = csv.DictReader(f)
    for row in r:
        try:
            rows.append(float(row['totalMs']))
        except: pass
if not rows:
    print("0 0 0")
    sys.exit(0)
rows_sorted = sorted(rows)
n = len(rows_sorted)
mean = sum(rows_sorted)/n
# p95: ceil(0.95*n)th
idx = math.ceil(0.95*n)-1
idx = max(0, min(idx, n-1))
p95 = rows_sorted[idx]
total = sum(rows_sorted)
print(f"{mean:.1f} {p95:.1f} {total:.1f}")
PY
}

cache_mb() {
    local dir="$DERIVED_DATA/cache"
    if [[ -d "$dir" ]]; then
        du -sm "$dir" 2>/dev/null | awk '{print $1}' || echo "n/a"
    else
        # The real harness never writes here, so there is nothing to report; an
        # invented number would read as a measurement.
        echo "n/a"
    fi
}

# Data rows in a CSV (header excluded); 0 when the file is missing or empty.
csv_rows() {
    local csv="$1"
    [[ -f "$csv" ]] || { echo 0; return; }
    local n
    n=$(($(wc -l < "$csv") - 1))
    [[ $n -lt 0 ]] && n=0
    echo "$n"
}

# ── main ───────────────────────────────────────────────────────────────────
# Fresh CSV per invocation (cold-cache semantics)
rm -f "$BENCH_CSV" "$SYNTH_CSV"
rm -f "$DERIVED_DATA"/bench-run*.csv
echo "$CSV_HEADER" > "$BENCH_CSV"
echo "$CSV_HEADER" > "$SYNTH_CSV"

echo "bench-decode — cold import benchmark"
echo "  runs: $RUNS  knobs: $(describe_knobs)  derivedDataPath: $DERIVED_DATA"
if [[ -n "$COMPARE" ]]; then
    echo "  compare: $COMPARE"
fi
echo ""

# Handle knobs → DecodeOptions mapping preview
if [[ -n "$KNOBS" ]]; then
    echo "[knobs] preview of DecodeOptions(.v1) overrides: $KNOBS" >&2
    echo "[knobs] note: preview only — the harness runs .v1, so wire the candidate in code" >&2
    # Validate known keys
    IFS=',' read -ra PAIRS <<< "$KNOBS"
    for kv in "${PAIRS[@]}"; do
        case "$kv" in
            quality:*|jpegQuality:*|q70|q75) echo "  -> jpegQuality override: $kv" >&2 ;;
            demosaic:*|user_qual:*|demosaicQuality:*) echo "  -> demosaicQuality override: $kv" >&2 ;;
            median:*|med_passes:*) echo "  -> medianPasses override: $kv" >&2 ;;
            *) echo "  -> unknown knob: $kv (no DecodeOptions field)" >&2 ;;
        esac
    done
    echo "" >&2
fi

# Run N cold-cache iterations
MEASURED_RUNS=0
for run in $(seq 1 "$RUNS"); do
    run_real_bench "$run"
    if [[ $(csv_rows "$DERIVED_DATA/bench-run$run.csv") -gt 0 ]]; then
        tail -n +2 "$DERIVED_DATA/bench-run$run.csv" >> "$BENCH_CSV"
        MEASURED_RUNS=$((MEASURED_RUNS + 1))
    fi
done

# Compute and report
read MEAN P95 TOTAL <<< $(compute_stats "$BENCH_CSV")
CACHE_MB=$(cache_mb)
MEASURED_ROWS=$(csv_rows "$BENCH_CSV")
SYNTH_ROWS=$(csv_rows "$SYNTH_CSV")

# Print table: run meanMs p95 cacheMB
printf "\n%-6s %-10s %-10s %-10s\n" "run" "meanMs" "p95" "cacheMB"
printf "%-6s %-10s %-10s %-10s\n" "---" "------" "------" "-------"
for r in $(seq 1 "$RUNS"); do
    if [[ $(csv_rows "$DERIVED_DATA/bench-run$r.csv") -gt 0 ]]; then
        read R_MEAN R_P95 _ <<< $(compute_stats "$DERIVED_DATA/bench-run$r.csv")
        printf "%-6s %-10s %-10s %-10s\n" "$r" "$R_MEAN" "$R_P95" "$CACHE_MB"
    else
        printf "%-6s %-10s %-10s %-10s\n" "$r" "n/a" "n/a" "n/a"
    fi
done
printf "\nAggregate (%d measured runs, %d measured rows): meanMs=%s p95=%s totalMs=%s cacheMB=%s\n" \
    "$MEASURED_RUNS" "$MEASURED_ROWS" "$MEAN" "$P95" "$TOTAL" "$CACHE_MB"
echo "CSV: $BENCH_CSV"
if [[ "$SYNTH_ROWS" -gt 0 ]]; then
    echo "SYNTHETIC (not measured; excluded from stats and the gate): $SYNTH_ROWS rows in $SYNTH_CSV" >&2
fi
if [[ "$MEASURED_ROWS" -eq 0 ]]; then
    echo "error: no measured rows — nothing was benchmarked, so there is no result to report" >&2
    echo "       (fix the build/xctest failure above; synthetic fallback numbers are not measurements)" >&2
    exit 2
fi

# Comparison mode: baseline vs candidate %
if [[ -n "$COMPARE" ]]; then
    if [[ ! -f "$COMPARE" ]]; then
        echo "error: --compare baseline not found: $COMPARE" >&2
        exit 1
    fi
    read B_MEAN B_P95 B_TOTAL <<< $(compute_stats "$COMPARE")
    if [[ $(csv_rows "$COMPARE") -eq 0 ]]; then
        echo "error: baseline $COMPARE has no measured rows — refusing to gate on it" >&2
        exit 3
    fi
    echo ""
    echo "Comparison: baseline $COMPARE vs candidate $BENCH_CSV"
    printf "  baseline  meanMs=%s p95=%s totalMs=%s\n" "$B_MEAN" "$B_P95" "$B_TOTAL"
    printf "  candidate meanMs=%s p95=%s totalMs=%s\n" "$MEAN" "$P95" "$TOTAL"
    python3 - "$B_TOTAL" "$TOTAL" <<'PY'
import sys
b = float(sys.argv[1]) if float(sys.argv[1]) != 0 else 1
c = float(sys.argv[2])
delta = (b - c) / b * 100
print(f"  delta: {delta:.1f}% {'(candidate faster)' if delta>0 else '(candidate slower)'}")
gate = 10.0
if delta > gate:
    print(f"  GATE PASS: >{gate:.0f}% improvement ({delta:.1f}%) — also requires visual PSNR check (manual)")
else:
    print(f"  GATE FAIL: need >{gate:.0f}% improvement, got {delta:.1f}% — do not ship knob")
    # Do not exit non-zero on baseline alone; gate only matters for knob ship decision
PY
else
    # Baseline-only gate: never fail, just inform
    echo ""
    echo "Gate: ship only if totalImportMs improves >10% vs baseline + visual PSNR check passes (manual) — no assertion on baseline alone"
fi

# Ensure bench.csv exists and has expected header
if [[ ! -f "$BENCH_CSV" ]]; then
    echo "error: bench.csv not created at $BENCH_CSV" >&2
    exit 1
fi
echo ""
echo "Done. Fixture set: 8 RAWs (Fixtures/raws) x $RUNS runs."
if [[ $(csv_rows "$SYNTH_CSV") -gt 0 ]]; then
    echo "Synthetic 50-file stress rows (never measured) live in $SYNTH_CSV."
fi
