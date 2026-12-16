#!/usr/bin/env bash

set -euo pipefail

project_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
profile_dir="${project_root}/ergenos"
packages_file="${profile_dir}/packages.x86_64"
repo_dir="${project_root}/repo"
output_dir="${ERGENOS_OUTPUT_DIR:-${project_root}/out}"
pacman_cache_dir="${ERGENOS_PACMAN_CACHE_DIR:-${output_dir}/pacman-cache}"
work_dir="${ERGENOS_WORK_DIR:-/var/tmp/ergenos-work-${USER:-builder}-$$}"
version="$(<"${project_root}/VERSION")"
release_dir="${ERGENOS_RELEASE_DIR:-${project_root}/release-${version}}"
architecture="x86_64"
gnome_shell_major="51"
installation_dir="ergenos"
iso_path="${output_dir}/ergenos-${version}-${architecture}.iso"
rebuild_packages=false
validate_only=false
create_release_parts=false
skip_package_checks="${ERGENOS_SKIP_PACKAGE_CHECKS:-false}"
install_ci_build_dependencies="${ERGENOS_INSTALL_CI_BUILD_DEPS:-false}"
pacman_config=""
postcheck_dir=""

usage() {
    cat <<'EOF'
Usage: ./build.sh [OPTIONS]

Options:
  --rebuild-packages  Rebuild local packages instead of reusing them
  --validate-only     Validate the profile and package resolution, then exit
  --release-parts     Split the finished ISO into two GitHub release assets
  -h, --help          Show this help

Environment variables:
  ERGENOS_OUTPUT_DIR  ISO output directory (default: ./out)
  ERGENOS_PACMAN_CACHE_DIR
                       Dedicated package cache (default: OUTPUT_DIR/pacman-cache)
  ERGENOS_WORK_DIR    Archiso work directory (default: unique /var/tmp path)
  ERGENOS_RELEASE_DIR Release asset directory (default: ./release-VERSION)
  ERGENOS_SKIP_PACKAGE_CHECKS
                       Skip package check() functions (default: false)
  ERGENOS_INSTALL_CI_BUILD_DEPS
                       Install selected local dependencies in a disposable CI container
EOF
}

die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

cleanup() {
    [[ -z "${pacman_config}" ]] || rm -f -- "${pacman_config}"
    [[ -z "${postcheck_dir}" ]] || rm -rf -- "${postcheck_dir}"
}
trap cleanup EXIT

while (($#)); do
    case "$1" in
        --rebuild-packages)
            rebuild_packages=true
            ;;
        --validate-only)
            validate_only=true
            ;;
        --release-parts)
            create_release_parts=true
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            printf 'Unknown option: %s\n' "$1" >&2
            usage >&2
            exit 2
            ;;
    esac
    shift
done

required_commands=(makepkg repo-add pacman mkarchiso pacman-conf sudo sed grep sort find awk sha256sum xorriso bsdtar python3)
if [[ "${create_release_parts}" == true ]]; then
    required_commands+=(split)
fi

for command_name in "${required_commands[@]}"; do
    command -v "${command_name}" >/dev/null || die "Missing required command: ${command_name}"
done

[[ "${skip_package_checks}" == true || "${skip_package_checks}" == false ]] \
    || die "ERGENOS_SKIP_PACKAGE_CHECKS must be true or false"
[[ "${install_ci_build_dependencies}" == true || "${install_ci_build_dependencies}" == false ]] \
    || die "ERGENOS_INSTALL_CI_BUILD_DEPS must be true or false"

validate_profile() {
    printf 'Validating Archiso profile...\n'

    [[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[a-z0-9.-]+)?$ ]] \
        || die "Invalid VERSION value: ${version}"
    [[ -s "${packages_file}" ]] || die "Missing or empty package list: ${packages_file}"

    if ! LC_ALL=C sort -c "${packages_file}" 2>/dev/null; then
        die "Package list is not sorted: ${packages_file}"
    fi
    if [[ -n "$(sort "${packages_file}" | uniq -d)" ]]; then
        die "Package list contains duplicate entries"
    fi

    mapfile -t kernel_packages < <(grep -E '^linux($|-lts$|-zen$|-hardened$)' "${packages_file}")
    ((${#kernel_packages[@]} == 1)) \
        || die "Exactly one supported kernel must be listed, found: ${#kernel_packages[@]}"

    kernel_package="${kernel_packages[0]}"
    kernel_image="vmlinuz-${kernel_package}"
    initramfs_image="initramfs-${kernel_package}.img"

    boot_configs=(
        "${profile_dir}/efiboot/loader/entries/01-archiso-linux.conf"
        "${profile_dir}/efiboot/loader/entries/02-archiso-speech-linux.conf"
        "${profile_dir}/grub/grub.cfg"
        "${profile_dir}/grub/loopback.cfg"
        "${profile_dir}/syslinux/archiso_pxe-linux.cfg"
        "${profile_dir}/syslinux/archiso_sys-linux.cfg"
    )

    for config_file in "${boot_configs[@]}"; do
        [[ -f "${config_file}" ]] || die "Missing boot configuration: ${config_file}"
        grep -Fq "/${kernel_image}" "${config_file}" \
            || die "${config_file} does not reference ${kernel_image}"
        grep -Fq "/${initramfs_image}" "${config_file}" \
            || die "${config_file} does not reference ${initramfs_image}"
    done

    grep -Fxq 'ergenctl' "${packages_file}" \
        || die "The ErgenCTL package is not listed"
    grep -Fxq 'ergenos-keyring' "${packages_file}" \
        || die "The ErgenOS keyring package is not listed"
    grep -Fxq 'ergenos-welcome' "${packages_file}" \
        || die "The ErgenOS Welcome package is not listed"
    grep -Fxq 'ergenos-theme' "${packages_file}" \
        || die "The ErgenOS desktop theme package is not listed"
    grep -Fxq 'ergenpac' "${packages_file}" \
        || die "The ErgenPac package is not listed"
    grep -Fxq 'python' "${packages_file}" \
        || die "The python runtime required by ErgenCTL is not listed"
    grep -Fxq 'pciutils' "${packages_file}" \
        || die "pciutils required for graphics hardware detection is not listed"
    grep -Fxq 'switcheroo-control' "${packages_file}" \
        || die "switcheroo-control required for hybrid graphics is not listed"
    grep -Fxq 'power-profiles-daemon' "${packages_file}" \
        || die "power-profiles-daemon required for shared GNOME and Hyprland power profiles is not listed"
    grep -Fq 'name: "switcheroo-control.service"' \
        "${profile_dir}/airootfs/etc/calamares/modules/services-systemd.conf" \
        || die "switcheroo-control.service is not enabled by Calamares"
    grep -Fq 'name: "power-profiles-daemon.service"' \
        "${profile_dir}/airootfs/etc/calamares/modules/services-systemd.conf" \
        || die "power-profiles-daemon.service is not enabled by Calamares"
    grep -Fxq "BUILD_ID=\"${version}\"" "${profile_dir}/airootfs/etc/os-release" \
        || die "os-release BUILD_ID does not match VERSION"
    grep -Fq "shortVersion: \"${version}\"" \
        "${profile_dir}/airootfs/etc/calamares/branding/ergenos/branding.desc" \
        || die "Calamares shortVersion does not match VERSION"
    grep -Fxq 'SigLevel = Required' "${profile_dir}/pacman.conf" \
        || die "The ErgenOS repository must require signatures"
    grep -Fxq 'Server = https://ergenossw.github.io/ErgenOS-Repo/$arch' "${profile_dir}/pacman.conf" \
        || die "The public ErgenOS repository is missing from pacman.conf"

    printf 'Profile validation passed. Kernel: %s\n' "${kernel_package}"
}

package_dirs=(
    packages/calamares
    packages/ergenctl
    packages/ergenos-appimage
    packages/ergenos-keyring
    packages/ergenos-theme
    packages/ergenos-welcome
    packages/ergenpac
    packages/gnome-shell-extension-blur-my-shell
    packages/gnome-shell-extension-dash-to-dock
    packages/gnome-shell-extension-gtk4-desktop-icons-ng
)

build_local_repository() {
    mkdir -p "${repo_dir}"

    # The repository directory is a reusable package cache, but its indexes are
    # build output. Recreate them on every run so an interrupted older build
    # cannot leave database entries pointing at packages repo-add already
    # removed while replacing superseded versions.
    rm -f -- \
        "${repo_dir}/ergenos.db" \
        "${repo_dir}/ergenos.db.tar.zst" \
        "${repo_dir}/ergenos.db.tar.zst.old" \
        "${repo_dir}/ergenos.files" \
        "${repo_dir}/ergenos.files.tar.zst" \
        "${repo_dir}/ergenos.files.tar.zst.old"

    for relative_dir in "${package_dirs[@]}"; do
        package_dir="${project_root}/${relative_dir}"
        [[ -d "${package_dir}" ]] || die "Missing local package directory: ${relative_dir}"

        mapfile -t package_files < <(
            cd "${package_dir}"
            makepkg --packagelist | grep -v -- '-debug-'
        )
        ((${#package_files[@]} > 0)) || die "No package outputs declared by ${relative_dir}"

        needs_build="${rebuild_packages}"
        for package_file in "${package_files[@]}"; do
            if [[ ! -f "${package_file}" ]]; then
                needs_build=true
            fi
        done

        if [[ "${needs_build}" == true ]]; then
            printf 'Building %s\n' "${relative_dir}"
            makepkg_args=(-s --needed --noconfirm)
            if [[ "${skip_package_checks}" == true ]]; then
                makepkg_args+=(--nocheck)
            fi
            if [[ "${rebuild_packages}" == true ]]; then
                makepkg_args+=(--force)
            fi
            (cd "${package_dir}" && makepkg "${makepkg_args[@]}")
        else
            printf 'Reusing built package from %s\n' "${relative_dir}"
        fi

        for package_file in "${package_files[@]}"; do
            cp -f -- "${package_file}" "${repo_dir}/"
        done

        if [[ "${install_ci_build_dependencies}" == true && "${relative_dir}" == packages/ergenctl ]]; then
            printf 'Installing ErgenCTL as a build dependency in the disposable CI environment\n'
            sudo pacman -U --needed --noconfirm -- "${package_files[@]}"
        fi
    done

    mapfile -t repo_packages < <(
        find "${repo_dir}" -maxdepth 1 -type f -name '*.pkg.tar.*' ! -name '*-debug-*' -print | sort
    )
    ((${#repo_packages[@]} > 0)) || die "No packages found for the local repository"
    repo-add -R "${repo_dir}/ergenos.db.tar.zst" "${repo_packages[@]}"

    # repo-add -R removes superseded package files. Refresh the list so later
    # validation never references files that were removed from the repository.
    mapfile -t repo_packages < <(
        find "${repo_dir}" -maxdepth 1 -type f -name '*.pkg.tar.*' ! -name '*-debug-*' -print | sort
    )
}

create_pacman_config() {
    mkdir -p "${pacman_cache_dir}"
    chmod 1777 "${pacman_cache_dir}"
    pacman_config="$(mktemp --tmpdir ergenos-pacman.XXXXXX.conf)"
    sed \
        -e '/^\[ergenos\]$/,/^Server = / s/^SigLevel = Required$/SigLevel = Optional TrustAll/' \
        -e "s|^Server = https://ergenossw.github.io/ErgenOS-Repo/\$arch$|Server = file://${repo_dir}|" \
        -e "s|^#CacheDir[[:space:]]*=.*$|CacheDir = ${pacman_cache_dir}|" \
        "${profile_dir}/pacman.conf" > "${pacman_config}"
    grep -Fxq "Server = file://${repo_dir}" "${pacman_config}" \
        || die "Failed to configure the local ErgenOS repository"
    grep -Fxq "CacheDir = ${pacman_cache_dir}" "${pacman_config}" \
        || die "Failed to configure the isolated Pacman cache"
}

validate_package_resolution() {
    printf 'Validating package availability...\n'
    mapfile -t requested_packages < <(grep -Ev '^[[:space:]]*(#|$)' "${packages_file}")
    mapfile -t local_package_names < <(
        for package_file in "${repo_packages[@]}"; do
            pacman -Qp -- "${package_file}" | awk '{print $1}'
        done | sort -u
    )

    official_packages=()
    for package_name in "${requested_packages[@]}"; do
        is_local=false
        for local_package_name in "${local_package_names[@]}"; do
            if [[ "${package_name}" == "${local_package_name}" ]]; then
                is_local=true
                break
            fi
        done
        if [[ "${is_local}" == false ]]; then
            official_packages+=("${package_name}")
        fi
    done

    pacman -Sp --print-format '%n' -- "${official_packages[@]}" >/dev/null \
        || die "One or more official packages cannot be resolved"
    for local_package_name in "${local_package_names[@]}"; do
        printf '%s\n' "${requested_packages[@]}" | grep -Fxq "${local_package_name}" \
            || die "Local package is built but missing from packages.x86_64: ${local_package_name}"
    done
    printf 'Package validation passed: %d packages requested.\n' "${#requested_packages[@]}"
}

validate_gnome_extensions() {
    local extension_spec package_name extension_uuid package_file metadata_json
    local extension_specs=(
        'gnome-shell-extension-blur-my-shell:blur-my-shell@aunetx'
        'gnome-shell-extension-dash-to-dock:dash-to-dock@micxgx.gmail.com'
        'gnome-shell-extension-gtk4-desktop-icons-ng:gtk4-ding@smedius.gitlab.com'
    )

    printf 'Validating bundled GNOME extensions for GNOME Shell %s...\n' "${gnome_shell_major}"
    for extension_spec in "${extension_specs[@]}"; do
        package_name="${extension_spec%%:*}"
        extension_uuid="${extension_spec#*:}"
        package_file=""

        for candidate in "${repo_packages[@]}"; do
            if [[ "$(pacman -Qp -- "${candidate}" | awk '{print $1}')" == "${package_name}" ]]; then
                package_file="${candidate}"
                break
            fi
        done
        [[ -n "${package_file}" ]] || die "Missing local GNOME extension package: ${package_name}"

        metadata_json="$(
            bsdtar -xOf "${package_file}" \
                "usr/share/gnome-shell/extensions/${extension_uuid}/metadata.json"
        )" || die "Cannot read metadata.json from ${package_name}"

        python3 -c '
import json
import sys

required = sys.argv[1]
package_name = sys.argv[2]
metadata = json.load(sys.stdin)
supported = [str(version) for version in metadata.get("shell-version", [])]
if required not in supported:
    raise SystemExit(
        f"{package_name} does not support GNOME Shell {required}; "
        f"declared versions: {supported}"
    )
' "${gnome_shell_major}" "${package_name}" <<<"${metadata_json}" \
            || die "Incompatible GNOME extension package: ${package_name}"
    done
    printf 'GNOME extension compatibility validation passed.\n'
}

validate_calamares_package() {
    local package_file=""
    local candidate

    printf 'Validating Calamares runtime dependencies...\n'
    for candidate in "${repo_packages[@]}"; do
        if [[ "$(pacman -Qp -- "${candidate}" | awk '{print $1}')" == "calamares" ]]; then
            package_file="${candidate}"
            break
        fi
    done
    [[ -n "${package_file}" ]] || die "Missing local Calamares package"

    bsdtar -xOf "${package_file}" .PKGINFO | grep -Fxq 'depend = kcrash' \
        || die "Calamares package does not declare the kcrash runtime dependency"
    printf 'Calamares runtime dependency validation passed.\n'
}

validate_iso() {
    [[ -s "${iso_path}" ]] || die "Expected ISO was not created: ${iso_path}"
    iso_size="$(stat -c '%s' "${iso_path}")"
    ((iso_size >= 500000000)) || die "Generated ISO is unexpectedly small: ${iso_size} bytes"

    iso_listing="$(xorriso -indev "${iso_path}" -find / -type f -exec lsdl 2>/dev/null)"
    grep -Fq "'/${installation_dir}/boot/${architecture}/${kernel_image}'" <<<"${iso_listing}" \
        || die "ISO does not contain ${kernel_image}"
    grep -Fq "'/${installation_dir}/boot/${architecture}/${initramfs_image}'" <<<"${iso_listing}" \
        || die "ISO does not contain ${initramfs_image}"
    grep -Fq "'/loader/entries/01-archiso-linux.conf'" <<<"${iso_listing}" \
        || die "ISO does not contain the primary UEFI loader entry"

    postcheck_dir="$(mktemp -d --tmpdir ergenos-postcheck.XXXXXX)"
    xorriso -osirrox on -indev "${iso_path}" \
        -extract /loader/entries/01-archiso-linux.conf "${postcheck_dir}/loader.conf" \
        >/dev/null 2>&1
    grep -Fq "/${installation_dir}/boot/${architecture}/${kernel_image}" "${postcheck_dir}/loader.conf" \
        || die "Primary UEFI loader entry points to the wrong kernel"
    grep -Fq "/${installation_dir}/boot/${architecture}/${initramfs_image}" "${postcheck_dir}/loader.conf" \
        || die "Primary UEFI loader entry points to the wrong initramfs"

    printf 'ISO validation passed: %s\n' "${iso_path}"
}

write_checksums() {
    (
        cd "${output_dir}"
        sha256sum "$(basename -- "${iso_path}")" > SHA256SUMS
    )
    printf 'Checksum written to %s/SHA256SUMS\n' "${output_dir}"
}

write_release_parts() {
    mkdir -p "${release_dir}"
    part_prefix="${release_dir}/$(basename -- "${iso_path}").part-"
    [[ ! -e "${part_prefix}00" && ! -e "${part_prefix}01" ]] \
        || die "Release parts already exist in ${release_dir}"

    split -d -a 2 -n 2 "${iso_path}" "${part_prefix}"
    iso_name="$(basename -- "${iso_path}")"
    {
        sha256sum "${iso_path}" | awk -v name="${iso_name}" '{print $1 "  " name}'
        sha256sum "${part_prefix}00" | awk -v name="${iso_name}.part-00" '{print $1 "  " name}'
        sha256sum "${part_prefix}01" | awk -v name="${iso_name}.part-01" '{print $1 "  " name}'
    } > "${release_dir}/SHA256SUMS"
    printf 'Release assets written to %s\n' "${release_dir}"
}

validate_profile
build_local_repository
create_pacman_config
validate_package_resolution
validate_gnome_extensions
validate_calamares_package

if [[ "${validate_only}" == true ]]; then
    printf 'Validation completed successfully. No ISO was built.\n'
    exit 0
fi

[[ ! -e "${iso_path}" ]] || die "Output ISO already exists: ${iso_path}"
if [[ -e "${work_dir}" ]]; then
    [[ -d "${work_dir}" && -z "$(find "${work_dir}" -mindepth 1 -maxdepth 1 -print -quit)" ]] \
        || die "Work directory already exists and is not empty: ${work_dir}"
fi

mkdir -p "${output_dir}"
printf 'Building ErgenOS %s\n' "${version}"
printf 'Work directory: %s\n' "${work_dir}"
printf 'Output directory: %s\n' "${output_dir}"

sudo mkarchiso -v -r \
    -C "${pacman_config}" \
    -w "${work_dir}" \
    -o "${output_dir}" \
    "${profile_dir}"

validate_iso
write_checksums
if [[ "${create_release_parts}" == true ]]; then
    write_release_parts
fi

printf 'Build completed successfully.\n'
