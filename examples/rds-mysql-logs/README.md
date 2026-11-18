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
no user. The slow query log is optional. This example subscribes all four log
types. Remove the types that you do not export from `local.log_types` in
`main.tf`.

Enable the log exports on the instance: RDS console → your instance → Modify →
Log exports. The error log is on by default. Or:

```sh
aws rds modify-db-instance \
  --db-instance-identifier <your-instance> \
  --cloudwatch-logs-export-configuration '{"EnableLogTypes":["audit","error","general","slowquery"]}'
```

With Terraform, add
`enabled_cloudwatch_logs_exports = ["audit", "error", "general", "slowquery"]`
to the `aws_db_instance` resource.

Only new log lines reach Fencer. RDS does not upload log lines it wrote before
you enabled the export, and a subscription filter does not send older events.

Two log types need more settings before the instance writes any line:

- The audit log needs an option group with the option `MARIADB_AUDIT_PLUGIN`
  (RDS for MySQL 5.7, 8.0 and 8.4). `SERVER_AUDIT_EVENTS` defaults to
  `CONNECT,QUERY`. `SERVER_AUDIT_QUERY_LOG_LIMIT` defaults to 1024 characters,
  and the plugin cuts longer statements. `SERVER_AUDIT_EXCL_USERS` excludes
  users. The RDS internal user `rdsadmin` queries the database every second, so
  exclude it. The plugin always records CONNECT activity.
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

The plan fails with the message "Enable the log exports on the instance first"
when a log export is off.

A log group exists only after the export is active and the instance has written
its first line. If `terraform apply` fails with `ResourceNotFoundException` on a
subscription filter, wait a few minutes and run it again.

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
