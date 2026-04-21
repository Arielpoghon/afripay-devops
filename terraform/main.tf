# ─────────────────────────────────────────────────────────────────
# AfriPay AWS Infrastructure — Terraform
#
# This configuration provisions:
#   • VPC with public and private subnets across 2 AZs
#   • ECS Fargate cluster to run the containerized API
#   • RDS PostgreSQL in the private subnet
#   • IAM roles with least-privilege permissions
#   • Secrets Manager for all credentials
#   • Application Load Balancer for external traffic
#
# Usage:
#   terraform init
#   terraform plan -var-file=prod.tfvars
#   terraform apply -var-file=prod.tfvars
#
# Note: No secrets are hardcoded. All sensitive values come from
#       AWS Secrets Manager or Terraform variables passed at runtime.
# ─────────────────────────────────────────────────────────────────

terraform {
  required_version = ">= 1.7"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }

  # Remote state — prevents concurrent applies and keeps state secure.
  # Replace bucket name with your actual S3 bucket.
  backend "s3" {
    bucket         = "afripay-terraform-state"
    key            = "prod/afripay-api/terraform.tfstate"
    region         = "af-south-1"   # Cape Town — closest AWS region to Kenya
    encrypt        = true
    dynamodb_table = "afripay-terraform-locks"
  }
}

provider "aws" {
  region = var.aws_region
}

# ─────────────────────────────────────────────────────────────────
# Variables
# ─────────────────────────────────────────────────────────────────

variable "aws_region" {
  description = "AWS region to deploy into"
  type        = string
  default     = "af-south-1"
}

variable "environment" {
  description = "Deployment environment (staging or production)"
  type        = string
  validation {
    condition     = contains(["staging", "production"], var.environment)
    error_message = "Environment must be staging or production."
  }
}

variable "app_image" {
  description = "Full ECR image URI including tag (e.g. 123456.dkr.ecr.af-south-1.amazonaws.com/afripay/api:sha-abc1234)"
  type        = string
}

variable "db_username" {
  description = "Database master username"
  type        = string
  sensitive   = true
  # Pass this at runtime: terraform apply -var="db_username=xxx"
  # Never put real values in this file or in version control.
}

# ─────────────────────────────────────────────────────────────────
# Networking — VPC with public and private subnets
# ─────────────────────────────────────────────────────────────────

resource "aws_vpc" "main" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name        = "afripay-vpc-${var.environment}"
    Environment = var.environment
    ManagedBy   = "terraform"
  }
}

# Public subnets — used by the load balancer only
resource "aws_subnet" "public" {
  count             = 2
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.0.${count.index}.0/24"
  availability_zone = data.aws_availability_zones.available.names[count.index]

  map_public_ip_on_launch = true  # needed for internet-facing ALB

  tags = {
    Name        = "afripay-public-${count.index}-${var.environment}"
    Environment = var.environment
    Tier        = "public"
  }
}

# Private subnets — ECS tasks and RDS never have public IPs
resource "aws_subnet" "private" {
  count             = 2
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.0.${count.index + 10}.0/24"
  availability_zone = data.aws_availability_zones.available.names[count.index]

  tags = {
    Name        = "afripay-private-${count.index}-${var.environment}"
    Environment = var.environment
    Tier        = "private"
  }
}

data "aws_availability_zones" "available" {
  state = "available"
}

resource "aws_internet_gateway" "main" {
  vpc_id = aws_vpc.main.id
  tags   = { Name = "afripay-igw-${var.environment}" }
}

# NAT Gateway — allows private subnet resources to reach the internet
# (e.g. for ECR image pulls) without being publicly reachable
resource "aws_eip" "nat" {
  domain = "vpc"
}

resource "aws_nat_gateway" "main" {
  allocation_id = aws_eip.nat.id
  subnet_id     = aws_subnet.public[0].id
  tags          = { Name = "afripay-nat-${var.environment}" }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.main.id
  }
}

resource "aws_route_table" "private" {
  vpc_id = aws_vpc.main.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.main.id
  }
}

resource "aws_route_table_association" "public" {
  count          = 2
  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}

resource "aws_route_table_association" "private" {
  count          = 2
  subnet_id      = aws_subnet.private[count.index].id
  route_table_id = aws_route_table.private.id
}

# ─────────────────────────────────────────────────────────────────
# Security Groups
# ─────────────────────────────────────────────────────────────────

# ALB security group — accepts HTTPS from internet
resource "aws_security_group" "alb" {
  name        = "afripay-alb-sg-${var.environment}"
  description = "Load balancer — allows inbound HTTPS from internet"
  vpc_id      = aws_vpc.main.id

  ingress {
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# App security group — only accepts traffic from the ALB
resource "aws_security_group" "app" {
  name        = "afripay-app-sg-${var.environment}"
  description = "ECS tasks — only accepts traffic from the ALB"
  vpc_id      = aws_vpc.main.id

  ingress {
    from_port       = 8080
    to_port         = 8080
    protocol        = "tcp"
    security_groups = [aws_security_group.alb.id]  # only from ALB, not internet
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# DB security group — only accepts traffic from the app
resource "aws_security_group" "db" {
  name        = "afripay-db-sg-${var.environment}"
  description = "RDS — only accepts connections from ECS app tasks"
  vpc_id      = aws_vpc.main.id

  ingress {
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [aws_security_group.app.id]  # only from app, not internet
  }
}

# ─────────────────────────────────────────────────────────────────
# Secrets Manager
# Credentials are stored here and injected into ECS tasks at runtime.
# The application never reads them from disk or env files.
# ─────────────────────────────────────────────────────────────────

resource "aws_secretsmanager_secret" "db_password" {
  name        = "afripay/${var.environment}/db-password"
  description = "RDS master password for AfriPay ${var.environment}"

  # Prevent accidental deletion — important for production databases
  recovery_window_in_days = 7

  tags = { Environment = var.environment }
}

# Actual secret value is set separately (not in Terraform) to avoid
# storing it in tfstate. Use: aws secretsmanager put-secret-value ...
# Or use a separate secrets rotation Lambda.

# ─────────────────────────────────────────────────────────────────
# IAM — Least Privilege
# Each role has exactly the permissions it needs — nothing more.
# ─────────────────────────────────────────────────────────────────

# ECS Task Execution Role — used by ECS to pull images and fetch secrets
resource "aws_iam_role" "ecs_execution" {
  name = "afripay-ecs-execution-${var.environment}"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "ecs_execution_basic" {
  role       = aws_iam_role.ecs_execution.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

# Allow ECS to read only the specific secrets this app needs.
# NO wildcard permissions — each secret is listed explicitly.
resource "aws_iam_role_policy" "ecs_secrets" {
  name = "afripay-read-secrets-${var.environment}"
  role = aws_iam_role.ecs_execution.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = [
        "secretsmanager:GetSecretValue"
      ]
      Resource = [
        aws_secretsmanager_secret.db_password.arn
        # Add additional secret ARNs here as needed
        # Never use "Resource": "*"
      ]
    }]
  })
}

# ECS Task Role — what the running application itself can do
# (separate from execution role — app gets minimal permissions)
resource "aws_iam_role" "ecs_task" {
  name = "afripay-ecs-task-${var.environment}"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
    }]
  })
}

# ─────────────────────────────────────────────────────────────────
# ECR Repository
# ─────────────────────────────────────────────────────────────────

resource "aws_ecr_repository" "api" {
  name                 = "afripay/api"
  image_tag_mutability = "IMMUTABLE"  # prevents overwriting existing tags

  image_scanning_configuration {
    scan_on_push = true  # automatic Trivy-style scan on every push
  }
}

# ─────────────────────────────────────────────────────────────────
# ECS — Fargate Cluster and Service
# Fargate = serverless containers. No EC2 instances to patch.
# ─────────────────────────────────────────────────────────────────

resource "aws_ecs_cluster" "main" {
  name = "afripay-${var.environment}"

  setting {
    name  = "containerInsights"
    value = "enabled"  # enables CloudWatch metrics for the cluster
  }
}

resource "aws_ecs_task_definition" "api" {
  family                   = "afripay-api-${var.environment}"
  network_mode             = "awsvpc"
  requires_compatibilities = ["FARGATE"]
  cpu                      = "256"   # 0.25 vCPU — scale up for salary dates
  memory                   = "512"   # 512MB
  execution_role_arn       = aws_iam_role.ecs_execution.arn
  task_role_arn            = aws_iam_role.ecs_task.arn

  container_definitions = jsonencode([{
    name      = "afripay-api"
    image     = var.app_image
    essential = true

    portMappings = [{
      containerPort = 8080
      protocol      = "tcp"
    }]

    environment = [
      { name = "APP_PORT",    value = "8080" },
      { name = "DB_HOST",     value = aws_db_instance.main.address },
      { name = "DB_PORT",     value = "5432" },
      { name = "DB_NAME",     value = "afripay" }
    ]

    # Secrets injected at runtime from Secrets Manager — never in env files
    secrets = [{
      name      = "DB_PASSWORD"
      valueFrom = aws_secretsmanager_secret.db_password.arn
    }]

    logConfiguration = {
      logDriver = "awslogs"
      options = {
        "awslogs-group"         = "/ecs/afripay-api-${var.environment}"
        "awslogs-region"        = var.aws_region
        "awslogs-stream-prefix" = "ecs"
      }
    }

    healthCheck = {
      command     = ["CMD-SHELL", "wget -qO- http://localhost:8080/health || exit 1"]
      interval    = 30
      timeout     = 5
      retries     = 3
      startPeriod = 10
    }
  }])
}

resource "aws_ecs_service" "api" {
  name            = "afripay-api-${var.environment}"
  cluster         = aws_ecs_cluster.main.id
  task_definition = aws_ecs_task_definition.api.arn
  desired_count   = 2  # minimum 2 tasks for high availability
  launch_type     = "FARGATE"

  network_configuration {
    subnets          = aws_subnet.private[*].id
    security_groups  = [aws_security_group.app.id]
    assign_public_ip = false  # private subnet — no public IP
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.api.arn
    container_name   = "afripay-api"
    container_port   = 8080
  }

  # Rolling deployment — ECS keeps old tasks alive until new ones are healthy
  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200

  depends_on = [aws_lb_listener.https]
}

# Auto-scaling for salary date spikes (Kenya, Q4: 25th-31st each month)
resource "aws_appautoscaling_target" "ecs" {
  max_capacity       = 10
  min_capacity       = 2
  resource_id        = "service/${aws_ecs_cluster.main.name}/${aws_ecs_service.api.name}"
  scalable_dimension = "ecs:service:DesiredCount"
  service_namespace  = "ecs"
}

resource "aws_appautoscaling_policy" "cpu" {
  name               = "afripay-cpu-scaling-${var.environment}"
  policy_type        = "TargetTrackingScaling"
  resource_id        = aws_appautoscaling_target.ecs.resource_id
  scalable_dimension = aws_appautoscaling_target.ecs.scalable_dimension
  service_namespace  = aws_appautoscaling_target.ecs.service_namespace

  target_tracking_scaling_policy_configuration {
    target_value = 60.0  # scale out when CPU > 60%
    predefined_metric_specification {
      predefined_metric_type = "ECSServiceAverageCPUUtilization"
    }
    scale_in_cooldown  = 300   # wait 5 min before scaling back in
    scale_out_cooldown = 60    # scale out quickly when under pressure
  }
}

# ─────────────────────────────────────────────────────────────────
# Application Load Balancer
# ─────────────────────────────────────────────────────────────────

resource "aws_lb" "main" {
  name               = "afripay-alb-${var.environment}"
  internal           = false
  load_balancer_type = "application"
  security_groups    = [aws_security_group.alb.id]
  subnets            = aws_subnet.public[*].id
}

resource "aws_lb_target_group" "api" {
  name        = "afripay-api-tg-${var.environment}"
  port        = 8080
  protocol    = "HTTP"
  vpc_id      = aws_vpc.main.id
  target_type = "ip"  # required for Fargate

  health_check {
    path                = "/health"
    interval            = 30
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }
}

resource "aws_lb_listener" "https" {
  load_balancer_arn = aws_lb.main.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = "arn:aws:acm:${var.aws_region}:ACCOUNT_ID:certificate/PLACEHOLDER"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.api.arn
  }
}

# ─────────────────────────────────────────────────────────────────
# RDS PostgreSQL — Private Subnet
# ─────────────────────────────────────────────────────────────────

resource "aws_db_subnet_group" "main" {
  name       = "afripay-db-subnet-${var.environment}"
  subnet_ids = aws_subnet.private[*].id
}

resource "aws_db_instance" "main" {
  identifier        = "afripay-db-${var.environment}"
  engine            = "postgres"
  engine_version    = "16"
  instance_class    = "db.t3.micro"  # cost-proportional for low transaction values
  allocated_storage = 20
  storage_encrypted = true  # encryption at rest — required for fintech compliance

  db_name  = "afripay"
  username = var.db_username
  # Password is managed by Secrets Manager — not set here
  manage_master_user_password = true

  db_subnet_group_name   = aws_db_subnet_group.main.name
  vpc_security_group_ids = [aws_security_group.db.id]

  publicly_accessible = false  # never publicly accessible
  skip_final_snapshot = false
  final_snapshot_identifier = "afripay-db-${var.environment}-final"

  backup_retention_period = 7   # 7 days of automated backups
  backup_window           = "02:00-03:00"  # 2-3am UTC (off-peak for EAT)
  maintenance_window      = "sun:03:00-sun:04:00"

  # Enable deletion protection in production
  deletion_protection = var.environment == "production" ? true : false

  tags = { Environment = var.environment }
}

# ─────────────────────────────────────────────────────────────────
# CloudWatch Log Group
# ─────────────────────────────────────────────────────────────────

resource "aws_cloudwatch_log_group" "ecs" {
  name              = "/ecs/afripay-api-${var.environment}"
  retention_in_days = 30  # compliance: keep logs 30 days minimum
}

# ─────────────────────────────────────────────────────────────────
# Outputs
# ─────────────────────────────────────────────────────────────────

output "alb_dns_name" {
  description = "DNS name of the load balancer"
  value       = aws_lb.main.dns_name
}

output "ecr_repository_url" {
  description = "ECR repository URL for pushing images"
  value       = aws_ecr_repository.api.repository_url
}

output "db_endpoint" {
  description = "RDS endpoint (used in ECS task env vars)"
  value       = aws_db_instance.main.address
  sensitive   = true
}
