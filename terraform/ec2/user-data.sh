#!/bin/bash
set -e

# atualiza, instala docker e jq
apt-get update
apt-get install -y docker.io awscli jq

# configura docker para iniciar
systemctl enable docker
systemctl start docker

# login no ECR (usa role da instancia)
REGION="${AWS_REGION:-us-east-1}"
ACCOUNT_ID=$(curl -s http://169.254.169.254/latest/dynamic/instance-identity/document | jq -r .accountId)
aws ecr get-login-password --region $REGION | docker login --username AWS --password-stdin $ACCOUNT_ID.dkr.ecr.$REGION.amazonaws.com

# puxa as imagens (se existirem)
docker pull $ACCOUNT_ID.dkr.ecr.$REGION.amazonaws.com/auroradatalab-api:latest || true
docker pull $ACCOUNT_ID.dkr.ecr.$REGION.amazonaws.com/auroradatalab-worker:latest || true

# roda containers (simples usando restart unless-stopped)
docker run -d --name api -p 8080:80 \
  -e AWS_REGION=$REGION \
  -e BUCKET_LANDING="${LOCAL_LANDING_BUCKET}" \
  $ACCOUNT_ID.dkr.ecr.$REGION.amazonaws.com/auroradatalab-api:latest || true

docker run -d --name worker \
  -e AWS_REGION=$REGION \
  -e SQS_URL="${LOCAL_SQS_URL}" \
  -e BUCKET_LANDING="${LOCAL_LANDING_BUCKET}" \
  -e BUCKET_PROCESSED="${LOCAL_PROCESSED_BUCKET}" \
  $ACCOUNT_ID.dkr.ecr.$REGION.amazonaws.com/auroradatalab-worker:latest || true