# Talos module
set quiet := true
set shell := ['bash', '-euo', 'pipefail', '-c']

# Configuration
architecture := "amd64"
cluster_name := "home-cluster"
cluster_endpoint := "k8s-vip.lan"
# cluster_endpoint := "k8s-vip.lan"
factory_url := "https://factory.talos.dev"

# Directories
root_dir := justfile_dir()
talos_dir := root_dir / "talos"
patches_dir := talos_dir / "patches"
machines_dir := talos_dir / "machines"
output_dir := talos_dir / "generated"
# The secret bundle is kept in the private repository that holds this one as a submodule.
secrets_file := root_dir / "../infra/talos/secret.sops.yaml"
# The key that encrypts Secrets in etcd, as a KubeEtcdEncryptionConfig document.
# patches/controlplane.yaml deletes the document talosctl writes from the bundle,
# so this one replaces it.
etcd_encryption_file := root_dir / "../infra/talos/etcd-encryption.sops.yaml"
# The ExtensionServiceConfig for the siderolabs/tailscale extension, with its
# login key.
tailscale_file := root_dir / "../infra/talos/tailscale.sops.yaml"
schematic_file := talos_dir / "schematic.yaml"
downloads_dir := talos_dir / "downloads"

# The installer image in common.yaml pins the Talos version and schematic
installer_image := `yq 'select(.kind == "UnattendedInstallConfig") | .installer.image' patches/common.yaml`
talos_version := replace_regex(installer_image, '^.*:', '')

# talosctl writes config in the format of this Talos version: the documents and
# defaults it generates. Kubernetes is upgraded with `talosctl upgrade-k8s`,
# then pinned here.
config_contract := "v1.14"
kubernetes_version := "1.36.8"

tempdir := `mktemp -d`
secrets_tmpfile := join(tempdir, "talos-" + sha256_file(secrets_file) + ".yaml")
etcd_encryption_tmpfile := join(tempdir, "etcd-encryption.yaml")
tailscale_tmpfile := join(tempdir, "tailscale.yaml")

[private]
default:
    @just --list talos

# Decrypt secrets if not already decrypted (idempotent)
[private]
decrypt-secrets:
    #!/usr/bin/env bash
    set -euo pipefail
    test -f {{ secrets_tmpfile }} && exit 0
    sops --decrypt {{ secrets_file }} > {{ secrets_tmpfile }}
    sops --decrypt {{ etcd_encryption_file }} > {{ etcd_encryption_tmpfile }}
    sops --decrypt {{ tailscale_file }} > {{ tailscale_tmpfile }}
    (
        while kill -0 {{ just_pid() }} 2>/dev/null; do sleep 1; done
        rm -f {{ secrets_tmpfile }} {{ etcd_encryption_tmpfile }} {{ tailscale_tmpfile }}
    ) >/dev/null 2>&1 &

[private]
node-exists node:
    test -f {{ machines_dir }}/{{ node }}.yaml || just fatal "Node '{{ node }}' not found in {{ machines_dir }}"

[private]
is-controller node:
    [ $(just talos machine-type "{{ machines_dir }}/{{ node }}.yaml") = "controlplane" ]

# Get machine type from machine file
[private]
machine-type file:
    yq eval '.machine.type | select(. != null)' {{ file }}

[private]
output-dir:
    mkdir -p {{ output_dir }}

[doc('Show cluster info')]
info:
    #!/usr/bin/env bash
    set -euo pipefail
    gum style \
        --border rounded --border-foreground 212 \
        --padding "0 1" --margin "0" \
        "$(gum style --bold --foreground 212 'Talos Cluster Info')" \
        "" \
        "Cluster:   $(gum style --foreground 39 '{{ cluster_name }}')" \
        "Endpoint:  $(gum style --foreground 39 '{{ cluster_endpoint }}')" \
        "Version:   $(gum style --foreground 39 '{{ talos_version }}')"

    echo ""
    just log info "Machines:"
    for m in {{ machines_dir }}/*.yaml; do
        [ -e "$m" ] || continue
    name=$(basename "$m" .yaml)
    type=$(just talos machine-type "$m")
    echo "  • $name ($type)"
    done

[doc('Clean generated configurations')]
clean:
    rm -rf {{ output_dir }}/*
    just log info "Cleaned {{ output_dir }}/"

gen: gen-config gen-talosconfig

[private]
_gen-config *flags: decrypt-secrets
    #!/usr/bin/env bash
    set -euo pipefail
    talosctl gen config {{ cluster_name }} https://{{ cluster_endpoint }}:6443 \
        --with-secrets {{ secrets_tmpfile }} \
        --talos-version {{ config_contract }} \
        --kubernetes-version {{ kubernetes_version }} \
        --config-patch @{{ patches_dir }}/common.yaml \
        --config-patch @{{ tailscale_tmpfile }} \
        --config-patch-control-plane @{{ patches_dir }}/controlplane.yaml \
        --config-patch-control-plane @{{ etcd_encryption_tmpfile }} \
        --force \
        {{ flags }}

[doc('Generate config for a single machine')]
gen-machineconfig node: (node-exists node) output-dir
    #!/usr/bin/env bash
    set -euo pipefail
    config={{ join(machines_dir,  node + ".yaml") }}
    just talos _gen-config \
        --config-patch @$config \
        --output-types $(just talos machine-type $config) \
        --output {{ output_dir }}/{{ node }}.yaml
    just log "generated machine config: {{ output_dir }}/{{ node }}.yaml"

[doc('Generate Talos machine configurations')]
gen-config:
    for machine in {{ machines_dir }}/*.yaml; do \
        just talos gen-machineconfig "$(basename ${machine%.yaml})"; done

[doc('Generate talosconfig')]
gen-talosconfig: output-dir
    just talos _gen-config \
        --output-types talosconfig \
        --output $TALOSCONFIG
    just log "generated talosconfig: $TALOSCONFIG"

[doc('Set talosconfig to all machine endpoints and nodes')]
set-config:
    talosctl config endpoint $(just talos endpoints) # do not set to VIPs
    talosctl config nodes $(just talos nodes)

endpoints:
    #!/usr/bin/env bash
    set -euo pipefail
    for m in {{ machines_dir }}/*.yaml; do
        type=$(just talos machine-type "$m")
        hostname=$(yq eval '.hostname | select(. != null)' "$m")
        if [ "$type" = "controlplane" ]; then
            echo ${hostname}.lan
        fi
    done

nodes:
    #!/usr/bin/env bash
    set -euo pipefail
    for m in {{ machines_dir }}/*.yaml; do
        hostname=$(yq eval '.hostname | select(. != null)' "$m")
        echo ${hostname}.lan
    done

[doc('Get schematic ID from Talos Image Factory')]
schematic file=schematic_file:
    curl -sS -X POST \
        -H "Content-Type: application/x-yaml" \
        --data-binary @{{ file }} \
        {{ factory_url }}/schematics | jq -r '.id'

[doc('Download Talos installer ISO')]
download file=schematic_file:
    #!/usr/bin/env bash
    set -euo pipefail

    schematic_id=$(just talos schematic {{ file }})
    iso_name="talos-{{ talos_version }}-{{ architecture }}-${schematic_id:0:8}.iso"
    iso_path="{{ downloads_dir }}/${iso_name}"

    mkdir -p {{ downloads_dir }}

    image_url="{{ factory_url }}/image/${schematic_id}/{{ talos_version }}/metal-{{ architecture }}.iso"
    echo $image_url

    if [ -f "$iso_path" ]; then
        just log info $iso_path already exists
        echo "$iso_path"
        exit 0
    fi

    image_url="{{ factory_url }}/image/${schematic_id}/{{ talos_version }}/metal-{{ architecture }}.iso"

    gum spin --title "Downloading Talos {{ talos_version }}@$schematic_id ..." -- curl -sSL -o "$iso_path" "$image_url" >&2
    echo $iso_path

[doc('Write Talos installer to USB device')]
usb device file=schematic_file:
    #!/usr/bin/env bash
    set -euo pipefail

    iso_path=$(just talos download {{ file }})
    iso_name=$(basename "$iso_path")

    gum style \
        --border rounded --border-foreground 212 \
        --padding "0 1" --margin "0" \
        "$(gum style --bold --foreground 212 'Talos USB Writer')" \
        "" \
        "Version:  $(gum style --foreground 39 '{{ talos_version }}')" \
        "Arch:     $(gum style --foreground 39 '{{ architecture }}')" \
        "Image:    $(gum style --foreground 39 "${iso_name}")" \
        "Device:   $(gum style --foreground 39 '{{ device }}')"

    echo ""

    [ -e "{{ device }}" ] || just fatal "Device {{ device }} does not exist"
    mount | grep -q "{{ device }}" && just fatal "Device {{ device }} is mounted. Unmount first."

    just log warn "This will ERASE ALL DATA on {{ device }}"
    gum confirm "Write image to {{ device }}?" || just fatal "Aborted."
    sudo dd if="$iso_path" of={{ device }} bs=4M conv=fsync status=progress
    just log info "Done! You can now boot from {{ device }}"

[doc('Apply Talos config to a single node')]
apply node *args:
    talosctl apply-config -n "{{ node }}.lan" --file="{{ output_dir }}/{{ node }}.yaml" {{ args }}
    just log "Config applied to {{ node }}"

[doc('Print the Kubernetes settings Talos derives for a node, without secrets')]
config-snapshot node: (node-exists node)
    #!/usr/bin/env bash
    set -euo pipefail
    # Diff two snapshots to check that a config change kept a node's settings.
    for r in apiserverconfigs admissioncontrolconfigs auditpolicyconfigs \
        authenticationconfigs authorizationconfigs controllermanagerconfigs \
        schedulerconfigs kubeletconfigs kubeletspecs kubeprismconfigs \
        discoveryconfigs nodelabelspecs nodetaintspecs bootstrapmanifestsconfigs \
        volumetrimschedules nodeipconfigs kubernetesaccessconfigs; do
        # A resource type the node's config does not produce prints a comment.
        out=$(talosctl -n "{{ node }}.lan" get "$r" -o yaml 2>/dev/null) || out=""
        if [ -z "$out" ]; then echo "# $r: none"; continue; fi
        echo "$out" | yq 'del(.metadata.version, .metadata.created, .metadata.updated,
            .metadata.phase, .spec.serviceEncryptionKey)'
    done

[doc('Upgrade a node to the installer image in common.yaml')]
upgrade node: (node-exists node)
    talosctl upgrade -n "{{ node }}.lan" --image="{{ installer_image }}"
    just log "Upgraded {{ node }} to {{ talos_version }}"
