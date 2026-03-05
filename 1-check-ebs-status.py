#!/usr/bin/env python3.12
"""
Step 1: EBS 암호화 전체 현황 점검
6,000+ 볼륨 대규모 환경 대응 (API 최소 호출, 메모리 내 처리)
"""

import boto3
import os
from collections import defaultdict

REGION = os.environ.get("AWS_DEFAULT_REGION", "ap-northeast-2")
ec2 = boto3.client("ec2", region_name=REGION)
eks = boto3.client("eks", region_name=REGION)


def get_all_volumes():
    """전체 볼륨 1회 조회 (paginator 자동 페이징)"""
    volumes = []
    paginator = ec2.get_paginator("describe_volumes")
    for page in paginator.paginate():
        volumes.extend(page["Volumes"])
    return volumes


def get_eks_info():
    """EKS 클러스터 정보 + 노드 인스턴스 수집 (EC2 Name 태그 기반, eksctl 불필요)"""
    clusters = eks.list_clusters().get("clusters", [])
    if not clusters:
        return [], set()

    eks_info = []
    eks_instance_ids = set()

    for cluster_name in clusters:
        # 노드 인스턴스 수집 (eks:cluster-name 태그 기반)
        nodes = []
        paginator = ec2.get_paginator("describe_instances")
        for page in paginator.paginate(
            Filters=[
                {"Name": "tag:eks:cluster-name", "Values": [cluster_name]},
                {"Name": "instance-state-name", "Values": ["running"]},
            ]
        ):
            for r in page["Reservations"]:
                for i in r["Instances"]:
                    eks_instance_ids.add(i["InstanceId"])
                    nodes.append({
                        "id": i["InstanceId"],
                        "type": i["InstanceType"],
                        "name": get_tag(i.get("Tags"), "Name"),
                    })

        # 인스턴스 이름별 그룹핑 (노드 그룹 대체)
        groups = defaultdict(list)
        for n in nodes:
            groups[n["name"]].append(n)

        for group_name, members in groups.items():
            types = set(m["type"] for m in members)
            eks_info.append({
                "cluster": cluster_name,
                "group_name": group_name,
                "instance_types": list(types),
                "count": len(members),
            })

    return eks_info, eks_instance_ids

    return eks_info, eks_instance_ids


def get_tag(tags, key):
    return next((t["Value"] for t in (tags or []) if t["Key"] == key), "-")


def short_kms(kms_id):
    if not kms_id:
        return "-"
    return kms_id.split("/")[-1][:8]


def print_volumes(vols, eks_ids):
    if not vols:
        print("  없음")
        return

    header = f"  {'Instance':<24} {'Volume':<24} {'Size':>6} {'Type':<6} {'Name':<30} {'Device':<12} {'KMS':<10} EKS"
    print(header)
    print(f"  {'-'*130}")

    for v in vols:
        att = v["Attachments"][0] if v["Attachments"] else {}
        iid = att.get("InstanceId", "-")
        is_eks = "EKS ✓" if iid in eks_ids else "-"
        name = get_tag(v.get("Tags"), "Name")
        if len(name) > 28:
            name = name[:28] + ".."

        print(
            f"  {iid:<24} {v['VolumeId']:<24} {v['Size']:>4}GB {v['VolumeType']:<6} "
            f"{name:<30} {att.get('Device', '-'):<12} {short_kms(v.get('KmsKeyId')):<10} {is_eks}"
        )


def main():
    print("============================================")
    print("Step 1: EBS 암호화 전체 현황 점검")
    print("============================================")
    print(f"리전: {REGION}")
    print()

    # 리전 설정
    enc_default = ec2.get_ebs_encryption_by_default()["EbsEncryptionByDefault"]
    default_kms = ec2.get_ebs_default_kms_key_id()["KmsKeyId"]
    print(f"▶ 리전 기본 EBS 암호화: {enc_default}")
    print(f"▶ 기본 KMS 키: {default_kms}")
    print()

    # 전체 볼륨 1회 조회
    print("▶ 볼륨 수집 중...", end=" ", flush=True)
    all_volumes = get_all_volumes()
    encrypted = [v for v in all_volumes if v["Encrypted"]]
    unencrypted = [v for v in all_volumes if not v["Encrypted"]]
    print(f"완료! 총 {len(all_volumes)}개")
    print(f"  암호화: {len(encrypted)}개 / 비암호화: {len(unencrypted)}개")
    print()

    # EKS 정보
    eks_info, eks_ids = get_eks_info()
    if eks_info:
        print("━" * 44)
        print("☸ EKS 클러스터 정보")
        print("━" * 44)
        for info in eks_info:
            print(f"  Cluster: {info['cluster']}")
            types = ", ".join(info["instance_types"]) if info["instance_types"] else "-"
            print(f"  Node Group: {info['group_name']}")
            print(f"    Instance Type: {types} | Nodes: {info['count']}개")
            print()

    # 암호화 볼륨
    print("━" * 44)
    print(f"🔐 암호화된 볼륨 ({len(encrypted)}개)")
    print("━" * 44)
    print_volumes(encrypted, eks_ids)

    # 비암호화 볼륨
    print()
    print("━" * 44)
    print(f"⚠️  비암호화 볼륨 ({len(unencrypted)}개)")
    print("━" * 44)
    print_volumes(unencrypted, eks_ids)

    # 요약
    print()
    print("============================================")
    print("점검 완료. 다음 단계: ./2-enable-default-encryption.sh")
    print("============================================")


if __name__ == "__main__":
    main()
