# dbt image: run by Composer (KubernetesPodOperator) as `dbt <command>`. Build context: repository root.
FROM python:3.11-slim
WORKDIR /dbt
# profiles.yml sits in the project folder; no usage stats or .user.yml from a container.
ENV DBT_PROFILES_DIR=/dbt \
    DBT_SEND_ANONYMOUS_USAGE_STATS=false \
    PYTHONUNBUFFERED=1
COPY transform/requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir -r /tmp/requirements.txt
COPY transform/cdp_dbt /dbt
# Offline check at build time: a broken model or YAML fails the image build, not the 2 a.m. run.
# parse needs no BigQuery connection; CDP_PROJECT only fills profiles.yml.
RUN CDP_PROJECT=parse-only dbt parse && rm -rf target logs
ENTRYPOINT ["dbt"]
