#!/bin/bash
# =============================================================
# Instalador automático: Servidor de música Navidrome
# Raspberry Pi 5 | WiFi 5GHz AP | Montaje automático de discos
# Usuario: alberto
# Ruta de montaje: /mnt/Musica/nombre_del_disco
# =============================================================

GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
NC='\033[0m'

ok()   { echo -e "${GREEN}✓ $1${NC}"; }
warn() { echo -e "${YELLOW}⚠ $1${NC}"; }
fail() { echo -e "${RED}✗ $1${NC}"; exit 1; }

if [ "$EUID" -ne 0 ]; then
    fail "Por favor ejecuta el script con sudo: sudo bash instalar.sh"
fi

echo ""
echo "============================================="
echo "  Instalador de Navidrome para Raspberry Pi 5"
echo "============================================="
echo ""

# =============================================================
# PARTE 1: ACTUALIZAR EL SISTEMA E INSTALAR DEPENDENCIAS
# =============================================================
echo "→ Actualizando el sistema..."
apt update -y && apt upgrade -y || fail "No se pudo actualizar el sistema."
ok "Sistema actualizado."

echo "→ Instalando dependencias..."
apt install -y ntfs-3g dosfstools exfat-fuse exfatprogs wget || fail "No se pudieron instalar las dependencias."
ok "Dependencias instaladas."

# =============================================================
# PARTE 2: INSTALAR NAVIDROME
# =============================================================
echo ""
echo "→ Preparando directorios para Navidrome..."
mkdir -p /opt/navidrome
mkdir -p /var/lib/navidrome
mkdir -p /mnt/Musica
ok "Directorios creados."

echo "→ Descargando Navidrome (arm64)..."
LATEST_URL=$(wget -qO- https://api.github.com/repos/navidrome/navidrome/releases/latest \
    | grep "browser_download_url.*linux_arm64.tar.gz" \
    | cut -d '"' -f 4)

if [ -z "$LATEST_URL" ]; then
    fail "No se pudo obtener la URL de descarga. Verifica tu conexión a internet."
fi

wget -q --show-progress "$LATEST_URL" -O /tmp/navidrome.tar.gz || fail "Error al descargar Navidrome."
tar -xzf /tmp/navidrome.tar.gz -C /opt/navidrome || fail "Error al extraer Navidrome."
chmod +x /opt/navidrome/navidrome
rm /tmp/navidrome.tar.gz
ok "Navidrome instalado en /opt/navidrome."

echo "→ Creando archivo de configuración..."
cat > /opt/navidrome/navidrome.toml << 'EOF'
MusicFolder = "/mnt/Musica"
DataFolder   = "/var/lib/navidrome"
Port         = 4533
Address      = "0.0.0.0"
EOF
ok "navidrome.toml creado."

echo "→ Asignando permisos al usuario alberto..."
chown -R alberto:alberto /opt/navidrome
chown -R alberto:alberto /var/lib/navidrome
chown -R alberto:alberto /mnt/Musica
ok "Permisos asignados."

echo "→ Creando servicio systemd para Navidrome..."
cat > /etc/systemd/system/navidrome.service << 'EOF'
[Unit]
Description=Navidrome Music Server
# Esperamos explícitamente a que mount-discos termine completamente
# antes de que Navidrome intente escanear /mnt/Musica
After=network.target mount-discos.service
Requires=mount-discos.service

[Service]
User=alberto
Group=alberto
WorkingDirectory=/opt/navidrome
ExecStart=/opt/navidrome/navidrome --configfile /opt/navidrome/navidrome.toml
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
ok "Servicio Navidrome creado."

# =============================================================
# PARTE 3: SCRIPTS DE MONTAJE AUTOMÁTICO DE DISCOS
# =============================================================
echo ""
echo "→ Creando script de montaje automático..."

# Escribimos el script directamente línea a línea para evitar
# problemas de escape de caracteres con heredoc anidado.
cat > /usr/local/bin/mount-usb.sh << 'MOUNTSCRIPT'
#!/bin/bash
DEVICE="$1"

# Log con timestamp para facilitar el diagnóstico
log() { echo "$(date '+%Y-%m-%d %H:%M:%S') [mount-usb] $1" | tee -a /var/log/mount-usb.log; }

log "Procesando dispositivo: $DEVICE"

# Esperamos hasta 10 segundos a que el dispositivo esté listo.
# Aumentamos a 10 para dar más margen a dispositivos lentos.
MAX_RETRIES=10
COUNT=0
while [ ! -b "$DEVICE" ] && [ $COUNT -lt $MAX_RETRIES ]; do
    sleep 1
    COUNT=$((COUNT + 1))
done

if [ ! -b "$DEVICE" ]; then
    log "Timeout: $DEVICE no disponible después de $MAX_RETRIES segundos."
    exit 1
fi

# Esperamos 2 segundos adicionales para que el kernel
# termine de inicializar completamente el dispositivo.
sleep 2

# Lectura de bajo nivel con -p, más confiable para todos los tipos.
FSTYPE=$(blkid -p -o value -s TYPE "$DEVICE" 2>/dev/null)
LABEL=$(blkid -p -o value -s LABEL "$DEVICE" 2>/dev/null)

log "Tipo detectado: $FSTYPE | Etiqueta: $LABEL"

# Solo procesamos ExFAT, NTFS y FAT32.
case "$FSTYPE" in
    exfat|ntfs|vfat) ;;
    *)
        log "Formato '$FSTYPE' no compatible. Ignorando $DEVICE."
        exit 0
        ;;
esac

# Si no tiene etiqueta usamos el nombre del dispositivo.
if [ -z "$LABEL" ]; then
    LABEL="disco_$(basename $DEVICE)"
fi

# Sanitizamos: espacios a guiones bajos, sin caracteres especiales.
LABEL=$(echo "$LABEL" | tr ' ' '_' | tr -cd '[:alnum:]_-')
MOUNT_POINT="/mnt/Musica/$LABEL"

# Evitamos montar dos veces el mismo disco.
if grep -q "^$DEVICE " /proc/mounts; then
    log "$DEVICE ya está montado. Saltando."
    exit 0
fi

mkdir -p "$MOUNT_POINT"

# Montamos con los parámetros correctos para cada tipo.
# uid/gid=1000 = alberto | noatime = menos escrituras al disco.
case "$FSTYPE" in
    exfat) mount -t exfat   -o uid=1000,gid=1000,umask=022,noatime      "$DEVICE" "$MOUNT_POINT" ;;
    ntfs)  mount -t ntfs-3g -o uid=1000,gid=1000,umask=022,noatime      "$DEVICE" "$MOUNT_POINT" ;;
    vfat)  mount -t vfat    -o uid=1000,gid=1000,umask=022,noatime,utf8 "$DEVICE" "$MOUNT_POINT" ;;
esac

if [ $? -eq 0 ]; then
    log "✓ Montado: $DEVICE → $MOUNT_POINT"
else
    log "✗ Error al montar $DEVICE"
    rmdir "$MOUNT_POINT" 2>/dev/null
    exit 1
fi
MOUNTSCRIPT

echo "→ Creando script de desmontaje automático..."
cat > /usr/local/bin/umount-usb.sh << 'UMOUNTSCRIPT'
#!/bin/bash
DEVICE="$1"

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') [umount-usb] $1" | tee -a /var/log/mount-usb.log; }

MOUNT_POINT=$(grep "^$DEVICE " /proc/mounts | awk '{print $2}')

if [ -z "$MOUNT_POINT" ]; then
    log "$DEVICE no estaba montado."
    exit 0
fi

umount -l "$DEVICE"
rmdir "$MOUNT_POINT" 2>/dev/null
log "✓ Desmontado: $DEVICE (carpeta $MOUNT_POINT eliminada)"
UMOUNTSCRIPT

chmod +x /usr/local/bin/mount-usb.sh
chmod +x /usr/local/bin/umount-usb.sh
ok "Scripts de montaje y desmontaje creados."

echo "→ Creando reglas de udev..."
cat > /etc/udev/rules.d/99-mount-usb.rules << 'EOF'
# Usamos IMPORT{builtin}="blkid" para que udev pre-cargue la info
# del dispositivo antes de llamar al script, evitando condiciones de carrera.
ACTION=="add", SUBSYSTEM=="block", ENV{DEVTYPE}=="partition", \
    IMPORT{builtin}="blkid", \
    RUN+="/usr/local/bin/mount-usb.sh /dev/%k"

ACTION=="remove", SUBSYSTEM=="block", ENV{DEVTYPE}=="partition", \
    RUN+="/usr/local/bin/umount-usb.sh /dev/%k"
EOF

udevadm control --reload-rules
udevadm trigger
ok "Reglas de udev configuradas."

echo "→ Creando script auxiliar de montaje al arranque..."
# Escribimos el script de arranque como archivo separado
# para evitar el problema de escape de comillas en awk dentro de heredoc.
cat > /usr/local/bin/montar-todos.sh << 'MOUNTALL'
#!/bin/bash
# Este script recorre todas las particiones existentes al arranque
# y llama al script de montaje por cada una.
log() { echo "$(date '+%Y-%m-%d %H:%M:%S') [montar-todos] $1" | tee -a /var/log/mount-usb.log; }

log "Iniciando montaje de discos al arranque..."

# lsblk -rno NAME,TYPE lista todos los dispositivos en formato plano.
# Filtramos solo los de tipo "partition" para no intentar montar discos enteros.
while read -r NAME TYPE; do
    if [ "$TYPE" = "partition" ]; then
        log "Procesando /dev/$NAME"
        /usr/local/bin/mount-usb.sh "/dev/$NAME"
    fi
done < <(lsblk -rno NAME,TYPE)

log "Montaje al arranque completado."
MOUNTALL

chmod +x /usr/local/bin/montar-todos.sh

echo "→ Creando servicio de montaje al arranque..."
cat > /etc/systemd/system/mount-discos.service << 'EOF'
[Unit]
Description=Montar discos externos al arranque
# Arrancamos después de que el sistema de archivos local esté listo
# pero antes de que Navidrome intente acceder a /mnt/Musica
After=local-fs.target systemd-udev-settle.service
Before=navidrome.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/montar-todos.sh
# RemainAfterExit=yes hace que systemd considere el servicio como
# activo incluso después de que el script termine, lo cual es necesario
# para que la dependencia de Navidrome funcione correctamente.
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable mount-discos.service
systemctl enable navidrome.service
systemctl start mount-discos.service
systemctl start navidrome.service
ok "Servicios de montaje y Navidrome activos."

# =============================================================
# PARTE 4: ACCESS POINT WIFI 5GHz
# =============================================================
echo ""
echo "→ Configurando Access Point WiFi Navidrome en 5 GHz..."

nmcli connection add type wifi ifname wlan0 con-name navidrome_ap autoconnect yes ssid Navidrome
nmcli connection modify navidrome_ap wifi-sec.key-mgmt wpa-psk
nmcli connection modify navidrome_ap wifi-sec.psk "12345678"
nmcli connection modify navidrome_ap ipv4.method shared
nmcli connection modify navidrome_ap ipv4.addresses 192.168.2.1/24
nmcli connection modify navidrome_ap 802-11-wireless.band a
nmcli connection modify navidrome_ap 802-11-wireless.channel 36
nmcli connection modify navidrome_ap 802-11-wireless.mode ap
nmcli connection up navidrome_ap || warn "No se pudo levantar el AP ahora. Se activará al reiniciar."

ok "Access Point configurado."

# =============================================================
# RESUMEN FINAL
# =============================================================
echo ""
echo "============================================="
ok "¡Instalación completada exitosamente!"
echo "============================================="
echo ""
echo "  Red WiFi  : Navidrome (5 GHz)"
echo "  Contraseña: 12345678"
echo "  Navidrome : http://192.168.2.1:4533"
echo "  Usuario   : alberto"
echo ""
echo "  Los discos se montan en: /mnt/Musica/nombre_del_disco"
echo "  Discos conectados ahora    → ya montados en /mnt/Musica/"
echo "  Discos que conectes después → se montan solos"
echo "  Discos al encender la Pi   → se montan solos"
echo ""
echo "  Para ver el log de montaje:"
echo "  tail -f /var/log/mount-usb.log"
echo ""
warn "Recuerda configurar la región WiFi manualmente:"
echo "  sudo raspi-config → Localisation Options → WLAN Country → MX"
echo ""
