_task_helper() {
	local name=$1 dest=$2 mode=$3
	python3 - "$TASKS" "$mode" "$name" >"$dest" <<'PY'
import sys
import yaml

path, mode, name = sys.argv[1], sys.argv[2], sys.argv[3]
with open(path) as handle:
    data = yaml.safe_load(handle)


def flatten(tasks):
    for task in tasks or []:
        if not isinstance(task, dict):
            continue
        if "block" in task:
            yield from flatten(task.get("block"))
            yield from flatten(task.get("rescue"))
            yield from flatten(task.get("always"))
        else:
            yield task


flat = list(flatten(data))
if mode == "names":
    for task in flat:
        print(task.get("name"))
else:
    for task in flat:
        if task.get("name") == name:
            task.pop("when", None)
            yaml.safe_dump([task], sys.stdout, sort_keys=False)
            break
    else:
        sys.exit("task not found: " + name)
PY
}

extract_task() {
	local name=$1 dest=$2
	_task_helper "$name" "$dest" extract
}

task_names() {
	_task_helper "" /dev/stdout names
}

role_ansible() {
	ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False \
		"$1" \
		-e @"${REPO_ROOT}/chia-blockchain/defaults/main.yml" \
		-e @"${REPO_ROOT}/chia-blockchain/vars/main.yml" \
		"${@:2}"
}

write_playbook() {
	local task_yaml=$1 playbook=$2
	{
		printf '%s\n' '---'
		printf '%s\n' '- hosts: localhost'
		printf '%s\n' '  connection: local'
		printf '%s\n' '  gather_facts: false'
		printf '%s\n' '  tasks:'
		sed 's/^/    /' "$task_yaml"
	} >"$playbook"
}
