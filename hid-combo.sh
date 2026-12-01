#!/system/bin/sh
# ==============================================================================
# hid-combo.sh - Emittr USB HID deck, two-interface layout
# ==============================================================================
# Presents keyboard and mouse as SEPARATE USB HID interfaces:
#   hid.usb0 -> boot keyboard, 8-byte report, protocol=1, no report IDs
#   hid.1    -> mouse + AC pan, 5-byte report, protocol=0, no report IDs
#
# Why not one interface with report IDs 1/2 (the upstream layout)? Measured on
# OnePlus 6 (sd845, dwc3) against Windows 11: the single-interface config is
# accepted at the descriptor level but the host never sends SET_CONFIGURATION -
# the UDC stays "addressed", hidclass reports Code 10 / STATUS_NO_SUCH_DEVICE and
# the deck is enumerated but completely dead. The same descriptors work the
# moment a second interface exists, so the split is what makes it usable, and it
# also keeps the keyboard on a boot-protocol interface for BIOS/UEFI and KVMs.
#
# Idempotent: exits without touching a live, correct gadget, so `emittr start`
# can call it on every launch.
#
# configfs traps handled here (each one costs a debugging cycle):
#   * The UDC cannot be unbound by writing to it once the host has configured the
#     gadget (EBUSY). The Android HAL does it properly via sys.usb.config=none,
#     but that also wipes the config's function links - so relink before binding.
#   * Attribute writes EBUSY while a function is linked in ANY config, not just
#     while bound - unlink hid.* before rewriting descriptors.
#   * configfs does not append: write the whole descriptor in one go.
#   * Link with an absolute target (/config/...), not ../../../
# ==============================================================================
set -u

G=${USB_GADGET_DIR:-/config/usb_gadget/g1}
C=$G/configs/b.1
K=$G/functions/hid.usb0
M=$G/functions/hid.1

nodes() { ls /dev/hidg* 2>/dev/null | tr '\n' ' '; }

# Identity the deck presents. Android's USB HAL rewrites idVendor/idProduct on
# every USB_STATE change (e.g. 0x9011 -> 0xf003 when the cable is re-read), and a
# new id re-enumerates the device under a cached "MTP" node on the host, which is
# what silently breaks the keyboard. 0x2a70:0x9011 is the pair this host has been
# proven to accept HID interfaces on.
WANT_VID=0x2a70
WANT_PID=0x9011
cur_ids() { echo "$(cat "$G/idVendor" 2>/dev/null):$(cat "$G/idProduct" 2>/dev/null)"; }

# configfs is per-mount: the chroot needs its own view, and it does not survive a
# reboot, so mount it here rather than assuming someone did.
if [ ! -d /config/usb_gadget ]; then
    mkdir -p /config
    mount -t configfs none /config 2>/dev/null || true
fi

# With persist.sys.usb.config=none Android's HAL creates no gadget at all, so
# build the skeleton when g1 is absent (boot case).
if [ ! -d "$G" ]; then
    mkdir -p "$G"
    echo 0x1d6b > "$G/idVendor"
    echo 0x0104 > "$G/idProduct"
    echo 0x0100 > "$G/bcdDevice"
    echo 0x0200 > "$G/bcdUSB"
    mkdir -p "$G/strings/0x409"
    echo "@@@@@@@@" > "$G/strings/0x409/serialnumber"
    echo "Emittr" > "$G/strings/0x409/manufacturer"
    echo "Composite HID" > "$G/strings/0x409/product"
    mkdir -p "$C/strings/0x409"
    echo 0x80 > "$C/bmAttributes"
    echo 250 > "$C/MaxPower"
fi

# ---- already live? ----------------------------------------------------------
if [ -n "$(cat "$G/UDC" 2>/dev/null)" ] && [ -e "$C/hid.usb0" ] && [ -e "$C/hid.1" ] \
   && [ -n "$(nodes)" ] && [ "$(cur_ids)" = "$WANT_VID:$WANT_PID" ]; then
    echo "[=] gadget already live: udc=$(cat "$G/UDC") ids=$(cur_ids) nodes=$(nodes)"
    exit 0
fi

# ---- 1. release the UDC (HAL does what configfs refuses) --------------------
nsenter -t 1 -m -- setprop sys.usb.config none 2>/dev/null || true
sleep 2
if [ -n "$(cat "$G/UDC" 2>/dev/null)" ]; then
    python3 -c 'open("'"$G"'/UDC","w").write("")' 2>/dev/null || true
    sleep 1
fi

# ---- 2. unlink functions so their attributes can be written -----------------
rm -f "$C/hid.usb0" "$C/hid.1" "$C/f2" "$C/f1"
sleep 1

# ---- 3. descriptors ---------------------------------------------------------
mkdir -p "$K" "$M"
echo "$WANT_VID" > "$G/idVendor" 2>/dev/null || true
echo "$WANT_PID" > "$G/idProduct" 2>/dev/null || true
python3 - <<'PYEOF'
K = "/config/usb_gadget/g1/functions/hid.usb0"
M = "/config/usb_gadget/g1/functions/hid.1"

# Standard boot keyboard: 8 modifiers, reserved byte, 5 LEDs + 3 pad, 6 keycodes.
kbd = bytes.fromhex(
    "05010906a101050719e029e715002501750195088102"
    "950175088101950575010508190129059102950175039101"
    "95067508150025650507190029658100c0")

# 5 buttons, X/Y/wheel as relative 8-bit, then Consumer AC Pan (Usage 0x0238)
# which Windows translates natively to WM_MOUSEHWHEEL.
mouse = bytes.fromhex(
    "05010902a1010901a100"
    "05091901290515002501950575018102"
    "950175038103"
    "05010930093109381581257f750895038106"
    "050c0a38021581257f750895018106"
    "c0c0")


def write(path, data, binary=False):
    try:
        with open(path, "wb" if binary else "w") as f:
            f.write(data)
        return True
    except OSError as e:
        print("  ERR %s: %s" % (path, e))
        return False


ok = True
ok &= write(K + "/report_desc", kbd, True)
ok &= write(K + "/report_length", "8")
ok &= write(K + "/protocol", "1")
ok &= write(K + "/subclass", "1")
ok &= write(M + "/report_desc", mouse, True)
ok &= write(M + "/report_length", "5")
ok &= write(M + "/protocol", "0")
ok &= write(M + "/subclass", "0")
print("descriptors: kbd=%d bytes mouse=%d bytes %s" % (len(kbd), len(mouse), "ok" if ok else "FAILED"))
PYEOF

# ---- 4. relink and bind -----------------------------------------------------
mkdir -p "$C/strings/0x409"
echo "Config 1: Composite HID" > "$C/strings/0x409/configuration"
ln -s "$M" "$C/hid.1"
ln -s "$K" "$C/hid.usb0"
chmod 666 /dev/hidg* 2>/dev/null || true
chcon u:object_r:hid_device:s0 /dev/hidg* 2>/dev/null || true

python3 -c 'open("'"$G"'/UDC","w").write("a600000.dwc3")' 2>/dev/null \
  || python3 -c "
import glob
udc = [p.rsplit('/', 1)[-1] for p in glob.glob('/sys/class/udc/*') if 'usbip' not in p]
open('$G/UDC', 'w').write(sorted(udc)[0])
" 2>/dev/null || true
sleep 4

echo "[+] udc=[$(cat "$G/UDC")] state=$(cat /sys/class/udc/*/state 2>/dev/null | head -1) nodes=$(nodes)"
echo "    kbd  $(ls -l /dev/hidg* 2>/dev/null | tr '\n' ' ')"
