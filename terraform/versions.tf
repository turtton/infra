terraform {
  required_version = ">= 1.8.0"

  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "~> 0.124"
    }
    talos = {
      source  = "siderolabs/talos"
      version = "~> 0.12"
    }
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = "~> 5.0"
    }
    tailscale = {
      source  = "tailscale/tailscale"
      version = "~> 0.30"
    }
    time = {
      source = "hashicorp/time"
      # HashiCorp のリリース署名鍵流出 (2026-12-05) を受け、事件前のリリースに完全固定。
      # HashiCorp が鍵ローテーション完了を公表したら "~> 0.14" に戻す。
      version = "0.14.2"
    }
  }

  encryption {
    key_provider "pbkdf2" "state_key" {
      passphrase = var.state_encryption_passphrase
    }

    method "aes_gcm" "default" {
      keys = key_provider.pbkdf2.state_key
    }

    state {
      method   = method.aes_gcm.default
      enforced = true
    }

    plan {
      method   = method.aes_gcm.default
      enforced = true
    }
  }
}
