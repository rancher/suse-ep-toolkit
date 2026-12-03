locals {
  install_type = var.node_role
  disk_device  = var.volume_device
  disk_part    = length(regexall("nvme", var.volume_device)) > 0 ? "${var.volume_device}p1" : "${var.volume_device}1"
  base_config  = <<-EOF
token: ${var.rke2_token}
write-kubeconfig-mode: "0644"
ingress-controller: ${var.rke2_ingress}
EOF
  join_config  = var.server_url != null ? "server: ${var.server_url}" : ""
  final_config = trimspace(
    join("\n", compact([
      local.base_config,
      local.join_config,
      var.rke2_config
    ]))
  )
}

locals {
  user_data = <<-EOF
#cloud-config
write_files:
  - path: /etc/rancher/rke2/config.yaml
    permissions: "0600"
    content: |
      ${replace(local.final_config, "\n", "\n      ")}
runcmd:
%{if var.install_prerequisites~}
  # Install prerequisites first: tools required for disk setup and the RKE2 tarball install
  - zypper --non-interactive install -y curl tar which python3 parted xfsprogs open-iscsi nfs-client cryptsetup device-mapper util-linux || true
  - systemctl enable --now iscsid || true
%{endif~}
  # Wait volume attachment
  - |
      for i in $(seq 1 60); do
        if [ -b ${local.disk_device} ]; then
          echo "Disk ${local.disk_device} found"
          break
        fi
        echo "Waiting for ${local.disk_device}..."
        sleep 2
      done
  # Ensure udev has settled
  - udevadm settle
  # Partition disk
  - |
      if ! blkid ${local.disk_part}; then
        echo "Partitioning disk..."
        parted ${local.disk_device} --script mklabel gpt
        parted ${local.disk_device} --script mkpart primary xfs 0% 100%
        for i in $(seq 1 60); do
          if [ -b ${local.disk_part} ]; then
            echo "Partition ${local.disk_part} found"
            break
          fi
          echo "Waiting for partition ${local.disk_part}..."
          sleep 2
        done
        mkfs.xfs -f ${local.disk_part}
      fi
  # Mount the data volume before installing Kubernetes.
  - |
      # Cloud-init runs this block in the same shell as the rest of runcmd.
      mount_failed() {
        message="Could not mount ${local.disk_part} at /var/lib/rancher."
        printf '%s\n' "$message" >&2
        printf '%s\n' "$message" > /var/run/startup_script_failed
        exit 1
      }

      mkdir -p /var/lib/rancher || mount_failed
      uuid=$(blkid -s UUID -o value "${local.disk_part}") || mount_failed
      [ -n "$uuid" ] || mount_failed

      if ! findmnt --fstab --mountpoint /var/lib/rancher >/dev/null; then
        printf 'UUID=%s /var/lib/rancher xfs defaults,noatime,nodiratime,nofail,x-systemd.device-timeout=30 0 2\n' "$uuid" >> /etc/fstab || mount_failed
      fi
      systemctl daemon-reload || mount_failed
      if ! mountpoint -q /var/lib/rancher; then
        mount /var/lib/rancher || mount_failed
      fi

      device_number=$(lsblk --nodeps --noheadings --raw --output MAJ:MIN "${local.disk_part}") || mount_failed
      mounted=$(findmnt --noheadings --raw --output TARGET,MAJ:MIN --target /var/lib/rancher) || mount_failed
      [ "$mounted" = "/var/lib/rancher $device_number" ] || mount_failed
  # Configuring required drivers
%{if var.is_gpu_instance~}
  - |
      export PATH=$PATH:/sbin:/usr/sbin
      sudo zypper ar https://developer.download.nvidia.com/compute/cuda/repos/opensuse15/x86_64/cuda-opensuse15.repo
      sudo zypper --gpg-auto-import-keys refresh
      sudo zypper install -y --auto-agree-with-licenses nv-prefer-signed-open-driver || { res=$?; [ $res -eq 107 ] || exit $res; }
      export version=$(rpm -qa --queryformat '%%{VERSION}' nv-prefer-signed-open-driver | cut -d '_' -f1 | sort -u | tail -n 1)
      sudo zypper install -y --auto-agree-with-licenses nvidia-compute-utils-G06=$${version} nvidia-persistenced=$${version} || { res=$?; [ $res -eq 107 ] || exit $res; }
      printf 'fs.inotify.max_user_watches=524288\nfs.inotify.max_user_instances=1024\n' | sudo tee /etc/sysctl.d/99-suse-ai.conf
      sudo sysctl --system
%{endif~}
  # Configuring Public IP and Private IP on RKE2 config
  - |
      PUBLIC_IP=$(curl -s http://icanhazip.com)
      PRIVATE_IP=$(ip addr show scope global | grep inet | cut -d' ' -f6 | cut -d/ -f1 | grep -v "$PUBLIC_IP" | head -n1)
      cat <<EOF_CONFIG >> /etc/rancher/rke2/config.yaml
      node-external-ip: $PUBLIC_IP
      node-ip: $PRIVATE_IP
      advertise-address: $PRIVATE_IP
      tls-san:
        - "$PUBLIC_IP"
        - "$PUBLIC_IP.sslip.io"
      EOF_CONFIG
  # Install RKE2
  - curl -sfL https://get.rke2.io | INSTALL_RKE2_VERSION=${var.rke2_version} INSTALL_RKE2_TYPE=${local.install_type} sh -
  - systemctl enable rke2-${local.install_type}
  - systemctl start rke2-${local.install_type}
  # Wait for kubeconfig to exist
  - |
      for i in $(seq 1 60); do
        if [ -f /etc/rancher/rke2/rke2.yaml ]; then
          break
        fi
        sleep 2
      done
  # Wait for Kubernetes API to respond
  - |
      for i in $(seq 1 90); do
        /var/lib/rancher/rke2/bin/kubectl \
          --kubeconfig /etc/rancher/rke2/rke2.yaml \
          get nodes >/dev/null 2>&1 && break
        sleep 2
      done
  - touch /var/run/startup_script_done
EOF
}
