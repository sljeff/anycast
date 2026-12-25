#!/usr/bin/env bash
# Opt-in real-backend acceptance on the pinned iOS 27 simulator.
#
#   native/scripts/real_backend_acceptance.sh [--skip-build]
#
# Runs only AnycastUITests/RealBackendAcceptanceUITests, which is gated by
# REAL_BACKEND_E2E=1 in a verified patched xctestrun copy so ordinary CI never
# touches production. Each flow uses an isolated app data root under the
# simulator container (Documents/e2e-runs/<run-id>-<flow>) and starts signed
# out; the existing app container data is hashed before/after and left intact.
# The script fails unless the xcresult contains exactly the seven expected test
# cases, none skipped, with paired E2E flow timestamps and an app-side
# isolation handshake (run id, isolated root, uid nil).
#
# Offline simulation scope is app-level only (HTTPClient REST/stream,
# EpisodeCacheStore downloads, AVPlayer remote/progressive loads); it never
# changes simulator or host network settings.
#
# Evidence lands in native/build/runs/real-backend-<UTC timestamp>/.
set -euo pipefail
cd "$(dirname "$0")/.."

UDID="${ANYCAST_SIM_IOS27:-AFD8A99E-5B4B-43DB-B9E4-86BCC022B2F3}"
BUNDLE_ID=com.kindjeff.anycast
SKIP_BUILD=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-build) SKIP_BUILD=1; shift ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

RUN_ID="real-backend-$(date -u +%Y%m%dT%H%M%SZ)"
RUN_DIR="build/runs/$RUN_ID"
mkdir -p "$RUN_DIR"
DD=build/dd
XCTESTRUN_GATED="$DD/Build/Products/real-backend-gated.xctestrun"

echo "[real-backend] run dir: native/$RUN_DIR (UTC run id $RUN_ID)"
xcrun simctl bootstatus "$UDID" -b >/dev/null
xcrun simctl terminate "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true

if [[ "$SKIP_BUILD" == 0 ]]; then
  echo "[real-backend] xcodegen generate"
  xcodegen generate >"$RUN_DIR/xcodegen.log" 2>&1
  echo "[real-backend] build-for-testing"
  xcodebuild \
    -project Anycast.xcodeproj -scheme Anycast \
    -destination "id=$UDID" \
    -derivedDataPath "$DD" \
    -clonedSourcePackagesDirPath build/SourcePackages \
    build-for-testing >"$RUN_DIR/build.log" 2>&1 || {
      tail -40 "$RUN_DIR/build.log" >&2
      echo "build failed: $RUN_DIR/build.log" >&2
      exit 1
    }
fi

APP="$DD/Build/Products/Debug-iphonesimulator/Anycast.app"
[[ -d "$APP" ]] || { echo "missing $APP (build first)" >&2; exit 1; }

echo "[real-backend] install app"
xcrun simctl install "$UDID" "$APP"
CONTAINER_BEFORE=$(xcrun simctl get_app_container "$UDID" "$BUNDLE_ID" data)

# Hash production user-data files (excluding isolation roots) before/after.
snapshot_production_data() {
  local root="$1"
  local output="$2"
  python3 - "$root" "$output" <<'PY'
import hashlib, os, sys
root, output = sys.argv[1], sys.argv[2]
rows = []
for base in ("Documents", "Library/Application Support"):
    directory = os.path.join(root, base)
    if not os.path.isdir(directory):
        continue
    for dirpath, dirnames, filenames in os.walk(directory):
        rel = os.path.relpath(dirpath, directory)
        if rel == "e2e-runs" or rel.startswith("e2e-runs" + os.sep):
            continue
        dirnames[:] = [d for d in dirnames if not (rel == "." and d == "e2e-runs")]
        for name in sorted(filenames):
            path = os.path.join(dirpath, name)
            digest = hashlib.sha256()
            try:
                with open(path, "rb") as handle:
                    for chunk in iter(lambda: handle.read(65536), b""):
                        digest.update(chunk)
            except OSError:
                continue
            rows.append(f"{os.path.relpath(path, root)}\t{os.path.getsize(path)}\t{digest.hexdigest()}")
with open(output, "w", encoding="utf-8") as handle:
    handle.write("\n".join(sorted(rows)) + ("\n" if rows else ""))
PY
}
snapshot_production_data "$CONTAINER_BEFORE" "$RUN_DIR/production-data-before.txt"

echo "[real-backend] select and verify AnycastUITests xctestrun"
python3 - "$DD/Build/Products" "$XCTESTRUN_GATED" "$RUN_ID" <<'PY'
import glob, os, plistlib, sys
products, gated, run_id = sys.argv[1], sys.argv[2], sys.argv[3]
gated_abs = os.path.abspath(gated)
if os.path.exists(gated_abs):
    os.remove(gated_abs)
candidates = []
for path in sorted(glob.glob(os.path.join(products, "*.xctestrun"))):
    if os.path.abspath(path) == gated_abs:
        continue
    try:
        doc = plistlib.load(open(path, "rb"))
    except Exception:
        continue
    target = doc.get("AnycastUITests")
    if isinstance(target, dict) and target.get("IsUITestBundle") is True:
        candidates.append((path, doc))
if len(candidates) != 1:
    raise SystemExit(f"expected exactly one AnycastUITests xctestrun, found {len(candidates)}: {[p for p, _ in candidates]}")
path, doc = candidates[0]
target = doc["AnycastUITests"]
if not str(target.get("TestHostPath", "")).endswith("AnycastUITests-Runner.app"):
    raise SystemExit(f"unexpected TestHostPath in {path}: {target.get('TestHostPath')}")
if not str(target.get("UITargetAppPath", "")).endswith("Anycast.app"):
    raise SystemExit(f"unexpected UITargetAppPath in {path}: {target.get('UITargetAppPath')}")
env = target.setdefault("EnvironmentVariables", {})
env["REAL_BACKEND_E2E"] = "1"
env["E2E_RUN_ID"] = run_id
with open(gated, "wb") as handle:
    plistlib.dump(doc, handle)
verified = plistlib.load(open(gated, "rb"))
vtarget = verified.get("AnycastUITests", {})
venv = vtarget.get("EnvironmentVariables", {})
if venv.get("REAL_BACKEND_E2E") != "1" or venv.get("E2E_RUN_ID") != run_id:
    raise SystemExit("gated xctestrun readback failed")
if vtarget.get("IsUITestBundle") is not True:
    raise SystemExit("gated xctestrun lost IsUITestBundle")
print(f"[real-backend] selected {os.path.basename(path)}; verified REAL_BACKEND_E2E=1 E2E_RUN_ID={run_id}")
PY

echo "[real-backend] run AnycastUITests/RealBackendAcceptanceUITests"
STATUS=0
xcodebuild test-without-building -xctestrun "$XCTESTRUN_GATED" \
  -destination "id=$UDID" \
  -only-testing:AnycastUITests/RealBackendAcceptanceUITests \
  -resultBundlePath "$RUN_DIR/result.xcresult" \
  -parallel-testing-enabled NO \
  >"$RUN_DIR/test.log" 2>&1 || STATUS=$?

# Redact any raw URL that xcodebuild itself echoes (deep links, typed input).
python3 - "$RUN_DIR/test.log" <<'PY'
import hashlib, pathlib, re, sys
path = pathlib.Path(sys.argv[1])
if path.exists():
    text = path.read_text(errors="replace")
    def repl(match):
        raw = match.group(0)
        return f"redacted-url-{hashlib.sha256(raw.encode()).hexdigest()[:12]}"
    text = re.sub(r"(?:https?|anycast)://[^\s\"'<>]+", repl, text)
    path.write_text(text)
PY

if [[ -d "$RUN_DIR/result.xcresult" ]]; then
  xcrun xcresulttool export attachments \
    --path "$RUN_DIR/result.xcresult" \
    --output-path "$RUN_DIR/attachments" >/dev/null 2>&1 || true
fi
# The simulator may migrate the app data container to a new UUID during
# test-without-building; always read evidence from the current container.
CONTAINER=$(xcrun simctl get_app_container "$UDID" "$BUNDLE_ID" data)
echo "$CONTAINER" >"$RUN_DIR/container.txt"
snapshot_production_data "$CONTAINER" "$RUN_DIR/production-data-after.txt"

# Copy per-flow sanitized request traces, isolation handshake and isolated DB
# counts as evidence. No raw feed/audio URLs are copied.
mkdir -p "$RUN_DIR/network" "$RUN_DIR/state"
for dir in "$CONTAINER"/Documents/e2e-runs/"$RUN_ID"*; do
  [[ -d "$dir" ]] || continue
  flow_suffix=$(basename "$dir")
  [[ -f "$dir/network.log" ]] && cp "$dir/network.log" "$RUN_DIR/network/$flow_suffix.log"
  if [[ -f "$dir/isolation.json" ]]; then
    cp "$dir/isolation.json" "$RUN_DIR/state/$flow_suffix.isolation.json"
  fi
  db="$dir/Documents/anycast.db"
  if [[ -f "$db" ]]; then
    {
      echo "flow_root=$flow_suffix"
      sqlite3 "$db" "select 'subscriptions', count(*) from subscription; select 'playlist_episodes', count(*) from playlistEpisode; select 'history', count(*) from historyEpisode; select 'feed_episodes', count(*) from feedEpisode;"
      sqlite3 "$db" "select 'subscription:' || coalesce(title,'') from subscription;" 2>/dev/null || true
      echo "audio_cache_files=$(find "$dir/Library/Caches/anycast_episode" -type f 2>/dev/null | wc -l | tr -d ' ')"
    } >"$RUN_DIR/state/$flow_suffix.txt"
  fi
done

VALIDATION_STATUS=0
python3 - "$RUN_DIR" "$CONTAINER" "$RUN_ID" "$STATUS" <<'PY' || VALIDATION_STATUS=$?
import hashlib, json, os, pathlib, plistlib, re, subprocess, sys
from datetime import datetime, timezone

run = pathlib.Path(sys.argv[1])
container = pathlib.Path(sys.argv[2])
run_id = sys.argv[3]
xcode_status = int(sys.argv[4])
failures = []

expected_tests = {
    "testColdStartHomeChartsSwitchAndReload",
    "testExternalRestrictedRSS",
    "testPlaybackProgressPauseSeekResumeAndOfflineCache",
    "testSearchPaginationDedupeChineseAndEnglish",
    "testShareLinkPasteAndConsecutiveDeepLinkTimestamps",
    "testTemporarySubscriptionPersistAndUnfollow",
    "testExternalShowAnonymousTitleEpisodeAndSync",
}
expected_flows = {
    "cold_start_home_charts": "cold-start-charts",
    "search_pagination_dedupe": "search-pagination",
    "restricted_rss": "restricted-rss",
    "temporary_subscription": "temp-subscription",
    "playback_and_offline_cache": "playback-offline",
    "share_links_and_timestamps": "share-links",
    "external_show_anonymous_sync": "external-show",
}

if xcode_status != 0:
    failures.append(f"xcodebuild exited {xcode_status}")

# 1. xcresult must contain exactly the seven expected UI tests, all passed, none skipped.
result_path = run / "result.xcresult"
tests_json = None
summary = None
if not result_path.exists():
    failures.append("missing result.xcresult")
else:
    try:
        raw = subprocess.check_output(
            ["xcrun", "xcresulttool", "get", "test-results", "tests",
             "--path", str(result_path), "--format", "json"],
            text=True, stderr=subprocess.STDOUT,
        )
        tests_json = json.loads(raw)
    except Exception as exc:
        failures.append(f"xcresult tests unreadable: {exc}")
    try:
        raw = subprocess.check_output(
            ["xcrun", "xcresulttool", "get", "test-results", "summary",
             "--path", str(result_path), "--format", "json"],
            text=True, stderr=subprocess.STDOUT,
        )
        summary = json.loads(raw)
    except Exception as exc:
        failures.append(f"xcresult summary unreadable: {exc}")

executed = {}
if tests_json is not None:
    def walk(node, suite_path):
        name = node.get("name", "")
        node_type = node.get("nodeType", "")
        children = node.get("children") or []
        path = suite_path + [name]
        if node_type == "Test Case":
            method = name.split("(", 1)[0]
            executed[method] = (node.get("result"), "/".join(path))
        for child in children:
            walk(child, path)
    for root in tests_json.get("testNodes", []):
        walk(root, [])
    missing = expected_tests - set(executed)
    extra = set(executed) - expected_tests
    if missing:
        failures.append(f"missing expected tests: {sorted(missing)}")
    if extra:
        failures.append(f"unexpected tests executed: {sorted(extra)}")
    for method in sorted(expected_tests & set(executed)):
        result, path = executed[method]
        if result != "Passed":
            failures.append(f"{method} result={result} at {path}")
if summary is not None:
    for key, expected in [("passedTests", 7), ("failedTests", 0), ("skippedTests", 0), ("totalTestCount", 7), ("expectedFailures", 0)]:
        if summary.get(key) != expected:
            failures.append(f"xcresult summary {key}={summary.get(key)} (expected {expected})")

# 2. Paired E2E flow markers, all passed, exact expected set.
log_path = run / "test.log"
log = log_path.read_text(errors="replace") if log_path.exists() else ""
starts, ends = {}, {}
for line in log.splitlines():
    if line.startswith("E2E_FLOW_START|"):
        parts = line.split("|")
        if len(parts) != 3:
            failures.append(f"malformed flow start: {line}")
            continue
        _, name, ts = parts
        if name in starts:
            failures.append(f"duplicate flow start: {name}")
        starts[name] = ts
    elif line.startswith("E2E_FLOW_END|"):
        parts = line.split("|", 4)
        if len(parts) < 4:
            failures.append(f"malformed flow end: {line}")
            continue
        _, name, ts, status = parts[:4]
        detail = parts[4] if len(parts) > 4 else ""
        if name in ends:
            failures.append(f"duplicate flow end: {name}")
        ends[name] = (ts, status, detail)
if set(starts) != set(expected_flows):
    failures.append(f"flow starts mismatch: got {sorted(starts)}")
if set(ends) != set(expected_flows):
    failures.append(f"flow ends mismatch: got {sorted(ends)}")
for name in expected_flows:
    if name in starts and name in ends:
        end_ts, status, detail = ends[name]
        if status != "passed":
            failures.append(f"flow {name} status={status} detail={detail}")
        try:
            from datetime import datetime
            def parse(ts):
                return datetime.fromisoformat(ts.replace("Z", "+00:00"))
            if parse(end_ts) < parse(starts[name]):
                failures.append(f"flow {name} ends before start")
        except Exception as exc:
            failures.append(f"flow {name} timestamp invalid: {exc}")

# 3. App-side isolation handshake and sanitized network traces per flow.
for flow, suffix in expected_flows.items():
    root_name = f"{run_id}-{suffix}"
    root = container / "Documents" / "e2e-runs" / root_name
    if not root.is_dir():
        failures.append(f"missing isolated root for {flow}: {root_name}")
        continue
    iso_path = root / "isolation.json"
    if not iso_path.exists():
        failures.append(f"missing isolation.json for {flow}")
    else:
        try:
            iso = json.loads(iso_path.read_text())
            if iso.get("run_id") != run_id:
                failures.append(f"{flow} isolation run_id={iso.get('run_id')} (expected {run_id})")
            if iso.get("root_name") != root_name:
                failures.append(f"{flow} isolation root_name={iso.get('root_name')} (expected {root_name})")
            if os.path.realpath(iso.get("root", "")) != os.path.realpath(root):
                failures.append(f"{flow} isolation root mismatch")
            if iso.get("relative_root") != f"Documents/e2e-runs/{root_name}":
                failures.append(f"{flow} isolation relative_root={iso.get('relative_root')}")
            if os.path.realpath(iso.get("documents", "")) != os.path.realpath(root / "Documents"):
                failures.append(f"{flow} isolation documents mismatch")
            if iso.get("uid_nil") is not True:
                failures.append(f"{flow} isolation uid_nil={iso.get('uid_nil')}")
            if iso.get("signed_out") is not True:
                failures.append(f"{flow} isolation signed_out={iso.get('signed_out')}")
            if not isinstance(iso.get("offline"), bool):
                failures.append(f"{flow} isolation offline missing")
        except Exception as exc:
            failures.append(f"{flow} isolation.json invalid: {exc}")
    net = run / "network" / f"{root_name}.log"
    if not net.exists():
        failures.append(f"missing network trace for {flow}")
    else:
        net_text = net.read_text(errors="replace")
        if re.search(r"(?:https?|anycast)://|\?[A-Za-z_]+=", net_text):
            failures.append(f"{flow} network trace contains raw URL/query")
        for index, line in enumerate(net_text.splitlines(), 1):
            if not line.strip():
                continue
            if not re.match(
                r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d+Z \| "
                r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d+Z \| "
                r"(GET|POST|PUT|DELETE) \S+ \[[0-9a-f]{12}\] \| [^|]+ \| \d+ms$",
                line,
            ):
                failures.append(f"{flow} network trace line {index} not sanitized route format")
        if flow == "external_show_anonymous_sync":
            marker = re.search(
                r"^E2E_NOTE\|external_show_title=.* episodes_route_digest=([0-9a-f]{12})$",
                log, re.M,
            )
            entries = []
            redacted = []
            for line in net_text.splitlines():
                if not line.strip():
                    continue
                parts = [part.strip() for part in line.split("|")]
                if len(parts) < 5:
                    continue
                route_parts = parts[2].split()
                if len(route_parts) < 2:
                    continue
                start, method, route, status = parts[0], route_parts[0], route_parts[1], parts[3]
                entries.append((start, method, route, status))
                if route == "redacted":
                    match = re.search(r"\[([0-9a-f]{12})\]$", parts[2])
                    if match:
                        redacted.append((method, match.group(1), status))
                    else:
                        failures.append("external show redacted trace missing digest")
            follow_marker = re.search(
                r"^E2E_NOTE\|external_show_follow_at=(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d+Z)$",
                log, re.M,
            )
            follow_at = None
            if not follow_marker:
                failures.append("external show flow missing Follow timestamp marker")
            else:
                try:
                    follow_at = datetime.strptime(
                        follow_marker.group(1), "%Y-%m-%dT%H:%M:%S.%fZ"
                    ).replace(tzinfo=timezone.utc)
                except ValueError:
                    failures.append("external show flow Follow timestamp marker malformed")
            sync_entries = [
                (start, method, route, status) for start, method, route, status in entries
                if method == "POST" and route == "api.anycast.website/api/v2/feeds/sync" and status == "200"
            ]
            if not sync_entries:
                failures.append("external show flow missing anonymous home sync request")
            elif follow_at is not None:
                sync_after_follow = False
                for start, _method, _route, _status in sync_entries:
                    try:
                        started_at = datetime.strptime(start, "%Y-%m-%dT%H:%M:%S.%fZ").replace(
                            tzinfo=timezone.utc
                        )
                    except ValueError:
                        failures.append("external show sync trace timestamp malformed")
                        continue
                    if started_at >= follow_at:
                        sync_after_follow = True
                        break
                if not sync_after_follow:
                    failures.append("external show anonymous home sync request predates Follow timestamp")
            if not any(
                method == "POST" and route == "api.anycast.website/api/v2/feeds/preview" and status == "200"
                for _start, method, route, status in entries
            ):
                failures.append("external show flow missing anonymous preview request")
            if not marker:
                failures.append("external show flow missing episodes route digest marker")
            else:
                allowed_digest = marker.group(1)
                if not any(
                    method == "GET" and digest == allowed_digest and status == "200"
                    for method, digest, status in redacted
                ):
                    failures.append("external show flow missing GET 200 anonymous episodes request")
                unexpected = [
                    (method, digest, status) for method, digest, status in redacted
                    if not (method == "GET" and digest == allowed_digest and status == "200")
                ]
                if unexpected:
                    failures.append(
                        f"external show flow made unexpected dynamic/public request(s): {unexpected}"
                    )
    if flow == "playback_and_offline_cache":
        if net.exists() and "offline-simulated" not in net.read_text(errors="replace"):
            failures.append("playback flow has no offline-simulated request trace")
        state = run / "state" / f"{root_name}.txt"
        if not state.exists():
            failures.append("playback flow missing state counts")
        else:
            text = state.read_text(errors="replace")
            if not re.search(r"^playlist_episodes\|[1-9]", text, re.M):
                failures.append("playback flow missing isolated playlist episode")
            if not re.search(r"^audio_cache_files=[1-9]", text, re.M):
                failures.append("playback flow missing isolated cached audio")
    if flow == "temporary_subscription":
        state = run / "state" / f"{root_name}.txt"
        if not state.exists():
            failures.append("temporary subscription flow missing state counts")
        else:
            text = state.read_text(errors="replace")
            if not re.search(r"^subscriptions\|0$", text, re.M):
                failures.append("temporary subscription was not cleaned up")
            if not re.search(r"^feed_episodes\|[1-9]", text, re.M):
                failures.append("temporary subscription flow missing feed episode evidence")

# 4. Production data hashes unchanged.
before = (run / "production-data-before.txt").read_text() if (run / "production-data-before.txt").exists() else ""
after = (run / "production-data-after.txt").read_text() if (run / "production-data-after.txt").exists() else ""
unchanged = before == after
if not unchanged:
    failures.append("production container data changed during isolated run")
(run / "state" / "production-data-integrity.txt").write_text(
    f"unchanged={'yes' if unchanged else 'no'}\nfiles={(len(before.splitlines()) if before else 0)}\n"
)

# 5. Evidence logs must not contain raw URLs.
for path in [log_path, *sorted((run / "network").glob("*")), *sorted((run / "state").glob("*"))]:
    if not path.is_file():
        continue
    text = path.read_text(errors="replace")
    if re.search(r"(?:https?|anycast)://", text):
        failures.append(f"raw URL left in evidence {path.relative_to(run)}")

# Generate timings.md (paired markers only).
out = ["# Real backend acceptance run " + run.name, "", "UTC run id: " + run.name, ""]
out.append("| Flow | UTC start | UTC end | Status | Detail |")
out.append("| --- | --- | --- | --- | --- |")
for name in expected_flows:
    start = starts.get(name, "")
    end_ts, status, detail = ends.get(name, ("", "missing", "no end marker"))
    out.append(f"| {name} | {start} | {end_ts} | {status} | {detail.replace('|', '/')} |")
summary_results = [line for line in log.splitlines() if "Executed" in line or line.startswith("Test Case") or line.startswith("Test Suite") or line.startswith("** TEST")]
out += ["", "## XCTest result lines", ""] + ["```", *summary_results[-40:], "```"]
out += ["", "## Validation", "", "status: " + ("PASSED" if not failures else "FAILED")]
for failure in failures:
    out.append(f"- {failure}")
(run / "timings.md").write_text("\n".join(out) + "\n")
print("\n".join(out[:30]))
if failures:
    print("\nVALIDATION FAILURES:", file=sys.stderr)
    for failure in failures:
        print(f"- {failure}", file=sys.stderr)
    raise SystemExit(1)
PY

echo "[real-backend] evidence: native/$RUN_DIR"
echo "[real-backend] timings: native/$RUN_DIR/timings.md"
if [[ "$STATUS" -ne 0 || "$VALIDATION_STATUS" -ne 0 ]]; then
  echo "[real-backend] FAILED (xcodebuild=$STATUS validation=$VALIDATION_STATUS)" >&2
  exit 1
fi
exit 0
