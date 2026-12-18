#!/usr/bin/env bash
# Scenario checks of the template workflows on one Hop version (spec "Testing").
# Prerequisite: tests/hop/lab.sh up. Makes a fresh copy of the working tree first.
# Usage: tests/hop/scenarios.sh <hop version>   (exit 1 if a check failed)
set -uo pipefail
unset CDPATH
HERE="$(cd "$(dirname "$0")" && pwd -P)"
LAB="$HERE/lab.sh"
LOG="$HERE/work/hoprun.log"
COPY="$HERE/work/copy"
VER="${1:?usage: tests/hop/scenarios.sh <hop version>}"
failed=0

check() { # check <description> <command...>
  if "${@:2}"; then echo "  ok   $1"; else echo "  FAIL $1"; failed=1; fi
}
run() { RC="$("$LAB" run "$VER" "$@" | sed -n 's/^RC=//p')"; }
rc_is() { [[ "$RC" == "$1" ]]; }
log_has() { grep -qF -- "$1" "$LOG"; }
log_lacks() { ! grep -qF -- "$1" "$LOG"; }
sql_is() { [[ "$("$LAB" sql "$1")" == "$2" ]]; }
marker_is() { [[ "$(cat "$COPY/temp/result" 2>/dev/null)" == "$1" ]]; }
reset() {
  "$LAB" sql "UPDATE config.integrations_processes SET is_running='N', is_active='Y'" >/dev/null
  rm -f "$COPY"/config/*.properties "$COPY/temp/result"
}

s_default() {
  echo "default process"
  reset
  run main.hwf "p_base_process_name=default"
  check "exit code 0" rc_is 0
  check "last run of default is T" sql_is \
    "SELECT proc_status FROM logs.integrations_logs WHERE integrations_processes_id='default' ORDER BY date_started DESC LIMIT 1" T
  check "lock released" sql_is "SELECT is_running FROM config.integrations_processes WHERE short_name='default'" N
}

s_regression() {
  echo "regression: paused, locked, result marker"
  reset
  "$LAB" sql "UPDATE config.integrations_processes SET is_active='N' WHERE short_name='default'" >/dev/null
  run main.hwf "p_base_process_name=default" "SERASOFT_RESULT_FILE=/project/temp/result"
  check "paused: exit code 1" rc_is 1
  check "paused: marker skipped_paused" marker_is skipped_paused
  reset
  "$LAB" sql "UPDATE config.integrations_processes SET is_running='Y' WHERE short_name='default'" >/dev/null
  run main.hwf "p_base_process_name=default" "SERASOFT_RESULT_FILE=/project/temp/result"
  check "locked: exit code 1" rc_is 1
  check "locked: marker skipped_locked" marker_is skipped_locked
  check "locked: SKIPPED message" log_has "SKIPPED: process 'default' is locked"
  reset
}

s_short_name() {
  echo "process whose id differs from short_name"
  local id=6f1c2a8e-0d4b-4c39-9a57-3b2f0e5d7c11
  reset
  run main.hwf "p_base_process_name=uuidtest"
  check "exit code 0" rc_is 0
  check "process started" log_has "VARTEST"
  check "log row references the internal id" sql_is \
    "SELECT proc_status FROM logs.integrations_logs WHERE integrations_processes_id='$id' ORDER BY date_started DESC LIMIT 1" T
  check "lock released" sql_is "SELECT is_running FROM config.integrations_processes WHERE short_name='uuidtest'" N
  run src/template/commons/tools/check_state.hwf "p_base_process_name=uuidtest"
  check "check_state: can run" rc_is 0
  "$LAB" sql "UPDATE config.integrations_processes SET is_running='Y' WHERE short_name='uuidtest'" >/dev/null
  run src/template/commons/tools/check_state.hwf "p_base_process_name=uuidtest"
  check "check_state: locked, exit code 1" rc_is 1
  check "check_state: locked message" log_has "SKIPPED: process 'uuidtest' is locked"
  run src/template/commons/tools/locks/release_lock.hwf "p_base_process_name=uuidtest"
  check "release_lock: exit code 0" rc_is 0
  check "release_lock: flag N" sql_is "SELECT is_running FROM config.integrations_processes WHERE short_name='uuidtest'" N
  reset
}

s_params() {
  echo "p_process_params"
  reset
  run main.hwf "p_base_process_name=vartest"
  check "empty: exit code 0" rc_is 0
  check "empty: no variable set" log_has 'VARTEST p_tipo_periodo=[${p_tipo_periodo}]'
  reset
  run main.hwf "p_base_process_name=vartest,p_process_params= p_tipo_periodo = S ;p_other=a=b;"
  check "set: exit code 0" rc_is 0
  check "set: trimmed, split on the first =" log_has "VARTEST p_tipo_periodo=[S] p_other=[a=b]"
  check "set: keys logged" log_has "p_process_params: set p_tipo_periodo, p_other"
  check "set: values not logged" log_lacks "p_process_params: set p_tipo_periodo=S"
  reset
  printf 'p_tipo_periodo=M\np_other=fromprops\n' > "$COPY/config/vartest.properties"
  run main.hwf "p_base_process_name=vartest"
  check "properties only" log_has "VARTEST p_tipo_periodo=[M] p_other=[fromprops]"
  run main.hwf "p_base_process_name=vartest,p_process_params=p_tipo_periodo=S"
  check "parameter wins over properties" log_has "VARTEST p_tipo_periodo=[S] p_other=[fromprops]"
  reset
}

s_params_invalid() {
  echo "p_process_params: invalid entries"
  local e
  for e in "p_tipo_periodo|missing '='" "1abc=x|invalid key '1abc'" "p_a=1;p_a=2|key 'p_a' given more than once"; do
    reset
    run main.hwf "p_base_process_name=vartest,p_process_params=${e%%|*}"
    check "'${e%%|*}': exit code 1" rc_is 1
    check "'${e%%|*}': message" log_has "ERROR: invalid p_process_params entry"
    check "'${e%%|*}': reason" log_has "${e#*|}"
    check "'${e%%|*}': process not started" log_lacks "VARTEST p_tipo_periodo"
  done
  reset
}

s_params_precedence() {
  echo "p_process_params: precedence and values with commas"
  reset
  run main.hwf "p_base_process_name=vartest,p_tipo_periodo=S"
  check "undeclared -p key becomes a variable" log_has "VARTEST p_tipo_periodo=[S]"
  printf 'p_tipo_periodo=M\n' > "$COPY/config/vartest.properties"
  run main.hwf "p_base_process_name=vartest,p_tipo_periodo=S"
  check "properties overwrite a direct -p variable" log_has "VARTEST p_tipo_periodo=[M]"
  run main.hwf "p_base_process_name=vartest,p_process_params=p_tipo_periodo=S"
  check "p_process_params wins over properties" log_has "VARTEST p_tipo_periodo=[S]"
  reset
  export LAB_PARAMS_SEPARATOR='#'
  run main.hwf "p_base_process_name=vartest#p_process_params=p_tipo_periodo=S;p_other=972,15004,763,10282"
  unset LAB_PARAMS_SEPARATOR
  check "comma list with -ps '#': exit code 0" rc_is 0
  check "comma list with -ps '#': value kept" log_has "VARTEST p_tipo_periodo=[S] p_other=[972,15004,763,10282]"
  reset
}

CHECK=src/template/commons/tools/check_connections.hwf
FIX="$HERE/fixtures/check"
check_setup() { # copies the check fixtures into the work copy; removes a project check
  cp "$FIX"/rdbms/*.json "$COPY/metadata/rdbms/"
  cp "$FIX"/env-*.json "$COPY/"
  rm -f "$COPY/src/project/tools/check_credentials.hwf"
}
run_env() { # run_env <env file in the copy or ""> <file> [params]
  if [[ -n "$1" ]]; then export LAB_EXTRA_ENV="/project/$1"; else unset LAB_EXTRA_ENV; fi
  run "${@:2}"
  unset LAB_EXTRA_ENV
}
db_state() { # rows of the log tables and flags of the processes: must not change with a check
  "$LAB" sql "SELECT (SELECT count(*) FROM logs.integrations_logs) || '/' ||
    (SELECT count(*) FROM logs.integrations_log_events) || '/' ||
    (SELECT string_agg(id || ':' || is_active || is_running, ',' ORDER BY id) FROM config.integrations_processes)"
}
line_of() { grep -nF -- "$1" "$LOG" | head -1 | cut -d: -f1; }
before() { # before <text a> <text b>: the first line with a comes before the first line with b
  local a b
  a="$(line_of "$1")" b="$(line_of "$2")"
  [[ -n "$a" && -n "$b" && "$a" -lt "$b" ]]
}
only_in() { # only_in <text> <regexp>: every line with text (any case) matches the regexp
  ! grep -iF -- "$1" "$LOG" | grep -vqE -- "$2"
}
count_is() { [[ "$(grep -cF -- "$1" "$LOG")" == "$2" ]]; }

s_check_ok() {
  echo "credentials check: integrations_db and a project connection"
  check_setup
  local state
  state="$(db_state)"
  run_env env-ok.json "$CHECK" "p_base_process_name=credentials-check"
  check "exit code 0" rc_is 0
  check "integrations_db checked" log_has "[serasoft-check] item=connection:integrations_db_postgres result=OK"
  check "project connection checked" log_has "[serasoft-check] item=connection:check_ok result=OK"
  check "project check skipped" log_has "[serasoft-check] item=project-check result=SKIPPED"
  check "overall OK" log_has "[serasoft-check] result=OK"
  check "nothing written to integrations_db" [ "$(db_state)" == "$state" ]
}

s_check_failed_continues() {
  echo "credentials check: a wrong password, later items still checked"
  check_setup
  run_env env-two.json "$CHECK" "p_base_process_name=credentials-check"
  check "exit code 1" rc_is 1
  check "check_ok OK" log_has "[serasoft-check] item=connection:check_ok result=OK"
  check "check_bad FAILED" log_has "[serasoft-check] item=connection:check_bad result=FAILED (reason in the error above)"
  check "project check still run" log_has "[serasoft-check] item=project-check result=SKIPPED"
  check "overall FAILED" log_has "[serasoft-check] result=FAILED"
  check "password not in the log" log_lacks "wrong-password"
  # The lab integrations_db password is the word "password": it may only appear in the driver
  # message and in the start-up line of Hop 2.19 ("Two-way password encoder initialized")
  check "integrations password not in the log" only_in "password" \
    "password authentication failed|Two-way password encoder initialized"
}

s_check_order() {
  echo "credentials check: a failure first does not stop the next item"
  check_setup
  printf '{ "variables" : [ { "name" : "serasoft.check.connections", "value" : "check_bad,check_ok", "description" : "" } ] }\n' \
    > "$COPY/env-reversed.json"
  run_env env-reversed.json "$CHECK" "p_base_process_name=credentials-check"
  check "exit code 1" rc_is 1
  check "check_ok checked after check_bad" log_has "[serasoft-check] item=connection:check_ok result=OK"
  check "check_bad reported before check_ok" before \
    "[serasoft-check] item=connection:check_bad result=FAILED" "[serasoft-check] item=connection:check_ok result=OK"
}

s_check_list() {
  echo "credentials check: list trimmed, empty items and duplicates dropped"
  check_setup
  run_env env-list.json "$CHECK" "p_base_process_name=credentials-check"
  check "exit code 0" rc_is 0
  check "integrations_db checked once" count_is "[serasoft-check] item=connection:integrations_db_postgres result=OK" 1
  check "check_ok checked once" count_is "[serasoft-check] item=connection:check_ok result=OK" 1
  check "no empty name" log_lacks "item=connection: result"
  check "integrations_db first" before \
    "item=connection:integrations_db_postgres result=" "item=connection:check_ok result="
}

s_check_integrations_fails() {
  echo "credentials check: wrong integrations_db password, every item still reported"
  check_setup
  run_env env-integrations-bad.json "$CHECK" "p_base_process_name=credentials-check"
  check "exit code 1" rc_is 1
  check "integrations_db FAILED" log_has "[serasoft-check] item=connection:integrations_db_postgres result=FAILED"
  check "check_ok (same password variable) FAILED" log_has "[serasoft-check] item=connection:check_ok result=FAILED"
  check "project check still reported" log_has "[serasoft-check] item=project-check result=SKIPPED"
  check "overall FAILED" log_has "[serasoft-check] result=FAILED"
  check "password not in the log" log_lacks "wrong-integrations-password"
}

s_check_empty() {
  echo "credentials check: no project connections"
  check_setup
  run_env "" "$CHECK" "p_base_process_name=credentials-check"
  check "exit code 0" rc_is 0
  check "only integrations_db" log_has "[serasoft-check] item=connection:integrations_db_postgres result=OK"
  check "no other connection" log_lacks "item=connection:check_"
}

s_check_undefined() {
  echo "credentials check: a connection name not in metadata/rdbms"
  check_setup
  run_env env-undefined.json "$CHECK" "p_base_process_name=credentials-check"
  check "exit code 1" rc_is 1
  check "undefined name FAILED" log_has "[serasoft-check] item=connection:no_such_connection result=FAILED"
}

s_check_project_check() {
  echo "credentials check: project check present"
  check_setup
  mkdir -p "$COPY/src/project/tools"
  cp "$FIX/check_credentials_ok.hwf" "$COPY/src/project/tools/check_credentials.hwf"
  run_env "" "$CHECK" "p_base_process_name=credentials-check"
  check "ok: exit code 0" rc_is 0
  check "ok: project check ran" log_has "PROJECT CHECK RAN"
  check "ok: result OK" log_has "[serasoft-check] item=project-check result=OK"
  check "ok: overall OK" log_has "[serasoft-check] result=OK"
  cp "$FIX/check_credentials_fail.hwf" "$COPY/src/project/tools/check_credentials.hwf"
  run_env "" "$CHECK" "p_base_process_name=credentials-check"
  check "fail: exit code 1" rc_is 1
  check "fail: result FAILED" log_has "[serasoft-check] item=project-check result=FAILED"
  check "fail: overall FAILED" log_has "[serasoft-check] result=FAILED"
  cp "$FIX/check_credentials_overwrite.hwf" "$COPY/src/project/tools/check_credentials.hwf"
  run_env "" "$CHECK" "p_base_process_name=credentials-check"
  check "flag overwritten: exit code 1" rc_is 1
  check "flag overwritten: overall FAILED" log_has "[serasoft-check] result=FAILED"
  check "flag overwritten: not OK" log_lacks "[serasoft-check] result=OK"
  rm -f "$COPY/src/project/tools/check_credentials.hwf"
}

SCENARIOS=(s_default s_regression s_short_name s_params s_params_invalid s_params_precedence
           s_check_ok s_check_failed_continues s_check_order s_check_list s_check_integrations_fails
           s_check_empty s_check_undefined s_check_project_check)

"$LAB" copy >/dev/null
for s in "${SCENARIOS[@]}"; do "$s"; done
if [[ $failed -eq 0 ]]; then echo "OK scenarios hop=$VER"; else echo "FAILED scenarios hop=$VER"; exit 1; fi
