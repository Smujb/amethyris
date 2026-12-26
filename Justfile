# General variables
image_name := env("BUILD_IMAGE_NAME", "amethyris")
just := just_executable()
profiles := env("BUILD_PROFILES", "")
base_dir := env("BUILD_BASE_DIR", ".")
image_registry := "ghcr.io/smujb/amethyris"

# Bootc variables
image := env("IMAGE_FULL", "amethyris:latest")
image_tag := env("BUILD_IMAGE_TAG", "latest")
filesystem := env("BUILD_FILESYSTEM", "ext4")

# Sysupdate variables
remote := "remote"
build := "build"
final := "final"

[private]
default:
    @{{ just }} --list

[script]
_check-root:
    #!/usr/bin/env bash
    if [[ $EUID -ne 0 ]]; then
       echo "This script must be run as root" 
       exit 1
    fi

# Build .raw files for systemd-sysupdate
[group('sysupdate')]
build-sysupdate *args:
    #!/usr/bin/env bash
    mkosi build -B -ff sysupdate --profile=sysupdate,hardening {{ args }}

# Checksum and sign the build artifacts then push them
[group('sysupdate-ci')]
push-artifacts-sysupdate $signing_key="":
    #!/usr/bin/env bash
    cd "{{ base_dir }}/mkosi.output"

    # Do all our work in /tmp
    SHASUMS_FILE_DIR="$(mktemp -d)"
    trap 'rm -rf $SHASUMS_FILE_DIR' EXIT
    mkdir -p "${SHASUMS_FILE_DIR}/{{ remote }}" "${SHASUMS_FILE_DIR}/{{ build }}" "${SHASUMS_FILE_DIR}/{{ final }}"
    
    # Generate sha sums for each file (uki, usr, usr verity, usr verity sig) in build/SHA256SUMS
    ARTIFACTS=$(find "." -iname "{{ image_name }}*usr*.raw*" -o -iname "{{ image_name }}*.efi")
    sha256sum --binary $(basename -a ${ARTIFACTS}) > "${SHASUMS_FILE_DIR}/{{ build }}/SHA256SUMS"

    # Ignore the non-existence of the registry if FIRST_PUSH is set in the environment
    pushd ${SHASUMS_FILE_DIR}/{{ remote }}
    touch SHA256SUMS
    if [[ -z $FIRST_PUSH ]]; then
        oras pull "{{ image_registry }}/sha256sums:latest" || exit 1
    fi
    popd
    
    # Merge the shasums from the remote and the build we just did
    {{ just }} merge-shasums "$SHASUMS_FILE_DIR"

    # Sign the SHA256SUMS file - use a specific key if provided, otherwise use the default
    if [[ -z "{{signing_key}}" ]]; then
        gpg --output "${SHASUMS_FILE_DIR}/{{ final }}/SHA256SUMS.gpg" --detach-sign "${SHASUMS_FILE_DIR}/{{ final }}/SHA256SUMS"
    else
        gpg --output "${SHASUMS_FILE_DIR}/{{ final }}/SHA256SUMS.gpg" --local-user {{signing_key}} --detach-sign "${SHASUMS_FILE_DIR}/{{ final }}/SHA256SUMS"
    fi

    # Push each artifact to the correct descriptor (e.g. usr, usr-verity, usr-verity-sig)
    echo "${ARTIFACTS}" | while IFS= read -r ARTIFACT ; do
        ARTIFACT_DESCRIPTOR=$({{ just }} find-artifact-descriptor-tag ${ARTIFACT} || exit 1)
        echo "{{ image_registry }}/${ARTIFACT_DESCRIPTOR}"
        stat ${ARTIFACT}
        oras push "{{ image_registry }}/${ARTIFACT_DESCRIPTOR}" ${ARTIFACT} || exit 1
    done

    # Push the sha sums file after so if the previous step fails it simply doesn't get listed
    pushd ${SHASUMS_FILE_DIR}/{{ final }}
    oras push "{{ image_registry }}/sha256sums:latest" SHA256SUMS || exit 1
    oras push "{{ image_registry }}/sha256sums-gpg:latest" SHA256SUMS.gpg || exit 1
    oras push "{{ image_registry }}/sha256sums-sha256-asc:latest" SHA256SUMS.gpg || exit 1
    popd

[private]
merge-shasums $location:
    #!/usr/bin/env python
    with open("{{ location }}/{{ remote }}/SHA256SUMS", "r") as remote, open("{{ location }}/{{ build }}/SHA256SUMS", "r") as build, open("{{ location }}/{{ final }}/SHA256SUMS", "w+") as final:
        # Parse each line as a list entry while removing empty lines
        build_files = list(filter(None, build.readlines()))
        remote_files = list(filter(None, remote.readlines()))
        artifacts_per_image = len(build_files)

        # Add and then trim
        final_sums_list = build_files + remote_files
        final_sums_string = "".join(final_sums_list[:10*artifacts_per_image])
        final.write(final_sums_string)

[private]
find-artifact-descriptor-tag $artifact:
    #!/usr/bin/env python
    # Split the artifact filename by both dots and underscores to identify specific components
    # NOTE: this hard assumes `Output=%i_%v_%a` for mkosi
    artifact_parts_dot = "{{ artifact }}".split(".")
    artifact_parts_underscore = "{{ artifact }}".split("_")

    # Architecture - after the second underscore until the next "."
    arch = artifact_parts_underscore[2].split(".")[0]

    # Version - after the first underscore
    version = artifact_parts_underscore[1]

    # Digest - before the dot before the file extension (raw)
    # Logic should also work for .raw.zst and such
    digest = None
    try:
        raw_index = artifact_parts_dot.index("raw")
        digest = artifact_parts_dot[raw_index-1]
    except ValueError:
        # Not a raw disk image, do nothing
        pass

    # The type of artifact
    artifact_descriptor = list(filter(lambda component: component.startswith("efi") or component.startswith("usr"), artifact_parts_dot))[0]
    artifact_descriptor = artifact_descriptor.replace(f"-{arch}","")
    if artifact_descriptor == "efi": artifact_descriptor = "uki"

    # Add digest on the end if applicable
    artifact_tag = f"{version}_{arch}"
    if digest is not None:
        artifact_tag += f"_{digest}"
    print(f"{artifact_descriptor}:{artifact_tag}")

[group('sysupdate-ci')]
find-latest-version:
    #!/usr/bin/env bash
    
    # Do all our work in /tmp
    SHASUMS_FILE_DIR="$(mktemp -d)"
    trap 'rm -rf $SHASUMS_FILE_DIR' EXIT

    # We must redirect these outputs to /dev/null so only the version reaches stdout
    pushd $SHASUMS_FILE_DIR >/dev/null
    oras pull "{{ image_registry }}/sha256sums:latest" >/dev/null || exit 1
    popd >/dev/null

    {{ just }} find-latest-version-from-file "${SHASUMS_FILE_DIR}/SHA256SUMS"


[private]
find-latest-version-from-file $shasums_file:
    #!/usr/bin/env python
    with open("{{ shasums_file }}") as shasums:
        sums_per_file = shasums.readlines()
        highest_version = "0"
        for sum_per_file in sums_per_file:
            # Extract the version from the filename and find the highest one
            sum_per_file_parts = sum_per_file.split(" ")
            if len(sum_per_file_parts) > 1:
                filename = sum_per_file_parts[1]
                filename_parts = filename.split("_")
                if len(filename_parts) > 1:
                    version = filename_parts[1]
                    if version > highest_version:
                        highest_version = version

        print(highest_version)

[group('sysupdate')]
_find-raw-sysupdate:
    find "{{ base_dir }}/mkosi.output" -maxdepth 1 -iname "{{ image_name }}*x86-64.raw" | sort -nr | head -n1

# Open the generated .raw in a vm
[group('sysupdate')]
vm-sysupdate:
    dd if=/dev/zero of=$({{ just }} _find-raw-sysupdate) bs=1G count=0 seek=50    
    vmbuddy $({{ just }} _find-raw-sysupdate)

# Apply and stage the update for next boot
[group('sysupdate')]
apply-sysupdate:
    mkosi sysupdate -- update

# Build and then apply
[group('sysupdate')]
build-apply-sysupdate $profiles=profiles:
    {{ just }} build-sysupdate {{profiles}}
    {{ just }} apply-sysupdate

# Resize .raw file for writing to a live iso or system
[group('sysupdate')]
resize-raw-sysupdate:
    dd if=/dev/zero of=$({{ just }} _find-raw-sysupdate) bs=1G count=0 seek=25

# Build an OCI image for use with bootc
[group('bootc')]
build-bootc $profiles=profiles:
    #!/usr/bin/env bash
    for profile in {{profiles}}; do
        args="$args --profile $profile"
    done

    mkosi -B -ff --debug --profile=bootc ${args}

# Lint the bootc image
[group('bootc')]
lint:
    podman run --rm -it --entrypoint=bootc {{image}} container lint

# Load image into containers-storage
[group('bootc')]
load:
    #!/usr/bin/env bash
    set -x
    podman load -i "$(find '{{ base_dir }}/mkosi.output' -iname "{{ image_name }}*x86-64" -type d  | sort -nr | head -n1)" -q | cut -d: -f3 | xargs -I{} podman tag {} {{image}}

[group('bootc')]
_bootc *ARGS:
    #!/usr/bin/env bash
    set -eoux pipefail

    BOOTC_INSTALL_OPTIONS=()
    BOOTC_INSTALL_OPTIONS+=("-v" "/var/lib/containers:/var/lib/containers" "-v" "/etc/containers:/etc/containers")

    if [[ -d /sys/fs/selinux ]]; then
      BOOTC_INSTALL_OPTIONS+=("-v" "/sys/fs/selinux:/sys/fs/selinux" "--security-opt" "label=type:unconfined_t")
    fi

    podman run \
        --rm --privileged --pid=host \
        -it \
        "${BOOTC_INSTALL_OPTIONS[@]}" \
        -v /dev:/dev \
        -v "${BUILD_BASE_DIR:-.}:/data" \
        {{image}} bootc {{ ARGS }}

# Generate a bootable .img file with the system installed
[group('bootc')]
generate-image-bootc $filesystem=filesystem:
    #!/usr/bin/env bash
    set -e
    {{ just }} _check-root
    if [ ! -e "{{ base_dir }}/bootable.img" ] ; then
        fallocate -l 20G "{{ base_dir }}/bootable.img"
    fi
    {{ just }} _bootc install to-disk --composefs-backend --via-loopback /data/bootable.img --filesystem "${filesystem}" --wipe --bootloader systemd

# Fix "cannot apply additional memory protection after relocation" errors building the image on systems with SELinux.
[group('bootc')]
fix-selinux-container-permissions:
    #!/usr/bin/env bash
    set -e
    {{ just }} _check-root
    restorecon -RFv /var/lib/containers/storage

# Run a shell in the container
[group('bootc')]
run-shell-bootc:
    podman run \
        --rm --privileged --pid=host \
        -it \
        -v /sys/fs/selinux:/sys/fs/selinux \
        -v /etc/containers:/etc/containers:Z \
        -v /var/lib/containers:/var/lib/containers:Z \
        -v /dev:/dev \
        -e RUST_LOG=debug \
        -v "{{ base_dir }}:/data" \
        --security-opt label=type:unconfined_t \
        "{{image}}" bash

# Rechunk the final image with Chunkah
[group('bootc')]
rechunk: 
    #!/usr/bin/env bash
    IMG="{{image}}"
    export CHUNKAH_CONFIG_STR="$(podman inspect $IMG)"
    podman run --rm --mount=type=image,src=$IMG,dest=/chunkah \
        -e CHUNKAH_CONFIG_STR quay.io/coreos/chunkah build \
        --label containers.bootc=1 \
        --compressed --max-layers 128 \
        -t $IMG | podman load

# Clear mkosi.cache and mkosi.tools for a cleaner rebuild
clear-cache:
    set -e
    {{ just }} _check-root
    rm -r mkosi.tools/ mkosi.cache/
