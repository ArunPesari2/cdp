#!/bin/bash
# Upload the dbt DAG to the Composer environment, with this deploy's dbt image and the project filled in.
#   cicd/upload_dag.sh <dbt image>
# Needs: CLOUDSDK_CORE_PROJECT (set by deploy.yaml) and .deploy/runtime/composer_dag_prefix (tf.sh output).
# Airflow scans the bucket's dags/ folder every few minutes; the first run starts once it is seen.
set -euo pipefail

DBT_IMAGE="$1"
DAG_PREFIX="$(cat .deploy/runtime/composer_dag_prefix)"   # gs://<composer bucket>/dags

sed -e "s|__DBT_IMAGE__|${DBT_IMAGE}|" -e "s|__PROJECT__|${CLOUDSDK_CORE_PROJECT}|" \
  transform/dags/care_dbt_daily.py > /tmp/care_dbt_daily.py
gcloud storage cp /tmp/care_dbt_daily.py "${DAG_PREFIX}/care_dbt_daily.py"
echo "Uploaded care_dbt_daily (image ${DBT_IMAGE}) to ${DAG_PREFIX}"
