#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

export API_URL="https://pp0bd943w1.execute-api.eu-west-3.amazonaws.com"
export ALB_URL="http://cloud-for-sss-app-alb-1212350462.eu-west-3.elb.amazonaws.com"

echo "=== 1. Serverless API Health (API Gateway + Lambda) ==="
curl -fsS -i "$API_URL/health"
echo -e "\n"

echo "=== 2. Live File Upload (POST /upload -> Private S3 + DynamoDB) ==="
curl -fsS -i -X POST "$API_URL/upload" \
  -F "filename=live-demo.txt" \
  -F "description=Uploaded live during Cloud for SSS presentation" \
  -F "file=@${SCRIPT_DIR}/demo_file.txt"
echo -e "\n"

echo "=== 3. Multi-AZ ALB Load Balancing Across Private EC2 Nodes ==="
for i in 1 2 3 4; do
  curl -fsS "$ALB_URL/health"
  echo ""
done
