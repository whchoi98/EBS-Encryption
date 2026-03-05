#!/bin/bash
set -euo pipefail

# Step 1: EBS 암호화 전체 현황 점검
# 암호화/비암호화 볼륨 전수 조사, EKS 노드 포함

REGION=${AWS_DEFAULT_REGION:-ap-northeast-2}
EKS_CLUSTER=$(aws eks list-clusters --query 'clusters[0]' --output text 2>/dev/null || echo "")

echo "============================================"
echo "Step 1: EBS 암호화 전체 현황 점검"
echo "============================================"
echo "리전: ${REGION}"
echo ""

# 리전 설정
echo "▶ 리전 기본 EBS 암호화: $(aws ec2 get-ebs-encryption-by-default --query 'EbsEncryptionByDefault' --output text)"
echo "▶ 기본 KMS 키: $(aws ec2 get-ebs-default-kms-key-id --query 'KmsKeyId' --output text)"
echo ""

# 전체 요약
TOTAL=$(aws ec2 describe-volumes --query 'length(Volumes)' --output text)
ENC_COUNT=$(aws ec2 describe-volumes --filters Name=encrypted,Values=true --query 'length(Volumes)' --output text)
UNENC_COUNT=$(aws ec2 describe-volumes --filters Name=encrypted,Values=false --query 'length(Volumes)' --output text)
echo "▶ 전체 볼륨: ${TOTAL}개 (암호화: ${ENC_COUNT}개 / 비암호화: ${UNENC_COUNT}개)"
echo ""

# EKS 클러스터 및 노드 그룹 정보
EKS_INSTANCE_IDS=""
if [ -n "$EKS_CLUSTER" ] && [ "$EKS_CLUSTER" != "None" ]; then
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo "☸ EKS 클러스터 정보"
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo "  Cluster: ${EKS_CLUSTER}"
  echo ""

  NODEGROUPS=$(aws eks list-nodegroups --cluster-name "$EKS_CLUSTER" --query 'nodegroups[]' --output text 2>/dev/null || echo "")
  for NG in $NODEGROUPS; do
    NG_JSON=$(eksctl get nodegroup --cluster "$EKS_CLUSTER" --name "$NG" -o json 2>/dev/null || echo "[]")
    INST_TYPE=$(echo "$NG_JSON" | jq -r '.[0].InstanceType // "-"')
    AMI_TYPE=$(echo "$NG_JSON" | jq -r '.[0].ImageID // "-"')
    DESIRED=$(echo "$NG_JSON" | jq -r '.[0].DesiredCapacity // "-"')
    MIN=$(echo "$NG_JSON" | jq -r '.[0].MinSize // "-"')
    MAX=$(echo "$NG_JSON" | jq -r '.[0].MaxSize // "-"')
    echo "  NodeGroup: ${NG}"
    echo "    Instance Type: ${INST_TYPE} | AMI: ${AMI_TYPE} | Nodes: ${DESIRED} (min ${MIN} / max ${MAX})"
  done
  echo ""

  EKS_INSTANCE_IDS=$(aws ec2 describe-instances \
    --filters "Name=tag:eks:cluster-name,Values=$EKS_CLUSTER" "Name=instance-state-name,Values=running" \
    --query 'Reservations[].Instances[].InstanceId' --output text 2>/dev/null || echo "")
fi

# 전체 볼륨 출력 함수
print_volumes() {
  local filter_val="$1"
  local label="$2"

  local count
  count=$(aws ec2 describe-volumes --filters "Name=encrypted,Values=${filter_val}" --query 'length(Volumes)' --output text)
  if [ "$count" = "0" ]; then
    echo "  없음"
    return
  fi

  printf "  %-24s %-22s %6s %-6s %-24s %-12s %-10s %s\n" \
    "Instance" "Volume" "Size" "Type" "Name" "Device" "KMS" "EKS"
  printf "  %s\n" "$(printf '%.0s-' {1..120})"

  aws ec2 describe-volumes --filters "Name=encrypted,Values=${filter_val}" \
    --output json | jq -r '.Volumes[] |
      [
        (.Attachments[0].InstanceId // "-"),
        .VolumeId,
        (.Size | tostring),
        .VolumeType,
        ((.Tags // []) | map(select(.Key=="Name")) | .[0].Value // "-"),
        (.Attachments[0].Device // "-"),
        (.KmsKeyId // "-" | if . != "-" then split("/")[-1][:8] else . end)
      ] | @tsv' | while IFS=$'\t' read -r IID VID SIZE VTYPE NAME DEV KMS; do
    # null 처리
    [ "$IID" = "null" ] && IID="-"
    [ "$DEV" = "null" ] && DEV="-"
    [ "$NAME" = "null" ] && NAME="-"
    [ "$KMS" = "null" ] && KMS="-" || KMS=$(echo "$KMS" | sed 's|.*key/||' | cut -c1-8)

    # EKS 노드 여부
    IS_EKS="-"
    if [ -n "$EKS_INSTANCE_IDS" ] && echo "$EKS_INSTANCE_IDS" | grep -qw "$IID" 2>/dev/null; then
      IS_EKS="EKS ✓"
    fi

    printf "  %-24s %-22s %4sGB %-6s %-24s %-12s %-10s %s\n" \
      "$IID" "$VID" "$SIZE" "$VTYPE" "$NAME" "$DEV" "$KMS" "$IS_EKS"
  done
}

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "🔐 암호화된 볼륨 (${ENC_COUNT}개)"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
print_volumes "true" "암호화"

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "⚠️  비암호화 볼륨 (${UNENC_COUNT}개)"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
print_volumes "false" "비암호화"

echo ""
echo "============================================"
echo "점검 완료. 다음 단계: ./2-enable-default-encryption.sh"
echo "============================================"
