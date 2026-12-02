#!/usr/bin/env bats

load task-helpers

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	TASKS="$REPO_ROOT/chia-blockchain/tasks/linux.yml"
	command -v ansible >/dev/null 2>&1 || skip "ansible not found on PATH"
	RENDERED="$BATS_TEST_TMPDIR/chia-hw-vdf.service"
	TARGET_RENDERED="$BATS_TEST_TMPDIR/chia.target"
	render
}

render() {
	local extra=${EXTRA_VARS:-"{}"}
	role_ansible ansible localhost -c local -m template \
		-a "src=${REPO_ROOT}/chia-blockchain/templates/systemd/chia-hw-vdf.service.j2 dest=${RENDERED}" \
		-e "$extra" >/dev/null
}

render_target() {
	local extra=${EXTRA_VARS:-"{}"}
	role_ansible ansible localhost -c local -m template \
		-a "src=${REPO_ROOT}/chia-blockchain/templates/systemd/chia.target.j2 dest=${TARGET_RENDERED}" \
		-e "chia_service_base=chia" \
		-e "$extra" >/dev/null
}

render_disabled_services() {
	local extra=$1
	role_ansible ansible localhost -c local -m debug -a var=chia_disabled_services \
		-e "$extra"
}

build_loop_playbook() {
	local task_yaml=$1 debug_yaml=$2 playbook=$3
	python3 - "$task_yaml" "$debug_yaml" <<'PY'
import sys
import yaml

source, dest = sys.argv[1], sys.argv[2]
with open(source) as handle:
    task = yaml.safe_load(handle)[0]
debug = {
    "name": "Debug disabled services",
    "ansible.builtin.debug": {"msg": "{{ item }}"},
    "with_items": task["with_items"],
}
with open(dest, "w") as handle:
    yaml.safe_dump([debug], handle, sort_keys=False)
PY
	write_playbook "$debug_yaml" "$playbook"
}

@test "default render has restart and timelord ordering" {
	grep -Fx 'Restart=on-failure' "$RENDERED"
	grep -Fx 'RestartSec=30' "$RENDERED"
	grep -Fx 'RestartSteps=4' "$RENDERED"
	grep -Fx 'RestartMaxDelaySec=300' "$RENDERED"
	grep -Fx 'StartLimitIntervalSec=0' "$RENDERED"
	grep -Fx 'PartOf=chia.target' "$RENDERED"
	grep -Fx 'PartOf=chia-timelord.service' "$RENDERED"
	grep -Fx 'After=chia-timelord.service' "$RENDERED"
}

@test "custom service base renders the matching timelord unit" {
	EXTRA_VARS='{"chia_service_base":"chia2"}' render
	grep -Fx 'PartOf=chia2-timelord.service' "$RENDERED"
	grep -Fx 'After=chia2-timelord.service' "$RENDERED"
}

@test "target wants hw-vdf when enabled" {
	EXTRA_VARS='{"chia_enabled_services":["full-node"],"chia_enable_hw_vdf":true}' render_target
	[ "$(grep -c '^Wants=chia-hw-vdf\.service$' "$TARGET_RENDERED")" -eq 1 ]
}

@test "target does not want hw-vdf when disabled" {
	EXTRA_VARS='{"chia_enabled_services":["full-node"],"chia_enable_hw_vdf":false}' render_target
	! grep -q '^Wants=chia-hw-vdf\.service$' "$TARGET_RENDERED"
}

@test "target does not duplicate hw-vdf when already enabled" {
	EXTRA_VARS='{"chia_enabled_services":["full-node","hw-vdf"],"chia_enable_hw_vdf":true}' render_target
	[ "$(grep -c '^Wants=chia-hw-vdf\.service$' "$TARGET_RENDERED")" -eq 1 ]
}

@test "target treats string false as disabled for hw-vdf" {
	EXTRA_VARS='{"chia_enabled_services":["full-node"],"chia_enable_hw_vdf":"false"}' render_target
	! grep -q '^Wants=chia-hw-vdf\.service$' "$TARGET_RENDERED"
}

@test "disabled services exclude daemon and an enabled hw-vdf" {
	run render_disabled_services '{"chia_enabled_services":["full-node"],"chia_enable_hw_vdf":true}'
	[ "$status" -eq 0 ]
	[[ "$output" == *timelord* ]]
	[[ "$output" != *hw-vdf* ]]
	[[ "$output" != *daemon* ]]
}

@test "disabled services include hw-vdf when it is not enabled" {
	run render_disabled_services '{"chia_enabled_services":["full-node"],"chia_enable_hw_vdf":false}'
	[ "$status" -eq 0 ]
	[[ "$output" == *hw-vdf* ]]
}

@test "disabled services include hw-vdf when it is the string false" {
	run render_disabled_services '{"chia_enabled_services":["full-node"],"chia_enable_hw_vdf":"false"}'
	[ "$status" -eq 0 ]
	[[ "$output" == *hw-vdf* ]]
}

@test "stop and disable loop uses the role-derived disabled services" {
	local task_yaml="$BATS_TEST_TMPDIR/stop-task.yml"
	local debug_yaml="$BATS_TEST_TMPDIR/stop-debug.yml"
	local playbook="$BATS_TEST_TMPDIR/stop-playbook.yml"
	extract_task "Ensure services that are not supposed to be enabled are stopped and disabled in systemd" "$task_yaml"
	build_loop_playbook "$task_yaml" "$debug_yaml" "$playbook"
	run role_ansible ansible-playbook -i localhost, -c local "$playbook" \
		-e '{"chia_enabled_services":["full-node"],"chia_enable_hw_vdf":true}'
	[ "$status" -eq 0 ]
	[[ "$output" != *hw-vdf* ]]
	[[ "$output" == *timelord* ]]
}

@test "target render keeps the enabled service order across hash seeds" {
	local seed expected
	local -a rendered=()
	for seed in 1 2 3; do
		PYTHONHASHSEED=$seed EXTRA_VARS='{"chia_enabled_services":["full-node","timelord","wallet","farmer"],"chia_enable_hw_vdf":true}' render_target
		cp "$TARGET_RENDERED" "$BATS_TEST_TMPDIR/chia.target.$seed"
		rendered+=("$BATS_TEST_TMPDIR/chia.target.$seed")
	done
	cmp -s "${rendered[0]}" "${rendered[1]}"
	cmp -s "${rendered[0]}" "${rendered[2]}"
	expected=$(printf '%s\n' \
		'Wants=chia-daemon.service' \
		'Wants=chia-full-node.service' \
		'Wants=chia-timelord.service' \
		'Wants=chia-wallet.service' \
		'Wants=chia-farmer.service' \
		'Wants=chia-hw-vdf.service')
	[ "$(grep '^Wants=' "${rendered[0]}")" = "$expected" ]
}

@test "disabled services render is order-stable across hash seeds" {
	local seed output expected
	for seed in 1 2 3; do
		output=$(PYTHONHASHSEED=$seed render_disabled_services \
			'{"chia_enabled_services":["full-node","timelord","wallet","farmer"],"chia_enable_hw_vdf":true}')
		if [ "$seed" = 1 ]; then
			expected=$output
		else
			[ "$output" = "$expected" ]
		fi
	done
}
