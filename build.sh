#!/bin/bash

set -e

mkosi_rootfs='mkosi.rootfs'
image_dir='images'
image_mnt='mnt_image'
date=$(date +%Y%m%d)
de_name="${1:-}"
mkosi_profile=""
os_release='fedora-45'
release_type='beta-prerelease'
default_user='udhayakumar'
default_password='147147'

get_de_name() {
    echo "### Flavor:"
    case "$de_name" in
        tty)
            echo "### tty chosen"
            mkosi_profile=""
            ;;
        plasma)
            echo "### KDE Plasma chosen"
            mkosi_profile="plasma"
            ;;
        plasma-mobile)
            echo "### KDE Plasma mobile chosen"
            mkosi_profile="plasma-mobile"
            ;;
        gnome)
            echo "### Gnome chosen"
            mkosi_profile="gnome"
            ;;
        custom)
            echo "### Custom profile chosen"
            mkosi_profile="custom"
            ;;
        *)
            echo "### Invalid DE: $de_name, defaulting to Gnome ..."
            mkosi_profile="gnome"
            ;;
    esac
}

get_de_name

next_revision() {
    local base="$1"
    local max=0
    local n

    shopt -s nullglob
    for d in "$image_dir/${base}-"*; do
        [[ -d "$d" ]] || continue
        n="${d##*-}"
        [[ "$n" =~ ^[0-9]+$ ]] || continue
        (( n > max )) && max="$n"
    done
    shopt -u nullglob

    echo $((max + 1))
}

base_name="pipa-${os_release}-${mkosi_profile}-${date}-${release_type}"
image_revision="$(next_revision "$base_name")"

image_name="${base_name}-${image_revision}"

# this has to match the volume_id in installer_data.json
ROOTFS_UUID=$(cat /proc/sys/kernel/random/uuid)

if [ "$(whoami)" != 'root' ]; then
    echo "You must be root to run this script."
    exit 1
fi

mkdir -p "$image_mnt" "$mkosi_rootfs" "$image_dir/$image_name"

mkosi_create_rootfs() {
    umount_image
    mkosi clean
    rm -rf .mkosi*
    if [[ -n "$mkosi_profile" ]]; then
        mkosi --profile "$mkosi_profile"
    else
        mkosi
    fi
    # not sure how/why this directory is being created by mkosi
    rm -rf $mkosi_rootfs/root/pipa-fedora-builder
}

mount_image() {
    # get last modified image
    image_path=$(find $image_dir -maxdepth 1 -type d | grep -E "/pipa-${os_release}-${mkosi_profile}-[0-9]{8}-${release_type}-[0-9]+$" | sort | tail -1)

    [[ -z $image_path ]] && echo -n "image not found in $image_dir\nexiting..." && exit

    [[ -z "$(findmnt -n $image_mnt)" ]] && mount -o loop "$image_path"/root.img $image_mnt
}

umount_image() {
    if [ ! "$(findmnt -n $image_mnt)" ]; then
        return
    fi

    [[ -n "$(findmnt -n $image_mnt)" ]] && umount $image_mnt
}

# ./build.sh mount
#  or
# ./build.sh umount
#  to mount or unmount an image (that was previously created by this script) to/from mnt_image/
if [[ $1 == 'mount' ]]; then
    mount_image
    exit
elif [[ $1 == 'umount' ]] || [[ $1 == 'unmount' ]]; then
    umount_image
    exit
fi

# RustDesk isn't in the Fedora repos; install the aarch64 RPM from its latest GitHub release
# Pinned version + checksum: the RPM isn't GPG-signed, so never install
# whatever "latest" happens to be. Bump both together when updating.
rustdesk_version='1.5.0'
rustdesk_sha256='1b436234e51ca59bfd3beba6ba81096be13a22a7e2f8b94bd45218b8c77e5e13'
install_rustdesk() {
    local url="https://github.com/rustdesk/rustdesk/releases/download/${rustdesk_version}/rustdesk-${rustdesk_version}-0.aarch64.rpm"
    echo "### Downloading $url"
    curl -fsSL -o "$image_mnt/var/tmp/rustdesk.rpm" "$url" || return 1
    echo "${rustdesk_sha256}  $image_mnt/var/tmp/rustdesk.rpm" | sha256sum -c - || {
        echo "### ERROR: RustDesk checksum mismatch"; rm -f "$image_mnt/var/tmp/rustdesk.rpm"; return 1; }
    arch-chroot $image_mnt dnf -y install /var/tmp/rustdesk.rpm
    local rc=$?
    rm -f "$image_mnt/var/tmp/rustdesk.rpm"
    return $rc
}

# Check the finished root filesystem so a silently failed step shows up as a
# failed build (critical) or a warning in build-report.txt (optional).
verify_image() {
    local report="$image_dir/$image_name/build-report.txt" fail=0
    check() {  # check <critical|optional> <description> <command...>
        local level=$1 desc=$2; shift 2
        if "$@" >/dev/null 2>&1; then echo "OK       $desc"
        elif [[ $level == critical ]]; then echo "FAILED   $desc"; fail=1
        else echo "MISSING  $desc (optional)"; fi
    }
    rpmq() { arch-chroot $image_mnt rpm -q "$@"; }
    enabled() { arch-chroot $image_mnt systemctl is-enabled "$1"; }
    {
        echo "Build report: $image_name"
        check critical "user $default_user exists"          arch-chroot $image_mnt id "$default_user"
        check critical "boot image built"                   compgen -G "$image_mnt/boot/boot-*.img"
        check critical "known-good boot image saved"        test -s "$image_mnt/boot/pipa-known-good/boot.img"
        check critical "NetworkManager enabled"             enabled NetworkManager.service
        check critical "sshd enabled"                       enabled sshd.service
        check critical "root SSH login disabled"            test -f "$image_mnt/etc/ssh/sshd_config.d/50-pipa.conf"
        if [[ "$mkosi_profile" == gnome ]]; then
            check critical "gdm enabled"                        enabled gdm.service
            check critical "sensor packages"                    rpmq iio-sensor-proxy pipa-sensors hexagonrpc libssc
            check critical "pipa-sensor-restart removed"        bash -c "! arch-chroot $image_mnt rpm -q pipa-sensor-restart"
            check critical "accelerometer udev rule"            test -f "$image_mnt/etc/udev/rules.d/99-pipa-accel.rules"
            check critical "hexagonrpcd-sdsp enabled"           enabled hexagonrpcd-sdsp.service
            check critical "sensor monitor enabled"             enabled pipa-sensors-monitor.service
            check critical "sensor boot check enabled"          enabled pipa-sensors-watchdog.timer
            check critical "resume hook installed"              test -x "$image_mnt/usr/lib/systemd/system-sleep/pipa-sensors"
            check critical "pipa-doctor installed"              test -x "$image_mnt/usr/bin/pipa-doctor"
            check critical "GSettings defaults compiled"        grep -q orientation-lock "$image_mnt/usr/share/glib-2.0/schemas/90-pipa-defaults.gschema.override"
            check optional "RustDesk"                           rpmq rustdesk
            check optional "LibreOffice / VLC / Wireshark / GParted" rpmq libreoffice-writer vlc wireshark gparted
            check optional "GSConnect / Papers / Dia / Remmina" rpmq gnome-shell-extension-gsconnect papers dia remmina
        fi
    } > "$report"
    cat "$report"
    if (( fail )); then echo "### ERROR: image verification failed, see $report"; exit 1; fi
}

make_image() {
    # if  $image_mnt is mounted, then unmount it
    umount_image
    echo "## Making image $image_name"
    echo '### Cleaning up'
    rm -rf $mkosi_rootfs/var/cache/dnf/*
    rm -rf "$image_dir/$image_name/*"

    ############# create root.img #############
    echo '### Calculating root image size'
    size=$(du -BM -s --exclude=$mkosi_rootfs/boot $mkosi_rootfs | cut -dM -f1)
    echo "### Root Image size: $size MiB"
    # extra 512 MiB headroom for packages installed after sizing (RustDesk)
    size=$(($size + ($size / 8) + 1024))
    echo "### Root Padded size: $size MiB"
    truncate -s ${size}M "$image_dir/$image_name/root.img"

    ###### create rootfs filesystem on root.img ######
    echo '### Creating rootfs ext4 filesystem on root.img '
    MKE2FS_DEVICE_PHYS_SECTSIZE=4096 MKE2FS_DEVICE_SECTSIZE=4096 mkfs.ext4 -U "$ROOTFS_UUID" -L 'fedora_pipa' "$image_dir/$image_name/root.img"

    echo '### Loop mounting root.img'
    mount -o loop "$image_dir/$image_name/root.img" "$image_mnt"
    
    echo '### Copying files'
    rsync -aHAX --exclude '/tmp/*' --exclude '/boot/efi' --exclude '/efi' --exclude '/home/*' $mkosi_rootfs/ $image_mnt
    # this should be empty, but just in case
    rsync -aHAX $mkosi_rootfs/home/ $image_mnt/home
    umount $image_mnt
    echo '### Loop mounting rootfs root subvolume'
    mount -o loop "$image_dir/$image_name/root.img" "$image_mnt"

    # echo '### Setting uuid for rootfs partition in /etc/fstab'
    sed -i "s/ROOTFS_UUID_PLACEHOLDER/$ROOTFS_UUID/" "$image_mnt/etc/fstab"

    # echo '### Setting uuid for rootfs partition in /etc/cmdline'
    sed -i "s/ROOTFS_UUID_PLACEHOLDER/$ROOTFS_UUID/" "$image_mnt/etc/cmdline"

    # remove resolv.conf symlink -- this causes issues with arch-chroot
    rm -f $image_mnt/etc/resolv.conf
    echo "nameserver 1.1.1.1" > $image_mnt/etc/resolv.conf

    # --- Custom pipa kernel swap-in (pmOS patch stack rebased onto vanilla) ---
    # Pulled in from COPR via pipa-metapkg by default. Replace it with our own
    # RPM before dracut/kernel-install run, so only one kernel dir exists under
    # /usr/lib/modules when build.sh scans for it below.
    if [ -n "${CUSTOM_KERNEL_RPM:-}" ]; then
        echo '### Removing COPR-provided kernel'
        # TODO: confirm the actual installed package name -- pipa-metapkg pulls
        # it in transitively via COPR, verify with:
        #   arch-chroot $image_mnt rpm -qa | grep -i kernel
        arch-chroot $image_mnt rpm -e --nodeps kernel-xiaomi-pipa 2>&1 || true

        echo '### Installing custom kernel RPM'
        cp "$CUSTOM_KERNEL_RPM" "$image_mnt/tmp/custom-kernel.rpm"
        arch-chroot $image_mnt rpm -i --nodeps /tmp/custom-kernel.rpm
        rm -f "$image_mnt/tmp/custom-kernel.rpm"
    fi

    echo -e '\n### Generating Initramfs'
    arch-chroot $image_mnt dracut --force --regenerate-all --verbose

    # Dirty patch: reinstalling kernel
    echo '### Reinstalling kernel'
    local kernel_path="$(arch-chroot $image_mnt bash -c 'find /usr/lib/modules/* -maxdepth 0 -type d')"
    arch-chroot $image_mnt kernel-install add "$(basename "$kernel_path")" "${kernel_path}/vmlinuz" --verbose

    # kernel updates flash the boot partition directly; keep the shipped boot
    # image so a bad update can be undone with fastboot (see pipa-boot-restore)
    mkdir -p "$image_mnt/boot/pipa-known-good"
    cp "$(ls $image_mnt/boot/boot-*.img | head -n1)" "$image_mnt/boot/pipa-known-good/boot.img"

    echo "### Enabling system services"
    # echo "### DEBUG: NetworkManager.service"
    arch-chroot $image_mnt systemctl enable NetworkManager.service
    # echo "### DEBUG: sshd.service"
    arch-chroot $image_mnt systemctl enable sshd.service
    # echo "### DEBUG: systemd-resolved.service"
    arch-chroot $image_mnt systemctl enable systemd-resolved.service
    # echo "### DEBUG: qbootctl.service"
    arch-chroot $image_mnt systemctl enable qbootctl.service
    # echo "### DEBUG: bootmac-bluetooth.service"
    arch-chroot $image_mnt systemctl enable bootmac-bluetooth.service
    # echo "### DEBUG: tuned.service"
    arch-chroot $image_mnt systemctl enable tuned.service
    # echo "### DEBUG: tuned-ppd.service"
    arch-chroot $image_mnt systemctl enable tuned-ppd.service
    echo "### Enabling sensors (auto screen rotation)"
    # pipa-sensor-restart's resume hook restarts the sensor services 2s after
    # wake without waiting for the hub, and collides with pipa-sensors-resume
    # (minutes of restart loops). Remove it and keep dnf from bringing it back.
    arch-chroot $image_mnt rpm -e --nodeps pipa-sensor-restart 2>/dev/null || true
    rm -f "$image_mnt/usr/lib/systemd/system-sleep/pipa-sensor-restart"
    [[ -s "$image_mnt/etc/dnf/dnf.conf" ]] || echo '[main]' > "$image_mnt/etc/dnf/dnf.conf"
    grep -q '^excludepkgs=.*pipa-sensor-restart' "$image_mnt/etc/dnf/dnf.conf" \
        || echo 'excludepkgs=pipa-sensor-restart' >> "$image_mnt/etc/dnf/dnf.conf"
    arch-chroot $image_mnt systemctl enable hexagonrpcd-sdsp.service
    # iio-sensor-proxy is normally started by udev; enable it too in case it isn't
    arch-chroot $image_mnt systemctl enable iio-sensor-proxy.service || true
    chmod 755 "$image_mnt/usr/lib/systemd/system-sleep/pipa-sensors"
    chmod 755 "$image_mnt/usr/libexec/pipa-sensors-resume"
    chmod 755 "$image_mnt/usr/libexec/pipa-sensors-watchdog"
    chmod 755 "$image_mnt/usr/libexec/pipa-sensors-monitor"
    arch-chroot $image_mnt systemctl enable pipa-sensors-watchdog.timer
    arch-chroot $image_mnt systemctl enable pipa-sensors-monitor.service
    chmod 755 "$image_mnt/usr/bin/pipa-sensor-check" "$image_mnt/usr/bin/pipa-doctor" "$image_mnt/usr/bin/pipa-boot-restore"
    echo "### Setting default systemd target"
    if [[ -n "$mkosi_profile" ]]; then
        arch-chroot "$image_mnt" systemctl set-default graphical.target
    else
        arch-chroot "$image_mnt" systemctl set-default multi-user.target
    fi
    echo "### Enabling Desktop services"
    if [[ "$mkosi_profile" == "plasma" ]]; then
        arch-chroot $image_mnt systemctl enable --force plasmalogin.service
    elif [[ "$mkosi_profile" == "plasma-mobile" ]]; then
        arch-chroot $image_mnt systemctl enable --force plasmalogin.service
    elif [[ "$mkosi_profile" == "gnome" ]]; then
        arch-chroot $image_mnt systemctl enable gdm.service
    fi

    echo "### Disabling systemd-firstboot"
    arch-chroot $image_mnt rm -f /usr/lib/systemd/system/sysinit.target.wants/systemd-firstboot.service

    echo "### Setting permission"
    arch-chroot $image_mnt find /etc/skel -type d -exec chmod 755 {} \;
    arch-chroot $image_mnt find /etc/skel -type f -exec chmod 644 {} \;
    # dirs need the execute bit, and the files must belong to the greeter user,
    # otherwise the login screen can't read its rotated monitor config
    if [[ -d "$image_mnt/var/lib/gdm/.config" ]]; then
        arch-chroot $image_mnt find /var/lib/gdm/.config -type d -exec chmod 755 {} \;
        arch-chroot $image_mnt find /var/lib/gdm/.config -type f -exec chmod 644 {} \;
        arch-chroot $image_mnt bash -c 'id gdm &>/dev/null && chown -R gdm:gdm /var/lib/gdm/.config || true'
    fi
    # newer GDM runs the greeter as a dynamic user that reads this path instead
    if [[ -d "$image_mnt/var/lib/gdm/seat0" ]]; then
        arch-chroot $image_mnt find /var/lib/gdm/seat0 -type d -exec chmod 755 {} \;
        arch-chroot $image_mnt find /var/lib/gdm/seat0 -type f -exec chmod 644 {} \;
    fi
    chmod 644 "$image_mnt/etc/xdg/monitors.xml"

    if [[ "$mkosi_profile" == plasma* ]]; then
        echo "### Applying screen rotation to the Plasma login screen"
        arch-chroot $image_mnt bash -c '
            home=$(getent passwd plasmalogin | cut -d: -f6)
            [[ -n "$home" ]] || exit 0
            install -d -m 755 -o plasmalogin -g plasmalogin "$home/.config"
            install -m 644 -o plasmalogin -g plasmalogin /etc/skel/.config/kwinoutputconfig.json "$home/.config/kwinoutputconfig.json"
        '
    fi

    echo "### Creating default user and setting fish as their shell"
    arch-chroot $image_mnt useradd -m -G audio,video,wheel "$default_user"
    echo "$default_user:$default_password" | arch-chroot $image_mnt chpasswd
    arch-chroot $image_mnt chsh -s /bin/fish "$default_user"
    # let the user capture with Wireshark without sudo
    arch-chroot $image_mnt bash -c "getent group wireshark >/dev/null && usermod -aG wireshark $default_user || true"
    # the default passwords are published in the README: make both expire so
    # they must be changed at first login (GDM and SSH both prompt for it)
    arch-chroot $image_mnt chage -d 0 "$default_user"
    arch-chroot $image_mnt chage -d 0 root
    arch-chroot $image_mnt chmod +x "/home/$default_user/post-install"
    arch-chroot $image_mnt chmod +x "/home/$default_user/niri-install"

    if [[ -d "$image_mnt/usr/share/glib-2.0/schemas" ]]; then
        echo "### Compiling GSettings schemas (dark mode default)"
        arch-chroot $image_mnt glib-compile-schemas /usr/share/glib-2.0/schemas
    fi

    if [[ -d "$image_mnt/etc/dconf/db/gdm.d" ]] && [[ -x "$image_mnt/usr/bin/dconf" ]]; then
        echo "### Updating dconf databases (login screen settings)"
        arch-chroot $image_mnt dconf update
    fi

    # some packaged extensions (e.g. screen-rotate) ship schemas/ without
    # gschemas.compiled, so their settings dialog fails to open
    for schema_dir in "$image_mnt"/usr/share/gnome-shell/extensions/*/schemas; do
        [[ -d "$schema_dir" ]] || continue
        echo "### Compiling extension schemas in ${schema_dir#$image_mnt}"
        arch-chroot $image_mnt glib-compile-schemas "${schema_dir#$image_mnt}"
    done

    if [[ "$mkosi_profile" == "gnome" ]]; then
        echo "### Installing RustDesk"
        install_rustdesk || echo "### WARNING: RustDesk install failed, skipping"
    fi
    
    # echo "### SElinux labeling filesystem"
    # arch-chroot $image_mnt setfiles -F -p -c /etc/selinux/targeted/policy/policy.* -e /proc -e /sys -e /dev /etc/selinux/targeted/contexts/files/file_contexts /
    # arch-chroot $image_mnt setfiles -F -p -c /etc/selinux/targeted/policy/policy.* -e /proc -e /sys -e /dev /etc/selinux/targeted/contexts/files/file_contexts /boot

    verify_image

    ###### post-install cleanup ######
    echo -e '\n### Cleanup'
    rm -rf $image_mnt/boot/lost+found/
    rm -f  $image_mnt/etc/kernel/{entry-token,install.conf}
    rm -f  $image_mnt/etc/dracut.conf.d/initial-boot.conf
    rm -f  $image_mnt/etc/yum.repos.d/mkosi*.repo
    rm -f  $image_mnt/var/lib/systemd/random-seed
    rm -f $image_mnt/etc/resolv.conf
    arch-chroot $image_mnt ln -s ../run/systemd/resolve/stub-resolv.conf /etc/resolv.conf

    echo -e '\n### Copying boot image'
    #echo "### Debug: /boot contents"
    #ls -lah "$image_mnt/boot"

    cp $image_mnt/boot/boot*.img $image_dir/$image_name/boot.img

    echo '### Adding flash scripts'
    install -m 755 flash/flash.sh "$image_dir/$image_name/flash.sh"
    install -m 644 flash/flash.bat "$image_dir/$image_name/flash.bat"

    echo -e '\n### Unmounting rootfs subvolumes'
    umount $image_mnt

    echo -e '\n### Compressing'
    rm -f $image_dir/"$image_name".zip
    pushd $image_dir/"$image_name" > /dev/null
    zip -r -9 ../"$image_name".zip .
    popd > /dev/null

    echo '### Done'
}

[[ $(command -v getenforce) ]] && setenforce 0 || echo "Selinux Disabled"
mkosi_create_rootfs
make_image