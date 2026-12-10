#!/usr/bin/env bash
# build-recovery.sh
# Constroi o "Pires Recovery": uma ISO leve, so em modo texto, com um menu de
# resgate (backup, restaurar, consertar boot, particoes, recuperar arquivos).
# Roda dentro de um container Debian 12 (bookworm) no GitHub Actions.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

echo ">> Instalando as ferramentas de build..."
apt-get update
apt-get install -y live-build debootstrap squashfs-tools xorriso cpio \
  syslinux syslinux-common isolinux mtools dosfstools \
  grub-efi-amd64-bin grub-pc-bin ca-certificates

rm -rf recovery-build
mkdir recovery-build
cd recovery-build

echo ">> Configurando o live-build..."
lb config \
  --distribution bookworm \
  --architectures amd64 \
  --archive-areas "main contrib non-free non-free-firmware" \
  --binary-images iso-hybrid \
  --debian-installer none \
  --memtest none \
  --apt-indices false \
  --iso-application "Pires Recovery" \
  --iso-volume "PIRES_RECOVERY" \
  --iso-publisher "Pires Project" \
  --image-name "Pires-Recovery" \
  --bootappend-live "boot=live components locales=pt_BR.UTF-8 keyboard-layouts=br timezone=America/Sao_Paulo hostname=pires-recovery"

mkdir -p config/package-lists
mkdir -p config/includes.chroot/usr/local/bin
mkdir -p config/includes.chroot/etc/profile.d

# ---------------------------------------------------------
# Programas que vao dentro do Pires Recovery
# ---------------------------------------------------------
cat > config/package-lists/recovery.list.chroot <<'EOF'
dialog
sudo
less
nano
partclone
parted
gdisk
ntfs-3g
exfatprogs
dosfstools
btrfs-progs
xfsprogs
testdisk
smartmontools
efibootmgr
pciutils
usbutils
network-manager
wpasupplicant
w3m
firmware-iwlwifi
firmware-realtek
firmware-atheros
firmware-brcm80211
locales
console-setup
keyboard-configuration
EOF

# Mensagem de boas-vindas na tela de login
cat > config/includes.chroot/etc/issue <<'EOF'

  Pires Recovery  -  modo de resgate

EOF

# Abre o menu sozinho no primeiro terminal (tty1)
cat > config/includes.chroot/etc/profile.d/pires-recovery.sh <<'EOF'
if [ "$(tty 2>/dev/null)" = "/dev/tty1" ] && [ -z "${PIRES_MENU_STARTED:-}" ]; then
  export PIRES_MENU_STARTED=1
  sudo /usr/local/bin/pires-recovery
fi
EOF

# ---------------------------------------------------------
# O MENU (estilo TWRP)
# ---------------------------------------------------------
cat > config/includes.chroot/usr/local/bin/pires-recovery <<'MENU_EOF'
#!/bin/bash
# Pires Recovery - menu de resgate

BT="Pires Recovery"
LIVEDEV=$(findmnt -no SOURCE /run/live/medium 2>/dev/null)

# ---------- funcoes de ajuda ----------
ask()   { dialog --backtitle "$BT" "$@" 3>&1 1>&2 2>&3; }
msg()   { dialog --backtitle "$BT" --msgbox "$1" 12 68; }
pause() { echo; read -rp "Aperte Enter para voltar ao menu..." _; }

confirm_sim() {
  local r
  r=$(ask --inputbox "$1\n\nPara continuar, digite SIM (em maiusculo):" 14 68) || return 1
  [ "$r" = "SIM" ]
}

pick_partition() {
  local items=() line desc
  while read -r line; do
    eval "$line"
    [ "$TYPE" = "part" ] || continue
    desc="$SIZE ${FSTYPE:-?} $LABEL"
    [ "$NAME" = "$LIVEDEV" ] && desc="$desc [PENDRIVE DE RESGATE]"
    items+=("$NAME" "$desc")
  done < <(lsblk -pPno NAME,SIZE,FSTYPE,LABEL,TYPE)
  if [ ${#items[@]} -eq 0 ]; then
    msg "Nao encontrei nenhuma particao."
    return 1
  fi
  ask --menu "$1" 22 76 12 "${items[@]}"
}

pick_disk() {
  local items=() line
  while read -r line; do
    eval "$line"
    [ "$TYPE" = "disk" ] || continue
    items+=("$NAME" "$SIZE $MODEL")
  done < <(lsblk -pPno NAME,SIZE,MODEL,TYPE)
  if [ ${#items[@]} -eq 0 ]; then
    msg "Nao encontrei nenhum disco."
    return 1
  fi
  ask --menu "$1" 18 76 8 "${items[@]}"
}

tool_for() {
  case "$1" in
    ntfs)            echo partclone.ntfs ;;
    ext2|ext3|ext4)  echo partclone.extfs ;;
    vfat)            echo partclone.vfat ;;
    exfat)           echo partclone.exfat ;;
    btrfs)           echo partclone.btrfs ;;
    xfs)             echo partclone.xfs ;;
    *)               return 1 ;;
  esac
}

# Abre o disco onde ficam os backups
mount_dest() {
  DEST_DEV=$(pick_partition "Em qual disco ficam os backups? (HD externo ou pendrive grande)") || return 1
  mkdir -p /mnt/destino
  umount /mnt/destino 2>/dev/null
  if ! mount "$DEST_DEV" /mnt/destino; then
    msg "Nao consegui abrir $DEST_DEV.\n\nSe for um disco do Windows, desligue o Windows por completo (nao reinicie) e tente de novo."
    return 1
  fi
}

# ---------- 1. Backup ----------
do_backup() {
  local SRC fs tool out
  SRC=$(pick_partition "Qual particao voce quer salvar (backup)?") || return
  fs=$(blkid -o value -s TYPE "$SRC")
  if ! tool=$(tool_for "$fs"); then
    msg "Ainda nao sei fazer backup desse tipo de particao (${fs:-desconhecido})."
    return
  fi
  mount_dest || return
  if [ "$DEST_DEV" = "$SRC" ]; then
    msg "A origem e o destino sao a mesma particao! Escolha outro disco para guardar o backup."
    umount /mnt/destino
    return
  fi
  out="/mnt/destino/$(basename "$SRC")-${fs}-$(date +%Y%m%d-%H%M).img.gz"
  clear
  echo ">> Salvando $SRC em $out"
  echo ">> Isso pode demorar. Nao tire nenhum disco ate terminar."
  echo
  if ( set -o pipefail; "$tool" -c -s "$SRC" -o - | gzip -1 > "$out" ); then
    sync
    echo; echo ">> PRONTO! Backup salvo."
  else
    rm -f "$out"
    echo; echo ">> DEU ERRO. Se for o Windows, desligue ele por completo (sem hibernar) e tente de novo."
  fi
  umount /mnt/destino
  pause
}

# ---------- 2. Restaurar ----------
do_restore() {
  local items=() f img name fs tool DST
  mount_dest || return
  for f in /mnt/destino/*.img.gz; do
    [ -e "$f" ] || continue
    items+=("$f" "$(du -h "$f" | cut -f1)")
  done
  if [ ${#items[@]} -eq 0 ]; then
    msg "Nao achei nenhum backup (*.img.gz) nesse disco."
    umount /mnt/destino
    return
  fi
  img=$(ask --menu "Qual backup voce quer restaurar?" 20 78 10 "${items[@]}") || { umount /mnt/destino; return; }
  name=$(basename "$img")
  IFS=- read -r _ fs _ <<< "$name"
  if ! tool=$(tool_for "$fs"); then
    msg "Nao entendi o tipo desse backup."
    umount /mnt/destino
    return
  fi
  DST=$(pick_partition "Em qual particao RESTAURAR? (tudo que estiver nela sera APAGADO)") || { umount /mnt/destino; return; }
  if [ "$DST" = "$DEST_DEV" ] || [ "$DST" = "$LIVEDEV" ]; then
    msg "Essa particao nao pode ser usada (e o disco dos backups ou o pendrive de resgate)."
    umount /mnt/destino
    return
  fi
  if ! confirm_sim "ATENCAO: vai APAGAR tudo em $DST e colocar o backup no lugar."; then
    umount /mnt/destino
    return
  fi
  umount "$DST" 2>/dev/null
  clear
  echo ">> Restaurando $name em $DST ..."
  echo
  if ( set -o pipefail; gzip -dc "$img" | "$tool" -r -s - -o "$DST" ); then
    sync
    echo; echo ">> PRONTO! Backup restaurado."
  else
    echo; echo ">> DEU ERRO na restauracao."
  fi
  umount /mnt/destino
  pause
}

# ---------- 3. Consertar o boot (GRUB) ----------
do_fix_boot() {
  local ROOT EFI DISK=""
  ROOT=$(pick_partition "Qual particao tem o Linux instalado (Pires/Ubuntu)? A principal, onde fica o /") || return
  umount -Rl /mnt/alvo 2>/dev/null
  mkdir -p /mnt/alvo
  if ! mount "$ROOT" /mnt/alvo; then
    msg "Nao consegui abrir $ROOT."
    return
  fi
  if [ ! -f /mnt/alvo/etc/default/grub ]; then
    msg "Nao achei o GRUB nessa particao. Tem certeza que e a do Linux?"
    umount -Rl /mnt/alvo
    return
  fi
  if [ -d /sys/firmware/efi ]; then
    EFI=$(pick_partition "Qual e a particao EFI? (tipo vfat, pequena, de uns 100 a 500 MB)") || { umount -Rl /mnt/alvo; return; }
    mkdir -p /mnt/alvo/boot/efi
    mount "$EFI" /mnt/alvo/boot/efi || { msg "Nao consegui abrir a EFI."; umount -Rl /mnt/alvo; return; }
  else
    DISK=$(pick_disk "Em qual DISCO instalar o GRUB? (o disco inteiro, onde o PC liga)") || { umount -Rl /mnt/alvo; return; }
  fi
  dialog --backtitle "$BT" --yesno "Vou reinstalar o GRUB (o menu que deixa escolher Windows ou Pires) e ligar a deteccao do Windows.\n\nContinuar?" 11 66 || { umount -Rl /mnt/alvo; return; }

  for d in dev proc sys run; do
    mount --rbind "/$d" "/mnt/alvo/$d"
  done

  cat > /mnt/alvo/tmp/pires-fix.sh <<'INNER_EOF'
#!/bin/bash
set -e
sed -i '/^#\?GRUB_DISABLE_OS_PROBER/d' /etc/default/grub
echo 'GRUB_DISABLE_OS_PROBER=false' >> /etc/default/grub
if [ -n "$PIRES_EFI" ]; then
  ID=grub
  [ -d /boot/efi/EFI/ubuntu ] && ID=ubuntu
  grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id="$ID" --recheck
else
  grub-install --recheck "$PIRES_DISK"
fi
update-grub
INNER_EOF
  chmod +x /mnt/alvo/tmp/pires-fix.sh

  clear
  echo ">> Reinstalando o GRUB..."
  echo
  if chroot /mnt/alvo env PIRES_EFI="$([ -d /sys/firmware/efi ] && echo 1)" PIRES_DISK="$DISK" bash /tmp/pires-fix.sh; then
    echo; echo ">> PRONTO! GRUB reinstalado. Procure por 'Windows' na lista acima."
  else
    echo; echo ">> DEU ERRO. Copie as ultimas linhas acima para pedir ajuda."
  fi
  [ -d /sys/firmware/efi ] && { echo; efibootmgr -v 2>/dev/null | head -20; }
  rm -f /mnt/alvo/tmp/pires-fix.sh
  umount -Rl /mnt/alvo 2>/dev/null
  pause
}

# ---------- 4. Particoes ----------
do_partitions() {
  local DISK
  DISK=$(pick_disk "Qual disco voce quer ver/editar?") || return
  msg "Vai abrir o cfdisk.\n\nCUIDADO: mudar particoes pode apagar dados. So escreva (Write) se tiver certeza. Pode sair com Quit sem mudar nada."
  cfdisk "$DISK"
}

# ---------- 5. Recuperar arquivos apagados ----------
do_undelete() {
  local c
  c=$(ask --menu "Recuperar arquivos apagados" 14 70 3 \
    1 "PhotoRec - acha fotos e arquivos apagados" \
    2 "TestDisk - repara particoes perdidas") || return
  clear
  case "$c" in
    1) photorec ;;
    2) testdisk ;;
  esac
}

# ---------- 6. Saude do disco ----------
do_smart() {
  local DISK
  DISK=$(pick_disk "Qual disco voce quer testar?") || return
  smartctl -a "$DISK" | less
}

# ---------- menu principal ----------
while true; do
  c=$(ask --clear --title " Pires Recovery " --menu "O que voce quer fazer?" 23 72 13 \
    1 "Backup de uma particao" \
    2 "Restaurar um backup" \
    3 "Consertar o boot (GRUB / dual boot)" \
    4 "Particoes (cfdisk)" \
    5 "Recuperar arquivos apagados" \
    6 "Saude do disco (SMART)" \
    7 "Rede / Wi-Fi" \
    8 "Navegador de texto (w3m)" \
    9 "Abrir um terminal" \
    R "Reiniciar" \
    D "Desligar" \
    S "Sair do menu (ficar no terminal)") || break
  case "$c" in
    1) do_backup ;;
    2) do_restore ;;
    3) do_fix_boot ;;
    4) do_partitions ;;
    5) do_undelete ;;
    6) do_smart ;;
    7) nmtui ;;
    8) w3m https://www.google.com ;;
    9) clear; echo "Digite 'exit' para voltar ao menu."; bash ;;
    R) clear; reboot ;;
    D) clear; poweroff ;;
    S) break ;;
  esac
done
clear
echo "Pires Recovery - digite 'sudo pires-recovery' para abrir o menu de novo."
MENU_EOF
chmod +x config/includes.chroot/usr/local/bin/pires-recovery

echo ">> Construindo a ISO (demora uns 15 a 30 minutos)..."
lb build 2>&1 | tee build-log.txt

ISO=$(ls -1 *.iso | head -n 1)
if [ -z "$ISO" ]; then
  echo "!! Nenhuma ISO foi gerada."
  exit 1
fi
mv "$ISO" ../Pires-Recovery.iso
cd ..
ls -lh Pires-Recovery.iso
echo "Pronto: Pires-Recovery.iso"
