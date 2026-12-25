#!/usr/bin/env bash
set -euo pipefail

baseline_ref=${1:-origin/main}
repo_root=$(git rev-parse --show-toplevel)
template_dir="${repo_root}/chia-blockchain/templates"
workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT

export ANSIBLE_LOCALHOST_WARNING=False
export ANSIBLE_INVENTORY_UNPARSED_WARNING=False

render() {
	local src=$1 dest=$2 extra=$3
	ansible localhost -c local -m template \
		-a "src=${src} dest=${dest}" \
		-e @"${repo_root}/chia-blockchain/defaults/main.yml" \
		-e @"${repo_root}/chia-blockchain/vars/main.yml" \
		-e "$extra" >/dev/null
}

for name in monit_config.j2 monit_hw_vdf.j2 monit-chia-restart.sh.j2; do
	git -C "$repo_root" show "${baseline_ref}:chia-blockchain/templates/${name}" >"${workdir}/baseline-${name}"
done

services_options=(
	'["full-node","timelord"]'
	'["full-node"]'
	'["timelord"]'
)
backoff_options=('false' '"false"' '"no"')
skip_options=('false' '"false"' '"no"')

total=0
matched=0
failures=0
first_diff=0

for services in "${services_options[@]}"; do
	for ports in true false; do
		for alert in true false; do
			for healthcheck in true false; do
				for backoff in "${backoff_options[@]}"; do
					total=$((total + 1))
					extra=$(printf '{"chia_enabled_services":%s,"chia_monit_check_full_node_ports":%s,"chia_monit_alert_on_restart":%s,"chia_add_healthcheck_service":%s,"chia_monit_restart_backoff":%s,"chia_monit_skip_restart_when_timelord_active":false,"chia_monit_skip_restart_when_full_node_syncing":false}' \
						"$services" "$ports" "$alert" "$healthcheck" "$backoff")
					combo="services=${services} ports=${ports} alert=${alert} healthcheck=${healthcheck} backoff=${backoff} skip=false sync=false"
					combo_failed=0
					for name in monit_config.j2 monit_hw_vdf.j2 monit-chia-restart.sh.j2; do
						render "${template_dir}/${name}" "${workdir}/actual-${name}" "$extra"
						render "${workdir}/baseline-${name}" "${workdir}/expected-${name}" "$extra"
						if cmp -s "${workdir}/expected-${name}" "${workdir}/actual-${name}"; then
							continue
						fi
						combo_failed=1
						failures=$((failures + 1))
						printf 'FAIL %s template=%s\n' "$combo" "$name"
						if [ "$first_diff" -eq 0 ]; then
							diff -u "${workdir}/expected-${name}" "${workdir}/actual-${name}" || true
							first_diff=1
						fi
					done
					if [ "$combo_failed" -eq 0 ]; then
						matched=$((matched + 1))
					fi
				done
			done
		done
	done
done

if [ "$failures" -ne 0 ]; then
	printf '%d of %d combinations matched; %d template render(s) differed\n' "$matched" "$total" "$failures"
	exit 1
fi

for skip in "${skip_options[@]}"; do
	extra=$(printf '{"chia_enabled_services":["full-node","timelord"],"chia_monit_restart_backoff":false,"chia_monit_skip_restart_when_timelord_active":%s,"chia_monit_skip_restart_when_full_node_syncing":false}' "$skip")
	for name in monit_config.j2 monit_hw_vdf.j2 monit-chia-restart.sh.j2; do
		render "${template_dir}/${name}" "${workdir}/actual-${name}" "$extra"
		render "${workdir}/baseline-${name}" "${workdir}/expected-${name}" "$extra"
		if ! cmp -s "${workdir}/expected-${name}" "${workdir}/actual-${name}"; then
			printf 'FAIL explicit skip=%s template=%s differed from %s\n' "$skip" "$name" "$baseline_ref"
			diff -u "${workdir}/expected-${name}" "${workdir}/actual-${name}" || true
			exit 1
		fi
	done
done

for pair in "monit_config.j2 target" "monit_hw_vdf.j2 hw-vdf"; do
	name=${pair% *}
	command_name=${pair#* }
	render "${template_dir}/${name}" "${workdir}/backoff-${name}" \
		'{"chia_enabled_services":["full-node"],"chia_monit_check_full_node_ports":false,"chia_monit_alert_on_restart":false,"chia_add_healthcheck_service":true,"chia_monit_restart_backoff":true}'
	expected="restart program = \"/etc/monit/monit-chia-restart-chia.sh ${command_name}\""
	if ! grep -Fq "$expected" "${workdir}/backoff-${name}"; then
		printf 'FAIL backoff=true %s is missing: %s\n' "$name" "$expected"
		exit 1
	fi
	if grep -Fq 'reset-' "${workdir}/backoff-${name}"; then
		printf 'FAIL backoff=true %s contains reset-\n' "$name"
		exit 1
	fi
done

for backoff in true false; do
	render "${template_dir}/monit_config.j2" "${workdir}/alert-${backoff}.j2" \
		"{\"chia_monit_alert_on_restart\":true,\"chia_monit_restart_backoff\":${backoff}}"
	if [ "$backoff" = true ] && grep -Fq 'monit-notify-chia.sh' "${workdir}/alert-${backoff}.j2"; then
		printf 'FAIL backoff=true alert=true monit_config.j2 contains monit-notify-chia.sh\n'
		exit 1
	fi
	if [ "$backoff" = false ] && ! grep -Fq 'monit-notify-chia.sh' "${workdir}/alert-${backoff}.j2"; then
		printf 'FAIL backoff=false alert=true monit_config.j2 is missing monit-notify-chia.sh\n'
		exit 1
	fi
done

render "${template_dir}/monit_config.j2" "${workdir}/skip-monit" \
	'{"chia_enabled_services":["full-node","timelord"],"chia_monit_restart_backoff":false,"chia_monit_skip_restart_when_timelord_active":true,"chia_monit_alert_on_restart":true}'
if ! grep -Fq 'restart program = "/etc/monit/monit-chia-restart-chia.sh target"' "${workdir}/skip-monit"; then
	printf 'FAIL skip=true backoff=false monit_config.j2 is missing the restart program\n'
	exit 1
fi
if grep -Fq 'monit-notify-chia.sh' "${workdir}/skip-monit"; then
	printf 'FAIL skip=true alert=true monit_config.j2 contains monit-notify-chia.sh\n'
	exit 1
fi
if ! grep -Fq 'request "/timelord"' "${workdir}/skip-monit"; then
	printf 'FAIL skip=true monit_config.j2 dropped the /timelord restart check\n'
	exit 1
fi

render "${template_dir}/monit_config.j2" "${workdir}/skip-backoff-monit" \
	'{"chia_enabled_services":["full-node","timelord"],"chia_monit_restart_backoff":true,"chia_monit_skip_restart_when_timelord_active":true}'
if ! grep -Fq 'restart program = "/etc/monit/monit-chia-restart-chia.sh target"' "${workdir}/skip-backoff-monit"; then
	printf 'FAIL skip=true backoff=true monit_config.j2 is missing the restart program\n'
	exit 1
fi

render "${template_dir}/monit_config.j2" "${workdir}/skip-timelord-only" \
	'{"chia_enabled_services":["timelord"],"chia_monit_restart_backoff":false,"chia_monit_skip_restart_when_timelord_active":true}'
if grep -Fq 'restart program =' "${workdir}/skip-timelord-only"; then
	printf 'FAIL skip=true timelord-only monit_config.j2 routed through the restart script\n'
	exit 1
fi

render "${template_dir}/monit-chia-restart.sh.j2" "${workdir}/skip-script" \
	'{"chia_enabled_services":["full-node","timelord"],"chia_monit_restart_backoff":false,"chia_monit_skip_restart_when_timelord_active":true}'
if ! grep -Fq 'skip_if_timelord_active' "${workdir}/skip-script"; then
	printf 'FAIL skip=true restart script is missing the timelord-active gate\n'
	exit 1
fi
if ! grep -Fq '/full_node/ports' "${workdir}/skip-script" || ! grep -Fq '/timelord' "${workdir}/skip-script"; then
	printf 'FAIL skip=true restart script does not probe /full_node/ports and /timelord\n'
	exit 1
fi
if ! grep -Fq 'SKIP_MAX_SECONDS=3600' "${workdir}/skip-script"; then
	printf 'FAIL skip=true restart script is missing the skip duration cap\n'
	exit 1
fi

render "${template_dir}/monit-chia-restart.sh.j2" "${workdir}/skip-backoff-script" \
	'{"chia_enabled_services":["full-node","timelord"],"chia_monit_restart_backoff":true,"chia_monit_skip_restart_when_timelord_active":true}'
if ! grep -Fq 'BACKOFF=1' "${workdir}/skip-backoff-script" || ! grep -Fq 'skip_if_timelord_active' "${workdir}/skip-backoff-script"; then
	printf 'FAIL skip=true backoff=true restart script is missing backoff or the timelord gate\n'
	exit 1
fi

for backoff in true false; do
	render "${template_dir}/monit_config.j2" "${workdir}/sync-monit-${backoff}" \
		"{\"chia_enabled_services\":[\"full-node\"],\"chia_monit_restart_backoff\":${backoff},\"chia_monit_skip_restart_when_full_node_syncing\":true,\"chia_monit_alert_on_restart\":true}"
	if ! grep -Fq 'restart program = "/etc/monit/monit-chia-restart-chia.sh target"' "${workdir}/sync-monit-${backoff}"; then
		printf 'FAIL sync=true backoff=%s monit_config.j2 is missing the restart program\n' "$backoff"
		exit 1
	fi
	if grep -Fq 'monit-notify-chia.sh' "${workdir}/sync-monit-${backoff}"; then
		printf 'FAIL sync=true backoff=%s alert=true monit_config.j2 contains monit-notify-chia.sh\n' "$backoff"
		exit 1
	fi
done

render "${template_dir}/monit_config.j2" "${workdir}/sync-timelord-only" \
	'{"chia_enabled_services":["timelord"],"chia_monit_restart_backoff":false,"chia_monit_skip_restart_when_full_node_syncing":true}'
if grep -Fq 'restart program =' "${workdir}/sync-timelord-only"; then
	printf 'FAIL sync=true timelord-only monit_config.j2 routed through the restart script\n'
	exit 1
fi

render "${template_dir}/monit_config.j2" "${workdir}/sync-no-healthcheck" \
	'{"chia_enabled_services":["full-node"],"chia_add_healthcheck_service":false,"chia_monit_restart_backoff":false,"chia_monit_skip_restart_when_full_node_syncing":true}'
if grep -Fq 'restart program =' "${workdir}/sync-no-healthcheck"; then
	printf 'FAIL sync=true healthcheck=false monit_config.j2 routed through the restart script\n'
	exit 1
fi

render "${template_dir}/monit-chia-restart.sh.j2" "${workdir}/sync-script" \
	'{"chia_enabled_services":["full-node"],"chia_monit_restart_backoff":false,"chia_monit_skip_restart_when_full_node_syncing":true}'
if ! grep -Fq 'skip_if_full_node_syncing' "${workdir}/sync-script"; then
	printf 'FAIL sync=true restart script is missing the full-node sync gate\n'
	exit 1
fi
if ! grep -Fq '/full_node/syncing' "${workdir}/sync-script" || ! grep -Fq '/full_node/ports' "${workdir}/sync-script"; then
	printf 'FAIL sync=true restart script does not probe /full_node/ports and /full_node/syncing\n'
	exit 1
fi
if ! grep -Fq 'SYNC_STARTUP_GRACE_SECONDS=600' "${workdir}/sync-script"; then
	printf 'FAIL sync=true restart script is missing the startup grace setting\n'
	exit 1
fi
if ! grep -Fq 'SYNC_SKIP_MAX_SECONDS=21600' "${workdir}/sync-script"; then
	printf 'FAIL sync=true restart script is missing the sync skip duration cap\n'
	exit 1
fi

render "${template_dir}/monit-chia-restart.sh.j2" "${workdir}/sync-both-script" \
	'{"chia_enabled_services":["full-node","timelord"],"chia_monit_restart_backoff":true,"chia_monit_skip_restart_when_timelord_active":true,"chia_monit_skip_restart_when_full_node_syncing":true}'
if [ "$(grep -c '^BACKOFF=' "${workdir}/sync-both-script")" -ne 1 ]; then
	printf 'FAIL sync=true timelord=true restart script does not define BACKOFF exactly once\n'
	exit 1
fi
if ! grep -Fq 'refresh_timelord_skip_last' "${workdir}/sync-both-script"; then
	printf 'FAIL sync=true timelord=true restart script is missing the timelord window refresh\n'
	exit 1
fi

printf '%d combinations matched\n' "$matched"
