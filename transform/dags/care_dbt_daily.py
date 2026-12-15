"""care_dbt_daily: build the BigQuery clean and mart layers with dbt, once a day.

Each task starts the dbt image (transform/Dockerfile) as a pod in the Composer environment's own
cluster (KubernetesPodOperator), so dbt's Python libraries never mix with Airflow's. The pod runs
as the environment's service account (cdp-composer), which dbt uses for BigQuery (profiles.yml: oauth).

__DBT_IMAGE__ and __PROJECT__ are filled in by cicd/upload_dag.sh when the deploy uploads this file.

Runs as soon as it is uploaded: start_date is in the past and catchup=False, so the scheduler at once
creates one run for the latest finished interval (not one per missed day), then one per day after.
is_paused_upon_creation=False, because a new DAG is otherwise paused and never runs.
"""

import pendulum
from airflow import DAG
from airflow.providers.cncf.kubernetes.operators.pod import KubernetesPodOperator
from kubernetes.client import models as k8s

DBT_IMAGE = "__DBT_IMAGE__"
PROJECT = "__PROJECT__"


def dbt_task(task_id: str, *args: str) -> KubernetesPodOperator:
    return KubernetesPodOperator(
        task_id=task_id,
        name=task_id.replace("_", "-"),
        image=DBT_IMAGE,
        arguments=list(args),  # the image's ENTRYPOINT is dbt
        env_vars={"CDP_PROJECT": PROJECT},
        # Composer 3: user pods run in this namespace, reached through the environment's kube config.
        namespace="composer-user-workloads",
        kubernetes_conn_id="kubernetes_default",
        config_file="/home/airflow/composer_kube_config",
        container_resources=k8s.V1ResourceRequirements(requests={"cpu": "1", "memory": "2Gi"}),
        get_logs=True,  # dbt's output appears in the Airflow task log
        on_finish_action="delete_pod",
        startup_timeout_seconds=600,
    )


with DAG(
    dag_id="care_dbt_daily",
    schedule="30 20 * * *",  # 20:30 UTC = 02:00 IST, after the day's contacts have landed
    start_date=pendulum.datetime(2026, 12, 1, tz="UTC"),  # fixed and in the past, never now()
    catchup=False,
    is_paused_upon_creation=False,
    max_active_runs=1,  # dbt's incremental merge must not run twice at once
    default_args={"retries": 1, "retry_delay": pendulum.duration(minutes=5)},
    tags=["cdp", "dbt"],
) as dag:
    # warn_after only (sources.yml): stale landing data is logged, it does not stop the build.
    freshness = dbt_task("source_freshness", "source", "freshness")
    # Models, then their tests, in dependency order; a failed test skips what depends on it.
    build = dbt_task("dbt_build", "build")

    freshness >> build
