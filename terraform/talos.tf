resource "talos_machine_secrets" "this" {
  talos_version = var.talos_version
}

locals {
  small_workers = toset(["worker-1", "worker-2"])

  # Pod の hostUsers: false（入れ子 user namespace）を使う workload を置く worker。Talos 既定 (KSPP) の user.max_user_namespaces=0 を引き上げる。
  userns_workers = toset(["toliworker-1", "toliworker-2", "toliworker-3"])

  # Talos v1.12 は machine.sysctls で指定する（v1.14 以降は SysctlConfig）。machine.sysctls は再起動なしで適用できる。
  # net.core.fb_tunnels_only_for_init_net=1: ipip/sit/ip6_tunnel が載っている node では、新しい netns (bwrap の --unshare-net を含む) に
  # fallback tunnel (tunl0/sit0/ip6tnl0) が付く。evorch の SDK bridge は netns に lo 以外の interface があると起動を拒否するため、
  # init netns 以外には作らせない（効くのは新しく作る netns だけ。既存 Pod の netns は変わらない）。
  userns_sysctl_patch = yamlencode({
    machine = {
      sysctls = {
        "user.max_user_namespaces"              = "11255"
        "net.core.fb_tunnels_only_for_init_net" = "1"
      }
    }
  })

  # Talos は systemReserved/evictionHard の map を置換するため既定値 (worker 既定: cpu 50m/mem 384Mi/pid 100/ephemeral 256Mi) を全て明示する。2026-09-05 の kubepods cgroup 圧迫 OOM 対策。
  small_worker_kubelet_patch = yamlencode({
    machine = {
      kubelet = {
        extraConfig = {
          systemReserved = {
            cpu                 = "50m"
            memory              = "512Mi"
            pid                 = "100"
            "ephemeral-storage" = "256Mi"
          }
          evictionHard = {
            "memory.available"   = "300Mi"
            "nodefs.available"   = "10%"
            "nodefs.inodesFree"  = "5%"
            "imagefs.available"  = "15%"
            "imagefs.inodesFree" = "5%"
          }
        }
      }
    }
  })

  # 共通config patches
  common_patches = [
    # Longhorn用カーネルモジュール自動ロード
    yamlencode({
      machine = {
        kernel = {
          modules = [
            { name = "iscsi_tcp" },
            { name = "dm_thin_pool" },
          ]
        }
      }
    }),
    # DNSネームサーバー設定（静的IP使用のため明示的に指定）
    # kubeletノードIPをLANに制限（Tailscale IP使用を防止）
    yamlencode({
      machine = {
        network = {
          nameservers = ["1.1.1.1"]
        }
        kubelet = {
          nodeIP = {
            validSubnets = ["192.168.10.0/24"]
          }
        }
      }
    }),
    <<-EOT
    apiVersion: v1alpha1
    kind: ExtensionServiceConfig
    name: tailscale
    environment:
      - TS_AUTHKEY=${tailscale_tailnet_key.nodes.key}
    EOT
    ,
    # カーネルログを各ノードのalloy（hostNetwork DaemonSet）へTCP転送
    # 2026-07-28のLonghorn一斉I/Oエラーが3日間検知できなかった教訓から、
    # FS/ブロックデバイス系カーネルエラーをLoki+Prometheus経由でアラート化する
    <<-EOT
    apiVersion: v1alpha1
    kind: KmsgLogConfig
    name: alloy
    url: tcp://127.0.0.1:12346
    EOT
    ,
    # Talosサービスログ（machined等）も同じalloyエンドポイントへ転送
    yamlencode({
      machine = {
        logging = {
          destinations = [
            {
              endpoint = "tcp://127.0.0.1:12346"
              format   = "json_lines"
            }
          ]
        }
      }
    }),
  ]
}

# Control Plane machine config
data "talos_machine_configuration" "controlplane" {
  for_each = var.control_planes

  cluster_name       = var.cluster_name
  cluster_endpoint   = "https://${var.cluster_endpoint}:6443"
  machine_type       = "controlplane"
  machine_secrets    = talos_machine_secrets.this.machine_secrets
  talos_version      = var.talos_version
  kubernetes_version = var.kubernetes_version

  config_patches = concat(local.common_patches, [
    # CPでワークロード実行を許可 + etcdをLANサブネットに制限
    # デフォルトCNI(Flannel)無効化 → Cilium(Flux CDでデプロイ)に移行
    # kube-proxy無効化 → CiliumのeBPFで代替
    yamlencode({
      cluster = {
        allowSchedulingOnControlPlanes = true
        etcd = {
          advertisedSubnets = ["192.168.10.0/24"]
        }
        network = {
          cni = {
            name = "none"
          }
        }
        proxy = {
          disabled = true
        }
      }
    }),
    # 静的ネットワークインターフェース設定（cloud-initではなくmachine configで管理）
    yamlencode({
      machine = {
        network = {
          interfaces = [{
            interface = "eth0"
            addresses = ["${each.value.ip}/24"]
            # metric 512: platform/cloud-init route (1024) より優先させる
            routes = [{
              network = "0.0.0.0/0"
              gateway = var.gateway
              metric  = 512
            }]
          }]
        }
      }
    }),
  ])
}

# Worker machine config
data "talos_machine_configuration" "worker" {
  for_each = var.workers

  cluster_name       = var.cluster_name
  cluster_endpoint   = "https://${var.cluster_endpoint}:6443"
  machine_type       = "worker"
  machine_secrets    = talos_machine_secrets.this.machine_secrets
  talos_version      = var.talos_version
  kubernetes_version = var.kubernetes_version

  config_patches = concat(local.common_patches, [
    # zswap（メモリの20%を圧縮キャッシュとして使用）
    <<-EOT
    apiVersion: v1alpha1
    kind: ZswapConfig
    maxPoolPercent: 20
    EOT
    ,
    yamlencode({
      machine = {
        network = {
          interfaces = [{
            interface = "eth0"
            addresses = ["${each.value.ip}/24"]
            # metric 512: platform/cloud-init route (1024) より優先させる
            routes = [{
              network = "0.0.0.0/0"
              gateway = var.gateway
              metric  = 512
            }]
          }]
        }
      }
    }),
    ],
    contains(local.small_workers, each.key) ? [local.small_worker_kubelet_patch] : [],
    contains(local.userns_workers, each.key) ? [local.userns_sysctl_patch] : [],
    # extra_disks がある worker (toliworker-*) のみ：sdb を /var/lib/longhorn にマウントし Longhornデータを専用SSDへ
    # 前提: vms.tf で root=scsi0、extra_disks は scsi1 から付けるため現行構成では Talos 上で /dev/sdb が追加SSDになる
    # 制約: 今は extra_disks の1本目だけを Longhorn に割り当てる。2本以上を扱う場合はこの patch を一般化すること
    # 復旧手順: 再作成や SSD 再初期化後に Longhorn が DiskFilesystemChanged を出した場合は docs/longhorn-toliworker-runbook.md を参照
    length(each.value.extra_disks) > 0 ? [
      yamlencode({
        machine = {
          disks = [
            {
              device = "/dev/sdb"
              partitions = [
                {
                  mountpoint = "/var/lib/longhorn"
                }
              ]
            }
          ]
        }
      })
    ] : []
  )
}

# VMへconfig適用
resource "talos_machine_configuration_apply" "controlplane" {
  for_each = var.control_planes

  client_configuration        = talos_machine_secrets.this.client_configuration
  machine_configuration_input = data.talos_machine_configuration.controlplane[each.key].machine_configuration
  node                        = each.value.ip

  depends_on = [proxmox_virtual_environment_vm.talos_node, tailscale_tailnet_key.nodes]

  lifecycle {
    # VM 再作成・変更時に machine config を再適用する
    replace_triggered_by = [proxmox_virtual_environment_vm.talos_node[each.key]]
  }
}

resource "talos_machine_configuration_apply" "worker" {
  for_each = var.workers

  client_configuration        = talos_machine_secrets.this.client_configuration
  machine_configuration_input = data.talos_machine_configuration.worker[each.key].machine_configuration
  node                        = each.value.ip

  depends_on = [proxmox_virtual_environment_vm.talos_node, tailscale_tailnet_key.nodes]

  lifecycle {
    # VM 再作成・変更時に machine config を再適用する
    replace_triggered_by = [proxmox_virtual_environment_vm.talos_node[each.key]]
  }
}

# 最初のCPでブートストラップ
resource "talos_machine_bootstrap" "this" {
  client_configuration = talos_machine_secrets.this.client_configuration
  node                 = values(var.control_planes)[0].ip

  depends_on = [talos_machine_configuration_apply.controlplane]
}

# クラスタヘルスチェック
# CNI=noneのため、Cilium(Flux CD)デプロイ前はNodeがNotReadyになる
# skip_kubernetes_checksでノード到達性とetcdのみ検証し、K8sレベルのReadyチェックをスキップ
data "talos_cluster_health" "this" {
  client_configuration   = talos_machine_secrets.this.client_configuration
  control_plane_nodes    = [for k, v in talos_machine_configuration_apply.controlplane : v.node]
  worker_nodes           = [for k, v in talos_machine_configuration_apply.worker : v.node]
  endpoints              = [for k, v in talos_machine_configuration_apply.controlplane : v.node]
  skip_kubernetes_checks = true

  depends_on = [talos_machine_bootstrap.this]
}

# kubeconfig取得
resource "talos_cluster_kubeconfig" "this" {
  client_configuration = talos_machine_secrets.this.client_configuration
  node                 = values(var.control_planes)[0].ip

  depends_on = [data.talos_cluster_health.this]
}

# talosconfig取得
data "talos_client_configuration" "this" {
  cluster_name         = var.cluster_name
  client_configuration = talos_machine_secrets.this.client_configuration
  nodes                = [for node in local.all_nodes : node.ip]
  endpoints            = [for cp in var.control_planes : cp.ip]
}
