{#
  dbt's default names a model's dataset "<target dataset>_<custom schema>" (e.g. clean_mart).
  Here the custom schema is the dataset name as is, so models land in the datasets Terraform created.
#}
{% macro generate_schema_name(custom_schema_name, node) -%}
    {%- if custom_schema_name is none -%}
        {{ target.schema }}
    {%- else -%}
        {{ custom_schema_name | trim }}
    {%- endif -%}
{%- endmacro %}
