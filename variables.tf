variable "fencer_endpoint_url" {
  type        = string
  description = "The Fencer Firehose HTTP endpoint URL. Copy it from the AWS Monitor page in the Fencer app. It ends in /firehose and is the same for every data source: the access token identifies the data source."

  validation {
    condition     = startswith(var.fencer_endpoint_url, "https://")
    error_message = "fencer_endpoint_url must start with https://."
  }
}

variable "fencer_access_key" {
  type        = string
  description = "The Fencer access token. Generate it on the AWS Monitor page in the Fencer app. Pass it from a secrets manager or TF_VAR_fencer_access_key. Do not commit it."
  sensitive   = true

  validation {
    condition     = length(var.fencer_access_key) > 0
    error_message = "fencer_access_key must not be empty."
  }
}

variable "cloudwatch_log_groups" {
  type        = map(string)
  description = "CloudWatch Logs log groups to stream to Fencer, as a map of a key of your choice to the log group name. The key is the Terraform instance key, so a log group created in the same apply works. The module creates one subscription filter per log group. Leave empty when the AWS service writes to the Firehose stream directly."
  default     = {}

  validation {
    condition     = alltrue([for name in values(var.cloudwatch_log_groups) : length(name) > 0]) && length(values(var.cloudwatch_log_groups)) == length(distinct(values(var.cloudwatch_log_groups)))
    error_message = "cloudwatch_log_groups values must be non-empty and unique log group names."
  }
}

variable "name_prefix" {
  type        = string
  description = "Prefix for all resource names. Required: each module instance in an AWS account needs a different prefix (for example fencer-cloudtrail, fencer-flowlogs), or the IAM role, the stream and the log group collide."

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]*$", var.name_prefix)) && length(var.name_prefix) <= 29
    error_message = "name_prefix must start with a lowercase letter or digit, match ^[a-z0-9][a-z0-9-]*$, and contain at most 29 characters."
  }
}

variable "subscription_filter_pattern" {
  type        = string
  description = "Filter pattern for the subscription filters. Empty sends all events."
  default     = ""
}

variable "backup_expiration_days" {
  type        = number
  description = "Days before failed-delivery objects expire from the backup bucket."
  default     = 30

  validation {
    condition     = var.backup_expiration_days >= 1
    error_message = "backup_expiration_days must be at least 1."
  }
}

variable "error_log_retention_days" {
  type        = number
  description = "Retention in days for the Firehose error log group."
  default     = 7

  validation {
    condition     = var.error_log_retention_days >= 1
    error_message = "error_log_retention_days must be at least 1."
  }
}

variable "server_side_encryption" {
  type        = bool
  description = "Encrypt the Firehose stream at rest with an AWS owned key."
  default     = false
  nullable    = false
}

variable "tags" {
  type        = map(string)
  description = "Tags to apply to all taggable resources."
  default     = {}
}

variable "vpc_flow_logs" {
  type        = map(string)
  description = "VPCs to publish flow logs from, as a map of a key of your choice to the VPC ID. The key is the Terraform instance key, so a VPC created in the same apply works. The module creates one flow log per VPC and delivers it straight to the Firehose stream. The VPCs must be in the same account and region as the stream. Leave empty to create no flow logs."
  default     = {}

  validation {
    condition     = alltrue([for id in values(var.vpc_flow_logs) : length(id) > 0]) && length(values(var.vpc_flow_logs)) == length(distinct(values(var.vpc_flow_logs)))
    error_message = "vpc_flow_logs values must be non-empty and unique VPC IDs."
  }
}

variable "vpc_flow_log_format" {
  type        = string
  description = "Log format of the flow logs. The default is the AWS version 10 field set (42 fields). Fencer accepts the full field set of any flow log version (2 to 11) in AWS table order. Any other field set needs a custom Fencer transformation."
  default     = "$${version} $${account-id} $${interface-id} $${srcaddr} $${dstaddr} $${srcport} $${dstport} $${protocol} $${packets} $${bytes} $${start} $${end} $${action} $${log-status} $${vpc-id} $${subnet-id} $${instance-id} $${tcp-flags} $${type} $${pkt-srcaddr} $${pkt-dstaddr} $${region} $${az-id} $${sublocation-type} $${sublocation-id} $${pkt-src-aws-service} $${pkt-dst-aws-service} $${flow-direction} $${traffic-path} $${ecs-cluster-arn} $${ecs-cluster-name} $${ecs-container-instance-arn} $${ecs-container-instance-id} $${ecs-container-id} $${ecs-second-container-id} $${ecs-service-name} $${ecs-task-definition-arn} $${ecs-task-arn} $${ecs-task-id} $${reject-reason} $${resource-id} $${encryption-status}"

  validation {
    condition     = length(var.vpc_flow_log_format) > 0
    error_message = "vpc_flow_log_format must not be empty."
  }
}

variable "vpc_flow_log_traffic_type" {
  type        = string
  description = "Traffic to log: ACCEPT, REJECT, or ALL."
  default     = "ALL"

  validation {
    condition     = contains(["ACCEPT", "REJECT", "ALL"], var.vpc_flow_log_traffic_type)
    error_message = "vpc_flow_log_traffic_type must be ACCEPT, REJECT, or ALL."
  }
}

variable "vpc_flow_log_max_aggregation_interval" {
  type        = number
  description = "Maximum interval in seconds that AWS aggregates flow log records before it publishes them: 60 or 600."
  default     = 60

  validation {
    condition     = contains([60, 600], var.vpc_flow_log_max_aggregation_interval)
    error_message = "vpc_flow_log_max_aggregation_interval must be 60 or 600."
  }
}

variable "vpc_flow_log_tag_field_specifications" {
  type = list(object({
    resource_type = string
    tag_keys      = list(string)
  }))
  description = "Tag keys to publish in the version 11 tag fields (instance-tag, interface-tag, asg-tag and their -2 variants), by resource type: instance, network-interface or auto-scaling-group. Required when vpc_flow_log_format has a tag field. The principal needs ec2:DescribeTags for instance and network-interface tags and autoscaling:DescribeTags for Auto Scaling group tags."
  default     = []

  validation {
    condition = alltrue([
      for spec in var.vpc_flow_log_tag_field_specifications :
      contains(["instance", "network-interface", "auto-scaling-group"], spec.resource_type)
    ])
    error_message = "resource_type must be instance, network-interface or auto-scaling-group."
  }
}

variable "alb_log_type" {
  type        = string
  description = "ALB log type to deliver from the load balancers in alb_load_balancers: ALB_ACCESS_LOGS or ALB_CONNECTION_LOGS. One module instance, one Fencer data source and one stream deliver one log type. Required when alb_load_balancers is not empty. A change replaces every delivery source and delivery of the instance."
  default     = null

  validation {
    condition     = var.alb_log_type == null || contains(["ALB_ACCESS_LOGS", "ALB_CONNECTION_LOGS"], coalesce(var.alb_log_type, "ALB_ACCESS_LOGS"))
    error_message = "alb_log_type must be ALB_ACCESS_LOGS or ALB_CONNECTION_LOGS."
  }
}

variable "alb_load_balancers" {
  type        = map(string)
  description = "Application Load Balancers whose logs of type alb_log_type the module delivers to the Firehose stream as JSON, as a map of a key of your choice to the load balancer ARN. The key names the delivery source (<name_prefix>-<key>) and is the Terraform instance key, so a load balancer created in the same apply works. The module creates one CloudWatch log delivery per load balancer. The load balancers must be in the same account and region as the stream. Leave empty to create no log delivery."
  default     = {}

  validation {
    condition     = alltrue([for key in keys(var.alb_load_balancers) : can(regex("^[a-z0-9][a-z0-9-]*$", key))])
    error_message = "alb_load_balancers keys must start with a lowercase letter or digit and match ^[a-z0-9][a-z0-9-]*$; the key names the delivery source."
  }

  validation {
    condition     = alltrue([for arn in values(var.alb_load_balancers) : can(regex("^arn:aws[a-z-]*:elasticloadbalancing:[a-z0-9-]+:[0-9]{12}:loadbalancer/app/[^/]+/[0-9a-f]+$", arn))]) && length(values(var.alb_load_balancers)) == length(distinct(values(var.alb_load_balancers)))
    error_message = "alb_load_balancers values must be unique Application Load Balancer ARNs (arn:aws:elasticloadbalancing:<region>:<account>:loadbalancer/app/<name>/<id>)."
  }
}

variable "nlb_load_balancers" {
  type        = map(string)
  description = "Network Load Balancers whose access logs (log type NLB_ACCESS_LOGS) the module delivers to the Firehose stream as JSON, as a map of a key of your choice to the load balancer ARN. The key names the delivery source (<name_prefix>-<key>) and is the Terraform instance key, so a load balancer created in the same apply works. The module creates one CloudWatch log delivery per load balancer. The load balancers must be in the same account and region as the stream. A Network Load Balancer writes access log entries only for TLS listeners. Leave empty to create no log delivery."
  default     = {}

  validation {
    condition     = alltrue([for key in keys(var.nlb_load_balancers) : can(regex("^[a-z0-9][a-z0-9-]*$", key))])
    error_message = "nlb_load_balancers keys must start with a lowercase letter or digit and match ^[a-z0-9][a-z0-9-]*$; the key names the delivery source."
  }

  validation {
    condition     = alltrue([for arn in values(var.nlb_load_balancers) : can(regex("^arn:aws[a-z-]*:elasticloadbalancing:[a-z0-9-]+:[0-9]{12}:loadbalancer/net/[^/]+/[0-9a-f]+$", arn))]) && length(values(var.nlb_load_balancers)) == length(distinct(values(var.nlb_load_balancers)))
    error_message = "nlb_load_balancers values must be unique Network Load Balancer ARNs (arn:aws:elasticloadbalancing:<region>:<account>:loadbalancer/net/<name>/<id>)."
  }
}

variable "s3_buckets" {
  type        = map(string)
  description = "General purpose S3 buckets whose server access logs (log type S3_SERVER_ACCESS_LOGS) the module delivers to the Firehose stream as JSON, as a map of a key of your choice to the bucket ARN. The key names the delivery source (<name_prefix>-<key>) and is the Terraform instance key, so a bucket created in the same apply works. The module creates one CloudWatch log delivery per bucket. The buckets must be in the same account and region as the stream. AWS takes 15 to 20 minutes to apply the delivery. Delivery then begins within a few hours and includes new requests only. Leave empty to create no log delivery."
  default     = {}

  validation {
    condition     = alltrue([for key in keys(var.s3_buckets) : can(regex("^[a-z0-9][a-z0-9-]*$", key))])
    error_message = "s3_buckets keys must start with a lowercase letter or digit and match ^[a-z0-9][a-z0-9-]*$; the key names the delivery source."
  }

  validation {
    condition     = alltrue([for arn in values(var.s3_buckets) : can(regex("^arn:aws[a-z-]*:s3:::[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$", arn))]) && length(values(var.s3_buckets)) == length(distinct(values(var.s3_buckets)))
    error_message = "s3_buckets values must be unique S3 bucket ARNs (arn:aws:s3:::<bucket-name>), not bucket names and not object ARNs."
  }
}

variable "route53_resolver_vpcs" {
  type        = map(string)
  description = "VPCs whose Route 53 Resolver queries the module logs to the Firehose stream, as a map of a key of your choice to the VPC ID. The key is the Terraform instance key. The module creates one query logging configuration per instance and one association per VPC. The VPCs must be in the same account and Region as the stream. A VPC can have one query logging configuration per destination type. Leave empty to create no VPC association."
  default     = {}

  validation {
    condition     = alltrue([for id in values(var.route53_resolver_vpcs) : length(id) > 0]) && length(values(var.route53_resolver_vpcs)) == length(distinct(values(var.route53_resolver_vpcs)))
    error_message = "route53_resolver_vpcs values must be non-empty and unique VPC IDs."
  }
}

variable "route53_resolver_profiles" {
  type        = map(string)
  description = "Route 53 Profiles to attach the query logging configuration to, as a map of a key of your choice to the Profile ID. The key names the association (<name_prefix>-<key>). Every VPC associated with the Profile is logged; its records carry the Profile ID instead of the VPC ID. A Profile holds at most two query logging configurations. Leave empty to create no Profile association."
  default     = {}

  validation {
    condition     = alltrue([for id in values(var.route53_resolver_profiles) : length(id) > 0]) && length(values(var.route53_resolver_profiles)) == length(distinct(values(var.route53_resolver_profiles)))
    error_message = "route53_resolver_profiles values must be non-empty and unique Profile IDs."
  }

  validation {
    condition     = alltrue([for key in keys(var.route53_resolver_profiles) : can(regex("^[a-z0-9][a-z0-9-]*$", key))])
    error_message = "route53_resolver_profiles keys must start with a lowercase letter or digit and match ^[a-z0-9][a-z0-9-]*$; the key names the association."
  }
}
