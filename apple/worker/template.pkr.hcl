packer {
  required_plugins {
    tart = {
      version = "1.21.0"
      source  = "github.com/cirruslabs/tart"
    }
  }
}

variable "console_user" {
  type        = string
  default     = env("APPLE_WORKER_CONSOLE_USER")
  description = "Console login of the vanilla source image."
}

variable "console_credential" {
  type        = string
  default     = env("APPLE_WORKER_CONSOLE_CREDENTIAL")
  description = "Console credential of the vanilla source image."
}

variable "xcode_artifact_path" {
  type        = string
  default     = env("APPLE_XCODE_ARTIFACT_PATH")
  description = "Local path to the operator-provided Xcode artifact."
}

source "tart-cli" "worker" {
  vm_base_name       = "ghcr.io/cirruslabs/macos-tahoe-vanilla@sha256:eeec54bfe1f076e27786c5d92b89187a05b1d109b5071eb2dcdf02d596e34640"
  vm_name            = "paid-macos-worker"
  cpu_count          = 4
  memory_gb          = 8
  disk_size_gb       = 80
  recovery_partition = "relocate"
  ssh_username       = var.console_user
  ssh_password       = var.console_credential
  ssh_timeout        = "900s"
  headless           = true
  always_pull        = true
  run_extra_args     = ["--net-softnet"]
}

build {
  sources = ["source.tart-cli.worker"]

  provisioner "file" {
    source      = "${var.xcode_artifact_path}"
    destination = "/tmp/paid-xcode-artifact.xip"
  }

  provisioner "shell" {
    environment_vars = ["RECIPE_SHA256=40b703ff5e7a68e636ccc557b5effed9ad2f8dce0f6b018d6e4068ff1516e172", "SOURCE_MACOS_VERSION=26.6.2", "SOURCE_MACOS_BUILD=25G83", "XCODE_VERSION=27.2", "XCODE_BUILD=27B52", "XCODE_SDK_VERSION=27.2", "XCODE_ARTIFACT_PATH=/tmp/paid-xcode-artifact.xip", "XCODE_ARTIFACT_SHA256=", "XCODEGEN_VERSION=2.49.1", "XCODEGEN_URL=https://github.com/yonaskolb/XcodeGen/releases/download/2.49.1/xcodegen.zip", "XCODEGEN_SHA256=sha256:85a9fc411a8d0c1679093b9cd56f6cc4d6b360758eb8a0819cc730e10730f63b", "GUEST_EXECUTOR_NAME=tart-guest-agent", "GUEST_EXECUTOR_VERSION=0.16.0", "GUEST_EXECUTOR_URL=https://github.com/openai/tart-guest-agent/releases/download/v0.16.0/tart-guest-agent-darwin-all.tar.gz", "GUEST_EXECUTOR_SHA256=sha256:eba1075696c9ef92fd9da6a7d66e2fcaf999f12ea313d83630dea994cfbc459d", "GUEST_EXECUTOR_PROTOCOL_VERSION=1", "GUEST_ACCOUNT_NAME=paidguest", "GUEST_ACCOUNT_UID=555", "DISK_SIZE_GIB=80", "RECOVERY_PARTITION=relocate", "SANITIZER_PATHS=/private/var/log,/private/var/paid", "SANITIZER_HOME_PATHS=Library/Developer/Xcode/DerivedData,Library/Developer/Xcode/Archives,Library/Caches/com.apple.dt.Xcode,projects,repos,workspace,.aws,.config/gh,.gitconfig,.netrc,.ssh"]
    scripts         = ["${path.root}/provision/00-verify-inputs.sh", "${path.root}/provision/10-install-xcode.sh", "${path.root}/provision/20-install-xcodegen.sh", "${path.root}/provision/30-install-guest-executor.sh", "${path.root}/provision/40-configure-guest-account.sh", "${path.root}/provision/50-sanitize-image.sh"]
  }
}
