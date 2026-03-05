#!/bin/bash
set -euo pipefail

# PVC EBS 암호화 마이그레이션 환경 구성
# Step 1: CSI Snapshot Controller 설치
# Step 2: 암호화 StorageClass 생성
# Step 3: VolumeSnapshotClass 생성

SNAPSHOT_CONTROLLER_VER="v8.2.0"

echo "============================================"
echo "PVC 암호화 마이그레이션 환경 구성"
echo "============================================"
echo ""

# 1. Snapshot CRD 설치
echo "▶ [1/3] Snapshot CRD 설치"
if kubectl get crd volumesnapshots.snapshot.storage.k8s.io &>/dev/null; then
  echo "  ⏭  이미 설치됨"
else
  kubectl apply -f https://raw.githubusercontent.com/kubernetes-csi/external-snapshotter/${SNAPSHOT_CONTROLLER_VER}/client/config/crd/snapshot.storage.k8s.io_volumesnapshotclasses.yaml
  kubectl apply -f https://raw.githubusercontent.com/kubernetes-csi/external-snapshotter/${SNAPSHOT_CONTROLLER_VER}/client/config/crd/snapshot.storage.k8s.io_volumesnapshotcontents.yaml
  kubectl apply -f https://raw.githubusercontent.com/kubernetes-csi/external-snapshotter/${SNAPSHOT_CONTROLLER_VER}/client/config/crd/snapshot.storage.k8s.io_volumesnapshots.yaml
  echo "  ✅ CRD 설치 완료"
fi

# 2. Snapshot Controller 설치
echo ""
echo "▶ [2/3] Snapshot Controller 설치"
if kubectl get pods -n kube-system -l app.kubernetes.io/name=snapshot-controller 2>/dev/null | grep -q Running; then
  echo "  ⏭  이미 실행 중"
else
  kubectl apply -f https://raw.githubusercontent.com/kubernetes-csi/external-snapshotter/${SNAPSHOT_CONTROLLER_VER}/deploy/kubernetes/snapshot-controller/rbac-snapshot-controller.yaml
  kubectl apply -f https://raw.githubusercontent.com/kubernetes-csi/external-snapshotter/${SNAPSHOT_CONTROLLER_VER}/deploy/kubernetes/snapshot-controller/setup-snapshot-controller.yaml
  echo "  ⏳ Controller 시작 대기..."
  kubectl rollout status deployment/snapshot-controller -n kube-system --timeout=60s
  echo "  ✅ Snapshot Controller 설치 완료"
fi

# 3. VolumeSnapshotClass + 암호화 StorageClass 생성
echo ""
echo "▶ [3/3] StorageClass / VolumeSnapshotClass 생성"

kubectl apply -f - <<'EOF'
---
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshotClass
metadata:
  name: ebs-snapshot-class
driver: ebs.csi.aws.com
deletionPolicy: Retain
---
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: gp3-encrypted
provisioner: ebs.csi.aws.com
parameters:
  type: gp3
  encrypted: "true"
volumeBindingMode: WaitForFirstConsumer
reclaimPolicy: Delete
allowVolumeExpansion: true
EOF
echo "  ✅ gp3-encrypted StorageClass 생성"
echo "  ✅ ebs-snapshot-class VolumeSnapshotClass 생성"

# 확인
echo ""
echo "============================================"
echo "설치 확인"
echo "============================================"
echo ""
echo "▶ Snapshot Controller:"
kubectl get pods -n kube-system -l app.kubernetes.io/name=snapshot-controller
echo ""
echo "▶ StorageClass:"
kubectl get sc
echo ""
echo "▶ VolumeSnapshotClass:"
kubectl get volumesnapshotclass
echo ""
echo "============================================"
echo "✅ 환경 구성 완료!"
echo "다음 단계: ./3-migrate-pvc.sh <namespace> <pvc-name>"
echo "============================================"
