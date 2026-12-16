"""dbt_care_daily: build the care models (tag:care, clean then mart) with dbt, once a day.

One task runs one `dbt build` in one pod: the dbt image (transform/Dockerfile) in the Composer
environment's own cluster (KubernetesPodOperator), so dbt's Python libraries never mix with Airflow's.
dbt orders the models itself (ref()), runs each model's tests right after it, and skips what depends on
a failure. The pod runs as the environment's service account (cdp-composer), which dbt uses for
BigQuery (profiles.yml: oauth).

__DBT_IMAGE__ and __PROJECT__ are filled in by cicd/upload_dag.sh when the deploy uploads this file.

Runs as soon as it is uploaded: start_date is in the past and catchup=False, so the scheduler at once
creates one run for the latest finished interval (not one per missed day), then one per day after.
is_paused_upon_creation=False, because a new DAG is otherwise paused and never runs.

Params (a scheduled run uses the defaults; a manual run can set any of them):
  select         what to build, any dbt selection. Default tag:care (everything). Examples:
                   clean_interactions                 one model
                   clean_interactions+                a model and everything downstream
                   +mart_care_sequence_check          a model and everything it depends on
                   clean_dead_letter mart_care_sequence_check    several, space-separated
  history_load   false (default): clean_interactions loads the run's ds, the UTC day that just ended
                 (the 00:30 UTC run on Dec 15 has ds = Dec 14); ingest_start/ingest_end must be empty.
                 true: a history load (backfill) of ingest_start..ingest_end in one run.
  ingest_start   with history_load: the first raw day (UTC) to load, inclusive.
  ingest_end     with history_load: the last raw day, inclusive. start = end reloads one past day.
                 dbt checks all three together (macros/ingest_range.sql) before building anything.
  lookback_days  how many recent business dates mart_care_sequence_check recomputes, default 3.
                 With a range it also recomputes from ingest_start on.
  max_gb_billed  BigQuery cost cap per query in GB, default 1. Raise it for a long history load.
Examples:
  rebuild one table for one past day:
    gcloud composer environments run cdp-composer --location=<region> dags trigger -- dbt_care_daily -c '{"select": "clean_interactions", "history_load": true, "ingest_start": "2026-12-14", "ingest_end": "2026-12-14"}'
  history load of Dec 1-10, then the marts:
    gcloud composer environments run cdp-composer --location=<region> dags trigger -- dbt_care_daily -c '{"select": "clean_interactions+", "history_load": true, "ingest_start": "2026-12-01", "ingest_end": "2026-12-10", "max_gb_billed": 5}'
"""

import pendulum
from airflow import DAG
from airflow.models.param import Param
from airflow.providers.cncf.kubernetes.operators.pod import KubernetesPodOperator
from kubernetes.client import models as k8s

DBT_IMAGE = "__DBT_IMAGE__"
PROJECT = "__PROJECT__"

with DAG(
    dag_id="dbt_care_daily",
    # 00:30 UTC (06:00 IST): just after the UTC day closes, so ds (the interval's start) is the day that
    # just ended, and raw partitions are UTC days.
    schedule="30 0 * * *",
    start_date=pendulum.datetime(2026, 12, 1, tz="UTC"),  # fixed and in the past, never now()
    catchup=False,
    is_paused_upon_creation=False,
    max_active_runs=1,  # dbt's incremental merge must not run twice at once
    default_args={"retries": 2, "retry_delay": pendulum.duration(minutes=5)},
    tags=["cdp", "dbt", "care"],
    params={
        "select": Param("tag:care", type="string", minLength=1),
        # Airflow checks each param alone; dbt checks them together (history_load needs both dates,
        # a normal run takes none, start <= end).
        "history_load": Param(False, type="boolean"),
        "ingest_start": Param(None, type=["null", "string"], format="date"),
        "ingest_end": Param(None, type=["null", "string"], format="date"),
        "lookback_days": Param(3, type="integer", minimum=1),
        "max_gb_billed": Param(1, type="integer", minimum=1, maximum=100),
    },
) as dag:
    KubernetesPodOperator(
        task_id="dbt_build",
        name="dbt-care-build",
        image=DBT_IMAGE,
        # The image's ENTRYPOINT is dbt. arguments is a templated field, so {{ params... }} and {{ ds }}
        # are filled in at run time. dbt splits a space-separated --select into several selectors.
        arguments=[
            "build",
            "--select", "{{ params.select }}",
            # A param left empty goes as '' and dbt reads it as not given (macros/ingest_range.sql).
            "--vars",
            "{lookback_days: {{ params.lookback_days }}, run_date: '{{ ds }}', history_load: {{ params.history_load }}, "
            "ingest_start: '{{ params.ingest_start or '' }}', ingest_end: '{{ params.ingest_end or '' }}'}",
        ],
        # env_vars is templated too. profiles.yml reads DBT_MAX_BYTES_BILLED as maximum_bytes_billed.
        env_vars={"CDP_PROJECT": PROJECT, "DBT_MAX_BYTES_BILLED": "{{ params.max_gb_billed * 1000000000 }}"},
        # Composer 3: user pods run in this namespace, reached through the environment's kube config.
        namespace="composer-user-workloads",
        kubernetes_conn_id="kubernetes_default",
        config_file="/home/airflow/composer_kube_config",
        container_resources=k8s.V1ResourceRequirements(requests={"cpu": "1", "memory": "2Gi"}),
        get_logs=True,  # dbt's output, one line per model, appears in the Airflow task log
        on_finish_action="delete_pod",
        startup_timeout_seconds=600,
    )
