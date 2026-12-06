#!/usr/bin/env bash
# =====================================================================
# 06_security_tests.sh : shows permitted and denied actions per role.
# Passwords come from environment variables (never from this file):
#   export EF_HOST=...  EF_ANALYST_PW=...  EF_ENGINEER_PW=...
#   export EF_ADMIN_PW=...  EF_DASHBOARD_PW=...
# Run after 01-05:   bash 06_security_tests.sh
# =====================================================================
HOST="${EF_HOST:-127.0.0.1}"

run() {   # run <test id> <expect ALLOW|DENY> <user> <password> <sql>
  local id="$1" expect="$2" user="$3" pw="$4" sql="$5"
  local out
  out=$(MYSQL_PWD="$pw" mysql -h "$HOST" -u "$user" enviroflow -N -e "$sql" 2>&1)
  local rc=$?
  local got="ALLOW"; [ $rc -ne 0 ] && got="DENY"
  local verdict="FAIL"; [ "$got" = "$expect" ] && verdict="PASS"
  printf '%-6s %-12s %-6s %-6s %-5s %s\n' "$id" "$user" "$expect" "$got" "$verdict" "${out:0:90}"
}

printf '%-6s %-12s %-6s %-6s %-5s %s\n' "Test" "User" "Expect" "Got" "Pass" "Output"

# Dashboard: views only
run S-01 ALLOW ef_dashboard "$EF_DASHBOARD_PW" "SELECT COUNT(*) FROM v_statement_readiness;"
run S-02 DENY  ef_dashboard "$EF_DASHBOARD_PW" "SELECT * FROM employee LIMIT 1;"
run S-03 DENY  ef_dashboard "$EF_DASHBOARD_PW" "DELETE FROM statement_line WHERE line_id = 1;"

# Analyst: procedures, no direct writes to statements or results
run S-04 ALLOW ef_analyst "$EF_ANALYST_PW" "SELECT COUNT(*) FROM lab_result;"
run S-05 DENY  ef_analyst "$EF_ANALYST_PW" "UPDATE statement SET total_amount = 0 WHERE statement_id = 1;"
run S-06 DENY  ef_analyst "$EF_ANALYST_PW" "INSERT INTO lab_result (lab_id) VALUES (1);"
run S-07 DENY  ef_analyst "$EF_ANALYST_PW" "INSERT INTO surcharge_rate (agency_id) VALUES (1);"
run S-08 ALLOW ef_analyst "$EF_ANALYST_PW" "CALL sp_change_statement_status(1, 'SUPERSEDED', 1);"   # no-op: already superseded

# Engineer: can approve through the procedure, cannot load lab data
run S-09 DENY  ef_engineer "$EF_ENGINEER_PW" "CALL sp_add_lab_result(1,'X',1,'2026-01-10',4,1,'BOD','2026-01-05 08:00','2026-01-05 12:00',100,@q);"
run S-10 DENY  ef_engineer "$EF_ENGINEER_PW" "UPDATE statement SET status = 'APPROVED' WHERE statement_id = 1;"

# Admin: reference data yes, statements and deletes no
run S-11 ALLOW ef_admin "$EF_ADMIN_PW" "UPDATE lab SET lab_name = lab_name WHERE lab_id = 1;"
run S-12 DENY  ef_admin "$EF_ADMIN_PW" "DELETE FROM client WHERE client_id = 1;"
run S-13 DENY  ef_admin "$EF_ADMIN_PW" "UPDATE surcharge_rate SET rate_per_lb = 0.01 WHERE rate_id = 1;"
run S-14 DENY  ef_admin "$EF_ADMIN_PW" "CALL sp_generate_statement(1, 2025, 1, NULL, @s);"

# Logins are linked to one employee: they cannot act as someone else
run S-15 DENY  ef_analyst  "$EF_ANALYST_PW"  "CALL sp_change_statement_status(24, 'APPROVED', 4);"   # analyst posing as engineer 4
run S-16 DENY  ef_engineer "$EF_ENGINEER_PW" "CALL sp_change_statement_status(24, 'APPROVED', 5);"   # engineer 4 posing as engineer 5
run S-17 ALLOW ef_engineer "$EF_ENGINEER_PW" "CALL sp_change_statement_status(24, 'APPROVED', 4);"   # engineer 4 as himself
