data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

resource "aws_cloudwatch_log_group" "firehose" {
  name              = "/aws/kinesisfirehose/${var.name_prefix}"
  retention_in_days = var.error_log_retention_days
  tags              = var.tags
}

resource "aws_s3_bucket" "backup" {
  bucket_prefix = "${var.name_prefix}-backup-"
  tags          = var.tags
}

resource "aws_s3_bucket_public_access_block" "backup" {
  bucket                  = aws_s3_bucket.backup.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "backup" {
  bucket = aws_s3_bucket.backup.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_policy" "backup" {
  bucket = aws_s3_bucket.backup.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DenyInsecureConnections"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource  = [aws_s3_bucket.backup.arn, "${aws_s3_bucket.backup.arn}/*"]
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })
}

resource "aws_s3_bucket_lifecycle_configuration" "backup" {
  bucket = aws_s3_bucket.backup.id
  rule {
    id     = "expire-failed-deliveries"
    status = "Enabled"
    filter {}
    expiration {
      days = var.backup_expiration_days
    }
    noncurrent_version_expiration {
      noncurrent_days = var.backup_expiration_days
    }
  }
}

resource "aws_iam_role" "firehose" {
  name = "${var.name_prefix}-firehose"
  tags = var.tags
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "firehose.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = { StringEquals = { "aws:SourceAccount" = data.aws_caller_identity.current.account_id } }
    }]
  })
}

resource "aws_iam_role_policy" "firehose" {
  name = "${var.name_prefix}-firehose"
  role = aws_iam_role.firehose.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["s3:PutObject", "s3:GetObject", "s3:ListBucket"]
        Resource = [aws_s3_bucket.backup.arn, "${aws_s3_bucket.backup.arn}/*"]
      },
      {
        Effect   = "Allow"
        Action   = ["logs:PutLogEvents"]
        Resource = ["${aws_cloudwatch_log_group.firehose.arn}:*"]
      }
    ]
  })
}

locals {
  alb_logs_enabled = length(var.alb_load_balancers) > 0 && var.alb_log_type != null
  nlb_logs_enabled = length(var.nlb_load_balancers) > 0
  s3_logs_enabled  = length(var.s3_buckets) > 0
  # VPCs and Profiles share one query logging configuration.
  route53_resolver_enabled = length(var.route53_resolver_vpcs) > 0 || length(var.route53_resolver_profiles) > 0
  # The AWSServiceRoleForLogDelivery role can write only to a stream with the tag
  # LogDeliveryEnabled=true. AWS adds the tag when it creates a flow log or a log delivery, and
  # Terraform removes a tag that is not in the configuration on the next apply. Keep it while the
  # module creates flow logs, ALB, NLB or S3 log deliveries, or a Resolver query logging
  # configuration, so a stream that only CloudTrail uses does not get it.
  stream_tags = merge(var.tags, length(var.vpc_flow_logs) > 0 || local.alb_logs_enabled || local.nlb_logs_enabled || local.s3_logs_enabled || local.route53_resolver_enabled ? { LogDeliveryEnabled = "true" } : {})
}

resource "aws_kinesis_firehose_delivery_stream" "fencer" {
  name        = var.name_prefix
  destination = "http_endpoint"
  tags        = local.stream_tags

  server_side_encryption {
    enabled  = var.server_side_encryption
    key_type = "AWS_OWNED_CMK"
  }

  http_endpoint_configuration {
    url                = var.fencer_endpoint_url
    name               = "Fencer SIEM Log Ingestion"
    access_key         = var.fencer_access_key
    buffering_size     = 1
    buffering_interval = 60
    role_arn           = aws_iam_role.firehose.arn
    s3_backup_mode     = "FailedDataOnly"

    cloudwatch_logging_options {
      enabled         = true
      log_group_name  = aws_cloudwatch_log_group.firehose.name
      log_stream_name = "DestinationDelivery"
    }

    s3_configuration {
      role_arn           = aws_iam_role.firehose.arn
      bucket_arn         = aws_s3_bucket.backup.arn
      buffering_size     = 1
      buffering_interval = 60
      compression_format = "GZIP"
    }

    request_configuration {
      content_encoding = "GZIP"
    }
  }

  # Firehose validates S3 and CloudWatch access lazily, but stream creation must
  # not race the policy attachment on a customer's first apply.
  depends_on = [aws_iam_role_policy.firehose]

  lifecycle {
    # Checked here, on a resource that always exists, so a missing log type fails the plan with
    # this message instead of a provider error on the delivery source.
    precondition {
      condition     = length(var.alb_load_balancers) == 0 || var.alb_log_type != null
      error_message = "Set alb_log_type to ALB_ACCESS_LOGS or ALB_CONNECTION_LOGS when alb_load_balancers is not empty. One module instance delivers one log type."
    }
    # One instance sends data to one Fencer data source of one type. Records of a second type in
    # the same stream fail the transformation of the first.
    precondition {
      condition     = (length(var.cloudwatch_log_groups) > 0 ? 1 : 0) + (length(var.vpc_flow_logs) > 0 ? 1 : 0) + (length(var.alb_load_balancers) > 0 ? 1 : 0) + (length(var.nlb_load_balancers) > 0 ? 1 : 0) + (length(var.s3_buckets) > 0 ? 1 : 0) + (local.route53_resolver_enabled ? 1 : 0) <= 1
      error_message = "Set only one of cloudwatch_log_groups, vpc_flow_logs, alb_load_balancers, nlb_load_balancers, s3_buckets, and route53_resolver_vpcs or route53_resolver_profiles. The two Resolver inputs can be set together. One module instance sends data to one Fencer data source."
    }
  }
}

resource "aws_iam_role" "cloudwatch_to_firehose" {
  count = length(var.cloudwatch_log_groups) > 0 ? 1 : 0
  name  = "${var.name_prefix}-cw-subscription"
  tags  = var.tags
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "logs.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = { StringEquals = { "aws:SourceAccount" = data.aws_caller_identity.current.account_id } }
    }]
  })
}

resource "aws_iam_role_policy" "cloudwatch_to_firehose" {
  count = length(var.cloudwatch_log_groups) > 0 ? 1 : 0
  name  = "${var.name_prefix}-cw-subscription"
  role  = aws_iam_role.cloudwatch_to_firehose[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["firehose:PutRecord", "firehose:PutRecordBatch"]
      Resource = [aws_kinesis_firehose_delivery_stream.fencer.arn]
    }]
  })
}

resource "aws_cloudwatch_log_subscription_filter" "fencer" {
  for_each        = var.cloudwatch_log_groups
  name            = var.name_prefix
  role_arn        = aws_iam_role.cloudwatch_to_firehose[0].arn
  log_group_name  = each.value
  filter_pattern  = var.subscription_filter_pattern
  destination_arn = aws_kinesis_firehose_delivery_stream.fencer.arn

  depends_on = [aws_iam_role_policy.cloudwatch_to_firehose]
}

resource "aws_flow_log" "fencer" {
  for_each                 = var.vpc_flow_logs
  vpc_id                   = each.value
  traffic_type             = var.vpc_flow_log_traffic_type
  log_destination_type     = "kinesis-data-firehose"
  log_destination          = aws_kinesis_firehose_delivery_stream.fencer.arn
  log_format               = var.vpc_flow_log_format
  max_aggregation_interval = var.vpc_flow_log_max_aggregation_interval
  tags                     = var.tags

  dynamic "tag_field_specification" {
    for_each = var.vpc_flow_log_tag_field_specifications
    content {
      resource_type = tag_field_specification.value.resource_type
      tag_keys      = tag_field_specification.value.tag_keys
    }
  }

  lifecycle {
    # AWS fills a tag field only from TagFieldSpecifications, which exist at creation only.
    precondition {
      condition     = !can(regex("-tag(-2)?}", var.vpc_flow_log_format)) || length(var.vpc_flow_log_tag_field_specifications) > 0
      error_message = "vpc_flow_log_format has tag fields. Set vpc_flow_log_tag_field_specifications, or AWS cannot fill them."
    }
  }
}

resource "aws_cloudwatch_log_delivery_destination" "alb" {
  count         = local.alb_logs_enabled ? 1 : 0
  name          = var.name_prefix
  output_format = "json"
  tags          = var.tags

  delivery_destination_configuration {
    destination_resource_arn = aws_kinesis_firehose_delivery_stream.fencer.arn
  }
}

resource "aws_cloudwatch_log_delivery_source" "alb" {
  for_each     = local.alb_logs_enabled ? var.alb_load_balancers : {}
  name         = "${var.name_prefix}-${each.key}"
  log_type     = var.alb_log_type
  resource_arn = each.value
  tags         = var.tags

  # PutDeliverySource overwrites a delivery source of the same name. Create the stream first, so a
  # second instance with the same name_prefix fails on the stream name before it can overwrite the
  # delivery sources of the first instance.
  depends_on = [aws_kinesis_firehose_delivery_stream.fencer]

  lifecycle {
    precondition {
      condition     = length("${var.name_prefix}-${each.key}") <= 60
      error_message = "The delivery source name <name_prefix>-<key> must be at most 60 characters. Use a shorter name_prefix or a shorter alb_load_balancers key."
    }
    # A delivery source and its load balancer live in one account and region. Checked at plan
    # time, so the message names the load balancer instead of an AWS error at apply time.
    precondition {
      condition     = can(regex("^arn:aws[a-z-]*:elasticloadbalancing:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:", each.value))
      error_message = "The load balancer ${each.key} is in another account or region than the stream (${data.aws_region.current.region}, ${data.aws_caller_identity.current.account_id}). Deploy the module in the account and region of the load balancers."
    }
  }
}

resource "aws_cloudwatch_log_delivery" "alb" {
  for_each                 = aws_cloudwatch_log_delivery_source.alb
  delivery_source_name     = each.value.name
  delivery_destination_arn = aws_cloudwatch_log_delivery_destination.alb[0].arn
  tags                     = var.tags

  # A log type change replaces the delivery source, and AWS does not delete a delivery source
  # while a delivery uses it. Replace the delivery when the log type changes, so Terraform deletes
  # the delivery first. The same holds for a new load balancer ARN under the same key. Reference
  # the two attributes, not the whole source: a reference to the source also replaces the delivery
  # on an in-place update, for example a tags change.
  lifecycle {
    replace_triggered_by = [
      aws_cloudwatch_log_delivery_source.alb[each.key].log_type,
      aws_cloudwatch_log_delivery_source.alb[each.key].resource_arn,
    ]
  }
}

resource "aws_cloudwatch_log_delivery_destination" "nlb" {
  count         = local.nlb_logs_enabled ? 1 : 0
  name          = var.name_prefix
  output_format = "json"
  tags          = var.tags

  delivery_destination_configuration {
    destination_resource_arn = aws_kinesis_firehose_delivery_stream.fencer.arn
  }
}

resource "aws_cloudwatch_log_delivery_source" "nlb" {
  for_each     = var.nlb_load_balancers
  name         = "${var.name_prefix}-${each.key}"
  log_type     = "NLB_ACCESS_LOGS"
  resource_arn = each.value
  tags         = var.tags

  # See the ALB delivery source.
  depends_on = [aws_kinesis_firehose_delivery_stream.fencer]

  lifecycle {
    precondition {
      condition     = length("${var.name_prefix}-${each.key}") <= 60
      error_message = "The delivery source name <name_prefix>-<key> must be at most 60 characters. Use a shorter name_prefix or a shorter nlb_load_balancers key."
    }
    # A delivery source and its load balancer live in one account and region. Checked at plan
    # time, so the message names the load balancer instead of an AWS error at apply time.
    precondition {
      condition     = can(regex("^arn:aws[a-z-]*:elasticloadbalancing:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:", each.value))
      error_message = "The load balancer ${each.key} is in another account or region than the stream (${data.aws_region.current.region}, ${data.aws_caller_identity.current.account_id}). Deploy the module in the account and region of the load balancers."
    }
  }
}

resource "aws_cloudwatch_log_delivery" "nlb" {
  for_each                 = aws_cloudwatch_log_delivery_source.nlb
  delivery_source_name     = each.value.name
  delivery_destination_arn = aws_cloudwatch_log_delivery_destination.nlb[0].arn
  tags                     = var.tags

  # A load balancer ARN change replaces the delivery source, and AWS does not delete a delivery
  # source while a delivery uses it. Replace the delivery first. The log type never changes.
  lifecycle {
    replace_triggered_by = [aws_cloudwatch_log_delivery_source.nlb[each.key].resource_arn]
  }
}

resource "aws_cloudwatch_log_delivery_destination" "s3" {
  count         = local.s3_logs_enabled ? 1 : 0
  name          = var.name_prefix
  output_format = "json"
  tags          = var.tags

  delivery_destination_configuration {
    destination_resource_arn = aws_kinesis_firehose_delivery_stream.fencer.arn
  }
}

resource "aws_cloudwatch_log_delivery_source" "s3" {
  for_each     = var.s3_buckets
  name         = "${var.name_prefix}-${each.key}"
  log_type     = "S3_SERVER_ACCESS_LOGS"
  resource_arn = each.value
  tags         = var.tags

  # See the ALB delivery source.
  depends_on = [aws_kinesis_firehose_delivery_stream.fencer]

  lifecycle {
    precondition {
      condition     = length("${var.name_prefix}-${each.key}") <= 60
      error_message = "The delivery source name <name_prefix>-<key> must be at most 60 characters. Use a shorter name_prefix or a shorter s3_buckets key."
    }
  }
}

resource "aws_cloudwatch_log_delivery" "s3" {
  for_each                 = aws_cloudwatch_log_delivery_source.s3
  delivery_source_name     = each.value.name
  delivery_destination_arn = aws_cloudwatch_log_delivery_destination.s3[0].arn
  tags                     = var.tags

  # A bucket ARN change replaces the delivery source, and AWS does not delete a delivery
  # source while a delivery uses it. Replace the delivery first. The log type never changes.
  lifecycle {
    replace_triggered_by = [aws_cloudwatch_log_delivery_source.s3[each.key].resource_arn]
  }
}

# Two service-linked roles take part. The first association in an account makes AWS create
# AWSServiceRoleForRoute53Resolver, which sets up the log delivery, and that apply can fail once.
# Apply again. The delivery itself runs through AWSServiceRoleForLogDelivery, the CloudWatch vended
# logs role, which writes only to a stream with the tag LogDeliveryEnabled=true.
resource "aws_route53_resolver_query_log_config" "fencer" {
  count           = local.route53_resolver_enabled ? 1 : 0
  name            = var.name_prefix
  destination_arn = aws_kinesis_firehose_delivery_stream.fencer.arn
  tags            = var.tags

  lifecycle {
    # The Resolver API rejects a name of digits only: (?!^[0-9]+$)([a-zA-Z0-9\-_' ']+).
    precondition {
      condition     = !can(regex("^[0-9]+$", var.name_prefix))
      error_message = "name_prefix must contain a letter or a hyphen: the Route 53 Resolver query logging configuration takes its name from name_prefix, and AWS rejects a name of digits only."
    }
  }
}

# The instances are keyed by the AWS ID, not by the map key. Two instances of one resource have no
# dependency on each other, so Terraform destroys one and creates the other in parallel; keyed by
# the map key, a key rename would create the new association while AWS still deletes the old one
# for the same VPC or Profile, and AWS refuses it (ConflictException, seen live 2026-10-26). Keyed
# by the ID, a key rename changes nothing on a VPC association and replaces a Profile association
# in place, one instance at a time.
resource "aws_route53_resolver_query_log_config_association" "fencer" {
  for_each                     = toset(values(var.route53_resolver_vpcs))
  resolver_query_log_config_id = aws_route53_resolver_query_log_config.fencer[0].id
  resource_id                  = each.value
}

resource "aws_route53profiles_resource_association" "fencer" {
  for_each     = { for key, id in var.route53_resolver_profiles : id => key }
  name         = "${var.name_prefix}-${each.value}"
  profile_id   = each.key
  resource_arn = aws_route53_resolver_query_log_config.fencer[0].arn

  lifecycle {
    precondition {
      condition     = length("${var.name_prefix}-${each.value}") <= 64
      error_message = "The association name <name_prefix>-<key> must be at most 64 characters. Use a shorter name_prefix or a shorter route53_resolver_profiles key."
    }
  }
}
