variable "region" {
  description = "AWS region."
  type        = string
}

variable "docker_image" {
  description = "Base docker image to use."
  type        = string
}

variable "docker_tag" {
  description = "Tag of the docker image to use."
  type        = string
}

variable "cpu" {
  description = "CPU limits for container."
  type        = number
  default     = 256
}

variable "memory" {
  description = "Memory limits for container."
  type        = number
  default     = 512
}

variable "cpu_architecture" {
  description = "CPU architecture of the Fargate task. Set ARM64 only when the image has an arm64 build."
  type        = string
  default     = "X86_64"

  validation {
    condition     = contains(["X86_64", "ARM64"], var.cpu_architecture)
    error_message = "cpu_architecture must be X86_64 or ARM64."
  }
}

variable "skip_destroy" {
  description = "(Optional) Whether to retain the old revision when the resource is destroyed or replacement is necessary. Default is false."
  type        = bool
  default     = false
}

variable "service_environment_config" {
  description = "Service specific environment config"
  type        = list(map(string))
  default     = []
}

variable "service_secrets_config" {
  description = "Service specific environment secrets"
  type        = list(map(string))
  default     = []
}

variable "service_name" {
  description = "Name of the service to create."
  type        = string
}

variable "service_count" {
  description = "Number of replicas of the service to create. Defaults to 1."
  type        = number
  default     = 1
}

variable "deployment_maximum_percent" {
  description = "Maximum deployment as a percentage of `service_count`. Defaults to 200 for zero downtime deploys.."
  type        = number
  default     = 200
}

variable "deployment_minimum_healthy_percent" {
  description = "Minimum healthy percentage for a deployment. Defaults to 100 for zero downtime deploys."
  type        = number
  default     = 100
}

variable "container_port" {
  description = "Port the container should expose."
  type        = number
  default     = 80
}

variable "cluster_name" {
  description = "Name of the ECS Cluster to deploy the service into."
  type        = string
}

variable "subnet_ids" {
  description = "Subnet IDs to place the service into."
  type        = list(string)
}

variable "tags" {
  description = "A map of tags to apply to all resources in this module."
  type        = map(string)
  default     = {}
}

variable "wait_for_steady_state" {
  description = "Whether to wait for the service to become stable akin to `aws ecs wait services-stable`. Defaults to true."
  type        = bool
  default     = true
}

variable "max_capacity" {
  description = "A maximum capacity for autoscaling."
  type        = number
}

variable "min_capacity" {
  description = "A minimum capacity for autoscaling. Defaults to 1."
  type        = number
  default     = 1
}

variable "autoscaling_metrics" {
  description = "A map of autoscaling metrics. `resource_label` is required for `ALBRequestCountPerTarget`, in the form `app/<load-balancer-name>/<id>/targetgroup/<target-group-name>/<id>`."
  type = map(object({
    metric_type    = string
    target_value   = number
    resource_label = optional(string)
  }))
  default = {
    cpu = {
      metric_type  = "ECSServiceAverageCPUUtilization"
      target_value = 55
    },
    memory = {
      metric_type  = "ECSServiceAverageMemoryUtilization"
      target_value = 70
    }
  }

  validation {
    condition = alltrue([
      for m in values(var.autoscaling_metrics) : m.metric_type != "ALBRequestCountPerTarget" || try(length(trimspace(m.resource_label)) > 0, false)
    ])
    error_message = "autoscaling_metrics with metric_type ALBRequestCountPerTarget must set resource_label."
  }

  validation {
    condition = alltrue([
      for m in values(var.autoscaling_metrics) : m.metric_type == "ALBRequestCountPerTarget" || m.resource_label == null
    ])
    error_message = "autoscaling_metrics resource_label is only valid for metric_type ALBRequestCountPerTarget."
  }
}

variable "scale_in_cooldown" {
  description = "Prevents aggressive scale-in by enforcing a waiting period after tasks are removed."
  type        = number
  default     = 300
}

variable "scale_out_cooldown" {
  description = "Minimum time to wait after a scale-out before allowing another scale-out, giving new tasks time to start contributing capacity."
  type        = number
  default     = 60
}

variable "cpu_step_scaling" {
  description = <<EOT
(Optional) Fast CPU scale-out in addition to target tracking. When set, a
CloudWatch alarm watches the service average CPU over one 60 second period.
When CPU is at or above `threshold`, a step scaling policy adds
`scaling_adjustment` tasks, then waits `cooldown` seconds before it can add
more. Target tracking still handles scale-in. Requires `has_autoscaler`.

`cooldown` defaults to 180 seconds. New tasks need about 1 to 3 minutes before
they take traffic, so a shorter cooldown adds more tasks while the first ones
are still starting.
EOT
  type = object({
    threshold          = number
    scaling_adjustment = number
    cooldown           = optional(number, 180)
  })
  default = null

  validation {
    condition     = var.cpu_step_scaling == null || try(var.cpu_step_scaling.scaling_adjustment >= 1 && floor(var.cpu_step_scaling.scaling_adjustment) == var.cpu_step_scaling.scaling_adjustment, false)
    error_message = "cpu_step_scaling.scaling_adjustment must be a whole number, 1 or more."
  }

  validation {
    condition     = var.cpu_step_scaling == null || try(var.cpu_step_scaling.threshold > 0 && var.cpu_step_scaling.threshold <= 100, false)
    error_message = "cpu_step_scaling.threshold must be more than 0 and not more than 100."
  }

  validation {
    condition     = var.cpu_step_scaling == null || try(var.cpu_step_scaling.cooldown >= 60, false)
    error_message = "cpu_step_scaling.cooldown must be 60 seconds or more, because the alarm period is 60 seconds."
  }
}

variable "metric_step_scaling" {
  description = <<EOT
(Optional) Fast scale-out on any CloudWatch metric, in addition to target
tracking. Each entry makes a CloudWatch alarm on the metric and a step scaling
policy. When the metric is at or above `threshold` for `evaluation_periods`
periods of `period` seconds, the policy adds `scaling_adjustment` tasks, then
waits `cooldown` seconds before it can add more. Missing data does not breach
the threshold. Target tracking still handles scale-in. Requires
`has_autoscaler`.

Use it for metrics that show queueing before CPU does, for example the Puma
backlog with the `Maximum` statistic.

To add more tasks when the metric is higher, set `steps` instead of
`threshold` and `scaling_adjustment`. The entry then makes one alarm at the
lowest step threshold and one policy with one step adjustment for each step.
AWS uses the step that contains the metric value. List the steps in
ascending threshold order.
EOT
  type = map(object({
    namespace          = string
    metric_name        = string
    statistic          = string
    dimensions         = map(string)
    threshold          = optional(number)
    scaling_adjustment = optional(number)
    steps = optional(list(object({
      threshold          = number
      scaling_adjustment = number
    })))
    period             = optional(number, 60)
    evaluation_periods = optional(number, 1)
    cooldown           = optional(number, 180)
  }))
  default = {}

  validation {
    condition = alltrue([
      for s in values(var.metric_step_scaling) : s.steps != null ? s.threshold == null && s.scaling_adjustment == null : s.threshold != null && s.scaling_adjustment != null
    ])
    error_message = "Each metric_step_scaling entry must set either threshold and scaling_adjustment, or steps, but not both."
  }

  validation {
    condition = alltrue([
      for s in values(var.metric_step_scaling) : alltrue([
        for a in(s.steps != null ? s.steps[*].scaling_adjustment : [s.scaling_adjustment]) : try(a >= 1 && floor(a) == a, false)
      ])
    ])
    error_message = "metric_step_scaling scaling_adjustment must be a whole number, 1 or more."
  }

  validation {
    condition = alltrue([
      for s in values(var.metric_step_scaling) : s.steps == null || try(length(s.steps) >= 1 && alltrue([
        for st in s.steps : st.threshold != null
        ]) && alltrue([
        for i in range(1, length(s.steps)) : s.steps[i].threshold > s.steps[i - 1].threshold
      ]), false)
    ])
    error_message = "metric_step_scaling steps must have 1 or more entries, each with a threshold, in ascending threshold order with no two thresholds the same."
  }

  validation {
    condition = alltrue([
      for s in values(var.metric_step_scaling) : contains(["Average", "Maximum", "Minimum"], s.statistic)
    ])
    error_message = "metric_step_scaling statistic must be Average, Maximum or Minimum, because the step scaling policy aggregates the alarm data with the same statistic."
  }

  validation {
    condition = alltrue([
      for s in values(var.metric_step_scaling) : s.period >= 60 && s.period % 60 == 0
    ])
    error_message = "metric_step_scaling period must be a multiple of 60 seconds."
  }

  validation {
    condition = alltrue([
      for s in values(var.metric_step_scaling) : s.evaluation_periods >= 1 && floor(s.evaluation_periods) == s.evaluation_periods
    ])
    error_message = "metric_step_scaling evaluation_periods must be a whole number, 1 or more."
  }

  validation {
    condition = alltrue([
      for s in values(var.metric_step_scaling) : s.cooldown >= 60
    ])
    error_message = "metric_step_scaling cooldown must be 60 seconds or more."
  }
}

variable "scheduled_actions_enabled" {
  description = "Enables scheduled scaling to proactively increase or reduce capacity during predictable traffic patterns."
  type        = bool
  default     = false
}

variable "scheduled_scaling_actions" {
  description = <<EOT
Map of scheduled scaling actions keyed by a unique name. Each value must include:
- schedule     : AWS cron expression in UTC, e.g. 'cron(0 7 ? * MON-FRI *)'
- min_capacity : minimum desired tasks at schedule time
- max_capacity : maximum desired tasks at schedule time
EOT
  type = map(object({
    schedule     = string
    min_capacity = number
    max_capacity = number
  }))
  default = {}
}

variable "target_group_arn" {
  description = "ARN of the load balancer target group."
  type        = string
  default     = null
}

variable "target_group_mappings" {
  description = "Explicit load balancer target group to container port mappings. Takes precedence over `target_group_arn` when set."
  type = list(object({
    target_group_arn = string
    container_port   = number
  }))
  default = []
}

variable "security_groups" {
  description = "A list of security group IDs to asssociate with the service."
  type        = list(string)
}

variable "cloudwatch_log_group_name" {
  description = "CloudWatch log group to use with the service."
  type        = string
}

variable "execution_role_policy_arns" {
  description = "A list of additional policy ARNs to attach to the service's execution role."
  type        = list(string)
  default     = []
}

variable "task_role_policy_arns" {
  description = "A list of additional policy ARNs to attach to the service's task role."
  type        = list(string)
  default     = []
}

variable "timeout" {
  description = "Timeout time for the ECS service to become stable before producing a Terraform error."
  type        = string
  default     = "15m"
}

variable "private_dns_namespace" {
  description = "Private DNS namespace name. If provided, enables service discovery."
  type        = string
  default     = null
}

variable "enable_ecs_exec" {
  description = "Whether to enable AWS ECS Exec for the task. Defaults to `false`."
  type        = bool
  default     = false
}

variable "container_command" {
  description = "String array representing the command to run in the container. First argument should be the shell to use, if required. Defaults to `null`, that is, no command override."
  type        = list(string)
  default     = null
}

variable "container_entrypoint" {
  description = "String array representing the entrypoint of the container. Supply to override the Dockerfile. Defaults to `null`, that is, not overriding the Dockerfile."
  type        = list(string)
  default     = null
}

variable "enable_rollback" {
  description = "Whether to enable circuit breaker rollbacks. Defaults to `true`."
  type        = bool
  default     = true
}

variable "container_definition_kind" {
  description = <<EOT
  The kind of task to run.

  Can be either `job` or `web`. Defaults to `web`.

  - `web` - A task that runs a web service and is backed by a load balancer.
  - `job` - A task that runs any arbitrary job with the priveleges of the task role and stops.
  EOT
  type        = string
  default     = "web"

  validation {
    condition     = contains(["web", "job"], var.container_definition_kind)
    error_message = "container_definition_kind must be either 'web' or 'job'."
  }
}

variable "has_autoscaler" {
  description = "Whether the service has an autoscaler. Defaults to `false`."
  type        = bool
  default     = true
}

variable "enable_alarms" {
  description = "Whether to enable CloudWatch alarms for the service. Defaults to `true`."
  type        = bool
  default     = true
}

variable "sns_topic_arns" {
  description = "List of SNS topic ARNs for alarm notifications"
  type        = list(string)
  default     = []
}

variable "observability_sns_topic_arns" {
  description = "SNS topic ARNs for lower-urgency observability alarms (high CPU)"
  type        = list(string)
  default     = null
}

variable "ecs_capacity_loss_topic_arns" {
  description = "SNS topic ARNs for ECS capacity loss alarms"
  type        = list(string)
  default     = null
}

variable "cpu_alarm_threshold" {
  type        = number
  description = "CPU % at which to alarm — should be ~25% above autoscaling target"
  default     = null
}

variable "container_health_check" {
  description = <<EOT
  (Optional) ECS-native container health check for `web` services. ECS does
  not use a Dockerfile `HEALTHCHECK` instruction unless a check is also
  configured here — without this, a service with no load balancer target
  group has no application-level health signal at all, only "is the task
  RUNNING".

  Defaults to `null` (no container health check configured), which matches
  the module's existing behaviour for every current consumer.

  - command      : Full ECS health check command, e.g. `["CMD-SHELL", "curl -f http://localhost/healthcheckz || exit 1"]`.
  - interval     : Seconds between checks. Defaults to 30.
  - timeout      : Seconds before a check counts as failed. Defaults to 5.
  - retries      : Consecutive failures before the container is marked unhealthy. Defaults to 3.
  - start_period : Grace period in seconds before failed checks count, for slow-starting containers. Defaults to `null` (no grace period).
  EOT
  type = object({
    command      = list(string)
    interval     = optional(number, 30)
    timeout      = optional(number, 5)
    retries      = optional(number, 3)
    start_period = optional(number)
  })
  default = null
}

variable "readonly_root_filesystem" {
  description = <<EOT
  Whether the container's root filesystem is mounted read-only. Defaults to `false`.

  Satisfies Security Hub control ECS.5 ("ECS containers should be limited to read-only
  access to root filesystems"). It stops a threat actor who exploits a vulnerability in
  the image from tampering with the image's own binaries and config, and confines any
  write to the paths declared in `writable_paths` — which are ephemeral, so nothing
  survives the task. It does NOT restrict access to the host filesystem, and it does not
  prevent a payload being written to and run from a writable path such as `/tmp`.

  Defaults to `false` because the module cannot know which paths a given image writes
  to: enabling it without the matching `writable_paths` and `container_user` will
  crash-loop the service on boot, or break it later at runtime. Opt in per service, and
  verify in development first — see the module README.
  EOT
  type        = bool
  default     = false
}

variable "writable_paths" {
  description = <<EOT
  Absolute container paths that must stay writable when `readonly_root_filesystem` is
  enabled. Each path is backed by an ephemeral Fargate volume mounted at that path.

  Defaults to `["/tmp"]`. Rails services typically need their app tmp and log
  directories too, e.g. `["/tmp", "/app/tmp", "/app/log"]`. Check the image's `WORKDIR`
  rather than assuming `/app`.
  EOT
  type        = list(string)
  default     = ["/tmp"]

  validation {
    condition     = alltrue([for path in var.writable_paths : startswith(path, "/")])
    error_message = "Every entry in writable_paths must be an absolute path beginning with '/'."
  }

  validation {
    condition     = alltrue([for path in var.writable_paths : trim(path, "/") != ""])
    error_message = "writable_paths cannot contain the root path '/': mounting a volume over '/' would mask the image filesystem."
  }

  validation {
    condition     = alltrue([for path in var.writable_paths : !endswith(path, "/")])
    error_message = "Entries in writable_paths must not have a trailing slash, so that '/app/tmp' and '/app/tmp/' cannot become two volumes for the same mount point."
  }

  # Volume names are derived from the path (see locals.tf). Distinct paths can collide
  # once separators and unsupported characters are folded to '-' (e.g. '/app/tmp' and
  # '/app-tmp'), which would otherwise surface as an opaque duplicate-key error.
  validation {
    condition = length(distinct([
      for path in var.writable_paths :
      lower(replace(trim(path, "/"), "/[^a-zA-Z0-9_-]+/", "-"))
    ])) == length(var.writable_paths)
    error_message = "Two entries in writable_paths derive the same volume name once '/' and unsupported characters are replaced with '-'. Rename or drop one of them."
  }

  # The check above only sees this variable, but with ECS Exec enabled the module also
  # adds `local.ecs_exec_writable_paths` for the SSM agent. A caller path that folds to
  # one of those volume names (e.g. '/var/log/amazon-ssm') is a different string, so it
  # survives the `distinct` in locals.tf and then fails as an opaque duplicate-key error
  # pointing at module internals. Reject it here instead, while still allowing the
  # built-in paths to be listed verbatim — those dedupe cleanly.
  # Keep both lists in step with `ecs_exec_writable_paths` in locals.tf.
  validation {
    condition = !(var.enable_ecs_exec && var.readonly_root_filesystem) || alltrue([
      for path in var.writable_paths :
      !contains(
        ["var-lib-amazon-ssm", "var-log-amazon-ssm", "managed-agents"],
        lower(replace(trim(path, "/"), "/[^a-zA-Z0-9_-]+/", "-"))
      ) || contains(["/var/lib/amazon/ssm", "/var/log/amazon/ssm", "/managed-agents"], path)
    ])
    error_message = "An entry in writable_paths derives the same volume name as one of the ECS Exec paths the module mounts itself ('/var/lib/amazon/ssm', '/var/log/amazon/ssm', '/managed-agents'). Rename it, or use the built-in path verbatim if that is what you meant."
  }
}

variable "container_user" {
  description = <<EOT
  The user the container process runs as, in any form the ECS `user` field accepts
  (`user`, `uid`, `user:group`, `uid:gid`). Defaults to `null`, deferring to the
  `USER` directive in the image's Dockerfile.

  Set this when the image has no `USER` directive, so the task is never recorded as
  running as root.

  It is also REQUIRED when `readonly_root_filesystem` is true and the image runs as a
  non-root user: Fargate mounts the writable volumes root-owned, so the module adds an
  init container that chowns them to this user before the app container starts. Without
  it, a non-root app crash-loops on boot with `Permission denied`. Prefer `uid:gid`
  form and pin the ids in the image so the value cannot drift. See the module README.
  EOT
  type        = string
  default     = null
}
