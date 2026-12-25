#!/usr/bin/env bats

load task-helpers

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	BIN="$BATS_TEST_TMPDIR/bin"
	STATE_DIR="$BATS_TEST_TMPDIR/state"
	SYSTEMCTL_LOG="$BATS_TEST_TMPDIR/systemctl.log"
	CURL_LOG="$BATS_TEST_TMPDIR/curl.log"
	NOTIFY_LOG="$BATS_TEST_TMPDIR/notify.log"
	PROC_DIR="$BATS_TEST_TMPDIR/proc"
	mkdir -p "$BIN" "$STATE_DIR" "$PROC_DIR"
	: >"$SYSTEMCTL_LOG"
	: >"$CURL_LOG"
	: >"$NOTIFY_LOG"

	cat >"$BIN/systemctl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${BATS_TEST_TMPDIR}/systemctl.log"
case "${1:-}" in
show)
	unit=${5:-}
	case "$unit" in
	*-full-node.service)
		if [ -n "${FULL_NODE_START:-}" ]; then printf '@%s\n' "$FULL_NODE_START"; else printf 'n/a\n'; fi
		;;
	*) printf 'n/a\n' ;;
	esac
	;;
is-active)
	if [ "${FULL_NODE_ACTIVE:-1}" = 0 ] && ! grep -q '^start chia.target$' "${BATS_TEST_TMPDIR}/systemctl.log"; then
		printf 'inactive\n'
		exit 3
	fi
	;;
esac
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
*/full_node/syncing)
	if [ "${FAKE_SYNCING_FAIL:-}" = 1 ]; then exit 7; fi
	printf '%s' "${FAKE_SYNCING_CODE:-200}"
	;;
*/timelord) printf '%s' "${FAKE_TIMELORD_CODE:-200}" ;;
*/full_node) printf '%s' "${FAKE_FULL_NODE_CODE:-500}" ;;
*) printf '404' ;;
esac
EOF

	cat >"$BIN/date" <<'EOF'
#!/usr/bin/env bash
if [ "$#" -eq 1 ] && [ "$1" = "+%s" ]; then
	printf '%s\n' "$FAKE_NOW"
else
	exec /bin/date "$@"
fi
EOF

	cat >"$BIN/notify" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${BATS_TEST_TMPDIR}/notify.log"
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

	cat >"$BIN/kill" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

	cat >"$BIN/timeout" <<'EOF'
#!/usr/bin/env bash
shift
exec "$@"
EOF

	chmod +x "$BIN/systemctl" "$BIN/curl" "$BIN/date" "$BIN/notify" \
		"$BIN/ss" "$BIN/sleep" "$BIN/id" "$BIN/kill" "$BIN/timeout"

	export PATH="$BIN:$PATH"
	export FAKE_NOW=1000000
	export FAKE_PORTS_CODE=200
	export FAKE_SYNCING_CODE=200
	export FAKE_TIMELORD_CODE=200
}

render_script() {
	SCRIPT="$BATS_TEST_TMPDIR/monit-chia-restart.sh"
	local enabled=${ENABLED_SERVICES:-'["full-node"]'}
	local backoff=${BACKOFF:-false}
	local sync=${SYNC_FLAG:-true}
	local timelord=${SKIP_TIMELORD:-false}
	local grace=${SYNC_GRACE:-600}
	local max=${SYNC_MAX:-21600}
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
		-e "chia_monit_full_node_sync_startup_grace_seconds=${grace}" \
		-e "chia_monit_full_node_sync_skip_max_seconds=${max}" \
		-e "{\"chia_enabled_services\": ${enabled}}" \
		-e '{"chia_enable_hw_vdf": false}' \
		-e '{"chia_all_services":["daemon","full-node","timelord"]}' \
		-e "{\"chia_monit_restart_backoff\": ${backoff}}" \
		-e "{\"chia_monit_skip_restart_when_timelord_active\": ${timelord}}" \
		-e "{\"chia_monit_skip_restart_when_full_node_syncing\": ${sync}}" \
		-e "{\"chia_monit_alert_on_restart\": ${ALERT:-false}}" >/dev/null
	sed -i \
		-e "s|^SYSTEMCTL=.*|SYSTEMCTL=\"${BIN}/systemctl\"|" \
		-e "s|^STATE_DIR=.*|STATE_DIR=\"${STATE_DIR}\"|" \
		-e "s|^CURL=.*|CURL=\"${BIN}/curl\"|" \
		-e "s|^NOTIFY=.*|NOTIFY=\"${BIN}/notify\"|" \
		-e "s|^PROC=.*|PROC=\"${PROC_DIR}\"|" \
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

notify_count() {
	grep -c . "$NOTIFY_LOG" || true
}

advance_sync_skips() {
	local now=$1
	while [ "$now" -lt "$2" ]; do
		now=$((now + 60))
		FAKE_NOW=$now
		export FAKE_NOW
		run "$SCRIPT" target
		[ "$status" -eq 0 ]
		assert_not_restarted
	done
}

write_state() {
	local target_restarts=$1 target_last=$2
	printf 'target_restarts=%s\ntarget_last=%s\nhw_restarts=0\nhw_last=0\n' \
		"$target_restarts" "$target_last" >"$STATE_DIR/state"
}

write_sync_state() {
	local since=$1 last=$2
	printf 'since=%s\nlast=%s\n' "$since" "$last" >"$STATE_DIR/full_node_sync_skip_since"
}

@test "syncing 200 skips the restart and stores the sync window" {
	render_script
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	[[ "$output" == *"skip target:"* ]]
	grep -q '/full_node/syncing' "$CURL_LOG"
	[ ! -f "$STATE_DIR/state" ]
	grep -q '^since=1000000$' "$STATE_DIR/full_node_sync_skip_since"
	grep -q '^last=1000000$' "$STATE_DIR/full_node_sync_skip_since"
	[ "$(wc -l <"$STATE_DIR/full_node_sync_skip_since")" -eq 2 ]
	! grep -q '^alerted=' "$STATE_DIR/full_node_sync_skip_since"
}

@test "syncing 404 and 500 restart normally" {
	render_script
	for code in 404 500; do
		: >"$SYSTEMCTL_LOG"
		export FAKE_SYNCING_CODE=$code
		run "$SCRIPT" target
		[ "$status" -eq 0 ]
		assert_restarted
		[[ "$output" == *"/full_node/syncing returned HTTP ${code}"* ]]
	done
}

@test "unreachable syncing probe reports 000 and restarts" {
	render_script
	export FAKE_SYNCING_FAIL=1
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_restarted
	[[ "$output" == *"/full_node/syncing returned HTTP 000"* ]]
}

@test "startup grace skips when full node ports are not 200" {
	render_script
	write_sync_state 1000000 1000000
	export FAKE_PORTS_CODE=500
	export FAKE_SYNCING_CODE=200
	export FULL_NODE_START=$((FAKE_NOW - 60))
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	[[ "$output" == *"startup grace"* ]]
	! grep -q '/full_node/ports' "$CURL_LOG"
	! grep -q '/full_node/syncing' "$CURL_LOG"
	[ ! -f "$STATE_DIR/full_node_sync_skip_since" ]
}

@test "inactive full node unit restarts immediately when ports are not 200" {
	render_script
	write_sync_state 1000000 1000240
	export FAKE_PORTS_CODE=500
	export FULL_NODE_START=$((FAKE_NOW - 60))
	export FULL_NODE_ACTIVE=0
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_restarted
	[[ "$output" == *"full node unit is not active; not skipping restart"* ]]
	[ ! -s "$CURL_LOG" ]
	[ ! -f "$STATE_DIR/full_node_sync_skip_since" ]
}

@test "inactive full node unit does not skip even when probes are 200" {
	render_script
	export FULL_NODE_ACTIVE=0
	for start in 999700 1000240; do
		: >"$SYSTEMCTL_LOG"
		write_sync_state 1000000 1000300
		export FULL_NODE_START=$start
		FAKE_NOW=1000300
		export FAKE_NOW
		run "$SCRIPT" target
		[ "$status" -eq 0 ]
		assert_restarted
		[[ "$output" == *"full node unit is not active; not skipping restart"* ]]
		[ ! -f "$STATE_DIR/full_node_sync_skip_since" ]
	done
}

@test "startup grace expires before ports open and the restart proceeds" {
	render_script
	write_sync_state 1000000 1000000
	export FAKE_PORTS_CODE=500
	export FULL_NODE_START=$((FAKE_NOW - 600))
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_restarted
	[[ "$output" == *"/full_node/ports returned HTTP 500"* ]]
	! grep -q '/full_node/syncing' "$CURL_LOG"
	[ ! -f "$STATE_DIR/full_node_sync_skip_since" ]
}

@test "startup grace skips when ports are 200 and syncing is not 200" {
	render_script
	export FAKE_SYNCING_CODE=500
	export FULL_NODE_START=$((FAKE_NOW - 60))
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	[[ "$output" == *"startup grace"* ]]
	[ ! -f "$STATE_DIR/full_node_sync_skip_since" ]
}

@test "startup grace also applies to 404 and unreachable syncing responses" {
	render_script
	export FAKE_SYNCING_CODE=404
	export FULL_NODE_START=$((FAKE_NOW - 60))
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	: >"$SYSTEMCTL_LOG"
	unset FAKE_SYNCING_CODE
	export FAKE_SYNCING_FAIL=1
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	[[ "$output" == *"startup grace"* ]]
}

@test "startup grace expires and the restart proceeds" {
	render_script
	export FAKE_SYNCING_CODE=500
	export FULL_NODE_START=$((FAKE_NOW - 600))
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_restarted
	[[ "$output" == *"/full_node/syncing returned HTTP 500; not skipping restart"* ]]
}

@test "startup grace of 0 disables the grace period" {
	SYNC_GRACE=0 render_script
	export FAKE_SYNCING_CODE=500
	export FULL_NODE_START=$((FAKE_NOW - 1))
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_restarted
}

@test "a missing or n-a full node start timestamp gets no grace" {
	render_script
	export FAKE_SYNCING_CODE=500
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_restarted
}

@test "a future full node start timestamp is clamped and gets grace" {
	render_script
	export FAKE_SYNCING_CODE=500
	export FULL_NODE_START=$((FAKE_NOW + 120))
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	[[ "$output" == *"started 0s ago"* ]]
}

@test "the sync skip cap restarts once and clears the window for a new episode" {
	SYNC_MAX=300 render_script
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	[ "$(notify_count)" -eq 0 ]
	grep -q '^since=1000000$' "$STATE_DIR/full_node_sync_skip_since"
	grep -q '^last=1000000$' "$STATE_DIR/full_node_sync_skip_since"

	advance_sync_skips 1000000 1000240
	FAKE_NOW=1000300
	export FAKE_NOW
	: >"$SYSTEMCTL_LOG"
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_restarted
	[[ "$output" == *"max full node sync skip duration 300s reached"* ]]
	[ "$(notify_count)" -eq 1 ]
	[ ! -f "$STATE_DIR/full_node_sync_skip_since" ]

	FAKE_NOW=1000360
	export FAKE_NOW
	: >"$SYSTEMCTL_LOG"
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	[[ "$output" == *"/full_node is syncing"* ]]
	grep -q '^since=1000360$' "$STATE_DIR/full_node_sync_skip_since"
	grep -q '^last=1000360$' "$STATE_DIR/full_node_sync_skip_since"
	[ "$(notify_count)" -eq 1 ]
}

@test "a sync skip cap restart with backoff enabled clears the sync window" {
	SYNC_MAX=300 BACKOFF=true render_script
	write_sync_state 1000000 1000240
	FAKE_NOW=1000300
	export FAKE_NOW
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_restarted
	[[ "$output" == *"max full node sync skip duration 300s reached"* ]]
	[ "$(notify_count)" -eq 1 ]
	[ ! -f "$STATE_DIR/full_node_sync_skip_since" ]

	FAKE_NOW=1000360
	export FAKE_NOW
	: >"$SYSTEMCTL_LOG"
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	grep -q '^since=1000360$' "$STATE_DIR/full_node_sync_skip_since"
	[ "$(notify_count)" -eq 1 ]
}

@test "sync cap alert waits while backoff defers the restart" {
	SYNC_MAX=300 BACKOFF=true render_script
	write_sync_state 1000000 1000300
	write_state 1 1000000
	FAKE_NOW=1000300
	export FAKE_NOW
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	[ "$(notify_count)" -eq 0 ]

	for FAKE_NOW in 1000360 1000420 1000480; do
		export FAKE_NOW
		: >"$SYSTEMCTL_LOG"
		run "$SCRIPT" target
		[ "$status" -eq 0 ]
		assert_not_restarted
		[ "$(notify_count)" -eq 0 ]
	done

	FAKE_NOW=1001200
	export FAKE_NOW
	write_sync_state 1000000 1001200
	: >"$SYSTEMCTL_LOG"
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_restarted
	[ "$(notify_count)" -eq 1 ]
	[ ! -f "$STATE_DIR/full_node_sync_skip_since" ]

	FAKE_NOW=1001260
	export FAKE_NOW
	: >"$SYSTEMCTL_LOG"
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	[[ "$output" == *"/full_node is syncing"* ]]
	[ "$(notify_count)" -eq 1 ]
}

@test "sync skip state resets when syncing ends" {
	render_script
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	grep -q '^since=1000000$' "$STATE_DIR/full_node_sync_skip_since"

	export FAKE_SYNCING_CODE=500
	FAKE_NOW=1000060
	export FAKE_NOW
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_restarted
	[ ! -f "$STATE_DIR/full_node_sync_skip_since" ]

	export FAKE_SYNCING_CODE=200
	FAKE_NOW=1000120
	export FAKE_NOW
	: >"$SYSTEMCTL_LOG"
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	grep -q '^since=1000120$' "$STATE_DIR/full_node_sync_skip_since"
}

@test "sync skip state resets after the recovery gap" {
	render_script
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	FAKE_NOW=1000181
	export FAKE_NOW
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	grep -q '^since=1000181$' "$STATE_DIR/full_node_sync_skip_since"
	grep -q '^last=1000181$' "$STATE_DIR/full_node_sync_skip_since"
}

@test "recovery gap resets a sync skip window before its new cap alerts" {
	SYNC_MAX=300 render_script
	write_sync_state 1000000 1000000
	FAKE_NOW=1000500
	export FAKE_NOW
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	grep -q '^since=1000500$' "$STATE_DIR/full_node_sync_skip_since"
	grep -q '^last=1000500$' "$STATE_DIR/full_node_sync_skip_since"
	[ "$(notify_count)" -eq 0 ]

	advance_sync_skips 1000500 1000740
	FAKE_NOW=1000800
	export FAKE_NOW
	: >"$SYSTEMCTL_LOG"
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_restarted
	[[ "$output" == *"max full node sync skip duration 300s reached"* ]]
	[ "$(notify_count)" -eq 1 ]
	[ ! -f "$STATE_DIR/full_node_sync_skip_since" ]
}

@test "malformed sync skip state does not skip" {
	render_script
	printf 'garbage\n' >"$STATE_DIR/full_node_sync_skip_since"
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_restarted
	[[ "$output" == *"sync skip state was unusable"* ]]
	[ ! -f "$STATE_DIR/full_node_sync_skip_since" ]

	: >"$SYSTEMCTL_LOG"
	printf 'since=1000000\nlast=1000000\nalerted=0\n' >"$STATE_DIR/full_node_sync_skip_since"
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_restarted
	[[ "$output" == *"sync skip state was unusable"* ]]
	[ ! -f "$STATE_DIR/full_node_sync_skip_since" ]

	: >"$SYSTEMCTL_LOG"
	printf 'since=1000000\nlast=1000000\nextra=1\n' >"$STATE_DIR/full_node_sync_skip_since"
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_restarted
	[ ! -f "$STATE_DIR/full_node_sync_skip_since" ]
}

@test "a two-line sync skip state is accepted without an alerted field" {
	render_script
	printf 'since=1000000\nlast=1000000\n' >"$STATE_DIR/full_node_sync_skip_since"
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	grep -q '^since=1000000$' "$STATE_DIR/full_node_sync_skip_since"
	grep -q '^last=1000000$' "$STATE_DIR/full_node_sync_skip_since"
	[ "$(wc -l <"$STATE_DIR/full_node_sync_skip_since")" -eq 2 ]
	! grep -q '^alerted=' "$STATE_DIR/full_node_sync_skip_since"
}

@test "future sync skip state does not skip" {
	render_script
	write_sync_state 1000060 1000060
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_restarted
	[[ "$output" == *"sync skip state is in the future"* ]]
	[ ! -f "$STATE_DIR/full_node_sync_skip_since" ]

	: >"$SYSTEMCTL_LOG"
	write_sync_state 1000000 1000060
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_restarted
}

@test "an unusable state directory does not skip for sync" {
	render_script
	rm -rf "$STATE_DIR"
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_restarted
	[[ "$output" == *"not a usable directory"* ]]
}

@test "sync skip with backoff false uses plain restart and alerts on restart" {
	ALERT=true render_script
	export FAKE_SYNCING_CODE=500
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	[ "$(grep -E '^(stop|start) chia.target$' "$SYSTEMCTL_LOG")" = "stop chia.target
start chia.target" ]
	assert_no_kill
	grep -q 'restarted' "$NOTIFY_LOG"
}

@test "sync skip with backoff true leaves backoff state untouched" {
	BACKOFF=true render_script
	write_state 2 1000000
	local before
	before=$(cat "$STATE_DIR/state")
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	[ "$(cat "$STATE_DIR/state")" = "$before" ]
	grep -q '^since=1000000$' "$STATE_DIR/full_node_sync_skip_since"
}

@test "sync skip with backoff true does not create backoff state" {
	BACKOFF=true render_script
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	[ ! -f "$STATE_DIR/state" ]
}

@test "a non-skipped call with backoff true uses backoff state" {
	BACKOFF=true render_script
	export FAKE_SYNCING_CODE=500
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_restarted
	grep -q '^target_restarts=1$' "$STATE_DIR/state"
	[ ! -f "$STATE_DIR/full_node_sync_skip_since" ]
}

@test "both gates enabled refreshes the timelord window while skipping for sync" {
	ENABLED_SERVICES='["full-node","timelord"]' BACKOFF=true SKIP_TIMELORD=true render_script
	export FAKE_SYNCING_CODE=500
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	grep -q '^since=1000000$' "$STATE_DIR/timelord_skip_since"

	export FAKE_SYNCING_CODE=200
	FAKE_NOW=1000120
	export FAKE_NOW
	: >"$SYSTEMCTL_LOG"
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	[[ "$output" == *"/full_node is syncing"* ]]
	grep -q '^since=1000000$' "$STATE_DIR/timelord_skip_since"
	grep -q '^last=1000120$' "$STATE_DIR/timelord_skip_since"

	export FAKE_SYNCING_CODE=500
	FAKE_NOW=1000180
	export FAKE_NOW
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	grep -q '^since=1000000$' "$STATE_DIR/timelord_skip_since"
	grep -q '^last=1000180$' "$STATE_DIR/timelord_skip_since"
	grep -q '^since=1000120$' "$STATE_DIR/full_node_sync_skip_since"
	grep -q '^last=1000120$' "$STATE_DIR/full_node_sync_skip_since"
}

@test "a transient non-200 ports probe while backoff defers keeps the sync skip window" {
	SYNC_MAX=300 BACKOFF=true render_script
	write_state 1 1000000
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	grep -q '^since=1000000$' "$STATE_DIR/full_node_sync_skip_since"

	FAKE_NOW=1000060
	export FAKE_NOW
	export FAKE_PORTS_CODE=500
	: >"$SYSTEMCTL_LOG"
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	[[ "$output" == *"/full_node/ports returned HTTP 500; not skipping restart"* ]]
	grep -q '^since=1000000$' "$STATE_DIR/full_node_sync_skip_since"
	grep -q '^last=1000000$' "$STATE_DIR/full_node_sync_skip_since"

	export FAKE_PORTS_CODE=200
	FAKE_NOW=1000120
	export FAKE_NOW
	: >"$SYSTEMCTL_LOG"
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	[[ "$output" == *"/full_node is syncing"* ]]
	grep -q '^since=1000000$' "$STATE_DIR/full_node_sync_skip_since"
	grep -q '^last=1000120$' "$STATE_DIR/full_node_sync_skip_since"

	advance_sync_skips 1000120 1000300
	FAKE_NOW=1000300
	export FAKE_NOW
	: >"$SYSTEMCTL_LOG"
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	[[ "$output" == *"max full node sync skip duration 300s reached"* ]]
	grep -q '^since=1000000$' "$STATE_DIR/full_node_sync_skip_since"
	grep -q '^last=1000300$' "$STATE_DIR/full_node_sync_skip_since"
}

@test "a transient non-200 syncing probe while backoff defers keeps the sync skip window" {
	SYNC_MAX=300 BACKOFF=true render_script
	write_state 1 1000000
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	grep -q '^since=1000000$' "$STATE_DIR/full_node_sync_skip_since"

	FAKE_NOW=1000060
	export FAKE_NOW
	export FAKE_SYNCING_CODE=500
	: >"$SYSTEMCTL_LOG"
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	[[ "$output" == *"/full_node/syncing returned HTTP 500; not skipping restart"* ]]
	grep -q '^since=1000000$' "$STATE_DIR/full_node_sync_skip_since"
	grep -q '^last=1000000$' "$STATE_DIR/full_node_sync_skip_since"

	export FAKE_SYNCING_CODE=200
	FAKE_NOW=1000120
	export FAKE_NOW
	: >"$SYSTEMCTL_LOG"
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	[[ "$output" == *"/full_node is syncing"* ]]
	grep -q '^since=1000000$' "$STATE_DIR/full_node_sync_skip_since"
	grep -q '^last=1000120$' "$STATE_DIR/full_node_sync_skip_since"

	advance_sync_skips 1000120 1000300
	FAKE_NOW=1000300
	export FAKE_NOW
	: >"$SYSTEMCTL_LOG"
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	[[ "$output" == *"max full node sync skip duration 300s reached"* ]]
	grep -q '^since=1000000$' "$STATE_DIR/full_node_sync_skip_since"
	grep -q '^last=1000300$' "$STATE_DIR/full_node_sync_skip_since"
}

@test "both gates enabled keeps the sync skip window when the timelord gate defers" {
	SYNC_MAX=300 ENABLED_SERVICES='["full-node","timelord"]' SKIP_TIMELORD=true render_script
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	grep -q '^since=1000000$' "$STATE_DIR/full_node_sync_skip_since"

	FAKE_NOW=1000060
	export FAKE_NOW
	export FAKE_SYNCING_CODE=500
	: >"$SYSTEMCTL_LOG"
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	[[ "$output" == *"timelord is producing proofs"* ]]
	grep -q '^since=1000000$' "$STATE_DIR/full_node_sync_skip_since"
	grep -q '^last=1000000$' "$STATE_DIR/full_node_sync_skip_since"

	export FAKE_SYNCING_CODE=200
	FAKE_NOW=1000120
	export FAKE_NOW
	: >"$SYSTEMCTL_LOG"
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	[[ "$output" == *"/full_node is syncing"* ]]
	grep -q '^since=1000000$' "$STATE_DIR/full_node_sync_skip_since"
	grep -q '^last=1000120$' "$STATE_DIR/full_node_sync_skip_since"

	advance_sync_skips 1000120 1000300
	FAKE_NOW=1000300
	export FAKE_NOW
	: >"$SYSTEMCTL_LOG"
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	[[ "$output" == *"max full node sync skip duration 300s reached"* ]]
	grep -q '^since=1000000$' "$STATE_DIR/full_node_sync_skip_since"
	grep -q '^last=1000300$' "$STATE_DIR/full_node_sync_skip_since"
}

@test "an inactive full node unit while backoff defers keeps the sync skip window" {
	BACKOFF=true render_script
	write_state 1 1000000
	write_sync_state 1000000 1000000
	FAKE_NOW=1000060
	export FAKE_NOW
	export FULL_NODE_ACTIVE=0
	export FAKE_PORTS_CODE=500
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	[[ "$output" == *"full node unit is not active; not skipping restart"* ]]
	grep -q '^since=1000000$' "$STATE_DIR/full_node_sync_skip_since"
	grep -q '^last=1000000$' "$STATE_DIR/full_node_sync_skip_since"
	[ ! -s "$CURL_LOG" ]
}

@test "a sync skip leaves an expired timelord window unchanged" {
	ENABLED_SERVICES='["full-node","timelord"]' BACKOFF=true SKIP_TIMELORD=true render_script
	printf 'since=990000\nlast=990000\n' >"$STATE_DIR/timelord_skip_since"
	export FAKE_SYNCING_CODE=200
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	[[ "$output" == *"/full_node is syncing"* ]]
	grep -q '^since=990000$' "$STATE_DIR/timelord_skip_since"
	grep -q '^last=990000$' "$STATE_DIR/timelord_skip_since"
	[ "$(wc -l <"$STATE_DIR/timelord_skip_since")" -eq 2 ]

	export FAKE_SYNCING_CODE=500
	FAKE_NOW=1000060
	export FAKE_NOW
	: >"$SYSTEMCTL_LOG"
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	[[ "$output" != *"max skip duration"* ]]
	grep -q '^since=1000060$' "$STATE_DIR/timelord_skip_since"
	grep -q '^last=1000060$' "$STATE_DIR/timelord_skip_since"
}

@test "both gates enabled sync skip does not create a timelord window" {
	ENABLED_SERVICES='["full-node","timelord"]' BACKOFF=true SKIP_TIMELORD=true render_script
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	[ -f "$STATE_DIR/full_node_sync_skip_since" ]
	[ ! -f "$STATE_DIR/timelord_skip_since" ]
}

@test "both gates enabled sync skip leaves backoff state untouched" {
	ENABLED_SERVICES='["full-node","timelord"]' BACKOFF=true SKIP_TIMELORD=true render_script
	write_state 3 1000000
	local before
	before=$(cat "$STATE_DIR/state")
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	[ "$(cat "$STATE_DIR/state")" = "$before" ]
}

@test "both gates enabled sync cap alert waits while timelord gate skips" {
	SYNC_MAX=300 ENABLED_SERVICES='["full-node","timelord"]' SKIP_TIMELORD=true render_script
	write_sync_state 1000000 1000300
	FAKE_NOW=1000300
	export FAKE_NOW
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_not_restarted
	[[ "$output" == *"timelord is producing proofs"* ]]
	[ "$(notify_count)" -eq 0 ]

	for FAKE_NOW in 1000360 1000420 1000480; do
		export FAKE_NOW
		: >"$SYSTEMCTL_LOG"
		run "$SCRIPT" target
		[ "$status" -eq 0 ]
		assert_not_restarted
		[[ "$output" == *"timelord is producing proofs"* ]]
		[ "$(notify_count)" -eq 0 ]
	done

	export FAKE_TIMELORD_CODE=500
	FAKE_NOW=1000540
	export FAKE_NOW
	: >"$SYSTEMCTL_LOG"
	run "$SCRIPT" target
	[ "$status" -eq 0 ]
	assert_restarted
	[ "$(notify_count)" -eq 1 ]
	[ ! -f "$STATE_DIR/full_node_sync_skip_since" ]
}
