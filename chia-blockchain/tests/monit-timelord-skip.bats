#!/usr/bin/env bats

load task-helpers

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	BIN="$BATS_TEST_TMPDIR/bin"
	STATE_DIR="$BATS_TEST_TMPDIR/state"
	SYSTEMCTL_LOG="$BATS_TEST_TMPDIR/systemctl.log"
	CURL_LOG="$BATS_TEST_TMPDIR/curl.log"
	mkdir -p "$BIN" "$STATE_DIR"
	: >"$SYSTEMCTL_LOG"
	: >"$CURL_LOG"

	cat >"$BIN/systemctl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${BATS_TEST_TMPDIR}/systemctl.log"
if [ "${1:-}" = show ]; then
	printf 'n/a\n'
fi
exit 0
EOF

	cat >"$BIN/curl" <<'EOF'
#!/usr/bin/env bash
url=${!#}
printf '%s\n' "$url" >>"${BATS_TEST_TMPDIR}/curl.log"
if [ "${FAKE_CURL_FAIL:-}" = 1 ]; then
	exit 7
fi
case "$url" in
*/full_node/ports) printf '%s' "${FAKE_PORTS_CODE:-200}" ;;
*/timelord) printf '%s' "${FAKE_TIMELORD_CODE:-200}" ;;
*/full_node) printf '%s' "${FAKE_FULL_NODE_CODE:-500}" ;;
*) printf '404' ;;
esac
EOF

	cat >"$BIN/date" <<'EOF'
#!/usr/bin/env bash
if [ "$#" -eq 1 ] && [ "$1" = "+%s" ]; then
	printf '%s\n' "${FAKE_NOW}"
else
	exec /bin/date "$@"
fi
EOF

	cat >"$BIN/ss" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' 'LISTEN 0 128 0.0.0.0:8444 0.0.0.0:*'
EOF

	cat >"$BIN/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

	cat >"$BIN/id" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' 1001
EOF

	cat >"$BIN/timeout" <<'EOF'
#!/usr/bin/env bash
shift
exec "$@"
EOF

	chmod +x "$BIN/systemctl" "$BIN/curl" "$BIN/date" "$BIN/ss" "$BIN/sleep" "$BIN/id" "$BIN/timeout"
	export PATH="$BIN:$PATH"
	export FAKE_NOW=1000000
	export FAKE_PORTS_CODE=200
	export FAKE_TIMELORD_CODE=200
	export FAKE_FULL_NODE_CODE=500
}

render_script() {
	SCRIPT="$BATS_TEST_TMPDIR/monit-chia-restart.sh"
	local enabled='["full-node","timelord"]'
	[ -n "${ENABLED_SERVICES:-}" ] && enabled=$ENABLED_SERVICES
	local skip=${SKIP_TIMELORD:-true}
	local backoff=${BACKOFF:-false}
	role_ansible ansible localhost -c local -m template \
		-a "src=${REPO_ROOT}/chia-blockchain/templates/monit-chia-restart.sh.j2 dest=${SCRIPT}" \
		-e "chia_service_base=chia" \
		-e "chia_monit_restart_state_dir=${STATE_DIR}" \
		-e "chia_monit_restart_min_seconds=600" \
		-e "chia_monit_restart_max_seconds=3600" \
		-e "chia_monit_restart_backoff_factor=2" \
		-e "chia_monit_restart_verify_seconds=90" \
		-e "user=chia-test" \
		-e "full_node_port=8444" \
		-e "chia_timelord_port=8446" \
		-e "chia_healthcheck_port=9950" \
		-e "{\"chia_enabled_services\": ${enabled}}" \
		-e '{"chia_enable_hw_vdf": false}' \
		-e '{"chia_all_services":["daemon","full-node","timelord"]}' \
		-e "{\"chia_monit_restart_backoff\": ${backoff}}" \
		-e "{\"chia_monit_skip_restart_when_timelord_active\": ${skip}}" \
		-e '{"chia_monit_alert_on_restart": false}' >/dev/null
	sed -i \
		-e "s|^SYSTEMCTL=.*|SYSTEMCTL=\"${BIN}/systemctl\"|" \
		-e "s|^STATE_DIR=.*|STATE_DIR=\"${STATE_DIR}\"|" \
		-e "s|^CURL=.*|CURL=\"${BIN}/curl\"|" \
		"$SCRIPT"
	chmod +x "$SCRIPT"
}

assert_restarted() {
	grep -q '^start chia.target$' "$SYSTEMCTL_LOG"
}

assert_not_restarted() {
	! grep -q '^start chia.target$' "$SYSTEMCTL_LOG"
}

assert_no_kill() {
	! grep -q '^kill ' "$SYSTEMCTL_LOG"
}

advance_skip_calls() {
	local start=$1 end=$2 t
	for ((t = start + 60; t < end; t += 60)); do
		FAKE_NOW=$t
		export FAKE_NOW
		run "$SCRIPT" target
		[ "$status" -eq 0 ]
		assert_not_restarted
	done
}

@test "skip flag off still restarts when the timelord is healthy" {
	SKIP_TIMELORD=false BACKOFF=true render_script
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_restarted
	[ ! -s "$CURL_LOG" ]
}

@test "healthy ports and timelord skip a stale-height restart" {
	BACKOFF=true render_script
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	[[ "$output" == *"skip target:"* ]]
	[[ "$output" == *"/full_node/ports and /timelord are HTTP 200"* ]]
	[[ "$output" == *"timelord is producing proofs"* ]]
	grep -q '/full_node/ports' "$CURL_LOG"
	grep -q '/timelord' "$CURL_LOG"
	[ ! -f "$STATE_DIR/state" ]
	grep -q '^since=1000000$' "$STATE_DIR/timelord_skip_since"
}

@test "dead full node ports still restart" {
	BACKOFF=true render_script
	export FAKE_PORTS_CODE=500
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_restarted
	[[ "$output" == *"/full_node/ports returned HTTP 500"* ]]
}

@test "unhealthy timelord still restarts" {
	BACKOFF=true render_script
	export FAKE_TIMELORD_CODE=500
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_restarted
	[[ "$output" == *"/timelord returned HTTP 500"* ]]
}

@test "unreachable healthcheck still restarts" {
	BACKOFF=true render_script
	export FAKE_CURL_FAIL=1
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_restarted
	[[ "$output" == *"/full_node/ports returned HTTP 000"* ]]
}

@test "hosts without a timelord still restart" {
	ENABLED_SERVICES='["full-node"]' BACKOFF=true render_script
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_restarted
	[ ! -s "$CURL_LOG" ]
}

@test "skip without backoff uses stop and start and does not wait" {
	BACKOFF=false render_script
	export FAKE_PORTS_CODE=500
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	[ "$(grep -E '^(stop|start) chia.target$' "$SYSTEMCTL_LOG")" = "stop chia.target
start chia.target" ]
	assert_no_kill
	export FAKE_NOW=$((FAKE_NOW + 60))
	: >"$SYSTEMCTL_LOG"
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	grep -q '^start chia.target$' "$SYSTEMCTL_LOG"
}

@test "skip without backoff still skips when the timelord is active" {
	BACKOFF=false render_script
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	[[ "$output" == *"skip target:"* ]]
}

@test "a skipped backoff call does not consume the restart counter" {
	BACKOFF=true render_script
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	export FAKE_PORTS_CODE=500
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_restarted
	grep -q '^target_restarts=1$' "$STATE_DIR/state"
}

@test "skipping continues while under the one hour cap" {
	BACKOFF=true render_script
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	grep -q '^since=1000000$' "$STATE_DIR/timelord_skip_since"
	advance_skip_calls 1000000 1003599
	FAKE_NOW=1003599
	export FAKE_NOW
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	[[ "$output" == *"skip target:"* ]]
	grep -q '^since=1000000$' "$STATE_DIR/timelord_skip_since"
	[ ! -f "$STATE_DIR/state" ]
}

@test "the skip cap forces a restart after one hour" {
	BACKOFF=true render_script
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	advance_skip_calls 1000000 1003600
	FAKE_NOW=1003600
	export FAKE_NOW
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_restarted
	[[ "$output" == *"max skip duration 3600s reached"* ]]
	[ ! -f "$STATE_DIR/timelord_skip_since" ]
}

@test "a future skip timestamp does not extend the cap" {
	BACKOFF=true render_script
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	printf 'since=1000060\nlast=1000060\n' >"$STATE_DIR/timelord_skip_since"
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_restarted
	[[ "$output" == *"timelord skip state is in the future"* ]]
	[ ! -f "$STATE_DIR/timelord_skip_since" ]
}

@test "a delayed backoff restart keeps the skip window closed" {
	BACKOFF=true render_script
	export FAKE_PORTS_CODE=500
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_restarted
	export FAKE_PORTS_CODE=200
	FAKE_NOW=1000060
	export FAKE_NOW
	: >"$SYSTEMCTL_LOG"
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	grep -q '^since=1000060$' "$STATE_DIR/timelord_skip_since"
	FAKE_NOW=1000000
	export FAKE_NOW
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	[[ "$output" == *"timelord skip state is in the future"* ]]
	[[ "$output" == *"skip target"* ]]
	grep -q '^since=1000060$' "$STATE_DIR/timelord_skip_since"
	FAKE_NOW=1000120
	export FAKE_NOW
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	grep -q '^since=1000060$' "$STATE_DIR/timelord_skip_since"
}

@test "a restart resets the skip window" {
	BACKOFF=false render_script
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	grep -q '^since=1000000$' "$STATE_DIR/timelord_skip_since"
	export FAKE_PORTS_CODE=500
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_restarted
	[ ! -f "$STATE_DIR/timelord_skip_since" ]
	export FAKE_PORTS_CODE=200
	FAKE_NOW=$((FAKE_NOW + 120))
	export FAKE_NOW
	: >"$SYSTEMCTL_LOG"
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	grep -q '^since=1000120$' "$STATE_DIR/timelord_skip_since"
}
