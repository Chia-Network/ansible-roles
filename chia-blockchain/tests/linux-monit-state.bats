#!/usr/bin/env bats

load task-helpers

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	TASKS="$REPO_ROOT/chia-blockchain/tasks/linux.yml"
}

@test "legacy state removal is ordered and runs exactly once" {
	command -v python3 >/dev/null 2>&1 || skip "python3 not found on PATH"
	python3 -c 'import yaml' >/dev/null 2>&1 || skip "python3 yaml not found"
	local names legacy_line wrapper_line
	names=$(task_names)
	[ "$(printf '%s\n' "$names" | grep -c -Fx "Remove legacy chia monit restart state directory")" -eq 1 ]
	legacy_line=$(printf '%s\n' "$names" | grep -n -Fx "Remove legacy chia monit restart state directory" | cut -d: -f1)
	wrapper_line=$(printf '%s\n' "$names" | grep -n -Fx "Add monit restart backoff wrapper" | cut -d: -f1)
	[ "$wrapper_line" -lt "$legacy_line" ]
}
