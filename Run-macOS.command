#!/bin/bash
base=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
bash "$base/run.sh" "$@"
code=$?
if [ -t 0 ];then printf '\nPress Enter to close.';read -r ignored;fi
exit "$code"
