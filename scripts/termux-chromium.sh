#!/data/data/com.termux/files/usr/bin/sh
export LD_LIBRARY_PATH="/apex/com.android.tethering/lib64:/apex/com.android.i18n/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
exec /data/data/com.termux/files/usr/bin/chromium-browser "$@"
