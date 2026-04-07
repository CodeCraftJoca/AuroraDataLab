locals {
  project = var.project_name
}

# ---------- S3 buckets ----------
resource "aws_s3_bucket" "landing" {
  bucket = "${local.project}-landing-${random_id.suffix.hex}"
  acl    = "private"
  force_destroy = true
  lifecycle_rule {
    id      = "auto-cleanup"
    enabled = true
    expiration {
      days = 7
    }
  }
}

resource "aws_s3_bucket" "processed" {
  bucket = "${local.project}-processed-${random_id.suffix.hex}"
  acl    = "private"
  force_destroy = true
  lifecycle_rule {
    id      = "auto-cleanup"
    enabled = true
    expiration {
      days = 7
    }
  }
}

# random suffix for unique bucket names
resource "random_id" "suffix" {
  byte_length = 4
}

# ---------- ECR ----------
resource "aws_ecr_repository" "api" {
  name = "${local.project}-api"
}

resource "aws_ecr_repository" "worker" {
  name = "${local.project}-worker"
}

# ---------- SNS & SQS ----------
resource "aws_sns_topic" "ingest" {
  name = "${local.project}-ingest-topic"
}

resource "aws_sqs_queue" "ingest_queue" {
  name                      = "${local.project}-ingest-queue"
  visibility_timeout_seconds = 120
}

resource "aws_sns_topic_subscription" "to_sqs" {
  topic_arn = aws_sns_topic.ingest.arn
  protocol  = "sqs"
  endpoint  = aws_sqs_queue.ingest_queue.arn

  # allow SNS to send to SQS
  depends_on = [aws_sqs_queue_policy.allow_sns]
}

resource "aws_sqs_queue_policy" "allow_sns" {
  queue_url = aws_sqs_queue.ingest_queue.id
  policy    = data.aws_iam_policy_document.sqs_policy.json
}

data "aws_iam_policy_document" "sqs_policy" {
  statement {
    principals {
      type = "Service"
      identifiers = ["sns.amazonaws.com"]
    }
    actions = ["sqs:SendMessage"]
    resources = [aws_sqs_queue.ingest_queue.arn]
    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values   = [aws_sns_topic.ingest.arn]
    }
  }
}

# ---------- IAM role for EC2 instance ----------
data "aws_iam_policy_document" "ec2_assume_role" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "ec2_role" {
  name               = "${local.project}-ec2-role"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume_role.json
}

resource "aws_iam_role_policy" "ec2_policy" {
  name = "${local.project}-ec2-policy"
  role = aws_iam_role.ec2_role.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = [
          "s3:GetObject",
          "s3:PutObject",
          "s3:ListBucket"
        ],
        Effect   = "Allow",
        Resource = [
          aws_s3_bucket.landing.arn,
          "${aws_s3_bucket.landing.arn}/*",
          aws_s3_bucket.processed.arn,
          "${aws_s3_bucket.processed.arn}/*"
        ]
      },
      {
        Action = [
          "sqs:ReceiveMessage",
          "sqs:DeleteMessage",
          "sqs:GetQueueAttributes",
          "sqs:ChangeMessageVisibility"
        ],
        Effect   = "Allow",
        Resource = aws_sqs_queue.ingest_queue.arn
      },
      {
        Action = [
          "ecr:GetAuthorizationToken",
          "ecr:BatchGetImage",
          "ecr:GetDownloadUrlForLayer"
        ],
        Effect   = "Allow",
        Resource = "*"
      },
      {
        Action = [
          "logs:CreateLogGroup",
          "logs:CreateLogStream",
          "logs:PutLogEvents"
        ],
        Effect = "Allow",
        Resource = "*"
      }
    ]
  })
}

resource "aws_iam_instance_profile" "ec2_profile" {
  name = "${local.project}-ec2-profile"
  role = aws_iam_role.ec2_role.name
}

# ---------- Security Group ----------
resource "aws_security_group" "ec2_sg" {
  name        = "${local.project}-sg"
  description = "Allow HTTP for API"
  vpc_id      = data.aws_vpc.default.id

  ingress {
    from_port   = 8080
    to_port     = 8080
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

data "aws_vpc" "default" {
  default = true
}

data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109477"] # Canonical
  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd/ubuntu-focal-20.04-amd64-server-*"]
  }
}

# ---------- EC2 Instance (runs docker and pulls images from ECR) ----------
resource "aws_instance" "app_host" {
  ami                    = data.aws_ami.ubuntu.id
  instance_type          = var.instance_type
  key_name               = var.key_name != "" ? var.key_name : null
  iam_instance_profile   = aws_iam_instance_profile.ec2_profile.name
  vpc_security_group_ids = [aws_security_group.ec2_sg.id]
  user_data              = file("ec2/user-data.sh")
  tags = {
    Name = "${local.project}-host"
  }
}

# ---------- Lambda (S3 -> SNS) ----------
resource "aws_iam_role" "lambda_role" {
  name = "${local.project}-lambda-role"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume.json
}

data "aws_iam_policy_document" "lambda_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role_policy" "lambda_policy" {
  name = "${local.project}-lambda-policy"
  role = aws_iam_role.lambda_role.id
  policy = jsonencode({
    Version = "2012-10-17",
    Statement = [
      {
        Effect = "Allow",
        Action = ["sns:Publish"],
        Resource = aws_sns_topic.ingest.arn
      },
      {
        Effect = "Allow",
        Action = [
          "logs:CreateLogGroup",
          "logs:CreateLogStream",
          "logs:PutLogEvents"
        ],
        Resource = "*"
      }
    ]
  })
}

resource "aws_lambda_function" "s3_to_sns" {
  filename         = "lambda/s3-to-sns.zip"
  function_name    = "${local.project}-s3-to-sns"
  handler          = "index.handler"
  runtime          = "nodejs18.x"
  role             = aws_iam_role.lambda_role.arn
  source_code_hash = filebase64sha256("lambda/s3-to-sns.zip")
  environment {
    variables = {
      SNS_TOPIC_ARN = aws_sns_topic.ingest.arn
    }
  }
}

resource "aws_s3_bucket_notification" "landing_notify" {
  bucket = aws_s3_bucket.landing.id

  lambda_function {
    lambda_function_arn = aws_lambda_function.s3_to_sns.arn
    events              = ["s3:ObjectCreated:*"]
  }

  depends_on = [aws_lambda_permission.allow_s3]
}

resource "aws_lambda_permission" "allow_s3" {
  statement_id  = "AllowExecutionFromS3"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.s3_to_sns.function_name
  principal     = "s3.amazonaws.com"
  source_arn    = aws_s3_bucket.landing.arn
}

# ---------- Glue skeleton (not executed) ----------
resource "aws_glue_catalog_database" "db" {
  name = "${local.project}_db"
}

# ---------- Athena workgroup / output location ----------
resource "aws_s3_bucket" "athena_output" {
  bucket = "${local.project}-athena-results-${random_id.suffix.hex}"
  acl    = "private"
  force_destroy = true
}

resource "aws_athena_database" "athena_db" {
  name   = "${local.project}_athena_db"
  bucket = aws_s3_bucket.athena_output.bucket
}

# ---------- Outputs ----------
output "landing_bucket" {
  value = aws_s3_bucket.landing.bucket
}

output "processed_bucket" {
  value = aws_s3_bucket.processed.bucket
}

output "ec2_public_ip" {
  value = aws_instance.app_host.public_ip
}

output "ecr_api_url" {
  value = aws_ecr_repository.api.repository_url
}

output "ecr_worker_url" {
  value = aws_ecr_repository.worker.repository_url
}