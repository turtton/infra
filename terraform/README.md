# Terraform (OpenTofu)

Proxmox VE上にTalos Linux VMを作成し、Kubernetesクラスタのブートストラップまでを自動化する。

## Stack

| ツール | バージョン | 用途 |
|---|---|---|
| OpenTofu | >= 1.8.0 | IaC |
| bpg/proxmox | ~> 0.78 | Proxmox VMリソース管理 |
| siderolabs/talos | ~> 0.7 | Talos machine config + ブートストラップ |
| Talos Linux | v1.12.1 | Kubernetes OS |
| Kubernetes | 1.35.0 | コンテナオーケストレーション |

## File Structure

```
terraform/
├── versions.tf        # Provider要件 + state暗号化 (PBKDF2+AES-GCM)
├── providers.tf       # Proxmox / Talosプロバイダ設定
├── variables.tf       # 変数定義
├── terraform.tfvars   # 変数値 (IP, VMスペック等)
├── talos-image.tf     # Talosイメージ (factory.talos.dev + Proxmoxダウンロード)
├── vms.tf             # Proxmox VM定義 (CP + Worker統合管理)
├── talos.tf           # Talos machine config, ブートストラップ, ヘルスチェック
├── outputs.tf         # talosconfig / kubeconfig出力
└── terraform.tfstate  # 暗号化済みstate (git管理)
```

## Talos System Extensions

イメージに含まれる拡張:

| 拡張 | 用途 |
|---|---|
| `siderolabs/qemu-guest-agent` | Proxmox VM検知・メトリクス取得 |
| `siderolabs/tailscale` | 各ノードをTailscaleに接続 |
| `siderolabs/iscsi-tools` | Longhorn iSCSIボリュームアタッチ |
| `siderolabs/util-linux-tools` | Longhorn用 `nsenter` コマンド |

## Machine Config Patches

### 全ノード共通 (common_patches)

- **カーネルモジュール**: `iscsi_tcp`, `dm_thin_pool` (Longhorn用)
- **DNS**: Cloudflare の `1.1.1.1` のみ (静的IPのため明示指定。Google Public DNS の EDNS Client Subnet によるクライアントサブネットの漏洩を避ける)
- **kubelet nodeIP**: `192.168.10.0/24` に制限 (Tailscale IP使用防止)
- **Tailscale**: `ExtensionServiceConfig` でauthkeyを注入（30日ごとの`time_rotating`でローテーション。詳細は下記）

### Control Plane

- `allowSchedulingOnControlPlanes: true` (ワークロード実行可能)
- `etcd.advertisedSubnets`: `192.168.10.0/24` に制限 (Tailscale IP広告防止)

### Worker

- `ZswapConfig`: メモリの20%を圧縮スワップキャッシュとして使用
- **toliworker-1/2/3 sysctl**: `machine.sysctls` で `user.max_user_namespaces=11255` を設定 (Talos 既定 (KSPP) は 0)。Pod の `hostUsers: false` と、Pod 内の bwrap (入れ子 user namespace) に必要。再起動なしで適用される。Talos v1.14 以降は `SysctlConfig` を使う。あわせて `net.core.fb_tunnels_only_for_init_net=1` を設定し、新しい netns (bwrap の `--unshare-net` など) に fallback tunnel (`tunl0`/`sit0`/`ip6tnl0`) が付かないようにする（evorch の SDK bridge は、netns に `lo` 以外の interface があると起動を拒否する）。
- **small worker (worker-1/2) kubelet**: `systemReserved` のメモリを `512Mi`、`evictionHard.memory.available` を `300Mi` に設定。kubelet/containerd 自体は kubepods cgroup 外のため、`evictionHard` が Linux の OOM killer より先に Pod を退避させる実際の保護になる。

## Usage

### 初期セットアップ

```bash
# 環境変数を設定
export PROXMOX_VE_ENDPOINT="https://<proxmox-ip>:8006"
export PROXMOX_VE_API_TOKEN="terraform@pve!tofu=<token>"
export TF_VAR_state_encryption_passphrase="<passphrase>"
export TF_VAR_tailscale_oauth_client_id="<oauth-client-id>"
export TF_VAR_tailscale_oauth_client_secret="<oauth-secret>"
export TF_VAR_tailscale_tailnet="<tailnet>"

# 実行
tofu init
tofu plan
tofu apply
```

### kubeconfig / talosconfig の取得

```bash
tofu output -raw kubeconfig > ~/.kube/config
tofu output -raw talosconfig > ~/.talos/config
```

### State管理

Stateは PBKDF2+AES-GCM で暗号化され、`terraform.tfstate` としてgitにコミットされる。パスフレーズなしでは復号不可。

apply成功後のstateコミット:

```bash
git add terraform.tfstate
git commit -m "Update encrypted terraform state"
git push
```

CI (`/tf-apply`) では自動的にcommit & pushされる。

## Network Architecture

```
GitHub Actions Runner
  │ (Tailscale, --accept-routes)
  │
  ├──→ Proxmox API (port 8006)     ← tofu plan/apply
  ├──→ Proxmox SSH (port 22)       ← イメージアップロード
  └──→ Talos API (port 50000)      ← machine config適用
       │
       │ (Tailscaleサブネットルーティング 192.168.10.0/24)
       │
  Proxmox Node (subnet router)
       │
       ├── cp-1   (192.168.10.110) ← K8s API port 6443
       └── worker-1 (192.168.10.120)
```

Talos VMは初回起動時にTailscaleが未設定のため、LAN IP経由でしかアクセスできない。Proxmoxノードをサブネットルーターとして設定し、Tailscale経由でLANに到達可能にする。

## Prerequisites

- Proxmox側の事前設定: [docs/proxmox-terraform-prerequisites.md](../docs/proxmox-terraform-prerequisites.md)
- Tailscaleサブネットルーティングの設定 (上記ドキュメント内 Section 5)

## Known Issues

- `SwapVolumeConfig` を `system_disk` に対して使用するとブート失敗する ([siderolabs/talos#12234](https://github.com/siderolabs/talos/issues/12234))。ディスクswapの代わりにZswapConfig(メモリ圧縮キャッシュ)を使用している。

## Tailscale auth key ローテーション

ノード用auth keyは `tailscale_tailnet_key` リソースで Terraform 管理している。`time_rotating` (30日) が期限を迎えると次の apply で置き換えられる。

### 自動ローテーション

`.github/workflows/terraform-rotate.yml` が毎週金曜 19:00 (JST) に実行され、キーの期限管理は原則自動。期限超過から最大1週間以内に新キーが発行・適用され、失敗時はGitHub Issueが作成される。

### 手動でのローテーション (ワークフロー不調時)

Talos provider は plan 時に値が確定していない(unknown)入力に対して `machine_configuration_hash` を正しく計画できない問題がある。キー発行とノード適用を同一 apply で行うと `Provider produced inconsistent final plan` エラーになるため、必ず2段階で行うこと。

```bash
# 1. キー系リソースのみ先に apply (新キーを state に確定させ、plan 時の既知値にする)
tofu apply -target=time_rotating.tailscale_authkey -target=tailscale_tailnet_key.nodes

# 2. 通常 apply (plan 時にキー値が既知のため machine config の hash が一致する)
tofu apply
```

ノードへの反映時は全ノードの ext-tailscale が再起動する (数秒〜数十秒。ワークロード通信はLAN/Cilium経由のため実害は小さい)。ローテーション後は Tailscale 管理画面で旧キーが失効済みであることを確認すること。
