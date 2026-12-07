# RDS MySQL logs → Fencer

Subscribes the logs of an RDS for MySQL instance to a Fencer Firehose stream.
The instance publishes each log type (`audit`, `error`, `general`, `slowquery`)
to its own CloudWatch Logs log group. The module adds one subscription filter on
each log group. It does not change the instance or the log groups.

Run this in the same AWS account and region as the instance. An Aurora MySQL
cluster uses the log groups `/aws/rds/cluster/<cluster>/<type>`. For a cluster,
replace the `cloudwatch_log_groups` value in `main.tf` with the cluster log
group names, and remove the `aws_db_instance` data source and the
`db_instance_identifier` variable. Also remove `TF_VAR_db_instance_identifier`
from the apply step.

Fencer reads each database instance in one data source. Use one module instance
and one Fencer data source for each database instance.

## Before you apply

Create the Fencer data source with the type AWS RDS MySQL Logs and generate its
access token.

The recommended setup is the audit log and the error log. The general log
repeats every statement that the audit log records, and its statement rows name
no user. The slow query log is optional. This example subscribes the audit log and
the error log. To add the general log or the slow query log, add `"general"` or
`"slowquery"` to `local.log_types` in `main.tf`.

Enable the log exports on the instance: RDS console → your instance → Modify →
Log exports. MySQL writes the error log by default, but you still have to enable its export to
CloudWatch Logs. Or:

```sh
aws rds modify-db-instance \
  --db-instance-identifier <your-instance> \
  --cloudwatch-logs-export-configuration '{"EnableLogTypes":["audit","error"]}'
```

With Terraform, add `enabled_cloudwatch_logs_exports = ["audit", "error"]` to
the `aws_db_instance` resource. Add `general` and `slowquery` to the list only
when you send those logs.

For an Aurora MySQL cluster, the export is a cluster setting. Run
`aws rds modify-db-cluster --db-cluster-identifier <cluster>
--cloudwatch-logs-export-configuration '{"EnableLogTypes":["audit","error"]}'`,
or set `enabled_cloudwatch_logs_exports = ["audit", "error"]` on the
`aws_rds_cluster` resource.

Only new log lines reach Fencer. RDS does not upload log lines it wrote before
you enabled the export, and a subscription filter does not send older events.

Two log types need more settings before the instance writes any line:

- The audit log of an RDS for MySQL instance needs an option group with the
  option `MARIADB_AUDIT_PLUGIN` (MySQL 5.7, 8.0 and 8.4). `SERVER_AUDIT_EVENTS` defaults to
  `CONNECT,QUERY`. `SERVER_AUDIT_QUERY_LOG_LIMIT` defaults to 1024 characters,
  and the plugin cuts longer statements. `SERVER_AUDIT_EXCL_USERS` excludes
  users. The RDS internal user `rdsadmin` queries the database every second. Set
  `SERVER_AUDIT_EXCL_USERS` to `rdsadmin` so that Fencer does not receive its
  statements. The plugin still records the connections of `rdsadmin`, because it
  always records CONNECT activity for all users. An Aurora MySQL cluster
  turns on auditing with the cluster parameters `server_audit_logging` and
  `server_audit_events`, not with an option group.
- The general log needs a custom parameter group with `general_log = 1`. The
  slow query log needs `slow_query_log = 1`, and `long_query_time` sets the
  threshold (default 10 seconds). Both need `log_output = FILE`.

The statement text in the audit, general and slow query logs can hold secrets,
for example a password in `CREATE USER ... IDENTIFIED BY`. Check what your
statements hold before you enable these logs.

The audit log timestamp has no time zone, and Fencer reads it as UTC. An
instance with a `time_zone` other than UTC gets shifted audit times.

Check the subscription filter slots (AWS quota: 5 per log group, not
adjustable):

```sh
aws logs describe-subscription-filters \
  --log-group-name /aws/rds/instance/<your-instance>/audit \
  --query 'subscriptionFilters[].filterName'
```

Repeat the check for each log group. If 5 filters exist on a log group, the
apply fails.

## Apply

```sh
export TF_VAR_fencer_endpoint_url="https://..."       # from the Fencer app
export TF_VAR_fencer_access_key="..."                 # from the Fencer app
export TF_VAR_db_instance_identifier="<your-instance>"

terraform init
terraform plan    # only new fencer-rds-mysql* resources plus one subscription filter for each log group
terraform apply
```

The plan fails and names the log type when the instance does not export it.
Enable the export of that type, or remove the type from `local.log_types`.

A log group may not exist until the log is turned on and RDS has written to it.
Check that each log group exists before you apply, because the subscription
filter fails on a log group that does not exist. The audit log writes nothing
until the option group with `MARIADB_AUDIT_PLUGIN` is
attached to the instance. The general log and the slow query log write nothing
until their parameter group settings are active. If `terraform apply` fails with
`ResourceNotFoundException` on a subscription filter, check these settings
first. Waiting helps only after they are in place.

## Verify

Connect to the database once. With the audit log on, the connection produces a
log line. Firehose buffers up to 60 s.

```sh
mysql -h <instance-endpoint> -u <user> -p -e 'select 1'

aws firehose describe-delivery-stream \
  --delivery-stream-name "$(terraform output -raw firehose_delivery_stream_name)" \
  --query 'DeliveryStreamDescription.DeliveryStreamStatus'

# Failed deliveries — must stay empty
aws s3 ls "s3://$(terraform output -raw backup_bucket)" --recursive
```

Connection events appear in the Fencer app (Hunts) within a few minutes.

## Clean up

```sh
terraform destroy
```

This removes the subscription filters and the Fencer resources only. If the
backup bucket holds objects, empty it first. The bucket is versioned, so
delete every object version and delete marker, or `terraform destroy` fails
with `BucketNotEmpty`:

```sh
for B in "$(terraform output -raw backup_bucket)"; do
  aws s3api delete-objects --bucket "$B" --delete "$(aws s3api list-object-versions --bucket "$B" --output json \
    --query '{Objects: [Versions[].{Key:Key,VersionId:VersionId}, DeleteMarkers[].{Key:Key,VersionId:VersionId}][]}')"
done
```
