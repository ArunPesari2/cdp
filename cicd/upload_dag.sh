#!/bin/bash
# Upload the dbt DAGs (every transform/dags/*.py) to the Composer environment, with this deploy's dbt image and the project filled in.
#   cicd/upload_dag.sh <dbt image>
# Needs: CLOUDSDK_CORE_PROJECT (set by deploy.yaml) and .deploy/runtime/composer_dag_prefix (tf.sh output).
# Airflow scans the bucket's dags/ folder every few minutes; the first runs start once they are seen.
set -euo pipefail

DBT_IMAGE="$1"
DAG_PREFIX="$(cat .deploy/runtime/composer_dag_prefix)"   # gs://<composer bucket>/dags
OUT=/tmp/dags
mkdir -p "$OUT"

for FILE in transform/dags/*.py; do
  sed -e "s|__DBT_IMAGE__|${DBT_IMAGE}|" -e "s|__PROJECT__|${CLOUDSDK_CORE_PROJECT}|" \
    "$FILE" > "$OUT/$(basename "$FILE")"
done
gcloud storage cp "$OUT"/*.py "${DAG_PREFIX}/"
echo "Uploaded $(ls "$OUT" | tr '\n' ' ')(image ${DBT_IMAGE}) to ${DAG_PREFIX}"
