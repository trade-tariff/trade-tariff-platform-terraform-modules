resource "aws_ecs_service" "this" {
  // NOTE: Services keep tasks alive - one off jobs do not need a service
  count = local.service_exists ? 1 : 0

  name             = var.service_name
  cluster          = local.cluster_arn
  task_definition  = aws_ecs_task_definition.this.arn
  desired_count    = var.service_count
  launch_type      = "FARGATE"
  platform_version = "LATEST"

  enable_execute_command = var.enable_ecs_exec

  # Copy the service tags to each task. Without this, Fargate task costs do not carry the tags.
  enable_ecs_managed_tags = true
  propagate_tags          = "SERVICE"

  dynamic "load_balancer" {
    for_each = local.target_group_port_mappings
    content {
      container_name   = var.service_name
      container_port   = load_balancer.value.container_port
      target_group_arn = load_balancer.value.target_group_arn
    }
  }

  network_configuration {
    assign_public_ip = false
    security_groups  = var.security_groups
    subnets          = var.subnet_ids
  }

  dynamic "service_registries" {
    for_each = var.private_dns_namespace != null ? [true] : []
    content {
      registry_arn = aws_service_discovery_service.this[0].arn
    }
  }

  deployment_circuit_breaker {
    enable   = var.enable_rollback
    rollback = var.enable_rollback
  }

  deployment_maximum_percent         = var.deployment_maximum_percent
  deployment_minimum_healthy_percent = var.deployment_minimum_healthy_percent
  wait_for_steady_state              = var.wait_for_steady_state

  timeouts {
    create = var.timeout
    update = var.timeout
    delete = var.timeout
  }

  lifecycle {
    ignore_changes = [desired_count]

    # https://github.com/hashicorp/terraform-provider-aws/issues/19519#issuecomment-1648426533
    postcondition {
      condition     = self.task_definition == aws_ecs_task_definition.this.arn
      error_message = "The service did not reach the steady state at the requested version."
    }
  }

  tags = local.tags
}

resource "aws_ecs_task_definition" "this" {
  family                   = "${var.service_name}-${local.account_id}"
  network_mode             = "awsvpc"
  execution_role_arn       = aws_iam_role.execution_role.arn
  task_role_arn            = aws_iam_role.task_role.arn
  skip_destroy             = var.skip_destroy
  requires_compatibilities = ["FARGATE"]
  cpu                      = var.cpu
  memory                   = var.memory

  container_definitions = local.actual_container_definition

  # Writable scratch space for a container whose root filesystem is read-only. These
  # are ephemeral, task-scoped and encrypted by Fargate; they are discarded when the
  # task stops, so anything a threat actor writes cannot outlive the task.
  dynamic "volume" {
    for_each = local.writable_volumes
    content {
      name = volume.key
    }
  }

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = var.cpu_architecture
  }

  tags = local.tags
}

resource "aws_appautoscaling_target" "this" {
  count              = var.has_autoscaler && local.service_exists ? 1 : 0
  max_capacity       = var.max_capacity
  min_capacity       = var.min_capacity
  resource_id        = "service/${var.cluster_name}/${var.service_name}"
  scalable_dimension = "ecs:service:DesiredCount"
  service_namespace  = "ecs"
}

resource "aws_appautoscaling_policy" "this" {
  for_each           = local.autoscaling_metrics
  name               = "${var.service_name}-scaling-policy-${each.key}"
  policy_type        = "TargetTrackingScaling"
  resource_id        = aws_appautoscaling_target.this[0].resource_id
  scalable_dimension = aws_appautoscaling_target.this[0].scalable_dimension
  service_namespace  = aws_appautoscaling_target.this[0].service_namespace

  target_tracking_scaling_policy_configuration {
    predefined_metric_specification {
      predefined_metric_type = each.value.metric_type
      resource_label         = each.value.resource_label
    }
    target_value       = each.value.target_value
    scale_in_cooldown  = var.scale_in_cooldown
    scale_out_cooldown = var.scale_out_cooldown
  }

  depends_on = [aws_appautoscaling_target.this]
}

# Target tracking needs several minutes of high CPU before it adds tasks.
# This step scaling policy reacts to one minute of high CPU, so the service
# adds capacity quickly during a sudden traffic spike. Target tracking stays
# in place and handles scale-in.
resource "aws_appautoscaling_policy" "cpu_step_scale_out" {
  count = local.cpu_step_scaling_enabled ? 1 : 0

  name               = "${var.service_name}-cpu-step-scale-out"
  policy_type        = "StepScaling"
  resource_id        = aws_appautoscaling_target.this[0].resource_id
  scalable_dimension = aws_appautoscaling_target.this[0].scalable_dimension
  service_namespace  = aws_appautoscaling_target.this[0].service_namespace

  step_scaling_policy_configuration {
    adjustment_type         = "ChangeInCapacity"
    cooldown                = var.cpu_step_scaling.cooldown
    metric_aggregation_type = "Average"

    step_adjustment {
      metric_interval_lower_bound = 0
      scaling_adjustment          = var.cpu_step_scaling.scaling_adjustment
    }
  }

  depends_on = [aws_appautoscaling_target.this]
}

resource "aws_cloudwatch_metric_alarm" "cpu_step_scale_out" {
  count = local.cpu_step_scaling_enabled ? 1 : 0

  alarm_name        = "ecs-cpu-step-scale-out-${var.service_name}"
  alarm_description = "Adds ${var.cpu_step_scaling.scaling_adjustment} tasks to ${var.service_name} when CPU is ${var.cpu_step_scaling.threshold}% or more for 1 minute"

  namespace           = "AWS/ECS"
  metric_name         = "CPUUtilization"
  statistic           = "Average"
  period              = 60
  evaluation_periods  = 1
  threshold           = var.cpu_step_scaling.threshold
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_appautoscaling_policy.cpu_step_scale_out[0].arn]

  dimensions = {
    ClusterName = var.cluster_name
    ServiceName = var.service_name
  }

  tags = local.tags
}

# The same fast scale-out as cpu_step_scale_out, on any CloudWatch metric.
# Average CPU can stay low while one task is full and requests queue, so a
# queue metric such as the Puma backlog reacts when CPU does not.
resource "aws_appautoscaling_policy" "metric_step_scale_out" {
  for_each = local.metric_step_scaling

  name               = "${var.service_name}-metric-${each.key}-step-scale-out"
  policy_type        = "StepScaling"
  resource_id        = aws_appautoscaling_target.this[0].resource_id
  scalable_dimension = aws_appautoscaling_target.this[0].scalable_dimension
  service_namespace  = aws_appautoscaling_target.this[0].service_namespace

  step_scaling_policy_configuration {
    adjustment_type         = "ChangeInCapacity"
    cooldown                = each.value.cooldown
    metric_aggregation_type = each.value.statistic

    # Bounds are relative to the alarm threshold, which is the first step.
    dynamic "step_adjustment" {
      for_each = each.value.steps
      content {
        metric_interval_lower_bound = step_adjustment.value.threshold - each.value.steps[0].threshold
        metric_interval_upper_bound = step_adjustment.key < length(each.value.steps) - 1 ? each.value.steps[step_adjustment.key + 1].threshold - each.value.steps[0].threshold : null
        scaling_adjustment          = step_adjustment.value.scaling_adjustment
      }
    }
  }

  depends_on = [aws_appautoscaling_target.this]
}

resource "aws_cloudwatch_metric_alarm" "metric_step_scale_out" {
  for_each = local.metric_step_scaling

  alarm_name = "ecs-metric-${each.key}-step-scale-out-${var.service_name}"
  alarm_description = (length(each.value.steps) == 1
    ? "Adds ${each.value.steps[0].scaling_adjustment} tasks to ${var.service_name} when ${each.value.namespace} ${each.value.metric_name} (${each.value.statistic}) is ${each.value.steps[0].threshold} or more"
    : "Adds tasks to ${var.service_name} when ${each.value.namespace} ${each.value.metric_name} (${each.value.statistic}) is high: ${join(", ", [for st in each.value.steps : "${st.scaling_adjustment} at ${st.threshold} or more"])}"
  )

  namespace           = each.value.namespace
  metric_name         = each.value.metric_name
  statistic           = each.value.statistic
  period              = each.value.period
  evaluation_periods  = each.value.evaluation_periods
  threshold           = each.value.steps[0].threshold
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_appautoscaling_policy.metric_step_scale_out[each.key].arn]

  dimensions = each.value.dimensions

  tags = local.tags
}

resource "aws_appautoscaling_scheduled_action" "scheduled" {
  for_each = var.scheduled_actions_enabled && var.has_autoscaler && local.service_exists ? var.scheduled_scaling_actions : {}

  name               = "${var.service_name}-${each.key}"
  service_namespace  = aws_appautoscaling_target.this[0].service_namespace
  resource_id        = aws_appautoscaling_target.this[0].resource_id
  scalable_dimension = aws_appautoscaling_target.this[0].scalable_dimension

  schedule = each.value.schedule

  scalable_target_action {
    min_capacity = each.value.min_capacity
    max_capacity = each.value.max_capacity
  }
  depends_on = [aws_appautoscaling_target.this]
}

resource "aws_service_discovery_service" "this" {
  count = var.private_dns_namespace != null ? 1 : 0
  name  = var.service_name

  dns_config {
    namespace_id   = data.aws_service_discovery_dns_namespace.this[0].id
    routing_policy = "MULTIVALUE"
    dns_records {
      ttl  = 10
      type = "A"
    }
  }
}

resource "aws_cloudwatch_metric_alarm" "service_count" {
  count = var.enable_alarms && local.service_exists ? 1 : 0

  alarm_name        = "Task Count (${var.service_name})"
  alarm_description = "Task count alarm for ${var.service_name}"

  namespace           = "ECS/ContainerInsights"
  metric_name         = "RunningTaskCount"
  threshold           = 1
  evaluation_periods  = 5
  comparison_operator = "LessThanThreshold"
  period              = 60
  statistic           = "Average"
  treat_missing_data  = "ignore"

  alarm_actions = var.sns_topic_arns
  ok_actions    = var.sns_topic_arns

  dimensions = {
    ClusterName = data.aws_ecs_cluster.this.cluster_name
    ServiceName = var.service_name
  }

  tags = local.tags
}

resource "aws_cloudwatch_metric_alarm" "ecs_capacity_loss" {
  count = var.enable_alarms && local.service_exists ? 1 : 0

  alarm_name        = "ecs-capacity-loss-${var.service_name}"
  alarm_description = "ECS running task count below desired for ${var.service_name}"

  comparison_operator = "LessThanThreshold"
  threshold           = 0
  evaluation_periods  = 10
  datapoints_to_alarm = 8

  treat_missing_data = "breaching"

  alarm_actions = local.ecs_capacity_loss_topic_arns
  ok_actions    = local.ecs_capacity_loss_topic_arns

  tags = local.tags

  metric_query {
    id          = "running"
    return_data = false

    metric {
      namespace   = "ECS/ContainerInsights"
      metric_name = "RunningTaskCount"
      period      = 60
      stat        = "Average"

      dimensions = {
        ClusterName = var.cluster_name
        ServiceName = var.service_name
      }
    }
  }

  metric_query {
    id          = "desired"
    return_data = false

    metric {
      namespace   = "ECS/ContainerInsights"
      metric_name = "DesiredTaskCount"
      period      = 60
      stat        = "Average"

      dimensions = {
        ClusterName = var.cluster_name
        ServiceName = var.service_name
      }
    }
  }

  metric_query {
    id          = "diff"
    expression  = "running - desired"
    label       = "Running minus Desired"
    return_data = true
  }
}

resource "aws_cloudwatch_metric_alarm" "ecs_high_cpu" {
  count = (
    var.enable_alarms &&
    local.service_exists &&
    var.cpu_alarm_threshold != null
  ) ? 1 : 0

  alarm_name        = "ecs-high-cpu-${var.service_name}"
  alarm_description = "ECS CPU > ${var.cpu_alarm_threshold}% for ${var.service_name} — autoscaling may not be keeping up"

  comparison_operator = "GreaterThanThreshold"
  threshold           = var.cpu_alarm_threshold
  evaluation_periods  = 10
  datapoints_to_alarm = 8
  period              = 60
  statistic           = "Average"
  treat_missing_data  = "notBreaching"

  namespace   = "AWS/ECS"
  metric_name = "CPUUtilization"

  alarm_actions = var.observability_sns_topic_arns

  dimensions = {
    ClusterName = var.cluster_name
    ServiceName = var.service_name
  }

  tags = local.tags
}
