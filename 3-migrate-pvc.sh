#!/bin/bash
set -euo pipefail

# PVC 암호화 마이그레이션 (VolumeSnapshot 방식)
# 사용법: ./3-migrate-pvc.sh <namespace> <pvc-name> [new-storage-class]
#
# 프로세스:
#   1. 앱 스케일다운 (데이터 정합성)
#   2. VolumeSnapshot 생성
#   3. 스냅샷에서 암호화 PVC 복원
#   4. 앱의 PVC 참조를 새 PVC로 교체
#   5. 앱 스케일업
#   6. 검증 후 기존 PVC 정리

NAMESPACE=${1:?"사용법: $0 <namespace> <pvc-name> [storage-class]"}
PVC_NAME=${2:?"사용법: $0 <namespace> <pvc-name> [storage-class]"}
NEW_SC=${3:-gp3-encrypted}
NEW_PVC="${PVC_NAME}-encrypted"
SNAPSHOT_NAME="${PVC_NAME}-snapshot"

echo "============================================"
echo "PVC 암호화 마이그레이션"
echo "============================================"
echo "Namespace:     ${NAMESPACE}"
echo "기존 PVC:      ${PVC_NAME}"
echo "새 PVC:        ${NEW_PVC}"
echo "StorageClass:  ${NEW_SC}"
echo "============================================"
echo ""

# 사전 확인
echo "▶ [0/6] 사전 확인"
PVC_SIZE=$(kubectl get pvc "$PVC_NAME" -n "$NAMESPACE" -o jsonpath='{.spec.resources.requests.storage}')
PVC_ACCESS=$(kubectl get pvc "$PVC_NAME" -n "$NAMESPACE" -o jsonpath='{.spec.accessModes[0]}')
echo "  크기: ${PVC_SIZE} | 접근모드: ${PVC_ACCESS}"

# PVC를 사용하는 워크로드 찾기
# PVC를 사용하는 Deployment/StatefulSet 직접 검색
OWNER=$(kubectl get deploy,statefulset -n "$NAMESPACE" -o json | \
  jq -r --arg pvc "$PVC_NAME" '.items[] | select(.spec.template.spec.volumes[]?.persistentVolumeClaim.claimName==$pvc) | "\(.kind)/\(.metadata.name)"' | head -1)

if [ -z "$OWNER" ]; then
  echo "  ⚠️  PVC를 사용하는 워크로드를 찾을 수 없습니다."
  echo "  수동으로 앱을 중지한 후 다시 실행하세요."
  OWNER_KIND=""
  OWNER_NAME=""
  ORIGINAL_REPLICAS=0
else
  OWNER_KIND=$(echo "$OWNER" | cut -d/ -f1)
  OWNER_NAME=$(echo "$OWNER" | cut -d/ -f2)
  echo "  워크로드: ${OWNER}"
fi
echo ""

# Step 1: 앱 스케일다운
echo "▶ [1/6] 앱 스케일다운 (데이터 정합성 보장)"
if [ -n "$OWNER_NAME" ]; then
  ORIGINAL_REPLICAS=$(kubectl get "$OWNER_KIND" "$OWNER_NAME" -n "$NAMESPACE" -o jsonpath='{.spec.replicas}' 2>/dev/null || echo "1")
  kubectl scale "$OWNER_KIND" "$OWNER_NAME" -n "$NAMESPACE" --replicas=0
  echo "  ⏳ Pod 종료 대기..."
  kubectl wait --for=jsonpath='{.spec.replicas}'=0 "$OWNER_KIND/$OWNER_NAME" -n "$NAMESPACE" --timeout=30s 2>/dev/null
  # Pod가 완전히 사라질 때까지 대기
  while kubectl get pods -n "$NAMESPACE" -l app=pvc-app --no-headers 2>/dev/null | grep -q .; do sleep 2; done
  echo "  ✅ 스케일다운 완료 (기존 replicas: ${ORIGINAL_REPLICAS})"
else
  echo "  ⏭  워크로드 없음, 스킵"
fi
echo ""

# Step 2: VolumeSnapshot 생성
echo "▶ [2/6] VolumeSnapshot 생성"
kubectl apply -f - <<EOF
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshot
metadata:
  name: ${SNAPSHOT_NAME}
  namespace: ${NAMESPACE}
spec:
  volumeSnapshotClassName: ebs-snapshot-class
  source:
    persistentVolumeClaimName: ${PVC_NAME}
EOF

echo "  ⏳ 스냅샷 완료 대기..."
for i in $(seq 1 60); do
  READY=$(kubectl get volumesnapshot "$SNAPSHOT_NAME" -n "$NAMESPACE" -o jsonpath='{.status.readyToUse}' 2>/dev/null || echo "false")
  if [ "$READY" = "true" ]; then
    echo "  ✅ 스냅샷 완료: ${SNAPSHOT_NAME}"
    break
  fi
  sleep 5
done
if [ "$READY" != "true" ]; then
  echo "  ❌ 스냅샷 타임아웃. 상태 확인: kubectl describe volumesnapshot ${SNAPSHOT_NAME} -n ${NAMESPACE}"
  exit 1
fi
echo ""

# Step 3: 암호화 PVC 복원
echo "▶ [3/6] 암호화 PVC 복원"
kubectl apply -f - <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: ${NEW_PVC}
  namespace: ${NAMESPACE}
spec:
  storageClassName: ${NEW_SC}
  dataSource:
    name: ${SNAPSHOT_NAME}
    kind: VolumeSnapshot
    apiGroup: snapshot.storage.k8s.io
  accessModes:
    - ${PVC_ACCESS}
  resources:
    requests:
      storage: ${PVC_SIZE}
EOF
echo "  ✅ 암호화 PVC 생성: ${NEW_PVC}"
echo ""

# Step 4: 워크로드 PVC 참조 교체
echo "▶ [4/6] 워크로드 PVC 참조 교체"
if [ -n "$OWNER_NAME" ] && [ "$OWNER_KIND" = "Deployment" ]; then
  kubectl patch deployment "$OWNER_NAME" -n "$NAMESPACE" --type json \
    -p "[{\"op\":\"replace\",\"path\":\"/spec/template/spec/volumes\",\"value\":$(
      kubectl get deployment "$OWNER_NAME" -n "$NAMESPACE" -o json | \
      jq --arg old "$PVC_NAME" --arg new "$NEW_PVC" \
        '.spec.template.spec.volumes | map(if .persistentVolumeClaim.claimName==$old then .persistentVolumeClaim.claimName=$new else . end)'
    )}]"
  echo "  ✅ Deployment PVC 참조 교체 완료"
elif [ -n "$OWNER_NAME" ] && [ "$OWNER_KIND" = "StatefulSet" ]; then
  echo "  ⚠️  StatefulSet은 PVC 자동 교체가 불가합니다."
  echo "  수동으로 StatefulSet을 삭제 후 재생성하세요:"
  echo "    kubectl get statefulset ${OWNER_NAME} -n ${NAMESPACE} -o yaml > /tmp/sts-backup.yaml"
  echo "    # PVC 이름을 ${NEW_PVC}로 수정 후"
  echo "    kubectl delete statefulset ${OWNER_NAME} -n ${NAMESPACE} --cascade=orphan"
  echo "    kubectl apply -f /tmp/sts-backup.yaml"
else
  echo "  ⚠️  수동으로 PVC 참조를 교체하세요: ${PVC_NAME} → ${NEW_PVC}"
fi
echo ""

# Step 5: 앱 스케일업
echo "▶ [5/6] 앱 스케일업"
if [ -n "$OWNER_NAME" ] && [ "$OWNER_KIND" = "Deployment" ]; then
  kubectl scale deployment "$OWNER_NAME" -n "$NAMESPACE" --replicas="${ORIGINAL_REPLICAS}"
  kubectl rollout status deployment "$OWNER_NAME" -n "$NAMESPACE" --timeout=120s
  echo "  ✅ 앱 복구 완료 (replicas: ${ORIGINAL_REPLICAS})"
else
  echo "  ⏭  수동 스케일업 필요"
fi
echo ""

# Step 6: 검증
echo "▶ [6/6] 검증"
echo "  새 PVC:"
kubectl get pvc "$NEW_PVC" -n "$NAMESPACE"
echo ""
echo "  새 PV 암호화 확인:"
NEW_PV=$(kubectl get pvc "$NEW_PVC" -n "$NAMESPACE" -o jsonpath='{.spec.volumeName}' 2>/dev/null || echo "")
if [ -n "$NEW_PV" ] && [ "$NEW_PV" != "" ]; then
  NEW_VOL_ID=$(kubectl get pv "$NEW_PV" -o jsonpath='{.spec.csi.volumeHandle}' 2>/dev/null || echo "")
  if [ -n "$NEW_VOL_ID" ]; then
    aws ec2 describe-volumes --volume-ids "$NEW_VOL_ID" \
      --query 'Volumes[0].[VolumeId,Encrypted,KmsKeyId]' --output table
  fi
else
  echo "  ⚠️  PV가 아직 바인딩되지 않았습니다 (WaitForFirstConsumer)"
  echo "  앱 Pod가 스케줄된 후 확인하세요."
fi

echo ""
echo "============================================"
echo "✅ 마이그레이션 완료!"
echo ""
echo "정리 (확인 후 수동 실행):"
echo "  kubectl delete pvc ${PVC_NAME} -n ${NAMESPACE}"
echo "  kubectl delete volumesnapshot ${SNAPSHOT_NAME} -n ${NAMESPACE}"
echo "============================================"
