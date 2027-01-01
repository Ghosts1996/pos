package ru.zalpos.usbprinter;

import android.app.PendingIntent;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.hardware.usb.UsbConstants;
import android.hardware.usb.UsbDevice;
import android.hardware.usb.UsbDeviceConnection;
import android.hardware.usb.UsbEndpoint;
import android.hardware.usb.UsbInterface;
import android.hardware.usb.UsbManager;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;

import androidx.annotation.NonNull;

import java.util.HashMap;
import java.util.Map;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;

import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;

/**
 * Чековый принтер по USB без посторонних приложений.
 *
 * Канал zalpos/usb_printer:
 *  - find → {name} подключённого принтера или null;
 *  - print {bytes} → {state, sent}: ok — напечатано; none — принтера по USB
 *    нет; denied — кассир не дал доступ; busy — принтер держит другое
 *    приложение; lost — принтер замолчал посреди чека (sent — сколько ушло).
 */
public class ZalUsbPrinterPlugin implements FlutterPlugin, MethodChannel.MethodCallHandler {
    private static final String CHANNEL = "zalpos/usb_printer";
    private static final String ASK = "ru.zalpos.usbprinter.ACCESS";
    private static final int PART = 4096;
    private static final int PART_MS = 8000;

    /** Одна очередь на всё приложение: два чека не должны перемешаться. */
    private static final ExecutorService io = Executors.newSingleThreadExecutor();

    private final Handler main = new Handler(Looper.getMainLooper());
    private MethodChannel channel;
    private Context app;

    private static final class Port {
        final UsbDevice device;
        final UsbInterface face;
        final UsbEndpoint out;

        Port(UsbDevice device, UsbInterface face, UsbEndpoint out) {
            this.device = device;
            this.face = face;
            this.out = out;
        }
    }

    @Override
    public void onAttachedToEngine(@NonNull FlutterPluginBinding binding) {
        app = binding.getApplicationContext();
        channel = new MethodChannel(binding.getBinaryMessenger(), CHANNEL);
        channel.setMethodCallHandler(this);
    }

    @Override
    public void onDetachedFromEngine(@NonNull FlutterPluginBinding binding) {
        if (channel != null) channel.setMethodCallHandler(null);
        channel = null;
    }

    @Override
    public void onMethodCall(@NonNull MethodCall call, @NonNull MethodChannel.Result result) {
        final byte[] bytes = call.argument("bytes");
        final boolean find = "find".equals(call.method);
        if (!find && (!"print".equals(call.method) || bytes == null)) {
            result.notImplemented();
            return;
        }
        io.execute(() -> {
            Object answer = null;
            String error = null;
            try {
                answer = find ? found() : print(bytes);
            } catch (Throwable e) { // сбой USB не должен ронять кассу
                error = e.getClass().getSimpleName() + ": " + e.getMessage();
            }
            final Object a = answer;
            final String er = error;
            main.post(() -> {
                if (er == null) result.success(a);
                else result.error("USB", er, null);
            });
        });
    }

    private UsbManager usb() {
        return (UsbManager) app.getSystemService(Context.USB_SERVICE);
    }

    /** Принтер: интерфейс класса «принтер» с выходом для данных. */
    private Port port() {
        UsbManager usb = usb();
        if (usb == null) return null;
        for (UsbDevice d : usb.getDeviceList().values()) {
            for (int i = 0; i < d.getInterfaceCount(); i++) {
                UsbInterface f = d.getInterface(i);
                if (f.getInterfaceClass() != UsbConstants.USB_CLASS_PRINTER) continue;
                for (int e = 0; e < f.getEndpointCount(); e++) {
                    UsbEndpoint p = f.getEndpoint(e);
                    if (p.getType() == UsbConstants.USB_ENDPOINT_XFER_BULK && p.getDirection() == UsbConstants.USB_DIR_OUT) {
                        return new Port(d, f, p);
                    }
                }
            }
        }
        return null;
    }

    private Map<String, Object> found() {
        Port p = port();
        if (p == null) return null;
        Map<String, Object> m = new HashMap<>();
        String name = p.device.getProductName();
        m.put("name", name == null || name.trim().isEmpty() ? "USB-принтер" : name.trim());
        return m;
    }

    private static Map<String, Object> state(String state, int sent) {
        Map<String, Object> m = new HashMap<>();
        m.put("state", state);
        m.put("sent", sent);
        return m;
    }

    private Map<String, Object> print(byte[] bytes) throws InterruptedException {
        Port p = port();
        if (p == null) return state("none", 0);
        if (!allowed(p.device)) return state("denied", 0);
        UsbDeviceConnection c = usb().openDevice(p.device);
        if (c == null) return state("busy", 0);
        int sent = 0;
        try {
            if (!c.claimInterface(p.face, true)) return state("busy", 0);
            try {
                while (sent < bytes.length) {
                    int n = c.bulkTransfer(p.out, bytes, sent, Math.min(PART, bytes.length - sent), PART_MS);
                    if (n <= 0) return state("lost", sent);
                    sent += n;
                }
                return state("ok", sent);
            } finally {
                c.releaseInterface(p.face);
            }
        } finally {
            c.close();
        }
    }

    /** Доступ к принтеру Android спрашивает один раз, своим окном. */
    private boolean allowed(UsbDevice device) throws InterruptedException {
        UsbManager usb = usb();
        if (usb.hasPermission(device)) return true;
        final CountDownLatch answered = new CountDownLatch(1);
        BroadcastReceiver r = new BroadcastReceiver() {
            @Override
            public void onReceive(Context context, Intent intent) {
                answered.countDown();
            }
        };
        IntentFilter filter = new IntentFilter(ASK);
        if (Build.VERSION.SDK_INT >= 33) app.registerReceiver(r, filter, Context.RECEIVER_NOT_EXPORTED);
        else app.registerReceiver(r, filter);
        try {
            Intent ask = new Intent(ASK).setPackage(app.getPackageName());
            int flags = PendingIntent.FLAG_UPDATE_CURRENT | (Build.VERSION.SDK_INT >= 31 ? PendingIntent.FLAG_MUTABLE : 0);
            usb.requestPermission(device, PendingIntent.getBroadcast(app, 0, ask, flags));
            answered.await(60, TimeUnit.SECONDS);
        } finally {
            app.unregisterReceiver(r);
        }
        return usb.hasPermission(device);
    }
}
