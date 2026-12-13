#!/usr/bin/env bash
# Delete the BigQuery history (core.interactions, ops.dead_letter, and every dbt table in clean and
# mart) so the next deploy starts empty.
# Needs: WIPE_BIGQUERY, CLOUDSDK_CORE_PROJECT. Skipped unless WIPE_BIGQUERY=true.
#
# Drops the tables instead of DELETE/TRUNCATE: the pipeline uses streaming inserts, and DML is refused
# on rows still in the streaming buffer (up to ~90 minutes after the last insert). The datasets and
# their IAM stay; the next deploy's deploy-data step (Terraform, data stack) recreates the tables
# from contracts/bigquery. A dropped table can still be restored within BigQuery's 7-day time travel
# window, e.g. bq cp "core.interactions@<epoch_ms>" core.interactions
# The clean and mart tables belong to dbt, so their names are not listed here: a BigQuery script
# reads them from each dataset's INFORMATION_SCHEMA and drops them. The next dbt build (with
# --full-refresh) recreates them from core and ops.
set -euo pipefail

if [ "${WIPE_BIGQUERY}" != "true" ]; then
  echo "== WIPE_BIGQUERY=${WIPE_BIGQUERY}: keeping BigQuery history"
  exit 0
fi

for TABLE in core.interactions ops.dead_letter; do
  REF="${CLOUDSDK_CORE_PROJECT}:${TABLE}"
  if bq show "${REF}" >/dev/null 2>&1; then
    echo "== drop ${TABLE}"
    bq rm -f -t "${REF}"
  else
    echo "== ${TABLE} not found, nothing to drop"
  fi
done

for DATASET in clean mart; do
  if bq show "${CLOUDSDK_CORE_PROJECT}:${DATASET}" >/dev/null 2>&1; then
    echo "== drop every table and view in ${DATASET}"
    # FOR ... IN (query) DO ... END FOR loops over the rows; EXECUTE IMMEDIATE runs the DROP built for
    # each one. Backticks are escaped because the SQL sits inside a bash double-quoted string.
    bq query --project_id="${CLOUDSDK_CORE_PROJECT}" --nouse_legacy_sql --quiet "
      FOR t IN (SELECT table_name, table_type FROM \`${DATASET}.INFORMATION_SCHEMA.TABLES\`) DO
        EXECUTE IMMEDIATE FORMAT('DROP %s \`${DATASET}.%s\`', IF(t.table_type = 'VIEW', 'VIEW', 'TABLE'), t.table_name);
      END FOR;"
  else
    echo "== ${DATASET} not found, nothing to drop"
  fi
done
