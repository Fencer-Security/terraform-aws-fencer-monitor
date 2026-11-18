# Subscribe the logs of an existing RDS for MySQL instance to Fencer. The
# instance publishes each log type to its own CloudWatch Logs log group. The
# module only adds one subscription filter on each log group. It does not change
# the instance or the log groups.
#
# Run this in the same AWS account and region as the instance.
# For an Aurora MySQL cluster, pass /aws/rds/cluster/<cluster>/<type> to the
# module instead.
#
# The default log types are the recommended ones. To add the general log or the
# slow query log, add "general" or "slowquery" to local.log_types.

terraform {
  required_version = ">= 1.5"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.56.0"
    }
  }
}

provider "aws" {
  region = "us-east-1"
}

variable "fencer_endpoint_url" {
  description = "Firehose HTTP endpoint URL. Copy it from the AWS Monitor page in the Fencer app."
  type        = string
}

variable "fencer_access_key" {
  description = "Fencer access token. Generate it on the AWS Monitor page in the Fencer app."
  type        = string
  sensitive   = true
}

variable "db_instance_identifier" {
  description = "The identifier of the RDS for MySQL instance."
  type        = string
}

locals {
  # "general" needs general_log = 1 and "slowquery" needs slow_query_log = 1,
  # both with log_output = FILE, in the parameter group.
  log_types = ["audit", "error"] # , "general", "slowquery"
}

# Fails at plan time if the instance does not exist or does not export every log
# type in local.log_types to CloudWatch Logs. It also guarantees the example
# never creates or alters the instance.
data "aws_db_instance" "this" {
  db_instance_identifier = var.db_instance_identifier

  lifecycle {
    postcondition {
      condition     = length(setsubtract(local.log_types, self.enabled_cloudwatch_logs_exports)) == 0
      error_message = "The instance does not export these log types to CloudWatch Logs: ${join(", ", setsubtract(local.log_types, self.enabled_cloudwatch_logs_exports))}. Enable the export of each type on the instance (Modify → Log exports), or remove the type from local.log_types."
    }
  }
}

module "fencer_monitor" {
  source = "../../"

  fencer_endpoint_url = var.fencer_endpoint_url
  fencer_access_key   = var.fencer_access_key

  # Each module instance in an AWS account must have a different name_prefix.
  name_prefix = "fencer-rds-mysql"
  cloudwatch_log_groups = {
    for t in local.log_types : t => "/aws/rds/instance/${data.aws_db_instance.this.db_instance_identifier}/${t}"
  }
}

output "firehose_delivery_stream_arn" {
  description = "The Firehose stream that delivers events to Fencer."
  value       = module.fencer_monitor.firehose_delivery_stream_arn
}

output "firehose_delivery_stream_name" {
  description = "Stream name, for aws firehose describe-delivery-stream."
  value       = module.fencer_monitor.firehose_delivery_stream_name
}

output "backup_bucket" {
  description = "Bucket that stores failed deliveries. It must stay empty."
  value       = module.fencer_monitor.backup_bucket_name
}
