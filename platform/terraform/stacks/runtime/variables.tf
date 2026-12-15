variable "project_id" {
  type = string
}

variable "region" {
  type = string
}

variable "labels" {
  type    = map(string)
  default = {}
}

variable "spanner_processing_units" {
  description = "100 = smallest (1/10 node)"
  type        = number
  default     = 100
}

variable "api_min_instances" {
  description = "0 = scale to zero (cheapest); 1 = no cold starts (use for latency tests)"
  type        = number
  default     = 0
}

variable "composer_image_version" {
  description = "Composer 3 + Airflow 2 image; list current ones with the Composer API imageVersions call"
  type        = string
  default     = "composer-3-airflow-2.11.1-build.29"
}

# Set per deploy by the pipeline (cicd/deploy.yaml).

variable "customer_api_image" {
  type = string
}

variable "sources_image" {
  type = string
}
