# EBS 암호화 마이그레이션 가이드

운영 중인 AWS 환경의 EBS 볼륨을 서비스 중단 없이(또는 최소 다운타임으로) 암호화 전환하는 자동화 도구 모음입니다.

## 목차

1. [개요](#1-개요)
2. [사전 요구사항](#2-사전-요구사항)
3. [도구 구성](#3-도구-구성)
4. [실행 가이드](#4-실행-가이드)
5. [랩 환경 구성](#5-랩-환경-구성)
6. [영향도 분석](#6-영향도-분석)
7. [문제 해결](#7-문제-해결)
8. [정리](#8-정리)

## 1. 개요

### 1.1 핵심 제약사항

- **기존 비암호화 EBS 볼륨은 직접 암호화할 수 없음**
- 스냅샷 → 암호화 복사 → 새 볼륨 생성 과정이 필수
- 리전 기본 암호화 활성화는 **신규 볼륨에만** 적용 (기존 볼륨 영향 없음)

### 1.2 대상별 전환 방법

| 대상 | 방법 | 다운타임 |
|------|------|---------|
| 신규 EBS 볼륨 | 리전 기본 암호화 활성화 | 없음 |
| EKS 노드 (루트 볼륨) | Launch Template 변경 + 노드 롤링 업데이트 | 없음 |
| EKS PVC (데이터 볼륨) | VolumeSnapshot → 암호화 PVC 복원 | ~1-2분 |
| 일반 EC2 (루트 볼륨) | AMI 복사 암호화 또는 스냅샷 방식 | 수초~수분 |

### 1.3 아키텍처

```
┌──────────────────────────────────────────────────────┐
│  Step 1: 현황 점검 (1-check-ebs-status.py)            │
│  → 전체 볼륨 스캔 (암호화/비암호화/EKS 노드 식별)       │
└────────────────────────┬─────────────────────────────┘
                         ▼
┌──────────────────────────────────────────────────────┐
│  Step 2: Snapshot Controller 설치                     │
│  (2-setup-snapshot-controller.sh)                     │
│  → CRD + Controller + 암호화 StorageClass              │
└────────────────────────┬─────────────────────────────┘
                         ▼
┌──────────────────────────────────────────────────────┐
│  Step 3: PVC 마이그레이션 (3-migrate-pvc.sh)           │
│  → 스냅샷 → 암호화 PVC 복원 → Deployment 자동 교체     │
└──────────────────────────────────────────────────────┘
```

## 2. 사전 요구사항

- AWS CLI 구성 완료
- EKS 클러스터 접근 가능 (kubectl)
- EBS CSI Driver 설치됨
- Python 3.12 + boto3 (`python3.12 -m pip install boto3`)
- jq 설치
- 필요 IAM 권한: EC2 (볼륨/스냅샷), KMS, EKS

## 3. 도구 구성

```
~/EBS-encryption/
├── 1-check-ebs-status.py            # Step 1: EBS 암호화 현황 점검 (Python)
├── 1-check-ebs-status.sh            # Step 1: EBS 암호화 현황 점검 (Shell)
├── 2-setup-snapshot-controller.sh   # Step 2: CSI Snapshot Controller 설치
├── 3-migrate-pvc.sh                 # Step 3: PVC 암호화 마이그레이션
└── README.md
```

| 파일 | 용도 | 비고 |
|------|------|------|
| `1-check-ebs-status.py` | 전체 EBS 볼륨 암호화 현황 스캔 | 6,000+ 볼륨 대규모 환경 권장 |
| `1-check-ebs-status.sh` | 전체 EBS 볼륨 암호화 현황 스캔 | 소규모 환경 (수백 개 이하) |
| `2-setup-snapshot-controller.sh` | Snapshot CRD + Controller + StorageClass 설치 | 클러스터당 1회 실행 |
| `3-migrate-pvc.sh` | PVC 단위 암호화 마이그레이션 | PVC별 반복 실행 |

## 4. 실행 가이드

### 4.1 Step 1: EBS 암호화 현황 점검

```bash
# Python 버전 (대규모 환경 권장, API 최소 호출)
python3.12 1-check-ebs-status.py

# Shell 버전 (소규모 환경)
./1-check-ebs-status.sh
```

출력 내용:
- 리전 기본 EBS 암호화 설정
- EKS 클러스터 / 노드 그룹 정보 (EC2 Name 태그 기반, eksctl 불필요)
- 암호화된 볼륨 목록 (EKS 노드 표시)
- 비암호화 볼륨 목록

```
▶ 전체 볼륨: 37개 (암호화: 11개 / 비암호화: 26개)

☸ EKS 클러스터 정보
  Cluster: eksworkshop
  Node Group: eksworkshop-managed-backend-workloads-Node
    Instance Type: t4g.xlarge | Nodes: 8개

🔐 암호화된 볼륨 (11개)
  i-0e7e557af65f3c013  vol-0215ea118be1b7ec3  50GB gp3  /dev/xvda  0068e58b  EKS ✓

⚠️  비암호화 볼륨 (26개)
  i-0cd91d3da3d4ef367  vol-038085c5ac010a8ad  20GB gp3  /dev/xvda  -         -
```

### 4.2 Step 2: CSI Snapshot Controller 설치

```bash
./2-setup-snapshot-controller.sh
```

설치되는 구성요소:
- Snapshot CRD 3종 (`VolumeSnapshot`, `VolumeSnapshotContent`, `VolumeSnapshotClass`)
- Snapshot Controller (kube-system, 2 replicas)
- `gp3-encrypted` StorageClass (ebs.csi.aws.com, gp3, 암호화, 볼륨 확장 가능)
- `ebs-snapshot-class` VolumeSnapshotClass (Retain 정책)

### 4.3 Step 3: PVC 암호화 마이그레이션

```bash
./3-migrate-pvc.sh <namespace> <pvc-name> [storage-class]

# 예시
./3-migrate-pvc.sh pvc-lab lab-data
./3-migrate-pvc.sh my-app my-data gp3-encrypted-custom
```

자동 수행 단계:
```
[0/6] 사전 확인     PVC 크기, 접근모드, 워크로드(Deployment/StatefulSet) 자동 감지
[1/6] 스케일다운    Deployment replicas=0, Pod 종료 대기
[2/6] 스냅샷 생성   VolumeSnapshot 생성 + readyToUse 대기
[3/6] PVC 복원      스냅샷에서 암호화 PVC 생성 (gp3-encrypted)
[4/6] PVC 교체      Deployment volumes JSON Patch 자동 적용
[5/6] 스케일업      replicas 복원 + rollout 대기
[6/6] 검증          새 EBS 볼륨 암호화 상태 + KMS 키 확인
```

> 주의: StatefulSet은 PVC 자동 교체 불가. 스크립트가 수동 교체 가이드를 출력합니다.

> 주의: CSI Provisioner 필수. `kubernetes.io/aws-ebs` (in-tree)로 생성된 PVC는 CSI 스냅샷 불가. `ebs.csi.aws.com` StorageClass 필요.

## 5. 랩 환경 구성

### 5.1 테스트용 노드 그룹 생성

```yaml
# lab-nodegroups.yaml
apiVersion: eksctl.io/v1alpha5
kind: ClusterConfig
metadata:
  name: eksworkshop
  region: ap-northeast-2
managedNodeGroups:
  - name: lab-unencrypted
    instanceType: t4g.medium
    desiredCapacity: 2
    volumeSize: 20
    volumeEncrypted: false
    privateNetworking: true
    labels:
      role: lab-unencrypted
  - name: lab-encrypted
    instanceType: t4g.medium
    desiredCapacity: 2
    volumeSize: 20
    volumeEncrypted: true
    privateNetworking: true
    labels:
      role: lab-encrypted
```

```bash
eksctl create nodegroup --config-file=lab-nodegroups.yaml
```

### 5.2 CSI 기반 비암호화 StorageClass 생성

```bash
kubectl apply -f - <<EOF
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: gp2-csi
provisioner: ebs.csi.aws.com
parameters:
  type: gp2
volumeBindingMode: WaitForFirstConsumer
EOF
```

### 5.3 테스트 앱 배포

```bash
kubectl apply -f - <<'EOF'
apiVersion: v1
kind: Namespace
metadata:
  name: pvc-lab
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: lab-data
  namespace: pvc-lab
spec:
  storageClassName: gp2-csi
  accessModes: [ReadWriteOnce]
  resources:
    requests:
      storage: 10Gi
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: pvc-app
  namespace: pvc-lab
spec:
  replicas: 1
  selector:
    matchLabels:
      app: pvc-app
  template:
    metadata:
      labels:
        app: pvc-app
    spec:
      nodeSelector:
        role: lab-unencrypted
      containers:
        - name: app
          image: amazonlinux:2
          command: ["sh", "-c"]
          args:
            - |
              for i in $(seq 1 100); do echo "record-$i: $(date)" >> /data/records.txt; done
              echo "Generated 100 records" > /data/status.txt
              sleep infinity
          volumeMounts:
            - name: data
              mountPath: /data
      volumes:
        - name: data
          persistentVolumeClaim:
            claimName: lab-data
EOF
```

### 5.4 랩 실행

```bash
# Step 1: 현황 점검
python3.12 1-check-ebs-status.py

# Step 2: Snapshot Controller 설치
./2-setup-snapshot-controller.sh

# Step 3: PVC 마이그레이션
./3-migrate-pvc.sh pvc-lab lab-data

# 결과 확인
kubectl get pvc -n pvc-lab
POD=$(kubectl get pods -n pvc-lab -l app=pvc-app -o jsonpath='{.items[0].metadata.name}')
kubectl exec $POD -n pvc-lab -- wc -l /data/records.txt
```

## 6. 영향도 분석

실제 테스트 결과 (10GB PVC 기준):

| 항목 | Before | After |
|------|--------|-------|
| PVC | lab-data (gp2-csi) | lab-data-encrypted (gp3-encrypted) |
| EBS 암호화 | False | True |
| 볼륨 타입 | gp2 | gp3 |
| KMS 키 | - | arn:aws:kms:...:key/0068e58b... |
| 데이터 무결성 | 100 records | 100 records (검증 완료) |
| 총 소요 시간 | - | 약 122초 |
| 앱 다운타임 | - | ~60-90초 |
| 수동 개입 | - | 0회 (완전 자동) |

### 6.1 다운타임 구간 상세

```
[0s]    스케일다운 시작
[~10s]  Pod 종료 완료
[~70s]  스냅샷 생성 완료        ← 볼륨 크기에 비례
[~72s]  암호화 PVC 생성
[~75s]  Deployment PVC 교체
[~120s] 새 Pod Running          ← 이미지 풀 + 볼륨 attach
```

### 6.2 VolumeSnapshot 방식의 효과

| 항목 | 데이터 복사 (cp) 방식 | VolumeSnapshot 방식 |
|------|---------------------|-------------------|
| 다운타임 | 볼륨 크기에 비례 (100GB → 수십분) | 볼륨 크기 무관 (~1-2분) |
| 데이터 정합성 | 복사 중 쓰기 시 불일치 가능 | 스냅샷 시점 일관성 보장 |
| 롤백 | 기존 PVC 수동 보관 필요 | 스냅샷에서 즉시 복원 |
| 추가 리소스 | 임시 Pod 필요 | 불필요 |
| 볼륨 타입 전환 | 별도 작업 | 동시 가능 (gp2→gp3 등) |

Snapshot Controller 설치 후 암호화 외에도 백업/복원, 클론, DR에 활용 가능합니다.

## 7. 문제 해결

### 7.1 "cannot find CSI PersistentVolumeSource"

PVC가 in-tree provisioner (`kubernetes.io/aws-ebs`)로 생성됨. CSI 기반 StorageClass(`ebs.csi.aws.com`)로 PVC를 재생성해야 합니다.

### 7.2 PV가 Pending 상태

`WaitForFirstConsumer` 모드에서 정상 동작. Pod가 스케줄되면 자동 바인딩됩니다.

### 7.3 워크로드 자동 감지 실패

```bash
kubectl get deploy,statefulset -n <namespace> -o json | \
  jq -r --arg pvc "<pvc-name>" \
  '.items[] | select(.spec.template.spec.volumes[]?.persistentVolumeClaim.claimName==$pvc) | "\(.kind)/\(.metadata.name)"'
```

## 8. 정리

### 8.1 랩 환경 정리

```bash
kubectl delete namespace pvc-lab
eksctl delete nodegroup --cluster eksworkshop --name lab-unencrypted
eksctl delete nodegroup --cluster eksworkshop --name lab-encrypted
```

### 8.2 마이그레이션 후 정리

```bash
# 데이터 확인 후 기존 PVC 삭제
kubectl delete pvc <old-pvc> -n <namespace>
kubectl delete volumesnapshot <snapshot> -n <namespace>
```

## 주의사항

- **StatefulSet PVC**: 자동 교체 불가. StatefulSet 삭제 후 재생성 필요
- **in-tree provisioner**: CSI 스냅샷 불가. CSI StorageClass로 재생성 필요
- **KMS 키 권한**: 다른 계정의 KMS 키 사용 시 `kms:CreateGrant` 권한 필요
- **대용량 볼륨**: 스냅샷 시간 증가. 유지보수 윈도우 계획 필요
- **EBS 암호화 비용**: 추가 비용 없음
